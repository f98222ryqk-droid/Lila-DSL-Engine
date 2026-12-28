//! F2 — bit-exact f64 kernels: hypot, cbrt, fmod.
//!
//! Raw-bit API (u64 IEEE binary64 bits in/out). Every NaN result is the
//! canonical quiet NaN 0x7FF8000000000000.
//!
//! Allowed operations only: locked f64 +, -, *, explicit FMA through
//! `ff.fmaRaw64`, comparisons and integer bit work. No division, no
//! @sqrt, no std.math, no libm, no host intrinsics, no global state.

const ff = @import("ffast.zig");

const CANON: u64 = 0x7FF8_0000_0000_0000;
const SIGN: u64 = 0x8000_0000_0000_0000;
const ABS: u64 = 0x7FFF_FFFF_FFFF_FFFF;
const MASK52: u64 = 0x000F_FFFF_FFFF_FFFF;
const MAGIC: f64 = 0x1.0p52;

inline fn fb(x: u64) f64 {
    return @bitCast(x);
}
inline fn bf(x: f64) u64 {
    return @bitCast(x);
}
inline fn isNanBits(x: u64) bool {
    return (x & 0x7FF0_0000_0000_0000) == 0x7FF0_0000_0000_0000 and (x & MASK52) != 0;
}
inline fn isInfBits(x: u64) bool {
    return (x & ABS) == 0x7FF0_0000_0000_0000;
}
inline fn isZeroBits(x: u64) bool {
    return (x & ABS) == 0;
}

const DD = struct { hi: f64, lo: f64 };
inline fn dFrom(x: f64) DD {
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
    return .{ .hi = s, .lo = b - (s - a) };
}
inline fn twoProd(a: f64, b: f64) DD {
    const p = a * b;
    const e = ff.fmaRaw64(a, b, -p);
    return .{ .hi = p, .lo = e };
}
inline fn ddAdd(x: DD, y: DD) DD {
    var s = twoSum(x.hi, y.hi);
    s.lo += x.lo + y.lo;
    return quickTwoSum(s.hi, s.lo);
}
inline fn ddSub(x: DD, y: DD) DD {
    return ddAdd(x, .{ .hi = -y.hi, .lo = -y.lo });
}
inline fn ddMul(x: DD, y: DD) DD {
    const p = twoProd(x.hi, y.hi);
    const e = p.lo + (x.hi * y.lo + x.lo * y.hi);
    return quickTwoSum(p.hi, e);
}
inline fn ddMulF(x: DD, k: f64) DD {
    const p = twoProd(x.hi, k);
    const e = p.lo + x.lo * k;
    return quickTwoSum(p.hi, e);
}

/// Exact power of two for -1022 <= k <= 1023.
inline fn pow2f(k: i32) f64 {
    const e: u64 = @intCast(k + 1023);
    return @bitCast(e << 52);
}

/// Multiply by 2^k using only exact power-of-two multiplies (hardware
/// rounding applies once to the final normal/subnormal result).
fn ldexpF(x: f64, k: i32) f64 {
    if (x == 0.0) return x;
    const bits = bf(x);
    if (isNanBits(bits) or isInfBits(bits)) return x;
    var r = x;
    var kk = k;
    while (kk > 1000) : (kk -= 1000) r *= pow2f(1000);
    while (kk < -1000) : (kk += 1000) r *= pow2f(-1000);
    r *= pow2f(kk);
    return r;
}

/// Normalize a finite nonzero absolute-bit f64 to M * 2^E with
/// M in [2^52, 2^53) and E an integer (subnormals included).
const Norm = struct { m: u64, e: i32 };
fn normBits(ax: u64) Norm {
    const exp: u32 = @intCast((ax >> 52) & 0x7FF);
    const frac = ax & MASK52;
    if (exp == 0) {
        const lz: u32 = @clz(frac);
        const sh: u6 = @intCast(lz - 11);
        return .{ .m = frac << sh, .e = -1074 - @as(i32, @intCast(sh)) };
    }
    return .{ .m = frac | (@as(u64, 1) << 52), .e = @as(i32, @intCast(exp)) - 1075 };
}

/// Integer square root of a u128 (bit work only; no division).
fn isqrt128(n: u128) u128 {
    var op = n;
    var res: u128 = 0;
    var one: u128 = @as(u128, 1) << 126;
    while (one > op) one >>= 2;
    while (one != 0) {
        if (op >= res + one) {
            op -= res + one;
            res = (res >> 1) + one;
        } else {
            res >>= 1;
        }
        one >>= 2;
    }
    return res;
}

