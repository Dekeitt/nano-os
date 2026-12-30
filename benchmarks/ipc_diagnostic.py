"""Instrumented, same-runner controlled A/B for IPC receive validation.
No production sources are changed by this experiment."""
import argparse
from pathlib import Path
import json
import os
import platform
import re
import statistics
import subprocess
from instrument_kernel import instrument,patch
from kernel_campaign import run_boot,IPC_MARKER
from ipc_smoke import validate as validate_ipc
from nanobench import distribution

# The copyToUser helper validates the ENTIRE requested destination before
# writing. The empty-queue branch must still validate before blocking/EAGAIN.
OLD="""    slots[id].p.window.validateToUser(address, @intCast(cap)) catch return -14;
    if (bytes) |msg| {
        slots[id].p.window.copyToUser(address, msg, @intCast(cap)) catch return -14;
        boxes.consume(id);
        return @intCast(msg.len);
    }
    if (flags == 0) return -11;"""
NEW="""    if (bytes) |msg| {
        slots[id].p.window.copyToUser(address, msg, @intCast(cap)) catch return -14;
        boxes.consume(id);
        return @intCast(msg.len);
    }
    slots[id].p.window.validateToUser(address, @intCast(cap)) catch return -14;
    if (flags == 0) return -11;"""

SEND_OLD = "    boxes.canSend(id, dest, len) catch |err| return code(err);\n    var buffer: [mailbox.max_message]u8 align(16) = undefined;\n    const bytes = buffer[0..@intCast(len)];\n    slots[id].p.window.copyFromUser(frame.gpr[1], bytes) catch return -14;\n    boxes.send(id, dest, bytes) catch unreachable;"
SEND_NEW = "    boxes.sendFromUser(id, dest, len, &slots[id].p.window, frame.gpr[1]) catch |err| {\n        if (err == error.Fault) return -14;\n        return code(@errorCast(err));\n    };"
DIRECT = "\n    // EL1 only: caller has masked IRQs and exclusive access to both queues.\n    // The slot remains invisible to peek until the validated copy completes.\n    pub fn sendFromUser(self: *Mailboxes, sender: usize, destination: u64, len: u64, window: anytype, address: u64) (Error || error{Fault})!void {\n        try self.canSend(sender, destination, len);\n        const queue = &self.inbox[@intCast(destination - 1)];\n        const message = &queue.messages[(queue.head + queue.count) % capacity];\n        const n: usize = @intCast(len);\n        window.copyFromUser(address, message.data[0..n]) catch {\n            message.* = .{};\n            return error.Fault;\n        };\n        message.len = n;\n        queue.count += 1;\n    }\n"
DIRECT_TEST = "\ntest \"direct send: failed partial copy does not publish or damage queued data\" {\n    const t = std.testing;\n    const Mock = struct {\n        fn copyFromUser(_: *@This(), address: u64, dest: []u8) !void {\n            @memset(dest, 0x41);\n            if (address != 1) return error.BadAddress;\n        }\n    };\n    var window: Mock = .{};\n    var boxes: Mailboxes = .{};\n    try boxes.send(0, 2, \"first\");\n    try t.expectError(error.Fault, boxes.sendFromUser(0, 2, 8, &window, 0));\n    try t.expectEqual(@as(usize, 1), boxes.inbox[1].count);\n    try t.expectEqual(@as(usize, 0), boxes.inbox[1].messages[1].len);\n    try t.expectEqualSlices(u8, &([_]u8{0} ** max_message), &boxes.inbox[1].messages[1].data);\n    try t.expectEqualStrings(\"first\", (try boxes.peek(1, max_message)).?);\n    try boxes.sendFromUser(0, 2, max_message, &window, 1);\n    try t.expectError(error.Full, boxes.sendFromUser(0, 2, 1, &window, 1));\n    boxes.consume(1);\n    try t.expectEqualSlices(u8, &([_]u8{0x41} ** max_message), (try boxes.peek(1, max_message)).?);\n    boxes.consume(1);\n    try t.expect((try boxes.peek(1, max_message)) == null);\n    try t.expectError(error.Access, boxes.sendFromUser(0, 1, 1, &window, 1));\n    try t.expectError(error.TooLarge, boxes.sendFromUser(0, 2, max_message + 1, &window, 1));\n    try t.expectError(error.Invalid, boxes.sendFromUser(0, 2, 0, &window, 1));\n}\n"
EXPERIMENTS = ("receive-validation", "send-direct")

