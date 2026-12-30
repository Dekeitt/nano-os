# Hito 36 — Cola de IPC y guardados agrupados

Experimentos de la [issue #50](https://github.com/Dekeitt/nano-os/issues/50) sobre
`99cd534`. Todo medido en QEMU 8.2.2 TCG, sin hardware. «Icount» avanza 16 ns por
instrucción y se repite exactamente; «reloj» incluye el ruido del host.

| Experimento | Resultado |
|---|---|
| Cola de IPC de 64 B | Era un error del benchmark: corregido |
| Preempción sin otro proceso listo | Aplicado: 449 → 251 instrucciones |
| Guardar agrupando escrituras | Aplicado: nota llena, 19 → 12 operaciones |
| Diagnóstico por serie compacto | Aplicado: 1.584 B menos de `.text` |
| GPU y disco a la vez, menos repintado, validación del planificador | Descartados, con cifras |

## IPC de 64 B

NanoBench daba un P95 de 277 µs para 64 B, con 16 µs de mediana, y no pasaba con 8 B.
Medía 10 lotes por arranque. Tras responder al último, el compañero ya no vuelve a
`receive`: escribe por la serie, sale y se retira, todo dentro de esa muestra. Con 8 B
no ocurre, porque después empieza la serie de 64 B. Una de cada diez muestras basta
para fijar el P95.

Ahora el compañero se bloquea también tras la última muestra, en los tres benchmarks
que lo repetían. Mismo kernel, 8 arranques alternados por versión del benchmark:

| RTT de 64 B | Mediana | P95 | Máximo |
|---|---:|---:|---:|
| Benchmark anterior, reloj | 23,5 µs | 331,0 µs | 348,2 µs |
| Benchmark corregido, reloj | 23,9 µs | 34,5 µs | 50,3 µs |
| Benchmark anterior, icount | 51,8 µs | 117,0 µs | 117,0 µs |
| Benchmark corregido, icount | 52,4 µs | 52,4 µs | 52,4 µs |

El kernel no ha mejorado aquí: **las colas de 64 B publicadas antes del 30-12-2026 no
se pueden comparar con las nuevas.**

### Lo que queda en la cola

`benchmarks/ipc_tail.py` guarda en cada muestra el inicio, la IRQ, la vuelta a EL0 y
el final, y coloca el plazo de CNTP entre 1 y 24 µs después del inicio.

- **Camino:** todos los mensajes van directos y se relevan sin coordinador; ni buzón ni
  copia doble en 8 ni en 64 B. La diferencia entre tamaños es el bucle del programa.
- **Entrega tardía:** en reloj, con el plazo dentro de la muestra, la IRQ solo llegó
  a tiempo 2 de 288 veces en el control; QEMU la entrega unos 250 µs tarde. Esas
  muestras tardan 37–43 µs de mediana, frente a 21 lejos del plazo, sin que el
  invitado ejecute nada más. Es el host.
- **Preempción:** es lo único del kernel, y se ha reducido.

### Preempción sin nadie más listo

La IRQ guardaba el contexto, volvía al coordinador y este elegía al mismo proceso.
Ahora, si el otro no está listo, se vuelve directamente, como tras una syscall. La
elección es la misma, el tick se cuenta y se rearma igual, y se comprueba el canario.
En Debug todo sigue pasando por el coordinador, que audita cada vuelta.

| Icount, 48 muestras interrumpidas | Antes | Después |
|---|---:|---:|
| Preempción, mediana | 7,18 µs | 4,02 µs |
| Preempción con el otro listo (P95) | 7,87 µs | 7,95 µs |
| RTT 8 B interrumpido, mediana | 50,37 µs | 43,94 µs |
| RTT 64 B interrumpido, mediana | 55,49 µs | 49,06 µs |
| RTT 64 B sin interrumpir, mediana | 45,98 µs | 45,82 µs |

En reloj, con 144 muestras por caso, la preempción baja de 20 a 1,3 µs. El primer RTT
tras la IRQ sube de 21 a 28 µs, porque el coordinador ya no deja su código en las
cachés del host; desde la IRQ hasta el final hay 52 → 45 µs. En ida y vuelta continua
no hay diferencia con el control A/A.

Solo afecta al runtime de IPC. En el escritorio el coordinador también reparte turnos
entre cuatro programas, y a 10 ticks por segundo el ahorro no compensa el código.

**Descartado:** relevar también dentro de la IRQ cuando el otro sí está listo. Añade 46
instrucciones a cada RTT normal.

## Guardar

Los sectores de datos se preparan en la página DMA, que ya admitía siete, y se escriben
juntos si son contiguos. El directorio y las FAT se modifican en esa misma página
([ADR 0037](adr/0037-grouped-writes.md)). No cambian el formato, los dos FLUSH ni el
orden: los datos llegan al disco antes que las FAT.

| | Antes | Después |
|---|---:|---:|
| Nota corta: lecturas + escrituras + FLUSH | 4 + 6 + 2 | 3 + 6 + 2 |
| Nota de 4.000 B: lecturas + escrituras + FLUSH | 4 + 13 + 2 | 3 + 7 + 2 |
| Nota de 4.000 B: P50 de tres rondas | 2,9–4,1 ms | 2,4–2,8 ms |
| Nota de 4.000 B: P95 de tres rondas | 3,8–4,7 ms | 2,7–3,5 ms |
| Nota corta: P50 de tres rondas | 4,2–4,7 ms | 4,5–4,9 ms |
| Sesión completa, instrucciones | 512.924 | 508.917 |

- Con la nota corta no hay mejora de tiempo, solo una lectura menos. Que saliese más lenta
  que la llena era del banco: [corregido en el hito 37](39-save-tail-and-campaigns.md).
- Una muestra nueva de la nota llena tardó 38 ms. La causa no está demostrada; no se ha
  repetido en los 2.800 guardados del hito 37.
- El `cp` de la shell alterna lecturas y escrituras de 256 B, así que apenas agrupa.

**Descartado:**

- **Sesión con espacio reservado, copia doble, secuencia y CRC.** No se ha prototipado.
  El directorio, que cabe en un sector, ya publica todo o nada con dos FLUSH. Otro
  formato añadiría código y otros sistemas no lo entenderían.
- **Liberar la versión anterior en el guardado siguiente.** Ahorra dos escrituras, pero
  tras cada guardado `fsck` vería clústeres perdidos.

## Tamaño

`uart.print` escribe una línea con sus valores en una sola llamada. La salida es la
misma byte a byte y el número de valores se comprueba al compilar.

| Imagen persistente | Antes | Después |
|---|---:|---:|
| `.text` (libre en su última página) | 53.212 B (36) | 51.628 B (1.620) |
| `.rodata` (libre) | 28.668 B (4) | 28.656 B (16) |
| `.bss` | 15.920 B | 15.088 B |
| Instrucciones hasta la primera pantalla | 271.872 | 268.468 |
| RAM mínima | 216 KiB | 216 KiB |

Ocupa las mismas páginas. Sin este ahorro, agrupar escrituras costaba una más y ya no
arrancaba con 216 KiB.

## Descartados

- **Iniciar GPU y disco a la vez.** El arranque tarda 20,3 ms dentro del invitado y 51 ms
  desde que se lanza QEMU. Montar el disco son 3,4 ms e iniciar la GPU 1,8, así que
  solaparlos ahorraría como mucho 1,8 a cambio de dos drivers asíncronos.
- **No repintar lo tapado.** La primera pantalla escribe 141.775 píxeles para 76.800.
  Saltar las órdenes tapadas enteras evita el 5 %; recortar las demás obliga a comparar
  todas con todas en cada franja, que cuesta casi lo que ahorra.
- **Perfil gráfico con menos RAM.** Ya existe: franjas de 24 filas y daño parcial desde
  el [ADR 0033](adr/0033-strip-rendering.md).
- **Simplificar la validación del marco en el planificador.** 524 → 522 ticks por cambio.
  No justifica tocar una comprobación de seguridad.

## Comparativa entre versiones

La campaña H29–H33 incluye ahora `current`, que es siempre el commit que la ejecuta.
En local se han medido las partes de NanoOS, 12 rondas equilibradas por medida:

| Mediana (P95) | H29 | H33 | `current` |
|---|---:|---:|---:|
| Syscall `info` | 711 ns (1.954) | 756 ns (1.787) | 752 ns (1.891) |
| Escribir cero bytes | 723 ns (764) | 715 ns (774) | 717 ns (773) |
| IPC 8 B | 17,1 µs (26,8) | 16,9 µs (25,0) | 16,8 µs (22,9) |
| IPC 64 B | 17,5 µs (24,2) | 17,2 µs (25,5) | 17,2 µs (24,9) |

`info` es un 5 % más lenta que en H29 en las 12 rondas; el salto ya estaba en H30. El
cambio de hilo varía hasta 2,3 veces entre arranques y no permite ordenar versiones.
Las de Zephyr, FreeRTOS y ThreadX están en el
[hito 37](39-save-tail-and-campaigns.md).

## Reproducir

```sh
git archive HEAD | tar -x -C DIR
python3 benchmarks/ipc_tail.py prepare DIR && (cd DIR && zig build ipc-image)
python3 benchmarks/ipc_tail.py campaign --control A.elf --candidate B.elf \
    --same --output r.json --logs logs
```

Datos crudos: [muestras de IPC](benchmarks/ipc-tail-2026-12-30.csv) y
[último lote](benchmarks/ipc-last-sample-2026-12-30.json).
