# ZigHand：用 Zig 复刻 FreeHand 的方案

> 修订 2（2026-12-17）：按 FreeHand 源码（microsoft/FreeHand @ f0e2395）核实后修正三处语义：
> ① 请求轨迹移到会话树外；② 回滚只由 API 拒绝触发，本地解析失败不回滚；③ mid-turn 编辑保留本轮 tail。
> 另修正 transcript.good 的实际路径与文件名。修订依据见各节「源码对照」。

## 结论

可行，而且比想象中省：FreeHand 模型侧核心只有约 4000 行 Python（agent 2024 + providers 1952 + compaction 261 + session 装配），砍掉 web/desktop/ACP 后，Zig 版核心估 3000-5000 行；TUI 从 fx 借渲染与终端层，不借产品状态。分四个里程碑，第一个里程碑（headless 跑通真实任务）估一到两个专注天。

哲学保真三条底线：**唯一 bash 工具、可编辑 transcript 是唯一事实、压缩默认关只兜底**。其余全部服务于这三条。

行数已实测核对：agent.py 2024、providers.py 1952（其中 Chat 协议类仅 ~370 行，M1 只做 chat completions 的估工更稳）、compaction.py 261；提示词 prompt.md 实测 202 词四段；压缩 DEFAULTS = enabled False / reserve 16384 / keep_recent 20000，与方案参数一致。

## 一、保留什么，砍什么

| FreeHand 模块 | Zig 版处置 | 理由 |
| --- | --- | --- |
| runtime/agent.py（2024 行） | **重写核心**，估 1200-1800 行 | 循环+transcript 采纳+重试+记账，哲学本体 |
| runtime/providers.py（1952 行） | **先只做 OpenAI chat completions**，估 500-800 行 | 经 OpenAI 兼容网关即可接入；Chat 类本体 ~370 行；Anthropic/Responses 后补 |
| runtime/compaction.py（261 行） | 重写，估 150-250 行 | 默认关，贴窗口才触发；语义照抄 |
| runtime/calltrace.py | 重写精简版，估 150-250 行 | **请求轨迹，放会话树外**（见第二节）；审计与复盘的依据 |
| session.py 装配+信任 | 重写装配部分，估 200-300 行 | 一次性定边界：不可信目录不加载指令/技能 |
| ui.py / workbench / terminals | **借 fx**（见第三节） | 不重写渲染 |
| server.py / web / desktop / acp | **砍** | 你要的是 TUI 单形态 |
| suggestions / gitflow / harbor | 砍 | 非核心哲学 |
| snapshots.py（快照撤销，610 行） | M4 再补 | 可恢复性兜底，headless 阶段先靠 journal |
| hooks.py（pre_bash，113 行） | 留一个函数指针钩子，~20 行 | 唯一拦截点，成本极低。注意：原版是子进程钩子（JSON 事件进 stdin，非零退出拦截并回传原因），函数指针是有意简化，语义等价但失去外部脚本可配置性 |

## 二、核心架构（Zig 侧）

会话目录照抄 FreeHand 布局（这是哲学的载体，不要发明新格式）。**关键修正：请求轨迹和回滚副本都不在会话树内。**

```
~/.zighand/sessions/<id>/          # 模型可读可写的树（bash 的工作视野）
  config.json        # 边界：模型、信任决定、超时上限
  transcript.json    # 唯一事实；模型可用 bash 直接改
  log/journal.jsonl  # 只追加审计：每次调用/工具/编辑（不含请求原文）
  log/tool-outputs/  # 命令完整输出，正文只回中间截断段（truncate_middle，默认 4 万字符）
  meter.json         # 轮次/token/成本计数

~/.zighand/sessions/<id>/.state/   # 框架私有，提示词不引导模型看这里
  transcript.last_good.json        # 上一次被服务端接受的版本（回滚用；不是根目录的 transcript.good）
  meta.json                        # counters + transcript_sha

~/.zighand/trace/<id>/             # 会话树外！模型删掉的上下文不许能从日志翻回来
  requests.jsonl     # 每次调用的请求/响应/编辑记录（FreeHand calltrace 语义）
  blobs.jsonl        # 内容寻址去重：每个 JSON 值按 sha256 只存一次（可选，M1 可先整条存）
```

**为什么请求轨迹必须在树外**（FreeHand calltrace.py 的设计原话）：轨迹里存着模型主动删除的上下文；如果放在模型会读的目录里，模型就能把删掉的东西翻回来，「可编辑上下文是唯一事实」就被架空了。FreeHand 的实现是 `$FREEHAND_HOME/trace/<id>`，与会话目录平级。journal.jsonl 留在树内没问题——它只记事件元数据（谁调了什么、结果多大），不携带被删内容。

