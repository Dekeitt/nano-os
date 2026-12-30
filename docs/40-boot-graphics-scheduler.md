# Hito 38 — Arranque, gráficos y planificador

Apartados P1 del issue #50. Base: `99cd534`. ReleaseSmall, QEMU 8.2.2 TCG.

## Gráficos: una imagen que arranca con 196 KiB

Tres tamaños de franja, tres rondas alternadas, mediana en ms:

| Filas por franja | 24 (actual) | 11 | 4 |
|---|---:|---:|---:|
| Páginas de franja y órdenes | 8 | 4 | 2 |
| Primer fotograma | 24,4 | 23,9 | 28,9 |
| Escribir una letra | 0,78 | 0,80 | 0,88 |
| Cambiar de ventana | 0,85 | 1,05 | 1,93 |
| Desplazar el texto una línea | 1,52 | 2,30 | 4,48 |
| Órdenes a la GPU, desplazar | 8 | 15 | 39 |
| Instrucciones, primer fotograma | 255.910 | 280.075 | 355.644 |

Como las órdenes extra empeoran el desplazamiento, **la imagen normal no cambia**. Las 11
filas quedan en una imagen aparte ([ADR 0039](adr/0039-tiny-image.md)):

| Sesión completa: escribir, guardar, reiniciar, disco dañado | RAM mínima |
|---|---:|
| `nano-persistent-low.elf` | 212 KiB |
| `nano-persistent-tiny.elf` | **196 KiB** |

Además, el pintado de texto releía el puntero de la pantalla en cada píxel. Guardarlo
antes del bucle quita 5.700 instrucciones del arranque.

## Arranque: el tiempo es del emulador

| Desde que arranca la máquina | ms |
|---|---:|
| DTB, memoria y MMU | 4,5 |
| Disco: iniciar y montar | 2,8 |
| GPU, teclado y ratón | 3,2 |
| Cargar los programas y leer la nota | 5,3 |
| Primera ejecución de los programas y primera franja | 4,5 |
| Resto del fotograma | 2 |

El arranque ejecuta 253.000 instrucciones, 5.800 menos que antes, pero pasa por unos
2.700 bloques de código distintos. TCG traduce cada uno la primera vez, a unos 7 µs:
cerca de 20 de los 22 ms. El tiempo no cambia (22,3 ms en ambas versiones).

| Hipótesis | Resultado |
|---|---|
| Iniciar GPU y disco a la vez | **Descartada.** Todas las esperas a dispositivos suman menos de 1 ms. |
| Recursos reutilizables de solo lectura | **Ya se hace**: código y constantes se ejecutan desde la imagen ([ADR 0034](adr/0034-execute-in-place.md)). |
| Menos instrucciones | Aceptada, pero sin efecto medible en el tiempo con TCG. |

## Planificador: límites de la pila precalculados

El tramo del vector al EOI se midió y redujo en los
[informes](scheduler-tail-2026-12-29.md) [anteriores](irq-gic-cntp-2026-12-30.md). Quedaba
seleccionar y validar. Los límites de una pila no cambian, pero se recalculaban dos veces
por tick. Ahora se comprueban al crear el hilo. **Siguen todas las validaciones**: frame
actual y siguiente, los dos canarios y ambos SPSR.

Mediana en ticks virtuales de `scheduler_tail`, iguales en todos los arranques:

| Fase | Antes | Ahora |
|---|---:|---:|
| Vector, temporizador y EOI | 110 | 110 |
| Observador de la prueba | 132 | 132 |
| **Seleccionar y validar** | 125 | **108** |
| Cambio SIMD | 63 | 63 |
| Confirmar | 39 | 40 |
| Retorno | 35 | 35 |
| Ventana completa | 504 | **488** |

El cambio SIMD ya es mínimo: guarda y restaura los 32 registros completos.

## Límites

- Solo QEMU con TCG. El arranque en una placa puede repartirse de otra forma.
- Las imágenes de escritorio tienen un único hilo EL1; ahí el ahorro del planificador es
  solo el de validar el frame actual.
