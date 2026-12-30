//! Un único proceso EL0 activo, imagen ELF en memoria, salida/aborto y reaper.
const elf = @import("elf.zig");
const paging = @import("../memory/paging.zig");
const virtual = @import("../memory/virtual.zig");
const physical = @import("../memory/physical.zig");
const cpu = @import("../arch/aarch64/cpu.zig");
const Frame = @import("../arch/aarch64/context.zig").Frame;
const uart = @import("../drivers/pl011.zig");
const timer = @import("../drivers/generic_timer.zig");
const scheduler = @import("../scheduler/kernel.zig");
const protocol = @import("protocol.zig");
const sys = @import("../syscall/kernel.zig");
const vfs = @import("../fs/vfs.zig");
const std = @import("std");
const zero_page = @import("../memory/zero_page.zig");

extern const nano_shell_image: u8;
extern const nano_shell_image_end: u8;
extern const nano_demo_image: u8;
extern const nano_demo_image_end: u8;
extern const nano_process_image: u8;
extern const nano_process_image_end: u8;
extern fn nano_enter_user(u64, u64, u64, u64, u64, u64, u64, u64) u64;
extern fn nano_user_return() void;
extern var __stack_bottom: u8;
pub const canary_value: u64 = 0x4e414e4f5354414b;

pub fn bootCanary() *volatile u64 {
    return @ptrFromInt(@intFromPtr(&__stack_bottom));
}

pub fn checkStack() !void {
    if (bootCanary().* != canary_value or cpu.nano_read_sp() < @intFromPtr(&__stack_bottom) + 256)
        return error.ProcessBootStack;
}

comptime {
    if (elf.page_size != paging.page_size or elf.image_base != paging.user_code_va or
        elf.stack_va != paging.process_stack_va or elf.guard_va != paging.process_guard_va or
        elf.stack_top != paging.process_stack_top or elf.max_pages != paging.process_max_image_pages) @compileError("geometria ELF/MMU incompatible");
}

const Fault = struct { esr: u64, pc: u64, far: u64 };
const Completion = union(enum) { exited: u8, fault: Fault, exec: void };
const Role = enum { probe, shell, demo };
const State = enum { ready, running, stopped };
pub const Process = struct {
    branch: paging.ProcessBranch,
    window: sys.Window,
    files: vfs.Table,
    entry: u64,
    sp: u64, // inicial; por encima solo hay datos del proceso
    role: Role = .probe,
    state: State = .ready,
    completion: ?Completion = null,
    irqs: u64 = 0,
};

// Un solo dueño explícito, evitando grandes copias de estructuras y
// error unions en la pila EL1, especialmente en Debug.
var process_slot: Process = undefined;
var ramdisk: vfs.Store = undefined;
var active: ?*Process = null;
fn currentSlot() *volatile ?*Process {
    return &active;
}
pub fn isActive() bool {
    return currentSlot().* != null;
}

fn finish(process: *Process, frame: *Frame, completion: Completion) void {
    process.completion = completion;
    process.state = .stopped;
    // No confiar en ninguna dirección de retorno aportada por EL0.
    frame.elr = @intFromPtr(&nano_user_return);
    frame.spsr = 0x3c5;
}

pub fn onSync(frame: *Frame) !void {
    const process = currentSlot().* orelse return error.NoActiveProcess;
    if (process.state != .running or frame.slot != 8 or !cpu.irqsMasked() or !protocol.userOrigin(frame.spsr))
        return error.InvalidProcessOrigin;
    // El SP_EL0 es controlado por el usuario; no se desreferencia en EL1.
    // Una excepción sincrónica distinta de SVC mata el proceso, no el kernel.
    if (sys.isSvc(frame, &process.window)) {
        switch (try sys.handleContext(frame, &process.window, sys.Files{ .disk = &ramdisk, .table = &process.files, .shell = process.role == .shell })) {
            .value => {},
            .exec => finish(process, frame, .{ .exec = {} }),
            .exit_code => |status| finish(process, frame, .{ .exited = status }),
        }
    } else {
        finish(process, frame, .{ .fault = .{ .esr = frame.esr, .pc = frame.elr, .far = frame.far } });
    }
}
pub fn onIrq(frame: *const Frame) !void {
    const process = currentSlot().* orelse return error.NoActiveProcess;
    if (process.state != .running or frame.slot != 9 or !protocol.userOrigin(frame.spsr))
        return error.InvalidProcessIrq;
    process.irqs += 1;
}

