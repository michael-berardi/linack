# Linack 0.2.0 development benchmarks

Apple M5 Max, macOS 27.0.1, 2026-12-27. Both signed Linack binaries used the defaults: 4 CPUs, 2 GiB, `user` networking and Rosetta available. This compares **Linack against Linack**, not against Docker Desktop or Colima. Other jobs shared the Mac; the one-minute load average was 23 at the start and 26 at the end. Small deltas are not reliable evidence of a speed difference.

| Workload (`alpine:3.20`, Linux arm64) | Before (`397190e`) | After (`c9faf11`) | Change |
| --- | ---: | ---: | ---: |
| Pull from Docker Hub, empty image cache | 5,665.8 ms | 4,709.6 ms | −16.9% |
| First cold `run --rm --cold … uname -m` | 537.8 ms | 518.3 ms | −3.6% |
| Pull + first cold run, paired | 6,186.5 ms | 5,227.0 ms | −15.5% |
| Warm `run --rm … uname -m` | 8.50 ms | 8.57 ms | +0.7% |
| Native `linack build --no-cache` | 598.5 ms | 587.2 ms | −1.9% |
| Warm bind mount, 200 files written, read, removed | 135.5 ms | 137.3 ms | +1.4% |
| Idle `_vm-host` RSS | 33.58 MiB | 35.17 MiB | +4.7% |
| Idle guest `MemTotal − MemAvailable` | 103.36 MiB | 114.25 MiB | +10.5% |
| SquashFS image on disk | 8,648 KiB | 5,408 KiB | −37.5% |
| Sparse profile disk allocated, idle | 2,588 KiB | 2,588 KiB | unchanged |

Medians of seven alternating pairs (AB, BA, AB, …). Each sample had fresh image, data and config directories. Boot assets were prepared separately for each binary outside the timer. Timings include process launch and exit. Pull + first run is the median of the seven sums, not the sum of medians. Config and layer downloads now overlap. This network result includes registry latency and does not imply that LZ4 encoding itself is free. Two of seven paired totals were slower after the change.

Idle measurements are one second after `linack start`, before running a container. Host process RSS and guest RAM measure different things; do not add them to estimate the macOS VM footprint. The warm sample follows one untimed `true` run. The build does one `RUN` using a cached base. `du -sk` reports allocated storage, which varies during journal initialization. The signed binaries were 2,025,920 and 2,271,616 bytes respectively; their boot caches were 73,000 and 73,016 KiB. The optional Engine and BuildKit worker were not running in these profiles. Their image, worker RAM, staging files and separate cache volume are not part of these numbers.

## Reproduce

Use `bash bench/compare.sh PATH_TO_SIGNED_BEFORE PATH_TO_SIGNED_AFTER` on an APFS Mac. `LINACK_BENCH_BOOT` can point at an existing Linack boot directory to copy instead of downloading the pinned boot files. Do not share a writable boot directory between revisions: they embed different agents. The script prints every sample and stops on a failed command or wrong architecture.

```text
side pair pull_us cold_us pull+cold_us warm_us build_us bind_us host_KiB guest_KiB image_KiB profile_KiB
before 1 5576793 512620 6089413 8790 579281 152216 34336 115784 8648 2588
after 1 4709614 517344 5226958 8566 581973 137338 36080 118792 5408 2588
after 2 4832373 499359 5331732 9615 587915 140922 33936 105200 5408 544
before 2 5620944 565549 6186493 8197 598463 136119 34864 109656 8648 18968
before 3 5620962 548283 6169245 7728 567643 125368 33888 103016 8648 2588
after 3 4559197 518277 5077474 8349 588618 134775 35472 113380 5408 2588
after 4 4541873 482480 5024353 8495 582421 136958 36016 125492 5408 2588
before 4 5665796 489442 6155238 8503 616259 126881 33792 105844 8648 18968
before 5 5925514 539783 6465297 8789 616959 135794 37552 107224 8648 18968
after 5 4568705 570228 5138933 8803 543833 138377 37040 106700 5408 18968
after 6 6908641 539445 7448086 9466 587181 165446 36560 120096 5408 544
before 6 6371620 537823 6909443 9584 568437 135494 34384 104568 8648 544
before 7 6279390 510008 6789398 8179 607462 129850 34880 105400 8648 2588
after 7 6451680 544480 6996160 8367 617463 130961 35568 116996 5408 18968
before median 5665796 537823 6186493 8503 598463 135494 34384 105844 8648 2588
after median 4709614 518277 5226958 8566 587181 137338 36016 116996 5408 2588
```

## Optional BuildKit cost

The earlier build did not support the default Buildx driver. With a fresh profile and the worker and base images already cached, `docker build -q --no-cache -t bk-cost` with the same Dockerfile took **1,690 ms** on first use and **865 ms** median over seven further runs (865462, 771659, 889221, 808282, 881161, 899993, 710082 µs). The built container printed `build-bench` from `/out`.

A single snapshot one second before the first build and one second after the last showed Engine process RSS of 8,608 → 24,704 KiB, guest RAM used of 121,668 → 188,576 KiB and allocated profile and volume data of 18,972 → 59,928 KiB. This is illustrative, not an alternating comparison. The data figure excludes downloaded images, layer cache and temporary mirror files. Exiting the adapter releases the worker; its cache volume remains.

## Comparing runtimes

The older Colima results do not measure 0.2.0. No new cross-runtime result is reported: the shared Mac exceeded the comparison harness’s load limit. For a separate test on a quiet Mac, supply a running Docker context to `bash bench/bench.sh PATH_TO_SIGNED_LINACK DOCKER_CONTEXT`. Omit the context to measure Linack alone. The script uses a temporary Linack profile, configuration and image cache. It pulls Alpine in the supplied Docker context without starting or stopping that VM. It checks both architectures before timing 11 cached `alpine:3` runs per architecture, verifies the output of `uname -m` and refuses results if the one-minute load average reaches 4 at a checkpoint. Only compare warm runtimes; Linack’s cold runs include starting a fresh VM.
