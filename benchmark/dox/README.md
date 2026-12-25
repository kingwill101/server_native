# HttpArena-shaped benchmark (server_native vs dox)

> Superseded as the cross-server comparison by the exact HttpArena harness
> in [../http_arena/README.md](../http_arena/README.md). Kept as the earlier
> local gcannon measurement history.

`server.dart` mirrors the routes of the HttpArena dox harness
(`frameworks/dox/lib/app/http/controllers/`) so `server_native` can be
measured against `dox_http_server` with the same external load
generators HttpArena uses (gcannon for HTTP/1.1 raw templates, wrk for
TLS/static, h2load for HTTP/2). The research this is based on is in the
session record; key references:

- Dox design rationale: <https://dartondox.dev/blog/why-a-dart-http-server>
- HttpArena profiles: `scripts/lib/profiles.sh` in
  <https://github.com/http-arena/HttpArena> (cloned to `/tmp/HttpArena`
  during development; re-clone there if you need the exact shapes)
- Dox harness controllers: `frameworks/dox/lib/app/http/controllers/`

## Modes

| `--mode` | Transport |
|---|---|
| `direct` | `NativeHttpServer.bind(nativeCallback: true)` — direct FFI callback |
| `bridge` | `NativeHttpServer.bind(nativeCallback: false)` — bridge socket/frames |
| `io` | `dart:io` `HttpServer.bind` — baseline |

## Profiles

| Profile | gcannon shape | HttpArena equivalent |
|---|---|---|
| `baseline` | mixed GET / POST Content-Length / POST chunked raw rotation, `-p 1` | `baseline` (4096 conns upstream) |
| `async` | `GET /delay/10`, connections held, `-p 1`, 10s | `async` (32000 conns upstream; ceiling = conns/0.010) |
| `pipeline` | `GET /pipeline` -> `ok`, `-p 16` | blog pipelined row (no current HttpArena H1 profile; approximation) |
| `json` | `GET /json/50?m=1` | legacy `json-tls` GET shape; upstream `json` is now a POST transform |
| `echo100k` | POST /echo, 100 KB up/back | `8gbit` body size (upstream is TLS + paced via wrk/zrk) |
| `baseline-h2c` | h2load, GET /baseline2, 256 conns x32 streams | `baseline-h2c` |
| `json-tls` | wrk over HTTPS, GET /json/50?m=1 (gcannon HTTPS needs kTLS) | `json-tls` (GET shape; upstream now POST transform) |

Excluded for now: TLS profiles beyond `json-tls` (`static-tls`,
`8gbit` — needs paced load), HTTP/2-over-TLS and
`static-h2`/`json-h2c` profiles, H3, WebSocket, gRPC, `async-db` /
`fortunes` (need Postgres), and the `json` POST-transform profile.
Dox absolute references (HttpArena, 2026-12-16, 64-core): baseline
2,899,735 rps @4096c; async-delay 1,704,278 @32000c; baseline-h2c
12,218,079 @1024c. Do not compare this host's numbers to those
absolutes — compare modes against each other and against dox run
under the same local pinning.

## Local scaling and methodology

This host has 8 logical CPUs, so the full HttpArena cpuset
(server 32 physical cores) is impossible. Defaults follow the dox
blog A/B instead:

- Server pinned with `taskset` to 2 cores (`SERVER_CPUS=0,1`)
- gcannon pinned to the remaining cores (`LOAD_CPUS=2-7`)
- One 2s warm-up run (discarded), then `RUNS=3` measured runs;
  report best-of-3 (HttpArena aggregation)
- Connection counts scaled down (`BASELINE_CONNS=1024`,
  `ASYNC_CONNS=8000`) — override via env for closer-to-upstream shapes
- Server runs under `dart run` (JIT) until AOT native-asset bundling
  works without `LD_PRELOAD` (see the native_prebuilt migration)

## Tools

Neither gcannon nor wrk is installed system-wide by this repo. Build
them locally (HttpArena's setup docs,
`site/content/docs/running-locally/setup.md`):

