# H25 — Tramos contiguos del PMM

Estado: candidato implementado; pendiente de CI y decisión de adopción.
H24 aceleró la consulta de reservas de la MMU. En ejecución, AllocateRun
y FreeRun de H24 recorrían una página por vez. La carga gráfica requiere
memoria física contigua para el framebuffer/DMA, y el scheduler para
pilas. No cambiar las políticas de colocación ni la capa de aislamiento.

## Algoritmo

Se conserva el bitmap usado y reservado, descriptores de RAM, contador
de páginas libres y pista de asignación individual. No se asigna
memoria adicional, no se añade otro bitmap, caché ni lista de tamaños.

1. Por cada región física ordenada, examinar solo su intervalo lógico.
   Leer una palabra u64 y desplazar los bits anteriores al tramo.
2. `@ctz(busy)` obtiene el prefijo libre y `@ctz(~busy)` el ocupado.
   Limitar cada cantidad al final de la región/palabra. Acumular la
   longitud libre a través de palabras, nunca a través de regiones.
   Si se llega a count, devolver exactamente el primer índice.
3. Tras encontrar un tramo completo, actualizar el bitmap usado con
   máscaras por palabra (una RMW por palabra). Mantener free_pages y
   no usar hint como límite de búsqueda contigua.
4. Para liberar, validar los límites como H24. Por palabra, encontrar
   `bad = (reserved | ~used) & mask`. El primer bit erróneo por CTZ
   preserva la precedencia exacta: un DoubleFree anterior no puede
   quedar oculto por una reserva posterior. No cambiar nada hasta
   validar el tramo completo. Limpiar con máscaras y ajustar hint.

Las máscaras de principio y fin se limitan al intervalo solicitado.
Caso especial de longitud 64 evita desplazamiento 64, inválido para
u64. Las regiones físicamente adyacentes permanecen independientes
para asignar/liberar tramos (a diferencia del mapa MMU H24). AArch64
sigue con un núcleo y llamadas serializadas. No altera W^X ni DMA,
procedencia de reservas, ABI, MMIO o zeroing.

## Comparación

`-Dpmm-run-words=false` referencia por página (misma colocación y
validación); `true` candidato por palabras. Selección de compilación,
sin rama en ejecución. `-Dpmm-benchmark=true` añade un microbenchmark
de metadatos sintéticos al boot antes de MMU/scheduler/IRQ; no asigna,
lee ni toca los marcos físicos representados por el bitmap sintético.
No se añade estado persistente; la memoria temporal solo existe en el
perfil instrumentado. Los contadores se obtienen en una pasada medida
en número de consultas; los ticks CNTPCT se toman aparte, sin contadores.

| Escenario | Carga |
|---|---|
| early | 1, 2, 4, 75, 76 páginas al inicio de RAM libre |
| cross | 76 páginas tras 63 reservas; cruza tres palabras |
| dense | 76 páginas tras reservar todas menos las últimas 125 |
| fragmented | Alternancia ocupado/libre hasta las últimas 128; 2 y 76 |
| fail | Alternancia en toda la RAM, solicitar 76 (fallo sin mutación) |

64 repeticiones por escenario, dos rondas por variante/memoria/modo.
Tiempo por allocateRun/freeRun (incluye lecturas del contador,
sin setup, impresión, ni contadores). El caso fail no libera.
Consultas de búsqueda: lecturas lógicas de `used`. Validación: lecturas
lógicas de `reserved` y `used`. Updates: RMW de `used`, no bytes/ciclos.
No afirmar coste 64x menor: en alternancia el backend por palabras
también debe recorrer los runs internos. Usar muestras, no promediar
escenarios heterogéneos como si representaran una carga real.

La CI ejecuta además la misma carga persistente sin instrumentación
para ambos backends, una sesión por memoria/modo. 20 sesiones micro,
10 normales, 9 capturas exactas cada una, FAT16 completo esperado,
7 lecturas, 1 write, 1 flush y recuperación de 104 páginas dinámicas.
Medir ELF, PT_LOAD y páginas estáticas por separado, mantener H23/H24.
No comparar el primer frame de compilaciones con microbenchmark:
incluye deliberadamente trabajo extra. El tiempo host normal es
orientativo (pocas repeticiones); no es medición de placa ARM ni energía.

## Pruebas

Nativas: patrones exhaustivos de 8 bits atravesando palabra (256 × 10
longitudes), reservas de un byte, regiones adyacentes/dispersas, casos
inválidos, precedencia de errores, asignación individual entre tramos,
4096 operaciones de estado determinista. Comparar ambos bitmaps,
contador y hint tras cada operación incluyendo fallos. El parser host
verifica los recuentos analíticos, dirección first-fit, frecuencias,
repeticiones y que el escritorio real recupera recursos y disco.

Ejemplo por modo:
```sh
for words in false true; do
  for bench in false true; do
    zig build persistent-image -Dpmm-run-words=$words -Dpmm-benchmark=$bench --prefix /tmp/nano-pmm-$words-$bench
  done
done
python3 tests/pmm_run_performance.py --page /tmp/nano-pmm-false-true/bin/nano-persistent.elf --word /tmp/nano-pmm-true-true/bin/nano-persistent.elf --page-normal /tmp/nano-pmm-false-false/bin/nano-persistent.elf --word-normal /tmp/nano-pmm-true-false/bin/nano-persistent.elf --label ReleaseSmall --memory 8 32 64
```

Local: 52 Python superadas; Zig/QEMU no disponibles aquí. CI remota
decidirá el resultado, tamaño y si activar el candidato.
