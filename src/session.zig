//! T-1 session layer: session directory layout, transcript read/write,
//! sha-based adoption, journal append and accounting status line.
//!
//! Semantics (PLAN.md rev2):
//! - trace dir lives OUTSIDE the session tree: <home>/trace/<id>.
//! - local parse failure never rolls back the file; caller keeps its in-memory version.
const std = @import("std");
const Io = std.Io;

pub const Session = struct {
    /// <home>/sessions/<id> absolute path
    root: []const u8,
    /// <root>/.state
    state_dir: []const u8,
    /// <home>/trace/<id> — outside the session tree!
    trace_dir: []const u8,

    /// Open or create the session directory layout:
    /// root/{config.json,transcript.json,log/journal.jsonl,log/tool-outputs/}
    /// + state_dir/{meta.json,transcript.last_good.json} + trace_dir/requests.jsonl
    /// `home` is passed in (tests use tmpDir; never touches real ~/.zighand).
    pub fn open(io: Io, alloc: std.mem.Allocator, home: []const u8, id: []const u8) !Session {
        const root = try std.fs.path.join(alloc, &.{ home, "sessions", id });
        errdefer alloc.free(root);
        const state_dir = try std.fs.path.join(alloc, &.{ root, ".state" });
        errdefer alloc.free(state_dir);
        const trace_dir = try std.fs.path.join(alloc, &.{ home, "trace", id });
        errdefer alloc.free(trace_dir);

        const log_dir = try std.fs.path.join(alloc, &.{ root, "log" });
        defer alloc.free(log_dir);
        const tool_dir = try std.fs.path.join(alloc, &.{ log_dir, "tool-outputs" });
        defer alloc.free(tool_dir);

        const cwd = Io.Dir.cwd();
        for ([_][]const u8{ root, log_dir, tool_dir, state_dir, trace_dir }) |d| {
            try cwd.createDirPath(io, d);
        }

        try ensureFile(io, alloc, root, "config.json", "{}\n");
        try ensureFile(io, alloc, root, "transcript.json", "{\"items\":[]}\n");
        try ensureFile(io, alloc, log_dir, "journal.jsonl", "");
        try ensureFile(io, alloc, state_dir, "meta.json", "{}\n");
        try ensureFile(io, alloc, state_dir, "transcript.last_good.json", "{\"items\":[]}\n");
        try ensureFile(io, alloc, trace_dir, "requests.jsonl", "");

        return .{ .root = root, .state_dir = state_dir, .trace_dir = trace_dir };
    }

    pub fn deinit(self: *Session, alloc: std.mem.Allocator) void {
        alloc.free(self.root);
        alloc.free(self.state_dir);
        alloc.free(self.trace_dir);
        self.* = undefined;
    }
};

/// Create `dir/rel` with `default` content only if it does not exist yet.
fn ensureFile(io: Io, alloc: std.mem.Allocator, dir: []const u8, rel: []const u8, default: []const u8) !void {
    const p = try std.fs.path.join(alloc, &.{ dir, rel });
    defer alloc.free(p);
    const cwd = Io.Dir.cwd();
    cwd.access(io, p, .{}) catch |err| switch (err) {
        error.FileNotFound => return cwd.writeFile(io, .{ .sub_path = p, .data = default }),
        else => return err,
    };
}

pub const Transcript = struct {
    /// transcript.json format: {"items":[...]}; items is a std.json.Value array
    /// (M1 does not type items). Missing file yields empty items.
    pub fn load(io: Io, alloc: std.mem.Allocator, path: []const u8) !std.json.Parsed(std.json.Value) {
        const bytes = Io.Dir.cwd().readFileAlloc(io, path, alloc, .unlimited) catch |err| switch (err) {
            error.FileNotFound => return emptyTranscript(alloc),
            else => return err,
        };
        defer alloc.free(bytes);
        return std.json.parseFromSlice(std.json.Value, alloc, bytes, .{});
    }

    /// Write {"items":...}; on success record sha256 in meta; when good=true
    /// also copy to .state/transcript.last_good.json.
    pub fn save(io: Io, alloc: std.mem.Allocator, session: *const Session, items: std.json.Value, good: bool) !void {
        var wrapper_map: std.json.ObjectMap = .empty;
        defer wrapper_map.deinit(alloc);
        try wrapper_map.put(alloc, "items", items);
        const bytes = try std.json.Stringify.valueAlloc(alloc, std.json.Value{ .object = wrapper_map }, .{});
        defer alloc.free(bytes);

        const cwd = Io.Dir.cwd();
        const tp = try std.fs.path.join(alloc, &.{ session.root, "transcript.json" });
        defer alloc.free(tp);
        try cwd.writeFile(io, .{ .sub_path = tp, .data = bytes });

        const sha = try sha256Hex(alloc, bytes);
        const meta = try std.fmt.allocPrint(alloc, "{{\"transcript_sha256\":\"{s}\",\"good\":{}}}\n", .{ sha, good });
        defer alloc.free(meta);
        const mp = try std.fs.path.join(alloc, &.{ session.state_dir, "meta.json" });
        defer alloc.free(mp);
        try cwd.writeFile(io, .{ .sub_path = mp, .data = meta });

        if (good) {
            const gp = try std.fs.path.join(alloc, &.{ session.state_dir, "transcript.last_good.json" });
            defer alloc.free(gp);
            try cwd.writeFile(io, .{ .sub_path = gp, .data = bytes });
        }
    }
};

