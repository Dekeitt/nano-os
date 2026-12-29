# Validación local de main 5712b7a — 29-12-2026

Commit evaluado: `5712b7a15d2357ca2dc31f5d7ed0c0bcf7c19267` (merge #44).
Se comprobaron los hashes Git de 283 archivos de código, pruebas y workflows
descargados. Zig 0.15.2, QEMU 10.0.13 (Debian), TCG en AMD EPYC 9V74, Cortex-A53
en los perfiles ARM64, GCC AArch64 14.2.0 para RTOS. No es una placa física.
El cambio de esta rama es exclusivamente evidencia, no una optimización.

## Correctitud

- `zig build`: 7/7. `zig build check unit`: 58/58; 143/143 pruebas Zig.
- 179 pruebas Python superadas.
- `zig build test` con las fuentes intactas: 149/159 pasos; 9 fallaron al
  crear sockets Unix QMP en el entorno. Los 143 tests nativos pasaron.
- En una copia local se sustituyó únicamente el transporte host QMP Unix
  por `-qmp pipe:prefijo` con FIFOs `.in` y `.out`. No se cambió código
  de kernel, protocolo JSON, comprobaciones de píxeles o disco. Los nueve
  oráculos (GPU, escritorio, apps, persistencia, incluido 512 KiB) pasaron;
  la suite completa adaptada dio 159/159. No se integra ese cambio local.
- Memoria: 140.384 comparaciones en el probe con alineación estricta, pasadas.
- Escritorio: 24 arranques independientes (6 pares por capacidad de 8 y
  32 MiB, ReleaseSmall/ReleaseFast); 216 capturas y 24 discos completos
  verificados. No se obtuvo una ventaja estable de ReleaseFast para toda RAM.
- Syscalls: 20 arranques, medianas de lote de 1.299904, 1.366312 y
  1.394344 µs para info-version, write-zero y unknown-id.
- Ventana instrumentada del vector: 69.968 µs mediana; p95 1.800064 ms;
  máximo observado 35.017744 ms. No abarca todo el vector/ERET ni certifica WCET.
- IPC RTT 8/64: 32.368/35.300 µs de mediana; máximos observados 124.252/712.840 µs.
- Perfil normal e IPC: dos arranques correctos cada uno en 2, 4, 6, 8, 16 y
  32 MiB; el payload ampliado también a 2, 4, 8, 32 y 64 MiB. No es consumo
  de RAM ni mínimo absoluto; el asignador físico tiene capacidad de 64 MiB.
- Reposo: mediana 0.999449% de un núcleo anfitrión QEMU; no mide energía física.

## Cómputo directo y sincronización

FreeRTOS dbf70559b27d39c1fdb68dfb9a32140b6a6777a0,
ThreadX 06dabb0ad0403f59889ce85eeb3d48dbd9d3759b y
Zephyr 7823374e872145b5bd018bfe447839eb36042611 (v4.1.0).
Se utilizó el workload assembly existente, el builder y parser de H33
desde el checkout, con el payload EL0 aislado y contador habilitado,
10 calentamientos y 100 lotes por arranque. Dos campañas independientes
de 10 órdenes equilibrados H33 cada una (50 arranques por campaña).
La segunda fijó la afinidad a un CPU del host. Se retuvieron las muestras
y no se aplicó ningún descarte. Zephyr se compiló directamente con CMake,
sin módulos externos, porque el perfil no los necesita. Se respetaron
los perfiles QEMU del repo: Zephyr GICv3/128 MiB y resto GICv2/32 MiB.
Los linkers de los probes RTOS avisaron de segmentos RWX; no implica que
esas configuraciones representen una compilación endurecida de producción.

| Perfil | Sin afinidad, mediana µs | Afinidad fija, mediana µs | Spread con afinidad |
|---|---:|---:|---:|
| bare-mmu | 334.560 | 288.904 | 6.71 |
| nano | 544.840 | 180.472 | 4.59 |
| freertos | 193.992 | 159.256 | 2.64 |
| threadx | 313.488 | 162.776 | 5.10 |
| zephyr | 498.440 | 148.656 | 2.56 |

Todos exceden el límite preexistente de dispersión entre medianas de arranque
(1.5). No hay ranking robusto, ventaja física ni inferencia de regresión.
La rutina común no es una comparación de syscalls, planificador o IPC.

Se ejecutó además `benchmarks/rtos_latency/run.py` para idle/cpu, seis
permutaciones por condición y tres RTOS: 36 arranques; 768 RTT de semáforo
y 120 latencias timer→hilo retenidas por RTOS/condición. Afinidad de host
fija. Se verificó el protocolo y prueba de carga; el final de la campaña
CPU coincidió con el comienzo de la repetición ampliada de invitados,
por lo que sus tiempos son exploratorios. No se comparan numéricamente
con la ventana instrumentada de NanoOS. El evento de timer de Zephyr
es callback de ISR, no exactamente la entrada vectorial de los otros dos.

| RTT mediana µs | Idle | CPU |
|---|---:|---:|
| FreeRTOS | 48.144 | 66.944 |
| ThreadX | 3.472 | 1.792 |
| Zephyr | 2.320 | 2.256 |

## Invitados históricos y servicios

- UNIX V7 real (kit educativo Caldera, PDP-11 en Open SIMH): 6 rondas, 256 KiB,
  10 métricas, incluidas getpid 218.001 instrucciones, open/close 8042.141,
  read512 1661, write512 2463, fork/wait 18225, exec/wait 42683, IPC 8/64
  4803.031/5139.031. Instrucciones PDP-11, no microsegundos ARM64.
- NanoOS (payload ampliado, 64 MiB) 9 métricas.
- Linux Debian ARM64 6.12.122-1, initramfs, 1024 MiB: 27 métricas.
- FreeBSD 14.4 UFS BASIC-CLOUDINIT, overlay desechable y seed NoCloud,
  1024 MiB: 27 métricas.
- xv6-riscv fijado a fa2ddcb7ca87a77af579380a6eafd5aff163b44f, 128 MiB:
  11 métricas; las de duración inferior a un tick no se interpretan
  como cero de tiempo.
- Los payloads posix.c/linux-init.c/xv6.c de los invitados precompilados
  son byte a byte idénticos al checkout evaluado. Se repitieron con el
  harness actual, no se reutilizaron tiempos antiguos.
- Las API, protecciones, filesystem y configuración de RAM son diferentes.
  No usar timings TCG entre sistemas como ranking (véase extended/README.md).
  Solo un arranque nuevo de cada invitado POSIX/xv6; 31 lotes medidos por
  métrica. Los perfiles CTSS, Multics, MS-DOS comercial, MINIX/QNX y
  otros pendientes no se acreditan como medidos en esta ronda. FreeDOS
  y UNIX V6 tampoco se volvieron a ejecutar en esta ronda.

## CI y datos

Se aceptó el rerun de los siete flujos 52602976606, 52602976628,
52602976675, 52602976949, 52602971132, 52602971119, 52602971240.
Todos devolvieron failure en el intento 2. La API devolvió jobs terminados
sin steps ni URL de logs; no permite atribuir el fallo a una prueba concreta.
No afirmar que Actions pasó. Los resultados locales no son sustituto de
la CI oficial ni de medición física.

Ficheros de evidencia: latest-5712b7a-{core,compute,rtos,historical,posix}.json;
se conservan los informes de campañas, incluidas muestras, órdenes y hashes
cuando el harness los emite. Se sustituyeron las rutas absolutas locales
por rutas relativas al workspace. No se publican ejecutables ni discos.