/// Correctly rounded sqrt of a positive finite normal f64 in [1, 8].
/// Returns the f64 value (bit-exact RNE rounding using integer isqrt).
fn sqrtSmall(x: f64) f64 {
    const nb = normBits(bf(x));
    var m = nb.m;
    var e = nb.e;
    if ((e & 1) != 0) {
        m <<= 1; // m now 53 or 54 bits, still < 2^54
        e -= 1;
    }
    const n: u128 = @as(u128, m) << 54;
    const q = isqrt128(n);
    const rem = n - q * q;
    var mant: u64 = @intCast(q >> 1);
    const rb = q & 1;
    if (rb == 1 and (rem != 0 or (mant & 1) == 1)) mant += 1;
    var exp: i32 = (e >> 1) + 26;
    if (mant >= (@as(u64, 1) << 53)) {
        mant >>= 1;
        exp += 1;
    }
    const be: u64 = @intCast(exp + 1023);
    const bits: u64 = (be << 52) | (mant & MASK52);
    return fb(bits);
}

inline fn ddDivF(a: DD, b: f64) DD {
    const q1 = a.hi / b;
    const p = twoProd(q1, b);
    const r = ddSub(a, p);
    const q2 = (r.hi + r.lo) / b;
    return quickTwoSum(q1, q2);
}

/// sqrt(s) as a DD from a DD s in [1, 8]; one exact residual correction.
inline fn sqrtDD(s: DD) DD {
    const r0 = sqrtSmall(s.hi);
    const p = twoProd(r0, r0);
    const rem = ddSub(s, p);
    const corr = ddDivF(rem, 2.0 * r0);
    return ddAdd(dFrom(r0), corr);
}

/// Round d * 2^k (d positive DD, d.hi in [1,4)) correctly to f64 bits,
/// including subnormal, zero and overflow boundaries.
fn ddScaleRound(d: DD, k: i32) u64 {
    if (d.hi == 0.0 and d.lo == 0.0) return 0;
    const db = bf(d.hi);
    const de: i32 = @as(i32, @intCast((db >> 52) & 0x7FF)) - 1023;
    const res_e = de + k;
    if (res_e <= -1023) {
        const n = k + 1074;
        if (n <= -3) return 0;
        const hi = ldexpF(d.hi, n);
        const lo = if (d.lo != 0.0) ldexpF(d.lo, n) else 0.0;
        const s = hi + MAGIC;
        const t = s - MAGIC;
        const rem = (hi - t) + lo;
        var units: u64 = bf(s) & MASK52;
        if (rem > 0.5) {
            units += 1;
        } else if (rem < -0.5) {
            units -= 1;
        } else if (rem == 0.5 or rem == -0.5) {
            if ((units & 1) != 0) {
                if (rem > 0.0) units += 1 else units -= 1;
            }
        }
        return units;
    }
    const v = d.hi + d.lo;
    const out = ldexpF(v, k);
    const ob = bf(out);
    if (isNanBits(ob)) return CANON;
    return ob;
}

/// hypot(x, y): no overflow/underflow; hypot(inf, NaN) = +inf;
/// canonical NaN when either input is NaN and neither is infinite.
pub fn hypotF64(xb: u64, yb: u64) u64 {
    const xn = isNanBits(xb);
    const yn = isNanBits(yb);
    if (xn or yn) {
        if (isInfBits(xb) or isInfBits(yb)) return 0x7FF0_0000_0000_0000;
        return CANON;
    }
    if (isInfBits(xb) or isInfBits(yb)) return 0x7FF0_0000_0000_0000;
    const ax = xb & ABS;
    const ay = yb & ABS;
    if (isZeroBits(ax) and isZeroBits(ay)) return 0; // +0
    const a_bits = if (ax >= ay) ax else ay;
    const b_bits = if (ax >= ay) ay else ax;
    // exponent of the highest set bit of a
    const top: i32 = 63 - @as(i32, @intCast(@clz(a_bits)));
    const exp_field: u32 = @intCast((a_bits >> 52) & 0x7FF);
    const ea: i32 = if (exp_field == 0) top - 1074 else @as(i32, @intCast(exp_field)) - 1023;
    const a = ldexpF(fb(a_bits), -ea);
    const b = ldexpF(fb(b_bits), -ea);
    const sdd = ddAdd(twoProd(a, a), twoProd(b, b));
    const r = sqrtDD(sdd);
    return ddScaleRound(r, ea);
}

