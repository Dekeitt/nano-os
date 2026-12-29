# ADR-001: AArch64, Zig y plataforma QEMU

- Fecha: 2026-12-26
- Estado: aceptada como punto de partida
- Contexto: el objetivo es un sistema ligero, rápido y sencillo, inspirado por el aprendizaje de Nand2Tetris y KolibriOS, con la elección explícita del usuario de ARM y Zig.

## Decisión

1. Usar ARMv8-A en modo AArch64; no ARM de 32 bits.
2. Compilar Zig 0.15.2 a `aarch64-freestanding-none`. No depender de libc ni de Linux.
3. Usar ensamblador AArch64 para entrada, vectores, transiciones de privilegio y contexto cuando sea necesario.
4. Empezar sobre QEMU `virt-8.2`, CPU Cortex-A53, 1 CPU, 32 MiB. Se elige GICv2 para la primera implementación.
5. Arranque ELF directo mediante QEMU, sin Limine ni UEFI todavía. Es una simplificación didáctica del primer hito, no una decisión para hardware final.
6. Mantener el núcleo monolítico mínimo, modular, y futuro escritorio en EL0.
7. Licencia MIT; repositorio inicialmente privado, para evitar publicar trabajo todavía experimental por defecto. Público desde el 29-12-2026 por decisión del propietario.

## Alternativas

- ARMv7: reduce algunos tamaños de puntero, pero introduce una arquitectura y hardware distintos. AArch64 permite un diseño más actual y un camino a placas ARMv8.
- UEFI o bootloader propio: útiles en hardware real, aumentan el alcance inicial.
- Emulador de una SBC concreta: complicaría drivers y arranque antes de tener el núcleo básico.
- Ensamblador puro: control fino, pero mayor coste de mantenimiento y pruebas. Zig ofrece control de compilación cruzada, punteros MMIO, sin runtime de SO obligatorio, y construcción reproducible.

## Consecuencias

No se presume compatibilidad con teléfonos, Apple Silicon o Raspberry Pi. Si se selecciona una placa física, debe documentarse en una ADR independiente. La máquina virt no representa la totalidad del hardware ARM. La primera versión no ejecuta aún aplicaciones independientes.
