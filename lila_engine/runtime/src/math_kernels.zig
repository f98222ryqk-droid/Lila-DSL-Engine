//! E10.4 — pure-f32 math kernels for the functions carts call most.
//!
//! The kernels use only f32 arithmetic, integer bit work and the single
//! explicit FMA leaf (`ffast.fma`). They do not use f64, libm, std.math,
//! @sin/@exp or any float mode switch. Outputs are canonical NaN on NaN.
//!
//! These kernels are an opt-in runtime module. The shipped exact path
//! (`fmath64.zig` / `ffast.zig`) is unchanged, so default carts, goldens and
//! shaders keep their bytes. `scripts/test_e10_4.sh` measures each kernel
//! against the reference implementation and clocks it against the current
//! path; slower kernels stay out of the default path.
//!
//! TRIG GROUP: sin, cos, tan, atan2.

const std = @import("std");
const ff = @import("ffast.zig");

const NAN_BITS: u32 = 0x7FC0_0000;
const INF_BITS: u32 = 0x7F80_0000;

inline fn fma(a: f32, b: f32, c: f32) f32 {
    return @bitCast(ff.fma(@bitCast(a), @bitCast(b), @bitCast(c)));
}

inline fn absBits(b: u32) u32 {
    return b & 0x7FFF_FFFF;
}

inline fn isNanBits(b: u32) bool {
    return absBits(b) > INF_BITS;
}

inline fn canonBits(b: u32) u32 {
    return if (isNanBits(b)) NAN_BITS else b;
}

// 2/pi rounded to f32: q = round(x * INV_PI_2) for |x| <= TRIG_MAX.
const INV_PI_2: f32 = 0.6366197466850281; // 0x3F22F983

// pi/2 split into six f32 limbs, each with at most 11 significant bits, so
// every limb * q is exact in f32 for |q| <= 8191. The sum covers pi/2 to
// about 76 bits, which keeps the reduced r accurate even next to a zero of
// sin/cos at the edge of the domain.
const PI2_0: f32 = 1.5703125; // 0x3FC90000
const PI2_1: f32 = 0.0004837512969970703; // 0x39FDA000
const PI2_2: f32 = 7.549533620476723e-08; // 0x33A22000
const PI2_3: f32 = 2.5632829192545614e-12; // 0x2C346000
const PI2_4: f32 = 6.120321263680673e-17; // 0x248D2000
const PI2_5: f32 = 2.9116757561866574e-20; // 0x1F098000

const PI: f32 = 3.1415927410125732; // 0x40490FDB
const PI_2: f32 = 1.5707963705062866; // 0x3FC90FDB
const PI_4: f32 = 0.7853981852531433; // 0x3F490FDB
const THREE_PI_4: f32 = 2.356194496154785; // 0x4016CBE4

/// Declared meaningful finite domain for sin/cos/tan (radians).
pub const TRIG_MAX: f32 = 10000.0;

const Reduced = struct { r: f32, q: i32 };

inline fn reduceWithQ(x: f32, qf: f32) f32 {
    var r = fma(-qf, PI2_0, x);
    r = fma(-qf, PI2_1, r);
    r = fma(-qf, PI2_2, r);
    r = fma(-qf, PI2_3, r);
    r = fma(-qf, PI2_4, r);
    r = fma(-qf, PI2_5, r);
    return r;
}

inline fn reducePi2(x: f32) Reduced {
    var q: i32 = @intFromFloat(@round(x * INV_PI_2));
    var qf: f32 = @floatFromInt(q);
    var r = reduceWithQ(x, qf);
    if (r > PI_4) {
        q += 1;
        qf += 1.0;
        r = reduceWithQ(x, qf);
    } else if (r < -PI_4) {
        q -= 1;
        qf -= 1.0;
        r = reduceWithQ(x, qf);
    }
    return .{ .r = r, .q = q };
}

inline fn sinPoly(r: f32) f32 {
    const r2 = r * r;
    var p: f32 = 1.6059044e-10; // 1/13!
    p = fma(r2, p, -2.5052108e-8); // -1/11!
    p = fma(r2, p, 2.7557319e-6); // 1/9!
    p = fma(r2, p, -1.9841270e-4); // -1/7!
    p = fma(r2, p, 8.3333338e-3); // 1/5!
    p = fma(r2, p, -1.6666667e-1); // -1/3!
    return fma(r * r2, p, r);
}