主循环（单线程 + std.Io，不需要 fx 那种多线程 runtime）：

1. **采纳编辑**：调用前对 transcript.json 算 sha256，变了就解析采纳。两种失败路径语义不同，不要混：
   - **本地解析失败/结构不合法**：不回滚文件、不动内存 transcript，沿用内存版继续跑，把 `[harness] transcript.json was edited but could not be loaded (...)` 写进 notes；同时更新 sha 免得每轮重复报错。（源码对照：agent.py adopt_edited_transcript，~1030-1046 行）
   - **API 拒绝才是回滚**：请求发出后服务端拒绝（HTTP 400；422 且错误指向 messages/input 的内容 schema；或 200 流内 validation_error/invalid_request_error 指向历史），且有未验证的编辑（edited_pending）时，恢复 .state/transcript.last_good.json，把拒绝原因+错误正文（截 1500 字符）作为 note 回填对话，记 journal `transcript_revert`，然后重试。（源码对照：rejects_transcript_edit() agent.py:569；回滚分支 :1865）
2. **mid-turn 编辑保尾**：模型在 bash 里改 transcript 时，本轮已产生的 items（模型输出、工具结果）要追加在编辑版之后：`items = edited_items + self.items[saved_len:]`。不是整文件替换——否则本轮 tool_call 会丢失配对，对话直接非法。（源码对照：adopt_edited_transcript 的 tail 逻辑）
3. **组装请求**：transcript 原样 + 唯一 bash 工具 spec，按 chat completions 格式发出；SSE 流式。请求原文抄件写 `~/.zighand/trace/<id>/requests.jsonl`（树外），不写会话树内。
4. **执行**：模型给 timeout 就按它跑；进程组 spawn（zig 0.17.1 是 `std.process.spawn(io, options)`，`SpawnOptions.pgid = 0` 即新建进程组，无需手动 setpgid），超时 kill 整组；完整输出落盘 log/tool-outputs/，回给模型的是 truncate_middle 截断段+文件路径
5. **回填+记账**：结果追加进 transcript；每轮末追加一行状态：轮次、上下文估算、累计 token、成本、耗时。这行是模型自我约束的唯一依据，必须有。每次被服务端接受后刷新 .state/transcript.last_good.json 与 transcript_sha。
6. 模型不调工具→本轮结束；调了→回 1

兜底语义照抄：重试指数退避；中断给每个未完成 call 补 "[interrupted by the user before this finished]" 的工具结果保持对话合法；压缩默认关、贴窗口（reserve 16384）才摘要一次（keep_recent 20000 原文保尾）、仍超长就明说上下文满了，不静默截断。token 估算照抄 `(chars+3)//4`，图片 part 按 4800 计。

系统提示词直接翻译 FreeHand prompt.md 那 202 词四段（框架行为描述，不含任务先验），一字不加。动手前把 FreeHand 钉在 f0e2395（或届时最新 commit），prompt.md 与兜底参数以文件形式引进仓库，不凭记忆翻译。

## 三、TUI 怎么借 fx（关键决策）

fx 的 src/ui 不是独立库：render.zig 直接 import core/agent、core/hosts、upgrade 等产品模块，整体搬走等于搬半个 fx。**分层借，不整体搬**：

| 层 | 借法 | 依据 |
| --- | --- | --- |
| 终端原始层（raw mode、SIGWINCH、ANSI 子集、theme 探测、粘贴/焦点） | **源码级复制** ui/terminal/ + ui/shell_runtime.zig 的 AlternateScreenOwner，剥离产品引用 | 这层最接近纯终端操作，改动小 |
| 文本渲染基础（display_width、text_utils、frozen_prefix 增量渲染思路） | 复制 core/shared 几个纯工具文件 + 参照 frozen_prefix.zig 重写一个 ~300 行简化版 | 都是无产品依赖的纯函数 |
| transcript 展示 | **不搬** fx transcript runtime，它绑定 fx session 投影。自写 ~400 行，直接渲染 transcript.json items | FreeHand 的 UI 本来就只是 transcript 的视图，比 fx 简单一个量级 |
| 输入行 | 自己写 ~200 行行编辑（FreeHand 无 fx 那么多输入特性）；fx 的 input/ 太重不借 | 哲学是极简，多行粘贴+历史就够 |
| 虚拟终端引擎 core/terminal/engine.zig | 测试期借用：无 TTY 回放驱动 TUI 测试 | 现成的确定性测试装置 |

工作量估计：终端层剥离 1 天，transcript 视图+输入 1-2 天。比整体解耦 fx UI（要拆几十个产品 import）省得多。

另一个更省的选项：**M1/M2 完全不做 TUI**，headless CLI + journal tail 就能用；TUI 是 M3。先验证哲学跑通再投入界面。

## 四、里程碑与验收

