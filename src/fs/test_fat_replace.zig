//! Reemplazo de archivos sobre el código real: cortes, fallos y falta de sitio.
const std = @import("std");
const fat = @import("fat16.zig");
const vfs = @import("fat_vfs.zig");
const Disk = @import("test_disk.zig").Disk;
const t = std.testing;
const Store = vfs.Store(Disk);
const Sector = fat.Sector;
const replace_flags = 2 | 4 | 8;

const Save = struct { path: []const u8, size: usize, seed: u8 };
fn put(store: *Store, save: Save, chunk: usize) !void {
    var table: vfs.Table = .{};
    const fd = try store.open(&table, save.path, replace_flags);
    errdefer _ = store.closeAll(&table);
    var bytes: [256]u8 = undefined;
    var pos: usize = 0;
    while (pos < save.size) {
        const n = @min(chunk, save.size - pos);
        for (bytes[0..n], pos..) |*b, i| b.* = Disk.byte(save.seed, i);
        try store.checkWrite(&table, fd);
        try t.expectEqual(n, try store.write(&table, fd, bytes[0..n]));
        pos += n;
    }
    try store.close(&table, fd);
}
/// null: no existe. false: existe con otro contenido.
fn holds(store: *Store, save: Save) !?bool {
    var table: vfs.Table = .{};
    const fd = store.open(&table, save.path, 1) catch |err| return if (err == error.NoEntry) null else err;
    defer store.close(&table, fd) catch unreachable;
    var pos: usize = 0;
    while (true) {
        const bytes = try store.peekRead(&table, fd, 256);
        if (bytes.len == 0) return pos == save.size;
        for (bytes, pos..) |b, i| if (i >= save.size or b != Disk.byte(save.seed, i)) return false;
        store.commitRead(&table, fd, bytes.len);
        pos += bytes.len;
    }
}
/// ¿El volumen contiene justo lo que dejaron los `count` primeros guardados?
fn matches(store: *Store, saves: []const Save, count: usize) !bool {
    for (saves) |any| {
        var expected: ?Save = null;
        for (saves[0..count]) |done| if (std.mem.eql(u8, done.path, any.path)) {
            expected = done;
        };
        if (expected) |e| {
            if (try holds(store, e) != @as(?bool, true)) return false;
        } else if (try holds(store, any) != null) return false;
    }
    return true;
}

