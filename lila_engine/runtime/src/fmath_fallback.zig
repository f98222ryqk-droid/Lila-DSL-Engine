//! F2 fallback baseline (only used when the F2_KERNELS profile knob is false,
//! and as the "routed to std.math" sabotage baseline in the gate).
//!
//! This is the old host-libm/std.math path: it exists ONLY for the WAsm
//! on/off size measurement and the before/after speed pair. The shipped
//! path (F2_KERNELS = true) never references this module.

const std = @import("std");

const NAN64: u64 = 0x7FF8_0000_0000_0000;
const NAN32: u32 = 0x7FC0_0000;

fn canon64(x: f64) u64 {
    const b: u64 = @bitCast(x);
    if ((b & 0x7FF0_0000_0000_0000) == 0x7FF0_0000_0000_0000 and (b & 0x000F_FFFF_FFFF_FFFF) != 0) return NAN64;
    return b;
}
fn canon32(x: f32) u32 {
    const b: u32 = @bitCast(x);
    if ((b & 0x7F80_0000) == 0x7F80_0000 and (b & 0x007F_FFFF) != 0) return NAN32;
    return b;
}
fn from64(a: u64) f64 {
    return @bitCast(a);
}
fn from32(a: u32) f32 {
    return @bitCast(a);
}
fn canon64f(x: f64) f64 {
    return @bitCast(canon64(x));
}

pub fn sinF64(a: u64) u64 {
    return canon64(@sin(from64(a)));
}
pub fn cosF64(a: u64) u64 {
    return canon64(@cos(from64(a)));
}
pub fn tanF64(a: u64) u64 {
    return canon64(@tan(from64(a)));
}
pub fn asinF64(a: u64) u64 {
    return canon64(std.math.asin(from64(a)));
}
pub fn acosF64(a: u64) u64 {
    return canon64(std.math.acos(from64(a)));
}
pub fn atan2F64(y: u64, x: u64) u64 {
    return canon64(std.math.atan2(from64(y), from64(x)));
}
pub fn expF64(a: u64) u64 {
    return canon64(@exp(from64(a)));
}
pub fn exp2F64(a: u64) u64 {
    return canon64(@exp2(from64(a)));
}
pub fn logF64(a: u64) u64 {
    return canon64(@log(from64(a)));
}
pub fn log2F64(a: u64) u64 {
    return canon64(@log2(from64(a)));
}
pub fn powF64(x: u64, y: u64) u64 {
    return canon64(std.math.pow(f64, from64(x), from64(y)));
}
pub fn sinhF64(a: u64) u64 {
    return canon64(std.math.sinh(from64(a)));
}
pub fn coshF64(a: u64) u64 {
    return canon64(std.math.cosh(from64(a)));
}
pub fn tanhF64(a: u64) u64 {
    return canon64(std.math.tanh(from64(a)));
}
pub fn hypotF64(x: u64, y: u64) u64 {
    return canon64(std.math.hypot(from64(x), from64(y)));
}
pub fn cbrtF64(a: u64) u64 {
    return canon64(std.math.cbrt(from64(a)));
}
pub fn fmodF64(x: u64, y: u64) u64 {
    const xf = from64(x);
    const yf = from64(y);
    // @rem on floats is the C fmod contract (truncated quotient, sign of x).
    return canon64(@rem(xf, yf));
}

pub fn sinF32(a: u32) u32 {
    return canon32(@sin(from32(a)));
}
pub fn cosF32(a: u32) u32 {
    return canon32(@cos(from32(a)));
}
pub fn tanF32(a: u32) u32 {
    return canon32(@tan(from32(a)));
}
pub fn asinF32(a: u32) u32 {
    return canon32(std.math.asin(from32(a)));
}
pub fn acosF32(a: u32) u32 {
    return canon32(std.math.acos(from32(a)));
}
pub fn atan2F32(y: u32, x: u32) u32 {
    return canon32(std.math.atan2(from32(y), from32(x)));
}
pub fn expF32(a: u32) u32 {
    return canon32(@exp(from32(a)));
}
pub fn exp2F32(a: u32) u32 {
    return canon32(@exp2(from32(a)));
}
pub fn logF32(a: u32) u32 {
    return canon32(@log(from32(a)));
}
pub fn log2F32(a: u32) u32 {
    return canon32(@log2(from32(a)));
}
pub fn powF32(x: u32, y: u32) u32 {
    return canon32(std.math.pow(f32, from32(x), from32(y)));
}
pub fn sinhF32(a: u32) u32 {
    return canon32(std.math.sinh(from32(a)));
}
pub fn coshF32(a: u32) u32 {
    return canon32(std.math.cosh(from32(a)));
}
pub fn tanhF32(a: u32) u32 {
    return canon32(std.math.tanh(from32(a)));
}
pub fn hypotF32(x: u32, y: u32) u32 {
    return canon32(std.math.hypot(from32(x), from32(y)));
}
pub fn cbrtF32(a: u32) u32 {
    return canon32(std.math.cbrt(from32(a)));
}
pub fn fmodF32(x: u32, y: u32) u32 {
    return canon32(@rem(from32(x), from32(y)));
}

comptime {
    _ = canon64f;
}
