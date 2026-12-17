//! T-2 execution layer: the single bash tool.
//!
//! `run` executes `bash -lc <command>` as the leader of a fresh process group,
//! so one `kill(-pgid, SIGKILL)` at the deadline takes down the shell together
//! with pipelines and background jobs it started.
//!
//! The run ends when the output pipe reaches EOF *and* the leader has been
//! reaped. Both are waited on under the same deadline, so a command that
//! redirects or closes its own stdout/stderr cannot outlive its timeout.
//!
//! The group is signalled at most once, and only while the leader is still
//! unreaped: an unreaped leader pins the pgid, so `kill(-pgid)` can never land
//! on a recycled process group. Reaping therefore starts only once EOF has
//! been seen (no pipe holder is left) or the kill has been sent.
const std = @import("std");
const builtin = @import("builtin");
const Io = std.Io;
const posix = std.posix;

pub const Result = struct {
    /// Shell convention: exit status, or 128+signal when killed by a signal
    /// (SIGKILL -> 137). Always 137 when `timed_out`.
    exit_code: u8,
    timed_out: bool,
    /// The caller asked to stop (cancel flag): the group was killed and the
    /// partial output is not the command's result.
    cancelled: bool = false,
    /// stdout+stderr interleaved exactly as the kernel delivered them. Caller frees.
    output: []const u8,
};

/// After the group is SIGKILLed, how long to keep draining output before giving
/// up on processes that escaped the group and still hold the pipe.
const settle_seconds = 2;
/// Poll cadence while the output is closed but the leader is still running.
const max_poll_ns = 25 * std.time.ns_per_ms;

pub fn run(io: Io, alloc: std.mem.Allocator, command: []const u8, cwd: []const u8, timeout_s: u32) !Result {
    return runCancelable(io, alloc, command, cwd, timeout_s, null);
}

/// Like run, but polls `cancel` while waiting; when it turns true the process
/// group is killed once and the result carries cancelled=true.
pub fn runCancelable(io: Io, alloc: std.mem.Allocator, command: []const u8, cwd: []const u8, timeout_s: u32, cancel: ?*const std.atomic.Value(bool)) !Result {
    return switch (builtin.os.tag) {
        .windows, .wasi => error.UnsupportedPlatform,
        else => runPosix(io, alloc, command, cwd, timeout_s, cancel),
    };
}

