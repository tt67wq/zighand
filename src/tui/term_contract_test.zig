//! M3 term contract tests (docs/m3-term-interface.md). RED until term.zig exists.
const std = @import("std");
const term = @import("term.zig");

fn expectKey(bytes: []const u8, expected: term.Key, consumed: usize) !void {
    const r = term.parseKey(bytes);
    try std.testing.expectEqual(consumed, r.consumed);
    try std.testing.expectEqualDeep(expected, r.key);
}

test "printable ascii and utf8 chars" {
    try expectKey("a", .{ .char = 'a' }, 1);
    try expectKey("\u{4f60}\u{597d}", .{ .char = 0x4f60 }, 3); // 你
    try expectKey("\u{1F44D}", .{ .char = 0x1F44D }, 4); // 👍
}

test "enter cr and lf" {
    try expectKey("\r", .enter, 1);
    try expectKey("\n", .enter, 1);
}

test "backspace variants" {
    try expectKey("\x7f", .backspace, 1);
    try expectKey("\x08", .backspace, 1);
}

test "csi arrows" {
    try expectKey("\x1b[A", .up, 3);
    try expectKey("\x1b[B", .down, 3);
    try expectKey("\x1b[C", .right, 3);
    try expectKey("\x1b[D", .left, 3);
    try expectKey("\x1bOA", .up, 3);
    try expectKey("\x1bOD", .left, 3);
}

test "home end delete" {
    try expectKey("\x1b[H", .home, 3);
    try expectKey("\x1b[F", .end, 3);
    try expectKey("\x1b[1~", .home, 4);
    try expectKey("\x1b[4~", .end, 4);
    try expectKey("\x1b[3~", .delete, 4);
}

test "ctrl letters" {
    try expectKey("\x01", .ctrl_a, 1);
    try expectKey("\x03", .ctrl_c, 1);
    try expectKey("\x04", .ctrl_d, 1);
    try expectKey("\x05", .ctrl_e, 1);
    try expectKey("\x0b", .ctrl_k, 1);
    try expectKey("\x0c", .ctrl_l, 1);
    try expectKey("\x15", .ctrl_u, 1);
    try expectKey("\x17", .ctrl_w, 1);
    try expectKey("\t", .tab, 1);
}

test "alt word motion and alt backspace" {
    try expectKey("\x1bb", .alt_b, 2);
    try expectKey("\x1bf", .alt_f, 2);
    try expectKey("\x1b\x7f", .alt_backspace, 2);
}

test "incomplete sequences ask for more bytes" {
    try std.testing.expectEqual(@as(usize, 0), term.parseKey("\x1b").consumed);
    try std.testing.expectEqual(@as(usize, 0), term.parseKey("\x1b[").consumed);
    try std.testing.expectEqual(@as(usize, 0), term.parseKey("\x1bO").consumed);
    try std.testing.expectEqual(@as(usize, 0), term.parseKey("\x1b[3").consumed);
    // truncated utf8
    try std.testing.expectEqual(@as(usize, 0), term.parseKey("\xe4\xbd").consumed);
}

test "lone escape followed by non-sequence byte" {
    try expectKey("\x1bx", .escape, 1);
}

test "unknown csi consumes whole sequence without eating next input" {
    const r = term.parseKey("\x1b[99Za");
    try std.testing.expectEqual(term.Key.unknown, r.key);
    try std.testing.expectEqual(@as(usize, 5), r.consumed); // \x1b[99Z
    const next = term.parseKey("a");
    try std.testing.expectEqualDeep(term.Key{ .char = 'a' }, next.key);
}

test "empty input" {
    const r = term.parseKey("");
    try std.testing.expectEqual(@as(usize, 0), r.consumed);
}
