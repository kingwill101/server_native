//! The thread that wakes an idle isolate, adapted from relic_native's
//! reactor.zig Waiter (BSD-3-Clause, Copyright 2014-2024 the Dart project
//! authors, Copyright 2024-2025 the Serverpod project authors).
//!
//! Armed through reactor_wait each time Dart has nothing to do, it polls
//! the reactor's epoll fd (readable when the loop has events) plus a poke
//! pipe until the armed deadline, then posts exactly one message to the
//! isolate's port. Acceptor pokes coalesce in the pipe. Under load the
//! isolate never arms, so this thread costs nothing.

const std = @import("std");
const dart_dl = @import("dart_dl.zig");
const http1 = @import("http1.zig").posix;

const c = @cImport({
    @cInclude("poll.h");
    @cInclude("time.h");
    @cInclude("unistd.h");
});

/// Monotonic milliseconds, the clock every deadline is on.
pub fn nowMs() i64 {
    var ts: c.struct_timespec = undefined;
    _ = c.clock_gettime(c.CLOCK_MONOTONIC, &ts);
    return @as(i64, @intCast(ts.tv_sec)) * 1000 + @divTrunc(@as(i64, @intCast(ts.tv_nsec)), 1_000_000);
}

pub const Waiter = struct {
    epoll_fd: c_int = -1,
    port: i64 = 0,
    thread: ?std.Thread = null,
    arm_wake: http1.WakeSignal = undefined,
    poke_r: c_int = -1,
    poke_w: c_int = -1,
    armed: std.atomic.Value(bool) = .init(false),
    until: std.atomic.Value(i64) = .init(std.math.maxInt(i64)),
    stopping: std.atomic.Value(bool) = .init(false),

    pub fn start(self: *Waiter, epoll_fd: c_int, port: i64) !void {
        self.epoll_fd = epoll_fd;
        self.port = port;
        var fds: [2]c_int = undefined;
        if (c.pipe(&fds) != 0) return error.PipeFailed;
        self.poke_r = fds[0];
        self.poke_w = fds[1];
        errdefer {
            _ = c.close(self.poke_r);
            _ = c.close(self.poke_w);
            self.poke_r = -1;
            self.poke_w = -1;
        }
        try http1.setNonBlocking(self.poke_r, true);
        try http1.setNonBlocking(self.poke_w, true);
        self.arm_wake = try http1.WakeSignal.init();
        errdefer self.arm_wake.close();
        self.thread = try std.Thread.spawn(.{}, run, .{self});
    }

    /// Ends the thread and joins it. A poke after this reaches nothing.
    pub fn stop(self: *Waiter) void {
        if (self.thread == null) return;
        self.stopping.store(true, .release);
        self.arm_wake.signal();
        self.poke();
        self.thread.?.join();
        self.thread = null;
        self.arm_wake.close();
        _ = c.close(self.poke_r);
        _ = c.close(self.poke_w);
        self.poke_r = -1;
        self.poke_w = -1;
    }

    /// Ends the wait before its deadline: a new connection arrived, the
    /// server is stopping, or an earlier deadline was armed. Writes to a
    /// nonblocking pipe, so repeated pokes coalesce when it is full.
    pub fn poke(self: *Waiter) void {
        if (self.poke_w < 0) return;
        const byte: u8 = 1;
        _ = c.write(self.poke_w, &byte, 1);
    }

    /// Arms the thread to wait until the loop has events or `until` is due
    /// (milliseconds on nowMs's clock, maxInt for no deadline). Called on
    /// the reactor thread ticking for Dart.
    pub fn arm(self: *Waiter, until: i64) void {
        if (self.armed.load(.acquire)) {
            // Already waiting. An earlier deadline reaches it through the
            // pipe; the spurious post that follows costs one extra tick.
            if (until < self.until.load(.acquire)) {
                self.until.store(until, .release);
                self.poke();
            }
            return;
        }
        self.until.store(until, .release);
        self.armed.store(true, .release);
        self.arm_wake.signal();
    }

    fn run(self: *Waiter) void {
        while (true) {
            // Wait to be armed.
            var arm_fds = [_]c.struct_pollfd{.{
                .fd = self.arm_wake.reader,
                .events = c.POLLIN,
                .revents = 0,
            }};
            _ = c.poll(&arm_fds, 1, -1);
            http1.WakeSignal.drain(self.arm_wake.reader);
            if (self.stopping.load(.acquire)) return;

            const until = self.until.load(.acquire);
            const timeout: c_int = if (until == std.math.maxInt(i64))
                -1
            else
                @intCast(@max(@as(i64, 0), @min(until - nowMs(), std.math.maxInt(c_int))));

            var fds = [_]c.struct_pollfd{
                .{ .fd = self.epoll_fd, .events = c.POLLIN, .revents = 0 },
                .{ .fd = self.poke_r, .events = c.POLLIN, .revents = 0 },
            };
            _ = c.poll(&fds, 2, timeout);
            self.drainPoke();
            self.armed.store(false, .release);
            if (self.stopping.load(.acquire)) return;
            dart_dl.postInteger(self.port, 0);
        }
    }

    fn drainPoke(self: *Waiter) void {
        var buf: [64]u8 = undefined;
        while (c.read(self.poke_r, &buf, buf.len) > 0) {}
    }
};
