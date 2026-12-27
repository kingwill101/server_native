//! Per-connection HTTP/1.1 state machine for the tick reactor.
//!
//! One Conn lives per socket on a reactor. It parses the head into
//! abi_tick header slots over its reused read buffer, holds the exchange
//! view Dart sees (the first field, so respond* recovers the Conn with
//! @fieldParentPtr), and owns all socket writes. The reactor thread is
//! the only toucher; Dart touches the view only between ticks.
//!
//! Bodies already buffered at head completion ride inline by pointer
//! (chunked decoded into a reused buffer); incomplete bodies dispatch
//! early and stream through readChunk with a bounded buffer and a
//! discard drain after early responses (step 4).

const std = @import("std");
const abi_tick = @import("abi_tick.zig");
const bridge_io = @import("bridge_io.zig");
const http1 = @import("http1.zig").posix;
const proxy_http1 = @import("proxy_http1.zig");
const Reactor = @import("reactor.zig").Reactor;
const waiter = @import("waiter.zig");

const c = @cImport({
    @cInclude("sys/socket.h");
    @cInclude("errno.h");
    @cInclude("openssl/ssl.h");
});

/// Method ids in ExchangeBits.method. Dart mirrors these constants.
pub const method_other: u8 = 0;
pub const method_get: u8 = 1;
pub const method_head: u8 = 2;
pub const method_post: u8 = 3;
pub const method_put: u8 = 4;
pub const method_delete: u8 = 5;
pub const method_patch: u8 = 6;
pub const method_options: u8 = 7;
pub const method_trace: u8 = 8;
pub const method_connect: u8 = 9;

pub fn methodId(name: []const u8) u8 {
    if (std.mem.eql(u8, name, "GET")) return method_get;
    if (std.mem.eql(u8, name, "HEAD")) return method_head;
    if (std.mem.eql(u8, name, "POST")) return method_post;
    if (std.mem.eql(u8, name, "PUT")) return method_put;
    if (std.mem.eql(u8, name, "DELETE")) return method_delete;
    if (std.mem.eql(u8, name, "PATCH")) return method_patch;
    if (std.mem.eql(u8, name, "OPTIONS")) return method_options;
    if (std.mem.eql(u8, name, "TRACE")) return method_trace;
    if (std.mem.eql(u8, name, "CONNECT")) return method_connect;
    return method_other;
}

pub const Stage = enum { head, pending, writing, closing };

pub const Step = enum { alive, close, handed_off };

/// flush() outcome: finished means a response completed and the
/// connection reset to head stage (pipelined bytes may already parse).
pub const FlushResult = enum { alive, close, finished };

const Seg = union(enum) {
    owned: struct { ptr: [*]const u8, alloc_len: usize, len: usize },
    scratch: struct { ptr: [*]const u8, len: usize },
};

const Answer = union(enum) {
    none,
    full: struct { ptr: ?[*]const u8, len: usize },
    inline_: struct { len: usize },
};

const h2_preface = "PRI * HTTP/2.0\r\n\r\nSM\r\n\r\n";
var dummy_slots: [1]abi_tick.HeaderSlot = .{.{ .name_off = 0, .name_id = -1, .value_off = 0, .value_len = 0 }};
var dummy_bytes: [1]u8 = .{0};

pub fn dummySlot() [*]abi_tick.HeaderSlot {
    return dummy_slots[0..].ptr;
}

pub fn dummyByte() [*]u8 {
    return dummy_bytes[0..].ptr;
}

pub const body_idle_timeout_ms: i64 = 1000;
pub const write_buf_cap: usize = 16 * 1024;

pub const Conn = struct {
    view: abi_tick.ExchangeView,
    reactor: *Reactor,
    connection: http1.Connection,
    fd: http1.Fd,
    stage: Stage = .head,
    in: std.ArrayList(u8) = .empty,
    slots: std.ArrayList(abi_tick.HeaderSlot) = .empty,
    body_buf: std.ArrayList(u8) = .empty,
    write_buf: [write_buf_cap]u8 = undefined,
    out_segs: std.ArrayList(Seg) = .empty,
    out_head: usize = 0,
    out_off: usize = 0,
    header_len: usize = 0,
    body_span: usize = 0,
    content_length: usize = 0,
    chunked: bool = false,
    scanner: proxy_http1.ChunkScanner = .{},
    keep_alive: bool = true,
    method_is_head: bool = false,
    close_after: bool = false,
    read_closed: bool = false,
    // Single-pass head parse results (parseHead) and incremental scan state.
    search_from: usize = 0,
    head_upgrade: bool = false,
    method_id: u8 = 0,
    head_version: u8 = 1,
    target_off: u32 = 0,
    target_len: u32 = 0,
    // Streamed request body (early dispatch): Dart pulls via readChunk
    // while the exchange is pending. `delivered` counts decoded bytes
    // handed out; `stream_pos` is the raw read offset for chunked.
    streamed: bool = false,
    body_complete: bool = false,
    body_error: bool = false,
    delivered: usize = 0,
    decoded_total: usize = 0,
    stream_pos: usize = 0,
    chunk_left: usize = 0,
    chunk_expect_crlf: bool = false,
    chunk_done: bool = false,
    // Response sent while the body was incomplete: remaining body bytes
    // are drained (discarded) before the next request parses.
    discarding: bool = false,
    // Streamed body at the credit cap: EPOLLIN parked until recheck.
    parked: bool = false,
    // Fd closed while the handler still owns the exchange (peer RST,
    // shutdown): the struct stays alive until the handler settles so
    // late responds cannot dangle. Freed by finish paths or destroy.
    dead: bool = false,
    // Streaming response (respondStart/Chunk/End): segments append
    // directly between ticks; flush finishes only after respondEnd.
    streaming: bool = false,
    resp_finished: bool = false,
    resp_no_body: bool = false,
    resp_chunked: bool = false,
    resp_detach: bool = false,
    // Detached tunnel bytes buffered past the request body, pulled
    // by Dart via readChunk after the body remainder and delivered
    // to the bridge socket. Credit-bounded by the reactor (parked).
    detach_buf: std.ArrayList(u8) = .empty,
    detach_pos: usize = 0,
    // TLS backpressure: a write blocked waiting to read (or a read
    // blocked waiting to write); updateEvents arms the matching
    // epoll direction until the retry succeeds.
    ssl_want_read: bool = false,
    ssl_want_write: bool = false,
    // Detached half-close sent (FIN / TLS close_notify) after the
    // response finished and drained; reads continue until peer EOF.
    write_shutdown_done: bool = false,
    answer: Answer = .none,
    ready_next: ?*Conn = null,
    dirty_next: ?*Conn = null,
    in_ready: bool = false,
    in_dirty: bool = false,
    slot: u32 = 0,
    gen: u32 = 0,
    scheduled: i64 = std.math.maxInt(i64),
    last_progress_ms: i64 = 0,
    events: u32 = 0,
    inflight_counted: bool = false,

    pub fn deinit(self: *Conn, allocator: std.mem.Allocator) void {
        self.in.deinit(allocator);
        self.detach_buf.deinit(allocator);
        self.slots.deinit(allocator);
        self.body_buf.deinit(allocator);
        for (self.out_segs.items[self.out_head..]) |seg| {
            if (seg == .owned and seg.owned.alloc_len != 0) {
                abi_tick.freeBytes(@constCast(seg.owned.ptr), seg.owned.alloc_len);
            }
        }
        self.out_segs.deinit(allocator);
        if (self.answer == .full and self.answer.full.len != 0) {
            if (self.answer.full.ptr) |ptr| abi_tick.freeBytes(@constCast(ptr), self.answer.full.len);
        }
    }
};

