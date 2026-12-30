"""Timer-phase IPC A/B experiment. All instrumentation stays in disposable archives."""
import argparse
import json
from pathlib import Path
import os
import platform
import re
import statistics
import subprocess
from ipc_diagnostic import prepare as prepare_ab
from instrument_kernel import patch
from kernel_campaign import run_boot, IPC_MARKER
from ipc_smoke import validate as validate_ipc
from nanobench import distribution

SIZES=(8,16,32,64)
COUNT=24
WARMUP=4
PING=r'''fn nbRead(key: u64) u64 {
    const value = nano_call(0x4e42, key, 0, 0);
    require(value >= 0, 111);
    return @intCast(value);
}
fn nbPhase(freq: u64, near: bool) u64 {
    const limit = nbCounter() + freq;
    while (true) {
        const deadline = nbRead(0);
        const now = nbCounter();
        require(deadline != 0 and now < limit, 112);
        if (near) {
            // Aim 20 us before expiry; retain late starts caused by host/guest jitter.
            const lead = freq / 50000;
            if (deadline > lead) {
                while (nbCounter() < deadline - lead) {}
            }
            return deadline;
        }
        if (deadline > now and deadline - now >= freq / 20) return deadline;
        while (nbCounter() < deadline) {}
    }
}
fn nbPing(id: u64) void {
    const freq = asm volatile ("mrs %[v], cntfrq_el0" : [v] "=r" (-> u64));
    require(freq >= 50000, 113);
    if (id == 1) {
        output("NB PHASE FREQ "); nbNumber(freq); output("\n");
    }
    var buf: [64]u8 = undefined;
    var expected: [64]u8 = undefined;
    const Reading = struct { start: u64, end: u64, deadline: u64, irq: u64, observed: u64 };
    var samples: [24]Reading = undefined;
    for ([_]usize{8,16,32,64}) |size| {
        // Closing round 24 is discarded: after its last reply the peer prints and
        // exits, and the kernel reaps it before this process runs again.
        for (0..25) |index| {
            for (expected[0..size], 0..) |*b, j| b.* = @intCast(index + j);
            if (id == 1) {
                const deadline = if (index < samples.len) nbPhase(freq, index % 2 == 1) else nbRead(0);
                const start = nbCounter();
                require(send(2, expected[0..size]) == @as(i64, @intCast(size)), 101);
                require(receive(buf[0..size], true) == @as(i64, @intCast(size)), 102);
                require(std.mem.eql(u8, buf[0..size], expected[0..size]), 103);
                const end = nbCounter();
                const irq = nbRead(1);
                const observed = nbCounter();
                require(end > start and observed >= end and irq <= observed, 114);
                if (index < samples.len) samples[index] = .{ .start = start, .end = end, .deadline = deadline, .irq = irq, .observed = observed };
            } else {
                require(receive(buf[0..size], true) == @as(i64, @intCast(size)), 104);
                require(std.mem.eql(u8, buf[0..size], expected[0..size]), 105);
                require(send(1, buf[0..size]) == @as(i64, @intCast(size)), 106);
            }
        }
        if (id == 1) {
            for (samples, 0..) |r, index| {
                output("NB PHASE RTT "); nbNumber(size); output(" "); nbNumber(index); output(" ");
                nbNumber(r.start); output(" "); nbNumber(r.end); output(" "); nbNumber(r.deadline); output(" ");
                nbNumber(r.irq); output(" "); nbNumber(r.observed); output("\n");
            }
        }
    }
    if (id == 1) output("NB PHASE DONE\n");
}

'''

def prepare(root,candidate):
    prepare_ab(root,candidate,"send-direct")
    runtime="src/ipc/runtime.zig"
    patch(root,runtime,"var preemptions: usize = 0;","var preemptions: usize = 0;\nvar nb_last_irq: u64 = 0;")
    patch(root,runtime,"    preemptions += 1;",'''    nb_last_irq = asm volatile ("isb; mrs %[v], cntpct_el0" : [v] "=r" (-> u64) :: .{ .memory = true });
    preemptions += 1;''')
    patch(root,runtime,"    preemptions = 0;","    preemptions = 0;\n    nb_last_irq = 0;")
    patch(root,runtime,"        switch (frame.gpr[8]) {",'''        switch (frame.gpr[8]) {
            // Disposable benchmark only; never added to the production ABI.
            0x4e42 => {
                const value: u64 = switch (frame.gpr[0]) {
                    0 => asm volatile ("isb; mrs %[v], cntp_cval_el0" : [v] "=r" (-> u64) :: .{ .memory = true }),
                    1 => nb_last_irq,
                    else => { setValue(frame, -22); return; },
                };
                setValue(frame, @bitCast(value));
                return;
            },''')
    p=root/"apps/ipc/main.zig"
    s=p.read_text(); a=s.index("fn nbPing(id: u64) void {"); b=s.index("export fn _start",a)
    p.write_text(s[:a]+PING+s[b:])


