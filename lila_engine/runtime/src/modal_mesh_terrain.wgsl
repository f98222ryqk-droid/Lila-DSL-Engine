// modal_mesh_terrain.wgsl — B2: the WGSL side of the terrain path's twin.
//
// The same law as `hitTerrain` in modal_mesh.zig: the conservative AABB reject,
// then two front-face Moller-Trumbore solves per cell over the height grid,
// nearest t wins, miss is -1. Every operation is mul/add/div/sqrt in the same
// order as the Zig path.
//
// Bindings: 0 cases (vec4 x2 per ray), 1 out (2 u32 per ray),
//           2 heights (f32), 3 params (3 vec4 f32):
//             p0 = (n, cols, rows, cell)
//             p1 = (ox, oy, oz, minh)
//             p2 = (maxh, tx, ty, tz)

struct Params {
    p0: vec4<f32>,
    p1: vec4<f32>,
    p2: vec4<f32>,
};

@group(0) @binding(0) var<storage, read> cases: array<vec4<f32>>;
@group(0) @binding(1) var<storage, read_write> out: array<u32>;
@group(0) @binding(2) var<storage, read> heights: array<f32>;
@group(0) @binding(3) var<uniform> params: Params;

fn sub3(a: vec3<f32>, b: vec3<f32>) -> vec3<f32> {
    return a - b;
}
fn cross3(a: vec3<f32>, b: vec3<f32>) -> vec3<f32> {
    return vec3<f32>(a.y * b.z - a.z * b.y, a.z * b.x - a.x * b.z, a.x * b.y - a.y * b.x);
}
fn dot3(a: vec3<f32>, b: vec3<f32>) -> f32 {
    return a.x * b.x + a.y * b.y + a.z * b.z;
}

fn hitTri(o: vec3<f32>, d: vec3<f32>, a: vec3<f32>, b: vec3<f32>, cc: vec3<f32>) -> f32 {
    let e1 = sub3(b, a);
    let e2 = sub3(cc, a);
    let p = cross3(d, e2);
    let det = dot3(e1, p);
    if (det <= 1e-8) {
        return -1.0;
    }
    let inv = 1.0 / det;
    let s = sub3(o, a);
    let u = dot3(s, p) * inv;
    if (u < 0.0 || u > 1.0) {
        return -1.0;
    }
    let qv = cross3(s, e1);
    let v = dot3(d, qv) * inv;
    if (v < 0.0 || u + v > 1.0) {
        return -1.0;
    }
    let t = dot3(e2, qv) * inv;
    if (t > 1e-4) {
        return t;
    }
    return -1.0;
}

fn comp(v: vec3<f32>, a: u32) -> f32 {
    if (a == 0u) {
        return v.x;
    }
    if (a == 1u) {
        return v.y;
    }
    return v.z;
}

@compute @workgroup_size(64)
fn mt_main(@builtin(global_invocation_id) gid: vec3<u32>) {
    let ci = gid.x;
    if (ci >= u32(params.p0.x)) {
        return;
    }
    let cols = u32(params.p0.y);
    let rows = u32(params.p0.z);
    let cell = params.p0.w;
    let ox = params.p1.x;
    let oy = params.p1.y;
    let oz = params.p1.z;
    let minh = params.p1.w;
    let maxh = params.p2.x;
    let tx = params.p2.y;
    let ty = params.p2.z;
    let tz = params.p2.w;

    let o = cases[ci * 2u].xyz;
    let d = cases[ci * 2u + 1u].xyz;

    let base = ci * 2u;

    if (cols == 0u || rows == 0u) {
        out[base + 0u] = 0u;
        out[base + 1u] = bitcast<u32>(-1.0);
        return;
    }

    let x0 = ox + tx;
    let z0 = oz + tz;
    let yb = oy + ty;
    let x1 = x0 + f32(cols) * cell;
    let z1 = z0 + f32(rows) * cell;

    // conservative AABB reject
    var tmin: f32 = 1e-4;
    var tmax: f32 = 1e30;
    let hs = vec3<f32>(0.5 * (x1 - x0), 0.5 * (maxh - minh), 0.5 * (z1 - z0));
    let cs = vec3<f32>(x0 + hs.x, yb + minh + hs.y, z0 + hs.z);
    var a: u32 = 0u;
    loop {
        if (a >= 3u) {
            break;
        }
        let oo = comp(o, a) - comp(cs, a);
        let dsa = comp(d, a);
        let hsa = comp(hs, a);
        if (abs(dsa) < 1e-8) {
            if (abs(oo) > hsa) {
                out[base + 0u] = 0u;
                out[base + 1u] = bitcast<u32>(-1.0);
                return;
            }
        } else {
            var t1 = (-hsa - oo) / dsa;
            var t2 = (hsa - oo) / dsa;
            if (t1 > t2) {
                let tmp = t1;
                t1 = t2;
                t2 = tmp;
            }
            if (t1 > tmin) {
                tmin = t1;
            }
            if (t2 < tmax) {
                tmax = t2;
            }
            if (tmin > tmax) {
                out[base + 0u] = 0u;
                out[base + 1u] = bitcast<u32>(-1.0);
                return;
            }
        }
        a = a + 1u;
    }

    var best: f32 = 1e30;
    let stride = cols + 1u;
    var rr: u32 = 0u;
    loop {
        if (rr >= rows) {
            break;
        }
        var cc: u32 = 0u;
        loop {
            if (cc >= cols) {
                break;
            }
            let xa = x0 + f32(cc) * cell;
            let xb = xa + cell;
            let za = z0 + f32(rr) * cell;
            let zb = za + cell;
            let bi = rr * stride + cc;
            let h00 = heights[bi];
            let h10 = heights[bi + 1u];
            let h01 = heights[bi + stride];
            let h11 = heights[bi + stride + 1u];
            let p00 = vec3<f32>(xa, yb + h00, za);
            let p10 = vec3<f32>(xb, yb + h10, za);
            let p01 = vec3<f32>(xa, yb + h01, zb);
            let p11 = vec3<f32>(xb, yb + h11, zb);
            var t = hitTri(o, d, p00, p01, p10);
            if (t > 0.0 && t < best) {
                best = t;
            }
            t = hitTri(o, d, p10, p01, p11);
            if (t > 0.0 && t < best) {
                best = t;
            }
            cc = cc + 1u;
        }
        rr = rr + 1u;
    }

    if (best < 1e20) {
        out[base + 0u] = 1u;
        out[base + 1u] = bitcast<u32>(best);
    } else {
        out[base + 0u] = 0u;
        out[base + 1u] = bitcast<u32>(-1.0);
    }
}
