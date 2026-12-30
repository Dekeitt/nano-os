//! Coordinador EL1 fijo de dos ELF: una rama publicada, dos contextos vivos.
//! Las excepciones solo guardan estado/deciden; liberar o conmutar en EL1.
const mailbox = @import("mailbox.zig");
const proc = @import("../user/process.zig");
const elf = @import("../user/elf.zig");
const protocol = @import("../user/protocol.zig");
const virtual = @import("../memory/virtual.zig");
const physical = @import("../memory/physical.zig");
const paging = @import("../memory/paging.zig");
const cpu = @import("../arch/aarch64/cpu.zig");
const Frame = @import("../arch/aarch64/context.zig").Frame;
const fp = @import("../arch/aarch64/fp.zig");
const direct = @import("direct.zig");
const sys = @import("../syscall/kernel.zig");
const abi = @import("../syscall/abi.zig");
const uart = @import("../drivers/pl011.zig");
const vfs = @import("../fs/vfs.zig");
const timer = @import("../drivers/generic_timer.zig");
const std = @import("std");
const audit = @import("../audit.zig");
const zero_page = @import("../memory/zero_page.zig");

extern fn nano_resume_user(*const Frame, u64) u64;
extern fn nano_user_return() void;
extern const nano_ipc_image: u8;
extern const nano_ipc_image_end: u8;

const State = enum { unused, ready, running, blocked, stopped, retired };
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
};
var slots: [2]Slot = undefined;
var boxes: mailbox.Mailboxes = undefined;
var disk: vfs.Store = undefined;
// Centinela en vez de opcional: se lee dos veces en cada excepción.
const nobody = std.math.maxInt(usize);
var active: usize = nobody;
var shared: ?u64 = null;
var switches: usize = 0;
var blocks: usize = 0;
var preemptions: usize = 0;
var delivered: usize = 0; // mensajes sin buzón
var relayed: usize = 0; // cambios sin coordinador
var revocations: usize = 0;

fn current() *volatile usize {
    return &active;
}
pub fn isActive() bool {
    return current().* != nobody;
}

