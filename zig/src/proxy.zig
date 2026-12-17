const std = @import("std");
const abi = @import("abi.zig");
const event_queue = @import("event_queue.zig");
const bridge_protocol = @import("bridge_protocol.zig");
const reactor_mod = @import("reactor.zig");
const proxy_http1 = @import("proxy_http1.zig");
const proxy_http2 = @import("proxy_http2.zig");
const proxy_http3 = @import("proxy_http3.zig");
const http1 = @import("http1.zig").posix;

const c = abi.c;
const dart = @cImport({
    @cInclude("dart_api_dl.h");
});

const Mutex = @import("mutex.zig").Mutex;

const PendingResponse = struct {
    wake: ?http1.WakeSignal = null,
    frames: std.ArrayListUnmanaged([]u8) = .empty,
    bytes: usize = 0,
    request_outstanding: usize = 0,
    request_acked: usize = 0,
};

pub const ProxyServer = struct {
    /// Bounded admission for in-flight requests. Sized for large
    /// held-connection workloads (the async profile alone holds 32k
    /// connections upstream); memory stays bounded by the response byte
    /// budget and the process file-descriptor limit.
    pub const max_pending_requests: usize = 65536;
    pub const max_pending_frames: usize = 65536;

    /// Failure-injection points for unit tests (zero cost outside tests).
    const tw = @import("tripwire.zig").module(enum {
        push_response_alloc,
        wake_init,
    }, error{ OutOfMemory, WakeSignalFailed });

    allocator: std.mem.Allocator,
    queue: *event_queue.Queue,
    stopped: std.atomic.Value(bool) = .init(false),
    http_closed: std.atomic.Value(bool) = .init(false),
    detached_connections: std.ArrayList(http1.Fd) = .empty,
    next_request_id: std.atomic.Value(u64) = .init(1),
    active_connections: std.atomic.Value(u32) = .init(0),
    connections_mutex: Mutex = .{},
    connections: std.ArrayList(http1.Fd) = .empty,
    pending_mutex: Mutex = .{},
    pending: std.AutoHashMap(u64, PendingResponse),
    pending_bytes: usize = 0,
    pending_frames: usize = 0,
    response_waiters: bool = false,
    response_limit: usize = 16 * 1024 * 1024,
    stream_response_limit: usize = 256 * 1024,
    listener: http1.Listener,
    accept_thread: ?std.Thread = null,
    port: u16,
    benchmark_mode: u8 = 0,
    tls: ?http1.TlsContext = null,
    http2_enabled: bool = false,
    http3: ?*proxy_http3.Runtime(ProxyServer) = null,
    event_port: std.atomic.Value(i64) = .init(0),
    /// Server-level response wake: signaled on every empty-to-nonempty
    /// pending transition so HTTP/2/HTTP/3 workers can drain responses
    /// without a per-request eventfd.
    response_wake: ?http1.WakeSignal = null,
    /// Tick reactors registered by Dart isolates (one each). The acceptor
    /// dispatches direct-mode sockets to the least-loaded one; empty
    /// means no direct handler is listening yet.
    reactors: std.ArrayListUnmanaged(*reactor_mod.Reactor) = .empty,
    reactors_mutex: Mutex = .{},

    pub fn setEventPort(self: *ProxyServer, port: i64) void {
        self.event_port.store(port, .release);
        self.queue.setNotifier(self, if (port == 0) null else notifyDart);
    }

    fn notifyDart(context: ?*anyopaque) void {
        const self: *ProxyServer = @ptrCast(@alignCast(context.?));
        const port = self.event_port.load(.acquire);
        if (port == 0) return;
        const post = dart.Dart_PostInteger_DL orelse return;
        _ = post(port, 1);
    }

    /// Raises the soft NOFILE limit to the hard limit. Each connection
    /// costs several fds (client socket plus a wake socketpair per
    /// in-flight request), so the common soft limit of 1024 would fail
    /// requests with WakeSignalFailed/EMFILE at a few hundred concurrent
    /// connections. Raising soft->hard needs no privilege.
    fn raiseFileLimit() void {
        const current = std.posix.getrlimit(.NOFILE) catch return;
        if (current.cur >= current.max) return;
        std.posix.setrlimit(.NOFILE, .{ .cur = current.max, .max = current.max }) catch {};
    }

    pub fn create(config: *const c.ServerNativeProxyConfig, out_port: *u16) ?*ProxyServer {
        raiseFileLimit();
        const allocator = std.heap.c_allocator;
        if (config.host == null) return null;
        const host = std.mem.span(config.host);
        if (host.len == 0) return null;
        if (config.benchmark_mode > 2) return null;
        const listener = http1.listen(
            allocator,
            host,
            config.port,
            config.backlog,
            config.shared != 0,
            config.v6_only != 0,
        ) catch return null;
        var tls: ?http1.TlsContext = null;
        if (config.tls_cert_path != null or config.tls_key_path != null) {
            if (config.tls_cert_path == null or config.tls_key_path == null) {
                var owned_listener = listener;
                owned_listener.close();
                return null;
            }
            tls = http1.TlsContext.initWithPassword(std.mem.span(config.tls_cert_path), std.mem.span(config.tls_key_path), config.http2 != 0, if (config.tls_cert_password) |password| std.mem.span(password) else null) catch {
                var owned_listener = listener;
                owned_listener.close();
                return null;
            };
        }
        const queue = allocator.create(event_queue.Queue) catch {
            var owned_listener = listener;
            owned_listener.close();
            if (tls) |*context| context.deinit();
            return null;
        };
        queue.* = event_queue.Queue.init(allocator, event_queue.max_queue_slots) catch {
            allocator.destroy(queue);
            if (tls) |*context| context.deinit();
            return null;
        };

        const server = allocator.create(ProxyServer) catch {
            queue.deinit();
            allocator.destroy(queue);
            var owned_listener = listener;
            owned_listener.close();
            if (tls) |*context| context.deinit();
            return null;
        };
        server.* = .{
            .allocator = allocator,
            .queue = queue,
            .pending = std.AutoHashMap(u64, PendingResponse).init(allocator),
            .listener = listener,
            .port = listener.port,
            .benchmark_mode = config.benchmark_mode,
            .tls = tls,
            .http2_enabled = config.http2 != 0,
        };
        server.response_wake = http1.WakeSignal.init() catch {
            server.stop();
            return null;
        };
        if (config.http3 != 0 and tls != null) {
            server.http3 = proxy_http3.Runtime(ProxyServer).create(server, std.mem.span(config.tls_cert_path), std.mem.span(config.tls_key_path), if (config.tls_cert_password) |password| std.mem.span(password) else null, config.shared != 0) catch {
                server.stop();
                return null;
            };
            server.http3.?.start() catch {
                server.stop();
                return null;
            };
        }
        server.accept_thread = std.Thread.spawn(.{}, acceptLoop, .{server}) catch {
            server.stop();
            return null;
        };
        out_port.* = listener.port;
        return server;
    }

    pub fn detachConnection(self: *ProxyServer, fd: http1.Fd) !void {
        self.connections_mutex.lock();
        defer self.connections_mutex.unlock();
        try self.detached_connections.append(self.allocator, fd);
    }

    pub fn closeHttp(self: *ProxyServer) void {
        if (self.http_closed.swap(true, .acq_rel)) return;
        self.listener.close();
        if (self.accept_thread) |thread| {
            thread.join();
            self.accept_thread = null;
        }
        self.connections_mutex.lock();
        defer self.connections_mutex.unlock();
        for (self.connections.items) |fd| {
            if (std.mem.indexOfScalar(http1.Fd, self.detached_connections.items, fd) != null) continue;
            // Reactor-owned detached forwarding survives closeHttp:
            // its fd stays open until forwarding ends (the reactor
            // closes it via the normal finish path).
            if (self.reactorOwnsDetachedFd(fd)) continue;
            http1.shutdownBoth(fd);
        }
        if (self.http3) |runtime| runtime.beginShutdown();
    }

    pub fn stop(self: *ProxyServer) void {
        if (self.stopped.swap(true, .acq_rel)) return;
        // Wake producers blocked in pushWait so they can observe `stopped`
        // and release their connections before the drain below deinit()s
        // the queue.
        self.queue.wakeProducers();
        self.listener.close();
        self.connections_mutex.lock();
        for (self.connections.items) |fd| http1.shutdownBoth(fd);
        self.connections_mutex.unlock();
        if (self.accept_thread) |thread| {
            thread.join();
            self.accept_thread = null;
        }
        self.teardownWake();
        while (self.active_connections.load(.acquire) != 0) {
            std.atomic.spinLoopHint();
        }
        self.connections.deinit(self.allocator);
        self.detached_connections.deinit(self.allocator);
        if (self.http3) |runtime| runtime.deinit();
        self.queue.deinit();
        self.allocator.destroy(self.queue);
        self.pending_mutex.lock();
        var pending_it = self.pending.valueIterator();
        while (pending_it.next()) |response| {
            for (response.frames.items) |frame| self.allocator.free(frame);
            response.frames.deinit(self.allocator);
            if (response.wake) |*wake| wake.close();
        }
        self.pending.deinit();
        self.pending_mutex.unlock();
        self.pending_mutex.deinit();
        self.connections_mutex.deinit();
        if (self.tls) |*context| context.deinit();
        self.allocator.destroy(self);
    }

    fn teardownWake(self: *ProxyServer) void {
        self.stopped.store(true, .release);
        if (self.response_wake) |*wake| {
            wake.close();
            self.response_wake = null;
        }
    }

    /// The mutex protects both registration and shutdown from descriptor reuse.
    pub fn trackConnection(self: *ProxyServer, fd: http1.Fd) bool {
        self.connections_mutex.lock();
        defer self.connections_mutex.unlock();
        if (self.stopped.load(.acquire) or self.http_closed.load(.acquire)) return false;
        self.connections.append(self.allocator, fd) catch return false;
        return true;
    }

    pub fn closeConnection(self: *ProxyServer, connection: *http1.Connection) void {
        self.connections_mutex.lock();
        if (std.mem.indexOfScalar(http1.Fd, self.detached_connections.items, connection.fd)) |i| {
            _ = self.detached_connections.swapRemove(i);
        }
        for (self.connections.items, 0..) |fd, i| {
            if (fd == connection.fd) {
                _ = self.connections.swapRemove(i);
                break;
            }
        }
        self.connections_mutex.unlock();
        // Removed descriptors are still owned here and cannot be reused until
        // close. A stop racing removal must also unblock TLS shutdown writes.
        if (self.stopped.load(.acquire)) http1.shutdownBoth(connection.fd);
        connection.close();
    }

    pub fn poll(self: *ProxyServer, timeout_ms: u32, out_request_id: *u64, out_payload: *?[*]u8, out_payload_len: *u64) bool {
        var waited: u32 = 0;
        while (!self.stopped.load(.acquire)) {
            if (self.queue.pop()) |event| {
                out_request_id.* = @bitCast(event.request_id);
                out_payload.* = event.payload.ptr;
                out_payload_len.* = @intCast(event.payload.len);
                return true;
            }
            if (timeout_ms == 0 or waited >= timeout_ms) return false;
            std.atomic.spinLoopHint();
            waited += 1;
        }
        return false;
    }

    fn acceptLoop(self: *ProxyServer) void {
        while (!self.stopped.load(.acquire) and !self.http_closed.load(.acquire)) {
            var connection = http1.accept(self.listener.fd) catch {
                if (self.stopped.load(.acquire) or self.http_closed.load(.acquire)) break;
                continue;
            };
            if (!self.trackConnection(connection.fd)) {
                connection.close();
                break;
            }
            _ = self.active_connections.fetchAdd(1, .acq_rel);
            // Routing by feature: benchmark mode without a reactor
            // gets a dedicated static-response thread; TLS
            // connections get a short handshake thread that then
            // submits to a tick reactor (or serves HTTP/2 when ALPN
            // negotiated h2); plaintext connections go straight to
            // a reactor. A missing reactor outside benchmark mode
            // is a configuration error, not a reason to fall back
            // to thread serving.
            if (self.benchmark_mode != 0 and !self.hasReactors()) {
                const thread = std.Thread.spawn(.{}, benchmarkConnectionLoop, .{ self, connection }) catch {
                    self.closeConnection(&connection);
                    _ = self.active_connections.fetchSub(1, .acq_rel);
                    continue;
                };
                thread.detach();
                continue;
            }
            if (self.tls != null) {
                const thread = std.Thread.spawn(.{}, tlsHandshakeLoop, .{ self, connection }) catch {
                    self.closeConnection(&connection);
                    _ = self.active_connections.fetchSub(1, .acq_rel);
                    continue;
                };
                thread.detach();
                continue;
            }
            if (self.dispatchToReactor(connection)) continue;
            self.closeConnection(&connection);
            _ = self.active_connections.fetchSub(1, .acq_rel);
        }
    }

    /// TLS handshake for one connection, off the acceptor
    /// and reactor threads. On success the connection transfers to a
    /// tick reactor (HTTP/1.1 ALPN) or stays here serving HTTP/2
    /// (ALPN h2). Owns the connection and count until transfer.
    fn tlsHandshakeLoop(self: *ProxyServer, connection_in: http1.Connection) void {
        var owned_connection = connection_in;
        var transferred = false;
        defer if (!transferred) {
            self.closeConnection(&owned_connection);
            _ = self.active_connections.fetchSub(1, .acq_rel);
        };
        if (self.tls) |*context| {
            owned_connection.acceptTls(context) catch return;
        }
        if (self.http2_enabled and owned_connection.isH2()) {
            proxy_http2.serve(self.allocator, self, &owned_connection, &.{}) catch {};
            return;
        }
        transferred = self.dispatchToReactor(owned_connection);
    }

    /// Benchmark-mode serving loop (one thread per connection). Takes
    /// ownership of the connection and the active_connections count.
    fn benchmarkConnectionLoop(self: *ProxyServer, connection_in: http1.Connection) void {
        var owned_connection = connection_in;
        var input: std.ArrayList(u8) = .empty;
        defer {
            self.closeConnection(&owned_connection);
            _ = self.active_connections.fetchSub(1, .acq_rel);
        }
        defer input.deinit(self.allocator);

        if (self.tls) |*context| {
            owned_connection.acceptTls(context) catch return;
        }
        while (!self.stopped.load(.acquire)) {
            owned_connection.response_started = false;
            const keep_alive = proxy_http1.serveBenchmarkConnection(self.allocator, self, &owned_connection, &input) catch |err| {
                if (!owned_connection.response_started and err != error.InvalidRequest) {
                    http1.sendAllConnection(&owned_connection, "HTTP/1.1 400 Bad Request\r\ncontent-length: 0\r\nconnection: close\r\n\r\n") catch {};
                }
                break;
            };
            if (!keep_alive) break;
        }
    }

    /// HTTP/2 serving for one reactor-handed-off connection with its
    /// buffered preface bytes. Owns the connection, the input buffer,
    /// and the active_connections count.
    fn http2ConnectionLoop(self: *ProxyServer, connection_in: http1.Connection, input_owned: std.ArrayList(u8)) void {
        var owned_connection = connection_in;
        var input = input_owned;
        defer {
            self.closeConnection(&owned_connection);
            _ = self.active_connections.fetchSub(1, .acq_rel);
        }
        defer input.deinit(self.allocator);
        proxy_http2.serve(self.allocator, self, &owned_connection, input.items) catch {};
    }

    fn hasReactors(self: *ProxyServer) bool {
        self.reactors_mutex.lock();
        defer self.reactors_mutex.unlock();
        return self.reactors.items.len != 0;
    }

    /// Registers a reactor for acceptor dispatch. Called from Dart's
    /// isolate thread when the isolate starts ticking.
    pub fn registerReactor(self: *ProxyServer, reactor: *reactor_mod.Reactor) void {
        self.reactors_mutex.lock();
        defer self.reactors_mutex.unlock();
        self.reactors.append(self.allocator, reactor) catch {};
    }

    /// Removes a reactor from dispatch; called before destroy so no new
    /// sockets arrive after the last tick.
    pub fn unregisterReactor(self: *ProxyServer, reactor: *reactor_mod.Reactor) void {
        self.reactors_mutex.lock();
        defer self.reactors_mutex.unlock();
        for (self.reactors.items, 0..) |candidate, i| {
            if (candidate == reactor) {
                _ = self.reactors.swapRemove(i);
                return;
            }
        }
    }

    /// Whether any registered reactor owns [fd] as an actively
    /// detached-forwarding connection (excluded from closeHttp).
    fn reactorOwnsDetachedFd(self: *ProxyServer, fd: http1.Fd) bool {
        self.reactors_mutex.lock();
        defer self.reactors_mutex.unlock();
        for (self.reactors.items) |reactor| {
            if (reactor.ownsDetachedFd(fd)) return true;
        }
        return false;
    }

    /// Hands a freshly accepted socket to the least-loaded reactor.
    /// Returns false when no reactor is registered or all reject.
    fn dispatchToReactor(self: *ProxyServer, connection: http1.Connection) bool {
        self.reactors_mutex.lock();
        defer self.reactors_mutex.unlock();
        var best: ?*reactor_mod.Reactor = null;
        var best_load: u32 = std.math.maxInt(u32);
        for (self.reactors.items) |reactor| {
            const load = reactor.connections.load(.monotonic);
            if (load < best_load) {
                best_load = load;
                best = reactor;
            }
        }
        const reactor = best orelse return false;
        return reactor.submit(connection);
    }

    /// Spawns an HTTP/2 serving thread for a reactor-handed-off
    /// connection. On success the thread owns `connection`, `input`,
    /// and the active_connections count; on failure the caller still
    /// owns all three.
    pub fn spawnHttp2Connection(self: *ProxyServer, connection: http1.Connection, input: std.ArrayList(u8)) bool {
        const thread = std.Thread.spawn(.{}, http2ConnectionLoop, .{ self, connection, input }) catch return false;
        thread.detach();
        return true;
    }

    pub fn registerRequest(self: *ProxyServer, request_id: u64) bool {
        self.pending_mutex.lock();
        defer self.pending_mutex.unlock();
        if (self.pending.count() >= max_pending_requests or self.pending.contains(request_id)) return false;
        self.pending.put(request_id, .{}) catch return false;
        return true;
    }

    pub const PushResult = enum(u8) { closed = 0, accepted = 1, full = 2 };

    pub fn pushResponse(self: *ProxyServer, request_id: u64, payload: [*]const u8, payload_len: u64) bool {
        return self.tryPushResponse(request_id, payload, payload_len) == .accepted;
    }

    pub fn tryPushResponse(self: *ProxyServer, request_id: u64, payload: [*]const u8, payload_len: u64) PushResult {
        if (self.stopped.load(.acquire) or payload_len > 4 * 1024 * 1024 + 65536) return .closed;
        const length: usize = @intCast(payload_len);
        self.pending_mutex.lock();
        defer self.pending_mutex.unlock();
        const response = self.pending.getPtr(request_id) orelse return .closed;
        if (length > self.response_limit) return .closed;
        // A finite frame larger than the streaming watermark can occupy
        // an otherwise empty stream queue, within the server-wide byte budget.
        if (length > self.response_limit - self.pending_bytes or
            (response.bytes != 0 and length > self.stream_response_limit -| response.bytes) or
            response.frames.items.len >= 256 or self.pending_frames >= max_pending_frames)
        {
            self.response_waiters = true;
            return .full;
        }
        tw.check(.push_response_alloc) catch return .closed;
        const copy = self.allocator.dupe(u8, payload[0..length]) catch return .closed;
        // Signal only on the empty->nonempty transition: the worker drains
        // every queued frame per wakeup (and also polls on a timeout), so
        // per-frame signaling is redundant socketpair syscalls.
        const was_empty = response.frames.items.len == 0;
        response.frames.append(self.allocator, copy) catch {
            self.allocator.free(copy);
            return .closed;
        };
        response.bytes += length;
        self.pending_bytes += length;
        self.pending_frames += 1;
        if (was_empty) {
            if (response.wake) |*wake| wake.signal();
            if (self.response_wake) |*wake| wake.signal();
        }
        return .accepted;
    }

    pub fn enableResponseWake(self: *ProxyServer, request_id: u64) !http1.Fd {
        self.pending_mutex.lock();
        defer self.pending_mutex.unlock();
        const response = self.pending.getPtr(request_id) orelse return error.RequestClosed;
        if (response.wake == null) {
            try tw.check(.wake_init);
            response.wake = try http1.WakeSignal.init();
        }
        return response.wake.?.reader;
    }

    fn wakeResponseProducers(self: *ProxyServer) void {
        if (!self.response_waiters) return;
        self.response_waiters = false;
        notifyDart(self);
    }

    pub fn reserveRequestBytes(self: *ProxyServer, request_id: u64, count: usize) bool {
        self.pending_mutex.lock();
        defer self.pending_mutex.unlock();
        const request = self.pending.getPtr(request_id) orelse return false;
        if (count > 65536 -| request.request_outstanding) return false;
        request.request_outstanding += count;
        return true;
    }

    pub fn refundRequestBytes(self: *ProxyServer, request_id: u64, count: usize) void {
        self.pending_mutex.lock();
        defer self.pending_mutex.unlock();
        if (self.pending.getPtr(request_id)) |request| request.request_outstanding -= count;
    }

    pub fn consumeRequestBytes(self: *ProxyServer, request_id: u64, count: usize) void {
        self.pending_mutex.lock();
        defer self.pending_mutex.unlock();
        if (self.pending.getPtr(request_id)) |request| {
            const consumed = @min(count, request.request_outstanding);
            request.request_outstanding -= consumed;
            request.request_acked += consumed;
        }
    }

    pub fn takeRequestCredit(self: *ProxyServer, request_id: u64) usize {
        self.pending_mutex.lock();
        defer self.pending_mutex.unlock();
        const request = self.pending.getPtr(request_id) orelse return 0;
        const count = request.request_acked;
        request.request_acked = 0;
        return count;
    }

    // The connection owns pending state until discardRequest, including after
    // response_end when an upgraded connection continues exchanging tunnel frames.
    pub fn takeResponse(self: *ProxyServer, request_id: u64) ?[]u8 {
        self.pending_mutex.lock();
        defer self.pending_mutex.unlock();
        const response = self.pending.getPtr(request_id) orelse return null;
        if (response.frames.items.len != 0) {
            const frame = response.frames.orderedRemove(0);
            response.bytes -= frame.len;
            self.pending_bytes -= frame.len;
            self.pending_frames -= 1;
            self.wakeResponseProducers();
            return frame;
        }
        return null;
    }

    pub fn discardRequest(self: *ProxyServer, request_id: u64) void {
        self.pending_mutex.lock();
        defer self.pending_mutex.unlock();
        if (self.pending.fetchRemove(request_id)) |entry| {
            var response = entry.value;
            self.pending_bytes -= response.bytes;
            self.pending_frames -= response.frames.items.len;
            self.wakeResponseProducers();
            for (response.frames.items) |frame| self.allocator.free(frame);
            response.frames.deinit(self.allocator);
            if (response.wake) |*wake| wake.close();
        }
    }
};

