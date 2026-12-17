//! M4 local transcript images: freeze once into content-addressed snapshots,
//! expand session-relative references only for requests. Semantics follow
//! FreeHand runtime/imagefiles.py @ f0e2395, adapted to chat-completions items.
//!
//! The extension is never evidence: a .png that is an HTML error page must be
//! a tool-visible error, not a part that fails every later turn.
const std = @import("std");
const Io = std.Io;

const Allocator = std.mem.Allocator;
const Value = std.json.Value;

pub const PREFIX = "zighand-image:";
pub const DIRECTORY = "image-blobs";
pub const MAX_BYTES: usize = 20_000_000;

pub const Error = error{
    NotAnImage,
    NotFound,
    OutsideRoots,
    NotLocalUrl,
    TooLarge,
    InvalidSnapshot,
    OutOfMemory,
};

/// Supported image MIME sniffed from the leading bytes, or "".
pub fn imageMime(data: []const u8) []const u8 {
    if (std.mem.startsWith(u8, data, "\x89PNG\r\n\x1a\n")) return "image/png";
    if (std.mem.startsWith(u8, data, "\xff\xd8\xff")) return "image/jpeg";
    if (std.mem.startsWith(u8, data, "GIF87a") or std.mem.startsWith(u8, data, "GIF89a")) return "image/gif";
    if (data.len >= 12 and std.mem.eql(u8, data[0..4], "RIFF") and std.mem.eql(u8, data[8..12], "WEBP")) return "image/webp";
    return "";
}

// ------------------------------------------------------------- local read

fn isScheme(ref: []const u8) bool {
    // scheme = ALPHA *( ALPHA / DIGIT / "+" / "-" / "." ) ":"
    if (ref.len == 0 or !std.ascii.isAlphabetic(ref[0])) return false;
    for (ref[1..], 1..) |c, i| {
        if (c == ':') return i >= 1;
        if (!(std.ascii.isAlphanumeric(c) or c == '+' or c == '-' or c == '.')) return false;
    }
    return false;
}

/// Percent-decode a URL path (strict: bad escapes are an error).
fn unquote(alloc: Allocator, s: []const u8) ![]const u8 {
    var out = std.ArrayList(u8).empty;
    errdefer out.deinit(alloc);
    var i: usize = 0;
    while (i < s.len) {
        if (s[i] == '%') {
            if (i + 2 >= s.len) return error.NotLocalUrl;
            const hi = std.fmt.charToDigit(s[i + 1], 16) catch return error.NotLocalUrl;
            const lo = std.fmt.charToDigit(s[i + 2], 16) catch return error.NotLocalUrl;
            try out.append(alloc, @intCast(hi * 16 + lo));
            i += 3;
        } else {
            try out.append(alloc, s[i]);
            i += 1;
        }
    }
    return out.toOwnedSlice(alloc);
}

fn under(path: []const u8, root: []const u8) bool {
    if (!std.mem.startsWith(u8, path, root)) return false;
    if (path.len == root.len) return false; // the root itself is not a file inside it
    return path[root.len] == '/';
}

