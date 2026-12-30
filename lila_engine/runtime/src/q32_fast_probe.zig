//! Slice E10.3a test/probe for the opt-in q32_fast library.
//!
//! The widening reference lives ONLY in this test file. It uses i128/u128
//! widening and one round-to-nearest-even (RNE) step on the magnitude, the
//! same rounding rule as the shipped opt-in library.
//!
//! Usage: q32_fast_probe [bad-shift|bad-magic|bad-carry]
//! Prints measured counts and speed; exits 0 only when all checks match.

const std = @import("std");
const qf = @import("q32_fast.zig");

const ONE: i64 = 1 << 32;
const THREE_ONE: i64 = @as(i64, 3) << 32;
const MAX_SCALED_I: i64 = @intCast(qf.MAX_SCALED_DIVISOR_MAG);
const NMAX_RAW: u128 = @as(u128, 1) << 95;
const NMAX_SCALED: u128 = @as(u128, 1) << 63;

fn refApply(qmag: u128, neg: bool) i64 {
    if (neg) {
        if (qmag >= 0x8000_0000_0000_0000) return @as(i64, std.math.minInt(i64));
        const m: i64 = @intCast(qmag);
        return -m;
    }
    if (qmag > 0x7FFF_FFFF_FFFF_FFFF) return @as(i64, std.math.maxInt(i64));
    return @intCast(qmag);
}

fn refMul(a: i64, b: i64) i64 {
    const p: i128 = @as(i128, a) * @as(i128, b);
    const neg = p < 0;
    const mag: u128 = @intCast(if (neg) -p else p);
    var q: u128 = mag >> 32;
    const rem: u128 = mag & 0xFFFF_FFFF;
    if (rem > (@as(u128, 1) << 31) or
        (rem == (@as(u128, 1) << 31) and (q & 1) != 0)) q += 1;
    return refApply(q, neg);
}

fn refDiv(a: i64, b: i64) i64 {
    if (b == 0) return 0;
    const neg = (a < 0) != (b < 0);
    const A: u128 = @intCast(qf.absU64(a));
    const D: u128 = @intCast(qf.absU64(b));
    const num: u128 = A << 32;
    var q: u128 = num / D;
    const rem: u128 = num - q * D;
    if (rem > D - rem or (rem == D - rem and (q & 1) != 0)) q += 1;
    return refApply(q, neg);
}

// Compiler-optimized equivalents: branchless rounding formulas and comptime
// constant-divisor forms. These are probe-only baselines, not shipped code.
fn optMul(a: i64, b: i64) i64 {
    const p: i128 = @as(i128, a) * @as(i128, b);
    const neg = p < 0;
    const mag: u128 = @intCast(if (neg) -p else p);
    // Round half to even without a branch: add half-1 plus the lsb.
    const q: u128 = (mag + 0x7FFF_FFFF + ((mag >> 32) & 1)) >> 32;
    return refApply(q, neg);
}

fn optDiv(a: i64, b: i64) i64 {
    if (b == 0) return 0;
    const neg = (a < 0) != (b < 0);
    const A: u128 = @intCast(qf.absU64(a));
    const D: u128 = @intCast(qf.absU64(b));
    const num: u128 = A << 32;
    const q0: u128 = num / D;
    const rem: u128 = num - q0 * D;
    const twice: u128 = rem << 1;
    const inc: u128 = @intFromBool(twice > D or (twice == D and (q0 & 1) != 0));
    return refApply(q0 + inc, neg);
}

fn optConstScaled3One(a: i64) i64 {
    // Q32.32 division by 3.0 = round_RNE(a / 3), with /3 constant so the
    // compiler can use its own magic multiply-high.
    if (a == 0) return 0;
    const neg = a < 0;
    const A: u64 = qf.absU64(a);
    const q0: u64 = A / 3;
    const rem: u64 = A - q0 * 3;
    const inc: u64 = @intFromBool(rem > 1 or (rem == 1 and (q0 & 1) != 0));
    return refApply(@as(u128, q0) + inc, neg);
}

fn optConstScaled1One(a: i64) i64 {
    return a;
}

fn optConstRaw3(a: i64) i64 {
    // Raw divisor 3: round_RNE((a << 32) / 3), constant divisor.
    return refDiv(a, 3);
}

