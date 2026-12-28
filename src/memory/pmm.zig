//! Asignador de páginas físicas de 4 KiB, sin heap ni MMU.
const ranges = @import("region.zig");
const Range = ranges.Range;
pub const page_size: u64 = 4096;
pub const max_pages = 64 * 1024 * 1024 / page_size;
const max_words = max_pages / 64;
const Region = struct { base: u64, count: usize, first: usize };
pub const State = enum { outside, reserved, free, allocated };
// Contadores del benchmark únicamente; no son campos del Allocator.
pub const RunChecks = struct { search: usize = 0, validate: usize = 0, updates: usize = 0 };

inline fn wordMask(index: usize, length: usize) u64 {
    return if (length == 64) ~@as(u64, 0) else
        ((@as(u64, 1) << @as(u6, @intCast(length))) - 1) << @as(u6, @intCast(index % 64));
}

inline fn chunkLength(index: usize, end: usize) usize {
    return @min(end - index, 64 - index % 64);
}

pub const Allocator = struct {
    regions: [ranges.max_ram_regions]Region,
    region_count: usize,
    total_pages: usize,
    reserved_pages: usize,
    free_pages: usize,
    hint: usize,
    used: [max_words]u64,
    reserved: [max_words]u64,

    pub fn init(self: *Allocator, ram: []const Range, reservations: []const Range) !void {
        self.region_count = 0;
        self.total_pages = 0;
        self.reserved_pages = 0;
        self.free_pages = 0;
        self.hint = 0;
        if (ram.len > self.regions.len) return error.TooManyRegions;
        for (ram) |r| {
            const end = try r.end();
            const top = end - end % page_size;
            const extra = (page_size - r.start % page_size) % page_size;
            if (extra >= r.size) continue;
            const base = r.start + extra;
            if (top <= base) continue;
            const count = (top - base) / page_size;
            if (count > max_pages - self.total_pages) return error.CapacityExceeded;
            self.regions[self.region_count] = .{ .base = base, .count = @intCast(count), .first = 0 };
            self.region_count += 1;
            self.total_pages += @intCast(count);
        }
        if (self.total_pages == 0) return error.NoMemory;
        // Ordenar solo los descriptores de intervalos, no las páginas.
        var i: usize = 1;
        while (i < self.region_count) : (i += 1) {
            const item = self.regions[i];
            var j = i;
            while (j > 0 and self.regions[j - 1].base > item.base) : (j -= 1)
                self.regions[j] = self.regions[j - 1];
            self.regions[j] = item;
        }
        var first: usize = 0;
        var previous_end: u64 = 0;
        for (self.regions[0..self.region_count]) |*r| {
            if (r.base < previous_end) return error.OverlappingMemory;
            previous_end = r.base + @as(u64, r.count) * page_size;
            r.first = first;
            first += r.count;
        }
        self.free_pages = self.total_pages;
        @memset(&self.used, ~@as(u64, 0));
        @memset(&self.reserved, ~@as(u64, 0));
        for (0..self.wordCount()) |word| {
            const remaining = self.total_pages - word * 64;
            const invalid: u64 = if (remaining >= 64) 0 else
                ~((@as(u64, 1) << @as(u6, @intCast(remaining))) - 1);
            self.used[word] = invalid;
            self.reserved[word] = invalid;
        }
        for (reservations) |r| try self.reserve(r);
    }

    /// Solo arranque directo: tras consumir el DTB, guardar una página y el
    /// kernel, sin retirar reservas reales del firmware ni consumir sus slots.
    /// No hay operación general de "desreservar" en tiempo de ejecución.
    pub fn initBoot(self: *Allocator, map: *const ranges.MemoryMap, base: u64, kernel: Range, reclaim: bool) !void {
        const end = try kernel.end();
        if ((base | kernel.start | end) % page_size != 0 or kernel.start <= base or kernel.size == 0)
            return error.InvalidKernelBounds;
        const boot = Range{ .start = base, .size = end - base };
        if (!map.contains(boot)) return error.BootOutsideRAM;
        for (map.reservedRanges()) |r| {
            const top = try r.end();
            if (r.start < end and top > kernel.start) return error.KernelOverlapsReservation;
        }
        try self.init(map.ramRanges(), map.reservedRanges());
        try self.reserve(.{ .start = base, .size = if (reclaim) page_size else boot.size });
        if (reclaim) try self.reserve(kernel);
    }

    fn reserve(self: *Allocator, r: Range) !void {
        const end = try r.end();
        if (r.size == 0) return;
        for (self.regions[0..self.region_count]) |reg| {
            const top = reg.base + @as(u64, reg.count) * page_size;
            const start = @max(r.start, reg.base);
            const stop = @min(end, top);
            if (start >= stop) continue;
            const lo = reg.first + (start - reg.base) / page_size;
            const hi = reg.first + (stop - reg.base - 1) / page_size + 1;
            for (lo..hi) |index| {
                const mask = bit(index);
                const word = index / 64;
                if (self.reserved[word] & mask != 0) continue;
                self.reserved[word] |= mask;
                self.used[word] |= mask;
                self.reserved_pages += 1;
                self.free_pages -= 1;
            }
        }
    }

    fn bit(index: usize) u64 {
        return @as(u64, 1) << @as(u6, @intCast(index % 64));
    }

    fn wordCount(self: *const Allocator) usize {
        return (self.total_pages + 63) / 64;
    }

    pub fn bitmapBytes(self: *const Allocator) usize {
        return self.wordCount() * 2 * @sizeOf(u64);
    }

    pub fn storageBytes() usize {
        return max_words * 2 * @sizeOf(u64);
    }

    fn indexOf(self: *const Allocator, addr: u64) ?usize {
        if (addr % page_size != 0) return null;
        for (self.regions[0..self.region_count]) |r| {
            if (addr < r.base) break;
            const offset = (addr - r.base) / page_size;
            if (offset < r.count) return r.first + @as(usize, @intCast(offset));
        }
        return null;
    }

    pub fn addressAt(self: *const Allocator, index: usize) ?u64 {
        for (self.regions[0..self.region_count]) |r| {
            if (index >= r.first and index - r.first < r.count)
                return r.base + @as(u64, @intCast(index - r.first)) * page_size;
        }
        return null;
    }

    pub fn state(self: *const Allocator, addr: u64) State {
        const index = self.indexOf(addr) orelse return .outside;
        const mask = bit(index);
        if (self.reserved[index / 64] & mask != 0) return .reserved;
        return if (self.used[index / 64] & mask != 0) .allocated else .free;
    }

    /// ¿El tramo lógico describe RAM físicamente contigua, no reservada?
    /// Incluye páginas asignadas (p. ej. las propias tablas de la MMU).
    /// Los índices están ordenados por PA, sin duplicados, y los sucesivos
    /// distan al menos una página. Si los extremos coinciden, no hay huecos.
    /// El backend de referencia conserva el recorrido H23; contar consultas
    /// solo en builds de benchmark (sin estado persistente).
    pub fn unreservedRun(self: *const Allocator, first: usize, base: u64, count: usize,
        comptime by_word: bool, comptime measure: bool, checks: *usize) bool
    {
        if (count == 0 or first >= self.total_pages or count > self.total_pages - first or base % page_size != 0)
            return false;
        const last = @addWithOverflow(base, @as(u64, count - 1) * page_size);
        if (last[1] != 0) return false;
        if (by_word) {
            if (self.addressAt(first) != base or self.addressAt(first + count - 1) != last[0])
                return false;
            var index = first;
            const end = first + count;
            while (index < end) {
                const length = chunkLength(index, end);
                const mask = wordMask(index, length);
                if (measure) checks.* += 1;
                if (self.reserved[index / 64] & mask != 0) return false;
                index += length;
            }
        } else {
            for (0..count) |offset| {
                const addr = base + @as(u64, offset) * page_size;
                if (measure) checks.* += 1;
                if (self.addressAt(first + offset) != addr or self.state(addr) == .reserved)
                    return false;
            }
        }
        return true;
    }

    /// Solo desde un contexto serializado; con multitarea, IRQ enmascaradas.
    pub fn allocate(self: *Allocator) ?u64 {
        if (self.free_pages == 0) return null;
        while (self.hint < self.wordCount()) : (self.hint += 1) {
            const free_bits = ~self.used[self.hint];
            if (free_bits == 0) continue;
            const offset: usize = @ctz(free_bits);
            const index = self.hint * 64 + offset;
            const addr = self.addressAt(index) orelse return null;
            self.used[self.hint] |= bit(index);
            self.free_pages -= 1;
            return addr;
        }
        return null;
    }

    /// Reserva transaccional de un tramo físicamente contiguo en una región.
    /// No usa la pista como límite: un tramo puede comenzar antes de ella.
    pub fn allocateRun(self: *Allocator, count: usize) ?u64 {
        return self.allocateRunWith(count, true, false, undefined);
    }

    pub fn allocateRunWith(self: *Allocator, count: usize, comptime by_word: bool, comptime measure: bool, checks: *RunChecks) ?u64 {
        if (count == 0 or count > self.free_pages) return null;
        for (self.regions[0..self.region_count]) |reg| {
            if (reg.count < count) continue;
            const first = self.findRun(reg, count, by_word, measure, checks) orelse continue;
            self.updateRun(first, count, true, by_word, measure, checks);
            self.free_pages -= count;
            return reg.base + @as(u64, first - reg.first) * page_size;
        }
        return null;
    }

    fn findRun(self: *const Allocator, reg: Region, count: usize, comptime by_word: bool, comptime measure: bool, checks: *RunChecks) ?usize {
        var length: usize = 0;
        const end = reg.first + reg.count;
        if (by_word) {
            var index = reg.first;
            while (index < end) {
                // No se atraviesa el límite de región, aun si dos regiones
                // son físicamente adyacentes o comparten palabra lógica.
                const n = chunkLength(index, end);
                const mask = wordMask(0, n);
                const busy = (self.used[index / 64] >> @as(u6, @intCast(index % 64))) & mask;
                if (measure) checks.search += 1;

                // Primero el prefijo, que puede completar el sufijo de la
                // palabra anterior. Un tramo >64 nunca nace y termina aquí.
                const prefix = @min(n, @as(usize, @ctz(busy)));
                if (length + prefix >= count) return index - length;
                if (prefix == n) {
                    length += n;
                } else {
                    if (count <= n) {
                        // Marcar los posibles inicios de un run libre sin
                        // recorrer cada alternancia de bits. Duplicar el
                        // ancho comprobado por AND de dos ventanas y usar
                        // una última ventana solapada para count no potencia
                        // de dos. Todos los bits fuera del chunk son cero.
                        var starts = mask ^ busy;
                        var width: usize = 1;
                        while (width * 2 <= count) : (width *= 2) {
                            starts &= starts >> @as(u6, @intCast(width));
                        }
                        if (width < count)
                            starts &= starts >> @as(u6, @intCast(count - width));
                        if (starts != 0) return index + @as(usize, @ctz(starts));
                    }
                    // Sufijo libre después del bit ocupado más alto.
                    length = n - (64 - @as(usize, @clz(busy)));
                }
                index += n;
            }
        } else {
            for (reg.first..end) |index| {
                if (measure) checks.search += 1;
                if (self.used[index / 64] & bit(index) != 0) {
                    length = 0;
                    continue;
                }
                length += 1;
                if (length == count) return index + 1 - count;
            }
        }
        return null;
    }

    fn updateRun(self: *Allocator, first: usize, count: usize, comptime occupy: bool, comptime by_word: bool, comptime measure: bool, checks: *RunChecks) void {
        const end = first + count;
        var index = first;
        while (index < end) {
            const length = if (by_word) chunkLength(index, end) else 1;
            const mask = if (by_word) wordMask(index, length) else bit(index);
            if (occupy) self.used[index / 64] |= mask else self.used[index / 64] &= ~mask;
            if (measure) checks.updates += 1;
            index += length;
        }
    }

    /// Libera un tramo del mismo dominio físico después de validar todas las
    /// páginas. El propietario debe conservar base y longitud correctas.
    pub fn freeRun(self: *Allocator, addr: u64, count: usize) !void {
        return self.freeRunWith(addr, count, true, false, undefined);
    }

    pub fn freeRunWith(self: *Allocator, addr: u64, count: usize, comptime by_word: bool, comptime measure: bool, checks: *RunChecks) !void {
        if (count == 0 or count > self.total_pages) return error.InvalidRun;
        if (addr % page_size != 0) return error.Unaligned;
        const first = self.indexOf(addr) orelse return error.OutsideMemory;
        var in_region = false;
        for (self.regions[0..self.region_count]) |reg| {
            if (first >= reg.first and first - reg.first < reg.count) {
                in_region = count <= reg.count - (first - reg.first);
                break;
            }
        }
        if (!in_region) return error.InvalidRun;
        if (by_word) {
            var index = first;
            const end = first + count;
            while (index < end) {
                const length = chunkLength(index, end);
                const mask = wordMask(index, length);
                const reserved = self.reserved[index / 64];
                const bad = (reserved | ~self.used[index / 64]) & mask;
                if (measure) checks.validate += 2;
                // Conservar exactamente el error del primer bit inválido;
                // no priorizar una reserva posterior sobre un DoubleFree.
                if (bad != 0) {
                    const invalid = @as(u64, 1) << @as(u6, @intCast(@ctz(bad)));
                    return if (reserved & invalid != 0) error.ReservedPage else error.DoubleFree;
                }
                index += length;
            }
        } else {
            for (first..first + count) |i| {
                if (measure) checks.validate += 1;
                if (self.reserved[i / 64] & bit(i) != 0) return error.ReservedPage;
                if (measure) checks.validate += 1;
                if (self.used[i / 64] & bit(i) == 0) return error.DoubleFree;
            }
        }
        // Solo mutar tras validar el tramo completo.
        self.updateRun(first, count, false, by_word, measure, checks);
        self.free_pages += count;
        self.hint = @min(self.hint, first / 64);
    }

    pub fn free(self: *Allocator, addr: u64) !void {
        if (addr % page_size != 0) return error.Unaligned;
        const index = self.indexOf(addr) orelse return error.OutsideMemory;
        const word = index / 64;
        const mask = bit(index);
        if (self.reserved[word] & mask != 0) return error.ReservedPage;
        if (self.used[word] & mask == 0) return error.DoubleFree;
        self.used[word] &= ~mask;
        self.free_pages += 1;
        self.hint = @min(self.hint, word);
    }
};

