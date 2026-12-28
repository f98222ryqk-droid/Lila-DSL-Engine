//! F2 — bit-exact f64 sin/cos/tan kernels (raw binary64 bits in/out).
//!
//! Only locked IEEE +, -, * (and FMA through `ff.fmaRaw64`, whose @mulAdd
//! lives in ffast.zig per scripts/test_fp_rules.sh), comparisons and integer
//! bit work are used. No std.math, no libm, no host intrinsics, no mutable
//! state. Hard arguments use an exact Payne–Hanek reduction with an embedded
//! 2048-bit 2/pi table; small arguments use a double-double Cody–Waite
//! reduction. Polynomials are Taylor series evaluated in double-double.
//! Every NaN result is canonical 0x7FF8000000000000.

const ff = @import("ffast.zig");

const CANON_NAN: u64 = 0x7FF8_0000_0000_0000;
const SIGN_BIT: u64 = 0x8000_0000_0000_0000;
const EXP_MASK: u64 = 0x7FF0_0000_0000_0000;
const FRAC_MASK: u64 = 0x000F_FFFF_FFFF_FFFF;
const INF_BITS: u64 = 0x7FF0_0000_0000_0000;

const HALF: f64 = @bitCast(@as(u64, 0x3FE0_0000_0000_0000)); // 0.5
const ONE: f64 = @bitCast(@as(u64, 0x3FF0_0000_0000_0000)); // 1.0
const TWO: f64 = @bitCast(@as(u64, 0x4000_0000_0000_0000)); // 2.0
const TWO_M53: f64 = @bitCast(@as(u64, 0x3CA0_0000_0000_0000)); // 2^-53
const TWO_M106: f64 = @bitCast(@as(u64, 0x3950_0000_0000_0000)); // 2^-106
const TWO_M1022: f64 = @bitCast(@as(u64, 0x0010_0000_0000_0000)); // 2^-1022

// ---- double-double arithmetic (two f64s, ~106 bits) -------------------------

const DD = struct { hi: f64, lo: f64 };

inline fn ddOf(x: f64) DD {
    return .{ .hi = x, .lo = 0.0 };
}

inline fn twoSum(a: f64, b: f64) DD {
    const s = a + b;
    const bb = s - a;
    const e = (a - (s - bb)) + (b - bb);
    return .{ .hi = s, .lo = e };
}

inline fn quickTwoSum(a: f64, b: f64) DD {
    const s = a + b;
    const e = b - (s - a);
    return .{ .hi = s, .lo = e };
}

inline fn twoProd(a: f64, b: f64) DD {
    const p = a * b;
    const e = ff.fmaRaw64(a, b, -p);
    return .{ .hi = p, .lo = e };
}

inline fn ddAdd(a: DD, b: DD) DD {
    const s = twoSum(a.hi, b.hi);
    return quickTwoSum(s.hi, s.lo + a.lo + b.lo);
}

inline fn ddSub(a: DD, b: DD) DD {
    return ddAdd(a, .{ .hi = -b.hi, .lo = -b.lo });
}

inline fn ddMul(a: DD, b: DD) DD {
    const p = twoProd(a.hi, b.hi);
    return quickTwoSum(p.hi, p.lo + a.hi * b.lo + a.lo * b.hi + a.lo * b.lo);
}

inline fn ddMulF(a: DD, b: f64) DD {
    const p = twoProd(a.hi, b);
    return quickTwoSum(p.hi, p.lo + a.lo * b);
}

inline fn ddNeg(a: DD) DD {
    return .{ .hi = -a.hi, .lo = -a.lo };
}

// Reciprocal without `/`: a bit-pattern seed plus Newton steps using only
// multiplies and FMA. Used by DD division (tan and the ddDiv helper).
inline fn recipF64(b: f64) f64 {
    const bb: u64 = @bitCast(b);
    const sign = bb & SIGN_BIT;
    const ab: u64 = bb & ~SIGN_BIT;
    // seed for normal b: 2*1.0_bits - bits(|b|) (exact at powers of two), sign kept
    var r: f64 = @bitCast((@as(u64, 0x7FE0_0000_0000_0000) -% ab) | sign);
    var i: usize = 0;
    while (i < 6) : (i += 1) {
        r = r * ff.fmaRaw64(-b, r, TWO);
    }
    return r;
}

