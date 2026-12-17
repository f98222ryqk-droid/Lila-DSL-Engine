//! B1/B2 texture atlas: RGBA8 pixels + a deterministic mip chain in its own
//! OutArena section `.atlas`, outside c.mem. It holds 16 tiles of 128x128.
//!
//! Layout (all byte offsets fixed and documented in docs/TEXTURE.md):
//!   level 0 (128x128) tile t @ t * 65536                 (1,048,576 B total)
//!   level 1 ( 64x 64) tile t @ 1,048,576 + t * 16384
//!   level 2 ( 32x 32) tile t @ 1,310,720 + t * 4096
//!   level 3 ( 16x 16) tile t @ 1,376,256 + t * 1024
//!   level 4 (  8x  8) tile t @ 1,392,640 + t * 256
//!   level 5 (  4x  4) tile t @ 1,396,736 + t * 64
//!   level 6 (  2x  2) tile t @ 1,397,760 + t * 16
//!   level 7 (  1x  1) tile t @ 1,398,016 + t * 4
//!   total 1,398,080 bytes (1,048,576 + 262,144 + 65,536 + 16,384 +
//!                          4,096 + 1,024 + 256 + 64).
//!
//! Default all tiles are a 4x4 checker in two greys (light 208, dark 64),
//! 32x32 cells; each tile also gets its 8-level mip chain. Cart pixels arrive
//! as raw u32 RGBA cells (0xRRGGBBAA) from a global array and are
//! nearest-scaled to 128x128, then the mip chain is built at TEX_SET time.
//!
//! Module state is outside c.mem: it never enters the hashed state image.

const std = @import("std");
const builtin = @import("builtin");
const c = @import("core.zig");
const out_arena = @import("out_arena.zig");
const layout = @import("layout.zig");

pub const ATLAS_W: u32 = 512;
pub const ATLAS_H: u32 = 512;
pub const TILE: u32 = 128;
pub const MAX_TILES: u32 = 16;
pub const TILE_BYTES: u32 = TILE * TILE * 4;
pub const LEVELS: u32 = 8;
pub const MAX_ARRAYS: u32 = 64;
pub const ATLAS_BYTES: u32 = 1_398_080;

/// Fixed byte offset of each mip level's region (before the tile stride).
pub const LEVEL_BASE: [LEVELS]u32 = .{
    0,
    1_048_576,
    1_310_720,
    1_376_256,
    1_392_640,
    1_396_736,
    1_397_760,
    1_398_016,
};

const GREY_LIGHT: u8 = 208;
const GREY_DARK: u8 = 64;

var bind_tile: [MAX_ARRAYS]i16 = [_]i16{-1} ** MAX_ARRAYS;
var bind_repeat: [MAX_ARRAYS]bool = [_]bool{false} ** MAX_ARRAYS;
var bind_filter: [MAX_ARRAYS]u8 = [_]u8{0} ** MAX_ARRAYS;
var bind_persp: [MAX_ARRAYS]bool = [_]bool{false} ** MAX_ARRAYS;
var ready: bool = false;
var atlas_ptr: ?[*]u8 = null;
var level_base_tab: [MAX_TILES * LEVELS]u32 = [_]u32{0} ** (MAX_TILES * LEVELS);

/// Reset the atlas bindings for a new cartridge. The atlas bytes are
/// (re)initialized lazily by ensure() only when a cart uses a texture.
pub fn reset() void {
    bind_tile = [_]i16{-1} ** MAX_ARRAYS;
    bind_repeat = [_]bool{false} ** MAX_ARRAYS;
    bind_filter = [_]u8{0} ** MAX_ARRAYS;
    bind_persp = [_]bool{false} ** MAX_ARRAYS;
    ready = false;
    atlas_ptr = null;
}

pub fn levelDim(level: u32) u32 {
    return TILE >> @intCast(level);
}

pub fn levelBytes(level: u32) u32 {
    const d = levelDim(level);
    return d * d * 4;
}

pub fn levelOffset(tile: u32, level: u32) u32 {
    return LEVEL_BASE[level] + tile * levelBytes(level);
}

pub fn ensure() void {
    if (ready) return;
    if (out_arena.reservedBytes(.atlas) < ATLAS_BYTES) {
        out_arena.reserve(.atlas, ATLAS_BYTES) catch return;
    }
    atlas_ptr = out_arena.ptr(.atlas, 0) catch null;
    initChecker();
    var tt: u32 = 0;
    while (tt < MAX_TILES) : (tt += 1) {
        var ll: u32 = 0;
        while (ll < LEVELS) : (ll += 1) {
            level_base_tab[tt * LEVELS + ll] = levelOffset(tt, ll);
        }
    }
    ready = true;
}

fn initChecker() void {
    var row: [TILE * 4]u8 = undefined;
    var t: u32 = 0;
    while (t < MAX_TILES) : (t += 1) {
        var y: u32 = 0;
        while (y < TILE) : (y += 1) {
            var x: u32 = 0;
            while (x < TILE) : (x += 1) {
                const light = (((x / 32) + (y / 32)) & 1) == 0;
                const g: u8 = if (light) GREY_LIGHT else GREY_DARK;
                row[x * 4 + 0] = g;
                row[x * 4 + 1] = g;
                row[x * 4 + 2] = g;
                row[x * 4 + 3] = 255;
            }
            out_arena.put(.atlas, levelOffset(t, 0) + y * TILE * 4, row[0 .. TILE * 4]) catch {};
        }
        buildMips(t);
    }
}

