const std = @import("std");

pub const max_queue_slots: usize = 16384;
pub const max_queued_bytes: usize = 64 * 1024 * 1024;

pub const Error = error{
    InvalidCapacity,
    OutOfMemory,
    PayloadTooLarge,
    QueueFull,
};

/// Failure-injection points for unit tests (zero cost outside tests).
const tw = @import("tripwire.zig").module(enum {
    push_alloc,
    push_wait_alloc,
}, Error);

pub const Event = struct {
    request_id: i64,
    payload: []u8,
};

const Mutex = @import("mutex.zig").Mutex;

pub const Queue = struct {
    allocator: std.mem.Allocator,
    mutex: Mutex = .{},
    /// Signaled (broadcast) on every pop so producers blocked in
    /// pushWait re-check capacity. Zero-initialized pthread_cond_t is
    /// valid on Linux (PTHREAD_COND_INITIALIZER).
    space_cond: std.c.pthread_cond_t = std.mem.zeroes(std.c.pthread_cond_t),
    slots: []?Event,
    head: usize = 0,
    len: usize = 0,
    queued_bytes: usize = 0,
    byte_limit: usize,
    notify_context: ?*anyopaque = null,
    notify: ?*const fn (?*anyopaque) void = null,

    // Registration and empty-to-nonempty transitions share the queue lock so a
    // port installed after producers start cannot miss already queued work.
    pub fn setNotifier(self: *Queue, context: ?*anyopaque, notify: ?*const fn (?*anyopaque) void) void {
        self.mutex.lock();
        defer self.mutex.unlock();
        self.notify_context = context;
        self.notify = notify;
        if (self.len != 0) if (notify) |wake| wake(context);
    }

    pub fn init(allocator: std.mem.Allocator, slot_capacity: usize) Error!Queue {
        return initWithByteLimit(allocator, slot_capacity, max_queued_bytes);
    }

    fn initWithByteLimit(
        allocator: std.mem.Allocator,
        slot_capacity: usize,
        byte_limit: usize,
    ) Error!Queue {
        if (slot_capacity == 0 or slot_capacity > max_queue_slots or byte_limit == 0) {
            return error.InvalidCapacity;
        }

        const slots = allocator.alloc(?Event, slot_capacity) catch {
            return error.OutOfMemory;
        };
        for (slots) |*slot| slot.* = null;

        return .{
            .allocator = allocator,
            .slots = slots,
            .byte_limit = byte_limit,
        };
    }

    pub fn deinit(self: *Queue) void {
        _ = std.c.pthread_cond_destroy(&self.space_cond);
        defer self.mutex.deinit();
        self.mutex.lock();
        defer self.mutex.unlock();

        for (self.slots) |slot| {
            if (slot) |event| self.allocator.free(event.payload);
        }
        self.allocator.free(self.slots);
        self.slots = self.slots[0..0];
        self.head = 0;
        self.len = 0;
        self.queued_bytes = 0;
    }

    pub fn capacity(self: *const Queue) usize {
        return self.slots.len;
    }

    pub fn count(self: *Queue) usize {
        self.mutex.lock();
        defer self.mutex.unlock();
        return self.len;
    }

    pub fn queuedBytes(self: *Queue) usize {
        self.mutex.lock();
        defer self.mutex.unlock();
        return self.queued_bytes;
    }

    pub fn push(self: *Queue, request_id: i64, payload: []const u8) Error!void {
        if (payload.len > self.byte_limit) return error.PayloadTooLarge;

        // Cheap capacity pre-check so a full queue under burst does not
        // copy the payload only to discard it. The locked re-check below
        // remains authoritative.
        self.mutex.lock();
        const full = self.len == self.slots.len or
            payload.len > self.byte_limit - self.queued_bytes;
        self.mutex.unlock();
        if (full) return error.QueueFull;

        try tw.check(.push_alloc);
        const owned = self.allocator.dupe(u8, payload) catch {
            return error.OutOfMemory;
        };
        errdefer self.allocator.free(owned);

        self.mutex.lock();
        defer self.mutex.unlock();

        if (self.len == self.slots.len or
            payload.len > self.byte_limit - self.queued_bytes)
        {
            return error.QueueFull;
        }

        const tail = (self.head + self.len) % self.slots.len;
        self.slots[tail] = .{
            .request_id = request_id,
            .payload = owned,
        };
        self.len += 1;
        self.queued_bytes += owned.len;
        if (self.len == 1) if (self.notify) |wake| wake(self.notify_context);
    }

    /// Blocking push for producer threads: waits on the space condition
    /// variable while the queue is full instead of failing the request
    /// or busy-retrying (a sleep-retry herd of connection threads can
    /// starve the consumer). Returns error.QueueFull only when `stopped`
    /// is set — callers map that to their closed error.
    pub fn pushWait(
        self: *Queue,
        request_id: i64,
        payload: []const u8,
        stopped: *const std.atomic.Value(bool),
    ) Error!void {
        if (payload.len > self.byte_limit) return error.PayloadTooLarge;

        self.mutex.lock();
        defer self.mutex.unlock();

        while (self.len == self.slots.len or
            payload.len > self.byte_limit - self.queued_bytes)
        {
            if (stopped.load(.acquire)) return error.QueueFull;
            _ = std.c.pthread_cond_wait(&self.space_cond, &self.mutex.native);
        }
        if (stopped.load(.acquire)) return error.QueueFull;

        try tw.check(.push_wait_alloc);
        const owned = self.allocator.dupe(u8, payload) catch {
            return error.OutOfMemory;
        };
        errdefer self.allocator.free(owned);

        const tail = (self.head + self.len) % self.slots.len;
        self.slots[tail] = .{
            .request_id = request_id,
            .payload = owned,
        };
        self.len += 1;
        self.queued_bytes += owned.len;
        if (self.len == 1) if (self.notify) |wake| wake(self.notify_context);
    }

    /// Wakes all pushWait producers so they can re-check their stop flag.
    pub fn wakeProducers(self: *Queue) void {
        _ = std.c.pthread_cond_broadcast(&self.space_cond);
    }

    pub fn pop(self: *Queue) ?Event {
        self.mutex.lock();
        defer self.mutex.unlock();

        if (self.len == 0) return null;

        const event = self.slots[self.head].?;
        self.slots[self.head] = null;
        self.head = (self.head + 1) % self.slots.len;
        self.len -= 1;
        self.queued_bytes -= event.payload.len;
        _ = std.c.pthread_cond_broadcast(&self.space_cond);
        return event;
    }

    pub fn release(self: *Queue, event: Event) void {
        self.allocator.free(event.payload);
    }
};

