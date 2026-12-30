import unittest
from pathlib import Path
import tempfile
import json
from history import archive,live_report,render,coverage

class History(unittest.TestCase):
    def test_archives(self):
        for path in (Path(__file__).parent/"results").glob("*.json"):
            self.assertTrue(archive(path)["metrics"],path.name)
    def test_identity(self):
        run=dict(id=1,head_sha="a"*40,created_at="2026-01-01")
        d=dict(schema=1,system="test",commit="a"*40,platform="host",metrics={"metric":dict(unit="us",median=2,p95=3)})
        self.assertEqual(live_report(d,run,"test")["metrics"][0]["median"],2)
        d["commit"]="b"*40
        with self.assertRaises(ValueError): live_report(d,run,"test")
    def test_coverage(self):
        base=dict(system="s",platform="p",metrics=[dict(metric="m",unit="us")])
        rows=[dict(base,sha=str(i)) for i in range(10)]
        rows += [rows[0],dict(base,sha="10",platform="other")]
        report=coverage(rows)
        self.assertEqual([(r["commits"],r["missing"]) for r in report],[(1,9),(10,0)])
        self.assertTrue(report[1]["eligible_for_review"])
    def test_benchmark_revisions_are_separate_series(self):
        def record(i,**extra):
            return dict(system="s",platform="p",run=i,sha=f"{i:040x}",created=str(i),
                        metrics=[dict(metric="ipc",unit="us",median=i,p95=i,**extra)])
        live=[record(1),record(2,revision=2),record(3,revision=2)]
        self.assertEqual([r["commits"] for r in coverage(live)],[1,2])
        page=render(dict(archives=[],live=live,statuses=[],unavailable=[]),"Dekeitt/nano-os")
        first,second=page.split("benchmark revision ")[1:3]
        self.assertTrue(first.startswith("1)") and second.startswith("2)"))
        self.assertEqual((first.count("<tr><td>"),second.split("</table>")[0].count("<tr><td>")),(1,2))
    def test_escape(self):
        d=dict(archives=[dict(file="<script>",run=1,sha="a"*40,artifact=None,limitations="<img>",metrics=[dict(name="x",unit="us",value=1)])],live=[],statuses=[],unavailable=[])
        output=render(d,"Dekeitt/nano-os")
        self.assertIn("&lt;script&gt;",output)
        self.assertNotIn("<script>",output)
        self.assertIn("&lt;img&gt;",output)

if __name__=="__main__": unittest.main()