fn byteAt(off: u32) u8 {
    if (atlas_ptr) |p| return p[off];
    const p = out_arena.ptr(.atlas, off) catch return 0;
    return p[0];
}

inline fn readColorAt(off: u32) u32 {
    // Native atlas: one pointer check and four contiguous byte loads per
    // texel (the same bytes readColorAt used to assemble through byteAt).
    if (atlas_ptr) |p| {
        return (@as(u32, p[off]) << 24) | (@as(u32, p[off + 1]) << 16) |
            (@as(u32, p[off + 2]) << 8) | @as(u32, p[off + 3]);
    }
    return (@as(u32, byteAt(off)) << 24) | (@as(u32, byteAt(off + 1)) << 16) |
        (@as(u32, byteAt(off + 2)) << 8) | @as(u32, byteAt(off + 3));
}

/// Build levels 1..7 for one tile from level 0. Each texel is the 2x2 box
/// average of the previous level in integer math, per RGBA channel:
///   out = (a + b + c + d + 2) >> 2   (round half up; floor((sum+2)/4)).
fn buildMips(tile: u32) void {
    var row: [TILE * 4]u8 = undefined;
    var level: u32 = 1;
    while (level < LEVELS) : (level += 1) {
        const src_dim = levelDim(level - 1);
        const dst_dim = levelDim(level);
        const src_off = levelOffset(tile, level - 1);
        const dst_off = levelOffset(tile, level);
        var y: u32 = 0;
        while (y < dst_dim) : (y += 1) {
            const sy = y * 2;
            var x: u32 = 0;
            while (x < dst_dim) : (x += 1) {
                const sx = x * 2;
                const o00 = src_off + (sy * src_dim + sx) * 4;
                const o10 = src_off + (sy * src_dim + sx + 1) * 4;
                const o01 = src_off + ((sy + 1) * src_dim + sx) * 4;
                const o11 = src_off + ((sy + 1) * src_dim + sx + 1) * 4;
                var ch: u32 = 0;
                while (ch < 4) : (ch += 1) {
                    const sum: u32 = @as(u32, byteAt(o00 + ch)) + byteAt(o10 + ch) +
                        byteAt(o01 + ch) + byteAt(o11 + ch);
                    row[x * 4 + ch] = @intCast((sum + 2) >> 2);
                }
            }
            out_arena.put(.atlas, dst_off + y * dst_dim * 4, row[0 .. dst_dim * 4]) catch {};
        }
    }
}

/// Bind a mesh material to an atlas tile.
/// flags layout (the `repeat` stack value of MESH_TILE):
///   bit 0      repeat (0 clamp, 1 wrap)
///   bits 1..2  filter mode 0 nearest, 1 bilinear, 2 trilinear, 3 per-triangle mip level (B2/B3)
///   bit 3      B2/B3 perspective-correct path + filter bits enabled
/// A legacy 3-argument mesh_tile call pushes only 0/1 (bit 3 clear): it
/// keeps B1's exact linear-UV nearest behaviour so old carts do not change.
/// tile outside 0..15 (e.g. -1) removes the binding.
pub fn bindMaterial(verts: i32, tile: i32, flags: i32) void {
    if (verts < 0 or verts >= MAX_ARRAYS) return;
    const id: usize = @intCast(verts);
    if (tile < 0 or tile >= MAX_TILES) {
        bind_tile[id] = -1;
        bind_repeat[id] = false;
        bind_filter[id] = 0;
        bind_persp[id] = false;
        return;
    }
    ensure();
    bind_tile[id] = @intCast(tile);
    bind_repeat[id] = (flags & 1) != 0;
    if ((flags & 8) != 0) {
        bind_persp[id] = true;
        const fm: i32 = (flags >> 1) & 3;
        bind_filter[id] = @intCast(@min(@max(fm, 0), 3));
    } else {
        bind_persp[id] = false;
        bind_filter[id] = 0;
    }
}

pub fn isBound(verts: u32) bool {
    if (verts >= MAX_ARRAYS) return false;
    return bind_tile[verts] >= 0;
}

pub fn tileOf(verts: u32) i16 {
    if (verts >= MAX_ARRAYS) return -1;
    return bind_tile[verts];
}

pub fn repeatOf(verts: u32) bool {
    if (verts >= MAX_ARRAYS) return false;
    return bind_repeat[verts];
}

pub fn filterOf(verts: u32) u8 {
    if (verts >= MAX_ARRAYS) return 0;
    return bind_filter[verts];
}

pub fn perspectiveOf(verts: u32) bool {
    if (verts >= MAX_ARRAYS) return false;
    return bind_persp[verts];
}

