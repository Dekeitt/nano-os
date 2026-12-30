//! Lector mínimo de DTB v17: solo RAM y reservas físicas, sin heap.
//! Límite del input establecido por el llamante; nunca sigue punteros del DTB.

const std = @import("std");
const region = @import("region.zig");
const MemoryMap = region.MemoryMap;

const magic = 0xd00dfeed;
const header_size = 40;

/// Toda palabra del DTB está alineada a 4 (scan() comprueba la base). Las celdas
/// de 64 bits son dos mitades: solo tienen garantizada alineación 4.
fn be32(bytes: []const u8) u32 {
    const word: *const u32 = @ptrCast(@alignCast(bytes[0..4]));
    return std.mem.bigToNative(u32, word.*);
}

fn be64(bytes: []const u8) u64 {
    return (@as(u64, be32(bytes[0..4])) << 32) | be32(bytes[4..8]);
}

fn eql(a: []const u8, b: []const u8) bool {
    if (a.len != b.len) return false;
    for (a, b) |x, y| if (x != y) return false;
    return true;
}

fn begins(a: []const u8, prefix: []const u8) bool {
    return a.len >= prefix.len and eql(a[0..prefix.len], prefix);
}

fn cString(data: []const u8, offset: usize) ![]const u8 {
    if (offset >= data.len) return error.InvalidString;
    var end = offset;
    while (end < data.len and data[end] != 0) : (end += 1) {}
    if (end == data.len) return error.InvalidString;
    return data[offset..end];
}

fn cellCount(data: []const u8) !u32 {
    if (data.len != 4) return error.InvalidCells;
    const value = be32(data);
    if (value < 1 or value > 2) return error.UnsupportedCells;
    return value;
}

fn enabled(value: []const u8) !bool {
    const name = try cString(value, 0);
    if (name.len + 1 != value.len) return error.InvalidString;
    return eql(name, "okay") or eql(name, "ok");
}

const Reader = struct {
    bytes: []const u8,
    pos: usize = 0,

    fn take(self: *Reader, amount: usize) ![]const u8 {
        if (amount > self.bytes.len - self.pos) return error.Truncated;
        const part = self.bytes[self.pos..][0..amount];
        self.pos += amount;
        return part;
    }

    fn word(self: *Reader) !u32 {
        return be32(try self.take(4));
    }

    fn wide(self: *Reader) !u64 {
        return be64(try self.take(8));
    }

    fn pad(self: *Reader) !void {
        const n = (4 - (self.pos & 3)) & 3;
        // libfdt puede dejar bytes residuales al modificar propiedades.
        // No son parte del valor: comprobar el límite, no su contenido.
        _ = try self.take(n);
    }

    fn name(self: *Reader) ![]const u8 {
        // Tras un token la posición es múltiplo de 4: buscar el NUL por palabras.
        const start = self.pos;
        while (true) {
            if (self.bytes.len - self.pos < 4) return error.InvalidString;
            const text = @byteSwap(try self.word()); // el primer byte, abajo
            const zeros = (text -% 0x01010101) & ~text & 0x80808080;
            if (zeros != 0) return self.bytes[start .. self.pos - 4 + @ctz(zeros) / 8];
        }
    }

    fn cells(self: *Reader, count: u32) !u64 {
        return if (count == 1) try self.word() else if (count == 2) try self.wide() else error.UnsupportedCells;
    }
};

/// Propiedades que consume algún nodo; las demás solo validan su estructura.
const Key = enum { other, address_cells, bootargs, size_cells, interrupt_cells, compatible, device_type, initrd, interrupts, interrupt_parent, phandle, ranges, reg, status };

