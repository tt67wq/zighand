//! M4 images acceptance: drive the REAL zighand binary against a scripted
//! local chat-completions server. A user message with an image_url part
//! referencing a local PNG is frozen into <home>/image-blobs/<sha256>; the
//! transcript keeps the compact zighand-image: reference while the request
//! body carries the expanded data:image/png;base64 URL. A bad image file
//! degrades to a harness text part instead of failing every turn.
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

fn textSse(alloc: std.mem.Allocator, content: []const u8) ![]const u8 {
    const escaped = try std.json.Stringify.valueAlloc(alloc, std.json.Value{ .string = content }, .{});
    defer alloc.free(escaped);
    return std.fmt.allocPrint(alloc,
        "data: {{\"choices\":[{{\"delta\":{{\"content\":{s}}},\"finish_reason\":\"stop\"}}]}}\n\n" ++
            "data: [DONE]\n\n",
        .{escaped});
}

const png_bytes = "\x89PNG\r\n\x1a\n" ++ "e2e-png-payload";

/// Seed a session whose first user message carries text + a local image part.
fn seedImageSession(alloc: std.mem.Allocator, io: Io, home: []const u8, session: []const u8, image_ref: []const u8) !void {
    const sess_dir = try std.fs.path.join(alloc, &.{ home, "sessions", session });
    defer alloc.free(sess_dir);
    try Io.Dir.cwd().createDirPath(io, sess_dir);
    const ref_json = try std.json.Stringify.valueAlloc(alloc, std.json.Value{ .string = image_ref }, .{});
    defer alloc.free(ref_json);
    const seed = try std.mem.concat(alloc, u8, &.{
        "{\"items\":[{\"role\":\"user\",\"content\":[{\"type\":\"text\",\"text\":\"describe this image\"},{\"type\":\"image_url\",\"image_url\":{\"url\":",
        ref_json,
        "}}]}]}",
    });
    defer alloc.free(seed);
    const tp = try std.fs.path.join(alloc, &.{ sess_dir, "transcript.json" });
    defer alloc.free(tp);
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = tp, .data = seed });
}

fn spawnAgent(io: Io, home: []const u8, session: []const u8, base: []const u8) !std.process.Child {
    return std.process.spawn(io, .{
        .argv = &.{
            "zig-out/bin/zighand",
            "--home",     home,
            "--session",  session,
            "--model",    "mock-model",
            "--api-base", base,
            "--workdir",  home,
            "--timeout",  "30",
        },
        .stdin = .ignore,
        .stdout = .ignore,
        .stderr = .ignore,
        .pgid = 0,
    });
}

test "e2e images: local PNG frozen to blob; request carries data URL" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try tmp.dir.realPathFileAlloc(io, ".", alloc);
    defer alloc.free(home);

    const pic_path = try std.fs.path.join(alloc, &.{ home, "pic.png" });
    defer alloc.free(pic_path);
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = pic_path, .data = png_bytes });
    try seedImageSession(alloc, io, home, "img1", "pic.png");

    const r1 = try textSse(alloc, "a small png image");
    defer alloc.free(r1);
    const script = try Script.start(alloc, io, &.{r1});
    defer script.stop();
    const base = try script.baseUrl(alloc);
    defer alloc.free(base);

    var fut = io.async(Script.serveAll, .{script});
    var child = try spawnAgent(io, home, "img1", base);
    const term = try child.wait(io);
    fut.await(io);
    try std.testing.expectEqual(@as(u8, 0), term.exited);

    try std.testing.expectEqual(@as(usize, 1), script.requests.items.len);
    const req = script.requests.items[0];
    // The request body carries the expanded data URL, not the bare path.
    try std.testing.expect(std.mem.indexOf(u8, req, "data:image/png;base64,") != null);
    try std.testing.expect(std.mem.indexOf(u8, req, "\"url\":\"pic.png\"") == null);

    // The transcript keeps the compact frozen reference, never base64.
    const tp = try std.fs.path.join(alloc, &.{ home, "sessions", "img1", "transcript.json" });
    defer alloc.free(tp);
    const transcript = try readFile(alloc, io, tp);
    defer alloc.free(transcript);
    try std.testing.expect(std.mem.indexOf(u8, transcript, "zighand-image:") != null);
    try std.testing.expect(std.mem.indexOf(u8, transcript, "base64") == null);

    // The blob exists and matches the original bytes.
    const blobs_dir = try std.fs.path.join(alloc, &.{ home, "image-blobs" });
    defer alloc.free(blobs_dir);
    var dir = try Io.Dir.cwd().openDir(io, blobs_dir, .{ .iterate = true });
    defer dir.close(io);
    var it = dir.iterate();
    var found = false;
    while (try it.next(io)) |entry| {
        if (entry.name.len == 64) {
            found = true;
            const bp = try std.fs.path.join(alloc, &.{ blobs_dir, entry.name });
            defer alloc.free(bp);
            const blob = try readFile(alloc, io, bp);
            defer alloc.free(blob);
            try std.testing.expectEqualStrings(png_bytes, blob);
        }
    }
    try std.testing.expect(found);
}

test "e2e images: bad image file degrades to a harness text part" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try tmp.dir.realPathFileAlloc(io, ".", alloc);
    defer alloc.free(home);

    const fake_path = try std.fs.path.join(alloc, &.{ home, "fake.png" });
    defer alloc.free(fake_path);
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = fake_path, .data = "<html>not an image</html>" });
    try seedImageSession(alloc, io, home, "img2", "fake.png");

    const r1 = try textSse(alloc, "i see the harness note");
    defer alloc.free(r1);
    const script = try Script.start(alloc, io, &.{r1});
    defer script.stop();
    const base = try script.baseUrl(alloc);
    defer alloc.free(base);

    var fut = io.async(Script.serveAll, .{script});
    var child = try spawnAgent(io, home, "img2", base);
    const term = try child.wait(io);
    fut.await(io);
    try std.testing.expectEqual(@as(u8, 0), term.exited);

    try std.testing.expectEqual(@as(usize, 1), script.requests.items.len);
    const req = script.requests.items[0];
    try std.testing.expect(std.mem.indexOf(u8, req, "[harness] image not sent: not a supported PNG, JPEG, GIF or WEBP image.") != null);
    try std.testing.expect(std.mem.indexOf(u8, req, "data:image") == null);

    // The degraded text part is persisted; no blob was created.
    const tp = try std.fs.path.join(alloc, &.{ home, "sessions", "img2", "transcript.json" });
    defer alloc.free(tp);
    const transcript = try readFile(alloc, io, tp);
    defer alloc.free(transcript);
    try std.testing.expect(std.mem.indexOf(u8, transcript, "[harness] image not sent:") != null);
    const blobs_dir = try std.fs.path.join(alloc, &.{ home, "image-blobs" });
    defer alloc.free(blobs_dir);
    try std.testing.expectError(error.FileNotFound, Io.Dir.cwd().access(io, blobs_dir, .{}));
}
