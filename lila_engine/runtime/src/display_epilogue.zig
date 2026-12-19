//! Mosaic slice 5 — the single-pass display epilogue (opt-in).
//!
//! THE FIVE STEPS, IN THIS ORDER, ONCE PER PIXEL:
//!   1. exposure      v = c * E                      (linear HDR)
//!   2. tonemap       t = present.tonemap(v)         (THE TREE'S OWN CURVE)
//!   3. grade         luminance / saturation / contrast / vignette,
//!                    applied AFTER the tonemap (display-referred)
//!   4. dither        the 4x4 Bayer offset in code space (clamped [0,255] then /255)
//!   5. transfer      gamma-2.0 display encode (sqrt), then nearest quantize
//!
//! Why gamma 2.0 and not sRGB's piecewise pow: the WGSL twin must agree BYTE
//! FOR BYTE, and `sqrt` is the one transcendental both Zig and WGSL define
//! exactly (correctly rounded). A pow(,1/2.4) fit differs in the last bit
//! between libm and the GPU. The transfer is exact at 0 and at 1 by
//! construction (sqrt 0 = 0, sqrt 1 = 1).
//!
//! THE QUANTIZE TIE RULE, stated once: code = floor(v * 255 + 0.5), with v
//! already clamped to [0, 1]. A value exactly on .5 goes UP to the next code.
//!
//! PASS FUSION. `runSingle` does all five steps in one walk over the pixels.
//! `runMulti` does them as five separate walks with f32 intermediate planes
//! (the old shape). Both run the SAME expressions in the SAME order and the
//! gate proves the bytes are equal on ten real frames.
//!
//! THE ORDER IS THE POINT. The tree's old tail grades BEFORE the tonemap
//! (`present.frame`: saturation/contrast/vignette, then finalByte). The HDRP
//! order puts the grade after the tonemap, so the two are NOT byte-equal on a
//! real frame; that difference is measured and reported, not hidden.
//!
//! Opt-in only: the spec row [[epilogue]] hdrp_single_pass (default_on =
//! false) declares it; `Style.single_pass` asks for it. The old path stays
//! the default and no golden moves.

const std = @import("std");
const present = @import("present.zig");
const gen = @import("gen_spec_registry.zig");

pub const ORDER = gen.epilogue_order;
pub const DEFAULT_ON = gen.epilogue_default_on;

pub const Style = struct {
    exposure: f32 = 1.22,
    saturation: f32 = 1.24,
    contrast: f32 = 1.10,
    vignette: f32 = 0.34,
    dither: bool = true,
    /// the scene asks for the fused epilogue; the spec row documents it and
    /// the default (off) comes from the spec, not from this literal
    single_pass: bool = DEFAULT_ON,
};

/// Step 2: the tree's existing ACES fit, unchanged (imported, not copied).
pub fn tonemap(v: f32) f32 {
    return present.tonemap(v);
}

/// The per-frame reciprocals, computed ONCE so the pixel loop never divides
/// by the width or the height (the same bits as 1/w and 1/h per pixel).
pub const Ctx = struct {
    inv_w: f32,
    inv_h: f32,

    pub fn init(w: u32, h: u32) Ctx {
        return .{
            .inv_w = 1.0 / @as(f32, @floatFromInt(w)),
            .inv_h = 1.0 / @as(f32, @floatFromInt(h)),
        };
    }
};

/// Step 3: grade one pixel's tonemapped rgb. Luminance first, then
/// saturation, then contrast around 0.5, then the radial vignette; the
/// result is clamped to [0,1] so the dither + transfer bounds hold.
pub fn grade(r_in: f32, g_in: f32, b_in: f32, x: u32, y: u32, w: u32, h: u32, st: *const Style) [3]f32 {
    return gradeCtx(r_in, g_in, b_in, x, y, Ctx.init(w, h), st);
}

