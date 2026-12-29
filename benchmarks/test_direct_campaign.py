import unittest
from collections import Counter
from direct_campaign import orders, summarize, MODES
from compute_matrix import SYSTEMS, EXPECTED


class DirectCampaignTest(unittest.TestCase):
    def make_rounds(self, repeats=1):
        rounds = []
        for order in orders(repeats):
            reports = {}
            for i, mode in enumerate(MODES):
                gic, memory = (3,128) if mode=="zephyr" else (2,32)
                reports[mode] = dict(system=SYSTEMS[mode],iterations=100000,checksum=EXPECTED,
                    frequency=1000000,samples_ticks=[100+i*10]*10,
                    machine=f"virt-8.2,virtualization=off,secure=off,gic-version={gic}",
                    memory_mib=memory,cpu="cortex-a53",accel="tcg")
            rounds.append(dict(order=list(order),reports=reports))
        return rounds

    def test_balance(self):
        plan = orders(3)
        self.assertEqual(len(plan),30)
        for pos in range(5):
            self.assertEqual(Counter(x[pos] for x in plan),dict.fromkeys(MODES,6))
        counts = Counter((a,b) for row in plan for a,b in zip(row,row[1:]))
        self.assertEqual(len(counts),20)
        self.assertEqual(set(counts.values()),{6})
        for bad in (0,-1,True,1.5):
            with self.assertRaises(ValueError): orders(bad)

    def test_direct_ratio_and_sample_count(self):
        result = summarize(self.make_rounds(),1)
        self.assertEqual(result["nano_over"]["freertos"]["median"],110/120)
        self.assertEqual(len(result["aggregate_us"]["nano"]["samples"]),100)
        self.assertFalse(result["timing_quality"]["ranking_caution"])

    def test_no_dropped_runs_or_mixed_machine(self):
        rows = self.make_rounds()
        with self.assertRaises(ValueError): summarize(rows[:-1],1)
        rows[0]["reports"]["zephyr"]["memory_mib"]=32
        with self.assertRaises(ValueError): summarize(rows,1)

    def test_variation_warning(self):
        rows = self.make_rounds()
        rows[0]["reports"]["nano"]["samples_ticks"]=[400]*10
        result=summarize(rows,1)
        self.assertTrue(result["timing_quality"]["ranking_caution"])
        self.assertEqual(result["timing_quality"]["unstable_profiles"],["nano"])
        self.assertEqual(len(result["aggregate_us"]["nano"]["samples"]),100)
