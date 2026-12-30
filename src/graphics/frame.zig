//! Un fotograma pendiente guardado como órdenes, no como píxeles.
//!
//! Los lotes de dibujo se acumulan aquí y, al presentar, cada región se pinta por
//! franjas en un búfer de 24 filas (11 en la imagen mínima) que se copia a la GPU antes de la siguiente.
//! La imagen completa solo existe en el lado del dispositivo.
//!
//! Una región se abre con un rectángulo sólido que la cubre entera. Por eso toda
//! franja queda escrita antes de enviarse, sin borrarla ni arrastrar la anterior.
const std = @import("std");
const abi = @import("desktop_abi.zig");
const raster = @import("raster.zig");
const Region = raster.Region;

pub const strip_rows = @import("boot_options").strip_rows;
pub const max_slots = 128;
/// Trabajo máximo de un fotograma: se pinta sin ceder la CPU.
pub const max_pixels = abi.width * abi.height * 4;
pub const max_regions = 2;

pub const Memory = extern struct {
    pixels: [strip_rows * abi.width]u32,
    slots: [max_slots]abi.Command,
    spare: [pages * 4096 - content_bytes]u8,
};
const content_bytes = strip_rows * abi.width * 4 + max_slots * @sizeOf(abi.Command);
pub const pages = (content_bytes + 4095) / 4096;
/// Bytes que ve la GPU: los píxeles, no las órdenes que van detrás.
pub const strip_bytes = @sizeOf(@FieldType(Memory, "pixels"));
comptime {
    if (@sizeOf(Memory) != pages * 4096 or pages * 4096 - content_bytes >= abi.width * 4)
        @compileError("la franja y la lista deben llenar sus páginas");
}

pub const Frame = struct {
    memory: *Memory,
    count: usize = 0,
    pixels: u32 = 0,
    regions: [max_regions]Region = undefined,
    region_count: usize = 0,

    /// Sitio para un lote aún sin validar; no cambia el fotograma.
    pub fn reserve(self: *Frame, count: usize) ?[]abi.Command {
        if (count == 0 or count > abi.max_batch or count > max_slots - self.count) return null;
        return self.memory.slots[self.count..][0..count];
    }
    /// Acepta entero o rechaza entero el lote copiado en `reserve(count)`.
    pub fn commit(self: *Frame, count: usize) bool {
        const batch = self.memory.slots[self.count..][0..count];
        if (!abi.valid(batch)) return false;
        var regions = self.region_count;
        var pixels = self.pixels;
        var orders = abi.Orders{ .batch = batch };
        while (orders.next()) |order| {
            const r = order.region();
            pixels += r.w * r.h; // valid() acota cada lote: no desborda
            if (pixels > max_pixels) return false;
            for (self.regions[0..regions]) |old| {
                if (old.contains(r)) break;
            } else {
                if (order.chars.len != 0 or regions == max_regions) return false;
                self.regions[regions] = r;
                regions += 1;
            }
        }
        self.region_count = regions;
        self.pixels = pixels;
        self.count += count;
        return true;
    }
    pub fn bounds(self: *const Frame) ?Region {
        if (self.region_count == 0) return null;
        var all = self.regions[0];
        for (self.regions[1..self.region_count]) |r| all = all.unite(r);
        return all;
    }
    pub fn clear(self: *Frame) void {
        self.count = 0;
        self.pixels = 0;
        self.region_count = 0;
    }
    /// Pinta `strip`, de como mucho `strip_rows` filas, a partir de la fila 0 del búfer.
    pub fn paint(self: *Frame, strip: Region) void {
        var surface = raster.Surface.init(&self.memory.pixels, abi.width, strip_rows, abi.width) catch unreachable;
        const slots = self.memory.slots[0..self.count];
        const bottom = strip.y + strip.h;
        var i: usize = 0;
        while (i < slots.len) {
            const c = &slots[i];
            const chars = slots[i + 1 ..];
            i += 1 + abi.slots(c.text.len);
            // Casi todas las órdenes quedan fuera por altura.
            if (c.y >= bottom or @as(u32, c.y) + c.h <= strip.y) continue;
            const order = abi.Order{ .command = c.*, .chars = std.mem.sliceAsBytes(chars)[0..c.text.len] };
            if (order.region().intersect(strip)) |r| order.paintPart(&surface, r, strip.y);
        }
    }
};
/// Franjas consecutivas de una región.
pub const Strips = struct {
    rest: Region,
    pub fn next(self: *Strips) ?Region {
        if (self.rest.h == 0) return null;
        var strip = self.rest;
        strip.h = @min(strip.h, strip_rows);
        self.rest.y += strip.h;
        self.rest.h -= strip.h;
        return strip;
    }
};

