//! Slice 11 draw path A: nearest-hit raycaster for baked triangle meshes,
//! mixed with the drawq analytic sphere/box rows. Only runs when the frame
//! carries a DRAWQ_TMESH row (kind 5, flags 0x80), so old carts keep their
//! exact path and golden hashes.
const std = @import("std");
const c = @import("core.zig");
const plane = @import("drawq_plane.zig");
const gmesh = @import("gltfmesh.zig");

pub var last_mesh_tris: u32 = 0;
pub var last_mesh_pixels: u32 = 0;
pub var last_analytic_pixels: u32 = 0;
pub var last_quads: u32 = 0;
pub var last_quad_px: u32 = 0;

pub fn active() bool {
    if (comptime !@import("engine_config.zig").MESH_DRAW) return false;
    if (plane.rowBytes() != 64) return false;
    const ns = plane.slotCount_all();
    var s: u32 = 0;
    while (s < ns) : (s += 1) {
        const nr = plane.slotCount(s);
        var i: u32 = 0;
        while (i < nr) : (i += 1) {
            const r = plane.row64At(s, i) orelse continue;
            if (r.flags == 0x80 or r.flags == 0x81) return true;
            if (comptime @import("engine_config.zig").LIGHTS) { if (r.flags == 0x82 or r.flags == 0x83 or r.flags == 0x84) return true; }
        }
    }
    return false;
}

pub const V3 = struct { x: f32, y: f32, z: f32 };
pub inline fn sub(a: V3, b: V3) V3 { return .{ .x = a.x - b.x, .y = a.y - b.y, .z = a.z - b.z }; }
pub inline fn cross(a: V3, b: V3) V3 { return .{ .x = a.y * b.z - a.z * b.y, .y = a.z * b.x - a.x * b.z, .z = a.x * b.y - a.y * b.x }; }
pub inline fn dot(a: V3, b: V3) f32 { return a.x * b.x + a.y * b.y + a.z * b.z; }
pub inline fn norm(a: V3) V3 { const l = @sqrt(dot(a, a)); return if (l > 0) .{ .x = a.x / l, .y = a.y / l, .z = a.z / l } else .{ .x = 0, .y = 0, .z = 1 }; }

/// B1: the Euler basis, precomputed once per row. The WGSL twin takes the
/// same six numbers, so sin/cos stay on the host side of the parity law.
pub const Rot = struct { c0: f32, s0: f32, c1: f32, s1: f32, c2: f32, s2: f32 };
pub fn rotFromAngles(ax: f32, ay: f32, az: f32) Rot {
    return .{ .c0 = @cos(ax), .s0 = @sin(ax), .c1 = @cos(ay), .s1 = @sin(ay), .c2 = @cos(az), .s2 = @sin(az) };
}
/// R = Rz * Ry * Rx (fixed-axis XYZ), then translate. The only operations are
/// mul/add, so the WGSL twin reproduces these bits exactly.
pub fn xformRot(p: [3]f32, t: [3]f32, r: Rot) V3 {
    var x = p[0]; var y = p[1]; var z = p[2];
    const y1 = y * r.c0 - z * r.s0; const z1 = y * r.s0 + z * r.c0; y = y1; z = z1;
    const x2 = x * r.c1 + z * r.s1; const z2 = -x * r.s1 + z * r.c1; x = x2; z = z2;
    const x3 = x * r.c2 - y * r.s2; const y3 = x * r.s2 + y * r.c2;
    return .{ .x = x3 + t[0], .y = y3 + t[1], .z = z + t[2] };
}

fn xform(p: [3]f32, t: [3]f32, ax: f32, ay: f32, az: f32) V3 {
    return xformRot(p, t, rotFromAngles(ax, ay, az));
}

fn hitSphere(o: V3, d: V3, cen: V3, r: f32) f32 {
    const m = sub(o, cen);
    const b = dot(m, d); const cc = dot(m, m) - r * r;
    const h = b * b - cc;
    if (h < 0) return -1;
    const t = -b - @sqrt(h);
    return if (t > 1e-4) t else -1;
}

fn hitBox(o: V3, d: V3, cen: V3, h: V3) f32 {
    var tmin: f32 = 1e-4; var tmax: f32 = 1e30;
    const os = [3]f32{ o.x - cen.x, o.y - cen.y, o.z - cen.z };
    const ds = [3]f32{ d.x, d.y, d.z };
    const hs = [3]f32{ h.x, h.y, h.z };
    var a: usize = 0;
    while (a < 3) : (a += 1) {
        if (@abs(ds[a]) < 1e-8) {
            if (@abs(os[a]) > hs[a]) return -1;
        } else {
            var t1 = (-hs[a] - os[a]) / ds[a];
            var t2 = (hs[a] - os[a]) / ds[a];
            if (t1 > t2) { const tmp = t1; t1 = t2; t2 = tmp; }
            if (t1 > tmin) tmin = t1;
            if (t2 < tmax) tmax = t2;
            if (tmin > tmax) return -1;
        }
    }
    return if (tmax > 1e-4) tmin else -1;
}

pub fn hitTri(o: V3, d: V3, a: V3, b: V3, cc: V3) f32 {
    const e1 = sub(b, a); const e2 = sub(cc, a);
    const p = cross(d, e2);
    const det = dot(e1, p);
    // Back-face cull: only front faces (positive determinant) are drawn.
    if (det <= 1e-8) return -1;
    const inv = 1.0 / det;
    const s = sub(o, a);
    const u = dot(s, p) * inv;
    if (u < 0 or u > 1) return -1;
    const qv = cross(s, e1);
    const v = dot(d, qv) * inv;
    if (v < 0 or u + v > 1) return -1;
    const t = dot(e2, qv) * inv;
    return if (t > 1e-4) t else -1;
}

const Mode = enum { none, mesh, sphere, box };
const Best = struct { t: f32 = 1e30, mode: Mode = .none, color: u32 = 0, shade: f32 = 1, n: V3 = .{ .x = 0, .y = 0, .z = 0 }, lit_ok: bool = false };

pub fn shadeMesh(n: V3) f32 {
    const l = norm(.{ .x = 0.35, .y = 0.55, .z = 0.75 });
    return 0.35 + 0.65 * @max(0.0, @abs(dot(norm(n), l)));
}