/// Row stride in cells for a mesh vertex array: 5 (x,y,z,u,v) when bound,
/// 3 (x,y,z) when unbound. Calls without a material stay byte-identical.
pub fn strideCells(verts: u32) u32 {
    return if (isBound(verts)) 5 else 3;
}

/// Copy w*h raw RGBA u32 cells from a global array into tile, nearest-scaled
/// to 128x128, then regenerate that tile's mip chain. Invalid arguments are
/// a soft no-op (the no-trap contract).
pub fn setTile(tile: i32, src_arr: i32, off: i32, w: i32, h: i32) void {
    if (tile < 0 or tile >= MAX_TILES) return;
    if (w < 1 or w > TILE or h < 1 or h > TILE) return;
    if (src_arr < 0 or @as(u32, @bitCast(src_arr)) >= c.n_arrs) return;
    const sid: u32 = @intCast(src_arr);
    if (c.arr_ent[sid] != 0xFF) return;
    if (off < 0) return;
    const ww: u32 = @intCast(w);
    const hh: u32 = @intCast(h);
    const cells: u32 = ww * hh;
    const uoff: u32 = @intCast(off);
    if (uoff > c.arr_cap[sid] or cells > c.arr_cap[sid] - uoff) return;
    ensure();
    const base = c.arr_base[sid] + uoff * 4;
    var row: [TILE * 4]u8 = undefined;
    var y: u32 = 0;
    const tid: u32 = @intCast(tile);
    while (y < TILE) : (y += 1) {
        const sy: u32 = (y * hh) / TILE;
        var x: u32 = 0;
        while (x < TILE) : (x += 1) {
            const sx: u32 = (x * ww) / TILE;
            const cell: u32 = c.rd32(base + (sy * ww + sx) * 4);
            row[x * 4 + 0] = @truncate(cell >> 24);
            row[x * 4 + 1] = @truncate(cell >> 16);
            row[x * 4 + 2] = @truncate(cell >> 8);
            row[x * 4 + 3] = @truncate(cell);
        }
        out_arena.put(.atlas, levelOffset(tid, 0) + y * TILE * 4, row[0 .. TILE * 4]) catch {};
    }
    buildMips(tid);
}

pub const TexelIndex = struct { x: u32, y: u32 };

/// Nearest texel index in a level (B1 rule: UV Q24.8, repeat wraps mod 256
/// and clamp clamps to 0..255, then texel = (u_q * dim) / 256).
pub fn nearestTexel(u_q: i64, v_q: i64, repeat: bool, dim: u32) TexelIndex {
    var uu = u_q;
    var vv = v_q;
    if (repeat) {
        uu = @mod(uu, 256);
        vv = @mod(vv, 256);
    } else {
        uu = @min(@max(uu, 0), 255);
        vv = @min(@max(vv, 0), 255);
    }
    const d: i64 = @intCast(dim);
    const x: i64 = @divTrunc(uu * d, 256);
    const y: i64 = @divTrunc(vv * d, 256);
    return .{ .x = @intCast(@min(@max(x, 0), d - 1)), .y = @intCast(@min(@max(y, 0), d - 1)) };
}

/// Nearest-neighbour level-0 sample (B1 exact). UV coordinates are Q24.8
/// fixed values (256 == 1.0).
pub fn sampleNearest(tile: u32, u_q: i64, v_q: i64, repeat: bool) u32 {
    ensure();
    if (tile >= MAX_TILES) return 0xFF0000FF;
    const t = nearestTexel(u_q, v_q, repeat, TILE);
    const off: u32 = levelOffset(tile, 0) + t.y * TILE * 4 + t.x * 4;
    return readColorAt(off);
}

/// Back-compat B1 name: nearest-neighbour level-0 sample.
pub fn sample(tile: u32, u_q: i64, v_q: i64, repeat: bool) u32 {
    return sampleNearest(tile, u_q, v_q, repeat);
}

inline fn wrapOrClamp1(u_q: i64, repeat: bool) i64 {
    if (repeat) return @as(i64, @intCast(@as(u64, @bitCast(u_q)) & 255));
    return @min(@max(u_q, 0), 255);
}

