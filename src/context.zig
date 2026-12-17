//! M6 session assembly + trust boundary: the environment/instructions context
//! the first user message carries, and which directories' AGENTS.md may load.
//! Semantics follow FreeHand session.py @ f0e2395 (trust 957-971, project_files
//! 974-985, user_file 1000-1003, environment 988-997, context_block 1060-1083).
//! Contract: docs/m6-session-context-interface.md.
//!
//! Safe default: an undecided directory is treated as untrusted; only an
//! explicit trusted record loads project instructions. home/AGENTS.md is the
//! person's own and always loads.
const std = @import("std");
const Io = std.Io;
const posix = std.posix;
const builtin = @import("builtin");

const Allocator = std.mem.Allocator;
const Value = std.json.Value;

pub const Trust = enum { trusted, untrusted, unknown };

const PROJECT_FILES = [_][]const u8{ "AGENTS.md", "CLAUDE.md" };
const GIT_TIMEOUT_S: u32 = 5;

// ---------------------------------------------------------------- git root

/// The git repository root of cwd (rev-parse --show-toplevel), or null when
/// cwd is not in a repository / git is unavailable / the call fails.
pub fn gitRoot(io: Io, alloc: Allocator, cwd: []const u8) ?[]const u8 {
    var child = std.process.spawn(io, .{
        .argv = &.{ "git", "rev-parse", "--show-toplevel" },
        .cwd = .{ .path = cwd },
        .stdin = .ignore,
        .stdout = .pipe,
        .stderr = .ignore,
        .pgid = 0,
    }) catch return null;
    var out_f = child.stdout.?;
    child.stdout = null;
    defer out_f.close(io);

    var buf: std.ArrayList(u8) = .empty;
    errdefer buf.deinit(alloc);
    const deadline: Io.Clock.Timestamp = .fromNow(io, .{ .raw = .fromSeconds(GIT_TIMEOUT_S), .clock = .awake });
    var term: ?std.process.Child.Term = null;
    const pid = child.id.?;
    var chunk: [4096]u8 = undefined;
    var eof = false;
    out_f.flags.nonblocking = true;
    while (true) {
        if (!eof) drainInto(io, out_f, &chunk, &buf, alloc, &eof) catch {};
        if (term == null) {
            if (reapLeader(pid)) |t| {
                term = t;
                child.id = null;
            }
        }
        if (term != null and eof) break;
        if (deadline.durationFromNow(io).raw.nanoseconds <= 0) {
            posix.kill(-pid, .KILL) catch {};
            _ = reapLeader(pid);
            child.id = null;
            buf.deinit(alloc);
            return null;
        }
        io.sleep(.{ .nanoseconds = 5 * std.time.ns_per_ms }, .awake) catch {};
    }
    const t = term.?;
    const code: u8 = switch (t) {
        .exited => |c| c,
        else => 1,
    };
    if (code != 0) {
        buf.deinit(alloc);
        return null;
    }
    const trimmed = std.mem.trim(u8, buf.items, " \t\r\n");
    if (trimmed.len == 0) {
        buf.deinit(alloc);
        return null;
    }
    const owned = alloc.dupe(u8, trimmed) catch {
        buf.deinit(alloc);
        return null;
    };
    buf.deinit(alloc);
    return owned;
}

/// The trust key: the git repository root, or cwd itself outside a repository.
pub fn projectKey(io: Io, alloc: Allocator, cwd: []const u8) ![]const u8 {
    if (gitRoot(io, alloc, cwd)) |root| return root;
    return try alloc.dupe(u8, cwd);
}

// ---------------------------------------------------------------- trust store

fn configPath(alloc: Allocator, home: []const u8) ![]const u8 {
    return std.fs.path.join(alloc, &.{ home, "config.json" });
}

/// Read projects[projectKey(cwd)] from <home>/config.json. Missing file, broken
/// JSON, non-object projects or an illegal value all yield unknown.
pub fn trust(io: Io, alloc: Allocator, home: []const u8, cwd: []const u8) Trust {
    const key = projectKey(io, alloc, cwd) catch return .unknown;
    defer alloc.free(key);
    const path = configPath(alloc, home) catch return .unknown;
    defer alloc.free(path);
    const bytes = Io.Dir.cwd().readFileAlloc(io, path, alloc, .limited(1 << 20)) catch return .unknown;
    defer alloc.free(bytes);
    var parsed = std.json.parseFromSlice(Value, alloc, bytes, .{}) catch return .unknown;
    defer parsed.deinit();
    if (parsed.value != .object) return .unknown;
    const projects = parsed.value.object.get("projects") orelse return .unknown;
    if (projects != .object) return .unknown;
    const level = projects.object.get(key) orelse return .unknown;
    if (level != .string) return .unknown;
    if (std.mem.eql(u8, level.string, "trusted")) return .trusted;
    if (std.mem.eql(u8, level.string, "untrusted")) return .untrusted;
    return .unknown;
}

