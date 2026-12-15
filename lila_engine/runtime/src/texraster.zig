//! B1/B2 software texture rasterizer / capture for the textured 3D mesh gate.
//!
//! The legacy render stream stays untouched: when no material is bound to a
//! tile the old pipeline runs byte-identically. When the runner enables the
//! B1 capture path, draw3d/draw3di/draw3dit also append a snapshot of the
//! draw call; renderFrame() rasterizes those snapshots into an RGBA8
//! framebuffer with a depth buffer. Only after the depth test passes does
//! the shader branch: bound materials sample the atlas, unbound draws write
//! the flat material colour at exactly the same pixel with the same depth.
//!
//! B1 compatibility: a legacy 3-argument mesh_tile binding has persp=false
//! and filter=0, so it keeps B1's exact linear-UV nearest framebuffer.
//! B2 bindings (4-argument mesh_tile) set persp=true: UVs are interpolated
//! perspective-correctly (u/w, v/w, 1/w with per-vertex view depth w), then
//! sampled nearest (filter 0), bilinear Q16 (filter 1) or trilinear with
//! mip levels from screen-space UV derivatives (filter 2).
//!
//! All math is deterministic integer fixed point (Q24.8 / Q16), so
//! interpreter, AOT C, LLVM and wasm agree byte-for-byte. Module state is
//! outside c.mem and never enters the hashed simulation image.

const std = @import("std");
const c = @import("core.zig");
const texatlas = @import("texatlas.zig");

pub const MAX_CAPTURE: u32 = 512;
const MAXV: u32 = 768;
const BG_R: u8 = 16;
const BG_G: u8 = 16;
const BG_B: u8 = 24;

const Draw = struct {
    kind: u8, // 0 = draw3d soup, 1 = indexed draw3di, 2 = indexed with uv plane
    v_aid: u32,
    i_aid: u32,
    u_aid: u32,
    nv: u32,
    ni: u32,
    mx: i32,
    my: i32,
    mz: i32,
    yaw: i32,
    rgba: u32,
    tile: i16,
    repeat: bool,
    filter: u8,
    persp: bool,
    stride: u32,
    camx: i32,
    camy: i32,
    camz: i32,
    vsy: i32,
    vcy: i32,
    spit: i32,
    cpit: i32,
};

var draws: [MAX_CAPTURE]Draw = undefined;
var n_draws: u32 = 0;

pub var capture: bool = false;
pub var disable_textures: bool = false;
pub var corrupt_uv: bool = false;
pub var corrupt_atlas_sample: bool = false;
pub var corrupt_perspective: bool = false;
pub var corrupt_mip_level: bool = false;
pub var record_levels: bool = false;
pub var record_samples: bool = false;

pub var sabotage_uv_landed: bool = false;
pub var sabotage_atlas_sample_landed: bool = false;
pub var sabotage_perspective_landed: bool = false;
pub var sabotage_mip_level_landed: bool = false;

var fb: []u8 = &[_]u8{};
var zb: []i64 = &[_]i64{};
var levmap: []u8 = &[_]u8{};
var smap: []u32 = &[_]u32{};
var last_w: u32 = 0;
var last_h: u32 = 0;
pub var last_checksum: u64 = 0;
pub var last_draws: u32 = 0;
pub var last_tris: u32 = 0;
pub var last_tex_samples: u64 = 0;
pub var last_mip_max_level: u32 = 0;
pub var last_mip_gt0_pixels: u64 = 0;
pub var last_filter_mode: u32 = 0;

var sx: [MAXV]i32 = undefined;
var sy: [MAXV]i32 = undefined;
var sf: [MAXV]i32 = undefined;
var su: [MAXV]i64 = undefined;
var sv: [MAXV]i64 = undefined;

/// Reset per-cartridge module state. Runner knobs (capture, corruption,
/// flat toggle) are configured before engine.init and survive this call.
pub fn reset() void {
    n_draws = 0;
    sabotage_uv_landed = false;
    sabotage_atlas_sample_landed = false;
    sabotage_perspective_landed = false;
    sabotage_mip_level_landed = false;
    last_checksum = 0;
    last_draws = 0;
    last_tris = 0;
    last_tex_samples = 0;
    last_mip_max_level = 0;
    last_mip_gt0_pixels = 0;
    last_filter_mode = 0;
}

