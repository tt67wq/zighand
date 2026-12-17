//! M3 input contract tests (docs/m3-input-interface.md). RED until input.zig exists.
const std = @import("std");
const input = @import("input.zig");
const term = @import("term.zig");

const alloc = std.testing.allocator;

fn typeText(ed: *input.Editor, s: []const u8) !void {
    var i: usize = 0;
    while (i < s.len) {
        const len = std.unicode.utf8ByteSequenceLength(s[i]) catch 1;
        const cp = std.unicode.utf8Decode(s[i .. i + len]) catch 0xFFFD;
        _ = try ed.feed(.{ .char = cp });
        i += len;
    }
}

test "insert and take" {
    var ed = input.Editor.init(alloc);
    defer ed.deinit();
    try typeText(&ed, "hello");
    try std.testing.expectEqualStrings("hello", ed.text());
    try std.testing.expect(try ed.feed(.enter));
    const taken = try ed.takeText();
    defer alloc.free(taken);
    try std.testing.expectEqualStrings("hello", taken);
    try std.testing.expect(ed.isEmpty());
}

test "enter on empty is a no-op" {
    var ed = input.Editor.init(alloc);
    defer ed.deinit();
    try std.testing.expect(!(try ed.feed(.enter)));
    const taken = try ed.takeText();
    defer alloc.free(taken);
    try std.testing.expectEqualStrings("", taken);
}

test "utf8 backspace deletes codepoints not bytes" {
    var ed = input.Editor.init(alloc);
    defer ed.deinit();
    try typeText(&ed, "a\u{4f60}");
    _ = try ed.feed(.backspace);
    try std.testing.expectEqualStrings("a", ed.text());
    _ = try ed.feed(.backspace);
    try std.testing.expect(ed.isEmpty());
}

test "cursor motion by codepoint, home end" {
    var ed = input.Editor.init(alloc);
    defer ed.deinit();
    try typeText(&ed, "\u{4f60}b");
    _ = try ed.feed(.left);
    _ = try ed.feed(.left);
    try typeText(&ed, "a");
    try std.testing.expectEqualStrings("a\u{4f60}b", ed.text());
    _ = try ed.feed(.home);
    try typeText(&ed, "X");
    try std.testing.expectEqualStrings("Xa\u{4f60}b", ed.text());
    _ = try ed.feed(.end);
    try typeText(&ed, "Y");
    try std.testing.expectEqualStrings("Xa\u{4f60}bY", ed.text());
}

test "ctrl_k ctrl_u ctrl_w" {
    var ed = input.Editor.init(alloc);
    defer ed.deinit();
    try typeText(&ed, "one two three");
    _ = try ed.feed(.ctrl_w);
    try std.testing.expectEqualStrings("one two ", ed.text());
    _ = try ed.feed(.home);
    _ = try ed.feed(.ctrl_k);
    try std.testing.expect(ed.isEmpty());
    try typeText(&ed, "abc def");
    _ = try ed.feed(.left);
    _ = try ed.feed(.left);
    _ = try ed.feed(.left);
    _ = try ed.feed(.ctrl_u);
    try std.testing.expectEqualStrings("def", ed.text());
}

test "history up down with draft restore" {
    var ed = input.Editor.init(alloc);
    defer ed.deinit();
    try typeText(&ed, "first");
    _ = try ed.feed(.enter);
    { const t = try ed.takeText(); defer alloc.free(t); }
    try typeText(&ed, "second");
    _ = try ed.feed(.enter);
    { const t = try ed.takeText(); defer alloc.free(t); }
    try typeText(&ed, "draft");
    _ = try ed.feed(.up);
    try std.testing.expectEqualStrings("second", ed.text());
    _ = try ed.feed(.up);
    try std.testing.expectEqualStrings("first", ed.text());
    _ = try ed.feed(.down);
    try std.testing.expectEqualStrings("second", ed.text());
    _ = try ed.feed(.down);
    try std.testing.expectEqualStrings("draft", ed.text());
}

test "history dedup consecutive" {
    var ed = input.Editor.init(alloc);
    defer ed.deinit();
    for (0..2) |_| {
        try typeText(&ed, "same");
        _ = try ed.feed(.enter);
        const t = try ed.takeText();
        defer alloc.free(t);
    }
    try std.testing.expectEqual(@as(usize, 1), ed.history.items.len);
}

test "paste normalizes crlf and sanitizes invalid utf8" {
    var ed = input.Editor.init(alloc);
    defer ed.deinit();
    try ed.insertPaste("a\r\nb\xffc");
    try std.testing.expectEqualStrings("a\nb\u{FFFD}c", ed.text());
}

test "ctrl_c clears and flags interrupt" {
    var ed = input.Editor.init(alloc);
    defer ed.deinit();
    try typeText(&ed, "partial");
    try std.testing.expect(!(try ed.feed(.ctrl_c)));
    try std.testing.expect(ed.interrupted);
    try std.testing.expect(ed.isEmpty());
}

test "ctrl_d on empty flags interrupt, otherwise delete" {
    var ed = input.Editor.init(alloc);
    defer ed.deinit();
    try std.testing.expect(!(try ed.feed(.ctrl_d)));
    try std.testing.expect(ed.interrupted);
    ed.interrupted = false;
    try typeText(&ed, "ab");
    _ = try ed.feed(.home);
    _ = try ed.feed(.ctrl_d);
    try std.testing.expectEqualStrings("b", ed.text());
    try std.testing.expect(!ed.interrupted);
}

test "multiline home end stay within current line" {
    var ed = input.Editor.init(alloc);
    defer ed.deinit();
    try ed.insertPaste("one\ntwo");
    // cursor at end of "two"
    _ = try ed.feed(.home);
    try typeText(&ed, "X");
    try std.testing.expectEqualStrings("one\nXtwo", ed.text());
    _ = try ed.feed(.end);
    try typeText(&ed, "Y");
    try std.testing.expectEqualStrings("one\nXtwoY", ed.text());
}
