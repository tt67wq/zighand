//! M1 agent loop: adopt edits, assemble the request, call the model, run bash,
//! append results and the accounting line. Semantics follow FreeHand agent.py
//! @ f0e2395 (PLAN.md rev2): trace lives outside the session tree; only an API
//! rejection rolls back to .state/transcript.last_good.json; a local parse
//! failure keeps the in-memory transcript; mid-turn edits keep this turn's tail.
const std = @import("std");
const Io = std.Io;
const session = @import("session.zig");
const provider = @import("provider.zig");
const bash = @import("bash.zig");
const zhhttp = @import("http.zig");
const loop = @import("loop.zig");
const hooks = @import("hooks.zig");
const compaction = @import("compaction.zig");
const imagefiles = @import("imagefiles.zig");
const snapshots = @import("snapshots.zig");
const anthropic = @import("anthropic.zig");
const responses = @import("responses.zig");
const context = @import("context.zig");

const Allocator = std.mem.Allocator;

pub const Config = struct {
    model: []const u8,
    api_base: []const u8,
    api_key_env: []const u8 = "OPENAI_API_KEY",
    workdir: []const u8,
    bash_timeout_s: u32 = 120,
    tool_output_max_chars: usize = 40000,
    max_turns: u32 = 1000,
    /// Model context window for the compaction threshold; null = fixed only.
    context_window: ?u64 = null,
    /// Wire protocol; the transcript stays chat-shaped regardless.
    protocol: zhhttp.Protocol = .chat,
};

pub const Outcome = struct {
    status: Status,
    /// Final reply text or a stop reason. Owned by the Agent allocator.
    summary: []const u8,

    pub const Status = enum { done, error_, stopped_max_turns, context_full, interrupted };
};

