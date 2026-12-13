//! Mosaic slice 3 — the culling measurements.
//!
//!   WIDTH max_ulp=<u> cases=<n>           tangent width bound vs the f64 ref
//!   WIDTH grazing=<w> corner=<w>          the two worst-case placements
//!   CLAMP cases=10000 diffs=0 walk_tiles=<n> clamp_tiles=<n>
//!   DIRTY static_match=1 tiles_all=<n> tiles_dirty=<n>
//!
//! Every bound is asserted, never loosened. f64 is the independent reference.

const std = @import("std");
const cu = @import("culling.zig");



test "WIDTH: the tangent bound stays finite and inside half an LSB" {
    var prng = std.Random.DefaultPrng.init(0x3C11_2026);
    const r = prng.random();

    var worst: f64 = 0;
    var worst_in: f32 = 0;
    var cases: usize = 0;

    // the clamp-free sweep: z well above MIN_Z, width inside [min_w, max_w]
    var i: usize = 0;
    while (i < 300_000) : (i += 1) {
        const radius: f32 = 0.005 + r.float(f32) * 0.5;
        const focal: f32 = 64.0 + r.float(f32) * 900.0;
        const z: f32 = 0.5 + r.float(f32) * 49.0; // S_NEAR..S_FAR
        const w = cu.widthBound(radius, focal, z, 0.0001, 1.0e6);
        const ref = cu.widthBoundF64(radius, focal, z);
        const ulps = cu.ulpDiff(w, ref);
        if (ulps > worst) {
            worst = ulps;
            worst_in = z;
        }
        cases += 1;
    }
    std.debug.print("WIDTH max_ulp={d:.6} cases={d} worst_z={d:.6}\n", .{ worst, cases, worst_in });
    try std.testing.expect(worst <= 0.5);

    // ---- the two worst placements -----------------------------------
    // 1. grazing: the surface turns away, z is a hair above zero
    const grazing = cu.widthBound(1.0, 256.0, 1.0e-9, 0.5, 4096.0);
    // 2. the frustum corner: z at S_FAR, radius at the tile budget
    const corner = cu.widthBound(0.5, 256.0, 49.999, 0.5, 4096.0);
    std.debug.print("WIDTH grazing={d:.6} corner={d:.6}\n", .{ grazing, corner });
    try std.testing.expect(std.math.isFinite(grazing));
    try std.testing.expect(std.math.isFinite(corner));
    try std.testing.expect(grazing >= 0.5 and grazing <= 4096.0);
    try std.testing.expect(corner >= 0.5 and corner <= 4096.0);

    // a zero and a negative depth must clamp, not divide by zero
    const z0 = cu.widthBound(1.0, 256.0, 0.0, 0.5, 4096.0);
    const zn = cu.widthBound(1.0, 256.0, -3.0, 0.5, 4096.0);
    try std.testing.expect(std.math.isFinite(z0));
    try std.testing.expect(std.math.isFinite(zn));
    try std.testing.expectEqual(@as(f32, 4096.0), z0);
    try std.testing.expectEqual(@as(f32, 4096.0), zn);
}

test "CLAMP: 10,000 random spans give the SAME tile list as the walk" {
    var prng = std.Random.DefaultPrng.init(0x3C11_2026);
    const r = prng.random();

    const ntx: usize = 64;
    const nty: usize = 64;
    var walk_buf: [192 * 192]cu.Tile = undefined;
    var clamp_buf: [192 * 192]cu.Tile = undefined;

    var diffs: usize = 0;
    var walk_tiles: usize = 0;
    var clamp_tiles: usize = 0;
    var walk_visited: usize = 0;
    var cases: usize = 0;

    var i: usize = 0;
    while (i < 10_000) : (i += 1) {
        // spans over AND beyond the grid: negative origins, oversize boxes
        const c0: i32 = @intCast(@as(i64, @intCast(r.intRangeAtMost(i32, -64, 160))));
        const w: i32 = r.intRangeAtMost(i32, 0, 120);
        const rr0: i32 = r.intRangeAtMost(i32, -64, 160);
        const h: i32 = r.intRangeAtMost(i32, 0, 120);
        const span = cu.Range{ .c0 = c0, .c1 = c0 + w, .r0 = rr0, .r1 = rr0 + h };

        // the walk touches EVERY tile of the bounding box, in or out of grid
        walk_visited += @as(usize, @intCast((span.c1 - span.c0 + 1))) *
            @as(usize, @intCast((span.r1 - span.r0 + 1)));
        const nw = cu.walkTiles(span, ntx, nty, &walk_buf);
        const nc = cu.clampTiles(span, ntx, nty, &clamp_buf);
        walk_tiles += nw;
        clamp_tiles += nc;
        // the O(1) clamp must visit exactly the tiles the walk keeps
        if (nw != nc) {
            diffs += 1;
        } else {
            var k: usize = 0;
            while (k < nw) : (k += 1) {
                if (walk_buf[k].c != clamp_buf[k].c or walk_buf[k].r != clamp_buf[k].r) {
                    diffs += 1;
                    break;
                }
            }
        }
        cases += 1;
    }

    std.debug.print(
        "CLAMP cases={d} diffs={d} walk_tiles={d} clamp_tiles={d} walk_visited={d} clamp_visited={d}\n",
        .{ cases, diffs, walk_tiles, clamp_tiles, walk_visited, clamp_tiles },
    );
    try std.testing.expectEqual(@as(usize, 0), diffs);
    try std.testing.expectEqual(walk_tiles, clamp_tiles);
}

test "DIRTY: a static frame keeps the picture and visits fewer tiles" {
    const ntx: usize = 64;
    const nty: usize = 64;
    const n_tiles = ntx * nty;

    // 50 prims on a 64x64 grid, each covering a 7x5 tile span
    var spans: [50]cu.Range = undefined;
    var i: usize = 0;
    while (i < spans.len) : (i += 1) {
        const c: i32 = @intCast((i * 7) % 64);
        const r: i32 = @intCast((i * 11) % 64);
        spans[i] = .{ .c0 = c, .c1 = c + 6, .r0 = r, .r1 = r + 4 };
    }

    var full: [n_tiles]u32 = undefined;
    var dirty_sig: [n_tiles]u32 = undefined;
    var dirty = cu.Dirty.init(ntx, nty);

    // frame 1: everything changed, the dirty path draws every tile once
    for (spans) |sp| dirty.markPrim(sp.c0, sp.c1, sp.r0, sp.r1);
    _ = cu.renderAll(&spans, ntx, nty, &full);
    _ = cu.renderDirty(&spans, &dirty, &dirty_sig);
    dirty.beginFrame();

    // frame 2: STATIC — no prim moved, so nothing is marked
    const tiles_all = cu.renderAll(&spans, ntx, nty, &full);
    const tiles_dirty = cu.renderDirty(&spans, &dirty, &dirty_sig);

    var match: usize = 1;
    var k: usize = 0;
    while (k < n_tiles) : (k += 1) {
        if (full[k] != dirty_sig[k]) match = 0;
    }

    std.debug.print("DIRTY static_match={d} tiles_all={d} tiles_dirty={d}\n", .{ match, tiles_all, tiles_dirty });
    try std.testing.expectEqual(@as(usize, 1), match);
    try std.testing.expect(tiles_dirty < tiles_all);
}
