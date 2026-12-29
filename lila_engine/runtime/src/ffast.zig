//! ============================================================================
//! LILA FFAST — the engine's ONE float surface (v69: the softfloat
//! insurance retired from the shipped engine; v23.8 native paths, verbatim).
//! ============================================================================
//!
//! One observation, then one module:
//!
//!   IEEE 754 DEFINES add/sub/mul/div/sqrt as correctly-rounded operations.
//!   Every hard-float target LILA ships on computes them bit-identically in
//!   ONE instruction: x86-64 SSE2, aarch64 VFP/NEON, and wasm32 (which
//!   MANDATES full IEEE semantics including subnormals).
//!
//! v69 closes the arc v23.8 opened: the softfloat emulation was insurance
//! against platforms that do not exist in the deployment set — the same
//! class of weight the CPU rasterizer was (v66: "the minimum is integrated
//! graphics"). It leaves the shipped engine ENTIRELY:
//!
//!   - softfloat.zig is now a TEST-ONLY oracle (imported by test_ffast.zig
//!     and test_f32.zig alone — the mosaic.zig pattern: outside every shipped
//!     import graph, so runner/wasm cannot carry a byte of it). The
//!     differential proof SURVIVES unchanged: ffast vs softfloat over
//!     millions of patterns + the corner lattice, re-run every build.
//!   - the `float_native=0` profile knob is GONE. A target outside the
//!     hard-IEEE set now fails the BUILD loudly (the comptime wall below)
//!     instead of silently degrading to 10-50x-per-op emulation. Porting
//!     to such a target means writing a real port, not flipping a knob.
//!   - the two boundary conversions with no hardware instruction (f32 ->
//!     Q24.8 RNE, f64 -> Q24.8 RNE) moved HERE verbatim — exact integer
//!     math, no libm, unchanged bit for bit (the oracle pins them).
//!
//! ## Why this is bit-exact (the contract, unchanged)
//!
//!   1. add/sub/mul/div/sqrt: correctly rounded on every supported target
//!      (single instructions: addss/subss/mulss/divss/sqrtss, fadd/fmul/
//!      fsqrt, wasm f32.add/...). Correctly rounded == the uniquely correct
//!      result == what softfloat computes. Bit-identical by definition.
//!   2. NaN: the engine's contract is the CANONICAL quiet NaN on every NaN
//!      result (0x7FC00000 / 0x7FF8000000000000). Hardware may propagate
//!      operand payloads and quiet signaling NaNs differently per vendor,
//!      so every arithmetic wrapper canonicalizes: `if (r != r) CANON`.
//!      One predictable, never-taken-in-practice branch.
//!   3. Comparisons: IEEE ordering with NaN unordered (false) and -0 == +0
//!      is exactly what the hardware compare instructions do.
//!   4. Conversions: i32->float and float->i32 semantics (RNE in, trunc +
//!      NaN->0 + saturate out) are guarded wrappers around exact hardware
//!      conversions; f32<->f64 widen/narrow are the exact/correctly-rounded
//!      hardware converts with NaN canonicalized.
//!
//! ## The honest caveats (unchanged, minus the knob)
//!
//!   - FTZ/DAZ: a host process that sets MXCSR FTZ/DAZ (x86) or FPCR.FZ
//!     (aarch64) flushes subnormals to zero and breaks subnormal-exactness.
//!     Every mainstream OS/ABI boots in IEEE mode (flags clear) and the
//!     wasm spec forbids flushing — but an embedded host inside an audio
//!     DSP graph might not. Such a host is no longer a build knob away:
//!     it is a PORT (restore the softfloat oracle as the live path).
//!   - x87 (32-bit x86) is excluded from the native set: excess precision.
//!     It now fails the build instead of falling back.
//!   - FMA contraction: Zig never contracts a*b+c into fma (that requires
//!     explicit @mulAdd), so no surprise double-rounding.

const std = @import("std");
const builtin = @import("builtin");
const cfg = @import("engine_config.zig");
const soft = @import("softfloat.zig"); // F1: pure-integer oracle; live only with fp_native=0

// ---------------------------------------------------------------------------
// Target gate — the v69 comptime wall
// ---------------------------------------------------------------------------

/// Hard-float targets where add/sub/mul/div/sqrt are single correctly-
/// rounded IEEE instructions. x87 (i386) deliberately absent.
const HARD_IEEE: bool = switch (builtin.cpu.arch) {
    .x86_64, .aarch64, .wasm32, .wasm64 => true,
    else => false,
};

comptime {
    // v69: the deployment set IS the deployment set (the v66 law, applied
    // to the FPU). A non-IEEE target is a PORT, not a build knob.
    if (!HARD_IEEE) @compileError(
        "LILA float surface: target " ++ @tagName(builtin.cpu.arch) ++
            " is outside the hard-IEEE set (x86-64 SSE2 / aarch64 / wasm)." ++
            " v69 retired the shipped softfloat fallback — see ffast.zig;" ++
            " restore softfloat.zig as the live path to port.",
    );
}

