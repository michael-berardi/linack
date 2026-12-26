#!/usr/bin/env bash
# Measures the times in docs/BENCHMARKS.md: medians in milliseconds on the clock, including the start of the command itself.
# Usage: bench/bench.sh [BINARY] [RUNS]
set -euo pipefail
L="${1:-$(dirname "$0")/../.clack-out/linack}"; N="${2:-15}"
export LINACK_NO_UPDATE_CHECK=1
if "$L" status >/dev/null; then echo "stop the warm microVM first: linack stop" >&2; exit 1; fi
"$L" pull -q alpine:3.20 >/dev/null
measure() {
  local label="$1"; shift
  for _ in $(seq "$N"); do perl -MTime::HiRes=time -e '$t = time; system(@ARGV) == 0 or die "failed"; printf "%.1f\n", (time - $t) * 1000' "$@" 2>/dev/null | tail -1; done | sort -n | awk -v l="$label" '{ v[NR] = $1 } END { printf "%-44s %8.1f ms  (%.1f to %.1f)\n", l, v[int((NR + 1) / 2)], v[1], v[NR] }'
}
measure "cold container, no network" "$L" run --rm --network none alpine:3.20 true
measure "cold container" "$L" run --rm alpine:3.20 true
"$L" info | grep 'rosetta *installed' >/dev/null && { "$L" pull -q --platform linux/amd64 alpine:3.20 >/dev/null; measure "cold container, x86-64" "$L" run --rm --platform linux/amd64 alpine:3.20 true; }
"$L" start
trap '"$L" stop' EXIT
measure "warm container" "$L" run --rm alpine:3.20 true
measure "warm container, x86-64" "$L" run --rm --platform linux/amd64 alpine:3.20 true
measure "command in the warm microVM" "$L" exec true