/// `strings` termina en NUL (ver terminated), así que la comparación nunca sale del
/// bloque: el primer byte distinto, NUL incluido, la corta.
fn keyOf(strings: []const u8, offset: usize) Key {
    const Candidate = struct { name: [*:0]const u8, key: Key }; // sin longitud: basta el NUL
    const candidates: []const Candidate = switch (strings[offset]) {
        '#' => &.{ .{ .name = "#address-cells", .key = .address_cells }, .{ .name = "#size-cells", .key = .size_cells }, .{ .name = "#interrupt-cells", .key = .interrupt_cells } },
        'b' => &.{.{ .name = "bootargs", .key = .bootargs }},
        'c' => &.{.{ .name = "compatible", .key = .compatible }},
        'd' => &.{.{ .name = "device_type", .key = .device_type }},
        'i' => &.{ .{ .name = "interrupts", .key = .interrupts }, .{ .name = "interrupt-parent", .key = .interrupt_parent } },
        'l' => &.{ .{ .name = "linux,initrd-start", .key = .initrd }, .{ .name = "linux,initrd-end", .key = .initrd } },
        'p' => &.{.{ .name = "phandle", .key = .phandle }},
        'r' => &.{ .{ .name = "reg", .key = .reg }, .{ .name = "ranges", .key = .ranges } },
        's' => &.{.{ .name = "status", .key = .status }},
        else => &.{},
    };
    for (candidates) |c| {
        var i: usize = 1;
        while (strings[offset + i] == c.name[i]) : (i += 1) {
            if (c.name[i] == 0) return c.key;
        }
    }
    return .other;
}

/// Cada propiedad del DTB repite el offset de su nombre: recordar los últimos.
const Keys = struct {
    strings: []const u8,
    offsets: [16]usize = [_]usize{std.math.maxInt(usize)} ** 16,
    keys: [16]Key = undefined,

    /// `offset` ya comprobado contra `strings`.
    fn get(self: *Keys, offset: usize) Key {
        const slot = offset / 2 % self.keys.len;
        if (self.offsets[slot] != offset) {
            self.keys[slot] = keyOf(self.strings, offset);
            self.offsets[slot] = offset;
        }
        return self.keys[slot];
    }
};

/// Prefijo del bloque de cadenas que acaba en el último NUL: todo offset dentro
/// de él tiene terminador y todo offset fuera carece de él. Comprobarlo una vez
/// evita recorrer el nombre de cada propiedad.
fn terminated(strings: []const u8) []const u8 {
    var end = strings.len;
    while (end != 0 and strings[end - 1] != 0) end -= 1;
    return strings[0..end];
}

const Node = struct {
    memory_name: bool = false,
    memory_type: bool = false,
    reserved_parent: bool = false,
    chosen: bool = false,
    active: bool = true,
    reg: ?[]const u8 = null,
    children_started: bool = false,
    ranges: bool = false,
    addr_cells: u32 = 0,
    size_cells: u32 = 0,
    route: RouteProps = .{},

    fn prop(self: *Node, comptime with_routes: bool, key: Key, value: []const u8) !void {
        if (self.children_started) return error.PropertyAfterChild;
        switch (key) {
            // El perfil directo ELF no admite un initrd: no inferir que su RAM
            // sea libre aunque el firmware no haya añadido una reserva explícita.
            .initrd => if (self.chosen) return error.UnsupportedInitrd,
            .reg => {
                if (self.reg != null) return error.DuplicateProperty;
                self.reg = value;
            },
            .status => self.active = try enabled(value),
            .device_type => self.memory_type = eql(value, "memory\x00"),
            .address_cells => if (self.reserved_parent) {
                self.addr_cells = try cellCount(value);
            },
            .size_cells => if (self.reserved_parent) {
                self.size_cells = try cellCount(value);
            },
            .ranges => if (self.reserved_parent) {
                if (value.len != 0) return error.UnsupportedReservedTranslation;
                self.ranges = true;
            },
            else => if (with_routes) self.route.prop(key, value),
        }
    }

    fn validateReserved(self: Node, addr_cells: u32, size_cells: u32) !void {
        if (self.active and (!self.ranges or self.addr_cells != addr_cells or self.size_cells != size_cells))
            return error.UnsupportedReservedTranslation;
    }
};

fn addReg(map: *MemoryMap, bytes: []const u8, addr_cells: u32, size_cells: u32, reserved: bool) !void {
    const tuple_size: usize = @as(usize, addr_cells + size_cells) * 4;
    if (bytes.len == 0 or bytes.len % tuple_size != 0) return error.InvalidReg;
    var data = Reader{ .bytes = bytes };
    while (data.pos < bytes.len) {
        const start = try data.cells(addr_cells);
        const size = try data.cells(size_cells);
        const range = region.Range{ .start = start, .size = size };
        if (reserved) try map.addReserved(range) else try map.addRam(range);
    }
}

/// Devuelve error ante blob incompleto o una reserva que no podemos interpretar.
/// En caso de error no debe utilizarse un mapa parcial.
pub fn parse(input: []const u8, map: *MemoryMap) !void {
    return scan(input, map, false, {});
}