const Flow = enum { again, wait, close, handed_off };

/// Advances the connection as far as current bytes allow. The reactor
/// calls this after reads and after a response completes (pipelining).
pub fn progress(reactor: *Reactor, conn: *Conn) Step {
    while (true) {
        switch (conn.stage) {
            .head => {
                if (conn.discarding) {
                    switch (tryDiscard(conn)) {
                        .again => continue,
                        .wait => return .alive,
                        .close => return .close,
                        .handed_off => return .alive,
                    }
                }
                switch (tryHead(reactor, conn)) {
                    .again => continue,
                    .wait => return .alive,
                    .close => return .close,
                    .handed_off => return .handed_off,
                }
            },
            .pending, .writing, .closing => return .alive,
        }
    }
}

/// Incremental search for the head terminator: resumes near the
/// previous end instead of rescanning buffered bytes on every read.
fn scanHeadEnd(conn: *Conn) ?usize {
    const from = @min(conn.search_from, conn.in.items.len);
    if (std.mem.indexOfPos(u8, conn.in.items, from, "\r\n\r\n")) |index| return index;
    conn.search_from = conn.in.items.len -| 3;
    return null;
}

fn tryHead(reactor: *Reactor, conn: *Conn) Flow {
    if (reactor.server.http2_enabled) {
        if (std.mem.startsWith(u8, conn.in.items, h2_preface)) {
            reactor.handoffHttp2(conn);
            return .handed_off;
        }
        if (conn.in.items.len != 0 and std.mem.startsWith(u8, h2_preface, conn.in.items)) {
            if (conn.read_closed) return .close;
            return .wait;
        }
    }
    const index = scanHeadEnd(conn) orelse {
        if (conn.in.items.len > proxy_http1.max_header_bytes) {
            return failWithError(reactor, conn, error.HeadersTooLarge);
        }
        if (conn.read_closed) return .close;
        return .wait;
    };
    conn.header_len = index + 4;
    parseHead(conn) catch |err| return failWithError(reactor, conn, err);
    // Upgrade requests (e.g. WebSocket) dispatch like any other
    // exchange: the Dart handler answers 101 and detaches, and
    // tunnel bytes flow through readChunk detach reads.
    return dispatchReady(reactor, conn);
}

