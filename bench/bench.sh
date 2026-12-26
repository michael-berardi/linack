#!/usr/bin/env bash
# Usage: bench/bench.sh [linack] [docker-context]. Pre-pull alpine:3 for both architectures in each runtime.
set -euo pipefail
L="${1:-$(dirname "$0")/../.clack-out/linack}"
T=$(mktemp -d); export LINACK_NO_UPDATE_CHECK=1 LINACK_DATA_DIR="$T/data"
cleanup() { "$L" stop >/dev/null 2>&1 || true; rm -rf "$T"; }
trap cleanup EXIT
clack build --release "$(dirname "$0")/time.cl" -o "$T/time"
run() {
    local arch=$1 cpu=aarch64; shift
    if [ "$arch" = amd64 ]; then cpu=x86_64; fi
    echo "$arch: $*"
    "$T/time" 11 "$cpu" "$@" --platform "linux/$arch" alpine:3 uname -m
}
for arch in arm64 amd64; do run "$arch" "$L" run --rm --cold; done
echo 'Start VM'
"$T/time" 1 - "$L" start
for arch in arm64 amd64; do
    run "$arch" "$L" run --rm
    if [ -n "${2:-}" ]; then run "$arch" docker --context "$2" run --rm; fi
done
