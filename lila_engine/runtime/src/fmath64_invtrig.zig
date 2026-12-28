//! F2/F2a — bit-exact f64 inverse-trig kernels (asin, acos, atan2).
//!
//! F2a: the four f64 kernels asin/acos/atan2 use double-double reduction and
//! minimax polynomials (|err| < 1e-22) so worst-case error is <= 0.5 ULP.
//! Special-case inputs (NaN, infinities, signed zeros, |x| > 1) keep the F2
//! edge behavior bit-for-bit. Only locked IEEE +, -, *, /, explicit FMA
//! through ffast.fmaRaw64, comparisons and integer bit work. No std.math,
//! no libm, no host intrinsics, no mutable global state.

const ff = @import("ffast.zig");

const CANON_NAN: u64 = 0x7FF8_0000_0000_0000;
const SIGN: u64 = 0x8000_0000_0000_0000;
const ABS_MASK: u64 = 0x7FFF_FFFF_FFFF_FFFF;
const EXP_MASK: u64 = 0x7FF0_0000_0000_0000;
const FRAC_MASK: u64 = 0x000F_FFFF_FFFF_FFFF;

const PI_HI: f64 = 3.14159265358979311600e+00;
const PI_LO: f64 = 1.2246467991473531772e-16;
const PI_2_HI: f64 = 1.57079632679489655800e+00;
const PI_2_LO: f64 = 6.12323399573676603587e-17;
const PI_4_HI: f64 = 7.85398163397448278999e-01;

// ---- double-double helpers -------------------------------------------------

const DD = struct { hi: f64, lo: f64 };

inline fn dOf(x: f64) DD {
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
    return .{ .hi = s, .lo = b - (s - a) };
}
inline fn twoProd(a: f64, b: f64) DD {
    const p = a * b;
    return .{ .hi = p, .lo = ff.fmaRaw64(a, b, -p) };
}
inline fn ddAdd(a: DD, b: DD) DD {
    const s = twoSum(a.hi, b.hi);
    return quickTwoSum(s.hi, s.lo + a.lo + b.lo);
}
inline fn ddSub(a: DD, b: DD) DD {
    return ddAdd(a, .{ .hi = -b.hi, .lo = -b.lo });
}
inline fn ddNeg(a: DD) DD {
    return .{ .hi = -a.hi, .lo = -a.lo };
}
inline fn ddMul(a: DD, b: DD) DD {
    const p = twoProd(a.hi, b.hi);
    return quickTwoSum(p.hi, p.lo + a.hi * b.lo + a.lo * b.hi + a.lo * b.lo);
}
inline fn ddMulF(a: DD, b: f64) DD {
    const p = twoProd(a.hi, b);
    return quickTwoSum(p.hi, p.lo + a.lo * b);
}
inline fn ddDivF(a: DD, b: f64) DD {
    const q1 = a.hi / b;
    const p = twoProd(q1, b);
    const r = ddSub(a, p);
    const q2 = (r.hi + r.lo) / b;
    return quickTwoSum(q1, q2);
}
inline fn ddDiv(a: DD, b: DD) DD {
    const q1 = a.hi / b.hi;
    var r = ddSub(a, ddMulF(b, q1));
    const q2 = r.hi / b.hi;
    var q = quickTwoSum(q1, q2);
    r = ddSub(r, ddMulF(b, q2));
    const q3 = r.hi / b.hi;
    q = ddAdd(q, dOf(q3));
    return q;
}
inline fn ddToF64(a: DD) f64 {
    return a.hi + a.lo;
}

const PI_DD = DD{ .hi = PI_HI, .lo = PI_LO };
const PI_2_DD = DD{ .hi = PI_2_HI, .lo = PI_2_LO };
const PI_4_DD = DD{ .hi = PI_4_HI, .lo = PI_2_LO * 0.5 };

