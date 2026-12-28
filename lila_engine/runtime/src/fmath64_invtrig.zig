//! F2 — bit-exact f64 inverse-trig kernels (asin, acos, atan2).
//!
//! Raw-bit API: inputs are IEEE binary64 bits, outputs are binary64 bits.
//! Every NaN result is canonicalized to 0x7FF8000000000000. Only locked
//! IEEE +, -, *, explicit FMA (through ffast.fmaRaw64), comparisons and
//! integer bit work are used. No std.math, no libm, no host intrinsics.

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

// fdlibm atan polynomial coefficients (|reduced| <= ~0.4375).
const AT0: f64 = 3.33333333333329318027e-01;
const AT1: f64 = -1.99999999998764832476e-01;
const AT2: f64 = 1.42857142725034663711e-01;
const AT3: f64 = -1.11111104054623557880e-01;
const AT4: f64 = 9.09088713343650656196e-02;
const AT5: f64 = -7.69187620504482999495e-02;
const AT6: f64 = 6.66107313738753120669e-02;
const AT7: f64 = -5.83357013379057348645e-02;
const AT8: f64 = 4.97687799461593236017e-02;
const AT9: f64 = -3.65315727442169155270e-02;
const AT10: f64 = 1.62858201153657823623e-02;

const ATAN_HI = [4]f64{
    4.63647609000806093515e-01,
    7.85398163397448278999e-01,
    9.82793723247329054082e-01,
    1.57079632679489655800e+00,
};
const ATAN_LO = [4]f64{
    2.26987774529616870924e-17,
    3.06161699786838301793e-17,
    1.39033110312309984516e-17,
    6.12323399573676603587e-17,
};

const PS0: f64 = 1.66666666666666657415e-01;
const PS1: f64 = -3.25565818622400915405e-01;
const PS2: f64 = 2.01212532134862925881e-01;
const PS3: f64 = -4.00555345006794114027e-02;
const PS4: f64 = 7.91534994289814532176e-04;
const PS5: f64 = 3.47933107596021167570e-05;
const QS1: f64 = -2.40339491173441421878e+00;
const QS2: f64 = 2.02094576023350569471e+00;
const QS3: f64 = -6.88283971605453293030e-01;
const QS4: f64 = 7.70381505559019352791e-02;

inline fn fromBits(b: u64) f64 {
    return @bitCast(b);
}
inline fn toBits(x: f64) u64 {
    return @bitCast(x);
}
inline fn absF(x: f64) f64 {
    return fromBits(toBits(x) & ABS_MASK);
}
inline fn isNanBits(b: u64) bool {
    return (b & EXP_MASK) == EXP_MASK and (b & FRAC_MASK) != 0;
}
inline fn isInfBits(b: u64) bool {
    return (b & ABS_MASK) == EXP_MASK;
}
inline fn signBit(b: u64) bool {
    return (b & SIGN) != 0;
}
inline fn canon(x: f64) u64 {
    if (x != x) return CANON_NAN;
    return toBits(x);
}

/// Square root of a positive finite f64 using Newton + FMA only.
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

fn pqRatio(t: f64) f64 {
    const p = t * (PS0 + t * (PS1 + t * (PS2 + t * (PS3 + t * (PS4 + t * PS5)))));
    const q = 1.0 + t * (QS1 + t * (QS2 + t * (QS3 + t * QS4)));
    return p / q;
}

/// asin(x) for |x| < 0.5 (fdlibm small branch).
inline fn asinSmall(x: f64) f64 {
    const t = x * x;
    const r = pqRatio(t);
    return x + x * r;
}

/// asin(x) for 0.5 <= |x| < 1 using t = (1-|x|)/2 <= 0.25.
fn asinLargeFromT(t: f64, x_abs: f64) f64 {
    const s = sqrtPos(t);
    if (x_abs > 0.975) {
        const w = pqRatio(t);
        return PI_2_HI - (2.0 * (s + s * w) - PI_2_LO);
    }
    const w = fromBits(toBits(s) & 0xFFFF_FFFF_0000_0000);
    const c = (t - w * w) / (s + w);
    const r = pqRatio(t);
    const p = 2.0 * s * r - (PI_2_LO - 2.0 * c);
    const q = PI_4_HI - 2.0 * w;
    return PI_4_HI - (p - q);
}

