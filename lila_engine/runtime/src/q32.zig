//! v93 slice 7 — Q32.32 fixed point, F5b hardware-integer path.
//!
//! 32 integer bits and 32 fraction bits in one i64: value = raw / 2^32.
//! Range: [-2^31, 2^31 - 2^-32] — MIN = -2147483648.0, MAX =
//! 2147483647.99999999976...
//!
//! F5b contracts (single source of truth for VM / C AOT / LLVM AOT / Wasm):
//!   * add/sub: exact signed 64-bit add/sub, on overflow saturate to
//!     MAX (positive overflow) or MIN (negative overflow).
//!   * mul: exact 64x64 -> 128-bit integer product in i128. The result is
//!     the arithmetic right shift by
//!     32: `floor(product / 2^32)` (round toward -infinity, NOT toward
//!     zero). If the shifted signed 128-bit value is outside [MIN, MAX],
//!     saturate to MAX for a positive overflow, MIN for a negative one.
//!   * div: divisor == 0 returns 0 (soft-land; no trap). Otherwise the
//!     numerator `raw << 32` is a 96-bit integer (left shift is exact, no
//!     rounding) divided by the signed divisor with truncation toward zero;
//!     a quotient outside [MIN, MAX] saturates to MAX or MIN by its sign.
//!   * sqrt: negative input returns 0 (defined, no trap). Otherwise the
//!     result is `floor(sqrt(raw << 32))`: the left shift is exact and the
//!     integer square root truncates down (floor, toward zero for the
//!     non-negative value). The result is <= 2^48, so saturation is never
//!     reached.
//!   * comparisons: signed order of the raw i64 values (the scale 2^32 is
//!     positive, so raw order equals value order).
//!
//! The arithmetic/sqrt/compare kernels use integer operations only: 64-bit
//! add/sub/compare, i128 mul/div (integer product and integer division, lowered
//! to integer instructions by the compiler), and a 64-bit digit-by-digit sqrt.
//! There is no f64 round trip in any operation. `fromF64`/`toF64` remain
//! boundary conversions for existing callers and are never used by the
//! operations.
//!
//! The legacy Q24.8 `fixed` type lives in core.zig/vm.zig/backends and is
//! untouched by this module.

const std = @import("std");

pub const FRAC_BITS: u6 = 32;
pub const ONE: i64 = 1 << FRAC_BITS;
pub const MAX: i64 = std.math.maxInt(i64);
pub const MIN: i64 = std.math.minInt(i64);
/// The largest representable VALUE (not raw), as an integer.
pub const MAX_VALUE: i64 = MAX >> FRAC_BITS;
/// The smallest representable VALUE (not raw), as an integer.
pub const MIN_VALUE: i64 = MIN >> FRAC_BITS;

/// The engine error code a cart gets from `divOr` on a zero divisor.
/// -38 continues the slice-3 range (-37 = layout swap).
pub const ERR_DIV_ZERO: i32 = -38;
/// Saturation was applied (the caller asked for the code).
pub const SATURATED: i32 = 1;

