# Architecture

Linack is one Clack program (built with Clack 0.10.3). Platform-specific interfaces and the compression adapter use C or Objective-C:

| File | What it does |
| --- | --- |
| `platform/macos/linack_vz.m` | Starts and stops a microVM with Apple's Virtualization framework, connects to it |
| `platform/linux/linack_ns.c` | The guest agent: the first process in the microVM. No C library, under 100 KB |
| `platform/linack_platform.h` | File descriptors, socket relay and terminal |
| `platform/decode.c` | Streaming adapter for the bundled BSD Zstandard decoder |

The Clack side: `main.cl` (commands), `engine.cl` (optional HTTP adapter), `vm.cl` (microVMs and warm profiles), `client.cl` (the protocol), `net.cl` (network), `oci.cl` (images and registries), `layer.cl` (layers), `builder.cl` (Dockerfiles), `compose.cl` (YAML subset and service orchestration), `boot.cl` (boot files), `update.cl`.

## Start of a microVM

`linack init`, or the first command that needs it, downloads four files of the Alpine Linux 3.21.10 release: kernel, module disk, first modules and the small root file system. Their SHA-256 sums are in `src/boot.cl`. They come from the release folder, whose files do not change; packages in Alpine's repository are replaced with each security fix, so a fixed version would stop being available. Linack unpacks the kernel, because the framework starts only a plain one, and adds the agent to the root file system.

The agent loads the modules, mounts Rosetta and the image store, and listens on a virtio socket. Swap setup runs independently; the network interface modules load only for NAT.

- **Cold:** the microVM belongs to the `linack` process. When that ends, also by `kill -9`, macOS ends the microVM.
- **Warm:** `linack start` leaves a process in the background that owns the microVM and passes connections on from a private Unix socket. `run` uses the warm microVM `default` when it is there, unless `--cold` asks for a new one. `run -d` starts it if needed, and it ends when the last `--rm` container exits and the last client disconnects. Detached containers without `--rm` retain their logs and keep the VM until removed. An explicit `linack start` keeps the VM up until stopped.

The binary needs the entitlement `com.apple.security.virtualization`. Releases have it; `scripts/sign_local.sh` adds it to your own build.

## Images

A layer is never unpacked on the Mac. Linack reads the archive as a stream and writes a read-only squashfs file: owners, modes, capabilities, hard links and names that differ only in case stay exact, which a folder on a Mac cannot do, and a hostile archive has no file system to write to. Whiteouts become those of overlayfs.

The guest mounts these files through a read-only share, puts them on top of each other with overlayfs and adds a writable layer in memory. What does not fit into memory goes to a scratch disk of up to 16 GB. The file of that disk is sparse and has no name, so its space is free again when the microVM ends.

Plain, gzip (system `gzip`) and zstd (built in) layers work on stock macOS. Each is stored once in `~/.cache/linack/oci/rootfs`, however many images use it, and `~/.cache/linack/CACHEDIR.TAG` marks the cache root. Unreferenced layers are swept automatically after builds and container removal, and pulls/builds enforce a throttled `LINACK_MAX_CACHE_BYTES` cap (4 GiB by default, `0` disables). `linack gc [--all] [--older-than AGE] [--max-size SIZE]` evicts unreferenced layers first, then oldest-unused build-cache entries, then oldest-unused non-running images while protecting active leases and retained containers. Only rootfs layer bytes count toward the cap; it is a throttled target, not a quota. `gc --all` also clears unused build records and, when no live lease is detected, the build mount cache. A size or age limit can evict **locally built and imported images**, so save anything irreplaceable separately. Boot files, named volumes, build mounts and temporary work are not subject to this size target.

## Containers

Each container has its own mount, process, host name, IPC and network namespaces, `/dev` and `/proc`. `--memory`, `--cpus` and `--pids-limit` apply to cgroup v2 groups inside the VM. `--ulimit nofile=1024:4096` sets Linux soft and hard resource limits. Root starts with the standard Docker capability mask. `--cap-drop ALL --cap-add CHOWN` restricts it to one capability. `--privileged` enables all guest capabilities, not host hardware access. Exec and health checks inherit these limits. The VM remains the isolation boundary. `--rm` changes nothing either, except with `-d`: an attached container is always removed, a detached one stays listed by `ps -a` until `linack rm`.

Shared folders use virtiofs. Files that a container creates there belong to you on the Mac. Warm microVMs add and release entries in a multiple-directory share as containers come and go. `-v name:/path` keeps a folder in `~/.local/share/linack/volumes`. A new, empty named volume at an image-declared `VOLUME` uses a sparse 4 GiB Linux filesystem (`data.ext`) for ownership, case sensitivity and hard links. This is single-mount: stop the database cleanly, back it up, and do not edit the disk while mounted. Other named volumes and bind mounts retain Mac filesystem semantics; Linux `chown` may fail there. Image volumes without a user mount are temporary tmpfs, not durable anonymous volumes.

