//! M4 human-side lifecycle hooks, configured only in <home>/config.json
//! (never from a repository). Semantics follow FreeHand hooks.py @ f0e2395:
//! each hook receives a JSON event object on stdin; a non-zero exit from a
//! blocking hook (pre_bash) returns its stderr (or stdout) as the refusal
//! reason; observational hooks never fail a turn.
//!
//! Files, not pipes: a background process the hook started keeps pipe write
//! ends open long after the hook itself exited, so waiting for EOF would wait
//! until the timeout. We wait for the hook leader only; processes it started
//! in the background keep running after it exits.
const std = @import("std");
const builtin = @import("builtin");
const Io = std.Io;
const posix = std.posix;

pub const Spec = struct {
    /// Shell command string, run as `bash -lc <command>`.
    command: []const u8,
    /// Clamped to [1,120]; default 15.
    timeout_s: u32,
};

const default_timeout_s: u32 = 15;
const max_timeout_s: u32 = 120;
const reason_read_bytes = 64 * 1024;
const reason_max_chars = 1000;

/// Hook specs for `event` from <home>/config.json {"hooks":{"<event>":[...]}}.
/// Entries may be strings or {"command":..., "timeout_s":...} objects; a single
/// string/object is wrapped into a one-element list. A missing file, broken
/// JSON, non-object hooks or invalid entries yield an empty list: hooks never
/// fail a turn because of configuration problems. Strings belong to alloc.
pub fn configured(io: Io, alloc: std.mem.Allocator, home: []const u8, event: []const u8) ![]Spec {
    const path = try std.fs.path.join(alloc, &.{ home, "config.json" });
    defer alloc.free(path);
    const bytes = Io.Dir.cwd().readFileAlloc(io, path, alloc, .limited(1 << 20)) catch return &.{};
    defer alloc.free(bytes);
    var parsed = std.json.parseFromSlice(std.json.Value, alloc, bytes, .{}) catch return &.{};
    defer parsed.deinit();
    if (parsed.value != .object) return &.{};
    const hooks = parsed.value.object.get("hooks") orelse return &.{};
    if (hooks != .object) return &.{};
    const entries = hooks.object.get(event) orelse return &.{};

    var out: std.ArrayList(Spec) = .empty;
    errdefer {
        for (out.items) |s| alloc.free(s.command);
        out.deinit(alloc);
    }
    switch (entries) {
        .array => |arr| for (arr.items) |item| try appendSpec(alloc, &out, item),
        .string, .object => try appendSpec(alloc, &out, entries),
        else => {},
    }
    return out.toOwnedSlice(alloc);
}

fn appendSpec(alloc: std.mem.Allocator, out: *std.ArrayList(Spec), item: std.json.Value) !void {
    switch (item) {
        .string => |s| {
            const cmd = std.mem.trim(u8, s, " \t\r\n");
            if (cmd.len == 0) return;
            try out.append(alloc, .{ .command = try alloc.dupe(u8, cmd), .timeout_s = default_timeout_s });
        },
        .object => |obj| {
            const c = obj.get("command") orelse return;
            if (c != .string) return;
            const cmd = std.mem.trim(u8, c.string, " \t\r\n");
            if (cmd.len == 0) return;
            try out.append(alloc, .{ .command = try alloc.dupe(u8, cmd), .timeout_s = timeoutOf(obj.get("timeout_s")) });
        },
        else => {},
    }
}

/// Numeric timeouts clamp to [1,120]; anything else falls back to the default.
fn timeoutOf(v: ?std.json.Value) u32 {
    const raw = v orelse return default_timeout_s;
    const f: f64 = switch (raw) {
        .integer => |n| @floatFromInt(n),
        .float => |x| x,
        else => return default_timeout_s,
    };
    if (!(f >= 1)) return default_timeout_s; // also catches NaN
    return @intFromFloat(@min(f, @as(f64, @floatFromInt(max_timeout_s))));
}

pub fn freeSpecs(alloc: std.mem.Allocator, specs: []Spec) void {
    for (specs) |s| alloc.free(s.command);
    alloc.free(specs);
}

