//! T-4 loop pure logic: request assembly, item construction, argument
//! validation, tool-call pairing repair, rejection classification, token
//! estimation and mid-turn tail merge.
//!
//! Pure functions, no IO. Items are std.json.Value (.array of .object) in
//! native chat-completions shape. Semantics follow FreeHand agent.py /
//! providers.py @ f0e2395.
//!
//! Ownership: every string, key, array and object inside a returned value is
//! independently allocated with `alloc`; callers free recursively (the tests'
//! freeValue does exactly that).
const std = @import("std");
const provider = @import("provider.zig");
const compaction = @import("compaction.zig");

const Allocator = std.mem.Allocator;
const Value = std.json.Value;
const ObjectMap = std.json.ObjectMap;
const Array = std.json.Array;

// ---------------------------------------------------------------- helpers

/// Deep copy where every key and string is an independent dupe.
fn clone(alloc: Allocator, v: Value) Allocator.Error!Value {
    switch (v) {
        .null, .bool, .integer, .float => return v,
        .number_string => |s| return .{ .number_string = try alloc.dupe(u8, s) },
        .string => |s| return .{ .string = try alloc.dupe(u8, s) },
        .array => |a| {
            var out = Array.init(alloc);
            errdefer deinitArray(alloc, &out);
            for (a.items) |it| try out.append(try clone(alloc, it));
            return .{ .array = out };
        },
        .object => |o| {
            var out: ObjectMap = .empty;
            errdefer deinitObject(alloc, &out);
            var it = o.iterator();
            while (it.next()) |e| {
                const key = try alloc.dupe(u8, e.key_ptr.*);
                errdefer alloc.free(key);
                try out.put(alloc, key, try clone(alloc, e.value_ptr.*));
            }
            return .{ .object = out };
        },
    }
}

fn deinitArray(alloc: Allocator, a: *Array) void {
    for (a.items) |*it| deinitValue(alloc, it);
    a.deinit();
}

fn deinitObject(alloc: Allocator, o: *ObjectMap) void {
    var it = o.iterator();
    while (it.next()) |e| {
        alloc.free(e.key_ptr.*);
        deinitValue(alloc, e.value_ptr);
    }
    o.deinit(alloc);
}

fn deinitValue(alloc: Allocator, v: *Value) void {
    switch (v.*) {
        .array => |*a| deinitArray(alloc, a),
        .object => |*o| deinitObject(alloc, o),
        .string => |s| alloc.free(s),
        .number_string => |s| alloc.free(s),
        else => {},
    }
}

/// Put a freshly duped string under a freshly duped key.
fn putStr(alloc: Allocator, o: *ObjectMap, key: []const u8, text: []const u8) !void {
    const k = try alloc.dupe(u8, key);
    errdefer alloc.free(k);
    const s = try alloc.dupe(u8, text);
    errdefer alloc.free(s);
    try o.put(alloc, k, .{ .string = s });
}

/// Replace the value stored under an existing key, freeing the old value.
/// The key stays owned by the map; only the payload changes.
fn replaceExisting(alloc: Allocator, o: *ObjectMap, key: []const u8, new: Value) void {
    const entry = o.getEntry(key).?;
    deinitValue(alloc, entry.value_ptr);
    entry.value_ptr.* = new;
}

fn getStr(v: Value, key: []const u8) ?[]const u8 {
    if (v != .object) return null;
    const f = v.object.get(key) orelse return null;
    return if (f == .string) f.string else null;
}

fn roleIs(v: Value, role: []const u8) bool {
    const r = getStr(v, "role") orelse return false;
    return std.mem.eql(u8, r, role);
}

/// Concatenate the `text` fields of content parts into one plain string.
fn flattenParts(alloc: Allocator, parts: Array) !Value {
    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(alloc);
    for (parts.items) |part| {
        if (getStr(part, "text")) |t| try buf.appendSlice(alloc, t);
    }
    return .{ .string = try buf.toOwnedSlice(alloc) };
}

// ------------------------------------------------------------- assembly

