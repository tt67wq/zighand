# Task T-4 — 循环纯逻辑 src/loop.zig

## Context

ZigHand M1(见仓库 PLAN.md)。你实现主循环的纯函数部分:请求装配、assistant/tool item 构造、参数校验、tool 配对修复、API 拒绝判定、token 估算、mid-turn 保尾合并。另一 worker 并行做 HTTP 传输,互不依赖。

## 项目约定

- Zig 0.17.1,std.Io 风格;只用 std,禁第三方依赖。全部纯函数,无 IO 无网络。
- 接口语义以 docs/m1-loop-interface.md 为硬约束(T-4 节),不得改签名。
- items 一律 std.json.Value(.array of .object),Chat Completions 原生格式。
- 语义参考 FreeHand /Users/admin/Project/Python/FreeHand/src/freehand/runtime/agent.py(invalid_arguments ~383、rejects_transcript_edit ~569、text_size/estimate ~399-425)与 providers.py Chat.pair_calls/open_calls(~898-923)、body(~995-1036)。只读参考,禁止改动该仓库。
- rejectsTranscriptEdit 的字符串匹配用大小写不敏感的子串/简单模式即可,不需要正则引擎;但 422 必须同时命中「messages/input 定位」与「schema 错误词」两类才算,单独的 tools[...] 不算。

## TDD 契约

1. **先红**:把 tasks/T-4/loop_contract_test.zig 复制到你 worktree 的 src/loop_contract_test.zig,在 src/root.zig 末尾加一行 `test { _ = @import("loop_contract_test.zig"); }`,跑 `zig build test`——必须失败(缺 loop.zig)。失败输出存进 commit message 或 red-evidence.txt 并提交(红 commit)。
2. **后绿**:实现 src/loop.zig 直到验收命令退出码 0。不许改测试断言;测试语法错误可修但不得削弱断言,并在回报中说明。
3. **证据**:红 commit SHA + 最终绿运行输出。

## Entry

- 接口契约:docs/m1-loop-interface.md(T-4 节)
- 失败测试:tasks/T-4/loop_contract_test.zig(主线已验证红:缺模块 FileNotFound)
- 测试自带 cloneValue/freeValue 辅助;你的实现里内存谁分配谁释放,std.testing.allocator 会查泄漏。

## Ownership

- src/loop.zig(新建,独占)
- src/loop_contract_test.zig(从任务包复制)
- src/root.zig(只允许追加你那行 test import)
- red-evidence.txt(可选)

> 其余路径一律不得改动(包括 build.zig、src/main.zig、src/session.zig、src/provider.zig、src/bash.zig、docs/、tasks/)。需要越界先报 blocked。

## Acceptance

```bash
zig build test >/dev/null 2>&1
```

验收=全量 zig build test 退出码 0(含原有测试)。

## Deliverable

- 实现提交到当前分支(红 commit + 绿 commit,全部提交,工作区干净)
- 完成或阻塞时用 channel.send 给父 channel(@parent)发一行回报:`zighand-loop: T-4 done <红SHA> <绿SHA>` 或 `zighand-loop: T-4 blocked: <一句话原因>`
