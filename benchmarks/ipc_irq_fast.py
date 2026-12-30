"""A/B: keep the current EL0 context on a timer IRQ when no peer is ready.
The candidate is the production path; the control removes it from its archive,
so every preemption goes through the coordinator as it did before.
"""
import argparse
import json
from pathlib import Path
import os
import platform
import re
import subprocess
import threading
import ipc_phase as phase
from instrument_kernel import patch
from kernel_campaign import run_boot,IPC_MARKER
from ipc_smoke import validate as validate_ipc
from performance import capture,normal_command


FAST='    if (!audit.every_time and slots[1 - id].state != .ready) return proc.checkStack();\n'
PRODUCTION=f'''    preemptions += 1;
    // Nadie más puede correr: volver al mismo contexto, como tras una syscall.
    // En Debug todo pasa por el coordinador, que audita cada vuelta.
{FAST}    yieldToKernel(slot, frame, .ready);'''

def prepare(root,candidate):
    # Both variants retain the production send and receive paths. The old
    # copy-direct candidate is deliberately excluded from this experiment.
    phase.prepare(root,False)
    runtime="src/ipc/runtime.zig"
    patch(root,runtime,"var nb_last_irq: u64 = 0;",'''var nb_last_irq: u64 = 0;
var nb_last_fast: bool = false;
var nb_fast_count: usize = 0;
var nb_yield_count: usize = 0;''')
    patch(root,runtime,"    nb_last_irq = 0;",'''    nb_last_irq = 0;
    nb_last_fast = false;
    nb_fast_count = 0;
    nb_yield_count = 0;''')
    patch(root,runtime,"                    1 => nb_last_irq,",'''                    // Pack the route bit with the timestamp in a single syscall.
                    1 => (nb_last_irq << 1) | @as(u64, @intFromBool(nb_last_fast)),''')
    branch='''    nb_last_fast = false;
    // `preemptions` in this experiment counts timer IRQs; the separate
    // path counters disambiguate actual scheduling from fast returns.
    preemptions += 1;
'''
    if candidate:
        branch+='''    if (!audit.every_time and slots[1 - id].state != .ready) {
        nb_last_fast = true;
        nb_fast_count += 1;
        return proc.checkStack();
    }
'''
    branch+='''    nb_yield_count += 1;
    yieldToKernel(slot, frame, .ready);'''
    patch(root,runtime,PRODUCTION,branch)
    patch(root,runtime,'    uart.write("IPC: restored=");',r'''    if (nb_fast_count + nb_yield_count != preemptions or nb_yield_count == 0) return error.BenchIrqRoute;
    uart.write("NB FAST PATH "); uart.writeDecimal(mode); uart.write(" ");
    uart.writeDecimal(nb_fast_count); uart.write(" "); uart.writeDecimal(nb_yield_count); uart.write("\n");
    uart.write("IPC: restored=");''')
    # The wire timestamp is packed, so validate its decoded value in the guest.
    patch(root,"apps/ipc/main.zig","irq <= observed, 114)","irq / 2 <= observed, 114)")


def prepare_proof(root,corrupt):
    """Production onIrq plus a tally of what the peer was doing at each IRQ. With
    `corrupt`, the first fast return finds the boot stack canary overwritten."""
    runtime="src/ipc/runtime.zig"
    route='''    const nb_peer = @tagName(slots[1 - id].state);
    uart.write("NB IRQ PEER "); uart.write(nb_peer);
    uart.write(if (audit.every_time or slots[1 - id].state == .ready) " yield\\n" else " fast\\n");
'''
    if corrupt: route+="    if (!audit.every_time and slots[1 - id].state != .ready) proc.bootCanary().* = 0;\n"
    patch(root,runtime,PRODUCTION,PRODUCTION.replace(FAST,route+FAST))
    # Keep A running across ticks once B is gone and the shared page revoked.
    anchor='        require(send(2, "closed") == -32, 54);\n'
    patch(root,"apps/ipc/main.zig",anchor,anchor+"        waitTicks();\n")

