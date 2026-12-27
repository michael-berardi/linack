# Architecture

Linack is one Clack program. Two small parts are in other languages, because Clack cannot call these interfaces itself:

| File | What it does |
| --- | --- |
| `platform/macos/linack_vz.m` | Starts and stops a microVM with Apple's Virtualization framework, connects to it |
| `platform/linux/linack_ns.c` | The guest agent: the first process in the microVM. No C library, under 80 KB |
| `platform/linack_platform.h` | File descriptors and the terminal, for both |

The Clack side: `main.cl` (commands), `vm.cl` (microVMs and warm profiles), `client.cl` (the protocol), `net.cl` (network), `oci.cl` (images and registries), `layer.cl` (layers), `builder.cl` (Dockerfiles), `compose.cl` (YAML subset and service orchestration), `boot.cl` (boot files), `update.cl`.

## Start of a microVM

`linack init`, or the first command that needs it, downloads four files of the Alpine Linux 3.21.10 release: kernel, module disk, first modules and the small root file system. Their SHA-256 sums are in `src/boot.cl`. They come from the release folder, whose files do not change; packages in Alpine's repository are replaced with each security fix, so a fixed version would stop being available. Linack unpacks the kernel, because the framework starts only a plain one, and adds the agent to the root file system.

The agent loads the modules, mounts Rosetta and the image store, and listens on a virtio socket. That takes about 0.4 seconds from the start of the command.

- **Cold:** the microVM belongs to the `linack` process. When that ends, also by `kill -9`, macOS ends the microVM.
- **Warm:** `linack start` leaves a process in the background that owns the microVM and passes connections on from a private Unix socket. `run` uses the warm microVM `default` when it is there, unless `--cold` asks for a new one. `run -d` starts it if needed, and it ends when the last `--rm` container exits and the last client disconnects. Detached containers without `--rm` retain their logs and keep the VM until removed. An explicit `linack start` keeps the VM up until stopped.

The binary needs the entitlement `com.apple.security.virtualization`. Releases have it; `scripts/sign_local.sh` adds it to your own build.

## Images

A layer is never unpacked on the Mac. Linack reads the archive as a stream and writes a read-only squashfs file: owners, modes, capabilities, hard links and names that differ only in case stay exact, which a folder on a Mac cannot do, and a hostile archive has no file system to write to. Whiteouts become those of overlayfs.

The guest mounts these files through a read-only share, puts them on top of each other with overlayfs and adds a writable layer in memory. What does not fit into memory goes to a scratch disk of up to 16 GB. The file of that disk is sparse and has no name, so its space is free again when the microVM ends.

Layers may be plain, gzip or, if a `zstd` program is installed, zstd archives. Each is stored once in `~/.cache/linack/oci/rootfs`, however many images use it, and `~/.cache/linack/CACHEDIR.TAG` marks the cache root. Unreferenced layers are swept automatically after builds and container removal, and pulls/builds enforce a throttled `LINACK_MAX_CACHE_BYTES` cap (4 GiB by default, `0` disables). `linack gc [--all] [--older-than AGE] [--max-size SIZE]` evicts unreferenced layers first, then oldest-unused build-cache entries, then oldest-unused non-running images without touching any image or layer used by a running container.

## Containers

Each container has its own mount, process, host name, IPC and network namespaces, `/dev` and `/proc`. `--memory`, `--cpus` and `--pids-limit` apply to cgroup v2 groups inside the VM. `--privileged` changes nothing: a container is root in its microVM. `--rm` changes nothing either, except with `-d`: an attached container is always removed, a detached one stays listed by `ps -a` until `linack rm`.

Shared folders use virtiofs. Files that a container creates there belong to you on the Mac. Warm microVMs add and release entries in a multiple-directory share as containers come and go. `-v name:/path` keeps a folder in `~/.local/share/linack/volumes`.

