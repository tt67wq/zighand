//! M6 session context contract tests. Contract: docs/m6-session-context-interface.md.
//! RED until src/context.zig exists. Semantics follow FreeHand session.py
//! @ f0e2395 (trust 957-971, project_files 974-985, user_file 1000-1003,
//! environment 988-997, context_block 1060-1083).
const std = @import("std");
const Io = std.Io;
const context = @import("context.zig");

fn writeAt(io: Io, alloc: std.mem.Allocator, dir: []const u8, rel: []const u8, data: []const u8) !void {
    const p = try std.fs.path.join(alloc, &.{ dir, rel });
    defer alloc.free(p);
    if (std.fs.path.dirname(p)) |parent| try Io.Dir.cwd().createDirPath(io, parent);
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = p, .data = data });
}

fn tmpPath(tmp: *std.testing.TmpDir, io: Io, alloc: std.mem.Allocator) ![]const u8 {
    const raw = try tmp.dir.realPathFileAlloc(io, ".", alloc);
    defer alloc.free(raw);
    return try alloc.dupe(u8, raw);
}

// ---------------------------------------------------------------- trust

test "trust: missing config yields unknown" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try tmpPath(&tmp, io, alloc);
    defer alloc.free(home);
    try std.testing.expectEqual(context.Trust.unknown, context.trust(io, alloc, home, home));
}

test "trust: setTrust then trust round-trips; other config keys preserved" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try tmpPath(&tmp, io, alloc);
    defer alloc.free(home);
    try writeAt(io, alloc, home, "config.json", "{\"hooks\":{\"pre_bash\":[\"echo hi\"]}}");
    try context.setTrust(io, alloc, home, home, true);
    try std.testing.expectEqual(context.Trust.trusted, context.trust(io, alloc, home, home));
    try context.setTrust(io, alloc, home, home, false);
    try std.testing.expectEqual(context.Trust.untrusted, context.trust(io, alloc, home, home));
    // The hooks key survived both writes.
    const cfg_path = try std.fs.path.join(alloc, &.{ home, "config.json" });
    defer alloc.free(cfg_path);
    const cfg = try Io.Dir.cwd().readFileAlloc(io, cfg_path, alloc, .unlimited);
    defer alloc.free(cfg);
    try std.testing.expect(std.mem.indexOf(u8, cfg, "\"hooks\"") != null);
}

test "trust: broken JSON and illegal values yield unknown" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try tmpPath(&tmp, io, alloc);
    defer alloc.free(home);
    try writeAt(io, alloc, home, "config.json", "not json");
    try std.testing.expectEqual(context.Trust.unknown, context.trust(io, alloc, home, home));
    const key = try context.projectKey(io, alloc, home);
    defer alloc.free(key);
    const cfg = try std.fmt.allocPrint(alloc, "{{\"projects\":{{\"{s}\":\"maybe\"}}}}", .{key});
    defer alloc.free(cfg);
    try writeAt(io, alloc, home, "config.json", cfg);
    try std.testing.expectEqual(context.Trust.unknown, context.trust(io, alloc, home, home));
}

test "projectKey: a git repository root is the key for its subdirectories" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmpPath(&tmp, io, alloc);
    defer alloc.free(root);
    // git init the tmp root; a subdir shares the root's key.
    var child = try std.process.spawn(io, .{
        .argv = &.{ "git", "init", "-q", root },
        .stdin = .ignore,
        .stdout = .ignore,
        .stderr = .ignore,
    });
    _ = try child.wait(io);
    const sub = try std.fs.path.join(alloc, &.{ root, "a", "b" });
    defer alloc.free(sub);
    try Io.Dir.cwd().createDirPath(io, sub);
    const key_root = try context.projectKey(io, alloc, root);
    defer alloc.free(key_root);
    const key_sub = try context.projectKey(io, alloc, sub);
    defer alloc.free(key_sub);
    try std.testing.expectEqualStrings(key_root, key_sub);
    // Trust recorded at the root applies to the subdir.
    try context.setTrust(io, alloc, root, root, true);
    try std.testing.expectEqual(context.Trust.trusted, context.trust(io, alloc, root, sub));
}

// ---------------------------------------------------------------- projectFiles

test "projectFiles: AGENTS.md preferred over CLAUDE.md per directory; outermost first" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmpPath(&tmp, io, alloc);
    defer alloc.free(root);
    const sub = try std.fs.path.join(alloc, &.{ root, "sub" });
    defer alloc.free(sub);
    try Io.Dir.cwd().createDirPath(io, sub);
    try writeAt(io, alloc, root, "AGENTS.md", "root agents");
    try writeAt(io, alloc, root, "CLAUDE.md", "root claude");
    try writeAt(io, alloc, sub, "CLAUDE.md", "sub claude");
    const files = try context.projectFiles(io, alloc, sub);
    defer context.freePaths(alloc, files);
    try std.testing.expectEqual(@as(usize, 2), files.len);
    try std.testing.expect(std.mem.endsWith(u8, files[0], "AGENTS.md")); // root, AGENTS preferred
    try std.testing.expect(std.mem.endsWith(u8, files[1], "CLAUDE.md")); // sub, only CLAUDE
    try std.testing.expect(std.mem.indexOf(u8, files[0], "sub") == null);
}

