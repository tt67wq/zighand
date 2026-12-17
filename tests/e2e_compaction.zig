//! M4 compaction acceptance: drive the REAL zighand binary against a scripted
//! local chat-completions server.
//!   1. threshold: a tiny fixed threshold triggers one summary request; the
//!      next task request carries PREFIX..SUFFIX and drops the old history;
//!      the archive and journal record the compaction.
//!   2. default off: with no compaction config the same transcript never
//!      triggers a summary request.
//!   3. overflow force: a 400 context_length_exceeded forces one compaction
//!      even with compaction disabled, then the retry succeeds.
const std = @import("std");
const Io = std.Io;

const Script = struct {
    responses: []const []const u8,
    /// Serve this HTTP error body instead of responses[at] once (index into
    /// responses; the errored request still consumes its slot).
    reject_at: ?usize = null,
    reject_body: []const u8 = "",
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

        if (self.reject_at != null and self.reject_at.? == at) {
            try req.respond(self.reject_body, .{
                .status = .bad_request,
                .extra_headers = &.{.{ .name = "content-type", .value = "application/json" }},
                .keep_alive = false,
            });
            try sw.interface.flush();
            return;
        }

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
    // Escape the content as a JSON string so newlines stay inside one SSE
    // data line (a raw \n would split the event and break the payload JSON).
    const escaped = try std.json.Stringify.valueAlloc(alloc, std.json.Value{ .string = content }, .{});
    defer alloc.free(escaped);
    return std.fmt.allocPrint(alloc,
        "data: {{\"choices\":[{{\"delta\":{{\"content\":{s}}},\"finish_reason\":\"stop\"}}]}}\n\n" ++
            "data: [DONE]\n\n",
        .{escaped});
}

/// One SSE response: a bash tool call; arguments JSON built programmatically.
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

fn spawnAgent(io: Io, home: []const u8, session: []const u8, base: []const u8, task: []const u8) !std.process.Child {
    return std.process.spawn(io, .{
        .argv = &.{
            "zig-out/bin/zighand",
            "--home",     home,
            "--session",  session,
            "--model",    "mock-model",
            "--api-base", base,
            "--workdir",  home,
            "--timeout",  "30",
            task,
        },
        .stdin = .ignore,
        .stdout = .ignore,
        .stderr = .ignore,
        .pgid = 0,
    });
}

/// A long filler string so the transcript estimate crosses a tiny threshold.
fn filler(alloc: std.mem.Allocator, n: usize) ![]const u8 {
    const out = try alloc.alloc(u8, n);
    @memset(out, 'x');
    return out;
}