/// Igual que parse() y, en el mismo recorrido, las rutas IRQ de virtio,mmio.
/// Solo nodos raíz; exigir el padre GICv2, no asumir que cualquier controlador
/// usa tres celdas. Ante error tampoco debe utilizarse `routes`.
pub fn parseRoutes(input: []const u8, map: *MemoryMap, routes: *VirtioRoutes) !void {
    routes.* = [_]VirtioRoute{.{}} ** 32;
    return scan(input, map, true, routes);
}

fn scan(input: []const u8, map: *MemoryMap, comptime with_routes: bool, routes: if (with_routes) *VirtioRoutes else void) !void {
    if (@intFromPtr(input.ptr) % 4 != 0) return error.Unaligned;
    map.* = .{};
    if (input.len < header_size or be32(input[0..4]) != magic) return error.InvalidHeader;
    const total: usize = be32(input[4..8]);
    const structure_offset: usize = be32(input[8..12]);
    const strings_offset: usize = be32(input[12..16]);
    const reserve_offset: usize = be32(input[16..20]);
    const version = be32(input[20..24]);
    const compatible = be32(input[24..28]);
    const strings_size: usize = be32(input[32..36]);
    const structure_size: usize = be32(input[36..40]);

    if (version < 17 or compatible > 17 or compatible > version) return error.UnsupportedVersion;
    if (total < header_size or total > input.len) return error.Truncated;
    if (reserve_offset < header_size or reserve_offset % 8 != 0 or
        structure_offset < reserve_offset or structure_offset % 4 != 0 or
        structure_size % 4 != 0 or strings_offset < structure_offset or strings_offset > total)
        return error.InvalidHeader;
    if (structure_size > strings_offset - structure_offset or strings_size > total - strings_offset)
        return error.InvalidHeader;

    const blob = input[0..total];
    map.dtb_size = total;
    // La lista de reserva usa pares BE64 y debe terminar antes de la estructura.
    var reservations = Reader{ .bytes = blob[reserve_offset..structure_offset] };
    while (true) {
        const start = try reservations.wide();
        const size = try reservations.wide();
        if (start == 0 and size == 0) break;
        try map.addReserved(.{ .start = start, .size = size });
    }

    const strings = terminated(blob[strings_offset..][0..strings_size]);
    var keys = Keys{ .strings = strings };
    var root_parent: u32 = 0;
    var gic_parent: u32 = 0;
    var data = Reader{ .bytes = blob[structure_offset..][0..structure_size] };
    var depth: usize = 0;
    var root_seen = false;
    var root_children_started = false;
    var root_addr_cells: u32 = 2;
    var root_size_cells: u32 = 1;
    var child: Node = .{};
    var reserved_child: Node = .{};
    var reserved_seen = false;
    while (data.pos < data.bytes.len) {
        switch (try data.word()) {
            1 => { // FDT_BEGIN_NODE
                const name = try data.name();
                switch (depth) {
                    0 => {
                        if (root_seen or name.len != 0) return error.InvalidStructure;
                        root_seen = true;
                    },
                    1 => {
                        root_children_started = true;
                        child = .{
                            .memory_name = eql(name, "memory") or begins(name, "memory@"),
                            .reserved_parent = eql(name, "reserved-memory"),
                            .chosen = eql(name, "chosen"),
                        };
                        if (child.reserved_parent) {
                            if (reserved_seen) return error.DuplicateReservedNode;
                            reserved_seen = true;
                        }
                    },
                    2 => {
                        child.children_started = true;
                        if (child.reserved_parent) {
                            try child.validateReserved(root_addr_cells, root_size_cells);
                            reserved_child = .{};
                        }
                    },
                    3 => {
                        if (child.reserved_parent and child.active)
                            return error.UnsupportedReservedChild;
                    },
                    else => {},
                }
                depth += 1;
                if (depth > 64) return error.TooDeep;
            },
            2 => { // FDT_END_NODE
                if (depth == 0) return error.InvalidStructure;
                if (depth == 3 and child.reserved_parent and child.active and reserved_child.active) {
                    const reg = reserved_child.reg orelse return error.UnsupportedDynamicReservation;
                    try addReg(map, reg, root_addr_cells, root_size_cells, true);
                }
                if (depth == 2 and child.active) {
                    if (child.reserved_parent) {
                        try child.validateReserved(root_addr_cells, root_size_cells);
                    } else if (child.memory_type or child.memory_name) {
                        if (!child.memory_type) return error.InvalidMemoryNode;
                        const reg = child.reg orelse return error.InvalidMemoryNode;
                        try addReg(map, reg, root_addr_cells, root_size_cells, false);
                    }
                    if (with_routes) try child.route.finish(child.reg orelse &.{}, root_parent, &gic_parent, routes);
                }
                depth -= 1;
            },
            3 => { // FDT_PROP
                if (depth == 0) return error.InvalidStructure;
                const len: usize = try data.word();
                const nameoff: usize = try data.word();
                if (nameoff >= strings.len) return error.InvalidString;
                const value = try data.take(len);
                try data.pad();
                switch (depth) {
                    1 => {
                        if (root_children_started) return error.PropertyAfterChild;
                        switch (keys.get(nameoff)) {
                            .address_cells => root_addr_cells = try cellCount(value),
                            .size_cells => root_size_cells = try cellCount(value),
                            .interrupt_parent => if (with_routes and len == 4) {
                                root_parent = be32(value);
                            },
                            else => {},
                        }
                    },
                    2 => {
                        const key = keys.get(nameoff);
                        // Única opción admitida, valor exacto; cualquier otro se ignora.
                        if (key == .bootargs and child.chosen) map.log = eql(value, "log\x00");
                        try child.prop(with_routes, key, value);
                    },
                    3 => if (child.reserved_parent and child.active)
                        try reserved_child.prop(false, keys.get(nameoff), value),
                    else => {},
                }
            },
            4 => {}, // FDT_NOP
            9 => { // FDT_END
                if (!root_seen or depth != 0 or data.pos != data.bytes.len)
                    return error.InvalidStructure;
                if (map.ram_count == 0) return error.NoMemory;
                if (with_routes and (root_parent == 0 or gic_parent != root_parent)) return error.VirtioDtbParent;
                return;
            },
            else => return error.InvalidToken,
        }
    }
    return error.InvalidStructure;
}

