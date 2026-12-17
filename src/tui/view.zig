//! M3 transcript view: render transcript items as styled ANSI lines.
//! Contract: docs/m3-view-interface.md. Pure functions, no I/O; the TUI main
//! loop owns screen writes and scrolling.
const std = @import("std");
const dw = @import("display_width.zig");

const Allocator = std.mem.Allocator;
const Value = std.json.Value;

pub const Line = struct {
    text: []const u8,
    kind: Kind,

    pub const Kind = enum { user, assistant, tool_call, tool_result, note, status, divider };
};

pub fn freeLines(alloc: Allocator, lines: []Line) void {
    for (lines) |l| alloc.free(l.text);
    alloc.free(lines);
}

// ---- styling -------------------------------------------------------------

const style_user = "\x1b[36m"; // cyan
const style_tool_call = "\x1b[33m"; // yellow
const style_dim = "\x1b[2m";
const style_note = "\x1b[2;3m"; // dim italic
const reset = "\x1b[0m";

fn styled(alloc: Allocator, comptime prefix: []const u8, body: []const u8) ![]const u8 {
    return std.fmt.allocPrint(alloc, "{s}{s}{s}", .{ prefix, body, reset });
}

/// Replace control characters (except \n) with U+FFFD so transcript content
/// cannot inject terminal sequences. Renderer-added styles are applied after.
fn sanitize(alloc: Allocator, raw: []const u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(alloc);
    var i: usize = 0;
    while (i < raw.len) {
        const b = raw[i];
        if (b == '\n') {
            try out.append(alloc, b);
            i += 1;
            continue;
        }
        if (b < 0x20 or b == 0x7f) {
            try out.appendSlice(alloc, "\u{FFFD}");
            i += 1;
            continue;
        }
        if (b < 0x80) {
            try out.append(alloc, b);
            i += 1;
            continue;
        }
        const len = std.unicode.utf8ByteSequenceLength(b) catch {
            try out.appendSlice(alloc, "\u{FFFD}");
            i += 1;
            continue;
        };
        if (i + len > raw.len or !std.unicode.utf8ValidateSlice(raw[i .. i + len])) {
            try out.appendSlice(alloc, "\u{FFFD}");
            i += 1;
            continue;
        }
        const cp = std.unicode.utf8Decode(raw[i .. i + len]) catch {
            try out.appendSlice(alloc, "\u{FFFD}");
            i += 1;
            continue;
        };
        // C1 controls arrive as two-byte UTF-8 (U+0080..U+009F).
        if (cp >= 0x80 and cp <= 0x9f) {
            try out.appendSlice(alloc, "\u{FFFD}");
        } else {
            try out.appendSlice(alloc, raw[i .. i + len]);
        }
        i += len;
    }
    return out.toOwnedSlice(alloc);
}

/// Wrap one logical line (no \n) to `cols` display columns, never splitting a
/// UTF-8 sequence or a grapheme unit. Returns owned slices of `text`.
fn wrapLine(alloc: Allocator, text: []const u8, cols: u16) ![][]const u8 {
    var rows: std.ArrayList([]const u8) = .empty;
    errdefer {
        for (rows.items) |r| alloc.free(r);
        rows.deinit(alloc);
    }
    if (cols == 0) {
        try rows.append(alloc, try alloc.dupe(u8, text));
        return rows.toOwnedSlice(alloc);
    }
    var start: usize = 0;
    while (start < text.len) {
        var width: usize = 0;
        var end: usize = start;
        while (end < text.len) {
            const unit = dw.displayUnitAt(text, end);
            if (width + unit.cell_width > cols and end > start) break;
            width += unit.cell_width;
            end += unit.byte_len;
        }
        if (end == start) end = start + 1; // single over-wide unit on an empty row
        try rows.append(alloc, try alloc.dupe(u8, text[start..end]));
        start = end;
    }
    if (rows.items.len == 0) try rows.append(alloc, try alloc.dupe(u8, ""));
    return rows.toOwnedSlice(alloc);
}

fn appendWrapped(
    alloc: Allocator,
    out: *std.ArrayList(Line),
    kind: Line.Kind,
    comptime prefix: []const u8,
    body: []const u8,
    cols: u16,
    first_prefix: []const u8,
) !void {
    var logical = std.mem.splitScalar(u8, body, '\n');
    var first = true;
    while (logical.next()) |part| {
        const rows = try wrapLine(alloc, part, cols);
        defer {
            for (rows) |r| alloc.free(r);
            alloc.free(rows);
        }
        for (rows, 0..) |row, ri| {
            const lead: []const u8 = if (first and ri == 0) first_prefix else "";
            const plain = try std.fmt.allocPrint(alloc, "{s}{s}", .{ lead, row });
            defer alloc.free(plain);
            const text = try styled(alloc, prefix, plain);
            errdefer alloc.free(text);
            try out.append(alloc, .{ .text = text, .kind = kind });
        }
        first = false;
    }
}

// ---- item rendering ------------------------------------------------------

fn getStr(v: Value, key: []const u8) ?[]const u8 {
    if (v != .object) return null;
    const f = v.object.get(key) orelse return null;
    return if (f == .string) f.string else null;
}

