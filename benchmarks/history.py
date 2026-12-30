"""Generate an offline history from checked-in summaries and verified CI reports."""
import argparse
import html
import json
import math
import os
from pathlib import Path
import re
import subprocess
import tempfile
from nanobench import label, revision

WORKFLOWS={
    "nanobench-compute.yml":("nanobench-compute",(("compute-regression.json","NanoOS-compute-trends-v1"),)),
    "nanobench-kernel.yml":("nanobench-kernel",(("kernel-campaign.json","NanoOS-kernel-campaign-v1"),)),
    "nanobench-freertos.yml":None,"nanobench-zephyr.yml":None,"nanobench-threadx.yml":None,
    "nanobench-x86.yml":None,"nanobench-baremetal-os.yml":None,"nanobench-ipc-ab.yml":None,
    "nanobench-ia32.yml":("nanobench-ia32", (("ia32-trends/icount.json","NanoBench-IA32-icount-v1"),("ia32-trends/wall.json","NanoBench-IA32-wall-v1"))),
    "nanobench-menuet64.yml":None,
    "nanobench-rtos-latency.yml":("nanobench-rtos-latency", (("rtos-latency-trend-idle.json","NanoBench-RTOS-latency-idle-v2"),("rtos-latency-trend-cpu.json","NanoBench-RTOS-latency-cpu-v2"))),
    "nanobench-ipc-phase.yml":None,"nanobench-ipc-irq-fast.yml":None,"nanobench-calibration.yml":None,
}
REPO_PATTERN=re.compile(r"[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+")
SHA_PATTERN=re.compile(r"[0-9a-f]{40}")

def number(v):
    if type(v) not in (int,float) or not math.isfinite(v) or v<0: raise ValueError("invalid metric")
    return v

def identity(run,sha):
    if type(run) is not int or run<=0 or not isinstance(sha,str) or not SHA_PATTERN.fullmatch(sha):
        raise ValueError("invalid run/commit identity")

# Every archived 64-byte IPC campaign up to 30-12-2026 used workload r1.
R1_NOTE="64 B IPC here is workload r1: the last sample of each boot includes the peer exit. Not comparable with r2."

def archive(path):
    d=json.loads(path.read_text())
    run=d.get("run_id",d.get("run"));sha=d.get("head_sha",d.get("commit"))
    identity(run,sha)
    metrics=[]
    def add(name,value,unit):
        metrics.append(dict(name=name,value=number(value),unit=unit))
    for key in ("median_paired_time_ratios","paired_median_time_ratio","matrix_median_paired_ratios"):
        if key in d:
            for name,value in d[key].items(): add(name+" vs "+d.get("reference","reference in report"),value,"time ratio")
    for key in ("ratio","median_paired_ratio"):
        if key in d: add(key,d[key],"time ratio")
    for key in ("scheduler","ipc_roundtrip_8","ipc_roundtrip_64"):
        if key in d:
            for k,v in d[key].items(): add(key+" "+k,v,"us")
    for profile in ("normal","ipc"):
        for key,value in d.get("footprint",{}).get(profile,{}).items(): add(profile+" "+key,value,"MiB" if key.endswith("mib") else "pages" if "pages" in key else "bytes")
    if "idle" in d:
        for key in ("host_cpu_core_percent_median","p95"): add("idle "+key,d["idle"][key],"percent of one host core")
    if "unit" in d:
        for name,stats in d.get("metrics",{}).items():
            for key in ("median","p95"): add(name+" "+key,stats[key],d["unit"])
        for name in ("wall","icount"):
            if name in d:
                for key in ("median","p95"): add(name+" "+key,d[name][key],d["unit"])
    for size,variants in d.get("ipc_ab",{}).items():
        for variant,stats in variants.items():
            for key in ("median","p95"): add(f"IPC {size} {variant} {key}",stats[key],"us")
    for profile,systems in d.get("rtos_latency",{}).items():
        for system,measures in systems.items():
            for name,stats in measures.items():
                if name=="periods_above_150ms": add(f"{profile}/{system}/{name}",stats,"events"); continue
                for stat in ("median","p95","p99","max"): add(f"{profile}/{system}/{name}/{stat}",stats[stat],"us")
    for group,m in d.get("ipc_phase",{}).items():
        for k in ("median_ratio","p95_ratio"): add(f"{group}/{k}",m[k],"time ratio")
        for variant,stats in m["modes"].items():
            for k,v in stats["stats"].items(): add(f"{group}/{variant}/{k}",v,"us")
            for k in ("irq_in_window","deadline_crossings","irq_after_window","fast_in_window","yield_in_window"):
                if k in stats: add(f"{group}/{variant}/{k}",stats[k],"events")
    for key in ("kernel_bytes","loader_bytes"):
        if key in d: add(key,d[key],"bytes")
    if not metrics: raise ValueError(f"unrecognized archive {path.name}")
    limitations=d.get("limitations","")
    if d.get("workload_revision",1)==1 and ("ipc_roundtrip_64" in d or "64B" in d.get("ipc_ab",{}) or any(g.startswith("64/") for g in d.get("ipc_phase",{}))):
        limitations=" ".join(filter(None,(limitations,R1_NOTE)))
    artifact=d.get("artifact_id",d.get("artifact"))
    if artifact is not None and (type(artifact) is not int or artifact<=0): raise ValueError("invalid artifact")
    return dict(run=run,sha=sha,artifact=artifact,file=path.name,metrics=metrics,limitations=limitations)

