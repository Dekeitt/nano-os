//! Volumen FAT16 completo en el heap para pruebas, con el mismo reparto de la página
//! DMA que el driver. Cada petición machaca los sectores que nadie dice conservar,
//! para descubrir cualquier uso de datos viejos.
const std = @import("std");
const Sector = @import("fat16.zig").Sector;
const dma_page = @import("dma_page.zig");
const t = std.testing;

pub const Disk = struct {
    sectors: []Sector,
    capacity: u64 = total,
    read_only: bool = false,
    /// La página sigue en manos del dispositivo.
    busy: bool = false,
    /// Peticiones de cualquier tipo.
    reads: usize = 0,
    writes: usize = 0,
    fail_at: usize = std.math.maxInt(usize),
    failed: bool = false,
    /// Falla solo esa petición. Si no, como el driver real, también las siguientes.
    transient: bool = false,
    /// Qué parte de la escritura que falla llegó igualmente al disco.
    landing: enum { none, half, all } = .none,
    dma: [run_limit]Sector = undefined,
    page: dma_page.State = .{},
    /// Escrituras y FLUSH (null) desde que se activó, para reconstruir cortes.
    log: std.ArrayList(?Write) = .empty,
    logging: bool = false,
    const Page = dma_page.Sectors(Disk);
    pub const run_limit = dma_page.run_limit;
    pub const forget = Page.forget;
    pub const view = Page.view;
    pub const readSector = Page.readSector;
    pub const writeSector = Page.writeSector;
    pub const stage = Page.stage;
    pub const flush = Page.flush;
    pub const table = Page.table;
    pub const store = Page.store;
    pub const total = 8192;
    pub const data_start = 69;
    pub const Write = struct { lba: usize, data: Sector };

    pub fn init() !Disk {
        const d = Disk{ .sectors = try t.allocator.alloc(Sector, total) };
        @memset(std.mem.sliceAsBytes(d.sectors), 0);
        const b = &d.sectors[0];
        b[0..3].* = .{ 0xeb, 0x3c, 0x90 };
        for ([_][2]u16{ .{ 11, 512 }, .{ 14, 1 }, .{ 17, 64 }, .{ 19, total }, .{ 22, 32 }, .{ 510, 0xaa55 } }) |p| put(b, p[0], p[1]);
        b[13] = 1;
        b[16] = 2;
        b[21] = 0xf8;
        b[38] = 0x29;
        d.link(0, 0xfff8);
        d.link(1, 0xffff);
        return d;
    }
    pub fn deinit(d: *Disk) void {
        t.allocator.free(d.sectors);
        d.log.deinit(t.allocator);
    }
    pub fn put(s: *Sector, offset: usize, value: u16) void {
        std.mem.writeInt(u16, s[offset..][0..2], value, .little);
    }
    pub fn link(d: *const Disk, c: u16, value: u16) void {
        for ([_]usize{ 1, 33 }) |first| put(&d.sectors[first + c / 256], @as(usize, c % 256) * 2, value);
    }
    pub fn byte(name: u8, i: usize) u8 {
        return @truncate(name +% i *% 31 +% i / 509);
    }
    /// Archivo `name` con los clústeres dados y contenido dependiente de la posición.
    pub fn add(d: *const Disk, place: usize, name: u8, size: u32, chain: []const u16) void {
        const e = d.sectors[65 + place / 16][place % 16 * 32 ..][0..32];
        @memset(e, 0);
        e[0..11].* = "?       BIN".*;
        e[0] = name;
        e[11] = 0x20;
        std.mem.writeInt(u16, e[26..28], chain[0], .little);
        std.mem.writeInt(u32, e[28..32], size, .little);
        for (chain, 0..) |c, i| {
            d.link(c, if (i + 1 == chain.len) 0xffff else chain[i + 1]);
            for (&d.sectors[data_start + @as(usize, c) - 2], 0..) |*b, j| b.* = byte(name, i * 512 + j);
        }
    }
    pub fn slot(d: *Disk, i: usize) *Sector {
        return &d.dma[i];
    }
    pub fn idle(d: *const Disk) bool {
        return !d.busy;
    }
    fn request(d: *Disk) !void {
        if (d.reads == d.fail_at) {
            d.failed = true;
            if (d.transient) d.fail_at = std.math.maxInt(usize);
            @memset(std.mem.asBytes(&d.dma), 0xdd);
            return error.BlockIo;
        }
        d.reads += 1;
    }
    pub fn transfer(d: *Disk, out: bool, lba: u64, first: u32, sectors: u32) !void {
        const disk = d.sectors[@intCast(lba)..][0..sectors];
        const memory = d.dma[first..][0..sectors];
        // Una escritura que falla también pudo llegar al disco: cuenta para los cortes.
        if (out and d.logging) for (memory, 0..) |s, i| try d.log.append(t.allocator, .{ .lba = @intCast(lba + i), .data = s });
        // Lo que nadie conserva no vale: ni lecturas viejas ni sectores sin leer.
        if (d.page.held == 0 and d.page.waiting == 0 and first != 0) @memset(std.mem.asBytes(d.dma[0..5]), 0xdd);
        for (d.page.tables, 5..) |lba_kept, i| if (lba_kept == ~@as(u64, 0) and !(out and i == first)) {
            d.dma[i] = @splat(0xdd);
        };
        if (out and d.reads == d.fail_at) {
            const landed = switch (d.landing) {
                .none => 0,
                .half => (sectors + 1) / 2,
                .all => sectors,
            };
            @memcpy(disk[0..landed], memory[0..landed]);
        }
        try d.request();
        if (out) @memcpy(disk, memory) else @memcpy(memory, disk);
        d.writes += @intFromBool(out);
    }
    pub fn barrier(d: *Disk) !void {
        try d.request();
        if (d.logging) try d.log.append(t.allocator, null);
    }
};
