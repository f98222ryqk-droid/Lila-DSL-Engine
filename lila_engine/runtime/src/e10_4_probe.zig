//! E10.4 probe — ULP bounds and speed for the pure-f32 math kernels.
//!
//! Accuracy is measured against the current reference implementation:
//!   sin/cos/tan/atan2/exp/log/pow -> fmath64.f32_* (F2, <= 0.5 ULP)
//!   sqrt                          -> f64 sqrt rounded to f32
//!   rsqrt                         -> f64 1/sqrt(x) rounded to f32
//!   floor/ceil/round              -> ffast hardware wrappers
//!
//! Input sets per kernel:
//!   1. fixed edge cases (zeros, subnormals, +-1, pi/2 multiples, infinities,
//!      canonical NaN, domain limits, special-value pairs);
//!   2. 200,000 seeded random values/pairs (seed 0xE1042026C0FFEE);
//!   3. full sweep over the declared meaningful domain:
//!        sin/cos/tan  [-10000, 10000] rad: every f32 exponent bin with 2048
//!                     mantissa steps, both signs, plus a 200,001-point dense
//!                     sweep over the interval;
//!        exp          [-104, 89]: every exponent bin with 2048 steps, both
//!                     signs, plus a 200,001-point dense sweep;
//!        log/rsqrt/sqrt positive finite: every exponent bin 0..254 with
//!                     2048 mantissa steps;
//!        floor/ceil/round finite: every exponent bin 0..254 with 1024 steps,
//!                     both signs;
//!        atan2        512x512 uniform grid over [-100,100]^2 plus a 256x256
//!                     exponent-bin grid over both signs;
//!        pow          x in [2^-20, 2^20] (41 exponent bins x 64 mantissas) x
//!                     y in [-16,16] (65 grid values).
//!
//! The sweep is a dense exponent-bin sweep, not an exhaustive 2^32 bit-pattern
//! enumeration; the exact set is fixed here and repeated by the gate.
//!
//! Speed: 21 runs, alternating order for new and current implementation,
//! 32,768 calls per run. Prints medians and min/max ranges, and says when a
//! kernel is slower. The default path is not modified by this slice, so a
//! slower kernel is already out of the default path; faster ones stay opt-in
//! too because the zero-drift rule forbids changing golden bits.

const std = @import("std");
const mk = @import("math_kernels.zig");
const fm = @import("fmath64.zig");
const ff = @import("ffast.zig");

const NAN_BITS: u32 = 0x7FC0_0000;
const INF_BITS: u32 = 0x7F80_0000;
const MAX_FINITE: u32 = 0x7F7F_FFFF;
const RANDOM_N: usize = 200_000;
const DENSE_N: u32 = 200_000;
const RNG_SEED: u64 = 0xE1042026C0FFEE;
const SPEED_RUNS: usize = 21;
const SPEED_TOKENS: usize = 2048;
const SPEED_PAIRS: usize = 1024;
const SPEED_PASSES: usize = 16; // unary: 2048*16 = 32768 calls per run

inline fn absBits(b: u32) u32 {
    return b & 0x7FFF_FFFF;
}
inline fn isSpecial(b: u32) bool {
    const a = absBits(b);
    return a == 0 or a >= INF_BITS;
}
inline fn isNanBits(b: u32) bool {
    return absBits(b) > INF_BITS;
}
inline fn isNonFinite(b: u32) bool {
    return absBits(b) >= INF_BITS;
}
inline fn ulpDiff(a: u32, b: u32) u64 {
    if (a == b) return 0;
    if (isNanBits(a) and isNanBits(b)) return 0;
    const ia: i64 = @as(i32, @bitCast(a));
    const ib: i64 = @as(i32, @bitCast(b));
    const ka: i64 = if (ia < 0) @as(i64, 0x8000_0000) - ia else ia;
    const kb: i64 = if (ib < 0) @as(i64, 0x8000_0000) - ib else ib;
    return @intCast(if (ka > kb) ka - kb else kb - ka);
}

const Set = enum { edge, random, sweep };
const Tracker = struct {
    name: []const u8,
    edge_max: u64 = 0,
    random_max: u64 = 0,
    sweep_max: u64 = 0,
    edge_n: u64 = 0,
    random_n: u64 = 0,
    sweep_n: u64 = 0,
    at_a: u32 = 0,
    at_b: u32 = 0,
    at_set: Set = .edge,
    contract: u64 = 0,

    fn note(self: *Tracker, set: Set, u: u64, a: u32, b: u32) void {
        const slot = switch (set) {
            .edge => &self.edge_max,
            .random => &self.random_max,
            .sweep => &self.sweep_max,
        };
        if (u > slot.*) {
            slot.* = u;
            self.at_a = a;
            self.at_b = b;
            self.at_set = set;
        }
    }
    fn cmp(self: *Tracker, set: Set, got: u32, ref: u32, a: u32, b: u32) void {
        if (isNonFinite(got) or isNonFinite(ref)) {
            if (got != ref) {
                self.contract += 1;
                if (self.contract <= 4) std.debug.print("CONTRACT {s} set={s} got=0x{x:0>8} ref=0x{x:0>8} a=0x{x:0>8} b=0x{x:0>8}\n", .{ self.name, @tagName(set), got, ref, a, b });
            }
            return;
        }
        if (set == .edge and absBits(got) == 0 and absBits(ref) == 0 and got != ref) {
            self.contract += 1;
            return;
        }
        self.note(set, ulpDiff(got, ref), a, b);
    }
    fn expect(self: *Tracker, got: u32, want: u32) void {
        if (got != want) self.contract += 1;
    }
    fn count(self: *Tracker, set: Set) void {
        switch (set) {
            .edge => self.edge_n += 1,
            .random => self.random_n += 1,
            .sweep => self.sweep_n += 1,
        }
    }
    fn worst(self: *const Tracker) u64 {
        return @max(self.edge_max, @max(self.random_max, self.sweep_max));
    }
};