/// Bilinear sample at one mip level in pure Q16 integer math.
///
/// Coordinate rule (documented in docs/TEXTURE.md):
///   uu = repeat ? mod(u_q, 256) : clamp(u_q, 0, 255)
///   x_q16 = uu * dim * 256            (dim = level width 128>>level)
///   x0 = x_q16 >> 16, fx = x_q16 & 0xFFFF
///   x1 = repeat ? (x0 + 1) & (dim - 1) : min(x0 + 1, dim - 1)  (x0 clamped to dim-1)
/// Same for y. Each channel is blended separately (two stages, Q16 weights):
///   top = (c00*(65536-fx) + c10*fx + 32768) >> 16
///   bot = (c01*(65536-fx) + c11*fx + 32768) >> 16
///   out = (top*(65536-fy) + bot*fy + 32768) >> 16
/// Every sum is non-negative; the +32768 is round-half-up.
pub fn sampleBilinear(tile: u32, u_q: i64, v_q: i64, repeat: bool, level_in: u32) u32 {
    ensure();
    if (tile >= MAX_TILES) return 0xFF0000FF;
    const level: u32 = @min(level_in, LEVELS - 1);
    const dim: i64 = @intCast(levelDim(level));
    const uu = wrapOrClamp1(u_q, repeat);
    const vv = wrapOrClamp1(v_q, repeat);
    // x_q16 = u_q(Q8) * dim(Q16) / 256(Q8) * 65536(Q16) = uu * dim * 256
    const x_q16: i64 = uu * dim * 256;
    const y_q16: i64 = vv * dim * 256;
    var x0: i64 = x_q16 >> 16;
    var y0: i64 = y_q16 >> 16;
    if (x0 >= dim) x0 = dim - 1;
    if (y0 >= dim) y0 = dim - 1;
    const x1: i64 = if (repeat) (x0 + 1) & (dim - 1) else @min(x0 + 1, dim - 1);
    const y1: i64 = if (repeat) (y0 + 1) & (dim - 1) else @min(y0 + 1, dim - 1);
    const fx: u32 = @intCast(x_q16 & 0xFFFF);
    const fy: u32 = @intCast(y_q16 & 0xFFFF);
    const w0: u32 = 65536 - fx;
    const w1: u32 = fx;

    const base: u32 = levelOffset(tile, level);
    const o00: u32 = base + @as(u32, @intCast(y0 * dim + x0)) * 4;
    const o10: u32 = base + @as(u32, @intCast(y0 * dim + x1)) * 4;
    const o01: u32 = base + @as(u32, @intCast(y1 * dim + x0)) * 4;
    const o11: u32 = base + @as(u32, @intCast(y1 * dim + x1)) * 4;
    const p00: u32 = readColorAt(o00);
    const p10: u32 = readColorAt(o10);
    const p01: u32 = readColorAt(o01);
    const p11: u32 = readColorAt(o11);

    var out: u32 = 0;
    inline for ([4]u5{ 24, 16, 8, 0 }) |shift| {
        const c00: u32 = (p00 >> shift) & 0xFF;
        const c10: u32 = (p10 >> shift) & 0xFF;
        const c01: u32 = (p01 >> shift) & 0xFF;
        const c11: u32 = (p11 >> shift) & 0xFF;
        const top: u32 = (c00 * w0 + c10 * w1 + 32768) >> 16;
        const bot: u32 = (c01 * w0 + c11 * w1 + 32768) >> 16;
        const val: u32 = (top * (65536 - fy) + bot * fy + 32768) >> 16;
        out = (out << 8) | @min(val, 255);
    }
    return out;
}

/// Fast path for repeat sampling on the native atlas: same coordinate rule
/// and same integer blend as sampleBilinear(tile, u_q, v_q, true, level),
/// with 32-bit math and one atlas pointer instead of four optional reads.
// The atlas is stored R,G,B,A in memory; a little-endian u32 load has R in
// its low byte. Blend raw words and swap once on the result instead of
// swapping all four inputs.
inline fn blendRawScalar(p00: u32, p10: u32, p01: u32, p11: u32, fx: u32, fy: u32, w0: u32, comptime with_alpha: bool) u32 {
    var out: u32 = 0;
    const shifts: [4]u5 = if (with_alpha) .{ 24, 16, 8, 0 } else .{ 16, 8, 0, 0 };
    const n: usize = if (with_alpha) 4 else 3;
    var i: usize = 0;
    while (i < n) : (i += 1) {
        const shift = shifts[i];
        const c00: u32 = (p00 >> shift) & 0xFF;
        const c10: u32 = (p10 >> shift) & 0xFF;
        const c01: u32 = (p01 >> shift) & 0xFF;
        const c11: u32 = (p11 >> shift) & 0xFF;
        const top: u32 = (c00 * w0 + c10 * fx + 32768) >> 16;
        const bot: u32 = (c01 * w0 + c11 * fx + 32768) >> 16;
        const val: u32 = (top * (65536 - fy) + bot * fy + 32768) >> 16;
        out = (out << 8) | @min(val, 255);
    }
    return @byteSwap(out);
}
inline fn blendRepeat4Raw(p00: u32, p10: u32, p01: u32, p11: u32, fx: u32, fy: u32, w0: u32) u32 {
    return blendRawScalar(p00, p10, p01, p11, fx, fy, w0, true);
}

inline fn blendRepeat3Raw(p00: u32, p10: u32, p01: u32, p11: u32, fx: u32, fy: u32, w0: u32) u32 {
    return blendRawScalar(p00, p10, p01, p11, fx, fy, w0, false);
}
inline fn blendRepeat3FastRaw(p00: u32, p10: u32, p01: u32, p11: u32, fx: u32, fy: u32, w0: u32) u32 {
    var out: u32 = 0;
    inline for ([3]u5{ 16, 8, 0 }) |shift| {
        const c00: u32 = (p00 >> shift) & 0xFF;
        const c10: u32 = (p10 >> shift) & 0xFF;
        const c01: u32 = (p01 >> shift) & 0xFF;
        const c11: u32 = (p11 >> shift) & 0xFF;
        const top: u32 = (c00 * w0 + c10 * fx + 32768) >> 16;
        const bot: u32 = (c01 * w0 + c11 * fx + 32768) >> 16;
        const val: u32 = (top * (65536 - fy) + bot * fy + 32768) >> 16;
        out = (out << 8) | val;
    }
    return @byteSwap(out);
}