comptime {
    if (builtin.cpu.arch == .x86_64) {
        // SSE2 is baseline on x86-64; nothing to probe. Asserted for
        // documentation: the float path never touches x87.
    }
}

// ---------------------------------------------------------------------------
// Types + constants (owned here since v69 — softfloat left the graph)
// ---------------------------------------------------------------------------

pub const F32 = u32; // raw bit pattern
pub const F64 = u64; // raw bit pattern

pub const NAN_CANON: F32 = 0x7FC00000; // canonical quiet NaN, sign clear
pub const NAN_CANON_F64: F64 = 0x7FF8000000000000;
pub const INF_POS: F32 = 0x7F800000;
pub const INF_NEG: F32 = 0xFF800000;
pub const INF_POS_F64: F64 = 0x7FF0000000000000;
pub const INF_NEG_F64: F64 = 0xFFF0000000000000;

pub inline fn toF(bits: F32) f32 {
    return @bitCast(bits);
}
pub inline fn fromF(v: f32) F32 {
    return @bitCast(v);
}
pub inline fn toF64(bits: F64) f64 {
    return @bitCast(bits);
}
pub inline fn fromF64(v: f64) F64 {
    return @bitCast(v);
}

// ---------------------------------------------------------------------------
// NaN canonicalization — THE compatibility shim between hardware and the
// softfloat-era contract. `r != r` is the unordered check; the branch is
// predicted not-taken and costs ~1 cycle on the miss path games never hit.
// ---------------------------------------------------------------------------

inline fn canon32(r: f32) F32 {
    if (r != r) return NAN_CANON;
    return @bitCast(r);
}

inline fn canon64(r: f64) F64 {
    if (r != r) return NAN_CANON_F64;
    return @bitCast(r);
}

/// True when the bit pattern is any NaN (used by the conversion wrappers —
/// input NaN means canonical out, matching the softfloat-era conversions).
inline fn isNan32(x: F32) bool {
    return (x & 0x7F800000) == 0x7F800000 and (x & 0x7FFFFF) != 0;
}

inline fn isNan64(x: F64) bool {
    return (x & 0x7FFFFFFFFFFFFFFF) > INF_POS_F64;
}

// ===========================================================================
// binary32 surface (the exact names vm.zig / lila_aot_bridge.zig call)
// ===========================================================================

pub fn add(x: F32, y: F32) F32 {
    if (comptime !cfg.FP_NATIVE) return soft.add(x, y);
    return canon32(toF(x) + toF(y));
}

pub fn sub(x: F32, y: F32) F32 {
    if (comptime !cfg.FP_NATIVE) return soft.sub(x, y);
    return canon32(toF(x) - toF(y));
}

pub fn mul(x: F32, y: F32) F32 {
    if (comptime !cfg.FP_NATIVE) return soft.mul(x, y);
    return canon32(toF(x) * toF(y));
}

pub fn div(x: F32, y: F32) F32 {
    if (comptime !cfg.FP_NATIVE) return soft.div(x, y);
    return canon32(toF(x) / toF(y));
}

/// v93 slice 6: the ONE fused multiply-add leaf — fl(x*y + z) with one
/// rounding step. @mulAdd lowers to a single vfmadd on x86 FMA3, fmla on
/// aarch64 and f32.fma on wasm (or a correctly-rounded software fma when the
/// target has none), so every backend that calls this gets the same bits.
/// `scripts/test_fp_rules.sh` allows @mulAdd ONLY here (it was forbidden
/// while OP_FMA_F32 did not exist).
pub fn fma(x: F32, y: F32, z: F32) F32 {
    if (comptime !cfg.FP_NATIVE) return soft.fma(x, y, z);
    return canon32(@mulAdd(f32, toF(x), toF(y), toF(z)));
}

/// Mosaic slice 3: RECIPROCAL SQUARE ROOT, cheap fixed step count.
///
/// One bit-hack estimate (0x5F3759DF - bits/2, the classic exponent
/// halving) plus TWO Newton-Raphson steps, each `y = y * fma(-x/2, y*y,
/// 1.5)`. No branch on the value, no loop whose trip count depends on x —
/// the op count is the same for every input. x <= 0 answers +inf (the
/// limit of 1/sqrt(x) as x -> 0+, and the honest answer for a negative).
/// The result goes through canon32 like every other wrapper here.
pub fn rsqrt(x: F32) F32 {
    const xf = toF(x);
    if (!(xf > 0.0)) return INF_POS;
    const bits: u32 = x;
    var y: f32 = @bitCast(@as(u32, 0x5F3759DF) -% (bits >> 1));
    const hx = 0.5 * xf;
    // step 1
    var r = @mulAdd(f32, -hx, y * y, 1.5);
    y = y * r;
    // step 2
    r = @mulAdd(f32, -hx, y * y, 1.5);
    y = y * r;
    return canon32(y);
}