const Stats = struct {
    mul_vec: u64 = 0,
    div_vec: u64 = 0,
    mismatches: u64 = 0,
    first_a: i64 = 0,
    first_b: i64 = 0,
    first_got: i64 = 0,
    first_ref: i64 = 0,
    first_op: u8 = 0,
};

fn recordMismatch(st: *Stats, op: u8, a: i64, b: i64, got: i64, want: i64) void {
    st.mismatches += 1;
    if (st.mismatches == 1) {
        st.first_op = op;
        st.first_a = a;
        st.first_b = b;
        st.first_got = got;
        st.first_ref = want;
    }
}

var probe_mode: qf.Sabotage = .none;

inline fn fastMul(a: i64, b: i64) i64 {
    return switch (probe_mode) {
        .bad_shift => qf.mul_q32_mode(a, b, .bad_shift),
        .bad_carry => qf.mul_q32_mode(a, b, .bad_carry),
        else => qf.mul_q32(a, b),
    };
}

inline fn fastConst(a: i64, m: qf.ConstDivMagic) i64 {
    return if (probe_mode == .bad_magic)
        qf.const_div_q32_mode(a, m, .bad_magic)
    else
        qf.const_div_q32(a, m);
}

fn checkMul(st: *Stats, a: i64, b: i64) void {
    st.mul_vec += 1;
    const got = fastMul(a, b);
    const want = refMul(a, b);
    if (got != want) recordMismatch(st, 0, a, b, got, want);
}

fn checkDiv(st: *Stats, a: i64, b: i64) void {
    st.div_vec += 1;
    const got = qf.div_q32(a, b);
    const want = refDiv(a, b);
    if (got != want) recordMismatch(st, 1, a, b, got, want);
}

fn checkConst(st: *Stats, a: i64, m: qf.ConstDivMagic) void {
    st.div_vec += 1;
    const got = fastConst(a, m);
    const want = refDiv(a, m.divisor);
    if (got != want) recordMismatch(st, 2, a, m.divisor, got, want);
}

fn magicWidthOk(m: qf.ConstDivMagic) bool {
    const lim: u128 = switch (m.width_bits) {
        32 => std.math.maxInt(u32),
        64 => std.math.maxInt(u64),
        128 => std.math.maxInt(u128),
        else => return false,
    };
    return m.magic >= 1 and m.magic <= lim;
}

fn magicProofOk(m: qf.ConstDivMagic) bool {
    var D: u128 = undefined;
    var prod: u128 = undefined;
    switch (m.mode) {
        .zero => return false,
        .raw => {
            if (m.divisor_mag < 1 or m.divisor_mag > qf.MAX_MAGIC_DIVISOR_MAG) return false;
            D = @as(u128, m.divisor_mag);
            prod = NMAX_RAW * (D - 1);
        },
        .scaled => {
            if (m.unit < 1 or m.unit > qf.MAX_SCALED_UNIT) return false;
            if (m.divisor_mag != (m.unit << 32)) return false;
            D = @as(u128, m.unit);
            prod = NMAX_SCALED * (D - 1);
        },
    }
    const pow: u128 = @as(u128, 1) << @intCast(m.shift);
    if (!(prod < pow)) return false; // exactness condition
    if (m.magic < 1 or m.magic * D < pow) return false;
    if ((m.magic - 1) * D >= pow) return false; // M == ceil(pow/D)
    return magicWidthOk(m);
}

const ConstStats = struct {
    accepted: u64 = 0,
    width32: u64 = 0,
    width64: u64 = 0,
    width128: u64 = 0,
    build_fail: u64 = 0,
    proof_fail: u64 = 0,
    checks: u64 = 0,
};

