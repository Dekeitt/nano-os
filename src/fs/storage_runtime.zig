//! Perfil de almacenamiento: un ELF en EL0, I/O de disco fuera de excepción.
//! Reutiliza ABI VFS (syscalls 3..6) con backend FAT16; UART bloqueante por IRQ de RX.
const error_name = @import("../error_name.zig");
const std = @import("std");
const options = @import("boot_options");
const block = @import("../drivers/virtio_block.zig");
const fat_vfs = @import("fat_vfs.zig");
const proc = @import("../user/process.zig");
const elf = @import("../user/elf.zig");
const protocol = @import("../user/protocol.zig");
const virtual = @import("../memory/virtual.zig");
const physical = @import("../memory/physical.zig");
const cpu = @import("../arch/aarch64/cpu.zig");
const Frame = @import("../arch/aarch64/context.zig").Frame;
const fp = @import("../arch/aarch64/fp.zig");
const sys = @import("../syscall/kernel.zig");
const abi = @import("../syscall/abi.zig");
const uart = @import("../drivers/pl011.zig");
const timer = @import("../drivers/generic_timer.zig");

extern const nano_storage_image: u8;
extern const nano_storage_image_end: u8;
extern fn nano_resume_user(*const Frame,u64) u64;
extern fn nano_user_return() void;
const Store = fat_vfs.Store(block.Block);
const Action = enum { running, syscall, fault };
var p: proc.Process = undefined;
var saved: Frame align(16) = undefined;
var saved_fp: fp.State = .{};
var sp: u64 = 0;
var active: bool = false;
var action: Action = .fault;
var disk: Store = undefined;
var handles: fat_vfs.Table = .{};
var bounce: block.Sector = undefined;

