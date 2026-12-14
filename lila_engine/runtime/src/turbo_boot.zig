//! ============================================================================
//! turbo_boot.zig — turbo_rush's Mosaic boot (slice 3a: the MODERN plane).
//! ============================================================================
//!
//! SLICE 3A REPLACES THE FLAT-DISC STAND-IN. The game draws its world with
//! `draw3dit` mesh calls (road slabs, ramps, cars, coins, trees). The mesh draw
//! list (`drawlist.zig`) captures every one of those calls with its MODEL
//! TRANSLATE (Q24.8), its yaw, its colour and the camera used at draw time.
//! That list is the scene: each instance becomes one 64-byte Mosaic `box` row
//! (an AABB of that mesh's own vertex array, rotated by its yaw), and the rows
//! are solved by the MODERN plane that `lilac render` emitted
//! (`turbo_rush_render.zig`, generated — never hand-edited):
//!
//!   for each 32x32 tile, for each row, eight rays in flight (mqKernel8)
//!     -> the nearest hit's t, id, normal and colour per pixel
//!     -> flat shading (lambert on the sun, fog, ACES tonemap)
//!
//! There is no disc prim on this path and no pass-through pixel. The old route
//! is refused by name (`legacyRemoved`).

const std = @import("std");
const c = @import("core.zig");
const dl = @import("drawlist.zig");
const gen = @import("turbo_rush_render.zig");

pub const BOOT_LINE = "boot: Mosaic modern plane — turbo_rush (3D mesh rows, no pass-through, no discs)";

/// The named refusal for the removed route. Never a silent fallback.
pub fn legacyRemoved() noreturn {
    std.debug.print(
        "E_LEGACY_PATH_REMOVED: turbo_rush boots through Mosaic only; the old pass-through renderer was removed\n",
        .{},
    );
    std.process.exit(2);
}

pub fn isTurboCart(path: []const u8) bool {
    if (std.mem.indexOf(u8, path, "turbo_rush") == null) return false;
    // this cart's world is plain draw3d calls: turn their capture ON, so the
    // mesh list holds the real instances (never hashed, never in c.mem)
    dl.capture_plain = true;
    return true;
}

/// The gate's corruption lever: with this set the modern caller reports NO hit
/// for every ray, so the frame must come out as pure sky. The gate proves its
/// blank-frame check by requiring this run to FAIL that check.
pub var corrupt_no_hits: bool = false;

/// Counters for the gate: rows built this frame and hits kept.
pub var last_rows: u32 = 0;
pub var last_hits: u32 = 0;
pub var last_boxes: u32 = 0;

const MAX_ROWS: usize = 1024;
const AABB_CACHE: usize = 64;

var rows: [MAX_ROWS]gen.MqRow = undefined;
var aabb: [AABB_CACHE][6]f32 = undefined;
var aabb_ok: [AABB_CACHE]bool = [_]bool{false} ** AABB_CACHE;

const SKY = [3]f32{ 0.62, 0.86, 0.97 };
const SUN = [3]f32{ 0.41, -0.5, 0.74 };

fn q88(v: i32) f32 {
    return @as(f32, @floatFromInt(v)) * (1.0 / 256.0);
}

fn meshAabbOf(v_arr: u16) ?[6]f32 {
    if (v_arr >= AABB_CACHE or v_arr >= c.n_arrs) return null;
    if (aabb_ok[v_arr]) return aabb[v_arr];
    const base = c.arr_base[v_arr];
    const nv = c.arr_cap[v_arr] / 3;
    if (nv == 0) return null;
    var mn = [3]f32{ 1e30, 1e30, 1e30 };
    var mx = [3]f32{ -1e30, -1e30, -1e30 };
    var i: u32 = 0;
    while (i < nv) : (i += 1) {
        const x = q88(@bitCast(c.rd32(base + i * 12)));
        const y = q88(@bitCast(c.rd32(base + i * 12 + 4)));
        const z = q88(@bitCast(c.rd32(base + i * 12 + 8)));
        if (x < mn[0]) mn[0] = x;
        if (y < mn[1]) mn[1] = y;
        if (z < mn[2]) mn[2] = z;
        if (x > mx[0]) mx[0] = x;
        if (y > mx[1]) mx[1] = y;
        if (z > mx[2]) mx[2] = z;
    }
    if (mx[0] <= mn[0] or mx[1] <= mn[1] or mx[2] <= mn[2]) return null;
    aabb[v_arr] = .{ mn[0], mn[1], mn[2], mx[0], mx[1], mx[2] };
    aabb_ok[v_arr] = true;
    return aabb[v_arr];
}

