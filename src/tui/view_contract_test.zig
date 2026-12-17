//! M3 view contract tests (docs/m3-view-interface.md). RED until view.zig exists.
const std = @import("std");
const view = @import("view.zig");

const alloc = std.testing.allocator;

fn item(json: []const u8) !std.json.Parsed(std.json.Value) {
    return std.json.parseFromSlice(std.json.Value, alloc, json, .{});
}

fn joined(lines: []const view.Line, buf: *std.ArrayList(u8)) !void {
    for (lines) |l| {
        try buf.appendSlice(alloc, l.text);
        try buf.append(alloc, '\n');
    }
}

test "user item renders with prefix" {
    var p = try item("{\"role\":\"user\",\"content\":\"do the task\"}");
    defer p.deinit();
    const lines = try view.renderItem(alloc, p.value, 80, 20);
    defer view.freeLines(alloc, lines);
    try std.testing.expect(lines.len >= 1);
    try std.testing.expectEqual(view.Line.Kind.user, lines[0].kind);
    try std.testing.expect(std.mem.indexOf(u8, lines[0].text, "do the task") != null);
}

test "assistant plain text" {
    var p = try item("{\"role\":\"assistant\",\"content\":\"all done\"}");
    defer p.deinit();
    const lines = try view.renderItem(alloc, p.value, 80, 20);
    defer view.freeLines(alloc, lines);
    try std.testing.expectEqual(view.Line.Kind.assistant, lines[0].kind);
    try std.testing.expect(std.mem.indexOf(u8, lines[0].text, "all done") != null);
}

test "assistant tool call shows bash command" {
    var p = try item("{\"role\":\"assistant\",\"content\":null,\"tool_calls\":[{\"id\":\"c1\",\"type\":\"function\",\"function\":{\"name\":\"bash\",\"arguments\":\"{\\\"command\\\":\\\"echo hi\\\"}\"}}]}");
    defer p.deinit();
    const lines = try view.renderItem(alloc, p.value, 80, 20);
    defer view.freeLines(alloc, lines);
    var found = false;
    for (lines) |l| {
        if (l.kind == .tool_call and std.mem.indexOf(u8, l.text, "echo hi") != null) found = true;
    }
    try std.testing.expect(found);
}

test "long tool result truncates middle" {
    var big: std.ArrayList(u8) = .empty;
    defer big.deinit(alloc);
    try big.appendSlice(alloc, "{\"role\":\"tool\",\"tool_call_id\":\"c1\",\"content\":\"");
    for (0..60) |i| {
        const line = try std.fmt.allocPrint(alloc, "line {d}\\n", .{i});
        defer alloc.free(line);
        try big.appendSlice(alloc, line);
    }
    try big.appendSlice(alloc, "\"}");
    var p = try std.json.parseFromSlice(std.json.Value, alloc, big.items, .{});
    defer p.deinit();
    const lines = try view.renderItem(alloc, p.value, 80, 20);
    defer view.freeLines(alloc, lines);
    try std.testing.expect(lines.len <= 22); // 20 + marker + slack
    var has_marker = false;
    for (lines) |l| {
        if (std.mem.indexOf(u8, l.text, "omitted") != null) has_marker = true;
    }
    try std.testing.expect(has_marker);
}

test "wrap respects display width and utf8" {
    var p = try item("{\"role\":\"user\",\"content\":\"\u{4f60}\u{597d}\u{4f60}\u{597d}\u{4f60}\u{597d}\"}");
    defer p.deinit();
    const lines = try view.renderItem(alloc, p.value, 8, 20); // 6 CJK chars = 12 cols > 8
    defer view.freeLines(alloc, lines);
    try std.testing.expect(lines.len >= 2);
    for (lines) |l| {
        try std.testing.expect(std.unicode.utf8ValidateSlice(l.text));
    }
}

test "control characters are sanitized" {
    var p = try item("{\"role\":\"user\",\"content\":\"a\\u001b[31mb\"}");
    defer p.deinit();
    const lines = try view.renderItem(alloc, p.value, 80, 20);
    defer view.freeLines(alloc, lines);
    // The injected ESC must not survive as a raw control byte in the payload.
    // (Style codes added by the renderer itself are allowed; check the text
    // after the last style reset contains no ESC.)
    for (lines) |l| {
        const last_reset = std.mem.lastIndexOf(u8, l.text, "\x1b[0m");
        const tail = if (last_reset) |i| l.text[i + 4 ..] else l.text;
        try std.testing.expect(std.mem.indexOfScalar(u8, tail, 0x1b) == null);
    }
}

test "renderTranscript concatenates items in order" {
    var p1 = try item("{\"role\":\"user\",\"content\":\"first\"}");
    defer p1.deinit();
    var p2 = try item("{\"role\":\"assistant\",\"content\":\"second\"}");
    defer p2.deinit();
    const items = [_]std.json.Value{ p1.value, p2.value };
    const lines = try view.renderTranscript(alloc, &items, 80);
    defer view.freeLines(alloc, lines);
    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(alloc);
    try joined(lines, &buf);
    const pos_first = std.mem.indexOf(u8, buf.items, "first").?;
    const pos_second = std.mem.indexOf(u8, buf.items, "second").?;
    try std.testing.expect(pos_first < pos_second);
}
