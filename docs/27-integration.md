# H27 — Integración de H25 y H26

Estado: candidato, pendiente de CI conjunta.

## Objetivo y procedencia

Integrar sin pérdida de historial las dos ramas que partieron de H24
(`009533335af9dbd3db922e3537cc941f1ba1214d`):
H25 V2 (`81b2244afa7c77d77606ecc30766d64381d5f5f6`,
[CI #161](https://github.com/Dekeitt/nano-os/actions/runs/52363351775))
y H26, ya en main (`fe0f3cf75b775afaf42efd1ab6dc8310e65fd709`,
[CI #152](https://github.com/Dekeitt/nano-os/actions/runs/52356916262)).
Los resultados aislados no prueban una mejora acumulada.

Se conserva H25 V2: primero encontrar, luego reservar/liberar por
máscaras transaccionales sin índices auxiliares. Se conserva H26:
mem.S alineado, ELF compactos, consola por IRQ/WFI, prueba de preempción
opcional, optimizaciones de gráficos y de SVC. Sin cambio de ABI ni
nuevos campos del PMM. En Small, mem.S habilitado implica por defecto
desactivar el scrub manual por palabras; con mem.S desactivado se
conserva el defecto previo de H24. Se mantiene la numeración de ADR de
main: H25 pasa de 0026 a 0027; integración, 0028.

## Auditoría estática de las copias protegidas

`src/syscall/kernel.zig`: ambas direcciones exigen IRQ enmascaradas,
generan un plan acotado y validan todas las hojas antes de tocar datos.
Cada hoja comprueba descriptor y permiso, traducción hardware PAR,
estado físico y alias identidad. La escritura valida incluso el tramo
pedido cuando EOF acorta la copia; memcpy solo copia los bytes reales.
`mem.S` alinea el destino y emplea SIMD únicamente cuando ambos
extremos lo permiten; usa pares u64 cuando corresponda y bytes en
desalineación mutua. La cola no accede fuera del intervalo. No se
eliminan comprobaciones de aislamiento para ganar velocidad.
Esta es una revisión de código, no una prueba formal ni un análisis
de seguridad exhaustivo; se mantienen las pruebas previas.

## Matriz de verificación

- Suite Zig Debug y ReleaseSmall, unitarias Python, arranques y
  regresiones H17–H26 (humo de 8 MiB incluido).
- PMM por página vs por palabra: 8/32/64 MiB Small, 32/64 MiB Debug.
  Dos repeticiones instrumentadas y cuatro normales por variante,
  alternando orden. 60 sesiones previstas, 540 capturas.
  `mem-asm=true`, sin scrub manual por defecto en ambos lados.
- TCG: tres pares alternados perfil persistente Small con símbolos,
  `-Dmem-asm=true -Dboot-scrub-words=false`; solo cambia
  `-Dpmm-run-words`. Sin instrumentación PMM. Permite distinguir
  latencia global de reducción de consultas en el microbenchmark.
  Los símbolos del perfil no representan el tamaño de distribución.
- Se conserva el factorial histórico H24 con `-Dmem-asm=false`
  y el A/B H26 de primitivas. No comparar cifras de ejecuciones
  separadas como si fueran una misma pareja controlada.
- Evaluar huella ELF/PT_LOAD/páginas, estado FAT16 y capturas exactas,
  fallos/atomicidad/first-fit y tiempos; conservar main si hay una
  regresión relevante o CI falla. TCG no equivale a placa ARM física.

Resultados: pendientes de CI conjunta. No se atribuye todavía mejora
global a H25.