/// Build the frame's 64-byte rows from the mesh draw list. Returns the count.
fn buildRows() u32 {
    const n = dl.meshCount();
    if (n == 0) return 0;
    const inst = dl.meshRawPtr();
    var nr: u32 = 0;
    var i: u32 = 0;
    while (i < n and nr < MAX_ROWS) : (i += 1) {
        const mi = inst[i];
        const bb = meshAabbOf(mi.v_arr) orelse continue;
        const lc = [3]f32{
            (bb[0] + bb[3]) * 0.5,
            (bb[1] + bb[4]) * 0.5,
            (bb[2] + bb[5]) * 0.5,
        };
        const lh = [3]f32{
            (bb[3] - bb[0]) * 0.5,
            (bb[4] - bb[1]) * 0.5,
            (bb[5] - bb[2]) * 0.5,
        };
        // the model yaw (12-bit angle): fold it into the extents, so the row
        // is an axis-aligned box that CONTAINS the rotated one
        const ang = @as(i32, mi.yaw & 0x0FFF);
        const sa = q88(c.sinA(ang));
        const ca = q88(c.cosA(ang));
        const asa = @abs(sa);
        const aca = @abs(ca);
        const hx = aca * lh[0] + asa * lh[1];
        const hy = asa * lh[0] + aca * lh[1];
        const hz = lh[2];
        if (!(hx > 1e-4) or !(hy > 1e-4) or !(hz > 1e-4)) continue;
        const cx = q88(mi.mx) + ca * lc[0] - sa * lc[1];
        const cy = q88(mi.my) + sa * lc[0] + ca * lc[1];
        const cz = q88(mi.mz) + lc[2];
        const r = @sqrt(hx * hx + hy * hy + hz * hz);
        const row = gen.MqRow{
            .cx = cx,
            .cy = cy,
            .cz = cz,
            .r = r,
            .rgba = mi.rgba,
            .token = 1,
            .kind = 2, // box
            .flags = 0,
            .qx = 0,
            .qy = 0,
            .qz = 0,
            .qw = 1,
            .p0 = 1.0 / (hx * hx),
            .p1 = 1.0 / (hy * hy),
            .p2 = 1.0 / (hz * hz),
            .p3 = 0,
            ._reserved = [_]u8{0} ** 8,
        };
        rows[nr] = row;
        nr += 1;
    }
    return nr;
}

fn aces(x_in: f32) f32 {
    const x = @max(x_in, 0.0);
    const num = x * (2.51 * x + 0.03);
    const den = x * (2.43 * x + 0.59) + 0.14;
    return @min(@max(num / den, 0.0), 1.0);
}

