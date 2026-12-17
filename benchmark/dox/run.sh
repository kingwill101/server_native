#!/usr/bin/env bash
# HttpArena-shaped driver for benchmark/dox/server.dart.
#
# Mirrors HttpArena's gcannon invocations profile by profile, scaled to
# this host class (8 logical CPUs): the server is pinned to 2 cores
# (the dox blog A/B shape) and the load generator runs on the rest.
# HttpArena proper pins the server to 32 physical cores; numbers from
# this script are comparable across modes on the same host, not to
# HttpArena leaderboard absolutes.
#
# Usage:
#   benchmark/dox/run.sh <profile> [mode]
#   profile: baseline | async | pipeline | json | echo100k
#   mode:    direct | bridge | io        (default: direct)
#
# Env overrides:
#   GCANNON=/path/to/gcannon   (default: $GCANNON, /tmp/gcannon-src/gcannon, PATH)
#   SERVER_CPUS=0,1  LOAD_CPUS=2-7  PORT=18080  HOST=127.0.0.1
#   RUNS=3  DURATION=10s  BASELINE_CONNS=1024  ASYNC_CONNS=8000
#   JSON_CONNS=512  ECHO_CONNS=64  LOAD_THREADS=4
#
# Results (raw gcannon --json per run) land in benchmark/dox/results/.
set -euo pipefail

PROFILE="${1:?usage: run.sh <baseline|async|pipeline|json|echo100k> [direct|bridge|io]}"
MODE="${2:-direct}"
HOST="${HOST:-127.0.0.1}"
PORT="${PORT:-18080}"
SERVER_CPUS="${SERVER_CPUS:-0,1}"
LOAD_CPUS="${LOAD_CPUS:-2-7}"
RUNS="${RUNS:-3}"
DURATION="${DURATION:-10s}"
LOAD_THREADS="${LOAD_THREADS:-4}"
SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
REQUESTS="$SCRIPT_DIR/requests"
RESULTS="$SCRIPT_DIR/results"
mkdir -p "$RESULTS"

# The server needs several fds per connection (client socket + wake
# socketpair per in-flight request in native modes); the shell's soft
# NOFILE (often 1024) would cap the benchmark, not the server. Native
# modes also raise the limit in-process (ProxyServer.raiseFileLimit);
# this keeps the io baseline comparable.
ulimit -n "$(ulimit -Hn)" 2>/dev/null || true

GCANNON_BIN="${GCANNON:-}"
if [ -z "$GCANNON_BIN" ]; then
  if [ -x /tmp/gcannon-src/gcannon ]; then
    GCANNON_BIN=/tmp/gcannon-src/gcannon
  else
    GCANNON_BIN="$(command -v gcannon || true)"
  fi
fi
if [ -z "$GCANNON_BIN" ] || [ ! -x "$GCANNON_BIN" ]; then
  echo "gcannon not found: build it (see benchmark/dox/README.md) or set GCANNON=" >&2
  exit 1
fi

# 100 KB echo template, generated once (mirrors HttpArena's 8gbit shape:
# 100 KB up, same 100 KB back over POST /echo).
ECHO_RAW="$REQUESTS/echo100k.raw"
if [ ! -f "$ECHO_RAW" ]; then
  python3 - "$ECHO_RAW" <<'PY'
import sys
body = b"a" * 102400
head = (b"POST /echo HTTP/1.1\r\nHost: localhost:8080\r\n"
        b"Content-Length: " + str(len(body)).encode() + b"\r\n\r\n")
open(sys.argv[1], "wb").write(head + body)
PY
fi

case "$PROFILE" in
  baseline)
    RAW="$REQUESTS/get.raw,$REQUESTS/post_cl.raw,$REQUESTS/post_chunked.raw"
    CONNS="${BASELINE_CONNS:-1024}"; PIPE=1 ;;
  async)
    RAW="$REQUESTS/async-delay.raw"
    CONNS="${ASYNC_CONNS:-8000}"; PIPE=1 ;;
  pipeline)
    RAW="$REQUESTS/pipeline.raw"
    CONNS="${BASELINE_CONNS:-1024}"; PIPE=16 ;;
  json)
    RAW="$REQUESTS/json-get.raw"
    CONNS="${JSON_CONNS:-512}"; PIPE=1 ;;
  echo100k)
    RAW="$ECHO_RAW"
    CONNS="${ECHO_CONNS:-64}"; PIPE=1 ;;
  baseline-h2c)
    RAW=""
    CONNS="${H2_CONNS:-256}"; PIPE=1 ;;
  json-tls)
    RAW="$REQUESTS/json-get.raw"
    CONNS="${JSON_CONNS:-512}"; PIPE=1 ;;
  *)
    echo "unknown profile: $PROFILE" >&2
    exit 1 ;;
