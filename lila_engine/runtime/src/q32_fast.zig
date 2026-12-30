//! Slice E10.3a — opt-in fast Q32.32 multiply/divide library paths.
//!
//! This file is a standalone library for future IR lowering. Nothing in the
//! default build, q32.zig rawMul/rawDiv, VM, AOT bridge, opcodes or wire
//! format calls it. Default behavior is unchanged.
//!
//! Rounding rule used everywhere in this library: round-to-nearest-even
//! (RNE) on the magnitude, then re-apply the sign and saturate to the signed
//! i64 raw range. A tie (rem == divisor/2) rounds to an even quotient.
//! Division by zero is a defined zero result (no trap, matching the F5b Q32
//! contract). Overflow saturates to MAX (positive) or MIN (negative). The
//! magnitude of i64 MIN is formed as u64 `1 << 63`, so MIN is never negated
//! in signed arithmetic.
//!
//! * `mul_q32`: exact 64x64 -> 128 multiply (u128 low/high; one hardware
//!   multiply on x86_64/ARM64; `mulU64Wide` is the explicit four-limb
//!   equivalent kept as a tested helper) plus a 32-bit shift and RNE. No
//!   floating point and no `as f32` round trip.
//! * `div_q32`: dynamic divisor. When the numerator `abs(a) << 32` fits in
//!   64 bits, it uses clz normalization (when the shifted value fits) and one
//!   64-bit divide; otherwise it falls back to an exact u128 widening divide.
//! * `build_const_div_magic` / `const_div_q32`: build-time Granlund-Montgomery
//!   magic multiply-high plus shift for constant divisors with
//!   `1 <= |divisor| <= 65535`. Widths 32, 64 and 128 are tried in order; a
//!   width that cannot hold the exact magic is rejected (never accepted
//!   inexact). For all accepted divisors the 96-bit numerator domain needs the
//!   128-bit magic width. The proof condition checked by the builder is
//!   `(2^95) * (D - 1) < 2^shift`, with `M = ceil(2^shift / D)`.

const std = @import("std");

pub const FRAC_BITS: u6 = 32;
pub const MAX: i64 = std.math.maxInt(i64);
pub const MIN: i64 = std.math.minInt(i64);
pub const MAX_MAGIC_DIVISOR_MAG: u64 = 65535;
const NMAX: u128 = @as(u128, 1) << 95; // abs(i64 MIN) << 32

/// Test-only sabotage hook. The probe sets this from the --sabotage leg.
pub const Sabotage = enum { none, bad_shift, bad_magic };
pub var sabotage_mode: Sabotage = .none;

pub const U128Parts = struct { hi: u64, lo: u64 };

/// 64x64 -> 128 high/low unsigned multiply, with four 32x32 -> 64 products.
pub fn mulU64Wide(a: u64, b: u64) U128Parts {
    const a0: u64 = a & 0xFFFF_FFFF;
    const a1: u64 = a >> 32;
    const b0: u64 = b & 0xFFFF_FFFF;
    const b1: u64 = b >> 32;
    const p00: u64 = a0 * b0; // <= (2^32-1)^2, fits u64
    const p01: u64 = a0 * b1;
    const p10: u64 = a1 * b0;
    const p11: u64 = a1 * b1;
    const mid: u64 = (p00 >> 32) + (p01 & 0xFFFF_FFFF) + (p10 & 0xFFFF_FFFF);
    const hi: u64 = p11 + (p01 >> 32) + (p10 >> 32) + (mid >> 32);
    const lo: u64 = (p00 & 0xFFFF_FFFF) | (mid << 32);
    return .{ .hi = hi, .lo = lo };
}

/// Unsigned magnitude of a signed i64. Handles MIN without signed negation.
pub fn absU64(v: i64) u64 {
    if (v < 0) return @as(u64, @bitCast(-(v + 1))) + 1;
    return @intCast(v);
}

inline fn rneInc(q: u128, rem: u128, d: u128) u128 {
    // rem < d, so d - rem is positive and exact.
    if (rem > d - rem or (rem == d - rem and (q & 1) != 0)) return q + 1;
    return q;
}

inline fn applySign(qmag: u128, negative: bool) i64 {
    if (negative) {
        if (qmag >= 0x8000_0000_0000_0000) return MIN;
        const m: i64 = @intCast(qmag);
        return -m;
    }
    if (qmag > 0x7FFF_FFFF_FFFF_FFFF) return MAX;
    return @intCast(qmag);
}

/// Exact RNE Q32.32 multiply: round_RNE(a * b / 2^32), saturating.
pub fn mul_q32(a: i64, b: i64) i64 {
    const neg = (a < 0) != (b < 0);
    const A = absU64(a);
    const B = absU64(b);
    // 64x64 -> 128 exact product (high/low in u128, one hardware mul on
    // x86_64/ARM64), then the 32-bit shift and one RNE increment.
    const prod: u128 = @as(u128, A) * @as(u128, B);
    var qmag: u128 = undefined;
    var rem: u128 = undefined;
    if (sabotage_mode == .bad_shift) {
        // Planted one-bit-wrong shift: 32 -> 31.
        qmag = prod >> 31;
        rem = prod & ((@as(u128, 1) << 31) - 1);
    } else {
        qmag = prod >> 32;
        rem = prod & 0xFFFF_FFFF;
    }
    const d: u128 = @as(u128, 1) << 32;
    qmag = rneInc(qmag, rem, d);
    return applySign(qmag, neg);
}

