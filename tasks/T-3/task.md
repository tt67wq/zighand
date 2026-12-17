# Task T-3 — HTTP/SSE 传输层 src/http.zig

## Context

ZigHand M1(见仓库 PLAN.md)。你实现 chat completions 的 HTTP POST + SSE 流读取,把增量喂给已有的 provider.Reducer,装配成完整 Reply。另一 worker 并行做循环纯逻辑,互不依赖。

## 项目约定

- Zig 0.17.1,std.Io 风格;只用 std,禁第三方依赖。
- 接口语义以 docs/m1-loop-interface.md 为硬约束,不得改签名。
- 返回 tagged union(ok/api_error/failed),让 API 拒绝与网络失败在类型上分开;重试是调用方的事,你不做。
- SSE 增量归并必须复用 src/provider.zig 的 Reducer(id/name 首见锁定、arguments 拼接已实现),不要重写归并逻辑。
- 参考:std 源码 /Users/admin/.asdf/installs/zig/0.17.1/lib/std/http/Client.zig(request/sendBodyComplete/receiveHead/response.reader);FreeHand /Users/admin/Project/Python/FreeHand/src/freehand/runtime/providers.py 的 Chat.read_stream(~1098-1169 行,usage/error/finish 语义)。两者只读,禁止改动。

## TDD 契约

1. **先红**:把 tasks/T-3/http_contract_test.zig 复制到你 worktree 的 src/http_contract_test.zig,在 src/root.zig 末尾加一行 `test { _ = @import("http_contract_test.zig"); }`,跑 `zig build test`——必须失败(缺 http.zig)。失败输出存进 commit message 或 red-evidence.txt 并提交(红 commit)。
2. **后绿**:实现 src/http.zig 直到验收命令退出码 0。不许改测试断言;测试语法错误可修但不得削弱断言,并在回报中说明。
3. **证据**:红 commit SHA + 最终绿运行输出。

## Entry

- 接口契约:docs/m1-loop-interface.md(T-3 节)
- 失败测试:tasks/T-3/http_contract_test.zig(主线已验证红:缺模块 FileNotFound)
- 测试里的 Mock 用真 std.http.Server 监听 127.0.0.1 随机端口,io.async 并发 accept;这是验收装置,不许 mock 掉传输层本身。

## Ownership

- src/http.zig(新建,独占)
- src/http_contract_test.zig(从任务包复制)
- src/root.zig(只允许追加你那行 test import)
- red-evidence.txt(可选)

> 其余路径一律不得改动(包括 build.zig、src/main.zig、src/session.zig、src/provider.zig、src/bash.zig、docs/、tasks/)。需要越界先报 blocked。

## Acceptance

```bash
zig build test >/dev/null 2>&1
```

验收=全量 zig build test 退出码 0(含原有测试)。注意超时类测试会真 sleep,属预期。

## Deliverable

- 实现提交到当前分支(红 commit + 绿 commit,全部提交,工作区干净)
- 完成或阻塞时用 channel.send 给父 channel(@parent)发一行回报:`zighand-http: T-3 done <红SHA> <绿SHA>` 或 `zighand-http: T-3 blocked: <一句话原因>`
