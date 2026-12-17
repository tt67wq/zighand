# ZigHand M1 模块接口契约（conductor 单写者，worker 不得改）

两个并行任务的边界。签名是硬约束：实现必须导出这些 pub 声明，测试按此编译。
Zig 0.17.1，std.Io 风格（参照 src/main.zig 的 init.io / std.process.Init）。

## T-1 会话层 src/session.zig（zighand-pi1 独占）

```zig
pub const Session = struct {
    root: []const u8,        // <home>/sessions/<id> 绝对路径
    state_dir: []const u8,   // <root>/.state
    trace_dir: []const u8,   // <home>/trace/<id> —— 会话树外！
    // 打开或创建会话目录布局：root/{config.json,transcript.json,log/journal.jsonl,log/tool-outputs/}
    // + state_dir/{meta.json,transcript.last_good.json} + trace_dir/requests.jsonl
    // home 由参数传入（测试用 tmpDir，不碰真实 ~/.zighand）
    pub fn open(io: std.Io, alloc: std.mem.Allocator, home: []const u8, id: []const u8) !Session
    pub fn deinit(self: *Session, alloc: std.mem.Allocator) void
};

pub const Transcript = struct {
    // transcript.json 格式 {"items":[...]}；items 为 std.json.Value 数组（M1 不做类型化 item）
    // load：读文件并解析；文件缺失返回空 items
    pub fn load(io: std.Io, alloc: std.mem.Allocator, path: []const u8) !std.json.Parsed(std.json.Value)
    // save：写 {"items":...}，成功后算 sha256 存 meta，good=true 时复制到 .state/transcript.last_good.json
    pub fn save(io: std.Io, alloc: std.mem.Allocator, session: *const Session, items: std.json.Value, good: bool) !void
};

pub const Adoption = union(enum) {
    unchanged,                                   // sha 相同
    loaded: struct { items: std.json.Value },    // 编辑被采纳（调用方负责接 tail）
    rejected_local: struct { reason: []const u8 }, // 解析失败：沿用内存版，不回滚（PLAN.md 语义②）
};
// adopt：读 transcript.json 与 expected_sha 比对；不同则解析。
// 解析失败/结构非 {"items":[...]} → rejected_local（更新 sha 防重复报错由调用方管）
pub fn adopt(io: std.Io, alloc: std.mem.Allocator, session: *const Session, expected_sha: []const u8) !Adoption

pub fn sha256Hex(alloc: std.mem.Allocator, bytes: []const u8) ![64]u8
// journal：向 log/journal.jsonl 追加一行 JSON（只追加，不改写）
pub fn journal(io: std.Io, session: *const Session, line: []const u8) !void
// statusLine：拼 "[harness] turn N | context X tokens | total in A out B | cost $C | E min elapsed"
pub fn statusLine(alloc: std.mem.Allocator, turn: u32, context_tokens: u64, input_tokens: u64, output_tokens: u64, cost_usd: f64, elapsed_s: f64) ![]const u8
```

## T-2 协议+执行层 src/provider.zig + src/bash.zig（zighand-pi2 独占）

```zig
// provider.zig —— chat completions SSE 增量归并（纯逻辑，无网络；HTTP 由后续任务接）
pub const ToolCall = struct { id: []const u8, name: []const u8, arguments: []const u8 };
pub const Delta = struct {
    content: ?[]const u8 = null,
    tool_calls: []const ToolCall = &.{},   // 本次 chunk 新增的片段（arguments 为增量）
    finish_reason: ?[]const u8 = null,
};
pub const Reducer = struct {
    pub fn init(alloc: std.mem.Allocator) Reducer
    pub fn deinit(self: *Reducer) void
    // accept 一行 SSE data payload（不含 "data: " 前缀；"[DONE]" 返回空 Delta）。
    // tool_call 按 index 归并：id/name 首见锁定，arguments 逐段拼接。非法 JSON → error.InvalidChunk
    pub fn accept(self: *Reducer, data: []const u8) !Delta
    // 累积完成态：content 全文 + 完整 tool_calls
    pub fn finish(self: *Reducer) !Delta
};

// bash.zig —— 唯一工具执行
pub const Result = struct {
    exit_code: u8,          // 信号杀死记 137
    timed_out: bool,
    output: []const u8,     // stdout+stderr 合并，调用方 free
};
// run：bash -lc <command>，cwd 指定，新建进程组（SpawnOptions.pgid=0），
// timeout_s 到点 kill 整组（SIGKILL），timed_out=true。输出全量返回（截断是调用方的事）。
pub fn run(io: std.Io, alloc: std.mem.Allocator, command: []const u8, cwd: []const u8, timeout_s: u32) !Result

// truncateMiddle：中间截断，保头保尾，插入 "\n...[truncated N chars, full output: <path>]...\n"
// limit 为正文上限字符数；text.len <= limit 原样返回（不 dup）
pub fn truncateMiddle(alloc: std.mem.Allocator, text: []const u8, limit: usize, full_path: []const u8) ![]const u8
```

## 共同约定

- build.zig 已有 test step（root module src/root.zig）；新模块从 root.zig pub import。两任务都要改 root.zig —— **只加自己那一行**，冲突由 conductor 整合时处理。
- 错误处理：解析类错误返回 error 不 panic；IO 错误上抛。
- 内存：谁分配谁释放，测试用 std.testing.allocator 查泄漏。
- 禁止引第三方依赖；只用 std。