/// Read a local image: file: URLs only with empty/localhost netloc and an
/// absolute path; NUL rejected; ~ expanded; resolved path must live under
/// workdir, a temp dir or <home>/images (non-symlink); regular file, size
/// limit, magic sniff.
pub fn localData(io: Io, alloc: Allocator, raw: []const u8, workdir: []const u8, home: ?[]const u8, limit: usize) Error![]const u8 {
    var ref = raw;
    var freed: ?[]const u8 = null;
    defer if (freed) |f| alloc.free(f);

    if (ref.len >= 5 and std.ascii.eqlIgnoreCase(ref[0..5], "file:")) {
        // file://[netloc]/path — split off the authority.
        var rest = ref[5..];
        if (std.mem.startsWith(u8, rest, "//")) {
            rest = rest[2..];
            const slash = std.mem.indexOfScalar(u8, rest, '/') orelse return error.NotLocalUrl;
            const netloc = rest[0..slash];
            if (!(netloc.len == 0 or std.ascii.eqlIgnoreCase(netloc, "localhost"))) return error.NotLocalUrl;
            rest = rest[slash..];
        }
        if (rest.len == 0 or rest[0] != '/') return error.NotLocalUrl;
        freed = try unquote(alloc, rest);
        ref = freed.?;
    }
    if (std.mem.indexOfScalar(u8, ref, 0) != null) return error.NotLocalUrl;

    // ~ expansion against HOME.
    var expanded: ?[]const u8 = null;
    defer if (expanded) |e| alloc.free(e);
    if (std.mem.startsWith(u8, ref, "~/")) {
        const user_home_z = std.c.getenv("HOME") orelse return error.NotFound;
        const user_home = std.mem.span(user_home_z);
        expanded = try std.fs.path.join(alloc, &.{ user_home, ref[2..] });
        ref = expanded.?;
    }

    const joined = if (std.fs.path.isAbsolute(ref))
        try alloc.dupe(u8, ref)
    else
        try std.fs.path.join(alloc, &.{ workdir, ref });
    defer alloc.free(joined);
    const path = Io.Dir.cwd().realPathFileAlloc(io, joined, alloc) catch return error.NotFound;
    defer alloc.free(path);

    const real_workdir = Io.Dir.cwd().realPathFileAlloc(io, workdir, alloc) catch return error.OutsideRoots;
    defer alloc.free(real_workdir);
    var ok = under(path, real_workdir);
    if (!ok) ok = under(path, "/tmp") or under(path, "/private/tmp");
    if (!ok) {
        if (home) |h| {
            const images = try std.fs.path.join(alloc, &.{ h, "images" });
            defer alloc.free(images);
            const st = Io.Dir.cwd().statFile(io, images, .{}) catch null;
            if (st != null and st.?.kind != .sym_link) {
                const real_images = Io.Dir.cwd().realPathFileAlloc(io, images, alloc) catch null;
                if (real_images) |ri| {
                    defer alloc.free(ri);
                    if (under(path, ri)) ok = true;
                }
            }
        }
    }
    if (!ok) return error.OutsideRoots;

    const st = Io.Dir.cwd().statFile(io, path, .{}) catch return error.NotFound;
    if (st.kind != .file) return error.NotFound;
    const data = Io.Dir.cwd().readFileAlloc(io, path, alloc, .limited(limit + 1)) catch |err| switch (err) {
        error.FileNotFound => return error.NotFound,
        error.OutOfMemory => return error.OutOfMemory,
        error.StreamTooLong => return error.TooLarge,
        else => return error.NotFound,
    };
    errdefer alloc.free(data);
    if (data.len > limit) return error.TooLarge;
    if (imageMime(data).len == 0) return error.NotAnImage;
    return data;
}

// ------------------------------------------------------------------ store

fn sha256Hex(data: []const u8) [64]u8 {
    var digest: [std.crypto.hash.sha2.Sha256.digest_length]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(data, &digest, .{});
    return std.fmt.bytesToHex(digest, .lower);
}

