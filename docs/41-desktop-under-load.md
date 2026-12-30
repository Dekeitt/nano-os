# Hito 38 — Escritorio con una aplicación ocupada, menos disco y menos RAM

Issue #50. Integra en `main` los cambios de kernel de la rama
`claude/hopeful-einstein-3v5g36`, pieza a pieza y medidos de nuevo. Base: `f7f692d`, cuyo
kernel es el de `ea28ac2`. ReleaseSmall, QEMU 8.2.2 TCG, cortex-a53.

| | Antes | Ahora |
|---|---:|---:|
| Teclado con una aplicación que no se bloquea | sin respuesta | **1,4 ms** |
| Peticiones al guardar, nota corta / llena (más 2 FLUSH) | 9 / 10 | **6 / 7** |
| IPC de 8 B, ida y vuelta con reloj de instrucciones | 42,3 µs | **38,4 µs** |
| RAM mínima del escritorio | 212 KiB | **196 KiB**, en una imagen aparte |
| ELF del escritorio | 86.656 B | 86.656 B |

## Una aplicación ocupada dejaba el escritorio sin teclado

El coordinador solo leía la entrada cuando ningún proceso estaba listo. Las aplicaciones
incluidas siempre se bloquean, así que no ocurría en el uso normal. Ahora la entrada quita
el turno a quien esté en marcha si el compositor espera, con un tope de 16 pases seguidos
([ADR 0041](adr/0041-input-turns.md)).

`tests/busy_smoke.py` arranca una imagen de prueba cuya calculadora deja de bloquearse. Son
16 teclas por arranque y tres arranques: mediana de 1,3 a 1,4 ms y máximo de 1,7. Sin el
arreglo, la prueba falla.

## Guardar sin releer las tablas

La página DMA conserva la última FAT y el último directorio
([ADR 0038](adr/0038-dma-page-sharing.md)). 100 guardados por fila, en orden alterno; la
base se mide dos veces para conocer el ruido:

| ms | Base | Base, repetida | Ahora |
|---|---:|---:|---:|
| Corta, p50 | 3,66 | 3,78 | **3,32** |
| Corta, p95 | 5,80 | 5,98 | 4,86 |
| Corta, máximo | 21,12 | 8,41 | 19,37 |
| Llena, p50 | 4,80 | 4,34 | **3,90** |
| Llena, p95 | 6,30 | 6,12 | 6,20 |
| Llena, máximo | 8,47 | 10,73 | 12,12 |

La mediana baja. **El P95 y el máximo no mejoran de forma demostrable**: los domina el
anfitrión. El primer guardado tras arrancar todavía lee las dos tablas.

Un archivo de 64 KiB sale peor, de 27 a 31 peticiones, porque los datos se agrupan de cinco
en cinco. El editor no llega a ese tamaño.

**Fallo corregido al integrar.** Leer otro archivo durante un reemplazo puede provocar la
escritura pendiente. Si esa escritura fallaba, el lector recibía el error, pero el reemplazo
seguía y podía publicarse con datos perdidos. El driver real se detiene tras un fallo y lo
tapaba; con un fallo pasajero, la prueba del hito 36 lo descubrió. Ahora se descarta.

## IPC y planificador

- Cada syscall busca una sola vez la página de cada buffer; las páginas repetidas se
  rechazan al construir la ventana ([ADR 0039](adr/0039-distinct-pages-at-build.md)).
- Los límites de cada pila se calculan al crear el hilo. Siguen todas las validaciones.

`ipc_tail` con reloj de instrucciones, 96 muestras por celda, µs:

| | p50, antes / ahora | p95, antes / ahora | Máximo, antes / ahora |
|---|---:|---:|---:|
| 8 B | 42,3 / **38,4** | 50,3 / 46,1 | 55,9 / 50,4 |
| 64 B | 47,4 / **43,5** | 60,8 / 63,4 | 67,3 / 63,4 |

Son unas 245 instrucciones menos por ida y vuelta. El P95 de 64 B no mejora. No se ha medido
una ganancia en tiempo real.

## Imagen mínima

`zig build persistent-tiny-image` pinta en franjas de 11 filas en vez de 24
([ADR 0040](adr/0040-tiny-image.md)). Como `low`, solo admite menos de 1 MiB. La sesión
completa pasa con 196 KiB y falla con 192. Una medida por acción, con 512 KiB:

| ms | `low` | `tiny` |
|---|---:|---:|
| Escribir una letra | 0,75 | 0,87 |
| Desplazar el texto una línea | 1,45 | 2,40 |
| Cambiar de ventana | 0,84 | 1,16 |
| Guardar una nota corta | 2,96 | 3,15 |

Por ese coste la imagen normal no cambia.

## Arranque

Pasa de 247.403 a 244.105 instrucciones. El tiempo, de 28,4 a 26,3 ms, está dentro del ruido:
casi todo es el emulador traduciendo código por primera vez.

## Verificación

- 182/182 pasos y 169/169 pruebas Zig, en Small y en Debug; 62 y 123 pruebas Python.
- Siguen todas las pruebas de fallos de los hitos 36 y 37, con las cuentas de peticiones
  nuevas.
- Diecisiete errores introducidos a propósito en el código de disco, uno por copia y con
  cachés separadas: todos detectados. El control sin cambios pasa.

## Límites

- Solo QEMU con TCG. No hay corte de corriente real ni placa física.
- Si la tecla va **a la aplicación ocupada**, el compositor espera su respuesta y el
  escritorio se detiene. Es el protocolo entre ambos y este cambio no lo resuelve.
- Los perfiles sin interrupción de entrada (`nano-apps.elf`) leen el teclado en cada tick:
  hasta 100 ms con una aplicación ocupada.
- El tope de 16 pases se prueba en `turns.zig`, no con una entrada continua real.
- El planificador no se ha vuelto a medir por fases; solo dentro del IPC.
