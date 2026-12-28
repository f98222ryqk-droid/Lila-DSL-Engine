//! v90 PHASE 2 — bit-exact suite for the branchless f32 surface in
//! `ffast.zig`. Standalone (the engine suites are absent; see WORKLOG.md):
//!
//!   ~/.local/zig/zig test src/test_ffast_ops.zig
//!
//! Every op is compared against a reference computed here, by BITS (so -0.0
//! and NaN payloads count), over explicit edge cases plus a deterministic
//! sweep.

const std = @import("std");
const ff = @import("ffast.zig");

const PZERO: u32 = 0x0000_0000;
const NZERO: u32 = 0x8000_0000;
const PINF: u32 = 0x7F80_0000;
const NINF: u32 = 0xFF80_0000;
const QNAN: u32 = 0x7FC0_0000;

fn b(x: f32) u32 {
    return @bitCast(x);
}
fn f(x: u32) f32 {
    return @bitCast(x);
}

/// Reference minNum, written with branches (the test may branch freely).
fn refMin(a: f32, bb: f32) f32 {
    const an = a != a;
    const bn = bb != bb;
    if (an and bn) return f(QNAN);
    if (an) return bb;
    if (bn) return a;
    return if (a < bb) a else bb;
}

fn refMax(a: f32, bb: f32) f32 {
    const an = a != a;
    const bn = bb != bb;
    if (an and bn) return f(QNAN);
    if (an) return bb;
    if (bn) return a;
    return if (a > bb) a else bb;
}

fn refAbs(a: f32) f32 {
    if (a != a) return f(QNAN); // F1: fabs canonicalizes NaN
    return f(b(a) & 0x7FFF_FFFF);
}

fn refCopy(a: f32, s: f32) f32 {
    return f((b(a) & 0x7FFF_FFFF) | (b(s) & 0x8000_0000));
}

test "min/max: signed zeros, NaN payloads, infinities, ties" {
    try std.testing.expectEqual(PZERO, b(ff.fmin(f(NZERO), f(PZERO))));
    try std.testing.expectEqual(PZERO, b(ff.fmax(f(NZERO), f(PZERO))));
    // one NaN -> the other operand, payload untouched
    try std.testing.expectEqual(@as(u32, 0x3F80_0000), b(ff.fmin(f(0x7F80_0001), 1.0)));
    try std.testing.expectEqual(@as(u32, 0xBF80_0000), b(ff.fmax(-1.0, f(0xFFC0_1234))));
    // both NaN -> the canonical quiet NaN
    try std.testing.expectEqual(QNAN, b(ff.fmin(f(0x7F80_0001), f(0xFFC0_1234))));
    try std.testing.expectEqual(QNAN, b(ff.fmax(f(0x7F80_0001), f(0xFFC0_1234))));
    // infinities
    try std.testing.expectEqual(NINF, b(ff.fmin(f(NINF), f(PINF))));
    try std.testing.expectEqual(PINF, b(ff.fmax(f(NINF), f(PINF))));
    try std.testing.expectEqual(PINF, b(ff.fmin(f(PINF), f(PINF))));
    // ordinary
    try std.testing.expectEqual(@as(u32, 0xC000_0000), b(ff.fmin(-2.0, 3.0)));
    try std.testing.expectEqual(@as(u32, 0x4040_0000), b(ff.fmax(-2.0, 3.0)));
}

test "min/max: 4000 deterministic patterns against the branch reference" {
    var s: u32 = 0x1234_5678;
    var i: u32 = 0;
    while (i < 4000) : (i += 1) {
        s = s *% 1664525 +% 1013904223;
        const a = f(s & 0x7FFF_FFFF | 0x3F80_0000); // finite-ish magnitude in [1,2)
        s = s *% 1664525 +% 1013904223;
        const c = f(s & 0x7FFF_FFFF | 0x3F80_0000);
        try std.testing.expectEqual(b(refMin(a, c)), b(ff.fmin(a, c)));
        try std.testing.expectEqual(b(refMax(a, c)), b(ff.fmax(a, c)));
    }
}

