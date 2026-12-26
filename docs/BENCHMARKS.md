# Benchmarks

Linack 0.1.0 on an Apple M5 Max with macOS 27.0.1, 2026-12-26, while the Mac did other work. Time on the clock from the start of the `linack` command to its end, median of 15 runs, with the lowest and highest in brackets. Image: `alpine:3.20`, downloaded before.

```text
cold container, no network                      441.9 ms  (394.9 to 479.1)
cold container                                  449.6 ms  (370.9 to 473.1)
cold container, x86-64                          430.6 ms  (397.6 to 456.1)
warm container                                    7.0 ms  (6.0 to 12.9)
warm container, x86-64                           10.8 ms  (10.2 to 13.4)
command in the warm microVM                       5.8 ms  (5.3 to 6.3)
```

A cold run starts a microVM with 4 CPUs and 2 GB of memory, mounts the image, runs `true` and ends the microVM. `linack start` took 662 ms.

An idle warm microVM had a memory footprint of 181 MB, and the `linack` process that owns it 19 MB, two seconds after its first container (macOS `footprint`). Memory that programs in it have used once stays with it until it stops.

Repeat it with `bench/bench.sh`. There is no comparison with other tools here: it would have to run each of them in its default setup on the same Mac.
