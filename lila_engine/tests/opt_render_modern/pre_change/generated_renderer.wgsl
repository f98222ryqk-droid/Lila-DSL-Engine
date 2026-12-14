// ============================================================================
// generated_renderer.wgsl — opt::render v88 synthesis
// ============================================================================
// cart     : demo/render_modern_base.lila
// manifest : #scene  hash 7c050f1e27f50c0c
// kinds    : sphere+box+capsule+glow (the declared classes — a foreign kind byte never
//            reaches the GPU; build rejects it loudly)
// style    : #toon cel 2-band (0.3515625 — squared + sign guard), baked sun, linear lum
//
// THE CONSUMER CONTRACT (the ABI-8 feed, mirrored): one compute invocation
// per pixel; walk the tile's CSR list (already near-to-far); reject, then
// solve the declared classes' closed forms; the fused style kernel runs on
// the winner; the additive glow composites last. Bindings:
//   0 uniform  Cam            w, h, ut, vt, camx, camy, camz, _pad
//   1 storage  array<vec4f>   hot rows (cx, cy, cz, rb) — 16 B/prim
//   2 storage  array<vec4f>   cold rows as 3x vec4: (qx,qy,qz,qw),
//                             (k0,k1,k2,k3), (z0,z1,kind|flags|token,rgba)
//                             — 48 B/prim
//   3 storage  array<f32>     prep rows, 19 f32/prim (76 B, f32-strided)
//   4 storage  array<u32>    bins counts WIDENED from u16 (the WGSL
//                             storage classes have no u16; the host copies
//                             the frame's CSR counts into a u32 staging
//                             buffer — ntx*nty entries, one small memcpy)
//   5 storage  array<u32>    bins offsets (ntx*nty + 1)
//   6 storage  array<u32>    bins flat WIDENED from u16 (marks entries,
//                             the same one-frame staging pattern)
//   7 storage  array<Hit>    out (read_write), row-major w*h
//
// GENERATED FILE — regenerate with: lilac render demo/render_modern_base.lila -o <dir>
// ============================================================================

struct Cam {
    w: u32,
    h: u32,
    ut: f32,
    vt: f32,
    camx: f32,
    camy: f32,
    camz: f32,
    _pad: u32,
}
@group(0) @binding(0) var<uniform> cam: Cam;

@group(0) @binding(1) var<storage, read> hot: array<vec4<f32>>;
@group(0) @binding(2) var<storage, read> cold: array<vec4<f32>>;
@group(0) @binding(3) var<storage, read> prep: array<f32>;
@group(0) @binding(4) var<storage, read> bins_counts: array<u32>;
@group(0) @binding(5) var<storage, read> bins_offsets: array<u32>;
@group(0) @binding(6) var<storage, read> bins_flat: array<u32>;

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
@group(0) @binding(7) var<storage, read_write> out_hits: array<Hit>;

const TILE = 32u;
const S_NEAR = 0.5;
const S_FAR = 50.0;
const ZQ_EPS = 2.5e-4;
const NO_HIT = 0xFFFFFFFFu;
const MISS = -3.0e38; // the Zig tree's -inf miss marker, as a finite const
const INF = 3.0e38;
const SKIP_R = 1.001;
const SKIP_A = 1.0e-4;

// S7: the baked sun (f64-normalized at synthesis, one f32 round)
const SUN_X: f32 = 0.4082483;
const SUN_Y: f32 = 0.8164966;
const SUN_Z: f32 = 0.4082483;
// S6: the squared threshold + the sign guard
const TAU: f32 = 0.3515625;
const TAU_SQ: f32 = TAU * TAU;

// ---- the stable quadratic (the Kahan pairing; signbit-exact copysign) ----
struct Quad { has: bool, t0: f32, t1: f32 }