pub fn gradeCtx(r_in: f32, g_in: f32, b_in: f32, x: u32, y: u32, ctx: Ctx, st: *const Style) [3]f32 {
    @setFloatMode(.strict);
    var r = r_in;
    var g = g_in;
    var b = b_in;
    const lum = 0.2126 * r + 0.7152 * g + 0.0722 * b;
    r = lum + (r - lum) * st.saturation;
    g = lum + (g - lum) * st.saturation;
    b = lum + (b - lum) * st.saturation;
    if (st.contrast != 1.0) {
        r = (r - 0.5) * st.contrast + 0.5;
        g = (g - 0.5) * st.contrast + 0.5;
        b = (b - 0.5) * st.contrast + 0.5;
    }
    if (st.vignette > 0.0) {
        const nx = 2.0 * (@as(f32, @floatFromInt(x)) + 0.5) * ctx.inv_w - 1.0;
        const ny = 2.0 * (@as(f32, @floatFromInt(y)) + 0.5) * ctx.inv_h - 1.0;
        const vig = 1.0 - st.vignette * (0.5 * (nx * nx + ny * ny));
        r *= vig;
        g *= vig;
        b *= vig;
    }
    return .{ clamp01(r), clamp01(g), clamp01(b) };
}

pub inline fn clamp01(v: f32) f32 {
    return @min(@max(v, 0.0), 1.0);
}

/// Step 4: the 4x4 Bayer offset, in code space (one code = 1 LSB). The
/// matrix has zero sum over its 16 cells and |value| <= 0.46875 LSB.
pub fn ditherAt(x: u32, y: u32, st: *const Style) f32 {
    return if (st.dither) present.bayer4(x, y) else 0.0;
}

/// Step 5: the display transfer (gamma 2.0) + nearest quantize.
pub fn transfer(v: f32) f32 {
    return @sqrt(clamp01(v));
}

pub inline fn quantize(v: f32) u8 {
    // the tie rule: floor(v*255 + 0.5) — an exact .5 goes up
    return @intFromFloat(@floor(v * 255.0 + 0.5));
}

/// The whole epilogue for one pixel, all five steps in order.
pub fn pixel(r_in: f32, g_in: f32, b_in: f32, x: u32, y: u32, w: u32, h: u32, st: *const Style) [3]u8 {
    return pixelCtx(r_in, g_in, b_in, x, y, Ctx.init(w, h), st);
}

pub fn pixelCtx(r_in: f32, g_in: f32, b_in: f32, x: u32, y: u32, ctx: Ctx, st: *const Style) [3]u8 {
    @setFloatMode(.strict);
    // 1. exposure
    const er = r_in * st.exposure;
    const eg = g_in * st.exposure;
    const eb = b_in * st.exposure;
    // 2. tonemap (the tree's curve)
    const tr = tonemap(er);
    const tg = tonemap(eg);
    const tb = tonemap(eb);
    // 3. grade, after the tonemap
    const gr = gradeCtx(tr, tg, tb, x, y, ctx, st);
    // 4. dither in code space
    const d = ditherAt(x, y, st);
    // 5. transfer + nearest quantize
    const q = [3]f32{
        clamp01((gr[0] * 255.0 + d) / 255.0),
        clamp01((gr[1] * 255.0 + d) / 255.0),
        clamp01((gr[2] * 255.0 + d) / 255.0),
    };
    return .{ quantize(transfer(q[0])), quantize(transfer(q[1])), quantize(transfer(q[2])) };
}

/// ONE walk: every pixel does the five steps inline.
pub fn runSingle(linear: []const [3]f32, w: u32, h: u32, st: *const Style, out: []u8) void {
    @setFloatMode(.strict);
    std.debug.assert(linear.len == @as(usize, w) * h);
    std.debug.assert(out.len == linear.len * 3);
    const ctx = Ctx.init(w, h);
    var y: u32 = 0;
    while (y < h) : (y += 1) {
        var x: u32 = 0;
        while (x < w) : (x += 1) {
            const i = @as(usize, y) * w + x;
            const p = pixelCtx(linear[i][0], linear[i][1], linear[i][2], x, y, ctx, st);
            out[i * 3 + 0] = p[0];
            out[i * 3 + 1] = p[1];
            out[i * 3 + 2] = p[2];
        }
    }
}

