// ============================================================================
// generated_renderer.wgsl — opt::render v88 synthesis (the COMPACT mirror)
// ============================================================================
// cart     : /workspace/chats/c51dbaaff495dc78ba8eba91/lila_engine/demo/render_sphere_plain.lila
// manifest : #scene  hash 11e8648e284e591c
// kinds    : sphere+glow (sphere/glow — the compact per-archetype rows)
// style    : none (gr..ga = the additive glow accumulation)
//
// THE COMPACT CONSUMER CONTRACT (v86 R1): one compute invocation per pixel;
// walk the tile's CSR list; per visit recompute the camera-relative terms
// from the 24 B/20 B static rows (the SAME expressions the CPU prep runs
// — IEEE-deterministic, bit-identical); the fused style kernel runs on the
// winner; the additive glow composites last. Bindings:
//   0 uniform  Cam             w, h, ut, vt, camx, camy, camz, n_spheres
//   1 storage  array<vec4f>    sphere rows (cx, cy, cz, rb) — 16 B/prim
//   2 storage  array<vec2u>    sphere material (k bits, rgba) — 8 B/prim
//   3 storage  array<vec4f>    glow rows (cx, cy, cz, r) — 16 B/prim
//   4 storage  array<u32>      glow rgba — 4 B/prim
//   5 storage  array<u32>      compact->unified id map (mixed only; the
//                              list's slots map back to Hit.id's space)
//   6 storage  array<u32>      bins counts (u16 widened)
//   7 storage  array<u32>      bins offsets
//   8 storage  array<u32>      bins flat (u16 widened)
//   9 storage  array<Hit>      out (read_write), row-major w*h
//
// GPU storage: 24 B/sphere + 20 B/glow vs the generic 140 B/prim (the
// 5.8x bandwidth cut — the rows ARE the whole resident state).
//
// GENERATED FILE — regenerate with: lilac render /workspace/chats/c51dbaaff495dc78ba8eba91/lila_engine/demo/render_sphere_plain.lila -o <dir>
// ============================================================================

struct Cam {
    w: u32,
    h: u32,
    ut: f32,
    vt: f32,
    camx: f32,
    camy: f32,
    camz: f32,
    n_spheres: u32,
}
@group(0) @binding(0) var<uniform> cam: Cam;

@group(0) @binding(1) var<storage, read> sph: array<vec4<f32>>;
@group(0) @binding(2) var<storage, read> sph_mat: array<vec2<u32>>;
@group(0) @binding(3) var<storage, read> glo: array<vec4<f32>>;
@group(0) @binding(4) var<storage, read> glo_rgba: array<u32>;
@group(0) @binding(5) var<storage, read> id_map: array<u32>;
@group(0) @binding(6) var<storage, read> bins_counts: array<u32>;
@group(0) @binding(7) var<storage, read> bins_offsets: array<u32>;
@group(0) @binding(8) var<storage, read> bins_flat: array<u32>;

struct Hit {
    t: f32,
    id: u32,
    zq: u32,
    nx: f32,
    ny: f32,
    nz: f32,
    gr: f32,
    gg: f32,
    gb: f32,
    ga: f32,
}
@group(0) @binding(9) var<storage, read_write> out_hits: array<Hit>;

const TILE = 32u;
const S_NEAR = 0.5;
const S_FAR = 50.0;
const ZQ_EPS = 2.5e-4;
const NO_HIT = 0xFFFFFFFFu;
const MISS = -3.0e38; // the Zig tree's -inf miss marker, as a finite const
const INF = 3.0e38;
const SKIP_R = 1.001;
const SKIP_A = 1.0e-4;
const T_BASE_GLOW = -1.0e30; // the glow's never-skip sentinel

// ---- the stable quadratic (the Kahan pairing; signbit-exact copysign) ----
struct Quad { has: bool, t0: f32, t1: f32 }

