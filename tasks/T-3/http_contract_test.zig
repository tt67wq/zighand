const std = @import("std");
const zhhttp = @import("http.zig");

// T-3 red tests: real local HTTP server drives the transport; SSE assembly,
// non-stream JSON fallback, API rejection vs network failure separation.

const Mock = struct {
    io: std.Io,
    server: std.Io.net.Server,
    /// Response script: status + content-type + body, served once per connection.
    status: std.http.Status,
    content_type: []const u8,
    body: []const u8,
    /// Chunked streaming with a small delay between pieces (SSE realism).
    chunked: bool,
    received: std.ArrayList(u8) = .empty,
    alloc: std.mem.Allocator,

    fn start(alloc: std.mem.Allocator, io: std.Io, status: std.http.Status, content_type: []const u8, body: []const u8, chunked: bool) !*Mock {
        const self = try alloc.create(Mock);
        errdefer alloc.destroy(self);
        const addr = try std.Io.net.IpAddress.parseIp4("127.0.0.1", 0);
        self.* = .{
            .io = io,
            .server = try addr.listen(io, .{ .reuse_address = true }),
            .status = status,
            .content_type = content_type,
            .body = body,
            .chunked = chunked,
            .alloc = alloc,
        };
        return self;
    }

    fn port(self: *const Mock) u16 {
        return self.server.socket.address.getPort();
    }

    fn baseUrl(self: *const Mock, alloc: std.mem.Allocator) ![]const u8 {
        return std.fmt.allocPrint(alloc, "http://127.0.0.1:{d}/v1", .{self.port()});
    }

    /// Accept one connection on a concurrent task; call serve() then await.
    fn serve(self: *Mock) void {
        var stream = self.server.accept(self.io) catch return;
        defer stream.close(self.io);
        var read_buf: [16384]u8 = undefined;
        var write_buf: [16384]u8 = undefined;
        var sr = stream.reader(self.io, &read_buf);
        var sw = stream.writer(self.io, &write_buf);
        var hs = std.http.Server.init(&sr.interface, &sw.interface);
        var req = hs.receiveHead() catch return;
        // Drain the request body so respond() can reuse/close the connection cleanly.
        var transfer_buf: [64]u8 = undefined;
        const body_reader = hs.reader.bodyReader(&transfer_buf, req.head.transfer_encoding, req.head.content_length);
        _ = body_reader.discardRemaining() catch return;
        if (self.chunked) {
            var body_writer = req.respondStreaming(&.{}, .{
                .respond_options = .{
                    .status = self.status,
                    .extra_headers = &.{.{ .name = "content-type", .value = self.content_type }},
                    .keep_alive = false,
                },
            }) catch return;
            // Write the body in small pieces so the client must handle incremental reads.
            var at: usize = 0;
            while (at < self.body.len) {
                const end = @min(at + 37, self.body.len);
                body_writer.writer.writeAll(self.body[at..end]) catch return;
                body_writer.writer.flush() catch return;
                at = end;
            }
            body_writer.end() catch return;
        } else {
            req.respond(self.body, .{
                .status = self.status,
                .extra_headers = &.{.{ .name = "content-type", .value = self.content_type }},
                .keep_alive = false,
            }) catch return;
        }
        sw.interface.flush() catch return;
    }

    fn stop(self: *Mock) void {
        self.server.deinit(self.io);
        self.received.deinit(self.alloc);
        self.alloc.destroy(self);
    }
};

test "call assembles SSE stream with split tool_call arguments and usage" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    const sse =
        "data: {\"choices\":[{\"delta\":{\"role\":\"assistant\",\"tool_calls\":[{\"index\":0,\"id\":\"call_9\",\"type\":\"function\",\"function\":{\"name\":\"bash\",\"arguments\":\"\"}}]}}]}\n\n" ++
        "data: {\"choices\":[{\"delta\":{\"tool_calls\":[{\"index\":0,\"function\":{\"arguments\":\"{\\\"command\\\":\"}}]}}]}\n\n" ++
        "data: {\"choices\":[{\"delta\":{\"tool_calls\":[{\"index\":0,\"function\":{\"arguments\":\"\\\"ls\\\"}\"}}]},\"finish_reason\":\"tool_calls\"}]}\n\n" ++
        "data: {\"choices\":[],\"usage\":{\"prompt_tokens\":120,\"completion_tokens\":30,\"prompt_tokens_details\":{\"cached_tokens\":64}}}\n\n" ++
        "data: [DONE]\n\n";
    const mock = try Mock.start(alloc, io, .ok, "text/event-stream", sse, true);
    defer mock.stop();
    const base = try mock.baseUrl(alloc);
    defer alloc.free(base);

    var future = io.async(Mock.serve, .{mock});
    const result = zhhttp.call(io, alloc, .{ .api_base = base }, "{\"stream\":true}");
    future.await(io);

    switch (result) {
        .ok => |reply_val| {
            var reply = reply_val;
            defer zhhttp.freeReply(alloc, &reply);
            try std.testing.expectEqual(@as(usize, 1), reply.tool_calls.len);
            try std.testing.expectEqualStrings("call_9", reply.tool_calls[0].id);
            try std.testing.expectEqualStrings("bash", reply.tool_calls[0].name);
            try std.testing.expectEqualStrings("{\"command\":\"ls\"}", reply.tool_calls[0].arguments);
            try std.testing.expectEqualStrings("tool_calls", reply.finish_reason.?);
            try std.testing.expectEqual(@as(u64, 120), reply.usage.input_tokens);
            try std.testing.expectEqual(@as(u64, 30), reply.usage.output_tokens);
            try std.testing.expectEqual(@as(u64, 64), reply.usage.cached_tokens);
        },
        else => return error.TestUnexpectedResult,
    }
}

