//! T-3 transport layer: chat completions HTTP POST + SSE stream reading.
//!
//! `call` posts body_json to {api_base}/chat/completions and assembles a Reply:
//! - 200 + text/event-stream: frames SSE events itself, feeds each data payload
//!   to provider.Reducer (delta merging lives there), extracts usage separately.
//! - 200 + other content type: the server ignored stream:true; parses one JSON
//!   object (choices[0].message) into a Reply.
//! - non-200, or an {"error":...} payload inside a 200 stream: api_error.
//! - network failures: failed(ConnectionFailed/StreamInterrupted/InvalidResponse).
//! No retries here; that is the caller's job.
//!
//! Ownership: every slice in a returned Reply belongs to alloc; release with
//! freeReply. ApiError.body belongs to alloc; the caller frees it.
const std = @import("std");
const provider = @import("provider.zig");
const anthropic = @import("anthropic.zig");
const responses = @import("responses.zig");

const Allocator = std.mem.Allocator;

pub const Protocol = enum { chat, anthropic, responses };

pub const Options = struct {
    api_base: []const u8,
    api_key: ?[]const u8 = null,
    protocol: Protocol = .chat,
};

pub const Usage = struct {
    input_tokens: u64 = 0,
    output_tokens: u64 = 0,
    cached_tokens: u64 = 0,
    cost_usd: ?f64 = null,
};

pub const Reply = struct {
    content: ?[]const u8,
    tool_calls: []const provider.ToolCall,
    finish_reason: ?[]const u8,
    usage: Usage,
};

pub fn freeReply(alloc: Allocator, reply: *Reply) void {
    if (reply.content) |text| alloc.free(text);
    if (reply.finish_reason) |text| alloc.free(text);
    for (reply.tool_calls) |tc| {
        alloc.free(tc.id);
        alloc.free(tc.name);
        alloc.free(tc.arguments);
    }
    alloc.free(reply.tool_calls);
    reply.* = undefined;
}

pub const ApiError = struct { status: u16, body: []const u8 };

pub const CallError = error{
    ConnectionFailed,
    StreamInterrupted,
    InvalidResponse,
    OutOfMemory,
};

pub const Result = union(enum) {
    ok: Reply,
    api_error: ApiError,
    failed: CallError,
};

pub fn call(io: std.Io, alloc: Allocator, opts: Options, body_json: []const u8) Result {
    return callInner(io, alloc, opts, body_json) catch |err| .{ .failed = err };
}

fn callInner(io: std.Io, alloc: Allocator, opts: Options, body_json: []const u8) CallError!Result {
    const base = std.mem.trimEnd(u8, opts.api_base, "/");
    const endpoint: []const u8 = switch (opts.protocol) {
        .chat => "/chat/completions",
        .anthropic => "/messages",
        .responses => "/responses",
    };
    const url = try std.fmt.allocPrint(alloc, "{s}{s}", .{ base, endpoint });
    defer alloc.free(url);
    const uri = std.Uri.parse(url) catch return error.ConnectionFailed;

    var auth_buf: [512]u8 = undefined;
    var auth_heap: ?[]u8 = null;
    defer if (auth_heap) |h| alloc.free(h);
    var headers: std.http.Client.Request.Headers = .{};
    var extra: [3]std.http.Header = undefined;
    var extra_len: usize = 1;
    extra[0] = .{ .name = "content-type", .value = "application/json" };
    if (opts.api_key) |key| {
        switch (opts.protocol) {
            .anthropic => {
                // x-api-key carries the raw key; anthropic-version is required.
                extra[1] = .{ .name = "x-api-key", .value = key };
                extra[2] = .{ .name = "anthropic-version", .value = "2023-06-01" };
                extra_len = 3;
            },
            .chat, .responses => {
                const value = std.fmt.bufPrint(&auth_buf, "Bearer {s}", .{key}) catch b: {
                    const h = try std.fmt.allocPrint(alloc, "Bearer {s}", .{key});
                    auth_heap = h;
                    break :b h;
                };
                headers.authorization = .{ .override = value };
            },
        }
    }

    var client: std.http.Client = .{ .allocator = alloc, .io = io };
    defer client.deinit();
    var req = client.request(.POST, uri, .{
        .headers = headers,
        .extra_headers = extra[0..extra_len],
        .keep_alive = false,
    }) catch return error.ConnectionFailed;
    defer req.deinit();
    req.sendBodyComplete(@constCast(body_json)) catch return error.ConnectionFailed;
    var response = req.receiveHead(&.{}) catch return error.ConnectionFailed;

    const status: u16 = @intFromEnum(response.head.status);
    // content_type points into the head buffer; copy before readerDecompressing
    // invalidates those strings.
    const is_sse = std.mem.startsWith(u8, response.head.content_type orelse "", "text/event-stream");
    var transfer_buf: [16384]u8 = undefined;
    // std.http.Client advertises gzip/deflate/zstd by default; real gateways
    // compress SSE streams, so read through the decompressing reader.
    const decompress_buffer: []u8 = switch (response.head.content_encoding) {
        .identity => &.{},
        .zstd => try alloc.alloc(u8, std.compress.zstd.default_window_len),
        .deflate, .gzip => try alloc.alloc(u8, std.compress.flate.max_window_len),
        .compress => return error.InvalidResponse,
    };
    defer if (decompress_buffer.len > 0) alloc.free(decompress_buffer);
    var decompress: std.http.Decompress = undefined;
    const reader = response.readerDecompressing(&transfer_buf, &decompress, decompress_buffer);

    if (status != 200) {
        const body = reader.allocRemaining(alloc, .unlimited) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return error.ConnectionFailed,
        };
        return .{ .api_error = .{ .status = status, .body = body } };
    }

    if (is_sse) {
        return readStream(alloc, reader, opts.protocol);
    }
    const body = reader.allocRemaining(alloc, .unlimited) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.ConnectionFailed,
    };
    defer alloc.free(body);
    return assembleJson(alloc, body, opts.protocol);
}

