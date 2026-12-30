"""Validated scheduler, IPC, footprint and idle campaigns; QEMU TCG only."""
import argparse
import json
import os
from pathlib import Path
import platform
import re
import select
import subprocess
import sys
import time
from nanobench import compare, distribution
sys.path.insert(0,str(Path(__file__).resolve().parents[1]/"tests"))
from performance import capture, normal_command
from boot_smoke import validate as validate_boot
from ipc_smoke import validate as validate_ipc

SCHED_MARKER=b"NANO_TIMER_OK"
IPC_MARKER=b"NANO_IPC_TIMER_OK"
IDLE_MARKER=b"NANO_IDLE_READY"
MIB=(2,4,6,8,16,32)

def one(text,pattern):
    rows=re.findall(pattern,text,re.M)
    if len(rows)!=1: raise ValueError(f"expected exactly one {pattern!r}")
    return rows[0]

def scheduler_samples(data):
    freq=int(one(data,rb"^NB SWITCH FREQ (\d+)\r?$"))
    count=int(one(data,rb"^SCHED: switches=(\d+) quanta_a=\d+ quanta_b=\d+ count_a=\d+ count_b=\d+ restored=\d+\r?$"))
    rows=[tuple(map(int,m)) for m in re.findall(rb"^NB SWITCH (\d+) (\d+)\r?$",data,re.M)]
    if not freq or count<30 or count>64 or count%3 or [i for i,t in rows]!=list(range(count)) or any(t<=0 for i,t in rows):
        raise ValueError("invalid scheduler measurements")
    return dict(frequency=freq,ticks=[t for _,t in rows],warmup=3)

def ipc_revision(data):
    """Revision printed by the guest; images built before 2026-12-31 print none."""
    rows=re.findall(rb"^NB IPC REV (\d+)\r?$",data,re.M)
    if len(rows)>1 or rows and int(rows[0])<2: raise ValueError("invalid IPC revision")
    return int(rows[0]) if rows else 1

def ipc_samples(data):
    freq=int(one(data,rb"^NB IPC FREQ (\d+)\r?$"))
    rows=[tuple(map(int,m)) for m in re.findall(rb"^NB IPC (\d+) (\d+) (\d+) (\d+)\r?$",data,re.M)]
    expected=[(size,batch) for size in (8,64) for batch in range(11)]
    if not freq or [(size,batch) for size,batch,_,_ in rows]!=expected or any(t<=0 or n!=4 for _,_,t,n in rows):
        raise ValueError("invalid IPC measurements")
    return dict(frequency=freq,revision=ipc_revision(data),roundtrips_per_batch=4,warmup=1,
                ticks={str(size):[t for s,_,t,_ in rows if s==size] for size in (8,64)})

def boot_counts(data,memory):
    total,reserved,free=map(int,one(data,rb"^PMM: total=(\d+) reserved=(\d+) free=(\d+) bitmap=\d+ capacity=\d+\r?$"))
    tables,remaining=map(int,one(data,rb"^MMU: root=0x[0-9a-f]+ tables=(\d+) pages=\d+ blocks=\d+ scratch=0 free=(\d+)\r?$"))
    if total!=memory*256 or reserved+free!=total or free-tables!=remaining:
        raise ValueError("footprint accounting")
    return dict(total_pages=total,reserved_pages=reserved,table_pages=tables,free_pages_after_mmu=remaining)

def elf_sizes(path):
    import struct
    raw=Path(path).read_bytes()
    if raw[:7]!=b"\x7fELF\x02\x01\x01" or len(raw)<64: raise ValueError("not ELF64")
    header=struct.unpack_from("<16sHHIQQQIHHHHHH",raw)
    phoff,phsize,phnum=header[5],header[9],header[10]
    if phsize!=56 or phoff+phsize*phnum>len(raw): raise ValueError("invalid ELF header")
    loads=[]
    for i in range(phnum):
        typ,flags,off,va,pa,fs,ms,align=struct.unpack_from("<IIQQQQQQ",raw,phoff+i*phsize)
        if typ==1 and ms:
            if fs>ms or off+fs>len(raw): raise ValueError("invalid PT_LOAD")
            loads.append((fs,ms))
    if not loads: raise ValueError("no load segments")
    return dict(file_bytes=len(raw),pt_load_file_bytes=sum(x[0] for x in loads),pt_load_memory_bytes=sum(x[1] for x in loads))

