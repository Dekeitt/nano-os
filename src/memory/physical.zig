//! Integración del DTB y el PMM en el perfil QEMU virt sin MMU.
const fdt = @import("fdt.zig");
const region = @import("region.zig");
const pmm = @import("pmm.zig");
const uart = @import("../drivers/pl011.zig");
const options = @import("boot_options");
const cpu = @import("../arch/aarch64/cpu.zig");
const audit = @import("../audit.zig");

pub const dtb_base: u64 = 0x40000000;
pub const kernel_base: u64 = options.kernel_base;
const poison = 0xa5;
pub const mmio_pages = [_]u64{ 0x08000000, 0x08010000, 0x09000000 };
// QEMU virt-8.2: 32 transportes MMIO de 0x200 B cada uno.
pub const graphics_mmio_pages = [_]u64{ 0x0a000000, 0x0a001000, 0x0a002000, 0x0a003000 };
extern var __kernel_start: u8;
extern var __kernel_end: u8;
pub var virtio_routes: fdt.VirtioRoutes = undefined;
pub var allocator: pmm.Allocator = undefined;

/// Lee del DTB todo lo que el kernel necesita. No escribe nada por la serie.
pub fn read(map: *region.MemoryMap) !void {
    const ptr: [*]const u8 = @ptrFromInt(dtb_base);
    const blob = ptr[0..kernel_base - dtb_base];
    if (options.input_irq or options.block_irq or options.gpu_irq) try fdt.parseRoutes(blob, map, &virtio_routes) else
        try fdt.parse(blob, map);
}

pub fn init(map: *const region.MemoryMap) !void {
    const start = @intFromPtr(&__kernel_start);
    const end = @intFromPtr(&__kernel_end);
    if (start != kernel_base or end <= start) return error.InvalidKernelBounds;
    // El mapa y las rutas deben validarse antes de sobrescribir el blob.
    // Nunca remapear una reserva del firmware como MMIO.
    for (map.reservedRanges()) |r| {
        const top = try r.end();
        // Incluso una reserva fuera de RAM puede vetar una página de MMIO.
        for (mmio_pages) |addr| {
            if (r.start < addr + pmm.page_size and top > addr)
                return error.MMIOOverlapsReservation;
        }
        if (options.graphics or options.storage) {
            for (graphics_mmio_pages) |addr| {
                if (r.start < addr + pmm.page_size and top > addr) return error.MMIOOverlapsReservation;
            }
        }
    }
    try allocator.initBoot(map, dtb_base, .{ .start = start, .size = end - start }, options.reclaim_boot);
    for (mmio_pages) |addr| {
        if (allocator.state(addr) != .outside) return error.MMIOOverlapsRAM;
    }
    if (options.graphics or options.storage) {
        for (graphics_mmio_pages) |addr| {
            if (allocator.state(addr) != .outside) return error.MMIOOverlapsRAM;
        }
    }

    // A partir de aquí no existe ningún consumidor del DTB; map y rutas
    // contienen valores, no slices al blob. Sus páginas quedan libres sin borrar,
    // como el resto de la RAM: toda página se limpia al entregarla, no antes.
    var reclaimed: usize = 0;
    if (options.reclaim_boot) {
        var addr = dtb_base + pmm.page_size;
        while (addr < start) {
            const index = allocator.indexOf(addr) orelse return error.InvalidKernelBounds;
            const run = allocator.uniformRun(index, @intCast((start - addr) / pmm.page_size)) orelse return error.InvalidKernelBounds;
            // Todavía no hay páginas asignadas: no reservada equivale a libre.
            if (!run.reserved) {
                reclaimed += run.count;
                // Debug y autopruebas: que se note quien confíe en recibir ceros.
                if (audit.every_time) @memset(@as([*]u8, @ptrFromInt(addr))[0 .. run.count * pmm.page_size], poison);
            }
            addr += @as(u64, run.count) * pmm.page_size;
        }
    }

    uart.print("DTB: size=% ram_regions=% reserved_regions=%\nBOOTMEM: reclaim=% pages=%\n", .{
        map.dtb_size, map.ram_count, map.reserved_count, @intFromBool(options.reclaim_boot), reclaimed,
    });
    uart.print("PMM: total=% reserved=% free=% bitmap=% capacity=%\n", .{
        allocator.total_pages, allocator.reserved_pages, allocator.free_pages, allocator.bitmapBytes(), pmm.Allocator.storageBytes(),
    });

    if (allocator.state(dtb_base) != .reserved or
        allocator.state((end - 1) & ~(pmm.page_size - 1)) != .reserved)
        return error.BootNotReserved;
    uart.write("NANO_PMM_READY\n");
}

