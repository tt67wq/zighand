//! M5 responses acceptance: drive the REAL zighand binary with --protocol
//! responses against a scripted local Responses API server. Turn 1 streams a
//! function_call output item; turn 2 streams the final message. Asserts the
//! wire shape (instructions/input/function_call_output, flat tool fields) and
//! the chat-shaped transcript.
const std = @import("std");
const Io = std.Io;

const Script = struct {
    responses: []const []const u8,
    served: usize = 0,
    requests: std.ArrayList([]const u8) = .empty,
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
        return std.fmt.allocPrint(alloc, "http://127.0.0.1:{d}/v1", .{self.server.socket.address.getPort()});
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
        self.alloc.destroy(self);
    }
};

fn readFile(alloc: std.mem.Allocator, io: Io, path: []const u8) ![]const u8 {
    return Io.Dir.cwd().readFileAlloc(io, path, alloc, .unlimited);
}

/// One responses SSE response: a function_call output item (complete, from
/// output_item.done), then response.completed with usage.
fn functionCallSse(alloc: std.mem.Allocator, call_id: []const u8, command: []const u8) ![]const u8 {
    var args_obj: std.json.ObjectMap = .empty;
    defer args_obj.deinit(alloc);
    try args_obj.put(alloc, "command", .{ .string = command });
    const args_json = try std.json.Stringify.valueAlloc(alloc, std.json.Value{ .object = args_obj }, .{});
    defer alloc.free(args_json);
    const args_escaped = try std.json.Stringify.valueAlloc(alloc, std.json.Value{ .string = args_json }, .{});
    defer alloc.free(args_escaped);
    return std.mem.concat(alloc, u8, &.{
        "event: response.created\ndata: {\"type\":\"response.created\",\"response\":{\"id\":\"resp_1\",\"status\":\"in_progress\"}}\n\n",
        "event: response.output_item.added\ndata: {\"type\":\"response.output_item.added\",\"output_index\":0,\"item\":{\"type\":\"function_call\",\"call_id\":\"",
        call_id,
        "\",\"name\":\"bash\"}}\n\n",
        "event: response.function_call_arguments.delta\ndata: {\"type\":\"response.function_call_arguments.delta\",\"output_index\":0,\"delta\":",
        args_escaped,
        "}\n\n",
        "event: response.output_item.done\ndata: {\"type\":\"response.output_item.done\",\"output_index\":0,\"item\":{\"type\":\"function_call\",\"call_id\":\"",
        call_id,
        "\",\"name\":\"bash\",\"arguments\":",
        args_escaped,
        "}}\n\n",
        "event: response.completed\ndata: {\"type\":\"response.completed\",\"response\":{\"id\":\"resp_1\",\"status\":\"completed\",\"usage\":{\"input_tokens\":10,\"output_tokens\":5}}}\n\n",
    });
}

fn textSse(alloc: std.mem.Allocator, text: []const u8) ![]const u8 {
    const escaped = try std.json.Stringify.valueAlloc(alloc, std.json.Value{ .string = text }, .{});
    defer alloc.free(escaped);
    return std.mem.concat(alloc, u8, &.{
        "event: response.created\ndata: {\"type\":\"response.created\",\"response\":{\"id\":\"resp_2\",\"status\":\"in_progress\"}}\n\n",
        "event: response.output_text.delta\ndata: {\"type\":\"response.output_text.delta\",\"output_index\":0,\"delta\":",
        escaped,
        "}\n\n",
        "event: response.output_item.done\ndata: {\"type\":\"response.output_item.done\",\"output_index\":0,\"item\":{\"type\":\"message\",\"role\":\"assistant\",\"content\":[{\"type\":\"output_text\",\"text\":",
        escaped,
        "}]}}\n\n",
        "event: response.completed\ndata: {\"type\":\"response.completed\",\"response\":{\"id\":\"resp_2\",\"status\":\"completed\",\"usage\":{\"input_tokens\":20,\"output_tokens\":3}}}\n\n",
    });
}

test "e2e responses: function_call item runs bash; wire and transcript shapes" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try tmp.dir.realPathFileAlloc(io, ".", alloc);
    defer alloc.free(home);

    const r1 = try functionCallSse(alloc, "call_resp1", "echo responses-ok");
    defer alloc.free(r1);
    const r2 = try textSse(alloc, "responses task done");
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
            "--session", "resp1",
            "--model", "mock-gpt",
            "--api-base", base,
            "--protocol", "responses",
            "--workdir", home,
            "--timeout", "30",
            "do the responses task",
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

    // Wire shape: instructions + input items + flat function tool fields.
    const req1 = script.requests.items[0];
    try std.testing.expect(std.mem.indexOf(u8, req1, "\"instructions\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, req1, "\"store\":false") != null);
    try std.testing.expect(std.mem.indexOf(u8, req1, "\"type\":\"function\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, req1, "\"parameters\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, req1, "do the responses task") != null);
    // The second request carries the function_call_output with the bash output.
    const req2 = script.requests.items[1];
    try std.testing.expect(std.mem.indexOf(u8, req2, "\"function_call_output\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, req2, "responses-ok") != null);
    try std.testing.expect(std.mem.indexOf(u8, req2, "\"call_id\":\"call_resp1\"") != null);

    // Transcript stays chat-shaped: assistant tool_calls + tool role result.
    const tp = try std.fs.path.join(alloc, &.{ home, "sessions", "resp1", "transcript.json" });
    defer alloc.free(tp);
    const transcript = try readFile(alloc, io, tp);
    defer alloc.free(transcript);
    try std.testing.expect(std.mem.indexOf(u8, transcript, "\"tool_calls\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, transcript, "\"role\":\"tool\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, transcript, "responses task done") != null);
}
