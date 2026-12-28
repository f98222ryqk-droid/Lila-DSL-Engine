//! ============================================================================
//! LILA SOFTFLOAT — the pure-integer IEEE-754 differential oracle (F1).
//! ============================================================================
//!
//! TEST-ONLY. `/runtime/src/ffast.zig` is the engine's ONE live float
//! surface (locked hardware SSE2/NEON/Wasm instructions or, with the
//! `FP_NATIVE=false` profile, this oracle as the fallback). This file is
//! NEVER imported by the shipped runner/wasm with the default profile; it
//! exists so `test_fp_native.sh` can prove every hardware operation
//! bit-for-bit against an independent integer implementation.
//!
//! Contract (must match ffast.zig exactly):
//!   * RNE rounding, full IEEE subnormals, correct signed zeros,
//!     overflow -> infinity, invalid -> NaN.
//!   * EVERY NaN result is the canonical quiet NaN: 0x7FC00000 (f32) /
//!     0x7FF8000000000000 (f64). No operand payload ever escapes.
//!   * fmin/fmax: if b is NaN return a; else if a is NaN return b; both
//!     NaN -> canonical NaN; otherwise min returns a when a < b else b
//!     (ties, including -0/+0, return b); max returns a when a > b else b.
//!   * fabs clears the sign; a NaN input becomes the canonical NaN.
//!   * floor/ceil/trunc/round are exact integer-valued results with the
//!     sign of zero preserved; round is nearest with half-way cases AWAY
//!     FROM ZERO (Zig @round / C round). NaN -> canonical NaN.
//!
//! No float arithmetic, no libm, no hardware FP instructions: only u64/u128
//! integers and a fixed 256-bit accumulator for exact sums/FMA.

const std = @import("std");

pub const NAN_F32: u32 = 0x7FC00000;
pub const NAN_F64: u64 = 0x7FF8000000000000;

// ---------------------------------------------------------------------------
// U256 — a fixed 256-bit unsigned accumulator (exact integer sums/FMA)
// ---------------------------------------------------------------------------

