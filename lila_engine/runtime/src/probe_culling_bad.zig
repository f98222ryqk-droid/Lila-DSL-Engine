//! Mosaic slice 3 — the deliberate-corruption probe.
//!
//! The gate runs this FIRST. Each of the three corruptions must be CAUGHT:
//! the probe prints one CORRUPT line per leg and exits 3 only when all three
//! are detected. A clean exit (0) means a leg is vacuous and the gate stops.
//!
//!   1. an UNCLAMPED tangent at a grazing angle (inf / far outside the ref)
//!   2. a one-off COLUMN on the clamp (the tile list grows by a column)
//!   3. a tile FORCED CLEAN after a primitive changed (the picture differs)

const std = @import("std");
const cu = @import("culling.zig");

fn badTangent() bool {
    // the corruption: divide straight through at a grazing angle, no clamp
    const radius: f32 = 1.0;
    const focal: f32 = 256.0;
    // the grazing limit: the surface plane passes through the camera (z == 0)
    const z: f32 = 0.0;
    const w = focal * (radius / z); // no MIN_Z floor, no [min,max] clamp
    const ref = cu.widthBoundF64(radius, focal, z);
    const caught = !std.math.isFinite(w) or cu.ulpDiff(w, ref) > 0.5;
    std.debug.print("CORRUPT tangent width={d} finite={d} caught={d}\n", .{ w, @intFromBool(std.math.isFinite(w)), @intFromBool(caught) });
    return caught;
}

fn badClamp() bool {
    const ntx: usize = 32;
    const nty: usize = 32;
    const span = cu.Range{ .c0 = 2, .c1 = 20, .r0 = -2, .r1 = 35 };
    var exact: [64 * 64]cu.Tile = undefined;
    var off: [64 * 64]cu.Tile = undefined;
    const ne = cu.clampTiles(span, ntx, nty, &exact);
    // the corruption: one column too many on the right edge
    const wide = cu.Range{ .c0 = span.c0, .c1 = span.c1 + 1, .r0 = span.r0, .r1 = span.r1 };
    const no = cu.clampTiles(wide, ntx, nty, &off);
    var differs = ne != no;
    if (!differs) {
        var k: usize = 0;
        while (k < ne) : (k += 1) {
            if (exact[k].c != off[k].c or exact[k].r != off[k].r) {
                differs = true;
                break;
            }
        }
    }
    std.debug.print("CORRUPT clamp exact={d} off_by_one={d} caught={d}\n", .{ ne, no, @intFromBool(differs) });
    return differs;
}

fn badDirty() bool {
    const ntx: usize = 16;
    const nty: usize = 16;
    const n_tiles = ntx * nty;
    var spans = [_]cu.Range{
        .{ .c0 = 2, .c1 = 6, .r0 = 3, .r1 = 8 },
        .{ .c0 = 9, .c1 = 12, .r0 = 1, .r1 = 5 },
    };

    var full: [n_tiles]u32 = undefined;
    var dirty_sig: [n_tiles]u32 = [_]u32{0} ** n_tiles;
    var dirty = cu.Dirty.init(ntx, nty);

    // frame 1: draw everything once so every tile has its signature
    for (spans) |sp| dirty.markPrim(sp.c0, sp.c1, sp.r0, sp.r1);
    _ = cu.renderAll(&spans, ntx, nty, &full);
    _ = cu.renderDirty(&spans, &dirty, &dirty_sig);
    dirty.beginFrame();

    // frame 2: a primitive CHANGES (span 0 moves one tile right) — but the
    // corruption forces the tile clean instead of marking it.
    spans[0] = .{ .c0 = 3, .c1 = 7, .r0 = 3, .r1 = 8 };
    // (no markPrim call — the bug)
    _ = cu.renderAll(&spans, ntx, nty, &full);
    _ = cu.renderDirty(&spans, &dirty, &dirty_sig);

    var match: usize = 1;
    var k: usize = 0;
    while (k < n_tiles) : (k += 1) {
        if (full[k] != dirty_sig[k]) match = 0;
    }
    const caught = match == 0;
    std.debug.print("CORRUPT dirty picture_match={d} caught={d}\n", .{ match, @intFromBool(caught) });
    return caught;
}

pub fn main() !void {
    const a = badTangent();
    const b = badClamp();
    const c = badDirty();
    if (a and b and c) {
        std.debug.print("CORRUPT all three caught\n", .{});
        std.process.exit(3);
    }
    std.debug.print("CORRUPT NOT all caught (tangent={d} clamp={d} dirty={d})\n", .{ @intFromBool(a), @intFromBool(b), @intFromBool(c) });
}
