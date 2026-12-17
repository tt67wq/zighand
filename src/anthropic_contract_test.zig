//! M5 anthropic contract tests. Contract: docs/m5-providers-interface.md.
//! RED until src/anthropic.zig exists. Semantics follow FreeHand providers.py
//! @ f0e2395 (to_anthropic 1754-1787, _anthropic_id 1711-1722, params 1478-1507,
//! joined_results 1412-1426, sendable 1383-1409, usage 1588-1593).
const std = @import("std");
const anthropic = @import("anthropic.zig");
const agent_mod = @import("agent.zig");

const Value = std.json.Value;
const freeValue = agent_mod.freeValue;

fn items(alloc: std.mem.Allocator, json: []const u8) !Value {
    var parsed = try std.json.parseFromSlice(Value, alloc, json, .{});
    defer parsed.deinit();
    return try cloneDeep(alloc, parsed.value);
}

fn cloneDeep(alloc: std.mem.Allocator, v: Value) !Value {
    switch (v) {
        .array => |a| {
            var out = std.json.Array.init(alloc);
            errdefer out.deinit();
            for (a.items) |it| try out.append(try cloneDeep(alloc, it));
            return .{ .array = out };
        },
        .object => |o| {
            var out: std.json.ObjectMap = .empty;
            errdefer out.deinit(alloc);
            var it = o.iterator();
            while (it.next()) |e| {
                try out.put(alloc, try alloc.dupe(u8, e.key_ptr.*), try cloneDeep(alloc, e.value_ptr.*));
            }
            return .{ .object = out };
        },
        .string => |s| return .{ .string = try alloc.dupe(u8, s) },
        .number_string => |s| return .{ .number_string = try alloc.dupe(u8, s) },
        else => return v,
    }
}

fn getStr(v: Value, key: []const u8) ?[]const u8 {
    if (v != .object) return null;
    const x = v.object.get(key) orelse return null;
    return if (x == .string) x.string else null;
}

// ---------------------------------------------------------------- toAnthropic

test "toAnthropic: user string content becomes a text block" {
    const alloc = std.testing.allocator;
    var v = try items(alloc,
        \\[{"role":"user","content":"hello"}]
    );
    defer freeValue(alloc, &v);
    var out = try anthropic.toAnthropic(alloc, v.array.items);
    defer freeValue(alloc, &out);
    try std.testing.expectEqual(@as(usize, 1), out.array.items.len);
    const m = out.array.items[0];
    try std.testing.expectEqualStrings("user", getStr(m, "role").?);
    const blocks = m.object.get("content").?.array.items;
    try std.testing.expectEqual(@as(usize, 1), blocks.len);
    try std.testing.expectEqualStrings("text", getStr(blocks[0], "type").?);
    try std.testing.expectEqualStrings("hello", getStr(blocks[0], "text").?);
}

test "toAnthropic: assistant tool_calls become tool_use blocks with parsed input" {
    const alloc = std.testing.allocator;
    var v = try items(alloc,
        \\[{"role":"assistant","content":"","tool_calls":[{"id":"call_abc123","type":"function","function":{"name":"bash","arguments":"{\"command\":\"ls\"}"}}]}]
    );
    defer freeValue(alloc, &v);
    var out = try anthropic.toAnthropic(alloc, v.array.items);
    defer freeValue(alloc, &out);
    try std.testing.expectEqual(@as(usize, 1), out.array.items.len);
    const m = out.array.items[0];
    try std.testing.expectEqualStrings("assistant", getStr(m, "role").?);
    const blocks = m.object.get("content").?.array.items;
    try std.testing.expectEqual(@as(usize, 1), blocks.len);
    try std.testing.expectEqualStrings("tool_use", getStr(blocks[0], "type").?);
    try std.testing.expectEqualStrings("call_abc123", getStr(blocks[0], "id").?);
    try std.testing.expectEqualStrings("bash", getStr(blocks[0], "name").?);
    const input = blocks[0].object.get("input").?;
    try std.testing.expectEqualStrings("ls", getStr(input, "command").?);
}

test "toAnthropic: invalid tool arguments JSON becomes empty input object" {
    const alloc = std.testing.allocator;
    var v = try items(alloc,
        \\[{"role":"assistant","content":"","tool_calls":[{"id":"call_x","type":"function","function":{"name":"bash","arguments":"not json"}}]}]
    );
    defer freeValue(alloc, &v);
    var out = try anthropic.toAnthropic(alloc, v.array.items);
    defer freeValue(alloc, &out);
    const blocks = out.array.items[0].object.get("content").?.array.items;
    const input = blocks[0].object.get("input").?;
    try std.testing.expect(input == .object);
    try std.testing.expectEqual(@as(usize, 0), input.object.count());
}