| 里程碑 | 内容 | 验收（真实驱动） |
| --- | --- | --- |
| M1 headless 循环 | 会话目录+装配+chat completions 流式+bash 执行+记账行；请求轨迹落树外 trace/<id>/ | 对真实模型跑"修一个小 bug"任务：模型自己读码、跑测试、收尾；journal+树外轨迹可完整复盘；会话树内 grep 不到请求原文 |
| M2 可编辑上下文 | sha 采纳+API 拒绝回滚+拒绝原因回填+mid-turn 保尾+中断合法化 | ① 任务中途手工 sed 删大输出→下一轮请求确实变短；② 故意改坏 JSON→沿用内存版+notes 出现加载失败说明（不回滚）；③ 构造 API 会拒绝的编辑（如孤立的 tool result）→恢复 last_good+对话里出现拒绝说明；④ 模型 mid-turn 改文件→本轮 tail 仍在、对话合法 |
| M3 TUI | 借 fx 终端层+自写 transcript 视图+输入行 | 真 TTY 里跑同一任务；resize 不崩；Ctrl+C 中断后可续 |
| M4 兜底完整 | 压缩兜底+快照撤销+pre_bash 钩子+图片 part | 贴窗口触发摘要且默认关验证；撤销回上一轮；钩子拦一条命令 |

每个里程碑沿用你现在的纪律：TDD 红先行、真二进制驱动验收、assert 自检进源码。

## 五、风险与明确不做

- **最大风险**：chat completions 流式 tool_call 增量拼接有各家兼容差异。自建转发层也可能有怪癖。先读 fx chat_completions_protocol.zig 踩坑记录再动手
- 单 bash 无沙箱：命令以你的权限跑，哲学如此；pre_bash 钩子+容器外边界是 FreeHand 给的答案，照抄即可，不要加审批（加了就违背哲学）
- 不做：多协议（M1 只 chat completions）、MCP 模型工具（FreeHand 硬规则禁止，MCP 走 bash CLI）、子 agent、计划模式、索引检索
- fx 借码的许可证：Apache-2.0，复制需保留归属（fx 无 NOTICE 文件，参照其 THIRD_PARTY_NOTICES.md 做法）；FreeHand 是 MIT（Copyright Microsoft），翻译提示词与语义无碍

## 六、体量汇总（估算，未校准）

核心 ~2500-3500 行 Zig（含树外 calltrace 精简版 150-250 行）+ TUI ~1000-1500 行（含剥离的 fx 终端层）。对照：fx 本体数十万行（实测 72.5 万）——差两个量级，这正是 FreeHand 哲学的卖点，也是这个复刻项目能一个人做完的原因。

## 七、验收记录

### M1 headless 循环 — 完成（2026-12-17）

- mock SSE 4 场景全绿（tests/e2e_mock.zig，f7cf2aa）；真实 DeepSeek 修 fizzbuzz bug 3 轮完成（7fe226f）。
- 关键修复：std.http.Client 默认 advertise gzip/deflate/zstd，真实网关压缩 SSE，必须 response.readerDecompressing + 按 content_encoding 分配窗口缓冲。
- journal/meter 完整；树外 trace 3 request+3 response；会话树内 grep 不到请求原文。

### M2 可编辑上下文 — 完成（2026-12-17）

| 验收项 | 证据 |
| --- | --- |
| ① 中途 sed 删大输出→下一轮请求变短 | 真实 DeepSeek 任务（sed2）：turn2 sleep 20 在途时把 42KB cat 输出替换为占位符，transcript 43991→1071 字节；trace 请求 turn2=46056 → turn3=3719 字节；journal `transcript_edit when=mid-turn items_before=5 items_after=5 tail=1`；模型随后重新取数并完成任务（counts2.txt 正确） |
| ② 坏 JSON 不回滚 | e2e_mock broken-edit：沿用内存版 + notes「could not be loaded」，下一次 save 覆盖坏文件 |
| ③ API 拒绝恢复 last_good | e2e_mock reject：孤立 tool result 被 400 拒绝 → 恢复 last_good + 拒绝说明回填 + journal transcript_revert，重试成功 |
| ④ mid-turn 保尾 | e2e_mock mid-turn + 真实 sed2：本轮 tail 追加在编辑版之后，对话合法 |
| ⑤ 中断合法化 | e2e_interrupt 两场景（789728d 红 → 15c2876 绿）：SIGINT mid-bash 补 interrupted 结果+note+journal interrupt 且可续跑；SIGKILL mid-bash 由重启 pairCalls 修复 |

