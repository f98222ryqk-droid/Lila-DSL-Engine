//! F2 — bit-exact f64 exp/log/pow/hyperbolic kernels (raw bit-pattern API).
//!
//! Only locked IEEE-754 +, -, *, explicit FMA (through ffast.fmaRaw64),
//! comparisons and integer bit work. No std.math, no libm, no host intrinsic.
//! Internal double-double arithmetic gives the polynomials enough headroom for
//! correctly rounded results; every NaN output is canonical 0x7FF8_0000_0000_0000.

const ff = @import("ffast.zig");

const CANON_NAN: u64 = 0x7FF8_0000_0000_0000;
const SIGN_BIT: u64 = 0x8000_0000_0000_0000;
const EXP_MASK: u64 = 0x7FF0_0000_0000_0000;
const FRAC_MASK: u64 = 0x000F_FFFF_FFFF_FFFF;
const LN2_HI: f64 = 0x1.62e42fefa39efp-1;
const LN2_LO: f64 = 0x1.abc9e3b39803fp-56;
const INV_LN2_HI: f64 = 0x1.71547652b82fep+0;
const INV_LN2_LO: f64 = 0x1.777d0ffda0d24p-56;
const SQRT2: f64 = 0x1.6a09e667f3bcdp+0;
const MAGIC: f64 = 0x1.0p52;

inline fn fromBits(b: u64) f64 {
    return @bitCast(b);
}
inline fn toBits(x: f64) u64 {
    return @bitCast(x);
}
inline fn negF(x: f64) f64 {
    return -x;
}
inline fn absF(x: f64) f64 {
    return fromBits(toBits(x) & 0x7FFF_FFFF_FFFF_FFFF);
}
inline fn isNanF(x: f64) bool {
    return x != x;
}
inline fn signOfBits(b: u64) bool {
    return (b & SIGN_BIT) != 0;
}
inline fn isInfBits(b: u64) bool {
    return (b & 0x7FFF_FFFF_FFFF_FFFF) == EXP_MASK;
}
inline fn isZeroBits(b: u64) bool {
    return (b & 0x7FFF_FFFF_FFFF_FFFF) == 0;
}
inline fn canonFromBits(b: u64) u64 {
    const ab = b & 0x7FFF_FFFF_FFFF_FFFF;
    if (ab > EXP_MASK) return CANON_NAN;
    return b;
}
inline fn canonValue(x: f64) u64 {
    if (x != x) return CANON_NAN;
    return toBits(x);
}
inline fn fma(a: f64, b: f64, c: f64) f64 {
    return ff.fmaRaw64(a, b, c);
}

const DD = struct { hi: f64, lo: f64 };

inline fn dd(x: f64) DD {
    return .{ .hi = x, .lo = 0.0 };
}
inline fn twoSum(a: f64, b: f64) DD {
    const s = a + b;
    const bb = s - a;
    const err = (a - (s - bb)) + (b - bb);
    return .{ .hi = s, .lo = err };
}
inline fn quickTwoSum(a: f64, b: f64) DD {
    const s = a + b;
    const err = b - (s - a);
    return .{ .hi = s, .lo = err };
}
inline fn twoProd(a: f64, b: f64) DD {
    const p = a * b;
    const e = fma(a, b, -p);
    return .{ .hi = p, .lo = e };
}
inline fn ddAdd(a: DD, b: DD) DD {
    var s = twoSum(a.hi, b.hi);
    const t = twoSum(a.lo, b.lo);
    s.lo += t.hi;
    s = quickTwoSum(s.hi, s.lo);
    s.lo += t.lo;
    return quickTwoSum(s.hi, s.lo);
}
inline fn ddSub(a: DD, b: DD) DD {
    return ddAdd(a, .{ .hi = -b.hi, .lo = -b.lo });
}
inline fn ddMul(a: DD, b: DD) DD {
    const p = twoProd(a.hi, b.hi);
    const e = p.lo + (a.hi * b.lo + a.lo * b.hi);
    return quickTwoSum(p.hi, e);
}
inline fn ddMulF(a: DD, b: f64) DD {
    const p = twoProd(a.hi, b);
    const e = p.lo + a.lo * b;
    return quickTwoSum(p.hi, e);
}
inline fn ddSqr(a: DD) DD {
    const p = twoProd(a.hi, a.hi);
    const e = p.lo + (2.0 * a.hi * a.lo + a.lo * a.lo);
    return quickTwoSum(p.hi, e);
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
    r = ddSub(r, ddMulF(b, q2));
    const q3 = r.hi / b.hi;
    const s = quickTwoSum(q1, q2);
    return ddAdd(s, dd(q3));
}
inline fn ddToF64(a: DD) f64 {
    return a.hi + a.lo;
}