test "toAnthropic: tool role becomes user tool_result block" {
    const alloc = std.testing.allocator;
    var v = try items(alloc,
        \\[{"role":"tool","tool_call_id":"call_abc123","content":"output text"}]
    );
    defer freeValue(alloc, &v);
    var out = try anthropic.toAnthropic(alloc, v.array.items);
    defer freeValue(alloc, &out);
    try std.testing.expectEqual(@as(usize, 1), out.array.items.len);
    const m = out.array.items[0];
    try std.testing.expectEqualStrings("user", getStr(m, "role").?);
    const blocks = m.object.get("content").?.array.items;
    try std.testing.expectEqualStrings("tool_result", getStr(blocks[0], "type").?);
    try std.testing.expectEqualStrings("call_abc123", getStr(blocks[0], "tool_use_id").?);
    try std.testing.expectEqualStrings("output text", getStr(blocks[0], "content").?);
}

test "toAnthropic: consecutive assistant messages merge; user does not merge into assistant" {
    const alloc = std.testing.allocator;
    var v = try items(alloc,
        \\[{"role":"assistant","content":"first"},
        \\ {"role":"assistant","content":"second"},
        \\ {"role":"user","content":"question"}]
    );
    defer freeValue(alloc, &v);
    var out = try anthropic.toAnthropic(alloc, v.array.items);
    defer freeValue(alloc, &out);
    try std.testing.expectEqual(@as(usize, 2), out.array.items.len);
    const first_blocks = out.array.items[0].object.get("content").?.array.items;
    try std.testing.expectEqual(@as(usize, 2), first_blocks.len);
    try std.testing.expectEqualStrings("first", getStr(first_blocks[0], "text").?);
    try std.testing.expectEqualStrings("second", getStr(first_blocks[1], "text").?);
    try std.testing.expectEqualStrings("user", getStr(out.array.items[1], "role").?);
}

test "toAnthropic: system role stays a system message with plain text" {
    const alloc = std.testing.allocator;
    var v = try items(alloc,
        \\[{"role":"system","content":"be helpful"},
        \\ {"role":"user","content":"hi"}]
    );
    defer freeValue(alloc, &v);
    var out = try anthropic.toAnthropic(alloc, v.array.items);
    defer freeValue(alloc, &out);
    try std.testing.expectEqual(@as(usize, 2), out.array.items.len);
    try std.testing.expectEqualStrings("system", getStr(out.array.items[0], "role").?);
    try std.testing.expectEqualStrings("be helpful", getStr(out.array.items[0], "content").?);
}

test "toAnthropic: data URL image becomes base64 source; zighand-image ref becomes url source" {
    const alloc = std.testing.allocator;
    var v = try items(alloc,
        \\[{"role":"user","content":[
        \\  {"type":"text","text":"look"},
        \\  {"type":"image_url","image_url":{"url":"data:image/png;base64,aGVsbG8="}},
        \\  {"type":"image_url","image_url":{"url":"zighand-image:abcd1234"}}]}]
    );
    defer freeValue(alloc, &v);
    var out = try anthropic.toAnthropic(alloc, v.array.items);
    defer freeValue(alloc, &out);
    const blocks = out.array.items[0].object.get("content").?.array.items;
    try std.testing.expectEqual(@as(usize, 3), blocks.len);
    const img1 = blocks[1];
    try std.testing.expectEqualStrings("image", getStr(img1, "type").?);
    const src1 = img1.object.get("source").?;
    try std.testing.expectEqualStrings("base64", getStr(src1, "type").?);
    try std.testing.expectEqualStrings("image/png", getStr(src1, "media_type").?);
    try std.testing.expectEqualStrings("aGVsbG8=", getStr(src1, "data").?);
    const src2 = blocks[2].object.get("source").?;
    try std.testing.expectEqualStrings("url", getStr(src2, "type").?);
    try std.testing.expectEqualStrings("zighand-image:abcd1234", getStr(src2, "url").?);
}

test "toAnthropic: non-data non-zighand image URL degrades to a text placeholder" {
    const alloc = std.testing.allocator;
    var v = try items(alloc,
        \\[{"role":"user","content":[{"type":"image_url","image_url":{"url":"https://example.com/x.png"}}]}]
    );
    defer freeValue(alloc, &v);
    var out = try anthropic.toAnthropic(alloc, v.array.items);
    defer freeValue(alloc, &out);
    const blocks = out.array.items[0].object.get("content").?.array.items;
    try std.testing.expectEqual(@as(usize, 1), blocks.len);
    try std.testing.expectEqualStrings("text", getStr(blocks[0], "type").?);
}

