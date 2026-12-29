"""Regression tests for wedged VM detection, client RPC timeouts, SIGTERM escalation, and recovery."""
import fcntl
import json
import os
import signal
import socket
import struct
import subprocess
import sys
import tempfile
import threading
import time


def read_exact(conn, n):
    buf = b""
    while len(buf) < n:
        chunk = conn.recv(n - len(buf))
        if not chunk:
            return None
        buf += chunk
    return buf


def send_frame(conn, kind, body=b""):
    conn.sendall(struct.pack("<BI", kind, len(body)) + body)


def start_wedged_mock(profile_dir, answer_hold=True):
    """Emulates a wedged _vm-host: holds profile lock, accepts vm.sock, hangs on R/Q/?."""
    os.makedirs(profile_dir, exist_ok=True)
    sock_path = os.path.join(profile_dir, "vm.sock")
    state_path = os.path.join(profile_dir, "state.json")
    lock_path = os.path.join(profile_dir, "lock")
    if os.path.exists(sock_path):
        os.unlink(sock_path)

    # Child process holding the flock on lock_path (represents wedged _vm-host PID).
    holder = subprocess.Popen(
        [
            sys.executable,
            "-c",
            (
                "import fcntl, sys, time\n"
                "f = open(sys.argv[1], 'w')\n"
                "fcntl.flock(f, fcntl.LOCK_EX)\n"
                "sys.stdout.write('LOCKED\\n'); sys.stdout.flush()\n"
                "time.sleep(120)\n"
            ),
            lock_path,
        ],
        stdout=subprocess.PIPE,
        stderr=subprocess.DEVNULL,
    )
    assert holder.stdout.readline().strip() == b"LOCKED"
    threading.Thread(target=holder.wait, daemon=True).start()

    srv = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
    srv.bind(sock_path)
    srv.listen(16)
    srv.settimeout(0.2)

    stop = threading.Event()
    received_k = []
    conns = []

    def handle(conn):
        conns.append(conn)
        conn.settimeout(None)
        try:
            while not stop.is_set():
                hdr = read_exact(conn, 5)
                if not hdr:
                    return
                kind, length = struct.unpack("<BI", hdr)
                body = read_exact(conn, length) if length else b""
                if body is None:
                    return
                if kind == ord("H") and answer_hold:
                    send_frame(conn, ord("H"))
                elif kind == ord("K") and len(body) == 1:
                    received_k.append(body[0])
                # For R, Q, ?, G, etc., deliberately hang without replying.
        except OSError:
            pass

    def accept_loop():
        while not stop.is_set():
            try:
                c, _ = srv.accept()
            except socket.timeout:
                continue
            except OSError:
                break
            threading.Thread(target=handle, args=(c,), daemon=True).start()

    t = threading.Thread(target=accept_loop, daemon=True)
    t.start()

    state = {
        "name": "default",
        "pid": holder.pid,
        "shape": {"cpus": 4, "memory": 2048, "net": "user", "rosetta": True},
        "started": int(time.time()) - 60,
        "on_demand": True,
        "holds": True,
        "credit": True,
        "health": True,
    }
    with open(state_path, "w") as f:
        json.dump(state, f)

    def cleanup():
        stop.set()
        try:
            srv.close()
        except OSError:
            pass
        for c in conns:
            try:
                c.close()
            except OSError:
                pass
        if holder.poll() is None:
            holder.kill()
            holder.wait(timeout=5)

    return holder, received_k, cleanup


