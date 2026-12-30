//! Consola UART PL011 por sondeo, exclusiva de la máquina QEMU virt-8.2.
//! La dirección y el reloj son constantes del perfil de plataforma, no de ARM.

const std = @import("std");
const cpu = @import("../arch/aarch64/cpu.zig");
const options = @import("boot_options");
const base: usize = 0x0900_0000;
/// SPI 1 de QEMU virt.
pub const intid: u32 = 33;
const clock_hz: u32 = 24_000_000;
const baud: u32 = 115_200;

const dr = 0x00;
const fr = 0x18;
const ibrd = 0x24;
const fbrd = 0x28;
const lcr_h = 0x2c;
const cr = 0x30;
const imsc = 0x38;
const icr = 0x44;

/// ¿Se muestra el diagnóstico del kernel (write, writeHex, writeDecimal)? Los
/// escritorios callan salvo con `-append log`. En las demás imágenes la serie es
/// la interfaz y no cambia nada. Lo que escriben los programas sale siempre.
pub const can_be_quiet = options.desktop;
var verbose: bool = false;
pub fn setVerbose(on: bool) void {
    verbose = on;
}
/// Algo ha fallado: desde aquí se ve todo.
pub fn alert() void {
    verbose = true;
}

fn reg(offset: usize) *volatile u32 {
    return @ptrFromInt(base + offset);
}

/// 8 bits, sin paridad, 1 bit de parada; FIFO habilitada.
pub fn init() void {
    reg(cr).* = 0;
    reg(imsc).* = 0;
    reg(icr).* = 0x7ff;

    // Divisor PL011 escalado por 64 y redondeado al entero más próximo.
    const divisor = (4 * clock_hz + baud / 2) / baud;
    reg(ibrd).* = divisor / 64;
    reg(fbrd).* = divisor % 64;
    reg(lcr_h).* = (3 << 5) | (1 << 4);
    reg(cr).* = (1 << 9) | (1 << 8) | 1;
}

const fifo_depth = 16;

/// Huecos seguros en la FIFO de transmisión con una sola lectura de FR: vacía
/// (TXFE) admite 16 bytes; ni vacía ni llena (TXFF) garantiza solo uno.
fn room() usize {
    const flags = reg(fr).*;
    if (flags & (1 << 7) != 0) return fifo_depth;
    return @intFromBool(flags & (1 << 5) == 0);
}

/// Diagnóstico. Normaliza LF a CRLF para terminales serie.
pub fn write(bytes: []const u8) void {
    if (can_be_quiet and !verbose) return;
    var free: usize = 0;
    for (bytes) |byte| {
        var next = byte;
        if (byte == '\n') next = '\r';
        while (true) {
            while (free == 0) free = room();
            reg(dr).* = next;
            free -= 1;
            if (next == byte) break;
            next = byte;
        }
    }
}

/// Representación hexadecimal fija para registros de 64 bits.
pub fn writeHex(value: u64) void {
    if (can_be_quiet and !verbose) return;
    // Sin copiar un literal: serían cargas de 8 bytes a una dirección cualquiera
    // y esto se llama con la MMU apagada, donde lo desalineado aborta.
    var text: [18]u8 align(16) = undefined;
    text[0] = '0';
    text[1] = 'x';
    var rest = value;
    var i: usize = text.len;
    while (i > 2) {
        i -= 1;
        text[i] = "0123456789abcdef"[@as(usize, @intCast(rest & 0xf))];
        rest >>= 4;
    }
    write(&text);
}

/// Decimal sin std.fmt, heap ni dependencias de SO.
pub fn writeDecimal(value: u64) void {
    if (can_be_quiet and !verbose) return;
    var digits: [20]u8 = undefined;
    var n = value;
    var i: usize = digits.len;
    while (true) {
        i -= 1;
        digits[i] = '0' + @as(u8, @intCast(n % 10));
        n /= 10;
        if (n == 0) break;
    }
    write(digits[i..]);
}

/// Una línea de diagnóstico: cada `%` es el siguiente valor en decimal y cada `$`,
/// en hexadecimal. Un texto por línea ocupa bastante menos código que una llamada
/// por trozo, y el número de valores se comprueba al compilar.
pub inline fn print(comptime text: []const u8, values: [std.mem.count(u8, text, "%") + std.mem.count(u8, text, "$")]u64) void {
    printValues(text, &values);
}
fn printValues(text: []const u8, values: [*]const u64) void {
    if (can_be_quiet and !verbose) return;
    var used: usize = 0;
    var start: usize = 0;
    for (text, 0..) |c, i| {
        if (c != '%' and c != '$') continue;
        write(text[start..i]);
        if (c == '%') writeDecimal(values[used]) else writeHex(values[used]);
        used += 1;
        start = i + 1;
    }
    write(text[start..]);
}

/// Bytes de usuario sin normalizar CR/LF. Presupuesto por byte, no una
/// garantia temporal de hardware. Devuelve progreso parcial si FIFO no cede.
pub fn writeBounded(bytes: []const u8) usize {
    const polls_per_byte = 4096;
    var free: usize = 0;
    for (bytes, 0..) |byte, i| {
        var polls: usize = 0;
        while (free == 0) {
            free = room();
            if (free != 0) break;
            polls += 1;
            if (polls == polls_per_byte) return i;
        }
        reg(dr).* = byte;
        free -= 1;
    }
    return bytes.len;
}

/// RX por sondeo no bloqueante. Máximo un acceso DR por byte solicitado.
/// Un dato con error se descarta; nunca se espera a la llegada de datos.
pub fn readAvailable(bytes: []u8) usize {
    var count: usize = 0;
    for (0..bytes.len) |_| {
        if (reg(fr).* & (1 << 4) != 0) break; // RXFE
        const data = reg(dr).*;
        if (data & 0xf00 != 0) {
            reg(0x04).* = 0; // ECR
            continue;
        }
        bytes[count] = @truncate(data);
        count += 1;
    }
    return count;
}

/// Dormir hasta que llegue un byte o cualquier IRQ habilitada (p. ej. el tick).
/// La línea RX solo se desenmascara durante WFI y es de nivel: con DAIF.I=1 no
/// llega a entregarse, solo despierta. No hay carrera entre comprobar la FIFO y
/// dormir, porque RXRIS/RTRIS queda activo mientras haya datos.
pub fn waitReadable() void {
    if (!cpu.irqsMasked()) unreachable;
    reg(imsc).* = (1 << 4) | (1 << 6); // RXIM, RTIM (FIFO por debajo del umbral)
    cpu.nano_dsb();
    if (reg(fr).* & (1 << 4) != 0) cpu.nano_wait_irq();
    reg(imsc).* = 0;
    cpu.nano_dsb();
}
