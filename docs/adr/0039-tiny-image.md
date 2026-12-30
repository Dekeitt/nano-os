# ADR 0039 — Una imagen mínima aparte, con franjas de 11 filas

Estado: **aceptado**. Medidas en el [hito 38](../40-boot-graphics-scheduler.md). Amplía el
[ADR 0033](0033-strip-rendering.md).

## Contexto

La franja donde se pinta la pantalla es el mayor gasto de RAM después del kernel: siete
páginas y media, más media para las órdenes. Acortarla ahorra memoria, pero obliga a
enviar más órdenes a la GPU.

## Decisión

- La imagen normal y la baja **conservan 24 filas**. Con 11, desplazar el texto tarda un
  50 % más.
- `nano-persistent-tiny.elf` (`zig build persistent-tiny-image`) usa 11 filas: cuatro
  páginas en vez de ocho. El resto del código es el mismo.
- 11 es el mayor número de filas que cabe, junto con las órdenes, en cuatro páginas.
- `zig build test` ejecuta su sesión completa con 208 KiB, tres páginas sobre su mínimo.

## Alternativas descartadas

- **4 filas**: ahorra otros 8 KiB, pero triplica el tiempo de desplazar el texto.
- **Repetir una misma fila física para los fondos lisos**, como DekeOS: necesita una
  entrada de 16 bytes por fila de pantalla, casi una página entera. En NanoOS, lo que
  cuesta es el texto, que no tiene filas repetidas.
