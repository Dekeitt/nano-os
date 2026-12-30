# Hito 37 — Guardado lento, fallos de disco y campañas pendientes

Segunda parte de la [issue #50](https://github.com/Dekeitt/nano-os/issues/50), sobre
`ea28ac2`. **El kernel de producción no cambia**: son diagnósticos, pruebas y campañas.
Todo en QEMU 8.2.2 TCG, sin hardware.

| Pregunta | Respuesta |
|---|---|
| ¿Por qué un guardado tardó 38 ms? | No se ha repetido en 2.800 guardados; la causa sigue sin demostrar |
| ¿Mejoró el kernel el P95 del IPC de 64 B? | No. Con el mismo benchmark sale igual antes y después |
| ¿Qué queda en la cola del IPC? | El vencimiento del timer, que QEMU entrega tarde |
| ¿Se pierde la nota si falla el disco? | No, en ninguno de los seis pasos |
| ¿Por qué se agotaba el tiempo en CTSS y MS-DOS? | Teclas perdidas y un controlador de disquete incompatible; ya terminan |

## El guardado de 38 ms

`benchmarks/save_tail.py` marca en el invitado la tecla, cada petición, su IRQ y el
fotograma, y casa cada petición con la traza de QEMU. Cada celda es P50 / máximo en ms:

| Condición | Guardados | Nota corta | Nota de 4.000 B |
|---|---:|---:|---:|
| Disco en reposo | 450 + 450 | 2,4 / 8,2 | 2,9 / 8,0 |
| Imagen en RAM (tmpfs) | 150 + 150 | 1,8 / 4,2 | 2,4 / 4,9 |
| Otro proceso haciendo `fsync` | 150 + 150 | 4,9 / 9,9 | 5,8 / 9,8 |
| CPU ocupada | 150 + 150 | 4,5 / 23,9 | 6,9 / 15,5 |
| Las dos cargas | 300 + 300 | 6,2 / 16,7 | 8,3 / 18,8 |
| Disco limitado a 100 operaciones/s | 190 + 150 | 86,7 / 88,5 | 96,5 / 98,4 |

El resto de los 2.800 son 400 arranques con un solo guardado; su máximo es 13,5 ms.

- **Todas las peticiones recibieron su IRQ.** El plazo de seguridad del driver no saltó.
- Con el disco en reposo, la petición más lenta fue un FLUSH, casi entero en el host.
- Solo un disco limitado pasa de 38 ms. Es compatible con una pausa del host, pero no la
  demuestra: aquella muestra no guardó sus fases. Si se repite, esta herramienta dirá dónde.

**Corrección al hito 36.** La nota corta no tarda más que la llena. Aquel banco creaba un
disco nuevo por arranque, y el primer FLUSH escribía además los datos pendientes de esa
creación: sube de 0,8 a 3,3 ms. Guardando sobre un disco asentado, la corta tarda menos.

## Fallos de disco

`tests/persistent_fault.py` hace que QEMU falle de verdad (`blkdebug`) en cada paso de un
guardado, en el escritorio completo:

| Falla | El editor | Al reiniciar |
|---|---|---|
| Datos, cualquiera de las dos FAT, primer FLUSH o directorio | `SAVE ERROR` | Nota anterior, y se puede guardar |
| Segundo FLUSH | `SAVE ERROR` | Nota nueva completa |

El segundo caso es ambiguo por naturaleza: el directorio ya se escribió y solo falta
confirmarlo. En ninguno se bloquea el kernel ni se pierde memoria.

Las pruebas nativas cubren ahora, además, fallos pasajeros y persistentes con la escritura
sin llegar, a medias o completa; huecos; notas que cruzan de sector de FAT; archivos nuevos,
y volver a guardar tras un corte. Errores introducidos a propósito: las pruebas anteriores
dejaban pasar cuatro (ignorar un fallo al leer la FAT, al limpiar el final del directorio, en
el primer FLUSH o en la segunda FAT). Las nuevas los detectan.

## IPC

**Versión del benchmark.** Los informes llevan la revisión de `ipc/roundtrip-64`: 1 mide la
salida del compañero y 2 no. El comparador, el historial y la política de regresiones no
mezclan revisiones. Las publicadas antes, sin marca, cuentan como 1.

**Línea base recalculada**, benchmark corregido sobre los dos kernels, 150 muestras:

| P95 de 64 B | `99cd534` | `ea28ac2` | `ea28ac2`, repetido |
|---|---:|---:|---:|
| | 34,1 µs | 35,0 µs | 33,5 µs |

**Tamaños**, con icount, peor caso de 96 muestras:

| | 1 B | 8 B | 16 B | 32 B | 64 B |
|---|---:|---:|---:|---:|---:|
| Mediana | 39,6 µs | 42,3 µs | 42,8 µs | 43,5 µs | 47,4 µs |
| Máximo | 47,6 µs | 50,3 µs | 52,1 µs | 56,4 µs | 67,3 µs |

**Carga del host**, 8 y 64 B juntos, máximo de 192 muestras por celda:

| | Lejos del vencimiento | Cerca del vencimiento |
|---|---:|---:|
| Sin carga | 115 µs | 474 µs |
| CPU ocupada | 84 µs | 5.060 µs |
| CPU y disco | 137 µs | 5.198 µs |

La cola de milisegundos solo aparece junto al vencimiento, y con icount no existe: es la
entrega del timer en un host ocupado, no trabajo del kernel.

**Retorno rápido de la IRQ.** Una prueba dirigida exige que la interrupción llegue con el
otro proceso bloqueado, retirado (con la página compartida revocada) y listo. En los dos
primeros vuelve directamente; en el tercero cede. Con el canario de la pila dañado a
propósito, el kernel se detiene en ese mismo retorno.

## Comparativa con otros sistemas

**RTOS**, [campaña completa](https://github.com/Dekeitt/nano-os/actions/runs/52770603451)
sobre `ea28ac2`. Tiempo de cálculo de NanoOS dividido por el de cada uno, 40 pares:

| Sin sistema | Zephyr | ThreadX | FreeRTOS |
|---:|---:|---:|---:|
| 1,00 | 1,00 | 1,03 | 1,03 |

- Entre versiones de NanoOS, el IPC no cambia: entre 0,98 y 1,01 frente a H29–H33.
- Una syscall desconocida cuesta un 9 % más que en H29, en los 24 pares. El salto ya
  estaba en H30.
- `info`, escribir cero bytes y el cambio de hilo varían demasiado entre arranques
  para ordenar versiones; la propia campaña lo avisa.

**DekeOS**, `1786814` frente a `ea28ac2`, con su propio comparador (4 rondas, local):

| | DekeOS | NanoOS | |
|---|---:|---:|---:|
| Imagen | 23.184 B | 86.656 B | 3,7× |
| Arrancar | 5,4 ms | 24,9 ms | 4,6× |
| Escribir una letra | 0,34 ms | 0,82 ms | 2,5× |
| Cambiar de ventana | 0,36 ms | 0,98 ms | 2,7× |
| Desplazar una línea | 0,78 ms | 1,60 ms | 2,1× |
| Guardar 3,7 KB | 1,28 ms | 3,61 ms | 2,8× |
| Guardar 3,7 KB, operaciones de disco | 2 | 10 | |

DekeOS gana en todos los tiempos e instrucciones, aunque envía más órdenes a la GPU. [Tabla completa](benchmarks/dekeos-2026-12-30.md). No hacen lo mismo:
NanoOS escribe un FAT16 que otros sistemas leen y DekeOS usa su propio formato.

**CTSS y MS-DOS multitarea.** El diagnóstico y el arreglo son de la rama
`claude/hopeful-einstein-3v5g36`, traídos aquí sin cambios. No eran lentitud: el simulador de
CTSS pierde teclas mientras termina de escribir, y MS-DOS maneja el disquete de un modo que
QEMU no admite, así que se cambian 22 bytes en la copia de prueba.
[Los dos terminan](https://github.com/Dekeitt/nano-os/actions/runs/52773934524).
[Detalles](../benchmarks/historical/README.md).

## Límites

- Tiempos de TCG en una máquina compartida. Nada de esto es un peor caso garantizado.
- Un error devuelto por QEMU no es un corte de corriente. Los cortes se simulan en las
  pruebas nativas, no en un disco físico.
- En la serie limitada a 100 operaciones/s, la espera del límite figura como entrega o como
  host según la tanda; el total no cambia.
- Arranque, gráficos y planificador no se han tocado: esa otra rama ya tiene cambios
  medidos, pendientes de integrar.

## Reproducir

```sh
git archive HEAD | tar -x -C DIR
python3 benchmarks/save_tail.py prepare DIR && (cd DIR && zig build persistent-image)
python3 benchmarks/save_tail.py campaign --kernel DIR/zig-out/bin/nano-persistent.elf \
    --logs logs --output r.json
python3 tests/persistent_fault.py zig-out/bin/nano-persistent.elf 32
```

Datos crudos: [guardados](benchmarks/save-tail-2026-12-30.csv) e
[IPC con carga](benchmarks/ipc-tail-load-2026-12-30.csv).