fn coverOne(st: *Stats, cs: *ConstStats, d: i64) void {
    const m = qf.build_const_div_magic(d) orelse {
        cs.build_fail += 1;
        return;
    };
    cs.accepted += 1;
    switch (m.width_bits) {
        32 => cs.width32 += 1,
        64 => cs.width64 += 1,
        128 => cs.width128 += 1,
        else => cs.proof_fail += 1,
    }
    if (!magicProofOk(m)) cs.proof_fail += 1;
    const probes = [_]i64{
        0, 1, -1, std.math.minInt(i64), std.math.maxInt(i64),
        ONE, -ONE, d, -d, d + 1, -(d + 1),
    };
    for (probes) |a| {
        checkConst(st, a, m);
        cs.checks += 1;
    }
    const ud: u64 = @bitCast(d);
    var hv: u64 = ud *% 0x9E3779B97F4A7C15 +% 0x1234567;
    hv ^= hv >> 29;
    const a2: i64 = @bitCast(hv);
    checkConst(st, a2, m);
    cs.checks += 1;
}

fn nowNs() u64 {
    const linux = std.os.linux;
    var ts: linux.timespec = undefined;
    _ = linux.clock_gettime(linux.CLOCK.MONOTONIC, &ts);
    return @as(u64, @intCast(ts.sec)) * 1_000_000_000 + @as(u64, @intCast(ts.nsec));
}

const Cases = []const [2]i64;
const Fn = *const fn (Cases) i64;

noinline fn benchRefMul(c: Cases) i64 {
    var acc: i64 = 0;
    for (c) |p| acc ^= refMul(p[0], p[1]);
    return acc;
}
noinline fn benchOptMul(c: Cases) i64 {
    var acc: i64 = 0;
    for (c) |p| acc ^= optMul(p[0], p[1]);
    return acc;
}
noinline fn benchFastMul(c: Cases) i64 {
    var acc: i64 = 0;
    for (c) |p| acc ^= qf.mul_q32(p[0], p[1]);
    return acc;
}
noinline fn benchRefDiv(c: Cases) i64 {
    var acc: i64 = 0;
    for (c) |p| acc ^= refDiv(p[0], p[1]);
    return acc;
}
noinline fn benchOptDiv(c: Cases) i64 {
    var acc: i64 = 0;
    for (c) |p| acc ^= optDiv(p[0], p[1]);
    return acc;
}
noinline fn benchFastDiv(c: Cases) i64 {
    var acc: i64 = 0;
    for (c) |p| acc ^= qf.div_q32(p[0], p[1]);
    return acc;
}

// Mutable globals keep the constant-divisor reference from being folded
// into a compile-time constant comparison; the opt functions use comptime
// constants on purpose.
var bench_ref_scaled3_divisor: i64 = THREE_ONE;
var bench_ref_scaled1_divisor: i64 = ONE;
var bench_ref_raw3_divisor: i64 = 3;

noinline fn benchFastConstScaled3(c: Cases) i64 {
    const m = qf.build_const_div_magic(THREE_ONE).?;
    var acc: i64 = 0;
    for (c) |p| acc ^= qf.const_div_q32(p[0], m);
    return acc;
}
noinline fn benchRefConstScaled3(c: Cases) i64 {
    const b = bench_ref_scaled3_divisor;
    var acc: i64 = 0;
    for (c) |p| acc ^= refDiv(p[0], b);
    return acc;
}
noinline fn benchOptConstScaled3(c: Cases) i64 {
    var acc: i64 = 0;
    for (c) |p| acc ^= optConstScaled3One(p[0]);
    return acc;
}
noinline fn benchFastConstScaled1(c: Cases) i64 {
    const m = qf.build_const_div_magic(ONE).?;
    var acc: i64 = 0;
    for (c) |p| acc ^= qf.const_div_q32(p[0], m);
    return acc;
}
noinline fn benchRefConstScaled1(c: Cases) i64 {
    const b = bench_ref_scaled1_divisor;
    var acc: i64 = 0;
    for (c) |p| acc ^= refDiv(p[0], b);
    return acc;
}
noinline fn benchOptConstScaled1(c: Cases) i64 {
    var acc: i64 = 0;
    for (c) |p| acc ^= optConstScaled1One(p[0]);
    return acc;
}
noinline fn benchFastConstRaw3(c: Cases) i64 {
    const m = qf.build_const_div_magic(3).?;
    var acc: i64 = 0;
    for (c) |p| acc ^= qf.const_div_q32(p[0], m);
    return acc;
}
noinline fn benchRefConstRaw3(c: Cases) i64 {
    const b = bench_ref_raw3_divisor;
    var acc: i64 = 0;
    for (c) |p| acc ^= refDiv(p[0], b);
    return acc;
}
noinline fn benchOptConstRaw3(c: Cases) i64 {
    var acc: i64 = 0;
    for (c) |p| acc ^= optConstRaw3(p[0]);
    return acc;
}