// Round v (|v| <= ~2^51) to the nearest integer f64 (ties to even), using
// only + and -: the classic 2^52 trick.
inline fn roundEvenF64(v: f64) f64 {
    const av = absF(v);
    if (av >= MAGIC) return v;
    // Work on |v|: v + 2^52 is >= 2^52 and has spacing 1, so the classic
    // trick is exact for both signs (v + 2^52 for v < 0 would fall below
    // 2^52 where the spacing is 0.5 and produce a half-integer).
    const t = (av + MAGIC) - MAGIC;
    return if (v < 0.0) -t else t;
}
inline fn roundEvenI64(v: f64) i64 {
    return @intFromFloat(roundEvenF64(v));
}

inline fn pow2Bits(e: i32) u64 {
    // e in [-1022, 1023]
    return @as(u64, @intCast(e + 1023)) << 52;
}

/// Exact multiplication by a power of two whenever the result is a normal
/// binary64 (and the correctly rounded result otherwise).
fn scalbnF64(x: f64, n: i32) f64 {
    if (x == 0.0 or isNanF(x) or (toBits(x) & 0x7FFF_FFFF_FFFF_FFFF) == EXP_MASK) return x;
    var y = x;
    var k = n;
    while (k > 1023) {
        y *= fromBits(pow2Bits(1023));
        k -= 1023;
        if ((toBits(y) & 0x7FFF_FFFF_FFFF_FFFF) == EXP_MASK) return y;
    }
    while (k < -1022) {
        y *= fromBits(pow2Bits(-1022));
        k += 1022;
    }
    if (k >= -1022 and k <= 1023) {
        y *= fromBits(pow2Bits(k));
    }
    return y;
}

/// Scale a DD by 2^k; both parts are shifted with normal scaling when the
/// result is normal. Used only where the caller knows the result is normal.
fn scaleDDNormal(a: DD, k: i32) DD {
    const hi = scalbnF64(a.hi, k);
    var lo: f64 = 0.0;
    // lo is tiny; if its scaling underflows, its contribution is far below
    // the final rounding boundary of a normal result.
    if (a.lo != 0.0) {
        const lb = toBits(a.lo);
        const le: i32 = @as(i32, @intCast((lb >> 52) & 0x7FF)) - 1023 + k;
        if (le > -1022) lo = scalbnF64(a.lo, k) else if (le >= -1074) lo = scalbnF64(a.lo, k);
    }
    return .{ .hi = hi, .lo = lo };
}

