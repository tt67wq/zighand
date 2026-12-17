# ZigHand

ZigHand 是用 Zig 0.17.1 复刻 FreeHand（Python）的最小 agent 框架：唯一 bash 工具、可编辑 transcript 是唯一事实、压缩默认关只兜底。语义照抄 FreeHand @ f0e2395，只用 Zig 标准库。

## 构建

需要 Zig 0.17.1。bash 工具与钩子以 `bash -lc` 执行；快照撤销用系统 git（缺失时该会话禁用 undo，任务照常跑）。

```sh
zig build            # 产物 zig-out/bin/zighand
zig build test       # 全量测试
```

## 快速开始

```sh
export OPENAI_API_KEY=sk-...
./zig-out/bin/zighand \
  --model deepseek-chat \
  --api-base https://api.deepseek.com/v1 \
  --workdir ~/myproject \
  "修复 fizzbuzz.py 的 bug 并跑通测试"
```

模型循环调用 bash 直到给出不带工具调用的回复：最终回复打到 stdout，stderr 末尾一行 `[done] turn N | in ... out ... | $...` 记账。续跑同一会话（不带任务文本即恢复）：

```sh
./zig-out/bin/zighand --session s-1765950000 \
  --model deepseek-chat --api-base https://api.deepseek.com/v1
```

加 `--tui` 进交互终端界面：回车发送输入；运行中 Ctrl+C 中断本轮（未完成的工具调用补中断结果，会话可续）；空输入时 Ctrl+C/Ctrl+D 退出。headless 下 SIGINT 同样走中断路径。

## CLI 选项

| 选项 | 说明 | 默认 |
| --- | --- | --- |
| `--home DIR` | 状态目录 home | `$ZIGHAND_HOME`，否则 `~/.zighand` |
| `--session ID` | 会话 id | `s-<epoch 秒>` |
| `--model NAME` | 发给 API 的模型名 | config.json `model`；两者皆无则报用法（`--undo` 除外） |
| `--api-base URL` | API base URL，如 `https://api.example.com/v1` | config.json `api_base`；同上 |
| `--api-key-env VAR` | 存 API key 的环境变量名 | config.json `api_key_env`，否则 `OPENAI_API_KEY` |
| `--protocol NAME` | wire 协议：`chat` / `anthropic` / `responses` | config.json `protocol`，否则 `chat` |
| `--workdir DIR` | bash 的工作目录 | 进程 cwd |
| `--task-file PATH` | 从文件读任务（上限 1 MiB），代替 argv 任务文本 | 无 |
| `--max-turns N` | 轮次预算 | 1000 |
| `--timeout S` | bash 默认超时秒数 | 120 |
| `--tui` | 交互终端 UI | 关 |
| `--trust` | 记录 workdir 为可信（加载其 AGENTS.md） | 无旗标沿用已记录决定 |
| `--no-trust` | 记录 workdir 为不可信 | 同上 |
| `--undo` | 撤销最后一轮的 workdir 改动，不调模型 | 关 |
| `--help` / `-h` | 用法 | |

位置参数拼成任务文本；`--task-file` 优先于位置参数。已有会话非空时任务文本被忽略，直接续跑。

### 默认连接（config.json）

把常用连接写进 `<home>/config.json`，之后不用每次带旗标：

```json
{
  "model": "deepseek-chat",
  "api_base": "https://api.deepseek.com/v1",
  "protocol": "chat",
  "api_key_env": "DEEPSEEK_API_KEY"
}
```

```sh
export DEEPSEEK_API_KEY=sk-...
./zig-out/bin/zighand --workdir ~/myproject "修复 fizzbuzz.py 的 bug"   # 四个字段全从 config 取
./zig-out/bin/zighand --model other-model "..."                      # 旗标覆盖单个字段
```

每个字段独立解析：CLI 旗标 > config.json > 内置默认。四个键都是可选字符串，缺失、非字符串、空串都只让该字段回落；`protocol` 只认 `chat`/`anthropic`/`responses`，其它值视为未设。这些键由人维护，zighand 只读不写。`--model`/`--api-base` 在旗标与 config 都没有时打印用法并以非零码退出。

## 三协议

transcript 始终是 chat-completions 形状（role/content/tool_calls/tool_call_id），协议转换只发生在请求边界。`--api-base` 是含版本段的 base，端点直接拼接：

| protocol | 端点 | 认证 header | 额外 header |
| --- | --- | --- | --- |
| `chat`（默认） | `{base}/chat/completions` | `Authorization: Bearer <key>` | 无 |
| `anthropic` | `{base}/messages` | `x-api-key: <key>` | `anthropic-version: 2023-06-01` |
| `responses` | `{base}/responses` | `Authorization: Bearer <key>` | 无 |

例：

