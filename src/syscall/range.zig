//! Plan de acceso a memoria EL0, sin desreferenciar ninguna direccion.
const std = @import("std");
const abi = @import("abi.zig");
const builtin = @import("builtin");

pub const page_size: u64 = 4096;
/// Lo único que EL0 puede nombrar: los 2 MiB de su tabla, al principio de la ventana.
pub const va_base: u64 = 0xffff_ffff_fe00_0000;
pub const va_size: u64 = 2 * 1024 * 1024;
pub const pa_limit: u64 = 1 << 32;
pub const Access = enum { rx, ro, rw, none };
pub const Page = struct {
    va: u64,
    pa: u32, // 17 por proceso: con 64 bits, 136 bytes más
    access: Access,
};
/// Tramo dentro de una página. Referencia la ventana en vez de copiarla: un Plan
/// cabe en 40 bytes y devolverlo no cuesta un memcpy en cada syscall.
pub const Chunk = struct {
    page: *const Page,
    index: u8, // posición de page en la ventana
    offset: u16,
    len: u16,
};
pub const Plan = struct {
    chunks: [2]Chunk = undefined, // max_write < page_size: a lo sumo dos hojas
    count: usize = 0,
};

comptime {
    if (abi.max_write > page_size) @compileError("plan necesita mas de dos hojas");
}

pub const Direction = enum { from_user, to_user };

pub fn plan(pages: []const Page, address: u64, length: usize) !Plan {
    return planAccess(pages, address, length, .from_user);
}

pub fn planAccess(pages: []const Page, address: u64, length: usize, direction: Direction) !Plan {
    var result: Plan = undefined;
    try planInto(&result, pages, address, length, direction);
    return result;
}

/// Ninguna página repetida. Lo exige la ventana al construirse, así que buscar una
/// puede terminar en la primera coincidencia.
pub fn distinct(pages: []const Page) bool {
    for (pages, 0..) |*page, i| {
        for (pages[0..i]) |*other| if (page.va == other.va) return false;
    }
    return true;
}
/// Desde el final: pila y datos, donde están los búferes, son las últimas.
fn locate(pages: []const Page, base: u64) !usize {
    var i = pages.len;
    while (i != 0) {
        i -= 1;
        if (pages[i].va != base) continue;
        if (builtin.mode == .Debug and !distinct(pages)) return error.AmbiguousPage;
        return i;
    }
    return error.NotUserPage;
}
/// Escribe en el Plan del llamador: devolverlo por valor lo copiaría.
pub fn planInto(result: *Plan, pages: []const Page, address: u64, length: usize, direction: Direction) !void {
    result.count = 0;
    if (length == 0) return;
    if (length > abi.max_write or address < va_base or address - va_base >= va_size or
        length > va_size - (address - va_base)) return error.InvalidRange;
    const end = address + length; // la ventana no llega al final de los 64 bits
    var cursor = address;
    while (cursor < end) {
        const base = cursor & ~(page_size - 1);
        const index = try locate(pages, base);
        const page = &pages[index];
        if (page.access == .none or page.pa == 0 or page.pa % page_size != 0)
            return error.NotUserPage;
        if (direction == .to_user and page.access != .rw) return error.NotWritable;
        const offset = cursor - base;
        const count: u64 = @min(end - cursor, page_size - offset);
        if (result.count >= result.chunks.len) return error.InvalidRange;
        result.chunks[result.count] = .{ .page = page, .index = @intCast(index), .offset = @intCast(offset), .len = @intCast(count) };
        result.count += 1;
        cursor += count;
    }
}

const example_pages = [_]Page{
    .{ .va = va_base + 0x0000, .pa = 0x40108000, .access = .rx },
    .{ .va = va_base + 0x2000, .pa = 0x40203000, .access = .rw },
    .{ .va = va_base + 0x4000, .pa = 0x40209000, .access = .rw },
};

test "codigo, datos, pila y limite de pagina exacto" {
    const t = std.testing;
    for (example_pages) |page| {
        const p = try plan(&example_pages, page.va + 4095, 1);
        try t.expectEqual(@as(usize, 1), p.count);
        try t.expectEqual(page.pa, p.chunks[0].page.pa);
        try t.expectEqual(@as(usize, 4095), p.chunks[0].offset);
        try t.expectEqual(@as(usize, 1), p.chunks[0].len);
        const entire = try plan(&example_pages, page.va + 128, abi.max_write);
        try t.expectEqual(@as(usize, abi.max_write), entire.chunks[0].len);
    }
    try t.expectEqual(@as(usize, 0), (try plan(&example_pages, std.math.maxInt(u64), 0)).count);
}