fn code(err: mailbox.Error) i64 {
    return switch (err) {
        error.Invalid => -22,
        error.Access => -13,
        error.Closed => -32,
        error.Full => -11,
        error.TooLarge => -90,
    };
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
fn wake(id: usize) void {
    if (slots[id].state == .blocked) slots[id].state = .ready;
}
/// Peer vivo y bloqueado en receive: su cola está vacía, así que copiar directo
/// a su destino conserva el orden FIFO, y su capacidad ya se validó (1..64).
fn sendDirect(id: usize, frame: *const Frame) bool {
    const peer = &slots[1 - id];
    const len = frame.gpr[2];
    if (frame.gpr[0] != 2 - id or peer.state != .blocked or len == 0 or len > peer.frame.gpr[1] or
        !direct.deliver(&slots[id].p.window, frame.gpr[1], peer, peer.frame.gpr[0], @intCast(len))) return false;
    peer.frame.gpr[0] = len;
    peer.pending = false;
    peer.state = .ready;
    delivered += 1;
    return true;
}
fn send(id: usize, frame: *Frame) i64 {
    if (sendDirect(id, frame)) return @intCast(frame.gpr[2]);
    const dest = frame.gpr[0];
    const len = frame.gpr[2];
    boxes.canSend(id, dest, len) catch |err| return code(err);
    var buffer: [mailbox.max_message]u8 align(16) = undefined;
    const bytes = buffer[0..@intCast(len)];
    slots[id].p.window.copyFromUser(frame.gpr[1], bytes) catch return -14;
    boxes.send(id, dest, bytes) catch unreachable;
    wake(@intCast(dest - 1));
    return @intCast(len);
}
/// Null solo indica cola vacía y espera solicitada. Validar destino también
/// antes del bloqueo; volver a validar bajo la rama receptora al despertar.
fn receive(id: usize, frame: *const Frame) ?i64 {
    const address = frame.gpr[0];
    const cap = frame.gpr[1];
    const flags = frame.gpr[2];
    if (flags > 1 or cap == 0) return -22;
    if (cap > mailbox.max_message) return -90;
    const bytes = boxes.peek(id, cap) catch |err| return code(err);
    // copyToUser validates the entire requested capacity before copying.
    // Empty queues must still validate before returning EAGAIN or blocking.
    if (bytes) |msg| {
        slots[id].p.window.copyToUser(address, msg, @intCast(cap)) catch return -14;
        boxes.consume(id);
        return @intCast(msg.len);
    }
    slots[id].p.window.validateToUser(address, @intCast(cap)) catch return -14;
    if (flags == 0) return -11;
    if (slots[1 - id].state == .blocked) return -35; // impedir interbloqueo de dos extremos
    return null;
}
pub fn onSync(frame: *Frame) !void {
    const id = current().*;
    if (id >= slots.len) return error.NoIpcContext;
    const slot = &slots[id];
    if (slot.state != .running or frame.slot != 8 or !protocol.userOrigin(frame.spsr) or !cpu.irqsMasked())
        return error.InvalidIpcOrigin;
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
            9 => {
                if (receive(id, frame)) |result| {
                    setValue(frame, result);
                } else {
                    slot.pending = true;
                    blocks += 1;
                    save(slot, frame, .blocked);
                    try proc.checkStack();
                    if (direct.handoff(slot, &slots[1 - id], frame)) {
                        switches += 1;
                        relayed += 1;
                        current().* = 1 - id;
                    } else leave(frame);
                }
                return;
            },
            else => {},
        }
    }
    switch (try sys.handleContext(frame, &slot.p.window, sys.Files{ .disk = &disk, .table = &slot.p.files })) {
        .value => {},
        .exit_code => |status| {
            slot.exit = status;
            yieldToKernel(slot, frame, .stopped);
        },
        .exec => return error.IpcUnexpectedExec,
    }
}
pub fn onIrq(frame: *Frame) !void {
    const id = current().*;
    if (id >= slots.len) return error.NoIpcContext;
    const slot = &slots[id];
    if (slot.state != .running or frame.slot != 9 or !protocol.userOrigin(frame.spsr) or !cpu.irqsMasked())
        return error.InvalidIpcIrq;
    preemptions += 1;
    // Nadie más puede correr: volver al mismo contexto, como tras una syscall.
    // En Debug todo pasa por el coordinador, que audita cada vuelta.
    if (!audit.every_time and slots[1 - id].state != .ready) return proc.checkStack();
    yieldToKernel(slot, frame, .ready);
}

fn checkShared(id: usize) !void {
    const va = virtual.shared_va;
    if (shared) |pa| {
        const read = cpu.nano_translate_user_read(va);
        const write = cpu.nano_translate_user_write(va);
        if (read & 1 != 0 or read & paging.address_mask != pa or
            (if (id == 0) write & 1 != 0 or write & paging.address_mask != pa else write & 1 == 0) or
            !virtual.matchesUserPage(va, pa, if (id == 0) .user_data else .user_rodata))
            return error.SharedPermissions;
        try proc.denied(pa);
    } else {
        try proc.denied(va);
    }
}