test "queue preserves FIFO order and owns payload bytes" {
    var queue = try Queue.init(std.testing.allocator, 2);
    defer queue.deinit();

    var source = [_]u8{ 1, 2, 3 };
    try queue.push(41, &source);
    source[0] = 9;
    try queue.push(42, "next");

    const first = queue.pop().?;
    defer queue.release(first);
    try std.testing.expectEqual(@as(i64, 41), first.request_id);
    try std.testing.expectEqualSlices(u8, &.{ 1, 2, 3 }, first.payload);

    const second = queue.pop().?;
    defer queue.release(second);
    try std.testing.expectEqual(@as(i64, 42), second.request_id);
    try std.testing.expectEqualStrings("next", second.payload);
    try std.testing.expect(queue.pop() == null);
}

test "queue applies slot and byte backpressure" {
    var queue = try Queue.initWithByteLimit(std.testing.allocator, 2, 5);
    defer queue.deinit();

    try queue.push(1, "abc");
    try std.testing.expectError(error.QueueFull, queue.push(2, "def"));
    try queue.push(2, "de");
    try std.testing.expectError(error.QueueFull, queue.push(3, ""));

    const first = queue.pop().?;
    queue.release(first);
    try queue.push(3, "xyz");
    try std.testing.expectEqual(@as(usize, 2), queue.count());
    try std.testing.expectEqual(@as(usize, 5), queue.queuedBytes());
}

test "queue validates capacity and payload limits" {
    try std.testing.expectError(
        error.InvalidCapacity,
        Queue.init(std.testing.allocator, 0),
    );
    try std.testing.expectError(
        error.InvalidCapacity,
        Queue.init(std.testing.allocator, max_queue_slots + 1),
    );

    var queue = try Queue.initWithByteLimit(std.testing.allocator, 1, 2);
    defer queue.deinit();
    try std.testing.expectError(error.PayloadTooLarge, queue.push(1, "abc"));
}

test "queue wraps its ring repeatedly without reordering" {
    var queue = try Queue.init(std.testing.allocator, 3);
    defer queue.deinit();
    for (0..200) |round| {
        for (0..3) |i| try queue.push(@intCast(round * 3 + i), "payload");
        try std.testing.expectError(error.QueueFull, queue.push(-1, "rejected"));
        for (0..3) |i| {
            const event = queue.pop().?;
            defer queue.release(event);
            try std.testing.expectEqual(@as(i64, @intCast(round * 3 + i)), event.request_id);
            try std.testing.expectEqualStrings("payload", event.payload);
        }
        try std.testing.expectEqual(@as(usize, 0), queue.queuedBytes());
    }
}