实现要点：cancel_requested 原子旗标（SIGINT handler 只翻旗标，async-signal-safe）；bash.runCancelable 50ms 切片轮询、killGroup 一次、cancelled 时 partial output 不给模型；runTool 前 save(false) 落盘 assistant 项供崩溃修复。e2e 夹具钩子 edit_before=N 在响应 N 前写文件（落在 turn N 末 save 之后的 between-turns 窗口），避免与 pre-tool save 竞争。

### M3 TUI — 完成（2026-12-17）

| 验收项 | 证据 |
| --- | --- |
| 真 TTY 里跑同一任务 | tests/e2e_tui.zig（a812149）：openpty 驱动真实 zighand --tui，脚本 SSE 服务器供 bash echo + 收尾回复，transcript 渲染 tui-ok 与 first task done |
| resize 不崩 | TIOCSWINSZ 24x80→30x100 + SIGWINCH，重绘寻址到第 30 行（hint 行），证明重新布局；输入行继续可用 |
| Ctrl+C 中断后可续 | sleep 30 在途时发 \x03（raw 模式 ISIG off，作为按键）：[interrupted] 渲染、journal interrupt、transcript 带 FreeHand 中断语义；随后 finish up 任务正常完成 |
| 干净退出 | 空 prompt Ctrl+C → 进程 exit 0，child.wait 返回 |

实现要点：vendor fx 纯层（display_width/text_utils/vt_engine/sequences 等，单测 dw31/tu76/vt200/seq8 绿，9ece48a）；term/input 两子 channel 契约先行（b96eebc/0657a33，零偏离）；view.zig transcript 视图（ee85255）；主循环 agent 跑 io.async worker、50ms poll stdin、bracketed paste 内联（8f076b0）。

关键修复（a812149）：① Term.deinit 恢复 termios 用 .NOW 而非 .FLUSH——TCSAFLUSH 等待 tty 输出排空，PTY master 停止读取时永久阻塞（sample(1) 定位主线程卡在 tcsetattr ioctl）；② agent callWithRetries catch/.failed 路径检查 cancel_requested 返回 interrupted()，API 失败时 Ctrl+C 不再被 error_ 吞掉；③ 首绘强制（rendered_items=maxInt）、status 优先于 running hint、新任务清 stale status、quit 后跳过 repaint。全量 zig build test 绿。

### M4 兜底完整 — 完成（2026-12-17）

| 验收项 | 证据 |
| --- | --- |
| pre_bash 钩子拦一条命令 | tests/e2e_hooks.zig（c4c65c9）：真二进制 + 脚本 SSE，pre_bash exit 1 拦截 forbidden 命令，模型收到 "bash: blocked by hook: policy-refused"，marker 文件不存在；post_bash 观察事件落盘（event/command/exit_code/session 齐全） |
| 贴窗口触发摘要且默认关 | tests/e2e_compaction.zig 3 场景（774675b）：threshold 触发滚动摘要（请求体变短、归档 log/compaction-NNNN）；默认关闭不摘要；overflow 400 一次强制重试成功 |
| 图片 part 跑通 | tests/e2e_images.zig 2 场景（1292586）：本地 PNG 冻结到 image-blobs/<sha256>，transcript 存 zighand-image: 引用，请求体展开 data:image/png;base64；坏文件降级 "[harness] image not sent" text part，不建 blob |
| 撤销回上一轮 | tests/e2e_snapshots.zig 2 场景（9d50d8c）：一轮 bash 改/增/删文件后 --undo 全部取回，轮后他人改的另一 hunk 经 merge-file 保留；同行冲突整体拒绝（文件不动、checkpoint 保留、非零退出带原因）；二次 --undo 无 checkpoint 非零退出 |

实现要点：hooks/compaction/imagefiles/snapshots 四模块均契约+红先行（146590c/455ecef/42523b7/358411f）。snapshots 共享私有 git 仓库 <home>/snapshots/<basename>-<sha256(realpath)[:16]>，work tree 即 workdir，绝不写项目自身 .git；alternates 只读借用项目对象库；大文件（>1MB）一旦排除本会话不再纳入；flock 跨进程互斥+清 stale index.lock；undo 单轮 merge-file 保他人改动，conflict/NoTurnEnd/OverlapAmbiguous/UnsafeRestore 全部先检后改。agent run() 首轮前 checkpoint、结束时 finish，journal snapshot_checkpoint/snapshot_finish。--undo 不需要 model/api-base。

调试教训：① ArrayList 分段 appendSlice 会在扩容时使先前 append 的 slice 悬空（argv 变 UUU 垃圾），须 ensureTotalCapacityPrecise 一次分配；② realPathFileAlloc 返回 sentinel slice，直接 alloc.free 长度不匹配，须 dupe 成普通 slice；③ git init 拒绝父目录不存在的 --git-dir；④ CLI 错误路径 return error 会触发第二条 error trace 覆盖已打印的原因，用 std.process.exit(1)。全量 zig build test 绿。
