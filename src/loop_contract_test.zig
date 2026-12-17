const std = @import("std");
const loop = @import("loop.zig");
const provider = @import("provider.zig");

// T-4 red tests: pure loop logic over chat-completions-shaped json items.

fn parse(alloc: std.mem.Allocator, text: []const u8) !std.json.Parsed(std.json.Value) {
    return std.json.parseFromSlice(std.json.Value, alloc, text, .{});
}

fn freeValue(alloc: std.mem.Allocator, v: *std.json.Value) void {
    switch (v.*) {
        .array => |*a| {
            for (a.items) |*it| freeValue(alloc, it);
            a.deinit();
        },
        .object => |*o| {
            var it = o.iterator();
            while (it.next()) |e| {
                alloc.free(e.key_ptr.*);
                freeValue(alloc, e.value_ptr);
            }
            o.deinit(alloc);
        },
        .string => |s| alloc.free(s),
        .number_string => |s| alloc.free(s),
        else => {},
    }
}

test "buildMessages prepends system, fixes null assistant content, skips empty assistant" {
    const alloc = std.testing.allocator;
    var items = try parse(alloc,
        \\{"items":[
        \\  {"role":"user","content":"hi"},
        \\  {"role":"assistant","content":null,"tool_calls":[{"id":"c1","type":"function","function":{"name":"bash","arguments":"{}"}}]},
        \\  {"role":"tool","tool_call_id":"c1","content":"out"},
        \\  {"role":"assistant","content":""},
        \\  {"role":"assistant","content":"bye"}
        \\]}
    );
    defer items.deinit();
    const arr = items.value.object.get("items").?;

    var msgs = try loop.buildMessages(alloc, "PROMPT", arr);
    defer freeValue(alloc, &msgs);
    const list = msgs.array.items;
    // system + user + assistant(tool_calls) + tool + assistant(bye); empty assistant dropped.
    try std.testing.expectEqual(@as(usize, 5), list.len);
    try std.testing.expectEqualStrings("system", list[0].object.get("role").?.string);
    try std.testing.expectEqualStrings("PROMPT", list[0].object.get("content").?.string);
    try std.testing.expectEqualStrings("", list[2].object.get("content").?.string);
    try std.testing.expectEqualStrings("bye", list[4].object.get("content").?.string);
}

test "toolSpecs advertises exactly one bash function with required command and description" {
    const alloc = std.testing.allocator;
    var specs = try loop.toolSpecs(alloc);
    defer freeValue(alloc, &specs);
    try std.testing.expectEqual(@as(usize, 1), specs.array.items.len);
    const t = specs.array.items[0].object;
    try std.testing.expectEqualStrings("function", t.get("type").?.string);
    const f = t.get("function").?.object;
    try std.testing.expectEqualStrings("bash", f.get("name").?.string);
    const params = f.get("parameters").?.object;
    const props = params.get("properties").?.object;
    try std.testing.expect(props.get("command") != null);
    try std.testing.expect(props.get("timeout_s") != null);
    try std.testing.expect(props.get("description") != null);
    const req = params.get("required").?.array.items;
    var has_command = false;
    var has_description = false;
    for (req) |r| {
        if (std.mem.eql(u8, r.string, "command")) has_command = true;
        if (std.mem.eql(u8, r.string, "description")) has_description = true;
    }
    try std.testing.expect(has_command and has_description);
    try std.testing.expectEqual(false, params.get("additionalProperties").?.bool);
}

test "requestBody carries model, messages, tools, stream and include_usage" {
    const alloc = std.testing.allocator;
    var items = try parse(alloc,
        \\{"items":[{"role":"user","content":"t"}]}
        \\
    );
    defer items.deinit();
    var body = try loop.requestBody(alloc, "test-model", "P", items.value.object.get("items").?);
    defer freeValue(alloc, &body);
    const o = body.object;
    try std.testing.expectEqualStrings("test-model", o.get("model").?.string);
    try std.testing.expectEqual(true, o.get("stream").?.bool);
    try std.testing.expectEqual(true, o.get("stream_options").?.object.get("include_usage").?.bool);
    try std.testing.expect(o.get("messages").?.array.items.len >= 2);
    try std.testing.expectEqual(@as(usize, 1), o.get("tools").?.array.items.len);
}