/// Exact RNE Q32.32 divide: round_RNE((a << 32) / b), b == 0 -> 0, saturating.
pub fn div_q32(a: i64, b: i64) i64 {
    if (b == 0) return 0;
    if (a == 0) return 0;
    const neg = (a < 0) != (b < 0);
    const A = absU64(a);
    const D = absU64(b);

    var qmag: u128 = undefined;
    if (A <= 0xFFFF_FFFF) {
        // Numerator abs(a) << 32 fits in 64 bits.
        const N64: u64 = A << 32;
        const lz: u6 = @intCast(@clz(D));
        if (lz == 0 or N64 <= (@as(u64, std.math.maxInt(u64)) >> lz)) {
            // clz-normalize divisor and numerator, then ONE 64-bit divide.
            const Nn: u64 = N64 << lz;
            const Dn: u64 = D << lz;
            const q0: u64 = Nn / Dn;
            const rem: u64 = Nn - q0 * Dn;
            var q: u128 = q0;
            if (rem > Dn - rem or (rem == Dn - rem and (q0 & 1) != 0)) q += 1;
            qmag = q;
        } else {
            // Numerator fits but cannot be shifted by clz(D); still one 64-bit
            // divide, exact remainder, same RNE rule.
            const q0: u64 = N64 / D;
            const rem: u64 = N64 - q0 * D;
            var q: u128 = q0;
            if (rem > D - rem or (rem == D - rem and (q0 & 1) != 0)) q += 1;
            qmag = q;
        }
    } else {
        // Full widening fallback: exact u128 numerator and exact remainder.
        const N: u128 = @as(u128, A) << 32;
        const q0: u128 = N / @as(u128, D);
        const rem: u128 = N - q0 * @as(u128, D);
        qmag = rneInc(q0, rem, @as(u128, D));
    }
    return applySign(qmag, neg);
}

pub const ConstDivKind = enum { zero, general };

pub const ConstDivMagic = struct {
    kind: ConstDivKind,
    divisor: i64,
    divisor_mag: u64,
    negative: bool,
    magic: u128,
    shift: u8,
    width_bits: u8,
};

fn magicForWidth(D: u64, width: u8) ?struct { magic: u128, shift: u8 } {
    // Sufficient exactness condition for ceil magic over N in [0, NMAX].
    const prod: u128 = NMAX * @as(u128, D - 1);
    const s: u8 = if (prod == 0) 0 else @intCast(128 - @clz(prod));
    const pow: u128 = @as(u128, 1) << @intCast(s);
    const M: u128 = (pow + @as(u128, D) - 1) / @as(u128, D);
    const limit: u128 = switch (width) {
        32 => std.math.maxInt(u32),
        64 => std.math.maxInt(u64),
        else => std.math.maxInt(u128),
    };
    if (M == 0 or M > limit) return null;
    return .{ .magic = M, .shift = s };
}

/// Build the exact constant-divisor magic, trying widths 32, 64 and 128 in
/// order and stopping at `max_width`. A width that is too small is rejected,
/// never accepted inexact. Returns null when |d| is outside the accepted
/// range (1..=65535); d == 0 returns the defined zero kind.
pub fn build_const_div_magic_max_width(d: i64, max_width: u8) ?ConstDivMagic {
    if (d == 0) {
        return .{
            .kind = .zero,
            .divisor = 0,
            .divisor_mag = 0,
            .negative = false,
            .magic = 0,
            .shift = 0,
            .width_bits = 0,
        };
    }
    const D = absU64(d);
    if (D > MAX_MAGIC_DIVISOR_MAG) return null;
    for ([_]u8{ 32, 64, 128 }) |w| {
        if (w > max_width) break;
        if (magicForWidth(D, w)) |m| {
            return .{
                .kind = .general,
                .divisor = d,
                .divisor_mag = D,
                .negative = d < 0,
                .magic = m.magic,
                .shift = m.shift,
                .width_bits = w,
            };
        }
    }
    return null;
}

pub fn build_const_div_magic(d: i64) ?ConstDivMagic {
    return build_const_div_magic_max_width(d, 128);
}

/// Exact RNE constant-divisor Q32.32 divide using the prebuilt magic.
pub fn const_div_q32(a: i64, m: ConstDivMagic) i64 {
    if (m.kind == .zero) return 0;
    const neg = (a < 0) != m.negative;
    const A = absU64(a);
    if (A == 0) return 0;
    const N: u128 = @as(u128, A) << 32;
    const magic: u128 = if (sabotage_mode == .bad_magic) m.magic ^ 1 else m.magic;
    const product: u256 = @as(u256, N) * @as(u256, magic);
    const qfloor: u128 = @intCast(product >> @intCast(m.shift));
    const D: u128 = @as(u128, m.divisor_mag);
    const rem: u128 = N - qfloor * D;
    const qmag: u128 = rneInc(qfloor, rem, D);
    return applySign(qmag, neg);
}
