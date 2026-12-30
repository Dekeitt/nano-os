const client = @import("client.zig");
const protocol = @import("protocol.zig");
const calc = @import("calc_model.zig");
const options = @import("gui_options");
const App = struct {
    state: calc.Calc = .{},
    busy: bool = false,
    pub fn init(s: *App, v: *protocol.View) void {
        if (client.nano_call(3, 0, 0, 0) != -13) client.exit(5);
        if (options.preempt_probe) {
            // Forzar al menos una IRQ preventiva real al inicio; no se repite.
            // Autoprueba: retrasa el primer frame hasta 100 ms de CPU activa.
            const tick = client.nano_call(0, 1, 0, 0);
            while (client.nano_call(0, 1, 0, 0) == tick) {}
        }
        s.state.view(v);
    }
    /// Solo en la imagen de prueba: tras F9 contesta y no vuelve a bloquearse nunca.
    pub fn idle(s: *App) void {
        while (@as(*volatile bool, &s.busy).*) {}
    }
    pub fn key(s: *App, code: u16, v: *protocol.View) void {
        if (options.busy_probe and code == 67) s.busy = true;
        if (code == 68) {
            // F10: sonda explícita de aislamiento (lectura EL0 MMIO prohibida).
            const ptr: *volatile u32 = @ptrFromInt(0x0a000000);
            _ = ptr.*;
            client.exit(6);
        }
        s.state.key(code);
        s.state.view(v);
    }
};
export fn _start() callconv(.c) noreturn {
    var app = App{};
    client.run(3, protocol.View, &app);
}