/// Round a DD value d * 2^k (d.hi in [0.5, 2.5], d positive) to binary64
/// bits, handling normal, subnormal, overflow and underflow boundaries.
fn scaleRound(d: DD, k: i32) u64 {
    if (d.hi == 0.0 and d.lo == 0.0) return 0;
    // approximate binary exponent of d
    const db = toBits(d.hi);
    const de: i32 = @as(i32, @intCast((db >> 52) & 0x7FF)) - 1023;
    const res_e = de + k;
    // Subnormal / zero range.
    if (res_e <= -1023) {
        const n = k + 1074;
        if (n < 0) {
            // n == -1 means the value is d/2 * 2^-1074 with d in [0.5,2]:
            // it rounds to 1 only when strictly above the 0.5 tie.
            if (n == -1) {
                const half = d.hi * 0.5 + d.lo * 0.5;
                return if (half > 0.5) 1 else 0;
            }
            return 0;
        }
        // scaled = d * 2^n is in [0, 2^52) and normal; round to nearest int.
        const scaled_hi = scalbnF64(d.hi, n);
        var scaled_lo: f64 = 0.0;
        // lo scaled via normal scaling where possible
        if (d.lo != 0.0) {
            const lb = toBits(d.lo);
            const le: i32 = @as(i32, @intCast((lb >> 52) & 0x7FF)) - 1023 + n;
            if (le > -1022) scaled_lo = scalbnF64(d.lo, n) else if (le >= -1074) scaled_lo = scalbnF64(d.lo, n);
        }
        // Round the DD sum to an integer multiple of 2^-1074.
        const s = scaled_hi + MAGIC;
        const t = s - MAGIC;
        const rem = (scaled_hi - t) + scaled_lo;
        var n_int_bits: u64 = toBits(s) & FRAC_MASK;
        // s is 2^52 + N; the low mantissa bits are N.
        if (rem > 0.5) {
            n_int_bits += 1;
        } else if (rem < -0.5) {
            n_int_bits -= 1;
        } else if (rem == 0.5 or rem == -0.5) {
            if ((n_int_bits & 1) != 0) {
                if (rem > 0.0) n_int_bits += 1 else n_int_bits -= 1;
            }
        }
        return n_int_bits; // subnormal representation: N * 2^-1074
    }
    // Normal and overflow ranges: round the DD to the nearest f64 first
    // (dd.hi + dd.lo, hardware RNE), then multiply by the exact power of two.
    // Scaling before rounding loses dd.lo when dd.lo * 2^k underflows even
    // though the result is normal (that was a 0.549-ulp rounding error near
    // the min normal boundary). exact scaling of a rounded f64 preserves the
    // 0.5-ulp rounding bond.
    const v = ddToF64(d);
    return canonValue(scalbnF64(v, k));
}

// ---------------------------------------------------------------------------
// exp

const EXP_POLY_TERMS: usize = 26;

inline fn expPoly(r: DD) DD {
    // sum_{n=0}^{25} r^n / n!  (|r| <= 0.35)
    var term = dd(1.0);
    var sum = dd(1.0);
    var n: u32 = 1;
    while (n <= EXP_POLY_TERMS) : (n += 1) {
        term = ddDivF(ddMul(term, r), @as(f64, @floatFromInt(n)));
        sum = ddAdd(sum, term);
    }
    return sum;
}

/// exp(x) as d * 2^k with d.hi in [0.5, 2] (x in the finite valid range).
fn expSplit(x: f64) struct { d: DD, k: i32 } {
    const kf = roundEvenF64(x * INV_LN2_HI);
    const k: i32 = @intCast(roundEvenI64(kf));
    const ln2 = DD{ .hi = LN2_HI, .lo = LN2_LO };
    const kln2 = ddMulF(ln2, kf);
    const r = ddSub(dd(x), kln2);
    const e = expPoly(r);
    return .{ .d = e, .k = k };
}

pub fn expF64(a: u64) u64 {
    const ab = a & 0x7FFF_FFFF_FFFF_FFFF;
    if (ab > EXP_MASK) return CANON_NAN;
    if (ab == EXP_MASK) return if (signOfBits(a)) 0 else 0x7FF0_0000_0000_0000;
    if (ab == 0) return 0x3FF0_0000_0000_0000; // +0/-0 -> 1
    const x = fromBits(a);
    // Conservative early gates; scaleRound does the exact boundary rounding
    // (including the half-min-subnormal tie and the maxfinite/inf boundary).
    if (x > 709.79) return 0x7FF0_0000_0000_0000;
    if (x < -746.0) return 0;
    const sp = expSplit(x);
    return scaleRound(sp.d, sp.k);
}

