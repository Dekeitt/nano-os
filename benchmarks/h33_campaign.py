"""Balanced same-host H29-H33 and current-checkout campaign: compute and NanoOS-only latency.

H29-H33 are fixed revisions. "current" is always the checkout that runs the
campaign: a historical revision is never labelled as current."""
import argparse
import itertools
import json
from pathlib import Path
import platform
import statistics
import subprocess
import sys

from h30_campaign import validate_machine
from kernel_campaign import ipc_revision
from nanobench import distribution
from syscall_campaign import summarize as summarize_syscalls
from baremetal.syscall_protocol import OPS

SOURCES = {
    "h29": "7ad7b057bcdbf4df5d26039cd81a6e0a7fc290f6",
    "h30": "51f4f3df015a85b5f59ca5280dd56b73e3c20913",
    "h31": "f8bc8664ca03ea4d83bbdacf7c578744f59fe6f4",
    "h32": "4dea6dc87cbbd6f4ae4a00335246f306054bac77",
    "h33": "ab746d7bc58906011045aee839bfa5ece572e1ce"
}
CURRENT = "current"
NANO = (*SOURCES, CURRENT)
COMPUTE = ("bare-mmu", *NANO, "freertos", "threadx", "zephyr")
ROOT = Path(__file__).resolve().parent
LIMIT = 1.5
KINDS = ("compute", "syscall", "ipc", "scheduler")


