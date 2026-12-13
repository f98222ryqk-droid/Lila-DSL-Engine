//! Mosaic slice 3 — deliberate-corruption probe (behind-camera sign).
//!
//! The gate runs this FIRST and requires a NON-ZERO exit: flipping the sign
//! of the w reject (accepting a segment whose endpoint is behind the
//! camera) must make the crossing line DRAW pixels. A clean exit means the
//! behind-camera leg is vacuous.
const std = @import("std");
const le = @import("line_edge.zig");

/// The corrupted clipless test: the sign test is inverted, so a segment
/// with one end behind the camera is accepted and its smear is drawn.
fn edgeBad(a: le.V3, b: le.V3, px: f32, py: f32) bool {
    if (!(a.w > le.NEAR_W) and !(b.w > le.NEAR_W)) return false; // flipped
    return le.edgeFn(a, b, px, py) == le.edgeFn(a, b, px, py); // never false
}

pub fn main() !void {
    const w: u32 = 64;
    const h: u32 = 64;
    var buf: [64 * 64]u8 = undefined;
    const a = le.V3{ .x = 8.0, .y = 8.0, .w = 1.0 };
    const b = le.V3{ .x = 120.0, .y = 120.0, .w = -1.0 };

    var drawn: usize = 0;
    var y: u32 = 0;
    while (y < h) : (y += 1) {
        var x: u32 = 0;
        while (x < w) : (x += 1) {
            const px: f32 = @floatFromInt(x);
            const py: f32 = @floatFromInt(y);
            const hit = edgeBad(a, b, px, py) and
                blk: {
                // a naive band that does not guard the projection
                const sax = a.x / a.w;
                const say = a.y / a.w;
                const sbx = b.x / b.w;
                const sby = b.y / b.w;
                const dx = px + 0.5 - sax;
                const dy = py + 0.5 - say;
                const ex = sbx - sax;
                const ey = sby - say;
                const cross = dx * ey - dy * ex;
                break :blk @abs(cross) < 30.0; // a smear across the screen
            };
            buf[@as(usize, y) * w + x] = if (hit) 1 else 0;
            if (hit) drawn += 1;
        }
    }
    std.debug.print("CORRUPT line behind_drawn={d}\n", .{drawn});
    if (drawn == 0) {
        std.debug.print("CORRUPT line NOT DETECTED\n", .{});
        return; // exit 0: vacuous
    }
    std.process.exit(3);
}
