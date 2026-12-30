"""Freeze a reproducible regression policy from independent known-good commits.
No report is automatically blessed; the reviewed policy must be checked in.
All normalized metrics are lower-is-better (time, resource use, or deterministic work).
"""
import argparse
import hashlib
import json
import math
from pathlib import Path
import re
import statistics
import sys
from nanobench import distribution, revision

MIN_TRAIN=8
MIN_HOLDOUT=2
SHA=re.compile(r"[0-9a-f]{40}")
STATS=("median","p95","p99","max")
FLOORS={"tcg":0.15,"kvm":0.05,"native":0.05,"ia32-icount":0.0}

def identity(r):
    if r.get("schema")!=1 or not SHA.fullmatch(r.get("commit","")):
        raise ValueError("invalid normalized commit or schema")
    for k in ("system","platform"):
        if not isinstance(r.get(k),str) or not r[k]: raise ValueError("missing "+k)
    return r["system"],r["platform"]

def holdout_rejects(profile,stat,exceeded):
    """Match evaluate(): p99/max only warn. On shared TCG hosts isolated spikes hit
    4-10% of boots, so a p95 excess must repeat in every holdout commit to reject."""
    if stat=="median": return any(exceeded)
    if stat=="p95": return all(exceeded) if profile=="tcg" else any(exceeded)
    return False

def metric(m):
    if type(m.get("deterministic")) is not bool or not isinstance(m.get("unit"),str) or not m["unit"]:
        raise ValueError("missing unit/type")
    d=distribution(m["samples"])
    for k in STATS:
        if type(m.get(k)) not in (int,float) or not math.isclose(m[k],d[k],rel_tol=1e-10,abs_tol=1e-12):
            raise ValueError("statistics do not match samples")
    return m["unit"],m["deterministic"],revision(m)

def policy_filename(system,platform):
    return hashlib.sha256(json.dumps([system,platform],ensure_ascii=False,separators=(",",":")).encode()).hexdigest()+".json"

def calibrate(train,holdout,profile):
    if profile not in FLOORS or len(train)<MIN_TRAIN or len(holdout)<MIN_HOLDOUT:
        raise ValueError("require >=8 calibration and >=2 independent holdout commits")
    all_r=train+holdout
    id0=identity(train[0])
    if len({r["commit"] for r in all_r})!=len(all_r) or any(identity(r)!=id0 for r in all_r):
        raise ValueError("duplicate commit or mixed platform/system")
    keys=set(train[0]["metrics"])
    if not keys or any(set(r["metrics"])!=keys for r in all_r):
        raise ValueError("metric sets differ or empty")
    thresholds={};holdout_findings=[]
    for name in sorted(keys):
        ms=[r["metrics"][name] for r in train]
        hs=[r["metrics"][name] for r in holdout]
        meta=metric(ms[0])
        if any(metric(m)!=meta for m in ms+hs): raise ValueError("metric incompatible: "+name)
        if meta[1]:
            if len({m["max"] for m in ms+hs})!=1: raise ValueError("deterministic budget changed: "+name)
            stats={"max":{"center":ms[0]["max"],"upper":ms[0]["max"],"mad":0}}
        else:
            stats={}
            for key in STATS:
                values=[m[key] for m in ms]
                center=statistics.median(values)
                mad=statistics.median(abs(x-center) for x in values)
                upper=max(max(values),center+max(center*FLOORS[profile],6*1.4826*mad))
                if not math.isfinite(upper): raise ValueError("threshold overflow")
                exceeded=[m[key]>upper for m in hs]
                if holdout_rejects(profile,key,exceeded):
                    raise ValueError("holdout exceeds provisional threshold: "+name+"/"+key)
                holdout_findings+=[dict(commit=r["commit"],metric=name,stat=key,value=m[key],upper=upper)
                                   for r,m,over in zip(holdout,hs,exceeded) if over]
                stats[key]=dict(center=center,mad=mad,upper=upper)
        thresholds[name]=dict(unit=meta[0],deterministic=meta[1],revision=meta[2],stats=stats)
    return dict(schema=1,system=id0[0],platform=id0[1],profile=profile,approved=False,training_commits=[r["commit"] for r in train],
        holdout_commits=[r["commit"] for r in holdout],holdout_findings=holdout_findings,metrics=thresholds,
        method="max(training observed maximum, median + max(profile floor, 6 x 1.4826 x MAD)); holdout validates but does not fit thresholds. Observed bounds, not WCET guarantees.")

