//! F3 double-double (dd) core: a pair of binary64 values carrying about
//! 106 bits of significand with the full binary64 exponent range.
//!
//! Built only from locked IEEE binary64 arithmetic, explicit FMA through
//! `ffast.fmaRaw64`, comparisons and integer bit work. No host libm and no
//! 128-bit integer arithmetic.
//!
//! Canonical form: `hi` is the rounded binary64 value and `lo` is the exact
//! remainder, so |lo| <= 0.5 ulp(hi). Every public arithmetic result is
//! returned canonical. Non-canonical inputs (NaN, infinity, overlapping or
//! non-finite hi/lo, tiny lo) are normalized by `canon`.
//!
//! NaN rule (same as F1/F2): any NaN output is the canonical quiet NaN
//! 0x7FF8000000000000; the companion component is +0.0.

const builtin = @import("builtin");
const ff = @import("ffast.zig");

pub const DD = struct {
    hi: f64,
    lo: f64,
};

pub const ZERO: DD = DD{ .hi = 0.0, .lo = 0.0 };
pub const NAN_F64: f64 = @bitCast(ff.NAN_CANON_F64);
pub const INF_F64: f64 = @bitCast(ff.INF_POS_F64);

inline fn isNan(x: f64) bool {
    return x != x;
}
inline fn isInf(x: f64) bool {
    const b: u64 = @bitCast(x);
    return (b & 0x7FFF_FFFF_FFFF_FFFF) == 0x7FF0_0000_0000_0000;
}
inline fn isZero(x: f64) bool {
    return x == 0.0;
}
inline fn negF(x: f64) f64 {
    const b: u64 = @bitCast(x);
    return @bitCast(b ^ 0x8000_0000_0000_0000);
}
inline fn absF(x: f64) f64 {
    const b: u64 = @bitCast(x);
    return @bitCast(b & 0x7FFF_FFFF_FFFF_FFFF);
}
inline fn copySign(mag: f64, sgn: f64) f64 {
    const mb: u64 = @bitCast(mag);
    const sb: u64 = @bitCast(sgn);
    return @bitCast((mb & 0x7FFF_FFFF_FFFF_FFFF) | (sb & 0x8000_0000_0000_0000));
}
inline fn fma(a: f64, b: f64, c: f64) f64 {
    return ff.fmaRaw64(a, b, c);
}
inline fn sqrtF(x: f64) f64 {
    // Route through the one ffast surface (locked hardware sqrt / oracle).
    return @bitCast(ff.f64_sqrt(@bitCast(x)));
}

pub inline fn nanDD() DD {
    return DD{ .hi = NAN_F64, .lo = 0.0 };
}
pub inline fn isNanDD(a: DD) bool {
    return isNan(a.hi) or isNan(a.lo);
}

// ---------------------------------------------------------------------------
// Error-free transforms
// ---------------------------------------------------------------------------

/// Exact sum of two binary64 numbers: s + e == a + b exactly (no overflow).
pub inline fn twoSum(a: f64, b: f64) DD {
    const s = a + b;
    const bb = s - a;
    const e = (a - (s - bb)) + (b - bb);
    return DD{ .hi = s, .lo = e };
}

/// Exact sum when |a| >= |b| (or a == 0). Same result as twoSum on its
/// domain, with one fewer operation.
pub inline fn quickTwoSum(a: f64, b: f64) DD {
    const s = a + b;
    const e = b - (s - a);
    return DD{ .hi = s, .lo = e };
}

pub inline fn twoDiff(a: f64, b: f64) DD {
    const s = a - b;
    const bb = s - a;
    const e = (a - (s - bb)) - (b + bb);
    return DD{ .hi = s, .lo = e };
}

pub inline fn quickTwoDiff(a: f64, b: f64) DD {
    const s = a - b;
    const e = (a - s) - b;
    return DD{ .hi = s, .lo = e };
}

/// Exact product a*b = hi + lo using one explicit FMA.
pub inline fn twoProd(a: f64, b: f64) DD {
    const p = a * b;
    const e = fma(a, b, -p);
    return DD{ .hi = p, .lo = e };
}

/// Exact negation of an error-free pair: (-a) + (-b) == -(a+b).
pub inline fn negPair(a: DD) DD {
    return DD{ .hi = negF(a.hi), .lo = negF(a.lo) };
}

/// Exact negation (kept as a named EFT form for symmetry with twoSum).
pub inline fn twoSumNeg(a: f64, b: f64) DD {
    const r = twoSum(a, b);
    return negPair(r);
}

// ---------------------------------------------------------------------------
// Canonicalization and non-canonical inputs
// ---------------------------------------------------------------------------

