const std = @import("std");
const bridge_io = @import("bridge_io.zig");
const bridge_protocol = @import("bridge_protocol.zig");
const http1 = @import("http1.zig").posix;

pub const max_header_bytes: usize = 64 * 1024;
pub const max_body_bytes: usize = 32 * 1024 * 1024;

/// Serves one HTTP/1.1 request in benchmark mode: parses framing just
/// enough to drain the body, then answers with the static benchmark
/// response without involving Dart. Returns keep-alive.
pub fn serveBenchmarkConnection(
    allocator: std.mem.Allocator,
    server: anytype,
    connection: *http1.Connection,
    input: *std.ArrayList(u8),
) !bool {
    var scratch: [8192]u8 = undefined;
    var header_end: ?usize = null;
    var content_length: usize = 0;
    var chunked_body = false;

    while (header_end == null) {
        if (server.stopped.load(.acquire)) return false;
        if (std.mem.indexOf(u8, input.items, "\r\n\r\n")) |index| {
            header_end = index + 4;
            if (header_end.? > max_header_bytes) return error.HeadersTooLarge;
            const header_bytes = input.items[0..index];
            var lines = std.mem.splitSequence(u8, header_bytes, "\r\n");
            _ = lines.next();
            while (lines.next()) |line| {
                const colon = std.mem.indexOfScalar(u8, line, ':') orelse continue;
                const name = trim(line[0..colon]);
                const value = trim(line[colon + 1 ..]);
                if (asciiEqualIgnoreCase(name, "content-length")) {
                    content_length = std.fmt.parseUnsigned(usize, value, 10) catch return error.InvalidContentLength;
                } else if (asciiEqualIgnoreCase(name, "transfer-encoding")) {
                    chunked_body = containsToken(value, "chunked");
                }
            }
            if (!chunked_body and content_length > max_body_bytes) return error.BodyTooLarge;
            break;
        }
        if (input.items.len > max_header_bytes) return error.HeadersTooLarge;
        const count = (try http1.receiveTimeoutConnection(connection, &scratch, 50)) orelse continue;
        if (count == 0) return false;
        try input.appendSlice(allocator, scratch[0..count]);
    }

    var scanner: ChunkScanner = .{};
    var body_end: usize = undefined;
    while (true) {
        if (server.stopped.load(.acquire)) return false;
        if (chunked_body) {
            if (try scanner.scan(input.items[header_end.?..])) |end| {
                body_end = header_end.? + end;
                break;
            }
        } else if (input.items.len >= header_end.? + content_length) {
            body_end = header_end.? + content_length;
            break;
        }
        const count = (try http1.receiveTimeoutConnection(connection, &scratch, 50)) orelse continue;
        if (count == 0) return error.ConnectionClosed;
        try input.appendSlice(allocator, scratch[0..count]);
        if (input.items.len > header_end.? + max_body_bytes + max_header_bytes) return error.BodyTooLarge;
    }
    const first_line_end = std.mem.indexOfScalar(u8, input.items[0 .. header_end.? - 4], '\r') orelse header_end.? - 4;
    const first_line = input.items[0..first_line_end];
    const second_space = std.mem.indexOfScalarPos(u8, first_line, std.mem.indexOfScalar(u8, first_line, ' ') orelse return error.InvalidRequest, ' ') orelse return error.InvalidRequest;
    const protocol = first_line[second_space + 1 ..];
    var keep_alive = !std.mem.eql(u8, protocol, "HTTP/1.0");
    var lines = std.mem.splitSequence(u8, input.items[0 .. header_end.? - 4], "\r\n");
    _ = lines.next();
    while (lines.next()) |line| {
        const colon = std.mem.indexOfScalar(u8, line, ':') orelse continue;
        const name = trim(line[0..colon]);
        const value = trim(line[colon + 1 ..]);
        if (asciiEqualIgnoreCase(name, "connection")) {
            if (containsToken(value, "close")) keep_alive = false;
            if (containsToken(value, "keep-alive")) keep_alive = true;
        }
    }

    // Keep bytes belonging to the next request.
    const remaining = input.items.len - body_end;
    @memmove(input.items[0..remaining], input.items[body_end..]);
    input.items.len = remaining;

    var response = bridge_io.Response{};
    defer response.deinit(allocator);
    try bridge_io.benchmarkResponse(allocator, &response);
    var output: std.ArrayList(u8) = .empty;
    defer output.deinit(allocator);
    try appendHttpResponse(allocator, &output, response.status, response.headers.items, response.body.items, keep_alive);
    connection.response_started = true;
    try http1.sendAllConnection(connection, output.items);
    return keep_alive;
}

