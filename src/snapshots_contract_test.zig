//! M4 snapshots contract tests. Contract: docs/m4-snapshots-interface.md.
//! RED until src/snapshots.zig exists. Semantics follow FreeHand snapshots.py @ f0e2395.
const std = @import("std");
const Io = std.Io;
const snapshots = @import("snapshots.zig");

fn write(alloc: std.mem.Allocator, io: Io, dir: []const u8, rel: []const u8, data: []const u8) !void {
    const p = try std.fs.path.join(alloc, &.{ dir, rel });
    defer alloc.free(p);
    if (std.fs.path.dirname(p)) |parent| try Io.Dir.cwd().createDirPath(io, parent);
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = p, .data = data });
}

fn read(alloc: std.mem.Allocator, io: Io, dir: []const u8, rel: []const u8) ![]const u8 {
    const p = try std.fs.path.join(alloc, &.{ dir, rel });
    defer alloc.free(p);
    return Io.Dir.cwd().readFileAlloc(io, p, alloc, .unlimited);
}

fn exists(io: Io, dir: []const u8, rel: []const u8) bool {
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const p = std.fmt.bufPrint(&buf, "{s}/{s}", .{ dir, rel }) catch return false;
    Io.Dir.cwd().access(io, p, .{}) catch return false;
    return true;
}

/// home + workdir under one tmp root; workdir is a plain folder (not a git repo).
const Env = struct {
    tmp: std.testing.TmpDir,
    home: []const u8,
    work: []const u8,
    sess: []const u8,
    alloc: std.mem.Allocator,
    io: Io,

    fn start() !Env {
        const alloc = std.testing.allocator;
        const io = std.testing.io;
        var tmp = std.testing.tmpDir(.{});
        errdefer tmp.cleanup();
        const root = try tmp.dir.realPathFileAlloc(io, ".", alloc);
        defer alloc.free(root);
        const home = try std.fs.path.join(alloc, &.{ root, "home" });
        errdefer alloc.free(home);
        const work = try std.fs.path.join(alloc, &.{ root, "work" });
        errdefer alloc.free(work);
        const sess = try std.fs.path.join(alloc, &.{ home, "sessions", "s1" });
        errdefer alloc.free(sess);
        try Io.Dir.cwd().createDirPath(io, sess);
        try Io.Dir.cwd().createDirPath(io, work);
        return .{ .tmp = tmp, .home = home, .work = work, .sess = sess, .alloc = alloc, .io = io };
    }

    fn stop(self: *Env) void {
        self.alloc.free(self.home);
        self.alloc.free(self.work);
        self.alloc.free(self.sess);
        self.tmp.cleanup();
    }

    fn open(self: *Env) !snapshots.Snapshots {
        return snapshots.Snapshots.init(self.io, self.alloc, self.home, self.sess, "s1", self.work);
    }
};

fn freeEntries(alloc: std.mem.Allocator, es: []snapshots.Entry) void {
    for (es) |e| {
        alloc.free(e.commit);
        alloc.free(e.label);
        alloc.free(e.owner);
        if (e.end) |x| alloc.free(x);
    }
    alloc.free(es);
}

fn freeUndo(alloc: std.mem.Allocator, r: snapshots.UndoResult) void {
    alloc.free(r.entry.commit);
    alloc.free(r.entry.label);
    alloc.free(r.entry.owner);
    if (r.entry.end) |x| alloc.free(x);
    for (r.changes) |c| alloc.free(c.path);
    alloc.free(r.changes);
}

test "storeFor: shared per-folder store keyed by realpath digest" {
    const alloc = std.testing.allocator;
    var env = try Env.start();
    defer env.stop();
    const a = try snapshots.storeFor(alloc, env.home, env.work);
    defer alloc.free(a);
    const b = try snapshots.storeFor(alloc, env.home, env.work);
    defer alloc.free(b);
    try std.testing.expectEqualStrings(a, b);
    try std.testing.expect(std.mem.startsWith(u8, a, env.home));
    try std.testing.expect(std.mem.indexOf(u8, a, "/snapshots/work-") != null);
    // name ends with 16 hex chars of sha256(realpath)
    const dash = std.mem.lastIndexOfScalar(u8, a, '-').?;
    try std.testing.expectEqual(@as(usize, 16), a.len - dash - 1);
}

