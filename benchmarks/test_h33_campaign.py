import unittest
from pathlib import Path
from tempfile import TemporaryDirectory
from collections import Counter
from h33_campaign import orders, summarize, COMPUTE, CURRENT, NANO, SOURCES, report_values, kernel_report
from compute_matrix import EXPECTED

class CampaignTest(unittest.TestCase):
    def test_designs(self):
        for modes,reps,rounds in ((COMPUTE,4,40),(NANO,4,24)):
            plan=orders(modes,reps)
            self.assertEqual(len(plan),rounds)
            for i in range(len(modes)):
                self.assertEqual(Counter(row[i] for row in plan),dict.fromkeys(modes,rounds//len(modes)))
            adjacent=Counter((a,b) for row in plan for a,b in zip(row,row[1:]))
            self.assertEqual(len(adjacent),len(modes)*(len(modes)-1))
            self.assertEqual(set(adjacent.values()),{rounds//len(modes)})
    def test_current_is_the_checkout(self):
        self.assertEqual(NANO, ("h29", "h30", "h31", "h32", "h33", CURRENT))
        self.assertNotIn(CURRENT, SOURCES)
        workflow = (Path(__file__).resolve().parents[1]/".github/workflows/nanobench-h33-direct.yml").read_text()
        for version, sha in SOURCES.items(): self.assertIn(f"{version}={sha}", workflow)
        self.assertIn('current="$(git rev-parse HEAD)"', workflow)

    def test_summary(self):
        modes=("a","b","c")
        rows=[dict(order=list(order),reports={m:dict(frequency=100,values=[100+i*10]*10) for i,m in enumerate(modes)}) for order in orders(modes,1)]
        d=summarize(rows,modes,1)
        self.assertEqual(d["pairwise_ratios"]["a/b"]["median"],100/110)
        self.assertEqual(d["pairwise_ratios"]["a/b"]["wins"],6)
        self.assertEqual(len(d["aggregate"]["a"]["samples"]),60)
        with self.assertRaises(ValueError): summarize(rows[:-1],modes,1)
        rows[0]["reports"]["a"]["raw"]=dict(revision=2)
        with self.assertRaises(ValueError): summarize(rows,modes,1)
        del rows[0]["reports"]["a"]["raw"]
        rows[0]["reports"]["a"]["values"]=[400]*10
        self.assertEqual(summarize(rows,modes,1)["unstable"],["a"])
        rows[0]["reports"]["a"]["frequency"]=101
        with self.assertRaises(ValueError): summarize(rows,modes,1)
    def test_compute_aliases(self):
        raw=dict(system="NanoOS-EL0",iterations=100000,checksum=EXPECTED,
            frequency=1000000,samples_ticks=[100]*10,
            machine="virt-8.2,virtualization=off,secure=off,gic-version=2",memory_mib=32,cpu="cortex-a53",accel="tcg")
        for mode in NANO: self.assertEqual(report_values(mode,raw)["values"],[100]*10)
        raw["checksum"]-=1
        with self.assertRaises(ValueError): report_values("h33",raw)

    def test_uses_guest_validators(self):
        for marker in ("legacy", "dirty-ram"):
            with TemporaryDirectory() as tmp:
                archive=Path(tmp)
                (archive/"benchmarks").mkdir()
                elf=archive/"zig-out/bin/nano-probe.elf"
                elf.parent.mkdir(parents=True)
                elf.touch()
                (archive/"benchmarks/kernel_campaign.py").write_text(
                    "SCHED_MARKER="+repr(marker)+"\n"
                    "def validate_boot(data, memory, probes):\n"
                    "    assert data == SCHED_MARKER and memory == 32 and probes\n"
                    "IPC_MARKER='ipc-'+SCHED_MARKER\n"
                    "def validate_ipc(data): assert data == IPC_MARKER\n"
                    "def ipc_samples(data): return {'source': data}\n"
                    "def run_boot(elf, memory, marker, validator, logfile):\n"
                    "    validator(marker)\n"
                    "    logfile.write_text(marker)\n"
                    "    return marker, 1\n"
                    "def scheduler_samples(data): return {'frequency': 100, 'ticks': [1]*30, 'source': data}\n"
                )
                log=archive/"test.log"
                self.assertEqual(kernel_report(elf, log, "scheduler")["source"],marker)
                self.assertEqual(log.read_text(),marker)
                self.assertEqual(kernel_report(elf, log, "ipc")["source"],"ipc-"+marker)
                self.assertEqual(log.read_text(),"ipc-"+marker)
