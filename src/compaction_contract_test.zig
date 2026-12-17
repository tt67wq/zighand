//! M4 compaction contract tests. Contract: docs/m4-compaction-interface.md.
//! RED until src/compaction.zig exists. Semantics follow FreeHand compaction.py @ f0e2395.
const std = @import("std");
const Io = std.Io;
const compaction = @import("compaction.zig");
const Value = std.json.Value;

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

/// Parse a JSON array of items; caller frees with freeValue.
fn items(alloc: std.mem.Allocator, json: []const u8) !Value {
    var parsed = try std.json.parseFromSlice(Value, alloc, json, .{});
    defer parsed.deinit();
    // deep-clone into alloc so the parse arena can drop
    return cloneDeep(alloc, parsed.value);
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

fn writeConfig(io: Io, dir: []const u8, json: []const u8) !void {
    const p = try std.fs.path.join(std.testing.allocator, &.{ dir, "config.json" });
    defer std.testing.allocator.free(p);
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = p, .data = json });
}

test "settings: missing file yields defaults (enabled=false)" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try tmp.dir.realPathFileAlloc(io, ".", alloc);
    defer alloc.free(home);
    const s = compaction.settings(io, alloc, home);
    try std.testing.expectEqual(false, s.enabled);
    try std.testing.expect(s.threshold_tokens == null);
    try std.testing.expectEqual(@as(u64, 16384), s.reserve_tokens);
    try std.testing.expectEqual(@as(u64, 20000), s.keep_recent_tokens);
}

test "settings: reads compaction object; bad values fall back per-field" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try tmp.dir.realPathFileAlloc(io, ".", alloc);
    defer alloc.free(home);
    try writeConfig(io, home,
        \\{"compaction":{"enabled":true,"threshold_tokens":5000,"reserve_tokens":100,"keep_recent_tokens":"bad","unknown":1}}
    );
    const s = compaction.settings(io, alloc, home);
    try std.testing.expectEqual(true, s.enabled);
    try std.testing.expectEqual(@as(?u64, 5000), s.threshold_tokens);
    try std.testing.expectEqual(@as(u64, 100), s.reserve_tokens);
    try std.testing.expectEqual(@as(u64, 20000), s.keep_recent_tokens); // bad -> default
    try writeConfig(io, home, "{not json");
    const d = compaction.settings(io, alloc, home);
    try std.testing.expectEqual(false, d.enabled);
}

test "threshold: window-reserve, fixed min, no window" {
    const s: compaction.Settings = .{ .enabled = true, .threshold_tokens = 5000, .reserve_tokens = 1000, .keep_recent_tokens = 20000 };
    try std.testing.expectEqual(@as(?u64, 5000), compaction.threshold(s, 100000)); // min(5000, 99000)
    try std.testing.expectEqual(@as(?u64, 4000), compaction.threshold(s, 5000)); // min(5000, 4000)
    try std.testing.expectEqual(@as(?u64, 5000), compaction.threshold(s, null)); // fixed only
    const no_fixed: compaction.Settings = .{ .enabled = true, .threshold_tokens = null, .reserve_tokens = 1000, .keep_recent_tokens = 20000 };
    try std.testing.expectEqual(@as(?u64, 99000), compaction.threshold(no_fixed, 100000));
    try std.testing.expect(no_fixed.threshold_tokens == null);
    try std.testing.expect(compaction.threshold(no_fixed, null) == null);
}

test "estimate: (chars+3)/4 over item characters" {
    const alloc = std.testing.allocator;
    var v = try items(alloc, "[{\"role\":\"user\",\"content\":\"abcd\"}]");
    defer freeValue(alloc, &v);
    const est = try compaction.estimate(alloc, v);
    // FreeHand chars(): strings count their length, keys/numbers count 0.
    // "user" + "abcd" = 8 chars -> (8+3)/4 = 2.
    try std.testing.expectEqual(@as(u64, 2), est);
}

test "prepare: no items returns null" {
    const alloc = std.testing.allocator;
    const empty = [_]Value{};
    const p = try compaction.prepare(alloc, &empty, 100);
    try std.testing.expect(p == null);
}

test "prepare: cuts at a user boundary keeping recent tokens" {
    const alloc = std.testing.allocator;
    var v = try items(alloc,
        \\[{"role":"user","content":"task one"},
        \\ {"role":"assistant","content":"reply one"},
        \\ {"role":"user","content":"task two"},
        \\ {"role":"assistant","content":"reply two"},
        \\ {"role":"user","content":"task three"},
        \\ {"role":"assistant","content":"reply three"}]
    );
    defer freeValue(alloc, &v);
    // keep_recent large enough to retain everything -> no valid cut in (start,target] -> null
    const none = try compaction.prepare(alloc, v.array.items, 1_000_000);
    try std.testing.expect(none == null);
    // small keep: target near the tail; cut should be a user_start index
    const p = (try compaction.prepare(alloc, v.array.items, 1)).?;
    defer compaction.freePrepared(alloc, p);
    try std.testing.expect(p.cut > 0);
    try std.testing.expect(p.cut <= v.array.items.len);
    // kept starts at a valid cut: a user turn or an assistant group head
    const role = p.kept[0].object.get("role").?.string;
    try std.testing.expect(std.mem.eql(u8, role, "user") or std.mem.eql(u8, role, "assistant"));
    try std.testing.expectEqualStrings("", p.previous);
}