/// Single pass over the head lines: request line validation, header
/// slots for Dart, and the framing fields (content-length first-wins,
/// transfer-encoding last-token rule, connection/upgrade tokens) with
/// the same semantics as the helpers in proxy_http1.zig.
fn parseHead(conn: *Conn) !void {
    const allocator = conn.reactor.allocator;
    const head_lines = conn.in.items[0 .. conn.header_len - 4];
    var lines = std.mem.splitSequence(u8, head_lines, "\r\n");
    const request_line = lines.next() orelse return error.InvalidRequest;
    const first_space = std.mem.indexOfScalar(u8, request_line, ' ') orelse return error.InvalidRequest;
    const second_space = std.mem.indexOfScalarPos(u8, request_line, first_space + 1, ' ') orelse return error.InvalidRequest;
    const method = request_line[0..first_space];
    const target = request_line[first_space + 1 .. second_space];
    const protocol = request_line[second_space + 1 ..];
    if (!std.mem.eql(u8, protocol, "HTTP/1.0") and !std.mem.eql(u8, protocol, "HTTP/1.1")) {
        return error.InvalidRequest;
    }
    if (std.mem.indexOfScalar(u8, target, '#') != null) return error.InvalidRequestTarget;

    conn.method_id = methodId(method);
    conn.head_version = if (std.mem.eql(u8, protocol, "HTTP/1.0")) 0 else 1;
    conn.target_off = @intCast(@intFromPtr(target.ptr) - @intFromPtr(conn.in.items.ptr));
    conn.target_len = @intCast(target.len);

    conn.slots.clearRetainingCapacity();
    var upgrade = false;
    var saw_upgrade_token = false;
    // Last Connection header wins, matching proxy_http1.requestKeepsAlive.
    var conn_seen = false;
    var conn_empty = false;
    var conn_close = false;
    var conn_keep = false;
    var seen_cl = false;
    var content_length: usize = 0;
    var te_present = false;
    var te_last: []const u8 = "";
    while (lines.next()) |line| {
        if (line.len == 0) break;
        const colon = std.mem.indexOfScalar(u8, line, ':') orelse return error.InvalidRequest;
        const name_raw = line[0..colon];
        const value_trimmed = proxy_http1.trim(line[colon + 1 ..]);
        conn.slots.append(allocator, .{
            .name_off = @intCast(@intFromPtr(name_raw.ptr) - @intFromPtr(conn.in.items.ptr)),
            .name_id = -1,
            .value_off = @intCast(@intFromPtr(value_trimmed.ptr) - @intFromPtr(conn.in.items.ptr)),
            .value_len = @intCast(value_trimmed.len),
        }) catch return error.OutOfMemory;
        // Length dispatch first: at most one candidate name per length.
        switch (name_raw.len) {
            14 => if (proxy_http1.asciiEqualIgnoreCase(name_raw, "content-length")) {
                if (!seen_cl) {
                    seen_cl = true;
                    content_length = std.fmt.parseUnsigned(usize, value_trimmed, 10) catch return error.InvalidContentLength;
                }
            },
            17 => if (proxy_http1.asciiEqualIgnoreCase(name_raw, "transfer-encoding")) {
                te_present = true;
                var tokens = std.mem.splitScalar(u8, value_trimmed, ',');
                while (tokens.next()) |token| {
                    const normalized = proxy_http1.trim(token);
                    if (normalized.len != 0) te_last = normalized;
                }
            },
            10 => if (proxy_http1.asciiEqualIgnoreCase(name_raw, "connection")) {
                conn_seen = true;
                conn_empty = value_trimmed.len == 0;
                conn_close = proxy_http1.containsToken(value_trimmed, "close");
                conn_keep = proxy_http1.containsToken(value_trimmed, "keep-alive");
                if (proxy_http1.containsToken(value_trimmed, "upgrade")) saw_upgrade_token = true;
            },
            7 => if (value_trimmed.len != 0 and proxy_http1.asciiEqualIgnoreCase(name_raw, "upgrade")) {
                upgrade = true;
            },
            else => {},
        }
    }
    // Request framing is indeterminate unless the final coding is chunked.
    if (te_present and !proxy_http1.asciiEqualIgnoreCase(te_last, "chunked")) {
        return error.InvalidTransferEncoding;
    }
    if (content_length > proxy_http1.max_body_bytes) return error.BodyTooLarge;
    if (conn.header_len > proxy_http1.max_header_bytes) return error.HeadersTooLarge;

    conn.content_length = content_length;
    conn.chunked = te_present;
    conn.keep_alive = !(conn_seen and conn_empty) and !conn_close and
        (!std.mem.eql(u8, protocol, "HTTP/1.0") or conn_keep);
    conn.method_is_head = std.mem.eql(u8, method, "HEAD");
    conn.head_upgrade = upgrade and saw_upgrade_token;
}

/// Head parsed: hand the exchange to Dart. Bodies already fully
/// buffered stay inline (the common case); otherwise the exchange is
/// dispatched early with body_streamed set and Dart pulls the rest
/// via readChunk (credit streaming, bounded by the reactor buffer cap).
fn dispatchReady(reactor: *Reactor, conn: *Conn) Flow {
    const allocator = reactor.allocator;
    var inline_body: ?[*]const u8 = null;
    var inline_len: u64 = 0;
    var streamed = false;

    if (conn.chunked) {
        const scanned = conn.scanner.scan(conn.in.items[conn.header_len..]) catch |err| return failWithError(reactor, conn, err);
        if (scanned) |end| {
            conn.body_span = conn.header_len + end;
            conn.body_complete = true;
            const decoded = proxy_http1.decodeChunkedBody(allocator, conn.in.items[conn.header_len..conn.body_span]) catch |err| return failWithError(reactor, conn, err);
            defer allocator.free(decoded);
            conn.body_buf.clearRetainingCapacity();
            conn.body_buf.appendSlice(allocator, decoded) catch return failWithError(reactor, conn, error.OutOfMemory);
            if (decoded.len != 0) inline_body = conn.body_buf.items.ptr;
            inline_len = @intCast(decoded.len);
        } else {
            streamed = true;
        }
    } else if (conn.content_length == 0) {
        conn.body_span = conn.header_len;
        conn.body_complete = true;
    } else if (conn.in.items.len >= conn.header_len + conn.content_length) {
        conn.body_span = conn.header_len + conn.content_length;
        conn.body_complete = true;
        inline_body = conn.in.items[conn.header_len..conn.body_span].ptr;
        inline_len = @intCast(conn.content_length);
    } else {
        streamed = true;
    }

    conn.streamed = streamed;
    if (streamed) {
        conn.stream_pos = conn.header_len;
        conn.chunk_left = 0;
        conn.chunk_expect_crlf = false;
        conn.chunk_done = false;
        conn.delivered = 0;
        conn.decoded_total = 0;
        conn.body_error = false;
        reactor.schedule(conn, conn.last_progress_ms + body_idle_timeout_ms);
    } else {
        reactor.unschedule(conn);
    }

    conn.view.bits.method = conn.method_id;
    conn.view.bits.version = conn.head_version;
    conn.view.bits.keep_alive = conn.keep_alive;
    conn.view.bits.body_streamed = streamed;
    conn.view.bits.slot = @intCast(conn.slot & 0x7ff);
    conn.view.head = conn.in.items.ptr;
    conn.view.head_len = @intCast(conn.header_len);
    conn.view.target_off = conn.target_off;
    conn.view.target_len = conn.target_len;
    conn.view.header_count = @intCast(conn.slots.items.len);
    conn.view.headers = if (conn.slots.items.len != 0) conn.slots.items.ptr else dummySlot();
    conn.view.body = inline_body;
    conn.view.body_len = inline_len;
    conn.view.peer_gone = 0;
    conn.view.write_failed = 0;
    conn.view.chunks_written = 0;
    conn.view.scratch = if (conn.out_segs.items.len == conn.out_head) &conn.write_buf else null;
    conn.view.scratch_cap = write_buf_cap;
    conn.view.request_id = reactor.nextRequestId();
    conn.view.tls = conn.connection.ssl != null;

    conn.stage = .pending;
    reactor.readyPush(conn);
    return .again;
}

