# ADR 0026 — Asignación contigua y liberación transaccional por palabra

Estado: V1 rechazada por rendimiento; V2 propuesta, pendiente de CI.

Contexto: allocateRun/freeRun recorrían bit a bit incluso tramos largos,
con reservas y memoria fragmentada. H24 ya usa máscaras del bitmap.

Decisión candidata: conservar first-fit por región, operar con runs
de ceros/unos mediante CTZ, reconocer palabras llenas/libres y mantener
longitud cruzando palabras. Operar sobre máscaras al reservar/liberar.
Validar todas las páginas y devolver exactamente el primer error
antes de mutar. Backend de referencia compilable para comparación.
No tocar estado de PMM, tamaño de bitmap, API externa ni hardware.

Alternativas: buddy allocator o lista de huecos (más metadatos,
política distinta), usar hint como inicio (cambia first-fit), añadir
bitmap de resumen (memoria/consistencia duplicadas), cambiar política
de tramos entre regiones (contrato distinto al actual). No adoptar por
conteos teóricos: medir duración, huella y regresiones. Especialmente
vigilar búsquedas alternadas y operaciones pequeñas.


V1: [CI #153](https://github.com/Dekeitt/nano-os/actions/runs/52361061820)
verde; Small 32 MiB tramo denso 27,521→3,008 μs, pero alternancia
30,051→65,042 μs y fallo 29,574→66,114 μs. No aceptar V1. V2 combina
prefijo/sufijo CTZ/CLZ y AND de ventanas duplicadas/solapadas; evita
recorrer alternancias internas. Para count > 64 basta comprobar el
prefijo contra el sufijo acumulado, y conservar sufijo para la
siguiente palabra. Mantener el benchmark y comparar huella normal.
