//! M4 hooks contract tests. Contract: docs/m4-hooks-interface.md.
//! RED until src/hooks.zig exists. Semantics follow FreeHand hooks.py @ f0e2395.
const std = @import("std");
const Io = std.Io;
const hooks = @import("hooks.zig");

fn writeConfig(io: Io, dir: []const u8, json: []const u8) !void {
    const p = try std.fs.path.join(std.testing.allocator, &.{ dir, "config.json" });
    defer std.testing.allocator.free(p);
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = p, .data = json });
}

test "configured: missing file yields empty list" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try tmp.dir.realPathFileAlloc(io, ".", alloc);
    defer alloc.free(home);
    const specs = try hooks.configured(io, alloc, home, "pre_bash");
    defer hooks.freeSpecs(alloc, specs);
    try std.testing.expectEqual(@as(usize, 0), specs.len);
}

test "configured: string entries, object entries, single entry, clamping" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try tmp.dir.realPathFileAlloc(io, ".", alloc);
    defer alloc.free(home);
    try writeConfig(io, home,
        \\{"hooks":{"pre_bash":["echo hi",{"command":"check.sh","timeout_s":500},{"command":"x","timeout_s":"bad"},42,{"nope":1},""]}}
    );
    const specs = try hooks.configured(io, alloc, home, "pre_bash");
    defer hooks.freeSpecs(alloc, specs);
    try std.testing.expectEqual(@as(usize, 3), specs.len);
    try std.testing.expectEqualStrings("echo hi", specs[0].command);
    try std.testing.expectEqual(@as(u32, 15), specs[0].timeout_s);
    try std.testing.expectEqualStrings("check.sh", specs[1].command);
    try std.testing.expectEqual(@as(u32, 120), specs[1].timeout_s); // clamped
    try std.testing.expectEqual(@as(u32, 15), specs[2].timeout_s); // bad value -> default
}

test "configured: single string or object is wrapped; other events independent" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try tmp.dir.realPathFileAlloc(io, ".", alloc);
    defer alloc.free(home);
    try writeConfig(io, home,
        \\{"hooks":{"pre_bash":"one.sh","post_bash":{"command":"two.sh","timeout_s":3}}}
    );
    const pre = try hooks.configured(io, alloc, home, "pre_bash");
    defer hooks.freeSpecs(alloc, pre);
    try std.testing.expectEqual(@as(usize, 1), pre.len);
    try std.testing.expectEqualStrings("one.sh", pre[0].command);
    const post = try hooks.configured(io, alloc, home, "post_bash");
    defer hooks.freeSpecs(alloc, post);
    try std.testing.expectEqual(@as(usize, 1), post.len);
    try std.testing.expectEqual(@as(u32, 3), post[0].timeout_s);
    const none = try hooks.configured(io, alloc, home, "post_turn");
    defer hooks.freeSpecs(alloc, none);
    try std.testing.expectEqual(@as(usize, 0), none.len);
}

test "configured: broken JSON / non-object hooks yield empty, never error" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try tmp.dir.realPathFileAlloc(io, ".", alloc);
    defer alloc.free(home);
    try writeConfig(io, home, "{not json");
    const a = try hooks.configured(io, alloc, home, "pre_bash");
    defer hooks.freeSpecs(alloc, a);
    try std.testing.expectEqual(@as(usize, 0), a.len);
    try writeConfig(io, home,
        \\{"hooks":[1,2]}
    );
    const b = try hooks.configured(io, alloc, home, "pre_bash");
    defer hooks.freeSpecs(alloc, b);
    try std.testing.expectEqual(@as(usize, 0), b.len);
}

test "runEvent: no hooks returns null" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try tmp.dir.realPathFileAlloc(io, ".", alloc);
    defer alloc.free(home);
    const r = try hooks.runEvent(io, alloc, home, "pre_bash", "{}", null, true);
    try std.testing.expect(r == null);
}

test "runEvent: blocking hook exit 1 returns stderr reason; command sees event JSON on stdin" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try tmp.dir.realPathFileAlloc(io, ".", alloc);
    defer alloc.free(home);
    // The hook copies its stdin to a file, then refuses with stderr text.
    const seen = try std.fs.path.join(alloc, &.{ home, "seen.json" });
    defer alloc.free(seen);
    const cfg = try std.fmt.allocPrint(alloc,
        \\{{"hooks":{{"pre_bash":["cat > {s}; echo refused >&2; exit 1"]}}}}
    , .{seen});
    defer alloc.free(cfg);
    try writeConfig(io, home, cfg);
    const r = try hooks.runEvent(io, alloc, home, "pre_bash", "{\"command\":\"rm -rf /\"}", home, true);
    defer if (r) |s| alloc.free(s);
    try std.testing.expect(r != null);
    try std.testing.expectEqualStrings("refused", r.?);
    const got = try Io.Dir.cwd().readFileAlloc(io, seen, alloc, .unlimited);
    defer alloc.free(got);
    try std.testing.expect(std.mem.indexOf(u8, got, "\"event\":\"pre_bash\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, got, "\"command\":\"rm -rf /\"") != null);
}

test "runEvent: stdout fallback when stderr empty; status fallback when both empty" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try tmp.dir.realPathFileAlloc(io, ".", alloc);
    defer alloc.free(home);
    try writeConfig(io, home,
        \\{"hooks":{"pre_bash":["echo out-reason; exit 2"]}}
    );
    const r = try hooks.runEvent(io, alloc, home, "pre_bash", "{}", null, true);
    defer if (r) |s| alloc.free(s);
    try std.testing.expectEqualStrings("out-reason", r.?);
    try writeConfig(io, home,
        \\{"hooks":{"pre_bash":["exit 3"]}}
    );
    const r2 = try hooks.runEvent(io, alloc, home, "pre_bash", "{}", null, true);
    defer if (r2) |s| alloc.free(s);
    try std.testing.expectEqualStrings("hook exited with status 3", r2.?);
}

test "runEvent: exit 0 passes; observational mode swallows failures" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try tmp.dir.realPathFileAlloc(io, ".", alloc);
    defer alloc.free(home);
    try writeConfig(io, home,
        \\{"hooks":{"pre_bash":["exit 0"],"post_bash":["echo boom >&2; exit 9"]}}
    );
    const ok = try hooks.runEvent(io, alloc, home, "pre_bash", "{}", null, true);
    try std.testing.expect(ok == null);
    const obs = try hooks.runEvent(io, alloc, home, "post_bash", "{}", null, false);
    try std.testing.expect(obs == null);
}

test "runEvent: blocking timeout returns reason; first refusal wins over later hooks" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try tmp.dir.realPathFileAlloc(io, ".", alloc);
    defer alloc.free(home);
    try writeConfig(io, home,
        \\{"hooks":{"pre_bash":[{"command":"sleep 5","timeout_s":1}]}}
    );
    const r = try hooks.runEvent(io, alloc, home, "pre_bash", "{}", null, true);
    defer if (r) |s| alloc.free(s);
    try std.testing.expect(r != null);
    try std.testing.expect(std.mem.indexOf(u8, r.?, "timed out") != null);
    try writeConfig(io, home,
        \\{"hooks":{"pre_bash":["echo first >&2; exit 1","echo second >&2; exit 1"]}}
    );
    const r2 = try hooks.runEvent(io, alloc, home, "pre_bash", "{}", null, true);
    defer if (r2) |s| alloc.free(s);
    try std.testing.expectEqualStrings("first", r2.?);
}
