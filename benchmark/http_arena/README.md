# HttpArena (exact) — server_native vs the other Dart servers

This is the exact benchmark from [HttpArena](https://github.com/http-arena/HttpArena)
(the harness behind the Dox article "Why we rewrote the Dox HTTP server in
Dart", which compares the Dart entries `dart-io`, `dart-zig`, `dox`, and
`fletch` on http-arena.com). No reimplementation: the arena's own
`scripts/validate.sh` and `scripts/benchmark-lite.sh` (the `HOST_PROFILE=lite`
host profile the arena ships for local machines — Docker load generators, no
CPU pinning) drive a `frameworks/server-native` entry built and run exactly
like theirs.

`benchmark/dox/` alongside this is an earlier mirrored-profile harness built
before this exact-harness setup existed. Its numbers are local-only history;
this directory is the canonical cross-server comparison.

## Run it

```bash
benchmark/http_arena/run.sh server-native dart-io dox fletch -- baseline,limited-conn,json-comp
```

The script clones HttpArena at a pinned commit into `.http-arena/` (gitignored),
copies in `frameworks/server-native/` from here, syncs this package's runtime
files (`lib/`, `hook/`, `binary/`, Zig sources) into the entry, and runs the
arena scripts unmodified. Results land in `.http-arena/results-hosts/lite/`.

Needs Docker. The image builds with `dart build cli` (the hook bundles the
prebuilt `binary/linux-x64/libserver_native_zig.so`); the entry listens on
8080 with `shared: true` (SO_REUSEPORT in the Zig listener), one process per
core from the entrypoint, matching the arena's `dart-io` entry model.

## Results (exact arena, lite host profile, this machine)

All four frameworks' benchmark runs exited 0; server-native served every
profile with zero 5xx responses.

`benchmark-lite.sh <fw> baseline,limited-conn,json-comp --save` — 512
connections, best of 3 runs, load generator sharing cores with the server
(lite rules), host also carrying unrelated background load, so treat as
directional. Absolute numbers move between runs on this rig (dox and
dart-io shifted substantially vs the previous run); within-run ratios are
the signal. Raw arena JSON in [results/](results/).

| Profile | dox | dart-io | fletch | server-native |
|---|---|---|---|---|
| baseline | 150,527 | 21,505 | 36,851 | 57,016 |
| limited-conn | 96,423 | 17,350 | 27,778 | 45,037 |
| json-comp | 26,828 | — (not subscribed) | 39,646 | 4,608 |

req/s, post tick-reactor refactor + lazy header fields (bridge transport
removed). server-native CPU/Mem at best run: baseline 382%/106MiB,
limited-conn 347%/212MiB, json-comp 446%/300MiB. Against the field:
baseline is ~265% of dart-io (second only to dox), limited-conn ~260% of
dart-io; json-comp remains the weak profile (~12% of fletch) — per-request
JSON build + gzip in the Dart handler dominates before transport costs
matter. Later commits (tick head byte-building, @memmove shifts, feed
pooling) are not yet reflected in these numbers.

## Entry contract

`frameworks/server-native/meta.json` subscribes to `baseline`,
`limited-conn`, and `json-comp`. Routes mirror the arena's `dart-io` entry
(same dataset payload code, `/data/dataset.json` as mounted by the runner),
plus gzip content-encoding on `/json/{count}` when the client accepts it
(`json-comp` requires it). TLS/H2/WS/DB families are not subscribed:
server_native serves them, but they are not part of this comparison yet.
