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
    const r0 = recipF64(b.hi);
    const q1 = a.hi * r0;
    var r = ddSub(a, ddMulF(b, q1));
    const c1 = r.hi * r0;
    var q = quickTwoSum(q1, c1);
    // one more correction for the low half
    r = ddSub(r, ddMulF(b, c1));
    const c2 = r.hi * r0;
    q = ddAdd(q, ddOf(c2));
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

const SIN_CONSTS = [_]DD{
    .{ .hi = @bitCast(@as(u64, 0x3FF0000000000000)), .lo = @bitCast(@as(u64, 0x0000000000000000)) }, // 1/1!
    .{ .hi = @bitCast(@as(u64, 0xBFC5555555555555)), .lo = @bitCast(@as(u64, 0xBC65555555555555)) }, // 1/3!
    .{ .hi = @bitCast(@as(u64, 0x3F81111111111111)), .lo = @bitCast(@as(u64, 0x3C01111111111111)) }, // 1/5!
    .{ .hi = @bitCast(@as(u64, 0xBF2A01A01A01A01A)), .lo = @bitCast(@as(u64, 0xBB6A01A01A01A01A)) }, // 1/7!
    .{ .hi = @bitCast(@as(u64, 0x3EC71DE3A556C734)), .lo = @bitCast(@as(u64, 0xBB6C154F8DDC6C00)) }, // 1/9!
    .{ .hi = @bitCast(@as(u64, 0xBE5AE64567F544E4)), .lo = @bitCast(@as(u64, 0x3AFC062E06D1F209)) }, // 1/11!
    .{ .hi = @bitCast(@as(u64, 0x3DE6124613A86D09)), .lo = @bitCast(@as(u64, 0x3A8F28E0CC748EBE)) }, // 1/13!
    .{ .hi = @bitCast(@as(u64, 0xBD6AE7F3E733B81F)), .lo = @bitCast(@as(u64, 0xB9E1D8656B0EE8CB)) }, // 1/15!
    .{ .hi = @bitCast(@as(u64, 0x3CE952C77030AD4A)), .lo = @bitCast(@as(u64, 0x398AC981465DDC6C)) }, // 1/17!
    .{ .hi = @bitCast(@as(u64, 0xBC62F49B46814157)), .lo = @bitCast(@as(u64, 0xB8F2650F61DBDCB4)) }, // 1/19!
    .{ .hi = @bitCast(@as(u64, 0x3BD71B8EF6DCF572)), .lo = @bitCast(@as(u64, 0xB87D043AE40C4647)) }, // 1/21!
    .{ .hi = @bitCast(@as(u64, 0xBB4761B41316381A)), .lo = @bitCast(@as(u64, 0x37D3423C7D91404F)) }, // 1/23!
    .{ .hi = @bitCast(@as(u64, 0x3AB3F3CCDD165FA9)), .lo = @bitCast(@as(u64, 0xB7458DDADF344487)) }, // 1/25!
    .{ .hi = @bitCast(@as(u64, 0x3A1D1AB1C2DCCEA3)), .lo = @bitCast(@as(u64, 0xB6A054D0C78AEA14)) }, // 1/27!
    .{ .hi = @bitCast(@as(u64, 0x398259F98B4358AD)), .lo = @bitCast(@as(u64, 0x362EAF8C39DD9BC5)) }, // 1/29!
    .{ .hi = @bitCast(@as(u64, 0x38E434D2E783F5BC)), .lo = @bitCast(@as(u64, 0xB580B87B91BE9AFF)) }, // 1/31!
    .{ .hi = @bitCast(@as(u64, 0x3843981254DD0D52)), .lo = @bitCast(@as(u64, 0xB4E2B1F4C8015A2F)) }, // 1/33!
    .{ .hi = @bitCast(@as(u64, 0x37A0DC59C716D91F)), .lo = @bitCast(@as(u64, 0xB43419E3FAD3F031)) }, // 1/35!
    .{ .hi = @bitCast(@as(u64, 0x36F9EC8D1C94E85B)), .lo = @bitCast(@as(u64, 0xB36670E9D4784EC6)) }, // 1/37!
    .{ .hi = @bitCast(@as(u64, 0x3651E99449A4BACE)), .lo = @bitCast(@as(u64, 0x32DFEFBB89514B3C)) }, // 1/39!
    .{ .hi = @bitCast(@as(u64, 0x35A65E61C39D0241)), .lo = @bitCast(@as(u64, 0xB23C0ED181727269)) }, // 1/41!
    .{ .hi = @bitCast(@as(u64, 0x34F95DB45257E512)), .lo = @bitCast(@as(u64, 0xB186E5D72B6F79B9)) }, // 1/43!
    .{ .hi = @bitCast(@as(u64, 0x344A3CB872220648)), .lo = @bitCast(@as(u64, 0xB0EC7F4E85B8E6CD)) }, // 1/45!
};

