// ============================================================================
// generated_renderer.wgsl — opt::render v89 synthesis
// ============================================================================
// cart     : demo/render_prims.lila
// manifest : #scene  hash 0eda2151407558ae
// kinds    : sphere+capsule+box+glow (the declared classes — a foreign kind byte never
//            reaches the GPU; build rejects it loudly)
// style    : none (gr..ga = the additive glow accumulation)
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
// GENERATED FILE — regenerate with: lilac render demo/render_prims.lila -o <dir>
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
        hit.gr = gr;
        hit.gg = gg;
        hit.gb = gb;
        hit.ga = ga;
    } else {
        hit.gr = gr;
        hit.gg = gg;
        hit.gb = gb;
        hit.ga = ga;
    }
    out_hits[py * w + px] = hit;
}

// ============================================================================
// MODERN MOSAIC KERNEL — the WGSL twin of mqKernel8 (opt::render slice 1)
// ============================================================================
// The same 64 B drawq rows, the same eight lanes, the same six words per
// lane as the Zig kernel. One case per invocation:
//   cases: 64 u32 — row f32 words 0..4, rgba 4, token|kind<<24 at 5,
//          quat 6..10, p0..p2 at 10..13, camera 16..19,
//          eight dirs f32 at 20..44 (dx, dy, dz per lane),
//          eight lane pixels f32 at 44..52 (px) and 52..60 (py) — v95,
//          the TEXT arm's input
//   outs : 48 u32 — per lane: t bits | id | n bits x3 | colour word
//   sphere -> translate (kind 0)
//   glow -> translate (kind 1)
//   capsule -> yaw (kind 4)
//   box -> rotor3d (kind 2)
const MQ_LANES: u32 = 8u;
const MQ_NEAR: f32 = 0.5;
const MQ_FAR: f32 = 50.0;
const MQ_MESH_STEP: f32 = 0.25;
const MQ_TEXT_T: f32 = 0.25;

@group(0) @binding(0) var<storage, read> cases: array<u32>;
@group(0) @binding(1) var<storage, read_write> outs: array<u32>;
@group(0) @binding(2) var<uniform> params: vec4<u32>;
// Q19: the shared sun shadow — 4096 depth words (f32 bitcast) over a 64x64
// grid, then the 16 frustum words the Zig twin's setShadow reads
@group(0) @binding(3) var<storage, read> shmap: array<u32>;

struct MqQuad {
    has: bool,
    t0: f32,
    t1: f32,
}

/// 1/sqrt(x): one bit estimate + two Newton steps. The steps are written as
/// mul/add, NOT a fused op: WGSL has no bit-stable fma, and byte parity with
/// the Zig twin is the stronger law.
fn mqFastRsqrtFma(x: f32) -> f32 {
    var i: u32 = bitcast<u32>(x);
    i = 0x5f3759dfu - (i >> 1u);
    var y: f32 = bitcast<f32>(i);
    y = y * (1.5 + (-0.5) * x * y * y);
    y = y * (1.5 + (-0.5) * x * y * y);
    return y;
}

/// The stable quadratic, exactly the Zig solveQuadVec's scalar law.
fn mqSolveQuad(a: f32, h: f32, c: f32) -> MqQuad {
    let zero = 0.0;
    let lin = -c / (2.0 * h);
    let lin_g = select(lin, zero, h == zero);
    let disc = h * h - a * c;
    let has_disc = disc >= zero;
    let s = sqrt(select(zero, disc, has_disc));
    let sgn = (bitcast<u32>(h) & 0x80000000u) != 0u;
    let q = -(h + select(s, -s, sgn));
    let qz = q == zero;
    let r_a = select(q / a, lin_g, a == zero);
    let t1v = select(r_a, zero, qz);
    let t2v = select(c / q, zero, qz);
    let has = select(has_disc, h != zero, a == zero);
    var out: MqQuad;
    out.has = has;
    out.t0 = min(t1v, t2v);
    out.t1 = max(t1v, t2v);
    return out;
}

