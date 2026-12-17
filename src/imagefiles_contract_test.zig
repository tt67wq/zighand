//! M4 imagefiles contract tests. Contract: docs/m4-images-interface.md.
//! RED until src/imagefiles.zig exists. Semantics follow FreeHand imagefiles.py @ f0e2395.
const std = @import("std");
const Io = std.Io;
const imagefiles = @import("imagefiles.zig");
const Value = std.json.Value;

// Minimal valid magic payloads (sniffing only looks at leading bytes).
const png_bytes = "\x89PNG\r\n\x1a\n" ++ "rest-of-png";
const jpeg_bytes = "\xff\xd8\xff" ++ "rest-of-jpeg";
const gif_bytes = "GIF89a" ++ "rest-of-gif";
const webp_bytes = "RIFF\x00\x00\x00\x00WEBP" ++ "rest-of-webp";

fn freeValue(alloc: std.mem.Allocator, v: *Value) void {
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

fn cloneDeep(alloc: std.mem.Allocator, v: Value) std.mem.Allocator.Error!Value {
    switch (v) {
        .null, .bool, .integer, .float => return v,
        .number_string => |s| return .{ .number_string = try alloc.dupe(u8, s) },
        .string => |s| return .{ .string = try alloc.dupe(u8, s) },
        .array => |a| {
            var out = std.json.Array.init(alloc);
            errdefer out.deinit();
            for (a.items) |it| try out.append(try cloneDeep(alloc, it));
            return .{ .array = out };
        },
        .object => |o| {
            var out: std.json.ObjectMap = .empty;
            errdefer out.deinit(alloc);
            var it = o.iterator();
            while (it.next()) |e| {
                const k = try alloc.dupe(u8, e.key_ptr.*);
                errdefer alloc.free(k);
                try out.put(alloc, k, try cloneDeep(alloc, e.value_ptr.*));
            }
            return .{ .object = out };
        },
    }
}

fn items(alloc: std.mem.Allocator, json: []const u8) !Value {
    var parsed = try std.json.parseFromSlice(Value, alloc, json, .{});
    defer parsed.deinit();
    return cloneDeep(alloc, parsed.value);
}

fn writeFile(io: Io, dir: []const u8, rel: []const u8, data: []const u8) !void {
    const p = try std.fs.path.join(std.testing.allocator, &.{ dir, rel });
    defer std.testing.allocator.free(p);
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = p, .data = data });
}

test "imageMime: sniffs PNG/JPEG/GIF/WEBP, rejects others" {
    try std.testing.expectEqualStrings("image/png", imagefiles.imageMime(png_bytes));
    try std.testing.expectEqualStrings("image/jpeg", imagefiles.imageMime(jpeg_bytes));
    try std.testing.expectEqualStrings("image/gif", imagefiles.imageMime(gif_bytes));
    try std.testing.expectEqualStrings("image/webp", imagefiles.imageMime(webp_bytes));
    try std.testing.expectEqualStrings("", imagefiles.imageMime("<html>not an image</html>"));
    try std.testing.expectEqualStrings("", imagefiles.imageMime(""));
    try std.testing.expectEqualStrings("", imagefiles.imageMime("\x89PN")); // truncated
}

test "localData: reads a PNG under workdir; rejects outside and non-image" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try tmp.dir.realPathFileAlloc(io, ".", alloc);
    defer alloc.free(home);
    try writeFile(io, home, "pic.png", png_bytes);
    try writeFile(io, home, "fake.png", "<html>error page</html>");

    const data = try imagefiles.localData(io, alloc, "pic.png", home, home, imagefiles.MAX_BYTES);
    defer alloc.free(data);
    try std.testing.expectEqualStrings(png_bytes, data);

    // file: URL with localhost netloc; the path is absolute, so point it at
    // the real tmp location (percent-encoded to exercise decoding).
    const abs_url = try std.fmt.allocPrint(alloc, "file://localhost{s}/pic.png", .{home});
    defer alloc.free(abs_url);
    const data2 = try imagefiles.localData(io, alloc, abs_url, home, home, imagefiles.MAX_BYTES);
    defer alloc.free(data2);
    try std.testing.expectEqualStrings(png_bytes, data2);

    // non-image content is rejected even with a .png extension
    try std.testing.expectError(error.NotAnImage, imagefiles.localData(io, alloc, "fake.png", home, home, imagefiles.MAX_BYTES));
    // missing file
    try std.testing.expectError(error.NotFound, imagefiles.localData(io, alloc, "nope.png", home, home, imagefiles.MAX_BYTES));
    // outside the allowed roots
    try std.testing.expectError(error.OutsideRoots, imagefiles.localData(io, alloc, "/etc/passwd", home, home, imagefiles.MAX_BYTES));
    // remote file: netloc
    try std.testing.expectError(error.NotLocalUrl, imagefiles.localData(io, alloc, "file://evil.com/pic.png", home, home, imagefiles.MAX_BYTES));
    // too large
    try std.testing.expectError(error.TooLarge, imagefiles.localData(io, alloc, "pic.png", home, home, 4));
}

