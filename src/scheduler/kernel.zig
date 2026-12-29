//! Scheduler EL1 uniprocesador. El contexto vive en la pila de cada hilo.
//! Crear y liberar solo con IRQ enmascaradas; IRQ no reserva ni libera memoria.
const std = @import("std");
const policy = @import("table.zig");
const Frame = @import("../arch/aarch64/context.zig").Frame;
const cpu = @import("../arch/aarch64/cpu.zig");
const fp = @import("../arch/aarch64/fp.zig");
const options = @import("boot_options");
const physical = @import("../memory/physical.zig");
const virtual = @import("../memory/virtual.zig");
const pmm = @import("../memory/pmm.zig");
const uart = @import("../drivers/pl011.zig");

pub const stack_pages = 2;
pub const stack_bytes = stack_pages * pmm.page_size;
const canary: u64 = 0x4e41_4e4f_5354_414b;
const initial_spsr: u64 = 0x345; // EL1h, D/A/F masked; IRQ enabled.
extern var __stack_bottom: u8;
extern var __stack_top: u8;

comptime {
    if (policy.frame_bytes != @sizeOf(Frame)) @compileError("scheduler frame size mismatch");
}

var table: policy.Table = .{};
/// Solo la imagen de autopruebas crea hilos EL1. El único hilo de las demás no
/// cambia nunca de contexto y no necesita guardar q4-q31.
const threads = options.probes;
var saved_fp: if (threads) [policy.capacity]fp.State else void = undefined;

pub fn init() !void {
    if (!cpu.irqsMasked()) return error.IrqMustBeMasked;
    table = try policy.Table.init(@intFromPtr(&__stack_bottom), @intFromPtr(&__stack_top));
    uart.write("SCHED: slots=");
    uart.writeDecimal(policy.capacity);
    uart.write(" stack_pages=");
    uart.writeDecimal(stack_pages);
    uart.write(" frame=");
    uart.writeDecimal(@sizeOf(Frame));
    uart.write("\nNANO_SCHED_READY\n");
}

pub const Entry = *const fn (usize, usize) callconv(.c) void;

/// Solo desde boot con IRQ enmascaradas. El hilo puede ejecutarse al primer tick.
pub fn create(entry: Entry, arg0: usize, arg1: usize) !usize {
    if (!threads) @compileError("esta imagen no reserva contexto SIMD por hilo");
    if (!cpu.irqsMasked()) return error.IrqMustBeMasked;
    if (table.current != 0) return error.NotBootThread;
    if (!table.hasSlot()) return error.NoThreadSlot;
    const base = physical.allocator.allocateRun(stack_pages) orelse return error.OutOfMemory;
    errdefer physical.allocator.freeRun(base, stack_pages) catch unreachable;
    for (0..stack_pages) |i| {
        if (!virtual.isWritableIdentityFrame(base + i * pmm.page_size)) return error.InvalidStackMapping;
    }
    const low: usize = @intCast(base);
    const high = low + stack_bytes;
    const sentinels: *volatile [2]u64 = @ptrFromInt(low);
    sentinels.* = .{ canary, ~canary };
    const address = high - @sizeOf(Frame);
    const frame: *Frame = @ptrFromInt(address);
    frame.* = std.mem.zeroes(Frame);
    frame.gpr[0] = arg0;
    frame.gpr[1] = arg1;
    frame.gpr[30] = @intFromPtr(&threadReturned);
    frame.elr = @intFromPtr(entry);
    frame.spsr = initial_spsr;
    const id = try table.add(low, high, address);
    saved_fp[id] = .{};
    return id;
}

// Aún no hay exit ni reaper autónomo. Retornar de entry es error explícito.
fn threadReturned() callconv(.c) noreturn {
    cpu.nano_mask_all();
    uart.alert();
    uart.write("BOOT ERROR: kernel thread returned\n");
    while (true) cpu.nano_wait_event();
}

fn checkCanary(id: usize) !void {
    if (id == 0) return; // la pila de boot es estática; se comprueban sus limites
    const item = table.threads[id];
    const sentinels: *const volatile [2]u64 = @ptrFromInt(item.low);
    if (sentinels[0] != canary or sentinels[1] != ~canary) return error.StackCanary;
}

/// Invocado después de rearmar CNTP y EOI. Zig vuelve sobre la pila de origen;
/// vectors.S cambia SP solo cuando ya no queda frame de llamada Zig vivo.
pub fn onTick(frame: *Frame) !*Frame {
    const address = @intFromPtr(frame);
    const selected = try table.next(address);
    try checkCanary(table.current);
    if (frame.spsr & 0x8f != 5) return error.InvalidCurrentStatus;
    if (selected != table.current) {
        try checkCanary(selected);
        const destination: *const Frame = @ptrFromInt(table.threads[selected].frame);
        if (destination.spsr & 0x8f != 5 or destination.elr % 4 != 0)
            return error.InvalidNextStatus;
        if (threads) {
            fp.nano_fp_switch(&saved_fp[table.current], &saved_fp[selected]);
        }
    }
    return @ptrFromInt(table.commit(address, selected));
}

pub fn current() usize {
    const value: *const volatile usize = &table.current;
    return value.*;
}

pub fn switches() u64 {
    const value: *const volatile u64 = &table.switches;
    return value.*;
}

pub fn thread(id: usize) policy.Thread {
    return table.threads[id];
}

/// Detiene y recupera un hilo listo, desde boot, con IRQ enmascaradas.
/// No se reutiliza ninguna pila mientras es SP activo.
pub fn reap(id: usize) !void {
    if (!cpu.irqsMasked()) return error.IrqMustBeMasked;
    if (id == 0 or id >= policy.capacity or table.current != 0 or table.threads[id].state != .ready)
        return error.InvalidRemoval;
    try checkCanary(id);
    const old = table.threads[id];
    try physical.allocator.freeRun(old.low, stack_pages);
    _ = try table.remove(id);
}