pub fn buildMessages(alloc: Allocator, prompt: []const u8, items: Value) !Value {
    var msgs = Array.init(alloc);
    errdefer deinitArray(alloc, &msgs);

    var sys: ObjectMap = .empty;
    errdefer deinitObject(alloc, &sys);
    try putStr(alloc, &sys, "role", "system");
    try putStr(alloc, &sys, "content", prompt);
    try msgs.append(.{ .object = sys });

    if (items != .array) return .{ .array = msgs };
    for (items.array.items) |item| {
        if (roleIs(item, "assistant")) {
            const content = if (item == .object) item.object.get("content") else null;
            const calls = if (item == .object) item.object.get("tool_calls") else null;
            const has_calls = calls != null and calls.? == .array and calls.?.array.items.len > 0;
            const has_content = content != null and content.? == .string and content.?.string.len > 0;
            // A cut-off reply with neither content nor calls: most APIs reject it.
            if (!has_content and !has_calls) continue;
            var m = try clone(alloc, item);
            errdefer deinitValue(alloc, &m);
            if (content == null) {
                try putStr(alloc, &m.object, "content", "");
            } else if (content.? == .null) {
                // Several OpenAI-compatible gateways reject null assistant content.
                replaceExisting(alloc, &m.object, "content", .{ .string = try alloc.dupe(u8, "") });
            }
            try msgs.append(m);
        } else if (roleIs(item, "tool")) {
            var m = try clone(alloc, item);
            errdefer deinitValue(alloc, &m);
            const content = m.object.get("content");
            if (content != null and content.? == .array) {
                const flat = try flattenParts(alloc, content.?.array);
                errdefer alloc.free(flat.string);
                replaceExisting(alloc, &m.object, "content", flat);
            }
            try msgs.append(m);
        } else {
            try msgs.append(try clone(alloc, item));
        }
    }
    return .{ .array = msgs };
}

pub fn toolSpecs(alloc: Allocator) !Value {
    var specs = Array.init(alloc);
    errdefer deinitArray(alloc, &specs);

    var tool: ObjectMap = .empty;
    errdefer deinitObject(alloc, &tool);
    try putStr(alloc, &tool, "type", "function");

    var f: ObjectMap = .empty;
    errdefer deinitObject(alloc, &f);
    try putStr(alloc, &f, "name", "bash");
    try putStr(alloc, &f, "description",
        \\Run a bash command (bash -lc) in the session workdir. Returns combined stdout+stderr
        \\and the exit code; the process group is killed after timeout_s seconds. For a job
        \\that should keep running, start it detached and log to a file:
        \\nohup CMD > LOG 2>&1 &  then read LOG later.
    );

    var params: ObjectMap = .empty;
    errdefer deinitObject(alloc, &params);
    try putStr(alloc, &params, "type", "object");

    var props: ObjectMap = .empty;
    errdefer deinitObject(alloc, &props);
    {
        var command: ObjectMap = .empty;
        errdefer deinitObject(alloc, &command);
        try putStr(alloc, &command, "type", "string");
        try props.put(alloc, try alloc.dupe(u8, "command"), .{ .object = command });
    }
    {
        var timeout: ObjectMap = .empty;
        errdefer deinitObject(alloc, &timeout);
        try putStr(alloc, &timeout, "type", "integer");
        try putStr(alloc, &timeout, "description", "seconds before the command is killed");
        try props.put(alloc, try alloc.dupe(u8, "timeout_s"), .{ .object = timeout });
    }
    {
        var desc: ObjectMap = .empty;
        errdefer deinitObject(alloc, &desc);
        try putStr(alloc, &desc, "type", "string");
        try putStr(alloc, &desc, "description",
            \\Required: a clear, concise description of what this command does, in active voice
            \\and in the person's language. Describe what it does in plain words; do not echo
            \\the command's text, flags or file paths. Keep simple commands brief (about 5-10
            \\words); add context for commands that are harder to parse at a glance.
        );
        try props.put(alloc, try alloc.dupe(u8, "description"), .{ .object = desc });
    }
    try params.put(alloc, try alloc.dupe(u8, "properties"), .{ .object = props });

    var required = Array.init(alloc);
    errdefer deinitArray(alloc, &required);
    try required.append(.{ .string = try alloc.dupe(u8, "command") });
    try required.append(.{ .string = try alloc.dupe(u8, "description") });
    try params.put(alloc, try alloc.dupe(u8, "required"), .{ .array = required });
    try params.put(alloc, try alloc.dupe(u8, "additionalProperties"), .{ .bool = false });

    try f.put(alloc, try alloc.dupe(u8, "parameters"), .{ .object = params });
    try tool.put(alloc, try alloc.dupe(u8, "function"), .{ .object = f });
    try specs.append(.{ .object = tool });
    return .{ .array = specs };
}

