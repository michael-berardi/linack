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
W="$(mktemp -d "${TMPDIR:-/tmp}/lk.XXXXXX")"
# Keep process/thread assertions local even if other jobs use this build.
cp -p "$L" "$W/linack" || exit 1
L="$W/linack"
passed=0; failed=0
finish() { if [ -n "${bk_ssh_pid:-}" ]; then kill "$bk_ssh_pid" 2>/dev/null; fi; if [ -n "${api:-}" ]; then kill "$api" 2>/dev/null; wait "$api" 2>/dev/null; fi; "$L" stop --all >/dev/null 2>&1; rm -rf "$W"; [ -n "${LINACK_E2E_DIR:-}" ] || rm -rf "$DIR"; }
trap finish EXIT
is() { if [ "$2" = "$3" ]; then passed=$((passed + 1)); echo "ok   $1"; else failed=$((failed + 1)); printf 'FAIL %s\n  expected: %s\n  got:      %s\n' "$1" "$3" "$2"; fi; }
has() { case "$2" in *"$3"*) is "$1" ok ok ;; *) is "$1" "$2" "*$3*" ;; esac; }
I=alpine:3.20

"$L" init >/dev/null || exit 1
"$L" pull "$I" >/dev/null || exit 1
has "a cold microVM runs arm64 Linux" "$("$L" run --rm $I uname -a)" "aarch64 Linux"
is "cold initrd omits Alpine userspace" "$(tar -tf "$LINACK_CACHE_DIR/boot/container.cpio" | grep -c busybox)" 0
mkdir "$W/sparse"
printf 'FROM alpine:3.20\nRUN dd if=/dev/zero of=/zero bs=131072 count=8 && echo ok >> /zero\n' >"$W/sparse/Dockerfile"
"$L" build --no-cache -q -t sparse "$W/sparse" >/dev/null 2>&1
is 'sparse layer stores only nonzero blocks' "$("$L" run --rm sparse stat -c '%s %b' /zero)" '1048579 1'
"$L" save -o "$W/sparse.tar" sparse && "$L" load -i "$W/sparse.tar" >/dev/null
is 'sparse layer reverse export' "$("$L" run --rm sparse tail -c3 /zero)" ok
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
is 'soft and hard nofile' "$("$L" run --rm --ulimit nofile=71:83 "$I" sh -c 'echo $(ulimit -Sn) $(ulimit -Hn)')" '71 83'
"$L" run --rm --cap-drop CHOWN "$I" sh -c 'touch /tmp/x; chown 42 /tmp/x' 2>/dev/null; is 'drop CHOWN enforced' $? 1
"$L" run --rm --cap-drop ALL --cap-add CAP_CHOWN "$I" sh -c 'touch /tmp/x; chown 42 /tmp/x'; is 'add CHOWN enforced' $? 0
is "warm container" "$("$L" run --rm $I echo warm)" warm
is "40 concurrent runs (bounded batches)" "$({ for i in $(seq 40); do "$L" run --rm $I echo "$i" & if ((i%3==0)); then wait; fi; done; wait; } | sort -u | wc -l | tr -d ' ')" 40
"$L" run -d --name box -p 127.0.0.1:18473:80 $I sh -c 'while :; do printf "HTTP/1.0 200 OK\r\n\r\nserved\n" | nc -l -p 80 >/dev/null; done' >/dev/null
sleep 0.3
is 'shared loopback namespace' "$("$L" run --rm --network container:box "$I" wget -qO- http://127.0.0.1)" served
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
threads() { ps -M -p "$(/usr/bin/plutil -extract pid raw -o - "$LINACK_DATA_DIR/profiles/default/state.json")" | wc -l; }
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
is 'guest mount cache trimmed by gc' "$("$L" exec --vm sh -c 'grep -c " /run/l/" /proc/mounts')" 0
is 'live namespace pins trimmed layers' "$("$L" exec holdimg echo pinned)" pinned
has "gc --max-size never deletes running container image" "$("$L" images -q)" "$I"
is "gc --max-size evicts unused images" "$( "$L" images -q | grep -c '^many:' || true )" 0
"$L" rm -f holdimg >/dev/null
is "gc --older-than validates duration" "$("$L" gc --older-than 7d >/dev/null 2>&1; echo $?)" 0
is "gc rejects bad duration" "$("$L" gc --older-than nope >/dev/null 2>&1; echo $?)" 125
is "gc rejects bad size" "$("$L" gc --max-size nope >/dev/null 2>&1; echo $?)" 125
is "nothing left after gc tests" "$(stopped)" "default is stopped"