test "huecos, alias fisicos, kernel, MMIO y overflow" {
    const t = std.testing;
    for ([_]u64{ va_base + 0x1000, va_base + 0x3000, va_base + 0x5000, va_base + va_size - 1 }) |address|
        try t.expectError(error.NotUserPage, plan(&example_pages, address, 1));
    // Fuera de la ventana ni se busca: ahí están el kernel, los dispositivos y las PA.
    for ([_]u64{ 0, 0x40108000, 0x40203000, 0x08000004, 0xc0000000, va_base - 1, va_base & 0xffff_ffff_ffff, va_base + va_size, std.math.maxInt(u64) }) |address|
        try t.expectError(error.InvalidRange, plan(&example_pages, address, 1));
    try t.expectError(error.InvalidRange, plan(&example_pages, va_base - 1, 2));
    try t.expectError(error.NotUserPage, plan(&example_pages, va_base + 0x0fff, 2));
    try t.expectError(error.NotUserPage, plan(&example_pages, va_base + 0x2fff, 2));
    try t.expectError(error.InvalidRange, plan(&example_pages, std.math.maxInt(u64) - 1, 4));
    try t.expectError(error.InvalidRange, plan(&example_pages, va_base + va_size - 1, 2));
    try t.expectError(error.InvalidRange, plan(&example_pages, va_base + 0x2000, abi.max_write + 1));
}

test "dos paginas virtuales contiguas con PA dispersas; acceso denegado y duplicado" {
    const t = std.testing;
    var adjacent = [_]Page{
        .{ .va = va_base + 0x1000, .pa = 0x8000, .access = .rw },
        .{ .va = va_base + 0x2000, .pa = 0x3000, .access = .rx },
    };
    const p = try plan(&adjacent, va_base + 0x1ffe, 4);
    try t.expectEqual(@as(usize, 2), p.count);
    try t.expectEqual(@as(usize, 2), p.chunks[0].len);
    try t.expectEqual(@as(usize, 2), p.chunks[1].len);
    try t.expectEqual(@as(u32, 0x3000), p.chunks[1].page.pa);
    for (p.chunks[0..p.count]) |chunk| try t.expectEqual(chunk.page.pa, adjacent[chunk.index].pa);
    adjacent[1].access = .none;
    try t.expectError(error.NotUserPage, plan(&adjacent, va_base + 0x1ffe, 4));
    adjacent[1].va = va_base + 0x1000;
    try t.expectError(error.AmbiguousPage, plan(&adjacent, va_base + 0x1000, 1));
    try t.expect(!distinct(&adjacent));
    try t.expect(distinct(&example_pages) and distinct(adjacent[0..1]) and distinct(&.{}));
}

test "copy_to_user: dos páginas RW, rechazo previo de segunda RO/RX o hueco" {
    const t = std.testing;
    var adjacent = [_]Page{
        .{ .va = va_base + 0x1000, .pa = 0x8000, .access = .rw },
        .{ .va = va_base + 0x2000, .pa = 0x3000, .access = .rw },
    };
    const full = try planAccess(&adjacent, va_base + 0x1ffe, 4, .to_user);
    try t.expectEqual(@as(usize, 2), full.count);
    adjacent[1].access = .ro;
    try t.expectError(error.NotWritable, planAccess(&adjacent, va_base + 0x1ffe, 4, .to_user));
    try t.expectEqual(@as(usize, 2), (try planAccess(&adjacent, va_base + 0x1ffe, 4, .from_user)).count);
    adjacent[1].access = .rx;
    try t.expectError(error.NotWritable, planAccess(&adjacent, va_base + 0x1ffe, 4, .to_user));
    try t.expectError(error.NotUserPage, planAccess(adjacent[0..1], va_base + 0x1ffe, 4, .to_user));
    try t.expectEqual(@as(usize, 0), (try planAccess(&adjacent, 0, 0, .to_user)).count);
}
