//! M2 interrupt acceptance: drive the REAL zighand binary against a scripted
//! local chat-completions server, send SIGINT mid-bash, and verify FreeHand's
//! interrupted() semantics: open calls get "[interrupted by the user before
//! this finished]", the transcript stays valid, and a resume run completes.
//! Also covers the crash path (SIGKILL) repaired by pairCalls on restart.
const std = @import("std");
const Io = std.Io;
const posix = std.posix;
const zighand = @import("zighand");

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

const r1_slow =
    "data: {\"choices\":[{\"delta\":{\"tool_calls\":[{\"index\":0,\"id\":\"c1\",\"type\":\"function\",\"function\":{\"name\":\"bash\",\"arguments\":\"{\\\"command\\\":\\\"sleep 30\\\",\\\"description\\\":\\\"wait a while\\\"}\"}}]},\"finish_reason\":\"tool_calls\"}]}\n\n" ++
    "data: [DONE]\n\n";
const r_final =
    "data: {\"choices\":[{\"delta\":{\"content\":\"resumed and finished\"},\"finish_reason\":\"stop\"}]}\n\n" ++
    "data: [DONE]\n\n";

fn spawnZighand(io: Io, alloc: std.mem.Allocator, home: []const u8, session: []const u8, base: []const u8, workdir: []const u8, task: ?[]const u8) !std.process.Child {
    var argv: std.ArrayList([]const u8) = .empty;
    defer argv.deinit(alloc);
    try argv.appendSlice(alloc, &.{
        "zig-out/bin/zighand",
        "--home",     home,
        "--session",  session,
        "--model",    "mock-model",
        "--api-base", base,
        "--workdir",  workdir,
        "--timeout",  "60",
    });
    if (task) |t| try argv.append(alloc, t);
    return std.process.spawn(io, .{
        .argv = argv.items,
        .stdin = .ignore,
        .stdout = .ignore,
        .stderr = .ignore,
        .pgid = 0,
    });
}

fn readFile(alloc: std.mem.Allocator, io: Io, path: []const u8) ![]const u8 {
    return Io.Dir.cwd().readFileAlloc(io, path, alloc, .unlimited);
}

/// Poll the journal until the bash tool_call is recorded (the command is running).
fn waitToolCall(alloc: std.mem.Allocator, io: Io, jp: []const u8) !void {
    var waited: u32 = 0;
    while (waited < 500) : (waited += 1) {
        const j = readFile(alloc, io, jp) catch "";
        defer if (j.len > 0) alloc.free(j);
        if (std.mem.indexOf(u8, j, "\"kind\":\"tool_call\"") != null) return;
        try io.sleep(.{ .nanoseconds = 20 * std.time.ns_per_ms }, .awake);
    }
    return error.ToolCallNeverStarted;
}

