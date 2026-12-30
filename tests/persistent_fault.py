"""Un error de disco real, inyectado por QEMU en cada paso de un guardado: el editor lo
dice, el archivo anterior no se pierde y otro arranque sigue trabajando con el volumen."""
import json
import os
from pathlib import Path
import re
import select
import socket
import subprocess
import sys
import tempfile
import time

from apps_smoke import expected
from desktop_smoke import key
from gfx_smoke import ppm
from make_fat16 import make, saved_note, ORIGINAL, FAT_SECTORS, ROOT, SECTOR
from persistent_smoke import command, session, NEW_NOTE


def cases(before, after):
    """Paso, reglas, tipo de petición y si la versión nueva pudo llegar al disco."""
    changed = [i for i in range(len(before)//SECTOR) if before[i*SECTOR:][:SECTOR] != after[i*SECTOR:][:SECTOR]]
    data = changed[-1]
    assert changed == [1, 1+FAT_SECTORS, ROOT, data] and data > ROOT
    def write(sector): return {"inject-error.0.event": "none", "inject-error.0.iotype": "write", "inject-error.0.sector": sector}
    flush = {"inject-error.0.event": "none", "inject-error.0.iotype": "flush"}
    # El segundo FLUSH es el que sigue a la cuarta escritura, que activa la regla. Con
    # suceso «none» no valdría: QEMU la decide al abrir el disco.
    count = {f"set-state.{i}.{k}": v for i in range(3) for k, v in (("event", "pwritev"), ("state", i+1), ("new_state", i+2))}
    return (("datos", write(data), 1, False), ("primera FAT", write(1), 1, False), ("segunda FAT", write(1+FAT_SECTORS), 1, False),
            ("primer FLUSH", flush, 4, False), ("directorio", write(ROOT), 1, False),
            ("segundo FLUSH", {**flush, "inject-error.0.event": "pwritev", "inject-error.0.state": 4, **count}, 4, True))


def run(kernel, memory, image, faults, kind):
    with tempfile.TemporaryDirectory(prefix="nano-fault-") as work:
        qmp, shot, output = Path(work)/"qmp", Path(work)/"shot.ppm", bytearray()
        proc = subprocess.Popen(command(kernel, memory, image, qmp=qmp, faults=faults), stdin=subprocess.DEVNULL,
                                stdout=subprocess.PIPE, stderr=subprocess.STDOUT, bufsize=0)
        def until(pattern):
            deadline = time.monotonic()+20
            while not re.search(pattern, output):
                if time.monotonic() > deadline: raise RuntimeError(f"timeout: {pattern!r}")
                if select.select([proc.stdout], [], [], .1)[0]:
                    data = os.read(proc.stdout.fileno(), 4096)
                    if not data: raise RuntimeError("QEMU terminó")
                    output.extend(data)
                    if b"BOOT ERROR" in output or b"FATAL EXCEPTION" in output: raise RuntimeError("error del kernel")
        try:
            until(rb"APPS: frame=1 rect=.*\n")
            with socket.socket(socket.AF_UNIX) as sock:
                sock.settimeout(8); sock.connect(str(qmp))
                with sock.makefile("rwb") as stream:
                    def execute(name, args=None):
                        stream.write(json.dumps({"execute": name, "arguments": args or {}}).encode()+b"\n"); stream.flush()
                        while True:
                            reply = json.loads(stream.readline())
                            if "error" in reply: raise RuntimeError(reply)
                            if "return" in reply: return
                    stream.readline(); execute("qmp_capabilities")
                    text = ORIGINAL.decode().rstrip()[:-1]
                    screens = [("backspace", text, "F2 SAVE / BACKSPACE"), ("x", text+"X", "F2 SAVE / BACKSPACE"), ("f2", text+"X", "SAVE ERROR")]
                    for n, (name, line, status) in enumerate(screens, 2):
                        for down in (True, False): execute("input-send-event", {"events": key(name, down)})
                        until(rb"APPS: frame=%d rect=.*\n" % n)
                        wanted = expected([line, "", status], ["0", "", "C CLEAR"], ["> WELCOME.TXT", "  NOTE.TXT", "F5 REFRESH / ENTER"], 0, (4, 26))
                        for _ in range(20):
                            execute("screendump", {"filename": str(shot)})
                            if ppm(shot) == wanted: break
                            time.sleep(.05)
                        else: raise RuntimeError(f"pantalla {n}: no muestra {status!r}")
                    for down in (True, False): execute("input-send-event", {"events": key("esc", down)})
            until(rb"NANO_PERSIST_TIMER_OK")
            # Un solo fallo: el driver no vuelve a tocar el disco, y las páginas se devuelven.
            assert re.findall(rb"BLOCK: request failed kind=(\d) reason=(\w+)", output) == [(b"%d" % kind, b"BlockIo")], bytes(output)
            assert re.search(rb"PERSIST: initial=(\d+)", output)[1] == re.search(rb"PERSIST: restored=(\d+)", output)[1]
        except Exception:
            print(output.decode("ascii", errors="replace"))
            raise
        finally:
            proc.kill(); proc.wait()


def smoke(kernel, memory):
    with tempfile.TemporaryDirectory(prefix="nano-fault-") as work:
        image = Path(work)/"fat.img"; make(image)
        before = image.read_bytes()
        for name, faults, kind, published in cases(before, saved_note(before, NEW_NOTE)):
            image.write_bytes(before)
            run(kernel, memory, image, faults, kind)
            root = slice(ROOT*SECTOR, (ROOT+1)*SECTOR)
            assert (image.read_bytes()[root] != before[root]) == published, name
            # El siguiente arranque ve la versión entera que quedó; si es la vieja, la guarda.
            session(kernel, memory, image, "reboot" if published else "write")
            print(f"PERSIST FAULT OK: {name}")


if __name__ == "__main__":
    smoke(sys.argv[1], sys.argv[2])