fn atanValue(x: f64) f64 {
    const ax = absF(x);
    if (ax == 0.0) return x;
    if (ax >= 2.0e19) {
        return if (signBit(toBits(x))) -PI_2_HI else PI_2_HI;
    }
    var z = ax;
    var id: i32 = -1;
    if (ax < 0.4375) {
        id = -1;
    } else if (ax < 1.1875) {
        if (ax < 0.6875) {
            id = 0;
            z = (2.0 * ax - 1.0) / (2.0 + ax);
        } else {
            id = 1;
            z = (ax - 1.0) / (ax + 1.0);
        }
    } else if (ax < 2.4375) {
        id = 2;
        z = (ax - 1.5) / (1.0 + 1.5 * ax);
    } else {
        id = 3;
        z = -1.0 / ax;
    }
    const z2 = z * z;
    const w = z2 * z2;
    const s1 = z2 * (AT0 + w * (AT2 + w * (AT4 + w * (AT6 + w * (AT8 + w * AT10)))));
    const s2 = w * (AT1 + w * (AT3 + w * (AT5 + w * (AT7 + w * AT9))));
    var r: f64 = undefined;
    if (id < 0) {
        r = z - z * (s1 + s2);
        // z == ax here (with sign of x applied by caller); restore sign.
        if (signBit(toBits(x))) r = -r;
    } else {
        const k: usize = @intCast(id);
        r = ATAN_HI[k] - ((z * (s1 + s2) - ATAN_LO[k]) - z);
        if (signBit(toBits(x))) r = -r;
    }
    return r;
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
    var r: f64 = undefined;
    if (ab < 0x3FE0_0000_0000_0000) { // |x| < 0.5 (includes subnormals, tiny)
        r = asinSmall(x);
    } else {
        const t = (1.0 - x) * 0.5;
        r = asinLargeFromT(t, x);
    }
    if (neg) r = -r;
    return canon(r);
}

pub fn acosF64(a: u64) u64 {
    const b = a;
    if (isNanBits(b)) return CANON_NAN;
    const neg = signBit(b);
    const ab = b & ABS_MASK;
    if (ab > 0x3FF0_0000_0000_0000) return CANON_NAN; // |x| > 1 or inf
    if (ab == 0x3FF0_0000_0000_0000) { // ±1
        return if (neg) toBits(PI_HI) else 0;
    }
    const sx = if (neg) -fromBits(ab) else fromBits(ab);
    var r: f64 = undefined;
    if (ab < 0x3FE0_0000_0000_0000) { // |x| < 0.5
        if (ab < 0x3C60_0000_0000_0000) { // |x| < 2^-57: pi/2
            r = PI_2_HI;
        } else {
            const s = asinSmall(fromBits(ab));
            if (neg) {
                r = PI_2_HI + (s - PI_2_LO);
            } else {
                r = PI_2_HI - (s - PI_2_LO);
            }
        }
    } else if (!neg) { // x >= 0.5: acos(x) = 2*asin(sqrt((1-x)/2))
        const t = (1.0 - sx) * 0.5;
        const s = sqrtPos(t);
        const as = s + s * pqRatio(t);
        r = 2.0 * as;
    } else { // x <= -0.5: acos(x) = pi - 2*asin(sqrt((1+x)/2))
        const t = (1.0 + sx) * 0.5;
        const s = sqrtPos(t);
        const as = s + s * pqRatio(t);
        r = PI_HI - (2.0 * as - PI_LO);
    }
    return canon(r);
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
    // The ratio may overflow to +inf or underflow to +0; atanValue handles
    // both ends correctly (pi/2 for inf, 0 for zero), so no early cutoff.
    const r = atanValue(y / x);
    var res: f64 = undefined;
    if (!xsign) {
        res = if (ysign) -r else r;
    } else {
        if (!ysign) {
            res = PI_HI - (r - PI_LO);
        } else {
            res = -(PI_HI - (r - PI_LO));
        }
    }
    return canon(res);
}