test "assistantItem keeps null content with calls and empty string without" {
    const alloc = std.testing.allocator;
    const calls = [_]provider.ToolCall{.{ .id = "c1", .name = "bash", .arguments = "{\"command\":\"ls\"}" }};
    var with_calls = try loop.assistantItem(alloc, .{ .content = null, .tool_calls = &calls });
    defer freeValue(alloc, &with_calls);
    try std.testing.expect(with_calls.object.get("content").? == .null);
    const tc = with_calls.object.get("tool_calls").?.array.items;
    try std.testing.expectEqual(@as(usize, 1), tc.len);
    try std.testing.expectEqualStrings("c1", tc[0].object.get("id").?.string);
    try std.testing.expectEqualStrings("function", tc[0].object.get("type").?.string);
    try std.testing.expectEqualStrings("bash", tc[0].object.get("function").?.object.get("name").?.string);

    var no_calls = try loop.assistantItem(alloc, .{ .content = null, .tool_calls = &.{} });
    defer freeValue(alloc, &no_calls);
    try std.testing.expectEqualStrings("", no_calls.object.get("content").?.string);
    try std.testing.expect(no_calls.object.get("tool_calls") == null);
}

test "invalidArguments catches non-object, missing command and bad timeout" {
    const alloc = std.testing.allocator;
    var ok = try parse(alloc,
        \\{"command":"ls","timeout_s":30}
        \\
    );
    defer ok.deinit();
    try std.testing.expect((try loop.invalidArguments(alloc, "bash", ok.value)) == null);

    var str_timeout = try parse(alloc,
        \\{"command":"ls","timeout_s":"45"}
        \\
    );
    defer str_timeout.deinit();
    try std.testing.expect((try loop.invalidArguments(alloc, "bash", str_timeout.value)) == null);

    var missing = try parse(alloc,
        \\{"timeout_s":30}
        \\
    );
    defer missing.deinit();
    const m1 = (try loop.invalidArguments(alloc, "bash", missing.value)).?;
    defer alloc.free(m1);
    try std.testing.expect(std.mem.indexOf(u8, m1, "command") != null);

    var not_obj = try parse(alloc,
        \\"just a string"
        \\
    );
    defer not_obj.deinit();
    const m2 = (try loop.invalidArguments(alloc, "bash", not_obj.value)).?;
    defer alloc.free(m2);
    try std.testing.expect(m2.len > 0);

    var bad_t = try parse(alloc,
        \\{"command":"ls","timeout_s":"soon"}
        \\
    );
    defer bad_t.deinit();
    const m3 = (try loop.invalidArguments(alloc, "bash", bad_t.value)).?;
    defer alloc.free(m3);
    try std.testing.expect(std.mem.indexOf(u8, m3, "timeout_s") != null);
}

test "openCalls and pairCalls repair unpaired tool calls in place" {
    const alloc = std.testing.allocator;
    var doc = try parse(alloc,
        \\{"items":[
        \\  {"role":"assistant","content":null,"tool_calls":[{"id":"a","type":"function","function":{"name":"bash","arguments":"{}"}},{"id":"b","type":"function","function":{"name":"bash","arguments":"{}"}}]},
        \\  {"role":"tool","tool_call_id":"a","content":"done"},
        \\  {"role":"user","content":"next"}
        \\]}
    );
    defer doc.deinit();
    const items = doc.value.object.get("items").?;

    const open = try loop.openCalls(alloc, items);
    defer {
        for (open) |id| alloc.free(id);
        alloc.free(open);
    }
    try std.testing.expectEqual(@as(usize, 1), open.len);
    try std.testing.expectEqualStrings("b", open[0]);

    // Work on a deep copy so the parsed arena stays untouched.
    var owned = try cloneForTest(alloc, items);
    defer freeValue(alloc, &owned);
    const added = try loop.pairCalls(alloc, &owned, "[interrupted]");
    try std.testing.expectEqual(@as(usize, 1), added);
    const list = owned.array.items;
    try std.testing.expectEqual(@as(usize, 4), list.len);
    try std.testing.expectEqualStrings("tool", list[2].object.get("role").?.string);
    try std.testing.expectEqualStrings("b", list[2].object.get("tool_call_id").?.string);
    try std.testing.expectEqualStrings("[interrupted]", list[2].object.get("content").?.string);
    const after = try loop.openCalls(alloc, owned);
    defer alloc.free(after);
    try std.testing.expectEqual(@as(usize, 0), after.len);
}

