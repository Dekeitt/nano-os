"""Instrument only a disposable git-archive copy."""
import argparse
from pathlib import Path

# Meaning of the IPC samples, printed by the guest itself. Raise it whenever what
# is timed changes: reports of different revisions are never compared.
#   1 (not printed): the last 64 B sample also timed the exit of the peer.
#   2: the peer blocks in receive after every sample.
IPC_REVISION=2

def patch(root,path,anchor,replacement):
    p=root/path
    old=p.read_text()
    if old.count(anchor)!=1:
        raise ValueError(f"{path}: expected exactly one anchor")
    p.write_text(old.replace(anchor,replacement))

def instrument(root):
    patch(root,"build.zig",'    b.installArtifact(kernel);','''    b.installArtifact(kernel);
    const probe_install = b.addInstallArtifact(probe_kernel, .{});
    b.step("probe-image", "Install instrumented probe ELF").dependOn(&probe_install.step);''')
    path="src/arch/aarch64/vectors.S"
    anchor=r'    mov x0, #\number'
    patch(root,path,anchor,r'''    .if \number == 5
    isb
    mrs x0, cntpct_el0
    adrp x1, nb_switch_start
    add x1, x1, :lo12:nb_switch_start
    str x0, [x1]
    .endif
'''+anchor)
    anchor='    mov sp, x0\n\n.global nano_restore_exception_frame'
    patch(root,path,anchor,'''    mov x1, sp
    cmp x0, x1
    cset x1, ne
    ldr x2, [sp, #248]
    cmp x2, #5
    csel x1, x1, xzr, eq
    adrp x2, nb_switch_pending
    add x2, x2, :lo12:nb_switch_pending
    str x1, [x2]
'''+anchor)
    anchor='    ldp x2, x3, [sp, #16]'
    patch(root,path,anchor,'''    adrp x0, nb_switch_pending
    add x0, x0, :lo12:nb_switch_pending
    ldr x1, [x0]
    cbz x1, 90f
    isb
    mrs x1, cntpct_el0
    str xzr, [x0]
    adrp x0, nb_switch_start
    add x0, x0, :lo12:nb_switch_start
    ldr x0, [x0]
    sub x1, x1, x0
    adrp x0, nb_switch_count
    add x0, x0, :lo12:nb_switch_count
    ldr x2, [x0]
    cmp x2, #64
    b.hs 90f
    adrp x3, nb_switch_samples
    add x3, x3, :lo12:nb_switch_samples
    str x1, [x3, x2, lsl #3]
    add x2, x2, #1
    str x2, [x0]
90:
'''+anchor)
    with (root/path).open("a") as f:
        f.write('''
.section .bss.nb_switch,"aw",%nobits
.balign 8
nb_switch_start: .skip 8
nb_switch_pending: .skip 8
.global nb_switch_count
nb_switch_count: .skip 8
.global nb_switch_samples
nb_switch_samples: .skip 512
''')
    path="src/scheduler/probe.zig"
    patch(root,path,'    return scheduler.switches() >= 6;','    return scheduler.switches() >= 30;')
    patch(root,path,'var workers =','''extern var nb_switch_count: u64;
extern var nb_switch_samples: [64]u64;

var workers =''')
    anchor='    uart.write("SCHED: switches=");'
    patch(root,path,anchor,r'''    if (nb_switch_count != switches or switches > 64) return error.BenchSwitchCount;
    uart.write("NB SWITCH FREQ ");
    uart.writeDecimal(cpu.nano_timer_frequency());
    uart.write("\n");
    for (nb_switch_samples[0..@intCast(nb_switch_count)], 0..) |ticks, index| {
        if (ticks == 0) return error.BenchSwitchTicks;
        uart.write("NB SWITCH ");
        uart.writeDecimal(index);
        uart.write(" ");
        uart.writeDecimal(ticks);
        uart.write("\n");
    }
'''+anchor)
    anchor="    msr cpacr_el1, x1"
    patch(root,"src/arch/aarch64/boot.S",anchor,anchor+"\n    mrs x1, cntkctl_el1\n    orr x1, x1, #1\n    msr cntkctl_el1, x1")
    path="apps/ipc/main.zig"
    anchor='export fn _start(id: u64, mode: u64)'
    patch(root,path,anchor,r'''fn nbCounter() u64 {
    return asm volatile ("isb; mrs %[v], cntpct_el0" : [v] "=r" (-> u64) :: .{ .memory = true });
}
fn nbNumber(value: u64) void {
    var buf: [24]u8 = undefined;
    var n = value;
    var i: usize = buf.len;
    while (true) {
        i -= 1;
        buf[i] = '0' + @as(u8, @intCast(n % 10));
        n /= 10;
        if (n == 0) break;
    }
    output(buf[i..]);
}
/// Not measured. Without it the peer answers the last sample and, instead of
/// blocking in receive like in every other one, runs the rest of its program,
/// its serial output and its exit inside that round trip.
fn nbFarewell(id: u64) void {
    var byte = [1]u8{0};
    if (id == 1) require(send(2, &byte) == 1, 115) else require(receive(&byte, true) == 1, 116);
}
fn nbPing(id: u64) void {
    const freq = asm volatile ("mrs %[v], cntfrq_el0" : [v] "=r" (-> u64));
    if (id == 1) {
        output("NB IPC FREQ "); nbNumber(freq); output("\nNB IPC REV @REV@\n");
    }
    var buf: [64]u8 = undefined;
    var expected: [64]u8 = undefined;
    for ([_]usize{8,64}) |size| {
        for (0..11) |batch| {
            const start = nbCounter();
            for (0..4) |round| {
                for (expected[0..size], 0..) |*b, j| b.* = @intCast(batch * 4 + round + j);
                if (id == 1) {
                    require(send(2, expected[0..size]) == @as(i64, @intCast(size)), 101);
                    require(receive(buf[0..size], true) == @as(i64, @intCast(size)), 102);
                    require(std.mem.eql(u8, buf[0..size], expected[0..size]), 103);
                } else {
                    require(receive(buf[0..size], true) == @as(i64, @intCast(size)), 104);
                    require(std.mem.eql(u8, buf[0..size], expected[0..size]), 105);
                    require(send(1, buf[0..size]) == @as(i64, @intCast(size)), 106);
                }
            }
            const elapsed = nbCounter() - start;
            if (id == 1) {
                output("NB IPC "); nbNumber(size); output(" "); nbNumber(batch); output(" ");
                nbNumber(elapsed); output(" 4\n");
            }
        }
    }
    nbFarewell(id);
}
'''.replace('@REV@',str(IPC_REVISION))+anchor)
    patch(root,path,'        if (mode == 0) expect(&buffer, "done", 52);','''        if (mode == 0) {
            expect(&buffer, "done", 52);
            nbPing(id);
        }''')
    patch(root,path,'    require(send(1, "done") == 4, 71);','''    require(send(1, "done") == 4, 71);
    nbPing(id);''')
    patch(root,"src/ipc/runtime.zig","switches >= 256","switches >= 1024")

if __name__=="__main__":
    p=argparse.ArgumentParser()
    p.add_argument("archive",type=Path)
    instrument(p.parse_args().archive)