fn runPosix(io: Io, alloc: std.mem.Allocator, command: []const u8, cwd: []const u8, timeout_s: u32, cancel: ?*const std.atomic.Value(bool)) !Result {
    // One pipe for both streams keeps their relative order; CLOEXEC keeps the
    // ends out of unrelated concurrent spawns.
    const fds = try std.Io.Threaded.pipe2(.{ .CLOEXEC = true });
    const read_file: Io.File = .{ .handle = fds[0], .flags = .{ .nonblocking = false } };
    const write_file: Io.File = .{ .handle = fds[1], .flags = .{ .nonblocking = false } };

    var child = std.process.spawn(io, .{
        .argv = &.{ "bash", "-lc", command },
        .cwd = .{ .path = cwd },
        .stdin = .ignore,
        .stdout = .{ .file = write_file },
        .stderr = .{ .file = write_file },
        .pgid = 0, // new process group led by the child
    }) catch |err| {
        read_file.close(io);
        write_file.close(io);
        return err;
    };
    // Only the child and its descendants may hold the write end, otherwise EOF never arrives.
    write_file.close(io);

    const pid = child.id.?;
    var out: std.ArrayList(u8) = .empty;
    var storage: [1]Io.Operation.Storage = undefined;
    var batch: Io.Batch = .init(&storage);
    var chunk: [64 * 1024]u8 = undefined;
    var target: [1][]u8 = .{&chunk};
    _ = batch.add(.{ .file_read_streaming = .{ .file = read_file, .data = &target } });

    var term: ?std.process.Child.Term = null;
    var eof = false;
    var timed_out = false;
    var cancelled = false;
    var settled = false;
    defer {
        if (!settled) {
            // Error or cancelation: never leave the process group running.
            if (child.id != null) {
                killGroup(pid);
                child.kill(io);
            }
            out.deinit(alloc);
        }
        batch.cancel(io);
        read_file.close(io);
    }

    const deadline: Io.Clock.Timestamp = .fromNow(io, .{ .raw = .fromSeconds(timeout_s), .clock = .awake });
    var settle_deadline: ?Io.Clock.Timestamp = null;
    var poll_ns: i64 = std.time.ns_per_ms;

    while (true) {
        // Reap only once no kill can be needed anymore: after EOF, or after the
        // group was already signalled.
        if (term == null and (eof or timed_out or cancelled)) {
            if (reapLeader(pid)) |reaped| {
                term = reaped;
                child.id = null; // reaped here; std must not wait for it again
            }
        }
        if (eof and term != null) break;

        if (!timed_out and !cancelled and cancel != null and cancel.?.load(.acquire)) {
            // The person stopped the turn: kill the group once, drain briefly.
            killGroup(pid);
            cancelled = true;
            settle_deadline = .fromNow(io, .{ .raw = .fromSeconds(settle_seconds), .clock = .awake });
        }
        if (!timed_out and !cancelled and deadline.durationFromNow(io).raw.nanoseconds <= 0) {
            // First and only signal to the group; the leader is unreaped, so the pgid is ours.
            killGroup(pid);
            timed_out = true;
            settle_deadline = .fromNow(io, .{ .raw = .fromSeconds(settle_seconds), .clock = .awake });
        }
        const limit = settle_deadline orelse deadline;
        if (limit.durationFromNow(io).raw.nanoseconds <= 0) break; // settle window over

        if (eof) {
            // Output is closed but the leader is still running: poll it under the same deadline.
            try io.sleep(.{ .nanoseconds = poll_ns }, .awake);
            poll_ns = @min(poll_ns * 2, max_poll_ns);
            continue;
        }

        // Bound each wait so the cancel flag is polled even when no output arrives.
        const remaining_ns = limit.durationFromNow(io).raw.nanoseconds;
        const slice_ns: i96 = @min(remaining_ns, 50 * std.time.ns_per_ms);
        const slice = Io.Clock.Timestamp.fromNow(io, .{ .raw = .fromNanoseconds(@max(slice_ns, 1)), .clock = .awake });
        batch.awaitConcurrent(io, .{ .deadline = slice }) catch |err| switch (err) {
            error.Timeout => continue, // deadline handling happens at the top of the loop
            else => |e| return e,
        };
        while (batch.next()) |completion| {
            const n = completion.result.file_read_streaming catch |err| switch (err) {
                error.EndOfStream => {
                    eof = true;
                    continue;
                },
                else => |e| return e,
            };
            try out.appendSlice(alloc, chunk[0..n]);
            batch.addAt(completion.index, .{ .file_read_streaming = .{ .file = read_file, .data = &target } });
        }
    }

    // Settle window over (a process outside the group still holds the pipe) or
    // everything finished: one last non-blocking reap, never a blocking wait.
    if (term == null) {
        if (reapLeader(pid)) |reaped| {
            term = reaped;
            child.id = null;
        }
    }

    const output = try out.toOwnedSlice(alloc);
    settled = true;
    return .{
        .exit_code = if (timed_out or cancelled) 137 else exitCode(term orelse .{ .unknown = 0 }),
        .timed_out = timed_out,
        .cancelled = cancelled,
        .output = output,
    };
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

fn killGroup(pgid: posix.pid_t) void {
    posix.kill(-pgid, .KILL) catch {};
}

/// Keep the head and tail of `text`, replacing the middle with
/// `"\n...[truncated N chars, full output: <path>]...\n"` where N is the number
/// of dropped characters. `limit` bounds the kept body; the marker is extra.
/// `text.len <= limit` returns `text` itself (not duplicated, not freed).
/// Cuts land on UTF-8 character boundaries, so kept text is never a partial
/// character and the body stays within `limit`.
pub fn truncateMiddle(alloc: std.mem.Allocator, text: []const u8, limit: usize, full_path: []const u8) ![]const u8 {
    if (text.len <= limit) return text;

    var head = (limit + 1) / 2;
    var tail_start = text.len - (limit - head);
    while (head > 0 and !isCharBoundary(text, head)) head -= 1;
    while (tail_start < text.len and !isCharBoundary(text, tail_start)) tail_start += 1;

    const marker = try std.fmt.allocPrint(
        alloc,
        "\n...[truncated {d} chars, full output: {s}]...\n",
        .{ tail_start - head, full_path },
    );
    defer alloc.free(marker);

    const out = try alloc.alloc(u8, head + marker.len + (text.len - tail_start));
    @memcpy(out[0..head], text[0..head]);
    @memcpy(out[head..][0..marker.len], marker);
    @memcpy(out[head + marker.len ..], text[tail_start..]);
    return out;
}

fn isCharBoundary(text: []const u8, at: usize) bool {
    return at == 0 or at == text.len or (text[at] & 0xC0) != 0x80;
}