inline fn ddDiv(a: DD, b: DD) DD {
    const q1 = a.hi / b.hi;
    var r = ddSub(a, ddMulF(b, q1));
    const q2 = r.hi / b.hi;
    var q = quickTwoSum(q1, q2);
    r = ddSub(r, ddMulF(b, q2));
    const q3 = r.hi / b.hi;
    q = ddAdd(q, ddOf(q3));
    return q;
}

inline fn ddToF64(a: DD) f64 {
    return a.hi + a.lo;
}

// ---- constants (hi/lo splits computed offline with mpmath) ------------------

const INV_PIO2: DD = .{
    .hi = @bitCast(@as(u64, 0x3FE4_5F30_6DC9_C883)),
    .lo = @bitCast(@as(u64, 0xBC86_B01E_C541_7056)),
};
const PIO2: DD = .{
    .hi = @bitCast(@as(u64, 0x3FF9_21FB_5444_2D18)),
    .lo = @bitCast(@as(u64, 0x3C91_A626_3314_5C07)),
};

// F2a table-based reduction: pi/2 split into exact-product f64 chunks.
// Small band |x| < 8: k < 8, 50-bit chunks -> k*C is exact in binary64;
// 3 chunks give ~150 bits. Medium band |x| < 2^20: k < 2^20, 33-bit chunks
// -> k*C exact; 5 chunks give ~165 bits. Successive subtraction keeps the
// running residual small and exact in double-double.
const PIO2_SMALL = [3]f64{
    @bitCast(@as(u64, 0x3FF921FB54442D18)),
    @bitCast(@as(u64, 0x3C91A62633145C00)),
    @bitCast(@as(u64, 0x397B839A252049C0)),
};
const PIO2_MED = [5]f64{
    @bitCast(@as(u64, 0x3FF921FB54400000)),
    @bitCast(@as(u64, 0x3DD0B4611A600000)),
    @bitCast(@as(u64, 0x3BA3198A2E000000)),
    @bitCast(@as(u64, 0x397B839A25200000)),
    @bitCast(@as(u64, 0x3712704453300000)),
};