test "call handles plain content stream and non-stream JSON fallback" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;

    // Streamed text.
    const sse =
        "data: {\"choices\":[{\"delta\":{\"content\":\"Hel\"}}]}\n\n" ++
        "data: {\"choices\":[{\"delta\":{\"content\":\"lo\"},\"finish_reason\":\"stop\"}]}\n\n" ++
        "data: [DONE]\n\n";
    const m1 = try Mock.start(alloc, io, .ok, "text/event-stream", sse, true);
    defer m1.stop();
    const b1 = try m1.baseUrl(alloc);
    defer alloc.free(b1);
    var f1 = io.async(Mock.serve, .{m1});
    const r1 = zhhttp.call(io, alloc, .{ .api_base = b1 }, "{}");
    f1.await(io);
    switch (r1) {
        .ok => |rv| {
            var reply = rv;
            defer zhhttp.freeReply(alloc, &reply);
            try std.testing.expectEqualStrings("Hello", reply.content.?);
            try std.testing.expectEqual(@as(usize, 0), reply.tool_calls.len);
        },
        else => return error.TestUnexpectedResult,
    }

    // Server ignored stream:true and answered one JSON object.
    const json =
        \\"{\"choices\":[{\"message\":{\"role\":\"assistant\",\"content\":\"done\"},\"finish_reason\":\"stop\"}],\"usage\":{\"prompt_tokens\":5,\"completion_tokens\":2}}
    ;
    const m2 = try Mock.start(alloc, io, .ok, "application/json", json, false);
    defer m2.stop();
    const b2 = try m2.baseUrl(alloc);
    defer alloc.free(b2);
    var f2 = io.async(Mock.serve, .{m2});
    const r2 = zhhttp.call(io, alloc, .{ .api_base = b2 }, "{}");
    f2.await(io);
    switch (r2) {
        .ok => |rv| {
            var reply = rv;
            defer zhhttp.freeReply(alloc, &reply);
            try std.testing.expectEqualStrings("done", reply.content.?);
            try std.testing.expectEqual(@as(u64, 5), reply.usage.input_tokens);
        },
        else => return error.TestUnexpectedResult,
    }
}

test "HTTP 400 is api_error with full body; refused connection is failed" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    const err_body = "{\"error\":{\"message\":\"bad messages[2].content\",\"type\":\"invalid_request_error\"}}";
    const mock = try Mock.start(alloc, io, .bad_request, "application/json", err_body, false);
    const base = try mock.baseUrl(alloc);
    defer alloc.free(base);
    var f = io.async(Mock.serve, .{mock});
    const r = zhhttp.call(io, alloc, .{ .api_base = base }, "{}");
    f.await(io);
    mock.stop();
    switch (r) {
        .api_error => |e| {
            defer alloc.free(e.body);
            try std.testing.expectEqual(@as(u16, 400), e.status);
            try std.testing.expectEqualStrings(err_body, e.body);
        },
        else => return error.TestUnexpectedResult,
    }

    // Nothing listens on this port anymore.
    const dead = zhhttp.call(io, alloc, .{ .api_base = base }, "{}");
    switch (dead) {
        .failed => |e| try std.testing.expectEqual(zhhttp.CallError.ConnectionFailed, e),
        else => return error.TestUnexpectedResult,
    }
}

test "in-stream error event is api_error 200; truncated stream is StreamInterrupted" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;

    const err_chunk = "{\"error\":{\"message\":\"No tool output found for function call call_x\",\"code\":\"validation_error\"}}";
    const sse_err = "data: " ++ err_chunk ++ "\n\n";
    const m1 = try Mock.start(alloc, io, .ok, "text/event-stream", sse_err, true);
    defer m1.stop();
    const b1 = try m1.baseUrl(alloc);
    defer alloc.free(b1);
    var f1 = io.async(Mock.serve, .{m1});
    const r1 = zhhttp.call(io, alloc, .{ .api_base = b1 }, "{}");
    f1.await(io);
    switch (r1) {
        .api_error => |e| {
            defer alloc.free(e.body);
            try std.testing.expectEqual(@as(u16, 200), e.status);
            try std.testing.expect(std.mem.indexOf(u8, e.body, "validation_error") != null);
        },
        else => return error.TestUnexpectedResult,
    }

    // Stream ends without [DONE] and without finish_reason.
    const cut = "data: {\"choices\":[{\"delta\":{\"content\":\"par\"}}]}\n\n";
    const m2 = try Mock.start(alloc, io, .ok, "text/event-stream", cut, true);
    defer m2.stop();
    const b2 = try m2.baseUrl(alloc);
    defer alloc.free(b2);
    var f2 = io.async(Mock.serve, .{m2});
    const r2 = zhhttp.call(io, alloc, .{ .api_base = b2 }, "{}");
    f2.await(io);
    switch (r2) {
        .failed => |e| try std.testing.expectEqual(zhhttp.CallError.StreamInterrupted, e),
        else => return error.TestUnexpectedResult,
    }
}
