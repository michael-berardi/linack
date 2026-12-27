#!/usr/bin/env bash
# Runs the built and signed binary against real microVMs. Downloads small images on the first run.
# Usage: tests/e2e.sh [BINARY]. Uses a cache of its own in LINACK_E2E_DIR, or a temporary one.
set -uo pipefail
cd "$(dirname "$0")/.."
L="${1:-$PWD/.clack-out/linack}"
if [ "$(uname -s)" = Darwin ]; then
  codesign --display --entitlements - "$L" 2>/dev/null | grep -q com.apple.security.virtualization || sh scripts/sign_local.sh "$L"
fi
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
is "exec in the microVM" "$("$L" exec --vm uname -m)" aarch64
"$L" exec nonexistent ls 2>/dev/null; is "exec on missing container errors" $? 125
is "warm container" "$("$L" run --rm $I echo warm)" warm
is "40 at once" "$(for i in $(seq 40); do "$L" run --rm $I echo "$i" & done | sort -u | wc -l | tr -d ' ')" 40
"$L" run -d --name box -p 127.0.0.1:18473:80 $I sh -c 'while :; do printf "HTTP/1.0 200 OK\r\n\r\nserved\n" | nc -l -p 80 >/dev/null; done' >/dev/null
sleep 0.3
is "published port" "$(curl -s -m 5 --http1.0 http://127.0.0.1:18473/)" served
is "exec in a container" "$("$L" exec box sh -c 'echo x >/made; cat /made')" x
is "exec sets HOSTNAME" "$("$L" exec box sh -c 'echo $HOSTNAME')" box
"$L" cp box:/made "$W/made"; is "copy out" "$(cat "$W/made")" x
"$L" cp "$W/v/f" box:/in; is "copy in" "$("$L" exec box cat /in)" host
has "list" "$("$L" ps)" box
"$L" rm -f box >/dev/null; is "remove" "$("$L" ps -q)" ""
curl -s -m 2 http://127.0.0.1:18473/ >/dev/null; is "the port is closed" $? 7
for i in $(seq 1 10); do mkdir -p "$W/mv$i"; echo "v$i" >"$W/mv$i/f"; "$L" run -d --rm --name "mv$i" -v "$W/mv$i:/m" $I sh -c "cat /m/f >/m/o" >/dev/null; done
sleep 1; mvok=0; for i in $(seq 1 10); do [ "$(cat "$W/mv$i/o" 2>/dev/null)" = "v$i" ] && mvok=$((mvok + 1)); done
is "more than 8 detached volume mounts" "$mvok" 10
"$L" run --rm $I sh -c 'trap "echo got_term; exit 42" TERM; echo ready; sleep 10 & wait $!' >"$W/sig" &
spid=$!; for _ in $(seq 40); do grep -q ready "$W/sig" 2>/dev/null && break; sleep 0.05; done
kill -TERM "$spid" 2>/dev/null; wait "$spid"; is "SIGTERM forwarded via K frame" $? 42
"$L" stop >/dev/null; is "stop" "$("$L" status)" "default is stopped"
"$L" run -d --name auto $I sleep 100 >/dev/null; "$L" rm -f auto >/dev/null; is "a microVM for one container ends with it" "$("$L" status)" "default is stopped"
stopped() { for _ in $(seq 60); do [ "$("$L" status)" = "default is stopped" ] && break; sleep 0.1; done; "$L" status; }
"$L" run -d --rm --name one $I sleep 1 >/dev/null; is "a microVM ends when its last container exits" "$(stopped)" "default is stopped"
"$L" run -d --rm --name short $I sleep 1 >/dev/null; "$L" run -d --rm --name long $I sleep 100 >/dev/null; sleep 3
is "another container keeps it" "$("$L" ps -q)" long
"$L" rm -f long >/dev/null; is "and it ends with that one" "$("$L" status)" "default is stopped"
"$L" run -d --rm --name one $I sleep 1 >/dev/null; is "a command in the foreground keeps it" "$("$L" run --rm $I sh -c 'sleep 3; echo whole')" whole
is "and it ends after the command" "$(stopped)" "default is stopped"
"$L" run -d --rm --name one $I sleep 100 >/dev/null; "$L" run -d --rm --name two $I sleep 100 >/dev/null; sleep 1
threads() { ps -M -p "$(ps -axo pid=,command= | awk -v l="$L" '$2 == l { print $1; exit }')" | wc -l; }
before=$(threads); for _ in $(seq 20); do "$L" ps >/dev/null; done; sleep 0.5; after=$(threads)
is "clients leave no thread behind ($((before)) to $((after)))" "$((after - before < 5))" 1
"$L" rm -f one two >/dev/null; is "and both containers end it" "$(stopped)" "default is stopped"
"$L" run -d --name kept $I sh -c 'echo said' >/dev/null; sleep 2; is "the output of an ended container stays" "$("$L" logs kept)" said
"$L" rm kept >/dev/null; is "until it is removed" "$("$L" status)" "default is stopped"
"$L" run -d --rm --name one $I sleep 1 >/dev/null; "$L" start >/dev/null; sleep 4; has "start makes it stay" "$("$L" status)" "default is running"
"$L" run -d --rm --name one $I sleep 1 >/dev/null; sleep 3; has "a started microVM stays after a container" "$("$L" status)" "default is running"
"$L" stop >/dev/null
for i in $(seq 6); do "$L" run -d --rm --name "p$i" $I sleep 1 >/dev/null 2>>"$W/parallel" || echo "p$i" >>"$W/parallel"; done &
for i in $(seq 6); do "$L" run -d --rm --name "q$i" $I true >/dev/null 2>>"$W/parallel" || echo "q$i" >>"$W/parallel"; sleep 0.3; done; wait $!
is "starts while it ends" "$(cat "$W/parallel")" ""
is "and nothing is left" "$(stopped)" "default is stopped"
is "nothing keeps running" "$(ps -axo command | grep -c "^$L ")" 0

echo "$passed passed, $failed failed"
[ "$failed" = 0 ]