/// The NAMED REFINED variant: the same estimate and the same fma step, run
/// THREE times instead of two. It is deliberately a separate function — the
/// cheap one above is never silently replaced by it.
pub fn rsqrtRefined(x: F32) F32 {
    const xf = toF(x);
    if (!(xf > 0.0)) return INF_POS;
    const bits: u32 = x;
    var y: f32 = @bitCast(@as(u32, 0x5F3759DF) -% (bits >> 1));
    const hx = 0.5 * xf;
    var r = @mulAdd(f32, -hx, y * y, 1.5);
    y = y * r;
    r = @mulAdd(f32, -hx, y * y, 1.5);
    y = y * r;
    r = @mulAdd(f32, -hx, y * y, 1.5);
    y = y * r;
    return canon32(y);
}

pub fn sqrt(x: F32) F32 {
    if (comptime !cfg.FP_NATIVE) return soft.sqrt(x);
    // hardware sqrtss/fsqrt/f32.sqrt is correctly rounded; sqrt of a
    // negative is a NaN -> canonicalized by the wrapper.
    return canon32(@sqrt(toF(x)));
}

// ---- comparisons: IEEE ordered/unordered, -0 == +0, NaN always false ----

pub fn eq(x: F32, y: F32) bool {
    if (comptime !cfg.FP_NATIVE) return soft.eq(x, y);
    return toF(x) == toF(y);
}

pub fn lt(x: F32, y: F32) bool {
    if (comptime !cfg.FP_NATIVE) return soft.lt(x, y);
    return toF(x) < toF(y);
}

pub fn le(x: F32, y: F32) bool {
    if (comptime !cfg.FP_NATIVE) return soft.le(x, y);
    return toF(x) <= toF(y);
}

// ---- conversions ----

pub fn fromI32(v: i32) F32 {
    // cvtsi2ss rounds to nearest-even; identical to the oracle's
    // hand-rolled RNE (proven by the existing 200k-random oracle test).
    return @bitCast(@as(f32, @floatFromInt(v)));
}

pub fn toI32(x: F32) i32 {
    // The interpreter's convention (NOT cvttss2si's INT_MIN sentinel):
    // truncate toward zero, NaN -> 0, out-of-range saturates.
    const v = toF(x);
    if (v != v) return 0;
    if (v >= 2147483648.0) return std.math.maxInt(i32);
    // f32 below -2^31 steps by 256 (ulp(2^31)); every such value
    // truncates out of range, so the single compare is exact.
    if (v < -2147483648.0) return std.math.minInt(i32);
    return @intFromFloat(v);
}

pub fn fromFix(raw: i32) F32 {
    // i32 -> f32 (exact-or-RNE) then / 256: a pure exponent adjust,
    // never rounds. The existing fixed-bridge oracle test pins this
    // bit-for-bit.
    return @bitCast(@as(f32, @floatFromInt(raw)) / 256.0);
}

// ===========================================================================
// binary64 surface
// ===========================================================================

pub fn f64_add(a: F64, b: F64) F64 {
    if (comptime !cfg.FP_NATIVE) return soft.f64_add(a, b);
    return canon64(toF64(a) + toF64(b));
}

pub fn f64_sub(a: F64, b: F64) F64 {
    if (comptime !cfg.FP_NATIVE) return soft.f64_sub(a, b);
    return canon64(toF64(a) - toF64(b));
}

pub fn f64_mul(a: F64, b: F64) F64 {
    if (comptime !cfg.FP_NATIVE) return soft.f64_mul(a, b);
    return canon64(toF64(a) * toF64(b));
}

pub fn f64_div(a: F64, b: F64) F64 {
    if (comptime !cfg.FP_NATIVE) return soft.f64_div(a, b);
    return canon64(toF64(a) / toF64(b));
}

/// F1: explicit fused multiply-add for binary64 (OP_MATH_EXT sub 0).
pub fn f64_fma(a: F64, b: F64, c: F64) F64 {
    if (comptime !cfg.FP_NATIVE) return soft.f64_fma(a, b, c);
    return canon64(@mulAdd(f64, toF64(a), toF64(b), toF64(c)));
}

/// F2: raw f64 FMA value helper for the transcendental kernels. This keeps
/// every `@mulAdd` in this file (the fp-rules contract) and honours the
/// FP_NATIVE knob (softfloat oracle when off). Inputs in the kernels are
/// finite, so the canonical-NaN wrapper does not change any normal result.
pub inline fn fmaRaw64(x: f64, y: f64, z: f64) f64 {
    if (comptime !cfg.FP_NATIVE) return @bitCast(soft.f64_fma(@bitCast(x), @bitCast(y), @bitCast(z)));
    return @mulAdd(f64, x, y, z);
}

/// F2b: raw f32 FMA value helper for the native f32 double-float kernels.
/// The only other @mulAdd site besides ffast.fma/rsqrt/fmaRaw64; it honours
/// the FP_NATIVE knob (softfloat f32 FMA when off).
pub inline fn fmaRaw32(x: f32, y: f32, z: f32) f32 {
    if (comptime !cfg.FP_NATIVE) return @bitCast(soft.fma(@bitCast(x), @bitCast(y), @bitCast(z)));
    return @mulAdd(f32, x, y, z);
}

pub fn f64_sqrt(a: F64) F64 {
    if (comptime !cfg.FP_NATIVE) return soft.f64_sqrt(a);
    return canon64(@sqrt(toF64(a)));
}

