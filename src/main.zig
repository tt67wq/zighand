//! zighand headless CLI: run one task in a session directory until the model
//! replies without a tool call. M1 (PLAN.md): one bash tool, editable
//! transcript as the single source of truth, trace outside the session tree.
const std = @import("std");
const Io = std.Io;

const zighand = @import("zighand");
const agent_mod = zighand.agent;

const usage_text =
    \\zighand — minimal FreeHand-style agent loop (M1 headless)
    \\
    \\Usage: zighand [options] [task text...]
    \\
    \\Options:
    \\  --home DIR        state home (default $ZIGHAND_HOME or ~/.zighand)
    \\  --session ID      session id (default: s-<epoch seconds>)
    \\  --model NAME      model name sent to the API (required)
    \\  --api-base URL    OpenAI-compatible base URL, e.g. http://127.0.0.1:8080/v1 (required)
    \\  --api-key-env VAR env var holding the API key (default OPENAI_API_KEY)
    \\  --workdir DIR     cwd for bash (default: process cwd)
    \\  --task-file PATH  read the task from a file instead of argv
    \\  --max-turns N     loop budget (default 1000)
    \\  --timeout S       default bash timeout seconds (default 120)
    \\  --tui             interactive terminal UI (M3)
    \\
    \\With no task text and an existing session, the run resumes it.
    \\
;