const U256 = struct {
    v: [4]u64 = .{ 0, 0, 0, 0 },

    fn fromU64(x: u64) U256 {
        return .{ .v = .{ x, 0, 0, 0 } };
    }

    fn fromU128(x: u128) U256 {
        return .{ .v = .{ @truncate(x), @truncate(x >> 64), 0, 0 } };
    }

    fn isZero(self: U256) bool {
        return (self.v[0] | self.v[1] | self.v[2] | self.v[3]) == 0;
    }

    /// Bit length: 0 for zero, else 1..256.
    fn bitLen(self: U256) u32 {
        var i: usize = 4;
        while (i > 0) {
            i -= 1;
            if (self.v[i] != 0) {
                const lead: u32 = @clz(self.v[i]);
                return @intCast(i * 64 + (64 - lead));
            }
        }
        return 0;
    }

    fn getBit(self: U256, idx: u32) bool {
        if (idx >= 256) return false;
        return ((self.v[idx / 64] >> @intCast(idx % 64)) & 1) != 0;
    }

    /// True when any bit in positions [0, n) is set.
    fn lowNonzero(self: U256, n: u32) bool {
        if (n == 0) return false;
        if (n >= 256) return !self.isZero();
        const full: u32 = n / 64;
        const rem: u32 = n % 64;
        var i: u32 = 0;
        while (i < full) : (i += 1) {
            if (self.v[i] != 0) return true;
        }
        if (rem != 0) {
            const mask: u64 = (@as(u64, 1) << @intCast(rem)) - 1;
            if ((self.v[full] & mask) != 0) return true;
        }
        return false;
    }

    fn shl(self: U256, s: u32) U256 {
        if (s == 0) return self;
        if (s >= 256) return .{};
        const word: u32 = s / 64;
        const bit: u32 = s % 64;
        var r = U256{};
        var i: usize = 4;
        while (i > 0) {
            i -= 1;
            const dst: usize = i;
            var lo: u64 = 0;
            if (dst >= word) {
                const src = dst - word;
                lo = self.v[src] << @intCast(bit);
                if (bit != 0 and src > 0) {
                    lo |= self.v[src - 1] >> @intCast(64 - bit);
                }
            }
            r.v[dst] = lo;
        }
        return r;
    }

    fn shr(self: U256, s: u32) U256 {
        if (s == 0) return self;
        if (s >= 256) return .{};
        const word: u32 = s / 64;
        const bit: u32 = s % 64;
        var r = U256{};
        var i: usize = 0;
        while (i < 4) : (i += 1) {
            const src: usize = i + word;
            if (src >= 4) continue;
            var val: u64 = self.v[src] >> @intCast(bit);
            if (bit != 0 and src + 1 < 4) {
                val |= self.v[src + 1] << @intCast(64 - bit);
            }
            r.v[i] = val;
        }
        return r;
    }

    fn add(a: U256, b: U256) U256 {
        var r = U256{};
        var carry: u128 = 0;
        var i: usize = 0;
        while (i < 4) : (i += 1) {
            const s: u128 = @as(u128, a.v[i]) + @as(u128, b.v[i]) + carry;
            r.v[i] = @truncate(s);
            carry = s >> 64;
        }
        return r;
    }

    fn addOne(a: U256) U256 {
        return a.add(fromU64(1));
    }

    /// a - b; requires a >= b.
    fn sub(a: U256, b: U256) U256 {
        var r = U256{};
        var borrow: u128 = 0;
        var i: usize = 0;
        while (i < 4) : (i += 1) {
            const av: u128 = a.v[i];
            const bv: u128 = @as(u128, b.v[i]) + borrow;
            if (av >= bv) {
                r.v[i] = @intCast(av - bv);
                borrow = 0;
            } else {
                r.v[i] = @intCast((@as(u128, 1) << 64) + av - bv);
                borrow = 1;
            }
        }
        return r;
    }

    fn cmp(a: U256, b: U256) i32 {
        var i: usize = 4;
        while (i > 0) {
            i -= 1;
            if (a.v[i] != b.v[i]) return if (a.v[i] > b.v[i]) 1 else -1;
        }
        return 0;
    }
};

// ---------------------------------------------------------------------------
// Decoding and rounding
// ---------------------------------------------------------------------------

const Dec = struct {
    sign: bool,
    exp: i32, // biased exponent field
    frac: u64,
};

fn dec32(bits: u32) Dec {
    return .{ .sign = (bits >> 31) != 0, .exp = @intCast((bits >> 23) & 0xFF), .frac = bits & 0x7FFFFF };
}

fn dec64(bits: u64) Dec {
    return .{ .sign = (bits >> 63) != 0, .exp = @intCast((bits >> 52) & 0x7FF), .frac = bits & 0xFFFFFFFFFFFFF };
}

fn isNan32(bits: u32) bool {
    const d = dec32(bits);
    return d.exp == 255 and d.frac != 0;
}

fn isNan64(bits: u64) bool {
    const d = dec64(bits);
    return d.exp == 2047 and d.frac != 0;
}

fn isInf32(bits: u32) bool {
    const d = dec32(bits);
    return d.exp == 255 and d.frac == 0;
}

fn isInf64(bits: u64) bool {
    const d = dec64(bits);
    return d.exp == 2047 and d.frac == 0;
}

fn isZero32(bits: u32) bool {
    return (bits & 0x7FFFFFFF) == 0;
}

fn isZero64(bits: u64) bool {
    return (bits & 0x7FFFFFFFFFFFFFFF) == 0;
}

/// Normalized finite nonzero value: value = (-1)^sign * mant * 2^e,
/// with mant having its leading 1 at bit `p-1` (53 for f64, 24 for f32).
const Norm = struct {
    sign: bool,
    mant: u64,
    e: i32,
};

fn norm32(bits: u32) Norm {
    const d = dec32(bits);
    if (d.exp == 0) {
        // subnormal: normalize up to bit 23
        var m: u64 = d.frac;
        var e: i32 = -149;
        if (m == 0) return .{ .sign = d.sign, .mant = 0, .e = 0 };
        while ((m & (@as(u64, 1) << 23)) == 0) {
            m <<= 1;
            e -= 1;
        }
        return .{ .sign = d.sign, .mant = m, .e = e };
    }
    return .{ .sign = d.sign, .mant = d.frac | (@as(u64, 1) << 23), .e = d.exp - 127 - 23 };
}

