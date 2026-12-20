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
            if (r.kind == 5 and (r.flags & 0x80) != 0) return true;
        }
    }
    return false;
}

const V3 = struct { x: f32, y: f32, z: f32 };
inline fn sub(a: V3, b: V3) V3 { return .{ .x = a.x - b.x, .y = a.y - b.y, .z = a.z - b.z }; }
inline fn cross(a: V3, b: V3) V3 { return .{ .x = a.y * b.z - a.z * b.y, .y = a.z * b.x - a.x * b.z, .z = a.x * b.y - a.y * b.x }; }
inline fn dot(a: V3, b: V3) f32 { return a.x * b.x + a.y * b.y + a.z * b.z; }
inline fn norm(a: V3) V3 { const l = @sqrt(dot(a, a)); return if (l > 0) .{ .x = a.x / l, .y = a.y / l, .z = a.z / l } else .{ .x = 0, .y = 0, .z = 1 }; }

fn xform(p: [3]f32, t: [3]f32, ax: f32, ay: f32, az: f32) V3 {
    // R = Rz * Ry * Rx (fixed-axis XYZ), then translate.
    var x = p[0]; var y = p[1]; var z = p[2];
    var c0 = @cos(ax); var s0 = @sin(ax);
    const y1 = y * c0 - z * s0; const z1 = y * s0 + z * c0; y = y1; z = z1;
    c0 = @cos(ay); s0 = @sin(ay);
    const x2 = x * c0 + z * s0; const z2 = -x * s0 + z * c0; x = x2; z = z2;
    c0 = @cos(az); s0 = @sin(az);
    const x3 = x * c0 - y * s0; const y3 = x * s0 + y * c0;
    return .{ .x = x3 + t[0], .y = y3 + t[1], .z = z + t[2] };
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

fn hitTri(o: V3, d: V3, a: V3, b: V3, cc: V3) f32 {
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
const Best = struct { t: f32 = 1e30, mode: Mode = .none, color: u32 = 0, shade: f32 = 1 };

fn shadeMesh(n: V3) f32 {
    const l = norm(.{ .x = 0.35, .y = 0.55, .z = 0.75 });
    return 0.35 + 0.65 * @max(0.0, @abs(dot(norm(n), l)));
}

pub fn render(w: u32, h: u32, rgba: []u8) void {
    if (comptime !@import("engine_config.zig").MESH_DRAW) return;
    last_mesh_tris = 0; last_mesh_pixels = 0; last_analytic_pixels = 0; last_quads = 0;
    const camx: f32 = @as(f32, @floatFromInt(@as(i32, @bitCast(c.rd32(c.ADDR_CAM3_X))))) / 256.0;
    const camy: f32 = @as(f32, @floatFromInt(@as(i32, @bitCast(c.rd32(c.ADDR_CAM3_Y))))) / 256.0;
    const camz: f32 = @as(f32, @floatFromInt(@as(i32, @bitCast(c.rd32(c.ADDR_CAM3_Z))))) / 256.0;
    const o = V3{ .x = camx, .y = camy, .z = camz };
    // Submitted triangle count: one pass over the rows, before any pixel.
    {
        const ns0 = plane.slotCount_all();
        var s0: u32 = 0;
        while (s0 < ns0) : (s0 += 1) {
            const nr0 = plane.slotCount(s0);
            var ri0: u32 = 0;
            while (ri0 < nr0) : (ri0 += 1) {
                const r0 = plane.row64At(s0, ri0) orelse continue;
                if (r0.kind == 5 and (r0.flags & 0x80) != 0) {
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
                    if (r.kind == 0) {
                        const t = hitSphere(o, d, .{ .x = r.cx, .y = r.cy, .z = r.cz }, r.r);
                        if (t > 0 and t < best.t) best = .{ .t = t, .mode = .sphere, .color = r.rgba, .shade = 1.0 };
                    } else if (r.kind == 2) {
                        const hx: f32 = if (r.p0 > 0) 1.0 / r.p0 else r.r;
                        const hy: f32 = if (r.p1 > 0) 1.0 / r.p1 else r.r;
                        const hz: f32 = if (r.p2 > 0) 1.0 / r.p2 else r.r;
                        const t = hitBox(o, d, .{ .x = r.cx, .y = r.cy, .z = r.cz }, .{ .x = hx, .y = hy, .z = hz });
                        if (t > 0 and t < best.t) best = .{ .t = t, .mode = .box, .color = r.rgba, .shade = 0.9 };
                    } else if (r.kind == 5 and (r.flags & 0x80) != 0) {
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
                                    best = .{ .t = t, .mode = .mesh, .color = r.rgba, .shade = shadeMesh(n) };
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
                if (best.mode == .mesh) last_mesh_pixels += 1 else last_analytic_pixels += 1;
                const sh = best.shade;
                const cr: f32 = @as(f32, @floatFromInt((best.color >> 24) & 0xFF));
                const cg: f32 = @as(f32, @floatFromInt((best.color >> 16) & 0xFF));
                const cb: f32 = @as(f32, @floatFromInt((best.color >> 8) & 0xFF));
                rgba[idx] = @intFromFloat(@min(255.0, @max(0.0, cr * sh)));
                rgba[idx + 1] = @intFromFloat(@min(255.0, @max(0.0, cg * sh)));
                rgba[idx + 2] = @intFromFloat(@min(255.0, @max(0.0, cb * sh)));
                rgba[idx + 3] = 255;
            }
        }
    }
}
