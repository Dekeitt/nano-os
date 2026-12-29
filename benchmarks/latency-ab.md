# Syscall and scheduler latency experiment

The candidate avoids generic dispatch for the same fixed ABI replies after
the existing origin/ESR checks (version, max write, invalid info selector,
zero-length stdout, out-of-range syscall). Clock, file I/O, nonzero writes,
exit and other contextual operations stay on their original path. No new
privilege or relaxed data validation. The round-robin scan replaces modulo
with explicit wrap; it still validates exactly the same frames, canaries,
status, and FP state, and examines at most capacity-1 candidates.

The dedicated workflow compares H29, exact pre-change H34 (691ff88af46bc4604389b6dc936a06631fe7769a)
and current candidate, with all six permutations repeated four times per
metric: 24 rounds each for syscall, IPC, and scheduler; 216 boots total.
Version-specific boot validators preserve all checks. Raw samples, maxima,
per-boot maxima, median/p95/p99, paired ratios and counts of scheduler
samples above 100 and 500 us are stored. No outlier removal or timing gate.
A single QEMU host preemption can affect any measured maximum. A smaller
observed maximum is not a hard real-time bound; ARM64 KVM or a board is
needed for a real kernel latency claim. H29 is historical context; H34 is
the direct A/B control. The candidate must pass normal CI too.
