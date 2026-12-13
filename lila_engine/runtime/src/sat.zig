//! Mosaic slice 4 — the summed-area table (integral image).
//!
//! The spec row [[sat_table]] sat32 (spec/render_spec.toml; generated
//! constant `sat_cell_bytes` = 4 in gen_spec_registry.zig) says one cell is
//! one binary32 float. The table is built ONCE from a source texture of f32
//! samples and then answers ANY axis-aligned rectangle sum with FOUR corner
//! reads — no walk over the rectangle.
//!
//! Layout: (w+1) x (h+1) cells, row major, with a zero border row and column
//! so the corner query needs no branch:
//!
//!   cells[y][x] = src[y-1][x-1] + cells[y-1][x] + cells[y][x-1] - cells[y-1][x-1]
//!
//!   sum(x0,y0,x1,y1) = cells[y1][x1] - cells[y0][x1] - cells[y1][x0] + cells[y0][x0]
//!
//! Memory cost is exactly (w+1)*(h+1)*4 bytes for the integral image, plus
//! the source texture's w*h*4 bytes while it is being built.
//!
//! Query math is f32 (the render lane); the reference sums are f64 and live
//! in the test only, so the accuracy claim is measured, not assumed.

const std = @import("std");

pub const Sat = struct {
    w: u32,
    h: u32,
    cells: []f32, // (w+1) * (h+1), row major, zero border

    pub fn bytes(self: Sat) usize {
        return self.cells.len * 4;
    }
};

/// The memory cost of a (w, h) table, in bytes, without building it.
pub fn memoryCost(w: u32, h: u32) usize {
    return (@as(usize, w) + 1) * (@as(usize, h) + 1) * 4;
}

pub const Rect = struct { x0: u32, y0: u32, x1: u32, y1: u32 };

/// Build the integral image. `src` is row-major w*h f32 samples; the caller
/// owns `cells_buf`, which must hold (w+1)*(h+1) floats.
pub fn build(src: []const f32, w: u32, h: u32, cells_buf: []f32) !Sat {
    @setFloatMode(.strict);
    const cw: usize = @as(usize, w) + 1;
    const ch: usize = @as(usize, h) + 1;
    if (src.len < @as(usize, w) * @as(usize, h)) return error.ShortSource;
    if (cells_buf.len < cw * ch) return error.ShortTable;

    // the zero border
    @memset(cells_buf[0..cw], 0);
    var y: usize = 1;
    while (y < ch) : (y += 1) cells_buf[y * cw] = 0;

    y = 1;
    while (y < ch) : (y += 1) {
        var x: usize = 1;
        while (x < cw) : (x += 1) {
            const s = src[(y - 1) * @as(usize, w) + (x - 1)];
            cells_buf[y * cw + x] = s + cells_buf[(y - 1) * cw + x] +
                cells_buf[y * cw + (x - 1)] - cells_buf[(y - 1) * cw + (x - 1)];
        }
    }
    return .{ .w = w, .h = h, .cells = cells_buf[0 .. cw * ch] };
}

inline fn at(t: Sat, x: u32, y: u32) f32 {
    const cw: usize = @as(usize, t.w) + 1;
    return t.cells[@as(usize, y) * cw + x];
}

/// FOUR corner reads. Half-open [x0,x1) x [y0,y1); the caller passes
/// in-range corners (clampRect does that when a rect runs off the border).
pub fn rectSum(t: Sat, x0: u32, y0: u32, x1: u32, y1: u32) f32 {
    @setFloatMode(.strict);
    return at(t, x1, y1) - at(t, x0, y1) - at(t, x1, y0) + at(t, x0, y0);
}

/// Clamp a rectangle to the texture border (and to zero area when it is
/// empty or inverted).
pub fn clampRect(x0: u32, y0: u32, x1: u32, y1: u32, w: u32, h: u32) Rect {
    const ax0 = @min(x0, w);
    const ay0 = @min(y0, h);
    const ax1 = @min(x1, w);
    const ay1 = @min(y1, h);
    if (ax1 < ax0 or ay1 < ay0) return .{ .x0 = ax0, .y0 = ay0, .x1 = ax0, .y1 = ay0 };
    return .{ .x0 = ax0, .y0 = ay0, .x1 = ax1, .y1 = ay1 };
}

/// The f64 brute-force reference (test only). Half-open, corners clamped by
/// the caller.
pub fn bruteF64(src: []const f32, w: u32, h: u32, x0: u32, y0: u32, x1: u32, y1: u32) f64 {
    _ = h; // the rectangle is already clamped; the stride needs only w
    var acc: f64 = 0;
    var y: u32 = y0;
    while (y < y1) : (y += 1) {
        var x: u32 = x0;
        while (x < x1) : (x += 1) {
            acc += @as(f64, src[@as(usize, y) * @as(usize, w) + x]);
        }
    }
    return acc;
}
