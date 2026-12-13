//! test_mosaic_analytic.zig — the Mosaic module's own gate.
//!
//! NEWLY WRITTEN for Mosaic slice 3 (the old `test_mosaic_analytic.zig`
//! never existed in this repository: `git log --all` has no history for
//! it). It tests what runtime/src/mosaic.zig really does today through its
//! public API: the per-kind bounding radius the pack computes, a sphere hit
//! at its closed-form t, a clean miss, the binning covering the tile the
//! renderer actually hits, and a whole tile render byte-identical on a
//! second call.
//!
//! Run: cd lila_engine/runtime && $ZIG test src/test_mosaic_analytic.zig

const std = @import("std");
const mosaic = @import("mosaic.zig");

const W = 64;
const H = 64;

fn packOne(spec: mosaic.PrimSpec, hot: *[1]mosaic.HotRow, cold: *[1]mosaic.ColdRow) !void {
    const specs = [1]mosaic.PrimSpec{spec};
    try mosaic.buildTable(&specs, hot, cold);
}

test "buildTable: the bounding radius is computed per kind" {
    var hot: [1]mosaic.HotRow = undefined;
    var cold: [1]mosaic.ColdRow = undefined;

    // ellipsoid: rb = max(a,b,c) — the tight support radius
    try packOne(.{ .cz = 5, .qw = 1, .a = 2.0, .b = 1.0, .c = 0.5, .kind = .ellipsoid }, &hot, &cold);
    try std.testing.expectEqual(@as(f32, 2.0), hot[0].rb);

    // box: rb = sqrt(a^2 + b^2 + c^2) (the corner distance)
    try packOne(.{ .cz = 5, .qw = 1, .a = 1.0, .b = 2.0, .c = 3.0, .kind = .box }, &hot, &cold);
    const want_box = @sqrt(@as(f32, 1.0 + 4.0 + 9.0));
    try std.testing.expect(@abs(hot[0].rb - want_box) < 1e-6);

    // capsule: the far end sphere's far pole = max(|z0|,|z1|) + a
    try packOne(.{ .cz = 5, .qw = 1, .a = 0.5, .b = 0.5, .c = 0.5, .z0 = -1.0, .z1 = 2.0, .kind = .capsule }, &hot, &cold);
    try std.testing.expect(@abs(hot[0].rb - 2.5) < 1e-6);

    // a bad spec is refused loudly, never packed
    var hotb: [1]mosaic.HotRow = undefined;
    var coldb: [1]mosaic.ColdRow = undefined;
    try std.testing.expectError(
        error.BadSpec,
        packOne(.{ .cz = 5, .qw = 0, .a = 1, .b = 1, .c = 1, .kind = .ellipsoid }, &hotb, &coldb),
    );
    std.debug.print("MOSAIC rb: ellipsoid=2 box={d:.6} capsule=2.5; zero quat refused\n", .{want_box});
}

fn sphereTable(hot: *[1]mosaic.HotRow, cold: *[1]mosaic.ColdRow) !void {
    try packOne(.{ .cx = 0, .cy = 0, .cz = 5, .qw = 1, .a = 1, .b = 1, .c = 1, .kind = .ellipsoid }, hot, cold);
}

test "renderTile: a sphere at z=5 hits the centre ray at t=4" {
    var hot: [1]mosaic.HotRow = undefined;
    var cold: [1]mosaic.ColdRow = undefined;
    try sphereTable(&hot, &cold);
    const tab = mosaic.PrimTable{ .hot = &hot, .cold = &cold };
    var prep: [1]mosaic.Prep = undefined;
    mosaic.prepFrame(&tab, .{ 0, 0, 0 }, prep[0..1]);

    const cam = mosaic.Camera{ .w = W, .h = H, .ut = 0.72, .vt = 0.72 };
    var out = [_]mosaic.Hit{.{}} ** (W * H);
    const list = [1]u16{0};
    // the centre pixel lies in tile (1,1) for a 64x64 frame and a 32 px tile
    mosaic.renderTile(&tab, prep[0..1], &cam, 1, 1, &list, &out, null);
    const px: usize = (H / 2) * W + (W / 2);
    const hit = out[px];
    try std.testing.expectEqual(@as(u32, 0), hit.id);
    // the pixel centre sits ~0.011 off the axis, so t is 4 + ~1.6e-4
    // tile (1,1)'s top-left pixel sits 0.01125 off the axis on both axes,
    // so the oblique ray enters at 4.00203, not the axial 4.0
    try std.testing.expect(hit.t > 4.0 and hit.t < 4.005);
    // the normal at the front of a sphere points back at the camera (-z)
    try std.testing.expect(hit.nz < -0.9);
    std.debug.print("MOSAIC sphere: centre hit id={d} t={d:.6} nz={d:.3}\n", .{ hit.id, hit.t, hit.nz });
}

