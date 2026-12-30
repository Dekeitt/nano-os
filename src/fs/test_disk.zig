//! Volumen FAT16 completo en el heap para pruebas. Cada petición machaca la página
//! de lectura, como la DMA real, para descubrir cualquier uso de datos viejos.
const std = @import("std");
const Sector = @import("fat16.zig").Sector;
const t = std.testing;

pub const Disk = struct {
    sectors: []Sector,
    capacity: u64 = total,
    read_only: bool = false,
    /// Peticiones de cualquier tipo.
    reads: usize = 0,
    writes: usize = 0,
    fail_at: usize = std.math.maxInt(usize),
    failed: bool = false,
    /// Falla solo esa petición. Si no, como el driver real, también las siguientes.
    transient: bool = false,
    /// Qué parte de la escritura que falla llegó igualmente al disco.
    landing: enum { none, half, all } = .none,
    page: [run_limit]Sector = undefined,
    held_lba: u64 = 0,
    held: u32 = 0,
    /// Escrituras y FLUSH (null) desde que se activó, para reconstruir cortes.
    log: std.ArrayList(?Write) = .empty,
    logging: bool = false,
    pub const run_limit = 7;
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
    pub fn add(d: *const Disk, slot: usize, name: u8, size: u32, chain: []const u16) void {
        const e = d.sectors[65 + slot / 16][slot % 16 * 32 ..][0..32];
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
    /// Una lectura machaca la página entera; escribir y FLUSH la dejan como está.
    fn request(d: *Disk, reading: bool) !void {
        d.held = 0;
        if (reading) @memset(std.mem.asBytes(&d.page), 0xdd);
        if (d.reads == d.fail_at) {
            d.failed = true;
            if (d.transient) d.fail_at = std.math.maxInt(usize);
            return error.BlockIo;
        }
        d.reads += 1;
    }
    pub fn readSector(d: *Disk, lba: u64, dest: *Sector) !void {
        dest.* = (try d.edit(lba)).*;
    }
    pub fn edit(d: *Disk, lba: u64) !*Sector {
        if (lba >= d.capacity) return error.OutOfRange;
        try d.request(true);
        d.page[0] = d.sectors[@intCast(lba)];
        return &d.page[0];
    }
    pub fn view(d: *Disk, lba: u64, sectors: u32) !*const Sector {
        if (lba < d.held_lba or lba - d.held_lba >= d.held) {
            if (sectors == 0 or sectors > run_limit or lba >= d.capacity or sectors > d.capacity - lba) return error.OutOfRange;
            try d.request(true);
            @memcpy(d.page[0..sectors], d.sectors[@intCast(lba)..][0..sectors]);
            d.held_lba = lba;
            d.held = sectors;
        }
        return &d.page[@intCast(lba - d.held_lba)];
    }
    pub fn stage(d: *Disk, index: usize, src: *const Sector) !void {
        if (d.read_only) return error.AccessDenied;
        d.held = 0;
        d.page[index] = src.*;
    }
    pub fn writeRun(d: *Disk, lba: u64, sectors: u32) !void {
        if (sectors == 0 or sectors > run_limit or lba >= d.capacity or sectors > d.capacity - lba) return error.OutOfRange;
        if (d.read_only) return error.AccessDenied;
        // Una escritura que falla también pudo llegar al disco, entera o en parte:
        // cada sector cuenta por separado para los cortes.
        if (d.logging) for (d.page[0..sectors], 0..) |data, i|
            try d.log.append(t.allocator, .{ .lba = @as(usize, @intCast(lba)) + i, .data = data });
        const result = d.request(false);
        const landed = if (result) |_| sectors else |_| switch (d.landing) {
            .none => 0,
            .half => (sectors + 1) / 2,
            .all => sectors,
        };
        @memcpy(d.sectors[@intCast(lba)..][0..landed], d.page[0..landed]);
        try result;
        d.writes += 1;
    }
    pub fn writeSector(d: *Disk, lba: u64, src: *const Sector) !void {
        if (lba >= d.capacity) return error.OutOfRange;
        try d.stage(0, src);
        try d.writeRun(lba, 1);
    }
    pub fn flush(d: *Disk) !void {
        try d.request(false);
        if (d.logging) try d.log.append(t.allocator, null);
    }
};
