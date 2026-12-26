# Linack

Linack runs Linux containers and x86-64 Linux programs on Apple silicon Macs. Each run gets its own small virtual machine, ready in under half a second and gone when the command ends.

Testing on Linux from a Mac usually means a 127 MB toolchain, gigabytes of virtual disks, and a 23-second cold VM start that stays in memory all day. Linack is one 900 KB binary with nothing running between commands. It reads ordinary Dockerfiles, pulls standard public images, runs x86-64 binaries through Rosetta, and keeps working when a VPN is on.

| Workload (alpine:3, Apple M5 Max) | Linack 0.1.0 | Stock Colima 0.10.3 |
| --- | ---: | ---: |
| Installed binaries | 0.9 MB | 127 MB |
| Cold VM start | 608 ms | 23,024 ms |
| Warm arm64 container (median) | 7 ms | 171 ms |
| Warm x86-64 container (median) | 11 ms | 167 ms |

Measured on one Mac with macOS 27; [details](docs/BENCHMARKS.md).

## Install

You need a Mac with Apple silicon and macOS 14 or newer.

```sh
curl -fsSL https://raw.githubusercontent.com/michael-berardi/linack/main/install.sh | sh
linack doctor
```

The first run downloads 38 MB of Alpine Linux, from which every microVM starts. To build Linack yourself you need Clack 0.10.0 or newer:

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

Keep one microVM ready for many short commands or for a server:

```sh
linack start
linack run -d --name web -p 8080:80 nginx:alpine
linack exec web nginx -v
linack rm -f web
linack stop
```

Containers in one warm microVM share a Linux kernel; a cold run shares nothing. Not there yet: private registries, compose files and networks between containers. [All commands and limits](docs/ARCHITECTURE.md), [updates](docs/updates.md), [changes](CHANGELOG.md).

## Privacy

Linack has no telemetry and no account.
It connects to the registries of the images you name, to Alpine's download server for the boot files, and to what your containers themselves open.
Once a day at most, it asks GitHub for the latest release, without any identifier; turn that off with `LINACK_NO_UPDATE_CHECK=1`.
Details are in [PRIVACY.md](PRIVACY.md).

## License

Apache-2.0. See [LICENSE](LICENSE).