test "regiones dispersas, reserva parcial superpuesta y agotamiento" {
    const t = @import("std").testing;
    var a: Allocator = undefined;
    try a.init(&.{
        .{ .start = 0x100000, .size = 5 * page_size },
        .{ .start = 0x1000, .size = 70 * page_size },
    }, &.{
        .{ .start = 0x1fff, .size = 2 },
        .{ .start = 0x2000, .size = page_size },
    });
    try t.expectEqual(@as(usize, 75), a.total_pages);
    try t.expectEqual(@as(usize, 2), a.reserved_pages);
    try t.expectEqual(@as(usize, 73), a.free_pages);
    try t.expectEqual(@as(usize, 32), a.bitmapBytes());
    try t.expectEqual(State.outside, a.state(0x80000));
    try t.expectError(error.ReservedPage, a.free(0x1000));
    try t.expectError(error.Unaligned, a.free(0x3001));
    try t.expectError(error.OutsideMemory, a.free(0x80000));
    var last: u64 = 0;
    for (0..73) |_| {
        const addr = a.allocate() orelse return error.EarlyExhaustion;
        try t.expect(addr > last);
        try t.expectEqual(State.allocated, a.state(addr));
        last = addr;
    }
    try t.expectEqual(@as(u64, 0x104000), last);
    try t.expect(a.allocate() == null);
    try a.free(0x3000);
    try t.expectError(error.DoubleFree, a.free(0x3000));
    try t.expectEqual(@as(?u64, 0x3000), a.allocate());
    try t.expect(a.allocate() == null);
}

