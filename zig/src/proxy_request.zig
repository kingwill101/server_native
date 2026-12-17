const std = @import("std");
const bridge_protocol = @import("bridge_protocol.zig");
const bridge_io = @import("bridge_io.zig");

pub const Request = struct {
    protocol: []const u8 = "HTTP/2",
    allocator: std.mem.Allocator,
    method: []u8 = &.{},
    scheme: []u8 = &.{},
    authority: []u8 = &.{},
    path: []u8 = &.{},
    headers: std.ArrayList(bridge_protocol.Header) = .empty,
    body: std.ArrayList(u8) = .empty,
    headers_ready: bool = false,
    ended: bool = false,
    cancelled: bool = false,
    started: bool = false,
    request_id: ?u64 = null,
    direct_stage: enum { start, body, end, waiting } = .start,
    consumed_body: usize = 0,
    uncredited_body: usize = 0,
    outgoing_body: usize = 0,
    response_submitted: bool = false,
    outgoing: []u8 = &.{},
    outgoing_offset: usize = 0,
    response: bridge_io.Response = .{},
    response_done: bool = false,
    response_paused: bool = false,

    pub fn deinit(self: *Request) void {
        self.allocator.free(self.outgoing);
        self.response.deinit(self.allocator);
        self.allocator.free(self.method);
        self.allocator.free(self.scheme);
        self.allocator.free(self.authority);
        self.allocator.free(self.path);
        for (self.headers.items) |header| {
            self.allocator.free(header.name);
            self.allocator.free(header.value);
        }
        self.headers.deinit(self.allocator);
        self.body.deinit(self.allocator);
        self.allocator.destroy(self);
    }
};

fn requestHead(request: *Request) bridge_protocol.RequestHead {
    return .{
        .method = request.method,
        .scheme = if (request.scheme.len == 0) "https" else request.scheme,
        .authority = request.authority,
        .path = if (request.path.len == 0) "/" else if (std.mem.indexOfScalar(u8, request.path, '?')) |index| request.path[0..index] else request.path,
        .query = if (std.mem.indexOfScalar(u8, request.path, '?')) |index| request.path[index + 1 ..] else "",
        .protocol = request.protocol,
        .headers = request.headers.items,
    };
}

// Each pass does bounded work per stream; a pending Dart handler never owns
// the connection's receive loop. Only that loop calls the nghttp2 session.
pub fn progressRequest(allocator: std.mem.Allocator, server: anytype, request: *Request) !void {
    if (request.request_id) |id| request.consumed_body += server.takeRequestCredit(id);
    if (!request.headers_ready) return;
    if (server.benchmark_mode != 0) {
        if (!request.response.ready) try bridge_io.benchmarkResponse(allocator, &request.response);
        request.consumed_body += request.body.items.len;
        request.body.clearRetainingCapacity();
        request.response_done = true;
        request.direct_stage = .waiting;
        return;
    }
    if (request.response_done and request.direct_stage == .waiting) return;
    if (!request.started) {
        const head = requestHead(request);
        const start_size = try bridge_protocol.requestStartEncodedSize(head);
        const id = server.next_request_id.fetchAdd(1, .monotonic);
        if (!server.registerRequest(id)) return error.RequestQueueClosed;
        request.request_id = id;
        request.outgoing = try allocator.alloc(u8, start_size);
        _ = try bridge_protocol.encodeRequestStart(head, request.outgoing);
        request.started = true;
    }
    // A single frame is retained across partial writes or queue saturation.
    // Read responses on every pass even when the request producer is blocked.
    if (request.outgoing.len == 0 and request.direct_stage == .body) {
        if (request.body.items.len != 0) {
            const count = @min(request.body.items.len, 16384);
            var buffer: [16390]u8 = undefined;
            const payload = try bridge_protocol.encodeChunk(.request_chunk, request.body.items[0..count], &buffer);
            try queueOutgoing(allocator, request, payload);
            request.outgoing_body = count;
            const remaining = request.body.items.len - count;
            std.mem.copyForwards(u8, request.body.items[0..remaining], request.body.items[count..]);
            request.body.items.len = remaining;
        } else if (request.ended) {
            var end: [2]u8 = undefined;
            _ = try bridge_protocol.encodeTerminal(.request_end, &end);
            try queueOutgoing(allocator, request, &end);
            request.direct_stage = .end;
        }
    }
    if (request.outgoing.len != 0) {
        var sent = false;
        const id = request.request_id.?;
        if (server.reserveRequestBytes(id, request.outgoing_body)) {
            sent = true;
            server.queue.push(@bitCast(id), request.outgoing) catch |err| {
                server.refundRequestBytes(id, request.outgoing_body);
                if (err != error.QueueFull) return err;
                sent = false;
            };
        }
        if (sent) {
            allocator.free(request.outgoing);
            request.outgoing = &.{};
            request.outgoing_offset = 0;
            request.outgoing_body = 0;
            request.direct_stage = if (request.direct_stage == .end) .waiting else .body;
        }
    }
    if (!request.response_done and !request.response_paused) {
        for (0..16) |_| {
            if (request.response_done or request.response.body.items.len >= 256 * 1024) break;
            const frame = server.takeResponse(request.request_id.?) orelse break;
            defer server.allocator.free(frame);
            try bridge_io.decodeResponseFrame(allocator, frame, &request.response, &request.response_done);
        }
    }
    if (request.response.body.items.len > 4 * 1024 * 1024) return error.ResponseTooLarge;
    if (request.response.ready) try advertiseHttp3(allocator, server, &request.response);
}

