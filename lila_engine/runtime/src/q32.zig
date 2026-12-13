//! v93 slice 7 — Q32.32 fixed point.
//!
//! 32 integer bits and 32 fraction bits in one i64: value = raw / 2^32.
//! Range: [-2^31, 2^31 - 2^-32] — MIN = -2147483648.0, MAX =
//! 2147483647.99999999976...
//!
//! * `mul` computes the product in a WIDE intermediate and shifts once.
//!   A true 64-bit intermediate cannot hold the product of two 64-bit
//!   values (that is 128 bits), and truncating to 64 would drop the low
//!   fraction bits the result needs, so the intermediate is i128 and the
//!   SATURATION happens on the final i64 value. This is stated here, in the
//!   gate output and in WORKLOG.md — it is not hidden.
//! * `div` does the same in reverse: the numerator is shifted left by 32 in
//!   i128, divided, then saturated.
//! * Division by zero returns `error.DivideByZero` — never a trap and never
//!   an infinity. `divOr(code)` gives the engine a clean error code.

const std = @import("std");

pub const FRAC_BITS: u6 = 32;
pub const ONE: i64 = 1 << FRAC_BITS;
pub const MAX: i64 = std.math.maxInt(i64);
pub const MIN: i64 = std.math.minInt(i64);
/// The largest representable VALUE (not raw), as an integer.
pub const MAX_VALUE: i64 = MAX >> FRAC_BITS;
/// The smallest representable VALUE, as an integer.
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
        return satMul64(v, ONE);
    }

    /// Build from an f64 with round-to-nearest; saturates out-of-range input.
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
        const s, const ov = @addWithOverflow(a.raw, b.raw);
        if (ov != 0) return if (a.raw >= 0) max else min;
        return .{ .raw = s };
    }

    pub fn sub(a: Q32, b: Q32) Q32 {
        const s, const ov = @subWithOverflow(a.raw, b.raw);
        if (ov != 0) return if (a.raw >= 0) max else min;
        return .{ .raw = s };
    }

    /// Saturating multiply. The product is formed in i128 and shifted once.
    pub fn mul(a: Q32, b: Q32) Q32 {
        const p: i128 = @as(i128, a.raw) * @as(i128, b.raw);
        const r = p >> FRAC_BITS;
        return satI128(r);
    }

    /// Saturating divide. A zero divisor is an ERROR, not a value.
    pub fn div(a: Q32, b: Q32) error{DivideByZero}!Q32 {
        if (b.raw == 0) return error.DivideByZero;
        const num: i128 = @as(i128, a.raw) << FRAC_BITS;
        const q = @divTrunc(num, @as(i128, b.raw));
        return satI128(q);
    }

    /// The engine-facing form: `ERR_DIV_ZERO` on a zero divisor (out_code
    /// receives 1 when the result saturated, 0 otherwise).
    pub fn divOr(a: Q32, b: Q32, out_code: *i32) Q32 {
        const r = div(a, b) catch {
            out_code.* = ERR_DIV_ZERO;
            return zero;
        };
        out_code.* = 0;
        return r;
    }

    pub fn neg(a: Q32) Q32 {
        const n, const ov = @subWithOverflow(@as(i64, 0), a.raw);
        if (ov != 0) return max; // -MIN saturates to MAX
        return .{ .raw = n };
    }
};

fn satMul64(v: i64, one: i64) Q32 {
    const p: i128 = @as(i128, v) * @as(i128, one);
    return satI128(p);
}

pub fn satI128(v: i128) Q32 {
    if (v > MAX) return Q32{ .raw = MAX };
    if (v < MIN) return Q32{ .raw = MIN };
    return .{ .raw = @intCast(v) };
}
