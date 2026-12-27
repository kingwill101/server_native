#!/usr/bin/env python3
"""Convert `perf script` output to folded stacks (flamegraph format).

Usage: perf script -i perf.data | python3 tool/perf_fold.py > folded.txt
       python3 tool/perf_fold.py perf-script.txt > folded.txt

Each output line is `root;...;leaf count` with repeated stacks
aggregated, ready for flamegraph.pl or manual inspection with `sort -nr`.
"""

import collections
import re
import sys

HEADER = re.compile(r"^(\S+)\s+(\d+)\s+\[\d+\]\s+[\d.]+:\s*(.*)$")
FRAME = re.compile(r"^\s*([0-9a-f]+)\s+(.+?)\s+\(([^()]*)\)\s*$")


def main() -> int:
    if len(sys.argv) > 2:
        print(__doc__, file=sys.stderr)
        return 64
    lines = (
        open(sys.argv[1], encoding="utf-8", errors="replace")
        if len(sys.argv) == 2
        else sys.stdin
    )
    stacks = collections.Counter()
    frames = []

    def flush():
        if frames:
            # perf script prints leaf first; folded format is root-first.
            stacks[";".join(reversed(frames))] += 1
            frames.clear()

    for line in lines:
        line = line.rstrip("\n")
        if not line.strip():
            flush()
            continue
        if line.startswith("#"):
            continue
        header = HEADER.match(line)
        if header:
            flush()
            # The leaf frame rides on the header line after the colon.
            match = FRAME.match(header.group(3))
            if match:
                frames.append(match.group(2).strip())
            continue
        match = FRAME.match(line)
        if match:
            frames.append(match.group(2).strip())
    flush()
    out = sys.stdout
    for stack, count in stacks.most_common():
        out.write(f"{stack} {count}\n")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
