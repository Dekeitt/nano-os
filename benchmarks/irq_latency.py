"""Measure GIC/CNTP/IRQ-entry phases in disposable NanoOS probe archives.

The first switch is a positive control: mask IRQ through the first deadline
plus 1 ms. It is checked but excluded from the three-sample warmup and metrics.
The remaining boot-thread samples normally use WFI; worker threads are
CPU-busy. A spin-only boot probe is an emulator diagnostic, never production.
No serial I/O in IRQ, no changes to the production kernel or Frame ABI.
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

PHASES = ("vector_to_ack", "gic_ack", "irq_dispatch", "timer_status",
          "timer_rearm", "timer_bookkeeping", "gic_eoi", "post_eoi")
MODES = ("wall", "icount")
PROFILES = ("base", "candidate")

TRACE = r'''//! Disposable benchmark. Only imported after instrumentation.
const uart = @import("../drivers/pl011.zig");
extern var nb_switch_count: u64;
extern var nb_switch_start: u64;
extern var nb_irq_deadline: u64;
var stamps: [64][7]u64 = undefined;
var starts: [64]u64 = undefined;
var deadlines: [64]u64 = undefined;
var reloads: [64]u64 = undefined;
var tokens: [64]u32 = undefined;

inline fn at() u64 {
    return asm volatile ("isb; mrs %[v], cntpct_el0" : [v] "=r" (-> u64) :: .{ .memory = true });
}

pub inline fn mark(comptime phase: usize) void {
    const index = nb_switch_count;
    if (index >= 64) return;
    const value = at();
    const dest: *volatile u64 = &stamps[index][phase];
    dest.* = value;
}
pub inline fn begin() void {
    const index = nb_switch_count;
    if (index >= 64) return;
    starts[index] = nb_switch_start;
    deadlines[index] = nb_irq_deadline;
    mark(0);
}
pub inline fn token(value: u32) void {
    const index = nb_switch_count;
    if (index < 64) tokens[index] = value;
}
pub inline fn reload() void {
    const index = nb_switch_count;
    if (index < 64) reloads[index] = asm volatile ("mrs %[v], cntp_cval_el0" : [v] "=r" (-> u64) :: .{ .memory = true });
}
pub fn dump() void {
    uart.write("NB IRQ WAIT @BOOT_WAIT@\n");
    for (0..@intCast(nb_switch_count)) |i| {
        uart.write("NB IRQ "); uart.writeDecimal(i);
        uart.write(" "); uart.writeDecimal(starts[i]);
        uart.write(" "); uart.writeDecimal(deadlines[i]);
        uart.write(" "); uart.writeDecimal(reloads[i]);
        uart.write(" "); uart.writeDecimal(tokens[i]);
        for (stamps[i]) |stamp| {
            uart.write(" "); uart.writeDecimal(stamp);
        }
        uart.write("\n");
    }
}
'''


def prepare(root,boot_wait="wfi"):
    instrument(root)
    (root/"src/scheduler/irq_trace.zig").write_text(TRACE.replace("@BOOT_WAIT@",boot_wait))
    if boot_wait=="spin":
        patch(root,"src/kernel.zig","        while (!sched_probe.done()) cpu.nano_wait_irq();",
              '        while (!sched_probe.done()) asm volatile ("nop" ::: .{ .memory = true });')
    vector = "src/arch/aarch64/vectors.S"
    patch(root, vector, "nb_switch_start: .skip 8", """.global nb_switch_start