pub fn requestBody(alloc: Allocator, model: []const u8, prompt: []const u8, items: Value) !Value {
    var body: ObjectMap = .empty;
    errdefer deinitObject(alloc, &body);
    try putStr(alloc, &body, "model", model);
    try body.put(alloc, try alloc.dupe(u8, "messages"), try buildMessages(alloc, prompt, items));
    try body.put(alloc, try alloc.dupe(u8, "tools"), try toolSpecs(alloc));
    try body.put(alloc, try alloc.dupe(u8, "stream"), .{ .bool = true });
    var opts: ObjectMap = .empty;
    errdefer deinitObject(alloc, &opts);
    try opts.put(alloc, try alloc.dupe(u8, "include_usage"), .{ .bool = true });
    try body.put(alloc, try alloc.dupe(u8, "stream_options"), .{ .object = opts });
    return .{ .object = body };
}

/// Tool-less summary request body (compaction). Same ownership rules as
/// requestBody: every key/string/nested container is independently allocated;
/// the caller frees recursively with freeValue.
pub fn summaryRequestBody(alloc: Allocator, model: []const u8, summary_prompt: []const u8) !Value {
    var body: ObjectMap = .empty;
    errdefer deinitObject(alloc, &body);
    try putStr(alloc, &body, "model", model);

    var msgs = Array.init(alloc);
    errdefer deinitArray(alloc, &msgs);
    var sys: ObjectMap = .empty;
    errdefer deinitObject(alloc, &sys);
    try putStr(alloc, &sys, "role", "system");
    try putStr(alloc, &sys, "content", compaction.SYSTEM);
    try msgs.append(.{ .object = sys });
    var usr: ObjectMap = .empty;
    errdefer deinitObject(alloc, &usr);
    try putStr(alloc, &usr, "role", "user");
    try putStr(alloc, &usr, "content", summary_prompt);
    try msgs.append(.{ .object = usr });
    try body.put(alloc, try alloc.dupe(u8, "messages"), .{ .array = msgs });

    try body.put(alloc, try alloc.dupe(u8, "stream"), .{ .bool = true });
    var opts: ObjectMap = .empty;
    errdefer deinitObject(alloc, &opts);
    try opts.put(alloc, try alloc.dupe(u8, "include_usage"), .{ .bool = true });
    try body.put(alloc, try alloc.dupe(u8, "stream_options"), .{ .object = opts });
    return .{ .object = body };
}

// ------------------------------------------------------- item construction

pub fn assistantItem(alloc: Allocator, reply: struct {
    content: ?[]const u8,
    tool_calls: []const provider.ToolCall,
}) !Value {
    var item: ObjectMap = .empty;
    errdefer deinitObject(alloc, &item);
    try putStr(alloc, &item, "role", "assistant");
    if (reply.tool_calls.len > 0) {
        if (reply.content) |c| {
            try putStr(alloc, &item, "content", c);
        } else {
            try item.put(alloc, try alloc.dupe(u8, "content"), .null);
        }
        var calls = Array.init(alloc);
        errdefer deinitArray(alloc, &calls);
        for (reply.tool_calls) |tc| {
            var call: ObjectMap = .empty;
            errdefer deinitObject(alloc, &call);
            try putStr(alloc, &call, "id", tc.id);
            try putStr(alloc, &call, "type", "function");
            var func: ObjectMap = .empty;
            errdefer deinitObject(alloc, &func);
            try putStr(alloc, &func, "name", tc.name);
            try putStr(alloc, &func, "arguments", tc.arguments);
            try call.put(alloc, try alloc.dupe(u8, "function"), .{ .object = func });
            try calls.append(.{ .object = call });
        }
        try item.put(alloc, try alloc.dupe(u8, "tool_calls"), .{ .array = calls });
    } else {
        try putStr(alloc, &item, "content", reply.content orelse "");
    }
    return .{ .object = item };
}