```sh
# Anthropic Messages（或兼容网关的原生 /v1/messages）
zighand --protocol anthropic --api-base https://api.anthropic.com/v1 \
  --api-key-env ANTHROPIC_API_KEY --model claude-sonnet-4-5 "..."

# OpenAI Responses
zighand --protocol responses --api-base https://api.openai.com/v1 \
  --model gpt-5 "..."
```

key 取自 `--api-key-env` 指定的环境变量；未设置或为空则不发认证头（本地无鉴权网关可直接用）。三协议都走 SSE 流式，也接受非流式 JSON 回复。429/5xx 指数退避重试至多 4 次。

## config.json（人侧配置）

hooks、compaction、目录信任决定（projects）与默认连接（model/api_base/protocol/api_key_env）只从 `<home>/config.json` 读取（默认 `~/.zighand/config.json`），绝不从仓库加载：仓库内容受模型/工具影响，不得配置执行策略。文件缺失、JSON 坏、类型不对都回落安全默认，不会让 turn 失败。注意与 `<home>/sessions/<id>/config.json` 区分：后者是框架写的会话边界记录（model/api_base/workdir/bash_timeout_s/project_instructions），不是配置入口。

### hooks

```json
{
  "hooks": {
    "pre_bash": [
      "if grep -Eq 'rm +-rf'; then echo 'rm -rf refused' >&2; exit 1; fi",
      {"command": "/path/to/policy.sh", "timeout_s": 10}
    ],
    "post_bash": ["cat >> ~/.zighand/bash-events.jsonl"]
  }
}
```

- 条目是命令字符串或 `{"command": ..., "timeout_s": ...}` 对象；单个字符串/对象也可（包成单元素列表）。`timeout_s` 钳到 [1,120]，非法值回落 15。
- 每个钩子以 `bash -lc` 在 workdir 执行，stdin 收到一行 JSON 事件：`pre_bash` 为 `{"event":"pre_bash","session":...,"cwd":...,"command":...}`；`post_bash` 另带 `exit_code`、`duration_s`。
- `pre_bash` 阻断式：第一个非零退出拦截命令，stderr（其次 stdout，截 1000 字符）作为拒绝原因回给模型（`bash: blocked by hook: <原因>`），命令不执行；超时/无法运行同样拦截。`post_bash` 观察式：任何失败都被吞掉。
- 超时 kill 钩子整个进程组；它启动的后台进程继续跑。

### compaction

```json
{
  "compaction": {
    "enabled": true,
    "threshold_tokens": 60000,
    "reserve_tokens": 16384,
    "keep_recent_tokens": 20000
  }
}
```

| 键 | 默认 | 说明 |
| --- | --- | --- |
| `enabled` | `false` | 主动滚动摘要开关 |
| `threshold_tokens` | 无 | 固定触发阈值；CLI 不设 context window，启用主动压缩需设此键 |
| `reserve_tokens` | 16384 | 有 context window 时按 window-reserve 推导阈值 |
| `keep_recent_tokens` | 20000 | 尾部保留原文的 token 预算 |

预算键须为整数（threshold ≥ 1，其余 ≥ 0，上限 2^53-1），非法字段单独回落默认。触发后把历史摘要成一条 user 消息 + 保留尾部原文，原对话归档到 `log/compaction-NNNN-*.json`。token 估算 `(chars+3)/4`，图片 part 按 4800 字符计。API 报上下文溢出（413/context_length_exceeded 等）时强制摘要一次再重试，仍超长则以 `context_full` 结束，不静默截断。

## AGENTS.md 与目录信任边界

新会话的首条 user 消息自动前置一个 `<context>` 块（resume 不重复注入）：

```
<context>
<environment>
cwd: /path/to/workdir
os: macos
shell: bash (commands run in bash -lc)
date: 2026-12-17
git repository: /path/to/repo        # 在 git 仓库内时才有这行
</environment>
<user_instructions path="<home>/AGENTS.md">...</user_instructions>
<project_instructions path=".../AGENTS.md">...</project_instructions>
</context>
```

- `<user_instructions>`：`<home>/AGENTS.md`，你自己的全局指令，存在即始终加载。
- `<project_instructions>`：仅可信目录加载。从 git root（仓库外则 cwd）向下到 cwd 每层目录取一个文件：AGENTS.md 优先，其次 CLAUDE.md，外层在前。单文件超 40000 字符截断并附 `…[truncated; full file: <路径>]` 提示。

信任模型（安全默认）：

- 未决定（unknown）等同不可信：只有人明确 `--trust` 过的目录才加载项目 AGENTS.md；`--no-trust` 显式拒绝；不带旗标沿用已记录的决定。
- 决定记录在 `<home>/config.json` 的 `projects` 键：`{"projects":{"<key>":"trusted"|"untrusted"}}`。key 是 git root（仓库外为 cwd 绝对路径），同仓库的子目录/worktree 共享一个决定。写入保留 hooks/compaction 等其它键；值被手改成其它字符串视为未决定。
- 信任只控制自动注入，不限制工具读文件：模型仍可自行 `cat AGENTS.md`，是否遵从由模型判断。

