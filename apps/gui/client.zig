//! Bucle de cliente común. Cada raíz ELF enlaza solo su propio modelo.
//! Un turno envía un mensaje y espera un aviso: una tecla o, con el valor 0, la
//! petición del siguiente trozo de la misma ventana.
const protocol = @import("protocol.zig");
const options = @import("gui_options");
pub extern fn nano_call(u64, u64, u64, u64) i64;
var marker: u64 = 0x4e414e4f;
pub fn exit(status: u64) noreturn {
    _ = nano_call(2, status, 0, 0);
    unreachable;
}
pub fn run(id: u64, comptime Grid: type, app: anytype) noreturn {
    if (@as(*volatile u64, &marker).* != 0x4e414e4f) exit(1);
    var view: Grid = undefined;
    view.clear();
    var out = protocol.Outbox(Grid){ .shown = undefined };
    out.shown.clear();
    var message: protocol.Message = undefined;
    const size = @sizeOf(protocol.Message);
    // Pruebas reales de derechos: dibujo/presentar/entrada solo compositor,
    // ruta prohibida cliente-cliente, puntero EL1, recepción inválida.
    const other: u64 = if (id == 2) 3 else 2;
    if (nano_call(10, @intFromPtr(&view), 1, 0) != -13 or
        nano_call(11, 0, 0, 0) != -13 or nano_call(12, 0, 0, 0) != -13 or
        nano_call(8, other, @intFromPtr(&view), size) != -13 or
        nano_call(8, 1, 0x0a000000, size) != -14 or
        nano_call(13, 1, 0x0a000000, 2) != -14) exit(2);
    app.init(&view);
    while (true) {
        out.next(&view, &message);
        const sent = nano_call(8, 1, @intFromPtr(&message), size);
        if (sent == -32) exit(0);
        if (sent != size) exit(3);
        if (options.busy_probe and message.more == 0) app.idle();
        var event: u16 = 0;
        const got = nano_call(13, 1, @intFromPtr(&event), @sizeOf(u16));
        if (got == -32) exit(0);
        if (got != @sizeOf(u16)) exit(4);
        if (event == 0) continue;
        view.clear();
        app.key(event, &view);
    }
}