pub fn beginFrame() void {
    if (capture) n_draws = 0;
}

inline fn mul256(a: i32, b: i32) i32 {
    return @intCast((@as(i64, a) * @as(i64, b)) >> 8);
}

fn snapshotDraw(
    kind: u8,
    v_aid: u32,
    i_aid: u32,
    u_aid: u32,
    nv: u32,
    ni: u32,
    mx: i32,
    my: i32,
    mz: i32,
    yaw: i32,
    rgba: u32,
) void {
    if (!capture or n_draws >= MAX_CAPTURE) return;
    const bound = texatlas.isBound(v_aid);
    const cam_yaw: i32 = @as(i32, @bitCast(c.rd32(c.ADDR_CAM3_YAW)));
    const pitch: i32 = @as(i32, @bitCast(c.rd32(c.ADDR_CAM3_PITCH)));
    draws[n_draws] = .{
        .kind = kind,
        .v_aid = v_aid,
        .i_aid = i_aid,
        .u_aid = u_aid,
        .nv = nv,
        .ni = ni,
        .mx = mx,
        .my = my,
        .mz = mz,
        .yaw = yaw,
        .rgba = rgba,
        .tile = if (bound) texatlas.tileOf(v_aid) else -1,
        .repeat = if (bound) texatlas.repeatOf(v_aid) else false,
        .filter = if (bound) texatlas.filterOf(v_aid) else 0,
        .persp = if (bound) texatlas.perspectiveOf(v_aid) else false,
        .stride = if (bound) 5 else 3,
        .camx = @bitCast(c.rd32(c.ADDR_CAM3_X)),
        .camy = @bitCast(c.rd32(c.ADDR_CAM3_Y)),
        .camz = @bitCast(c.rd32(c.ADDR_CAM3_Z)),
        .vsy = c.sinA(cam_yaw),
        .vcy = c.cosA(cam_yaw),
        .spit = c.sinA(pitch),
        .cpit = c.cosA(pitch),
    };
    n_draws += 1;
}

pub fn record3d(arr_id: u32, n: u32, mx: i32, my: i32, mz: i32, yaw: i32, rgba: u32) void {
    snapshotDraw(0, arr_id, 0, 0xFFFF, n, 0, mx, my, mz, yaw, rgba);
}

pub fn recordIndexed(v_aid: u32, i_aid: u32, u_aid: u32, nv: u32, ni: u32, mx: i32, my: i32, mz: i32, yaw: i32, rgba: u32) void {
    snapshotDraw(if (u_aid == 0xFFFF) 1 else 2, v_aid, i_aid, u_aid, nv, ni, mx, my, mz, yaw, rgba);
}

pub fn fbSlice() []const u8 {
    return fb;
}
pub fn levelMap() []const u8 {
    return levmap;
}
pub fn sampleMap() []const u32 {
    return smap;
}
pub fn frameWidth() u32 {
    return last_w;
}
pub fn frameHeight() u32 {
    return last_h;
}

fn ensureBuffers(w: u32, h: u32) bool {
    const need_px: usize = @as(usize, w) * h;
    if (fb.len < need_px * 4) {
        const a = std.heap.page_allocator.alloc(u8, need_px * 4) catch return false;
        const b = std.heap.page_allocator.alloc(i64, need_px) catch return false;
        if (fb.len > 0) std.heap.page_allocator.free(fb);
        if (zb.len > 0) std.heap.page_allocator.free(zb);
        fb = a;
        zb = b;
    }
    if (record_levels and levmap.len < need_px) {
        const a = std.heap.page_allocator.alloc(u8, need_px) catch return false;
        if (levmap.len > 0) std.heap.page_allocator.free(levmap);
        levmap = a;
    }
    if (record_samples and smap.len < need_px) {
        const a = std.heap.page_allocator.alloc(u32, need_px) catch return false;
        if (smap.len > 0) std.heap.page_allocator.free(smap);
        smap = a;
    }
    return true;
}

