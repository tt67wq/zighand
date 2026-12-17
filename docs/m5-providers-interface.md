# M5 providers 接口契约（src/anthropic.zig + src/responses.zig，单写者：主线）

Anthropic Messages API 与 OpenAI Responses API 两个 provider 协议。参照
FreeHand `src/freehand/runtime/providers.py` @ f0e2395（语义照抄；websocket/
Copilot/stall-watch/socket-tracker 基础设施跳过）。Zig 0.17.1，只用 std。
**本契约的 pub 签名是硬约束，不得更改。**

## 总体架构

transcript 保持 native chat-completions shape（role/content/tool_calls/
tool_call_id），与现有 loop/compaction/imagefiles/session 全部兼容。协议转换
只发生在请求边界：chat items → 协议 wire 格式；回复统一组装成现有
`http.Reply{content,tool_calls,finish_reason,usage}`，agent 主循环不改。

CLI 新增 `--protocol chat|anthropic|responses`（默认 chat）。Config 加
`protocol: Protocol = .chat`。http.call 按 protocol 选端点与 headers：

| protocol | 端点 | 认证 header | 额外 header |
|---|---|---|---|
| chat | {base}/chat/completions | Authorization: Bearer | — |
| anthropic | {base}/messages | x-api-key: <key> | anthropic-version: 2023-06-01 |
| responses | {base}/responses | Authorization: Bearer | — |

## src/anthropic.zig

```zig
pub const Protocol = enum { chat, anthropic, responses }; // 放 http.zig 或独立,主线定

/// chat items → Anthropic messages（providers.py to_anthropic 1754-1787 的
/// chat 直转版;FreeHand 经 responses 中转,这里直接转,语义等价）。
/// 规则:
/// - system/developer role → {role:"system", content:<plain text>}（不 push 合并）
/// - user/assistant 的 content parts → blocks:text/input_text/output_text→text,
///   image_url/input_image→image source(data URL→base64,zighand-image:→url,
///   其它→text 占位),refusal→text
/// - assistant.tool_calls[] → tool_use blocks{id,name,input:json.loads(arguments)||{}}
/// - tool role → user message 的 tool_result block{tool_use_id,content}
/// - 连续 assistant push 合并进上一条 assistant;空 blocks 不 push
/// - tool id 规范化 _anthropic_id(1711-1722):^[a-zA-Z0-9_-]{1,64}$ 保留,
///   否则 stem(非法字符→_,截48,strip_) + "_" + sha256(raw)[:12],截64;映射稳定
/// 返回 Value(.array),所有字符串/容器独立分配,调用方 freeValue。
pub fn toAnthropic(alloc: Allocator, items: []const Value) !Value;

/// Anthropic 请求体（params 1478-1507 简化版,无 accounts/deployment/thinking
/// 自适应——ZigHand 无 reasoning_effort 配置,固定 max_tokens=8192）。
/// {model, max_tokens:8192, system:<prompt>, messages:toAnthropic(items),
///  tools:[{name,description,input_schema}], stream:true}
/// joined_results(1412-1426):连续纯 tool_result user 消息合并为一条。
/// sendable(1383-1409):丢空 text block、无 signature 的 thinking、空 content 消息。
pub fn requestBody(alloc: Allocator, model: []const u8, prompt: []const u8, items: Value) !Value;

/// Anthropic SSE reducer。accept 消费一个已帧化 data payload。
/// 事件:message_start(usage.input_tokens/cache_*)、content_block_start
/// (index→type:text/tool_use/thinking)、content_block_delta(text_delta→content
/// 增量;input_json_delta.partial_json→对应 tool_use 的 arguments 累积;
/// thinking_delta 忽略)、content_block_stop、message_delta(stop_reason,
/// usage.output_tokens)、message_stop(完成标志)、ping(忽略)、error(api_error)。
/// finish() 组装 Reply:content=所有 text block 拼接,tool_calls=tool_use blocks
/// (arguments=累积的 partial_json,空则"{}"),finish_reason=stop_reason,
/// usage: input=input_tokens+cache_read+cache_creation, cached=cache_read,
/// output=output_tokens。无 message_stop → StreamInterrupted 语义(由 http 层判)。
pub const Reducer = struct {
    pub fn init(alloc: Allocator) Reducer;
    pub fn deinit(self: *Reducer) void;
    pub fn accept(self: *Reducer, data: []const u8) !void; // error.InvalidChunk
    pub fn finish(self: *Reducer) !Reply; // 借用 http.Reply 形状或自有,主线定
    pub fn stopped(self: *const Reducer) bool;
};

/// 非流式 JSON 回复组装(content blocks → Reply),usage 映射同上。
pub fn assembleJson(alloc: Allocator, body: []const u8) !Reply;
```