test "projectFiles: no instruction files yields empty list" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try tmpPath(&tmp, io, alloc);
    defer alloc.free(home);
    const files = try context.projectFiles(io, alloc, home);
    defer context.freePaths(alloc, files);
    try std.testing.expectEqual(@as(usize, 0), files.len);
}

// ---------------------------------------------------------------- userFile

test "userFile: home/AGENTS.md found when present, null otherwise" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try tmpPath(&tmp, io, alloc);
    defer alloc.free(home);
    try std.testing.expect(context.userFile(io, alloc, home) == null);
    try writeAt(io, alloc, home, "AGENTS.md", "my global rules");
    const f = context.userFile(io, alloc, home).?;
    defer alloc.free(f);
    try std.testing.expect(std.mem.endsWith(u8, f, "AGENTS.md"));
}

// ---------------------------------------------------------------- contextBlock

test "contextBlock: trusted project includes environment, user and project instructions" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try tmpPath(&tmp, io, alloc);
    defer alloc.free(home);
    const work = try std.fs.path.join(alloc, &.{ home, "work" });
    defer alloc.free(work);
    try Io.Dir.cwd().createDirPath(io, work);
    try writeAt(io, alloc, home, "AGENTS.md", "global rules");
    try writeAt(io, alloc, work, "AGENTS.md", "project rules");
    const block = try context.contextBlock(io, alloc, home, work, true, 40000);
    defer alloc.free(block);
    try std.testing.expect(std.mem.startsWith(u8, block, "<context>\n"));
    try std.testing.expect(std.mem.indexOf(u8, block, "<environment>") != null);
    try std.testing.expect(std.mem.indexOf(u8, block, "cwd: ") != null);
    try std.testing.expect(std.mem.indexOf(u8, block, "<user_instructions path=") != null);
    try std.testing.expect(std.mem.indexOf(u8, block, "global rules") != null);
    try std.testing.expect(std.mem.indexOf(u8, block, "<project_instructions path=") != null);
    try std.testing.expect(std.mem.indexOf(u8, block, "project rules") != null);
    try std.testing.expect(std.mem.endsWith(u8, block, "</context>\n\n"));
}

test "contextBlock: untrusted project excludes project instructions but keeps user" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try tmpPath(&tmp, io, alloc);
    defer alloc.free(home);
    const work = try std.fs.path.join(alloc, &.{ home, "work" });
    defer alloc.free(work);
    try Io.Dir.cwd().createDirPath(io, work);
    try writeAt(io, alloc, home, "AGENTS.md", "global rules");
    try writeAt(io, alloc, work, "AGENTS.md", "project rules");
    const block = try context.contextBlock(io, alloc, home, work, false, 40000);
    defer alloc.free(block);
    try std.testing.expect(std.mem.indexOf(u8, block, "<environment>") != null);
    try std.testing.expect(std.mem.indexOf(u8, block, "global rules") != null);
    try std.testing.expect(std.mem.indexOf(u8, block, "project rules") == null);
    try std.testing.expect(std.mem.indexOf(u8, block, "project_instructions") == null);
}

test "contextBlock: no instruction files still yields the environment block" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try tmpPath(&tmp, io, alloc);
    defer alloc.free(home);
    const block = try context.contextBlock(io, alloc, home, home, true, 40000);
    defer alloc.free(block);
    try std.testing.expect(std.mem.indexOf(u8, block, "<environment>") != null);
    try std.testing.expect(std.mem.indexOf(u8, block, "user_instructions") == null);
    try std.testing.expect(std.mem.indexOf(u8, block, "project_instructions") == null);
    try std.testing.expect(std.mem.endsWith(u8, block, "</context>\n\n"));
}

test "contextBlock: oversized instruction file is truncated with a pointer" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try tmpPath(&tmp, io, alloc);
    defer alloc.free(home);
    const big = try alloc.alloc(u8, 5000);
    defer alloc.free(big);
    @memset(big, 'x');
    try writeAt(io, alloc, home, "AGENTS.md", big);
    const block = try context.contextBlock(io, alloc, home, home, true, 1000);
    defer alloc.free(block);
    try std.testing.expect(std.mem.indexOf(u8, block, "truncated; full file:") != null);
    // The full 5000 x's must not appear; only the 1000-char cut.
    try std.testing.expect(std.mem.indexOf(u8, block, big) == null);
}