/// Row/column tile clamping — the same integer law as mqTileClamp.
fn mqTileClamp(v0: i32, v1: i32, n: u32) -> vec3<u32> {
    if (n == 0u || v1 < v0) { return vec3<u32>(0u, 0u, 0u); }
    let top: i32 = i32(n - 1u);
    if (v0 > top || v1 < 0) { return vec3<u32>(0u, 0u, 0u); }
    let lo = max(v0, 0);
    let hi = min(v1, top);
    if (hi < lo) { return vec3<u32>(0u, 0u, 0u); }
    return vec3<u32>(u32(lo), u32(hi), u32(hi - lo + 1));
}

fn mqTileClampCol(x0: i32, x1: i32, ntx: u32) -> vec3<u32> {
    return mqTileClamp(x0, x1, ntx);
}

fn mqTileClampRow(y0: i32, y1: i32, nty: u32) -> vec3<u32> {
    return mqTileClamp(y0, y1, nty);
}

fn mqOctaDecodeX(sx: i32) -> f32 {
    return clamp(f32(sx) * (1.0 / 32767.0), -1.0, 1.0);
}

/// The octahedral snorm16x2 decode (WGSL has no tuples: fix both components,
/// then read the vec3 back).
fn mqOctaFix(fx0: f32, fy0: f32) -> vec3<f32> {
    var fx = fx0;
    var fy = fy0;
    let z = 1.0 - (abs(fx) + abs(fy));
    if (z < 0.0) {
        let ox = fx;
        let sxf = select(1.0, -1.0, ox < 0.0);
        let syf = select(1.0, -1.0, fy < 0.0);
        fx = (1.0 - abs(fy)) * sxf;
        fy = (1.0 - abs(ox)) * syf;
    }
    let len = sqrt(fx * fx + fy * fy + z * z);
    if (!(len > 0.0)) { return vec3<f32>(0.0, 0.0, 1.0); }
    return vec3<f32>(fx / len, fy / len, z / len);
}

/// The rotation matrix — the prep law's nine expressions (column-major in
/// WGSL; m[col][row] is the Zig array's m[row*3+col]).
fn mqRotorMatrix(qx: f32, qy: f32, qz: f32, qw: f32) -> mat3x3<f32> {
    let xx = qx * qx;
    let yy = qy * qy;
    let zz = qz * qz;
    let xy = qx * qy;
    let xz = qx * qz;
    let yz = qy * qz;
    let wx = qw * qx;
    let wy = qw * qy;
    let wz = qw * qz;
    return mat3x3<f32>(
        vec3<f32>(1.0 - 2.0 * (yy + zz), 2.0 * (xy - wz), 2.0 * (xz + wy)),
        vec3<f32>(2.0 * (xy + wz), 1.0 - 2.0 * (xx + zz), 2.0 * (yz - wx)),
        vec3<f32>(2.0 * (xz - wy), 2.0 * (yz + wx), 1.0 - 2.0 * (xx + yy)),
    );
}

/// The tangent-cone cull (mqFastRsqrtFma drives sin(theta)).
fn mqConeAlive(cx: f32, cy: f32, cz: f32, r: f32, camx: f32, camy: f32, camz: f32, dx: f32, dy: f32, dz: f32) -> bool {
    let lx = cx - camx;
    let ly = cy - camy;
    let lz = cz - camz;
    let d2 = lx * lx + ly * ly + lz * lz;
    if (!(d2 > 0.0)) { return true; }
    let inv_d = mqFastRsqrtFma(d2);
    let inv_r = mqFastRsqrtFma(dx * dx + dy * dy + dz * dz);
    let cos_phi = (dx * lx + dy * ly + dz * lz) * inv_d * inv_r;
    let cos_t = 1.0 - r * inv_d;
    let inside = (r * r) >= d2;
    return (cos_phi >= cos_t) || inside;
}

/// The bounding-sphere entry pick (the meshlet arm).
fn mqSphereT(A: f32, h: f32, C: f32) -> f32 {
    var neg_inf: f32 = -3.0e38;
    let disc = h * h - A * C;
    let ok = (disc >= 0.0) && (A > 0.0);
    let s = sqrt(select(0.0, disc, ok));
    let t0 = (h - s) / A;
    let t1 = (h + s) / A;
    let t = select(t1, t0, t0 > MQ_NEAR);
    let win = ok && (t > MQ_NEAR) && (t <= MQ_FAR);
    return select(neg_inf, t, win);
}