test "e2e compaction: threshold triggers a summary; recent tail stays native" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try tmp.dir.realPathFileAlloc(io, ".", alloc);
    defer alloc.free(home);

    const cfg_path = try std.fs.path.join(alloc, &.{ home, "config.json" });
    defer alloc.free(cfg_path);
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = cfg_path, .data =
        \\{"compaction":{"enabled":true,"threshold_tokens":300,"keep_recent_tokens":1}}
    });

    const pad = try filler(alloc, 2000);
    defer alloc.free(pad);
    // Two tasks: the second user message is a real user_start, so with
    // keep_recent_tokens=1 the cut lands on it; history = task 1 + turn 1
    // (the big output), kept = task 2 onward native.
    const cmd1 = try std.fmt.allocPrint(alloc, "echo {s}", .{pad});
    defer alloc.free(cmd1);

    // Pre-seed the session: task 1, turn 1 (big bash output), then task 2.
    const sess_dir = try std.fs.path.join(alloc, &.{ home, "sessions", "comp1" });
    defer alloc.free(sess_dir);
    try Io.Dir.cwd().createDirPath(io, sess_dir);
    const seed_json = try std.fmt.allocPrint(alloc,
        \\{{"items":[
        \\  {{"role":"user","content":"first task"}},
        \\  {{"role":"assistant","content":"","tool_calls":[{{"id":"c0","type":"function","function":{{"name":"bash","arguments":"{{}}"}}}}]}},
        \\  {{"role":"tool","tool_call_id":"c0","content":"{s}"}},
        \\  {{"role":"user","content":"second task"}}
        \\]}}
    , .{pad});
    defer alloc.free(seed_json);
    const seed_path = try std.fs.path.join(alloc, &.{ sess_dir, "transcript.json" });
    defer alloc.free(seed_path);
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = seed_path, .data = seed_json });

    // The seeded transcript crosses the threshold. Request 1: the summary
    // call (SYSTEM prompt). Request 2: a bash call on the compacted
    // transcript. Request 3: final reply.
    const r1 = try textSse(alloc, "## Goal\nsummarized checkpoint body");
    defer alloc.free(r1);
    const r2 = try bashCallSse(alloc, "c1", "echo second-step-ok", "second step");
    defer alloc.free(r2);
    const r3 = try textSse(alloc, "compacted task done");
    defer alloc.free(r3);

    const script = try Script.start(alloc, io, &.{ r1, r2, r3 });
    defer script.stop();
    const base = try script.baseUrl(alloc);
    defer alloc.free(base);

    var fut = io.async(Script.serveAll, .{script});
    var child = try spawnAgent(io, home, "comp1", base, "");
    const term = try child.wait(io);
    fut.await(io);
    try std.testing.expectEqual(@as(u8, 0), term.exited);

    try std.testing.expectEqual(@as(usize, 3), script.requests.items.len);
    // Request 1 is the summary call: SYSTEM as system, conversation wrapper.
    const req1 = script.requests.items[0];
    try std.testing.expect(std.mem.indexOf(u8, req1, "context summarization assistant") != null);
    try std.testing.expect(std.mem.indexOf(u8, req1, "<conversation>") != null);
    try std.testing.expect(std.mem.indexOf(u8, req1, "## Goal") != null);
    try std.testing.expect(std.mem.indexOf(u8, req1, "\"tools\"") == null);
    // Request 2 carries the summary lead and not the old big output.
    const req2 = script.requests.items[1];
    try std.testing.expect(std.mem.indexOf(u8, req2, "compacted into the following summary") != null);
    try std.testing.expect(std.mem.indexOf(u8, req2, "summarized checkpoint body") != null);
    try std.testing.expect(std.mem.indexOf(u8, req2, pad) == null);

    // Journal records the compaction; the archive holds the original items.
    const jp = try std.fs.path.join(alloc, &.{ home, "sessions", "comp1", "log", "journal.jsonl" });
    defer alloc.free(jp);
    const journal = try readFile(alloc, io, jp);
    defer alloc.free(journal);
    try std.testing.expect(std.mem.indexOf(u8, journal, "\"kind\":\"compaction\"") != null);

    const log_dir = try std.fs.path.join(alloc, &.{ home, "sessions", "comp1", "log" });
    defer alloc.free(log_dir);
    var dir = try Io.Dir.cwd().openDir(io, log_dir, .{ .iterate = true });
    defer dir.close(io);
    var it = dir.iterate();
    var archived = false;
    while (try it.next(io)) |entry| {
        if (std.mem.startsWith(u8, entry.name, "compaction-")) {
            archived = true;
            const ap = try std.fs.path.join(alloc, &.{ log_dir, entry.name });
            defer alloc.free(ap);
            const archive = try readFile(alloc, io, ap);
            defer alloc.free(archive);
            try std.testing.expect(std.mem.indexOf(u8, archive, pad) != null);
        }
    }
    try std.testing.expect(archived);

    // The transcript keeps the summary lead and the final reply.
    const tp = try std.fs.path.join(alloc, &.{ home, "sessions", "comp1", "transcript.json" });
    defer alloc.free(tp);
    const transcript = try readFile(alloc, io, tp);
    defer alloc.free(transcript);
    try std.testing.expect(std.mem.indexOf(u8, transcript, "summarized checkpoint body") != null);
    try std.testing.expect(std.mem.indexOf(u8, transcript, "compacted task done") != null);
    try std.testing.expect(std.mem.indexOf(u8, transcript, pad) == null);
}

