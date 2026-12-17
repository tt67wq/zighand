//! M8 submit acceptance: in-process agent against a scripted chat server.
//! After a completed first run, Agent.submit must append the new user message
//! (never silently drop it like seedTask does on a non-empty transcript),
//! clear a leftover cancel flag, and run a turn whose request carries the new
//! text as the last user message. See docs/m8-tui-submit-interface.md.
const std = @import("std");
const Io = std.Io;
const zighand = @import("zighand");
const agent_mod = zighand.agent;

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

fn replySse(comptime text: []const u8) []const u8 {
    return "data: {\"choices\":[{\"delta\":{\"content\":\"" ++ text ++ "\"},\"finish_reason\":\"stop\"}]}\n\n" ++
        "data: [DONE]\n\n";
}

test "e2e submit: second message reaches the second request and gets its own reply" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try tmp.dir.realPathFileAlloc(io, ".", alloc);
    defer alloc.free(home);

    const script = try Script.start(alloc, io, &.{ replySse("first answer"), replySse("second answer") });
    defer script.stop();
    const base = try script.baseUrl(alloc);
    defer alloc.free(base);

    var env = std.process.Environ.Map.init(alloc);
    defer env.deinit();
    const cfg: agent_mod.Config = .{
        .model = "mock-model",
        .api_base = base,
        .workdir = home,
        .bash_timeout_s = 10,
        .max_turns = 10,
    };
    var ag = try agent_mod.Agent.start(io, alloc, home, "sub1", cfg, &env);
    defer ag.deinit();
    try ag.seedTask("first question");

    // One server fiber for BOTH turns: serveAll loops until all responses are
    // served, so a per-turn fiber would still sit in accept after turn one and
    // fut.await would block forever (proven by sample: __accept on the server
    // thread while the main thread waits in Future.await).
    var fut = io.async(Script.serveAll, .{script});
    const o1 = try ag.run();
    defer alloc.free(o1.summary);
    try std.testing.expectEqual(agent_mod.Outcome.Status.done, o1.status);
    try std.testing.expectEqualStrings("first answer", o1.summary);

    // A leftover cancel flag from a previous interrupt must not kill the new turn.
    ag.cancel_requested.store(true, .release);

    const o2 = try ag.submit("second question");
    fut.await(io);
    defer alloc.free(o2.summary);
    try std.testing.expectEqual(agent_mod.Outcome.Status.done, o2.status);
    try std.testing.expectEqualStrings("second answer", o2.summary);

    // The second request carries the new text as the LAST user message.
    try std.testing.expect(script.requests.items.len >= 2);
    const req2 = script.requests.items[1];
    const q_pos = std.mem.indexOf(u8, req2, "second question") orelse return error.TestUnexpectedResult;
    const a_pos = std.mem.indexOf(u8, req2, "first answer") orelse return error.TestUnexpectedResult;
    try std.testing.expect(q_pos > a_pos);

    // Transcript on disk holds both questions and both answers.
    const tp = try std.fs.path.join(alloc, &.{ home, "sessions", "sub1", "transcript.json" });
    defer alloc.free(tp);
    const transcript = try Io.Dir.cwd().readFileAlloc(io, tp, alloc, .unlimited);
    defer alloc.free(transcript);
    try std.testing.expect(std.mem.indexOf(u8, transcript, "second question") != null);
    try std.testing.expect(std.mem.indexOf(u8, transcript, "second answer") != null);

    // The submission was journaled.
    const jp = try std.fs.path.join(alloc, &.{ home, "sessions", "sub1", "log", "journal.jsonl" });
    defer alloc.free(jp);
    const journal = try Io.Dir.cwd().readFileAlloc(io, jp, alloc, .unlimited);
    defer alloc.free(journal);
    try std.testing.expect(std.mem.indexOf(u8, journal, "\"user\"") != null);
}
