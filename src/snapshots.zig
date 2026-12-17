//! M4 per-turn working-directory snapshots for --undo. Semantics follow
//! FreeHand snapshots.py @ f0e2395 (contract: docs/m4-snapshots-interface.md):
//! one private git repository per folder under <home>/snapshots/, shared by
//! all its sessions; the work tree is the folder itself. Nothing is written
//! to the project's own repository, index or branches. undo takes back the
//! last turn's edits newest-first, keeping other people's changes through a
//! single merge-file pass; same-line conflicts refuse the whole restore.
const std = @import("std");
const builtin = @import("builtin");
const Io = std.Io;
const posix = std.posix;

pub const TIMEOUT_S: u32 = 30;
pub const MAX_FILE_BYTES: usize = 1024 * 1024;
pub const ALWAYS_LEFT_OUT = [_][]const u8{
    "node_modules/", ".venv/", "venv/", "__pycache__/", "*.pyc",
    ".mypy_cache/", ".pytest_cache/", ".ruff_cache/", ".tox/", ".DS_Store",
};

const Allocator = std.mem.Allocator;

/// The folder's snapshot repository, shared by every session that works in it.
pub fn storeFor(alloc: Allocator, home: []const u8, workdir: []const u8) ![]const u8 {
    const io = std.Options.debug_io;
    const real = try realpathPlain(io, alloc, workdir);
    defer alloc.free(real);
    return storeForReal(alloc, home, real);
}

/// realPathFileAlloc returns a sentinel slice; plain dupe so alloc.free matches.
fn realpathPlain(io: Io, alloc: Allocator, path: []const u8) ![]const u8 {
    const real = try Io.Dir.cwd().realPathFileAlloc(io, path, alloc);
    defer alloc.free(real);
    return alloc.dupe(u8, real);
}

fn storeForReal(alloc: Allocator, home: []const u8, real: []const u8) ![]const u8 {
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(real, &digest, .{});
    const hex = std.fmt.bytesToHex(digest, .lower);
    const base = std.fs.path.basename(real);
    const name = if (base.len == 0 or std.mem.eql(u8, base, "/")) "root" else base;
    return std.fmt.allocPrint(alloc, "{s}/snapshots/{s}-{s}", .{ home, name, hex[0..16] });
}

pub const Entry = struct {
    commit: []const u8,
    label: []const u8,
    time: f64,
    owner: []const u8,
    end: ?[]const u8 = null,
    end_time: ?f64 = null,

    fn deinit(self: *Entry, alloc: Allocator) void {
        alloc.free(self.commit);
        alloc.free(self.label);
        alloc.free(self.owner);
        if (self.end) |e| alloc.free(e);
        self.* = undefined;
    }
};

pub const Change = struct {
    /// Relative to the files now: A added-then-removed, D deleted-then-restored, M modified.
    status: u8,
    path: []const u8,
};

pub const UndoResult = struct {
    entry: Entry,
    changes: []Change,
};

/// One file version inside a commit: mode + object id, or merged bytes.
const Version = union(enum) {
    blob: struct { mode: []const u8, oid: []const u8 },
    bytes: []const u8,
    absent,

    fn eql(a: Version, b: Version) bool {
        return switch (a) {
            .absent => b == .absent,
            .blob => |x| switch (b) {
                .blob => |y| std.mem.eql(u8, x.mode, y.mode) and std.mem.eql(u8, x.oid, y.oid),
                else => false,
            },
            .bytes => |x| switch (b) {
                .bytes => |y| std.mem.eql(u8, x, y),
                else => false,
            },
        };
    }
};

const Step = struct {
    path: []const u8,
    how: enum { restore, kept, conflict },
    result: Version,
    source: []const u8,
};

