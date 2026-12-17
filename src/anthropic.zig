//! M5 Anthropic Messages API protocol: chat-shape transcript conversion at the
//! request boundary, SSE reduction and non-stream assembly into http.Reply.
//! Semantics follow FreeHand providers.py @ f0e2395 (to_anthropic 1754-1787,
//! _anthropic_id 1711-1722, params 1478-1507, joined_results 1412-1426,
//! sendable 1383-1409, usage 1588-1593). Contract: docs/m5-providers-interface.md.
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

const MAX_TOKENS: u32 = 8192;
const IMAGE_PLACEHOLDER = "[harness] an attached image was not sent: unsupported image URL";

// ---------------------------------------------------------------- helpers

fn putStr(alloc: Allocator, obj: *ObjectMap, key: []const u8, value: []const u8) !void {
    try obj.put(alloc, try alloc.dupe(u8, key), .{ .string = try alloc.dupe(u8, value) });
}

fn getStr(v: Value, key: []const u8) ?[]const u8 {
    if (v != .object) return null;
    const x = v.object.get(key) orelse return null;
    return if (x == .string) x.string else null;
}

fn roleIs(v: Value, role: []const u8) bool {
    const r = getStr(v, "role") orelse return false;
    return std.mem.eql(u8, r, role);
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

/// Plain text of a content value: a string as-is, otherwise the concatenation
/// of text/input_text/output_text parts (providers.py _plain 1725-1729).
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

/// (media_type, data) from a data: URL (providers.py _data_url 191-196).
fn dataUrl(url: []const u8) ?struct { media: []const u8, data: []const u8 } {
    if (!std.mem.startsWith(u8, url, "data:")) return null;
    const sep = std.mem.indexOf(u8, url, ";base64,") orelse return null;
    return .{ .media = url["data:".len..sep], .data = url[sep + ";base64,".len ..] };
}

// ---------------------------------------------------------------- tool id map

/// Anthropic rejects tool_use IDs outside ^[a-zA-Z0-9_-]{1,64}$; Responses IDs
/// may contain '|' or exceed 64 chars. The mapping is stable within one
/// conversion (providers.py _anthropic_id 1711-1722).
const IdMap = struct {
    alloc: Allocator,
    map: std.StringHashMap([]const u8),

    fn init(alloc: Allocator) IdMap {
        return .{ .alloc = alloc, .map = std.StringHashMap([]const u8).init(alloc) };
    }

    fn deinit(self: *IdMap) void {
        var it = self.map.iterator();
        while (it.next()) |e| {
            self.alloc.free(e.key_ptr.*);
            self.alloc.free(e.value_ptr.*);
        }
        self.map.deinit();
    }

    fn valid(s: []const u8) bool {
        if (s.len == 0 or s.len > 64) return false;
        for (s) |c| {
            if (!std.ascii.isAlphanumeric(c) and c != '_' and c != '-') return false;
        }
        return true;
    }

    fn resolve(self: *IdMap, raw: []const u8) ![]const u8 {
        if (self.map.get(raw)) |mapped| return mapped;
        if (valid(raw)) {
            // Keep the raw id, but never collide with an already-mapped value.
            var collision = false;
            var it = self.map.valueIterator();
            while (it.next()) |v| {
                if (std.mem.eql(u8, v.*, raw)) collision = true;
            }
            if (!collision) {
                const key = try self.alloc.dupe(u8, raw);
                errdefer self.alloc.free(key);
                try self.map.put(key, try self.alloc.dupe(u8, raw));
                return raw;
            }
        }
        // stem: illegal chars -> '_', cut to 48, strip '_'; fallback "call".
        var stem_buf: [48]u8 = undefined;
        var n: usize = 0;
        for (raw) |c| {
            if (n >= stem_buf.len) break;
            stem_buf[n] = if (std.ascii.isAlphanumeric(c) or c == '_' or c == '-') c else '_';
            n += 1;
        }
        const stem = std.mem.trim(u8, stem_buf[0..n], "_");
        var digest: [32]u8 = undefined;
        std.crypto.hash.sha2.Sha256.hash(raw, &digest, .{});
        const hex = std.fmt.bytesToHex(digest[0..6], .lower);
        const cand = try std.fmt.allocPrint(self.alloc, "{s}_{s}", .{ if (stem.len > 0) stem else "call", hex });
        defer self.alloc.free(cand);
        const cut = cand[0..@min(cand.len, 64)];
        const key = try self.alloc.dupe(u8, raw);
        errdefer self.alloc.free(key);
        try self.map.put(key, try self.alloc.dupe(u8, cut));
        return self.map.get(raw).?;
    }
};

// ---------------------------------------------------------------- toAnthropic

/// One content part -> anthropic block, or null when it carries nothing.
fn partToBlock(alloc: Allocator, part: Value) !?Value {
    const t = getStr(part, "type") orelse return null;
    if (std.mem.eql(u8, t, "text") or std.mem.eql(u8, t, "input_text") or std.mem.eql(u8, t, "output_text")) {
        const text = getStr(part, "text") orelse return null;
        if (text.len == 0) return null;
        var out: ObjectMap = .empty;
        errdefer deinitObject(alloc, &out);
        try putStr(alloc, &out, "type", "text");
        try putStr(alloc, &out, "text", text);
        return .{ .object = out };
    }
    if (std.mem.eql(u8, t, "refusal")) {
        const text = getStr(part, "refusal") orelse return null;
        if (text.len == 0) return null;
        var out: ObjectMap = .empty;
        errdefer deinitObject(alloc, &out);
        try putStr(alloc, &out, "type", "text");
        try putStr(alloc, &out, "text", text);
        return .{ .object = out };
    }
    if (std.mem.eql(u8, t, "image_url") or std.mem.eql(u8, t, "input_image") or std.mem.eql(u8, t, "image")) {
        const url = imageUrl(part) orelse return null;
        var out: ObjectMap = .empty;
        errdefer deinitObject(alloc, &out);
        try putStr(alloc, &out, "type", "image");
        var src: ObjectMap = .empty;
        errdefer deinitObject(alloc, &src);
        if (std.mem.startsWith(u8, url, "zighand-image:")) {
            try putStr(alloc, &src, "type", "url");
            try putStr(alloc, &src, "url", url);
        } else if (dataUrl(url)) |d| {
            try putStr(alloc, &src, "type", "base64");
            try putStr(alloc, &src, "media_type", d.media);
            try putStr(alloc, &src, "data", d.data);
        } else {
            // Unsupported URL: degrade to a visible text placeholder.
            deinitObject(alloc, &src);
            deinitObject(alloc, &out);
            var txt: ObjectMap = .empty;
            errdefer deinitObject(alloc, &txt);
            try putStr(alloc, &txt, "type", "text");
            try putStr(alloc, &txt, "text", IMAGE_PLACEHOLDER);
            return .{ .object = txt };
        }
        try out.put(alloc, try alloc.dupe(u8, "source"), .{ .object = src });
        return .{ .object = out };
    }
    return null;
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

/// Content blocks of one user/assistant message (string content -> one text
/// block; array content -> per-part blocks). Empty result means no message.
fn contentBlocks(alloc: Allocator, content: Value) !Array {
    var blocks = Array.init(alloc);
    errdefer deinitArray(alloc, &blocks);
    if (content == .string) {
        if (content.string.len > 0) {
            var b: ObjectMap = .empty;
            errdefer deinitObject(alloc, &b);
            try putStr(alloc, &b, "type", "text");
            try putStr(alloc, &b, "text", content.string);
            try blocks.append(.{ .object = b });
        }
        return blocks;
    }
    if (content == .array) {
        for (content.array.items) |part| {
            if (try partToBlock(alloc, part)) |b| try blocks.append(b);
        }
    }
    return blocks;
}

/// chat items -> Anthropic messages. Assistant tool_calls become tool_use
/// blocks (arguments parsed as JSON, invalid -> {}); tool role becomes a user
/// tool_result block; consecutive assistant messages merge; system stays a
/// system message with plain text. Tool ids are normalized through one IdMap.
pub fn toAnthropic(alloc: Allocator, items: []const Value) !Value {
    var out = Array.init(alloc);
    errdefer deinitArray(alloc, &out);
    var ids = IdMap.init(alloc);
    defer ids.deinit();

    for (items) |it| {
        if (it != .object) continue;
        const role = getStr(it, "role") orelse continue;

        if (std.mem.eql(u8, role, "system") or std.mem.eql(u8, role, "developer")) {
            var m: ObjectMap = .empty;
            errdefer deinitObject(alloc, &m);
            try putStr(alloc, &m, "role", "system");
            const text = try plainText(alloc, it.object.get("content") orelse .null);
            try m.put(alloc, try alloc.dupe(u8, "content"), .{ .string = text });
            try out.append(.{ .object = m });
            continue;
        }

        if (std.mem.eql(u8, role, "tool")) {
            const call_id = getStr(it, "tool_call_id") orelse continue;
            var blocks = Array.init(alloc);
            errdefer deinitArray(alloc, &blocks);
            var b: ObjectMap = .empty;
            errdefer deinitObject(alloc, &b);
            try putStr(alloc, &b, "type", "tool_result");
            try putStr(alloc, &b, "tool_use_id", try ids.resolve(call_id));
            const content = it.object.get("content") orelse .null;
            if (content == .string) {
                try putStr(alloc, &b, "content", content.string);
            } else {
                const text = try plainText(alloc, content);
                try b.put(alloc, try alloc.dupe(u8, "content"), .{ .string = text });
            }
            try blocks.append(.{ .object = b });
            try pushMessage(alloc, &out, "user", blocks);
            continue;
        }

        if (std.mem.eql(u8, role, "user") or std.mem.eql(u8, role, "assistant")) {
            var blocks = try contentBlocks(alloc, it.object.get("content") orelse .null);
            errdefer deinitArray(alloc, &blocks);
            if (std.mem.eql(u8, role, "assistant")) {
                if (it.object.get("tool_calls")) |tc| {
                    if (tc == .array) {
                        for (tc.array.items) |call| {
                            const id = getStr(call, "id") orelse continue;
                            const func = call.object.get("function") orelse continue;
                            const name = getStr(func, "name") orelse continue;
                            const args = getStr(func, "arguments") orelse "{}";
                            var b: ObjectMap = .empty;
                            errdefer deinitObject(alloc, &b);
                            try putStr(alloc, &b, "type", "tool_use");
                            try putStr(alloc, &b, "id", try ids.resolve(id));
                            try putStr(alloc, &b, "name", name);
                            var input: Value = .{ .object = .empty };
                            var parsed = std.json.parseFromSlice(Value, alloc, args, .{}) catch null;
                            if (parsed) |*p| {
                                if (p.value == .object) {
                                    input = try cloneValue(alloc, p.value);
                                }
                                p.deinit();
                            }
                            try b.put(alloc, try alloc.dupe(u8, "input"), input);
                            try blocks.append(.{ .object = b });
                        }
                    }
                }
            }
            try pushMessage(alloc, &out, role, blocks);
            continue;
        }
    }
    return .{ .array = out };
}

/// Append blocks as a message; consecutive assistant messages merge into the
/// previous one (providers.py push 1760-1766). Empty blocks add nothing.
fn pushMessage(alloc: Allocator, out: *Array, role: []const u8, blocks: Array) !void {
    var owned = blocks;
    if (owned.items.len == 0) {
        deinitArray(alloc, &owned);
        return;
    }
    if (std.mem.eql(u8, role, "assistant") and out.items.len > 0) {
        const last = &out.items[out.items.len - 1];
        if (roleIs(last.*, "assistant")) {
            if (last.object.getPtr("content")) |c| {
                if (c.* == .array) {
                    try c.array.appendSlice(owned.items);
                    owned.deinit(); // elements moved; only the backing store freed
                    return;
                }
            }
        }
    }
    var m: ObjectMap = .empty;
    errdefer deinitObject(alloc, &m);
    try putStr(alloc, &m, "role", role);
    try m.put(alloc, try alloc.dupe(u8, "content"), .{ .array = owned });
    try out.append(.{ .object = m });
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

// ---------------------------------------------------------------- requestBody

/// Consecutive user messages made only of tool_results go out as one
/// (providers.py joined_results 1412-1426).
fn joinedResults(alloc: Allocator, messages: *Array) !void {
    var i: usize = 1;
    while (i < messages.items.len) {
        if (onlyResults(messages.items[i - 1]) and onlyResults(messages.items[i])) {
            // Dupe the source block slice first: appendSlice may reallocate
            // prev's content backing store. The Value elements are shallow
            // copies; ownership of the block objects moves to prev.
            const cur_content = messages.items[i].object.get("content").?.array;
            const moved = try alloc.dupe(Value, cur_content.items);
            defer alloc.free(moved);
            const prev_content = messages.items[i - 1].object.getPtr("content").?;
            try prev_content.array.appendSlice(moved);
            // Free the merged shell: keys, the role string, and the content
            // backing store only. The block elements now belong to prev.
            var shell = messages.items[i].object;
            var it = shell.iterator();
            while (it.next()) |e| {
                if (std.mem.eql(u8, e.key_ptr.*, "content")) {
                    e.value_ptr.array.deinit();
                } else {
                    deinitValue(alloc, e.value_ptr);
                }
                alloc.free(e.key_ptr.*);
            }
            shell.deinit(alloc);
            _ = messages.orderedRemove(i);
        } else {
            i += 1;
        }
    }
}

fn onlyResults(m: Value) bool {
    if (!roleIs(m, "user")) return false;
    const c = m.object.get("content") orelse return false;
    if (c != .array or c.array.items.len == 0) return false;
    for (c.array.items) |b| {
        const t = getStr(b, "type") orelse return false;
        if (!std.mem.eql(u8, t, "tool_result")) return false;
    }
    return true;
}

pub fn requestBody(alloc: Allocator, model: []const u8, prompt: []const u8, items: Value) !Value {
    var body: ObjectMap = .empty;
    errdefer deinitObject(alloc, &body);
    try putStr(alloc, &body, "model", model);
    try body.put(alloc, try alloc.dupe(u8, "max_tokens"), .{ .integer = MAX_TOKENS });
    try putStr(alloc, &body, "system", prompt);

    var messages = try toAnthropic(alloc, if (items == .array) items.array.items else &.{});
    errdefer deinitValue(alloc, &messages);
    try joinedResults(alloc, &messages.array);
    try body.put(alloc, try alloc.dupe(u8, "messages"), messages);

    try body.put(alloc, try alloc.dupe(u8, "tools"), try toolSpecs(alloc));
    try body.put(alloc, try alloc.dupe(u8, "stream"), .{ .bool = true });
    return .{ .object = body };
}

/// The bash tool spec in Anthropic shape (input_schema instead of parameters).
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
        try putStr(alloc, &spec, "name", getStr(func, "name") orelse "bash");
        try putStr(alloc, &spec, "description", getStr(func, "description") orelse "");
        const params = func.object.get("parameters") orelse Value{ .object = .empty };
        try spec.put(alloc, try alloc.dupe(u8, "input_schema"), try cloneValue(alloc, params));
        try out.append(.{ .object = spec });
    }
    return .{ .array = out };
}

// ---------------------------------------------------------------- SSE reducer

const Block = struct {
    kind: std.ArrayList(u8) = .empty, // text | tool_use | thinking | ...
    text: std.ArrayList(u8) = .empty,
    id: std.ArrayList(u8) = .empty,
    name: std.ArrayList(u8) = .empty,
    arguments: std.ArrayList(u8) = .empty,

    fn deinit(self: *Block, alloc: Allocator) void {
        self.kind.deinit(alloc);
        self.text.deinit(alloc);
        self.id.deinit(alloc);
        self.name.deinit(alloc);
        self.arguments.deinit(alloc);
    }
};

pub const Reducer = struct {
    alloc: Allocator,
    blocks: std.ArrayList(Block) = .empty,
    stop_reason: std.ArrayList(u8) = .empty,
    stop_seen: bool = false,
    message_stopped: bool = false,
    usage: Usage = .{},
    cache_read: u64 = 0,
    cache_write: u64 = 0,

    pub fn init(alloc: Allocator) Reducer {
        return .{ .alloc = alloc };
    }

    pub fn deinit(self: *Reducer) void {
        for (self.blocks.items) |*b| b.deinit(self.alloc);
        self.blocks.deinit(self.alloc);
        self.stop_reason.deinit(self.alloc);
        self.* = undefined;
    }

    pub fn stopped(self: *const Reducer) bool {
        return self.message_stopped;
    }

    /// Accept one framed SSE data payload. Invalid JSON or a non-object yields
    /// error.InvalidChunk and leaves state untouched.
    pub fn accept(self: *Reducer, data: []const u8) !void {
        const payload = std.mem.trim(u8, data, " \t\r\n");
        if (payload.len == 0) return;
        var parsed = std.json.parseFromSlice(Value, self.alloc, payload, .{}) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return error.InvalidChunk,
        };
        defer parsed.deinit();
        if (parsed.value != .object) return error.InvalidChunk;
        const root = parsed.value.object;
        const kind = getStr(parsed.value, "type") orelse return;

        if (std.mem.eql(u8, kind, "message_start")) {
            if (root.get("message")) |msg| {
                if (msg == .object) {
                    if (msg.object.get("usage")) |u| {
                        if (u == .object) self.readUsage(u.object);
                    }
                }
            }
        } else if (std.mem.eql(u8, kind, "content_block_start")) {
            const index = try blockIndex(root);
            const cb = root.get("content_block") orelse return;
            const b = try self.blockAt(index);
            const t = getStr(cb, "type") orelse "text";
            b.kind.clearRetainingCapacity();
            try b.kind.appendSlice(self.alloc, t);
            if (getStr(cb, "id")) |id| {
                b.id.clearRetainingCapacity();
                try b.id.appendSlice(self.alloc, id);
            }
            if (getStr(cb, "name")) |name| {
                b.name.clearRetainingCapacity();
                try b.name.appendSlice(self.alloc, name);
            }
            if (getStr(cb, "text")) |text| {
                b.text.clearRetainingCapacity();
                try b.text.appendSlice(self.alloc, text);
            }
        } else if (std.mem.eql(u8, kind, "content_block_delta")) {
            const index = try blockIndex(root);
            const delta = root.get("delta") orelse return;
            const dt = getStr(delta, "type") orelse return;
            const b = try self.blockAt(index);
            if (std.mem.eql(u8, dt, "text_delta")) {
                if (getStr(delta, "text")) |text| try b.text.appendSlice(self.alloc, text);
            } else if (std.mem.eql(u8, dt, "input_json_delta")) {
                if (getStr(delta, "partial_json")) |frag| try b.arguments.appendSlice(self.alloc, frag);
            }
            // thinking_delta / signature_delta: ignored (no reasoning support).
        } else if (std.mem.eql(u8, kind, "message_delta")) {
            if (root.get("delta")) |delta| {
                if (getStr(delta, "stop_reason")) |reason| {
                    self.stop_reason.clearRetainingCapacity();
                    try self.stop_reason.appendSlice(self.alloc, reason);
                    self.stop_seen = true;
                }
            }
            if (root.get("usage")) |u| {
                if (u == .object) self.readUsage(u.object);
            }
        } else if (std.mem.eql(u8, kind, "message_stop")) {
            self.message_stopped = true;
        }
        // ping, content_block_stop and unknown events: ignored.
    }

    fn readUsage(self: *Reducer, u: ObjectMap) void {
        if (u.get("input_tokens")) |v| self.usage.input_tokens = jsonU64(v);
        if (u.get("output_tokens")) |v| self.usage.output_tokens = jsonU64(v);
        if (u.get("cache_read_input_tokens")) |v| self.cache_read = jsonU64(v);
        if (u.get("cache_creation_input_tokens")) |v| self.cache_write = jsonU64(v);
    }

    fn blockAt(self: *Reducer, index: usize) !*Block {
        while (self.blocks.items.len <= index) {
            try self.blocks.append(self.alloc, .{});
        }
        return &self.blocks.items[index];
    }

    /// Assemble the accumulated message into a Reply. Input tokens include
    /// cache read+write (providers.py usage 1588-1593); cached = cache_read.
    pub fn finish(self: *Reducer) !Reply {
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
        for (self.blocks.items) |*b| {
            const kind = b.kind.items;
            if (std.mem.eql(u8, kind, "text")) {
                try content.appendSlice(self.alloc, b.text.items);
                content_seen = true;
            } else if (std.mem.eql(u8, kind, "tool_use")) {
                const args = if (b.arguments.items.len > 0) b.arguments.items else "{}";
                try calls.append(self.alloc, .{
                    .id = try self.alloc.dupe(u8, b.id.items),
                    .name = try self.alloc.dupe(u8, b.name.items),
                    .arguments = try self.alloc.dupe(u8, args),
                });
            }
        }
        var usage = self.usage;
        usage.input_tokens += self.cache_read + self.cache_write;
        usage.cached_tokens = self.cache_read;
        return .{
            .content = if (content_seen) try content.toOwnedSlice(self.alloc) else null,
            .tool_calls = try calls.toOwnedSlice(self.alloc),
            .finish_reason = if (self.stop_seen) try self.alloc.dupe(u8, self.stop_reason.items) else null,
            .usage = usage,
        };
    }
};