fn norm64(bits: u64) Norm {
    const d = dec64(bits);
    if (d.exp == 0) {
        var m: u64 = d.frac;
        var e: i32 = -1074;
        if (m == 0) return .{ .sign = d.sign, .mant = 0, .e = 0 };
        while ((m & (@as(u64, 1) << 52)) == 0) {
            m <<= 1;
            e -= 1;
        }
        return .{ .sign = d.sign, .mant = m, .e = e };
    }
    return .{ .sign = d.sign, .mant = d.frac | (@as(u64, 1) << 52), .e = d.exp - 1023 - 52 };
}

/// Round and pack an exact magnitude `m * 2^e` to IEEE binary32/64 (RNE),
/// normalizing every NaN to the canonical quiet NaN.
fn roundPack(comptime T: type, sign: bool, m: U256, e: i32) T {
    const p: i32 = if (T == u32) 24 else 53;
    const emin: i32 = if (T == u32) -126 else -1022;
    const maxexp: i32 = if (T == u32) 127 else 1023;
    const fracbits: i32 = p - 1;
    const bias: i32 = if (T == u32) 127 else 1023;
    const signbit: u64 = if (T == u32) (@as(u64, 1) << 31) else (@as(u64, 1) << 63);
    const infbits: u64 = if (T == u32) 0x7F800000 else 0x7FF0000000000000;
    const sflag: u64 = if (sign) signbit else 0;

    if (m.isZero()) return @intCast(sflag);

    const top: i32 = e + @as(i32, @intCast(m.bitLen())) - 1;
    const k: i32 = @max(top - (p - 1), emin - (p - 1));
    const sh: i32 = k - e;
    var q: U256 = undefined;
    var kk: i32 = k;
    if (sh > 0) {
        const s: u32 = @intCast(sh);
        const keep = m.shr(s);
        const guard = if (s >= 1) m.getBit(s - 1) else false;
        const sticky = if (s >= 2) m.lowNonzero(s - 1) else false;
        const round_up = guard and (sticky or keep.getBit(0));
        q = if (round_up) keep.addOne() else keep;
    } else {
        q = m.shl(@intCast(-sh));
    }
    if (q.isZero()) return @intCast(sflag);
    if (q.bitLen() > @as(u32, @intCast(p))) {
        q = q.shr(1);
        kk += 1;
    }
    const top2: i32 = kk + @as(i32, @intCast(q.bitLen())) - 1;
    if (top2 > maxexp) return @intCast(sflag | infbits);
    const mask: u64 = (@as(u64, 1) << @intCast(fracbits)) - 1;
    if (top2 >= emin) {
        const expfield: u64 = @intCast(top2 + bias);
        const frac: u64 = q.v[0] & mask;
        return @intCast(sflag | (expfield << @intCast(fracbits)) | frac);
    }
    // subnormal: q < 2^(p-1), bits are the fraction directly
    return @intCast(sflag | (q.v[0] & mask));
}

// ---------------------------------------------------------------------------
// Exact sum of one or two terms (add/sub/fma), aligned in a 256-bit window
// ---------------------------------------------------------------------------

const Sum = struct {
    sign: bool,
    mag: U256,
    e: i32,
    zero: bool,
};