pub const Q32 = struct {
    raw: i64,

    pub const zero = Q32{ .raw = 0 };
    pub const one = Q32{ .raw = ONE };
    pub const max = Q32{ .raw = MAX };
    pub const min = Q32{ .raw = MIN };

    pub fn fromInt(v: i64) Q32 {
        if (v > MAX_VALUE) return max;
        if (v < MIN_VALUE) return min;
        return .{ .raw = v << FRAC_BITS };
    }

    /// Build from an f64 with round-to-nearest; saturates out-of-range input.
    /// Boundary conversion only; the arithmetic operations never use f64.
    pub fn fromF64(v: f64) Q32 {
        const scaled = v * 4294967296.0; // 2^32
        if (scaled >= 9223372036854775807.0) return max;
        if (scaled <= -9223372036854775808.0) return min;
        return .{ .raw = @intFromFloat(@round(scaled)) };
    }

    pub fn toF64(self: Q32) f64 {
        return @as(f64, @floatFromInt(self.raw)) / 4294967296.0;
    }

    pub fn add(a: Q32, b: Q32) Q32 {
        return .{ .raw = rawAdd(a.raw, b.raw) };
    }

    pub fn sub(a: Q32, b: Q32) Q32 {
        return .{ .raw = rawSub(a.raw, b.raw) };
    }

    /// Saturating multiply: floor(product / 2^32), then saturate.
    pub fn mul(a: Q32, b: Q32) Q32 {
        return .{ .raw = rawMul(a.raw, b.raw) };
    }

    /// Saturating divide. A zero divisor is an ERROR, not a value.
    pub fn div(a: Q32, b: Q32) error{DivideByZero}!Q32 {
        if (b.raw == 0) return error.DivideByZero;
        return .{ .raw = rawDiv(a.raw, b.raw) };
    }

    /// The engine-facing form: `ERR_DIV_ZERO` on a zero divisor.
    pub fn divOr(a: Q32, b: Q32, out_code: *i32) Q32 {
        if (b.raw == 0) {
            out_code.* = ERR_DIV_ZERO;
            return zero;
        }
        out_code.* = 0;
        return .{ .raw = rawDiv(a.raw, b.raw) };
    }

    pub fn neg(a: Q32) Q32 {
        return .{ .raw = rawSub(0, a.raw) };
    }

    /// Floor integer square root; negative input returns 0.
    pub fn sqrt(a: Q32) Q32 {
        return .{ .raw = rawSqrt(a.raw) };
    }

    /// Signed comparison: -1 if a < b, 0 if equal, +1 if a > b.
    pub fn cmp(a: Q32, b: Q32) i32 {
        return rawCmp(a.raw, b.raw);
    }
};

/// Saturating signed add: positive overflow -> MAX, negative -> MIN.
pub fn rawAdd(a: i64, b: i64) i64 {
    const s, const ov = @addWithOverflow(a, b);
    if (ov != 0) return if (a >= 0) MAX else MIN;
    return s;
}

/// Saturating signed subtract: positive overflow -> MAX, negative -> MIN.
pub fn rawSub(a: i64, b: i64) i64 {
    const s, const ov = @subWithOverflow(a, b);
    if (ov != 0) return if (a >= 0) MAX else MIN;
    return s;
}

/// Q32.32 multiply: floor(product / 2^32) with signed saturation.
/// The product is formed exactly in i128 and the arithmetic right shift by
/// 32 is floor(product / 2^32) (round toward -infinity).
pub fn rawMul(a: i64, b: i64) i64 {
    const p: i128 = @as(i128, a) * @as(i128, b);
    const q: i128 = p >> FRAC_BITS;
    if (q > MAX) return MAX;
    if (q < MIN) return MIN;
    return @intCast(q);
}

/// Q32.32 divide: trunc((a << 32) / b) with signed saturation; b == 0 -> 0.
/// The shifted numerator fits in 96 bits inside i128, so the shift is exact;
/// integer division truncates toward zero. No trap: zero is guarded and the
/// quotient is saturated to the i64 range.
pub fn rawDiv(a: i64, b: i64) i64 {
    if (b == 0) return 0;
    const num: i128 = @as(i128, a) << FRAC_BITS;
    const q: i128 = @divTrunc(num, @as(i128, b));
    if (q > MAX) return MAX;
    if (q < MIN) return MIN;
    return @intCast(q);
}

