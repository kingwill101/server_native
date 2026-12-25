//! Tick ABI shared with Dart: the ExchangeView a reactor hands to the
//! owning isolate by pointer between ticks, and the alloc/free pair Dart
//! uses for ownership-transferring response buffers.
//!
//! Layout discipline (mirrors relic_native abi.zig): field order is frozen,
//! extensions append at the tail, and test/abi_tick_layout_test.dart holds
//! the Dart mirror struct to the same sizes.

const std = @import("std");

pub const HeaderSlot = extern struct {
    /// Offset into `head` where the header name starts.
    name_off: u32,
    /// Interned name id, or -1 for a name outside the table. The name runs
    /// from `name_off` to the colon (the value side carries the rest).
    name_id: i32,
    /// Offset into `head` where the trimmed value starts.
    value_off: u32,
    value_len: u32,
};

/// The small values of an exchange in one word, the first field of
/// ExchangeView. Dart reads the same bits with one load.
pub const ExchangeBits = packed struct(u64) {
    /// Method id (see the method table in conn.zig, step 2).
    method: u8,
    /// 0 = HTTP/1.0, 1 = HTTP/1.1.
    version: u8,
    remote_port: u16,
    local_port: u16,
    keep_alive: bool,
    /// The body was not read inline. Dart pulls it with read_chunk.
    body_streamed: bool,
    /// Dart keeps two flags of its own here, in its copy of the word.
    dart: u2 = 0,
    /// `remote_addr` holds the 16 bytes of an IPv6 address, not the 4 of
    /// an IPv4 one.
    remote_v6: bool,
    /// Reactor slot of the connection (memo key for Dart).
    slot: u11 = 0,
};

comptime {
    std.debug.assert(@bitOffsetOf(ExchangeBits, "method") == 0);
    std.debug.assert(@bitOffsetOf(ExchangeBits, "version") == 8);
    std.debug.assert(@bitOffsetOf(ExchangeBits, "remote_port") == 16);
    std.debug.assert(@bitOffsetOf(ExchangeBits, "local_port") == 32);
    std.debug.assert(@bitOffsetOf(ExchangeBits, "keep_alive") == 48);
    std.debug.assert(@bitOffsetOf(ExchangeBits, "body_streamed") == 49);
    std.debug.assert(@bitOffsetOf(ExchangeBits, "dart") == 50);
    std.debug.assert(@bitOffsetOf(ExchangeBits, "remote_v6") == 52);
    std.debug.assert(@bitOffsetOf(ExchangeBits, "slot") == 53);
}

/// What Dart sees for one exchange. Offsets are into `head`. Pointers are
/// borrowed: valid only until Dart's next tick or its respond* call.
pub const ExchangeView = extern struct {
    bits: ExchangeBits,
    /// 4 or 16 bytes, network order, zeros after.
    remote_addr: [16]u8,
    head: [*]const u8,
    head_len: u32,
    target_off: u32,
    target_len: u32,
    header_count: u32,
    headers: [*]const HeaderSlot,
    /// Inline body pointer, or null when the body streams. When null,
    /// `body_len` is the declared Content-Length (0 = chunked/unknown).
    body: ?[*]const u8,
    body_len: u64,
    /// Set when the peer went away while the exchange was parked in Dart.
    peer_gone: u8 = 0,
    /// A write of the streamed response failed.
    write_failed: u8 = 0,
    /// Outbound chunks written so far, for Dart's flow control.
    chunks_written: u32 = 0,
    /// The connection's write buffer while it is empty. Dart encodes a
    /// response that fits straight into it and answers with
    /// respond_inline. Null when the buffer holds bytes.
    scratch: ?[*]u8 = null,
    scratch_cap: u32 = 0,
    /// Pong frames received, for a WebSocket ping timer.
    ws_pongs: u32 = 0,
    /// Offset in the response head of a Date value for this side to stamp
    /// at send time; 0 when the response carries its own Date.
    date_off: u32 = 0,
    // --- server_native append-only tail ---
    /// Request id (diagnostics, shim correlation).
    request_id: u64,
    /// The connection arrived over TLS.
    tls: bool,
};