test "DTB v17: RAM y dos clases de reserva" {
    const t = @import("std").testing;
    const fixture = @import("fdt_fixture.zig");
    var map: MemoryMap = undefined;
    try parse(&fixture.valid, &map);
    try t.expectEqual(@as(usize, fixture.valid.len), map.dtb_size);
    try t.expectEqual(@as(usize, 1), map.ram_count);
    try t.expectEqual(@as(usize, 2), map.reserved_count);
    try t.expectEqual(region.Range{ .start = 0x40000000, .size = 32 * 1024 * 1024 }, map.ram[0]);
    try t.expectEqual(region.Range{ .start = 0x40002000, .size = 0x1000 }, map.reserved[0]);
    try t.expectEqual(region.Range{ .start = 0x40100000, .size = 0x2000 }, map.reserved[1]);
    // Los bytes de relleno no forman parte del nombre.
    var padded align(4) = fixture.valid;
    padded[77] = 0xab;
    try parse(&padded, &map);
    try t.expectEqual(@as(usize, 1), map.ram_count);
}

test "DTB truncado, cabecera o token inválido y reserva dinámica" {
    const t = @import("std").testing;
    const fixture = @import("fdt_fixture.zig");
    var map: MemoryMap = undefined;
    try t.expectError(error.Truncated, parse(fixture.valid[0..fixture.valid.len - 1], &map));
    var bad align(4) = fixture.valid;
    bad[0] = 0;
    try t.expectError(error.InvalidHeader, parse(&bad, &map));
    bad = fixture.valid;
    bad[12] = 0xff; // off_dt_strings fuera del blob.
    try t.expectError(error.InvalidHeader, parse(&bad, &map));
    bad = fixture.valid;
    bad[75] = 0xff; // Primer token (offset de estructura 72).
    try t.expectError(error.InvalidToken, parse(&bad, &map));
    try t.expectError(error.UnsupportedDynamicReservation, parse(&fixture.dynamic, &map));
}

/// Rutas de los transportes MMIO del perfil virt-8.2. No se conserva el DTB
/// tras activar MMU. Solo se acepta el mapa de MMIO ya soportado por NanoOS.
pub const VirtioRoute = struct { id: u32 = 0, edge: bool = false };
pub const VirtioRoutes = [32]VirtioRoute;