```bash
git clone https://github.com/MDA2AV/gcannon /tmp/gcannon-src
make -C /tmp/gcannon-src -j"$(nproc)"   # needs liburing-dev

git clone https://github.com/wg/wrk /tmp/wrk
make -C /tmp/wrk -j"$(nproc)" WITH_OPENSSL=/usr  # needs openssl headers

# h2load (nghttp2): needs cmake, libev, openssl. The ngtcp2/urlparse
# submodule must be present under third-party/urlparse.
cmake -S /tmp/nghttp2-src -B /tmp/nghttp2-build -DCMAKE_BUILD_TYPE=Release \
  -DENABLE_APP=ON -DWITH_LIBEV=ON -DENABLE_EXAMPLES=OFF
cmake --build /tmp/nghttp2-build -j"$(nproc)" --target h2load
```

`run.sh` looks for gcannon at `$GCANNON`, then
`/tmp/gcannon-src/gcannon`, then `PATH`.

## Run

```bash
benchmark/dox/run.sh baseline direct
benchmark/dox/run.sh baseline bridge
benchmark/dox/run.sh baseline io
benchmark/dox/run.sh async direct
```

Raw gcannon `--json` output per run lands in `benchmark/dox/results/`
(git-ignored). The server log for each invocation is preserved there
too.

## Snapshot results (2026-12-17, this host)

Best-of-3, 10s runs, server pinned to 2 cores, gcannon on the other
6, JIT (`dart run`), i7-10510U / 8 logical CPUs / Dart 3.14.2 /
kernel 7.3.4. Zero 5xx in every run below.

| Profile | dart:io | direct | bridge | direct/io |
|---|---:|---:|---:|---:|
| baseline (1024 conns, mixed GET/POST) | 16,035 | 8,085 | 5,472 | 50% |
| async (8000 conns, GET /delay/10) | 14,501 | 7,982 | 4,644 | 55% |
| json (512 conns, GET /json/50) | 2,724 | 2,747 | 1,749 | 101% |
| pipeline (1024 conns x16) | 24,938 | 8,372 | 4,803 | 34% |
| echo100k (64 conns, 100 KB POST) | 4,868 | 2,227 | 1,428 | 46% |
| baseline-h2c (256 conns x32 streams, h2load) | n/a (no H2 in dart:io) | 5,158 | 3,891 | — |
| json-tls (512 conns, GET /json/50, wrk) | 563 | 1,303 | 955 | 231% |

The h2c row was measured while the host carried heavy unrelated
load (load average 20–75); direct-mode runs degraded across repeats
(5,158 → 1,209 → 76 rps) under that noise, so treat the h2c figures
as directional only and re-measure on a quiet host before citing
them. The same noise warning applies to the signal-batching change
in `tryPushResponse` (wake only on empty→nonempty transition):
landed and functionally tested, effect unmeasured.

These numbers are only meaningful relative to each other on this
host — the server is a single Dart isolate plus Zig connection
threads sharing 2 pinned cores in JIT mode. Dox/HttpArena absolutes
(64-core, AOT, external generators) are not comparable; see
methodology above.

Follow-up probes (2026-12-17, same pinning, direct mode):

- AOT (`dart build cli` bundle): baseline 7,051 rps, async 6,785 rps —
  no faster than JIT (8,085 / 7,982). Dart code speed is not the limit.
- Server on 4 cores (gcannon on the other 4): baseline 4,352 rps,
  async 5,371 rps — worse. The ceiling is per-request cross-thread
  synchronization: Zig thread-per-connection workers plus a single
  Dart isolate decoding every frame. Likely next levers are fewer
  synchronization operations per frame and multi-isolate serving;
  neither is attempted yet.

Bugs found and fixed while producing this snapshot (all in the Zig
transport, all previously surfacing as HTTP 500s under burst load):

1. Request queue (256 slots) failed requests with `QueueFull`
   instead of applying backpressure. Workers now block on a queue
   condition variable (`pushWait`); slots raised to 16,384 (the
   64 MiB byte cap still bounds memory).
2. Soft `NOFILE` of 1024 exhausted by per-request wake socketpairs
   (`WakeSignalFailed`) at a few hundred connections. The proxy now
   raises the soft limit to the hard limit at startup.
3. Pending-request admission was capped at 4,096, below held-
   connection workloads; raised to 65,536 (response byte budget and
   fd limit still bound memory).
