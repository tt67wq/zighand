//! M5 OpenAI Responses API protocol: chat-shape transcript conversion at the
//! request boundary, SSE reduction and non-stream assembly into http.Reply.
//! Semantics follow FreeHand providers.py @ f0e2395 (chat_to_responses
//! 1888-1910, _responses_parts 1790-1810, body 307-327, read_stream 103-130,
//! digest 247-267, UNSENT_ID 295-298). Contract: docs/m5-providers-interface.md.
//!
//! Ownership: every string/key/container in a returned Value or Reply is
//! independently allocated with alloc; callers free recursively (freeValue /
//! freeReply).
const std = @import("std");
const zhhttp = @import("http.zig");
const provider = @import("provider.zig");
const loop = @import("loop.zig");

const Allocator = std.mem.Allocator;
const Value = std.json.Value;
const ObjectMap = std.json.ObjectMap;
const Array = std.json.Array;

pub const Reply = zhhttp.Reply;
pub const Usage = zhhttp.Usage;
pub const freeReply = zhhttp.freeReply;

// ---------------------------------------------------------------- helpers

fn putStr(alloc: Allocator, obj: *ObjectMap, key: []const u8, value: []const u8) !void {
    try obj.put(alloc, try alloc.dupe(u8, key), .{ .string = try alloc.dupe(u8, value) });
}

fn getStr(v: Value, key: []const u8) ?[]const u8 {
    if (v != .object) return null;
    const x = v.object.get(key) orelse return null;
    return if (x == .string) x.string else null;
}

fn deinitObject(alloc: Allocator, o: *ObjectMap) void {
    var it = o.iterator();
    while (it.next()) |e| {
        alloc.free(e.key_ptr.*);
        deinitValue(alloc, e.value_ptr);
    }
    o.deinit(alloc);
}

fn deinitArray(alloc: Allocator, a: *Array) void {
    for (a.items) |*it| deinitValue(alloc, it);
    a.deinit();
}

fn deinitValue(alloc: Allocator, v: *Value) void {
    switch (v.*) {
        .array => |*a| deinitArray(alloc, a),
        .object => |*o| deinitObject(alloc, o),
        .string, .number_string => |s| alloc.free(s),
        else => {},
    }
}

fn cloneValue(alloc: Allocator, v: Value) !Value {
    switch (v) {
        .array => |a| {
            var out = Array.init(alloc);
            errdefer deinitArray(alloc, &out);
            for (a.items) |it| try out.append(try cloneValue(alloc, it));
            return .{ .array = out };
        },
        .object => |o| {
            var out: ObjectMap = .empty;
            errdefer deinitObject(alloc, &out);
            var it = o.iterator();
            while (it.next()) |e| {
                try out.put(alloc, try alloc.dupe(u8, e.key_ptr.*), try cloneValue(alloc, e.value_ptr.*));
            }
            return .{ .object = out };
        },
        .string => |s| return .{ .string = try alloc.dupe(u8, s) },
        .number_string => |s| return .{ .number_string = try alloc.dupe(u8, s) },
        else => return v,
    }
}

/// Plain text of a content value (providers.py _plain 1725-1729).
fn plainText(alloc: Allocator, content: Value) ![]const u8 {
    if (content == .string) return try alloc.dupe(u8, content.string);
    var buf: std.ArrayList(u8) = .empty;
    errdefer buf.deinit(alloc);
    if (content == .array) {
        for (content.array.items) |part| {
            const t = getStr(part, "type") orelse continue;
            if (std.mem.eql(u8, t, "text") or std.mem.eql(u8, t, "input_text") or std.mem.eql(u8, t, "output_text")) {
                if (getStr(part, "text")) |text| try buf.appendSlice(alloc, text);
            }
        }
    }
    return try buf.toOwnedSlice(alloc);
}

fn imageUrl(part: Value) ?[]const u8 {
    if (part != .object) return null;
    const raw = part.object.get("image_url") orelse return null;
    var cur = raw;
    while (cur == .object) {
        cur = cur.object.get("url") orelse cur.object.get("image_url") orelse break;
    }
    return if (cur == .string and cur.string.len > 0) cur.string else null;
}

