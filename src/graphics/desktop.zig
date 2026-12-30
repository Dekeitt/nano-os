//! Coordinador EL1: ELF aislado, validación de lotes, GPU e input fuera de SVC.
const error_name = @import("../error_name.zig");
const std = @import("std");
const options = @import("boot_options");
const suite = @import("apps_runtime.zig");
const events = @import("input_events.zig");
const abi = @import("desktop_abi.zig");
const raster = @import("raster.zig");
const gpu_driver = @import("../drivers/virtio_gpu.zig");
const input = @import("../drivers/virtio_input.zig");
const proc = @import("../user/process.zig");
const elf = @import("../user/elf.zig");
const protocol = @import("../user/protocol.zig");
const sys = @import("../syscall/kernel.zig");
const Frame = @import("../arch/aarch64/context.zig").Frame;
const fp = @import("../arch/aarch64/fp.zig");
const cpu = @import("../arch/aarch64/cpu.zig");
const virtual = @import("../memory/virtual.zig");
const physical = @import("../memory/physical.zig");
const uart = @import("../drivers/pl011.zig");
const timer = @import("../drivers/generic_timer.zig");

extern const nano_desktop_image: u8;
extern const nano_desktop_image_end: u8;
extern fn nano_resume_user(*const Frame, u64) u64;
extern fn nano_user_return() void;

