//! Autoprueba separada: trabajadores reales sometidos a preempción CNTP.
const cpu = @import("../arch/aarch64/cpu.zig");
const Frame = @import("../arch/aarch64/context.zig").Frame;
const ProbeFp = extern struct {
    fpcr: u64,
    fpsr: u64,
    q31: [2]u64 align(16),
};
comptime {
    if (@sizeOf(ProbeFp) != 32 or @offsetOf(ProbeFp, "q31") != 16)
        @compileError("ProbeFp no coincide con scheduler_probe.S");
}
extern fn nano_probe_fp_tail(*ProbeFp) callconv(.c) void;
const scheduler = @import("kernel.zig");
const physical = @import("../memory/physical.zig");
const uart = @import("../drivers/pl011.zig");

const Worker = extern struct {
    count: u64 = 0,
    failure: u64 = 0,
    seed: u64,
};
comptime {
    if (@sizeOf(Worker) != 24 or @offsetOf(Worker, "failure") != 8 or @offsetOf(Worker, "seed") != 16)
        @compileError("Worker no coincide con scheduler_probe.S");
}
extern fn nano_worker_probe(usize, usize) callconv(.c) void;
extern fn nano_worker_loop() void;
extern fn nano_worker_end() void;

var workers = [_]Worker{ .{ .seed = 1 }, .{ .seed = 2 } };
var last = [_]u64{ 0, 0 };
var quanta = [_]u64{ 0, 0 };
var observed: u64 = 0;
var initial_free: usize = 0;
var active: bool = false;

fn activeFlag() *volatile bool {
    return &active;
}

pub fn prepare() !void {
    initial_free = physical.allocator.free_pages;
    if (try scheduler.create(&nano_worker_probe, @intFromPtr(&workers[0]), 1) != 1) return error.BadThreadId;
    errdefer scheduler.reap(1) catch unreachable;
    if (try scheduler.create(&nano_worker_probe, @intFromPtr(&workers[1]), 2) != 2) return error.BadThreadId;
    errdefer scheduler.reap(2) catch unreachable;
    const a = scheduler.thread(1);
    const b = scheduler.thread(2);
    if (a.low % 4096 != 0 or b.low % 4096 != 0 or a.high - a.low != scheduler.stack_bytes or
        b.high - b.low != scheduler.stack_bytes or (a.low < b.high and a.high > b.low) or
        physical.allocator.free_pages + 2 * scheduler.stack_pages != initial_free)
        return error.BadStackAllocation;
    if (scheduler.create(&nano_worker_probe, @intFromPtr(&workers[0]), 1)) |_| {
        return error.ThreadLimitAccepted;
    } else |err| {
        if (err != error.NoThreadSlot) return err;
    }
    if (physical.allocator.free_pages + 2 * scheduler.stack_pages != initial_free) return error.StackLeak;
    uart.write("SCHED: stack_a=");
    uart.writeHex(a.low);
    uart.write(" stack_b=");
    uart.writeHex(b.low);
    uart.write(" allocated=");
    uart.writeDecimal(2 * scheduler.stack_pages);
    uart.write(" free=");
    uart.writeDecimal(physical.allocator.free_pages);
    uart.write("\n");
    activeFlag().* = true;
}

/// Tras EOI, antes de elegir siguiente. No I/O ni asignaciones.
/// Cada quantum de trabajador debe contener progreso y contexto propio.
pub fn observe(frame: *const Frame) !void {
    if (!activeFlag().*) return;
    const id = scheduler.current();
    if (id != observed % 3) return error.BadRoundRobinOrder;
    if (id != 0) {
        const index = id - 1;
        const w: *const volatile Worker = &workers[index];
        const seed = w.seed;
        const pattern = seed + 256;
        const stack = scheduler.thread(id);
        const sp = stack.high - 16;
        // Leer directamente los registros que valida este oráculo. El
        // cambio real del scheduler sigue guardando todo q4-q31.
        var live: ProbeFp = undefined;
        nano_probe_fp_tail(&live);
        if (w.failure != 0 or w.count <= last[index]) return error.WorkerNoProgress;
        if (@intFromPtr(frame) != sp - @sizeOf(Frame) or
            frame.elr < @intFromPtr(&nano_worker_loop) or frame.elr >= @intFromPtr(&nano_worker_end) or
            frame.spsr & 0x3cf != 0x345 or frame.gpr[0] != @intFromPtr(w) or
            frame.gpr[1] != seed or frame.gpr[9] != seed or frame.gpr[19] != seed or
            frame.gpr[20] != @intFromPtr(w) or frame.gpr[21] != sp or frame.gpr[28] != pattern or
            frame.gpr[26] != ~pattern or live.fpcr != seed << 22 or live.fpsr != seed or
            frame.simd[0] != pattern or frame.simd[1] != pattern or
            live.q31[0] != ~pattern or live.q31[1] != ~pattern)
            return error.WorkerContextCorrupted;
        const cells: *const volatile [2]u64 = @ptrFromInt(sp);
        if (cells[0] != pattern or cells[1] != ~pattern) return error.WorkerStackCorrupted;
        last[index] = w.count;
        quanta[index] += 1;
    }
    observed += 1;
}

pub fn done() bool {
    return scheduler.switches() >= 6;
}

/// Vuelve a boot, bloquea preempción y retira ambas pilas. El reloj se
/// reanuda en el llamador y continúa sin trabajadores.
pub fn finish() !void {
    if (!cpu.irqsMasked() or scheduler.current() != 0) return error.NotBootThread;
    const switches = scheduler.switches();
    if (switches < 6 or switches % 3 != 0 or observed != switches or
        quanta[0] != switches / 3 or quanta[1] != switches / 3 or
        scheduler.thread(1).slices != quanta[0] or scheduler.thread(2).slices != quanta[1])
        return error.IncompleteSchedule;
    activeFlag().* = false;
    try scheduler.reap(1);
    try scheduler.reap(2);
    if (physical.allocator.free_pages != initial_free) return error.StackLeak;
    uart.write("SCHED: switches=");
    uart.writeDecimal(switches);
    uart.write(" quanta_a=");
    uart.writeDecimal(quanta[0]);
    uart.write(" quanta_b=");
    uart.writeDecimal(quanta[1]);
    uart.write(" count_a=");
    uart.writeDecimal(last[0]);
    uart.write(" count_b=");
    uart.writeDecimal(last[1]);
    uart.write(" restored=");
    uart.writeDecimal(physical.allocator.free_pages);
    uart.write("\nNANO_SCHED_OK\n");
}