// ---------------------------------------------------------------- toResponses

/// One chat content part -> responses input part, or null when nothing.
/// (_responses_parts 1790-1810, chat direction: text->input_text,
/// image_url/input_image->input_image with the URL string kept as-is.)
fn partToInput(alloc: Allocator, part: Value) !?Value {
    const t = getStr(part, "type") orelse return null;
    if (std.mem.eql(u8, t, "text") or std.mem.eql(u8, t, "input_text") or std.mem.eql(u8, t, "output_text")) {
        const text = getStr(part, "text") orelse return null;
        if (text.len == 0) return null;
        var out: ObjectMap = .empty;
        errdefer deinitObject(alloc, &out);
        try putStr(alloc, &out, "type", "input_text");
        try putStr(alloc, &out, "text", text);
        return .{ .object = out };
    }
    if (std.mem.eql(u8, t, "image_url") or std.mem.eql(u8, t, "input_image") or std.mem.eql(u8, t, "image")) {
        const url = imageUrl(part) orelse return null;
        var out: ObjectMap = .empty;
        errdefer deinitObject(alloc, &out);
        try putStr(alloc, &out, "type", "input_image");
        try putStr(alloc, &out, "image_url", url);
        return .{ .object = out };
    }
    return null;
}

fn messageItem(alloc: Allocator, role: []const u8, parts: Array) !Value {
    var m: ObjectMap = .empty;
    errdefer deinitObject(alloc, &m);
    try putStr(alloc, &m, "type", "message");
    try putStr(alloc, &m, "role", role);
    try m.put(alloc, try alloc.dupe(u8, "content"), .{ .array = parts });
    return .{ .object = m };
}

/// chat items -> Responses input items (chat_to_responses 1888-1910).
/// Output items carry no id (UNSENT_ID: store=false rejects foreign ids).
pub fn toResponses(alloc: Allocator, items: []const Value) !Value {
    var out = Array.init(alloc);
    errdefer deinitArray(alloc, &out);

    for (items) |it| {
        if (it != .object) continue;
        const role = getStr(it, "role") orelse continue;
        const content = it.object.get("content") orelse .null;

        if (std.mem.eql(u8, role, "system") or std.mem.eql(u8, role, "developer")) {
            var parts = Array.init(alloc);
            errdefer deinitArray(alloc, &parts);
            const text = try plainText(alloc, content);
            defer alloc.free(text);
            if (text.len > 0) {
                var p: ObjectMap = .empty;
                errdefer deinitObject(alloc, &p);
                try putStr(alloc, &p, "type", "input_text");
                try putStr(alloc, &p, "text", text);
                try parts.append(.{ .object = p });
            }
            if (parts.items.len > 0) try out.append(try messageItem(alloc, "developer", parts));
            continue;
        }

        if (std.mem.eql(u8, role, "user")) {
            var parts = Array.init(alloc);
            errdefer deinitArray(alloc, &parts);
            if (content == .string) {
                if (content.string.len > 0) {
                    var p: ObjectMap = .empty;
                    errdefer deinitObject(alloc, &p);
                    try putStr(alloc, &p, "type", "input_text");
                    try putStr(alloc, &p, "text", content.string);
                    try parts.append(.{ .object = p });
                }
            } else if (content == .array) {
                for (content.array.items) |part| {
                    if (try partToInput(alloc, part)) |p| try parts.append(p);
                }
            }
            if (parts.items.len > 0) {
                try out.append(try messageItem(alloc, "user", parts));
            } else {
                deinitArray(alloc, &parts);
            }
            continue;
        }

        if (std.mem.eql(u8, role, "assistant")) {
            const text = try plainText(alloc, content);
            defer alloc.free(text);
            if (text.len > 0) {
                var parts = Array.init(alloc);
                errdefer deinitArray(alloc, &parts);
                var p: ObjectMap = .empty;
                errdefer deinitObject(alloc, &p);
                try putStr(alloc, &p, "type", "output_text");
                try putStr(alloc, &p, "text", text);
                try parts.append(.{ .object = p });
                try out.append(try messageItem(alloc, "assistant", parts));
            }
            if (it.object.get("tool_calls")) |tc| {
                if (tc == .array) {
                    for (tc.array.items) |call| {
                        const func = call.object.get("function") orelse continue;
                        var fc: ObjectMap = .empty;
                        errdefer deinitObject(alloc, &fc);
                        try putStr(alloc, &fc, "type", "function_call");
                        try putStr(alloc, &fc, "call_id", getStr(call, "id") orelse "");
                        try putStr(alloc, &fc, "name", getStr(func, "name") orelse "");
                        try putStr(alloc, &fc, "arguments", getStr(func, "arguments") orelse "{}");
                        try out.append(.{ .object = fc });
                    }
                }
            }
            continue;
        }

        if (std.mem.eql(u8, role, "tool")) {
            var o: ObjectMap = .empty;
            errdefer deinitObject(alloc, &o);
            try putStr(alloc, &o, "type", "function_call_output");
            try putStr(alloc, &o, "call_id", getStr(it, "tool_call_id") orelse "");
            if (content == .string) {
                try putStr(alloc, &o, "output", content.string);
            } else {
                const text = try plainText(alloc, content);
                try o.put(alloc, try alloc.dupe(u8, "output"), .{ .string = text });
            }
            try out.append(.{ .object = o });
            continue;
        }
    }
    return .{ .array = out };
}

