# Linux containers on an Apple M5 Max

Linack 0.1.2 and stock Colima 0.10.3 on macOS 27.0.1, 2026-12-26. Each command starts a fresh `alpine:3` container, prints `uname -m` and exits. Both architectures were already downloaded. Wall-clock times include command startup and output; a wrong architecture or nonzero exit stops the benchmark.

| Median of 11 runs | Linack | Docker on Colima | Speed ratio |
| --- | ---: | ---: | ---: |
| Warm VM, arm64 | 12.602 ms | 209.686 ms | 16.6× |
| Warm VM, x86-64 | 17.647 ms | 244.527 ms | 13.9× |
| Cold ephemeral VM, arm64 | 473.142 ms | — | — |
| Cold ephemeral VM, x86-64 | 501.139 ms | — | — |

Linack used its defaults (4 CPUs, 2 GiB). Colima used the running default profile (4 CPUs, 4 GiB) with Docker 29.9.2. Both use Apple virtualization and Rosetta for x86-64. Only `--platform` and the Docker context selected a target. The warm comparison includes Docker's daemon on Colima; Linack has no Docker service, Compose or private registry support. `linack start` took 771 ms once. Starting a persistent Docker service is not the same workload as running an ephemeral container, so there is no cold speed ratio.

The signed Linack binary is 942,480 bytes. It needs Alpine boot files (about 70 MiB cached) and the images you use. Colima's installed components were 10 MB for Colima, 79 MB for Lima and 38 MB for additional guest agents, excluding Docker, QEMU, images and writable disks. These are not total disk requirements.

## Reproduce

These numbers describe only the versions above. To compare a current signed build against a running stock Colima profile on an idle machine, run `bash bench/bench.sh "$PWD/.clack-out/linack" colima`. For Docker Desktop substitute its context (usually `desktop-linux`). The script prepares both architectures outside the samples, disables implicit pulls equally and rejects loaded runs. Use a Docker image store that keeps both architectures. It does not change VM sizing or manage Docker/Colima. Omit the context to time just Linack. `--cold` forces one VM per command; warm trials share a VM. The test stops its own VM at exit.

Raw observations in microseconds, in order:

```text
cold arm64 [753252, 487044, 459973, 473926, 466178, 434990, 567271, 473142, 458364, 540297, 445946]
cold x86-64 [493289, 487239, 501637, 499255, 511532, 501139, 611586, 624278, 488312, 505645, 443623]
start [770645]
warm arm64 [17455, 60632, 24547, 52092, 11595, 12012, 11708, 12602, 19168, 11274, 10466]
Colima arm64 [762764, 269378, 214032, 204799, 209686, 196377, 241021, 211360, 200378, 192442, 180866]
warm x86-64 [21205, 17634, 15661, 19670, 18443, 16037, 15882, 60109, 73842, 17647, 15504]
Colima x86-64 [232947, 218021, 250393, 214147, 315210, 339378, 370339, 215203, 305252, 244527, 182440]
```
