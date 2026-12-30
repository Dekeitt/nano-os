# Desglose IRQ: GICv2, CNTP y vencimiento → vector (30-12-2026)

Base de código ff90b53f2f72d2d0cef34213f18386b803891dba. Candidatos locales
identificados por hashes SHA-256 de ELF y fuentes. [Resumen verificable](../benchmarks/verification/irq-fases-ff90b53-summary.json),
[muestras iniciales de la variante descartada](../benchmarks/verification/irq-fases-ff90b53-guarded.csv),
[muestras A/B de la variante elegida](../benchmarks/verification/irq-fases-ff90b53-inline.csv),
[controles WFI/spin](../benchmarks/verification/irq-fases-ff90b53-controls.csv).

## Método

Instrumentar únicamente dos archivos fuente desechables (git archive), sin
alterar el Frame ni escribir UART en el IRQ. Leer CNTP_CVAL en la entrada antes
de rearmarlo, registrar CNTPCT inmediatamente tras salvar x0/x1 y marcar:
vector → IAR, IAR, despacho, ISTATUS, rearme, contabilidad del temporizador,
EOI y resto del cambio. Las marcas añaden instrucciones, algunas incluyen
despacho y almacenamiento del propio probe; no son tiempos aislados del bus
ni del dispositivo. La ventana excluye el inicio del vector y el final/ERET.
La marca tras el rearme comprueba que cada nuevo CVAL es mayor al anterior,
que el siguiente vence con exactamente ese CVAL y que IAR da INTID 30.
El oráculo del planificador sigue exigiendo ejecución, orden y contextos
correctos, canarios, pilas, EL0 y recuperación de memoria.

Cada primer cambio es control positivo: mantener DAIF.I hasta CVAL + 1 ms,
validar retraso >=62500 ticks a 62.5 MHz. Queda en datos crudos, pero se
descarta de las estadísticas junto con los otros dos cambios de calentamiento.
Cinco pares alternados por modo por propuesta (3 calentamientos de 30 cambios
por arranque), 135 retenidos por perfil/modo, 540 en total por propuesta.
QEMU TCG 10.0.13, núcleo fijado, reloj virtual shift=4,sleep=on.
El control nuevo lee encabezado del modo boot-wait y no mezcla WFI y spin.

## Cambio de implementación

1. GIC: IAR sigue siendo una lectura MMIO volatile del mismo registro. Inlining
   del wrapper; EOIR mantiene token completo, DSB SY antes y después, con
   barreras inline para evitar dos llamadas al helper. No eliminar barreras
   ni adelantar EOI al rearme de la fuente de nivel.
2. CNTP: lectura directa de CTL (ISTATUS) y programa TVAL, CTL=1, ISB inline.
   Conserva protocolo y unidades. Modos deadline e io_deadline mantienen
   desarmado y estado original. No cambia el reloj monotónico ni se acorta
   quantum. No se toca la ruta de programación de plazos absolutos.
3. Vencimiento → vector: distinguir hilo en WFI, trabajadores CPU-bound y
   control artificial enmascarado. El perfil spin solo existe en el probe.

Primera variante (descartada): omitir la escritura CTL cuando estaba en 1
añadía una bifurcación y empeoraba el rearme 16→18 ticks. Se conserva el rearme
completo, evitando únicamente las llamadas externas.

## Resultados

| Fase (ticks virtuales icount, máximo repetible salvo entrada tardía) | Base | Inline |
|---|---:|---:|
| Vector a IAR | 77 | 79 |
| IAR | 13 | 11 |
| Despacho IRQ | 19 | 19 |
| Comprobación ISTATUS | 20 | 15 |
| Rearme CNTP | 16 | 14 |
| Contabilidad | 27 | 25 |
| EOI incluidas barreras | 25 | 13 |
| Vector a EOI, suma de fases | 197 | 176 |
| Ventana máxima | 527 | 506 |

IAR aislado se acorta, pero la suma desde vector hasta terminar IAR no cambia
(90 ticks). No afirmar ahorro físico de reconocimiento del dispositivo.
El coste desde vector hasta EOI baja 10.7% (21 ticks), ventana completa 4.0%.
Los 5 arranques de cada perfil reproducen los mismos máximos de ventana.
Control enmascarado 62511 ticks en todos los arranques icount (objetivo 62500).
El coste físico de MMIO/DSB no puede deducirse de estos ticks virtuales.

| Medición wall (µs, incluye pausas del host) | Base | Inline |
|---|---:|---:|
| Mediana ventana | 59.184 | 61.344 |
| P95 ventana | 481.872 | 822.864 |
| Máximo ventana | 2031.008 | 1408.448 |
| Máximo IAR | 1976.560 | 1107.472 |
| Máximo llegada tardía | 2467.136 | 8832.352 |

97.3% del mayor pico de la ventana base está en el intervalo
IAR (1976.560/2031.008); incluye desplanificación de host y la marca del probe.
No demostrar una regresión o mejora temporal real solo con TCG wall: P95 y
la llegada tardía empeoran en esta repetición. No eliminar los outliers.

Control independiente, dos pares por perfil, 54 cambios retenidos por perfil
y modo boot-wait, mismo código productivo; todos los controles de 1 ms pasan:
| Lateness icount máximo | Base | Inline |
|---|---:|---:|
| Boot thread WFI | 17566 | 136391 |
| Trabajador (CPU-bound) | 4 | 4 |
| Boot thread spin (solo diagnóstico) | 4 | 4 |
| Trabajador en diagnóstico spin | 4 | 4 |

La desaparición de los picos virtuales al evitar WFI en el probe indica la
dependencia de la entrega/reloj virtual en reposo. No prueba un problema del
scheduler ni justifica cambiar WFI del kernel. Quedan pendientes tiempos de
entrega física y WCET en hardware; no provisionar hardware en este hito.
El trabajo activo de IRQ es reproducible en ambos perfiles. El pipeline
ejecuta WFI wall/WFI icount y control spin icount en jobs independientes.

## Verificación

Build 7/7, check/unit 58/58 (143/143 Zig), 102/102 tests Python. Compilación
de las imágenes instrumentadas y las comprobaciones de GIC, CVAL, retraso
artificial y pruebas de arranque pasan en las campañas anteriores. Suite estándar local 149/159 pasos; 9 fallos al crear sockets Unix QMP
(Operation not permitted en el sandbox), no fallos de las pruebas Zig.
Repetición local cambiando solo QMP a transporte FIFO (sin modificar kernel
ni oráculos funcionales): 159/159 pasos y 143/143 tests. Pendiente CI completa
de esta PR y medición física.