pub inline fn sampleBilinearRepeat(tile: u32, u_q: i64, v_q: i64, level_in: u32) u32 {
    return sampleBilinearRepeatImpl(tile, u_q, v_q, level_in, true, false);
}

/// Colour-only repeat sample: the shade path reads no alpha, so the low byte
/// is zero and the alpha blend is skipped.
pub inline fn sampleBilinearRepeatRGB(tile: u32, u_q: i64, v_q: i64, level_in: u32) u32 {
    return sampleBilinearRepeatImpl(tile, u_q, v_q, level_in, false, false);
}

/// The caller has already ensured the atlas and checked tile < 8.
pub inline fn sampleBilinearRepeatFastRGB(tile: u32, u_q: i64, v_q: i64, level_in: u32) u32 {
    return sampleBilinearRepeatImpl(tile, u_q, v_q, level_in, false, true);
}

inline fn sampleBilinearRepeatImpl(tile: u32, u_q: i64, v_q: i64, level_in: u32, comptime with_alpha: bool, comptime fast: bool) u32 {
    if (!fast) {
        if (!ready) ensure();
        if (tile >= MAX_TILES) return 0xFF0000FF;
    }
    if (atlas_ptr == null) return sampleBilinear(tile, u_q, v_q, true, level_in);
    const p = atlas_ptr.?;
    const level: u32 = @min(level_in, LEVELS - 1);
    if (fast and level == 7) {
        // dim = 1: all four texels are the same word, and the integer blend
        // returns that word's RGB in the high three bytes (alpha zero).
        const base7: u32 = level_base_tab[tile * LEVELS + 7];
        const p0: u32 = @as(*align(1) const u32, @ptrCast(p + base7)).*;
        return @byteSwap(p0 & 0x00FFFFFF);
    }
    const uu: u32 = @intCast(@as(u64, @bitCast(u_q)) & 255);
    const vv: u32 = @intCast(@as(u64, @bitCast(v_q)) & 255);
    // dim = 128 >> level is a power of two: the texel coordinates and the
    // bilinear weights come from shifts alone (same integer values).
    const sh: u5 = @intCast(7 - level);
    const up: u32 = uu << sh;
    const vp: u32 = vv << sh;
    const x0: u32 = up >> 8;
    const y0: u32 = vp >> 8;
    const x1: u32 = (x0 + 1) & ((@as(u32, 1) << sh) - 1);
    const y1: u32 = (y0 + 1) & ((@as(u32, 1) << sh) - 1);
    const fx: u32 = (up & 255) << 8;
    const fy: u32 = (vp & 255) << 8;
    const w0: u32 = 65536 - fx;
    const base: u32 = level_base_tab[tile * LEVELS + level];
    const y0s: u32 = y0 << sh;
    const y1s: u32 = y1 << sh;
    const o00: u32 = base + ((y0s + x0) << 2);
    const o10: u32 = base + ((y0s + x1) << 2);
    const o01: u32 = base + ((y1s + x0) << 2);
    const o11: u32 = base + ((y1s + x1) << 2);
    const p00: u32 = @as(*align(1) const u32, @ptrCast(p + o00)).*;
    const p10: u32 = @as(*align(1) const u32, @ptrCast(p + o10)).*;
    const p01: u32 = @as(*align(1) const u32, @ptrCast(p + o01)).*;
    const p11: u32 = @as(*align(1) const u32, @ptrCast(p + o11)).*;
    if (with_alpha) return blendRepeat4Raw(p00, p10, p01, p11, fx, fy, w0);
    if (fast) return blendRepeat3FastRaw(p00, p10, p01, p11, fx, fy, w0);
    return blendRepeat3Raw(p00, p10, p01, p11, fx, fy, w0);
}

pub const BilinearView = struct {
    base: u32,
    dim: i64,
    repeat: bool,
};

/// Per-triangle setup for B3 mode 3: resolve the tile/level base and width
/// once, so each pixel only does the coordinate math, four texel loads and
/// the integer blend of sampleBilinear. Exact same values as sampleBilinear.
pub fn prepareBilinear(tile: u32, level_in: u32, repeat: bool) ?BilinearView {
    ensure();
    if (tile >= MAX_TILES) return null;
    const level: u32 = @min(level_in, LEVELS - 1);
    return .{
        .base = levelOffset(tile, level),
        .dim = @intCast(levelDim(level)),
        .repeat = repeat,
    };
}