test "alineación hacia dentro, límites y desbordamiento" {
    const t = @import("std").testing;
    var a: Allocator = undefined;
    try a.init(&.{.{ .start = 1, .size = 3 * page_size - 2 }}, &.{});
    try t.expectEqual(@as(usize, 1), a.total_pages);
    try t.expectEqual(@as(?u64, page_size), a.allocate());
    try t.expect(a.allocate() == null);
    try t.expectError(error.AddressOverflow, a.init(&.{.{ .start = ~@as(u64, 0), .size = 2 }}, &.{}));
    try t.expectError(error.CapacityExceeded, a.init(&.{.{ .start = 0, .size = (max_pages + 1) * page_size }}, &.{}));
    try t.expectError(error.OverlappingMemory, a.init(&.{
        .{ .start = 0x1000, .size = 2 * page_size },
        .{ .start = 0x2000, .size = page_size },
    }, &.{}));
}


test "tramos contiguos: huecos, regiones separadas, rollback y reuso" {
    const t = @import("std").testing;
    var a: Allocator = undefined;
    try a.init(&.{
        .{ .start = 0x1000, .size = 4 * page_size },
        .{ .start = 0x9000, .size = 3 * page_size },
    }, &.{.{ .start = 0x2000, .size = page_size }});
    try t.expectEqual(@as(?u64, null), a.allocateRun(4));
    try t.expectEqual(@as(?u64, null), a.allocateRun(0));
    try t.expectEqual(@as(usize, 6), a.free_pages);
    try t.expectEqual(@as(?u64, 0x3000), a.allocateRun(2));
    try t.expectEqual(@as(?u64, 0x9000), a.allocateRun(3));
    try t.expectEqual(@as(usize, 1), a.free_pages);
    try t.expectError(error.ReservedPage, a.freeRun(0x2000, 3));
    try t.expectError(error.InvalidRun, a.freeRun(0x4000, 2));
    try t.expectEqual(State.allocated, a.state(0x3000));
    try a.free(0x3000);
    try t.expectError(error.DoubleFree, a.freeRun(0x3000, 2));
    try t.expectEqual(State.allocated, a.state(0x4000));
    try a.free(0x4000);
    try a.freeRun(0x9000, 3);
    try t.expectEqual(@as(usize, 6), a.free_pages);
    try t.expectEqual(@as(?u64, 0x3000), a.allocateRun(2));
    try a.freeRun(0x3000, 2);
    try t.expectEqual(@as(?u64, 0x1000), a.allocate());
}