// Minimax polynomials on t = r^2 in [0,(pi/4)^2], coeffs descending; sin = r*P(t), cos = Q(t).
// Chebyshev fit error: sin 8.1e-25, cos 1.5e-23 (double-double evaluation).
const SIN_C0: DD = .{ .hi = @bitCast(@as(u64, 0x3CE91E5D3FF5106B)), .lo = @bitCast(@as(u64, 0x393AC4E288EBFCBA)) }; // 2.788725958994694792063161e-15
const SIN_C1: DD = .{ .hi = @bitCast(@as(u64, 0xBD6AE7B75B7F3EA8)), .lo = @bitCast(@as(u64, 0xB9F0B38022CB4CFC)) }; // -7.646901156604027902274929e-13
const SIN_C2: DD = .{ .hi = @bitCast(@as(u64, 0x3DE61245EDEB306A)), .lo = @bitCast(@as(u64, 0xBA8E246D33F319C3)) }; // 1.605904220014443576389695e-10
const SIN_C3: DD = .{ .hi = @bitCast(@as(u64, 0xBE5AE64567D9D7A9)), .lo = @bitCast(@as(u64, 0x3AD6D08D77A8A82E)) }; // -2.505210837949450639169662e-8
const SIN_C4: DD = .{ .hi = @bitCast(@as(u64, 0x3EC71DE3A556BB7E)), .lo = @bitCast(@as(u64, 0xBB57F85A6883B9FE)) }; // 0.000002755731922397319469396619
const SIN_C5: DD = .{ .hi = @bitCast(@as(u64, 0xBF2A01A01A01A014)), .lo = @bitCast(@as(u64, 0xBBC8E5FC0741D4E2)) }; // -0.000198412698412698260440864
const SIN_C6: DD = .{ .hi = @bitCast(@as(u64, 0x3F81111111111111)), .lo = @bitCast(@as(u64, 0x3BFF6EFC7312D15D)) }; // 0.008333333333333333324186076
const SIN_C7: DD = .{ .hi = @bitCast(@as(u64, 0xBFC5555555555555)), .lo = @bitCast(@as(u64, 0xBC6555355C174B5E)) }; // -0.1666666666666666666664551
const SIN_C8: DD = .{ .hi = @bitCast(@as(u64, 0x3FF0000000000000)), .lo = @bitCast(@as(u64, 0xBAEF2AB40979393E)) }; // 0.9999999999999999999999992
const COS_C0: DD = .{ .hi = @bitCast(@as(u64, 0x3D2AA9BC439AE3A9)), .lo = @bitCast(@as(u64, 0xB9B0997B7EB7F0C8)) }; // 4.736305380233915997055079e-14
const COS_C1: DD = .{ .hi = @bitCast(@as(u64, 0xBDA9392CCCC6BE36)), .lo = @bitCast(@as(u64, 0x3A173808CDFE0A2E)) }; // -1.147024697381300361572167e-11
const COS_C2: DD = .{ .hi = @bitCast(@as(u64, 0x3E21EED8C32F1021)), .lo = @bitCast(@as(u64, 0x3AC6A6D93CC4759E)) }; // 2.08767538800613743545352e-9
const COS_C3: DD = .{ .hi = @bitCast(@as(u64, 0xBE927E4FB7581302)), .lo = @bitCast(@as(u64, 0x3B3BF7D7029C75D0)) }; // -0.0000002755731921269344387984746
const COS_C4: DD = .{ .hi = @bitCast(@as(u64, 0x3EFA01A01A01844F)), .lo = @bitCast(@as(u64, 0x3B77E8CA6BEA1A9D)) }; // 0.00002480158730156319532454825
const COS_C5: DD = .{ .hi = @bitCast(@as(u64, 0xBF56C16C16C16C09)), .lo = @bitCast(@as(u64, 0xBBFB1AF952DD6449)) }; // -0.001388888888888885997964801
const COS_C6: DD = .{ .hi = @bitCast(@as(u64, 0x3FA5555555555555)), .lo = @bitCast(@as(u64, 0x3C43BB3F73075315)) }; // 0.04166666666666666649298871
const COS_C7: DD = .{ .hi = @bitCast(@as(u64, 0xBFE0000000000000)), .lo = @bitCast(@as(u64, 0x3BB2F89C4A3BDF58)) }; // -0.4999999999999999999959827
const COS_C8: DD = .{ .hi = @bitCast(@as(u64, 0x3FF0000000000000)), .lo = @bitCast(@as(u64, 0xBB327E0F01AD9E34)) }; // 0.9999999999999999999999847

// floor((2/pi) * 2^2048), little-endian u64 limbs (mpmath, 900 dps).
const TWO_OVER_PI_LIMBS = [_]u64{
    0x9F3A1F35CAF27F1D, 0xC33D26EF6B1E5EF8, 0x32C2DE4F98327DBB, 0xA5FF07053F7E33E8,
    0xDDAF44D15719053E, 0x8359C4768B961CA6, 0x19C367CDDCE8092A, 0x60E27BC08C6B47C4,
    0x06061556CA73A8C9, 0x8DFFD8804D732731, 0x6599855F14A06840, 0xA9E391615EE61B08,
    0xF0CFBC209AF4361D, 0x56033046FC7B6BAB, 0x6BFB5FB11F8D5D08, 0x3D0739F78A5292EA,
    0x7527BAC7EBE5F17B, 0x4F463F669E5FEA2D, 0x6D367ECF27CB09B7, 0xEF2F118B5A0A6D1F,
    0x1FF897FFDE05980F, 0x9C845F8BBDF9283B, 0x3991D639835339F4, 0xE99C7026B45F7E41,
    0xE88235F52EBB4484, 0xFE1DEB1CB129A73E, 0x06492EEA09D1921C, 0xB7246E3A424DD2E0,
    0xFE5163ABDEBBC561, 0xDB6295993C439041, 0xFC2757D1F534DDC0, 0xA2F9836E4E441529,
};
const PH_BITS: i32 = 2048;
const PH_LIMBS: usize = 32;

// ---- tiny integer helpers (no libm) ----------------------------------------