// ---------------------------------------------------------------- requestBody

pub fn requestBody(alloc: Allocator, model: []const u8, prompt: []const u8, items: Value) !Value {
    var body: ObjectMap = .empty;
    errdefer deinitObject(alloc, &body);
    try putStr(alloc, &body, "model", model);
    try putStr(alloc, &body, "instructions", prompt);

    var input = try toResponses(alloc, if (items == .array) items.array.items else &.{});
    errdefer deinitValue(alloc, &input);
    try body.put(alloc, try alloc.dupe(u8, "input"), input);

    try body.put(alloc, try alloc.dupe(u8, "tools"), try toolSpecs(alloc));
    try body.put(alloc, try alloc.dupe(u8, "parallel_tool_calls"), .{ .bool = true });
    try body.put(alloc, try alloc.dupe(u8, "store"), .{ .bool = false });
    try body.put(alloc, try alloc.dupe(u8, "stream"), .{ .bool = true });
    return .{ .object = body };
}

/// The bash tool spec in Responses shape (flat function fields).
fn toolSpecs(alloc: Allocator) !Value {
    const chat_tools = try loop.toolSpecs(alloc);
    var tools = chat_tools;
    defer deinitValue(alloc, &tools);
    var out = Array.init(alloc);
    errdefer deinitArray(alloc, &out);
    for (tools.array.items) |t| {
        const func = t.object.get("function") orelse continue;
        var spec: ObjectMap = .empty;
        errdefer deinitObject(alloc, &spec);
        try putStr(alloc, &spec, "type", "function");
        try putStr(alloc, &spec, "name", getStr(func, "name") orelse "bash");
        try putStr(alloc, &spec, "description", getStr(func, "description") orelse "");
        const params = func.object.get("parameters") orelse Value{ .object = .empty };
        try spec.put(alloc, try alloc.dupe(u8, "parameters"), try cloneValue(alloc, params));
        try spec.put(alloc, try alloc.dupe(u8, "strict"), .{ .bool = false });
        try out.append(.{ .object = spec });
    }
    return .{ .array = out };
}

// ---------------------------------------------------------------- SSE reducer

const Item = struct {
    index: u64,
    value: Value, // owned deep copy of the output_item.done item
};

