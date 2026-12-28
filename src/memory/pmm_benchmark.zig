//! Microbenchmark aislado: solo metadatos sintéticos, jamás reservar/tocar RAM real.
const pmm = @import("pmm.zig");
const cpu = @import("../arch/aarch64/cpu.zig");
const uart = @import("../drivers/pl011.zig");

const base: u64 = 0x40000000;
const iterations: usize = 64;
const Shape = enum { early, cross, dense, fragmented, fail };
const Scenario = struct { shape: Shape, count: usize };
const scenarios = [_]Scenario{
    .{ .shape = .early, .count = 1 },
    .{ .shape = .early, .count = 2 },
    .{ .shape = .early, .count = 4 },
    .{ .shape = .early, .count = 75 },
    .{ .shape = .early, .count = 76 },
    .{ .shape = .cross, .count = 76 },
    .{ .shape = .dense, .count = 76 },
    .{ .shape = .fragmented, .count = 2 },
    .{ .shape = .fragmented, .count = 76 },
    .{ .shape = .fail, .count = 76 },
};

// Hash de ambos mapas, fuera de la zona medida. El diferencial nativo
// compara además cada palabra y contadores tras cada operación.
fn fingerprint(a: *const pmm.Allocator) u64 {
    var hash: u64 = 0xcbf29ce484222325;
    for (&a.used, &a.reserved) |used, reserved| {
        hash = (hash ^ used) *% 0x100000001b3;
        hash = (hash ^ reserved) *% 0x100000001b3;
    }
    return hash;
}

noinline fn runCase(pages: usize, scenario: Scenario, comptime by_word: bool, frequency: u64) !void {
    var a: pmm.Allocator = undefined;
    const prefix: usize = switch (scenario.shape) {
        .early => 0,
        .cross => 63,
        .dense => pages - 125,
        .fragmented, .fail => 0,
    };
    try a.init(&.{.{ .start = base, .size = pages * pmm.page_size }}, &.{
        .{ .start = base, .size = prefix * pmm.page_size },
    });
    if (scenario.shape == .fragmented or scenario.shape == .fail) {
        const stop = if (scenario.shape == .fail) pages else pages - 128;
        var index: usize = 0;
        while (index < stop) : (index += 2) {
            a.used[index / 64] |= @as(u64, 1) << @as(u6, @intCast(index % 64));
            a.free_pages -= 1;
        }
    }

    const expected: ?u64 = switch (scenario.shape) {
        .early, .cross, .dense => base + prefix * pmm.page_size,
        .fragmented => base + (pages - 129) * pmm.page_size,
        .fail => null,
    };
    const initial = a.free_pages;
    const hash = fingerprint(&a);

    // Dos pasadas: consultas exactas en una operación, luego cronómetro
    // con contadores eliminados en compilación. Sin setup/impresión medidos.
    var checks: pmm.RunChecks = .{};
    const counted = a.allocateRunWith(scenario.count, by_word, true, &checks);
    if (counted != expected) return error.RunPlacement;
    if (counted) |addr| try a.freeRunWith(addr, scenario.count, by_word, true, &checks);

    var alloc_ticks: u64 = 0;
    var free_ticks: u64 = 0;
    for (0..iterations) |_| {
        const t0 = cpu.nano_timer_counter();
        const addr = a.allocateRunWith(scenario.count, by_word, false, undefined);
        const t1 = cpu.nano_timer_counter();
        alloc_ticks += t1 -% t0;
        if (addr != expected) return error.RunPlacement;
        if (addr) |pa| {
            const t2 = cpu.nano_timer_counter();
            try a.freeRunWith(pa, scenario.count, by_word, false, undefined);
            free_ticks += cpu.nano_timer_counter() -% t2;
        }
    }
    if (a.free_pages != initial or a.hint != 0 or fingerprint(&a) != hash)
        return error.RunNotRestored;
    uart.write("PMM RUN: shape=");
    uart.write(@tagName(scenario.shape));
    uart.write(" count=");
    uart.writeDecimal(scenario.count);
    uart.write(" first=");
    uart.writeDecimal(if (expected) |addr| (addr - base) / pmm.page_size else pages);
    uart.write(" repetitions=");
    uart.writeDecimal(iterations);
    uart.write(" search=");
    uart.writeDecimal(checks.search);
    uart.write(" validate=");
    uart.writeDecimal(checks.validate);
    uart.write(" updates=");
    uart.writeDecimal(checks.updates);
    uart.write(" alloc_ticks=");
    uart.writeDecimal(alloc_ticks);
    uart.write(" free_ticks=");
    uart.writeDecimal(free_ticks);
    uart.write(" frequency=");
    uart.writeDecimal(frequency);
    uart.write("\n");
}

pub fn run(pages: usize, comptime by_word: bool) !void {
    if (pages < 2048 or pages > pmm.max_pages) return error.BenchmarkCapacity;
    const frequency = cpu.nano_timer_frequency();
    if (frequency == 0) return error.InvalidCounterFrequency;
    uart.write(if (by_word) "PMM RUN: backend=word\n" else "PMM RUN: backend=page\n");
    for (scenarios) |scenario| try runCase(pages, scenario, by_word, frequency);
    uart.write("NANO_PMM_RUN_BENCH_OK\n");
}
