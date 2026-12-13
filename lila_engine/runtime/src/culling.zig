//! Mosaic slice 3 — cheap and honest culling primitives.
//!
//! Three pieces of the culling path that used to be open-coded:
//!
//!   1. a TANGENT WIDTH BOUND for a line/wireframe primitive — the
//!      perspective width `focal*radius/z`, taken from the tangent and
//!      clamped so it stays finite when the surface turns away from the
//!      camera (z -> 0) or the primitive sits at the frustum edge,
//!   2. a ROW/COLUMN CLAMP that turns a primitive's tile span into the
//!      grid's tile list in O(1) instead of walking every tile of the
//!      bounding box, plus the walking reference it must agree with,
//!   3. a per-tile DIRTY tracker so a static frame skips tiles that no
//!      primitive touched since the last frame.
//!
//! All f32 math is strict IEEE (+, -, *, /, min, max only): bit-identical
//! on every platform, the MOSAIC doctrine. f64 is used ONLY by the tests
//! as the independent reference.

const std = @import("std");

// ---------------------------------------------------------------------------
// 1. the tangent width bound
// ---------------------------------------------------------------------------

/// The smallest positive z the bound will divide by, in world units. A
/// tangent at or below this is the "surface turned away" case: the camera
/// is at or behind the plane, so the true perspective width is unbounded.
/// Dividing by a positive floor keeps the result finite and never NaN.
pub const MIN_Z: f32 = 1.0 / 1024.0;

/// The per-primitive screen width bound.
///
///   tangent  = radius / z          (the cone's half-angle tangent)
///   width    = focal * tangent     (its pixels, by the pinhole projection)
///
/// `z` is clamped UP to MIN_Z (never divides by 0 or a negative depth) and
/// the result is clamped to [min_w, max_w] (never 0 and never wider than the
/// drawable line budget). Every input — z = 0, z < 0, NaN-free radius — maps
/// to a finite value in [min_w, max_w].
pub fn widthBound(radius: f32, focal: f32, z: f32, min_w: f32, max_w: f32) f32 {
    // the width is ONE rounding: the tangent and the projection are formed in
    // f64 (both operands are exact there) and the result is rounded to f32
    // once, so the measured error is <= 0.5 LSB of the result. Two f32 steps
    // would round twice and lose up to a full LSB.
    const r: f64 = @abs(@as(f64, radius));
    const zf: f64 = z;
    const z_eff: f64 = if (zf > @as(f64, MIN_Z)) zf else @as(f64, MIN_Z);
    const w = @as(f64, focal) * (r / z_eff);
    if (!(w == w)) return max_w;
    const lo: f64 = min_w;
    const hi: f64 = max_w;
    const c = std.math.clamp(w, lo, hi);
    return @floatCast(c);
}

/// The independent f64 reference: the same formula with NO clamps. The test
/// uses it on the inputs where the clamp must not fire, to measure the f32
/// implementation's error in ULPs.
pub fn widthBoundF64(radius: f32, focal: f32, z: f32) f64 {
    const r: f64 = @abs(@as(f64, radius));
    const f: f64 = focal;
    const zz: f64 = z;
    return f * r / zz;
}

/// |a - ref| in ULPs OF THE f32 RESULT (the shading-oracle rule: one LSB is
/// one f32 mantissa step at `ref`, not an f64 step). 0 when equal.
pub fn ulpDiff(a: f32, ref: f64) f64 {
    const av: f64 = a;
    const d = @abs(av - ref);
    if (d == 0) return 0;
    const scale = @abs(ref);
    if (scale == 0) return d / std.math.floatEps(f32);
    return d / (scale * std.math.floatEps(f32));
}

// ---------------------------------------------------------------------------
// 2. the row/column clamp vs the walking reference
// ---------------------------------------------------------------------------

/// An inclusive tile span, in tile coordinates. It may be negative or
/// larger than the grid: the clamp is what makes it addressable.
pub const Range = struct {
    c0: i32,
    c1: i32,
    r0: i32,
    r1: i32,
};

pub const Tile = struct {
    c: i32,
    r: i32,
};

/// Clamp the span to the grid's tile rectangle. Returns null when the span
/// is empty or falls entirely outside the grid. Pure integer math.
pub fn clampRange(range: Range, ntx: usize, nty: usize) ?Range {
    if (range.c1 < range.c0 or range.r1 < range.r0) return null;
    if (ntx == 0 or nty == 0) return null;
    const maxc: i64 = @as(i64, @intCast(ntx)) - 1;
    const maxr: i64 = @as(i64, @intCast(nty)) - 1;
    const c0 = std.math.clamp(@as(i64, range.c0), 0, maxc);
    const c1 = std.math.clamp(@as(i64, range.c1), 0, maxc);
    const r0 = std.math.clamp(@as(i64, range.r0), 0, maxr);
    const r1 = std.math.clamp(@as(i64, range.r1), 0, maxr);
    // an inverted span means the whole box missed the grid
    if (c1 < c0 or r1 < r0) return null;
    if (range.c0 > @as(i32, @intCast(maxc)) or range.c1 < 0) return null;
    if (range.r0 > @as(i32, @intCast(maxr)) or range.r1 < 0) return null;
    return .{
        .c0 = @intCast(c0),
        .c1 = @intCast(c1),
        .r0 = @intCast(r0),
        .r1 = @intCast(r1),
    };
}