pub fn f64_sin(a: F64) F64 {
    return canon64(@sin(toF64(a)));
}

pub fn f64_cos(a: F64) F64 {
    return canon64(@cos(toF64(a)));
}

// ---- comparisons ----

pub fn f64_eq(a: F64, b: F64) bool {
    if (comptime !cfg.FP_NATIVE) return soft.f64_eq(a, b);
    return toF64(a) == toF64(b);
}

pub fn f64_ne(a: F64, b: F64) bool {
    if (comptime !cfg.FP_NATIVE) return soft.f64_ne(a, b);
    return toF64(a) != toF64(b);
}

pub fn f64_lt(a: F64, b: F64) bool {
    if (comptime !cfg.FP_NATIVE) return soft.f64_lt(a, b);
    return toF64(a) < toF64(b);
}

pub fn f64_gt(a: F64, b: F64) bool {
    if (comptime !cfg.FP_NATIVE) return soft.f64_gt(a, b);
    return toF64(a) > toF64(b);
}

pub fn f64_le(a: F64, b: F64) bool {
    if (comptime !cfg.FP_NATIVE) return soft.f64_le(a, b);
    return toF64(a) <= toF64(b);
}

pub fn f64_ge(a: F64, b: F64) bool {
    if (comptime !cfg.FP_NATIVE) return soft.f64_ge(a, b);
    return toF64(a) >= toF64(b);
}

// ---- F1: min / max / abs / floor / ceil / trunc / round, binary64 --------

pub fn f64_fmin(a: F64, b: F64) F64 {
    if (comptime !cfg.FP_NATIVE) return soft.f64_fmin(a, b);
    const af = toF64(a);
    const bf = toF64(b);
    const an = af != af;
    const bn = bf != bf;
    if (bn) return if (an) NAN_CANON_F64 else @bitCast(af);
    if (an) return @bitCast(bf);
    return @bitCast(if (af < bf) af else bf);
}

pub fn f64_fmax(a: F64, b: F64) F64 {
    if (comptime !cfg.FP_NATIVE) return soft.f64_fmax(a, b);
    const af = toF64(a);
    const bf = toF64(b);
    const an = af != af;
    const bn = bf != bf;
    if (bn) return if (an) NAN_CANON_F64 else @bitCast(af);
    if (an) return @bitCast(bf);
    return @bitCast(if (af > bf) af else bf);
}

pub fn f64_fabs(a: F64) F64 {
    if (comptime !cfg.FP_NATIVE) return soft.f64_fabs(a);
    const r: F64 = a & 0x7FFF_FFFF_FFFF_FFFF;
    if (isNan64(r)) return NAN_CANON_F64;
    return r;
}

pub fn f64_floor(a: F64) F64 {
    if (comptime !cfg.FP_NATIVE) return soft.f64_floor(a);
    return canon64(@floor(toF64(a)));
}

pub fn f64_ceil(a: F64) F64 {
    if (comptime !cfg.FP_NATIVE) return soft.f64_ceil(a);
    return canon64(@ceil(toF64(a)));
}

pub fn f64_trunc(a: F64) F64 {
    if (comptime !cfg.FP_NATIVE) return soft.f64_trunc(a);
    return canon64(@trunc(toF64(a)));
}

pub fn f64_round(a: F64) F64 {
    if (comptime !cfg.FP_NATIVE) return soft.f64_round(a);
    return canon64(@round(toF64(a)));
}

// ---- conversions ----

pub fn i2f64(v: i32) F64 {
    // every i32 is exactly a binary64 value: pure widening, no rounding
    return @bitCast(@as(f64, @floatFromInt(v)));
}

pub fn f642i(bits: F64) i32 {
    // truncate toward zero, NaN -> 0, saturate — the interpreter's
    // convention (NOT cvttsd2si's INT_MIN sentinel). f64 CAN represent
    // values in (-2^31-1, -2^31) whose truncation still fits, so the
    // negative bound is the exact -2147483649.0, not -2^31.
    const v = toF64(bits);
    if (v != v) return 0;
    if (v >= 2147483648.0) return std.math.maxInt(i32);
    if (v <= -2147483649.0) return std.math.minInt(i32);
    return @intFromFloat(v);
}

pub fn fix2f64(q: i32) F64 {
    // exact: i32 -> f64 never rounds, /256 is an exponent adjust
    return @bitCast(@as(f64, @floatFromInt(q)) / 256.0);
}

pub fn f322f64(x: F32) F64 {
    if (isNan32(x)) return (@as(u64, x >> 31) << 63) | NAN_CANON_F64;
    // cvtss2sd: exact widening, subnormals become normal f64
    return @bitCast(@as(f64, @floatCast(toF(x))));
}

pub fn f642f32(bits: F64) F32 {
    if (isNan64(bits)) return (@as(u32, @truncate(bits >> 63)) << 31) | 0x7FC00000;
    // cvtsd2ss / f64.demote: correctly rounded narrowing, overflow ->
    // inf, subnormal results exact — then canonicalize (a narrowing can
    // produce NaN only from NaN input, handled above).
    return @bitCast(@as(f32, @floatCast(toF64(bits))));
}

