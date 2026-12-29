// postfx.wgsl — B5: the WGSL twin of `runtime/src/postfx.zig`.
//
// The same tail: bloom veil add, saturation, contrast, vignette, the Narkowicz
// ACES fit, the 4x4 Bayer dither and the 8-bit quantize, scalar by scalar in the
// same order. The output is 8-bit RGBA, so the frame hash is a byte hash.
//
// Bindings: 0 cases (6 f32 per pixel: HDR rgb, veil rgb), 1 out (1 u32 RGBA per
//           pixel), 2 params (p0 = w, h, tonemap, dither; p1 = exposure,
//           saturation, contrast, vignette).

struct Params {
    p0: vec4<f32>,
    p1: vec4<f32>,
};

@group(0) @binding(0) var<storage, read> cases: array<f32>;
@group(0) @binding(1) var<storage, read_write> out: array<u32>;
@group(0) @binding(2) var<uniform> params: Params;

const BAYER = array<f32, 16>(
    -0.46875, 0.03125, -0.34375, 0.15625,
    0.28125, -0.21875, 0.40625, -0.09375,
    -0.28125, 0.21875, -0.40625, 0.09375,
    0.46875, -0.03125, 0.34375, -0.15625,
);

fn bayer4(x: u32, y: u32) -> f32 {
    return BAYER[(y & 3u) * 4u + (x & 3u)];
}

fn aces(x: f32) -> f32 {
    let y = max(x, 0.0);
    let num = y * (2.51 * y + 0.03);
    let den = y * (2.43 * y + 0.59) + 0.14;
    let r = num / den;
    return min(max(r, 0.0), 1.0);
}

fn byte_of(x: f32, xpix: u32, ypix: u32) -> u32 {
    var v = x * params.p1.x;
    if (params.p0.z > 0.5) {
        v = aces(v);
    }
    var q = v * 255.0;
    if (params.p0.w > 0.5) {
        q = q + bayer4(xpix, ypix);
    }
    let qc = min(max(q, 0.0), 255.0);
    return u32(floor(qc + 0.5));
}

@compute @workgroup_size(64)
fn pf_main(@builtin(global_invocation_id) gid: vec3<u32>) {
    let i = gid.x;
    let w = u32(params.p0.x);
    let h = u32(params.p0.y);
    if (i >= w * h) {
        return;
    }
    let x = i % w;
    let y = i / w;

    let b = i * 6u;
    let hr = cases[b + 0u];
    let hg = cases[b + 1u];
    let hb = cases[b + 2u];
    let vr = cases[b + 3u];
    let vg = cases[b + 4u];
    let vb = cases[b + 5u];

    var r = hr + vr;
    var g = hg + vg;
    var bl = hb + vb;

    let sat = params.p1.y;
    if (sat != 1.0) {
        let lum = 0.2126 * r + 0.7152 * g + 0.0722 * bl;
        r = lum + (r - lum) * sat;
        g = lum + (g - lum) * sat;
        bl = lum + (bl - lum) * sat;
    }
    let con = params.p1.z;
    if (con != 1.0) {
        let pivot: f32 = 0.18;
        r = (r - pivot) * con + pivot;
        g = (g - pivot) * con + pivot;
        bl = (bl - pivot) * con + pivot;
    }
    let vig = params.p1.w;
    if (vig > 0.0) {
        let inv_w = 1.0 / params.p0.x;
        let inv_h = 1.0 / params.p0.y;
        let nx2 = 2.0 * (f32(x) + 0.5) * inv_w - 1.0;
        let ny2 = 2.0 * (f32(y) + 0.5) * inv_h - 1.0;
        let d2n = 0.5 * (nx2 * nx2 + ny2 * ny2);
        let vf2 = 1.0 - vig * d2n;
        r = r * vf2;
        g = g * vf2;
        bl = bl * vf2;
    }

    let br = byte_of(r, x, y);
    let bg = byte_of(g, x, y);
    let bb = byte_of(bl, x, y);
    out[i] = br | (bg << 8u) | (bb << 16u) | (255u << 24u);
}
