"""Diagnose EL1 switching in disposable archives; normal TCG and virtual icount.

No serial output in IRQ, no change to the production kernel image. Phase stamps
are cumulative from vector entry; the deadline is read before timer rearm.
The existing probe still checks every switch, order, stacks and worker progress.
"""
import argparse
import hashlib
import json
import os
from pathlib import Path
import platform
import re
import subprocess
from instrument_kernel import instrument, patch
from kernel_campaign import scheduler_samples, normal_command, capture, validate_boot, SCHED_MARKER
from nanobench import distribution

PHASES = ("entry_timer_eoi", "observer", "select_validate", "fp_switch", "commit", "return_window")
MODES = ("wall", "icount")
PROFILES = ("base", "candidate")


def prepare(root, worker):
    # Both profiles run the same stronger worker oracle, including all q4-q31.
    (root / "src/arch/aarch64/scheduler_probe.S").write_bytes(worker.read_bytes())
    instrument(root)
    patch(root, "src/arch/aarch64/vectors.S", "nb_switch_start: .skip 8", ".global nb_switch_start\nnb_switch_start: .skip 8")
    patch(root, "src/scheduler/kernel.zig", "pub fn onTick(frame: *Frame) !*Frame {", r"""extern var nb_switch_start: u64;
extern var nb_switch_count: u64;
export var nb_phase_marks: [64][5]u64 = undefined;
export var nb_phase_starts: [64]u64 = undefined;
export var nb_phase_deadlines: [64]u64 = undefined;

pub noinline fn nbDeadline() void {
    const index = nb_switch_count;
    if (index >= 64) return;
    nb_phase_starts[index] = nb_switch_start;
    nb_phase_deadlines[index] = asm volatile ("mrs %[value], cntp_cval_el0" : [value] "=r" (-> u64) :: .{ .memory = true });
}
pub noinline fn nbMark(phase: usize) void {
    const index = nb_switch_count;
    if (index >= 64) return;
    const at = asm volatile ("isb; mrs %[v], cntpct_el0" : [v] "=r" (-> u64) :: .{ .memory = true });
    nb_phase_marks[index][phase] = at -% nb_switch_start;
}

pub fn onTick(frame: *Frame) !*Frame {""")
    patch(root, "src/scheduler/kernel.zig", "        if (threads) {", "        nbMark(2);\n        if (threads) {")
    patch(root, "src/scheduler/kernel.zig", "    return @ptrFromInt(table.commit(address, selected));",
          "    nbMark(3);\n    const restored = table.commit(address, selected);\n    nbMark(4);\n    return @ptrFromInt(restored);")
    patch(root, "src/arch/aarch64/exceptions.zig",
          "            const io_deadline = if (options.block_irq or options.gpu_irq) timer.ioDeadlineArmed() else false;",
          "            const io_deadline = if (options.block_irq or options.gpu_irq) timer.ioDeadlineArmed() else false;\n            if (id == gic.timer_intid) scheduler.nbDeadline();")
    patch(root, "src/arch/aarch64/exceptions.zig",
          "                if (options.probes) try sched_probe.observe(frame);\n                return scheduler.onTick(frame);",
          "                scheduler.nbMark(0);\n                if (options.probes) try sched_probe.observe(frame);\n                scheduler.nbMark(1);\n                return scheduler.onTick(frame);")
    patch(root, "src/scheduler/probe.zig", "extern var nb_switch_samples: [64]u64;", """extern var nb_switch_samples: [64]u64;
extern var nb_phase_marks: [64][5]u64;
extern var nb_phase_starts: [64]u64;
extern var nb_phase_deadlines: [64]u64;""")
    patch(root, "src/scheduler/probe.zig", '    uart.write("SCHED: switches=");', r"""    for (0..@intCast(nb_switch_count)) |index| {
        uart.write("NB PHASE "); uart.writeDecimal(index);
        uart.write(" "); uart.writeDecimal(nb_phase_starts[index]);
        uart.write(" "); uart.writeDecimal(nb_phase_deadlines[index]);
        for (nb_phase_marks[index]) |mark| {
            uart.write(" "); uart.writeDecimal(mark);
        }
        uart.write("\n");
    }
    uart.write("SCHED: switches=");""")


def parse(data):
    report = scheduler_samples(data)
    ticks = report["ticks"]
    rows = [tuple(map(int, row)) for row in re.findall(
        rb"^NB PHASE (\d+) (\d+) (\d+) (\d+) (\d+) (\d+) (\d+) (\d+)\r?$", data, re.M)]
    if [r[0] for r in rows] != list(range(len(ticks))):
        raise ValueError("missing, duplicate or out-of-order phase row")
    samples = []
    for (index, start, deadline, *marks), total in zip(rows, ticks):
        if not start or not deadline or not 0 <= marks[0] <= marks[1] <= marks[2] <= marks[3] <= marks[4] <= total:
            raise ValueError("invalid phase clock")
        boundaries = (0, *marks, total)
        phases = dict(zip(PHASES, (b-a for a,b in zip(boundaries,boundaries[1:]))))
        samples.append(dict(index=index, start=start, deadline=deadline,
                            entry_lateness_ticks=start-deadline, window_ticks=total, phases=phases))
    return dict(frequency=report["frequency"], warmup=report["warmup"], samples=samples)