fn writeFlatPixel(idx: usize, col: u32) void {
    const o = idx * 4;
    fb[o] = @truncate(col >> 24);
    fb[o + 1] = @truncate(col >> 16);
    fb[o + 2] = @truncate(col >> 8);
    fb[o + 3] = 255;
}

fn clipCount(nv_in: u32, cap_cells: u32, stride_bytes: u32) u32 {
    var nv = nv_in;
    if (nv > MAXV) nv = MAXV;
    const mx_cells = cap_cells / (stride_bytes / 4);
    if (nv > mx_cells) nv = mx_cells;
    return nv;
}

const PerspUV = struct { u: i64, v: i64, ok: bool };

fn clampUv(x: i128) i64 {
    const lim: i128 = 1 << 30;
    if (x > lim) return @intCast(lim);
    if (x < -lim) return @intCast(-lim);
    return @intCast(x);
}

/// Perspective-correct UV at edge-function weights (r0,r1,r2) with vertex
/// view depths (f0,f1,f2) and vertex UVs (tu*, tv*) in Q24.8:
///   d = r0*f1*f2 + r1*f2*f0 + r2*f0*f1
///   u = (r0*u0*f1*f2 + r1*u1*f2*f0 + r2*u2*f0*f1) / d
///   v = (r0*v0*f1*f2 + r1*v1*f2*f0 + r2*v2*f0*f1) / d
/// Truncating division, exact i128 integer math (no float).
fn perspUV(
    r0: i64,
    r1: i64,
    r2: i64,
    f0: i64,
    f1: i64,
    f2: i64,
    tu0: i64,
    tu1: i64,
    tu2: i64,
    tv0: i64,
    tv1: i64,
    tv2: i64,
) PerspUV {
    const p0: i128 = f0;
    const p1: i128 = f1;
    const p2: i128 = f2;
    const w1w2: i128 = p1 * p2;
    const w2w0: i128 = p2 * p0;
    const w0w1: i128 = p0 * p1;
    const rr0: i128 = r0;
    const rr1: i128 = r1;
    const rr2: i128 = r2;
    const dnum: i128 = rr0 * w1w2 + rr1 * w2w0 + rr2 * w0w1;
    if (dnum <= 0) return .{ .u = 0, .v = 0, .ok = false };
    const uq = @divTrunc(rr0 * @as(i128, tu0) * w1w2 + rr1 * @as(i128, tu1) * w2w0 + rr2 * @as(i128, tu2) * w0w1, dnum);
    const vq = @divTrunc(rr0 * @as(i128, tv0) * w1w2 + rr1 * @as(i128, tv1) * w2w0 + rr2 * @as(i128, tv2) * w0w1, dnum);
    return .{ .u = clampUv(uq), .v = clampUv(vq), .ok = true };
}

