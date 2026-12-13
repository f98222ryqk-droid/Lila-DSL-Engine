//! Mosaic slice 3 — the deliberate rsqrt corruption probe.
//!
//! The gate runs this FIRST and requires a NON-ZERO exit: the WRONG estimate
//! (the bit hack with its Newton steps dropped — a 3 % answer dressed as a
//! reciprocal square root) must be clearly worse than ffast.rsqrt. A magic
//! constant off by 0x1000 does NOT count: two Newton steps recover it, and
//! the probe then correctly reports "not detected" (Newton is self-correcting;
//! the corruption that matters is a missing step).
//!   exit 3 = corruption detected; exit 0 = not detected (gate fails).

const std = @import("std");
const ffast = @import("ffast.zig");

const N: usize = 20_000;

fn rel(bits: u32, x: f64) f64 {
    const got: f64 = @floatCast(ffast.toF(bits));
    const ex = 1.0 / @sqrt(x);
    return @abs(got - ex) / ex;
}

fn badRsqrt(bits: u32) u32 {
    const xf = ffast.toF(bits);
    const hx = 0.5 * xf;
    _ = hx;
    // the WRONG estimate: the raw bit hack, Newton steps dropped
    const y: f32 = @bitCast(@as(u32, 0x5F3759DF) -% (bits >> 1));
    return @bitCast(y);
}

pub fn main() !void {
    var prng = std.Random.DefaultPrng.init(0xBAD_2026);
    const rnd = prng.random();
    var bad_worst: f64 = 0;
    var good_worst: f64 = 0;
    var i: usize = 0;
    while (i < N) : (i += 1) {
        const dec = -6.0 + 12.0 * rnd.float(f64);
        const x = std.math.pow(f64, 10.0, dec);
        const xb: u32 = @bitCast(@as(f32, @floatCast(x)));
        if (!(ffast.toF(xb) > 0)) continue;
        const b = rel(badRsqrt(xb), x);
        const g = rel(ffast.rsqrt(xb), x);
        if (b > bad_worst) bad_worst = b;
        if (g > good_worst) good_worst = g;
    }
    std.debug.print("CORRUPT rsqrt worst_rel={e:.6} real_rel={e:.6} n={d}\n", .{ bad_worst, good_worst, N });
    if (bad_worst > good_worst * 10.0) {
        std.debug.print("CORRUPT rsqrt DETECTED (wrong estimate is >10x worse)\n", .{});
        std.process.exit(3);
    }
    std.debug.print("CORRUPT rsqrt NOT DETECTED\n", .{});
}
