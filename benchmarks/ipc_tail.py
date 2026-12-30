"""Attribute the IPC round-trip tail to the timer IRQ, in disposable archives.

Each sample keeps start, IRQ handler, return to EL0 and end, so a slow sample
splits into guest work, late timer delivery and the preemption itself. `wall`
uses the normal TCG counter (host noise included); `icount` advances 16 ns per
guest instruction and repeats exactly."""
import argparse
import contextlib
import json
import os
import platform
import re
import subprocess
import sys
import tempfile
import time
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parents[1]/"tests"))
import ipc_phase
from instrument_kernel import patch
from ipc_smoke import validate as validate_ipc
from kernel_campaign import IPC_MARKER
from nanobench import distribution
from performance import capture, normal_command

COUNT = 28  # per size and phase, first WARMUP discarded
WARMUP = 4
MODES = ("wall", "icount")
SIZES = (8, 64)
LOADS = ("none", "cpu-load", "both-loads")
ICOUNT = "shift=4,sleep=on"
RUNTIME = "src/ipc/runtime.zig"
FIELDS = ("start", "end", "deadline", "irq", "resume", "observed")

@contextlib.contextmanager
def load(kind, where):
    procs = []
    writer = "import os,sys\nf=os.open(sys.argv[1],os.O_CREAT|os.O_RDWR,0o600)\nwhile True:\n os.pwrite(f,b'x'*4194304,0);os.fsync(f)"
    codes = [writer]*(2*(kind == "both-loads"))+["while True: pass"]*(os.cpu_count()*(kind != "none"))
    try:
        for i, code in enumerate(codes):
            procs.append(subprocess.Popen([sys.executable, "-c", code, str(Path(where)/f"load{i}")]))
        if codes: time.sleep(.3)
        yield
    finally:
        for p in procs: p.kill(); p.wait()

def prepare(root, sizes=SIZES):
    """Adds timestamps to the tree in `root`; its IPC paths stay as they are."""
    ipc_phase.prepare(root, False)
    patch(root, RUNTIME, "var nb_last_irq: u64 = 0;", "var nb_last_irq: u64 = 0;\nvar nb_last_resume: u64 = 0;")
    patch(root, RUNTIME, "                    1 => nb_last_irq,", "                    1 => nb_last_irq,\n                    2 => nb_last_resume,")
    # The vector restores this frame next, whichever path took the IRQ.
    patch(root, "src/arch/aarch64/exceptions.zig", "                        try ipc.onIrq(frame);",
          "                        try ipc.onIrq(frame);\n                        if (frame.elr != 0 and frame.spsr & 0xf == 0) ipc.nbResumed();")
    patch(root, RUNTIME, "    const result = nano_resume_user(&slot.frame, slot.sp);",
          "    nbResumed();\n    const result = nano_resume_user(&slot.frame, slot.sp);")
    patch(root, RUNTIME, "pub fn isActive() bool {", '''pub fn nbResumed() void {
    if (nb_last_resume < nb_last_irq) nb_last_resume = asm volatile ("isb; mrs %[v], cntpct_el0" : [v] "=r" (-> u64) :: .{ .memory = true });
}
pub fn isActive() bool {''')
    app = root/"apps/ipc/main.zig"
    text = app.read_text()
    reading = "struct { start: u64, end: u64, deadline: u64, irq: u64, observed: u64 };"
    for old, new in (
        # Static storage: the 4 KiB user stack cannot hold every sample.
        ("fn nbPing(id: u64) void {", f"const NbReading = {reading.replace('observed', 'back: u64, observed')}\n"
         f"var nb_samples: [{COUNT*2}]NbReading = undefined;\nfn nbPing(id: u64) void {{"),
        (f"    const Reading = {reading}\n", ""), ("    var samples: [24]Reading = undefined;", "    const samples = &nb_samples;"),
        ("                const irq = nbRead(1);", "                const irq = nbRead(1);\n                const back = nbRead(2);"),
        (".irq = irq,", ".irq = irq, .back = back,"),
        ("nbNumber(r.irq);", 'nbNumber(r.irq); output(" "); nbNumber(r.back);'),
        ("for (0..24)", f"for (0..{COUNT*2})"),
        ("[_]usize{8,64}", "[_]usize{" + ",".join(map(str, sizes)) + "}"),
        # Sweep 1..24 us before expiry: the IRQ lands on every part of the path.
        ("fn nbPhase(freq: u64, near: bool) u64 {", "fn nbPhase(freq: u64, near: bool, us: u64) u64 {"),
        ("const lead = freq / 50000;", "const lead = freq / 1000000 * us;"),
        ("nbPhase(freq, index % 2 == 1)", "nbPhase(freq, index % 2 == 1, 1 + index / 2 % 24)"),
    ):
        if text.count(old) != 1: raise ValueError(f"expected one {old!r}")
        text = text.replace(old, new)
    app.write_text(text)

