//! M5 anthropic acceptance: drive the REAL zighand binary with --protocol
//! anthropic against a scripted local Messages API server. Turn 1 streams a
//! tool_use block whose input arrives as input_json_delta fragments; turn 2
//! streams the final text. Asserts the wire shape (system/messages/tool_use/
//! tool_result, x-api-key header) and the chat-shaped transcript.
const std = @import("std");
const Io = std.Io;

const Script = struct {
    responses: []const []const u8,
    served: usize = 0,
    requests: std.ArrayList([]const u8) = .empty,
    headers: std.ArrayList([]const u8) = .empty,
    alloc: std.mem.Allocator,
    io: Io,
    server: Io.net.Server,

    fn start(alloc: std.mem.Allocator, io: Io, responses: []const []const u8) !*Script {
        const self = try alloc.create(Script);
        errdefer alloc.destroy(self);
        const addr = try Io.net.IpAddress.parseIp4("127.0.0.1", 0);
        self.* = .{
            .responses = responses,
            .alloc = alloc,
            .io = io,
            .server = try addr.listen(io, .{ .reuse_address = true }),
        };
        return self;
    }

    fn baseUrl(self: *const Script, alloc: std.mem.Allocator) ![]const u8 {
        return std.fmt.allocPrint(alloc, "http://127.0.0.1:{d}", .{self.server.socket.address.getPort()});
    }

    fn serveAll(self: *Script) void {
        while (self.served < self.responses.len) {
            self.serveOne() catch return;
        }
    }

    fn serveOne(self: *Script) !void {
        var stream = try self.server.accept(self.io);
        defer stream.close(self.io);
        var rb: [65536]u8 = undefined;
        var wb: [65536]u8 = undefined;
        var sr = stream.reader(self.io, &rb);
        var sw = stream.writer(self.io, &wb);
        var hs = std.http.Server.init(&sr.interface, &sw.interface);
        var req = hs.receiveHead() catch return;
        // Record the raw head bytes for header assertions (x-api-key,
        // anthropic-version). head_buffer is valid until bodyReader runs.
        try self.headers.append(self.alloc, try self.alloc.dupe(u8, req.head_buffer));
        var tb: [64]u8 = undefined;
        const br = hs.reader.bodyReader(&tb, req.head.transfer_encoding, req.head.content_length);
        const body = br.allocRemaining(self.alloc, .limited(1 << 20)) catch return;
        try self.requests.append(self.alloc, body);
        const at = self.served;
        self.served += 1;
        const sse = self.responses[at];
        var bw = try req.respondStreaming(&.{}, .{
            .respond_options = .{
                .status = .ok,
                .extra_headers = &.{.{ .name = "content-type", .value = "text/event-stream" }},
                .keep_alive = false,
            },
        });
        var pos: usize = 0;
        while (pos < sse.len) {
            const end = @min(pos + 61, sse.len);
            try bw.writer.writeAll(sse[pos..end]);
            try bw.writer.flush();
            pos = end;
        }
        try bw.end();
        try sw.interface.flush();
    }

    fn stop(self: *Script) void {
        self.server.deinit(self.io);
        for (self.requests.items) |r| self.alloc.free(r);
        self.requests.deinit(self.alloc);
        for (self.headers.items) |h| self.alloc.free(h);
        self.headers.deinit(self.alloc);
        self.alloc.destroy(self);
    }
};

fn readFile(alloc: std.mem.Allocator, io: Io, path: []const u8) ![]const u8 {
    return Io.Dir.cwd().readFileAlloc(io, path, alloc, .unlimited);
}

/// One anthropic SSE response: a bash tool_use block whose input JSON arrives
/// in two input_json_delta fragments, then message_delta(tool_use)+message_stop.
fn toolUseSse(alloc: std.mem.Allocator, id: []const u8, command: []const u8) ![]const u8 {
    var args_obj: std.json.ObjectMap = .empty;
    defer args_obj.deinit(alloc);
    try args_obj.put(alloc, "command", .{ .string = command });
    const args_json = try std.json.Stringify.valueAlloc(alloc, std.json.Value{ .object = args_obj }, .{});
    defer alloc.free(args_json);
    // Split the arguments JSON into two fragments for input_json_delta.
    const mid = args_json.len / 2;
    const frag1 = try std.json.Stringify.valueAlloc(alloc, std.json.Value{ .string = args_json[0..mid] }, .{});
    defer alloc.free(frag1);
    const frag2 = try std.json.Stringify.valueAlloc(alloc, std.json.Value{ .string = args_json[mid..] }, .{});
    defer alloc.free(frag2);
    return std.mem.concat(alloc, u8, &.{
        "event: message_start\ndata: {\"type\":\"message_start\",\"message\":{\"usage\":{\"input_tokens\":10}}}\n\n",
        "event: content_block_start\ndata: {\"type\":\"content_block_start\",\"index\":0,\"content_block\":{\"type\":\"tool_use\",\"id\":\"",
        id,
        "\",\"name\":\"bash\",\"input\":{}}}\n\n",
        "event: content_block_delta\ndata: {\"type\":\"content_block_delta\",\"index\":0,\"delta\":{\"type\":\"input_json_delta\",\"partial_json\":",
        frag1,
        "}}\n\n",
        "event: content_block_delta\ndata: {\"type\":\"content_block_delta\",\"index\":0,\"delta\":{\"type\":\"input_json_delta\",\"partial_json\":",
        frag2,
        "}}\n\n",
        "event: content_block_stop\ndata: {\"type\":\"content_block_stop\",\"index\":0}\n\n",
        "event: message_delta\ndata: {\"type\":\"message_delta\",\"delta\":{\"stop_reason\":\"tool_use\"},\"usage\":{\"output_tokens\":5}}\n\n",
        "event: message_stop\ndata: {\"type\":\"message_stop\"}\n\n",
    });
}

