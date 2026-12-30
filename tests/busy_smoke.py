"""Con una aplicación que no se bloquea nunca, las demás siguen respondiendo y se cierra bien."""
import json
import os
from pathlib import Path
import re
import select
import socket
import statistics
import subprocess
import sys
import tempfile
import time

from apps_smoke import expected
from desktop_smoke import key
from gfx_smoke import ppm
from make_fat16 import make, saved_note
from persistent_smoke import command

TICK_MS = 100


def session(kernel):
    with tempfile.TemporaryDirectory(prefix="nano-busy-") as work:
        work = Path(work)
        image, qmp, shot = work / "disk.img", work / "qmp.sock", work / "shot.ppm"
        make(image)
        original = image.read_bytes()
        output = bytearray()
        proc = subprocess.Popen(command(kernel, 32, image, qmp=qmp), stdin=subprocess.PIPE,
                                stdout=subprocess.PIPE, stderr=subprocess.STDOUT, bufsize=0)

        def until(pattern, timeout=20):
            end = time.monotonic() + timeout
            while not (match := re.search(pattern, output)):
                assert time.monotonic() < end, f"sin respuesta: {pattern!r}"
                if select.select([proc.stdout], [], [], 0.05)[0]:
                    data = os.read(proc.stdout.fileno(), 4096)
                    assert data, "QEMU terminó"
                    output.extend(data)
            return match

        try:
            until(rb"APPS: frame=1 rect=")
            with socket.socket(socket.AF_UNIX) as sock:
                sock.settimeout(8)
                sock.connect(str(qmp))
                stream = sock.makefile("rwb")
                stream.readline()

                def execute(name, **args):
                    stream.write(json.dumps({"execute": name, "arguments": args}).encode() + b"\n")
                    stream.flush()
                    while True:
                        reply = json.loads(stream.readline())
                        assert "error" not in reply, reply
                        if "return" in reply:
                            return

                def press(*names):
                    execute("input-send-event", events=[e for n in names for d in (True, False) for e in key(n, d)])

                frames = 1

                def shown(name):
                    nonlocal frames
                    frames += 1
                    time.sleep(0.03)  # que la aplicación ocupada recupere la CPU
                    begin = time.monotonic()
                    press(name)
                    until(rb"APPS: frame=%d rect=[^\n]*\n" % frames)
                    return (time.monotonic() - begin) * 1000

                execute("qmp_capabilities")
                shown("tab")
                press("f9")  # la calculadora contesta sin cambios y empieza a girar
                time.sleep(0.3)
                shown("tab")
                shown("tab")
                waits = [shown(name) for _ in range(8) for name in ("backspace", "x")]
                shown("f2")
                execute("screendump", filename=str(shot))
                wanted = expected(["ORIGINAL NOTX", "", "SAVED NOTE.TXT"], ["0", "", "C CLEAR"],
                                  ["> WELCOME.TXT", "  NOTE.TXT", "F5 REFRESH / ENTER"], 0, (4, 26))
                assert ppm(shot) == wanted, "pantalla distinta"
                # Una ráfaga supera el tope de favores y no pierde ni una tecla.
                press(*["left"] * 20)
                press("esc")
                until(rb"NANO_PERSIST_OK")
            # El cierre no depende de que la aplicación ocupada coopere.
            until(rb"NANO_PERSIST_TIMER_OK")
            initial = until(rb"PERSIST: initial=(\d+)")[1]
            assert until(rb"PERSIST: restored=(\d+)")[1] == initial
            until(rb"APPS: reap id=3 frames=\d+ closed=0 dropped=\d+ esr=0x0+ far=0x0+")
            assert int(until(rb"preemptions=(\d+)")[1]) > 0
        except BaseException:
            print(output.decode(errors="replace"))
            raise
        finally:
            proc.kill()
            proc.wait()
        assert image.read_bytes() == saved_note(original, b"ORIGINAL NOTX")
        # Cada tecla cuesta un par de ms. Si esperase al turno, serían decenas.
        assert statistics.median(waits) < TICK_MS / 2, waits
        print(f"BUSY OK: {len(waits)} teclas, mediana {statistics.median(waits):.1f} ms, máximo {max(waits):.1f} ms")


if __name__ == "__main__":
    session(sys.argv[1])