// El escritorio de aplicaciones pinta por franjas; el de un solo proceso conserva
// la pantalla entera en RAM.
const pages = if (options.apps) suite.pending.pages else abi.width * abi.height * 4 / 4096;
const rows = if (options.apps) suite.pending.strip_rows else abi.height;
// Las colas de los tres dispositivos, seguidas en una sola página.
const keyboard_offset = gpu_driver.dma_bytes;
const mouse_offset = keyboard_offset + input.dma_bytes;
comptime {
    if (keyboard_offset % 16 != 0 or mouse_offset % 16 != 0 or mouse_offset + input.dma_bytes > 4096)
        @compileError("las colas no caben en su página");
}
const Action = enum { running, present, wait, exit, fault };
var p: proc.Process = undefined;
var saved: Frame align(16) = undefined;
var saved_fp: fp.State = .{};
var sp: u64 = 0;
var active: bool = false;
var action: Action = .fault;
var code: u8 = 0;
var surface: raster.Surface = undefined;
var rejected: u64 = 0;
var irqs: u64 = 0;
fn flag() *volatile bool {
    return &active;
}
pub fn isActive() bool {
    return flag().*;
}
fn yieldToKernel(frame: *Frame, next: Action) void {
    saved = frame.*;
    sp = cpu.nano_read_sp_el0();
    action = next;
    frame.elr = @intFromPtr(&nano_user_return);
    frame.spsr = 0x3c5;
}
fn draw(frame: *const Frame) i64 {
    const count = frame.gpr[1];
    if (count == 0 or count > abi.max_batch or frame.gpr[2] != 0) return -22;
    var commands: [abi.max_batch]abi.Command = undefined;
    const batch = commands[0..@intCast(count)];
    p.window.copyFromUser(frame.gpr[0], std.mem.sliceAsBytes(batch)) catch return -14;
    if (!abi.valid(batch)) return -22;
    var orders = abi.Orders{ .batch = batch };
    while (orders.next()) |order| order.paint(&surface);
    return @intCast(count);
}
pub fn onSync(frame: *Frame) !void {
    if (!isActive() or action != .running or frame.slot != 8 or !protocol.userOrigin(frame.spsr) or !cpu.irqsMasked())
        return error.DesktopOrigin;
    if (!sys.isSvc(frame, &p.window)) {
        yieldToKernel(frame, .fault);
        return;
    }
    if (frame.esr & 0xffff == 0) switch (frame.gpr[8]) {
        10 => {
            const result = draw(frame);
            if (result < 0) rejected += 1;
            frame.gpr[0] = @bitCast(result);
            return;
        },
        11, 12 => {
            if (frame.gpr[0] != 0 or frame.gpr[1] != 0 or frame.gpr[2] != 0) {
                frame.gpr[0] = @bitCast(@as(i64, -22));
                return;
            }
            yieldToKernel(frame, if (frame.gpr[8] == 11) .present else .wait);
            return;
        },
        else => {},
    };
    switch (try sys.handleContext(frame, &p.window, null)) {
        .value => {},
        .exit_code => |status| {
            code = status;
            yieldToKernel(frame, .exit);
        },
        .exec => yieldToKernel(frame, .fault),
    }
}
pub fn onIrq(frame: *const Frame) !void {
    if (!isActive() or action != .running or frame.slot != 9 or !protocol.userOrigin(frame.spsr) or !cpu.irqsMasked())
        return error.DesktopIrq;
    irqs += 1;
}
fn checkFrame(pa: u64) !void {
    if (physical.allocator.state(pa) != .allocated or !virtual.isWritableIdentityFrame(pa)) return error.DesktopFrame;
    try proc.denied(pa);
}
fn scrub(pa: u64, count: usize) void {
    const memory: [*]u8 = @ptrFromInt(pa);
    @memset(memory[0..count * 4096], 0);
}
fn present(gpu: *gpu_driver.Gpu, number: *u64) !u64 {
    const dirty = surface.dirty orelse return 0;
    try gpu.present(dirty);
    surface.clearDirty();
    number.* += 1;
    uart.write("DESK: frame=");
    uart.writeDecimal(number.*);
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
    uart.write("\n");
    return number.*;
}
pub fn run() !void {
    cpu.nano_mask_all();
    proc.bootCanary().* = proc.canary_value;
    if (options.gpu_timeout_probe) return gpuTimeoutProbe();
    if (options.apps_disk) return runPersistent();
    try runDesktop(null);
}
// Imagen aislada: configurar y adjuntar framebuffer, luego publicar una
// transferencia sin doorbell. DMA permanece reservada hasta reset real.
fn gpuTimeoutProbe() !void {
    const initial = physical.allocator.free_pages;
    const base = try gpu_driver.find();
    const fb = physical.allocator.allocateRun(pages) orelse return error.DesktopRam;
    var safe = true;
    var owned = true;
    defer if (safe and owned) physical.allocator.freeRun(fb,pages) catch unreachable;
    const queue = physical.allocator.allocate() orelse return error.DesktopRam;
    defer if (safe and owned) physical.allocator.free(queue) catch unreachable;
    for (0..pages) |i| try checkFrame(fb+i*4096);
    try checkFrame(queue);
    try proc.denied(base);
    scrub(fb,pages);
    var gpu = gpu_driver.Gpu{.base=base,.dma=queue};
    safe = false;
    defer if (!safe and owned) {
        if (gpu.reset()) |_| { scrub(fb,pages); scrub(queue,1); safe = true; } else |_| {}
    };
    try gpu.configure();
    try gpu.create(abi.width,abi.height,fb,rows);
    const route = @import("../drivers/virtio_irq.zig").gpu;
    const empty_before = route.emptyCount();
    const rect = raster.Region{.x=0,.y=0,.w=1,.h=1};
    if (gpu.transfer(rect,0)) |_| return error.GpuUnexpectedCompletion else |err| {
        if (err != error.GpuTimeout) return err;
    }
    if (gpu.ready or gpu.commands != 4 or route.emptyCount() <= empty_before or
        physical.allocator.state(queue) != .allocated or physical.allocator.free_pages+pages+1 != initial)
        return error.GpuTimeoutAccounting;
    for (0..pages) |i| if (physical.allocator.state(fb+i*4096) != .allocated) return error.GpuTimeoutFrame;
    if (gpu.transfer(rect,0)) |_| return error.GpuReusedDma else |err| {
        if (err != error.GpuNotReady) return err;
    }
    uart.write("GPU TIMEOUT retained="); uart.writeDecimal(pages+1);
    uart.write(" retry=denied fence=4 empty="); uart.writeDecimal(route.emptyCount()-empty_before); uart.write("\n");
    try gpu.reset();
    route.report();
    scrub(fb,pages); scrub(queue,1); safe = true;
    try physical.allocator.free(queue);
    try physical.allocator.freeRun(fb,pages);
    owned = false;
    if (physical.allocator.free_pages != initial or physical.allocator.state(queue) != .free) return error.GpuTimeoutReset;
    uart.write("GPU TIMEOUT reset=ok initial="); uart.writeDecimal(initial);
    uart.write(" restored="); uart.writeDecimal(physical.allocator.free_pages); uart.write("\n");
    const tick = timer.ticks();
    cpu.nano_enable_irq();
    while (timer.ticks() == tick) cpu.nano_wait_irq();
    uart.write("NANO_GPU_TIMEOUT_OK\n");
}