/// Rasterize the last captured frame into the module RGBA framebuffer.
pub fn renderFrame() void {
    const w: u32 = c.game_w;
    const h: u32 = c.game_h;
    last_w = w;
    last_h = h;
    last_draws = if (capture) n_draws else 0;
    last_tris = 0;
    last_tex_samples = 0;
    last_mip_max_level = 0;
    last_mip_gt0_pixels = 0;
    last_filter_mode = 0;
    last_checksum = 0;
    if (w == 0 or h == 0) return;
    if (!ensureBuffers(w, h)) return;
    const np: usize = @as(usize, w) * h;
    @memset(fb[0 .. np * 4], 0);
    if (record_levels and levmap.len >= np) @memset(levmap[0..np], 0xFF);
    if (record_samples and smap.len >= np) @memset(smap[0..np], 0xFFFFFFFF);
    var pi: usize = 0;
    while (pi < np) : (pi += 1) {
        fb[pi * 4 + 0] = BG_R;
        fb[pi * 4 + 1] = BG_G;
        fb[pi * 4 + 2] = BG_B;
        fb[pi * 4 + 3] = 255;
        zb[pi] = std.math.maxInt(i64);
    }
    if (!capture) return;

    const half_w: i32 = @intCast((w / 2) << 8);
    const half_h: i32 = @intCast((h / 2) << 8);
    const iw: i64 = @intCast(w);
    const ih: i64 = @intCast(h);

    var di: u32 = 0;
    while (di < n_draws) : (di += 1) {
        const d = draws[di];
        if (d.v_aid >= c.n_arrs) continue;
        if (c.arr_ent[d.v_aid] != 0xFF) continue;
        if (d.tile >= 0 and !disable_textures) {
            if (@as(u32, d.filter) > last_filter_mode) last_filter_mode = d.filter;
        }
        const stride_bytes: u32 = d.stride * 4;
        var nv = clipCount(d.nv, c.arr_cap[d.v_aid], stride_bytes);
        if (d.kind == 0) {
            nv -= nv % 3;
            if (nv < 3) continue;
        } else {
            if (d.i_aid >= c.n_arrs or c.arr_ent[d.i_aid] != 0xFF) continue;
            if (nv < 3) continue;
        }
        const vbase = c.arr_base[d.v_aid];
        const uvbase: u32 = if (d.kind == 2 and d.u_aid < c.n_arrs and c.arr_ent[d.u_aid] == 0xFF)
            c.arr_base[d.u_aid]
        else
            0;
        const msy = c.sinA(d.yaw);
        const mcy = c.cosA(d.yaw);

        // vertex transform / projection
        var vi: u32 = 0;
        while (vi < nv) : (vi += 1) {
            const vb = vbase + vi * stride_bytes;
            const lx: i32 = @bitCast(c.rd32(vb));
            const ly: i32 = @bitCast(c.rd32(vb + 4));
            const lz: i32 = @bitCast(c.rd32(vb + 8));
            if (d.stride == 5) {
                su[vi] = @as(i64, @as(i32, @bitCast(c.rd32(vb + 12))));
                sv[vi] = @as(i64, @as(i32, @bitCast(c.rd32(vb + 16))));
            } else if (d.kind == 2) {
                const u16v: u32 = c.rd32(uvbase + vi * 8);
                const v16v: u32 = c.rd32(uvbase + vi * 8 + 4);
                su[vi] = @intCast((@as(u64, u16v & 0xFFFF) * 256) >> 16);
                sv[vi] = @intCast((@as(u64, v16v & 0xFFFF) * 256) >> 16);
            } else {
                su[vi] = 0;
                sv[vi] = 0;
            }
            const wx = mul256(lx, mcy) -% mul256(ly, msy) +% d.mx;
            const wy = mul256(lx, msy) +% mul256(ly, mcy) +% d.my;
            const wz = lz +% d.mz;
            const dx = wx -% d.camx;
            const dy = wy -% d.camy;
            const dz = wz -% d.camz;
            const right = mul256(dx, d.vcy) -% mul256(dy, d.vsy);
            const fwd0 = mul256(dx, d.vsy) +% mul256(dy, d.vcy);
            const fwd = mul256(fwd0, d.cpit) +% mul256(dz, d.spit);
            const up = mul256(dz, d.cpit) -% mul256(fwd0, d.spit);
            sf[vi] = fwd;
            if (fwd < c.PROJ_NEAR) {
                sx[vi] = 0;
                sy[vi] = 0;
            } else {
                const sxf = half_w +% c.divF(mul256(right, half_w), fwd);
                const syf = half_h -% c.divF(mul256(up, half_w), fwd);
                sx[vi] = @intCast(sxf >> 8);
                sy[vi] = @intCast(syf >> 8);
            }
        }

        // draw triangles
        var tri: u32 = 0;
        const tri_count: u32 = if (d.kind == 0) nv / 3 else @min(d.ni, @as(u32, 0xFFFFFF)) / 3;
        const ibase: u32 = if (d.kind == 0) 0 else c.arr_base[d.i_aid];
        while (tri < tri_count) : (tri += 1) {
            var ia: u32 = tri * 3;
            var ib: u32 = tri * 3 + 1;
            var ic: u32 = tri * 3 + 2;
            if (d.kind != 0) {
                const t0: u32 = c.rd32(ibase + ia * 4);
                const t1: u32 = c.rd32(ibase + ib * 4);
                const t2: u32 = c.rd32(ibase + ic * 4);
                if (t0 >= nv or t1 >= nv or t2 >= nv) continue;
                ia = t0;
                ib = t1;
                ic = t2;
            }
            if (sf[ia] < c.PROJ_NEAR or sf[ib] < c.PROJ_NEAR or sf[ic] < c.PROJ_NEAR) continue;
            last_tris += 1;
            rasterTri(d, w, h, iw, ih, ia, ib, ic);
        }
    }

    // FNV-1a over the RGBA framebuffer
    var hsh: u64 = 0xcbf29ce484222325;
    const bytes = fb[0 .. np * 4];
    for (bytes) |b| {
        hsh ^= b;
        hsh *%= 0x100000001b3;
    }
    last_checksum = hsh;
}