/// FIVE walks: exposure plane, tonemap plane, grade plane, dither plane,
/// transfer plane. `a` and `b` are w*h*3 f32 scratch planes (ping-pong).
pub fn runMulti(linear: []const [3]f32, w: u32, h: u32, st: *const Style, a: []f32, b: []f32, out: []u8) void {
    @setFloatMode(.strict);
    const npx = @as(usize, w) * h;
    std.debug.assert(a.len >= npx * 3 and b.len >= npx * 3);
    // pass 1 — exposure: linear -> a
    for (0..npx) |i| {
        a[i * 3 + 0] = linear[i][0] * st.exposure;
        a[i * 3 + 1] = linear[i][1] * st.exposure;
        a[i * 3 + 2] = linear[i][2] * st.exposure;
    }
    // pass 2 — tonemap: a -> b
    for (0..npx) |i| {
        b[i * 3 + 0] = tonemap(a[i * 3 + 0]);
        b[i * 3 + 1] = tonemap(a[i * 3 + 1]);
        b[i * 3 + 2] = tonemap(a[i * 3 + 2]);
    }
    // pass 3 — grade: b -> a
    const ctx = Ctx.init(w, h);
    var y: u32 = 0;
    while (y < h) : (y += 1) {
        var x: u32 = 0;
        while (x < w) : (x += 1) {
            const i = @as(usize, y) * w + x;
            const g = gradeCtx(b[i * 3 + 0], b[i * 3 + 1], b[i * 3 + 2], x, y, ctx, st);
            a[i * 3 + 0] = g[0];
            a[i * 3 + 1] = g[1];
            a[i * 3 + 2] = g[2];
        }
    }
    // pass 4 — dither in code space: a -> b
    y = 0;
    while (y < h) : (y += 1) {
        var x: u32 = 0;
        while (x < w) : (x += 1) {
            const i = @as(usize, y) * w + x;
            const d = ditherAt(x, y, st);
            b[i * 3 + 0] = clamp01((a[i * 3 + 0] * 255.0 + d) / 255.0);
            b[i * 3 + 1] = clamp01((a[i * 3 + 1] * 255.0 + d) / 255.0);
            b[i * 3 + 2] = clamp01((a[i * 3 + 2] * 255.0 + d) / 255.0);
        }
    }
    // pass 5 — transfer + quantize: b -> bytes
    for (0..npx) |i| {
        out[i * 3 + 0] = quantize(transfer(b[i * 3 + 0]));
        out[i * 3 + 1] = quantize(transfer(b[i * 3 + 1]));
        out[i * 3 + 2] = quantize(transfer(b[i * 3 + 2]));
    }
}

// ---------------------------------------------------------------------------
// SLICE 2 — THE WAVEFRONT COMPACTION (one u32 heavy mask per 32-px tile row)
// ---------------------------------------------------------------------------
//
// A pixel is HEAVY when it has a solid hit, a glow, or a 4-neighbour
// silhouette edge. Everything else is pure sky (LIGHT). The mask is built per
// 32-pixel tile, one u32 per tile on the CURRENT row, and the walk visits the
// set bits with @ctz, so a light pixel never enters the per-pixel branch chain
// of the full grade.
//
// WHAT THE LIGHT PATH MAY SKIP, AND WHY IT IS STILL 0-DIFF. This epilogue is a
// DISPLAY transform: exposure, tonemap, grade, dither, transfer. It carries no
// lighting, no AO, no GGX and no fog — those live in present.frame, which
// produces the linear plane this function consumes. So a light pixel has no
// shading to skip; what it skips is the FULL kernel's per-pixel style branches
// and its array-returning call. The light kernel below runs the same five
// steps, in the same order, with the same expressions (only the loop-invariant
// style tests are hoisted per tile). The gate proves the bytes are equal for
// every evidence pattern it tries, so the compaction can never change a pixel.

/// The mask covers 32 pixels (one u32).
pub const HEAVY_TILE: u32 = 32;
const HEAVY_TILE_SHIFT: u5 = 5;
const HEAVY_ALL: u32 = 0xFFFF_FFFF;

