//! B5 — the post-FX tail: bloom add, grade (saturation, contrast, vignette),
//! the Narkowicz ACES tonemap, the 4x4 Bayer dither and the 8-bit quantize.
//!
//! This is the same law as the tail of `present.frame` (lines "the additive
//! glow", "the grade", "the filmic tail") with the tonemap and the dither table
//! taken straight from `present.zig` (`present.tonemap`, `present.bayer4`) so
//! there is one ACES law and one Bayer table in the tree.
//!
//! The parameters are the `present.Style` defaults, copied into a flat struct
//! so the WGSL twin can read the same numbers from one uniform.

const present = @import("present.zig");

/// 8 f32 slots, the same order the WGSL uniform reads them.
pub const Params = extern struct {
    w: f32 = 96,
    h: f32 = 64,
    tonemap: f32 = 1,
    dither: f32 = 1,
    exposure: f32 = 1.22,
    saturation: f32 = 1.24,
    contrast: f32 = 1.10,
    vignette: f32 = 0.34,
};

pub fn paramsFromStyle(st: *const present.Style, w: u32, h: u32) Params {
    return .{
        .w = @floatFromInt(w),
        .h = @floatFromInt(h),
        .tonemap = if (st.tonemap) 1 else 0,
        .dither = if (st.dither) 1 else 0,
        .exposure = st.exposure,
        .saturation = st.saturation,
        .contrast = st.contrast,
        .vignette = st.vignette,
    };
}

/// The final 8-bit byte of one channel: exposure, tonemap, 255 scale, dither,
/// clamp, round. The exact law of `present.finalByte`.
fn byteOf(x: f32, p: *const Params, xpix: u32, ypix: u32) u8 {
    var v = x * p.exposure;
    if (p.tonemap > 0.5) v = present.tonemap(v);
    var q = v * 255.0;
    if (p.dither > 0.5) q += present.bayer4(xpix, ypix);
    if (q < 0.0) q = 0.0;
    if (q > 255.0) q = 255.0;
    return @intFromFloat(@floor(q + 0.5));
}

/// One pixel of the post pass: HDR colour + the bloom veil in, RGBA out.
pub fn pixel(hdr: *const [3]f32, veil: *const [3]f32, x: u32, y: u32, p: *const Params) [4]u8 {
    var r = hdr[0] + veil[0];
    var g = hdr[1] + veil[1];
    var b = hdr[2] + veil[2];

    if (p.saturation != 1.0) {
        const lum = 0.2126 * r + 0.7152 * g + 0.0722 * b;
        r = lum + (r - lum) * p.saturation;
        g = lum + (g - lum) * p.saturation;
        b = lum + (b - lum) * p.saturation;
    }
    if (p.contrast != 1.0) {
        const pivot: f32 = 0.18;
        r = (r - pivot) * p.contrast + pivot;
        g = (g - pivot) * p.contrast + pivot;
        b = (b - pivot) * p.contrast + pivot;
    }
    if (p.vignette > 0.0) {
        const inv_w = 1.0 / p.w;
        const inv_h = 1.0 / p.h;
        const nx2 = 2.0 * (@as(f32, @floatFromInt(x)) + 0.5) * inv_w - 1.0;
        const ny2 = 2.0 * (@as(f32, @floatFromInt(y)) + 0.5) * inv_h - 1.0;
        const d2n = 0.5 * (nx2 * nx2 + ny2 * ny2);
        const vf2 = 1.0 - p.vignette * d2n;
        r *= vf2;
        g *= vf2;
        b *= vf2;
    }

    return .{ byteOf(r, p, x, y), byteOf(g, p, x, y), byteOf(b, p, x, y), 255 };
}
