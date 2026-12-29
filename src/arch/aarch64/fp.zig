//! Contexto SIMD/FP perezoso. Una excepción solo guarda q0-q3 (en Frame); el
//! resto sigue en los registros mientras no entre otro contexto, así que una
//! syscall, un tick o volver al mismo proceso no lo mueven.
pub const State = extern struct {
    fpcr: u64 = 0,
    fpsr: u64 = 0,
    simd: [56]u64 align(16) = [_]u64{0} ** 56, // q4-q31
};
comptime {
    if (@sizeOf(State) != 464 or @offsetOf(State, "simd") != 16) @compileError("State no coincide con fp.S");
}

pub extern fn nano_fp_save(*State) callconv(.c) void;
pub extern fn nano_fp_load(*const State) callconv(.c) void;
/// Solo al cambiar entre contextos EL1 distintos, con IRQ enmascaradas.
pub extern fn nano_fp_switch(*State, *const State) callconv(.c) void;

/// Contexto cuyos valores están ahora en los registros.
var owner: ?*State = null;

/// Antes de volver a EL0, con IRQ enmascaradas. Un contexto nuevo carga su State
/// a cero: nunca hereda registros del anterior.
pub fn activate(state: *State) void {
    if (owner == state) return;
    if (owner) |previous| nano_fp_save(previous);
    nano_fp_load(state);
    owner = state;
}

/// Al preparar o retirar un contexto: lo que haya en los registros ya no es suyo.
pub fn reset(state: *State) void {
    if (owner == state) owner = null;
    state.* = .{};
}
