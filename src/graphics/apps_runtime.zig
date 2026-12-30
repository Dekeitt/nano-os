//! Coordinador fijo de cuatro ramas privadas, IPC estrella, compositor EL0.
//! Activación/retirada de ramas y operaciones de dispositivos fuera de excepción.
const std = @import("std");
const options = @import("boot_options");
const audit = @import("../audit.zig");
const fat_vfs = @import("../fs/fat_vfs.zig");
const block = @import("../drivers/virtio_block.zig");
const file_abi = @import("../syscall/abi.zig");
pub const FatStore = fat_vfs.Store(block.Block);
const star = @import("../ipc/star.zig");
const Turns = @import("../ipc/turns.zig").Turns;
const proc = @import("../user/process.zig");
const elf = @import("../user/elf.zig");
const protocol = @import("../user/protocol.zig");
const virtual = @import("../memory/virtual.zig");
const physical = @import("../memory/physical.zig");
const cpu = @import("../arch/aarch64/cpu.zig");
const Frame = @import("../arch/aarch64/context.zig").Frame;
const fp = @import("../arch/aarch64/fp.zig");
const direct = @import("../ipc/direct.zig");
const sys = @import("../syscall/kernel.zig");
const vfs = @import("../fs/vfs.zig");
const uart = @import("../drivers/pl011.zig");
const gpu_driver = @import("../drivers/virtio_gpu.zig");
const input = @import("../drivers/virtio_input.zig");
const events = @import("input_events.zig");
const abi = @import("desktop_abi.zig");
const raster = @import("raster.zig");
pub const pending = @import("frame.zig");

extern fn nano_resume_user(*const Frame, u64) u64;
extern fn nano_user_return() void;
extern const nano_gui_image: u8;
extern const nano_gui_image_end: u8;
extern const nano_editor_image: u8;
extern const nano_editor_image_end: u8;
extern const nano_calculator_image: u8;
extern const nano_calculator_image_end: u8;
extern const nano_explorer_image: u8;
extern const nano_explorer_image_end: u8;

var expelled = false; // el último turno lo cortó una interrupción
const State = enum { unused, ready, running, receive, input, present, stopped, retired, filesystem };
const Slot = struct {
    p: proc.Process,
    frame: Frame align(16), // memcpy por bloques al ceder la CPU
    fp: fp.State,
    audited: u64,
    sp: u64,
    state: State,
    pending: bool,
    exit: ?u8,
    fault_esr: u64,
    fault_far: u64,
    fat_files: if (options.apps_disk) fat_vfs.Table else void,
};
var slots: [star.count]Slot = undefined;
var boxes: star.Star = undefined;
var disk: if (options.apps_disk) *FatStore else vfs.Store = undefined;
var fs_calls: u64 = 0;
var fs_denied: u64 = 0;
var fs_fault: u64 = 0;
var fs_range: u64 = 0;
var target: *pending.Frame = undefined;
// Centinela en vez de opcional: se lee dos veces en cada excepción.
const nobody = std.math.maxInt(usize);
var active: usize = nobody;
var woken: usize = nobody; // último receptor despertado por un envío
var messages: u64 = 0;
var blocked: u64 = 0;
var switches: u64 = 0;
var preemptions: u64 = 0;
var denied: u64 = 0;
var bad_ptr: u64 = 0;
var reaped: u64 = 0;
var faults: u64 = 0;
var frame_num: u64 = 0;