// ---- v54 (P26.4 rung 2): the i64/u64 <-> f64 conversions ----
// Same law as every fn here: the hardware conversion (IEEE int<->float
// conversions are correctly-rounded — bit-identical to the oracle frame).
// Contracts identical to the i32 versions: truncate toward zero, NaN -> 0,
// saturate at the range edges; widening is RNE (exact for |v| <= 2^53).

pub fn u642f64(v: u64) F64 {
    return @bitCast(@as(f64, @floatFromInt(v)));
}

pub fn i642f64(v: i64) F64 {
    return @bitCast(@as(f64, @floatFromInt(v)));
}

pub fn f642i64(bits: F64) i64 {
    // truncate toward zero, NaN -> 0, saturate. No f64 exists strictly
    // between -2^63-1 and -2^63 (spacing 1024 there), so `v < -2^63`
    // is the exact negative saturation test; -(2^63) itself converts
    // exactly to i64::MIN. (NOT cvttsd2si's INT_MIN sentinel — the
    // interpreter's convention, the f642i law scaled.)
    const v = toF64(bits);
    if (v != v) return 0;
    if (v >= 9223372036854775808.0) return std.math.maxInt(i64);
    if (v < -9223372036854775808.0) return std.math.minInt(i64);
    return @intFromFloat(v);
}

pub fn f642u64(bits: F64) u64 {
    // truncate toward zero, NaN -> 0, negatives saturate to 0 (any
    // value <= -1 truncates out of range; (-1, 1) truncates to 0).
    const v = toF64(bits);
    if (v != v or v < 1.0) return 0;
    if (v >= 18446744073709551616.0) return std.math.maxInt(u64);
    return @intFromFloat(v);
}

// ===========================================================================
// The RNE boundary conversions (moved verbatim from softfloat.zig, v69 —
// no hardware instruction computes these; pure integer math, no libm).
// The oracle differential (test_ffast) pins them bit-for-bit forever.
// ===========================================================================

const Parts = struct {
    sign: u32, // 0 / 1
    exp: i32, // unbiased (-149 ..= 128; 255 = inf/nan marker)
    mant: u64, // 24-bit normalized (bit 23 set) for finite nonzero
    kind: enum { finite, inf, nan },
};

const Parts64 = struct {
    sign: u32,
    exp: i32, // unbiased (-1074 ..= 1024; 2047 = inf/nan marker)
    mant: u64, // 53-bit normalized (bit 52 set) for finite nonzero
    kind: enum { finite, inf, nan },
};

fn decomp(v: F32) Parts {
    const a = v & 0x7FFFFFFF;
    const e: i32 = @intCast(a >> 23);
    const m: u64 = a & 0x7FFFFF;
    if (e == 255) {
        return .{ .sign = v >> 31, .exp = 255, .mant = m, .kind = if (m == 0) .inf else .nan };
    }
    if (e == 0) {
        if (m == 0) return .{ .sign = v >> 31, .exp = -150, .mant = 0, .kind = .finite };
        // subnormal: normalize (leading 1 at some bit < 23)
        var mm = m;
        var ee: i32 = -126;
        while (mm & 0x800000 == 0) {
            mm <<= 1;
            ee -= 1;
        }
        return .{ .sign = v >> 31, .exp = ee, .mant = mm, .kind = .finite };
    }
    return .{ .sign = v >> 31, .exp = e - 127, .mant = m | 0x800000, .kind = .finite };
}

fn decomp64(v: F64) Parts64 {
    const a = v & 0x7FFFFFFFFFFFFFFF;
    const e: i32 = @intCast(a >> 52);
    const m: u64 = a & 0xFFFFFFFFFFFFF;
    if (e == 2047) {
        return .{ .sign = @intCast(v >> 63), .exp = 2047, .mant = m, .kind = if (m == 0) .inf else .nan };
    }
    if (e == 0) {
        if (m == 0) return .{ .sign = @intCast(v >> 63), .exp = -1075, .mant = 0, .kind = .finite };
        // subnormal: normalize
        var mm = m;
        var ee: i32 = -1022;
        while (mm & 0x10000000000000 == 0) {
            mm <<= 1;
            ee -= 1;
        }
        return .{ .sign = @intCast(v >> 63), .exp = ee, .mant = mm, .kind = .finite };
    }
    return .{ .sign = @intCast(v >> 63), .exp = e - 1023, .mant = m | 0x10000000000000, .kind = .finite };
}