fn textSse(alloc: std.mem.Allocator, text: []const u8) ![]const u8 {
    const escaped = try std.json.Stringify.valueAlloc(alloc, std.json.Value{ .string = text }, .{});
    defer alloc.free(escaped);
    return std.mem.concat(alloc, u8, &.{
        "event: message_start\ndata: {\"type\":\"message_start\",\"message\":{\"usage\":{\"input_tokens\":20}}}\n\n",
        "event: content_block_start\ndata: {\"type\":\"content_block_start\",\"index\":0,\"content_block\":{\"type\":\"text\",\"text\":\"\"}}\n\n",
        "event: content_block_delta\ndata: {\"type\":\"content_block_delta\",\"index\":0,\"delta\":{\"type\":\"text_delta\",\"text\":",
        escaped,
        "}}\n\n",
        "event: content_block_stop\ndata: {\"type\":\"content_block_stop\",\"index\":0}\n\n",
        "event: message_delta\ndata: {\"type\":\"message_delta\",\"delta\":{\"stop_reason\":\"end_turn\"},\"usage\":{\"output_tokens\":3}}\n\n",
        "event: message_stop\ndata: {\"type\":\"message_stop\"}\n\n",
    });
}

test "e2e anthropic: tool_use via input_json_delta runs bash; wire and transcript shapes" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try tmp.dir.realPathFileAlloc(io, ".", alloc);
    defer alloc.free(home);

    const r1 = try toolUseSse(alloc, "toolu_01abc", "echo anthropic-ok");
    defer alloc.free(r1);
    const r2 = try textSse(alloc, "anthropic task done");
    defer alloc.free(r2);

    const script = try Script.start(alloc, io, &.{ r1, r2 });
    defer script.stop();
    const base = try script.baseUrl(alloc);
    defer alloc.free(base);

    var fut = io.async(Script.serveAll, .{script});
    var child = try std.process.spawn(io, .{
        .argv = &.{
            "zig-out/bin/zighand",
            "--home", home,
            "--session", "ant1",
            "--model", "mock-claude",
            "--api-base", base,
            "--protocol", "anthropic",
            "--workdir", home,
            "--timeout", "30",
            "do the anthropic task",
        },
        .stdin = .ignore,
        .stdout = .ignore,
        .stderr = .ignore,
        .pgid = 0,
    });
    const term = try child.wait(io);
    fut.await(io);
    try std.testing.expectEqual(@as(u8, 0), term.exited);

    try std.testing.expectEqual(@as(usize, 2), script.requests.items.len);

    // Wire shape: /messages endpoint, x-api-key absent (no key env set) but
    // anthropic-version present only when a key is configured; here no key, so
    // just assert the body shape. system prompt + messages + tools input_schema.
    const req1 = script.requests.items[0];
    try std.testing.expect(std.mem.indexOf(u8, req1, "\"system\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, req1, "\"max_tokens\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, req1, "\"input_schema\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, req1, "do the anthropic task") != null);
    // The second request carries the tool_result with the bash output.
    const req2 = script.requests.items[1];
    try std.testing.expect(std.mem.indexOf(u8, req2, "\"tool_result\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, req2, "anthropic-ok") != null);
    try std.testing.expect(std.mem.indexOf(u8, req2, "\"tool_use_id\":\"toolu_01abc\"") != null);

    // Transcript stays chat-shaped: assistant tool_calls + tool role result.
    const tp = try std.fs.path.join(alloc, &.{ home, "sessions", "ant1", "transcript.json" });
    defer alloc.free(tp);
    const transcript = try readFile(alloc, io, tp);
    defer alloc.free(transcript);
    try std.testing.expect(std.mem.indexOf(u8, transcript, "\"tool_calls\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, transcript, "\"role\":\"tool\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, transcript, "anthropic task done") != null);
}
