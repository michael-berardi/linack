# Benchmarks (Wave 5 before vs. after)

Stock defaults on an Apple M5 Max, macOS 27.0.1, 2026-12-27 (shared machine, `vm.loadavg` ~27–35 during runs). Both sides run unmodified defaults (4 CPUs, 2 GiB RAM, `user` networking, Apple Virtualization + Rosetta).

Every timed row below is the median of **9 alternating runs** (7 alternating runs for full network `pull` + first cold start, and 7 runs for BuildKit `docker build --no-cache` which was unavailable before Wave 5). No third-party virtual machines were run on this shared host, and Docker Desktop is not installed on this host, so no claims are made about Docker Desktop or Colima here.

| Workload (stock defaults, 4 CPUs / 2 GiB) | Before Wave 5 (`397190e`) | After Wave 5 | Delta |
| --- | ---: | ---: | ---: |
| Cold arm64 container (`alpine:3.20 uname -m`) | 1006.7 ms | 1039.8 ms | +3.3% (within load noise) |
| Cold x86-64 container (`alpine:3.20 uname -m`) | 1017.4 ms | 1037.7 ms | +2.0% (within load noise) |
| Warm arm64 container (`alpine:3.20 uname -m`) | 8.17 ms | 8.96 ms | +0.78 ms |
| Warm x86-64 container (`alpine:3.20 uname -m`) | 14.39 ms | 13.71 ms | −4.7% |
| Image pull + first cold start (`alpine:3.20`, 7 alt.) | 6872.0 ms | 7066.8 ms | +2.8% (network-dominated) |
| Local `load` + first cold start (`alpine:3.20`, 9 alt.) | 1152.3 ms | 1189.3 ms | +3.2% |
| `debian:13-slim` `load` layer convert (9 alt.) | 139.7 ms | 251.6 ms | +111.9 ms (880 MB/s LZ4) |
| Native `linack build --no-cache` (9 alt.) | 1139.4 ms | 1122.5 ms | −1.5% |
| BuildKit `docker build --no-cache` (7 runs, warm `buildkitd`) | — (unsupported) | 1011.6 ms | new |
| Bind-mount file work (200 create+read+delete, 9 alt.) | 201.8 ms | 200.4 ms | −0.7% |
| Warm VM idle host `_vm-host` RSS | 35.0 MiB | 33.3 MiB | −5.1% |
| Warm VM idle guest RAM used (`MemTotal - MemAvailable`) | 123.1 MiB | 107.2 MiB | −12.9% |
| Engine adapter RSS (with warm `buildkitd`) | — | 23.3 MiB | on-demand |
| Signed binary size | 1.93 MiB (2,025,920 B) | 2.15 MiB (2,255,040 B) | +229 KiB |
| Boot files cache (`~/.cache/linack/boot`) | 71.3 MiB | 71.3 MiB | unchanged |
| `alpine:3.20` (arm64) SquashFS rootfs on disk | 8,648 KiB | 5,172 KiB | **−40.2%** |
| `debian:13-slim` (arm64) SquashFS rootfs on disk | 98,860 KiB | 44,700 KiB | **−54.8%** |
| Combined rootfs (`alpine` arm64+amd64 + `debian:13-slim`) | 115,164 KiB | 52,532 KiB | **−54.4% (2.19× smaller)** |

## Raw observations (microseconds, alternating order)

```text
cold_arm64 before: [1028389, 1256094, 589899, 1207626, 542663, 1066879, 538949, 1006727, 510923]
cold_arm64 after:  [1108009, 617835, 1145736, 567640, 1132629, 546647, 1082002, 519747, 1039828]
cold_amd64 before: [1017411, 1138496, 537794, 1053713, 544133, 1128496, 600733, 1047009, 561172]
cold_amd64 after:  [1202397, 687134, 1074243, 542686, 1106796, 534863, 1136605, 595396, 1037666]
warm_arm64 before: [68798, 59350, 7606, 8645, 8173, 7755, 7728, 8971, 8077]
warm_arm64 after:  [80751, 8099, 9155, 8449, 8159, 9106, 8396, 9346, 8955]
warm_amd64 before: [15659, 14387, 12394, 44066, 13141, 55201, 12729, 65859, 12198]
warm_amd64 after:  [13580, 13007, 91101, 13707, 58879, 13138, 58037, 13232, 59289]
bind_mount before: [203446, 169195, 194980, 154466, 201759, 230066, 183238, 218305, 213096]
bind_mount after:  [201131, 225722, 200820, 196940, 191148, 200392, 182116, 213013, 170354]
build_nocache before: [1139410, 1203481, 575298, 1146518, 655520, 1239043, 629140, 1256875, 636314]
build_nocache after:  [1130151, 553015, 1135909, 642563, 1345155, 657405, 1122548, 648933, 1335632]
pull_first_start before: [7556529, 6807837, 7779884, 6872015, 6386184, 9703873, 6422490]
pull_first_start after:  [7239198, 6334735, 7419224, 6526498, 7066761, 6518829, 7253665]
load_first_start before: [1230930, 1152342, 730152, 1150675, 768363, 1362747, 812268, 1280142, 1342150]
load_first_start after:  [1252470, 772643, 1233288, 810997, 1256173, 798805, 1353124, 796182, 1189257]
buildkit_nocache after:  [963523, 1041703, 1011646, 1088196, 1022890, 968376, 999071]
```

## Reproduce

To benchmark a current signed build on an idle machine, run `bash bench/bench.sh "$PWD/.clack-out/linack"`. Pass an optional running stock Docker context as the second argument to compare against it.