fn kind(k: elf.Kind) paging.Kind {
    return switch (k) { .rx => .user_code, .ro => .user_rodata, .rw => .user_data };
}

pub fn prepare(process: *Process, image: []const u8, budget: ?usize) !void {
    try checkStack();
    if (isActive()) return error.ProcessAlreadyActive;
    if (!cpu.irqsMasked()) return error.ProcessIrqUnmasked;
    const plan = try elf.parse(image); // validar antes de reservar
    var specs: [elf.max_pages]paging.PageSpec = undefined;
    for (plan.pages[0..plan.page_count], 0..) |page, i|
        specs[i] = .{ .va = page.va, .kind = kind(page.kind) };
    for (plan.segments[0..plan.segment_count]) |segment| {
        if (!elf.inPlace(image, segment)) continue;
        const start = @intFromPtr(image.ptr) + segment.offset;
        for (specs[0..plan.page_count]) |*spec| {
            if (spec.va >= segment.va and spec.va < segment.va + segment.memsz) spec.pa = @intCast(start + (spec.va - segment.va));
        }
    }
    const branch = &process.branch;
    try virtual.prepareProcess(branch, specs[0..plan.page_count], budget);
    errdefer virtual.discardProcess(branch);
    for (plan.segments[0..plan.segment_count]) |segment| {
        if (elf.inPlace(image, segment)) continue;
        var copied: usize = 0;
        while (copied < segment.filesz) {
            const va = segment.va + copied;
            const pa = branch.paFor(va) orelse return error.MissingProcessMapping;
            const count = @min(segment.filesz - copied, paging.page_size - va % paging.page_size);
            const dest: [*]u8 = @ptrFromInt(pa);
            @memcpy(dest[0..count], image[segment.offset + copied ..][0..count]);
            copied += count;
        }
    }
    try checkStack();
    try virtual.sealProcess(branch);
    try process.window.initProcess(branch);
    process.files = .{};
    process.entry = plan.entry;
    process.sp = plan.sp;
    process.role = .probe;
    process.state = .ready;
    process.completion = null;
    process.irqs = 0;
}

fn load(process: *Process, image: []const u8, budget: ?usize) !void {
    try prepare(process, image, budget);
    errdefer virtual.discardProcess(&process.branch);
    try virtual.activateProcess(&process.branch);
}

pub fn denied(va: u64) !void {
    if (cpu.nano_translate_user_read(va) & 1 == 0 or cpu.nano_translate_user_write(va) & 1 == 0)
        return error.ProcessAccessAllowed;
}

pub fn checkMaps(process: *const Process) !void {
    for (process.branch.mappings[0..process.branch.count]) |mapping| {
        const read = cpu.nano_translate_user_read(mapping.va());
        const write = cpu.nano_translate_user_write(mapping.va());
        if (!virtual.matchesUserPage(mapping.va(), mapping.pa, mapping.kind) or read & 1 != 0 or
            read & paging.address_mask != mapping.pa or
            (if (mapping.kind == .user_data) write & 1 != 0 or write & paging.address_mask != mapping.pa
                else write & 1 == 0))
            return error.ProcessMapping;
        if (mapping.kind != .user_data and
            (!mapping.sealed or !virtual.isReadOnlyAlias(mapping.pa) or
                cpu.nano_translate_write(mapping.pa) & 1 == 0)) return error.ProcessCodeUnsealed;
        try denied(mapping.pa);
    }
    try denied(elf.guard_va);
    try denied(elf.stack_top);
    try denied(physical.kernel_base);
    try denied(0x08000004);
    try denied(0x09000000);
    try denied(process.branch.frames[0]); // su tabla L3
}