const MAX_H: usize = 65 * 65;
pub const Grid = struct {
    loaded: bool = false,
    cols: u32 = 0,
    rows: u32 = 0,
    cell: f32 = 0,
    ox: f32 = 0,
    oy: f32 = 0,
    oz: f32 = 0,
    minh: f32 = 0,
    maxh: f32 = 0,
    heights: [MAX_H]f32 = undefined,
};
var grid: Grid = .{};
inline fn rdArrF(aid: i32, idx: i32) f32 {
    const a: u32 = @as(u32, @bitCast(aid)) & 0xFF;
    return @bitCast(c.rd32(c.arr_base[a] + c.arrIndex(a, idx) * 4));
}
fn loadGrid(aid: i32) *Grid {
    if (grid.loaded) return &grid;
    const cols: i32 = @intFromFloat(rdArrF(aid, 0));
    const rows: i32 = @intFromFloat(rdArrF(aid, 1));
    grid.cols = if (cols > 0) @min(@as(u32, @intCast(cols)), 64) else 0;
    grid.rows = if (rows > 0) @min(@as(u32, @intCast(rows)), 64) else 0;
    grid.cell = rdArrF(aid, 2);
    grid.ox = rdArrF(aid, 3); grid.oy = rdArrF(aid, 4); grid.oz = rdArrF(aid, 5);
    const n = (grid.cols + 1) * (grid.rows + 1);
    var i: usize = 0;
    grid.minh = 1e30; grid.maxh = -1e30;
    while (i < n and i < MAX_H) : (i += 1) {
        grid.heights[i] = rdArrF(aid, @intCast(6 + i)) / 256.0;
        if (grid.heights[i] < grid.minh) grid.minh = grid.heights[i];
        if (grid.heights[i] > grid.maxh) grid.maxh = grid.heights[i];
    }
    grid.loaded = true;
    return &grid;
}
pub fn hitTerrain(g: *const Grid, tx: f32, ty: f32, tz: f32, o: V3, d: V3) f32 {
    if (g.cols == 0 or g.rows == 0) return -1;
    const x0 = g.ox + tx; const z0 = g.oz + tz; const yb = g.oy + ty;
    const x1 = x0 + @as(f32, @floatFromInt(g.cols)) * g.cell;
    const z1 = z0 + @as(f32, @floatFromInt(g.rows)) * g.cell;
    // conservative AABB reject
    var tmin: f32 = 1e-4; var tmax: f32 = 1e30;
    const os = [3]f32{ o.x - x0, o.y - (yb + g.minh), o.z - z0 };
    const ds = [3]f32{ d.x, d.y, d.z };
    const hs = [3]f32{ 0.5 * (x1 - x0), 0.5 * (g.maxh - g.minh), 0.5 * (z1 - z0) };
    const cs = [3]f32{ x0 + hs[0], yb + g.minh + hs[1], z0 + hs[2] };
    _ = os;
    var a: usize = 0;
    while (a < 3) : (a += 1) {
        const oo = (if (a == 0) o.x else if (a == 1) o.y else o.z) - cs[a];
        if (@abs(ds[a]) < 1e-8) {
            if (@abs(oo) > hs[a]) return -1;
        } else {
            var t1 = (-hs[a] - oo) / ds[a];
            var t2 = (hs[a] - oo) / ds[a];
            if (t1 > t2) { const tmp = t1; t1 = t2; t2 = tmp; }
            if (t1 > tmin) tmin = t1;
            if (t2 < tmax) tmax = t2;
            if (tmin > tmax) return -1;
        }
    }
    var best: f32 = 1e30;
    const stride = g.cols + 1;
    var rr: u32 = 0;
    while (rr < g.rows) : (rr += 1) {
        var cc: u32 = 0;
        while (cc < g.cols) : (cc += 1) {
            const xa = x0 + @as(f32, @floatFromInt(cc)) * g.cell;
            const xb = xa + g.cell;
            const za = z0 + @as(f32, @floatFromInt(rr)) * g.cell;
            const zb = za + g.cell;
            const base_i: usize = @as(usize, rr) * stride + cc;
            const h00 = g.heights[base_i]; const h10 = g.heights[base_i + 1];
            const h01 = g.heights[base_i + stride]; const h11 = g.heights[base_i + stride + 1];
            const p00 = V3{ .x = xa, .y = yb + h00, .z = za };
            const p10 = V3{ .x = xb, .y = yb + h10, .z = za };
            const p01 = V3{ .x = xa, .y = yb + h01, .z = zb };
            const p11 = V3{ .x = xb, .y = yb + h11, .z = zb };
            // analytic per-cell normal from the four height samples
            const dhdx = (h10 - h00) / g.cell;
            const dhdz = (h01 - h00) / g.cell;
            const nn = norm(.{ .x = -dhdx, .y = 1.0, .z = -dhdz });
            const sh = 0.45 + 0.55 * @max(0.0, @abs(dot(nn, norm(.{ .x = 0.35, .y = 0.55, .z = 0.75 }))));
            _ = sh;
            var t = hitTri(o, d, p00, p01, p10);
            if (t > 0 and t < best) best = t;
            t = hitTri(o, d, p10, p01, p11);
            if (t > 0 and t < best) best = t;
        }
    }
    return if (best < 1e20) best else -1;
}


const Light = struct { p: V3, fall_q: i64, inten_q: i64, is_spot: bool, aim: V3, inner_q: i64, outer_q: i64 };
var lights: [24]Light = undefined;
var n_lights: u32 = 0;
var has_sun: bool = false;
var sun_aim: V3 = .{ .x = 0, .y = 0, .z = 0 };
var sun_inten_q: i64 = 0;

// One sun shadow map, static, outside c.mem and the hashed 2 MB image.
// Demo scene box: x[-6,6], y[-3,6], z[-2,10] comes from the lights fixtures
// (sphere/box at z=4, terrain around z=1.5..4.7, sun_probes boxes x=-3..3).
const SHADOW_N: u32 = 256;
const SHADOW_HALF: f32 = 8.0;
const SHADOW_CX: f32 = 0.0;
const SHADOW_CY: f32 = 1.5;
const SHADOW_CZ: f32 = 4.0;
const SHADOW_SCALE: f32 = 256.0; // Q8.8 depth units per world unit
const SHADOW_BIAS: i32 = 32; // 32 / 256 = 0.125 world units
var shadow_depth: [SHADOW_N * SHADOW_N]u16 = undefined; // 131072 bytes