fn runPersistent() !void {
    const initial = physical.allocator.free_pages;
    var owner = try @import("../fs/desktop_disk.zig").Owner.open();
    defer owner.close() catch {}; // fallo de reset conserva la página DMA
    if (physical.allocator.free_pages+1 != initial) return error.PersistentAccounting;
    uart.write("PERSIST: initial=");
    uart.writeDecimal(initial);
    uart.write(" ro=");
    uart.writeDecimal(@intFromBool(owner.dev.read_only));
    uart.write("\n");
    if (options.block_timeout_probe) {
        try blockTimeoutProbe(&owner,initial);
        return;
    }
    var store = suite.FatStore{.device=&owner.dev};
    var rejected_mount = false;
    if (store.mount()) |_| {
        uart.write("PERSIST: mounted files=");
        uart.writeDecimal(store.vol.count);
        uart.write("\n");
        try runDesktop(&store);
    } else |err| {
        rejected_mount = true;
        uart.alert();
        uart.write("PERSIST: mount rejected=");
        uart.write(error_name.of(@as(error_name.Disk, err)));
        uart.write("\n");
        if (owner.dev.writes != 0 or owner.dev.flushes != 0) return error.PersistentRejectWrite;
    }
    try owner.close();
    if (options.block_irq and options.block_benchmark) @import("../drivers/block_irq.zig").report();
    if (physical.allocator.free_pages != initial or physical.allocator.state(owner.dev.dma) != .free)
        return error.PersistentLeak;
    uart.write("PERSIST: restored=");
    uart.writeDecimal(initial);
    uart.write(" reads=");
    uart.writeDecimal(owner.dev.reads);
    uart.write(" writes=");
    uart.writeDecimal(owner.dev.writes);
    uart.write(" flushes=");
    uart.writeDecimal(owner.dev.flushes);
    uart.write("\n");
    uart.write(if (rejected_mount) "NANO_PERSIST_REJECT_OK\n" else "NANO_PERSIST_OK\n");
    if (options.idle_tickless) {
        // Un plazo real, sin periódico: IRQ enmascaradas hasta WFI, como
        // en el camino de entrada. No hay DMA ni proceso pendiente.
        const tick = timer.ticks();
        const start_counter = cpu.nano_timer_counter();
        timer.armIdleDeadline();
        while (timer.ticks() == tick) {
            cpu.nano_dsb();
            cpu.nano_wait_irq();
            cpu.nano_enable_irq();
            cpu.nano_mask_all();
        }
        const elapsed = cpu.nano_timer_counter() -% start_counter;
        if (timer.ticks() -% tick != 1 or !timer.deadlineComplete() or elapsed < timer.quantum())
            return error.IdleDeadline;
        if (options.idle_benchmark) {
            uart.write("IDLE DEADLINE elapsed="); uart.writeDecimal(elapsed);
            uart.write(" quantum="); uart.writeDecimal(timer.quantum());
            uart.write(" irq=1 ctl=0\n");
        }
        cpu.nano_enable_irq();
    } else {
        cpu.nano_enable_irq();
        const tick = timer.ticks();
        while (timer.ticks() == tick) cpu.nano_wait_irq();
    }
    uart.write("NANO_PERSIST_TIMER_OK\n");
}