def check_proof(raw,corrupt):
    seen=re.findall(rb"^NB IRQ PEER (\w+) (\w+)\r?$",raw,re.M)
    if any((peer==b"ready")!=(route==b"yield") for peer,route in seen): raise ValueError("wrong IRQ route")
    fatal=re.findall(rb"^FATAL EXCEPTION: (.*?)\r?$",raw,re.M)
    if corrupt:
        if fatal!=[b"ProcessBootStack"] or [r for _,r in seen].count(b"fast")!=1: raise ValueError("canary not checked at the first fast return")
    else:
        if fatal: raise ValueError("kernel error")
        validate_ipc(raw)
        if set(seen)!={(b"blocked",b"fast"),(b"retired",b"fast"),(b"ready",b"yield")}: raise ValueError("a peer state was never interrupted")
    return {f"{p.decode()}/{r.decode()}":seen.count((p,r)) for p,r in sorted(set(seen))}

def stopped(command):
    """Serial output up to the register line that follows a fatal exception."""
    raw=b""
    with subprocess.Popen(command,stdin=subprocess.DEVNULL,stdout=subprocess.PIPE,stderr=subprocess.STDOUT) as p:
        watchdog=threading.Timer(30,p.kill);watchdog.start()
        try:
            for line in p.stdout:
                raw+=line
                if line.startswith(b"slot=") or IPC_MARKER in line: return raw
            raise RuntimeError("the kernel did not stop")
        finally: watchdog.cancel();p.kill()

def proof(a):
    a.logs.mkdir(parents=True,exist_ok=True)
    for name,corrupt in (("routes",False),("canary",True)):
        command=normal_command(str(getattr(a,name)),32)
        raw=stopped(command) if corrupt else capture(command,IPC_MARKER,30)[0]
        (a.logs/f"proof-{name}.log").write_bytes(raw)
        print("NB IRQ PROOF",name,check_proof(raw,corrupt))

