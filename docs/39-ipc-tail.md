# Hito 37 — La cola de latencia de IPC a 64 bytes era del banco de pruebas

Apartado P0 de IPC del issue #50. Base: `99cd534`. ReleaseSmall, QEMU 8.2.2 TCG.

## El P95 de 277 µs no era del kernel

La campaña medía once lotes de cuatro idas y vueltas. En la última, el otro proceso
contestaba, terminaba su bucle y pasaba a imprimir su mensaje final y a cerrarse
**mientras el cronómetro seguía en marcha**. Solo afecta a 64 bytes porque es la última
serie.

- En los 16 arranques medidos, el peor lote de 64 bytes fue siempre el último.
- Con el reloj determinista ese lote cuesta 117 µs y los otros diez, 52.

Las tres campañas (`instrument_kernel`, `ipc_diagnostic`, `ipc_phase`) hacen ahora una
vuelta de cierre que no se mide. Mismo kernel, 160 lotes por fila:

| 64 bytes | p50 | p95 | p99 | Máximo |
|---|---:|---:|---:|---:|
| Banco anterior | 23,76 µs | 350,78 µs | 471,34 µs | 1.317,12 µs |
| Banco corregido | 23,69 µs | **31,41 µs** | 40,69 µs | 51,51 µs |

**No es una mejora del kernel.** Los P95 de 64 bytes publicados antes no son válidos ni
comparables con los nuevos.

## Lo que sí cambia en el kernel

Por ida y vuelta, casi un tercio del coste era buscar páginas en una lista que se
recorría entera ([ADR 0038](adr/0038-distinct-pages-at-build.md)). Con reloj
determinista, µs por ida y vuelta en la campaña principal:

| | Antes | Ahora |
|---|---:|---:|
| 8 bytes | 41 | **37** |
| 64 bytes | 52 | **48** |
| Instrucciones buscando páginas, 64 bytes | 602 | 356 |

En tiempo real la diferencia no se distingue del ruido de TCG: la mediana queda entre
23,1 y 23,7 µs en ambos casos.

## Fase del temporizador

`ipc_phase` mide ahora 8, 16, 32 y 64 bytes, muestra a muestra. Ocho pares de arranques,
80 muestras por celda, mediana en µs:

| | 8 | 16 | 32 | 64 |
|---|---:|---:|---:|---:|
| Lejos del plazo, antes / ahora | 20,8 / 20,8 | 20,7 / 20,8 | 21,0 / 20,7 | 20,9 / 21,2 |
| Vence durante la medida, antes / ahora | 108 / 99 | 110 / 107 | 111 / 104 | 110 / 111 |

Cuando el plazo vence, la vuelta tarda cinco veces más. En 639 de 640 muestras el kernel
**todavía no había recibido la interrupción** al terminar: ese tiempo lo gasta el
emulador en entregarla. Con reloj determinista, la vuelta con interrupción dentro no
cuesta más que sin ella.

## Hipótesis descartada: volver de la IRQ sin pasar por el coordinador

Se había descartado porque empeoraba el máximo a 64 bytes, justo la muestra contaminada.
Repetido con el banco corregido, sigue sin aportar nada: cifras iguales con reloj
determinista (±0,2 µs) y ninguna IRQ rápida dentro de las 640 muestras. Las diferencias
de tiempo real aparecen también donde no hay interrupción. No se incorpora.

## Límites

- TCG, no hardware. Ninguna cifra es un peor caso garantizado.
- No se ha medido la latencia de IPC con otros procesos compitiendo; el perfil solo
  tiene dos. Que siga siendo correcto con cuatro lo comprueba la sesión de escritorio.
- [Muestras crudas](../benchmarks/results/ipc-phase-h37-local.json).