/// Imagen de prueba exclusivamente, disco RO desechable. Publicar una
/// lectura sin doorbell: comprobar IRQ de plazo, fail-stop, no reciclaje
/// hasta reset y posterior funcionamiento del reloj.
fn blockTimeoutProbe(owner: *@import("../fs/desktop_disk.zig").Owner, initial: usize) !void {
    const Block = @import("../drivers/virtio_block.zig");
    if (!owner.dev.read_only) return error.BlockTimeoutProbeRequiresReadOnly;
    var sector: Block.Sector = [_]u8{0xa5} ** Block.sector_size;
    if (owner.dev.readSector(0,&sector)) |_| return error.BlockUnexpectedCompletion else |err| {
        if (err != error.BlockTimeout) return err;
    }
    if (owner.dev.ready or owner.dev.reads != 0 or owner.dev.writes != 0 or owner.dev.flushes != 0 or
        physical.allocator.state(owner.dev.dma) != .allocated or physical.allocator.free_pages+1 != initial)
        return error.BlockTimeoutAccounting;
    if (owner.dev.readSector(0,&sector)) |_| return error.BlockReusedDma else |err| {
        if (err != error.BlockNotReady) return err;
    }
    for (sector) |v| if (v != 0xa5) return error.BlockTimeoutCopied;
    uart.write("BLOCK TIMEOUT retained=1 retry=denied copied=0\n");
    try owner.close();
    if (physical.allocator.state(owner.dev.dma) != .free or physical.allocator.free_pages != initial)
        return error.BlockTimeoutReset;
    uart.write("BLOCK TIMEOUT reset=ok restored="); uart.writeDecimal(initial); uart.write("\n");
    const tick = timer.ticks();
    cpu.nano_enable_irq();
    while (timer.ticks() == tick) cpu.nano_wait_irq();
    uart.write("NANO_BLOCK_TIMEOUT_OK\n");
}

/// Devuelve la memoria que ven los tres dispositivos, que comparten la página de
/// colas: nada vuelve al asignador hasta que los tres confirman su reset. Si uno no
/// responde se conserva todo. Repetir un reset, o darlo sin configurar, es inocuo.
fn release(gpu: *gpu_driver.Gpu, keyboard: *input.Input, mouse: *input.Input, fb: u64) !void {
    try mouse.reset();
    try keyboard.reset();
    try gpu.reset();
    scrub(gpu.dma, 1);
    scrub(fb, pages);
    physical.allocator.free(gpu.dma) catch unreachable;
    physical.allocator.freeRun(fb, pages) catch unreachable;
}

