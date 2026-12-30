# ADR 0039 — Las páginas repetidas se rechazan al construir la ventana

Estado: **aceptado**. Medidas en el [hito 38](../41-desktop-under-load.md).

## Contexto

Antes de copiar datos de un programa, el kernel busca la página en su lista. Recorría
siempre la lista entera para comprobar que no estuviera repetida: unas 600 instrucciones
por ida y vuelta de IPC, más que la copia de los datos.

## Decisión

- `Window.initProcess` comprueba una sola vez que no hay direcciones repetidas y rechaza
  el proceso si las hay. La lista no cambia después.
- `planInto` busca desde el final, donde están datos y pila, y termina al encontrarla.
- En Debug se sigue comprobando la lista completa en cada búsqueda.

No cambia ninguna otra validación: rango, permiso, dirección física y auditoría de tablas,
TLB y PMM siguen en cada copia.

## Consecuencias

Una corrupción posterior de la lista que duplicara una página ya no se detecta en
ReleaseSmall al copiar. El resultado seguiría siendo una página de la propia lista, y
`validatePage` la contrasta con las tablas reales antes de usarla por primera vez.