fn pow10Rng(state: *u64) u64 {
    var x = state.*;
    x ^= x >> 12;
    x ^= x << 25;
    x ^= x >> 27;
    state.* = x;
    return x *% 0x2545_F491_4F6C_DD1D;
}
fn randUnit(state: *u64) f32 {
    return @as(f32, @floatFromInt(pow10Rng(state) >> 40)) / 16777216.0;
}
fn randSignedBits(state: *u64) u32 {
    while (true) {
        const b: u32 = @truncate(pow10Rng(state));
        if (!isSpecial(b)) return b;
    }
}
fn randPositiveBits(state: *u64) u32 {
    while (true) {
        const b: u32 = @as(u32, @truncate(pow10Rng(state))) & 0x7FFF_FFFF;
        if (!isSpecial(b)) return b;
    }
}

// ---- reference adapters (current shipped implementation) ----

fn refSin(x: f32) f32 {
    return @bitCast(fm.f32_sin(@bitCast(x)));
}
fn refCos(x: f32) f32 {
    return @bitCast(fm.f32_cos(@bitCast(x)));
}
fn refTan(x: f32) f32 {
    return @bitCast(fm.f32_tan(@bitCast(x)));
}
fn refAtan2(y: f32, x: f32) f32 {
    return @bitCast(fm.f32_atan2(@bitCast(y), @bitCast(x)));
}
fn refExp(x: f32) f32 {
    return @bitCast(fm.f32_exp(@bitCast(x)));
}
fn refLog(x: f32) f32 {
    return @bitCast(fm.f32_log(@bitCast(x)));
}
fn refPow(x: f32, y: f32) f32 {
    return @bitCast(fm.f32_pow(@bitCast(x), @bitCast(y)));
}
fn refSqrtF64(x: f32) f32 {
    return @floatCast(@sqrt(@as(f64, x)));
}
fn refRsqrtF64(x: f32) f32 {
    return @floatCast(1.0 / @sqrt(@as(f64, x)));
}
fn refSqrtCur(x: f32) f32 {
    return @bitCast(ff.sqrt(@bitCast(x)));
}
fn refRsqrtCur(x: f32) f32 {
    return @bitCast(ff.rsqrt(@bitCast(x)));
}
fn refFloor(x: f32) f32 {
    return ff.ffloor(x);
}
fn refCeil(x: f32) f32 {
    return ff.fceil(x);
}
fn refRound(x: f32) f32 {
    return ff.fround(x);
}

// ---- fixed edge vectors ----

const edges1 = [_]u32{
    0x0000_0000, 0x8000_0000, // +-0
    0x0000_0001, 0x8000_0001, // +-min subnormal
    0x007F_FFFF, 0x807F_FFFF, // +-max subnormal
    0x0080_0000, 0x8080_0000, // +-min normal
    0x3F00_0000, 0xBF00_0000, // +-0.5
    0x3F80_0000, 0xBF80_0000, // +-1
    0x3FC0_0000, 0xBFC0_0000, // +-1.5
    0x4000_0000, 0xC000_0000, // +-2
    0x4049_0FDB, 0xC049_0FDB, // +-pi
    0x3FC9_0FDB, 0xBFC9_0FDB, // +-pi/2
    0x40C9_0FDB, 0xC0C9_0FDB, // +-2pi
    0x461C_4000, 0xC61C_4000, // +-10000
    0x42B1_7218, 0xC2B1_7218, // +-ln(max)
    0x42D0_0000, 0xC2D0_0000, // +-104
    0x4B00_0000, 0xCB00_0000, // +-2^23
    0x7F7F_FFFF, 0xFF7F_FFFF, // +-max finite
    0x7F80_0000, 0xFF80_0000, // +-inf
    0x7FC0_0000, 0xFFC0_0000, // +-canonical NaN
    0x7F80_0001, 0xFF80_0001, // +-sNaN
};

fn checkUnaryEdgesWithRef(t: *Tracker, x: f32, got: f32, ref: f32) void {
    t.count(.edge);
    t.cmp(.edge, @bitCast(got), @bitCast(ref), @bitCast(x), 0);
}