nb_switch_start: .skip 8
.global nb_irq_deadline
nb_irq_deadline: .skip 8""")
    patch(root, vector, "    str x0, [x1]\n    .endif", """    str x0, [x1]
    mrs x0, cntp_cval_el0
    adrp x1, nb_irq_deadline
    add x1, x1, :lo12:nb_irq_deadline
    str x0, [x1]
    .endif""")
    exc = "src/arch/aarch64/exceptions.zig"
    patch(root, exc, 'const timer = @import("../../drivers/generic_timer.zig");',
          'const timer = @import("../../drivers/generic_timer.zig");\nconst irq_trace = @import("../../scheduler/irq_trace.zig");')
    patch(root, exc, "        irq_el1h => {\n            const token = gic.acknowledge();",
          """        irq_el1h => {
            irq_trace.begin();
            const token = gic.acknowledge();
            irq_trace.mark(1);
            irq_trace.token(token);""")
    patch(root, exc, """            const io_deadline = if (options.block_irq or options.gpu_irq) timer.ioDeadlineArmed() else false;
            if (id == gic.timer_intid and timer.onInterrupt()) {
                gic.end(token);
""", """            const io_deadline = if (options.block_irq or options.gpu_irq) timer.ioDeadlineArmed() else false;
            if (id == gic.timer_intid) irq_trace.mark(2);
            if (id == gic.timer_intid and timer.onInterrupt()) {
                irq_trace.mark(5);
                gic.end(token);
                irq_trace.mark(6);
""")
    timer = "src/drivers/generic_timer.zig"
    patch(root, timer, 'const cpu = @import("../arch/aarch64/cpu.zig");',
          'const cpu = @import("../arch/aarch64/cpu.zig");\nconst irq_trace = @import("../scheduler/irq_trace.zig");')
    patch(root, timer, "    if (options.idle_tickless and modeStorage().* == .deadline) {",
          "    irq_trace.mark(3);\n    if (options.idle_tickless and modeStorage().* == .deadline) {")
    patch(root, timer, "    tickStorage().* = tickStorage().* +% 1;",
          "    irq_trace.mark(4);\n    irq_trace.reload();\n    tickStorage().* = tickStorage().* +% 1;")
    probe = "src/scheduler/probe.zig"
    patch(root, probe, 'const scheduler = @import("kernel.zig");',
          'const scheduler = @import("kernel.zig");\nconst irq_trace = @import("irq_trace.zig");')
    patch(root, probe, '    uart.write("SCHED: switches=");',
          '    irq_trace.dump();\n    uart.write("SCHED: switches=");')
    patch(root, "src/kernel.zig", "    timer.start();\n    cpu.nano_enable_irq();", r"""    timer.start();
    if (options.probes) {
        // Positive control, first (warmup) IRQ only. Keep DAIF.I set until
        // 1ms past the actual comparator. No artificial delay in later samples.
        const due = asm volatile ("mrs %[v], cntp_cval_el0" : [v] "=r" (-> u64) :: .{ .memory = true });
        const until = due + cpu.nano_timer_frequency() / 1000;
        while (true) {
            const now = asm volatile ("isb; mrs %[v], cntpct_el0" : [v] "=r" (-> u64) :: .{ .memory = true });
            if (now >= until) break;
        }
    }
    cpu.nano_enable_irq();""")


def parse(data):
    report = scheduler_samples(data)
    ticks = report["ticks"]
    waits=re.findall(rb"^NB IRQ WAIT (wfi|spin)\r?$",data,re.M)
    if len(waits)!=1: raise ValueError("missing or duplicate boot wait profile")
    boot_wait=waits[0].decode("ascii")
    rows = [tuple(map(int, row)) for row in re.findall(
        rb"^NB IRQ " + rb" ".join([rb"(\d+)"]*12) + rb"\r?$", data, re.M)]
    if [r[0] for r in rows] != list(range(len(ticks))):
        raise ValueError("missing, duplicate or out-of-order IRQ row")
    samples = []
    previous_reload = None
    for (index,start,deadline,reload,token,*marks),total in zip(rows,ticks):
        if not (0 < deadline and 0 < start <= marks[0] <= marks[1] <= marks[2] <= marks[3]
                <= marks[4] <= marks[5] <= marks[6] <= start+total):
            raise ValueError("invalid IRQ phase clock")
        if token & 0x3ff != 30 or reload <= deadline:
            raise ValueError("unexpected GIC INTID or CNTP not rearmed")
        if previous_reload is not None and deadline != previous_reload:
            raise ValueError("CNTP deadline chain broken")
        previous_reload = reload
        boundaries = (start,*marks,start+total)
        phases = dict(zip(PHASES,(b-a for a,b in zip(boundaries,boundaries[1:]))))
        samples.append(dict(index=index, source=boot_wait if index%3==0 else "busy",
                            start=start, deadline=deadline, reload=reload, token=token,
                            entry_lateness_ticks=start-deadline, window_ticks=total, phases=phases))
    hold_ticks=report["frequency"]//1000
    if samples[0]["entry_lateness_ticks"] < hold_ticks:
        raise ValueError("masked-IRQ positive control did not observe requested hold")
    return dict(frequency=report["frequency"], warmup=report["warmup"],
                hold_ticks=hold_ticks,boot_wait=boot_wait,samples=samples)


def summarize(rounds,mode,profile):
    runs=[r["report"] for r in rounds if r["mode"]==mode and r["profile"]==profile]
    if not runs or len({r["frequency"] for r in runs})!=1:
        raise ValueError("empty/inconsistent IRQ runs")
    freq=runs[0]["frequency"]
    if len({r["boot_wait"] for r in runs})!=1: raise ValueError("mixed boot wait profiles")
    boot_wait=runs[0]["boot_wait"]
    raw=[s for r in runs for s in r["samples"][r["warmup"]:]]
    scale=1e6/freq if mode=="wall" else 1
    def stats(values):
        return distribution([v*scale for v in values])
    metrics={"window":stats(s["window_ticks"] for s in raw),
             "entry_late":stats(max(0,s["entry_lateness_ticks"]) for s in raw)}
    for source in (boot_wait,"busy"):
        metrics[f"entry_late_{source}"]=stats(max(0,s["entry_lateness_ticks"]) for s in raw if s["source"]==source)
    for phase in PHASES:
        metrics[phase]=stats(s["phases"][phase] for s in raw)
    return dict(unit="us" if mode=="wall" else "virtual counter ticks",
                frequency=freq, count=len(raw),
                boot_wait=boot_wait, boot_count=sum(s["source"]==boot_wait for s in raw),
                busy_count=sum(s["source"]=="busy" for s in raw),
                early_entries=sum(s["entry_lateness_ticks"]<0 for s in raw),
                masked_control_ticks=[r["samples"][0]["entry_lateness_ticks"] for r in runs],
                expected_hold_ticks=runs[0]["hold_ticks"],
                metrics=metrics)


def run(a):
    a.logs.mkdir(parents=True,exist_ok=True)
    artifacts=dict(base=a.base.resolve(),candidate=a.candidate.resolve())
    rounds=[]
    modes=MODES if a.mode=="all" else (a.mode,)
    for mode in modes:
        for index in range(a.pairs):
            order=PROFILES if index%2==0 else PROFILES[::-1]
            for profile in order:
                tag=f"{mode}-{index}-{profile}"
                cmd=normal_command(str(artifacts[profile]),32)
                if mode=="icount": cmd+=["-icount","shift=4,sleep=on"]
                try:
                    data,ms=capture(cmd,SCHED_MARKER,timeout=60)
                except RuntimeError as err:
                    (a.logs/f"{tag}.error.txt").write_text(str(err)+"\n")
                    raise
                (a.logs/f"{tag}.log").write_bytes(data)
                validate_boot(data,32,True)
                r=parse(data)
                if r["boot_wait"]!=a.boot_wait: raise ValueError("boot wait profile mismatch")
                rounds.append(dict(mode=mode,round=index,profile=profile,host_ms=ms,report=r))
                print("NB IRQ RUN",tag,"positive control",r["samples"][0]["entry_lateness_ticks"],
                      "max window",max(s["window_ticks"] for s in r["samples"][r["warmup"]:]),flush=True)
                a.output.with_suffix(".partial.json").write_text(json.dumps(rounds)+"\n")
    results={m:{p:summarize(rounds,m,p) for p in PROFILES} for m in modes}
    report=dict(schema="NanoBench-irq-phases-v1",base_sha=a.base_sha,candidate_sha=a.candidate_sha,
                elf_sha256={k:hashlib.sha256(v.read_bytes()).hexdigest() for k,v in artifacts.items()},
                host=dict(machine=platform.machine(),platform=platform.platform(),
                    cpu=next((x for x in Path("/proc/cpuinfo").read_text().splitlines() if x.startswith("model name")),"unknown"),
                    affinity=sorted(os.sched_getaffinity(0)),qemu=subprocess.check_output(["qemu-system-aarch64","--version"],text=True).splitlines()[0]),
                pairs=a.pairs,boot_wait=a.boot_wait,icount="shift=4,sleep=on" if "icount" in modes else None,rounds=rounds,results=results,
                limitations="Instrumented probe, no serial in IRQ; entry stamp follows initial x0/x1 save, return excludes final restore/ERET. Brackets include instrumentation and adjacent instructions; timer_rearm includes mode decision, GIC EOI includes both DSBs. Lateness includes delivery, masking, WFI clock warp/host scheduling; not physical WCET. First 3 samples excluded, first is positive control. Early delays retained raw, only clamped for distribution.")
    a.output.write_text(json.dumps(report,indent=2,allow_nan=False)+"\n")
    for mode,profiles in results.items():
        for profile,result in profiles.items():
            for name,d in result["metrics"].items():
                print("NB IRQ RESULT",mode,profile,name,"median",d["median"],"p95",d["p95"],
                      "p99",d["p99"],"max",d["max"],result["unit"])
            print("NB IRQ CONTROL",mode,profile,result["masked_control_ticks"],"expected >=",result["expected_hold_ticks"],flush=True)


def main():
    p=argparse.ArgumentParser(description=__doc__)
    sub=p.add_subparsers(dest="action",required=True)
    q=sub.add_parser("prepare");q.add_argument("archive",type=Path)
    q.add_argument("--boot-wait",choices=("wfi","spin"),default="wfi")
    q=sub.add_parser("run")
    for field in ("base","candidate","output","logs"):
        q.add_argument("--"+field,type=Path,required=True)
    q.add_argument("--base-sha",required=True);q.add_argument("--candidate-sha",required=True)
    q.add_argument("--pairs",type=int,default=5)
    q.add_argument("--mode",choices=("all",*MODES),default="all")
    q.add_argument("--boot-wait",choices=("wfi","spin"),default="wfi")
    a=p.parse_args()
    if a.action=="prepare": prepare(a.archive,a.boot_wait)
    else:
        if not 2<=a.pairs<=20: p.error("pairs 2..20")
        run(a)

if __name__=="__main__": main()