test "tramo atraviesa palabra de bitmap sin atravesar región" {
    const t = @import("std").testing;
    var a: Allocator = undefined;
    try a.init(&.{.{ .start = 0x1000, .size = 70 * page_size }},
        &.{.{ .start = 0x1000, .size = 63 * page_size }});
    const addr = 64 * page_size;
    try t.expectEqual(@as(?u64, addr), a.allocateRun(4));
    try t.expectEqual(@as(usize, 3), a.free_pages);
    try a.freeRun(addr, 4);
    try t.expectEqual(@as(usize, 7), a.free_pages);
    try t.expectEqual(@as(?u64, addr), a.allocate());
}

test "arranque: hueco reclamable, reservas parciales y adyacentes, guarda y kernel" {
    const t = @import("std").testing;
    const base: u64 = 0x40000000;
    const kernel = Range{ .start = base + 8 * page_size, .size = 2 * page_size };
    var map: ranges.MemoryMap = .{};
    try map.addRam(.{ .start = base, .size = 16 * page_size });
    // Un rango cruza dos páginas; el último byte del hueco también se reserva.
    try map.addReserved(.{ .start = base + 2 * page_size - 1, .size = 2 });
    try map.addReserved(.{ .start = kernel.start - 1, .size = 1 });
    try map.addReserved(.{ .start = base + 12 * page_size, .size = 1 });
    var a: Allocator = undefined;
    try a.initBoot(&map, base, kernel, false);
    try t.expectEqual(@as(usize, 5), a.free_pages);
    try a.initBoot(&map, base, kernel, true);
    try t.expectEqual(@as(usize, 9), a.free_pages);
    for ([_]usize{ 0, 1, 2, 7, 8, 9, 12 }) |i| {
        try t.expectEqual(State.reserved, a.state(base + i * page_size));
        try t.expectError(error.ReservedPage, a.free(base + i * page_size));
    }
    try t.expectEqual(@as(?u64, base + 3 * page_size), a.allocateRun(4));
    try a.freeRun(base + 3 * page_size, 4);
    for ([_]usize{ 3, 4, 5, 6, 10, 11, 13, 14, 15 }) |i|
        try t.expectEqual(@as(?u64, base + i * page_size), a.allocate());
    try t.expect(a.allocate() == null);
}