pub fn checkRetired(addresses: []const paging.ImageMapping, frames: []const u64, initial: usize) !void {
    if (physical.allocator.free_pages != initial) return error.ProcessPageLeak;
    for (addresses) |mapping| {
        try denied(mapping.va());
        if (cpu.nano_translate_read(mapping.va()) & 1 == 0) return error.ProcessStillMapped;
        // La imagen del kernel sigue siendo de solo lectura, también para EL1.
        if (mapping.borrowed and (!virtual.isReadOnlyAlias(mapping.pa) or
            cpu.nano_translate_write(mapping.pa) & 1 == 0)) return error.BorrowedPageWritable;
    }
    // El alias se vuelve RW/NX (solo EL1) antes de devolver cada marco.
    for (frames) |pa| {
        if (physical.allocator.state(pa) != .free or !virtual.isWritableIdentityFrame(pa))
            return error.ProcessFrameNotRecovered;
        if (!zero_page.isZero(@ptrFromInt(pa))) return error.ProcessFrameNotScrubbed;
    }
}

fn runOne(image: []const u8, mode: u64, sequence: usize, initial: usize) !void {
    const process = &process_slot;
    try load(process, image, null);
    var attached = true;
    defer _ = process.files.closeAll();
    defer if (attached) virtual.detachProcess(&process.branch) catch unreachable;
    try checkMaps(process);
    const count = process.branch.count;
    const frame_count = process.branch.frame_count;
    if (physical.allocator.free_pages + frame_count != initial or process.files.count() != 0) return error.ProcessAccounting;

    uart.write("PROC: run mode=");
    uart.writeDecimal(mode);
    uart.write(" entry=");
    uart.writeHex(process.entry);
    uart.write(" pages=");
    uart.writeDecimal(count);
    uart.write(" frames=");
    uart.writeDecimal(frame_count);
    uart.write(" free=");
    uart.writeDecimal(physical.allocator.free_pages);
    uart.write("\n");
    const ticks_before = timer.ticks();
    const saved_sp = cpu.nano_read_sp_el0();
    process.state = .running;
    currentSlot().* = process;
    const returned = nano_enter_user(process.entry, process.sp, mode, sequence, 0, 0, 0, 0);
    currentSlot().* = null;
    if (returned != 1 or process.state != .stopped or cpu.nano_read_current_el() != 1 or
        !cpu.irqsMasked() or cpu.nano_read_sp_el0() != saved_sp or timer.ticks() -% ticks_before != process.irqs)
        return error.ProcessReturn;
    const completion = process.completion orelse return error.ProcessNoCompletion;
    // Cierre en EL1 fuera de la excepción, también si EL0 abortó.
    const closed = process.files.closeAll();
    if (closed != (if (mode == 0) @as(usize, 2) else 1) or process.files.count() != 0) {
        uart.write("VFS: unexpected closed=");
        uart.writeDecimal(closed);
        if (completion == .exited) {
            uart.write(" exit=");
            uart.writeDecimal(completion.exited);
        }
        uart.write("\n");
        return error.ProcessFileLeak;
    }
    try virtual.detachProcess(&process.branch);
    attached = false;
    try checkRetired(process.branch.mappings[0..count], process.branch.frames[0..frame_count], initial);
    try checkStack();
    switch (completion) {
        .exec => return error.UnexpectedExec,
        .exited => |status| {
            if (mode != 0 or status != 23 or process.irqs == 0) {
                uart.write("PROC: unexpected exit=");
                uart.writeDecimal(status);
                uart.write("\n");
                return error.ProcessExit;
            }
            uart.write("PROC: exit mode=0 status=23");
        },
        .fault => |fault| {
            const ec = fault.esr >> 26 & 0x3f;
            const status = fault.esr & 0x3f;
            const wnr = fault.esr & 0x40 != 0;
            if (fault.esr & (1 << 25) == 0 or fault.esr & 0x480 != 0 or
                !(switch (mode) {
                    1 => ec == 0x24 and status == 7 and !wnr and fault.far == elf.guard_va,
                    2 => ec == 0x24 and status == 15 and wnr and fault.far == process.entry,
                    3 => blk: {
                        if (ec != 0x20 or status != 15 or fault.pc != fault.far) break :blk false;
                        for (process.branch.mappings[0..count]) |mapping| {
                            if (mapping.kind == .user_data and mapping.va() != elf.stack_va and fault.far == mapping.va())
                                break :blk true;
                        }
                        break :blk false;
                    },
                    4 => ec == 0x24 and status == 15 and !wnr and fault.far == 0x08000004,
                    else => false,
                })) {
                uart.write("PROC: unexpected ESR=");
                uart.writeHex(fault.esr);
                uart.write(" FAR=");
                uart.writeHex(fault.far);
                uart.write("\n");
                return error.ProcessUnexpectedFault;
            }
            uart.write("PROC: fault mode=");
            uart.writeDecimal(mode);
            uart.write(" esr=");
            uart.writeHex(fault.esr);
            uart.write(" pc=");
            uart.writeHex(fault.pc);
            uart.write(" far=");
            uart.writeHex(fault.far);
        },
    }
    uart.write(" irq=");
    uart.writeDecimal(process.irqs);
    uart.write(" restored=");
    uart.writeDecimal(physical.allocator.free_pages);
    uart.write(" unmapped=");
    uart.writeDecimal(count);
    uart.write("\nVFS: reaped mode=");
    uart.writeDecimal(mode);
    uart.write(" closed=");
    uart.writeDecimal(closed);
    uart.write(" remaining=");
    uart.writeDecimal(process.files.count());
    uart.write("\n");
}