`linack exec NAME` targets a running container; use `linack exec --vm` for the VM itself. `stop NAME` prefers a running container over a VM; `vm stop NAME` is unambiguous. Container stop honors `STOPSIGNAL` (default TERM), then KILL after the timeout. `always` and `unless-stopped` also run at VM startup; the latter honors manual stops. `on-failure` operates within the VM lifetime. `start NAME` and `restart NAME` reuse the saved guest request, writable layer, identity and port numbers for detached containers without `--rm`. Stopped `cp` sees the root filesystem, not the contents of detached mounts. `commit` streams changes into an image; it excludes mounted data and does not quiesce a live process. `pause` and `unpause` use the cgroup freezer. `attach` follows new output and reconnects open stdin (use `--no-stdin` for output only). `-dit` allocates a PTY. `logs --since` accepts integer durations, epoch seconds and UTC timestamps at second resolution. Logs keep a rolling window of roughly 8–16 MiB. Explicit `vm start` remembers CPUs, RAM, network and Rosetta, not folder shares. A sparse 4 GiB Linux disk per warm profile persists detached, retained containers, their logs and requests. The guest clears stale PIDs on startup and syncs on orderly shutdown. New profile and Linux volume disks have a 16 MiB JBD2 journal. Linux replays it after a crash. Unsynced writes can still be lost, and older disks remain unjournaled. The guest requests firmware power-off (PSCI on Apple silicon) after sync and unmount. Only newly created disks are formatted. Use named volumes for persistent data. `--init` inserts a signal-forwarding PID 1 that reaps children. `logs -ft --tail 50`, `port`, `inspect` and `stats --no-stream` query the VM without a separate daemon.

## Network

- **`user`, the default:** in each container every address counts as local, and a BPF program hands new connections to the agent. The agent passes them to the Mac over a virtio socket, and `linack` opens them there as ordinary connections. So they go the way of all other programs on the Mac, also through a VPN, which often blocks the network that macOS makes for virtual machines. TCP and UDP over IPv4 work; ICMP, and therefore `ping`, does not. The guest queues outbound TCP SYNs until the upstream connection succeeds; refused connections return an error from `connect` itself. Guest TCP and UDP use bounded poll tables (256 flows each per network namespace). The Mac uses a worker per flow.
- **`nat`:** the network of the Virtualization framework, with an address for the microVM that `linack status` shows. Containers of the microVM share it.
- **`none`:** nothing but the container itself.

In the default and user-defined networks `host.linack.internal` (also `host.docker.internal`) is the Mac. `-p 8080:80` opens port 8080 for this Mac only, `-p 0.0.0.0:8080:80` for others, too. Append `/udp` to publish a UDP port. With `network create NAME` and `run --network NAME`, the guest assigns each endpoint an address in 10.89.0.0/16. The host DNS responder sees only names and aliases on shared networks. Peer TCP and UDP flows connect in the destination namespace directly inside the VM. `-p 80` selects a free host port. Matching ranges up to 128 ports and bracketed IPv6 host TCP and UDP binds (to guest IPv4) work. Host-side listeners can still accept before a guest service is ready. Use an application healthcheck. `--network container:NAME` joins a running peer’s network namespace; keep the owner running for egress. Outbound IPv6, host networking and ICMP in user mode are not supported. DNS prefers the longest matching domain from `scutil --dns`; this is not full macOS per-interface resolver policy. `--dns` overrides the embedded resolver.

## Dockerfiles

`FROM` with `AS` and `--platform`, `ARG`, `ENV`, `WORKDIR`, `COPY` with `--from`, `--chown`, octal or symbolic `--chmod`, `--link`, `--parents` and `--exclude` (local context paths and stage files), `ADD` of local files, `RUN`, `CMD`, `ENTRYPOINT`, `USER`, `SHELL`, `LABEL` and `EXPOSE`. `.dockerignore` is read. Stages that the result does not need are left out. `build --platform linux/arm64,linux/amd64 -t REGISTRY/NAME:TAG --push .` builds sequentially, uploads each manifest by digest, then updates the tag with an OCI index. For already-built variants use `push --platform linux/arm64,linux/amd64 REGISTRY/NAME:TAG`.

A simple single-file COPY into an empty scratch stage can write a layer directly on the host. Other filesystem steps use one cold microVM with tar frames streamed directly into the layer writer. After each step the agent sends back what changed, which becomes a layer. A step runs again only if its text, its variables, the files it copies or a step before it have changed; `--no-cache` runs all.