/// Return the canonical pair for any input pair.
/// Rules:
///   - any NaN component -> canonical quiet NaN pair;
///   - any infinite component -> signed infinity pair (+0 lo), or canonical
///     NaN when two opposite infinities meet;
///   - finite pair -> twoSum(hi, lo), which makes hi the rounded value and
///     lo the exact remainder (this also fixes overlapping inputs).
pub fn canon(a: DD) DD {
    if (isNan(a.hi) or isNan(a.lo)) return nanDD();
    if (isInf(a.hi) or isInf(a.lo)) {
        if (isInf(a.hi) and isInf(a.lo) and (a.hi != a.lo)) return nanDD();
        const inf = if (isInf(a.hi)) a.hi else a.lo;
        return DD{ .hi = inf, .lo = 0.0 };
    }
    if (a.lo == 0.0) {
        if (isZero(a.hi)) return DD{ .hi = a.hi, .lo = 0.0 };
        return DD{ .hi = a.hi, .lo = 0.0 };
    }
    const r = twoSum(a.hi, a.lo);
    if (isNan(r.hi)) return nanDD();
    if (isInf(r.hi)) return DD{ .hi = r.hi, .lo = 0.0 };
    return r;
}

/// Renormalize an approximate (hi, lo) pair to canonical form.
pub inline fn renorm(hi: f64, lo: f64) DD {
    if (isNan(hi) or isNan(lo)) return nanDD();
    const s = hi + lo;
    if (isNan(s)) return nanDD();
    if (isInf(s)) return DD{ .hi = s, .lo = 0.0 };
    const e = lo - (s - hi);
    const r = DD{ .hi = s, .lo = e };
    return canon(r);
}

pub inline fn fromF64(x: f64) DD {
    if (isNan(x)) return nanDD();
    return DD{ .hi = x, .lo = 0.0 };
}

pub inline fn toF64(a: DD) f64 {
    const c = canon(a);
    return c.hi;
}

// ---------------------------------------------------------------------------
// Exact expansion accumulator (Shewchuk grow_expansion) used to round the
// arithmetic results to the canonical double-double pair without losing the
// low bit. All terms are binary64 values from hardware operations or FMA.
// ---------------------------------------------------------------------------

const Exp = struct {
    n: usize = 0,
    v: [32]f64 = [_]f64{0.0} ** 32,
};

fn expAddTerm(e: *Exp, b: f64) void {
    if (b == 0.0) return;
    if (isNan(b) or isInf(b)) return;
    var q = b;
    var i: usize = 0;
    while (i < e.n) : (i += 1) {
        const t = twoSum(e.v[i], q);
        e.v[i] = t.lo;
        q = t.hi;
    }
    if (q != 0.0 and e.n < e.v.len) {
        e.v[e.n] = q;
        e.n += 1;
    }
}

fn expAddPair(e: *Exp, p: DD) void {
    expAddTerm(e, p.hi);
    expAddTerm(e, p.lo);
}

fn expAddNegPair(e: *Exp, p: DD) void {
    expAddTerm(e, negF(p.hi));
    expAddTerm(e, negF(p.lo));
}

/// Fast internal dd add (no canonicalization) used only to estimate the
/// high component of an expansion.
fn fastAdd(a: DD, b: DD) DD {
    const s = twoSum(a.hi, b.hi);
    const t = twoSum(a.lo, b.lo);
    var lo = s.lo + t.hi;
    const s2 = quickTwoSum(s.hi, lo);
    lo = s2.lo + t.lo;
    return DD{ .hi = s2.hi, .lo = lo };
}

/// Round an exact/near-exact expansion to the canonical double-double pair:
/// hi = RN(sum terms), lo = RN(sum terms - hi). The residual expansion is
/// formed exactly from the same terms plus -hi.
fn expRound(e: *const Exp) DD {
    if (e.n == 0) return ZERO;
    var acc = ZERO;
    var i: usize = 0;
    while (i < e.n) : (i += 1) {
        acc = fastAdd(acc, DD{ .hi = e.v[i], .lo = 0.0 });
    }
    var hi = acc.hi;
    if (isNan(hi)) return nanDD();
    if (isInf(hi)) return DD{ .hi = hi, .lo = 0.0 };
    // Rebuild the exact remainder expansion: same terms plus -hi.
    var rem = Exp{};
    i = 0;
    while (i < e.n) : (i += 1) expAddTerm(&rem, e.v[i]);
    expAddTerm(&rem, -hi);
    var acc2 = ZERO;
    i = 0;
    while (i < rem.n) : (i += 1) {
        acc2 = fastAdd(acc2, DD{ .hi = rem.v[i], .lo = 0.0 });
    }
    var lo = acc2.hi;
    if (isNan(lo)) return nanDD();
    if (isInf(lo)) return DD{ .hi = hi, .lo = 0.0 };
    // Canonical boundary fix: hi is RN(exact), lo is RN(exact - hi). If
    // fastAdd's small estimate error put the residual on the wrong side of
    // a half-ulp of hi, renormalize (twoSum is exact).
    const c = twoSum(hi, lo);
    hi = c.hi;
    lo = c.lo;
    // If the residual rounded to exactly half an ulp and hi is odd, the
    // nearest-even tie rule would have selected the neighbour; hi from
    // fastAdd is already the nearest f64, so no further adjustment is needed.
    return DD{ .hi = hi, .lo = lo };
}