/// Run all configured hooks for `event`. Each hook's stdin receives
/// {"event":"<event>", ...payload_json}\n. When blocking, the first non-zero
/// exit returns its reason (stderr first, then stdout, each read up to 64 KiB,
/// trimmed, cut to 1000 chars; both empty -> "hook exited with status N");
/// a timeout returns "hook timed out after Ns"; a spawn failure returns
/// "hook could not run (...)". Observational mode swallows every failure and
/// returns null. No configured hooks -> null. The returned string is alloc's.
pub fn runEvent(io: Io, alloc: std.mem.Allocator, home: []const u8, event: []const u8, payload_json: []const u8, cwd: ?[]const u8, blocking: bool) !?[]const u8 {
    const specs = try configured(io, alloc, home, event);
    defer freeSpecs(alloc, specs);
    if (specs.len == 0) return null;

    const body = try eventBody(alloc, event, payload_json);
    defer alloc.free(body);

    // Only pass a cwd that exists; otherwise inherit (hooks.py: cwd.is_dir()).
    var child_cwd: std.process.Child.Cwd = .inherit;
    if (cwd) |c| {
        const st = Io.Dir.cwd().statFile(io, c, .{}) catch null;
        if (st != null and st.?.kind == .directory) child_cwd = .{ .path = c };
    }

    for (specs) |spec| {
        const outcome = runOne(io, alloc, home, spec, body, child_cwd) catch |err| {
            if (blocking) return try std.fmt.allocPrint(alloc, "hook could not run ({s})", .{@errorName(err)});
            continue;
        };
        switch (outcome.kind) {
            .exited => {
                if (!blocking or outcome.code == 0) {
                    outcome.out_f.close(io);
                    outcome.err_f.close(io);
                    continue;
                }
                if (try hookReason(io, alloc, outcome.err_f, outcome.out_f)) |reason| return reason;
                return try std.fmt.allocPrint(alloc, "hook exited with status {d}", .{outcome.code});
            },
            .timed_out => {
                outcome.out_f.close(io);
                outcome.err_f.close(io);
                if (blocking) return try std.fmt.allocPrint(alloc, "hook timed out after {d}s", .{spec.timeout_s});
            },
        }
    }
    return null;
}

/// {"event":"<event>", ...payload}\n — payload is spliced as object fields.
fn eventBody(alloc: std.mem.Allocator, event: []const u8, payload_json: []const u8) ![]const u8 {
    const ev = try std.json.Stringify.valueAlloc(alloc, std.json.Value{ .string = event }, .{});
    defer alloc.free(ev);
    const p = std.mem.trim(u8, payload_json, " \t\r\n");
    if (p.len >= 2 and p[0] == '{' and p[p.len - 1] == '}') {
        const inner = std.mem.trim(u8, p[1 .. p.len - 1], " \t\r\n");
        if (inner.len > 0) return std.fmt.allocPrint(alloc, "{{\"event\":{s},{s}}}\n", .{ ev, inner });
    }
    return std.fmt.allocPrint(alloc, "{{\"event\":{s}}}\n", .{ev});
}

const Outcome = struct {
    kind: enum { exited, timed_out },
    code: u8 = 0,
    /// Still-open capture files; the caller reads the refusal reason from them
    /// and closes them.
    out_f: Io.File,
    err_f: Io.File,
};

