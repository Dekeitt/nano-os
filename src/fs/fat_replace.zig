//! Reemplazo de un archivo completo (ADR 0032). La versión nueva se escribe en
//! clústeres sin dueño y un único sector de directorio la publica: un corte deja
//! el archivo viejo o el nuevo, enteros. Lo que quede marcado sin dueño en la FAT
//! no se repara al montar: se reutiliza, porque el volumen solo tiene los archivos
//! que Volume conoce. Supone que el dispositivo escribe cada sector entero o nada.
const std = @import("std");
const fat = @import("fat16.zig");
const bad_cluster = 0xfff7;
const last_cluster = 0xffff;

fn put16(s: []u8, off: usize, value: u16) void {
    std.mem.writeInt(u16, s[off..][0..2], value, .little);
}

pub const Replacement = struct {
    name: [11]u8,
    /// Archivo que se sustituye; null si es nuevo.
    file: ?usize,
    slot: u8,
    /// Un error al escribir descarta el reemplazo entero, aunque luego se cierre.
    failed: bool = false,
    /// La entrada de directorio ya pudo llegar al disco.
    published: bool = false,
    size: u32 = 0,
    extents: fat.Extents = .{},
    /// Últimos clústeres asignados, contiguos, que aún esperan en la página DMA.
    staged: u8 = 0,
    // Hueco en uso; [next, checked) ya se sabe libre de clústeres defectuosos.
    hole: fat.Extent = .{ .start = 0, .len = std.math.maxInt(u16) },
    next: u32 = 0,
    checked: u32 = 0,
    stop: u32 = 0,

    /// `path` ya pasó por Volume.find, que da el índice existente o null.
    pub fn begin(vol: *const fat.Volume, device: anytype, path: []const u8, file: ?usize) !Replacement {
        const name = try fat.encodeName(path);
        if (file) |i| return .{ .name = name, .file = file, .slot = vol.files[i].slot };
        if (vol.count == fat.max_files) return error.NoSpace;
        for (0..vol.geometry.root_sectors) |i| {
            const root = try device.view(vol.geometry.root_start + i, 1);
            for (0..16) |j| {
                if (root[j * 32] == 0 or root[j * 32] == 0xe5)
                    return .{ .name = name, .file = null, .slot = @intCast(i * 16 + j) };
            }
        }
        return error.NoSpace;
    }

    /// `tail` guarda el último sector a medias entre llamadas.
    pub fn append(r: *Replacement, vol: *const fat.Volume, device: anytype, tail: *fat.Sector, bytes: []const u8) !void {
        if (r.failed) return error.Discarded;
        errdefer r.failed = true;
        if (bytes.len > fat.max_file_bytes - r.size) return error.NoSpace;
        var pos: usize = 0;
        while (pos < bytes.len) {
            const off = r.size % 512;
            const n = @min(bytes.len - pos, 512 - off);
            @memcpy(tail[off..][0..n], bytes[pos..][0..n]);
            pos += n;
            r.size += @intCast(n);
            if (r.size % 512 == 0) try r.store(vol, device, tail);
        }
    }
    fn store(r: *Replacement, vol: *const fat.Volume, device: anytype, tail: *const fat.Sector) !void {
        const cluster = try r.allocate(vol, device);
        r.extents.push(cluster) catch return error.NoSpace;
        try device.stage(r.staged, tail);
        r.staged += 1;
        if (r.staged == @TypeOf(device.*).run_limit) try r.drain(vol, device);
    }
    /// Escribe lo que espera en la página DMA. Hay que llamarla antes de cualquier
    /// otra petición al dispositivo, sea de quien sea.
    pub fn drain(r: *Replacement, vol: *const fat.Volume, device: anytype) !void {
        if (r.staged == 0) return;
        errdefer r.failed = true;
        const count = r.staged;
        r.staged = 0;
        try device.writeRun(try vol.geometry.sector(@intCast(r.next - count)), count);
    }
    /// Del hueco más grande al más pequeño: los archivos quedan casi siempre
    /// contiguos. La FAT solo se consulta para evitar clústeres defectuosos.
    fn allocate(r: *Replacement, vol: *const fat.Volume, device: anytype) !u16 {
        while (r.next == r.checked) {
            try r.drain(vol, device);
            if (r.next == r.stop) {
                r.hole = vol.holeAfter(r.hole) orelse return error.NoSpace;
                r.next = r.hole.start;
                r.stop = r.next + r.hole.len;
            }
            const table = try device.view(1 + r.next / 256, 1);
            const end = @min(r.stop, (r.next / 256 + 1) * 256);
            while (r.next < end and fat.le16(table, r.next % 256 * 2) == bad_cluster) r.next += 1;
            r.checked = r.next;
            while (r.checked < end and fat.le16(table, r.checked % 256 * 2) != bad_cluster) r.checked += 1;
        }
        defer r.next += 1;
        return @intCast(r.next);
    }

    /// Si falla con `published` a cierto no se sabe qué versión quedó.
    pub fn commit(r: *Replacement, vol: *fat.Volume, device: anytype, buffer: *fat.Sector) !void {
        if (r.failed) return error.Discarded;
        const g = vol.geometry;
        if (r.size % 512 != 0) {
            @memset(buffer[r.size % 512 ..], 0);
            try r.store(vol, device, buffer);
        }
        try r.drain(vol, device);
        // `buffer` conserva el último sector de FAT hasta liberar la cadena vieja,
        // que suele estar en el mismo; el directorio se edita en la página DMA.
        var loaded: ?u32 = null;
        try relink(g, device, buffer, &loaded, &r.extents, true);
        const lba = g.root_start + r.slot / 16;
        const index: usize = r.slot % 16;
        if (r.file == null and index == 15 and r.slot / 16 + 1 < g.root_sectors) {
            // Al consumir el fin de directorio, el siguiente sector debe serlo ya.
            if ((try device.view(lba, 1))[15 * 32] == 0) {
                const following = try device.edit(lba + 1);
                if (following[0] != 0) {
                    following[0] = 0;
                    try device.writeRun(lba + 1, 1);
                }
            }
        }
        try device.flush();

        const root = try device.edit(lba);
        const entry = root[index * 32 ..][0..32];
        if (r.file == null) {
            if (entry[0] == 0 and index < 15) root[(index + 1) * 32] = 0;
            @memset(entry, 0);
            entry[0..11].* = r.name;
            entry[11] = 0x20;
        } else if (!std.mem.eql(u8, entry[0..11], &r.name)) return error.Corrupt;
        put16(entry, 26, if (r.extents.count == 0) 0 else r.extents.items[0].start);
        std.mem.writeInt(u32, entry[28..32], r.size, .little);
        r.published = true;
        try device.writeRun(lba, 1);
        try device.flush();

        var old: fat.Extents = .{};
        const f = if (r.file) |i| blk: {
            old = vol.files[i].extents;
            break :blk &vol.files[i];
        } else blk: {
            const f = &vol.files[vol.count];
            f.* = .{ .slot = r.slot };
            fat.decodeName(f, &r.name) catch unreachable; // encodeName la validó
            vol.count += 1;
            break :blk f;
        };
        f.size = r.size;
        f.extents = r.extents;
        // Ya confirmado. Si esto falla, los clústeres viejos quedan sin dueño.
        relink(g, device, buffer, &loaded, &old, false) catch {};
    }
};

