//! Mosaic slice 3 — the clipless homogeneous edge proofs.
//!
//! Stable grep lines:
//!   LINE behind drawn=<n>            (a crossing line draws NOTHING)
//!   LINE normal diffs=<n> lines=1000 (normal lines match clip-first)
//!
//! There is no CPU line rasteriser in this tree (v66 retired it); the two
//! rasterisers under test are line_edge.zig's clipless path and its
//! clip-first reference. The test says so; it does not claim a GPU result.

const std = @import("std");
const le = @import("line_edge.zig");

test "LINE: a line that crosses the camera plane draws nothing" {
    const w: u32 = 64;
    const h: u32 = 64;
    var buf: [64 * 64]u8 = undefined;

    // one end in front (w = 1), one end behind the camera (w = -1)
    const a = le.V3{ .x = 8.0, .y = 8.0, .w = 1.0 };
    const b = le.V3{ .x = 120.0, .y = 120.0, .w = -1.0 };
    const clip = le.rasterClipFirst(a, b, w, h, &buf);
    const drawn = le.rasterClipless(a, b, w, h, &buf);
    std.debug.print("LINE behind drawn={d} clip_first={d}\n", .{ drawn, clip });
    // the clipless path draws NOTHING for it: the sign of w rejects it
    try std.testing.expectEqual(@as(usize, 0), drawn);

    // a second crossing shape: both ends on opposite sides, same verdict
    const c = le.V3{ .x = 64.0, .y = -40.0, .w = 0.75 };
    const d = le.V3{ .x = 64.0, .y = 200.0, .w = -3.0 };
    const drawn2 = le.rasterClipless(c, d, w, h, &buf);
    try std.testing.expectEqual(@as(usize, 0), drawn2);
}

test "LINE: 1,000 random in-front lines match the clip-first path" {
    var prng = std.Random.DefaultPrng.init(0xC11F_2026);
    const rnd = prng.random();

    const w: u32 = 48;
    const h: u32 = 48;
    var bufa: [48 * 48]u8 = undefined;
    var bufb: [48 * 48]u8 = undefined;

    var diffs: usize = 0;
    var lines: usize = 0;
    var total_px: usize = 0;
    while (lines < 1000) : (lines += 1) {
        const ax = rnd.float(f32) * 200.0 - 40.0;
        const ay = rnd.float(f32) * 200.0 - 40.0;
        const bx = rnd.float(f32) * 200.0 - 40.0;
        const by = rnd.float(f32) * 200.0 - 40.0;
        const aw = 0.6 + rnd.float(f32) * 19.4; // strictly in front
        const bw = 0.6 + rnd.float(f32) * 19.4;
        const a = le.V3{ .x = ax, .y = ay, .w = aw };
        const b = le.V3{ .x = bx, .y = by, .w = bw };
        const na = le.rasterClipless(a, b, w, h, &bufa);
        const nb = le.rasterClipFirst(a, b, w, h, &bufb);
        _ = nb;
        total_px += na;
        for (bufa, bufb) |x, y| {
            if (x != y) diffs += 1;
        }
    }
    std.debug.print("LINE normal diffs={d} lines={d} covered_px={d}\n", .{ diffs, lines, total_px });
    try std.testing.expectEqual(@as(usize, 0), diffs);
}