// Minimax polynomial coefficients (mpmath Chebyshev fit, DD hi/lo). Descending
// order: C[0] is the highest power.
// asinR(t) = (asin(sqrt(t))/sqrt(t) - 1)/t on [0,0.25], N=18, err 1.832e-23
const ASIN_C0: DD = .{ .hi = @bitCast(@as(u64, 0x3FA233579EB73D12)), .lo = @bitCast(@as(u64, 0x3C4F1196BE691F3F)) };
const ASIN_C1: DD = .{ .hi = @bitCast(@as(u64, 0xBFA55B2B9B9B91AF)), .lo = @bitCast(@as(u64, 0x3BFEA97D31E7C44E)) };
const ASIN_C2: DD = .{ .hi = @bitCast(@as(u64, 0x3FA3522132A12685)), .lo = @bitCast(@as(u64, 0x3C42A1292DA4F6FE)) };
const ASIN_C3: DD = .{ .hi = @bitCast(@as(u64, 0xBF8692AB9976DCA7)), .lo = @bitCast(@as(u64, 0x3C2A685DBC874A4A)) };
const ASIN_C4: DD = .{ .hi = @bitCast(@as(u64, 0x3F8502AC127D09FC)), .lo = @bitCast(@as(u64, 0x3C07098F12E1FA5A)) };
const ASIN_C5: DD = .{ .hi = @bitCast(@as(u64, 0x3F728FDE8027901A)), .lo = @bitCast(@as(u64, 0x3C19558CB954B5FE)) };
const ASIN_C6: DD = .{ .hi = @bitCast(@as(u64, 0x3F7B4786AF53EE3C)), .lo = @bitCast(@as(u64, 0x3C0422639568D2C6)) };
const ASIN_C7: DD = .{ .hi = @bitCast(@as(u64, 0x3F7DD62C5965697B)), .lo = @bitCast(@as(u64, 0x3C175A6E694102AB)) };
const ASIN_C8: DD = .{ .hi = @bitCast(@as(u64, 0x3F81306DC759839F)), .lo = @bitCast(@as(u64, 0xBBFA3712428BAD84)) };
const ASIN_C9: DD = .{ .hi = @bitCast(@as(u64, 0x3F83FDC8C470A476)), .lo = @bitCast(@as(u64, 0xBC2A4EE48D4B34C3)) };
const ASIN_C10: DD = .{ .hi = @bitCast(@as(u64, 0x3F87A87A08E829D3)), .lo = @bitCast(@as(u64, 0xBC1733057D4B00C4)) };
const ASIN_C11: DD = .{ .hi = @bitCast(@as(u64, 0x3F8C9999899C1967)), .lo = @bitCast(@as(u64, 0x3BF0AE275CD6B6C5)) };
const ASIN_C12: DD = .{ .hi = @bitCast(@as(u64, 0x3F91C4EC4EFDE329)), .lo = @bitCast(@as(u64, 0xBC372A283FDA5332)) };
const ASIN_C13: DD = .{ .hi = @bitCast(@as(u64, 0x3F96E8BA2E8A96CE)), .lo = @bitCast(@as(u64, 0xBC33E54FC5B22DEC)) };
const ASIN_C14: DD = .{ .hi = @bitCast(@as(u64, 0x3F9F1C71C71C74C5)), .lo = @bitCast(@as(u64, 0x3C3E36BC94BAB77A)) };
const ASIN_C15: DD = .{ .hi = @bitCast(@as(u64, 0x3FA6DB6DB6DB6DB5)), .lo = @bitCast(@as(u64, 0xBC494FD5206250FC)) };
const ASIN_C16: DD = .{ .hi = @bitCast(@as(u64, 0x3FB3333333333333)), .lo = @bitCast(@as(u64, 0x3C49EF74120B440C)) };
const ASIN_C17: DD = .{ .hi = @bitCast(@as(u64, 0x3FC5555555555555)), .lo = @bitCast(@as(u64, 0x3C65555336758E5A)) };
const ASIN_C = [_]DD{
    ASIN_C0,
    ASIN_C1,
    ASIN_C2,
    ASIN_C3,
    ASIN_C4,
    ASIN_C5,
    ASIN_C6,
    ASIN_C7,
    ASIN_C8,
    ASIN_C9,
    ASIN_C10,
    ASIN_C11,
    ASIN_C12,
    ASIN_C13,
    ASIN_C14,
    ASIN_C15,
    ASIN_C16,
    ASIN_C17,
};
// atan(z)/z as a function of t=z^2 on [0,0.4375^2], N=17, err 4.884e-25
const ATAN_C0: DD = .{ .hi = @bitCast(@as(u64, 0x3F7D862B8935CF0E)), .lo = @bitCast(@as(u64, 0xBC1B2FCCF457C99F)) };
const ATAN_C1: DD = .{ .hi = @bitCast(@as(u64, 0xBF93E882EB707EDB)), .lo = @bitCast(@as(u64, 0xBC329BBFD159F9EA)) };
const ATAN_C2: DD = .{ .hi = @bitCast(@as(u64, 0x3F9E41604D3AB996)), .lo = @bitCast(@as(u64, 0xBC1317AE2A61CFAF)) };
const ATAN_C3: DD = .{ .hi = @bitCast(@as(u64, 0xBFA244203FF9E6E7)), .lo = @bitCast(@as(u64, 0x3C41DF60DE9C1D2C)) };
const ATAN_C4: DD = .{ .hi = @bitCast(@as(u64, 0x3FA456C649BE1A42)), .lo = @bitCast(@as(u64, 0x3C19407F5E13C6B1)) };
const ATAN_C5: DD = .{ .hi = @bitCast(@as(u64, 0xBFA63D547E5D1370)), .lo = @bitCast(@as(u64, 0x3C3B0B295F764933)) };
const ATAN_C6: DD = .{ .hi = @bitCast(@as(u64, 0x3FA860E784F22DCE)), .lo = @bitCast(@as(u64, 0x3C4576B9DBECC388)) };
const ATAN_C7: DD = .{ .hi = @bitCast(@as(u64, 0xBFAAF2792C5A8C24)), .lo = @bitCast(@as(u64, 0x3C42CE2006649409)) };
const ATAN_C8: DD = .{ .hi = @bitCast(@as(u64, 0x3FAE1E1D3FE2304F)), .lo = @bitCast(@as(u64, 0x3C167A4311DD3330)) };
const ATAN_C9: DD = .{ .hi = @bitCast(@as(u64, 0xBFB111110BD1511A)), .lo = @bitCast(@as(u64, 0x3C48A180EA32A553)) };
const ATAN_C10: DD = .{ .hi = @bitCast(@as(u64, 0x3FB3B13B13836F94)), .lo = @bitCast(@as(u64, 0x3C233A825E72193C)) };
const ATAN_C11: DD = .{ .hi = @bitCast(@as(u64, 0xBFB745D1745C00F1)), .lo = @bitCast(@as(u64, 0x3C56B85F9BA052D5)) };
const ATAN_C12: DD = .{ .hi = @bitCast(@as(u64, 0x3FBC71C71C71C2BF)), .lo = @bitCast(@as(u64, 0xBC119E363DB0A806)) };
const ATAN_C13: DD = .{ .hi = @bitCast(@as(u64, 0xBFC249249249248D)), .lo = @bitCast(@as(u64, 0x3C33D1522E45DECC)) };
const ATAN_C14: DD = .{ .hi = @bitCast(@as(u64, 0x3FC999999999999A)), .lo = @bitCast(@as(u64, 0xBC6B4FBF637701B7)) };
const ATAN_C15: DD = .{ .hi = @bitCast(@as(u64, 0xBFD5555555555555)), .lo = @bitCast(@as(u64, 0xBC7554E5B073B997)) };
const ATAN_C16: DD = .{ .hi = @bitCast(@as(u64, 0x3FF0000000000000)), .lo = @bitCast(@as(u64, 0xBAE2EC61E04217AE)) };
const ATAN_C = [_]DD{
    ATAN_C0,
    ATAN_C1,
    ATAN_C2,
    ATAN_C3,
    ATAN_C4,
    ATAN_C5,
    ATAN_C6,
    ATAN_C7,
    ATAN_C8,
    ATAN_C9,
    ATAN_C10,
    ATAN_C11,
    ATAN_C12,
    ATAN_C13,
    ATAN_C14,
    ATAN_C15,
    ATAN_C16,
};