fn solve_quad(A: f32, h: f32, C: f32) -> Quad {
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

fn load_prep(id: u32) -> vec4<f32> {
    // prep row 19 f32: ocx ocy ocz oc2 | rb2 t_base ident _ | lx ly lz ...
    let b = id * 19u;
    return vec4(prep[b + 0u], prep[b + 1u], prep[b + 2u], prep[b + 3u]);
}

fn load_prep2(id: u32) -> vec4<f32> {
    let b = id * 19u;
    return vec4(prep[b + 4u], prep[b + 5u], prep[b + 7u], prep[b + 8u]);
    // (rb2, t_base, lx, ly) — the +6 slot is ident/pad
}

// ---- the sphere archetype (S1: k = k0 = k1 = k2; S2/L4: identity rows) ----

fn trace_sphere(k: f32, lx: f32, ly: f32, lz: f32, dx: f32, dy: f32, dz: f32) -> f32 {
    let A = k * dx * dx + k * dy * dy + k * dz * dz;
    let h = k * lx * dx + k * ly * dy + k * lz * dz;
    let C = k * lx * lx + k * ly * ly + k * lz * lz - 1.0;
    // the inside-interval law (A >= 0 for k > 0 — the two-nappe arm is dead;
    // the A == 0 half-line law kept verbatim)
    var lo = 0.0;
    var hi = 0.0;
    var ok = true;
    let rq = solve_quad(A, h, C);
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

    var best_t = INF;
    var best_id = NO_HIT;
    var gr = 0.0;
    var gg = 0.0;
    var gb = 0.0;
    var ga = 0.0;

    for (var li = lo; li < hi; li = li + 1u) {
        let id = bins_flat[li];
        let p0 = load_prep(id);
        let oc = p0.xyz;
        let p1 = load_prep2(id);
        let t_base = p1.y;
        // v71 front-to-back skip (provably conservative)
        if (t_base * rcp_d > best_t * SKIP_R + SKIP_A) { continue; }
        // world-frame reject (exact vs the packed bound)
        let tca = dot(oc, d);
        let dmin2 = p0.w - tca * tca * inv_d2;
        if (dmin2 > p1.x) { continue; }
        let c1 = cold[id * 3u + 1u];
        let c2 = cold[id * 3u + 2u];
        let packed = bitcast<u32>(c2.z);
        let kind = packed & 0xFFu;
        let rgba = bitcast<u32>(c2.w);
        if (kind == 7u) {
            // the emission field: additive, sort-free, id order
            let gt = glow_term(oc, d, inv_d2, tca, dmin2, c1.y, rgba);
            gr = gr + gt.a * gt.r;
            gg = gg + gt.a * gt.g;
            gb = gb + gt.a * gt.b;
            ga = ga + gt.a * gt.al;
            continue;
        }
        // the sphere archetype: prep rows are identity (S2/L4) — the
        // local ray IS the world ray; k = k0 = k1 = k2 (S1)
        let k = c1.x;
        let l = vec3(p1.z, p1.w, prep[id * 19u + 10u]);
        let t = trace_sphere(k, l.x, l.y, l.z, u, v, 1.0);
        if (t > MISS * 0.5 && t < best_t) {
            best_t = t;
            best_id = id;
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
        let c1 = cold[best_id * 3u + 1u];
        let p1 = load_prep2(best_id);
        let l = vec3(p1.z, p1.w, prep[best_id * 19u + 10u]);
        let t = trace_sphere(c1.x, l.x, l.y, l.z, u, v, 1.0);
        let n = sphere_normal(c1.x, l.x, l.y, l.z, u, v, 1.0, t);
        hit.t = best_t;
        hit.id = best_id;
        hit.zq = u32(floor(best_t / ZQ_EPS));
        hit.nx = n.x;
        hit.ny = n.y;
        hit.nz = n.z;
        // the fused style kernel (the STYLE plane — S6-S14; the Zig
        // kernel's mirror: style -> glow -> the v86 material terms -> fog
        // (the winner's depth) -> the output quantize -> the custom
        // vignette; the emission leg rides above the fog)
        let nl = n.x * SUN_X + n.y * SUN_Y + n.z * SUN_Z;
        let lit = (nl > 0.0) && (nl * nl >= TAU_SQ);
        let lum = select(0.0, nl, lit);
        let rgba = bitcast<u32>(cold[best_id * 3u + 2u].w);
        let pr = f32((rgba >> 24u) & 0xFFu) * (1.0 / 255.0);
        let pg = f32((rgba >> 16u) & 0xFFu) * (1.0 / 255.0);
        let pb = f32((rgba >> 8u) & 0xFFu) * (1.0 / 255.0);
        let pa = f32(rgba & 0xFFu) * (1.0 / 255.0);
        hit.gr = lum * pr + gr;
        hit.gg = lum * pg + gg;
        hit.gb = lum * pb + gb;
        hit.ga = pa + ga;
    } else {
        // no winner: the additive glow IS the color; the OUTPUT nodes
        // (quantize + the custom vignette) still apply — alpha never
        hit.gr = gr;
        hit.gg = gg;
        hit.gb = gb;
        hit.ga = ga;
    }
    out_hits[py * w + px] = hit;
}