pub fn asHandle(server: *ProxyServer) *anyopaque {
    return @ptrCast(server);
}

pub fn fromHandle(handle: *anyopaque) *ProxyServer {
    return @ptrCast(@alignCast(handle));
}

pub fn freePolledPayload(payload: ?[*]u8, payload_len: u64) void {
    const ptr = payload orelse return;
    if (payload_len == 0) return;
    std.heap.c_allocator.free(ptr[0..@intCast(payload_len)]);
}

test "proxy lifecycle allocates and stops an opaque handle" {
    const host = "127.0.0.1";
    var config: c.ServerNativeProxyConfig = std.mem.zeroes(c.ServerNativeProxyConfig);
    config.host = @ptrCast(host.ptr);
    var port: u16 = 0;
    const server = ProxyServer.create(&config, &port) orelse return error.OutOfMemory;
    try std.testing.expect(port > 0);
    try std.testing.expect(server.registerRequest(7));
    const response = [_]u8{ 1, 2 };
    try std.testing.expect(server.pushResponse(7, &response, response.len));
    try std.testing.expect(!server.pushResponse(8, &response, response.len));
    server.discardRequest(7);
    server.stop();
}

test "response end retains tunnel request until explicit discard" {
    var config = std.mem.zeroes(c.ServerNativeProxyConfig);
    config.host = "127.0.0.1";
    var port: u16 = 0;
    const server = ProxyServer.create(&config, &port) orelse return error.OutOfMemory;
    defer server.stop();
    try std.testing.expect(server.registerRequest(42));
    const end = [_]u8{ bridge_protocol.protocol_version, @intFromEnum(bridge_protocol.FrameType.response_end) };
    try std.testing.expect(server.pushResponse(42, &end, end.len));
    const received = server.takeResponse(42).?;
    server.allocator.free(received);
    // Polling an empty queue must not discard the upgraded connection.
    try std.testing.expectEqual(null, server.takeResponse(42));
    var chunk: [10]u8 = undefined;
    _ = try bridge_protocol.encodeChunk(.tunnel_chunk, "echo", &chunk);
    try std.testing.expect(server.pushResponse(42, &chunk, chunk.len));
    const echoed = server.takeResponse(42).?;
    defer server.allocator.free(echoed);
    try std.testing.expectEqualSlices(u8, &chunk, echoed);
    server.discardRequest(42);
    try std.testing.expect(!server.pushResponse(42, &chunk, chunk.len));
}

