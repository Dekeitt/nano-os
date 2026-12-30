"""NanoBench v1: normalize validated NanoOS logs and compare compatible runs."""
import argparse
import json
import math
import statistics
import sys
from pathlib import Path

def distribution(samples):
    if not isinstance(samples, list) or not samples or any(type(x) not in (int,float) or not math.isfinite(x) or x < 0 for x in samples):
        raise ValueError("invalid samples")
    s = sorted(samples)
    return dict(samples=samples, median=statistics.median(s),
                p95=s[math.ceil(.95*len(s))-1], p99=s[math.ceil(.99*len(s))-1], max=s[-1])

def parse(log):
    rows = {}
    def add(key, samples, unit, deterministic=False):
        if key in rows:
            raise ValueError("duplicate metric: "+key)
        rows[key] = dict(unit=unit, deterministic=deterministic, **distribution(samples))
    for line in log.splitlines():
        if line.startswith("PERF BOOT "):
            _,_,mem,profile,raw = line.split(" ",4)
            add(f"boot/{mem}/{profile}",json.loads(raw)["samples"],"ms")
        elif line.startswith("PERF RESULT "):
            _,_,mode,raw = line.split(" ",3)
            data=json.loads(raw)
            for cache in ("cached","uncached"):
                for metric in ("mount_us","read_700b_us"):
                    add(f"fat/{mode}/{cache}/{metric}",data[cache][metric]["samples"],"us")
                for metric in ("mount_sectors","read_sectors"):
                    add(f"fat/{mode}/{cache}/{metric}",[data[cache][metric]],"sectors",True)
        elif line.startswith("INPUT BENCH ") and not line.startswith("INPUT BENCH ENV"):
            _,_,mode,mem,backend,raw=line.split(" ",5)
            for device,metrics in json.loads(raw)["metrics"].items():
                for metric,values in metrics.items():
                    if values is not None:
                        add(f"input/{mode}/{mem}/{backend}/{device}/{metric}",values["samples"],"ms")
        elif line.startswith("GPU BENCH ") and not line.startswith(("GPU BENCH ENV","GPU BENCH OK")):
            _,_,mode,mem,backend,raw=line.split(" ",5)
            groups={}
            for frame in json.loads(raw)["samples"]:
                for metric,unit in (("bytes","bytes"),("fill_pixels","pixels"),("raster_ms","ms"),("transfer_ms","ms"),("host_pixels_ms","ms")):
                    if metric in frame:
                        groups.setdefault((frame["workload"],metric,unit),[]).append(frame[metric])
            for (workload,metric,unit),values in groups.items():
                add(f"gpu/{mode}/{mem}/{backend}/{workload}/{metric}",values,unit,unit!="ms")
    return rows

def revision(metric):
    """What the samples of a metric mean. Reports without the field are revision 1."""
    r=metric.get("revision",1)
    if type(r) is not int or r<1: raise ValueError("invalid metric revision")
    return r

def compare(base, current):
    if base["schema"]!=current["schema"] or base["platform"]!=current["platform"] or base["system"]!=current["system"]:
        raise ValueError("incompatible reports")
    findings=[]
    for key,old in base["metrics"].items():
        new=current["metrics"].get(key)
        if new is None or any(old[k]!=new[k] for k in ("unit","deterministic")):
            findings.append(("FAIL",key,"missing/incompatible"))
            continue
        if revision(new)!=revision(old):
            # Not an improvement nor a regression: the benchmark itself changed.
            findings.append(("WARN",key,f"benchmark revision {revision(old)} -> {revision(new)}: not compared"))
            continue
        if new["deterministic"]:
            if new["max"]>old["max"] or new["median"]>old["median"]:
                findings.append(("FAIL",key,"work increased"))
        elif new["median"]>old["median"]*1.25 and new["p95"]>old["p95"]*1.25:
            findings.append(("WARN",key,"median and p95 increased >25%"))
    return findings

def main():
    p=argparse.ArgumentParser()
    p.add_argument("--log",type=Path,required=True)
    p.add_argument("--output",type=Path,required=True)
    p.add_argument("--platform",required=True)
    p.add_argument("--commit",required=True)
    p.add_argument("--baseline",type=Path)
    a=p.parse_args()
    metrics=parse(a.log.read_text())
    for mode in ("ReleaseSmall","ReleaseFast"):
        for cache,mount,read in (("cached",4,2),("uncached",14,6)):
            for metric,expected in (("mount_sectors",mount),("read_sectors",read)):
                key=f"fat/{mode}/{cache}/{metric}"
                if metrics[key]["max"]!=expected:
                    raise ValueError("FAT budget: "+key)
    for prefix in ("boot/","input/","gpu/"):
        if not any(k.startswith(prefix) for k in metrics):
            raise ValueError("missing "+prefix)
    report=dict(schema=1,system="NanoOS",platform=a.platform,commit=a.commit,metrics=metrics)
    a.output.write_text(json.dumps(report,indent=2,allow_nan=False)+"\n")
    findings=[]
    if a.baseline:
        base=json.loads(a.baseline.read_text())
        if base["platform"] != report["platform"]:
            print("WARN: baseline platform differs; timing comparison skipped")
            # Deterministic work remains comparable for identical workload keys.
            base=dict(base,platform=report["platform"],metrics={k:v for k,v in base["metrics"].items() if v["deterministic"]})
        findings=compare(base,report)
    print(f"NanoBench: {len(metrics)} metrics; baseline: {bool(a.baseline)}")
    for row in findings:
        print(*row)
    return int(any(row[0]=="FAIL" for row in findings))

if __name__=="__main__":
    sys.exit(main())