pub inline fn sampleBilinearView(v: BilinearView, u_q: i64, v_q: i64) u32 {
    const dim = v.dim;
    const repeat = v.repeat;
    const uu = wrapOrClamp1(u_q, repeat);
    const vv = wrapOrClamp1(v_q, repeat);
    const x_q16: i64 = uu * dim * 256;
    const y_q16: i64 = vv * dim * 256;
    var x0: i64 = x_q16 >> 16;
    var y0: i64 = y_q16 >> 16;
    if (x0 >= dim) x0 = dim - 1;
    if (y0 >= dim) y0 = dim - 1;
    const x1: i64 = if (repeat) (x0 + 1) & (dim - 1) else @min(x0 + 1, dim - 1);
    const y1: i64 = if (repeat) (y0 + 1) & (dim - 1) else @min(y0 + 1, dim - 1);
    const fx: u32 = @intCast(x_q16 & 0xFFFF);
    const fy: u32 = @intCast(y_q16 & 0xFFFF);
    const w0: u32 = 65536 - fx;
    const w1: u32 = fx;

    const o00: u32 = v.base + @as(u32, @intCast(y0 * dim + x0)) * 4;
    const o10: u32 = v.base + @as(u32, @intCast(y0 * dim + x1)) * 4;
    const o01: u32 = v.base + @as(u32, @intCast(y1 * dim + x0)) * 4;
    const o11: u32 = v.base + @as(u32, @intCast(y1 * dim + x1)) * 4;
    const p00: u32 = readColorAt(o00);
    const p10: u32 = readColorAt(o10);
    const p01: u32 = readColorAt(o01);
    const p11: u32 = readColorAt(o11);

    var out: u32 = 0;
    inline for ([4]u5{ 24, 16, 8, 0 }) |shift| {
        const c00: u32 = (p00 >> shift) & 0xFF;
        const c10: u32 = (p10 >> shift) & 0xFF;
        const c01: u32 = (p01 >> shift) & 0xFF;
        const c11: u32 = (p11 >> shift) & 0xFF;
        const top: u32 = (c00 * w0 + c10 * w1 + 32768) >> 16;
        const bot: u32 = (c01 * w0 + c11 * w1 + 32768) >> 16;
        const val: u32 = (top * (65536 - fy) + bot * fy + 32768) >> 16;
        out = (out << 8) | @min(val, 255);
    }
    return out;
}

/// Trilinear sample: bilinear inside level L and L+1, then blend the two
/// level colours with Q8 weight frac = lod_q8 & 255:
///   out = (cL*(256-frac) + cL1*frac + 128) >> 8   (round half up)
pub fn sampleTrilinear(tile: u32, u_q: i64, v_q: i64, repeat: bool, lod_q8: i32) u32 {
    ensure();
    if (tile >= MAX_TILES) return 0xFF0000FF;
    const lod: i32 = @min(@max(lod_q8, 0), @as(i32, 7 * 256));
    const l0: u32 = @intCast(@divTrunc(lod, 256));
    const frac: i64 = @intCast(@mod(lod, 256));
    const c0 = sampleBilinear(tile, u_q, v_q, repeat, l0);
    if (frac == 0 or l0 >= LEVELS - 1) return c0;
    const c1 = sampleBilinear(tile, u_q, v_q, repeat, l0 + 1);
    var out: u32 = 0;
    var shift: u5 = 24;
    var k: u32 = 0;
    while (k < 4) : (k += 1) {
        const a: i64 = @intCast((c0 >> shift) & 0xFF);
        const b: i64 = @intCast((c1 >> shift) & 0xFF);
        const val: i64 = (a * (256 - frac) + b * frac + 128) >> 8;
        out = (out << 8) | @as(u32, @intCast(@min(@max(val, 0), 255)));
        if (shift != 0) shift -= 8;
    }
    return out;
}

/// Profiling copy of sampleBilinear: identical Q16 coordinate math and blend
/// math, but every atlas byte load is masked with `mask`.  mask=0xFFFFFFFF is
/// the untouched address; mask=63 forces every load into the first 64 bytes
/// (one L1 line) so the timed difference against the real addresses measures
/// the atlas cache-miss cost for the exact same instruction stream.
pub fn sampleBilinearMasked(tile: u32, u_q: i64, v_q: i64, repeat: bool, level_in: u32, mask: u32) u32 {
    ensure();
    if (tile >= MAX_TILES) return 0xFF0000FF;
    const level: u32 = @min(level_in, LEVELS - 1);
    const dim: i64 = @intCast(levelDim(level));
    const uu = wrapOrClamp1(u_q, repeat);
    const vv = wrapOrClamp1(v_q, repeat);
    const x_q16: i64 = uu * dim * 256;
    const y_q16: i64 = vv * dim * 256;
    var x0: i64 = x_q16 >> 16;
    var y0: i64 = y_q16 >> 16;
    if (x0 >= dim) x0 = dim - 1;
    if (y0 >= dim) y0 = dim - 1;
    const x1: i64 = if (repeat) (x0 + 1) & (dim - 1) else @min(x0 + 1, dim - 1);
    const y1: i64 = if (repeat) (y0 + 1) & (dim - 1) else @min(y0 + 1, dim - 1);
    const fx: i64 = x_q16 & 0xFFFF;
    const fy: i64 = y_q16 & 0xFFFF;
    const w0: i64 = 65536 - fx;
    const w1: i64 = fx;

    const base: u32 = levelOffset(tile, level);
    const o00: u32 = base + @as(u32, @intCast(y0 * dim + x0)) * 4;
    const o10: u32 = base + @as(u32, @intCast(y0 * dim + x1)) * 4;
    const o01: u32 = base + @as(u32, @intCast(y1 * dim + x0)) * 4;
    const o11: u32 = base + @as(u32, @intCast(y1 * dim + x1)) * 4;

    var out: u32 = 0;
    var ch: u32 = 0;
    while (ch < 4) : (ch += 1) {
        const c00: i64 = byteAt((o00 + ch) & mask);
        const c10: i64 = byteAt((o10 + ch) & mask);
        const c01: i64 = byteAt((o01 + ch) & mask);
        const c11: i64 = byteAt((o11 + ch) & mask);
        const top: i64 = (c00 * w0 + c10 * w1 + 32768) >> 16;
        const bot: i64 = (c01 * w0 + c11 * w1 + 32768) >> 16;
        const val: i64 = (top * (65536 - fy) + bot * fy + 32768) >> 16;
        out = (out << 8) | @as(u32, @intCast(@min(@max(val, 0), 255)));
    }
    return out;
}

