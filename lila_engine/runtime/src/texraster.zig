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
const builtin = @import("builtin");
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
pub var corrupt_lod_tri: bool = false;
pub var corrupt_scene_tile: bool = false;
pub var record_levels: bool = false;
pub var record_samples: bool = false;
pub var profile_mips: bool = false;

pub var sabotage_uv_landed: bool = false;
pub var sabotage_atlas_sample_landed: bool = false;
pub var sabotage_perspective_landed: bool = false;
pub var sabotage_mip_level_landed: bool = false;
pub var sabotage_lod_tri_landed: bool = false;
pub var sabotage_scene_tile_landed: bool = false;

var fb: []u8 = &[_]u8{};
var zb: []i64 = &[_]i64{};
var levmap: []u8 = &[_]u8{};
var smap: []u32 = &[_]u32{};

// B3 profiling: replay the real mode-2 per-pixel inputs for each stage. Only
// populated when the runner --tex-profile flag is on; normal gates never
// allocate or touch this.
const MAX_PROF: usize = 76800;
const ProfSample = struct {
    r0: i64, r1: i64, r2: i64,
    f0: i64, f1: i64, f2: i64,
    tu0: i64, tu1: i64, tu2: i64,
    tv0: i64, tv1: i64, tv2: i64,
    dr0dx: i64, dr1dx: i64, dr2dx: i64,
    dr0dy: i64, dr1dy: i64, dr2dy: i64,
    uq: i64, vq: i64,
    dux: i64, dvx: i64, duy: i64, dvy: i64,
    lod: u32,
    tile: u16,
    repeat: bool,
};
var prof_samples: []ProfSample = &[_]ProfSample{};
var prof_n: usize = 0;
pub var prof_sink: u64 = 0;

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
    prof_n = 0;
    sabotage_uv_landed = false;
    sabotage_atlas_sample_landed = false;
    sabotage_perspective_landed = false;
    sabotage_mip_level_landed = false;
    sabotage_lod_tri_landed = false;
    sabotage_scene_tile_landed = false;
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

/// Exact 128-bit / 64-bit unsigned division on x86_64 (dividend hi:lo in
/// rdx:rax, divisor in a register; caller guarantees hi < d so the quotient
/// fits in 64 bits). Same integer quotient as the portable i128 fallback.
fn udiv128by64(hi: u64, lo: u64, d: u64) u64 {
    var q: u64 = undefined;
    var r: u64 = undefined;
    asm volatile ("divq %[d]"
        : [q] "={rax}" (q),
          [r] "={rdx}" (r),
        : [lo] "{rax}" (lo),
          [hi] "{rdx}" (hi),
          [d] "r" (d),
    );
    return q;
}

