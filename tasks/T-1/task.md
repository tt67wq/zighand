# Task T-1 — 会话层 src/session.zig

## Context

ZigHand M1（见仓库 PLAN.md）。你实现会话目录+transcript 读写+sha 采纳+记账行。另一 worker 并行做协议/执行层，互不依赖。

## 项目约定

- Zig 0.17.1，std.Io 风格；只用 std，禁第三方依赖。
- 接口语义以 docs/m1-interface.md 为硬约束（blob 8a8b202f22c70b6c9ce5dd06251eda66e850daf6），不得改签名。
- 关键哲学语义（PLAN.md rev2）：trace 目录在会话树外（<home>/trace/<id>）；本地解析失败不回滚文件、沿用内存版。

## TDD 契约

1. **先红**：把 tasks/T-1/session_contract_test.zig 复制到你 worktree 的 src/session_contract_test.zig，在 src/root.zig 末尾加一行 `test { _ = @import("session_contract_test.zig"); }`，跑 `zig build test`——必须失败（缺 session.zig）。把失败输出存进 commit message 或 red-evidence.txt 并提交（红 commit）。
2. **后绿**：实现 src/session.zig 直到验收命令退出码 0。不许改测试断言；测试语法错误可修但不得削弱断言，并说明。
3. **证据**：红 commit SHA + 最终绿运行输出。

## Entry

- 接口契约：docs/m1-interface.md @ blob 8a8b202f22c70b6c9ce5dd06251eda66e850daf6
- 失败测试：tasks/T-1/session_contract_test.zig（conductor 已验证红：缺模块 FileNotFound）
- 参考语义：PLAN.md 第二节；FreeHand 源码 /Users/admin/Project/Python/FreeHand/src/freehand/runtime/agent.py（只读参考，禁止改动该仓库）

## Ownership

- src/session.zig（新建，独占）
- src/session_contract_test.zig（从任务包复制）
- src/root.zig（只允许追加你那行 test import；不动其他内容）
- red-evidence.txt（可选）

> 其余路径一律不得改动（包括 build.zig、src/main.zig、docs/、tasks/）。需要越界先报 blocked。

## Acceptance

```bash
zig build test >/dev/null 2>&1
```

你的 root.zig 只挂自己的测试；验收=全量 zig build test 退出码 0（含原有 root/main 测试）。

## Deliverable

- 实现提交到当前分支 zighand-pi1（红 commit + 绿 commit，全部提交，工作区干净）
- 完成或阻塞时给 conductor 发一行回报（照抄执行，不要用你自己 shell 的寻址变量）：
  - 完成：`rex send -s session:01a2597c-8b1f-7c96-b45f-6577fbef2577 -b block:01a281a9-f78f-700f-8fb4-38f0dd150639 'zighand-pi1: T-1 done' && rex send-key -s session:01a2597c-8b1f-7c96-b45f-6577fbef2577 -b block:01a281a9-f78f-700f-8fb4-38f0dd150639 enter`
  - 卡住：`rex send -s session:01a2597c-8b1f-7c96-b45f-6577fbef2577 -b block:01a281a9-f78f-700f-8fb4-38f0dd150639 'zighand-pi1: T-1 blocked: <一句话原因>' && rex send-key -s session:01a2597c-8b1f-7c96-b45f-6577fbef2577 -b block:01a281a9-f78f-700f-8fb4-38f0dd150639 enter`