pub fn sampleTrilinearMasked(tile: u32, u_q: i64, v_q: i64, repeat: bool, lod_q8: i32, mask: u32) u32 {
    ensure();
    if (tile >= MAX_TILES) return 0xFF0000FF;
    const lod: i32 = @min(@max(lod_q8, 0), @as(i32, 7 * 256));
    const l0: u32 = @intCast(@divTrunc(lod, 256));
    const frac: i64 = @intCast(@mod(lod, 256));
    const c0 = sampleBilinearMasked(tile, u_q, v_q, repeat, l0, mask);
    if (frac == 0 or l0 >= LEVELS - 1) return c0;
    const c1 = sampleBilinearMasked(tile, u_q, v_q, repeat, l0 + 1, mask);
    var out: u32 = 0;
    var shift: u5 = 24;
    var k: u32 = 0;
    while (k < 4) : (k += 1) {
        const a: i64 = @intCast((c0 >> shift) & 0xFF);
        const b: i64 = @intCast((c1 >> shift) & 0xFF);
        const val: i64 = (a * (256 - frac) + b * frac + 128) >> 8;
        out = (out << 8) | @as(u32, @intCast(@min(@max(val, 0), 255)));
        if (shift != 0) shift -= 8;
    }
    return out;
}

/// Profiling helper: execute the coordinate/address integer math and all
/// atlas byte loads of sampleTrilinear, but not the bilinear/trilinear blend
/// arithmetic. Returns a checksum of the loaded bytes and weights so the
/// compiler must keep both the address math and the loads. mask has the same
/// meaning as in sampleBilinearMasked.
pub fn profileFetchOnly(tile: u32, u_q: i64, v_q: i64, repeat: bool, lod_q8: i32, mask: u32) u64 {
    ensure();
    if (tile >= MAX_TILES) return 0;
    const lod: i32 = @min(@max(lod_q8, 0), @as(i32, 7 * 256));
    const l0: u32 = @intCast(@divTrunc(lod, 256));
    const frac: u32 = @intCast(@mod(lod, 256));
    var sum: u64 = 0;
    var lev: u32 = 0;
    const nlev: u32 = if (frac != 0 and l0 < LEVELS - 1) 2 else 1;
    while (lev < nlev) : (lev += 1) {
        const level: u32 = @min(l0 + lev, LEVELS - 1);
        const dim: i64 = @intCast(levelDim(level));
        const uu = wrapOrClamp1(u_q, repeat);
        const vv = wrapOrClamp1(v_q, repeat);
        const x_q16: i64 = uu * dim * 256;
        const y_q16: i64 = vv * dim * 256;
        var x0: i64 = x_q16 >> 16;
        var y0: i64 = y_q16 >> 16;
        if (x0 >= dim) x0 = dim - 1;
        if (y0 >= dim) y0 = dim - 1;
        const x1: i64 = if (repeat) (x0 + 1) & (dim - 1) else @min(x0 + 1, dim - 1);
        const y1: i64 = if (repeat) (y0 + 1) & (dim - 1) else @min(y0 + 1, dim - 1);
        const fx: u64 = @intCast(x_q16 & 0xFFFF);
        const fy: u64 = @intCast(y_q16 & 0xFFFF);
        const base: u32 = levelOffset(tile, level);
        const o00: u32 = base + @as(u32, @intCast(y0 * dim + x0)) * 4;
        const o10: u32 = base + @as(u32, @intCast(y0 * dim + x1)) * 4;
        const o01: u32 = base + @as(u32, @intCast(y1 * dim + x0)) * 4;
        const o11: u32 = base + @as(u32, @intCast(y1 * dim + x1)) * 4;
        var ch: u32 = 0;
        while (ch < 4) : (ch += 1) {
            sum +%= byteAt((o00 + ch) & mask);
            sum +%= byteAt((o10 + ch) & mask);
            sum +%= byteAt((o01 + ch) & mask);
            sum +%= byteAt((o11 + ch) & mask);
        }
        sum +%= fx +% fy;
    }
    return sum;
}