/// Content may be a plain string or an array of {type:text,text:...} parts.
fn contentText(alloc: Allocator, item: Value) !?[]u8 {
    const c = if (item == .object) item.object.get("content") orelse return null else return null;
    switch (c) {
        .string => |s| return try alloc.dupe(u8, s),
        .array => |a| {
            var buf: std.ArrayList(u8) = .empty;
            errdefer buf.deinit(alloc);
            for (a.items) |part| {
                if (getStr(part, "text")) |t| try buf.appendSlice(alloc, t);
            }
            return try buf.toOwnedSlice(alloc);
        },
        else => return null,
    }
}

fn bashCommandOf(alloc: Allocator, call: Value) !?[]u8 {
    const fn_obj = if (call == .object) call.object.get("function") orelse return null else return null;
    const args_str = getStr(fn_obj, "arguments") orelse return null;
    var parsed = std.json.parseFromSlice(Value, alloc, args_str, .{}) catch return null;
    defer parsed.deinit();
    const cmd = getStr(parsed.value, "command") orelse return null;
    // First line only, clipped to 80 display columns.
    const first_line = if (std.mem.indexOfScalar(u8, cmd, '\n')) |i| cmd[0..i] else cmd;
    const rows = try wrapLine(alloc, first_line, 80);
    defer {
        for (rows) |r| alloc.free(r);
        alloc.free(rows);
    }
    return try alloc.dupe(u8, rows[0]);
}

pub fn renderItem(alloc: Allocator, item: Value, cols: u16, max_tool_lines: usize) ![]Line {
    var out: std.ArrayList(Line) = .empty;
    errdefer {
        for (out.items) |l| alloc.free(l.text);
        out.deinit(alloc);
    }
    const role = getStr(item, "role") orelse "unknown";

    if (std.mem.eql(u8, role, "user")) {
        if (try contentText(alloc, item)) |raw| {
            defer alloc.free(raw);
            const clean = try sanitize(alloc, raw);
            defer alloc.free(clean);
            try appendWrapped(alloc, &out, .user, style_user, clean, cols, "\u{203A} ");
        }
    } else if (std.mem.eql(u8, role, "assistant")) {
        if (try contentText(alloc, item)) |raw| {
            defer alloc.free(raw);
            if (std.mem.trim(u8, raw, " \t\r\n").len > 0) {
                const clean = try sanitize(alloc, raw);
                defer alloc.free(clean);
                try appendWrapped(alloc, &out, .assistant, "", clean, cols, "");
            }
        }
        if (item == .object) {
            if (item.object.get("tool_calls")) |calls| {
                if (calls == .array) {
                    for (calls.array.items) |call| {
                        const cmd = (try bashCommandOf(alloc, call)) orelse try alloc.dupe(u8, "?");
                        defer alloc.free(cmd);
                        const clean = try sanitize(alloc, cmd);
                        defer alloc.free(clean);
                        const body = try std.fmt.allocPrint(alloc, "\u{2699} bash: {s}", .{clean});
                        defer alloc.free(body);
                        try appendWrapped(alloc, &out, .tool_call, style_tool_call, body, cols, "");
                    }
                }
            }
        }
    } else if (std.mem.eql(u8, role, "tool")) {
        if (try contentText(alloc, item)) |raw| {
            defer alloc.free(raw);
            const clean = try sanitize(alloc, raw);
            defer alloc.free(clean);
            // Split into logical lines, truncate the middle beyond the budget.
            var logical: std.ArrayList([]const u8) = .empty;
            defer logical.deinit(alloc);
            var it = std.mem.splitScalar(u8, clean, '\n');
            while (it.next()) |part| try logical.append(alloc, part);
            // Drop a trailing empty piece from a final newline.
            if (logical.items.len > 1 and logical.items[logical.items.len - 1].len == 0) {
                _ = logical.pop();
            }
            const n = logical.items.len;
            if (n <= max_tool_lines) {
                for (logical.items) |part| {
                    try appendWrapped(alloc, &out, .tool_result, style_dim, part, cols, "  ");
                }
            } else {
                const head = max_tool_lines / 2;
                const tail = max_tool_lines - head;
                for (logical.items[0..head]) |part| {
                    try appendWrapped(alloc, &out, .tool_result, style_dim, part, cols, "  ");
                }
                const marker = try std.fmt.allocPrint(alloc, "  ...[{d} lines omitted]...", .{n - max_tool_lines});
                defer alloc.free(marker);
                const text = try styled(alloc, style_note, marker);
                errdefer alloc.free(text);
                try out.append(alloc, .{ .text = text, .kind = .tool_result });
                for (logical.items[n - tail ..]) |part| {
                    try appendWrapped(alloc, &out, .tool_result, style_dim, part, cols, "  ");
                }
            }
        }
    } else {
        // system / harness notes / anything else: dim italic.
        if (try contentText(alloc, item)) |raw| {
            defer alloc.free(raw);
            const clean = try sanitize(alloc, raw);
            defer alloc.free(clean);
            try appendWrapped(alloc, &out, .note, style_note, clean, cols, "");
        }
    }
    return out.toOwnedSlice(alloc);
}

pub fn renderTranscript(alloc: Allocator, items: []const Value, cols: u16) ![]Line {
    var out: std.ArrayList(Line) = .empty;
    errdefer {
        for (out.items) |l| alloc.free(l.text);
        out.deinit(alloc);
    }
    for (items) |item| {
        const lines = try renderItem(alloc, item, cols, 20);
        defer alloc.free(lines);
        for (lines) |l| {
            try out.append(alloc, l);
        }
    }
    return out.toOwnedSlice(alloc);
}
