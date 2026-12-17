//! M7 default connection: the person's <home>/config.json flat keys
//! model/api_base/protocol/api_key_env supply the active connection when CLI
//! flags are absent. Semantics follow FreeHand session.py new_config @
//! f0e2395 (settings fill, overrides win), reduced to ZigHand's four fields.
//! Loader convention per zighand-home-config-json-settings: missing file,
//! broken JSON, wrong types all degrade to nulls; never error, never write.
const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const Value = std.json.Value;
const http = @import("http.zig");

pub const Defaults = struct {
    model: ?[]const u8 = null,
    api_base: ?[]const u8 = null,
    protocol: ?http.Protocol = null,
    api_key_env: ?[]const u8 = null,
};

/// Free every non-null string field; safe on an all-null Defaults.
pub fn deinit(d: *Defaults, alloc: Allocator) void {
    if (d.model) |s| alloc.free(s);
    if (d.api_base) |s| alloc.free(s);
    if (d.api_key_env) |s| alloc.free(s);
    d.* = .{};
}

/// A non-empty string field, duped into alloc; anything else yields null.
fn stringField(alloc: Allocator, obj: std.json.ObjectMap, key: []const u8) ?[]const u8 {
    const v = obj.get(key) orelse return null;
    if (v != .string or v.string.len == 0) return null;
    return alloc.dupe(u8, v.string) catch null;
}

pub fn load(io: Io, alloc: Allocator, home: []const u8) Defaults {
    const path = std.fs.path.join(alloc, &.{ home, "config.json" }) catch return .{};
    defer alloc.free(path);
    const bytes = Io.Dir.cwd().readFileAlloc(io, path, alloc, .limited(1 << 20)) catch return .{};
    defer alloc.free(bytes);
    var parsed = std.json.parseFromSlice(Value, alloc, bytes, .{}) catch return .{};
    defer parsed.deinit();
    if (parsed.value != .object) return .{};
    const obj = parsed.value.object;

    var d: Defaults = .{
        .model = stringField(alloc, obj, "model"),
        .api_base = stringField(alloc, obj, "api_base"),
        .api_key_env = stringField(alloc, obj, "api_key_env"),
    };
    errdefer deinit(&d, alloc);
    if (stringField(alloc, obj, "protocol")) |p| {
        defer alloc.free(p);
        d.protocol = std.meta.stringToEnum(http.Protocol, p);
    }
    return d;
}
