"""Escritorio integrado: QMP, comparación de píxeles y disco completo."""
import base64
import hashlib
import json
import os
from pathlib import Path
import re
import select
import socket
import struct
import subprocess
import sys
import tempfile
import threading
import time

from apps_smoke import expected
from compact_dtb import generate
from desktop_smoke import key
from gfx_smoke import WIDTH, HEIGHT, ppm, png
from make_fat16 import make, saved_note, ORIGINAL, FAT_SECTORS

NEW_NOTE = b"ORIGINAL NOTX"
# Sesión de varias líneas sobre NEW_NOTE y nota que llena el editor.
LINES_NOTE = b"ORIGINAL NOTX\nAB"
FULL_NOTE = b"".join(b"LINE %03d\n" % i for i in range(445))[:4000]
FULL_SAVED = FULL_NOTE[:-1]+b"X"
LINES = 14 # filas de texto del editor

# Sondas que publican sin notificar: al activar ioeventfd, QEMU se notifica solo
# y con el host cargado podía completar la petición antes del plazo.
NO_KICK = ["-global","virtio-mmio.ioeventfd=off"]


def command(kernel, memory, image, readonly=False, qmp=None, display="none", iops=0, log=True, faults=None):
    image = Path(image)
    if not image.is_file() or image.is_symlink():
        raise ValueError("solo imagen regular desechable")
    if not isinstance(iops,int) or iops<0: raise ValueError("iops inválido")
    # «512K»: imagen baja, que necesita el DTB sin relleno.
    low=str(memory).endswith("K")
    throttle=f",iops={iops}" if iops else ""
    source=f"file={image}"
    if faults:
        # Errores de disco del propio QEMU (blkdebug); {opción: valor}.
        source=f"file.driver=blkdebug,file.image.driver=file,file.image.filename={image}"
        source+="".join(f",file.{name}={value}" for name,value in faults.items())
    args = ["qemu-system-aarch64","-machine","virt-8.2,virtualization=off,secure=off,gic-version=2",
            "-cpu","cortex-a53","-smp","1","-m",memory if low else f"{memory}M","-nic","none",
            "-global","virtio-mmio.force-legacy=false",
            "-device","virtio-gpu-device","-device","virtio-keyboard-device","-device","virtio-mouse-device",
            "-drive",f"if=none,id=persist,format=raw,cache=writeback,readonly={'on' if readonly else 'off'},{source}{throttle}",
            "-device","virtio-blk-device,drive=persist","-monitor","none","-serial","stdio","-no-reboot",
            "-kernel",str(kernel)]
    if low:
        args += ["-dtb",str(generate(image.with_suffix(".dtb")))]
    if log:
        args += ["-append","log"]
    if display is not None:
        args += ["-display", display]
    if qmp is not None:
        args += ["-qmp",f"unix:{qmp},server=on,wait=off"]
    return args


def phases(mode):
    original = ORIGINAL if mode=="write" else NEW_NOTE
    text = original.decode().rstrip()
    editor = [text,"","F2 SAVE / BACKSPACE"]
    caret = None
    if mode=="full":
        # Se abre por el final, con todas las filas ocupadas.
        rows=FULL_NOTE.decode().split("\n")
        editor[:2] = rows[-LINES:]
    calc = ["0","","C CLEAR"]
    files = ["> WELCOME.TXT","  NOTE.TXT","F5 REFRESH / ENTER"]
    focus = 0
    lost = False
    editor_lost = False
    def state():
        return expected(editor,calc,files,focus,(4,26),lost,editor_lost,caret)
    yield None,state()
    if mode=="write":
        editor[0] = text[:-1]
        yield "backspace",state()
        editor[0] = NEW_NOTE.decode().rstrip()
        yield "x",state()
        editor[2] = "SAVED NOTE.TXT"
        yield "f2",state()
    elif mode=="readonly":
        editor[0] = text[:-1]
        yield "backspace",state()
        editor[2] = "SAVE ERROR"
        yield "f2",state()
    elif mode=="lines":
        # Intro, escribir, moverse e insertar en medio, con el cursor a la vista.
        caret=(1,0)
        yield "ret",state()
        editor[1],caret="B",None
        yield "b",state()
        caret=(1,0)
        yield "left",state()
        editor[1],caret="AB",(1,1)
        yield "a",state()
        caret=(0,1)
        yield "up",state()
        caret=(0,13)
        yield "end",state()
        editor[2]="SAVED NOTE.TXT"
        yield "f2",state()
    elif mode=="full":
        editor[-1]="NOTE FULL"
        yield "x",state()
        editor[-2:]=[rows[-1][:-1],"F2 SAVE / BACKSPACE"]
        yield "backspace",state()
        editor[-2]+="X"
        yield "x",state()
        editor[-1]="SAVED NOTE.TXT"
        yield "f2",state()
        # Subir hasta arriba y una más: cambian todas las filas a la vez.
        for row in reversed(range(LINES-1)):
            caret=(row,len(rows[-1]))
            yield "up",state()
        editor[:-1]=rows[-LINES-1:-1]
        yield "up",state()
    elif mode=="reboot":
        editor[:] = ["CLIENT LOST","",""]
        editor_lost=True
        yield "f9",state()
    else:
        raise ValueError(mode)
    focus=1
    yield "tab",state()
    if mode=="write":
        lost=True
        calc[:] = ["CLIENT LOST","",""]
        yield "f10",state()
    focus=2
    yield "tab",state()
    files[:2] = ["  WELCOME.TXT","> NOTE.TXT"]
    yield "down",state()
    preview = {"lines":LINES_NOTE,"full":FULL_SAVED}.get(mode,NEW_NOTE)[:20]
    files[:] = ["NOTE.TXT",preview.decode().replace("\n"," "),"F5 BACK TO FILES"]
    yield "ret",state()