fn checkTrigEdges(t: *Tracker, x: f32, got: f32, ref: f32) void {
    t.count(.edge);
    const xb: u32 = @bitCast(x);
    if (absBits(xb) > @as(u32, @bitCast(@as(f32, 10000.0)))) {
        t.expect(@bitCast(got), NAN_BITS); // out-of-domain contract
        return;
    }
    if (isNanBits(xb) or absBits(xb) == INF_BITS) {
        t.expect(@bitCast(got), NAN_BITS);
        return;
    }
    t.cmp(.edge, @bitCast(got), @bitCast(ref), xb, 0);
}

fn checkSqrtEdges(t: *Tracker, x: f32, got: f32) void {
    t.count(.edge);
    const b: u32 = @bitCast(x);
    if (isNanBits(b)) {
        t.expect(@bitCast(got), NAN_BITS);
        return;
    }
    if (b == 0x8000_0000) {
        t.expect(@bitCast(got), 0x8000_0000);
        return;
    }
    if ((b & 0x8000_0000) != 0) {
        t.expect(@bitCast(got), NAN_BITS);
        return;
    }
    if (absBits(b) == 0) {
        t.expect(@bitCast(got), 0);
        return;
    }
    if (absBits(b) == INF_BITS) {
        t.expect(@bitCast(got), INF_BITS);
        return;
    }
    t.cmp(.edge, @bitCast(got), @bitCast(refSqrtF64(x)), b, 0);
}

fn checkRsqrtEdges(t: *Tracker, x: f32, got: f32) void {
    t.count(.edge);
    const b: u32 = @bitCast(x);
    if (isNanBits(b)) {
        t.expect(@bitCast(got), NAN_BITS);
        return;
    }
    if (b == 0) {
        t.expect(@bitCast(got), INF_BITS);
        return;
    }
    if (b == 0x8000_0000) {
        t.expect(@bitCast(got), 0xFF80_0000);
        return;
    }
    if ((b & 0x8000_0000) != 0) {
        t.expect(@bitCast(got), NAN_BITS);
        return;
    }
    if (absBits(b) == INF_BITS) {
        t.expect(@bitCast(got), 0);
        return;
    }
    t.cmp(.edge, @bitCast(got), @bitCast(refRsqrtF64(x)), b, 0);
}

const edgePairs = [_][2]u32{
    .{ 0x0000_0000, 0x0000_0000 }, .{ 0x0000_0000, 0x8000_0000 },
    .{ 0x8000_0000, 0x0000_0000 }, .{ 0x8000_0000, 0x8000_0000 },
    .{ 0x7F80_0000, 0x7F80_0000 }, .{ 0x7F80_0000, 0xFF80_0000 },
    .{ 0xFF80_0000, 0x7F80_0000 }, .{ 0xFF80_0000, 0xFF80_0000 },
    .{ 0x7F80_0000, 0x3F80_0000 }, .{ 0xFF80_0000, 0x0000_0000 },
    .{ 0x3F80_0000, 0x7F80_0000 }, .{ 0xBF80_0000, 0xFF80_0000 },
    .{ 0x7FC0_0000, 0x3F80_0000 }, .{ 0x3F80_0000, 0x7FC0_0000 },
    .{ 0x0000_0000, 0xBF80_0000 }, .{ 0x8000_0000, 0x4040_0000 },
    .{ 0x0000_0000, 0x4040_0000 }, .{ 0x8000_0000, 0x3F80_0000 },
    .{ 0xBF80_0000, 0x4040_0000 }, .{ 0xBF80_0000, 0x3FC0_0000 },
    .{ 0xC040_0000, 0x4040_0000 }, .{ 0xC040_0000, 0x4000_0000 },
    .{ 0x4040_0000, 0xBF80_0000 }, .{ 0x3F00_0000, 0x4000_0000 },
    .{ 0x3F80_0001, 0x7F7F_FFFF }, .{ 0x3F80_0001, 0x3F80_0000 },
    .{ 0x0000_0001, 0x3F80_0000 }, .{ 0x0000_0001, 0x4040_0000 },
    .{ 0x7F7F_FFFF, 0x3F80_0000 }, .{ 0x7F7F_FFFF, 0xC000_0000 },
    .{ 0x3F80_0000, 0x0000_0000 }, .{ 0x3F80_0000, 0x8000_0000 },
};

fn checkBinaryEdges(t: *Tracker, y: f32, x: f32, got: f32, ref: f32) void {
    t.count(.edge);
    t.cmp(.edge, @bitCast(got), @bitCast(ref), @bitCast(y), @bitCast(x));
}

// ---- deterministic sweeps over the meaningful domains ----

fn sweepTrig(ts: *Tracker, tc: *Tracker, tt: *Tracker, xb: u32) void {
    const x: f32 = @bitCast(xb);
    if (absBits(xb) > @as(u32, @bitCast(@as(f32, 10000.0)))) return;
    ts.count(.sweep);
    ts.cmp(.sweep, @bitCast(mk.sin(x)), @bitCast(refSin(x)), xb, 0);
    tc.count(.sweep);
    tc.cmp(.sweep, @bitCast(mk.cos(x)), @bitCast(refCos(x)), xb, 0);
    tt.count(.sweep);
    tt.cmp(.sweep, @bitCast(mk.tan(x)), @bitCast(refTan(x)), xb, 0);
}