inline fn cosPoly(r: f32) f32 {
    const r2 = r * r;
    var p: f32 = 2.0876757e-9; // 1/12!
    p = fma(r2, p, -2.7557319e-7); // -1/10!
    p = fma(r2, p, 2.4801588e-5); // 1/8!
    p = fma(r2, p, -1.3888889e-3); // -1/6!
    p = fma(r2, p, 4.1666668e-2); // 1/4!
    p = fma(r2, p, -0.5); // -1/2!
    return fma(r2, p, 1.0);
}

inline fn sinBitsChecked(b: u32) u32 {
    if (isNanBits(b)) return NAN_BITS;
    if (absBits(b) == INF_BITS) return NAN_BITS;
    if (absBits(b) == 0) return b; // sin(+-0) = +-0
    if (absBits(b) > @as(u32, @bitCast(TRIG_MAX))) return NAN_BITS;
    const x: f32 = @bitCast(b);
    const red = reducePi2(x);
    const s = sinPoly(red.r);
    const c = cosPoly(red.r);
    const qm: u2 = @intCast(@mod(red.q, 4));
    const v = switch (qm) {
        0 => s,
        1 => c,
        2 => -s,
        3 => -c,
    };
    return canonBits(@bitCast(v));
}

inline fn cosBitsChecked(b: u32) u32 {
    if (isNanBits(b)) return NAN_BITS;
    if (absBits(b) == INF_BITS) return NAN_BITS;
    if (absBits(b) == 0) return 0x3F80_0000; // cos(+-0) = 1
    if (absBits(b) > @as(u32, @bitCast(TRIG_MAX))) return NAN_BITS;
    const x: f32 = @bitCast(b);
    const red = reducePi2(x);
    const s = sinPoly(red.r);
    const c = cosPoly(red.r);
    const qm: u2 = @intCast(@mod(red.q, 4));
    const v = switch (qm) {
        0 => c,
        1 => -s,
        2 => -c,
        3 => s,
    };
    return canonBits(@bitCast(v));
}

/// sin(x), pure f32. Valid on |x| <= TRIG_MAX (finite); outside returns NaN.
pub fn sin(x: f32) f32 {
    return @bitCast(sinBitsChecked(@bitCast(x)));
}

/// cos(x), pure f32. Valid on |x| <= TRIG_MAX (finite); outside returns NaN.
pub fn cos(x: f32) f32 {
    return @bitCast(cosBitsChecked(@bitCast(x)));
}

/// tan(x), pure f32. Valid on |x| <= TRIG_MAX (finite); outside returns NaN.
pub fn tan(x: f32) f32 {
    const b: u32 = @bitCast(x);
    if (isNanBits(b)) return @bitCast(NAN_BITS);
    if (absBits(b) == INF_BITS) return @bitCast(NAN_BITS);
    if (absBits(b) == 0) return x; // tan(+-0) = +-0
    if (absBits(b) > @as(u32, @bitCast(TRIG_MAX))) return @bitCast(NAN_BITS);
    const red = reducePi2(x);
    const s = sinPoly(red.r);
    const c = cosPoly(red.r);
    const qm: u2 = @intCast(@mod(red.q, 4));
    const v = switch (qm) {
        0, 2 => s / c,
        1, 3 => -c / s,
    };
    return @bitCast(canonBits(@bitCast(v)));
}

// atan(t) for |t| <= tan(pi/8): degree-17 odd Taylor series with FMA.
// Truncation error < 0.4 ULP over the fold range.
inline fn atanPoly(t: f32) f32 {
    const t2 = t * t;
    var p: f32 = 5.8823529e-2; // 1/17
    p = fma(t2, p, -6.6666669e-2); // -1/15
    p = fma(t2, p, 7.6923077e-2); // 1/13
    p = fma(t2, p, -9.0909091e-2); // -1/11
    p = fma(t2, p, 1.1111111e-1); // 1/9
    p = fma(t2, p, -1.4285715e-1); // -1/7
    p = fma(t2, p, 2.0e-1); // 1/5
    p = fma(t2, p, -3.3333334e-1); // -1/3
    return t * fma(t2, p, 1.0);
}

