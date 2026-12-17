//! M3 TUI acceptance: drive the REAL zighand --tui binary inside a PTY against
//! a scripted local chat-completions server. Verifies: task runs to completion
//! in the TUI, SIGWINCH resize does not crash, Ctrl+C mid-run interrupts with
//! FreeHand semantics and the session stays usable (second task completes).
const std = @import("std");
const Io = std.Io;
const posix = std.posix;
const zighand = @import("zighand");

extern "c" fn openpty(amaster: *c_int, aslave: *c_int, name: ?[*]u8, termp: ?*const posix.termios, winp: ?*const posix.winsize) c_int;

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

const r_bash_echo =
    "data: {\"choices\":[{\"delta\":{\"tool_calls\":[{\"index\":0,\"id\":\"c1\",\"type\":\"function\",\"function\":{\"name\":\"bash\",\"arguments\":\"{\\\"command\\\":\\\"echo tui-ok\\\",\\\"description\\\":\\\"say ok\\\"}\"}}]},\"finish_reason\":\"tool_calls\"}]}\n\n" ++
    "data: [DONE]\n\n";
const r_done_one =
    "data: {\"choices\":[{\"delta\":{\"content\":\"first task done\"},\"finish_reason\":\"stop\"}]}\n\n" ++
    "data: [DONE]\n\n";
const r_slow =
    "data: {\"choices\":[{\"delta\":{\"tool_calls\":[{\"index\":0,\"id\":\"c2\",\"type\":\"function\",\"function\":{\"name\":\"bash\",\"arguments\":\"{\\\"command\\\":\\\"sleep 30\\\",\\\"description\\\":\\\"wait\\\"}\"}}]},\"finish_reason\":\"tool_calls\"}]}\n\n" ++
    "data: [DONE]\n\n";
const r_done_two =
    "data: {\"choices\":[{\"delta\":{\"content\":\"second task done after interrupt\"},\"finish_reason\":\"stop\"}]}\n\n" ++
    "data: [DONE]\n\n";

/// Read from the PTY master until `needle` appears or the deadline passes.
/// Returns everything read (owned). Drains continuously so the child never
/// blocks on a full PTY buffer.
fn readUntil(alloc: std.mem.Allocator, io: Io, master: posix.fd_t, needle: []const u8, timeout_ms: u32) ![]u8 {
    var buf: std.ArrayList(u8) = .empty;
    errdefer buf.deinit(alloc);
    var waited: u32 = 0;
    while (waited < timeout_ms) : (waited += 20) {
        var fds = [_]posix.pollfd{.{ .fd = master, .events = posix.POLL.IN, .revents = 0 }};
        const ready = posix.poll(&fds, 20) catch 0;
        if (ready > 0) {
            var tmp: [4096]u8 = undefined;
            const n = posix.read(master, &tmp) catch 0;
            if (n == 0) break;
            try buf.appendSlice(alloc, tmp[0..n]);
            if (std.mem.indexOf(u8, buf.items, needle) != null) return buf.toOwnedSlice(alloc);
        }
        _ = io;
    }
    return buf.toOwnedSlice(alloc);
}

fn drain(alloc: std.mem.Allocator, master: posix.fd_t) ![]u8 {
    var buf: std.ArrayList(u8) = .empty;
    errdefer buf.deinit(alloc);
    while (true) {
        var fds = [_]posix.pollfd{.{ .fd = master, .events = posix.POLL.IN, .revents = 0 }};
        const ready = posix.poll(&fds, 50) catch 0;
        if (ready == 0) break;
        var tmp: [4096]u8 = undefined;
        const n = posix.read(master, &tmp) catch 0;
        if (n == 0) break;
        try buf.appendSlice(alloc, tmp[0..n]);
    }
    return buf.toOwnedSlice(alloc);
}

fn sendKeys(master: posix.fd_t, bytes: []const u8) !void {
    var off: usize = 0;
    while (off < bytes.len) {
        const n = std.c.write(master, bytes[off..].ptr, bytes.len - off);
        if (n <= 0) return error.WriteFailed;
        off += @intCast(n);
    }
}

