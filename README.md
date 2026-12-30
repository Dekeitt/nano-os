# NanoOS

**Un sistema operativo mínimo para AArch64, escrito en Zig.**

Inspirado en la filosofía educativa de Nand2Tetris y la sencillez de KolibriOS, NanoOS se construye desde cero, por hitos acumulativos. No hereda un kernel de otro proyecto ni intenta reproducir su interfaz.

## Estado

**Hitos 01–24 y 26 verificados.** El estado actual está respaldado por [CI #152](https://github.com/Dekeitt/nano-os/actions/runs/52356916262). En la fase inicial, [CI #58](https://github.com/Dekeitt/nano-os/actions/runs/52132369069) pasa 32 pruebas Python, 52 Zig, 56/56 pasos en ambos modos y dieciocho arranques QEMU. Kernel AArch64 Zig 0.15.2: PMM, MMU EL1, cachés, protección, heap, reloj con IRQ, multitarea preventiva EL1, EL0, SVC, ELF64 estático y VFS temporal. Los cuatro probes conservan hitos anteriores y ejecutan el ELF seis veces: dos exit 23, cuatro abortos, ocho rollback de reservas, dos ELF rechazados, recuperación de ocho marcos por ejecución y ocho descriptores cerrados en total; quedan cuatro archivos en RAM y cero handles. Consulta [Actions](../../actions) y [bitácora](docs/bitacora.md).

| Medición (ReleaseSmall) | Hito 01 | Hito 02 | Hito 03 | Hito 04 normal | Hito 05 normal | Hito 06 normal | Hito 07 normal (CI #32) | Hito 08 normal (CI #36) | Hito 09 normal (CI #41) | Hito 10 normal (CI #45) |
|---|---:|---:|---:|---:|---:|---:|---:|---:|---:|---:|
| Archivo ELF | 8.744 B | 16.888 B | 25.096 B | 25.104 B | 25.104 B | 25.120 B | 25.120 B | 25.120 B | 25.120 B | 25.120 B |
| Suma memoria PT_LOAD, incluida pila | 16.897 B | 23.587 B | 36.164 B | 38.832 B | 39.024 B | 40.416 B | 40.692 B | 40.692 B | 40.860 B | 40.860 B |
| RAM configurada en la VM | 32 MiB | 32 MiB | 32/64 MiB | 32/64 MiB en pruebas; 32 MiB normal | 32/64 MiB en pruebas; 32 MiB normal | 32/64 MiB en pruebas; 32 MiB normal | 32/64 MiB en pruebas; 32 MiB normal | 32/64 MiB en pruebas; 32 MiB normal | 32/64 MiB en pruebas; 32 MiB normal | 32/64 MiB en pruebas; 32 MiB normal |

El arranque normal usa seis páginas PMM de tablas (24 KiB); el ELF de pruebas usa ocho (32 KiB) y un marco de prueba adicional (4 KiB). Hasta H22, el DTB de 1 MiB permanecía reservado sin traducción; H23 conserva solo la guarda y reservas reales y recupera 255 páginas en QEMU directo. Los bitmaps ocupan 4096 bytes estáticos de BSS. La tabla de vectores ocupa 2048 bytes y cada excepción reserva un frame de 816 bytes. El temporizador funciona a 10 Hz nominales.

El heap reserva páginas de forma perezosa: 0 marcos iniciales, cabecera de 80 B por página usada, granularidad de 16 B y máximo de 4016 B por objeto con alineación de 16 B. Se verifican seis arranques y recuperación exacta de memoria. El ELF normal todavía no tiene clientes del heap; las autopruebas viven en el ELF separado.

Scheduler round robin uniprocesador: tabla fija de tres entradas, un hilo boot y hasta dos trabajadores de EL1, pila contigua de dos marcos (8 KiB) por trabajador. Se restauran frames por dirección tras finalizar EOI del GIC, sin asignar memoria en IRQ. Normal: un único hilo boot, 0 páginas dinámicas de pila. Probe: dos hilos, seis cambios, dos quanta por trabajador, contabilidad de las cuatro páginas restaurada; después se ejecuta la prueba EL0.

EL0 (hasta el hito 34; desde el 35, [ventana en TTBR1](docs/37-user-window.md)): rama temporal L1[3] con código RO/X, datos y pila RW/NX; tres hojas, huecos inválidos, cuatro marcos dinámicos (2 tablas + 2 datos), todos recuperados después de TLBI. Siete abortos reales desde EL0, IRQ del reloj en EL0, regreso controlado a EL1 y otra IRQ posterior. Solo el probe contiene ambos programas originales, el protocolo SVC privado y la ruta SVC experimental probada; el normal no asigna la ventana.

ABI experimental v1: SVC #0, info/write/exit, validación de rangos completos y traducciones EL0, copia acotada a 256 B, UART cruda con progreso parcial/EAGAIN y salida controlada. Segundo programa EL0 en el probe y plataforma uniprocesador; no cambia el protocolo privado anterior. Probe ReleaseSmall: 54.024 B ELF, 67.028 B PT_LOAD; 7909/16101 páginas libres con 32/64 MiB, antes y después del contexto. Normal: 25.120 B ELF / 40.692 B PT_LOAD, sin crecimiento frente al hito 07 (no incluye las rutas sin referencias). Resultados: [hito 08](docs/08-syscalls.md).

Cargador ELF64 y ciclo de vida de un único proceso activo: se crea un ELF Zig independiente (`hello.elf`), se carga desde bytes embebidos en el probe, se verifican segmentos RX/R/RW-NX, BSS cero, pila y validación de syscalls; exit y aborto terminan el proceso y el reaper limpia la rama y recupera las páginas. El ELF normal sigue sin procesos ejecutados al arrancar: 25.120 B ELF / 40.860 B PT_LOAD (+168 B), 7919 páginas libres con 32 MiB. Probe ReleaseSmall 78.616 B / 95.168 B; aplicación utiliza 8 marcos (32 KiB: 6 hojas, 2 tablas), todos recuperados. [Hito 09](docs/09-procesos.md).

VFS temporal: raíz plana, 4 nodos × 512 B, 4 descriptores por proceso; open/close/read y write a FD archivo. Copia de usuario transaccional (RW en destino, validar todas las hojas antes de copiar), cierre automático al salir o abortar, datos conservados en RAM entre procesos. Almacén 2192 B y tabla 24 B por proceso; sin asignación PMM adicional para el almacén, sin disco persistente. Normal ReleaseSmall 25.120 B / 40.860 B sin cambios; probe 82.712 B / 102.276 B. Los ocho marcos dinámicos del ELF se recuperan. [Hito 10](docs/10-vfs.md).

Shell interactiva (hito 11, verificada): `zig build shell` inicia un perfil independiente con shell EL0, editor de 96 bytes, help/ls/cat/sysinfo/run demo/exit, VFS persistente solo en RAM y reemplazo secuencial de procesos. La imagen se instala con `zig build shell-image`. El perfil normal ReleaseSmall conserva 25.120 B ELF / 40.860 B PT_LOAD. El perfil shell tiene 66.120 B ELF / 83.400 B PT_LOAD; usa siete marcos para shell o seis para demo, recuperados exactamente en las cuatro sesiones QEMU. [Hito 11](docs/11-shell.md).

IPC experimental (hito 12, verificado): perfil independiente `nano-ipc.elf`, dos contextos EL0 privados, colas fijas, receive bloqueante, preempción por IRQ y grant de página compartida RW/R revocable. ReleaseSmall 57.912 B ELF / 80.220 B PT_LOAD; dos ramas privadas de 6 marcos cada una y grant de 1 marco (52 KiB en total), íntegramente recuperados. Mailboxes 328 B y dos slots de 1936 B cada uno, dentro de PT_LOAD. El perfil mínimo conserva tamaño exacto ReleaseSmall. [Hito 12](docs/12-ipc.md).

Gráficos experimentales (hito 13, verificado): perfil independiente `nano-gfx.elf`, rasterizador Zig XRGB8888, VirtIO GPU 2D MMIO, 320×240 y dirty rectangle. `zig build graphics` inicia la escena, n/q por serie actualizan/liberan; `zig build graphics-image` instala la imagen. ReleaseSmall 37.408 B ELF / 50.512 B PT_LOAD, 76 marcos dinámicos recuperados, ocho capturas QMP exactas; kernel mínimo sin crecimiento. [Hito 13](docs/13-graficos.md).

![Captura real QEMU del perfil gráfico](docs/capturas/hito-13-qemu.png)

Escritorio original (hito 14, verificado): `zig build desktop` arranca el compositor ELF EL0 con dos ventanas, ratón, teclado y repintado parcial. `zig build desktop-image` instala el perfil separado. ReleaseSmall 62.016 B ELF / 79.876 B PT_LOAD, 84 páginas dinámicas (336 KiB) recuperadas; 28 capturas QMP exactas. El mínimo no crece. [Hito 14](docs/14-ventanas.md).

![Captura real QEMU del escritorio EL0](docs/capturas/hito-14-qemu.png)

Aplicaciones gráficas (hito 15, verificado): `zig build apps` arranca cuatro ELF aislados: compositor, editor de texto, calculadora y explorador del RAM disk. IPC estrella de tres canales privados, permisos por rol, preempción y reaper selectivo. `zig build apps-image` instala el perfil. ReleaseSmall 111.216 B ELF / 138.204 B PT_LOAD, 103 marcos dinámicos (412 KiB) recuperados; 80 capturas QMP exactas; seis perfiles anteriores sin cambio en ReleaseSmall. [Hito 15](docs/15-aplicaciones.md).

Editor de 14 filas y 24 columnas (hito 34), con rutinas medidas en ARM64 real. [Hito 34](docs/36-bigger-editor.md).

![Captura real de QEMU con el editor ampliado](docs/capturas/hito-34-qemu.png)

Cola de IPC y guardados (hito 36): el pico de IPC de 64 B era un error del benchmark, y guardar la nota llena pasa de 19 a 12 operaciones de disco. [Hito 36](docs/38-ipc-tail-grouped-saves.md).

Guardado y referencia de IPC: con el anfitrión libre ningún guardado pasa de 10 ms. [Medición 39](docs/39-save-tail.md).

Fallos de disco y campañas (hito 37): si el disco falla al guardar, el editor lo dice y el archivo queda entero. Comparativas con RTOS, DekeOS, CTSS y MS-DOS. [Hito 37](docs/40-disk-faults-and-campaigns.md).

Escritorio bajo carga (hito 38): una aplicación que no se bloquea ya no deja sin teclado a las demás, guardar gasta tres peticiones menos y `zig build persistent-tiny-image` funciona con 196 KiB de RAM. [Hito 38](docs/41-desktop-under-load.md).

Menos de 1 MiB (hito 33): `zig build persistent-low` abre el escritorio con 512 KiB de RAM; desde el hito 35 el mínimo es 216 KiB. [Hito 33](docs/35-under-1mib.md), [hito 35](docs/37-user-window.md).

Escritorio ligero (hito 32): pinta por franjas y usa 288 KiB de RAM en total, frente a 556. Los escritorios arrancan en silencio; con `-append log` muestran el diagnóstico. [Hito 32](docs/34-light-kernel.md).

Archivos de 64 KiB (hito 31): `zig build persistent` incluye un editor de varias líneas (4.000 caracteres) y los guardados sobreviven a un corte con la versión anterior o la nueva, enteras. [Hito 31](docs/33-large-files.md).

![Captura real QEMU: editor, cálculo y fichero](docs/capturas/hito-15-qemu.png)

Almacenamiento persistente (hito 16, verificado): `zig build storage` inicia una shell EL0 con FAT16 y VirtIO Block sobre una imagen temporal. Lectura fragmentada y escritura acotada a archivos preasignados, FLUSH y persistencia comprobada tras cerrar y reiniciar QEMU. ReleaseSmall 57.920 B ELF / 80.028 B PT_LOAD, 7 páginas dinámicas (28 KiB) recuperadas; 16 arranques de almacenamiento en [CI #74](https://github.com/Dekeitt/nano-os/actions/runs/52158909553). Los siete perfiles anteriores mantienen su tamaño ReleaseSmall. [Hito 16](docs/16-persistencia.md).

Optimización y benchmarks (hito 17a, verificado): ventana FAT y caché del sector VFS, montaje 14→4 operaciones de lectura y lectura fragmentada 6→2; mediana 455,123→126,993 μs y 189,736→68,559 μs en ReleaseSmall/QEMU TCG. ELF almacenamiento sin crecimiento (57.920 B), PT_LOAD 80.108 B (+80 B); los siete perfiles anteriores conservan ambos tamaños. Arranque mínimo, persistencia y apps gráficas probados también con 8 MiB, como perfiles separados. [Resultados y método](docs/17a-rendimiento.md), [CI #77](https://github.com/Dekeitt/nano-os/actions/runs/52162452300).

Escritorio persistente (hito 17b, verificado): `zig build persistent` arranca cuatro ELF aislados, editor con nota FAT16 preasignada, calculadora y explorador. Guardado F2 con FLUSH y recuperación tras reinicio QEMU. ReleaseSmall 115.312 B ELF / 143.472 B PT_LOAD, 104 páginas dinámicas (416 KiB) recuperadas. 8 MiB verificados (1645 páginas libres durante la sesión); 110 capturas exactas. [Hito 17b](docs/17b-integracion.md), [CI #79](https://github.com/Dekeitt/nano-os/actions/runs/52169265289).

![Captura real de NanoOS persistente en QEMU](docs/capturas/hito-17b-qemu.png)

Aún no hay asignaciones de heap multipágina, scheduler EL0 general con creación dinámica, integración IPC en la shell, ABI estable, sincronización general entre hilos, creación/extensión FAT, creación gráfica dinámica ni ventanas móviles en el perfil apps. La RAM de la VM no representa la RAM mínima necesaria. El tiempo de arranque y las latencias de entrada y repintado se han medido en QEMU (H17a, H18 y H19), no en hardware real.

Entrada IRQ (H18, verificado): `-Dinput-irq=false` conserva el sondeo de referencia del perfil persistente; `-Dinput-benchmark=true` activa marcas de latencia. Ver [hito 18](docs/18-input-irq.md): en 32 MiB Small, QMP→frame teclado 64,435→3,254 ms; ratón 46,423→2,999 ms.

Daño gráfico preciso (H19, verificado): `-Dgpu-optimized=false` conserva la unión de referencia y `-Dgpu-benchmark=true` registra raster y transferencias. 5.549.956→738.824 B transferidos por sesión A/B (-86,69 %), 104 páginas dinámicas intactas, 440 capturas exactas y kernel mínimo sin crecimiento. [Resultados, coste y límites](docs/19-gpu-damage.md), [CI #87](https://github.com/Dekeitt/nano-os/actions/runs/52175268197).

Reposo eficiente (H20, verificado): `-Didle-tickless=false` conserva el tick periódico para A/B; solo desarmar cuando no queda trabajo en escritorio IRQ. 254→0 IRQ de reloj en 30 ventanas por variante, 284→30 WFI, reloj monotónico intacto y mismas 104 páginas dinámicas. [Resultados y límites](docs/20-idle-tickless.md), [CI #110](https://github.com/Dekeitt/nano-os/actions/runs/52248334589).

Espera de disco (H21, verificado): IRQ + WFI con plazo físico de 3 s, `-Dblock-irq=false` conserva el sondeo de referencia. A 20 IOPS, 214.207.452→138 consultas de espera y CPU de QEMU 2610→1540 ms (-41 %), sin cambiar la secuencia de I/O ni las 104 páginas dinámicas. Small normal 123.504 B ELF / 149.748 B PT_LOAD (+1 página estática); mínimo intacto. [Resultados, coste y límites](docs/21-block-irq.md), [CI #120](https://github.com/Dekeitt/nano-os/actions/runs/52252138072).

Espera de GPU (H22, verificado): IRQ + WFI con plazo físico de 3 s, `-Dgpu-irq=false` conserva el sondeo. En CI #129, 24.323.114→1.113 consultas y 146,40→51,50 ms de tiempo invitado acumulado; P95 1810→176 µs, mediana 55→74 µs, 104 páginas dinámicas intactas. [Resultados, coste y límites](docs/22-gpu-wait.md), [CI #129](https://github.com/Dekeitt/nano-os/actions/runs/52254179756) y [CI #130](https://github.com/Dekeitt/nano-os/actions/runs/52300076698).

Recuperación de memoria de arranque (H23, verificado): **1020 KiB netos** recuperados en todos los A/B Small 8/32/64 MiB y Debug 32/64 MiB. En 8 MiB persistente, páginas libres durante sesión 1642→1897, 104 dinámicas intactas. Sin crecimiento de páginas estáticas ni tablas. Saneado Small mediana 7,375 ms, Debug 0,484 ms; primer frame host Small 144,612→151,866 ms. `-Dreclaim-boot=false` conserva reserva completa. [Diseño, CI y muestras](docs/23-boot-memory.md).

Arranque rápido (H24, verificado): u64 en Small y comprobación de reservas por bitmap en todos los modos. En el factorial, mediana conjunta de saneado y construcción MMU Small 6,620→1,631 ms (-75,4 %), consultas 512→8 por bloque de 2 MiB alineado; primer frame host 146,800→141,490 ms. ELF mínimo/persistente Small intactos, PT_LOAD +120/+100 B, mismas páginas estáticas normales. Debug instrumentado añade una página; normal no. 40 sesiones/360 capturas exactas. [Resultados, coste y límites](docs/24-boot-speed.md).

Rutas calientes (H26, verificado): primitivas de memoria por bloques, consola que duerme en WFI, ELF embebidos compactos y sin espera activa de autoprueba al arrancar. Instrucciones de invitado hasta el primer frame 19,92→1,20 M; primer frame host 158,9→77,8 ms; shell en reposo 100→0,5 % de un núcleo; ELF persistente 127.600→86.640 B. TCG, no hardware. [Perfil, diseño y límites](docs/26-hot-paths.md).

## Objetivos de diseño

| Decisión | NanoOS |
|---|---|
| CPU | ARMv8-A, AArch64 (Cortex-A53 emulado al inicio) |
| Lenguaje | Zig 0.15.2, ensamblador ARM solo donde sea imprescindible |
| Kernel | Monolítico mínimo y modular |
| Modo usuario | EL0t controlado verificado; kernel EL1; aislamiento de ramas privadas y grant compartido fijo (perfil IPC) |
| Memoria | PMM de 4 KiB, MMU EL1, páginas protegidas y heap de objetos pequeños implementados; espacios separados previstos |
| Scheduler | Round Robin EL1 y dos contextos EL0 verificados (perfil IPC); un núcleo y tablas fijas |
| Ejecutables | ELF64 estático AArch64: aplicación independiente y cargador acotado en probe |
| GUI | Gestor de escritorio separado en EL0 (previsto) |
| Plataforma inicial | QEMU `virt-8.2`, sin firmware externo |
| Licencia | MIT |

Metas, **no mediciones ni promesas**: kernel cargable menor de 128 KiB; sistema básico menor de 1 MiB sin firmware; escritorio básico con 16–32 MiB de RAM; API pequeña y arranque rápido. Mediremos cada una cuando el alcance correspondiente exista. El tamaño del ELF con metadatos de depuración no equivale al tamaño cargado en RAM.

## Compilar y ejecutar

Instala [Zig 0.15.2](https://ziglang.org/download/), [QEMU](https://www.qemu.org/download/) con emulación AArch64 (8.2 o posterior con perfil `virt-8.2`), y Python 3. En Ubuntu 24.04, QEMU está en el paquete `qemu-system-arm`.

```sh
git clone https://github.com/Dekeitt/nano-os.git
cd nano-os
zig version
zig build
zig build check
zig build run
```

El ejecutable normal se instala en `zig-out/bin/nano.elf`; el build también instala `zig-out/bin/hello.elf` como aplicación independiente, que se embebe solo en el probe. Activa la MMU y el reloj, pero no agota el PMM ni provoca excepciones deliberadas. La consola muestra `NANO_BOOT_OK`, `NANO_PMM_READY`, `NANO_MMU_READY`, `NANO_HEAP_READY`, `NANO_SCHED_READY` y `NANO_IDLE_READY`. Para ejecutar las autopruebas completas:

```sh
zig build test --summary all
```

Para interactuar por terminal serie, `zig build shell`; para instalar la imagen interactiva sin arrancar, `zig build shell-image`. La CI prueba directamente la imagen con una sesión serie automatizada, no la entrada de una terminal humana ni el paso de instalación.

El build genera un ELF separado de pruebas, `nano-probe.elf`, con BRK/ERET, agotamiento y recuperación del PMM, prueba de alias, dos Data Abort esperados, pruebas de heap (incluido agotamiento), preempción de dos hilos mediante al menos seis IRQ reales y ejecución controlada en EL0 con siete abortos, una IRQ de usuario, prueba SVC pública con otra IRQ EL0, carga ELF64 (dos exec/exit y cuatro abortos de proceso) y una IRQ posterior al regreso y retirada. Véanse [Hito 04](docs/04-memoria-virtual.md), [Hito 05](docs/05-heap.md), [Hito 06](docs/06-multitarea.md) y [Hito 07](docs/07-modo-usuario.md) para salida y mediciones verificadas. En el arranque normal no se crean hilos de prueba ni ventana EL0.

QEMU sigue ejecutándose en espera; utiliza Ctrl+C para terminar. Si quieres comparar con una compilación de depuración:

```sh
zig build -Doptimize=Debug
zig build test -Doptimize=Debug
```

`zig build test` ejecuta pruebas nativas DTB/PMM/paging/heap/scheduler/protocolo EL0/ABI/plan de buffers/parser ELF/VFS, valida ambos ELF, arranca el normal con 32 MiB y el de pruebas con 32 y 64 MiB. GitHub Actions repite en ReleaseSmall y Debug. Para probar únicamente los módulos Zig nativos, usa `zig build unit`.

## Estructura inicial

```text
build.zig
src/
  kernel.zig                 Punto de entrada Zig
  arch/aarch64/boot.S          Preparación de pila, BSS y CPU
  arch/aarch64/linker.ld       Distribución del ELF
  arch/aarch64/cpu.S          Operaciones privilegiadas
  arch/aarch64/cpu.zig        Interfaz Zig con CPU
  arch/aarch64/vectors.S      Tabla y contexto de excepción
  arch/aarch64/exceptions.zig Despacho, BRK, Data Abort e IRQ
  arch/aarch64/context.zig    Formato compartido del frame
  arch/aarch64/scheduler_probe.S  Bucles CPU-bound de autoprueba
  arch/aarch64/user_probe.S   Puente EL1/EL0 y página de código de prueba
  memory/region.zig          Intervalos físicos y mapa de reservas
  memory/fdt.zig             Lector DTB v17 acotado
  memory/pmm.zig             Asignador de páginas físicas por bitmap
  memory/physical.zig        Integración y prueba del PMM en QEMU
  memory/paging.zig          Constructor offline de tablas AArch64 y rama EL0
  memory/virtual.zig         Mapeo, activación y verificación de MMU
  memory/heap.zig            Heap de objetos pequeños por bitmaps
  memory/kernel_heap.zig     Integración con PMM/MMU y pruebas
  scheduler/table.zig        Política Round Robin y pruebas host
  scheduler/kernel.zig       Integración de pilas PMM y cambio de contexto
  scheduler/probe.zig        Prueba de preempción y recuperación
  user/protocol.zig          Validador puro de abortos/SVC privado
  user/probe.zig             Mapeo, ejecución EL0, IRQ y recuperación
  user/elf.zig               Parser y plan ELF64 acotado
  user/process.zig           Contexto activo, carga, exit/fallo y reaper
  syscall/abi.zig           Dispatcher puro y errores experimentales
  syscall/range.zig         Plan acotado de hojas usuario
  syscall/kernel.zig        Validación MMU y backend de syscalls
  fs/vfs.zig                RAM disk fijo y tabla de handles
  test_vfs.zig              Pruebas host de ABI + VFS
  drivers/pl011.zig           Consola serie MMIO
  drivers/gicv2.zig           Controlador de IRQ
  drivers/generic_timer.zig    Reloj de EL1
apps/hello/                   Programa Zig independiente, linker y puente SVC
tests/
  embed_elf.py                 Embebe bytes de hello.elf en probe
  check_elf.py                Contrato de carga del ELF
  boot_smoke.py               Pruebas de arranque, MMU, heap, scheduler, EL0, excepciones, PMM e IRQ
  test_smoke_validator.py     Pruebas del oráculo del host
docs/                         Diseño, decisiones, hitos y bitácora
.github/workflows/ci.yml       Compilación y pruebas de CI
```

## Documentación

- [Arquitectura general](docs/arquitectura.md).
- [Hito 01: arranque AArch64 explicado paso a paso](docs/01-arranque.md).
- [Hito 02: excepciones, GICv2 y temporizador](docs/02-excepciones.md).
- [Hito 03: memoria física, DTB y PMM](docs/03-memoria-fisica.md).
- [Hito 04: memoria virtual y MMU](docs/04-memoria-virtual.md).
- [Hito 05: heap del kernel](docs/05-heap.md).
- [Hito 06: multitarea preventiva EL1](docs/06-multitarea.md).
- [Hito 07: primer programa aislado en EL0](docs/07-modo-usuario.md).
- [Hito 08: syscalls y copia segura de buffers](docs/08-syscalls.md).
- [Hito 10: VFS temporal](docs/10-vfs.md).
- [Hito 11: shell EL0](docs/11-shell.md).
- [Hito 12: IPC](docs/12-ipc.md).
- [Hito 13: gráficos 2D](docs/13-graficos.md).
- [Hito 14: escritorio EL0](docs/14-ventanas.md).
- [Hito 15: aplicaciones gráficas independientes](docs/15-aplicaciones.md).
- [Hito 16: almacenamiento persistente](docs/16-persistencia.md) (experimental, verificado).
- [Decisión ADR-016: FAT16 acotado](docs/adr/0016-fat16-acotado.md).
- [Decisión ADR-015: IPC estrella](docs/adr/0015-apps-ipc-estrella.md).
- [Decisión ADR-014: compositor EL0](docs/adr/0014-compositor-el0.md).
- [Decisión ADR-010: RAM disk acotado](docs/adr/0010-vfs-ram.md).
- [Hito 09: carga ELF64 y ciclo de vida de procesos](docs/09-procesos.md).
- [Decisión ADR-009: proceso ELF único](docs/adr/0009-proceso-elf.md).
- [Decisión ADR-008: ABI experimental SVC](docs/adr/0008-abi-svc.md).
- [Decisión ADR-007: rama EL0 temporal](docs/adr/0007-ventana-el0.md).
- [Decisión ADR-006: scheduler mediante intercambio de frame](docs/adr/0006-scheduler-el1.md).
- [Decisión ADR-005: heap por páginas](docs/adr/0005-heap-por-paginas.md).
- [Decisión ADR-004: traducción AArch64 y permisos](docs/adr/0004-mmu-y-proteccion.md).
- [Decisión ADR-003: bitmap de memoria física](docs/adr/0003-pmm-bitmap.md).
- [Decisión ADR-002: contexto de excepción y reloj](docs/adr/0002-excepciones-y-timer.md).
- [Hito 21: espera IRQ del disco](docs/21-block-irq.md).
- [Decisión ADR-022: espera IRQ y plazo físico](docs/adr/0022-block-irq.md).
- [Hito 22: espera GPU y plazo físico](docs/22-gpu-wait.md).
- [Hito 23: recuperar memoria de arranque](docs/23-boot-memory.md).
- [Hito 24: saneado y mapa rápidos](docs/24-boot-speed.md).
- [ADR 0025: saneado u64 y comprobación por bitmap](docs/adr/0025-boot-speed.md).
- [Hito 26: auditoría de rutas calientes](docs/26-hot-paths.md).
- [ADR 0026: primitivas de memoria y consola por eventos](docs/adr/0026-hot-paths.md).
- [NanoBench: suite de rendimiento y regresiones](benchmarks/README.md) y [ADR 0027](docs/adr/0027-nanobench.md).
- [Decisión ADR-023: plazo GPU y backend IRQ](docs/adr/0023-gpu-wait.md).
- [Hoja de ruta](docs/roadmap.md).
- [Decisión ADR-001: AArch64, Zig y QEMU](docs/adr/0001-aarch64-zig-qemu.md).
- [Bitácora de desarrollo](docs/bitacora.md).

**Advertencia:** este es un kernel experimental para un emulador, no una imagen instalable para Raspberry Pi, Apple Silicon o un teléfono. Antes de portar a una placa física tendremos que conocer el modelo y su cadena de arranque, mapa MMIO, controlador de interrupciones y dispositivos.