test "store: content-addressed blob, idempotent, PREFIX+digest" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try tmp.dir.realPathFileAlloc(io, ".", alloc);
    defer alloc.free(home);

    const ref = try imagefiles.store(io, alloc, home, png_bytes);
    defer alloc.free(ref);
    try std.testing.expect(std.mem.startsWith(u8, ref, imagefiles.PREFIX));
    const digest = ref[imagefiles.PREFIX.len..];
    try std.testing.expectEqual(@as(usize, 64), digest.len);

    // The blob exists under image-blobs/<digest> with the exact bytes.
    const blob_path = try std.fs.path.join(alloc, &.{ home, imagefiles.DIRECTORY, digest });
    defer alloc.free(blob_path);
    const blob = try Io.Dir.cwd().readFileAlloc(io, blob_path, alloc, .unlimited);
    defer alloc.free(blob);
    try std.testing.expectEqualStrings(png_bytes, blob);

    // Storing again returns the same reference (idempotent).
    const ref2 = try imagefiles.store(io, alloc, home, png_bytes);
    defer alloc.free(ref2);
    try std.testing.expectEqualStrings(ref, ref2);
}

test "capture: freezes local image refs in user content arrays only" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try tmp.dir.realPathFileAlloc(io, ".", alloc);
    defer alloc.free(home);
    try writeFile(io, home, "pic.png", png_bytes);

    var v = try items(alloc,
        \\[{"role":"user","content":[
        \\   {"type":"text","text":"look at this"},
        \\   {"type":"image_url","image_url":{"url":"pic.png"}}]},
        \\ {"role":"assistant","content":"I will not interpret pic.png as an attachment"},
        \\ {"role":"user","content":"plain text pic.png stays text"}]
    );
    defer freeValue(alloc, &v);

    var captured = try imagefiles.capture(io, alloc, v, home, home, imagefiles.MAX_BYTES);
    defer freeValue(alloc, &captured);

    const parts = captured.array.items[0].object.get("content").?.array.items;
    const url = parts[1].object.get("image_url").?.object.get("url").?.string;
    try std.testing.expect(std.mem.startsWith(u8, url, imagefiles.PREFIX));
    // assistant and plain-text user messages are untouched
    try std.testing.expectEqualStrings("I will not interpret pic.png as an attachment", captured.array.items[1].object.get("content").?.string);
    try std.testing.expectEqualStrings("plain text pic.png stays text", captured.array.items[2].object.get("content").?.string);
}

test "capture: unreadable image degrades to a harness text part" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try tmp.dir.realPathFileAlloc(io, ".", alloc);
    defer alloc.free(home);

    var v = try items(alloc,
        \\[{"role":"user","content":[{"type":"image_url","image_url":{"url":"missing.png"}}]}]
    );
    defer freeValue(alloc, &v);
    var captured = try imagefiles.capture(io, alloc, v, home, home, imagefiles.MAX_BYTES);
    defer freeValue(alloc, &captured);
    const part = captured.array.items[0].object.get("content").?.array.items[0];
    try std.testing.expectEqualStrings("text", part.object.get("type").?.string);
    try std.testing.expect(std.mem.startsWith(u8, part.object.get("text").?.string, "[harness] image not sent: "));
}

test "capture: remote URLs pass through untouched" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try tmp.dir.realPathFileAlloc(io, ".", alloc);
    defer alloc.free(home);

    var v = try items(alloc,
        \\[{"role":"user","content":[{"type":"image_url","image_url":{"url":"https://example.com/a.png"}}]}]
    );
    defer freeValue(alloc, &v);
    var captured = try imagefiles.capture(io, alloc, v, home, home, imagefiles.MAX_BYTES);
    defer freeValue(alloc, &captured);
    const url = captured.array.items[0].object.get("content").?.array.items[0].object.get("image_url").?.object.get("url").?.string;
    try std.testing.expectEqualStrings("https://example.com/a.png", url);
}

test "outgoing: expands PREFIX refs to data URLs; bad snapshot degrades" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try tmp.dir.realPathFileAlloc(io, ".", alloc);
    defer alloc.free(home);

    const ref = try imagefiles.store(io, alloc, home, png_bytes);
    defer alloc.free(ref);
    const json = try std.mem.concat(alloc, u8, &.{
        "[{\"role\":\"user\",\"content\":[{\"type\":\"image_url\",\"image_url\":{\"url\":\"",
        ref,
        "\",\"detail\":\"high\"}}]}]",
    });
    defer alloc.free(json);
    var v = try items(alloc, json);
    defer freeValue(alloc, &v);

    var expanded = try imagefiles.outgoing(io, alloc, v, home);
    defer freeValue(alloc, &expanded);
    const iu = expanded.array.items[0].object.get("content").?.array.items[0].object.get("image_url").?.object;
    const url = iu.get("url").?.string;
    try std.testing.expect(std.mem.startsWith(u8, url, "data:image/png;base64,"));
    try std.testing.expectEqualStrings("high", iu.get("detail").?.string);
    // base64 of the payload decodes back to the original bytes
    const b64 = url["data:image/png;base64,".len..];
    const decoded = try alloc.alloc(u8, try std.base64.standard.Decoder.calcSizeForSlice(b64));
    defer alloc.free(decoded);
    try std.base64.standard.Decoder.decode(decoded, b64);
    try std.testing.expectEqualStrings(png_bytes, decoded);

    // A malformed digest degrades to a text part.
    var bad = try items(alloc,
        \\[{"role":"user","content":[{"type":"image_url","image_url":{"url":"zighand-image:not-a-digest"}}]}]
    );
    defer freeValue(alloc, &bad);
    var bad_out = try imagefiles.outgoing(io, alloc, bad, home);
    defer freeValue(alloc, &bad_out);
    const part = bad_out.array.items[0].object.get("content").?.array.items[0];
    try std.testing.expectEqualStrings("text", part.object.get("type").?.string);
    try std.testing.expect(std.mem.startsWith(u8, part.object.get("text").?.string, "[harness] image not sent: "));
}
