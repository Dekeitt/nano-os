//! Integración del DTB y el PMM en el perfil QEMU virt sin MMU.
const fdt = @import("fdt.zig");
const region = @import("region.zig");
const pmm = @import("pmm.zig");
const uart = @import("../drivers/pl011.zig");
const options = @import("boot_options");
const cpu = @import("../arch/aarch64/cpu.zig");
const scrub = @import("boot_scrub.zig");

pub const dtb_base: u64 = 0x40000000;
pub const kernel_base: u64 = 0x40100000;
pub const mmio_pages = [_]u64{ 0x08000000, 0x08010000, 0x09000000 };
// QEMU virt-8.2: 32 transportes MMIO de 0x200 B cada uno.
pub const graphics_mmio_pages = [_]u64{ 0x0a000000, 0x0a001000, 0x0a002000, 0x0a003000 };
extern var __kernel_start: u8;
extern var __kernel_end: u8;
pub var virtio_routes: fdt.VirtioRoutes = undefined;
pub var allocator: pmm.Allocator = undefined;

pub fn allocateRun(count: usize) ?u64 {
    return allocator.allocateRunWith(count, options.pmm_run_words, false, undefined);
}

pub fn freeRun(addr: u64, count: usize) !void {
    return allocator.freeRunWith(addr, count, options.pmm_run_words, false, undefined);
}

pub fn init() !void {
    const start = @intFromPtr(&__kernel_start);
    const end = @intFromPtr(&__kernel_end);
    if (start != kernel_base or end <= start) return error.InvalidKernelBounds;
    const ptr: [*]const u8 = @ptrFromInt(dtb_base);
    var map: region.MemoryMap = undefined;
    try fdt.parse(ptr[0..kernel_base - dtb_base], &map);
    if (options.input_irq or options.block_irq or options.gpu_irq) virtio_routes = try fdt.virtioRoutes(ptr[0..map.dtb_size]);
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
    try allocator.initBoot(&map, dtb_base, .{ .start = start, .size = end - start }, options.reclaim_boot);
    for (mmio_pages) |addr| {
        if (allocator.state(addr) != .outside) return error.MMIOOverlapsRAM;
    }
    if (options.graphics or options.storage) {
        for (graphics_mmio_pages) |addr| {
            if (allocator.state(addr) != .outside) return error.MMIOOverlapsRAM;
        }
    }

    // A partir de aquí no existe ningún consumidor del DTB; map y rutas
    // contienen valores, no slices al blob. IRQ enmascaradas, un solo core,
    // ningún cliente del PMM hasta retornar. Limpiar solo páginas libres.
    const scrub_begin = if (options.boot_benchmark) cpu.nano_timer_counter() else 0;
    var reclaimed: usize = 0;
    if (options.reclaim_boot) {
        var addr = dtb_base + pmm.page_size;
        while (addr < start) : (addr += pmm.page_size) {
            if (allocator.state(addr) != .free) continue;
            scrub.clearPage(options.boot_scrub_words, @ptrFromInt(addr));
            reclaimed += 1;
        }
    }
    const scrub_ticks = if (options.boot_benchmark) cpu.nano_timer_counter() -% scrub_begin else 0;

    uart.write("DTB: size=");
    uart.writeDecimal(map.dtb_size);
    uart.write(" ram_regions=");
    uart.writeDecimal(map.ram_count);
    uart.write(" reserved_regions=");
    uart.writeDecimal(map.reserved_count);
    uart.write("\nBOOTMEM: reclaim=");
    uart.writeDecimal(if (options.reclaim_boot) 1 else 0);
    uart.write(" pages=");
    uart.writeDecimal(reclaimed);
    uart.write("\n");
    if (options.boot_benchmark) {
        uart.write(if (options.boot_scrub_words) "BOOTMEM: scrub_backend=word\n" else "BOOTMEM: scrub_backend=memset\n");
        uart.write("BOOTMEM: scrub_ticks=");
        uart.writeDecimal(scrub_ticks);
        uart.write("\n");
    }
    uart.write("PMM: total=");
    uart.writeDecimal(allocator.total_pages);
    uart.write(" reserved=");
    uart.writeDecimal(allocator.reserved_pages);
    uart.write(" free=");
    uart.writeDecimal(allocator.free_pages);
    uart.write(" bitmap=");
    uart.writeDecimal(allocator.bitmapBytes());
    uart.write(" capacity=");
    uart.writeDecimal(pmm.Allocator.storageBytes());
    uart.write("\n");

    if (allocator.state(dtb_base) != .reserved or
        allocator.state((end - 1) & ~(pmm.page_size - 1)) != .reserved)
        return error.BootNotReserved;
    uart.write("NANO_PMM_READY\n");
}

fn usableFrame(addr: u64, end: u64) bool {
    return addr >= end or (options.reclaim_boot and addr > dtb_base and addr < kernel_base);
}

pub fn probe() !void {
    // Comprobar el saneado antes de que el PMM entregue cualquier marco.
    if (options.reclaim_boot) {
        var addr = dtb_base + pmm.page_size;
        while (addr < kernel_base) : (addr += pmm.page_size) {
            if (allocator.state(addr) != .free) continue;
            const words: *const [pmm.page_size / 8]u64 = @ptrFromInt(addr);
            for (words) |word| {
                if (word != 0) return error.UnsanitizedBootPage;
            }
        }
        uart.write("BOOTMEM: scrub verified\n");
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
    uart.write("PMM: probe_pages=");
    uart.writeDecimal(acquired);
    uart.write(" restored=");
    uart.writeDecimal(allocator.free_pages);
    uart.write("\nNANO_PMM_OK\n");
}