/// SPHERE (translate): no rotation term, k = 1/r^2, then the module's own
/// sphere interval law (the scalar mirror of solidTraceVecSphere).
fn mqSolidSphere(A: f32, h: f32, C: f32) -> f32 {
    var neg_inf: f32 = -3.0e38;
    var pos_inf: f32 = 3.0e38;
    let zero = 0.0;
    let rq = mqSolveQuad(A, h, C);
    let az = A == zero;
    let hpos = h > zero;
    let lin = -C / (2.0 * h);
    let lin_g = select(lin, zero, h == zero);
    let a_lo = select(rq.t0, select(lin_g, neg_inf, hpos), az);
    let a_hi = select(rq.t1, select(pos_inf, lin_g, hpos), az);
    let a_ok = select(rq.has, select(h != zero, C < zero, h == zero), az);
    let A_lo = max(a_lo, neg_inf);
    let A_hi = min(a_hi, pos_inf);
    let A_ok = a_ok && (A_lo <= A_hi);
    let A_behind = A_hi <= MQ_NEAR;
    let A_entry = (!A_behind) && (A_lo > MQ_NEAR) && (A_lo <= MQ_FAR);
    let A_exit = (!A_behind) && (!A_entry) && (A_hi <= MQ_FAR);
    let t_A = select(A_hi, A_lo, A_lo > MQ_NEAR);
    let hit_A = A_ok && (!A_behind) && (A_entry || A_exit);
    return select(neg_inf, t_A, hit_A);
}

fn mqArmSphere(cx: f32, cy: f32, cz: f32, r: f32, camx: f32, camy: f32, camz: f32, dx: f32, dy: f32, dz: f32) -> f32 {
    var neg_inf: f32 = -3.0e38;
    let nx = camx - cx;
    let ny = camy - cy;
    let nz = camz - cz;
    let k = 1.0 / (r * r);
    let A = k * (dx * dx + dy * dy + dz * dz);
    let h = k * (nx * dx + ny * dy + nz * dz);
    let C = k * (nx * nx + ny * ny + nz * nz) - 1.0;
    let t = mqSolidSphere(A, h, C);
    if (!mqConeAlive(cx, cy, cz, r, camx, camy, camz, dx, dy, dz)) { return neg_inf; }
    return t;
}

/// GLOW (translate): the additive falloff, a = clamp(1 - dmin2/R^2)^2.
fn mqArmGlow(cx: f32, cy: f32, cz: f32, r: f32, camx: f32, camy: f32, camz: f32, dx: f32, dy: f32, dz: f32) -> f32 {
    let ocx = cx - camx;
    let ocy = cy - camy;
    let ocz = cz - camz;
    let tca = ocx * dx + ocy * dy + ocz * dz;
    let inv_d2 = 1.0 / (dx * dx + dy * dy + dz * dz);
    let dmin2 = (ocx * ocx + ocy * ocy + ocz * ocz) - tca * tca * inv_d2;
    var a = 1.0 - dmin2 * (1.0 / (r * r));
    a = select(a, 0.0, a < 0.0);
    a = a * a;
    return a;
}