is "nothing keeps running" "$(ps -axo command | awk -v l="$L" 'index($0,l" ")==1{n++}END{print n+0}')" 0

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
"$L" run -d --name udp6 -p '[::1]:19538:8000/udp' "$I" sh -c 'echo pong6 | nc -u -l -p 8000 -w 5' >/dev/null
sleep .2
is "IPv6 UDP host publish" "$(echo ping | nc -6 -u -w 1 ::1 19538)" pong6
"$L" rm -f udp6 >/dev/null
printf 'GREETING=hello\n' >"$W/env"
is "env, user, hostname, init, hosts, read-only, tmpfs" "$("$L" run --rm --init --hostname machine --add-host custom:1.2.3.4 --env-file "$W/env" --user 1001:1002 --read-only --tmpfs /work:size=1m --entrypoint sh "$I" -ec 'test $$ -gt 1 && grep -q custom /etc/hosts && ! touch /tmp/no 2>/dev/null && touch /work/yes && echo "$GREETING" "$(id -u)" "$(id -g)" "$(hostname)"')" 'hello 1001 1002 machine'
"$L" volume create store >/dev/null; has "volume ls" "$("$L" volume ls)" store
"$L" run --rm --mount type=volume,src=store,dst=/data "$I" sh -c 'echo held >/data/file'
is "named volume" "$("$L" run --rm -v store:/data:ro "$I" cat /data/file)" held
"$L" volume rm store >/dev/null; is "volume cleanup" $? 0
"$L" run -d --name retry --restart on-failure "$I" sh -c 'if [ ! -e /once ]; then touch /once; echo first; exit 1; fi; echo second' >/dev/null
is "policy and logs follow" "$("$L" logs -f retry | xargs)" 'first second'
"$L" rm retry >/dev/null
"$L" run -d --name retry --restart on-failure:2 "$I" sh -c 'echo try; exit 1' >/dev/null
is 'bounded retry count' "$("$L" logs -f retry | xargs)" 'try try try'
"$L" rm retry >/dev/null
"$L" run -d --name probe --health-cmd 'test -f /ready' --health-interval 100ms --health-retries 1 "$I" sleep 60 >/dev/null
for _ in $(seq 40); do "$L" inspect probe | grep -q '"unhealthy"' && break; sleep .1; done
has 'failure state' "$("$L" inspect probe)" '"unhealthy"'
"$L" exec probe touch /ready
for _ in $(seq 40); do "$L" inspect probe | grep -q '"healthy"' && break; sleep .1; done
has 'health recovery' "$("$L" inspect probe)" '"healthy"'
"$L" rm -f probe >/dev/null
"$L" run -dit --name terminal "$I" sh >/dev/null
python3 tests/terminal.py "$L" terminal; is 'interactive exec, attach and resize' $? 0
"$L" rm -f terminal >/dev/null
"$L" run -d --name durable -v durable-volume:/mnt "$I" sh -c 'echo run >>/count; echo log; sleep 90' >/dev/null
"$L" run -d --name resume-me --restart always "$I" sleep 90 >/dev/null
"$L" run -d --name stay-down --restart unless-stopped "$I" sleep 90 >/dev/null
"$L" stop -t 0 stay-down >/dev/null
"$L" vm stop >/dev/null
"$L" volume rm durable-volume >/dev/null 2>&1; is 'offline volume protected' $? 125
"$L" vm start >/dev/null
is 'boot restart policies' "$("$L" ps -q)" resume-me
has 'durable listing' "$("$L" ps -aq)" durable
is 'durable log' "$("$L" logs durable)" log
"$L" start durable >/dev/null
is 'durable upper' "$("$L" exec durable cat /count | xargs)" 'run run'
# Only kill the VM we created under a new private profile.
"$L" vm start recovery >/dev/null
"$L" run --profile recovery -d --name writes "$I" sh -c 'echo saved >/before; sync; echo writing; while :; do dd if=/dev/zero of=/tmp/blob bs=65536 count=64 2>/dev/null && mv /tmp/blob /tmp/done; done' >/dev/null
for _ in $(seq 80); do [ "$("$L" logs --profile recovery writes)" = writing ] && break; sleep .05; done
pid=$(/usr/bin/plutil -extract pid raw -o - "$LINACK_DATA_DIR/profiles/recovery/state.json")
if ps -p "$pid" -o command= | grep -F '_vm-host' | grep -q '"name":"recovery"'; then
  sleep .2; kill -9 "$pid"; sleep .3
  "$L" vm start recovery >/dev/null
  has 'journal replay after SIGKILL during writes' "$("$L" exec --profile recovery --vm dmesg)" 'EXT4-fs (vdc): recovery complete'
  has 'recovered process state' "$("$L" ps --profile recovery -a)" 'exited 137'
  "$L" cp --profile recovery writes:/before "$W/recovered"; is 'synced data survived' "$(cat "$W/recovered")" saved
else is 'recovery VM PID' missing expected; fi
"$L" vm stop recovery >/dev/null; "$L" vm start recovery >/dev/null
is 'guest poweroff unmounts cleanly' "$("$L" exec --profile recovery --vm dmesg | grep -c 'EXT4-fs (vdc): recovery complete')" 0
"$L" vm delete recovery >/dev/null
"$L" rm -f durable resume-me stay-down >/dev/null
"$L" volume rm durable-volume >/dev/null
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

