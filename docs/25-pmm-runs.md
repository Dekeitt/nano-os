# H25 — Tramos contiguos del PMM

Estado: V2 aceptada y verificada en [CI #161](https://github.com/Dekeitt/nano-os/actions/runs/52363351775). V1 rechazada por rendimiento en fragmentación.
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

Local: 52 Python superadas; Zig/QEMU no disponibles aquí. La CI remota
verifica la compilación, pruebas nativas y emulación.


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
Python de 120.000 búsquedas coincidentes; ver resultados CI #161 abajo.
H26 independiente en [issue #26](https://github.com/Dekeitt/nano-os/issues/26)
introduce cambios de rutas calientes en su propia rama. No mezclar hasta
verificar H25; coordinar en [H27](https://github.com/Dekeitt/nano-os/issues/27).

## V2: CI #161 verificada, decisión final

[CI #161](https://github.com/Dekeitt/nano-os/actions/runs/52363351775)
terminó success; commit `561f8869128ff6cb540c32f9a080157e70961807`,
job 161960698979. Zig 0.15.2, QEMU 8.2.2 TCG. 91/91 pruebas Zig,
52/52 Python, 126/126 pasos en ambos modos. Todas las regresiones
H01–H24 superadas. Dos rondas por variante/memoria/modo instrumentadas,
una sin instrumentación: 30 sesiones, 270 capturas exactas,
7 lecturas, un write y un FLUSH cada una, FAT16 entero esperado,
104 páginas dinámicas recuperadas, 7 tablas intactas; H23 A/B conserva
255 páginas netas en todos los pares dentro de H25. Datos reproducibles:
[JSON V2](benchmarks/h25-pmm-runs-v2.json).

**Adoptar V2** por defecto, no V1. Small 32 MiB: crear 76 páginas
al inicio 0,809→0,158 μs (-80,4 %), cross 1,068→0,313 μs, dense
29,971→1,983 μs (-93,4 %), fragmentación 33,891→1,993 μs (-94,1 %),
fallo sin tramo 32,511→2,234 μs (-93,1 %). Fragmentación con 2 páginas
34,275→3,224 μs. Liberación cross 0,816→0,221 μs (-73,0 %).
En Debug 32 MiB, dense 360,785→12,562 μs, fragmentación
403,837→11,097 μs, fallo 400,614→11,235 μs. Denso, fragmentado
y fallo mejoran en **todos** los tamaños probados; la V1 se rechazó
por su regresión Small. No confundir 64x menos consultas con 64x
menos tiempo. El caso early/1 al comienzo del benchmark es más lento
en 32/64 MiB Small y Debug; incluye coste de puesta en marcha de la
primera ruta TCG y lecturas de contador (no guardar una afirmación de
mejora universal). El usuario de allocate() individual no cambia.

### Medianas de microbenchmark por RAM, modo y escenario

| Modo | RAM MiB | Escenario | Páginas | Búsqueda página → palabra | Allocate A → B (µs) | Free A → B (µs) |
|---|---:|---|---:|---:|---:|---:|
| ReleaseSmall | 8 | early | 1 | 1 → 1 | 1,768 → 1,866 | 2,207 → 2,380 |
| ReleaseSmall | 8 | early | 2 | 2 → 1 | 0,223 → 0,150 | 0,204 → 0,188 |
| ReleaseSmall | 8 | early | 4 | 4 → 1 | 0,149 → 0,136 | 0,204 → 0,183 |
| ReleaseSmall | 8 | early | 75 | 75 → 2 | 0,768 → 0,426 | 0,807 → 0,254 |
| ReleaseSmall | 8 | early | 76 | 76 → 2 | 0,788 → 0,157 | 0,823 → 0,200 |
| ReleaseSmall | 8 | cross | 76 | 139 → 3 | 1,058 → 0,315 | 0,853 → 0,221 |
| ReleaseSmall | 8 | dense | 76 | 1999 → 32 | 7,915 → 0,727 | 0,830 → 0,248 |
| ReleaseSmall | 8 | fragmented | 2 | 1921 → 31 | 7,880 → 1,272 | 0,271 → 0,294 |
| ReleaseSmall | 8 | fragmented | 76 | 1995 → 32 | 11,503 → 0,618 | 1,270 → 0,218 |
| ReleaseSmall | 8 | fail | 76 | 2048 → 32 | 8,599 → 0,846 | 0,000 → 0,000 |
| ReleaseSmall | 32 | early | 1 | 1 → 1 | 1,555 → 1,828 | 2,240 → 2,575 |
| ReleaseSmall | 32 | early | 2 | 2 → 1 | 0,211 → 0,149 | 0,195 → 0,186 |
| ReleaseSmall | 32 | early | 4 | 4 → 1 | 0,150 → 0,136 | 0,208 → 0,184 |
| ReleaseSmall | 32 | early | 75 | 75 → 2 | 0,856 → 0,384 | 0,815 → 0,208 |
| ReleaseSmall | 32 | early | 76 | 76 → 2 | 0,809 → 0,158 | 0,898 → 0,202 |
| ReleaseSmall | 32 | cross | 76 | 139 → 3 | 1,068 → 0,313 | 0,816 → 0,221 |
| ReleaseSmall | 32 | dense | 76 | 8143 → 128 | 29,971 → 1,983 | 0,842 → 0,212 |
| ReleaseSmall | 32 | fragmented | 2 | 8065 → 127 | 34,275 → 3,224 | 0,236 → 0,234 |
| ReleaseSmall | 32 | fragmented | 76 | 8139 → 128 | 33,891 → 1,993 | 0,838 → 0,231 |
| ReleaseSmall | 32 | fail | 76 | 8192 → 128 | 32,511 → 2,234 | 0,000 → 0,000 |
| ReleaseSmall | 64 | early | 1 | 1 → 1 | 1,723 → 2,116 | 2,399 → 2,619 |
| ReleaseSmall | 64 | early | 2 | 2 → 1 | 0,223 → 0,136 | 0,193 → 0,183 |
| ReleaseSmall | 64 | early | 4 | 4 → 1 | 0,148 → 0,161 | 0,204 → 0,217 |
| ReleaseSmall | 64 | early | 75 | 75 → 2 | 0,772 → 0,387 | 0,812 → 0,208 |
| ReleaseSmall | 64 | early | 76 | 76 → 2 | 0,786 → 0,158 | 0,810 → 0,197 |
| ReleaseSmall | 64 | cross | 76 | 139 → 3 | 1,159 → 0,311 | 0,907 → 0,221 |
| ReleaseSmall | 64 | dense | 76 | 16335 → 256 | 62,776 → 3,771 | 0,937 → 0,216 |
| ReleaseSmall | 64 | fragmented | 2 | 16257 → 255 | 63,901 → 5,835 | 0,219 → 0,211 |
| ReleaseSmall | 64 | fragmented | 76 | 16331 → 256 | 67,228 → 3,990 | 0,859 → 0,235 |
| ReleaseSmall | 64 | fail | 76 | 16384 → 256 | 64,772 → 4,019 | 0,000 → 0,000 |
| Debug | 32 | early | 1 | 1 → 1 | 7,938 → 9,895 | 8,233 → 10,821 |
| Debug | 32 | early | 2 | 2 → 1 | 0,836 → 0,594 | 0,883 → 0,717 |
| Debug | 32 | early | 4 | 4 → 1 | 0,873 → 0,580 | 1,027 → 0,704 |
| Debug | 32 | early | 75 | 75 → 2 | 7,948 → 1,491 | 9,654 → 1,000 |
| Debug | 32 | early | 76 | 76 → 2 | 7,980 → 0,737 | 9,958 → 0,824 |
| Debug | 32 | cross | 76 | 139 → 3 | 10,893 → 1,475 | 9,898 → 0,979 |
| Debug | 32 | dense | 76 | 8143 → 128 | 360,785 → 12,562 | 10,101 → 0,987 |
| Debug | 32 | fragmented | 2 | 8065 → 127 | 393,158 → 16,621 | 1,012 → 0,886 |
| Debug | 32 | fragmented | 76 | 8139 → 128 | 403,837 → 11,097 | 9,895 → 0,998 |
| Debug | 32 | fail | 76 | 8192 → 128 | 400,614 → 11,235 | 0,000 → 0,000 |
| Debug | 64 | early | 1 | 1 → 1 | 7,809 → 10,020 | 8,446 → 10,666 |
| Debug | 64 | early | 2 | 2 → 1 | 0,815 → 0,582 | 0,758 → 0,715 |
| Debug | 64 | early | 4 | 4 → 1 | 0,866 → 0,575 | 1,030 → 0,704 |
| Debug | 64 | early | 75 | 75 → 2 | 7,874 → 1,391 | 9,801 → 0,897 |
| Debug | 64 | early | 76 | 76 → 2 | 7,876 → 0,777 | 10,101 → 0,824 |
| Debug | 64 | cross | 76 | 139 → 3 | 10,804 → 1,427 | 9,688 → 0,977 |
| Debug | 64 | dense | 76 | 16335 → 256 | 722,846 → 21,220 | 10,540 → 0,905 |
| Debug | 64 | fragmented | 2 | 16257 → 255 | 791,832 → 31,267 | 1,067 → 0,922 |
| Debug | 64 | fragmented | 76 | 16331 → 256 | 808,705 → 21,144 | 10,170 → 1,020 |
| Debug | 64 | fail | 76 | 16384 → 256 | 797,377 → 21,346 | 0,000 → 0,000 |


### Huella normal y arranque host

| Modo | RAM MiB | ELF A → B (B) | PT_LOAD A → B (B) | Páginas estáticas A → B | Libres restauradas A → B | Primer frame host A → B (ms) |
|---|---:|---:|---:|---:|---:|---:|
| ReleaseSmall | 8 | 127600 → 127600 | 151968 → 152164 | 39 → 39 | 2001 → 2001 | 139,832 → 141,156 |
| ReleaseSmall | 32 | 127600 → 127600 | 151968 → 152164 | 39 → 39 | 8145 → 8145 | 140,623 → 146,361 |
| ReleaseSmall | 64 | 127600 → 127600 | 151968 → 152164 | 39 → 39 | 16337 → 16337 | 141,289 → 141,520 |
| Debug | 32 | 1681968 → 1684440 | 457540 → 459476 | 113 → 113 | 8071 → 8071 | 154,309 → 158,037 |
| Debug | 64 | 1681968 → 1684440 | 457540 → 459476 | 113 → 113 | 16263 → 16263 | 155,292 → 157,511 |


Normal H24→H25 V2: mínimo Small 25120/41496 B ELF/PT_LOAD sin cambio;
persistente Small 127600/151968→127600/152164 B (+196 B PT_LOAD),
39 páginas estáticas iguales; 8 MiB mantienen 2001 restauradas/1897
libres durante sesión. Perfil gráfico de demostración Small
37408/51372→41504/51548 B; ELF +4096 B, PT_LOAD +176 B; no equiparar tamaño de archivo con RAM.
Persistente Debug H24 1675408/457212→1684440/459476 B; las páginas
estáticas pasan de 112 a 113 (+4 KiB). El A/B H25 conserva 113 tanto
en referencia refactorizada como V2. No es un incremento de bitmap
ni metadatos: no se añade campo. En modo normal no existe benchmark.
En 32/64 MiB Debug quedan 8071/16263 libres restauradas frente a
8072/16264 en H24. No ocultar este coste. La latencia host no muestra
mejora concluyente con una sesión por memoria/modo; medir más
sobre la integración H26, no confundir microbenchmark con rapidez
global del escritorio. Tampoco hay datos de placa ARM real.

H26 independiente (rama `claude/hopeful-einstein-3v5g36`, CI #152
verde) comparte base H24; se preserva sin cambios. H27 coordina
integrar y probar ambos [issue #27](https://github.com/Dekeitt/nano-os/issues/27).