/// SSE framing: blank line ends an event, `data:` lines join with \n,
/// event:/id:/comment lines are ignored. Each data payload goes through the
/// protocol's reducer; chat also extracts usage separately.
fn readStream(alloc: Allocator, reader: *std.Io.Reader, protocol: Protocol) CallError!Result {
    switch (protocol) {
        .chat => return readChatStream(alloc, reader),
        .anthropic => return readProtocolStream(alloc, reader, anthropic.Reducer),
        .responses => return readProtocolStream(alloc, reader, responses.Reducer),
    }
}

/// Generic framed-event loop shared by the anthropic/responses reducers: both
/// expose init/deinit/accept/stopped/finish with the same shapes. A payload
/// carrying a top-level "error" (or type error/response.failed) is an api_error;
/// a stream that ends without the reducer's completion marker is interrupted.
fn readProtocolStream(alloc: Allocator, reader: *std.Io.Reader, comptime R: type) CallError!Result {
    var reducer = R.init(alloc);
    defer reducer.deinit();

    var data: std.ArrayList(u8) = .empty;
    defer data.deinit(alloc);

    while (true) {
        const raw = reader.takeDelimiter('\n') catch |err| switch (err) {
            error.StreamTooLong => return error.InvalidResponse,
            error.ReadFailed => return error.ConnectionFailed,
        };
        const line: ?[]const u8 = if (raw) |l| std.mem.trimEnd(u8, try alloc.dupe(u8, l), "\r") else null;
        defer if (line) |l| alloc.free(l);
        if (line == null or line.?.len == 0) {
            if (data.items.len != 0) {
                const payload = try data.toOwnedSlice(alloc);
                defer alloc.free(payload);
                if (try protocolPayloadError(alloc, payload)) |body| {
                    return .{ .api_error = .{ .status = 200, .body = body } };
                }
                reducer.accept(payload) catch |err| switch (err) {
                    error.OutOfMemory => return error.OutOfMemory,
                    else => return error.InvalidResponse,
                };
            }
            if (line == null) break;
            continue;
        }
        const l = line.?;
        if (l[0] == ':') continue;
        if (std.mem.startsWith(u8, l, "data:")) {
            var value = l["data:".len..];
            if (value.len > 0 and value[0] == ' ') value = value[1..];
            if (data.items.len != 0) try data.append(alloc, '\n');
            try data.appendSlice(alloc, value);
        }
    }

    if (!reducer.stopped()) return error.StreamInterrupted;
    const reply = reducer.finish() catch return error.OutOfMemory;
    return .{ .ok = reply };
}

/// Top-level error object, or type error / response.failed: an api_error body.
fn protocolPayloadError(alloc: Allocator, payload: []const u8) CallError!?[]const u8 {
    const trimmed = std.mem.trim(u8, payload, " \t\r\n");
    if (trimmed.len == 0 or std.mem.eql(u8, trimmed, "[DONE]")) return null;
    var parsed = std.json.parseFromSlice(std.json.Value, alloc, trimmed, .{}) catch return null;
    defer parsed.deinit();
    if (parsed.value != .object) return null;
    if (parsed.value.object.get("error")) |e| {
        if (e != .null) return try alloc.dupe(u8, payload);
    }
    if (parsed.value.object.get("type")) |t| {
        if (t == .string and (std.mem.eql(u8, t.string, "error") or std.mem.eql(u8, t.string, "response.failed"))) {
            return try alloc.dupe(u8, payload);
        }
    }
    return null;
}

