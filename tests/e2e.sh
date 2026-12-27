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

# Cache hygiene: CACHEDIR.TAG, automatic orphan cleanup, and bounded GC with running-container protection
has "CACHEDIR.TAG is written" "$(head -c 43 "$LINACK_CACHE_DIR/CACHEDIR.TAG")" "Signature: 8a477f597d28d172789f06886806bc55"
printf 'orphan' >"$LINACK_CACHE_DIR/oci/rootfs/deadbeef0000.sqfs"
"$L" run -d --name keepbox $I sleep 100 >/dev/null
"$L" rm -f keepbox >/dev/null
is "container removal sweeps orphaned layers" "$(test -e "$LINACK_CACHE_DIR/oci/rootfs/deadbeef0000.sqfs" && echo yes || echo no)" no
printf 'orphan2' >"$LINACK_CACHE_DIR/oci/rootfs/deadbeef0001.sqfs"
"$L" build -t e2e --build-arg WHO=me "$W/b" >/dev/null 2>&1
is "build sweeps orphaned layers" "$(test -e "$LINACK_CACHE_DIR/oci/rootfs/deadbeef0001.sqfs" && echo yes || echo no)" no
"$L" run -d --name holdimg $I sleep 100 >/dev/null
"$L" gc --max-size 1K >/dev/null; is "gc --max-size succeeds while container runs" $? 0
has "gc --max-size never deletes running container image" "$("$L" images -q)" "$I"
is "gc --max-size evicts unused images" "$( "$L" images -q | grep -c '^many:' || true )" 0
"$L" rm -f holdimg >/dev/null
is "gc --older-than validates duration" "$("$L" gc --older-than 7d >/dev/null 2>&1; echo $?)" 0
is "gc rejects bad duration" "$("$L" gc --older-than nope >/dev/null 2>&1; echo $?)" 125
is "gc rejects bad size" "$("$L" gc --max-size nope >/dev/null 2>&1; echo $?)" 125
is "nothing left after gc tests" "$(stopped)" "default is stopped"

is "nothing keeps running" "$(ps -axo command | grep -c "^$L ")" 0

# Local images must round-trip without a registry.
"$L" tag "$I" saved:local; is "tag" $? 0
has "image inspect" "$("$L" inspect saved:local)" '"Architecture": "arm64"'
"$L" save -o "$W/saved.tar" saved:local; is "save archive" $? 0
has "Docker manifest" "$(tar -tf "$W/saved.tar")" manifest.json
"$L" rmi saved:local >/dev/null
"$L" load -i "$W/saved.tar" >/dev/null; is "load archive" $? 0
is "offline image runs" "$("$L" run --rm saved:local echo restored)" restored

# No secret, cache contents or tmpfs data may appear in the image.
mkdir "$W/build2"; echo token >"$W/secret"; cd "$W/build2"
echo bound >input; echo packed >member; COPYFILE_DISABLE=1 tar czf payload.tar.gz member
cat >Dockerfile <<'D'
FROM alpine:3.20 AS prep
COPY <<'HERE' /inline
from-heredoc
HERE
RUN <<-SCRIPT
	cat /inline >/built
	SCRIPT
FROM alpine:3.20
ADD payload.tar.gz /unpacked/
RUN --mount=type=cache,id=e2e-cache,target=/cache --mount=type=secret,id=demo,required --mount=type=tmpfs,target=/scratch <<'STEP'
set -e
test "$(cat /run/secrets/demo)" = token
echo data > /scratch/transient
if [ -f /cache/saved ]; then cat /cache/saved > /result; else echo persisted >/cache/saved; fi
STEP
RUN --mount=type=bind,source=input,target=/input cat /input >>/result
RUN --mount=type=bind,from=prep,source=/built,target=/file cat /file /unpacked/member >>/result
STOPSIGNAL SIGQUIT
HEALTHCHECK --interval=1s CMD test -f /result
VOLUME ["/data"]
ONBUILD RUN echo yes >/triggered
D
for i in 1 2; do
  "$L" build --no-cache --secret id=demo,src=../secret -t build2 . > /dev/null 2>"$W/build$i.log"; is "Dockerfile mounts build $i" $? 0
done
is "cache persists across builds; bind, heredocs and ADD" "$("$L" run --rm build2 cat /result | xargs)" 'persisted bound from-heredoc packed'
"$L" run --rm build2 sh -ec 'test ! -e /run/secrets/demo && test ! -e /cache/saved && test ! -e /scratch/transient'; is "ephemeral mounts not committed" $? 0
has "image stop signal" "$("$L" inspect build2)" SIGQUIT
has "image healthcheck" "$("$L" inspect build2)" CMD-SHELL
printf 'FROM build2\n' >Child
"$L" build -q -f Child -t triggered . >/dev/null; is "ONBUILD" "$("$L" run --rm triggered cat /triggered)" yes
cd - >/dev/null

