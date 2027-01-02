# Changelog

## 0.2.11 (2027-01-02)

- Rebuilt and verified on Clack 0.12.0. The commands work as before.

## 0.2.10 (2027-01-02)

- Rebuilt and verified on Clack 0.11.0. The commands work as before.

## 0.2.9 (2027-01-01)

- Rebuilt and verified on Clack 0.10.13 (fixing borrowed-view use-after-free in `splitn`/`rsplitn` and view-returning calls). The commands work as before.

## 0.2.8 (2026-12-29)

- Rebuilt and verified on Clack 0.10.12. The commands work as before.

## 0.2.7 (2026-12-29)

- Bound vsock guest connections (`lk_vm_connect_timeout`) and add a guest liveness watchdog to warm `_vm-host` processes so a wedged guest stops and cleans up its socket and state instead of spinning indefinitely.
- Add bounded client RPC timeouts (`LINACK_RPC_TIMEOUT_MS`, default 30 s) on control-plane operations, warm-VM handshakes, and `vm status` health probes, reporting unresponsive VMs cleanly and allowing `vm stop` / `vm start` to recover locked wedged hosts safely.
- Escalate foreground `SIGINT`/`SIGTERM` forwarding in `attend()` after a short grace period (`LINACK_SIGNAL_GRACE_MS`, default 2 s) to `SIGKILL` and socket abort so `timeout <N> linack run ...` exits promptly even against a wedged VM or a container ignoring `SIGTERM`.
- Add unit and end-to-end regression tests covering wedged VM detection, RPC timeouts, `SIGTERM` escalation, and stale/wedged recovery.

## 0.2.6 (2026-12-29)

- Rebuilt and verified on Clack 0.10.11. The commands work as before.

## 0.2.5 (2026-12-28)

- Rebuilt and verified on Clack 0.10.10. The commands work as before.

## 0.2.4 (2026-12-28)

- Add Docker Engine API registry authentication (`POST /auth`), authenticated image push (`POST /images/<name>/push` with `X-Registry-Auth`), `X-Registry-Auth` forwarding on `POST /images/create`, and `RepoDigests` on image inspection.

## 0.2.3 (2026-12-28)

- Rebuild on Clack 0.10.7 and update documented Clack toolchain references.

## 0.2.2 (2026-12-27)

- Move inline `gitleaks:allow` annotations in vendored `platform/zstd/zstddeclib.c` onto the exact `data_key_lo`/`data_key_hi` AVX-512 `_mm512_srli_epi64` lines so `oss_release_audit.py --leaks` passes cleanly.

## 0.2.1 (2026-12-27)

- Annotate two upstream AVX-512 XXH3 intrinsic lines in vendored `platform/zstd/zstddeclib.c` so secret scanners do not false-positive on `_mm512_loadu_si512(secret)`.

## 0.2.0 (2026-12-27)

Before upgrading, back up important data and shut down any warm Linack VMs you own with the previous binary. Start them again after upgrading to load the new guest agent. The first start of an older profile or Linux volume may need space for a second copy during journal migration.

- Start an official BuildKit worker on demand for the Engine docker driver. Support Docker Buildx and Compose builds, multi-platform loads, and the docker-container driver. Stop the owned worker and remove registry staging files when the adapter exits normally.
- Store nonzero SquashFS data blocks with LZ4 when smaller and overlap config verification with layer downloads. Older uncompressed image layers remain readable.
- Isolate default and named container networks, allow identical container ports in separate namespaces, and forward ICMPv6 echo through the Mac.
- Retain detached writable changes through container stop/start, support stopped copies and `commit`, and add pause, resume, output attach, `--init`, cgroup limits, restart policies, detached PTYs and rolling logs. Retained containers persist across VM shutdown on a journaled profile disk. Unjournaled disks are copied and checked before replacement.
- Add named networks and DNS, real upstream TCP refusal, bounded guest flow tables, ephemeral and UDP port publishing, dynamic warm shares and Linux-owned database volumes. Save explicit VM shape settings.
- Add registry credentials, tag/push/save/load/inspect, built-in zstd decoding, heredocs, build mounts, ADD archives and URLs, streaming build exports, a Compose subset and an optional foreground Docker API adapter. See the architecture guide for limits.
- Fix VM, input, update, layer and archive handling. Mark caches with `CACHEDIR.TAG`, sweep stale work and apply a throttled 4 GiB rootfs eviction target by default. This can remove unused local images; `LINACK_MAX_CACHE_BYTES=0` disables automatic size eviction.
- Add a smaller boot image for cold commands, sparse image layers and parallel independent build stages. [Timings and storage measurements](docs/BENCHMARKS.md) compare two development builds, not the previous release.
- Check the packaged binary and Engine version against the manifest. Keep Linack benchmark pulls out of the user’s image cache.
- The Docker API adapter is a subset. Host networking, live network attachment and full Compose YAML support remain unavailable. See [compatibility and limits](docs/ARCHITECTURE.md).

## 0.1.4 (2026-12-26)

- Keep active exports during concurrent image pulls and builds. A missing or truncated export stops the build instead of caching an empty layer. Rebuild old empty cache records once to verify them.

## 0.1.3 (2026-12-26)

- Wait by name for detached containers without published ports. Repeated status checks no longer leave a thread per client. The 0.1.2 benchmarks cover foreground commands, not the detached cleanup path.

## 0.1.2 (2026-12-26)

- Stop an on-demand microVM after the last detached `--rm` container exits, including natural exits. Protect concurrent starts and leave user-started microVMs running.

## 0.1.1 (2026-12-26)

- Dockerfile builds and file copies reuse temporary memory after every archive entry. Large package installs no longer exhaust the guest agent’s 64 MiB arena. Hard links across folders keep their original target.

## 0.1.0 (2026-12-26)

First release.

- Runs OCI and Docker images in microVMs of Apple's Virtualization framework: one for each command, or a warm one for many.
- `run`, `exec`, `shell`, `ps`, `logs`, `wait`, `cp`, `rm`, `build`, `pull`, `images`, `rmi`, `start`, `stop`, `status`, `list`, `delete`, `init`, `info`, `doctor`, `gc` and `update`.
- x86-64 Linux programs through Rosetta, with `--platform linux/amd64`.
- A Dockerfile builder with a cache for each step and builds in several stages.
- Shared folders and files, standard input, terminals, exit codes, published ports, and a network that also works through a VPN.
- One anonymous update check a day at most, verified updates, one version to go back to.
