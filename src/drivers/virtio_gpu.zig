//! VirtIO 1.2 MMIO moderno, GPU 2D en QEMU virt-8.2.
//! Una cola split, dos descriptores, una petición en vuelo, DMA identidad.
//! No IOMMU/PCI/3D/cursor. Coherencia de QEMU TCG.
const options = @import("boot_options");
const timer = @import("generic_timer.zig");
const irq = @import("virtio_irq.zig").gpu;
const uart = @import("pl011.zig");
const cpu = @import("../arch/aarch64/cpu.zig");
const raster = @import("../graphics/raster.zig");
const std = @import("std");

const first_slot: usize = 0x0a00_0000;
const slot_size = 0x200;
const slot_count = 32;
const magic = 0x74726976;
const gpu_id = 16;
const queue_size = 2;
const request_offset = 64;
const response_offset = 256;
const response_capacity = 512;
/// Memoria que comparte con el dispositivo, alineada a 16 y dentro de una página.
pub const dma_bytes = response_offset + response_capacity;
const poll_budget = 20_000_000;
const WaitStats = struct { probes: u64 = 0, waits: u64 = 0 };

const Desc = extern struct { addr: u64, len: u32, flags: u16, next: u16 };
const Avail = extern struct { flags: u16, idx: u16, ring: [queue_size]u16 };
const UsedEntry = extern struct { id: u32, len: u32 };
const Used = extern struct { flags: u16, idx: u16, ring: [queue_size]UsedEntry };
const Header = extern struct {
    kind: u32,
    flags: u32,
    fence: u64,
    context: u32 = 0,
    padding: u32 = 0,
};
const Rect = extern struct { x: u32, y: u32, width: u32, height: u32 };
const Create = extern struct { h: Header, resource: u32, format: u32, width: u32, height: u32 };
const Attach = extern struct { h: Header, resource: u32, entries: u32, addr: u64, length: u32, padding: u32 = 0 };
const Scanout = extern struct { h: Header, r: Rect, scanout: u32 = 0, resource: u32 };
const Transfer = extern struct { h: Header, r: Rect, offset: u64, resource: u32, padding: u32 = 0 };
const Flush = extern struct { h: Header, r: Rect, resource: u32, padding: u32 = 0 };
const Resource = extern struct { h: Header, resource: u32, padding: u32 = 0 };

comptime {
    if (@sizeOf(Desc) != 16 or @sizeOf(Avail) != 8 or @sizeOf(Used) != 20 or
        @sizeOf(Header) != 24 or @sizeOf(Create) != 40 or @sizeOf(Attach) != 48 or
        @sizeOf(Scanout) != 48 or @sizeOf(Transfer) != 56 or @sizeOf(Flush) != 48 or
        @sizeOf(Resource) != 32) @compileError("layout VirtIO incompatible");
}
fn reg(base: usize, offset: usize) *volatile u32 {
    return @ptrFromInt(base + offset);
}
pub fn find() !usize {
    var found: ?usize = null;
    for (0..slot_count) |i| {
        const base = first_slot + i * slot_size;
        if (reg(base, 0x00).* != magic or reg(base, 0x08).* != gpu_id) continue;
        if (found != null) return error.MultipleGpu;
        if (reg(base, 0x04).* != 2) return error.LegacyVirtio;
        found = base;
    }
    return found orelse error.NoGpu;
}