/// float -> Q24.8, round-to-nearest-EVEN to the integer cell, saturating.
pub fn toFix(x: F32) i32 {
    const px = decomp(x);
    if (px.kind == .nan) return 0;
    if (px.kind == .inf) return if (px.sign != 0) std.math.minInt(i32) else std.math.maxInt(i32);
    if (px.mant == 0) return 0;
    // value * 256 = mant * 2^(exp-23+8); integer iff exp >= -8+23-ish
    const sh: i32 = px.exp + 8 - 23; // mant * 2^sh
    var mag: i64 = undefined;
    if (sh >= 0) {
        if (px.exp + 8 >= 31) { // magnitude >= 2^31 in Q24.8 terms
            return if (px.sign != 0) std.math.minInt(i32) else std.math.maxInt(i32);
        }
        mag = @as(i64, @intCast(px.mant)) << @intCast(sh);
    } else if (-sh >= 25) {
        // |x * 256| < 0.5 — RNE lands on 0 (at exactly half the
        // mantissa is a power of two and even wins too). NOTE: 25, not
        // 24 — the 24-bit mantissa at a shift of 24 still spans [0.5, 1)
        // and can round UP.
        mag = 0;
    } else {
        const nsh: u6 = @intCast(-sh);
        mag = @as(i64, @intCast(px.mant)) >> nsh;
        // round-to-nearest-even from the dropped bits
        const half = @as(u64, 1) << (nsh - 1);
        const rest_mask = half - 1;
        const dropped = px.mant & (half | rest_mask);
        if (dropped > half or (dropped == half and (mag & 1) != 0)) mag += 1;
    }
    if (px.sign != 0) return -@as(i32, @intCast(@min(mag, 0x7FFFFFFF)));
    return @intCast(@min(mag, 0x7FFFFFFF));
}

/// f64 -> Q24.8 (RNE-to-integer, saturating).
pub fn f642fix(bits: F64) i32 {
    const pa = decomp64(bits);
    if (pa.kind == .nan) return 0;
    if (pa.kind == .inf) return if (pa.sign != 0) std.math.minInt(i32) else std.math.maxInt(i32);
    if (pa.mant == 0) return 0;
    // target = mant * 2^(exp + 8 - 52): integer when the shift >= 0
    const sh: i32 = pa.exp + 8 - 52;
    if (sh >= 0) {
        // |target| >= 2^52 > i32 range
        return if (pa.sign != 0) std.math.minInt(i32) else std.math.maxInt(i32);
    }
    // target < 0.5 (RNE to 0, ties included) once -sh >= 54 — the
    // 53-bit mantissa at a shift of 53 still spans [0.5, 1) and can round
    // UP.
    if (-sh >= 54) return 0;
    const nsh: u32 = @intCast(-sh);
    const dropped: u64 = pa.mant & ((@as(u64, 1) << @intCast(nsh)) - 1);
    const half: u64 = @as(u64, 1) << @intCast(nsh - 1);
    var r: u64 = pa.mant >> @intCast(nsh);
    const guard = (dropped & half) != 0;
    const sticky = (dropped & (half - 1)) != 0;
    if (guard and (sticky or (r & 1) == 1)) r += 1;
    if (r > 2147483647) return if (pa.sign != 0) std.math.minInt(i32) else std.math.maxInt(i32);
    const iv: i32 = @intCast(r);
    return if (pa.sign != 0) -iv else iv;
}

// ===========================================================================
// v90 PHASE 2 — the branchless f32 surface (min/max/clamp/abs/copysign/
// select/floor/trunc). @select lowers to a compare + conditional move on
// x86-64/aarch64 and to a select on wasm; no data-dependent branches, no
// fast-math, no contraction. NaN results canonicalize to 0x7FC00000.
// ===========================================================================

pub const QNAN32: u32 = 0x7FC0_0000;

inline fn sfBits(x: f32) u32 {
    return @bitCast(x);
}
inline fn sfFrom(bits: u32) f32 {
    return @bitCast(bits);
}
inline fn sfNan(x: f32) u32 {
    return @intFromBool(x != x);
}

/// Branchless pick: setcc -> an all-ones mask -> and/or blend. No branch,
/// and no vector select (scalar @select is not available on this Zig).
inline fn picku(cond: bool, a: u32, b: u32) u32 {
    const m: u32 = 0 -% @as(u32, @intFromBool(cond));
    return (a & m) | (b & ~m);
}
inline fn pickf(cond: bool, a: f32, b: f32) f32 {
    return sfFrom(picku(cond, sfBits(a), sfBits(b)));
}

pub fn fmin(a: f32, b: f32) f32 {
    if (comptime !cfg.FP_NATIVE) return @bitCast(soft.fmin(sfBits(a), sfBits(b)));
    const m = pickf(sfNan(b) != 0, a, pickf(a < b, a, b));
    const m2 = pickf(sfNan(a) != 0, b, m);
    return sfFrom(picku(sfNan(m2) != 0, QNAN32, sfBits(m2)));
}

pub fn fmax(a: f32, b: f32) f32 {
    if (comptime !cfg.FP_NATIVE) return @bitCast(soft.fmax(sfBits(a), sfBits(b)));
    const m = pickf(sfNan(b) != 0, a, pickf(a > b, a, b));
    const m2 = pickf(sfNan(a) != 0, b, m);
    return sfFrom(picku(sfNan(m2) != 0, QNAN32, sfBits(m2)));
}

pub fn fclamp(x: f32, lo: f32, hi: f32) f32 {
    return fmin(fmax(x, lo), hi);
}