/// Q32.32 square root: floor(sqrt(raw << 32)); negative -> 0.
/// Digit-by-digit integer square root over the 96-bit shifted input.
pub fn rawSqrt(a: i64) i64 {
    if (a <= 0) return 0;
    const raw: u64 = @intCast(a);
    const n_hi: u64 = raw >> 32; // bits 64..95 (top bit 95 is zero)
    const n_lo: u64 = raw << 32;
    var rem: u64 = 0;
    var root: u64 = 0;
    var k: i32 = 47;
    while (k >= 0) : (k -= 1) {
        const sh: i32 = 2 * k;
        var pair: u64 = 0;
        if (sh >= 64) {
            pair = (n_hi >> @as(u6, @intCast(sh - 64))) & 3;
        } else {
            pair = (n_lo >> @as(u6, @intCast(sh))) & 3;
        }
        rem = (rem << 2) | pair;
        root <<= 1;
        const trial: u64 = (root << 1) | 1;
        if (rem >= trial) {
            rem -= trial;
            root |= 1;
        }
    }
    return @intCast(root);
}

/// Signed raw comparison returning -1, 0, +1.
pub fn rawCmp(a: i64, b: i64) i32 {
    if (a < b) return -1;
    if (a > b) return 1;
    return 0;
}

pub fn rawEq(a: i64, b: i64) i32 {
    return @intFromBool(a == b);
}
pub fn rawNe(a: i64, b: i64) i32 {
    return @intFromBool(a != b);
}
pub fn rawLt(a: i64, b: i64) i32 {
    return @intFromBool(a < b);
}
pub fn rawGt(a: i64, b: i64) i32 {
    return @intFromBool(a > b);
}
pub fn rawLe(a: i64, b: i64) i32 {
    return @intFromBool(a <= b);
}
pub fn rawGe(a: i64, b: i64) i32 {
    return @intFromBool(a >= b);
}

// ---------------- F5c boundary conversions ----------------
// Exact where stated, saturating/truncating/rounding exactly as documented
// in STATE/WORKLOG. The VM and every AOT tier call these same functions.

/// i64 integer value -> Q32.32 raw: exact for [-2^31, 2^31-1], else saturates.
pub fn rawFromI64(v: i64) i64 {
    return Q32.fromInt(v).raw;
}

/// Q32.32 raw -> i64 integer value: truncates toward zero (range fits i64).
pub fn rawToI64(raw: i64) i64 {
    return @divTrunc(raw, ONE);
}

/// Binary64 bits -> Q32.32 raw: nearest integer (`@round`, ties away from
/// zero), saturating; NaN -> 0. Input 1.0 maps to raw 2^32.
pub fn rawFromF64(bits: u64) i64 {
    const v: f64 = @bitCast(bits);
    if (v != v) return 0;
    const scaled = v * 4294967296.0;
    if (scaled >= 9223372036854775807.0) return MAX;
    if (scaled <= -9223372036854775808.0) return MIN;
    return @intFromFloat(@round(scaled));
}

/// Q32.32 raw -> binary64 bits (raw / 2^32, IEEE RNE).
pub fn rawToF64(raw: i64) u64 {
    const q = Q32{ .raw = raw };
    return @bitCast(q.toF64());
}

/// Legacy Q24.8 raw -> Q32.32 raw: exact (`raw << 24`, fits i64).
pub fn rawFromFixed(fx: i32) i64 {
    return @as(i64, fx) << 24;
}

/// Q32.32 raw -> legacy Q24.8 raw: round-to-nearest-even from the 24
/// dropped fractional bits, saturating to i32 MIN/MAX.
pub fn rawToFixed(raw: i64) i32 {
    const neg = raw < 0;
    const mag: u64 = if (neg) @as(u64, @intCast(-(raw + 1))) + 1 else @as(u64, @intCast(raw));
    const q: u64 = mag >> 24;
    const rem: u64 = mag & ((@as(u64, 1) << 24) - 1);
    const half: u64 = @as(u64, 1) << 23;
    var r: u64 = q;
    if (rem > half or (rem == half and (q & 1) != 0)) r += 1;
    if (r > 0x7FFFFFFF) return if (neg) std.math.minInt(i32) else std.math.maxInt(i32);
    const iv: i32 = @intCast(r);
    return if (neg) -iv else iv;
}