def evaluate(policy,report):
    if policy.get("schema")!=1 or policy.get("approved") is not True:
        raise ValueError("policy is not approved")
    if (policy["system"],policy["platform"])!=identity(report): raise ValueError("policy/report platform mismatch")
    commits=policy["training_commits"]+policy["holdout_commits"]
    if len(policy["training_commits"])<MIN_TRAIN or len(policy["holdout_commits"])<MIN_HOLDOUT or len(set(commits))!=len(commits) or any(not SHA.fullmatch(c) for c in commits):
        raise ValueError("invalid policy provenance")
    if policy["profile"] not in FLOORS: raise ValueError("invalid profile")
    findings=[]
    if set(policy["metrics"])!=set(report["metrics"]): raise ValueError("metric set mismatch")
    for name,p in policy["metrics"].items():
        m=report["metrics"][name]
        if metric(m)!=(p["unit"],p["deterministic"],revision(p)): raise ValueError("incompatible metric")
        expected={"max"} if p["deterministic"] else set(STATS)
        if set(p["stats"])!=expected: raise ValueError("invalid policy stats")
        for stat,threshold in p["stats"].items():
            upper=threshold["upper"]
            if type(upper) not in (int,float) or not math.isfinite(upper) or upper<0: raise ValueError("invalid threshold")
            if m[stat]>upper:
                # Single tail exceedances are meaningful warnings, not silent passes.
                level="FAIL" if p["deterministic"] or (policy["profile"] in ("kvm","native","ia32-icount") and stat in ("median","p95")) else "WARN"
                findings.append(dict(level=level,metric=name,stat=stat,value=m[stat],upper=upper))
    return findings

def read(path): return json.loads(Path(path).read_text())

def main():
    p=argparse.ArgumentParser()
    sub=p.add_subparsers(dest="action",required=True)
    t=sub.add_parser("calibrate")
    t.add_argument("--train",nargs="+",required=True)
    t.add_argument("--holdout",nargs="+",required=True)
    t.add_argument("--profile",choices=FLOORS,required=True)
    t.add_argument("--out",type=Path,required=True)
    e=sub.add_parser("check")
    e.add_argument("--report",type=Path,required=True)
    e.add_argument("--directory",type=Path,default=Path(__file__).parent/"policies")
    a=p.parse_args()
    if a.action=="calibrate":
        result=calibrate([read(p) for p in a.train],[read(p) for p in a.holdout],a.profile)
        a.out.mkdir(parents=True,exist_ok=True)
        path=a.out/policy_filename(result["system"],result["platform"])
        # Never overwrite an existing frozen candidate.
        with path.open("x") as f: json.dump(result,f,indent=2,allow_nan=False); f.write("\n")
        print("UNAPPROVED candidate:",path)
        return 0
    report=read(a.report)
    path=a.directory/policy_filename(*identity(report))
    if not path.is_file():
        print("UNCALIBRATED: no exact-platform approved policy; existing provisional checks remain in force")
        return 0
    policy=read(path)
    findings=evaluate(policy,report)
    for f in findings: print(f["level"],f["metric"],f["stat"],f["value"],">",f["upper"])
    print("Frozen policy:",path.name,"findings:",len(findings))
    return int(any(f["level"]=="FAIL" for f in findings))
if __name__=="__main__": sys.exit(main())
