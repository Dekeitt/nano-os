import unittest
from collections import Counter
from latency_ab import MODES, orders, summarize

class LatencyABTest(unittest.TestCase):
    def test_orders(self):
        plan=orders(4)
        self.assertEqual(len(plan),24)
        for i in range(3):
            self.assertEqual(Counter(row[i] for row in plan),dict.fromkeys(MODES,8))
    def test_results_keep_outliers(self):
        rounds=[dict(order=list(order),reports={m:dict(frequency=100,values=[10,20,30]) for m in MODES}) for order in orders(1)]
        rounds[0]["reports"]["candidate"]["values"]=[10,20,720]
        result=summarize(rounds,1)
        self.assertEqual(result["aggregate"]["candidate"]["max"],720)
        self.assertEqual(result["tails"]["candidate"]["over_500"],1)
        self.assertEqual(result["candidate_over"]["control"]["median"],1)
        self.assertEqual(len(result["aggregate"]["candidate"]["samples"]),18)
        with self.assertRaises(ValueError): summarize(rounds[:-1],1)
        rounds[0]["reports"]["candidate"]["frequency"]=101
        with self.assertRaises(ValueError): summarize(rounds,1)
