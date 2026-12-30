# Hito 37 — Fallos de disco, cola de IPC y campañas pendientes

Segunda parte de la [issue #50](https://github.com/Dekeitt/nano-os/issues/50), sobre
`ea28ac2`. **El kernel de producción no cambia**: son diagnósticos, pruebas y campañas.
Todo en QEMU 8.2.2 TCG, sin hardware. El guardado de 38 ms y la
referencia de IPC de 64 B tienen [informe propio](39-save-tail.md).

| Pregunta | Respuesta |
|---|---|
| ¿Por qué la nota corta parecía más lenta que la llena? | Era del banco: cada arranque estrenaba disco |
| ¿Qué queda en la cola del IPC? | El vencimiento del timer, que QEMU entrega tarde |
| ¿Se pierde la nota si falla el disco? | No, en ninguno de los seis pasos |
| ¿Por qué se agotaba el tiempo en CTSS y MS-DOS? | Teclas perdidas y un controlador de disquete incompatible; ya terminan |

## La nota corta no tarda más que la llena

El hito 36 publicó 4,5–4,9 ms para la corta y 2,4–2,8 para la llena, sin explicarlo. Aquel
banco creaba un disco por arranque, y el primer FLUSH escribía además los datos pendientes de
esa creación: sube de 0,8 a 3,3 ms. En un disco asentado, 450 guardados de cada una dan 2,4 ms
la corta y 2,9 la llena.

Ese segundo banco, independiente del [informe 39](39-save-tail.md), marcaba también las IRQ
dentro del invitado. En 2.800 guardados, con y sin carga, todas las peticiones recibieron la
suya y el máximo fue 23,9 ms. Está en el commit `c3af7ff`; no se conserva, porque
`save_tail.py` mide la imagen sin modificar.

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
- Arranque, gráficos y planificador no se han tocado: esa otra rama ya tiene cambios
  medidos, pendientes de integrar.

## Reproducir

```sh
git archive HEAD | tar -x -C DIR
python3 benchmarks/ipc_tail.py prepare DIR --sizes 1 8 16 32 64 && (cd DIR && zig build ipc-image)
python3 benchmarks/ipc_tail.py campaign --control A.elf --candidate B.elf --same \
    --sizes 1 8 16 32 64 --load cpu-load --output r.json --logs logs
python3 tests/persistent_fault.py zig-out/bin/nano-persistent.elf 32
```

Datos crudos: [IPC con carga](benchmarks/ipc-tail-load-2026-12-30.csv).
