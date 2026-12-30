//! Vectores EL1h y EL0t de prueba; otros son fatales.
const error_name = @import("../../error_name.zig");
const cpu = @import("cpu.zig");
const options = @import("boot_options");
const uart = @import("../../drivers/pl011.zig");
const gic = @import("../../drivers/gicv2.zig");
const gpu_irq = @import("../../drivers/virtio_irq.zig").gpu;
const block_irq = @import("../../drivers/block_irq.zig");
const timer = @import("../../drivers/generic_timer.zig");

const Frame = @import("context.zig").Frame;
const scheduler = @import("../../scheduler/kernel.zig");
const sched_probe = @import("../../scheduler/probe.zig");
const user_probe = @import("../../user/probe.zig");
const process = @import("../../user/process.zig");
const storage = @import("../../fs/storage_runtime.zig");
const input_events = @import("../../graphics/input_events.zig");
const suite = @import("../../graphics/apps_runtime.zig");
const desktop = @import("../../graphics/desktop.zig");
const ipc = @import("../../ipc/runtime.zig");

const sync_el1h = 4;
const irq_el1h = 5;
const brk_ec = 0x3c;
const brk_imm = 0x4e41;
// 0: fuera de prueba, 1: espera el BRK exacto, 2: manejador confirmó BRK.
var probe_state: u8 = 0;

fn probeState() *volatile u8 {
    return &probe_state;
}

pub fn install() u64 {
    return cpu.nano_install_vectors();
}

pub fn probe() bool {
    probeState().* = 1;
    const registers_ok = cpu.nano_exception_probe() == 1;
    const returned = probeState().* == 2;
    probeState().* = 0;
    return registers_ok and returned;
}

// La recuperación solo está armada durante una llamada a nano_protected_write.
var fault_state: u8 = 0;
var fault_target: u64 = 0;

pub fn probeProtectedWrite(target: u64, value: u64) bool {
    const state: *volatile u8 = &fault_state;
    const address: *volatile u64 = &fault_target;
    address.* = target;
    state.* = 1;
    cpu.nano_protected_write(target, value);
    const recovered = state.* == 2;
    state.* = 0;
    address.* = 0;
    return recovered;
}

fn diagnostic(frame: *const Frame) void {
    uart.write("slot=");
    uart.writeDecimal(frame.slot);
    uart.write(" ESR=");
    uart.writeHex(frame.esr);
    uart.write(" ELR=");
    uart.writeHex(frame.elr);
    uart.write(" FAR=");
    uart.writeHex(frame.far);
    uart.write(" SPSR=");
    uart.writeHex(frame.spsr);
    uart.write("\n");
}

fn fatal(frame: *const Frame, reason: []const u8) noreturn {
    cpu.nano_mask_all();
    uart.alert();
    uart.write("FATAL EXCEPTION: ");
    uart.write(reason);
    uart.write("\n");
    diagnostic(frame);
    while (true) cpu.nano_wait_event();
}

/// La consola solo despierta WFI con la fuente ya enmascarada al salir. Un GIC
/// que aún no haya muestreado la bajada de nivel puede entregar una IRQ tardía:
/// basta con cerrarla.
fn consoleWake(id: u32, token: u32) bool {
    if (!(options.shell or options.storage) or id != uart.intid) return false;
    gic.end(token);
    return true;
}

/// Llamada desde ensamblador con IRQ enmascaradas; no permitir reentrada.
export fn nano_handle_exception(frame: *Frame) callconv(.c) *Frame {
    return dispatch(frame) catch |err| fatal(frame, error_name.of(err));
}