test "arranque: sin hueco util, mapa lleno, errores sin liberar reservas" {
    const t = @import("std").testing;
    const base: u64 = 0x40000000;
    const kernel = Range{ .start = base + 2 * page_size, .size = page_size };
    var map: ranges.MemoryMap = .{};
    var a: Allocator = undefined;
    try t.expectError(error.BootOutsideRAM, a.initBoot(&map, base, kernel, true));
    try map.addRam(.{ .start = base, .size = 4 * page_size });
    // Todos los slots reales ocupados; la reserva del kernel no usa otro.
    for (0..ranges.max_reserved_regions) |_| try map.addReserved(.{ .start = base + page_size, .size = 1 });
    try a.initBoot(&map, base, kernel, true);
    try t.expectEqual(@as(usize, 1), a.free_pages);
    try t.expectEqual(@as(?u64, base + 3 * page_size), a.allocate());
    try t.expect(a.allocate() == null);
    map.reserved[0] = .{ .start = kernel.start - 1, .size = 2 };
    try t.expectError(error.KernelOverlapsReservation, a.initBoot(&map, base, kernel, true));
    try t.expectError(error.InvalidKernelBounds, a.initBoot(&map, base + 1, kernel, true));
    try t.expectError(error.InvalidKernelBounds, a.initBoot(&map, base, .{ .start = base, .size = page_size }, true));
    try t.expectError(error.AddressOverflow, a.initBoot(&map, base, .{ .start = ~@as(u64, 0), .size = 2 }, true));
}