"$L" vm start >/dev/null; is "vm alias" $? 0
"$L" network create isolated >/dev/null; is "network create" $? 0
"$L" run -d --network isolated --network-alias backend --name c2 --init --cpus 0.5 --memory 128m --pids-limit 25 "$I" sh -c 'echo first; echo ready; while :; do printf "HTTP/1.0 200 OK\r\n\r\npeer\n" | nc -l -p 80 >/dev/null; done' >/dev/null
"$L" run -d --network isolated --name c1 --entrypoint sleep curlimages/curl:8.14.1 100 >/dev/null
is "container DNS + TCP" "$("$L" exec c1 curl -fsS --max-time 3 http://c2/)" peer
is "DNS alias" "$("$L" exec c1 curl -fsS --max-time 3 http://backend/)" peer
"$L" run -d --network isolated --name echo-udp "$I" sh -c 'echo replied | nc -u -l -p 9000 -w 4' >/dev/null
sleep 0.2
is "container DNS + UDP" "$("$L" run --rm --network isolated "$I" sh -c 'echo ping | nc -u -w 1 echo-udp 9000')" replied
"$L" rm -f echo-udp >/dev/null
has "network membership" "$("$L" network inspect isolated)" c2
has "container inspect" "$("$L" inspect c1)" '10.89.'
has "timestamps" "$("$L" logs -t c2)" 'Z ready'
is "logs tail" "$("$L" logs --tail 1 c2)" ready
has "stats" "$("$L" stats --no-stream c2)" c2
is "cgroup limits" "$("$L" exec --vm sh -c 'cd /sys/fs/cgroup/linack/c2; cat memory.max cpu.max pids.max' | xargs)" '134217728 50000 100000 25'
"$L" kill c1 >/dev/null; is "kill" $? 0
"$L" wait c1; is "killed status" $? 137
"$L" restart -t 1 c2 >/dev/null; is "restart" "$("$L" exec c2 hostname)" c2
"$L" stop -t 1 c2 >/dev/null; is "container stop leaves VM up" "$("$L" ps -q)" ''
"$L" rm c1 c2 >/dev/null; "$L" network rm isolated >/dev/null; is "network cleanup" $? 0
"$L" run -d --name datagram -p 19537:8000/udp "$I" sh -c 'echo pong | nc -u -l -p 8000 -w 5' >/dev/null
sleep 0.2
has "port" "$("$L" port datagram)" '8000/udp -> 127.0.0.1:19537'
is "UDP publish" "$(echo ping | nc -u -w 1 127.0.0.1 19537)" pong
"$L" rm -f datagram >/dev/null
printf 'GREETING=hello\n' >"$W/env"
is "env, user, hostname, init, hosts, read-only, tmpfs" "$("$L" run --rm --init --hostname machine --add-host custom:1.2.3.4 --env-file "$W/env" --user 1001:1002 --read-only --tmpfs /work:size=1m --entrypoint sh "$I" -ec 'test $$ -gt 1 && grep -q custom /etc/hosts && ! touch /tmp/no 2>/dev/null && touch /work/yes && echo "$GREETING" "$(id -u)" "$(id -g)" "$(hostname)"')" 'hello 1001 1002 machine'
"$L" volume create store >/dev/null; has "volume ls" "$("$L" volume ls)" store
"$L" run --rm --mount type=volume,src=store,dst=/data "$I" sh -c 'echo held >/data/file'
is "named volume" "$("$L" run --rm -v store:/data:ro "$I" cat /data/file)" held
"$L" volume rm store >/dev/null; is "volume cleanup" $? 0
"$L" run -d --name retry --restart on-failure "$I" sh -c 'if [ ! -e /once ]; then touch /once; echo first; exit 1; fi; echo second' >/dev/null
is "policy and logs follow" "$("$L" logs -f retry | xargs)" 'first second'
"$L" rm retry >/dev/null
"$L" vm stop >/dev/null

cat >"$W/compose.yaml" <<'YAML'
services:
  client:
    image: alpine:3.20
    command: [sh, -c, 'echo "$GREETING"; sleep 100']
    environment: {GREETING: "${LINACK_E2E_VALUE:-composed}"}
    volumes: ["state:/state"]
    depends_on:
      web: {condition: service_healthy}
  web:
    image: alpine:3.20
    command: [sh, -c, 'touch /ready; while :; do printf "HTTP/1.0 200 OK\r\n\r\nserved\n" | nc -l -p 80 >/dev/null; done']
    healthcheck:
      test: [CMD, test, -f, /ready]
      interval: 100ms
      retries: 10
volumes:
  state:
YAML
compose() { "$L" compose -f "$W/compose.yaml" -p demo "$@"; }
compose up -d >/dev/null; is "compose up" $? 0
is "compose service communication" "$(compose exec client wget -qO- -T 3 http://web/)" served
has "compose ps" "$(compose ps)" demo-client-1
is "compose interpolation and logs" "$(compose logs client)" composed
compose down -v >/dev/null; is "compose down" $? 0
is "compose removes volumes" "$("$L" volume ls | grep -c '^demo_state$')" 0
is "compose removes network" "$("$L" network ls | grep -c '^demo_default$')" 0
is "compose releases VM" "$(stopped)" 'default is stopped'

echo "$passed passed, $failed failed"
[ "$failed" = 0 ]