const t = std.testing;
fn solid(x: u16, y: u16, w: u16, h: u16, color: u32) abi.Command {
    return .{ .x = x, .y = y, .w = w, .h = h, .color = color };
}
fn push(frame: *Frame, batch: []const abi.Command) bool {
    const room = frame.reserve(batch.len) orelse return false;
    @memcpy(room, batch);
    return frame.commit(batch.len);
}
test "regiones: abrir con un rectángulo, dos como mucho, rechazo sin efectos" {
    var memory: Memory = undefined;
    var f = Frame{ .memory = &memory };
    const letter = [2]abi.Command{ .{ .x = 10, .y = 10, .w = 5, .h = 7, .color = 1, .text = .{ .len = 1, .scale = 1 } }, @bitCast([_]u8{'A'} ++ [_]u8{0} ** 15) };
    try t.expect(f.bounds() == null);
    try t.expect(!push(&f, &letter)); // un texto no cubre su región
    try t.expect(push(&f, &.{ solid(10, 10, 20, 30, 1), solid(12, 12, 4, 4, 2) }));
    try t.expect(push(&f, &letter));
    try t.expectEqual(@as(usize, 1), f.region_count);
    try t.expect(push(&f, &.{solid(100, 0, 5, 5, 3)}));
    const before = f;
    try t.expect(!push(&f, &.{ solid(11, 11, 1, 1, 3), solid(200, 0, 5, 5, 3) })); // tercera región
    try t.expect(!push(&f, &.{solid(29, 39, 2, 1, 3)})); // sobresale
    try t.expectEqual(before.count, f.count);
    try t.expectEqual(before.pixels, f.pixels);
    try t.expectEqual(@as(usize, 2), f.region_count);
    try t.expectEqual(Region{ .x = 10, .y = 0, .w = 95, .h = 40 }, f.bounds().?);
    f.clear();
    try t.expect(f.bounds() == null and f.count == 0);
}
test "límites de huecos y de píxeles" {
    var memory: Memory = undefined;
    var f = Frame{ .memory = &memory };
    try t.expect(f.reserve(0) == null and f.reserve(17) == null);
    const small = [_]abi.Command{solid(0, 0, 1, 1, 0)} ** 16;
    for (0..8) |_| try t.expect(push(&f, &small));
    try t.expect(f.reserve(1) == null);
    f.clear();
    const full = solid(0, 0, abi.width, abi.height, 0);
    for (0..2) |_| try t.expect(push(&f, &.{ full, full }));
    try t.expect(!push(&f, small[0..1]));
}
test "franjas contra una pantalla completa, con órdenes al azar" {
    var prng = std.Random.DefaultPrng.init(32);
    const random = prng.random();
    const memory = try t.allocator.create(Memory);
    defer t.allocator.destroy(memory);
    const whole = try t.allocator.alloc(u32, abi.width * abi.height);
    defer t.allocator.free(whole);
    const device = try t.allocator.alloc(u32, abi.width * abi.height);
    defer t.allocator.free(device);
    @memset(whole, 0x123456);
    @memset(device, 0x123456);
    var reference = try raster.Surface.init(whole, abi.width, abi.height, abi.width);
    var f = Frame{ .memory = memory };
    for (0..300) |_| {
        // Basura: una franja que no quede cubierta se nota.
        @memset(&memory.pixels, 0xdeadbeef);
        for (0..random.intRangeAtMost(usize, 1, 2)) |_| {
            const w = random.intRangeAtMost(u16, 1, abi.width);
            const h = random.intRangeAtMost(u16, 1, if (random.boolean()) 30 else abi.height);
            const x = random.uintAtMost(u16, abi.width - w);
            const y = random.uintAtMost(u16, abi.height - h);
            if (!push(&f, &.{solid(x, y, w, h, random.int(u24))})) continue;
            for (0..random.uintAtMost(usize, 12)) |_| {
                var order = solid(0, 0, random.intRangeAtMost(u16, 1, w), random.intRangeAtMost(u16, 1, h), random.int(u24));
                var chars = [_]u8{0} ** 32;
                var used: usize = 1;
                if (random.boolean()) {
                    const scale = random.intRangeAtMost(u8, 1, 2);
                    const len = random.intRangeAtMost(u8, 1, 32);
                    for (chars[0..len]) |*c| c.* = random.intRangeAtMost(u8, ' ', '~');
                    order.text = .{ .len = len, .scale = scale, .x = random.uintLessThan(u8, 6 * scale), .y = random.uintLessThan(u8, 7 * scale) };
                    order.w = @min(order.w, @as(u16, 6) * scale * len - order.text.x);
                    order.h = @min(order.h, @as(u16, 7) * scale - order.text.y);
                    used += abi.slots(len);
                }
                order.x = x + random.uintAtMost(u16, w - order.w);
                order.y = y + random.uintAtMost(u16, h - order.h);
                var batch: [3]abi.Command = undefined;
                batch[0] = order;
                @memcpy(std.mem.sliceAsBytes(batch[1..]), &chars);
                _ = push(&f, batch[0..used]);
            }
        }
        var orders = abi.Orders{ .batch = memory.slots[0..f.count] };
        while (orders.next()) |order| order.paint(&reference);
        for (f.regions[0..f.region_count]) |region| {
            var strips = Strips{ .rest = region };
            while (strips.next()) |strip| {
                f.paint(strip);
                // Lo mismo que hace la GPU con (strip, fila 0 del búfer = strip.y).
                for (0..strip.h) |row| {
                    const to = (strip.y + row) * abi.width + strip.x;
                    @memcpy(device[to..][0..strip.w], memory.pixels[row * abi.width + strip.x ..][0..strip.w]);
                }
            }
        }
        f.clear();
        try t.expectEqualSlices(u32, whole, device);
    }
}