/// atan2(y, x), pure f32, IEEE special-value conventions matching F2.
pub fn atan2(y: f32, x: f32) f32 {
    const yb: u32 = @bitCast(y);
    const xb: u32 = @bitCast(x);
    if (isNanBits(yb) or isNanBits(xb)) return @bitCast(NAN_BITS);
    const ysign = (yb >> 31) != 0;
    const xsign = (xb >> 31) != 0;
    const ay = absBits(yb);
    const ax = absBits(xb);
    if (ay == INF_BITS) {
        if (ax == INF_BITS) {
            var r = THREE_PI_4;
            if (!xsign) r = PI_4;
            if (ysign) r = -r;
            return r;
        }
        return if (ysign) -PI_2 else PI_2;
    }
    if (ax == INF_BITS) {
        if (xsign) return if (ysign) -PI else PI;
        return if (ysign) -0.0 else 0.0;
    }
    if (ay == 0) {
        if (xsign) return if (ysign) -PI else PI;
        return if (ysign) -0.0 else 0.0;
    }
    if (ax == 0) return if (ysign) -PI_2 else PI_2;

    const yf: f32 = @bitCast(ay);
    const xf: f32 = @bitCast(ax);
    var a: f32 = undefined;
    if (ay <= ax) {
        const t = yf / xf; // [0,1]
        if (t < 0.41421356) {
            a = atanPoly(t);
        } else {
            const u = (t - 1.0) / (t + 1.0);
            a = PI_4 + atanPoly(u);
        }
    } else {
        const t = xf / yf; // [0,1)
        var at: f32 = undefined;
        if (t < 0.41421356) {
            at = atanPoly(t);
        } else {
            const u = (t - 1.0) / (t + 1.0);
            at = PI_4 + atanPoly(u);
        }
        a = PI_2 - at;
    }
    if (xsign) a = PI - a;
    if (ysign) a = -a;
    return @bitCast(canonBits(@bitCast(a)));
}

// ===========================================================================
// BASIC GROUP: sqrt, rsqrt, floor, ceil, round
// ===========================================================================

/// sqrt(x), pure f32 hardware instruction with canonical NaN.
/// Exact (0 ULP): IEEE-754 requires correctly rounded square root.
pub fn sqrt(x: f32) f32 {
    const b: u32 = @bitCast(x);
    if (isNanBits(b)) return @bitCast(NAN_BITS);
    if ((b & 0x8000_0000) != 0) {
        if (absBits(b) == 0) return x; // sqrt(-0) = -0
        return @bitCast(NAN_BITS); // negative finite / -inf -> NaN
    }
    if (absBits(b) == INF_BITS) return x; // +inf
    return @bitCast(canonBits(@bitCast(@sqrt(x))));
}

/// Reciprocal square root, pure f32: exponent-halving estimate plus three
/// Newton-Raphson FMA steps. Subnormal inputs are scaled by 2^24 first so
/// every input step stays normal; the result is scaled back by 2^12.
/// IEEE special values: rsqrt(+0)=+inf, rsqrt(-0)=-inf, negative -> NaN,
/// +inf -> +0.
pub fn rsqrt(x: f32) f32 {
    const b: u32 = @bitCast(x);
    const ab = absBits(b);
    if (isNanBits(b)) return @bitCast(NAN_BITS);
    if ((b & 0x8000_0000) != 0) {
        if (ab == 0) return @bitCast(@as(u32, 0xFF80_0000)); // -inf for -0
        return @bitCast(NAN_BITS);
    }
    if (ab == INF_BITS) return @bitCast(@as(u32, 0)); // +0
    if (ab == 0) return @bitCast(INF_BITS);

    var xv = x;
    var scale: f32 = 1.0;
    if ((b >> 23) & 0xFF == 0) {
        xv = x * 16777216.0; // 2^24: exact power-of-two scale
        scale = 4096.0; // 2^12
    }
    var y: f32 = @bitCast(@as(u32, 0x5F3759DF) -% (@as(u32, @bitCast(xv)) >> 1));
    const hx = 0.5 * xv;
    y = y * fma(-hx, y * y, 1.5);
    y = y * fma(-hx, y * y, 1.5);
    y = y * fma(-hx, y * y, 1.5);
    return @bitCast(canonBits(@bitCast(y * scale)));
}

fn roundKernel(x: f32, comptime which: enum { floor, ceil, round }) f32 {
    const b: u32 = @bitCast(x);
    if (isNanBits(b)) return @bitCast(NAN_BITS);
    if (absBits(b) == INF_BITS) return x;
    const r = switch (which) {
        .floor => @floor(x),
        .ceil => @ceil(x),
        .round => @round(x),
    };
    return @bitCast(canonBits(@bitCast(r)));
}

/// floor(x), pure f32 hardware instruction. Exact (0 ULP).
pub fn floor(x: f32) f32 {
    return roundKernel(x, .floor);
}

/// ceil(x), pure f32 hardware instruction. Exact (0 ULP).
pub fn ceil(x: f32) f32 {
    return roundKernel(x, .ceil);
}

/// round(x) nearest integer, ties away from zero (same as Zig @round and
/// ffast.fround). Exact (0 ULP).
pub fn round(x: f32) f32 {
    return roundKernel(x, .round);
}
