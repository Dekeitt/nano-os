//! Temporizador genérico ARM: CNTP de EL1, conectado al PPI 30.
//! Es un reloj periódico aproximado para la planificación preventiva; no un RTC.

const options = @import("boot_options");
const clock = @import("clock_math.zig");
const gic = @import("gicv2.zig");
const cpu = @import("../arch/aarch64/cpu.zig");

pub const tick_hz: u64 = 10;
var interval: u64 = 0;
var counter: u64 = 0;
var origin: if (options.apps_disk) u64 else void = if (options.apps_disk) 0 else {};
const Mode = enum { periodic, stopped, deadline, io_deadline, io_expired };
var mode: Mode = .periodic;
fn modeStorage() *volatile Mode { return &mode; }

fn tickStorage() *volatile u64 {
    // Solo un núcleo; IRQ y código EL1 leen/escriben el mismo contador alineado.
    return &counter;
}

/// Desactivar la fuente y obtener intervalo a partir de CNTFRQ_EL0.
pub fn prepare() ?u64 {
    cpu.nano_timer_disable();
    tickStorage().* = 0;
    const frequency = cpu.nano_timer_frequency();
    if (frequency < tick_hz) return null;
    const period_ticks = frequency / tick_hz;
    // TVAL interpreta el intervalo como entero con signo de 32 bits.
    if (period_ticks > 0x7fff_ffff) return null;
    interval = period_ticks;
    if (options.apps_disk) origin = cpu.nano_timer_counter();
    return frequency;
}

/// Debe ejecutarse después de prepare() y GIC.init().
pub fn start() void {
    if (options.idle_tickless or (options.block_irq or options.gpu_irq)) modeStorage().* = .periodic;
    cpu.nano_timer_program(interval);
}

/// Solo el manejador IRQ llama a esta función; no hace I/O serie.
pub fn onInterrupt() bool {
    // ISTATUS (bit 2) confirma que el comparador físico realmente expiró.
    const control = asm volatile ("mrs %[value], cntp_ctl_el0"
        : [value] "=r" (-> u64)
        :
        : .{ .memory = true });
    if ((control & (1 << 2)) == 0) return false;
    if (options.idle_tickless and modeStorage().* == .deadline) {
        cpu.nano_timer_disable();
        modeStorage().* = .stopped;
    } else if ((options.block_irq or options.gpu_irq) and modeStorage().* == .io_deadline) {
        cpu.nano_timer_disable();
        modeStorage().* = .io_expired;
    } else {
        // Mismo protocolo que nano_timer_program: mover TVAL, habilitar
        // y desenmascarar CNTP, y sincronizar antes de finalizar la IRQ.
        // Evitar la frontera de llamada en el camino periódico.
        asm volatile ("msr cntp_tval_el0, %[ticks]; msr cntp_ctl_el0, %[enabled]; isb"
            :
            : [ticks] "r" (interval), [enabled] "r" (@as(u64, 1))
            : .{ .memory = true });
    }
    tickStorage().* = tickStorage().* +% 1;
    return true;
}

pub fn ticks() u64 {
    return tickStorage().*;
}

/// Contador de tiempo, distinto del número de IRQ realmente atendidas.
/// Solo cambia la fuente del reloj del perfil persistente; mismo selector
/// ABI y unidades nominales de 100 ms. Los probes históricos cuentan IRQ.
pub fn clockTicks() u64 {
    if (options.apps_disk) return clock.elapsedTicks(cpu.nano_timer_counter(), origin, interval);
    return ticks();
}

pub fn clockAt(now: u64) u64 {
    if (options.apps_disk) return clock.elapsedTicks(now, origin, interval);
    return ticks();
}

/// Invocado solo al comprobar que no queda trabajo y con DAIF.I=1.
pub fn suspendIdle() void {
    if (!options.idle_tickless) return;
    if (!cpu.irqsMasked() or modeStorage().* != .periodic) unreachable;
    cpu.nano_timer_disable();
    gic.clearTimerPending();
    modeStorage().* = .stopped;
}

/// Restaurar quantum antes de devolver un evento o ejecutar otra rama.
pub fn resumeIdle() void {
    if (!options.idle_tickless) return;
    if (!cpu.irqsMasked() or modeStorage().* != .stopped) unreachable;
    start();
}

/// Plazo relativo de un quantum: se usa al retirar DMA/procesos para
/// verificar un despertar real sin reactivar la periodicidad.
pub fn armIdleDeadline() void {
    if (!options.idle_tickless) unreachable;
    suspendIdle();
    modeStorage().* = .deadline;
    cpu.nano_timer_program(interval);
}
pub fn deadlineComplete() bool {
    if (!options.idle_tickless) return false;
    return modeStorage().* == .stopped and (cpu.nano_timer_control() & 1) == 0;
}
pub fn quantum() u64 {
    return interval;
}

// El coordinador de I/O está en EL1 con DAIF.I=1, sin hilos EL1
// adicionales ni EL0 ejecutándose. Sustituimos el quantum solo mientras
// una petición síncrona espera; no modificamos el reloj monotónico.
pub fn armIoDeadline(deadline: u64) void {
    if (!(options.block_irq or options.gpu_irq) or !cpu.irqsMasked() or modeStorage().* != .periodic) unreachable;
    cpu.nano_timer_disable();
    gic.clearTimerPending();
    modeStorage().* = .io_deadline;
    cpu.nano_timer_program_absolute(deadline);
}
pub fn ioDeadlineArmed() bool {
    return (options.block_irq or options.gpu_irq) and modeStorage().* == .io_deadline;
}
pub fn ioExpired() bool {
    return (options.block_irq or options.gpu_irq) and modeStorage().* == .io_expired;
}
pub fn finishIoDeadline() void {
    if (!(options.block_irq or options.gpu_irq) or !cpu.irqsMasked() or
        (modeStorage().* != .io_deadline and modeStorage().* != .io_expired)) unreachable;
    cpu.nano_timer_disable();
    gic.clearTimerPending();
    start();
}
