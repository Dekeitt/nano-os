# NanoBench: campaña de sistemas históricos (experimental)

Esta campaña no es el panel `history.py` de versiones de NanoOS. Ejecuta invitados
históricos en emuladores privados y guarda evidencia separada por arquitectura.
No cambia el kernel, ABI, hardware objetivo ni los umbrales de NanoBench.

## Qué se intenta ejecutar

| Invitado | Plataforma | Prueba automatizada inicial |
|---|---|---|
| NanoOS (checkout exacto) | QEMU virt-8.2, Cortex-A53, 32 MiB, TCG | arranque a shell, carga común EL0, vuelta a shell; seis boots |
| Research UNIX V6 | Open SIMH PDP-11 U18, 4 RK05 + scratch RK05 | arranque/login, programa de C compilado en V6, seis ejecuciones en un boot |
| Microsoft Multitasking MS-DOS Beta 1.00 | QEMU PC 486, 16 MiB, floppy | versión por INT 21h, mismo algoritmo en COM, seis boots |
| CTSS reconstruido | s709 IBM 7094; contenedor local | login SYSDEV y seis `listf` comprobados |
| Multics MR12.8 | DPS8M, terminal local preparada | adaptador experimental `list`; CI informa **unavailable** sin instancia |

MS-DOS es la beta multitarea basada en fuentes de DOS 2 que Microsoft conserva
en `v4.0-ozzie`, **no** MS-DOS 4 retail, 6.22 ni FreeDOS. No se etiqueta el
resultado como éstos. CTSS y Multics no ejecutan todavía el cálculo común.

## Carga de trabajo común v1

- CPU: estado inicial 1, 100 × 10.000 iteraciones de
  `x = (x*13+17)&1023`; resultado esperado 449. Intermedios caben en 16 bits.
- Memoria: 127 rondas, escribir 256 valores de 16 bits (512 B equivalentes);
  luego recorrerlos calculando `s=(s*3+celda)&1023`, inicialmente 1. Esperado 385.
- En NanoOS los accesos son volátiles; en V6 se usa su compilador C original y
  en DOS se implementa en ensamblador. La semántica matemática es común, no
  la secuencia de instrucciones, caché ni optimización.
- Se exige cada marcador en orden y cada checksum exacto, no se acepta un eco.
  Se conservan los datos en bruto, mediana, p95, p99 y máximo observado.
  Primera muestra de operación como calentamiento; no se descarta ningún outlier.
- Tiempos entre marcadores observados por el host: incluyen captura de consola,
  buffering y emulación. Pueden resolverse en una misma lectura; no son tiempo
  de CPU invitada. El arranque y comando completo se miden por separado.
  No hay garantía temporal ni inferencia estadística con seis muestras.

Cada trabajo de Actions puede correr en un host diferente. **No construir un
ranking de velocidad entre arquitecturas, ni dividir tiempos de emuladores
distintos.** Los comandos de directorio no equivalen a IPC, syscall o latencia
del scheduler. Las operaciones sin adaptador no se rellenan con cero. El host
C se usa únicamente como oráculo, nunca como resultado de un SO histórico.

## Reproducción

Workflow independiente **NanoBench historical guests**. Se activa al cambiar
su código y manualmente después de fusionarlo. Los cinco trabajos se ejecutan
independientemente: un fallo no cancela los otros. Cada artifact contiene
transcripción y reporte, nunca las imágenes externas. Si hay un error de
preparación antes del colector, la tarea de CI falla sin inventar informe.
`status=measured` solo se produce cuando se han validado todas las rondas;
`status=failed` implica una ejecución incompleta; `unavailable` no es éxito
de un invitado. Si un puerto de Multics preparado permite login, emplear una
instancia propia, no un sitio público. El adaptador necesita validación real
del prompt y salida del directorio.

    python3 -m unittest discover -s benchmarks -p test_historical_campaign.py
    python3 benchmarks/historical/campaign.py multics --port 6180 \
      --revision "$(git rev-parse HEAD)" --source 'DPS8M/guest exactos y hashes' \
      --output report.json

El colector requiere pexpect únicamente para la ejecución de invitados
(`python3-pexpect` en Ubuntu); los tests de protocolos son opcionales en la
CI general sin pexpect. `--rounds` acepta 2–50 (por defecto 6).
Para reproducir NanoOS, usar el build aislado del workflow: no se habilita
el contador privilegiado ni se parchea el núcleo.

Fuentes:
- UNIX V6: https://simh.trailing-edge.com/software.html (educativo; respetar
  licencia Caldera del kit). https://simh.trailing-edge.com/pdf/simh_swre.pdf
  documenta los cuatro discos y el arranque. Se registra SHA-256 del zip y de
  cada disco; el ZIP se verifica por SHA-256 fijado y Open SIMH por commit
  `87eb7d5e96f9ce0ee6ac183e20160e5c486b0712`. La raíz de la imagen contiene
  bloques libres duplicados según `icheck`; se monta un RK05 recién formateado
  en `/tmp` exclusivamente sobre copias desechables.