def main():
    linack = sys.argv[1]
    run_live = "--live" in sys.argv[2:]
    with tempfile.TemporaryDirectory(dir="/tmp", prefix="lk-w-") as tmp:
        data_dir = os.path.join(tmp, "data")
        cache_dir = os.path.join(tmp, "cache")
        os.makedirs(data_dir, exist_ok=True)
        os.makedirs(cache_dir, exist_ok=True)
        prof_dir = os.path.join(data_dir, "profiles", "default")

        env = os.environ.copy()
        env["LINACK_DATA_DIR"] = data_dir
        env["LINACK_CACHE_DIR"] = cache_dir
        env["LINACK_NO_UPDATE_CHECK"] = "1"
        env["LINACK_RPC_TIMEOUT_MS"] = "1000"
        env["LINACK_SIGNAL_GRACE_MS"] = "300"

        holder, received_k, cleanup = start_wedged_mock(prof_dir, answer_hold=True)
        try:
            # 1. Control-plane RPC (rm -f) times out cleanly instead of hanging.
            t0 = time.monotonic()
            r = subprocess.run([linack, "rm", "-f", "_linack_buildkit"], env=env, capture_output=True, text=True, timeout=10)
            dt = time.monotonic() - t0
            assert r.returncode != 0, f"expected rm failure, got 0: {r.stdout} {r.stderr}"
            assert "timed out" in r.stderr.lower(), f"expected timeout error, got: {r.stderr}"
            assert dt < 5.0, f"rm took too long ({dt:.2f}s)"
            print(f"PASS mock rm timeout ({dt:.2f}s)")

            # 2. vm status reports unresponsive instead of hanging.
            t0 = time.monotonic()
            r = subprocess.run([linack, "vm", "status"], env=env, capture_output=True, text=True, timeout=10)
            dt = time.monotonic() - t0
            assert "unresponsive" in r.stdout.lower(), f"expected unresponsive status, got: {r.stdout} {r.stderr}"
            assert dt < 8.0, f"vm status took too long ({dt:.2f}s)"
            print(f"PASS mock vm status unresponsive ({dt:.2f}s)")

            # 3. SIGTERM during wedged run escalates (TERM -> KILL -> abort) and exits cleanly with 143.
            # Seed a fake cached image ref? No, use exec --vm which goes straight through attend with signals=True?
            # Even better: test run --rm against the mock socket by testing `exec`? `exec` opens session and calls attend(signals=True)!
            # Check: `linack exec _linack_buildkit echo ok` uses signals=True via streams_of!
            t0 = time.monotonic()
            p = subprocess.Popen([linack, "exec", "box", "echo", "ok"], env=env, stdin=subprocess.DEVNULL, stdout=subprocess.PIPE, stderr=subprocess.PIPE)
            time.sleep(0.4)
            p.send_signal(signal.SIGTERM)
            p.wait(timeout=6)
            dt = time.monotonic() - t0
            assert p.returncode == 143, f"expected exit 143 on SIGTERM against wedged VM, got {p.returncode}: {p.stderr.read().decode()}"
            assert 15 in received_k, f"expected SIGTERM (15) forwarded as K frame, got {received_k}"
            assert 9 in received_k, f"expected SIGKILL (9) escalation frame, got {received_k}"
            assert dt < 4.0, f"SIGTERM abort took too long ({dt:.2f}s)"
            print(f"PASS mock SIGTERM escalation against wedged VM (rc={p.returncode}, frames={received_k}, {dt:.2f}s)")

            # 4. vm stop terminates the wedged host PID and cleans socket + state.json.
            t0 = time.monotonic()
            r = subprocess.run([linack, "vm", "stop"], env=env, capture_output=True, text=True, timeout=15)
            dt = time.monotonic() - t0
            assert r.returncode == 0, f"vm stop failed: {r.stdout} {r.stderr}"
            holder.wait(timeout=2)
            assert not os.path.exists(os.path.join(prof_dir, "vm.sock")), "vm.sock not cleaned"
            assert not os.path.exists(os.path.join(prof_dir, "state.json")), "state.json not cleaned"
            print(f"PASS mock vm stop recovery ({dt:.2f}s)")
        finally:
            cleanup()

        if run_live:
            # Reuse the caller's existing image/boot cache if available to avoid redownloading.
            live_env = os.environ.copy()
            live_env["LINACK_DATA_DIR"] = data_dir
            live_env["LINACK_NO_UPDATE_CHECK"] = "1"
            live_env["LINACK_SIGNAL_GRACE_MS"] = "500"

            # 5. Live run: graceful SIGTERM handler inside container still runs cleanly.
            p = subprocess.Popen(
                [linack, "run", "--rm", "alpine:3.20", "sh", "-c", 'trap "echo CAUGHT_TERM; exit 42" TERM; echo READY; sleep 30 & wait $!'],
                env=live_env,
                stdin=subprocess.DEVNULL,
                stdout=subprocess.PIPE,
                stderr=subprocess.PIPE,
                text=True,
            )
            line = p.stdout.readline().strip()
            assert line == "READY", f"expected READY, got {line!r} stderr={p.stderr.read()!r}"
            p.send_signal(signal.SIGTERM)
            out, err = p.communicate(timeout=10)
            assert p.returncode == 42 and "CAUGHT_TERM" in out, f"graceful SIGTERM failed: rc={p.returncode} out={out!r} err={err!r}"
            print("PASS live graceful SIGTERM forwarding")

            # 6. Live run: container ignoring SIGTERM (like Linux PID 1) escalates to SIGKILL promptly.
            t0 = time.monotonic()
            p = subprocess.Popen(
                [linack, "run", "--rm", "alpine:3.20", "sh", "-c", 'trap "" TERM; echo IGNORING; sleep 30'],
                env=live_env,
                stdin=subprocess.DEVNULL,
                stdout=subprocess.PIPE,
                stderr=subprocess.PIPE,
                text=True,
            )
            line = p.stdout.readline().strip()
            assert line == "IGNORING", f"expected IGNORING, got {line!r} stderr={p.stderr.read()!r}"
            t_sig = time.monotonic()
            p.send_signal(signal.SIGTERM)
            p.wait(timeout=10)
            dt = time.monotonic() - t_sig
            assert p.returncode in (137, 143), f"expected 137/143 after SIGTERM escalation, got {p.returncode}"
            assert dt < 4.0, f"SIGTERM escalation took too long ({dt:.2f}s)"
            print(f"PASS live SIGTERM escalation on ignoring container (rc={p.returncode}, {dt:.2f}s)")

            # 7. Live warm VM lifecycle + health flag + echo LINACK_OK.
            r = subprocess.run([linack, "vm", "start"], env=live_env, capture_output=True, text=True, timeout=30)
            assert r.returncode == 0, f"vm start failed: {r.stdout} {r.stderr}"
            try:
                with open(os.path.join(prof_dir, "state.json")) as f:
                    st = json.load(f)
                assert st.get("health") is True, f"expected health=true in state.json: {st}"
                r = subprocess.run([linack, "vm", "status"], env=live_env, capture_output=True, text=True, timeout=15)
                assert r.returncode == 0 and "is running" in r.stdout, f"unexpected vm status: {r.stdout} {r.stderr}"
                r = subprocess.run([linack, "run", "--rm", "alpine:3.20", "echo", "LINACK_OK"], env=live_env, capture_output=True, text=True, timeout=20)
                assert r.returncode == 0 and r.stdout.strip() == "LINACK_OK", f"warm run failed: {r.stdout} {r.stderr}"
                print("PASS live warm VM start + health + run + LINACK_OK")
            finally:
                r = subprocess.run([linack, "vm", "stop"], env=live_env, capture_output=True, text=True, timeout=20)
                assert r.returncode == 0, f"vm stop failed: {r.stdout} {r.stderr}"
            print("PASS live warm VM stop")


if __name__ == "__main__":
    main()
