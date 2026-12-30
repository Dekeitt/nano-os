from pathlib import Path
import re
import subprocess
from tempfile import TemporaryDirectory
import unittest

from dekeos_campaign import DEKEOS, SCENES, parse, revision

ROW = "| {} | 0.42 | 1.30 | 3.1× | 2100 | 9400 | 4.5× | 2 / 7.5 | 0 / 0 |"


def table(names):
    return "\n".join(["| | ms dekeOS |", "|---|---:|", *(ROW.format(n) for n in names), "", "NanoOS con 216 KiB"])


class DekeosCampaignTest(unittest.TestCase):
    def test_parse(self):
        names = ["Arrancar", "Desplazar a pantalla completa (NanoOS, en su ventana)", *map(str, range(SCENES - 2))]
        rows = parse(table(names))
        self.assertEqual(list(rows), names)
        self.assertEqual(rows["Arrancar"], {
            "ms": {"dekeos": .42, "nanoos": 1.3}, "instructions": {"dekeos": 2100, "nanoos": 9400},
            "gpu_commands": {"dekeos": 2, "nanoos": 7.5}, "disk_requests": {"dekeos": 0, "nanoos": 0}})

    def test_rejects_incomplete_repeated_or_empty(self):
        names = [str(i) for i in range(SCENES)]
        for text in ("", table(names[:-1]), table(names[:-1] + ["0"]), table(names).replace("0.42", "0.00", 1)):
            with self.assertRaises(ValueError):
                parse(text)

    def test_revision_needs_a_clean_tree(self):
        with TemporaryDirectory() as d:
            def git(*a):
                subprocess.run(["git", "-C", d, "-c", "user.name=t", "-c", "user.email=t@example.invalid",
                                "-c", "commit.gpgsign=false", *a], check=True, stdout=subprocess.DEVNULL)
            git("init", "-q")
            (Path(d) / "a").write_text("1")
            git("add", "a")
            git("commit", "-qm", "a")
            self.assertRegex(revision(d), r"^[0-9a-f]{40}$")
            (Path(d) / "a").write_text("2")
            with self.assertRaises(ValueError):
                revision(d)

    def test_workflow_pins_the_same_commit(self):
        text = (Path(__file__).resolve().parents[1] / ".github/workflows/nanobench-dekeos.yml").read_text()
        self.assertEqual(re.findall(r"DEKEOS: ([0-9a-f]{40})\n", text), [DEKEOS])


if __name__ == "__main__":
    unittest.main()
