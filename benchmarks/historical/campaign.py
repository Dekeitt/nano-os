"""Exploratory historical guest benchmarks. Host wall times, no cross-ISA ratios."""
import argparse
import hashlib
import json
import math
import os
from pathlib import Path
import platform
import re
import statistics
import subprocess
import sys
import tempfile
import time
import zipfile

try:
    import pexpect
except ImportError:
    pexpect = None  # optional, only the historical workflow needs it

HERE = Path(__file__).resolve().parent
sys.path.insert(0, str(HERE))
import dos_floppy

EXPECTED = {"CPU": 449, "MEM": 385, "FILE": 512}
WORK = {"CPU": {"iterations": 1000000}, "MEM": {"rounds": 127, "words": 256}, "FILE": {"verified_bytes": 512}}
SYSTEMS = ("nano", "unix-v6", "msdos-mt-beta", "freedos", "ctss", "multics")
UNIX_NAMES = tuple("unix%d_v6_rk.dsk" % i for i in range(4))
QEMU_NANO = ["qemu-system-aarch64", "-machine",
             "virt-8.2,virtualization=off,secure=off,gic-version=2", "-cpu",
             "cortex-a53", "-accel", "tcg", "-smp", "1", "-m", "32M",
             "-nic", "none", "-no-reboot", "-display", "none", "-monitor",
             "none", "-serial", "stdio"]
QEMU_DOS = ["qemu-system-i386", "-machine", "pc", "-cpu", "486", "-accel", "tcg",
            "-smp", "1", "-m", "16M", "-nic", "none", "-no-reboot", "-display",
            "none", "-monitor", "none", "-serial", "stdio", "-boot", "a",
            "-device", "isa-debug-exit,iobase=0xf4,iosize=0x04"]


def sha256(path):
    h = hashlib.sha256()
    with Path(path).open("rb") as file:
        for chunk in iter(lambda: file.read(1024 * 1024), b""):
            h.update(chunk)
    return h.hexdigest()


def stats(values):
    if not values or any(type(x) not in (int, float) or not math.isfinite(x) or x < 0 for x in values):
        raise ValueError("invalid samples")
    ordered = sorted(values)
    def percentile(p):
        return ordered[math.ceil(p * len(ordered)) - 1]
    return {"count": len(values), "min": ordered[0], "median": statistics.median(values),
            "p95": percentile(.95), "p99": percentile(.99), "max": ordered[-1]}


def expect_line(child, expression, timeout=120):
    # Require a full line, not an echoed shell command or substring.
    child.expect(r"(?m)^\r*" + expression + r"\r*\n", timeout=timeout)
    return child.match


def capture_work(child, clock=time.monotonic_ns):
    """Time the observed guest markers; include emulation/terminal buffering."""
    sample = {}
    for kind in ("CPU", "MEM", "FILE"):
        expect_line(child, "HIST BEGIN " + kind)
        start = clock()
        match = expect_line(child, "HIST " + kind + r" ([0-9]+)")
        end = clock()
        result = int(match.group(1))
        if result != EXPECTED[kind] or end < start:
            raise ValueError(f"{kind}: invalid checksum or host clock")
        sample[kind] = {"checksum": result, "host_marker_ns": end - start}
    return sample


def spawn(cmd, log, timeout=120, cwd=None):
    if pexpect is None:
        raise RuntimeError("install python3-pexpect for live guest runs")
    child = pexpect.spawn(cmd[0], cmd[1:], cwd=cwd, encoding="ascii",
                          codec_errors="replace", timeout=timeout,
                          maxread=4096, echo=False)
    child.logfile_read = log
    child.delaybeforesend = 0
    return child


def nano(artifact, log, rounds):
    reports = []
    cmd = QEMU_NANO + ["-kernel", str(artifact)]
    for _ in range(rounds):
        start = time.monotonic_ns()
        with spawn(cmd, log) as job:
            job.expect_exact("nano> ")
            ready = time.monotonic_ns()
            job.send("run demo\r")
            work = capture_work(job)
            job.expect_exact("nano> ")
            reports.append({"boot_to_shell_ns": ready-start,
                            "command_roundtrip_ns": time.monotonic_ns()-ready, "work": work})
    return reports, {"command": cmd, "kernel_sha256": sha256(artifact)}


def extract_unix(archive, directory):
    # Copy only the expected four regular images; never extract arbitrary paths.
    with zipfile.ZipFile(archive) as z:
        for name in UNIX_NAMES:
            found = [i for i in z.infolist() if Path(i.filename).name.lower() == name]
            if len(found) != 1 or not 1 <= found[0].file_size <= 10_000_000:
                raise ValueError("missing, duplicate or oversized Unix disk: " + name)
            with z.open(found[0]) as source, (directory/name).open("wb") as target:
                target.write(source.read())