fn queueOutgoing(allocator: std.mem.Allocator, request: *Request, payload: []const u8) !void {
    request.outgoing = try allocator.alloc(u8, payload.len);
    @memcpy(request.outgoing, payload);
}

/// Advertise only a live UDP listener, preserving an explicit application value.
pub fn advertiseHttp3(a: std.mem.Allocator, server: anytype, response: *bridge_io.Response) !void {
    if (server.http3 == null) return;
    for (response.headers.items) |header| {
        if (std.ascii.eqlIgnoreCase(header.name, "alt-svc")) return;
    }
    const name = try a.dupe(u8, "alt-svc");
    errdefer a.free(name);
    const value = try std.fmt.allocPrint(a, "h3=\":{d}\"; ma=86400", .{server.port});
    errdefer a.free(value);
    try response.headers.append(a, .{ .name = name, .value = value });
}

/// Finish a body already exposed to Dart before retiring a cancelled stream.
/// Queue saturation is retried by the connection owner on its next turn.
pub fn finishCancelledRequest(server: anytype, request: *Request) !bool {
    if (request.request_id) |id| {
        if (request.direct_stage != .start and request.direct_stage != .waiting) {
            var end: [2]u8 = undefined;
            _ = try bridge_protocol.encodeTerminal(.request_end, &end);
            server.queue.push(@bitCast(id), &end) catch |err| {
                if (err == error.QueueFull) return false;
                return err;
            };
            request.direct_stage = .waiting;
        }
    }
    return true;
}

test "shared request framing preserves HTTP3 protocol and query" {
    var request: Request = .{ .allocator = std.testing.allocator, .protocol = "HTTP/3" };
    request.path = try std.testing.allocator.dupe(u8, "/echo?q=a%20b&q=c");
    defer std.testing.allocator.free(request.path);
    const head = requestHead(&request);
    try std.testing.expectEqualStrings("HTTP/3", head.protocol);
    try std.testing.expectEqualStrings("/echo", head.path);
    try std.testing.expectEqualStrings("q=a%20b&q=c", head.query);
}

test "Alt-Svc exists only for live HTTP3 and preserves application override" {
    const FakeServer = struct { http3: ?u8, port: u16 };
    var response = bridge_io.Response{};
    defer response.deinit(std.testing.allocator);
    var server: FakeServer = .{ .http3 = null, .port = 8443 };
    try advertiseHttp3(std.testing.allocator, &server, &response);
    try std.testing.expectEqual(@as(usize, 0), response.headers.items.len);
    server.http3 = 1;
    try advertiseHttp3(std.testing.allocator, &server, &response);
    try std.testing.expectEqualStrings("h3=\":8443\"; ma=86400", response.headers.items[0].value);
    server.port = 9443;
    try advertiseHttp3(std.testing.allocator, &server, &response);
    try std.testing.expectEqual(@as(usize, 1), response.headers.items.len);
    try std.testing.expectEqualStrings("h3=\":8443\"; ma=86400", response.headers.items[0].value);
}