/// CAPSULE (yaw): the 2x2 heading form from qz/qw, then the capsule's
/// convex-union interval — the scalar mirror of capsuleTraceVec.
fn mqArmCapsule(cx: f32, cy: f32, cz: f32, r: f32, qz: f32, qw: f32, z0: f32, z1: f32, camx: f32, camy: f32, camz: f32, dx: f32, dy: f32, dz: f32) -> f32 {
    var neg_inf: f32 = -3.0e38;
    var pos_inf: f32 = 3.0e38;
    let one = 1.0;
    let nx = camx - cx;
    let ny = camy - cy;
    let nz = camz - cz;
    let c = 1.0 - 2.0 * (qz * qz);
    let s = 2.0 * (qz * qw);
    let lx = nx * c + ny * s;
    let ly = -nx * s + ny * c;
    let lz = nz;
    let ldx = dx * c + dy * s;
    let ldy = -dx * s + dy * c;
    let ldz = dz;
    let kv = 1.0 / (r * r);

    // --- the cylinder piece (the solidTraceVec select trees verbatim) ---
    let Ac = kv * (ldx * ldx + ldy * ldy);
    let hc = kv * (lx * ldx + ly * ldy);
    let Cc = kv * (lx * lx + ly * ly) - one;
    let din = ldz == 0.0;
    let rcp = one / ldz;
    let v0 = z0;
    let v1 = z1;
    let ta = select((v0 - lz) * rcp, neg_inf, din);
    let tb = select((v1 - lz) * rcp, pos_inf, din);
    let lo = min(ta, tb);
    let hi = max(ta, tb);
    let oin = (lz >= v0) && (lz <= v1);
    let slo = select(lo, neg_inf, din && oin);
    let shi = select(hi, pos_inf, din && oin);

    let rq = mqSolveQuad(Ac, hc, Cc);
    let az = Ac == 0.0;
    let hpos = hc > 0.0;
    let lin = -Cc / (2.0 * hc);
    let lin_g = select(lin, 0.0, hc == 0.0);
    let a_lo = select(rq.t0, select(neg_inf, lin_g, hpos), az);
    let a_hi = select(rq.t1, select(pos_inf, lin_g, hpos), az);
    let a_ok = select(rq.has, select(hc != 0.0, Cc < 0.0, hc == 0.0), az);
    let c_lo = max(a_lo, slo);
    let c_hi = min(a_hi, shi);
    let c_ok = a_ok && (c_lo <= c_hi);

    // --- the two cap spheres ---
    let d2 = ldx * ldx + ldy * ldy + ldz * ldz;
    let Ad = kv * d2;
    let oz0 = lz - v0;
    let r0 = mqSolveQuad(Ad, kv * (lx * ldx + ly * ldy + oz0 * ldz), kv * (lx * lx + ly * ly + oz0 * oz0) - one);
    let oz1 = lz - v1;
    let r1 = mqSolveQuad(Ad, kv * (lx * ldx + ly * ldy + oz1 * ldz), kv * (lx * lx + ly * ly + oz1 * oz1) - one);

    let t_in = min(select(pos_inf, c_lo, c_ok), min(select(pos_inf, r0.t0, r0.has), select(pos_inf, r1.t0, r1.has)));
    let t_out = max(select(neg_inf, c_hi, c_ok), max(select(neg_inf, r0.t1, r0.has), select(neg_inf, r1.t1, r1.has)));
    let valid = t_in <= t_out;
    let behind = t_out <= MQ_NEAR;
    let entry = (!behind) && (t_in > MQ_NEAR) && (t_in <= MQ_FAR);
    let exit_ = (!behind) && (!entry) && (t_out <= MQ_FAR);
    let t = select(t_out, t_in, t_in > MQ_NEAR);
    var tt = select(neg_inf, t, valid && (!behind) && (entry || exit_));
    let bound = max(abs(v0), abs(v1)) + r;
    if (!mqConeAlive(cx, cy, cz, bound, camx, camy, camz, dx, dy, dz)) { tt = neg_inf; }
    return tt;
}