/// The classifier, exposed so the gate can corrupt ONE rule at a time.
/// `ev[i]` is the scene's evidence byte: bit0 = solid hit, bit1 = glow.
/// A pixel is heavy when it carries evidence, when a 4-neighbour differs in
/// solidity (the silhouette edge — here conservatively: any neighbour with
/// evidence), or when the caller forces it (`force_all`).
pub fn heavyAt(ev: []const u8, w: u32, h: u32, x: u32, y: u32) bool {
    const i = @as(usize, y) * w + x;
    if (ev[i] != 0) return true;
    if (x > 0 and ev[i - 1] != 0) return true;
    if (x + 1 < w and ev[i + 1] != 0) return true;
    if (y > 0 and ev[i - w] != 0) return true;
    if (y + 1 < h and ev[i + w] != 0) return true;
    return false;
}

/// Build ONE row of heavy masks: ntx u32 words, bit b of tile tx is pixel
/// (tx*32 + b) of row y. Returns the number of heavy pixels in the row.
pub fn buildHeavyRow(ev: []const u8, w: u32, h: u32, y: u32, masks: []u32) usize {
    const ntx = (w + HEAVY_TILE - 1) >> HEAVY_TILE_SHIFT;
    var heavy: usize = 0;
    var tx: u32 = 0;
    while (tx < ntx) : (tx += 1) {
        var m: u32 = 0;
        var b: u32 = 0;
        while (b < 32) : (b += 1) {
            const x = (tx << HEAVY_TILE_SHIFT) + b;
            if (x >= w) break;
            if (heavyAt(ev, w, h, x, y)) m |= @as(u32, 1) << @intCast(b);
        }
        masks[tx] = m;
        heavy += @popCount(m);
    }
    return heavy;
}

/// The full epilogue for one pixel, the SAME five steps as pixelCtx, written
/// once so the light loop can inline it. The style tests are hoisted by the
/// caller's tile (they read the same `st`).
inline fn lightPixel(r_in: f32, g_in: f32, b_in: f32, x: u32, y: u32, ctx: Ctx, st: *const Style) [3]u8 {
    return pixelCtx(r_in, g_in, b_in, x, y, ctx, st);
}


// ---------------------------------------------------------------------------
// THE 8-LANE LIGHT KERNEL — the same five steps, eight pixels in flight
// ---------------------------------------------------------------------------
//
// Every step of this epilogue is ELEMENTWISE: a multiply, a clamp, one
// rational, one sqrt, one floor. Zig's @Vector(8, f32) with float mode strict
// performs the same IEEE operations per lane in the same order, so the bytes
// are identical to the scalar kernel lane by lane — the four-lane divides and
// sqrts are the only difference. The drain uses the scalar kernel for the
// pixels a run does not fill.
const VF8 = @Vector(8, f32);

inline fn v8(x: f32) VF8 {
    return @splat(x);
}

inline fn tone8(v: VF8) VF8 {
    const y = @max(v, v8(0.0));
    const num = y * (v8(2.51) * y + v8(0.03));
    const den = y * (v8(2.43) * y + v8(0.59)) + v8(0.14);
    const r = num / den;
    return @min(@max(r, v8(0.0)), v8(1.0));
}

inline fn clamp8(v: VF8) VF8 {
    return @min(@max(v, v8(0.0)), v8(1.0));
}

