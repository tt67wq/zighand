# ZigHand M1 主循环接口契约（主线单写者，worker 不得改）

T-3/T-4 两个并行任务的边界。签名是硬约束：实现必须导出这些 pub 声明，测试按此编译。
Zig 0.17.1，std.Io 风格；只用 std，禁第三方依赖。语义参考 FreeHand @ f0e2395（只读）。

## T-3 HTTP/SSE 传输层 src/http.zig（zighand-http 独占）

```zig
pub const Options = struct {
    api_base: []const u8,          // 如 http://127.0.0.1:8080/v1，末尾不带 /
    api_key: ?[]const u8 = null,   // null = 不发 Authorization 头
};

pub const Usage = struct {
    input_tokens: u64 = 0,
    output_tokens: u64 = 0,
    cached_tokens: u64 = 0,
    cost_usd: ?f64 = null,         // usage.cost（网关自报）才有值
};

// 一次成功的模型调用。所有切片归 alloc 所有，用 freeReply 释放。
pub const Reply = struct {
    content: ?[]const u8,          // 流里从未出现 content 时为 null
    tool_calls: []const provider.ToolCall, // id/name/arguments 完整拼接
    finish_reason: ?[]const u8,
    usage: Usage,
};
pub fn freeReply(alloc: std.mem.Allocator, reply: *Reply) void

// API 拒绝：HTTP 非 200，或 200 流内 error 事件。body 全文归 alloc（freeReply 不管它，调用方 free）。
pub const ApiError = struct { status: u16, body: []const u8 };

pub const CallError = error{
    ConnectionFailed,   // 连不上/发送失败（网络层，可重试）
    StreamInterrupted,  // 流在 [DONE] 或 finish_reason 之前断掉（可重试）
    InvalidResponse,    // 响应不是合法 SSE chunk / 非流式 JSON（不可重试）
    OutOfMemory,
};

// POST {api_base}/chat/completions，body_json 为完整请求体（含 stream:true）。
// 200 + text/event-stream → 逐行喂 provider.Reducer；服务端忽略 stream 回了单个 JSON
// （choices[0].message + finish_reason）也要能装配成 Reply。
// 非 200 → ApiError{status, body 全文}。200 流内 {"error":...} → ApiError{200, 该 chunk 原文}。
// usage 取最后一个带 usage 的 chunk（prompt_tokens/completion_tokens/prompt_tokens_details.cached_tokens/cost）。
// 不做重试（调用方的事）。SSE 行 framing：空行分隔事件，data: 前缀剥掉，多行 data 拼 \n，
// event:/id:/注释行忽略；ping/keepalive 的 data 忽略。
pub fn call(io: std.Io, alloc: std.mem.Allocator, opts: Options, body_json: []const u8) union(enum) {
    ok: Reply,
    api_error: ApiError,
    failed: CallError,
}
```

注意：返回 tagged union 而非 error union，让「API 拒绝」（要回滚判断）与「网络失败」（要退避重试）在类型上分开。
std.http.Client 用法参照 std 源码 Client.zig request/sendBodyComplete/receiveHead/response.reader；
SSE 增量归并必须复用 src/provider.zig 的 Reducer，不要重写。

## T-4 循环纯逻辑 src/loop.zig（zighand-loop 独占）

全部纯函数，无 IO 无网络。items 一律 std.json.Value（.array of .object），Chat Completions 原生格式。

```zig
// transcript items → 请求 messages：system(prompt) 在最前；assistant content 为 null 时置 ""；
// 既无 content 又无 tool_calls 的 assistant 项跳过；role=tool 的 content 若是 parts 数组压成纯文本。
pub fn buildMessages(alloc: std.mem.Allocator, prompt: []const u8, items: std.json.Value) !std.json.Value

// 唯一 bash 工具 spec（chat completions tools 数组格式），语义照抄 FreeHand _tool_specs+tool_specs：
// name=bash，参数 command:string 必填、timeout_s:integer、description:string 必填，additionalProperties:false。
pub fn toolSpecs(alloc: std.mem.Allocator) !std.json.Value

// 完整请求体 {model, messages, tools, stream:true, stream_options:{include_usage:true}}。
pub fn requestBody(alloc: std.mem.Allocator, model: []const u8, prompt: []const u8, items: std.json.Value) !std.json.Value

// 模型回复 → assistant item：{role:"assistant", content, tool_calls:[{id,type:"function",function:{name,arguments}}]}。
// content null 且有 calls 时存 null；无 calls 时存 ""。
pub fn assistantItem(alloc: std.mem.Allocator, reply: struct {
    content: ?[]const u8,
    tool_calls: []const @import("provider.zig").ToolCall,
}) !std.json.Value

pub fn toolResultItem(alloc: std.mem.Allocator, call_id: []const u8, output: []const u8) !std.json.Value

// 校验 tool 调用参数（FreeHand invalid_arguments 语义）：args 必须是 object；command 必须是非缺失 string；
// timeout_s 若有必须是数字或纯数字字符串。合法返回 null，否则返回给模型看的错误文案（alloc 所有）。
pub fn invalidArguments(alloc: std.mem.Allocator, name: []const u8, args: std.json.Value) !?[]const u8

// 没有配对 tool result 的 call id 列表（open_calls 语义）。返回切片归 alloc。
pub fn openCalls(alloc: std.mem.Allocator, items: std.json.Value) ![]const []const u8

// 给每个未配对 call 在其 assistant 项后插入 {role:tool, tool_call_id, content:text}，返回插入个数。
// items 原地修改（.array append/insert）。
pub fn pairCalls(alloc: std.mem.Allocator, items: *std.json.Value, text: []const u8) !usize

// API 拒绝是否指向被编辑的历史（ModelError.rejects_transcript_edit 语义）：
// status==400 → true；status==422 → body 同时含 messages/input 定位与 schema 错误词；
// status==200 → body 含 validation_error/invalid_request_error 且指向 tool 配对错误。
pub fn rejectsTranscriptEdit(status: u16, body: []const u8) bool

// token 估算：JSON 序列化字符数 (chars+3)/4；image part（type=image_url/input_image/image）
// 数据剔除后按每图 1500 计。返回估算 token 数。
pub fn estimateTokens(alloc: std.mem.Allocator, items: std.json.Value) !u64

// mid-turn 保尾合并：edited_items + old_items[saved_len..]，新数组归 alloc。
pub fn mergeTail(alloc: std.mem.Allocator, edited: std.json.Value, old: std.json.Value, saved_len: usize) !std.json.Value
```

## 共同约定

- 新模块从 src/root.zig pub import；两任务都只加自己那一行 test import，冲突主线整合。
- 错误处理：解析类错误返回 error 不 panic；IO 错误上抛。内存谁分配谁释放，测试用 std.testing.allocator 查泄漏。
- T-3 测试起本地 std.http.Server（Io.net.IpAddress.listen 127.0.0.1 port 0，socket.address.getPort() 拿真实端口）驱动真 HTTP；不许 mock 掉传输层本身。
- 禁止改动：build.zig、src/main.zig、src/session.zig、src/provider.zig、src/bash.zig、docs/、tasks/、PLAN.md。越界先报 blocked。