fn solveQuad(A: f32, h: f32, C: f32) -> Quad {
    if (A == 0.0) {
        if (h == 0.0) { return Quad(false, 0.0, 0.0); }
        let t = -C / (2.0 * h);
        return Quad(true, t, t);
    }
    let disc = h * h - A * C;
    if (disc < 0.0) { return Quad(false, 0.0, 0.0); }
    let s = sqrt(disc);
    // copysign(s, h) with the SIGN BIT (-0.0 must flip it)
    let cs = select(-s, s, (bitcast<u32>(h) & 0x80000000u) == 0u);
    let q = -(h + cs);
    if (q == 0.0) { return Quad(true, 0.0, 0.0); }
    let ta = q / A;
    let tb = C / q;
    return Quad(true, min(ta, tb), max(ta, tb));
}

// ---- the sphere archetype (S1: k = k0 = k1 = k2; L4: identity rows) ----
fn trace_sphere(k: f32, lx: f32, ly: f32, lz: f32, dx: f32, dy: f32, dz: f32) -> f32 {
    let A = k * dx * dx + k * dy * dy + k * dz * dz;
    let h = k * lx * dx + k * ly * dy + k * lz * dz;
    let C = k * lx * lx + k * ly * ly + k * lz * lz - 1.0;
    var lo = 0.0;
    var hi = 0.0;
    var ok = true;
    let rq = solveQuad(A, h, C);
    if (A == 0.0) {
        if (h == 0.0) {
            ok = C < 0.0;
            lo = -INF;
            hi = INF;
        } else {
            let tr = -C / (2.0 * h);
            if (h > 0.0) { lo = -INF; hi = tr; } else { lo = tr; hi = INF; }
        }
    } else if (!rq.has) {
        ok = false;
    } else {
        lo = rq.t0;
        hi = rq.t1;
    }
    if (!ok || lo > hi) { return MISS; }
    if (hi <= S_NEAR) { return MISS; }
    if (lo > S_NEAR) {
        if (lo > S_FAR) { return MISS; }
        return lo;
    }
    if (hi > S_FAR) { return MISS; }
    return hi;
}

fn sphere_normal(k: f32, lx: f32, ly: f32, lz: f32, dx: f32, dy: f32, dz: f32, t: f32) -> vec3<f32> {
    let hx = lx + t * dx;
    let hy = ly + t * dy;
    let hz = lz + t * dz;
    return normalize(vec3(k * hx, k * hy, k * hz));
}

// ---- the glow kernel (the C1 compact polynomial, lane-wise verbatim) ----
struct GlowTerm { a: f32, r: f32, g: f32, b: f32, al: f32 }

fn glow_term(oc: vec3<f32>, d: vec3<f32>, inv_d2: f32, tca: f32, dmin2: f32, k1: f32, rgba: u32) -> GlowTerm {
    var tt = tca * inv_d2;
    var dd = dmin2;
    if (tt < S_NEAR) {
        tt = S_NEAR;
        let r = oc - tt * d;
        dd = dot(r, r);
    } else if (tt > S_FAR) {
        tt = S_FAR;
        let r = oc - tt * d;
        dd = dot(r, r);
    }
    var a = 1.0 - dd * k1;
    if (a < 0.0) { a = 0.0; }
    a = a * a;
    let cr = f32((rgba >> 24u) & 0xFFu) * (1.0 / 255.0);
    let cg = f32((rgba >> 16u) & 0xFFu) * (1.0 / 255.0);
    let cb = f32((rgba >> 8u) & 0xFFu) * (1.0 / 255.0);
    let ca = f32(rgba & 0xFFu) * (1.0 / 255.0);
    return GlowTerm(a, cr, cg, cb, ca);
}