fn isqrt(n: u64) u64 {
    if (n == 0) return 0;
    // Start from 2^ceil(bits/2): within [1, 2) of sqrt(n), so Newton
    // converges in 1..5 64-bit divisions instead of ~27 from n/2.
    const bits: u32 = 64 - @as(u32, @clz(n));
    var x: u64 = @as(u64, 1) << @intCast((bits + 1) / 2);
    var y: u64 = (x + n / x) / 2;
    while (y < x) {
        x = y;
        y = (x + n / x) / 2;
    }
    return x;
}

fn clampDelta(d: i64) i64 {
    const lim: i64 = 1 << 20;
    return @min(@max(d, -lim), lim);
}

/// Mip level selection from screen-space UV derivatives.
/// Inputs are UV differences between a pixel and its right/lower neighbours,
/// in Q24.8 UV units (dux = u(px+1,py)-u(px,py), duy = u(px,py+1)-u(px,py),
/// dvx/dvy likewise). Texel units are UV_Q8 / 2 per pixel (one 128-texel
/// tile spans 256 Q8 UV units), so choose the larger axis:
///   sx2 = dux^2 + dvx^2, sy2 = duy^2 + dvy^2, s2 = max(sx2, sy2)
///   rho_q8 = floor(128 * sqrt(s2))  (float-free integer sqrt)
///   lambda_q8 = clamp(round_down? no: 8-bit fractional log2 from integer
///               squaring) -> L = lambda_q8 >> 8 in [0,7], frac = low 8 bits
/// The result is Q8 fractional level clamped to [0, 1792]. Deterministic
/// integer math only (no float sqrt/log); the caller adds no other per-pixel
/// mip cost beyond this level choice.
pub fn lodQ8(dux: i64, dvx: i64, duy: i64, dvy: i64) u32 {
    const ax = clampDelta(dux);
    const bx = clampDelta(dvx);
    const ay = clampDelta(duy);
    const by = clampDelta(dvy);
    const sx2: i64 = ax * ax + bx * bx;
    const sy2: i64 = ay * ay + by * by;
    const s2: u64 = @intCast(@max(sx2, sy2));
    if (s2 == 0) return 0;
    const rho_q8: u64 = isqrt(s2 * 16384);
    if (rho_q8 == 0) return 0;
    const e: u32 = 63 - @as(u32, @clz(rho_q8));
    var m: u64 = if (e <= 16) rho_q8 << @intCast(16 - e) else rho_q8 >> @intCast(e - 16);
    var frac: u32 = 0;
    var bit: u32 = 0;
    while (bit < 8) : (bit += 1) {
        m = (m * m) >> 16;
        frac <<= 1;
        if (m >= 131072) {
            frac |= 1;
            m >>= 1;
        }
    }
    const raw: i32 = (@as(i32, @intCast(e)) - 8) * 256 + @as(i32, @intCast(frac));
    if (raw <= 0) return 0;
    const max_lod: i32 = 7 * 256;
    if (raw >= max_lod) return @intCast(max_lod);
    return @intCast(raw);
}

/// Copy the whole atlas section out for the gate's mip-layout check.
pub fn dumpBytes(buf: []u8) u32 {
    ensure();
    const n: u32 = @min(@as(u32, @intCast(buf.len)), ATLAS_BYTES);
    var i: u32 = 0;
    while (i < n) : (i += 1) buf[i] = byteAt(i);
    return n;
}

/// Test vector: the default checker at the centre of cell (cx, cy).
pub fn defaultCheckerGrey(x: u32, y: u32) u8 {
    const light = (((x / 32) + (y / 32)) & 1) == 0;
    return if (light) GREY_LIGHT else GREY_DARK;
}

test "texatlas default checker geometry" {
    try std.testing.expectEqual(@as(u8, 208), defaultCheckerGrey(0, 0));
    try std.testing.expectEqual(@as(u8, 64), defaultCheckerGrey(32, 0));
    try std.testing.expectEqual(@as(u8, 64), defaultCheckerGrey(0, 32));
    try std.testing.expectEqual(@as(u8, 208), defaultCheckerGrey(32, 32));
    try std.testing.expectEqual(@as(u8, 208), defaultCheckerGrey(127, 127));
}

test "texatlas mip offsets are fixed and non-overlapping" {
    try std.testing.expectEqual(@as(u32, 65536), levelOffset(1, 0) - levelOffset(0, 0));
    try std.testing.expectEqual(@as(u32, 1_048_576), levelOffset(0, 1));
    try std.testing.expectEqual(@as(u32, 1_398_016 + 64), ATLAS_BYTES);
}

test "texatlas lod level rule: 1 texel/pixel is level 0, doubling is +1" {
    // dux=2 Q8 UV units = 1.0 texel per pixel
    try std.testing.expectEqual(@as(u32, 0), lodQ8(2, 0, 0, 0));
    // 2 texels/pixel -> level 1.0
    try std.testing.expectEqual(@as(u32, 256), lodQ8(4, 0, 0, 0));
    // 4 texels/pixel -> level 2.0
    try std.testing.expectEqual(@as(u32, 512), lodQ8(8, 0, 0, 0));
    // far away: clamps at 7.0
    try std.testing.expectEqual(@as(u32, 1792), lodQ8(1 << 20, 0, 0, 0));
}