pub const Gpu = struct {
    base: usize,
    dma: u64,
    commands: u64 = 0,
    width: u32 = 0,
    height: u32 = 0,
    /// Filas completas que caben en la memoria del invitado.
    rows: u32 = 0,
    ready: bool = false,
    const resource = 1;

    fn read(self: *const Gpu, offset: usize) u32 {
        return reg(self.base, offset).*;
    }
    fn write(self: *const Gpu, offset: usize, value: u32) void {
        reg(self.base, offset).* = value;
    }
    fn address(self: *const Gpu, offset: usize, value: u64) void {
        self.write(offset, @truncate(value));
        self.write(offset + 4, @truncate(value >> 32));
    }
    fn desc(self: *const Gpu) *volatile [queue_size]Desc {
        return @ptrFromInt(self.dma);
    }
    fn avail(self: *const Gpu) *volatile Avail {
        return @ptrFromInt(self.dma + 32);
    }
    fn used(self: *const Gpu) *volatile Used {
        return @ptrFromInt(self.dma + 40);
    }
    pub fn reset(self: *Gpu) !void {
        if (options.gpu_irq) irq.stop(self.base);
        self.ready = false;
        self.write(0x70, 0);
        cpu.nano_dsb();
        for (0..poll_budget) |_| {
            if (self.read(0x70) == 0) {
                self.ready = false;
                return;
            }
        }
        // El llamador NO debe devolver DMA al PMM si reset no confirma.
        return error.GpuResetTimeout;
    }

    pub fn configure(self: *Gpu) !void {
        try self.reset();
        self.write(0x70, 1);
        self.write(0x70, 3);
        self.write(0x14, 1); // DEVICE_FEATURES_SEL, bits 32..63
        if (self.read(0x10) & 1 == 0) return error.NoVirtioVersion1;
        self.write(0x24, 0);
        self.write(0x20, 0); // no features opcionales (incluido IOMMU)
        self.write(0x24, 1);
        self.write(0x20, 1); // VIRTIO_F_VERSION_1
        self.write(0x70, 11); // FEATURES_OK
        if (self.read(0x70) & 8 == 0) return error.GpuFeatureRejected;
        self.write(0x30, 0);
        if (self.read(0x34) < queue_size or self.read(0x44) != 0) return error.GpuQueueUnavailable;
        const memory: *[dma_bytes]u8 = @ptrFromInt(self.dma);
        @memset(memory, 0);
        self.avail().flags = if (options.gpu_irq) 0 else 1; // NO_INTERRUPT solo sondeo
        self.write(0x38, queue_size);
        self.address(0x80, self.dma);
        self.address(0x90, self.dma + 32);
        self.address(0xa0, self.dma + 40);
        cpu.nano_dsb();
        self.write(0x44, 1);
        self.write(0x70, 15); // DRIVER_OK
        if (self.read(0x70) & 15 != 15 or self.read(0x70) & 0xc0 != 0) return error.GpuNotReady;
        if (options.gpu_irq) try irq.start(self.base);
        if (options.gpu_wait_benchmark) uart.write(if (options.gpu_irq) "GPU WAIT backend=irq\n" else "GPU WAIT backend=poll\n");
        self.ready = true;
        const num_scanouts = self.read(0x108);
        if (num_scanouts == 0 or num_scanouts > 16) return error.NoScanout;
        try self.submit(self.header(0x100), 0x1101, 408);
        const first_enabled: *volatile const u32 = @ptrFromInt(self.dma + response_offset + 40);
        if (first_enabled.* != 1) return error.ScanoutDisabled;
    }

    fn header(self: *const Gpu, kind: u32) Header {
        return .{ .kind = kind, .flags = 1, .fence = self.commands + 1 };
    }
    /// Solo la copia depende del tipo de orden; el envío es código común.
    inline fn submit(self: *Gpu, request: anytype, expected: u32, minimum: u32) !void {
        const length = @sizeOf(@TypeOf(request));
        comptime {
            if (length > response_offset - request_offset) @compileError("request demasiado grande");
        }
        try self.available();
        // Por tipo, no por bytes: la página DMA está alineada y se copia por palabras.
        const buf: *@TypeOf(request) = @ptrFromInt(self.dma + request_offset);
        buf.* = request;
        try self.exchange(length, expected, minimum);
    }
    /// Sin una orden en vuelo: solo entonces se puede escribir en la página DMA.
    noinline fn available(self: *Gpu) !void {
        if (!self.ready or self.read(0x70) & 0xc0 != 0) return error.GpuNotReady;
        if (options.gpu_irq) {
            if (!cpu.irqsMasked() or cpu.nano_read_current_el() != 1) return error.GpuIrqContext;
            if (irq.configChanged()) { self.ready = false; return error.GpuConfigChanged; }
        }
        if (self.used().idx != self.avail().idx) { self.ready = false; return error.GpuOutstanding; }
    }
    noinline fn exchange(self: *Gpu, length: u32, expected: u32, minimum: u32) !void {
        const avail_ring = self.avail();
        const used_ring = self.used();
        const old = avail_ring.idx;
        const response: *[response_capacity]u8 = @ptrFromInt(self.dma + response_offset);
        @memset(response, 0);
        self.desc().*[0] = .{ .addr = self.dma + request_offset, .len = length, .flags = 1, .next = 1 };
        self.desc().*[1] = .{ .addr = self.dma + response_offset, .len = response_capacity, .flags = 2, .next = 0 };
        avail_ring.ring[old % queue_size] = 0;
        cpu.nano_dsb();
        const next = old +% 1;
        avail_ring.idx = next;
        cpu.nano_dsb();
        const h: *volatile const Header = @ptrFromInt(self.dma + request_offset);
        const start = if (options.apps_disk) cpu.nano_timer_counter() else 0;
        const irq_before = if (options.gpu_irq and options.gpu_wait_benchmark) irq.count() else 0;
        const omit_notify = options.gpu_timeout_probe and h.kind == 0x105;
        if (omit_notify) {
            // Una IRQ software con InterruptStatus=0 nunca equivale a fin DMA.
            irq.probeEmpty();
        } else self.write(0x50, 0);
        // Después de publicar, no volver a enviar ni tocar DMA antes de reset.
        errdefer self.ready = false;
        var stats: WaitStats = .{};
        if (options.gpu_irq) {
            try self.waitIrq(old,start,cpu.nano_timer_frequency()*3,&stats);
        } else if (options.apps_disk) {
            // Igual plazo físico, comprobarlo cada 256 lecturas; no depender
            // de la potencia de ejecución del invitado.
            const limit = cpu.nano_timer_frequency()*3;
            var probe: u8 = 0;
            while (used_ring.idx == old) : (probe +%= 1) {
                if (options.gpu_wait_benchmark) stats.probes += 1;
                if (probe == 0 and cpu.nano_timer_counter() -% start >= limit) return error.GpuTimeout;
            }
            if (options.gpu_wait_benchmark) stats.probes += 1;
        } else {
            for (0..poll_budget) |_| {
                if (used_ring.idx != old) break;
            } else return error.GpuTimeout;
        }
        cpu.nano_dsb();
        if (used_ring.idx != next) return error.GpuUsedIndex;
        const entry = used_ring.ring[old % queue_size];
        if (entry.id != 0 or entry.len < minimum or entry.len > response_capacity) return error.GpuUsedEntry;
        const reply: *volatile const Header = @ptrFromInt(self.dma + response_offset);
        if (reply.kind != expected or reply.flags & 1 == 0 or reply.fence != self.commands + 1)
            return error.GpuReply;
        if (options.gpu_irq) {
            cpu.nano_enable_irq();
            cpu.nano_mask_all();
            if (irq.configChanged() or self.read(0x70) & 0xc0 != 0) return error.GpuConfigChanged;
        } else {
            const status_irq = self.read(0x60) & 3;
            if (status_irq != 0) self.write(0x64, status_irq);
            if (options.apps_disk and (status_irq & 2 != 0 or self.read(0x70) & 0xc0 != 0)) return error.GpuConfigChanged;
        }
        self.commands += 1;
        if (options.gpu_wait_benchmark) {
            const elapsed = cpu.nano_timer_counter() -% start;
            uart.write("GPU CMD seq="); uart.writeDecimal(self.commands);
            uart.write(" kind="); uart.writeDecimal(h.kind);
            uart.write(" fence="); uart.writeDecimal(h.fence);
            uart.write(" probes="); uart.writeDecimal(stats.probes);
            uart.write(" waits="); uart.writeDecimal(stats.waits);
            uart.write(" irq="); uart.writeDecimal(if (options.gpu_irq) irq.count()-irq_before else 0);
            uart.write(" ticks="); uart.writeDecimal(elapsed); uart.write("\n");
        }
    }

    fn waitIrq(self: *Gpu, old: u16, start: u64, limit: u64, stats: *WaitStats) !void {
        var armed = false;
        defer if (armed) timer.finishIoDeadline();
        while (true) {
            if (options.gpu_wait_benchmark) stats.probes += 1;
            if (self.used().idx != old) return;
            if (irq.configChanged() or self.read(0x70) & 0xc0 != 0) return error.GpuConfigChanged;
            const elapsed = cpu.nano_timer_counter() -% start;
            if (timer.ioExpired() or elapsed >= limit) {
                if (options.gpu_timeout_probe) {
                    if (!armed or !timer.ioExpired()) return error.GpuTimeoutIrqMissing;
                    uart.write("GPU DEADLINE elapsed="); uart.writeDecimal(elapsed);
                    uart.write(" limit="); uart.writeDecimal(limit);
                    uart.write(" irq=1 ctl="); uart.writeDecimal(cpu.nano_timer_control() & 1); uart.write("\n");
                }
                return error.GpuTimeout;
            }
            if (!armed) { timer.armIoDeadline(start +% limit); armed = true; }
            if (options.gpu_wait_benchmark) stats.waits += 1;
            cpu.nano_dsb();
            cpu.nano_wait_irq();
            cpu.nano_enable_irq();
            cpu.nano_mask_all();
        }
    }

    /// `backing` puede tener menos filas que el recurso: transfer() dice cuáles hay.
    pub fn create(self: *Gpu, width: u32, height: u32, backing: u64, rows: u32) !void {
        if (width == 0 or height == 0 or width > raster.max_side or height > raster.max_side or
            rows == 0 or rows > height or backing % 4096 != 0)
            return error.GpuGeometry;
        self.width = width;
        self.height = height;
        self.rows = rows;
        try self.submit(Create{ .h = self.header(0x101), .resource = resource, .format = 2, .width = width, .height = height }, 0x1100, 24);
        try self.submit(Attach{ .h = self.header(0x106), .resource = resource, .entries = 1, .addr = backing, .length = width * rows * 4 }, 0x1100, 24);
        try self.submit(Scanout{ .h = self.header(0x103), .r = .{ .x = 0, .y = 0, .width = width, .height = height }, .resource = resource }, 0x1100, 24);
    }
    fn checkedRect(self: *const Gpu, r: raster.Region) !Rect {
        if (r.w == 0 or r.h == 0 or r.x >= self.width or r.y >= self.height or
            r.w > self.width - r.x or r.h > self.height - r.y) return error.GpuDirtyBounds;
        return .{ .x = r.x, .y = r.y, .width = r.w, .height = r.h };
    }
    /// Copia `r` al dispositivo; la memoria del invitado empieza en la fila `top`.
    pub fn transfer(self: *Gpu, r: raster.Region, top: u32) !void {
        const rectangle = try self.checkedRect(r);
        // Ni la especificación ni QEMU avisan si se lee fuera de la memoria adjunta.
        if (r.y < top or r.y - top + r.h > self.rows) return error.GpuBackingBounds;
        const offset = (@as(u64, r.y - top) * self.width + r.x) * 4;
        try self.submit(Transfer{ .h = self.header(0x105), .r = rectangle, .offset = offset, .resource = resource }, 0x1100, 24);
    }
    pub fn flush(self: *Gpu, r: raster.Region) !void {
        const rectangle = try self.checkedRect(r);
        try self.submit(Flush{ .h = self.header(0x104), .r = rectangle, .resource = resource }, 0x1100, 24);
    }
    pub fn present(self: *Gpu, r: raster.Region) !void {
        try self.transfer(r, 0);
        try self.flush(r);
    }
    pub fn close(self: *Gpu) !void {
        try self.submit(Scanout{ .h = self.header(0x103), .r = .{ .x = 0, .y = 0, .width = 0, .height = 0 }, .resource = 0 }, 0x1100, 24);
        try self.submit(Resource{ .h = self.header(0x107), .resource = resource }, 0x1100, 24);
        try self.submit(Resource{ .h = self.header(0x102), .resource = resource }, 0x1100, 24);
        try self.reset();
        if (options.gpu_irq and options.gpu_wait_benchmark) irq.report();
    }
};
