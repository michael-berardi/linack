#!/usr/bin/env bash
# Usage: bench/bench.sh [linack] [docker-context]. Supply a running stock context.
set -euo pipefail
L="${1:-$(dirname "$0")/../.clack-out/linack}"
context=${2:-}
# Refuse loaded runs, even when setup itself (downloads or unpacking) caused the load.
quiet() {
    local load
    load=$(sysctl -n vm.loadavg | awk '{print $2}')
    awk -v n="$load" 'BEGIN {exit !(n ~ /^[0-9.]+$/ && n < 4)}' || {
        echo "Load $load: wait for a quiet Mac (one-minute load below 4) and retry." >&2; exit 1;
    }
}
quiet
# Pull into a disposable cache. A temporary profile alone does not isolate image eviction.
T=$(mktemp -d)
export LINACK_NO_UPDATE_CHECK=1 LINACK_DATA_DIR="$T/data" LINACK_CACHE_DIR="$T/cache" LINACK_CONFIG_DIR="$T/config"
cleanup() { "$L" vm stop >/dev/null 2>&1 || true; rm -rf "$T"; }
trap cleanup EXIT
clack build --release "$(dirname "$0")/time.cl" -o "$T/time"
"$L" --version; sw_vers -productVersion
if [ -n "$context" ]; then
    docker --context "$context" version --format 'Docker {{.Server.Version}}'
    docker --context "$context" info --format 'CPUs {{.NCPU}}, RAM {{.MemTotal}} bytes'
fi
# Outside the sample: fetch both platforms and check that neither runtime
# needs a pull when switching architectures. Never start or stop the other VM.
for arch in arm64 amd64; do
    "$L" pull --platform "linux/$arch" alpine:3
    if [ -n "$context" ]; then docker --context "$context" pull --platform "linux/$arch" alpine:3; fi
done
for arch in arm64 amd64; do
    "$L" run --rm --pull never --cold --platform "linux/$arch" alpine:3 true
    if [ -n "$context" ]; then docker --context "$context" run --rm --pull never --platform "linux/$arch" alpine:3 true; fi
done
run() {
    local arch=$1 cpu=aarch64; shift
    if [ "$arch" = amd64 ]; then cpu=x86_64; fi
    quiet
    echo "$arch: $*" >>"$T/results"
    "$T/time" 11 "$cpu" "$@" --pull never --platform "linux/$arch" alpine:3 uname -m >>"$T/results"
}
for arch in arm64 amd64; do run "$arch" "$L" run --rm --cold; done
echo 'Start VM' >>"$T/results"
"$T/time" 1 - "$L" start >>"$T/results"
"$L" status >>"$T/results"
for arch in arm64 amd64; do
    run "$arch" "$L" run --rm
    if [ -n "$context" ]; then run "$arch" docker --context "$context" run --rm; fi
done
quiet
cat "$T/results"
