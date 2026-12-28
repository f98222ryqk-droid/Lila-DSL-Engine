//! F2 — bit-exact f32/f64 transcendental kernels (raw bit-pattern API).
//!
//! Every function takes IEEE bit patterns and returns IEEE bit patterns.
//! NaN outputs are always the canonical quiet NaN (f32 0x7FC00000,
//! f64 0x7FF8000000000000). The kernels live in fmath64_*.zig and use
//! only locked IEEE +, -, *, explicit FMA (through ffast.fmaRaw64, the
//! single @mulAdd home), comparisons and integer bit work. No std.math,
//! no libm, no host intrinsics, no mutable global state.
//!
//! f32 kernels compute through the f64 kernels and round back with an
//! exact RNE bit-level conversion, so f32 and f64 share one deterministic
//! kernel body on every backend.
//!
//! `F2_KERNELS` (profile knob, default true) selects the shipped kernels;
//! when false the same entry points use the std.math fallback (size and
//! speed baseline only).

const cfg = @import("engine_config.zig");
const trig = @import("fmath64_trig.zig");
const invtrig = @import("fmath64_invtrig.zig");
const explog = @import("fmath64_explog.zig");
const misc = @import("fmath64_misc.zig");
const fb = @import("fmath_fallback.zig");

pub const NAN64: u64 = 0x7FF8_0000_0000_0000;
pub const NAN32: u32 = 0x7FC0_0000;

inline fn canon64(b: u64) u64 {
    if ((b & 0x7FF0_0000_0000_0000) == 0x7FF0_0000_0000_0000 and (b & 0x000F_FFFF_FFFF_FFFF) != 0) return NAN64;
    return b;
}

inline fn f64ToF32Bits(b: u64) u32 {
    const sign: u32 = @intCast((b >> 63) << 31);
    const exp: i32 = @intCast((b >> 52) & 0x7FF);
    const frac: u64 = b & 0x000F_FFFF_FFFF_FFFF;
    if (exp == 0x7FF) {
        if (frac != 0) return NAN32;
        return sign | 0x7F80_0000;
    }
    if (exp == 0 and frac == 0) return sign;
    var sig: u64 = undefined;
    var e: i32 = exp;
    if (exp == 0) {
        // f64 subnormal: value = frac * 2^-1074 = sig * 2^(e-1075)
        sig = frac;
        const lz: i32 = 11 + @as(i32, @intCast(@clz(frac))); // bit 52 has clz 11
        sig <<= @intCast(lz);
        e -= lz;
    } else {
        sig = (1 << 52) | frac;
    }
    // value = sig * 2^(e - 1075).
    const shift: i32 = if (e >= 897) 29 else 926 - e;
    if (shift >= 64) return sign; // rounds to signed zero
    const sh: u6 = @intCast(shift);
    var q: u64 = sig >> sh;
    const rem: u64 = sig & ((@as(u64, 1) << sh) - 1);
    const half: u64 = @as(u64, 1) << (sh - 1);
    if (rem > half or (rem == half and (q & 1) != 0)) q += 1;
    if (e >= 897) {
        var e32: i32 = e - 896;
        if (q == (1 << 24)) {
            q >>= 1;
            e32 += 1;
        }
        if (e32 >= 255) return sign | 0x7F80_0000;
        return sign | (@as(u32, @intCast(e32)) << 23) | @as(u32, @intCast(q & 0x7F_FFFF));
    }
    if (q == (1 << 23)) return sign | 0x0080_0000; // smallest normal
    return sign | @as(u32, @intCast(q));
}

inline fn f32ToF64Bits(b: u32) u64 {
    const sign: u64 = @as(u64, b >> 31) << 63;
    const exp: u32 = (b >> 23) & 0xFF;
    const frac: u32 = b & 0x007F_FFFF;
    if (exp == 0xFF) {
        if (frac != 0) return NAN64;
        return sign | 0x7FF0_0000_0000_0000;
    }
    if (exp == 0 and frac == 0) return sign;
    if (exp == 0) {
        const lz: u32 = @clz(@as(u64, frac)) - 11; // shift so bit 52 is set
        const sig: u64 = @as(u64, frac) << @intCast(lz);
        const e64: u64 = 926 - lz;
        return sign | (e64 << 52) | (sig & 0x000F_FFFF_FFFF_FFFF);
    }
    const sig32: u64 = (@as(u64, 1) << 23) | frac;
    const sig64: u64 = sig32 << 29;
    const e64: u64 = @as(u64, exp) + 896;
    return sign | (e64 << 52) | (sig64 & 0x000F_FFFF_FFFF_FFFF);
}

fn f2(comptime kernel: fn (u64) u64, comptime fallback: fn (u64) u64, a: u64) u64 {
    if (comptime !cfg.F2_KERNELS) return fallback(a);
    return canon64(kernel(a));
}
fn f2b(comptime kernel: fn (u64, u64) u64, comptime fallback: fn (u64, u64) u64, a: u64, b: u64) u64 {
    if (comptime !cfg.F2_KERNELS) return fallback(a, b);
    return canon64(kernel(a, b));
}
fn f1_32(comptime kernel: fn (u64) u64, comptime fallback: fn (u32) u32, a: u32) u32 {
    if (comptime !cfg.F2_KERNELS) return fallback(a);
    return f64ToF32Bits(canon64(kernel(f32ToF64Bits(a))));
}
fn f2_32(comptime kernel: fn (u64, u64) u64, comptime fallback: fn (u32, u32) u32, a: u32, b: u32) u32 {
    if (comptime !cfg.F2_KERNELS) return fallback(a, b);
    return f64ToF32Bits(canon64(kernel(f32ToF64Bits(a), f32ToF64Bits(b))));
}

