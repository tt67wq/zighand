//! M5 responses contract tests. Contract: docs/m5-providers-interface.md.
//! RED until src/responses.zig exists. Semantics follow FreeHand providers.py
//! @ f0e2395 (chat_to_responses 1888-1910, _responses_parts 1790-1810,
//! body 307-327, read_stream 103-130, digest 247-267, UNSENT_ID 295-298).
const std = @import("std");
const responses = @import("responses.zig");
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

// ---------------------------------------------------------------- toResponses

test "toResponses: user string becomes a message with input_text" {
    const alloc = std.testing.allocator;
    var v = try items(alloc,
        \\[{"role":"user","content":"hello"}]
    );
    defer freeValue(alloc, &v);
    var out = try responses.toResponses(alloc, v.array.items);
    defer freeValue(alloc, &out);
    try std.testing.expectEqual(@as(usize, 1), out.array.items.len);
    const m = out.array.items[0];
    try std.testing.expectEqualStrings("message", getStr(m, "type").?);
    try std.testing.expectEqualStrings("user", getStr(m, "role").?);
    const parts = m.object.get("content").?.array.items;
    try std.testing.expectEqual(@as(usize, 1), parts.len);
    try std.testing.expectEqualStrings("input_text", getStr(parts[0], "type").?);
    try std.testing.expectEqualStrings("hello", getStr(parts[0], "text").?);
}

test "toResponses: system becomes developer message" {
    const alloc = std.testing.allocator;
    var v = try items(alloc,
        \\[{"role":"system","content":"be helpful"}]
    );
    defer freeValue(alloc, &v);
    var out = try responses.toResponses(alloc, v.array.items);
    defer freeValue(alloc, &out);
    const m = out.array.items[0];
    try std.testing.expectEqualStrings("message", getStr(m, "type").?);
    try std.testing.expectEqualStrings("developer", getStr(m, "role").?);
    try std.testing.expectEqualStrings("input_text", getStr(m.object.get("content").?.array.items[0], "type").?);
}

test "toResponses: assistant text then tool_calls become output_text message + function_call items" {
    const alloc = std.testing.allocator;
    var v = try items(alloc,
        \\[{"role":"assistant","content":"let me check","tool_calls":[{"id":"call_1","type":"function","function":{"name":"bash","arguments":"{\"command\":\"ls\"}"}}]}]
    );
    defer freeValue(alloc, &v);
    var out = try responses.toResponses(alloc, v.array.items);
    defer freeValue(alloc, &out);
    try std.testing.expectEqual(@as(usize, 2), out.array.items.len);
    const msg = out.array.items[0];
    try std.testing.expectEqualStrings("message", getStr(msg, "type").?);
    try std.testing.expectEqualStrings("assistant", getStr(msg, "role").?);
    try std.testing.expectEqualStrings("output_text", getStr(msg.object.get("content").?.array.items[0], "type").?);
    try std.testing.expectEqualStrings("let me check", getStr(msg.object.get("content").?.array.items[0], "text").?);
    const fc = out.array.items[1];
    try std.testing.expectEqualStrings("function_call", getStr(fc, "type").?);
    try std.testing.expectEqualStrings("call_1", getStr(fc, "call_id").?);
    try std.testing.expectEqualStrings("bash", getStr(fc, "name").?);
    try std.testing.expectEqualStrings("{\"command\":\"ls\"}", getStr(fc, "arguments").?);
}

test "toResponses: assistant with only tool_calls emits no message item" {
    const alloc = std.testing.allocator;
    var v = try items(alloc,
        \\[{"role":"assistant","content":"","tool_calls":[{"id":"call_1","type":"function","function":{"name":"bash","arguments":"{}"}}]}]
    );
    defer freeValue(alloc, &v);
    var out = try responses.toResponses(alloc, v.array.items);
    defer freeValue(alloc, &out);
    try std.testing.expectEqual(@as(usize, 1), out.array.items.len);
    try std.testing.expectEqualStrings("function_call", getStr(out.array.items[0], "type").?);
}

test "toResponses: tool role becomes function_call_output" {
    const alloc = std.testing.allocator;
    var v = try items(alloc,
        \\[{"role":"tool","tool_call_id":"call_1","content":"output"}]
    );
    defer freeValue(alloc, &v);
    var out = try responses.toResponses(alloc, v.array.items);
    defer freeValue(alloc, &out);
    const o = out.array.items[0];
    try std.testing.expectEqualStrings("function_call_output", getStr(o, "type").?);
    try std.testing.expectEqualStrings("call_1", getStr(o, "call_id").?);
    try std.testing.expectEqualStrings("output", getStr(o, "output").?);
}

