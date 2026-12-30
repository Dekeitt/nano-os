//! Conexión del heap al PMM y MMU. Solo desde un contexto serializado y, con multitarea, con IRQ enmascaradas; no desde IRQ.
const core = @import("heap.zig");
const physical = @import("physical.zig");
const virtual = @import("virtual.zig");
const uart = @import("../drivers/pl011.zig");

pub var heap: core.Heap = .{};

const Source = struct {
    pub fn acquire(_: *Source) !usize {
        const pa = physical.allocator.allocate() orelse return error.OutOfMemory;
        errdefer physical.allocator.free(pa) catch unreachable;
        if (!virtual.isWritableIdentityFrame(pa)) return error.InvalidHeapMapping;
        return @intCast(pa);
    }

    pub fn release(_: *Source, base: usize) !void {
        try physical.allocator.free(@intCast(base));
    }
};

pub fn alloc(size: usize, alignment: usize) ![]u8 {
    var source: Source = .{};
    return heap.alloc(&source, size, alignment);
}

pub fn free(ptr: [*]u8) !void {
    var source: Source = .{};
    try heap.free(&source, ptr);
}

fn isEmpty(h: *const core.Heap) bool {
    return h.head == 0 and h.pages == 0 and h.allocations == 0 and h.used_bytes == 0;
}

pub fn init() !void {
    if (!isEmpty(&heap)) return error.HeapNotEmpty;
    // Arranque normal perezoso: no reserva marcos hasta su primer cliente.
    uart.print("HEAP: header=% quantum=% max_request=% pages=% free=%\nNANO_HEAP_READY\n", .{
        core.header_bytes, core.quantum, core.max_request, heap.pages, physical.allocator.free_pages,
    });
}

fn fill(obj: []u8, value: u8) void {
    const ptr: [*]volatile u8 = obj.ptr;
    for (0..obj.len) |i| ptr[i] = value;
}

fn check(obj: []const u8, value: u8) !void {
    const ptr: [*]const volatile u8 = obj.ptr;
    for (0..obj.len) |i| {
        if (ptr[i] != value) return error.HeapCorruption;
    }
}

fn frameBase(ptr: [*]u8) usize {
    return @intFromPtr(ptr) & ~(core.page_size - 1);
}

fn rejectFree(h: *core.Heap, source: *Source, ptr: [*]u8) !void {
    if (h.free(source, ptr)) |_| {
        return error.InvalidFreeAccepted;
    } else |err| {
        if (err != error.InvalidPointer) return err;
    }
}

// Agotar el proveedor real usando una lista temporal dentro de los marcos
// PMM adquiridos. El heap conserva sus tres páginas y no puede obtener otra.
fn probeExhaustion() !usize {
    var head: usize = 0;
    var acquired: usize = 0;
    defer {
        while (head != 0) {
            const cell: *volatile usize = @ptrFromInt(head);
            const next = cell.*;
            physical.allocator.free(head) catch unreachable;
            head = next;
        }
    }
    const before = physical.allocator.free_pages;
    while (physical.allocator.allocate()) |addr| {
        const cell: *volatile usize = @ptrFromInt(addr);
        cell.* = head;
        head = @intCast(addr);
        acquired += 1;
    }
    if (acquired != before or physical.allocator.free_pages != 0) return error.BadExhaustion;
    const pages = heap.pages;
    const live = heap.allocations;
    const bytes = heap.used_bytes;
    if (alloc(core.max_request, core.quantum)) |_| {
        return error.HeapOutOfMemoryAccepted;
    } else |err| {
        if (err != error.OutOfMemory) return err;
    }
    if (heap.pages != pages or heap.allocations != live or heap.used_bytes != bytes)
        return error.BadHeapAccounting;
    return acquired;
}

pub fn probe() !void {
    const initial = physical.allocator.free_pages;
    var source: Source = .{};
    var other: core.Heap = .{};
    const a = try alloc(31, 16);
    const b = try alloc(128, 64);
    const c = try alloc(513, 32);
    if (heap.pages != 1 or heap.allocations != 3 or heap.used_bytes != 688 or
        frameBase(a.ptr) != frameBase(b.ptr) or frameBase(a.ptr) != frameBase(c.ptr) or
        @intFromPtr(a.ptr) % 16 != 0 or @intFromPtr(b.ptr) % 64 != 0 or @intFromPtr(c.ptr) % 32 != 0)
        return error.BadHeapPacking;
    fill(a, 0xa5);
    fill(b, 0xb6);
    fill(c, 0xc7);
    try rejectFree(&heap, &source, b.ptr + 1);
    try rejectFree(&heap, &source, c.ptr + 16);
    try free(b.ptr);
    try rejectFree(&heap, &source, b.ptr);
    const reused = try alloc(128, 64);
    if (reused.ptr != b.ptr) return error.HeapReuseFailed;
    fill(reused, 0xd8);
    try check(a, 0xa5);
    try check(c, 0xc7);

    const full = try alloc(core.max_request, core.quantum);
    const foreign = try other.alloc(&source, 2048, 2048);
    if (heap.pages != 2 or other.pages != 1 or initial - physical.allocator.free_pages != 3 or
        @intFromPtr(foreign.ptr) % 2048 != 0)
        return error.BadHeapAccounting;
    fill(full, 0xe9);
    fill(foreign, 0xfa);
    try rejectFree(&heap, &source, foreign.ptr);
    try rejectFree(&other, &source, a.ptr);

    const exhausted = try probeExhaustion();
    if (exhausted != initial - 3 or physical.allocator.free_pages != initial - 3)
        return error.BadHeapAccounting;
    try check(a, 0xa5);
    try check(c, 0xc7);
    try check(reused, 0xd8);
    try check(full, 0xe9);
    try check(foreign, 0xfa);
    try free(full.ptr);
    try free(reused.ptr);
    try free(c.ptr);
    try free(a.ptr);
    try rejectFree(&heap, &source, a.ptr);
    try other.free(&source, foreign.ptr);
    if (!isEmpty(&heap) or !isEmpty(&other) or physical.allocator.free_pages != initial)
        return error.HeapRecoveryFailed;

    uart.print("HEAP: packed=3 peak_pages=3 exhausted=% restored=% pages=% live=% bytes=%\nNANO_HEAP_OK\n", .{
        exhausted, physical.allocator.free_pages, heap.pages + other.pages, heap.allocations + other.allocations, heap.used_bytes + other.used_bytes,
    });
}