/// Recorre cada corte: lo durable hasta el último FLUSH más cualquier subconjunto
/// de lo posterior (una muestra si son demasiados). confirmed[i] es el número de
/// FLUSH tras los que el guardado i ya no puede perderse.
fn sweep(before: []const Sector, log: []const ?Disk.Write, saves: []const Save, confirmed: []const usize) !usize {
    var disk = try Disk.init();
    defer disk.deinit();
    @memcpy(disk.sectors, before);
    var random = std.Random.DefaultPrng.init(31);
    var cuts: usize = 0;
    var flushes: usize = 0;
    var first: usize = 0;
    for (0..log.len + 1) |at| {
        if (at < log.len and log[at] != null) continue;
        const group = log[first..at];
        const every = group.len <= 12;
        var done: usize = 0;
        while (done < confirmed.len and confirmed[done] <= flushes) done += 1;
        var undo: [160]Sector = undefined;
        for (0..if (every) @as(usize, 1) << @intCast(group.len) else 400) |trial| {
            var chosen: [160]bool = undefined;
            for (chosen[0..group.len], 0..) |*c, i| c.* = if (every) trial >> @intCast(i) & 1 != 0 else random.random().boolean();
            for (group, 0..) |w, i| if (chosen[i]) {
                undo[i] = disk.sectors[w.?.lba];
                disk.sectors[w.?.lba] = w.?.data;
            };
            var store = Store{ .device = &disk };
            try store.mount(); // todo corte debe montar
            // Lo confirmado no se pierde; lo pendiente está entero o no está.
            const next = @min(done + 1, saves.len);
            const kept = if (try matches(&store, saves, done)) done else next;
            if (!try matches(&store, saves, kept)) return error.TornVolume;
            if (cuts % 8 == 0) try reuse(&disk, &store, saves, kept);
            cuts += 1;
            var i = group.len;
            while (i > 0) {
                i -= 1;
                if (chosen[i]) disk.sectors[group[i].?.lba] = undo[i];
            }
        }
        for (group) |w| disk.sectors[w.?.lba] = w.?.data;
        flushes += 1;
        first = at + 1;
    }
    return cuts;
}
/// Tras un corte se puede seguir trabajando: guardar conserva lo demás, y otro
/// montaje lo ve. Deja el disco como estaba.
fn reuse(disk: *Disk, store: *Store, saves: []const Save, kept: usize) !void {
    const before = try t.allocator.dupe(Sector, disk.sectors);
    defer t.allocator.free(before);
    defer @memcpy(disk.sectors, before);
    var after: [17]Save = undefined;
    @memcpy(after[0..kept], saves[0..kept]);
    after[kept] = .{ .path = saves[0].path, .size = 4000, .seed = 99 };
    try put(store, after[kept], 256);
    var fresh = Store{ .device = disk };
    try fresh.mount();
    for ([_]*Store{ store, &fresh }) |s| try t.expect(try matches(s, after[0 .. kept + 1], kept + 1));
}
fn flushCount(disk: *const Disk) usize {
    var n: usize = 0;
    for (disk.log.items) |item| n += @intFromBool(item == null);
    return n;
}
fn sweepSaves(disk: *Disk, saves: []const Save) !usize {
    const before = try t.allocator.dupe(Sector, disk.sectors);
    defer t.allocator.free(before);
    var store = Store{ .device = disk };
    try store.mount();
    disk.logging = true;
    var confirmed: [16]usize = undefined;
    for (saves, 0..) |save, i| {
        try put(&store, save, 200);
        confirmed[i] = flushCount(disk);
        try t.expectEqual(2 * (i + 1), confirmed[i]); // exactamente dos FLUSH por guardado
        try t.expect(try matches(&store, saves, i + 1));
    }
    return sweep(before, disk.log.items, saves, confirmed[0..saves.len]);
}
/// Raíz con `labels` entradas ocupadas y, si se pide, basura tras el fin.
fn fillRoot(disk: *const Disk, labels: usize, garbage: bool) void {
    for (0..64) |i| {
        const e = disk.sectors[65 + i / 16][i % 16 * 32 ..][0..32];
        @memset(e, 0);
        if (i < labels) {
            e[0..12].* = "ETIQUETA   \x08".*;
        } else if (garbage and i > labels) {
            e[0..12].* = "BASURA  TXT\x20".*;
            e[26] = 5;
            e[28] = 16;
        }
    }
}