pub const ReadChunkResult = enum { chunk, would_block, end, detach_end, error_ };

/// Whether a detached exchange still holds bytes Dart has not yet
/// pulled (body remainder or tunnel bytes). Force-close deferral
/// uses this so the final pull can drain them before the fd closes.
pub fn hasUnreadDetach(conn: *Conn) bool {
    if (!conn.resp_detach) return false;
    if (!conn.chunked and conn.delivered < conn.content_length) return true;
    if (conn.chunked and !conn.streamed and conn.delivered < conn.body_buf.items.len) return true;
    return conn.detach_pos < conn.detach_buf.items.len;
}

/// Moves buffered post-body bytes into the detach buffer so tunnel
/// bytes survive framing resets and readChunk can slice them after
/// the body remainder. Idempotent; no-op unless a detached response
/// is in flight and the body is complete.
pub fn promoteDetachBytes(conn: *Conn) void {
    if (!conn.resp_detach or !conn.body_complete) return;
    if (conn.in.items.len <= conn.body_span) return;
    conn.detach_buf.appendSlice(conn.reactor.allocator, conn.in.items[conn.body_span..]) catch return;
    conn.in.items.len = conn.body_span;
}

/// Pulls the next decoded body slice for a streamed exchange. The
/// slice is borrowed from the read buffer: Dart must copy it before
/// the next readChunk call or tick. Content-length bodies slice the
/// buffered bytes directly; chunked bodies return one chunk payload
/// (or part of it) at a time, mirroring ChunkScanner framing rules
/// (trailers after the 0-chunk are not consumed).
pub fn readChunk(conn: *Conn, out_ptr: *?[*]const u8, out_len: *usize) ReadChunkResult {
    out_ptr.* = null;
    out_len.* = 0;
    if (conn.dead or conn.discarding or conn.body_error) return .error_;
    if (conn.resp_detach and conn.body_complete) return readDetach(conn, out_ptr, out_len);
    if (!conn.streamed) return readInlineBody(conn, out_ptr, out_len);
    if (conn.chunked) return readChunked(conn, out_ptr, out_len);
    if (conn.delivered >= conn.content_length) {
        conn.body_complete = true;
        conn.body_span = conn.header_len + conn.content_length;
        return .end;
    }
    const start = conn.header_len + conn.delivered;
    if (conn.in.items.len <= start) {
        return if (conn.read_closed) .error_ else .would_block;
    }
    const n = @min(conn.in.items.len - start, conn.content_length - conn.delivered);
    out_ptr.* = conn.in.items[start..].ptr;
    out_len.* = n;
    conn.delivered += n;
    if (conn.delivered == conn.content_length) {
        conn.body_complete = true;
        conn.body_span = conn.header_len + conn.content_length;
    }
    return .chunk;
}

/// Serves an inline-complete body through the delivered cursor.
/// Only reachable when Dart attached a pull feed to a non-streamed
/// exchange (HttpServer tick exchanges keep a feed for possible
/// detach); the direct-handler path never pulls these.
fn readInlineBody(conn: *Conn, out_ptr: *?[*]const u8, out_len: *usize) ReadChunkResult {
    if (conn.chunked) {
        if (conn.delivered >= conn.body_buf.items.len) return .end;
        const n = conn.body_buf.items.len - conn.delivered;
        out_ptr.* = conn.body_buf.items[conn.delivered..].ptr;
        out_len.* = n;
        conn.delivered += n;
        return .chunk;
    }
    if (conn.delivered >= conn.content_length) return .end;
    const start = conn.header_len + conn.delivered;
    if (conn.in.items.len <= start) {
        return if (conn.read_closed) .end else .would_block;
    }
    const n = @min(@min(conn.in.items.len - start, conn.content_length - conn.delivered), conn.body_span -| start);
    if (n == 0) return .end;
    out_ptr.* = conn.in.items[start..].ptr;
    out_len.* = n;
    conn.delivered += n;
    return .chunk;
}

