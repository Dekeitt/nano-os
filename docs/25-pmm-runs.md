# H25 — Tramos contiguos del PMM

Estado: V1 funcionalmente verificada en CI #153, no adoptada por regresión de fragmentación Small. V2 pendiente de CI y decisión de adopción.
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
2. V1 recorría runs de ceros/unos mediante CTZ; se rechaza por
   fragmentación adversa en Small. V2 obtiene el prefijo libre con
   CTZ, que puede completar el sufijo de la palabra anterior. Si el
   tramo puede caber dentro de la palabra, usar AND de ventanas
   desplazadas para detectar inicios de runs: duplicar ancho
   comprobado y cubrir el resto con una última ventana solapada.
   Para count > 64 omitir búsqueda interior. CLZ del ocupado más
   alto calcula el sufijo. Todas las operaciones limitadas a la
   palabra/región y first-fit exacto; sin recorrer alternancias.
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
No afirmar coste 64x menor: la V1 también recorría los runs internos
y resultó más lenta en alternancia. V2 evita ese recorrido. Usar muestras, no promediar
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
4096 operaciones de estado determinista. V2 añade 256 patrones de
palabras por todas las longitudes de una región de 151 páginas.
Comparar ambos bitmaps, contador y hint tras cada operación incluyendo fallos. El parser host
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


## V1: resultados de CI #153 y decisión de no promover

[CI #153](https://github.com/Dekeitt/nano-os/actions/runs/52361061820),
commit `24109854fd1459aa2b941efc0f1eec05aa51e065`, 90/90 Zig,
52 Python, 126/126 pasos en ambos modos, todas las regresiones.
30 sesiones (270 capturas), disco íntegro y 104 páginas dinámicas
recuperadas. [Muestras V1](benchmarks/h25-pmm-runs-v1.json).

Mediana de allocateRun, microsegundos por operación, 32 MiB Small,
dos sesiones por variante. La medida incluye lectura de CNTPCT.
| Escenario | Páginas | Consultas por página → palabra | Referencia | V1 |
|---|---:|---:|---:|---:|
| early | 76 | 76 → 2 | 0,819 | 0,140 |
| cross | 76 | 139 → 3 | 1,208 | 0,365 |
| dense | 76 | 8143 → 128 | 27,521 | 3,008 |
| fragmented | 2 | 8065 → 127 | 28,423 | 67,353 |
| fragmented | 76 | 8139 → 128 | 30,051 | 65,042 |
| fail | 76 | 8192 → 128 | 29,574 | 66,114 |

Mejoras claras en tramos largos contiguos y densos; **rechazar V1 por
regresión de 2,1–2,4x en Small fragmentado/fallo** en 8/32/64 MiB.
Debug no mostró esa regresión, pero no fragmentar la implementación
por modo sin intentar una solución común. Liberación cross, Small
32 MiB 0,744→0,205 μs. La huella normal Small mantiene 127600 B ELF
y 39 páginas; PT_LOAD 151968→152200 B (+232 B). Mínimo 25120/41496 B
intacto. Debug normal 1681968/457540→1684120/459124 B y **113
páginas** en ambas variantes; H24 normal tenía 112. El refactor
conservador también cruzó un límite de página Debug. No se afirma
mejora de latencia de escritorio; una sola sesión normal por RAM.
No promocionar los binarios V1 a main; medir V2 y revisar huella.

V2: ventanas AND, prefijo/sufijo, sin bucle por runs internos. Modelo
Python de 120.000 búsquedas coincidentes; pendiente de ejecución Zig/QEMU.
H26 independiente en [issue #26](https://github.com/Dekeitt/nano-os/issues/26)
introduce cambios de rutas calientes en su propia rama. No mezclar hasta
verificar H25; coordinar en [H27](https://github.com/Dekeitt/nano-os/issues/27).