test "clamp: edges, inverted range, NaN bound" {
    try std.testing.expectEqual(@as(u32, 0x3F80_0000), b(ff.fclamp(2.0, -1.0, 1.0)));
    try std.testing.expectEqual(@as(u32, 0xBF80_0000), b(ff.fclamp(-2.0, -1.0, 1.0)));
    try std.testing.expectEqual(@as(u32, 0x3F00_0000), b(ff.fclamp(0.5, -1.0, 1.0)));
    // an inverted range keeps the max side: clamp(0, 5, 1) -> min(5, 1) = 1
    try std.testing.expectEqual(@as(u32, 0x3F80_0000), b(ff.fclamp(0.0, 5.0, 1.0)));
    // a NaN bound steps aside: clamp = min(max(9, 1), NaN) = 9
    try std.testing.expectEqual(@as(u32, 0x4110_0000), b(ff.fclamp(9.0, 1.0, f(0x7F80_0001))));
}

test "abs / copysign: signs, zeros, NaN payload" {
    try std.testing.expectEqual(PZERO, b(ff.fabs32(f(NZERO))));
    try std.testing.expectEqual(@as(u32, 0x4049_0FD0), b(ff.fabs32(-3.14159)));
    // F1: fabs canonicalizes NaN (the boundary contract); payload is not kept
    try std.testing.expectEqual(QNAN, b(ff.fabs32(f(0xFFFF_FFFF))));
    try std.testing.expectEqual(NZERO, b(ff.fcopysign(0.0, -0.0)));
    try std.testing.expectEqual(PINF, b(ff.fcopysign(f(NINF), 1.0)));
    try std.testing.expectEqual(@as(u32, 0xFFC0_0001), b(ff.fcopysign(f(0x7FC0_0001), -0.0)));
    try std.testing.expectEqual(PZERO, b(ff.fcopysign(0.0, f(QNAN))));
}

test "select picks without arithmetic" {
    try std.testing.expectEqual(@as(u32, 0x3F80_0000), b(ff.fselect(true, 1.0, 2.0)));
    try std.testing.expectEqual(@as(u32, 0x4000_0000), b(ff.fselect(false, 1.0, 2.0)));
    // select is a pure bit pick: no canonicalization, payload survives
    try std.testing.expectEqual(@as(u32, 0x7F80_0001), b(ff.fselect(true, f(0x7F80_0001), 2.0)));
}

test "floor / trunc: rounding, zeros, infinities, NaN" {
    try std.testing.expectEqual(@as(u32, 0x4000_0000), b(ff.ffloor(2.5)));
    try std.testing.expectEqual(@as(u32, 0xC040_0000), b(ff.ffloor(-2.5)));
    try std.testing.expectEqual(NZERO, b(ff.ffloor(f(NZERO)))); // floor(-0) = -0
    try std.testing.expectEqual(PINF, b(ff.ffloor(f(PINF))));
    try std.testing.expectEqual(NINF, b(ff.ffloor(f(NINF))));
    try std.testing.expectEqual(QNAN, b(ff.ffloor(f(0xFFC0_0007))));
    try std.testing.expectEqual(@as(u32, 0x4000_0000), b(ff.ftrunc(2.9)));
    try std.testing.expectEqual(@as(u32, 0xC000_0000), b(ff.ftrunc(-2.9)));
    try std.testing.expectEqual(NZERO, b(ff.ftrunc(-0.5))); // trunc(-0.5) = -0
    try std.testing.expectEqual(NINF, b(ff.ftrunc(f(NINF))));
    try std.testing.expectEqual(QNAN, b(ff.ftrunc(f(0x7F80_0003))));
}

test "abs matches its reference over the pattern sweep" {
    var s: u32 = 0xDEAD_BEEF;
    var i: u32 = 0;
    while (i < 4000) : (i += 1) {
        s = s *% 1664525 +% 1013904223;
        const a = f(s);
        try std.testing.expectEqual(b(refAbs(a)), b(ff.fabs32(a)));
        try std.testing.expectEqual(b(refCopy(a, f(s ^ 0x8000_0000))), b(ff.fcopysign(a, f(s ^ 0x8000_0000))));
    }
}