fn sumTerms(sa: bool, ma: U256, ea: i32, sb: bool, mb: U256, eb: i32) Sum {
    const ma_zero = ma.isZero();
    const mb_zero = mb.isZero();
    if (ma_zero and mb_zero) return .{ .sign = sa and sb, .mag = .{}, .e = 0, .zero = true };
    if (ma_zero) return .{ .sign = sb, .mag = mb, .e = eb, .zero = false };
    if (mb_zero) return .{ .sign = sa, .mag = ma, .e = ea, .zero = false };

    const topa: i32 = ea + @as(i32, @intCast(ma.bitLen()));
    const topb: i32 = eb + @as(i32, @intCast(mb.bitLen()));
    const maxtop: i32 = @max(topa, topb);
    // Place the largest term's top bit at position 253 (inside 256 bits).
    const base: i32 = maxtop - 254;

    const al = alignTerm(ma, ea - base);
    const bl = alignTerm(mb, eb - base);
    if (sa == sb) {
        return .{ .sign = sa, .mag = al.add(bl), .e = base, .zero = false };
    }
    const c = al.cmp(bl);
    if (c == 0) return .{ .sign = false, .mag = .{}, .e = base, .zero = true }; // x + -x = +0 (RNE)
    if (c > 0) return .{ .sign = sa, .mag = al.sub(bl), .e = base, .zero = false };
    return .{ .sign = sb, .mag = bl.sub(al), .e = base, .zero = false };
}

fn alignTerm(m: U256, shift: i32) U256 {
    if (shift >= 0) {
        return m.shl(@intCast(shift));
    }
    const r: i32 = -shift;
    if (r >= 256) {
        // Everything is shifted out: keep one sticky bit at position 0.
        return U256.fromU64(1);
    }
    const rs: u32 = @intCast(r);
    const lost = m.lowNonzero(rs);
    var out = m.shr(rs);
    if (lost) out.v[0] |= 1;
    return out;
}

// ---------------------------------------------------------------------------
// binary32 operations
// ---------------------------------------------------------------------------

pub fn add(a: u32, b: u32) u32 {
    return addSub32(a, b, false);
}

pub fn sub(a: u32, b: u32) u32 {
    return addSub32(a, b, true);
}

fn addSub32(a: u32, b: u32, flip: bool) u32 {
    if (isNan32(a) or isNan32(b)) return NAN_F32;
    const da = dec32(a);
    const db = dec32(b);
    const sb = if (flip) !db.sign else db.sign;
    if (isInf32(a) or isInf32(b)) {
        if (isInf32(a) and isInf32(b) and da.sign != sb) return NAN_F32;
        if (isInf32(a)) return if (da.sign) 0xFF800000 else 0x7F800000;
        return if (sb) 0xFF800000 else 0x7F800000;
    }
    const za = isZero32(a);
    const zb = isZero32(b);
    if (za and zb) return if (da.sign and sb) 0x80000000 else 0;
    const na = if (za) Norm{ .sign = da.sign, .mant = 0, .e = 0 } else norm32(a);
    const nb = if (zb) Norm{ .sign = db.sign, .mant = 0, .e = 0 } else norm32(b);
    const ma: U256 = if (za) U256{} else U256.fromU64(na.mant);
    const mb: U256 = if (zb) U256{} else U256.fromU64(nb.mant);
    const s = sumTerms(da.sign, ma, if (za) 0 else na.e, sb, mb, if (zb) 0 else nb.e);
    if (s.zero) return 0; // RNE exact cancellation -> +0
    return roundPack(u32, s.sign, s.mag, s.e);
}

pub fn mul(a: u32, b: u32) u32 {
    if (isNan32(a) or isNan32(b)) return NAN_F32;
    const da = dec32(a);
    const db = dec32(b);
    const sr = da.sign != db.sign;
    if (isInf32(a) or isInf32(b)) {
        if (isZero32(a) or isZero32(b)) return NAN_F32;
        return if (sr) 0xFF800000 else 0x7F800000;
    }
    if (isZero32(a) or isZero32(b)) return if (sr) 0x80000000 else 0;
    const na = norm32(a);
    const nb = norm32(b);
    const prod: u128 = @as(u128, na.mant) * @as(u128, nb.mant);
    return roundPack(u32, sr, U256.fromU128(prod), na.e + nb.e);
}

pub fn div(a: u32, b: u32) u32 {
    return divGeneric(u32, a, b);
}

pub fn fma(x: u32, y: u32, z: u32) u32 {
    return fmaGeneric(u32, x, y, z);
}

pub fn sqrt(x: u32) u32 {
    return sqrtGeneric(u32, x);
}

pub fn eq(a: u32, b: u32) bool {
    if (isNan32(a) or isNan32(b)) return false;
    return cmp32(a, b) == 0;
}