test "toResponses: image_url part becomes input_image with the URL string" {
    const alloc = std.testing.allocator;
    var v = try items(alloc,
        \\[{"role":"user","content":[{"type":"image_url","image_url":{"url":"data:image/png;base64,aGk="}}]}]
    );
    defer freeValue(alloc, &v);
    var out = try responses.toResponses(alloc, v.array.items);
    defer freeValue(alloc, &out);
    const parts = out.array.items[0].object.get("content").?.array.items;
    try std.testing.expectEqual(@as(usize, 1), parts.len);
    try std.testing.expectEqualStrings("input_image", getStr(parts[0], "type").?);
    try std.testing.expectEqualStrings("data:image/png;base64,aGk=", getStr(parts[0], "image_url").?);
}

test "toResponses: empty user content produces no item" {
    const alloc = std.testing.allocator;
    var v = try items(alloc,
        \\[{"role":"user","content":""},
        \\ {"role":"user","content":"hi"}]
    );
    defer freeValue(alloc, &v);
    var out = try responses.toResponses(alloc, v.array.items);
    defer freeValue(alloc, &out);
    try std.testing.expectEqual(@as(usize, 1), out.array.items.len);
}

// ---------------------------------------------------------------- requestBody

test "requestBody: instructions, input, tools function shape, store false, stream true" {
    const alloc = std.testing.allocator;
    var v = try items(alloc,
        \\[{"role":"user","content":"run ls"}]
    );
    defer freeValue(alloc, &v);
    var body = try responses.requestBody(alloc, "gpt-x", "system prompt", v);
    defer freeValue(alloc, &body);
    try std.testing.expectEqualStrings("gpt-x", getStr(body, "model").?);
    try std.testing.expectEqualStrings("system prompt", getStr(body, "instructions").?);
    try std.testing.expect(!body.object.get("store").?.bool);
    try std.testing.expect(body.object.get("stream").?.bool);
    try std.testing.expect(body.object.get("parallel_tool_calls").?.bool);
    const input = body.object.get("input").?.array.items;
    try std.testing.expectEqual(@as(usize, 1), input.len);
    const tools = body.object.get("tools").?.array.items;
    try std.testing.expectEqual(@as(usize, 1), tools.len);
    try std.testing.expectEqualStrings("function", getStr(tools[0], "type").?);
    try std.testing.expectEqualStrings("bash", getStr(tools[0], "name").?);
    try std.testing.expect(tools[0].object.get("parameters").? == .object);
}

// ---------------------------------------------------------------- SSE reducer

const SSE_TEXT =
    \\{"type":"response.created","response":{"id":"resp_1","status":"in_progress"}}
    \\
    \\{"type":"response.output_item.added","output_index":0,"item":{"type":"message","role":"assistant"}}
    \\
    \\{"type":"response.output_text.delta","output_index":0,"delta":"Hel"}
    \\
    \\{"type":"response.output_text.delta","output_index":0,"delta":"lo"}}
    \\
    \\{"type":"response.output_item.done","output_index":0,"item":{"type":"message","role":"assistant","content":[{"type":"output_text","text":"Hello"}]}}
    \\
    \\{"type":"response.completed","response":{"id":"resp_1","status":"completed","usage":{"input_tokens":10,"output_tokens":7,"input_tokens_details":{"cached_tokens":4}}}}
;

test "reducer: output_item.done supplies the message; completed supplies usage" {
    const alloc = std.testing.allocator;
    var r = responses.Reducer.init(alloc);
    defer r.deinit();
    var lines = std.mem.splitScalar(u8, SSE_TEXT, '\n');
    while (lines.next()) |line| {
        if (line.len == 0) continue;
        try r.accept(line);
    }
    try std.testing.expect(r.stopped());
    var reply = try r.finish();
    defer responses.freeReply(alloc, &reply);
    try std.testing.expectEqualStrings("Hello", reply.content.?);
    try std.testing.expectEqual(@as(usize, 0), reply.tool_calls.len);
    try std.testing.expectEqualStrings("stop", reply.finish_reason.?);
    try std.testing.expectEqual(@as(u64, 10), reply.usage.input_tokens);
    try std.testing.expectEqual(@as(u64, 7), reply.usage.output_tokens);
    try std.testing.expectEqual(@as(u64, 4), reply.usage.cached_tokens);
}

