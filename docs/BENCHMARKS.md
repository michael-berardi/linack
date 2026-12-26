# Linux containers on an Apple M5 Max

Linack 0.1.1 and stock Colima 0.10.3 on macOS 27.0.1, 2026-12-26. Each command starts a fresh `alpine:3` container, prints `uname -m` and exits. Both architectures were already downloaded. Wall-clock times include command startup and output; a wrong architecture or nonzero exit stops the benchmark.

| Median of 11 runs | Linack | Docker on Colima | Speed ratio |
| --- | ---: | ---: | ---: |
| Warm VM, arm64 | 6.584 ms | 143.772 ms | 21.8× |
| Warm VM, x86-64 | 10.717 ms | 148.642 ms | 13.9× |
| Cold ephemeral VM, arm64 | 421.686 ms | — | — |
| Cold ephemeral VM, x86-64 | 405.708 ms | — | — |

Linack used its defaults (4 CPUs, 2 GiB). Colima used the running default profile (4 CPUs, 4 GiB) with Docker 29.9.2. Both use Apple virtualization and Rosetta for x86-64. Only `--platform` and the Docker context selected a target. The warm comparison includes Docker's daemon on Colima; Linack has no Docker service, Compose or private registry support. `linack start` took 668 ms once. Starting a persistent Docker service is not the same workload as running an ephemeral container, so there is no cold speed ratio.

The signed Linack binary is 939,664 bytes. It needs Alpine boot files (about 70 MiB cached) and the images you use. Colima's installed components were 10 MB for Colima, 79 MB for Lima and 38 MB for additional guest agents, excluding Docker, QEMU, images and writable disks. These are not total disk requirements.

## Reproduce

Start the Colima VM, pull `alpine:3` for both `linux/arm64` and `linux/amd64` with both runtimes, then run `bench/bench.sh "$(command -v linack)" colima` with Clack 0.10.0. Omit the context to time just Linack. `--cold` forces one VM per command; warm trials share a VM. The test stops its own VM at exit.

Raw observations in microseconds, in order:

```text
cold arm64   [694857, 439960, 423325, 463172, 387187, 429824, 421686, 412704, 375637, 396561, 405569]
cold x86-64  [435770, 386686, 397623, 405708, 423841, 389735, 411197, 402741, 381854, 429034, 416076]
start        [667593]
warm arm64   [9415, 6620, 6899, 5778, 5424, 6584, 6055, 6695, 7146, 5689, 5977]
Colima arm64 [265830, 143772, 162142, 150927, 154206, 129521, 139405, 149846, 128950, 141823, 137590]
warm x86-64  [13930, 10550, 10790, 11036, 10265, 9987, 10717, 11056, 10276, 10690, 11420]
Colima x86-64 [139838, 148847, 137409, 133216, 136891, 141040, 148642, 150665, 151327, 158156, 171926]
```