/// Serves a detached exchange: any unconsumed body remainder first
/// (detach replay), then raw tunnel bytes buffered past the body.
/// Tunnel EOF (peer closed and buffer drained) is `detach_end`,
/// distinct from body end so Dart can keep the feed open until a
/// detach actually happens.
fn readDetach(conn: *Conn, out_ptr: *?[*]const u8, out_len: *usize) ReadChunkResult {
    promoteDetachBytes(conn);
    if (!conn.chunked and conn.delivered < conn.content_length) {
        const start = conn.header_len + conn.delivered;
        const end = @min(conn.body_span, conn.in.items.len);
        if (end > start) {
            const n = end - start;
            out_ptr.* = conn.in.items[start..].ptr;
            out_len.* = n;
            conn.delivered += n;
            return .chunk;
        }
    } else if (conn.chunked and !conn.streamed and conn.delivered < conn.body_buf.items.len) {
        const n = conn.body_buf.items.len - conn.delivered;
        out_ptr.* = conn.body_buf.items[conn.delivered..].ptr;
        out_len.* = n;
        conn.delivered += n;
        return .chunk;
    }
    if (conn.detach_pos >= conn.detach_buf.items.len) {
        conn.detach_buf.clearRetainingCapacity();
        conn.detach_pos = 0;
        return if (conn.read_closed) .detach_end else .would_block;
    }
    const n = conn.detach_buf.items.len - conn.detach_pos;
    out_ptr.* = conn.detach_buf.items[conn.detach_pos..].ptr;
    out_len.* = n;
    conn.detach_pos += n;
    return .chunk;
}

fn readChunked(conn: *Conn, out_ptr: *?[*]const u8, out_len: *usize) ReadChunkResult {
    while (true) {
        if (conn.chunk_done) return .end;
        if (conn.chunk_left > 0) {
            if (conn.in.items.len <= conn.stream_pos) {
                return if (conn.read_closed) .error_ else .would_block;
            }
            const n = @min(conn.in.items.len - conn.stream_pos, conn.chunk_left);
            out_ptr.* = conn.in.items[conn.stream_pos..].ptr;
            out_len.* = n;
            conn.stream_pos += n;
            conn.chunk_left -= n;
            if (conn.chunk_left == 0) conn.chunk_expect_crlf = true;
            conn.delivered += n;
            return .chunk;
        }
        if (conn.chunk_expect_crlf) {
            if (conn.in.items.len - conn.stream_pos < 2) {
                return if (conn.read_closed) .error_ else .would_block;
            }
            if (!std.mem.eql(u8, conn.in.items[conn.stream_pos..][0..2], "\r\n")) {
                conn.body_error = true;
                return .error_;
            }
            conn.stream_pos += 2;
            conn.chunk_expect_crlf = false;
        }
        const line_end = std.mem.indexOfPos(u8, conn.in.items, conn.stream_pos, "\r\n") orelse {
            if (conn.in.items.len - conn.stream_pos > proxy_http1.max_header_bytes) {
                conn.body_error = true;
                return .error_;
            }
            return if (conn.read_closed) .error_ else .would_block;
        };
        const line = conn.in.items[conn.stream_pos..line_end];
        const size_text = if (std.mem.indexOfScalar(u8, line, ';')) |semi| line[0..semi] else line;
        const size = std.fmt.parseUnsigned(usize, proxy_http1.trim(size_text), 16) catch {
            conn.body_error = true;
            return .error_;
        };
        if (size > proxy_http1.max_body_bytes -| conn.decoded_total) {
            conn.body_error = true;
            return .error_;
        }
        const after_line = line_end + 2;
        if (size == 0) {
            // Commit the terminal line and its final CRLF together so a
            // partial read can resume at the same chunk-size line.
            if (conn.in.items.len - after_line < 2) {
                return if (conn.read_closed) .error_ else .would_block;
            }
            if (!std.mem.eql(u8, conn.in.items[after_line..][0..2], "\r\n")) {
                conn.body_error = true;
                return .error_;
            }
            conn.stream_pos = after_line + 2;
            conn.chunk_done = true;
            conn.body_complete = true;
            conn.body_span = conn.stream_pos;
            return .end;
        }
        conn.decoded_total += size;
        conn.stream_pos = after_line;
        conn.chunk_left = size;
    }
}

test "streamed chunked body resumes a split terminal CRLF" {
    const allocator = std.testing.allocator;
    var conn: Conn = .{
        .view = undefined,
        .reactor = undefined,
        .connection = undefined,
        .fd = undefined,
        .streamed = true,
        .chunked = true,
    };
    defer conn.deinit(allocator);

    var ptr: ?[*]const u8 = null;
    var len: usize = 0;
    try conn.in.appendSlice(allocator, "5\r\nhello\r\n0\r\n");
    try std.testing.expectEqual(ReadChunkResult.chunk, readChunk(&conn, &ptr, &len));
    try std.testing.expectEqualStrings("hello", ptr.?[0..len]);
    try std.testing.expectEqual(ReadChunkResult.would_block, readChunk(&conn, &ptr, &len));
    try conn.in.append(allocator, '\r');
    try std.testing.expectEqual(ReadChunkResult.would_block, readChunk(&conn, &ptr, &len));

    const next = "GET /next HTTP/1.1\r\nHost: x\r\n\r\n";
    try conn.in.appendSlice(allocator, "\n" ++ next);
    try std.testing.expectEqual(ReadChunkResult.end, readChunk(&conn, &ptr, &len));
    try std.testing.expect(conn.body_complete);
    try std.testing.expectEqualStrings(next, conn.in.items[conn.body_span..]);
}

/// Raw body bytes buffered past what Dart has consumed; the reactor
/// stops reading while a streamed exchange is at the credit cap.
pub fn bufferedBodyBytes(conn: *Conn) usize {
    if (conn.chunked) return conn.in.items.len -| conn.stream_pos;
    return conn.in.items.len -| (conn.header_len + conn.delivered);
}