test "renderTile: a ray that misses the sphere records no hit" {
    var hot: [1]mosaic.HotRow = undefined;
    var cold: [1]mosaic.ColdRow = undefined;
    try sphereTable(&hot, &cold);
    const tab = mosaic.PrimTable{ .hot = &hot, .cold = &cold };
    var prep: [1]mosaic.Prep = undefined;
    mosaic.prepFrame(&tab, .{ 0, 0, 0 }, prep[0..1]);

    // a small sphere far off axis: the corner ray (u=v=0.72) cannot hit it
    var hot2: [1]mosaic.HotRow = undefined;
    var cold2: [1]mosaic.ColdRow = undefined;
    try packOne(.{ .cx = 2.0, .cy = 2.0, .cz = 5, .qw = 1, .a = 0.2, .b = 0.2, .c = 0.2, .kind = .ellipsoid }, &hot2, &cold2);
    const tab2 = mosaic.PrimTable{ .hot = &hot2, .cold = &cold2 };
    var prep2: [1]mosaic.Prep = undefined;
    mosaic.prepFrame(&tab2, .{ 0, 0, 0 }, prep2[0..1]);

    const cam = mosaic.Camera{ .w = W, .h = H, .ut = 0.72, .vt = 0.72 };
    var out = [_]mosaic.Hit{.{}} ** (W * H);
    const list = [1]u16{0};
    mosaic.renderTile(&tab2, prep2[0..1], &cam, 1, 1, &list, &out, null);
    const px: usize = (H / 2) * W + (W / 2);
    try std.testing.expectEqual(mosaic.NO_HIT, out[px].id);
    try std.testing.expect(out[px].t < 0.0);
    std.debug.print("MOSAIC miss: centre ray id={d} t={d:.3}\n", .{ out[px].id, out[px].t });
}

test "binPrim: the tile list covers the tile the renderer really hits" {
    var hot: [1]mosaic.HotRow = undefined;
    var cold: [1]mosaic.ColdRow = undefined;
    try sphereTable(&hot, &cold);
    const tab = mosaic.PrimTable{ .hot = &hot, .cold = &cold };
    var prep: [1]mosaic.Prep = undefined;
    mosaic.prepFrame(&tab, .{ 0, 0, 0 }, prep[0..1]);

    const cam = mosaic.Camera{ .w = W, .h = H, .ut = 0.72, .vt = 0.72 };
    const ntx = (W + mosaic.MOSAIC_TILE - 1) / mosaic.MOSAIC_TILE;
    const nty = (H + mosaic.MOSAIC_TILE - 1) / mosaic.MOSAIC_TILE;
    const r = mosaic.binPrim(&tab, 0, &cam, .{ 0, 0, 0 }, ntx, nty) orelse {
        // behind-cull would be a bug for an on-screen sphere
        return error.TestUnexpectedResult;
    };
    // find a hit pixel and check its tile is inside the range
    var out = [_]mosaic.Hit{.{}} ** (W * H);
    const list = [1]u16{0};
    var ty: u32 = 0;
    var hit_tx: ?u32 = null;
    var hit_ty: ?u32 = null;
    while (ty < nty) : (ty += 1) {
        var tx: u32 = 0;
        while (tx < ntx) : (tx += 1) {
            mosaic.renderTile(&tab, prep[0..1], &cam, tx, ty, &list, &out, null);
            var y = ty * mosaic.MOSAIC_TILE;
            while (y < @min((ty + 1) * mosaic.MOSAIC_TILE, H)) : (y += 1) {
                var x = tx * mosaic.MOSAIC_TILE;
                while (x < @min((tx + 1) * mosaic.MOSAIC_TILE, W)) : (x += 1) {
                    if (out[y * W + x].id == 0 and hit_tx == null) {
                        hit_tx = tx;
                        hit_ty = ty;
                    }
                }
            }
        }
    }
    try std.testing.expect(hit_tx != null);
    try std.testing.expect(hit_tx.? >= r.tx0 and hit_tx.? <= r.tx1);
    try std.testing.expect(hit_ty.? >= r.ty0 and hit_ty.? <= r.ty1);
    std.debug.print("MOSAIC bins: hit tile ({d},{d}) inside range [{d}..{d}]x[{d}..{d}]\n", .{
        hit_tx.?, hit_ty.?, r.tx0, r.tx1, r.ty0, r.ty1,
    });
}

test "renderTile: a second call is byte-identical (determinism)" {
    var hot: [2]mosaic.HotRow = undefined;
    var cold: [2]mosaic.ColdRow = undefined;
    const specs = [2]mosaic.PrimSpec{
        .{ .cz = 5, .qw = 1, .a = 1, .b = 1, .c = 1, .kind = .ellipsoid },
        .{ .cx = 0.8, .cy = 0.3, .cz = 3, .qw = 1, .a = 0.5, .b = 0.5, .c = 0.5, .kind = .ellipsoid },
    };
    try mosaic.buildTable(&specs, &hot, &cold);
    const tab = mosaic.PrimTable{ .hot = &hot, .cold = &cold };
    var prep: [2]mosaic.Prep = undefined;
    mosaic.prepFrame(&tab, .{ 0, 0, -1 }, prep[0..2]);

    const cam = mosaic.Camera{ .w = W, .h = H, .ut = 0.72, .vt = 0.72 };
    var a = [_]mosaic.Hit{.{}} ** (W * H);
    var b = [_]mosaic.Hit{.{}} ** (W * H);
    const list = [2]u16{ 0, 1 };
    mosaic.renderTile(&tab, prep[0..2], &cam, 1, 1, &list, &a, null);
    mosaic.renderTile(&tab, prep[0..2], &cam, 1, 1, &list, &b, null);
    try std.testing.expectEqualSlices(u8, std.mem.asBytes(&a), std.mem.asBytes(&b));
    std.debug.print("MOSAIC determinism: {d} bytes identical on a second tile render\n", .{@sizeOf(mosaic.Hit) * W * H});
}