fn finiteDD(a: DD) bool {
    return !isNan(a.hi) and !isNan(a.lo) and !isInf(a.hi) and !isInf(a.lo);
}

/// dd_add: exact four-term sum rounded to canonical double-double.
pub fn add(a: DD, b: DD) DD {
    const x = canon(a);
    const y = canon(b);
    if (isNanDD(x) or isNanDD(y)) return nanDD();
    if (isInf(x.hi) or isInf(y.hi)) return canon(DD{ .hi = x.hi + y.hi, .lo = 0.0 });
    if (!finiteDD(x) or !finiteDD(y)) return nanDD();
    var e = Exp{};
    expAddPair(&e, x);
    expAddPair(&e, y);
    const r = expRound(&e);
    // Preserve the sign of an exact zero sum when both inputs are zero:
    // IEEE addition of +0 + -0 is +0, -0 + -0 is -0.
    if (r.hi == 0.0 and r.lo == 0.0) {
        const z = x.hi + y.hi;
        return DD{ .hi = z, .lo = 0.0 };
    }
    return r;
}

pub fn sub(a: DD, b: DD) DD {
    return add(a, negDD(b));
}

/// dd_mul: exact four-product expansion rounded to canonical double-double.
pub fn mul(a: DD, b: DD) DD {
    const x = canon(a);
    const y = canon(b);
    if (isNanDD(x) or isNanDD(y)) return nanDD();
    if (isInf(x.hi) or isInf(y.hi)) {
        const z = x.hi * y.hi;
        return canon(DD{ .hi = z, .lo = 0.0 });
    }
    if ((isZero(x.hi) and isZero(x.lo)) or (isZero(y.hi) and isZero(y.lo))) {
        const z = x.hi * y.hi;
        return DD{ .hi = z, .lo = 0.0 };
    }
    if (!finiteDD(x) or !finiteDD(y)) return nanDD();
    const p00 = twoProd(x.hi, y.hi);
    if (isInf(p00.hi) or isNan(p00.hi) or isNan(p00.lo)) {
        return canon(DD{ .hi = x.hi * y.hi, .lo = 0.0 });
    }
    var e = Exp{};
    expAddPair(&e, p00);
    expAddPair(&e, twoProd(x.hi, y.lo));
    expAddPair(&e, twoProd(x.lo, y.hi));
    expAddPair(&e, twoProd(x.lo, y.lo));
    return expRound(&e);
}

fn mulF64(a: DD, b: f64) DD {
    return mul(a, DD{ .hi = b, .lo = 0.0 });
}

/// Exact residual expansion for x - q*y (both dd): a.hi+a.lo minus the
/// four exact products of q*y.
fn residualMul(x: DD, q: DD, y: DD) DD {
    var e = Exp{};
    expAddPair(&e, x);
    expAddNegPair(&e, twoProd(q.hi, y.hi));
    expAddNegPair(&e, twoProd(q.hi, y.lo));
    expAddNegPair(&e, twoProd(q.lo, y.hi));
    expAddNegPair(&e, twoProd(q.lo, y.lo));
    return expRound(&e);
}

pub fn div(a: DD, b: DD) DD {
    const x = canon(a);
    const y = canon(b);
    if (isNanDD(x) or isNanDD(y)) return nanDD();
    if (isZero(y.hi) and isZero(y.lo)) {
        return canon(DD{ .hi = x.hi / y.hi, .lo = 0.0 });
    }
    if (isZero(x.hi) and isZero(x.lo)) {
        return DD{ .hi = x.hi / y.hi, .lo = 0.0 };
    }
    if (isInf(x.hi) or isInf(y.hi)) return canon(DD{ .hi = x.hi / y.hi, .lo = 0.0 });
    if (!finiteDD(x) or !finiteDD(y)) return nanDD();
    const q1 = x.hi / y.hi;
    // r = x - q1*y; q2 = r.hi/y.hi gives a ~106-bit estimate q.
    var r = residualMul(x, DD{ .hi = q1, .lo = 0.0 }, y);
    var q = canon(DD{ .hi = q1, .lo = r.hi / y.hi });
    // Two residual corrections; each uses the exact product expansion.
    var it: usize = 0;
    while (it < 2) : (it += 1) {
        r = residualMul(x, q, y);
        const corr = DD{ .hi = r.hi / y.hi, .lo = r.lo / y.hi };
        var e = Exp{};
        expAddPair(&e, q);
        expAddPair(&e, corr);
        q = expRound(&e);
    }
    return q;
}