test "response budgets reject before copying and release on dequeue and cancellation" {
    var config = std.mem.zeroes(c.ServerNativeProxyConfig);
    config.host = "127.0.0.1";
    var port: u16 = 0;
    const server = ProxyServer.create(&config, &port) orelse return error.OutOfMemory;
    defer server.stop();
    server.response_limit = 10;
    server.stream_response_limit = 6;
    try std.testing.expect(server.registerRequest(1));
    try std.testing.expect(server.registerRequest(2));
    try std.testing.expect(!server.registerRequest(1));
    try std.testing.expectEqual(ProxyServer.PushResult.accepted, server.tryPushResponse(1, "12345678", 8));
    try std.testing.expectEqual(ProxyServer.PushResult.full, server.tryPushResponse(1, "x", 1));
    try std.testing.expectEqual(ProxyServer.PushResult.accepted, server.tryPushResponse(2, "ab", 2));
    try std.testing.expectEqual(ProxyServer.PushResult.full, server.tryPushResponse(2, "c", 1));
    try std.testing.expectEqual(@as(usize, 10), server.pending_bytes);
    const first = server.takeResponse(1).?;
    defer server.allocator.free(first);
    try std.testing.expectEqualStrings("12345678", first);
    try std.testing.expectEqual(@as(usize, 2), server.pending_bytes);
    try std.testing.expectEqual(ProxyServer.PushResult.accepted, server.tryPushResponse(2, "cdef", 4));
    server.discardRequest(2);
    try std.testing.expectEqual(@as(usize, 0), server.pending_bytes);
    try std.testing.expectEqual(@as(usize, 0), server.pending_frames);
    try std.testing.expectEqual(ProxyServer.PushResult.closed, server.tryPushResponse(2, "x", 1));
    try std.testing.expectEqual(ProxyServer.PushResult.closed, server.tryPushResponse(1, "12345678901", 11));
}

