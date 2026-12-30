//! Slice E10.3a test/probe for the opt-in q32_fast library.
//!
//! The widening reference lives ONLY in this test file. It uses i128/u128
//! widening and one round-to-nearest-even (RNE) step on the magnitude, the
//! same rounding rule as the shipped opt-in library.
//!
//! Usage: q32_fast_probe [bad-shift|bad-magic]
//! Prints measured counts and speed; exits 0 only when all checks match.

const std = @import("std");
const qf = @import("q32_fast.zig");

const ONE: i64 = 1 << 32;
const NMAX: u128 = @as(u128, 1) << 95;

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

fn checkMul(st: *Stats, a: i64, b: i64) void {
    st.mul_vec += 1;
    const got = qf.mul_q32(a, b);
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
    const got = qf.const_div_q32(a, m);
    const want = refDiv(a, m.divisor);
    if (got != want) recordMismatch(st, 2, a, m.divisor, got, want);
}

fn magicProofOk(D: u64, m: qf.ConstDivMagic) bool {
    if (m.kind != .general or m.divisor_mag != D) return false;
    const prod: u128 = NMAX * @as(u128, D - 1);
    const pow: u128 = @as(u128, 1) << @intCast(m.shift);
    if (!(prod < pow)) return false; // exactness condition
    const D128: u128 = @as(u128, D);
    if (m.magic < 1 or m.magic * D128 < pow) return false;
    if ((m.magic - 1) * D128 >= pow) return false; // M == ceil(pow/D)
    const lim: u128 = switch (m.width_bits) {
        32 => std.math.maxInt(u32),
        64 => std.math.maxInt(u64),
        128 => std.math.maxInt(u128),
        else => return false,
    };
    if (m.magic > lim) return false;
    return true;
}

fn nowNs() u64 {
    const linux = std.os.linux;
    var ts: linux.timespec = undefined;
    _ = linux.clock_gettime(linux.CLOCK.MONOTONIC, &ts);
    return @as(u64, @intCast(ts.sec)) * 1_000_000_000 + @as(u64, @intCast(ts.nsec));
}

noinline fn benchRefMul(cases: []const [2]i64) i64 {
    var acc: i64 = 0;
    for (cases) |c| acc ^= refMul(c[0], c[1]);
    return acc;
}
noinline fn benchFastMul(cases: []const [2]i64) i64 {
    var acc: i64 = 0;
    for (cases) |c| acc ^= qf.mul_q32(c[0], c[1]);
    return acc;
}
noinline fn benchRefDiv(cases: []const [2]i64) i64 {
    var acc: i64 = 0;
    for (cases) |c| acc ^= refDiv(c[0], c[1]);
    return acc;
}
noinline fn benchFastDiv(cases: []const [2]i64) i64 {
    var acc: i64 = 0;
    for (cases) |c| acc ^= qf.div_q32(c[0], c[1]);
    return acc;
}
noinline fn benchConstDiv(cases: []const [2]i64, m: qf.ConstDivMagic) i64 {
    var acc: i64 = 0;
    for (cases) |c| acc ^= qf.const_div_q32(c[0], m);
    return acc;
}

fn runPair(fast_fn: *const fn ([]const [2]i64) i64,
           ref_fn: *const fn ([]const [2]i64) i64,
           cases: []const [2]i64, out_fast: []u64, out_ref: []u64) void {
    var f: i64 = 0;
    var r: i64 = 0;
    for (out_fast, out_ref, 0..) |*of, *orr, i| {
        if (i % 2 == 0) {
            const t0 = nowNs();
            f = fast_fn(cases);
            const t1 = nowNs();
            const t2 = nowNs();
            r = ref_fn(cases);
            const t3 = nowNs();
            of.* = t1 - t0;
            orr.* = t3 - t2;
        } else {
            const t2 = nowNs();
            r = ref_fn(cases);
            const t3 = nowNs();
            const t0 = nowNs();
            f = fast_fn(cases);
            const t1 = nowNs();
            of.* = t1 - t0;
            orr.* = t3 - t2;
        }
    }
    std.mem.doNotOptimizeAway(f ^ r);
}

