# Cola de latencia del planificador EL1 — 29-12-2026

Base exacta: 5712b7a15d2357ca2dc31f5d7ed0c0bcf7c19267. Candidato local identificado
por SHA-256 de ELF instrumentado y fuentes en el [informe](../benchmarks/verification/scheduler-tail-5712b7a-ab.json).
[600 muestras brutas, incluido calentamiento](../benchmarks/verification/scheduler-tail-5712b7a-ab.csv).

## Cambios

- Una sola frontera de llamada para guardar/restaurar q4–q31, FPCR, FPSR al cambiar
  entre dos hilos EL1 reales; conserva ambos contextos completos, canarios, validación
  de SPSR, pilas y política. La imagen normal actualmente solo tiene el hilo EL1 de
  arranque; el cambio real de hilo EL1 se ejercita en la imagen de autopruebas.
- El observador de la autoprueba lee directamente FPCR/FPSR/q31 que ya comprobaba:
  no vuelve a copiar 464 bytes de estado SIMD completo solo para comprobar 32.
  Los trabajadores ahora verifican **ambas mitades de q4–q30** con patrones distintos
  además de sus comprobaciones anteriores. No eliminar la comprobación de q31.
- Medición de fases en dos archivos fuente desechables: reloj de entrada y plazo
  CNTP, vector/ack/rearme/EOI, observador, selección y validación, cambio FP,
  commit y retorno. No hay UART durante IRQ; no instrumentar el ELF normal.

## Resultados reproducibles

Cinco pares alternados por modo, 30 cambios válidos por arranque, tres de calentamiento
excluidos, 135 muestras retenidas por combinación; 540 en total. Mismo trabajador
reforzado en base y candidato, misma afinidad y QEMU 10; sin borrar outliers.
En modo wall el contador del invitado avanza durante pausas del host.

| Ventana (µs, TCG wall) | Base | Candidato |
|---|---:|---:|
| Mediana | 61.216 | 58.368 |
| P95 | 1961.088 | 415.088 |
| P99 | 8395.936 | 1949.968 |
| Máximo | 37620.208 | 2479.168 |
| Máximo de llegada tardía de IRQ (fuera de ventana) | 25122.784 | 33623.168 |

El peor cambio base se concentró en entrada/rearme/EOI: 37075.280 µs de 37620.208
µs (98.55%). La caída del máximo **no es una estimación causal** del ahorro del
kernel: el host/TCG puede pausar cualquier fase, incluso la entrada al IRQ.
La llegada tardía, por separado, sigue siendo considerable.

| Reloj virtual QEMU -icount shift=4,sleep=off (ticks) | Base | Candidato |
|---|---:|---:|
| Ventana mediana | 542 | 524 |
| Ventana P95 y máximo | 562 | 544 |
| Observador | 146 | 132 |
| Selección/validación P95 | 145 | 145 |
| Cambio FP | 63 | 63 |
| Entrada/temporizador/EOI | 132 | 130 |
| Retorno | 37 | 35 |

Máximo repetible en los cinco arranques de cada versión, baja 3.2%.
El ahorro dominante procede del observador, no del switch FP aislado.
No afirmar que el cambio FP por sí solo haya reducido los ticks de esa fase.
Las marcas de fase añaden coste y la ventana no incluye toda la entrada/salida
de vector ni ERET; no comparar directamente con la campaña kernel sin fases.
Tick virtual a 62.5 MHz/shift 4 equivale a 16 ns virtuales, aproximadamente una
instrucción; no es un ciclo físico ni tiempo real ni garantía WCET.

El siguiente diagnóstico debe separar las subfases GIC ack, CNTP rearm y
GIC EOI en hardware ARM64, junto con latencia desde el plazo a entrada; no
retirar barreras, canarios ni validaciones a ciegas. El workflow registra las
muestras y el transcript; no falla por picos wall de un runner compartido.

## Validación

`zig build`, `zig build check unit`: correctos, 143/143 tests Zig.
96/96 tests Python del benchmark. `zig build test --summary all` local:
149/159 pasos correctos, nueve fallos de QMP por restricción del socket en
este entorno; se repitió con transporte FIFO local para QMP (sin alterar los
oráculos funcionales ni el kernel): 159/159 pasos y 143/143 tests Zig. La ejecución estándar de CI sigue siendo
necesaria antes de fusionar. No se ha medido en placa real.

## Repetición Actions y compatibilidad de QEMU

La primera [ejecución de fases](https://github.com/Dekeitt/nano-os/actions/runs/52629509920)
completó 10 arranques wall: máximo base 7680 ticks (122.880 µs), candidato
5126 ticks (82.016 µs). Conservó los logs y JSON parcial. El primer arranque
icount en el runner agotó el timeout después de iniciar el temporizador con
sleep=off; no es una medición determinista válida. Se separan los modos en
dos trabajos y se habilita el reposo del reloj virtual (shift=4,sleep=on,
configurable), sin cambiar la ventana de IRQ ni intentar ocultar fallos.
Repetición local de compatibilidad con QEMU 10.0.13: un arranque de cada ELF
con sleep=on validó todas las comprobaciones y reprodujo 562→544 ticks.
Pendiente completar el modo icount en el runner.

La nueva interfaz de modo independiente también pasó dos pares alternados
(sleep=on, 54 cambios retenidos por perfil): ventana máxima de 562→544, mediana
542→524 ticks; los 96 tests Python siguen correctos.