/// Enlaza o libera una cadena en las dos FAT. La primera copia es la que manda:
/// las entradas con dueño son iguales en ambas desde el montaje. `loaded` es el
/// sector de FAT que ya contiene `buffer`.
fn relink(g: fat.Geometry, device: anytype, buffer: *fat.Sector, loaded: *?u32, chain: *const fat.Extents, link: bool) !void {
    const extents = chain.items[0..chain.count];
    for (extents, 0..) |e, i| {
        for (e.start..e.next()) |c| {
            const index: u32 = @intCast(c / 256);
            if (loaded.* != index) {
                if (i != 0 or c != e.start) try mirror(g, device, buffer, loaded.*.?);
                loaded.* = null; // no confiar en una lectura incompleta
                try device.readSector(1 + index, buffer);
                loaded.* = index;
            }
            const next: u16 = if (c + 1 < e.next()) @intCast(c + 1) else if (i + 1 < extents.len) extents[i + 1].start else last_cluster;
            put16(buffer, c % 256 * 2, if (link) next else 0);
        }
    }
    if (extents.len != 0) try mirror(g, device, buffer, loaded.*.?);
}
fn mirror(g: fat.Geometry, device: anytype, buffer: *const fat.Sector, index: u32) !void {
    try device.stage(0, buffer);
    try device.writeRun(1 + index, 1);
    // Escribir no cambia la página: la segunda copia sale de los mismos bytes.
    try device.writeRun(1 + g.fat_size + index, 1);
}