pub fn exp2F64(a: u64) u64 {
    const ab = a & 0x7FFF_FFFF_FFFF_FFFF;
    if (ab > EXP_MASK) return CANON_NAN;
    if (ab == EXP_MASK) return if (signOfBits(a)) 0 else 0x7FF0_0000_0000_0000;
    if (ab == 0) return 0x3FF0_0000_0000_0000;
    const x = fromBits(a);
    if (x >= 1024.0) return 0x7FF0_0000_0000_0000;
    if (x <= -1075.0) return 0;
    const kf = roundEvenF64(x);
    const r = x - kf;
    const k: i32 = @intCast(roundEvenI64(kf));
    const ln2 = DD{ .hi = LN2_HI, .lo = LN2_LO };
    const rr = ddMulF(ln2, r);
    const e = expPoly(rr);
    return scaleRound(e, k);
}

// ---------------------------------------------------------------------------
// log / log2

inline fn logReduced(ab: u64) struct { e: i32, m: f64 } {
    // ab is positive finite, nonzero
    const ebits: u32 = @intCast((ab >> 52) & 0x7FF);
    if (ebits == 0) {
        // subnormal: scale up by 2^54 exactly and adjust exponent
        const xs = fromBits(ab) * 0x1.0p54;
        const b = toBits(xs);
        const e = @as(i32, @intCast((b >> 52) & 0x7FF)) - 1023 - 54;
        var m = fromBits((b & FRAC_MASK) | (0x3FF << 52));
        var ee = e;
        if (m > SQRT2) {
            m *= 0.5;
            ee += 1;
        }
        return .{ .e = ee, .m = m };
    }
    const e = @as(i32, @intCast(ebits)) - 1023;
    var m = fromBits((ab & FRAC_MASK) | (0x3FF << 52));
    var ee = e;
    if (m > SQRT2) {
        m *= 0.5;
        ee += 1;
    }
    return .{ .e = ee, .m = m };
}

/// log(m) for m in [sqrt(1/2), sqrt(2)] as DD.
inline fn logM(m: f64) DD {
    const f = dd(m - 1.0); // exact by Sterbenz
    const twoPlusF = twoSum(m, 1.0); // exact m + 1
    const t = ddDiv(f, twoPlusF);
    const t2 = ddSqr(t);
    var term = t;
    var sum = t;
    var n: u32 = 3;
    while (n <= 41) : (n += 2) {
        term = ddMul(term, t2);
        sum = ddAdd(sum, ddDivF(term, @as(f64, @floatFromInt(n))));
    }
    return ddAdd(sum, sum);
}

inline fn logDD(ab: u64) DD {
    const rd = logReduced(ab);
    const lm = logM(rd.m);
    const ln2 = DD{ .hi = LN2_HI, .lo = LN2_LO };
    const el = ddMulF(ln2, @as(f64, @floatFromInt(rd.e)));
    return ddAdd(lm, el);
}

pub fn logF64(a: u64) u64 {
    const ab = a & 0x7FFF_FFFF_FFFF_FFFF;
    if (ab > EXP_MASK) return CANON_NAN;
    if (ab == EXP_MASK) return if (signOfBits(a)) CANON_NAN else 0x7FF0_0000_0000_0000;
    if (ab == 0) return 0xFFF0_0000_0000_0000; // -inf
    if (signOfBits(a)) return CANON_NAN;
    if (ab == 0x3FF0_0000_0000_0000) return 0;
    const l = logDD(ab);
    return canonValue(ddToF64(l));
}

pub fn log2F64(a: u64) u64 {
    const ab = a & 0x7FFF_FFFF_FFFF_FFFF;
    if (ab > EXP_MASK) return CANON_NAN;
    if (ab == EXP_MASK) return if (signOfBits(a)) CANON_NAN else 0x7FF0_0000_0000_0000;
    if (ab == 0) return 0xFFF0_0000_0000_0000;
    if (signOfBits(a)) return CANON_NAN;
    if (ab == 0x3FF0_0000_0000_0000) return 0;
    // Exact powers of two (including subnormals) have an exact integer log2.
    if ((ab & FRAC_MASK) == 0) {
        const e: i32 = @as(i32, @intCast((ab >> 52) & 0x7FF)) - 1023;
        return canonValue(@as(f64, @floatFromInt(e)));
    }
    const l = logDD(ab);
    const inv = DD{ .hi = INV_LN2_HI, .lo = INV_LN2_LO };
    const q = ddMul(l, inv);
    return canonValue(ddToF64(q));
}

