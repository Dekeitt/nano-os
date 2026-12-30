# Hoja de ruta

Cada fase deberá pasar su prueba antes de marcarse como terminada. «Implementado» no significa «verificado».

| Hito | Criterio de aceptación | Estado inicial |
|---|---|---|
| 01 Arranque | ELF válido, EL1, BSS a cero y UART transmite marcador | Verificado en [CI #2](https://github.com/Dekeitt/nano-os/actions/runs/52020694456) |
| 02 CPU | Tabla VBAR_EL1, excepción deliberada diagnosticada, GIC y temporizador controlados | Verificado en [CI #5](https://github.com/Dekeitt/nano-os/actions/runs/52076818941), ReleaseSmall y Debug |
| 03 Memoria física | Bitmap, reservas correctas, asignar/liberar y detectar agotamiento | Verificado en [CI #11](https://github.com/Dekeitt/nano-os/actions/runs/52078807550), 32/64 MiB, ReleaseSmall y Debug |
| 04 Memoria virtual | Tablas 4 KiB, MMU activa, protección y fallos de página | Verificado en [CI #17](https://github.com/Dekeitt/nano-os/actions/runs/52081719421), 32/64 MiB, ReleaseSmall y Debug |
| 05 Heap | Asignación/liberación, alineación, agotamiento y recuperación probados | Verificado en [CI #22](https://github.com/Dekeitt/nano-os/actions/runs/52082970348), 32/64 MiB, ReleaseSmall y Debug |
| 06 Multitarea | Dos hilos EL1 progresan por interrupciones de temporizador, con contexto y pilas independientes | Verificado en [CI #27](https://github.com/Dekeitt/nano-os/actions/runs/52087653043), 32/64 MiB, ReleaseSmall y Debug |
| 07 EL0 | Programa de prueba aislado; permisos reales, abortos, IRQ y retirada | Verificado en [CI #32](https://github.com/Dekeitt/nano-os/actions/runs/52090730614), 32/64 MiB, ReleaseSmall y Debug |
| 08 Syscalls | SVC/ERET, info/write/exit, argumentos y rangos validados, errores y recuperación | Verificado en [CI #36](https://github.com/Dekeitt/nano-os/actions/runs/52093087795), 32/64 MiB, ReleaseSmall y Debug |
| 09 Procesos | Cargar ELF64 estático AArch64, validar segmentos W^X, iniciar EL0, exit y rollback de recursos | Verificado en [CI #41](https://github.com/Dekeitt/nano-os/actions/runs/52121878431), 32/64 MiB, ReleaseSmall y Debug |
| 10 Archivos | RAM disk + VFS, lectura y escritura temporal | Verificado en [CI #45](https://github.com/Dekeitt/nano-os/actions/runs/52127796555), 32/64 MiB, ReleaseSmall y Debug |
| 11 Shell | Comandos help, ls, cat, sysinfo y ejecución de programas | Verificado en [CI #49](https://github.com/Dekeitt/nano-os/actions/runs/52129172128), 32/64 MiB, ReleaseSmall y Debug |
| 12 IPC | Mensajes y memoria compartida con controles de permisos | Verificado en [CI #54](https://github.com/Dekeitt/nano-os/actions/runs/52130668242), 32/64 MiB, ReleaseSmall y Debug |
| 13 Gráficos | Framebuffer software y primitivas básicas | Verificado en [CI #58](https://github.com/Dekeitt/nano-os/actions/runs/52132369069), 32/64 MiB, ReleaseSmall y Debug |
| 14 Ventanas | Escritorio EL0, regiones modificadas, teclado/ratón | Verificado en [CI #63](https://github.com/Dekeitt/nano-os/actions/runs/52134404787), 32/64 MiB, ReleaseSmall y Debug |
| 15 Aplicaciones | Editor, explorador y calculadora originales; IPC con compositor para ventanas independientes | Verificado en [CI #69](https://github.com/Dekeitt/nano-os/actions/runs/52136776310), 32/64 MiB, ReleaseSmall y Debug |
| 16 Persistencia | VirtIO Block, FAT inicialmente, pruebas con imágenes desechables | Verificado en [CI #74](https://github.com/Dekeitt/nano-os/actions/runs/52158909553), 32/64 MiB, ReleaseSmall y Debug |

## Fase de consolidación

Los 16 hitos iniciales están verificados en QEMU, todavía como perfiles
de experimentación separados. No equivalen a un sistema completo de
uso general. Integrados almacenamiento, entrada IRQ, daño GPU preciso, reposo
tickless, espera IRQ de disco/GPU, recuperación de RAM y arranque rápido.
La placa física queda por acordar.

| Subhito | Criterio | Estado |
|---|---|---|
| 17a Rendimiento | Benchmark A/B reproducible, reducción I/O, regresiones y 8 MiB | Verificado en [CI #77](https://github.com/Dekeitt/nano-os/actions/runs/52162452300) |
| 17b Integración | Apps gráficas con backend FAT persistente y aislamiento | Verificado en [CI #79](https://github.com/Dekeitt/nano-os/actions/runs/52169265289), 8/32/64 MiB |
| 18 IRQ y latencia | Entrada por interrupción, medir latencia evento→aplicación y repintado | Verificado en [CI #84](https://github.com/Dekeitt/nano-os/actions/runs/52172542078) |
| 19 GPU y latencia | Medir comandos/bytes y latencia de repintado; optimizar regiones y transferencias sin ampliar RAM | Verificado en [CI #87](https://github.com/Dekeitt/nano-os/actions/runs/52175268197), 8/32/64 MiB Small y 32/64 MiB Debug |
| 20 Reposo eficiente | Comparar reposo periódico/tickless, despertar IRQ sin pérdidas, plazos y reloj coherentes, sin ampliar RAM dinámica | Verificado en [CI #110](https://github.com/Dekeitt/nano-os/actions/runs/52248334589), 8/32/64 MiB Small y 32/64 MiB Debug |
| 21 Espera de disco | IRQ de VirtIO Block, deadline y WFI, comparar sondeos/CPU y conservar integridad/FLUSH | Verificado en [CI #120](https://github.com/Dekeitt/nano-os/actions/runs/52252138072), 8/32/64 MiB Small y 32/64 MiB Debug |
| 22 Espera de GPU | Sondeo/IRQ con plazo, preservar píxeles, fences, protección DMA y huella dinámica | Verificado en [CI #129](https://github.com/Dekeitt/nano-os/actions/runs/52254179756) y [CI #130](https://github.com/Dekeitt/nano-os/actions/runs/52300076698), 8/32/64 MiB Small y 32/64 MiB Debug |
| 23 Memoria de arranque | Auditar vida del DTB, recuperar hueco reclamable, preservar reservas reales, guardas y W^X, medir ganancia neta | Verificado en [CI #138](https://github.com/Dekeitt/nano-os/actions/runs/52309748318): 255 páginas netas, 20 sesiones A/B |
| 24 Arranque rápido | Medir saneado por palabra y consultas de mapa por bitmap, conservar huella y permisos | Verificado en [CI #147](https://github.com/Dekeitt/nano-os/actions/runs/52353379564), 40 sesiones factoriales y regresión H23 |
| 25 PMM contiguo | Optimizar allocateRun/freeRun por palabra, conservar first-fit, atomicidad y huella | Descartado: tras H32 y H35 los tramos son cortos; no ahorra instrucciones y añade una página ([issue #25](https://github.com/Dekeitt/nano-os/issues/25)) |
| 26 Rutas calientes | Perfilar el sistema completo y corregir lo dominante sin cambiar ABI ni aislamiento | Verificado en [CI #152](https://github.com/Dekeitt/nano-os/actions/runs/52356916262) ([informe](26-hot-paths.md)) |
| 28 Kernel completo | Reducir instrucciones y RAM en todo el kernel sin debilitar aislamiento | Verificado en [PR #30](https://github.com/Dekeitt/nano-os/pull/30) ([informe](28-kernel-optimization.md)) |
| 29 Cambio de contexto | ASID, SIMD selectivo, IPC directo y relevo sin cambiar ABI ni aislamiento; preparar el perfil en ARM64 físico | Verificado en [CI #174](https://github.com/Dekeitt/nano-os/actions/runs/52477635422) ([informe](29-context-switch.md)); hardware pendiente |
| 30 Orden de texto | Texto en el lote de dibujo, serie silenciosa por defecto y sonda de disco estable | Verificado en [PR #32](https://github.com/Dekeitt/nano-os/pull/32) ([informe](30-text-order.md)) |
| 31 Archivos de 64 KiB | Leer por tramos, crear y reemplazar con todo o nada ante un corte, y usarlo desde el editor | Verificado en [PR #34](https://github.com/Dekeitt/nano-os/pull/34) ([informe](33-large-files.md)) |
| 32 Kernel más ligero | Pintar por franjas, no borrar RAM al arrancar, serie silenciosa y menos trabajo repetido | Verificado en [PR #35](https://github.com/Dekeitt/nano-os/pull/35) ([informe](34-light-kernel.md)) |
| 33 Menos de 1 MiB | Imagen baja con descripción de hardware compacta y programas sin duplicar en RAM | Verificado en [PR #36](https://github.com/Dekeitt/nano-os/pull/36) ([informe](35-under-1mib.md)) |
| 34 Editor más grande | Ventanas por partes, una página de colas, pila de 12 KiB y rutinas medidas en ARM64 real | Verificado en [PR #38](https://github.com/Dekeitt/nano-os/pull/38) ([informe](36-bigger-editor.md)) |
| 35 Ventana propia | Aplicaciones en TTBR1 con una tabla por proceso, y datos en la página de pila | Verificado en [CI #216](https://github.com/Dekeitt/nano-os/actions/runs/52602971099), Small y Debug ([informe](37-user-window.md)) |
| 36 Cola de IPC y guardados | Explicar el P95 de 64 B, guardar con menos operaciones y medir arranque, gráficos y planificador (issue #50) | Verificado en [CI](https://github.com/Dekeitt/nano-os/actions/runs/52747909653), Small y Debug; hardware pendiente ([informe](38-ipc-tail-grouped-saves.md)) |
| 37 Fallos de disco y campañas | Inyectar errores en cada paso del guardado, medir la cola de IPC con carga y completar RTOS, DekeOS, CTSS y MS-DOS (issue #50) | 161/161 pasos en Small y Debug en local; hardware pendiente ([informe](40-disk-faults-and-campaigns.md)) |
| 38 Escritorio bajo carga | Atender el teclado con una aplicación ocupada, no releer tablas al guardar e imagen de 196 KiB (issue #50) | 182/182 pasos en Small y Debug en local; hardware pendiente ([informe](41-desktop-under-load.md)) |

## Portabilidad

Primero AArch64 en QEMU. La elección de placa física se hará con el usuario; la arquitectura común se separará de la plataforma, con DTB, GIC y MMIO abstractos conforme crezca el código. Elegir Raspberry Pi, una placa SBC o hardware comercial implica boot paths distintos.

## Presupuesto y revisión

Priorizar kernel pequeño, arranque sin servicios superfluos, mediciones reproducibles y documentación didáctica en español. Revisar cada decisión cuando una prueba indique que su coste/beneficio ya no favorece al proyecto.
