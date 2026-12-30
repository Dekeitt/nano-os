//! NanoOS: arranque, PMM, MMU, heap, excepciones y reloj. Multitarea preventiva EL1 y prueba EL0.
const error_name = @import("error_name.zig");
const uart = @import("drivers/pl011.zig");
const cpu = @import("arch/aarch64/cpu.zig");
const exceptions = @import("arch/aarch64/exceptions.zig");
const gic = @import("drivers/gicv2.zig");
const physical = @import("memory/physical.zig");
const region = @import("memory/region.zig");
const virtual = @import("memory/virtual.zig");
const heap = @import("memory/kernel_heap.zig");
const bytes_probe = @import("memory/bytes_probe.zig");
const options = @import("boot_options");
const timer = @import("drivers/generic_timer.zig");
const scheduler = @import("scheduler/kernel.zig");
const sched_probe = @import("scheduler/probe.zig");
const user_probe = @import("user/probe.zig");
const process = @import("user/process.zig");
const ipc = @import("ipc/runtime.zig");
const storage = @import("fs/storage_runtime.zig");
const desktop = @import("graphics/desktop.zig");
const graphics = @import("graphics/runtime.zig");

var bss_probe: u64 = 0;

export fn kernel_main(exception_level: u64) callconv(.c) noreturn {
    uart.init();
    uart.setVerbose(true);
    uart.write("NanoOS 0.1 | AArch64 / Zig\n");

    // No ejecutar instrucciones propias de EL1 antes de comprobar el estado.
    if (exception_level != 1) bootError("expected EL1");
    const probe: *volatile u64 = &bss_probe;
    if (probe.* != 0) bootError("BSS not zero");
    probe.* = 0x4e41_4e4f;

    // Un único punto de fallo: un solo conjunto de errores que nombrar.
    start() catch |err| bootError(error_name.of(err));
    while (true) cpu.nano_wait_irq();
}

fn start() !void {
    const vbar = exceptions.install();
    if (vbar == 0 or vbar & 0x7ff != 0) return error.VbarAlignment;
    // Lo primero, saber si hay que contar el resto del arranque.
    var map: region.MemoryMap = undefined;
    try physical.read(&map);
    uart.setVerbose(map.log);
    uart.print("CPU: EL1; BSS: OK\nNANO_BOOT_OK\nVECTORS: VBAR=$\n", .{vbar});

    if (options.probes) {
        if (!exceptions.probe()) bootError("BRK/context/ERET probe");
        uart.write("NANO_EXCEPTION_OK\n");
        try bytes_probe.run();
    }

    try physical.init(&map);
    if (options.probes) try physical.probe();
    try virtual.init(options.probes);
    try heap.init();
    if (options.probes) try heap.probe();

    try scheduler.init();
    if (options.probes) try sched_probe.prepare();

    const frequency = timer.prepare() orelse bootError("invalid CNTFRQ");
    gic.init();
    if (options.shell or options.storage) gic.enableConsoleWake(uart.intid);
    uart.print("GICv2: timer INTID=%\nTIMER: frequency=% Hz, rate=% Hz\n", .{ gic.timer_intid, frequency, timer.tick_hz });

    timer.start();
    cpu.nano_enable_irq();
    if (options.probes) {
        while (!sched_probe.done()) cpu.nano_wait_irq();
        cpu.nano_mask_all();
        try sched_probe.finish();
        // Ejecutar EL0 solo tras retirar los trabajadores y con IRQ EL1 enmascaradas.
        try user_probe.run();
        try process.run();
        // Probar además que el reloj sigue interrumpiendo tras retirar los hilos y EL0.
        const after = timer.ticks();
        cpu.nano_enable_irq();
        while (timer.ticks() <= after) cpu.nano_wait_irq();
        // Solo el hilo principal puede emitir este marcador después de ERET.
        uart.print("TIMER: IRQ count=%\nNANO_TIMER_OK\n", .{timer.ticks()});
    } else if (options.storage) {
        try storage.run();
    } else if (options.desktop) {
        try desktop.run();
    } else if (options.graphics) {
        try graphics.run();
    } else if (options.ipc) {
        cpu.nano_mask_all();
        try ipc.run();
    } else if (options.shell) {
        cpu.nano_mask_all();
        try process.runInteractive();
        cpu.nano_enable_irq();
    } else {
        uart.write("NANO_IDLE_READY\n");
    }
}

fn bootError(message: []const u8) noreturn {
    cpu.nano_mask_all();
    uart.alert();
    uart.write("BOOT ERROR: ");
    uart.write(message);
    uart.write("\n");
    while (true) cpu.nano_wait_event();
}