pub fn run() !void {
    if (!cpu.irqsMasked() or isActive() or scheduler.current() != 0 or
        scheduler.thread(1).state != .empty or scheduler.thread(2).state != .empty)
        return error.ProcessInitialState;
    bootCanary().* = canary_value;
    ramdisk.init();
    uart.write("VFS: ready files=");
    uart.writeDecimal(ramdisk.count());
    uart.write(" slots=");
    uart.writeDecimal(vfs.max_files);
    uart.write(" fds=");
    uart.writeDecimal(vfs.max_fds);
    uart.write(" capacity=");
    uart.writeDecimal(vfs.max_file_bytes);
    uart.write(" store=");
    uart.writeDecimal(@sizeOf(vfs.Store));
    uart.write(" table=");
    uart.writeDecimal(@sizeOf(vfs.Table));
    uart.write("\n");
    try checkStack();
    const image_ptr: [*]const u8 = @ptrFromInt(@intFromPtr(&nano_process_image));
    const len = @intFromPtr(&nano_process_image_end) - @intFromPtr(&nano_process_image);
    const image = image_ptr[0..len];
    const plan = try elf.parse(image);
    const initial = physical.allocator.free_pages;
    // Truncado y cabecera inválida, ambos sin tocar el PMM ni publicar.
    if (elf.parse(image[0..63])) |_| return error.AcceptedTruncatedELF else |err| {
        if (err != error.InvalidFileSize) return err;
    }
    var header: [64]u8 align(8) = image[0..64].*;
    header[18] = 62;
    if (elf.parse(&header)) |_| return error.AcceptedWrongMachine else |err| {
        if (err != error.InvalidHeader) return err;
    }
    // Inyectar agotamiento en cada reserva real (incluida la tabla).
    const frame_count = plan.page_count + 2;
    for (0..frame_count) |budget| {
        if (load(&process_slot, image, budget)) {
            try virtual.detachProcess(&process_slot.branch);
            return error.AcceptedExhaustion;
        } else |err| {
            if (err != error.OutOfMemory) return err;
        }
        try checkStack();
        if (physical.allocator.free_pages != initial) return error.ProcessRollbackLeak;
        for (plan.pages[0..plan.page_count]) |page| try denied(page.va);
        try denied(elf.stack_va);
    }
    uart.write("PROC: rollback attempts=");
    uart.writeDecimal(frame_count);
    uart.write(" invalid=2 restored=");
    uart.writeDecimal(initial);
    uart.write("\n");
    // Una ejecución normal, cuatro abortos sin recuperar instrucción,
    // otra ejecución normal que comprueba .data y BSS iniciales de nuevo.
    for ([_]u64{ 0, 1, 2, 3, 4, 0 }, 0..) |mode, sequence| try runOne(image, mode, sequence, initial);
    if (ramdisk.count() != 4 or
        !std.mem.eql(u8, try ramdisk.contents("/welcome.txt"), vfs.welcome) or
        !std.mem.eql(u8, try ramdisk.contents("/note.txt"), "Nano file\n") or
        (try ramdisk.contents("/spare")).len != 0) return error.VfsContent;
    const full = try ramdisk.contents("/full.bin");
    if (full.len != vfs.max_file_bytes) return error.VfsContent;
    for (full) |byte| {
        if (byte != 0x5a) return error.VfsContent;
    }
    try checkStack();
    uart.write("NANO_PROCESS_OK\nVFS: final files=");
    uart.writeDecimal(ramdisk.count());
    uart.write(" handles=");
    uart.writeDecimal(process_slot.files.count());
    uart.write(" restored=");
    uart.writeDecimal(physical.allocator.free_pages);
    uart.write("\nNANO_VFS_OK\n");
}

