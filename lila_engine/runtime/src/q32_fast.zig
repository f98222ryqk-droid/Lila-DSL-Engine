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
//! * `mul_q32`: 32-bit limb hot path. Split both magnitudes into lo/hi
//!   32-bit halves and use the four 64-bit partial products; the discarded
//!   low half is rounded with a branchless guard/sticky/lsb test. No generic
//!   128-bit multiply and no floating point in the normal path. The u128
//!   product in the probe is the test reference only.
//! * `div_q32`: dynamic divisor. When the numerator `abs(a) << 32` fits in
//!   64 bits, it uses clz normalization (when the shifted value fits) and one
//!   64-bit divide; otherwise it falls back to an exact u128 widening divide.
//! * `build_const_div_magic` / `const_div_q32`: build-time Granlund-Montgomery
//!   magic multiply-high plus shift, with no u256 in the shipped path.
//!   Accepted constant set:
//!     - raw `1 <= |d| <= 65535` (old range), proven over N in [0, 2^95];
//!       the 128-bit magic product uses four 64x64 -> 128 partial products
//!       plus shift;
//!     - Q32.32 literals `d = k << 32` for `1 <= k <= 65535` (new range,
//!       including 1<<32, 3<<32 and largest 65535<<32), proven over A in
//!       [0, 2^63]; the magic fits 64 bits and uses one 64x64 -> 128
//!       multiply plus shift.
//!   A width too small for the exact magic is rejected, never accepted
//!   inexact. For the raw range width 32 suffices only for |d| == 1, width 64
//!   for none, width 128 for the rest. For the scaled range width 32 suffices
//!   only for k == 1 (d == 1<<32), width 64 for the rest.

const std = @import("std");

pub const FRAC_BITS: u6 = 32;
pub const MAX: i64 = std.math.maxInt(i64);
pub const MIN: i64 = std.math.minInt(i64);
pub const MAX_MAGIC_DIVISOR_MAG: u64 = 65535;
pub const MAX_SCALED_UNIT: u64 = 65535;
pub const MAX_SCALED_DIVISOR_MAG: u64 = MAX_SCALED_UNIT << 32;
const NMAX_RAW: u128 = @as(u128, 1) << 95; // abs(i64 MIN) << 32
const NMAX_SCALED: u128 = @as(u128, 1) << 63; // abs(i64 MIN)

/// Test-only sabotage selector. The probe passes a comptime-known mode to the
/// inline `*_mode` functions; the normal `mul_q32`/`const_div_q32` calls
/// instantiate mode `.none`, so no sabotage check exists in the hot path.
pub const Sabotage = enum { none, bad_shift, bad_magic, bad_carry };

pub const U128Parts = struct { hi: u64, lo: u64 };

/// 64x64 -> 128 high/low unsigned multiply, with four 32x32 -> 64 products.
pub fn mulU64Wide(a: u64, b: u64) U128Parts {
    const a0: u64 = a & 0xFFFF_FFFF;
    const a1: u64 = a >> 32;
    const b0: u64 = b & 0xFFFF_FFFF;
    const b1: u64 = b >> 32;
    const p00: u64 = a0 * b0;
    const p01: u64 = a0 * b1;
    const p10: u64 = a1 * b0;
    const p11: u64 = a1 * b1;
    const mid: u64 = (p00 >> 32) + (p01 & 0xFFFF_FFFF) + (p10 & 0xFFFF_FFFF);
    const hi: u64 = p11 + (p01 >> 32) + (p10 >> 32) + (mid >> 32);
    const lo: u64 = (p00 & 0xFFFF_FFFF) | (mid << 32);
    return .{ .hi = hi, .lo = lo };
}

/// Unsigned magnitude of a signed i64. Branchless; handles MIN without signed
/// negation.
pub inline fn absU64(v: i64) u64 {
    const bits: u64 = @bitCast(v);
    const mask: u64 = @bitCast(v >> 63);
    return (bits ^ mask) -% mask;
}