fn setWinsize(master: posix.fd_t, rows: u16, cols: u16) !void {
    var ws: posix.winsize = .{ .row = rows, .col = cols, .xpixel = 0, .ypixel = 0 };
    // Darwin TIOCSWINSZ = _IOW('t', 103, struct winsize); std.c.T only exports
    // the get side on macOS, so derive the set constant from the get one.
    const tiocswinsz: c_int = @bitCast(@as(u32, @intCast(std.c.T.IOCGWINSZ - 0x40000000 + 0x80000000 - 1)));
    const rc = std.c.ioctl(master, tiocswinsz, &ws);
    if (rc != 0) return error.IoctlFailed;
}

fn spawnTui(io: Io, home: []const u8, session: []const u8, base: []const u8, workdir: []const u8, slave: posix.fd_t) !std.process.Child {
    const argv = [_][]const u8{
        "zig-out/bin/zighand",
        "--home",     home,
        "--session",  session,
        "--model",    "mock-model",
        "--api-base", base,
        "--workdir",  workdir,
        "--timeout",  "60",
        "--tui",
    };
    const f: Io.File = .{ .handle = slave, .flags = .{ .nonblocking = false } };
    return std.process.spawn(io, .{
        .argv = &argv,
        .stdin = .{ .file = f },
        .stdout = .{ .file = f },
        .stderr = .{ .file = f },
        .pgid = 0,
    });
}

fn readFile(alloc: std.mem.Allocator, io: Io, path: []const u8) ![]const u8 {
    return Io.Dir.cwd().readFileAlloc(io, path, alloc, .unlimited);
}