test "empty response frames are bounded by slot count" {
    var config = std.mem.zeroes(c.ServerNativeProxyConfig);
    config.host = "127.0.0.1";
    var port: u16 = 0;
    const server = ProxyServer.create(&config, &port) orelse return error.OutOfMemory;
    defer server.stop();
    try std.testing.expect(server.registerRequest(1));
    for (0..256) |_| try std.testing.expect(server.pushResponse(1, "", 0));
    try std.testing.expectEqual(ProxyServer.PushResult.full, server.tryPushResponse(1, "", 0));
    server.discardRequest(1);
    try std.testing.expectEqual(@as(usize, 0), server.pending_frames);
}

test "tripwire: push response alloc failure rejects without queueing" {
    var config = std.mem.zeroes(c.ServerNativeProxyConfig);
    config.host = "127.0.0.1";
    var port: u16 = 0;
    const server = ProxyServer.create(&config, &port) orelse return error.OutOfMemory;
    defer server.stop();
    try std.testing.expect(server.registerRequest(3));
    defer server.discardRequest(3);

    ProxyServer.tw.errorAlways(.push_response_alloc, error.OutOfMemory);
    try std.testing.expect(!server.pushResponse(3, "frame", 5));
    try ProxyServer.tw.end(.reset);

    // Nothing was queued, accounting is untouched, and the path works
    // again once the tripwire is reset.
    try std.testing.expectEqual(@as(usize, 0), server.pending_bytes);
    try std.testing.expectEqual(@as(usize, 0), server.pending_frames);
    try std.testing.expect(server.pushResponse(3, "frame", 5));
    const frame = server.takeResponse(3).?;
    defer server.allocator.free(frame);
    try std.testing.expectEqualStrings("frame", frame);
}