fn blockIndex(root: ObjectMap) !usize {
    const v = root.get("index") orelse return error.InvalidChunk;
    return switch (v) {
        .integer => |i| if (i >= 0) @intCast(i) else error.InvalidChunk,
        else => error.InvalidChunk,
    };
}

fn jsonU64(v: Value) u64 {
    return switch (v) {
        .integer => |i| if (i >= 0) @intCast(i) else 0,
        .float => |f| if (f >= 0) @intFromFloat(f) else 0,
        else => 0,
    };
}

// ---------------------------------------------------------------- non-stream

/// A non-streamed message object (content blocks + usage) into a Reply.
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
    if (root.get("content")) |c| {
        if (c == .array) {
            for (c.array.items) |b| {
                const t = getStr(b, "type") orelse continue;
                if (std.mem.eql(u8, t, "text")) {
                    if (getStr(b, "text")) |text| {
                        try content.appendSlice(alloc, text);
                        content_seen = true;
                    }
                } else if (std.mem.eql(u8, t, "tool_use")) {
                    var args: []const u8 = "{}";
                    var args_owned: ?[]u8 = null;
                    if (b.object.get("input")) |input| {
                        args_owned = try std.json.Stringify.valueAlloc(alloc, input, .{});
                        args = args_owned.?;
                    }
                    defer if (args_owned) |a| alloc.free(a);
                    try calls.append(alloc, .{
                        .id = try alloc.dupe(u8, getStr(b, "id") orelse ""),
                        .name = try alloc.dupe(u8, getStr(b, "name") orelse ""),
                        .arguments = try alloc.dupe(u8, args),
                    });
                }
            }
        }
    }
    var usage: Usage = .{};
    var cache_read: u64 = 0;
    var cache_write: u64 = 0;
    if (root.get("usage")) |u| {
        if (u == .object) {
            usage.input_tokens = jsonU64(u.object.get("input_tokens") orelse .null);
            usage.output_tokens = jsonU64(u.object.get("output_tokens") orelse .null);
            cache_read = jsonU64(u.object.get("cache_read_input_tokens") orelse .null);
            cache_write = jsonU64(u.object.get("cache_creation_input_tokens") orelse .null);
        }
    }
    usage.input_tokens += cache_read + cache_write;
    usage.cached_tokens = cache_read;
    const stop = getStr(parsed.value, "stop_reason");
    return .{
        .content = if (content_seen) try content.toOwnedSlice(alloc) else null,
        .tool_calls = try calls.toOwnedSlice(alloc),
        .finish_reason = if (stop) |s| try alloc.dupe(u8, s) else null,
        .usage = usage,
    };
}