`linack exec NAME` targets a running container; use `linack exec --vm` for the VM itself. `stop NAME` prefers a running container over a VM; `vm stop NAME` is unambiguous. Container stop honors `STOPSIGNAL` (default TERM), then KILL after the timeout. Restart policies operate within the VM lifetime. A live restart reuses the writable layer; restarting an exited container recreates it. Use named volumes for persistent data. `--init` inserts a signal-forwarding PID 1 that reaps children. `logs -ft --tail 50`, `port`, `inspect` and `stats --no-stream` query the VM without a separate daemon.

## Network

- **`user`, the default:** in each container every address counts as local, and a BPF program hands new connections to the agent. The agent passes them to the Mac over a virtio socket, and `linack` opens them there as ordinary connections. So they go the way of all other programs on the Mac, also through a VPN, which often blocks the network that macOS makes for virtual machines. TCP and UDP over IPv4 work; ICMP, and therefore `ping`, does not. A connection to a server that does not answer is accepted first and reset later.
- **`nat`:** the network of the Virtualization framework, with an address for the microVM that `linack status` shows. Containers of the microVM share it.
- **`none`:** nothing but the container itself.

In the default and user-defined networks `host.linack.internal` (also `host.docker.internal`) is the Mac. `-p 8080:80` opens port 8080 for this Mac only, `-p 0.0.0.0:8080:80` for others, too. Append `/udp` to publish a UDP port. With `network create NAME` and `run --network NAME`, the guest assigns each endpoint an address in 10.89.0.0/16. The host DNS responder sees only names and aliases on shared networks. Peer TCP and UDP flows connect in the destination namespace directly inside the VM. The proxy verifies the upstream connection before relaying data; the local TCP handshake can finish before a refused connection is reset.

## Dockerfiles

`FROM` with `AS` and `--platform`, `ARG`, `ENV`, `WORKDIR`, `COPY` with `--from`, `--chown` and `--chmod`, `ADD` of local files, `RUN`, `CMD`, `ENTRYPOINT`, `USER`, `SHELL`, `LABEL` and `EXPOSE`. `.dockerignore` is read. Stages that the result does not need are left out.

All steps of a build run in one cold microVM. After each step the agent sends back what changed, which becomes a layer. A step runs again only if its text, its variables, the files it copies or a step before it have changed; `--no-cache` runs all.

`RUN` and `COPY` accept here-documents. `ADD` unpacks local tar archives (gzip, bzip2 and xz via the corresponding host tools) and downloads HTTP(S) files. `RUN --mount` supports cache, bind from the context or a stage, tmpfs and secret (`build --secret id=KEY,src=FILE`). Cache contents persist under `~/.cache/linack/build-cache`; mount contents themselves are not committed. As with any build secret, use trusted Dockerfiles and keep the input outside the context. `HEALTHCHECK`, `VOLUME`, `STOPSIGNAL` and `ONBUILD` are retained in image metadata. A child stage executes inherited triggers.

## Registry and Compose

`login`, `logout`, `tag`, `push`, `save`, `load` and `inspect` use the same local image index as `pull`. Linack uses `~/.config/linack/auth.json` first, then Docker credentials. Provide a private CA via `SSL_CERT_FILE` or `~/.config/linack/certs.d/HOST/ca.crt`. `save` emits a Docker manifest and OCI layout in the same archive. `load` reads the outer tar into private, digest-named temporary files and converts layer contents without extracting them on the host.

`compose [-f FILE] [-p PROJECT]` supports `up [-d] [--build]`, `down [-v]`, `ps`, `logs [-f]`, `exec`, `stop`, `restart` and `build`. Services use project-scoped network and volume names, with service-name aliases on the default network. Startup follows `depends_on` and polls healthchecks for `service_healthy`; there is no permanent health monitor. The YAML subset includes indentation, inline maps and lists, short port and volume syntax and `${VAR:-default}` interpolation. It is not a general YAML processor.

## Protocol

A frame is one byte for its kind, four for the length and the content. The first frame is the request, a list of `key=value` texts. Then the host sends `I` input, `E` its end, `W` the size of the window and `K` a signal; the guest sends `O` output, `e` errors, `T` layer data, `S` started, `M` a message and `X` the exit code. The kinds are listed at the top of `linack_ns.c`.

## Not there

Linux and Intel hosts, Docker Engine API compatibility, YAML anchors and advanced Compose extensions.
