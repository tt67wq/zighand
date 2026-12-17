//! M7 default-connection acceptance: drive the REAL zighand binary with
//! connection settings supplied by <home>/config.json instead of CLI flags.
//! Three scenarios: config-only run reaches the scripted server; CLI flags
//! override a conflicting config; neither source yields usage + non-zero exit.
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

const FINAL_SSE =
    "data: {\"choices\":[{\"delta\":{\"content\":\"connection task done\"},\"finish_reason\":\"stop\"}]}\n\n" ++
    "data: [DONE]\n\n";

const RunResult = struct {
    exit_code: u8,
    stderr: []const u8,
    request: ?[]const u8,

    fn deinit(self: *RunResult, alloc: std.mem.Allocator) void {
        alloc.free(self.stderr);
        if (self.request) |r| alloc.free(r);
    }
};

/// Run the real binary once against a fresh scripted server. extra_args may
/// carry --model/--api-base overrides; the config file is written by the caller.
/// stderr goes to a FILE, never a pipe: under std.testing.io cooperative
/// scheduling an undrained pipe deadlocks a child that writes more than the
/// pipe buffer (the usage text path), per zig-e2e-spawn-output-and-fixture-ordering.
fn runOnce(alloc: std.mem.Allocator, io: Io, home: []const u8, work: []const u8, extra_args: []const []const u8) !RunResult {
    const script = try Script.start(alloc, io, &.{FINAL_SSE});
    defer script.stop();

    const err_path = try std.fs.path.join(alloc, &.{ home, "run-stderr.txt" });
    defer alloc.free(err_path);
    const err_file = try Io.Dir.cwd().createFile(io, err_path, .{});

    var argv: std.ArrayList([]const u8) = .empty;
    defer argv.deinit(alloc);
    try argv.appendSlice(alloc, &.{
        "zig-out/bin/zighand",
        "--home", home,
        "--session", "conn1",
        "--workdir", work,
        "--timeout", "30",
    });
    try argv.appendSlice(alloc, extra_args);
    try argv.append(alloc, "do the connection task");

    var fut = io.async(Script.serveAll, .{script});
    // No model call happens on this path: cancel the server fiber BEFORE
    // waiting on the child, or await blocks forever on an accept that never
    // comes (the usage-error path is exactly the no-request case).
    fut.cancel(io);
    var child = try std.process.spawn(io, .{
        .argv = argv.items,
        .stdin = .ignore,
        .stdout = .ignore,
        .stderr = .{ .file = err_file },
        .pgid = 0,
    });
    const term = try child.wait(io);
    err_file.close(io);
    const stderr_text = try Io.Dir.cwd().readFileAlloc(io, err_path, alloc, .limited(1 << 20));
    const request: ?[]const u8 = if (script.requests.items.len > 0)
        try alloc.dupe(u8, script.requests.items[0])
    else
        null;
    return .{ .exit_code = term.exited, .stderr = stderr_text, .request = request };
}

test "e2e connection: config.json supplies model and api_base without flags" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try tmpPath(&tmp, io, alloc);
    defer alloc.free(home);
    const work = try std.fs.path.join(alloc, &.{ home, "work" });
    defer alloc.free(work);
    try Io.Dir.cwd().createDirPath(io, work);

    // Start the scripted server here so its port can go into config.json.
    const script = try Script.start(alloc, io, &.{FINAL_SSE});
    defer script.stop();
    const base = try script.baseUrl(alloc);
    defer alloc.free(base);
    const cfg = try std.mem.concat(alloc, u8, &.{ "{\"model\":\"cfg-model\",\"api_base\":\"", base, "\"}" });
    defer alloc.free(cfg);
    try writeAt(io, alloc, home, "config.json", cfg);

    var argv: std.ArrayList([]const u8) = .empty;
    defer argv.deinit(alloc);
    try argv.appendSlice(alloc, &.{
        "zig-out/bin/zighand", "--home", home, "--session", "conn1",
        "--workdir", work, "--timeout", "30", "do the connection task",
    });
    var fut = io.async(Script.serveAll, .{script});
    var child = try std.process.spawn(io, .{
        .argv = argv.items,
        .stdin = .ignore,
        .stdout = .ignore,
        .stderr = .ignore,
        .pgid = 0,
    });
    const term = try child.wait(io);
    fut.await(io);
    try std.testing.expectEqual(@as(u8, 0), term.exited);
    try std.testing.expect(script.requests.items.len >= 1);
    try std.testing.expect(std.mem.indexOf(u8, script.requests.items[0], "\"model\":\"cfg-model\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, script.requests.items[0], "do the connection task") != null);
}

test "e2e connection: CLI flags override a conflicting config" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try tmpPath(&tmp, io, alloc);
    defer alloc.free(home);
    const work = try std.fs.path.join(alloc, &.{ home, "work" });
    defer alloc.free(work);
    try Io.Dir.cwd().createDirPath(io, work);

    // Config points at a dead port and a wrong model; flags must win.
    try writeAt(io, alloc, home, "config.json",
        \\{"model":"wrong-model","api_base":"http://127.0.0.1:1/v1"}
    );

    const script = try Script.start(alloc, io, &.{FINAL_SSE});
    defer script.stop();
    const base = try script.baseUrl(alloc);
    defer alloc.free(base);

    var argv: std.ArrayList([]const u8) = .empty;
    defer argv.deinit(alloc);
    try argv.appendSlice(alloc, &.{
        "zig-out/bin/zighand", "--home", home, "--session", "conn1",
        "--workdir", work, "--timeout", "30",
        "--model", "flag-model", "--api-base", base,
        "do the connection task",
    });
    var fut = io.async(Script.serveAll, .{script});
    var child = try std.process.spawn(io, .{
        .argv = argv.items,
        .stdin = .ignore,
        .stdout = .ignore,
        .stderr = .ignore,
        .pgid = 0,
    });
    const term = try child.wait(io);
    fut.await(io);
    try std.testing.expectEqual(@as(u8, 0), term.exited);
    try std.testing.expect(script.requests.items.len >= 1);
    try std.testing.expect(std.mem.indexOf(u8, script.requests.items[0], "\"model\":\"flag-model\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, script.requests.items[0], "wrong-model") == null);
}

test "e2e connection: neither flags nor config yields usage and non-zero exit" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try tmpPath(&tmp, io, alloc);
    defer alloc.free(home);
    const work = try std.fs.path.join(alloc, &.{ home, "work" });
    defer alloc.free(work);
    try Io.Dir.cwd().createDirPath(io, work);

    var result = try runOnce(alloc, io, home, work, &.{});
    defer result.deinit(alloc);
    try std.testing.expect(result.exit_code != 0);
    try std.testing.expect(result.request == null);
    try std.testing.expect(std.mem.indexOf(u8, result.stderr, "Usage:") != null);
}