/// BOX (rotor3d): the nine-entry rotor matrix, then 3 slabs to +-1.
fn mqArmBox(cx: f32, cy: f32, cz: f32, k0: f32, k1: f32, k2: f32, r: f32, qx: f32, qy: f32, qz: f32, qw: f32, camx: f32, camy: f32, camz: f32, dx: f32, dy: f32, dz: f32) -> f32 {
    var neg_inf: f32 = -3.0e38;
    var pos_inf: f32 = 3.0e38;
    let m = mqRotorMatrix(qx, qy, qz, qw);
    let nx = camx - cx;
    let ny = camy - cy;
    let nz = camz - cz;
    let lx = m[0][0] * nx + m[1][0] * ny + m[2][0] * nz;
    let ly = m[0][1] * nx + m[1][1] * ny + m[2][1] * nz;
    let lz = m[0][2] * nx + m[1][2] * ny + m[2][2] * nz;
    let ldx = m[0][0] * dx + m[1][0] * dy + m[2][0] * dz;
    let ldy = m[0][1] * dx + m[1][1] * dy + m[2][1] * dz;
    let ldz = m[0][2] * dx + m[1][2] * dy + m[2][2] * dz;
    let ox = lx * k0;
    let oy = ly * k1;
    let oz = lz * k2;
    let ddx = ldx * k0;
    let ddy = ldy * k1;
    let ddz = ldz * k2;
    var lo = neg_inf;
    var hi = pos_inf;
    var miss = false;
    if (ddx == 0.0) {
        if (ox < -1.0 || ox > 1.0) { miss = true; }
    } else {
        let rcp = 1.0 / ddx;
        let ta = (-1.0 - ox) * rcp;
        let tb = (1.0 - ox) * rcp;
        lo = max(lo, min(ta, tb));
        hi = min(hi, max(ta, tb));
    }
    if (ddy == 0.0) {
        if (oy < -1.0 || oy > 1.0) { miss = true; }
    } else {
        let rcp = 1.0 / ddy;
        let ta = (-1.0 - oy) * rcp;
        let tb = (1.0 - oy) * rcp;
        lo = max(lo, min(ta, tb));
        hi = min(hi, max(ta, tb));
    }
    if (ddz == 0.0) {
        if (oz < -1.0 || oz > 1.0) { miss = true; }
    } else {
        let rcp = 1.0 / ddz;
        let ta = (-1.0 - oz) * rcp;
        let tb = (1.0 - oz) * rcp;
        lo = max(lo, min(ta, tb));
        hi = min(hi, max(ta, tb));
    }
    var t = neg_inf;
    let overlap = (!miss) && (lo <= hi);
    let behind = hi <= MQ_NEAR;
    let entry = (!behind) && (lo > MQ_NEAR) && (lo <= MQ_FAR);
    let exit_ = (!behind) && (!entry) && (hi <= MQ_FAR);
    let tv = select(hi, lo, lo > MQ_NEAR);
    if (overlap && (!behind) && (entry || exit_)) { t = tv; }
    if (!mqConeAlive(cx, cy, cz, r, camx, camy, camz, dx, dy, dz)) { t = neg_inf; }
    let _k = k0 + k1 + k2;
    return t;
}

/// Q19: 4-tap PCF, the same law as the Zig twin's mqShadowVis — same
/// operations in the same order (mul/add, no fma: WGSL has no bit-stable fma).
fn mqShadowVis(p: vec3<f32>) -> f32 {
    // Q21a: the twin spells the width out — one copy, `sb`. The frustum words
    // sit right after the depth map, so every offset below is relative to it.
    let sb = 256u * 256u;
    if (bitcast<f32>(shmap[sb + 3u]) == 0.0) {
        return 1.0;
    }
    let minu = bitcast<f32>(shmap[sb + 0u]);
    let minv = bitcast<f32>(shmap[sb + 1u]);
    let scale = bitcast<f32>(shmap[sb + 2u]);
    let ax = vec3<f32>(bitcast<f32>(shmap[sb + 4u]), bitcast<f32>(shmap[sb + 5u]), bitcast<f32>(shmap[sb + 6u]));
    let uh = vec3<f32>(bitcast<f32>(shmap[sb + 7u]), bitcast<f32>(shmap[sb + 8u]), bitcast<f32>(shmap[sb + 9u]));
    let vh = vec3<f32>(bitcast<f32>(shmap[sb + 10u]), bitcast<f32>(shmap[sb + 11u]), bitcast<f32>(shmap[sb + 12u]));
    let bias = bitcast<f32>(shmap[sb + 13u]);
    let uu = (p.x * uh.x + p.y * uh.y + p.z * uh.z - minu) * scale;
    let vv = (p.x * vh.x + p.y * vh.y + p.z * vh.z - minv) * scale;
    let pd = p.x * ax.x + p.y * ax.y + p.z * ax.z - bias;
    // Q21a: same guard, same order as the Zig twin. `!(a < n)` is true for
    // NaN, so a non-finite point bails to lit instead of converting.
    let sn = f32(256u);
    if (!(uu >= 0.0) || !(uu < sn) || !(vv >= 0.0) || !(vv < sn)) { return 1.0; }
    let x0 = i32(floor(uu - 0.5));
    let y0 = i32(floor(vv - 0.5));
    var lit: u32 = 0u;
    for (var i: i32 = 0; i < 2; i = i + 1) {
        for (var j: i32 = 0; j < 2; j = j + 1) {
            let x = x0 + j;
            let y = y0 + i;
            if (x < 0 || y < 0 || x >= 256 || y >= 256) {
                lit = lit + 1u;
            } else {
                let d = bitcast<f32>(shmap[u32(y) * 256u + u32(x)]);
                if (pd <= d) {
                    lit = lit + 1u;
                }
            }
        }
    }
    return f32(lit) / 4.0;
}

