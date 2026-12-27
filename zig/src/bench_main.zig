//! Zig-only bench CLI: serves canned responses (benchmark_mode) with
//! no Dart involved, so the tick reactor loop can be profiled in
//! isolation.
//!
//! Usage: PORT=18080 BENCH_MODE=1 server_native_bench
//! (Zig 0.16 std has no argv helper; env vars keep it tiny.)
const std = @import("std");
const abi = @import("abi.zig");
const abi_tick = @import("abi_tick.zig");
const proxy = @import("proxy.zig");
const reactor_mod = @import("reactor.zig");

const c = @cImport({
    @cInclude("unistd.h");
    @cInclude("time.h");
});

pub fn main() !void {
    const port_text: []const u8 = if (std.c.getenv("PORT")) |p| std.mem.span(p) else "18080";
    const mode_text: []const u8 = if (std.c.getenv("BENCH_MODE")) |m| std.mem.span(m) else "1";
    const port = std.fmt.parseInt(u16, port_text, 10) catch return error.InvalidPort;
    const mode = std.fmt.parseInt(u8, mode_text, 10) catch return error.InvalidMode;

    var config: abi.c.ServerNativeProxyConfig = std.mem.zeroes(abi.c.ServerNativeProxyConfig);
    const host = "127.0.0.1\x00";
    config.host = host.ptr;
    config.port = port;
    config.backlog = 4096;
    config.benchmark_mode = mode;

    var out_port: u16 = 0;
    const server = proxy.ProxyServer.create(&config, &out_port) orelse {
        std.debug.print("failed to create server\n", .{});
        return error.CreateFailed;
    };
    std.debug.print("bench server ready port={d} mode={d} tick=true\n", .{ out_port, mode });

    const reactor = reactor_mod.Reactor.create(server, 0) catch return error.ReactorFailed;
    server.registerReactor(reactor);
    const canned_keep_alive = "HTTP/1.1 200 OK\r\ncontent-type: application/json\r\ncontent-length: 42\r\nconnection: keep-alive\r\n\r\n{\"ok\":true,\"label\":\"server_native_direct\"}";
    const canned_close = "HTTP/1.1 200 OK\r\ncontent-type: application/json\r\ncontent-length: 42\r\nconnection: close\r\n\r\n{\"ok\":true,\"label\":\"server_native_direct\"}";
    var out_buf: [64]*abi_tick.ExchangeView = undefined;
    while (true) {
        const result = reactor.tick(10_000, &out_buf, out_buf.len);
        for (out_buf[0..result.count]) |view| {
            const keep_alive = view.bits.keep_alive;
            const resp: []const u8 = if (keep_alive) canned_keep_alive else canned_close;
            const data = abi_tick.allocBytes(resp.len) orelse continue;
            @memcpy(data[0..resp.len], resp);
            reactor_mod.Reactor.respond(view, data, resp.len, !keep_alive);
        }
    }
}
