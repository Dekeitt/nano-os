//! Nombre de un error sin @errorName: esa primitiva incluye en la imagen una
//! tabla de 16 bytes por cada error del programa, sea o no alcanzable desde el
//! punto que lo imprime. Aquí solo viajan los del conjunto recibido: dos bytes
//! de código y el nombre terminado en NUL.
const std = @import("std");

pub fn of(err: anytype) []const u8 {
    const table = Table(@TypeOf(err));
    return find(&table.codes, table.names, @intFromError(err));
}

/// Lo que puede rechazar un montaje o detener una petición de disco. Reunidos para
/// que driver y montaje compartan tabla; si falta uno, no compila.
pub const Disk = error{
    BlockTimeout, BlockTimeoutIrqMissing, BlockConfigChanged, BlockUsedIndex, BlockReply, BlockIo,
    BlockNotReady, BlockIrqContext, BlockOutstanding, OutOfRange, AccessDenied,
    UnsupportedBpb, VolumeBounds, NotFat16, FatBounds, FatMirror, FatReserved, UnsupportedEntry,
    TooManyFiles, InvalidName, DuplicateName, FileTooLarge, EmptyCluster, InvalidChain, TooFragmented,
};

fn Table(comptime Set: type) type {
    const members = @typeInfo(Set).error_set orelse
        @compileError("se necesita un conjunto de errores concreto");
    return struct {
        const codes = blk: {
            var values: [members.len]u16 = undefined;
            for (members, &values) |member, *value| value.* = @intFromError(@field(anyerror, member.name));
            break :blk values;
        };
        const names = blk: {
            var text: []const u8 = "";
            for (members) |member| text = text ++ member.name ++ "\x00";
            break :blk text;
        };
    };
}

fn find(codes: []const u16, names: []const u8, code: u16) []const u8 {
    var start: usize = 0;
    for (codes) |candidate| {
        var end = start;
        while (names[end] != 0) end += 1;
        if (candidate == code) return names[start..end];
        start = end + 1;
    }
    return "?";
}

test "nombres idénticos a @errorName para todo el conjunto" {
    const Set = error{ OutOfMemory, A, InvalidKernelBounds, NoMemory };
    inline for (@typeInfo(Set).error_set.?) |member| {
        const err: Set = @field(Set, member.name);
        try std.testing.expectEqualStrings(@errorName(err), of(err));
    }
    try std.testing.expectEqualStrings("?", find(&.{ 1, 2 }, "Uno\x00Dos\x00", 3));
}