test "SIGINT mid-bash: open call gets interrupted result, resume completes" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try tmp.dir.realPathFileAlloc(io, ".", alloc);
    defer alloc.free(home);

    // Phase 1: one response scripted; the model calls `sleep 30`, we SIGINT it.
    const script = try Script.start(alloc, io, &.{r1_slow});
    const base = try script.baseUrl(alloc);
    defer alloc.free(base);
    var fut = io.async(Script.serveAll, .{script});

    var child = try spawnZighand(io, alloc, home, "int", base, home, "do the task");
    const jp = try std.fs.path.join(alloc, &.{ home, "sessions", "int", "log", "journal.jsonl" });
    defer alloc.free(jp);
    try waitToolCall(alloc, io, jp);
    try posix.kill(child.id.?, .INT);
    _ = try child.wait(io); // exit code is implementation-defined; the transcript is the contract
    fut.await(io);
    script.stop();

    // The interrupted turn must be tidied: c1 answered with the interrupted text,
    // a note about the interruption, journal "interrupt", and no open calls left.
    const tp = try std.fs.path.join(alloc, &.{ home, "sessions", "int", "transcript.json" });
    defer alloc.free(tp);
    const transcript = try readFile(alloc, io, tp);
    defer alloc.free(transcript);
    try std.testing.expect(std.mem.indexOf(u8, transcript, "[interrupted by the user before this finished]") != null);
    try std.testing.expect(std.mem.indexOf(u8, transcript, "the user interrupted your previous turn") != null);
    const journal = try readFile(alloc, io, jp);
    defer alloc.free(journal);
    try std.testing.expect(std.mem.indexOf(u8, journal, "\"kind\":\"interrupt\"") != null);

    var parsed = try std.json.parseFromSlice(std.json.Value, alloc, transcript, .{});
    defer parsed.deinit();
    const items = parsed.value.object.get("items").?;
    const open = try zighand.loop.openCalls(alloc, items);
    defer {
        for (open) |id| alloc.free(id);
        alloc.free(open);
    }
    try std.testing.expectEqual(@as(usize, 0), open.len);

    // Phase 2: resume the same session with no new task; the model replies and ends.
    const script2 = try Script.start(alloc, io, &.{r_final});
    defer script2.stop();
    const base2 = try script2.baseUrl(alloc);
    defer alloc.free(base2);
    var fut2 = io.async(Script.serveAll, .{script2});
    var child2 = try spawnZighand(io, alloc, home, "int", base2, home, null);
    const term2 = try child2.wait(io);
    fut2.await(io);
    try std.testing.expectEqual(std.process.Child.Term{ .exited = 0 }, term2);
    try std.testing.expectEqual(@as(usize, 1), script2.requests.items.len);
    const req = script2.requests.items[0];
    try std.testing.expect(std.mem.indexOf(u8, req, "[interrupted by the user before this finished]") != null);
    try std.testing.expect(std.mem.indexOf(u8, req, "the user interrupted your previous turn") != null);
}

test "SIGKILL mid-bash: restart repairs the open call and completes" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try tmp.dir.realPathFileAlloc(io, ".", alloc);
    defer alloc.free(home);

    const script = try Script.start(alloc, io, &.{r1_slow});
    const base = try script.baseUrl(alloc);
    defer alloc.free(base);
    var fut = io.async(Script.serveAll, .{script});

    var child = try spawnZighand(io, alloc, home, "crash", base, home, "do the task");
    const jp = try std.fs.path.join(alloc, &.{ home, "sessions", "crash", "log", "journal.jsonl" });
    defer alloc.free(jp);
    try waitToolCall(alloc, io, jp);
    // Kill the whole group like a crash: leader + the sleep child.
    posix.kill(-child.id.?, .KILL) catch {};
    _ = try child.wait(io);
    fut.await(io);
    script.stop();

    // The transcript on disk still has the unanswered call (no tidy handler ran).
    const tp = try std.fs.path.join(alloc, &.{ home, "sessions", "crash", "transcript.json" });
    defer alloc.free(tp);
    const transcript = try readFile(alloc, io, tp);
    defer alloc.free(transcript);
    try std.testing.expect(std.mem.indexOf(u8, transcript, "\"id\":\"c1\"") != null);

    // Restart: pairCalls repairs it before the first request.
    const script2 = try Script.start(alloc, io, &.{r_final});
    defer script2.stop();
    const base2 = try script2.baseUrl(alloc);
    defer alloc.free(base2);
    var fut2 = io.async(Script.serveAll, .{script2});
    var child2 = try spawnZighand(io, alloc, home, "crash", base2, home, null);
    const term2 = try child2.wait(io);
    fut2.await(io);
    try std.testing.expectEqual(std.process.Child.Term{ .exited = 0 }, term2);
    const req = script2.requests.items[0];
    try std.testing.expect(std.mem.indexOf(u8, req, "the agent process stopped before it returned") != null);
    const journal = try readFile(alloc, io, jp);
    defer alloc.free(journal);
    try std.testing.expect(std.mem.indexOf(u8, journal, "tool_result_repair") != null);
}
