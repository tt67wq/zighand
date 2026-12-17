//! M4 snapshots acceptance: drive the REAL zighand binary against a scripted
//! local chat-completions server. One turn edits files through bash; --undo
//! then takes exactly that turn's edits back, keeps changes made after the
//! turn in other hunks, and refuses same-line conflicts without touching
//! anything.
const std = @import("std");
const Io = std.Io;

const Script = struct {
    responses: []const []const u8,
    served: usize = 0,
    requests: std.ArrayList([]const u8) = .empty,
    alloc: std.mem.Allocator,
    io: Io,
    server: Io.net.Server,

    fn start(alloc: std.mem.Allocator, io: Io, responses: []const []const u8) !*Script {
        const self = try alloc.create(Script);
        errdefer alloc.destroy(self);
        const addr = try Io.net.IpAddress.parseIp4("127.0.0.1", 0);
        self.* = .{
            .responses = responses,
            .alloc = alloc,
            .io = io,
            .server = try addr.listen(io, .{ .reuse_address = true }),
        };
        return self;
    }

    fn baseUrl(self: *const Script, alloc: std.mem.Allocator) ![]const u8 {
        return std.fmt.allocPrint(alloc, "http://127.0.0.1:{d}/v1", .{self.server.socket.address.getPort()});
    }

    fn serveAll(self: *Script) void {
        while (self.served < self.responses.len) {
            self.serveOne() catch return;
        }
    }

    fn serveOne(self: *Script) !void {
        var stream = try self.server.accept(self.io);
        defer stream.close(self.io);
        var rb: [65536]u8 = undefined;
        var wb: [65536]u8 = undefined;
        var sr = stream.reader(self.io, &rb);
        var sw = stream.writer(self.io, &wb);
        var hs = std.http.Server.init(&sr.interface, &sw.interface);
        var req = hs.receiveHead() catch return;
        var tb: [64]u8 = undefined;
        const br = hs.reader.bodyReader(&tb, req.head.transfer_encoding, req.head.content_length);
        const body = br.allocRemaining(self.alloc, .limited(1 << 20)) catch return;
        try self.requests.append(self.alloc, body);
        const at = self.served;
        self.served += 1;
        const sse = self.responses[at];
        var bw = try req.respondStreaming(&.{}, .{
            .respond_options = .{
                .status = .ok,
                .extra_headers = &.{.{ .name = "content-type", .value = "text/event-stream" }},
                .keep_alive = false,
            },
        });
        var pos: usize = 0;
        while (pos < sse.len) {
            const end = @min(pos + 61, sse.len);
            try bw.writer.writeAll(sse[pos..end]);
            try bw.writer.flush();
            pos = end;
        }
        try bw.end();
        try sw.interface.flush();
    }

    fn stop(self: *Script) void {
        self.server.deinit(self.io);
        for (self.requests.items) |r| self.alloc.free(r);
        self.requests.deinit(self.alloc);
        self.alloc.destroy(self);
    }
};

fn readFile(alloc: std.mem.Allocator, io: Io, path: []const u8) ![]const u8 {
    return Io.Dir.cwd().readFileAlloc(io, path, alloc, .unlimited);
}

fn writeAt(alloc: std.mem.Allocator, io: Io, dir: []const u8, rel: []const u8, data: []const u8) !void {
    const p = try std.fs.path.join(alloc, &.{ dir, rel });
    defer alloc.free(p);
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = p, .data = data });
}

/// One SSE response: a bash tool call whose arguments JSON is built and
/// escaped programmatically (arguments is a JSON string inside the SSE JSON).
fn bashCallSse(alloc: std.mem.Allocator, id: []const u8, command: []const u8) ![]const u8 {
    var args_obj: std.json.ObjectMap = .empty;
    defer args_obj.deinit(alloc);
    try args_obj.put(alloc, "command", .{ .string = command });
    try args_obj.put(alloc, "description", .{ .string = "edit files" });
    const args_json = try std.json.Stringify.valueAlloc(alloc, std.json.Value{ .object = args_obj }, .{});
    defer alloc.free(args_json);
    const args_escaped = try std.json.Stringify.valueAlloc(alloc, std.json.Value{ .string = args_json }, .{});
    defer alloc.free(args_escaped);
    return std.fmt.allocPrint(alloc,
        "data: {{\"choices\":[{{\"delta\":{{\"tool_calls\":[{{\"index\":0,\"id\":\"{s}\",\"type\":\"function\",\"function\":{{\"name\":\"bash\",\"arguments\":{s}}}}}]}},\"finish_reason\":\"tool_calls\"}}]}}\n\n" ++
            "data: [DONE]\n\n",
        .{ id, args_escaped });
}