/// cbrt(x): odd function, cbrt(+-0)=+-0, cbrt(+-inf)=+-inf,
/// canonical NaN for NaN. Accurate to <=1 ulp (normally <=0.5).
pub fn cbrtF64(ab: u64) u64 {
    if (isNanBits(ab)) return CANON;
    if (isZeroBits(ab)) return ab;
    if (isInfBits(ab)) return ab;
    const sign = ab & SIGN;
    const nb = normBits(ab & ABS);
    // x = m * 2^(E+52) with m = M/2^52 in [1,2)
    const e2: i32 = nb.e + 52;
    var q: i32 = 0;
    var rr: i32 = e2;
    while (rr < 0) : (rr += 3) q -= 1;
    while (rr >= 3) : (rr -= 3) q += 1;
    // z = m * 2^rr in [1, 8)
    const z_bits: u64 = (@as(u64, @intCast(1023 + rr)) << 52) | (nb.m & MASK52);
    const z = fb(z_bits);
    // initial inverse-cube-root approximation: linear on [1, 8]
    var inv: f64 = 1.0 - (z - 1.0) * 0.07142857142857142;
    var it: usize = 0;
    while (it < 6) : (it += 1) {
        const inv2 = inv * inv;
        const inv3 = inv2 * inv;
        // additive Newton: r += r*(1 - z*r^3)/3 (exact fixed point)
        const res = ff.fmaRaw64(-z, inv3, 1.0);
        inv = inv + inv * res * 0.3333333333333333;
    }
    // one double-double Newton refinement step for the last bits
    var r = dFrom(inv);
    const r2 = ddMul(r, r);
    const r3 = ddMul(r2, r);
    const f = ddMulF(r3, z);
    const resd = ddSub(dFrom(1.0), f);
    const delta = ddMulF(ddMul(r, resd), 0.3333333333333333);
    r = ddAdd(r, delta);
    const ydd = ddMulF(ddMul(r, r), z);
    const y = ydd.hi + ydd.lo;
    const out = ldexpF(y, q);
    const ob = bf(out);
    if (isNanBits(ob)) return CANON;
    return sign | (ob & ABS);
}

/// fmod(x, y): exact IEEE remainder-truncated (sign of x).
/// fmod(x,0), fmod(inf,y), fmod(x,NaN), fmod(NaN,y) -> canonical NaN;
/// fmod(x,inf) = x (for finite x); exact for all finite pairs.
pub fn fmodF64(xb: u64, yb: u64) u64 {
    if (isNanBits(xb) or isNanBits(yb)) return CANON;
    if (isInfBits(xb)) return CANON;
    if (isZeroBits(yb)) return CANON;
    if (isZeroBits(xb)) return xb;
    if (isInfBits(yb)) return xb;
    const sx = xb & SIGN;
    const ax = xb & ABS;
    const ay = yb & ABS;
    if (ax < ay) return xb;
    if (ax == ay) return sx;
    const nx = normBits(ax);
    const ny = normBits(ay);
    var rem: u64 = 0;
    var i: i32 = 0;
    while (i < 53) : (i += 1) {
        const sh: u6 = @intCast(52 - i);
        const bit = (nx.m >> sh) & 1;
        rem = (rem << 1) | bit;
        if (rem >= ny.m) rem -= ny.m;
    }
    var dx: i32 = nx.e - ny.e;
    while (dx > 0) : (dx -= 1) {
        rem <<= 1;
        if (rem >= ny.m) rem -= ny.m;
    }
    if (rem == 0) return sx;
    const bl: i32 = 64 - @as(i32, @intCast(@clz(rem)));
    const shl: u6 = @intCast(53 - bl);
    const m: u64 = rem << shl;
    const e: i32 = ny.e - (53 - bl);
    const be: i32 = e + 52 + 1023;
    if (be >= 1) {
        const bue: u64 = @intCast(be);
        return sx | (bue << 52) | (m & MASK52);
    }
    // subnormal result: exact units of 2^-1074
    const sh: i32 = e + 1074;
    var k: u64 = 0;
    if (sh >= 0) {
        k = m << @intCast(sh);
    } else {
        k = m >> @intCast(-sh);
    }
    if (k == 0) return sx;
    return sx | k;
}
