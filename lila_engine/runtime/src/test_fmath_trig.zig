//! Render-overhaul slice 1 — the trig-reduction gate.
//!
//! `fmath.fastSin` / `fastCos` reduce with a 3-part 2*pi Cody-Waite split
//! before the quadrant step, so the f32 subtraction stays exact for the
//! integer multiple. This suite pins the absolute error against the f64
//! reference (`@sin` / `@cos` on the f64 value) at four ranges, including
//! the two the brief names: 5,000 rad and 10,000 rad.

const std = @import("std");
const fmath = @import("fmath.zig");

/// One scan over [-limit, limit], `n` samples; returns the worst absolute
/// error of each function.
fn scan(limit: f64, n: usize) struct { sin: f64, cos: f64 } {
    var ms: f64 = 0;
    var mc: f64 = 0;
    var i: usize = 0;
    while (i < n) : (i += 1) {
        const t = @as(f64, @floatFromInt(i)) / @as(f64, @floatFromInt(n));
        const x32: f32 = @floatCast((t * 2.0 - 1.0) * limit);
        const x: f64 = x32;
        ms = @max(ms, @abs(@as(f64, fmath.fastSin(x32)) - @sin(x)));
        mc = @max(mc, @abs(@as(f64, fmath.fastCos(x32)) - @cos(x)));
    }
    return .{ .sin = ms, .cos = mc };
}

test "fastSin/fastCos stay below 1e-6 out to 10,000 radians" {
    const limits = [_]f64{ 2.0 * std.math.pi, 200.0, 5000.0, 10000.0 };
    for (limits) |lim| {
        const e = scan(lim, 200_000);
        std.debug.print("|x|<={d}: sin {e:.4} cos {e:.4}\n", .{ lim, e.sin, e.cos });
        try std.testing.expect(e.sin <= fmath.TRIG_LIMIT);
        try std.testing.expect(e.cos <= fmath.TRIG_LIMIT);
    }
}

test "the reduced values agree across the quadrant seams" {
    // 2*pi*k and (2*pi*k + pi/2) exercise the seam the reduction rounds at.
    const twopi: f64 = 2.0 * std.math.pi;
    var k: i32 = -1591;
    while (k <= 1591) : (k += 1) {
        const base: f32 = @floatCast(@as(f64, @floatFromInt(k)) * twopi);
        const quarter: f32 = @floatCast(@as(f64, @floatFromInt(k)) * twopi + std.math.pi / 2.0);
        // the reference is the f64 sine of the f32 INPUT — near 10,000 rad
        // that input itself differs from 2*pi*k by up to one f32 ulp.
        const b: f64 = base;
        const q: f64 = quarter;
        try std.testing.expect(@abs(@as(f64, fmath.fastSin(base)) - @sin(b)) <= fmath.TRIG_LIMIT);
        try std.testing.expect(@abs(@as(f64, fmath.fastCos(quarter)) - @cos(q)) <= fmath.TRIG_LIMIT);
    }
}
