//! Política round-robin determinista, sin arquitectura ni asignaciones.
const std = @import("std");
pub const capacity = 3; // hilo de arranque + dos trabajadores
pub const frame_bytes = 352;
pub const State = enum(u8) { empty, ready, running };
pub const Thread = struct {
    low: usize = 0,
    high: usize = 0,
    frame: usize = 0,
    slices: u64 = 0, // veces que se seleccionó el hilo
    /// Último desplazamiento válido de un frame desde low + 16. La pila no cambia de
    /// sitio: se comprueba una vez al crearla y no en cada tick. Con 32 bits ocupa el
    /// relleno de `state`: el hilo mide lo mismo que sin él.
    room: u32 = 0,
    state: State = .empty,

    pub fn validFrame(self: Thread, address: usize) bool {
        // Una dirección por debajo da la vuelta y queda muy por encima de room.
        return address % 16 == 0 and address -% (self.low + 16) <= self.room;
    }
};

fn spare(low: usize, high: usize) !u32 {
    if (low % 16 != 0 or high % 16 != 0 or high <= low or high - low < frame_bytes + 16) return error.InvalidStack;
    return std.math.cast(u32, high - low - frame_bytes - 16) orelse error.InvalidStack;
}

pub const Table = struct {
    threads: [capacity]Thread = [_]Thread{.{}} ** capacity,
    current: usize = 0,
    switches: u64 = 0,

    pub fn init(low: usize, high: usize) !Table {
        const boot: Thread = .{ .low = low, .high = high, .room = try spare(low, high), .state = .running };
        // Todo ceros: como literal ocuparía una plantilla en .rodata.
        var self = std.mem.zeroes(Table);
        self.threads[0] = boot;
        return self;
    }

    pub fn hasSlot(self: *const Table) bool {
        for (self.threads[1..]) |thread| {
            if (thread.state == .empty) return true;
        }
        return false;
    }

    pub fn add(self: *Table, low: usize, high: usize, initial_frame: usize) !usize {
        if (!self.hasSlot()) return error.NoThreadSlot;
        const item: Thread = .{ .low = low, .high = high, .room = try spare(low, high), .frame = initial_frame, .state = .ready };
        if (!item.validFrame(initial_frame)) return error.InvalidStack;
        for (self.threads) |thread| {
            if (thread.state != .empty and low < thread.high and high > thread.low) return error.OverlappingStack;
        }
        for (1..capacity) |id| {
            if (self.threads[id].state == .empty) {
                self.threads[id] = item;
                return id;
            }
        }
        unreachable;
    }

    /// Selecciona sin modificar estado aún (permite validar el destino).
    pub fn next(self: *const Table, frame: usize) !usize {
        if (self.current >= capacity or self.threads[self.current].state != .running or
            !self.threads[self.current].validFrame(frame)) return error.InvalidCurrentFrame;
        // Avanzar con vuelta explícita evita calcular el resto de la división
        // y mira como mucho capacity-1 candidatos, también con huecos.
        var id = self.current;
        for (1..capacity) |_| {
            id += 1;
            if (id == capacity) id = 0;
            if (self.threads[id].state == .ready) {
                if (!self.threads[id].validFrame(self.threads[id].frame)) return error.InvalidNextFrame;
                return id;
            }
        }
        return self.current;
    }

    /// Solo tras validar next() y canarios; devuelve dirección del frame elegido.
    pub fn commit(self: *Table, frame: usize, selected: usize) usize {
        const previous = self.current;
        self.threads[previous].frame = frame;
        if (selected == previous) return frame;
        self.threads[previous].state = .ready;
        self.threads[selected].state = .running;
        self.threads[selected].slices +%= 1;
        self.switches +%= 1;
        self.current = selected;
        return self.threads[selected].frame;
    }

    /// Solo desde boot y tras impedir preempción. No se toca el hilo activo.
    pub fn remove(self: *Table, id: usize) !Thread {
        if (self.current != 0 or id == 0 or id >= capacity or self.threads[id].state != .ready)
            return error.InvalidRemoval;
        const old = self.threads[id];
        self.threads[id] = .{};
        return old;
    }
};

test "round robin conserva frame de cada hilo y retorna a boot" {
    var table = try Table.init(0x1000, 0x3000);
    try std.testing.expectEqual(@as(usize, 1), try table.add(0x4000, 0x6000, 0x5cd0));
    try std.testing.expectEqual(@as(usize, 2), try table.add(0x7000, 0x9000, 0x8cd0));
    try std.testing.expectError(error.NoThreadSlot, table.add(0xa000, 0xc000, 0xbcd0));
    const frames = [_]usize{ 0x2cc0, 0x5ca0, 0x8c80, 0x2cb0, 0x5c90, 0x8c70 };
    const restored = [_]usize{ 0x5cd0, 0x8cd0, 0x2cc0, 0x5ca0, 0x8c80, 0x2cb0 };
    for (frames, restored, 0..) |saved, expected, i| {
        const selected = try table.next(saved);
        try std.testing.expectEqual((i + 1) % capacity, selected);
        try std.testing.expectEqual(expected, table.commit(saved, selected));
    }
    try std.testing.expectEqual(@as(u64, 6), table.switches);
    try std.testing.expectEqual(@as(u64, 2), table.threads[1].slices);
    try std.testing.expectEqual(@as(u64, 2), table.threads[2].slices);
    _ = try table.remove(1);
    _ = try table.remove(2);
    try std.testing.expectEqual(@as(usize, 0), try table.next(0x2cc0));
    try std.testing.expectEqual(@as(usize, 0x2cc0), table.commit(0x2cc0, 0));
    try std.testing.expectEqual(@as(u64, 6), table.switches);
}

