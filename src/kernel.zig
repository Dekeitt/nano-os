//! NanoOS: arranque, PMM, MMU, heap, excepciones y reloj. Multitarea preventiva EL1 y prueba EL0.
const uart = @import("drivers/pl011.zig");
const cpu = @import("arch/aarch64/cpu.zig");
const exceptions = @import("arch/aarch64/exceptions.zig");
const gic = @import("drivers/gicv2.zig");
const physical = @import("memory/physical.zig");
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
    uart.write("NanoOS 0.1 | AArch64 / Zig\n");

    // No ejecutar instrucciones propias de EL1 antes de comprobar el estado.
    if (exception_level != 1) bootError("expected EL1");
    const probe: *volatile u64 = &bss_probe;
    if (probe.* != 0) bootError("BSS not zero");
    probe.* = 0x4e41_4e4f;

    uart.write("CPU: EL1; BSS: OK\n");
    uart.write("NANO_BOOT_OK\n");

    const vbar = exceptions.install();
    if (vbar == 0 or vbar & 0x7ff != 0) bootError("VBAR alignment");
    uart.write("VECTORS: VBAR=");
    uart.writeHex(vbar);
    uart.write("\n");

    if (options.probes) {
        if (!exceptions.probe()) bootError("BRK/context/ERET probe");
        uart.write("NANO_EXCEPTION_OK\n");
        bytes_probe.run() catch |err| bootError(@errorName(err));
    }

    physical.init() catch |err| bootError(@errorName(err));
    if (options.pmm_benchmark) @import("memory/pmm_benchmark.zig").run(physical.allocator.total_pages, options.pmm_run_words) catch |err| bootError(@errorName(err));
    if (options.probes) physical.probe() catch |err| bootError(@errorName(err));
    virtual.init(options.probes) catch |err| bootError(@errorName(err));
    heap.init() catch |err| bootError(@errorName(err));
    if (options.probes) heap.probe() catch |err| bootError(@errorName(err));

    scheduler.init() catch |err| bootError(@errorName(err));
    if (options.probes) sched_probe.prepare() catch |err| bootError(@errorName(err));

    const frequency = timer.prepare() orelse bootError("invalid CNTFRQ");
    gic.init();
    if (options.shell or options.storage) gic.enableConsoleWake(uart.intid);
    uart.write("GICv2: timer INTID=");
    uart.writeDecimal(gic.timer_intid);
    uart.write("\nTIMER: frequency=");
    uart.writeDecimal(frequency);
    uart.write(" Hz, rate=");
    uart.writeDecimal(timer.tick_hz);
    uart.write(" Hz\n");

    timer.start();
    cpu.nano_enable_irq();
    if (options.probes) {
        while (!sched_probe.done()) cpu.nano_wait_irq();
        cpu.nano_mask_all();
        sched_probe.finish() catch |err| bootError(@errorName(err));
        // Ejecutar EL0 solo tras retirar los trabajadores y con IRQ EL1 enmascaradas.
        user_probe.run() catch |err| bootError(@errorName(err));
        process.run() catch |err| bootError(@errorName(err));
        // Probar además que el reloj sigue interrumpiendo tras retirar los hilos y EL0.
        const after = timer.ticks();
        cpu.nano_enable_irq();
        while (timer.ticks() <= after) cpu.nano_wait_irq();
        // Solo el hilo principal puede emitir este marcador después de ERET.
        uart.write("TIMER: IRQ count=");
        uart.writeDecimal(timer.ticks());
        uart.write("\nNANO_TIMER_OK\n");
    } else if (options.storage) {
        storage.run() catch |err| bootError(@errorName(err));
    } else if (options.desktop) {
        desktop.run() catch |err| bootError(@errorName(err));
    } else if (options.graphics) {
        graphics.run() catch |err| bootError(@errorName(err));
    } else if (options.ipc) {
        cpu.nano_mask_all();
        ipc.run() catch |err| bootError(@errorName(err));
    } else if (options.shell) {
        cpu.nano_mask_all();
        process.runInteractive() catch |err| bootError(@errorName(err));
        cpu.nano_enable_irq();
    } else {
        uart.write("NANO_IDLE_READY\n");
    }
    while (true) cpu.nano_wait_irq();
}

fn bootError(message: []const u8) noreturn {
    cpu.nano_mask_all();
    uart.write("BOOT ERROR: ");
    uart.write(message);
    uart.write("\n");
    while (true) cpu.nano_wait_event();
}