fn runTriple(fa: Fn, fb: Fn, fc: Fn, cases: Cases, ta: []u64, tb: []u64, tc: []u64) void {
    var accum: i64 = 0;
    for (ta, tb, tc, 0..) |*pa, *pb, *pc, i| {
        const order = i % 3;
        if (order == 0) {
            const t0 = nowNs(); const a = fa(cases); const t1 = nowNs();
            const t2 = nowNs(); const b = fb(cases); const t3 = nowNs();
            const t4 = nowNs(); const c = fc(cases); const t5 = nowNs();
            pa.* = t1 - t0; pb.* = t3 - t2; pc.* = t5 - t4;
            accum ^= a ^ b ^ c;
        } else if (order == 1) {
            const t0 = nowNs(); const b = fb(cases); const t1 = nowNs();
            const t2 = nowNs(); const c = fc(cases); const t3 = nowNs();
            const t4 = nowNs(); const a = fa(cases); const t5 = nowNs();
            pb.* = t1 - t0; pc.* = t3 - t2; pa.* = t5 - t4;
            accum ^= a ^ b ^ c;
        } else {
            const t0 = nowNs(); const c = fc(cases); const t1 = nowNs();
            const t2 = nowNs(); const a = fa(cases); const t3 = nowNs();
            const t4 = nowNs(); const b = fb(cases); const t5 = nowNs();
            pc.* = t1 - t0; pa.* = t3 - t2; pb.* = t5 - t4;
            accum ^= a ^ b ^ c;
        }
    }
    std.mem.doNotOptimizeAway(accum);
}

fn medianRange(values: []u64, lo: *u64, hi: *u64) u64 {
    std.mem.sort(u64, values, {}, std.sort.asc(u64));
    lo.* = values[0];
    hi.* = values[values.len - 1];
    return values[values.len / 2];
}

fn reportPath(label: []const u8, fa: Fn, fb: Fn, fc: Fn, cases: Cases, arena: std.mem.Allocator) !void {
    const runs: usize = 3;
    const pairs: usize = 11;
    const n: usize = runs * pairs;
    const ta = try arena.alloc(u64, n);
    const tb = try arena.alloc(u64, n);
    const tc = try arena.alloc(u64, n);
    runTriple(fa, fb, fc, cases, ta, tb, tc);
    var alo: u64 = 0; var ahi: u64 = 0; var blo: u64 = 0; var bhi: u64 = 0; var clo: u64 = 0; var chi: u64 = 0;
    const am = medianRange(ta, &alo, &ahi);
    const bm = medianRange(tb, &blo, &bhi);
    const cm = medianRange(tc, &clo, &chi);
    const ops: f64 = @floatFromInt(cases.len);
    const fan: f64 = @floatFromInt(am);
    const fbn: f64 = @floatFromInt(bm);
    const fcn: f64 = @floatFromInt(cm);
    std.debug.print(
        "SPEED {s} runs={d} pairs_per_run={d} samples={d} iters={d} fast_med_ns={d} ref_med_ns={d} opt_med_ns={d} fast_ns_per_op={d:.2} ref_ns_per_op={d:.2} opt_ns_per_op={d:.2} ratio_ref={d:.2}x ratio_opt={d:.2}x fast_range_ns=[{d},{d}] ref_range_ns=[{d},{d}] opt_range_ns=[{d},{d}]\n",
        .{ label, runs, pairs, n, cases.len, am, bm, cm,
           fan / ops, fbn / ops, fcn / ops,
           fan / fbn, fan / fcn,
           alo, ahi, blo, bhi, clo, chi },
    );
}