// ---- f64 raw-bit kernels ------------------------------------------------

pub fn f64_sin(a: u64) u64 { return f2(trig.sinF64, fb.sinF64, a); }
pub fn f64_cos(a: u64) u64 { return f2(trig.cosF64, fb.cosF64, a); }
pub fn f64_tan(a: u64) u64 { return f2(trig.tanF64, fb.tanF64, a); }
pub fn f64_asin(a: u64) u64 { return f2(invtrig.asinF64, fb.asinF64, a); }
pub fn f64_acos(a: u64) u64 { return f2(invtrig.acosF64, fb.acosF64, a); }
pub fn f64_atan2(y: u64, x: u64) u64 { return f2b(invtrig.atan2F64, fb.atan2F64, y, x); }
pub fn f64_exp(a: u64) u64 { return f2(explog.expF64, fb.expF64, a); }
pub fn f64_exp2(a: u64) u64 { return f2(explog.exp2F64, fb.exp2F64, a); }
pub fn f64_log(a: u64) u64 { return f2(explog.logF64, fb.logF64, a); }
pub fn f64_log2(a: u64) u64 { return f2(explog.log2F64, fb.log2F64, a); }
pub fn f64_pow(x: u64, y: u64) u64 { return f2b(explog.powF64, fb.powF64, x, y); }
pub fn f64_sinh(a: u64) u64 { return f2(explog.sinhF64, fb.sinhF64, a); }
pub fn f64_cosh(a: u64) u64 { return f2(explog.coshF64, fb.coshF64, a); }
pub fn f64_tanh(a: u64) u64 { return f2(explog.tanhF64, fb.tanhF64, a); }
pub fn f64_hypot(x: u64, y: u64) u64 { return f2b(misc.hypotF64, fb.hypotF64, x, y); }
pub fn f64_cbrt(a: u64) u64 { return f2(misc.cbrtF64, fb.cbrtF64, a); }
pub fn f64_fmod(x: u64, y: u64) u64 { return f2b(misc.fmodF64, fb.fmodF64, x, y); }

// ---- f32 raw-bit kernels (shared f64 body + exact RNE narrowing) --------

pub fn f32_sin(a: u32) u32 { return f1_32(trig.sinF64, fb.sinF32, a); }
pub fn f32_cos(a: u32) u32 { return f1_32(trig.cosF64, fb.cosF32, a); }
pub fn f32_tan(a: u32) u32 { return f1_32(trig.tanF64, fb.tanF32, a); }
pub fn f32_asin(a: u32) u32 { return f1_32(invtrig.asinF64, fb.asinF32, a); }
pub fn f32_acos(a: u32) u32 { return f1_32(invtrig.acosF64, fb.acosF32, a); }
pub fn f32_atan2(y: u32, x: u32) u32 { return f2_32(invtrig.atan2F64, fb.atan2F32, y, x); }
pub fn f32_exp(a: u32) u32 { return f1_32(explog.expF64, fb.expF32, a); }
pub fn f32_exp2(a: u32) u32 { return f1_32(explog.exp2F64, fb.exp2F32, a); }
pub fn f32_log(a: u32) u32 { return f1_32(explog.logF64, fb.logF32, a); }
pub fn f32_log2(a: u32) u32 { return f1_32(explog.log2F64, fb.log2F32, a); }
pub fn f32_pow(x: u32, y: u32) u32 { return f2_32(explog.powF64, fb.powF32, x, y); }
pub fn f32_sinh(a: u32) u32 { return f1_32(explog.sinhF64, fb.sinhF32, a); }
pub fn f32_cosh(a: u32) u32 { return f1_32(explog.coshF64, fb.coshF32, a); }
pub fn f32_tanh(a: u32) u32 { return f1_32(explog.tanhF64, fb.tanhF32, a); }
pub fn f32_hypot(x: u32, y: u32) u32 { return f2_32(misc.hypotF64, fb.hypotF32, x, y); }
pub fn f32_cbrt(a: u32) u32 { return f1_32(misc.cbrtF64, fb.cbrtF32, a); }
pub fn f32_fmod(x: u32, y: u32) u32 { return f2_32(misc.fmodF64, fb.fmodF32, x, y); }

test "fmath64: f32/f64 bit conversion and canonical NaN boundary" {
    try @import("std").testing.expectEqual(@as(u64, 0x3FF0_0000_0000_0000), f32ToF64Bits(0x3F80_0000));
    try @import("std").testing.expectEqual(@as(u32, 0x3F80_0000), f64ToF32Bits(0x3FF0_0000_0000_0000));
    try @import("std").testing.expectEqual(@as(u32, 0x7FC0_0000), f64ToF32Bits(0x7FF0_0000_0000_0001));
    try @import("std").testing.expectEqual(@as(u32, 0x7F80_0000), f64ToF32Bits(0x7FF0_0000_0000_0000));
    try @import("std").testing.expectEqual(@as(u32, 0x0080_0000), f64ToF32Bits(0x3810_0000_0000_0000));
}