test "e2e tui task completes, resize survives, ctrl-c interrupts and session continues" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try tmp.dir.realPathFileAlloc(io, ".", alloc);
    defer alloc.free(home);

    const script = try Script.start(alloc, io, &.{ r_bash_echo, r_done_one, r_slow, r_done_two });
    defer script.stop();
    const base = try script.baseUrl(alloc);
    defer alloc.free(base);

    var master: c_int = -1;
    var slave: c_int = -1;
    var ws: posix.winsize = .{ .row = 24, .col = 80, .xpixel = 0, .ypixel = 0 };
    try std.testing.expectEqual(@as(c_int, 0), openpty(&master, &slave, null, null, &ws));
    defer _ = std.c.close(master);
    defer _ = std.c.close(slave);

    var fut = io.async(Script.serveAll, .{script});
    var child = try spawnTui(io, home, "tui1", base, home, slave);
    var child_alive = true;
    defer {
        if (child_alive) {
            posix.kill(child.id.?, .TERM) catch {};
            _ = child.wait(io) catch {};
        }
    }

    // 1. The prompt appears; type the first task and submit.
    const banner = try readUntil(alloc, io, master, "enter sends", 5000);
    defer alloc.free(banner);
    try std.testing.expect(std.mem.indexOf(u8, banner, "enter sends") != null);
    try sendKeys(master, "do the first task\r");

    // 2. First task completes (bash echo + final reply rendered). Wait for the
    // [done] STATUS line, not just the reply text: the reply is appended to the
    // transcript before the run finishes, and snapshots widened the window
    // between "reply visible" and "worker harvested". Typing the next task in
    // that window hits submit&&st.running and the enter is silently dropped.
    const first = try readUntil(alloc, io, master, "[done] turn", 10000);
    defer alloc.free(first);
    try std.testing.expect(std.mem.indexOf(u8, first, "first task done") != null);
    try std.testing.expect(std.mem.indexOf(u8, first, "tui-ok") != null);

    // 3. Resize mid-idle: SIGWINCH must not crash; UI keeps working.
    try setWinsize(master, 30, 100);
    try posix.kill(child.id.?, .WINCH);
    try sendKeys(master, "x");
    const after_resize = try readUntil(alloc, io, master, "\x1b[30;", 3000);
    defer alloc.free(after_resize);
    // Repaint after resize addresses rows up to 30 (hint row) — proof of re-layout.
    try std.testing.expect(std.mem.indexOf(u8, after_resize, "\x1b[30;") != null);
    try sendKeys(master, "\x7f"); // remove the probe char

    // 4. Second task runs sleep 30; Ctrl+C mid-bash interrupts it.
    try sendKeys(master, "do the second task\r");
    const running = try readUntil(alloc, io, master, "running...", 10000);
    defer alloc.free(running);
    try std.testing.expect(std.mem.indexOf(u8, running, "running...") != null);
    try sendKeys(master, "\x03"); // Ctrl+C as a key (raw mode, ISIG off)
    const interrupted = try readUntil(alloc, io, master, "[interrupted]", 10000);
    defer alloc.free(interrupted);
    try std.testing.expect(std.mem.indexOf(u8, interrupted, "[interrupted]") != null);

    // 5. Session continues: third task completes after the interrupt. Wait for
    // the [interrupted] STATUS line (worker harvested), not just the tool-result
    // text: submitting while st.running is still true drops the enter.
    const idle_again = try readUntil(alloc, io, master, "[interrupted] turn", 10000);
    defer alloc.free(idle_again);
    try sendKeys(master, "finish up\r");
    // Wait for the third run's [done] STATUS line (worker harvested) before
    // quitting: Ctrl+C at an empty prompt while st.running is still true only
    // cancels, it does not exit, and child.wait would block forever.
    const second = try readUntil(alloc, io, master, "[done] turn", 10000);
    defer alloc.free(second);
    try std.testing.expect(std.mem.indexOf(u8, second, "second task done after interrupt") != null);

    // 6. Quit with Ctrl+C at the empty prompt; process exits cleanly.
    try sendKeys(master, "\x03");
    // Keep draining the PTY while the child tears down: on exit the GPA
    // leak-check may print allocation stack traces to stderr (the PTY), and
    // an unread master would block that writev forever, hanging child.wait.
    var quit_buf: std.ArrayList(u8) = .empty;
    defer quit_buf.deinit(alloc);
    const term_result = blk: {
        var waited: u32 = 0;
        while (waited < 10000) : (waited += 20) {
            var fds = [_]posix.pollfd{.{ .fd = master, .events = posix.POLL.IN, .revents = 0 }};
            const ready = posix.poll(&fds, 20) catch 0;
            if (ready > 0) {
                var rbuf: [4096]u8 = undefined;
                const n = posix.read(master, &rbuf) catch 0;
                if (n == 0) break;
                try quit_buf.appendSlice(alloc, rbuf[0..n]);
            }
            var status: c_int = 0;
            const pid = posix.system.waitpid(child.id.?, &status, posix.W.NOHANG);
            if (pid == child.id.?) break :blk std.process.Child.Term{ .exited = @intCast((status >> 8) & 0xff) };
        }
        break :blk try child.wait(io);
    };
    child_alive = false;
    try std.testing.expectEqual(@as(u8, 0), term_result.exited);
    fut.await(io);

    // 7. Transcript on disk carries the FreeHand interrupt semantics.
    const tp = try std.fs.path.join(alloc, &.{ home, "sessions", "tui1", "transcript.json" });
    defer alloc.free(tp);
    const transcript = try readFile(alloc, io, tp);
    defer alloc.free(transcript);
    try std.testing.expect(std.mem.indexOf(u8, transcript, "[interrupted by the user before this finished]") != null);
    try std.testing.expect(std.mem.indexOf(u8, transcript, "the user interrupted your previous turn") != null);
    try std.testing.expect(std.mem.indexOf(u8, transcript, "second task done after interrupt") != null);

    // 8. M8 submit semantics: every typed task reached the model as a NEW user
    // message. The request that produced the post-interrupt reply must carry
    // "finish up" AFTER the first task's reply, and all three texts are in the
    // transcript (seedTask would have silently dropped the later ones).
    try std.testing.expect(script.requests.items.len >= 4);
    const last_req = script.requests.items[script.requests.items.len - 1];
    const finish_pos = std.mem.indexOf(u8, last_req, "finish up") orelse return error.TestUnexpectedResult;
    const first_reply_pos = std.mem.indexOf(u8, last_req, "first task done") orelse return error.TestUnexpectedResult;
    try std.testing.expect(finish_pos > first_reply_pos);
    try std.testing.expect(std.mem.indexOf(u8, transcript, "do the first task") != null);
    try std.testing.expect(std.mem.indexOf(u8, transcript, "do the second task") != null);
    try std.testing.expect(std.mem.indexOf(u8, transcript, "finish up") != null);

    const jp = try std.fs.path.join(alloc, &.{ home, "sessions", "tui1", "log", "journal.jsonl" });
    defer alloc.free(jp);
    const journal = try readFile(alloc, io, jp);
    defer alloc.free(journal);
    try std.testing.expect(std.mem.indexOf(u8, journal, "\"interrupt\"") != null);

    // Leftover output is drained so the child never blocked on a full PTY.
    const tail = try drain(alloc, master);
    defer alloc.free(tail);
}