pub fn ne(a: u32, b: u32) bool {
    return !eq(a, b);
}

pub fn lt(a: u32, b: u32) bool {
    if (isNan32(a) or isNan32(b)) return false;
    return cmp32(a, b) < 0;
}

pub fn gt(a: u32, b: u32) bool {
    return lt(b, a);
}

pub fn le(a: u32, b: u32) bool {
    if (isNan32(a) or isNan32(b)) return false;
    return cmp32(a, b) <= 0;
}

pub fn ge(a: u32, b: u32) bool {
    return le(b, a);
}

fn cmp32(a: u32, b: u32) i32 {
    const za = isZero32(a);
    const zb = isZero32(b);
    if (za and zb) return 0;
    const sa = (a >> 31) != 0;
    const sb = (b >> 31) != 0;
    if (sa != sb) return if (sa) -1 else 1;
    if (za) return if (sa) 1 else -1;
    if (zb) return if (sa) -1 else 1;
    if (a == b) return 0;
    const ag = a > b;
    if (!sa) return if (ag) 1 else -1;
    return if (ag) -1 else 1;
}

pub fn fmin(a: u32, b: u32) u32 {
    if (isNan32(b)) return if (isNan32(a)) NAN_F32 else a;
    if (isNan32(a)) return b;
    return if (cmp32(a, b) < 0) a else b;
}

pub fn fmax(a: u32, b: u32) u32 {
    if (isNan32(b)) return if (isNan32(a)) NAN_F32 else a;
    if (isNan32(a)) return b;
    return if (cmp32(a, b) > 0) a else b;
}

pub fn fabs(a: u32) u32 {
    if (isNan32(a)) return NAN_F32;
    return a & 0x7FFFFFFF;
}

pub fn floor(a: u32) u32 {
    return roundIntegral(u32, a, .floor);
}

pub fn ceil(a: u32) u32 {
    return roundIntegral(u32, a, .ceil);
}

pub fn trunc(a: u32) u32 {
    return roundIntegral(u32, a, .trunc);
}

pub fn round(a: u32) u32 {
    return roundIntegral(u32, a, .rnear);
}

// ---------------------------------------------------------------------------
// binary64 operations
// ---------------------------------------------------------------------------

pub fn f64_add(a: u64, b: u64) u64 {
    return addSub64(a, b, false);
}

pub fn f64_sub(a: u64, b: u64) u64 {
    return addSub64(a, b, true);
}

fn addSub64(a: u64, b: u64, flip: bool) u64 {
    if (isNan64(a) or isNan64(b)) return NAN_F64;
    const da = dec64(a);
    const db = dec64(b);
    const sb = if (flip) !db.sign else db.sign;
    if (isInf64(a) or isInf64(b)) {
        if (isInf64(a) and isInf64(b) and da.sign != sb) return NAN_F64;
        if (isInf64(a)) return if (da.sign) 0xFFF0000000000000 else 0x7FF0000000000000;
        return if (sb) 0xFFF0000000000000 else 0x7FF0000000000000;
    }
    const za = isZero64(a);
    const zb = isZero64(b);
    if (za and zb) return if (da.sign and sb) 0x8000000000000000 else 0;
    const na = if (za) Norm{ .sign = da.sign, .mant = 0, .e = 0 } else norm64(a);
    const nb = if (zb) Norm{ .sign = db.sign, .mant = 0, .e = 0 } else norm64(b);
    const ma: U256 = if (za) U256{} else U256.fromU64(na.mant);
    const mb: U256 = if (zb) U256{} else U256.fromU64(nb.mant);
    const s = sumTerms(da.sign, ma, if (za) 0 else na.e, sb, mb, if (zb) 0 else nb.e);
    if (s.zero) return 0;
    return roundPack(u64, s.sign, s.mag, s.e);
}

