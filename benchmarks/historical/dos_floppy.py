"""Arreglos del controlador de disquete de la beta multitarea de MS-DOS para QEMU.

Su IBMBIO.COM no usa la BIOS: gobierna el controlador uPD765 por su cuenta, y en QEMU
falla dos veces antes de leer el primer sector:

1. Tras reiniciar el controlador no envía SENSE INTERRUPT. QEMU deja la IRQ 6 activa hasta
   recibirlo, así que el recalibrado siguiente no produce otro flanco y se agota la espera.
2. Pide 250 kb/s. QEMU solo sirve los discos de 360 KB a 300 kb/s, como una unidad de
   1,2 MB, y contesta «falta la marca de dirección».

Se cambian 22 bytes en la copia desechable; la imagen publicada queda intacta. No se toca
el cálculo ni el sistema de ficheros, solo cómo se habla con el controlador.
"""

SIZE = 368640
BASE = 0x1800  # posición de IBMBIO.COM, contiguo, en la imagen fijada por SHA-256
CAVE = 0x1540  # texto «Insert diskette for drive…», solo para equipos de una unidad

# (posición en IBMBIO.COM, original, nuevo)
PATCHES = (
    # mov dx,3F7h; mov al,2 (250 kb/s) -> mov al,1 (300 kb/s)
    (0x17F6, bytes.fromhex("baf703b002ee"), bytes.fromhex("baf703b001ee")),
    # Fin del reinicio: or al,0Ch; mov [cs:0F86h],al; out dx,al; ret -> jmp CAVE
    (0x1D4C, bytes.fromhex("0c0c2ea2860feec3"), bytes.fromhex("e9f1f7a2860feec3")),
    # Lo mismo, y cuatro veces SENSE INTERRUPT (una por unidad) con la rutina que ya existe
    (CAVE, b"Insert diskette fo",
     bytes.fromhex("0c0c2ea2860fee" "b90400" "51" "e81c08" "59" "e2f9" "c3")),
)


def repair(image):
    """Copia arreglada. Rechaza cualquier imagen que no tenga los bytes esperados."""
    if len(image) != SIZE:
        raise ValueError("unexpected DOS floppy size")
    fixed = bytearray(image)
    for offset, old, new in PATCHES:
        at = BASE + offset
        if len(old) != len(new) or bytes(fixed[at:at + len(old)]) != old:
            raise ValueError(f"unexpected IBMBIO.COM bytes at {offset:#x}")
        fixed[at:at + len(new)] = new
    return bytes(fixed)