inline fn roundNearestPosI64(x: f64) i64 {
    // x >= 0, finite, used only for |x| < 2^20.
    if (x < HALF) return 0;
    const b: u64 = @bitCast(x);
    const e: i32 = @as(i32, @intCast((b >> 52) & 0x7FF)) - 1023;
    const m: u64 = (@as(u64, 1) << 52) | (b & FRAC_MASK);
    if (e >= 52) {
        return @intCast(m << @intCast(e - 52));
    }
    if (e >= 0) {
        const shift: u6 = @intCast(52 - e);
        const intpart: u64 = m >> shift;
        const rem: u64 = m & ((@as(u64, 1) << shift) - 1);
        const half: u64 = @as(u64, 1) << (shift - 1);
        return @intCast(if (rem >= half) intpart + 1 else intpart);
    }
    return 1; // e == -1: 0.5 <= x < 1
}

inline fn getBit(limbs: []const u64, idx: i32) u64 {
    if (idx < 0 or idx >= @as(i32, @intCast((PH_LIMBS + 1) * 64))) return 0;
    const u: usize = @intCast(idx);
    return (limbs[u >> 6] >> @intCast(u & 63)) & 1;
}

const Reduced = struct { r: DD, q: u2 };

inline fn reduceFast(ax: f64) Reduced {
    const k: i64 = roundNearestPosI64(ax * INV_PIO2.hi);
    const kf: f64 = @floatFromInt(k);
    var r = ddOf(ax);
    if (ax < 8.0) {
        inline for (PIO2_SMALL) |c| {
            r = ddSub(r, ddOf(kf * c)); // kf*c is exact by chunk sizing
        }
    } else {
        inline for (PIO2_MED) |c| {
            r = ddSub(r, ddOf(kf * c));
        }
    }
    const q: u2 = @intCast(@as(u64, @intCast(k)) & 3);
    return .{ .r = r, .q = q };
}

inline fn reduceHuge(bits: u64) Reduced {
    const e: i32 = @as(i32, @intCast((bits >> 52) & 0x7FF)) - 1075; // x = m * 2^e
    const m: u64 = (@as(u64, 1) << 52) | (bits & FRAC_MASK);
    var p: [PH_LIMBS + 1]u64 = undefined;
    var carry: u128 = 0;
    var i: usize = 0;
    while (i < PH_LIMBS) : (i += 1) {
        const prod: u128 = @as(u128, TWO_OVER_PI_LIMBS[i]) * @as(u128, m) + carry;
        p[i] = @truncate(prod);
        carry = prod >> 64;
    }
    p[PH_LIMBS] = @truncate(carry);
    const shift: i32 = PH_BITS - e; // y = P / 2^shift

    const b1 = getBit(&p, shift + 1);
    const b0 = getBit(&p, shift);
    const intmod: u64 = (b1 << 1) | b0;
    const f0 = getBit(&p, shift - 1);
    var a: u64 = 0;
    var j: i32 = 0;
    while (j < 53) : (j += 1) {
        a |= getBit(&p, shift - 1 - j) << @intCast(52 - j);
    }
    var bb: u64 = 0;
    j = 0;
    while (j < 53) : (j += 1) {
        bb |= getBit(&p, shift - 54 - j) << @intCast(52 - j);
    }
    const frac = DD{
        .hi = @as(f64, @floatFromInt(a)) * TWO_M53,
        .lo = @as(f64, @floatFromInt(bb)) * TWO_M106,
    };
    const carry_i: u64 = if (f0 == 1) 1 else 0;
    const f = ddSub(frac, ddOf(@as(f64, @floatFromInt(carry_i))));
    const r = ddMul(f, PIO2);
    const q: u2 = @intCast((intmod + carry_i) & 3);
    return .{ .r = r, .q = q };
}

inline fn reduce(axBits: u64) Reduced {
    const ax: f64 = @bitCast(axBits);
    const exp = (axBits >> 52) & 0x7FF;
    if (exp >= 1023 + 20) return reduceHuge(axBits);
    return reduceFast(ax);
}

inline fn evalPolyEstrin(comptime C: [9]DD, t: DD) DD {
    // P(t)=c0*t^8+...+c8; even/odd split in s=t^2, Estrin at depth 2.
    const s = ddMul(t, t);
    const s2 = ddMul(s, s);
    const ea = ddAdd(ddMul(C[0], s), C[2]);
    const eb = ddAdd(ddMul(ea, s), C[4]);
    const even = ddAdd(ddMul(eb, s2), ddAdd(ddMul(C[6], s), C[8]));
    const oa = ddAdd(ddMul(C[1], s), C[3]);
    const odd = ddAdd(ddMul(oa, s2), ddAdd(ddMul(C[5], s), C[7]));
    return ddAdd(even, ddMul(t, odd));
}

