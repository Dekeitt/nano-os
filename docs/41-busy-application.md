# Hito 39 — Una aplicación ocupada ya no congela el escritorio

Apartado «carga concurrente» del issue #50. ReleaseSmall, QEMU 8.2.2 TCG.

## El fallo

Al medir la latencia con otro proceso compitiendo, el escritorio dejó de responder. El
coordinador solo leía el teclado cuando **ningún** proceso estaba listo. Una aplicación que
no se bloquease nunca dejaba la entrada sin atender para siempre, aunque el reloj la
interrumpiese cada 100 ms. Las aplicaciones incluidas siempre se bloquean, así que no
ocurría en el uso normal.

## El cambio

- Si llega una interrupción de entrada mientras el compositor espera un evento, el proceso
  en marcha devuelve el turno. El vector solo lo anota; el evento se lee fuera de él.
- El coordinador lee la entrada aunque haya otros procesos listos.
- Un proceso que pide algo al kernel (mostrar un fotograma, leer un fichero) continúa
  cuando ya lo tiene. Antes perdía el turno en cada petición.
- Si el relevo directo entre dos procesos no es posible, el coordinador también sigue con
  quien acaba de recibir el mensaje. Lo detectó la suite Debug, donde nunca hay relevo.
- Como máximo hay 16 de estos turnos seguidos. Después corre otro proceso que esté listo:
  una entrada continua tampoco puede dejar a los demás sin CPU.

La política está en [`turns.zig`](../src/ipc/turns.zig), sin acceso al hardware y con
pruebas propias. La decisión, en el [ADR 0040](adr/0040-input-turns.md).

## Medidas

Escribir una letra en el editor mientras la calculadora gira sin parar, 20 teclas:

| | Mediana | Máximo |
|---|---:|---:|
| Antes | sin respuesta | sin respuesta |
| Leer la entrada con otros procesos listos | 79,0 ms | 79,7 ms |
| Versión final | **0,9 ms** | **1,3 ms** |
| Versión final, sin aplicación ocupada | 0,8 ms | 1,3 ms |

Sin carga, frente al hito 38 (100 teclas o 30 arranques alternados por versión):

| | Mediana, antes / ahora | P95, antes / ahora |
|---|---:|---:|
| Escribir una letra | 0,89 / 0,91 ms | 1,77 / 1,69 ms |
| Cambiar de ventana | 0,94 / 0,95 ms | 1,78 / 1,64 ms |
| Desplazar el texto una línea | 1,49 / 1,50 ms | 1,91 / 2,03 ms |
| Primer fotograma | 21,4 / 22,5 ms | 25,9 / 25,9 ms |

Son entre 0 y 2 % más de instrucciones. Con 9 arranques por versión, el primer fotograma
salía igual (20,5 / 20,8 ms). La RAM mínima no cambia: 212 KiB, y 196 KiB en la imagen
mínima.

## Pruebas

`tests/busy_smoke.py` arranca una imagen de prueba cuya calculadora deja de bloquearse con
F9. Exige que las teclas se respondan en menos de medio tick de mediana, que se guarde la
nota, que una ráfaga de 20 teclas no bloquee nada y que el cierre recupere toda la memoria.
Quitando cualquiera de las tres piezas del kernel, el test falla.

## Límites

- Si la tecla va **a la aplicación ocupada**, el compositor espera su respuesta y todo se
  detiene. Es el protocolo de petición y respuesta entre ellos, no el reparto de CPU; este
  cambio no lo resuelve.
- Los perfiles sin interrupción de entrada (`nano-apps.elf`) leen el teclado cada tick:
  hasta 100 ms con una aplicación ocupada.
- El tope de 16 se prueba en `turns.zig`, no con una entrada continua real.