pub const Snapshots = struct {
    io: Io,
    alloc: Allocator,
    git_dir: []const u8,
    index_path: []const u8,
    workdir: []const u8,
    session_id: []const u8,
    disabled: ?[]const u8 = null,
    permanent_disabled: bool = false,
    consecutive_timeouts: u32 = 0,
    /// Environment for git children: parent env minus GIT_* variables.
    env: std.process.Environ.Map,
    /// flock held across one logical operation (reentrant within the process).
    held: u32 = 0,
    lock_file: ?Io.File = null,

    pub fn init(io: Io, alloc: Allocator, home: []const u8, session_dir: []const u8, session_id: []const u8, workdir: []const u8) !Snapshots {
        const real = try realpathPlain(io, alloc, workdir);
        errdefer alloc.free(real);
        const git_dir = try storeForReal(alloc, home, real);
        errdefer alloc.free(git_dir);
        const index_path = try std.fs.path.join(alloc, &.{ session_dir, "snapshots.json" });
        errdefer alloc.free(index_path);
        const sid = try alloc.dupe(u8, session_id);
        errdefer alloc.free(sid);

        var env = std.process.Environ.Map.init(alloc);
        errdefer env.deinit();
        try copyEnvSansGit(&env, alloc);

        var self: Snapshots = .{
            .io = io,
            .alloc = alloc,
            .git_dir = git_dir,
            .index_path = index_path,
            .workdir = real,
            .session_id = sid,
            .env = env,
        };
        // Working directly in $HOME or / would snapshot the world: off for good.
        if (std.mem.eql(u8, real, "/")) {
            self.disabled = try alloc.dupe(u8, "undo is off when working directly in /");
            self.permanent_disabled = true;
        } else if (std.c.getenv("HOME")) |h| {
            const user_home = std.mem.span(h);
            if (std.mem.eql(u8, real, user_home)) {
                self.disabled = try std.fmt.allocPrint(alloc, "undo is off when working directly in {s}", .{real});
                self.permanent_disabled = true;
            }
        }
        return self;
    }

    pub fn deinit(self: *Snapshots, alloc: Allocator) void {
        if (self.lock_file) |f| f.close(self.io);
        self.env.deinit();
        if (self.disabled) |d| alloc.free(d);
        alloc.free(self.git_dir);
        alloc.free(self.index_path);
        alloc.free(self.workdir);
        alloc.free(self.session_id);
        self.* = undefined;
    }

    // ---- index ----------------------------------------------------------

    pub fn entries(self: *Snapshots) ![]Entry {
        const bytes = Io.Dir.cwd().readFileAlloc(self.io, self.index_path, self.alloc, .limited(16 << 20)) catch return &.{};
        defer self.alloc.free(bytes);
        var parsed = std.json.parseFromSlice(std.json.Value, self.alloc, bytes, .{}) catch return &.{};
        defer parsed.deinit();
        if (parsed.value != .array) return &.{};
        var out: std.ArrayList(Entry) = .empty;
        errdefer {
            for (out.items) |*e| e.deinit(self.alloc);
            out.deinit(self.alloc);
        }
        for (parsed.value.array.items) |item| {
            if (item != .object) continue;
            const c = item.object.get("commit") orelse continue;
            if (c != .string) continue;
            const e: Entry = .{
                .commit = try self.alloc.dupe(u8, c.string),
                .label = try self.alloc.dupe(u8, jsonString(item.object.get("label"))),
                .time = jsonNumber(item.object.get("time")),
                .owner = try self.alloc.dupe(u8, jsonString(item.object.get("owner"))),
                .end = if (jsonStringOrNull(item.object.get("end"))) |s| try self.alloc.dupe(u8, s) else null,
                .end_time = if (item.object.get("end_time")) |v| jsonNumberOpt(v) else null,
            };
            try out.append(self.alloc, e);
        }
        return out.toOwnedSlice(self.alloc);
    }

    fn saveEntries(self: *Snapshots, es: []const Entry) !void {
        var buf: std.ArrayList(u8) = .empty;
        defer buf.deinit(self.alloc);
        try buf.appendSlice(self.alloc, "[");
        for (es, 0..) |e, i| {
            if (i > 0) try buf.appendSlice(self.alloc, ",");
            const cj = try std.json.Stringify.valueAlloc(self.alloc, std.json.Value{ .string = e.commit }, .{});
            defer self.alloc.free(cj);
            const lj = try std.json.Stringify.valueAlloc(self.alloc, std.json.Value{ .string = e.label }, .{});
            defer self.alloc.free(lj);
            const oj = try std.json.Stringify.valueAlloc(self.alloc, std.json.Value{ .string = e.owner }, .{});
            defer self.alloc.free(oj);
            const head = try std.fmt.allocPrint(self.alloc, "{{\"commit\":{s},\"label\":{s},\"time\":{d},\"owner\":{s}", .{ cj, lj, e.time, oj });
            defer self.alloc.free(head);
            try buf.appendSlice(self.alloc, head);
            if (e.end) |end| {
                const ej = try std.json.Stringify.valueAlloc(self.alloc, std.json.Value{ .string = end }, .{});
                defer self.alloc.free(ej);
                const tail = try std.fmt.allocPrint(self.alloc, ",\"end\":{s},\"end_time\":{d}", .{ ej, e.end_time orelse e.time });
                defer self.alloc.free(tail);
                try buf.appendSlice(self.alloc, tail);
            }
            try buf.appendSlice(self.alloc, "}");
        }
        try buf.appendSlice(self.alloc, "]\n");
        try Io.Dir.cwd().writeFile(self.io, .{ .sub_path = self.index_path, .data = buf.items });
    }

    // ---- checkpoint / finish ---------------------------------------------

    pub fn checkpoint(self: *Snapshots, label: []const u8) !?[]const u8 {
        if (self.permanent_disabled) return null;
        const short = label[0..@min(label.len, 200)];
        const msg = try std.fmt.allocPrint(self.alloc, "before: {s}", .{short});
        defer self.alloc.free(msg);
        const commit = self.commitAll(msg) catch |err| {
            try self.noteFailure(err);
            return null;
        };
        errdefer self.alloc.free(commit);
        self.consecutive_timeouts = 0;
        if (self.disabled) |d| {
            self.alloc.free(d);
            self.disabled = null;
        }
        var es = try self.entries();
        defer {
            for (es) |*e| e.deinit(self.alloc);
            self.alloc.free(es);
        }
        const grown = try self.alloc.realloc(es, es.len + 1);
        es = grown;
        es[es.len - 1] = .{
            .commit = try self.alloc.dupe(u8, commit),
            .label = try self.alloc.dupe(u8, short),
            .time = nowSeconds(self.io),
            .owner = try self.alloc.dupe(u8, self.session_id),
        };
        try self.saveEntries(es);
        return commit;
    }

    fn noteFailure(self: *Snapshots, err: anyerror) !void {
        if (self.disabled) |d| {
            self.alloc.free(d);
            self.disabled = null;
        }
        if (err == error.SnapshotTimeout) {
            self.consecutive_timeouts += 1;
            if (self.consecutive_timeouts >= 2) {
                self.permanent_disabled = true;
                self.disabled = try std.fmt.allocPrint(self.alloc, "undo is off for this session: snapshot took longer than {d}s (too many files?)", .{TIMEOUT_S});
            } else {
                self.disabled = try std.fmt.allocPrint(self.alloc, "undo is off until the next checkpoint succeeds: snapshot took longer than {d}s", .{TIMEOUT_S});
            }
        } else {
            self.consecutive_timeouts = 0;
            if (err == error.GitMissing) self.permanent_disabled = true;
            const reason = if (self.permanent_disabled) "for this session" else "until the next checkpoint succeeds";
            self.disabled = try std.fmt.allocPrint(self.alloc, "undo is off {s}: {s}", .{ reason, @errorName(err) });
        }
    }

    pub fn finish(self: *Snapshots, commit: []const u8) !void {
        try self.lock();
        defer self.unlock();
        const end = try self.commitAll("turn end");
        defer self.alloc.free(end);
        const es = try self.entries();
        defer {
            for (es) |*e| e.deinit(self.alloc);
            self.alloc.free(es);
        }
        for (es) |*e| {
            if (std.mem.eql(u8, e.commit, commit)) {
                if (e.end) |old| self.alloc.free(old);
                e.end = try self.alloc.dupe(u8, end);
                e.end_time = nowSeconds(self.io);
            }
        }
        try self.saveEntries(es);
    }

    // ---- undo --------------------------------------------------------------

    pub fn undo(self: *Snapshots) !?UndoResult {
        if (self.permanent_disabled) return error.UndoDisabled;
        var es = try self.entries();
        defer {
            for (es) |*e| e.deinit(self.alloc);
            self.alloc.free(es);
        }
        if (es.len == 0) return null;
        const last = es[es.len - 1];
        if (last.end == null) return error.NoTurnEnd;

        try self.lock();
        defer self.unlock();
        try self.checkOverlap(es, last);

        const planned = try self.planOne(last);
        defer {
            self.alloc.free(planned.now);
            for (planned.steps) |s| {
                self.alloc.free(s.path);
                freeVersion(self.alloc, s.result);
            }
            self.alloc.free(planned.steps);
        }
        // Refuse before touching anything: conflicts and unsafe paths both keep
        // the files and the checkpoints exactly as they are.
        for (planned.steps) |s| {
            if (s.how == .conflict) return error.Conflict;
        }
        try self.checkRestore(planned.steps);
        const changes = try self.apply(planned.now, planned.steps);
        errdefer {
            for (changes) |c| self.alloc.free(c.path);
            self.alloc.free(changes);
        }
        try self.saveEntries(es[0 .. es.len - 1]);
        return .{
            .entry = .{
                .commit = try self.alloc.dupe(u8, last.commit),
                .label = try self.alloc.dupe(u8, last.label),
                .time = last.time,
                .owner = try self.alloc.dupe(u8, last.owner),
                .end = if (last.end) |e| try self.alloc.dupe(u8, e) else null,
                .end_time = last.end_time,
            },
            .changes = changes,
        };
    }

    /// Another session's checkpoint window overlapping this turn makes
    /// authorship ambiguous (snapshots.py plan()).
    fn checkOverlap(self: *Snapshots, es: []const Entry, last: Entry) !void {
        const sessions_dir = std.fs.path.dirname(std.fs.path.dirname(self.index_path) orelse return) orelse return;
        var dir = Io.Dir.cwd().openDir(self.io, sessions_dir, .{ .iterate = true }) catch return;
        defer dir.close(self.io);
        var it = dir.iterate();
        while (try it.next(self.io)) |ent| {
            if (ent.kind != .directory) continue;
            const other_index = try std.fs.path.join(self.alloc, &.{ sessions_dir, ent.name, "snapshots.json" });
            defer self.alloc.free(other_index);
            if (std.mem.eql(u8, other_index, self.index_path)) continue;
            const cfg_path = try std.fs.path.join(self.alloc, &.{ sessions_dir, ent.name, "config.json" });
            defer self.alloc.free(cfg_path);
            const cfg_bytes = Io.Dir.cwd().readFileAlloc(self.io, cfg_path, self.alloc, .limited(1 << 20)) catch continue;
            defer self.alloc.free(cfg_bytes);
            var cfg = std.json.parseFromSlice(std.json.Value, self.alloc, cfg_bytes, .{}) catch continue;
            defer cfg.deinit();
            if (cfg.value != .object) continue;
            const wd = jsonStringOrNull(cfg.value.object.get("workdir")) orelse continue;
            const wd_real = realpathPlain(self.io, self.alloc, wd) catch continue;
            defer self.alloc.free(wd_real);
            if (!std.mem.eql(u8, wd_real, self.workdir)) continue;

            const bytes = Io.Dir.cwd().readFileAlloc(self.io, other_index, self.alloc, .limited(16 << 20)) catch continue;
            defer self.alloc.free(bytes);
            var parsed = std.json.parseFromSlice(std.json.Value, self.alloc, bytes, .{}) catch continue;
            defer parsed.deinit();
            if (parsed.value != .array) continue;
            for (parsed.value.array.items) |item| {
                if (item != .object) continue;
                const owner = jsonString(item.object.get("owner"));
                if (!std.mem.eql(u8, owner, ent.name)) continue;
                const oc = jsonString(item.object.get("commit"));
                if (std.mem.eql(u8, oc, last.commit)) continue;
                const t = jsonNumber(item.object.get("time"));
                const et = if (item.object.get("end_time")) |v| jsonNumberOpt(v) orelse std.math.inf(f64) else std.math.inf(f64);
                const last_end = last.end_time orelse std.math.inf(f64);
                if (t < last_end and et > last.time) return error.OverlapAmbiguous;
            }
        }
        _ = es;
    }

    const Planned = struct { now: []const u8, steps: []Step };

    fn planOne(self: *Snapshots, last: Entry) !Planned {
        const now = try self.commitAll("before safe restore");
        errdefer self.alloc.free(now);
        const end = last.end.?;

        // owned: every path the turn changed between its checkpoint and end.
        const diff = try self.git(&.{ "diff", "--name-status", "--no-renames", "-z", last.commit, end }, true);
        defer self.alloc.free(diff);
        var owned: std.ArrayList([]const u8) = .empty;
        defer {
            for (owned.items) |p| self.alloc.free(p);
            owned.deinit(self.alloc);
        }
        var parts = std.mem.splitScalar(u8, diff, 0);
        while (parts.next()) |status| {
            if (status.len == 0) continue;
            const path = parts.next() orelse break;
            if (path.len == 0) continue;
            try owned.append(self.alloc, try self.alloc.dupe(u8, path));
        }

        var tree_now = try self.treeOf(now, owned.items);
        defer freeTree(self.alloc, &tree_now);
        var tree_start = try self.treeOf(last.commit, owned.items);
        defer freeTree(self.alloc, &tree_start);
        var tree_end = try self.treeOf(end, owned.items);
        defer freeTree(self.alloc, &tree_end);

        var steps: std.ArrayList(Step) = .empty;
        errdefer {
            for (steps.items) |s| {
                self.alloc.free(s.path);
                freeVersion(self.alloc, s.result);
            }
            steps.deinit(self.alloc);
        }
        for (owned.items) |path| {
            const before = tree_start.get(path) orelse Version.absent;
            const after = tree_end.get(path) orelse Version.absent;
            if (Version.eql(before, after)) continue;
            var result: Version = tree_now.get(path) orelse Version.absent;
            var how: @FieldType(Step, "how") = .restore;
            var source: []const u8 = now;
            if (Version.eql(result, after)) {
                result = before;
                source = last.commit;
            } else {
                const merged = try self.mergeVersions(result, after, before);
                if (merged) |bytes| {
                    result = .{ .bytes = bytes };
                    how = .kept;
                } else {
                    how = .conflict;
                    source = last.commit;
                    result = before;
                }
            }
            // Skip paths whose restore would not change anything.
            const current = tree_now.get(path) orelse Version.absent;
            if (Version.eql(result, current)) continue;
            if (result == .bytes and current == .blob) {
                const text = try self.versionText(current);
                defer if (text) |t| self.alloc.free(t);
                if (text != null and std.mem.eql(u8, text.?, result.bytes)) continue;
            }
            try steps.append(self.alloc, .{
                .path = try self.alloc.dupe(u8, path),
                .how = how,
                .result = try cloneVersion(self.alloc, result, mergedOwnership(how)),
                .source = source,
            });
            // mergeVersions gave ownership of its bytes to result already when kept.
            if (how == .kept and result == .bytes) {
                // cloneVersion duplicated; free the original merged buffer.
                self.alloc.free(result.bytes);
            }
        }
        return .{ .now = now, .steps = try steps.toOwnedSlice(self.alloc) };
    }

    fn treeOf(self: *Snapshots, commit: []const u8, paths: []const []const u8) !std.StringHashMap(Version) {
        var map = std.StringHashMap(Version).init(self.alloc);
        errdefer freeTree(self.alloc, &map);
        if (paths.len == 0) return map;
        var argv: std.ArrayList([]const u8) = .empty;
        defer argv.deinit(self.alloc);
        try argv.appendSlice(self.alloc, &.{ "ls-tree", "-r", "-z", "--full-tree", commit, "--" });
        try argv.appendSlice(self.alloc, paths);
        const out = try self.git(argv.items, true);
        defer self.alloc.free(out);
        var rows = std.mem.splitScalar(u8, out, 0);
        while (rows.next()) |row| {
            if (row.len == 0) continue;
            const tab = std.mem.indexOfScalar(u8, row, '\t') orelse continue;
            const meta = row[0..tab];
            const path = row[tab + 1 ..];
            var fields = std.mem.splitScalar(u8, meta, ' ');
            const mode = fields.next() orelse continue;
            _ = fields.next() orelse continue; // type
            const oid = fields.next() orelse continue;
            const key = try self.alloc.dupe(u8, path);
            errdefer self.alloc.free(key);
            try map.put(key, .{ .blob = .{
                .mode = try self.alloc.dupe(u8, mode),
                .oid = try self.alloc.dupe(u8, oid),
            } });
        }
        return map;
    }

    /// Bytes when lines can be merged: regular file modes only, no NUL.
    fn versionText(self: *Snapshots, v: Version) !?[]const u8 {
        switch (v) {
            .absent => return null,
            .bytes => |b| return if (std.mem.indexOfScalar(u8, b, 0) == null) try self.alloc.dupe(u8, b) else null,
            .blob => |b| {
                if (!std.mem.eql(u8, b.mode, "100644") and !std.mem.eql(u8, b.mode, "100755")) return null;
                const data = try self.blobBytes(b.oid);
                if (std.mem.indexOfScalar(u8, data, 0) != null) {
                    self.alloc.free(data);
                    return null;
                }
                return data;
            },
        }
    }

    fn blobBytes(self: *Snapshots, oid: []const u8) ![]const u8 {
        return self.git(&.{ "cat-file", "blob", oid }, true);
    }

    /// ours with the change base->theirs applied via git merge-file; null on overlap.
    fn mergeVersions(self: *Snapshots, ours: Version, base: Version, theirs: Version) !?[]const u8 {
        const o = try self.versionText(ours);
        defer if (o) |x| self.alloc.free(x);
        const b = try self.versionText(base);
        defer if (b) |x| self.alloc.free(x);
        const t = try self.versionText(theirs);
        defer if (t) |x| self.alloc.free(x);
        if (o == null or b == null or t == null) return null;

        var rand: [4]u8 = undefined;
        self.io.random(&rand);
        const suffix = std.fmt.bytesToHex(rand, .lower);
        const dir_path = try std.fmt.allocPrint(self.alloc, "{s}/.merge-{s}", .{ self.git_dir, suffix });
        defer self.alloc.free(dir_path);
        try Io.Dir.cwd().createDirPath(self.io, dir_path);
        defer Io.Dir.cwd().deleteTree(self.io, dir_path) catch {};
        const cur_p = try std.fs.path.join(self.alloc, &.{ dir_path, "current" });
        defer self.alloc.free(cur_p);
        const end_p = try std.fs.path.join(self.alloc, &.{ dir_path, "turn-end" });
        defer self.alloc.free(end_p);
        const start_p = try std.fs.path.join(self.alloc, &.{ dir_path, "turn-start" });
        defer self.alloc.free(start_p);
        try Io.Dir.cwd().writeFile(self.io, .{ .sub_path = cur_p, .data = o.? });
        try Io.Dir.cwd().writeFile(self.io, .{ .sub_path = end_p, .data = b.? });
        try Io.Dir.cwd().writeFile(self.io, .{ .sub_path = start_p, .data = t.? });

        const res = self.gitRaw(&.{ "merge-file", "-p", cur_p, end_p, start_p }, false) catch return null;
        defer self.alloc.free(res.stdout);
        defer self.alloc.free(res.stderr);
        if (res.code != 0) return null;
        return try self.alloc.dupe(u8, res.stdout);
    }

    /// Every restore path stays inside workdir, crosses no symlink and touches
    /// no nested git repository; otherwise nothing is changed at all.
    fn checkRestore(self: *Snapshots, steps: []const Step) !void {
        for (steps) |s| {
            if (std.fs.path.isAbsolute(s.path)) return error.UnsafeRestore;
            var rel: []const u8 = s.path;
            while (true) {
                if (std.mem.eql(u8, rel, ".") or rel.len == 0) break;
                const full = try std.fs.path.join(self.alloc, &.{ self.workdir, rel });
                defer self.alloc.free(full);
                const st = Io.Dir.cwd().statFile(self.io, full, .{}) catch |err| switch (err) {
                    error.FileNotFound => {
                        rel = std.fs.path.dirname(rel) orelse break;
                        continue;
                    },
                    else => return error.UnsafeRestore,
                };
                if (st.kind == .sym_link) return error.UnsafeRestore;
                if (std.mem.eql(u8, rel, s.path) and st.kind == .directory) {
                    // A directory where a file goes: it must hold no nested repo.
                    try self.checkNoNestedRepo(full);
                }
                if (!std.mem.eql(u8, rel, s.path) and st.kind == .directory) {
                    const dotgit = try std.fs.path.join(self.alloc, &.{ full, ".git" });
                    defer self.alloc.free(dotgit);
                    if (Io.Dir.cwd().access(self.io, dotgit, .{})) |_| {
                        return error.UnsafeRestore;
                    } else |_| {}
                }
                rel = std.fs.path.dirname(rel) orelse break;
            }
        }
    }

    fn checkNoNestedRepo(self: *Snapshots, dir_path: []const u8) !void {
        const dotgit = try std.fs.path.join(self.alloc, &.{ dir_path, ".git" });
        defer self.alloc.free(dotgit);
        if (Io.Dir.cwd().access(self.io, dotgit, .{})) |_| {
            return error.UnsafeRestore;
        } else |_| {}
        var dir = Io.Dir.cwd().openDir(self.io, dir_path, .{ .iterate = true }) catch return;
        defer dir.close(self.io);
        var it = dir.iterate();
        while (try it.next(self.io)) |ent| {
            if (ent.kind != .directory) continue;
            const sub = try std.fs.path.join(self.alloc, &.{ dir_path, ent.name });
            defer self.alloc.free(sub);
            try self.checkNoNestedRepo(sub);
        }
    }

    fn apply(self: *Snapshots, now: []const u8, steps: []const Step) ![]Change {
        var changes: std.ArrayList(Change) = .empty;
        errdefer {
            for (changes.items) |c| self.alloc.free(c.path);
            changes.deinit(self.alloc);
        }
        var checkout: std.ArrayList([]const u8) = .empty;
        defer checkout.deinit(self.alloc);
        var checkout_source: ?[]const u8 = null;

        for (steps) |s| {
            const full = try std.fs.path.join(self.alloc, &.{ self.workdir, s.path });
            defer self.alloc.free(full);
            const now_st = Io.Dir.cwd().statFile(self.io, full, .{}) catch null;
            const status: u8 = switch (s.result) {
                .absent => 'A',
                else => if (now_st == null) 'D' else 'M',
            };
            try changes.append(self.alloc, .{ .status = status, .path = try self.alloc.dupe(u8, s.path) });
            switch (s.result) {
                .absent => {
                    Io.Dir.cwd().deleteFile(self.io, full) catch |err| switch (err) {
                        error.FileNotFound => {},
                        else => return err,
                    };
                    try self.pruneEmptyParents(full);
                },
                .bytes => |data| {
                    try self.clearDir(full);
                    if (std.fs.path.dirname(full)) |parent| try Io.Dir.cwd().createDirPath(self.io, parent);
                    try Io.Dir.cwd().writeFile(self.io, .{ .sub_path = full, .data = data });
                },
                .blob => {
                    try self.clearDir(full);
                    if (checkout_source == null or !std.mem.eql(u8, checkout_source.?, s.source)) {
                        try self.flushCheckout(checkout_source, checkout.items);
                        checkout.clearRetainingCapacity();
                        checkout_source = s.source;
                    }
                    try checkout.append(self.alloc, s.path);
                },
            }
        }
        try self.flushCheckout(checkout_source, checkout.items);
        _ = now;
        return changes.toOwnedSlice(self.alloc);
    }

    fn flushCheckout(self: *Snapshots, source: ?[]const u8, paths: []const []const u8) !void {
        const src = source orelse return;
        if (paths.len == 0) return;
        var argv: std.ArrayList([]const u8) = .empty;
        defer argv.deinit(self.alloc);
        try argv.appendSlice(self.alloc, &.{ "checkout", src, "--" });
        try argv.appendSlice(self.alloc, paths);
        const out = try self.git(argv.items, true);
        self.alloc.free(out);
    }

    fn clearDir(self: *Snapshots, full: []const u8) !void {
        const st = Io.Dir.cwd().statFile(self.io, full, .{}) catch return;
        if (st.kind == .directory) try Io.Dir.cwd().deleteTree(self.io, full);
    }

    fn pruneEmptyParents(self: *Snapshots, full: []const u8) !void {
        var parent = std.fs.path.dirname(full) orelse return;
        while (!std.mem.eql(u8, parent, self.workdir) and parent.len > self.workdir.len) {
            var dir = Io.Dir.cwd().openDir(self.io, parent, .{ .iterate = true }) catch return;
            var it = dir.iterate();
            const first = try it.next(self.io);
            dir.close(self.io);
            if (first != null) return;
            Io.Dir.cwd().deleteDir(self.io, parent) catch return;
            parent = std.fs.path.dirname(parent) orelse return;
        }
    }

    // ---- git plumbing -------------------------------------------------------

    fn commitAll(self: *Snapshots, message: []const u8) ![]const u8 {
        try self.lock();
        defer self.unlock();
        const head = try std.fs.path.join(self.alloc, &.{ self.git_dir, "HEAD" });
        defer self.alloc.free(head);
        if (Io.Dir.cwd().access(self.io, head, .{})) |_| {} else |_| {
            // git init refuses a --git-dir whose parent does not exist yet.
            if (std.fs.path.dirname(self.git_dir)) |parent| try Io.Dir.cwd().createDirPath(self.io, parent);
            const out = try self.git(&.{"init", "-q"}, true);
            self.alloc.free(out);
            const info = try std.fs.path.join(self.alloc, &.{ self.git_dir, "info" });
            defer self.alloc.free(info);
            try Io.Dir.cwd().createDirPath(self.io, info);
            const exclude = try std.fs.path.join(self.alloc, &.{ info, "exclude" });
            defer self.alloc.free(exclude);
            var ex: std.ArrayList(u8) = .empty;
            defer ex.deinit(self.alloc);
            for (ALWAYS_LEFT_OUT) |pat| {
                try ex.appendSlice(self.alloc, pat);
                try ex.append(self.alloc, '\n');
            }
            try Io.Dir.cwd().writeFile(self.io, .{ .sub_path = exclude, .data = ex.items });
            const wd_file = try std.fs.path.join(self.alloc, &.{ self.git_dir, "workdir" });
            defer self.alloc.free(wd_file);
            const wd_line = try std.fmt.allocPrint(self.alloc, "{s}\n", .{self.workdir});
            defer self.alloc.free(wd_line);
            try Io.Dir.cwd().writeFile(self.io, .{ .sub_path = wd_file, .data = wd_line });
            try self.borrowObjects();
        }
        try self.leaveOutLarge();
        const add = try self.git(&.{ "add", "-A", "--", "." }, true);
        self.alloc.free(add);
        const cm = try self.git(&.{ "commit", "-q", "--allow-empty", "--no-verify", "-m", message }, true);
        self.alloc.free(cm);
        const rev = try self.git(&.{ "rev-parse", "HEAD" }, true);
        errdefer self.alloc.free(rev);
        const trimmed = std.mem.trim(u8, rev, " \t\r\n");
        const commit = try self.alloc.dupe(u8, trimmed);
        self.alloc.free(rev);
        return commit;
    }

    /// In a git repository: read the project's objects instead of storing a copy.
    fn borrowObjects(self: *Snapshots) !void {
        const res = self.projectGit(&.{ "rev-parse", "--git-common-dir" }) catch return;
        defer self.alloc.free(res.stdout);
        defer self.alloc.free(res.stderr);
        if (res.code != 0) return;
        const common = std.mem.trim(u8, res.stdout, " \t\r\n");
        if (common.len == 0) return;
        const objects_rel = try std.fs.path.join(self.alloc, &.{ common, "objects" });
        defer self.alloc.free(objects_rel);
        const objects_abs = if (std.fs.path.isAbsolute(objects_rel))
            try self.alloc.dupe(u8, objects_rel)
        else
            try std.fs.path.join(self.alloc, &.{ self.workdir, objects_rel });
        defer self.alloc.free(objects_abs);
        const objects = realpathPlain(self.io, self.alloc, objects_abs) catch return;
        defer self.alloc.free(objects);
        const own_objects = try std.fs.path.join(self.alloc, &.{ self.git_dir, "objects" });
        defer self.alloc.free(own_objects);
        const own_real = realpathPlain(self.io, self.alloc, own_objects) catch return;
        defer self.alloc.free(own_real);
        if (std.mem.eql(u8, objects, own_real)) return;
        const info = try std.fs.path.join(self.alloc, &.{ own_objects, "info" });
        defer self.alloc.free(info);
        try Io.Dir.cwd().createDirPath(self.io, info);
        const alt = try std.fs.path.join(self.alloc, &.{ info, "alternates" });
        defer self.alloc.free(alt);
        const line = try std.fmt.allocPrint(self.alloc, "{s}\n", .{objects});
        defer self.alloc.free(line);
        try Io.Dir.cwd().writeFile(self.io, .{ .sub_path = alt, .data = line });
    }

    /// Untracked files larger than MAX_FILE_BYTES are excluded for good, so
    /// undo never mistakes their later deletion for a new file.
    fn leaveOutLarge(self: *Snapshots) !void {
        const out = try self.git(&.{ "ls-files", "--others", "--exclude-standard", "-z" }, true);
        defer self.alloc.free(out);
        var big: std.ArrayList(u8) = .empty;
        defer big.deinit(self.alloc);
        var it = std.mem.splitScalar(u8, out, 0);
        while (it.next()) |path| {
            if (path.len == 0 or path[path.len - 1] == '/') continue;
            const full = try std.fs.path.join(self.alloc, &.{ self.workdir, path });
            defer self.alloc.free(full);
            const st = Io.Dir.cwd().statFile(self.io, full, .{}) catch continue;
            if (st.kind != .file or st.size <= MAX_FILE_BYTES) continue;
            try big.append(self.alloc, '/');
            for (path) |ch| {
                if (std.mem.indexOfScalar(u8, "*?[]\\!#", ch) != null) try big.append(self.alloc, '\\');
                try big.append(self.alloc, ch);
            }
            try big.append(self.alloc, '\n');
        }
        if (big.items.len == 0) return;
        const exclude = try std.fs.path.join(self.alloc, &.{ self.git_dir, "info", "exclude" });
        defer self.alloc.free(exclude);
        const existing = Io.Dir.cwd().readFileAlloc(self.io, exclude, self.alloc, .limited(1 << 20)) catch try self.alloc.dupe(u8, "");
        defer self.alloc.free(existing);
        const joined = try std.mem.concat(self.alloc, u8, &.{ existing, big.items });
        defer self.alloc.free(joined);
        try Io.Dir.cwd().writeFile(self.io, .{ .sub_path = exclude, .data = joined });
    }

    const GitResult = struct { code: u8, stdout: []const u8, stderr: []const u8 };

    fn git(self: *Snapshots, args: []const []const u8, check: bool) ![]const u8 {
        const res = try self.gitRaw(args, true);
        defer self.alloc.free(res.stderr);
        if (check and res.code != 0) {
            self.alloc.free(res.stdout);
            return error.GitFailed;
        }
        return res.stdout;
    }

    /// One git invocation against the private repository. GIT_* environment
    /// variables are stripped; identity and safety flags are given every call.
    fn gitRaw(self: *Snapshots, args: []const []const u8, private_repo: bool) !GitResult {
        const gd = try std.fmt.allocPrint(self.alloc, "--git-dir={s}", .{self.git_dir});
        defer self.alloc.free(gd);
        const wt = try std.fmt.allocPrint(self.alloc, "--work-tree={s}", .{self.workdir});
        defer self.alloc.free(wt);
        // One allocation for the whole argv: appending in stages can reallocate
        // the backing slice while earlier appended slices still point into it.
        var argv: std.ArrayList([]const u8) = .empty;
        defer argv.deinit(self.alloc);
        const base = [_][]const u8{ "git", "-c", "core.fsmonitor=false", "-c", "core.quotePath=false" };
        const identity = [_][]const u8{ "-c", "user.name=zighand", "-c", "user.email=zighand@localhost", "-c", "commit.gpgsign=false" };
        const total = base.len + args.len + if (private_repo) 2 + identity.len else 0;
        try argv.ensureTotalCapacityPrecise(self.alloc, total);
        argv.appendSliceAssumeCapacity(&base);
        if (private_repo) {
            argv.appendSliceAssumeCapacity(&.{gd, wt});
            argv.appendSliceAssumeCapacity(&identity);
        }
        argv.appendSliceAssumeCapacity(args);
        return self.runGit(argv.items, self.workdir);
    }

    fn projectGit(self: *Snapshots, args: []const []const u8) !GitResult {
        var argv: std.ArrayList([]const u8) = .empty;
        defer argv.deinit(self.alloc);
        try argv.appendSlice(self.alloc, &.{ "git", "-c", "core.fsmonitor=false", "-c", "core.quotePath=false" });
        try argv.appendSlice(self.alloc, args);
        return self.runGit(argv.items, self.workdir);
    }

    fn runGit(self: *Snapshots, argv: []const []const u8, cwd: []const u8) !GitResult {
        var child = std.process.spawn(self.io, .{
            .argv = argv,
            .cwd = .{ .path = cwd },
            .environ_map = &self.env,
            .stdin = .ignore,
            .stdout = .pipe,
            .stderr = .pipe,
            .pgid = 0,
        }) catch |err| switch (err) {
            error.FileNotFound => return error.GitMissing,
            else => return err,
        };
        var out_f = child.stdout.?;
        var err_f = child.stderr.?;
        child.stdout = null;
        child.stderr = null;
        defer out_f.close(self.io);
        defer err_f.close(self.io);

        var out_buf: std.ArrayList(u8) = .empty;
        errdefer out_buf.deinit(self.alloc);
        var err_buf: std.ArrayList(u8) = .empty;
        defer err_buf.deinit(self.alloc);

        const deadline: Io.Clock.Timestamp = .fromNow(self.io, .{ .raw = .fromSeconds(TIMEOUT_S), .clock = .awake });
        var killed = false;
        var term: ?std.process.Child.Term = null;
        const pid = child.id.?;
        var chunk: [16 * 1024]u8 = undefined;
        var out_eof = false;
        var err_eof = false;
        out_f.flags.nonblocking = true;
        err_f.flags.nonblocking = true;
        while (true) {
            if (!out_eof) drainInto(self.io, out_f, &chunk, &out_buf, self.alloc, &out_eof) catch {};
            if (!err_eof) drainInto(self.io, err_f, &chunk, &err_buf, self.alloc, &err_eof) catch {};
            if (term == null) {
                if (reapLeader(pid)) |t| {
                    term = t;
                    child.id = null;
                }
            }
            if (term != null and out_eof and err_eof) break;
            if (!killed and deadline.durationFromNow(self.io).raw.nanoseconds <= 0) {
                posix.kill(-pid, .KILL) catch {};
                killed = true;
            }
            if (killed and term != null) break;
            try self.io.sleep(.{ .nanoseconds = 5 * std.time.ns_per_ms }, .awake);
        }
        if (killed) return error.SnapshotTimeout;
        const code: u8 = switch (term.?) {
            .exited => |c| c,
            else => 1,
        };
        return .{
            .code = code,
            .stdout = try out_buf.toOwnedSlice(self.alloc),
            .stderr = try err_buf.toOwnedSlice(self.alloc),
        };
    }

    // ---- cross-process lock ---------------------------------------------------

    fn lock(self: *Snapshots) !void {
        if (self.held > 0) {
            self.held += 1;
            return;
        }
        try Io.Dir.cwd().createDirPath(self.io, self.git_dir);
        const lp = try std.fs.path.join(self.alloc, &.{ self.git_dir, "zighand.lock" });
        defer self.alloc.free(lp);
        const f = try Io.Dir.cwd().createFile(self.io, lp, .{ .read = true, .truncate = false });
        errdefer f.close(self.io);
        while (true) {
            const rc = std.c.flock(f.handle, posix.LOCK.EX | posix.LOCK.NB);
            if (rc == 0) break;
            try self.io.sleep(.{ .nanoseconds = 20 * std.time.ns_per_ms }, .awake);
        }
        // A crashed git may have left index.lock behind; we hold the flock now.
        const il = try std.fs.path.join(self.alloc, &.{ self.git_dir, "index.lock" });
        defer self.alloc.free(il);
        Io.Dir.cwd().deleteFile(self.io, il) catch {};
        self.lock_file = f;
        self.held = 1;
    }

    fn unlock(self: *Snapshots) void {
        if (self.held == 0) return;
        self.held -= 1;
        if (self.held == 0) {
            if (self.lock_file) |f| {
                _ = std.c.flock(f.handle, posix.LOCK.UN);
                f.close(self.io);
                self.lock_file = null;
            }
        }
    }
};