// ---------------------------------------------------------------------------
// pow

inline fn isIntegerBits(a: u64) bool {
    const ab = a & 0x7FFF_FFFF_FFFF_FFFF;
    if (ab == 0 or ab >= EXP_MASK) return false;
    const e: i32 = @as(i32, @intCast((ab >> 52) & 0x7FF)) - 1023;
    if (e < 0) return false;
    if (e >= 52) return true;
    const frac_bits: u6 = @intCast(52 - e);
    const mask = (@as(u64, 1) << frac_bits) - 1;
    return (ab & mask) == 0;
}
inline fn isOddIntegerBits(a: u64) bool {
    const ab = a & 0x7FFF_FFFF_FFFF_FFFF;
    if (ab == 0 or ab >= EXP_MASK) return false;
    const e: i32 = @as(i32, @intCast((ab >> 52) & 0x7FF)) - 1023;
    if (e < 0) return false;
    if (e >= 53) return false; // |y| >= 2^53 is even (spacing >= 2)
    const shift: u6 = @intCast(52 - e);
    return ((ab >> shift) & 1) != 0;
}

inline fn expFromDD(z: DD) u64 {
    if (z.hi > 709.79) return 0x7FF0_0000_0000_0000;
    if (z.hi < -746.0) return 0;
    const kf = roundEvenF64(z.hi * INV_LN2_HI);
    const k: i32 = @intCast(roundEvenI64(kf));
    const ln2 = DD{ .hi = LN2_HI, .lo = LN2_LO };
    const r = ddSub(z, ddMulF(ln2, kf));
    const e = expPoly(r);
    return scaleRound(e, k);
}

pub fn powF64(xb: u64, yb: u64) u64 {
    const y = fromBits(yb);
    const axb = xb & 0x7FFF_FFFF_FFFF_FFFF;
    const ayb = yb & 0x7FFF_FFFF_FFFF_FFFF;
    // y == 0 -> 1 for every x (including NaN)
    if (ayb == 0) return 0x3FF0_0000_0000_0000;
    if (xb == 0x3FF0_0000_0000_0000) return 0x3FF0_0000_0000_0000; // +1^y = 1
    if (ayb > EXP_MASK) return CANON_NAN;
    if (axb > EXP_MASK) return CANON_NAN; // NaN base (y != 0)
    const xneg = signOfBits(xb);
    const yneg = signOfBits(yb);
    const y_abs_inf = ayb == EXP_MASK;
    const x_abs_inf = axb == EXP_MASK;
    if (y_abs_inf) {
        if (axb == 0x3FF0_0000_0000_0000) return 0x3FF0_0000_0000_0000; // (-1)^+-inf = 1
        const ax_gt1 = axb > 0x3FF0_0000_0000_0000;
        if (ax_gt1) return if (yneg) 0 else 0x7FF0_0000_0000_0000;
        return if (yneg) 0x7FF0_0000_0000_0000 else 0;
    }
    if (x_abs_inf) {
        if (!xneg) return if (yneg) 0 else 0x7FF0_0000_0000_0000;
        // (-inf)^y
        if (isIntegerBits(yb)) {
            const odd = isOddIntegerBits(yb);
            if (yneg) return if (odd) SIGN_BIT else 0;
            return if (odd) 0xFFF0_0000_0000_0000 else 0x7FF0_0000_0000_0000;
        }
        return if (yneg) 0 else 0x7FF0_0000_0000_0000;
    }
    if (axb == 0) {
        // zero base
        const odd = isIntegerBits(yb) and isOddIntegerBits(yb);
        const neg_res = xneg and odd;
        if (yneg) {
            if (neg_res) return 0xFFF0_0000_0000_0000;
            return 0x7FF0_0000_0000_0000;
        }
        if (neg_res) return SIGN_BIT;
        return 0;
    }
    var neg_res = false;
    if (xneg) {
        if (!isIntegerBits(yb)) return CANON_NAN;
        neg_res = isOddIntegerBits(yb);
    }
    const l = logDD(axb);
    // A huge exponent can overflow the f64 product before the DD multiply;
    // decide the direction from the sign of log(|x|) * y instead.
    const approx = l.hi * y;
    if (isNanF(approx) or (toBits(approx) & 0x7FFF_FFFF_FFFF_FFFF) == EXP_MASK) {
        const prod_neg = ((toBits(l.hi) ^ toBits(y)) & SIGN_BIT) != 0;
        if (prod_neg) return if (neg_res) SIGN_BIT else 0;
        return if (neg_res) 0xFFF0_0000_0000_0000 else 0x7FF0_0000_0000_0000;
    }
    const z = ddMulF(l, y);
    // Overflow / underflow short cuts before the DD reduction.
    if (z.hi > 709.79) return if (neg_res) 0xFFF0_0000_0000_0000 else 0x7FF0_0000_0000_0000;
    if (z.hi < -746.0) return if (neg_res) SIGN_BIT else 0;
    var rb = expFromDD(z);
    if (neg_res) rb |= SIGN_BIT;
    return rb;
}