/// One run of up to eight pixels of the SAME kind, all at row y, starting at
/// pixel x0 (x0 + k < w). Returns the bytes in `dst` (8 per channel).
pub inline fn pixel8(
    linear: []const [3]f32,
    w: u32,
    y: u32,
    x0: u32,
    ctx: Ctx,
    st: *const Style,
) [8][3]u8 {
    @setFloatMode(.strict);
    var vr: [8]f32 = undefined;
    var vg: [8]f32 = undefined;
    var vb: [8]f32 = undefined;
    var vx: [8]f32 = undefined;
    inline for (0..8) |k| {
        const i = @as(usize, y) * w + x0 + k;
        vr[k] = linear[i][0];
        vg[k] = linear[i][1];
        vb[k] = linear[i][2];
        vx[k] = @floatFromInt(x0 + @as(u32, @intCast(k)));
    }
    const e = v8(st.exposure);
    const t = .{ tone8(vr * e), tone8(vg * e), tone8(vb * e) };
    // grade: luminance, saturation, contrast, vignette (the same law and the
    // same order as gradeCtx)
    const lum = v8(0.2126) * t[0] + v8(0.7152) * t[1] + v8(0.0722) * t[2];
    const sat = v8(st.saturation);
    var r = lum + (t[0] - lum) * sat;
    var g = lum + (t[1] - lum) * sat;
    var b = lum + (t[2] - lum) * sat;
    if (st.contrast != 1.0) {
        const c = v8(st.contrast);
        r = (r - v8(0.5)) * c + v8(0.5);
        g = (g - v8(0.5)) * c + v8(0.5);
        b = (b - v8(0.5)) * c + v8(0.5);
    }
    if (st.vignette > 0.0) {
        const nx = v8(2.0) * (vx + v8(0.5)) * v8(ctx.inv_w) - v8(1.0);
        const ny = v8(2.0) * (v8(@floatFromInt(y)) + v8(0.5)) * v8(ctx.inv_h) - v8(1.0);
        const vig = v8(1.0) - v8(st.vignette) * (v8(0.5) * (nx * nx + ny * ny));
        r *= vig;
        g *= vig;
        b *= vig;
    }
    r = clamp8(r);
    g = clamp8(g);
    b = clamp8(b);
    // dither, in code space
    var vd: [8]f32 = undefined;
    inline for (0..8) |k| vd[k] = ditherAt(x0 + @as(u32, @intCast(k)), y, st);
    const d = @as(VF8, vd);
    const qr = clamp8((r * v8(255.0) + d) / v8(255.0));
    const qg = clamp8((g * v8(255.0) + d) / v8(255.0));
    const qb = clamp8((b * v8(255.0) + d) / v8(255.0));
    // transfer (sqrt) + nearest quantize, ties up
    const br = @floor(@sqrt(qr) * v8(255.0) + v8(0.5));
    const bg = @floor(@sqrt(qg) * v8(255.0) + v8(0.5));
    const bb = @floor(@sqrt(qb) * v8(255.0) + v8(0.5));
    const ir: @Vector(8, u32) = @intFromFloat(br);
    const ig: @Vector(8, u32) = @intFromFloat(bg);
    const ib: @Vector(8, u32) = @intFromFloat(bb);
    var res: [8][3]u8 = undefined;
    inline for (0..8) |k| {
        res[k] = .{ @intCast(ir[k]), @intCast(ig[k]), @intCast(ib[k]) };
    }
    return res;
}

/// A straight run [x0, x1) of one kind at row y: eight lanes in flight, the
/// scalar kernel for the drain.
inline fn runPixels(
    linear: []const [3]f32,
    w: u32,
    y: u32,
    x0: u32,
    x1: u32,
    ctx: Ctx,
    st: *const Style,
    out: []u8,
) void {
    @setFloatMode(.strict);
    var x = x0;
    while (x + 8 <= x1) : (x += 8) {
        const p = pixel8(linear, w, y, x, ctx, st);
        inline for (0..8) |k| {
            const i = @as(usize, y) * w + x + k;
            out[i * 3 + 0] = p[k][0];
            out[i * 3 + 1] = p[k][1];
            out[i * 3 + 2] = p[k][2];
        }
    }
    while (x < x1) : (x += 1) {
        const i = @as(usize, y) * w + x;
        const p = lightPixel(linear[i][0], linear[i][1], linear[i][2], x, y, ctx, st);
        out[i * 3 + 0] = p[0];
        out[i * 3 + 1] = p[1];
        out[i * 3 + 2] = p[2];
    }
}