/// Exact truncating signed division used by perspUV. On x86_64 the common
/// path is one 64-bit hardware div when the divisor fits u64 and the quotient
/// fits u64; all other inputs fall back to @divTrunc(i128, i128), so the
/// result is bit-identical to the B2 formula on every target.
fn divTruncExact(num: i128, den: i128) i128 {
    if (comptime builtin.target.cpu.arch == .x86_64) {
        if (den > 0 and den <= std.math.maxInt(u64) and num != std.math.minInt(i128)) {
            const neg = num < 0;
            const unum: u128 = @intCast(if (neg) -num else num);
            const d: u64 = @intCast(den);
            const hi: u64 = @intCast(unum >> 64);
            if (hi < d) {
                const q: u64 = udiv128by64(hi, @truncate(unum), d);
                return if (neg) -@as(i128, q) else @as(i128, q);
            }
        }
    }
    return @divTrunc(num, den);
}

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
    const uq = divTruncExact(rr0 * @as(i128, tu0) * w1w2 + rr1 * @as(i128, tu1) * w2w0 + rr2 * @as(i128, tu2) * w0w1, dnum);
    const vq = divTruncExact(rr0 * @as(i128, tv0) * w1w2 + rr1 * @as(i128, tv1) * w2w0 + rr2 * @as(i128, tv2) * w0w1, dnum);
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

    // B3 mode 3: one mip level per triangle, chosen once here from the
    // triangle's affine UV-to-pixel scale.  Reuse texatlas.lodQ8 on the
    // triangle's screen-space UV gradients and take the integer level
    // (clamped 0..7); no per-pixel derivative or second-level blend.
    var tri_level: u32 = 0;
    if (textured and d.filter == 3) {
        const px0: i64 = @as(i64, sx[ia]);
        const py0: i64 = @as(i64, sy[ia]);
        const e1x: i64 = @as(i64, sx[ib]) - px0;
        const e1y: i64 = @as(i64, sy[ib]) - py0;
        const e2x: i64 = @as(i64, sx[ic]) - px0;
        const e2y: i64 = @as(i64, sy[ic]) - py0;
        const det: i64 = e1x * e2y - e1y * e2x;
        if (det != 0) {
            const du1: i128 = @as(i128, tu1 - tu0);
            const du2: i128 = @as(i128, tu2 - tu0);
            const dv1: i128 = @as(i128, tv1 - tv0);
            const dv2: i128 = @as(i128, tv2 - tv0);
            const ddet: i128 = det;
            var dux: i128 = @divTrunc(du1 * e2y - du2 * e1y, ddet);
            var duy: i128 = @divTrunc(du2 * e1x - du1 * e2x, ddet);
            var dvx: i128 = @divTrunc(dv1 * e2y - dv2 * e1y, ddet);
            var dvy: i128 = @divTrunc(dv2 * e1x - dv1 * e2x, ddet);
            const lim: i128 = 1 << 20;
            dux = @min(@max(dux, -lim), lim);
            duy = @min(@max(duy, -lim), lim);
            dvx = @min(@max(dvx, -lim), lim);
            dvy = @min(@max(dvy, -lim), lim);
            tri_level = @min(texatlas.lodQ8(@intCast(dux), @intCast(dvx), @intCast(duy), @intCast(dvy)) >> 8, 7);
            if (corrupt_lod_tri) {
                if (tri_level > 0) {
                    sabotage_lod_tri_landed = true;
                    tri_level = 0;
                }
            }
        }
    }

    // Per-triangle setup for mode 3: resolve the tile/level once (level is
    // fixed for the whole triangle).  If corrupt_scene_tile is active the
    // sabotaged tile is prepared instead; the in-loop flag still records
    // `landed` on the first textured pixel.
    var bil_view: ?texatlas.BilinearView = null;
    if (textured and d.filter == 3) {
        const view_tile: u32 = if (corrupt_scene_tile)
            (@as(u32, @intCast(d.tile)) ^ 1)
        else
            @as(u32, @intCast(d.tile));
        bil_view = texatlas.prepareBilinear(view_tile, tri_level, d.repeat);
    }

    // Screen-space edge-function steps per pixel step (cx or cy += 2).
    const dr0dx: i64 = 2 * sign * (y1 - y2);
    const dr0dy: i64 = 2 * sign * (x2 - x1);
    const dr1dx: i64 = 2 * sign * (y2 - y0);
    const dr1dy: i64 = 2 * sign * (x0 - x2);
    const dr2dx: i64 = 2 * sign * (y0 - y1);
    const dr2dy: i64 = 2 * sign * (x1 - x0);

    // B3 exact perspective UV precompute. The formula's denominator and
    // numerators are linear in the edge weights r0,r1,r2:
    //   D = r0*f1*f2 + r1*f2*f0 + r2*f0*f1
    //   U = r0*tu0*f1*f2 + ...   V likewise
    // So precompute the coefficient vectors once per triangle, initialize
    // D/U/V once per scanline and step them by constant additions per pixel.
    // This removes all per-pixel i128 multiplies while producing the exact
    // same integer numerator and denominator (hence the exact same truncated
    // quotient as perspUV) for modes 0..3.
    const use_persp = textured and d.persp and !corrupt_perspective;
    var pc0: i128 = 0;
    var pc1: i128 = 0;
    var pc2: i128 = 0;
    var pu0: i128 = 0;
    var pu1: i128 = 0;
    var pu2: i128 = 0;
    var pv0: i128 = 0;
    var pv1: i128 = 0;
    var pv2: i128 = 0;
    var stepDdx: i128 = 0;
    var stepUdx: i128 = 0;
    var stepVdx: i128 = 0;
    var stepDdy: i128 = 0;
    var stepUdy: i128 = 0;
    var stepVdy: i128 = 0;
    if (use_persp) {
        pc0 = @as(i128, f1) * @as(i128, f2);
        pc1 = @as(i128, f2) * @as(i128, f0);
        pc2 = @as(i128, f0) * @as(i128, f1);
        pu0 = pc0 * @as(i128, tu0);
        pu1 = pc1 * @as(i128, tu1);
        pu2 = pc2 * @as(i128, tu2);
        pv0 = pc0 * @as(i128, tv0);
        pv1 = pc1 * @as(i128, tv1);
        pv2 = pc2 * @as(i128, tv2);
        stepDdx = @as(i128, dr0dx) * pc0 + @as(i128, dr1dx) * pc1 + @as(i128, dr2dx) * pc2;
        stepUdx = @as(i128, dr0dx) * pu0 + @as(i128, dr1dx) * pu1 + @as(i128, dr2dx) * pu2;
        stepVdx = @as(i128, dr0dx) * pv0 + @as(i128, dr1dx) * pv1 + @as(i128, dr2dx) * pv2;
        stepDdy = @as(i128, dr0dy) * pc0 + @as(i128, dr1dy) * pc1 + @as(i128, dr2dy) * pc2;
        stepUdy = @as(i128, dr0dy) * pu0 + @as(i128, dr1dy) * pu1 + @as(i128, dr2dy) * pu2;
        stepVdy = @as(i128, dr0dy) * pv0 + @as(i128, dr1dy) * pv1 + @as(i128, dr2dy) * pv2;
    }

    var py: i64 = miny;
    while (py <= maxy) : (py += 1) {
        const cy: i64 = py * 2 + 1;
        var curD: i128 = 0;
        var curU: i128 = 0;
        var curV: i128 = 0;
        if (use_persp) {
            const cx0: i64 = minx * 2 + 1;
            const rr0: i64 = ((x1 - cx0) * (y2 - cy) - (y1 - cy) * (x2 - cx0)) * sign;
            const rr1: i64 = ((x2 - cx0) * (y0 - cy) - (y2 - cy) * (x0 - cx0)) * sign;
            const rr2: i64 = ((x0 - cx0) * (y1 - cy) - (y0 - cy) * (x1 - cx0)) * sign;
            curD = @as(i128, rr0) * pc0 + @as(i128, rr1) * pc1 + @as(i128, rr2) * pc2;
            curU = @as(i128, rr0) * pu0 + @as(i128, rr1) * pu1 + @as(i128, rr2) * pu2;
            curV = @as(i128, rr0) * pv0 + @as(i128, rr1) * pv1 + @as(i128, rr2) * pv2;
        }
        var px: i64 = minx;
        while (px <= maxx) : (px += 1) {
            const cx: i64 = px * 2 + 1;
            const r0: i64 = ((x1 - cx) * (y2 - cy) - (y1 - cy) * (x2 - cx)) * sign;
            const r1: i64 = ((x2 - cx) * (y0 - cy) - (y2 - cy) * (x0 - cx)) * sign;
            const r2: i64 = ((x0 - cx) * (y1 - cy) - (y0 - cy) * (x1 - cx)) * sign;
            if (r0 >= 0 and r1 >= 0 and r2 >= 0) {
                const z: i64 = @divTrunc(r0 * f0 + r1 * f1 + r2 * f2, den);
                const idx: usize = @as(usize, @intCast(py)) * @as(usize, @intCast(iw)) + @as(usize, @intCast(px));
                if (z < zb[idx]) {
                    zb[idx] = z;
                    var col: u32 = d.rgba;
                    if (textured) {
                        var uq: i64 = 0;
                        var vq: i64 = 0;
                        if (use_persp) {
                            if (curD > 0) {
                                uq = clampUv(divTruncExact(curU, curD));
                                vq = clampUv(divTruncExact(curV, curD));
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
                        if (d.filter == 3) {
                            if (tri_level > last_mip_max_level) last_mip_max_level = tri_level;
                            if (tri_level > 0) last_mip_gt0_pixels += 1;
                            if (record_levels and levmap.len > idx) levmap[idx] = @intCast(@min(tri_level, 255));
                            if (corrupt_scene_tile) sabotage_scene_tile_landed = true;
                            if (bil_view) |bv| {
                                col = texatlas.sampleBilinearView(bv, uq, vq);
                            } else {
                                var tsel: u32 = @intCast(d.tile);
                                if (corrupt_scene_tile) tsel ^= 1;
                                col = texatlas.sampleBilinear(tsel, uq, vq, d.repeat, tri_level);
                            }
                        } else if (d.filter == 2) {
                            // Screen-space UV derivatives from the neighbouring
                            // pixel centres using the same perspective formula.
                            var ur = uq;
                            var vr = vq;
                            var ud = uq;
                            var vd = vq;
                            if (use_persp) {
                                const drD = curD + stepDdx;
                                if (drD > 0) {
                                    ur = clampUv(divTruncExact(curU + stepUdx, drD));
                                    vr = clampUv(divTruncExact(curV + stepVdx, drD));
                                }
                                const ddD = curD + stepDdy;
                                if (ddD > 0) {
                                    ud = clampUv(divTruncExact(curU + stepUdy, ddD));
                                    vd = clampUv(divTruncExact(curV + stepVdy, ddD));
                                }
                            } else {
                                const uvr = perspUV(r0 + dr0dx, r1 + dr1dx, r2 + dr2dx, f0, f1, f2, tu0, tu1, tu2, tv0, tv1, tv2);
                                if (uvr.ok) {
                                    ur = uvr.u;
                                    vr = uvr.v;
                                }
                                const uvd = perspUV(r0 + dr0dy, r1 + dr1dy, r2 + dr2dy, f0, f1, f2, tu0, tu1, tu2, tv0, tv1, tv2);
                                if (uvd.ok) {
                                    ud = uvd.u;
                                    vd = uvd.v;
                                }
                            }
                            var lod_q8: i32 = @intCast(texatlas.lodQ8(ur - uq, vr - vq, ud - uq, vd - vq));
                            if (corrupt_mip_level) {
                                if (lod_q8 > 0) {
                                    sabotage_mip_level_landed = true;
                                    lod_q8 = 0;
                                }
                            }
                            if (profile_mips and prof_n < MAX_PROF) {
                                if (prof_samples.len < MAX_PROF) {
                                    prof_samples = std.heap.page_allocator.alloc(ProfSample, MAX_PROF) catch &[_]ProfSample{};
                                }
                                if (prof_samples.len >= MAX_PROF) {
                                    prof_samples[prof_n] = .{
                                        .r0 = r0, .r1 = r1, .r2 = r2,
                                        .f0 = f0, .f1 = f1, .f2 = f2,
                                        .tu0 = tu0, .tu1 = tu1, .tu2 = tu2,
                                        .tv0 = tv0, .tv1 = tv1, .tv2 = tv2,
                                        .dr0dx = dr0dx, .dr1dx = dr1dx, .dr2dx = dr2dx,
                                        .dr0dy = dr0dy, .dr1dy = dr1dy, .dr2dy = dr2dy,
                                        .uq = uq, .vq = vq,
                                        .dux = ur - uq, .dvx = vr - vq,
                                        .duy = ud - uq, .dvy = vd - vq,
                                        .lod = @intCast(lod_q8),
                                        .tile = @intCast(d.tile),
                                        .repeat = d.repeat,
                                    };
                                    prof_n += 1;
                                }
                            }
                            const base_level: u32 = @intCast(lod_q8 >> 8);
                            if (base_level > last_mip_max_level) last_mip_max_level = base_level;
                            if (base_level > 0) last_mip_gt0_pixels += 1;
                            if (record_levels and levmap.len > idx) levmap[idx] = @intCast(@min(base_level, 255));
                            col = texatlas.sampleTrilinear(@intCast(d.tile), uq, vq, d.repeat, lod_q8);
                        } else if (d.filter == 1) {
                            var tsel: u32 = @intCast(d.tile);
                            if (corrupt_scene_tile) {
                                tsel ^= 1;
                                sabotage_scene_tile_landed = true;
                            }
                            col = texatlas.sampleBilinear(tsel, uq, vq, d.repeat, 0);
                        } else {
                            var tsel: u32 = @intCast(d.tile);
                            if (corrupt_scene_tile) {
                                tsel ^= 1;
                                sabotage_scene_tile_landed = true;
                            }
                            col = texatlas.sampleNearest(tsel, uq, vq, d.repeat);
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
            if (use_persp) {
                curD += stepDdx;
                curU += stepUdx;
                curV += stepVdx;
            }
        }
    }
}

// ---------------- B3 mips path profiling (--tex-profile) -------------------
//
// Replays the actual mode-2 per-pixel inputs captured during the frame. Each
// stage runs the same integer code the rasterizer runs, 20 times over the
// captured sample list, and reports the average nanoseconds for one frame.
// fetch_hot uses mask 63 (every atlas load hits the first L1 line); the same
// load instruction stream with the real addresses (mask all ones) gives
// fetch_real; cache_ns = fetch_real - fetch_hot is the measured atlas cache
// miss cost. math_ns = full_ns - fetch_real_ns is the blend arithmetic.
fn clockNs() u64 {
    if (comptime builtin.target.cpu.arch.isWasm()) return 0;
    var ts: std.os.linux.timespec = undefined;
    _ = std.os.linux.clock_gettime(.MONOTONIC, &ts);
    return @as(u64, @intCast(ts.sec)) * 1_000_000_000 + @as(u64, @intCast(ts.nsec));
}

pub const MipsProfile = struct {
    samples: u64 = 0,
    passes: u32 = 0,
    primary_ns: u64 = 0,
    derivative_ns: u64 = 0,
    level_ns: u64 = 0,
    fetch_hot_ns: u64 = 0,
    cache_ns: i64 = 0,
    fetch_real_ns: u64 = 0,
    math_ns: u64 = 0,
    full_ns: u64 = 0,
    sum_ns: u64 = 0,
};

pub fn profileMips() MipsProfile {
    var out = MipsProfile{};
    const n = prof_n;
    if (n == 0 or builtin.target.cpu.arch.isWasm()) return out;
    const passes: u32 = 20;
    out.samples = @intCast(n);
    out.passes = passes;
    const real_mask: u32 = 0xFFFFFFFF;
    const hot_mask: u32 = 63;

    // Warm code and atlas pages once without collecting.
    var wi: usize = 0;
    while (wi < n) : (wi += 1) {
        const s = &prof_samples[wi];
        const uv = perspUV(s.r0, s.r1, s.r2, s.f0, s.f1, s.f2, s.tu0, s.tu1, s.tu2, s.tv0, s.tv1, s.tv2);
        prof_sink +%= @bitCast(uv.u ^ uv.v);
        prof_sink +%= texatlas.sampleTrilinearMasked(s.tile, s.uq, s.vq, s.repeat, @intCast(s.lod), real_mask);
    }

    // 1. Primary perspective UV (shared setup for every B2/B3 textured pixel).
    var t0 = clockNs();
    var p: u32 = 0;
    while (p < passes) : (p += 1) {
        var i: usize = 0;
        while (i < n) : (i += 1) {
            const s = &prof_samples[i];
            const uv = perspUV(s.r0, s.r1, s.r2, s.f0, s.f1, s.f2, s.tu0, s.tu1, s.tu2, s.tv0, s.tv1, s.tv2);
            prof_sink +%= @bitCast(uv.u ^ uv.v ^ @as(i64, @intFromBool(uv.ok)));
        }
    }
    out.primary_ns = (clockNs() - t0) / passes;

    // 2. Per-pixel UV derivative: the two neighbour perspective-UV calls.
    t0 = clockNs();
    p = 0;
    while (p < passes) : (p += 1) {
        var i: usize = 0;
        while (i < n) : (i += 1) {
            const s = &prof_samples[i];
            const ur = perspUV(s.r0 + s.dr0dx, s.r1 + s.dr1dx, s.r2 + s.dr2dx, s.f0, s.f1, s.f2, s.tu0, s.tu1, s.tu2, s.tv0, s.tv1, s.tv2);
            const ud = perspUV(s.r0 + s.dr0dy, s.r1 + s.dr1dy, s.r2 + s.dr2dy, s.f0, s.f1, s.f2, s.tu0, s.tu1, s.tu2, s.tv0, s.tv1, s.tv2);
            prof_sink +%= @bitCast(ur.u ^ ur.v ^ ud.u ^ ud.v ^ @as(i64, @intFromBool(ur.ok and ud.ok)));
        }
    }
    out.derivative_ns = (clockNs() - t0) / passes;

    // 3. Level choice: integer sqrt + 8-bit log2 (lodQ8).
    t0 = clockNs();
    p = 0;
    while (p < passes) : (p += 1) {
        var i: usize = 0;
        while (i < n) : (i += 1) {
            const s = &prof_samples[i];
            prof_sink +%= texatlas.lodQ8(s.dux, s.dvx, s.duy, s.dvy);
        }
    }
    out.level_ns = (clockNs() - t0) / passes;

    // 4a. Two-level atlas fetch with hot (mask 63) addresses.
    t0 = clockNs();
    p = 0;
    while (p < passes) : (p += 1) {
        var i: usize = 0;
        while (i < n) : (i += 1) {
            const s = &prof_samples[i];
            prof_sink +%= texatlas.profileFetchOnly(s.tile, s.uq, s.vq, s.repeat, @intCast(s.lod), hot_mask);
        }
    }
    out.fetch_hot_ns = (clockNs() - t0) / passes;

    // 4b. Two-level atlas fetch with the real addresses.
    t0 = clockNs();
    p = 0;
    while (p < passes) : (p += 1) {
        var i: usize = 0;
        while (i < n) : (i += 1) {
            const s = &prof_samples[i];
            prof_sink +%= texatlas.profileFetchOnly(s.tile, s.uq, s.vq, s.repeat, @intCast(s.lod), real_mask);
        }
    }
    out.fetch_real_ns = (clockNs() - t0) / passes;
    out.cache_ns = if (out.fetch_real_ns >= out.fetch_hot_ns)
        @intCast(out.fetch_real_ns - out.fetch_hot_ns)
    else
        -@as(i64, @intCast(out.fetch_hot_ns - out.fetch_real_ns));

    // 5. Full trilinear sample (fetch + coordinate math + blend math).
    t0 = clockNs();
    p = 0;
    while (p < passes) : (p += 1) {
        var i: usize = 0;
        while (i < n) : (i += 1) {
            const s = &prof_samples[i];
            prof_sink +%= texatlas.sampleTrilinearMasked(s.tile, s.uq, s.vq, s.repeat, @intCast(s.lod), real_mask);
        }
    }
    out.full_ns = (clockNs() - t0) / passes;

    out.math_ns = if (out.full_ns >= out.fetch_real_ns) out.full_ns - out.fetch_real_ns else 0;
    out.sum_ns = out.primary_ns + out.derivative_ns + out.level_ns + out.full_ns;
    return out;
}