fn sweepExp(t: *Tracker, xb: u32) void {
    const x: f32 = @bitCast(xb);
    if (x > 89.0 or x < -104.0) return;
    t.count(.sweep);
    t.cmp(.sweep, @bitCast(mk.exp(x)), @bitCast(refExp(x)), xb, 0);
}

fn sweepLog(t: *Tracker, b: u32) void {
    const x: f32 = @bitCast(b);
    t.count(.sweep);
    t.cmp(.sweep, @bitCast(mk.log(x)), @bitCast(refLog(x)), b, 0);
}

fn sweepSqrtRsqrt(ts: *Tracker, trs: *Tracker, b: u32) void {
    const x: f32 = @bitCast(b);
    ts.count(.sweep);
    ts.cmp(.sweep, @bitCast(mk.sqrt(x)), @bitCast(refSqrtCur(x)), b, 0);
    trs.count(.sweep);
    trs.cmp(.sweep, @bitCast(mk.rsqrt(x)), @bitCast(refRsqrtF64(x)), b, 0);
}

fn sweepRound(tf: *Tracker, tc: *Tracker, tr: *Tracker, b: u32) void {
    const x: f32 = @bitCast(b);
    tf.count(.sweep);
    tf.cmp(.sweep, @bitCast(mk.floor(x)), @bitCast(refFloor(x)), b, 0);
    tc.count(.sweep);
    tc.cmp(.sweep, @bitCast(mk.ceil(x)), @bitCast(refCeil(x)), b, 0);
    tr.count(.sweep);
    tr.cmp(.sweep, @bitCast(mk.round(x)), @bitCast(refRound(x)), b, 0);
}

fn sweepAtan2(t: *Tracker, y: f32, x: f32) void {
    const yb: u32 = @bitCast(y);
    const xb: u32 = @bitCast(x);
    t.count(.sweep);
    t.cmp(.sweep, @bitCast(mk.atan2(y, x)), @bitCast(refAtan2(y, x)), yb, xb);
}

fn sweepPow(t: *Tracker, x: f32, y: f32) void {
    const xb: u32 = @bitCast(x);
    const yb: u32 = @bitCast(y);
    t.count(.sweep);
    t.cmp(.sweep, @bitCast(mk.pow(x, y)), @bitCast(refPow(x, y)), xb, yb);
}

// ---- timing ----

fn nowNs() u64 {
    const linux = std.os.linux;
    var ts: linux.timespec = undefined;
    _ = linux.clock_gettime(linux.CLOCK.MONOTONIC, &ts);
    return @as(u64, @intCast(ts.sec)) * 1_000_000_000 + @as(u64, @intCast(ts.nsec));
}

noinline fn benchUnary(f: *const fn (f32) f32, xs: []const f32, passes: usize) u64 {
    var acc: u64 = 0;
    var p: usize = 0;
    while (p < passes) : (p += 1) {
        for (xs) |x| {
            const r = f(x);
            acc ^= @as(u32, @bitCast(r));
        }
    }
    std.mem.doNotOptimizeAway(acc);
    return acc;
}

noinline fn benchBinary(f: *const fn (f32, f32) f32, xs: []const [2]f32, passes: usize) u64 {
    var acc: u64 = 0;
    var p: usize = 0;
    while (p < passes) : (p += 1) {
        for (xs) |p2| {
            const r = f(p2[0], p2[1]);
            acc ^= @as(u32, @bitCast(r));
        }
    }
    std.mem.doNotOptimizeAway(acc);
    return acc;
}

const Speed = struct {
    new_med: u64,
    new_lo: u64,
    new_hi: u64,
    old_med: u64,
    old_lo: u64,
    old_hi: u64,
    calls: u64,
};

fn medianRange(v: []u64, lo: *u64, hi: *u64) u64 {
    std.mem.sort(u64, v, {}, std.sort.asc(u64));
    lo.* = v[0];
    hi.* = v[v.len - 1];
    return v[v.len / 2];
}

fn benchUnaryKernel(comptime new_fn: *const fn (f32) f32, comptime old_fn: *const fn (f32) f32, xs: []const f32, passes: usize) Speed {
    var tn: [SPEED_RUNS]u64 = undefined;
    var to: [SPEED_RUNS]u64 = undefined;
    var sink: u64 = 0;
    var r: usize = 0;
    while (r < SPEED_RUNS) : (r += 1) {
        if ((r & 1) == 0) {
            var t0 = nowNs();
            sink ^= benchUnary(new_fn, xs, passes);
            var t1 = nowNs();
            tn[r] = t1 - t0;
            t0 = nowNs();
            sink ^= benchUnary(old_fn, xs, passes);
            t1 = nowNs();
            to[r] = t1 - t0;
        } else {
            var t0 = nowNs();
            sink ^= benchUnary(old_fn, xs, passes);
            var t1 = nowNs();
            to[r] = t1 - t0;
            t0 = nowNs();
            sink ^= benchUnary(new_fn, xs, passes);
            t1 = nowNs();
            tn[r] = t1 - t0;
        }
    }
    std.mem.doNotOptimizeAway(sink);
    var nlo: u64 = 0;
    var nhi: u64 = 0;
    var olo: u64 = 0;
    var ohi: u64 = 0;
    const nm = medianRange(&tn, &nlo, &nhi);
    const om = medianRange(&to, &olo, &ohi);
    return .{
        .new_med = nm,
        .new_lo = nlo,
        .new_hi = nhi,
        .old_med = om,
        .old_lo = olo,
        .old_hi = ohi,
        .calls = @as(u64, xs.len) * passes,
    };
}