fn decodeVirtio(reg: []const u8, irq: []const u8) !struct { slot: usize, route: VirtioRoute } {
    if (reg.len != 16 or irq.len != 12) return error.VirtioDtbCells;
    const base = be64(reg[0..8]);
    if (base < 0x0a000000 or base >= 0x0a004000 or base % 0x200 != 0 or be64(reg[8..16]) != 0x200)
        return error.VirtioDtbReg;
    const slot: usize = @intCast((base - 0x0a000000) / 0x200);
    const spi = be32(irq[4..8]);
    const flags = be32(irq[8..12]);
    if (be32(irq[0..4]) != 0 or spi != 16 + slot or (flags != 1 and flags != 4)) return error.VirtioDtbInterrupt;
    return .{ .slot = slot, .route = .{ .id = spi + 32, .edge = flags == 1 } };
}

/// Propiedades de un nodo raíz relevantes para las rutas IRQ.
const RouteProps = struct {
    virtio: bool = false,
    gic: bool = false,
    parent: ?u32 = null,
    phandle: u32 = 0,
    interrupt_cells: u32 = 0,
    irq: []const u8 = &.{},

    fn prop(self: *RouteProps, key: Key, value: []const u8) void {
        if (key == .compatible) {
            self.virtio = eql(value, "virtio,mmio\x00");
            self.gic = begins(value, "arm,cortex-a15-gic\x00") or begins(value, "arm,gic-400\x00");
        } else if (key == .interrupts) self.irq = value
        else if (value.len == 4) switch (key) {
            .interrupt_parent => self.parent = be32(value),
            .phandle => self.phandle = be32(value),
            .interrupt_cells => self.interrupt_cells = be32(value),
            else => {},
        };
    }

    fn finish(self: *const RouteProps, reg: []const u8, root_parent: u32, gic_parent: *u32, routes: *VirtioRoutes) !void {
        if (self.virtio) {
            if ((self.parent orelse root_parent) != root_parent or root_parent == 0) return error.VirtioDtbParent;
            const item = try decodeVirtio(reg, self.irq);
            if (routes[item.slot].id != 0) return error.VirtioDtbDuplicate;
            routes[item.slot] = item.route;
        } else if (self.gic and self.interrupt_cells == 3 and self.phandle != 0) {
            if (reg.len < 16 or be64(reg[0..8]) != 0x08000000 or gic_parent.* != 0) return error.VirtioDtbGic;
            gic_parent.* = self.phandle;
        }
    }
};

test "rutas virtio DTB: SPI, edge/level, tamaño y rechazo de rutas incoherentes" {
    const t = @import("std").testing;
    const reg align(4) = [_]u8{ 0,0,0,0, 0x0a,0,0x3e,0, 0,0,0,0, 0,0,2,0 };
    var irq align(4) = [_]u8{ 0,0,0,0, 0,0,0,47, 0,0,0,1 };
    const edge = try decodeVirtio(&reg, &irq);
    try t.expectEqual(@as(usize,31), edge.slot);
    try t.expectEqual(@as(u32,79), edge.route.id);
    try t.expect(edge.route.edge);
    irq[11] = 4;
    try t.expect(!(try decodeVirtio(&reg, &irq)).route.edge);
    irq[7] = 46;
    try t.expectError(error.VirtioDtbInterrupt, decodeVirtio(&reg, &irq));
    try t.expectError(error.VirtioDtbCells, decodeVirtio(reg[0..15], &irq));
}