pub fn main(init: std.process.Init) !void {
    const io = init.io;
    const alloc = init.gpa;
    const arena = init.arena.allocator();
    const args = try init.minimal.args.toSlice(arena);

    var stderr_buf: [4096]u8 = undefined;
    var stderr_w: Io.File.Writer = .init(.stderr(), io, &stderr_buf);
    const err = &stderr_w.interface;

    var home: ?[]const u8 = null;
    var session_id: ?[]const u8 = null;
    var model: ?[]const u8 = null;
    var api_base: ?[]const u8 = null;
    var api_key_env: []const u8 = "OPENAI_API_KEY";
    var workdir: ?[]const u8 = null;
    var task_file: ?[]const u8 = null;
    var max_turns: u32 = 1000;
    var timeout_s: u32 = 120;
    var tui_mode = false;
    var task_words: std.ArrayList([]const u8) = .empty;

    var i: usize = 1;
    while (i < args.len) : (i += 1) {
        const a = args[i];
        const next = struct {
            fn take(argv: []const []const u8, at: *usize, flag: []const u8, w: *Io.Writer) ![]const u8 {
                if (at.* + 1 >= argv.len) {
                    try w.print("missing value for {s}\n", .{flag});
                    try w.flush();
                    return error.InvalidArguments;
                }
                at.* += 1;
                return argv[at.*];
            }
        }.take;
        if (std.mem.eql(u8, a, "--help") or std.mem.eql(u8, a, "-h")) {
            try err.writeAll(usage_text);
            try err.flush();
            return;
        } else if (std.mem.eql(u8, a, "--home")) {
            home = try next(args, &i, a, err);
        } else if (std.mem.eql(u8, a, "--session")) {
            session_id = try next(args, &i, a, err);
        } else if (std.mem.eql(u8, a, "--model")) {
            model = try next(args, &i, a, err);
        } else if (std.mem.eql(u8, a, "--api-base")) {
            api_base = try next(args, &i, a, err);
        } else if (std.mem.eql(u8, a, "--api-key-env")) {
            api_key_env = try next(args, &i, a, err);
        } else if (std.mem.eql(u8, a, "--workdir")) {
            workdir = try next(args, &i, a, err);
        } else if (std.mem.eql(u8, a, "--task-file")) {
            task_file = try next(args, &i, a, err);
        } else if (std.mem.eql(u8, a, "--max-turns")) {
            max_turns = std.fmt.parseInt(u32, try next(args, &i, a, err), 10) catch return error.InvalidArguments;
        } else if (std.mem.eql(u8, a, "--timeout")) {
            timeout_s = std.fmt.parseInt(u32, try next(args, &i, a, err), 10) catch return error.InvalidArguments;
        } else if (std.mem.eql(u8, a, "--tui")) {
            tui_mode = true;
        } else if (std.mem.startsWith(u8, a, "--")) {
            try err.print("unknown option {s}\n", .{a});
            try err.flush();
            return error.InvalidArguments;
        } else {
            try task_words.append(arena, a);
        }
    }

    const model_name = model orelse {
        try err.writeAll(usage_text);
        try err.flush();
        return error.InvalidArguments;
    };
    const base = api_base orelse {
        try err.writeAll(usage_text);
        try err.flush();
        return error.InvalidArguments;
    };

    const home_dir = home orelse init.environ_map.get("ZIGHAND_HOME") orelse blk: {
        const user_home = init.environ_map.get("HOME") orelse return error.NoHome;
        break :blk try std.fs.path.join(arena, &.{ user_home, ".zighand" });
    };
    const id = session_id orelse try std.fmt.allocPrint(arena, "s-{d}", .{Io.Clock.real.now(io).toSeconds()});
    const cwd = workdir orelse try std.process.currentPathAlloc(io, arena);

    const task: ?[]const u8 = if (task_file) |tf|
        try Io.Dir.cwd().readFileAlloc(io, tf, arena, .limited(1 << 20))
    else if (task_words.items.len > 0)
        try std.mem.join(arena, " ", task_words.items)
    else
        null;

    const cfg: agent_mod.Config = .{
        .model = model_name,
        .api_base = std.mem.trimEnd(u8, base, "/"),
        .api_key_env = api_key_env,
        .workdir = cwd,
        .bash_timeout_s = timeout_s,
        .max_turns = max_turns,
    };

    var ag = try agent_mod.Agent.start(io, alloc, home_dir, id, cfg, init.environ_map);
    defer ag.deinit();
    if (task) |t| try ag.seedTask(t);

    // SIGINT: ask the loop to stop; it tidies open calls at the next checkpoint.
    // The handler only flips an atomic flag (async-signal-safe). In TUI mode
    // raw mode has ISIG off, so Ctrl+C arrives as a key and the TUI flips the
    // same flag itself; installing the handler is harmless either way.
    installSigint(&ag.cancel_requested);

    if (tui_mode) {
        try @import("tui/tui.zig").run(io, alloc, &ag);
        return;
    }

    try err.print("session {s} | model {s} | api {s}\n", .{ ag.s.root, cfg.model, cfg.api_base });
    try err.flush();

    const outcome = try ag.run();

    var stdout_buf: [4096]u8 = undefined;
    var stdout_w: Io.File.Writer = .init(.stdout(), io, &stdout_buf);
    const out = &stdout_w.interface;
    try out.print("{s}\n", .{outcome.summary});
    try out.flush();
    alloc.free(outcome.summary);

    try err.print("[{s}] turn {d} | in {d} out {d} | ${d:.4}\n", .{ @tagName(outcome.status), ag.turn, ag.input_tokens, ag.output_tokens, ag.cost_usd });
    try err.flush();

    switch (outcome.status) {
        .done, .interrupted => {},
        else => return error.RunFailed,
    }
}

var sigint_flag: ?*std.atomic.Value(bool) = null;

fn sigintHandler(_: std.posix.SIG) callconv(.c) void {
    if (sigint_flag) |f| f.store(true, .release);
}

fn installSigint(flag: *std.atomic.Value(bool)) void {
    sigint_flag = flag;
    const act: std.posix.Sigaction = .{
        .handler = .{ .handler = sigintHandler },
        .mask = std.posix.sigemptyset(),
        .flags = 0,
    };
    std.posix.sigaction(.INT, &act, null);
}

test "simple test" {
    const gpa = std.testing.allocator;
    var list: std.ArrayList(i32) = .empty;
    defer list.deinit(gpa);
    try list.append(gpa, 42);
    try std.testing.expectEqual(@as(i32, 42), list.pop());
}