pub const ChunkScanner = struct {
    offset: usize = 0,
    decoded_bytes: usize = 0,

    pub fn scan(self: *ChunkScanner, encoded: []const u8) !?usize {
        while (true) {
            const line_end = std.mem.indexOfPos(u8, encoded, self.offset, "\r\n") orelse {
                if (encoded.len - self.offset > max_header_bytes) return error.InvalidChunkedBody;
                return null;
            };
            const line = encoded[self.offset..line_end];
            const size_text = if (std.mem.indexOfScalar(u8, line, ';')) |end| line[0..end] else line;
            const size = std.fmt.parseUnsigned(usize, trim(size_text), 16) catch return error.InvalidChunkedBody;
            const start = line_end + 2;
            if (size > max_body_bytes - self.decoded_bytes) return error.BodyTooLarge;
            if (encoded.len - start < size + 2) return null;
            const end = start + size;
            if (!std.mem.eql(u8, encoded[end..][0..2], "\r\n")) return error.InvalidChunkedBody;
            if (size == 0) return end + 2;
            self.offset = end + 2;
            self.decoded_bytes += size;
        }
    }
};

pub fn decodeChunkedBody(allocator: std.mem.Allocator, encoded: []const u8) ![]u8 {
    var output: std.ArrayList(u8) = .empty;
    defer output.deinit(allocator);
    var offset: usize = 0;
    while (true) {
        const line_end = std.mem.indexOfPos(u8, encoded, offset, "\r\n") orelse return error.InvalidChunkedBody;
        const raw_size = trim(encoded[offset..line_end]);
        const size_text = if (std.mem.indexOfScalar(u8, raw_size, ';')) |separator|
            raw_size[0..separator]
        else
            raw_size;
        const size = std.fmt.parseUnsigned(usize, trim(size_text), 16) catch return error.InvalidChunkedBody;
        offset = line_end + 2;
        if (size == 0) return output.toOwnedSlice(allocator);
        if (size > max_body_bytes -| output.items.len or size > encoded.len -| offset) return error.BodyTooLarge;
        try output.appendSlice(allocator, encoded[offset .. offset + size]);
        offset += size;
        if (encoded.len -| offset < 2 or !std.mem.eql(u8, encoded[offset .. offset + 2], "\r\n")) return error.InvalidChunkedBody;
        offset += 2;
    }
}

pub fn appendUpgradeResponse(allocator: std.mem.Allocator, output: *std.ArrayList(u8), status: u16, headers: []const bridge_protocol.Header) !void {
    try appendFormat(allocator, output, "HTTP/1.1 {d} {s}\r\n", .{ status, reason(status) });
    for (headers) |header| try appendFormat(allocator, output, "{s}: {s}\r\n", .{ header.name, header.value });
    try output.appendSlice(allocator, "\r\n");
}

pub fn appendHttpResponse(
    allocator: std.mem.Allocator,
    output: *std.ArrayList(u8),
    status: u16,
    headers: []const bridge_protocol.Header,
    body: []const u8,
    keep_alive: bool,
) !void {
    try appendFormat(allocator, output, "HTTP/1.1 {d} {s}\r\n", .{ status, reason(status) });
    var has_length = false;
    var has_connection = false;
    for (headers) |header| {
        if (asciiEqualIgnoreCase(header.name, "content-length")) has_length = true;
        if (asciiEqualIgnoreCase(header.name, "connection")) has_connection = true;
        try appendFormat(allocator, output, "{s}: {s}\r\n", .{ header.name, header.value });
    }
    if (!has_length) try appendFormat(allocator, output, "content-length: {d}\r\n", .{body.len});
    if (!has_connection) {
        if (keep_alive) try output.appendSlice(allocator, "connection: keep-alive\r\n") else try output.appendSlice(allocator, "connection: close\r\n");
    }
    try output.appendSlice(allocator, "\r\n");
    try output.appendSlice(allocator, body);
}

