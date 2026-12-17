const std = @import("std");
const session = @import("session.zig");

// T-1 red tests: layout with trace outside tree; save/load/sha adoption; local parse failure keeps memory.

test "open creates layout with trace outside session tree" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = std.testing.io;
    const home = try tmp.dir.realPathFileAlloc(io, ".", alloc);
    defer alloc.free(home);

    var s = try session.Session.open(io, alloc, home, "s1");
    defer s.deinit(alloc);

    try std.testing.expect(!std.mem.startsWith(u8, s.trace_dir, s.root));
    try std.testing.expect(std.mem.endsWith(u8, s.trace_dir, "trace/s1"));
    try std.testing.expect(std.mem.endsWith(u8, s.state_dir, ".state"));

    for ([_][]const u8{ "config.json", "transcript.json", "log/journal.jsonl" }) |rel| {
        const p = try std.fs.path.join(alloc, &.{ s.root, rel });
        defer alloc.free(p);
        _ = try std.Io.Dir.cwd().access(io, p, .{});
    }
    const req = try std.fs.path.join(alloc, &.{ s.trace_dir, "requests.jsonl" });
    defer alloc.free(req);
    _ = try std.Io.Dir.cwd().access(io, req, .{});
}

test "save then load roundtrips items and good copy only when good" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = std.testing.io;
    const home = try tmp.dir.realPathFileAlloc(io, ".", alloc);
    defer alloc.free(home);
    var s = try session.Session.open(io, alloc, home, "s2");
    defer s.deinit(alloc);

    const parsed = try std.json.parseFromSlice(std.json.Value, alloc,
        \\{"items":[{"role":"user","content":"hi"}]}
        \\
    , .{});
    defer parsed.deinit();
    const items = parsed.value.object.get("items").?;

    try session.Transcript.save(io, alloc, &s, items, false);
    const tp = try std.fs.path.join(alloc, &.{ s.root, "transcript.json" });
    defer alloc.free(tp);
    var loaded = try session.Transcript.load(io, alloc, tp);
    defer loaded.deinit();
    try std.testing.expectEqual(@as(usize, 1), loaded.value.object.get("items").?.array.items.len);

    try session.Transcript.save(io, alloc, &s, items, true);
    const gp = try std.fs.path.join(alloc, &.{ s.state_dir, "transcript.last_good.json" });
    defer alloc.free(gp);
    var g = try session.Transcript.load(io, alloc, gp);
    defer g.deinit();
    try std.testing.expectEqual(@as(usize, 1), g.value.object.get("items").?.array.items.len);
}

test "adopt: unchanged sha, adopted edit, local parse failure keeps file untouched" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = std.testing.io;
    const home = try tmp.dir.realPathFileAlloc(io, ".", alloc);
    defer alloc.free(home);
    var s = try session.Session.open(io, alloc, home, "s3");
    defer s.deinit(alloc);

    const body =
        \\{"items":[{"role":"user","content":"a"}]}
        \\
    ;
    const tp = try std.fs.path.join(alloc, &.{ s.root, "transcript.json" });
    defer alloc.free(tp);
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = tp, .data = body });
    const sha = try session.sha256Hex(alloc, body);

    switch (try session.adopt(io, alloc, &s, &sha)) {
        .unchanged => {},
        else => return error.TestUnexpectedResult,
    }

    const edited =
        \\{"items":[]}
        \\
    ;
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = tp, .data = edited });
    switch (try session.adopt(io, alloc, &s, &sha)) {
        .loaded => |l| try std.testing.expectEqual(@as(usize, 0), l.items.array.items.len),
        else => return error.TestUnexpectedResult,
    }

    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = tp, .data = "{broken" });
    switch (try session.adopt(io, alloc, &s, &sha)) {
        .rejected_local => |r| try std.testing.expect(r.reason.len > 0),
        else => return error.TestUnexpectedResult,
    }
    const after = try std.Io.Dir.cwd().readFileAlloc(io, tp, alloc, .limited(4096));
    defer alloc.free(after);
    try std.testing.expectEqualStrings("{broken", after);
}

test "journal appends lines; statusLine carries turn/context/elapsed" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = std.testing.io;
    const home = try tmp.dir.realPathFileAlloc(io, ".", alloc);
    defer alloc.free(home);
    var s = try session.Session.open(io, alloc, home, "s4");
    defer s.deinit(alloc);

    try session.journal(io, &s, "{\"kind\":\"call\"}");
    try session.journal(io, &s, "{\"kind\":\"tool\"}");
    const jp = try std.fs.path.join(alloc, &.{ s.root, "log", "journal.jsonl" });
    defer alloc.free(jp);
    const j = try std.Io.Dir.cwd().readFileAlloc(io, jp, alloc, .limited(4096));
    defer alloc.free(j);
    try std.testing.expectEqual(@as(usize, 2), std.mem.count(u8, j, "\n"));

    const line = try session.statusLine(alloc, 3, 12000, 9000, 3000, 0.0425, 95.0);
    defer alloc.free(line);
    try std.testing.expect(std.mem.startsWith(u8, line, "[harness] turn 3"));
    try std.testing.expect(std.mem.indexOf(u8, line, "12") != null);
    try std.testing.expect(std.mem.indexOf(u8, line, "min elapsed") != null);
}