def parse(raw):
    fs=re.findall(rb"^NB PHASE FREQ (\d+)\r?$",raw,re.M)
    rows=[tuple(map(int,m)) for m in re.findall(rb"^NB PHASE RTT (\d+) (\d+) (\d+) (\d+) (\d+) (\d+) (\d+)\r?$",raw,re.M)]
    if len(fs)!=1 or int(fs[0])<50000 or len(re.findall(rb"^NB PHASE DONE\r?$",raw,re.M))!=1:
        raise ValueError("missing phase completion or counter frequency")
    if [(size,i) for size,i,*_ in rows]!=[(size,i) for size in SIZES for i in range(COUNT)]:
        raise ValueError("missing, duplicate or reordered phase sample")
    f=int(fs[0]); out=[]; previous=0
    for size,i,start,end,deadline,irq,observed in rows:
        if not (0<start<end<=observed and deadline>0 and 0<=irq<=observed and start>=previous):
            raise ValueError("inconsistent timestamps")
        previous=observed
        lead=(deadline-start)*1e6/f
        actual="late" if lead<=0 else "near" if lead<=50 else "far" if lead>=20000 else "other"
        out.append(dict(size=size,index=i,requested="near" if i%2 else "far",actual=actual,warmup=i<WARMUP,
            start=start,end=end,deadline=deadline,irq=irq,observed=observed,lead_us=lead,elapsed_us=(end-start)*1e6/f,
            deadline_crossed=start<=deadline<=end,irq_in_window=start<=irq<=end,irq_after_window=end<irq<=observed))
    return dict(frequency=f,rows=out)


def stats(rows):
    return distribution([r["elapsed_us"] for r in rows]) if rows else None


def summarize(pairs):
    if len(pairs)<4 or len(pairs)%2: raise ValueError("even >=4 paired rounds required")
    if any(p["order"]!=(["control","candidate"] if i%2==0 else ["candidate","control"]) or set(p["reports"])!={"control","candidate"} for i,p in enumerate(pairs)):
        raise ValueError("unbalanced pairs")
    if len({r["frequency"] for p in pairs for r in p["reports"].values()})!=1: raise ValueError("frequency mismatch")
    def select(report,size,requested):
        return [r for r in report["rows"] if not r["warmup"] and r["size"]==size and r["requested"]==requested]
    result={}
    for size in SIZES:
        for phase in ("far","near"):
            modes={}
            for mode in ("control","candidate"):
                rows=[r for p in pairs for r in select(p["reports"][mode],size,phase)]
                if len(rows)!=len(pairs)*10: raise ValueError("invalid measured sample count")
                modes[mode]=dict(all_us=stats(rows),actual_counts={k:sum(r["actual"]==k for r in rows) for k in ("far","near","late","other")},
                    deadline_crossings=sum(r["deadline_crossed"] for r in rows),irq_in_window=sum(r["irq_in_window"] for r in rows),
                    irq_after_window=sum(r["irq_after_window"] for r in rows),
                    irq_us=stats([r for r in rows if r["irq_in_window"]]),
                    no_observed_irq_us=stats([r for r in rows if not r["irq_in_window"] and not r["irq_after_window"]]))
            ratios={k:[] for k in ("median","p95")}
            for p in pairs:
                a,b=(stats(select(p["reports"][mode],size,phase)) for mode in ("control","candidate"))
                for k in ratios: ratios[k].append(b[k]/a[k])
            result[f"{size}/{phase}"]=dict(modes=modes,paired_ratios=ratios,**{k+"_ratio":statistics.median(v) for k,v in ratios.items()})
    return result


def campaign(a):
    a.logs.mkdir(parents=True,exist_ok=True); pairs=[]
    for i in range(a.rounds):
        order=["control","candidate"] if i%2==0 else ["candidate","control"]
        reports={}
        for mode in order:
            data,_=run_boot(getattr(a,mode),32,IPC_MARKER,validate_ipc,a.logs/f"{i}-{mode}.log",timeout=30)
            reports[mode]=parse(data)
        pairs.append(dict(order=order,reports=reports)); print("NB PHASE ROUND",i+1,",".join(order),flush=True)
    metrics=summarize(pairs)
    report=dict(schema=1,workload="ipc-timer-phase-v2",commit=os.environ.get("GITHUB_SHA","local"),
        platform=dict(machine=platform.machine(),cpu=next((x for x in Path("/proc/cpuinfo").read_text().splitlines() if x.startswith("model name")),"unknown"),qemu=subprocess.check_output(["qemu-system-aarch64","--version"],text=True).splitlines()[0]),
        rounds=pairs,metrics=metrics,limitations="TCG; last IPC EL0 IRQ handler timestamp only, not hardware IRQ assertion; most recent IRQ after end makes earlier IRQ attribution ambiguous. Near/far requested groups retain all samples, including late starts, with actual lead and crossing counts; no WCET or physical claim.")
    a.output.write_text(json.dumps(report,indent=2,allow_nan=False)+"\n")
    for k,m in metrics.items():
        print(f"NB PHASE {k} median_ratio={m['median_ratio']:.6f} p95_ratio={m['p95_ratio']:.6f}")
        for mode,d in m["modes"].items():
            print(f"NB PHASE {k} {mode} n={len(d['all_us']['samples'])} median={d['all_us']['median']:.3f} p95={d['all_us']['p95']:.3f} p99={d['all_us']['p99']:.3f} max={d['all_us']['max']:.3f} irq={d['irq_in_window']} deadline={d['deadline_crossings']} late={d['actual_counts']['late']} post_irq={d['irq_after_window']}")

if __name__=="__main__":
    p=argparse.ArgumentParser(); sub=p.add_subparsers(dest="action",required=True)
    t=sub.add_parser("prepare"); t.add_argument("archive",type=Path); t.add_argument("--candidate",action="store_true")
    c=sub.add_parser("campaign")
    for name in ("control","candidate","logs","output"): c.add_argument("--"+name,type=Path,required=True)
    c.add_argument("--rounds",type=int,default=8)
    a=p.parse_args()
    if a.action=="prepare": prepare(a.archive,a.candidate)
    elif a.rounds<4 or a.rounds%2: p.error("rounds must be even and >=4")
    else: campaign(a)
