# Bitácora de desarrollo

## 2026-12-26 — Inicio de NanoOS

- Se crea el repositorio y se fija AArch64 + Zig siguiendo la decisión del usuario.
- Se establece el perfil inicial QEMU virt-8.2 y el arranque directo de ELF.
- Se incorpora la primera versión del código: entrada en ensamblador, enlace físico, inicialización de UART y marcador de arranque.
- Se añaden validación estructural de ELF y prueba de arranque automatizada.
- Se documentan arquitectura, hoja de ruta, fuentes y decisiones.
- En el entorno de creación no están disponibles los binarios de Zig o QEMU; las pruebas nativas del kernel dependen de CI. No se comunica el arranque como comprobado hasta observar los resultados.

Próximo paso: verificar la CI y, una vez superado el primer hito, implementar vectores de excepción AArch64 y temporizador.

### CI #1: compilación correcta; emulador bloqueado

- [Ejecución 52020538467](https://github.com/Dekeitt/nano-os/actions/runs/52020538467), commit `87af256`.
- Zig 0.15.2 y QEMU 8.2.2 instalados; SHA-256 del compilador correcto.
- `zig build` pasa. `check_elf.py` pasa: entry=0x40080000, archivo=8744 bytes, memoria PT_LOAD=16897 bytes (incluye la pila).
- QEMU sale con código 1 antes de ejecutar el kernel: no se encuentra la ROM `efi-virtio.rom` del dispositivo de red predeterminado. No es un fallo probado del código del núcleo.
- Corrección: pasar `-nic none` tanto en arranque interactivo como en la prueba de humo, evitando un dispositivo que todavía no necesitamos. La nueva ejecución deberá verificar el arranque.

### CI #2: primer arranque verificado

- [Ejecución 52020694456](https://github.com/Dekeitt/nano-os/actions/runs/52020694456), commit `2dd5546`.
- Resultado: **success** en compilación, comprobación ELF y arranque QEMU.
- Tamaño del ELF: 8.744 bytes. Memoria PT_LOAD: 16.897 bytes, incluida pila (16 KiB). La VM configura 32 MiB; no es una medición de uso global o mínimo.
- Salida: `NanoOS 0.1 | AArch64 / Zig`, `CPU: EL1; BSS: OK`, `NANO_BOOT_OK` y `SMOKE OK`.
- La segunda ejecución resuelve la dependencia de ROM de red sin instalar dispositivos innecesarios.
- [Issue #1](https://github.com/Dekeitt/nano-os/issues/1): siguientes tareas de vectores de excepción, GICv2 y temporizador.

Hito 01 cerrado como verificado para QEMU. No hay prueba en hardware físico.

## 2026-12-27 — Hito 02: excepciones y reloj

- Implementados los 16 vectores AArch64 y contrato explícito de contexto de 816 bytes entre ensamblador y Zig.
- Prueba BRK controlada: verificar síndrome, ELR, retorno ERET y registros de prueba; diagnóstico fatal para vectores no soportados.
- GICv2: habilitar PPI 30 en QEMU virt-8.2; reloj físico CNTP a 10 Hz nominales, contador incrementado solo por IRQ reales y estado de espera WFI.
- Se amplía la CI a ReleaseSmall y Debug, y se añaden siete pruebas del validador del host. Las siete pruebas Python pasan localmente; no hay Zig/QEMU instalados localmente. La prueba real queda pendiente de CI de la rama del hito.
- Documentación [Hito 02](02-excepciones.md) y [ADR-002](adr/0002-excepciones-y-timer.md).

### CI #5: hito 02 verificado

- [Ejecución 52076818941](https://github.com/Dekeitt/nano-os/actions/runs/52076818941), commit 96c1058 en rama hito-02-excepciones.
- Compilación, 7 tests Python y prueba de QEMU en ReleaseSmall y Debug: todos pasan en el primer intento.
- VBAR leída: 0x40080800, alineada a 2048. BRK slot 4; ESR=0xf2004e41, ELR=0x40081090, SPSR=0x600003c5 (EL1h). La prueba de registros retornó éxito.
- GICv2 recibe INTID 30; CNTFRQ informa de 62.500.000 Hz; tasa configurada de 10 Hz. Se observaron tres IRQ, con NANO_TIMER_OK después de ERET.
- ReleaseSmall: archivo ELF 16.888 bytes y PT_LOAD 23.587 bytes. Debug: archivo ELF 1.162.048 bytes y PT_LOAD 147.644 bytes. No se mide aún RAM mínima ni latencias.
- El siguiente hito es administración de memoria física (páginas de 4 KiB, mapa de reservas y pruebas del asignador). El hardware sigue siendo exclusivamente QEMU.

## 2026-12-27 — Hito 03: memoria física

- Lector DTB v17 acotado y dos bitmaps con pista por palabra; pruebas unitarias, del oráculo Python y de QEMU con 32/64 MiB.
- [CI #9](https://github.com/Dekeitt/nano-os/actions/runs/52078379758), commit e19348e: compila, 9 tests Python y 4 tests Zig pasan. Los dos arranques ReleaseSmall fallan con InvalidHeader tras BRK. Debug no se ejecuta.
- El hueco de 512 KiB no permite instalar el DTB generado por QEMU (capacidad 1 MiB). La corrección mueve el ELF a 0x40100000, amplía el slice y adapta el contrato de carga y las pruebas. No se reducirá el tamaño declarado del DTB sin una comprobación real.

- [CI #10](https://github.com/Dekeitt/nano-os/actions/runs/52078672123), commit 798e75f: ahora se alcanza el lector del DTB, pero ambos arranques rechazan bytes de relleno no nulos (InvalidPadding). Se conserva la validación del límite y la alineación, ignorando el contenido de ese relleno no semántico para compatibilidad con el blob de QEMU/libfdt. Compilación, 9 tests Python y 4 tests Zig pasaron.

### CI #11: memoria física verificada

- [Ejecución 52078807550](https://github.com/Dekeitt/nano-os/actions/runs/52078807550), commit 39d44b8: **success**. Zig 0.15.2, QEMU 8.2.2, cuatro arranques, 9 tests Python y 4 tests Zig.
- DTB leído en 0x40000000: 1.048.576 bytes, una región de RAM y una reserva de arranque añadida por el kernel. VBAR=0x40100800, BRK/ERET correctos, INTID 30, tres IRQ.
- ReleaseSmall (32/64 MiB): 8192/16384 páginas, 267 reservadas, 7925/16117 libres; la prueba agota y restaura exactamente todos los marcos libres. ELF 25.096 B, PT_LOAD 36.164 B.
- Debug (32/64 MiB): 302 reservadas, 7890/16082 libres restauradas. ELF 1.214.184 B, PT_LOAD 179.276 B.
- Próximas optimizaciones a evaluar: recuperar padding del DTB cuando su propiedad esté clara, separar autopruebas y diagnóstico del camino de arranque normal, medir ciclos y huella real antes de ajustar contexto de excepciones.
- La capacidad fija de 64 MiB y el parser parcial se limitan a QEMU; no hay MMU, aislamiento, SMP, soporte de hardware físico ni garantías de tiempo constante. Hito 04: traducción AArch64 de 4 KiB, MAIR/TCR/TTBR/SCTLR, protección y prueba de fallo de escritura.

## 2026-12-27 — Hito 04: MMU y protección

- Constructor de 3 niveles con hojas de 4 KiB y bloques L2 de 2 MiB; permisos W^X, MMIO Device, activación de cachés. Separación de ELF normal y de pruebas.
- [CI #15](https://github.com/Dekeitt/nano-os/actions/runs/52081208909), commit c1fd8ad: compilación, 13 pruebas Python y 7 pruebas Zig correctas. Los tres arranques ReleaseSmall se detienen en InvalidKernelBounds antes de activar la MMU; Debug se omite. Se sospecha que el compilador pliega comparaciones de direcciones de símbolos extern distintos que el linker ha colocado en la misma dirección. Se sustituyen esas igualdades por ASSERT del linker y se usan solo fronteras únicas, mostrando sus direcciones por UART.

### CI #16 — MMU verificada en QEMU

- [Ejecución 52081443162](https://github.com/Dekeitt/nano-os/actions/runs/52081443162), 11a05c6: success, 13 Python y 7 Zig, 17/17 pasos en ReleaseSmall y Debug. Seis arranques: normal (32 MiB) y pruebas (32/64 MiB) en cada modo.
- SCTLR_EL1=0x00cd183d (M/C/I/WXN activos), TCR_EL1=0xb5993519, MAIR_EL1=0xff00 y TTBR0 raíz de PMM. El alias VA=0x80000000 traduce, en ReleaseSmall, PA=0x4010b000; dos escrituras (alias y .rodata) producen ESR=0x9600004f, FAR objetivo, ELR exacto y retornan sin cambiar el valor. Tres IRQ reales después de activar la MMU.
- Tablas: 6 marcos (24 KiB) en arranque normal, 8 (32 KiB) más un marco de prueba (4 KiB) en ELF de pruebas; 259/260 páginas L3 y 15/31 bloques L2 para 32/64 MiB en este perfil. 
- ELF normal ReleaseSmall 25.120 B, PT_LOAD 39.060 B; ELF de pruebas 25.128 B / 41.016 B. Debug normal 1.232.152 B / 188.244 B; pruebas 1.240.848 B / 194.572 B. Son mediciones del commit anterior a los refuerzos de validación.
- Se añade comprobación de reservas externas que colisionen con las tres páginas MMIO, verificación de fronteras y PT_LOAD por página en host, y exclusión de recuperación deliberada en el binario normal. Estas mejoras requieren otra CI para confirmar resultados definitivos.

### CI #17 — verificación definitiva del código

- [Ejecución 52081719421](https://github.com/Dekeitt/nano-os/actions/runs/52081719421), commit 0c4f18e: success. 14 Python, 7 Zig, 17/17 pasos en ambos modos; seis arranques verdes. Permisos, registros, alias y dos Data Abort de escritura verificados; tres IRQ después de ERET. Normal sin BRK, agotamiento, alias ni fallos deliberados.
- ReleaseSmall normal ELF 25.104 B y PT_LOAD 38.832 B (8 B y 2668 B más que hito 03). Pruebas ELF 25.128 B y PT_LOAD 41.112 B. Debug normal 1.227.336 B / 187.580 B; pruebas 1.241.104 B / 194.860 B.
- Normal 32 MiB: 267 páginas reservadas (256 DTB), 6 tablas, 7919 libres. Pruebas 32/64 MiB: 8 tablas más un marco, 7916/16108 libres. 15/31 bloques L2. Debug normal 7883 libres; pruebas 7878/16070. No se ha medido tiempo de arranque ni latencia.
- Siguiente: heap en kernel sobre PMM; se mantiene un espacio EL1 único sin EL0, SMP ni mapeo dinámico. No recuperar DTB hasta acordar su ciclo de vida.

## 2026-12-27 — Hito 05: heap de kernel

- Heap de marcos independientes con quanta de 16 B y cabecera intrusiva de 80 B. Se comprueba cada marco real contra los descriptores RW/NX y AT/PAR; se devuelve cada página que queda vacía. API propia, fuera de IRQ.
- [CI #21](https://github.com/Dekeitt/nano-os/actions/runs/52082786725), commit 1ae84e2: Zig detecta dos colisiones de nombres (base y leaf) antes de compilar. Se renombran los símbolos sin cambiar semántica. Las 17 pruebas del validador Python sí pasaron localmente; CI no llegó a QEMU.


### CI #22 — heap verificado en QEMU

- [Ejecución 52082970348](https://github.com/Dekeitt/nano-os/actions/runs/52082970348), 8fc5b90: success; 17 Python, 14 Zig, 19/19 pasos en ReleaseSmall y Debug, seis arranques verdes. La corrección de nombres resuelve la compilación.
- Normal ReleaseSmall ELF 25.104 B (sin cambio), PT_LOAD 39.024 B (+192 B); pruebas 29.224 B / 44.932 B. Debug normal 1.232.760 B / 188.300 B; pruebas 1.267.080 B / 209.364 B.
- HEAP_READY con 0 marcos, 7919 libres en normal ReleaseSmall; 7882 en Debug. No se llama alloc/free en normal, así que las rutinas sin referencias pueden eliminarse.
- En las cuatro pruebas de heap se empaquetan tres objetos en una página, se alcanza un pico de tres páginas en dos instancias y se agota todo el PMM restante. Se restauran 7915/16107 marcos libres (ReleaseSmall 32/64 MiB) y 7875/16067 (Debug); pages=0, live=0, bytes=0. Conservados los patrones, contadores y permisos. BRK, fallos de protección, alias e IRQ siguen verificándose.
- Siguiente: multitarea preventiva EL1, pilas independientes, cambio de contexto completo y sin reservar memoria en IRQ. La política de pilas debe considerar el frame de excepción de 816 B y evitar asumir contigüidad de marcos PMM. Sin pruebas de hardware ni medición de latencias todavía.

## 2026-12-27 — Hito 06: multitarea preventiva

- Tabla round robin fija, 3 slots, pila contigua de 8 KiB por trabajador y canarios; PMM con allocateRun/freeRun transaccionales. El IRQ de CNTP finaliza EOI antes de elegir frame; vectors.S restaura SP desde el resultado de Zig.
- ELF normal con boot únicamente; ELF probe con dos bucles assembly CPU-bound, patrones GPR/SIMD/FP y pila, verificación por quantum, retirada desde boot y recuperación de 4 marcos. No se cambia MMU ni se añade EL0.
- 21 pruebas del validador Python pasan localmente; Zig y QEMU se verifican en CI porque no están instalados aquí.
- [CI #26](https://github.com/Dekeitt/nano-os/actions/runs/52087533050), commit 7fb1e06: el compilador detectó una constante local que ocultaba la función thread. Se renombra a item; no se ejecutaron aún pruebas de Zig/QEMU.


### CI #27 — preempción EL1 verificada en QEMU

- [Ejecución 52087653043](https://github.com/Dekeitt/nano-os/actions/runs/52087653043), 383516b: success. Resuelto el sombreado de nombre Zig. 21 Python, 19 Zig, 21/21 pasos en ambos modos, seis arranques verdes.
- Normal ReleaseSmall ELF 25.120 B (+16), PT_LOAD 40.416 B (+1392); probe 37.504 B / 50.008 B. Debug normal 1.241.232 B / 192.948 B; probe 1.304.504 B / 227.476 B. El normal sigue sin páginas de pilas dinámicas; 7919/7881 páginas libres en ReleaseSmall/Debug.
- Los cuatro probes: orden circular 0→1→2 repetido, seis cambios reales, dos quanta por cada trabajador sin yield; contexto comprobado en IRQ y bucles, canarios, pilas disjuntas, rechazo de tercera creación, 4 páginas recuperadas. ReleaseSmall 7913/16105 y Debug 7870/16062 libres antes y después; se verifica una séptima IRQ tras recuperar pilas. Contadores individuales de progreso en docs/06-multitarea.md.
- Hito 07: ejecutar código original en EL0 usando mapeos de usuario controlados, SP_EL0 separado, vectores de EL inferior y recuperación de fallos con FAR/ESR/ELR auditables. No dar acceso EL0 al mapa identidad del kernel/MMIO. No hay todavía ABI de aplicaciones ni pruebas de hardware. Mantener el contrato de IRQ del scheduler y decidir antes de introducir un espacio por proceso.

## 2026-12-27 — Hito 07: ventana EL0 temporal

- L1[3] temporal, tres hojas de usuario (RX/RW-NX/RW-NX) con huecos inválidos; dos tablas y dos marcos privados, código en página RO dedicada del ELF probe. Creación desconectada, publicación/retirada con barreras y TLBI antes de limpiar/liberar.
- Bridge EL1h→EL0t, SP_EL0 privado, vectores 8/9, siete abortos y protocolo SVC privado exacto, IRQ real de usuario sin conmutación de procesos; regreso controlado y verificación de retirada. Normal sin autopruebas.
- 25 pruebas Python pasan localmente; Zig/QEMU no están instalados aquí y se verificarán en CI.
- [CI #31](https://github.com/Dekeitt/nano-os/actions/runs/52090516726), commit 64d4355: Zig rechaza el nombre reservado resume como campo de protocolo; se renombra a next_pc. No se llegó a ejecutar QEMU.


### CI #32 — EL0 verificado en QEMU

- [Ejecución 52090730614](https://github.com/Dekeitt/nano-os/actions/runs/52090730614), c32ff24: success. Resuelto el campo reservado. 25 Python, 23 Zig, 23/23 pasos en ambos modos, seis arranques verdes.
- ReleaseSmall normal ELF 25.120 B (sin cambio), PT_LOAD 40.692 B (+276); probe 49.904 B / 63.904 B. Debug normal 1.241.992 B / 193.500 B; probe 1.347.616 B / 251.780 B. Normal sin ventana ni programa EL0, 7919/7881 páginas libres.
- ReleaseSmall (32/64 MiB) 7910/16102 marcos libres antes y después; durante EL0 7906/16098. Debug 7864/16056 libres antes y después, durante 7860/16052. Recuperación exacta de cuatro marcos, tres VAs sin traducción tras TLBI. Datos 0x6e41, pila privada y kernel sin cambios.
- Los cuatro probes: siete abortos precisos lower EL (seis Data Abort y un Instruction Abort NX), SPSR=0x60000340, SVC privado ESR=0x56004e42, IRQ real vector 9, retorno controlado EL1; 8 IRQ totales (6 de preempción EL1, 1 EL0, 1 posterior). Todos los hitos anteriores pasan.
- Siguiente: hito 08, definir ABI pequeña SVC #0 y errores, validar números y punteros/longitudes según permisos de la ventana, acotar copia de buffers, pruebas de argumentos inválidos y salida controlada. Sin privilegios excesivos, procesos completos, SMP ni seguridad de producción. No se mide aún latencia ni hardware físico.

## 2026-12-27 — Hito 08: syscalls experimentales

- SVC #0, x8 id completo y x0–x5 args, x0 resultado i64. info(versión/ticks/límite), write FD1 máximo 256 B con plan de todas las hojas, descriptor/AT y alias comprobado antes de copiar; UART crudo de sondeo acotado, parcial/EAGAIN. Exit 0..255 como acción del dueño del contexto. No congelar ABI futura.
- Segundo programa EL0 en misma página y rama después de verificar regreso privado del hito 07, 29 SVC esperados, 8 éxitos, 20 errores y exit(42), 55 bytes válidos y IRQ en EL0. Comprueba contexto, recuperación de páginas y mantiene pruebas anteriores.
- 28 pruebas Python pasan localmente; Zig/QEMU no disponibles aquí, se verifican en CI.

- [CI #36](https://github.com/Dekeitt/nano-os/actions/runs/52093087795), `ff63dfe`: success; 28 Python, 29 Zig, 25/25 pasos de prueba por modo, seis arranques QEMU verdes sin fallos de CI. Los cuatro probes muestran 29 llamadas, 8 retornos correctos, 20 errores, 55 bytes, exit=42 e IRQ pública=1; se mantienen 7 abortos, IRQ privada y recuperación de 4 marcos. Nueve IRQ totales.
- ReleaseSmall normal 25.120 B ELF / 40.692 B PT_LOAD, sin cambio; 7919 marcos libres. Probe 54.024 B / 67.028 B (+4.120/+3.124 B), 7909/16101 marcos libres antes/después, 7905/16097 durante EL0. Debug normal 1.241.992 B / 193.500 B, 7881 libres; probe 1.368.352 B / 263.156 B, 7862/16054 libres, 7858/16050 durante. El probe usa un marco residente más en ReleaseSmall y dos en Debug frente al hito 07, sin coste dinámico extra para la ABI.
- La ruta normal no contiene la ejecución EL0 de prueba ni las rutinas sin referencias, de modo que no representa el futuro coste de procesos. No se miden latencias, uso máximo de pila ni hardware real. ABI v1 experimental, dos programas de prueba originales secuenciales, sin procesos externos ni SMP.
- Siguiente: hito 09, cargador ELF64 estático AArch64, permisos W^X, inicialización de segmentos/BSS, entrada EL0 desde imagen original, salida y rollback PMM/MMU. Mantener un contexto activo inicialmente si simplifica sin anunciar aislamiento multiproceso.

## 2026-12-27 — Hito 09: cargador ELF y proceso activo

- Parser Zig ELF64 estático estricto; imagen real `hello.elf` Zig + puente SVC; plan de hasta 16 páginas, pila privada, dos tablas, BSS cero y copias por PA. Alias RX/RO sellados con BBM y TLBI; requiere identidad L3, sin división de bloques ni arena permanente.
- Contexto único, IRQ retorna a EL0, exit/aborto retorna EL1 fijo, reaper fuera de excepción. Pruebas de rollback de reservas, ejecución normal, cuatro abortos EL0 y nueva ejecución normal.
- 30 pruebas Python pasan localmente; Zig/QEMU no disponibles aquí, CI pendiente.
- [CI #40](https://github.com/Dekeitt/nano-os/actions/runs/52121520788), 2995f46: 34 Zig, 30 Python y los tres arranques ReleaseSmall verdes; Debug falla en ambos probes con ProcessBusy al cargar después de las syscalls. Sospecha de presión de pila por copias de estructuras grandes; se cambia a dueño estático único y construcción in situ, se instrumenta canario y límite de pila EL1. No integrado en main.

- [CI #41](https://github.com/Dekeitt/nano-os/actions/runs/52121878431), b4a041a: success, 30 Python, 34 Zig, 29/29 pasos por modo y seis arranques. La refactorización in situ resuelve el fallo anterior, canario intacto. Los cuatro probes: 8 rollback de reservas, 2 ELF rechazados, 2 exit 23 y 4 abortos de proceso (guardia, escritura al código, NX y MMIO), salida exacta de 32 bytes en cada ejecución normal, 11 IRQ totales. Todos los hitos anteriores verdes.
- ReleaseSmall normal 25.120 B ELF / 40.860 B PT_LOAD (+168 frente a 08) y 7919 libres. Probe 78.616 B / 95.168 B (+24.592/+28.140), 7903/16095 libres, 7895/16087 durante proceso. Debug normal 1.242.632 B / 193.868 B, 7881 libres; probe 1.451.624 B / 314.572 B, 7849/16041 libres, 7841/16033 durante proceso. En toda terminación se retiran 6 hojas y recuperan 8 marcos (32 KiB).
- Siguiente: Hito 10 RAM disk + VFS, rutas y ficheros acotados, descriptores por contexto y pruebas de lectura/escritura/error, sin disco persistente ni POSIX completo. No se mide latencia, ni hardware real, ni máximo de pila; normal no contiene cargador de probe, la ABI y modelo de proceso siguen experimentales.

## 2026-12-27 — Hito 10: VFS temporal

- Almacén estático de 4 nodos × 512 B, raíz plana, bienvenida RO, nombres ASCII. Tabla propia de 4 FD (3..6), open/close/read y write a FD archivo, stdout compatible. read peek/copy/commit; validar rango RW completo por AT S1E0W; errores sin alterar offset o contenido. Sin PMM ni disco persistente.
- ELF original prueba límites, archivo inicial, nota persistente entre contextos, cruce de hojas, errores de puntero, capacidad, cierre automático ante exit/aborto. 32 Python pasan local; Zig/QEMU no instalados aquí, CI pendiente.

- [CI #45](https://github.com/Dekeitt/nano-os/actions/runs/52127796555), 9c004d0: success a la primera, 32 Python, 42 Zig, 29/29 pasos por modo y seis arranques QEMU. Los cuatro probes: dos aplicaciones VFS correctas, cuatro abortos de proceso, ocho FD cerrados, cuatro archivos y cero handles al terminar; ocho rollback de marcos, 11 IRQ totales.
- ReleaseSmall normal 25.120 B ELF / 40.860 B PT_LOAD, sin cambio, 7919 libres. Probe 82.712 B / 102.276 B (+4096/+7108), 7901/16093 libres antes/después y 7893/16085 durante. Debug normal 1.242.632 B / 193.868 B, 7881 libres; probe 1.490.808 B / 334.996 B, 7843/16035 libres, 7835/16027 durante. Store medido 2192 B; Table 24 B. No se asigna PMM para archivos ni descriptores; se conservan los ocho marcos dinámicos del ELF por proceso.
- Siguiente hito 11, shell, comandos help, ls, cat, sysinfo, ejecución controlada, entrada de consola. VFS aún raíz plana, sin persistencia, unlink ni ELF desde disco. No se mide latencia ni hardware real.


## 2026-12-27 — Hito 11: shell EL0

- Implementado perfil `nano-shell.elf`, separado de kernel mínimo y probes. Dos ELF de usuario originales, editor de línea de 96 bytes, help/ls/cat/sysinfo/run demo/exit.
- ABI experimental: stdin no bloqueante para rol shell, list ordinal y exec con catálogo fijo. Reuso del VFS, loader y reaper; no ejecutar código de usuario en EL1 ni publicar dos ramas simultáneas.
- Pruebas: 32 Python existentes aprobadas localmente; añadir dos pruebas nativas ABI y tres parser/editor, y QEMU interactivo con ejecución repetida y recuperación de recursos. Pendiente resultado Zig/QEMU de Actions, no disponibles localmente.
- ADR 0011: espera por sondeo EL0 (coste CPU), sin historial, sin ELF arbitrario desde VFS ni persistencia, sin hardware real ni latencia medida.

- Resultado **verificado**: [CI #49](https://github.com/Dekeitt/nano-os/actions/runs/52129172128) sobre commit 5ee3b9a411ada2546820dad268335cd6e98f5325. 32 Python, 47/47 Zig y 40/40 pasos por modo; diez arranques QEMU, cuatro interactivos. Sin correcciones de compilación ni fallos en esta ejecución.
- ReleaseSmall: mínimo 25.120 B ELF / 40.860 B PT_LOAD, probe 82.712 / 102.468 B, shell 66.120 / 83.400 B. Debug: mínimo 1.242.720 / 193.876 B, probe 1.491.184 / 335.436 B, shell 1.387.328 / 283.244 B.
- Shell libre al arrancar/retirar: 7908/16100 marcos ReleaseSmall y 7859/16051 Debug. Activa shell: 7 marcos (5 hojas + 2 tablas); demo: 6 (4 hojas + 2 tablas); ninguna simultaneidad. Cada sesión recupera cinco contextos, dos handles de demo, 0 restantes, status demo 7 y shell 0. La lectura inválida de stdin no consume RX (test nativo); demo denegada para stdin/list/exec (QEMU).
- Siguiente hito 12: IPC acotado y planificación de espera por evento; decidir cómo coexistir contextos sin romper W^X ni reaper. Sin test humano de terminal o instalación shell-image, ni medidas de latencia/consumo, ni validación en placa física.


## 2026-12-27 — Hito 12 IPC
Implementación experimental de dos contextos EL0 y un grant fijo revocable. Perfil IPC separado para no modificar el uso de shell y kernel mínimo. Mailbox FIFO de dos mensajes por extremo, 64 B, send no bloqueante y receive bloqueante; IRQ devuelve al coordinador. Reaper fuera de excepción. Pruebas Python existentes 32/32 locales; Zig/QEMU pendientes en CI. ADR 0012: TTBR0 común/BBM-TLBI, sin ASID ni SMP, sin espera UART por IRQ ni integración shell multiproceso todavía.
- CI #53: error de compilación por usar la palabra reservada `resume` como identificador de función. Corregido a `resumeSlot`; repetir CI antes de integrar.

- CI #54 verificada (https://github.com/Dekeitt/nano-os/actions/runs/52130668242), código commit 9a0d6ed7b7828ec80338cf99ffd8eff62b82cf02. 32 Python, 49/49 Zig, 49/49 pasos por modo, 14 QEMU arranques. 4 IPC boots × 2 sesiones; 16 procesos retirados, 8 grants revocados, 4 fallos RO reales ESR 0x9200004f/FAR 0xc01fc000. Cada sesión: 8 reanudaciones, 2 bloqueos, 4 preempciones, 2 FD cerrados y cero mensajes descartados; 13 marcos recuperados.
- IPC ReleaseSmall 57.912 B ELF / 80.220 B PT_LOAD y 7909/16101 PMM libres antes/después, 7896/16088 durante; Debug 1.398.384 B / 289.420 B, 7858/16050 y 7845/16037. Mailbox 328 B y Slot 1936 B por proceso; memoria dinámica total 52 KiB. Mínimo ReleaseSmall 25.120 / 40.860 B sin cambios; shell 66.120 / 83.628 B (+228 PT_LOAD); probe 82.712 / 102.640 B (+172). Debug mínimo 1.242.904 / 193.876 B; shell 1.392.976 / 284.244; probe 1.492.760 / 336.444.
- Siguiente: hito 13 framebuffer software y primitivas gráficas, sin copiar interfaz de otros SO. Medir transferencia/repintado, mantener aislamiento y evitar hardware físico hasta elección. IPC no integrado aún en shell; no se ha probado paso de instalación ipc-image, latencia, consumo ni hardware real.


## 2026-12-27 — Hito 13: gráficos
- Perfil gráfico original, 320×240 XRGB8888, 75+1 marcos dinámicos, raster independiente, dirty rectangle y backend VirtIO GPU MMIO moderno con fences. QMP screendump para comparación completa de ambas fases. 3200 cambios previstos (12800 B de región frente a 307200 completa).
- Python previos 32/32 locales; oráculo genera 3200 cambios exactamente, PNG 1781 B del oráculo (no es captura QEMU). CI Zig/QEMU pendiente. Sin herramientas locales. ADR 0013: perfil separado, QEMU TCG coherente, sin GPU hardware, GUI ni FPS medidos.

- Resultado [CI #58](https://github.com/Dekeitt/nano-os/actions/runs/52132369069) sobre cbccae12326b7a56a5044bdd046b43da39ecb054: 32 Python, 52/52 Zig y 56/56 pasos por modo; 18 QEMU arranques, cuatro gráficos. 8 capturas QMP exactas, 3200 píxeles cambiados por actualización, 11 comandos y 76 páginas recuperadas por sesión, IRQ posterior. Primera CI completa en verde, PNG 1781 B real extraído de logs, inspeccionado y guardado en docs/capturas/hito-13-qemu.png.
- GFX ReleaseSmall 37.408 B ELF / 50.512 B PT_LOAD, 7915/16107 marcos libres antes/después, 7839/16031 durante; Debug 1.334.800 / 240.044 B, 7868/16060 antes/después, 7792/15984 durante. Mínimo, probe, shell e IPC ReleaseSmall idénticos al hito 12. GFX 75 páginas FB + 1 cola, 1 tabla MMU adicional de bus; no confundir memoria cargable y dinámica.
- Siguiente hito 14 gestor de ventanas/entrada, compositor EL0 y capacidades explícitas; no copiar diseños de otros sistemas. Perfil gráfico no contiene shell/IPC concurrente, falta integración y eventos IRQ de entrada. No se ha medido FPS, latencia, ni probado hardware físico/terminal humana/instalación graphics-image.

## 2026-12-27 — Hito 14: escritorio EL0

- Compositor independiente, dos ventanas, foco, arrastre, cierre, reapertura,
  cursor, redibujado por rectángulo; entrada VirtIO teclado/ratón.
- ABI experimental 10/11/12; lote máximo 16 rectángulos/256 B, validación
  completa y presupuesto de píxeles. MMIO y DMA solo EL1. 78 páginas DMA
  más marcos ELF; reset confirmado antes de liberar. ADR 0014.
- 32 pruebas Python previas aprobadas localmente; nuevo smoke compila en
  Python. Zig/QEMU pendientes en CI. No se mide latencia, FPS ni placa física.
- CI #62: 55/55 Zig nativas, ELF de usuario compila; el script de embebido
  rechazó el nombre nuevo por su whitelist. Se añade nano_desktop_image y
  se vuelve a ejecutar CI; no integrado en main.
- [CI #63](https://github.com/Dekeitt/nano-os/actions/runs/52134404787),
  09cf058210dc671ff280e5859a251bfc92378a70: success, 32 Python, 55/55 Zig,
  67/67 pasos por modo, 22 arranques QEMU (4 escritorio). 28 capturas
  exactas, 3 lotes rechazados por sesión, 84 marcos recuperados (336 KiB:
  78 DMA + 6 ELF/tablas), ticks posteriores. PNG real 1100 B, idéntico
  en ambos modos.
- Escritorio ReleaseSmall 62.016 B ELF / 79.876 B PT_LOAD,
  7908/16100 libres antes/después, 7824/16016 durante. Debug 1.479.008 /
  329.500 B, 7847/16039 antes/después, 7763/15955 durante.
  Mínimo, probes, shell, IPC y GFX ReleaseSmall sin cambio.
- Seis actualizaciones: 666292 B frente a 1843200 B de regiones completas
  (-63,85%); movimiento cursor 5472 B (-98,22%). No es medida de tiempo
  ni tráfico total. Sigue siendo un solo compositor con dos paneles
  internos, no un servidor multiproceso. Pendiente IRQ de entrada (10 Hz),
  prueba de instalación desktop-image, hardware físico y latencia/FPS.
- Siguiente: Hito 15 aplicaciones originales, conectar IPC y compositor
  y probar aislamiento de ventanas de cada aplicación antes de ampliar UI.

## 2026-12-27 — Hito 15: aplicaciones gráficas independientes

- Perfil apps: cuatro ELF privados, router estrella sobre 3 Mailboxes de
  hito 12, SVC 8/13, permisos por rol, editor 40 caracteres y guardado RAM,
  calculadora entera, explorador de raíz RO; compositor texto 5×7 y mosaico.
- Smoke QMP prevé 20 capturas, 26 mensajes, 14 denegaciones, 6 punteros
  inválidos, un fallo MMIO selectivo de calculadora y recuperación exacta.
  32 Python locales aprobadas, oráculo produce 20 imágenes distintas.
  Zig/QEMU pendientes en CI.
- ADR 0015, no segundo framebuffer, sin grants, apps/desktop separados;
  sin Unicode, apps dinámicas, disco ni hardware real.
- CI #67: 65/65 pruebas Zig nativas aprobadas y perfiles anteriores
  ReleaseSmall arrancan; compilación del compositor falla por espacio
  asimétrico alrededor de '*'. Corrección sintáctica, repetir CI.
- CI #68: otra comprobación de compilador detecta que variable event
  oculta el método event del modelo. Renombrada key_message, 65 nativas
  siguen verdes; no se integra hasta smoke completo.
- [CI #69](https://github.com/Dekeitt/nano-os/actions/runs/52136776310)
  de3dff3672bd5002139ac1e2b86d56fa9a3f8b46: success, 32 Python, 65/65
  Zig y 88/88 pasos por modo, 26 QEMU arranques (4 apps). 80 capturas
  exactas en apps (116 incluyendo H13/H14), PNG real 1698 B idéntico
  ReleaseSmall/Debug. 26 mensajes, 28 bloqueos, 95 reanudaciones, una
  IRQ preventiva, 14 denegaciones, seis EFAULT por sesión, un fallo
  real del cliente calculadora ESR 0x9200000f/FAR 0xa000000. 3 procesos
  restantes sin fallo, salidas 0, cero FD o mensajes pendientes; note.txt
  guardada en RAM y leída por el explorador.
- Perfil apps ReleaseSmall 111.216 B ELF / 138.204 B PT_LOAD,
  7894/16086 libres antes y después, 7791/15983 durante. Debug
  1.554.864 B / 395.068 B, 7830/16022 antes/después, 7727/15919 durante.
  25 marcos privados (7+6+6+6) + 78 DMA = 103 (412 KiB) recuperados;
  router 984 B estático. Seis perfiles anteriores sin cambio ReleaseSmall.
- 19 transferencias parciales 2075648 B vs 5836800 B, ahorro de región
  64,44%; cursor 4032 B. No latencia/FPS/consumo medidos, no hardware
  físico ni paso apps-image probado. Mosaico fijo y texto 5×7: no
  confundir con el arrastre de ventanas del perfil H14. Entrada por tick.
- Siguiente: Hito 16 VirtIO Block y FAT sobre imágenes desechables,
  validar persistencia tras reinicio y política de acceso desde VFS.

## 2026-12-27 — Hito 16: almacenamiento persistente

- VirtIO Block MMIO moderno, 1 página DMA, sector 512 B, una petición,
  RO/FLUSH, reset antes de recuperar. FAT16 raíz 8.3, cadenas acotadas
  validadas (espejos, ciclos y propiedad); VFS y shell ELF.
- RMW + FLUSH para archivos existentes de un clúster y tamaño fijo.
  Lector fragmentado hasta 4 KiB. No creación, extensión, truncado ni
  cambios a metadatos. Sin journal, no montar discos físicos.
- Generador FAT16 host exclusivo, dos arranques del mismo disco más
  RO/corrupta, comparación completa de bytes del host; 34 Python
  aprobadas localmente; Zig/QEMU pendientes CI. ADR 0016.
- [CI #74](https://github.com/Dekeitt/nano-os/actions/runs/52158909553): success, commit 91180b51c52488040a86b77144a0b68119a5bf87,
  34 Python, 70/70 Zig y 97/97 pasos por modo. 42 arranques QEMU
  (16 de almacenamiento). En cada combinación 32/64 MiB y
  ReleaseSmall/Debug, escritura y FLUSH (26 lecturas, 1 escritura,
  1 flush), reinicio (21 lecturas), RO (15) y corrupción (8).
  Solo el intervalo de 16 B en sector 74 cambia en 4 MiB de imagen;
  SHA-256 5c4fdd7f6da9cb2080c50336aaf64d8092a4b14fb79a8e7162149023abc6b776.
- ReleaseSmall 57.920 B ELF / 80.028 B PT_LOAD, 7909/16101 libres
  antes/después, 7902/16094 durante. Debug 1.435.944 B / 305.932 B,
  7853/16045 antes/después, 7846/16038 durante. 1 DMA + 6 ELF/tablas
  = 7 marcos (28 KiB) recuperados; corrupta devuelve solo DMA.
  Reloj activo después de cada sesión. Siete perfiles anteriores
  ReleaseSmall sin cambio, incluido mínimo 25.120 / 40.860 B.
- No se ha comprobado el paso específico storage-image/demo manual,
  latencia, throughput, hardware real ni fallo de alimentación.
- Hoja de ruta inicial verificada. Siguiente propuesta: consolidar VFS
  y persistencia de apps, mantener ABI y aislamiento, introducir
  métricas antes de optimizar.

## 2026-12-27 — Hito 17a: optimización guiada por medidas

- Identificadas lecturas repetidas de FAT y datos. Ventanas FAT por
  montaje, tag en el scratch de VFS, invalidación anterior a RMW.
- Benchmark A/B en RO con verificación de bytes y recuentos, host
  arranque al marcador serie, ReleaseSmall/ReleaseFast; ADR 0017.
  Nuevas pruebas de cambio de ventana, espejos, invalidación incluso
  ante FLUSH fallido y parser de benchmark. CI pendiente.
- CI #76 (https://github.com/Dekeitt/nano-os/actions/runs/52161969426):
  success, 36 Python, 73/73 Zig y 97/97 pasos por modo, 42 smoke y
  42 arranques de benchmark (40 de tiempo host + 2 instrumentados).
  Mediana de montaje Small 506,050 -> 152,548 μs, lectura 700 B
  221,913 -> 80,243 μs. Detectados +16 B PT_LOAD en perfiles no FAT:
  contador ensamblado en la misma sección .text.cpu. Se mueve a
  un fichero enlazado solo en benchmark; se añade smoke 8 MiB para
  mínimo, almacenamiento y apps. Nueva CI antes de integrar.
- [CI #77](https://github.com/Dekeitt/nano-os/actions/runs/52162452300): success, 36 Python, 73/73 Zig y 97/97 pasos por modo,
  48 smoke y 42 arranques adicionales de benchmark. Small 455,123 →
  126,993 μs montaje (-72,10%), 189,736 → 68,559 μs lectura (-63,87%);
  Fast 394,695 → 114,997 y 175,965 → 61,149 μs. Host al marcador
  24,053/30,742 ms (32 MiB mínimo/almacenamiento), 24,307/31,914
  (64 MiB). Ver muestras CI 76 y 77 en docs/benchmarks/.
- Lecturas del smoke 26→9 / 21→7 / 15→5 / 8→4; datos y FLUSH
  conservados. Siete perfiles anteriores ELF/PT_LOAD exactos al H16.
  Storage Small 57.920/80.108 B, mismo ELF y +80 B PT_LOAD; Debug
  1.436.888/307.532 B. Sin nuevo marco PMM.
- 8 MiB (Small): mínimo 1775 libres, storage 1758 durante y 1765
  después, apps 1647 durante y 1750 después. 20 capturas exactas,
  26 mensajes y fallo aislado en apps; cuatro boots storage. Perfiles
  separados, no RAM mínima absoluta ni medidas de placa física.
- No se ejecutó otro SO, solo comparación documental. No medir
  latencia de syscall/IPC, escritura, FPS ni consumo en esta subfase.
  Siguiente H17b: integración de apps con FAT persistente (issue #16).

## 2026-12-27 — Hito 17b: escritorio FAT16 integrado

- Nuevo perfil gráfico persistente, reutiliza IPC/GUI, backend FAT16
  cacheado y ABI v1. SVC I/O se ejecuta en coordinador con rama activa,
  permisos por rol y tabla FAT por proceso. Reset antes de liberar DMA.
- Nota ASCII fija de 16 B, carga al iniciar y F2 RMW + FLUSH; no cambia
  metadatos. QMP con oráculo visual, escritura, reinicio, RO, FAT corrupta,
  fallos de clientes y reaper de FD. 37 Python locales en verde.
- ADR 0018 y docs/17b-integracion.md; Zig/QEMU pendientes CI.
- [CI #79](https://github.com/Dekeitt/nano-os/actions/runs/52169265289): success, 37 Python, 74/74 Zig, 120/120 pasos por modo.
  68 smoke (20 persistentes) + 42 benchmark; 110 capturas exactas
  nuevas. 5 matrices 8/32/64 MiB Small y 32/64 MiB Debug.
- Guardado 7 lecturas, 1 escritura y 1 FLUSH; reinicio/RO 5 lecturas,
  corrupta 4, sin escrituras. Comparación de imagen íntegra SHA-256
  e3a2ecb2e9a7f85b19cff1551a6c561f26a2b3f9ddfda8145226408e2d448626.
  Fallo de calculadora separado; tras reboot fallo de editor reap
  closed=1 y resto sin fallo. PNG real 1851 B idéntico Small/Debug.
- Small 115.312/143.472 B, Debug 1.615.328/426.436 B. Libres
  Small 7893/16085 antes/después, 7789/15981 durante; Debug
  7823/16015 antes/después, 7719/15911 durante. 104 páginas = 416 KiB
  recuperadas (78 GPU/input, 25 privadas, 1 disco).
- 8 MiB Small: 1749 libres antes/después, 1645 durante; 1612 KiB
  no libres incluye prefijo DTB. Ocho ELF previos exactos Small;
  PT_LOAD desktop -8 B, apps RAM -24 B. Mínimo 25.120/40.860 B intacto.
  A/B del H17a Small 717,342→220,498 μs y 314,231→113,166 μs
  (no comparar absoluto entre runners). No hardware real, demo manual,
  tiempo de escritura/IPC/FPS, IRQ ni fallo eléctrico.
- H17 cerrado: siguiente H18, IRQ de entrada y medición de latencias.

## H18 — IRQ de entrada

- Rutas SPI del DTB validado y GICv2, ACK/EOI fuera de procesamiento de eventos, WFI sin carrera en perfil persistente.
- A/B de latencia con reloj invitado y host, ráfagas y píxeles exactos. 39/39 Python local; Zig/QEMU pendientes de CI.
- CI #82: 75/75 tests Zig; regresiones de escritura 32 MiB en perfil persistente y almacenamiento sin IRQ. Se añade plazo físico de Block.request y diagnóstico; sin relajar oráculos ni eliminar fail-stop. Pendiente nueva CI.
- CI #83: compilación, 39 Python, 75/75 Zig y 120/120 pasos Small/Debug; benchmark H17a y 8 MiB correctos. Benchmark H18 abortó al esperar marcador serie `INPUT: poll` con LF en vez de aceptar CRLF. Se corrige el oráculo, sin tocar el kernel.
- CI #84 success: 39 Python, 75/75 Zig, 120/120 paso por modo, 68 smoke + 42 H17a + 10 A/B entrada. En 32 MiB Small QMP→frame teclado 64,435→3,254 ms, ratón 46,423→2,999 ms; 1531→1215 sondeos en las cinco combinaciones, 219 ticks sin sondeo. 104 páginas recuperadas en 8/32/64 MiB; 119.408 B ELF. [Muestras y límites](18-input-irq.md).

## H19 — Daño gráfico acotado (27-12-2026)

- Daño de glifos/cabeceras y dos regiones disjuntas, un flush, un framebuffer. A/B instrumentado, pruebas exactas y conteo de páginas.
- 40/40 Python local; Zig/QEMU verificados en CI #87.

- [CI #87](https://github.com/Dekeitt/nano-os/actions/runs/52175268197):
  success, 40 Python, 78/78 Zig, 122/122 pasos por modo. Regresiones
  68 smoke + 42 H17a + 10 H18; H19 10 sesiones, 455 frames y 440 capturas
  exactas. Disco RO íntegro, persistencia y reloj correctos.
- Por sesión 5.549.956→738.824 B (-86,69 %), 4.292.766→646.420
  píxeles escritos (-84,94 %), 20.100→2.300 dibujos, 92→106 comandos.
  Edición 72.000→140 B, salto largo 185.760→640 B; no repintar al
  saturar cursor. 32 MiB Small raster edición 85→9 µs, salto 190→14 µs.
  Host QMP→frame edición 2,772→2,168 ms, salto 2,758→2,171 ms.
  Inicial/cercano más caros; no prometer ahorro de energía ni FPS.
- 104 páginas dinámicas recuperadas, Small 119.408/148.672 B
  ELF/PT_LOAD, Debug 1.646.008/444.508 B; +0/+1 páginas estáticas vs H18.
  8 MiB Small 1748 páginas restauradas (1644 durante sesión). Mínimo 25.120/40.860 B intacto.
  [Muestras y límites](19-gpu-damage.md). Siguiente propuesta H20: reposo
  tickless del escritorio persistente, sin cambiar otros perfiles/ABI.

## H20 — Reposo eficiente (28-12-2026)

- Separar reloj de IRQ, desarmar CNTP exclusivamente al dormir con todas las ramas bloqueadas y rearmar al despertar. PPI de nivel, WFI enmascarado, plazo one-shot de cierre.
- A/B de 6 ventanas por sesión, reloj, entrada, preempción y escritura. 42/42 Python local; Zig/QEMU verificados en CI #110.

- [CI #110](https://github.com/Dekeitt/nano-os/actions/runs/52248334589):
  success, 42 Python, 80/80 Zig, 124/124 pasos por modo. 68 smoke
  + 42 H17a + 10 H18 + 10 H19 + 10 H20; 120 frames, 100 capturas
  exactas en H20, 60 ventanas, 240 eventos y 5 plazos one-shot.
- 254→0 IRQ de reloj, 284→30 WFI, 255→255 quanta de tiempo en
  ventanas medidas. Sesión completa 309→50 WFI, 259→0 despertares
  solo reloj. Preempción EL0 16→15, tres en cada B. Host CPU 60→0 ms
  contabilizados con resolución de 10 ms (~24 s por variante):
  no energía ni garantía de latencia física.
- 104 páginas dinámicas recuperadas, Small 119.408/148.692 B ELF/PT_LOAD,
  Debug 1.653.128/445.684 B; +0/+1 páginas estáticas vs H19.
  8 MiB restaura 1748 páginas; mínimo 25.120/40.860 B sin cambio.
  [Muestras y límites](20-idle-tickless.md). Propuesta H21: reducir
  sondeo de VirtIO Block conservando deadline, FLUSH y recuperación.


## H21 — Espera eficiente de VirtIO Block (28-12-2026)

- DTB/SPI, ACK MMIO, EOI GIC; esperar used.idx con WFI enmascarado y
  CNTP_CVAL absoluto de tres segundos; solo armar cuando pendiente y
  restaurar quantum al salir. Fail-stop hasta reset; conservar una
  petición, una página DMA, FLUSH y ABI. 44/44 Python local.
- [CI #120](https://github.com/Dekeitt/nano-os/actions/runs/52252138072):
  44 Python, 80 Zig, 124/124 pasos por modo, success. 68 smoke, 42 H17a,
  10 H18, 10 H19, 10 H20; H21 40 sesiones + 2 probes, 300 capturas exactas,
  280 peticiones (140 por backend), diez escrituras y diez FLUSH por
  backend, disco íntegro esperado. Timeouts 3003,539/3003,695 ms con
  IRQ real, destino no copiado, reintento negado, reset y reloj restaurados.
- Sin límite: 30.542.999→136 consultas, CPU QEMU 1740→1630 ms.
  A 20 IOPS: 214.207.452→138, CPU 2610→1540 ms (-41 %), tiempo host
  total 5397→5425 ms (+0,51 %). 140 IRQ used, cero config/empty.
  Mediana de plazo libre 60→110 µs; beneficio es menor sondeo, no
  mejora demostrada de tiempo total, ni de energía física.
- 104 páginas dinámicas recuperadas, Small 123.504/149.748 B ELF/PT_LOAD,
  Debug 1.662.304/449.300 B; +1 página estática por modo contra H20.
  Normal 8 MiB restaura 1747 (1643 durante sesión). Mínimo 25.120/40.860 B.
  Sin hardware real ni concurrencia asíncrona; no se probó reset fallido.
  [Muestras y límites](21-block-irq.md). Propuesta H22: auditar espera GPU.

## H22 — Espera de GPU con plazo físico (28-12-2026)

- Se factoriza el manejo de rutas SPI y ACK VirtIO, con estado separado
  por dispositivo. GPU síncrona conserva una petición, fences y dos
  descriptores; sondeo persistente con plazo físico de 3 s, IRQ con
  comparador absoluto CNTP y WFI, sin ampliar DMA. Fail-stop ante fallo
  post-publicación; conservar framebuffer y cola hasta reset.
- [CI #129](https://github.com/Dekeitt/nano-os/actions/runs/52254179756):
  46 Python, 80 Zig, 124/124 pasos por modo, success. Regresiones H01–H21.
  H22: 10 sesiones, 450 frames, 440 capturas exactas, 1130 comandos,
  2 probes con IRQ vacía y timeout real, 8 sesiones smoke adicionales
  de GPU IRQ, Block por sondeo. 104 páginas dinámicas recuperadas.
- A/B de #129: 24.323.114→1.113 consultas, 146,395→51,501 ms de suma
  invitada, P95 1810→176 µs, P99 2047→338 µs; mediana 55→74 µs, 50→0
  comandos >=1 ms. CPU QEMU 1990→1880 ms, total host 12067→11419 ms;
  mediana QMP→frame 3,380→3,359 ms. No confundir con FPS ni energía.
- Timeout Small/Debug 3003,233/3003,331 ms: una IRQ vacía atendida,
  una IRQ de plazo, fence 4, reintento rechazado, las 76 páginas
  retenidas hasta reset y recuperadas; tick vuelve a funcionar.
- Basándose en la reducción de esperas largas, se cambia default
  persistente a GPU IRQ en `61718ca`; A queda disponible. Se requiere
  nueva CI con GPU y bloque IRQ por defecto, sin instrumentación.

- [CI #130](https://github.com/Dekeitt/nano-os/actions/runs/52300076698):
  success; 46 Python, 80 Zig, 124/124 pasos por modo; rutas GPU/Block
  simultáneas, 68 smoke históricos + 42 H17a + 10 H18 + 10 H19 + 10 H20
  + 40 sesiones y 2 probes H21 + 10 sesiones, 2 probes y 8 smoke H22.
  Repetición H22: 16.573.213→1.106 consultas, suma 176,017→79,825 ms,
  P95 1763→277 µs, mediana 78→129 µs; 67→0 comandos >=1 ms; 565 fences
  por lado, todo píxel, disco y página correctos. CPU host 2260→2200 ms.
- Small normal 127.600/151.320 B ELF/PT_LOAD; Debug 1.671.920/454.620 B;
  +1 página estática frente a H21 por modo, 104 dinámicas intactas.
  8 MiB normal 1746 libres restauradas; mínimo 25.120/40.860 B.
  [Resultados y límites](22-gpu-wait.md). Integrar B por defecto; no
  hardware real ni garantías de latencia/consumo. Propuesta H23: auditar
  recuperación segura del DTB, hasta 255 páginas posibles, no medidas.

## H23 — Recuperar memoria de arranque (28-12-2026)

- Se distingue guarda y kernel de reservas reales del DTB; el PMM
  reutiliza sus dos bitmaps (sin estado nuevo ni API de desreserva).
  Se valida todo antes de limpiar páginas libres; no consultar DTB
  tras physical.init. No initrd, firmware extra ni cambio del ELF/ABI.
- [CI #138](https://github.com/Dekeitt/nano-os/actions/runs/52309748318):
  success, 47 Python, 83 Zig, 124/124 pasos por modo y regresiones H01–H22.
  Cuatro probes verifican saneado previo, agotamiento, reuso y hojas
  EL1 RW/NX, EL0 denegado y guarda sin traducción; casos Zig de reservas
  parciales, adyacentes, mapa lleno, conflicto, initrd y desbordamiento.
- A/B H23 20 sesiones/180 capturas exactas, FAT16 completo idéntico
  tras escritura, 7 lecturas/1 write/1 flush cada una, 104 marcos
  dinámicos recuperados. Ganancia neta idéntica en los 10 pares:
  255 páginas/1020 KiB; 7 tablas MMU sin aumento, 39/112 páginas
  estáticas Small/Debug sin aumento. Raíz B 0x40001000.
- 8 MiB Small persistente 1746→2001 libres restauradas, 1642→1897
  durante sesión. Memoria no libre en sesión 1624→604 KiB.
  Normal mínimo 25120/41376 B ELF/PT_LOAD; persistente Small
  127600/151868 B, Debug 1673888/456092 B.
- Medianas A/B saneado Small 0,008→7,375 ms, Debug 0,015→0,484 ms;
  map Small 1,985→2,027 ms, Debug 7,420→7,737 ms; host primer frame
  Small 144,612→151,866 ms, Debug 163,556→165,783 ms. Coste una vez,
  aceptar B por ahorro de RAM, no afirmar boot más rápido. Sin hardware
  físico ni medición de energía. [Informe y datos](23-boot-memory.md).
- H24 propuesto: auditar la diferencia Small/Debug de saneado y probar
  escrituras por palabra, después consulta de bloque MMU sobre bitmap
  sin estado duplicado. Medir ambas mejoras independientemente.


## H24 — Saneado y mapa de RAM rápidos

- Dos optimizaciones independientes: u64 explícito de Zig para saneado
  Small, y comprobación de extremos contiguos más máscaras de reservas
  para bloques MMU. Sin estado persistente ni cambio de W^X, MMIO o ABI.
- CI #145 falló en script factorial por un `done` ausente; corregido
  con comprobación Bash. [CI #147](https://github.com/Dekeitt/nano-os/actions/runs/52353379564)
  success, 50 pruebas Python, 86 Zig, 126/126 pasos en ambos modos.
  40 sesiones (360 capturas) factoriales, FAT16 exacto, 104 páginas
  dinámicas y 7 tablas intactas; todas las regresiones incluidas.
- Medianas Small: saneado 4,856→0,602 ms, mapa 1,701→1,023 ms,
  conjunto 6,620→1,631 ms (-75,4 %), primer frame 146,800→141,490 ms.
  Debug: mapa 6,160→2,849 ms, conjunto 6,853→3,369 ms. Adoptar
  memset en Debug por ~3x frente a u64, bitmap en ambos.
- Consultas 512→8 por bloque alineado. ELF Small mínimo/persistente
  intacto; PT_LOAD +120/+100 B. Mismas páginas estáticas normales
  (39/112 persistente), 7 tablas y 104 dinámicas. Debug instrumentado
  bitmap 113 páginas: H23 A/B neto 254 en Debug por 255 en Small.
  Small 8 MiB 2001 restauradas/1897 libres durante sesión.
- Desensamblado Debug confirma memset vectorial y stores u64; Small
  sin símbolos, extracción por nombre vacía. QEMU TCG, no hardware.
  [Informe](24-boot-speed.md), [datos](benchmarks/h24-boot-speed.json).
- H25: optimizar allocateRun/freeRun por palabra, conservar first-fit
  y errores/rollback sin nueva estructura ([issue #25](https://github.com/Dekeitt/nano-os/issues/25)).


## H26 — Auditoría de rutas calientes

- Perfil de instrucciones de invitado del sistema completo (plugin TCG,
  `tests/tcg_profile.py`). Dominaban una espera activa de hasta 100 ms en
  la calculadora, heredada como autoprueba de preempción, y el memset byte a
  byte de compiler_rt en Small; ningún subsistema ya optimizado.
- Cambios: `mem.S`, consola por IRQ+WFI, ELF embebidos compactos, una sola
  validación de origen por SVC, relleno gráfico por bloques, autoprueba
  de preempción opcional. Sin cambio de ABI ni de W^X.
- Frente a H24, Small 32 MiB: primer frame 19,92→1,20 M instrucciones y
  158,9→77,8 ms host; sesión 24,44→2,08 M. Shell en reposo 100→0,5 % de
  un núcleo; shell de disco 50,27→0,46 ms por respuesta. ELF persistente
  127.600→86.640 B, +10 páginas libres.
- Se invierte el defecto u64 de H24 en Small: con `mem.S` memset gana. El
  factorial H24 de CI usa `-Dmem-asm=false` para conservar su sentido.
- Fallo durante el trabajo: el validador rechazaba los marcadores nuevos en
  el arranque normal de su fixture; corregido el filtro de la prueba.
- Local: 126/126 pasos y 88/88 pruebas Zig en Small y Debug, 52 Python,
  humo a 8 MiB y benchmarks H17–H24 completos. Mismo conjunto en verde en
  [CI #152](https://github.com/Dekeitt/nano-os/actions/runs/52356916262). TCG, no
  hardware. [Informe](26-hot-paths.md).
- El paso de CI de consola usaba `| tee` sin `pipefail`: un fallo habría
  quedado oculto. #152 midió bien, pero no podía fallar por esa prueba;
  corregido con `shell: bash`.
- H25 pierde prioridad: allocateRun/freeRun no aparecen en los perfiles.


## NanoBench — integración en main

- La rama partía de H19. Se fusiona con H20–H26; único conflicto, en
  `ci.yml`. Los parches de instrumentación aplican sobre el kernel actual.
- Local sobre el árbol combinado: 126/126 pasos y 88/88 pruebas Zig en
  Small y Debug; pruebas de protocolo Python; campañas de kernel, IPC
  (validación, envío directo, fase, retorno rápido) y cómputo/syscall; informe
  de CI con referencia, que falla ante una regresión sintética.
- Perfil IPC válido desde 2 MiB. Se mantiene la decisión de no promover
  envío directo ni retorno rápido: el segundo mejora cerca del tick y
  empeora lejos (ratios medianos 0,81–0,91 y 1,13–1,22).
- `timeout` de la CI principal 15→25 min: H26 ya tardaba 12.
- El 404 de KolibriOS no era una retirada: el servidor había comprimido la
  misma imagen a `.img.zst`. SHA-256 idéntico tras descomprimir; el
  descargador prueba ambos nombres. [ADR 0027](adr/0027-nanobench.md).

## NanoBench — calibración robusta y CI sin duplicados

- La primera calibración en `main` se rechazó por un arranque ruidoso de
  cinco. Al revisar 22 informes de CI, los picos no son raros: 4–10 % de los
  arranques, de 1,2× a 4×.
- La idea inicial, 15 arranques, no servía: con 15 el p95 sigue siendo el
  máximo. Ni siquiera 20 bastan solos; también cambia qué rechaza. Los límites
  no se tocan. [ADR 0027](adr/0027-nanobench.md), revisión 2.
- Repetición local de los diez commits: candidato creado, sin aprobar, con
  cuatro avisos de `ee88628`. La regla anterior habría rechazado esos mismos
  datos.
- CI: fuera las ejecuciones dobles por PR, y caché de paquetes y Zig.

## H28 — Optimización de todo el kernel

- Partida: `main` tras el PR #28. Perfil TCG 32 MiB Small: arranque
  1.199.519→568.879 instrucciones, sesión 2.078.024→1.001.913. ELF persistente
  86.640→78.464 B y tres páginas menos de kernel.
- Auditorías internas solo al cambiar un mapeo (Debug: siempre), TLBI por VA o
  ASID, un recorrido del DTB, mapeo por tramos, relleno y copias por bloques.
- Fallo previo encontrado: accesos desalineados antes de la MMU, invisibles en
  QEMU. Se activa `SCTLR_EL1.A` en el arranque y `strict_align` en el kernel.
  El primer intento, corregir solo `writeHex`, dejaba tres imágenes fallando.
- `zig build mem-test`: 139.520 comparaciones de `mem.S` con alineación estricta.
- Local: 133/133 pasos en Small, 132/132 en Debug, 99/99 pruebas Zig, 52+41
  Python. TCG, no hardware. [Informe](28-kernel-optimization.md),
  [ADR 0029](adr/0029-kernel-optimization.md).

## H29 — Cambio de contexto e IPC directo

- ASID con raíz L1 por proceso (VA de 32 bits), frame de 816→352 B, entrega de
  mensajes sin buzón y relevo dentro de la excepción. Ida y vuelta IPC de 8 B:
  10.376 (main) → 4.780 (H28) → 2.608 instrucciones; syscall trivial 428→240→207.
- El perfil señaló algo no previsto: devolver el plan de acceso por valor
  costaba un `memcpy` por syscall. Corregido, −29 % de la ida y vuelta.
- Fallo propio encontrado: H28 había cambiado el texto que buscaba el experimento
  NanoBench `send-direct`; su workflow habría fallado. Corregido el patrón.
- La primera versión sumaba una página al escritorio (736 B sobre la frontera).
  Recuperada colocando el ensamblador en el hueco previo a los vectores.
- Cuatro mutaciones deliberadas (SIMD, fuga, `SP_EL0`, espacio) fallan como deben.
- `kvm_profile.py` prepara el perfil de ciclos en ARM64 físico; **sin ejecutar**
  por falta de hardware. QEMU tampoco puede demostrar el beneficio del ASID ni
  detectar un TLBI ausente. [Informe](29-context-switch.md),
  [ADR 0030](adr/0030-context-switch.md).
- Local: 133/133 pasos en Small y 132/132 en Debug, 100/100 pruebas Zig, 55+46
  Python, pasos de benchmark H17–H24 de `ci.yml` y campañas NanoBench de kernel,
  IPC, fase y retorno rápido.
- **La primera CI del PR falló** en el arranque factorial: en Debug con
  `-Dmem-asm=false`, las rutinas de `compiler_rt` compartían nombre de sección con
  `mem.S` y no cabían antes de los vectores. `mem.S` usa ahora secciones propias.
  No se vio antes porque el script local de los pasos de CI informaba siempre de
  éxito; corregido y repetidos todos los pasos, con el código de salida real.
- Prueba intermitente previa, también en `main` (5 de 24 con la máquina saturada):
  la sonda de plazo de disco omite el aviso, y a veces QEMU completa la lectura
  igualmente (`BlockUnexpectedCompletion`). Pendiente; no se ha tocado la prueba.

## H30 — Orden de texto y consola silenciosa

- Un texto es una orden del lote de dibujo. Primera pantalla: 59→3 llamadas y
  936→29 órdenes. Arranque 533.255→366.940 instrucciones, sesión 932.802→647.617.
- El rasterizado del kernel no baja: hace ahora el trabajo de los glifos.
- `frame=` por serie solo con `-append frame-log`; las pruebas usan el binario real.
- Resuelta la intermitencia anotada en H29: era `ioeventfd` de QEMU. 8 fallos de 72
  con carga, 0 de 72 sin él; se desactiva solo en las sondas de plazo.
- Fallos propios durante el trabajo: el kernel H14 exigía tres rechazos exactos
  (ahora seis) y el A/B gráfico, 25 páginas; el compositor de referencia ocupa 24.
- Local: 133/133 pasos en Small, 132/132 en Debug, 103/103 pruebas Zig, 55+46
  Python y pasos de benchmark H17–H24 de `ci.yml`, con código de salida real.
  TCG, no hardware. [Informe](30-text-order.md), [ADR 0031](adr/0031-text-order.md).
- **La CI de la rama falló** en la comparación con `main`: `fill_pixels` subía.
  La instrumentación contaba el recuadro de cada texto, no los píxeles escritos.
  Corregida, las 150 cifras exactas de GPU coinciden muestra a muestra con `main`;
  la puerta no se ha tocado. No se vio en local porque el informe no usaba
  referencia, y la subida era visible en las cifras.

## Medición 31 — Disco por bloques

- Prototipo en copia aparte, sin integrar: 4 KiB contiguos 389→111 µs y 64 KiB
  6.131→1.127 µs; fragmentados, sin mejora. Mismas instrucciones: ahorra esperas.
- El escritorio no lee nunca dos sectores de datos seguidos y el límite de archivo
  es 4 KiB. **No se implementa** hasta ampliar ese límite.
- Corrección: al proponerlo se dio por hecho que faltaba una caché de FAT; existe
  desde H17. Las primeras cuentas de instrucciones no valían, incluían el sondeo.
  TCG, no hardware. [Informe](31-disk-measurement.md).

## Opciones de `makeKernel` y diseño de archivos

- `makeKernel` recibía 25 booleanos por posición. Ahora cada imagen nombra lo que
  activa; añadir una opción es un campo. 81 ELF de 9 combinaciones cargan los
  mismos bytes que antes; en 16 cambia la ruta que guarda la información de
  depuración. 133/133 pasos en Small, 132/132 en Debug.
- [Diseño 32](32-file-replace-design.md) y [ADR 0032](adr/0032-file-replace.md),
  **propuestos, sin código**: archivos de 64 KiB, creación y reemplazo con todo o
  nada ante un corte. El modelo prueba unos 700 cortes en cada una de cuatro
  situaciones y detecta tres órdenes incorrectos. Supone sectores indivisibles.

## Hito 31 — Archivos de 64 KiB: lectura

- Tramos en lugar de cadenas y hasta 7 sectores por petición. 4 KiB contiguos:
  8→2 peticiones, 386→99 µs. Fragmentados, igual. Cuesta una página de código.
- 135/135 en Small y 134/134 en Debug. NanoBench: cifras exactas iguales a `main`;
  hubo 116 avisos de tiempo con dos grupos de pruebas a la vez. Dos
  repeticiones a solas aún daban un 8–13 % más en dibujo; con seis y alternando el
  orden la diferencia cambia de signo y queda dentro de la dispersión: es ruido.
- La prueba de QEMU falló primero por una constante mía puesta a ojo (12 lecturas
  de montaje en vez de 8); la cuenta correcta está razonada en el código.
  [Informe](33-large-files.md).

## Hito 31 — Crear y reemplazar archivos

- Todo o nada ante un corte, comprobado sobre el código real con todas las
  combinaciones de sectores pendientes. 137/137 en Small, 136/136 en Debug.
- Tres recuentos exactos de las pruebas nuevas estaban mal en la primera versión;
  se corrigieron razonando la cuenta, no copiando el resultado.
- Dieciséis errores introducidos a propósito: 15 detectados. El que faltaba (restos
  de memoria en el sobrante del último sector) tiene ahora su prueba.
- Guardar 16 B pasa de 0,22 a 0,99 ms en TCG. Es el precio de la garantía.

## Hito 31 — Editor de varias líneas

- 4.000 caracteres sin gastar una página más. 135/135 en Small, 134/134 en Debug.
- La sesión con la nota llena mostró que, al abrir un texto largo, el editor dejaba
  vacía la segunda fila; corregido.
- El primer cursor, una barra de un píxel entre letras, no se distinguía en una
  captura. Sustituido por un subrayado.
- NanoBench impide que editar transfiera más píxeles que `main`. No se ha tocado: el
  cursor no se dibuja donde sobra.
- Los benchmarks comprobaban una escritura y un FLUSH por guardado; ahora exigen seis
  y dos, exactos, porque la nota se reemplaza entera. [Informe](33-large-files.md).

## Hito 32 — Un kernel más ligero

- 556 → 288 KiB en uso y 368.016 → 250.898 instrucciones de arranque.
  137/137 en Small, 136/136 en Debug.
- La primera versión de las franjas *subía* el arranque a 378.636 instrucciones: cada
  franja recorría todas las órdenes. Lo arreglaron descartar por altura, no pintar
  dos veces los paneles y una tabla para el texto.
- La primera caché de nombres del DTB fallaba en 130 de 219 consultas, porque `reg` e
  `interrupts` chocaban. Con los offsets reales delante se eligió otra ranura: 61.
- Los benchmarks de GPU daban por hecho una transferencia por región; ahora cuentan
  una por franja, exacta. El compositor de referencia ocupa una página más.
- La primera pantalla tarda unos 0,2 ms más. [Informe](34-light-kernel.md).

## Hito 33 — Menos de 1 MiB de RAM

- El escritorio completo funciona con 256 KiB; antes no arrancaba con 1.024.
  152/152 en Small, 151/151 en Debug.
- Primer intento con las constantes junto al código: el editor mostraba «NOTE ERROR».
  El kernel rechazaba leer un nombre de archivo desde una página que no fuera asignada;
  ahora admite también las de su propia imagen, y solo esas.
- En Debug apareció `ProcessBootStack`. La pila ya iba al límite antes del cambio, con
  456 bytes libres de 16 KiB; tiene 32 en ese modo.
- Dos errores introducidos a propósito pasaron desapercibidos en la primera pasada.
  Ambos tienen prueba. [Informe](35-under-1mib.md).

## Hito 34 — Editor más grande

- El editor enseña 14 × 24 caracteres en vez de 2 × 20, y el escritorio baja de 256 a
  244 KiB. 152/152 en Small, 151/151 en Debug.
- El programa del editor se pasaba de su página en 1.076 bytes. Sobraban los textos en
  blanco copiados desde constantes y una búsqueda vectorial de 440 bytes para 24 letras.
- El explorador mostraba restos de la línea anterior: `set` había dejado de borrar la
  fila. Lo detectó la comparación de píxeles.
- La primera versión subía el arranque un 9 % y la sesión un 11 %. Comparar por palabras
  y descartar filas por altura los dejaron en 7 y 5.
- NanoBench rechazó la primera distribución: pintaba un 0,26 % más. Se ajustaron las
  medidas de las ventanas. También se cambió la variante de control del benchmark de
  GPU, cuyo coste dependía del tamaño de la ventana.
- Primera ejecución en silicio ARM64, en un ejecutor de GitHub: solo rutinas sueltas,
  porque no tiene KVM. Borrar una página es 32 veces más rápido que con `compiler_rt`.
  [Informe](36-bigger-editor.md).

## Hito 35 — Aplicaciones en TTBR1

- El escritorio baja de 244 a 216 KiB y arranca con esa RAM exacta. 160/160 en Small,
  159/159 en Debug.
- La primera versión se quedó en 220: el código creció 264 bytes y se salió de su página.
  Leer una entrada de la raíz copiaba la raíz entera, 128 bytes, porque Zig indexa por
  valor un array que está dentro de una estructura. Ahora se lee por puntero.
- La primera medida con poca RAM usó por error la imagen del hito 34: `zig build test` no
  reinstala `zig-out`.
- El enlazador avisó de que `.bss` se alineaba a 64 con raíces de 128. Corregido.
- `idle_performance.py` anotaba 28 páginas dinámicas aunque comprobaba 26. Era un resto
  del hito 34.
- Un error deliberado pasó desapercibido y otro sigue sin prueba que lo provoque.
  [Informe](37-user-window.md).

## 2026-12-29 — Campaña experimental de invitados históricos

- Carga común de aritmética de 16 bits y memoria, con oráculos 449 y 385. NanoOS usa solo un demo EL0 aislado: no cambia el kernel.
- Añadidos adaptadores para NanoOS, UNIX V6, MS-DOS multitarea beta y CTSS reconstruido; Multics necesita una terminal DPS8M local preparada.
- Nueve pruebas Python pasan localmente; el oráculo C moderno imprime ambos checksums. No hay Zig, QEMU ni SIMH en el entorno local; falta validar los invitados en Actions. No se declaran comparativas de velocidad ni mínimos de RAM equivalentes.
- Metodología, procedencia, límites y próximas pruebas: [campaña histórica](../benchmarks/historical/README.md).


### Ampliación de NanoBench histórico (29-12-2026)

- Primera campaña: Actions 52574425948 generó cinco trabajos sin runner ni pasos; ningún resultado de invitado. El PR permanece abierto y no se fusiona.
- Añadida suite de 27 servicios POSIX con 32 lotes y 12 observaciones de equidad. Oráculo local C ejecutado, 27 métricas, checksums y ficheros correctos; no es una comparación de invitados.
- 21 pruebas Python pasan localmente (9 históricas, 12 nuevas); carga histórica v2 valida fichero 512 B, C89 legado también. Perfil NanoOS y xv6, Linux mínimo y FreeBSD ARM64, FreeDOS experimental; MINIX/QNX/CP-M/AmigaOS/Oberon requieren preparación local. Multics sigue sin invitado preparado. No disponibles localmente Zig/QEMU/SIMH; los arranques necesitan Actions. [Método y límites](../benchmarks/extended/README.md).

### Validación real local y correcciones (29-12-2026)

- Se consiguió Zig 0.15.2, QEMU 10.0.13 y Open SIMH fijado a `87eb7d5e96f9ce0ee6ac183e20160e5c486b0712`. `zig build` 7/7; `zig build check unit` 58/58, 140/140 pruebas; ambos demos aislados 9/9. Las 24 pruebas Python pasan.
- NanoOS, Research UNIX V6 y FreeDOS: seis ejecuciones reales por perfil, 449/385/512 correctos. V6: el disco original tiene tres duplicados en la lista de libres según icheck; se formatea RK4 desechable y monta en /tmp, sin cambiar la fuente. FreeDOS: COMMAND.COM está en FREEDOS/BIN. Se fijan hashes de las descargas.
- NanoOS 9 métricas EL0 en 32, 8, 4 y 2 MiB; Linux ARM64 Debian 6.12.122-1 y FreeBSD 14.4 ARM64, 27 métricas POSIX y 12 observaciones de equidad cada uno; xv6 11 métricas en ticks. FreeBSD requiere YAML #cloud-config/runcmd, no script suelto. Son ejecuciones exploratorias TCG, no ranking ni resultados del runner Ubuntu. [Evidencia local](../benchmarks/verification/2026-12-29-local.json).
- MS-DOS multitarea beta mostró banner 4.00 pero no ejecutó HIST.COM; probado PC/ISA PC y 1/16 MiB. CTSS requiere terminal local/Docker; Multics necesita imagen preparada. Se mantienen como perfiles manuales explícitos (include_unvalidated), sin ocultar fallos ni modificar los checks del kernel. MINIX/QNX/CP-M/Amiga/Oberon y barridos Linux/FreeBSD menores siguen pendientes.
- `zig build test` NO está verde: 140/151 pasos; 140/140 pruebas unitarias, nueve fallos QMP por sockets Unix no permitidos y un fallo de alineación en mem_smoke previo al marcador esperado, aún no resuelto. El PR no cambia código de producción ni las pruebas existentes. Actions 52577541078 y 52577541392 (intento 2) fallaron sin runner ni pasos; motivo exacto no visible. No declarar hito completamente verificado.

### Revalidación tras integrar H35 (29-12-2026)

- Main avanzó por PR #41 a `ea45933baa946654d3bb6533d20dade4001ff03c`; se integró sin perder ninguna entrada de la bitácora. El cambio de ABI de H35 obliga a recompilar ambos programas EL0.
- Zig 0.15.2: build 7/7, check/unit 58/58 con 142/142 pruebas, shell-image 9/9 para ambos perfiles. NanoOS H35 completó seis ejecuciones históricas con 449/385/512 y las nueve métricas EL0 a 32/8/4/2 MiB. [Evidencia H35](../benchmarks/verification/2026-12-29-h35.json). Los demás SO se prueban con ejecutables independientes de H35; sus resultados anteriores permanecen separados.
- H35 baseline local `zig build test`: 148/159 pasos; 142/142 unitarias, nueve fallos por sockets QMP no permitidos y la misma excepción de alineación en mem_smoke. El PR #41 reporta 160/160 Small y 159/159 Debug en su entorno; no se ha reproducido la suite completa aquí. Actions de este repositorio siguen sin runner. No cambia producción, ABI ni checks existentes; esta campaña se entrega como experimental, no como hito íntegramente verificado.

### NanoOS frente a Linux, FreeBSD y UNIX V7 (29-12-2026)

- Medidos en local en instrucciones por operación, no en tiempo.
  [Tabla y límites](../benchmarks/extended/README.md).
- Los tiempos de QEMU engañaban: Linux parecía tardar 34 µs por llamada, y casi todo era
  QEMU vaciando su TLB. La primera explicación fue KPTI, pero al quitarlo apenas mejoró:
  faltaba el PAN emulado del Cortex-A53.
- UNIX V7 se detiene en su propio manejador de `nice` para contar. Sus rondas
  difieren menos de un 4 %.
- Se escribió a la vez que la validación del PR #40; los arreglos de FreeBSD y V6 que
  quedan son los de ese PR.

## Fallo de alineación en `mem_smoke` con QEMU 10 (29-12-2026)

- **Causa:** estaba en la prueba, no en el kernel. `tests/mem_probe.zig` llamaba a
  `nano_fill_rows` con la MMU apagada. Esa rutina solo alinea a píxel, y sin MMU la RAM es
  Device: su `str d0` abortaba (`ESR=0x96000061`). QEMU 8.2 no lo emula; el hardware sí.
- **Arreglo:** la prueba activa la MMU antes de comprobar los rellenos, y solo entonces
  retira la alineación estricta. También exige que `boot.S` la haya activado.
- Mover el relleno antes de la MMU, o quitar el bit de `boot.S`, falla ya con QEMU 8.2.
- El kernel solo usa esa rutina para dibujar, con la MMU activa. La suite completa pasa en
  QEMU 10.0.17 (159/159 en Small y Debug) y en 8.2.2 (160/160 y 159/159).
- Sin probar en una placa real.

## Revisión de los PR y las issues abiertas (29-12-2026)

Medido sobre `main` (`9a39523`) contando instrucciones, no tiempo.

- **PR #39, planificador: adoptado.** Buscar el siguiente hilo sin división ahorra 16
  instrucciones por cambio (448→432) y 64 bytes de código.
- **PR #39, atajo de llamadas: descartado.** Abarata tres llamadas sin trabajo real
  (versión 209→151), pero encarece leer y escribir 512 bytes (+32), leer 16 (+16) y abrir
  (+27). Además añade dos páginas a la imagen, cuyo margen en 216 KiB es de 12 bytes.
- **H25 V2, PMM por palabras (issues #25 y #27): descartado.** Se diseñó para tramos de 75
  páginas; hoy son de 2 y 8. Cinco sesiones por versión: mediana 512.038→512.281
  instrucciones, con ±1.600 de ruido, y una página más. El código sigue en su rama.
- **PR #37, campaña H29–H33: integrado y corregido.** Fallaba en IPC: validaba versiones
  antiguas con el validador actual. Ahora cada versión usa el suyo. Las partes de NanoOS se
  han ejecutado aquí; las de Zephyr, FreeRTOS y ThreadX, no.
- **PR #29, campaña de escritorio: integrado y corregido.** Suponía que guardar solo cambia
  la nota; ahora usa el mismo cálculo de imagen que `persistent_smoke`. 24 arranques
  correctos. No se integran los disparadores que lanzaban todas las campañas con cada cambio.
- **PR #31, campaña H29: innecesario.** Lo cubren la campaña H30, ya en `main`, y el #37.
- Las dos campañas nuevas solo se lanzan a mano, para no gastar minutos de Actions.
- Suites completas: 160/160 en Small y 159/159 en Debug, 143 pruebas Zig. Escritorio
  completo con 216, 224, 256 y 512 KiB. Sin CI de GitHub ni placa real.

## Repositorio público y CI recuperada (29-12-2026)

- GitHub rechazaba todos los trabajos desde las 17:24 UTC por la facturación, tras unos
  1.958 minutos de Actions en cuatro días. Afectó a los PR #40 a #44, fusionados con
  pruebas locales.
- El propietario hizo público el repositorio. Antes se buscaron claves y contraseñas en el
  código y el historial, sin encontrar ninguna; los registros de Actions no se revisaron.
- `main` (`5712b7a`) pasa las siete ejecuciones relanzadas, incluida la suite completa:
  [CI #216](https://github.com/Dekeitt/nano-os/actions/runs/52602971099). Con ello queda verificado el hito 35.

## Planificador EL1: diagnóstico de los picos (29-12-2026)

- Base 5712b7a. Unificar el cambio SIMD completo y evitar copiar 464 bytes para observar 32 en la autoprueba. Reforzar comprobación q4–q30, ambas mitades; sin quitar canarios, cambiar ABI ni política.
- 20 arranques alternados, 540 cambios medidos tras calentamiento. TCG wall: P95 1961.088→415.088 µs, máximo 37620.208→2479.168 µs. El 98.55% del pico base ocurrió en entrada/rearme/EOI; fuerte ruido del host, no atribuir toda la diferencia al kernel.
- QEMU icount: máximo repetible 562→544 ticks virtuales (-3.2%), observador 146→132, cambio FP 63→63. No es tiempo físico ni WCET. La imagen normal por ahora no cambia entre hilos EL1 reales.
- Zig build 7/7, check/unit 58/58 (143/143); 96/96 Python. Suite estándar local 149/159 con nueve fallos de sockets QMP; repetición local de transporte FIFO 159/159, mismos oráculos y kernel. Pendiente CI estándar y hardware.
- [Método, datos crudos, límites y reproducción](scheduler-tail-2026-12-29.md).

## IRQ GICv2 y CNTP: medición por subfases (30-12-2026)

- Base ff90b53. GIC IAR volatile inline, mantener EOIR con token completo y DSB SY antes/después, barreras inline. CNTP lee CTL e instala TVAL, CTL=1, ISB inline; sin cambiar el protocolo ni plazo, E/S o tickless. Se descarta variante que evitaba escribir CTL: su guard encarecía el rearme 16→18 ticks.
- 20 arranques por propuesta, 540 cambios retenidos por propuesta en dos modos. Icount: IAR 13→11, vector→IAR completo 90→90; ISTATUS 20→15, rearme 16→14, EOI 25→13. Vector→EOI 197→176, ventana máxima 527→506. Wall P95 481.872→822.864 µs (peor), máximo 2031.008→1408.448 (menor); no atribuir causalidad temporal real a TCG compartido.
- Control positivo 1 ms enmascarado: 62511 ticks verificados en cada icount. WFI/CPU-bound y control spin solo en probe: busy 4 ticks; spin 4; WFI variable, evidencia de efecto del reloj/entrega virtual. No se toca WFI de producción ni se afirma WCET. Se valida token INTID 30, cadena de CVAL y todas las fases.
- Build 7/7, check/unit 58/58 (143/143), Python 102/102. Suite local estándar 149/159 con 9 fallos de sockets Unix QMP; alternativa local de transporte FIFO 159/159, mismos oráculos y kernel. Pendiente Actions de punta y hardware (aplazado).
- [Método, resultados y CSV crudos](irq-gic-cntp-2026-12-30.md).

## Issue #50: IPC, guardados, arranque, gráficos y planificador (30-12-2026)

- Base `99cd534`. Cada experimento se comparó con ella o con el commit anterior, alternando
  arranques y con control A/A en IPC.
- **IPC de 64 B:** el P95 de 277 µs era del benchmark. En el último lote medía la salida del
  compañero. Mismo kernel, benchmark corregido: 331 → 34,5 µs, e icount 117 → 52,4 µs. Las
  series anteriores de `ipc/roundtrip-64` no son comparables con las nuevas.
- **Preempción en IPC:** sin otro proceso listo ya no pasa por el coordinador, 449 → 251
  instrucciones. Una primera versión que también relevaba en la IRQ se descartó: añadía 46
  instrucciones a cada RTT normal.
- **Guardar:** nota llena de 19 a 12 operaciones y nota corta de 12 a 11, con los mismos
  FLUSH. La primera versión añadía una página y no arrancaba con 216 KiB; se compensó
  compactando el diagnóstico por serie.
- **Descartados con cifras:** GPU y disco a la vez, menos repintado y validación del marco del
  planificador. El perfil gráfico con poca RAM ya existía.
- Suites: 159/159 pasos y 145/145 pruebas Zig en Small y en Debug; 62 y 106 pruebas Python.
  Escritorio completo con 216 y 224 KiB.
- Doce errores introducidos a propósito en la escritura agrupada: once detectados. El que
  escapó señalaba una línea sobrante, ya quitada. Una primera pasada dio doce de doce por
  error: la caché de Zig mezclaba copias, y lo descubrió el control sin cambios.
- La campaña entre versiones incluye el commit actual. Solo se han medido las partes de NanoOS.
- Sin hacer: fallos de CTSS y MS-DOS en la campaña histórica, campaña con DekeOS, partes de
  otros RTOS y placa real.
- [CI completa](https://github.com/Dekeitt/nano-os/actions/runs/52747909653) y las cinco
  campañas de NanoBench que lanza el push, correctas.
- El PR sí encontró un fallo: `ipc_irq_fast.py` buscaba el código cambiado en `onIrq` y no
  compilaba. Ahora compara el camino de producción con el anterior, y una prueba exige que
  siga igual que el kernel.
- [Método, resultados y límites](38-ipc-tail-grouped-saves.md).

## El guardado de 38 ms y la referencia de IPC (30-12-2026)

- Sin cambios en el kernel (`ea28ac2`). [Método, resultados y límites](39-save-tail.md).
- **Guardar:** con el anfitrión libre, ninguno de 800 guardados pasa de 10 ms; con la CPU
  saturada, uno tarda 41. La muestra original de 38 no guardó detalle: su causa concreta no
  se puede demostrar.
- **Hallazgo:** el 4 % de las notas llenas cruza un sector de FAT y hace 16 o 17 operaciones
  en vez de 12. No se cambia.
- **IPC de 64 B:** la métrica lleva revisión y r1 no se compara con r2. Recalculada con r2, H35
  y H36 no se distinguen (P95 32,7 y 33,5 µs).
- Un primer intento del programa daba por fijas las 12 operaciones y se paró en el primer
  cruce de FAT; así se encontró.

## Issue #50, segunda parte: fallos de disco, cola de IPC y campañas (30-12-2026)

- Base `ea28ac2`. Sin cambios en el kernel de producción.
- **Corrección:** la nota corta parecía más lenta que la llena porque cada arranque estrenaba
  disco. El hito 36 lo publicó sin explicarlo.
- **Fallos de disco:** seis errores inyectados con QEMU, en el escritorio completo con 32 MiB y
  con 216 KiB. Las pruebas nativas nuevas detectan cuatro errores a propósito que antes
  escapaban; los ocultaba un disco simulado que, tras fallar una vez, fallaba siempre.
- **IPC:** medido de 1 a 64 B y con carga; prueba del retorno rápido con el otro proceso
  bloqueado, listo y retirado.
- Otra sesión resolvió a la vez el guardado de 38 ms y el versionado (PR #53). Se conserva lo
  suyo y se retira el duplicado.
- **Campañas:** RTOS completa y DekeOS con los commits que pide la issue. CTSS y MS-DOS ya
  terminan, con el arreglo de la rama `claude/hopeful-einstein-3v5g36`.
- Suites: 161/161 pasos y 146/146 pruebas Zig en Small y en Debug; 62 y 123 pruebas Python.
- Sin hacer: integrar el arranque, los gráficos y el planificador de esa otra rama, que choca con
  `main` en 15 archivos; diseño de la issue #51 y placa real.
- [Método, resultados y límites](40-disk-faults-and-campaigns.md).

## Issue #50, tercera parte: integrar la otra rama (30-12-2026)

- Base `f7f692d`. Entran a mano, en siete commits, los cambios de kernel de
  `claude/hopeful-einstein-3v5g36`. No entran sus bancos de IPC ni su H33: `main` ya los cubre.
- **Teclado:** una aplicación que no se bloqueaba dejaba el escritorio sin entrada. Prueba
  nueva, que falla sin el arreglo.
- **Disco:** guardar pasa de 9 y 10 peticiones a 6 y 7. Un archivo de 64 KiB empeora, de 27 a 31.
- **Fallo encontrado al integrar:** un error de escritura provocado por un lector no
  descartaba el reemplazo. Lo descubrió una prueba del hito 36.
- **Imagen `tiny`:** sesión completa con 196 KiB. La primera medida falló porque se arrancó con
  32 MiB; las imágenes bajas solo admiten menos de 1 MiB.
- El P95 de guardar y el de IPC de 64 B no mejoran.
- Suites: 182/182 pasos y 169/169 pruebas Zig en Small y en Debug; 62 y 123 pruebas Python.
  Diecisiete errores a propósito en el disco, todos detectados.
- Sin hacer: diseño de la issue #51 y placa real.
- [Método, resultados y límites](41-desktop-under-load.md).