test "chosen: initrd no soportado por el perfil de arranque directo" {
    const fixture = @import("fdt_fixture.zig");
    // Insertar un nodo chosen con una propiedad real antes del END_NODE raíz.
    const strings = 312;
    const insert = strings - 8;
    const node = [_]u8{
        0, 0, 0, 1, 'c', 'h', 'o', 's', 'e', 'n', 0, 0,
        0, 0, 0, 3, 0, 0, 0, 4, 0, 0, 0, 57, 0x40, 0x08, 0, 0,
        0, 0, 0, 2,
    };
    const property = "linux,initrd-start\x00";
    var blob: [fixture.valid.len + node.len + property.len]u8 align(4) = undefined;
    @memcpy(blob[0..insert], fixture.valid[0..insert]);
    @memcpy(blob[insert..][0..node.len], &node);
    @memcpy(blob[insert + node.len ..][0..fixture.valid.len - insert], fixture.valid[insert..]);
    @memcpy(blob[fixture.valid.len + node.len ..], property);
    std.mem.writeInt(u32, blob[4..8], blob.len, .big);
    std.mem.writeInt(u32, blob[12..16], strings + node.len, .big);
    std.mem.writeInt(u32, blob[32..36], 57 + property.len, .big);
    std.mem.writeInt(u32, blob[36..40], 240 + node.len, .big);
    var map: MemoryMap = undefined;
    try std.testing.expectError(error.UnsupportedInitrd, parse(&blob, &map));
    var chosen: Node = .{ .chosen = true };
    try std.testing.expectError(error.UnsupportedInitrd, chosen.prop(false, keyOf("linux,initrd-end\x00", 0), &.{0, 0, 0, 0}));
    try chosen.prop(false, keyOf("bootargs\x00", 0), "console=ttyAMA0\x00");
}

test "bootargs: solo log exacto y solo en chosen" {
    const fixture = @import("fdt_fixture.zig");
    const insert = 304;
    const property = "bootargs\x00";
    const Case = struct { node: *const [8]u8, value: *const [12]u8, len: u8, log: bool };
    for ([_]Case{
        .{ .node = "chosen\x00\x00", .value = "log\x00" ++ "\x00" ** 8, .len = 4, .log = true },
        .{ .node = "chosen\x00\x00", .value = "logs\x00" ++ "\x00" ** 7, .len = 5, .log = false },
        .{ .node = "chosen\x00\x00", .value = "log\x00" ++ "\x00" ** 8, .len = 3, .log = false },
        .{ .node = "chosen\x00\x00", .value = "\x00" ** 12, .len = 0, .log = false },
        .{ .node = "choser\x00\x00", .value = "log\x00" ++ "\x00" ** 8, .len = 4, .log = false },
    }) |case| {
        var node = [_]u8{ 0, 0, 0, 1 } ++ case.node.* ++ [_]u8{ 0, 0, 0, 3, 0, 0, 0, case.len, 0, 0, 0, 57 } ++ case.value.* ++ [_]u8{ 0, 0, 0, 2 };
        // El hueco que deja un valor corto son tokens NOP.
        var spare: usize = 24 + std.mem.alignForward(usize, case.len, 4);
        while (spare < 36) : (spare += 4) node[spare..][0..4].* = .{ 0, 0, 0, 4 };
        var blob: [fixture.valid.len + node.len + property.len]u8 align(4) = undefined;
        @memcpy(blob[0..insert], fixture.valid[0..insert]);
        @memcpy(blob[insert..][0..node.len], &node);
        @memcpy(blob[insert + node.len ..][0..fixture.valid.len - insert], fixture.valid[insert..]);
        @memcpy(blob[fixture.valid.len + node.len ..], property);
        std.mem.writeInt(u32, blob[4..8], blob.len, .big);
        std.mem.writeInt(u32, blob[12..16], 312 + node.len, .big);
        std.mem.writeInt(u32, blob[32..36], 57 + property.len, .big);
        std.mem.writeInt(u32, blob[36..40], 240 + node.len, .big);
        var map: MemoryMap = undefined;
        try parse(&blob, &map);
        try std.testing.expectEqual(case.log, map.log);
    }
}

test "nombres de propiedad: exactos, prefijos rechazados y bloque sin terminador" {
    const t = std.testing;
    const all = "reg\x00reg-names\x00ranges\x00re\x00interrupts\x00interrupts-extended\x00interrupt-parent\x00#size-cells\x00#gpio-cells\x00phandle\x00status\x00\x00cola";
    const strings = terminated(all);
    try t.expectEqual(all.len - 4, strings.len);
    const expected = [_]Key{ .reg, .other, .ranges, .other, .interrupts, .other, .interrupt_parent, .size_cells, .other, .phandle, .status, .other };
    var offset: usize = 0;
    for (expected) |key| {
        try t.expectEqual(key, keyOf(strings, offset));
        offset += (try cString(strings, offset)).len + 1;
    }
    try t.expectEqual(strings.len, offset);
    // Un offset puede apuntar al sufijo de otra cadena (dtc las comparte).
    try t.expectEqual(Key.reg, keyOf("xreg\x00", 1));
    try t.expectEqual(@as(usize, 0), terminated("sin final").len);
    // Cadena sin terminar: el blob entero se rechaza igual que antes.
    const fixture = @import("fdt_fixture.zig");
    var blob align(4) = fixture.valid;
    @memset(blob[312..369], 'x');
    var map: MemoryMap = undefined;
    try t.expectError(error.InvalidString, parse(&blob, &map));
}