/// Drains an unconsumed body after an early response until the exact
/// body end is buffered, then resets for the next pipelined request.
fn tryDiscard(conn: *Conn) Flow {
    if (conn.dead) return .close;
    if (conn.chunked) {
        const scanned = conn.scanner.scan(conn.in.items[conn.header_len..]) catch return .close;
        if (scanned) |end| {
            conn.body_span = conn.header_len + end;
            finishExchange(conn.reactor, conn);
            return .again;
        }
    } else if (conn.in.items.len >= conn.header_len + conn.content_length) {
        conn.body_span = conn.header_len + conn.content_length;
        finishExchange(conn.reactor, conn);
        return .again;
    }
    if (conn.read_closed) return .close;
    return .wait;
}

/// Records a full-wire response (ownership of `data` transfers to native;
/// freed here after send). Call only between ticks ownership discipline:
/// Dart must not touch the view after this call.
pub fn respondFull(conn: *Conn, data: ?[*]const u8, len: usize, close_after: bool) void {
    conn.answer = .{ .full = .{ .ptr = data, .len = len } };
    conn.close_after = close_after;
    conn.reactor.markDirty(conn);
}

/// Records a response Dart encoded into the view's scratch buffer.
pub fn respondInline(conn: *Conn, len: usize, close_after: bool) void {
    const clamped = @min(len, write_buf_cap);
    conn.answer = .{ .inline_ = .{ .len = clamped } };
    conn.close_after = close_after;
    conn.reactor.markDirty(conn);
}

var chunk_terminator: [5]u8 = "0\r\n\r\n".*;

/// Starts a streamed response: queues the full head segment (status
/// line + headers, framing already selected by Dart). `data` transfers
/// ownership (allocBytes, like respondFull). `chunked` selects HTTP
/// chunk framing for following chunks (mirrors the queue path's
/// ResponseWriter choice); `detach` switches to raw socket forwarding
/// after the head (detached-socket semantics). Duplicates ignored.
pub fn respondStart(conn: *Conn, data: ?[*]const u8, len: usize, close_after: bool, chunked: bool, detach: bool) void {
    if (conn.streaming or conn.answer != .none) return;
    conn.streaming = true;
    conn.resp_chunked = chunked;
    conn.resp_detach = detach;
    promoteDetachBytes(conn);
    conn.close_after = close_after;
    conn.stage = .writing;
    if (len == 0) {
        conn.reactor.markDirty(conn);
        return;
    }
    const ptr = data orelse {
        conn.resp_finished = true;
        conn.reactor.markDirty(conn);
        return;
    };
    conn.resp_no_body = !detach and headNoBody(conn, ptr[0..len]);
    conn.out_segs.append(conn.reactor.allocator, .{ .owned = .{ .ptr = ptr, .alloc_len = len, .len = len } }) catch {
        abi_tick.freeBytes(@constCast(ptr), len);
        conn.resp_finished = true;
        conn.close_after = true;
    };
    conn.reactor.markDirty(conn);
}

/// Queues one framed chunk (`<hex>\r\n<data>\r\n`); `data` is borrowed
/// for the call only and copied into the framed native buffer.
/// Chunks on no-body responses (HEAD/204/304/1xx) are dropped.
pub fn respondChunk(conn: *Conn, data: ?[*]const u8, len: usize) void {
    if (!conn.streaming or conn.resp_finished or len == 0) return;
    if (conn.resp_no_body and !conn.resp_detach) return;
    const ptr = data orelse return;
    const slice = ptr[0..len];
    if (conn.resp_detach or !conn.resp_chunked) {
        // Raw append: content-length bodies and detached forwarding
        // carry no chunk framing (ResponseWriter parity).
        const owned = abi_tick.allocBytes(len) orelse {
            conn.resp_finished = true;
            conn.close_after = true;
            conn.reactor.markDirty(conn);
            return;
        };
        @memcpy(owned[0..len], slice);
        conn.out_segs.append(conn.reactor.allocator, .{ .owned = .{ .ptr = owned, .alloc_len = len, .len = len } }) catch {
            abi_tick.freeBytes(owned, len);
            conn.resp_finished = true;
            conn.close_after = true;
        };
        conn.reactor.markDirty(conn);
        return;
    }
    var digits: usize = 1;
    var probe = len;
    while (probe >= 16) : (probe /= 16) digits += 1;
    const total = digits + 2 + len + 2;
    const framed = abi_tick.allocBytes(total) orelse {
        conn.resp_finished = true;
        conn.close_after = true;
        conn.reactor.markDirty(conn);
        return;
    };
    const hex = "0123456789abcdef";
    var pos = digits;
    var value = len;
    while (pos > 0) {
        pos -= 1;
        framed[pos] = hex[value % 16];
        value /= 16;
    }
    framed[digits] = '\r';
    framed[digits + 1] = '\n';
    @memcpy(framed[digits + 2 .. digits + 2 + len], slice);
    framed[total - 2] = '\r';
    framed[total - 1] = '\n';
    conn.out_segs.append(conn.reactor.allocator, .{ .owned = .{ .ptr = framed, .alloc_len = total, .len = total } }) catch {
        abi_tick.freeBytes(framed, total);
        conn.resp_finished = true;
        conn.close_after = true;
    };
    conn.reactor.markDirty(conn);
}

/// Ends a streamed response: queues the terminating chunk (unless the
/// response carries no body) and lets flush finish the exchange.
pub fn respondEnd(conn: *Conn) void {
    if (!conn.streaming or conn.resp_finished) return;
    conn.resp_finished = true;
    if (conn.resp_chunked and !conn.resp_no_body and !conn.resp_detach) {
        conn.out_segs.append(conn.reactor.allocator, .{ .scratch = .{ .ptr = chunk_terminator[0..].ptr, .len = chunk_terminator.len } }) catch {
            conn.close_after = true;
        };
    }
    conn.reactor.markDirty(conn);
}