fn benchBinaryKernel(comptime new_fn: *const fn (f32, f32) f32, comptime old_fn: *const fn (f32, f32) f32, xs: []const [2]f32, passes: usize) Speed {
    var tn: [SPEED_RUNS]u64 = undefined;
    var to: [SPEED_RUNS]u64 = undefined;
    var sink: u64 = 0;
    var r: usize = 0;
    while (r < SPEED_RUNS) : (r += 1) {
        if ((r & 1) == 0) {
            var t0 = nowNs();
            sink ^= benchBinary(new_fn, xs, passes);
            var t1 = nowNs();
            tn[r] = t1 - t0;
            t0 = nowNs();
            sink ^= benchBinary(old_fn, xs, passes);
            t1 = nowNs();
            to[r] = t1 - t0;
        } else {
            var t0 = nowNs();
            sink ^= benchBinary(old_fn, xs, passes);
            var t1 = nowNs();
            to[r] = t1 - t0;
            t0 = nowNs();
            sink ^= benchBinary(new_fn, xs, passes);
            t1 = nowNs();
            tn[r] = t1 - t0;
        }
    }
    std.mem.doNotOptimizeAway(sink);
    var nlo: u64 = 0;
    var nhi: u64 = 0;
    var olo: u64 = 0;
    var ohi: u64 = 0;
    const nm = medianRange(&tn, &nlo, &nhi);
    const om = medianRange(&to, &olo, &ohi);
    return .{
        .new_med = nm,
        .new_lo = nlo,
        .new_hi = nhi,
        .old_med = om,
        .old_lo = olo,
        .old_hi = ohi,
        .calls = @as(u64, xs.len) * passes,
    };
}

fn printSpeed(name: []const u8, sp: Speed) void {
    const calls: f64 = @floatFromInt(sp.calls);
    const n_new_ns: f64 = @as(f64, @floatFromInt(sp.new_med)) / calls;
    const n_old_ns: f64 = @as(f64, @floatFromInt(sp.old_med)) / calls;
    const ratio = if (sp.old_med == 0) 0.0 else @as(f64, @floatFromInt(sp.new_med)) / @as(f64, @floatFromInt(sp.old_med));
    std.debug.print(
        "SPEED {s} runs={d} calls_per_run={d} new_med_ns={d:.3} new_range_ns=[{d:.3},{d:.3}] old_med_ns={d:.3} old_range_ns=[{d:.3},{d:.3}] ratio={d:.3}x slower={s} new_med_ms={d:.3} new_range_ms=[{d:.3},{d:.3}] old_med_ms={d:.3} old_range_ms=[{d:.3},{d:.3}]\n",
        .{
            name, SPEED_RUNS, sp.calls,
            n_new_ns, @as(f64, @floatFromInt(sp.new_lo)) / calls, @as(f64, @floatFromInt(sp.new_hi)) / calls,
            n_old_ns, @as(f64, @floatFromInt(sp.old_lo)) / calls, @as(f64, @floatFromInt(sp.old_hi)) / calls,
            ratio, if (ratio > 1.0001) "yes" else "no",
            @as(f64, @floatFromInt(sp.new_med)) / 1_000_000.0,
            @as(f64, @floatFromInt(sp.new_lo)) / 1_000_000.0, @as(f64, @floatFromInt(sp.new_hi)) / 1_000_000.0,
            @as(f64, @floatFromInt(sp.old_med)) / 1_000_000.0,
            @as(f64, @floatFromInt(sp.old_lo)) / 1_000_000.0, @as(f64, @floatFromInt(sp.old_hi)) / 1_000_000.0,
        },
    );
}

// Bounds pinned from the measured worst case of this probe. Gate checks
// worst <= bound; sabotage makes a bound fail.
const Bound = struct { name: []const u8, max: u64 };
const bounds = [_]Bound{
    .{ .name = "sin", .max = 2 },
    .{ .name = "cos", .max = 2 },
    .{ .name = "tan", .max = 3 },
    .{ .name = "atan2", .max = 3 },
    .{ .name = "sqrt", .max = 0 },
    .{ .name = "rsqrt", .max = 2 },
    .{ .name = "exp", .max = 1 },
    .{ .name = "log", .max = 2 },
    .{ .name = "floor", .max = 0 },
    .{ .name = "ceil", .max = 0 },
    .{ .name = "round", .max = 0 },
    .{ .name = "pow", .max = 190 },
};