// ---------------------------------------------------------------------------
// sinh / cosh / tanh

/// exp(v) as a DD value (normal range) for hyperbolics. Takes a DD argument
/// so the low part of x - ln2 is not lost for large x.
inline fn expDDNormal(v: DD) DD {
    const kf = roundEvenF64(v.hi * INV_LN2_HI);
    const k: i32 = @intCast(roundEvenI64(kf));
    const ln2 = DD{ .hi = LN2_HI, .lo = LN2_LO };
    const r = ddSub(v, ddMulF(ln2, kf));
    const e = expPoly(r);
    // result is normal in this range; scaling is exact for hi and lo where lo
    // stays normal (far above underflow for the values used here).
    const hi = scalbnF64(e.hi, k);
    var lo: f64 = 0.0;
    if (e.lo != 0.0) {
        const lb = toBits(e.lo);
        const le: i32 = @as(i32, @intCast((lb >> 52) & 0x7FF)) - 1023 + k;
        if (le > -1022) lo = scalbnF64(e.lo, k) else if (le >= -1074) lo = scalbnF64(e.lo, k);
    }
    return .{ .hi = hi, .lo = lo };
}

inline fn sinhCoshDD(x: f64) struct { s: DD, c: DD } {
    // x >= 0
    // sinh(x) = e^(x-ln2) - e^(-x+ln2); cosh = sum
    const v1d = ddSub(dd(x), DD{ .hi = LN2_HI, .lo = LN2_LO });
    const a = expDDNormal(v1d);
    const v2d = ddSub(dd(-x), DD{ .hi = LN2_HI, .lo = LN2_LO });
    const v2f = ddToF64(v2d);
    var b: DD = .{ .hi = 0.0, .lo = 0.0 };
    if (v2f > -745.0) b = expDDNormal(v2d);
    const s = ddSub(a, b);
    const c = ddAdd(a, b);
    return .{ .s = s, .c = c };
}

