//! One reactor per Dart isolate, ticked synchronously on the isolate
//! thread (adapted from relic_native's state-machine core bound: same
//! ownership contract, no coroutines, no zio dependency).
//!
//! The acceptor thread only accepts and dispatches sockets here over an
//! intrusive MPSC queue. Everything else — epoll, parsing, writes —
//! happens inside tick() on the thread Dart calls it from. Dart touches
//! ExchangeViews only between ticks; respond* records an answer and the
//! next tick applies it. No locks on the request path: the only shared
//! mutable state is the MPSC queue, the atomic counters, and the waiter.

const std = @import("std");
const abi_tick = @import("abi_tick.zig");
const conn_mod = @import("conn.zig");
const Conn = conn_mod.Conn;
const http1 = @import("http1.zig").posix;
const mpsc = @import("mpsc.zig");
const ProxyServer = @import("proxy.zig").ProxyServer;
const waiter_mod = @import("waiter.zig");
const Waiter = waiter_mod.Waiter;

const c = @cImport({
    @cInclude("sys/epoll.h");
    @cInclude("sys/socket.h");
    @cInclude("unistd.h");
    @cInclude("openssl/ssl.h");
});

/// Max unread streamed-body bytes buffered per connection before the
/// socket pauses (credit backpressure); rechecked on a short deadline.
const stream_buffer_cap: usize = 256 * 1024;

const ep_in: u32 = @intCast(c.EPOLLIN);
const ep_out: u32 = @intCast(c.EPOLLOUT);
const ep_err: u32 = @intCast(c.EPOLLERR);

/// A socket in flight from the acceptor thread to this reactor.
pub const Incoming = struct {
    node: mpsc.Node = .{},
    connection: http1.Connection,
};

const Deadline = struct {
    at: i64,
    slot: u32,
    gen: u32,

    fn order(_: void, a: Deadline, b: Deadline) std.math.Order {
        return std.math.order(a.at, b.at);
    }
};

var wake_tag: u8 = 0;