def parse(raw,candidate):
    paths=[tuple(map(int,m)) for m in re.findall(rb"^NB FAST PATH (\d+) (\d+) (\d+)\r?$",raw,re.M)]
    totals=[int(x) for x in re.findall(rb"^IPC: restored=\d+ switches=\d+ blocked=\d+ preemptions=(\d+) revoked=\d+\r?$",raw,re.M)]
    if len(paths)!=2 or len(totals)!=2 or [p[0] for p in paths]!=[0,1] or any(f+y!=n or y==0 for (_,f,y),n in zip(paths,totals)):
        raise ValueError("missing/inconsistent IRQ route proof or no real scheduling")
    if (sum(p[1] for p in paths)>0)!=candidate:
        raise ValueError("unexpected or unexercised fast path")
    encoded=[]
    def decode(match):
        cols=match.group(1).split();value=int(cols[5]);encoded.append(value)
        cols[5]=str(value//2).encode()
        return b"NB PHASE RTT "+b" ".join(cols)
    normalized=re.sub(rb"^NB PHASE RTT ((?:\d+ ){6}\d+)(?=\r?$)",decode,raw,flags=re.M)
    report=phase.parse(normalized)
    if len(encoded)!=len(report["rows"]): raise ValueError("bad route encoding")
    for r,packed in zip(report["rows"],encoded):
        if packed==1 or (not candidate and packed%2): raise ValueError("impossible IRQ route")
        r["irq_route"]="none" if packed==0 else "fast" if packed%2 else "yield"
    report["session_paths"]=[dict(mode=m,fast=f,yielded=y) for m,f,y in paths]
    return report


def summarize(pairs):
    metrics=phase.summarize(pairs)
    for key,m in metrics.items():
        size,requested=key.split("/")
        for variant,d in m["modes"].items():
            rows=[r for p in pairs for r in p["reports"][variant]["rows"] if not r["warmup"] and r["size"]==int(size) and r["requested"]==requested and r["irq_in_window"]]
            for route in ("fast","yield"):
                group=[r for r in rows if r["irq_route"]==route]
                d[route+"_in_window"]=len(group)
                d[route+"_us"]=phase.stats(group)
            if d["fast_in_window"]+d["yield_in_window"]!=d["irq_in_window"]: raise ValueError("unclassified event")
    if not any(d["modes"]["candidate"]["fast_in_window"] for d in metrics.values()):
        print("WARNING: candidate fast path exercised by smoke but not observed inside measured RTT; no latency efficacy claim",flush=True)
    return metrics


def campaign(a):
    a.logs.mkdir(parents=True,exist_ok=True);pairs=[]
    for i in range(a.rounds):
        order=["control","candidate"] if i%2==0 else ["candidate","control"]
        reports={}
        for v in order:
            data,_=run_boot(getattr(a,v),32,IPC_MARKER,validate_ipc,a.logs/f"{i}-{v}.log",timeout=30)
            reports[v]=parse(data,v=="candidate")
        pairs.append(dict(order=order,reports=reports));print("NB FAST ROUND",i+1,",".join(order),flush=True)
    metrics=summarize(pairs)
    report=dict(schema=1,workload="ipc-timer-phase-irq-fast-v2",commit=os.environ.get("GITHUB_SHA","local"),
        platform=dict(machine=platform.machine(),cpu=next((x for x in Path("/proc/cpuinfo").read_text().splitlines() if x.startswith("model name")),"unknown"),qemu=subprocess.check_output(["qemu-system-aarch64","--version"],text=True).splitlines()[0]),
        rounds=pairs,metrics=metrics,limitations="Single vCPU QEMU TCG; both use production copy paths. Candidate is the production path: it returns directly when the peer is not ready. IRQ timestamp/route is most recent observation, not hardware IRQ assertion; elapsed time includes IPC and any scheduling. No samples dropped; no claim of WCET.")
    a.output.write_text(json.dumps(report,indent=2,allow_nan=False)+"\n")
    for k,m in metrics.items():
        print(f"NB FAST {k} median_ratio={m['median_ratio']:.6f} p95_ratio={m['p95_ratio']:.6f}")
        for v,d in m["modes"].items():
            print(f"NB FAST {k} {v} n={len(d['all_us']['samples'])} median={d['all_us']['median']:.3f} p95={d['all_us']['p95']:.3f} max={d['all_us']['max']:.3f} fast={d['fast_in_window']} yield={d['yield_in_window']}")
    for v in ("control","candidate"):
        rows=[s for p in pairs for s in p["reports"][v]["session_paths"]]
        print(f"NB FAST SESSION {v} fast={sum(s['fast'] for s in rows)} yield={sum(s['yielded'] for s in rows)}")

if __name__=="__main__":
    p=argparse.ArgumentParser();sub=p.add_subparsers(dest="action",required=True)
    t=sub.add_parser("prepare");t.add_argument("archive",type=Path);t.add_argument("--candidate",action="store_true")
    t=sub.add_parser("prepare-proof");t.add_argument("archive",type=Path);t.add_argument("--corrupt",action="store_true")
    t=sub.add_parser("proof")
    for n in ("routes","canary","logs"):t.add_argument("--"+n,type=Path,required=True)
    c=sub.add_parser("campaign")
    for n in ("control","candidate","logs","output"):c.add_argument("--"+n,type=Path,required=True)
    c.add_argument("--rounds",type=int,default=8)
    a=p.parse_args()
    if a.action=="prepare":prepare(a.archive,a.candidate)
    elif a.action=="prepare-proof":prepare_proof(a.archive,a.corrupt)
    elif a.action=="proof":proof(a)
    elif a.rounds<4 or a.rounds%2:p.error("rounds must be even and >=4")
    else:campaign(a)