fn usableFrame(addr: u64, end: u64) bool {
    return addr >= end or (options.reclaim_boot and addr > dtb_base and addr < kernel_base);
}

pub fn probe() !void {
    // Las pruebas que siguen reciben RAM sucia de verdad.
    if (options.reclaim_boot) {
        var addr = dtb_base + pmm.page_size;
        while (addr < kernel_base) : (addr += pmm.page_size) {
            if (allocator.state(addr) != .free) continue;
            const words: *const [pmm.page_size / 8]u64 = @ptrFromInt(addr);
            for (words) |word| if (word != poison * 0x0101010101010101) return error.BootPageNotPoisoned;
        }
        uart.write("BOOTMEM: poison verified\n");
    }
    const end = @intFromPtr(&__kernel_end);
    const initial = allocator.free_pages;
    const a = allocator.allocate() orelse return error.NotEnoughMemory;
    const b = allocator.allocate() orelse return error.NotEnoughMemory;
    if (a == b or !usableFrame(a, end) or !usableFrame(b, end) or allocator.state(a) != .allocated or
        allocator.state(b) != .allocated) return error.InvalidAllocation;
    const pa: *volatile u64 = @ptrFromInt(a);
    const pb: *volatile u64 = @ptrFromInt(b);
    pa.* = 0x4e41_4e4f_5041_4745;
    pb.* = 0x1234_5678_90ab_cdef;
    if (pa.* != 0x4e41_4e4f_5041_4745 or pb.* != 0x1234_5678_90ab_cdef)
        return error.PageReadWrite;
    try allocator.free(a);
    if (allocator.free(a)) |_| { return error.DoubleFreeAccepted; } else |err| {
        if (err != error.DoubleFree) return err;
    }
    if (allocator.allocate() != a) return error.ReuseFailed;
    if (allocator.free(dtb_base)) |_| { return error.ReservedFreeAccepted; } else |err| {
        if (err != error.ReservedPage) return err;
    }
    if (allocator.free(a + 1)) |_| { return error.UnalignedFreeAccepted; } else |err| {
        if (err != error.Unaligned) return err;
    }
    if (allocator.free(0x09000000)) |_| { return error.MMIOFreeAccepted; } else |err| {
        if (err != error.OutsideMemory) return err;
    }
    // Agotar todas las páginas y devolverlas, sin guardar una lista adicional.
    var acquired: usize = 2;
    while (allocator.allocate()) |addr| {
        if (!usableFrame(addr, end) or allocator.state(addr) != .allocated or acquired >= initial)
            return error.InvalidAllocation;
        acquired += 1;
    }
    if (acquired != initial or allocator.free_pages != 0) return error.ExhaustionFailed;
    for (0..allocator.total_pages) |i| {
        const addr = allocator.addressAt(i) orelse return error.InvalidIndex;
        if (allocator.state(addr) == .allocated) try allocator.free(addr);
    }
    if (allocator.free_pages != initial) return error.RecoveryFailed;
    uart.print("PMM: probe_pages=% restored=%\nNANO_PMM_OK\n", .{ acquired, allocator.free_pages });
}
