# Hito 31 — Archivos de hasta 64 KiB

Pone en práctica el [diseño 32](32-file-replace-design.md) y el
[ADR 0032](adr/0032-file-replace.md), por entregas.

## Entrega 1: leer

- Hasta 64 KiB por archivo (antes 4), guardado como un máximo de ocho tramos.
- Hasta 7 sectores contiguos por petición, los que caben en la página DMA.
- No cambia nada de lo que se escribe en el disco.

Lecturas de 256 B, ReleaseSmall, 32 MiB, QEMU TCG. Mediana de 27 muestras en tres
arranques alternados; las instrucciones excluyen la espera al dispositivo:

| Archivo | Peticiones | Tiempo | Instrucciones |
|---|---:|---:|---:|
| 4 KiB contiguo | 8 → 2 | 386 → 99 µs | 4.769 → 3.458 |
| 4 KiB en ocho tramos | 8 → 8 | 384 → 383 µs | 4.756 → 4.879 |
| 64 KiB contiguo | no se aceptaba → 19 | 952 µs | 49.270 |
| Montaje, 2 archivos de 4 KiB | 4 → 4 | 197 → 201 µs | 11.913 → 11.718 |

Los archivos actuales del escritorio ocupan uno o dos sectores sueltos: ahí no hay
diferencia. **Coste:** 292 B de código, que estrenan página en la imagen
persistente (4 KiB de RAM). La tabla de archivos sigue en 448 B.

### Caché en la página DMA

Los sectores leídos por adelantado se sirven desde la propia página DMA. El driver
los olvida al empezar cualquier petición y al reiniciarse, y solo los publica
cuando la lectura termina bien. Escribir relee siempre el sector.

### Qué se rechaza

Más de 64 KiB, más de ocho tramos, cadena más corta o más larga que el tamaño,
ciclos y clústeres compartidos. Todo volumen aceptado antes sigue siéndolo.

### Verificación

- Siete pruebas nativas nuevas: límites, ciclos, solapes, final del volumen y
  fallo de lectura. El dispositivo simulado machaca su página en cada petición,
  para detectar cualquier uso de datos viejos.
- En QEMU, un archivo de 64 KiB y otro de ocho tramos se comparan enteros, con 54
  lecturas exactas en la sesión y la imagen del host intacta.
- 135/135 pasos en Small, 134/134 en Debug, benchmarks de CI en local.

## Entrega 2: crear y reemplazar

Abrir con «truncar» (8) empieza un reemplazo; con «crear» (4), también si el archivo
no existe. `write` añade al final y `close` lo confirma. Está en
`src/fs/fat_replace.zig`.

| Situación | Resultado |
|---|---|
| El programa muere o sale sin cerrar | Queda el archivo anterior |
| Error al escribir, más de 64 KiB o sin sitio | Se descarta entero, aunque se cierre |
| Abierto por otro, u otro reemplazo en curso | `-11` |
| Leer y reemplazar con el mismo descriptor | `-13` |
| Noveno archivo o directorio lleno | `-28` |
| Fallo justo al publicar | `-5` en todo el volumen hasta remontar: no se sabe qué quedó |

**Cambio sobre el diseño:** se reserva en el hueco más grande, no en el primero. El
primero podía agotar los ocho tramos en huecos sueltos habiendo sitio seguido.

| Guardar, 32 MiB, TCG, 18 muestras | Peticiones | Mediana |
|---|---:|---:|
| 16 B dentro del sector, como antes | 3 | 0,22 ms |
| 16 B reemplazando | 15 | 0,99 ms |
| 4 KiB | 19 | 1,36 ms |
| 64 KiB | 139 | 8,59 ms |

Las escrituras iban de sector en sector. Desde el [hito 36](38-ipc-tail-grouped-saves.md)
se agrupan hasta siete sin usar más RAM.

### Verificación

- El barrido de cortes corre sobre el código real: siete guardados en seis
  situaciones del directorio, de 355 a 483 cortes cada una, y una muestra de 400 por
  grupo con 64 KiB. Todos montan y conservan lo confirmado.
- Fallo inyectado en cada una de las 14 peticiones de un guardado: nunca se anuncia
  un guardado que no esté confirmado, y después se puede volver a guardar.
- Clústeres defectuosos, falta de sitio y 300 guardados al azar, comparando la
  memoria con el volumen vuelto a montar y sin espacio perdido.
- Se estropeó el código de 16 maneras; las pruebas detectaron 15. Faltaba comprobar
  que el sobrante del último sector va a cero; añadida.
- En QEMU, la shell de disco copia 64 KiB, reemplaza y crea. La imagen se revisa con
  un lector independiente en Python y, a mano, con mtools.
- 137/137 pasos en Small, 136/136 en Debug.

## Entrega 3: el editor

![Editor con varias líneas](capturas/hito-31-qemu.png)

- La nota pasa de 16 a **4.000 caracteres** en varias líneas. Intro, flechas, Inicio,
  Fin, Retroceso y Supr. F2 guarda, y crea `NOTE.TXT` si no existe.
- Se ven dos filas de 20 columnas con desplazamiento: es lo que cabe en el mensaje de
  64 bytes entre el editor y el compositor. Las líneas largas se parten.
- El cursor es un subrayado amarillo. No se dibuja justo detrás de la última letra,
  donde ya es evidente; así escribir no repinta más que antes.
- Si la nota no es texto ASCII o no cabe, muestra `NOTE ERROR` y no la guarda, para no
  perder lo que contiene. Con el texto lleno, `NOTE FULL`.
- Las notas antiguas de 16 bytes pierden al abrirse los espacios de relleno.
- El explorador lista los ocho archivos posibles (antes, cuatro).

**RAM:** ninguna página más. El texto ocupa el resto de la página de datos del
editor, que solo usaba 8 bytes; `.bss` deja de alinearse a página en
`apps/shell/linker.ld`.

| Escritorio persistente, 32 MiB, TCG | H30 | H31 |
|---|---:|---:|
| Imagen en RAM | 26 páginas | 27 páginas |
| Páginas de los cuatro programas | 25 | 25 |
| Instrucciones hasta la primera pantalla | 366.940 | 368.013 (+0,3 %) |
| Sesión completa | 647.616 | 660.109 (+1,9 %) |
| Guardar la nota, peticiones | 3 | 12 |
| Guardar la nota, disco | 2,8 ms | 5,2 ms |

Guardar cuesta más por la garantía: dos FLUSH y las FAT. Antes, un corte entre
sectores no podía ocurrir porque la nota cabía en uno.

### Verificación

- 36.000 teclas al azar contra un modelo ingenuo del texto y de las filas.
- Dos sesiones nuevas en QEMU, comparadas píxel a píxel: varias líneas con cursor y
  nota llena. Tras cada guardado se compara la **imagen de disco completa** con una
  calculada aparte.
- 135/135 pasos en Small y 134/134 en Debug (desaparece el módulo de la nota fija).
  Benchmarks de CI en local; las cifras exactas de NanoBench no suben.

## Límites

- TCG no mide hardware; un disco real tendrá otras latencias.
- La garantía supone que el dispositivo escribe cada sector de 512 B entero o nada.
- El escritorio solo escribe `NOTE.TXT`; los archivos mayores se crean desde la shell
  de disco (`save`, `cp`).
- Un programa no puede cancelar un reemplazo sin terminar: cerrar lo confirma.