def unix(archive, log, rounds):
    reports = []
    with tempfile.TemporaryDirectory() as tmp:
        tmp = Path(tmp)
        extract_unix(archive, tmp)
        digests = {name: sha256(tmp/name) for name in UNIX_NAMES}
        # The distributed root disk has duplicate free-list entries (icheck).
        # Mount a freshly formatted disposable RK05 over /tmp before compiling.
        (tmp/"scratch.dsk").write_bytes(bytes(4872*512))
        ini = tmp/"boot.ini"
        ini.write_text("set cpu u18\n" + "".join(
            f"attach rk{i} {name}\n" for i, name in enumerate(UNIX_NAMES)) + "attach rk4 scratch.dsk\nboot rk0\n")
        start = time.monotonic_ns()
        with spawn(["pdp11", str(ini)], log, cwd=str(tmp)) as job:
            job.expect_exact("@")
            job.sendline("unix")
            job.expect(r"(?i)login:")
            job.sendline("root")
            job.expect(r"(?m)^\r*# ?")
            ready = time.monotonic_ns()
            # Compile the original experiment using V6's own compiler.
            for command in ("/etc/mkfs /dev/rk4 4000", "/etc/mount /dev/rk4 /tmp", "chdir /tmp"):
                job.sendline(command)
                job.expect(r"(?m)^\r*# ?")
            job.sendline("/etc/mount")
            job.expect(r"(?m)^\r*rk4 on /tmp\r*\n")
            job.expect(r"(?m)^\r*# ?")
            job.sendline("cat >hist.c")
            job.expect(r"\r*\n")
            for line in (HERE/"unix.c").read_text().splitlines():
                job.sendline(line)
                job.expect(r"\r*\n")
            job.sendcontrol("d")
            job.expect(r"(?m)^\r*# ?")
            job.sendline("cc hist.c")
            job.expect(r"(?m)^\r*# ?")
            job.sendline("ls -l a.out")
            job.expect(r"(?m)^\r*-rwx[^\r\n]* a\.out\r*\n")
            job.expect(r"(?m)^\r*# ?")
            for _ in range(rounds):
                before = time.monotonic_ns()
                job.sendline("./a.out")
                work = capture_work(job)
                job.expect(r"(?m)^\r*# ?")
                reports.append({"command_roundtrip_ns": time.monotonic_ns()-before, "work": work})
            job.sendline("sync")
            job.expect(r"(?m)^\r*# ?")
            reports[0]["boot_to_shell_ns"] = ready-start
    return reports, {"archive_sha256": sha256(archive), "disks": digests,
                     "simulator": "SIMH pdp11, cpu u18, RK05", "scratch_fs": "fresh RK4, 4000 blocks, mounted /tmp", "independent_boots": 1}


def dos(image, log, rounds, repair=None):
    reports = []
    with tempfile.TemporaryDirectory() as tmp:
        tmp = Path(tmp)
        original = tmp/"dos.img"
        source = image.read_bytes()
        original.write_bytes(repair(source) if repair else source)
        subprocess.run(["nasm", "-f", "bin", str(HERE/"dos.asm"), "-o", str(tmp/"HIST.COM")], check=True)
        (tmp/"AUTOEXEC.BAT").write_bytes(b"ECHO OFF\r\nHIST.COM\r\n")
        for file in ("HIST.COM", "AUTOEXEC.BAT"):
            subprocess.run(["mcopy", "-o", "-i", str(original), str(tmp/file), "::"+file], check=True)
        prepared_sha = sha256(original)
        for _ in range(rounds):
            disk = tmp/"run.img"
            disk.write_bytes(original.read_bytes())
            cmd = QEMU_DOS + ["-drive", f"file={disk},format=raw,if=floppy"]
            start = time.monotonic_ns()
            with spawn(cmd, log) as job:
                match = expect_line(job, r"HIST DOS ([0-9]+) ([0-9]+)")
                version = [int(match.group(1)), int(match.group(2))]
                if not 1 <= version[0] <= 9:
                    raise ValueError(f"unexpected DOS major version: {version}")
                first = time.monotonic_ns()
                work = capture_work(job)
                job.expect(pexpect.EOF)
                job.close()
                if job.exitstatus != 33:
                    raise ValueError(f"DOS did not exit via benchmark marker: {job.exitstatus}")
                reports.append({"boot_to_guest_program_ns": first-start, "dos_api_version": version, "work": work})
    return reports, {"source_image_sha256": sha256(image), "prepared_image_sha256": prepared_sha,
                     "guest_changes": repair.__module__ if repair else None,
                     "machine": "QEMU pc, 486, 16 MiB, COM1 BIOS, floppy"}


# CTSS ends lines with LF CR: the next one starts with that CR.
CTSS_PROMPT = r"(?m)^\r*R +[0-9.]+\+[0-9.]+\s*\r?\n"
CTSS_PROOF = r"(?i)[0-9]+ +FILES +[0-9]+ +RECORDS"


def ctss_line(job, text, quiet=1, gap=.02):
    """Type like a person and return when the line was sent.

    s709 drops, without a trace, keys that arrive while its channel reports finished
    output, about 0.1 s after each message: "login" became "logn".
    """
    time.sleep(quiet)
    for key in text:
        job.send(key)
        time.sleep(gap)
    sent = time.monotonic_ns()
    job.send("\r")
    return sent