test "checkpoint/finish/entries: index records commit, label, owner and end" {
    var env = try Env.start();
    defer env.stop();
    const alloc = env.alloc;
    const io = env.io;
    try write(alloc, io, env.work, "a.txt", "one\n");

    var sn = try env.open();
    defer sn.deinit(alloc);
    const c1 = (try sn.checkpoint("turn one")) orelse return error.TestUnexpectedResult;
    defer alloc.free(c1);
    try std.testing.expectEqual(@as(usize, 40), c1.len);
    try sn.finish(c1);

    const es = try sn.entries();
    defer freeEntries(alloc, es);
    try std.testing.expectEqual(@as(usize, 1), es.len);
    try std.testing.expectEqualStrings(c1, es[0].commit);
    try std.testing.expectEqualStrings("turn one", es[0].label);
    try std.testing.expectEqualStrings("s1", es[0].owner);
    try std.testing.expect(es[0].end != null);
    try std.testing.expectEqual(@as(usize, 40), es[0].end.?.len);
    try std.testing.expect(sn.disabled == null);

    // The private repository never touches the project's own git state.
    try std.testing.expect(!exists(io, env.work, ".git"));
}

test "undo: takes back the turn's edits, keeps files the turn did not touch" {
    var env = try Env.start();
    defer env.stop();
    const alloc = env.alloc;
    const io = env.io;
    try write(alloc, io, env.work, "a.txt", "before\n");
    try write(alloc, io, env.work, "keep.txt", "untouched\n");
    try write(alloc, io, env.work, "gone.txt", "to be deleted\n");

    var sn = try env.open();
    defer sn.deinit(alloc);
    const c1 = (try sn.checkpoint("t1")) orelse return error.TestUnexpectedResult;
    defer alloc.free(c1);

    // The turn: modify a.txt, add new.txt, delete gone.txt.
    try write(alloc, io, env.work, "a.txt", "after\n");
    try write(alloc, io, env.work, "new.txt", "added\n");
    const gp = try std.fs.path.join(alloc, &.{ env.work, "gone.txt" });
    defer alloc.free(gp);
    try Io.Dir.cwd().deleteFile(io, gp);
    try sn.finish(c1);

    const r = (try sn.undo()) orelse return error.TestUnexpectedResult;
    defer freeUndo(alloc, r);

    const a = try read(alloc, io, env.work, "a.txt");
    defer alloc.free(a);
    try std.testing.expectEqualStrings("before\n", a);
    try std.testing.expect(!exists(io, env.work, "new.txt"));
    const g = try read(alloc, io, env.work, "gone.txt");
    defer alloc.free(g);
    try std.testing.expectEqualStrings("to be deleted\n", g);
    const k = try read(alloc, io, env.work, "keep.txt");
    defer alloc.free(k);
    try std.testing.expectEqualStrings("untouched\n", k);

    // The undone entry is dropped.
    const es = try sn.entries();
    defer freeEntries(alloc, es);
    for (es) |e| try std.testing.expect(!std.mem.eql(u8, e.commit, r.entry.commit));
}