esac

# HTTP/2 profiles need the h2c server mode and the h2load tool.
SERVER_HTTP2_ARG=""
SERVER_TLS_ARGS=""
SCHEME="http"
if [ "$PROFILE" = "json-tls" ]; then
  SCHEME="https"
  TLS_CERT="${TLS_CERT:-$SCRIPT_DIR/../../zig/src/testdata/tls-cert.pem}"
  TLS_KEY="${TLS_KEY:-$SCRIPT_DIR/../../zig/src/testdata/tls-key.pem}"
  SERVER_TLS_ARGS="--tls-cert=$TLS_CERT --tls-key=$TLS_KEY"
  WRK_BIN="${WRK:-}"
  if [ -z "$WRK_BIN" ]; then
    if [ -x /tmp/wrk/wrk ]; then
      WRK_BIN=/tmp/wrk/wrk
    else
      WRK_BIN="$(command -v wrk || true)"
    fi
  fi
  if [ -z "$WRK_BIN" ] || [ ! -x "$WRK_BIN" ]; then
    echo "wrk not found: build it (see benchmark/dox/README.md) or set WRK=" >&2
    exit 1
  fi
fi
H2LOAD_BIN=""
if [ "$PROFILE" = "baseline-h2c" ]; then
  SERVER_HTTP2_ARG="--http2"
  H2LOAD_BIN="${H2LOAD:-}"
  if [ -z "$H2LOAD_BIN" ]; then
    if [ -x /tmp/nghttp2-build/src/h2load ]; then
      H2LOAD_BIN=/tmp/nghttp2-build/src/h2load
    else
      H2LOAD_BIN="$(command -v h2load || true)"
    fi
  fi
  if [ -z "$H2LOAD_BIN" ] || [ ! -x "$H2LOAD_BIN" ]; then
    echo "h2load not found: build it (see benchmark/dox/README.md) or set H2LOAD=" >&2
    exit 1
  fi
fi

STAMP="$(date +%Y%m%d-%H%M%S)"
LOG="$RESULTS/server-$MODE-$PROFILE-$STAMP.log"
echo "starting server: mode=$MODE port=$PORT cpus=$SERVER_CPUS (log: $LOG)"
# setsid: the server must die as a process group. `dart run` spawns the
# real server as a child dartvm; killing only the wrapper orphans it, and
# an orphaned server on the same port (SO_REUSEPORT) silently joins the
# next run's load. Group-kill on cleanup, escalating to SIGKILL.
setsid taskset -c "$SERVER_CPUS" dart run "$SCRIPT_DIR/server.dart" \
  --mode="$MODE" --host="$HOST" --port="$PORT" $SERVER_HTTP2_ARG $SERVER_TLS_ARGS >"$LOG" 2>&1 &
SERVER_PID=$!
cleanup() {
  kill -TERM -- "-$SERVER_PID" 2>/dev/null || true
  for _ in 1 2 3 4 5; do
    kill -0 "$SERVER_PID" 2>/dev/null || break
    sleep 1
  done
  kill -KILL -- "-$SERVER_PID" 2>/dev/null || true
  wait "$SERVER_PID" 2>/dev/null || true
}
trap cleanup EXIT

for _ in $(seq 1 120); do
  if grep -q '^READY' "$LOG" 2>/dev/null; then break; fi
  if ! kill -0 "$SERVER_PID" 2>/dev/null; then
    echo "server exited early; log:" >&2
    cat "$LOG" >&2
    exit 1
  fi
  sleep 1
done
grep -q '^READY' "$LOG" || { echo "server did not become READY; log:" >&2; cat "$LOG" >&2; exit 1; }
cat "$LOG"