// ---- helpers ------------------------------------------------------------

fn mergedOwnership(how: @FieldType(Step, "how")) bool {
    return how == .kept;
}

fn cloneVersion(alloc: Allocator, v: Version, take_bytes: bool) !Version {
    _ = take_bytes;
    return switch (v) {
        .absent => .absent,
        .blob => |b| .{ .blob = .{
            .mode = try alloc.dupe(u8, b.mode),
            .oid = try alloc.dupe(u8, b.oid),
        } },
        .bytes => |b| .{ .bytes = try alloc.dupe(u8, b) },
    };
}

fn freeVersion(alloc: Allocator, v: Version) void {
    switch (v) {
        .absent => {},
        .blob => |b| {
            alloc.free(b.mode);
            alloc.free(b.oid);
        },
        .bytes => |b| alloc.free(b),
    }
}

fn freeTree(alloc: Allocator, map: *std.StringHashMap(Version)) void {
    var it = map.iterator();
    while (it.next()) |kv| {
        alloc.free(kv.key_ptr.*);
        freeVersion(alloc, kv.value_ptr.*);
    }
    map.deinit();
}

fn jsonString(v: ?std.json.Value) []const u8 {
    return jsonStringOrNull(v) orelse "";
}

fn jsonStringOrNull(v: ?std.json.Value) ?[]const u8 {
    const x = v orelse return null;
    return switch (x) {
        .string => |s| s,
        else => null,
    };
}

fn jsonNumber(v: ?std.json.Value) f64 {
    return jsonNumberOpt(v orelse return 0) orelse 0;
}

fn jsonNumberOpt(v: std.json.Value) ?f64 {
    return switch (v) {
        .integer => |n| @floatFromInt(n),
        .float => |f| f,
        else => null,
    };
}

fn nowSeconds(io: Io) f64 {
    const ts = Io.Clock.real.now(io);
    return @as(f64, @floatFromInt(ts.nanoseconds)) / std.time.ns_per_s;
}

fn copyEnvSansGit(env: *std.process.Environ.Map, alloc: Allocator) !void {
    var cursor: usize = 0;
    while (std.c.environ[cursor]) |entry| : (cursor += 1) {
        const line = std.mem.span(entry);
        const eq = std.mem.indexOfScalar(u8, line, '=') orelse continue;
        const key = line[0..eq];
        if (std.mem.startsWith(u8, key, "GIT_")) continue;
        try env.put(key, line[eq + 1 ..]);
    }
    _ = alloc;
}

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