test "consulta por palabras: 512 hojas alineadas, 8/9 palabras, asignadas y márgenes" {
    const t = @import("std").testing;
    var a: Allocator = undefined;
    const base: u64 = 0x200000;
    try a.init(&.{.{ .start = base, .size = 600 * page_size }}, &.{
        .{ .start = base + 512 * page_size, .size = 1 },
    });
    _ = a.allocate() orelse return error.OutOfMemory;
    var slow: usize = 0;
    var fast: usize = 0;
    try t.expect(a.unreservedRun(0, base, 512, false, true, &slow));
    try t.expect(a.unreservedRun(0, base, 512, true, true, &fast));
    try t.expectEqual(@as(usize, 512), slow);
    try t.expectEqual(@as(usize, 8), fast);
    try t.expect(!a.unreservedRun(1, base + page_size, 512, true, false, &fast));
    try t.expect(!a.unreservedRun(0, base, 0, true, false, &fast));
    try t.expect(!a.unreservedRun(599, base + 599 * page_size, 2, true, false, &fast));
    try t.expect(!a.unreservedRun(0, base + 1, 1, true, false, &fast));
    try t.expect(!a.unreservedRun(600, base, 1, true, false, &fast));
    try t.expect(!a.unreservedRun(0, ~@as(u64, 0) - (page_size - 1), 2, true, false, &fast));
    try t.expectEqual(@as(usize, 8), fast); // instrumentación eliminable

    // Tres páginas anteriores desplazan el índice lógico, aunque PA esté
    // alineada a 2 MiB. Dos regiones físicamente adyacentes deben funcionar.
    try a.init(&.{
        .{ .start = base + 257 * page_size, .size = 343 * page_size },
        .{ .start = base, .size = 257 * page_size },
        .{ .start = 0x1000, .size = 3 * page_size },
    }, &.{.{ .start = base - 1, .size = 1 }});
    fast = 0;
    try t.expect(a.unreservedRun(3, base, 512, true, true, &fast));
    try t.expectEqual(@as(usize, 9), fast);
    try t.expect(!a.unreservedRun(2, 0x3000, 512, true, false, &fast));
    try t.expect(!a.unreservedRun(3, base + page_size, 512, true, false, &fast));
}

test "consulta por palabras: diferencial determinista con reservas parciales y huecos" {
    const t = @import("std").testing;
    var a: Allocator = undefined;
    const base: u64 = 0x1000;
    try a.init(&.{
        .{ .start = base + 67 * page_size, .size = 70 * page_size },
        .{ .start = base, .size = 67 * page_size },
        .{ .start = base + 140 * page_size, .size = 131 * page_size },
    }, &.{
        .{ .start = base + 64 * page_size - 1, .size = 2 },
        .{ .start = base + 72 * page_size, .size = 1 },
        .{ .start = base + 142 * page_size + 1, .size = 1 },
    });
    _ = a.allocate() orelse return error.OutOfMemory;
    var ignored: usize = 0;
    var pass: usize = 0;
    var fail: usize = 0;
    // Todos los índices iniciales, longitudes que cruzan bits/palabras,
    // últimos bits de la región, agujeros y extremos de bitmap.
    for (0..a.total_pages + 1) |first| {
        const addr = a.addressAt(first) orelse base;
        for ([_]usize{0, 1, 2, 3, 7, 31, 63, 64, 65, 127, 128, 129, 256, 512}) |count| {
            const expected = a.unreservedRun(first, addr, count, false, false, &ignored);
            try t.expectEqual(expected, a.unreservedRun(first, addr, count, true, false, &ignored));
            if (expected) pass += 1 else fail += 1;
        }
    }
    var seed: u32 = 0x4e414e4f;
    for (0..4096) |_| {
        seed = seed *% 1664525 +% 1013904223;
        const first = @as(usize, seed) % (a.total_pages + 2);
        seed = seed *% 1664525 +% 1013904223;
        const count = @as(usize, seed) % 300;
        const addr = a.addressAt(first) orelse base;
        const expected = a.unreservedRun(first, addr, count, false, false, &ignored);
        try t.expectEqual(expected, a.unreservedRun(first, addr, count, true, false, &ignored));
        if (expected) pass += 1 else fail += 1;
    }
    try t.expect(pass > 0 and fail > 0);
    try t.expectEqual(@as(usize, 0), ignored);
}