pub const Agent = struct {
    io: Io,
    alloc: Allocator,
    cfg: Config,
    s: session.Session,
    prompt: []const u8,
    /// <home>: human-side config.json (hooks) lives here; never the repository.
    home: []const u8,
    /// Session id, passed to hook events as "session".
    id: []const u8,
    api_key: ?[]const u8,

    items: std.json.Array,
    /// sha256 of transcript.json as we last wrote it (or last saw it).
    transcript_sha: [64]u8 = @splat('0'),
    /// Items count at the last save; anything beyond is this turn's tail.
    saved_len: usize = 0,
    edited_pending: bool = false,
    notes: std.ArrayList([]const u8) = .empty,

    turn: u32 = 0,
    input_tokens: u64 = 0,
    output_tokens: u64 = 0,
    cached_tokens: u64 = 0,
    cost_usd: f64 = 0,
    cost_known: bool = true,
    last_context_tokens: u64 = 0,
    t0: Io.Timestamp,
    /// Set by the SIGINT handler (main installs it); run() checks it at turn
    /// boundaries and between tool calls, then tidies via interrupted().
    cancel_requested: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
    /// One forced overflow compaction per run (FreeHand overflow_compacted).
    overflow_compacted: bool = false,
    /// Human-side compaction settings, loaded once from <home>/config.json.
    compaction_settings: compaction.Settings = .{},
    /// Per-turn workdir snapshots for --undo; null when unavailable.
    snaps: ?snapshots.Snapshots = null,
    /// This run's checkpoint commit; finish() records the turn end on it.
    snap_commit: ?[]const u8 = null,
    /// Whether project AGENTS.md may load (trust decided once at start).
    project_instructions: bool = false,

    pub fn start(io: Io, alloc: Allocator, home: []const u8, id: []const u8, cfg: Config, environ: *const std.process.Environ.Map) !Agent {
        var s = try session.Session.open(io, alloc, home, id);
        errdefer s.deinit(alloc);

        // Trust decided once at start: only an explicit trusted record loads
        // project AGENTS.md; undecided is treated as untrusted (safe default).
        const project_instructions = context.trust(io, alloc, home, cfg.workdir) == .trusted;

        // config.json is the session boundary record; write what we run with.
        const cfg_json = try std.fmt.allocPrint(alloc,
            \\{{"model":"{s}","api_base":"{s}","workdir":"{s}","bash_timeout_s":{d},"project_instructions":{}}}
            \\
        , .{ cfg.model, cfg.api_base, cfg.workdir, cfg.bash_timeout_s, project_instructions });
        defer alloc.free(cfg_json);
        const cfg_path = try std.fs.path.join(alloc, &.{ s.root, "config.json" });
        defer alloc.free(cfg_path);
        try Io.Dir.cwd().writeFile(io, .{ .sub_path = cfg_path, .data = cfg_json });

        // Prompt: vendored FreeHand prompt.md with the real transcript path.
        const tp = try std.fs.path.join(alloc, &.{ s.root, "transcript.json" });
        defer alloc.free(tp);
        const raw_prompt = @embedFile("prompt.md");
        const prompt = try replaceAll(alloc, raw_prompt, "{transcript_path}", tp);
        errdefer alloc.free(prompt);
        const prompt2 = try replaceAll(alloc, prompt, "{image_part}", "an image_url part");
        alloc.free(prompt);

        const api_key = environ.get(cfg.api_key_env);

        var self: Agent = .{
            .io = io,
            .alloc = alloc,
            .cfg = cfg,
            .s = s,
            .prompt = prompt2,
            .api_key = if (api_key) |k| if (k.len > 0) k else null else null,
            .items = std.json.Array.init(alloc),
            .t0 = Io.Clock.real.now(io),
            .home = home,
            .id = try alloc.dupe(u8, id),
            .compaction_settings = compaction.settings(io, alloc, home),
            .project_instructions = project_instructions,
        };
        errdefer self.items.deinit();
        // Per-turn workdir snapshots; unavailable git or a disabled folder just
        // leaves snaps null and the run proceeds without undo.
        self.snaps = snapshots.Snapshots.init(io, alloc, home, s.root, id, cfg.workdir) catch null;

        // Resume: load transcript.json; on parse failure fall back to last_good.
        var loaded = session.Transcript.load(io, alloc, tp) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => blk: {
                const gp = try std.fs.path.join(alloc, &.{ s.state_dir, "transcript.last_good.json" });
                defer alloc.free(gp);
                break :blk try session.Transcript.load(io, alloc, gp);
            },
        };
        defer loaded.deinit();
        if (loaded.value == .object) {
            if (loaded.value.object.get("items")) |items| {
                if (items == .array) {
                    for (items.array.items) |it| try self.items.append(try cloneValue(alloc, it));
                }
            }
        }
        self.saved_len = self.items.items.len;
        try self.refreshSha();
        // Freeze local image references loaded from a resumed transcript.
        try self.captureImages();

        // A crash mid-turn can leave calls without results; repair before sending.
        var items_view = self.itemsValue();
        const repaired = try loop.pairCalls(alloc, &items_view, "[harness] this tool call has no result: the agent process stopped before it returned");
        self.items = items_view.array;
        if (repaired > 0) {
            try self.addNote("[harness] {d} tool call(s) had no result because the agent process stopped before they returned; each got an error result. Re-run them if still needed.", .{repaired});
            try self.journal("tool_result_repair", "{{\"added\":{d}}}", .{repaired});
            try self.save(false);
        }
        return self;
    }

    pub fn deinit(self: *Agent) void {
        if (self.snap_commit) |c| self.alloc.free(c);
        if (self.snaps) |*sn| sn.deinit(self.alloc);
        for (self.items.items) |*it| freeValue(self.alloc, it);
        self.items.deinit();
        for (self.notes.items) |n| self.alloc.free(n);
        self.notes.deinit(self.alloc);
        self.alloc.free(self.id);
        self.alloc.free(self.prompt);
        self.s.deinit(self.alloc);
        self.* = undefined;
    }

    fn itemsValue(self: *Agent) std.json.Value {
        return .{ .array = self.items };
    }

    /// Freeze local image references in user content arrays into
    /// content-addressed snapshots (FreeHand imagefiles.capture). Runs after
    /// seeding and after adopting edits; the transcript never stores base64.
    fn captureImages(self: *Agent) !void {
        var captured = try imagefiles.capture(self.io, self.alloc, self.itemsValue(), self.cfg.workdir, self.home, imagefiles.MAX_BYTES);
        defer freeValue(self.alloc, &captured);
        if (captured != .array) return;
        // Only swap when something actually changed (compare serialized form).
        const before_json = try std.json.Stringify.valueAlloc(self.alloc, self.itemsValue(), .{});
        defer self.alloc.free(before_json);
        const after_json = try std.json.Stringify.valueAlloc(self.alloc, captured, .{});
        defer self.alloc.free(after_json);
        if (std.mem.eql(u8, before_json, after_json)) return;
        for (self.items.items) |*it| freeValue(self.alloc, it);
        self.items.deinit();
        self.items = captured.array;
        captured = .null; // ownership moved; the defer must not free it
    }

    /// Seed a fresh session with the task text as the first user message.
    /// The environment/instructions context block is prepended once; a resumed
    /// session (items non-empty) never re-injects it.
    pub fn seedTask(self: *Agent, task: []const u8) !void {
        if (self.items.items.len != 0) return;
        const ctx = try context.contextBlock(self.io, self.alloc, self.home, self.cfg.workdir, self.project_instructions, 40000);
        defer self.alloc.free(ctx);
        const content = try std.mem.concat(self.alloc, u8, &.{ ctx, task });
        defer self.alloc.free(content);
        var msg: std.json.ObjectMap = .empty;
        errdefer msg.deinit(self.alloc);
        try msg.put(self.alloc, try self.alloc.dupe(u8, "role"), .{ .string = try self.alloc.dupe(u8, "user") });
        try msg.put(self.alloc, try self.alloc.dupe(u8, "content"), .{ .string = try self.alloc.dupe(u8, content) });
        try self.items.append(.{ .object = msg });
        try self.captureImages();
        try self.save(true);
    }

    /// Interactive submission (FreeHand runtime/agent.py submit @ f0e2395):
    /// append the person's message as a NEW user item — always, even on a
    /// non-empty transcript — clear a leftover cancel flag, reset the per-run
    /// overflow allowance, journal, save, then run one turn. seedTask stays the
    /// first-message seeder; this is what the TUI submits through.
    pub fn submit(self: *Agent, text: []const u8) !Outcome {
        var msg: std.json.ObjectMap = .empty;
        errdefer msg.deinit(self.alloc);
        try msg.put(self.alloc, try self.alloc.dupe(u8, "role"), .{ .string = try self.alloc.dupe(u8, "user") });
        try msg.put(self.alloc, try self.alloc.dupe(u8, "content"), .{ .string = try self.alloc.dupe(u8, text) });
        try self.items.append(.{ .object = msg });
        self.cancel_requested.store(false, .release);
        self.overflow_compacted = false;
        try self.journal("user", "{{\"text\":{f}}}", .{std.json.fmt(text, .{})});
        try self.captureImages();
        try self.save(true);
        return self.run();
    }

    /// The headless run: work until the model replies without a tool call.
    pub fn run(self: *Agent) !Outcome {
        // Checkpoint the workdir before the first model call; record the turn
        // end when the run stops so --undo only claims this run's edits.
        if (self.snaps) |*sn| {
            if (self.snap_commit == null) {
                self.snap_commit = try sn.checkpoint(self.firstTaskLabel());
                if (self.snap_commit) |c| try self.journal("snapshot_checkpoint", "{{\"commit\":{f}}}", .{std.json.fmt(c, .{})});
            }
        }
        const outcome = try self.runLoop();
        if (self.snaps) |*sn| {
            if (self.snap_commit) |c| {
                sn.finish(c) catch {};
                try self.journal("snapshot_finish", "{{\"commit\":{f}}}", .{std.json.fmt(c, .{})});
            }
        }
        return outcome;
    }

    /// The first user message text, cut short, as the checkpoint label.
    fn firstTaskLabel(self: *Agent) []const u8 {
        for (self.items.items) |it| {
            if (it != .object) continue;
            const role = it.object.get("role") orelse continue;
            if (role != .string or !std.mem.eql(u8, role.string, "user")) continue;
            const content = it.object.get("content") orelse continue;
            if (content == .string) return content.string[0..@min(content.string.len, 200)];
            break;
        }
        return "task";
    }

    fn runLoop(self: *Agent) !Outcome {
        var empty_replies: u32 = 0;
        while (true) {
            if (self.cancel_requested.load(.acquire)) return self.interrupted();
            if (self.turn >= self.cfg.max_turns) {
                return .{ .status = .stopped_max_turns, .summary = try self.alloc.dupe(u8, "max_turns reached") };
            }
            try self.adoptEdits("before the call");
            try self.flushNotes();
            // Rolling summary before the request when the estimate crosses the
            // threshold (FreeHand agent loop; one forced overflow retry below).
            if (!self.overflow_compacted) _ = try self.compactContext(false);
            self.turn += 1;

            // Expand frozen image refs to data URLs for this request only;
            // the transcript keeps the compact PREFIX+digest references.
            var expanded = try imagefiles.outgoing(self.io, self.alloc, self.itemsValue(), self.home);
            defer freeValue(self.alloc, &expanded);
            const body = switch (self.cfg.protocol) {
                .chat => try loop.requestBody(self.alloc, self.cfg.model, self.prompt, expanded),
                .anthropic => try anthropic.requestBody(self.alloc, self.cfg.model, self.prompt, expanded),
                .responses => try responses.requestBody(self.alloc, self.cfg.model, self.prompt, expanded),
            };
            defer {
                var b = body;
                freeValue(self.alloc, &b);
            }
            const body_json = try std.json.Stringify.valueAlloc(self.alloc, body, .{});
            defer self.alloc.free(body_json);

            try self.traceRequest(body_json);
            const reply = self.callWithRetries(body_json) catch |err| {
                if (self.cancel_requested.load(.acquire)) return self.interrupted();
                return .{ .status = .error_, .summary = try std.fmt.allocPrint(self.alloc, "model call failed: {s}", .{@errorName(err)}) };
            };
            switch (reply) {
                .failed => |e| {
                    if (self.cancel_requested.load(.acquire)) return self.interrupted();
                    return .{ .status = .error_, .summary = try std.fmt.allocPrint(self.alloc, "model call failed: {s}", .{@errorName(e)}) };
                },
                .api_error => |e| {
                    defer self.alloc.free(e.body);
                    try self.traceResponse(false, e.status, e.body);
                    // Only an API rejection of an unverified edit rolls back.
                    if (self.edited_pending and loop.rejectsTranscriptEdit(e.status, e.body)) {
                        try self.revertToLastGood(e.status, e.body);
                        continue;
                    }
                    if (e.status == 400 and try self.repairPairsIfUnpaired(e.body)) continue;
                    if (compaction.overflow(e.status, e.body)) {
                        if (!self.overflow_compacted and try self.compactContext(true)) {
                            self.overflow_compacted = true;
                            continue;
                        }
                        return .{ .status = .context_full, .summary = try self.alloc.dupe(u8, "the context no longer fits the model's window") };
                    }
                    return .{ .status = .error_, .summary = try std.fmt.allocPrint(self.alloc, "HTTP {d}: {s}", .{ e.status, e.body[0..@min(e.body.len, 1500)] }) };
                },
                .ok => |r| {
                    var resp = r;
                    defer zhhttp.freeReply(self.alloc, &resp);
                    self.edited_pending = false; // the API accepted what we sent
                    try self.account(&resp);
                    try self.traceResponse(true, 200, null);

                    const assistant = try loop.assistantItem(self.alloc, .{ .content = resp.content, .tool_calls = resp.tool_calls });
                    const reply_text = resp.content orelse "";
                    if (resp.tool_calls.len == 0 and std.mem.trim(u8, reply_text, " \t\r\n").len == 0) {
                        var discarded = assistant;
                        freeValue(self.alloc, &discarded);
                        empty_replies += 1;
                        if (empty_replies >= 3) {
                            return .{ .status = .error_, .summary = try self.alloc.dupe(u8, "the model returned no assistant text or tool calls in 3 consecutive responses") };
                        }
                        try self.sleepMs(200);
                        continue;
                    }
                    empty_replies = 0;
                    try self.items.append(assistant);
                    if (reply_text.len > 0) try self.journal("assistant", "{{\"chars\":{d}}}", .{reply_text.len});

                    for (resp.tool_calls, 1..) |call, k| {
                        if (self.cancel_requested.load(.acquire)) return self.interrupted();
                        const result = try self.runTool(call, k);
                        defer self.alloc.free(result);
                        const item = try loop.toolResultItem(self.alloc, call.id, result);
                        try self.items.append(item);
                    }
                    if (self.cancel_requested.load(.acquire)) return self.interrupted();

                    try self.adoptEdits("mid-turn");
                    try self.flushNotes();
                    try self.appendStatusLine();
                    try self.save(!self.edited_pending);

                    if (resp.tool_calls.len == 0) {
                        return .{ .status = .done, .summary = try self.alloc.dupe(u8, reply_text) };
                    }
                },
            }
        }
    }

    // ---- interruption ---------------------------------------------------------

    /// FreeHand interrupted(): close every open call with the interrupted text,
    /// note the interruption, journal it, save. The session stays resumable.
    fn interrupted(self: *Agent) !Outcome {
        var items_view = self.itemsValue();
        _ = try loop.pairCalls(self.alloc, &items_view, "[interrupted by the user before this finished]");
        self.items = items_view.array;
        try self.addNote("[harness] the user interrupted your previous turn.", .{});
        try self.flushNotes();
        try self.journal("interrupt", "{{\"turn\":{d}}}", .{self.turn});
        self.cancel_requested.store(false, .release);
        try self.save(true);
        return .{ .status = .interrupted, .summary = try self.alloc.dupe(u8, "interrupted by the user") };
    }

    // ---- model call with bounded retries ------------------------------------

    fn callWithRetries(self: *Agent, body_json: []const u8) !zhhttp.Result {
        var attempt: u32 = 0;
        const limit: u32 = 4;
        while (true) {
            const r = zhhttp.call(self.io, self.alloc, .{ .api_base = self.cfg.api_base, .api_key = self.api_key, .protocol = self.cfg.protocol }, body_json);
            switch (r) {
                .ok => return r,
                .api_error => |e| {
                    // 429/5xx may be transient; everything else is the caller's to handle.
                    if ((e.status == 429 or e.status >= 500) and attempt < limit) {
                        self.alloc.free(e.body);
                        try self.backoff(attempt);
                        attempt += 1;
                        continue;
                    }
                    return r;
                },
                .failed => |e| {
                    if (e == error.InvalidResponse or attempt >= limit) return r;
                    try self.backoff(attempt);
                    attempt += 1;
                },
            }
        }
    }

    fn backoff(self: *Agent, attempt: u32) !void {
        const ms: u64 = 200 * (@as(u64, 1) << @intCast(@min(attempt, 5)));
        try self.sleepMs(ms);
    }

    fn sleepMs(self: *Agent, ms: u64) !void {
        try self.io.sleep(.{ .nanoseconds = @intCast(ms * std.time.ns_per_ms) }, .awake);
    }

    // ---- tools ---------------------------------------------------------------

    fn runTool(self: *Agent, call: provider.ToolCall, k: usize) ![]const u8 {
        if (!std.mem.eql(u8, call.name, "bash")) {
            return std.fmt.allocPrint(self.alloc, "unknown tool {s}", .{call.name});
        }
        var args = std.json.parseFromSlice(std.json.Value, self.alloc, if (call.arguments.len > 0) call.arguments else "{}", .{}) catch {
            return std.fmt.allocPrint(self.alloc, "bash: arguments are not valid JSON; nothing was run", .{});
        };
        defer args.deinit();
        if (try loop.invalidArguments(self.alloc, call.name, args.value)) |why| return why;

        const obj = args.value.object;
        const command = obj.get("command").?.string;
        var timeout: u32 = self.cfg.bash_timeout_s;
        if (obj.get("timeout_s")) |t| {
            timeout = switch (t) {
                .integer => |n| if (n >= 1 and n <= 86400) @intCast(n) else {
                    return std.fmt.allocPrint(self.alloc, "bash: timeout_s must be between 1 and 86400 seconds, got {d}; the command was not run", .{n});
                },
                .float => |f| if (f >= 1 and f <= 86400) @intFromFloat(f) else {
                    return std.fmt.allocPrint(self.alloc, "bash: timeout_s must be between 1 and 86400 seconds; the command was not run", .{});
                },
                .string => |s| std.fmt.parseInt(u32, std.mem.trim(u8, s, " "), 10) catch {
                    return std.fmt.allocPrint(self.alloc, "bash: timeout_s must be a number of seconds; the command was not run", .{});
                },
                else => return std.fmt.allocPrint(self.alloc, "bash: timeout_s must be a number of seconds; the command was not run", .{}),
            };
            if (timeout < 1 or timeout > 86400) {
                return std.fmt.allocPrint(self.alloc, "bash: timeout_s must be between 1 and 86400 seconds, got {d}; the command was not run", .{timeout});
            }
        }

        // Human-side pre_bash hook: a non-zero exit blocks the command and its
        // reason goes back to the model (FreeHand agent.py tool_bash).
        const pre_payload = try std.fmt.allocPrint(self.alloc, "{{\"session\":{f},\"cwd\":{f},\"command\":{f}}}", .{ std.json.fmt(self.id, .{}), std.json.fmt(self.cfg.workdir, .{}), std.json.fmt(command, .{}) });
        defer self.alloc.free(pre_payload);
        if (try hooks.runEvent(self.io, self.alloc, self.home, "pre_bash", pre_payload, self.cfg.workdir, true)) |reason| {
            defer self.alloc.free(reason);
            return std.fmt.allocPrint(self.alloc, "bash: blocked by hook: {s}", .{reason});
        }

        try self.journal("tool_call", "{{\"tool\":\"bash\",\"turn\":{d}}}", .{self.turn});
        const out_name = try std.fmt.allocPrint(self.alloc, "t{d:0>3}_c{d}.txt", .{ self.turn, k });
        defer self.alloc.free(out_name);
        const out_path = try std.fs.path.join(self.alloc, &.{ self.s.root, "log", "tool-outputs", out_name });
        defer self.alloc.free(out_path);
        const t1 = Io.Clock.awake.now(self.io);
        // Persist the assistant item before the command runs: a crash or SIGKILL
        // mid-bash must leave the open call on disk so the restart repair
        // (pairCalls) has something to answer. Mid-turn adoption still happens
        // after the tools, against this save's sha.
        try self.save(false);
        const res = bash.runCancelable(self.io, self.alloc, command, self.cfg.workdir, timeout, &self.cancel_requested) catch |err| {
            return std.fmt.allocPrint(self.alloc, "bash: the tool call failed ({s})", .{@errorName(err)});
        };
        defer self.alloc.free(res.output);
        // A cancelled command's partial output is not shown to the model; the
        // loop's next checkpoint tidies the open call with the interrupted text.
        if (res.cancelled) return self.alloc.dupe(u8, "[interrupted by the user before this finished]");
        const dur_s = @as(f64, @floatFromInt(Io.Clock.awake.now(self.io).nanoseconds - t1.nanoseconds)) / std.time.ns_per_s;

        // Observational post_bash hook: failures never fail the turn.
        const post_payload = try std.fmt.allocPrint(self.alloc, "{{\"session\":{f},\"cwd\":{f},\"command\":{f},\"exit_code\":{d},\"duration_s\":{d:.3}}}", .{ std.json.fmt(self.id, .{}), std.json.fmt(self.cfg.workdir, .{}), std.json.fmt(command, .{}), res.exit_code, dur_s });
        defer self.alloc.free(post_payload);
        if (try hooks.runEvent(self.io, self.alloc, self.home, "post_bash", post_payload, self.cfg.workdir, false)) |reason| self.alloc.free(reason);

        // Full output goes to log/tool-outputs/ with the command line on top.
        const full = try std.fmt.allocPrint(self.alloc, "$ {s}\n{s}", .{ command, res.output });
        defer self.alloc.free(full);
        try Io.Dir.cwd().writeFile(self.io, .{ .sub_path = out_path, .data = full });

        try self.journal("tool_result", "{{\"tool\":\"bash\",\"exit_code\":{d},\"killed\":{},\"duration_s\":{d:.1},\"chars\":{d}}}", .{ res.exit_code, res.timed_out, dur_s, res.output.len });

        const shown = try bash.truncateMiddle(self.alloc, res.output, self.cfg.tool_output_max_chars, out_path);
        defer if (shown.ptr != res.output.ptr) self.alloc.free(shown);
        const tail = if (res.timed_out)
            try std.fmt.allocPrint(self.alloc, "[killed after {d}s timeout]", .{timeout})
        else
            try std.fmt.allocPrint(self.alloc, "[exit {d}, {d:.1}s]", .{ res.exit_code, dur_s });
        defer self.alloc.free(tail);
        const trimmed = std.mem.trimEnd(u8, shown, "\n");
        if (std.mem.trim(u8, trimmed, " \t\r\n").len == 0) return self.alloc.dupe(u8, tail);
        return std.fmt.allocPrint(self.alloc, "{s}\n{s}", .{ trimmed, tail });
    }

    // ---- transcript adoption / rollback --------------------------------------

    fn adoptEdits(self: *Agent, when: []const u8) !void {
        const adoption = try session.adopt(self.io, self.alloc, &self.s, &self.transcript_sha);
        switch (adoption) {
            .unchanged => {},
            .rejected_local => |r| {
                try self.addNote("[harness] transcript.json was edited but could not be loaded ({s}); the previous transcript is used.", .{r.reason});
                try self.refreshSha(); // don't report the same broken file every turn
            },
            .loaded => |l| {
                var edited = l.items;
                defer freeValue(self.alloc, &edited);
                const before = self.saved_len;
                const merged = try loop.mergeTail(self.alloc, edited, self.itemsValue(), before);
                for (self.items.items) |*it| freeValue(self.alloc, it);
                self.items.deinit();
                self.items = merged.array;
                try self.captureImages();
                self.edited_pending = true;
                try self.refreshSha();
                const tail = self.items.items.len -| edited.array.items.len;
                try self.addNote("[harness] loaded your edited transcript.json ({d} -> {d} items; the {d} items of the current turn were appended after them).", .{ before, edited.array.items.len, tail });
                try self.journal("transcript_edit", "{{\"when\":\"{s}\",\"items_before\":{d},\"items_after\":{d},\"tail\":{d}}}", .{ when, before, edited.array.items.len, tail });
            },
        }
    }

    fn revertToLastGood(self: *Agent, status: u16, body: []const u8) !void {
        const gp = try std.fs.path.join(self.alloc, &.{ self.s.state_dir, "transcript.last_good.json" });
        defer self.alloc.free(gp);
        var good = try session.Transcript.load(self.io, self.alloc, gp);
        defer good.deinit();
        const items = good.value.object.get("items") orelse return error.InvalidTranscript;
        if (items != .array) return error.InvalidTranscript;

        for (self.items.items) |*it| freeValue(self.alloc, it);
        self.items.deinit();
        self.items = std.json.Array.init(self.alloc);
        for (items.array.items) |it| try self.items.append(try cloneValue(self.alloc, it));
        self.edited_pending = false;

        const reason = if (status == 400 or status == 422) "HTTP" else "stream validation";
        try self.addNote("[harness] the API rejected your edited transcript ({s} {d}); the last accepted transcript was restored. Error: {s}", .{ reason, status, body[0..@min(body.len, 1500)] });
        try self.journal("transcript_revert", "{{\"status\":{d}}}", .{status});
        try self.save(true);
    }

    fn repairPairsIfUnpaired(self: *Agent, body: []const u8) !bool {
        const markers = [_][]const u8{
            "must be followed by tool messages responding to each",
            "No tool output found for function call",
            "tool_use` ids were found without `tool_result",
            "not the same number of function calls and responses",
        };
        var hit = false;
        for (markers) |m| {
            if (containsIgnoreCase(body, m)) hit = true;
        }
        if (!hit) return false;
        var items_view = self.itemsValue();
        const added = try loop.pairCalls(self.alloc, &items_view, "[harness] this tool call has no result: the agent process stopped before it returned");
        self.items = items_view.array;
        if (added == 0) return false;
        try self.addNote("[harness] {d} tool call(s) had no result; each got an error result. Re-run them if still needed.", .{added});
        try self.journal("tool_result_repair", "{{\"added\":{d}}}", .{added});
        try self.save(false);
        return true;
    }

    // ---- compaction ----------------------------------------------------------

    /// Rolling summary (FreeHand agent.compact_context). Returns true when the
    /// transcript was replaced by [summary item] + kept tail. force bypasses
    /// the threshold check (overflow retry). Every failure path leaves the
    /// transcript untouched and journals compaction_failed.
    fn compactContext(self: *Agent, force: bool) !bool {
        const s = self.compaction_settings;
        if (!s.enabled and !force) return false;
        // force (overflow retry) works without any configured threshold.
        const limit = compaction.threshold(s, self.cfg.context_window);
        if (!force and limit == null) return false;

        const prompt_est = try compaction.estimate(self.alloc, .{ .string = self.prompt });
        const items_est = try compaction.estimate(self.alloc, self.itemsValue());
        const before = prompt_est + items_est;
        if (!force and before <= limit.?) return false;

        const prepared = (try compaction.prepare(self.alloc, self.items.items, s.keep_recent_tokens)) orelse {
            try self.journal("compaction_failed", "{{\"reason\":\"no safe cut\"}}", .{});
            return false;
        };
        defer compaction.freePrepared(self.alloc, prepared);
        if (prepared.history.len == 0) {
            try self.journal("compaction_failed", "{{\"reason\":\"empty history\"}}", .{});
            return false;
        }

        const summary_prompt = try compaction.prompt(self.alloc, prepared.history, prepared.previous, prepared.prefix.len > 0);
        defer self.alloc.free(summary_prompt);
        const summary = (try self.summaryRequest(summary_prompt)) orelse {
            try self.journal("compaction_failed", "{{\"reason\":\"summary request failed\"}}", .{});
            return false;
        };
        defer self.alloc.free(summary);

        // Build replacement = [user(PREFIX+summary+SUFFIX)] + prefix + kept.
        var replacement = std.json.Array.init(self.alloc);
        errdefer {
            for (replacement.items) |*it| freeValue(self.alloc, it);
            replacement.deinit();
        }
        const lead = try std.fmt.allocPrint(self.alloc, "{s}{s}{s}", .{ compaction.PREFIX, summary, compaction.SUFFIX });
        defer self.alloc.free(lead);
        var lead_item: std.json.ObjectMap = .empty;
        errdefer lead_item.deinit(self.alloc);
        try lead_item.put(self.alloc, try self.alloc.dupe(u8, "role"), .{ .string = try self.alloc.dupe(u8, "user") });
        try lead_item.put(self.alloc, try self.alloc.dupe(u8, "content"), .{ .string = try self.alloc.dupe(u8, lead) });
        try replacement.append(.{ .object = lead_item });
        for (prepared.prefix) |it| try replacement.append(try cloneValue(self.alloc, it));
        for (prepared.kept) |it| try replacement.append(try cloneValue(self.alloc, it));

        const after = try compaction.estimate(self.alloc, .{ .array = replacement });
        if (after >= items_est) {
            for (replacement.items) |*it| freeValue(self.alloc, it);
            replacement.deinit();
            try self.journal("compaction_failed", "{{\"reason\":\"no size reduction\"}}", .{});
            return false;
        }

        // Concurrent human edit during the summary call: keep their version.
        const sha_before = self.transcript_sha;
        try self.refreshSha();
        if (!std.mem.eql(u8, &sha_before, &self.transcript_sha)) {
            for (replacement.items) |*it| freeValue(self.alloc, it);
            replacement.deinit();
            try self.journal("compaction_failed", "{{\"reason\":\"transcript changed during summary\"}}", .{});
            return false;
        }

        try self.archiveTranscript();
        const items_before = self.items.items.len;
        for (self.items.items) |*it| freeValue(self.alloc, it);
        self.items.deinit();
        self.items = replacement;
        self.edited_pending = true;
        try self.save(false);
        try self.addNote("[harness] the conversation was compacted into a summary ({d} -> {d} items); recent messages are intact.", .{ items_before, self.items.items.len });
        try self.journal("compaction", "{{\"items_before\":{d},\"items_after\":{d},\"tokens_before\":{d},\"tokens_after\":{d},\"forced\":{}}}", .{ items_before, self.items.items.len, before, prompt_est + after, force });
        return true;
    }

    /// One tool-less summary request sharing transport, retries and accounting.
    /// Returns the trimmed summary text, or null on any failure.
    fn summaryRequest(self: *Agent, summary_prompt: []const u8) !?[]const u8 {
        var body = try loop.summaryRequestBody(self.alloc, self.cfg.model, summary_prompt);
        defer freeValue(self.alloc, &body);

        const body_json = try std.json.Stringify.valueAlloc(self.alloc, body, .{});
        defer self.alloc.free(body_json);
        try self.traceRequest(body_json);
        const reply = self.callWithRetries(body_json) catch return null;
        switch (reply) {
            .ok => |r| {
                var resp = r;
                defer zhhttp.freeReply(self.alloc, &resp);
                try self.account(&resp);
                try self.traceResponse(true, 200, null);
                const text = resp.content orelse return null;
                const trimmed = std.mem.trim(u8, text, " \t\r\n");
                if (trimmed.len == 0 or resp.tool_calls.len > 0) return null;
                return try self.alloc.dupe(u8, trimmed);
            },
            .api_error => |e| {
                defer self.alloc.free(e.body);
                try self.traceResponse(false, e.status, e.body);
                return null;
            },
            .failed => return null,
        }
    }

    /// Archive the pre-compaction transcript to log/compaction-NNNN-<rand>.json.
    fn archiveTranscript(self: *Agent) !void {
        const tp = try std.fs.path.join(self.alloc, &.{ self.s.root, "transcript.json" });
        defer self.alloc.free(tp);
        const bytes = Io.Dir.cwd().readFileAlloc(self.io, tp, self.alloc, .unlimited) catch return;
        defer self.alloc.free(bytes);
        var rand_bytes: [4]u8 = undefined;
        self.io.random(&rand_bytes);
        const name = try std.fmt.allocPrint(self.alloc, "compaction-{d:0>4}-{x}.json", .{ self.turn, std.fmt.bytesToHex(rand_bytes, .lower) });
        defer self.alloc.free(name);
        const ap = try std.fs.path.join(self.alloc, &.{ self.s.root, "log", name });
        defer self.alloc.free(ap);
        try Io.Dir.cwd().writeFile(self.io, .{ .sub_path = ap, .data = bytes });
    }

    /// Case-insensitive substring search (std.ascii has no indexOfIgnoreCase in 0.17.1).
    fn containsIgnoreCase(haystack: []const u8, needle: []const u8) bool {
        if (needle.len == 0) return true;
        if (needle.len > haystack.len) return false;
        var i: usize = 0;
        while (i + needle.len <= haystack.len) : (i += 1) {
            if (std.ascii.eqlIgnoreCase(haystack[i..][0..needle.len], needle)) return true;
        }
        return false;
    }

    // ---- persistence / accounting --------------------------------------------

    fn refreshSha(self: *Agent) !void {
        const tp = try std.fs.path.join(self.alloc, &.{ self.s.root, "transcript.json" });
        defer self.alloc.free(tp);
        const bytes = Io.Dir.cwd().readFileAlloc(self.io, tp, self.alloc, .unlimited) catch return;
        defer self.alloc.free(bytes);
        self.transcript_sha = try session.sha256Hex(self.alloc, bytes);
    }

    fn save(self: *Agent, good: bool) !void {
        try session.Transcript.save(self.io, self.alloc, &self.s, self.itemsValue(), good and !self.edited_pending);
        self.saved_len = self.items.items.len;
        try self.refreshSha();
        try self.saveMeter();
    }

    fn saveMeter(self: *Agent) !void {
        const elapsed = self.elapsedSeconds();
        const text = try std.fmt.allocPrint(self.alloc,
            \\{{"turn":{d},"input_tokens":{d},"output_tokens":{d},"cached_tokens":{d},"cost_usd":{d:.6},"cost_known":{},"last_context_tokens":{d},"elapsed_s":{d:.1}}}
            \\
        , .{ self.turn, self.input_tokens, self.output_tokens, self.cached_tokens, self.cost_usd, self.cost_known, self.last_context_tokens, elapsed });
        defer self.alloc.free(text);
        const mp = try std.fs.path.join(self.alloc, &.{ self.s.root, "meter.json" });
        defer self.alloc.free(mp);
        try Io.Dir.cwd().writeFile(self.io, .{ .sub_path = mp, .data = text });
    }

    fn account(self: *Agent, resp: *const zhhttp.Reply) !void {
        self.input_tokens += resp.usage.input_tokens;
        self.output_tokens += resp.usage.output_tokens;
        self.cached_tokens += resp.usage.cached_tokens;
        if (resp.usage.cost_usd) |c| {
            self.cost_usd += c;
        } else {
            self.cost_known = false;
        }
        if (resp.usage.input_tokens > 0) self.last_context_tokens = resp.usage.input_tokens;
        try self.journal("model_call", "{{\"turn\":{d},\"input_tokens\":{d},\"output_tokens\":{d},\"cached_tokens\":{d}}}", .{ self.turn, resp.usage.input_tokens, resp.usage.output_tokens, resp.usage.cached_tokens });
    }

    fn appendStatusLine(self: *Agent) !void {
        const est = try loop.estimateTokens(self.alloc, self.itemsValue());
        const ctx_tokens = if (self.last_context_tokens > 0) self.last_context_tokens else est;
        const line = try session.statusLine(self.alloc, self.turn, ctx_tokens, self.input_tokens, self.output_tokens, if (self.cost_known) self.cost_usd else 0, self.elapsedSeconds());
        defer self.alloc.free(line);
        var note: std.json.ObjectMap = .empty;
        errdefer note.deinit(self.alloc);
        try note.put(self.alloc, try self.alloc.dupe(u8, "role"), .{ .string = try self.alloc.dupe(u8, "user") });
        try note.put(self.alloc, try self.alloc.dupe(u8, "content"), .{ .string = try self.alloc.dupe(u8, line) });
        try self.items.append(.{ .object = note });
    }

    fn elapsedSeconds(self: *Agent) f64 {
        const now = Io.Clock.real.now(self.io);
        return @as(f64, @floatFromInt(now.nanoseconds - self.t0.nanoseconds)) / std.time.ns_per_s;
    }

    fn addNote(self: *Agent, comptime fmt: []const u8, args: anytype) !void {
        try self.notes.append(self.alloc, try std.fmt.allocPrint(self.alloc, fmt, args));
    }

    fn flushNotes(self: *Agent) !void {
        if (self.notes.items.len == 0) return;
        const joined = try std.mem.join(self.alloc, "\n", self.notes.items);
        defer self.alloc.free(joined);
        for (self.notes.items) |n| self.alloc.free(n);
        self.notes.clearRetainingCapacity();
        var note: std.json.ObjectMap = .empty;
        errdefer note.deinit(self.alloc);
        try note.put(self.alloc, try self.alloc.dupe(u8, "role"), .{ .string = try self.alloc.dupe(u8, "user") });
        try note.put(self.alloc, try self.alloc.dupe(u8, "content"), .{ .string = try self.alloc.dupe(u8, joined) });
        try self.items.append(.{ .object = note });
    }

    fn journal(self: *Agent, kind: []const u8, comptime fields_fmt: []const u8, args: anytype) !void {
        const fields = try std.fmt.allocPrint(self.alloc, fields_fmt, args);
        defer self.alloc.free(fields);
        // fields_fmt yields "{...}"; splice kind in front.
        const line = try std.fmt.allocPrint(self.alloc, "{{\"kind\":\"{s}\",{s}", .{ kind, fields[1..] });
        defer self.alloc.free(line);
        try session.journal(self.io, &self.s, line);
    }

    // ---- trace (outside the session tree!) ------------------------------------

    fn traceRequest(self: *Agent, body_json: []const u8) !void {
        const sha = try session.sha256Hex(self.alloc, body_json);
        const line = try std.fmt.allocPrint(self.alloc, "{{\"kind\":\"request\",\"turn\":{d},\"sha\":\"{s}\",\"bytes\":{d},\"body\":{s}}}", .{ self.turn, sha, body_json.len, body_json });
        defer self.alloc.free(line);
        try self.appendTrace(line);
    }

    fn traceResponse(self: *Agent, ok: bool, status: u16, err_body: ?[]const u8) !void {
        const line = if (err_body) |b|
            try std.fmt.allocPrint(self.alloc, "{{\"kind\":\"response\",\"turn\":{d},\"ok\":{},\"status\":{d},\"error\":{f}}}", .{ self.turn, ok, status, std.json.fmt(b, .{}) })
        else
            try std.fmt.allocPrint(self.alloc, "{{\"kind\":\"response\",\"turn\":{d},\"ok\":{},\"status\":{d}}}", .{ self.turn, ok, status });
        defer self.alloc.free(line);
        try self.appendTrace(line);
    }

    fn appendTrace(self: *Agent, line: []const u8) !void {
        const p = try std.fs.path.join(self.alloc, &.{ self.s.trace_dir, "requests.jsonl" });
        defer self.alloc.free(p);
        var f = try Io.Dir.cwd().createFile(self.io, p, .{ .truncate = false });
        defer f.close(self.io);
        const off = try f.length(self.io);
        try f.writePositionalAll(self.io, line, off);
        try f.writePositionalAll(self.io, "\n", off + line.len);
    }
};

