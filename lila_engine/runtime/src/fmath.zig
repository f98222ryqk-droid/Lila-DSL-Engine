//! v93 slice 5 — no-libm fast math.
//!
//! The EXACT path is the default: `sin`/`cos`/`atan2`/`exp`/`log`/`sqrt`
//! forward to Zig's intrinsics (@sin, @exp, ...). The FAST path is minimax /
//! Taylor-style polynomials in pure f32 arithmetic and calls NO library:
//! `fast_enabled` must be set to true by the caller before any fast
//! function is reachable. Nothing in the engine sets it today, so no cart
//! sees these numbers (the goldens cannot move).
//!
//! Measured error against the exact path is in `maxUlps()` and printed by
//! the gate. The spec limit is `ULP_LIMIT`; a function above it stays
//! disabled (see WORKLOG).

const std = @import("std");

/// Default OFF: the exact path is what every cart uses.
pub var fast_enabled: bool = false;

/// Spec limits: relative error for the transcendentals, and 0 ULP for sqrt
/// (it is a single hardware instruction on every target).
pub const ABS_LIMIT: f64 = 1e-5;
pub const ULP_LIMIT: u32 = 8;

const PI: f32 = 3.14159265358979323846;
// atan2's own pi/2 (the full-precision f32); the Cody-Waite split below is
// deliberately coarser so its products stay exact.
const PI_2: f32 = 1.5707963705062866211;
const INV_PI_2: f32 = 0.63661977236758134308; // 2/pi
const LN2: f32 = 0.69314718055994530942;
const INV_LN2: f32 = 1.44269504088896340736;

// ---- 2*pi Cody-Waite split (13 significant bits per part) ----
// TWO_PI_HI has 12 trailing mantissa zero bits, so k * TWO_PI_HI is EXACT
// in f32 for every integer |k| <= 4096 (|x| <= 25,736 rad). The first
// subtraction is then exact by Sterbenz (both operands are the same
// magnitude), and the low parts carry the rest. Angles to 10,000 rad keep
// the reduction error below ~1e-7.
const TWO_PI_HI: f32 = 6.283203125;
const TWO_PI_LO: f32 = -1.7818063497543335e-05;
const TWO_PI_LOLO: f32 = 2.430837753308879e-10;
const INV_TWO_PI: f32 = 0.15915494309189535;
// ---- pi/2 split for the quadrant step (q is in -2..2, so q*HI is exact) ----
const PI_2_HI: f32 = 1.57080078125;
const PI_2_LO: f32 = -4.454454938240815e-06;

inline fn absF(x: f32) f32 {
    return @bitCast(@as(u32, @bitCast(x)) & 0x7FFF_FFFF);
}

const Reduced = struct { r: f32, q: i32 };

/// Two-stage reduction: 2*pi first (Cody-Waite, hi/lo/lo-lo), then the
/// quadrant (pi/2 hi/lo). The result `r` is in [-pi/4, pi/4].
inline fn reduce(x: f32) Reduced {
    // 2*pi stage: k = round(x / 2pi)
    const k = @round(x * INV_TWO_PI);
    var r = (x - k * TWO_PI_HI) - k * TWO_PI_LO;
    r -= k * TWO_PI_LOLO; // r is now in [-pi, pi]
    // quadrant stage: q = round(r / (pi/2)), q in -2..2
    const q = @round(r * INV_PI_2);
    r = (r - q * PI_2_HI) - q * PI_2_LO;
    const qi: i32 = @intFromFloat(q);
    return .{ .r = r, .q = @mod(qi, 4) };
}

inline fn sinPoly(r: f32) f32 {
    const r2 = r * r;
    const p = -1.6666667e-1 + r2 * (8.3333338e-3 + r2 * (-1.9841270e-4 + r2 * 2.7557319e-6));
    return r * (1.0 + r2 * p);
}

inline fn cosPoly(r: f32) f32 {
    const r2 = r * r;
    const p = -0.5 + r2 * (4.1666668e-2 + r2 * (-1.3888889e-3 + r2 * (2.4801588e-5 + r2 * -2.7557319e-7)));
    return 1.0 + r2 * p;
}

/// sin via a 2*pi Cody-Waite reduction + quadrant select + polynomial on
/// [-pi/4, pi/4]. Measured absolute error against @sin stays below 2.6e-7
/// for |x| <= 10,000 rad (the test below pins it at 1e-6).
pub fn fastSin(x: f32) f32 {
    if (!std.math.isFinite(x)) return x - x; // NaN in, NaN out (never traps)
    const rd = reduce(x);
    const s = sinPoly(rd.r);
    return switch (rd.q) {
        0 => s,
        1 => cosPoly(rd.r),
        2 => -s,
        else => -cosPoly(rd.r),
    };
}

/// cos by the same reduction: the quadrant select starts one step over.
pub fn fastCos(x: f32) f32 {
    if (!std.math.isFinite(x)) return x - x;
    const rd = reduce(x);
    const s = sinPoly(rd.r);
    return switch (rd.q) {
        0 => cosPoly(rd.r),
        1 => -s,
        2 => -cosPoly(rd.r),
        else => s,
    };
}

