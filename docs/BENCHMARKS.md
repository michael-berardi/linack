# Benchmarks

Measured on an Apple M5 Max with macOS 27.0.1 on 2026-12-26. Both tools ran stock on the same computer with the same `alpine:3` image downloaded beforehand.

## Linack 0.1.0 vs stock Colima 0.10.3

Colima 0.10.3 ran with its stock Apple Virtualization and Rosetta setup (`colima start --arch aarch64 --vm-type vz --vz-rosetta --cpu 2 --memory 2 --disk 10` for the cold start, and the stock running `default` profile via `docker run --rm alpine:3 uname -m` for warm container runs). Linack 0.1.0 ran stock (`linack start --cpus 2 --memory 2048` for the warm VM start, and `linack run --rm alpine:3 uname -m` for cold and warm runs). Only CPU count (2) and memory (2 GB) were matched on cold start.

| Workload (`alpine:3`, Apple M5 Max) | Linack 0.1.0 | Stock Colima 0.10.3 | Ratio |
| --- | ---: | ---: | ---: |
| Cold VM start (2 CPU, 2 GB) | 608 ms | 23,024 ms | 37.9x faster |
| Cold ephemeral container (`arm64`) | 468 ms | 23,024 ms+ | 49x faster |
| Cold ephemeral container (`amd64` Rosetta) | 422 ms | 23,024 ms+ | 54x faster |
| Warm container (`arm64`, median of 11) | 7 ms | 171 ms | 24.4x faster |
| Warm container (`amd64`, median of 11) | 11 ms | 167 ms | 15.2x faster |
| Installed binaries on disk | 0.9 MB | 127 MB | 141x smaller |

Colima's installed binaries are `colima` (10 MB) + `lima` (79 MB) + `lima-additional-guestagents` (38 MB) = 127 MB, plus a 100 GiB default sparse VM disk (43 GB in `~/.colima` on the test machine). Linack is one 900 KB binary plus 86 MB of cached Alpine boot files and images in `~/.cache/linack`.

## Detailed Linack timings

Median of 11 runs (7 for cold), min to max in brackets, `alpine:3`:

```text
cold container, arm64                           468 ms  (424 to 627)
cold container, amd64 (Rosetta)                 422 ms  (387 to 463)
warm VM start (2 CPU, 2 GB)                     608 ms
warm container, arm64                             7 ms  (6 to 10)
warm container, amd64 (Rosetta)                  11 ms  (10 to 14)
```

Stock Colima 0.10.3 (`docker run --rm alpine:3 uname -m`, median of 11):

```text
cold start (2 CPU, 2 GB, 10 GB disk)          23024 ms
warm container, arm64                           171 ms  (149 to 333)
warm container, amd64 (Rosetta)                 167 ms  (149 to 218)
```

An idle warm Linack microVM had a memory footprint of 181 MB (macOS `footprint`), and the owning `linack` process 19 MB.

Repeat Linack's suite with `bench/bench.sh`.