const done_sse =
    "data: {\"choices\":[{\"delta\":{\"content\":\"edits done\"},\"finish_reason\":\"stop\"}]}\n\n" ++
    "data: [DONE]\n\n";

fn spawnAgent(io: Io, home: []const u8, work: []const u8, session: []const u8, base: []const u8, task: []const u8) !std.process.Child {
    return std.process.spawn(io, .{
        .argv = &.{
            "zig-out/bin/zighand",
            "--home",     home,
            "--session",  session,
            "--model",    "mock-model",
            "--api-base", base,
            "--workdir",  work,
            "--timeout",  "30",
            task,
        },
        .stdin = .ignore,
        .stdout = .ignore,
        .stderr = .ignore,
        .pgid = 0,
    });
}

fn spawnUndo(io: Io, home: []const u8, work: []const u8, session: []const u8, out_path: []const u8) !std.process.Child {
    const cwd_dir = Io.Dir.cwd();
    const out_f = try cwd_dir.createFile(io, out_path, .{ .read = true, .truncate = true });
    // The parent's handle shares the file offset with the child's dup; close
    // it here so only the child writes (and the test reads from offset 0).
    defer out_f.close(io);
    return std.process.spawn(io, .{
        .argv = &.{
            "zig-out/bin/zighand",
            "--home",    home,
            "--session", session,
            "--workdir", work,
            "--undo",
        },
        .stdin = .ignore,
        .stdout = .{ .file = out_f },
        .stderr = .{ .file = out_f },
        .pgid = 0,
    });
}

test "e2e snapshots: one turn's edits undone; later outside change kept" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", alloc);
    defer alloc.free(root);
    const home = try std.fs.path.join(alloc, &.{ root, "home" });
    defer alloc.free(home);
    const work = try std.fs.path.join(alloc, &.{ root, "work" });
    defer alloc.free(work);
    try Io.Dir.cwd().createDirPath(io, home);
    try Io.Dir.cwd().createDirPath(io, work);

    // Before the turn: f.txt has ten lines; keep.txt is not touched by the turn.
    try writeAt(alloc, io, work, "f.txt", "l1\nl2\nl3\nl4\nl5\nl6\nl7\nl8\nl9\nl10\n");
    try writeAt(alloc, io, work, "keep.txt", "untouched\n");

    // The turn: rewrite the top line, add new.txt, delete gone.txt (created here
    // before the run so the checkpoint sees it).
    try writeAt(alloc, io, work, "gone.txt", "to be deleted\n");
    const r1 = try bashCallSse(alloc, "c1", "printf 'TURN\\nl2\\nl3\\nl4\\nl5\\nl6\\nl7\\nl8\\nl9\\nl10\\n' > f.txt && echo added > new.txt && rm gone.txt");
    defer alloc.free(r1);
    const script = try Script.start(alloc, io, &.{ r1, done_sse });
    defer script.stop();
    const base = try script.baseUrl(alloc);
    defer alloc.free(base);

    var fut = io.async(Script.serveAll, .{script});
    var child = try spawnAgent(io, home, work, "snap1", base, "edit the files");
    const term = try child.wait(io);
    fut.await(io);
    try std.testing.expectEqual(@as(u8, 0), term.exited);

    // After the turn someone else edits the bottom line: undo must keep it.
    try writeAt(alloc, io, work, "f.txt", "TURN\nl2\nl3\nl4\nl5\nl6\nl7\nl8\nl9\nOTHER\n");

    const out_path = try std.fs.path.join(alloc, &.{ root, "undo-out.txt" });
    defer alloc.free(out_path);
    var undo_child = try spawnUndo(io, home, work, "snap1", out_path);
    const undo_term = try undo_child.wait(io);
    try std.testing.expectEqual(@as(u8, 0), undo_term.exited);

    const f_path = try std.fs.path.join(alloc, &.{ work, "f.txt" });
    defer alloc.free(f_path);
    const f = try readFile(alloc, io, f_path);
    defer alloc.free(f);
    try std.testing.expectEqualStrings("l1\nl2\nl3\nl4\nl5\nl6\nl7\nl8\nl9\nOTHER\n", f);
    const k_path = try std.fs.path.join(alloc, &.{ work, "keep.txt" });
    defer alloc.free(k_path);
    const k = try readFile(alloc, io, k_path);
    defer alloc.free(k);
    try std.testing.expectEqualStrings("untouched\n", k);
    const g_path = try std.fs.path.join(alloc, &.{ work, "gone.txt" });
    defer alloc.free(g_path);
    const g = try readFile(alloc, io, g_path);
    defer alloc.free(g);
    try std.testing.expectEqualStrings("to be deleted\n", g);
    const n_path = try std.fs.path.join(alloc, &.{ work, "new.txt" });
    defer alloc.free(n_path);
    try std.testing.expectError(error.FileNotFound, Io.Dir.cwd().access(io, n_path, .{}));

    const undo_out = try readFile(alloc, io, out_path);
    defer alloc.free(undo_out);
    try std.testing.expect(std.mem.indexOf(u8, undo_out, "undone:") != null);
    try std.testing.expect(std.mem.indexOf(u8, undo_out, "f.txt") != null);

    // A second --undo has no checkpoints left and exits non-zero.
    var undo2 = try spawnUndo(io, home, work, "snap1", out_path);
    const term2 = try undo2.wait(io);
    try std.testing.expect(term2.exited != 0);
}

