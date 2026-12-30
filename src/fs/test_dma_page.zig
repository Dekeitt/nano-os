//! Reparto de la página DMA del disco: qué se conserva, qué sale y qué se rechaza.
const std = @import("std");
const Disk = @import("test_disk.zig").Disk;
const Sector = @import("fat16.zig").Sector;
const t = std.testing;

const free = 4000; // sectores sin nada del volumen
fn filled(value: u8) Sector {
    return @splat(value);
}
fn at(d: *const Disk, lba: usize) u8 {
    return d.sectors[lba][0];
}

test "una lectura escribe antes lo que esperaba en su sitio" {
    var d = try Disk.init();
    defer d.deinit();
    try d.stage(free, &filled(1));
    try d.stage(free + 1, &filled(2));
    try t.expectEqual(@as(usize, 0), d.reads);
    try t.expectEqual(@as(u8, 2), (try d.view(free + 1, 1))[0]);
    try t.expectEqual(@as(u8, 1), at(&d, free));
    try t.expectEqual(@as(usize, 2), d.reads); // una escritura y una lectura
}
test "se agrupan cinco sectores contiguos; un salto o FLUSH los saca" {
    var d = try Disk.init();
    defer d.deinit();
    for (0..6) |i| try d.stage(free + i, &filled(@intCast(i + 1)));
    try t.expectEqual(@as(usize, 1), d.reads);
    try t.expectEqual(@as(u8, 5), at(&d, free + 4));
    try t.expectEqual(@as(u8, 0), at(&d, free + 5));
    try d.stage(free + 9, &filled(9));
    try t.expectEqual(@as(usize, 2), d.reads);
    try t.expectEqual(@as(u8, 6), at(&d, free + 5));
    try d.flush();
    try t.expectEqual(@as(usize, 4), d.reads);
    try t.expectEqual(@as(u8, 9), at(&d, free + 9));
}
test "las tablas y la lectura larga comparten sitio sin mezclarse" {
    var d = try Disk.init();
    defer d.deinit();
    for (0..Disk.run_limit) |i| d.sectors[free + i] = filled(@intCast(i + 1));
    d.sectors[1][0] = 0x77;
    try t.expectEqual(@as(u8, 1), (try d.view(free, Disk.run_limit))[0]);
    // La FAT ocupa el sexto sector leído: ese ya no vale, los cinco primeros sí.
    try t.expectEqual(@as(u8, 0x77), (try d.table(.fat, 1))[0]);
    try t.expectEqual(@as(usize, 2), d.reads);
    try t.expectEqual(@as(u8, 5), (try d.view(free + 4, 1))[0]);
    try t.expectEqual(@as(usize, 2), d.reads);
    try t.expectEqual(@as(u8, 6), (try d.view(free + 5, 1))[0]);
    try t.expectEqual(@as(usize, 3), d.reads);
    // Repetir la tabla no pide nada; tras otra lectura larga, sí.
    _ = try d.table(.fat, 1);
    try t.expectEqual(@as(usize, 3), d.reads);
    _ = try d.view(free, Disk.run_limit);
    try t.expectEqual(@as(u8, 0x77), (try d.table(.fat, 1))[0]);
    try t.expectEqual(@as(usize, 5), d.reads);
}
test "página en manos del disco, solo lectura y fuera del volumen" {
    var d = try Disk.init();
    defer d.deinit();
    d.busy = true;
    const before = d.dma;
    try t.expectError(error.BlockNotReady, d.stage(free, &filled(1)));
    try t.expectEqualSlices(u8, std.mem.asBytes(&before), std.mem.asBytes(&d.dma));
    d.busy = false;
    d.read_only = true;
    try t.expectError(error.AccessDenied, d.writeSector(free, &filled(1)));
    _ = try d.table(.directory, 65);
    try t.expectError(error.AccessDenied, d.store(.directory, 65));
    d.read_only = false;
    const reads = d.reads;
    try t.expectError(error.OutOfRange, d.view(Disk.total - 1, 2));
    try t.expectError(error.OutOfRange, d.view(Disk.total, 1));
    try t.expectError(error.OutOfRange, d.view(0, Disk.run_limit + 1));
    try t.expectError(error.OutOfRange, d.table(.fat, Disk.total));
    try t.expectError(error.OutOfRange, d.writeSector(std.math.maxInt(u64) - 4, &filled(1)));
    try t.expectEqual(reads, d.reads);
    try t.expectEqual(@as(u8, 0), at(&d, free));
}
test "tras un fallo no se conserva ni se escribe nada anterior" {
    var d = try Disk.init();
    defer d.deinit();
    _ = try d.table(.fat, 1);
    try d.stage(free, &filled(1));
    d.fail_at = d.reads;
    try t.expectError(error.BlockIo, d.flush());
    d.fail_at = std.math.maxInt(usize);
    const reads = d.reads;
    try d.flush();
    try t.expectEqual(reads + 1, d.reads); // solo el FLUSH
    _ = try d.table(.fat, 1);
    try t.expectEqual(reads + 2, d.reads); // la tabla se vuelve a leer
}