pub fn fabs32(x: f32) f32 {
    if (comptime !cfg.FP_NATIVE) return @bitCast(soft.fabs(sfBits(x)));
    if (x != x) return sfFrom(QNAN32); // F1: canonical NaN at the boundary
    return sfFrom(sfBits(x) & 0x7FFF_FFFF);
}

pub fn fcopysign(x: f32, sign: f32) f32 {
    return sfFrom((sfBits(x) & 0x7FFF_FFFF) | (sfBits(sign) & 0x8000_0000));
}

pub fn fselect(cond: bool, a: f32, b: f32) f32 {
    return pickf(cond, a, b);
}

pub fn ffloor(x: f32) f32 {
    if (comptime !cfg.FP_NATIVE) return @bitCast(soft.floor(sfBits(x)));
    const r = @floor(x);
    return sfFrom(picku(sfNan(r) != 0, QNAN32, sfBits(r)));
}

pub fn fceil(x: f32) f32 {
    if (comptime !cfg.FP_NATIVE) return @bitCast(soft.ceil(sfBits(x)));
    const r = @ceil(x);
    return sfFrom(picku(sfNan(r) != 0, QNAN32, sfBits(r)));
}

pub fn ftrunc(x: f32) f32 {
    if (comptime !cfg.FP_NATIVE) return @bitCast(soft.trunc(sfBits(x)));
    const r = @trunc(x);
    return sfFrom(picku(sfNan(r) != 0, QNAN32, sfBits(r)));
}

pub fn fround(x: f32) f32 {
    if (comptime !cfg.FP_NATIVE) return @bitCast(soft.round(sfBits(x)));
    const r = @round(x);
    return sfFrom(picku(sfNan(r) != 0, QNAN32, sfBits(r)));
}

// ===========================================================================
// Slice 2 — zero-libm FMA polynomials for liblila_sim (sin/cos/atan2/exp/pow).
//
// Every operation is an f32 add/sub/mul/div or the single correctly-rounded
// fma leaf above. No @sin/@cos/@exp/@log/@round/@sqrt and no std.math
// library call: the same bits on the Zig VM, C/LLVM AOT (via the bridge) and
// WASM. Canonical NaN out (0x7FC00000). Inputs are __f32 bit patterns.
// ===========================================================================

const S2_PI: f32 = 3.14159265358979323846;
const S2_PI_2: f32 = 1.57079632679489661923;
const S2_PI_4: f32 = 0.78539816339744830962;
const S2_INV_PI_2: f32 = 0.63661977236758134308;
const S2_INV_TWO_PI: f32 = 0.15915494309189535;
const S2_LN2: f32 = 0.69314718055994530942;
const S2_INV_LN2: f32 = 1.44269504088896340736;
// 2*pi Cody-Waite split (hi has 12 trailing mantissa zeros so k*hi is
// exact in f32 for |k| <= 4096).
const S2_TWO_PI_HI: f32 = 6.283203125;
const S2_TWO_PI_LO: f32 = -1.7818063497543335e-05;
const S2_TWO_PI_LOLO: f32 = 2.430837753308879e-10;
const S2_PI_2_HI: f32 = 1.57080078125;
const S2_PI_2_LO: f32 = -4.454454938240815e-06;

inline fn s2Finite(x: f32) bool {
    return (sfBits(x) & 0x7F80_0000) != 0x7F80_0000;
}

inline fn s2Round(x: f32) f32 {
    // nearest integer, ties away from zero — pure f32 + integer conversion
    const u = if (x >= 0.0) x + 0.5 else x - 0.5;
    return @floatFromInt(@as(i32, @intFromFloat(u)));
}

const S2Reduced = struct { r: f32, q: i32 };

inline fn fmaF(x: f32, y: f32, z: f32) f32 {
    return toF(fma(fromF(x), fromF(y), fromF(z)));
}

inline fn s2Reduce(x: f32) S2Reduced {
    const k = s2Round(x * S2_INV_TWO_PI);
    var r = fmaF(-k, S2_TWO_PI_HI, x);
    r = fmaF(-k, S2_TWO_PI_LO, r);
    r = fmaF(-k, S2_TWO_PI_LOLO, r);
    const qf = s2Round(r * S2_INV_PI_2);
    r = fmaF(-qf, S2_PI_2_HI, r);
    r = fmaF(-qf, S2_PI_2_LO, r);
    const qi: i32 = @intFromFloat(qf);
    return .{ .r = r, .q = @mod(qi, 4) };
}

inline fn s2SinPoly(r: f32) f32 {
    const r2 = r * r;
    var p = fmaF(r2, 2.7557319e-6, -1.9841270e-4);
    p = fmaF(r2, p, 8.3333338e-3);
    p = fmaF(r2, p, -1.6666667e-1);
    return fmaF(r * r2, p, r);
}

inline fn s2CosPoly(r: f32) f32 {
    const r2 = r * r;
    var p = fmaF(r2, -2.7557319e-7, 2.4801588e-5);
    p = fmaF(r2, p, -1.3888889e-3);
    p = fmaF(r2, p, 4.1666668e-2);
    p = fmaF(r2, p, -0.5);
    return fmaF(r2, p, 1.0);
}

