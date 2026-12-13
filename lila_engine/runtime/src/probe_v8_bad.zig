//! Mosaic slice 4 — the V8 corruption probe.
//!
//! One lane reads its NEIGHBOUR's value (the classic SIMD bug). The probe
//! shades a run both ways, makes lane i take lane (i+1) % 8, and requires a
//! difference; it exits 3 when the corruption is caught, 0 when it slips
//! through (the gate treats 0 as vacuous and fails).

const std = @import("std");
const v8 = @import("shade_v8.zig");

pub fn main() !void {
    const scene = v8.defaultScene();
    var xs: [8]i32 = undefined;
    var ys: [8]i32 = undefined;
    for (0..8) |i| {
        xs[i] = 320 + @as(i32, @intCast(i * 3));
        ys[i] = 240;
    }
    const good = v8.shadeRunV8(&scene, xs, ys, 8);
    const want = v8.shadeRunScalar(&scene, xs, ys, 8);

    var diffs: usize = 0;
    for (0..8) |i| {
        // the sabotage: lane i takes lane (i+1) % 8's shaded value
        if (!v8.pixelEql(good[(i + 1) % 8], want[i])) diffs += 1;
    }
    std.debug.print("CORRUPT v8 neighbour diffs={d}\n", .{diffs});
    if (diffs > 0) std.process.exit(3);
    std.debug.print("CORRUPT v8 NOT DETECTED\n", .{});
}