fn expectRunState(a: *const Allocator, b: *const Allocator) !void {
    const t = @import("std").testing;
    try t.expectEqual(a.free_pages, b.free_pages);
    try t.expectEqual(a.reserved_pages, b.reserved_pages);
    try t.expectEqual(a.hint, b.hint);
    try t.expectEqualSlices(u64, &a.used, &b.used);
    try t.expectEqualSlices(u64, &a.reserved, &b.reserved);
}

fn compareFree(a: *Allocator, b: *Allocator, addr: u64, n: usize) !void {
    const t = @import("std").testing;
    if (a.freeRunWith(addr, n, false, false, undefined)) |_| {
        try b.freeRunWith(addr, n, true, false, undefined);
    } else |err| {
        try t.expectError(err, b.freeRunWith(addr, n, true, false, undefined));
    }
    try expectRunState(a, b);
}

test "PMM contiguo: todos los patrones de 8 bits con cruce de palabra" {
    const t = @import("std").testing;
    var a: Allocator = undefined;
    var b: Allocator = undefined;
    const base: u64 = 0x1000;
    for (0..256) |pattern| {
        try a.init(&.{.{ .start = base, .size = 70 * page_size }}, &.{
            .{ .start = base, .size = 60 * page_size },
            .{ .start = base + 68 * page_size, .size = 2 * page_size },
        });
        // Ocupación no reservada en los ocho bits 60..67.
        for (0..8) |offset| {
            if (pattern & (@as(usize, 1) << @as(u3, @intCast(offset))) == 0) continue;
            const i = 60 + offset;
            a.used[i / 64] |= Allocator.bit(i);
            a.free_pages -= 1;
        }
        for (0..10) |n| {
            b = a;
            var ref = a;
            const expected = ref.allocateRunWith(n, false, false, undefined);
            const actual = b.allocateRunWith(n, true, false, undefined);
            try t.expectEqual(expected, actual);
            try expectRunState(&ref, &b);
            if (actual) |addr| {
                try compareFree(&ref, &b, addr, n);
                try expectRunState(&a, &b);
            }
        }
    }
}

test "PMM contiguo: error más temprano, no mutar, regiones adyacentes y huecos" {
    const t = @import("std").testing;
    const base: u64 = 0x1000;
    var a: Allocator = undefined;
    try a.init(&.{
        .{ .start = base + 65 * page_size, .size = 67 * page_size },
        .{ .start = base, .size = 65 * page_size },
        .{ .start = base + 150 * page_size, .size = 129 * page_size },
    }, &.{
        .{ .start = base + 63 * page_size + 1, .size = 1 },
        .{ .start = base + 160 * page_size, .size = 1 },
    });
    try t.expect(a.allocateRun(130) == null); // no unir regiones adyacentes
    var b = a;
    const snapshot = a;
    try t.expectError(error.DoubleFree, b.freeRun(base + 61 * page_size, 4));
    try expectRunState(&a, &b);
    try compareFree(&a, &b, base + 63 * page_size, 2);
    try compareFree(&a, &b, base + 64 * page_size, 2);
    try compareFree(&a, &b, base + 133 * page_size, 1);
    try compareFree(&a, &b, base + 1, 1);
    try compareFree(&a, &b, base, 0);
    try compareFree(&a, &b, base, ~@as(usize, 0));
    try expectRunState(&snapshot, &b);
    // El tramo cruza palabras pero no descriptores; recuperar hint y mapas.
    const expected = a.allocateRunWith(76, false, false, undefined);
    const actual = b.allocateRunWith(76, true, false, undefined);
    try t.expectEqual(@as(?u64, base + 161 * page_size), actual);
    try t.expectEqual(expected, actual);
    try expectRunState(&a, &b);
    try compareFree(&a, &b, actual.?, 76);
    try expectRunState(&snapshot, &b);
}

