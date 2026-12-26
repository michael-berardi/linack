# Architecture

Linack is one Clack program. Two small parts are in other languages, because Clack cannot call these interfaces itself:

| File | What it does |
| --- | --- |
| `platform/macos/linack_vz.m` | Starts and stops a microVM with Apple's Virtualization framework, connects to it |
| `platform/linux/linack_ns.c` | The guest agent: the first process in the microVM. No C library, 55 KB |
| `platform/linack_platform.h` | File descriptors and the terminal, for both |

The Clack side: `main.cl` (commands), `vm.cl` (microVMs and warm profiles), `client.cl` (the protocol), `net.cl` (network), `oci.cl` (images and registries), `layer.cl` (layers), `builder.cl` (Dockerfiles), `boot.cl` (boot files), `update.cl`.

## Start of a microVM

`linack init`, or the first command that needs it, downloads four files of the Alpine Linux 3.21.10 release: kernel, module disk, first modules and the small root file system. Their SHA-256 sums are in `src/boot.cl`. They come from the release folder, whose files do not change; packages in Alpine's repository are replaced with each security fix, so a fixed version would stop being available. Linack unpacks the kernel, because the framework starts only a plain one, and adds the agent to the root file system.

The agent loads the modules, mounts Rosetta and the image store, and listens on a virtio socket. That takes about 0.4 seconds from the start of the command.

- **Cold:** the microVM belongs to the `linack` process. When that ends, also by `kill -9`, macOS ends the microVM.
- **Warm:** `linack start` leaves a process in the background that owns the microVM and passes connections on from a private Unix socket. `run` uses the warm microVM `default` when it is there, unless `--cold`, `--cpus` or `--memory` ask for a new one. `run -d` starts it if needed, and it ends when the last `--rm` container exits and the last client disconnects. Detached containers without `--rm` retain their logs and keep the VM until removed. An explicit `linack start` keeps the VM up until stopped.

The binary needs the entitlement `com.apple.security.virtualization`. Releases have it; `scripts/sign_local.sh` adds it to your own build.

## Images

A layer is never unpacked on the Mac. Linack reads the archive as a stream and writes a read-only squashfs file: owners, modes, capabilities, hard links and names that differ only in case stay exact, which a folder on a Mac cannot do, and a hostile archive has no file system to write to. Whiteouts become those of overlayfs.

The guest mounts these files through a read-only share, puts them on top of each other with overlayfs and adds a writable layer in memory. What does not fit into memory goes to a scratch disk of up to 16 GB. The file of that disk is sparse and has no name, so its space is free again when the microVM ends.

Layers may be plain, gzip or, if a `zstd` program is installed, zstd archives. Each is stored once in `~/.cache/linack/oci/rootfs`, however many images use it. `linack gc` deletes those that nothing needs.

## Containers

Each container has its own mount, process, host name, IPC and network namespaces, `/dev` and `/proc`. There are no limits beyond those of the microVM, and `--privileged` changes nothing: a container is root in its microVM. `--rm` changes nothing either, except with `-d`: an attached container is always removed, a detached one stays listed by `ps -a` until `linack rm`.

Shared folders use virtiofs. Files that a container creates there belong to you on the Mac. A warm microVM can share 8 different folders at a time; a cold one takes what the command names. `-v name:/path` keeps a folder in `~/.local/share/linack/volumes`.

`linack exec` runs a command in a container if there is one of that name, otherwise in the Alpine system of the microVM itself.

## Network

- **`user`, the default:** in each container every address counts as local, and a BPF program hands new connections to the agent. The agent passes them to the Mac over a virtio socket, and `linack` opens them there as ordinary connections. So they go the way of all other programs on the Mac, also through a VPN, which often blocks the network that macOS makes for virtual machines. TCP and UDP over IPv4 work; ICMP, and therefore `ping`, does not. A connection to a server that does not answer is accepted first and reset later.
- **`nat`:** the network of the Virtualization framework, with an address for the microVM that `linack status` shows. Containers of the microVM share it.
- **`none`:** nothing but the container itself.

In the default network `host.linack.internal` (also `host.docker.internal`) is the Mac. `-p 8080:80` opens port 8080 for this Mac only, `-p 0.0.0.0:8080:80` for others, too. Containers do not see each other; one reaches a published port of another through `host.linack.internal`.

## Dockerfiles

`FROM` with `AS` and `--platform`, `ARG`, `ENV`, `WORKDIR`, `COPY` with `--from`, `--chown` and `--chmod`, `ADD` of local files, `RUN`, `CMD`, `ENTRYPOINT`, `USER`, `SHELL`, `LABEL` and `EXPOSE`. `.dockerignore` is read. Stages that the result does not need are left out.

All steps of a build run in one cold microVM. After each step the agent sends back what changed, which becomes a layer. A step runs again only if its text, its variables, the files it copies or a step before it have changed; `--no-cache` runs all.

Not supported, each with an error that says so: here-documents, `ADD` of web addresses and archives, and `RUN --mount` other than `type=cache`, which is accepted without keeping a cache. `VOLUME`, `HEALTHCHECK`, `STOPSIGNAL`, `ONBUILD` and `MAINTAINER` have no effect.

## Protocol

A frame is one byte for its kind, four for the length and the content. The first frame is the request, a list of `key=value` texts. Then the host sends `I` input, `E` its end, `W` the size of the window and `K` a signal; the guest sends `O` output, `e` errors, `T` layer data, `S` started, `M` a message and `X` the exit code. The kinds are listed at the top of `linack_ns.c`.

## Not there

Registries that need a login, compose files, limits for a single container, Linux and Intel hosts.