## src/responses.zig

```zig
/// chat items → Responses input items（chat_to_responses 1888-1910）:
/// - system/developer → {type:"message",role:"developer",content:[input_text]}
/// - user → {type:"message",role:"user",content:[input_text/input_image]}
///   (str→input_text;parts 经 _responses_parts 1790-1810)
/// - assistant → text 非空先出 {type:"message",role:"assistant",
///   content:[output_text]},再每个 tool_call 出 {type:"function_call",
///   call_id,name,arguments}
/// - tool → {type:"function_call_output",call_id,output:str||plain}
/// 输出 item 不带 id(UNSENT_ID 295-298:store=false 时 id 跨连接被拒)。
pub fn toResponses(alloc: Allocator, items: []const Value) !Value;

/// Responses 请求体（body 307-327 简化版）:
/// {model, instructions:<prompt>, input:toResponses(items),
///  tools:[{type:"function",name,description,parameters,strict:false}],
///  parallel_tool_calls:true, store:false, stream:true}
/// (reasoning/include/service_tier/prompt_cache_key 跳过——无对应配置)
pub fn requestBody(alloc: Allocator, model: []const u8, prompt: []const u8, items: Value) !Value;

/// Responses SSE reducer（read_stream 103-130）:
/// - response.output_item.done:收集 (output_index,item)
/// - response.completed/response.incomplete:final=response 对象,
///   output=按 output_index 排序的收集 items;完成
/// - response.failed:error(response.error);error 事件同理
/// - [DONE]:结束;其它事件(output_text.delta/function_call_arguments.delta/
///   created/in_progress)忽略——items 只从 output_item.done 取完整项
/// - 流结束无 completed → StreamInterrupted
/// finish() 组装 Reply:output 中 message→content 拼接(output_text/text),
/// function_call→tool_calls{id:call_id,name,arguments},
/// usage: input_tokens/output_tokens/total_tokens,
/// finish_reason=status(completed→"stop",incomplete→"length")。
pub const Reducer = struct { /* 同 anthropic 形状 */ };

/// 非流式 JSON 回复:status completed/incomplete + output list → Reply。
pub fn assembleJson(alloc: Allocator, body: []const u8) !Reply;
```

## 语义要点

1. **转换只在边界**:transcript/compaction/imagefiles/session 全部继续用 chat
   shape。imagefiles.outgoing 已把 zighand-image: 展开成 data URL,anthropic
   转换把 data URL 拆成 base64 source,responses 转换保留 data URL 字符串。
2. **tool id 规范化**:anthropic 拒绝 ^[a-zA-Z0-9_-]{1,64}$ 之外的 id;映射在
   一次请求内稳定(同一 raw id 始终映射同一结果)。chat 的 call_xxx 天然合法。
3. **usage 映射**:anthropic input_tokens 不含 cache,要加 cache_read+cache_creation;
   responses 直接用 input_tokens/output_tokens。cached_tokens:anthropic=cache_read,
   responses=input_tokens_details.cached_tokens。
4. **错误分类沿用 http.Result**:api_error(非200/流内 error)/failed(ConnectionFailed/
   StreamInterrupted/InvalidResponse)。anthropic 流无 message_stop、responses 流无
   completed 都算 StreamInterrupted(可重试)。
5. **跳过**:websocket steering、Copilot、keepalive、cache_points/cache_control
   (prompt cache 断点优化)、thinking/reasoning 配置、materialize_images(zighand
   的 imagefiles 已在边界展开)、accounts/deployment。这些是 FreeHand 的生产
   优化,不影响协议正确性。

## 验收

- `zig test src/anthropic_contract_test.zig` 与 `zig test src/responses_contract_test.zig`
  单独绿(红测试先提交)。转换规则逐条覆盖(含 id 规范化、joined_results、空 content)。
- 真二进制 e2e:tests/e2e_anthropic.zig + tests/e2e_responses.zig,mock SSE 服务器
  各跑通 bash 任务;现有 chat e2e 不回归。
- 真实模型冒烟:█[PROVIDER CREDENTIAL REDACTED]█ qwen4-max 原生 /v1/messages(anthropic 协议)跑 bash 任务。