test "rechazo de pilas solapadas o frames inválidos y sin mutar selección" {
    var table = try Table.init(0x1000, 0x3000);
    try std.testing.expectError(error.OverlappingStack, table.add(0x2000, 0x4000, 0x3cd0));
    try std.testing.expectError(error.InvalidStack, table.add(0x4000, 0x6000, 0x5cd8));
    try std.testing.expectError(error.InvalidStack, table.add(0x4000, 0x6000, 0x5eb0));
    _ = try table.add(0x4000, 0x6000, 0x5cd0);
    try std.testing.expectError(error.InvalidCurrentFrame, table.next(0x1000));
    try std.testing.expectError(error.InvalidCurrentFrame, table.next(0x2001));
    table.threads[1].frame = 0x7000;
    try std.testing.expectError(error.InvalidNextFrame, table.next(0x2cc0));
    try std.testing.expectEqual(@as(usize, 0), table.current);
    try std.testing.expectEqual(@as(u64, 0), table.switches);
    try std.testing.expectEqual(State.ready, table.threads[1].state);
}

comptime {
    std.debug.assert(@sizeOf(Thread) == 40);
}

test "límites exactos del frame y pilas mínimas" {
    const t = std.testing;
    const low = 0x4000;
    var table = try Table.init(0x1000, 0x3000);
    const id = try table.add(low, low + 0x1000, low + 16);
    const thread = table.threads[id];
    const top = low + 0x1000 - frame_bytes;
    for ([_]usize{ low + 16, low + 32, top }) |good| try t.expect(thread.validFrame(good));
    for ([_]usize{ 0, low - 16, low, low + 8, low + 24, top + 8, top + 16, low + 0x1000, std.math.maxInt(usize) - 15 }) |bad|
        try t.expect(!thread.validFrame(bad));
    _ = try table.add(0x8000, 0x8000 + frame_bytes + 16, 0x8010); // cabe justo un frame
    for ([_][2]usize{ .{ 0x9000, 0x9000 + frame_bytes }, .{ 0x9000, 0x9000 }, .{ 0x9000, 0x8000 }, .{ 0x9008, 0xa000 }, .{ 0x9000, 0xa008 }, .{ 0x9000, 0x1_0001_0000 } }) |bad|
        try t.expectError(error.InvalidStack, Table.init(bad[0], bad[1]));
}

test "sin trabajadores, huecos, reuso y no liberar hilo activo" {
    var table = try Table.init(0x1000, 0x3000);
    try std.testing.expectEqual(@as(usize, 0), try table.next(0x2cc0));
    _ = try table.add(0x4000, 0x6000, 0x5cd0);
    _ = try table.add(0x7000, 0x9000, 0x8cd0);
    _ = try table.remove(1);
    const next_id = try table.next(0x2cc0);
    try std.testing.expectEqual(@as(usize, 2), next_id);
    _ = table.commit(0x2cc0, next_id);
    try std.testing.expectError(error.InvalidRemoval, table.remove(2));
    _ = table.commit(0x8cb0, try table.next(0x8cb0));
    _ = try table.remove(2);
    try std.testing.expectEqual(@as(usize, 1), try table.add(0x4000, 0x6000, 0x5cd0));
}

test "seleccion acotada mantiene el orden para todos los huecos" {
    const t = std.testing;
    for (0..capacity) |current| {
        for (0..(@as(usize, 1) << capacity)) |mask| {
            var table: Table = .{};
            table.current = current;
            for (0..capacity) |id| {
                const low = 0x1000 + id * 0x3000;
                table.threads[id] = .{
                    .low = low,
                    .high = low + 0x2000,
                    .frame = low + 0x100,
                    .room = spare(low, low + 0x2000) catch unreachable,
                    .state = if (id == current) .running else if (mask & (@as(usize, 1) << @as(u6, @intCast(id))) != 0) .ready else .empty,
                };
            }
            var expected = current;
            for (1..capacity) |distance| {
                const id = (current + distance) % capacity;
                if (table.threads[id].state == .ready) {
                    expected = id;
                    break;
                }
            }
            try t.expectEqual(expected, try table.next(table.threads[current].frame));
            try t.expectEqual(current, table.current);
        }
    }
}