test "PMM contiguo: diferencial 4096 operaciones y estados fragmentados" {
    const t = @import("std").testing;
    const base: u64 = 0x10000;
    var a: Allocator = undefined;
    try a.init(&.{
        .{ .start = base + 65 * page_size, .size = 93 * page_size },
        .{ .start = base, .size = 65 * page_size },
        .{ .start = base + 190 * page_size, .size = 203 * page_size },
    }, &.{
        .{ .start = base + 3 * page_size - 1, .size = 2 },
        .{ .start = base + 71 * page_size + 3, .size = 1 },
        .{ .start = base + 320 * page_size, .size = 1 },
    });
    var b = a;
    var seed: u64 = 0xe1bda76c;
    for (0..4096) |_| {
        seed = seed *% 6364136223846793005 +% 1;
        const n: usize = @intCast((seed >> 24) % 80);
        const i: usize = @intCast((seed >> 40) % (a.total_pages + 13));
        const addr = a.addressAt(i) orelse 0x90000000;
        switch ((seed >> 16) % 5) {
            0 => try t.expectEqual(a.allocate(), b.allocate()),
            1, 2 => {
                const expected = a.allocateRunWith(n, false, false, undefined);
                const actual = b.allocateRunWith(n, true, false, undefined);
                try t.expectEqual(expected, actual);
                if (actual != null and seed & 1 != 0) try compareFree(&a, &b, actual.?, n);
            },
            3 => try compareFree(&a, &b, addr, n),
            else => {
                if (a.free(addr)) |_| {
                    try b.free(addr);
                } else |err| {
                    try t.expectError(err, b.free(addr));
                }
            },
        }
        try expectRunState(&a, &b);
    }
}

test "PMM contiguo: contadores separados de la mutación" {
    const t = @import("std").testing;
    const base: u64 = 0x1000;
    var a: Allocator = undefined;
    try a.init(&.{.{ .start = base, .size = 200 * page_size }}, &.{.{ .start = base, .size = 63 * page_size }});
    var b = a;
    var old: RunChecks = .{};
    var new: RunChecks = .{};
    const addr = a.allocateRunWith(76, false, true, &old).?;
    try t.expectEqual(@as(?u64, addr), b.allocateRunWith(76, true, true, &new));
    try t.expectEqual(base + 63 * page_size, addr);
    try a.freeRunWith(addr, 76, false, true, &old);
    try b.freeRunWith(addr, 76, true, true, &new);
    try expectRunState(&a, &b);
    try t.expectEqualDeep(RunChecks{ .search = 139, .validate = 152, .updates = 152 }, old);
    try t.expectEqualDeep(RunChecks{ .search = 3, .validate = 6, .updates = 6 }, new);
}

test "PMM contiguo: ventanas de bits de 1 a 64, huecos, prefijos y sufijos" {
    const t = @import("std").testing;
    const base: u64 = 0x1000;
    var a: Allocator = undefined;
    // Regiones desalineadas en el bitmap, con un agujero físico.
    try a.init(&.{
        .{ .start = base, .size = 7 * page_size },
        .{ .start = base + 10 * page_size, .size = 151 * page_size },
    }, &.{});
    const reg = a.regions[1];
    var random: u64 = 0xf12def90;
    for (0..256) |case| {
        for (0..3) |word| {
            random = random *% 6364136223846793005 +% 1;
            a.used[word] = switch (case % 5) {
                0 => 0,
                1 => 0xaaaaaaaaaaaaaaaa,
                2 => 0x5555555555555555,
                3 => random & (random >> 7),
                else => random | (random >> 7),
            };
        }
        // Comparar búsquedas puras. Los bits externos a reg pueden ser
        // arbitrarios; en particular, el final de una palabra parcial.
        for (1..reg.count + 1) |n| {
            try t.expectEqual(
                a.findRun(reg, n, false, false, undefined),
                a.findRun(reg, n, true, false, undefined),
            );
        }
    }
}