inline fn fromBits(b: u64) f64 { return @bitCast(b); }
inline fn toBits(x: f64) u64 { return @bitCast(x); }
inline fn absF(x: f64) f64 { return fromBits(toBits(x) & ABS_MASK); }
inline fn isNanBits(b: u64) bool {
    return (b & EXP_MASK) == EXP_MASK and (b & FRAC_MASK) != 0;
}
inline fn isInfBits(b: u64) bool { return (b & ABS_MASK) == EXP_MASK; }
inline fn signBit(b: u64) bool { return (b & SIGN) != 0; }
inline fn canon(x: f64) u64 {
    if (x != x) return CANON_NAN;
    return toBits(x);
}

/// Correctly rounded sqrt of a positive finite f64 (Newton + FMA only).
fn sqrtPos(x: f64) f64 {
    const bx = toBits(x);
    const y0 = fromBits((bx >> 1) + 0x1FF8_0000_0000_0000);
    var y = y0;
    var i: usize = 0;
    while (i < 6) : (i += 1) {
        y = 0.5 * (y + x / y);
    }
    const r = ff.fmaRaw64(-y, y, x);
    y = ff.fmaRaw64(0.5 / y, r, y);
    return y;
}

/// sqrt(t) as a DD (~106 bits) for finite t >= 0; one exact residual step.
inline fn sqrtDD(t: f64) DD {
    if (t == 0.0) return dOf(0.0);
    const s0 = sqrtPos(t);
    const p = twoProd(s0, s0);
    const rem = ddSub(dOf(t), p);
    const corr = ddDivF(rem, 2.0 * s0);
    return ddAdd(dOf(s0), corr);
}

