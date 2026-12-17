//! M6 session context acceptance: drive the REAL zighand binary against a
//! scripted chat server and assert the first user message carries the right
//! context block. Three scenarios: trusted workdir loads its AGENTS.md;
//! untrusted (undecided) workdir excludes it; home/AGENTS.md always loads.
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
    "data: {\"choices\":[{\"delta\":{\"content\":\"context task done\"},\"finish_reason\":\"stop\"}]}\n\n" ++
    "data: [DONE]\n\n";

/// Run the real binary once; return the first request body (the seed message).
fn runOnce(alloc: std.mem.Allocator, io: Io, home: []const u8, work: []const u8, extra_args: []const []const u8) ![]const u8 {
    const script = try Script.start(alloc, io, &.{FINAL_SSE});
    defer script.stop();
    const base = try script.baseUrl(alloc);
    defer alloc.free(base);

    var argv: std.ArrayList([]const u8) = .empty;
    defer argv.deinit(alloc);
    try argv.appendSlice(alloc, &.{
        "zig-out/bin/zighand",
        "--home", home,
        "--session", "ctx1",
        "--model", "mock-model",
        "--api-base", base,
        "--workdir", work,
        "--timeout", "30",
    });
    try argv.appendSlice(alloc, extra_args);
    try argv.append(alloc, "do the context task");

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
    return try alloc.dupe(u8, script.requests.items[0]);
}

test "e2e context: trusted workdir AGENTS.md reaches the first message" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try tmpPath(&tmp, io, alloc);
    defer alloc.free(home);
    const work = try std.fs.path.join(alloc, &.{ home, "work" });
    defer alloc.free(work);
    try Io.Dir.cwd().createDirPath(io, work);
    try writeAt(io, alloc, work, "AGENTS.md", "project-secret-rule-42");

    const req = try runOnce(alloc, io, home, work, &.{"--trust"});
    defer alloc.free(req);
    try std.testing.expect(std.mem.indexOf(u8, req, "<environment>") != null);
    try std.testing.expect(std.mem.indexOf(u8, req, "<project_instructions path=") != null);
    try std.testing.expect(std.mem.indexOf(u8, req, "project-secret-rule-42") != null);
    try std.testing.expect(std.mem.indexOf(u8, req, "do the context task") != null);
}

test "e2e context: undecided workdir excludes project AGENTS.md" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try tmpPath(&tmp, io, alloc);
    defer alloc.free(home);
    const work = try std.fs.path.join(alloc, &.{ home, "work" });
    defer alloc.free(work);
    try Io.Dir.cwd().createDirPath(io, work);
    try writeAt(io, alloc, work, "AGENTS.md", "project-secret-rule-42");

    const req = try runOnce(alloc, io, home, work, &.{});
    defer alloc.free(req);
    try std.testing.expect(std.mem.indexOf(u8, req, "<environment>") != null);
    try std.testing.expect(std.mem.indexOf(u8, req, "project-secret-rule-42") == null);
    try std.testing.expect(std.mem.indexOf(u8, req, "project_instructions") == null);
}

test "e2e context: home AGENTS.md always loads even when workdir is untrusted" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try tmpPath(&tmp, io, alloc);
    defer alloc.free(home);
    const work = try std.fs.path.join(alloc, &.{ home, "work" });
    defer alloc.free(work);
    try Io.Dir.cwd().createDirPath(io, work);
    try writeAt(io, alloc, home, "AGENTS.md", "global-user-rule-7");
    try writeAt(io, alloc, work, "AGENTS.md", "project-secret-rule-42");

    const req = try runOnce(alloc, io, home, work, &.{"--no-trust"});
    defer alloc.free(req);
    try std.testing.expect(std.mem.indexOf(u8, req, "<user_instructions path=") != null);
    try std.testing.expect(std.mem.indexOf(u8, req, "global-user-rule-7") != null);
    try std.testing.expect(std.mem.indexOf(u8, req, "project-secret-rule-42") == null);
}