def send_line(job, text):
    before = time.monotonic_ns()
    job.sendline(text)
    return before


def command_samples(job, command, prompt, proof, rounds, send=send_line):
    reports = []
    for _ in range(rounds):
        before = send(job, command)
        job.expect(proof)
        job.expect(prompt)
        reports.append({"command_roundtrip_ns": time.monotonic_ns()-before})
    return reports


def ctss(log, rounds):
    # Only a local, disposable simulator; no public time-sharing service contacted.
    with spawn(["telnet", "127.0.0.1", "7094"], log) as job:
        job.expect(r"(?i)READY\.")
        ctss_line(job, "login sysdev")
        job.expect(r"(?i)password")
        ctss_line(job, "system")  # public default account in the local restoration kit
        job.expect(r"(?i)HOME FILE DIRECTORY IS")
        job.expect(CTSS_PROMPT)
        reports = command_samples(job, "listf", CTSS_PROMPT, CTSS_PROOF, rounds, ctss_line)
        ctss_line(job, "logout")
        job.expect("LOGGED OUT")
    return reports, {"simulator": "s709 reconstruction",
                     "command": "listf (SYSDEV directory)", "scope": "local telnet console"}


def multics(port, log, rounds):
    # User starts a private emulator and configures a local auto-login terminal.
    # No credentials passed to this harness and no remote hosts are permitted.
    with spawn(["telnet", "127.0.0.1", str(port)], log) as job:
        # Multics command "ready" prints its ready message; this requires an
        # already authenticated command level. Verify the output, not the echo.
        job.sendline("ready")
        prompt = r"(?m)^r +[0-9][0-9]:[0-9][0-9].*\r?\n"
        job.expect(prompt)
        reports = command_samples(job, "list", prompt,
                                  r"(?i)(segments|directories|links)\s*=", rounds)
    return reports, {"simulator": "DPS8M, local prepared terminal",
                     "command": "list (working directory)", "scope": "local telnet console"}


def summarize(samples):
    metrics = {}
    for name in ("boot_to_shell_ns", "boot_to_guest_program_ns", "command_roundtrip_ns"):
        source = samples[1:] if name == "command_roundtrip_ns" else samples
        values = [s[name] for s in source if name in s]
        if values:
            metrics[name] = stats(values)
    # First command/boot is warmup for repeated command or work sample only.
    for kind in EXPECTED:
        values = [s["work"][kind]["host_marker_ns"] for s in samples[1:] if "work" in s]
        if values:
            metrics[kind + "_host_marker_ns"] = stats(values)
    return metrics


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("system", choices=SYSTEMS)
    parser.add_argument("--input", type=Path)
    parser.add_argument("--port", type=int)
    parser.add_argument("--rounds", type=int, default=6)
    parser.add_argument("--output", type=Path, required=True)
    parser.add_argument("--revision", required=True, help="exact NanoOS checkout SHA")
    parser.add_argument("--source", required=True, help="guest/emulator provenance")
    args = parser.parse_args()
    if not 2 <= args.rounds <= 50 or not re.fullmatch(r"[a-f0-9]{40}",args.revision):
        parser.error("invalid rounds or revision")
    if args.system in ("nano","unix-v6","msdos-mt-beta","freedos") and not args.input:
        parser.error("--input required")
    if args.system == "multics" and args.port is not None and not 1 <= args.port <= 65535:
        parser.error("invalid local port")
    args.output.parent.mkdir(parents=True, exist_ok=True)
    report = {"schema": "NanoBench-historical-v2", "system": args.system,
              "commit": args.revision, "source": args.source, "workload": WORK,
              "host": {"platform": platform.platform(), "machine": platform.machine()},
              "clock": "host_monotonic_ns; includes simulator and terminal I/O",
              "scope": "descriptive only; no cross-ISA speed ratios; not guest CPU cycles",
              "samples": [], "status": "incomplete"}
    try:
        if args.system == "multics" and args.port is None:
            report.update(status="unavailable", reason="No prepared local DPS8M command terminal")
            return
        with args.output.with_suffix(".log").open("w") as log:
            if args.system == "ctss":
                samples, config = ctss(log,args.rounds)
            elif args.system == "multics":
                samples, config = multics(args.port,log,args.rounds)
            elif args.system == "msdos-mt-beta":
                samples, config = dos(args.input.resolve(),log,args.rounds,dos_floppy.repair)
            else:
                samples, config = {"nano": nano, "unix-v6": unix, "freedos": dos}[args.system](
                    args.input.resolve(),log,args.rounds)
        report.update(status="measured", samples=samples, config=config, metrics=summarize(samples))
    except Exception as exc:
        report.update(status="failed", reason=str(exc))
        raise
    finally:
        args.output.write_text(json.dumps(report,indent=2)+"\n")
        print(json.dumps({k:v for k,v in report.items() if k != "samples"},indent=2))


if __name__ == "__main__":
    main()