fn rasterTri(d: Draw, w: u32, h: u32, iw: i64, ih: i64, ia: u32, ib: u32, ic: u32) void {
    _ = w;
    _ = h;
    const x0: i64 = @as(i64, sx[ia]) * 2;
    const y0: i64 = @as(i64, sy[ia]) * 2;
    const x1: i64 = @as(i64, sx[ib]) * 2;
    const y1: i64 = @as(i64, sy[ib]) * 2;
    const x2: i64 = @as(i64, sx[ic]) * 2;
    const y2: i64 = @as(i64, sy[ic]) * 2;
    const area: i64 = (x1 - x0) * (y2 - y0) - (x2 - x0) * (y1 - y0);
    if (area == 0) return;
    const den: i64 = if (area > 0) area else -area;
    const sign: i64 = if (area > 0) 1 else -1;

    var minx: i64 = @min(@as(i64, sx[ia]), @min(@as(i64, sx[ib]), @as(i64, sx[ic])));
    var maxx: i64 = @max(@as(i64, sx[ia]), @max(@as(i64, sx[ib]), @as(i64, sx[ic])));
    var miny: i64 = @min(@as(i64, sy[ia]), @min(@as(i64, sy[ib]), @as(i64, sy[ic])));
    var maxy: i64 = @max(@as(i64, sy[ia]), @max(@as(i64, sy[ib]), @as(i64, sy[ic])));
    if (maxx < 0 or maxy < 0 or minx >= iw or miny >= ih) return;
    minx = @max(minx, 0);
    miny = @max(miny, 0);
    maxx = @min(maxx, iw - 1);
    maxy = @min(maxy, ih - 1);

    const f0: i64 = sf[ia];
    const f1: i64 = sf[ib];
    const f2: i64 = sf[ic];
    const tu0: i64 = su[ia];
    const tu1: i64 = su[ib];
    const tu2: i64 = su[ic];
    const tv0: i64 = sv[ia];
    const tv1: i64 = sv[ib];
    const tv2: i64 = sv[ic];
    const textured = d.tile >= 0 and !disable_textures;

    // Screen-space edge-function steps per pixel step (cx or cy += 2).
    const dr0dx: i64 = 2 * sign * (y1 - y2);
    const dr0dy: i64 = 2 * sign * (x2 - x1);
    const dr1dx: i64 = 2 * sign * (y2 - y0);
    const dr1dy: i64 = 2 * sign * (x0 - x2);
    const dr2dx: i64 = 2 * sign * (y0 - y1);
    const dr2dy: i64 = 2 * sign * (x1 - x0);

    var py: i64 = miny;
    while (py <= maxy) : (py += 1) {
        const cy: i64 = py * 2 + 1;
        var px: i64 = minx;
        while (px <= maxx) : (px += 1) {
            const cx: i64 = px * 2 + 1;
            const r0: i64 = ((x1 - cx) * (y2 - cy) - (y1 - cy) * (x2 - cx)) * sign;
            if (r0 < 0) continue;
            const r1: i64 = ((x2 - cx) * (y0 - cy) - (y2 - cy) * (x0 - cx)) * sign;
            if (r1 < 0) continue;
            const r2: i64 = ((x0 - cx) * (y1 - cy) - (y0 - cy) * (x1 - cx)) * sign;
            if (r2 < 0) continue;

            const z: i64 = @divTrunc(r0 * f0 + r1 * f1 + r2 * f2, den);
            const idx: usize = @as(usize, @intCast(py)) * @as(usize, @intCast(iw)) + @as(usize, @intCast(px));
            if (z >= zb[idx]) continue;
            zb[idx] = z;

            var col: u32 = d.rgba;
            if (textured) {
                var uq: i64 = 0;
                var vq: i64 = 0;
                if (d.persp and !corrupt_perspective) {
                    const uv = perspUV(r0, r1, r2, f0, f1, f2, tu0, tu1, tu2, tv0, tv1, tv2);
                    if (uv.ok) {
                        uq = uv.u;
                        vq = uv.v;
                    } else {
                        uq = @divTrunc(r0 * tu0 + r1 * tu1 + r2 * tu2, den);
                        vq = @divTrunc(r0 * tv0 + r1 * tv1 + r2 * tv2, den);
                    }
                } else {
                    if (d.persp and corrupt_perspective) sabotage_perspective_landed = true;
                    // B1 legacy linear screen-space interpolation (also the
                    // corrupt-perspective sabotage path).
                    uq = @divTrunc(r0 * tu0 + r1 * tu1 + r2 * tu2, den);
                    vq = @divTrunc(r0 * tv0 + r1 * tv1 + r2 * tv2, den);
                }
                if (corrupt_uv) {
                    uq += 64;
                    sabotage_uv_landed = true;
                }
                if (record_samples and smap.len > idx) {
                    const tix = texatlas.nearestTexel(uq, vq, d.repeat, texatlas.TILE);
                    smap[idx] = (@as(u32, @intCast(d.tile)) << 16) | (tix.x << 8) | tix.y;
                }
                if (d.filter == 2) {
                    // Screen-space UV derivatives from the neighbouring pixel
                    // centres using the same perspective formula (not an
                    // analytic guess). Only the level choice costs extra.
                    var ur = uq;
                    var vr = vq;
                    const uvr = perspUV(r0 + dr0dx, r1 + dr1dx, r2 + dr2dx, f0, f1, f2, tu0, tu1, tu2, tv0, tv1, tv2);
                    if (uvr.ok) {
                        ur = uvr.u;
                        vr = uvr.v;
                    }
                    var ud = uq;
                    var vd = vq;
                    const uvd = perspUV(r0 + dr0dy, r1 + dr1dy, r2 + dr2dy, f0, f1, f2, tu0, tu1, tu2, tv0, tv1, tv2);
                    if (uvd.ok) {
                        ud = uvd.u;
                        vd = uvd.v;
                    }
                    var lod_q8: i32 = @intCast(texatlas.lodQ8(ur - uq, vr - vq, ud - uq, vd - vq));
                    if (corrupt_mip_level) {
                        if (lod_q8 > 0) {
                            sabotage_mip_level_landed = true;
                            lod_q8 = 0;
                        }
                    }
                    const base_level: u32 = @intCast(lod_q8 >> 8);
                    if (base_level > last_mip_max_level) last_mip_max_level = base_level;
                    if (base_level > 0) last_mip_gt0_pixels += 1;
                    if (record_levels and levmap.len > idx) levmap[idx] = @intCast(@min(base_level, 255));
                    col = texatlas.sampleTrilinear(@intCast(d.tile), uq, vq, d.repeat, lod_q8);
                } else if (d.filter == 1) {
                    col = texatlas.sampleBilinear(@intCast(d.tile), uq, vq, d.repeat, 0);
                } else {
                    col = texatlas.sampleNearest(@intCast(d.tile), uq, vq, d.repeat);
                }
                if (corrupt_atlas_sample) {
                    col ^= 0xFF000000;
                    sabotage_atlas_sample_landed = true;
                }
                last_tex_samples += 1;
            }
            writeFlatPixel(idx, col);
        }
    }
}