test "cualquier corte deja la versión anterior o la nueva, enteras" {
    const saves = [_]Save{
        .{ .path = "/note.txt", .size = 1300, .seed = 1 }, .{ .path = "/note.txt", .size = 700, .seed = 2 },
        .{ .path = "/other", .size = 1500, .seed = 3 },    .{ .path = "/note.txt", .size = 2000, .seed = 4 },
        .{ .path = "/other", .size = 0, .seed = 5 },       .{ .path = "/note.txt", .size = 512, .seed = 6 },
        .{ .path = "/other", .size = 600, .seed = 7 },
    };
    // Sitio de sobra; fin de directorio al final de un sector; última entrada.
    for ([_]struct { usize, bool }{ .{ 1, false }, .{ 3, true }, .{ 15, false }, .{ 15, true }, .{ 14, true }, .{ 62, true } }) |case| {
        var disk = try Disk.init();
        defer disk.deinit();
        fillRoot(&disk, case[0], case[1]);
        const cuts = try sweepSaves(&disk, &saves);
        // Antes de cada publicación: liberar lo que sustituyó el guardado anterior (2),
        // datos (3, 2, 3, 4, 0, 1, 2) y las dos FAT; al crear puede sumarse limpiar
        // el sector siguiente. Más siete publicaciones y el estado final.
        const prepared: usize = if (!case[1]) 0 else switch (case[0]) {
            15 => 32, // el primer archivo ocupa la última entrada del sector
            14 => 128, // la ocupa el segundo, en el tercer guardado
            else => 0,
        };
        try t.expectEqual(32 + 16 + 128 + 64 + 4 + 32 + 64 + 7 * 2 + 1 + prepared, cuts);
    }
}
test "cortes al reemplazar 64 KiB que cruzan sectores de FAT" {
    var disk = try Disk.init();
    defer disk.deinit();
    for (2..200) |c| disk.link(@intCast(c), 0xfff7); // empuja la reserva a un cruce
    try t.expect(try sweepSaves(&disk, &.{
        .{ .path = "/big.bin", .size = fat.max_file_bytes, .seed = 1 },
        .{ .path = "/big.bin", .size = 40000, .seed = 2 },
        .{ .path = "/big.bin", .size = fat.max_file_bytes, .seed = 3 },
    }) > 1200);
}
test "un fallo en cualquier petición no pierde el archivo anterior" {
    const saves = [_]Save{ .{ .path = "/a.txt", .size = 900, .seed = 1 }, .{ .path = "/a.txt", .size = 1500, .seed = 2 } };
    var failures: usize = 0;
    var uncertain: usize = 0;
    while (true) : (failures += 1) {
        var disk = try Disk.init();
        defer disk.deinit();
        var store = Store{ .device = &disk };
        try store.mount();
        try put(&store, saves[0], 256);
        const before = try t.allocator.dupe(Sector, disk.sectors);
        defer t.allocator.free(before);
        disk.logging = true;
        disk.fail_at = disk.reads + failures;
        const result = put(&store, saves[1], 256);
        const injected = disk.failed;
        disk.fail_at = std.math.maxInt(usize);
        const reached = flushCount(&disk) >= 2;
        // Nunca se anuncia un guardado que no esté confirmado, ni al revés.
        if (result) |_| try t.expect(reached) else |err| {
            try t.expectEqual(error.BlockIo, err);
            try t.expect(!reached);
        }
        // Un fallo con escrituras a medias equivale a un corte en ese punto.
        _ = try sweep(before, disk.log.items, &saves, if (reached) &.{ 0, 2 } else &.{0});
        if (store.uncertain) {
            uncertain += 1;
            var table: vfs.Table = .{};
            try t.expectError(error.VolumeUncertain, store.open(&table, "/a.txt", 1));
            try store.mount();
        } else try t.expect(try matches(&store, &saves, if (reached) 2 else 1));
        // Y se puede volver a guardar.
        try put(&store, saves[1], 256);
        try t.expect(try matches(&store, &saves, 2));
        if (!injected) break; // ya no quedan peticiones donde fallar
    }
    // 1500 B sobre un archivo recién guardado: datos, dos FAT, FLUSH, directorio, FLUSH, dos FAT.
    try t.expectEqual(@as(usize, 8), failures);
    try t.expectEqual(@as(usize, 2), uncertain); // escribir el directorio y su FLUSH
}
test "un fallo en cualquier petición, llegue o no al disco, con grupos, huecos, cruce de FAT y archivo nuevo" {
    const Scene = enum { groups, holes, crossing, created };
    const old = Save{ .path = "/a.txt", .size = 5000, .seed = 1 };
    const other = Save{ .path = "/b.bin", .size = 700, .seed = 'B' };
    for ([_]Scene{ .groups, .holes, .crossing, .created }) |scene| {
        const new = Save{ .path = if (scene == .created) "/new" else old.path, .size = 9 * 512 + 13, .seed = 2 };
        for ([_]@FieldType(Disk, "landing"){ .none, .half, .all, .none, .half, .all }, 0..) |landing, kind| {
            const transient = kind >= 3;
            var failures: usize = 0;
            var unknown = [_]usize{ 0, 0 }; // tras publicar sin confirmar: quedó la vieja o la nueva
            while (true) : (failures += 1) {
                var disk = try Disk.init();
                defer disk.deinit();
                disk.add(0, 'B', 700, &.{ 3000, 3002 });
                switch (scene) {
                    .groups, .created => {},
                    // Tramos de 3, 2, 3 y 2 clústeres: ningún grupo llega a siete.
                    .holes => {
                        for (2..Disk.total - Disk.data_start + 2) |c| if (c != 3000 and c != 3002) disk.link(@intCast(c), 0xfff7);
                        for ([_][2]u16{ .{ 20, 10 }, .{ 40, 3 }, .{ 50, 2 }, .{ 60, 3 }, .{ 70, 2 } }) |h| for (h[0]..h[0] + h[1]) |c| disk.link(@intCast(c), 0);
                    },
                    // El hueco mayor empieza en 3003: el guardado nuevo cae a ambos lados de 3072.
                    .crossing => for (3003..3059) |c| disk.link(@intCast(c), 0xfff7),
                }
                // El archivo nuevo ocupa el fin de directorio de un sector con basura detrás.
                if (scene == .created) {
                    fillRoot(&disk, 14, true);
                    disk.add(0, 'B', 700, &.{ 3000, 3002 });
                }
                var store = Store{ .device = &disk };
                try store.mount();
                try put(&store, old, 256);
                disk.landing = landing;
                disk.transient = transient;
                disk.logging = true;
                disk.fail_at = disk.reads + failures;
                const result = put(&store, new, 256);
                const injected = disk.failed;
                disk.fail_at = std.math.maxInt(usize);
                const placed = store.vol.files[try store.vol.find(if (result) |_| new.path else |_| other.path)].extents;
                const versions = [_]Save{ other, old, new };
                const uncertain = store.uncertain;
                const confirmed = flushCount(&disk);
                if (uncertain) try store.mount();
                const saved = try holds(&store, new) == @as(?bool, true);
                if (result) |_| try t.expect(saved and !uncertain and confirmed == 2) else |err| {
                    // write o close avisan siempre: nadie cree guardado lo que no lo está.
                    try t.expectEqual(error.BlockIo, err);
                    if (uncertain) unknown[@intFromBool(saved)] += 1 else try t.expect(!saved);
                }
                // Lo que se ve en memoria es lo que verá otro arranque.
                var fresh = Store{ .device = &disk };
                try fresh.mount();
                for ([_]*Store{ &store, &fresh }) |s| try t.expect(try matches(s, &versions, if (saved) 3 else 2));
                // Seguir usando el volumen no arrastra nada del fallo.
                try put(&store, new, 256);
                try fresh.mount();
                try t.expect(try matches(&fresh, &versions, 3));
                if (injected) continue;
                // Sin fallo, el primer guardado de `new` está donde la escena pretende.
                const runs = placed.items[0..placed.count];
                switch (scene) {
                    .groups, .created => try t.expect(runs.len == 1 and runs[0].start / 256 == (runs[0].next() - 1) / 256),
                    .holes => {
                        try t.expectEqual(@as(usize, 4), runs.len);
                        for (runs) |run| try t.expect(run.len < 7);
                    },
                    .crossing => try t.expect(runs.len == 1 and runs[0].start == 3069 and runs[0].next() == 3079),
                }
                break;
            }
            // Publicar y su FLUSH son los dos únicos fallos ambiguos.
            try t.expectEqual(@as([2]usize, if (landing == .none) .{ 1, 1 } else .{ 0, 2 }), unknown);
            try t.expectEqual(@as(usize, switch (scene) {
                .groups => 9,
                .holes => 33, // antes de los tramos cortos recorre la FAT del hueco defectuoso
                .crossing => 15,
                .created => 10, // busca entrada y limpia el fin de directorio; no libera nada
            }), failures);
        }
    }
}
test "peticiones de un guardado: datos agrupados y tablas ya en la página" {
    // Ninguna lectura: FAT y directorio siguen en la página desde el guardado anterior.
    // Escrituras: los datos de cinco en cinco, dos FAT, directorio y dos FAT al liberar.
    for ([_][3]usize{ .{ 0, 0, 3 }, .{ 13, 0, 6 }, .{ 512, 0, 6 }, .{ 2560, 0, 6 }, .{ 2561, 0, 7 }, .{ 4000, 0, 7 }, .{ 65536, 0, 31 } }) |case| {
        var disk = try Disk.init();
        defer disk.deinit();
        var store = Store{ .device = &disk };
        try store.mount();
        try put(&store, .{ .path = "/a", .size = 700, .seed = 1 }, 256);
        disk.logging = true;
        const requests = disk.reads;
        const writes = disk.writes;
        const save = Save{ .path = "/a", .size = case[0], .seed = 2 };
        try put(&store, save, 256);
        try t.expectEqual(@as(usize, 2), flushCount(&disk));
        try t.expectEqual(case[2], disk.writes - writes);
        try t.expectEqual(case[1], disk.reads - requests - case[2] - 2);
        try t.expectEqual(@as(?bool, true), try holds(&store, save));
    }
}
test "leer otros archivos entre escrituras no pierde los sectores preparados" {
    var disk = try Disk.init();
    defer disk.deinit();
    for (0..7) |i| disk.link(@intCast(100 + 9 * i), 0xfff7); // la reserva empieza en tramos cortos
    disk.add(0, 'B', 512 * 9, &.{ 20, 21, 22, 23, 24, 25, 26, 27, 40 });
    const other = Save{ .path = "/b.bin", .size = 512 * 9, .seed = 'B' };
    var store = Store{ .device = &disk };
    try store.mount();
    const save = Save{ .path = "/a", .size = 20000, .seed = 7 };
    // Un lector que interrumpe cada 1, 2, 3… escrituras.
    for (1..12) |every| {
        var table: vfs.Table = .{};
        const fd = try store.open(&table, save.path, replace_flags);
        var bytes: [250]u8 = undefined;
        for (0..80) |n| {
            for (&bytes, n * 250..) |*b, i| b.* = Disk.byte(save.seed, i);
            try t.expectEqual(bytes.len, try store.write(&table, fd, &bytes));
            if (n % every == 0) try t.expectEqual(@as(?bool, true), try holds(&store, other));
        }
        try store.close(&table, fd);
        var fresh = Store{ .device = &disk };
        try fresh.mount();
        try t.expect(try matches(&fresh, &.{ other, save }, 2));
    }
    // Si falla la escritura que provoca el lector, el reemplazo se descarta entero.
    var table: vfs.Table = .{};
    const reader = try store.open(&table, other.path, 1);
    const fd = try store.open(&table, save.path, replace_flags);
    for (0..3) |_| _ = try store.write(&table, fd, &([_]u8{0xee} ** 256));
    disk.fail_at = disk.reads;
    try t.expectError(error.BlockIo, store.peekRead(&table, reader, 256));
    disk.fail_at = std.math.maxInt(usize);
    try t.expectError(error.Discarded, store.write(&table, fd, "x"));
    try t.expectError(error.Discarded, store.close(&table, fd));
    try t.expect(try matches(&store, &.{ other, save }, 2));
}
test "crear, reemplazar y qué se permite a la vez" {
    var disk = try Disk.init();
    defer disk.deinit();
    disk.add(0, 'A', 512, &.{7});
    disk.add(1, 'B', 512, &.{8});
    var store = Store{ .device = &disk };
    try store.mount();
    var one: vfs.Table = .{};
    var two: vfs.Table = .{};
    try t.expectError(error.NoEntry, store.open(&one, "/new.txt", 2 | 8)); // truncar no crea
    try t.expectError(error.Invalid, store.open(&one, "/new.txt", 1 | 4));
    try t.expectError(error.Invalid, store.open(&one, "/new.txt", 8));
    for ([_][]const u8{ "/new.", "/.txt", "/a.b.c", "/toolongna.x", "/a.text", "/a b", "/ñ" }) |path|
        try t.expectError(error.Invalid, store.open(&one, path, replace_flags));
    // Crear sin truncar un archivo que existe lo abre sin más.
    try store.close(&one, try store.open(&one, "/a.bin", 2 | 4));
    // Abierto por otro: no se reemplaza.
    const reader = try store.open(&two, "/a.bin", 1);
    try t.expectError(error.Busy, store.open(&one, "/a.bin", replace_flags));
    try store.close(&two, reader);
    const writer = try store.open(&two, "/b.bin", 2);
    const fd = try store.open(&one, "/a.bin", replace_flags);
    try t.expectError(error.AccessDenied, store.peekRead(&one, fd, 1));
    try t.expectError(error.Busy, store.open(&two, "/a.bin", 1));
    try t.expectError(error.Busy, store.open(&two, "/c.bin", replace_flags));
    try t.expectError(error.Busy, store.checkWrite(&two, writer));
    try t.expectEqual(@as(usize, 3), try store.write(&one, fd, "abc"));
    // Leer otro archivo no estropea lo pendiente.
    try t.expectEqual(@as(?bool, true), try holds(&store, .{ .path = "/b.bin", .size = 512, .seed = 'B' }));
    try store.close(&one, fd);
    try t.expectError(error.BadFd, store.close(&one, fd));
    const again = try store.open(&two, "/a.bin", 1);
    try t.expectEqualStrings("abc", try store.peekRead(&two, again, 256));
    try t.expectEqual(@as(usize, 2), store.closeAll(&two));
    for (store.vol.files[0..2]) |f| try t.expectEqual(@as(u8, 0), f.opens);
    // Hasta ocho archivos.
    for ("cdefgh") |c| try put(&store, .{ .path = &.{ '/', c }, .size = 10, .seed = c }, 256);
    try t.expectError(error.NoSpace, store.open(&one, "/i", replace_flags));
    disk.read_only = true;
    try t.expectError(error.AccessDenied, store.open(&one, "/a.bin", replace_flags));
}
test "abandonar o pasarse de tamaño no toca nada visible" {
    var disk = try Disk.init();
    defer disk.deinit();
    disk.add(0, 'A', 1000, &.{ 7, 9 });
    var store = Store{ .device = &disk };
    try store.mount();
    const tables = try t.allocator.dupe(Sector, disk.sectors[0..Disk.data_start]);
    defer t.allocator.free(tables);
    const old = Save{ .path = "/a.bin", .size = 1000, .seed = 'A' };
    var table: vfs.Table = .{};
    const fd = try store.open(&table, "/a.bin", replace_flags);
    _ = try store.write(&table, fd, &([_]u8{1} ** 256 ++ [_]u8{2} ** 256 ++ [_]u8{3} ** 256));
    _ = try store.write(&table, fd, &([_]u8{4} ** 256));
    try t.expect(disk.page.waiting != 0);
    try t.expectEqual(@as(usize, 1), store.closeAll(&table)); // el proceso murió
    // Lo que esperaba en la página tampoco sale más tarde.
    const data = try t.allocator.dupe(Sector, disk.sectors[Disk.data_start..]);
    defer t.allocator.free(data);
    try disk.flush();
    try t.expectEqualSlices(u8, std.mem.sliceAsBytes(data), std.mem.sliceAsBytes(disk.sectors[Disk.data_start..]));
    try t.expectEqual(@as(?bool, true), try holds(&store, old));
    try t.expectError(error.NoSpace, put(&store, .{ .path = "/a.bin", .size = fat.max_file_bytes + 1, .seed = 9 }, 256));
    // Ignorar el error y cerrar tampoco publica un archivo recortado.
    const next = try store.open(&table, "/a.bin", replace_flags);
    const big = [_]u8{5} ** 256;
    for (0..256) |_| _ = try store.write(&table, next, &big);
    try t.expectError(error.NoSpace, store.write(&table, next, "x"));
    try t.expectError(error.Discarded, store.write(&table, next, "x"));
    try t.expectError(error.Discarded, store.close(&table, next));
    try t.expectEqual(@as(?bool, true), try holds(&store, old));
    try t.expectEqualSlices(u8, std.mem.sliceAsBytes(tables), std.mem.sliceAsBytes(disk.sectors[0..Disk.data_start]));
}
test "volver a montar lee el disco, no lo que quedó en memoria" {
    var disk = try Disk.init();
    defer disk.deinit();
    disk.add(0, 'A', 1000, &.{ 7, 9 });
    var store = Store{ .device = &disk };
    try store.mount();
    const first = Save{ .path = "/a.bin", .size = 700, .seed = 1 };
    try put(&store, first, 256);
    const before = try t.allocator.dupe(Sector, disk.sectors);
    defer t.allocator.free(before);
    try put(&store, .{ .path = "/b.bin", .size = 700, .seed = 2 }, 256);
    @memcpy(disk.sectors, before); // otro volumen en su sitio
    try store.mount();
    const next = Save{ .path = "/c.bin", .size = 700, .seed = 3 };
    try put(&store, next, 256);
    try store.mount();
    try t.expectEqual(@as(?bool, true), try holds(&store, first));
    try t.expectEqual(@as(?bool, true), try holds(&store, next));
    try t.expectEqual(@as(?bool, null), try holds(&store, .{ .path = "/b.bin", .size = 700, .seed = 2 }));
}
test "el sobrante del último sector se escribe a cero, sin restos de otros datos" {
    var disk = try Disk.init();
    defer disk.deinit();
    var store = Store{ .device = &disk };
    try store.mount();
    try put(&store, .{ .path = "/a", .size = 512 + 200, .seed = 1 }, 256);
    const last = store.vol.files[0].extents.items[0].start + 1;
    const sector = &disk.sectors[Disk.data_start + @as(usize, last) - 2];
    for (sector[0..200], 512..) |b, i| try t.expectEqual(Disk.byte(1, i), b);
    for (sector[200..]) |b| try t.expectEqual(@as(u8, 0), b);
}
test "clústeres defectuosos: se evitan, siguen marcados y pueden dejar sin sitio" {
    var disk = try Disk.init();
    defer disk.deinit();
    const last: u16 = Disk.total - Disk.data_start + 1;
    for (2..last + 1) |c| disk.link(@intCast(c), 0xfff7);
    for ([_]u16{ 300, 301, 302, 600, 601, last }) |c| disk.link(c, 0);
    var store = Store{ .device = &disk };
    try store.mount();
    const small = Save{ .path = "/a", .size = 6 * 512, .seed = 1 };
    try put(&store, small, 256);
    try t.expectEqual(@as(u8, 3), store.vol.files[0].extents.count);
    try t.expectError(error.NoSpace, put(&store, .{ .path = "/a", .size = 1, .seed = 2 }, 256));
    try t.expectError(error.NoSpace, put(&store, .{ .path = "/b", .size = 1, .seed = 2 }, 256));
    try store.mount();
    try t.expectEqual(@as(?bool, true), try holds(&store, small));
    for (2..last + 1) |c| {
        const owned = std.mem.indexOfScalar(u16, &.{ 300, 301, 302, 600, 601, last }, @intCast(c)) != null;
        for ([_]usize{ 1, 33 }) |first| try t.expectEqual(!owned, fat.le16(&disk.sectors[first + c / 256], c % 256 * 2) == 0xfff7);
    }
    // Sitio de sobra pero en más de ocho trozos.
    for (400..440) |c| if (c % 2 == 0) disk.link(@intCast(c), 0);
    try put(&store, .{ .path = "/b", .size = 8 * 512, .seed = 3 }, 256);
    try t.expectError(error.NoSpace, put(&store, .{ .path = "/c", .size = 9 * 512, .seed = 4 }, 256));
}
test "trescientos guardados al azar: memoria y disco coinciden y no se pierde espacio" {
    var disk = try Disk.init();
    defer disk.deinit();
    var store = Store{ .device = &disk };
    try store.mount();
    var prng = std.Random.DefaultPrng.init(2031);
    const random = prng.random();
    var saves: [8]Save = undefined;
    const paths = [_][]const u8{ "/a", "/bb.x", "/note.txt", "/longname.bin", "/e-1", "/f_2.t", "/7", "/h.zig" };
    for (&saves, paths) |*save, path| save.* = .{ .path = path, .size = 0, .seed = 0 };
    for (&saves) |save| try put(&store, save, 1);
    for (0..300) |round| {
        const save = &saves[random.uintLessThan(usize, 8)];
        save.size = if (random.boolean()) random.uintLessThan(usize, 1200) else random.uintAtMost(usize, fat.max_file_bytes);
        save.seed = @truncate(round);
        try put(&store, save.*, random.intRangeAtMost(usize, 1, 256));
        if (round % 10 != 0) continue;
        var fresh = Store{ .device = &disk };
        try fresh.mount();
        try t.expect(try matches(&fresh, &saves, 8));
        var owned: usize = 0;
        for (fresh.vol.files[0..8], store.vol.files[0..8]) |*a, *b| {
            try t.expectEqualStrings(a.filename(), b.filename());
            try t.expectEqual(b.size, a.size);
            try t.expectEqual(b.slot, a.slot);
            try t.expectEqualSlices(fat.Extent, b.extents.items[0..b.extents.count], a.extents.items[0..a.extents.count]);
            owned += a.clusters();
        }
        var marked: usize = 0;
        for (2..Disk.total - Disk.data_start + 2) |c| marked += @intFromBool(fat.le16(&disk.sectors[1 + c / 256], c % 256 * 2) != 0);
        try t.expectEqual(owned, marked);
        try t.expectEqualSlices(u8, std.mem.sliceAsBytes(disk.sectors[1..33]), std.mem.sliceAsBytes(disk.sectors[33..65]));
    }
}
