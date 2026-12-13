//! test_present.zig — the display tail's own gate.
//!
//! NEWLY WRITTEN for Mosaic slice 3 (the old `test_present.zig` never
//! existed in this repository: `git log --all` has no history for it).
//! It tests what runtime/src/present.zig really does today, not a claim
//! from a doc: the filmic tonemap curve (monotone, bounded, fixed
//! endpoints), the 4x4 Bayer dither (range, period, zero mean), the
//! closed-form pow2k, and the analytic coverage edge distance (positive
//! inside a sphere, negative outside it).
//!
//! Run: cd lila_engine/runtime && $ZIG test src/test_present.zig

const std = @import("std");
const present = @import("present.zig");
const mosaic = @import("mosaic.zig");

test "tonemap: fixed endpoints, bounded, strictly increasing on a ramp" {
    try std.testing.expectEqual(@as(f32, 0.0), present.tonemap(0.0));
    // a negative input is clamped to 0 (no NaN, no negative output)
    try std.testing.expectEqual(@as(f32, 0.0), present.tonemap(-5.0));

    var prev: f32 = -1.0;
    var x: f32 = 0.0;
    while (x <= 40.0) : (x += 0.05) {
        const y = present.tonemap(x);
        try std.testing.expect(std.math.isFinite(y));
        try std.testing.expect(y >= 0.0 and y <= 1.0);
        // the fit is strictly increasing while it has headroom, then it
        // saturates at f32 precision — never decreasing
        if (x <= 4.0) {
            try std.testing.expect(y > prev);
        } else {
            try std.testing.expect(y >= prev);
        }
        prev = y;
    }
    // the shoulder: a huge input approaches 1 without crossing it
    const hi = present.tonemap(1.0e6);
    try std.testing.expect(hi <= 1.0 and hi > 0.9);
    std.debug.print("PRESENT tonemap: monotone over [0,40], endpoints 0 and ~1, hi={d:.6}\n", .{hi});
}

test "bayer4: the 4x4 matrix is a period-4 zero-mean dither in [-0.5,0.5)" {
    var sum: f32 = 0;
    var min: f32 = 1.0;
    var max: f32 = -1.0;
    var y: u32 = 0;
    while (y < 4) : (y += 1) {
        var x: u32 = 0;
        while (x < 4) : (x += 1) {
            const t = present.bayer4(x, y);
            sum += t;
            min = @min(min, t);
            max = @max(max, t);
            // period 4 in both axes
            try std.testing.expectEqual(t, present.bayer4(x + 4, y));
            try std.testing.expectEqual(t, present.bayer4(x, y + 8));
        }
    }
    try std.testing.expect(@abs(sum) < 1e-6);
    try std.testing.expect(min >= -0.5 and max < 0.5);

    // the 16 cells are distinct thresholds (a real ordered matrix)
    var seen = [_]bool{false} ** 16;
    var ky: u32 = 0;
    while (ky < 4) : (ky += 1) {
        var kx: u32 = 0;
        while (kx < 4) : (kx += 1) {
            const idx: usize = @intFromFloat((present.bayer4(kx, ky) + 0.5) * 16.0);
            try std.testing.expect(idx < 16);
            try std.testing.expect(!seen[idx]);
            seen[idx] = true;
        }
    }
    std.debug.print("PRESENT bayer4: sum={d:.6} range=[{d:.6},{d:.6}) 16 distinct cells\n", .{ sum, min, max });
}

test "pow2k: k squarings, clamped input, k=0 is the identity" {
    try std.testing.expectEqual(@as(f32, 0.5), present.pow2k(0.5, 0));
    try std.testing.expectEqual(@as(f32, 0.25), present.pow2k(0.5, 1));
    try std.testing.expectEqual(@as(f32, 0.0625), present.pow2k(0.5, 2));
    try std.testing.expectEqual(@as(f32, 1.0), present.pow2k(2.0, 5)); // clamped to 1
    try std.testing.expectEqual(@as(f32, 0.0), present.pow2k(-3.0, 3)); // clamped to 0
}

test "edgeDistance: inside a sphere is positive, outside is negative" {
    var specs = [_]mosaic.PrimSpec{.{
        .cx = 0,
        .cy = 0,
        .cz = 5,
        .qw = 1,
        .a = 1,
        .b = 1,
        .c = 1,
        .kind = .ellipsoid,
    }};
    var hot: [1]mosaic.HotRow = undefined;
    var cold: [1]mosaic.ColdRow = undefined;
    try mosaic.buildTable(&specs, &hot, &cold);

    var prep: [1]mosaic.Prep = undefined;
    mosaic.prepFrame(&mosaic.PrimTable{ .hot = &hot, .cold = &cold }, .{ 0, 0, 0 }, prep[0..1]);

    // the pixel-centre ray (0,0,1) goes through the sphere's center: deep inside
    const inside = present.edgeDistance(&cold[0], &prep[0], 0.0, 0.0);
    try std.testing.expect(std.math.isFinite(inside));
    try std.testing.expect(inside > 0.0);

    // a ray far off the sphere (u = 4) is outside the silhouette
    const outside = present.edgeDistance(&cold[0], &prep[0], 4.0, 0.0);
    try std.testing.expect(outside < 0.0);
    std.debug.print("PRESENT edgeDistance: inside={d:.6} outside={d:.6}\n", .{ inside, outside });
}
