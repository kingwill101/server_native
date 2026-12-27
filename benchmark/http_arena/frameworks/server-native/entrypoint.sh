#!/bin/sh
# server_native binds with shared:true, which sets SO_REUSEPORT in the Zig
# listener itself, so N processes can share one port without an LD_PRELOAD
# shim. Each process is a single Dart isolate (direct FFI callback mode);
# the kernel distributes connections across them.
n="${WORKERS:-$(nproc)}"
port="${PORT:-8080}"
echo "[server-native] spawning $n server_native processes on port $port (nproc=$n)"

for i in $(seq 1 $((n - 1))); do
    /server/bin/benchmark_http_server "$port" &
done

# Last worker runs in the foreground as PID 1 so Docker signals reach it.
exec /server/bin/benchmark_http_server "$port"