pub fn f64_mul(a: u64, b: u64) u64 {
    if (isNan64(a) or isNan64(b)) return NAN_F64;
    const da = dec64(a);
    const db = dec64(b);
    const sr = da.sign != db.sign;
    if (isInf64(a) or isInf64(b)) {
        if (isZero64(a) or isZero64(b)) return NAN_F64;
        return if (sr) 0xFFF0000000000000 else 0x7FF0000000000000;
    }
    if (isZero64(a) or isZero64(b)) return if (sr) 0x8000000000000000 else 0;
    const na = norm64(a);
    const nb = norm64(b);
    const prod: u128 = @as(u128, na.mant) * @as(u128, nb.mant);
    return roundPack(u64, sr, U256.fromU128(prod), na.e + nb.e);
}

pub fn f64_div(a: u64, b: u64) u64 {
    return divGeneric(u64, a, b);
}

pub fn f64_fma(x: u64, y: u64, z: u64) u64 {
    return fmaGeneric(u64, x, y, z);
}

pub fn f64_sqrt(x: u64) u64 {
    return sqrtGeneric(u64, x);
}

pub fn f64_eq(a: u64, b: u64) bool {
    if (isNan64(a) or isNan64(b)) return false;
    return cmp64(a, b) == 0;
}

pub fn f64_ne(a: u64, b: u64) bool {
    return !f64_eq(a, b);
}

pub fn f64_lt(a: u64, b: u64) bool {
    if (isNan64(a) or isNan64(b)) return false;
    return cmp64(a, b) < 0;
}

pub fn f64_gt(a: u64, b: u64) bool {
    return f64_lt(b, a);
}

pub fn f64_le(a: u64, b: u64) bool {
    if (isNan64(a) or isNan64(b)) return false;
    return cmp64(a, b) <= 0;
}

pub fn f64_ge(a: u64, b: u64) bool {
    return f64_le(b, a);
}

fn cmp64(a: u64, b: u64) i32 {
    const za = isZero64(a);
    const zb = isZero64(b);
    if (za and zb) return 0;
    const sa = (a >> 63) != 0;
    const sb = (b >> 63) != 0;
    if (sa != sb) return if (sa) -1 else 1;
    if (za) return if (sa) 1 else -1;
    if (zb) return if (sa) -1 else 1;
    if (a == b) return 0;
    const ag = a > b;
    if (!sa) return if (ag) 1 else -1;
    return if (ag) -1 else 1;
}

pub fn f64_fmin(a: u64, b: u64) u64 {
    if (isNan64(b)) return if (isNan64(a)) NAN_F64 else a;
    if (isNan64(a)) return b;
    return if (cmp64(a, b) < 0) a else b;
}

pub fn f64_fmax(a: u64, b: u64) u64 {
    if (isNan64(b)) return if (isNan64(a)) NAN_F64 else a;
    if (isNan64(a)) return b;
    return if (cmp64(a, b) > 0) a else b;
}

pub fn f64_fabs(a: u64) u64 {
    if (isNan64(a)) return NAN_F64;
    return a & 0x7FFFFFFFFFFFFFFF;
}

pub fn f64_floor(a: u64) u64 {
    return roundIntegral(u64, a, .floor);
}

pub fn f64_ceil(a: u64) u64 {
    return roundIntegral(u64, a, .ceil);
}

pub fn f64_trunc(a: u64) u64 {
    return roundIntegral(u64, a, .trunc);
}

pub fn f64_round(a: u64) u64 {
    return roundIntegral(u64, a, .rnear);
}

// ---------------------------------------------------------------------------
// Generic division, FMA, square root (shared by both formats)
// ---------------------------------------------------------------------------

fn isNanBits(comptime T: type, x: T) bool {
    return if (T == u32) isNan32(@intCast(x)) else isNan64(@intCast(x));
}

fn isInfBits(comptime T: type, x: T) bool {
    return if (T == u32) isInf32(@intCast(x)) else isInf64(@intCast(x));
}

fn isZeroBits(comptime T: type, x: T) bool {
    return if (T == u32) isZero32(@intCast(x)) else isZero64(@intCast(x));
}

fn signOf(comptime T: type, x: T) bool {
    return if (T == u32) ((@as(u32, @intCast(x)) >> 31) != 0) else ((@as(u64, @intCast(x)) >> 63) != 0);
}