// ---- shared value helpers -----------------------------------------------------

fn replaceAll(alloc: Allocator, text: []const u8, needle: []const u8, replacement: []const u8) ![]const u8 {
    const n = std.mem.count(u8, text, needle);
    if (n == 0) return alloc.dupe(u8, text);
    const out = try alloc.alloc(u8, text.len + n * (replacement.len -| needle.len));
    var at: usize = 0;
    var rest = text;
    while (std.mem.indexOf(u8, rest, needle)) |i| {
        @memcpy(out[at..][0..i], rest[0..i]);
        at += i;
        @memcpy(out[at..][0..replacement.len], replacement);
        at += replacement.len;
        rest = rest[i + needle.len ..];
    }
    @memcpy(out[at..][0..rest.len], rest);
    return out[0 .. at + rest.len];
}

pub fn cloneValue(alloc: Allocator, v: std.json.Value) error{OutOfMemory}!std.json.Value {
    switch (v) {
        .null, .bool, .integer, .float => return v,
        .number_string => |s| return .{ .number_string = try alloc.dupe(u8, s) },
        .string => |s| return .{ .string = try alloc.dupe(u8, s) },
        .array => |a| {
            var out = std.json.Array.init(alloc);
            errdefer out.deinit();
            for (a.items) |it| try out.append(try cloneValue(alloc, it));
            return .{ .array = out };
        },
        .object => |o| {
            var out: std.json.ObjectMap = .empty;
            errdefer out.deinit(alloc);
            var it = o.iterator();
            while (it.next()) |e| try out.put(alloc, try alloc.dupe(u8, e.key_ptr.*), try cloneValue(alloc, e.value_ptr.*));
            return .{ .object = out };
        },
    }
}

pub fn freeValue(alloc: Allocator, v: *std.json.Value) void {
    switch (v.*) {
        .array => |*a| {
            for (a.items) |*it| freeValue(alloc, it);
            a.deinit();
        },
        .object => |*o| {
            var it = o.iterator();
            while (it.next()) |e| {
                alloc.free(e.key_ptr.*);
                freeValue(alloc, e.value_ptr);
            }
            o.deinit(alloc);
        },
        .string => |s| alloc.free(s),
        .number_string => |s| alloc.free(s),
        else => {},
    }
}