fn cloneForTest(alloc: std.mem.Allocator, v: std.json.Value) !std.json.Value {
    const text = try std.json.Stringify.valueAlloc(alloc, v, .{});
    defer alloc.free(text);
    var p = try parse(alloc, text);
    defer p.deinit();
    return cloneValue(alloc, p.value);
}

fn cloneValue(alloc: std.mem.Allocator, v: std.json.Value) error{OutOfMemory}!std.json.Value {
    switch (v) {
        .null, .bool, .integer, .float => return v,
        .number_string => |s| return .{ .number_string = try alloc.dupe(u8, s) },
        .string => |s| return .{ .string = try alloc.dupe(u8, s) },
        .array => |a| {
            var out = std.json.Array.init(alloc);
            errdefer out.deinit();
            for (a.items) |it| try out.append(try cloneValue(alloc, it));
            return .{ .array = out };
        },
        .object => |o| {
            var out: std.json.ObjectMap = .empty;
            errdefer out.deinit(alloc);
            var it = o.iterator();
            while (it.next()) |e| try out.put(alloc, try alloc.dupe(u8, e.key_ptr.*), try cloneValue(alloc, e.value_ptr.*));
            return .{ .object = out };
        },
    }
}

test "rejectsTranscriptEdit follows status semantics" {
    try std.testing.expect(loop.rejectsTranscriptEdit(400, "anything"));
    try std.testing.expect(!loop.rejectsTranscriptEdit(429, "rate limited"));
    try std.testing.expect(!loop.rejectsTranscriptEdit(500, "boom"));
    try std.testing.expect(loop.rejectsTranscriptEdit(422,
        \\{"error":{"message":"messages[3].content: invalid type: expected string"}}
    ));
    try std.testing.expect(!loop.rejectsTranscriptEdit(422,
        \\{"error":{"message":"tools[0].function: unknown field"}}
    ));
    try std.testing.expect(loop.rejectsTranscriptEdit(200,
        \\{"error":{"code":"validation_error","message":"No tool output found for function call call_x"}}
    ));
    try std.testing.expect(!loop.rejectsTranscriptEdit(200,
        \\{"error":{"code":"server_error","message":"upstream exploded"}}
    ));
}

test "estimateTokens scales chars by four and counts images at 1500" {
    const alloc = std.testing.allocator;
    var doc = try parse(alloc,
        \\{"items":[{"role":"user","content":"aaaaaaaa"}]}
        \\
    );
    defer doc.deinit();
    const t1 = try loop.estimateTokens(alloc, doc.value.object.get("items").?);
    try std.testing.expect(t1 > 0 and t1 < 100);

    var img = try parse(alloc,
        \\{"items":[{"role":"user","content":[{"type":"text","text":"look"},{"type":"image_url","image_url":{"url":"data:image/png;base64,AAAA"}}]}]}
    );
    defer img.deinit();
    const t2 = try loop.estimateTokens(alloc, img.value.object.get("items").?);
    try std.testing.expect(t2 >= 1500);
}

test "mergeTail appends this turn's tail after edited items" {
    const alloc = std.testing.allocator;
    var edited = try parse(alloc,
        \\{"items":[{"role":"user","content":"edited"}]}
        \\
    );
    defer edited.deinit();
    var old = try parse(alloc,
        \\{"items":[{"role":"user","content":"orig"},{"role":"assistant","content":"a"},{"role":"tool","tool_call_id":"x","content":"r"}]}
    );
    defer old.deinit();
    var merged = try loop.mergeTail(alloc, edited.value.object.get("items").?, old.value.object.get("items").?, 1);
    defer freeValue(alloc, &merged);
    const list = merged.array.items;
    try std.testing.expectEqual(@as(usize, 3), list.len);
    try std.testing.expectEqualStrings("edited", list[0].object.get("content").?.string);
    try std.testing.expectEqualStrings("a", list[1].object.get("content").?.string);
    try std.testing.expectEqualStrings("r", list[2].object.get("content").?.string);
}