def live_report(d,run,expected):
    identity(run["id"],run["head_sha"])
    if (d.get("schema"),d.get("commit"),d.get("system"))!=(1,run["head_sha"],expected):
        raise ValueError("live report identity mismatch")
    if not isinstance(d.get("platform"),str) or not d["platform"]: raise ValueError("missing platform")
    rows=[]
    for name,m in sorted(d["metrics"].items()):
        if not isinstance(m.get("unit"),str) or not m["unit"]: raise ValueError("missing unit")
        median,p95=number(m["median"]),number(m["p95"])
        if p95<median: raise ValueError("p95 below median")
        rows.append(dict(metric=label(name,m),unit=m["unit"],median=median,p95=p95,revision=revision(m)))
    if not rows: raise ValueError("empty live report")
    return dict(run=run["id"],sha=run["head_sha"],created=run["created_at"],system=expected,
                platform=d["platform"],metrics=rows)

def gh(*args):
    return subprocess.check_output(["gh",*args],text=True,timeout=60)

def collect(repo,branch,limit):
    if not REPO_PATTERN.fullmatch(repo) or not (1<=limit<=10): raise ValueError("invalid repository or limit")
    statuses=[];records=[];unavailable=[]
    for wf,config in WORKFLOWS.items():
        listing=json.loads(gh("api","--method","GET",f"repos/{repo}/actions/workflows/{wf}/runs",
            "-f",f"branch={branch}","-f","event=push","-f","per_page=20"))
        successful=0
        for run in listing["workflow_runs"]:
            identity(run["id"],run["head_sha"])
            statuses.append(dict(workflow=wf,run=run["id"],sha=run["head_sha"],created=run["created_at"],status=run["status"],conclusion=run["conclusion"]))
            if not config or run["conclusion"]!="success" or successful>=limit: continue
            artifact,files=config
            artifacts=json.loads(gh("api",f"repos/{repo}/actions/runs/{run['id']}/artifacts"))["artifacts"]
            choices=[a for a in artifacts if a["name"]==artifact and not a["expired"]]
            if len(choices)!=1:
                unavailable.append(dict(run=run["id"],workflow=wf,reason="artifact missing or expired"))
                continue
            # A bounded, named CI artifact from this repository; data only, never executed.
            if choices[0]["size_in_bytes"]>20_000_000:
                unavailable.append(dict(run=run["id"],workflow=wf,reason="artifact too large"))
                continue
            with tempfile.TemporaryDirectory() as tmp:
                gh("run","download",str(run["id"]),"--repo",repo,"--name",artifact,"--dir",tmp)
                found=False
                for filename,system in files:
                    p=Path(tmp)/filename
                    if not p.is_file() or p.is_symlink() or p.stat().st_size>10_000_000:
                        unavailable.append(dict(run=run["id"],workflow=wf,reason=filename+": report missing or oversized"))
                        continue
                    records.append(live_report(json.loads(p.read_text()),run,system))
                    found=True
                if found: successful+=1
    return statuses,records,unavailable

