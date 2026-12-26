#!/usr/bin/env bash
# Runs the built and signed binary against real microVMs. Downloads small images on the first run.
# Usage: tests/e2e.sh [BINARY]. Uses a cache of its own in LINACK_E2E_DIR, or a temporary one.
set -uo pipefail
cd "$(dirname "$0")/.."
L="${1:-$PWD/.clack-out/linack}"
DIR="${LINACK_E2E_DIR:-$(mktemp -d)}"
export LINACK_CACHE_DIR="$DIR/cache" LINACK_DATA_DIR="$DIR/data" LINACK_CONFIG_DIR="$DIR/config" LINACK_NO_UPDATE_CHECK=1
W="$(mktemp -d)"
passed=0; failed=0
finish() { "$L" stop --all >/dev/null 2>&1; rm -rf "$W"; [ -n "${LINACK_E2E_DIR:-}" ] || rm -rf "$DIR"; }
trap finish EXIT
is() { if [ "$2" = "$3" ]; then passed=$((passed + 1)); echo "ok   $1"; else failed=$((failed + 1)); printf 'FAIL %s\n  expected: %s\n  got:      %s\n' "$1" "$3" "$2"; fi; }
has() { case "$2" in *"$3"*) is "$1" ok ok ;; *) is "$1" "$2" "*$3*" ;; esac; }
I=alpine:3.20

"$L" init >/dev/null || exit 1
"$L" pull "$I" >/dev/null || exit 1
has "a cold microVM runs arm64 Linux" "$("$L" run --rm $I uname -a)" "aarch64 Linux"
is "standard input" "$(echo hello | "$L" run --rm -i $I cat)" hello
is "large output" "$("$L" run --rm $I head -c 50000000 /dev/zero | wc -c | tr -d ' ')" 50000000
"$L" run --rm $I sh -c 'exit 42'; is "exit code" $? 42
"$L" run --rm $I nosuch 2>/dev/null; is "missing command" $? 127
"$L" run --rm $I sh -c 'sh -c "kill -9 \$\$; true"; exit $?' 2>/dev/null; is "killed by a signal" $? 137
is "standard error is separate" "$("$L" run --rm $I sh -c 'echo out; echo err >&2' 2>/dev/null)" out
is "variables, folder and user" "$("$L" run --rm -e A='x y' -w /tmp -u 65534 $I sh -c 'echo "$A" $PWD $(id -u)')" "x y /tmp 65534"

mkdir "$W/v"; echo host >"$W/v/f"
is "shared folder" "$("$L" run --rm -v "$W/v:/d" $I sh -c 'cat /d/f; echo guest >/d/g')" host
is "written back" "$(cat "$W/v/g")" guest
"$L" run --rm -v "$W/v:/d:ro" $I touch /d/x 2>/dev/null; is "read-only folder" $? 1
is "single file" "$("$L" run --rm -v "$W/v/f:/etc/one" $I cat /etc/one)" host

has "HTTPS" "$("$L" run --rm $I wget -qO- https://dl-cdn.alpinelinux.org/alpine/ 2>&1)" "Index of"
"$L" run --rm --network none $I wget -T 2 -qO- https://dl-cdn.alpinelinux.org/ >/dev/null 2>&1; is "no network" $? 1
if [ "$("$L" info | awk '/rosetta/ { print $2 }')" = installed ]; then
  is "x86-64 programs" "$("$L" run --rm --platform linux/amd64 $I uname -m 2>/dev/null)" x86_64
fi

mkdir -p "$W/b/skip"; cd "$W/b"; echo one >a.txt; echo no >skip/x; echo skip >.dockerignore
cat >Dockerfile <<'D'
ARG BASE=alpine:3.20
FROM ${BASE} AS first
ARG WHO=nobody
WORKDIR /src
COPY . .
RUN echo "$WHO" >who && ls >list && rm /etc/motd
FROM alpine:3.20
ENV GREETING="hi there"
COPY --from=first /src/who /src/list /out/
COPY --chown=65534 --chmod=640 a.txt /out/
RUN rm -r /etc/apk && mkdir /etc/apk && ln /out/a.txt /out/hard
CMD ["sh", "-c", "echo $GREETING; cat /out/who /out/list; stat -c '%u %a %h' /out/hard; ls /etc/apk | wc -l"]
D
"$L" build -t e2e --build-arg WHO=me . >/dev/null 2>"$W/log"; is "build" $? 0
is "built image" "$("$L" run --rm e2e | tr '\n' ' ')" "hi there me Dockerfile a.txt list who 65534 640 2 0 "
"$L" build -t e2e --build-arg WHO=me . 2>&1 >/dev/null | grep -c '^      cached' >"$W/n"; is "second build comes from the cache" "$(tr -d ' ' <"$W/n")" 6
printf 'FROM alpine:3.20\nRUN exit 9\n' >bad; "$L" build -t bad -f bad . >/dev/null 2>&1; is "failing build" $? 125
# Over 64 MiB of cumulative xattr scratch. Hard-link targets must survive each rewind.
cat >many <<'D'
FROM alpine:3.20
RUN mkdir /left /right /many && echo first >/left/file && ln /left/file /right/other && seq 1 1500 | xargs -n 100 sh -c 'cd /many; touch "$@"' sh
D
"$L" build -t many -f many . > /dev/null 2>"$W/many.log"; is "large layer export" $? 0
is "large layer count and cross-folder hard link" "$("$L" run --rm many sh -c 'test /left/file -ef /right/other && cat /right/other && ls /many | wc -l' | xargs)" "first 1500"
cd - >/dev/null

"$L" start >/dev/null; is "warm start" $? 0
is "exec in the microVM" "$("$L" exec uname -m)" aarch64
is "warm container" "$("$L" run --rm $I echo warm)" warm
is "40 at once" "$(for i in $(seq 40); do "$L" run --rm $I echo "$i" & done | sort -u | wc -l | tr -d ' ')" 40
"$L" run -d --name box -p 127.0.0.1:18473:80 $I sh -c 'while :; do printf "HTTP/1.0 200 OK\r\n\r\nserved\n" | nc -l -p 80 >/dev/null; done' >/dev/null
sleep 0.3
is "published port" "$(curl -s -m 5 --http1.0 http://127.0.0.1:18473/)" served
is "exec in a container" "$("$L" exec box sh -c 'echo x >/made; cat /made')" x
"$L" cp box:/made "$W/made"; is "copy out" "$(cat "$W/made")" x
"$L" cp "$W/v/f" box:/in; is "copy in" "$("$L" exec box cat /in)" host
has "list" "$("$L" ps)" box
"$L" rm -f box >/dev/null; is "remove" "$("$L" ps -q)" ""
curl -s -m 2 http://127.0.0.1:18473/ >/dev/null; is "the port is closed" $? 7
"$L" stop >/dev/null; is "stop" "$("$L" status)" "default is stopped"
"$L" run -d --name auto $I sleep 100 >/dev/null; "$L" rm -f auto >/dev/null; is "a microVM for one container ends with it" "$("$L" status)" "default is stopped"
is "nothing keeps running" "$(ps -axo command | grep -c "^$L ")" 0

echo "$passed passed, $failed failed"
[ "$failed" = 0 ]