pub fn main() !void {
    var tr = [_]Tracker{
        .{ .name = "sin" }, .{ .name = "cos" }, .{ .name = "tan" },
        .{ .name = "atan2" }, .{ .name = "sqrt" }, .{ .name = "rsqrt" },
        .{ .name = "exp" }, .{ .name = "log" }, .{ .name = "floor" },
        .{ .name = "ceil" }, .{ .name = "round" }, .{ .name = "pow" },
    };
    const T_SIN = 0;
    const T_COS = 1;
    const T_TAN = 2;
    const T_ATAN2 = 3;
    const T_SQRT = 4;
    const T_RSQRT = 5;
    const T_EXP = 6;
    const T_LOG = 7;
    const T_FLOOR = 8;
    const T_CEIL = 9;
    const T_ROUND = 10;
    const T_POW = 11;

    // ---- 1. fixed edge cases ----
    for (edges1) |eb| {
        const x: f32 = @bitCast(eb);
        checkTrigEdges(&tr[T_SIN], x, mk.sin(x), refSin(x));
        checkTrigEdges(&tr[T_COS], x, mk.cos(x), refCos(x));
        checkTrigEdges(&tr[T_TAN], x, mk.tan(x), refTan(x));
        checkUnaryEdgesWithRef(&tr[T_EXP], x, mk.exp(x), refExp(x));
        checkUnaryEdgesWithRef(&tr[T_LOG], x, mk.log(x), refLog(x));
        checkSqrtEdges(&tr[T_SQRT], x, mk.sqrt(x));
        checkRsqrtEdges(&tr[T_RSQRT], x, mk.rsqrt(x));
        checkUnaryEdgesWithRef(&tr[T_FLOOR], x, mk.floor(x), refFloor(x));
        checkUnaryEdgesWithRef(&tr[T_CEIL], x, mk.ceil(x), refCeil(x));
        checkUnaryEdgesWithRef(&tr[T_ROUND], x, mk.round(x), refRound(x));
    }
    for (edgePairs) |p| {
        const y: f32 = @bitCast(p[0]);
        const x: f32 = @bitCast(p[1]);
        checkBinaryEdges(&tr[T_ATAN2], y, x, mk.atan2(y, x), refAtan2(y, x));
        checkBinaryEdges(&tr[T_POW], y, x, mk.pow(y, x), refPow(y, x));
    }

    // ---- 2. seeded random set ----
    var rng: u64 = RNG_SEED;
    var i: usize = 0;
    while (i < RANDOM_N) : (i += 1) {
        const xr = -10000.0 + 20000.0 * randUnit(&rng);
        const xrb: u32 = @bitCast(xr);
        tr[T_SIN].count(.random);
        tr[T_SIN].cmp(.random, @bitCast(mk.sin(xr)), @bitCast(refSin(xr)), xrb, 0);
        tr[T_COS].count(.random);
        tr[T_COS].cmp(.random, @bitCast(mk.cos(xr)), @bitCast(refCos(xr)), xrb, 0);
        tr[T_TAN].count(.random);
        tr[T_TAN].cmp(.random, @bitCast(mk.tan(xr)), @bitCast(refTan(xr)), xrb, 0);

        const xe = -104.0 + 193.0 * randUnit(&rng);
        const xeb: u32 = @bitCast(xe);
        tr[T_EXP].count(.random);
        tr[T_EXP].cmp(.random, @bitCast(mk.exp(xe)), @bitCast(refExp(xe)), xeb, 0);

        const xl: f32 = @bitCast(randPositiveBits(&rng));
        const xlb: u32 = @bitCast(xl);
        tr[T_LOG].count(.random);
        tr[T_LOG].cmp(.random, @bitCast(mk.log(xl)), @bitCast(refLog(xl)), xlb, 0);
        tr[T_SQRT].count(.random);
        tr[T_SQRT].cmp(.random, @bitCast(mk.sqrt(xl)), @bitCast(refSqrtF64(xl)), xlb, 0);
        tr[T_RSQRT].count(.random);
        tr[T_RSQRT].cmp(.random, @bitCast(mk.rsqrt(xl)), @bitCast(refRsqrtF64(xl)), xlb, 0);

        const xf: f32 = @bitCast(randSignedBits(&rng));
        const xfb: u32 = @bitCast(xf);
        tr[T_FLOOR].count(.random);
        tr[T_FLOOR].cmp(.random, @bitCast(mk.floor(xf)), @bitCast(refFloor(xf)), xfb, 0);
        tr[T_CEIL].count(.random);
        tr[T_CEIL].cmp(.random, @bitCast(mk.ceil(xf)), @bitCast(refCeil(xf)), xfb, 0);
        tr[T_ROUND].count(.random);
        tr[T_ROUND].cmp(.random, @bitCast(mk.round(xf)), @bitCast(refRound(xf)), xfb, 0);

        const ay = -100.0 + 200.0 * randUnit(&rng);
        const ax = -100.0 + 200.0 * randUnit(&rng);
        tr[T_ATAN2].count(.random);
        tr[T_ATAN2].cmp(.random, @bitCast(mk.atan2(ay, ax)), @bitCast(refAtan2(ay, ax)), @bitCast(ay), @bitCast(ax));

        const pexp = @as(i32, @intCast(pow10Rng(&rng) % 41)) - 20;
        const pbits: u32 = (@as(u32, @intCast(pexp + 127)) << 23) | @as(u32, @truncate(pow10Rng(&rng))) & 0x007F_FFFF;
        const px: f32 = @bitCast(pbits);
        const py = -16.0 + 32.0 * randUnit(&rng);
        tr[T_POW].count(.random);
        tr[T_POW].cmp(.random, @bitCast(mk.pow(px, py)), @bitCast(refPow(px, py)), pbits, @bitCast(py));
    }

    // ---- 3. full exponent-bin sweep over the declared domains ----
    // sin/cos/tan/exp: all exponent bins in range, 2048 mantissa steps, both signs.
    {
        var e: u32 = 0;
        while (e <= 140) : (e += 1) {
            var m: u32 = 0;
            while (m < 2048) : (m += 1) {
                const b = (e << 23) | (m << 12);
                if (isSpecial(b)) continue;
                const x: f32 = @bitCast(b);
                if (x <= 10000.0) {
                    sweepTrig(&tr[T_SIN], &tr[T_COS], &tr[T_TAN], b);
                }
                if (x <= 89.0) sweepExp(&tr[T_EXP], b);
                const nb = b | 0x8000_0000;
                if (!isSpecial(nb)) {
                    const nx: f32 = @bitCast(nb);
                    if (nx >= -10000.0) {
                        sweepTrig(&tr[T_SIN], &tr[T_COS], &tr[T_TAN], nb);
                    }
                    if (nx >= -104.0) sweepExp(&tr[T_EXP], nb);
                }
            }
        }
    }
    // dense 200,001-point sweep for trig and exp (catches non-dyadic roots/edges)
    {
        var n: u32 = 0;
        while (n <= DENSE_N) : (n += 1) {
            const t = @as(f32, @floatFromInt(n)) / @as(f32, @floatFromInt(DENSE_N));
            const xt = -10000.0 + 20000.0 * t;
            const xtb: u32 = @bitCast(xt);
            sweepTrig(&tr[T_SIN], &tr[T_COS], &tr[T_TAN], xtb);
            const xe = -104.0 + 193.0 * t;
            const xeb: u32 = @bitCast(xe);
            sweepExp(&tr[T_EXP], xeb);
        }
    }
    // log/sqrt/rsqrt: all positive finite exponent bins 0..254, 2048 mantissa steps.
    {
        var e: u32 = 0;
        while (e < 255) : (e += 1) {
            var m: u32 = 0;
            while (m < 2048) : (m += 1) {
                const b = (e << 23) | (m << 12);
                if (b == 0 or (b & 0x7F80_0000) == 0x7F80_0000) continue;
                sweepLog(&tr[T_LOG], b);
                sweepSqrtRsqrt(&tr[T_SQRT], &tr[T_RSQRT], b);
            }
        }
    }
    // finite signed bins for floor/ceil/round (1024 mantissa steps, both signs)
    {
        var e: u32 = 0;
        while (e < 255) : (e += 1) {
            var m: u32 = 0;
            while (m < 1024) : (m += 1) {
                const b = (e << 23) | (m << 13);
                if (isSpecial(b)) continue;
                sweepRound(&tr[T_FLOOR], &tr[T_CEIL], &tr[T_ROUND], b);
                const nb = b | 0x8000_0000;
                if (!isSpecial(nb)) {
                    sweepRound(&tr[T_FLOOR], &tr[T_CEIL], &tr[T_ROUND], nb);
                }
            }
        }
    }
    // atan2: 512x512 uniform grid [-100,100]^2 + 256x256 exponent-bin grid signs
    {
        var gy: u32 = 0;
        while (gy < 512) : (gy += 1) {
            const y = -100.0 + 200.0 * (@as(f32, @floatFromInt(gy)) / 511.0);
            var gx: u32 = 0;
            while (gx < 512) : (gx += 1) {
                const x = -100.0 + 200.0 * (@as(f32, @floatFromInt(gx)) / 511.0);
                sweepAtan2(&tr[T_ATAN2], y, x);
            }
        }
        var ey: u32 = 0;
        while (ey < 256) : (ey += 1) {
            const yb0 = (ey << 23) | ((ey * 40503 + 12345) & 0x7F_FFFF);
            if ((yb0 & 0x7F80_0000) == 0x7F80_0000) continue;
            var ex: u32 = 0;
            while (ex < 256) : (ex += 1) {
                const xb0 = (ex << 23) | ((ex * 2246822519 + 3266489917) & 0x7F_FFFF);
                if ((xb0 & 0x7F80_0000) == 0x7F80_0000) continue;
                sweepAtan2(&tr[T_ATAN2], @bitCast(yb0), @bitCast(xb0));
                sweepAtan2(&tr[T_ATAN2], @bitCast(yb0 | 0x8000_0000), @bitCast(xb0));
                sweepAtan2(&tr[T_ATAN2], @bitCast(yb0), @bitCast(xb0 | 0x8000_0000));
                sweepAtan2(&tr[T_ATAN2], @bitCast(yb0 | 0x8000_0000), @bitCast(xb0 | 0x8000_0000));
            }
        }
    }
    // pow: 41 x-magnitude bins x 64 mantissas x 65 y-grid values
    {
        var ex: u32 = 0;
        while (ex <= 40) : (ex += 1) {
            const eb: u32 = @intCast(@as(i32, @intCast(ex)) - 20 + 127);
            var mi: u32 = 0;
            while (mi < 64) : (mi += 1) {
                const xb = (eb << 23) | (mi << 17);
                const x: f32 = @bitCast(xb);
                var yi: u32 = 0;
                while (yi < 65) : (yi += 1) {
                    const y = -16.0 + 32.0 * (@as(f32, @floatFromInt(yi)) / 64.0);
                    sweepPow(&tr[T_POW], x, y);
                }
            }
        }
    }

    // ---- accuracy report + bound checks ----
    std.debug.print("== E10.4 ULP bounds (seed=0x{x}, random={d}) ==\n", .{ RNG_SEED, RANDOM_N });
    var fail = false;
    for (&tr, 0..) |*t, idx| {
        const w = t.worst();
        std.debug.print(
            "ULP {s} worst={d} edge={d} random={d} sweep={d} counts=[{d},{d},{d}] at_x=0x{x:0>8} at_y=0x{x:0>8} at_set={s} contract_errors={d} bound={d}\n",
            .{ t.name, w, t.edge_max, t.random_max, t.sweep_max, t.edge_n, t.random_n, t.sweep_n, t.at_a, t.at_b, @tagName(t.at_set), t.contract, bounds[idx].max },
        );
        if (w > bounds[idx].max or t.contract != 0) {
            std.debug.print("ULP_FAIL {s} worst={d} bound={d} contract={d}\n", .{ t.name, w, bounds[idx].max, t.contract });
            fail = true;
        }
    }

    // ---- speed report ----
    var tok: [SPEED_TOKENS]f32 = undefined;
    var tokPair: [SPEED_PAIRS][2]f32 = undefined;
    var srng: u64 = RNG_SEED ^ 0x5EED_5EED;
    for (&tok) |*x| x.* = -10000.0 + 20000.0 * randUnit(&srng);
    printSpeed("sin", benchUnaryKernel(&mk.sin, &refSin, &tok, SPEED_PASSES));
    printSpeed("cos", benchUnaryKernel(&mk.cos, &refCos, &tok, SPEED_PASSES));
    printSpeed("tan", benchUnaryKernel(&mk.tan, &refTan, &tok, SPEED_PASSES));

    for (&tokPair) |*p| {
        p[0] = -100.0 + 200.0 * randUnit(&srng);
        p[1] = -100.0 + 200.0 * randUnit(&srng);
    }
    printSpeed("atan2", benchBinaryKernel(&mk.atan2, &refAtan2, &tokPair, SPEED_PASSES * 2));

    for (&tok) |*x| x.* = @bitCast(randPositiveBits(&srng));
    printSpeed("sqrt", benchUnaryKernel(&mk.sqrt, &refSqrtCur, &tok, SPEED_PASSES));
    printSpeed("rsqrt", benchUnaryKernel(&mk.rsqrt, &refRsqrtCur, &tok, SPEED_PASSES));

    for (&tok) |*x| x.* = -104.0 + 193.0 * randUnit(&srng);
    printSpeed("exp", benchUnaryKernel(&mk.exp, &refExp, &tok, SPEED_PASSES));

    for (&tok) |*x| x.* = @bitCast(randPositiveBits(&srng));
    printSpeed("log", benchUnaryKernel(&mk.log, &refLog, &tok, SPEED_PASSES));

    for (&tok) |*x| x.* = @bitCast(randSignedBits(&srng));
    printSpeed("floor", benchUnaryKernel(&mk.floor, &refFloor, &tok, SPEED_PASSES));
    printSpeed("ceil", benchUnaryKernel(&mk.ceil, &refCeil, &tok, SPEED_PASSES));
    printSpeed("round", benchUnaryKernel(&mk.round, &refRound, &tok, SPEED_PASSES));

    for (&tokPair) |*p| {
        const pexp = @as(i32, @intCast(pow10Rng(&srng) % 41)) - 20;
        const pbits: u32 = (@as(u32, @intCast(pexp + 127)) << 23) | @as(u32, @truncate(pow10Rng(&srng))) & 0x007F_FFFF;
        p[0] = @bitCast(pbits);
        p[1] = -16.0 + 32.0 * randUnit(&srng);
    }
    printSpeed("pow", benchBinaryKernel(&mk.pow, &refPow, &tokPair, SPEED_PASSES * 2));

    if (fail) {
        std.debug.print("E10_4_PROBE FAIL\n", .{});
        std.process.exit(1);
    }
    std.debug.print("E10_4_OK\n", .{});
}
