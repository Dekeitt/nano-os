# Hito 36 — Guardar con menos peticiones al disco

Apartado P0 de persistencia del issue #50. Decisiones en el
[ADR 0037](adr/0037-dma-page-sharing.md). Base: `99cd534`. ReleaseSmall, QEMU 8.2.2 TCG.

Hipótesis previa: parte de las diez peticiones de un guardado corto y de las diecisiete
de uno largo relee tablas ya presentes en la página DMA o escribe sectores contiguos de
uno en uno. Quitarlas no debe cambiar el formato, los FLUSH ni el orden de publicación.

## Adónde iban las peticiones

| Petición | Nota corta, antes | Ahora | 3,7 KB, antes | Ahora |
|---|---:|---:|---:|---:|
| Leer FAT para buscar sitio, enlazar y liberar | 3 | 0 | 3 | 0 |
| Leer el directorio | 1 | 0 | 1 | 0 |
| Escribir datos | 1 | 1 | 8 | 2 |
| Escribir FAT, enlazar (dos copias) | 2 | 2 | 2 | 2 |
| Escribir el directorio | 1 | 1 | 1 | 1 |
| Escribir FAT, liberar (dos copias) | 2 | 2 | 2 | 2 |
| **Total** | **10** | **6** | **17** | **7** |
| FLUSH | 2 | 2 | 2 | 2 |

El primer guardado tras arrancar lee además una FAT y un directorio.

## Tiempo

Desde la tecla hasta el último FLUSH. 100 guardados por versión en diez rondas
alternadas; `main` se mide dos veces para conocer el ruido.

| | `main` | `main`, repetida | Ahora |
|---|---:|---:|---:|
| Corta, p50 | 3,170 ms | 3,183 ms | **2,617 ms** |
| Corta, p95 | 4,990 ms | 5,396 ms | 5,184 ms |
| Corta, máximo | 6,136 ms | 7,617 ms | 5,627 ms |
| Corta, instrucciones | 47.452 | 47.438 | **44.238** |
| 3,7 KB, p50 | 4,336 ms | 4,274 ms | **3,220 ms** |
| 3,7 KB, p95 | 6,765 ms | 5,690 ms | 6,082 ms |
| 3,7 KB, máximo | 8,830 ms | 6,435 ms | 7,081 ms |
| 3,7 KB, instrucciones | 69.731 | 69.683 | **62.457** |

La mediana baja un 17 % y un 25 %. **El P95 no mejora de forma demostrable**: cambia
menos que entre dos medidas de la misma imagen, y lo domina el anfitrión.

## Tamaño

La RAM mínima no cambia (212 KiB en ambas versiones) y la imagen no gana páginas. El código nuevo no cabía en
la página que quedaba: se recuperaron unos 2 KB fusionando las copias de
`Gpu.submit` que el compilador generaba por cada tipo de orden.

## Verificación

- 143 pruebas nativas anteriores y seis nuevas. Las de corte recorren cada FLUSH y los
  subconjuntos de escrituras posteriores, **sector a sector** aunque salgan agrupados.
- Un fallo en cada petición, clústeres defectuosos, disco lleno, solo lectura, volumen
  cambiado antes de volver a montar y 300 guardados al azar.
- El disco simulado machaca los sectores que nadie declara conservar.
- Dieciséis errores introducidos a propósito en el código de disco: la primera pasada
  dejó escapar siete. Con las pruebas nuevas se detectan todos.
- `persistent_smoke` exige el número exacto de escrituras: siete para la nota de
  3,7 KB, donde antes exigía trece.
- 159/159 pasos en Small y en Debug.

## Límites

Solo QEMU con TCG. No se ha probado un corte de corriente real ni hardware físico.