test "tripwire: wake init failure leaves request retryable" {
    var config = std.mem.zeroes(c.ServerNativeProxyConfig);
    config.host = "127.0.0.1";
    var port: u16 = 0;
    const server = ProxyServer.create(&config, &port) orelse return error.OutOfMemory;
    defer server.stop();
    try std.testing.expect(server.registerRequest(4));
    defer server.discardRequest(4);

    ProxyServer.tw.errorAlways(.wake_init, error.WakeSignalFailed);
    try std.testing.expectError(
        error.WakeSignalFailed,
        server.enableResponseWake(4),
    );
    try ProxyServer.tw.end(.reset);

    const fd = try server.enableResponseWake(4);
    try std.testing.expect(fd >= 0);
}

test "upload credit follows consumption and survives queue reservation rollback" {
    var config = std.mem.zeroes(c.ServerNativeProxyConfig);
    config.host = "127.0.0.1";
    var port: u16 = 0;
    const server = ProxyServer.create(&config, &port) orelse return error.OutOfMemory;
    defer server.stop();
    try std.testing.expect(server.registerRequest(1));
    try std.testing.expect(server.reserveRequestBytes(1, 65536));
    try std.testing.expect(!server.reserveRequestBytes(1, 1));
    try std.testing.expectEqual(@as(usize, 0), server.takeRequestCredit(1));
    server.consumeRequestBytes(1, 16384);
    try std.testing.expectEqual(@as(usize, 16384), server.takeRequestCredit(1));
    try std.testing.expectEqual(@as(usize, 0), server.takeRequestCredit(1));
    try std.testing.expect(server.reserveRequestBytes(1, 16384));
    server.refundRequestBytes(1, 16384);
    try std.testing.expect(server.reserveRequestBytes(1, 16384));
    try std.testing.expect(!server.reserveRequestBytes(1, 1));
    server.discardRequest(1);
    server.consumeRequestBytes(1, 65536);
    try std.testing.expectEqual(@as(usize, 0), server.takeRequestCredit(1));
}

