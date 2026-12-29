"""Paired syscall and scheduler A/B; all measurements retained, no timing gate."""
import argparse
import itertools
import json
from pathlib import Path
import statistics
import subprocess
import sys
import platform

from nanobench import distribution
from syscall_campaign import summarize as summarize_syscalls
from baremetal.syscall_protocol import OPS

MODES=("h29","control","candidate")
ROOT=Path(__file__).resolve().parent

def orders(repeats):
    if type(repeats) is not int or repeats<1:
        raise ValueError("invalid repeats")
    return list(itertools.permutations(MODES))*repeats

def summarize(rounds, repeats):
    if [tuple(r["order"]) for r in rounds]!=orders(repeats):
        raise ValueError("incomplete or unbalanced campaign")
    vals={m:[] for m in MODES}
    med={m:[] for m in MODES}
    maxes={m:[] for m in MODES}
    freqs=set()
    for r in rounds:
        if set(r["reports"])!=set(MODES):
            raise ValueError("missing profile")
        for m,v in r["reports"].items():
            data=v["values"]
            if not data or any(t<=0 for t in data):
                raise ValueError("invalid data")
            freqs.add(v["frequency"])
            vals[m].extend(data)
            med[m].append(statistics.median(data))
            maxes[m].append(max(data))
    if len(freqs)!=1 or next(iter(freqs))<=0:
        raise ValueError("frequency changed")
    ratios={}
    for m in ("h29","control"):
        x=[a/b for a,b in zip(med["candidate"],med[m])]
        ratios[m]=dict(**distribution(x),wins=sum(t<1 for t in x))
    return dict(aggregate={m:distribution(v) for m,v in vals.items()},
                boot_medians={m:distribution(v) for m,v in med.items()},
                boot_maxima={m:distribution(v) for m,v in maxes.items()},
                boot_spread={m:max(v)/min(v) for m,v in med.items()},
                candidate_over=ratios,
                tails={m:{"over_100":sum(x>100 for x in v),"over_500":sum(x>500 for x in v)} for m,v in vals.items()})

def run_json(cmd,log):
    p=subprocess.run(cmd,text=True,capture_output=True,timeout=45)
    log.with_suffix(".stdout").write_text(p.stdout)
    log.with_suffix(".stderr").write_text(p.stderr)
    p.check_returncode()
    return json.loads(p.stdout)

def kernel_report(elf,log,kind):
    archive=elf.resolve().parents[2]
    # Version-specific boot validator (H32 adds dirty-RAM proof).
    code="""
import sys,json
from pathlib import Path
sys.path.insert(0,str(Path(sys.argv[1])/"benchmarks"))
from kernel_campaign import run_boot, SCHED_MARKER, IPC_MARKER, validate_boot, validate_ipc, scheduler_samples, ipc_samples
elf,log=Path(sys.argv[2]),Path(sys.argv[3])
if sys.argv[4]=="scheduler":
    data,_=run_boot(elf,32,SCHED_MARKER,lambda d:validate_boot(d,32,True),log)
    print(json.dumps(scheduler_samples(data)))
else:
    data,_=run_boot(elf,32,IPC_MARKER,validate_ipc,log)
    print(json.dumps(ipc_samples(data)))
"""
    return run_json([sys.executable,"-c",code,str(archive),str(elf.resolve()),str(log.resolve()),kind],log)

def measure(root,mode,kind,log):
    if kind=="syscall":
        elf=root/f"{mode}-compute/zig-out/bin/nano-shell.elf"
        raw=run_json([sys.executable,str(ROOT/"baremetal/run.py"),str(elf),"nano-syscall"],log)
        metrics=summarize_syscalls([raw])
        return {f"syscall-{op}-ns":dict(frequency=raw["frequency"],values=metrics[op]["samples"],raw=raw) for op in OPS}
    elf=root/f"{mode}-kernel/zig-out/bin"/("nano-probe.elf" if kind=="scheduler" else "nano-ipc.elf")
    raw=kernel_report(elf,log,kind)
    f=raw["frequency"]
    if kind=="scheduler":
        return {"scheduler-vector-us":dict(frequency=f,values=[t*1e6/f for t in raw["ticks"][3:]],raw=raw)}
    return {f"ipc-{s}-us":dict(frequency=f,values=[t*1e6/f/4 for t in raw["ticks"][s][1:]],raw=raw) for s in ("8","64")}

def main():
    p=argparse.ArgumentParser()
    p.add_argument("--root",type=Path,required=True)
    p.add_argument("--logs",type=Path,required=True)
    p.add_argument("--output",type=Path,required=True)
    p.add_argument("--repeats",type=int,default=4)
    a=p.parse_args()
    a.logs.mkdir(parents=True,exist_ok=True)
    report=dict(schema=1,checkout=subprocess.check_output(["git","rev-parse","HEAD"],text=True).strip(),
      host=dict(machine=platform.machine(),cpu=next((x for x in Path("/proc/cpuinfo").read_text().splitlines() if x.startswith("model name")),"unknown"),
        qemu=subprocess.check_output(["qemu-system-aarch64","--version"],text=True).splitlines()[0]),
      limitations="QEMU TCG wall time; scheduler vector interval is instrumented and excludes entry/exit register operations; maxima are observed not bounds; syscalls and IPC are batch means. No sample removed.",metrics={})
    for kind in ("syscall","ipc","scheduler"):
        by={}
        for i,order in enumerate(orders(a.repeats),1):
            reports={}
            for m in order:
                for metric,v in measure(a.root,m,kind,a.logs/f"{kind}-{i:03d}-{m}.log").items():
                    reports.setdefault(metric,{})[m]=v
            for metric,v in reports.items():
                by.setdefault(metric,[]).append(dict(order=list(order),reports=v))
            print(f"NB OPT ROUND {kind} {i} {','.join(order)}",flush=True)
        for metric,rounds in by.items():
            summary=summarize(rounds,a.repeats)
            if kind!="scheduler":
                summary.pop("tails")
            report["metrics"][metric]=dict(rounds=rounds,**summary)
            for m,v in summary["aggregate"].items():
                bm=summary["boot_maxima"][m]
                print(f"NB OPT {metric} {m} n={len(v['samples'])} median={v['median']:.6f} p95={v['p95']:.6f} p99={v['p99']:.6f} max={v['max']:.6f} boot_max_median={bm['median']:.6f} spread={summary['boot_spread'][m]:.6f}")
                if kind=="scheduler":
                    print(f"NB OPT tails {m} {summary['tails'][m]}")
            for m,v in summary["candidate_over"].items():
                print(f"NB OPT {metric} candidate/{m} ratio={v['median']:.6f} p95={v['p95']:.6f} wins={v['wins']}/{len(rounds)}")
            if any(x>1.5 for x in summary["boot_spread"].values()):
                print(f"WARN {metric} noisy boots; no stable ranking")
        a.output.write_text(json.dumps(report,indent=2,allow_nan=False)+"\n")
    print("NB OPT COMPLETE",flush=True)

if __name__=="__main__":
    main()
