#!/usr/bin/env python3
"""F5b Q32.32 kernel speed before/after with interleaved pairs.

before = runtime/src/q32.zig at accepted Job1 commit 94d5c2d: Q32.add/sub,
         Q32.mul/div on i128 intermediates. There was no Q32 sqrt; the
         "before" sqrt number is the old boundary f64 round-trip
         Q32.fromF64(@sqrt(x.toF64())) and is labeled as a proxy.
after  = current runtime/src/q32.zig rawAdd/rawSub/rawMul/rawDiv/rawSqrt
         hardware-integer kernels (i128 integer mul/div lowered to integer
         instructions, digit-by-digit sqrt; no f64 in the operation).

Same deterministic input array, same process runner, alternating order per
pair. Prints raw pairs and pair-delta medians. No threshold is hidden.
"""
import argparse, os, shutil, statistics, subprocess, sys, tempfile

BENCH = r'''
const std = @import("std");
const before_q = @import("q32_before.zig");
const after_q = @import("q32_after.zig");

fn nowNs() u64 {
    const linux = std.os.linux;
    var ts: linux.timespec = undefined;
    _ = linux.clock_gettime(linux.CLOCK.MONOTONIC, &ts);
    return @as(u64, @intCast(ts.sec)) * 1_000_000_000 + @as(u64, @intCast(ts.nsec));
}

noinline fn evalBefore(op: u32, a: i64, b: i64) i64 {
    const A = before_q.Q32{ .raw = a };
    const B = before_q.Q32{ .raw = b };
    return switch (op) {
        0 => before_q.Q32.add(A, B).raw,
        1 => before_q.Q32.sub(A, B).raw,
        2 => before_q.Q32.mul(A, B).raw,
        3 => (before_q.Q32.div(A, B) catch before_q.Q32.zero).raw,
        4 => if (a <= 0) 0 else before_q.Q32.fromF64(@sqrt(before_q.Q32.toF64(A))).raw,
        else => 0,
    };
}

noinline fn evalAfter(op: u32, a: i64, b: i64) i64 {
    return switch (op) {
        0 => after_q.rawAdd(a, b),
        1 => after_q.rawSub(a, b),
        2 => after_q.rawMul(a, b),
        3 => after_q.rawDiv(a, b),
        4 => after_q.rawSqrt(a),
        else => 0,
    };
}

noinline fn runAll(mode: u32, cases: []const [2]i64, op: u32) i64 {
    var acc: i64 = 0;
    for (cases) |c| {
        acc ^= if (mode == 0) evalBefore(op, c[0], c[1]) else evalAfter(op, c[0], c[1]);
    }
    return acc;
}

pub fn main(init: std.process.Init) !void {
    var gpa = std.heap.page_allocator;
    const arena = init.arena.allocator();
    const args = try init.minimal.args.toSlice(arena);
    const mode: u32 = if (std.mem.eql(u8, args[1], "before")) 0 else 1;
    const iters = try std.fmt.parseInt(usize, args[2], 10);
    const cases = try gpa.alloc([2]i64, iters);
    defer gpa.free(cases);
    var x: u64 = 0x9E3779B97F4A7C15;
    for (cases) |*c| {
        x ^= x << 13; x ^= x >> 7; x ^= x << 17;
        const a: i64 = @bitCast(x);
        x ^= x << 13; x ^= x >> 7; x ^= x << 17;
        const b: i64 = @bitCast(x);
        // full signed raw i64 range (Q32.32 raw bit patterns), nonzero b
        c.* = .{ a, if (b == 0) 1 else b };
    }
    const names = [_][]const u8{ "add", "sub", "mul", "div", "sqrt" };
    var op: u32 = 0;
    while (op < 5) : (op += 1) {
        const t0 = nowNs();
        const acc = runAll(mode, cases, op);
        const t1 = nowNs();
        std.debug.print("{s} {d} {d}\n", .{ names[op], t1 - t0, acc });
    }
}
'''

def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--zig", default=os.path.join(os.environ.get("HOME",""), ".local/zig/zig"))
    ap.add_argument("--before-ref", default="94d5c2d496efce25815368acb6cceadd6e20053f")
    ap.add_argument("--iters", type=int, default=120000)
    ap.add_argument("--pairs", type=int, default=5)
    ap.add_argument("--work", default="")
    ap.add_argument("--keep", action="store_true")
    a = ap.parse_args()
    work = a.work or tempfile.mkdtemp(prefix="lila_f5b_speed_")
    os.makedirs(work, exist_ok=True)
    try:
        root = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
        old = subprocess.run(["git","show",f"{a.before_ref}:lila_engine/runtime/src/q32.zig"], cwd=root, capture_output=True, text=True)
        if old.returncode != 0:
            print("cannot read baseline q32.zig:", old.stderr[-500:]); return 1
        open(os.path.join(work,"q32_before.zig"),"w").write(old.stdout)
        shutil.copyfile(os.path.join(root,"runtime/src/q32.zig"), os.path.join(work,"q32_after.zig"))
        open(os.path.join(work,"bench.zig"),"w").write(BENCH)
        binp = os.path.join(work,"f5b_bench")
        r = subprocess.run([a.zig,"build-exe",os.path.join(work,"bench.zig"),"-O","ReleaseFast","-femit-bin="+binp], cwd=work, capture_output=True, text=True)
        if r.returncode != 0:
            print("bench build failed:", r.stderr[-1000:]); return 1
        def run(mode):
            p = subprocess.run([binp,mode,str(a.iters)], capture_output=True, text=True, check=True)
            d = {}
            text = p.stdout if p.stdout.strip() else p.stderr
            for line in text.strip().splitlines():
                name, ns, _acc = line.split()
                d[name] = int(ns)/1e6  # ms
            return d
        for _ in range(2):
            run("before"); run("after")
        before = {"add":[],"sub":[],"mul":[],"div":[],"sqrt":[]}
        after = {"add":[],"sub":[],"mul":[],"div":[],"sqrt":[]}
        pairs_raw = []
        for pair in range(a.pairs):
            order = ["before","after"] if pair % 2 == 0 else ["after","before"]
            res = {}
            for m in order:
                res[m] = run(m)
            for name in before:
                before[name].append(res["before"][name])
                after[name].append(res["after"][name])
            print(f"pair {pair}: " + " ".join(
                f"{n} before={res['before'][n]:.3f}ms after={res['after'][n]:.3f}ms delta={res['after'][n]-res['before'][n]:+.3f}ms ratio={res['after'][n]/res['before'][n]:.2f}x"
                for n in ("add","sub","mul","div","sqrt")))
        print(f"F5b Q32 kernel speed: iters={a.iters} pairs={a.pairs} release=ReleaseFast")
        print("before = q32.zig@94d5c2d (i128 mul/div; sqrt proxy = f64 sqrt + old fromF64/toF64)")
        print("after  = current q32.zig raw* hardware-integer kernels")
        for name in ("add","sub","mul","div","sqrt"):
            bm = statistics.median(before[name]); am = statistics.median(after[name])
            dm = statistics.median([x-y for x,y in zip(after[name],before[name])])
            print(f"{name:<5} before_med={bm:.3f}ms after_med={am:.3f}ms pair_delta_med={dm:+.3f}ms ratio_after/before={am/bm:.2f}x ns_per_op_before={bm*1e6/a.iters:.2f} ns_per_op_after={am*1e6/a.iters:.2f}")
        print("F5B_SPEED_OK")
        return 0
    finally:
        if not a.keep and not a.work:
            shutil.rmtree(work, ignore_errors=True)

if __name__=="__main__":
    sys.exit(main())