fn median(values: []u64) u64 {
    const tmp = values;
    std.mem.sort(u64, tmp, {}, std.sort.asc(u64));
    return tmp[tmp.len / 2];
}

pub fn main(init: std.process.Init) !void {
    const arena = init.arena.allocator();
    const args = try init.minimal.args.toSlice(arena);
    var sabotage: qf.Sabotage = .none;
    if (args.len > 1) {
        if (std.mem.eql(u8, args[1], "bad-shift")) sabotage = .bad_shift
        else if (std.mem.eql(u8, args[1], "bad-magic")) sabotage = .bad_magic;
    }
    qf.sabotage_mode = sabotage;
    if (sabotage != .none) {
        std.debug.print("SABOTAGE landed: {s}\n", .{args[1]});
    }

    var st = Stats{};
    const edges = [_]i64{
        std.math.minInt(i64), std.math.minInt(i64) + 1,
        -std.math.maxInt(i64), -ONE, -ONE - 1, -(1 << 40), -65536, -65535,
        -3, -2, -1, 0, 1, 2, 3, 65535, 65536, (1 << 31), -(1 << 31),
        ONE, ONE + 1, (1 << 40), std.math.maxInt(i64) - 1, std.math.maxInt(i64),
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
        .{ std.math.maxInt(i64), std.math.maxInt(i64) },
        .{ std.math.maxInt(i64), 2 }, .{ std.math.maxInt(i64), -2 },
        .{ 1, 3 }, .{ 1, ONE }, .{ ONE, 3 * ONE }, .{ 1, 0 }, .{ std.math.minInt(i64), 0 },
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

    // 4. constant-divisor coverage over the whole accepted range 1..=65535
    // (both signs), plus exact magic proof check for every accepted divisor.
    var magic_build_fail: u64 = 0;
    var magic_proof_fail: u64 = 0;
    var width32: u64 = 0;
    var width64: u64 = 0;
    var width128: u64 = 0;
    var accepted_divisors: u64 = 0;
    var const_checks: u64 = 0;
    var dpos: u64 = 1;
    while (dpos <= qf.MAX_MAGIC_DIVISOR_MAG) : (dpos += 1) {
        for ([_]bool{ false, true }) |neg_d| {
            const d: i64 = if (neg_d) -@as(i64, @intCast(dpos)) else @as(i64, @intCast(dpos));
            const m = qf.build_const_div_magic(d) orelse {
                magic_build_fail += 1;
                continue;
            };
            accepted_divisors += 1;
            switch (m.width_bits) {
                32 => width32 += 1,
                64 => width64 += 1,
                128 => width128 += 1,
                else => magic_proof_fail += 1,
            }
            if (!magicProofOk(dpos, m)) magic_proof_fail += 1;
            // bit-exact tests for each accepted divisor across the domain edges
            // and a divisor-derived pseudo-random numerator.
            const probes = [_]i64{
                0, 1, -1, std.math.minInt(i64), std.math.maxInt(i64),
                ONE, -ONE, d, -d, d + 1, -(d + 1),
            };
            for (probes) |a| {
                checkConst(&st, a, m);
                const_checks += 1;
            }
            var hv: u64 = @as(u64, @intCast(dpos)) *% 0x9E3779B97F4A7C15 + 0x1234567;
            hv ^= hv >> 29;
            const a2: i64 = @bitCast(hv);
            checkConst(&st, a2, m);
            const_checks += 1;
        }
    }
    // Width widening explicitly: 32-bit and 64-bit must be rejected before
    // 128-bit accepts divisor 3.
    const widen_ok = qf.build_const_div_magic_max_width(3, 32) == null and
        qf.build_const_div_magic_max_width(3, 64) == null and
        qf.build_const_div_magic(3) != null;
    const zero_m = qf.build_const_div_magic(0);
    const rejected_hi = qf.build_const_div_magic(qf.MAX_MAGIC_DIVISOR_MAG + 1) == null and
        qf.build_const_div_magic(-@as(i64, @intCast(qf.MAX_MAGIC_DIVISOR_MAG + 1))) == null;
    var edge_fail: u64 = 0;
    if (!widen_ok) edge_fail += 1;
    if (!rejected_hi) edge_fail += 1;
    if (zero_m) |zm| {
        if (zm.kind != .zero or qf.const_div_q32(std.math.minInt(i64), zm) != 0 or
            qf.const_div_q32(123456789, zm) != 0) edge_fail += 1;
    } else edge_fail += 1;
    // explicit hard-case booleans
    if (qf.div_q32(12345, 0) != 0) edge_fail += 1;
    if (qf.div_q32(std.math.minInt(i64), ONE) != std.math.minInt(i64)) edge_fail += 1;
    if (qf.div_q32(std.math.minInt(i64), -ONE) != std.math.maxInt(i64)) edge_fail += 1;
    if (qf.mul_q32(std.math.minInt(i64), -ONE) != std.math.maxInt(i64)) edge_fail += 1;
    if (qf.div_q32(1, 3) != refDiv(1, 3)) edge_fail += 1;

    std.debug.print("E10.3a ROUNDING round-to-nearest-even (RNE) on magnitude\n", .{});
    std.debug.print("FIXED vectors_mul={d} vectors_div={d} mismatches={d}\n", .{ fixed_mul, fixed_div, st.mismatches });
    std.debug.print("RANDOM seed=0x{x} count_mul={d} count_div={d} mismatches={d}\n", .{ seed, random_mul, random_div, st.mismatches });
    std.debug.print("EXHAUSTIVE domain_pairs={d} count_mul={d} count_div={d} mismatches={d}\n", .{ domain, ex_mul, ex_div, st.mismatches });
    std.debug.print("CONST_DIV accepted_range=1..=65535 accepted_divisors={d} width32={d} width64={d} width128={d} build_fail={d} proof_fail={d} bit_checks={d} widening_ok={} rejected_outside_range={}\n", .{ accepted_divisors, width32, width64, width128, magic_build_fail, magic_proof_fail, const_checks, widen_ok, rejected_hi });
    std.debug.print("EDGE cases_fail={d} total_mul_checks={d} total_div_checks={d} total_mismatches={d}\n", .{ edge_fail, st.mul_vec, st.div_vec, st.mismatches });
    if (st.mismatches != 0 or magic_build_fail != 0 or magic_proof_fail != 0 or edge_fail != 0) {
        if (st.mismatches != 0) {
            std.debug.print("FIRST_MISMATCH op={d} a={d} b={d} got={d} ref={d}\n", .{ st.first_op, st.first_a, st.first_b, st.first_got, st.first_ref });
        }
        std.debug.print("E10.3A_FAIL mismatches={d} proof_fail={d} edge_fail={d}\n", .{ st.mismatches, magic_proof_fail, edge_fail });
        std.process.exit(1);
    }
    if (sabotage != .none) {
        std.debug.print("SABOTAGE_MISSED: {s} did not produce a mismatch\n", .{args[1]});
        std.process.exit(2);
    }

    // 5. speed: same machine, repeated interleaved pairs, full signed range.
    const bench_n: usize = 131072;
    const pairs_n: usize = 5;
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
        const a: i64 = @bitCast(sx & 0xFFFF_FFFF); // numerator fits u64 fast path
        sx ^= sx << 13; sx ^= sx >> 7; sx ^= sx << 17;
        var b: i64 = @bitCast(sx);
        if (b == 0) b = 1;
        c.* = .{ a, b };
    }
    const m3 = qf.build_const_div_magic(3).?;

    const fast_mul_ns = try arena.alloc(u64, pairs_n);
    const ref_mul_ns = try arena.alloc(u64, pairs_n);
    runPair(benchFastMul, benchRefMul, cases, fast_mul_ns, ref_mul_ns);
    const fast_div_ns = try arena.alloc(u64, pairs_n);
    const ref_div_ns = try arena.alloc(u64, pairs_n);
    runPair(benchFastDiv, benchRefDiv, cases, fast_div_ns, ref_div_ns);
    const fast_small_ns = try arena.alloc(u64, pairs_n);
    const ref_small_ns = try arena.alloc(u64, pairs_n);
    runPair(benchFastDiv, benchRefDiv, cases_small, fast_small_ns, ref_small_ns);
    const const_ns = try arena.alloc(u64, pairs_n);
    const ref_const_ns = try arena.alloc(u64, pairs_n);
    // const path against refDiv for fixed divisor 3
    var acc_c: i64 = 0;
    var acc_r: i64 = 0;
    for (0..pairs_n) |pi| {
        const t0 = nowNs();
        acc_c = benchConstDiv(cases, m3);
        const t1 = nowNs();
        const t2 = nowNs();
        // reference with divisor 3 on the same cases
        var acc: i64 = 0;
        for (cases) |c| acc ^= refDiv(c[0], 3);
        acc_r = acc;
        const t3 = nowNs();
        const_ns[pi] = t1 - t0;
        ref_const_ns[pi] = t3 - t2;
    }
    std.mem.doNotOptimizeAway(acc_c ^ acc_r);

    const fm = median(fast_mul_ns);
    const rm = median(ref_mul_ns);
    const fd = median(fast_div_ns);
    const rd = median(ref_div_ns);
    const fs = median(fast_small_ns);
    const rs = median(ref_small_ns);
    const cm = median(const_ns);
    const cr = median(ref_const_ns);
    std.debug.print("SPEED release=ReleaseFast pairs={d} iters={d} same_machine=yes\n", .{ pairs_n, bench_n });
    std.debug.print("SPEED mul fast_med_ns={d} ref_med_ns={d} fast_ns_per_op={d:.2} ref_ns_per_op={d:.2} ratio={d:.2}x\n", .{ fm, rm, @as(f64, @floatFromInt(fm)) / bench_n, @as(f64, @floatFromInt(rm)) / bench_n, @as(f64, @floatFromInt(fm)) / @as(f64, @floatFromInt(rm)) });
    std.debug.print("SPEED div_full fast_med_ns={d} ref_med_ns={d} fast_ns_per_op={d:.2} ref_ns_per_op={d:.2} ratio={d:.2}x\n", .{ fd, rd, @as(f64, @floatFromInt(fd)) / bench_n, @as(f64, @floatFromInt(rd)) / bench_n, @as(f64, @floatFromInt(fd)) / @as(f64, @floatFromInt(rd)) });
    std.debug.print("SPEED div_small fast_med_ns={d} ref_med_ns={d} fast_ns_per_op={d:.2} ref_ns_per_op={d:.2} ratio={d:.2}x\n", .{ fs, rs, @as(f64, @floatFromInt(fs)) / bench_n, @as(f64, @floatFromInt(rs)) / bench_n, @as(f64, @floatFromInt(fs)) / @as(f64, @floatFromInt(rs)) });
    std.debug.print("SPEED const_div3_magic_med_ns={d} const_ref_med_ns={d} magic_ns_per_op={d:.2} ref_ns_per_op={d:.2} ratio={d:.2}x\n", .{ cm, cr, @as(f64, @floatFromInt(cm)) / bench_n, @as(f64, @floatFromInt(cr)) / bench_n, @as(f64, @floatFromInt(cm)) / @as(f64, @floatFromInt(cr)) });
    std.debug.print("E10.3A_OK\n", .{});
}