pub const Reducer = struct {
    alloc: Allocator,
    items: std.ArrayList(Item) = .empty,
    completed: bool = false,
    status: std.ArrayList(u8) = .empty,
    usage: Usage = .{},

    pub fn init(alloc: Allocator) Reducer {
        return .{ .alloc = alloc };
    }

    pub fn deinit(self: *Reducer) void {
        for (self.items.items) |*it| deinitValue(self.alloc, &it.value);
        self.items.deinit(self.alloc);
        self.status.deinit(self.alloc);
        self.* = undefined;
    }

    pub fn stopped(self: *const Reducer) bool {
        return self.completed;
    }

    /// Accept one framed SSE data payload. Items come only from
    /// response.output_item.done (complete items); deltas are ignored.
    /// response.completed/incomplete ends the stream; response.failed and
    /// error events yield error.ApiErrorPayload (the http layer maps it).
    pub fn accept(self: *Reducer, data: []const u8) !void {
        const payload = std.mem.trim(u8, data, " \t\r\n");
        if (payload.len == 0) return;
        if (std.mem.eql(u8, payload, "[DONE]")) return;
        var parsed = std.json.parseFromSlice(Value, self.alloc, payload, .{}) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return error.InvalidChunk,
        };
        defer parsed.deinit();
        if (parsed.value != .object) return error.InvalidChunk;
        const root = parsed.value.object;
        const kind = getStr(parsed.value, "type") orelse return;

        if (std.mem.eql(u8, kind, "response.output_item.done")) {
            const item = root.get("item") orelse return;
            if (item != .object) return;
            const index: u64 = switch (root.get("output_index") orelse .null) {
                .integer => |i| if (i >= 0) @intCast(i) else self.items.items.len,
                else => self.items.items.len,
            };
            try self.items.append(self.alloc, .{ .index = index, .value = try cloneValue(self.alloc, item) });
        } else if (std.mem.eql(u8, kind, "response.completed") or std.mem.eql(u8, kind, "response.incomplete")) {
            if (root.get("response")) |resp| {
                if (resp == .object) {
                    if (getStr(resp, "status")) |s| {
                        self.status.clearRetainingCapacity();
                        try self.status.appendSlice(self.alloc, s);
                    }
                    if (resp.object.get("usage")) |u| {
                        if (u == .object) self.readUsage(u.object);
                    }
                }
            }
            self.completed = true;
        } else if (std.mem.eql(u8, kind, "response.failed") or std.mem.eql(u8, kind, "error")) {
            return error.ApiErrorPayload;
        }
        // created/in_progress/output_text.delta/function_call_arguments.delta/
        // output_item.added/content_part.*: ignored.
    }

    fn readUsage(self: *Reducer, u: ObjectMap) void {
        self.usage.input_tokens = jsonU64(u.get("input_tokens") orelse .null);
        self.usage.output_tokens = jsonU64(u.get("output_tokens") orelse .null);
        if (u.get("input_tokens_details")) |d| {
            if (d == .object) self.usage.cached_tokens = jsonU64(d.object.get("cached_tokens") orelse .null);
        }
    }

    /// Assemble the collected output items (ordered by output_index) into a
    /// Reply: message content concatenates, function_call items become tool
    /// calls, status maps completed->stop / incomplete->length.
    pub fn finish(self: *Reducer) !Reply {
        std.mem.sort(Item, self.items.items, {}, struct {
            fn less(_: void, a: Item, b: Item) bool {
                return a.index < b.index;
            }
        }.less);

        var content: std.ArrayList(u8) = .empty;
        errdefer content.deinit(self.alloc);
        var content_seen = false;
        var calls: std.ArrayList(provider.ToolCall) = .empty;
        errdefer {
            for (calls.items) |tc| {
                self.alloc.free(tc.id);
                self.alloc.free(tc.name);
                self.alloc.free(tc.arguments);
            }
            calls.deinit(self.alloc);
        }
        for (self.items.items) |it| {
            const t = getStr(it.value, "type") orelse continue;
            if (std.mem.eql(u8, t, "message")) {
                if (it.value.object.get("content")) |c| {
                    if (c == .array) {
                        for (c.array.items) |part| {
                            const pt = getStr(part, "type") orelse continue;
                            if (std.mem.eql(u8, pt, "output_text") or std.mem.eql(u8, pt, "text")) {
                                if (getStr(part, "text")) |text| {
                                    try content.appendSlice(self.alloc, text);
                                    content_seen = true;
                                }
                            }
                        }
                    }
                }
            } else if (std.mem.eql(u8, t, "function_call")) {
                try calls.append(self.alloc, .{
                    .id = try self.alloc.dupe(u8, getStr(it.value, "call_id") orelse ""),
                    .name = try self.alloc.dupe(u8, getStr(it.value, "name") orelse ""),
                    .arguments = try self.alloc.dupe(u8, getStr(it.value, "arguments") orelse "{}"),
                });
            }
        }
        const reason: []const u8 = if (std.mem.eql(u8, self.status.items, "incomplete")) "length" else "stop";
        return .{
            .content = if (content_seen) try content.toOwnedSlice(self.alloc) else null,
            .tool_calls = try calls.toOwnedSlice(self.alloc),
            .finish_reason = try self.alloc.dupe(u8, reason),
            .usage = self.usage,
        };
    }
};