test "proxy rejects invalid configuration without modifying the output port" {
    var config = std.mem.zeroes(c.ServerNativeProxyConfig);
    var port: u16 = 42;
    try std.testing.expect(ProxyServer.create(&config, &port) == null);
    config.host = "";
    try std.testing.expect(ProxyServer.create(&config, &port) == null);
    config.host = "127.0.0.1";
    config.benchmark_mode = 3;
    try std.testing.expect(ProxyServer.create(&config, &port) == null);
    config.benchmark_mode = 0;
    config.tls_cert_path = "missing";
    try std.testing.expect(ProxyServer.create(&config, &port) == null);
    config.tls_cert_path = null;
    config.tls_key_path = "missing";
    try std.testing.expect(ProxyServer.create(&config, &port) == null);
    try std.testing.expectEqual(@as(u16, 42), port);
}

test "proxy request admission limit recovers after cancellation and preserves peer queues" {
    var config = std.mem.zeroes(c.ServerNativeProxyConfig);
    config.host = "127.0.0.1";
    var port: u16 = 0;
    const server = ProxyServer.create(&config, &port) orelse return error.StartFailed;
    defer server.stop();
    for (0..ProxyServer.max_pending_requests) |id| try std.testing.expect(server.registerRequest(@intCast(id)));
    try std.testing.expect(!server.registerRequest(ProxyServer.max_pending_requests));
    try std.testing.expect(server.pushResponse(1, "peer", 4));
    server.discardRequest(0);
    server.discardRequest(0);
    try std.testing.expect(server.registerRequest(ProxyServer.max_pending_requests));
    try std.testing.expect(!server.registerRequest(ProxyServer.max_pending_requests + 1));
    const frame = server.takeResponse(1).?;
    defer server.allocator.free(frame);
    try std.testing.expectEqualStrings("peer", frame);
    try std.testing.expectEqual(@as(usize, 0), server.pending_bytes);
}