Up to three independent stages run concurrently on one build VM. Use `build --ssh default` to authorize `RUN --mount=type=ssh,required` to use the agent at `SSH_AUTH_SOCK` (or `--ssh ID=/socket` with `id=ID`). No private key files are copied. Only forward an agent to trusted builds. Use `--cache-to type=local,dest=DIR` and `--cache-from type=local,src=DIR` or `type=registry,ref=REGISTRY/NAME:TAG` to transfer build layers. This format is Linack-specific, not BuildKit. Import only trusted caches: they supply executable layers and image tags. Exports include intermediate layers, not cache-mount contents.

`RUN` and `COPY` accept here-documents. `ADD` unpacks local tar archives (gzip, bzip2 and xz via the corresponding host tools) and downloads HTTP(S) files with optional `--checksum=sha256:HEX`. `RUN --mount` supports cache, bind from the context or a stage, tmpfs and secret (`build --secret id=KEY,src=FILE`). Cache contents persist under `~/.cache/linack/build-cache`; mount contents themselves are not committed. As with any build secret, use trusted Dockerfiles and keep the input outside the context. `HEALTHCHECK`, `VOLUME`, `STOPSIGNAL` and `ONBUILD` are retained in image metadata. A child stage executes inherited triggers.

## Registry and Compose

`login`, `logout`, `tag`, `push`, `save`, `load` and `inspect` use the same local image index as `pull`. Linack uses `~/.config/linack/auth.json` first, then Docker credentials. Provide a private CA via `SSL_CERT_FILE` or `~/.config/linack/certs.d/HOST/ca.crt`. `save` emits a Docker manifest and OCI layout in the same archive. `load` reads the outer tar into private, digest-named temporary files and converts layer contents without extracting them on the host.

`compose [--profile NAME] [-f FILE] [-p PROJECT]` supports `up [-d] [--build]`, `down [-v]`, `ps`, `logs [-f]`, `exec`, `stop`, `restart` and `build`. Services use project-scoped network and volume names, with service-name aliases on the default network. Startup follows `depends_on` and polls healthchecks for `service_healthy`; detached containers also report `State.Health` in inspect. Use `--health-cmd`, `--health-interval`, `--health-timeout`, `--health-retries`, `--health-start-period` or `--no-healthcheck` with `run -d`. The YAML subset includes indentation, inline maps and lists, short port and volume syntax and `${VAR:-default}` interpolation. It is not a general YAML processor.

## Optional Docker API adapter

`linack engine` runs in the foreground, holds the default VM and prints its owner-only Unix socket location (`export DOCKER_HOST="$(linack engine --host)"`). It never listens on TCP. Stop it with Ctrl-C. A stale socket is replaced at the next start. This is an experimental subset negotiating API 1.45. The stock Docker CLI exercises image listing, inspect, tag and removal; create, start, list, inspect, logs, wait, interactive attach/exec, resize, stop, kill, pause, restart, copy, top, diff, export, commit, prune and remove; local volume and bridge network operations; limited stats (CPU, RSS, VM memory limit and PIDs) and adapter-local container events (last 256, not durable). Local builds use `DOCKER_BUILDKIT=0 docker build`; a BuildKit session is not implemented. Chunked and fixed-size requests are limited to 1 MiB JSON or 1 GiB uploads. Create and exec handles are in memory; IDs are names and detached logs merge stdout/stderr. Only started containers are persistent. A bind of the Engine socket at its actual path or `/var/run/docker.sock` authorizes a VM-local socket relay with full Engine authority. The host selects the target and revokes the grant on container exit. No registry header authentication or live network connect/disconnect. To run the optional real-client tests set `LINACK_CLIENT_CONFIG` to a private Docker config with compose/buildx in cli-plugins, `LINACK_TC_PYTHON` to Python with Testcontainers, and `LINACK_DEVCONTAINER` to the Dev Containers CLI. The classic builder is deprecated by Docker; explicitly set `DOCKER_BUILDKIT=0` (and `COMPOSE_BAKE=false` for Compose).

## Protocol

A frame is one byte for its kind, four for the length and the content. The first frame is the request, a list of `key=value` texts. Then the host sends `I` input, `E` its end, `W` the size of the window and `K` a signal; the guest sends `O` output, `e` errors, `T` layer data, `S` started, `M` a message and `X` the exit code and `A` stdin credit so signals do not queue behind blocked input. Restart old warm VMs after upgrading the agent. The kinds are listed at the top of `linack_ns.c`.

## Not there

Linux and Intel hosts, full Docker Engine/BuildKit parity, YAML anchors and advanced Compose extensions.