def coverage(records):
    """Count distinct verified report SHAs with identical system, platform and metric signature.
    This is availability, not approval of any commit or a calibrated policy."""
    groups={}
    for r in records:
        signature=tuple(sorted((m["metric"],m["unit"]) for m in r["metrics"]))
        key=(r["system"],r["platform"],signature)
        groups.setdefault(key,set()).add(r["sha"])
    return [dict(system=s,platform=p,metrics=len(m),commits=len(shas),missing=max(0,10-len(shas)),
                 eligible_for_review=len(shas)>=10) for (s,p,m),shas in sorted(groups.items())]

def render(data,repo):
    if not REPO_PATTERN.fullmatch(repo): raise ValueError("invalid repository")
    esc=lambda v:html.escape(str(v),quote=True)
    base=f"https://github.com/{repo}"
    def cell(v): return "<td>"+esc(v)+"</td>"
    def link(run): return f'<a href="{base}/actions/runs/{run}">{run}</a>'
    def commit(sha): return f'<a href="{base}/commit/{sha}"><code>{esc(sha[:8])}</code></a>'
    def fmt(x): return f"{x:.6g}"
    def table(headers,rows):
        if not rows: return "<p>No data available.</p>"
        return '<div class="scroll"><table><thead><tr>'+''.join("<th scope=\"col\">"+esc(h)+"</th>" for h in headers)+"</tr></thead><tbody>"+''.join("<tr>"+r+"</tr>" for r in rows)+"</tbody></table></div>"
    pieces=["""<!doctype html><html lang="en"><meta charset="utf-8"><meta name="viewport" content="width=device-width, initial-scale=1">
<title>NanoBench history</title><style>
:root{color-scheme:light dark;font:15px system-ui;line-height:1.55}body{max-width:1180px;margin:2rem auto;padding:0 1.2rem}h1{font-size:2rem}h2{margin-top:2rem}p,summary{max-width:85ch}.scroll{overflow:auto}table{width:100%;border-collapse:collapse;font-variant-numeric:tabular-nums}th,td{text-align:left;padding:.6rem;border-bottom:1px solid #8886;vertical-align:top}th{white-space:nowrap}details{border-bottom:1px solid #8886;padding:.8rem 0}summary{cursor:pointer;font-weight:650}code{font-size:.9em}a{color:inherit;text-decoration:underline}small{opacity:.8}.note{border-left:3px solid #888;padding-left:1rem}
</style><main><h1>NanoBench history</h1><p class="note">Results are descriptive QEMU TCG observations. Compare only identical metric definitions, units and platform strings. Clock models and architectures are separate. A missing or expired report is not a zero or a passing test.</p>"""]
    pieces.append("<h2>Archived verified campaigns</h2>")
    for r in sorted(data["archives"],key=lambda r:r["run"],reverse=True):
        artifact=f' · <a href="{base}/actions/runs/{r["run"]}/artifacts/{r["artifact"]}">raw artifact</a>' if r["artifact"] else ""
        pieces.append(f'<details><summary>{esc(r["file"])} · {link(r["run"])} · {commit(r["sha"])}</summary><p>{esc(r["limitations"])}{artifact}</p>')
        pieces.append(table(["Metric","Value","Unit"],[cell(m["name"])+cell(fmt(m["value"]))+cell(m["unit"]) for m in r["metrics"]])+"</details>")
    pieces.append("<h2>Recent successful reports by commit</h2>")
    groups={}
    for r in data["live"]:
        groups.setdefault((r["system"],r["platform"]),[]).append(r)
    for (system,platform),rs in sorted(groups.items()):
        pieces.append(f'<details open><summary>{esc(system)} · {len(rs)} run(s)</summary><p><small>{esc(platform)}</small></p>')
        names=sorted({(m["metric"],m["unit"]) for r in rs for m in r["metrics"]})
        for name,unit in names:
            rows=[]
            for r in sorted(rs,key=lambda r:r["created"]):
                for m in r["metrics"]:
                    if (m["metric"],m["unit"])==(name,unit):
                        rows.append(cell(r["created"])+f'<td>{commit(r["sha"])}</td><td>{link(r["run"])}</td>'+cell(fmt(m["median"]))+cell(fmt(m["p95"])))
            pieces.append(f'<h3>{esc(name)} <small>({esc(unit)})</small></h3>'+table(["UTC","Commit","Run","Median","p95"],rows))
        pieces.append("</details>")
    if not groups: pieces.append("<p>Live CI history was not available at generation time.</p>")
    pieces.append("<h2>Calibration data availability</h2><p>Exact platform and metric signature, distinct commits only. Ten reports make a group eligible for review, not an approved baseline.</p>")
    pieces.append(table(["System","Exact platform","Metrics","Distinct commits","Missing to 10"],[cell(r["system"])+cell(r["platform"])+cell(r["metrics"])+cell(r["commits"])+cell(r["missing"]) for r in coverage(data["live"])]))
    pieces.append("<h2>CI coverage and status</h2>")
    pieces.append(table(["Workflow","Commit","Run","UTC","Status"],
        [cell(r["workflow"])+f'<td>{commit(r["sha"])}</td><td>{link(r["run"])}</td>'+cell(r["created"])+cell(r["conclusion"] or r["status"])
        for r in sorted(data["statuses"],key=lambda r:r["created"],reverse=True)]))
    if data["unavailable"]:
        pieces.append("<h2>Unavailable artifacts</h2>"+table(["Run","Workflow","Reason"],[f'<td>{link(r["run"])}</td>'+cell(r["workflow"])+cell(r["reason"]) for r in data["unavailable"]]))
    return "".join(pieces)+"</main></html>"