test "proxy response copies input and upload consumption clamps duplicate credit" {
    var config = std.mem.zeroes(c.ServerNativeProxyConfig);
    config.host = "127.0.0.1";
    var port: u16 = 0;
    const server = ProxyServer.create(&config, &port) orelse return error.StartFailed;
    defer server.stop();
    try std.testing.expect(server.registerRequest(1));
    var input = [_]u8{ 0, 255, 42 };
    try std.testing.expect(server.pushResponse(1, &input, input.len));
    @memset(&input, 0);
    const frame = server.takeResponse(1).?;
    defer server.allocator.free(frame);
    try std.testing.expectEqualSlices(u8, &.{ 0, 255, 42 }, frame);
    try std.testing.expect(server.reserveRequestBytes(1, 123));
    server.consumeRequestBytes(1, 999);
    server.consumeRequestBytes(1, 999);
    try std.testing.expectEqual(@as(usize, 123), server.takeRequestCredit(1));
    try std.testing.expectEqual(@as(usize, 0), server.takeRequestCredit(1));
    try std.testing.expect(server.reserveRequestBytes(1, 65536));
}

test "proxy stop interrupts registered sockets without stealing worker close ownership" {
    const socket = @cImport({
        @cInclude("sys/socket.h");
    });
    var fds: [2]c_int = undefined;
    if (socket.socketpair(socket.AF_UNIX, socket.SOCK_STREAM, 0, &fds) != 0) return error.SocketPairFailed;
    var worker_connection: http1.Connection = .{ .fd = fds[0] };
    defer worker_connection.close();
    var peer: http1.Connection = .{ .fd = fds[1] };
    defer peer.close();
    var config = std.mem.zeroes(c.ServerNativeProxyConfig);
    config.host = "127.0.0.1";
    var port: u16 = 0;
    const server = ProxyServer.create(&config, &port) orelse return error.StartFailed;
    const registered = server.trackConnection(worker_connection.fd);
    server.stop();
    try std.testing.expect(registered);
    var buffer: [1]u8 = undefined;
    try std.testing.expectEqual(@as(?usize, 0), try http1.receiveTimeout(peer.fd, &buffer, 1000));
    // Stop shut down the descriptor, but only the worker closes it.
    try std.testing.expect(worker_connection.fd >= 0);
}