def orders(modes, repeats):
    n = len(modes)
    if n < 2 or len(set(modes)) != n or type(repeats) is not int or repeats < 1:
        raise ValueError("invalid design")
    base = [0]
    for i in range(1, n):
        base.append((i+1)//2 if i%2 else n-i//2)
    rows = [tuple(modes[(x+j)%n] for x in base) for j in range(n)]
    if n%2:
        rows = [row for order in rows for row in (order, order[::-1])]
    return rows * repeats


def summarize(rounds, modes, repeats):
    plan = orders(modes, repeats)
    if [tuple(row["order"]) for row in rounds] != plan:
        raise ValueError("incomplete or unbalanced rounds")
    if len({r.get("raw",{}).get("revision") for row in rounds for r in row["reports"].values()})>1:
        raise ValueError("mixed benchmark revisions")
    samples = {m:[] for m in modes}
    medians = {m:[] for m in modes}
    freq = set()
    for row in rounds:
        if set(row["reports"]) != set(modes):
            raise ValueError("missing profile")
        for m, r in row["reports"].items():
            v = r["values"]
            if not v or any(x<=0 for x in v):
                raise ValueError("invalid values")
            freq.add(r["frequency"])
            samples[m].extend(v)
            medians[m].append(statistics.median(v))
    if len(freq)!=1 or next(iter(freq))<=0:
        raise ValueError("counter frequency mismatch")
    ratios = {}
    for a,b in itertools.combinations(modes,2):
        v = [x/y for x,y in zip(medians[a],medians[b])]
        ratios[f"{a}/{b}"] = dict(**distribution(v), wins=sum(x<1 for x in v), ties=sum(x==1 for x in v))
    spread = {m:max(v)/min(v) for m,v in medians.items()}
    return dict(aggregate={m:distribution(v) for m,v in samples.items()},
                boot_medians={m:distribution(v) for m,v in medians.items()},
                pairwise_ratios=ratios, spread=spread,
                unstable=[m for m,v in spread.items() if v>LIMIT])


def report_values(mode, raw):
    return dict(frequency=raw["frequency"],values=validate_machine(raw,"nano" if mode in NANO else mode),raw=raw)


def subprocess_report(elf, mode, logfile):
    p = subprocess.run([sys.executable,str(ROOT/"baremetal/run.py"),str(elf),mode],
                       text=True,capture_output=True,timeout=45)
    logfile.with_suffix(".stdout").write_text(p.stdout)
    logfile.with_suffix(".stderr").write_text(p.stderr)
    p.check_returncode()
    return json.loads(p.stdout)


def kernel_report(elf, logfile, kind):
    # Validators change with the kernel (H32 adds a dirty-RAM proof, H35 moves
    # EL0). Import them from the exact archived guest revision, in an isolated
    # Python process.
    archive = elf.resolve().parents[2]
    code = """
import json
from pathlib import Path
import sys
sys.path.insert(0, str(Path(sys.argv[1]) / "benchmarks"))
import kernel_campaign as k
marker, validate, samples = {
    "scheduler": lambda: (k.SCHED_MARKER, lambda d: k.validate_boot(d, 32, True), k.scheduler_samples),
    "ipc": lambda: (k.IPC_MARKER, k.validate_ipc, k.ipc_samples),
}[sys.argv[4]]()
data, _ = k.run_boot(Path(sys.argv[2]), 32, marker, validate, Path(sys.argv[3]))
print(json.dumps(samples(data)))
"""
    proc = subprocess.run([sys.executable, "-c", code, str(archive), str(elf.resolve()), str(logfile.resolve()), kind],
                          text=True, capture_output=True, timeout=45)
    logfile.with_suffix(".stderr").write_text(proc.stderr)
    proc.check_returncode()
    return json.loads(proc.stdout)


def measure(kind, mode, paths, logfile):
    if kind=="compute":
        return {"compute-us":report_values(mode,subprocess_report(paths[mode],"nano" if mode in NANO else mode,logfile))}
    if kind=="syscall":
        raw=subprocess_report(paths[mode],"nano-syscall",logfile)
        metrics=summarize_syscalls([raw])
        return {f"syscall-{op}-ns":dict(frequency=raw["frequency"], values=metrics[op]["samples"],raw=raw) for op in OPS}
    if kind=="ipc":
        raw=kernel_report(paths[mode],logfile,"ipc")
        # Old archives bring their own parser, which does not know the revision.
        raw["revision"]=ipc_revision(logfile.read_bytes())
        return {f"ipc-{size}-us":dict(frequency=raw["frequency"],
                values=[t*1e6/raw["frequency"]/4 for t in raw["ticks"][size][1:]],raw=raw) for size in ("8","64")}
    if kind=="scheduler":
        raw=kernel_report(paths[mode],logfile,"scheduler")
        return {"scheduler-vector-us":dict(frequency=raw["frequency"],values=[t*1e6/raw["frequency"] for t in raw["ticks"][3:]],raw=raw)}
    raise ValueError("unknown kind")


def main():
    p=argparse.ArgumentParser()
    p.add_argument("--root",type=Path,required=True,help="Runner temp directory with guest images")
    p.add_argument("--output",type=Path,required=True)
    p.add_argument("--logs",type=Path,required=True)
    p.add_argument("--kinds",nargs="+",choices=KINDS,default=KINDS,help="without compute no RTOS image is needed")
    p.add_argument("--repeats",type=int,default=4,help="repetitions of the balanced design")
    a=p.parse_args()
    a.logs.mkdir(parents=True,exist_ok=True)
    shell={m:a.root/f"nano-{m}-compute/zig-out/bin/nano-shell.elf" for m in NANO}
    compute={**shell,"bare-mmu":a.root/"baremetal-mmu.elf","freertos":a.root/"freertos.elf",
             "threadx":a.root/"threadx.elf","zephyr":a.root/"zbuild/zephyr/zephyr.elf"}
    ipc={m:a.root/f"nano-{m}-kernel/zig-out/bin/nano-ipc.elf" for m in NANO}
    sched={m:a.root/f"nano-{m}-kernel/zig-out/bin/nano-probe.elf" for m in NANO}
    checkout=subprocess.check_output(["git","rev-parse","HEAD"],text=True).strip()
    report=dict(schema=1,sources={**SOURCES,CURRENT:checkout},checkout=checkout,
                host=dict(machine=platform.machine(),cpu=next((x for x in Path("/proc/cpuinfo").read_text().splitlines() if x.startswith("model name")),"unknown"),
                          qemu=subprocess.check_output(["qemu-system-aarch64","--version"],text=True).splitlines()[0]),
                limitations="TCG wall time; compute native profiles differ (Zephyr GICv3/128 MiB, others GICv2/32 MiB), privileges and IRQ policy differ. IPC, syscall and vector window are NanoOS-only; batch averages, not per-operation tails. No hardware ranking.",
                campaigns={})
    for kind,modes,paths in (("compute",COMPUTE,compute),("syscall",NANO,shell),("ipc",NANO,ipc),("scheduler",NANO,sched)):
        if kind not in a.kinds: continue
        by_metric={}
        for i,order in enumerate(orders(modes,a.repeats),1):
            reports={}
            for m in order:
                for metric,r in measure(kind,m,paths,a.logs/f"{kind}-{i:03d}-{m}.log").items():
                    reports.setdefault(metric,{})[m]=r
            for metric,rows in reports.items():
                by_metric.setdefault(metric,[]).append(dict(order=list(order),reports=rows))
            print(f"NB H33 ROUND {kind} {i} {','.join(order)}",flush=True)
        for metric,rounds in by_metric.items():
            summary=summarize(rounds,modes,a.repeats)
            report["campaigns"][metric]=dict(rounds=rounds,**summary)
            for m,d in summary["aggregate"].items():
                print(f"NB H33 {metric} {m} n={len(d['samples'])} median={d['median']:.6f} p95={d['p95']:.6f} p99={d['p99']:.6f} max={d['max']:.6f} boot_spread={summary['spread'][m]:.6f}")
            for m in modes:
                if m==CURRENT: continue
                ratios=[statistics.median(r["reports"][CURRENT]["values"])/statistics.median(r["reports"][m]["values"]) for r in rounds]
                d=distribution(ratios)
                print(f"NB H33 {metric} current/{m} ratio={d['median']:.6f} p95={d['p95']:.6f} wins={sum(v<1 for v in ratios)}/{len(ratios)}")
            if summary["unstable"]:
                print(f"WARN {metric} noisy boots: {','.join(summary['unstable'])}; no stable ranking")
        a.output.write_text(json.dumps(report,indent=2,allow_nan=False)+"\n")
    print("NB H33 COMPLETE",flush=True)


if __name__=="__main__":
    main()
