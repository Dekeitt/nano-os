//! Backend disperso: no crear imagen de 4 MiB en la pila de pruebas.
const std = @import("std");
const fat = @import("fat16.zig");
const vfs = @import("fat_vfs.zig");
const t = std.testing;
const Sector = fat.Sector;
const dma_page = @import("dma_page.zig");
fn w16(b: []u8, off: usize, n: u16) void {
    std.mem.writeInt(u16,b[off..][0..2],n,.little);
}
fn w32(b: []u8, off: usize,n: u32) void {
    std.mem.writeInt(u32,b[off..][0..4],n,.little);
}
const Fake = struct {
    capacity: u64 = 8192,
    read_only: bool = false,
    boot: Sector = [_]u8{0} ** 512,
    first: Sector = [_]u8{0} ** 512,
    second: Sector = [_]u8{0} ** 512,
    first_next: Sector = [_]u8{0} ** 512,
    second_next: Sector = [_]u8{0} ** 512,
    root: Sector = [_]u8{0} ** 512,
    a: Sector = [_]u8{'a'} ** 512,
    b: Sector = [_]u8{'b'} ** 512,
    note: Sector = [_]u8{0xa5} ** 512,
    ro: Sector = [_]u8{'R'} ** 512,
    reads: usize = 0,
    fail_flush: bool = false,
    writes: usize = 0,
    flushes: usize = 0,
    dma: [run_limit]Sector = undefined,
    page: dma_page.State = .{},
    const Page = dma_page.Sectors(Fake);
    pub const run_limit = dma_page.run_limit;
    pub const forget = Page.forget;
    pub const view = Page.view;
    pub const readSector = Page.readSector;
    pub const writeSector = Page.writeSector;
    pub const stage = Page.stage;
    pub const flush = Page.flush;
    pub const table = Page.table;
    pub const store = Page.store;
    fn chain(s: *Fake, c:u16, next:u16) void {
        const offset = @as(usize,c % 256)*2;
        w16(if (c<256) &s.first else &s.first_next,offset,next);
        w16(if (c<256) &s.second else &s.second_next,offset,next);
    }
    fn entry(s:*Fake, index:usize, name:*const [11]u8, attr:u8,c:u16,size:u32) void {
        const d=s.root[index*32..][0..32];
        @memcpy(d[0..11],name);
        d[11]=attr;
        w16(d,26,c);
        w32(d,28,size);
    }
    fn init(s:*Fake) void {
        s.boot[0]=0xeb;
        s.boot[2]=0x90;
        w16(&s.boot,11,512);
        s.boot[13]=1;
        w16(&s.boot,14,1);
        s.boot[16]=2;
        w16(&s.boot,17,64);
        w16(&s.boot,19,8192);
        s.boot[21]=0xf8;
        w16(&s.boot,22,32);
        s.boot[38]=0x29;
        s.boot[510]=0x55;
        s.boot[511]=0xaa;
        s.chain(0,0xfff8);
        s.chain(1,0xffff);
        s.chain(2,9);
        s.chain(9,0xffff);
        s.chain(7,0xffff);
        s.chain(5,0xffff);
        s.entry(0,"WELCOME TXT",0x20,2,700);
        s.entry(1,"NOTE    TXT",0x20,7,16);
        s.entry(2,"RO      TXT",1,5,8);
        s.entry(3,"EMPTY   TXT",0x20,0,0);
        @memcpy(s.note[0..16],"ORIGINAL NOTE   ");
    }
    fn sector(s:*const Fake,lba:u64) Sector {
        return switch(lba) {
            0=>s.boot,
            1=>s.first,
            2=>s.first_next,
            33=>s.second,
            34=>s.second_next,
            65=>s.root,
            69=>s.a,
            76=>s.b,
            74=>s.note,
            72=>s.ro,
            else=>@splat(0),
        };
    }
    pub fn slot(s:*Fake,i:usize) *Sector {
        return &s.dma[i];
    }
    pub fn idle(_:*const Fake) bool {
        return true;
    }
    pub fn transfer(s:*Fake,out:bool,lba:u64,first:u32,sectors:u32) !void {
        if (!out) {
            s.reads+=1;
            for (s.dma[first..][0..sectors],0..) |*dest,i| dest.*=s.sector(lba+i);
            return;
        }
        if (lba!=74 or sectors!=1) return error.AccessDenied;
        s.note=s.dma[first];
        s.writes+=1;
    }
    pub fn barrier(s:*Fake) !void {
        s.flushes+=1;
        if (s.fail_flush) return error.FlushFailed;
    }
};
test "BPB FAT16 y cadena fragmentada, lectura cruzando clusters y EOF" {
    var fake=Fake{};
    fake.init();
    var store=vfs.Store(Fake){.device=&fake};
    try store.mount();
    try t.expectEqual(@as(u32,8123),store.vol.geometry.clusters);
    try t.expectEqual(@as(usize,4),store.vol.count);
    try t.expectEqualStrings("welcome.txt",store.nameAt(0).?);
    try t.expect(store.nameAt(4)==null);
    var table:vfs.Table=.{};
    const fd=try store.open(&table,"/WELCOME.TXT",1);
    try t.expectEqual(@as(usize,256),(try store.peekRead(&table,fd,256)).len);
    store.commitRead(&table,fd,256);
    store.commitRead(&table,fd,200);
    const peek=try store.peekRead(&table,fd,256);
    try t.expectEqual(@as(usize,244),peek.len);
    try t.expectEqualSlices(u8,&([_]u8{'a'} ** 56),peek[0..56]);
    try t.expectEqualSlices(u8,&([_]u8{'b'} ** 188),peek[56..]);
    try t.expectEqual(@as(usize,244),(try store.peekRead(&table,fd,256)).len);
    store.commitRead(&table,fd,244);
    try t.expectEqual(@as(usize,0),(try store.peekRead(&table,fd,1)).len);
    try store.close(&table,fd);
    const empty=try store.open(&table,"/empty.txt",1);
    try t.expectEqual(@as(usize,0),(try store.peekRead(&table,empty,1)).len);
    try t.expectEqual(@as(usize,1),store.closeAll(&table));
}
test "escritura acotada, RMW y flush, permisos y reap" {
    var fake=Fake{};
    fake.init();
    var store=vfs.Store(Fake){.device=&fake};
    try store.mount();
    var table:vfs.Table=.{};
    try t.expectError(error.AccessDenied,store.open(&table,"/ro.txt",2));
    try t.expectError(error.AccessDenied,store.open(&table,"/welcome.txt",2));
    try t.expectError(error.AccessDenied,store.open(&table,"/note.txt",15)); // leer y reemplazar a la vez
    try t.expectError(error.AccessDenied,store.open(&table,"/ro.txt",14));
    const fd=try store.open(&table,"/note.txt",3);
    const before=fake.note;
    try t.expectError(error.NoSpace,store.write(&table,fd,"TOO LONG 123456789"));
    try t.expectEqualSlices(u8,&before,&fake.note);
    try t.expectEqual(@as(usize,3),try store.write(&table,fd,"NEW"));
    try t.expectEqualSlices(u8,"NEW",fake.note[0..3]);
    try t.expectEqualSlices(u8,before[3..],fake.note[3..]);
    try t.expectEqual(@as(usize,1),fake.writes);
    try t.expectEqual(@as(usize,1),fake.flushes);
    try t.expectEqual(@as(usize,1),store.closeAll(&table));
    fake.read_only=true;
    try t.expectError(error.AccessDenied,store.open(&table,"/note.txt",2));
    try t.expectError(error.BadFd,store.peekRead(&table,fd,1));
}
test "rechazo de geometría, firma, capacidad y FAT12" {
    var fake=Fake{};
    fake.init();
    _=try fat.Geometry.parse(&fake.boot,8192);
    try t.expectError(error.VolumeBounds,fat.Geometry.parse(&fake.boot,8191));
    fake.boot[510]=0;
    try t.expectError(error.UnsupportedBpb,fat.Geometry.parse(&fake.boot,8192));
    fake.boot[510]=0x55;
    w16(&fake.boot,19,4096);
    try t.expectError(error.NotFat16,fat.Geometry.parse(&fake.boot,8192));
}
test "espejos, ciclos, clúster cruzado y entradas no soportadas" {
    var fake=Fake{};
    fake.init();
    var volume:fat.Volume=.{};
    w16(&fake.second,4,0xffff);
    try t.expectError(error.FatMirror,volume.mount(&fake));
    try t.expectEqual(@as(usize,0),volume.count);
    fake.chain(2,2);
    try t.expectError(error.InvalidChain,volume.mount(&fake));
    fake.chain(2,9);
    w16(&fake.root,32+26,9);
    try t.expectError(error.InvalidChain,volume.mount(&fake));
    w16(&fake.root,32+26,7);
    fake.root[32+11]=0x10;
    try t.expectError(error.UnsupportedEntry,volume.mount(&fake));
    try t.expectEqual(@as(usize,0),fake.writes);
}
test "duplicados, cadena demasiado larga, archivo vacío inválido" {
    var fake=Fake{};
    fake.init();
    var volume:fat.Volume=.{};
    @memcpy(fake.root[32..43],"WELCOME TXT");
    try t.expectError(error.DuplicateName,volume.mount(&fake));
    @memcpy(fake.root[32..43],"NOTE    TXT");
    fake.chain(7,5);
    try t.expectError(error.InvalidChain,volume.mount(&fake));
    fake.chain(7,0xffff);
    w16(&fake.root,3*32+26,8);
    try t.expectError(error.EmptyCluster,volume.mount(&fake));
}