test "toAnthropic: tool id outside the allowed charset is normalized deterministically" {
    const alloc = std.testing.allocator;
    var v = try items(alloc,
        \\[{"role":"assistant","content":"","tool_calls":[{"id":"call|bad.id.with.dots","type":"function","function":{"name":"bash","arguments":"{}"}}]},
        \\ {"role":"tool","tool_call_id":"call|bad.id.with.dots","content":"ok"}]
    );
    defer freeValue(alloc, &v);
    var out = try anthropic.toAnthropic(alloc, v.array.items);
    defer freeValue(alloc, &out);
    const use_id = getStr(out.array.items[0].object.get("content").?.array.items[0], "id").?;
    const result_id = getStr(out.array.items[1].object.get("content").?.array.items[0], "tool_use_id").?;
    // Same raw id maps to the same normalized id on both sides.
    try std.testing.expectEqualStrings(use_id, result_id);
    try std.testing.expect(use_id.len <= 64);
    for (use_id) |c| {
        try std.testing.expect(std.ascii.isAlphanumeric(c) or c == '_' or c == '-');
    }
    try std.testing.expect(!std.mem.eql(u8, use_id, "call|bad.id.with.dots"));
}

test "toAnthropic: empty assistant content produces no message" {
    const alloc = std.testing.allocator;
    var v = try items(alloc,
        \\[{"role":"assistant","content":""},
        \\ {"role":"user","content":"hi"}]
    );
    defer freeValue(alloc, &v);
    var out = try anthropic.toAnthropic(alloc, v.array.items);
    defer freeValue(alloc, &out);
    try std.testing.expectEqual(@as(usize, 1), out.array.items.len);
    try std.testing.expectEqualStrings("user", getStr(out.array.items[0], "role").?);
}

// ---------------------------------------------------------------- requestBody

test "requestBody: shape, system prompt, tools input_schema, joined results" {
    const alloc = std.testing.allocator;
    var v = try items(alloc,
        \\[{"role":"user","content":"run ls"},
        \\ {"role":"assistant","content":"","tool_calls":[{"id":"call_1","type":"function","function":{"name":"bash","arguments":"{}"}},{"id":"call_2","type":"function","function":{"name":"bash","arguments":"{}"}}]},
        \\ {"role":"tool","tool_call_id":"call_1","content":"out1"},
        \\ {"role":"tool","tool_call_id":"call_2","content":"out2"}]
    );
    defer freeValue(alloc, &v);
    var body = try anthropic.requestBody(alloc, "claude-x", "system prompt", v);
    defer freeValue(alloc, &body);
    try std.testing.expectEqualStrings("claude-x", getStr(body, "model").?);
    try std.testing.expectEqualStrings("system prompt", getStr(body, "system").?);
    try std.testing.expect(body.object.get("max_tokens").? == .integer);
    try std.testing.expect(body.object.get("stream").?.bool);
    const msgs = body.object.get("messages").?.array.items;
    // user + assistant + ONE joined user tool_result message
    try std.testing.expectEqual(@as(usize, 3), msgs.len);
    const joined = msgs[2].object.get("content").?.array.items;
    try std.testing.expectEqual(@as(usize, 2), joined.len);
    try std.testing.expectEqualStrings("tool_result", getStr(joined[0], "type").?);
    try std.testing.expectEqualStrings("tool_result", getStr(joined[1], "type").?);
    const tools = body.object.get("tools").?.array.items;
    try std.testing.expectEqual(@as(usize, 1), tools.len);
    try std.testing.expectEqualStrings("bash", getStr(tools[0], "name").?);
    try std.testing.expect(tools[0].object.get("input_schema").? == .object);
}

// ---------------------------------------------------------------- SSE reducer

const SSE_BASIC =
    \\{"type":"message_start","message":{"usage":{"input_tokens":10,"cache_read_input_tokens":4,"cache_creation_input_tokens":2}}}
    \\
    \\{"type":"content_block_start","index":0,"content_block":{"type":"text","text":""}}
    \\
    \\{"type":"content_block_delta","index":0,"delta":{"type":"text_delta","text":"Hel"}}
    \\
    \\{"type":"content_block_delta","index":0,"delta":{"type":"text_delta","text":"lo"}}
    \\
    \\{"type":"content_block_stop","index":0}
    \\
    \\{"type":"message_delta","delta":{"stop_reason":"end_turn"},"usage":{"output_tokens":7}}
    \\
    \\{"type":"message_stop"}
;

test "reducer: text deltas assemble content; usage adds cache tokens; stop reason kept" {
    const alloc = std.testing.allocator;
    var r = anthropic.Reducer.init(alloc);
    defer r.deinit();
    var lines = std.mem.splitScalar(u8, SSE_BASIC, '\n');
    while (lines.next()) |line| {
        if (line.len == 0) continue;
        try r.accept(line);
    }
    try std.testing.expect(r.stopped());
    var reply = try r.finish();
    defer anthropic.freeReply(alloc, &reply);
    try std.testing.expectEqualStrings("Hello", reply.content.?);
    try std.testing.expectEqual(@as(usize, 0), reply.tool_calls.len);
    try std.testing.expectEqualStrings("end_turn", reply.finish_reason.?);
    try std.testing.expectEqual(@as(u64, 16), reply.usage.input_tokens); // 10+4+2
    try std.testing.expectEqual(@as(u64, 4), reply.usage.cached_tokens);
    try std.testing.expectEqual(@as(u64, 7), reply.usage.output_tokens);
}