def summarize(rounds, mode, profile):
    runs = [r["report"] for r in rounds if r["mode"] == mode and r["profile"] == profile]
    if not runs or len({r["frequency"] for r in runs}) != 1:
        raise ValueError("empty or inconsistent run")
    freq = runs[0]["frequency"]
    raw = [s for r in runs for s in r["samples"][r["warmup"]:]]
    # wall = elapsed guest counter (includes host scheduling); icount = ticks
    # of virtual counter, NOT host time nor physical cycles. At 62.5 MHz and
    # shift=4 each tick corresponds to 16 virtual ns, approx one instruction.
    scale = 1e6/freq if mode == "wall" else 1
    metrics = {"window":distribution([s["window_ticks"]*scale for s in raw]),
        "entry_late":distribution([max(0,s["entry_lateness_ticks"])*scale for s in raw])}
    for phase in PHASES:
        metrics[phase] = distribution([s["phases"][phase]*scale for s in raw])
    return dict(unit="us" if mode == "wall" else "virtual counter ticks",
                frequency=freq, count=len(raw), early_entries=sum(s["entry_lateness_ticks"]<0 for s in raw),
                boot_max=[max(s["window_ticks"]*scale for s in r["samples"][r["warmup"]:]) for r in runs],
                metrics=metrics)


def run(a):
    a.logs.mkdir(parents=True, exist_ok=True)
    artifacts = dict(base=a.base.resolve(), candidate=a.candidate.resolve())
    rounds = []
    modes = MODES if a.mode == "all" else (a.mode,)
    icount_arg = f"shift=4,sleep={a.icount_sleep}"
    for mode in modes:
        for index in range(a.pairs):
            order = PROFILES if index%2==0 else PROFILES[::-1]
            for profile in order:
                tag = f"{mode}-{index}-{profile}"
                cmd = normal_command(str(artifacts[profile]), 32)
                if mode == "icount":
                    cmd += ["-icount", icount_arg]
                data, ms = capture(cmd, SCHED_MARKER, timeout=60)
                (a.logs/f"{tag}.log").write_bytes(data)
                validate_boot(data, 32, True)
                r = parse(data)
                rounds.append(dict(mode=mode, round=index, profile=profile, host_ms=ms, report=r))
                print("NB TAIL", tag, "max ticks", max(s["window_ticks"] for s in r["samples"][r["warmup"]:]), flush=True)
                a.output.with_suffix(".partial.json").write_text(json.dumps(rounds)+"\n")
    results = {m:{p:summarize(rounds,m,p) for p in PROFILES} for m in modes}
    report = dict(schema=1, base_sha=a.base_sha, candidate_sha=a.candidate_sha,
                  elf_sha256={k:hashlib.sha256(v.read_bytes()).hexdigest() for k,v in artifacts.items()},
                  host=dict(machine=platform.machine(), platform=platform.platform(),
                    cpu=next((x for x in Path("/proc/cpuinfo").read_text().splitlines() if x.startswith("model name")),"unknown"),
                    affinity=sorted(os.sched_getaffinity(0)),qemu=subprocess.check_output(["qemu-system-aarch64","--version"],text=True).splitlines()[0]),
                  pairs=a.pairs, icount=icount_arg if "icount" in modes else None, rounds=rounds, results=results,
                  limitations="Instrumented probe, not production ELF, no I/O in IRQ. Vector excludes initial/final GPR operations/ERET. Virtual icount ticks approximate guest work; not cycles. Normal TCG counter includes host stalls. Never infer physical WCET. Early deadlines retained raw and counted; lateness distribution clamps only negative values to zero. First 3 samples warmup per boot; no outlier deletion.")
    a.output.write_text(json.dumps(report,indent=2,allow_nan=False)+"\n")
    for mode,profiles in results.items():
        for profile,result in profiles.items():
            for name,d in result["metrics"].items():
                print("NB TAIL RESULT",mode,profile,name,"median",d["median"],"p95",d["p95"],"p99",d["p99"],"max",d["max"],result["unit"])


def main():
    p=argparse.ArgumentParser(description=__doc__)
    sub=p.add_subparsers(dest="action",required=True)
    q=sub.add_parser("prepare")
    q.add_argument("archive",type=Path);q.add_argument("--worker",type=Path,required=True)
    q=sub.add_parser("run")
    for x in ("base","candidate","output","logs"):
        q.add_argument("--"+x,type=Path,required=True)
    q.add_argument("--base-sha",required=True);q.add_argument("--candidate-sha",required=True)
    q.add_argument("--pairs",type=int,default=5)
    q.add_argument("--mode",choices=("all",*MODES),default="all")
    q.add_argument("--icount-sleep",choices=("on","off"),default="on",
                   help="Allow QEMU clock warp when the guest is idle; phase measurements are active IRQ work.")
    a=p.parse_args()
    if a.action=="prepare": prepare(a.archive,a.worker)
    else:
        if not 2 <= a.pairs <= 20: p.error("pairs 2..20")
        run(a)

if __name__=="__main__": main()
