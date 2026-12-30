//! Rutas IRQ independientes de Block y GPU, con el mismo protocolo MMIO.
//! Estado estático sin punteros a objetos en la pila ni acceso a DMA en IRQ.
const cpu = @import("../arch/aarch64/cpu.zig");
const gic = @import("gicv2.zig");
const physical = @import("../memory/physical.zig");
const uart = @import("pl011.zig");

pub const block = Endpoint("BLOCK");
pub const gpu = Endpoint("GPU");

fn Endpoint(comptime label: []const u8) type {
    return struct {
        const Route = struct { base: usize = 0, id: u32 = 0 };
        var route: Route = .{};
        const Data = struct { count: u64 = 0, used: u64 = 0, config: u64 = 0, empty: u64 = 0 };
        var data: Data = .{};
        fn stats() *volatile Data { return &data; }
        fn mmio(base: usize, offset: usize) *volatile u32 { return @ptrFromInt(base + offset); }

        pub fn start(base: usize) !void {
            if (!cpu.irqsMasked() or route.id != 0 or base < 0x0a000000 or base >= 0x0a004000 or base % 0x200 != 0)
                return error.VirtioIrqState;
            const r = physical.virtio_routes[(base-0x0a000000)/0x200];
            if (r.id == 0) return error.VirtioIrqRoute;
            stats().* = .{};
            // Publicar la ruta antes de habilitar el SPI; DAIF.I sigue enmascarado.
            route = .{.base=base,.id=r.id};
            errdefer route = .{};
            try gic.enableVirtio(r.id,r.edge);
            uart.write(label ++ ": irq id="); uart.print("%\n", .{r.id});
        }
        pub fn stop(base: usize) void {
            if (route.id == 0) return;
            if (!cpu.irqsMasked() or route.base != base) unreachable;
            gic.disableVirtio(route.id);
            const status = mmio(base,0x60).* & 3;
            if (status != 0) mmio(base,0x64).* = status;
            cpu.nano_dsb();
            route = .{};
        }
        pub fn onInterrupt(id: u32) bool {
            if (route.id == 0 or route.id != id) return false;
            const status = mmio(route.base,0x60).* & 3;
            if (status != 0) mmio(route.base,0x64).* = status;
            const d = stats();
            d.count += 1;
            if (status & 1 != 0) d.used += 1;
            if (status & 2 != 0) d.config += 1;
            if (status == 0) d.empty += 1;
            return true;
        }
        pub fn count() u64 { return stats().count; }
        pub fn emptyCount() u64 { return stats().empty; }
        pub fn probeEmpty() void {
            if (route.id == 0) unreachable;
            gic.probePending(route.id);
        }
        pub fn configChanged() bool {
            if (route.id == 0) return true;
            return stats().config != 0 or (mmio(route.base,0x60).* & 2) != 0;
        }
        pub fn report() void {
            const d=stats();
            uart.write(label ++ " IRQ total="); uart.print("% used=% config=% empty=%\n", .{ d.count, d.used, d.config, d.empty });
        }
    };
}