pub fn main(init: std.process.Init) !void {
    const arena = init.arena.allocator();
    const args = try init.minimal.args.toSlice(arena);
    if (args.len > 1) {
        if (std.mem.eql(u8, args[1], "bad-shift")) probe_mode = .bad_shift
        else if (std.mem.eql(u8, args[1], "bad-magic")) probe_mode = .bad_magic
        else if (std.mem.eql(u8, args[1], "bad-carry")) probe_mode = .bad_carry;
    }
    if (probe_mode != .none) {
        std.debug.print("SABOTAGE landed: {s}\n", .{args[1]});
    }

    var st = Stats{};
    const edges = [_]i64{
        std.math.minInt(i64), std.math.minInt(i64) + 1,
        -std.math.maxInt(i64), -ONE, -ONE - 1, -THREE_ONE, -(1 << 40), -65536, -65535,
        -3, -2, -1, 0, 1, 2, 3, 65535, 65536, (1 << 31), -(1 << 31),
        ONE, ONE + 1, THREE_ONE, (1 << 40), MAX_SCALED_I, -MAX_SCALED_I,
        std.math.maxInt(i64) - 1, std.math.maxInt(i64),
    };

    // 1. fixed vector set: every edge pair for mul/div, plus explicit RNE ties.
    for (edges) |a| {
        for (edges) |b| {
            checkMul(&st, a, b);
            checkDiv(&st, a, b);
        }
    }
    const ties = [_][2]i64{
        .{ 1, 1 << 31 }, .{ 3, 1 << 31 }, .{ 5, 1 << 31 }, .{ -3, 1 << 31 }, .{ 3, -(1 << 31) },
        .{ 1, 2 * ONE }, .{ 3, 2 * ONE }, .{ -3, 2 * ONE }, .{ 3, -2 * ONE },
        .{ std.math.minInt(i64), -ONE }, .{ std.math.minInt(i64), ONE },
        .{ std.math.minInt(i64), -1 }, .{ std.math.minInt(i64), 1 },
        .{ std.math.minInt(i64), 3 }, .{ std.math.minInt(i64), -3 },
        .{ std.math.minInt(i64), THREE_ONE }, .{ std.math.minInt(i64), -THREE_ONE },
        .{ std.math.maxInt(i64), std.math.maxInt(i64) },
        .{ std.math.maxInt(i64), 2 }, .{ std.math.maxInt(i64), -2 },
        .{ 1, 3 }, .{ 1, ONE }, .{ 1, THREE_ONE }, .{ ONE, THREE_ONE },
        .{ 1, 0 }, .{ std.math.minInt(i64), 0 },
    };
    for (ties) |p| {
        checkMul(&st, p[0], p[1]);
        checkDiv(&st, p[0], p[1]);
    }
    const fixed_mul = st.mul_vec;
    const fixed_div = st.div_vec;

    // 2. randomized sweeps (fixed seed, full signed i64 raw range).
    const seed: u64 = 0xE103A5EED;
    const random_count: usize = 262144;
    var xs: u64 = seed;
    var i: usize = 0;
    while (i < random_count) : (i += 1) {
        xs ^= xs << 13;
        xs ^= xs >> 7;
        xs ^= xs << 17;
        const a: i64 = @bitCast(xs);
        xs ^= xs << 13;
        xs ^= xs >> 7;
        xs ^= xs << 17;
        var b: i64 = @bitCast(xs);
        if (b == 0) b = 1;
        checkMul(&st, a, b);
        checkDiv(&st, a, b);
    }
    const random_mul = st.mul_vec - fixed_mul;
    const random_div = st.div_vec - fixed_div;

    // 3. exhaustive reduced domain: all 65,536 16-bit patterns swizzled into
    // high and low halves of both operands (with sign bits varied).
    const domain: usize = 65536;
    var ex_i: usize = 0;
    while (ex_i < domain) : (ex_i += 1) {
        const v: u64 = @intCast(ex_i);
        const w: u64 = @intCast((ex_i * 40503 + 12345) & 0xFFFF);
        const sw_a: u64 = (v << 48) | (v << 32) | (v << 16) | v;
        const sw_b: u64 = (w << 48) | ((w ^ 0xFFFF) << 32) | ((w << 16) & 0xFFFF) | (w ^ 0xAAAA);
        const a: i64 = @bitCast(sw_a ^ (if ((ex_i & 1) == 1) (@as(u64, 1) << 63) else 0));
        const b: i64 = @bitCast(sw_b ^ (if ((ex_i & 2) == 2) (@as(u64, 1) << 63) else 0));
        checkMul(&st, a, b);
        checkDiv(&st, a, b);
    }
    const ex_mul = st.mul_vec - fixed_mul - random_mul;
    const ex_div = st.div_vec - fixed_div - random_div;

    // 4. constant-divisor coverage over the whole accepted set:
    //    raw 1..=65535 both signs AND Q32.32 k<<32 for k=1..=65535 both signs
    //    (includes 1<<32, 3<<32 and largest accepted 65535<<32).
    var cs = ConstStats{};
    var dpos: u64 = 1;
    while (dpos <= qf.MAX_MAGIC_DIVISOR_MAG) : (dpos += 1) {
        coverOne(&st, &cs, @intCast(dpos));
        coverOne(&st, &cs, -@as(i64, @intCast(dpos)));
    }
    var kpos: u64 = 1;
    while (kpos <= qf.MAX_SCALED_UNIT) : (kpos += 1) {
        const d: i64 = @intCast(kpos << 32);
        coverOne(&st, &cs, d);
        coverOne(&st, &cs, -d);
    }

    // Width widening explicitly: raw 3 needs 128 bits; scaled 3<<32 needs 64.
    const widen_raw_ok = qf.build_const_div_magic_max_width(3, 32) == null and
        qf.build_const_div_magic_max_width(3, 64) == null and
        qf.build_const_div_magic(3) != null;
    const widen_scaled_ok = qf.build_const_div_magic_max_width(THREE_ONE, 32) == null and
        qf.build_const_div_magic_max_width(THREE_ONE, 64) != null;
    const m_one = qf.build_const_div_magic(ONE);
    const m_three = qf.build_const_div_magic(THREE_ONE);
    const m_max = qf.build_const_div_magic(MAX_SCALED_I);
    const zero_m = qf.build_const_div_magic(0);
    const rejected_hi = qf.build_const_div_magic(qf.MAX_MAGIC_DIVISOR_MAG + 1) == null and
        qf.build_const_div_magic(-@as(i64, @intCast(qf.MAX_MAGIC_DIVISOR_MAG + 1))) == null and
        qf.build_const_div_magic(@as(i64, 65536) << 32) == null and
        qf.build_const_div_magic(MAX_SCALED_I + 1) == null;
    var edge_fail: u64 = 0;
    if (!widen_raw_ok) edge_fail += 1;
    if (!widen_scaled_ok) edge_fail += 1;
    if (m_one == null or m_one.?.mode != .scaled or m_one.?.unit != 1 or m_one.?.width_bits != 32) edge_fail += 1;
    if (m_three == null or m_three.?.mode != .scaled or m_three.?.unit != 3 or m_three.?.width_bits != 64) edge_fail += 1;
    if (m_max == null or m_max.?.mode != .scaled or m_max.?.unit != qf.MAX_SCALED_UNIT or m_max.?.width_bits != 64) edge_fail += 1;
    if (!rejected_hi) edge_fail += 1;
    if (zero_m) |zm| {
        if (zm.mode != .zero or qf.const_div_q32(std.math.minInt(i64), zm) != 0 or
            qf.const_div_q32(123456789, zm) != 0) edge_fail += 1;
    } else edge_fail += 1;
    // explicit hard-case booleans
    if (qf.div_q32(12345, 0) != 0) edge_fail += 1;
    if (qf.div_q32(std.math.minInt(i64), ONE) != std.math.minInt(i64)) edge_fail += 1;
    if (qf.div_q32(std.math.minInt(i64), -ONE) != std.math.maxInt(i64)) edge_fail += 1;
    if (qf.mul_q32(std.math.minInt(i64), -ONE) != std.math.maxInt(i64)) edge_fail += 1;
    if (qf.div_q32(1, 3) != refDiv(1, 3)) edge_fail += 1;
    if (m_three) |mt| {
        if (qf.const_div_q32(std.math.minInt(i64), mt) != refDiv(std.math.minInt(i64), THREE_ONE)) edge_fail += 1;
        if (qf.const_div_q32(-MAX_SCALED_I, mt) != refDiv(-MAX_SCALED_I, THREE_ONE)) edge_fail += 1;
    } else edge_fail += 1;

    std.debug.print("E10.3a ROUNDING round-to-nearest-even (RNE) on magnitude\n", .{});
    std.debug.print("FIXED vectors_mul={d} vectors_div={d} mismatches={d}\n", .{ fixed_mul, fixed_div, st.mismatches });
    std.debug.print("RANDOM seed=0x{x} count_mul={d} count_div={d} mismatches={d}\n", .{ seed, random_mul, random_div, st.mismatches });
    std.debug.print("EXHAUSTIVE domain_pairs={d} count_mul={d} count_div={d} mismatches={d}\n", .{ domain, ex_mul, ex_div, st.mismatches });
    std.debug.print("CONST_DIV accepted_range=raw:1..=65535,unscaled_shift32:1..=65535 accepted_divisors={d} width32={d} width64={d} width128={d} build_fail={d} proof_fail={d} bit_checks={d} widening_raw_ok={} widening_scaled_ok={} rejected_outside_range={} includes_1_0={} includes_3_0={} largest_accepted={d}\n", .{ cs.accepted, cs.width32, cs.width64, cs.width128, cs.build_fail, cs.proof_fail, cs.checks, widen_raw_ok, widen_scaled_ok, rejected_hi, m_one != null, m_three != null, MAX_SCALED_I });
    std.debug.print("EDGE cases_fail={d} total_mul_checks={d} total_div_checks={d} total_mismatches={d}\n", .{ edge_fail, st.mul_vec, st.div_vec, st.mismatches });
    if (st.mismatches != 0 or cs.build_fail != 0 or cs.proof_fail != 0 or edge_fail != 0) {
        if (st.mismatches != 0) {
            std.debug.print("FIRST_MISMATCH op={d} a={d} b={d} got={d} ref={d}\n", .{ st.first_op, st.first_a, st.first_b, st.first_got, st.first_ref });
        }
        std.debug.print("E10.3A_FAIL mismatches={d} proof_fail={d} edge_fail={d}\n", .{ st.mismatches, cs.proof_fail, edge_fail });
        std.process.exit(1);
    }
    if (probe_mode != .none) {
        std.debug.print("SABOTAGE_MISSED: {s} did not produce a mismatch\n", .{args[1]});
        std.process.exit(2);
    }

    // 5. speed: same machine, 3 runs x 11 interleaved triples, median and range.
    const bench_n: usize = 131072;
    const cases = try arena.alloc([2]i64, bench_n);
    var bx: u64 = 0xD1B54A32D192ED03;
    for (cases) |*c| {
        bx ^= bx << 13; bx ^= bx >> 7; bx ^= bx << 17;
        const a: i64 = @bitCast(bx);
        bx ^= bx << 13; bx ^= bx >> 7; bx ^= bx << 17;
        var b: i64 = @bitCast(bx);
        if (b == 0) b = 1;
        c.* = .{ a, b };
    }
    const cases_small = try arena.alloc([2]i64, bench_n);
    var sx: u64 = 0x94D049BB133111EB;
    for (cases_small) |*c| {
        sx ^= sx << 13; sx ^= sx >> 7; sx ^= sx << 17;
        const a: i64 = @bitCast(sx & 0xFFFF_FFFF);
        sx ^= sx << 13; sx ^= sx >> 7; sx ^= sx << 17;
        var b: i64 = @bitCast(sx);
        if (b == 0) b = 1;
        c.* = .{ a, b };
    }

    std.debug.print("SPEED release=ReleaseFast runs=3 pairs_per_run=11 samples=33 iters={d} same_machine=yes\n", .{bench_n});
    try reportPath("mul", benchFastMul, benchRefMul, benchOptMul, cases, arena);
    try reportPath("div_full", benchFastDiv, benchRefDiv, benchOptDiv, cases, arena);
    try reportPath("div_small", benchFastDiv, benchRefDiv, benchOptDiv, cases_small, arena);
    try reportPath("const_scaled3", benchFastConstScaled3, benchRefConstScaled3, benchOptConstScaled3, cases, arena);
    try reportPath("const_scaled1", benchFastConstScaled1, benchRefConstScaled1, benchOptConstScaled1, cases, arena);
    try reportPath("const_raw3", benchFastConstRaw3, benchRefConstRaw3, benchOptConstRaw3, cases, arena);
    std.debug.print("E10.3A_OK\n", .{});
}
