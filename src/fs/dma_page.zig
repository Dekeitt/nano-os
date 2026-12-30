//! Reparto de los siete sectores de la página DMA de un disco, sin RAM adicional.
//!
//!     0..4  lectura por adelantado, o sectores contiguos que esperan a escribirse
//!     5     último sector de FAT        6  último sector de directorio
//!
//! Una lectura larga usa los siete y olvida las dos tablas. Las escrituras en espera
//! salen antes que cualquier FLUSH y antes de reutilizar su sitio: agruparlas no
//! cambia qué es duradero. El dispositivo aporta `transfer`, `slot`, `idle`,
//! `barrier`, `capacity` y `read_only`; tras un fallo suyo no se conserva nada.
const Sector = [512]u8;
pub const run_limit = 7;
const data_slots = 5;
const nowhere = ~@as(u64, 0);

pub const Table = enum(u8) { fat, directory };
pub const State = struct {
    held_lba: u64 = 0,
    held: u32 = 0,
    waiting_lba: u64 = 0,
    waiting: u32 = 0,
    tables: [2]u64 = .{ nowhere, nowhere },
};

pub fn Sectors(comptime Device: type) type {
    return struct {
        /// Olvida todo, también lo que no llegó a escribirse.
        pub fn forget(d: *Device) void {
            d.page = .{};
        }
        /// Sector válido hasta la siguiente petición. Si no está, lee hasta
        /// `sectors` contiguos desde él de una vez.
        pub fn view(d: *Device, lba: u64, sectors: u32) !*const Sector {
            const p = &d.page;
            if (lba < p.held_lba or lba - p.held_lba >= p.held) {
                if (sectors == 0 or sectors > run_limit) return error.OutOfRange;
                try drain(d);
                p.held = 0;
                if (sectors > data_slots) p.tables = .{ nowhere, nowhere };
                try move(d, false, lba, 0, sectors);
                p.held_lba = lba;
                p.held = sectors;
            }
            return d.slot(@intCast(lba - p.held_lba));
        }
        pub fn readSector(d: *Device, lba: u64, dest: *Sector) !void {
            d.page.held = 0; // siempre del disco
            dest.* = (try view(d, lba, 1)).*;
        }
        /// Anota un sector de datos. Los contiguos salen en una sola petición.
        pub fn stage(d: *Device, lba: u64, src: *const Sector) !void {
            const p = &d.page;
            if (p.waiting == data_slots or lba != p.waiting_lba + p.waiting) try drain(d);
            if (p.waiting == 0) {
                // Tras un plazo vencido la página puede seguir en manos del disco.
                if (!d.idle()) return error.BlockNotReady;
                p.held = 0;
                p.waiting_lba = lba;
            }
            d.slot(p.waiting).* = src.*;
            p.waiting += 1;
        }
        fn drain(d: *Device) !void {
            const p = &d.page;
            const count = p.waiting;
            if (count == 0) return;
            p.waiting = 0;
            try move(d, true, p.waiting_lba, 0, count);
        }
        pub fn writeSector(d: *Device, lba: u64, src: *const Sector) !void {
            try stage(d, lba, src);
            try drain(d);
        }
        pub fn flush(d: *Device) !void {
            try drain(d);
            errdefer forget(d);
            try d.barrier();
        }
        /// Sector de metadatos, editable. Quien lo cambie debe llamar a `store`.
        pub fn table(d: *Device, which: Table, lba: u64) !*Sector {
            const p = &d.page;
            const i = @intFromEnum(which);
            if (p.tables[i] != lba) {
                p.held = @min(p.held, data_slots);
                try move(d, false, lba, data_slots + i, 1);
                p.tables[i] = lba;
            }
            return d.slot(data_slots + i);
        }
        pub fn store(d: *Device, which: Table, lba: u64) !void {
            try move(d, true, lba, data_slots + @intFromEnum(which), 1);
        }
        fn move(d: *Device, write: bool, lba: u64, slot: u32, sectors: u32) !void {
            errdefer forget(d); // también una tabla editada que no llegó al disco
            if (lba >= d.capacity or sectors > d.capacity - lba) return error.OutOfRange;
            if (write and d.read_only) return error.AccessDenied;
            try d.transfer(write, lba, slot, sectors);
        }
    };
}
