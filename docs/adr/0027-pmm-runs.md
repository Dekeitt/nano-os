# ADR 0027 — Asignación contigua y liberación transaccional por palabra

Estado: V1 rechazada; V2 aceptada en [CI #161](https://github.com/Dekeitt/nano-os/actions/runs/52363351775).

Contexto: allocateRun/freeRun recorrían bit a bit incluso tramos largos,
con reservas y memoria fragmentada. H24 ya usa máscaras del bitmap.

Decisión inicial V1: conservar first-fit por región, operar con runs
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


Decisión final: V2 por defecto, referencia por página compilable. CI
#161 91 Zig y 52 Python, 126/126 pasos en ambos modos. 30 sesiones,
270 capturas exactas y FAT16 íntegro; H23 255 páginas netas en todos
los pares H25. Small 32 MiB dense 29,971→1,983 μs, fragmented
33,891→1,993 μs, fallo 32,511→2,234 μs. Misma política y sin campos
nuevos. El mínimo y el ELF persistente Small no crecen, PT_LOAD
persistente +196 B, mismas 39 páginas. El perfil gráfico ELF +4096 B,
PT_LOAD +176 B; Debug persistente normal +1 página respecto a H24.
Caso early/1 no mejora; asignación individual allocate() intacta.
No afirmar aceleración del escritorio ni hardware real. Adoptar por
beneficio en tramos y peor caso; no duplicar rutas H26. Renumerado de 0026 a 0027 en H27 para preservar el ADR 0026 de H26 en main.
[Resultados y datos](../25-pmm-runs.md).