/// Exact residual for x - q*q.
fn residualSquare(x: DD, q: DD) DD {
    var e = Exp{};
    expAddPair(&e, x);
    expAddNegPair(&e, twoProd(q.hi, q.hi));
    expAddNegPair(&e, twoProd(q.hi, q.lo));
    expAddNegPair(&e, twoProd(q.lo, q.hi));
    expAddNegPair(&e, twoProd(q.lo, q.lo));
    return expRound(&e);
}

pub fn sqrt(a: DD) DD {
    const x = canon(a);
    if (isNanDD(x)) return nanDD();
    if (isZero(x.hi) and isZero(x.lo)) {
        return DD{ .hi = sqrtF(x.hi), .lo = 0.0 };
    }
    if (x.hi < 0.0) return nanDD();
    if (isInf(x.hi)) return DD{ .hi = x.hi, .lo = 0.0 };
    if (!finiteDD(x)) return nanDD();
    const s = sqrtF(x.hi);
    if (isZero(s)) return DD{ .hi = s, .lo = 0.0 };
    var r = residualSquare(x, DD{ .hi = s, .lo = 0.0 });
    const denom = DD{ .hi = 2.0 * s, .lo = 0.0 };
    var q = canon(DD{ .hi = s, .lo = r.hi / denom.hi });
    var it: usize = 0;
    while (it < 2) : (it += 1) {
        r = residualSquare(x, q);
        const corr = DD{ .hi = r.hi / denom.hi, .lo = r.lo / denom.hi };
        var e = Exp{};
        expAddPair(&e, q);
        expAddPair(&e, corr);
        q = expRound(&e);
    }
    return q;
}

pub fn negDD(a: DD) DD {
    const c = canon(a);
    if (isNanDD(c)) return nanDD();
    // Keep an exact zero remainder +0.0 so a negative integer has canonical
    // bits (hi=-k, lo=+0); the sign of the value lives in hi.
    return DD{ .hi = negF(c.hi), .lo = if (isZero(c.lo)) c.lo else negF(c.lo) };
}

pub fn absDD(a: DD) DD {
    const c = canon(a);
    if (isNanDD(c)) return nanDD();
    const hb: u64 = @bitCast(c.hi);
    if ((hb >> 63) != 0) return DD{ .hi = negF(c.hi), .lo = negF(c.lo) };
    if (c.hi == 0.0) {
        const lb: u64 = @bitCast(c.lo);
        if ((lb >> 63) != 0) return DD{ .hi = c.hi, .lo = negF(c.lo) };
    }
    return c;
}

/// Ordering: -1 if a < b, 0 if a == b (including +0 == -0), 1 if a > b,
/// 2 if either operand is NaN (unordered).
pub fn cmp(a: DD, b: DD) i32 {
    const x = canon(a);
    const y = canon(b);
    if (isNanDD(x) or isNanDD(y)) return 2;
    if (x.hi < y.hi) return -1;
    if (x.hi > y.hi) return 1;
    if (x.lo < y.lo) return -1;
    if (x.lo > y.lo) return 1;
    return 0;
}

pub fn eq(a: DD, b: DD) bool {
    return cmp(a, b) == 0;
}
pub fn ne(a: DD, b: DD) bool {
    const k = cmp(a, b);
    return k != 0 and k != 2;
}
pub fn lt(a: DD, b: DD) bool {
    return cmp(a, b) == -1;
}
pub fn gt(a: DD, b: DD) bool {
    return cmp(a, b) == 1;
}
pub fn le(a: DD, b: DD) bool {
    const k = cmp(a, b);
    return k == -1 or k == 0;
}
pub fn ge(a: DD, b: DD) bool {
    const k = cmp(a, b);
    return k == 1 or k == 0;
}

/// dd_fma: exact product a*b plus c, rounded ONCE to canonical double-double.
/// All four exact product terms (a.hi*b.hi, a.hi*b.lo, a.lo*b.hi, a.lo*b.lo)
/// and the exact addend terms enter one Shewchuk expansion, then expRound
/// rounds that exact sum once. No double rounding through mul then add.
pub fn fmaDD(a: DD, b: DD, c: DD) DD {
    const x = canon(a);
    const y = canon(b);
    const z = canon(c);
    if (isNanDD(x) or isNanDD(y) or isNanDD(z)) return nanDD();
    if (isInf(x.hi) or isInf(y.hi) or isInf(z.hi)) {
        return canon(DD{ .hi = x.hi * y.hi + z.hi, .lo = 0.0 });
    }
    if ((isZero(x.hi) and isZero(x.lo)) or (isZero(y.hi) and isZero(y.lo))) {
        return add(DD{ .hi = x.hi * y.hi, .lo = 0.0 }, z);
    }
    if (!finiteDD(x) or !finiteDD(y) or !finiteDD(z)) return nanDD();
    const p00 = twoProd(x.hi, y.hi);
    if (isInf(p00.hi) or isNan(p00.hi) or isNan(p00.lo)) {
        return canon(DD{ .hi = x.hi * y.hi + z.hi, .lo = 0.0 });
    }
    var e = Exp{};
    expAddPair(&e, z);
    expAddPair(&e, p00);
    expAddPair(&e, twoProd(x.hi, y.lo));
    expAddPair(&e, twoProd(x.lo, y.hi));
    expAddPair(&e, twoProd(x.lo, y.lo));
    return expRound(&e);
}