def process_cpu_ticks(pid):
    fields=Path(f"/proc/{pid}/stat").read_text().rsplit(") ",1)[1].split()
    return int(fields[11])+int(fields[12])


def session(kernel,memory,image,mode,iops=0,measure=False):
    with tempfile.TemporaryDirectory(prefix="nano-persistent-qmp-") as work:
        qmp=str(Path(work)/"qmp.sock")
        host_begin=time.monotonic_ns()
        proc=subprocess.Popen(command(kernel,memory,image,mode=="readonly",qmp,iops=iops),
                              stdin=subprocess.PIPE,stdout=subprocess.PIPE,stderr=subprocess.STDOUT,bufsize=0)
        output=bytearray()
        first_frame=None
        cpu_begin=process_cpu_ticks(proc.pid) if measure else 0
        def until(pattern):
            deadline=time.monotonic()+20
            while True:
                match=re.search(pattern,output)
                if match:
                    return match
                if time.monotonic()>=deadline or len(output)>65536:
                    raise RuntimeError(f"timeout {mode}: {pattern!r}")
                if select.select([proc.stdout],[],[],0.1)[0]:
                    data=os.read(proc.stdout.fileno(),4096)
                    if not data:
                        raise RuntimeError("QEMU ended")
                    output.extend(data)
                    if b"BOOT ERROR" in output or b"FATAL EXCEPTION" in output:
                        raise RuntimeError("kernel error")
        screens=0
        try:
            if mode=="corrupt":
                until(rb"PERSIST: mount rejected=FatMirror")
                until(rb"NANO_PERSIST_REJECT_OK")
                assert b"APPS: contexts=" not in output
            else:
                until(rb"PERSIST: mounted files=4")
                until(rb"APPS: frame=1 rect=")
                if measure:
                    first_frame={"host_ms":(time.monotonic_ns()-host_begin)/1e6,
                                 "host_cpu_ms":(process_cpu_ticks(proc.pid)-cpu_begin)*1000/os.sysconf("SC_CLK_TCK")}

                with socket.socket(socket.AF_UNIX) as sock:
                    sock.settimeout(8)
                    sock.connect(qmp)
                    with sock.makefile("rwb") as stream:
                        assert "QMP" in json.loads(stream.readline())
                        def execute(name,args=None):
                            msg={"execute":name}
                            if args is not None: msg["arguments"]=args
                            stream.write(json.dumps(msg).encode()+b"\n")
                            stream.flush()
                            while True:
                                result=json.loads(stream.readline())
                                if "error" in result: raise RuntimeError(result)
                                if "return" in result: return result["return"]
                        def press(name):
                            execute("input-send-event",{"events":key(name,True)})
                            execute("input-send-event",{"events":key(name,False)})
                        execute("qmp_capabilities")
                        for n,(action,reference) in enumerate(phases(mode),1):
                            if action: press(action)
                            match=until(rb"APPS: frame="+str(n).encode()+rb" rect=(\d+),(\d+),(\d+),(\d+) bytes=(\d+)\r?\n")
                            x,y,w,h,transferred=map(int,match.groups())
                            assert 0<=x<WIDTH and 0<=y<HEIGHT and 0<w<=WIDTH-x and 0<h<=HEIGHT-y
                            assert 0<transferred<=4*w*h and transferred%4==0
                            if n==1: assert transferred==4*WIDTH*HEIGHT
                            path=str(Path(work)/f"frame{n}.ppm")
                            for _ in range(10):
                                execute("screendump",{"filename":path})
                                data=ppm(path)
                                if data==reference: break
                                time.sleep(0.1)
                            else:
                                i=next(i for i,(a,b) in enumerate(zip(data,reference)) if a!=b)//3
                                raise RuntimeError(f"{mode} screen {n} {action}: difference at {(i%WIDTH,i//WIDTH)}")
                            screens+=1
                            print(f"PERSIST SCREEN {mode} {n}: sha256={hashlib.sha256(data).hexdigest()}")
                            if mode=="write" and str(memory)=="32" and n==9:
                                print("PERSIST_PNG_BASE64: "+base64.b64encode(png(data)).decode())
                        press("esc")
                        until(rb"NANO_PERSIST_OK")
                        # La memoria compartida ya volvió al asignador: ningún
                        # dispositivo puede seguir activo, y lo dice QEMU.
                        devices=execute("x-query-virtio")
                        assert len(devices)==4,devices
                        for device in devices:
                            status=execute("x-query-virtio-status",{"path":device["path"]})["status"]
                            assert not status["statuses"] and not status.get("unknown-statuses"),(device,status)
            until(rb"NANO_PERSIST_TIMER_OK")
            start=until(rb"PERSIST: initial=(\d+) ro=(\d+)")
            end=until(rb"PERSIST: restored=(\d+) reads=(\d+) writes=(\d+) flushes=(\d+)")
            assert int(start[1])==int(end[1])
            assert int(start[2])==(mode=="readonly")
            # Guardar: datos (de siete en siete sectores), dos FAT, directorio y liberar
            # en las dos FAT; dos FLUSH.
            data_writes={"write":1,"lines":1,"full":2}.get(mode)
            assert (int(end[3]),int(end[4]))==((data_writes+5,2) if data_writes else (0,0))
            # Montar son cuatro lecturas y cada nota abierta, una por cada siete sectores;
            # guardar añade buscar sitio, la FAT (una vez, para enlazar y liberar) y el directorio.
            assert int(end[2])=={"corrupt":4,"write":9,"lines":9,"full":10}.get(mode,5)
            if mode!="corrupt":
                # Franja y órdenes, más la página de colas.
                dma_pages=5 if "tiny" in Path(kernel).name else 9
                gpu=until(rb"APPS: dma_pages=%d initial=(\d+)" % dma_pages)
                private=until(rb"APPS: contexts=4 private_pages=(\d+) mailbox=(\d+) free=(\d+)")
                restored=until(rb"APPS: restored=(\d+)")
                summary=until(rb"APPS: private_restored=(\d+) messages=(\d+) blocked=(\d+) switches=(\d+) preemptions=(\d+) denied=(\d+) bad_ptr=(\d+) faults=(\d+) files=(\d+)")
                assert int(gpu[1])+1==int(start[1]) and int(restored[1])==int(gpu[1])
                assert int(private[1])==9
                assert int(private[3])+int(private[1])+dma_pages==int(gpu[1])
                assert int(summary[1])==int(private[3])+int(private[1])
                # En IRQ el trabajo puede terminar antes del próximo tick; no
                # exigir una preempción accidental. El reloj se prueba al salir.
                if b"INPUT: irq" in output:
                    irq=until(rb"INPUT: summary keyboard_irq=(\d+) mouse_irq=(\d+) empty_irq=(\d+) polls=(\d+) waits=(\d+) timer_only=(\d+) events=(\d+)")
                    assert int(irq[1])>0 and int(irq[7])>0
                else:
                    assert int(summary[5])>=1
                assert int(summary[6])>=14 and int(summary[7])>=6 and int(summary[9])==4
                assert int(summary[8])==(mode in ("write","reboot"))
                probe=until(rb"PERSIST: vfs_calls=(\d+) denied=(\d+) fault=(\d+) range=(\d+)")
                assert int(probe[2]) >= (2 if mode=="readonly" else 1)
                assert int(probe[3]) >= (2 if mode=="write" else 1)
                assert int(probe[4]) >= (2 if mode=="write" else 1)
                for ident in (1,2,3,4):
                    is_fault=(mode=="write" and ident==3) or (mode=="reboot" and ident==2)
                    closed=1 if mode=="reboot" and ident==2 else 0
                    record=until(rb"APPS: reap id="+str(ident).encode()+rb" frames=\d+ closed="+str(closed).encode()+rb" dropped=\d+ (exit=\d+|esr=0x[0-9a-f]+ far=0x[0-9a-f]+)")
                    if is_fault:
                        assert b"esr=" in record[1] and record[1].endswith(b"a000000")
                    else:
                        assert record[1]==b"exit=0"
            print(f"PERSIST BOOT OK: {memory} MiB {mode}, screens={screens} reads={int(end[2])} writes={int(end[3])} flushes={int(end[4])}")
            if measure:
                return {"serial":bytes(output),"captures":screens,"first_frame":first_frame,
                        "host_ms":(time.monotonic_ns()-host_begin)/1e6,
                        "host_cpu_ms":(process_cpu_ticks(proc.pid)-cpu_begin)*1000/os.sysconf("SC_CLK_TCK"),
                        "host_tick_hz":os.sysconf("SC_CLK_TCK")}
        finally:
            proc.terminate()
            try:
                proc.wait(timeout=3)
            except subprocess.TimeoutExpired:
                proc.kill()
                proc.wait()
            print(output.decode("ascii",errors="replace"))


