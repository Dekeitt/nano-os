# NanoBench v1

Suite de regresión de NanoOS. Reutiliza los oráculos existentes de FAT16, entrada y GPU; no modifica el kernel. Los logs originales y JSON normalizado se conservan en Actions. Mediana, p95 y p99 (rango más próximo), máximo y muestras; percentiles con pocas muestras son descriptivos, no garantías de tiempo real.

## Ejecución

La CI existente ejecuta los benchmarks en QEMU TCG, Cortex-A53, un núcleo, Zig 0.15.2. El identificador de plataforma incluye la versión de QEMU y la CPU del host. El arranque incluye creación del proceso QEMU; los tiempos de invitado no son ciclos físicos. Las muestras FAT son promedios de lotes, no latencias individuales.

    python3 -m unittest discover -s benchmarks
    python3 benchmarks/nanobench.py --log bench.log --output report.json --platform 'identificador exacto' --commit "$(git rev-parse HEAD)"

Añadir --baseline report-anterior.json para comparar. Se rechazan plataformas distintas. Los aumentos de trabajo determinista fallan; los tiempos con mediana y p95 superiores en más de 25% generan aviso, no bloqueo (ruido de runners compartidos). Los presupuestos FAT 4/2 sectores con caché y 14/6 sin caché se comprueban siempre. No se actualizan automáticamente presupuestos.

## Comparativa externa

systems.json es el inventario de objetivos, no una tabla de resultados. El estado y la procedencia de los adaptadores se documentan allí y en results/. No se atribuyen mediciones a sistemas no ejecutados.

Grupo ARM64: bare metal, NanoOS, FreeRTOS, Zephyr y ThreadX; Cortex-A53, un núcleo, misma máquina y versión de emulador. Grupo x86: bare metal, BareMetal OS, KolibriOS, MenuetOS; misma CPU virtual y dispositivos cuando sea posible. No comparar tiempos absolutos entre arquitecturas. Fijar revisiones, hashes de imágenes y herramientas antes de ejecutar. MenuetOS: comprobar licencia y no redistribuir binarios sin autorización.

Próximos adaptadores: contador monotónico, copia de memoria con checksum, cambio de contexto, IPC ping-pong, IRQ, arranque hasta marcador equivalente. Separar llamadas privilegiadas de llamadas normales de RTOS. Guardar muestras crudas, unidades, frecuencia, configuración, revisión, checksum y método. Medir RAM mínima por arranque funcional y tamaño de imagen por separado. Consumo y latencia real requieren hardware físico.

## Referencia automática

CI busca el último informe disponible de un push exitoso anterior en main (hasta 30 ejecuciones). Comprueba identidad del commit y esquema. Si no existe, registra un arranque de referencia. Si cambia la plataforma, solo compara contadores deterministas; no compara tiempos. Los errores de descarga no se silencian. Las referencias caducan a los 90 días. Bash explícito activa pipefail para no ocultar fallos tras tee.

## Referencia bare metal ARM64 (experimental)

CI compila un ELF independiente con zig cc -O2, sin libc ni NanoOS. QEMU virt-8.2, Cortex-A53, TCG, 32 MiB, un núcleo. Once lotes de 100000 iteraciones de una recurrencia entera de 64 bits, primer lote calentamiento, checksum validado por Python. Se guardan ticks originales y microsegundos del contador arquitectónico, no ciclos de CPU. UART fuera del intervalo medido. El perfil no configura MMU ni scheduler. Pendiente ejecutar la misma carga en EL0 de NanoOS con configuración de caché equivalente; todavía no permite calcular sobrecarga del SO. El informe baremetal.json se conserva separado hasta validar el adaptador.

## EL0 compute experiment

Both executables now link the same work.S recurrence. CI builds an isolated source copy with EL0 physical counter access enabled (CNTKCTL_EL1.EL0PCTEN); normal production boot is untouched. The shell demo is replaced only with -Dcompute-benchmark=true. Reports remain separate: bare metal has MMU off and NanoOS has MMU/caches on and periodic IRQs. This is a compute comparison under different execution environments, not an isolated syscall overhead measurement. No ratio is claimed before validation.

## Informe comparativo ARM64