fn readChatStream(alloc: Allocator, reader: *std.Io.Reader) CallError!Result {
    var reducer = provider.Reducer.init(alloc);
    defer reducer.deinit();
    var usage: Usage = .{};
    var saw_done = false;

    var data: std.ArrayList(u8) = .empty;
    defer data.deinit(alloc);

    while (true) {
        const raw = reader.takeDelimiter('\n') catch |err| switch (err) {
            error.StreamTooLong => return error.InvalidResponse,
            error.ReadFailed => return error.ConnectionFailed,
        };
        // Copy the line out of the reader buffer: takeDelimiter returns a
        // borrowed slice that the next read may rebase away.
        const line: ?[]const u8 = if (raw) |l| std.mem.trimEnd(u8, try alloc.dupe(u8, l), "\r") else null;
        defer if (line) |l| alloc.free(l);
        if (line == null or line.?.len == 0) {
            // Event boundary (or EOF with a trailing unterminated event).
            if (data.items.len != 0) {
                const payload = try data.toOwnedSlice(alloc);
                defer alloc.free(payload);
                switch (try handlePayload(alloc, payload, &reducer, &usage, &saw_done)) {
                    .continue_stream => {},
                    .api_error => |body| return .{ .api_error = .{ .status = 200, .body = body } },
                }
            }
            if (line == null) break;
            continue;
        }
        const l = line.?;
        if (l[0] == ':') continue; // comment / keepalive
        if (std.mem.startsWith(u8, l, "data:")) {
            var value = l["data:".len..];
            if (value.len > 0 and value[0] == ' ') value = value[1..];
            if (data.items.len != 0) try data.append(alloc, '\n');
            try data.appendSlice(alloc, value);
        }
        // event:, id:, retry: and unknown fields are ignored.
    }

    if (!saw_done and !reducer.finish_reason_seen) return error.StreamInterrupted;
    const delta = reducer.finish() catch return error.OutOfMemory;
    const reply = try dupeReply(alloc, delta, usage);
    return .{ .ok = reply };
}

const PayloadOutcome = union(enum) {
    continue_stream,
    api_error: []const u8,
};

fn handlePayload(
    alloc: Allocator,
    payload: []const u8,
    reducer: *provider.Reducer,
    usage: *Usage,
    saw_done: *bool,
) CallError!PayloadOutcome {
    const trimmed = std.mem.trim(u8, payload, " \t\r\n");
    if (trimmed.len == 0) return .continue_stream;
    if (std.mem.eql(u8, trimmed, "[DONE]")) {
        saw_done.* = true;
        _ = reducer.accept(trimmed) catch return error.InvalidResponse;
        return .continue_stream;
    }
    var parsed = std.json.parseFromSlice(std.json.Value, alloc, trimmed, .{}) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.InvalidResponse,
    };
    defer parsed.deinit();
    if (parsed.value == .object) {
        if (parsed.value.object.get("error")) |e| {
            if (e != .null) {
                const body = try alloc.dupe(u8, payload);
                return .{ .api_error = body };
            }
        }
        if (parsed.value.object.get("usage")) |u| {
            if (u == .object) usage.* = parseUsage(u.object);
        }
    }
    _ = reducer.accept(payload) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.InvalidResponse,
    };
    return .continue_stream;
}

fn parseUsage(obj: std.json.ObjectMap) Usage {
    var usage: Usage = .{};
    usage.input_tokens = jsonU64(obj, "prompt_tokens");
    usage.output_tokens = jsonU64(obj, "completion_tokens");
    if (obj.get("prompt_tokens_details")) |details| {
        if (details == .object) usage.cached_tokens = jsonU64(details.object, "cached_tokens");
    }
    if (obj.get("cost")) |cost| {
        usage.cost_usd = switch (cost) {
            .float => |f| f,
            .integer => |i| @floatFromInt(i),
            .number_string => |s| std.fmt.parseFloat(f64, s) catch null,
            else => null,
        };
    }
    return usage;
}

fn jsonU64(obj: std.json.ObjectMap, key: []const u8) u64 {
    const value = obj.get(key) orelse return 0;
    return switch (value) {
        .integer => |i| if (i >= 0) @intCast(i) else 0,
        .float => |f| if (f >= 0) @intFromFloat(f) else 0,
        else => 0,
    };
}

