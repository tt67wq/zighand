# M4 hooks 接口契约（src/hooks.zig，单写者：主线）

人侧生命周期钩子，只从 `<home>/config.json` 配置（绝不从仓库加载）。参照
FreeHand `src/freehand/hooks.py` @ f0e2395（113 行，语义照抄；PLAN 原拟的
函数指针简化放弃，保留外部脚本可配置性）。Zig 0.17.1，只用 std。
**本契约的 pub 签名是硬约束，不得更改。**

```zig
const std = @import("std");
const Io = std.Io;

pub const Spec = struct {
    command: []const u8,   // shell 命令串，bash -lc 执行
    timeout_s: u32,        // 钳到 [1,120]；默认 15
};

/// 从 home/config.json 的 {"hooks":{"pre_bash":[...]}} 读 spec 列表。
/// 条目可以是字符串或 {"command":..., "timeout_s":...} 对象；单个字符串/
/// 对象也接受（包成单元素列表）。文件缺失/JSON 坏/hooks 非对象/条目非法
/// → 返回空列表（钩子永不因配置问题失败一个 turn）。返回的字符串归 alloc。
pub fn configured(io: Io, alloc: std.mem.Allocator, home: []const u8, event: []const u8) ![]Spec;
pub fn freeSpecs(alloc: std.mem.Allocator, specs: []Spec) void;

/// 跑 event 的全部钩子。payload_json 是 JSON 对象串（不含 event 键），
/// 每个钩子 stdin 收到 {"event":"<event>", ...payload}\n。
/// blocking=true（pre_bash）：第一个非零退出返回拒绝原因（stderr 优先，
/// 否则 stdout，各截 64KiB 读、trim、截 1000 字符；都空则
/// "hook exited with status N"）；超时返回 "hook timed out after Ns"；
/// 无法运行返回 "hook could not run (...)"。blocking=false：观察性，
/// 任何失败都吞掉，返回 null。无配置返回 null。返回串归 alloc。
pub fn runEvent(io: Io, alloc: std.mem.Allocator, home: []const u8, event: []const u8, payload_json: []const u8, cwd: ?[]const u8, blocking: bool) !?[]const u8;
```

## 语义要点

1. **文件而非管道**：stdin/stdout/stderr 用临时文件（hooks.py 原注：钩子启动
   的后台进程会持有管道写端，等 EOF 会等到超时）。stdin 文件写完 seek 0。
2. 钩子以 `bash -lc <command>` 跑，cwd 为传入 workdir（不存在则忽略 cwd），
   新建进程组；等待钩子本身退出，超时 kill 整组。它启动的后台进程继续跑。
3. `configured` 的 timeout_s：数值钳 [1,120]，非法值回落 15；字符串条目
   trim 后非空才收。
4. agent 接线（主线负责，不在本模块）：runTool 里 bash 执行前调
   `runEvent(..., "pre_bash", {"session":id,"cwd":...,"command":cmd}, workdir, true)`，
   非 null → 工具结果 `bash: blocked by hook: <reason>`，命令不跑；
   执行后调 post_bash（blocking=false，带 exit_code/duration_s）。
5. 测试不依赖网络：configured 纯文件解析覆盖；runEvent 用 /bin/sh 兼容的
   真实小脚本（exit 1 + stderr、exit 0、sleep 超时）驱动。

## 验收

`zig test src/hooks_contract_test.zig` 单独绿（红测试先提交）。
全量套件由主线验证；e2e 真二进制钩子拦截由主线 tests/e2e_hooks.zig 驱动。
