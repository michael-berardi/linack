# Linack

Run Linux containers on Apple silicon without a permanent daemon. Start a fresh microVM for one command or keep it warm for a test suite.

Linack runs arm64 Linux programs directly in the VM and x86-64 programs through Rosetta. The native CLI includes a Dockerfile builder and a Compose subset. An optional local adapter works with the Docker CLI, Buildx and Compose. It does not implement every Docker Engine feature.

On an Apple M5 Max (macOS 27.0.1), the cached Alpine image took 37.5% less space after adding compression. The median pull plus first run fell from 6.19 to 5.23 seconds. Idle guest memory rose by 10.89 MiB.

| Workload (`alpine:3.20`, arm64) | Before (`397190e`) | After (`c9faf11`) |
| --- | ---: | ---: |
| Pull + first cold run | 6.19 s | 5.23 s |
| Warm container | 8.50 ms | 8.57 ms |
| Bind mount (200 files written, read and deleted) | 135.5 ms | 137.3 ms |
| Native `linack build --no-cache` | 598.5 ms | 587.2 ms |
| Cached image on disk | 8,648 KiB | 5,408 KiB |
| Idle guest RAM used | 103.36 MiB | 114.25 MiB |

[Memory, disk, methods and raw timings](docs/BENCHMARKS.md). Medians of seven alternating pairs with the defaults (4 CPUs, 2 GiB). Both columns are Linack development builds on a shared Mac, not a comparison to Docker Desktop or Colima.

## Install

You need a Mac with Apple silicon and macOS 14 or newer.

```sh
curl -fsSL https://raw.githubusercontent.com/michael-berardi/linack/main/install.sh | sh
linack doctor
```

The first run downloads 38 MB of Alpine Linux, from which every microVM starts. To build Linack yourself you need Clack 0.10.13 or newer:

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

Independent stages can run in parallel. The [Dockerfile guide](docs/ARCHITECTURE.md#dockerfiles) covers SSH forwarding, secret mounts and sharing a build cache.

Keep a VM warm for a server. The published port listens only on the Mac by default:

```sh
linack start
linack run -d --name web -p 8080:80 nginx:alpine
linack exec web nginx -v
linack rm -f web
linack stop
```

Containers in a warm VM share a kernel. Use a separate VM for untrusted workloads. To let containers reach each other by name without publishing ports, create a network with `linack network create app` and pass `--network app --name NAME` to each run.

For a project with a Compose file:

```sh
linack compose up -d
linack compose ps
linack compose down
```

The native Compose reader supports service dependencies, health checks, networks and volumes, but not YAML anchors or advanced extensions. See [registry and Compose commands](docs/ARCHITECTURE.md#registry-and-compose) for supported syntax and private registry setup.

## Keep your data

Detached containers without `--rm` keep their writable files and logs across stops and VM shutdowns. Use `linack start NAME` to resume one and `linack cp` to copy files even while stopped. Deleting a VM profile also deletes its retained containers. Use named volumes for persistent data and back them up separately.

**Upgrading:** Back up important data and stop your warm VMs before updating. Restart them with the new binary to load its guest agent. Linack copies older unjournaled profile and Linux volume disks to journaled disks on first use. It checks each copy before replacing the original.

The default 4 GiB layer cache can evict unused images, including local builds. Save an image with `linack save -o app.tar app` and restore it with `linack load -i app.tar`. Set `LINACK_MAX_CACHE_BYTES=0` to disable automatic size eviction. The limit excludes volumes and BuildKit's separate cache.

## Optional Docker CLI adapter

Run `linack engine` in one terminal. In another, point the Docker CLI at its Unix socket:

```sh
export DOCKER_HOST="$(linack engine --host)"
docker run --rm alpine:3.20 echo hello
```

Use only trusted clients and Dockerfiles. Clients can request host mounts. Sharing the socket with a container grants **full control of the Engine**, even with a read-only mount.

Docker builds use BuildKit by default. On first use the adapter pulls `moby/buildkit:buildx-stable-1` and starts a privileged worker **inside the VM**. Ctrl-C stops the adapter and its worker but keeps the worker's cache volume. The native builder does not need BuildKit.

See [tested clients and API limits](docs/ARCHITECTURE.md#optional-docker-api-adapter), [updates](docs/updates.md) and the [changelog](CHANGELOG.md).

## Privacy

Linack has no telemetry and no account.
It connects to the registries of the images you name and the optional BuildKit worker, to Alpine's download server for the boot files, and to what your containers themselves open.
Once a day at most, it asks GitHub for the latest release, without any identifier; turn that off with `LINACK_NO_UPDATE_CHECK=1`.
Details are in [PRIVACY.md](PRIVACY.md).

## License

Apache-2.0. See [LICENSE](LICENSE). The bundled Zstandard decoder uses the [BSD license](platform/zstd/LICENSE).