def prepare(root,candidate,experiment="receive-validation"):
    instrument(root)
    runtime=(root/"src/ipc/runtime.zig").read_text()
    if runtime.count(OLD)==1 and NEW not in runtime:
        if candidate or experiment=="send-direct": patch(root,"src/ipc/runtime.zig",OLD,NEW)
    elif runtime.count(NEW)==1 and OLD not in runtime:
        if not candidate and experiment=="receive-validation": patch(root,"src/ipc/runtime.zig",NEW,OLD)
    else:
        raise ValueError("IPC A/B experiment requires an exact recognized receive path")
    if experiment=="send-direct" and candidate:
        patch(root,"src/ipc/runtime.zig",SEND_OLD,SEND_NEW)
        patch(root,"src/ipc/mailbox.zig","    // Peek no consume",DIRECT+"\n    // Peek no consume")
        mailbox=root/"src/ipc/mailbox.zig"
        mailbox.write_text(mailbox.read_text()+DIRECT_TEST)
    p=root/"apps/ipc/main.zig"
    text=p.read_text()
    a=text.index("fn nbPing(id: u64) void {")
    b=text.index("export fn _start",a)
    text=text[:a]+r'''fn nbPing(id: u64) void {
    const freq = asm volatile ("mrs %[v], cntfrq_el0" : [v] "=r" (-> u64));
    if (id == 1) {
        output("NB IPC FREQ "); nbNumber(freq); output("\n");
    }
    var buf: [64]u8 = undefined;
    var expected: [64]u8 = undefined;
    const Reading = struct { elapsed: u64, before: u64, after: u64 };
    var samples: [44]Reading = undefined;
    for ([_]usize{8,64}) |size| {
        // Closing round 44 is discarded: after its last reply the peer prints and exits.
        for (0..45) |index| {
            for (expected[0..size], 0..) |*b, j| b.* = @intCast(index + j);
            if (id == 1) {
                const before = nano_call(0, 1, 0, 0);
                const start = nbCounter();
                require(send(2, expected[0..size]) == @as(i64, @intCast(size)), 101);
                require(receive(buf[0..size], true) == @as(i64, @intCast(size)), 102);
                require(std.mem.eql(u8, buf[0..size], expected[0..size]), 103);
                const elapsed = nbCounter() - start;
                const after = nano_call(0, 1, 0, 0);
                require(before >= 0 and after >= before and elapsed > 0, 107);
                if (index < samples.len) samples[index] = .{ .elapsed = elapsed, .before = @intCast(before), .after = @intCast(after) };
            } else {
                require(receive(buf[0..size], true) == @as(i64, @intCast(size)), 104);
                require(std.mem.eql(u8, buf[0..size], expected[0..size]), 105);
                require(send(1, buf[0..size]) == @as(i64, @intCast(size)), 106);
            }
        }
        // No UART in the measurement window. Report only after all 44 RTTs.
        if (id == 1) {
            for (samples, 0..) |r, index| {
                output("NB IPC RTT "); nbNumber(size); output(" "); nbNumber(index); output(" ");
                nbNumber(r.elapsed); output(" "); nbNumber(r.before); output(" "); nbNumber(r.after); output("\n");
            }
        }
    }
}

'''+text[b:]
    p.write_text(text)

def parse(raw):
    f=re.findall(rb"^NB IPC FREQ (\d+)\r?$",raw,re.M)
    if len(f)!=1 or int(f[0])<=0: raise ValueError("invalid frequency")
    freq=int(f[0])
    rows=[tuple(map(int,m)) for m in re.findall(rb"^NB IPC RTT (\d+) (\d+) (\d+) (\d+) (\d+)\r?$",raw,re.M)]
    if [(s,i) for s,i,*_ in rows]!=[(s,i) for s in (8,64) for i in range(44)]:
        raise ValueError("missing, duplicate or reordered RTT")
    if any(t<=0 or after<before for _,_,t,before,after in rows):
        raise ValueError("invalid elapsed or timer count")
    return dict(frequency=freq,rows=[dict(size=s,index=i,ticks=t,tick_before=b,tick_after=a,
        warmup=i<4) for s,i,t,b,a in rows])

def measure(report,size):
    rows=[r for r in report["rows"] if r["size"]==size and not r["warmup"]]
    return [r["ticks"]*1e6/report["frequency"] for r in rows]

