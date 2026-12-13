// Mosaic slice 5 — the display epilogue, WGSL twin.
//
// The SAME five steps, in the SAME order, with the SAME f32 expressions as
// runtime/src/display_epilogue.zig:
//   1. exposure      v = c * E
//   2. tonemap       the tree's ACES fit (Narkowicz), clamped [0,1]
//   3. grade         luminance -> saturation -> contrast(0.5) -> vignette,
//                    then clamp [0,1]  (AFTER the tonemap)
//   4. dither        the 4x4 Bayer offset in code space
//   5. transfer      gamma 2.0 (sqrt) + nearest quantize, ties UP
//
// The byte is u32(floor(sqrt(clamp(q,0,255)/255)*255 + 0.5), the same tie
// rule the Zig quantize states once. Nothing here reorders a step.

struct Params {
    exposure: f32,
    saturation: f32,
    contrast: f32,
    vignette: f32,
    width: u32,
    height: u32,
    n: u32,
    dither: u32,
};

@group(0) @binding(0) var<uniform> p: Params;
@group(0) @binding(1) var<storage, read> src: array<f32>;
@group(0) @binding(2) var<storage, read_write> dst: array<u32>;

fn bayer4(x: u32, y: u32) -> f32 {
    // the classic 4x4 Bayer matrix, scaled to [-0.5, +0.5) code units
    var m = array<f32, 16>(0.0, 8.0, 2.0, 10.0, 12.0, 4.0, 14.0, 6.0, 3.0, 11.0, 1.0, 9.0, 15.0, 7.0, 13.0, 5.0);
    let v = m[(y & 3u) * 4u + (x & 3u)];
    return (v + 0.5) * (1.0 / 16.0) - 0.5;
}

fn tonemap(x: f32) -> f32 {
    let y = max(x, 0.0);
    let num = y * (2.51 * y + 0.03);
    let den = y * (2.43 * y + 0.59) + 0.14;
    let r = num / den;
    return min(max(r, 0.0), 1.0);
}

fn clamp01(v: f32) -> f32 {
    return min(max(v, 0.0), 1.0);
}

fn quantize(v: f32) -> u32 {
    // the stated tie rule: floor(v*255 + 0.5) — an exact .5 goes UP
    return u32(floor(v * 255.0 + 0.5));
}

@compute @workgroup_size(64)
fn main(@builtin(global_invocation_id) gid: vec3<u32>) {
    let i = gid.x;
    if (i >= p.n) {
        return;
    }
    let x = i % p.width;
    let y = i / p.width;

    // 1. exposure
    let er = src[i * 3u + 0u] * p.exposure;
    let eg = src[i * 3u + 1u] * p.exposure;
    let eb = src[i * 3u + 2u] * p.exposure;
    // 2. tonemap (the tree's curve)
    let tr = tonemap(er);
    let tg = tonemap(eg);
    let tb = tonemap(eb);
    // 3. grade, after the tonemap
    let lum = 0.2126 * tr + 0.7152 * tg + 0.0722 * tb;
    var r = lum + (tr - lum) * p.saturation;
    var g = lum + (tg - lum) * p.saturation;
    var b = lum + (tb - lum) * p.saturation;
    if (p.contrast != 1.0) {
        r = (r - 0.5) * p.contrast + 0.5;
        g = (g - 0.5) * p.contrast + 0.5;
        b = (b - 0.5) * p.contrast + 0.5;
    }
    if (p.vignette > 0.0) {
        let inv_w = 1.0 / f32(p.width);
        let inv_h = 1.0 / f32(p.height);
        let nx = 2.0 * (f32(x) + 0.5) * inv_w - 1.0;
        let ny = 2.0 * (f32(y) + 0.5) * inv_h - 1.0;
        let vig = 1.0 - p.vignette * (0.5 * (nx * nx + ny * ny));
        r = r * vig;
        g = g * vig;
        b = b * vig;
    }
    r = clamp01(r);
    g = clamp01(g);
    b = clamp01(b);
    // 4. dither in code space
    var d = 0.0;
    if (p.dither != 0u) {
        d = bayer4(x, y);
    }
    // 5. transfer + nearest quantize
    dst[i * 3u + 0u] = quantize(sqrt(clamp01(r * 255.0 + d) / 255.0));
    dst[i * 3u + 1u] = quantize(sqrt(clamp01(g * 255.0 + d) / 255.0));
    dst[i * 3u + 2u] = quantize(sqrt(clamp01(b * 255.0 + d) / 255.0));
}
