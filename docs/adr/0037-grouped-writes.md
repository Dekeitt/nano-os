# ADR 0037 — Agrupar escrituras en la página DMA

Estado: **aceptado**. Medidas en el [hito 36](../38-ipc-tail-grouped-saves.md).

El reparto de la página lo sustituye el [ADR 0038](0038-dma-page-sharing.md); el orden y los FLUSH siguen igual.

## Contexto

Un guardado escribía sus datos sector a sector y copiaba el directorio y las FAT a
un búfer para modificarlos. La página DMA del disco ya admite siete sectores por
petición, pero solo se aprovechaban al leer.

## Decisión

1. **Preparar los datos en la página DMA** y escribirlos juntos cuando son contiguos.
2. **Vaciar lo preparado antes de cualquier otra petición**: consultar la FAT,
   confirmar o leer otro archivo. Si falla, el guardado entero queda descartado.
3. **Modificar directorio y FAT en esa página.** Un sector leído para modificarlo nunca
   se sirve después como lectura guardada.
4. **Una sola puerta en el driver** comprueba rango, disco de solo lectura y estado.

No cambian el formato, el orden ni los dos FLUSH del [ADR 0032](0032-file-replace.md).

## Alternativas descartadas

- **Un búfer propio de siete sectores**: una página más; el perfil de 216 KiB no arranca.
- **Espacio reservado con copia doble y CRC**: deja de ser FAT16 corriente.
- **Retrasar la liberación de la versión anterior**: deja clústeres perdidos a la vista.

## Consecuencias

- Un corte puede dejar a medias un grupo de siete sectores en vez de uno. Da igual: son
  clústeres libres hasta que se publica el directorio.
- Un error de escritura puede aparecer en un `write` posterior o en `close`, no en el
  que entregó esos bytes. El resultado sigue siendo todo o nada.
- Intercalar lecturas de otro archivo obliga a vaciar y pierde la agrupación.