test "e2e compaction: default off never summarizes" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try tmp.dir.realPathFileAlloc(io, ".", alloc);
    defer alloc.free(home);

    const pad = try filler(alloc, 2000);
    defer alloc.free(pad);
    const cmd1 = try std.fmt.allocPrint(alloc, "echo {s}", .{pad});
    defer alloc.free(cmd1);

    const r1 = try bashCallSse(alloc, "c1", cmd1, "produce a large output");
    defer alloc.free(r1);
    const r2 = try textSse(alloc, "plain task done");
    defer alloc.free(r2);

    const script = try Script.start(alloc, io, &.{ r1, r2 });
    defer script.stop();
    const base = try script.baseUrl(alloc);
    defer alloc.free(base);

    var fut = io.async(Script.serveAll, .{script});
    var child = try spawnAgent(io, home, "comp-off", base, "do the big task");
    const term = try child.wait(io);
    fut.await(io);
    try std.testing.expectEqual(@as(u8, 0), term.exited);

    // Exactly two requests: no summary call, big output still in request 2.
    try std.testing.expectEqual(@as(usize, 2), script.requests.items.len);
    const req2 = script.requests.items[1];
    try std.testing.expect(std.mem.indexOf(u8, req2, pad) != null);
    try std.testing.expect(std.mem.indexOf(u8, req2, "context summarization assistant") == null);

    const jp = try std.fs.path.join(alloc, &.{ home, "sessions", "comp-off", "log", "journal.jsonl" });
    defer alloc.free(jp);
    const journal = try readFile(alloc, io, jp);
    defer alloc.free(journal);
    try std.testing.expect(std.mem.indexOf(u8, journal, "\"kind\":\"compaction\"") == null);
}

test "e2e compaction: overflow forces one compaction even when disabled" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try tmp.dir.realPathFileAlloc(io, ".", alloc);
    defer alloc.free(home);

    const pad = try filler(alloc, 2000);
    defer alloc.free(pad);

    // Pre-seed two tasks so a safe cut exists: task 1 + turn 1 (big output),
    // then task 2. Compaction is enabled with a huge threshold (never fires
    // proactively); only the overflow forces it. keep_recent_tokens=1 keeps
    // just the task-2 user message.
    const cfg_path = try std.fs.path.join(alloc, &.{ home, "config.json" });
    defer alloc.free(cfg_path);
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = cfg_path, .data =
        \\{"compaction":{"enabled":true,"threshold_tokens":1000000,"keep_recent_tokens":1}}
    });
    const sess_dir = try std.fs.path.join(alloc, &.{ home, "sessions", "comp-of" });
    defer alloc.free(sess_dir);
    try Io.Dir.cwd().createDirPath(io, sess_dir);
    const seed_json = try std.fmt.allocPrint(alloc,
        \\{{"items":[
        \\  {{"role":"user","content":"first task"}},
        \\  {{"role":"assistant","content":"","tool_calls":[{{"id":"c0","type":"function","function":{{"name":"bash","arguments":"{{}}"}}}}]}},
        \\  {{"role":"tool","tool_call_id":"c0","content":"{s}"}},
        \\  {{"role":"user","content":"second task"}}
        \\]}}
    , .{pad});
    defer alloc.free(seed_json);
    const seed_path = try std.fs.path.join(alloc, &.{ sess_dir, "transcript.json" });
    defer alloc.free(seed_path);
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = seed_path, .data = seed_json });

    // Request 1: rejected as context overflow. Request 2: the forced summary
    // call. Request 3: final reply after the retry.
    const r1 = try textSse(alloc, "unused"); // slot consumed by the rejection
    defer alloc.free(r1);
    const r2 = try textSse(alloc, "## Goal\nforced checkpoint body");
    defer alloc.free(r2);
    const r3 = try textSse(alloc, "overflow recovered done");
    defer alloc.free(r3);

    const script = try Script.start(alloc, io, &.{ r1, r2, r3 });
    defer script.stop();
    script.reject_at = 0;
    script.reject_body = "{\"error\":{\"code\":\"context_length_exceeded\",\"message\":\"maximum context length exceeded\"}}";
    const base = try script.baseUrl(alloc);
    defer alloc.free(base);

    var fut = io.async(Script.serveAll, .{script});
    var child = try spawnAgent(io, home, "comp-of", base, "");
    const term = try child.wait(io);
    fut.await(io);
    try std.testing.expectEqual(@as(u8, 0), term.exited);

    try std.testing.expectEqual(@as(usize, 3), script.requests.items.len);
    const req2 = script.requests.items[1];
    try std.testing.expect(std.mem.indexOf(u8, req2, "context summarization assistant") != null);
    const req3 = script.requests.items[2];
    try std.testing.expect(std.mem.indexOf(u8, req3, "forced checkpoint body") != null);
    try std.testing.expect(std.mem.indexOf(u8, req3, pad) == null);

    const jp = try std.fs.path.join(alloc, &.{ home, "sessions", "comp-of", "log", "journal.jsonl" });
    defer alloc.free(jp);
    const journal = try readFile(alloc, io, jp);
    defer alloc.free(journal);
    try std.testing.expect(std.mem.indexOf(u8, journal, "\"kind\":\"compaction\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, journal, "\"forced\":true") != null);
}