inline fn dispatch(frame: *Frame) !*Frame {
    switch (frame.slot) {
        sync_el1h => {
            const ec = (frame.esr >> 26) & 0x3f;
            const imm = frame.esr & 0xffff;
            if (options.probes and probeState().* == 1 and ec == brk_ec and imm == brk_imm and
                frame.elr == @intFromPtr(&cpu.nano_test_brk))
            {
                uart.write("EXC: BRK ");
                diagnostic(frame);
                probeState().* = 2;
                // Solo esta instrucción BRK identificada explícitamente se omite.
                frame.elr += 4;
                return frame;
            }
            const state: *volatile u8 = &fault_state;
            const target: *volatile u64 = &fault_target;
            // EC=0x25 (Data Abort EL1), DFSC=0x0f (permiso L3), WnR=1,
            // FnV=0, S1PTW=0, IL=1, FAR y PC exactos.
            if (options.probes and state.* == 1 and ec == 0x25 and frame.esr & 0x3f == 0x0f and
                frame.esr & (1 << 6) != 0 and frame.esr & ((1 << 10) | (1 << 7)) == 0 and
                frame.esr & (1 << 25) != 0 and frame.spsr & 0xf == 5 and
                frame.far == target.* and frame.elr == @intFromPtr(&cpu.nano_test_store))
            {
                uart.write("EXC: DATA_ABORT ");
                diagnostic(frame);
                state.* = 2;
                frame.elr += 4;
                return frame;
            }
            fatal(frame, "sincrona EL1 no recuperable");
        },
        8 => {
            if (options.probes or options.shell or options.ipc or options.desktop or options.storage) {
                if (options.storage and storage.isActive()) {
                    try storage.onSync(frame);
                } else if (options.apps and suite.isActive()) {
                    try suite.onSync(frame);
                } else if (options.desktop and desktop.isActive()) {
                    try desktop.onSync(frame);
                } else if (options.ipc and ipc.isActive()) {
                    try ipc.onSync(frame);
                } else if ((options.probes or options.shell) and process.isActive()) {
                    try process.onSync(frame);
                } else if (options.probes) {
                    try user_probe.onSync(frame);
                } else fatal(frame, "EL0 sin proceso");
                return frame;
            }
            fatal(frame, "sincrona EL0 fuera de autoprueba");
        },
        9 => {
            if (options.probes or options.shell or options.ipc or options.desktop or options.storage) {
                const token = gic.acknowledge();
                const id = gic.interruptId(token);
                if (gic.isSpecial(id)) return frame;
                if (consoleWake(id, token)) return frame;
                if ((options.block_irq and block_irq.onInterrupt(id)) or (options.gpu_irq and gpu_irq.onInterrupt(id))) {
                    gic.end(token);
                    return frame;
                }
                if (options.input_irq and input_events.onInterrupt(id)) {
                    gic.end(token);
                    if (options.apps and suite.isActive()) suite.onInput(frame);
                    return frame;
                }
                if (id == gic.timer_intid and timer.onInterrupt()) {
                    gic.end(token);
                    if (options.storage and storage.isActive()) {
                        try storage.onIrq(frame);
                    } else if (options.apps and suite.isActive()) {
                        try suite.onIrq(frame);
                    } else if (options.desktop and desktop.isActive()) {
                        try desktop.onIrq(frame);
                    } else if (options.ipc and ipc.isActive()) {
                        try ipc.onIrq(frame);
                    } else if ((options.probes or options.shell) and process.isActive()) {
                        try process.onIrq(frame);
                    } else if (options.probes) {
                        try user_probe.onIrq(frame);
                    } else fatal(frame, "IRQ EL0 sin proceso");
                    return frame;
                }
                gic.end(token);
            }
            fatal(frame, "IRQ EL0 no reconocida");
        },
        irq_el1h => {
            const token = gic.acknowledge();
            const id = gic.interruptId(token);
            if (gic.isSpecial(id)) return frame;
            if (consoleWake(id, token)) return frame;
            if ((options.block_irq and block_irq.onInterrupt(id)) or (options.gpu_irq and gpu_irq.onInterrupt(id))) {
                gic.end(token);
                return frame;
            }
            if (options.input_irq and input_events.onInterrupt(id)) {
                gic.end(token);
                return frame;
            }
            const io_deadline = if (options.block_irq or options.gpu_irq) timer.ioDeadlineArmed() else false;
            if (id == gic.timer_intid and timer.onInterrupt()) {
                gic.end(token);
                if (io_deadline) return frame; // plazo de I/O, no quantum del scheduler

                if (options.probes) try sched_probe.observe(frame);
                return scheduler.onTick(frame);
            }
            // Un ID válido requiere EOI incluso si vamos a detenernos por error.
            gic.end(token);
            uart.write("IRQ inesperada INTID=");
            uart.writeDecimal(id);
            uart.write("\n");
            fatal(frame, "IRQ no reconocida o temporizador sin ISTATUS");
        },
        else => fatal(frame, "vector no soportado"),
    }
}
