//! B4 — full GGX specular + IBL material law (the Zig reference of the twin).
//!
//! One sample is 24 f32 words:
//!   [0..2]  N (unit, world)
//!   [3]     pad
//!   [4..6]  V (unit, view toward the eye)
//!   [7]     pad
//!   [8..10] L (unit, toward the light)
//!   [11]    pad
//!   [12..14] albedo (linear)
//!   [15]    metallic  0..1
//!   [16..18] sky colour of the hemisphere IBL
//!   [19..21] ground colour of the hemisphere IBL
//!   [22]    roughness 0..1 (perceptual; the law squares it twice)
//!   [23]    light intensity
//!
//! The output is 4 f32: the linear RGB radiance and one zero word.
//!
//! The law is closed-form and integer-free: the FULL GGX distribution with the
//! Smith height-correlated masking, the Schlick quintic Fresnel (no pow), and
//! the split-sum IBL with a hemisphere environment. Every operation is
//! mul/add/div/sqrt in one fixed order, and `runtime/src/pbr_material.wgsl`,
//! the WGSL twin, follows the same order. Its output agrees within 2 ULP on
//! SwiftShader (the pinned B4 gate; 110 of 4,096 words differ by 1..2 ULP) and
//! within 84 ULP / 5.1e-6 relative on Mesa lavapipe (docs/B10_SECOND_DRIVER.md).
//! Exact bit agreement depends on the driver's shader compiler. No tables, no
//! transcendentals.

pub const WORDS_IN: usize = 24;
pub const WORDS_OUT: usize = 4;
pub const PI: f32 = 3.14159265358979323846;

fn dot3(ax: f32, ay: f32, az: f32, bx: f32, by: f32, bz: f32) f32 {
    return ax * bx + ay * by + az * bz;
}

/// Fifth power the long way (exactly the same muls as the WGSL twin).
fn pow5(x: f32) f32 {
    const x2 = x * x;
    const x4 = x2 * x2;
    return x4 * x;
}

/// One colour channel of the material response.
fn channel(
    alb: f32,
    f0: f32,
    kd: f32,
    spec: f32,
    ndl: f32,
    light: f32,
    sky: f32,
    ground: f32,
    nweight: f32,
    rweight: f32,
    f5: f32,
    rough: f32,
) f32 {
    // direct: (kd * albedo / PI + spec) * ndl * light
    const kd_alb = kd * alb;
    const kd_alb_pi = kd_alb / PI;
    const brdf = kd_alb_pi + spec;
    const direct = brdf * ndl * light;
    // IBL diffuse: kd * albedo * hemisphere irradiance along N
    const irr = ground + (sky - ground) * nweight;
    const diff_ibl = kd_alb * irr;
    // IBL specular: hemisphere environment along R, split-sum Fresnel
    const env = ground + (sky - ground) * rweight;
    const f_ibl = f0 + (rough - f0) * f5;
    const spec_ibl = env * f_ibl;
    return direct + diff_ibl + spec_ibl;
}

pub fn shade(s: *const [WORDS_IN]f32, out: *[WORDS_OUT]f32) void {
    const nx = s[0];
    const ny = s[1];
    const nz = s[2];
    const vx = s[4];
    const vy = s[5];
    const vz = s[6];
    const lx = s[8];
    const ly = s[9];
    const lz = s[10];
    const ar = s[12];
    const ag = s[13];
    const ab = s[14];
    const met = s[15];
    const sky_r = s[16];
    const sky_g = s[17];
    const sky_b = s[18];
    const gnd_r = s[19];
    const gnd_g = s[20];
    const gnd_b = s[21];
    const rough = s[22];
    const light = s[23];

    // half vector, normalised
    var hx = vx + lx;
    var hy = vy + ly;
    var hz = vz + lz;
    const hl = @sqrt(hx * hx + hy * hy + hz * hz);
    hx = hx / hl;
    hy = hy / hl;
    hz = hz / hl;

    const ndv0 = dot3(nx, ny, nz, vx, vy, vz);
    const ndv = @max(ndv0, 1e-4);
    const ndl0 = dot3(nx, ny, nz, lx, ly, lz);
    const ndl = @max(ndl0, 1e-4);
    const ndh0 = dot3(nx, ny, nz, hx, hy, hz);
    const ndh = @max(ndh0, 0.0);
    const vdh0 = dot3(vx, vy, vz, hx, hy, hz);
    const vdh = @max(vdh0, 0.0);

    // GGX / Trowbridge-Reitz, alpha = roughness^2 squared again
    const a = rough * rough;
    const a2 = a * a;
    const ndh2 = ndh * ndh;
    const dm = a2 - 1.0;
    const dbase = ndh2 * dm + 1.0;
    const dnum = a2;
    const dden = PI * dbase * dbase;
    const dist = dnum / dden;

    // Smith height-correlated masking, one G1 per direction
    const om = 1.0 - a2;
    const sv = @sqrt(a2 + om * ndv * ndv);
    const sl = @sqrt(a2 + om * ndl * ndl);
    const g1v = 2.0 * ndv / (ndv + sv);
    const g1l = 2.0 * ndl / (ndl + sl);
    const vis = g1v * g1l;

    // Schlick quintic Fresnel weight
    const f5 = pow5(1.0 - vdh);

    // hemisphere weights: N for the diffuse irradiance, R for the specular env
    const nweight = ny * 0.5 + 0.5;
    // R = 2 (N.V) N - V
    const two_ndv = 2.0 * ndv;
    const ry = two_ndv * ny - vy;
    const rweight = ry * 0.5 + 0.5;

    // per-channel Fresnel, kD and specular share the D*G term
    const spec_dg = dist * vis;
    const spec_div = 4.0 * ndv * ndl;
    const ones_met = 1.0 - met;

    const f0r = 0.04 + (ar - 0.04) * met;
    const fr = f0r + (1.0 - f0r) * f5;
    const kdr = (1.0 - fr) * ones_met;
    const specr = spec_dg * fr / spec_div;

    const f0g = 0.04 + (ag - 0.04) * met;
    const fg = f0g + (1.0 - f0g) * f5;
    const kdg = (1.0 - fg) * ones_met;
    const specg = spec_dg * fg / spec_div;

    const f0b = 0.04 + (ab - 0.04) * met;
    const fb = f0b + (1.0 - f0b) * f5;
    const kdb = (1.0 - fb) * ones_met;
    const specb = spec_dg * fb / spec_div;

    // the split-sum IBL roughness line: max(1 - roughness, f0)
    const rmr = 1.0 - rough;
    const rr = if (rmr > f0r) rmr else f0r;
    const rg = if (rmr > f0g) rmr else f0g;
    const rb = if (rmr > f0b) rmr else f0b;

    out[0] = channel(ar, f0r, kdr, specr, ndl, light, sky_r, gnd_r, nweight, rweight, f5, rr);
    out[1] = channel(ag, f0g, kdg, specg, ndl, light, sky_g, gnd_g, nweight, rweight, f5, rg);
    out[2] = channel(ab, f0b, kdb, specb, ndl, light, sky_b, gnd_b, nweight, rweight, f5, rb);
    out[3] = 0.0;
}