test "queue zero length payloads occupy slots but no byte budget" {
    var queue = try Queue.initWithByteLimit(std.testing.allocator, 2, 1);
    defer queue.deinit();
    try queue.push(std.math.minInt(i64), "");
    try queue.push(std.math.maxInt(i64), "");
    try std.testing.expectEqual(@as(usize, 0), queue.queuedBytes());
    try std.testing.expectError(error.QueueFull, queue.push(0, ""));
    const first = queue.pop().?;
    defer queue.release(first);
    try std.testing.expectEqual(std.math.minInt(i64), first.request_id);
    try queue.push(0, "x");
    try std.testing.expectEqual(@as(usize, 1), queue.queuedBytes());
}

fn allocationQueue(allocator: std.mem.Allocator) !void {
    var queue = try Queue.init(allocator, 3);
    defer queue.deinit();
    try queue.push(1, "one");
    try queue.push(2, "two");
    const event = queue.pop().?;
    queue.release(event);
    try queue.push(3, "three");
}

test "queue every allocation failure releases queued payloads" {
    try std.testing.checkAllAllocationFailures(std.testing.allocator, allocationQueue, .{});
}

test "queue rejected insertion preserves existing payload and counters" {
    var queue = try Queue.initWithByteLimit(std.testing.allocator, 4, 4);
    defer queue.deinit();
    try queue.push(7, "abcd");
    try std.testing.expectError(error.PayloadTooLarge, queue.push(8, "abcde"));
    try std.testing.expectError(error.QueueFull, queue.push(8, "x"));
    try std.testing.expectEqual(@as(usize, 1), queue.count());
    try std.testing.expectEqual(@as(usize, 4), queue.queuedBytes());
    const event = queue.pop().?;
    defer queue.release(event);
    try std.testing.expectEqualStrings("abcd", event.payload);
    try std.testing.expectEqual(@as(i64, 7), event.request_id);
}

const ThreadedQueueProbe = struct {
    queue: *Queue,
    finished: std.atomic.Value(usize) = .init(0),
    failed: std.atomic.Value(bool) = .init(false),
    fn produce(self: *ThreadedQueueProbe, producer: usize) void {
        defer _ = self.finished.fetchAdd(1, .release);
        for (0..200) |sequence| {
            const id: u32 = @intCast(producer * 200 + sequence);
            var bytes: [4]u8 = undefined;
            std.mem.writeInt(u32, &bytes, id, .big);
            var pushed = false;
            for (0..1000000) |_| {
                self.queue.push(id, &bytes) catch |err| {
                    if (err == error.QueueFull) {
                        std.Thread.yield() catch {};
                        continue;
                    }
                    self.failed.store(true, .release);
                    return;
                };
                pushed = true;
                break;
            }
            if (!pushed) {
                self.failed.store(true, .release);
                return;
            }
        }
    }
};

test "queue concurrent producers deliver every owned event exactly once" {
    var queue = try Queue.init(std.testing.allocator, 7);
    defer queue.deinit();
    var probe: ThreadedQueueProbe = .{ .queue = &queue };
    var threads: [4]std.Thread = undefined;
    var spawned: usize = 0;
    defer for (threads[0..spawned]) |thread| thread.join();
    for (&threads, 0..) |*thread, i| {
        thread.* = try std.Thread.spawn(.{}, ThreadedQueueProbe.produce, .{ &probe, i });
        spawned += 1;
    }
    var seen = [_]bool{false} ** 800;
    var next = [_]usize{0} ** 4;
    var count: usize = 0;
    for (0..10000000) |_| {
        if (queue.pop()) |event| {
            defer queue.release(event);
            const id: usize = @intCast(event.request_id);
            try std.testing.expect(id < seen.len);
            try std.testing.expect(!seen[id]);
            seen[id] = true;
            try std.testing.expectEqual(@as(u32, @intCast(id)), std.mem.readInt(u32, event.payload[0..4], .big));
            try std.testing.expectEqual(next[id / 200], id % 200);
            next[id / 200] += 1;
            count += 1;
        } else if (probe.finished.load(.acquire) == 4) break else std.Thread.yield() catch {};
    }
    try std.testing.expect(!probe.failed.load(.acquire));
    try std.testing.expectEqual(@as(usize, 800), count);
    try std.testing.expectEqual(@as(usize, 0), queue.count());
    try std.testing.expectEqual(@as(usize, 0), queue.queuedBytes());
}