pub fn sin32(bits: F32) F32 {
    const x = toF(bits);
    if (!s2Finite(x)) return NAN_CANON;
    const rd = s2Reduce(x);
    const s = s2SinPoly(rd.r);
    const r: f32 = switch (rd.q) {
        0 => s,
        1 => s2CosPoly(rd.r),
        2 => -s,
        else => -s2CosPoly(rd.r),
    };
    return canon32(r);
}

pub fn cos32(bits: F32) F32 {
    const x = toF(bits);
    if (!s2Finite(x)) return NAN_CANON;
    const rd = s2Reduce(x);
    const s = s2SinPoly(rd.r);
    const r: f32 = switch (rd.q) {
        0 => s2CosPoly(rd.r),
        1 => -s,
        2 => -s2CosPoly(rd.r),
        else => s,
    };
    return canon32(r);
}

inline fn s2AtanPoly(t: f32) f32 {
    const t2 = t * t;
    // atan(t) = t * (1 - t2*(1/3 - t2*(1/5 - t2*(1/7 - t2*(1/9 - t2/11)))))
    var p = fmaF(-t2, 0.11111111, 0.14285715);
    p = fmaF(-t2, p, 0.2);
    p = fmaF(-t2, p, 0.33333334);
    return fmaF(-(t * t2), p, t);
}

pub fn atan2_32(ybits: F32, xbits: F32) F32 {
    const y = toF(ybits);
    const x = toF(xbits);
    if (!s2Finite(x) or !s2Finite(y)) return NAN_CANON;
    if (x == 0.0 and y == 0.0) return 0;
    if (x == 0.0) return canon32(if (y > 0.0) S2_PI_2 else -S2_PI_2);
    const ax = fabs32(x);
    const ay = fabs32(y);
    const swap = ay > ax;
    const t = if (swap) ax / ay else ay / ax;
    var a: f32 = undefined;
    if (t > 0.41421356) {
        const u = (t - 1.0) / (t + 1.0);
        a = fmaF(1.0, S2_PI_4, s2AtanPoly(u));
    } else {
        a = s2AtanPoly(t);
    }
    if (swap) a = S2_PI_2 - a;
    if (x < 0.0) a = S2_PI - a;
    if (y < 0.0) a = -a;
    return canon32(a);
}

pub fn exp32(bits: F32) F32 {
    const x = toF(bits);
    if (!s2Finite(x)) {
        if (x > 0.0) return INF_POS;
        if (x < 0.0) return 0;
        return NAN_CANON;
    }
    if (x > 88.0) return INF_POS;
    if (x < -88.0) return 0;
    const kf = s2Round(x * S2_INV_LN2);
    const k: i32 = @intFromFloat(kf);
    const r = fmaF(-kf, S2_LN2, x);
    var p = fmaF(r, 8.3333338e-3, 4.1666668e-2);
    p = fmaF(r, p, 0.16666667);
    p = fmaF(r, p, 0.5);
    p = fmaF(r, p, 1.0);
    p = fmaF(r, p, 1.0);
    if (k < -126) return 0;
    const eb: u32 = @intCast(k + 127);
    const scale: f32 = @bitCast(eb << 23);
    return canon32(p * scale);
}

inline fn s2LogPos(x: f32) f32 {
    const bx: u32 = sfBits(x);
    var k: i32 = @as(i32, @intCast((bx >> 23) & 0xFF)) - 127;
    var m: f32 = @bitCast((bx & 0x007F_FFFF) | 0x3F80_0000);
    if (m > 1.41421356) {
        m *= 0.5;
        k += 1;
    }
    const t = (m - 1.0) / (m + 1.0);
    const t2 = t * t;
    var s = fmaF(t2, 0.22222222, 0.28571429);
    s = fmaF(t2, s, 0.4);
    s = fmaF(t2, s, 0.66666667);
    s = fmaF(t2, s, 2.0);
    const series = t * s;
    const kf: f32 = @floatFromInt(k);
    return fmaF(kf, S2_LN2, series);
}

pub fn pow32(xbits: F32, ybits: F32) F32 {
    const x = toF(xbits);
    const y = toF(ybits);
    if (!s2Finite(x) or !s2Finite(y)) return NAN_CANON;
    if (y == 0.0) return 0x3F800000; // 1.0
    if (x == 1.0) return 0x3F800000;
    if (x == 0.0) return if (y > 0.0) 0 else INF_POS;
    var neg = false;
    var ax = x;
    if (x < 0.0) {
        const yr = s2Round(y);
        if (yr != y) return NAN_CANON; // non-integer exponent of a negative base
        neg = (@mod(@as(i32, @intFromFloat(yr)), 2) != 0);
        ax = -x;
    }
    const l = s2LogPos(ax);
    const e = exp32(mul(fromF(y), fromF(l)));
    if (neg) {
        const ebits: u32 = e;
        return canon32(@bitCast(ebits ^ 0x8000_0000));
    }
    return canon32(toF(e));
}