pub fn sinhF64(a: u64) u64 {
    const ab = a & 0x7FFF_FFFF_FFFF_FFFF;
    if (ab > EXP_MASK) return CANON_NAN;
    if (ab == EXP_MASK) return a; // +-inf
    if (ab == 0) return a; // +-0 preserved
    const x = fromBits(a);
    const neg = signOfBits(a);
    const ax = absF(x);
    if (ax > 710.48) return if (neg) 0xFFF0_0000_0000_0000 else 0x7FF0_0000_0000_0000;
    if (ax < 0.5) {
        // DD Taylor: x + x^3/3! + x^5/5! + ...
        const xd = dd(ax);
        const x2 = ddSqr(xd);
        var term = xd;
        var sum = xd;
        var n: u32 = 3;
        while (n <= 25) : (n += 2) {
            term = ddDivF(ddMul(term, x2), @as(f64, @floatFromInt((n - 1) * n)));
            sum = ddAdd(sum, term);
        }
        var out = toBits(ddToF64(sum));
        if (neg) out |= SIGN_BIT;
        return canonFromBits(out);
    }
    const sc = sinhCoshDD(ax);
    var out = canonValue(ddToF64(sc.s));
    // Near the overflow threshold the internal DD sum can collapse to NaN
    // (inf - inf); the mathematical result there is simply +inf.
    if ((out & 0x7FFF_FFFF_FFFF_FFFF) > EXP_MASK) out = 0x7FF0_0000_0000_0000;
    if (neg) out |= SIGN_BIT;
    return out;
}

pub fn coshF64(a: u64) u64 {
    const ab = a & 0x7FFF_FFFF_FFFF_FFFF;
    if (ab > EXP_MASK) return CANON_NAN;
    if (ab == EXP_MASK) return 0x7FF0_0000_0000_0000;
    if (ab == 0) return 0x3FF0_0000_0000_0000;
    const ax = absF(fromBits(a));
    if (ax > 710.48) return 0x7FF0_0000_0000_0000;
    if (ax < 0.5) {
        const xd = dd(ax);
        const x2 = ddSqr(xd);
        var term = dd(1.0);
        var sum = dd(1.0);
        var n: u32 = 2;
        while (n <= 26) : (n += 2) {
            term = ddDivF(ddMul(term, x2), @as(f64, @floatFromInt((n - 1) * n)));
            sum = ddAdd(sum, term);
        }
        return canonValue(ddToF64(sum));
    }
    const sc = sinhCoshDD(ax);
    var out = canonValue(ddToF64(sc.c));
    if ((out & 0x7FFF_FFFF_FFFF_FFFF) > EXP_MASK) out = 0x7FF0_0000_0000_0000;
    return out;
}

pub fn tanhF64(a: u64) u64 {
    const ab = a & 0x7FFF_FFFF_FFFF_FFFF;
    if (ab > EXP_MASK) return CANON_NAN;
    if (ab == EXP_MASK) {
        if (signOfBits(a)) return 0xBFF0_0000_0000_0000;
        return 0x3FF0_0000_0000_0000;
    }
    if (ab == 0) return a; // +-0 preserved
    const neg = signOfBits(a);
    const ax = absF(fromBits(a));
    if (ax > 20.0) {
        return if (neg) 0xBFF0_0000_0000_0000 else 0x3FF0_0000_0000_0000;
    }
    var out: u64 = undefined;
    if (ax < 0.5) {
        const xd = dd(ax);
        const x2 = ddSqr(xd);
        // sinh = x + x^3/3! + x^5/5! ... ; cosh = 1 + x^2/2! + x^4/4! ...
        var ts = xd;
        var ss = xd;
        var n: u32 = 3;
        while (n <= 25) : (n += 2) {
            ts = ddDivF(ddMul(ts, x2), @as(f64, @floatFromInt((n - 1) * n)));
            ss = ddAdd(ss, ts);
        }
        var tc = dd(1.0);
        var sc = dd(1.0);
        var m: u32 = 2;
        while (m <= 26) : (m += 2) {
            tc = ddDivF(ddMul(tc, x2), @as(f64, @floatFromInt((m - 1) * m)));
            sc = ddAdd(sc, tc);
        }
        out = canonValue(ddToF64(ddDiv(ss, sc)));
    } else {
        // tanh(x) = (1 - e^-2x) / (1 + e^-2x)
        const v = -2.0 * ax;
        if (v < -745.0) {
            out = 0x3FF0_0000_0000_0000;
        } else {
            const ud = expDDNormal(dd(v));
            const num = ddSub(dd(1.0), ud);
            const den = ddAdd(dd(1.0), ud);
            out = canonValue(ddToF64(ddDiv(num, den)));
        }
    }
    if (neg) out |= SIGN_BIT;
    return out;
}