inline fn evalAsinR(t: DD) DD {
    var p = ASIN_C[0];
    inline for (1..ASIN_C.len) |i| {
        p = ddAdd(ddMul(p, t), ASIN_C[i]);
    }
    return p;
}

/// asin(x) for a DD |x| <= 0.5: x + x^3 * P(x^2).
inline fn asinSeriesDD(x: DD) DD {
    const t = ddMul(x, x);
    const p = evalAsinR(t);
    const xt = ddMul(x, t);
    return ddAdd(x, ddMul(xt, p));
}

inline fn evalAtanP(t: DD) DD {
    var p = ATAN_C[0];
    inline for (1..ATAN_C.len) |i| {
        p = ddAdd(ddMul(p, t), ATAN_C[i]);
    }
    return p;
}

/// atan(r) as a DD for a DD 0 <= r <= 1.
inline fn atanDD(r: DD) DD {
    var z: DD = r;
    var base: DD = dOf(0.0);
    if (r.hi > 0.4375) {
        // atan(r) = pi/4 + atan((r-1)/(r+1)), |(r-1)/(r+1)| <= 0.3914
        const num = ddSub(r, dOf(1.0));
        const den = ddAdd(r, dOf(1.0));
        z = ddDiv(num, den);
        base = PI_4_DD;
    }
    const t = ddMul(z, z);
    const p = evalAtanP(t);
    return ddAdd(base, ddMul(z, p));
}