def main():
    p=argparse.ArgumentParser()
    p.add_argument("--archives",type=Path,default=Path(__file__).parent/"results")
    p.add_argument("--output",type=Path,required=True)
    p.add_argument("--repo",default=os.environ.get("GITHUB_REPOSITORY","Dekeitt/nano-os"))
    p.add_argument("--branch",default=os.environ.get("GITHUB_HEAD_REF") or os.environ.get("GITHUB_REF_NAME","main"))
    p.add_argument("--live",action="store_true")
    p.add_argument("--limit",type=int,default=3)
    a=p.parse_args()
    archives=[archive(f) for f in sorted(a.archives.glob("*.json"))]
    if not archives or len({(r["run"],r["artifact"]) for r in archives})!=len(archives): raise ValueError("empty or duplicate archive artifact")
    statuses,records,unavailable=collect(a.repo,a.branch,a.limit) if a.live else ([],[],[])
    data=dict(schema=1,branch=a.branch,archives=archives,live=records,statuses=statuses,unavailable=unavailable,calibration_coverage=coverage(records))
    a.output.mkdir(parents=True,exist_ok=True)
    (a.output/"history.json").write_text(json.dumps(data,indent=2,allow_nan=False)+"\n")
    (a.output/"index.html").write_text(render(data,a.repo))
    print(f"NanoBench history: {len(archives)} archived campaigns; {len(records)} live reports; {len(statuses)} workflow runs")
if __name__=="__main__": main()