fn emptyTranscript(alloc: std.mem.Allocator) !std.json.Parsed(std.json.Value) {
    const arena = try alloc.create(std.heap.ArenaAllocator);
    errdefer alloc.destroy(arena);
    arena.* = std.heap.ArenaAllocator.init(alloc);
    errdefer arena.deinit();
    const a = arena.allocator();
    var map: std.json.ObjectMap = .empty;
    try map.put(a, "items", .{ .array = std.json.Array.init(a) });
    return .{ .arena = arena, .value = .{ .object = map } };
}

pub const Adoption = union(enum) {
    /// sha identical
    unchanged,
    /// edit adopted (caller owns `items` and is responsible for tailing)
    loaded: struct { items: std.json.Value },
    /// parse failure: keep in-memory version, never roll back the file (PLAN.md semantics ②)
    rejected_local: struct { reason: []const u8 },
};

/// Read transcript.json and compare against expected_sha; if different, parse.
/// Parse failure / structure not {"items":[...]} → rejected_local
/// (updating sha to avoid repeated reports is the caller's business).
pub fn adopt(io: Io, alloc: std.mem.Allocator, session: *const Session, expected_sha: []const u8) !Adoption {
    const tp = try std.fs.path.join(alloc, &.{ session.root, "transcript.json" });
    defer alloc.free(tp);
    const bytes = try Io.Dir.cwd().readFileAlloc(io, tp, alloc, .unlimited);
    defer alloc.free(bytes);

    const sha = try sha256Hex(alloc, bytes);
    if (std.mem.eql(u8, &sha, expected_sha)) return .unchanged;

    const parsed = std.json.parseFromSlice(std.json.Value, alloc, bytes, .{}) catch
        return .{ .rejected_local = .{ .reason = "transcript.json is not valid JSON" } };
    defer parsed.deinit();

    const items = switch (parsed.value) {
        .object => |o| o.get("items") orelse
            return .{ .rejected_local = .{ .reason = "transcript.json has no \"items\" field" } },
        else => return .{ .rejected_local = .{ .reason = "transcript.json top level is not an object" } },
    };
    switch (items) {
        .array => {},
        else => return .{ .rejected_local = .{ .reason = "transcript.json \"items\" is not an array" } },
    }

    // Transfer ownership to the caller: deep-clone into `alloc`, then drop the parse arena.
    const cloned = try cloneValue(alloc, items);
    return .{ .loaded = .{ .items = cloned } };
}

fn cloneValue(alloc: std.mem.Allocator, v: std.json.Value) error{OutOfMemory}!std.json.Value {
    switch (v) {
        .null => return .null,
        .bool => |b| return .{ .bool = b },
        .integer => |n| return .{ .integer = n },
        .float => |f| return .{ .float = f },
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
            while (it.next()) |e| {
                try out.put(alloc, try alloc.dupe(u8, e.key_ptr.*), try cloneValue(alloc, e.value_ptr.*));
            }
            return .{ .object = out };
        },
    }
}

pub fn sha256Hex(alloc: std.mem.Allocator, bytes: []const u8) ![64]u8 {
    _ = alloc;
    var digest: [std.crypto.hash.sha2.Sha256.digest_length]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(bytes, &digest, .{});
    return std.fmt.bytesToHex(digest, .lower);
}

/// Append one JSON line to log/journal.jsonl (append-only, never rewrite).
pub fn journal(io: Io, session: *const Session, line: []const u8) !void {
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const jp = try std.fmt.bufPrint(&buf, "{s}/log/journal.jsonl", .{session.root});
    var f = try Io.Dir.cwd().createFile(io, jp, .{ .truncate = false });
    defer f.close(io);
    const off = try f.length(io);
    try f.writePositionalAll(io, line, off);
    try f.writePositionalAll(io, "\n", off + line.len);
}

/// "[harness] turn N | context X tokens | total in A out B | cost $C | E min elapsed"
pub fn statusLine(alloc: std.mem.Allocator, turn: u32, context_tokens: u64, input_tokens: u64, output_tokens: u64, cost_usd: f64, elapsed_s: f64) ![]const u8 {
    return std.fmt.allocPrint(
        alloc,
        "[harness] turn {d} | context {d} tokens | total in {d} out {d} | cost ${d:.4} | {d:.1} min elapsed",
        .{ turn, context_tokens, input_tokens, output_tokens, cost_usd, elapsed_s / 60.0 },
    );
}