// ---------------------------------------------------------------------------
// Conversions
// ---------------------------------------------------------------------------

pub fn fromI64(v: i64) DD {
    if (v == 0) return ZERO;
    const neg = v < 0;
    // Avoid i64 overflow on minInt: take magnitude in u64.
    const mag: u64 = if (neg) @as(u64, @intCast(-(v + 1))) + 1 else @as(u64, @intCast(v));
    const hi32: u64 = mag >> 32;
    const lo32: u64 = mag & 0xFFFF_FFFF;
    // Both halves convert exactly to f64 (<= 32 bits).
    const hf: f64 = @floatFromInt(hi32);
    const lf: f64 = @floatFromInt(lo32);
    const p = twoProd(hf, 4294967296.0);
    const r = add(p, DD{ .hi = lf, .lo = 0.0 });
    return if (neg) negDD(r) else r;
}

/// Truncate toward zero; NaN -> 0; saturate to i64 min/max.
pub fn toI64(a: DD) i64 {
    const x = canon(a);
    if (isNanDD(x)) return 0;
    const lim: f64 = 9223372036854775808.0; // 2^63
    if (x.hi >= lim) return 9223372036854775807;
    if (x.hi < -lim) return -9223372036854775807 - 1;
    if (x.hi == -lim) return -9223372036854775807 - 1;
    if (x.lo == 0.0) return @intFromFloat(x.hi);
    const t = @trunc(x.hi);
    const frac = (x.hi - t) + x.lo;
    var v: f64 = t + @trunc(frac);
    if (v >= lim) return 9223372036854775807;
    if (v <= -lim) return -9223372036854775807 - 1;
    if (isNan(v)) v = 0.0;
    return @intFromFloat(v);
}

/// F6c: exact Q32.32 raw -> dd (value = raw / 2^32).
/// The signed raw i64 is split into exact 32-bit halves; both convert to f64
/// without rounding and the twoSum pair stores the exact value. No f32 and no
/// i64->f64 value conversion (dd.fromI64) is involved.
pub fn fromQ32(raw: i64) DD {
    if (raw == 0) return ZERO;
    const neg = raw < 0;
    const mag: u64 = if (neg) @as(u64, @intCast(-(raw + 1))) + 1 else @as(u64, @intCast(raw));
    const hi32: u64 = mag >> 32;
    const lo32: u64 = mag & 0xFFFF_FFFF;
    const hf: f64 = @floatFromInt(hi32);
    const lf: f64 = @as(f64, @floatFromInt(lo32)) * (1.0 / 4294967296.0);
    const r = twoSum(hf, lf); // exact sum: hf (<=31 bits) + lf (32 bits scaled)
    return if (neg) negDD(r) else canon(r);
}

/// F6c: dd -> Q32.32 raw, truncated toward zero in ONE step from the hi+lo
/// pair (never hi rounded twice, never through f32/i64 value conversions).
/// Returns null for NaN/Inf and for values outside the conservative input
/// range [-2^31, 2^31); -2^31 itself maps to raw i64 min.
pub fn toQ32(a: DD) ?i64 {
    const x = canon(a);
    if (isNanDD(x) or isInf(x.hi) or isInf(x.lo)) return null;
    const lim: f64 = 2147483648.0; // 2^31
    if (x.hi < -lim) return null;
    if (x.hi == -lim and x.lo < 0.0) return null;
    if (x.hi > lim) return null;
    if (x.hi == lim and x.lo >= 0.0) return null;
    if (x.hi == -lim and x.lo == 0.0) return -9223372036854775807 - 1;
    if (x.hi == lim) {
        // 0 > x.lo here: value is just below 2^31. The scaled hi is 2^63,
        // which does not fit i64; floor(2^63 + ls) = i64max + 1 + floor(ls).
        const ls = x.lo * 4294967296.0;
        const fl: i64 = @intFromFloat(@floor(ls));
        return 9223372036854775807 + (1 + fl);
    }
    // Scale both components by 2^32 exactly (power-of-two multiply; the
    // range check above keeps every magnitude below 2^63).
    const hs = x.hi * 4294967296.0;
    const ls = x.lo * 4294967296.0;
    // Split each scaled component into an integer part toward zero and an
    // exact fractional part, combine integer parts in i64, then apply the
    // exact floor/ceil of the fractional sum (one rounding step from hi+lo).
    const htr = @trunc(hs);
    const ltr = @trunc(ls);
    const hi_int: i64 = @intFromFloat(htr);
    const lo_int: i64 = @intFromFloat(ltr);
    const fs = twoSum(hs - htr, ls - ltr);
    const neg = (x.hi < 0.0) or (x.hi == 0.0 and x.lo < 0.0);
    var adjust: i64 = 0;
    if (neg) {
        var cl = @ceil(fs.hi);
        if (fs.hi == cl and fs.lo > 0.0) cl += 1.0;
        adjust = @intFromFloat(cl);
    } else {
        var fl = @floor(fs.hi);
        if (fs.hi == fl and fs.lo < 0.0) fl -= 1.0;
        adjust = @intFromFloat(fl);
    }
    return hi_int + lo_int + adjust;
}

