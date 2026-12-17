# Task T-2 — 协议+执行层 src/provider.zig + src/bash.zig

## Context

ZigHand M1（见仓库 PLAN.md）。你实现 chat completions SSE 增量归并（纯逻辑无网络）+ 唯一 bash 工具执行（进程组超时杀）+ 中间截断。另一 worker 并行做会话层，互不依赖。

## 项目约定

- Zig 0.17.1，std.Io 风格；只用 std，禁第三方依赖。
- 接口语义以 docs/m1-interface.md 为硬约束（blob 8a8b202f22c70b6c9ce5dd06251eda66e850daf6），不得改签名。
- 进程组：std.process.SpawnOptions.pgid = 0 新建组；超时 kill(-pgid, SIGKILL)。参考 fx /Users/admin/Project/Zig/fx/src/core/execution/command_runner.zig:1444 与 gateway/chat_completions_protocol.zig 的 Reducer（653-980 行）——只读参考，禁止改动 fx 仓库。

## TDD 契约

1. **先红**：把 tasks/T-2/provider_bash_contract_test.zig 复制到你 worktree 的 src/provider_bash_contract_test.zig，在 src/root.zig 末尾加一行 `test { _ = @import("provider_bash_contract_test.zig"); }`，跑 `zig build test`——必须失败（缺 provider.zig/bash.zig）。失败输出存进 commit message 或 red-evidence.txt 并提交（红 commit）。
2. **后绿**：实现 src/provider.zig 与 src/bash.zig 直到验收命令退出码 0。不许改测试断言；测试语法错误可修但不得削弱断言，并说明。
3. **证据**：红 commit SHA + 最终绿运行输出。

## Entry

- 接口契约：docs/m1-interface.md @ blob 8a8b202f22c70b6c9ce5dd06251eda66e850daf6
- 失败测试：tasks/T-2/provider_bash_contract_test.zig（conductor 已验证红）
- 超时测试会真的 sleep 数秒，属预期；整组 kill 语义必须真实现，不许跳过该测试。

## Ownership

- src/provider.zig、src/bash.zig（新建，独占）
- src/provider_bash_contract_test.zig（从任务包复制）
- src/root.zig（只允许追加你那行 test import）
- red-evidence.txt（可选）

> 其余路径一律不得改动。需要越界先报 blocked。

## Acceptance

```bash
zig build test >/dev/null 2>&1
```

## Deliverable

- 实现提交到当前分支 zighand-pi2（红 commit + 绿 commit，工作区干净）
- 完成或阻塞时给 conductor 发一行回报（照抄执行）：
  - 完成：`rex send -s session:01a2597c-8b1f-7c96-b45f-6577fbef2577 -b block:01a281a9-f78f-700f-8fb4-38f0dd150639 'zighand-pi2: T-2 done' && rex send-key -s session:01a2597c-8b1f-7c96-b45f-6577fbef2577 -b block:01a281a9-f78f-700f-8fb4-38f0dd150639 enter`
  - 卡住：`rex send -s session:01a2597c-8b1f-7c96-b45f-6577fbef2577 -b block:01a281a9-f78f-700f-8fb4-38f0dd150639 'zighand-pi2: T-2 blocked: <一句话原因>' && rex send-key -s session:01a2597c-8b1f-7c96-b45f-6577fbef2577 -b block:01a281a9-f78f-700f-8fb4-38f0dd150639 enter`
