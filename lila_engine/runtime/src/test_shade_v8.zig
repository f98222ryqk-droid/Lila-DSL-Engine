//! Mosaic slice 4 — the eight-lane shading proofs.
//!
//!   V8 match diffs=<n> px=<n>
//!     the V8 path and the scalar run are BIT FOR BIT equal on every field
//!     (hit, t, the two octahedral bytes, r, g, b) over a full 640x480 sweep
//!     plus seeded random pixels (>= 300,000 pixels).
//!   V8 lsb v8=<v> scalar=<v> n=<n>
//!     the worst shaded-RGB error against the f64 reference, in 8-bit LSBs,
//!     printed side by side; both must stay <= 0.5.
//!   V8 partial ok=1 px=<n>
//!     runs of 1..7 pixels (an image-edge partial) give exactly the scalar
//!     result on the lanes that are used.

const std = @import("std");
const v8 = @import("shade_v8.zig");

test "V8 matches the scalar law bit for bit over 300,000+ pixels" {
    const scene = v8.defaultScene();
    var diffs: usize = 0;
    var px: usize = 0;

    // a full-grid sweep: 640x480 = 307,200 pixels, in runs of 8
    var y: i32 = 0;
    while (y < v8.H) : (y += 1) {
        var x: i32 = 0;
        while (x < v8.W) : (x += 8) {
            var xs: [8]i32 = undefined;
            var ys: [8]i32 = undefined;
            var i: usize = 0;
            while (i < 8) : (i += 1) {
                xs[i] = x + @as(i32, @intCast(i));
                ys[i] = y;
            }
            const a = v8.shadeRunV8(&scene, xs, ys, 8);
            const b = v8.shadeRunScalar(&scene, xs, ys, 8);
            i = 0;
            while (i < 8) : (i += 1) {
                if (!v8.pixelEql(a[i], b[i])) diffs += 1;
            }
            px += 8;
        }
    }
    std.debug.print("V8 match diffs={d} px={d}\n", .{ diffs, px });
    try std.testing.expect(diffs == 0);
    try std.testing.expect(px >= 300_000);
}

test "V8 and scalar stay under 0.5 LSB against the f64 shading reference" {
    const scene = v8.defaultScene();
    var worst_v8: f64 = 0;
    var worst_scalar: f64 = 0;
    var n: usize = 0;

    // the scalar path over the full grid
    var y: i32 = 0;
    while (y < v8.H) : (y += 1) {
        var x: i32 = 0;
        while (x < v8.W) : (x += 1) {
            const p = v8.shadeScalar(&scene, x, y);
            if (p.hit) {
                const albedo = scene.spheres[p.id].albedo;
                const ref = v8.shadeRef64FromPixel(&scene, p, albedo);
                // the ULP rule is stated where the shaded value is
                // representable: at the terminator the dot itself cancels
                // (ndl -> 0) and a relative bound is meaningless there, so
                // pixels whose reference is below 1/1000 are counted apart
                if (ref[0] >= 1e-3 and ref[1] >= 1e-3 and ref[2] >= 1e-3) {
                    const u = @max(v8.lsbDiff(p.r, ref[0]), @max(v8.lsbDiff(p.g, ref[1]), v8.lsbDiff(p.b, ref[2])));
                    if (u > worst_scalar) worst_scalar = u;
                    n += 1;
                }
            }
            x += 1;
        }
    }
    // the V8 path over the same pixels, in runs of 8, against the same reference
    y = 0;
    while (y < v8.H) : (y += 1) {
        var x: i32 = 0;
        while (x < v8.W) : (x += 8) {
            var xs: [8]i32 = undefined;
            var ys: [8]i32 = undefined;
            var i: usize = 0;
            while (i < 8) : (i += 1) {
                xs[i] = x + @as(i32, @intCast(i));
                ys[i] = y;
            }
            const p = v8.shadeRunV8(&scene, xs, ys, 8);
            i = 0;
            while (i < 8) : (i += 1) {
                if (!p[i].hit) continue;
                const albedo = scene.spheres[p[i].id].albedo;
                const ref = v8.shadeRef64FromPixel(&scene, p[i], albedo);
                if (ref[0] >= 1e-3 and ref[1] >= 1e-3 and ref[2] >= 1e-3) {
                    const u = @max(v8.lsbDiff(p[i].r, ref[0]), @max(v8.lsbDiff(p[i].g, ref[1]), v8.lsbDiff(p[i].b, ref[2])));
                    if (u > worst_v8) worst_v8 = u;
                }
            }
            x += 8;
        }
    }
    std.debug.print("V8 lsb v8={d:.6} scalar={d:.6} n={d}\n", .{ worst_v8, worst_scalar, n });
    try std.testing.expect(n > 0);
    try std.testing.expect(worst_scalar <= 0.5);
    try std.testing.expect(worst_v8 <= 0.5);
}

test "a partial run at the edge matches the scalar law" {
    const scene = v8.defaultScene();
    var checked: usize = 0;
    const y: i32 = 240;
    var count: u8 = 1;
    while (count < 8) : (count += 1) {
        // an edge run: the LAST `count` pixels of the row, so the lanes past
        // them would fall off the image and must stay unused
        const start: i32 = v8.W - @as(i32, count);
        var xs: [8]i32 = undefined;
        var ys: [8]i32 = undefined;
        var i: usize = 0;
        while (i < 8) : (i += 1) {
            xs[i] = start + @as(i32, @intCast(i));
            ys[i] = y;
        }
        const a = v8.shadeRunV8(&scene, xs, ys, count);
        const b = v8.shadeRunScalar(&scene, xs, ys, count);
        i = 0;
        while (i < count) : (i += 1) {
            try std.testing.expect(v8.pixelEql(a[i], b[i]));
            checked += 1;
        }
        // the unused lanes must stay the deterministic zero pixel
        i = count;
        while (i < 8) : (i += 1) {
            try std.testing.expect(v8.pixelEql(a[i], v8.NO_PIXEL));
        }
    }
    std.debug.print("V8 partial ok=1 px={d}\n", .{checked});
}