fn embedded(start: *const u8, end: *const u8) []const u8 {
    const ptr: [*]const u8 = @ptrCast(start);
    return ptr[0..@intFromPtr(end) - @intFromPtr(start)];
}

/// Reemplazo secuencial: nunca coexisten dos espacios de usuario publicados.
fn interactiveOne(image: []const u8, role: Role, initial: usize) !Completion {
    const p = &process_slot;
    try load(p, image, null);
    p.role = role;
    var attached = true;
    defer _ = p.files.closeAll();
    defer if (attached) virtual.detachProcess(&p.branch) catch unreachable;
    try checkMaps(p);
    const count = p.branch.count;
    const frames = p.branch.frame_count;
    if (physical.allocator.free_pages + frames != initial) return error.ProcessAccounting;
    uart.write("SHELL: start ");
    uart.write(@tagName(role));
    uart.write(" frames=");
    uart.writeDecimal(frames);
    uart.write(" free=");
    uart.writeDecimal(physical.allocator.free_pages);
    uart.write("\n");
    const ticks_before = timer.ticks();
    const saved_sp = cpu.nano_read_sp_el0();
    p.state = .running;
    currentSlot().* = p;
    const returned = nano_enter_user(p.entry, p.sp, 0, 0, 0, 0, 0, 0);
    currentSlot().* = null;
    if (returned != 1 or p.state != .stopped or cpu.nano_read_current_el() != 1 or
        !cpu.irqsMasked() or cpu.nano_read_sp_el0() != saved_sp or timer.ticks() -% ticks_before != p.irqs)
        return error.ProcessReturn;
    const completion = p.completion orelse return error.ProcessNoCompletion;
    const closed = p.files.closeAll();
    if (p.files.count() != 0) return error.ProcessFileLeak;
    try virtual.detachProcess(&p.branch);
    attached = false;
    try checkRetired(p.branch.mappings[0..count], p.branch.frames[0..frames], initial);
    try checkStack();
    uart.write("SHELL: reap ");
    uart.write(@tagName(role));
    uart.write(" closed=");
    uart.writeDecimal(closed);
    uart.write(" remaining=0 restored=");
    uart.writeDecimal(physical.allocator.free_pages);
    uart.write(" unmapped=");
    uart.writeDecimal(count);
    uart.write(" irq=");
    uart.writeDecimal(p.irqs);
    uart.write("\n");
    return completion;
}

pub fn runInteractive() !void {
    if (!cpu.irqsMasked() or isActive() or scheduler.current() != 0) return error.ProcessInitialState;
    bootCanary().* = canary_value;
    ramdisk.init();
    const initial = physical.allocator.free_pages;
    while (true) {
        const completion = try interactiveOne(embedded(&nano_shell_image, &nano_shell_image_end), .shell, initial);
        switch (completion) {
            .exec => {
                const child = try interactiveOne(embedded(&nano_demo_image, &nano_demo_image_end), .demo, initial);
                switch (child) {
                    .exited => |status| {
                        uart.write("SHELL: demo exit=");
                        uart.writeDecimal(status);
                        uart.write("\n");
                    },
                    .fault => |fault| {
                        uart.write("SHELL: demo fault esr=");
                        uart.writeHex(fault.esr);
                        uart.write("\n");
                    },
                    .exec => return error.UnexpectedExec,
                }
            },
            .exited => |status| {
                uart.write("SHELL: halted status=");
                uart.writeDecimal(status);
                uart.write("\n");
                return;
            },
            .fault => |fault| {
                uart.write("SHELL: shell fault esr=");
                uart.writeHex(fault.esr);
                uart.write("\n");
                return;
            },
        }
    }
}