/// Record projects[projectKey(cwd)] = trusted|untrusted, preserving every other
/// config.json key. Creates the file when absent.
pub fn setTrust(io: Io, alloc: Allocator, home: []const u8, cwd: []const u8, trusted: bool) !void {
    const key = try projectKey(io, alloc, cwd);
    defer alloc.free(key);
    const path = try configPath(alloc, home);
    defer alloc.free(path);

    // Load the existing config as a deep-owned value, or start empty.
    var root: Value = .{ .object = .empty };
    errdefer deinitValue(alloc, &root);
    if (Io.Dir.cwd().readFileAlloc(io, path, alloc, .limited(1 << 20))) |bytes| {
        defer alloc.free(bytes);
        if (std.json.parseFromSlice(Value, alloc, bytes, .{})) |parsed| {
            defer parsed.deinit();
            if (parsed.value == .object) {
                deinitValue(alloc, &root);
                root = try cloneValue(alloc, parsed.value);
            }
        } else |_| {}
    } else |_| {}

    // Ensure projects is an object.
    var projects = root.object.getPtr("projects");
    if (projects == null or projects.?.* != .object) {
        if (projects) |p| deinitValue(alloc, p);
        try root.object.put(alloc, try alloc.dupe(u8, "projects"), .{ .object = .empty });
        projects = root.object.getPtr("projects");
    }
    // Replace any existing entry: ObjectMap.put overwrites the value but keeps
    // the old key, so free the old value first and reuse the key when present.
    const value: Value = .{ .string = try alloc.dupe(u8, if (trusted) "trusted" else "untrusted") };
    if (projects.?.object.getPtr(key)) |old| {
        deinitValue(alloc, old);
        old.* = value;
    } else {
        try projects.?.object.put(alloc, try alloc.dupe(u8, key), value);
    }

    const bytes = try std.json.Stringify.valueAlloc(alloc, root, .{});
    defer alloc.free(bytes);
    defer deinitValue(alloc, &root);
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = path, .data = bytes });
}

// ---------------------------------------------------------------- instruction files

/// AGENTS.md (or CLAUDE.md) from the repository root down to cwd, outermost
/// first; the first existing name per directory wins.
pub fn projectFiles(io: Io, alloc: Allocator, cwd: []const u8) ![][]const u8 {
    const root = gitRoot(io, alloc, cwd) orelse try alloc.dupe(u8, cwd);
    defer alloc.free(root);

    // Collect dirs from cwd up to root (inclusive), then reverse for outermost-first.
    var dirs: std.ArrayList([]const u8) = .empty;
    defer {
        for (dirs.items) |d| alloc.free(d);
        dirs.deinit(alloc);
    }
    var cur = try alloc.dupe(u8, cwd);
    defer alloc.free(cur);
    while (true) {
        try dirs.append(alloc, try alloc.dupe(u8, cur));
        if (std.mem.eql(u8, cur, root)) break;
        const parent = std.fs.path.dirname(cur) orelse break;
        if (parent.len >= cur.len) break; // reached filesystem root without matching
        const next = try alloc.dupe(u8, parent);
        alloc.free(cur);
        cur = next;
        // Stop if we passed root (root not an ancestor): keep only up to root.
        if (!std.mem.startsWith(u8, cur, root)) {
            // cwd was not under root after all; fall back to cwd-only.
            for (dirs.items) |d| alloc.free(d);
            dirs.clearRetainingCapacity();
            try dirs.append(alloc, try alloc.dupe(u8, cwd));
            break;
        }
    }

    var found: std.ArrayList([]const u8) = .empty;
    errdefer {
        for (found.items) |f| alloc.free(f);
        found.deinit(alloc);
    }
    var i = dirs.items.len;
    while (i > 0) {
        i -= 1;
        for (PROJECT_FILES) |name| {
            const p = try std.fs.path.join(alloc, &.{ dirs.items[i], name });
            if (Io.Dir.cwd().access(io, p, .{})) |_| {
                try found.append(alloc, p);
                break;
            } else |_| {
                alloc.free(p);
            }
        }
    }
    return try found.toOwnedSlice(alloc);
}

pub fn freePaths(alloc: Allocator, paths: [][]const u8) void {
    for (paths) |p| alloc.free(p);
    alloc.free(paths);
}

/// The person's own global instructions: <home>/AGENTS.md, or null.
pub fn userFile(io: Io, alloc: Allocator, home: []const u8) ?[]const u8 {
    const p = std.fs.path.join(alloc, &.{ home, "AGENTS.md" }) catch return null;
    Io.Dir.cwd().access(io, p, .{}) catch {
        alloc.free(p);
        return null;
    };
    return p;
}

// ---------------------------------------------------------------- context block