/// One hook: bash -lc in a fresh process group, stdin/stdout/stderr as temp
/// files under home (deleted while still open, like tempfile.TemporaryFile).
/// Waits for the leader only; on timeout kills the whole group once. The
/// capture files stay open in the returned Outcome for hookReason.
fn runOne(io: Io, alloc: std.mem.Allocator, home: []const u8, spec: Spec, body: []const u8, child_cwd: std.process.Child.Cwd) !Outcome {
    if (builtin.os.tag == .windows or builtin.os.tag == .wasi) return error.UnsupportedPlatform;

    var rand: [8]u8 = undefined;
    io.random(&rand);
    const suffix = std.fmt.bytesToHex(rand, .lower);
    const in_path = try std.fmt.allocPrint(alloc, "{s}/.hook-{s}-in", .{ home, suffix });
    defer alloc.free(in_path);
    const out_path = try std.fmt.allocPrint(alloc, "{s}/.hook-{s}-out", .{ home, suffix });
    defer alloc.free(out_path);
    const err_path = try std.fmt.allocPrint(alloc, "{s}/.hook-{s}-err", .{ home, suffix });
    defer alloc.free(err_path);

    const cwd_dir = Io.Dir.cwd();
    const in_f = try cwd_dir.createFile(io, in_path, .{ .read = true, .exclusive = true });
    defer in_f.close(io);
    cwd_dir.deleteFile(io, in_path) catch {};
    const out_f = try cwd_dir.createFile(io, out_path, .{ .read = true, .exclusive = true });
    errdefer out_f.close(io);
    cwd_dir.deleteFile(io, out_path) catch {};
    const err_f = try cwd_dir.createFile(io, err_path, .{ .read = true, .exclusive = true });
    errdefer err_f.close(io);
    cwd_dir.deleteFile(io, err_path) catch {};

    try in_f.writeStreamingAll(io, body);
    // Rewind so the child reads the event from offset 0 (dup shares the offset).
    const lseek_sym = if (posix.lfs64_abi) posix.system.lseek64 else posix.system.lseek;
    switch (posix.errno(lseek_sym(in_f.handle, 0, posix.SEEK.SET))) {
        .SUCCESS => {},
        else => return error.Unseekable,
    }

    var child = std.process.spawn(io, .{
        .argv = &.{ "bash", "-lc", spec.command },
        .cwd = child_cwd,
        .stdin = .{ .file = in_f },
        .stdout = .{ .file = out_f },
        .stderr = .{ .file = err_f },
        .pgid = 0, // new process group led by the child
    }) catch |err| {
        out_f.close(io);
        err_f.close(io);
        return err;
    };
    const pid = child.id.?;

    const deadline: Io.Clock.Timestamp = .fromNow(io, .{ .raw = .fromSeconds(spec.timeout_s), .clock = .awake });
    var killed = false;
    while (true) {
        if (reapLeader(pid)) |term| {
            child.id = null; // reaped here; std must not wait for it again
            return .{
                .kind = if (killed) .timed_out else .exited,
                .code = exitCode(term),
                .out_f = out_f,
                .err_f = err_f,
            };
        }
        if (!killed and deadline.durationFromNow(io).raw.nanoseconds <= 0) {
            // First and only signal to the group; the leader is unreaped, so the pgid is ours.
            posix.kill(-pid, .KILL) catch {};
            killed = true;
        }
        try io.sleep(.{ .nanoseconds = 5 * std.time.ns_per_ms }, .awake);
    }
}

/// Non-blocking reap of the group leader; null while it is still running.
fn reapLeader(pid: posix.pid_t) ?std.process.Child.Term {
    var status: if (builtin.link_libc) c_int else i32 = undefined;
    while (true) {
        const rc = posix.system.waitpid(pid, &status, posix.W.NOHANG);
        switch (posix.errno(rc)) {
            .SUCCESS => {
                if (rc == 0) return null;
                return statusToTerm(@bitCast(status));
            },
            .INTR => continue,
            else => return .{ .unknown = 0 }, // e.g. ECHILD: somebody else reaped it
        }
    }
}

fn statusToTerm(status: u32) std.process.Child.Term {
    if (posix.W.IFEXITED(status)) return .{ .exited = posix.W.EXITSTATUS(status) };
    if (posix.W.IFSIGNALED(status)) return .{ .signal = posix.W.TERMSIG(status) };
    if (posix.W.IFSTOPPED(status)) return .{ .stopped = posix.W.STOPSIG(status) };
    return .{ .unknown = status };
}

fn exitCode(term: std.process.Child.Term) u8 {
    return switch (term) {
        .exited => |code| code,
        .signal, .stopped => |sig| @intCast(@min(128 + @as(u32, @backingInt(sig)), 255)),
        .unknown => 255,
    };
}

/// The refusal reason from a non-zero hook: stderr if it has anything, else
/// stdout (at most 64 KiB each, trimmed, cut to 1000 characters). Null when
/// both are empty. Closes both capture files.
fn hookReason(io: Io, alloc: std.mem.Allocator, err_f: Io.File, out_f: Io.File) !?[]const u8 {
    defer err_f.close(io);
    defer out_f.close(io);
    for ([_]Io.File{ err_f, out_f }) |f| {
        const buf = try alloc.alloc(u8, reason_read_bytes);
        defer alloc.free(buf);
        const n = f.readPositionalAll(io, buf, 0) catch 0;
        const text = std.mem.trim(u8, buf[0..n], " \t\r\n");
        if (text.len > 0) return try alloc.dupe(u8, text[0..@min(text.len, reason_max_chars)]);
    }
    return null;
}
