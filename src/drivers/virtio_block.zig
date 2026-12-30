//! VirtIO 1.2 Block MMIO moderno, 512 B, una petición en vuelo.
//! Una página DMA, sin DMA de usuario ni acceso a discos físicos.
const error_name = @import("../error_name.zig");
const options = @import("boot_options");
const irq = @import("block_irq.zig");
const timer = @import("generic_timer.zig");
const cpu = @import("../arch/aarch64/cpu.zig");
const std = @import("std");
const uart = @import("pl011.zig");
const dma_page = @import("../fs/dma_page.zig");

pub const sector_size = 512;
pub const Sector = [sector_size]u8;
/// Sectores por petición: lo que queda de la página tras las colas.
const max_run = dma_page.run_limit;
const data_offset = 512;
const status_offset = 160;
const n = 4;
const Desc = extern struct { addr: u64, len: u32, flags: u16, next: u16 };
const Avail = extern struct { flags: u16, idx: u16, ring: [n]u16 };
const UsedEntry = extern struct { id: u32, len: u32 };
const Used = extern struct { flags: u16, idx: u16, ring: [n]UsedEntry };
const Header = extern struct { kind: u32, reserved: u32 = 0, sector: u64 };
const poll_budget = 20_000_000;
const WaitStats = struct { probes: u64 = 0, waits: u64 = 0 };
comptime {
    if (@sizeOf(Desc) != 16 or @sizeOf(Avail) != 12 or @sizeOf(Used) != 36 or @sizeOf(Header) != 16)
        @compileError("layout block");
    if (data_offset + max_run * sector_size != 4096 or status_offset < 128 + @sizeOf(Header) or status_offset >= data_offset)
        @compileError("página DMA");
}
fn reg(base: usize, offset: usize) *volatile u32 {
    return @ptrFromInt(base + offset);
}
pub fn find() !usize {
    var found: ?usize = null;
    for (0..32) |i| {
        const base = 0x0a000000 + i * 0x200;
        if (reg(base, 0).* != 0x74726976 or reg(base, 8).* != 2) continue;
        if (reg(base, 4).* != 2) return error.LegacyBlock;
        if (found != null) return error.MultipleBlock;
        found = base;
    }
    return found orelse error.NoBlock;
}
pub const Block = struct {
    base: usize,
    dma: u64,
    capacity: u64 = 0,
    read_only: bool = false,
    has_flush: bool = false,
    ready: bool = false,
    reads: u64 = 0,
    writes: u64 = 0,
    flushes: u64 = 0,
    page: dma_page.State = .{},
    const Page = dma_page.Sectors(Block);
    pub const run_limit = max_run;
    pub const forget = Page.forget;
    pub const view = Page.view;
    pub const readSector = Page.readSector;
    pub const writeSector = Page.writeSector;
    pub const stage = Page.stage;
    pub const flush = Page.flush;
    pub const table = Page.table;
    pub const store = Page.store;
    fn read(b: *const Block, off: usize) u32 {
        return reg(b.base, off).*;
    }
    fn write(b: *const Block, off: usize, value: u32) void {
        reg(b.base, off).* = value;
    }
    fn address(b: *const Block, off: usize, value: u64) void {
        b.write(off, @truncate(value));
        b.write(off + 4, @truncate(value >> 32));
    }
    fn desc(b: *const Block) *volatile [n]Desc {
        return @ptrFromInt(b.dma);
    }
    fn avail(b: *const Block) *volatile Avail {
        return @ptrFromInt(b.dma + 64);
    }
    fn used(b: *const Block) *volatile Used {
        return @ptrFromInt(b.dma + 80);
    }
    pub fn slot(b: *const Block, i: usize) *Sector {
        return @ptrFromInt(b.dma + data_offset + i * sector_size);
    }
    fn status(b: *const Block) *volatile u8 {
        return @ptrFromInt(b.dma + status_offset);
    }
    pub fn reset(b: *Block) !void {
        b.forget();
        if (options.block_irq) irq.stop(b.base);
        b.write(0x70, 0);
        cpu.nano_dsb();
        for (0..poll_budget) |_| {
            if (b.read(0x70) == 0) {
                b.ready = false;
                return;
            }
        }
        return error.BlockResetTimeout;
    }
    pub fn configure(b: *Block) !void {
        try b.reset();
        b.write(0x70, 1);
        b.write(0x70, 3);
        b.write(0x14, 0);
        const low = b.read(0x10);
        b.read_only = low & (1 << 5) != 0;
        b.has_flush = low & (1 << 9) != 0;
        if (!b.read_only and !b.has_flush) return error.BlockNoFlush;
        b.write(0x14, 1);
        if (b.read(0x10) & 1 == 0) return error.BlockVersion;
        b.write(0x24, 0);
        b.write(0x20, low & ((1 << 5) | (1 << 9)));
        b.write(0x24, 1);
        b.write(0x20, 1);
        b.write(0x70, 11);
        if (b.read(0x70) & 8 == 0) return error.BlockFeatures;
        b.write(0x30, 0);
        if (b.read(0x34) < n or b.read(0x44) != 0) return error.BlockQueue;
        const memory: *[4096]u8 = @ptrFromInt(b.dma);
        @memset(memory, 0);
        b.avail().flags = if (options.block_irq) 0 else 1;
        b.write(0x38, n);
        b.address(0x80, b.dma);
        b.address(0x90, b.dma + 64);
        b.address(0xa0, b.dma + 80);
        cpu.nano_dsb();
        b.write(0x44, 1);
        b.write(0x70, 15);
        if (b.read(0x70) & 15 != 15 or b.read(0x70) & 0xc0 != 0) return error.BlockNotReady;
        for (0..32) |_| {
            const generation = b.read(0xfc);
            const lo = b.read(0x100);
            const hi = b.read(0x104);
            cpu.nano_dsb();
            if (generation == b.read(0xfc)) {
                b.capacity = @as(u64, hi) << 32 | lo;
                if (b.capacity == 0) return error.BlockCapacity;
                if (options.block_irq) try irq.start(b.base);
                if (options.block_benchmark) uart.write(if (options.block_irq) "BLOCK: backend=irq\n" else "BLOCK: backend=poll\n");
                b.ready = true;
                return;
            }
        }
        return error.BlockConfigChanged;
    }
    fn request(b: *Block, kind: u32, lba: u64, first: u32, sectors: u32) !void {
        if (!b.ready or b.read(0x70) & 0xc0 != 0) return error.BlockNotReady;
        if (options.block_irq) {
            if (!cpu.irqsMasked() or cpu.nano_read_current_el() != 1) return error.BlockIrqContext;
            if (irq.configChanged()) {
                b.ready = false;
                return error.BlockConfigChanged;
            }
        }
        const old = b.avail().idx;
        if (b.used().idx != old) {
            b.ready = false;
            return error.BlockOutstanding;
        }
        const hdr: *Header = @ptrFromInt(b.dma + 128);
        hdr.* = .{ .kind = kind, .sector = lba };
        b.status().* = 0xff;
        const status_idx: u16 = if (kind == 4) 1 else 2;
        b.desc()[0] = .{ .addr = b.dma + 128, .len = 16, .flags = 1, .next = 1 };
        if (kind != 4) b.desc()[1] = .{ .addr = @intFromPtr(b.slot(first)), .len = sector_size * sectors, .flags = if (kind == 0) 3 else 1, .next = 2 };
        b.desc()[status_idx] = .{ .addr = b.dma + status_offset, .len = 1, .flags = 2, .next = 0 };
        b.avail().ring[old % n] = 0;
        cpu.nano_dsb();
        const next = old +% 1;
        b.avail().idx = next;
        cpu.nano_dsb();
        const measured_start = if (options.block_irq or options.block_benchmark) cpu.nano_timer_counter() else 0;
        const irq_before = if (options.block_irq and options.block_benchmark) irq.count() else 0;
        if (!options.block_timeout_probe) b.write(0x50, 0);
        // Tras publicación, cualquier fallo de transporte prohíbe reutilizar DMA
        // hasta reset confirmado; errores de estado completados también son fail-stop.
        errdefer |failure| {
            const err: error_name.Disk = failure;
            b.ready = false;
            uart.alert();
            uart.write("BLOCK: request failed kind="); uart.writeDecimal(kind);
            uart.write(" reason="); uart.write(error_name.of(err)); uart.write("\n");
        }
        const start = if (options.block_irq or options.block_benchmark) measured_start else cpu.nano_timer_counter();
        const limit = cpu.nano_timer_frequency() * 3;
        var stats: WaitStats = .{};
        if (options.block_irq) {
            try b.waitIrq(old,start,limit,&stats);
        } else {
            // Sondeo histórico: comprobar el plazo cada 256 lecturas.
            var probe: u8 = 0;
            while (b.used().idx == old) : (probe +%= 1) {
                if (options.block_benchmark) stats.probes += 1;
                if (probe == 0 and cpu.nano_timer_counter() -% start >= limit)
                    return error.BlockTimeout;
            }
            if (options.block_benchmark) stats.probes += 1;
        }
        cpu.nano_dsb();
        if (b.used().idx != next) return error.BlockUsedIndex;
        const entry = b.used().ring[old % n];
        if (entry.id != 0 or entry.len != @as(u32, if (kind == 0) sector_size * sectors + 1 else 1)) return error.BlockReply;
        if (b.status().* != 0) return error.BlockIo;
        if (options.block_irq) {
            // Permitir que se atienda una IRQ ya pendiente cuando used.idx
            // fue visible antes del primer WFI. Una IRQ tardía también es
            // válida: el ISR nunca accede a descriptores ni decide éxito.
            cpu.nano_enable_irq();
            cpu.nano_mask_all();
            if (irq.configChanged() or b.read(0x70) & 0xc0 != 0) return error.BlockConfigChanged;
        } else {
            const status_irq = b.read(0x60) & 3;
            if (status_irq != 0) b.write(0x64, status_irq);
        }
        if (options.block_benchmark) {
            const elapsed = cpu.nano_timer_counter() -% measured_start;
            uart.write("BLOCK REQUEST seq="); uart.writeDecimal(b.reads+b.writes+b.flushes+1);
            uart.write(" kind="); uart.writeDecimal(kind);
            uart.write(" lba="); uart.writeDecimal(lba);
            uart.write(" probes="); uart.writeDecimal(stats.probes);
            uart.write(" waits="); uart.writeDecimal(stats.waits);
            uart.write(" irq="); uart.writeDecimal(if (options.block_irq) irq.count()-irq_before else 0);
            uart.write(" ticks="); uart.writeDecimal(elapsed); uart.write("\n");
        }
    }

    fn waitIrq(b: *Block, old: u16, start: u64, limit: u64, stats: *WaitStats) !void {
        var armed = false;
        defer if (armed) timer.finishIoDeadline();
        while (true) {
            if (options.block_benchmark) stats.probes += 1;
            // used.idx es autoritativo; una IRQ sola jamás completa una petición.
            if (b.used().idx != old) return;
            if (irq.configChanged() or b.read(0x70) & 0xc0 != 0) return error.BlockConfigChanged;
            const elapsed = cpu.nano_timer_counter() -% start;
            if (timer.ioExpired() or elapsed >= limit) {
                if (options.block_timeout_probe) {
                    if (!armed or !timer.ioExpired()) return error.BlockTimeoutIrqMissing;
                    uart.write("BLOCK DEADLINE elapsed="); uart.writeDecimal(elapsed);
                    uart.write(" limit="); uart.writeDecimal(limit);
                    uart.write(" irq=1 ctl="); uart.writeDecimal(cpu.nano_timer_control() & 1); uart.write("\n");
                }
                return error.BlockTimeout;
            }
            if (!armed) {
                // Comparador absoluto: nunca ampliar los tres segundos por
                // despertares espurios ni por trabajo de entrada.
                timer.armIoDeadline(start +% limit);
                armed = true;
            }
            if (options.block_benchmark) stats.waits += 1;
            // DAIF.I=1 desde la última lectura used.idx. Una IRQ pendiente
            // despierta WFI; no se puede consumir antes de dormir.
            cpu.nano_dsb();
            cpu.nano_wait_irq();
            cpu.nano_enable_irq();
            cpu.nano_mask_all();
        }
    }
    pub fn idle(b: *const Block) bool {
        return b.ready and b.used().idx == b.avail().idx;
    }
    /// Datos entre el disco y los sectores de la página desde `first`.
    pub fn transfer(b: *Block, out: bool, lba: u64, first: u32, sectors: u32) !void {
        try b.request(@intFromBool(out), lba, first, sectors);
        if (out) b.writes += 1 else b.reads += 1;
    }
    pub fn barrier(b: *Block) !void {
        if (b.read_only or !b.has_flush) return error.AccessDenied;
        try b.request(4, 0, 0, 0);
        b.flushes += 1;
    }
};