/// Freeze bytes into <home>/image-blobs/<sha256> (atomic temp+rename).
/// Returns PREFIX+digest, owned by alloc.
pub fn store(io: Io, alloc: Allocator, home: []const u8, data: []const u8) Error![]const u8 {
    const folder = try std.fs.path.join(alloc, &.{ home, DIRECTORY });
    defer alloc.free(folder);
    Io.Dir.cwd().createDirPath(io, folder) catch return error.InvalidSnapshot;
    const fst = Io.Dir.cwd().statFile(io, folder, .{}) catch return error.InvalidSnapshot;
    if (fst.kind == .sym_link) return error.InvalidSnapshot;

    const digest = sha256Hex(data);
    const target = try std.fs.path.join(alloc, &.{ folder, &digest });
    defer alloc.free(target);
    if (Io.Dir.cwd().access(io, target, .{})) |_| {
        return std.fmt.allocPrint(alloc, "{s}{s}", .{ PREFIX, digest }) catch return error.OutOfMemory;
    } else |_| {}

    // Publish a complete snapshot even if another process opens it mid-write.
    var rand_bytes: [4]u8 = undefined;
    io.random(&rand_bytes);
    const tmp_name = try std.fmt.allocPrint(alloc, ".tmp-{x}", .{std.fmt.bytesToHex(rand_bytes, .lower)});
    defer alloc.free(tmp_name);
    const tmp_path = try std.fs.path.join(alloc, &.{ folder, tmp_name });
    defer alloc.free(tmp_path);
    Io.Dir.cwd().writeFile(io, .{ .sub_path = tmp_path, .data = data }) catch return error.InvalidSnapshot;
    Io.Dir.cwd().rename(tmp_path, Io.Dir.cwd(), target, io) catch {
        Io.Dir.cwd().deleteFile(io, tmp_path) catch {};
        return error.InvalidSnapshot;
    };
    return std.fmt.allocPrint(alloc, "{s}{s}", .{ PREFIX, digest }) catch return error.OutOfMemory;
}

// ------------------------------------------------------- item traversal

fn getStr(v: Value, key: []const u8) ?[]const u8 {
    if (v != .object) return null;
    const f = v.object.get(key) orelse return null;
    return if (f == .string) f.string else null;
}

/// The reference URL of an image part, or null when it is not one.
fn imageUrl(block: Value) ?[]const u8 {
    const kind = getStr(block, "type") orelse return null;
    if (!(std.mem.eql(u8, kind, "image_url") or std.mem.eql(u8, kind, "input_image") or std.mem.eql(u8, kind, "image"))) return null;
    if (block.object.get("image_url")) |raw| {
        var cur = raw;
        while (cur == .object) {
            cur = cur.object.get("url") orelse cur.object.get("image_url") orelse break;
        }
        if (cur == .string and cur.string.len > 0) return cur.string;
    }
    return getStr(block, "path");
}

fn cloneValue(alloc: Allocator, v: Value) Allocator.Error!Value {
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
            while (it.next()) |e| {
                const k = try alloc.dupe(u8, e.key_ptr.*);
                errdefer alloc.free(k);
                try out.put(alloc, k, try cloneValue(alloc, e.value_ptr.*));
            }
            return .{ .object = out };
        },
    }
}

fn putStr(alloc: Allocator, o: *std.json.ObjectMap, key: []const u8, text: []const u8) !void {
    const k = try alloc.dupe(u8, key);
    errdefer alloc.free(k);
    const s = try alloc.dupe(u8, text);
    errdefer alloc.free(s);
    try o.put(alloc, k, .{ .string = s });
}

/// A degraded text part carrying the harness reason.
fn textPart(alloc: Allocator, reason: []const u8) !Value {
    var m: std.json.ObjectMap = .empty;
    errdefer m.deinit(alloc);
    try putStr(alloc, &m, "type", "text");
    const msg = try std.fmt.allocPrint(alloc, "[harness] image not sent: {s}", .{reason});
    errdefer alloc.free(msg);
    try m.put(alloc, try alloc.dupe(u8, "text"), .{ .string = msg });
    return .{ .object = m };
}

fn errorReason(err: anyerror) []const u8 {
    return switch (err) {
        error.NotAnImage => "not a supported PNG, JPEG, GIF or WEBP image.",
        error.NotFound => "image does not exist or is not a regular file.",
        error.OutsideRoots => "image is outside the working, attachment and temporary directories.",
        error.NotLocalUrl => "not a local file URL.",
        error.TooLarge => "image is too large.",
        error.InvalidSnapshot => "invalid image snapshot.",
        else => "could not read image",
    };
}

const Mode = enum { freeze, expand };

