//! ABI experimental v1. El despacho puro no conoce CPU, MMU ni UART.
const std = @import("std");
const eql = @import("../fs/names.zig").eql;

pub const version: u64 = 1;
pub const max_write: usize = 256;
pub const info: u64 = 0;
pub const write: u64 = 1;
pub const exit: u64 = 2;
pub const open_file: u64 = 3;
pub const close_file: u64 = 4;
pub const read_file: u64 = 5;
pub const list_file: u64 = 6;
pub const exec_demo: u64 = 7;
pub const stdin: u64 = 0;
pub const max_path: usize = 32;
pub const stdout: u64 = 1;

pub const errno = struct {
    pub const no_entry: i64 = -2;
    pub const io: i64 = -5;
    pub const bad_fd: i64 = -9;
    pub const again: i64 = -11;
    pub const access: i64 = -13;
    pub const fault: i64 = -14;
    pub const is_dir: i64 = -21;
    pub const invalid: i64 = -22;
    pub const too_many_files: i64 = -24;
    pub const no_space: i64 = -28;
    pub const name_too_long: i64 = -36;
    pub const no_sys: i64 = -38;
    pub const overflow: i64 = -75;
    pub const too_large: i64 = -90;
};

pub const Reply = union(enum) {
    value: i64,
    exit_code: u8,
    exec: void,
};

/// Respuestas sin acceso a memoria EL0, reloj, VFS ni dispositivos. Solo se
/// invoca tras comprobar el origen y el inmediato SVC. null exige el despacho
/// completo, incluso para FD distintos de stdout o selectores del reloj.
pub inline fn directValue(number: u64, arg0: u64, arg2: u64) ?i64 {
    if (number == info) return switch (arg0) {
        0 => @as(i64, version),
        1 => null,
        2 => @as(i64, max_write),
        else => errno.invalid,
    };
    if (number == write and arg0 == stdout and arg2 == 0) return 0;
    if (number > exec_demo) return errno.no_sys;
    return null;
}

/// Contrato backend: ticks() u64; copyFromUser(u64, []u8) !void;
/// writeConsole([]const u8) usize (cantidad aceptada, <= bytes.len).
/// No se escribe nada hasta que se ha validado y copiado el buffer completo.
pub fn dispatch(number: u64, args: [6]u64, backend: anytype) Reply {
    switch (number) {
        info => switch (args[0]) {
            0 => return .{ .value = version },
            1 => {
                const ticks = backend.ticks();
                return .{ .value = if (ticks > std.math.maxInt(i64)) errno.overflow else @intCast(ticks) };
            },
            2 => return .{ .value = max_write },
            else => return .{ .value = errno.invalid },
        },
        write => {
            if (args[0] != stdout) return .{ .value = errno.bad_fd };
            if (args[2] > max_write) return .{ .value = errno.too_large };
            if (args[2] == 0) return .{ .value = 0 }; // sin tocar el puntero
            var buffer: [max_write]u8 align(16) = undefined;
            const bytes = buffer[0..@intCast(args[2])];
            backend.copyFromUser(args[1], bytes) catch return .{ .value = errno.fault };
            const accepted = backend.writeConsole(bytes);
            // Si el driver agota su presupuesto de sondeo, devolver progreso
            // parcial; si no escribió nada, EAGAIN. No reintentar en EL1.
            if (accepted == 0) return .{ .value = errno.again };
            if (accepted > bytes.len) unreachable;
            return .{ .value = @intCast(accepted) };
        },
        exit => return if (args[0] <= 255)
            .{ .exit_code = @intCast(args[0]) }
        else
            .{ .value = errno.invalid },
        else => return .{ .value = errno.no_sys },
    }
}

fn fileError(err: anyerror) Reply {
    return .{ .value = switch (err) {
        error.BadFd => errno.bad_fd,
        error.AccessDenied => errno.access,
        error.NoEntry => errno.no_entry,
        error.NoSpace => errno.no_space,
        error.Busy => errno.again,
        error.TooManyFiles => errno.too_many_files,
        error.NameTooLong => errno.name_too_long,
        error.IsDirectory => errno.is_dir,
        error.Invalid => errno.invalid,
        else => errno.io,
    } };
}