pub fn toolResultItem(alloc: Allocator, call_id: []const u8, output: []const u8) !Value {
    var item: ObjectMap = .empty;
    errdefer deinitObject(alloc, &item);
    try putStr(alloc, &item, "role", "tool");
    try putStr(alloc, &item, "tool_call_id", call_id);
    try putStr(alloc, &item, "content", output);
    return .{ .object = item };
}

// -------------------------------------------------------------- validation

/// Why a tool call cannot run as given, or null (FreeHand invalid_arguments).
/// Streamed tool inputs can arrive truncated or mistyped.
pub fn invalidArguments(alloc: Allocator, name: []const u8, args: Value) !?[]const u8 {
    if (args != .object) {
        return try std.fmt.allocPrint(alloc, "{s}: arguments must be a JSON object; nothing was run", .{name});
    }
    const command = args.object.get("command");
    if (command == null or command.? != .string) {
        const received = try std.json.Stringify.valueAlloc(alloc, args, .{});
        defer alloc.free(received);
        return try std.fmt.allocPrint(alloc, "{s}: missing or invalid argument(s) command; nothing was run. Received: {s}", .{ name, received[0..@min(received.len, 500)] });
    }
    if (args.object.get("timeout_s")) |t| {
        const ok = switch (t) {
            .integer, .float, .number_string => true,
            .string => |s| blk: {
                const trimmed = std.mem.trim(u8, s, " \t\r\n");
                if (trimmed.len == 0) break :blk false;
                for (trimmed) |ch| {
                    if (!std.ascii.isDigit(ch)) break :blk false;
                }
                break :blk true;
            },
            else => false,
        };
        if (!ok) {
            return try std.fmt.allocPrint(alloc, "{s}: timeout_s must be a number of seconds; nothing was run", .{name});
        }
    }
    return null;
}

// ------------------------------------------------------------ call pairing

/// Call ids without a matching tool result, in transcript order.
pub fn openCalls(alloc: Allocator, items: Value) ![]const []const u8 {
    var open: std.ArrayList([]const u8) = .empty;
    errdefer {
        for (open.items) |id| alloc.free(id);
        open.deinit(alloc);
    }
    if (items != .array) return try open.toOwnedSlice(alloc);
    const list = items.array.items;
    for (list) |item| {
        if (!roleIs(item, "assistant")) continue;
        const calls = item.object.get("tool_calls") orelse continue;
        if (calls != .array) continue;
        for (calls.array.items) |call| {
            const id = getStr(call, "id") orelse continue;
            var answered = false;
            for (list) |other| {
                if (!roleIs(other, "tool")) continue;
                if (getStr(other, "tool_call_id")) |tid| {
                    if (std.mem.eql(u8, tid, id)) {
                        answered = true;
                        break;
                    }
                }
            }
            if (!answered) try open.append(alloc, try alloc.dupe(u8, id));
        }
    }
    return try open.toOwnedSlice(alloc);
}

/// Missing tool messages go right after their assistant message, which must
/// be followed by tool messages. Modifies items in place; returns insert count.
pub fn pairCalls(alloc: Allocator, items: *Value, text: []const u8) !usize {
    if (items.* != .array) return 0;
    const open = try openCalls(alloc, items.*);
    defer {
        for (open) |id| alloc.free(id);
        alloc.free(open);
    }
    if (open.len == 0) return 0;

    var added: usize = 0;
    var i: usize = 0;
    while (i < items.array.items.len) {
        var new: std.ArrayList(Value) = .empty;
        defer new.deinit(alloc);
        if (roleIs(items.array.items[i], "assistant")) {
            if (items.array.items[i].object.get("tool_calls")) |calls| {
                if (calls == .array) {
                    for (calls.array.items) |call| {
                        const id = getStr(call, "id") orelse continue;
                        for (open) |oid| {
                            if (std.mem.eql(u8, oid, id)) {
                                try new.append(alloc, try toolResultItem(alloc, id, text));
                                break;
                            }
                        }
                    }
                }
            }
        }
        if (new.items.len > 0) {
            // Insert after the assistant's existing tool results so already
            // answered calls keep their positions; order stays stable.
            var pos = i + 1;
            while (pos < items.array.items.len and roleIs(items.array.items[pos], "tool")) : (pos += 1) {}
            try items.array.insertSlice(pos, new.items);
            added += new.items.len;
            i = pos + new.items.len;
        } else {
            i += 1;
        }
    }
    return added;
}