const SSE_TOOL =
    \\{"type":"response.output_item.done","output_index":0,"item":{"type":"function_call","call_id":"call_abc","name":"bash","arguments":"{\"command\":\"ls\"}"}}
    \\
    \\{"type":"response.completed","response":{"status":"completed","usage":{"input_tokens":5,"output_tokens":3}}}
;

test "reducer: function_call item becomes a tool call" {
    const alloc = std.testing.allocator;
    var r = responses.Reducer.init(alloc);
    defer r.deinit();
    var lines = std.mem.splitScalar(u8, SSE_TOOL, '\n');
    while (lines.next()) |line| {
        if (line.len == 0) continue;
        try r.accept(line);
    }
    var reply = try r.finish();
    defer responses.freeReply(alloc, &reply);
    try std.testing.expectEqual(@as(usize, 1), reply.tool_calls.len);
    try std.testing.expectEqualStrings("call_abc", reply.tool_calls[0].id);
    try std.testing.expectEqualStrings("bash", reply.tool_calls[0].name);
    try std.testing.expectEqualStrings("{\"command\":\"ls\"}", reply.tool_calls[0].arguments);
}

const SSE_ORDER =
    \\{"type":"response.output_item.done","output_index":1,"item":{"type":"message","role":"assistant","content":[{"type":"output_text","text":"second"}]}}
    \\
    \\{"type":"response.output_item.done","output_index":0,"item":{"type":"message","role":"assistant","content":[{"type":"output_text","text":"first"}]}}
    \\
    \\{"type":"response.completed","response":{"status":"completed","usage":{}}}
;

test "reducer: items are ordered by output_index, not arrival" {
    const alloc = std.testing.allocator;
    var r = responses.Reducer.init(alloc);
    defer r.deinit();
    var lines = std.mem.splitScalar(u8, SSE_ORDER, '\n');
    while (lines.next()) |line| {
        if (line.len == 0) continue;
        try r.accept(line);
    }
    var reply = try r.finish();
    defer responses.freeReply(alloc, &reply);
    try std.testing.expectEqualStrings("firstsecond", reply.content.?);
}

test "reducer: incomplete status maps to length finish reason" {
    const alloc = std.testing.allocator;
    var r = responses.Reducer.init(alloc);
    defer r.deinit();
    try r.accept("{\"type\":\"response.incomplete\",\"response\":{\"status\":\"incomplete\",\"usage\":{}}}");
    try std.testing.expect(r.stopped());
    var reply = try r.finish();
    defer responses.freeReply(alloc, &reply);
    try std.testing.expectEqualStrings("length", reply.finish_reason.?);
}

test "reducer: stream without completed is not stopped" {
    const alloc = std.testing.allocator;
    var r = responses.Reducer.init(alloc);
    defer r.deinit();
    try r.accept("{\"type\":\"response.created\",\"response\":{\"status\":\"in_progress\"}}");
    try r.accept("{\"type\":\"response.output_text.delta\",\"delta\":\"partial\"}");
    try std.testing.expect(!r.stopped());
}

test "reducer: invalid JSON yields InvalidChunk and leaves state untouched" {
    const alloc = std.testing.allocator;
    var r = responses.Reducer.init(alloc);
    defer r.deinit();
    try std.testing.expectError(error.InvalidChunk, r.accept("not json"));
    try std.testing.expect(!r.stopped());
}

// ---------------------------------------------------------------- non-stream

test "assembleJson: completed response with output items" {
    const alloc = std.testing.allocator;
    const body =
        \\{"id":"resp_1","status":"completed",
        \\ "output":[{"type":"message","role":"assistant","content":[{"type":"output_text","text":"done"}]},
        \\           {"type":"function_call","call_id":"call_z","name":"bash","arguments":"{}"}],
        \\ "usage":{"input_tokens":8,"output_tokens":2}}
    ;
    var reply = try responses.assembleJson(alloc, body);
    defer responses.freeReply(alloc, &reply);
    try std.testing.expectEqualStrings("done", reply.content.?);
    try std.testing.expectEqual(@as(usize, 1), reply.tool_calls.len);
    try std.testing.expectEqualStrings("call_z", reply.tool_calls[0].id);
    try std.testing.expectEqualStrings("stop", reply.finish_reason.?);
    try std.testing.expectEqual(@as(u64, 8), reply.usage.input_tokens);
}