pub fn fromF32(bits: u32) DD {
    const f: f32 = @bitCast(bits);
    if (f != f) return nanDD();
    return fromF64(@floatCast(f));
}

pub fn toF32(a: DD) u32 {
    const x = canon(a);
    if (isNanDD(x)) return ff.NAN_CANON;
    const f64v = x.hi;
    const narrowed: f32 = @floatCast(f64v);
    // Break a binary64->binary32 double-rounding tie when lo carries the
    // exact remainder: if f64v is exactly halfway between two f32 values,
    // the sign of lo selects the direction (ties-to-even when lo == 0).
    const f64b: u64 = @bitCast(f64v);
    const f32b: u32 = @bitCast(narrowed);
    if (x.lo != 0.0 and !isInf(f64v) and (f32b & 0x7F80_0000) != 0x7F80_0000) {
        // Reconstruct the f32 value and compare the exact dd against the
        // adjacent f32 midpoint.
        const f32v: f64 = @floatCast(narrowed);
        if (f32v != f64v and f64v != 0.0) {
            const next_bits: u32 = if ((f64b >> 63) == 0) f32b + 1 else f32b - 1;
            const next_v: f64 = @floatCast(@as(f32, @bitCast(next_bits)));
            const mid = (f32v + next_v) * 0.5;
            if (f64v == mid) {
                // f64v is the midpoint; lo sign chooses the nearer side.
                const want_bits: u32 = if (x.lo > 0.0) next_bits else f32b;
                return want_bits;
            }
        }
    }
    return f32b;
}

// ---------------------------------------------------------------------------
// Decimal string conversion (31 significant digits; round-trip stable)
// ---------------------------------------------------------------------------

fn pow10DD(e: i32) DD {
    // Exact f64 powers 10^k for k <= 22, composed by dd multiplication.
    const p10 = [_]f64{
        1.0, 1.0e1, 1.0e2, 1.0e3, 1.0e4, 1.0e5, 1.0e6, 1.0e7,
        1.0e8, 1.0e9, 1.0e10, 1.0e11, 1.0e12, 1.0e13, 1.0e14,
        1.0e15, 1.0e16, 1.0e17, 1.0e18, 1.0e19, 1.0e20, 1.0e21, 1.0e22,
    };
    var k = e;
    var r = fromF64(1.0);
    var neg = false;
    if (k < 0) {
        neg = true;
        k = -k;
    }
    while (k > 22) : (k -= 22) {
        r = mul(r, DD{ .hi = p10[22], .lo = 0.0 });
    }
    r = mul(r, DD{ .hi = p10[@intCast(k)], .lo = 0.0 });
    if (neg) return div(fromF64(1.0), r);
    return r;
}

