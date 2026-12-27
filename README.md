# Linack

Run Linux containers on Apple silicon without a permanent daemon. Linack has its own CLI, a Compose subset and an optional local Docker API adapter. It is **not** a drop-in replacement for every Docker or Colima workflow.

One program starts a Linux VM for your command and shuts it down when the command exits. No background service is required. For a test suite, keep a VM warm with `linack start` and stop it with `linack stop`.

Historical measurements, not results for the current build:

| Workload (alpine:3, Apple M5 Max) | Linack 0.1.2 | Stock Colima 0.10.3 |
| --- | ---: | ---: |
| Warm arm64 container | 12.6 ms | 210 ms |
| Warm x86-64 container | 17.6 ms | 245 ms |
| Cold arm64 container, including VM startup | 473 ms | — |
| Cold x86-64 container, including VM startup | 501 ms | — |

Medians of 11 runs with images already downloaded. The first run also needs Linux boot files. [Raw timings and setup](docs/BENCHMARKS.md).

## Install

You need a Mac with Apple silicon and macOS 14 or newer.

```sh
curl -fsSL https://raw.githubusercontent.com/michael-berardi/linack/main/install.sh | sh
linack doctor
```

The first run downloads 38 MB of Alpine Linux, from which every microVM starts. To build Linack yourself you need Clack 0.10.3 or newer:

```sh
git clone https://github.com/michael-berardi/linack.git
cd linack
clack build --release . && sh scripts/sign_local.sh
```

## First use

Run a command, share a folder, or pipe data through:

```sh
linack run --rm alpine:3.20 uname -a
linack run --rm -v "$PWD":/work -w /work debian:13 ls -l
git archive HEAD | linack run --rm -i debian:13 tar -t
```

Run a program for Intel and AMD processors, with Apple's Rosetta:

```sh
linack run --rm --platform linux/amd64 debian:13 uname -m
```

Build an image and use it:

```sh
linack build -t app .
linack run --rm app
```

Independent build stages can run together. Use `linack build --ssh default .` for `RUN --mount=type=ssh` with a trusted Dockerfile. Save build layers with `--cache-to type=local,dest=DIR` and reuse them with `--cache-from type=local,src=DIR`.

Keep one microVM ready for many short commands or for a server:

```sh
linack start
linack run -d --name web -p 8080:80 nginx:alpine
linack exec web nginx -v
linack rm -f web
linack stop
```

Containers in one warm microVM share a Linux kernel; a cold run shares nothing. Create a shared network with `linack network create app` and run containers with `--network app --name NAME` to reach them by name, without publishing ports. Or use `linack compose up -d`, `linack compose ps`, and `linack compose down` with a Compose file.

Use `linack login SERVER -u USER --password-stdin` for a private registry, `linack tag app SERVER/team/app:latest` and `linack push SERVER/team/app:latest` to publish. For offline use, `linack save -o app.tar app` and `linack load -i app.tar`.

Use `linack run --ulimit nofile=1024:4096 --cap-drop ALL --cap-add CHOWN IMAGE` to limit open files and Linux root capabilities.

`linack history IMAGE` shows recorded image instructions and stored layer sizes. `linack top NAME` lists guest processes. `linack diff NAME` shows additions, changes and deletions in the writable layer. `linack export -o root.tar NAME` streams the merged filesystem without mounted volume contents. Stop writes first for a consistent archive.

Detached containers without `--rm` keep their writable changes when stopped. `linack start NAME` resumes one; `linack cp` works while stopped. They also survive `linack vm stop` and `linack vm start` on a sparse 4 GiB profile disk. New disks use ext4 journaling; existing disks keep their original format. Stop cleanly and back up important data. `linack vm delete NAME` destroys the profile, including its containers. Use named volumes for data and `linack commit NAME IMAGE` followed by `linack save` for a portable snapshot. The 4 GiB default layer cache can evict unused images, including locally built ones; `LINACK_MAX_CACHE_BYTES=0` disables automatic size eviction.

## Optional Docker CLI adapter

In one terminal, run `linack engine`. In another, run `export DOCKER_HOST="$(linack engine --host)"`, then try `docker run --rm alpine:3.20 echo hello`. Stop the adapter with Ctrl-C. Only trusted local clients should access this socket: they can run commands and request host mounts. It supports interactive containers, network and volume operations, `docker cp`, and local builds with `DOCKER_BUILDKIT=0 docker build`. For Docker Compose v2 builds use `DOCKER_BUILDKIT=0 COMPOSE_BAKE=false docker compose up -d --build`. This uses the classic builder, not BuildKit or Buildx sessions. Tested with Compose 2.40.3, Python Testcontainers 4.16.0 including Ryuk, and Dev Containers CLI 0.93.0 with an image-based workspace. Mounting the Linack socket or `/var/run/docker.sock` through the adapter grants **full control of the Engine**, even with `:ro`. Only give it to trusted containers.

[All commands and limits](docs/ARCHITECTURE.md), [updates](docs/updates.md), [changes](CHANGELOG.md).

## Privacy

Linack has no telemetry and no account.
It connects to the registries of the images you name, to Alpine's download server for the boot files, and to what your containers themselves open.
Once a day at most, it asks GitHub for the latest release, without any identifier; turn that off with `LINACK_NO_UPDATE_CHECK=1`.
Details are in [PRIVACY.md](PRIVACY.md).

## License

Apache-2.0. See [LICENSE](LICENSE). The bundled Zstandard decoder uses the [BSD license](platform/zstd/LICENSE).