compute_compare.py valida identidad, checksum, frecuencia y diez muestras positivas por sistema; recalcula tiempos desde ticks crudos y genera mediana, p95, p99, máximo y cocientes de tiempo y throughput. Un cociente de tiempo NanoOS/bare >1 indica mayor tiempo en NanoOS. No equivale a coste aislado del kernel. CI conserva compute-comparison.json. No se aplica todavía un umbral de regresión temporal a este experimento.

## CI independiente de cómputo

nanobench-compute.yml ejecuta las dos referencias en un mismo runner y conserva nanobench-compute durante 90 días. Se ejecuta en push, PR y manualmente; no espera a los perfiles gráficos. La CI principal conserva los benchmarks históricos y su referencia automática. Ambos ejecutables usan opciones explícitas idénticas de máquina QEMU, sin red ni reinicio. Esto no iguala MMU/caché ni interrupciones.

## Zephyr experimental

Adaptador para v4.1.0, board qemu_cortex_a53, mismo work.S, contador físico y checksum. El workflow independiente se activa manualmente o en PR con cambios relevantes; no bloquea cada push hasta validar toolchain, arranque y consola. Conserva manifest congelado y muestras. El tag de Zephyr está seleccionado pero las dependencias Python y paquetes apt todavía no están fijados por hash. No comparar cifras de runners distintos como si fueran un A/B; integrar en el mismo runner tras validar. No hay resultados confirmados aún.

## Campaña de arranques alternos

Diez pares de arranques independientes, cinco AB y cinco BA, diez muestras medidas por arranque (100 por sistema, más diez calentamientos por sistema). Se conservan todos los ticks y ratios por par, mediana de ratios, distribución agregada y metadatos de CPU/QEMU. Las muestras dentro de un arranque no son independientes. No se descartan outliers ni se equiparan todavía MMU/caché/IRQ. La campaña falla si cualquier ejecución es incompleta.

## Referencia bare metal con MMU (v11, experimental)

Se conserva el ELF original. El nuevo ELF configura EL1, MAIR=0xff00, TCR=0xb5993519, M/C/I/WXN, UART Device-nGnRnE y RAM Normal WB/WA inner-shareable, con bloques de 2 MiB RO/X y RW/NX. El informe verifica los registros reales SCTLR, MAIR, TCR, DAIF y CurrentEL antes de aceptar muestras. El bare metal mantiene IRQ enmascaradas; NanoOS usa EL0 y timer activo, con páginas de usuario de 4 KiB. No se afirma equivalencia de IRQ, tablas, privilegios ni caché física (TCG).

compute_matrix.py ejecuta las seis permutaciones de tres perfiles dos veces, 12 arranques y 120 muestras medidas por perfil (más 12 calentamientos), en el mismo runner. Conserva cada ronda, contadores y ratios respecto a bare-metal MMU; la mediana es sobre ratios de medianas por arranque, no sobre muestras individuales. El formato admite también campañas de dos perfiles (incluido Zephyr una vez validado). Sin umbral temporal de bloqueo por ruido de CI.

## Zephyr v12: perfil nativo y procedencia (pendiente de validación)

