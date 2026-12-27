#!/usr/bin/env bash
# Run server_native through the exact HttpArena harness (the benchmark the
# Dox article used to compare Dart servers: frameworks dart-io, dart-zig,
# dox, fletch on http-arena.com).
#
# Clones HttpArena at a pinned commit into a scratch dir, drops in the
# frameworks/server-native entry from this directory plus a synced copy of
# this package, then drives the arena's own scripts unmodified:
#
#   benchmark/http_arena/run.sh [framework ...] [-- <profile[,profile...]>]
#
# Examples:
#   benchmark/http_arena/run.sh server-native
#   benchmark/http_arena/run.sh server-native dart-io dox -- baseline,limited-conn,json-comp
#
# With no frameworks it defaults to the Dart comparison set.
# Results land in $ARENA_DIR/results-hosts/lite/ (the arena's lite layout).
set -euo pipefail

PINNED_ARENA_COMMIT=aa20525dd534ede7037a5f61f7971c815b4b0e0a
ARENA_URL=https://github.com/http-arena/HttpArena.git

REPO_ROOT="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/../.." && pwd)"
ARENA_DIR="${HTTP_ARENA_DIR:-$REPO_ROOT/.http-arena}"
ENTRY_SRC="$REPO_ROOT/benchmark/http_arena/frameworks/server-native"

PROFILES=""
FRAMEWORKS=()
seen_sep=false
for arg in "$@"; do
  if [ "$seen_sep" = true ]; then
    PROFILES="$arg"
  elif [ "$arg" = "--" ]; then
    seen_sep=true
  else
    FRAMEWORKS+=("$arg")
  fi
done
[ ${#FRAMEWORKS[@]} -eq 0 ] && FRAMEWORKS=(server-native dart-io dox fletch)

if [ ! -d "$ARENA_DIR/.git" ]; then
  echo "[http_arena] cloning HttpArena into $ARENA_DIR"
  git clone --depth 1 "$ARENA_URL" "$ARENA_DIR"
fi
git -C "$ARENA_DIR" fetch --depth 1 origin "$PINNED_ARENA_COMMIT" >/dev/null 2>&1 || true
git -C "$ARENA_DIR" checkout -q "$PINNED_ARENA_COMMIT" 2>/dev/null \
  || echo "[http_arena] WARN: could not check out pinned $PINNED_ARENA_COMMIT; using current HEAD"

echo "[http_arena] syncing server-native entry + package"
ENTRY_DST="$ARENA_DIR/frameworks/server-native"
rm -rf "$ENTRY_DST"
mkdir -p "$ENTRY_DST/server_native"
cp "$ENTRY_SRC"/benchmark_http_server.dart \
   "$ENTRY_SRC"/meta.json "$ENTRY_SRC"/Dockerfile "$ENTRY_SRC"/entrypoint.sh \
   "$ENTRY_DST"/
# The checked-in manifest points back to the repository root for local
# analysis. The arena build context stages this package under server_native/.
sed 's#path: ../../../../#path: server_native#' \
  "$ENTRY_SRC/pubspec.yaml" > "$ENTRY_DST/pubspec.yaml"
chmod +x "$ENTRY_DST/entrypoint.sh"
# Runtime files only: the prebuilt lib in binary/ is what the hook bundles;
# zig/zig-pkg and caches are build-machine state and stay out.
cp "$REPO_ROOT/pubspec.yaml" "$REPO_ROOT/native_prebuilt.yaml" "$ENTRY_DST/server_native/"
cp -r "$REPO_ROOT/lib" "$REPO_ROOT/hook" "$REPO_ROOT/binary" "$ENTRY_DST/server_native/"
mkdir -p "$ENTRY_DST/server_native/zig"
cp -r "$REPO_ROOT/zig/src" "$REPO_ROOT/zig/include" "$ENTRY_DST/server_native/zig/"
cp "$REPO_ROOT"/zig/build.zig "$REPO_ROOT"/zig/build.zig.zon \
   "$REPO_ROOT"/zig/protocol_sources.zig "$REPO_ROOT"/zig/protocol_dependencies.zig \
   "$ENTRY_DST/server_native/zig/" 2>/dev/null || true

cd "$ARENA_DIR"
for fw in "${FRAMEWORKS[@]}"; do
  echo "[http_arena] === $fw: validate ==="
  ./scripts/validate.sh "$fw" || echo "[http_arena] WARN: $fw validation failed"
  echo "[http_arena] === $fw: benchmark-lite ${PROFILES:-<all lite profiles>} ==="
  if [ -n "$PROFILES" ]; then
    ./scripts/benchmark-lite.sh "$fw" "$PROFILES" --save \
      || echo "[http_arena] WARN: $fw benchmark failed"
  else
    ./scripts/benchmark-lite.sh "$fw" --save \
      || echo "[http_arena] WARN: $fw benchmark failed"
  fi
done
echo "[http_arena] results in $ARENA_DIR/results-hosts/lite/"