/// Extensión opt-in de v1 para un dueño ELF. El probe estático conserva
/// dispatch() sin archivos, no se puede abrir nada desde su ventana.
pub fn dispatchFiles(number: u64, args: [6]u64, backend: anytype, disk: anytype, table: anytype) Reply {
    switch (number) {
        open_file => {
            if (args[1] > max_path) return .{ .value = errno.name_too_long };
            if (args[1] == 0) return .{ .value = errno.invalid };
            var path: [max_path]u8 = undefined;
            const bytes = path[0..@intCast(args[1])];
            backend.copyFromUser(args[0], bytes) catch return .{ .value = errno.fault };
            const fd = disk.open(table, bytes, args[2]) catch |err| return fileError(err);
            return .{ .value = @intCast(fd) };
        },
        close_file => {
            disk.close(table, args[0]) catch |err| return fileError(err);
            return .{ .value = 0 };
        },
        read_file => {
            if (args[2] > max_write) return .{ .value = errno.too_large };
            const requested: usize = @intCast(args[2]);
            const bytes = disk.peekRead(table, args[0], requested) catch |err| return fileError(err);
            // EOF o solicitud vacía no toca el puntero. En otro caso
            // validar todo lo solicitado, y copiar solo bytes disponibles.
            if (bytes.len == 0) return .{ .value = 0 };
            backend.copyToUser(args[1], bytes, requested) catch return .{ .value = errno.fault };
            disk.commitRead(table, args[0], bytes.len);
            return .{ .value = @intCast(bytes.len) };
        },
        write => {
            if (args[0] == stdout) return dispatch(number, args, backend);
            disk.checkWrite(table, args[0]) catch |err| return fileError(err);
            if (args[2] > max_write) return .{ .value = errno.too_large };
            if (args[2] == 0) return .{ .value = 0 };
            var buffer: [max_write]u8 align(16) = undefined;
            const bytes = buffer[0..@intCast(args[2])];
            backend.copyFromUser(args[1], bytes) catch return .{ .value = errno.fault };
            const accepted = disk.write(table, args[0], bytes) catch |err| return fileError(err);
            return .{ .value = @intCast(accepted) };
        },
        else => return dispatch(number, args, backend),
    }
}

/// Solo la shell autorizada puede leer UART y lanzar el programa del catálogo.
/// No consumir entrada hasta validar toda la petición (incluido cruce de página).
pub fn dispatchShell(number: u64, args: [6]u64, backend: anytype, disk: anytype, table: anytype) Reply {
    switch (number) {
        read_file => {
            if (args[0] != stdin) return dispatchFiles(number, args, backend, disk, table);
            if (args[2] > max_write) return .{ .value = errno.too_large };
            const requested: usize = @intCast(args[2]);
            if (requested == 0) return .{ .value = 0 };
            backend.validateToUser(args[1], requested) catch return .{ .value = errno.fault };
            var buffer: [max_write]u8 align(16) = undefined;
            const count = backend.readConsole(buffer[0..requested]);
            if (count == 0) return .{ .value = errno.again };
            backend.copyToUser(args[1], buffer[0..count], requested) catch unreachable;
            return .{ .value = @intCast(count) };
        },
        list_file => {
            if (args[2] > max_path) return .{ .value = errno.too_large };
            const name = disk.nameAt(args[0]) orelse return .{ .value = 0 };
            if (args[2] < name.len) return .{ .value = errno.too_large };
            backend.copyToUser(args[1], name, @intCast(args[2])) catch return .{ .value = errno.fault };
            return .{ .value = @intCast(name.len) };
        },
        exec_demo => {
            if (args[1] > max_path) return .{ .value = errno.name_too_long };
            if (args[1] == 0) return .{ .value = errno.invalid };
            var buffer: [max_path]u8 = undefined;
            const name = buffer[0..@intCast(args[1])];
            backend.copyFromUser(args[0], name) catch return .{ .value = errno.fault };
            if (!eql(name, "demo")) return .{ .value = errno.no_entry };
            return .{ .exec = {} };
        },
        else => return dispatchFiles(number, args, backend, disk, table),
    }
}

const Fake = struct {
    tick_value: u64 = 42,
    fail_copy: bool = false,
    copies: usize = 0,
    writes: usize = 0,
    accepted: usize = max_write,
    written: [max_write]u8 = undefined,

    fn ticks(self: *Fake) u64 {
        return self.tick_value;
    }
    fn copyFromUser(self: *Fake, address: u64, bytes: []u8) !void {
        self.copies += 1;
        if (self.fail_copy or address != 0xc0002000) return error.Fault;
        @memset(bytes, 0x41);
    }
    fn writeConsole(self: *Fake, bytes: []const u8) usize {
        self.writes += 1;
        const count = @min(bytes.len, self.accepted);
        @memcpy(self.written[0..count], bytes[0..count]);
        return count;
    }
};