fn jsonU64(v: Value) u64 {
    return switch (v) {
        .integer => |i| if (i >= 0) @intCast(i) else 0,
        .float => |f| if (f >= 0) @intFromFloat(f) else 0,
        else => 0,
    };
}

// ---------------------------------------------------------------- non-stream

/// A non-streamed response object (status + output list + usage) into a Reply.
pub fn assembleJson(alloc: Allocator, body: []const u8) !Reply {
    var parsed = try std.json.parseFromSlice(Value, alloc, body, .{});
    defer parsed.deinit();
    if (parsed.value != .object) return error.InvalidResponse;
    const root = parsed.value.object;

    var content: std.ArrayList(u8) = .empty;
    errdefer content.deinit(alloc);
    var content_seen = false;
    var calls: std.ArrayList(provider.ToolCall) = .empty;
    errdefer {
        for (calls.items) |tc| {
            alloc.free(tc.id);
            alloc.free(tc.name);
            alloc.free(tc.arguments);
        }
        calls.deinit(alloc);
    }
    if (root.get("output")) |output| {
        if (output == .array) {
            for (output.array.items) |it| {
                const t = getStr(it, "type") orelse continue;
                if (std.mem.eql(u8, t, "message")) {
                    if (it.object.get("content")) |c| {
                        if (c == .array) {
                            for (c.array.items) |part| {
                                const pt = getStr(part, "type") orelse continue;
                                if (std.mem.eql(u8, pt, "output_text") or std.mem.eql(u8, pt, "text")) {
                                    if (getStr(part, "text")) |text| {
                                        try content.appendSlice(alloc, text);
                                        content_seen = true;
                                    }
                                }
                            }
                        }
                    }
                } else if (std.mem.eql(u8, t, "function_call")) {
                    try calls.append(alloc, .{
                        .id = try alloc.dupe(u8, getStr(it, "call_id") orelse ""),
                        .name = try alloc.dupe(u8, getStr(it, "name") orelse ""),
                        .arguments = try alloc.dupe(u8, getStr(it, "arguments") orelse "{}"),
                    });
                }
            }
        }
    }
    var usage: Usage = .{};
    if (root.get("usage")) |u| {
        if (u == .object) {
            usage.input_tokens = jsonU64(u.object.get("input_tokens") orelse .null);
            usage.output_tokens = jsonU64(u.object.get("output_tokens") orelse .null);
            if (u.object.get("input_tokens_details")) |d| {
                if (d == .object) usage.cached_tokens = jsonU64(d.object.get("cached_tokens") orelse .null);
            }
        }
    }
    const status = getStr(parsed.value, "status") orelse "completed";
    const reason: []const u8 = if (std.mem.eql(u8, status, "incomplete")) "length" else "stop";
    return .{
        .content = if (content_seen) try content.toOwnedSlice(alloc) else null,
        .tool_calls = try calls.toOwnedSlice(alloc),
        .finish_reason = try alloc.dupe(u8, reason),
        .usage = usage,
    };
}