def quiet(kernel,memory,image):
    """Arranque sin `-append log`: primera pantalla correcta y solo el saludo por la serie."""
    _,wanted=next(iter(phases("readonly")))
    with tempfile.TemporaryDirectory(prefix="nano-quiet-qmp-") as work:
        qmp,frame=Path(work)/"qmp.sock",Path(work)/"frame.ppm"
        with (Path(work)/"serial").open("w+b") as serial, \
             subprocess.Popen(command(kernel,memory,image,True,qmp,log=False),stdin=subprocess.PIPE,stdout=serial,stderr=subprocess.STDOUT) as proc:
            try:
                deadline=time.monotonic()+20
                while not qmp.exists():
                    if time.monotonic()>deadline: raise RuntimeError("sin QMP")
                    time.sleep(.05)
                with socket.socket(socket.AF_UNIX) as sock:
                    sock.settimeout(8);sock.connect(str(qmp))
                    with sock.makefile("rwb") as stream:
                        def execute(name,args=None):
                            stream.write(json.dumps({"execute":name,"arguments":args or {}}).encode()+b"\n");stream.flush()
                            while True:
                                reply=json.loads(stream.readline())
                                if "error" in reply: raise RuntimeError(reply)
                                if "return" in reply: return
                        stream.readline();execute("qmp_capabilities")
                        while True:
                            execute("screendump",{"filename":str(frame)})
                            try:
                                if ppm(frame)==wanted: break
                            except ValueError: pass # 640x480 hasta que el invitado fija el modo
                            if time.monotonic()>deadline: raise RuntimeError("sin primera pantalla")
                            time.sleep(.05)
                time.sleep(.1)
            finally:
                proc.kill()
            serial.seek(0);output=serial.read()
        assert output==b"NanoOS 0.1 | AArch64 / Zig\r\n",output