pub const Reactor = struct {
    server: *ProxyServer,
    allocator: std.mem.Allocator,
    epoll_fd: c_int,
    wake: http1.WakeSignal,
    waiter: Waiter = .{},
    dart_port: i64,
    incoming: mpsc.Mpsc = undefined,
    ready_head: ?*Conn = null,
    ready_tail: ?*Conn = null,
    dirty_head: ?*Conn = null,
    dirty_tail: ?*Conn = null,
    inflight: usize = 0,
    conns: std.ArrayListUnmanaged(?*Conn) = .empty,
    gens: std.ArrayListUnmanaged(u32) = .empty,
    free_slots: std.ArrayListUnmanaged(u32) = .empty,
    deadlines: std.PriorityQueue(Deadline, void, Deadline.order) = undefined,
    connections: std.atomic.Value(u32) = .init(0),
    accepting: std.atomic.Value(bool) = .init(true),
    next_request: std.atomic.Value(u64) = .init(1),

    pub fn create(server: *ProxyServer, dart_port: i64) !*Reactor {
        const allocator = server.allocator;
        const reactor = try allocator.create(Reactor);
        errdefer allocator.destroy(reactor);
        const epoll_fd = c.epoll_create(128);
        if (epoll_fd < 0) return error.EpollCreateFailed;
        errdefer _ = c.close(epoll_fd);
        var wake = try http1.WakeSignal.init();
        errdefer wake.close();
        var ev: c.epoll_event = undefined;
        ev.events = ep_in;
        ev.data.ptr = @ptrCast(&wake_tag);
        if (c.epoll_ctl(epoll_fd, c.EPOLL_CTL_ADD, wake.reader, &ev) != 0) return error.EpollCtlFailed;
        reactor.* = .{
            .server = server,
            .allocator = allocator,
            .epoll_fd = epoll_fd,
            .wake = wake,
            .dart_port = dart_port,
        };
        reactor.incoming.init();
        reactor.deadlines = std.PriorityQueue(Deadline, void, Deadline.order).initContext({});
        try reactor.waiter.start(epoll_fd, dart_port);
        errdefer reactor.waiter.stop();
        return reactor;
    }

    /// Tears the reactor down. The caller guarantees no tick is running
    /// concurrently (Dart stops ticking before destroy; server stop joins
    /// the acceptor first and destroys reactors before queue teardown).
    pub fn destroy(self: *Reactor) void {
        self.accepting.store(false, .release);
        self.waiter.stop();
        // unregisterReactor runs before destroy, so no producer can submit
        // after this drain starts and the queue is stable. Submitted sockets
        // have already incremented both counters even though they have not
        // acquired a connection slot yet.
        while (self.incoming.pop()) |node| {
            const incoming: *Incoming = @fieldParentPtr("node", node);
            self.server.closeConnection(&incoming.connection);
            _ = self.server.active_connections.fetchSub(1, .acq_rel);
            _ = self.connections.fetchSub(1, .monotonic);
            self.allocator.destroy(incoming);
        }
        var i: usize = 0;
        while (i < self.conns.items.len) : (i += 1) {
            if (self.conns.items[i]) |conn| self.closeConnMode(conn, true);
        }
        self.conns.deinit(self.allocator);
        self.gens.deinit(self.allocator);
        self.free_slots.deinit(self.allocator);
        self.deadlines.deinit(self.allocator);
        self.wake.close();
        _ = c.close(self.epoll_fd);
        self.allocator.destroy(self);
    }

    pub fn wakeReactor(self: *Reactor) void {
        self.wake.signal();
    }

    /// Acceptor-side handoff. Safe from any thread; the socket is owned
    /// (and counted) by this reactor once admitted on the next tick.
    pub fn submit(self: *Reactor, connection: http1.Connection) bool {
        const incoming = self.allocator.create(Incoming) catch return false;
        incoming.* = .{ .connection = connection };
        _ = self.connections.fetchAdd(1, .monotonic);
        self.incoming.push(&incoming.node);
        self.wakeReactor();
        return true;
    }

    pub fn nextRequestId(self: *Reactor) u64 {
        return self.next_request.fetchAdd(1, .monotonic);
    }

    pub fn nextDeadline(self: *Reactor) i64 {
        if (self.deadlines.peek()) |deadline| return deadline.at;
        return std.math.maxInt(i64);
    }

    pub fn schedule(self: *Reactor, conn: *Conn, at: i64) void {
        conn.scheduled = at;
        self.deadlines.push(self.allocator, .{ .at = at, .slot = conn.slot, .gen = conn.gen }) catch {};
    }

    pub fn unschedule(_: *Reactor, conn: *Conn) void {
        conn.scheduled = std.math.maxInt(i64);
    }

    pub fn readyPush(self: *Reactor, conn: *Conn) void {
        if (conn.in_ready) return;
        conn.in_ready = true;
        // Streamed exchanges re-ready on body progress without being
        // counted twice (settled only at exchange completion).
        if (!conn.inflight_counted) {
            conn.inflight_counted = true;
            self.inflight += 1;
        }
        conn.ready_next = null;
        if (self.ready_tail) |tail| {
            tail.ready_next = conn;
        } else {
            self.ready_head = conn;
        }
        self.ready_tail = conn;
    }

    pub fn markDirty(self: *Reactor, conn: *Conn) void {
        if (conn.in_dirty) return;
        conn.in_dirty = true;
        conn.dirty_next = null;
        if (self.dirty_tail) |tail| {
            tail.dirty_next = conn;
        } else {
            self.dirty_head = conn;
        }
        self.dirty_tail = conn;
    }

    fn unlinkReady(self: *Reactor, conn: *Conn) void {
        if (!conn.in_ready) return;
        conn.in_ready = false;
        var prev: ?*Conn = null;
        var cur = self.ready_head;
        while (cur) |node| {
            if (node == conn) {
                const next = node.ready_next;
                if (prev) |p| p.ready_next = next else self.ready_head = next;
                if (self.ready_tail == conn) self.ready_tail = prev;
                node.ready_next = null;
                return;
            }
            prev = node;
            cur = node.ready_next;
        }
    }

    fn unlinkDirty(self: *Reactor, conn: *Conn) void {
        if (!conn.in_dirty) return;
        conn.in_dirty = false;
        var prev: ?*Conn = null;
        var cur = self.dirty_head;
        while (cur) |node| {
            if (node == conn) {
                const next = node.dirty_next;
                if (prev) |p| p.dirty_next = next else self.dirty_head = next;
                if (self.dirty_tail == conn) self.dirty_tail = prev;
                node.dirty_next = null;
                return;
            }
            prev = node;
            cur = node.dirty_next;
        }
    }

    fn hasWorkForDart(self: *Reactor) bool {
        return self.ready_head != null;
    }

    fn isPending(self: *Reactor) bool {
        return self.ready_head != null or self.dirty_head != null or self.inflight != 0;
    }

    /// One synchronous step on Dart's thread: admit new sockets, apply
    /// recorded answers, expire deadlines, drain completions before
    /// polling, wait at most wait_us for more, then hand ready exchanges
    /// to Dart in `out`.
    pub fn tick(self: *Reactor, wait_us: u32, out: [*]*abi_tick.ExchangeView, max: u32) abi_tick.TickResult {
        const now = waiter_mod.nowMs();
        self.takeIncoming();
        self.applyDirtyAll();
        self.expireDeadlines(now);
        self.processEvents(0);

        var waited_us: u64 = 0;
        for (0..2) |_| {
            if (self.hasWorkForDart()) break;
            const remaining_us: i64 = @as(i64, @intCast(wait_us)) - @as(i64, @intCast(@min(waited_us, std.math.maxInt(u32))));
            if (remaining_us <= 0) break;
            var wait_ms: i64 = @divTrunc(remaining_us, 1000);
            const next = self.nextDeadline();
            if (next != std.math.maxInt(i64)) {
                wait_ms = @min(wait_ms, @max(@as(i64, 0), next - waiter_mod.nowMs()));
            }
            if (wait_ms > 1000) wait_ms = 1000;
            const started = waiter_mod.nowMs();
            self.processEvents(@intCast(wait_ms));
            waited_us += @intCast(@max(@as(i64, 0), waiter_mod.nowMs() - started) * 1000);
            const after = waiter_mod.nowMs();
            self.takeIncoming();
            self.expireDeadlines(after);
            if (self.hasWorkForDart()) break;
        }

        var count: u32 = 0;
        while (count < max) {
            const conn = self.ready_head orelse break;
            self.ready_head = conn.ready_next;
            if (self.ready_head == null) self.ready_tail = null;
            conn.ready_next = null;
            conn.in_ready = false;
            out[count] = &conn.view;
            count += 1;
        }
        return .{ .count = @intCast(count), .pending = self.isPending() };
    }

    /// Arms the waiter; Dart calls this only when tick reported not
    /// pending. The deadline is the next reactor deadline, if any.
    pub fn waitArmed(self: *Reactor) void {
        self.waiter.arm(self.nextDeadline());
    }

    fn applyDirtyAll(self: *Reactor) void {
        while (self.dirty_head) |conn| {
            self.dirty_head = conn.dirty_next;
            if (self.dirty_head == null) self.dirty_tail = null;
            conn.dirty_next = null;
            conn.in_dirty = false;
            switch (conn_mod.applyAnswer(self, conn)) {
                .alive => {
                    if (conn.stage == .head and conn.in.items.len != 0) {
                        self.driveConn(conn);
                    } else if (!self.updateEvents(conn)) {
                        // Restore EPOLLIN dropped while pending (or drop
                        // the connection if it is finished).
                        self.closeConn(conn);
                    }
                },
                .close => self.closeConn(conn),
                .handed_off => {},
            }
        }
    }

    fn expireDeadlines(self: *Reactor, now: i64) void {
        while (self.deadlines.peek()) |deadline| {
            if (deadline.at > now) break;
            _ = self.deadlines.pop();
            if (deadline.slot >= self.conns.items.len) continue;
            const conn = self.conns.items[deadline.slot] orelse continue;
            if (conn.gen != deadline.gen or conn.scheduled != deadline.at) continue;
            conn.scheduled = std.math.maxInt(i64);
            if (conn.parked) {
                conn.parked = false;
                if (!self.updateEvents(conn)) self.closeConn(conn);
            } else if (conn.discarding) {
                // Body drain after an early response stalled: the next
                // request boundary is unknowable, so close.
                self.closeConn(conn);
            } else if ((conn.stage == .pending or conn.stage == .writing) and conn.streamed and !conn.body_complete) {
                // Idle streamed body: fail Dart's next pull and wake it.
                conn.body_error = true;
                self.readyPush(conn);
            }
        }
    }

    fn takeIncoming(self: *Reactor) void {
        while (self.incoming.pop()) |node| {
            const incoming: *Incoming = @fieldParentPtr("node", node);
            self.admit(incoming);
        }
    }

    fn admit(self: *Reactor, incoming: *Incoming) void {
        const allocator = self.allocator;
        defer allocator.destroy(incoming);
        const connection = incoming.connection;
        http1.setNonBlocking(connection.fd, true) catch {
            self.server.closeConnection(@constCast(&connection));
            _ = self.server.active_connections.fetchSub(1, .acq_rel);
            _ = self.connections.fetchSub(1, .monotonic);
            return;
        };
        const conn = allocator.create(Conn) catch {
            http1.setNonBlocking(connection.fd, false) catch {};
            self.server.closeConnection(@constCast(&connection));
            _ = self.server.active_connections.fetchSub(1, .acq_rel);
            _ = self.connections.fetchSub(1, .monotonic);
            return;
        };
        const slot = self.allocSlot(conn) catch {
            allocator.destroy(conn);
            http1.setNonBlocking(connection.fd, false) catch {};
            self.server.closeConnection(@constCast(&connection));
            _ = self.server.active_connections.fetchSub(1, .acq_rel);
            _ = self.connections.fetchSub(1, .monotonic);
            return;
        };
        conn.* = .{
            .view = .{
                .bits = .{ .method = 0, .version = 1, .remote_port = 0, .local_port = 0, .keep_alive = true, .body_streamed = false, .remote_v6 = false },
                .remote_addr = [_]u8{0} ** 16,
                .head = conn_mod.dummyByte(),
                .head_len = 0,
                .target_off = 0,
                .target_len = 0,
                .header_count = 0,
                .headers = conn_mod.dummySlot(),
                .body = null,
                .body_len = 0,
                .request_id = 0,
                .tls = connection.ssl != null,
            },
            .reactor = self,
            .connection = connection,
            .fd = connection.fd,
            .slot = @intCast(slot),
            .gen = self.gens.items[slot],
            .last_progress_ms = waiter_mod.nowMs(),
        };
        fillAddress(conn);
        var ev: c.epoll_event = undefined;
        ev.events = ep_in;
        ev.data.ptr = @ptrCast(conn);
        conn.events = ep_in;
        if (c.epoll_ctl(self.epoll_fd, c.EPOLL_CTL_ADD, conn.fd, &ev) != 0) {
            self.freeSlot(slot);
            conn.deinit(allocator);
            allocator.destroy(conn);
            self.server.closeConnection(@constCast(&connection));
            _ = self.server.active_connections.fetchSub(1, .acq_rel);
            _ = self.connections.fetchSub(1, .monotonic);
        }
    }

    fn allocSlot(self: *Reactor, conn: *Conn) !usize {
        if (self.free_slots.pop()) |slot| {
            try self.conns.ensureTotalCapacity(self.allocator, self.conns.items.len);
            self.conns.items[slot] = conn;
            return slot;
        }
        const slot = self.conns.items.len;
        try self.conns.append(self.allocator, conn);
        try self.gens.append(self.allocator, 1);
        return slot;
    }

    fn freeSlot(self: *Reactor, slot: usize) void {
        self.conns.items[slot] = null;
        self.gens.items[slot] += 1;
        self.free_slots.append(self.allocator, @intCast(slot)) catch {};
    }

    fn processEvents(self: *Reactor, timeout_ms: c_int) void {
        var events: [512]c.epoll_event = undefined;
        const count = c.epoll_wait(self.epoll_fd, &events, @intCast(events.len), timeout_ms);
        if (count <= 0) return;
        for (0..@intCast(count)) |i| {
            const ev = &events[i];
            const ptr: *anyopaque = @ptrCast(ev.data.ptr);
            if (ptr == @as(*anyopaque, @ptrCast(&wake_tag))) {
                http1.WakeSignal.drain(self.wake.reader);
                continue;
            }
            const conn: *Conn = @ptrCast(@alignCast(ptr));
            const triggered: u32 = ev.events;
            if (triggered & ep_err != 0 and triggered & (ep_in | ep_out) == 0) {
                self.closeConn(conn);
                continue;
            }
            if (triggered & ep_in != 0) {
                self.readReady(conn);
                self.driveConn(conn);
                continue;
            }
            if (triggered & ep_out != 0) {
                if (conn.ssl_want_write) {
                    // A read blocked on writability: retry it now
                    // that the socket accepts writes again.
                    self.readReady(conn);
                    self.driveConn(conn);
                    continue;
                }
                switch (conn_mod.flush(self, conn)) {
                    .alive => {
                        if (conn.stage == .head and conn.in.items.len != 0) self.driveConn(conn);
                    },
                    .finished => self.driveConn(conn),
                    .close => self.closeConn(conn),
                }
            }
        }
    }

    fn driveConn(self: *Reactor, conn: *Conn) void {
        while (true) {
            switch (conn_mod.progress(self, conn)) {
                .alive => {},
                .close => {
                    self.closeConn(conn);
                    return;
                },
                .handed_off => return,
            }
            switch (conn_mod.flush(self, conn)) {
                .alive => break,
                .finished => continue,
                .close => {
                    self.closeConn(conn);
                    return;
                },
            }
        }
        if (!self.updateEvents(conn)) self.closeConn(conn);
    }

    /// Wakes Dart's pull for a detached exchange whose peer closed,
    /// so its next readChunk observes tunnel EOF (detach_end).
    fn wakeDetachReader(self: *Reactor, conn: *Conn) void {
        if ((conn.stage == .pending or conn.stage == .writing) and conn.resp_detach and conn.body_complete) {
            self.readyPush(conn);
        }
    }

    fn readReady(self: *Reactor, conn: *Conn) void {
        var scratch: [16384]u8 = undefined;
        var budget: usize = 256 * 1024;
        while (budget > 0) {
            const want = @min(scratch.len, budget);
            // TLS reads go through SSL_read; -100 is the internal
            // would-block sentinel (WANT_READ/WANT_WRITE), handled
            // below before the errno switch.
            const count: isize = if (conn.connection.ssl) |ssl| blk: {
                const result = c.SSL_read(@ptrCast(ssl), &scratch, @intCast(want));
                if (result > 0) {
                    conn.ssl_want_write = false;
                    break :blk result;
                }
                switch (c.SSL_get_error(@ptrCast(ssl), result)) {
                    c.SSL_ERROR_WANT_READ => break :blk -100,
                    c.SSL_ERROR_WANT_WRITE => {
                        conn.ssl_want_write = true;
                        break :blk -100;
                    },
                    c.SSL_ERROR_ZERO_RETURN => break :blk 0,
                    else => break :blk -1,
                }
            } else c.recv(conn.fd, &scratch, want, 0);
            if (count == -100) return;
            if (count > 0) {
                const n: usize = @intCast(count);
                const to_detach = (conn.stage == .pending or conn.stage == .writing) and conn.resp_detach and conn.body_complete;
                if (to_detach) {
                    conn_mod.promoteDetachBytes(conn);
                    conn.detach_buf.appendSlice(self.allocator, scratch[0..n]) catch {
                        conn.close_after = true;
                        conn.stage = .closing;
                        return;
                    };
                } else {
                    conn.in.appendSlice(self.allocator, scratch[0..n]) catch {
                        conn.close_after = true;
                        conn.stage = .closing;
                        return;
                    };
                }
                budget -= n;
                conn.last_progress_ms = waiter_mod.nowMs();
                if (((conn.stage == .pending or conn.stage == .writing) and conn.streamed) or conn.discarding) {
                    self.schedule(conn, conn.last_progress_ms + conn_mod.body_idle_timeout_ms);
                }
                if (((conn.stage == .pending or conn.stage == .writing) and conn.streamed and !conn.body_complete) or to_detach) {
                    // Wake Dart so it can pull the new body/tunnel bytes.
                    self.readyPush(conn);
                }
                continue;
            }
            if (count == 0) {
                conn.read_closed = true;
                self.wakeDetachReader(conn);
                return;
            }
            switch (std.posix.errno(@as(c_int, @intCast(count)))) {
                .AGAIN => return,
                .INTR => continue,
                else => {
                    conn.read_closed = true;
                    self.wakeDetachReader(conn);
                    return;
                },
            }
        }
    }

    pub fn updateEvents(self: *Reactor, conn: *Conn) bool {
        var ev: u32 = 0;
        if (!conn.read_closed) {
            switch (conn.stage) {
                // close_after stops head/body reads, but detached
                // tunnels keep reading past it (close_after there
                // means "close when forwarding ends").
                .head => if (!conn.close_after) {
                    ev |= ep_in;
                },
                // Streamed bodies keep reading while Dart is behind
                // the credit cap; at the cap the socket pauses and
                // resumes as Dart pulls (next tick re-evaluates).
                // .writing included: streamed responses are full-duplex
                // while the request body is still arriving.
                .pending, .writing => {
                    if (conn.resp_detach and conn.body_complete) {
                        // Detached tunnel: keep reading post-body bytes
                        // for Dart until the credit cap; parked recheck
                        // resumes as Dart pulls.
                        conn_mod.promoteDetachBytes(conn);
                        if (conn.detach_buf.items.len -| conn.detach_pos < stream_buffer_cap) {
                            conn.parked = false;
                            ev |= ep_in;
                        } else if (!conn.parked) {
                            conn.parked = true;
                            self.schedule(conn, waiter_mod.nowMs() + 10);
                        }
                    } else if (!conn.close_after and conn.streamed and !conn.body_complete) {
                        if (conn_mod.bufferedBodyBytes(conn) < stream_buffer_cap) {
                            conn.parked = false;
                            ev |= ep_in;
                        } else if (!conn.parked) {
                            conn.parked = true;
                            self.schedule(conn, waiter_mod.nowMs() + 10);
                        }
                    }
                },
                .closing => {},
            }
        }
        if (conn.out_head < conn.out_segs.items.len) ev |= ep_out;
        // TLS backpressure retries: a write waiting to read needs
        // EPOLLIN even in writing stage; a read waiting to write
        // needs EPOLLOUT even with nothing queued.
        if (conn.ssl_want_read and !conn.read_closed) ev |= ep_in;
        if (conn.ssl_want_write) ev |= ep_out;
        const drained = conn.out_head >= conn.out_segs.items.len;
        // Mid-stream drained is not done: more segments may append.
        if (ev == 0 and drained and conn.resp_finished and (conn.close_after or conn.read_closed)) return false;
        if (ev != conn.events) {
            var event: c.epoll_event = undefined;
            event.events = ev;
            event.data.ptr = @ptrCast(conn);
            if (c.epoll_ctl(self.epoll_fd, c.EPOLL_CTL_MOD, conn.fd, &event) != 0) return false;
            conn.events = ev;
        }
        return true;
    }

    pub fn closeConn(self: *Reactor, conn: *Conn) void {
        self.closeConnMode(conn, false);
    }

    /// Best-effort flush of queued output segments before a forced
    /// close (reactor destroy), so final bytes already handed over by
    /// Dart (e.g. a WebSocket close frame) reach the peer before FIN
    /// instead of being discarded with the segments. Bounded by a
    /// short deadline; errors simply stop the loop.
    fn flushBeforeClose(self: *Reactor, conn: *Conn) void {
        if (conn.answer != .none) _ = conn_mod.applyAnswer(self, conn);
        if (conn.stage == .pending) return;
        const deadline = waiter_mod.nowMs() + 100;
        while (conn.out_head < conn.out_segs.items.len and waiter_mod.nowMs() < deadline) {
            if (conn_mod.flush(self, conn) == .close) return;
            if (conn.out_head >= conn.out_segs.items.len) return;
            var pfds = [_]std.posix.pollfd{.{ .fd = conn.fd, .events = std.posix.POLL.OUT, .revents = 0 }};
            _ = std.posix.poll(&pfds, 5) catch return;
        }
    }

    fn closeConnMode(self: *Reactor, conn: *Conn, force: bool) void {
        // Detached exchanges with unread tunnel bytes stay alive one
        // more round so Dart's pull drains them (final replies such
        // as WebSocket close echoes arrive together with peer FIN).
        if (!force and conn_mod.hasUnreadDetach(conn)) return;
        // A close-after response which has drained its output is complete:
        // unlike a peer-close while Dart still owns the view, it can release
        // the inflight count and slot immediately. Detached tunnels are
        // excluded: Dart may still call respond/readChunk for the tunnel
        // after respondEnd, so they keep the dead-retention behavior below.
        // Already-dead conns were torn down by that path and must not be
        // freed a second time here.
        if (!force and conn.close_after and conn.resp_finished and !conn.resp_detach and !conn.dead) {
            if (conn.inflight_counted) {
                conn.inflight_counted = false;
                self.inflight -= 1;
            }
            self.unlinkReady(conn);
            self.unlinkDirty(conn);
            conn.scheduled = std.math.maxInt(i64);
            var ev: c.epoll_event = undefined;
            _ = c.epoll_ctl(self.epoll_fd, c.EPOLL_CTL_DEL, conn.fd, &ev);
            conn.deinit(self.allocator);
            self.server.closeConnection(&conn.connection);
            _ = self.server.active_connections.fetchSub(1, .acq_rel);
            _ = self.connections.fetchSub(1, .monotonic);
            self.freeSlot(conn.slot);
            self.allocator.destroy(conn);
            return;
        }
        if (conn.inflight_counted and !force) {
            // The handler still owns this exchange's view: close the
            // fd now, but keep the struct (slot held) until the handler
            // settles via finish paths or reactor destroy frees it.
            if (conn.dead) return;
            conn.dead = true;
            self.unlinkReady(conn);
            self.unlinkDirty(conn);
            conn.scheduled = std.math.maxInt(i64);
            var ev: c.epoll_event = undefined;
            _ = c.epoll_ctl(self.epoll_fd, c.EPOLL_CTL_DEL, conn.fd, &ev);
            conn.deinit(self.allocator);
            self.server.closeConnection(&conn.connection);
            _ = self.server.active_connections.fetchSub(1, .acq_rel);
            _ = self.connections.fetchSub(1, .monotonic);
            conn.fd = -1;
            conn.connection.fd = -1;
            return;
        }
        if (force and conn.fd >= 0) self.flushBeforeClose(conn);
        self.unlinkReady(conn);
        self.unlinkDirty(conn);
        conn.scheduled = std.math.maxInt(i64);
        if (conn.inflight_counted) {
            conn.inflight_counted = false;
            self.inflight -= 1;
        }
        if (conn.fd >= 0) {
            var ev: c.epoll_event = undefined;
            _ = c.epoll_ctl(self.epoll_fd, c.EPOLL_CTL_DEL, conn.fd, &ev);
            conn.deinit(self.allocator);
            self.server.closeConnection(&conn.connection);
            _ = self.server.active_connections.fetchSub(1, .acq_rel);
            _ = self.connections.fetchSub(1, .monotonic);
        }
        self.freeSlot(conn.slot);
        self.allocator.destroy(conn);
    }

    /// Frees a dead connection whose handler settled (fd already
    /// closed and lists already deinited at defer time).
    pub fn freeDeadConn(self: *Reactor, conn: *Conn) void {
        if (conn.inflight_counted) {
            conn.inflight_counted = false;
            self.inflight -= 1;
        }
        self.freeSlot(conn.slot);
        self.allocator.destroy(conn);
    }

    /// Whether this reactor owns [fd] as an actively detached-forwarding
    /// connection (excluded from closeHttp shutdown).
    pub fn ownsDetachedFd(self: *Reactor, fd: c_int) bool {
        for (self.conns.items) |maybe| {
            if (maybe) |conn| {
                if (conn.streaming and conn.resp_detach and conn.fd == fd) return true;
            }
        }
        return false;
    }

    /// Moves the connection to an HTTP/2 serving thread with its
    /// buffered preface intact. The thread takes over
    /// closeConnection and both counters transfer or decrement
    /// exactly once here.
    pub fn handoffHttp2(self: *Reactor, conn: *Conn) void {
        self.unlinkReady(conn);
        self.unlinkDirty(conn);
        if (conn.inflight_counted) {
            conn.inflight_counted = false;
            self.inflight -= 1;
        }
        var ev: c.epoll_event = undefined;
        _ = c.epoll_ctl(self.epoll_fd, c.EPOLL_CTL_DEL, conn.fd, &ev);
        self.freeSlot(conn.slot);
        http1.setNonBlocking(conn.fd, false) catch {};
        conn.slots.deinit(self.allocator);
        conn.body_buf.deinit(self.allocator);
        conn.detach_buf.deinit(self.allocator);
        for (conn.out_segs.items[conn.out_head..]) |seg| {
            if (seg == .owned and seg.owned.alloc_len != 0) {
                abi_tick.freeBytes(@constCast(seg.owned.ptr), seg.owned.alloc_len);
            }
        }
        conn.out_segs.deinit(self.allocator);
        if (conn.answer == .full and conn.answer.full.len != 0) {
            if (conn.answer.full.ptr) |ptr| abi_tick.freeBytes(@constCast(ptr), conn.answer.full.len);
        }
        const input = conn.in;
        const connection = conn.connection;
        self.allocator.destroy(conn);
        _ = self.connections.fetchSub(1, .monotonic);
        if (!self.server.spawnHttp2Connection(connection, input)) {
            var owned_input = input;
            owned_input.deinit(self.allocator);
            var owned_connection = connection;
            self.server.closeConnection(&owned_connection);
            _ = self.server.active_connections.fetchSub(1, .acq_rel);
        }
    }

    pub fn respond(view: *abi_tick.ExchangeView, data: ?[*]const u8, len: usize, close_after: bool) void {
        const conn: *Conn = @fieldParentPtr("view", view);
        conn_mod.respondFull(conn, data, len, close_after);
    }

    pub fn respondInline(view: *abi_tick.ExchangeView, len: usize, close_after: bool) void {
        const conn: *Conn = @fieldParentPtr("view", view);
        conn_mod.respondInline(conn, len, close_after);
    }
};

fn fillAddress(conn: *Conn) void {
    var ss: c.struct_sockaddr_storage = undefined;
    var len: c.socklen_t = @sizeOf(c.struct_sockaddr_storage);
    if (c.getpeername(conn.fd, @ptrCast(&ss), &len) == 0) {
        const bytes = std.mem.asBytes(&ss);
        const family = std.mem.readInt(u16, bytes[0..2], .little);
        conn.view.bits.remote_port = std.mem.readInt(u16, bytes[2..4], .big);
        if (family == 10) { // AF_INET6
            conn.view.bits.remote_v6 = true;
            @memcpy(conn.view.remote_addr[0..16], bytes[8..24]);
        } else {
            @memcpy(conn.view.remote_addr[0..4], bytes[4..8]);
        }
    }
    len = @sizeOf(c.struct_sockaddr_storage);
    if (c.getsockname(conn.fd, @ptrCast(&ss), &len) == 0) {
        const bytes = std.mem.asBytes(&ss);
        conn.view.bits.local_port = std.mem.readInt(u16, bytes[2..4], .big);
    }
}