const COS_CONSTS = [_]DD{
    .{ .hi = @bitCast(@as(u64, 0x3FF0000000000000)), .lo = @bitCast(@as(u64, 0x0000000000000000)) }, // 1/0!
    .{ .hi = @bitCast(@as(u64, 0xBFE0000000000000)), .lo = @bitCast(@as(u64, 0x0000000000000000)) }, // 1/2!
    .{ .hi = @bitCast(@as(u64, 0x3FA5555555555555)), .lo = @bitCast(@as(u64, 0x3C45555555555555)) }, // 1/4!
    .{ .hi = @bitCast(@as(u64, 0xBF56C16C16C16C17)), .lo = @bitCast(@as(u64, 0x3BEF49F49F49F49F)) }, // 1/6!
    .{ .hi = @bitCast(@as(u64, 0x3EFA01A01A01A01A)), .lo = @bitCast(@as(u64, 0x3B3A01A01A01A01A)) }, // 1/8!
    .{ .hi = @bitCast(@as(u64, 0xBE927E4FB7789F5C)), .lo = @bitCast(@as(u64, 0xBB3CBBC05B4FA99A)) }, // 1/10!
    .{ .hi = @bitCast(@as(u64, 0x3E21EED8EFF8D898)), .lo = @bitCast(@as(u64, 0xBAC2AEC959E14C06)) }, // 1/12!
    .{ .hi = @bitCast(@as(u64, 0xBDA93974A8C07C9D)), .lo = @bitCast(@as(u64, 0xBA305D6F8A2EFD1F)) }, // 1/14!
    .{ .hi = @bitCast(@as(u64, 0x3D2AE7F3E733B81F)), .lo = @bitCast(@as(u64, 0x39A1D8656B0EE8CB)) }, // 1/16!
    .{ .hi = @bitCast(@as(u64, 0xBCA6827863B97D97)), .lo = @bitCast(@as(u64, 0xB94EEC01221A8B0B)) }, // 1/18!
    .{ .hi = @bitCast(@as(u64, 0x3C1E542BA4020225)), .lo = @bitCast(@as(u64, 0x387EA72B4AFE3C2F)) }, // 1/20!
    .{ .hi = @bitCast(@as(u64, 0xBB90CE396DB7F853)), .lo = @bitCast(@as(u64, 0x383AEBCDBD20331C)) }, // 1/22!
    .{ .hi = @bitCast(@as(u64, 0x3AFF2CF01972F578)), .lo = @bitCast(@as(u64, 0xB789ADA5FCC1AB14)) }, // 1/24!
    .{ .hi = @bitCast(@as(u64, 0xBA688E85FC6A4E5A)), .lo = @bitCast(@as(u64, 0x37071C37EBD16540)) }, // 1/26!
    .{ .hi = @bitCast(@as(u64, 0x39D0A18A2635085D)), .lo = @bitCast(@as(u64, 0x366B9E2E28E1AA54)) }, // 1/28!
    .{ .hi = @bitCast(@as(u64, 0xB933932C5047D60E)), .lo = @bitCast(@as(u64, 0xB5D832B7B530A627)) }, // 1/30!
    .{ .hi = @bitCast(@as(u64, 0x389434D2E783F5BC)), .lo = @bitCast(@as(u64, 0x3530B87B91BE9AFF)) }, // 1/32!
    .{ .hi = @bitCast(@as(u64, 0xB7F2710231C0FD7A)), .lo = @bitCast(@as(u64, 0xB473F8A2B4AF9D6B)) }, // 1/34!
    .{ .hi = @bitCast(@as(u64, 0x374DF983290C2CA9)), .lo = @bitCast(@as(u64, 0x33D5835C6895393B)) }, // 1/36!
    .{ .hi = @bitCast(@as(u64, 0xB6A5D4ACB9C0C3AB)), .lo = @bitCast(@as(u64, 0x3326EC2C8F5B13B2)) }, // 1/38!
    .{ .hi = @bitCast(@as(u64, 0x35FCA8ED42A12AE3)), .lo = @bitCast(@as(u64, 0x31FA07244ABAD2AB)) }, // 1/40!
    .{ .hi = @bitCast(@as(u64, 0xB5510AF527530DE8)), .lo = @bitCast(@as(u64, 0xB1EB626C912EE5C8)) }, // 1/42!
    .{ .hi = @bitCast(@as(u64, 0x34A272B1B03FEC6A)), .lo = @bitCast(@as(u64, 0x3143F67CC9F9FDB8)) }, // 1/44!
};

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
    const y = ddMul(ddOf(ax), INV_PIO2);
    const k: i64 = roundNearestPosI64(y.hi);
    const kf: f64 = @floatFromInt(k);
    const r = ddSub(ddOf(ax), ddMul(ddOf(kf), PIO2));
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

inline fn evalSinPoly(r: DD) DD {
    const r2 = ddMul(r, r);
    var acc = ddOf(0.0);
    var i: usize = SIN_CONSTS.len;
    while (i > 0) {
        i -= 1;
        acc = ddAdd(ddMul(acc, r2), SIN_CONSTS[i]);
    }
    return ddMul(r, acc);
}

inline fn evalCosPoly(r: DD) DD {
    const r2 = ddMul(r, r);
    var acc = ddOf(0.0);
    var i: usize = COS_CONSTS.len;
    while (i > 0) {
        i -= 1;
        acc = ddAdd(ddMul(acc, r2), COS_CONSTS[i]);
    }
    return acc;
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
    const s = evalSinPoly(red.r);
    const c = evalCosPoly(red.r);
    var t: DD = undefined;
    switch (red.q) {
        0, 2 => t = ddDiv(s, c),
        1, 3 => t = ddNeg(ddDiv(c, s)),
    }
    return finish(ddToF64(t), neg);
}