/// Aborts the exchange: queued segments still flush, then the
/// connection closes (no chunk terminator, no keep-alive reuse).
/// Used when the Dart handler fails after response start, where a
/// graceful end would strand a client waiting on bytes that will
/// never arrive (mirrors the queued path's tracked-request close).
pub fn abortStream(conn: *Conn) void {
    conn.resp_finished = true;
    conn.close_after = true;
    conn.reactor.markDirty(conn);
}

/// Applies the recorded answer at tick start: queues the send segment,
/// applies HEAD/status body suppression, and attempts the write.
pub fn applyAnswer(reactor: *Reactor, conn: *Conn) Step {
    switch (conn.answer) {
        .none => {
            // Streaming segments appended between ticks flush here.
            if (conn.streaming) return flushStep(reactor, conn);
            return .alive;
        },
        .full => |full| {
            conn.answer = .none;
            conn.resp_finished = true;
            if (full.len == 0) {
                conn.stage = .writing;
                return flushStep(reactor, conn);
            }
            const ptr = full.ptr orelse {
                conn.stage = .closing;
                conn.close_after = true;
                return flushStep(reactor, conn);
            };
            const slice = ptr[0..full.len];
            const effective = suppressLen(conn, slice);
            conn.out_segs.append(reactor.allocator, .{ .owned = .{ .ptr = ptr, .alloc_len = full.len, .len = effective } }) catch {
                if (full.len != 0) abi_tick.freeBytes(@constCast(ptr), full.len);
                return .close;
            };
            conn.stage = .writing;
            return flushStep(reactor, conn);
        },
        .inline_ => |inline_| {
            conn.answer = .none;
            conn.resp_finished = true;
            const effective = suppressLen(conn, conn.write_buf[0..inline_.len]);
            if (effective != 0) {
                conn.out_segs.append(reactor.allocator, .{ .scratch = .{ .ptr = conn.write_buf[0..].ptr, .len = effective } }) catch return .close;
            }
            conn.stage = .writing;
            return flushStep(reactor, conn);
        },
    }
}

fn flushStep(reactor: *Reactor, conn: *Conn) Step {
    return switch (flush(reactor, conn)) {
        .alive, .finished => .alive,
        .close => .close,
    };
}

/// Whether this response must carry no body bytes: HEAD requests and
/// 1xx/204/304 statuses (parsed from the response head's status line).
fn headNoBody(conn: *Conn, head: []const u8) bool {
    if (conn.method_is_head) return true;
    if (head.len < 12 or !std.mem.startsWith(u8, head, "HTTP/")) return false;
    const status = std.fmt.parseInt(u16, head[9..12], 10) catch return false;
    return status == 204 or status == 304 or (status >= 100 and status < 200);
}

/// HEAD and 1xx/204/304 responses carry no body: truncate the segment at
/// the end of its head. Only the first segment of a response can be a
/// head; streaming responses drop chunks via resp_no_body instead.
fn suppressLen(conn: *Conn, data: []const u8) usize {
    if (!headNoBody(conn, data)) return data.len;
    if (std.mem.indexOf(u8, data, "\r\n\r\n")) |end| return end + 4;
    return data.len;
}

pub fn flush(reactor: *Reactor, conn: *Conn) FlushResult {
    if (conn.stage == .pending) return .alive;
    while (conn.out_head < conn.out_segs.items.len) {
        const seg = conn.out_segs.items[conn.out_head];
        const slice: []const u8 = switch (seg) {
            .owned => |o| o.ptr[0..o.len][conn.out_off..],
            .scratch => |s| s.ptr[0..s.len][conn.out_off..],
        };
        if (slice.len == 0) {
            finishSeg(conn);
            continue;
        }
        if (conn.connection.ssl) |ssl| {
            const result = c.SSL_write(@ptrCast(ssl), slice.ptr, @intCast(slice.len));
            if (result > 0) {
                conn.ssl_want_read = false;
                conn.out_off += @intCast(result);
                conn.last_progress_ms = waiter.nowMs();
                continue;
            }
            switch (c.SSL_get_error(@ptrCast(ssl), result)) {
                c.SSL_ERROR_WANT_READ => {
                    conn.ssl_want_read = true;
                    break;
                },
                c.SSL_ERROR_WANT_WRITE => break,
                else => return .close,
            }
        }
        const written = c.send(conn.fd, slice.ptr, slice.len, c.MSG_NOSIGNAL);
        if (written > 0) {
            conn.out_off += @intCast(written);
            conn.last_progress_ms = waiter.nowMs();
            continue;
        }
        if (written == 0) break;
        switch (std.posix.errno(@as(c_int, @intCast(written)))) {
            .AGAIN => break,
            .INTR => continue,
            else => return .close,
        }
    }
    if (conn.out_head < conn.out_segs.items.len) {
        if (!reactor.updateEvents(conn)) return .close;
        return .alive;
    }
    // Idle connection (no response in flight): finishing here would loop
    // forever between progress/flush in driveConn.
    if (conn.stage == .head) return .alive;
    if (conn.dead) return .close;
    // Streaming response still being produced: stay in writing stage
    // until respondEnd lands (segments may still append).
    if (!conn.resp_finished) return .alive;
    if (conn.resp_detach and !conn.read_closed) {
        // Half-close: FIN (or TLS close_notify) after the drained
        // segments, while detach reads continue until the peer
        // closes its side (close replies, trailing tunnel bytes).
        if (!conn.write_shutdown_done) {
            if (conn.connection.ssl) |ssl| {
                const r = c.SSL_shutdown(@ptrCast(ssl));
                if (r == 1) {
                    conn.write_shutdown_done = true;
                } else if (r < 0) {
                    switch (c.SSL_get_error(@ptrCast(ssl), r)) {
                        c.SSL_ERROR_WANT_READ, c.SSL_ERROR_WANT_WRITE => {},
                        else => {
                            conn.write_shutdown_done = true;
                        },
                    }
                }
            } else if (c.shutdown(conn.fd, c.SHUT_WR) == 0) {
                conn.write_shutdown_done = true;
            }
        }
        return .alive;
    }
    if (conn.close_after or conn.read_closed) return .close;
    if (conn.streamed and !conn.body_complete) {
        // Early response: drain the rest of the body before the next
        // pipelined request can parse.
        beginDiscard(reactor, conn);
        return .finished;
    }
    finishExchange(reactor, conn);
    return .finished;
}

