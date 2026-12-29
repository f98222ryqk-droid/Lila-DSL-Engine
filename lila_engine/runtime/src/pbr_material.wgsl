// pbr_material.wgsl — B4: the WGSL twin of `runtime/src/pbr_material.zig`.
//
// The same full GGX + Schlick + split-sum IBL law, scalar by scalar in the same
// order: mul/add/div/sqrt only, no pow, no tables, no transcendentals. On
// SwiftShader every output word is within 2 ULP of the Zig reference (110 of
// 4,096 words differ by 1..2 ULP, the pinned B4 gate); on Mesa lavapipe the
// measured bound is 84 ULP / 5.1e-6 relative (docs/B10_SECOND_DRIVER.md).
// Exact bit agreement depends on the driver's shader compiler.
//
// Bindings: 0 cases (24 f32 = 6 vec4 per sample), 1 out (4 u32 per sample),
//           2 params (p0.x = sample count).

struct Params {
    p0: vec4<f32>,
};

@group(0) @binding(0) var<storage, read> cases: array<vec4<f32>>;
@group(0) @binding(1) var<storage, read_write> out: array<u32>;
@group(0) @binding(2) var<uniform> params: Params;

const PI: f32 = 3.14159265358979323846;

fn pow5(x: f32) -> f32 {
    let x2 = x * x;
    let x4 = x2 * x2;
    return x4 * x;
}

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
    roughterm: f32,
) -> f32 {
    let kd_alb = kd * alb;
    let kd_alb_pi = kd_alb / PI;
    let brdf = kd_alb_pi + spec;
    let direct = brdf * ndl * light;
    let irr = ground + (sky - ground) * nweight;
    let diff_ibl = kd_alb * irr;
    let env = ground + (sky - ground) * rweight;
    let f_ibl = f0 + (roughterm - f0) * f5;
    let spec_ibl = env * f_ibl;
    return direct + diff_ibl + spec_ibl;
}

@compute @workgroup_size(64)
fn pb_main(@builtin(global_invocation_id) gid: vec3<u32>) {
    let i = gid.x;
    let n = u32(params.p0.x);
    if (i >= n) {
        return;
    }
    let base = i * 6u;
    let c0 = cases[base + 0u];
    let c1 = cases[base + 1u];
    let c2 = cases[base + 2u];
    let c3 = cases[base + 3u];
    let c4 = cases[base + 4u];
    let c5 = cases[base + 5u];

    let nx = c0.x;
    let ny = c0.y;
    let nz = c0.z;
    let vx = c1.x;
    let vy = c1.y;
    let vz = c1.z;
    let lx = c2.x;
    let ly = c2.y;
    let lz = c2.z;
    let ar = c3.x;
    let ag = c3.y;
    let ab = c3.z;
    let met = c3.w;
    let sky_r = c4.x;
    let sky_g = c4.y;
    let sky_b = c4.z;
    let gnd_r = c4.w;
    let gnd_g = c5.x;
    let gnd_b = c5.y;
    let rough = c5.z;
    let light = c5.w;

    var hx = vx + lx;
    var hy = vy + ly;
    var hz = vz + lz;
    let hl = sqrt(hx * hx + hy * hy + hz * hz);
    hx = hx / hl;
    hy = hy / hl;
    hz = hz / hl;

    let ndv0 = nx * vx + ny * vy + nz * vz;
    let ndv = max(ndv0, 1e-4);
    let ndl0 = nx * lx + ny * ly + nz * lz;
    let ndl = max(ndl0, 1e-4);
    let ndh0 = nx * hx + ny * hy + nz * hz;
    let ndh = max(ndh0, 0.0);
    let vdh0 = vx * hx + vy * hy + vz * hz;
    let vdh = max(vdh0, 0.0);

    let a = rough * rough;
    let a2 = a * a;
    let ndh2 = ndh * ndh;
    let dm = a2 - 1.0;
    let dbase = ndh2 * dm + 1.0;
    let dnum = a2;
    let dden = PI * dbase * dbase;
    let dist = dnum / dden;

    let om = 1.0 - a2;
    let sv = sqrt(a2 + om * ndv * ndv);
    let sl = sqrt(a2 + om * ndl * ndl);
    let g1v = 2.0 * ndv / (ndv + sv);
    let g1l = 2.0 * ndl / (ndl + sl);
    let vis = g1v * g1l;

    let f5 = pow5(1.0 - vdh);

    let nweight = ny * 0.5 + 0.5;
    let two_ndv = 2.0 * ndv;
    let ry = two_ndv * ny - vy;
    let rweight = ry * 0.5 + 0.5;

    let spec_dg = dist * vis;
    let spec_div = 4.0 * ndv * ndl;
    let ones_met = 1.0 - met;

    let f0r = 0.04 + (ar - 0.04) * met;
    let fr = f0r + (1.0 - f0r) * f5;
    let kdr = (1.0 - fr) * ones_met;
    let specr = spec_dg * fr / spec_div;

    let f0g = 0.04 + (ag - 0.04) * met;
    let fg = f0g + (1.0 - f0g) * f5;
    let kdg = (1.0 - fg) * ones_met;
    let specg = spec_dg * fg / spec_div;

    let f0b = 0.04 + (ab - 0.04) * met;
    let fb = f0b + (1.0 - f0b) * f5;
    let kdb = (1.0 - fb) * ones_met;
    let specb = spec_dg * fb / spec_div;

    let rmr = 1.0 - rough;
    let rr = select(f0r, rmr, rmr > f0r);
    let rg = select(f0g, rmr, rmr > f0g);
    let rb = select(f0b, rmr, rmr > f0b);

    let orr = channel(ar, f0r, kdr, specr, ndl, light, sky_r, gnd_r, nweight, rweight, f5, rr);
    let og = channel(ag, f0g, kdg, specg, ndl, light, sky_g, gnd_g, nweight, rweight, f5, rg);
    let ob = channel(ab, f0b, kdb, specb, ndl, light, sky_b, gnd_b, nweight, rweight, f5, rb);

    let o = i * 4u;
    out[o + 0u] = bitcast<u32>(orr);
    out[o + 1u] = bitcast<u32>(og);
    out[o + 2u] = bitcast<u32>(ob);
    out[o + 3u] = 0u;
}