/// One frame through the MODERN plane. `out` is w*h*4 RGBA. Returns the row
/// count, or 0 when the scene is empty (the caller reports it loudly).
pub fn renderFrame(_: std.mem.Allocator, w: u32, h: u32, out: []u8) !u32 {
    const nr = buildRows();
    last_rows = nr;
    last_boxes = nr; // every row of the 3D scene is a box (no disc exists)
    last_hits = 0;
    if (nr == 0) return 0;

    // the camera: the game's own camera, as baked into every instance
    const inst = dl.meshRawPtr();
    const mi = inst[0];
    const cam = [3]f32{ q88(mi.camx), q88(mi.camy), q88(mi.camz) };
    const vyaw = q88(c.sinA(mi.camyaw));
    const cyaw = q88(c.cosA(mi.camyaw));
    const vpitch = q88(c.sinA(mi.campitch));
    const cpitch = q88(c.cosA(mi.campitch));
    const fwd = [3]f32{ vyaw * cpitch, cyaw * cpitch, vpitch };
    const right = [3]f32{ cyaw, -vyaw, 0.0 };
    const up = [3]f32{ -vyaw * vpitch, -cyaw * vpitch, cpitch };
    const aspect = @as(f32, @floatFromInt(h)) / @as(f32, @floatFromInt(w));
    const tan_hw: f32 = 1.0; // ~90 degrees across
    const tan_hh: f32 = tan_hw * aspect;

    var words: [gen.MQ_OUT_WORDS]u32 = undefined;
    var tx: u32 = 0;
    const ntx = (w + 31) / 32;
    const nty = (h + 31) / 32;
    while (tx < ntx) : (tx += 1) {
        var ty: u32 = 0;
        while (ty < nty) : (ty += 1) {
            // one row per step: the EIGHT LANES are eight pixels ACROSS
            var ly: u32 = 0;
            while (ly < 32) : (ly += 1) {
                const y = ty * 32 + ly;
                if (y >= h) break;
                const v = (1.0 - 2.0 * (@as(f32, @floatFromInt(y)) + 0.5) / @as(f32, @floatFromInt(h))) * tan_hh;
                var lx: u32 = 0;
                while (lx < 32) : (lx += 8) {
                    const x0 = tx * 32 + lx;
                    if (x0 >= w) break;
                    var dirs: [gen.MQ_LANES][3]f32 = undefined;
                    var lane: usize = 0;
                    while (lane < gen.MQ_LANES) : (lane += 1) {
                        const x = @min(x0 + @as(u32, @intCast(lane)), w - 1);
                        const u = (2.0 * (@as(f32, @floatFromInt(x)) + 0.5) / @as(f32, @floatFromInt(w)) - 1.0) * tan_hw;
                        var d = [3]f32{
                            fwd[0] + right[0] * u + up[0] * v,
                            fwd[1] + right[1] * u + up[1] * v,
                            fwd[2] + right[2] * u + up[2] * v,
                        };
                        const len = @sqrt(d[0] * d[0] + d[1] * d[1] + d[2] * d[2]);
                        d[0] /= len;
                        d[1] /= len;
                        d[2] /= len;
                        dirs[lane] = d;
                    }
                    // the nearest hit per lane over every row
                    var bt: [gen.MQ_LANES]f32 = undefined;
                    var bid: [gen.MQ_LANES]u32 = undefined;
                    var bn: [gen.MQ_LANES][3]f32 = undefined;
                    var bc: [gen.MQ_LANES]u32 = undefined;
                    var l2: usize = 0;
                    while (l2 < gen.MQ_LANES) : (l2 += 1) {
                        bt[l2] = 1e30;
                        bid[l2] = 0xFFFFFFFF;
                        bn[l2] = .{ 0, 0, 1 };
                        bc[l2] = 0xFF000000;
                    }
                    var ri: u32 = 0;
                    while (ri < nr) : (ri += 1) {
                        gen.mqKernel8(&rows[ri], cam, dirs, &words);
                        l2 = 0;
                        while (l2 < gen.MQ_LANES) : (l2 += 1) {
                            const o = l2 * gen.MQ_WORDS_PER_LANE;
                            const t: f32 = @bitCast(words[o + 0]);
                            const id = words[o + 1];
                            if (id == 0xFFFFFFFF) continue;
                            if (corrupt_no_hits) continue;
                            if (t > 0.0 and t < bt[l2]) {
                                bt[l2] = t;
                                bid[l2] = id;
                                bn[l2] = .{ @bitCast(words[o + 2]), @bitCast(words[o + 3]), @bitCast(words[o + 4]) };
                                bc[l2] = words[o + 5];
                            }
                        }
                    }
                    // shade the eight lanes
                    l2 = 0;
                    while (l2 < gen.MQ_LANES) : (l2 += 1) {
                        const x = x0 + @as(u32, @intCast(l2));
                        if (x >= w) break;
                        const o = (@as(usize, y) * w + x) * 4;
                        if (bid[l2] == 0xFFFFFFFF) {
                            // sky: a vertical gradient, no scene term
                            const vv = @as(f32, @floatFromInt(y)) / @as(f32, @floatFromInt(h));
                            out[o + 0] = @intFromFloat(255.0 * aces(SKY[0] * (1.15 - 0.25 * vv)));
                            out[o + 1] = @intFromFloat(255.0 * aces(SKY[1] * (1.15 - 0.25 * vv)));
                            out[o + 2] = @intFromFloat(255.0 * aces(SKY[2] * (1.15 - 0.25 * vv)));
                            out[o + 3] = 255;
                            continue;
                        }
                        last_hits += 1;
                        const col = bc[l2];
                        const alb = [3]f32{
                            @as(f32, @floatFromInt((col >> 24) & 0xFF)) / 255.0,
                            @as(f32, @floatFromInt((col >> 16) & 0xFF)) / 255.0,
                            @as(f32, @floatFromInt((col >> 8) & 0xFF)) / 255.0,
                        };
                        const n = bn[l2];
                        const ndl = @max(0.0, n[0] * SUN[0] + n[1] * SUN[1] + n[2] * SUN[2]);
                        const k = 0.42 + 0.58 * ndl;
                        // fog to the sky colour with the game's own range
                        var f = (bt[l2] - 130.0) / (470.0 - 130.0);
                        f = @min(@max(f, 0.0), 1.0);
                        var r = alb[0] * k;
                        var g = alb[1] * k;
                        var b = alb[2] * k;
                        r = r + (SKY[0] - r) * f;
                        g = g + (SKY[1] - g) * f;
                        b = b + (SKY[2] - b) * f;
                        out[o + 0] = @intFromFloat(255.0 * aces(r));
                        out[o + 1] = @intFromFloat(255.0 * aces(g));
                        out[o + 2] = @intFromFloat(255.0 * aces(b));
                        out[o + 3] = 255;
                    }
                }
            }
        }
    }
    return nr;
}
