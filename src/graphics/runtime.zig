//! Perfil gráfico de demostración, un buffer, sin acceso gráfico EL0.
const raster = @import("raster.zig");
const scene = @import("scene.zig");
const device = @import("../drivers/virtio_gpu.zig");
const physical = @import("../memory/physical.zig");
const virtual = @import("../memory/virtual.zig");
const cpu = @import("../arch/aarch64/cpu.zig");
const uart = @import("../drivers/pl011.zig");
const timer = @import("../drivers/generic_timer.zig");

const byte_count = scene.width * scene.height * 4;
const page_count = (byte_count + 4095) / 4096;

fn checkFrame(pa: u64) !void {
    if (physical.allocator.state(pa) != .allocated or !virtual.isWritableIdentityFrame(pa) or
        cpu.nano_translate_user_read(pa) & 1 == 0 or cpu.nano_translate_user_write(pa) & 1 == 0)
        return error.GraphicsFrame;
}
fn awaitKey(wanted: u8) void {
    var bytes: [8]u8 = undefined;
    while (true) {
        const count = uart.readAvailable(&bytes);
        for (bytes[0..count]) |c| {
            if (c == wanted) return;
        }
        // Solo una espera por tick de reloj, no sondeo continuo de UART.
        cpu.nano_wait_irq();
    }
}
fn show(gpu: *device.Gpu, surface: *raster.Surface, phase: u64) !void {
    const dirty = surface.dirty orelse return error.NoDirty;
    try gpu.present(dirty);
    surface.clearDirty();
    uart.write("GFX: phase=");
    uart.writeDecimal(phase);
    uart.write(" rect=");
    uart.writeDecimal(dirty.x);
    uart.write(",");
    uart.writeDecimal(dirty.y);
    uart.write(",");
    uart.writeDecimal(dirty.w);
    uart.write(",");
    uart.writeDecimal(dirty.h);
    uart.write(" bytes=");
    uart.writeDecimal(@as(u64, dirty.w) * dirty.h * 4);
    uart.write(" commands=");
    uart.writeDecimal(gpu.commands);
    uart.write("\n");
}
pub fn run() !void {
    if (cpu.irqsMasked()) return error.GraphicsNeedsTimer;
    const base = try device.find();
    if (cpu.nano_translate_user_read(base) & 1 == 0 or cpu.nano_translate_user_write(base) & 1 == 0)
        return error.GraphicsMmioUser;
    const initial = physical.allocator.free_pages;
    const fb = physical.allocateRun(page_count) orelse return error.GraphicsNoRam;
    // Si GPU no llegó a poseer DMA, liberar normalmente; después, solo tras reset.
    var dma_safe = true;
    var fb_owned = true;
    defer if (dma_safe and fb_owned) physical.freeRun(fb, page_count) catch unreachable;
    const queue = physical.allocator.allocate() orelse return error.GraphicsNoRam;
    var queue_owned = true;
    defer if (dma_safe and queue_owned) physical.allocator.free(queue) catch unreachable;
    for (0..page_count) |i| try checkFrame(fb + i * 4096);
    try checkFrame(queue);
    if (physical.allocator.free_pages + page_count + 1 != initial) return error.GraphicsAccounting;
    const pixels: [*]u32 = @ptrFromInt(fb);
    @memset(pixels[0..page_count * 1024], 0);
    var surface = try raster.Surface.init(pixels[0..scene.width * scene.height], scene.width, scene.height, scene.width);
    var gpu = device.Gpu{ .base = base, .dma = queue };
    dma_safe = false;
    errdefer if (!dma_safe) {
        if (gpu.reset()) |_| {
            // Si el dispositivo confirma reset, ningún DMA puede continuar.
            @memset(pixels[0..page_count * 1024], 0);
            const memory: *[4096]u8 = @ptrFromInt(queue);
            @memset(memory, 0);
            dma_safe = true;
        } else |_| {} // fail-stop, no reutilizar memoria potencialmente activa
    };
    try gpu.configure();
    try gpu.create(scene.width, scene.height, fb, byte_count);
    uart.write("GFX: device=");
    uart.writeHex(base);
    uart.write(" width=");
    uart.writeDecimal(scene.width);
    uart.write(" height=");
    uart.writeDecimal(scene.height);
    uart.write(" pages=");
    uart.writeDecimal(page_count);
    uart.write(" queue_pages=1 free=");
    uart.writeDecimal(physical.allocator.free_pages);
    uart.write("\n");
    scene.initial(&surface);
    try show(&gpu, &surface, 1);
    uart.write("GFX: send n for partial update, q after update\n");
    awaitKey('n');
    scene.update(&surface);
    try show(&gpu, &surface, 2);
    awaitKey('q');
    try gpu.close();
    dma_safe = true;
    @memset(pixels[0..page_count * 1024], 0);
    const memory: *[4096]u8 = @ptrFromInt(queue);
    @memset(memory, 0);
    try physical.allocator.free(queue);
    queue_owned = false;
    try physical.freeRun(fb, page_count);
    fb_owned = false;
    if (physical.allocator.free_pages != initial) return error.GraphicsLeak;
    for (0..page_count) |i| {
        if (physical.allocator.state(fb + i * 4096) != .free) return error.GraphicsLeak;
    }
    if (physical.allocator.state(queue) != .free) return error.GraphicsLeak;
    uart.write("GFX: restored=");
    uart.writeDecimal(physical.allocator.free_pages);
    uart.write(" commands=");
    uart.writeDecimal(gpu.commands);
    uart.write("\nNANO_GFX_OK\n");
    const tick = timer.ticks();
    while (timer.ticks() == tick) cpu.nano_wait_irq();
    uart.write("NANO_GFX_TIMER_OK\n");
}