# Retained layers must outlive the process, not depend on an image tag or env file.
"$L" start >/dev/null
# Control messages cannot sit behind an unbounded stdin producer.
"$L" run --rm -i "$I" sh -c 'trap "exit 42" TERM; echo ready; sleep 12 & wait' </dev/zero >"$W/blocked" & blocked=$!
for _ in $(seq 60); do grep -q ready "$W/blocked" && break; sleep .05; done
sleep .15; kill -TERM "$blocked" 2>/dev/null; wait "$blocked"; is 'TERM while stdin is full' $? 42
is 'multiple stdin credits' "$(head -c 524288 /dev/zero | "$L" run --rm -i "$I" wc -c | xargs)" 524288
"$L" run -d --name guarded "$I" sleep 60 >/dev/null
"$L" rmi "$I" >/dev/null 2>&1; is 'rmi protects live images' $? 125
"$L" run -d --name guarded -p 18474:80 "$I" sleep 10 >/dev/null 2>&1; is 'duplicate name rejected' $? 125
"$L" run -d --name rebound -p 18474:80 "$I" sleep 10 >/dev/null; is 'failed start releases ports' $? 0
"$L" rm -f guarded rebound >/dev/null
mkdir "$W/direct"; echo from-scratch >"$W/direct/src"
cat >"$W/direct/Dockerfile" <<'D'
# escape=`
FROM scratch AS payload
COPY src /payload
FROM alpine:3.20
COPY --from=payload /payload /result
RUN --mount=type=tmpfs,target="/two words" test -d '/two words' && echo spl`
it >>/result
D
"$L" build -q -t direct "$W/direct" >/dev/null; is 'scratch direct COPY, escape and quoted flags' "$("$L" run --rm direct cat /result | xargs)" 'from-scratch split'
"$L" run --pull never does-not-exist:missing true 2>"$W/never"; is 'never pull absent image' $? 125
has 'local-only failure' "$(cat "$W/never")" 'no local image'
"$L" run -dit --name kept --label release=yes --dns 10.0.2.3 --shm-size 32m -p 8080 "$I" sh -c 'echo run >>/count; cat /count; sleep 90' >/dev/null
is 'detached tty' "$("$L" exec kept sh -c 'test -t 0 || readlink /proc/1/fd/0')" /dev/pts/0
has 'label' "$("$L" inspect kept)" '"release": "yes"'
has 'custom dns' "$("$L" exec kept cat /etc/resolv.conf)" 'nameserver 10.0.2.3'
has 'shm-size' "$("$L" exec kept df -k /dev/shm)" '32768'
"$L" pause kept >/dev/null && "$L" unpause kept >/dev/null; is 'pause and unpause' $? 0
port=$("$L" port kept)
"$L" stop -t 0 kept >/dev/null
"$L" cp kept:/count "$W/count"; is 'cp out after stop' "$(cat "$W/count")" run
"$L" cp "$W/count" kept:/copy; is 'cp in after stop' $? 0
ln -s count "$W/symlink"; "$L" cp "$W/symlink" kept:/link
"$L" start kept >/dev/null; is 'start stopped container' $? 0
is 'same writable layer' "$("$L" exec kept cat /count /copy | xargs)" 'run run run'
is 'cp preserves symlink' "$("$L" exec kept readlink /link)" count
is 'same published port' "$("$L" port kept)" "$port"
is 'logs include previous start' "$("$L" logs --since 2m kept | tr -d '\r' | xargs)" 'run run run'
is 'logs since future' "$("$L" logs --since 2100-01-01T00:00:00Z kept)" ''
"$L" stop -t 0 kept >/dev/null; "$L" commit kept snapshot:local >/dev/null; is 'commit stopped container' $? 0
is 'snapshot contents' "$("$L" run --rm snapshot:local cat /count | xargs)" 'run run'
"$L" rm missing kept >/dev/null 2>&1; is 'rm reports partial failure' $? 125
is 'rm continues after error' "$("$L" ps -aq)" ''
"$L" run -d --name deep "$I" sleep 120 >/dev/null
"$L" exec deep sh -ec 'i=0; while [ $i -lt 1100 ]; do mkdir d; cd d; i=$((i+1)); done; echo leaf >x'
"$L" commit deep deep-test >/dev/null; is 'iterative deep export' $? 0
"$L" rm -f deep >/dev/null; is 'iterative deep cleanup' $? 0
mkdir -p "$W/flags/src"
echo keep >"$W/flags/src/a1"; echo skip >"$W/flags/src/a2"; echo skip >"$W/flags/src/tmp"
printf '\357\273\277src/[a-z][2-9]\n' >"$W/flags/.dockerignore"
cat >"$W/flags/Dockerfile" <<'D'
FROM alpine:3.20
RUN mkdir /actual; ln -s /actual /linked
COPY --link --exclude=src/tmp src /linked/
COPY --parents src/a1 /nested/
COPY src/tmp /tmp2
RUN test ! -L /linked && test ! -e /linked/tmp && test ! -e /linked/a2 && test -f /linked/a1 && test -f /nested/src/a1 && test -f /tmp2
D
"$L" build -q -t flags "$W/flags" >/dev/null; is 'COPY link, parents, exclude and BOM ignore classes' $? 0
: >"$W/flags/Dockerfile.dockerignore"
printf 'FROM alpine:3.20\nCOPY src/a2 /a2\n' >"$W/flags/Dockerfile"
"$L" build -q -t flags "$W/flags" >/dev/null; is 'empty Dockerfile-specific ignore overrides root' $? 0
mkdir "$W/stages"
cat >"$W/stages/Dockerfile" <<'D'
FROM alpine:3.20 AS Compile
RUN --network=none mkdir -p /a/dir && echo file >/a/dir/file && ln /a/dir/file /a/hard && ln -s dir /a/link && ! wget -T 1 http://10.0.2.2:1
FROM alpine:3.20
ARG STAGE=compile
WORKDIR /app
COPY --from=${STAGE} /a/*/file /out/
COPY --from=COMPILE /a/link relative.
COPY --from=compile /a /linked
RUN test -f relative./file && test /linked/dir/file -ef /linked/hard
D
"$L" build --progress plain --iidfile "$W/iid" -q -t stage1 -t stage2 "$W/stages" >"$W/id"; is 'stage glob, symlink, ARG, trailing dot' $? 0
is 'image id file' "$(cat "$W/iid")" "$(cat "$W/id")"
is 'multiple tags' "$("$L" run --rm stage2 cat /out/file)" file
if command -v zstd >/dev/null; then
  zstd -q -c "$W/saved.tar" >"$W/saved.zst"
  PATH=/bin:/usr/bin "$L" load -i "$W/saved.zst" >/dev/null; is 'bundled zstd' $? 0
fi
"$L" run -d --name node --network bridge -p 8080 node:22-alpine node -e 'require("http").createServer((q,r)=>r.end("node-ok")).listen(8080,"0.0.0.0")' >/dev/null
host=$("$L" port node | awk '{print $3}')
is 'Node on ephemeral port' "$(curl --retry 12 --retry-delay 1 --retry-all-errors --max-time 3 -fsS "http://$host" 2>/dev/null)" node-ok
"$L" run -d --name python -p 8080 python:3.12-alpine python -m http.server 8080 >/dev/null
pyhost=$("$L" port python | awk '{print $3}')
has 'Python HTTP server' "$(curl --retry 12 --retry-all-errors --retry-delay 1 --max-time 3 -fsS "http://$pyhost" 2>/dev/null)" 'Directory listing'
has "system resolver A lookup" "$("$L" exec python python -c 'import socket;print(socket.gethostbyname("example.com"))')" .
"$L" exec -i python python - "${pyhost##*:}" <<'PY'
import socket,sys
s=[socket.create_connection(('host.docker.internal',int(sys.argv[1])),timeout=5) for _ in range(36)]
for c in s:
    c.sendall(b'GET / HTTP/1.0\r\n\r\n'); c.shutdown(socket.SHUT_WR)
    assert b'200 OK' in c.recv(1024)
    c.close()
PY
is 'pooled relays serve 36 simultaneous half-closed connections' $? 0
if /sbin/ping -c1 -W 2000 1.1.1.1 >/dev/null; then
  has 'guest internet ICMP echo' "$("$L" run --rm "$I" ping -c1 -W 4 1.1.1.1)" '1 packets received'
fi
if curl -6 -sSf --connect-timeout 5 https://one.one.one.one/cdn-cgi/trace >/dev/null; then
  has 'global IPv6 egress with verified TLS' "$("$L" exec python python -c 'import socket,ssl;s=socket.create_connection(("2606:4700:4700::1111",443),timeout=5);print(ssl.create_default_context().wrap_socket(s,server_hostname="one.one.one.one").version())')" TLS
fi
is 'outbound to host publisher'  "$("$L" exec python python -c "import urllib.request;print(urllib.request.urlopen('http://host.docker.internal:${host##*:}',timeout=4).read().decode())")" node-ok
mkdir -p "$W/ssh"
cat >"$W/ssh/Dockerfile" <<'D'
FROM python:3.12-alpine
RUN --mount=type=ssh,required python -c 'import os,socket; s=socket.socket(socket.AF_UNIX); s.connect(os.environ["SSH_AUTH_SOCK"]); s.sendall(bytes([0,0,0,1,11])); assert s.recv(9)==bytes([0,0,0,5,12,0,0,0,0])'
RUN test ! -S /run/buildkit/ssh_agent.0 && test -z "$SSH_AUTH_SOCK"
D
# Empty throwaway agent. Only ask it to list public identities.
ssh-agent -a "$W/agent" "$L" build --no-cache --ssh default -t ssh-test "$W/ssh" >/dev/null; is 'RUN ssh agent protocol and lifetime' $? 0
"$L" build --no-cache -t ssh-test "$W/ssh" >/dev/null 2>&1; is 'required SSH is opt-in' $? 125
mkdir -p "$W/dag"
cat >"$W/dag/Dockerfile" <<'D'
FROM alpine:3.20 AS a
RUN --mount=type=cache,id=dag,target=/sync touch /sync/a; for n in 1 2 3 4 5; do test -f /sync/b && break; sleep 1; done; test -f /sync/b && echo a >/a
FROM alpine:3.20 AS b
RUN --mount=type=cache,id=dag,target=/sync touch /sync/b; for n in 1 2 3 4 5; do test -f /sync/a && break; sleep 1; done; test -f /sync/a && echo b >/b
FROM alpine:3.20
COPY --from=a /a /a
COPY --from=b /b /b
D
"$L" build --no-cache --cache-to "type=local,dest=$W/cache-out" -q -t dag "$W/dag" >/dev/null; is 'independent stages rendezvous in cache mount' $? 0
"$L" gc --all >/dev/null
has 'local build cache import' "$("$L" build --cache-from "type=local,src=$W/cache-out" -t dag "$W/dag" 2>&1)" 'cached'
is 'parallel stage results' "$("$L" run --rm dag cat /a /b | xargs)" 'a b'
cat >"$W/dag/Dockerfile" <<'D'
FROM alpine:3.20 AS prep
RUN mkdir -p /x/y && touch /x/y/keep /x/y/omit.tmp
FROM alpine:3.20
ARG STAGE=prep
COPY --from=$STAGE --chmod=u=rwX,go=rX --chown=12:23 --exclude=*.tmp /x /tree
RUN test ! -e /tree/y/omit.tmp && test "$(stat -c '%u:%g:%a' /tree/y/keep)" = 12:23:644 && test "$(stat -c %a /tree/y)" = 755
D
"$L" build -q -t tree "$W/dag" >/dev/null; is 'COPY stage exclude, chown and symbolic chmod' $? 0
"$L" rm -f node >/dev/null
is 'TCP connect reports refusal before first write' "$("$L" exec python python -c "import socket; s=socket.socket();s.settimeout(3); print(s.connect_ex(('host.docker.internal',${host##*:})))")" 111
"$L" rm -f python >/dev/null
python3 tests/cancellation.py "$L"; is "cancel stalled registry peer on checksum failure" $? 0
python3 tests/wedge_recovery.py "$L" --live >/dev/null; is "wedged VM timeout, SIGTERM escalation and recovery" $? 0
# Only a loopback registry, short-lived credentials and a private client config.
mkdir "$W/auth" "$W/docker"
password=$(openssl rand -hex 16)
printf '%s\n' "$password" | htpasswd -iBc "$W/auth/htpasswd" demo 2>/dev/null
"$L" run -d --name registry -p 5000 -v "$W/auth:/auth:ro" -e REGISTRY_AUTH=htpasswd -e REGISTRY_AUTH_HTPASSWD_REALM=local -e REGISTRY_AUTH_HTPASSWD_PATH=/auth/htpasswd registry:2 >/dev/null
server=$("$L" port registry | awk '{print $3}')
if [[ "$server" == 127.0.0.1:* ]]; then
  for _ in $(seq 40); do [ "$(curl -s -o /dev/null -w '%{http_code}' --max-time 1 "http://$server/v2/")" = 401 ] && break; sleep .1; done
  printf '%s\n' "$password" | "$L" login "$server" -u demo --password-stdin >/dev/null; is 'registry login' $? 0
  ref=$server/check:v1
  "$L" build --no-cache -q --cache-to "type=registry,ref=$server/check:cache" -t tree "$W/dag" >/dev/null; is "registry cache export" $? 0
  "$L" gc --all >/dev/null
  has "registry cache import" "$("$L" build --cache-from "type=registry,ref=$server/check:cache" -t tree "$W/dag" 2>&1)" cached
  "$L" tag "$I" "$ref" && "$L" push -q "$ref" >/dev/null; is 'private push' $? 0
  "$L" rmi "$ref" >/dev/null; "$L" pull -q "$ref" >/dev/null; is 'private pull' $? 0
  is 'round-trip registry' "$("$L" run --rm "$ref" echo published)" published
  if [ "$("$L" info | awk '/rosetta/ {print $2}')" = installed ]; then
    mkdir "$W/multi"
    printf 'FROM alpine:3.20\nARG TARGETARCH\nRUN echo "$TARGETARCH" >/arch\n' >"$W/multi/Dockerfile"
    ref=$server/check:multi
    "$L" build -q --push --platform linux/arm64,linux/amd64 -t "$ref" "$W/multi" >/dev/null; is 'build and push OCI index' $? 0
    "$L" rmi "$ref" >/dev/null
    for arch in arm64 amd64; do
      "$L" pull -q --platform "$arch" "$ref" >/dev/null
      is "registry index selects $arch" "$("$L" run --rm --platform "$arch" "$ref" cat /arch)" "$arch"
    done
  fi
  "$L" logout "$server" >/dev/null; is 'registry logout' $? 0
else is 'registry endpoint' missing expected; fi
"$L" rm -f registry >/dev/null
# The adapter has no permanent service; use the real CLI if present.
"$L" engine >"$W/engine" 2>&1 & api=$!
sock=$LINACK_DATA_DIR/profiles/default/docker.sock
for _ in $(seq 80); do curl -sf --unix-socket "$sock" http://localhost/_ping >/dev/null && break; sleep .05; done
is 'engine ping' "$(curl -s --unix-socket "$sock" http://localhost/_ping)" OK
version=$(sed -n 's/^version = "\([^"]*\)"/\1/p' clack.toml | head -n 1)
is 'CLI version matches package' "$("$L" --version)" "linack $version"
for field in version:Version info:ServerVersion; do
  value=$(curl -fsS --max-time 5 --unix-socket "$sock" "http://localhost/${field%:*}" | plutil -extract "${field#*:}" raw -o - -)
  is "Engine ${field%:*} matches package" "$value" "$version"
done
if [ -n "${LINACK_CLIENT_CONFIG:-}" ]; then
  mkdir "$W/clients"
  DOCKER_CONFIG="$LINACK_CLIENT_CONFIG" DOCKER_HOST="unix://$sock" bash tests/clients.sh "$W/clients"; is "Compose, Testcontainers and Dev Containers" $? 0
fi
if command -v docker >/dev/null; then
  d() { env -u DOCKER_CONTEXT DOCKER_CONFIG="$W/docker" DOCKER_HOST="unix://$sock" docker "$@"; }
  mkdir "$W/http-build"
  printf 'FROM alpine:3.20\nARG X\nRUN echo "$X" >/built\n' >"$W/http-build/Dockerfile"
  DOCKER_BUILDKIT=0 d build --build-arg X=real -t http-test "$W/http-build" >/dev/null; is 'Docker CLI legacy build' $? 0
  has 'Engine history' "$(d history --no-trunc http-test)" 'RUN echo'
  has 'native history' "$("$L" history http-test)" 'ARG X'
  d run -d --name http-test http-test sleep 90 >/dev/null
  d cp http-test:/built "$W/copied"; is 'Docker CLI archive GET' "$(cat "$W/copied")" real
  d cp "$W/copied" http-test:/new; is 'Docker CLI archive PUT' "$(d exec http-test cat /new)" real
  d exec http-test rm /etc/motd
  has 'Docker CLI top' "$(d top http-test)" 'sleep 90'
  has 'native top' "$("$L" top http-test)" 'sleep 90'
  has 'Docker CLI diff' "$(d diff http-test)" 'D /etc/motd'
  has 'native diff' "$("$L" diff http-test)" 'A /new'
  d commit http-test api-commit >/dev/null; is 'Docker CLI commit' "$(d run --rm api-commit cat /new)" real
  d export http-test >"$W/live.tar"; is 'Docker CLI export' "$(tar -xOf "$W/live.tar" new)" real
  d stop -t 0 http-test >/dev/null; d cp http-test:/new "$W/new"; is 'Docker CLI stopped copy' "$(cat "$W/new")" real
  "$L" export -o "$W/stopped.tar" http-test; is 'native stopped export' "$(tar -xOf "$W/stopped.tar" new)" real
  d rm http-test >/dev/null
  is 'Docker CLI run' "$(d run --rm "$I" echo hello)" hello
  is 'Docker CLI host' "$("$L" engine --host)" "unix://$sock"
  d run -d --name limited --ulimit nofile=72:80 --cap-drop ALL --cap-add chown "$I" sleep 60 >/dev/null
  is 'Engine exec inherits caps and ulimits' "$(d exec limited sh -c 'ulimit -Sn; ulimit -Hn; grep ^CapEff /proc/self/status' | xargs)" '72 80 CapEff: 0000000000000001'
  d rm -f limited >/dev/null
  d network create --label demo=yes http-net >/dev/null
  is 'Docker CLI network filter' "$(d network ls --filter label=demo=yes --format '{{.Name}}')" http-net
  is 'Docker CLI volume create' "$(d volume create --label demo=yes http-vol)" http-vol
  d run -d --name api --network http-net --network-alias api-alias -v http-vol:/mnt -p 9090 "$I" sh -c 'echo ready; sleep 60' >/dev/null; is 'Docker CLI detached run' $? 0
  is 'Docker network container mode' "$(d run --rm --network container:api "$I" readlink /proc/self/ns/net)" "$(d exec api readlink /proc/self/ns/net)"
  has 'Docker CLI network members'  "$(d network inspect http-net)" '10.89.'
  is 'Docker CLI volume inspect' "$(d volume inspect http-vol --format '{{.Name}}')" http-vol
  is 'Docker CLI stats' "$(d stats --no-stream api --format '{{.PIDs}}')" 1
  has 'Docker CLI events' "$(d events --since 20s --until "$(($(date +%s)+1))" --filter container=api --format '{{.Action}}')" start
  has 'Docker CLI ps' "$(d ps)" api
  is 'Docker CLI inspect' "$(d inspect --format '{{.State.Running}}' api)" true
  is 'Docker CLI exec stdin' "$(echo piped | d exec -i api cat)" piped
  is 'Docker CLI run stdin' "$(echo piped | d run -i --rm "$I" cat)" piped
  d run -dit --name terminal "$I" sh >/dev/null
  env -u DOCKER_CONTEXT DOCKER_CONFIG="$W/docker" DOCKER_HOST="unix://$sock" python3 tests/terminal.py docker terminal; is 'Docker CLI exec, attach and resize' $? 0
  d rm -f terminal >/dev/null
  is 'Docker CLI logs' "$(d logs api)" ready
  is 'Docker CLI exec' "$(d exec api echo exec)" exec
  d stop -t 0 api >/dev/null; is 'Docker CLI stop' $? 0
  kill "$api"; wait "$api" 2>/dev/null; "$L" vm stop >/dev/null
  "$L" engine >"$W/engine" 2>&1 & api=$!
  for _ in $(seq 100); do curl -sf --unix-socket "$sock" http://localhost/_ping >/dev/null && break; sleep .05; done
  has 'Docker CLI ps after reboot' "$(d ps -a)" api
  is 'Docker CLI logs after reboot' "$(d logs api)" ready
  d start api >/dev/null; is 'Docker CLI start after reboot' $? 0
  d rm -f api >/dev/null; is 'Docker CLI rm' $? 0
  d run --name prune-test --label demo=yes "$I" true >/dev/null
  has 'Docker CLI container prune' "$(d container prune -f --filter label=demo=yes)" prune-test
  has 'Docker CLI network prune' "$(d network prune -f --filter label=demo=yes)" http-net
  has 'Docker CLI volume prune' "$(d volume prune -af --filter label=demo=yes)" http-vol
  d tag "$I" tag-demo:v1; is 'Docker CLI image filter' "$(d images tag-demo --format '{{.Repository}}')" tag-demo
  d rmi tag-demo:v1 >/dev/null; is 'Docker CLI image removal' $? 0
  d run -d --name api-reg -p 5000 -v "$W/auth:/auth:ro" -e REGISTRY_AUTH=htpasswd -e REGISTRY_AUTH_HTPASSWD_REALM=local -e REGISTRY_AUTH_HTPASSWD_PATH=/auth/htpasswd registry:2 >/dev/null
  api_srv=$("$L" port api-reg | awk '{print $3}')
  if [[ "$api_srv" == 127.0.0.1:* ]]; then
    for _ in $(seq 40); do [ "$(curl -s -o /dev/null -w '%{http_code}' --max-time 1 "http://$api_srv/v2/")" = 401 ] && break; sleep .1; done
    printf '%s\n' "$password" | d login "$api_srv" -u demo --password-stdin >/dev/null 2>&1; is 'Docker CLI login' $? 0
    api_ref=$api_srv/engine-check:v1
    d tag "$I" "$api_ref" && d push "$api_ref" >/dev/null; is 'Docker CLI push' $? 0
    has 'Docker CLI RepoDigests' "$(d image inspect "$api_ref" --format '{{ json .RepoDigests }}')" "$api_srv/engine-check@sha256:"
    d rmi "$api_ref" >/dev/null && d pull "$api_ref" >/dev/null; is 'Docker CLI authenticated pull' $? 0
    d rmi "$api_ref" >/dev/null
  else is 'Docker CLI registry endpoint' missing expected; fi
  d rm -f api-reg >/dev/null
fi
kill "$api" 2>/dev/null; wait "$api" 2>/dev/null; api=
"$L" stop >/dev/null
cat >"$W/compose.yaml" <<'YAML'
services:
  db:
    image: postgres:16-alpine
    environment: {POSTGRES_PASSWORD: ephemeral}
    volumes: ["dbdata:/var/lib/postgresql/data"]
    healthcheck:
      test: [CMD, pg_isready, -h, 127.0.0.1, -U, postgres]
      interval: 200ms
      retries: 60
  app:
    image: postgres:16-alpine
    environment: {PGPASSWORD: ephemeral}
    command: [sh, -c, 'psql -h db -U postgres -Atc "SELECT 42"; sleep 120']
    depends_on:
      db: {condition: service_healthy}
  extra:
    profiles: [debug]
    image: alpine:3.20
    command: [sleep, 90]
volumes:
  dbdata:
YAML
compose up -d >/dev/null; is 'Postgres healthy before app' $? 0
for _ in $(seq 50); do [ "$(compose logs app 2>/dev/null)" = 42 ] && break; sleep .1; done
is 'app queries Postgres by DNS' "$(compose logs app)" 42
is 'disabled Compose profile' "$("$L" ps -q | grep -c extra)" 0
compose exec db psql -U postgres -c 'CREATE TABLE durable AS SELECT 7 AS n' >/dev/null
compose down >/dev/null; is 'database VM retired' "$(stopped)" 'default is stopped'
compose up -d >/dev/null
is 'Linux-owned named volume survives VM' "$(compose exec db psql -U postgres -Atc 'SELECT n FROM durable')" 7
compose down -v >/dev/null; is 'database down' $? 0

# ---- Wave 5: BuildKit, LZ4 SquashFS, Row 91 isolation, ICMPv6 echo, unjournaled disk migration ----

# 1. Row 91: separate network namespaces, cross-network & default-network isolation, same container port
"$L" start >/dev/null
"$L" network create iso-a >/dev/null
"$L" network create iso-b >/dev/null
iso_srv='while :; do printf "HTTP/1.0 200 OK\r\n\r\n%s\n" "$TAG" | nc -l -p 8080 >/dev/null; done'
"$L" run -d --name iso-c1 --network iso-a -e TAG=A1 -p 127.0.0.1:18301:8080 "$I" sh -c "$iso_srv" >/dev/null
"$L" run -d --name iso-c2 --network iso-b -e TAG=B1 -p 127.0.0.1:18302:8080 "$I" sh -c "$iso_srv" >/dev/null
"$L" run -d --name iso-c3 --network iso-a -e TAG=A2 -p 127.0.0.1:18303:8080 "$I" sh -c "$iso_srv" >/dev/null
"$L" run -d --name iso-def -e TAG=DEF -p 127.0.0.1:18304:8080 -p 127.0.0.1:18305:5556 "$I" sh -c 'while :; do printf "HTTP/1.0 200 OK\r\n\r\nP5556\n" | nc -l -p 5556 >/dev/null; done & '"$iso_srv" >/dev/null
sleep .3
is 'same port 8080 across 4 containers' "$(curl -fsS --max-time 3 http://127.0.0.1:18301/) $(curl -fsS --max-time 3 http://127.0.0.1:18302/) $(curl -fsS --max-time 3 http://127.0.0.1:18303/) $(curl -fsS --max-time 3 http://127.0.0.1:18304/)" 'A1 B1 A2 DEF'
is 'container can bind port 5556' "$(curl -fsS --max-time 3 http://127.0.0.1:18305/)" P5556
ip_a1=$("$L" exec iso-c1 sh -c "awk '/iso-c1/{print \$1; exit}' /etc/hosts")
ip_b1=$("$L" exec iso-c2 sh -c "awk '/iso-c2/{print \$1; exit}' /etc/hosts")
ip_a2=$("$L" exec iso-c3 sh -c "awk '/iso-c3/{print \$1; exit}' /etc/hosts")
is 'same-network peer by DNS' "$("$L" exec iso-c1 wget -qO- -T 3 http://iso-c3:8080/)" A2
is 'same-network peer by IP' "$("$L" exec iso-c1 wget -qO- -T 3 "http://$ip_a2:8080/")" A2
"$L" exec iso-c1 wget -qO- -T 2 http://iso-c2:8080/ >/dev/null 2>&1; is 'cross-network DNS isolated' "$( [ $? -ne 0 ] && echo ok )" ok
"$L" exec iso-c1 wget -qO- -T 2 "http://$ip_b1:8080/" >/dev/null 2>&1; is 'cross-network IP isolated' "$( [ $? -ne 0 ] && echo ok )" ok
"$L" exec iso-def wget -qO- -T 2 "http://$ip_a1:8080/" >/dev/null 2>&1; is 'default-network IP isolated from named net' "$( [ $? -ne 0 ] && echo ok )" ok
"$L" rm -f iso-c1 iso-c2 iso-c3 iso-def >/dev/null
"$L" network rm iso-a iso-b >/dev/null

# 2. ICMPv6 echo (global unicast + unreachable timeout + loopback)
has 'ICMPv6 loopback echo' "$("$L" run --rm "$I" ping -6 -c 1 -W 2 ::1 2>&1)" ', 0% packet loss'
"$L" run --rm "$I" ping -6 -c 1 -W 1 2001:db8::1 >/dev/null 2>&1; is 'ICMPv6 unreachable has no fake reply' "$( [ $? -ne 0 ] && echo ok )" ok
if ping6 -n -c 1 2606:4700:4700::1111 >/dev/null 2>&1; then
  has 'ICMPv6 global echo' "$("$L" run --rm "$I" ping -6 -c 1 -W 3 2606:4700:4700::1111 2>&1)" ', 0% packet loss'
fi

# 3. Row 93: LZ4 SquashFS shrinks compressible layer and round-trips through save/load
mkdir -p "$W/lz4-ctx"
printf 'FROM %s\nRUN dd if=/dev/zero bs=1024 count=64 2>/dev/null | tr "\\0" "A" >/big.txt\n' "$I" >"$W/lz4-ctx/Dockerfile"
"$L" build -q -t lz4-test:1 "$W/lz4-ctx" >/dev/null
"$L" save -o "$W/lz4.tar" lz4-test:1; "$L" rmi lz4-test:1 >/dev/null; "$L" load -i "$W/lz4.tar" >/dev/null
is 'LZ4 SquashFS roundtrip content' "$("$L" run --rm lz4-test:1 sh -c 'wc -c </big.txt')" 65536
"$L" rmi lz4-test:1 >/dev/null

# 4. Safe migration of existing unjournaled profile and volume disks (plus rollback safety)
"$L" run -d --name mig-kept "$I" sh -c 'echo mig-ok >/kept.txt; echo mig-log' >/dev/null
"$L" wait mig-kept >/dev/null
"$L" vm stop >/dev/null
mig_prof="$LINACK_DATA_DIR/profiles/default"
"$L" run --rm --cold -v "$mig_prof:/prof" "$I" sh -ec 'apk add -q e2fsprogs e2fsprogs-extra >/dev/null; tune2fs -f -O ^has_journal /prof/containers.ext >/dev/null; e2fsck -fy /prof/containers.ext >/dev/null || true'
is 'profile disk stripped of journal' "$(clack -e 'let f=std::fs::File::open(std::env::args()[1].as_str()).unwrap(); let mut sb=vec![0u8;1024]; f.read_exact_at(&mut sb,1024).unwrap(); println!("{}", (sb[92]&4)!=0);' -- "$mig_prof/containers.ext")" false
"$L" start >/dev/null
is 'profile disk migrated to journal on first start' "$(clack -e 'let f=std::fs::File::open(std::env::args()[1].as_str()).unwrap(); let mut sb=vec![0u8;1024]; f.read_exact_at(&mut sb,1024).unwrap(); println!("{}", (sb[92]&4)!=0);' -- "$mig_prof/containers.ext")" true
is 'migrated profile keeps container data' "$("$L" cp mig-kept:/kept.txt "$W/mig-kept.txt" && cat "$W/mig-kept.txt")" mig-ok
is 'migrated profile keeps container logs' "$("$L" logs mig-kept)" mig-log
"$L" rm -f mig-kept >/dev/null
"$L" volume create mig-vol >/dev/null
mig_vdir="$LINACK_DATA_DIR/volumes/mig-vol"
"$L" run --rm --cold -v "$mig_vdir:/v" "$I" sh -ec 'apk add -q e2fsprogs >/dev/null; mkdir -p /tmp/s/a /tmp/s/b /tmp/s/lost+found; echo vol-ok >/tmp/s/a/f; ln /tmp/s/a/f /tmp/s/b/h; chown 123:456 /tmp/s/a/f; chmod 6750 /tmp/s/a/f; ln -s a/f /tmp/s/l; echo rescued >/tmp/s/lost+found/keep; truncate -s 16M /tmp/s/hole; truncate -s 64M /v/data.ext; mke2fs -q -t ext2 -b 4096 -d /tmp/s /v/data.ext'
printf '1' >"$mig_vdir/.linux-volume"
mkdir -p "$W/mig-vctx"; printf 'FROM %s\nVOLUME /vdata\n' "$I" >"$W/mig-vctx/Dockerfile"
"$L" build -q -t mig-vol-img:1 "$W/mig-vctx" >/dev/null
is 'volume disk migrated and preserves hardlink' "$("$L" run --rm -v mig-vol:/vdata mig-vol-img:1 sh -ec 'test "$(stat -c %i /vdata/a/f)" = "$(stat -c %i /vdata/b/h)"; cat /vdata/l')" vol-ok
is "migration keeps ownership, modes, sparse files and recovered data" "$("$L" run --rm -v mig-vol:/vdata mig-vol-img:1 sh -ec 'cd /vdata; stat -c %u:%g:%a b/h; stat -c %s:%b hole; cat lost+found/keep')" "$(printf '123:456:6750\n16777216:0\nrescued')"
is 'volume disk now has journal' "$(clack -e 'let f=std::fs::File::open(std::env::args()[1].as_str()).unwrap(); let mut sb=vec![0u8;1024]; f.read_exact_at(&mut sb,1024).unwrap(); println!("{}", (sb[92]&4)!=0);' -- "$mig_vdir/data.ext")" true
"$L" volume rm mig-vol >/dev/null; "$L" rmi mig-vol-img:1 >/dev/null
"$L" vm stop >/dev/null
bad_prof="$LINACK_DATA_DIR/profiles/migbad"
mkdir -p "$bad_prof"
clack -e 'use std::io::Write; let mut b=vec![0u8;65536]; b[1080]=0x53; b[1081]=0xef; std::fs::File::create(std::env::args()[1].as_str()).unwrap().write_all(&b).unwrap();' -- "$bad_prof/containers.ext"
bad_sha=$(shasum -a 256 "$bad_prof/containers.ext" | awk '{print $1}')
"$L" vm start migbad >/dev/null 2>&1; is 'corrupt disk migration fails' "$( [ $? -ne 0 ] && echo ok )" ok
is 'corrupt disk kept untouched' "$(shasum -a 256 "$bad_prof/containers.ext" | awk '{print $1}')" "$bad_sha"
is 'corrupt disk leaves no .migrating' "$( [ ! -e "$bad_prof/containers.ext.migrating" ] && echo ok )" ok
rm -rf "$bad_prof"

# 5. BuildKit (unmodified docker CLI + buildx + compose with NO env vars, plus docker-container driver)
if command -v docker >/dev/null && [ -x /opt/homebrew/bin/docker-buildx ]; then
  "$L" engine >"$W/engine-bk" 2>&1 & api=$!
  sock=$LINACK_DATA_DIR/profiles/default/docker.sock
  for _ in $(seq 80); do curl -sf --unix-socket "$sock" http://localhost/_ping >/dev/null && break; sleep .05; done
  mkdir -p "$W/bk-docker/cli-plugins" "$W/bk-ctx" "$W/bk-out"
  ln -sf /opt/homebrew/bin/docker-buildx "$W/bk-docker/cli-plugins/docker-buildx"
  if [ -n "${LINACK_COMPOSE_PLUGIN:-}" ] && [ -x "$LINACK_COMPOSE_PLUGIN" ]; then
    ln -sf "$LINACK_COMPOSE_PLUGIN" "$W/bk-docker/cli-plugins/docker-compose"
  elif [ -n "${LINACK_CLIENT_CONFIG:-}" ] && [ -x "$LINACK_CLIENT_CONFIG/cli-plugins/docker-compose" ]; then
    ln -sf "$LINACK_CLIENT_CONFIG/cli-plugins/docker-compose" "$W/bk-docker/cli-plugins/docker-compose"
  fi
  dbk() { env -u DOCKER_CONTEXT -u DOCKER_BUILDKIT -u COMPOSE_BAKE DOCKER_CONFIG="$W/bk-docker" DOCKER_HOST="unix://$sock" docker "$@"; }
  printf 'FROM %s\nRUN echo bk-plain-ok >/msg\n' "$I" >"$W/bk-ctx/Dockerfile"
  dbk build --progress=plain -t bk-e2e-plain:1 "$W/bk-ctx" >"$W/bk-progress" 2>&1; is 'BuildKit docker build (no env vars)' $? 0
  is 'BuildKit docker build output' "$(dbk run --rm bk-e2e-plain:1 cat /msg)" bk-plain-ok
  has "BuildKit started on demand" "$("$L" ps)" _linack_buildkit
  has "BuildKit reports load progress" "$(cat "$W/bk-progress")" "loading image bk-e2e-plain:1"
  printf 'FROM bk-e2e-plain:1\nARG KEY\nRUN --mount=type=cache,target=/cache echo "$KEY" >>/cache/list && cp /cache/list /list\n' >"$W/bk-ctx/Dockerfile.cache"
  for key in first second; do
    dbk build -q -f "$W/bk-ctx/Dockerfile.cache" --build-arg KEY="$key" -t bk-e2e-cache:1 "$W/bk-ctx" >/dev/null; is "BuildKit build from local base ($key)" $? 0
  done
  is "BuildKit cache mount survives a rebuild" "$(dbk run --rm --pull never bk-e2e-cache:1 cat /list | xargs)" "first second"
  echo 'e2e-sec-99' >"$W/bk-sec.txt"
  eval "$(ssh-agent -s)" >/dev/null; bk_ssh_pid="$SSH_AGENT_PID"
  cat >"$W/bk-ctx/Dockerfile.adv" <<'DF'
# syntax=docker/dockerfile:1
FROM alpine:3.20 AS b
RUN --mount=type=cache,target=/c --mount=type=secret,id=s --mount=type=ssh sh <<EOF
set -e
cat /run/secrets/s >/s.out
test -S "\$SSH_AUTH_SOCK"
echo ok >/ssh.out
echo cv >/c/v && cp /c/v /c.out
EOF
COPY <<EOF /h.txt
heredoc-ok
EOF
FROM alpine:3.20 AS mid
COPY --from=b /s.out /s.out
COPY --from=b /ssh.out /ssh.out
COPY --from=b /c.out /c.out
COPY --from=b /h.txt /h.txt
FROM alpine:3.20 AS last
RUN echo skip >/skip
DF
  dbk buildx build -q -f "$W/bk-ctx/Dockerfile.adv" --secret id=s,src="$W/bk-sec.txt" --ssh default --target mid --load -t bk-e2e-adv:1 "$W/bk-ctx" >/dev/null; is 'BuildKit buildx cache+secret+ssh+heredoc+target+load' $? 0
  is 'BuildKit buildx adv contents' "$(dbk run --rm bk-e2e-adv:1 sh -ec 'test ! -e /skip; echo "$(cat /s.out) $(cat /ssh.out) $(cat /c.out) $(cat /h.txt)"')" 'e2e-sec-99 ok cv heredoc-ok'
  dbk buildx build -q -f "$W/bk-ctx/Dockerfile.adv" --secret id=s,src="$W/bk-sec.txt" --ssh default --target mid --output "type=local,dest=$W/bk-out" "$W/bk-ctx" >/dev/null; is 'BuildKit buildx --output local' $? 0
  is 'BuildKit buildx --output file' "$(cat "$W/bk-out/h.txt")" heredoc-ok
  kill "$bk_ssh_pid" 2>/dev/null || true; bk_ssh_pid=
  printf 'FROM %s\nRUN uname -m >/arch\n' "$I" >"$W/bk-ctx/Dockerfile.mp"
  dbk buildx build -q -f "$W/bk-ctx/Dockerfile.mp" --platform linux/arm64,linux/amd64 --load -t bk-e2e-mp:1 "$W/bk-ctx" >/dev/null; is 'BuildKit multi-platform --load' $? 0
  is 'BuildKit multi-platform arm64+amd64' "$(dbk run --pull never --rm --platform linux/arm64 bk-e2e-mp:1 cat /arch) $(dbk run --pull never --rm --platform linux/amd64 bk-e2e-mp:1 cat /arch)" 'aarch64 x86_64'
  printf 'FROM %s\nRUN echo bk-fail-msg >&2; exit 42\n' "$I" >"$W/bk-ctx/Dockerfile.err"
  bk_err=$(dbk build --progress=plain -f "$W/bk-ctx/Dockerfile.err" "$W/bk-ctx" 2>&1 || true)
  has 'BuildKit error text' "$bk_err" 'exit code: 42'
  dbk buildx create --name e2edc --driver docker-container --bootstrap >/dev/null 2>&1; is 'BuildKit docker-container bootstrap' $? 0
  dbk buildx build --builder e2edc -q --load -t bk-e2e-dc:1 "$W/bk-ctx" >/dev/null; is 'BuildKit docker-container --load' $? 0
  is 'BuildKit docker-container image' "$(dbk run --rm bk-e2e-dc:1 cat /msg)" bk-plain-ok
  dbk buildx rm e2edc >/dev/null 2>&1
  if [ -x "$W/bk-docker/cli-plugins/docker-compose" ]; then
    mkdir -p "$W/bk-comp"
    printf 'FROM %s\nRUN echo comp-bk-ok >/ok\n' "$I" >"$W/bk-comp/Dockerfile"
    printf 'name: bke2e\nservices:\n  app:\n    build: .\n    command: ["sh","-c","cat /ok; exec sleep 60"]\n' >"$W/bk-comp/compose.yaml"
    (cd "$W/bk-comp" && dbk compose build >/dev/null 2>&1 && dbk compose up -d --build >/dev/null 2>&1); is 'BuildKit docker compose up --build' $? 0
    is 'BuildKit docker compose exec' "$(cd "$W/bk-comp" && dbk compose exec -T app cat /ok)" comp-bk-ok
    (cd "$W/bk-comp" && dbk compose down -v >/dev/null 2>&1)
  fi
  dbk rmi bk-e2e-cache:1 bk-e2e-plain:1 bk-e2e-adv:1 bk-e2e-mp:1 bk-e2e-dc:1 >/dev/null 2>&1 || true
  kill "$api" 2>/dev/null; wait "$api" 2>/dev/null; api=
  is "Engine removes owned BuildKit worker" "$("$L" ps -a 2>/dev/null | grep -c _linack_buildkit)" 0
  is "Engine releases registry staging files" "$(find "$LINACK_CACHE_DIR/run" -name "bkreg-*" | wc -l | tr -d " ")" 0
  "$L" vm stop >/dev/null
fi

echo "$passed passed, $failed failed"
[ "$failed" = 0 ]
