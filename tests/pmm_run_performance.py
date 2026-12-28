"""H25: PMM sintético por página/palabra y escritorio real A/B, QEMU TCG."""
import argparse
import hashlib
import json
from pathlib import Path
import re
import subprocess
import tempfile

from boot_memory_performance import elf
from boot_smoke import validate_boot_memory
from make_fat16 import make, NOTE_LBA
from persistent_smoke import NEW_NOTE, session

SCENARIOS = (
    ("early", 1), ("early", 2), ("early", 4), ("early", 75), ("early", 76),
    ("cross", 76), ("dense", 76), ("fragmented", 2), ("fragmented", 76),
    ("fail", 76),
)
FIELD_NAMES = ("first", "repetitions", "search", "validate", "updates",
               "alloc_ticks", "free_ticks", "frequency")
RECORD = rb"PMM RUN: shape=(\w+) count=(\d+)" + b"".join(
    b" " + name.encode() + rb"=(\d+)" for name in FIELD_NAMES
) + rb"\r?\n"


def expected_counts(shape, count, pages, variant):
    first = {"early": 0, "cross": 63, "dense": pages - 125,
             "fragmented": pages - 129, "fail": pages}[shape]
    if shape == "fail":
        return first, pages if variant == "page" else pages // 64, 0, 0
    if variant == "page":
        return first, first + count, 2 * count, 2 * count
    chunks = (first % 64 + count + 63) // 64
    return first, (first + count + 63) // 64, 2 * chunks, 2 * chunks


def parse_runs(serial, memory, variant):
    backend = re.findall(rb"PMM RUN: backend=(page|word)\r?\n", serial)
    assert backend == [variant.encode()]
    assert serial.count(b"NANO_PMM_RUN_BENCH_OK") == 1
    rows = []
    for match in re.finditer(RECORD, serial):
        shape, count = match[1].decode(), int(match[2])
        row = dict(shape=shape, count=count, **dict(zip(FIELD_NAMES, map(int, match.groups()[2:]))))
        assert tuple(row[k] for k in ("first", "search", "validate", "updates")) == expected_counts(
            shape, count, memory * 256, variant)
        assert row["repetitions"] == 64 and row["frequency"] > 0 and row["alloc_ticks"] > 0
        assert (row["free_ticks"] == 0) == (shape == "fail")
        row["alloc_us"] = row["alloc_ticks"] * 1e6 / row["frequency"] / row["repetitions"]
        row["free_us"] = row["free_ticks"] * 1e6 / row["frequency"] / row["repetitions"]
        rows.append(row)
    assert tuple((r["shape"], r["count"]) for r in rows) == SCENARIOS
    assert len({r["frequency"] for r in rows}) == 1
    return rows


def run(kernel, memory, variant, instrumented, footprint):
    with tempfile.TemporaryDirectory(prefix="nano-pmm-run-") as work:
        image = Path(work) / "disk.img"
        make(image)
        desired = bytearray(image.read_bytes())
        desired[NOTE_LBA * 512:NOTE_LBA * 512 + 16] = NEW_NOTE
        observed = session(kernel, memory, image, "write", measure=True)
        assert image.read_bytes() == desired
        serial = observed.pop("serial")
        row = validate_boot_memory(serial, memory, False, mmio_count=7, expected_reclaim=1)
        del row["frame"]
        active = int(re.search(rb"APPS: contexts=4 private_pages=25 mailbox=\d+ free=(\d+)", serial)[1])
        restored, reads, writes, flushes = map(int, re.search(
            rb"PERSIST: restored=(\d+) reads=(\d+) writes=(\d+) flushes=(\d+)", serial).groups())
        assert restored == row["remaining"] and restored - active == 104
        assert (reads, writes, flushes, observed["captures"]) == (7, 1, 1, 9)
        if instrumented:
            runs = parse_runs(serial, memory, variant)
        else:
            assert b"PMM RUN:" not in serial
            runs = []
        row.update(observed, **footprint, active_pages=active, restored_pages=restored,
                   reads=reads, writes=writes, flushes=flushes, runs=runs,
                   disk_sha256=hashlib.sha256(desired).hexdigest())
        return row


def compare(a, b):
    for k in ("root", "tables", "blocks", "pages", "recovered", "captures",
              "reads", "writes", "flushes", "disk_sha256"):
        assert a[k] == b[k], k
    assert a["recovered"] == 255 and a["tables"] == 7
    assert a["restored_pages"] - b["restored_pages"] == b["kernel_pages"] - a["kernel_pages"]
    assert a["active_pages"] - b["active_pages"] == b["kernel_pages"] - a["kernel_pages"]
    assert len(a["runs"]) == len(b["runs"])
    for x, y in zip(a["runs"], b["runs"]):
        assert all(x[k] == y[k] for k in ("shape", "count", "first", "repetitions", "frequency"))
        assert y["search"] <= x["search"] and y["validate"] <= x["validate"] and y["updates"] <= x["updates"]


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    for variant in ("page", "word"):
        parser.add_argument("--" + variant, required=True)
        parser.add_argument("--" + variant + "-normal", required=True)
    parser.add_argument("--label", required=True)
    parser.add_argument("--memory", type=int, nargs="+", required=True)
    parser.add_argument("--repeats", type=int, default=2)
    parser.add_argument("--normal-repeats", type=int, default=1)
    args = parser.parse_args()
    assert args.repeats > 0 and args.normal_repeats > 0
    print("PMM RUN ENV", args.label, subprocess.check_output(
        ["qemu-system-aarch64", "--version"], text=True).splitlines()[0], flush=True)
    for instrumented in (True, False):
        variants = [(v, getattr(args, v if instrumented else v + "_normal")) for v in ("page", "word")]
        variants = [(v, k, elf(k)) for v, k in variants]
        for index, memory in enumerate(args.memory):
            for repeat in range(args.repeats if instrumented else args.normal_repeats):
                rows = {}
                order = variants if (index + repeat) % 2 == 0 else variants[::-1]
                for variant, kernel, footprint in order:
                    row = run(kernel, memory, variant, instrumented, footprint)
                    rows[variant] = row
                    print("PMM RUN BENCH", args.label, memory, repeat,
                          "micro" if instrumented else "normal", variant,
                          json.dumps(row, separators=(",", ":")), flush=True)
                compare(rows["page"], rows["word"])
    print("PMM RUN OK", args.label, flush=True)


if __name__ == "__main__":
    main()