fn environment(io: Io, alloc: Allocator, cwd: []const u8) ![]const u8 {
    var buf: std.ArrayList(u8) = .empty;
    errdefer buf.deinit(alloc);
    try buf.appendSlice(alloc, "cwd: ");
    try buf.appendSlice(alloc, cwd);
    try buf.appendSlice(alloc, "\nos: ");
    try buf.appendSlice(alloc, @tagName(builtin.os.tag));
    try buf.appendSlice(alloc, "\nshell: bash (commands run in bash -lc)");
    const now = Io.Clock.real.now(io);
    const epoch = now.toSeconds();
    const es = std.time.epoch.EpochSeconds{ .secs = @intCast(epoch) };
    const yd = es.getEpochDay().calculateYearDay();
    const md = yd.calculateMonthDay();
    const date = try std.fmt.allocPrint(alloc, "{d}-{d:0>2}-{d:0>2}", .{ yd.year, md.month.numeric(), md.day_index + 1 });
    defer alloc.free(date);
    try buf.appendSlice(alloc, "\ndate: ");
    try buf.appendSlice(alloc, date);
    if (gitRoot(io, alloc, cwd)) |root| {
        defer alloc.free(root);
        try buf.appendSlice(alloc, "\ngit repository: ");
        try buf.appendSlice(alloc, root);
    }
    return try buf.toOwnedSlice(alloc);
}

/// Append one instruction file wrapped in its tag, truncated past max_chars.
fn appendInstruction(alloc: Allocator, buf: *std.ArrayList(u8), io: Io, path: []const u8, tag: []const u8, max_chars: usize) !void {
    const text = Io.Dir.cwd().readFileAlloc(io, path, alloc, .limited(1 << 20)) catch return;
    defer alloc.free(text);
    const trimmed = std.mem.trim(u8, text, " \t\r\n");
    try buf.appendSlice(alloc, "\n<");
    try buf.appendSlice(alloc, tag);
    try buf.appendSlice(alloc, " path=\"");
    try buf.appendSlice(alloc, path);
    try buf.appendSlice(alloc, "\">\n");
    if (trimmed.len > max_chars) {
        try buf.appendSlice(alloc, trimmed[0..max_chars]);
        try buf.appendSlice(alloc, "\n…[truncated; full file: ");
        try buf.appendSlice(alloc, path);
        try buf.appendSlice(alloc, "]");
    } else {
        try buf.appendSlice(alloc, trimmed);
    }
    try buf.appendSlice(alloc, "\n</");
    try buf.appendSlice(alloc, tag);
    try buf.appendSlice(alloc, ">");
}

/// The environment + instructions block sent once with the first user message.
/// project=false (undecided or untrusted) skips project files entirely.
pub fn contextBlock(io: Io, alloc: Allocator, home: []const u8, cwd: []const u8, project: bool, max_chars: usize) ![]const u8 {
    var buf: std.ArrayList(u8) = .empty;
    errdefer buf.deinit(alloc);
    try buf.appendSlice(alloc, "<context>\n<environment>\n");
    const env = try environment(io, alloc, cwd);
    defer alloc.free(env);
    try buf.appendSlice(alloc, env);
    try buf.appendSlice(alloc, "\n</environment>");

    if (userFile(io, alloc, home)) |mine| {
        defer alloc.free(mine);
        try appendInstruction(alloc, &buf, io, mine, "user_instructions", max_chars);
    }
    if (project) {
        const files = try projectFiles(io, alloc, cwd);
        defer freePaths(alloc, files);
        for (files) |f| {
            try appendInstruction(alloc, &buf, io, f, "project_instructions", max_chars);
        }
    }
    try buf.appendSlice(alloc, "\n</context>\n\n");
    return try buf.toOwnedSlice(alloc);
}

// ---------------------------------------------------------------- value helpers

fn deinitValue(alloc: Allocator, v: *Value) void {
    switch (v.*) {
        .array => |*a| {
            for (a.items) |*it| deinitValue(alloc, it);
            a.deinit();
        },
        .object => |*o| {
            var it = o.iterator();
            while (it.next()) |e| {
                alloc.free(e.key_ptr.*);
                deinitValue(alloc, e.value_ptr);
            }
            o.deinit(alloc);
        },
        .string, .number_string => |s| alloc.free(s),
        else => {},
    }
}

fn cloneValue(alloc: Allocator, v: Value) !Value {
    switch (v) {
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
            while (it.next()) |e| {
                try out.put(alloc, try alloc.dupe(u8, e.key_ptr.*), try cloneValue(alloc, e.value_ptr.*));
            }
            return .{ .object = out };
        },
        .string => |s| return .{ .string = try alloc.dupe(u8, s) },
        .number_string => |s| return .{ .number_string = try alloc.dupe(u8, s) },
        else => return v,
    }
}

// ---------------------------------------------------------------- subprocess helpers

fn drainInto(io: Io, f: Io.File, chunk: []u8, buf: *std.ArrayList(u8), alloc: Allocator, eof: *bool) !void {
    while (true) {
        const n = f.readStreaming(io, &.{chunk}) catch |err| switch (err) {
            error.WouldBlock => return,
            else => {
                eof.* = true;
                return;
            },
        };
        if (n == 0) {
            eof.* = true;
            return;
        }
        try buf.appendSlice(alloc, chunk[0..n]);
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
                const s: u32 = @bitCast(status);
                if (posix.W.IFEXITED(s)) return .{ .exited = posix.W.EXITSTATUS(s) };
                if (posix.W.IFSIGNALED(s)) return .{ .signal = posix.W.TERMSIG(s) };
                return .{ .unknown = s };
            },
            .INTR => continue,
            else => return .{ .unknown = 0 },
        }
    }
}
