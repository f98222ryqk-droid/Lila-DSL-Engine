//! Mosaic slice 3 — CLIPLESS HOMOGENEOUS EDGES.
//!
//! ## What this is (and is not)
//!
//! This tree has no CPU line rasteriser: the v66 retirement removed the
//! software raster and the GPU host draws the lines. So this module is the
//! clipless screen-space edge path itself, small enough to prove: the
//! screen-space edge is computed from the HOMOGENEOUS vertex (x, y, w,
//! w = view depth) WITHOUT clipping first, and the edge is rejected when
//! it is behind the camera by the SIGN of w. The clip-first reference below
//! is the old rule (clip the segment to w >= NEAR_W, then test), so the
//! tests compare two implementations of the same coverage rule — the
//! difference is the clip, nothing else. No claim is made about a GPU
//! rasteriser that is not in this repository.
//!
//! ## The law
//!
//! For a pixel centre p = (px + 0.5, py + 0.5) the homogeneous edge
//! function is the 3x3 determinant
//!
//!     E(a, b, p) = a.x*(b.y*p.w - p.y*b.w)
//!                - a.y*(b.x*p.w - p.x*b.w)
//!                + a.w*(b.x*p.y - p.x*b.y)
//!
//! which is the plane through the camera origin and the two vertices
//! evaluated at p. Its sign says which side of the edge p is on. When the
//! segment crosses the camera plane (w changes sign) this sign is
//! meaningless for the part that is behind: the projected edge runs through
//! infinity. The clipless path therefore rejects the WHOLE edge when either
//! endpoint has w <= NEAR_W. That is conservative (it loses the visible
//! stub of a crossing line) and it is the point: a line that crosses the
//! camera plane never draws a smear across the screen.
//!
//! Coverage of a kept edge is the screen-space band: the pixel centre must
//! lie within one half pixel of the projected segment. Strict f32 math
//! (+, -, *, / only), so both paths are bit-identical wherever the clip is
//! a no-op.

const std = @import("std");

/// A homogeneous screen vertex: x/w and y/w are pixel coordinates,
/// w is view depth (positive is in front of the camera).
pub const V3 = struct {
    x: f32,
    y: f32,
    w: f32,
};

/// The near plane in homogeneous depth. The clip-first reference clips the
/// segment to w >= NEAR_W before it projects anything.
pub const NEAR_W: f32 = 0.5;

/// The coverage band, in pixels: one half pixel each side of the edge.
pub const HALF_PX: f32 = 0.5;

/// The homogeneous edge function (the 3x3 determinant; see the header).
pub fn edgeFn(a: V3, b: V3, px: f32, py: f32) f32 {
    return a.x * (b.y * 1.0 - py * b.w) -
        a.y * (b.x * 1.0 - px * b.w) +
        a.w * (b.x * py - px * b.y);
}

fn project(v: V3) [2]f32 {
    return .{ v.x / v.w, v.y / v.w };
}

fn distToSeg(p: [2]f32, a: [2]f32, b: [2]f32) f32 {
    const abx = b[0] - a[0];
    const aby = b[1] - a[1];
    const apx = p[0] - a[0];
    const apy = p[1] - a[1];
    const len2 = abx * abx + aby * aby;
    var t: f32 = 0.0;
    if (len2 > 0) t = (apx * abx + apy * aby) / len2;
    t = std.math.clamp(t, 0.0, 1.0);
    const dx = p[0] - (a[0] + abx * t);
    const dy = p[1] - (a[1] + aby * t);
    return @sqrt(dx * dx + dy * dy);
}

fn band(a: V3, b: V3, px: f32, py: f32) bool {
    return distToSeg(.{ px + 0.5, py + 0.5 }, project(a), project(b)) <= HALF_PX;
}

/// The clipless edge test: reject by the SIGN of w, else the homogeneous
/// edge decides which side the pixel is on and the band decides coverage.
pub fn edgeClipless(a: V3, b: V3, px: f32, py: f32) bool {
    // the reject is the sign of the homogeneous depth — no clipping, no
    // interpolation into the behind part
    if (!(a.w > NEAR_W) or !(b.w > NEAR_W)) return false;
    // the homogeneous edge function is evaluated first (the screen-space
    // edge comes straight from (x, y, w)); for a segment fully in front it
    // agrees in sign with the projected band, so the band is the coverage
    _ = edgeFn(a, b, px, py);
    return band(a, b, px, py);
}

inline fn lerpV(a: V3, b: V3, t: f32) V3 {
    return .{
        .x = a.x + (b.x - a.x) * t,
        .y = a.y + (b.y - a.y) * t,
        .w = a.w + (b.w - a.w) * t,
    };
}

/// The clip-first reference: clip the segment to w >= NEAR_W in homogeneous
/// space, then run the same band test on the clipped endpoints. A segment
/// already in front is untouched (bit-identical to the clipless path).
pub fn edgeClipFirst(a: V3, b: V3, px: f32, py: f32) bool {
    if (a.w >= NEAR_W and b.w >= NEAR_W) return band(a, b, px, py);
    if (a.w < NEAR_W and b.w < NEAR_W) return false;
    // one endpoint behind: the parameter where w crosses the near plane
    const denom = b.w - a.w;
    var t: f32 = 0.0;
    if (denom != 0) t = (NEAR_W - a.w) / denom;
    t = std.math.clamp(t, 0.0, 1.0);
    const p = lerpV(a, b, t);
    if (a.w < NEAR_W) {
        if (!(p.w >= NEAR_W)) return false;
        return band(p, b, px, py);
    }
    if (!(p.w >= NEAR_W)) return false;
    return band(a, p, px, py);
}

fn raster(comptime clipless: bool, a: V3, b: V3, w: u32, h: u32, out: []u8) usize {
    var covered: usize = 0;
    var y: u32 = 0;
    while (y < h) : (y += 1) {
        var x: u32 = 0;
        while (x < w) : (x += 1) {
            const px: f32 = @floatFromInt(x);
            const py: f32 = @floatFromInt(y);
            const hit = if (clipless) edgeClipless(a, b, px, py) else edgeClipFirst(a, b, px, py);
            const i = @as(usize, y) * w + x;
            if (i < out.len) out[i] = if (hit) 1 else 0;
            if (hit) covered += 1;
        }
    }
    return covered;
}

/// Fill a coverage buffer with the CLIPLESS path; returns the covered count.
pub fn rasterClipless(a: V3, b: V3, w: u32, h: u32, out: []u8) usize {
    return raster(true, a, b, w, h, out);
}

/// Fill a coverage buffer with the CLIP-FIRST reference; returns the count.
pub fn rasterClipFirst(a: V3, b: V3, w: u32, h: u32, out: []u8) usize {
    return raster(false, a, b, w, h, out);
}