def quiet_error(kernel,memory,image):
    """Sin `-append log` un fallo se sigue viendo."""
    with subprocess.Popen(command(kernel,memory,image,log=False),stdin=subprocess.PIPE,stdout=subprocess.PIPE,stderr=subprocess.STDOUT) as proc:
        watchdog=threading.Timer(20,proc.kill)
        watchdog.start()
        try:
            for line in proc.stdout:
                if line==b"PERSIST: mount rejected=FatMirror\r\n": return
            raise RuntimeError("fallo silencioso")
        finally:
            watchdog.cancel()
            proc.kill()


def smoke(kernel,memory):
    with tempfile.TemporaryDirectory(prefix="nano-persistent-") as work:
        image=Path(work)/"fat.img"
        make(image)
        original=image.read_bytes()
        session(kernel,memory,image,"write")
        desired=saved_note(original,NEW_NOTE)
        assert image.read_bytes()==desired
        session(kernel,memory,image,"reboot")
        assert image.read_bytes()==desired
        session(kernel,memory,image,"readonly")
        assert image.read_bytes()==desired
        quiet(kernel,memory,image)
        assert image.read_bytes()==desired
        for mode,before,after in (("lines",desired,LINES_NOTE),("full",saved_note(desired,FULL_NOTE),FULL_SAVED)):
            other=Path(work)/f"{mode}.img"
            other.write_bytes(before)
            session(kernel,memory,other,mode)
            assert other.read_bytes()==saved_note(before,after)
        corrupt=Path(work)/"corrupt.img"
        make(corrupt)
        broken=bytearray(corrupt.read_bytes())
        struct.pack_into("<H",broken,(1+FAT_SECTORS)*512+4,0xffff)
        corrupt.write_bytes(broken)
        session(kernel,memory,corrupt,"corrupt")
        quiet_error(kernel,memory,corrupt)
        assert corrupt.read_bytes()==broken
        print(f"PERSIST OK: {memory if str(memory).endswith("K") else f"{memory} MiB"}, SHA256={hashlib.sha256(desired).hexdigest()}")


if __name__=="__main__":
    smoke(sys.argv[1],sys.argv[2])