/// What reactor_tick returns over the C ABI. Dart reads the same bits.
pub const TickResult = packed struct(u32) {
    /// Exchanges written to `out`, at most `max`.
    count: u31,
    /// The tick left work behind (ready exchanges that did not fit,
    /// in-flight loop work). The next tick should come without a wait.
    pending: bool,

    pub fn pack(count: u31, pending: bool) u32 {
        const result: TickResult = .{ .count = count, .pending = pending };
        return @bitCast(result);
    }

    pub fn unpack(word: u32) TickResult {
        return @bitCast(word);
    }
};

comptime {
    std.debug.assert(@bitOffsetOf(TickResult, "count") == 0);
    std.debug.assert(@bitOffsetOf(TickResult, "pending") == 31);
    // Dart reads remote_addr as two 64-bit words, aligned to 8.
    std.debug.assert(@offsetOf(ExchangeView, "remote_addr") % 8 == 0);
    std.debug.assert(@sizeOf(HeaderSlot) == 16);
    std.debug.assert(@sizeOf(ExchangeView) == 120);
    std.debug.assert(@offsetOf(ExchangeView, "request_id") == 104);
    std.debug.assert(@offsetOf(ExchangeView, "tls") == 112);
}

/// Allocates `len` bytes Dart can hand to respond/write_chunk (ownership
/// transfers to native) or receive from read_chunk (Dart frees with
/// freeBytes). Null for len == 0 or allocation failure.
pub fn allocBytes(len: usize) ?[*]u8 {
    if (len == 0) return null;
    const slice = std.heap.c_allocator.alloc(u8, len) catch return null;
    return slice.ptr;
}

/// Frees a buffer from allocBytes. Null is a no-op, matching the null
/// guards on the existing FFI exports.
pub fn freeBytes(ptr: ?[*]u8, len: usize) void {
    const p = ptr orelse return;
    if (len == 0) return;
    std.heap.c_allocator.free(p[0..len]);
}

test "tick ABI layout is the size the Dart mirror records" {
    try std.testing.expectEqual(@as(usize, 16), @sizeOf(HeaderSlot));
    try std.testing.expectEqual(@as(usize, 120), @sizeOf(ExchangeView));
    try std.testing.expectEqual(@as(usize, 104), @offsetOf(ExchangeView, "request_id"));
    try std.testing.expectEqual(@as(usize, 112), @offsetOf(ExchangeView, "tls"));
    try std.testing.expectEqual(@as(usize, 8), @offsetOf(ExchangeView, "remote_addr"));
    try std.testing.expectEqual(@as(usize, 56), @offsetOf(ExchangeView, "body"));
    try std.testing.expectEqual(@as(usize, 80), @offsetOf(ExchangeView, "scratch"));
}

test "TickResult packs count and pending" {
    try std.testing.expectEqual(@as(u32, 0), TickResult.pack(0, false));
    try std.testing.expectEqual(@as(u32, 5), TickResult.pack(5, false));
    try std.testing.expectEqual(@as(u32, 0x8000_0005), TickResult.pack(5, true));
    const unpacked = TickResult.unpack(0x8000_0005);
    try std.testing.expectEqual(@as(u31, 5), unpacked.count);
    try std.testing.expectEqual(true, unpacked.pending);
}

test "allocBytes/freeBytes round-trip and null guards" {
    try std.testing.expectEqual(@as(?[*]u8, null), allocBytes(0));
    freeBytes(null, 0); // no-op, mirrors FFI null guards
    freeBytes(null, 64); // no-op
    const ptr = allocBytes(64) orelse return error.TestUnexpectedResult;
    defer freeBytes(ptr, 64);
    @memset(ptr[0..64], 0xAB);
    try std.testing.expectEqual(@as(u8, 0xAB), ptr[0]);
    try std.testing.expectEqual(@as(u8, 0xAB), ptr[63]);
}