run_gcannon() {
  local tag="$1" dur="$2"
  local out="$RESULTS/$PROFILE-$MODE-$tag-$STAMP.json"
  echo "gcannon profile=$PROFILE mode=$MODE conns=$CONNS pipe=$PIPE dur=$dur -> $out"
  taskset -c "$LOAD_CPUS" "$GCANNON_BIN" "$SCHEME://$HOST:$PORT" \
    --raw "$RAW" -c "$CONNS" -t "$LOAD_THREADS" -d "$dur" -p "$PIPE" \
    --json > "$out" 2>"$out.stderr" || true
  python3 - "$out" <<'PY'
import json, sys
raw = open(sys.argv[1]).read()
try:
    d = json.loads(raw)
except Exception:
    print(raw[:2000]); sys.exit(0)
def find_rps(obj):
    if isinstance(obj, dict):
        for k in ("rps", "requests_per_second", "req_per_sec", "throughput"):
            if k in obj and isinstance(obj[k], (int, float)):
                return obj[k]
        for v in obj.values():
            r = find_rps(v)
            if r is not None:
                return r
    elif isinstance(obj, list):
        for v in obj:
            r = find_rps(v)
            if r is not None:
                return r
    return None
rps = find_rps(d)
print(f"rps={rps}")
if isinstance(d, dict):
    print("requests:", d.get("requests"), "responses:", d.get("responses"))
    print("status:", d.get("status"))
    print("errors:", d.get("errors"))
    lat = d.get("latency_us") or {}
    if lat:
        print("latency_us p50/p99:", lat.get("p50"), lat.get("p99"))
PY
}

run_wrk() {
  local tag="$1" dur="$2"
  local out="$RESULTS/$PROFILE-$MODE-$tag-$STAMP.txt"
  echo "wrk profile=$PROFILE mode=$MODE conns=$CONNS dur=$dur -> $out"
  timeout "$(( ${dur%s} + 30 ))" taskset -c "$LOAD_CPUS" "$WRK_BIN" \
    -d "$dur" -c "$CONNS" -t "$LOAD_THREADS" \
    "https://$HOST:$PORT/json/50?m=1" > "$out" 2>&1 || true
  python3 - "$out" <<'PY'
import re, sys
text = open(sys.argv[1]).read()
m = re.search(r"Requests/sec:\s+([\d.]+)", text)
print(f"rps={m.group(1) if m else 'unparsed'}")
for line in text.splitlines():
    if "requests in" in line or "Socket errors" in line or "Non-2xx" in line:
        print(line.strip())
if not m:
    print(text[:1200])
PY
}

run_h2load() {
  local tag="$1" dur="$2"
  local out="$RESULTS/$PROFILE-$MODE-$tag-$STAMP.txt"
  local dur_secs="${dur%s}"
  echo "h2load profile=$PROFILE mode=$MODE conns=$CONNS streams=${H2_STREAMS:-32} dur=$dur -> $out"
  timeout "$((dur_secs + 30))" taskset -c "$LOAD_CPUS" "$H2LOAD_BIN" \
    -D "$dur_secs" --warm-up-time=2 -c "$CONNS" -t "$LOAD_THREADS" \
    -m "${H2_STREAMS:-32}" \
    "http://$HOST:$PORT/baseline2?a=13&b=42" > "$out" 2>&1 || true
  python3 - "$out" <<'PY'
import re, sys
text = open(sys.argv[1]).read()
m = re.search(r"finished in ([\d.]+)s, ([\d.]+) req/s", text)
if m:
    print(f"rps={float(m.group(2)):.2f} elapsed={m.group(1)}s")
else:
    print(text[:1500])
for line in text.splitlines():
    if line.startswith("requests:") or line.startswith("status codes"):
        print(line)
PY
}

# Warm-up (discarded): absorbs JIT + hook + accept-queue warmup.
if [ "$PROFILE" = "baseline-h2c" ]; then
  run_h2load warmup 2s
elif [ "$PROFILE" = "json-tls" ]; then
  run_wrk warmup 2s
else
  run_gcannon warmup 2s
fi

BEST=0
for i in $(seq 1 "$RUNS"); do
  if [ "$PROFILE" = "baseline-h2c" ]; then
    run_h2load "run$i" "$DURATION"
  elif [ "$PROFILE" = "json-tls" ]; then
    run_wrk "run$i" "$DURATION"
  else
    run_gcannon "run$i" "$DURATION"
  fi
done

echo "done. raw results in $RESULTS (profile=$PROFILE mode=$MODE stamp=$STAMP)"