test "direct tunnel responses wake their own request poller" {
    var config = std.mem.zeroes(c.ServerNativeProxyConfig);
    config.host = "127.0.0.1";
    var port: u16 = 0;
    const server = ProxyServer.create(&config, &port) orelse return error.StartFailed;
    defer server.stop();
    try std.testing.expect(server.registerRequest(1));
    try std.testing.expect(server.registerRequest(2));
    const first = try server.enableResponseWake(1);
    const second = try server.enableResponseWake(2);
    try std.testing.expectEqual(first, try server.enableResponseWake(1));
    var pollfds = [_]std.posix.pollfd{
        .{ .fd = first, .events = std.posix.POLL.IN, .revents = 0 },
        .{ .fd = second, .events = std.posix.POLL.IN, .revents = 0 },
    };
    const frame = [_]u8{ 1, 10 };
    try std.testing.expect(server.pushResponse(2, &frame, frame.len));
    try std.testing.expectEqual(@as(usize, 1), try std.posix.poll(&pollfds, 0));
    try std.testing.expectEqual(@as(i16, 0), pollfds[0].revents);
    try std.testing.expect(pollfds[1].revents & std.posix.POLL.IN != 0);
    http1.WakeSignal.drain(second);
    server.discardRequest(2);
    try std.testing.expectError(error.RequestClosed, server.enableResponseWake(2));
    server.discardRequest(1);
}
