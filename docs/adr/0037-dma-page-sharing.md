# ADR 0037 — La página DMA del disco agrupa datos y conserva dos tablas

Estado: **aceptado**. Medidas en el [hito 36](../38-fewer-disk-requests.md). Amplía el
[ADR 0032](0032-file-replace.md) sin cambiar el formato ni el orden de publicación.

## Contexto

Guardar una nota costaba diez peticiones al disco, y una de 3,7 KB, diecisiete. Cada
sector de datos salía por separado, y la FAT y el directorio se releían en cada paso
aunque acabaran de pasar por la misma página DMA.

## Decisión

1. **La página DMA se reparte en siete sectores fijos**: cinco para lectura por
   adelantado o para datos contiguos que esperan a escribirse, uno para la última FAT y
   otro para el último directorio. No se gasta RAM nueva.
2. **Los datos contiguos salen juntos.** Lo que espera se escribe antes de cualquier
   FLUSH, antes de reutilizar su sitio y al llegar a cinco sectores.
3. **Las tablas se editan en la página** y se escriben enseguida, una petición por copia.
4. **Ante cualquier fallo se olvida todo**, incluida una tabla editada y no escrita.
   Montar también lo olvida.
5. **El reparto vive en `src/fs/dma_page.zig`**, fuera del driver, para que las pruebas
   de cortes y fallos ejecuten el mismo código que el kernel.

Siguen los dos FLUSH: uno tras los datos y la cadena nueva, otro tras publicar el
directorio.

## Alternativas descartadas

- **Reservar de antemano una segunda copia y alternar**: bajaría a cuatro o cinco
  peticiones, pero deja clústeres sin dueño tras cada apagado y cualquier `fsck` del
  anfitrión los denunciaría.
- **Archivo de sesión propio, con secuencia y CRC**: `NOTE.TXT` dejaría de ser un texto
  que otro sistema pueda abrir.
- **Un solo FLUSH**: el directorio podría llegar al disco antes que los datos.
- **Las dos copias de la FAT en un aviso**: necesita ocho descriptores y ahorra dos
  esperas de unos 0,1 ms. No compensa el código.