fn current() *volatile usize {
    return &active;
}
pub fn isActive() bool {
    return current().* != nobody;
}
fn setValue(frame: *Frame, value: i64) void {
    frame.gpr[0] = @bitCast(value);
}
fn save(slot: *Slot, frame: *const Frame, state: State) void {
    slot.frame = frame.*;
    slot.sp = cpu.nano_read_sp_el0();
    slot.state = state;
}
fn yieldToKernel(slot: *Slot, frame: *Frame, state: State) void {
    save(slot, frame, state);
    leave(frame);
}
fn leave(frame: *Frame) void {
    frame.elr = @intFromPtr(&nano_user_return);
    frame.spsr = 0x3c5;
}
fn errno(err: star.Error) i64 {
    return switch (err) {
        error.Invalid => -22,
        error.Access => blk: {
            denied += 1;
            break :blk -13;
        },
        error.Closed => -32,
        error.Full => -11,
        error.TooLarge => -90,
    };
}
fn forbidden() i64 {
    denied += 1;
    return -13;
}
fn pointerError() i64 {
    bad_ptr += 1;
    return -14;
}
fn waitsFor(slot: *const Slot, source: usize) bool {
    return slot.state == .receive and slot.pending and slot.frame.gpr[0] == source + 1;
}
fn wake(id: usize, source: usize) void {
    if (!waitsFor(&slots[id], source)) return;
    slots[id].state = .ready;
    woken = id;
}
/// Primer proceso listo en orden circular desde `first`.
fn nextReady(first: usize) ?usize {
    for (0..star.count) |i| {
        const id = (first + i) % star.count;
        if (slots[id].state == .ready) return id;
    }
    return null;
}
fn justWoken() ?usize {
    return if (woken != nobody and slots[woken].state == .ready) woken else null;
}
/// `id` se ha bloqueado: seguir con quien acaba de despertar o, si no, con el
/// siguiente listo. No mueve el turno del coordinador, así que dos procesos que
/// se relevan entre sí no retrasan a los demás más allá de cada tick.
fn relay(id: usize, frame: *Frame) bool {
    const wanted = justWoken() orelse nextReady(id + 1) orelse return false;
    if (!direct.handoff(&slots[id], &slots[wanted], frame)) return false; // decide el coordinador
    woken = nobody;
    switches += 1;
    current().* = wanted;
    return true;
}
/// Un peer bloqueado en este canal ya demostró que la ruta existe y que ambos
/// extremos viven; su cola está vacía, así que copiar directo conserva el FIFO.
fn sendDirect(id: usize, frame: *const Frame) bool {
    const len = frame.gpr[2];
    const peer = frame.gpr[0] -% 1;
    if (peer >= star.count) return false;
    const slot = &slots[@intCast(peer)];
    if (!waitsFor(slot, id) or len == 0 or len > slot.frame.gpr[2] or
        !direct.deliver(&slots[id].p.window, frame.gpr[1], slot, slot.frame.gpr[1], @intCast(len))) return false;
    slot.frame.gpr[0] = len;
    slot.pending = false;
    slot.state = .ready;
    woken = @intCast(peer);
    messages += 1;
    return true;
}
fn send(id: usize, frame: *const Frame) i64 {
    if (sendDirect(id, frame)) return @intCast(frame.gpr[2]);
    const dest = frame.gpr[0];
    const len = frame.gpr[2];
    boxes.canSend(id, dest, len) catch |err| return errno(err);
    var buffer: [star.max_message]u8 align(16) = undefined;
    const bytes = buffer[0..@intCast(len)];
    slots[id].p.window.copyFromUser(frame.gpr[1], bytes) catch return pointerError();
    boxes.send(id, dest, bytes) catch unreachable;
    messages += 1;
    wake(@intCast(dest - 1), id);
    return @intCast(len);
}
/// SVC 13(peer, ptr, cap): bloqueo de un canal identificado por endpoint.
/// Null solo después de validar todo el destino, repetir en su rama al despertar.
fn receive(id: usize, frame: *const Frame) ?i64 {
    const from = frame.gpr[0];
    const address = frame.gpr[1];
    const cap = frame.gpr[2];
    const bytes = boxes.peek(id, from, cap) catch |err| return errno(err);
    if (bytes) |msg| {
        // copyToUser valida toda la capacidad pedida antes de escribir.
        slots[id].p.window.copyToUser(address, msg, @intCast(cap)) catch return pointerError();
        boxes.consume(id, from);
        return @intCast(msg.len);
    }
    slots[id].p.window.validateToUser(address, @intCast(cap)) catch return pointerError();
    return null;
}
const GraphicsStats = struct { batches:u64=0, draws:u64=0, pixels:u64=0, raster_ticks:u64=0, transfer_ticks:u64=0 };
var graphics_stats: GraphicsStats = .{};
/// Anota el lote; los píxeles se pintan al presentar.
fn draw(id: usize, frame: *const Frame) i64 {
    if (id != 0) return forbidden();
    const count = frame.gpr[1];
    if (count == 0 or count > abi.max_batch or frame.gpr[2] != 0) return -22;
    const batch = target.reserve(@intCast(count)) orelse return -28;
    slots[id].p.window.copyFromUser(frame.gpr[0], std.mem.sliceAsBytes(batch)) catch return pointerError();
    if (!target.commit(batch.len)) return -22;
    if (options.gpu_benchmark) {
        graphics_stats.batches += 1;
        var orders = abi.Orders{ .batch = batch };
        while (orders.next()) |order| {
            graphics_stats.pixels += order.pixels();
            graphics_stats.draws += 1;
        }
    }
    return @intCast(count);
}
fn list(id: usize, frame: *const Frame) i64 {
    if (id != 3) return forbidden();
    const cap = frame.gpr[2];
    if (cap > 32) return -90;
    const name = disk.nameAt(frame.gpr[0]) orelse return 0;
    if (name.len > cap) return -90;
    slots[id].p.window.copyToUser(frame.gpr[1], name, @intCast(cap)) catch return pointerError();
    return @intCast(name.len);
}
pub fn onSync(frame: *Frame) !void {
    const id = current().*;
    if (id >= slots.len) return error.NoAppsContext;
    const slot = &slots[id];
    if (slot.state != .running or frame.slot != 8 or !protocol.userOrigin(frame.spsr) or !cpu.irqsMasked())
        return error.AppsOrigin;
    if (!sys.isSvc(frame, &slot.p.window)) {
        slot.fault_esr = frame.esr;
        slot.fault_far = frame.far;
        yieldToKernel(slot, frame, .stopped);
        return;
    }
    if (frame.esr & 0xffff == 0) {
        switch (frame.gpr[8]) {
            8 => {
                setValue(frame, send(id, frame));
                return;
            },
            13 => {
                if (receive(id, frame)) |value| {
                    setValue(frame, value);
                } else {
                    slot.pending = true;
                    blocked += 1;
                    save(slot, frame, .receive);
                    try proc.checkStack();
                    if (!relay(id, frame)) leave(frame);
                }
                return;
            },
            10 => {
                setValue(frame, draw(id, frame));
                return;
            },
            11, 12 => {
                if (id != 0) {
                    setValue(frame, forbidden());
                    return;
                }
                if (frame.gpr[0] != 0 or frame.gpr[1] != 0 or frame.gpr[2] != 0) {
                    setValue(frame, -22);
                    return;
                }
                yieldToKernel(slot, frame, if (frame.gpr[8] == 11) .present else .input);
                return;
            },
            6 => {
                setValue(frame, list(id, frame));
                return;
            },
            3, 4, 5 => {
                // Solo editor y explorador; explorador exclusivamente RO.
                if ((id != 1 and id != 3) or (id == 3 and frame.gpr[8] == 3 and frame.gpr[2] != 1)) {
                    setValue(frame, forbidden());
                    return;
                }
                if (options.apps_disk) {
                    yieldToKernel(slot,frame,.filesystem);
                    return;
                }
            },
            1 => {
                if (frame.gpr[0] != 1 and id != 1) {
                    setValue(frame, forbidden());
                    return;
                }
                if (options.apps_disk and frame.gpr[0] != 1) {
                    yieldToKernel(slot,frame,.filesystem);
                    return;
                }
            },
            else => {},
        }
    }
    const files = if (options.apps_disk) null else if (id == 1 or id == 3) @as(?sys.Files, .{ .disk = &disk, .table = &slot.p.files }) else null;
    switch (try sys.handleContext(frame, &slot.p.window, files)) {
        .value => {},
        .exit_code => |status| {
            slot.exit = status;
            yieldToKernel(slot, frame, .stopped);
        },
        .exec => return error.AppsUnexpectedExec,
    }
}
pub fn onIrq(frame: *Frame) !void {
    const id = current().*;
    if (id >= slots.len) return error.NoAppsContext;
    const slot = &slots[id];
    if (slot.state != .running or frame.slot != 9 or !protocol.userOrigin(frame.spsr) or !cpu.irqsMasked())
        return error.AppsIrq;
    preemptions += 1;
    expelled = true;
    yieldToKernel(slot, frame, .ready);
}
/// Entrada nueva con un proceso en marcha: si el compositor la espera, cederle el turno.
pub fn onInput(frame: *Frame) void {
    if (slots[0].state != .input) return;
    expelled = true;
    yieldToKernel(&slots[current().*], frame, .ready);
}
fn image(start: *const u8, end: *const u8) []const u8 {
    const ptr: [*]const u8 = @ptrCast(start);
    return ptr[0..@intFromPtr(end) - @intFromPtr(start)];
}
fn prepare(backing: ?*FatStore) !usize {
    boxes = .{};
    if (options.apps_disk) {
        disk = backing orelse return error.NoPersistentVolume;
    } else disk.init();
    for (&slots) |*slot| slot.state = .unused;
    var prepared: usize = 0;
    errdefer for (slots[0..prepared]) |*slot| {
        virtual.discardProcess(&slot.p.branch);
        slot.state = .retired;
    };
    const images = [_][]const u8{
        image(&nano_gui_image, &nano_gui_image_end),
        image(&nano_editor_image, &nano_editor_image_end),
        image(&nano_calculator_image, &nano_calculator_image_end),
        image(&nano_explorer_image, &nano_explorer_image_end),
    };
    var frames: usize = 0;
    for (&slots, images) |*slot, program| {
        try proc.prepare(&slot.p, program, null);
        prepared += 1;
        slot.frame = std.mem.zeroes(Frame);
        fp.reset(&slot.fp);
        slot.frame.elr = slot.p.entry;
        slot.frame.spsr = protocol.user_spsr;
        slot.sp = slot.p.sp;
        slot.state = .ready;
        slot.pending = false;
        slot.audited = 0;
        slot.exit = null;
        slot.fault_esr = 0;
        slot.fault_far = 0;
        if (options.apps_disk) slot.fat_files = .{};
        frames += slot.p.branch.frame_count;
    }
    for (&slots, 0..) |*slot, id| {
        for (slots[0..id]) |*other| {
            for (slot.p.branch.frames[0..slot.p.branch.frame_count]) |pa| {
                for (other.p.branch.frames[0..other.p.branch.frame_count]) |peer_pa| {
                    if (pa == peer_pa) return error.AppsPrivateOverlap;
                }
            }
        }
    }
    return frames;
}
fn closeFiles(slot: *Slot) usize {
    return if (options.apps_disk) disk.closeAll(&slot.fat_files) else slot.p.files.closeAll();
}
fn reap(id: usize) !void {
    const slot = &slots[id];
    const discarded = boxes.retire(id);
    if (id == 0) {
        for (1..star.count) |peer| wake(peer, 0);
    } else wake(0, id);
    const closed = closeFiles(slot);
    const frames = slot.p.branch.frame_count;
    const count = slot.p.branch.count;
    const free = physical.allocator.free_pages + frames;
    virtual.discardProcess(&slot.p.branch);
    try proc.checkRetired(slot.p.branch.mappings[0..count], slot.p.branch.frames[0..frames], free);
    slot.state = .retired;
    fp.reset(&slot.fp);
    reaped += 1;
    if (slot.exit == null) uart.alert();
    uart.write("APPS: reap id=");
    uart.writeDecimal(id + 1);
    uart.write(" frames=");
    uart.writeDecimal(frames);
    uart.write(" closed=");
    uart.writeDecimal(closed);
    uart.write(" dropped=");
    uart.writeDecimal(discarded);
    if (slot.exit) |exit| {
        uart.write(" exit=");
        uart.writeDecimal(exit);
    } else {
        faults += 1;
        uart.write(" esr=");
        uart.writeHex(slot.fault_esr);
        uart.write(" far=");
        uart.writeHex(slot.fault_far);
    }
    uart.write("\n");
}
/// Con la rama de `id` publicada: sus hojas son las suyas, y ni dispositivos,
/// ni DMA, ni marcos de otros procesos son accesibles desde EL0.
fn auditSlot(id: usize, hardware: []const u64) !void {
    const slot = &slots[id];
    try proc.checkMaps(&slot.p);
    try proc.denied(virtual.shared_va);
    for (hardware) |pa| try proc.denied(pa);
    if (options.apps_disk) {
        try proc.denied(disk.device.base);
        try proc.denied(disk.device.dma);
    }
    for (&slots, 0..) |*other, peer| {
        if (peer == id or other.state == .retired) continue;
        for (other.p.branch.frames[0..other.p.branch.frame_count]) |pa| try proc.denied(pa);
    }
}
/// Devuelve el proceso que salió de EL0: con un relevo directo no es `id`.
fn resumeSlot(id: usize, hardware: []const u64) !usize {
    var slot = &slots[id];
    var last = id;
    try virtual.activateProcess(&slot.p.branch);
    defer virtual.deactivateProcess(&slots[last].p.branch) catch unreachable;
    if (audit.every_time or slot.audited != virtual.epoch) {
        try auditSlot(id, hardware);
        slot.audited = virtual.epoch;
    }
    if (slot.pending) {
        const value = receive(id, &slot.frame) orelse return error.AppsSpuriousWake;
        setValue(&slot.frame, value);
        slot.pending = false;
    }
    const old_sp = cpu.nano_read_sp_el0();
    slot.state = .running;
    current().* = id;
    fp.activate(&slot.fp);
    const result = nano_resume_user(&slot.frame, slot.sp);
    last = current().*;
    slot = &slots[last];
    current().* = nobody;
    if (result != 1 or slot.state == .running or cpu.nano_read_current_el() != 1 or
        !cpu.irqsMasked() or cpu.nano_read_sp_el0() != old_sp) return error.AppsReturn;
    switches += 1;
    // La rama sigue activa y las IRQ enmascaradas; ya no estamos en el vector.
    // No ejecutar I/O en onSync ni conservar punteros a EL0 entre contextos.
    if (options.apps_disk and slot.state == .filesystem) {
        const reply = file_abi.dispatchFiles(slot.frame.gpr[8], slot.frame.gpr[0..6].*, &slot.p.window,disk,&slot.fat_files);
        const value = switch (reply) {
            .value => |value| value,
            else => return error.AppsFileReply,
        };
        fs_calls += 1;
        switch (value) {
            -13 => fs_denied += 1,
            -14 => fs_fault += 1,
            -28,-90 => fs_range += 1,
            else => {},
        }
        setValue(&slot.frame,value);
        slot.state = .ready;
    }
    try proc.checkStack();
    return last;
}
fn logRegion(r:raster.Region) void {
    uart.writeDecimal(r.x);uart.write(",");uart.writeDecimal(r.y);uart.write(",");
    uart.writeDecimal(r.w);uart.write(",");uart.writeDecimal(r.h);
}
fn present(gpu: *gpu_driver.Gpu) !u64 {
    const r = target.bounds() orelse return 0;
    var bytes:u64=0;
    const cmd_before = gpu.commands;
    for (target.regions[0..target.region_count]) |region| {
        bytes += @as(u64,region.w)*region.h*4;
        var strips = pending.Strips{ .rest = region };
        while (strips.next()) |strip| {
            const start = if(options.gpu_benchmark) cpu.nano_timer_counter() else 0;
            target.paint(strip);
            const painted = if(options.gpu_benchmark) cpu.nano_timer_counter() else 0;
            // Al volver, la GPU ya ha copiado la franja y se puede reutilizar.
            try gpu.transfer(strip, strip.y);
            if (options.gpu_benchmark) {
                graphics_stats.raster_ticks += painted -% start;
                graphics_stats.transfer_ticks += cpu.nano_timer_counter() -% painted;
            }
        }
    }
    const flush_start = if(options.gpu_benchmark) cpu.nano_timer_counter() else 0;
    // Transferir primero todas las franjas, publicar después una sola vez.
    try gpu.flush(r);
    const flush_ticks = if(options.gpu_benchmark) cpu.nano_timer_counter() -% flush_start else 0;
    if (options.input_benchmark) events.presented();
    frame_num += 1;
    if(options.gpu_benchmark) {
        uart.write("GPU FRAME seq=");uart.writeDecimal(frame_num);
        uart.write(" batches=");uart.writeDecimal(graphics_stats.batches);
        uart.write(" draws=");uart.writeDecimal(graphics_stats.draws);
        uart.write(" fill_pixels=");uart.writeDecimal(graphics_stats.pixels);
        uart.write(" raster_ticks=");uart.writeDecimal(graphics_stats.raster_ticks);
        uart.write(" transfer_ticks=");uart.writeDecimal(graphics_stats.transfer_ticks);
        uart.write(" flush_ticks=");uart.writeDecimal(flush_ticks);
        uart.write(" commands=");uart.writeDecimal(gpu.commands-cmd_before);
        uart.write(" bytes=");uart.writeDecimal(bytes);
        uart.write(" flush_pixels=");uart.writeDecimal(@as(u64,r.w)*r.h);
        uart.write(" regions=");
        for(target.regions[0..target.region_count],0..) |item,i| { if(i!=0) uart.write(";");logRegion(item); }
        uart.write("\n");
        graphics_stats=.{};
    }
    target.clear();
    uart.write("APPS: frame=");uart.writeDecimal(frame_num);
    uart.write(" rect=");logRegion(r);
    uart.write(" bytes=");uart.writeDecimal(bytes);
    uart.write("\n");
    return frame_num;
}
pub fn run(frame: *pending.Frame, gpu: *gpu_driver.Gpu, keyboard: *input.Input, mouse: *input.Input, hardware: []const u64, backing: ?*FatStore) !void {
    if (!cpu.irqsMasked() or gpu.width != abi.width or gpu.height != abi.height) return error.AppsInitialState;
    target = frame;
    if(options.gpu_benchmark) uart.write(if(options.gpu_optimized) "GPU: optimized=1\n" else "GPU: optimized=0\n");
    const initial = physical.allocator.free_pages;
    const frames = try prepare(backing);
    defer for (&slots) |*slot| {
        if (slot.state != .retired and slot.state != .unused) {
            _ = closeFiles(slot);
            virtual.discardProcess(&slot.p.branch);
        }
    };
    if (physical.allocator.free_pages + frames != initial) return error.AppsAccounting;
    uart.write("APPS: contexts=4 private_pages=");
    uart.writeDecimal(frames);
    uart.write(" mailbox=");
    uart.writeDecimal(@sizeOf(star.Star));
    uart.write(" free=");
    uart.writeDecimal(physical.allocator.free_pages);
    uart.write("\n");
    var turns = Turns{};
    var prefer_mouse = false;
    var shutdown: usize = 0;
    while (reaped < star.count) {
        if (slots[0].state == .input) {
            const others = nextReady(turns.next) != null;
            const event = if (!others) try events.waitEvent(keyboard,mouse,&prefer_mouse) else if (turns.mayFavor()) try events.take(keyboard,mouse,&prefer_mouse) else null;
            if (event) |value| {
                slots[0].frame.gpr[0] = value;
                slots[0].state = .ready;
                turns.grant(0, others);
            }
        }
        const first = nextReady(turns.next) orelse return error.AppsDeadlock;
        turns.begin(first);
        expelled = false;
        const last = try resumeSlot(first,hardware);
        switch (slots[last].state) {
            .present => {
                slots[last].frame.gpr[0] = try present(gpu);
                slots[last].state = .ready;
            },
            .stopped => try reap(last),
            else => {},
        }
        // Sigue quien pidió algo al kernel y ya lo tiene o, si se bloqueó, quien despertó.
        turns.end(if (expelled) null else if (slots[last].state == .ready) last else justWoken(), star.count);
        woken = nobody;
        if (slots[0].state == .retired) {
            shutdown += 1;
            // No depender de cooperación ilimitada tras el cierre del servidor.
            if (shutdown > 16) {
                for (1..star.count) |id| if (slots[id].state != .retired) {
                    slots[id].fault_esr = 0;
                    slots[id].fault_far = 0;
                    try reap(id);
                };
            }
        }
    }
    if (physical.allocator.free_pages != initial or slots[0].exit != @as(?u8,0) or frame_num == 0)
        return error.AppsResult;
    uart.write("APPS: private_restored=");
    uart.writeDecimal(initial);
    uart.write(" messages=");
    uart.writeDecimal(messages);
    uart.write(" blocked=");
    uart.writeDecimal(blocked);
    uart.write(" switches=");
    uart.writeDecimal(switches);
    uart.write(" preemptions=");
    uart.writeDecimal(preemptions);
    uart.write(" denied=");
    uart.writeDecimal(denied);
    uart.write(" bad_ptr=");
    uart.writeDecimal(bad_ptr);
    uart.write(" faults=");
    uart.writeDecimal(faults);
    uart.write(" files=");
    uart.writeDecimal(if (options.apps_disk) disk.vol.count else disk.count());
    uart.write("\n");
    if (options.apps_disk) {
        uart.write("PERSIST: vfs_calls=");
        uart.writeDecimal(fs_calls);
        uart.write(" denied=");
        uart.writeDecimal(fs_denied);
        uart.write(" fault=");
        uart.writeDecimal(fs_fault);
        uart.write(" range=");
        uart.writeDecimal(fs_range);
        uart.write("\n");
    }
}
