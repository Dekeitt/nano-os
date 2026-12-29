//! GICv2 para QEMU virt-8.2, secure=off, un único CPU.
//! Se habilita únicamente el PPI del temporizador físico de EL1.

const cpu = @import("../arch/aarch64/cpu.zig");
const distributor: usize = 0x0800_0000;
const interface: usize = 0x0801_0000;

pub const timer_intid: u32 = 30;

fn dist(offset: usize) *volatile u32 {
    return @ptrFromInt(distributor + offset);
}

fn iface(offset: usize) *volatile u32 {
    return @ptrFromInt(interface + offset);
}

fn priority(id: u32) *volatile u8 {
    return @ptrFromInt(distributor + 0x400 + @as(usize, id));
}

/// IRQ enmascaradas en la CPU mientras configuramos el GIC.
pub fn init() void {
    dist(0x000).* = 0; // GICD_CTLR
    iface(0x000).* = 0; // GICC_CTLR
    cpu.nano_dsb();

    // Deshabilitar todas las líneas implementadas antes de seleccionar una.
    const banks = (dist(0x004).* & 0x1f) + 1; // GICD_TYPER.ITLinesNumber
    var i: usize = 0;
    while (i < banks) : (i += 1) {
        dist(0x180 + 4 * i).* = 0xffff_ffff; // GICD_ICENABLERn
        dist(0x280 + 4 * i).* = 0xffff_ffff; // GICD_ICPENDRn
    }

    // Los PPI son locales al CPU. El temporizador es de nivel, no de flanco.
    // En el perfil sin extensiones de seguridad usamos el grupo 0.
    dist(0x080).* = 0; // GICD_IGROUPR0
    const config_bit = @as(u32, 1) << @as(u5, @intCast(2 * (timer_intid - 16) + 1));
    dist(0xc04).* = dist(0xc04).* & ~config_bit; // GICD_ICFGR1
    priority(timer_intid).* = 0x80;

    iface(0x004).* = 0xff; // GICC_PMR: admitir todas las prioridades útiles.
    iface(0x008).* = 0; // GICC_BPR
    dist(0x100).* = @as(u32, 1) << @as(u5, @intCast(timer_intid)); // ISENABLER0
    dist(0x000).* = 1;
    iface(0x000).* = 1;
    cpu.nano_dsb();
}

/// SPI de nivel de la consola, solo como fuente de despertar de WFI. El
/// dispositivo la mantiene enmascarada fuera de pl011.waitReadable().
pub fn enableConsoleWake(id: u32) void {
    const bank: usize = id / 32;
    const mask = @as(u32, 1) << @as(u5, @truncate(id));
    dist(0x080 + 4 * bank).* &= ~mask; // grupo 0
    dist(0xc00 + 4 * (id / 16)).* &= ~(@as(u32, 2) << @as(u5, @truncate((id % 16) * 2)));
    const target: *volatile u8 = @ptrFromInt(distributor + 0x800 + @as(usize, id));
    target.* = 1;
    priority(id).* = 0x80;
    dist(0x100 + 4 * bank).* = mask;
    cpu.nano_dsb();
}

/// Leer IAR cambia una interrupción pendiente a activa.
pub inline fn acknowledge() u32 {
    return iface(0x00c).*;
}

pub fn interruptId(token: u32) u32 {
    return token & 0x3ff;
}

/// INTID 1020-1023: valores especiales, no se escribe un EOI para ellos.
pub fn isSpecial(id: u32) bool {
    return id >= 1020;
}

/// La fuente de nivel debe quedar desactivada antes de finalizar la IRQ.
pub fn end(token: u32) void {
    // Mismas barreras completas antes/después de EOI, sin dos llamadas
    // al helper de ensamblador. No adelantar EOIR al rearme de la fuente.
    asm volatile ("dsb sy" ::: .{ .memory = true });
    iface(0x010).* = token; // GICC_EOIR: conservar token completo.
    asm volatile ("dsb sy" ::: .{ .memory = true });
}

/// Configurar únicamente un SPI de un transporte validado por DTB, IRQ
/// enmascaradas; no tocar temporizador, grupo ni otras líneas habilitadas.
pub fn enableVirtio(id: u32, edge: bool) !void {
    const banks = (dist(0x004).* & 0x1f) + 1;
    if (!cpu.irqsMasked() or id < 48 or id >= 80 or id >= banks * 32) return error.VirtioIntid;
    const bank: usize = id / 32;
    const mask = @as(u32, 1) << @as(u5, @truncate(id));
    dist(0x180 + 4 * bank).* = mask;
    dist(0x080 + 4 * bank).* &= ~mask; // grupo 0
    const config = dist(0xc00 + 4 * (id / 16));
    const edge_bit = @as(u32, 2) << @as(u5, @truncate((id % 16) * 2));
    config.* = if (edge) config.* | edge_bit else config.* & ~edge_bit;
    const target: *volatile u8 = @ptrFromInt(distributor + 0x800 + @as(usize,id));
    target.* = 1; // CPU0 (único CPU)
    priority(id).* = 0x80;
    cpu.nano_dsb();
    // No borrar pending: puede haberse producido un evento desde DRIVER_OK.
    dist(0x100 + 4 * bank).* = mask;
    cpu.nano_dsb();
}

pub fn disableVirtio(id: u32) void {
    dist(0x180 + 4 * (id / 32)).* = @as(u32, 1) << @as(u5, @truncate(id));
    cpu.nano_dsb();
    dist(0x280 + 4 * (id / 32)).* = @as(u32, 1) << @as(u5, @truncate(id));
    cpu.nano_dsb();
}


// Solo el coordinador EL1, con IRQ enmascaradas y CNTP desarmado.
// El PPI es de nivel: descartar únicamente un plazo de scheduling ya inútil.
pub fn clearTimerPending() void {
    cpu.nano_dsb();
    dist(0x280).* = @as(u32, 1) << @as(u5, @intCast(timer_intid));
    cpu.nano_dsb();
}

// Probe de GPU: set-pending de su SPI, sin alterar el dispositivo ni DMA.
pub fn probePending(id: u32) void {
    if (!cpu.irqsMasked() or id < 48 or id >= 80) unreachable;
    dist(0x200 + 4 * (id / 32)).* = @as(u32, 1) << @as(u5, @truncate(id));
    cpu.nano_dsb();
}