test "cancelled request terminal is retried under queue pressure without duplicates" {
    const Queue = @import("event_queue.zig").Queue;
    var queue = try Queue.init(std.testing.allocator, 1);
    defer queue.deinit();
    var server = .{ .queue = &queue };
    var request: Request = .{ .allocator = std.testing.allocator, .request_id = 7, .direct_stage = .body };
    try queue.push(9, "busy");
    try std.testing.expect(!try finishCancelledRequest(&server, &request));
    const busy = queue.pop().?;
    queue.release(busy);
    try std.testing.expect(try finishCancelledRequest(&server, &request));
    try std.testing.expect(try finishCancelledRequest(&server, &request));
    try std.testing.expectEqual(@as(usize, 1), queue.count());
    const end = queue.pop().?;
    defer queue.release(end);
    try std.testing.expectEqual(@as(i64, 7), end.request_id);
    try std.testing.expectEqualSlices(u8, &.{ 1, 5 }, end.payload);
}

test "progressive direct request waits for queue capacity and never invents EOF" {
    const Queue = @import("event_queue.zig").Queue;
    const Fake = struct {
        queue: *Queue,
        allocator: std.mem.Allocator = std.testing.allocator,
        next_request_id: std.atomic.Value(u64) = .init(1),
        http3: ?u8 = null,
        port: u16 = 0,
        benchmark_mode: u8 = 0,
        outstanding: usize = 0,
        credit: usize = 0,
        pub fn registerRequest(_: *@This(), _: u64) bool {
            return true;
        }
        pub fn reserveRequestBytes(self: *@This(), _: u64, n: usize) bool {
            self.outstanding += n;
            return true;
        }
        pub fn refundRequestBytes(self: *@This(), _: u64, n: usize) void {
            self.outstanding -= n;
        }
        pub fn takeRequestCredit(self: *@This(), _: u64) usize {
            const n = self.credit;
            self.credit = 0;
            return n;
        }
        pub fn takeResponse(_: *@This(), _: u64) ?[]u8 {
            return null;
        }
    };
    const a = std.testing.allocator;
    var queue = try Queue.init(a, 1);
    defer queue.deinit();
    var server: Fake = .{ .queue = &queue };
    const request = try a.create(Request);
    request.* = .{ .allocator = a, .headers_ready = true };
    defer request.deinit();
    try progressRequest(a, &server, request);
    try request.body.appendSlice(a, "abc");
    try progressRequest(a, &server, request);
    try std.testing.expectEqual(@as(usize, 0), request.consumed_body);
    const start = queue.pop().?;
    queue.release(start);
    try progressRequest(a, &server, request);
    try std.testing.expectEqual(@as(usize, 0), request.consumed_body);
    try std.testing.expectEqual(@as(usize, 3), server.outstanding);
    server.credit = 3;
    try progressRequest(a, &server, request);
    try std.testing.expectEqual(@as(usize, 3), request.consumed_body);
    const chunk = queue.pop().?;
    defer queue.release(chunk);
    try std.testing.expectEqualSlices(u8, &.{ 1, 4, 0, 0, 0, 3, 'a', 'b', 'c' }, chunk.payload);
    for (0..3) |_| try progressRequest(a, &server, request);
    try std.testing.expectEqual(@as(usize, 0), queue.count());
    request.ended = true;
    try progressRequest(a, &server, request);
    const end = queue.pop().?;
    defer queue.release(end);
    try std.testing.expectEqualSlices(u8, &.{ 1, 5 }, end.payload);
    try progressRequest(a, &server, request);
    try std.testing.expectEqual(@as(usize, 0), queue.count());
}