test "rutas virtio en el mismo recorrido: padre GIC exigido, duplicados y MMIO ajeno" {
    const t = std.testing;
    const reg align(4) = [_]u8{ 0,0,0,0, 0x0a,0,0,0, 0,0,0,0, 0,0,2,0 };
    const irq align(4) = [_]u8{ 0,0,0,0, 0,0,0,16, 0,0,0,1 };
    const gic_reg align(4) = [_]u8{ 0,0,0,0, 0x08,0,0,0, 0,0,0,0, 0,1,0,0 };
    var routes: VirtioRoutes = [_]VirtioRoute{.{}} ** 32;
    var gic: u32 = 0;
    var props: RouteProps = .{};
    props.prop(.compatible, "arm,cortex-a15-gic\x00");
    const handle align(4) = [_]u8{ 0, 0, 0x80, 1 };
    const other align(4) = [_]u8{ 0, 0, 0x80, 2 };
    const three align(4) = [_]u8{ 0, 0, 0, 3 };
    props.prop(.phandle, &handle);
    props.prop(.interrupt_cells, &three);
    try t.expectError(error.VirtioDtbGic, props.finish(&reg, 0x8001, &gic, &routes));
    try props.finish(&gic_reg, 0x8001, &gic, &routes);
    try t.expectEqual(@as(u32, 0x8001), gic);
    try t.expectError(error.VirtioDtbGic, props.finish(&gic_reg, 0x8001, &gic, &routes));
    props = .{};
    props.prop(.compatible, "virtio,mmio\x00");
    props.prop(.interrupts, &irq);
    try t.expectError(error.VirtioDtbParent, props.finish(&reg, 0, &gic, &routes));
    try props.finish(&reg, 0x8001, &gic, &routes);
    try t.expectEqual(VirtioRoute{ .id = 48, .edge = true }, routes[0]);
    try t.expectError(error.VirtioDtbDuplicate, props.finish(&reg, 0x8001, &gic, &routes));
    props.prop(.interrupt_parent, &other);
    try t.expectError(error.VirtioDtbParent, props.finish(&reg, 0x8001, &gic, &routes));
    // Un DTB válido sin GIC sirve como mapa de RAM, pero no para rutas IRQ.
    const fixture = @import("fdt_fixture.zig");
    var map: MemoryMap = undefined;
    try t.expectError(error.VirtioDtbParent, parseRoutes(&fixture.valid, &map, &routes));
}

test "nombre de nodo por palabras: toda longitud, bytes altos y sin terminador" {
    const t = std.testing;
    for (0..13) |len| {
        var bytes: [16]u8 align(4) = undefined;
        @memset(&bytes, 0); // el relleno también es NUL
        for (bytes[0..len], 0..) |*c, i| c.* = ([_]u8{ 1, 0x80, 0xff, 'a' })[i % 4];
        var reader = Reader{ .bytes = &bytes };
        try t.expectEqualSlices(u8, bytes[0..len], try reader.name());
        try t.expectEqual(len / 4 * 4 + 4, reader.pos);
        // Lo que sigue al NUL no cuenta.
        if (len % 4 != 3) bytes[len + 1] = 0x01;
        reader.pos = 0;
        try t.expectEqual(len, (try reader.name()).len);
    }
    var open: [8]u8 align(4) = [_]u8{'x'} ** 8;
    var reader = Reader{ .bytes = &open };
    try t.expectError(error.InvalidString, reader.name());
}
test "nombres recordados: colisiones de ranura y repetidos" {
    const strings = terminated("reg\x00status\x00" ++ "x" ** 53 ++ "\x00ranges\x00phandle\x00reg\x00");
    var keys = Keys{ .strings = strings };
    var prng = std.Random.DefaultPrng.init(4);
    for (0..2000) |_| {
        const offset = prng.random().uintLessThan(usize, strings.len);
        try std.testing.expectEqual(keyOf(strings, offset), keys.get(offset));
    }
}
