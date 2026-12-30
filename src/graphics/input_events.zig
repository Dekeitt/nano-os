//! Entrada VirtIO: perfiles históricos por sondeo, persistente con IRQ A/B.
const options = @import("boot_options");
const timer = @import("../drivers/generic_timer.zig");
const gic = @import("../drivers/gicv2.zig");
const physical = @import("../memory/physical.zig");
const uart = @import("../drivers/pl011.zig");
const cpu = @import("../arch/aarch64/cpu.zig");
const input = @import("../drivers/virtio_input.zig");
fn legacyWait(keyboard: *input.Input, mouse: *input.Input, prefer_mouse: *bool) !u64 {
    // IRQ solo del reloj; never spin while idle. Keyboard SYN no altera el ratón.
    cpu.nano_enable_irq();
    defer cpu.nano_mask_all();
    while (true) {
        for (0..2) |i| {
            const is_mouse = if (i == 0) prefer_mouse.* else !prefer_mouse.*;
            const device = if (is_mouse) mouse else keyboard;
            if (try device.poll()) |event| {
                prefer_mouse.* = !is_mouse;
                if ((is_mouse and (event.kind == 0 or event.kind == 2 or (event.kind == 1 and event.code == 272))) or
                    (!is_mouse and event.kind == 1 and event.code < 256))
                    return (@as(u64, event.kind) << 48) | (@as(u64, event.code) << 32) | @as(u32, @bitCast(event.value));
            }
        }
        cpu.nano_wait_irq();
    }
}

const Port = struct { base: usize = 0, id: u32 = 0 };
var ports: [2]Port = .{ .{}, .{} };
const IrqData = struct { count: u64 = 0, empty: u64 = 0, last: u64 = 0 };
var irq_data: [2]IrqData = .{ .{}, .{} };
var polls: u64 = 0;
var waits: u64 = 0;
var timer_only: u64 = 0;
var delivered: u64 = 0;
var last_event: u64 = 0;
var last_counter: u64 = 0;
var idle_seq: if (options.idle_benchmark) u64 else void = if (options.idle_benchmark) 0 else {};
fn irqData(i: usize) *volatile IrqData {
    return &irq_data[i];
}
fn totalIrq() u64 {
    return irqData(0).count + irqData(1).count;
}

/// IRQ enmascaradas; dispositivos ya configurados, todavía no hay EL0 activo.
pub fn start(keyboard: *input.Input, mouse: *input.Input) !void {
    if (!cpu.irqsMasked()) return error.InputIrqState;
    if (options.idle_benchmark) uart.write(if (options.idle_tickless) "IDLE: tickless=1\n" else "IDLE: tickless=0\n");
    if (options.input_irq) {
        errdefer stop();
        for ([_]*input.Input{ keyboard, mouse }, 0..) |dev, i| {
            const route = physical.virtio_routes[(dev.base - 0x0a000000) / 0x200];
            if (route.id == 0) return error.InputDtbRoute;
            ports[i] = .{ .base = dev.base, .id = route.id };
            try gic.enableVirtio(route.id, route.edge);
        }
        uart.print("INPUT: irq keyboard=% mouse=%\n", .{ ports[0].id, ports[1].id });
    } else uart.write("INPUT: poll\n");
}

/// Desarmar fuentes antes de reset y devolución de páginas DMA.
pub fn stop() void {
    if (options.input_irq) for (&ports) |*port| {
        if (port.id != 0) {
            gic.disableVirtio(port.id);
            _ = input.ack(port.base);
            port.* = .{};
        }
    };
}

/// Desde vector EL1 o EL0, únicamente ACK de dispositivo y contadores.
/// No copiar eventos ni ejecutar compositor, UART, scheduler o asignador.
pub fn onInterrupt(id: u32) bool {
    for (&ports, 0..) |*port, i| {
        if (port.id != id or id == 0) continue;
        const d = irqData(i);
        if (options.input_benchmark) d.last = cpu.nano_timer_counter();
        const status = input.ack(port.base);
        d.count += 1;
        if (status == 0) d.empty += 1;
        return true;
    }
    return false;
}

