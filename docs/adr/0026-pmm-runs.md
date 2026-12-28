# ADR 0026 — Asignación contigua y liberación transaccional por palabra

Estado: propuesto, pendiente de CI.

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