test "A/B: mismos bytes, menos lecturas FAT y de archivo" {
    var fake=Fake{};
    fake.init();
    var uncached=vfs.StoreConfigured(Fake,false){.device=&fake};
    try uncached.mount();
    try t.expectEqual(@as(usize,14),fake.reads);
    var table:vfs.Table=.{};
    const fd=try uncached.open(&table,"/welcome.txt",1);
    var expected:[700]u8=undefined;
    var pos:usize=0;
    while(true) {
        const bytes=try uncached.peekRead(&table,fd,173);
        if(bytes.len==0) break;
        @memcpy(expected[pos..][0..bytes.len],bytes);
        uncached.commitRead(&table,fd,bytes.len);
        pos+=bytes.len;
    }
    try t.expectEqual(@as(usize,700),pos);
    try t.expectEqual(@as(usize,20),fake.reads);
    try uncached.close(&table,fd);
    fake.reads=0;
    var cached=vfs.Store(Fake){.device=&fake};
    try cached.mount();
    try t.expectEqual(@as(usize,4),fake.reads);
    const cached_fd=try cached.open(&table,"/welcome.txt",1);
    pos=0;
    while(true) {
        const bytes=try cached.peekRead(&table,cached_fd,173);
        if(bytes.len==0) break;
        try t.expectEqualSlices(u8,expected[pos..][0..bytes.len],bytes);
        cached.commitRead(&table,cached_fd,bytes.len);
        pos+=bytes.len;
    }
    try t.expectEqual(@as(usize,700),pos);
    try t.expectEqual(@as(usize,6),fake.reads);
}
test "ventana FAT cambia de sector y verifica espejo tras remontar" {
    var fake=Fake{};
    fake.init();
    fake.chain(2,257);
    fake.chain(257,0xffff);
    var volume:fat.Volume=.{};
    try volume.mount(&fake);
    try t.expectEqual(@as(u16,257),volume.files[0].extents.items[1].start);
    try t.expectEqual(@as(usize,8),fake.reads);
    w16(&fake.second_next,2,0);
    try t.expectError(error.FatMirror,volume.mount(&fake));
    try t.expectEqual(@as(usize,0),volume.count);
}
test "cache de dato se invalida al escribir incluso si FLUSH falla" {
    var fake=Fake{};
    fake.init();
    var cached=vfs.Store(Fake){.device=&fake};
    try cached.mount();
    var table:vfs.Table=.{};
    const fd=try cached.open(&table,"/note.txt",3);
    try t.expectEqualStrings("ORIGINAL",try cached.peekRead(&table,fd,8));
    try t.expectEqual(@as(usize,5),fake.reads);
    try t.expectEqualStrings("ORIG",try cached.peekRead(&table,fd,4));
    try t.expectEqual(@as(usize,5),fake.reads);
    fake.fail_flush=true;
    try t.expectError(error.FlushFailed,cached.write(&table,fd,"NEW"));
    try t.expectEqual(@as(usize,6),fake.reads);
    try t.expectEqualStrings("NEW",try cached.peekRead(&table,fd,3));
    try t.expectEqual(@as(usize,7),fake.reads);
    try cached.close(&table,fd);
    try cached.mount();
    const next=try cached.open(&table,"/note.txt",1);
    try t.expectEqualStrings("NEW",try cached.peekRead(&table,next,3));
    try t.expectEqual(@as(usize,12),fake.reads);
}