def process_cpu_ticks(pid):
    tail=Path(f"/proc/{pid}/stat").read_text().rsplit(")",1)[1].split()
    return int(tail[11])+int(tail[12])

def idle_sample(elf,logs,index,accel="tcg"):
    cmd=normal_command(str(elf),32)
    if accel=="kvm":
        from hardware_arm64 import kvm_command
        cmd=kvm_command(cmd)
    p=subprocess.Popen([cmd[0],"-accel",accel,*cmd[1:]],stdin=subprocess.DEVNULL,stdout=subprocess.PIPE,stderr=subprocess.STDOUT,bufsize=0)
    data=bytearray()
    try:
        deadline=time.monotonic()+10
        while IDLE_MARKER not in data:
            if time.monotonic()>deadline or len(data)>65536: raise RuntimeError("idle boot timeout")
            if select.select([p.stdout],[],[],.1)[0]:
                chunk=os.read(p.stdout.fileno(),4096)
                if not chunk: raise RuntimeError("idle guest exited")
                data.extend(chunk)
        validate_boot(bytes(data),32,False)
        time.sleep(.25)
        start_ticks=process_cpu_ticks(p.pid)
        start=time.monotonic_ns()
        time.sleep(2)
        elapsed=time.monotonic_ns()-start
        ticks=process_cpu_ticks(p.pid)-start_ticks
        if p.poll() is not None or ticks<0: raise RuntimeError("idle guest exited")
        while select.select([p.stdout],[],[],0)[0]:
            chunk=os.read(p.stdout.fileno(),4096)
            if not chunk: raise RuntimeError("idle guest exited")
            data.extend(chunk)
            if len(data)>65536: raise RuntimeError("idle serial overflow")
        if b"BOOT ERROR" in data or b"FATAL EXCEPTION" in data or b"IRQ inesperada" in data: raise RuntimeError("idle guest fault")
        hz=os.sysconf("SC_CLK_TCK")
        return dict(cpu_ticks=ticks,host_tick_hz=hz,elapsed_ns=elapsed,core_percent=100*ticks*1e9/hz/elapsed)
    finally:
        p.terminate()
        try: p.wait(timeout=3)
        except subprocess.TimeoutExpired: p.kill();p.wait()
        (logs/f"idle-{index}.log").write_bytes(data)

def run_boot(elf,memory,marker,validator,logfile,timeout=15,accel="tcg"):
    try:
        cmd=normal_command(str(elf),memory)
        if accel=="kvm":
            from hardware_arm64 import kvm_command
            cmd=kvm_command(cmd)
        data,ms=capture(cmd,marker,timeout,accel=accel)
        logfile.write_bytes(data)
        validator(data)
        return data,ms
    except (RuntimeError,ValueError,AssertionError) as error:
        with logfile.open("ab") as f: f.write(("\nERROR: "+str(error)+"\n").encode())
        raise

