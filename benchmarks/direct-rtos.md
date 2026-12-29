# Direct ARM64 RTOS compute campaign

The workflow `nanobench-direct-rtos.yml` builds NanoOS, FreeRTOS 11.1.0,
ThreadX 6.4.2 and Zephyr 4.1.0 plus a bare-metal MMU reference on one runner.
The initial H29 source is based on main 7ad7b057bcdbf4df5d26039cd81a6e0a7fc290f6.
Record the actual checked-out commit and source trees in the artifact.

Each profile runs the existing 100,000-iteration assembly workload with
validated checksum. Thirty rounds (three repetitions of the ten-order
Williams design) yield 150 independent boots, 300 measured samples per
profile, plus warmup. Each profile appears six times in each position,
and each ordered adjacent pair occurs six times. Both the raw samples and
direct ratios of per-round boot medians are retained.

QEMU TCG with Cortex-A53, one vCPU; Zephyr's native profile uses GICv3 and
128 MiB; other profiles use GICv2 and 32 MiB. MMU, privilege and IRQ policy
are not identical. A ratio NanoOS/competitor below 1 means NanoOS used less
time. Report a warning if any boot-median max/min exceeds 1.5, without
discarding samples. It is descriptive, not a significance test.

This compares compute (not syscall, context-switch, IPC or real-time
latency). The latter require equivalent APIs and workloads; separate RTOS
semaphore and NanoOS isolated IPC timings must not be ranked as equivalent.
The results are not physical CPU cycles or hardware benchmarks.