fn flag() *volatile bool {
    return &active;
}
pub fn isActive() bool {
    return flag().*;
}
pub fn onSync(frame: *Frame) !void {
    if (!isActive() or action != .running or frame.slot != 8 or !protocol.userOrigin(frame.spsr) or !cpu.irqsMasked())
        return error.StorageOrigin;
    saved = frame.*;
    sp = cpu.nano_read_sp_el0();
    action = if (sys.isSvc(frame, &p.window))
        .syscall else .fault;
    frame.elr = @intFromPtr(&nano_user_return);
    frame.spsr = 0x3c5;
}
pub fn onIrq(frame: *const Frame) !void {
    if (!isActive() or action != .running or frame.slot != 9 or !protocol.userOrigin(frame.spsr) or !cpu.irqsMasked())
        return error.StorageIrq;
}
fn input(address: u64, cap: u64) i64 {
    if (cap > 256) return -90;
    if (cap == 0) return 0;
    const dest = bounce[0..@intCast(cap)];
    p.window.validateToUser(address,dest.len) catch return -14;
    var n = uart.readAvailable(dest);
    while (n == 0) : (n = uart.readAvailable(dest)) {
        uart.waitReadable(); // despierta con el byte, no con el siguiente tick
        cpu.nano_enable_irq(); // atender el reloj si fue quien despertó
        cpu.nano_mask_all();
    }
    p.window.copyToUser(address,dest[0..n],dest.len) catch unreachable;
    return @intCast(n);
}
fn list(index: u64,address: u64,cap: u64) i64 {
    if (cap > 32) return -90;
    const name = disk.nameAt(index) orelse return 0;
    if (name.len > cap) return -90;
    p.window.copyToUser(address,name,@intCast(cap)) catch return -14;
    return @intCast(name.len);
}
fn dispatch() abi.Reply {
    if (saved.esr & 0xffff != 0) return .{.value=-38};
    const args = saved.gpr[0..6].*;
    const number = saved.gpr[8];
    if (number == 5 and args[0] == 0) return .{.value=input(args[1],args[2])};
    if (number == 6) return .{.value=list(args[0],args[1],args[2])};
    return abi.dispatchFiles(number,args,&p.window,&disk,&handles);
}
fn session(initial: usize, dma: u64, base: usize) !void {
    const ptr: [*]const u8 = @ptrCast(&nano_storage_image);
    try proc.prepare(&p,ptr[0..@intFromPtr(&nano_storage_image_end)-@intFromPtr(ptr)],null);
    var owned = true;
    defer if (owned) virtual.discardProcess(&p.branch);
    try virtual.activateProcess(&p.branch);
    var attached = true;
    defer if (attached) virtual.deactivateProcess(&p.branch) catch unreachable;
    try proc.checkMaps(&p);
    try proc.denied(dma);
    try proc.denied(base);
    const count = p.branch.count;
    const frames = p.branch.frame_count;
    if (physical.allocator.free_pages + frames != initial) return error.StorageAccounting;
    uart.write("STORAGE: isolated pages=");
    uart.writeDecimal(frames);
    uart.write(" free=");
    uart.writeDecimal(physical.allocator.free_pages);
    uart.write("\n");
    handles = .{};
    saved = std.mem.zeroes(Frame);
    fp.reset(&saved_fp);
    defer fp.reset(&saved_fp);
    saved.elr = p.entry;
    saved.spsr = protocol.user_spsr;
    sp = p.sp;
    var status: ?u8 = null;
    while (true) {
        try proc.checkStack();
        const old_sp = cpu.nano_read_sp_el0();
        action = .running;
        flag().* = true;
        fp.activate(&saved_fp);
        const result = nano_resume_user(&saved,sp);
        flag().* = false;
        if (result != 1 or !cpu.irqsMasked() or cpu.nano_read_sp_el0() != old_sp or action == .running)
            return error.StorageReturn;
        if (action == .fault) break;
        switch (dispatch()) {
            .value => |value| saved.gpr[0] = @bitCast(value),
            .exit_code => |code| {
                status = code;
                break;
            },
            .exec => return error.StorageExec,
        }
    }
    const closed = disk.closeAll(&handles);
    try virtual.deactivateProcess(&p.branch);
    attached = false;
    virtual.discardProcess(&p.branch);
    owned = false;
    try proc.checkRetired(p.branch.mappings[0..count],p.branch.frames[0..frames],initial);
    uart.write("STORAGE: process_reaped=");
    uart.writeDecimal(frames);
    uart.write(" closed=");
    uart.writeDecimal(closed);
    uart.write("\n");
    if (status != @as(?u8,0)) return error.StorageUserFailed;
}
fn scrub(pa: u64) void {
    const memory: *[4096]u8 = @ptrFromInt(pa);
    @memset(memory,0);
}
pub fn run() !void {
    cpu.nano_mask_all();
    proc.bootCanary().* = proc.canary_value;
    const base = try block.find();
    const initial = physical.allocator.free_pages;
    const dma = physical.allocator.allocate() orelse return error.StorageRam;
    var owned = true;
    var safe = true;
    defer if (owned and safe) physical.allocator.free(dma) catch unreachable;
    if (!virtual.isWritableIdentityFrame(dma)) return error.StorageFrame;
    try proc.denied(dma);
    try proc.denied(base);
    var dev = block.Block{.base=base,.dma=dma};
    safe = false;
    defer if (owned and !safe) {
        if (dev.reset()) |_| {
            scrub(dma);
            safe = true;
        } else |_| {} // fail-stop: no devolver DMA posiblemente activo al PMM
    };
    try dev.configure();
    const free = physical.allocator.free_pages;
    if (free+1 != initial) return error.StorageAccounting;
    uart.write("STORAGE: capacity=");
    uart.writeDecimal(dev.capacity);
    uart.write(" ro=");
    uart.writeDecimal(@intFromBool(dev.read_only));
    uart.write(" initial=");
    uart.writeDecimal(initial);
    uart.write(" free=");
    uart.writeDecimal(free);
    uart.write("\n");
    // Rango inválido: no hace submit/DMA ni modifica estado.
    if (dev.readSector(dev.capacity,&bounce)) |_| {
        return error.StorageRangeAccepted;
    } else |err| if (err != error.OutOfRange) return err;
    if (dev.writeSector(dev.capacity,&bounce)) |_| {
        return error.StorageRangeAccepted;
    } else |err| if (err != error.OutOfRange) return err;
    if (dev.reads != 0 or dev.writes != 0) return error.StorageRangeAccounting;
    uart.write("STORAGE: range_reject=2\n");
    if (options.storage_benchmark) try @import("storage_bench.zig").run(&dev);
    disk = .{.device=&dev};
    var rejected = false;
    if (disk.mount()) |_| {
        uart.write("STORAGE: FAT16 clusters=");
        uart.writeDecimal(disk.vol.geometry.clusters);
        uart.write(" files=");
        uart.writeDecimal(disk.vol.count);
        uart.write("\n");
        try session(free,dma,base);
    } else |err| {
        rejected = true;
        uart.write("STORAGE: mount rejected=");
        uart.write(error_name.of(@as(error_name.Disk, err)));
        uart.write("\n");
        if (dev.writes != 0 or dev.flushes != 0) return error.StorageRejectWrite;
    }
    try dev.reset();
    safe = true;
    scrub(dma);
    try physical.allocator.free(dma);
    owned = false;
    if (physical.allocator.free_pages != initial or physical.allocator.state(dma) != .free)
        return error.StorageLeak;
    uart.write("STORAGE: restored=");
    uart.writeDecimal(initial);
    uart.write(" reads=");
    uart.writeDecimal(dev.reads);
    uart.write(" writes=");
    uart.writeDecimal(dev.writes);
    uart.write(" flushes=");
    uart.writeDecimal(dev.flushes);
    uart.write("\n");
    uart.write(if (rejected) "NANO_STORAGE_REJECT_OK\n" else "NANO_STORAGE_OK\n");
    const tick = timer.ticks();
    cpu.nano_enable_irq();
    while (timer.ticks() == tick) cpu.nano_wait_irq();
    uart.write("NANO_STORAGE_TIMER_OK\n");
}