fn appendFormat(
    allocator: std.mem.Allocator,
    output: *std.ArrayList(u8),
    comptime format: []const u8,
    args: anytype,
) !void {
    const text = try std.fmt.allocPrint(allocator, format, args);
    defer allocator.free(text);
    try output.appendSlice(allocator, text);
}

fn reason(status: u16) []const u8 {
    return switch (status) {
        101 => "Switching Protocols",
        200 => "OK",
        201 => "Created",
        204 => "No Content",
        301 => "Moved Permanently",
        302 => "Found",
        400 => "Bad Request",
        401 => "Unauthorized",
        403 => "Forbidden",
        404 => "Not Found",
        405 => "Method Not Allowed",
        500 => "Internal Server Error",
        502 => "Bad Gateway",
        503 => "Service Unavailable",
        else => "Response",
    };
}

pub fn containsToken(value: []const u8, token: []const u8) bool {
    var parts = std.mem.splitScalar(u8, value, ',');
    while (parts.next()) |part| if (asciiEqualIgnoreCase(trim(part), token)) return true;
    return false;
}

pub fn trim(value: []const u8) []const u8 {
    var start: usize = 0;
    var end = value.len;
    while (start < end and (value[start] == ' ' or value[start] == '\t')) start += 1;
    while (end > start and (value[end - 1] == ' ' or value[end - 1] == '\t')) end -= 1;
    return value[start..end];
}

pub fn asciiEqualIgnoreCase(left: []const u8, right: []const u8) bool {
    if (left.len != right.len) return false;
    // Exact match first: most header names arrive already lowercase,
    // and memcmp beats the per-char case fold on that path.
    if (std.mem.eql(u8, left, right)) return true;
    for (left, right) |a, b| {
        if (std.ascii.toLower(a) != std.ascii.toLower(b)) return false;
    }
    return true;
}

fn chunkedAllocation(allocator: std.mem.Allocator) !void {
    const decoded = try decodeChunkedBody(allocator, "3;ext=value\r\na\x00b\r\n2\r\ncd\r\n0\r\n\r\n");
    defer allocator.free(decoded);
    try std.testing.expectEqualSlices(u8, "a\x00bcd", decoded);
}

test "HTTP1 chunked body decodes binary extensions and unwinds allocation failure" {
    try std.testing.checkAllAllocationFailures(std.testing.allocator, chunkedAllocation, .{});
    const empty = try decodeChunkedBody(std.testing.allocator, "0\r\n\r\n");
    defer std.testing.allocator.free(empty);
    try std.testing.expectEqual(@as(usize, 0), empty.len);
}

test "HTTP1 malformed chunk suffix releases previously decoded chunks" {
    for ([_][]const u8{ "1\r\nx\r\n", "1\r\nx\r\nZ\r\n", "1\r\nxZZ", "1\r\nx\r\n2\r\ny", "2000001\r\n" }) |body| {
        if (decodeChunkedBody(std.testing.allocator, body)) |decoded| {
            std.testing.allocator.free(decoded);
            return error.AcceptedInvalidChunk;
        } else |err| try std.testing.expect(err == error.InvalidChunkedBody or err == error.BodyTooLarge);
    }
}

test "chunk scanner handles every split and leaves pipelined bytes untouched" {
    const wire = "5\r\n\r\n0\r\n\r\n0;done=yes\r\n\r\n";
    for (0..wire.len) |split| {
        var scanner: ChunkScanner = .{};
        try std.testing.expectEqual(@as(?usize, null), try scanner.scan(wire[0..split]));
        try std.testing.expectEqual(@as(?usize, wire.len), try scanner.scan(wire ++ "GET /next HTTP/1.1\r\n\r\n"));
    }
    var empty: ChunkScanner = .{};
    try std.testing.expectEqual(@as(?usize, 5), try empty.scan("0\r\n\r\nGET /next"));
}

test "chunk scanner rejects missing delimiters and decoded body overflow" {
    var malformed: ChunkScanner = .{};
    try std.testing.expectError(error.InvalidChunkedBody, malformed.scan("1\r\nxXX"));
    var oversized: ChunkScanner = .{};
    try std.testing.expectError(error.BodyTooLarge, oversized.scan("2000001\r\n"));
}
