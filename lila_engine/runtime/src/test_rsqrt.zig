//! Mosaic slice 3 — the fast reciprocal square root proof.
//!
//! Measures the RELATIVE error of ffast.rsqrt (two Newton steps) and
//! ffast.rsqrtRefined (three) against an f64 1/sqrt(x) reference, over
//! 300,000 inputs spread over 1e-6 .. 1e6: every decade's endpoints, a
//! log-spaced ladder, and a seeded random multiplier inside each decade.
//!
//!   RSQRT cheap worst_rel=<e> at_x=<x> n=300000
//!   RSQRT refined worst_rel=<e> at_x=<x> n=300000

const std = @import("std");
const ffast = @import("ffast.zig");

const N: usize = 300_000;

fn exact(x: f64) f64 {
    return 1.0 / @sqrt(x);
}

fn relErr(x: f64, got_bits: u32) struct { rel: f64, got: f64 } {
    const got: f64 = @floatCast(ffast.toF(got_bits));
    const ex = exact(x);
    const rel = if (ex == 0) 0 else @abs(got - ex) / ex;
    return .{ .rel = rel, .got = got };
}

test "RSQRT: 300,000 inputs over 1e-6..1e6, cheap vs refined" {
    var prng = std.Random.DefaultPrng.init(0x5EED_2026);
    const rnd = prng.random();

    var cheap_worst: f64 = 0;
    var cheap_at: f64 = 0;
    var ref_worst: f64 = 0;
    var ref_at: f64 = 0;

    var i: usize = 0;
    while (i < N) : (i += 1) {
        // Spread: the index covers 12 decades (1e-6 .. 1e6) so every decade
        // gets the same number of samples; a random multiplier inside the
        // decade keeps the ladder from being purely dyadic.
        const decades: f64 = 12.0;
        const frac: f64 = @as(f64, @floatFromInt(i % 100)) / 100.0;
        const dec = -6.0 + (@as(f64, @floatFromInt(i / 100 % 12)) + frac);
        _ = decades;
        const jitter: f64 = 1.0 + rnd.float(f64) * 0.0009;
        const x = std.math.pow(f64, 10.0, dec) * jitter;
        if (!(x > 0)) continue;

        const xb: u32 = @bitCast(@as(f32, @floatCast(x)));
        if (!(ffast.toF(xb) > 0)) continue;
        const c = relErr(x, ffast.rsqrt(xb));
        const r = relErr(x, ffast.rsqrtRefined(xb));
        if (c.rel > cheap_worst) {
            cheap_worst = c.rel;
            cheap_at = x;
        }
        if (r.rel > ref_worst) {
            ref_worst = r.rel;
            ref_at = x;
        }
    }

    std.debug.print(
        "RSQRT cheap worst_rel={e:.6} at_x={d:.9} n={d}\n",
        .{ cheap_worst, cheap_at, N },
    );
    std.debug.print(
        "RSQRT refined worst_rel={e:.6} at_x={d:.9} n={d}\n",
        .{ ref_worst, ref_at, N },
    );

    try std.testing.expect(std.math.isFinite(cheap_worst));
    try std.testing.expect(std.math.isFinite(ref_worst));
    // the refined variant must never be worse than the cheap one
    try std.testing.expect(ref_worst <= cheap_worst * 1.0000001);
    // sanity: the cheap path is a real approximation, not garbage
    try std.testing.expect(cheap_worst < 1e-5);
}