fn record(event: input.Event, is_mouse: bool) void {
    delivered += 1;
    if (options.input_benchmark) {
        last_event = delivered;
        last_counter = cpu.nano_timer_counter();
        uart.print("INPUT EVENT seq=% kind=% code=% value=$ counter=% irq=% irq_counter=%\n", .{
            last_event, event.kind, event.code, @as(u32,@bitCast(event.value)), last_counter, irqData(@intFromBool(is_mouse)).count, irqData(@intFromBool(is_mouse)).last,
        });
    }
}

/// Se llama inmediatamente después de GPU present; reloj del invitado.
pub fn presented() void {
    if (last_event == 0) return; // escena inicial, no causada por entrada
    const elapsed = cpu.nano_timer_counter() -% last_counter;
    uart.print("INPUT PRESENT seq=% ticks=%\n", .{ last_event, elapsed });
    last_event = 0;
}

pub fn report() void {
    uart.print("INPUT: summary keyboard_irq=% mouse_irq=% empty_irq=% polls=% waits=% timer_only=% events=%\n", .{
        irqData(0).count, irqData(1).count, irqData(0).empty + irqData(1).empty, polls, waits, timer_only, delivered,
    });
}

pub fn waitEvent(keyboard: *input.Input, mouse: *input.Input, prefer_mouse: *bool) !u64 {
    if (!options.apps_disk) return legacyWait(keyboard,mouse,prefer_mouse);
    if (!cpu.irqsMasked()) return error.InputWaitState;
    while (true) {
        // Consumir también SYN de teclado y otros eventos descartados antes
        // de dormir; nunca perder la oportunidad de consumir una cola llena.
        var progress = false;
        for (0..2) |i| {
            const is_mouse = if (i == 0) prefer_mouse.* else !prefer_mouse.*;
            const device = if (is_mouse) mouse else keyboard;
            polls += 1;
            if (try device.poll()) |event| {
                progress = true;
                prefer_mouse.* = !is_mouse;
                if ((is_mouse and (event.kind == 0 or event.kind == 2 or (event.kind == 1 and event.code == 272))) or
                    (!is_mouse and event.kind == 1 and event.code < 256)) {
                    record(event,is_mouse);
                    return (@as(u64,event.kind) << 48) | (@as(u64,event.code) << 32) | @as(u32,@bitCast(event.value));
                }
                break; // volver a empezar con prioridad alternada
            }
        }
        if (progress) continue;
        const before_irq = totalIrq();
        if (options.idle_tickless) timer.suspendIdle();
        const before_waits = waits;
        const before_timer = timer.ticks();
        if (options.idle_benchmark) {
            idle_seq += 1;
            idleMark("WAIT", before_waits, before_timer);
        }
        while (true) {
            const before_tick = timer.ticks();
            waits += 1;
            // DAIF.I=1 desde la última lectura de used.idx: una IRQ pendiente
            // puede despertar WFI, pero no puede ser atendida antes de WFI.
            cpu.nano_dsb();
            cpu.nano_wait_irq();
            cpu.nano_enable_irq(); // entregar la IRQ pendiente antes de volver a comprobar
            cpu.nano_mask_all();
            if (!options.input_irq or totalIrq() != before_irq) break;
            if (timer.ticks() != before_tick) timer_only += 1;
            // En A, no sondear ambas colas solo por ese tick.
        }
        if (options.idle_benchmark) idleMark("WAKE", before_waits, before_timer);
        if (options.idle_tickless) timer.resumeIdle();
    }
}

fn idleMark(label: []const u8, before_waits: u64, before_timer: u64) void {
    const now = cpu.nano_timer_counter();
    uart.write("IDLE "); uart.write(label);
    uart.print(" seq=% counter=% clock=% irq=% waits=% total_input=% ctl=%\n", .{
        idle_seq, now, timer.clockAt(now), timer.ticks()-before_timer, waits-before_waits, totalIrq(), cpu.nano_timer_control() & 1,
    });
}
