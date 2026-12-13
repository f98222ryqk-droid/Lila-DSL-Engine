//! v93 slice 5 — the bit and SIMD helpers the spec lists.
//!
//! Every helper is the SAME arithmetic the engine already writes inline, so
//! swapping a call in is result-identical (proven in
//! `test_hw_intrinsics.zig` against plain shifts and loops).
//!
//! SIMD: `popcountBytes` has a vector path (16 bytes per step) and a scalar
//! path. `simdAvailable()` is the gate: on x86/x86_64 with SSE2 the vector
//! path runs, everywhere else the scalar path. This build has no CPUID
//! probe, so the "runtime check" is the target feature set the binary was
//! compiled for — reported by `pathName()` and printed by the gate.

const std = @import("std");
const builtin = @import("builtin");

pub inline fn rotl32(x: u32, n: u5) u32 {
    return std.math.rotl(u32, x, n);
}

pub inline fn rotr32(x: u32, n: u5) u32 {
    return std.math.rotr(u32, x, n);
}

/// Low `n` bits set (n == 32 gives 0xFFFFFFFF; n > 32 is clamped).
pub inline fn maskLow(n: u6) u32 {
    if (n >= 32) return 0xFFFF_FFFF;
    const sh: u5 = @intCast(n);
    return (@as(u32, 1) << sh) - 1;
}

pub inline fn popcount32(x: u32) u32 {
    return @popCount(x);
}

pub inline fn popcount64(x: u64) u32 {
    return @popCount(x);
}

pub inline fn clz32(x: u32) u6 {
    return @clz(x);
}

pub inline fn ctz32(x: u32) u6 {
    return @ctz(x);
}

pub inline fn ctz64(x: u64) u7 {
    return @ctz(x);
}

pub inline fn bswap32(x: u32) u32 {
    return @byteSwap(x);
}

pub inline fn bswap64(x: u64) u64 {
    return @byteSwap(x);
}

pub fn simdAvailable() bool {
    return switch (builtin.cpu.arch) {
        .x86, .x86_64 => std.Target.x86.featureSetHas(builtin.cpu.features, .sse2),
        else => false,
    };
}

pub fn pathName() []const u8 {
    return if (simdAvailable()) "x86 sse2 (16B vector)" else "scalar";
}

/// Sum of the popcounts of every byte. Two implementations, one answer.
pub fn popcountBytes(d: []const u8) u64 {
    return if (simdAvailable()) popcountBytesSimd(d) else popcountBytesScalar(d);
}

pub fn popcountBytesScalar(d: []const u8) u64 {
    var n: u64 = 0;
    for (d) |b| n += @popCount(b);
    return n;
}

pub fn popcountBytesSimd(d: []const u8) u64 {
    const V = @Vector(16, u8);
    var n: u64 = 0;
    var i: usize = 0;
    while (i + 16 <= d.len) : (i += 16) {
        const v: V = d[i..][0..16].*;
        const p: @Vector(16, u8) = @popCount(v);
        n += @reduce(.Add, @as(@Vector(16, u64), p));
    }
    while (i < d.len) : (i += 1) n += @popCount(d[i]);
    return n;
}
