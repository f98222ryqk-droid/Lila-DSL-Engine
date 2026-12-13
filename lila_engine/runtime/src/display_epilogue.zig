//! Mosaic slice 5 — the single-pass display epilogue (opt-in).
//!
//! THE FIVE STEPS, IN THIS ORDER, ONCE PER PIXEL:
//!   1. exposure      v = c * E                      (linear HDR)
//!   2. tonemap       t = present.tonemap(v)         (THE TREE'S OWN CURVE)
//!   3. grade         luminance / saturation / contrast / vignette,
//!                    applied AFTER the tonemap (display-referred)
//!   4. dither        the 4x4 Bayer value in code space, |d| <= 48/255 LSB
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
        clamp01(gr[0] * 255.0 + d) / 255.0,
        clamp01(gr[1] * 255.0 + d) / 255.0,
        clamp01(gr[2] * 255.0 + d) / 255.0,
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
            b[i * 3 + 0] = clamp01(a[i * 3 + 0] * 255.0 + d) / 255.0;
            b[i * 3 + 1] = clamp01(a[i * 3 + 1] * 255.0 + d) / 255.0;
            b[i * 3 + 2] = clamp01(a[i * 3 + 2] * 255.0 + d) / 255.0;
        }
    }
    // pass 5 — transfer + quantize: b -> bytes
    for (0..npx) |i| {
        out[i * 3 + 0] = quantize(transfer(b[i * 3 + 0]));
        out[i * 3 + 1] = quantize(transfer(b[i * 3 + 1]));
        out[i * 3 + 2] = quantize(transfer(b[i * 3 + 2]));
    }
}