fn advertiseAllocation(allocator: std.mem.Allocator) !void {
    var response: bridge_io.Response = .{};
    defer response.deinit(allocator);
    var server = .{ .http3 = @as(?u8, 1), .port = @as(u16, 65535) };
    try advertiseHttp3(allocator, &server, &response);
    try std.testing.expectEqualStrings("h3=\":65535\"; ma=86400", response.headers.items[0].value);
}

test "Alt-Svc allocation failures release both header fields" {
    try std.testing.checkAllAllocationFailures(std.testing.allocator, advertiseAllocation, .{});
}

test "Alt-Svc preserves a mixed case application override" {
    const a = std.testing.allocator;
    var response: bridge_io.Response = .{};
    defer response.deinit(a);
    const name = try a.dupe(u8, "Alt-SvC");
    const value = try a.dupe(u8, "clear");
    try response.headers.append(a, .{ .name = name, .value = value });
    var server = .{ .http3 = @as(?u8, 1), .port = @as(u16, 443) };
    try advertiseHttp3(a, &server, &response);
    try std.testing.expectEqual(@as(usize, 1), response.headers.items.len);
    try std.testing.expectEqualStrings("clear", response.headers.items[0].value);
}

test "request head defaults and query splitting preserve encoded delimiters" {
    var request: Request = .{ .allocator = std.testing.allocator };
    var head = requestHead(&request);
    try std.testing.expectEqualStrings("/", head.path);
    try std.testing.expectEqualStrings("https", head.scheme);
    try std.testing.expectEqualStrings("", head.query);
    request.path = try std.testing.allocator.dupe(u8, "/a%3Fb?x=?&empty=");
    defer std.testing.allocator.free(request.path);
    head = requestHead(&request);
    try std.testing.expectEqualStrings("/a%3Fb", head.path);
    try std.testing.expectEqualStrings("x=?&empty=", head.query);
}

test "cancellation before dispatch and after request EOF never produces a terminal" {
    var queue = try @import("event_queue.zig").Queue.init(std.testing.allocator, 1);
    defer queue.deinit();
    var server = .{ .queue = &queue };
    var request: Request = .{ .allocator = std.testing.allocator };
    try std.testing.expect(try finishCancelledRequest(&server, &request));
    request.request_id = 1;
    try std.testing.expect(try finishCancelledRequest(&server, &request));
    request.direct_stage = .waiting;
    try std.testing.expect(try finishCancelledRequest(&server, &request));
    try std.testing.expectEqual(@as(usize, 0), queue.count());
}

test "shared benchmark responses bypass the backend and credit discarded uploads" {
    const a = std.testing.allocator;
    const Server = @import("proxy.zig").ProxyServer;
    for ([_]u8{ 1, 2 }) |mode| {
        var queue = try @import("event_queue.zig").Queue.init(a, 1);
        defer queue.deinit();
        var server: Server = .{ .allocator = a, .queue = &queue, .pending = .init(a), .listener = .{ .fd = -1, .port = 0 }, .port = 0, .benchmark_mode = mode };
        defer server.pending.deinit();
        const request = try a.create(Request);
        request.* = .{ .allocator = a, .headers_ready = true, .uncredited_body = 3 };
        defer request.deinit();
        try request.body.appendSlice(a, "abc");
        try progressRequest(a, &server, request);
        try std.testing.expect(request.response_done and request.response.ready);
        try std.testing.expectEqual(@as(usize, 3), request.consumed_body);
        try std.testing.expectEqual(@as(usize, 0), request.body.items.len);
        try std.testing.expect(request.request_id == null);
        const response_size = request.response.body.items.len;
        // A later upload batch must release flow credit without duplicating output.
        try request.body.appendSlice(a, "defg");
        try progressRequest(a, &server, request);
        try std.testing.expectEqual(@as(usize, 7), request.consumed_body);
        try std.testing.expectEqual(response_size, request.response.body.items.len);
        try std.testing.expectEqual(@as(u32, 0), server.pending.count());
        try std.testing.expectEqual(@as(usize, 0), queue.count());
    }
}
