//! T-2 protocol layer: chat completions SSE delta reduction.
//!
//! Pure logic, no network. One `accept` call consumes one already-framed SSE
//! `data:` payload (without the `data: ` prefix); the HTTP/SSE transport is
//! wired by a later task.
//!
//! Ownership: every slice inside a returned `Delta` borrows reducer storage and
//! stays valid only until the next `accept`/`finish` call or `deinit`. Callers
//! never free them.
const std = @import("std");

const Allocator = std.mem.Allocator;

pub const ToolCall = struct { id: []const u8, name: []const u8, arguments: []const u8 };

pub const Delta = struct {
    content: ?[]const u8 = null,
    tool_calls: []const ToolCall = &.{}, // fragments added by this chunk (arguments are increments)
    finish_reason: ?[]const u8 = null,
};

pub const Reducer = struct {
    alloc: Allocator,
    /// Full assistant text accumulated so far.
    content: std.ArrayList(u8) = .empty,
    content_seen: bool = false,
    /// Most recent non-null `finish_reason`.
    finish_reason: std.ArrayList(u8) = .empty,
    finish_reason_seen: bool = false,
    /// Tool calls keyed by `index`, kept sorted by index.
    calls: std.ArrayList(Call) = .empty,
    /// Scratch reused by every `accept`/`finish` call to build the returned Delta.
    pending: std.ArrayList(Pending) = .empty,
    frag_bytes: std.ArrayList(u8) = .empty,
    frag_calls: std.ArrayList(ToolCall) = .empty,

    const Call = struct {
        index: u32,
        id: std.ArrayList(u8) = .empty,
        id_locked: bool = false,
        name: std.ArrayList(u8) = .empty,
        name_locked: bool = false,
        arguments: std.ArrayList(u8) = .empty,

        fn deinit(call: *Call, alloc: Allocator) void {
            call.id.deinit(alloc);
            call.name.deinit(alloc);
            call.arguments.deinit(alloc);
        }
    };

    /// One validated `tool_calls` entry of the current chunk. Slices point into
    /// the parsed chunk, which lives until `accept` returns.
    const Pending = struct {
        index: u32,
        id: ?[]const u8,
        name: ?[]const u8,
        arguments: ?[]const u8,
    };

    pub fn init(alloc: Allocator) Reducer {
        return .{ .alloc = alloc };
    }

    pub fn deinit(self: *Reducer) void {
        for (self.calls.items) |*call| call.deinit(self.alloc);
        self.calls.deinit(self.alloc);
        self.content.deinit(self.alloc);
        self.finish_reason.deinit(self.alloc);
        self.pending.deinit(self.alloc);
        self.frag_bytes.deinit(self.alloc);
        self.frag_calls.deinit(self.alloc);
        self.* = undefined;
    }

    /// Accept one SSE data payload (without the `data: ` prefix; surrounding
    /// whitespace is tolerated).
    ///
    /// - `"[DONE]"` yields an empty Delta.
    /// - Tool calls are merged by `index`: `id`/`name` lock on first non-empty
    ///   sighting (later values are ignored), `arguments` are concatenated.
    /// - The returned Delta carries this chunk's content increment, one fragment
    ///   per `tool_calls` entry (the call's locked identity so far plus only
    ///   this chunk's arguments increment, so fragments can be routed by id),
    ///   and this chunk's `finish_reason`.
    /// - Invalid JSON, or JSON that does not have the chunk shape, yields
    ///   `error.InvalidChunk` and leaves reducer state untouched.
    pub fn accept(self: *Reducer, data: []const u8) !Delta {
        self.pending.clearRetainingCapacity();
        self.frag_bytes.clearRetainingCapacity();
        self.frag_calls.clearRetainingCapacity();

        const payload = std.mem.trim(u8, data, " \t\r\n");
        if (std.mem.eql(u8, payload, "[DONE]")) return .{};

        var parsed = std.json.parseFromSlice(std.json.Value, self.alloc, payload, .{}) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return error.InvalidChunk,
        };
        defer parsed.deinit();

        // Pass 1: validate the whole chunk before touching reducer state.
        const root = try objectOf(parsed.value);
        const choices_value = root.get("choices") orelse return error.InvalidChunk;
        if (choices_value != .array) return error.InvalidChunk;
        const choices = choices_value.array.items;
        if (choices.len == 0) return .{}; // usage-only tail chunk
        if (choices.len > 1) return error.InvalidChunk; // cannot fold n>1 into one Delta
        const choice = try objectOf(choices[0]);
        const delta: ?std.json.ObjectMap = switch (choice.get("delta") orelse return error.InvalidChunk) {
            .object => |object| object,
            .null => null,
            else => return error.InvalidChunk,
        };
        const reason = try optionalString(choice, "finish_reason");
        const content: ?[]const u8 = if (delta) |d| try optionalString(d, "content") else null;
        if (delta) |d| {
            if (try optionalArray(d, "tool_calls")) |entries| {
                try self.pending.ensureTotalCapacity(self.alloc, entries.len);
                for (entries) |value| {
                    const entry = try objectOf(value);
                    if (try optionalString(entry, "type")) |kind| {
                        if (!std.mem.eql(u8, kind, "function")) return error.InvalidChunk;
                    }
                    const function = try optionalObject(entry, "function");
                    try self.pending.append(self.alloc, .{
                        .index = try toolCallIndex(entry),
                        .id = try optionalString(entry, "id"),
                        .name = if (function) |f| try optionalString(f, "name") else null,
                        .arguments = if (function) |f| try optionalString(f, "arguments") else null,
                    });
                }
            }
        }

        // Pass 2: apply. From here on only allocation can fail.
        var out: Delta = .{};
        if (reason) |text| {
            self.finish_reason.clearRetainingCapacity();
            try self.finish_reason.appendSlice(self.alloc, text);
            self.finish_reason_seen = true;
            out.finish_reason = self.finish_reason.items;
        }
        if (content) |text| {
            const start = self.content.items.len;
            try self.content.appendSlice(self.alloc, text);
            self.content_seen = true;
            out.content = self.content.items[start..];
        }
        for (self.pending.items) |p| {
            const call = try self.callFor(p.index);
            if (p.id) |text| if (text.len != 0 and !call.id_locked) {
                call.id.clearRetainingCapacity();
                try call.id.appendSlice(self.alloc, text);
                call.id_locked = true;
            };
            if (p.name) |text| if (text.len != 0 and !call.name_locked) {
                call.name.clearRetainingCapacity();
                try call.name.appendSlice(self.alloc, text);
                call.name_locked = true;
            };
            if (p.arguments) |text| try call.arguments.appendSlice(self.alloc, text);
        }
        if (self.pending.items.len != 0) {
            try self.emitFragments();
            out.tool_calls = self.frag_calls.items;
        }
        return out;
    }

    /// Accumulated state: full content (null if the stream never carried any),
    /// every tool call ordered by `index` with complete arguments, and the last
    /// `finish_reason`. Non-destructive; may be called more than once.
    pub fn finish(self: *Reducer) !Delta {
        self.frag_calls.clearRetainingCapacity();
        try self.frag_calls.ensureTotalCapacity(self.alloc, self.calls.items.len);
        for (self.calls.items) |*call| {
            try self.frag_calls.append(self.alloc, .{
                .id = call.id.items,
                .name = call.name.items,
                .arguments = call.arguments.items,
            });
        }
        return .{
            .content = if (self.content_seen) self.content.items else null,
            .tool_calls = self.frag_calls.items,
            .finish_reason = if (self.finish_reason_seen) self.finish_reason.items else null,
        };
    }

    /// Copy the per-chunk fragments into `frag_bytes` and point `frag_calls` at
    /// them. Capacity is reserved up front so earlier fragments cannot be
    /// invalidated by a later append within the same chunk.
    fn emitFragments(self: *Reducer) !void {
        var total: usize = 0;
        for (self.pending.items) |p| {
            const call = self.find(p.index).?;
            total += call.id.items.len + call.name.items.len + (p.arguments orelse @as([]const u8, "")).len;
        }
        try self.frag_bytes.ensureTotalCapacity(self.alloc, total);
        try self.frag_calls.ensureTotalCapacity(self.alloc, self.pending.items.len);
        for (self.pending.items) |p| {
            const call = self.find(p.index).?;
            const base = self.frag_bytes.items.len;
            try self.frag_bytes.appendSlice(self.alloc, call.id.items);
            const id_end = self.frag_bytes.items.len;
            try self.frag_bytes.appendSlice(self.alloc, call.name.items);
            const name_end = self.frag_bytes.items.len;
            try self.frag_bytes.appendSlice(self.alloc, p.arguments orelse @as([]const u8, ""));
            try self.frag_calls.append(self.alloc, .{
                .id = self.frag_bytes.items[base..id_end],
                .name = self.frag_bytes.items[id_end..name_end],
                .arguments = self.frag_bytes.items[name_end..],
            });
        }
    }

    /// Position of `index` in `calls` (sorted), i.e. its slot or the slot where
    /// it would be inserted.
    fn slot(self: *const Reducer, index: u32) usize {
        var lo: usize = 0;
        var hi: usize = self.calls.items.len;
        while (lo < hi) {
            const mid = lo + (hi - lo) / 2;
            if (self.calls.items[mid].index < index) lo = mid + 1 else hi = mid;
        }
        return lo;
    }

    fn find(self: *Reducer, index: u32) ?*Call {
        const at = self.slot(index);
        if (at < self.calls.items.len and self.calls.items[at].index == index) return &self.calls.items[at];
        return null;
    }

    fn callFor(self: *Reducer, index: u32) !*Call {
        const at = self.slot(index);
        if (at < self.calls.items.len and self.calls.items[at].index == index) return &self.calls.items[at];
        try self.calls.insert(self.alloc, at, .{ .index = index });
        return &self.calls.items[at];
    }
};