def parse(raw, sizes=SIZES):
    freq = re.findall(rb"^NB PHASE FREQ (\d+)\r?$", raw, re.M)
    rows = [tuple(map(int, m)) for m in re.findall(rb"^NB PHASE RTT" + rb" (\d+)"*8 + rb"\r?$", raw, re.M)]
    if len(freq) != 1 or int(freq[0]) < 1000000 or len(re.findall(rb"^NB PHASE DONE\r?$", raw, re.M)) != 1:
        raise ValueError("missing frequency or completion")
    if [r[:2] for r in rows] != [(s, i) for s in sizes for i in range(COUNT*2)]:
        raise ValueError("missing, duplicate or reordered sample")
    out = []
    for size, index, *stamps in rows:
        r = dict(zip(FIELDS, stamps), size=size, index=index, requested="near" if index % 2 else "far", warmup=index//2 < WARMUP)
        if not 0 < r["start"] < r["end"] <= r["observed"] or r["irq"] > r["observed"] or r["resume"] > r["observed"]:
            raise ValueError("inconsistent timestamps")
        r["interrupted"] = r["start"] <= r["irq"] <= r["end"]
        if r["interrupted"] and not r["irq"] <= r["resume"] <= r["end"]: raise ValueError("IRQ without return")
        out.append(r)
    return dict(frequency=int(freq[0]), rows=out)

def summarize(reports):
    """Every retained sample appears in `all`; the split is by observed IRQ."""
    freq = {r["frequency"] for r in reports}
    if len(freq) != 1: raise ValueError("frequency mismatch")
    scale = 1e6/freq.pop()
    out = {}
    for size in dict.fromkeys(r["size"] for r in reports[0]["rows"]):
        rows = [r for rep in reports for r in rep["rows"] if r["size"] == size and not r["warmup"]]
        hit = [r for r in rows if r["interrupted"]]
        total = lambda rs: [(r["end"]-r["start"])*scale for r in rs]
        values = dict(all=total(rows), clean=total([r for r in rows if not r["interrupted"]]), interrupted=total(hit),
            late=[max(0, r["irq"]-r["deadline"])*scale for r in hit],
            preempt=[(r["resume"]-r["irq"])*scale for r in hit],
            rest=[(r["end"]-r["start"]-(r["resume"]-r["irq"]))*scale for r in hit])
        p95 = distribution(values["all"])["p95"]
        out[str(size)] = dict({k: distribution(v) if v else None for k, v in values.items()},
            above_p95=sum(v >= p95 for v in values["all"]),
            above_p95_interrupted=sum(v >= p95 for v in values["interrupted"]))
    return out

def campaign(a):
    a.logs.mkdir(parents=True, exist_ok=True)
    images = {"control": a.control, "candidate": a.candidate}
    if a.same: images["same"] = a.control
    names, runs = list(images), []
    for i in range(a.rounds):
        order = names if i % 2 == 0 else names[::-1]
        for mode in a.modes:
            for name in order:
                cmd = normal_command(str(images[name]), 32)
                if mode == "icount": cmd += ["-icount", ICOUNT]
                with tempfile.TemporaryDirectory() as tmp, load(a.load, tmp): data, _ = capture(cmd, IPC_MARKER, 90)
                (a.logs/f"{i}-{mode}-{name}.log").write_bytes(data)
                validate_ipc(data)
                runs.append(dict(round=i, mode=mode, image=name, report=parse(data, a.sizes)))
    result = {m: {n: summarize([r["report"] for r in runs if r["mode"] == m and r["image"] == n]) for n in names} for m in a.modes}
    a.output.write_text(json.dumps(dict(schema=1, workload="ipc-tail-v1", rounds=a.rounds, load=a.load, icount=ICOUNT,
        qemu=subprocess.check_output(["qemu-system-aarch64", "--version"], text=True).splitlines()[0],
        platform=dict(machine=platform.machine(), cpus=os.cpu_count()), runs=runs, metrics=result,
        limitations="Instrumented TCG images, not production ELF; no physical time or WCET. All retained outliers kept; irq is the handler timestamp, after GIC acknowledge."),
        allow_nan=False)+"\n")
    for mode, images_ in result.items():
        for name, sizes in images_.items():
            for size, d in sizes.items():
                print(f"IPC TAIL {mode} {size}B {name}: >=p95 {d['above_p95_interrupted']}/{d['above_p95']} con IRQ")
                for key in ("all", "clean", "interrupted", "late", "preempt", "rest"):
                    v = d[key]
                    if v: print(f"    {key:<12} n={len(v['samples']):<4} p50={v['median']:.3f} p95={v['p95']:.3f} p99={v['p99']:.3f} max={v['max']:.3f} us")

if __name__ == "__main__":
    p = argparse.ArgumentParser(description=__doc__); sub = p.add_subparsers(dest="action", required=True)
    t = sub.add_parser("prepare"); t.add_argument("archive", type=Path)
    c = sub.add_parser("campaign")
    for q in (t, c): q.add_argument("--sizes", nargs="+", type=int, default=SIZES)
    c.add_argument("--load", choices=LOADS, default="none", help="busy host during every boot")
    for name in ("control", "candidate", "logs", "output"): c.add_argument("--"+name, type=Path, required=True)
    c.add_argument("--rounds", type=int, default=6); c.add_argument("--modes", nargs="+", choices=MODES, default=MODES)
    c.add_argument("--same", action="store_true", help="also run the control twice (A/A)")
    a = p.parse_args()
    if any(not 1 <= s <= 64 for s in a.sizes) or len(set(a.sizes)) != len(a.sizes): p.error("sizes: distinct, 1..64")
    if a.action == "prepare": prepare(a.archive, a.sizes)
    elif a.rounds < 2 or a.rounds % 2: p.error("rounds must be even")
    else: campaign(a)
