const std = @import("std");
const provider = @import("provider.zig");
const bash = @import("bash.zig");

// T-2 red tests: SSE tool_call delta reduction + process-group bash execution + middle truncation.

test "reducer merges split tool_call arguments by index and locks identity" {
    const alloc = std.testing.allocator;
    var r = provider.Reducer.init(alloc);
    defer r.deinit();

    _ = try r.accept(
        \\{"choices":[{"delta":{"role":"assistant","tool_calls":[{"index":0,"id":"call_1","type":"function","function":{"name":"bash","arguments":""}}]}}]}
        \\
    );
    _ = try r.accept(
        \\{"choices":[{"delta":{"tool_calls":[{"index":0,"function":{"arguments":"{\"command\":"}}]}}]}
        \\
    );
    _ = try r.accept(
        \\{"choices":[{"delta":{"tool_calls":[{"index":0,"function":{"arguments":"\"ls\"}"}}]}}]}
        \\
    );
    const fin = try r.finish();
    try std.testing.expectEqual(@as(usize, 1), fin.tool_calls.len);
    try std.testing.expectEqualStrings("call_1", fin.tool_calls[0].id);
    try std.testing.expectEqualStrings("bash", fin.tool_calls[0].name);
    try std.testing.expectEqualStrings("{\"command\":\"ls\"}", fin.tool_calls[0].arguments);
}

test "reducer accumulates content, handles DONE and rejects garbage" {
    const alloc = std.testing.allocator;
    var r = provider.Reducer.init(alloc);
    defer r.deinit();
    const d1 = try r.accept(
        \\{"choices":[{"delta":{"content":"Hel"}}]}
        \\
    );
    try std.testing.expectEqualStrings("Hel", d1.content.?);
    _ = try r.accept(
        \\{"choices":[{"delta":{"content":"lo"},"finish_reason":"stop"}]}
        \\
    );
    const done = try r.accept("[DONE]");
    try std.testing.expect(done.content == null);
    const fin = try r.finish();
    try std.testing.expectEqualStrings("Hello", fin.content.?);
    try std.testing.expectError(error.InvalidChunk, r.accept("{not json"));
}

test "two parallel tool calls stay separate by index" {
    const alloc = std.testing.allocator;
    var r = provider.Reducer.init(alloc);
    defer r.deinit();
    _ = try r.accept(
        \\{"choices":[{"delta":{"tool_calls":[{"index":0,"id":"a","type":"function","function":{"name":"bash","arguments":"{\"c\":1}"}},{"index":1,"id":"b","type":"function","function":{"name":"bash","arguments":"{\"c\":2}"}}]}}]}
        \\
    );
    const fin = try r.finish();
    try std.testing.expectEqual(@as(usize, 2), fin.tool_calls.len);
    try std.testing.expectEqualStrings("a", fin.tool_calls[0].id);
    try std.testing.expectEqualStrings("b", fin.tool_calls[1].id);
}

test "bash run captures output and exit code" {
    const io = std.testing.io;
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const cwd = try tmp.dir.realPathFileAlloc(io, ".", alloc);
    defer alloc.free(cwd);

    const ok = try bash.run(io, alloc, "echo hello && echo err >&2", cwd, 10);
    defer alloc.free(ok.output);
    try std.testing.expectEqual(@as(u8, 0), ok.exit_code);
    try std.testing.expect(!ok.timed_out);
    try std.testing.expect(std.mem.indexOf(u8, ok.output, "hello") != null);
    try std.testing.expect(std.mem.indexOf(u8, ok.output, "err") != null);

    const bad = try bash.run(io, alloc, "exit 3", cwd, 10);
    defer alloc.free(bad.output);
    try std.testing.expectEqual(@as(u8, 3), bad.exit_code);
}

test "bash timeout kills the whole process group" {
    const io = std.testing.io;
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const cwd = try tmp.dir.realPathFileAlloc(io, ".", alloc);
    defer alloc.free(cwd);

    const marker = try std.fs.path.join(alloc, &.{ cwd, "late.txt" });
    defer alloc.free(marker);
    const cmd = try std.fmt.allocPrint(alloc, "(sleep 3; touch {s}) & sleep 30", .{marker});
    defer alloc.free(cmd);
    const res = try bash.run(io, alloc, cmd, cwd, 1);
    defer alloc.free(res.output);
    try std.testing.expect(res.timed_out);
    try std.testing.expectEqual(@as(u8, 137), res.exit_code);
    std.Io.sleep(io, .fromSeconds(4), .real) catch {};
    std.Io.Dir.cwd().access(io, marker, .{}) catch return;
    return error.TestUnexpectedResult;
}

test "truncateMiddle keeps head and tail with pointer to full output" {
    const alloc = std.testing.allocator;
    // Zig 0.17.1: `**` is the power operator, so the 200-byte repeat is spelled with @splat.
    const text = "HEAD" ++ @as([200]u8, @splat('x')) ++ "TAIL";
    const out = try bash.truncateMiddle(alloc, text, 100, "/tmp/full.log");
    defer alloc.free(out);
    try std.testing.expect(out.len < text.len);
    try std.testing.expect(std.mem.startsWith(u8, out, "HEAD"));
    try std.testing.expect(std.mem.endsWith(u8, out, "TAIL"));
    try std.testing.expect(std.mem.indexOf(u8, out, "/tmp/full.log") != null);
    try std.testing.expect(std.mem.indexOf(u8, out, "truncated") != null);

    const short = try bash.truncateMiddle(alloc, "abc", 100, "/tmp/f");
    try std.testing.expectEqualStrings("abc", short);
}