fn infBits(comptime T: type, sign: bool) T {
    if (T == u32) return @intCast(if (sign) @as(u32, 0xFF800000) else @as(u32, 0x7F800000));
    return @intCast(if (sign) @as(u64, 0xFFF0000000000000) else @as(u64, 0x7FF0000000000000));
}

fn zeroBits(comptime T: type, sign: bool) T {
    if (T == u32) return @intCast(if (sign) @as(u32, 0x80000000) else @as(u32, 0));
    return @intCast(if (sign) @as(u64, 0x8000000000000000) else @as(u64, 0));
}

fn nanBits(comptime T: type) T {
    return if (T == u32) @intCast(NAN_F32) else @intCast(NAN_F64);
}

fn normBits(comptime T: type, x: T) Norm {
    return if (T == u32) norm32(@intCast(x)) else norm64(@intCast(x));
}

fn divGeneric(comptime T: type, a: T, b: T) T {
    if (isNanBits(T, a) or isNanBits(T, b)) return nanBits(T);
    const sa = signOf(T, a);
    const sb = signOf(T, b);
    const sr = sa != sb;
    if (isInfBits(T, a)) {
        if (isInfBits(T, b)) return nanBits(T);
        return infBits(T, sr);
    }
    if (isInfBits(T, b)) return zeroBits(T, sr);
    if (isZeroBits(T, b)) {
        if (isZeroBits(T, a)) return nanBits(T);
        return infBits(T, sr);
    }
    if (isZeroBits(T, a)) return zeroBits(T, sr);

    const p: i32 = if (T == u32) 24 else 53;
    const na = normBits(T, a);
    const nb = normBits(T, b);
    const la: i32 = @intCast(64 - @clz(na.mant));
    const lb: i32 = @intCast(64 - @clz(nb.mant));
    var S: i32 = lb + p + 3 - la;
    if (S < 0) S = 0;
    const num: u128 = @as(u128, na.mant) << @intCast(S);
    const den: u128 = nb.mant;
    const q: u128 = num / den;
    const rem: u128 = num % den;
    const m: U256 = U256.fromU128((q << 1) | (if (rem != 0) @as(u128, 1) else 0));
    const e: i32 = na.e - nb.e - S - 1;
    return roundPack(T, sr, m, e);
}

fn fmaGeneric(comptime T: type, x: T, y: T, z: T) T {
    if (isNanBits(T, x) or isNanBits(T, y) or isNanBits(T, z)) return nanBits(T);
    const sx = signOf(T, x);
    const sy = signOf(T, y);
    const sz = signOf(T, z);
    const sp = sx != sy;
    const x_inf = isInfBits(T, x);
    const y_inf = isInfBits(T, y);
    const z_inf = isInfBits(T, z);
    const x_zero = isZeroBits(T, x);
    const y_zero = isZeroBits(T, y);
    const z_zero = isZeroBits(T, z);
    if ((x_inf and y_zero) or (x_zero and y_inf)) return nanBits(T);
    const p_inf = x_inf or y_inf;
    if (p_inf and z_inf and sp != sz) return nanBits(T);
    if (p_inf) return infBits(T, sp);
    if (z_inf) return infBits(T, sz);
    const p_zero = x_zero or y_zero;

    // exact product (zero product handled via zero-term rules)
    var mp: U256 = .{};
    var ep: i32 = 0;
    if (!p_zero) {
        const nx = normBits(T, x);
        const ny = normBits(T, y);
        mp = U256.fromU128(@as(u128, nx.mant) * @as(u128, ny.mant));
        ep = nx.e + ny.e;
    }
    if (p_zero and z_zero) return zeroBits(T, sp and sz);
    if (p_zero) return roundPack(T, sz, U256.fromU64(normBits(T, z).mant), normBits(T, z).e);
    if (z_zero) return roundPack(T, sp, mp, ep);
    const nz = normBits(T, z);
    const s = sumTerms(sp, mp, ep, sz, U256.fromU64(nz.mant), nz.e);
    if (s.zero) return 0; // exact cancellation -> +0 (RNE)
    return roundPack(T, s.sign, s.mag, s.e);
}

