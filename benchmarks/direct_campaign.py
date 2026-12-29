"""Same-runner comparison of NanoOS and three RTOS with a bare-MMU control.

Five profiles, balanced positions and predecessor order; no samples dropped.
Not a hardware or scheduler/IPC benchmark. The workload is shared work.S.
"""
import argparse
from collections import Counter
import itertools
import json
import os
from pathlib import Path
import platform
import statistics
import subprocess
import sys

from compute_matrix import validate
from nanobench import distribution

MODES = ("bare-mmu", "nano", "freertos", "threadx", "zephyr")
SPREAD_WARNING = 1.5


def orders(repeats):
    if type(repeats) is not int or repeats < 1:
        raise ValueError("positive integer repeats required")
    # Williams design for odd n=5: five cyclic shifts and their reversals.
    base = (0, 1, 4, 2, 3)
    sequences = [tuple(MODES[(x+i) % 5] for x in base) for i in range(5)]
    return [row for order in sequences for row in (order, order[::-1])] * repeats


def validate_machine(report, mode):
    gic, memory = (3, 128) if mode == "zephyr" else (2, 32)
    expected = (f"virt-8.2,virtualization=off,secure=off,gic-version={gic}", memory, "cortex-a53", "tcg")
    if tuple(report[k] for k in ("machine", "memory_mib", "cpu", "accel")) != expected:
        raise ValueError("unexpected machine profile")
    return validate(report, mode)


def summarize(rounds, repeats):
    plan = orders(repeats)
    if [tuple(r["order"]) for r in rounds] != plan:
        raise ValueError("incomplete or unbalanced campaign")
    samples = {m: [] for m in MODES}
    medians = {m: [] for m in MODES}
    pairs = {(a,b): [] for a,b in itertools.combinations(MODES, 2)}
    freqs = set()
    for row in rounds:
        reports = row["reports"]
        if set(reports) != set(MODES):
            raise ValueError("missing or unexpected system")
        current = {}
        for mode in MODES:
            values = validate_machine(reports[mode], mode)
            freqs.add(reports[mode]["frequency"])
            samples[mode].extend(values)
            current[mode] = statistics.median(values)
            medians[mode].append(current[mode])
        for (a,b), ratios in pairs.items():
            ratios.append(current[b]/current[a])
    if len(freqs) != 1:
        raise ValueError("inconsistent counter frequency")
    spreads = {m:max(v)/min(v) for m,v in medians.items()}
    unstable = [m for m,v in spreads.items() if v > SPREAD_WARNING]
    direct = {f"{b}/{a}": distribution(v) for (a,b),v in pairs.items()}
    # Also expose Nano/competitor in that exact direction, calculated per round.
    nano_vs = {m: distribution([a/b for a,b in zip(medians["nano"],medians[m])])
               for m in MODES if m != "nano"}
    return dict(frequency=freqs.pop(), aggregate_us={m:distribution(v) for m,v in samples.items()},
                boot_medians_us={m:distribution(v) for m,v in medians.items()},
                pairwise_time_ratios=direct, nano_over=nano_vs,
                timing_quality=dict(boot_median_max_over_min=spreads,
                                    warning_threshold=SPREAD_WARNING,
                                    unstable_profiles=unstable,
                                    ranking_caution=bool(unstable)))


def main():
    p = argparse.ArgumentParser(description=__doc__)
    for m in MODES:
        p.add_argument("--"+m, type=Path, required=True)
    p.add_argument("--repeats", type=int, default=3)
    p.add_argument("--output", type=Path, required=True)
    p.add_argument("--logs", type=Path, required=True)
    a = p.parse_args()
    a.logs.mkdir(parents=True, exist_ok=True)
    rounds = []
    runner = Path(__file__).parent / "baremetal/run.py"
    for i, order in enumerate(orders(a.repeats), 1):
        reports = {}
        for mode in order:
            proc = subprocess.run([sys.executable,str(runner),str(getattr(a,mode.replace("-","_"))),mode],
                                  text=True,capture_output=True,timeout=45)
            (a.logs/f"{i:03d}-{mode}.stdout").write_text(proc.stdout)
            (a.logs/f"{i:03d}-{mode}.stderr").write_text(proc.stderr)
            proc.check_returncode()
            reports[mode] = json.loads(proc.stdout)
            validate_machine(reports[mode], mode)
        rounds.append(dict(order=list(order),reports=reports))
        print(f"NB DIRECT ROUND {i} {','.join(order)}",flush=True)
    report = dict(schema=1, workload="arm64-lcg-100000-v1", commit=subprocess.check_output(["git","rev-parse","HEAD"],text=True).strip(),
                  trigger_sha=os.environ.get("GITHUB_SHA"),
                  host=dict(machine=platform.machine(),
                            cpu=next((x for x in Path("/proc/cpuinfo").read_text().splitlines() if x.startswith("model name")),"unknown"),
                            qemu=subprocess.check_output(["qemu-system-aarch64","--version"],text=True).splitlines()[0]),
                  rounds=rounds,repeats=a.repeats,**summarize(rounds,a.repeats),
                  limitations="QEMU TCG wall time; identical calculation, different native profiles (Zephyr GICv3/128 MiB; others GICv2/32 MiB), privileges, MMU and IRQ policies; no hardware or IPC/RTOS latency ranking; within-boot samples correlated.")
    a.output.write_text(json.dumps(report,indent=2,allow_nan=False)+"\n")
    for mode,s in report["aggregate_us"].items():
        print(f"NB DIRECT {mode} n={len(s['samples'])} median_us={s['median']:.3f} p95_us={s['p95']:.3f} p99_us={s['p99']:.3f} max_us={s['max']:.3f}")
    for mode,s in report["nano_over"].items():
        print(f"NB DIRECT nano/{mode} paired_time_ratio median={s['median']:.6f} p95={s['p95']:.6f}")
    for mode,v in report["timing_quality"]["boot_median_max_over_min"].items():
        print(f"NB DIRECT {mode} boot_median_max/min={v:.6f}")
    if report["timing_quality"]["ranking_caution"]:
        print("WARN: large between-boot variation; do not infer a stable ranking. All samples retained.")


if __name__ == "__main__":
    main()