La ejecución [52191979030](https://github.com/Dekeitt/nano-os/actions/runs/52191979030) falló al congelar el manifiesto por un módulo opcional inactivo (canopennode). Ahora se conservan el manifiesto resuelto, revisiones Git reales de los proyectos clonados (null si ausente), dependencias Python y configuración Kconfig. La placa v4.1.0 usa GICv3 y 128 MiB según su board.cmake y DTS: el runner lo declara explícitamente, en modo no seguro, sin icount. NanoOS/bare siguen usando GICv2 y 32 MiB. No interpretar comparaciones cruzadas como coste aislado ni clasificar ambas máquinas como idénticas. Las líneas finales de consola se emiten al fallar, sin introducirlas en el JSON válido.

## Latencia de llamadas al sistema (v14, validada en TCG)

El mismo demo EL0, después del marcador NB DONE de cómputo, ejecuta lotes de 1000 llamadas reales a info(0): versión ABI, write(stdout, NULL, 0) y un ID desconocido (ENOSYS). Comprueba el retorno de cada llamada. No añade una syscall artificial ni altera el dispatcher. Veinte arranques independientes (cinco en las campañas anteriores a ADR 0027 rev. 2), 10 lotes medidos por ruta y arranque, un calentamiento; 200 000 llamadas medidas por ruta. Conserva ticks, frecuencia y distribución de promedios en ns/llamada. Incluye wrapper SVC, validación, bucle y posibles interrupciones; p95/p99 son de medias de lotes, no latencias individuales. No comparar con una función RTOS que no cruza privilegios. El workflow de cómputo conserva syscall-campaign.json; no se aplica aún umbral temporal automático.

Primera campaña validada: [CI 52250713887](https://github.com/Dekeitt/nano-os/actions/runs/52250713887), nueve pruebas host y todos los pasos de cómputo/syscall superados. Medianas y enlaces a los datos en `results/README.md`.

## v15–v18: kernel latency, RAM and idle (experimental)

The dedicated nanobench-kernel.yml workflow runs on every push. It builds unmodified normal/IPC profiles and an isolated git archive instrumented by instrument_kernel.py. The latter does not alter production source or release artifacts.
- **v15:** actual EL1 IRQ switches after saving x0/x1, before the remaining saves, through dispatch/selection and SIMD/status restore, before final GPR restore/ERET. 30 switches per boot, five boots, exclude first three each; validates original worker integrity and all boot probes. Includes probe checks, excludes initial/final vector instructions and instrumentation storage, not full hardware context-switch latency.
- **v16:** real IPC round trip between private EL0 processes, payloads 8 and 64 bytes, sequence/check each byte in request/reply, four round trips per batch, 11 batches (one warmup), five independent boots. Existing IPC smoke also verifies exit, faults, cleanup, permissions and no leaks. Includes copy/validation, switching address spaces and blocking; p95 is of batch means.
- **v17:** ELF bytes and PT_LOAD, PMM accounting, 2/4/6/8/16/32 MiB production boot sweep, two attempts per profile per size; normal and IPC. Report lowest *tested* size passing twice; failures include diagnostics and do not establish an absolute minimum. No graphics or physical board claim. Known 8 MiB normal and 32 MiB normal/IPC must pass.
- **v18:** five normal idle boots, wait after validated marker and measure aggregate QEMU process CPU time over 2 seconds via Linux procfs. This is host CPU duty (one host-core equivalent), not guest cycles, watts or battery impact.

Baseline is the previous successful main artifact of this workflow. Deterministic minimum tested RAM and reserved-page increases fail; timings/size growth warn under the existing >25% median and p95 policy only on matching platforms. Raw serial transcripts, guest ticks and per-trial status are retained.

Zephyr retry: runs 52250446736 and 52250713975 failed during revision reporting because West may name its self project `manifest`. Revision reporting now identifies the checkout by resolved path and validates its HEAD; install only base build dependencies. Build/boot remains unverified.

## v13 FreeRTOS adapter (validated in TCG)

Fetch upstream FreeRTOS-Kernel V11.1.0 at the exact commit dbf70559b27d39c1fdb68dfb9a32140b6a6777a0, use its GCC ARM_AARCH64 port in GUEST/EL1 mode with original minimal QEMU virt board glue. GICv2, 32 MiB, 10 Hz physical timer, static tasks, no MMU/caches and no user isolation (EL1t), unlike NanoOS EL0. Guest must observe at least two timer ticks while a second task runs before the shared work.S workload; parser checks evidence and checksum. The three-profile same-runner matrix retains 120 samples each if it passes. Experimental upstream GUEST path and toolchain must be validated; no comparison before successful execution.

## Compute and syscall regression trends

The compute workflow now selects a previous successful main artifact using the same baseline mechanism. A trend report recalculates metrics from raw ticks and retains per-independent-boot medians and paired ratios (24 compute rounds, 20 syscall boots; the counts are part of the platform string, so campaigns of different size are never compared); it checks balanced orders, workload identity, host, commit, count and frequency. Both median and p95 must worsen by >25% to warn; different platforms skip timing comparisons, missing metrics fail. No reference on main means bootstrap, not a passed historical comparison.

FreeRTOS initial build 52253057713 failed on the V11.1.0 static timer-memory callback requiring configTIMER_TASK_STACK_DEPTH despite disabled software timers; define the depth and retain configUSE_TIMERS=0. Pending rerun.

FreeRTOS validated in run 52253397825 (all 12 rounds and scheduler proof); trend report bootstrap validated in run 52253397864. Zephyr revision reporting succeeded but linking failed in 52252364321 with GCC Linux libgcc LSE constructor (__getauxval). Select minimal libc and compile with -mno-outline-atomics; if standalone boot passes, the workflow now builds both references for a balanced same-runner matrix (native profiles still differ in GIC/RAM).

## x86_64 and RTOS extensions

See systems.json for verified versus experimental integrations. NanoBench builds pinned FreeRTOS, ThreadX, Zephyr and BareMetal OS adapters in separate workflows. x86_64 reference and BareMetal OS share byte-identical compute code and measurement harness; icount and wall TCG clocks are separate from ARM64. KolibriOS (32-bit) and MenuetOS remain unverified; never infer rankings across ISAs.

## IPC diagnostic

nanobench-ipc-ab.yml measures individual validated RTTs (8/64 B) on alternating control/candidate boots, preserving full validation in both variants. Timer ticks straddle the measurement to flag possible timer crossings; wall-clock host jitter still applies. The control/candidate variants are reconstructed only in ephemeral source archives; after the first successful experiment the production receive path uses the candidate and the control restores the original validation.

## Workload revisions

A metric keeps its name while its workload can change. `REVISIONS` in nanobench.py records what each one measures now, and kernel reports carry it as `revision` per metric; a report without it counts as r1. Different revisions are never compared: the baseline check prints `SKIP`, a frozen policy rejects the report or the calibration, and the dashboard shows separate series. Bump the revision when the benchmark changes, never when the kernel does.

`ipc/roundtrip-64` is r2 since 30-12-2026: the peer also blocks after the last batch. In r1 one sample in ten included its serial output, exit and reaping, so its P95 is not a property of the kernel. Reports published by H36 before this field existed already measured r2 but count as r1: they are left out rather than mixed.

## Where a desktop save goes

`save_tail.py --kernel zig-out/bin/nano-persistent.elf --output save.json` splits each save, on the unmodified image, into disk reads, writes, FLUSH, interrupt delivery, guest work and repaint, using QEMU's own timestamps. It repeats it with the image in tmpfs, a loaded host and a 100 IOPS disk. Timing runs must be the only work on the host.

## Historical dashboard

Run `python3 benchmarks/history.py --output history` for offline index.html and history.json from the archived verified campaigns. Add `--live --repo Dekeitt/nano-os --branch main` with authenticated gh for the latest successful compute/kernel reports and CI statuses (three available reports per workflow by default). Reports are grouped by exact platform, system, metric and unit. The history workflow publishes an artifact on every push and can be dispatched after comparisons finish; after integration into main it also runs after completed main compute/kernel workflows. Expired artifacts are identified, not imputed. No GitHub Pages publication is assumed.

## IA-32, Menuet64, RTOS latency, KVM and frozen policies

- IA-32 reference and KolibriOS: verified same-runner two-clock workload, [run 52309652780](https://github.com/Dekeitt/nano-os/actions/runs/52309652780); see x86_32 and results archive. x86 is not directly compared with AArch64.
- Menuet64: original application/collector validated, no proprietary OS image fetched or redistributed; locally licensed installation and guest measurements remain pending. See menuet64/README.md.
- RTOS latency: six permutations, same runner; FreeRTOS, ThreadX and Zephyr, semaphore ping-pong and 10-Hz timer service-to-high-priority thread; raw samples, p95/p99/max and absolute 100-ms period error. The measurement starts in board IRQ service or Zephyr timer callback, not vector arrival. GIC/RAM/MMU differ; observed TCG maxima are not WCET.
- IPC: send-direct A/B candidate only in disposable archives. No change in production send path. Failed copies must scrub unpublished slots; FIFO, capacity and user-memory validation retained. Separate result from receive-validation A/B.
- Physical ARM64: dedicated manual GitHub Actions workflow on main, runner labels self-hosted/Linux/ARM64/nanobench-kvm; set repository variable NANOBENCH_HARDWARE_ID to a stable nonsecret hardware/config identifier. Preinstall Zig 0.15.2, Python 3, QEMU with KVM and virt-8.2/GICv2 support; runner account needs /dev/kvm access. No fallback to TCG or package installation. Use an isolated, trusted runner (restrict who may change main and dispatch). KVM uses a physical CPU but virtual devices; direct board boot requires a board-specific BSP and serial access. No physical run is claimed until artifacts exist.
- Frozen policy calibration: see policies/README.md. Exact system+platform matching, 8 training commits + 2 held out, no retry duplicates, no automatic approval. Existing 25% combined provisional timing warning remains active until reviewed calibration; new policies record separate median/p95/p99/max. No approved empirical policy is asserted.

RTOS v2: the first v1 campaign (52310920513) compiled but FreeRTOS raised a runtime assertion; the implicit shell masked the error after tee. The failure artifact contains only a partial marker, not measurements. v2 uses explicit bash pipefail, complete assertion diagnostics, early FreeRTOS/ThreadX smoke and separate idle/CPU-saturation profiles, with a verified low-priority worker. No v1 latency numbers should be used.

IPC direct-send test run 52311958147 passed Zig mailbox tests and validated guest runs. Control/candidate p95 56.528/52.592 us (8 B), 64.752/62.352 us (64 B); median paired time ratios 1.004556 and 1.004982. Keep candidate isolated pending repeated tail evidence.

Early v2 smoke diagnosed the FreeRTOS assertion precisely against the pinned upstream port.c:415 (DAIF.I must be set at Tick_Handler entry). The adapter now explicitly restores CPU IRQ masking after the FromISR semaphore API and before Tick_Handler; all upstream assertions remain enabled. The RTOS measurements are still pending until a complete successful run.

### Follow-up: repeat IPC, historical replay and upstream availability

- IRQ fast-return repeat [52354860226](https://github.com/Dekeitt/nano-os/actions/runs/52354860226): 24 independently validated boots / 960 measured RTTs. Near-timer median paired ratios 0.907041 (8 B), 0.809162 (64 B); p95 ratios 0.958370/0.907336. Far-timer median ratios 1.047133/1.051731, and the 64 B near maximum increased from 4453.936 to 7000 us. **Do not promote** this candidate to production on the basis of these results. Raw maxima retained.
- Replay [52354860277](https://github.com/Dekeitt/nano-os/actions/runs/52354860277) correctly rejected inconsistent provenance: syscall campaign had labelled the archived guest with the current harness HEAD. Pass the explicitly verified guest revision through the syscall CLI; normal runs still default to the checked-out HEAD. No policy approved.
- IA-32 [52354860220](https://github.com/Dekeitt/nano-os/actions/runs/52354860220): bare reference passed; the exact formerly validated Kolibri nightly returned HTTP 404. Acquisition now emits structured status and optionally reads repository variable `KOLIBRI_IMAGE_MIRROR` (authorized HTTPS mirror of the exact original image, verified against the unchanged SHA-256). A missing or mismatched image fails the comparison; independent bare results survive. No silently changed OS version, no OS image uploaded.
- IA-32 acquisition fixed: upstream compresses older builds in place, so the pinned image moved from `.img` to `.img.zst`. Both official names are tried and the unchanged SHA-256 is checked on the decompressed bytes. Same OS version, no policy change; `KOLIBRI_IMAGE_MIRROR` remains as a last resort.


## Invitados históricos (experimental)

[Campaña separada](historical/README.md) con NanoOS, Research UNIX V6, MS-DOS multitarea beta, CTSS y un adaptador local para Multics. Cargas de cálculo/memoria con checksum y tiempos de consola; no comparar cifras entre arquitecturas ni con las series de regresión existentes. Los estados de invitado quedan pendientes hasta comprobar los artifacts del workflow `nanobench-historical.yml`.


## Servicios y objetivos adicionales

[Suite extendida](extended/README.md): 27 métricas POSIX, 12 observaciones fairness, perfiles NanoOS/xv6, Linux mínimo y FreeBSD ARM64, FreeDOS, y cargas/adaptadores locales para MINIX, QNX, CP/M, AmigaOS y Oberon. Se conservan relojes y semánticas separados. No se declaran invitados verificados antes de Actions. Los perfiles de scheduler/IPC y referencia bare metal anteriores se mantienen.