/// Parse a decimal string ("-1.2345e-6") into the nearest double-double we
/// can construct with dd arithmetic. Returns canonical dd; malformed text
/// returns NaN.
pub fn fromString(s: []const u8) DD {
    var i: usize = 0;
    while (i < s.len and (s[i] == ' ' or s[i] == '\t' or s[i] == '\n' or s[i] == '\r')) : (i += 1) {}
    var neg = false;
    if (i < s.len and (s[i] == '+' or s[i] == '-')) {
        neg = s[i] == '-';
        i += 1;
    }
    // Special values (case-insensitive).
    if (i < s.len) {
        const rest = s[i..];
        if (rest.len >= 3 and (rest[0] == 'n' or rest[0] == 'N') and (rest[1] == 'a' or rest[1] == 'A') and (rest[2] == 'n' or rest[2] == 'N')) return nanDD();
        if (rest.len >= 3 and (rest[0] == 'i' or rest[0] == 'I') and (rest[1] == 'n' or rest[1] == 'N') and (rest[2] == 'f' or rest[2] == 'F')) {
            return DD{ .hi = if (neg) -INF_F64 else INF_F64, .lo = 0.0 };
        }
    }
    var digits: [512]u8 = undefined;
    var nd: usize = 0;
    var seen_dot = false;
    var frac_digits: i32 = 0;
    var any = false;
    while (i < s.len) : (i += 1) {
        const ch = s[i];
        if (ch >= '0' and ch <= '9') {
            any = true;
            if (nd < digits.len) {
                digits[nd] = ch;
                nd += 1;
            }
            if (seen_dot) frac_digits += 1;
        } else if (ch == '.' and !seen_dot) {
            seen_dot = true;
        } else if (ch == 'e' or ch == 'E') {
            i += 1;
            break;
        } else {
            break;
        }
    }
    if (!any) return nanDD();
    var exp10: i32 = -frac_digits;
    if (i < s.len and (s[i] == '+' or s[i] == '-' or (s[i] >= '0' and s[i] <= '9'))) {
        var eneg = false;
        if (s[i] == '+' or s[i] == '-') {
            eneg = s[i] == '-';
            i += 1;
        }
        var ev: i32 = 0;
        var eany = false;
        while (i < s.len and s[i] >= '0' and s[i] <= '9') : (i += 1) {
            eany = true;
            if (ev < 100000) ev = ev * 10 + @as(i32, s[i] - '0');
        }
        if (!eany) return nanDD();
        exp10 += if (eneg) -ev else ev;
    }
    // Skip leading zeros.
    var start: usize = 0;
    while (start < nd and digits[start] == '0') : (start += 1) {}
    if (start == nd) return DD{ .hi = if (neg) -0.0 else 0.0, .lo = 0.0 };
    // Keep up to 34 significant digits; the rest only matters for rounding.
    var sig = digits[start..nd];
    if (sig.len > 34) sig = sig[0..34];
    var ten_pow: i32 = exp10 + @as(i32, @intCast(nd - start));
    // Build the 34-digit integer in base 1e9 chunks (exact f64 chunks).
    var m = ZERO;
    var pos: usize = 0;
    while (pos < sig.len) {
        const take = @min(@as(usize, 9), sig.len - pos);
        var chunk: u64 = 0;
        var k: usize = 0;
        while (k < take) : (k += 1) chunk = chunk * 10 + @as(u64, sig[pos + k] - '0');
        const mul10: u64 = switch (take) {
            1 => 10,
            2 => 100,
            3 => 1000,
            4 => 10000,
            5 => 100000,
            6 => 1000000,
            7 => 10000000,
            8 => 100000000,
            else => 1000000000,
        };
        if (pos == 0) {
            m = fromF64(@floatFromInt(chunk));
        } else {
            m = add(mulF64(m, @floatFromInt(mul10)), fromF64(@floatFromInt(chunk)));
        }
        pos += take;
    }
    ten_pow -= @as(i32, @intCast(sig.len));
    // Scale in chunks that stay inside the binary64 exponent range: dividing
    // m early avoids materialising an overflowing 10^327 denominator for
    // tiny decimal exponents (1e-296 etc).
    var r = m;
    const p22 = DD{ .hi = 1.0e22, .lo = 0.0 };
    if (ten_pow > 0) {
        var k = ten_pow;
        while (k > 22) : (k -= 22) r = mul(r, p22);
        r = mul(r, pow10DD(k));
    } else if (ten_pow < 0) {
        var k = -ten_pow;
        while (k > 22) : (k -= 22) r = div(r, p22);
        r = div(r, pow10DD(k));
    }
    if (neg) r = negDD(r);
    return canon(r);
}

const TD = struct { a: f64, b: f64, c: f64 };

fn roundTD(e: *const Exp) TD {
    const q = expRound(e);
    var rem = Exp{};
    var i: usize = 0;
    while (i < e.n) : (i += 1) expAddTerm(&rem, e.v[i]);
    expAddTerm(&rem, -q.hi);
    if (q.lo != 0.0) expAddTerm(&rem, -q.lo);
    const r = expRound(&rem);
    return TD{ .a = q.hi, .b = q.lo, .c = r.hi };
}

fn tdTerms(e: *Exp, t: TD) void {
    expAddTerm(e, t.a);
    expAddTerm(e, t.b);
    expAddTerm(e, t.c);
}

fn tdMul10(t: TD) TD {
    var e = Exp{};
    expAddPair(&e, twoProd(t.a, 10.0));
    expAddPair(&e, twoProd(t.b, 10.0));
    expAddPair(&e, twoProd(t.c, 10.0));
    return roundTD(&e);
}

fn tdSubInt(t: TD, k: f64) TD {
    var e = Exp{};
    tdTerms(&e, t);
    expAddTerm(&e, -k);
    return roundTD(&e);
}

fn tdGe(t: TD, k: f64) bool {
    var e = Exp{};
    tdTerms(&e, t);
    expAddTerm(&e, -k);
    var acc = ZERO;
    var i: usize = 0;
    while (i < e.n) : (i += 1) acc = fastAdd(acc, DD{ .hi = e.v[i], .lo = 0.0 });
    if (acc.hi > 0.0) return true;
    if (acc.hi < 0.0) return false;
    return acc.lo >= 0.0;
}

