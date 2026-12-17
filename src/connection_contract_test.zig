//! M7 default-connection contract tests: <home>/config.json flat keys
//! model/api_base/protocol/api_key_env load with per-field fallback and never
//! error. See docs/m7-default-connection-interface.md.
const std = @import("std");
const Io = std.Io;
const connection = @import("connection.zig");
const http = @import("http.zig");

fn tmpPath(tmp: *std.testing.TmpDir, io: Io, alloc: std.mem.Allocator) ![]const u8 {
    const raw = try tmp.dir.realPathFileAlloc(io, ".", alloc);
    defer alloc.free(raw);
    return try alloc.dupe(u8, raw);
}

fn writeConfig(io: Io, alloc: std.mem.Allocator, home: []const u8, json: []const u8) !void {
    const p = try std.fs.path.join(alloc, &.{ home, "config.json" });
    defer alloc.free(p);
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = p, .data = json });
}

test "connection: full config loads all four fields" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try tmpPath(&tmp, io, alloc);
    defer alloc.free(home);
    try writeConfig(io, alloc, home,
        \\{"model":"m1","api_base":"http://127.0.0.1:9/v1","protocol":"anthropic","api_key_env":"MY_KEY"}
    );
    var d = connection.load(io, alloc, home);
    defer connection.deinit(&d, alloc);
    try std.testing.expectEqualStrings("m1", d.model.?);
    try std.testing.expectEqualStrings("http://127.0.0.1:9/v1", d.api_base.?);
    try std.testing.expectEqual(http.Protocol.anthropic, d.protocol.?);
    try std.testing.expectEqualStrings("MY_KEY", d.api_key_env.?);
}

test "connection: missing file yields all nulls" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try tmpPath(&tmp, io, alloc);
    defer alloc.free(home);
    var d = connection.load(io, alloc, home);
    defer connection.deinit(&d, alloc);
    try std.testing.expect(d.model == null);
    try std.testing.expect(d.api_base == null);
    try std.testing.expect(d.protocol == null);
    try std.testing.expect(d.api_key_env == null);
}

test "connection: broken JSON yields all nulls" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try tmpPath(&tmp, io, alloc);
    defer alloc.free(home);
    try writeConfig(io, alloc, home, "not json at all");
    var d = connection.load(io, alloc, home);
    defer connection.deinit(&d, alloc);
    try std.testing.expect(d.model == null);
    try std.testing.expect(d.api_base == null);
}

test "connection: non-object root yields all nulls" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try tmpPath(&tmp, io, alloc);
    defer alloc.free(home);
    try writeConfig(io, alloc, home, "[1,2,3]");
    var d = connection.load(io, alloc, home);
    defer connection.deinit(&d, alloc);
    try std.testing.expect(d.model == null);
    try std.testing.expect(d.protocol == null);
}

test "connection: partial config loads present fields only" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try tmpPath(&tmp, io, alloc);
    defer alloc.free(home);
    try writeConfig(io, alloc, home,
        \\{"model":"only-model"}
    );
    var d = connection.load(io, alloc, home);
    defer connection.deinit(&d, alloc);
    try std.testing.expectEqualStrings("only-model", d.model.?);
    try std.testing.expect(d.api_base == null);
    try std.testing.expect(d.protocol == null);
    try std.testing.expect(d.api_key_env == null);
}

test "connection: non-string and empty fields fall back individually" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try tmpPath(&tmp, io, alloc);
    defer alloc.free(home);
    try writeConfig(io, alloc, home,
        \\{"model":42,"api_base":"","protocol":"responses","api_key_env":{"x":1}}
    );
    var d = connection.load(io, alloc, home);
    defer connection.deinit(&d, alloc);
    try std.testing.expect(d.model == null);
    try std.testing.expect(d.api_base == null);
    try std.testing.expectEqual(http.Protocol.responses, d.protocol.?);
    try std.testing.expect(d.api_key_env == null);
}

test "connection: illegal protocol falls back while siblings load" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try tmpPath(&tmp, io, alloc);
    defer alloc.free(home);
    try writeConfig(io, alloc, home,
        \\{"model":"m2","protocol":"grpc","api_key_env":"K2"}
    );
    var d = connection.load(io, alloc, home);
    defer connection.deinit(&d, alloc);
    try std.testing.expectEqualStrings("m2", d.model.?);
    try std.testing.expect(d.protocol == null);
    try std.testing.expectEqualStrings("K2", d.api_key_env.?);
}

test "connection: unknown keys ignored, sibling feature keys untouched" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try tmpPath(&tmp, io, alloc);
    defer alloc.free(home);
    try writeConfig(io, alloc, home,
        \\{"hooks":{"pre_bash":["echo hi"]},"projects":{"/x":"trusted"},"model":"m3","whatever":true}
    );
    var d = connection.load(io, alloc, home);
    defer connection.deinit(&d, alloc);
    try std.testing.expectEqualStrings("m3", d.model.?);
    // load is read-only: the file still holds every original key.
    const p = try std.fs.path.join(alloc, &.{ home, "config.json" });
    defer alloc.free(p);
    const bytes = try Io.Dir.cwd().readFileAlloc(io, p, alloc, .unlimited);
    defer alloc.free(bytes);
    try std.testing.expect(std.mem.indexOf(u8, bytes, "\"hooks\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, bytes, "\"projects\"") != null);
}