test "e2e snapshots: same-line conflict refuses the undo entirely" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", alloc);
    defer alloc.free(root);
    const home = try std.fs.path.join(alloc, &.{ root, "home" });
    defer alloc.free(home);
    const work = try std.fs.path.join(alloc, &.{ root, "work" });
    defer alloc.free(work);
    try Io.Dir.cwd().createDirPath(io, home);
    try Io.Dir.cwd().createDirPath(io, work);

    try writeAt(alloc, io, work, "f.txt", "original\n");
    const r1 = try bashCallSse(alloc, "c1", "echo turn-edit > f.txt");
    defer alloc.free(r1);
    const script = try Script.start(alloc, io, &.{ r1, done_sse });
    defer script.stop();
    const base = try script.baseUrl(alloc);
    defer alloc.free(base);

    var fut = io.async(Script.serveAll, .{script});
    var child = try spawnAgent(io, home, work, "snap2", base, "edit the file");
    const term = try child.wait(io);
    fut.await(io);
    try std.testing.expectEqual(@as(u8, 0), term.exited);

    // Someone else changed the same line after the turn.
    try writeAt(alloc, io, work, "f.txt", "other-edit\n");

    const out_path = try std.fs.path.join(alloc, &.{ root, "undo-out.txt" });
    defer alloc.free(out_path);
    var undo_child = try spawnUndo(io, home, work, "snap2", out_path);
    const undo_term = try undo_child.wait(io);
    try std.testing.expect(undo_term.exited != 0);

    const f_path = try std.fs.path.join(alloc, &.{ work, "f.txt" });
    defer alloc.free(f_path);
    const f = try readFile(alloc, io, f_path);
    defer alloc.free(f);
    try std.testing.expectEqualStrings("other-edit\n", f);
    const undo_out = try readFile(alloc, io, out_path);
    defer alloc.free(undo_out);
    try std.testing.expect(std.mem.indexOf(u8, undo_out, "same lines") != null);

    // The checkpoint survives the refusal: nothing was dropped.
    const idx_path = try std.fs.path.join(alloc, &.{ home, "sessions", "snap2", "snapshots.json" });
    defer alloc.free(idx_path);
    const idx = try readFile(alloc, io, idx_path);
    defer alloc.free(idx);
    try std.testing.expect(std.mem.indexOf(u8, idx, "\"commit\"") != null);
}
