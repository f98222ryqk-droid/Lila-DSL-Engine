//! F2b — f32 double-float (DF) arithmetic base for native f32 kernels.
//!
//! Two f32 cells (hi, lo) hold ~48 bits. Every arithmetic operation is a
//! locked f32 hardware operation (+, -, *, /) or the explicit f32 FMA in
//! ffast.fmaRaw32; no binary64 value or operation exists in any f32 kernel.
//! NaN outputs are canonicalized by the caller (0x7FC00000).

const ff = @import("ffast.zig");

pub const DF = struct { hi: f32, lo: f32 };

pub inline fn of(x: f32) DF {
    return .{ .hi = x, .lo = 0.0 };
}

pub inline fn twoSum(a: f32, b: f32) DF {
    const s = a + b;
    const bb = s - a;
    const e = (a - (s - bb)) + (b - bb);
    return .{ .hi = s, .lo = e };
}

pub inline fn quickTwoSum(a: f32, b: f32) DF {
    const s = a + b;
    const e = b - (s - a);
    return .{ .hi = s, .lo = e };
}

pub inline fn twoProd(a: f32, b: f32) DF {
    const p = a * b;
    const e = ff.fmaRaw32(a, b, -p);
    return .{ .hi = p, .lo = e };
}

pub inline fn add(a: DF, b: DF) DF {
    var s = twoSum(a.hi, b.hi);
    const t = twoSum(a.lo, b.lo);
    s.lo += t.hi;
    s = quickTwoSum(s.hi, s.lo);
    s.lo += t.lo;
    return quickTwoSum(s.hi, s.lo);
}

pub inline fn sub(a: DF, b: DF) DF {
    return add(a, .{ .hi = -b.hi, .lo = -b.lo });
}

pub inline fn neg(a: DF) DF {
    return .{ .hi = -a.hi, .lo = -a.lo };
}

pub inline fn mul(a: DF, b: DF) DF {
    const p = twoProd(a.hi, b.hi);
    const e = p.lo + a.hi * b.lo + a.lo * b.hi + a.lo * b.lo;
    return quickTwoSum(p.hi, e);
}

pub inline fn mulF(a: DF, b: f32) DF {
    const p = twoProd(a.hi, b);
    return quickTwoSum(p.hi, p.lo + a.lo * b);
}

pub inline fn divF(a: DF, b: f32) DF {
    const q1 = a.hi / b;
    const p = twoProd(q1, b);
    const r = sub(a, p);
    const q2 = (r.hi + r.lo) / b;
    return quickTwoSum(q1, q2);
}

pub inline fn div(a: DF, b: DF) DF {
    const q1 = a.hi / b.hi;
    var r = sub(a, mulF(b, q1));
    const q2 = r.hi / b.hi;
    r = sub(r, mulF(b, q2));
    const q3 = r.hi / b.hi;
    const s = quickTwoSum(q1, q2);
    return add(s, of(q3));
}

pub inline fn sqr(a: DF) DF {
    const p = twoProd(a.hi, a.hi);
    const e = p.lo + 2.0 * a.hi * a.lo + a.lo * a.lo;
    return quickTwoSum(p.hi, e);
}

pub inline fn toF32(a: DF) f32 {
    return a.hi + a.lo;
}

/// Round a DF in roughly [-2^22, 2^22] to the nearest integer (ties even).
pub inline fn roundI32(x: DF) i32 {
    const M: f32 = 8388608.0; // 2^23
    if (x.hi >= M or x.hi <= -M) return @intFromFloat(x.hi);
    const s = x.hi + M;
    var t = s - M;
    var q: i32 = @intFromFloat(t);
    const rem = (x.hi - t) + x.lo;
    if (rem > 0.5 or (rem == 0.5 and (q & 1) != 0)) {
        t += 1.0;
        q += 1;
    } else if (rem < -0.5 or (rem == -0.5 and (q & 1) != 0)) {
        t -= 1.0;
        q -= 1;
    }
    return q;
}

inline fn pow2f32(k: i32) f32 {
    const e: u32 = @intCast(k + 127);
    return @bitCast(e << 23);
}

/// Multiply finite x by 2^k using exact power-of-two f32 multiplies.
pub fn scalePow2(x: f32, k0: i32) f32 {
    if (x == 0.0) return x;
    var y = x;
    var k = k0;
    while (k > 127) : (k -= 127) y *= pow2f32(127);
    while (k < -126) : (k += 126) y *= pow2f32(-126);
    if (k != 0) y *= pow2f32(k);
    return y;
}

pub fn dfScalePow2(d: DF, k: i32) DF {
    return .{ .hi = scalePow2(d.hi, k), .lo = scalePow2(d.lo, k) };
}

/// Positive finite DF sqrt to ~48 bits (f32 hardware sqrt seed + DF residual).
pub fn sqrt(a: DF) DF {
    if (a.hi == 0.0 and a.lo == 0.0) return of(0.0);
    const s: f32 = @bitCast(ff.sqrt(@bitCast(a.hi)));
    var r = of(s);
    // two DF Newton steps: r = (r + a/r) / 2
    var i: usize = 0;
    while (i < 2) : (i += 1) {
        r = mulF(add(r, div(a, r)), 0.5);
    }
    return r;
}

/// Round positive (d.hi + d.lo) * 2^k to f32 bits with RNE, including the
/// subnormal, tie-to-even and overflow boundaries. d may have any positive
/// finite f32 magnitude; k is the binary exponent offset.
pub fn scaleRound(d0: DF, k0: i32) u32 {
    if (d0.hi == 0.0 and d0.lo == 0.0) return 0;
    var d = d0;
    var k = k0;
    // Normalize hi into [1, 2): multiplying by 0.5 / 2 is exact.
    var guard: usize = 0;
    while (d.hi >= 2.0 and guard < 40) : (guard += 1) {
        d.hi *= 0.5;
        d.lo *= 0.5;
        k += 1;
    }
    guard = 0;
    while (d.hi < 1.0 and guard < 160) : (guard += 1) {
        d.hi *= 2.0;
        d.lo *= 2.0;
        k -= 1;
    }
    if (k >= 128) return 0x7F80_0000;
    if (k < -150) return 0;
    if (k == -150) {
        // d in [1,2): value = d * 2^-150 in [2^-150, 2^-149).
        // Exactly 2^-150 is the half-min-subnormal tie -> even (0).
        if (d.hi > 1.0 or (d.hi == 1.0 and d.lo > 0.0)) return 1;
        return 0;
    }
    if (k <= -127) {
        const s: i32 = k + 149; // 0..22
        const p2 = pow2f32(s);
        const h = d.hi * p2;
        const l = d.lo * p2;
        const M: f32 = 8388608.0; // 2^23
        const t = (h + M) - M;
        var q: i32 = @intFromFloat(t);
        const rem = (h - t) + l;
        if (rem > 0.5 or (rem == 0.5 and (q & 1) != 0)) q += 1;
        if (rem < -0.5 or (rem == -0.5 and (q & 1) != 0)) q -= 1;
        if (q < 0) return 0;
        if (q > 0x0080_0000) q = 0x0080_0000;
        return @intCast(q); // subnormal units; 2^23 is min-normal bits
    }
    const v = d.hi + d.lo;
    var bits: u32 = @bitCast(v);
    const e: i32 = @intCast((bits >> 23) & 0xFF);
    const ne = e + k;
    if (ne >= 255) return 0x7F80_0000;
    if (ne <= 0) return 0;
    bits = (bits & 0x807F_FFFF) | (@as(u32, @intCast(ne)) << 23);
    return bits;
}

