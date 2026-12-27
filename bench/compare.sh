#!/usr/bin/env bash
# Two signed Linack binaries. No dependency on Docker. Each sample has its own
# cache, profile and bind directory. Keep boot assets out of timed commands.
set -euo pipefail
before=$1 after=$2
root=$(mktemp -d "${TMPDIR:-/tmp}/b.XXXXXX")
export LINACK_NO_UPDATE_CHECK=1
active=
cleanup() {
  if [ -n "$active" ]; then "$active" vm stop >/dev/null 2>&1 || :; fi
  rm -rf "$root"
}
trap cleanup EXIT
clack build --release "$(dirname "$0")/time.cl" -o "$root/time"
echo "$(sysctl -n machdep.cpu.brand_string) macOS $(sw_vers -productVersion) load $(sysctl -n vm.loadavg)"
for side in before after; do
  export LINACK_CACHE_DIR="$root/$side" LINACK_DATA_DIR="$root/data" LINACK_CONFIG_DIR="$root/config"
  mkdir -p "$LINACK_CACHE_DIR"
  if [ -n "${LINACK_BENCH_BOOT:-}" ]; then cp -R "$LINACK_BENCH_BOOT" "$LINACK_CACHE_DIR/boot"; fi
  "${!side}" init >/dev/null
  echo "$side bytes=$(stat -f %z "${!side}") boot_KiB=$(du -sk "$LINACK_CACHE_DIR/boot" | awk '{print $1}')"
done
mkdir "$root/ctx"
printf 'FROM alpine:3.20\nRUN echo build-bench >/out && head -c 65536 /etc/passwd >/data\n' >"$root/ctx/Dockerfile"
measure() {
  local output
  output=$("$root/time" 1 "$@")
  awk '/^median:/{print $2}' <<<"$output"
}
sample() {
  local side=$1 n=$2 path bin pull cold warm build bind pid rss guest fs disk
  bin=${!side}; path="$root/${side:0:1}$n"
  export LINACK_CACHE_DIR="$path/c" LINACK_DATA_DIR="$path/d" LINACK_CONFIG_DIR="$path/config"
  mkdir -p "$path/c" "$path/bind"
  cp -Rc "$root/$side/boot" "$path/c/boot"
  pull=$(measure - "$bin" pull alpine:3.20)
  fs=$(du -sk "$path/c/oci/rootfs" | awk '{print $1}')
  cold=$(measure aarch64 "$bin" run --rm --cold alpine:3.20 uname -m)
  active=$bin
  "$bin" start >/dev/null
  sleep 1
  pid=$(/usr/bin/plutil -extract pid raw -o - "$path/d/profiles/default/state.json")
  rss=$(ps -p "$pid" -o rss= | tr -d ' ')
  guest=$("$bin" exec --vm cat /proc/meminfo | awk '/^MemTotal:/ {t=$2} /^MemAvailable:/ {a=$2} END {if (!a || t<a) exit 1; print t-a}')
  disk=$(du -sk "$path/d/profiles/default/containers.ext" | awk '{print $1}')
  "$bin" run --rm alpine:3.20 true
  warm=$(measure aarch64 "$bin" run --rm alpine:3.20 uname -m)
  bind=$(measure - "$bin" run --rm -v "$path/bind:/work" -w /work alpine:3.20 sh -ec 'i=0; while [ $i -lt 200 ]; do echo "line-$i" >"f$i"; i=$((i+1)); done; cat f* >/dev/null; rm f*')
  build=$(measure - "$bin" build --no-cache -q -t bench-app:1 "$root/ctx")
  "$bin" vm stop >/dev/null
  active=
  echo "$side $n $pull $cold $((pull+cold)) $warm $build $bind $rss $guest $fs $disk" | tee -a "$root/results"
  rm -rf "$path"
}
echo 'side pair pull_us cold_us pull+cold_us warm_us build_us bind_us host_KiB guest_KiB image_KiB profile_KiB'
for i in {1..7}; do
  if [ $((i%2)) = 1 ]; then order='before after'; else order='after before'; fi
  for side in $order; do sample "$side" "$i"; done
done
for side in before after; do
  printf '%s median' "$side"
  for field in {3..12}; do
    value=$(awk -v s="$side" -v n="$field" '$1==s {print $n}' "$root/results" | sort -n | sed -n '4p')
    printf ' %s' "$value"
  done
  echo
done
echo "load $(sysctl -n vm.loadavg)"
