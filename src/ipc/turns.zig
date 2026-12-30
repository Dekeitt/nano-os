//! A quién le toca cuando varios procesos están listos. Turno circular con favores: el
//! compositor si hay entrada nueva, quien pidió algo al kernel y ya lo tiene, y quien acaba
//! de recibir un mensaje. Tras `max_favors` seguidos corre otro: ni un proceso que no se
//! bloquea nunca deja sin teclado a los demás, ni una entrada continua lo deja a él sin CPU.
const std = @import("std");
pub const max_favors = 16;

pub const Turns = struct {
    next: usize = 0,
    last: usize = 0, // último turno circular: los favores no lo mueven
    favor: bool = false,
    favors: usize = 0,

    pub fn mayFavor(s: *const Turns) bool {
        return s.favors < max_favors;
    }
    /// Entrada para `id`. Sin nadie más esperando no es un favor.
    pub fn grant(s: *Turns, id: usize, others: bool) void {
        s.next = id;
        s.favor = others;
    }
    /// `id` es el primero listo desde `next`.
    pub fn begin(s: *Turns, id: usize) void {
        if (s.favor) {
            s.favors += 1;
        } else {
            s.favors = 0;
            s.last = id;
        }
    }
    /// `wanted` es quien debe seguir, o null si lo cortó una interrupción.
    pub fn end(s: *Turns, wanted: ?usize, count: usize) void {
        s.favor = wanted != null and s.mayFavor();
        s.next = if (s.favor) wanted.? else (s.last + 1) % count;
    }
};

test "turno circular sin favores" {
    var t = Turns{};
    for (0..9) |i| {
        try std.testing.expectEqual(i % 4, t.next);
        t.begin(t.next);
        t.end(null, 4);
        try std.testing.expectEqual(0, t.favors);
    }
}
test "quien pidió un servicio continúa, con tope" {
    var t = Turns{};
    var turns: usize = 0;
    while (t.next == 0) : (turns += 1) {
        t.begin(0);
        t.end(0, 4);
    }
    try std.testing.expectEqual(max_favors + 1, turns);
    try std.testing.expectEqual(1, t.next);
    t.begin(1); // el turno de otro devuelve los favores
    try std.testing.expect(t.mayFavor());
}
test "dos procesos que se despiertan entre sí ceden el turno" {
    var t = Turns{};
    var turns: usize = 0;
    while (t.next != 2) : (turns += 1) {
        const id = t.next;
        t.begin(id);
        t.end(1 - id, 4);
        if (turns > 2 * (max_favors + 1)) return error.Starved;
    }
}
test "una entrada continua cede el turno" {
    var t = Turns{};
    var events: usize = 0;
    var others: usize = 0;
    for (0..100) |_| {
        // El compositor espera y siempre hay un evento; el proceso 2 siempre está listo.
        if (t.mayFavor()) {
            t.grant(0, true);
            events += 1;
        }
        const id: usize = if (t.next == 0) 0 else 2;
        others += @intFromBool(id == 2);
        t.begin(id);
        t.end(null, 4);
    }
    try std.testing.expectEqual(95, events);
    try std.testing.expectEqual(5, others);
}
test "sin nadie más esperando, la entrada no gasta favores" {
    var t = Turns{};
    for (0..100) |_| {
        t.grant(0, false);
        t.begin(0);
        t.end(null, 4);
    }
    try std.testing.expectEqual(0, t.favors);
}
