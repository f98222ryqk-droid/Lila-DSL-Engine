//! B1 texture atlas: one RGBA8 512x512 image (1 MiB) in its own OutArena
//! section `.atlas`, outside c.mem. It holds 16 tiles of 128x128.
//!
//! Layout: tile t starts at byte t * 16384; row y starts at y * 512; pixel
//! (x, y) is 3 bytes before row+... in RGBA order (R, G, B, A). Default all
//! tiles are a 4x4 checker in two greys (light 208, dark 64), so a cart can
//! bind tile 0 with no pixel data. Cart pixels arrive as raw u32 RGBA cells
//! (0xRRGGBBAA) from a global array and are nearest-scaled to 128x128.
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
pub const ATLAS_BYTES: u32 = ATLAS_W * ATLAS_H * 4;
pub const MAX_ARRAYS: u32 = 64;

const GREY_LIGHT: u8 = 208;
const GREY_DARK: u8 = 64;

var bind_tile: [MAX_ARRAYS]i16 = [_]i16{-1} ** MAX_ARRAYS;
var bind_repeat: [MAX_ARRAYS]bool = [_]bool{false} ** MAX_ARRAYS;
var ready: bool = false;
var atlas_ptr: ?[*]u8 = null;

fn slabMode() bool {
    return builtin.target.cpu.arch.isWasm();
}

/// Reset the atlas bindings for a new cartridge. The atlas bytes are
/// (re)initialized lazily by ensure() only when a cart uses a texture.
pub fn reset() void {
    bind_tile = [_]i16{-1} ** MAX_ARRAYS;
    bind_repeat = [_]bool{false} ** MAX_ARRAYS;
    ready = false;
    atlas_ptr = null;
}

fn ensure() void {
    if (ready) return;
    if (out_arena.reservedBytes(.atlas) < ATLAS_BYTES) {
        out_arena.reserve(.atlas, ATLAS_BYTES) catch return;
    }
    atlas_ptr = if (slabMode()) null else (out_arena.ptr(.atlas, 0) catch null);
    initChecker();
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
            out_arena.put(.atlas, t * TILE_BYTES + y * TILE * 4, row[0 .. TILE * 4]) catch {};
        }
    }
}

/// Bind a mesh material to an atlas tile. tile outside 0..15 (e.g. -1)
/// removes the binding, so the vertex array keeps its old 3-cell stride.
pub fn bindMaterial(verts: i32, tile: i32, repeat: i32) void {
    if (verts < 0 or verts >= MAX_ARRAYS) return;
    const id: usize = @intCast(verts);
    if (tile < 0 or tile >= MAX_TILES) {
        bind_tile[id] = -1;
        bind_repeat[id] = false;
        return;
    }
    ensure();
    bind_tile[id] = @intCast(tile);
    bind_repeat[id] = repeat != 0;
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

/// Row stride in cells for a mesh vertex array: 5 (x,y,z,u,v) when bound,
/// 3 (x,y,z) when unbound. Calls without a material stay byte-identical.
pub fn strideCells(verts: u32) u32 {
    return if (isBound(verts)) 5 else 3;
}

/// Copy w*h raw RGBA u32 cells from a global array into tile, nearest-scaled
/// to 128x128. Invalid arguments are a soft no-op (the no-trap contract).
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
        out_arena.put(.atlas, tid * TILE_BYTES + y * TILE * 4, row[0 .. TILE * 4]) catch {};
    }
}

fn byteAt(off: u32) u8 {
    if (atlas_ptr) |p| return p[off];
    const p = out_arena.ptr(.atlas, off) catch return 0;
    return p[0];
}

/// Nearest-neighbour atlas sample. UV coordinates are Q24.8 fixed values
/// (256 == 1.0), already wrapped/clamped by the caller (repeat=0 clamps to
/// [0,1); repeat=1 wraps). No filtering, no mips.
pub fn sample(tile: u32, u_q: i64, v_q: i64, repeat: bool) u32 {
    ensure();
    if (tile >= MAX_TILES) return 0xFF0000FF;
    var uu = u_q;
    var vv = v_q;
    if (repeat) {
        uu = @mod(uu, 256);
        vv = @mod(vv, 256);
    } else {
        uu = @min(@max(uu, 0), 255);
        vv = @min(@max(vv, 0), 255);
    }
    const x: u32 = @intCast(@divTrunc(uu * @as(i64, TILE), 256));
    const y: u32 = @intCast(@divTrunc(vv * @as(i64, TILE), 256));
    const off: u32 = tile * TILE_BYTES + y * TILE * 4 + x * 4;
    const r = byteAt(off);
    const g = byteAt(off + 1);
    const b = byteAt(off + 2);
    const a = byteAt(off + 3);
    return (@as(u32, r) << 24) | (@as(u32, g) << 16) | (@as(u32, b) << 8) | @as(u32, a);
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