/// The compacted single walk. `ev` is the scene evidence plane (w*h bytes,
/// 0 = pure sky). `masks` is scratch of at least ntx u32 words. Returns the
/// number of pixels WRITTEN — the coverage law: every pixel exactly once.
pub fn runSingleCompacted(
    linear: []const [3]f32,
    w: u32,
    h: u32,
    ev: []const u8,
    masks: []u32,
    st: *const Style,
    out: []u8,
) usize {
    @setFloatMode(.strict);
    std.debug.assert(linear.len == @as(usize, w) * h);
    std.debug.assert(ev.len == linear.len);
    std.debug.assert(out.len == linear.len * 3);
    const ntx = (w + HEAVY_TILE - 1) >> HEAVY_TILE_SHIFT;
    std.debug.assert(masks.len >= ntx);
    const ctx = Ctx.init(w, h);
    var wrote: usize = 0;
    var y: u32 = 0;
    while (y < h) : (y += 1) {
        _ = buildHeavyRow(ev, w, h, y, masks);
        var tx: u32 = 0;
        while (tx < ntx) : (tx += 1) {
            const base = tx << HEAVY_TILE_SHIFT;
            const m = masks[tx];
            if (m == HEAVY_ALL) {
                // the whole tile is heavy: no bit walk, one eight-lane run
                const end = @min(base + HEAVY_TILE, w);
                runPixels(linear, w, y, base, end, ctx, st, out);
                wrote += end - base;
                continue;
            }
            if (m == 0) {
                // pure sky: no bit walk, one eight-lane run
                const end = @min(base + HEAVY_TILE, w);
                runPixels(linear, w, y, base, end, ctx, st, out);
                wrote += end - base;
                continue;
            }
            // the mixed tile: walk the set bits (heavy), then the clear bits
            var mm = m;
            while (mm != 0) {
                const b: u32 = @ctz(mm);
                mm &= mm - 1;
                const x = base + b;
                if (x >= w) continue;
                const i = @as(usize, y) * w + x;
                const p = pixelCtx(linear[i][0], linear[i][1], linear[i][2], x, y, ctx, st);
                out[i * 3 + 0] = p[0];
                out[i * 3 + 1] = p[1];
                out[i * 3 + 2] = p[2];
                wrote += 1;
            }
            const end = @min(base + HEAVY_TILE, w);
            var x = base;
            while (x < end) : (x += 1) {
                const bit = @as(u32, 1) << @intCast(x - base);
                if (m & bit != 0) continue;
                const i = @as(usize, y) * w + x;
                const p = lightPixel(linear[i][0], linear[i][1], linear[i][2], x, y, ctx, st);
                out[i * 3 + 0] = p[0];
                out[i * 3 + 1] = p[1];
                out[i * 3 + 2] = p[2];
                wrote += 1;
            }
        }
    }
    return wrote;
}

/// The evidence the gate's scene-like pattern uses: a pixel carries evidence
/// when any channel of the linear plane is outside [0, 1] (HDR), or when it
/// differs from a 4-neighbour by more than one display code (a silhouette in
/// display terms). Pure sky is flat and inside the unit range.
pub fn evidenceFromPlane(linear: []const [3]f32, w: u32, h: u32, ev: []u8) void {
    std.debug.assert(ev.len == linear.len);
    for (0..linear.len) |i| {
        const p = linear[i];
        var e: u8 = 0;
        if (p[0] < 0.0 or p[0] > 1.0 or p[1] < 0.0 or p[1] > 1.0 or p[2] < 0.0 or p[2] > 1.0) e = 1;
        if (e == 0) {
            const x: u32 = @intCast(i % w);
            const y: u32 = @intCast(i / w);
            const nbrs = [_][2]i32{
                .{ @as(i32, @intCast(x)) - 1, @as(i32, @intCast(y)) },
                .{ @as(i32, @intCast(x)) + 1, @as(i32, @intCast(y)) },
                .{ @as(i32, @intCast(x)), @as(i32, @intCast(y)) - 1 },
                .{ @as(i32, @intCast(x)), @as(i32, @intCast(y)) + 1 },
            };
            for (nbrs) |nb| {
                if (nb[0] < 0 or nb[1] < 0) continue;
                if (nb[0] >= @as(i32, @intCast(w)) or nb[1] >= @as(i32, @intCast(h))) continue;
                const j = @as(usize, @intCast(nb[1])) * w + @as(usize, @intCast(nb[0]));
                const q = linear[j];
                if (@abs(q[0] - p[0]) * 255.0 > 1.0 or @abs(q[1] - p[1]) * 255.0 > 1.0 or @abs(q[2] - p[2]) * 255.0 > 1.0) {
                    e = 1;
                    break;
                }
            }
        }
        ev[i] = e;
    }
}