/// Format a dd to a caller buffer as 31 significant decimal digits in
/// scientific form (1 before the point, 30 after, e±NNN). Returns a slice
/// into `buf`; returns "NaN" or "Inf" for non-finite values. Exactly 31
/// digits are emitted because 106 bits carry about 31.9 decimal digits.
pub fn toString(a: DD, buf: []u8) []const u8 {
    const x = canon(a);
    if (isNanDD(x)) return copyOut(buf, "NaN");
    if (isInf(x.hi)) return copyOut(buf, if (x.hi < 0.0) "-Inf" else "Inf");
    const hb: u64 = @bitCast(x.hi);
    const neg = (hb >> 63) != 0;
    if (isZero(x.hi) and isZero(x.lo)) return copyOut(buf, if (neg) "-0.000000000000000000000000000000e+000" else "0.000000000000000000000000000000e+000");
    const ax = absDD(x);
    // Pick the decimal exponent from the high component, then scale once
    // with the high-precision dd power/multiply/divide.
    var approx = absF(x.hi);
    if (approx == 0.0) approx = absF(x.lo);
    var e: i32 = 0;
    while (approx >= 10.0) : (e += 1) approx *= 0.1;
    while (approx < 1.0) : (e -= 1) approx *= 10.0;
    var v: DD = undefined;
    if (e < 0) {
        v = mul(ax, pow10DD(-e));
    } else if (e > 0) {
        v = div(ax, pow10DD(e));
    } else v = ax;
    // Correct a boundary rounding from the exponent estimate.
    if (cmp(v, fromF64(10.0)) >= 0) {
        v = div(v, fromF64(10.0));
        e += 1;
    } else if (cmp(v, fromF64(1.0)) < 0) {
        v = mul(v, fromF64(10.0));
        e -= 1;
    }
    var t = TD{ .a = v.hi, .b = v.lo, .c = 0.0 };
    var d: [32]u8 = undefined;
    var i: usize = 0;
    while (i < 31) : (i += 1) {
        var dig: u8 = 0;
        while (dig < 9 and tdGe(t, @floatFromInt(dig + 1))) : (dig += 1) {}
        d[i] = @intCast('0' + dig);
        t = tdMul10(tdSubInt(t, @floatFromInt(dig)));
    }
    // Round the 31-digit result using the remainder after the last digit.
    if (tdGe(t, 5.0)) {
        var j: usize = 31;
        var carry: u8 = 1;
        while (j > 0 and carry == 1) {
            j -= 1;
            if (d[j] == '9') {
                d[j] = '0';
            } else {
                d[j] += 1;
                carry = 0;
            }
        }
        if (carry == 1) {
            // 9.999... rounded to 10.000...: shift the digits right.
            var k: usize = 31;
            while (k > 1) : (k -= 1) d[k] = d[k - 1];
            d[0] = '1';
            e += 1;
        }
    }
    var o: usize = 0;
    if (neg) {
        if (o < buf.len) buf[o] = '-';
        o += 1;
    }
    if (o + 31 + 5 > buf.len) return copyOut(buf, "NaN");
    buf[o] = d[0];
    o += 1;
    buf[o] = '.';
    o += 1;
    var j: usize = 1;
    while (j < 31) : (j += 1) {
        buf[o] = d[j];
        o += 1;
    }
    buf[o] = 'e';
    o += 1;
    const eneg = e < 0;
    const eu: u32 = @intCast(if (eneg) -e else e);
    buf[o] = if (eneg) '-' else '+';
    o += 1;
    if (eu >= 100) {
        buf[o] = @intCast('0' + @as(u8, @intCast(eu / 100)));
        o += 1;
    }
    buf[o] = @intCast('0' + @as(u8, @intCast((eu / 10) % 10)));
    o += 1;
    buf[o] = @intCast('0' + @as(u8, @intCast(eu % 10)));
    o += 1;
    return buf[0..o];
}

fn copyOut(buf: []u8, s: []const u8) []const u8 {
    const n = @min(buf.len, s.len);
    var i: usize = 0;
    while (i < n) : (i += 1) buf[i] = s[i];
    return buf[0..n];
}

/// Print a dd on native hosts (stdout/stderr diagnostic only). Wasm has no
/// stdout: this is a no-op there so no formatting code enters the runtimes.
pub fn print(a: DD) void {
    if (comptime builtin.cpu.arch.isWasm()) return;
    var buf: [64]u8 = undefined;
    const s = toString(a, &buf);
    // Keep the core library free of host libm; std.debug.print is the one
    // explicit diagnostic sink used by the runner/VM bridge.
    @import("std").debug.print("dd {s}\n", .{s});
}