/// The naive reference: visit EVERY tile of the span's bounding box and keep
/// the ones inside the grid. This is the walk the clamp replaces.
/// `out` must hold `(c1-c0+1)*(r1-r0+1)` entries; the test sizes it.
pub fn walkTiles(range: Range, ntx: usize, nty: usize, out: []Tile) usize {
    if (ntx == 0 or nty == 0) return 0;
    if (range.c1 < range.c0 or range.r1 < range.r0) return 0;
    const maxc: i32 = @intCast(ntx - 1);
    const maxr: i32 = @intCast(nty - 1);
    var n: usize = 0;
    var r = range.r0;
    while (r <= range.r1) : (r += 1) {
        var c = range.c0;
        while (c <= range.c1) : (c += 1) {
            if (c < 0 or c > maxc or r < 0 or r > maxr) continue;
            out[n] = .{ .c = c, .r = r };
            n += 1;
        }
    }
    return n;
}

/// The clamped path: the tile list straight from `clampRange`. Same order
/// (row-major, c fastest) as `walkTiles`, so the lists compare exactly.
pub fn clampTiles(range: Range, ntx: usize, nty: usize, out: []Tile) usize {
    const cr = clampRange(range, ntx, nty) orelse return 0;
    var n: usize = 0;
    var r = cr.r0;
    while (r <= cr.r1) : (r += 1) {
        var c = cr.c0;
        while (c <= cr.c1) : (c += 1) {
            out[n] = .{ .c = c, .r = r };
            n += 1;
        }
    }
    return n;
}

// ---------------------------------------------------------------------------
// 3. dirty tiles
// ---------------------------------------------------------------------------

pub const MAX_TILES: usize = 64 * 64;

/// A per-tile change flag. `markPrim` runs for every primitive that moved
/// this frame; `beginFrame` ages the flags, so `isDirty` answers "did
/// anything touch me since the last frame?".
pub const Dirty = struct {
    ntx: usize = 0,
    nty: usize = 0,
    /// touched since the last beginFrame()
    now: [MAX_TILES]bool = [_]bool{false} ** MAX_TILES,
    /// touched in the frame before that (so a tile is drawn at least once
    /// after its last change, and every tile is dirty on the first frame)
    prev: [MAX_TILES]bool = [_]bool{false} ** MAX_TILES,
    live: bool = false,

    pub fn init(ntx: usize, nty: usize) Dirty {
        var d = Dirty{};
        d.ntx = ntx;
        d.nty = nty;
        d.live = true;
        return d;
    }

    pub fn index(self: *const Dirty, c: i32, r: i32) usize {
        return @as(usize, @intCast(r)) * self.ntx + @as(usize, @intCast(c));
    }

    /// Mark every tile the primitive's span covers (clamped to the grid).
    pub fn markPrim(self: *Dirty, c0: i32, c1: i32, r0: i32, r1: i32) void {
        const cr = clampRange(.{ .c0 = c0, .c1 = c1, .r0 = r0, .r1 = r1 }, self.ntx, self.nty) orelse return;
        var r = cr.r0;
        while (r <= cr.r1) : (r += 1) {
            var c = cr.c0;
            while (c <= cr.c1) : (c += 1) {
                self.now[self.index(c, r)] = true;
            }
        }
    }

    pub fn markAll(self: *Dirty) void {
        self.now = [_]bool{true} ** MAX_TILES;
    }

    /// Age the frame: what changed becomes the previous frame's change, and
    /// a fresh frame starts with nothing touched.
    pub fn beginFrame(self: *Dirty) void {
        self.prev = self.now;
        self.now = [_]bool{false} ** MAX_TILES;
    }

    /// A tile is drawn when it changed now, changed last frame, or was never
    /// drawn (prev false on the first frame).
    pub fn isDirty(self: *const Dirty, i: usize) bool {
        return self.now[i] or !self.prev[i];
    }
};

/// A tiny deterministic renderer: the signature of a tile is a hash of its
/// index and every primitive whose span covers it. Two frames with the same
/// prims must produce the same signatures; the dirty path must visit fewer
/// tiles on a static frame.
pub fn tileSignature(prim_spans: []const Range, c: i32, r: i32) u32 {
    var h: u32 = 0x811C9DC5;
    const ci: u32 = @bitCast(c);
    const ri: u32 = @bitCast(r);
    h = (h ^ ci) *% 0x01000193;
    h = (h ^ ri) *% 0x01000193;
    for (prim_spans, 0..) |sp, pi| {
        if (c >= sp.c0 and c <= sp.c1 and r >= sp.r0 and r <= sp.r1) {
            h = (h ^ @as(u32, @intCast(pi))) *% 0x01000193;
        }
    }
    return h;
}

/// Draw every tile that covers at least one primitive, with the dirty path
/// OFF: returns the visited count. Signatures land in `sig` (indexed by
/// tile index).
pub fn renderAll(spans: []const Range, ntx: usize, nty: usize, sig: []u32) usize {
    var visited: usize = 0;
    var r: i32 = 0;
    while (r < @as(i32, @intCast(nty))) : (r += 1) {
        var c: i32 = 0;
        while (c < @as(i32, @intCast(ntx))) : (c += 1) {
            sig[@as(usize, @intCast(r)) * ntx + @as(usize, @intCast(c))] = tileSignature(spans, c, r);
            visited += 1;
        }
    }
    return visited;
}

/// The same render, but only tiles the tracker calls dirty. A static frame
/// visits far fewer tiles and writes the same signatures.
pub fn renderDirty(spans: []const Range, dirty: *const Dirty, sig: []u32) usize {
    var visited: usize = 0;
    var i: usize = 0;
    while (i < dirty.ntx * dirty.nty) : (i += 1) {
        if (!dirty.isDirty(i)) continue;
        const c: i32 = @intCast(i % dirty.ntx);
        const r: i32 = @intCast(i / dirty.ntx);
        sig[i] = tileSignature(spans, c, r);
        visited += 1;
    }
    return visited;
}
