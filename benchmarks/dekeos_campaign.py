"""NanoOS frente a DekeOS, acción por acción, con los dos commits exactos.

    python3 benchmarks/dekeos_campaign.py --dekeos ../dekeos --output informe.json

Compila los dos árboles y ejecuta el comparador del propio DekeOS (`tools/bench.py`).
Los dos deben estar sin cambios: así los commits del informe describen lo medido.
"""
import argparse
import hashlib
import json
from pathlib import Path
import platform
import re
import subprocess
import sys

DEKEOS = "b1e0051a78cfa874591a97307b2c0a997c6b3444"
ROOT = Path(__file__).resolve().parents[1]
IMAGES = {
    "nanoos": ("zig-out/bin/nano-persistent.elf", "zig-out/bin/nano-persistent-low.elf"),
    "dekeos": ("zig-out/bin/dekeos.elf", "zig-out/bin/dekeos.rom"),
}
SCENES = 13  # el arranque y doce acciones
RATIO = r"([0-9.]+)×"
ROW = re.compile(r"\| (.+?) \| ([0-9.]+) \| ([0-9.]+) \| " + RATIO + r" \| (\d+) \| (\d+) \| " + RATIO
                 + r" \| ([0-9.]+) / ([0-9.]+) \| ([0-9.]+) / ([0-9.]+) \|")


def parse(text):
    """Filas de la tabla del comparador; rechaza tablas incompletas o repetidas."""
    rows = {}
    for line in text.splitlines():
        m = ROW.fullmatch(line)
        if not m:
            continue
        v = [float(m[i]) for i in (2, 3, 5, 6, 8, 9, 10, 11)]
        if m[1] in rows or min(v[:4]) <= 0:
            raise ValueError(f"fila repetida o sin medida: {m[1]}")
        rows[m[1]] = {metric: {"dekeos": v[2 * i], "nanoos": v[2 * i + 1]}
                      for i, metric in enumerate(("ms", "instructions", "gpu_commands", "disk_requests"))}
    if len(rows) != SCENES:
        raise ValueError(f"se esperaban {SCENES} acciones y hay {len(rows)}")
    return rows


def git(tree, *args):
    return subprocess.check_output(["git", "-C", str(tree), *args], text=True).strip()


def revision(tree):
    if git(tree, "status", "--porcelain"):
        raise ValueError(f"{tree}: hay cambios sin confirmar")
    return git(tree, "rev-parse", "HEAD")


def main():
    p = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    p.add_argument("--dekeos", type=Path, required=True, help="árbol de DekeOS")
    p.add_argument("--dekeos-revision", default=DEKEOS, help="commit exigido en ese árbol")
    p.add_argument("--rounds", type=int, default=4)
    p.add_argument("--output", type=Path, required=True)
    a = p.parse_args()
    trees = {"nanoos": ROOT, "dekeos": a.dekeos.resolve()}
    commits = {name: revision(tree) for name, tree in trees.items()}
    if commits["dekeos"] != a.dekeos_revision:
        p.error(f"DekeOS está en {commits['dekeos']} y se pide {a.dekeos_revision}")
    subprocess.run(["zig", "build", "persistent-image", "persistent-low-image"], cwd=ROOT, check=True)
    subprocess.run(["zig", "build"], cwd=trees["dekeos"], check=True)
    images = {name: {Path(f).name: {"bytes": (tree / f).stat().st_size,
                                    "sha256": hashlib.sha256((tree / f).read_bytes()).hexdigest()}
                     for f in IMAGES[name]} for name, tree in trees.items()}
    run = subprocess.run([sys.executable, "tools/bench.py", str(ROOT), str(a.rounds)],
                         cwd=trees["dekeos"], text=True, stdout=subprocess.PIPE, check=True)
    print(run.stdout)
    report = {
        "schema": 1, "commits": commits, "rounds": a.rounds, "images": images,
        "host": {"machine": platform.machine(), "zig": subprocess.check_output(["zig", "version"], text=True).strip(),
                 "qemu": subprocess.check_output(["qemu-system-aarch64", "--version"], text=True).splitlines()[0]},
        "limits": "QEMU con TCG: los ms solo comparan los dos sistemas en esta ejecución; "
                  "las instrucciones son del invitado. Las funciones de los dos escritorios no son iguales.",
        "actions": parse(run.stdout), "table": run.stdout,
    }
    a.output.write_text(json.dumps(report, indent=1, ensure_ascii=False) + "\n")
    print("Commits:", *(f"{k} {v}" for k, v in commits.items()))


if __name__ == "__main__":
    main()