// ------------------------------------------------------ rejection detection

fn containsIgnoreCase(haystack: []const u8, needle: []const u8) bool {
    if (needle.len > haystack.len) return false;
    var i: usize = 0;
    while (i + needle.len <= haystack.len) : (i += 1) {
        if (std.ascii.eqlIgnoreCase(haystack[i .. i + needle.len], needle)) return true;
    }
    return false;
}

fn containsAnyIgnoreCase(body: []const u8, needles: []const []const u8) bool {
    for (needles) |n| {
        if (containsIgnoreCase(body, n)) return true;
    }
    return false;
}

/// Whether an API rejection points at the edited history rather than at the
/// request itself (FreeHand ModelError.rejects_transcript_edit).
pub fn rejectsTranscriptEdit(status: u16, body: []const u8) bool {
    if (status == 400) return true;
    if (status == 422) {
        // Only content-schema diagnostics identify the edited history, not
        // tool definitions (tools[...]) or model settings.
        const located = containsAnyIgnoreCase(body, &.{ "messages[", "input[", "messages.", "input." });
        const schema = containsAnyIgnoreCase(body, &.{ "missing field", "invalid type", "unknown variant", "unknown field" });
        return located and schema;
    }
    if (status == 200) {
        // A gateway can accept the HTTP request and reject its tool history
        // inside the stream.
        const coded = containsAnyIgnoreCase(body, &.{ "validation_error", "invalid_request_error" });
        const unpaired = containsAnyIgnoreCase(body, &.{
            "no tool call found for function call output",
            "No tool output found for function call",
            "`tool_use` ids were found without `tool_result` blocks",
            "must be followed by tool messages responding to each",
            "number of function response parts",
            "not the same number of function calls and responses",
        });
        return coded and unpaired;
    }
    return false;
}

// ------------------------------------------------------------- token estimate

const image_tokens_est: u64 = 1500;

fn isImageType(t: []const u8) bool {
    return std.mem.eql(u8, t, "image_url") or std.mem.eql(u8, t, "input_image") or std.mem.eql(u8, t, "image");
}

/// Copy with image data stripped; count images on the way.
fn stripImages(alloc: Allocator, v: Value, images: *u64) Allocator.Error!Value {
    switch (v) {
        .object => |o| {
            if (getStr(v, "type")) |t| {
                if (isImageType(t)) {
                    images.* += 1;
                    var stub: ObjectMap = .empty;
                    errdefer deinitObject(alloc, &stub);
                    try putStr(alloc, &stub, "type", t);
                    return .{ .object = stub };
                }
            }
            var out: ObjectMap = .empty;
            errdefer deinitObject(alloc, &out);
            var it = o.iterator();
            while (it.next()) |e| {
                const key = try alloc.dupe(u8, e.key_ptr.*);
                errdefer alloc.free(key);
                try out.put(alloc, key, try stripImages(alloc, e.value_ptr.*, images));
            }
            return .{ .object = out };
        },
        .array => |a| {
            var out = Array.init(alloc);
            errdefer deinitArray(alloc, &out);
            for (a.items) |it| try out.append(try stripImages(alloc, it, images));
            return .{ .array = out };
        },
        else => return clone(alloc, v),
    }
}

pub fn estimateTokens(alloc: Allocator, items: Value) !u64 {
    var images: u64 = 0;
    var stripped = try stripImages(alloc, items, &images);
    defer deinitValue(alloc, &stripped);
    const text = try std.json.Stringify.valueAlloc(alloc, stripped, .{});
    defer alloc.free(text);
    return (text.len + 3) / 4 + images * image_tokens_est;
}

// ----------------------------------------------------------- mid-turn merge

pub fn mergeTail(alloc: Allocator, edited: Value, old: Value, saved_len: usize) !Value {
    var out = Array.init(alloc);
    errdefer deinitArray(alloc, &out);
    if (edited == .array) {
        for (edited.array.items) |it| try out.append(try clone(alloc, it));
    }
    if (old == .array and saved_len < old.array.items.len) {
        for (old.array.items[saved_len..]) |it| try out.append(try clone(alloc, it));
    }
    return .{ .array = out };
}
