// modal_mesh_twin.wgsl — B1: the WGSL side of the mesh draw-path twin.
//
// The same law as `modal_mesh.zig` (the DRAWQ_TMESH branch of render()):
// transform the octahedron's vertices with the row's Euler basis, solve each
// triangle with the two-sided front-face Möller-Trumbore of `hitTri`, keep the
// nearest t, sum the winning triangle's transformed normals, normalise, shade.
//
// Every operation is mul/add/div/sqrt in the same order as the Zig path, so
// the outputs must match bit for bit. sin/cos stay on the host: the row hands
// in the six basis numbers (`rotFromAngles`).
//
// Bindings: 0 cases, 1 out, 2 verts, 3 nrms, 4 idx, 5 row, 6 params.

struct Params {
    n: u32,
    tris: u32,
    colour: u32,
    pad: u32,
};

@group(0) @binding(0) var<storage, read> cases: array<vec4<f32>>;
@group(0) @binding(1) var<storage, read_write> out: array<u32>;
@group(0) @binding(2) var<storage, read> verts: array<vec4<f32>>;
@group(0) @binding(3) var<storage, read> nrms: array<vec4<f32>>;
@group(0) @binding(4) var<storage, read> idx: array<u32>;
@group(0) @binding(5) var<storage, read> row: array<vec4<f32>>;
@group(0) @binding(6) var<uniform> params: Params;

fn xform(p: vec3<f32>, t: vec3<f32>, rot: vec4<f32>) -> vec3<f32> {
    // rot = (c0, s0, c1, s1); the third pair rides in row[2].xy
    var x = p.x;
    var y = p.y;
    var z = p.z;
    let y1 = y * rot.x - z * rot.y;
    let z1 = y * rot.y + z * rot.x;
    y = y1;
    z = z1;
    let x2 = x * rot.z + z * rot.w;
    let z2 = -x * rot.w + z * rot.z;
    x = x2;
    z = z2;
    let x3 = x * row[2].x - y * row[2].y;
    let y3 = x * row[2].y + y * row[2].x;
    return vec3<f32>(x3 + t.x, y3 + t.y, z + t.z);
}

fn sub3(a: vec3<f32>, b: vec3<f32>) -> vec3<f32> {
    return a - b;
}
fn cross3(a: vec3<f32>, b: vec3<f32>) -> vec3<f32> {
    return vec3<f32>(a.y * b.z - a.z * b.y, a.z * b.x - a.x * b.z, a.x * b.y - a.y * b.x);
}
fn dot3(a: vec3<f32>, b: vec3<f32>) -> f32 {
    return a.x * b.x + a.y * b.y + a.z * b.z;
}
fn norm3(a: vec3<f32>) -> vec3<f32> {
    let l = sqrt(dot3(a, a));
    if (l > 0.0) {
        return vec3<f32>(a.x / l, a.y / l, a.z / l);
    }
    return vec3<f32>(0.0, 0.0, 1.0);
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

fn shadeMesh(n: vec3<f32>) -> f32 {
    let l = norm3(vec3<f32>(0.35, 0.55, 0.75));
    return 0.35 + 0.65 * max(0.0, abs(dot3(norm3(n), l)));
}

@compute @workgroup_size(64)
fn mm_main(@builtin(global_invocation_id) gid: vec3<u32>) {
    let i = gid.x;
    if (i >= params.n) {
        return;
    }
    let o = cases[i * 2u].xyz;
    let d = cases[i * 2u + 1u].xyz;
    let t = row[0].xyz;
    let rot = row[1];

    var best_t: f32 = 1e30;
    var hit: u32 = 0u;
    var acc = vec3<f32>(0.0, 0.0, 0.0);
    var k: u32 = 0u;
    loop {
        if (k >= params.tris) {
            break;
        }
        let ia = idx[k * 3u];
        let ib = idx[k * 3u + 1u];
        let ic = idx[k * 3u + 2u];
        let a = xform(verts[ia].xyz, t, rot);
        let b = xform(verts[ib].xyz, t, rot);
        let cc = xform(verts[ic].xyz, t, rot);
        let tt = hitTri(o, d, a, b, cc);
        if (tt > 0.0 && tt < best_t) {
            best_t = tt;
            hit = 1u;
            let na = xform(nrms[ia].xyz, vec3<f32>(0.0, 0.0, 0.0), rot);
            let nb = xform(nrms[ib].xyz, vec3<f32>(0.0, 0.0, 0.0), rot);
            let nc = xform(nrms[ic].xyz, vec3<f32>(0.0, 0.0, 0.0), rot);
            acc = norm3(vec3<f32>(na.x + nb.x + nc.x, na.y + nb.y + nc.y, na.z + nb.z + nc.z));
        }
        k = k + 1u;
    }

    let base = i * 7u;
    if (hit == 0u) {
        out[base + 0u] = 0u;
        out[base + 1u] = bitcast<u32>(-1.0);
        out[base + 2u] = 0u;
        out[base + 3u] = 0u;
        out[base + 4u] = 0u;
        out[base + 5u] = 0u;
        out[base + 6u] = params.colour;
        return;
    }
    out[base + 0u] = 1u;
    out[base + 1u] = bitcast<u32>(best_t);
    out[base + 2u] = bitcast<u32>(acc.x);
    out[base + 3u] = bitcast<u32>(acc.y);
    out[base + 4u] = bitcast<u32>(acc.z);
    out[base + 5u] = bitcast<u32>(shadeMesh(acc));
    out[base + 6u] = params.colour;
}