fn transformPart(alloc: Allocator, block: Value, mode: Mode, ctx: *Context) !Value {
    const url = imageUrl(block) orelse return cloneValue(alloc, block);
    const converted: ?[]const u8 = switch (mode) {
        .freeze => blk: {
            // Remote schemes (http:, https:, data:, ...) pass through; file:
            // and bare paths are local.
            if (!(url.len >= 5 and std.ascii.eqlIgnoreCase(url[0..5], "file:")) and isScheme(url)) break :blk null;
            if (std.mem.startsWith(u8, url, PREFIX)) break :blk null;
            const data = localData(ctx.io, alloc, url, ctx.workdir, ctx.home, ctx.limit) catch |err| {
                return textPart(alloc, errorReason(err));
            };
            defer alloc.free(data);
            break :blk store(ctx.io, alloc, ctx.home.?, data) catch |err| {
                return textPart(alloc, errorReason(err));
            };
        },
        .expand => blk: {
            if (!std.mem.startsWith(u8, url, PREFIX)) break :blk null;
            break :blk expandRef(alloc, url, ctx) catch |err| {
                return textPart(alloc, errorReason(err));
            };
        },
    };
    const value = converted orelse return cloneValue(alloc, block);
    defer alloc.free(value);

    // Rebuild the part in chat shape, preserving a valid detail option.
    var out: std.json.ObjectMap = .empty;
    errdefer out.deinit(alloc);
    try putStr(alloc, &out, "type", "image_url");
    var iu: std.json.ObjectMap = .empty;
    errdefer iu.deinit(alloc);
    try putStr(alloc, &iu, "url", value);
    if (detailOf(block)) |d| try putStr(alloc, &iu, "detail", d);
    try out.put(alloc, try alloc.dupe(u8, "image_url"), .{ .object = iu });
    return .{ .object = out };
}

fn detailOf(block: Value) ?[]const u8 {
    var d: ?[]const u8 = getStr(block, "detail");
    if (block.object.get("image_url")) |raw| {
        if (raw == .object) {
            if (getStr(raw, "detail")) |inner| d = inner;
        }
    }
    const v = d orelse return null;
    if (std.mem.eql(u8, v, "auto") or std.mem.eql(u8, v, "low") or std.mem.eql(u8, v, "high")) return v;
    return null;
}

const Context = struct {
    io: Io,
    workdir: []const u8,
    home: ?[]const u8,
    limit: usize,
    encoded: std.StringHashMap([]const u8),
};

fn expandRef(alloc: Allocator, url: []const u8, ctx: *Context) ![]const u8 {
    if (ctx.encoded.get(url)) |cached| return try alloc.dupe(u8, cached);
    const digest = url[PREFIX.len..];
    if (digest.len != 64) return error.InvalidSnapshot;
    for (digest) |c| {
        if (!(std.ascii.isDigit(c) or (c >= 'a' and c <= 'f'))) return error.InvalidSnapshot;
    }
    const folder = try std.fs.path.join(alloc, &.{ ctx.home.?, DIRECTORY });
    defer alloc.free(folder);
    const fst = Io.Dir.cwd().statFile(ctx.io, folder, .{}) catch return error.InvalidSnapshot;
    if (fst.kind == .sym_link) return error.InvalidSnapshot;
    const blob_path = try std.fs.path.join(alloc, &.{ folder, digest });
    defer alloc.free(blob_path);
    const bst = Io.Dir.cwd().statFile(ctx.io, blob_path, .{}) catch return error.InvalidSnapshot;
    if (bst.kind == .sym_link) return error.InvalidSnapshot;
    const data = Io.Dir.cwd().readFileAlloc(ctx.io, blob_path, alloc, .limited(MAX_BYTES + 1)) catch return error.InvalidSnapshot;
    defer alloc.free(data);
    if (data.len > MAX_BYTES) return error.TooLarge;
    const mime = imageMime(data);
    if (mime.len == 0) return error.NotAnImage;
    if (!std.mem.eql(u8, &sha256Hex(data), digest)) return error.InvalidSnapshot;

    const enc_len = std.base64.standard.Encoder.calcSize(data.len);
    const b64 = try alloc.alloc(u8, enc_len);
    defer alloc.free(b64);
    _ = std.base64.standard.Encoder.encode(b64, data);
    const value = try std.fmt.allocPrint(alloc, "data:{s};base64,{s}", .{ mime, b64 });
    errdefer alloc.free(value);
    const key = try alloc.dupe(u8, url);
    errdefer alloc.free(key);
    try ctx.encoded.put(key, try alloc.dupe(u8, value));
    return value;
}