def main():
    p=argparse.ArgumentParser()
    for flag in ("probe","ipc-bench","normal","ipc"): p.add_argument("--"+flag,required=True,type=Path)
    p.add_argument("--output",required=True,type=Path)
    p.add_argument("--logs",required=True,type=Path)
    p.add_argument("--baseline",type=Path)
    p.add_argument("--kvm",action="store_true")
    a=p.parse_args()
    accel="kvm" if a.kvm else "tcg"
    if a.kvm:
        from hardware_arm64 import host_identity
        hardware=host_identity()
    a.logs.mkdir(parents=True,exist_ok=True)
    metrics={}
    def add(key,values,unit,deterministic=False,**identity):
        metrics[key]=dict(unit=unit,deterministic=deterministic,**identity,**distribution(values))
    raw={"scheduler":[],"ipc":[],"footprint":{},"idle":[]}
    for i in range(5):
        d,_=run_boot(a.probe,32,SCHED_MARKER,lambda data: validate_boot(data,32,True),a.logs/f"scheduler-{i}.log",accel=accel)
        raw["scheduler"].append(scheduler_samples(d))
        d,_=run_boot(a.ipc_bench,32,IPC_MARKER,validate_ipc,a.logs/f"ipc-bench-{i}.log",accel=accel)
        raw["ipc"].append(ipc_samples(d))
    freqs={row["frequency"] for row in raw["scheduler"]+raw["ipc"]}
    if len(freqs)!=1: raise ValueError("guest frequency mismatch")
    add("scheduler/vector-window",[t*1e6/r["frequency"] for r in raw["scheduler"] for t in r["ticks"][3:]],"us")
    revisions={r["revision"] for r in raw["ipc"]}
    if len(revisions)!=1: raise ValueError("mixed IPC benchmark revisions")
    # Revision 2 only changed what the 64 B series times.
    for size,identity in (("8",{}),("64",dict(revision=revisions.pop()))):
        add("ipc/roundtrip-"+size,[t*1e6/r["frequency"]/4 for r in raw["ipc"] for t in r["ticks"][size][1:]],"us",**identity)
    for profile,elf,marker in (("normal",a.normal,IDLE_MARKER),("ipc",a.ipc,IPC_MARKER)):
        runs=[]
        sizes=elf_sizes(elf)
        for key,value in sizes.items(): add(f"footprint/{profile}/{key}",[value],"bytes")
        for memory in MIB:
            trials=[]
            for i in range(2):
                try:
                    validator=(lambda data: validate_boot(data,memory,False)) if profile=="normal" else validate_ipc
                    d,ms=run_boot(elf,memory,marker,validator,a.logs/f"ram-{profile}-{memory}-{i}.log",timeout=8,accel=accel)
                    trials.append(dict(status="passed",elapsed_ms=ms,**boot_counts(d,memory)))
                except (RuntimeError,ValueError,AssertionError) as error:
                    trials.append(dict(status="failed",reason=str(error)[-512:]))
            runs.append(dict(memory_mib=memory,trials=trials))
        passed=[r["memory_mib"] for r in runs if all(t["status"]=="passed" for t in r["trials"])]
        if 32 not in passed or (profile=="normal" and 8 not in passed):
            raise ValueError(f"known baseline RAM profile failed: {profile}")
        minimum=min(passed)
        add(f"footprint/{profile}/minimum_tested_ram",[minimum],"MiB",True)
        add(f"footprint/{profile}/reserved_pages_32m",[r["reserved_pages"] for r in runs[-1]["trials"]],"pages",True)
        raw["footprint"][profile]=dict(sizes=sizes,runs=runs,minimum_tested_ram_mib=minimum)
    for i in range(5): raw["idle"].append(idle_sample(a.normal,a.logs,i,accel))
    add("idle/host_cpu",[r["core_percent"] for r in raw["idle"]],"percent of one host core")
    host=dict(machine=platform.machine(),
              cpu=next((x for x in Path("/proc/cpuinfo").read_text().splitlines() if x.startswith("model name")),"unknown"),
              qemu=subprocess.check_output(["qemu-system-aarch64","--version"],text=True).splitlines()[0])
    report=dict(schema=1,system="NanoOS-kernel-campaign-v1",platform=json.dumps(host,sort_keys=True)+"/virt-8.2 cortex-a53 TCG Zig 0.15.2 ReleaseSmall",
                commit=os.environ.get("GITHUB_SHA") or subprocess.check_output(["git","rev-parse","HEAD"],text=True).strip(),
                metrics=metrics,raw=raw,limitations="instrumented vector interval excludes initial and final GPR operations/ERET; scheduler probe checks included; IPC batch average includes branch switches and validation; ipc/roundtrip-64 revision 1 tails also include the exit of the peer; idle CPU is host QEMU process duty, not guest energy")
    if a.kvm:
        report.update(system="NanoOS-ARM64-KVM-kernel-v1",platform=json.dumps(hardware,sort_keys=True),limitations=report["limitations"]+"; physical ARM64 via KVM, virtual devices; not direct board boot or real-time certification")
    a.output.write_text(json.dumps(report,indent=2,allow_nan=False)+"\n")
    for key,m in metrics.items(): print(f"NB KERNEL {key} median={m['median']:.6f} p95={m['p95']:.6f} {m['unit']}",flush=True)
    for profile,r in raw["footprint"].items(): print("RAM",profile,[(rr["memory_mib"],[t["status"] for t in rr["trials"]]) for rr in r["runs"]],flush=True)
    if a.baseline:
        base=json.loads(a.baseline.read_text())
        if base["platform"]!=report["platform"]:
            print("WARN: platform changed; only deterministic metrics compared")
            base=dict(base,platform=report["platform"],metrics={k:v for k,v in base["metrics"].items() if v["deterministic"]})
        findings=compare(base,report)
        for finding in findings: print(*finding)
        if any(f[0]=="FAIL" for f in findings): raise SystemExit(1)

if __name__=="__main__":
    main()
