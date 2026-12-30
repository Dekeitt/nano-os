# ADR 0041 — La entrada interrumpe el turno, con un tope de favores

Estado: **aceptado**. Medidas en el [hito 38](../41-desktop-under-load.md).

## Contexto

El coordinador del escritorio repartía turnos en círculo y leía el teclado solo si no
quedaba nadie listo. Un proceso que no se bloquease nunca dejaba la entrada sin atender.

## Decisión

- La interrupción de entrada quita la CPU al proceso en marcha si el compositor espera.
- Entrada nueva, servicios terminados y mensajes recién entregados pasan delante del turno circular.
- Tras 16 pases seguidos (`max_favors`) corre otro proceso listo. Los pases no mueven el turno circular:
  un grupo que se despierta entre sí no puede quedarse con él.
- Fuera de esos casos sigue el turno circular con cuota de un tick.

## Alternativas descartadas

- **Mirar la entrada solo en cada tick**: arregla el bloqueo, pero cada tecla espera
  79 ms (medido en la rama de origen).
- **Prioridad fija para el compositor**: más simple, pero una entrada continua dejaría sin
  CPU a las aplicaciones.
- **Acortar el tick**: más interrupciones siempre, para un caso poco frecuente.

## Consecuencias

- El ABI no cambia, ni las validaciones ni el aislamiento.
- El reparto entre aplicaciones sigue siendo de 100 ms por turno.