test "queue notifier catches registration race and coalesces pending work" {
    const Probe = struct {
        count: usize = 0,
        fn wake(context: ?*anyopaque) void {
            const self: *@This() = @ptrCast(@alignCast(context.?));
            self.count += 1;
        }
    };
    var queue = try Queue.init(std.testing.allocator, 3);
    defer queue.deinit();
    var probe = Probe{};
    try queue.push(1, "before registration");
    queue.setNotifier(&probe, Probe.wake);
    try std.testing.expectEqual(@as(usize, 1), probe.count);
    try queue.push(2, "same wake");
    try std.testing.expectEqual(@as(usize, 1), probe.count);
    while (queue.pop()) |event| queue.release(event);
    try queue.push(3, "rearmed");
    try std.testing.expectEqual(@as(usize, 2), probe.count);
    queue.setNotifier(null, null);
    while (queue.pop()) |event| queue.release(event);
    try queue.push(4, "detached");
    try std.testing.expectEqual(@as(usize, 2), probe.count);
}

test "queue notifier replacement observes pending work and rejected pushes do not wake" {
    const Probe = struct {
        count: usize = 0,
        fn wake(context: ?*anyopaque) void {
            const self: *@This() = @ptrCast(@alignCast(context.?));
            self.count += 1;
        }
    };
    var queue = try Queue.init(std.testing.allocator, 1);
    defer queue.deinit();
    var one: Probe = .{};
    var two: Probe = .{};
    queue.setNotifier(&one, Probe.wake);
    try std.testing.expectEqual(@as(usize, 0), one.count);
    try queue.push(1, "one");
    try std.testing.expectError(error.QueueFull, queue.push(2, "two"));
    try std.testing.expectEqual(@as(usize, 1), one.count);
    queue.setNotifier(&two, Probe.wake);
    try std.testing.expectEqual(@as(usize, 1), two.count);
    queue.release(queue.pop().?);
    try queue.push(3, "three");
    try std.testing.expectEqual(@as(usize, 1), one.count);
    try std.testing.expectEqual(@as(usize, 2), two.count);
}

test "queue deterministic mixed operations match an independent FIFO model" {
    var queue = try Queue.initWithByteLimit(std.testing.allocator, 7, 21);
    defer queue.deinit();
    var expected: std.ArrayList(i64) = .empty;
    defer expected.deinit(std.testing.allocator);
    var rng = std.Random.DefaultPrng.init(0x5155455545);
    for (0..1000) |i| {
        if (rng.random().boolean()) {
            const id: i64 = @intCast(i);
            if (expected.items.len == 7) {
                try std.testing.expectError(error.QueueFull, queue.push(id, "abc"));
            } else {
                try queue.push(id, "abc");
                try expected.append(std.testing.allocator, id);
            }
        } else if (queue.pop()) |event| {
            defer queue.release(event);
            try std.testing.expectEqual(expected.orderedRemove(0), event.request_id);
            try std.testing.expectEqualStrings("abc", event.payload);
        } else try std.testing.expectEqual(@as(usize, 0), expected.items.len);
        try std.testing.expectEqual(expected.items.len, queue.count());
        try std.testing.expectEqual(expected.items.len * 3, queue.queuedBytes());
    }
}

test "tripwire: push alloc failure enqueues nothing and leaks nothing" {
    var queue = try Queue.init(std.testing.allocator, 4);
    defer queue.deinit();

    tw.errorAlways(.push_alloc, error.OutOfMemory);
    try std.testing.expectError(error.OutOfMemory, queue.push(1, "x"));
    try tw.end(.reset);

    try std.testing.expectEqual(@as(usize, 0), queue.count());
    // The queue must still be usable after the injected failure.
    try queue.push(1, "x");
    const event = queue.pop().?;
    defer queue.release(event);
    try std.testing.expectEqualStrings("x", event.payload);
}

test "tripwire: pushWait alloc failure enqueues nothing and leaks nothing" {
    var queue = try Queue.init(std.testing.allocator, 4);
    defer queue.deinit();
    const stopped = std.atomic.Value(bool).init(false);

    tw.errorAlways(.push_wait_alloc, error.OutOfMemory);
    try std.testing.expectError(
        error.OutOfMemory,
        queue.pushWait(1, "x", &stopped),
    );
    try tw.end(.reset);

    try std.testing.expectEqual(@as(usize, 0), queue.count());
    try queue.pushWait(1, "x", &stopped);
    const event = queue.pop().?;
    defer queue.release(event);
    try std.testing.expectEqualStrings("x", event.payload);
}
