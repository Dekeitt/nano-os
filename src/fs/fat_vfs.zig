//! Adaptador FAT16 de la ABI VFS existente: offsets por handle y lectura peek/commit.
//! Dos formas de escribir: dentro de un archivo de un clúster, sin cambiar su tamaño,
//! o reemplazar el archivo entero (crear/truncar), que se confirma al cerrar.
const fat = @import("fat16.zig");
const std = @import("std");
const Replacement = @import("fat_replace.zig").Replacement;
/// Handle.file del único reemplazo en curso; nunca es un índice válido.
const replacing = fat.max_files;
const create = 4;
const truncate = 8;
const Handle = struct { file: ?usize = null, flags: u8 = 0, offset: usize = 0 };
pub const Table = struct {
    handles: [4]Handle = [_]Handle{.{}} ** 4,
    fn get(t: *Table, fd: u64) !*Handle {
        if (fd < 3 or fd >= 7) return error.BadFd;
        const h = &t.handles[@intCast(fd-3)];
        if (h.file == null) return error.BadFd;
        return h;
    }
};
pub fn Store(comptime Device: type) type {
    return StoreConfigured(Device, true);
}
// La variante sin caché se usa únicamente en el benchmark A/B.
pub fn StoreConfigured(comptime Device: type, comptime cached: bool) type {
    return struct {
        const Self = @This();
        device: *Device,
        vol: fat.Volume = .{},
        scratch: fat.Sector = undefined,
        read_buffer: [256]u8 = undefined,
        // Uno por volumen. Mientras exista, scratch guarda su último sector.
        replacement: ?Replacement = null,
        /// Un fallo al publicar: no se sabe qué hay en el disco hasta remontar.
        uncertain: bool = false,
        pub fn mount(s: *Self) !void {
            s.replacement = null;
            s.uncertain = true;
            s.device.forget();
            try s.vol.mountConfigured(s.device, cached);
            s.uncertain = false;
        }
        pub fn nameAt(s: *const Self, ordinal: u64) ?[]const u8 {
            if (ordinal >= s.vol.count) return null;
            return s.vol.files[@intCast(ordinal)].filename();
        }
        pub fn open(s: *Self, t: *Table, path: []const u8, flags: u64) !u64 {
            if (flags & 3 == 0 or flags & ~@as(u64, 15) != 0 or
                (flags & (create | truncate) != 0 and flags & 2 == 0)) return error.Invalid;
            if (s.uncertain) return error.VolumeUncertain;
            const existing: ?usize = s.vol.find(path) catch |err| switch (err) {
                error.NoEntry => if (flags & create != 0) null else return err,
                else => return err,
            };
            const replace = existing == null or flags & truncate != 0;
            if (flags & 2 != 0 and s.device.read_only) return error.AccessDenied;
            if (existing) |i| {
                const f = &s.vol.files[i];
                if (flags & 2 != 0 and (f.readonly or (!replace and f.clusters() != 1))) return error.AccessDenied;
            }
            const free = for (&t.handles, 0..) |*h, i| {
                if (h.file == null) break i;
            } else return error.TooManyFiles;
            if (replace) {
                // Solo escritura: no se puede leer una versión a medias.
                if (!cached or flags & 1 != 0) return error.AccessDenied;
                if (s.replacement != null) return error.Busy;
                if (existing) |i| if (s.vol.files[i].opens != 0) return error.Busy;
                s.replacement = try Replacement.begin(&s.vol, s.device, path, existing);
            } else {
                if (s.replacement) |*r| if (r.file != null and r.file == existing) return error.Busy;
                s.vol.files[existing.?].opens += 1;
            }
            t.handles[free] = .{ .file = if (replace) replacing else existing, .flags = @intCast(flags) };
            return free + 3;
        }
        /// El descriptor queda libre también si falla. Cerrar un reemplazo lo confirma.
        pub fn close(s: *Self, t: *Table, fd: u64) !void {
            const h = try t.get(fd);
            const file = h.file.?;
            h.* = .{};
            if (file != replacing) {
                s.vol.files[file].opens -|= 1;
                return;
            }
            defer s.abandon();
            const r = &s.replacement.?;
            r.commit(&s.vol, s.device, &s.scratch) catch |err| {
                s.uncertain = r.published;
                return err;
            };
        }
        /// Sin sectores en espera: los de un reemplazo descartado no se escriben.
        fn abandon(s: *Self) void {
            s.replacement = null;
            s.device.page.waiting = 0;
        }
        /// Fin del proceso: un reemplazo sin cerrar se abandona sin tocar el disco.
        pub fn closeAll(s: *Self, t: *Table) usize {
            var count: usize = 0;
            for (&t.handles) |*h| {
                const file = h.file orelse continue;
                if (file == replacing) s.abandon() else s.vol.files[file].opens -|= 1;
                h.* = .{};
                count += 1;
            }
            return count;
        }
        pub fn peekRead(s: *Self, t: *Table, fd: u64, requested: usize) ![]const u8 {
            const h = try t.get(fd);
            if (h.flags & 1 == 0) return error.AccessDenied;
            if (requested > s.read_buffer.len) return error.Invalid;
            if (s.uncertain) return error.VolumeUncertain;
            // Leer puede escribir antes lo que espera de un reemplazo: si falla, se descarta.
            errdefer if (s.replacement) |*r| {
                r.failed = true;
            };
            const f = &s.vol.files[h.file.?];
            if (h.offset > f.size) return error.Corrupt;
            const length = @min(requested, f.size-h.offset);
            var pos: usize = 0;
            while (pos < length) {
                const off = h.offset+pos;
                const run = try f.runAt(off/512);
                const lba = try s.vol.geometry.sector(run.start);
                const sector = if (cached)
                    try s.device.view(lba, @min(run.len, Device.run_limit))
                else blk: {
                    try s.device.readSector(lba, &s.scratch);
                    break :blk &s.scratch;
                };
                const n = @min(length-pos, 512-off%512);
                @memcpy(s.read_buffer[pos..][0..n], sector[off%512..][0..n]);
                pos += n;
            }
            return s.read_buffer[0..length];
        }
        pub fn commitRead(_: *Self, t: *Table, fd: u64, n: usize) void {
            (t.get(fd) catch unreachable).offset += n;
        }
        pub fn checkWrite(s: *Self, t: *Table, fd: u64) !void {
            const h = try t.get(fd);
            if (s.uncertain) return error.VolumeUncertain;
            if (h.file == replacing) return;
            if (h.flags & 2 != 0 and s.replacement != null) return error.Busy; // scratch ocupado
            const f = &s.vol.files[h.file.?];
            if (s.device.read_only or h.flags & 2 == 0 or f.readonly or f.clusters() != 1)
                return error.AccessDenied;
        }
        pub fn write(s: *Self, t: *Table, fd: u64, bytes: []const u8) !usize {
            try s.checkWrite(t, fd);
            const h = try t.get(fd);
            if (h.file == replacing) {
                try s.replacement.?.append(&s.vol, s.device, &s.scratch, bytes);
                return bytes.len;
            }
            const f = &s.vol.files[h.file.?];
            if (h.offset > f.size or bytes.len > f.size-h.offset) return error.NoSpace;
            if (bytes.len == 0) return 0;
            const lba = try s.vol.geometry.sector(f.extents.items[0].start);
            // RMW siempre fresco. El dispositivo olvida lo que leyó por adelantado
            // en cada petición, también si falla: no se devuelven bytes antiguos.
            try s.device.readSector(lba, &s.scratch);
            @memcpy(s.scratch[h.offset..][0..bytes.len], bytes);
            try s.device.writeSector(lba, &s.scratch);
            try s.device.flush();
            h.offset += bytes.len;
            return bytes.len;
        }
    };
}
