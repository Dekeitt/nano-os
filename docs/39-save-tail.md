# Medición 39 — El guardado de 38 ms y la referencia de IPC

Dos puntos de la [issue #50](https://github.com/Dekeitt/nano-os/issues/50). **El kernel no
cambia.** QEMU 8.2.2 TCG, 4 CPU en el anfitrión, sin hardware.

## El guardado de 38 ms

El [hito 36](38-ipc-tail-grouped-saves.md) recogió un guardado de 38 ms sin más datos que su
duración. `benchmarks/save_tail.py` reparte ahora cada guardado, petición a petición, con las
horas que pone QEMU y sobre la imagen de producción (`ea28ac2`). 200 guardados por caso, en
cuatro rondas alternadas:

| ms | P50 | P95 | P99 | Máximo |
|---|---:|---:|---:|---:|
| Nota corta | 3,03 | 4,33 | 5,21 | 6,26 |
| Nota llena | 3,45 | 5,03 | 5,86 | 9,24 |
| Corta, imagen en memoria | 2,34 | 3,09 | 3,60 | 4,16 |
| Llena, imagen en memoria | 2,62 | 3,55 | 4,07 | 5,29 |
| Corta, anfitrión saturado | 2,47 | 15,15 | 21,15 | 41,26 |
| Llena, anfitrión saturado | 2,49 | 13,28 | 19,33 | 21,70 |
| Corta, disco de 100 IOPS | 20,87 | 22,94 | 23,94 | 24,11 |
| Llena, disco de 100 IOPS | 30,80 | 34,19 | 80,77 | 81,06 |

- **Con el anfitrión libre no se repite:** ninguno de 800 guardados pasa de 10 ms.
- **Saturando la CPU, sí:** 68 de 400 pasan de 10 ms y uno llega a 41,26. En ese, los hilos de
  QEMU esperaron turno 51 ms en total y crecieron todas las partes: disco, interrupciones y
  trabajo del invitado. En 60 de los 68, la espera de turno basta para explicar el exceso.
- **Conclusión:** 38 ms es lo que produce la falta de CPU en el anfitrión, y nada del kernel
  lo ha producido sin ella. De la muestra original no se guardó el detalle, así que su causa
  concreta no se puede demostrar.

En un guardado normal de la nota llena, de 3,45 ms, el FLUSH son 0,5, las escrituras 0,46 y
las lecturas 0,17. Lo demás es el invitado (1,47, contando lo que tarda QEMU en mirar la cola), la entrega de
interrupciones (0,48) y el repintado (0,35).

### Lo que sí es de NanoOS

El 4 % de los guardados de la nota llena hace 16 o 17 operaciones y no 12. Cada guardado
busca sitio nuevo, y a veces el archivo cruza de un sector de la FAT al siguiente: hay que
leer y escribir los dos, con su copia. Es correcto, y con el disco libre cuesta 1,3 ms más. Con 100 IOPS
son 81 ms en vez de 31, y explica entero el P99 de ese caso.

**No se cambia.** De las cuatro o cinco operaciones extra, dos escrituras son obligatorias
mientras el archivo cruce, y evitar el cruce exige elegir sitio sabiendo el tamaño, que al
abrir no se conoce. Queda anotado por si se usa un disco lento de verdad.

## La referencia de IPC de 64 B

La métrica `ipc/roundtrip-64` cambió de significado sin cambiar de nombre. Ahora cada métrica
lleva su revisión ([regla](../benchmarks/README.md#workload-revisions)) y dos revisiones
distintas no se comparan: la referencia automática las salta, la política congelada las
rechaza y el histórico las separa.

Referencia recalculada, 24 arranques alternados por variante, 240 muestras:

| RTT de 64 B, µs | Mediana | P95 | P99 | Máximo | Icount |
|---|---:|---:|---:|---:|---:|
| H35, benchmark r1 | 23,73 | 323,60 | 454,52 | 1.044,70 | 51,84 (P95 116,95) |
| **H35, benchmark r2** | 23,73 | 32,74 | 38,77 | 52,87 | 52,38 |
| H36, benchmark r2 | 23,40 | 33,47 | 51,78 | 70,20 | 52,25 |
| H36 otra vez (A/A) | 23,45 | 31,48 | 36,34 | 51,05 | 52,25 |

La bajada del P95 es entera del benchmark: con r2, H35 y H36 no se distinguen. En icount hay
0,13 µs de diferencia, unas 8 instrucciones por ida y vuelta.

## Límites

- Una sola máquina y un solo día. Las trazas de QEMU añaden algo de tiempo a cada guardado.
- «Imagen en memoria» quita el `fsync` del anfitrión, no el FLUSH de NanoOS.
- Sin placa ni disco físico. Pendiente: cola de IPC con carga concurrente y otros tamaños.

Datos: [guardados](benchmarks/save-tail-2026-12-30.csv) e
[IPC](benchmarks/ipc-r2-baseline-2026-12-30.json).
