//! M4 hooks acceptance: drive the REAL zighand binary against a scripted local
//! chat-completions server. A pre_bash hook in <home>/config.json refuses one
//! command (exit 1 + stderr); the model sees "bash: blocked by hook: <reason>",
//! the command never runs, and the turn still completes. A post_bash hook logs
//! the allowed command's event observationally.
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

test "e2e hooks: pre_bash blocks one command with its reason; post_bash observes" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try tmp.dir.realPathFileAlloc(io, ".", alloc);
    defer alloc.free(home);

    // The refused command would leave this marker; it must never appear.
    const marker = try std.fs.path.join(alloc, &.{ home, "ran-forbidden" });
    defer alloc.free(marker);
    // The post_bash hook copies its stdin event here.
    const post_seen = try std.fs.path.join(alloc, &.{ home, "post-event.json" });
    defer alloc.free(post_seen);

    const cfg = try std.fmt.allocPrint(alloc,
        \\{{"hooks":{{
        \\  "pre_bash":["grep -q forbidden && {{ echo policy-refused >&2; exit 1; }}; exit 0"],
        \\  "post_bash":["cat > {s}"]
        \\}}}}
    , .{post_seen});
    defer alloc.free(cfg);
    const cfg_path = try std.fs.path.join(alloc, &.{ home, "config.json" });
    defer alloc.free(cfg_path);
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = cfg_path, .data = cfg });

    // Turn 1: the model tries the forbidden command. Turn 2: an allowed one.
    // Turn 3: final reply. Build the SSE fixtures programmatically so the
    // nested JSON escaping stays readable.
    const r1 = try bashCallSse(alloc, "c1", "touch ran-forbidden # forbidden", "try the forbidden thing");
    defer alloc.free(r1);
    const r2 = try bashCallSse(alloc, "c2", "echo allowed-ok", "say ok");
    defer alloc.free(r2);
    const r3 =
        "data: {\"choices\":[{\"delta\":{\"content\":\"hook task done\"},\"finish_reason\":\"stop\"}]}\n\n" ++
        "data: [DONE]\n\n";

    const script = try Script.start(alloc, io, &.{ r1, r2, r3 });
    defer script.stop();
    const base = try script.baseUrl(alloc);
    defer alloc.free(base);

    var fut = io.async(Script.serveAll, .{script});
    var child = try std.process.spawn(io, .{
        .argv = &.{
            "zig-out/bin/zighand",
            "--home",     home,
            "--session",  "hooks1",
            "--model",    "mock-model",
            "--api-base", base,
            "--workdir",  home,
            "--timeout",  "30",
            "do the hook task",
        },
        .stdin = .ignore,
        .stdout = .ignore,
        .stderr = .ignore,
        .pgid = 0,
    });
    const term = try child.wait(io);
    fut.await(io);
    try std.testing.expectEqual(@as(u8, 0), term.exited);

    // The refusal reached the model as the tool result; the command never ran.
    try std.testing.expectEqual(@as(usize, 3), script.requests.items.len);
    const req2 = script.requests.items[1];
    try std.testing.expect(std.mem.indexOf(u8, req2, "bash: blocked by hook: policy-refused") != null);
    try std.testing.expectError(error.FileNotFound, Io.Dir.cwd().access(io, marker, .{}));

    // The allowed command ran and its output reached the model.
    const req3 = script.requests.items[2];
    try std.testing.expect(std.mem.indexOf(u8, req3, "allowed-ok") != null);
    try std.testing.expect(std.mem.indexOf(u8, req3, "[exit 0") != null);

    // post_bash observed the allowed command with the full event payload.
    const post = try readFile(alloc, io, post_seen);
    defer alloc.free(post);
    try std.testing.expect(std.mem.indexOf(u8, post, "\"event\":\"post_bash\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, post, "\"command\":\"echo allowed-ok\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, post, "\"exit_code\":0") != null);
    try std.testing.expect(std.mem.indexOf(u8, post, "\"session\":\"hooks1\"") != null);

    // The transcript carries the refusal as the tool result and the final reply.
    const tp = try std.fs.path.join(alloc, &.{ home, "sessions", "hooks1", "transcript.json" });
    defer alloc.free(tp);
    const transcript = try readFile(alloc, io, tp);
    defer alloc.free(transcript);
    try std.testing.expect(std.mem.indexOf(u8, transcript, "bash: blocked by hook: policy-refused") != null);
    try std.testing.expect(std.mem.indexOf(u8, transcript, "hook task done") != null);
}

/// One SSE response: a bash tool call whose arguments JSON is built and
/// escaped programmatically (arguments is a JSON string inside the SSE JSON).
fn bashCallSse(alloc: std.mem.Allocator, id: []const u8, command: []const u8, description: []const u8) ![]const u8 {
    var args_obj: std.json.ObjectMap = .empty;
    defer args_obj.deinit(alloc);
    try args_obj.put(alloc, "command", .{ .string = command });
    try args_obj.put(alloc, "description", .{ .string = description });
    const args_json = try std.json.Stringify.valueAlloc(alloc, std.json.Value{ .object = args_obj }, .{});
    defer alloc.free(args_json);
    const args_escaped = try std.json.Stringify.valueAlloc(alloc, std.json.Value{ .string = args_json }, .{});
    defer alloc.free(args_escaped);
    return std.fmt.allocPrint(alloc,
        "data: {{\"choices\":[{{\"delta\":{{\"tool_calls\":[{{\"index\":0,\"id\":\"{s}\",\"type\":\"function\",\"function\":{{\"name\":\"bash\",\"arguments\":{s}}}}}]}},\"finish_reason\":\"tool_calls\"}}]}}\n\n" ++
            "data: [DONE]\n\n",
        .{ id, args_escaped });
}