fn transformContent(alloc: Allocator, content: Value, mode: Mode, ctx: *Context) !Value {
    if (content != .array) return cloneValue(alloc, content);
    var out = std.json.Array.init(alloc);
    errdefer out.deinit();
    for (content.array.items) |block| {
        if (block == .object and std.mem.eql(u8, getStr(block, "type") orelse "", "tool_result")) {
            if (block.object.get("content")) |nested| {
                if (nested == .array) {
                    var m = try cloneValue(alloc, block);
                    errdefer freeShallow(alloc, &m);
                    const new_nested = try transformContent(alloc, nested, mode, ctx);
                    const entry = m.object.getEntry("content").?;
                    freeShallow(alloc, entry.value_ptr);
                    entry.value_ptr.* = new_nested;
                    try out.append(m);
                    continue;
                }
            }
        }
        try out.append(try transformPart(alloc, block, mode, ctx));
    }
    return .{ .array = out };
}

fn freeShallow(alloc: Allocator, v: *Value) void {
    switch (v.*) {
        .array => |*a| {
            for (a.items) |*it| freeShallow(alloc, it);
            a.deinit();
        },
        .object => |*o| {
            var it = o.iterator();
            while (it.next()) |e| {
                alloc.free(e.key_ptr.*);
                freeShallow(alloc, e.value_ptr);
            }
            o.deinit(alloc);
        },
        .string => |s| alloc.free(s),
        .number_string => |s| alloc.free(s),
        else => {},
    }
}

fn transformItems(io: Io, alloc: Allocator, items: Value, mode: Mode, workdir: []const u8, home: ?[]const u8, limit: usize) !Value {
    var ctx: Context = .{
        .io = io,
        .workdir = workdir,
        .home = home,
        .limit = limit,
        .encoded = std.StringHashMap([]const u8).init(alloc),
    };
    defer {
        var it = ctx.encoded.iterator();
        while (it.next()) |e| {
            alloc.free(e.key_ptr.*);
            alloc.free(e.value_ptr.*);
        }
        ctx.encoded.deinit();
    }
    if (items != .array) return cloneValue(alloc, items);
    var out = std.json.Array.init(alloc);
    errdefer {
        for (out.items) |*it| freeShallow(alloc, it);
        out.deinit();
    }
    for (items.array.items) |item| {
        // Never interpret a path in free text, an assistant response, or a
        // tool's arguments as an attachment.
        if (item == .object and std.mem.eql(u8, getStr(item, "role") orelse "", "user")) {
            if (item.object.get("content")) |content| {
                if (content == .array) {
                    var m = try cloneValue(alloc, item);
                    errdefer freeShallow(alloc, &m);
                    const new_content = try transformContent(alloc, content, mode, &ctx);
                    const entry = m.object.getEntry("content").?;
                    freeShallow(alloc, entry.value_ptr);
                    entry.value_ptr.* = new_content;
                    try out.append(m);
                    continue;
                }
            }
        }
        try out.append(try cloneValue(alloc, item));
    }
    return .{ .array = out };
}

/// Freeze local image references in user content arrays into PREFIX+digest.
pub fn capture(io: Io, alloc: Allocator, items: Value, workdir: []const u8, home: []const u8, limit: usize) !Value {
    return transformItems(io, alloc, items, .freeze, workdir, home, limit);
}

/// Expand PREFIX+digest references into data URLs for one request.
pub fn outgoing(io: Io, alloc: Allocator, items: Value, home: []const u8) !Value {
    return transformItems(io, alloc, items, .expand, "", home, MAX_BYTES);
}