pub fn asinF64(a: u64) u64 {
    const b = a;
    if (isNanBits(b)) return CANON_NAN;
    const neg = signBit(b);
    const ab = b & ABS_MASK;
    if (ab > 0x3FF0_0000_0000_0000) return CANON_NAN; // |x| > 1 or inf
    if (ab == 0x3FF0_0000_0000_0000) { // ±1
        return if (neg) (SIGN | toBits(PI_2_HI)) else toBits(PI_2_HI);
    }
    if (ab == 0) return b; // ±0
    const x = fromBits(ab);
    var r: DD = undefined;
    if (ab < 0x3FE0_0000_0000_0000) { // |x| < 0.5
        r = asinSeriesDD(dOf(x));
    } else {
        // asin(x) = pi/2 - 2*asin(sqrt((1-x)/2)); sqrt argument <= 0.5.
        const t = (1.0 - x) * 0.5;
        const s = sqrtDD(t);
        const as = asinSeriesDD(s);
        r = ddSub(PI_2_DD, ddAdd(as, as));
    }
    if (neg) r = ddNeg(r);
    return canon(ddToF64(r));
}

pub fn acosF64(a: u64) u64 {
    const b = a;
    if (isNanBits(b)) return CANON_NAN;
    const neg = signBit(b);
    const ab = b & ABS_MASK;
    if (ab > 0x3FF0_0000_0000_0000) return CANON_NAN;
    if (ab == 0x3FF0_0000_0000_0000) { // ±1
        return if (neg) toBits(PI_HI) else 0;
    }
    const u = fromBits(ab);
    var r: DD = undefined;
    if (ab < 0x3FE0_0000_0000_0000) { // |x| < 0.5
        const sx = if (neg) -u else u;
        r = ddSub(PI_2_DD, asinSeriesDD(dOf(sx)));
    } else {
        // acos(±u) = 2*asin(sqrt((1-u)/2)), subtracted from pi for x < 0.
        const t = (1.0 - u) * 0.5;
        const s = sqrtDD(t);
        const as = asinSeriesDD(s);
        const tw = ddAdd(as, as);
        r = if (!neg) tw else ddSub(PI_DD, tw);
    }
    return canon(ddToF64(r));
}

pub fn atan2F64(yb: u64, xb: u64) u64 {
    if (isNanBits(yb) or isNanBits(xb)) return CANON_NAN;
    const ysign = signBit(yb);
    const xsign = signBit(xb);
    const ay = yb & ABS_MASK;
    const ax = xb & ABS_MASK;
    const y_inf = ay == EXP_MASK;
    const x_inf = ax == EXP_MASK;
    const y_zero = ay == 0;
    const x_zero = ax == 0;

    if (y_inf) {
        if (x_inf) {
            var r = PI_4_HI;
            if (xsign) r = 3.0 * PI_4_HI;
            if (ysign) r = -r;
            return toBits(r);
        }
        return if (ysign) (SIGN | toBits(PI_2_HI)) else toBits(PI_2_HI);
    }
    if (x_inf) {
        if (xsign) {
            return if (ysign) (SIGN | toBits(PI_HI)) else toBits(PI_HI);
        }
        return if (ysign) SIGN else 0;
    }
    if (y_zero) {
        if (xsign) {
            return if (ysign) (SIGN | toBits(PI_HI)) else toBits(PI_HI);
        }
        return if (ysign) SIGN else 0;
    }
    if (x_zero) {
        return if (ysign) (SIGN | toBits(PI_2_HI)) else toBits(PI_2_HI);
    }

    const y = fromBits(ay);
    const x = fromBits(ax);
    var ang: DD = undefined;
    if (ay <= ax) {
        const rf = y / x; // correctly rounded |y/x| <= 1
        if (rf < 0x1p-30) {
            ang = dOf(rf); // atan(r) = r to << 1 ulp at this magnitude
        } else {
            ang = atanDD(ddDiv(dOf(y), dOf(x)));
        }
    } else {
        const rf = x / y; // correctly rounded |x/y| < 1
        const at = if (rf < 0x1p-30) dOf(rf) else atanDD(ddDiv(dOf(x), dOf(y)));
        ang = ddSub(PI_2_DD, at);
    }
    var res: DD = undefined;
    if (!xsign) {
        res = if (ysign) ddNeg(ang) else ang;
    } else {
        const pm = ddSub(PI_DD, ang);
        res = if (ysign) ddNeg(pm) else pm;
    }
    return canon(ddToF64(res));
}