fn finishSeg(conn: *Conn) void {
    const seg = conn.out_segs.items[conn.out_head];
    if (seg == .owned and seg.owned.alloc_len != 0) {
        abi_tick.freeBytes(@constCast(seg.owned.ptr), seg.owned.alloc_len);
    }
    conn.out_head += 1;
    conn.out_off = 0;
    if (conn.out_head == conn.out_segs.items.len) {
        conn.out_segs.clearRetainingCapacity();
        conn.out_head = 0;
    }
}

fn resetView(conn: *Conn) void {
    const addr = conn.view.remote_addr;
    const remote_port = conn.view.bits.remote_port;
    const local_port = conn.view.bits.local_port;
    const remote_v6 = conn.view.bits.remote_v6;
    conn.view = .{
        .bits = .{
            .method = 0,
            .version = 1,
            .remote_port = remote_port,
            .local_port = local_port,
            .keep_alive = true,
            .body_streamed = false,
            .remote_v6 = remote_v6,
        },
        .remote_addr = addr,
        .head = dummyByte(),
        .head_len = 0,
        .target_off = 0,
        .target_len = 0,
        .header_count = 0,
        .headers = dummySlot(),
        .body = null,
        .body_len = 0,
        .request_id = 0,
        .tls = conn.connection.ssl != null,
    };
    conn.slots.clearRetainingCapacity();
    conn.body_buf.clearRetainingCapacity();
}

fn settleInflight(reactor: *Reactor, conn: *Conn) void {
    if (conn.inflight_counted) {
        conn.inflight_counted = false;
        reactor.inflight -= 1;
    }
}

/// The exchange's body bytes are fully buffered (body_span valid):
/// shift pipelined bytes down and reset for the next request.
fn finishExchange(reactor: *Reactor, conn: *Conn) void {
    if (conn.dead) {
        reactor.freeDeadConn(conn);
        return;
    }
    settleInflight(reactor, conn);
    // body_span is already an absolute end offset (header_len + body).
    const consumed = conn.body_span;
    const remaining = conn.in.items.len - consumed;
    if (remaining != 0) {
        @memmove(conn.in.items[0..remaining], conn.in.items[consumed..]);
    }
    conn.in.items.len = remaining;

    resetView(conn);
    conn.scanner = .{};
    conn.header_len = 0;
    conn.body_span = 0;
    conn.content_length = 0;
    conn.chunked = false;
    conn.keep_alive = true;
    conn.method_is_head = false;
    conn.close_after = false;
    conn.search_from = 0;
    conn.head_upgrade = false;
    conn.streamed = false;
    conn.body_complete = false;
    conn.body_error = false;
    conn.delivered = 0;
    conn.decoded_total = 0;
    conn.stream_pos = 0;
    conn.chunk_left = 0;
    conn.chunk_expect_crlf = false;
    conn.chunk_done = false;
    conn.discarding = false;
    conn.parked = false;
    conn.streaming = false;
    conn.resp_finished = false;
    conn.resp_no_body = false;
    conn.resp_chunked = false;
    conn.resp_detach = false;
    conn.detach_buf.clearRetainingCapacity();
    conn.detach_pos = 0;
    conn.write_shutdown_done = false;
    conn.stage = .head;
}

/// Response completed before the streamed body arrived: settle the
/// exchange, keep the framing fields, and drain the rest (tryDiscard).
fn beginDiscard(reactor: *Reactor, conn: *Conn) void {
    settleInflight(reactor, conn);
    resetView(conn);
    conn.streamed = false;
    conn.parked = false;
    conn.streaming = false;
    conn.resp_finished = false;
    conn.resp_no_body = false;
    conn.resp_chunked = false;
    conn.resp_detach = false;
    conn.detach_buf.clearRetainingCapacity();
    conn.detach_pos = 0;
    conn.write_shutdown_done = false;
    conn.discarding = true;
    conn.last_progress_ms = waiter.nowMs();
    reactor.schedule(conn, conn.last_progress_ms + body_idle_timeout_ms);
    conn.stage = .head;
}

fn failWithError(reactor: *Reactor, conn: *Conn, err: anyerror) Flow {
    // Malformed heads answer 400 (and close) rather than closing
    // silently; other framing errors keep their status mapping.
    const status: u16 = if (err == error.InvalidRequest or err == error.InvalidRequestTarget or err == error.InvalidTransferEncoding) 400 else 500;
    respondError(reactor, conn, status);
    return .wait;
}

pub fn respondError(reactor: *Reactor, conn: *Conn, status: u16) void {
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(reactor.allocator);
    proxy_http1.appendHttpResponse(reactor.allocator, &out, status, &.{}, &.{}, false) catch return;
    const owned = out.toOwnedSlice(reactor.allocator) catch return;
    conn.out_segs.append(reactor.allocator, .{ .owned = .{ .ptr = owned.ptr, .alloc_len = owned.len, .len = owned.len } }) catch {
        reactor.allocator.free(owned);
        return;
    };
    conn.resp_finished = true;
    conn.close_after = true;
    conn.stage = .closing;
}