/// Todos los espacios desconectados. Revocar ambas hojas antes de limpiar
/// el único dueño físico. Incluso el peer vivo pierde esta capacidad.
fn revoke() !void {
    const pa = shared orelse return;
    for (&slots, 0..) |*slot, i| try virtual.unmapShared(&slot.p.branch, pa, i == 0);
    const bytes: *paging.Table = @ptrFromInt(pa);
    @memset(bytes, 0);
    try physical.allocator.free(pa);
    if (physical.allocator.state(pa) != .free) return error.SharedFrameLeak;
    if (!zero_page.isZero(@ptrCast(@alignCast(bytes)))) return error.SharedNotScrubbed;
    shared = null;
    revocations += 1;
}
fn reap(id: usize) !void {
    const slot = &slots[id];
    try revoke();
    const dropped = boxes.retire(id);
    wake(1 - id);
    const closed = slot.p.files.closeAll();
    const frames = slot.p.branch.frame_count;
    const count = slot.p.branch.count;
    const free = physical.allocator.free_pages + frames;
    virtual.discardProcess(&slot.p.branch);
    try proc.checkRetired(slot.p.branch.mappings[0..count], slot.p.branch.frames[0..frames], free);
    slot.state = .retired;
    fp.reset(&slot.fp);
    uart.write("IPC: reap id=");
    uart.writeDecimal(id + 1);
    uart.write(" frames=");
    uart.writeDecimal(frames);
    uart.write(" closed=");
    uart.writeDecimal(closed);
    uart.write(" dropped=");
    uart.writeDecimal(dropped);
    uart.write(" free=");
    uart.writeDecimal(physical.allocator.free_pages);
    if (slot.exit) |exit| {
        uart.write(" exit=");
        uart.writeDecimal(exit);
    } else {
        uart.write(" esr=");
        uart.writeHex(slot.fault_esr);
        uart.write(" far=");
        uart.writeHex(slot.fault_far);
    }
    uart.write("\n");
}

/// Con la rama de `id` publicada: sus hojas son las suyas y nada más se ve.
fn auditSlot(id: usize) !void {
    const slot = &slots[id];
    try proc.checkMaps(&slot.p);
    try checkShared(id);
    // Mismo VA, PA privadas distintas. No exponer ni los alias del peer.
    const other = &slots[1 - id];
    if (other.state != .retired) {
        for (other.p.branch.frames[0..other.p.branch.frame_count]) |pa| try proc.denied(pa);
    }
}

/// Devuelve el proceso que salió de EL0: con un relevo directo no es `id`.
fn resumeSlot(id: usize) !usize {
    const slot = &slots[id];
    var last = id;
    try virtual.activateProcess(&slot.p.branch);
    defer virtual.deactivateProcess(&slots[last].p.branch) catch unreachable;
    if (audit.every_time or slot.audited != virtual.epoch) {
        try auditSlot(id);
        slot.audited = virtual.epoch;
    }
    if (slot.pending) {
        const result = receive(id, &slot.frame) orelse return error.SpuriousIpcWake;
        setValue(&slot.frame, result);
        slot.pending = false;
    }
    const saved_sp = cpu.nano_read_sp_el0();
    slot.state = .running;
    current().* = id;
    fp.activate(&slot.fp);
    const result = nano_resume_user(&slot.frame, slot.sp);
    last = current().*;
    current().* = nobody;
    if (result != 1 or slots[last].state == .running or cpu.nano_read_current_el() != 1 or
        !cpu.irqsMasked() or cpu.nano_read_sp_el0() != saved_sp) return error.IpcBadReturn;
    switches += 1;
    try proc.checkStack();
    return last;
}

fn prepare(image: []const u8, mode: u64) !void {
    boxes = .{};
    disk.init();
    for (&slots) |*slot| slot.state = .unused;
    var prepared: usize = 0;
    errdefer for (slots[0..prepared]) |*slot| virtual.discardProcess(&slot.p.branch);
    for (&slots, 0..) |*slot, id| {
        try proc.prepare(&slot.p, image, null);
        prepared += 1;
        slot.frame = std.mem.zeroes(Frame);
        fp.reset(&slot.fp);
        slot.frame.gpr[0] = id + 1;
        slot.frame.gpr[1] = mode;
        slot.frame.elr = slot.p.entry;
        slot.frame.spsr = protocol.user_spsr;
        slot.sp = slot.p.sp;
        slot.state = .ready;
        slot.pending = false;
        slot.audited = 0;
        slot.exit = null;
        slot.fault_esr = 0;
        slot.fault_far = 0;
    }
    for (slots[0].p.branch.frames[0..slots[0].p.branch.frame_count]) |first| {
        for (slots[1].p.branch.frames[0..slots[1].p.branch.frame_count]) |second| {
            if (first == second) return error.PrivateFrameOverlap;
        }
    }
    const pa = physical.allocator.allocate() orelse return error.OutOfMemory;
    errdefer physical.allocator.free(pa) catch unreachable;
    if (!virtual.isWritableIdentityFrame(pa)) return error.InvalidSharedFrame;
    const table: *paging.Table = @ptrFromInt(pa);
    @memset(table, 0);
    try virtual.mapShared(&slots[0].p.branch, pa, true);
    errdefer virtual.unmapShared(&slots[0].p.branch, pa, true) catch unreachable;
    try virtual.mapShared(&slots[1].p.branch, pa, false);
    shared = pa;
}

