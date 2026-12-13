//! ============================================================================
//! turbo_boot.zig — turbo_rush's Mosaic boot (slice 6).
//! ============================================================================
//!
//! turbo_rush draws with sprite calls (a 14-byte vertex stream plus a draw
//! list of sprite instances). It has no host-authored analytic plane, so the
//! old runner tail fell back to the CPU pass-through: paint each sprite quad
//! straight into the framebuffer. For this cart that route is GONE.
//!
//! THE MOSAIC PATH, and what it is honestly:
//!   each sprite instance becomes ONE flat analytic DISC prim, on a plane at
//!   camera z = 1, with its own rgba as albedo and a radius from its own
//!   vertex bbox times the instance scale. The plane is packed by the bridge
//!   (`lila_mosaic.build`), solved by `mosaic`, and shaded by `present`.
//!   Textures, per-vertex colours and mesh triangles are NOT represented —
//!   the picture is an analytic stand-in (flat discs). It draws without a
//!   single pass-through pixel; it is not the old picture.
//!
//! The old path is not a fallback: `legacyRemoved()` is the named refusal.

const std = @import("std");
const c = @import("core.zig");
const mosaic = @import("mosaic.zig");
const mb = @import("lila_mosaic.zig");
const present = @import("present.zig");
const dl = @import("drawlist.zig");
const ho = @import("hostopt.zig");

pub const BOOT_LINE = "boot: Mosaic analytic path — turbo_rush (sprite discs + glows, no pass-through)";

/// The named refusal for the removed route. Never a silent fallback.
pub fn legacyRemoved() noreturn {
    std.debug.print(
        "E_LEGACY_PATH_REMOVED: turbo_rush boots through Mosaic only; the old pass-through renderer was removed\n",
        .{},
    );
    std.process.exit(2);
}

pub fn isTurboCart(path: []const u8) bool {
    return std.mem.indexOf(u8, path, "turbo_rush") != null;
}

/// Build the frame's analytic plane from the sprite instances. Returns the
/// prim count; 0 means nothing was drawn (the caller reports it loudly).
/// Colors are decoded the same way the presentation tail decodes a row.
pub fn buildPlane(w: u32, h: u32) u32 {
    const n_inst: u32 = dl.count();
    if (n_inst == 0) return 0;
    var specs: [mosaic.MOSAIC_MAX_PRIMS]mosaic.PrimSpec = undefined;
    const ut: f32 = 1.0;
    const vt: f32 = @as(f32, @floatFromInt(h)) / @as(f32, @floatFromInt(w));
    const per_px_u: f32 = (2.0 * ut) / @as(f32, @floatFromInt(w));
    const inst = dl.rawPtr();
    var n: u32 = 0;
    var i: u32 = 0;
    while (i < n_inst and n < mosaic.MOSAIC_MAX_PRIMS) : (i += 1) {
        const di = inst[i];
        const nv = ho.spriteVertCount(di.sprite);
        const vp = ho.spriteVerts(di.sprite);
        if (nv <= 0 or vp == null) continue;
        const verts = vp.?;
        var minx: i32 = 0x7FFFFFFF;
        var maxx: i32 = -0x7FFFFFFF;
        var miny: i32 = 0x7FFFFFFF;
        var maxy: i32 = -0x7FFFFFFF;
        var k: i32 = 0;
        while (k < nv) : (k += 1) {
            const o: usize = @as(usize, @intCast(k)) * 14;
            const px: i32 = @as(i16, @bitCast(@as(u16, verts[o]) | (@as(u16, verts[o + 1]) << 8)));
            const py: i32 = @as(i16, @bitCast(@as(u16, verts[o + 2]) | (@as(u16, verts[o + 3]) << 8)));
            minx = @min(minx, px);
            maxx = @max(maxx, px);
            miny = @min(miny, py);
            maxy = @max(maxy, py);
        }
        if (maxx <= minx or maxy <= miny) continue;
        const sc: f32 = @as(f32, @floatFromInt(di.scale)) / 256.0;
        // the quad's centre in screen pixels (its origin is the sprite's
        // own bbox origin, exactly like the old overlay's walk)
        const cx_px = @as(f32, @floatFromInt(di.bx >> 8)) + @as(f32, @floatFromInt(minx + maxx)) * 0.5 * sc;
        const cy_px = @as(f32, @floatFromInt(di.by >> 8)) + @as(f32, @floatFromInt(miny + maxy)) * 0.5 * sc;
        const u = (2.0 * cx_px / @as(f32, @floatFromInt(w)) - 1.0) * ut;
        const v = (1.0 - 2.0 * cy_px / @as(f32, @floatFromInt(h))) * vt;
        const half_w = 0.5 * @as(f32, @floatFromInt(maxx - minx)) * sc * per_px_u;
        const half_h = 0.5 * @as(f32, @floatFromInt(maxy - miny)) * sc * (per_px_u * @as(f32, @floatFromInt(w)) / @as(f32, @floatFromInt(h)));
        if (!(half_w > 1e-5) or !(half_h > 1e-5)) continue;
        specs[n] = .{
            .cx = u,
            .cy = v,
            .cz = 1.0,
            .a = half_w,
            .b = half_h,
            .c = 1.0,
            .z0 = 0.0,
            .z1 = 0.0,
            .kind = .disc,
            .rgba = di.rgba,
        };
        n += 1;
    }
    if (n == 0) return 0;
    const rc = mb.build(&specs, n);
    if (rc != 0) {
        std.debug.print("turbo: Mosaic build refused the plane (rc={d}) — no fallback\n", .{rc});
        return 0;
    }
    return n;
}

/// One frame through Mosaic: build from the draw list, solve, present.
/// `out` is w*h*4 RGBA. Returns the prim count, or 0 when nothing drew.
pub fn renderFrame(alloc: std.mem.Allocator, w: u32, h: u32, out: []u8) !u32 {
    const n = buildPlane(w, h);
    if (n == 0) return 0;
    const cam = mosaic.Camera{ .w = w, .h = h, .ut = 1.0, .vt = @as(f32, @floatFromInt(h)) / @as(f32, @floatFromInt(w)) };
    const marks = mb.frame(w, h, cam.ut, cam.vt, 0, 0, 0);
    if (marks < 0) {
        std.debug.print("turbo: Mosaic frame refused (rc={d}) — no fallback\n", .{marks});
        return 0;
    }
    var ntx: u32 = 0;
    var nty: u32 = 0;
    mb.tiles(&ntx, &nty);
    const cold = mb.coldPtr().?[0..mb.count()];
    const prep = mb.prepPtr().?[0..mb.count()];
    const q = @import("mosaic.zig");
    const hits = try alloc.alloc(q.Hit, @as(usize, w) * h);
    @memset(hits, .{});
    var ty: u32 = 0;
    while (ty < nty) : (ty += 1) {
        var tx: u32 = 0;
        while (tx < ntx) : (tx += 1) {
            var tile: [1024]q.Hit = undefined;
            const rows = mb.renderTile(tx, ty, &tile, 1024, null);
            if (rows <= 0) continue;
            const px0 = tx * 32;
            const py0 = ty * 32;
            const npx = @min(32, w - px0);
            const npy = @min(32, h - py0);
            var r: u32 = 0;
            while (r < npy) : (r += 1) {
                var cc: u32 = 0;
                while (cc < npx) : (cc += 1) {
                    hits[(@as(usize, py0 + r)) * w + (px0 + cc)] = tile[r * npx + cc];
                }
            }
        }
    }
    var st = present.defaults();
    st.dither = true;
    present.frame(hits, cold, prep, &cam, &st, out);
    return n;
}