- DOS: https://github.com/microsoft/MS-DOS/tree/2d04cacc5322951f187bb17e017c12920ac8ebe2/v4.0-ozzie
  (MIT); la imagen original está fijada por SHA Git y se trabaja sobre copia.
- CTSS: https://github.com/rupertl/eliza-ctss/tree/3af426b7da48224a55af682d0de1562c1af666ea
  (reconstrucción s709, no silicio de 1963); Docker publica únicamente localhost.
- Multics: https://www.multicians.org/simulator.html. Preparación de MR12.8
  pendiente; no se descargan imágenes de origen incierto ni se usa un servidor
  compartido. Confirmar configuración, licencia y digest antes de medir.

## Siguientes pruebas prioritarias

1. **Latencia del servicio**: syscall que solo devuelve información del sistema,
   y abrir/cerrar un archivo en el mismo medio; diferenciar API de modo usuario
   vs supervisor. Medir también una operación con datos de 64 B.
2. **Integridad de fichero**: crear, escribir 512 B/4 KiB, releer y validar;
   medir por separado RAM y disco persistente, y separar FLUSH de caché.
3. **Carga concurrente**: entrega de mensaje/pipe, despertar y vuelta a CPU,
   latencia máxima bajo carga, fairness entre usuarios cuando exista. MS-DOS
   clásico no ofrece multitarea preventiva general: N/A.
4. **Escalado y memoria**: 1/2/4/8 procesos, RAM mínima hasta una tarea funcional,
   tamaño de imagen arrancable y carga de trabajo por byte de RAM.
5. **Calibración**: contador/ciclos virtuales o instrucciones del invitado por
   operación, misma ISA cuando sea posible, andamio bare metal sin SO, tiempo
   medido en el invitado y reloj de host como medida secundaria.
6. **FreeBSD** en campaña moderna separada: QEMU ARM64 con misma CPU,
   memoria suficiente, 1 vCPU, misma carga, perfiles mínimos y completos;
   usar KVM/hardware después. No comparar directamente su instalación con el
   escritorio low de NanoOS sin indicar diferencias de funcionalidad.

## UNIX V7

Tiene su propio recolector, [`unix7.py`](unix7.py): compila `unix7.c` con el compilador
de 1979 y cuenta instrucciones exactas entre dos paradas del simulador. Necesita
`unix_v7_rl.dsk`, de https://simh.trailing-edge.com/kits/uv7swre.zip (licencia Caldera).
Resultados en la [suite extendida](../extended/README.md).

## Verificación local del 29-12-2026

NanoOS y UNIX V6 completaron seis ejecuciones reales de la carga v2 con
los tres checksums correctos. FreeDOS 1.4 completó la misma carga (ver campaña
ampliada). MS-DOS multitarea beta mostró su banner 4.00 en SeaBIOS pero no
alcanzó el programa COM, y CTSS se quedaba mudo tras la contraseña; los dos
están resueltos (sección siguiente). Multics necesita una instancia preparada:
permanece invocable con `workflow_dispatch` e `include_unvalidated=true`; los
fallos no se convierten en éxitos. Las
pruebas existentes del kernel y RTOS no se alteran. [Evidencia local](../verification/2026-12-29-local.json).


## Por qué se agotaba la espera en MS-DOS y CTSS (30-12-2026)

Los dos fallos se repetían siempre igual en CI (trabajos 163094820726 y 163094821076) y
ninguno era lentitud: alargar el plazo no servía.

**MS-DOS multitarea.** Su `IBMBIO.COM` no usa la BIOS para el disquete: habla con el
controlador por su cuenta. La traza de QEMU muestra dos desacuerdos, y al acabar la espera
DOS escribe `Internal Error 4560`:

1. Reinicia el controlador y no envía `SENSE INTERRUPT`. QEMU mantiene la IRQ 6 activa, el
   recalibrado no produce otro flanco y el invitado espera una interrupción que no llega.
2. Pide 250 kb/s y QEMU solo sirve un disco de 360 KB a 300 kb/s: `READ DATA` termina al
   instante con ST1=01h.

[`dos_floppy.py`](dos_floppy.py) cambia 22 bytes del controlador en la copia desechable, y
solo si encuentra los originales. Con una sola de las dos correcciones sigue fallando; con
ambas, seis arranques de seis completan CPU, MEM y FILE. El informe lo declara en
`guest_changes`. No se ha comprobado cómo se comporta un controlador físico.

**CTSS.** El simulador s709 descarta, sin avisar, las teclas que llegan mientras entrega a
CTSS el fin de una salida, unos 100 ms después de cada mensaje. Llegaban `logn` o `istf`, y
la contraseña enviada de golpe se perdía en 8 de 9 arranques. El adaptador espera ahora un
segundo de silencio y teclea con 20 ms entre teclas; el reloj de `listf` empieza en el
retorno de carro, así que esa pausa no se cuenta. Además, el patrón del aviso `R` no
admitía el `\r` con que CTSS empieza cada línea. En local, 9 arranques de 9 completaron el
inicio de sesión y cuatro `listf`.
