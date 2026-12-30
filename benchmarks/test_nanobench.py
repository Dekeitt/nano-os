import unittest
from nanobench import REVISIONS, distribution, parse, compare, revision

class NanoBenchTest(unittest.TestCase):
    def test_distribution(self):
        self.assertEqual(distribution([3,1,2])["median"],2)
        self.assertEqual(distribution([3,1,2])["p99"],3)
        for bad in ([],[-1],[float("nan")]):
            with self.assertRaises(ValueError): distribution(bad)

    def test_parse(self):
        line='PERF BOOT 32 minimum {"samples":[1,2,3]}'
        self.assertEqual(parse(line)["boot/32/minimum"]["median"],2)
        with self.assertRaises(ValueError): parse(line+"\n"+line)

    def test_regression(self):
        def report(n,det=True):
            return dict(schema=1,system="NanoOS",platform="test",metrics={"a":dict(unit="bytes",deterministic=det,**distribution([n]*9))})
        self.assertEqual(compare(report(10),report(9)),[])
        self.assertEqual(compare(report(10),report(11))[0][0],"FAIL")
        self.assertEqual(compare(report(10,False),report(14,False))[0][0],"WARN")
        with self.assertRaises(ValueError): compare(report(10),dict(report(10),platform="other"))

    def test_workload_revision(self):
        def report(n,**extra):
            return dict(schema=1,system="NanoOS",platform="test",metrics={"a":dict(unit="us",deterministic=False,**extra,**distribution([n]*9))})
        # A different workload is neither an improvement nor a regression.
        for old,new in ((report(331),report(34,revision=2)),(report(34,revision=2),report(331))):
            self.assertEqual([f[0] for f in compare(old,new)],["SKIP"])
        self.assertEqual(compare(report(34,revision=2),report(331,revision=2))[0][0],"WARN")
        self.assertEqual(compare(report(34),report(34,revision=1)),[])
        for bad in (0,"2",True):
            with self.assertRaises(ValueError): revision(dict(revision=bad))
        self.assertEqual(REVISIONS["ipc/roundtrip-64"],2)

if __name__=="__main__": unittest.main()