test "prepare: previous summary extracted from leading PREFIX item" {
    const alloc = std.testing.allocator;
    const lead = compaction.PREFIX ++ "old summary body" ++ compaction.SUFFIX;
    const lead_json = try std.json.Stringify.valueAlloc(alloc, std.json.Value{ .string = lead }, .{});
    defer alloc.free(lead_json);
    const json = try std.mem.concat(alloc, u8, &.{
        "[{\"role\":\"user\",\"content\":",
        lead_json,
        "},{\"role\":\"user\",\"content\":\"task two\"},{\"role\":\"assistant\",\"content\":\"reply two\"}]",
    });
    defer alloc.free(json);
    var v = try items(alloc, json);
    defer freeValue(alloc, &v);
    const p = (try compaction.prepare(alloc, v.array.items, 1)).?;
    defer compaction.freePrepared(alloc, p);
    try std.testing.expectEqualStrings("old summary body", p.previous);
    try std.testing.expect(p.cut >= 1);
}

test "prepare: unpaired tool call returns null" {
    const alloc = std.testing.allocator;
    var v = try items(alloc,
        \\[{"role":"user","content":"task"},
        \\ {"role":"assistant","content":"","tool_calls":[{"id":"c1","type":"function","function":{"name":"bash","arguments":"{}"}}]},
        \\ {"role":"user","content":"next"}]
    );
    defer freeValue(alloc, &v);
    const p = try compaction.prepare(alloc, v.array.items, 1);
    try std.testing.expect(p == null);
}

test "serialize: chat shapes render role/call/result lines" {
    const alloc = std.testing.allocator;
    var v = try items(alloc,
        \\[{"role":"user","content":"hello"},
        \\ {"role":"assistant","content":"","tool_calls":[{"id":"c1","type":"function","function":{"name":"bash","arguments":"{\"command\":\"ls\"}"}}]},
        \\ {"role":"tool","tool_call_id":"c1","content":"file-a\nfile-b"},
        \\ {"role":"assistant","content":"done"}]
    );
    defer freeValue(alloc, &v);
    const s = try compaction.serialize(alloc, v.array.items);
    defer alloc.free(s);
    try std.testing.expect(std.mem.indexOf(u8, s, "[User]: hello") != null);
    try std.testing.expect(std.mem.indexOf(u8, s, "[Assistant tool call]: bash(") != null);
    try std.testing.expect(std.mem.indexOf(u8, s, "[Tool result]: file-a") != null);
    try std.testing.expect(std.mem.indexOf(u8, s, "[Assistant]: done") != null);
}

test "prompt: wraps conversation, previous summary and format" {
    const alloc = std.testing.allocator;
    var v = try items(alloc, "[{\"role\":\"user\",\"content\":\"hi\"}]");
    defer freeValue(alloc, &v);
    const p = try compaction.prompt(alloc, v.array.items, "prev-body", false);
    defer alloc.free(p);
    try std.testing.expect(std.mem.indexOf(u8, p, "<conversation>") != null);
    try std.testing.expect(std.mem.indexOf(u8, p, "</conversation>") != null);
    try std.testing.expect(std.mem.indexOf(u8, p, "<previous-summary>\nprev-body\n</previous-summary>") != null);
    try std.testing.expect(std.mem.indexOf(u8, p, "## Goal") != null);
    const split = try compaction.prompt(alloc, v.array.items, "", true);
    defer alloc.free(split);
    try std.testing.expect(std.mem.indexOf(u8, split, "Original Request") != null);
}

test "overflow: detects context markers, excludes rate limits" {
    try std.testing.expect(compaction.overflow(413, "anything"));
    try std.testing.expect(compaction.overflow(400, "{\"error\":{\"code\":\"context_length_exceeded\"}}"));
    try std.testing.expect(compaction.overflow(400, "This model's maximum context length is 8192 tokens"));
    try std.testing.expect(compaction.overflow(400, "prompt is too long"));
    try std.testing.expect(!compaction.overflow(429, "rate limit exceeded"));
    try std.testing.expect(!compaction.overflow(400, "too many requests, throttl"));
    try std.testing.expect(!compaction.overflow(400, "invalid tool history"));
}
