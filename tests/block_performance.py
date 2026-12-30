"""A/B VirtIO Block: datos y oráculo de persistencia, espera libre y 20 IOPS."""
import argparse
import json
from pathlib import Path
import re
import subprocess
import tempfile

from check_elf import check
from make_fat16 import make, saved_note
from performance import capture
from persistent_smoke import command, session, NEW_NOTE, NO_KICK

REQUEST=rb"BLOCK REQUEST seq=(\d+) kind=(\d+) lba=(\d+) probes=(\d+) waits=(\d+) irq=(\d+) ticks=(\d+)\r?\n"
COUNTS=rb"BLOCK IRQ total=(\d+) used=(\d+) config=(\d+) empty=(\d+)\r?\n"
DEADLINE=rb"BLOCK DEADLINE elapsed=(\d+) limit=(\d+) irq=1 ctl=0\r?\n"


def parse(serial,backend):
    hz=int(re.search(rb"TIMER: frequency=(\d+) Hz",serial)[1])
    assert hz>0
    assert b"BLOCK: backend="+backend.encode() in serial
    rows=[]
    for match in re.finditer(REQUEST,serial):
        seq,kind,lba,probes,waits,irqs,ticks=map(int,match.groups())
        assert seq==len(rows)+1 and kind in (0,1,4) and probes>=1 and ticks>0
        if backend=="irq":assert probes==waits+1
        else:assert waits==irqs==0
        rows.append({"seq":seq,"kind":kind,"lba":lba,"probes":probes,"waits":waits,"irq":irqs,
                     "ticks":ticks,"guest_ms":ticks*1000/hz})
    restored=re.search(rb"PERSIST: restored=(\d+) reads=(\d+) writes=(\d+) flushes=(\d+)",serial)
    free,reads,writes,flushes=map(int,restored.groups())
    initial=int(re.search(rb"PERSIST: initial=(\d+)",serial)[1])
    private=re.search(rb"APPS: contexts=4 private_pages=(\d+) mailbox=\d+ free=(\d+)",serial)
    assert free==initial and int(private[1])==9 and initial-int(private[2])==19
    assert len(rows)==reads+writes+flushes
    assert [sum(r["kind"]==k for r in rows) for k in (0,1,4)]==[reads,writes,flushes]
    irq=None
    if backend=="irq":
        irq=dict(zip(("total","used","config","empty"),map(int,re.search(COUNTS,serial).groups())))
        assert irq["used"]>0 and irq["config"]==0 and irq["total"]>=irq["used"]
    return {"frequency":hz,"requests":rows,"reads":reads,"writes":writes,"flushes":flushes,
            "free_restored":free,"dynamic_pages":19,"irq":irq}


def run(kernel,memory,backend,iops):
    with tempfile.TemporaryDirectory(prefix="nano-block-") as tmp:
        image=Path(tmp)/"disk.img";make(image);before=image.read_bytes()
        desired=saved_note(before,NEW_NOTE)
        runs=[]
        for phase in ("write","reboot"):
            observed=session(kernel,memory,image,phase,iops=iops,measure=True)
            data=parse(observed.pop("serial"),backend)
            assert image.read_bytes()==desired
            assert (data["reads"],data["writes"],data["flushes"])==((9,6,2) if phase=="write" else (5,0,0))
            runs.append({"phase":phase,**data,**observed})
        return {"sessions":runs}


def compare(a,b,iops):
    for x,y in zip(a["sessions"],b["sessions"]):
        assert x["phase"]==y["phase"]
        # Exactamente la misma secuencia observable de operaciones.
        assert [(r["kind"],r["lba"]) for r in x["requests"]]==[(r["kind"],r["lba"]) for r in y["requests"]]
        assert x["captures"]==y["captures"]
        if iops:
            assert sum(r["waits"] for r in y["requests"])>0
            assert sum(r["probes"] for r in y["requests"])<sum(r["probes"] for r in x["requests"])


def timeout_probe(kernel,memory):
    with tempfile.TemporaryDirectory(prefix="nano-block-timeout-") as tmp:
        image=Path(tmp)/"disk.img";make(image);before=image.read_bytes()
        data,host_ms=capture(command(kernel,memory,image,True)+NO_KICK,b"NANO_BLOCK_TIMEOUT_OK",timeout=12)
        hz=int(re.search(rb"TIMER: frequency=(\d+) Hz",data)[1])
        m=re.search(DEADLINE,data);assert m
        elapsed,limit=map(int,m.groups())
        assert elapsed>=limit==3*hz
        assert b"BLOCK: request failed kind=0 reason=BlockTimeout" in data
        assert b"BLOCK TIMEOUT retained=1 retry=denied copied=0" in data
        initial=re.search(rb"PERSIST: initial=(\d+) ro=1",data)
        restored=re.search(rb"BLOCK TIMEOUT reset=ok restored=(\d+)",data)
        assert initial and restored and initial[1]==restored[1]
        assert b"APPS: contexts=" not in data and image.read_bytes()==before
        return {"frequency":hz,"elapsed_ms":elapsed*1000/hz,"limit_ms":limit*1000/hz,
                "host_ms":host_ms,"free_restored":int(restored[1]),"irq":1,"ctl":0}


def main():
    p=argparse.ArgumentParser(description=__doc__)
    p.add_argument("--poll",required=True);p.add_argument("--irq",required=True);p.add_argument("--timeout",required=True)
    p.add_argument("--memory",type=int,nargs="+",default=[8,32,64]);p.add_argument("--label",default="ReleaseSmall")
    a=p.parse_args()
    for kernel in (a.poll,a.irq,a.timeout):check(Path(kernel).read_bytes())
    print("BLOCK BENCH ENV",a.label,subprocess.check_output(["qemu-system-aarch64","--version"],text=True).splitlines()[0],flush=True)
    for i,memory in enumerate(a.memory):
        for j,iops in enumerate((0,20)):
            order=(("poll",a.poll),("irq",a.irq))
            if (i+j)%2:order=order[::-1]
            data={}
            for backend,kernel in order:
                res=run(kernel,memory,backend,iops);data[backend]=res
                print("BLOCK BENCH",a.label,memory,iops,backend,json.dumps(res,separators=(",",":")),flush=True)
            compare(data["poll"],data["irq"],iops)
    print("BLOCK TIMEOUT BENCH",a.label,min(a.memory),json.dumps(timeout_probe(a.timeout,min(a.memory)),separators=(",",":")),flush=True)
    print("BLOCK BENCH OK",a.label,flush=True)


if __name__=="__main__":main()