@compute @workgroup_size(1)
fn mq_main(@builtin(global_invocation_id) gid: vec3<u32>) {
    let c = gid.x;
    let n = params.x;
    if (c >= n) { return; }
    let base = c * 64u;
    let cx = bitcast<f32>(cases[base + 0u]);
    let cy = bitcast<f32>(cases[base + 1u]);
    let cz = bitcast<f32>(cases[base + 2u]);
    let r = bitcast<f32>(cases[base + 3u]);
    let rgba = cases[base + 4u];
    let token = cases[base + 5u] & 0xFFFFu;
    let kind = cases[base + 5u] >> 24u;
    let qx = bitcast<f32>(cases[base + 6u]);
    let qy = bitcast<f32>(cases[base + 7u]);
    let qz = bitcast<f32>(cases[base + 8u]);
    let qw = bitcast<f32>(cases[base + 9u]);
    let camx = bitcast<f32>(cases[base + 16u]);
    let camy = bitcast<f32>(cases[base + 17u]);
    let camz = bitcast<f32>(cases[base + 18u]);

    // the row's octahedral normal (p3), decoded once and rotated by the rotor
    let nx0 = mqOctaDecodeX(i32(cases[base + 13u] << 16u) >> 16u);
    let ny0 = mqOctaDecodeX(i32(cases[base + 13u]) >> 16u);
    var n3 = mqOctaFix(nx0, ny0);
    // a MESH row has no rotor (its q fields are the second edge): the face
    // normal is already world space, exactly as the Zig twin's identity test
    if (!(kind == 5u || (qx == 0.0 && qy == 0.0 && qz == 0.0))) {
        let m = mqRotorMatrix(qx, qy, qz, qw);
        n3 = m * n3;
    }

    for (var lane: u32 = 0u; lane < 8u; lane = lane + 1u) {
        let dx = bitcast<f32>(cases[base + 20u + lane * 3u]);
        let dy = bitcast<f32>(cases[base + 21u + lane * 3u]);
        let dz = bitcast<f32>(cases[base + 22u + lane * 3u]);
        var t: f32 = -3.0e38;
        var aux: u32 = 0u;
        if (kind == 0u) { t = mqArmSphere(cx, cy, cz, r, camx, camy, camz, dx, dy, dz); aux = rgba; }
        if (kind == 1u) { t = -3.0e38; let a = mqArmGlow(cx, cy, cz, r, camx, camy, camz, dx, dy, dz); aux = bitcast<u32>(a); }
        if (kind == 4u) { t = mqArmCapsule(cx, cy, cz, r, qz, qw, bitcast<f32>(cases[base + 10u]), bitcast<f32>(cases[base + 11u]), camx, camy, camz, dx, dy, dz); aux = rgba; }
        if (kind == 2u) { t = mqArmBox(cx, cy, cz, bitcast<f32>(cases[base + 10u]), bitcast<f32>(cases[base + 11u]), bitcast<f32>(cases[base + 12u]), r, qx, qy, qz, qw, camx, camy, camz, dx, dy, dz); aux = rgba; }
        // every miss lands on the ONE finite sentinel (the arm's solver may
        // return -inf; the Zig twin normalizes the same way)
        t = select(-3.0e38, t, t > -3.0e38);
        let o = c * 56u + lane * 7u;
        outs[o + 0u] = bitcast<u32>(t);
        outs[o + 1u] = token;
        outs[o + 2u] = bitcast<u32>(n3.x);
        outs[o + 3u] = bitcast<u32>(n3.y);
        outs[o + 4u] = bitcast<u32>(n3.z);
        outs[o + 5u] = aux;
        // Q19: the shadow visibility for this lane's hit (1.0 on a miss)
        var vis: f32 = 1.0;
        if (t != -3.0e38) {
            vis = mqShadowVis(vec3<f32>(bitcast<f32>(cases[base + 16u]) + dx * t, bitcast<f32>(cases[base + 17u]) + dy * t, bitcast<f32>(cases[base + 18u]) + dz * t));
        }
        outs[o + 6u] = bitcast<u32>(vis);
    }
}
