//! Slice 13b: auto-tile TileMap runtime module.
//!
//! The baked grid is copied once from compiler-lowered global arrays into
//! module statics OUTSIDE c.mem (never hashed, never snapshotted), like the
//! 2D light buffers. Collision is integer only: `solidAt(x, y)` answers the
//! Q24.8 world point query with 0 (free/outside) or 1 (solid). `draw` calls
//! the existing sprite draw path (render.drawSprite) for each cell so the
//! same draw list / stream used by 13a 2D lights carries the tiles.

const c = @import("core.zig");
const render = @import("render.zig");

pub const MAX_DIM: i32 = 64;
pub const MAX_CELLS: usize = 4096;
pub const MAX_TILES: i32 = 16;
pub const MAX_SPRITE_ID: i32 = 15;

var loaded: bool = false;
var m_w: i32 = 0;
var m_h: i32 = 0;
var m_tile_size: i32 = 0;
var m_layer: [MAX_CELLS]u8 = [_]u8{0} ** MAX_CELLS;
var m_solid: [MAX_CELLS]u8 = [_]u8{0} ** MAX_CELLS;
var m_resolved: [MAX_CELLS]u8 = [_]u8{0} ** MAX_CELLS;

inline fn arrAddr(id: i32, idx: i32) u32 {
    const aid: u32 = @as(u32, @bitCast(id)) & 0xFF;
    return c.arr_base[aid] + c.arrIndex(aid, idx) * 4;
}

inline fn rdI(id: i32, idx: i32) i32 {
    return @bitCast(c.rd32(arrAddr(id, idx)));
}

pub fn reset() void {
    loaded = false;
    m_w = 0;
    m_h = 0;
    m_tile_size = 0;
}

/// Load from compiler-lowered integer arrays:
/// [0]=w, [1]=h, [2]=tile_size Q24.8, [3]=n_tiles, then raw layer, solid, resolved.
pub fn load(data_arr: i32) i32 {
    const did: u32 = @as(u32, @bitCast(data_arr)) & 0xFF;
    if (did >= c.n_arrs or c.arr_ent[did] != 0xFF) return -1;
    const w = rdI(data_arr, 0);
    const h = rdI(data_arr, 1);
    const tsize = rdI(data_arr, 2);
    const nt = rdI(data_arr, 3);
    if (w <= 0 or h <= 0 or w > MAX_DIM or h > MAX_DIM) return -1;
    if (tsize <= 0) return -1;
    if (nt <= 0 or nt > MAX_TILES) return -1;
    const cells: usize = @intCast(w * h);
    if (cells > MAX_CELLS) return -1;
    const base: i32 = 4;
    var i: usize = 0;
    while (i < cells) : (i += 1) {
        const ci: i32 = @intCast(i);
        const lv = rdI(data_arr, base + ci);
        const sv = rdI(data_arr, base + @as(i32, @intCast(cells)) + ci);
        const rv = rdI(data_arr, base + @as(i32, @intCast(2 * cells)) + ci);
        if (lv < 0 or lv >= nt) return -1;
        if (sv != 0 and sv != 1) return -1;
        if (rv < 0 or rv > MAX_SPRITE_ID) return -1;
        m_layer[i] = @intCast(lv);
        m_solid[i] = @intCast(sv);
        m_resolved[i] = @intCast(rv);
    }
    m_w = w;
    m_h = h;
    m_tile_size = tsize;
    loaded = true;
    return 0;
}

/// Q24.8 world point -> 1 if the cell is solid, 0 if free or outside.
pub fn solidAt(x: i32, y: i32) i32 {
    if (!loaded or m_tile_size <= 0) return 0;
    const ts: i64 = m_tile_size;
    const cx: i64 = @divFloor(@as(i64, x), ts);
    const cy: i64 = @divFloor(@as(i64, y), ts);
    if (cx < 0 or cy < 0 or cx >= m_w or cy >= m_h) return 0;
    const idx: usize = @intCast(cy * @as(i64, m_w) + cx);
    return if (m_solid[idx] != 0) 1 else 0;
}

/// Draw every tile cell through render.drawSprite (the existing 2D sprite
/// path, captured by the same draw list 13a lights shade). Origin is Q24.8
/// world pixels; each sprite is drawn at 1.0 scale at its cell centre.
pub fn draw(ox: i32, oy: i32, rgba: i32) i32 {
    if (!loaded) return 0;
    const rgba_u: u32 = @bitCast(rgba);
    var cy: i32 = 0;
    while (cy < m_h) : (cy += 1) {
        var cx: i32 = 0;
        while (cx < m_w) : (cx += 1) {
            const idx: usize = @intCast(cy * m_w + cx);
            const sid: u32 = m_resolved[idx];
            const px: i32 = ox +% (cx *% m_tile_size) +% (m_tile_size >> 1);
            const py: i32 = oy +% (cy *% m_tile_size) +% (m_tile_size >> 1);
            render.drawSprite(sid, px, py, 0, 256, rgba_u);
        }
    }
    return 1;
}