首次授信后同目录直接跑即可：

```sh
zighand --workdir ~/myproject --trust "任务"   # 记录 trusted 并开跑
zighand --workdir ~/myproject "下一个任务"     # 沿用决定，无需再带旗标
```

## transcript 可编辑语义

`<home>/sessions/<id>/transcript.json` 格式 `{"items":[...]}`，是唯一事实：你（或模型自己用 bash）随时可以直接改它，下一轮请求前按 sha256 采纳。

- **mid-turn 保尾**：本轮已产生的 items（模型输出、工具结果）追加在你的编辑版之后，tool_call 配对不丢。
- **本地解析失败不回滚**：JSON 坏/结构不合法时沿用内存版继续跑，对话里出现 `[harness] transcript.json was edited but could not be loaded (...)` 说明。
- **API 拒绝才回滚**：服务端拒绝未验证的编辑（HTTP 400；422 且指向 messages/input 内容 schema；200 流内 validation_error 指向历史）时恢复 `.state/transcript.last_good.json`（上一次被服务端接受的版本），拒绝原因回填对话后重试，journal 记 `transcript_revert`。
- **中断/崩溃合法化**：Ctrl+C 或进程死掉留下的无结果 tool_call，续跑时补错误结果保持对话合法。

每轮末追加一条记账行（轮次、上下文 token、累计 in/out、成本、耗时），`meter.json` 同步落盘。

## 快照与 --undo

每次 run 在首轮模型调用前对 workdir 做 git 快照，结束时记录轮末边界。撤销最后一轮：

```sh
zighand --session s-1765950000 --workdir ~/myproject --undo
```

不需要 `--model`/`--api-base`。成功打印 `undone: <任务标签>` 与变更清单（A 新增后删除 / D 删除后恢复 / M 修改还原）。语义：

- 私有仓库在 `<home>/snapshots/<basename>-<hash>`，work tree 即 workdir，不写项目自己的 .git/index/分支。
- 只认领本轮改动；轮后他人的修改经三方合并保留，同行冲突整体拒绝（什么都不改，checkpoint 保留，非零退出带原因）。
- 无 checkpoint、缺轮末边界、同文件夹他会话时间窗重叠、恢复路径穿符号链接/嵌套 git 仓库，都拒绝并非零退出。
- workdir 为 `$HOME` 或 `/` 时禁用；git 缺失或连续两次快照超时（30s）本会话永久禁用。未跟踪大文件（>1 MiB）与 node_modules/.venv/__pycache__ 等不入快照。

## 图片 part

user 消息 content 数组里的图片 part 引用本地文件即可：

```json
{"role": "user", "content": [
  {"type": "text", "text": "看这张截图哪里不对"},
  {"type": "image_url", "image_url": {"url": "screenshot.png", "detail": "auto"}}
]}
```

- 支持相对路径、绝对路径、`~`、`file://` URL；解析后必须位于 workdir、临时目录或 `<home>/images` 之下。PNG/JPEG/GIF/WEBP 按首字节嗅探（扩展名不作证据），上限 20 MB。
- 入 transcript 时冻结为内容寻址引用 `zighand-image:<sha256>`，blob 存 `<home>/image-blobs/<digest>`；transcript 不存 base64。发请求时才展开为 data URL（anthropic 协议再转 base64 source）。
- `http(s)`/`data:` 等远程引用原样透传。读失败的本地引用降级为 `[harness] image not sent: <原因>` 文本 part，不会每轮报错。自由文本与 assistant/tool 参数里的路径不做解释。

## 会话目录结构

```
<home>/                              # 默认 ~/.zighand
  config.json                        # 人侧配置（hooks/compaction/projects），见上
  AGENTS.md                          # 你的全局指令，始终随首条消息加载
  sessions/<id>/
    config.json                      # 会话边界记录（框架写）
    transcript.json                  # 唯一事实，可直接编辑
    meter.json                       # 轮次/token/成本计数
    snapshots.json                   # 快照索引
    log/journal.jsonl                # 只追加审计事件（不含请求原文）
    log/tool-outputs/tNNN_cK.txt     # 命令完整输出
    log/compaction-NNNN-*.json       # 压缩前对话归档
    .state/meta.json                 # transcript_sha256
    .state/transcript.last_good.json # 上次被服务端接受的版本（回滚用）
  trace/<id>/requests.jsonl          # 请求/响应轨迹，在会话树外！
  image-blobs/<sha256>               # 冻结的图片
  snapshots/<basename>-<hash>/       # 每文件夹共享的私有 git 仓库
```

请求轨迹放会话树外是硬设计：轨迹里有模型主动删掉的上下文，放进模型可读的会话树就等于允许它把删掉的东西翻回来。bash 工具输出超过 4 万字符时中间截断，完整输出在 `log/tool-outputs/`，截断标记附文件路径。