fn objectOf(value: std.json.Value) !std.json.ObjectMap {
    return if (value == .object) value.object else error.InvalidChunk;
}

fn optionalObject(object: std.json.ObjectMap, key: []const u8) !?std.json.ObjectMap {
    const value = object.get(key) orelse return null;
    return switch (value) {
        .object => |o| o,
        .null => null,
        else => error.InvalidChunk,
    };
}

fn optionalString(object: std.json.ObjectMap, key: []const u8) !?[]const u8 {
    const value = object.get(key) orelse return null;
    return switch (value) {
        .string => |s| s,
        .null => null,
        else => error.InvalidChunk,
    };
}

fn optionalArray(object: std.json.ObjectMap, key: []const u8) !?[]const std.json.Value {
    const value = object.get(key) orelse return null;
    return switch (value) {
        .array => |a| a.items,
        .null => null,
        else => error.InvalidChunk,
    };
}

/// Streaming tool calls are addressed by `index`; a chunk without one is malformed.
fn toolCallIndex(entry: std.json.ObjectMap) !u32 {
    const value = entry.get("index") orelse return error.InvalidChunk;
    const n: i64 = switch (value) {
        .integer => |i| i,
        .float => |f| if (f >= 0 and f <= @as(f64, std.math.maxInt(u32)) and @trunc(f) == f)
            @intFromFloat(f)
        else
            return error.InvalidChunk,
        else => return error.InvalidChunk,
    };
    if (n < 0 or n > std.math.maxInt(u32)) return error.InvalidChunk;
    return @intCast(n);
}