fn isqrt128(n: u128) u128 {
    var num = n;
    var res: u128 = 0;
    var bit: u128 = @as(u128, 1) << 126;
    while (bit != 0) : (bit >>= 2) {
        if (num >= res + bit) {
            num -= res + bit;
            res = (res >> 1) + bit;
        } else {
            res >>= 1;
        }
    }
    return res;
}

fn sqrtGeneric(comptime T: type, x: T) T {
    if (isNanBits(T, x)) return nanBits(T);
    if (isZeroBits(T, x)) return x; // sqrt(-0) = -0
    if (signOf(T, x)) return nanBits(T); // negative finite -> invalid
    if (isInfBits(T, x)) return x;
    const p: i32 = if (T == u32) 24 else 53;
    const n = normBits(T, x);
    var mant: u128 = n.mant;
    var e: i32 = n.e;
    if ((e & 1) != 0) {
        mant <<= 1;
        e -= 1;
    }
    const la: i32 = @intCast(128 - @clz(mant));
    var S: i32 = p + 4 - @divTrunc(la + 1, 2);
    if (S < 0) S = 0;
    const N: u128 = mant << @intCast(2 * S);
    const r: u128 = isqrt128(N);
    const exact = (r * r) == N;
    const m: U256 = U256.fromU128((r << 1) | (if (exact) @as(u128, 0) else @as(u128, 1)));
    const er: i32 = @divTrunc(e, 2) - S - 1;
    return roundPack(T, false, m, er);
}

// ---------------------------------------------------------------------------
// floor / ceil / trunc / round (half away from zero)
// ---------------------------------------------------------------------------

const RoundMode = enum { floor, ceil, trunc, rnear };

fn roundIntegral(comptime T: type, x: T, mode: RoundMode) T {
    if (isNanBits(T, x)) return nanBits(T);
    if (isInfBits(T, x)) return x;
    if (isZeroBits(T, x)) return x;
    const sign = signOf(T, x);
    const n = normBits(T, x);
    if (n.e >= 0) return x; // already an integer
    const s: i32 = -n.e;
    var intpart: u64 = 0;
    var frac_nonzero: bool = false;
    var inc: bool = false;
    if (s >= 64) {
        // |x| < 2^-10: only floor/ceil can step to a nonzero integer.
        frac_nonzero = true;
    } else {
        const us: u6 = @intCast(s);
        intpart = n.mant >> us;
        const mask: u64 = (@as(u64, 1) << us) - 1;
        frac_nonzero = (n.mant & mask) != 0;
        if (mode == .rnear and frac_nonzero) {
            const half: u64 = @as(u64, 1) << @intCast(s - 1);
            const frac: u64 = n.mant & mask;
            inc = frac >= half; // ties away from zero
        }
    }
    switch (mode) {
        .trunc, .rnear => {},
        .floor => if (sign and frac_nonzero) {
            inc = true;
        },
        .ceil => if ((!sign) and frac_nonzero) {
            inc = true;
        },
    }
    if (inc) intpart +|= 1;
    if (intpart == 0) return zeroBits(T, sign);
    return roundPack(T, sign, U256.fromU64(intpart), 0);
}

test "softfloat oracle self-check: canonical NaN and basic corners" {
    try std.testing.expectEqual(NAN_F32, add(0x7F800001, 1));
    try std.testing.expectEqual(NAN_F32, fmin(0x7F800001, 0xFFC01234));
    try std.testing.expectEqual(@as(u32, 0x3F800000), add(0x3F800000, 0));
    try std.testing.expectEqual(@as(u32, 0x40000000), add(0x3F800000, 0x3F800000));
    try std.testing.expectEqual(NAN_F64, f64_sqrt(0xBFF0000000000000));
    try std.testing.expectEqual(@as(u64, 0x3FF0000000000000), f64_add(0x3FF0000000000000, 0));
    try std.testing.expectEqual(@as(u32, 0x40400000), round(0x40200000)); // round(2.5)=3
    try std.testing.expectEqual(@as(u32, 0xC0400000), round(0xC0200000)); // round(-2.5)=-3
}