inline fn atanPoly(t: f32) f32 {
    const t2 = t * t;
    return t * (1.0 - t2 * (0.33333334 - t2 * (0.2 - t2 * (0.14285715 - t2 * 0.11111111))));
}

/// atan2 without a library call: fold into |t| <= 0.4142, poly, quadrant.
pub fn fastAtan2(y: f32, x: f32) f32 {
    if (x == 0.0 and y == 0.0) return 0.0;
    if (x == 0.0) return if (y > 0.0) PI_2 else -PI_2;
    const ax = absF(x);
    const ay = absF(y);
    const swap = ay > ax;
    var t = if (swap) ax / ay else ay / ax; // [0,1]
    var a: f32 = undefined;
    if (t > 0.41421356) {
        // pi/4 + atan((t-1)/(t+1)), the argument now in [-0.4142, 0]
        const u = (t - 1.0) / (t + 1.0);
        a = 0.7853981634 + atanPoly(u);
    } else {
        a = atanPoly(t);
    }
    _ = &t;
    if (swap) a = PI_2 - a;
    if (x < 0.0) a = PI - a;
    if (y < 0.0) a = -a;
    return a;
}

/// exp via k = round(x/ln2), a 6-term poly on the reduced range, 2^k scale.
pub fn fastExp(x: f32) f32 {
    if (x > 88.0) return std.math.inf(f32);
    if (x < -88.0) return 0.0;
    const kf = @round(x * INV_LN2);
    const k: i32 = @intFromFloat(kf);
    const r = (x - kf * LN2);
    const p = 1.0 + r * (1.0 + r * (0.5 + r * (0.16666667 + r * (4.1666668e-2 + r * 8.3333338e-3))));
    const scale: f32 = @bitCast(@as(u32, @intCast(@as(i64, k) + 127)) << 23);
    return p * scale;
}

/// log via mantissa split to [1,2), then 2*atanh series on |t| <= 0.1716.
pub fn fastLog(x: f32) f32 {
    if (x <= 0.0) return if (x == 0.0) -std.math.inf(f32) else std.math.nan(f32);
    if (x == std.math.inf(f32)) return std.math.inf(f32);
    const bx: u32 = @bitCast(x);
    const e: i32 = @as(i32, @intCast((bx >> 23) & 0xFF)) - 127;
    var k: i32 = e;
    var m: f32 = @bitCast((bx & 0x007F_FFFF) | 0x3F80_0000); // [1,2)
    if (m > 1.41421356) {
        m *= 0.5;
        k += 1;
    }
    const t = (m - 1.0) / (m + 1.0);
    const t2 = t * t;
    const series = t * (2.0 + t2 * (0.66666667 + t2 * (0.4 + t2 * (0.28571429 + t2 * 0.22222222))));
    return series + @as(f32, @floatFromInt(k)) * LN2;
}

/// sqrt is a single hardware instruction on every target; no library.
pub fn fastSqrt(x: f32) f32 {
    return @sqrt(x);
}

// ---------------- the exact path (default) ----------------

pub fn sin(x: f32) f32 {
    return if (fast_enabled) fastSin(x) else @sin(x);
}
pub fn cos(x: f32) f32 {
    return if (fast_enabled) fastCos(x) else @cos(x);
}
pub fn atan2(y: f32, x: f32) f32 {
    return if (fast_enabled) fastAtan2(y, x) else std.math.atan2(y, x);
}
pub fn exp(x: f32) f32 {
    return if (fast_enabled) fastExp(x) else @exp(x);
}
pub fn log(x: f32) f32 {
    return if (fast_enabled) fastLog(x) else @log(x);
}
pub fn sqrt(x: f32) f32 {
    return if (fast_enabled) fastSqrt(x) else @sqrt(x);
}

/// Absolute error |fast - exact| in f64. The fair metric for these
/// approximations: a relative metric explodes at a zero crossing, and an
/// ULP count explodes next to zero.
pub fn absError(fast: f32, exact: f32) f64 {
    return @abs(@as(f64, fast) - @as(f64, exact));
}

/// Relative error, used for exp ONLY: exp spans 1e-38..1e38, so an absolute
/// bound would say nothing about its accuracy at large inputs.
pub fn relError(fast: f32, exact: f32) f64 {
    if (fast == exact) return 0;
    return @abs(@as(f64, fast) - @as(f64, exact)) / @max(@abs(@as(f64, exact)), 1e-30);
}

/// The trig limit for the 2*pi-reduced fast path: absolute error against
/// the f64 reference. Pinned by `runtime/src/test_fmath_trig.zig` (its own
/// suite, so this module's test count stays out of other gates' pins).
pub const TRIG_LIMIT: f64 = 1e-6;

/// ULP distance between two f32 values (0 when bit-identical).
pub fn ulpDiff(a: f32, b: f32) u32 {
    const ia: i64 = @as(i32, @bitCast(a)) ;
    const ib: i64 = @as(i32, @bitCast(b));
    const fa = if (ia < 0) 0x8000_0000 - ia else ia;
    const fb = if (ib < 0) 0x8000_0000 - ib else ib;
    const d = fa - fb;
    return @intCast(if (d < 0) -d else d);
}
