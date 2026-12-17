//! M1 end-to-end acceptance against a scripted local chat-completions server.
//! Drives the real Agent loop (adopt → request → SSE → bash → append → status)
//! through four scenarios from PLAN.md's M1/M2 acceptance list:
//!   1. happy path: model calls bash, sees output, replies without a tool
//!   2. mid-turn edit: bash edits transcript.json; this turn's tail is kept
//!   3. broken edit: invalid JSON keeps the in-memory transcript + note
//!   4. API rejection of an unverified edit: restore last_good + note + retry
const std = @import("std");
const Io = std.Io;
const zighand = @import("zighand");
const agent_mod = zighand.agent;

const Script = struct {
    /// One SSE body per expected request, in order.
    responses: []const []const u8,
    /// Optional: rewrite transcript.json just before serving response N.
    /// edit_before=N lands after turn N's end-of-turn save (the between-turns
    /// window); the mid-turn window is exercised by a bash command editing the
    /// file while its tool call runs.
    edit_before: ?usize = null,
    edit_payload: []const u8 = "",
    /// Optional: rewrite transcript.json AFTER response N has been fully served
    /// and its connection closed. The client cannot send request N+1 until it
    /// has read response N to EOF, so this write deterministically precedes the
    /// next turn's adoption read — no fiber race (T66pimk).
    edit_after: ?usize = null,
    /// Set by serveOne when the edit_after hook fired; serveAll performs the
    /// write after serveOne returns (stream closed by its defer).
    pending_edit: bool = false,
    /// Optional: serve this HTTP error body instead of responses[at] once.
    reject_at: ?usize = null,
    reject_body: []const u8 = "",

    served: usize = 0,
    requests: std.ArrayList([]const u8) = .empty,
    alloc: std.mem.Allocator,
    io: Io,
    server: Io.net.Server,
    session_root: []const u8,

    fn start(alloc: std.mem.Allocator, io: Io, responses: []const []const u8, session_root: []const u8) !*Script {
        const self = try alloc.create(Script);
        errdefer alloc.destroy(self);
        const addr = try Io.net.IpAddress.parseIp4("127.0.0.1", 0);
        self.* = .{
            .responses = responses,
            .alloc = alloc,
            .io = io,
            .server = try addr.listen(io, .{ .reuse_address = true }),
            .session_root = session_root,
        };
        return self;
    }

    fn baseUrl(self: *const Script, alloc: std.mem.Allocator) ![]const u8 {
        return std.fmt.allocPrint(alloc, "http://127.0.0.1:{d}/v1", .{self.server.socket.address.getPort()});
    }

    fn serveAll(self: *Script) void {
        while (self.served < self.responses.len) {
            self.serveOne() catch return;
            // The response is fully served and its connection closed here; the
            // client's next adoption read cannot happen before this write.
            if (self.pending_edit) {
                self.pending_edit = false;
                const tp = std.fs.path.join(self.alloc, &.{ self.session_root, "transcript.json" }) catch return;
                defer self.alloc.free(tp);
                Io.Dir.cwd().writeFile(self.io, .{ .sub_path = tp, .data = self.edit_payload }) catch return;
            }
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

        if (self.edit_before != null and self.edit_before.? == at) {
            const tp = try std.fs.path.join(self.alloc, &.{ self.session_root, "transcript.json" });
            defer self.alloc.free(tp);
            try Io.Dir.cwd().writeFile(self.io, .{ .sub_path = tp, .data = self.edit_payload });
        }
        if (self.edit_after != null and self.edit_after.? == at) {
            self.pending_edit = true;
        }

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

fn runScenario(
    alloc: std.mem.Allocator,
    io: Io,
    home: []const u8,
    id: []const u8,
    workdir: []const u8,
    responses: []const []const u8,
    configure: ?*const fn (*Script) void,
) !struct { outcome: agent_mod.Outcome, script: *Script, ag: agent_mod.Agent } {
    const session_root = try std.fs.path.join(alloc, &.{ home, "sessions", id });
    defer alloc.free(session_root);
    const script = try Script.start(alloc, io, responses, session_root);
    if (configure) |f| f(script);
    const base = try script.baseUrl(alloc);
    defer alloc.free(base);

    var env = std.process.Environ.Map.init(alloc);
    defer env.deinit();

    const cfg: agent_mod.Config = .{
        .model = "mock-model",
        .api_base = base,
        .workdir = workdir,
        .bash_timeout_s = 10,
        .max_turns = 10,
    };
    var ag = try agent_mod.Agent.start(io, alloc, home, id, cfg, &env);
    errdefer ag.deinit();
    try ag.seedTask("do the task");

    var fut = io.async(Script.serveAll, .{script});
    const outcome = try ag.run();
    fut.await(io);
    return .{ .outcome = outcome, .script = script, .ag = ag };
}

fn readJson(alloc: std.mem.Allocator, io: Io, path: []const u8) !std.json.Parsed(std.json.Value) {
    const bytes = try Io.Dir.cwd().readFileAlloc(io, path, alloc, .unlimited);
    defer alloc.free(bytes);
    return std.json.parseFromSlice(std.json.Value, alloc, bytes, .{});
}

test "e2e happy path: bash call, result, final reply; trace outside tree; status line appended" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try tmp.dir.realPathFileAlloc(io, ".", alloc);
    defer alloc.free(home);

    const r1 =
        "data: {\"choices\":[{\"delta\":{\"role\":\"assistant\",\"tool_calls\":[{\"index\":0,\"id\":\"c1\",\"type\":\"function\",\"function\":{\"name\":\"bash\",\"arguments\":\"{\\\"command\\\":\\\"echo hi-from-bash\\\",\\\"description\\\":\\\"print a marker\\\"}\"}}]},\"finish_reason\":\"tool_calls\"}]}\n\n" ++
        "data: {\"choices\":[],\"usage\":{\"prompt_tokens\":100,\"completion_tokens\":20}}\n\n" ++
        "data: [DONE]\n\n";
    const r2 =
        "data: {\"choices\":[{\"delta\":{\"content\":\"All done: marker printed.\"},\"finish_reason\":\"stop\"}]}\n\n" ++
        "data: {\"choices\":[],\"usage\":{\"prompt_tokens\":180,\"completion_tokens\":10}}\n\n" ++
        "data: [DONE]\n\n";

    var res = try runScenario(alloc, io, home, "happy", home, &.{ r1, r2 }, null);
    defer res.script.stop();
    defer res.ag.deinit();
    defer alloc.free(res.outcome.summary);

    try std.testing.expectEqual(agent_mod.Outcome.Status.done, res.outcome.status);
    try std.testing.expectEqualStrings("All done: marker printed.", res.outcome.summary);
    try std.testing.expectEqual(@as(usize, 2), res.script.requests.items.len);

    // Second request must carry the tool result with the bash output.
    const req2 = res.script.requests.items[1];
    try std.testing.expect(std.mem.indexOf(u8, req2, "hi-from-bash") != null);
    try std.testing.expect(std.mem.indexOf(u8, req2, "[exit 0") != null);
    // And the accounting line.
    try std.testing.expect(std.mem.indexOf(u8, req2, "[harness] turn 1") != null);

    // Trace lives outside the session tree and holds the full request bodies.
    const trace_path = try std.fs.path.join(alloc, &.{ res.ag.s.trace_dir, "requests.jsonl" });
    defer alloc.free(trace_path);
    const trace = try Io.Dir.cwd().readFileAlloc(io, trace_path, alloc, .unlimited);
    defer alloc.free(trace);
    try std.testing.expect(!std.mem.startsWith(u8, res.ag.s.trace_dir, res.ag.s.root));
    try std.testing.expect(std.mem.indexOf(u8, trace, "\"kind\":\"request\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, trace, "do the task") != null);

    // Session tree grep: no request bodies inside transcript/journal.
    const jp = try std.fs.path.join(alloc, &.{ res.ag.s.root, "log", "journal.jsonl" });
    defer alloc.free(jp);
    const journal = try Io.Dir.cwd().readFileAlloc(io, jp, alloc, .unlimited);
    defer alloc.free(journal);
    try std.testing.expect(std.mem.indexOf(u8, journal, "\"kind\":\"tool_call\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, journal, "\"kind\":\"model_call\"") != null);

    // Full bash output on disk under log/tool-outputs/.
    const outp = try std.fs.path.join(alloc, &.{ res.ag.s.root, "log", "tool-outputs", "t001_c1.txt" });
    defer alloc.free(outp);
    const full = try Io.Dir.cwd().readFileAlloc(io, outp, alloc, .unlimited);
    defer alloc.free(full);
    try std.testing.expect(std.mem.indexOf(u8, full, "$ echo hi-from-bash") != null);
    try std.testing.expect(std.mem.indexOf(u8, full, "hi-from-bash\n") != null);

    // meter.json accounting.
    const mp = try std.fs.path.join(alloc, &.{ res.ag.s.root, "meter.json" });
    defer alloc.free(mp);
    var meter = try readJson(alloc, io, mp);
    defer meter.deinit();
    try std.testing.expectEqual(@as(i64, 280), meter.value.object.get("input_tokens").?.integer);
    try std.testing.expectEqual(@as(i64, 30), meter.value.object.get("output_tokens").?.integer);
}

test "e2e mid-turn edit keeps this turn's tail" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try tmp.dir.realPathFileAlloc(io, ".", alloc);
    defer alloc.free(home);

    // The model's own bash command rewrites transcript.json to a shorter history
    // while its tool call is running: the true mid-turn window. The assistant
    // item and tool result of this turn must still be appended after the edit.
    const tp = try std.fs.path.join(alloc, &.{ home, "sessions", "midturn", "transcript.json" });
    defer alloc.free(tp);
    const cmd = try std.fmt.allocPrint(alloc, "printf '%s' '{{\"items\":[{{\"role\":\"user\",\"content\":\"edited-short\"}}]}}' > \"{s}\" && echo edited", .{tp});
    defer alloc.free(cmd);
    // arguments is itself a JSON string: {"command":...,"description":...}
    var args_obj: std.json.ObjectMap = .empty;
    defer args_obj.deinit(alloc);
    try args_obj.put(alloc, "command", .{ .string = cmd });
    try args_obj.put(alloc, "description", .{ .string = "rewrite the transcript" });
    const args_json = try std.json.Stringify.valueAlloc(alloc, std.json.Value{ .object = args_obj }, .{});
    defer alloc.free(args_json);
    // ...and that string is embedded (escaped) as the SSE "arguments" value.
    const args_escaped = try std.json.Stringify.valueAlloc(alloc, std.json.Value{ .string = args_json }, .{});
    defer alloc.free(args_escaped);
    const r1 = try std.fmt.allocPrint(alloc,
        "data: {{\"choices\":[{{\"delta\":{{\"tool_calls\":[{{\"index\":0,\"id\":\"c1\",\"type\":\"function\",\"function\":{{\"name\":\"bash\",\"arguments\":{s}}}}}]}},\"finish_reason\":\"tool_calls\"}}]}}\n\n" ++
            "data: [DONE]\n\n",
        .{args_escaped});
    defer alloc.free(r1);
    const r2 =
        "data: {\"choices\":[{\"delta\":{\"content\":\"finished after edit\"},\"finish_reason\":\"stop\"}]}\n\n" ++
        "data: [DONE]\n\n";

    var res = try runScenario(alloc, io, home, "midturn", home, &.{ r1, r2 }, null);
    defer res.script.stop();
    defer res.ag.deinit();
    defer alloc.free(res.outcome.summary);

    try std.testing.expectEqual(agent_mod.Outcome.Status.done, res.outcome.status);
    const req2 = res.script.requests.items[1];
    // Edited history present, original task gone, but this turn's assistant+tool tail kept.
    try std.testing.expect(std.mem.indexOf(u8, req2, "edited-short") != null);
    try std.testing.expect(std.mem.indexOf(u8, req2, "do the task") == null);
    try std.testing.expect(std.mem.indexOf(u8, req2, "edited\\n[exit 0") != null); // tool result tail
    try std.testing.expect(std.mem.indexOf(u8, req2, "loaded your edited transcript.json") != null);
}

test "e2e broken edit keeps in-memory transcript and notes the failure" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try tmp.dir.realPathFileAlloc(io, ".", alloc);
    defer alloc.free(home);

    // The model's own bash command corrupts transcript.json while its tool
    // call runs: the true mid-turn window, deterministic like the mid-turn
    // scenario (T66pimk — a server-fiber write races the adoption read).
    // The mid-turn adoption keeps the in-memory transcript and notes the
    // failure; the end-of-turn save overwrites the broken file (FreeHand
    // semantic: no rollback, the next save writes the in-memory version).
    const tp = try std.fs.path.join(alloc, &.{ home, "sessions", "broken", "transcript.json" });
    defer alloc.free(tp);
    const cmd = try std.fmt.allocPrint(alloc, "printf '%s' '{{broken json' > \"{s}\" && echo ok", .{tp});
    defer alloc.free(cmd);
    var args_obj: std.json.ObjectMap = .empty;
    defer args_obj.deinit(alloc);
    try args_obj.put(alloc, "command", .{ .string = cmd });
    try args_obj.put(alloc, "description", .{ .string = "do work" });
    const args_json = try std.json.Stringify.valueAlloc(alloc, std.json.Value{ .object = args_obj }, .{});
    defer alloc.free(args_json);
    const args_escaped = try std.json.Stringify.valueAlloc(alloc, std.json.Value{ .string = args_json }, .{});
    defer alloc.free(args_escaped);
    const r1 = try std.fmt.allocPrint(alloc,
        "data: {{\"choices\":[{{\"delta\":{{\"tool_calls\":[{{\"index\":0,\"id\":\"c1\",\"type\":\"function\",\"function\":{{\"name\":\"bash\",\"arguments\":{s}}}}}]}},\"finish_reason\":\"tool_calls\"}}]}}\n\n" ++
            "data: [DONE]\n\n",
        .{args_escaped});
    defer alloc.free(r1);
    const r2 =
        "data: {\"choices\":[{\"delta\":{\"content\":\"done despite broken file\"},\"finish_reason\":\"stop\"}]}\n\n" ++
        "data: [DONE]\n\n";

    var res = try runScenario(alloc, io, home, "broken", home, &.{ r1, r2 }, null);
    defer res.script.stop();
    defer res.ag.deinit();
    defer alloc.free(res.outcome.summary);

    try std.testing.expectEqual(agent_mod.Outcome.Status.done, res.outcome.status);
    try std.testing.expectEqual(@as(usize, 2), res.script.requests.items.len);
    // Request 2 carries the in-memory transcript (original task + turn-1 tail)
    // plus the load-failure note; the broken file was NOT rolled back by the
    // harness (the end-of-turn save overwrote it with the in-memory version).
    const req2 = res.script.requests.items[1];
    try std.testing.expect(std.mem.indexOf(u8, req2, "do the task") != null);
    try std.testing.expect(std.mem.indexOf(u8, req2, "ok\\n[exit 0") != null);
    try std.testing.expect(std.mem.indexOf(u8, req2, "could not be loaded") != null);
}

test "e2e API rejection of unverified edit restores last_good and retries" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try tmp.dir.realPathFileAlloc(io, ".", alloc);
    defer alloc.free(home);

    // Turn 1: the model's own bash command writes an orphan tool item into
    // transcript.json while its tool call runs (deterministic mid-turn window,
    // T66pimk). The mid-turn adoption loads it (edited_pending, tail kept);
    // the API rejects request 2, we revert to last_good and retry as request 3.
    const tp = try std.fs.path.join(alloc, &.{ home, "sessions", "reject", "transcript.json" });
    defer alloc.free(tp);
    const cmd = try std.fmt.allocPrint(alloc, "printf '%s' '{{\"items\":[{{\"role\":\"tool\",\"tool_call_id\":\"orphan\",\"content\":\"no matching call\"}}]}}' > \"{s}\" && echo step1", .{tp});
    defer alloc.free(cmd);
    var args_obj: std.json.ObjectMap = .empty;
    defer args_obj.deinit(alloc);
    try args_obj.put(alloc, "command", .{ .string = cmd });
    try args_obj.put(alloc, "description", .{ .string = "first step" });
    const args_json = try std.json.Stringify.valueAlloc(alloc, std.json.Value{ .object = args_obj }, .{});
    defer alloc.free(args_json);
    const args_escaped = try std.json.Stringify.valueAlloc(alloc, std.json.Value{ .string = args_json }, .{});
    defer alloc.free(args_escaped);
    const r1 = try std.fmt.allocPrint(alloc,
        "data: {{\"choices\":[{{\"delta\":{{\"tool_calls\":[{{\"index\":0,\"id\":\"c1\",\"type\":\"function\",\"function\":{{\"name\":\"bash\",\"arguments\":{s}}}}}]}},\"finish_reason\":\"tool_calls\"}}]}}\n\n" ++
            "data: [DONE]\n\n",
        .{args_escaped});
    defer alloc.free(r1);
    // Request 3 succeeds after the revert.
    const r3 =
        "data: {\"choices\":[{\"delta\":{\"content\":\"recovered after revert\"},\"finish_reason\":\"stop\"}]}\n\n" ++
        "data: [DONE]\n\n";

    const Cfg = struct {
        fn apply(s: *Script) void {
            s.reject_at = 1;
            s.reject_body = "{\"error\":{\"message\":\"messages[1].content: invalid tool history\",\"type\":\"invalid_request_error\"}}";
        }
    };

    var res = try runScenario(alloc, io, home, "reject", home, &.{ r1, "", r3 }, Cfg.apply);
    defer res.script.stop();
    defer res.ag.deinit();
    defer alloc.free(res.outcome.summary);

    try std.testing.expectEqual(agent_mod.Outcome.Status.done, res.outcome.status);
    try std.testing.expectEqualStrings("recovered after revert", res.outcome.summary);
    try std.testing.expectEqual(@as(usize, 3), res.script.requests.items.len);

    // Request 3 must be the restored last-good history (original task present,
    // orphan tool item gone) plus the rejection note.
    const req3 = res.script.requests.items[2];
    try std.testing.expect(std.mem.indexOf(u8, req3, "do the task") != null);
    try std.testing.expect(std.mem.indexOf(u8, req3, "no matching call") == null);
    try std.testing.expect(std.mem.indexOf(u8, req3, "the API rejected your edited transcript") != null);
    try std.testing.expect(std.mem.indexOf(u8, req3, "last accepted transcript was restored") != null);

    // Journal records the revert.
    const jp = try std.fs.path.join(alloc, &.{ res.ag.s.root, "log", "journal.jsonl" });
    defer alloc.free(jp);
    const journal = try Io.Dir.cwd().readFileAlloc(io, jp, alloc, .unlimited);
    defer alloc.free(journal);
    try std.testing.expect(std.mem.indexOf(u8, journal, "transcript_revert") != null);
}