inline fn sinPolyP(t: DD) DD {
    return evalPolyEstrin(.{ SIN_C0, SIN_C1, SIN_C2, SIN_C3, SIN_C4, SIN_C5, SIN_C6, SIN_C7, SIN_C8 }, t);
}

inline fn cosPolyP(t: DD) DD {
    return evalPolyEstrin(.{ COS_C0, COS_C1, COS_C2, COS_C3, COS_C4, COS_C5, COS_C6, COS_C7, COS_C8 }, t);
}

inline fn evalSinPoly(r: DD) DD {
    const r2 = ddMul(r, r);
    return ddMul(r, sinPolyP(r2));
}

inline fn evalCosPoly(r: DD) DD {
    const r2 = ddMul(r, r);
    return cosPolyP(r2);
}

inline fn evalSinCosPoly(r: DD) struct { s: DD, c: DD } {
    const r2 = ddMul(r, r);
    return .{ .s = ddMul(r, sinPolyP(r2)), .c = cosPolyP(r2) };
}

inline fn sinOfReduced(red: Reduced) DD {
    return switch (red.q) {
        0 => evalSinPoly(red.r),
        1 => evalCosPoly(red.r),
        2 => ddNeg(evalSinPoly(red.r)),
        3 => ddNeg(evalCosPoly(red.r)),
    };
}

inline fn cosOfReduced(red: Reduced) DD {
    return switch (red.q) {
        0 => evalCosPoly(red.r),
        1 => ddNeg(evalSinPoly(red.r)),
        2 => ddNeg(evalCosPoly(red.r)),
        3 => evalSinPoly(red.r),
    };
}

inline fn applySign(v: u64, neg: bool) u64 {
    return if (neg) v ^ SIGN_BIT else v;
}

inline fn finish(v: f64, neg: bool) u64 {
    var b: u64 = @bitCast(v);
    if ((b & 0x7FF0_0000_0000_0000) == 0x7FF0_0000_0000_0000 and (b & FRAC_MASK) != 0) b = CANON_NAN;
    return applySign(b, neg);
}

pub fn sinF64(a: u64) u64 {
    @setFloatMode(.strict);
    const ab = a & ~SIGN_BIT;
    const exp = (ab >> 52) & 0x7FF;
    if (exp == 0x7FF) {
        if ((ab & FRAC_MASK) != 0) return CANON_NAN;
        return CANON_NAN; // sin(±inf)
    }
    if (ab == 0) return a; // sin(±0) = ±0
    const neg = (a & SIGN_BIT) != 0;
    const red = reduce(ab);
    return finish(ddToF64(sinOfReduced(red)), neg);
}

pub fn cosF64(a: u64) u64 {
    @setFloatMode(.strict);
    const ab = a & ~SIGN_BIT;
    const exp = (ab >> 52) & 0x7FF;
    if (exp == 0x7FF) return CANON_NAN; // cos(±inf)=NaN, NaN canonical
    if (ab == 0) return @bitCast(ONE); // cos(±0)=1
    const red = reduce(ab);
    return finish(ddToF64(cosOfReduced(red)), false);
}

pub fn tanF64(a: u64) u64 {
    @setFloatMode(.strict);
    const ab = a & ~SIGN_BIT;
    const exp = (ab >> 52) & 0x7FF;
    if (exp == 0x7FF) return CANON_NAN; // tan(±inf)=NaN, NaN canonical
    if (ab == 0) return a; // tan(±0)=±0
    const neg = (a & SIGN_BIT) != 0;
    const red = reduce(ab);
    const sc = evalSinCosPoly(red.r);
    const s = sc.s;
    const c = sc.c;
    var t: DD = undefined;
    switch (red.q) {
        0, 2 => t = ddDiv(s, c),
        1, 3 => t = ddNeg(ddDiv(c, s)),
    }
    return finish(ddToF64(t), neg);
}