fn unified(cid: u32) -> u32 {
    // single-kind manifests upload an empty map — the slots ARE ids
    if (arrayLength(&id_map) == 0u) { return cid; }
    return id_map[cid];
}
@compute @workgroup_size(8, 8)
fn main(@builtin(global_invocation_id) gid: vec3<u32>) {
    let w = cam.w;
    let h = cam.h;
    let px = gid.x;
    let py = gid.y;
    if (px >= w || py >= h) { return; }
    let ntx = (w + TILE - 1u) / TILE;
    let du = 2.0 * cam.ut / f32(w);
    let dv = 2.0 * cam.vt / f32(h);
    let u = -cam.ut + du * (f32(px) + 0.5);
    let v = cam.vt - dv * (f32(py) + 0.5);
    let d = vec3(u, v, 1.0);
    let d2 = u * u + v * v + 1.0;
    let inv_d2 = 1.0 / d2;
    let rcp_d = 1.0 / sqrt(d2);
    let tile = (py / TILE) * ntx + (px / TILE);
    let lo = bins_offsets[tile];
    let hi = lo + bins_counts[tile];
    // the camera-relative oc per visit: the SAME expressions the CPU prep
    // runs (cx - camx) — IEEE-deterministic, bit-identical, recomputed
    // (on a GPU ALU is cheap, bandwidth is the whole game)
    let cpos = vec3(cam.camx, cam.camy, cam.camz);

    var best_t = INF;
    var best_id = NO_HIT;
    var gr = 0.0;
    var gg = 0.0;
    var gb = 0.0;
    var ga = 0.0;

    for (var li = lo; li < hi; li = li + 1u) {
        let cid = bins_flat[li];
        let is_glow = cid >= cam.n_spheres;
        if (is_glow) {
            // the emission field: additive, sort-free, id order
            let g4 = glo[cid - cam.n_spheres];
            let oc = g4.xyz - cpos;
            let r = g4.w;
            let tca = dot(oc, d);
            let dmin2 = dot(oc, oc) - tca * tca * inv_d2;
            if (dmin2 > r * r) { continue; }
            let k1 = 1.0 / (r * r); // buildTable's own fold, per visit
            let rgba = glo_rgba[cid - cam.n_spheres];
            let gt = glow_term(oc, d, inv_d2, tca, dmin2, k1, rgba);
            gr = gr + gt.a * gt.r;
            gg = gg + gt.a * gt.g;
            gb = gb + gt.a * gt.b;
            ga = ga + gt.a * gt.al;
            continue;
        }
        // the sphere archetype: identity rows (S2/L4), k = k0 = k1 = k2 (S1)
        let s4 = sph[cid];
        let mat = sph_mat[cid];
        let k = bitcast<f32>(mat.x);
        let oc = s4.xyz - cpos;
        let rb = s4.w;
        // the v71 front-to-back skip, recomputed (the prep's own law)
        let oc2 = dot(oc, oc);
        let t_base = sqrt(oc2) - rb;
        if (t_base * rcp_d > best_t * SKIP_R + SKIP_A) { continue; }
        // world-frame reject
        let tca = dot(oc, d);
        let dmin2 = oc2 - tca * tca * inv_d2;
        if (dmin2 > rb * rb) { continue; }
        // the local ray IS the world ray; l = -oc (prepFrame's law)
        let l = -oc;
        let t = trace_sphere(k, l.x, l.y, l.z, u, v, 1.0);
        if (t > MISS * 0.5 && t < best_t) {
            best_t = t;
            best_id = cid;
        }
    }

    var hit = Hit(-1.0, NO_HIT, 0u, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0);
    // v88 T2 (the wavefront compaction, per-thread form): a sky lane (no
    // winner, zero accumulated glow) writes the default Hit and EXITS
    // before the winner section — the shading path is never entered. The
    // dense @ctz packing is the CPU core's own (renderTileVecCore);
    // WGSL has no ballot intrinsic, so the compaction here is the
    // early-out the thread can express on its own.
    if (best_id == NO_HIT && gr + gg + gb == 0.0) {
        out_hits[py * w + px] = hit;
        return;
    }
    if (best_id != NO_HIT) {
        // the winner: re-trace the same tree (the G7 law), shade, style
        let s4 = sph[best_id];
        let mat = sph_mat[best_id];
        let k = bitcast<f32>(mat.x);
        let rgba = mat.y;
        let oc = s4.xyz - cpos;
        let l = -oc;
        let t = trace_sphere(k, l.x, l.y, l.z, u, v, 1.0);
        let n = sphere_normal(k, l.x, l.y, l.z, u, v, 1.0, t);
        hit.t = best_t;
        hit.id = unified(best_id);
        hit.zq = u32(floor(best_t / ZQ_EPS));
        hit.nx = n.x;
        hit.ny = n.y;
        hit.nz = n.z;
    } else {
        hit.gr = gr;
        hit.gg = gg;
        hit.gb = gb;
        hit.ga = ga;
    }
    out_hits[py * w + px] = hit;
}