const SSE_TOOL =
    \\{"type":"message_start","message":{"usage":{"input_tokens":5}}}
    \\
    \\{"type":"content_block_start","index":0,"content_block":{"type":"tool_use","id":"call_t1","name":"bash","input":{}}}
    \\
    \\{"type":"content_block_delta","index":0,"delta":{"type":"input_json_delta","partial_json":"{\"comm"}}
    \\
    \\{"type":"content_block_delta","index":0,"delta":{"type":"input_json_delta","partial_json":"and\":\"ls\"}"}}
    \\
    \\{"type":"content_block_stop","index":0}
    \\
    \\{"type":"message_delta","delta":{"stop_reason":"tool_use"},"usage":{"output_tokens":3}}
    \\
    \\{"type":"message_stop"}
;

test "reducer: input_json_delta fragments accumulate into complete arguments" {
    const alloc = std.testing.allocator;
    var r = anthropic.Reducer.init(alloc);
    defer r.deinit();
    var lines = std.mem.splitScalar(u8, SSE_TOOL, '\n');
    while (lines.next()) |line| {
        if (line.len == 0) continue;
        try r.accept(line);
    }
    var reply = try r.finish();
    defer anthropic.freeReply(alloc, &reply);
    try std.testing.expectEqual(@as(usize, 1), reply.tool_calls.len);
    try std.testing.expectEqualStrings("call_t1", reply.tool_calls[0].id);
    try std.testing.expectEqualStrings("bash", reply.tool_calls[0].name);
    try std.testing.expectEqualStrings("{\"command\":\"ls\"}", reply.tool_calls[0].arguments);
    try std.testing.expectEqualStrings("tool_use", reply.finish_reason.?);
}

test "reducer: ping and thinking deltas are ignored; error event is InvalidChunk-free api error path" {
    const alloc = std.testing.allocator;
    var r = anthropic.Reducer.init(alloc);
    defer r.deinit();
    try r.accept("{\"type\":\"ping\"}");
    try r.accept("{\"type\":\"content_block_start\",\"index\":0,\"content_block\":{\"type\":\"thinking\",\"thinking\":\"\"}}");
    try r.accept("{\"type\":\"content_block_delta\",\"index\":0,\"delta\":{\"type\":\"thinking_delta\",\"thinking\":\"hmm\"}}");
    try r.accept("{\"type\":\"content_block_stop\",\"index\":0}");
    try std.testing.expect(!r.stopped());
}

test "reducer: stream without message_stop is not stopped" {
    const alloc = std.testing.allocator;
    var r = anthropic.Reducer.init(alloc);
    defer r.deinit();
    try r.accept("{\"type\":\"message_start\",\"message\":{\"usage\":{\"input_tokens\":1}}}");
    try r.accept("{\"type\":\"content_block_start\",\"index\":0,\"content_block\":{\"type\":\"text\",\"text\":\"\"}}");
    try r.accept("{\"type\":\"content_block_delta\",\"index\":0,\"delta\":{\"type\":\"text_delta\",\"text\":\"partial\"}}");
    try std.testing.expect(!r.stopped());
}

test "reducer: invalid JSON yields InvalidChunk and leaves state untouched" {
    const alloc = std.testing.allocator;
    var r = anthropic.Reducer.init(alloc);
    defer r.deinit();
    try std.testing.expectError(error.InvalidChunk, r.accept("not json"));
    try std.testing.expect(!r.stopped());
}

// ---------------------------------------------------------------- non-stream JSON

test "assembleJson: content blocks and usage from a non-streamed message" {
    const alloc = std.testing.allocator;
    const body =
        \\{"id":"msg_1","type":"message","role":"assistant","stop_reason":"end_turn",
        \\ "content":[{"type":"text","text":"done"}],
        \\ "usage":{"input_tokens":8,"cache_read_input_tokens":1,"cache_creation_input_tokens":0,"output_tokens":2}}
    ;
    var reply = try anthropic.assembleJson(alloc, body);
    defer anthropic.freeReply(alloc, &reply);
    try std.testing.expectEqualStrings("done", reply.content.?);
    try std.testing.expectEqualStrings("end_turn", reply.finish_reason.?);
    try std.testing.expectEqual(@as(u64, 9), reply.usage.input_tokens);
    try std.testing.expectEqual(@as(u64, 2), reply.usage.output_tokens);
}