// Slice 12b-3: three cascades, uniform fixed 16 m view-depth steps.
// Split rule: 16 m per cascade (c0 [0,16), c1 [16,32), c2 [32,48]).
// Depth is compared in integer Q8.8 camera view-depth units; an exact
// boundary value goes to the farther cascade (``<`` split).
const CASCADE_COUNT: u32 = 3;
const CASCADE_STEP_Q8: i32 = 16 * 256;
const CASCADE_SPLIT0_Q8: i32 = 1 * CASCADE_STEP_Q8;
const CASCADE_SPLIT1_Q8: i32 = 2 * CASCADE_STEP_Q8;
const CASCADE_SPLIT2_Q8: i32 = 3 * CASCADE_STEP_Q8;
const CASCADE_HALF0: f32 = 16.0;
const CASCADE_HALF1: f32 = 32.0;
const CASCADE_HALF2: f32 = 48.0;
const CASCADE_CX: f32 = 0.0;
const CASCADE_CY: f32 = 1.5;
const CASCADE_CZ: f32 = 0.0;
var cascade_depth: [CASCADE_COUNT][SHADOW_N * SHADOW_N]u16 = undefined; // 3 * 131072 = 393216 bytes
var sh_camz: f32 = 0.0;
var sh_right: V3 = .{ .x = 1, .y = 0, .z = 0 };
var sh_up: V3 = .{ .x = 0, .y = 1, .z = 0 };
var sh_fwd: V3 = .{ .x = 0, .y = 0, .z = 1 };
fn sdot(a: V3, b: V3) f32 { return a.x * b.x + a.y * b.y + a.z * b.z; }
fn shadowSetupBasis() void {
    sh_fwd = norm(sun_aim);
    const ref: V3 = if (@abs(sh_fwd.y) > 0.95) .{ .x = 0, .y = 0, .z = 1 } else .{ .x = 0, .y = 1, .z = 0 };
    sh_right = norm(cross(ref, sh_fwd));
    sh_up = cross(sh_fwd, sh_right);
}
fn shadowProject(p: V3, sx: *f32, sy: *f32, dep: *i32) bool {
    const dx = p.x - SHADOW_CX; const dy = p.y - SHADOW_CY; const dz = p.z - SHADOW_CZ;
    const u = sdot(.{ .x = dx, .y = dy, .z = dz }, sh_right);
    const v = sdot(.{ .x = dx, .y = dy, .z = dz }, sh_up);
    const d = sdot(.{ .x = dx, .y = dy, .z = dz }, sh_fwd);
    sx.* = (u + SHADOW_HALF) * (SHADOW_SCALE / (2.0 * SHADOW_HALF));
    sy.* = (v + SHADOW_HALF) * (SHADOW_SCALE / (2.0 * SHADOW_HALF));
    dep.* = @intFromFloat(@max(0.0, @min(65535.0, (d + SHADOW_HALF) * SHADOW_SCALE + 0.5)));
    return u >= -SHADOW_HALF and u <= SHADOW_HALF and v >= -SHADOW_HALF and v <= SHADOW_HALF and d >= -SHADOW_HALF and d <= SHADOW_HALF;
}
fn shadowTri(a: V3, b: V3, cc: V3) void {
    var ax: f32 = 0; var ay: f32 = 0; var ad: i32 = 0;
    var bx: f32 = 0; var by: f32 = 0; var bd: i32 = 0;
    var cx: f32 = 0; var cy: f32 = 0; var cd: i32 = 0;
    _ = shadowProject(a, &ax, &ay, &ad); _ = shadowProject(b, &bx, &by, &bd); _ = shadowProject(cc, &cx, &cy, &cd);
    const area = (bx - ax) * (cy - ay) - (by - ay) * (cx - ax);
    if (@abs(area) < 1e-6) return;
    const minx: i32 = @intFromFloat(@max(0.0, @floor(@min(ax, @min(bx, cx)))));
    const maxx: i32 = @intFromFloat(@min(@as(f32, @floatFromInt(SHADOW_N - 1)), @ceil(@max(ax, @max(bx, cx)))));
    const miny: i32 = @intFromFloat(@max(0.0, @floor(@min(ay, @min(by, cy)))));
    const maxy: i32 = @intFromFloat(@min(@as(f32, @floatFromInt(SHADOW_N - 1)), @ceil(@max(ay, @max(by, cy)))));
    var yy: i32 = miny;
    while (yy <= maxy) : (yy += 1) {
        var xx: i32 = minx;
        while (xx <= maxx) : (xx += 1) {
            const px = @as(f32, @floatFromInt(xx)) + 0.5; const py = @as(f32, @floatFromInt(yy)) + 0.5;
            const w0 = ((bx - px) * (cy - py) - (by - py) * (cx - px)) / area;
            const w1 = ((cx - px) * (ay - py) - (cy - py) * (ax - px)) / area;
            const w2 = 1.0 - w0 - w1;
            if (w0 < -1e-5 or w1 < -1e-5 or w2 < -1e-5) continue;
            const dd: i32 = @intFromFloat(@as(f32, @floatFromInt(ad)) * w0 + @as(f32, @floatFromInt(bd)) * w1 + @as(f32, @floatFromInt(cd)) * w2 + 0.5);
            if (dd >= 0 and dd <= 65535) {
                const idx: usize = @as(usize, @intCast(yy)) * SHADOW_N + @as(usize, @intCast(xx));
                if (@as(u16, @intCast(dd)) < shadow_depth[idx]) shadow_depth[idx] = @intCast(dd);
            }
        }
    }
}
fn qrot(p: V3, qx: f32, qy: f32, qz: f32, qw: f32) V3 {
    if (qx == 0 and qy == 0 and qz == 0) return p;
    const tx = 2.0 * (qy * p.z - qz * p.y);
    const ty = 2.0 * (qz * p.x - qx * p.z);
    const tz = 2.0 * (qx * p.y - qy * p.x);
    return .{ .x = p.x + qw * tx + (qy * tz - qz * ty), .y = p.y + qw * ty + (qz * tx - qx * tz), .z = p.z + qw * tz + (qx * ty - qy * tx) };
}
fn shadowBox(cen: V3, hx: f32, hy: f32, hz: f32, qx: f32, qy: f32, qz: f32, qw: f32) void {
    var corners: [8]V3 = undefined;
    var i: u32 = 0;
    while (i < 8) : (i += 1) {
        const l = V3{ .x = if ((i & 1) == 0) -hx else hx, .y = if ((i & 2) == 0) -hy else hy, .z = if ((i & 4) == 0) -hz else hz };
        const r = qrot(l, qx, qy, qz, qw);
        corners[i] = .{ .x = cen.x + r.x, .y = cen.y + r.y, .z = cen.z + r.z };
    }
    const idx = [12][3]u32{ .{0,1,3},.{0,3,2},.{4,6,7},.{4,7,5},.{0,4,5},.{0,5,1},.{2,3,7},.{2,7,6},.{0,2,6},.{0,6,4},.{1,5,7},.{1,7,3} };
    for (idx) |tt| shadowTri(corners[tt[0]], corners[tt[1]], corners[tt[2]]);
}
fn buildShadow() void {
    var z: usize = 0;
    while (z < shadow_depth.len) : (z += 1) shadow_depth[z] = 0xFFFF;
    shadowSetupBasis();
    const ns = plane.slotCount_all();
    var sl: u32 = 0;
    while (sl < ns) : (sl += 1) {
        const nr = plane.slotCount(sl);
        var ri: u32 = 0;
        while (ri < nr) : (ri += 1) {
            const r = plane.row64At(sl, ri) orelse continue;
            if (r.flags == 0x82 or r.flags == 0x83 or r.flags == 0x84) continue;
            if (r.kind == 0) {
                var lat: u32 = 0;
                while (lat < 8) : (lat += 1) {
                    var lon: u32 = 0;
                    while (lon < 16) : (lon += 1) {
                        const p0 = spherePt(r, lat, lon); const p1 = spherePt(r, lat + 1, lon);
                        const p2 = spherePt(r, lat, lon + 1); const p3 = spherePt(r, lat + 1, lon + 1);
                        shadowTri(p0, p1, p2); shadowTri(p2, p1, p3);
                    }
                }
            } else if (r.kind == 2) {
                const hx: f32 = if (r.p0 > 0) 1.0 / r.p0 else r.r;
                const hy: f32 = if (r.p1 > 0) 1.0 / r.p1 else r.r;
                const hz: f32 = if (r.p2 > 0) 1.0 / r.p2 else r.r;
                shadowBox(.{ .x = r.cx, .y = r.cy, .z = r.cz }, hx, hy, hz, r.qx, r.qy, r.qz, r.qw);
            } else if (r.flags == 0x81) {
                const g = loadGrid(@intFromFloat(r.p0));
                if (g.cols == 0 or g.rows == 0) continue;
                const stride = g.cols + 1;
                var rr: u32 = 0;
                while (rr < g.rows) : (rr += 1) {
                    var cc: u32 = 0;
                    while (cc < g.cols) : (cc += 1) {
                        const h00 = g.heights[rr * stride + cc]; const h10 = g.heights[rr * stride + cc + 1];
                        const h01 = g.heights[(rr + 1) * stride + cc]; const h11 = g.heights[(rr + 1) * stride + cc + 1];
                        const x0 = g.ox + r.cx + @as(f32, @floatFromInt(cc)) * g.cell;
                        const x1 = x0 + g.cell;
                        const z0 = g.oz + r.cz + @as(f32, @floatFromInt(rr)) * g.cell;
                        const z1 = z0 + g.cell;
                        const yb = g.oy + r.cy;
                        const a = V3{ .x = x0, .y = yb + h00, .z = z0 }; const b = V3{ .x = x1, .y = yb + h10, .z = z0 };
                        const c2 = V3{ .x = x0, .y = yb + h01, .z = z1 }; const d2 = V3{ .x = x1, .y = yb + h11, .z = z1 };
                        shadowTri(a, b, c2); shadowTri(b, d2, c2);
                    }
                }
            } else if (r.flags == 0x80) {
                const mslot: i32 = @intFromFloat(r.p0);
                var prim: ?*const gmesh.MeshPrim = null;
                var pi: usize = 0;
                while (pi < gmesh.n_prims_cached) : (pi += 1) {
                    if (gmesh.prims[pi].mesh == mslot or mslot < 0) { prim = &gmesh.prims[pi]; break; }
                }
                if (prim == null and gmesh.n_prims_cached > 0) prim = &gmesh.prims[0];
                if (prim) |pr| {
                    var tri: usize = 0;
                    while (tri + 2 < pr.ic) : (tri += 3) {
                        const ia = pr.idx[tri]; const ib = pr.idx[tri + 1]; const icx = pr.idx[tri + 2];
                        if (ia >= pr.vc or ib >= pr.vc or icx >= pr.vc) continue;
                        shadowTri(xform(pr.pos[ia], .{ r.cx, r.cy, r.cz }, r.qx, r.qy, r.qz), xform(pr.pos[ib], .{ r.cx, r.cy, r.cz }, r.qx, r.qy, r.qz), xform(pr.pos[icx], .{ r.cx, r.cy, r.cz }, r.qx, r.qy, r.qz));
                    }
                }
            }
        }
    }
}
fn spherePt(r: anytype, lat: u32, lon: u32) V3 {
    const pi: f32 = 3.141592653589793;
    const th = pi * @as(f32, @floatFromInt(lat)) / 8.0;
    const ph = 2.0 * pi * @as(f32, @floatFromInt(lon % 16)) / 16.0;
    return .{ .x = r.cx + r.r * @sin(th) * @cos(ph), .y = r.cy + r.r * @cos(th), .z = r.cz + r.r * @sin(th) * @sin(ph) };
}
fn shadowProjectC(p: V3, half: f32, sx: *f32, sy: *f32, dep: *i32) bool {
    const dx = p.x - CASCADE_CX; const dy = p.y - CASCADE_CY; const dz = p.z - CASCADE_CZ;
    const u = sdot(.{ .x = dx, .y = dy, .z = dz }, sh_right);
    const v = sdot(.{ .x = dx, .y = dy, .z = dz }, sh_up);
    const d = sdot(.{ .x = dx, .y = dy, .z = dz }, sh_fwd);
    sx.* = (u + half) * (SHADOW_SCALE / (2.0 * half));
    sy.* = (v + half) * (SHADOW_SCALE / (2.0 * half));
    dep.* = @intFromFloat(@max(0.0, @min(65535.0, (d + half) * SHADOW_SCALE + 0.5)));
    return u >= -half and u <= half and v >= -half and v <= half and d >= -half and d <= half;
}
fn shadowTriC(a: V3, b: V3, cc: V3, half: f32, map: *[SHADOW_N * SHADOW_N]u16) void {
    var ax: f32 = 0; var ay: f32 = 0; var ad: i32 = 0;
    var bx: f32 = 0; var by: f32 = 0; var bd: i32 = 0;
    var cx: f32 = 0; var cy: f32 = 0; var cd: i32 = 0;
    _ = shadowProjectC(a, half, &ax, &ay, &ad); _ = shadowProjectC(b, half, &bx, &by, &bd); _ = shadowProjectC(cc, half, &cx, &cy, &cd);
    const area = (bx - ax) * (cy - ay) - (by - ay) * (cx - ax);
    if (@abs(area) < 1e-6) return;
    const minx: i32 = @intFromFloat(@max(0.0, @floor(@min(ax, @min(bx, cx)))));
    const maxx: i32 = @intFromFloat(@min(@as(f32, @floatFromInt(SHADOW_N - 1)), @ceil(@max(ax, @max(bx, cx)))));
    const miny: i32 = @intFromFloat(@max(0.0, @floor(@min(ay, @min(by, cy)))));
    const maxy: i32 = @intFromFloat(@min(@as(f32, @floatFromInt(SHADOW_N - 1)), @ceil(@max(ay, @max(by, cy)))));
    var yy: i32 = miny;
    while (yy <= maxy) : (yy += 1) {
        var xx: i32 = minx;
        while (xx <= maxx) : (xx += 1) {
            const px = @as(f32, @floatFromInt(xx)) + 0.5; const py = @as(f32, @floatFromInt(yy)) + 0.5;
            const w0 = ((bx - px) * (cy - py) - (by - py) * (cx - px)) / area;
            const w1 = ((cx - px) * (ay - py) - (cy - py) * (ax - px)) / area;
            const w2 = 1.0 - w0 - w1;
            if (w0 < -1e-5 or w1 < -1e-5 or w2 < -1e-5) continue;
            const dd: i32 = @intFromFloat(@as(f32, @floatFromInt(ad)) * w0 + @as(f32, @floatFromInt(bd)) * w1 + @as(f32, @floatFromInt(cd)) * w2 + 0.5);
            if (dd >= 0 and dd <= 65535) {
                const idx: usize = @as(usize, @intCast(yy)) * SHADOW_N + @as(usize, @intCast(xx));
                if (@as(u16, @intCast(dd)) < map[idx]) map[idx] = @intCast(dd);
            }
        }
    }
}
fn shadowBoxC(cen: V3, hx: f32, hy: f32, hz: f32, qx: f32, qy: f32, qz: f32, qw: f32, half: f32, map: *[SHADOW_N * SHADOW_N]u16) void {
    var corners: [8]V3 = undefined;
    var i: u32 = 0;
    while (i < 8) : (i += 1) {
        const l = V3{ .x = if ((i & 1) == 0) -hx else hx, .y = if ((i & 2) == 0) -hy else hy, .z = if ((i & 4) == 0) -hz else hz };
        const r = qrot(l, qx, qy, qz, qw);
        corners[i] = .{ .x = cen.x + r.x, .y = cen.y + r.y, .z = cen.z + r.z };
    }
    const idx = [12][3]u32{ .{0,1,3},.{0,3,2},.{4,6,7},.{4,7,5},.{0,4,5},.{0,5,1},.{2,3,7},.{2,7,6},.{0,2,6},.{0,6,4},.{1,5,7},.{1,7,3} };
    for (idx) |tt| shadowTriC(corners[tt[0]], corners[tt[1]], corners[tt[2]], half, map);
}
fn buildCascadeMap(half: f32, map: *[SHADOW_N * SHADOW_N]u16) void {
    var z: usize = 0;
    while (z < map.len) : (z += 1) map[z] = 0xFFFF;
    shadowSetupBasis();
    const ns = plane.slotCount_all();
    var sl: u32 = 0;
    while (sl < ns) : (sl += 1) {
        const nr = plane.slotCount(sl);
        var ri: u32 = 0;
        while (ri < nr) : (ri += 1) {
            const r = plane.row64At(sl, ri) orelse continue;
            if (r.flags == 0x82 or r.flags == 0x83 or r.flags == 0x84) continue;
            if (r.kind == 0) {
                var lat: u32 = 0;
                while (lat < 8) : (lat += 1) {
                    var lon: u32 = 0;
                    while (lon < 16) : (lon += 1) {
                        const p0 = spherePt(r, lat, lon); const p1 = spherePt(r, lat + 1, lon);
                        const p2 = spherePt(r, lat, lon + 1); const p3 = spherePt(r, lat + 1, lon + 1);
                        shadowTriC(p0, p1, p2, half, map); shadowTriC(p2, p1, p3, half, map);
                    }
                }
            } else if (r.kind == 2) {
                const hx: f32 = if (r.p0 > 0) 1.0 / r.p0 else r.r;
                const hy: f32 = if (r.p1 > 0) 1.0 / r.p1 else r.r;
                const hz: f32 = if (r.p2 > 0) 1.0 / r.p2 else r.r;
                shadowBoxC(.{ .x = r.cx, .y = r.cy, .z = r.cz }, hx, hy, hz, r.qx, r.qy, r.qz, r.qw, half, map);
            } else if (r.flags == 0x81) {
                const g = loadGrid(@intFromFloat(r.p0));
                if (g.cols == 0 or g.rows == 0) continue;
                const stride = g.cols + 1;
                var rr: u32 = 0;
                while (rr < g.rows) : (rr += 1) {
                    var cc: u32 = 0;
                    while (cc < g.cols) : (cc += 1) {
                        const h00 = g.heights[rr * stride + cc]; const h10 = g.heights[rr * stride + cc + 1];
                        const h01 = g.heights[(rr + 1) * stride + cc]; const h11 = g.heights[(rr + 1) * stride + cc + 1];
                        const x0 = g.ox + r.cx + @as(f32, @floatFromInt(cc)) * g.cell;
                        const x1 = x0 + g.cell;
                        const z0 = g.oz + r.cz + @as(f32, @floatFromInt(rr)) * g.cell;
                        const z1 = z0 + g.cell;
                        const yb = g.oy + r.cy;
                        const a = V3{ .x = x0, .y = yb + h00, .z = z0 }; const b = V3{ .x = x1, .y = yb + h10, .z = z0 };
                        const c2 = V3{ .x = x0, .y = yb + h01, .z = z1 }; const d2 = V3{ .x = x1, .y = yb + h11, .z = z1 };
                        shadowTriC(a, b, c2, half, map); shadowTriC(b, d2, c2, half, map);
                    }
                }
            } else if (r.flags == 0x80) {
                const mslot: i32 = @intFromFloat(r.p0);
                var prim: ?*const gmesh.MeshPrim = null;
                var pi: usize = 0;
                while (pi < gmesh.n_prims_cached) : (pi += 1) {
                    if (gmesh.prims[pi].mesh == mslot or mslot < 0) { prim = &gmesh.prims[pi]; break; }
                }
                if (prim == null and gmesh.n_prims_cached > 0) prim = &gmesh.prims[0];
                if (prim) |pr| {
                    var tri: usize = 0;
                    while (tri + 2 < pr.ic) : (tri += 3) {
                        const ia = pr.idx[tri]; const ib = pr.idx[tri + 1]; const icx = pr.idx[tri + 2];
                        if (ia >= pr.vc or ib >= pr.vc or icx >= pr.vc) continue;
                        shadowTriC(xform(pr.pos[ia], .{ r.cx, r.cy, r.cz }, r.qx, r.qy, r.qz), xform(pr.pos[ib], .{ r.cx, r.cy, r.cz }, r.qx, r.qy, r.qz), xform(pr.pos[icx], .{ r.cx, r.cy, r.cz }, r.qx, r.qy, r.qz), half, map);
                    }
                }
            }
        }
    }
}
fn buildCascades() void {
    buildCascadeMap(CASCADE_HALF0, &cascade_depth[0]);
    buildCascadeMap(CASCADE_HALF1, &cascade_depth[1]);
    buildCascadeMap(CASCADE_HALF2, &cascade_depth[2]);
}
fn cascadeFor(hp: V3) u32 {
    const depth_q8: i32 = @intFromFloat((hp.z - sh_camz) * SHADOW_SCALE);
    if (depth_q8 < CASCADE_SPLIT0_Q8) return 0;
    if (depth_q8 < CASCADE_SPLIT1_Q8) return 1;
    return 2;
}
fn inSunShadowCascaded(hp: V3) bool {
    const cas = cascadeFor(hp);
    const half: f32 = if (cas == 0) CASCADE_HALF0 else if (cas == 1) CASCADE_HALF1 else CASCADE_HALF2;
    var sx: f32 = 0; var sy: f32 = 0; var dep: i32 = 0;
    if (!shadowProjectC(hp, half, &sx, &sy, &dep)) return false;
    const ix: i32 = @intFromFloat(@floor(sx)); const iy: i32 = @intFromFloat(@floor(sy));
    if (ix < 0 or iy < 0 or ix >= SHADOW_N or iy >= SHADOW_N) return false;
    const idx: usize = @as(usize, @intCast(iy)) * SHADOW_N + @as(usize, @intCast(ix));
    return dep > @as(i32, cascade_depth[cas][idx]) + SHADOW_BIAS;
}
fn inSunShadow(hp: V3) bool {
    var sx: f32 = 0; var sy: f32 = 0; var dep: i32 = 0;
    if (!shadowProject(hp, &sx, &sy, &dep)) return false;
    const ix: i32 = @intFromFloat(@floor(sx)); const iy: i32 = @intFromFloat(@floor(sy));
    if (ix < 0 or iy < 0 or ix >= SHADOW_N or iy >= SHADOW_N) return false;
    const idx: usize = @as(usize, @intCast(iy)) * SHADOW_N + @as(usize, @intCast(ix));
    return dep > @as(i32, shadow_depth[idx]) + SHADOW_BIAS;
}
fn collectLights() void {
    n_lights = 0;
    has_sun = false;
    sun_inten_q = 0;
    if (comptime !@import("engine_config.zig").LIGHTS) return;
    const ns0 = plane.slotCount_all();
    var s0: u32 = 0;
    while (s0 < ns0) : (s0 += 1) {
        const nr0 = plane.slotCount(s0);
        var ri0: u32 = 0;
        while (ri0 < nr0) : (ri0 += 1) {
            const r0 = plane.row64At(s0, ri0) orelse continue;
            if (r0.flags == 0x84) {
                has_sun = true;
                sun_aim = .{ .x = r0.qx, .y = r0.qy, .z = r0.qz };
                sun_inten_q = @intFromFloat(r0.p0);
                continue;
            }
            const is_pt = r0.flags == 0x82;
            const is_sp = r0.flags == 0x83;
            if (!is_pt and !is_sp) continue;
            if (n_lights < 24) {
                if (is_pt) {
                    lights[n_lights] = .{ .p = .{ .x = r0.cx, .y = r0.cy, .z = r0.cz }, .fall_q = @intFromFloat(r0.p0), .inten_q = @intFromFloat(r0.p1), .is_spot = false, .aim = .{ .x = 0, .y = 0, .z = 0 }, .inner_q = 0, .outer_q = 0 };
                } else {
                    lights[n_lights] = .{ .p = .{ .x = r0.cx, .y = r0.cy, .z = r0.cz }, .fall_q = @intFromFloat(r0.p2), .inten_q = @intFromFloat(r0.p3), .is_spot = true, .aim = .{ .x = r0.qx, .y = r0.qy, .z = r0.qz }, .inner_q = @intFromFloat(r0.p0), .outer_q = @intFromFloat(r0.p1) };
                }
                n_lights += 1;
            }
        }
    }
}
// One fixed-point cone term, Q12. cos_theta = dot(fixed normal, stored unit aim).
fn spotCone(n: V3, aim: V3, inner_q8: i64, outer_q8: i64) i64 {
    const nx: i64 = @intFromFloat(n.x * 4096.0);
    const ny: i64 = @intFromFloat(n.y * 4096.0);
    const nz: i64 = @intFromFloat(n.z * 4096.0);
    const ax: i64 = @intFromFloat(aim.x * 4096.0);
    const ay: i64 = @intFromFloat(aim.y * 4096.0);
    const az: i64 = @intFromFloat(aim.z * 4096.0);
    const ct: i64 = @divTrunc(nx * ax + ny * ay + nz * az, 4096);
    const ci: i64 = inner_q8 * 16;
    const co: i64 = outer_q8 * 16;
    if (ci <= co) return 0;
    if (ct >= ci) return 4096;
    if (ct <= co) return 0;
    const t: i64 = @max(0, @min(4096, @divTrunc((ct - co) * 4096, ci - co)));
    const s: i64 = @divTrunc(t * t * (3 * 4096 - 2 * t), 4096 * 4096);
    return @max(0, @min(4096, s));
}
// Sun term: intensity * max(0, dot(normal_q12, -aim_q12) >> 12), Q12->Q8 rounding as spot dot.
fn sunTerm(hp: V3, n: V3) i64 {
    if (comptime @import("engine_config.zig").SUN_SHADOW) {
        if (comptime @import("engine_config.zig").SUN_CASCADES) {
            if (inSunShadowCascaded(hp)) return 0;
        } else if (inSunShadow(hp)) return 0;
    }
    const nx: i64 = @intFromFloat(n.x * 4096.0);
    const ny: i64 = @intFromFloat(n.y * 4096.0);
    const nz: i64 = @intFromFloat(n.z * 4096.0);
    const ax: i64 = @intFromFloat(sun_aim.x * 4096.0);
    const ay: i64 = @intFromFloat(sun_aim.y * 4096.0);
    const az: i64 = @intFromFloat(sun_aim.z * 4096.0);
    const d: i64 = -@divTrunc(nx * ax + ny * ay + nz * az, 4096);
    const ndl_q12: i64 = @max(0, @min(4096, d));
    return @max(0, @divTrunc(sun_inten_q * ndl_q12, 4096));
}
fn lightSum(hp: V3, n: V3) i64 {
    var sum: i64 = 0;
    var i: u32 = 0;
    while (i < n_lights) : (i += 1) {
        const L = lights[i];
        const lx = L.p.x - hp.x; const ly = L.p.y - hp.y; const lz = L.p.z - hp.z;
        const d2 = lx * lx + ly * ly + lz * lz;
        if (d2 < 1.0e-8) continue;
        const dist = @sqrt(d2);
        const ndl = (n.x * lx + n.y * ly + n.z * lz) / dist;
        if (ndl <= 0.0) continue;
        const ndl_q: i64 = @intFromFloat(@max(0.0, @min(1.0, ndl)) * 256.0);
        const exp_f: f32 = @as(f32, @floatFromInt(L.fall_q)) / 256.0;
        const denom_q: i64 = @intFromFloat(@max(1.0, std.math.pow(f32, dist, exp_f)) * 256.0 + 0.5);
        const att_q = @divTrunc(L.inten_q * 256, @max(256, denom_q));
        const base_q = @divTrunc(att_q * ndl_q, 256);
        if (L.is_spot) {
            const cone_q = spotCone(n, L.aim, L.inner_q, L.outer_q);
            sum += @max(0, @divTrunc(base_q * cone_q, 4096));
        } else {
            sum += base_q;
        }
    }
    if (has_sun) sum += sunTerm(hp, n);
    return sum;
}
pub fn render(w: u32, h: u32, rgba: []u8) void {
    if (comptime !@import("engine_config.zig").MESH_DRAW and !@import("engine_config.zig").LIGHTS) return;
    last_mesh_tris = 0; last_mesh_pixels = 0; last_analytic_pixels = 0; last_quads = 0; last_quad_px = 0;
    collectLights();
    const camx: f32 = @as(f32, @floatFromInt(@as(i32, @bitCast(c.rd32(c.ADDR_CAM3_X))))) / 256.0;
    const camy: f32 = @as(f32, @floatFromInt(@as(i32, @bitCast(c.rd32(c.ADDR_CAM3_Y))))) / 256.0;
    const camz: f32 = @as(f32, @floatFromInt(@as(i32, @bitCast(c.rd32(c.ADDR_CAM3_Z))))) / 256.0;
    const o = V3{ .x = camx, .y = camy, .z = camz };
    sh_camz = camz;
    if (comptime @import("engine_config.zig").SUN_SHADOW) {
        if (has_sun) {
            if (comptime @import("engine_config.zig").SUN_CASCADES) buildCascades() else buildShadow();
        }
    }
    // Submitted triangle count: one pass over the rows, before any pixel.
    {
        const ns0 = plane.slotCount_all();
        var s0: u32 = 0;
        while (s0 < ns0) : (s0 += 1) {
            const nr0 = plane.slotCount(s0);
            var ri0: u32 = 0;
            while (ri0 < nr0) : (ri0 += 1) {
                const r0 = plane.row64At(s0, ri0) orelse continue;
                if (r0.flags == 0x81) {
                    const g0 = loadGrid(@intFromFloat(r0.p0));
                    last_quads += g0.cols * g0.rows;
                } else if (r0.flags == 0x80) {
                    const mslot0: i32 = @intFromFloat(r0.p0);
                    var prim0: ?*const gmesh.MeshPrim = null;
                    var pi0: usize = 0;
                    while (pi0 < gmesh.n_prims_cached) : (pi0 += 1) {
                        if (gmesh.prims[pi0].mesh == mslot0 or mslot0 < 0) { prim0 = &gmesh.prims[pi0]; break; }
                    }
                    if (prim0) |pr0| last_mesh_tris += @intCast(pr0.ic / 3);
                }
            }
        }
    }
    var y: u32 = 0;
    while (y < h) : (y += 1) {
        var x: u32 = 0;
        while (x < w) : (x += 1) {
            const u = -1.0 + 2.0 * (@as(f32, @floatFromInt(x)) + 0.5) / @as(f32, @floatFromInt(w));
            const v = (1.0 - 2.0 * (@as(f32, @floatFromInt(y)) + 0.5) / @as(f32, @floatFromInt(h))) * (@as(f32, @floatFromInt(h)) / @as(f32, @floatFromInt(w)));
            const d = norm(.{ .x = u, .y = v, .z = 1.0 });
            var best = Best{};
            const ns = plane.slotCount_all();
            var s: u32 = 0;
            while (s < ns) : (s += 1) {
                const nr = plane.slotCount(s);
                var ri: u32 = 0;
                while (ri < nr) : (ri += 1) {
                    const r = plane.row64At(s, ri) orelse continue;
                    if (r.flags == 0x82 or r.flags == 0x83 or r.flags == 0x84) continue;
                    if (r.kind == 0) {
                        const t = hitSphere(o, d, .{ .x = r.cx, .y = r.cy, .z = r.cz }, r.r);
                        if (t > 0 and t < best.t) { const hp = V3{ .x = o.x + d.x * t, .y = o.y + d.y * t, .z = o.z + d.z * t }; best = .{ .t = t, .mode = .sphere, .color = r.rgba, .shade = 1.0, .n = norm(sub(hp, .{ .x = r.cx, .y = r.cy, .z = r.cz })), .lit_ok = true }; }
                    } else if (r.kind == 2) {
                        const hx: f32 = if (r.p0 > 0) 1.0 / r.p0 else r.r;
                        const hy: f32 = if (r.p1 > 0) 1.0 / r.p1 else r.r;
                        const hz: f32 = if (r.p2 > 0) 1.0 / r.p2 else r.r;
                        const t = hitBox(o, d, .{ .x = r.cx, .y = r.cy, .z = r.cz }, .{ .x = hx, .y = hy, .z = hz });
                        if (t > 0 and t < best.t) { const hp = V3{ .x = o.x + d.x * t, .y = o.y + d.y * t, .z = o.z + d.z * t }; const dx = (hp.x - r.cx) / hx; const dy = (hp.y - r.cy) / hy; const dz = (hp.z - r.cz) / hz; const ax = @abs(dx); const ay = @abs(dy); const az = @abs(dz); const nn: V3 = if (ax >= ay and ax >= az) .{ .x = if (dx >= 0) 1 else -1, .y = 0, .z = 0 } else if (ay >= az) .{ .x = 0, .y = if (dy >= 0) 1 else -1, .z = 0 } else .{ .x = 0, .y = 0, .z = if (dz >= 0) 1 else -1 }; best = .{ .t = t, .mode = .box, .color = r.rgba, .shade = 0.9, .n = nn, .lit_ok = true }; }
                    } else if (r.flags == 0x81) {
                        const gg = loadGrid(@intFromFloat(r.p0));
                        const t = hitTerrain(gg, r.cx, r.cy, r.cz, o, d);
                        // overlap rule: an analytic hit wins ties within 1e-4 depth
                        if (t > 0 and t < best.t - 1e-4 and t < best.t) {
                            // pick normal from the cell under the hit for shading
                            const hx = o.x + d.x * t; const hz = o.z + d.z * t;
                            const cc: i32 = @intFromFloat(@min(@as(f32, @floatFromInt(gg.cols - 1)), @max(0.0, (hx - gg.ox - r.cx) / gg.cell)));
                            const rr: i32 = @intFromFloat(@min(@as(f32, @floatFromInt(gg.rows - 1)), @max(0.0, (hz - gg.oz - r.cz) / gg.cell)));
                            const stride = gg.cols + 1;
                            const base_i: usize = @as(usize, @intCast(rr)) * stride + @as(usize, @intCast(cc));
                            const dhdx = (gg.heights[base_i + 1] - gg.heights[base_i]) / gg.cell;
                            const dhdz = (gg.heights[base_i + stride] - gg.heights[base_i]) / gg.cell;
                            const nn = norm(.{ .x = -dhdx, .y = 1.0, .z = -dhdz });
                            const l = norm(.{ .x = 0.35, .y = 0.55, .z = 0.75 });
                            const sh = 0.50 + 0.50 * @max(0.0, @abs(dot(nn, l)));
                            best = .{ .t = t, .mode = .mesh, .color = r.rgba, .shade = sh, .n = nn, .lit_ok = true };
                        }
                    } else if (r.flags == 0x80) {
                        const mslot: i32 = @intFromFloat(r.p0);
                        var prim: ?*const gmesh.MeshPrim = null;
                        var pi: usize = 0;
                        while (pi < gmesh.n_prims_cached) : (pi += 1) {
                            if (gmesh.prims[pi].mesh == mslot or mslot < 0) { prim = &gmesh.prims[pi]; break; }
                        }
                        if (prim == null and gmesh.n_prims_cached > 0) prim = &gmesh.prims[0];
                        if (prim) |pr| {
                            var tri: usize = 0;
                            while (tri + 2 < pr.ic) : (tri += 3) {
                                const ia = pr.idx[tri]; const ib = pr.idx[tri + 1]; const icx = pr.idx[tri + 2];
                                if (ia >= pr.vc or ib >= pr.vc or icx >= pr.vc) continue;
                                const a = xform(pr.pos[ia], .{ r.cx, r.cy, r.cz }, r.qx, r.qy, r.qz);
                                const b = xform(pr.pos[ib], .{ r.cx, r.cy, r.cz }, r.qx, r.qy, r.qz);
                                const cc = xform(pr.pos[icx], .{ r.cx, r.cy, r.cz }, r.qx, r.qy, r.qz);
                                const t = hitTri(o, d, a, b, cc);
                                if (t > 0 and t < best.t) {
                                    const na = xform(pr.nrm[ia], .{ 0, 0, 0 }, r.qx, r.qy, r.qz);
                                    const nb = xform(pr.nrm[ib], .{ 0, 0, 0 }, r.qx, r.qy, r.qz);
                                    const nc = xform(pr.nrm[icx], .{ 0, 0, 0 }, r.qx, r.qy, r.qz);
                                    const n = norm(.{ .x = na.x + nb.x + nc.x, .y = na.y + nb.y + nc.y, .z = na.z + nb.z + nc.z });
                                    best = .{ .t = t, .mode = .mesh, .color = r.rgba, .shade = shadeMesh(n), .n = n, .lit_ok = true };
                                }
                            }
                        }
                    } else if (r.kind == 5 and (r.flags & 0x80) == 0) {
                        // plain mesh rows are host-path only; leave them alone
                    }
                }
            }
            const idx = (@as(usize, y) * w + x) * 4;
            if (best.mode == .none) {
                rgba[idx] = 16; rgba[idx + 1] = 18; rgba[idx + 2] = 24; rgba[idx + 3] = 255;
            } else {
                if (best.mode == .mesh) { if (best.color == 0xE0D040FF or best.color == 0xE0D040FF) last_quad_px += 1 else last_mesh_pixels += 1; } else last_analytic_pixels += 1;
                const sh = best.shade;
                const cr: f32 = @as(f32, @floatFromInt((best.color >> 24) & 0xFF));
                const cg: f32 = @as(f32, @floatFromInt((best.color >> 16) & 0xFF));
                const cb: f32 = @as(f32, @floatFromInt((best.color >> 8) & 0xFF));
                const br: i64 = @intFromFloat(@min(255.0, @max(0.0, cr * sh)));
                const bgc: i64 = @intFromFloat(@min(255.0, @max(0.0, cg * sh)));
                const bb: i64 = @intFromFloat(@min(255.0, @max(0.0, cb * sh)));
                var lit_q: i64 = 0;
                if (comptime @import("engine_config.zig").LIGHTS) {
                    if ((n_lights > 0 or has_sun) and best.lit_ok) {
                        const hp = V3{ .x = o.x + d.x * best.t, .y = o.y + d.y * best.t, .z = o.z + d.z * best.t };
                        lit_q = lightSum(hp, best.n);
                    }
                }
                rgba[idx] = @intCast(@min(255, br + @divTrunc(br * lit_q, 256)));
                rgba[idx + 1] = @intCast(@min(255, bgc + @divTrunc(bgc * lit_q, 256)));
                rgba[idx + 2] = @intCast(@min(255, bb + @divTrunc(bb * lit_q, 256)));
                rgba[idx + 3] = 255;
            }
        }
    }
}
