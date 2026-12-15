//! B1 software texture rasterizer / capture for the textured 3D mesh gate.
//!
//! The legacy render stream stays untouched: when no material is bound to a
//! tile the old pipeline runs byte-identically. When the runner enables the
//! B1 capture path, draw3d/draw3di/draw3dit also append a snapshot of the
//! draw call; renderFrame() rasterizes those snapshots into an RGBA8
//! framebuffer with a depth buffer. Only after the depth test passes does
//! the shader branch: bound materials sample the atlas (nearest neighbour,
//! fixed-point interpolated UV), unbound draws write the flat material
//! colour at exactly the same pixel with the same depth value.
//!
//! All math is deterministic integer fixed point (Q24.8), so interpreter,
//! AOT C, LLVM and wasm agree byte-for-byte. Module state is outside c.mem
//! and never enters the hashed simulation image.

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

pub var sabotage_uv_landed: bool = false;
pub var sabotage_atlas_sample_landed: bool = false;

var fb: []u8 = &[_]u8{};
var zb: []i64 = &[_]i64{};
var last_w: u32 = 0;
var last_h: u32 = 0;
pub var last_checksum: u64 = 0;
pub var last_draws: u32 = 0;
pub var last_tris: u32 = 0;
pub var last_tex_samples: u64 = 0;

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
    last_checksum = 0;
    last_draws = 0;
    last_tris = 0;
    last_tex_samples = 0;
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

/// Rasterize the last captured frame into the module RGBA framebuffer.
pub fn renderFrame() void {
    const w: u32 = c.game_w;
    const h: u32 = c.game_h;
    last_w = w;
    last_h = h;
    last_draws = if (capture) n_draws else 0;
    last_tris = 0;
    last_tex_samples = 0;
    last_checksum = 0;
    if (w == 0 or h == 0) return;
    if (!ensureBuffers(w, h)) return;
    const np: usize = @as(usize, w) * h;
    @memset(fb[0 .. np * 4], 0);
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
                sx[vi] = sxf >> 8;
                sy[vi] = syf >> 8;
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
                var uq: i64 = @divTrunc(r0 * tu0 + r1 * tu1 + r2 * tu2, den);
                const vq: i64 = @divTrunc(r0 * tv0 + r1 * tv1 + r2 * tv2, den);
                if (corrupt_uv) {
                    uq += 64;
                    sabotage_uv_landed = true;
                }
                col = texatlas.sample(@intCast(d.tile), uq, vq, d.repeat);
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