test "undo: someone else's change in another hunk is kept (merge-file)" {
    var env = try Env.start();
    defer env.stop();
    const alloc = env.alloc;
    const io = env.io;
    try write(alloc, io, env.work, "f.txt", "l1\nl2\nl3\nl4\nl5\nl6\nl7\nl8\nl9\nl10\n");

    var sn = try env.open();
    defer sn.deinit(alloc);
    const c1 = (try sn.checkpoint("t1")) orelse return error.TestUnexpectedResult;
    defer alloc.free(c1);
    // The turn edits the top; after finish someone else edits the bottom.
    try write(alloc, io, env.work, "f.txt", "TURN\nl2\nl3\nl4\nl5\nl6\nl7\nl8\nl9\nl10\n");
    try sn.finish(c1);
    try write(alloc, io, env.work, "f.txt", "TURN\nl2\nl3\nl4\nl5\nl6\nl7\nl8\nl9\nOTHER\n");

    const r = (try sn.undo()) orelse return error.TestUnexpectedResult;
    defer freeUndo(alloc, r);
    const f = try read(alloc, io, env.work, "f.txt");
    defer alloc.free(f);
    try std.testing.expectEqualStrings("l1\nl2\nl3\nl4\nl5\nl6\nl7\nl8\nl9\nOTHER\n", f);
}

test "undo: same-line conflict refuses everything and keeps the checkpoint" {
    var env = try Env.start();
    defer env.stop();
    const alloc = env.alloc;
    const io = env.io;
    try write(alloc, io, env.work, "f.txt", "original\n");

    var sn = try env.open();
    defer sn.deinit(alloc);
    const c1 = (try sn.checkpoint("t1")) orelse return error.TestUnexpectedResult;
    defer alloc.free(c1);
    try write(alloc, io, env.work, "f.txt", "turn-edit\n");
    try sn.finish(c1);
    try write(alloc, io, env.work, "f.txt", "other-edit\n");

    try std.testing.expectError(error.Conflict, sn.undo());
    const f = try read(alloc, io, env.work, "f.txt");
    defer alloc.free(f);
    try std.testing.expectEqualStrings("other-edit\n", f);
    const es = try sn.entries();
    defer freeEntries(alloc, es);
    try std.testing.expectEqual(@as(usize, 1), es.len);
}

test "undo: no checkpoints yields null; missing end boundary refuses" {
    var env = try Env.start();
    defer env.stop();
    const alloc = env.alloc;
    const io = env.io;
    var sn = try env.open();
    defer sn.deinit(alloc);
    try std.testing.expect((try sn.undo()) == null);

    try write(alloc, io, env.work, "a.txt", "x\n");
    const c1 = (try sn.checkpoint("t1")) orelse return error.TestUnexpectedResult;
    defer alloc.free(c1);
    try write(alloc, io, env.work, "a.txt", "y\n");
    // No finish(): authorship cannot be established.
    try std.testing.expectError(error.NoTurnEnd, sn.undo());
    const a = try read(alloc, io, env.work, "a.txt");
    defer alloc.free(a);
    try std.testing.expectEqualStrings("y\n", a);
}

test "checkpoint: large untracked files are left out for good" {
    var env = try Env.start();
    defer env.stop();
    const alloc = env.alloc;
    const io = env.io;
    const big = try alloc.alloc(u8, snapshots.MAX_FILE_BYTES + 1);
    defer alloc.free(big);
    @memset(big, 'x');
    try write(alloc, io, env.work, "big.bin", big);
    try write(alloc, io, env.work, "small.txt", "s\n");

    var sn = try env.open();
    defer sn.deinit(alloc);
    const c1 = (try sn.checkpoint("t1")) orelse return error.TestUnexpectedResult;
    defer alloc.free(c1);
    // The turn: edit small.txt and delete the big file. big.bin was excluded
    // at checkpoint time, so undo must not resurrect it.
    try write(alloc, io, env.work, "small.txt", "changed\n");
    const bp = try std.fs.path.join(alloc, &.{ env.work, "big.bin" });
    defer alloc.free(bp);
    try Io.Dir.cwd().deleteFile(io, bp);
    try sn.finish(c1);

    const r = (try sn.undo()) orelse return error.TestUnexpectedResult;
    defer freeUndo(alloc, r);
    try std.testing.expect(!exists(io, env.work, "big.bin"));
    const s = try read(alloc, io, env.work, "small.txt");
    defer alloc.free(s);
    try std.testing.expectEqualStrings("s\n", s);
}