fn session(image: []const u8, mode: u64) !void {
    const initial = physical.allocator.free_pages;
    switches = 0;
    blocks = 0;
    preemptions = 0;
    delivered = 0;
    relayed = 0;
    revocations = 0;
    try prepare(image, mode);
    const frames = slots[0].p.branch.frame_count + slots[1].p.branch.frame_count + 1;
    if (physical.allocator.free_pages + frames != initial) return error.IpcAccounting;
    uart.write("IPC: session mode=");
    uart.writeDecimal(mode);
    uart.write(" frames=");
    uart.writeDecimal(frames);
    uart.write(" free=");
    uart.writeDecimal(physical.allocator.free_pages);
    uart.write(" mailbox=");
    uart.writeDecimal(@sizeOf(mailbox.Mailboxes));
    uart.write(" context=");
    uart.writeDecimal(@sizeOf(Slot));
    uart.write("\n");
    var next: usize = 0;
    while (slots[0].state != .retired or slots[1].state != .retired) {
        if (slots[next].state != .ready) next = 1 - next;
        if (slots[next].state != .ready or switches >= 256) return error.IpcDeadlock;
        const last = try resumeSlot(next);
        if (slots[last].state == .stopped) try reap(last);
        next = 1 - next;
    }
    if (shared != null or physical.allocator.free_pages != initial or blocks == 0 or preemptions < 2 or revocations != 1 or
        slots[0].exit != @as(?u8, 21)) return error.IpcSessionResult;
    if (mode == 0) {
        if (slots[1].exit != @as(?u8, 22)) return error.IpcStatus;
    } else {
        const esr = slots[1].fault_esr;
        if (slots[1].exit != null or esr >> 26 & 0x3f != 0x24 or esr & 0x3f != 15 or
            esr & 0x40 == 0 or slots[1].fault_far != virtual.shared_va) return error.IpcExpectedFault;
    }
    uart.write("IPC: restored=");
    uart.writeDecimal(initial);
    uart.write(" switches=");
    uart.writeDecimal(switches);
    uart.write(" blocked=");
    uart.writeDecimal(blocks);
    uart.write(" preemptions=");
    uart.writeDecimal(preemptions);
    uart.write(" revoked=");
    uart.writeDecimal(revocations);
    uart.write("\nIPC: direct=");
    uart.writeDecimal(delivered);
    uart.write(" relayed=");
    uart.writeDecimal(relayed);
    uart.write("\n");
}

pub fn run() !void {
    if (!cpu.irqsMasked() or isActive()) return error.IpcInitialState;
    proc.bootCanary().* = proc.canary_value;
    const ptr: [*]const u8 = @ptrCast(&nano_ipc_image);
    const image = ptr[0..@intFromPtr(&nano_ipc_image_end) - @intFromPtr(&nano_ipc_image)];
    try session(image, 0);
    try session(image, 1);
    uart.write("NANO_IPC_OK\n");
    const tick = timer.ticks();
    cpu.nano_enable_irq();
    while (timer.ticks() == tick) cpu.nano_wait_irq();
    uart.write("NANO_IPC_TIMER_OK\n");
}