def summarize(pairs):
    if len(pairs)<4 or len(pairs)%2: raise ValueError("even, >=4 paired rounds required")
    if any(p["order"]!=(["control","candidate"] if i%2==0 else ["candidate","control"])
           or set(p["reports"])!={"control","candidate"} for i,p in enumerate(pairs)):
        raise ValueError("unbalanced rounds")
    if len({r["frequency"] for p in pairs for r in p["reports"].values()})!=1: raise ValueError("frequency changed")
    result={}
    for size in (8,64):
        modes={}
        for name in ("control","candidate"):
            rows=[r for p in pairs for r in p["reports"][name]["rows"] if r["size"]==size and not r["warmup"]]
            freq=pairs[0]["reports"][name]["frequency"]
            values=[r["ticks"]*1e6/freq for r in rows]
            crossed=[r["ticks"]*1e6/freq for r in rows if r["tick_after"]>r["tick_before"]]
            no_cross=[r["ticks"]*1e6/freq for r in rows if r["tick_after"]==r["tick_before"]]
            modes[name]=dict(all_us=distribution(values),tick_crossed_count=len(crossed),
                tick_crossed_us=distribution(crossed) if crossed else None,
                no_tick_cross_us=distribution(no_cross) if no_cross else None)
        median_ratios=[];p95_ratios=[]
        for p in pairs:
            a,b=(distribution(measure(p["reports"][n],size)) for n in ("control","candidate"))
            median_ratios.append(b["median"]/a["median"])
            p95_ratios.append(b["p95"]/a["p95"])
        result[str(size)]=dict(modes=modes,paired_median_ratios=median_ratios,paired_p95_ratios=p95_ratios,
            median_ratio=statistics.median(median_ratios),p95_ratio=statistics.median(p95_ratios))
    return result

def campaign(control,candidate,output,logs,rounds,experiment="receive-validation"):
    if rounds<4 or rounds%2: raise ValueError("rounds must be even and >=4")
    logs.mkdir(parents=True,exist_ok=True)
    pairs=[]
    for i in range(rounds):
        order=["control","candidate"] if i%2==0 else ["candidate","control"]
        reports={}
        for name in order:
            data,_=run_boot(control if name=="control" else candidate,32,IPC_MARKER,
                validate_ipc,logs/f"{i}-{name}.log",timeout=20)
            reports[name]=parse(data)
        pairs.append(dict(order=order,reports=reports))
        print(f"IPC A/B round {i+1}: {','.join(order)}",flush=True)
    metrics=summarize(pairs)
    report=dict(schema=1,workload="ipc-rtt-per-message-v1",commit=os.environ.get("GITHUB_SHA","local"),
        platform=dict(machine=platform.machine(),cpu=next((x for x in Path("/proc/cpuinfo").read_text().splitlines() if x.startswith("model name")),"unknown"),
        qemu=subprocess.check_output(["qemu-system-aarch64","--version"],text=True).splitlines()[0]),
        candidate={"receive-validation":"remove duplicate full destination validation only on nonempty receive path","send-direct":"validated copy directly into unpublished mailbox slot; publish only on success"}[experiment],experiment=experiment,rounds=pairs,metrics=metrics,
        limitations="QEMU TCG; timer reads bracket but are outside the timed interval, crossing is approximate; host scheduling can affect any sample. Per-RTT instrumented protocol is distinct from previous four-RTT batch averages.")
    output.write_text(json.dumps(report,indent=2,allow_nan=False)+"\n")
    for size,m in metrics.items():
        print(f"NB IPC AB {size}B median_ratio={m['median_ratio']:.6f} p95_ratio={m['p95_ratio']:.6f}")
        for name,d in m["modes"].items():
            print(f"NB IPC AB {size}B {name} median_us={d['all_us']['median']:.3f} p95_us={d['all_us']['p95']:.3f} tick_crossed={d['tick_crossed_count']}/{len(d['all_us']['samples'])}")

def main():
    p=argparse.ArgumentParser()
    sub=p.add_subparsers(dest="action",required=True)
    t=sub.add_parser("prepare");t.add_argument("archive",type=Path);t.add_argument("--candidate",action="store_true")
    c=sub.add_parser("campaign")
    for flag in ("control","candidate","output","logs"): c.add_argument("--"+flag,type=Path,required=True)
    c.add_argument("--rounds",type=int,default=8)
    for cmd in (t,c): cmd.add_argument("--experiment",choices=EXPERIMENTS,default="receive-validation")
    a=p.parse_args()
    if a.action=="prepare": prepare(a.archive,a.candidate,a.experiment)
    else: campaign(a.control,a.candidate,a.output,a.logs,a.rounds,a.experiment)
if __name__=="__main__": main()