inline fn rneInc(q: u128, rem: u128, d: u128) u128 {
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

inline fn applySignLimbs(q_hi: u64, q_lo: u64, negative: bool) i64 {
    if (q_hi != 0 or q_lo >= 0x8000_0000_0000_0000) return if (negative) MIN else MAX;
    const m: i64 = @intCast(q_lo);
    return if (negative) -m else m;
}

inline fn mulQ32Impl(a: i64, b: i64, comptime mode: Sabotage) i64 {
    const neg = (a ^ b) < 0;
    const A = absU64(a);
    const B = absU64(b);
    if (comptime mode == .bad_shift) {
        // Planted one-bit-wrong shift: 32 -> 31 (sabotage only, never in
        // the normal specialization).
        const prod: u128 = @as(u128, A) * @as(u128, B);
        var qmag = prod >> 31;
        const rem = prod & ((@as(u128, 1) << 31) - 1);
        qmag = rneInc(qmag, rem, @as(u128, 1) << 31);
        return applySign(qmag, neg);
    }

    // 64x64 -> 128 product from 32-bit limbs. p00..p11 are 64-bit partial
    // products of the 32-bit halves. Only the low 32 bits of p00 are
    // discarded by the Q32.32 point shift.
    const a0: u64 = A & 0xFFFF_FFFF;
    const a1: u64 = A >> 32;
    const b0: u64 = B & 0xFFFF_FFFF;
    const b1: u64 = B >> 32;
    const p00: u64 = a0 * b0;
    const p01: u64 = a0 * b1;
    const p10: u64 = a1 * b0;
    const p11: u64 = a1 * b1;

    // Mid limb: p01 + p10 + (p00 >> 32), kept as u64 plus carries.
    const s1: u64 = p01 +% p10;
    const c1: u64 = @intFromBool(s1 < p01);
    const s2: u64 = if (comptime mode == .bad_carry)
        s1 // Planted fault: drop the p00 high-word carry into the mid limb.
    else
        s1 +% (p00 >> 32);
    const c2: u64 = if (comptime mode == .bad_carry) 0 else @intFromBool(s2 < s1);
    var q_hi: u64 = (p11 >> 32) + c1 + c2;

    // q = P >> 32: low 64 bits from (p11 << 32) + s2, high bits from p11 >> 32
    // plus the carries.
    const p11_sh: u64 = p11 << 32;
    const q_lo: u64 = p11_sh +% s2;
    const cq: u64 = @intFromBool(q_lo < p11_sh);
    q_hi += cq;

    const rem: u64 = p00 & 0xFFFF_FFFF;
    const guard: u64 = (rem >> 31) & 1;
    const sticky: u64 = @intFromBool((rem & 0x7FFF_FFFF) != 0);
    const lsb: u64 = q_lo & 1;
    const inc: u64 = guard & (sticky | lsb);
    const q_lo_r: u64 = q_lo +% inc;
    const inc_carry: u64 = @intFromBool(q_lo_r < q_lo);
    const q_hi_r: u64 = q_hi + inc_carry;
    return applySignLimbs(q_hi_r, q_lo_r, neg);
}

/// Exact RNE Q32.32 multiply: round_RNE(a * b / 2^32), saturating.
pub inline fn mul_q32(a: i64, b: i64) i64 {
    return mulQ32Impl(a, b, .none);
}

/// Sabotage-enabled specialization; `mode` must be comptime-known.
pub inline fn mul_q32_mode(a: i64, b: i64, comptime mode: Sabotage) i64 {
    return mulQ32Impl(a, b, mode);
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

pub const ConstDivMode = enum { zero, raw, scaled };

pub const ConstDivMagic = struct {
    mode: ConstDivMode,
    divisor: i64,
    divisor_mag: u64,
    /// For scaled Q32.32 divisors: `divisor = unit << 32`. Unused for raw.
    unit: u64,
    negative: bool,
    magic: u128,
    shift: u8,
    width_bits: u8,
};

fn magicForRawWidth(D: u64, width: u8) ?struct { magic: u128, shift: u8 } {
    // Sufficient exactness condition for ceil magic over N in [0, 2^95].
    const prod: u128 = NMAX_RAW * @as(u128, D - 1);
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

fn magicForScaledWidth(k: u64, width: u8) ?struct { magic: u128, shift: u8 } {
    // Q32.32 divisor k<<32: qmag = round_RNE(A/k) with A in [0, 2^63].
    // Exactness condition: 2^63 * (k - 1) < 2^shift, M = ceil(2^shift/k).
    const prod: u128 = NMAX_SCALED * @as(u128, k - 1);
    const s: u8 = if (prod == 0) 0 else @intCast(128 - @clz(prod));
    const pow: u128 = @as(u128, 1) << @intCast(s);
    const M: u128 = (pow + @as(u128, k) - 1) / @as(u128, k);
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
/// never accepted inexact. Returns null when d is outside the accepted set
/// (raw 1..=65535 or Q32.32 k<<32 for k=1..=65535); d == 0 returns the
/// defined zero kind.
pub fn build_const_div_magic_max_width(d: i64, max_width: u8) ?ConstDivMagic {
    if (d == 0) {
        return .{
            .mode = .zero,
            .divisor = 0,
            .divisor_mag = 0,
            .unit = 0,
            .negative = false,
            .magic = 0,
            .shift = 0,
            .width_bits = 0,
        };
    }
    const D = absU64(d);
    if ((D & 0xFFFF_FFFF) == 0) {
        const k: u64 = D >> 32;
        if (k >= 1 and k <= MAX_SCALED_UNIT) {
            for ([_]u8{ 32, 64, 128 }) |w| {
                if (w > max_width) break;
                if (magicForScaledWidth(k, w)) |m| {
                    return .{
                        .mode = .scaled,
                        .divisor = d,
                        .divisor_mag = D,
                        .unit = k,
                        .negative = d < 0,
                        .magic = m.magic,
                        .shift = m.shift,
                        .width_bits = w,
                    };
                }
            }
            return null;
        }
    }
    if (D <= MAX_MAGIC_DIVISOR_MAG) {
        for ([_]u8{ 32, 64, 128 }) |w| {
            if (w > max_width) break;
            if (magicForRawWidth(D, w)) |m| {
                return .{
                    .mode = .raw,
                    .divisor = d,
                    .divisor_mag = D,
                    .unit = 1,
                    .negative = d < 0,
                    .magic = m.magic,
                    .shift = m.shift,
                    .width_bits = w,
                };
            }
        }
    }
    return null;
}

pub fn build_const_div_magic(d: i64) ?ConstDivMagic {
    return build_const_div_magic_max_width(d, 128);
}

/// Compute floor(N * M / 2^shift) for the raw range where N <= 2^95,
/// M < 2^96 and shift >= 96. Uses four 64x64 -> 128 partial products and
/// keeps only the high terms needed at `shift`; no u256. `shift == 0`
/// (raw divisor 1) is handled by the caller.
inline fn mulRawMagicHi(N: u128, M: u128, shift: u8) u128 {
    const n0: u64 = @truncate(N & 0xFFFF_FFFF);
    const n1: u64 = @truncate(N >> 32);
    const m0: u64 = @truncate(M & 0xFFFF_FFFF);
    const m1: u64 = @truncate(M >> 32);
    const p00: u128 = @as(u128, n0) * @as(u128, m0);
    const p01: u128 = @as(u128, n0) * @as(u128, m1);
    const p10: u128 = @as(u128, n1) * @as(u128, m0);
    const p11: u128 = @as(u128, n1) * @as(u128, m1);
    const S: u128 = p10 + p01;
    // R = S * 2^32 + p00; only R >> 64 is needed because shift >= 96.
    const low: u128 = ((S & 0xFFFF_FFFF) << 32) + p00;
    const R_hi: u128 = (S >> 32) + (low >> 64);
    const P_hi: u128 = p11 + R_hi; // floor(product / 2^64)
    return P_hi >> @intCast(shift - 64);
}

inline fn constDivImpl(a: i64, m: ConstDivMagic, comptime mode: Sabotage) i64 {
    if (m.mode == .zero) return 0;
    if (m.mode == .scaled and m.unit == 1 and comptime mode != .bad_magic) {
        // Divisor +/-1.0: exact identity (or negate with MIN saturation).
        if (!m.negative) return a;
        if (a == MIN) return MAX;
        return -a;
    }
    const neg = ((a < 0) != m.negative);
    const A = absU64(a);
    if (A == 0) return 0;
    const mg: u128 = if (comptime mode == .bad_magic) m.magic ^ 1 else m.magic;

    if (m.mode == .scaled) {
        // 64x64 -> 128 multiply, then shift: qfloor = floor(A * M / 2^shift).
        const k: u64 = m.unit;
        const prod: u128 = @as(u128, A) * mg;
        const qfloor: u64 = @intCast(prod >> @intCast(m.shift));
        const rem: u64 = A - qfloor * k;
        const twice: u64 = rem << 1;
        const inc: u64 = @intFromBool(twice > k or (twice == k and (qfloor & 1) != 0));
        const qmag: u128 = @as(u128, qfloor) + @as(u128, inc);
        return applySign(qmag, neg);
    }

    // Raw range: qfloor = floor((A<<32) * M / 2^shift), no u256.
    const N: u128 = @as(u128, A) << 32;
    const qfloor: u128 = if (m.shift == 0) N else mulRawMagicHi(N, mg, m.shift);
    const D: u128 = @as(u128, m.divisor_mag);
    const rem: u128 = N - qfloor * D;
    const qmag: u128 = rneInc(qfloor, rem, D);
    return applySign(qmag, neg);
}

/// Exact RNE constant-divisor Q32.32 divide using the prebuilt magic.
pub inline fn const_div_q32(a: i64, m: ConstDivMagic) i64 {
    return constDivImpl(a, m, .none);
}

pub inline fn const_div_q32_mode(a: i64, m: ConstDivMagic, comptime mode: Sabotage) i64 {
    return constDivImpl(a, m, mode);
}
