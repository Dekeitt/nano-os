import unittest

from pmm_run_performance import expected_counts, parse_runs, SCENARIOS


class PmmRunTests(unittest.TestCase):
    def serial(self, backend):
        rows = [f"PMM RUN: backend={backend}\n"]
        for shape, count in SCENARIOS:
            first, search, validate, updates = expected_counts(shape, count, 2048, backend)
            rows.append(f"PMM RUN: shape={shape} count={count} first={first} repetitions=64 "
                        f"search={search} validate={validate} updates={updates} "
                        f"alloc_ticks=6400 free_ticks={0 if shape == 'fail' else 3200} frequency=62500000\n")
        return ("".join(rows) + "NANO_PMM_RUN_BENCH_OK\n").encode()

    def test_exact_counts(self):
        self.assertEqual(expected_counts("cross", 76, 2048, "page"), (63, 139, 152, 152))
        self.assertEqual(expected_counts("cross", 76, 2048, "word"), (63, 3, 6, 6))
        self.assertEqual(expected_counts("fail", 76, 2048, "word"), (2048, 32, 0, 0))
        self.assertEqual(len(parse_runs(self.serial("word"), 8, "word")), 10)
        self.assertAlmostEqual(parse_runs(self.serial("page"), 8, "page")[0]["alloc_us"], 1.6)

    def test_reject_bad_observation(self):
        for changed in (
            self.serial("word").replace(b"search=3 validate=6", b"search=4 validate=6", 1),
            self.serial("word").replace(b"repetitions=64", b"repetitions=63", 1),
            self.serial("word").replace(b"NANO_PMM_RUN_BENCH_OK", b"MISSING"),
            self.serial("word").replace(b"count=1 first=0", b"count=2 first=0", 1),
            self.serial("page"),
        ):
            with self.assertRaises((AssertionError, KeyError)):
                parse_runs(changed, 8, "word")