/// Server ignored stream:true and answered a single JSON object.
fn assembleJson(alloc: Allocator, body: []const u8, protocol: Protocol) CallError!Result {
    switch (protocol) {
        .anthropic => {
            const reply = anthropic.assembleJson(alloc, body) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                else => return error.InvalidResponse,
            };
            return .{ .ok = reply };
        },
        .responses => {
            const reply = responses.assembleJson(alloc, body) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                else => return error.InvalidResponse,
            };
            return .{ .ok = reply };
        },
        .chat => {},
    }
    var parsed = std.json.parseFromSlice(std.json.Value, alloc, body, .{}) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.InvalidResponse,
    };
    defer parsed.deinit();
    if (parsed.value != .object) return error.InvalidResponse;
    const root = parsed.value.object;
    if (root.get("error")) |e| {
        if (e != .null) {
            return .{ .api_error = .{ .status = 200, .body = try alloc.dupe(u8, body) } };
        }
    }
    const choices = root.get("choices") orelse return error.InvalidResponse;
    if (choices != .array or choices.array.items.len == 0) return error.InvalidResponse;
    const choice = choices.array.items[0];
    if (choice != .object) return error.InvalidResponse;
    const message = choice.object.get("message") orelse return error.InvalidResponse;
    if (message != .object) return error.InvalidResponse;

    var usage: Usage = .{};
    if (root.get("usage")) |u| {
        if (u == .object) usage = parseUsage(u.object);
    }

    const content: ?[]const u8 = if (message.object.get("content")) |c| switch (c) {
        .string => |s| try alloc.dupe(u8, s),
        .null => null,
        else => return error.InvalidResponse,
    } else null;
    errdefer if (content) |c| alloc.free(c);

    const finish_reason: ?[]const u8 = if (choice.object.get("finish_reason")) |f| switch (f) {
        .string => |s| try alloc.dupe(u8, s),
        .null => null,
        else => return error.InvalidResponse,
    } else null;
    errdefer if (finish_reason) |f| alloc.free(f);

    var calls: std.ArrayList(provider.ToolCall) = .empty;
    errdefer {
        for (calls.items) |tc| {
            alloc.free(tc.id);
            alloc.free(tc.name);
            alloc.free(tc.arguments);
        }
        calls.deinit(alloc);
    }
    if (message.object.get("tool_calls")) |tcs| {
        if (tcs == .array) {
            for (tcs.array.items) |entry| {
                if (entry != .object) return error.InvalidResponse;
                const function = entry.object.get("function") orelse return error.InvalidResponse;
                if (function != .object) return error.InvalidResponse;
                const id = jsonString(function.object, "id") orelse
                    jsonString(entry.object, "id") orelse return error.InvalidResponse;
                const name = jsonString(function.object, "name") orelse return error.InvalidResponse;
                const arguments = jsonString(function.object, "arguments") orelse "";
                const tc: provider.ToolCall = .{
                    .id = try alloc.dupe(u8, id),
                    .name = try alloc.dupe(u8, name),
                    .arguments = try alloc.dupe(u8, arguments),
                };
                try calls.append(alloc, tc);
            }
        } else if (tcs != .null) return error.InvalidResponse;
    }

    return .{ .ok = .{
        .content = content,
        .tool_calls = try calls.toOwnedSlice(alloc),
        .finish_reason = finish_reason,
        .usage = usage,
    } };
}

fn jsonString(obj: std.json.ObjectMap, key: []const u8) ?[]const u8 {
    const value = obj.get(key) orelse return null;
    return switch (value) {
        .string => |s| s,
        else => null,
    };
}

/// Reducer.finish returns borrowed slices; copy everything into alloc-owned memory.
fn dupeReply(alloc: Allocator, delta: provider.Delta, usage: Usage) CallError!Reply {
    var reply: Reply = .{
        .content = null,
        .tool_calls = &.{},
        .finish_reason = null,
        .usage = usage,
    };
    errdefer freeReply(alloc, &reply);
    if (delta.content) |text| reply.content = try alloc.dupe(u8, text);
    if (delta.finish_reason) |text| reply.finish_reason = try alloc.dupe(u8, text);
    const calls = try alloc.alloc(provider.ToolCall, delta.tool_calls.len);
    reply.tool_calls = calls;
    var filled: usize = 0;
    errdefer {
        for (calls[0..filled]) |tc| {
            alloc.free(tc.id);
            alloc.free(tc.name);
            alloc.free(tc.arguments);
        }
    }
    for (delta.tool_calls, 0..) |tc, i| {
        calls[i] = .{
            .id = try alloc.dupe(u8, tc.id),
            .name = try alloc.dupe(u8, tc.name),
            .arguments = try alloc.dupe(u8, tc.arguments),
        };
        filled += 1;
    }
    return reply;
}
