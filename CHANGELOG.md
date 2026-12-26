# Changelog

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