fn runDesktop(backing: ?*suite.FatStore) !void {
    const initial = physical.allocator.free_pages;
    const base = try gpu_driver.find();
    const devices = try input.find();
    const fb = physical.allocator.allocateRun(pages) orelse return error.DesktopRam;
    const queues = physical.allocator.allocate() orelse {
        physical.allocator.freeRun(fb, pages) catch unreachable;
        return error.DesktopRam;
    };
    var gpu = gpu_driver.Gpu{ .base = base, .dma = queues };
    var keyboard = input.Input{ .base = devices.keyboard, .dma = queues + keyboard_offset };
    var mouse = input.Input{ .base = devices.mouse, .dma = queues + mouse_offset };
    var owned = true;
    errdefer if (owned) release(&gpu, &keyboard, &mouse, fb) catch {};
    const device_free = physical.allocator.free_pages;
    if (device_free + pages + 1 != initial) return error.DesktopAccounting;
    for (0..pages) |i| try checkFrame(fb + i * 4096);
    for ([_]u64{ base, devices.keyboard, devices.mouse }) |pa| try proc.denied(pa);
    try checkFrame(queues);
    scrub(fb, pages);
    if (!options.apps) {
        const pixels: [*]u32 = @ptrFromInt(fb);
        surface = try raster.Surface.init(pixels[0..abi.width * abi.height], abi.width, abi.height, abi.width);
    }
    try gpu.configure();
    try gpu.create(abi.width, abi.height, fb, rows);
    try keyboard.configure();
    try mouse.configure();
    var number: u64 = 0;
    if (options.apps) {
        if (options.apps_disk) try events.start(&keyboard, &mouse);
        defer if (options.apps_disk) events.stop();
        uart.write("APPS: dma_pages=");
        uart.writeDecimal(pages + 1);
        uart.write(" initial=");
        uart.writeDecimal(initial);
        uart.write("\n");
        var frame = suite.pending.Frame{ .memory = @ptrFromInt(fb) };
        try suite.run(&frame, &gpu, &keyboard, &mouse, &.{ fb, fb + (pages - 1) * 4096, queues, base, devices.keyboard, devices.mouse }, backing);
        if (options.apps_disk) events.report();
    } else {
    const image: [*]const u8 = @ptrCast(&nano_desktop_image);
    try proc.prepare(&p, image[0..@intFromPtr(&nano_desktop_image_end) - @intFromPtr(image)], null);
    var prepared = true;
    defer if (prepared) virtual.discardProcess(&p.branch);
    try virtual.activateProcess(&p.branch);
    var attached = true;
    defer if (attached) virtual.deactivateProcess(&p.branch) catch unreachable;
    try proc.checkMaps(&p);
    for ([_]u64{ fb, queues, base, devices.keyboard, devices.mouse }) |pa| try proc.denied(pa);
    const count = p.branch.count;
    const frames = p.branch.frame_count;
    if (physical.allocator.free_pages + frames != device_free) return error.DesktopProcAccounting;
    uart.write("DESK: isolated EL0 pages=");
    uart.writeDecimal(frames);
    uart.write(" dma_pages=76 initial=");
    uart.writeDecimal(initial);
    uart.write(" free=");
    uart.writeDecimal(physical.allocator.free_pages);
    uart.write("\n");
    saved = std.mem.zeroes(Frame);
    fp.reset(&saved_fp);
    defer fp.reset(&saved_fp);
    saved.elr = p.entry;
    saved.spsr = protocol.user_spsr;
    sp = p.sp;
    var prefer_mouse = false;
    while (true) {
        try proc.checkStack();
        const old_sp = cpu.nano_read_sp_el0();
        action = .running;
        flag().* = true;
        fp.activate(&saved_fp);
        const result = nano_resume_user(&saved, sp);
        flag().* = false;
        if (result != 1 or !cpu.irqsMasked() or cpu.nano_read_sp_el0() != old_sp or action == .running)
            return error.DesktopReturn;
        switch (action) {
            .wait => saved.gpr[0] = try events.waitEvent(&keyboard, &mouse, &prefer_mouse),
            .present => saved.gpr[0] = try present(&gpu, &number),
            .exit, .fault => break,
            .running => unreachable,
        }
    }
    try virtual.deactivateProcess(&p.branch);
    attached = false;
    virtual.discardProcess(&p.branch);
    prepared = false;
    try proc.checkRetired(p.branch.mappings[0..count], p.branch.frames[0..frames], device_free);
    if (action != .exit or code != 0 or rejected != 6 or number == 0) return error.DesktopProcessFailed;
    }
    try gpu.close();
    try release(&gpu, &keyboard, &mouse, fb);
    owned = false;
    if (physical.allocator.free_pages != initial) return error.DesktopLeak;
    uart.write(if (options.apps) "APPS: restored=" else "DESK: restored=");
    uart.writeDecimal(initial);
    if (options.apps) {
        uart.write("\nNANO_APPS_OK\n");
    } else {
        uart.write(" rejected=");
        uart.writeDecimal(rejected);
        uart.write(" frames=");
        uart.writeDecimal(number);
        uart.write("\nNANO_DESKTOP_OK\n");
    }
    if (options.apps_disk) return;
    cpu.nano_enable_irq();
    const tick = timer.ticks();
    while (timer.ticks() == tick) cpu.nano_wait_irq();
    uart.write(if (options.apps) "NANO_APPS_TIMER_OK\n" else "NANO_DESKTOP_TIMER_OK\n");
}
