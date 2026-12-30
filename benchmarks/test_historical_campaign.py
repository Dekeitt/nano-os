import io
import sys
import tempfile
import unittest
from pathlib import Path
import zipfile

sys.path.insert(0, str(Path(__file__).parent / "historical"))
import campaign
import dos_floppy


class HistoricalCampaignTests(unittest.TestCase):
    def test_oracle(self):
        x = 1
        for _ in range(1000000):
            x = (x*13+17)&1023
        s = 1
        for r in range(127):
            a = [(i+r)&1023 for i in range(256)]
            for value in a:
                s = (s*3+value)&1023
        self.assertEqual({"CPU":x,"MEM":s,"FILE":512}, campaign.EXPECTED)

    def simulate(self, text):
        log = io.StringIO()
        with campaign.spawn([sys.executable,"-c",f"print({text!r},end='')"],log) as job:
            return campaign.capture_work(job, clock=iter((1,5,10,20,30,40)).__next__)

    @unittest.skipIf(campaign.pexpect is None, "optional pexpect not installed")
    def test_valid_markers(self):
        report = self.simulate("HIST BEGIN CPU\nHIST CPU 449\nHIST BEGIN MEM\nHIST MEM 385\nHIST BEGIN FILE\nHIST FILE 512\n")
        self.assertEqual(report["CPU"]["host_marker_ns"], 4)
        self.assertEqual(report["MEM"]["checksum"], 385)

    @unittest.skipIf(campaign.pexpect is None, "optional pexpect not installed")
    def test_v6_carriage_return_before_marker(self):
        report = self.simulate("\rHIST BEGIN CPU\n\rHIST CPU 449\n\rHIST BEGIN MEM\n\rHIST MEM 385\n\rHIST BEGIN FILE\n\rHIST FILE 512\n")
        self.assertEqual(report["FILE"]["checksum"],512)

    @unittest.skipIf(campaign.pexpect is None, "optional pexpect not installed")
    def test_bad_checksum(self):
        with self.assertRaises(ValueError):
            self.simulate("HIST BEGIN CPU\nHIST CPU 448\n")

    @unittest.skipIf(campaign.pexpect is None, "optional pexpect not installed")
    def test_echo_not_accepted(self):
        with self.assertRaises(campaign.pexpect.EOF):
            self.simulate("echo HIST BEGIN CPU\nHIST CPU 449\n")

    @unittest.skipIf(campaign.pexpect is None, "optional pexpect not installed")
    def test_missing_result(self):
        with self.assertRaises(campaign.pexpect.EOF):
            self.simulate("HIST BEGIN CPU\nHIST CPU 449\nHIST BEGIN MEM\n")

    def test_statistics(self):
        self.assertEqual(campaign.stats([1,2,100])["p95"],100)
        self.assertEqual(campaign.stats([1,2,100])["median"],2)
        for invalid in ([],[-1],[float("nan")],[float("inf")]):
            with self.assertRaises(ValueError):
                campaign.stats(invalid)

    def test_extract_allowlist(self):
        with tempfile.TemporaryDirectory() as d:
            d = Path(d)
            with zipfile.ZipFile(d/"source.zip","w") as archive:
                for name in campaign.UNIX_NAMES:
                    archive.writestr("kit/"+name,b"disk")
                archive.writestr("../../unexpected",b"bad")
            campaign.extract_unix(d/"source.zip",d)
            self.assertEqual((d/campaign.UNIX_NAMES[0]).read_bytes(), b"disk")
            self.assertFalse((d/"unexpected").exists())

    def test_extract_rejects_missing(self):
        with tempfile.TemporaryDirectory() as d:
            d = Path(d)
            with zipfile.ZipFile(d/"source.zip","w"):
                pass
            with self.assertRaises(ValueError):
                campaign.extract_unix(d/"source.zip",d)

    def dos_image(self):
        image = bytearray(dos_floppy.SIZE)
        for offset, old, _ in dos_floppy.PATCHES:
            at = dos_floppy.BASE + offset
            image[at:at+len(old)] = old
        return image

    def test_dos_floppy_changes_only_the_driver(self):
        image = self.dos_image()
        fixed = dos_floppy.repair(bytes(image))
        self.assertEqual(len(fixed), dos_floppy.SIZE)
        self.assertEqual(sum(a != b for a, b in zip(image, fixed)), 22)
        # Relative targets: jump into the added code, and from it to SENSE INTERRUPT (1D6Ah).
        at = dos_floppy.BASE + 0x1D4C
        self.assertEqual(fixed[at], 0xE9)
        self.assertEqual((0x1D4C+3+int.from_bytes(fixed[at+1:at+3],"little")) & 0xFFFF, dos_floppy.CAVE)
        call = dos_floppy.CAVE + 11
        at = dos_floppy.BASE + call
        self.assertEqual(fixed[at], 0xE8)
        self.assertEqual(call+3+int.from_bytes(fixed[at+1:at+3],"little"), 0x1D6A)

    def test_dos_floppy_rejects_other_images(self):
        with self.assertRaises(ValueError):
            dos_floppy.repair(bytes(1474560))
        for offset, old, _ in dos_floppy.PATCHES:
            image = self.dos_image()
            image[dos_floppy.BASE+offset+len(old)-1] ^= 1
            with self.assertRaises(ValueError):
                dos_floppy.repair(bytes(image))
        with self.assertRaises(ValueError):  # already repaired
            dos_floppy.repair(dos_floppy.repair(bytes(self.dos_image())))

    def test_ctss_prompt_after_line_feed_carriage_return(self):
        self.assertRegex("CTSS BEING USED IS: MIT8C0\n\rR .000+.000\n\r", campaign.CTSS_PROMPT)
        self.assertRegex("9 RECORDS\r\nR .033+.016\r\n", campaign.CTSS_PROMPT)
        self.assertNotRegex("READY.\n\r", campaign.CTSS_PROMPT)
        self.assertNotRegex("echo R .000+.000\n", campaign.CTSS_PROMPT)

    def test_ctss_keys_are_spaced_and_time_starts_at_return(self):
        events = []
        class Job:
            def send(self, key):
                events.append((key, campaign.time.monotonic_ns()))
        begin = campaign.time.monotonic_ns()
        sent = campaign.ctss_line(Job(), "listf", quiet=.01, gap=.002)
        self.assertEqual("".join(k for k, _ in events), "listf\r")
        self.assertGreaterEqual(events[0][1]-begin, 10_000_000)
        for (_, a), (_, b) in zip(events, events[1:]):
            self.assertGreaterEqual(b-a, 2_000_000)
        self.assertTrue(events[-2][1] < sent <= events[-1][1])

    def test_warmup_and_missing_metric(self):
        samples = [{"boot_to_shell_ns":5,"command_roundtrip_ns":100},
                   {"command_roundtrip_ns":1},{"command_roundtrip_ns":2}]
        metrics = campaign.summarize(samples)
        self.assertEqual(metrics["boot_to_shell_ns"]["count"],1)
        self.assertEqual(metrics["command_roundtrip_ns"]["max"],2)
        self.assertNotIn("CPU_host_marker_ns",metrics)


if __name__ == "__main__":
    unittest.main()