test "info y numeros completos de 64 bits, exit acotado" {
    const t = std.testing;
    var fake: Fake = .{};
    try t.expectEqual(@as(i64, 1), dispatch(info, .{ 0, 0, 0, 0, 0, 0 }, &fake).value);
    try t.expectEqual(@as(i64, 42), dispatch(info, .{ 1, 0, 0, 0, 0, 0 }, &fake).value);
    try t.expectEqual(@as(i64, max_write), dispatch(info, .{ 2, 0, 0, 0, 0, 0 }, &fake).value);
    try t.expectEqual(errno.invalid, dispatch(info, .{ 1 << 32, 0, 0, 0, 0, 0 }, &fake).value);
    fake.tick_value = std.math.maxInt(u64);
    try t.expectEqual(errno.overflow, dispatch(info, .{ 1, 0, 0, 0, 0, 0 }, &fake).value);
    try t.expectEqual(errno.no_sys, dispatch((1 << 32) + write, [_]u64{0} ** 6, &fake).value);
    try t.expectEqual(errno.invalid, dispatch(exit, .{ 256, 0, 0, 0, 0, 0 }, &fake).value);
    try t.expectEqual(@as(u8, 255), dispatch(exit, .{ 255, 0, 0, 0, 0, 0 }, &fake).exit_code);
    try t.expectEqual(@as(usize, 0), fake.copies);
    try t.expectEqual(@as(usize, 0), fake.writes);
}

test "write valida fd y longitud antes de copiar; cero bytes no toca puntero" {
    const t = std.testing;
    var fake: Fake = .{};
    try t.expectEqual(errno.bad_fd, dispatch(write, .{ 2, 0, 0, 0, 0, 0 }, &fake).value);
    try t.expectEqual(errno.bad_fd, dispatch(write, .{ (1 << 32) + 1, 0, 1, 0, 0, 0 }, &fake).value);
    try t.expectEqual(errno.too_large, dispatch(write, .{ 1, 0, max_write + 1, 0, 0, 0 }, &fake).value);
    try t.expectEqual(errno.too_large, dispatch(write, .{ 1, 0, std.math.maxInt(u64), 0, 0, 0 }, &fake).value);
    try t.expectEqual(@as(i64, 0), dispatch(write, .{ 1, std.math.maxInt(u64), 0, 0, 0, 0 }, &fake).value);
    try t.expectEqual(@as(usize, 0), fake.copies);
    try t.expectEqual(@as(usize, 0), fake.writes);
}

test "copia toda o nada y UART parcial/acotada" {
    const t = std.testing;
    var fake: Fake = .{ .fail_copy = true };
    const args = [6]u64{ 1, 0xc0002000, 4, 0, 0, 0 };
    try t.expectEqual(errno.fault, dispatch(write, args, &fake).value);
    try t.expectEqual(@as(usize, 0), fake.writes);
    fake.fail_copy = false;
    try t.expectEqual(@as(i64, 4), dispatch(write, args, &fake).value);
    try t.expectEqualSlices(u8, "AAAA", fake.written[0..4]);
    fake.accepted = 2;
    try t.expectEqual(@as(i64, 2), dispatch(write, args, &fake).value);
    fake.accepted = 0;
    try t.expectEqual(errno.again, dispatch(write, args, &fake).value);
    try t.expectEqual(@as(usize, 4), fake.copies);
    try t.expectEqual(@as(usize, 3), fake.writes);
}

test "ruta directa conserva ABI sin acceder al backend" {
    const t = std.testing;
    var fake: Fake = .{ .fail_copy = true };
    const selectors = [_]u64{ 0, 1, 2, 3, 1 << 32, std.math.maxInt(u64) };
    const lengths = [_]u64{ 0, 1, max_write, max_write + 1, std.math.maxInt(u64) };
    const numbers = [_]u64{ info, write, exit, open_file, close_file, read_file, list_file, exec_demo, 8, 10, 1 << 32, std.math.maxInt(u64) };
    for (numbers) |number| {
        for (selectors) |arg0| {
            for (lengths) |len| {
                if (directValue(number, arg0, len)) |value| {
                    const reply = dispatch(number, .{ arg0, std.math.maxInt(u64), len, 0, 0, 0 }, &fake);
                    try t.expectEqual(value, reply.value);
                }
            }
        }
    }
    try t.expectEqual(@as(?i64, null), directValue(info, 1, 0));
    try t.expectEqual(@as(?i64, null), directValue(write, 2, 0));
    try t.expectEqual(@as(?i64, null), directValue(write, stdout, 1));
    for (exit..exec_demo + 1) |number| try t.expectEqual(@as(?i64, null), directValue(number, 0, 0));
    try t.expectEqual(@as(usize, 0), fake.copies);
    try t.expectEqual(@as(usize, 0), fake.writes);
}
