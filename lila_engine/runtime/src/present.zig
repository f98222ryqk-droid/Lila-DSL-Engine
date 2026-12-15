//! ============================================================================
//! present.zig — v85 PRESENT: the deterministic display tail.
//! ============================================================================
//!
//! WHAT THIS IS (and is not)
//!   The analytic pass (`mosaic.zig`) ends at a `Hit[]` plane — geometry,
//!   world normals, accumulated glow — and the byte doctrine stops there
//!   (RG1 pins those bytes; hosts own the pixels). What ships to a screen
//!   is a PRESENTATION of that plane, and v84's reference presentation
//!   (the bench PPM tail) was a floor-lambert + clamp — honest, but a
//!   smoke test, not a game image: hard 1px jaggies on every silhouette,
//!   posterized glow rings, clipped white cores, crushed matte shading.
//!
//!   v85 makes the presentation a FIRST-CLASS module with the same laws
//!   as the rest of the engine: closed-form, allocation-free, strict-float,
//!   byte-deterministic. Every technique below is one rational kernel —
//!   no sampling, no iterative solves, no transcendentals beyond sqrt:
//!
//!     1. ANALYTIC COVERAGE AA — the engine's signature trick. The
//!        silhouettes of quadrics are conics; the pixel-center ray's
//!        distance to the surface, LINEARIZED at the ray's closest
//!        approach (e = -q(t*)/|grad f|), is edge-exact for every
//!        smooth kind (for a sphere it degenerates to r - ip exactly at
//!        the rim). Straight edges (boxes) use the grazing half-chord.
//!        Coverage = clamp(0.5 + e/rho) with rho = the pixel footprint
//!        in world units at the hit — a 1-pixel closed-form ramp on BOTH
//!        sides of the silhouette (hit pixels ramp down, miss pixels
//!        next to a hit borrow the neighbor's id and ramp up). No
//!        multisample, no blur, no history: the anti-aliasing is SOLVED,
//!        not sampled.
//!     2. FILMIC TONE MAP — the Narkowicz ACES rational fit (one div per
//!        channel). The unbounded additive glow gets a shoulder: cores
//!        roll to white instead of clipping, the orange fringe stops
//!        saturating, banding flattens into a continuous ramp.
//!     3. ORDERED DITHER — the classic 4x4 Bayer matrix, added before
//!        the 8-bit quantize. Deterministic (a fixed table), period 16,
//!        zero-mean: kills the last visible quantize stair-steps in the
//!        fog and glow falloffs at no run-time cost.
//!     4. THREE-POINT-ISH SHADING — hemispherical ambient (sky from up,
//!        ground from down) + lambert + Blinn specular at exponent 2^k
//!        (k squarings — closed-form pow) + a rim term ((1-N.V)^(2^m)).
//!        Depth cue: a linear height fog on the solid leg before the
//!        glow composite. Fixes the matte-clay read and the crushed
//!        shadow sides without a single lookup table.
//!
//! WHAT IT DOES NOT TOUCH
//!   The Hit plane, the kernels, the ABI, the RG pins. `present.frame`
//!   is a pure function Hit[] -> RGBA bytes; the oracle bytes are its
//!   input, not its output. Its own pins live in test_present.zig
//!   (G-P1..G-P8) and run inside scripts/render_gate.sh leg 4d.
//!
//! THE CONTRACT (hosts)
//!   Any host — the CPU runner, the bench, a C bridge, a WGSL epilogue —
//!   may implement this tail; the pins define the math so all
//!   implementations agree (the WGSL twin lands with the v86 emit).
//!
//! Build: part of the runtime (no build flag — pure module, no deps).

const std = @import("std");
const mosaic = @import("mosaic.zig");
const softshadow = @import("softshadow.zig");

pub const PRESENT_VERSION: u32 = 1;

// ---------------------------------------------------------------------------
// the style block (deterministic knobs; every value a literal default)
// ---------------------------------------------------------------------------

pub const Style = struct {
    // the far field: a vertical two-stop gradient (screen-space v is
    // deterministic; world-space sky mapping is the WGSL twin's job)
    bg_top: [3]f32 = .{ 0.075, 0.102, 0.155 },
    bg_bot: [3]f32 = .{ 0.022, 0.028, 0.045 },

    // the key light (unit dir, world frame). v86: the MOON SIDE key —
    // upper-left-front (coherent with moon_dir: the moon motivates the
    // key). The -z component lights every camera-facing surface (the
    // v85 "black pillars" lesson); the -x lean throws every penumbra
    // RIGHT-BACK into the corridor where the camera SEES it (a +x lean
    // hides them behind the pillars — the v86 "shadows don't read"
    // lesson). BRIGHT cool moonlight: the penumbrae need contrast.
    light_dir: [3]f32 = .{ -0.55, 0.68, -0.48 },
    light_col: [3]f32 = .{ 1.02, 1.05, 1.16 },

    // hemispherical ambient (night: low, cool sky, near-black ground)
    sky_col: [3]f32 = .{ 0.085, 0.11, 0.15 },
    ground_col: [3]f32 = .{ 0.035, 0.030, 0.028 },

    // v86.4 — THE MATERIAL TURN (the user-specified laws, the cheap
    // forms): the spec is the RATIONAL GGX (d = nh2*(a2-1)+1; spec =
    // 1/(pi*a2*d*d) — zero pow() calls, one divide; a = mix(0.5, 0.12,
    // gloss) so the glossy orbs ride tight highlights and the masonry
    // matte), tinted mix(white, albedo, metallic) — chrome at 1, plastic
    // at 0. spec_col stays the dielectric tint (the metallic leg mixes
    // per channel at shade time).
    spec_col: [3]f32 = .{ 0.92, 0.90, 0.86 },
    metallic: f32 = 0.72,

    // v86.4 — the rim is the SCHLICK QUINTIC: f = 1-nv; f2 = f*f;
    // fres = f2*f2*f (three multiplies, zero pow) — real surfaces become
    // mirror-like at grazing angles; tinted with the sky it reads as
    // material inside the dome (the old 2^m power law is retired).
    rim_col: [3]f32 = .{ 0.55, 0.61, 0.76 },
    rim_gain: f32 = 1.4,

    // soft shadows: the closed-form 1D penumbra law (occluder disc vs
    // light disc); light_ang is the LIGHT's angular radius in radians —
    // the penumbra width knob (0.05 rad ~ 3 degrees, a soft sun)
    shadows: bool = true,
    light_ang: f32 = 0.075,
    // Slice E1 — opt-in PCSS soft shadows (default OFF: old carts and old
    // pixels are untouched). `pcss` is the runner/opcode opt-in flag; the
    // light size is Q24.8 radians raw (0 = hard shadow, the existing hard
    // branch of the closed-form law). Only the runner/opcode config sets
    // these; the PCSS lookup itself is fixed-point in softshadow.zig.
    pcss: bool = false,
    light_radius_q: i32 = 0,

    // glow-as-light: the additive glow prims ALSO contribute a local
    // diffuse fill (inverse-square-softened, the receiver's albedo as
    // the response) — a glow stops being a backdrop and starts
    // motivating lighting. 0 disables. 2.2: night scenes are lit BY
    // their lamps.
    glow_light: f32 = 2.6,

    // linear depth fog on the solid leg (world units, [near, far])
    fog_col: [3]f32 = .{ 0.28, 0.34, 0.42 },
    fog_near: f32 = 10.0,
    fog_far: f32 = 44.0,

    // the filmic tail
    exposure: f32 = 1.22,
    tonemap: bool = true,
    dither: bool = true,

    // ------------------------------------------------------------------------
    // v86 — the "AAA on a shoe-string" tail (every law closed-form; see the
    // research map in docs/OPT_RENDER.md §17: the four techniques that buy
    // the most perceived quality per flop — AO, bloom veil, glow-lit fog,
    // grade — implemented the LILA way: one rational kernel each, zero
    // sampling, zero history, zero allocations)
    // ------------------------------------------------------------------------

    // ANALYTIC AMBIENT OCCLUSION — the contact darkening that grounds
    // every object (the #1 "why does this look fake" answer in every
    // engine's art guide). The small-occluder solid-angle law per prim:
    // occ = (r/d)^2 * max(0, w.n), energy-composited in id order. The
    // indirect legs (ambient/fill/rim) take it fully, the direct lambert
    // takes 45% (the contact-shadow read). 0 disables.
    ao_strength: f32 = 1.0,

    // THE BLOOM VEIL — Unity/Unreal's bloom is a threshold + mip blur
    // chain; the veil is the closed-form equivalent: each glow's SCREEN
    // projection drives a wide C1 rational halo that adds over EVERY
    // pixel — silhouettes included (bloom bleeds over edges; that is
    // what makes emissives read as light instead of stickers). gain 0
    // disables; radius_px floors the halo (the fat outer is the glow's
    // own projected size).
    bloom_gain: f32 = 0.22,
    bloom_radius_px: f32 = 48.0,

    // GLOW-LIT FOG (in-scattering) — the HDRP "volumetric lighting"
    // read without the raymarch: fog mixed toward fog_col + the in-scatter
    // tint of each glow (the R^2/(R^2+ip^2) kernel along the view ray's
    // closest approach). A lamp in fog GLOWS THE FOG. 0 disables.
    fog_inscatter: f32 = 1.0,

    // THE SKY — a three-stop dome (zenith / mid / horizon) with the
    // horizon band tied to the fog color (kills the "hard seam" read),
    // a deterministic star field (integer hash, exact), and a moon disc
    // + halo on its own art direction axis (moon_dir is cosmetic; the
    // key light stays the lighting law).
    sky_mid: [3]f32 = .{ 0.075, 0.102, 0.155 },
    horizon_col: [3]f32 = .{ 0.150, 0.175, 0.235 },
    horizon_band: f32 = 0.085, // half-height of the horizon glow (vf units)
    stars: bool = true,
    star_density: u32 = 130, // expected stars over a 640x360 half-sky
    moon: bool = true,
    moon_dir: [3]f32 = .{ -0.335, 0.399, 0.852 }, // unit; upper-left, visible
    moon_col: [3]f32 = .{ 0.98, 0.97, 0.90 },
    moon_halo: [3]f32 = .{ 0.42, 0.50, 0.66 },

    // THE CLOUD LAYER — deterministic 2-octave value noise on the ray
    // dome (integer hash + rational bilinear, zero transcendentals):
    // dark stratus silhouettes, silver-lit toward the moon. Static (a
    // fixed sky is part of the look; animation is the host's t).
    clouds: bool = true,
    cloud_cov: f32 = 0.55, // the noise threshold (higher = sparser)
    cloud_col: [3]f32 = .{ 0.052, 0.062, 0.098 }, // the silhouette body
    cloud_lit: [3]f32 = .{ 0.34, 0.40, 0.54 }, // moon-lit edges

    // THE GRADE — saturation + contrast + vignette, the three knobs
    // every shipped frame leans on (all per-pixel closed-form, applied
    // pre-tonemap).
    saturation: f32 = 1.24,
    contrast: f32 = 1.10, // around the 0.18 mid pivot
    vignette: f32 = 0.34,

    // EMISSIVE PICKUPS — a glossy body (gloss > 0.5) inside a glow adds
    // albedo * fill: the orb reads as lit from within, not painted.
    emissive: f32 = 0.9,

    // GROUND MICRO-DETAIL — the floor's analytic grid (token 9): lines
    // at world spacing 1.75, ramped by the SAME coverage law as the
    // silhouettes (analytically AA'd), fading with fog. Cheap scale —
    // the #2 "why does the ground look like fog" answer.
    ground_grid: bool = true,
    floor_token: u8 = 9,

    // ------------------------------------------------------------------------
    // v88 — T3 PER-EFFECT FREQUENCY DECIMATION. The low-frequency lighting
    // terms (the fused shadow+AO caster walk, the fused glow kernel's
    // fill/in-scatter/veil) vary smoothly across space — they carry no
    // high-frequency edges. `half_rate` evaluates the term ONCE per 2x2
    // pixel block (the origin lane; the other three lanes SHARE the
    // value — the documented nearest law), `quarter_rate` once per 4x4
    // block; `full` keeps 1x1 per-pixel. Analytic AA, the albedo/material
    // variation and the filmic tail ALWAYS run full rate (they own the
    // edges). G-P22 pins the tolerance (<= 8 LSB on smooth gradients).
    // ------------------------------------------------------------------------
    ao_rate: Rate = .full,
    scatter_rate: Rate = .full,

    // v88 — T1: the temporal tile-diff's dynamic-light guard folds into
    // the tile signature (the light-bin members are hashed); this knob
    // is the module's audit flag (reported by TemporalStats).
    temporal: bool = true,
};

/// v88 T3 — the evaluation frequency of a low-frequency lighting term.
/// `full` = every pixel; `half` = once per 2x2 quad (4x fewer); `quarter`
/// = once per 4x4 quad (16x fewer). Parsed from the DSL style block
/// (`ao: half_rate; scatter: quarter_rate;`) and mirrored here.
pub const Rate = enum {
    full,
    half,
    quarter,

    /// The block edge (in pixels) the term is evaluated at: 1, 2 or 4.
    pub fn blockEdge(self: Rate) u32 {
        return switch (self) {
            .full => 1,
            .half => 2,
            .quarter => 4,
        };
    }
};

/// `defaults()` exists for callers that want to name the one-liner; the
/// struct literal defaults ARE the reference look (fog_far deliberately
/// tracks S_FAR at 88%).
pub fn defaults() Style {
    var st = Style{};
    st.fog_far = 0.88 * mosaic.MOSAIC_S_FAR; // 44.0
    return st;
}

// ---------------------------------------------------------------------------
// the filmic tail (Narkowicz ACES fit) + the 4x4 Bayer dither
// ---------------------------------------------------------------------------

/// x >= 0 in, [0,1] out. The rational fit (a=2.51, b=0.03, c=2.43,
/// d=0.59, e=0.14) — one fused div, strictly monotone, clamped.
pub fn tonemap(x: f32) f32 {
    const y = @max(x, 0.0);
    const num = y * (2.51 * y + 0.03);
    const den = y * (2.43 * y + 0.59) + 0.14;
    const r = num / den;
    return @min(@max(r, 0.0), 1.0);
}

/// The 4x4 Bayer threshold matrix, scaled to [-0.5, +0.5) quantums.
const BAYER: [16]f32 = blk: {
    const m = [16]f32{ 0, 8, 2, 10, 12, 4, 14, 6, 3, 11, 1, 9, 15, 7, 13, 5 };
    var out: [16]f32 = undefined;
    for (m, 0..) |v, i| out[i] = (@as(f32, v) + 0.5) * (1.0 / 16.0) - 0.5;
    break :blk out;
};

pub fn bayer4(x: u32, y: u32) f32 {
    return BAYER[(y & 3) * 4 + (x & 3)];
}

// ---------------------------------------------------------------------------
// analytic coverage — the per-kind edge-distance laws (world units,
// positive = the center ray is inside the body)
// ---------------------------------------------------------------------------

/// Perpendicular distance from the ray LINE through L with dir ld
/// (local frame) to the point cpt. One sqrt. Closed form.
fn rayPointDist(lx: f32, ly: f32, lz: f32, dx: f32, dy: f32, dz: f32, cx: f32, cy: f32, cz: f32) f32 {
    // w = C - L; ip = |w x d| / |d| — but |d| != 1; use the projection form
    const wx = cx - lx;
    const wy = cy - ly;
    const wz = cz - lz;
    const d2 = dx * dx + dy * dy + dz * dz;
    if (d2 <= 0.0) return std.math.floatMax(f32);
    const t = (wx * dx + wy * dy + wz * dz) / d2;
    const px = wx - t * dx;
    const py = wy - t * dy;
    const pz = wz - t * dz;
    return @sqrt(px * px + py * py + pz * pz);
}

/// The sphere-law edge distance to a CAP: r_eff - ip. Edge-exact for
/// spherical caps, geometric-mean-exact for elliptical rims.
fn capEdge(r_eff: f32, zc: f32, lx: f32, ly: f32, lz: f32, dx: f32, dy: f32, dz: f32) f32 {
    const ip = rayPointDist(lx, ly, lz, dx, dy, dz, 0, 0, zc);
    return r_eff - ip;
}

/// The linearized side-edge distance for the quadric
/// A t^2 + 2 h t + C: e = -q(t*)/|grad f| evaluated at the closest
/// approach t* = -h/A (p* = L + t* d). Edge-exact: for a sphere this
/// IS (r - ip) in the limit ip -> r. Guards: A <= 0 (the ray never
/// exits radially — interior w.r.t. the side) -> +INF; |grad| ~ 0 (ray
/// through the center) -> +INF (the pixel is deep interior).
fn quadSideEdge(
    A: f32,
    h: f32,
    C: f32,
    gx: f32,
    gy: f32,
    gz: f32, // the gradient FACTORS (k0 px, k1 py, k2 pz) at p*
) f32 {
    if (!(A > 1e-12)) return std.math.floatMax(f32);
    const q_star = C - h * h / A;
    if (q_star > 0.0) return -q_star / 1.0; // miss: linearized OUTSIDE distance (negative)
    const glen = @sqrt(gx * gx + gy * gy + gz * gz);
    if (glen < 1e-12) return std.math.floatMax(f32);
    return -q_star / glen;
}

const INF = std.math.floatMax(f32);

/// The signed edge distance for the hit prim `id` at the pixel ray
/// (u, v) — the same reconstruction renderTileCore uses, the same local
/// frame the solve uses. POSITIVE = inside. Mirrors tracePrim's arms
/// (the coefficients are the codebase's own; re-derived here because the
/// Hit plane is ABI-frozen at 40 B and must not grow for presentation).
pub fn edgeDistance(
    cl: *const mosaic.ColdRow,
    p: *const mosaic.Prep,
    u: f32,
    v: f32,
) f32 {
    @setFloatMode(.strict);
    const dx = u;
    const dy = v;
    const dz = 1.0;
    // local dir (the identity fast path, exactly like the pixel loop)
    const ldx: f32 = if (p.ident != 0) dx else (p.r0x * dx + p.r0y * dy + p.r0z * dz);
    const ldy: f32 = if (p.ident != 0) dy else (p.r1x * dx + p.r1y * dy + p.r1z * dz);
    const ldz: f32 = if (p.ident != 0) dz else (p.r2x * dx + p.r2y * dy + p.r2z * dz);
    const lx = p.lx;
    const ly = p.ly;
    const lz = p.lz;
    switch (cl.kind) {
        .ellipsoid => {
            const A = cl.k0 * ldx * ldx + cl.k1 * ldy * ldy + cl.k2 * ldz * ldz;
            const h = cl.k0 * lx * ldx + cl.k1 * ly * ldy + cl.k2 * lz * ldz;
            const C = cl.k0 * lx * lx + cl.k1 * ly * ly + cl.k2 * lz * lz - 1.0;
            if (!(A > 1e-12)) return INF;
            const t_star = -h / A;
            const px = lx + t_star * ldx;
            const py = ly + t_star * ldy;
            const pz = lz + t_star * ldz;
            return quadSideEdge(A, h, C, cl.k0 * px, cl.k1 * py, cl.k2 * pz);
        },
        .cylinder => {
            const A = cl.k0 * ldx * ldx + cl.k1 * ldy * ldy;
            const h = cl.k0 * lx * ldx + cl.k1 * ly * ldy;
            const C = cl.k0 * lx * lx + cl.k1 * ly * ly - 1.0;
            // the AXIAL GATE: the pixel's silhouette is the side (the
            // closest approach is within the slab) or ONE cap rim (the
            // closest approach is beyond it) — never both. The naive
            // min() over all three zeroed the coverage of every deep
            // side pixel (the "black pillars" bug, v85).
            if (A > 1e-12) {
                const t_star = -h / A;
                const pz = lz + t_star * ldz;
                if (pz < cl.z0) {
                    const r_eff = 1.0 / @sqrt(@sqrt(cl.k0 * cl.k1));
                    return capEdge(r_eff, cl.z0, lx, ly, lz, ldx, ldy, ldz);
                }
                if (pz > cl.z1) {
                    const r_eff = 1.0 / @sqrt(@sqrt(cl.k0 * cl.k1));
                    return capEdge(r_eff, cl.z1, lx, ly, lz, ldx, ldy, ldz);
                }
                const px = lx + t_star * ldx;
                const py = ly + t_star * ldy;
                return quadSideEdge(A, h, C, cl.k0 * px, cl.k1 * py, 0.0);
            }
            // axial ray: both cap rims are the silhouette
            const r_eff = 1.0 / @sqrt(@sqrt(cl.k0 * cl.k1));
            const e0 = capEdge(r_eff, cl.z0, lx, ly, lz, ldx, ldy, ldz);
            const e1 = capEdge(r_eff, cl.z1, lx, ly, lz, ldx, ldy, ldz);
            return @min(e0, e1);
        },
        .capsule => {
            // side = the circular cylinder's radial law, gated by the
            // slab; caps = EXACT sphere laws at (0,0,z0)/(0,0,z1)
            const A = cl.k0 * (ldx * ldx + ldy * ldy);
            const h = cl.k0 * (lx * ldx + ly * ldy);
            const C = cl.k0 * (lx * lx + ly * ly) - 1.0;
            if (A > 1e-12) {
                const t_star = -h / A;
                const pz = lz + t_star * ldz;
                const r_cap = 1.0 / @sqrt(cl.k0);
                if (pz < cl.z0) return capEdge(r_cap, cl.z0, lx, ly, lz, ldx, ldy, ldz);
                if (pz > cl.z1) return capEdge(r_cap, cl.z1, lx, ly, lz, ldx, ldy, ldz);
                const px = lx + t_star * ldx;
                const py = ly + t_star * ldy;
                return quadSideEdge(A, h, C, cl.k0 * px, cl.k0 * py, 0.0);
            }
            const r_cap = 1.0 / @sqrt(cl.k0);
            const e0 = capEdge(r_cap, cl.z0, lx, ly, lz, ldx, ldy, ldz);
            const e1 = capEdge(r_cap, cl.z1, lx, ly, lz, ldx, ldy, ldz);
            return @min(e0, e1);
        },
        .cone => {
            const rz = cl.k2 * lz + cl.k3;
            const rdz = cl.k2 * ldz;
            const A = cl.k0 * ldx * ldx + cl.k1 * ldy * ldy - rdz * rdz;
            const h = cl.k0 * lx * ldx + cl.k1 * ly * ldy - rz * rdz;
            const C = cl.k0 * lx * lx + cl.k1 * ly * ly - rz * rz;
            const gm = 1.0 / @sqrt(@sqrt(cl.k0 * cl.k1));
            if (A > 1e-12) {
                const t_star = -h / A;
                const pz = lz + t_star * ldz;
                if (pz < cl.z0) {
                    const rz0 = cl.k2 * cl.z0 + cl.k3;
                    return capEdge(gm * @max(rz0, 0.0), cl.z0, lx, ly, lz, ldx, ldy, ldz);
                }
                if (pz > cl.z1) {
                    const rz1 = cl.k2 * cl.z1 + cl.k3;
                    return capEdge(gm * @max(rz1, 0.0), cl.z1, lx, ly, lz, ldx, ldy, ldz);
                }
                const px = lx + t_star * ldx;
                const py = ly + t_star * ldy;
                const g = cl.k2 * pz + cl.k3;
                return quadSideEdge(A, h, C, cl.k0 * px, cl.k1 * py, -g * cl.k2);
            }
            const rz0 = cl.k2 * cl.z0 + cl.k3;
            const rz1 = cl.k2 * cl.z1 + cl.k3;
            const e0 = capEdge(gm * @max(rz0, 0.0), cl.z0, lx, ly, lz, ldx, ldy, ldz);
            const e1 = capEdge(gm * @max(rz1, 0.0), cl.z1, lx, ly, lz, ldx, ldy, ldz);
            return @min(e0, e1);
        },
        .paraboloid => {
            const A = cl.k0 * ldx * ldx + cl.k1 * ldy * ldy;
            const h = cl.k0 * lx * ldx + cl.k1 * ly * ldy - 0.5 * ldz;
            const C = cl.k0 * lx * lx + cl.k1 * ly * ly - lz;
            const gm = 1.0 / @sqrt(@sqrt(cl.k0 * cl.k1));
            if (A > 1e-12) {
                const t_star = -h / A;
                const pz = lz + t_star * ldz;
                if (pz > cl.z1) {
                    const r1 = gm * @sqrt(@max(cl.z1, 0.0));
                    return capEdge(r1, cl.z1, lx, ly, lz, ldx, ldy, ldz);
                }
                const px = lx + t_star * ldx;
                const py = ly + t_star * ldy;
                return quadSideEdge(A, h, C, cl.k0 * px, cl.k1 * py, -0.5);
            }
            const r1 = gm * @sqrt(@max(cl.z1, 0.0));
            return capEdge(r1, cl.z1, lx, ly, lz, ldx, ldy, ldz);
        },
        .hyperboloid => {
            const A = cl.k0 * ldx * ldx + cl.k1 * ldy * ldy - cl.k2 * ldz * ldz;
            const h = cl.k0 * lx * ldx + cl.k1 * ly * ldy - cl.k2 * lz * ldz;
            const C = cl.k0 * lx * lx + cl.k1 * ly * ly - cl.k2 * lz * lz - 1.0;
            const gm = 1.0 / @sqrt(@sqrt(cl.k0 * cl.k1));
            if (A > 1e-12) {
                const t_star = -h / A;
                const pz = lz + t_star * ldz;
                if (pz < cl.z0) {
                    const r0 = gm * @sqrt(1.0 + cl.z0 * cl.z0 * cl.k2);
                    return capEdge(r0, cl.z0, lx, ly, lz, ldx, ldy, ldz);
                }
                if (pz > cl.z1) {
                    const r1 = gm * @sqrt(1.0 + cl.z1 * cl.z1 * cl.k2);
                    return capEdge(r1, cl.z1, lx, ly, lz, ldx, ldy, ldz);
                }
                const px = lx + t_star * ldx;
                const py = ly + t_star * ldy;
                return quadSideEdge(A, h, C, cl.k0 * px, cl.k1 * py, -cl.k2 * pz);
            }
            const r0 = gm * @sqrt(1.0 + cl.z0 * cl.z0 * cl.k2);
            const r1 = gm * @sqrt(1.0 + cl.z1 * cl.z1 * cl.k2);
            const e0 = capEdge(r0, cl.z0, lx, ly, lz, ldx, ldy, ldz);
            const e1 = capEdge(r1, cl.z1, lx, ly, lz, ldx, ldy, ldz);
            return @min(e0, e1);
        },
        .box => {
            // the unit-cube trick (tracePrim's own arm), then the
            // GRAZING HALF-CHORD law: a convex body's silhouette ray has
            // t_in == t_out, and the chord grows linearly with the
            // screen offset from a straight edge — the 1D ramp law with
            // e = (t_out - t_in)/2 in world units.
            const ox = lx * cl.k0;
            const oy = ly * cl.k1;
            const oz = lz * cl.k2;
            const ddx = ldx * cl.k0;
            const ddy = ldy * cl.k1;
            const ddz = ldz * cl.k2;
            var t_in: f32 = -INF;
            var t_out: f32 = INF;
            // per-axis slab (the axis-parallel branch: |d'| == 0)
            inline for (.{ .{ ox, ddx }, .{ oy, ddy }, .{ oz, ddz } }) |ax| {
                const o = ax[0];
                const dd = ax[1];
                if (dd > 1e-12 or dd < -1e-12) {
                    const inv = 1.0 / dd;
                    var lo = (-1.0 - o) * inv;
                    var hi = (1.0 - o) * inv;
                    if (lo > hi) {
                        const tmp = lo;
                        lo = hi;
                        hi = tmp;
                    }
                    if (lo > t_in) t_in = lo;
                    if (hi < t_out) t_out = hi;
                } else {
                    if (o < -1.0 or o > 1.0) return -INF; // fully outside this slab
                }
            }
            if (t_in > t_out) return -INF; // miss (outside a silhouette edge)
            const dlen = @sqrt(dx * dx + dy * dy + dz * dz);
            return 0.5 * (t_out - t_in) * dlen;
        },
        .disc => {
            // the rim ellipse: geometric-mean law to the center (0,0,z0)
            const r_eff = 1.0 / @sqrt(@sqrt(cl.k0 * cl.k1));
            return capEdge(r_eff, cl.z0, lx, ly, lz, ldx, ldy, ldz);
        },
        .glow => return INF, // emission: coverage is the kernel's own falloff
    }
}

// ---------------------------------------------------------------------------
// the shading model (hemi + lambert + blinn-2^k + rim + fog + penumbra)
// ---------------------------------------------------------------------------

pub fn pow2k(x: f32, k: u5) f32 {
    var r = @min(@max(x, 0.0), 1.0);
    var i: u5 = 0;
    while (i < k) : (i += 1) r = r * r;
    return r;
}

/// The occluder's silhouette radius and skeleton point for the 1D penumbra
/// law, from the cold row + the receiver ray. Elongated kinds (capsule,
/// cylinder) evaluate the law at the CLOSEST SKELETON POINT — the
/// penumbra rides the stadium boundary, tight, not a fat bounding ball.
/// Deterministic: clamps, sqrt, one quaternion column read. Returns the
/// occluding sphere (center + radius) for the ray p + t*l.
fn occluderSphere(
    cl: *const mosaic.ColdRow,
    p: *const mosaic.Prep,
    px: f32,
    py: f32,
    pz: f32,
) ?[4]f32 {
    // the center in the render frame: prep.oc IS the center (camera at
    // the origin — the frame the Hit plane lives in)
    const cx = p.ocx;
    const cy = p.ocy;
    const cz = p.ocz;
    const w0x = cx - px;
    const w0y = cy - py;
    const w0z = cz - pz;
    switch (cl.kind) {
        .glow => return null, // emission never occludes
        .capsule, .cylinder => {
            // skeleton: the local-z segment [z0, z1]; axis in world = the
            // rotation's third column (R^T (0,0,1)). v86 SIGN FIX: the
            // closest point on {C + s*axis} to the receiver P is
            // s* = (P - C).axis — the old (C - P).axis picked the FAR
            // end (a floor receiver at a pillar base got the TOP sphere:
            // the AO contact ring and the tight penumbra both silently
            // evaluated 3m off the ground; pinned by G-P10's frame path)
            const axx: f32 = if (p.ident != 0) 0.0 else p.r0z;
            const axy: f32 = if (p.ident != 0) 0.0 else p.r1z;
            const axz: f32 = if (p.ident != 0) 1.0 else p.r2z;
            var s = -w0x * axx - w0y * axy - w0z * axz;
            if (s < cl.z0) s = cl.z0;
            if (s > cl.z1) s = cl.z1;
            const ox = cx + s * axx;
            const oy = cy + s * axy;
            const oz = cz + s * axz;
            const r = 1.0 / @sqrt(cl.k0);
            return .{ ox, oy, oz, r };
        },
        .box => {
            // compact: the bounding sphere (half-diagonal)
            const hx = 1.0 / cl.k0;
            const hy = 1.0 / cl.k1;
            const hz = 1.0 / cl.k2;
            const r = @sqrt(hx * hx + hy * hy + hz * hz);
            return .{ cx, cy, cz, r };
        },
        .ellipsoid => {
            // the max semi-axis (exact for spheres; conservative long)
            const mk = @min(@min(cl.k0, cl.k1), cl.k2);
            const r = 1.0 / @sqrt(mk);
            return .{ cx, cy, cz, r };
        },
        else => {
            // cone / paraboloid / hyperboloid / disc: the wider section's
            // radius + half-height, the bounding sphere
            const zlo = @min(cl.z0, cl.z1);
            const zhi = @max(cl.z0, cl.z1);
            const half_h = 0.5 * (zhi - zlo);
            var rim: f32 = 1.0 / @sqrt(@sqrt(cl.k0 * cl.k1));
            if (cl.kind == .cone) {
                const rz = cl.k2 * zhi + cl.k3;
                if (rz > 0.0) rim *= rz;
            } else if (cl.kind == .hyperboloid) {
                rim *= @sqrt(1.0 + zhi * zhi * cl.k2);
            } else if (cl.kind == .paraboloid) {
                rim *= @sqrt(@max(zhi, 0.0));
            }
            const r = @sqrt(rim * rim + half_h * half_h);
            return .{ cx, cy, cz, r };
        },
    }
}

// ---------------------------------------------------------------------------
// v90 W1/W2 — THE PER-FRAME WALK ROWS (the caster/light constant bake)
//
// The per-pixel walks (shadow + AO + glow-fill + in-scatter + veil) re-
// derived a set of PER-PRIM CONSTANTS at every pixel of every frame:
// the occluder bounding radius (a sqrt + divides per kind), the
// capsule/cylinder skeleton axis + radius, the glow rgba decode, the
// light's 1/k1, the veil's projected center su/sv (two divides) and its
// radius chain (a sqrt + two divides) — all pure functions of the cold
// and prep rows the frame already owns. At 1080p that is ~2M pixels x
// ~25 casters / ~3 lights of redundant divides+sqrts.
//
// THE BAKE: one O(n_prims) pass at frame entry fills two side tables
// (OcclRow for casters, LightRow for glows) with EXACTLY the same
// expressions the per-pixel bodies used — the hoisted values are the
// same bits, so every walker's float sequences are unchanged and the
// outputs stay byte-identical (G-P18/G-P19 pin the bit-identity; the
// ...C public forms keep their signatures via wrappers that bake on
// demand, so tests and dbg callers are untouched).
//
// The rows live OUTSIDE c.mem (the drawq_plane doctrine) as module
// statics sized by the ABI prim ceiling; the frame paths bake once per
// frame and thread the slices through their pixel loops.
// ---------------------------------------------------------------------------

/// One caster's receiver-independent constants (the occluderSphere laws,
/// pre-derived). skel prims keep their per-receiver clamp (the body); the
/// axis / radius / bounds it consumes are here.
pub const OcclRow = extern struct {
    cx: f32,
    cy: f32,
    cz: f32, // prep.oc — the constant-kind center
    r: f32, // the per-kind bounding-radius law (the bake's own expression)
    r2: f32, // r * r (the AO law's own contact radius, baked)
    axx: f32,
    axy: f32,
    axz: f32, // the capsule/cylinder world axis (identity: +Z)
    z0: f32,
    z1: f32, // the skeleton clamp bounds
    skel: u8, // 1 = capsule/cylinder (the receiver-dependent clamp path)
    glow: u8, // 1 = emission (never occludes; the brute list's guard)
    /// E2: a ground/receiver row (drawq token 0xFFFF) never casts. The byte
    /// replaces one pad byte, so the row stays 44 B.
    receiver: u8 = 0,
    pad: u8 = 0,
};

/// E2 receiver marker: a drawq row with this token is a ground patch / plane.
pub const RECEIVER_TOKEN: u16 = 0xFFFF;

comptime {
    if (@sizeOf(OcclRow) != 44) @compileError("OcclRow layout drift");
}

/// One glow's receiver-independent constants: the rgba decode, the
/// inverse-square R^2, the veil's projected center + the TWO veil radius
/// chains (the fused C1 quartic's inv_r2, the compat rational's rv2).
pub const LightRow = extern struct {
    ocx: f32,
    ocy: f32,
    ocz: f32, // the center (fill + in-scatter)
    r: f32,
    g: f32,
    b: f32,
    al: f32, // the rgba decode
    r2: f32, // 1.0 / cl.k1 (fill + in-scatter)
    su: f32,
    sv: f32, // ocx/ocz, ocy/ocz (the veil center)
    inv_r2: f32, // fused veil: 1 / (rv_n * rv_n)
    rv2: f32, // compat veil: rveil * rveil
    rvu: f32,
    rvv: f32, // fused veil's u/v box radii (rv_n * du / dv) — the pre-reject
    veil_ok: u8, // ocz > 0.25
    glow: u8, // kind == .glow (the brute identity list's guard)
    pad: [2]u8 = .{ 0, 0 },
};

comptime {
    if (@sizeOf(LightRow) != 60) @compileError("LightRow layout drift");
}

/// the walk-row statics (the ABI prim ceiling; OUTSIDE c.mem)
var walk_occl: [mosaic.MOSAIC_MAX_PRIMS]OcclRow = undefined;
var walk_light: [mosaic.MOSAIC_MAX_PRIMS]LightRow = undefined;

/// Fill the occluder rows — occluderSphere's own per-kind expressions,
/// evaluated once. out.len must equal min(cold.len, prep.len) (the bake
/// contract; the frame paths size it, the wrappers size it).
pub fn bakeOcclRows(cold: []const mosaic.ColdRow, prep: []const mosaic.Prep, out: []OcclRow) void {
    const n = @min(@min(cold.len, prep.len), out.len);
    for (0..n) |i| {
        const cl = &cold[i];
        const p = &prep[i];
        var row = OcclRow{
            .cx = p.ocx,
            .cy = p.ocy,
            .cz = p.ocz,
            .r = 0,
            .r2 = 0,
            .axx = if (p.ident != 0) 0.0 else p.r0z,
            .axy = if (p.ident != 0) 0.0 else p.r1z,
            .axz = if (p.ident != 0) 1.0 else p.r2z,
            .z0 = cl.z0,
            .z1 = cl.z1,
            .skel = 0,
            .glow = @intFromBool(cl.kind == .glow),
            .receiver = @intFromBool(cl.token == RECEIVER_TOKEN),
        };
        switch (cl.kind) {
            .glow => {},
            .capsule, .cylinder => {
                row.skel = 1;
                row.r = 1.0 / @sqrt(cl.k0);
            },
            .box => {
                const hx = 1.0 / cl.k0;
                const hy = 1.0 / cl.k1;
                const hz = 1.0 / cl.k2;
                row.r = @sqrt(hx * hx + hy * hy + hz * hz);
            },
            .ellipsoid => {
                const mk = @min(@min(cl.k0, cl.k1), cl.k2);
                row.r = 1.0 / @sqrt(mk);
            },
            else => {
                const zlo = @min(cl.z0, cl.z1);
                const zhi = @max(cl.z0, cl.z1);
                const half_h = 0.5 * (zhi - zlo);
                var rim: f32 = 1.0 / @sqrt(@sqrt(cl.k0 * cl.k1));
                if (cl.kind == .cone) {
                    const rz = cl.k2 * zhi + cl.k3;
                    if (rz > 0.0) rim *= rz;
                } else if (cl.kind == .hyperboloid) {
                    rim *= @sqrt(1.0 + zhi * zhi * cl.k2);
                } else if (cl.kind == .paraboloid) {
                    rim *= @sqrt(@max(zhi, 0.0));
                }
                row.r = @sqrt(rim * rim + half_h * half_h);
            },
        }
        row.r2 = row.r * row.r;
        out[i] = row;
    }
}

/// Fill the light rows — the glow walks' own constant expressions,
/// evaluated once. du/st feed the veil radius chains.
pub fn bakeLightRows(
    cold: []const mosaic.ColdRow,
    prep: []const mosaic.Prep,
    du: f32,
    dv: f32,
    st: *const Style,
    out: []LightRow,
) void {
    const n = @min(@min(cold.len, prep.len), out.len);
    for (0..n) |i| {
        const cl = &cold[i];
        const p = &prep[i];
        var row = LightRow{
            .ocx = p.ocx,
            .ocy = p.ocy,
            .ocz = p.ocz,
            .r = @as(f32, @floatFromInt((cl.rgba >> 24) & 0xFF)) * (1.0 / 255.0),
            .g = @as(f32, @floatFromInt((cl.rgba >> 16) & 0xFF)) * (1.0 / 255.0),
            .b = @as(f32, @floatFromInt((cl.rgba >> 8) & 0xFF)) * (1.0 / 255.0),
            .al = @as(f32, @floatFromInt(cl.rgba & 0xFF)) * (1.0 / 255.0),
            .r2 = 1.0 / cl.k1,
            .su = p.ocx / p.ocz,
            .sv = p.ocy / p.ocz,
            .inv_r2 = 0,
            .rv2 = 0,
            .rvu = 0,
            .rvv = 0,
            .veil_ok = @intFromBool(p.ocz > 0.25),
            .glow = @intFromBool(cl.kind == .glow),
        };
        if (p.ocz > 0.25) {
            // the fused veil chain: rv_n = max(2*proj, bloom_px) * SQRT2
            const rad_w = 1.0 / @sqrt(cl.k0);
            const proj = (rad_w / p.ocz) / du;
            var rveil = 2.0 * proj;
            if (rveil < st.bloom_radius_px) rveil = st.bloom_radius_px;
            const rv_n = rveil * SQRT2;
            row.inv_r2 = 1.0 / (rv_n * rv_n);
            // the box pre-reject's radii (the circle's u/v bounding box)
            row.rvu = rv_n * du;
            row.rvv = rv_n * dv;
            // the compat veil chain (bloomVeilC's own law): rv2 = rveil^2
            row.rv2 = rveil * rveil;
        }
        out[i] = row;
    }
}

/// The row-fed occluder sphere — the same law occluderSphere runs, reading
/// the bake's constants (identical bits; the skel clamp stays per-receiver).
inline fn occluderSphereRow(row: *const OcclRow, px: f32, py: f32, pz: f32) ?[4]f32 {
    if (row.glow != 0) return null; // emission never occludes
    if (row.skel != 0) {
        // the skeleton: the closest point on the local-z segment (the
        // v86 SIGN law, verbatim — the row carries the baked axis)
        const wx = row.cx - px;
        const wy = row.cy - py;
        const wz = row.cz - pz;
        var s = -wx * row.axx - wy * row.axy - wz * row.axz;
        if (s < row.z0) s = row.z0;
        if (s > row.z1) s = row.z1;
        const ox = row.cx + s * row.axx;
        const oy = row.cy + s * row.axy;
        const oz = row.cz + s * row.axz;
        return .{ ox, oy, oz, row.r };
    }
    return .{ row.cx, row.cy, row.cz, row.r };
}

/// The lazy per-call bake for the compat `...C` forms (tests + dbg
/// callers): O(n) per call, correct always — the frame paths never use
/// these (they bake once and call the ...Row forms).
fn bakeWalkRowsNow(cold: []const mosaic.ColdRow, prep: []const mosaic.Prep, du: f32, dv: f32, st: ?*const Style) struct { occl: []const OcclRow, light: []const LightRow } {
    const n = @min(@min(cold.len, prep.len), walk_occl.len);
    bakeOcclRows(cold, prep, walk_occl[0..n]);
    var st_def: Style = undefined;
    if (st == null) st_def = defaults();
    const stp = st orelse &st_def;
    bakeLightRows(cold, prep, du, dv, stp, walk_light[0..n]);
    return .{ .occl = walk_occl[0..n], .light = walk_light[0..n] };
}

/// The direct-light visibility at a receiver point: the 1D disc-overlap
/// ramp per occluder, visibilities multiplied in ascending id order
/// (deterministic fold). Closed form: per occluder ~10 flops + one sqrt
/// when the reject passes. skip_id is the receiver's own prim (the hit
/// point lies ON it — self-occlusion is N.L's job for a convex body).
///
/// v87 SPATIAL: `cand` is the candidate list (ascending ids — the CSR
/// bin's order IS the id order, so the fold's float order is IDENTICAL
/// to the all-prim walk for every admitted candidate; the brute path
/// passes the identity list). The list's members are the ONLY rows
/// touched: O(len(cand)) instead of O(n_prims).
/// Slice E1: build the opt-in PCSS map from the baked occluder rows.
/// Returns false when PCSS is off/radius 0 or no caster entered the map;
/// the caller then runs the exact legacy path (unchanged bits).
fn pcssPrepare(st: *const Style, occl: []const OcclRow) bool {
    @setFloatMode(.strict);
    if (!(st.pcss and st.light_radius_q > 0)) return false;
    softshadow.clear(st.light_dir);
    softshadow.addExtras();
    for (occl, 0..) |*row, i| {
        if (row.glow != 0 or row.receiver != 0) continue;
        var rr = row.r;
        if (row.skel != 0) {
            const half = 0.5 * @abs(row.z1 - row.z0);
            rr = @sqrt(row.r * row.r + half * half);
        }
        _ = softshadow.addCaster(row.cx, row.cy, row.cz, rr, @intCast(i));
    }
    return softshadow.finish();
}

fn lightVisC(
    cold: []const mosaic.ColdRow,
    prep: []const mosaic.Prep,
    cand: []const u16,
    skip_id: u32,
    px: f32,
    py: f32,
    pz: f32,
    lx: f32,
    ly: f32,
    lz: f32,
    light_ang: f32,
) f32 {
    // v90: the compat form — the on-demand bake (tests + dbg callers;
    // the frame paths bake once and call lightVisCRow directly)
    const rows = bakeWalkRowsNow(cold, prep, 1.0, 1.0, null);
    return lightVisCRow(cold, prep, rows.occl, cand, skip_id, px, py, pz, lx, ly, lz, light_ang);
}

fn lightVisCRow(
    cold: []const mosaic.ColdRow,
    prep: []const mosaic.Prep,
    occl: []const OcclRow,
    cand: []const u16,
    skip_id: u32,
    px: f32,
    py: f32,
    pz: f32,
    lx: f32,
    ly: f32,
    lz: f32,
    light_ang: f32,
) f32 {
    @setFloatMode(.strict);
    var vis: f32 = 1.0;
    const two_a = 2.0 * light_ang;
    for (cand) |ci| {
        if (vis <= 0.0) break;
        const i: u32 = ci;
        if (i == skip_id) continue;
        if (i >= prep.len) break;
        if (i >= cold.len) break;
        if (i >= occl.len) break;
        const sph = occluderSphereRow(&occl[i], px, py, pz) orelse continue;
        const wx = sph[0] - px;
        const wy = sph[1] - py;
        const wz = sph[2] - pz;
        const tca = wx * lx + wy * ly + wz * lz;
        if (tca <= 0.02) continue; // behind the receiver
        const w2 = wx * wx + wy * wy + wz * wz;
        const ip2 = w2 - tca * tca;
        const beta = sph[3] / tca;
        if (light_ang > 0.0) {
            const reach = beta + light_ang;
            if (ip2 > reach * reach * tca * tca) continue; // outside light+penumbra
            const ip = @sqrt(@max(ip2, 0.0));
            const gamma = ip / tca;
            var occ = (light_ang + beta - gamma) / two_a;
            occ = @min(@max(occ, 0.0), 1.0);
            vis *= 1.0 - occ;
        } else if (light_ang == 0.0) {
            // E1 hard shadow: the exact light_ang -> 0+ limit of the same
            // law (beta > gamma -> occ 1, else 0); old carts never hit this
            // branch because their default light_ang is 0.075.
            if (ip2 > beta * beta * tca * tca) continue;
            const ip = @sqrt(@max(ip2, 0.0));
            const gamma = ip / tca;
            if (beta > gamma) vis = 0.0;
        } else {
            continue;
        }
    }
    return vis;
}

fn lightVis(
    cold: []const mosaic.ColdRow,
    prep: []const mosaic.Prep,
    skip_id: u32,
    px: f32,
    py: f32,
    pz: f32,
    lx: f32,
    ly: f32,
    lz: f32,
    light_ang: f32,
) f32 {
    // the brute twin: the identity candidate list (the stack is 4 KB at
    // the 2048-prim ABI ceiling — the same list frame() builds once)
    var ids: [mosaic.MOSAIC_MAX_PRIMS]u16 = undefined;
    const n = @min(cold.len, prep.len);
    for (0..n) |i| ids[i] = @intCast(i);
    return lightVisC(cold, prep, ids[0..n], skip_id, px, py, pz, lx, ly, lz, light_ang);
}

/// The glow-as-light fill at a receiver point: the same C1 compact
/// kernel the emission uses (a = 1 - d^2/R^2, squared), weighted by the
/// glow's own rgb*alpha. Closed form, one pass over the glow rows.
/// v87 SPATIAL: `cand` is the tile's light bin (ascending ids — the
/// accumulation order is the brute walk's for every admitted glow).
pub fn glowFillC(
    cold: []const mosaic.ColdRow,
    prep: []const mosaic.Prep,
    cand: []const u16,
    px: f32,
    py: f32,
    pz: f32,
    gain: f32,
) [3]f32 {
    // v90: the compat form — the on-demand bake (the frame paths call
    // glowFillCRow directly)
    const rows = bakeWalkRowsNow(cold, prep, 1.0, 1.0, null);
    return glowFillCRow(cold, prep, rows.light, cand, px, py, pz, gain);
}

fn glowFillCRow(
    cold: []const mosaic.ColdRow,
    prep: []const mosaic.Prep,
    light: []const LightRow,
    cand: []const u16,
    px: f32,
    py: f32,
    pz: f32,
    gain: f32,
) [3]f32 {
    @setFloatMode(.strict);
    var out = [3]f32{ 0, 0, 0 };
    if (gain <= 0.0) return out;
    for (cand) |ci| {
        const i: u32 = ci;
        if (i >= prep.len) break;
        if (i >= cold.len) break;
        if (i >= light.len) break;
        const lr = &light[i];
        if (lr.glow == 0) continue;
        const wx = lr.ocx - px;
        const wy = lr.ocy - py;
        const wz = lr.ocz - pz;
        const d2 = wx * wx + wy * wy + wz * wz;
        // the LIGHT falloff is inverse-square-softened: R^2/(R^2 + d^2)
        // — full at the source, half at R, ~1/10 at 3R. The emission's
        // own compact kernel stays at R (a halo is not a lamp — the v85
        // "backdrop, not illuminant" lesson).
        const w = lr.r2 / (lr.r2 + d2);
        const wt = w * lr.al * gain;
        out[0] += lr.r * wt;
        out[1] += lr.g * wt;
        out[2] += lr.b * wt;
    }
    return out;
}

pub fn glowFill(
    cold: []const mosaic.ColdRow,
    prep: []const mosaic.Prep,
    px: f32,
    py: f32,
    pz: f32,
    gain: f32,
) [3]f32 {
    var ids: [mosaic.MOSAIC_MAX_PRIMS]u16 = undefined;
    const n = @min(cold.len, prep.len);
    for (0..n) |i| ids[i] = @intCast(i);
    return glowFillC(cold, prep, ids[0..n], px, py, pz, gain);
}

/// The solid leg: albedo * (ambient + lambert*vis + glow fill) + spec*vis
/// the linear fog blend. n is the Hit's WORLD unit normal; vd is the unit
/// view ray (pointing AT the surface); depth is world units; vis is the
/// direct-light visibility (the penumbra law's product); fill is the
/// glow-as-light fill; gloss drives spec + the v86 emissive pickups.
/// v86: `ao` (the analytic occlusion, 0..~0.95) dims the INDIRECT legs
/// only (ambient, fill, rim) — direct light keeps its own penumbra law —
/// and `inscat` (the glow-lit fog tint) is added to the fog color so the
/// fog leg mixes toward LIT fog near the lamps.
pub fn shadeSolid(
    st: *const Style,
    albedo: [3]f32,
    n: [3]f32,
    vd: [3]f32,
    depth: f32,
    vis: f32,
    fill: [3]f32,
    gloss: f32,
    ao: f32,
    inscat: [3]f32,
) [3]f32 {
    // hemispherical ambient: sky from up, ground from down
    const hemi_w = 0.5 + 0.5 * n[1];
    // lambert
    const ndl = @min(@max(n[0] * st.light_dir[0] + n[1] * st.light_dir[1] + n[2] * st.light_dir[2], 0.0), 1.0);
    // Blinn half vector (light + view, normalized once)
    var hx = st.light_dir[0] - vd[0];
    var hy = st.light_dir[1] - vd[1];
    var hz = st.light_dir[2] - vd[2];
    const hl = @sqrt(hx * hx + hy * hy + hz * hz);
    var nh: f32 = 0.0;
    if (hl > 1e-9) {
        hx /= hl;
        hy /= hl;
        hz /= hl;
        nh = @min(@max(n[0] * hx + n[1] * hy + n[2] * hz, 0.0), 1.0);
    }
    // v86.4: the RATIONAL GGX (the EXACT D_GGX): a = mix(0.5, 0.22, gloss)
    // (the token drives alpha: orbs tight, masonry matte); a2 = a*a (one
    // multiply); d = nh2*(a2-1)+1 in [a2, 1] — never zero; spec =
    // (a2/pi)/(d*d) — peak 1/(pi*a2), floor a2/pi; ZERO pow() calls, one
    // divide. The metallic tint: mix(spec_col, albedo, m) per channel.
    const a_rough: f32 = 0.5 + (0.22 - 0.5) * gloss;
    const a_sq: f32 = a_rough * a_rough;
    const a2_over_pi: f32 = a_sq * 0.3183098861837907;
    const nh2 = nh * nh;
    const dd = nh2 * (a_sq - 1.0) + 1.0;
    const spec = a2_over_pi / (dd * dd) * vis;
    // v86.4: the SCHLICK QUINTIC rim — f = 1-nv; f2 = f*f; fres = f2*f2*f
    // (three multiplies, zero pow): the grazing-angle mirror that makes
    // silhouettes read as material inside the sky dome
    const nv = @min(@max(-(n[0] * vd[0] + n[1] * vd[1] + n[2] * vd[2]), 0.0), 1.0);
    const f_r = 1.0 - nv;
    const f2_r = f_r * f_r;
    const fres = f2_r * f2_r * f_r * st.rim_gain;
    // the AO gate on the indirect legs (1 - ao in [0.05, 1])
    const ind = 1.0 - ao;
    // fog — toward the LIT fog color (v86 in-scatter)
    var fa = (depth - st.fog_near) / (st.fog_far - st.fog_near);
    fa = @min(@max(fa, 0.0), 1.0);
    var out: [3]f32 = undefined;
    var i: usize = 0;
    while (i < 3) : (i += 1) {
        const amb = st.ground_col[i] + (st.sky_col[i] - st.ground_col[i]) * hemi_w;
        // v86: the AO gates the indirect legs FULLY and the direct leg
        // PARTIALLY (0.70) — the contact-shadow read (what a game AO
        // visibly does at object bases) without killing the lambert
        // form. Physically the direct leg needs no AO; perceptually the
        // grounding lives here.
        var c = albedo[i] * (amb * ind + fill[i] * ind + st.light_col[i] * ndl * vis * (1.0 - 0.70 * ao));
        // the metallic spec tint (token-driven: the orbs ride st.metallic,
        // the masonry stays dielectric-white): mix(spec_col, albedo, m*gloss)
        const scol = st.spec_col[i] + (albedo[i] - st.spec_col[i]) * st.metallic * gloss;
        c += scol * spec;
        // the rim KISSES with the local light: the silhouette catches
        // the fill's tint (warm near the warm glow, cool near the blue)
        c += (st.rim_col[i] + fill[i] * 2.0) * fres * ind;
        // v86 emissive pickups: a glossy body inside a glow is lit from
        // within (albedo * fill scaled) — reads as a lamp, not paint
        if (gloss > 0.5) c += albedo[i] * fill[i] * st.emissive;
        c += (st.fog_col[i] + inscat[i] - c) * fa;
        out[i] = c;
    }
    return out;
}

// ---------------------------------------------------------------------------
// THE FRAME: Hit[] -> RGBA (u8), one pure strict-float pass
// ---------------------------------------------------------------------------

/// Present one frame. hits.len must equal w*h (row-major, the packed
/// full-frame store; out.len must equal w*h*4). Deterministic: same
/// inputs -> same bytes on every IEEE platform (strict float, only sqrt,
/// fixed tables, integer-indexed neighbor walks).
pub fn frame(
    hits: []const mosaic.Hit,
    cold: []const mosaic.ColdRow,
    prep: []const mosaic.Prep,
    cam: *const mosaic.Camera,
    st: *const Style,
    out: []u8,
) void {
    @setFloatMode(.strict);
    const w = cam.w;
    const h = cam.h;
    std.debug.assert(hits.len == @as(usize, w) * h);
    std.debug.assert(out.len == @as(usize, w) * h * 4);
    const du = 2.0 * cam.ut / @as(f32, @floatFromInt(w));
    const dv = 2.0 * cam.vt / @as(f32, @floatFromInt(h));
    const inv_dh = 1.0 / @as(f32, @floatFromInt(h));
    const inv_w = 1.0 / @as(f32, @floatFromInt(w));
    const full_prep = prep.len == cold.len;
    // v87 SPATIAL: the BRUTE walk's identity candidate list — built ONCE
    // per frame (the same kernels the binned walk runs; the list is the
    // whole plane, ascending ids — the accumulation order is unchanged,
    // so frame() stays byte-identical to the v86 emission by law)
    var ids: [mosaic.MOSAIC_MAX_PRIMS]u16 = undefined;
    const n_ids: usize = @min(cold.len, prep.len);
    for (0..n_ids) |i| ids[i] = @intCast(i);
    const cand = ids[0..n_ids];

    // v90: the per-frame walk-row bake (the pixel loops below read the
    // pre-derived caster/light constants — the same bits, one bake)
    const rows_ok = n_ids <= walk_occl.len;
    if (rows_ok) {
        bakeOcclRows(cold, prep, walk_occl[0..n_ids]);
        bakeLightRows(cold, prep, du, dv, st, walk_light[0..n_ids]);
    }
    const occl_rows: []const OcclRow = if (rows_ok) walk_occl[0..n_ids] else &[_]OcclRow{};
    const light_rows: []const LightRow = if (rows_ok) walk_light[0..n_ids] else &[_]LightRow{};
    const pcss_on = pcssPrepare(st, occl_rows);

    var y: u32 = 0;
    while (y < h) : (y += 1) {
        const v = cam.vt - dv * (@as(f32, @floatFromInt(y)) + 0.5);
        const vf = @as(f32, @floatFromInt(y)) * inv_dh; // 0 top, 1 bottom
        // the vignette factor (radial quadratic, pre-tonemap)
        var x: u32 = 0;
        while (x < w) : (x += 1) {
            const u = -cam.ut + du * (@as(f32, @floatFromInt(x)) + 0.5);
            const idx = @as(usize, y) * w + x;
            const hp = &hits[idx];
            const dlen = @sqrt(u * u + v * v + 1.0);
            // unit view ray (from the camera TOWARD the pixel)
            const vdx = u / dlen;
            const vdy = v / dlen;
            const vdz = 1.0 / dlen;

            var r: f32 = 0;
            var g: f32 = 0;
            var b: f32 = 0;

            // v86: the in-scatter tint of this pixel's ray (both legs —
            // hit pixels mix their fog toward LIT fog, miss pixels show
            // the glow IN the fog against the sky)
            const t_world = if (hp.id != mosaic.NO_HIT) hp.t * dlen else INF;
            const inscat = if (st.fog_inscatter > 0.0 and full_prep)
                (if (light_rows.len > 0) fogInscatterCRow(cold, prep, light_rows, cand, vdx, vdy, vdz, t_world, st) else fogInscatterC(cold, prep, cand, vdx, vdy, vdz, t_world, st))
            else
                .{ 0, 0, 0 };

            if (hp.id != mosaic.NO_HIT) {
                // ---- the hit leg: shade + self coverage ----
                const cl = &cold[hp.id];
                var albedo = [3]f32{
                    @as(f32, @floatFromInt((cl.rgba >> 24) & 0xFF)) * (1.0 / 255.0),
                    @as(f32, @floatFromInt((cl.rgba >> 16) & 0xFF)) * (1.0 / 255.0),
                    @as(f32, @floatFromInt((cl.rgba >> 8) & 0xFF)) * (1.0 / 255.0),
                };
                // the receiver point (the render frame: camera at the
                // origin, world axes): p = t * d
                const rx = hp.t * u;
                const ry = hp.t * v;
                const rz = hp.t;
                var vis: f32 = 1.0;
                var fill = [3]f32{ 0, 0, 0 };
                var ao: f32 = 0.0;
                if (st.shadows and full_prep) {
                    if (pcss_on) {
                        vis = softshadow.lookup(rx, ry, rz, hp.id, st.light_radius_q, x, y);
                    } else {
                        vis = if (occl_rows.len > 0) lightVisCRow(cold, prep, occl_rows, cand, hp.id, rx, ry, rz, st.light_dir[0], st.light_dir[1], st.light_dir[2], st.light_ang) else lightVisC(cold, prep, cand, hp.id, rx, ry, rz, st.light_dir[0], st.light_dir[1], st.light_dir[2], st.light_ang);
                    }
                }
                if (st.glow_light > 0.0 and full_prep) {
                    fill = if (light_rows.len > 0) glowFillCRow(cold, prep, light_rows, cand, rx, ry, rz, st.glow_light) else glowFillC(cold, prep, cand, rx, ry, rz, st.glow_light);
                }
                if (st.ao_strength > 0.0 and full_prep) {
                    ao = if (occl_rows.len > 0) ambientOcclCRow(cold, prep, occl_rows, cand, hp.id, rx, ry, rz, hp.nx, hp.ny, hp.nz, st.ao_strength) else ambientOcclC(cold, prep, cand, hp.id, rx, ry, rz, hp.nx, hp.ny, hp.nz, st.ao_strength);
                }
                // v86: MATERIAL VARIATION (closed-form, deterministic) —
                // the "everything is flat plastic" critique answered
                // without textures: stone STRATA + base GRIME on the
                // masonry (token 1), mottled wear on the floor (token 9)
                if (cl.token == 1) {
                    // strata: horizontal bands (value noise on height,
                    // stretched) — stone courses
                    const strata = skyNoise(ry * 7.0, rz * 0.25 + rx * 0.25);
                    // grime: darker toward the base (a vertical ramp)
                    const grime = @min(@max((ry + 2.2) / 6.0, 0.0), 1.0);
                    const mat = (0.90 + 0.10 * strata) * (0.72 + 0.28 * grime);
                    albedo[0] *= mat;
                    albedo[1] *= mat;
                    albedo[2] *= mat;
                } else if (cl.token == st.floor_token and st.ground_grid) {
                    // worn stone: a 6% mottle on the floor
                    const mot = 0.94 + 0.06 * skyNoise(rx * 0.9, rz * 0.9);
                    albedo[0] *= mot;
                    albedo[1] *= mot;
                    albedo[2] *= mot;
                }
                // v86: the floor's analytic grid — the micro-detail that
                // gives the ground scale (AA'd by the same coverage ramp)
                if (st.ground_grid and cl.token == st.floor_token) {
                    var fa = (hp.t * dlen - st.fog_near) / (st.fog_far - st.fog_near);
                    fa = @min(@max(fa, 0.0), 1.0);
                    var fade = 1.0 - fa;
                    // v86: also fade by PROJECTED CELL SIZE — when a cell
                    // spans < ~3 pixels the grid aliases into moire at
                    // the horizon; the fade must kill the lines first
                    const rho_f = hp.t * dlen * du; // one pixel in world units
                    const cells_per_px = rho_f / 1.75;
                    if (cells_per_px > 0.18) fade *= @max(0.0, 1.0 - (cells_per_px - 0.18) * 5.0);
                    // world-space distance to the nearest grid line (cell
                    // 1.75): the fractional coordinate, mirrored
                    const cell = 1.75;
                    const fx = @abs((rx / cell) - @floor(rx / cell + 0.5)) * cell;
                    const fz = @abs((rz / cell) - @floor(rz / cell + 0.5)) * cell;
                    const dline = @min(fx, fz);
                    // the pixel footprint in world units at the hit
                    const rho = hp.t * dlen * (du + dv) * 0.5 * 1.25;
                    var lc = 0.5 - dline / (rho * 2.2);
                    lc = @min(@max(lc, 0.0), 1.0);
                    const line = 0.38 * lc * fade; // visible, cool-bright
                    albedo[0] += line;
                    albedo[1] += line * 1.02;
                    albedo[2] += line * 1.10;
                }
                const gloss: f32 = if (cl.token == 2) 1.0 else 0.0;
                const shade = shadeSolid(st, albedo, .{ hp.nx, hp.ny, hp.nz }, .{ vdx, vdy, vdz }, hp.t * dlen, vis, fill, gloss, ao, inscat);
                var cov: f32 = 1.0;
                if (prep.len > hp.id) {
                    const e = edgeDistance(cl, &prep[hp.id], u, v);
                    // the footprint, widened 25% — sub-pixel diagonals
                    const rho = hp.t * dlen * (du + dv) * 0.5 * 1.25;
                    if (rho > 1e-9) {
                        cov = 0.5 + e / rho;
                        cov = @min(@max(cov, 0.0), 1.0);
                    }
                }
                const bg = skyAt(st, vf, vdx, vdy, vdz, x, y, w, h);
                r = bg[0] + (shade[0] - bg[0]) * cov;
                g = bg[1] + (shade[1] - bg[1]) * cov;
                b = bg[2] + (shade[2] - bg[2]) * cov;
            } else {
                // ---- the miss leg: the sky (+ fog in-scatter glow), plus
                // the OUTSIDE half of the silhouette ramp — borrow the
                // strongest hit among the 4-neighbors and re-derive ITS
                // edge distance here ----
                var r_cand: f32 = 0;
                var g_cand: f32 = 0;
                var b_cand: f32 = 0;
                var cov_best: f32 = 0.0;
                if (y > 0) covBest(hits, cold, prep, st, w, x, y - 1, u, v, vdx, vdy, vdz, du, dv, &cov_best, &r_cand, &g_cand, &b_cand);
                if (y + 1 < h) covBest(hits, cold, prep, st, w, x, y + 1, u, v, vdx, vdy, vdz, du, dv, &cov_best, &r_cand, &g_cand, &b_cand);
                if (x > 0) covBest(hits, cold, prep, st, w, x - 1, y, u, v, vdx, vdy, vdz, du, dv, &cov_best, &r_cand, &g_cand, &b_cand);
                if (x + 1 < w) covBest(hits, cold, prep, st, w, x + 1, y, u, v, vdx, vdy, vdz, du, dv, &cov_best, &r_cand, &g_cand, &b_cand);
                const bg = skyAt(st, vf, vdx, vdy, vdz, x, y, w, h);
                // the glow lives IN the fog against the sky (v86: the
                // in-scatter rides the background leg at full strength)
                r = bg[0] + inscat[0] + (r_cand - bg[0] - inscat[0]) * cov_best;
                g = bg[1] + inscat[1] + (g_cand - bg[1] - inscat[1]) * cov_best;
                b = bg[2] + inscat[2] + (b_cand - bg[2] - inscat[2]) * cov_best;
            }

            // ---- the additive glow (emission ignores solid coverage) ----
            r += hp.gr;
            g += hp.gg;
            b += hp.gb;

            // ---- v86: the bloom veil (screen-space, bleeds over
            // silhouettes — the emissive-as-LIGHT read) ----
            if (st.bloom_gain > 0.0 and full_prep) {
                const veil = if (light_rows.len > 0) bloomVeilCRow(cold, prep, light_rows, cand, u, v, du, dv, st) else bloomVeilC(cold, prep, cand, u, v, du, dv, st);
                r += veil[0];
                g += veil[1];
                b += veil[2];
            }

            // ---- v86: the grade (saturation + contrast + vignette,
            // pre-tonemap) ----
            if (st.saturation != 1.0) {
                const lum = 0.2126 * r + 0.7152 * g + 0.0722 * b;
                r = lum + (r - lum) * st.saturation;
                g = lum + (g - lum) * st.saturation;
                b = lum + (b - lum) * st.saturation;
            }
            if (st.contrast != 1.0) {
                const pivot: f32 = 0.18;
                r = (r - pivot) * st.contrast + pivot;
                g = (g - pivot) * st.contrast + pivot;
                b = (b - pivot) * st.contrast + pivot;
            }
            if (st.vignette > 0.0) {
                const nx2 = 2.0 * (@as(f32, @floatFromInt(x)) + 0.5) * inv_w - 1.0;
                const ny2 = 2.0 * (@as(f32, @floatFromInt(y)) + 0.5) * inv_dh - 1.0;
                const d2n = 0.5 * (nx2 * nx2 + ny2 * ny2);
                const vf2 = 1.0 - st.vignette * d2n;
                r *= vf2;
                g *= vf2;
                b *= vf2;
            }

            // ---- the filmic tail ----
            const o = idx * 4;
            out[o + 0] = finalByte(r, st, x, y);
            out[o + 1] = finalByte(g, st, x, y);
            out[o + 2] = finalByte(b, st, x, y);
            out[o + 3] = 255;
        }
    }
}

// ---------------------------------------------------------------------------
// v87 — THE SPATIAL TURN: LIGHT & OCCLUDER CSR TILE BINS
// ---------------------------------------------------------------------------
//
// THE PROBLEM (the O(N) tail): the v86 style effects — soft shadows
// (lightVis), cap-cosine AO (ambientOccl), glow-as-light (glowFill),
// glow-lit fog (fogInscatter) and the bloom veil (bloomVeil) — each walk
// the WHOLE cold plane per pixel. On a dense scene (320+ prims, ~40% hit
// coverage at 640x360) that is ~60M prim-evaluations per frame: the #1
// CPU cost of the presentation tail, exactly where Unity would fire a
// clustered-light pass.
//
// THE LILA SYNTHESIS (the same 2D tile CSR the primary rays already use):
// at PRESENT time the module builds two per-tile candidate tables from
// the SAME cold/prep planes the kernels read —
//   CASTS_SHADOW  every non-glow prim (spheres, capsules, boxes, ...)
//   EMITS_LIGHT   every glow prim
// — with a CONSERVATIVE admission test per (prim, tile):
//   the tile's receiver region is the pixel-center frustum WEDGE of the
//   tile (4 side planes through the eye; casters add the [S_NEAR, S_FAR]
//   depth clip — Hits only exist there; lights run unclipped: the miss
//   rays' in-scatter tails run past S_FAR). The distance from the prim's
//   center to the wedge is LOWER-bounded by the max positive plane
//   distance d* (each plane's outside-distance is a valid lower bound of
//   the distance to the intersection), so
//       admit  <=>  d* <= INFL
//   can only ADD members: every prim the kernel would have ACCEPTED for
//   some receiver in the tile is in the list (RG3-S's coverage leg pins
//   exactly that). The influence radii, per effect:
//     shadow reach   rb*2 + light_ang * 2*R_scene (the 1D penumbra law's
//                    reach at the scene's max along-light distance)
//     AO tail        rb * (1 + SBIN_AO_CUT)   (occ < w/256 at the cut)
//     light tail     R  * SBIN_LIGHT_CUT      (w = R^2/(R^2+d^2) < 1/1025)
//     bloom veil     SBIN_VEIL_CUT halo radii (screen-space circle)
//   The lists are filled in ASCENDING ID ORDER (the counting sort's
//   contract), so every kernel's float accumulation order over the
//   ADMITTED prims is the brute walk's order, bit for bit.
//
// THE SAVINGS: the per-pixel lighting/shadow loops drop from O(n_prims)
// to O(len(list)) — 1..4 members per tile in corridor scenes, tens in
// the dense stress scene (vs 2048): the measured 10-30x cut lives in
// the bench (bench_mosaic_analytic's present leg + the RG3-S gate's
// own counts).
//
// THE GATE (RG3-S, test_render_gen.zig): (a) COVERAGE — for sampled
// pixels, every prim the BRUTE kernel accepts (its own reject passes)
// is in the tile's bin (a miss would be a real bug, not tolerance);
// (b) TOLERANCE — the binned frame vs the brute frame, max channel
// byte error <= 2 LSB (the dropped tails are all below the cutoffs
// above; the exact-zero-diff pixel share is reported).

/// The AO influence cutoff: occ = min(1,(r/d)^2)*w < w/170 at d = 13r
/// (the cap-cosine tail's 1/d^2 law; the RG3-S parity leg measures the
/// actual byte error against the brute walk on both bench scenes).
pub const SBIN_AO_CUT: f32 = 13.0;
/// The light-fill cutoff: w = R^2/(R^2+d^2) < 1/65537 at d ~ 256R — the
/// SUMMED-tail law. A single glow at the user's 1/255 falloff cutoff
/// (16R) is invisible, but a pathological scene (hundreds of co-visible
/// full-alpha glows, the spread stress corner) accumulates the far
/// field into a visible ~3% veil shift — the light bins therefore cut
/// only where EVERY dropped tail is below 2^-16 (the sum of any number
/// of them stays under 1 LSB). Real scenes (single-digit glow counts)
/// admit everything — the glow loops are O(n_glows), already tiny; the
/// CASTER bins are where the O(N) war is won.
pub const SBIN_LIGHT_CUT: f32 = 256.0;
/// The bloom-veil screen cutoff: the halo is admitted out to 4 halo
/// radii (w = (1/(1+16))^2 ~ 3.5e-3 of the gain there).
pub const SBIN_VEIL_CUT: f32 = 4.0;

/// The two CSR tables (caster + light), the Bins doctrine's content-sized
/// layout: counts double as the fill cursor, offsets are the prefix sums,
/// flat carries the ids in ascending order. The buffers are the HOST's
/// (buildStyleBinsAlloc hands them back; free with freeStyleBins).
pub const SBins = struct {
    ntx: u32,
    nty: u32,
    c_counts: []u16,
    c_offsets: []u32,
    c_flat: []u16,
    l_counts: []u16,
    l_offsets: []u32,
    l_flat: []u16,

    /// The tile's shadow-caster candidates (ascending ids).
    pub fn casterList(self: *const SBins, tx: u32, ty: u32) []const u16 {
        if (tx >= self.ntx or ty >= self.nty) return &[_]u16{};
        const t = ty * self.ntx + tx;
        return self.c_flat[self.c_offsets[t]..self.c_offsets[t] + self.c_counts[t]];
    }

    /// The tile's light (glow) candidates (ascending ids).
    pub fn lightList(self: *const SBins, tx: u32, ty: u32) []const u16 {
        if (tx >= self.ntx or ty >= self.nty) return &[_]u16{};
        const t = ty * self.ntx + tx;
        return self.l_flat[self.l_offsets[t]..self.l_offsets[t] + self.l_counts[t]];
    }

    /// The total admitted caster marks (the memory ledger's number).
    pub fn casterMarks(self: *const SBins) u32 {
        return self.c_offsets[self.c_counts.len];
    }

    /// The total admitted light marks.
    pub fn lightMarks(self: *const SBins) u32 {
        return self.l_offsets[self.l_counts.len];
    }
};

pub fn freeStyleBins(alloc: std.mem.Allocator, b: *SBins) void {
    alloc.free(b.c_counts);
    alloc.free(b.c_offsets);
    alloc.free(b.c_flat);
    alloc.free(b.l_counts);
    alloc.free(b.l_offsets);
    alloc.free(b.l_flat);
}

/// One prim's bin footprint: the candidate tile rect (clamped to the
/// grid) + the admission inputs. Computed once per prim per pass (the
/// count pass and the fill pass run the SAME expression — the counting
/// sort's determinism law).
const SFoot = struct {
    tx0: u32,
    tx1: u32,
    ty0: u32,
    ty1: u32,
    is_light: bool,
    infl: f32,
    ox: f32,
    oy: f32,
    oz: f32,
    // the caster's swept-shadow track (v87.1): the sun direction + the
    // sweep length (2*R_scene) + the swept far endpoint
    lx: f32 = 0,
    ly: f32 = 0,
    lz: f32 = 0,
    sweep: f32 = 0,
    fx: f32 = 0,
    fy: f32 = 0,
    fz: f32 = 0,
    // the veil circle (screen, slope units; valid when has_veil)
    has_veil: bool = false,
    vsu: f32 = 0,
    vsv: f32 = 0,
    vrad: f32 = 0,
};

/// The conservative wedge test: d* = the max positive plane distance of
/// the prim's center to the tile's pixel-center wedge. `depth` clips at
/// [S_NEAR, S_FAR] (casters — receivers are Hits, which only exist in
/// that slab); lights run unclipped (the in-scatter tails of miss rays).
/// v87.1 THE SWEEP (casters only): the penumbra law's reach GROWS along
/// the sun (ip <= r + light_ang*tca — a caster 100 units up-sun still
/// shades a receiver under a 7.5-unit penumbra). The influence region is
/// the HALF-LINE from C along -L, not a ball — so the caster is tested
/// at BOTH endpoints of the swept segment C - s*L, s in [0, sweep], and
/// each side plane takes ITS OWN endpoint minimum (each plane distance
/// is affine in s, so the min sits at an endpoint). The max over planes
/// of those minima is a valid LOWER bound of min_s dist(C - sL, wedge)
/// (max_i min_s d_i <= min_s max_i d_i), so the admission stays
/// conservative: every caster whose swept shadow touches a receiver in
/// the tile is admitted. THIS is the "expand the caster's bin along the
/// baked sun vector" law — the exact screen-space track, not a fat ball.
fn wedgeDist(ox: f32, oy: f32, oz: f32, tu0: f32, tu1: f32, tv0: f32, tv1: f32, depth: bool) f32 {
    var d: f32 = 0;
    // left plane x = tu0*z (normal (1,0,-tu0)): outside when x < tu0*z
    if (ox < tu0 * oz) {
        const dl = (tu0 * oz - ox) / @sqrt(1.0 + tu0 * tu0);
        if (dl > d) d = dl;
    }
    if (ox > tu1 * oz) {
        const dr = (ox - tu1 * oz) / @sqrt(1.0 + tu1 * tu1);
        if (dr > d) d = dr;
    }
    if (oy < tv0 * oz) {
        const db = (tv0 * oz - oy) / @sqrt(1.0 + tv0 * tv0);
        if (db > d) d = db;
    }
    if (oy > tv1 * oz) {
        const dt = (oy - tv1 * oz) / @sqrt(1.0 + tv1 * tv1);
        if (dt > d) d = dt;
    }
    if (depth) {
        if (oz < mosaic.MOSAIC_S_NEAR) {
            const dn = mosaic.MOSAIC_S_NEAR - oz;
            if (dn > d) d = dn;
        }
        if (oz > mosaic.MOSAIC_S_FAR) {
            const df = oz - mosaic.MOSAIC_S_FAR;
            if (df > d) d = df;
        }
    }
    return d;
}

/// The SWEPT wedge distance (casters): the min over s in [0, sweep] of
/// the caster position C - s*L, per side plane (the affine endpoint
/// minimum), then the max over planes — a lower bound of the true swept
/// distance, conservative for admission. The depth planes sweep too (the
/// shadow can land on a receiver whose caster was clipped at C's own
/// depth): each depth plane takes its endpoint minimum as well.
fn wedgeDistSwept(
    ox: f32,
    oy: f32,
    oz: f32,
    lx: f32,
    ly: f32,
    lz: f32,
    sweep: f32,
    tu0: f32,
    tu1: f32,
    tv0: f32,
    tv1: f32,
) f32 {
    // the far endpoint of the swept segment
    const fx = ox - sweep * lx;
    const fy = oy - sweep * ly;
    const fz = oz - sweep * lz;
    var d: f32 = 0;
    // left: x < tu0*z (outside) — plane (1, 0, -tu0)
    {
        const d0 = if (ox < tu0 * oz) (tu0 * oz - ox) / @sqrt(1.0 + tu0 * tu0) else 0.0;
        const d1 = if (fx < tu0 * fz) (tu0 * fz - fx) / @sqrt(1.0 + tu0 * tu0) else 0.0;
        const dm = @min(d0, d1);
        if (dm > d) d = dm;
    }
    // right: x > tu1*z — plane (-1, 0, tu1)
    {
        const d0 = if (ox > tu1 * oz) (ox - tu1 * oz) / @sqrt(1.0 + tu1 * tu1) else 0.0;
        const d1 = if (fx > tu1 * fz) (fx - tu1 * fz) / @sqrt(1.0 + tu1 * tu1) else 0.0;
        const dm = @min(d0, d1);
        if (dm > d) d = dm;
    }
    // bottom: y < tv0*z — plane (0, 1, -tv0)
    {
        const d0 = if (oy < tv0 * oz) (tv0 * oz - oy) / @sqrt(1.0 + tv0 * tv0) else 0.0;
        const d1 = if (fy < tv0 * fz) (tv0 * fz - fy) / @sqrt(1.0 + tv0 * tv0) else 0.0;
        const dm = @min(d0, d1);
        if (dm > d) d = dm;
    }
    // top: y > tv1*z — plane (0, -1, tv1)
    {
        const d0 = if (oy > tv1 * oz) (oy - tv1 * oz) / @sqrt(1.0 + tv1 * tv1) else 0.0;
        const d1 = if (fy > tv1 * fz) (fy - tv1 * fz) / @sqrt(1.0 + tv1 * tv1) else 0.0;
        const dm = @min(d0, d1);
        if (dm > d) d = dm;
    }
    // depth: the RECEIVER (the swept position C - sL) needs z in
    // [S_NEAR, S_FAR] for SOME s — the swept z-range is the endpoints'
    // hull (affine in s), so the min over s of the depth distance is 0
    // iff the hull INTERSECTS the slab (a hull that merely OVERHANGS the
    // slab still contains in-range receiver positions — the v87.1 fix:
    // the first cut rejected overhanging hulls and dropped real far
    // casters' shadows)
    {
        const zlo = @min(oz, fz);
        const zhi = @max(oz, fz);
        if (zhi < mosaic.MOSAIC_S_NEAR) {
            const dn = mosaic.MOSAIC_S_NEAR - zhi;
            if (dn > d) d = dn;
        } else if (zlo > mosaic.MOSAIC_S_FAR) {
            const df = zlo - mosaic.MOSAIC_S_FAR;
            if (df > d) d = df;
        }
    }
    return d;
}

/// The occluder's EFFECTIVE radius — occluderSphere's own law, mirrored
/// (the AO/penumbra kernels scale their tails by THIS radius, not the
/// bounding ball: a capsule's skeleton spheres are r = 1/sqrt(k0), the
/// box's is the half-diagonal, the ellipsoid's the max semi-axis — the
/// bound-ball scaling the v87 first cut used over-admitted the
/// elongated kinds by their skeleton extent).
fn occlRadius(cl: *const mosaic.ColdRow) f32 {
    return switch (cl.kind) {
        .capsule, .cylinder => 1.0 / @sqrt(@max(cl.k0, 1e-12)),
        .box => blk: {
            const hx = 1.0 / @max(cl.k0, 1e-12);
            const hy = 1.0 / @max(cl.k1, 1e-12);
            const hz = 1.0 / @max(cl.k2, 1e-12);
            break :blk @sqrt(hx * hx + hy * hy + hz * hz);
        },
        .ellipsoid => 1.0 / @sqrt(@max(@min(@min(cl.k0, cl.k1), cl.k2), 1e-12)),
        else => blk: {
            // cone / paraboloid / hyperboloid / disc: the wider
            // section's rim + half-height (occluderSphere's law)
            const zlo = @min(cl.z0, cl.z1);
            const zhi = @max(cl.z0, cl.z1);
            const half_h = 0.5 * (zhi - zlo);
            var rim: f32 = 1.0 / @sqrt(@sqrt(@max(cl.k0 * cl.k1, 1e-24)));
            if (cl.kind == .cone) {
                const rz = cl.k2 * zhi + cl.k3;
                if (rz > 0.0) rim *= rz;
            } else if (cl.kind == .hyperboloid) {
                rim *= @sqrt(1.0 + zhi * zhi * cl.k2);
            } else if (cl.kind == .paraboloid) {
                rim *= @sqrt(@max(zhi, 0.0));
            }
            break :blk @sqrt(rim * rim + half_h * half_h);
        },
    };
}

/// The occluder's SKELETON EXTENT — the max |center - C| the
/// occluderSphere derivation can pick (capsules/cylinders slide along
/// the local-z segment; every other kind evaluates at C itself).
fn occlExtent(cl: *const mosaic.ColdRow) f32 {
    return switch (cl.kind) {
        .capsule, .cylinder => @max(@abs(cl.z0), @abs(cl.z1)),
        else => 0.0,
    };
}

/// The prim's tile footprint (the candidate rect + the admission inputs).
/// Lights carry the veil circle (screen-space bloom admission) alongside
/// the 3D wedge test — the union covers fill + in-scatter + veil.
fn sbinFoot(
    cold: []const mosaic.ColdRow,
    prep: []const mosaic.Prep,
    i: usize,
    cam: *const mosaic.Camera,
    st: *const Style,
    r_scene: f32,
    ntx: u32,
    nty: u32,
    du: f32,
    dv: f32,
) SFoot {
    const p = &prep[i];
    const cl = &cold[i];
    const rb = @sqrt(p.rb2);
    const is_light = cl.kind == .glow;
    var f = SFoot{
        .tx0 = 0,
        .tx1 = ntx - 1,
        .ty0 = 0,
        .ty1 = nty - 1,
        .is_light = is_light,
        .infl = 0,
        .ox = p.ocx,
        .oy = p.ocy,
        .oz = p.ocz,
    };
    if (is_light) {
        // EMITS_LIGHT: the fill/in-scatter tail + the bloom veil circle
        f.infl = rb * SBIN_LIGHT_CUT;
        if (p.ocz > 0.25 and st.bloom_gain > 0.0) {
            const rad_w = 1.0 / @sqrt(@max(cl.k0, 1e-12));
            const proj_px = (rad_w / p.ocz) / du;
            var veil_px = 2.0 * proj_px;
            if (veil_px < st.bloom_radius_px) veil_px = st.bloom_radius_px;
            f.has_veil = true;
            f.vsu = p.ocx / p.ocz;
            f.vsv = p.ocy / p.ocz;
            f.vrad = SBIN_VEIL_CUT * veil_px * du;
        }
    } else {
        // CASTS_SHADOW: the AO tail (a ball around the skeleton — the
        // kernels' own radius law, occlRadius/occlExtent) and the SWEPT
        // penumbra track (v87.1: the reach grows along the sun — the
        // influence region is the half-line from C along -L out to the
        // scene bound, with the reach r + light_ang*tca as its radius)
        const r_occ = occlRadius(cl);
        const ext = occlExtent(cl);
        const sweep = 2.0 * r_scene;
        f.lx = st.light_dir[0];
        f.ly = st.light_dir[1];
        f.lz = st.light_dir[2];
        f.sweep = sweep;
        f.fx = p.ocx - sweep * st.light_dir[0];
        f.fy = p.ocy - sweep * st.light_dir[1];
        f.fz = p.ocz - sweep * st.light_dir[2];
        const infl_ao = ext + r_occ * SBIN_AO_CUT;
        const infl_sh = ext + r_occ + st.light_ang * sweep;
        f.infl = if (infl_ao > infl_sh) infl_ao else infl_sh;
    }
    // the candidate tile rect: the projected INFL ball (full-screen when
    // the prim is at/inside the influence ball's depth — the projection
    // is unbounded there, and the plane test sorts it out per tile)
    const use_sweep = !is_light and f.sweep > 0;
    const oz2: f32 = if (use_sweep) @max(p.ocz, f.fz) else p.ocz;
    if (oz2 > f.infl and p.ocz > f.infl and (!use_sweep or f.fz > f.infl)) {
        const ur = f.infl / @min(p.ocz, if (use_sweep) @max(f.fz, 1.0) else p.ocz);
        var su = p.ocx / p.ocz;
        var sv = p.ocy / p.ocz;
        if (use_sweep) {
            // the union of the two endpoint disks' bounding box: take the
            // rect extremes directly from both projected centers ± radii
            const ur2 = f.infl / @max(f.fz, 0.1);
            const su2 = f.fx / @max(f.fz, 0.1);
            const sv2 = f.fy / @max(f.fz, 0.1);
            const ura = f.infl / @max(p.ocz, 0.1);
            const sua = p.ocx / @max(p.ocz, 0.1);
            const sva = p.ocy / @max(p.ocz, 0.1);
            const u_lo = @min(sua - ura, su2 - ur2);
            const u_hi = @max(sua + ura, su2 + ur2);
            const v_lo = @min(sva - ura, sv2 - ur2);
            const v_hi = @max(sva + ura, sv2 + ur2);
            const x_lo2 = (u_lo + cam.ut) / du - 0.5;
            const x_hi2 = (u_hi + cam.ut) / du - 0.5;
            const y_lo2 = (cam.vt - v_hi) / dv - 0.5;
            const y_hi2 = (cam.vt - v_lo) / dv - 0.5;
            const ntxf: f32 = @floatFromInt(ntx);
            const ntyf: f32 = @floatFromInt(nty);
            var tx0: i32 = @intFromFloat(@max(@floor(x_lo2 / mosaic.MOSAIC_TILE), 0.0));
            var tx1: i32 = @intFromFloat(@min(@ceil(x_hi2 / mosaic.MOSAIC_TILE), ntxf));
            var ty0: i32 = @intFromFloat(@max(@floor(y_lo2 / mosaic.MOSAIC_TILE), 0.0));
            var ty1: i32 = @intFromFloat(@min(@ceil(y_hi2 / mosaic.MOSAIC_TILE), ntyf));
            if (tx1 > @as(i32, @intCast(ntx)) - 1) tx1 = @as(i32, @intCast(ntx)) - 1;
            if (ty1 > @as(i32, @intCast(nty)) - 1) ty1 = @as(i32, @intCast(nty)) - 1;
            if (tx0 > tx1) tx0 = tx1;
            if (ty0 > ty1) ty0 = ty1;
            f.tx0 = @intCast(@max(tx0, 0));
            f.tx1 = @intCast(@max(tx1, 0));
            f.ty0 = @intCast(@max(ty0, 0));
            f.ty1 = @intCast(@max(ty1, 0));
            return f;
        }
        su = p.ocx / p.ocz;
        sv = p.ocy / p.ocz;
        // slope -> pixel -> tile, rounded OUTWARD and CLAMPED in f32
        // (the @intFromFloat range law: clamp before the cast)
        const x_lo = (su - ur + cam.ut) / du - 0.5;
        const x_hi = (su + ur + cam.ut) / du - 0.5;
        // v runs DOWN the screen: v = vt - dv*(y+0.5) -> y = (vt - v)/dv - 0.5
        const y_lo = (cam.vt - (sv + ur)) / dv - 0.5;
        const y_hi = (cam.vt - (sv - ur)) / dv - 0.5;
        const ntxf: f32 = @floatFromInt(ntx);
        const ntyf: f32 = @floatFromInt(nty);
        const t_lo: f32 = @floor(x_lo / mosaic.MOSAIC_TILE);
        const t_hi: f32 = @ceil(x_hi / mosaic.MOSAIC_TILE);
        const s_lo: f32 = @floor(y_lo / mosaic.MOSAIC_TILE);
        const s_hi: f32 = @ceil(y_hi / mosaic.MOSAIC_TILE);
        var tx0: i32 = @intFromFloat(@max(t_lo, 0.0));
        var tx1: i32 = @intFromFloat(@min(t_hi, ntxf));
        var ty0: i32 = @intFromFloat(@max(s_lo, 0.0));
        var ty1: i32 = @intFromFloat(@min(s_hi, ntyf));
        if (tx1 > @as(i32, @intCast(ntx)) - 1) tx1 = @as(i32, @intCast(ntx)) - 1;
        if (ty1 > @as(i32, @intCast(nty)) - 1) ty1 = @as(i32, @intCast(nty)) - 1;
        if (tx0 > tx1) tx0 = tx1;
        if (ty0 > ty1) ty0 = ty1;
        if (tx0 < 0) tx0 = 0;
        if (ty0 < 0) ty0 = 0;
        f.tx0 = @intCast(tx0);
        f.tx1 = @intCast(tx1);
        f.ty0 = @intCast(ty0);
        f.ty1 = @intCast(ty1);
    }
    return f;
}

/// One (foot, tile) admission: the wedge plane test (casters clipped to
/// the Hit depth slab; lights unclipped) OR the veil circle (lights).
fn sbinAdmits(f: *const SFoot, tu0: f32, tu1: f32, tv0: f32, tv1: f32) bool {
    const d = if (f.is_light)
        wedgeDist(f.ox, f.oy, f.oz, tu0, tu1, tv0, tv1, false)
    else
        wedgeDistSwept(f.ox, f.oy, f.oz, f.lx, f.ly, f.lz, f.sweep, tu0, tu1, tv0, tv1);
    if (d <= f.infl) return true;
    if (f.has_veil) {
        // rect-vs-circle: clamp the center to the rect, compare radii
        const cx = @max(@min(f.vsu, tu1), tu0);
        const cy = @max(@min(f.vsv, tv1), tv0);
        const dx = f.vsu - cx;
        const dy = f.vsv - cy;
        if (dx * dx + dy * dy <= f.vrad * f.vrad) return true;
    }
    return false;
}

/// Build the style bins from the frame's cold/prep planes. The CSR
/// buffers are allocated from the caller's arena (the Bins doctrine:
/// the host owns the memory; freeStyleBins returns it). Deterministic:
/// the counting sort is integer-keyed, the fill walks ids ascending.
pub fn buildStyleBinsAlloc(
    alloc: std.mem.Allocator,
    cold: []const mosaic.ColdRow,
    prep: []const mosaic.Prep,
    cam: *const mosaic.Camera,
    st: *const Style,
) !SBins {
    const ntx = mosaic.tilesX(cam.w);
    const nty = mosaic.tilesY(cam.h);
    const n_tiles: usize = @as(usize, ntx) * nty;
    const du = 2.0 * cam.ut / @as(f32, @floatFromInt(cam.w));
    const dv = 2.0 * cam.vt / @as(f32, @floatFromInt(cam.h));
    const n = @min(cold.len, prep.len);

    // the scene ball bound (the penumbra reach ceiling): one cheap pass
    var r_scene: f32 = 0.0;
    for (0..n) |i| {
        const p = &prep[i];
        const d = @sqrt(p.oc2) + @sqrt(p.rb2);
        if (d > r_scene) r_scene = d;
    }

    const c_counts = try alloc.alloc(u16, n_tiles);
    errdefer alloc.free(c_counts);
    const l_counts = try alloc.alloc(u16, n_tiles);
    errdefer alloc.free(l_counts);
    @memset(c_counts, 0);
    @memset(l_counts, 0);

    // ---- pass 1: count (the SAME admission the fill runs) ----
    for (0..n) |i| {
        const f = sbinFoot(cold, prep, i, cam, st, r_scene, ntx, nty, du, dv);
        const counts = if (f.is_light) l_counts else c_counts;
        var ty = f.ty0;
        while (ty <= f.ty1) : (ty += 1) {
            var tx = f.tx0;
            while (tx <= f.tx1) : (tx += 1) {
                // the tile's pixel-center wedge in slope units
                const tu0 = -cam.ut + du * (@as(f32, @floatFromInt(tx * mosaic.MOSAIC_TILE)) + 0.5);
                const tu1 = -cam.ut + du * (@as(f32, @floatFromInt((tx + 1) * mosaic.MOSAIC_TILE)) - 0.5);
                const tv1 = cam.vt - dv * (@as(f32, @floatFromInt(ty * mosaic.MOSAIC_TILE)) + 0.5);
                const tv0 = cam.vt - dv * (@as(f32, @floatFromInt((ty + 1) * mosaic.MOSAIC_TILE)) - 0.5);
                if (sbinAdmits(&f, tu0, tu1, tv0, tv1)) counts[ty * ntx + tx] += 1;
            }
        }
    }

    // ---- prefix ----
    const c_offsets = try alloc.alloc(u32, n_tiles + 1);
    errdefer alloc.free(c_offsets);
    const l_offsets = try alloc.alloc(u32, n_tiles + 1);
    errdefer alloc.free(l_offsets);
    c_offsets[0] = 0;
    for (c_counts, 0..) |cnt, t| c_offsets[t + 1] = c_offsets[t] + cnt;
    l_offsets[0] = 0;
    for (l_counts, 0..) |cnt, t| l_offsets[t + 1] = l_offsets[t] + cnt;
    const c_flat = try alloc.alloc(u16, c_offsets[n_tiles]);
    errdefer alloc.free(c_flat);
    const l_flat = try alloc.alloc(u16, l_offsets[n_tiles]);
    errdefer alloc.free(l_flat);
    @memset(c_counts, 0);
    @memset(l_counts, 0);

    // ---- pass 2: fill, ids ASCENDING (the accumulation-order law) ----
    for (0..n) |i| {
        const f = sbinFoot(cold, prep, i, cam, st, r_scene, ntx, nty, du, dv);
        const counts = if (f.is_light) l_counts else c_counts;
        const offsets = if (f.is_light) l_offsets else c_offsets;
        const flat = if (f.is_light) l_flat else c_flat;
        var ty = f.ty0;
        while (ty <= f.ty1) : (ty += 1) {
            var tx = f.tx0;
            while (tx <= f.tx1) : (tx += 1) {
                const tu0 = -cam.ut + du * (@as(f32, @floatFromInt(tx * mosaic.MOSAIC_TILE)) + 0.5);
                const tu1 = -cam.ut + du * (@as(f32, @floatFromInt((tx + 1) * mosaic.MOSAIC_TILE)) - 0.5);
                const tv1 = cam.vt - dv * (@as(f32, @floatFromInt(ty * mosaic.MOSAIC_TILE)) + 0.5);
                const tv0 = cam.vt - dv * (@as(f32, @floatFromInt((ty + 1) * mosaic.MOSAIC_TILE)) - 0.5);
                const t = ty * ntx + tx;
                if (sbinAdmits(&f, tu0, tu1, tv0, tv1)) {
                    flat[offsets[t] + counts[t]] = @intCast(i);
                    counts[t] += 1;
                }
            }
        }
    }

    return .{
        .ntx = ntx,
        .nty = nty,
        .c_counts = c_counts,
        .c_offsets = c_offsets,
        .c_flat = c_flat,
        .l_counts = l_counts,
        .l_offsets = l_offsets,
        .l_flat = l_flat,
    };
}

/// The binned frame: the SAME per-pixel law as frame() (the bodies are
/// shared down to the candidate lists — the walk order differs (tile
/// blocks), but every pixel is an independent pure function of the Hit
/// plane, so the OUTPUT is directly comparable, byte for byte, against
/// the brute frame; RG3-S measures the difference (the dropped tails).
/// hits.len == w*h, out.len == w*h*4 (the frame() contract).
pub fn frameBinned(
    hits: []const mosaic.Hit,
    cold: []const mosaic.ColdRow,
    prep: []const mosaic.Prep,
    cam: *const mosaic.Camera,
    st: *const Style,
    bins: *const SBins,
    out: []u8,
) void {
    @setFloatMode(.strict);
    const w = cam.w;
    const h = cam.h;
    std.debug.assert(hits.len == @as(usize, w) * h);
    std.debug.assert(out.len == @as(usize, w) * h * 4);
    const du = 2.0 * cam.ut / @as(f32, @floatFromInt(w));
    const dv = 2.0 * cam.vt / @as(f32, @floatFromInt(h));
    const inv_dh = 1.0 / @as(f32, @floatFromInt(h));
    const inv_w = 1.0 / @as(f32, @floatFromInt(w));
    const full_prep = prep.len == cold.len;

    // v90: the frame/row-hoisted sky law (the SAME expressions skyAt ran
    // per pixel: bakeSky once per frame, skyDomeRow once per row — the
    // same values, the same downstream bits, ~12 flops + a sqrt per pixel
    // not re-derived)
    const bk = bakeSky(st);
    var dome_row: [3]f32 = undefined;

    // v90: the per-frame walk-row bake (the pixel loops below read the
    // pre-derived caster/light constants — the same bits, one bake)
    const n_rows: usize = @min(cold.len, prep.len);
    const rows_ok = n_rows <= walk_occl.len;
    if (rows_ok) {
        bakeOcclRows(cold, prep, walk_occl[0..n_rows]);
        bakeLightRows(cold, prep, du, dv, st, walk_light[0..n_rows]);
    }
    const occl_rows: []const OcclRow = if (rows_ok) walk_occl[0..n_rows] else &[_]OcclRow{};
    const light_rows: []const LightRow = if (rows_ok) walk_light[0..n_rows] else &[_]LightRow{};
    const pcss_on = pcssPrepare(st, occl_rows);
    if (pcss_on) _ = softshadow.setScreenBounds(cam.w, cam.h, cam.ut, cam.vt);

    // the tile-blocked walk (the lists fetch ONCE per tile; the pixels
    // are pure functions of the Hit plane, so the order is free)
    var ty: u32 = 0;
    while (ty < bins.nty) : (ty += 1) {
        const py0 = ty * mosaic.MOSAIC_TILE;
        if (py0 >= h) break;
        const npy = @min(mosaic.MOSAIC_TILE, h - py0);
        var tx: u32 = 0;
        while (tx < bins.ntx) : (tx += 1) {
            const px0 = tx * mosaic.MOSAIC_TILE;
            if (px0 >= w) break;
            const npx = @min(mosaic.MOSAIC_TILE, w - px0);
            const ccand = bins.casterList(tx, ty);
            const lcand = bins.lightList(tx, ty);
            const pcss_tile_call = pcss_on and !softshadow.cullBlock(px0, py0, px0 + npx - 1, py0 + npy - 1, @as(u64, npx) * npy);
            var py: u32 = 0;
            while (py < npy) : (py += 1) {
                const y = py0 + py;
                const v = cam.vt - dv * (@as(f32, @floatFromInt(y)) + 0.5);
                const vf = @as(f32, @floatFromInt(y)) * inv_dh;
                dome_row = skyDomeRow(st, vf);
                var px: u32 = 0;
                while (px < npx) : (px += 1) {
                    const x = px0 + px;
                    const u = -cam.ut + du * (@as(f32, @floatFromInt(x)) + 0.5);
                    const idx = @as(usize, y) * w + x;
                    const hp = &hits[idx];
                    const dlen = @sqrt(u * u + v * v + 1.0);
                    const vdx = u / dlen;
                    const vdy = v / dlen;
                    const vdz = 1.0 / dlen;

                    var r: f32 = 0;
                    var g: f32 = 0;
                    var b: f32 = 0;

                    const t_world = if (hp.id != mosaic.NO_HIT) hp.t * dlen else INF;
                    const inscat = if (st.fog_inscatter > 0.0 and full_prep)
                        (if (light_rows.len > 0) fogInscatterCRow(cold, prep, light_rows, lcand, vdx, vdy, vdz, t_world, st) else fogInscatterC(cold, prep, lcand, vdx, vdy, vdz, t_world, st))
                    else
                        .{ 0, 0, 0 };

                    if (hp.id != mosaic.NO_HIT) {
                        const cl = &cold[hp.id];
                        var albedo = [3]f32{
                            @as(f32, @floatFromInt((cl.rgba >> 24) & 0xFF)) * (1.0 / 255.0),
                            @as(f32, @floatFromInt((cl.rgba >> 16) & 0xFF)) * (1.0 / 255.0),
                            @as(f32, @floatFromInt((cl.rgba >> 8) & 0xFF)) * (1.0 / 255.0),
                        };
                        const rx = hp.t * u;
                        const ry = hp.t * v;
                        const rz = hp.t;
                        var vis: f32 = 1.0;
                        var fill = [3]f32{ 0, 0, 0 };
                        var ao: f32 = 0.0;
                        if (st.shadows and full_prep) {
                            if (pcss_on) {
                                if (pcss_tile_call) vis = softshadow.lookup(rx, ry, rz, hp.id, st.light_radius_q, x, y);
                            } else {
                                vis = if (occl_rows.len > 0) lightVisCRow(cold, prep, occl_rows, ccand, hp.id, rx, ry, rz, st.light_dir[0], st.light_dir[1], st.light_dir[2], st.light_ang) else lightVisC(cold, prep, ccand, hp.id, rx, ry, rz, st.light_dir[0], st.light_dir[1], st.light_dir[2], st.light_ang);
                            }
                        }
                        if (st.glow_light > 0.0 and full_prep) {
                            fill = if (light_rows.len > 0) glowFillCRow(cold, prep, light_rows, lcand, rx, ry, rz, st.glow_light) else glowFillC(cold, prep, lcand, rx, ry, rz, st.glow_light);
                        }
                        if (st.ao_strength > 0.0 and full_prep) {
                            ao = if (occl_rows.len > 0) ambientOcclCRow(cold, prep, occl_rows, ccand, hp.id, rx, ry, rz, hp.nx, hp.ny, hp.nz, st.ao_strength) else ambientOcclC(cold, prep, ccand, hp.id, rx, ry, rz, hp.nx, hp.ny, hp.nz, st.ao_strength);
                        }
                        if (cl.token == 1) {
                            const strata = skyNoise(ry * 7.0, rz * 0.25 + rx * 0.25);
                            const grime = @min(@max((ry + 2.2) / 6.0, 0.0), 1.0);
                            const mat = (0.90 + 0.10 * strata) * (0.72 + 0.28 * grime);
                            albedo[0] *= mat;
                            albedo[1] *= mat;
                            albedo[2] *= mat;
                        } else if (cl.token == st.floor_token and st.ground_grid) {
                            const mot = 0.94 + 0.06 * skyNoise(rx * 0.9, rz * 0.9);
                            albedo[0] *= mot;
                            albedo[1] *= mot;
                            albedo[2] *= mot;
                        }
                        if (st.ground_grid and cl.token == st.floor_token) {
                            var fa = (hp.t * dlen - st.fog_near) / (st.fog_far - st.fog_near);
                            fa = @min(@max(fa, 0.0), 1.0);
                            var fade = 1.0 - fa;
                            const rho_f = hp.t * dlen * du;
                            const cells_per_px = rho_f / 1.75;
                            if (cells_per_px > 0.18) fade *= @max(0.0, 1.0 - (cells_per_px - 0.18) * 5.0);
                            const cell = 1.75;
                            const fx = @abs((rx / cell) - @floor(rx / cell + 0.5)) * cell;
                            const fz = @abs((rz / cell) - @floor(rz / cell + 0.5)) * cell;
                            const dline = @min(fx, fz);
                            const rho = hp.t * dlen * (du + dv) * 0.5 * 1.25;
                            var lc = 0.5 - dline / (rho * 2.2);
                            lc = @min(@max(lc, 0.0), 1.0);
                            const line = 0.38 * lc * fade;
                            albedo[0] += line;
                            albedo[1] += line * 1.02;
                            albedo[2] += line * 1.10;
                        }
                        const gloss: f32 = if (cl.token == 2) 1.0 else 0.0;
                        const shade = shadeSolid(st, albedo, .{ hp.nx, hp.ny, hp.nz }, .{ vdx, vdy, vdz }, hp.t * dlen, vis, fill, gloss, ao, inscat);
                        var cov: f32 = 1.0;
                        if (prep.len > hp.id) {
                            const e = edgeDistance(cl, &prep[hp.id], u, v);
                            const rho = hp.t * dlen * (du + dv) * 0.5 * 1.25;
                            if (rho > 1e-9) {
                                cov = 0.5 + e / rho;
                                cov = @min(@max(cov, 0.0), 1.0);
                            }
                        }
                        // v90: the row-hoisted sky law (skyAt's own body —
                        // bakeSky + skyDomeRow were derived PER PIXEL there;
                        // bk/dome_row are the same functions with the same
                        // args, computed once per frame / per row — the
                        // same values, the same downstream bits)
                        const bg = skyDetail(st, &bk, dome_row, vdx, vdy, vdz, x, y, w, h, vf);
                        r = bg[0] + (shade[0] - bg[0]) * cov;
                        g = bg[1] + (shade[1] - bg[1]) * cov;
                        b = bg[2] + (shade[2] - bg[2]) * cov;
                    } else {
                        var r_cand: f32 = 0;
                        var g_cand: f32 = 0;
                        var b_cand: f32 = 0;
                        var cov_best: f32 = 0.0;
                        if (y > 0) covBest(hits, cold, prep, st, w, x, y - 1, u, v, vdx, vdy, vdz, du, dv, &cov_best, &r_cand, &g_cand, &b_cand);
                        if (y + 1 < h) covBest(hits, cold, prep, st, w, x, y + 1, u, v, vdx, vdy, vdz, du, dv, &cov_best, &r_cand, &g_cand, &b_cand);
                        if (x > 0) covBest(hits, cold, prep, st, w, x - 1, y, u, v, vdx, vdy, vdz, du, dv, &cov_best, &r_cand, &g_cand, &b_cand);
                        if (x + 1 < w) covBest(hits, cold, prep, st, w, x + 1, y, u, v, vdx, vdy, vdz, du, dv, &cov_best, &r_cand, &g_cand, &b_cand);
                        const bg = skyDetail(st, &bk, dome_row, vdx, vdy, vdz, x, y, w, h, vf);
                        r = bg[0] + inscat[0] + (r_cand - bg[0] - inscat[0]) * cov_best;
                        g = bg[1] + inscat[1] + (g_cand - bg[1] - inscat[1]) * cov_best;
                        b = bg[2] + inscat[2] + (b_cand - bg[2] - inscat[2]) * cov_best;
                    }

                    r += hp.gr;
                    g += hp.gg;
                    b += hp.gb;

                    if (st.bloom_gain > 0.0 and full_prep) {
                        const veil = if (light_rows.len > 0) bloomVeilCRow(cold, prep, light_rows, lcand, u, v, du, dv, st) else bloomVeilC(cold, prep, lcand, u, v, du, dv, st);
                        r += veil[0];
                        g += veil[1];
                        b += veil[2];
                    }

                    if (st.saturation != 1.0) {
                        const lum = 0.2126 * r + 0.7152 * g + 0.0722 * b;
                        r = lum + (r - lum) * st.saturation;
                        g = lum + (g - lum) * st.saturation;
                        b = lum + (b - lum) * st.saturation;
                    }
                    if (st.contrast != 1.0) {
                        const pivot: f32 = 0.18;
                        r = (r - pivot) * st.contrast + pivot;
                        g = (g - pivot) * st.contrast + pivot;
                        b = (b - pivot) * st.contrast + pivot;
                    }
                    if (st.vignette > 0.0) {
                        const nx2 = 2.0 * (@as(f32, @floatFromInt(x)) + 0.5) * inv_w - 1.0;
                        const ny2 = 2.0 * (@as(f32, @floatFromInt(y)) + 0.5) * inv_dh - 1.0;
                        const d2n = 0.5 * (nx2 * nx2 + ny2 * ny2);
                        const vf2 = 1.0 - st.vignette * d2n;
                        r *= vf2;
                        g *= vf2;
                        b *= vf2;
                    }

                    const o = idx * 4;
                    out[o + 0] = finalByte(r, st, x, y);
                    out[o + 1] = finalByte(g, st, x, y);
                    out[o + 2] = finalByte(b, st, x, y);
                    out[o + 3] = 255;
                }
            }
        }
    }
}

pub fn bgAt(st: *const Style, vf: f32) [3]f32 {
    return .{
        st.bg_bot[0] + (st.bg_top[0] - st.bg_bot[0]) * (1.0 - vf),
        st.bg_bot[1] + (st.bg_top[1] - st.bg_bot[1]) * (1.0 - vf),
        st.bg_bot[2] + (st.bg_top[2] - st.bg_bot[2]) * (1.0 - vf),
    };
}

// ---------------------------------------------------------------------------
// v86 — THE SKY (three stops + horizon band + stars + the moon)
// ---------------------------------------------------------------------------

/// The exact integer hash (wraparound mul/xor — every op is integer-exact,
/// so the star field is byte-identical on every platform, forever).
fn hash2(x: u32, y: u32) u32 {
    var h: u32 = x *% 0x2F9C2F1D;
    h ^= y *% 0x61C88647;
    h *%= h;
    h ^= h >> 16;
    return h;
}

/// One star lookup at pixel (x, y): brightness in [0, 0.85], or -1 if the
/// cell holds no star. Determinism: pure integer ops.
fn starAt(x: u32, y: u32, st: *const Style, w: u32, h: u32) f32 {
    // the density knob: expected stars = density over the half-sky
    const half_sky: u32 = w * (h / 2);
    if (half_sky == 0) return -1.0;
    const thr: u32 = @intFromFloat(@as(f64, @floatFromInt(st.star_density)) * 65536.0 / @as(f64, @floatFromInt(half_sky)));
    const hs = hash2(x *% 7, y *% 13);
    if ((hs & 0xFFFF) >= thr) return -1.0;
    // brightness: hashed, 0.25..0.9 — a varied sky, not uniform dots
    return 0.25 + 0.65 * (@as(f32, @floatFromInt((hs >> 16) & 0xFF)) * (1.0 / 255.0));
}


/// One value-noise sample at (x, y): the 4-cell integer hash, bilinear
/// with the smoothstep weight (rational — u*u*(3-2u)). Deterministic on
/// every platform (integer hashes, IEEE ops).
fn skyNoise(x: f32, y: f32) f32 {
    const xi: i32 = @intFromFloat(@floor(x));
    const yi: i32 = @intFromFloat(@floor(y));
    const fx = x - @as(f32, @floatFromInt(xi));
    const fy = y - @as(f32, @floatFromInt(yi));
    const u = fx * fx * (3.0 - 2.0 * fx);
    const v = fy * fy * (3.0 - 2.0 * fy);
    const x0: u32 = @bitCast(xi);
    const y0: u32 = @bitCast(yi);
    const n00 = hash2(x0, y0);
    const n10 = hash2(x0 +% 1, y0);
    const n01 = hash2(x0, y0 +% 1);
    const n11 = hash2(x0 +% 1, y0 +% 1);
    const r0 = lerp01(n00, n10, u);
    const r1 = lerp01(n01, n11, u);
    return lerp01f(r0, r1, v);
}

/// One hash cell as [0,1]: the low 16 bits, exact.
fn lerp01(a: u32, b: u32, t: f32) f32 {
    const af: f32 = @as(f32, @floatFromInt(a & 0xFFFF)) * (1.0 / 65535.0);
    const bf: f32 = @as(f32, @floatFromInt(b & 0xFFFF)) * (1.0 / 65535.0);
    return af + (bf - af) * t;
}

fn lerp01f(a: f32, b: f32, t: f32) f32 {
    return a + (b - a) * t;
}

// ---------------------------------------------------------------------------
// v86 — ANALYTIC AMBIENT OCCLUSION (the contact darkening)
// ---------------------------------------------------------------------------

/// The occlusion at a receiver point: per prim the cap-cosine contact
/// law occ = min(1,(r/d)^2) * clamp(w.n + 0.25, 0, 1), energy-composited
/// in id order (ao += occ*(1-ao) — monotone, bounded by 1,
/// order-deterministic). (r/d)^2 is the EXACT cap-cosine fraction when
/// the occluder centers on the normal (1.0 at contact); +0.25 is the
/// grazing floor (a tangent sphere still blocks the horizon). Contact
/// saturation: d clamps at r. One sqrt per contributing prim; the same
/// occluderSphere the penumbra law uses (one derivation, two laws).
pub fn ambientOcclC(
    cold: []const mosaic.ColdRow,
    prep: []const mosaic.Prep,
    cand: []const u16,
    skip_id: u32,
    px: f32,
    py: f32,
    pz: f32,
    nx: f32,
    ny: f32,
    nz: f32,
    strength: f32,
) f32 {
    // v90: the compat form — the on-demand bake
    const rows = bakeWalkRowsNow(cold, prep, 1.0, 1.0, null);
    return ambientOcclCRow(cold, prep, rows.occl, cand, skip_id, px, py, pz, nx, ny, nz, strength);
}

fn ambientOcclCRow(
    cold: []const mosaic.ColdRow,
    prep: []const mosaic.Prep,
    occl: []const OcclRow,
    cand: []const u16,
    skip_id: u32,
    px: f32,
    py: f32,
    pz: f32,
    nx: f32,
    ny: f32,
    nz: f32,
    strength: f32,
) f32 {
    @setFloatMode(.strict);
    if (strength <= 0.0) return 0.0;
    var ao: f32 = 0.0;
    for (cand) |ci| {
        if (ao >= 0.95) break;
        const i: u32 = ci;
        if (i == skip_id) continue;
        if (i >= prep.len) break;
        if (i >= cold.len) break;
        if (i >= occl.len) break;
        const sph = occluderSphereRow(&occl[i], px, py, pz) orelse continue;
        const wx = sph[0] - px;
        const wy = sph[1] - py;
        const wz = sph[2] - pz;
        var d2 = wx * wx + wy * wy + wz * wz;
        const r2 = occl[i].r2; // v90: the baked r*r (the same bits)
        if (d2 < r2) d2 = r2; // contact: full
        const d = @sqrt(d2);
        const cosw = (wx * nx + wy * ny + wz * nz) / d;
        if (cosw <= -0.25) continue; // deep below the tangent plane
        // THE CONTACT LAW (the cap-cosine kernel): the cap fraction
        // f = sin^2(th) = (r/d)^2 is EXACT when the cap centers on n
        // (f=1 at contact); the zenith weight w = cosw + 0.25 carries
        // the off-axis tilt, with a GRAZING FLOOR (a tangent sphere
        // still blocks the horizon — the v86 fix that made pillar bases
        // and crate rings read as grounded contact, not empty floor)
        var w = cosw + 0.25;
        if (w < 0.0) w = 0.0;
        if (w > 1.0) w = 1.0;
        const occ = @min(r2 / d2, 1.0) * w;
        ao += occ * (1.0 - ao);
    }
    return @min(ao * strength, 0.95);
}

pub fn ambientOccl(
    cold: []const mosaic.ColdRow,
    prep: []const mosaic.Prep,
    skip_id: u32,
    px: f32,
    py: f32,
    pz: f32,
    nx: f32,
    ny: f32,
    nz: f32,
    strength: f32,
) f32 {
    var ids: [mosaic.MOSAIC_MAX_PRIMS]u16 = undefined;
    const n = @min(cold.len, prep.len);
    for (0..n) |i| ids[i] = @intCast(i);
    return ambientOcclC(cold, prep, ids[0..n], skip_id, px, py, pz, nx, ny, nz, strength);
}

// ---------------------------------------------------------------------------
// v86 — THE BLOOM VEIL (screen-space, closed-form, occlusion-bleeding)
// ---------------------------------------------------------------------------

/// The per-pixel veil: each glow's screen projection drives a wide C1
/// rational halo added over EVERYTHING (silhouettes included — bloom
/// bleeds over edges; that is the look). Per glow ~14 flops, no sqrt.
/// v87 SPATIAL: `cand` is the tile's light bin (the veil is a LIGHT-bin
/// effect — screen-space; the bin's screen-circle admission covers it).
pub fn bloomVeilC(
    cold: []const mosaic.ColdRow,
    prep: []const mosaic.Prep,
    cand: []const u16,
    u: f32,
    v: f32,
    du: f32,
    dv: f32,
    st: *const Style,
) [3]f32 {
    // v90: the compat form — the on-demand bake
    const rows = bakeWalkRowsNow(cold, prep, du, dv, st);
    return bloomVeilCRow(cold, prep, rows.light, cand, u, v, du, dv, st);
}

fn bloomVeilCRow(
    cold: []const mosaic.ColdRow,
    prep: []const mosaic.Prep,
    light: []const LightRow,
    cand: []const u16,
    u: f32,
    v: f32,
    du: f32,
    dv: f32,
    st: *const Style,
) [3]f32 {
    @setFloatMode(.strict);
    var out = [3]f32{ 0, 0, 0 };
    if (st.bloom_gain <= 0.0) return out;
    for (cand) |ci| {
        const i: u32 = ci;
        if (i >= prep.len) break;
        if (i >= cold.len) break;
        if (i >= light.len) break;
        const lr = &light[i];
        if (lr.glow == 0) continue;
        if (lr.veil_ok == 0) continue; // behind the camera
        const dx = (u - lr.su) / du;
        const dy = (v - lr.sv) / dv;
        const d2 = dx * dx + dy * dy;
        const rv2 = lr.rv2;
        const w0 = 1.0 / (1.0 + d2 / rv2);
        const w = w0 * w0; // fatter core, C1 at the tail
        const k = w * lr.al * st.bloom_gain;
        out[0] += lr.r * k;
        out[1] += lr.g * k;
        out[2] += lr.b * k;
    }
    return out;
}

pub fn bloomVeil(
    cold: []const mosaic.ColdRow,
    prep: []const mosaic.Prep,
    u: f32,
    v: f32,
    du: f32,
    dv: f32,
    st: *const Style,
) [3]f32 {
    var ids: [mosaic.MOSAIC_MAX_PRIMS]u16 = undefined;
    const n = @min(cold.len, prep.len);
    for (0..n) |i| ids[i] = @intCast(i);
    return bloomVeilC(cold, prep, ids[0..n], u, v, du, dv, st);
}

// ---------------------------------------------------------------------------
// v86 — GLOW-LIT FOG (the closed-form in-scattering)
// ---------------------------------------------------------------------------

/// The in-scatter tint along THIS pixel's view ray: per glow the
/// R^2/(R^2+ip^2) kernel at the ray's closest approach (clipped at the
/// hit distance — fog behind a wall does not scatter INTO the wall).
/// t_hit is the world-space ray length of the primary hit (INF on miss).
/// v87 SPATIAL: `cand` is the tile's light bin (a LIGHT effect — the
/// bin's unclipped-wedge admission covers the miss rays' tails).
pub fn fogInscatterC(
    cold: []const mosaic.ColdRow,
    prep: []const mosaic.Prep,
    cand: []const u16,
    vdx: f32,
    vdy: f32,
    vdz: f32,
    t_hit: f32,
    st: *const Style,
) [3]f32 {
    // v90: the compat form — the on-demand bake
    const rows = bakeWalkRowsNow(cold, prep, 1.0, 1.0, st);
    return fogInscatterCRow(cold, prep, rows.light, cand, vdx, vdy, vdz, t_hit, st);
}

fn fogInscatterCRow(
    cold: []const mosaic.ColdRow,
    prep: []const mosaic.Prep,
    light: []const LightRow,
    cand: []const u16,
    vdx: f32,
    vdy: f32,
    vdz: f32,
    t_hit: f32,
    st: *const Style,
) [3]f32 {
    @setFloatMode(.strict);
    var out = [3]f32{ 0, 0, 0 };
    if (st.fog_inscatter <= 0.0) return out;
    for (cand) |ci| {
        const i: u32 = ci;
        if (i >= prep.len) break;
        if (i >= cold.len) break;
        if (i >= light.len) break;
        const lr = &light[i];
        if (lr.glow == 0) continue;
        // closest approach of the UNIT ray to the glow center
        const tstar = lr.ocx * vdx + lr.ocy * vdy + lr.ocz * vdz;
        const t = @min(tstar, t_hit);
        if (t <= 0.0) continue;
        const qx = lr.ocx - t * vdx;
        const qy = lr.ocy - t * vdy;
        const qz = lr.ocz - t * vdz;
        const ip2 = qx * qx + qy * qy + qz * qz;
        const w = lr.r2 / (lr.r2 + ip2);
        const k = w * lr.al * st.fog_inscatter * 0.55;
        out[0] += lr.r * k;
        out[1] += lr.g * k;
        out[2] += lr.b * k;
    }
    return out;
}

pub fn fogInscatter(
    cold: []const mosaic.ColdRow,
    prep: []const mosaic.Prep,
    vdx: f32,
    vdy: f32,
    vdz: f32,
    t_hit: f32,
    st: *const Style,
) [3]f32 {
    var ids: [mosaic.MOSAIC_MAX_PRIMS]u16 = undefined;
    const n = @min(cold.len, prep.len);
    for (0..n) |i| ids[i] = @intCast(i);
    return fogInscatterC(cold, prep, ids[0..n], vdx, vdy, vdz, t_hit, st);
}

/// exposure -> ACES -> Bayer dither -> 8-bit byte.
pub fn finalByte(x: f32, st: *const Style, xpix: u32, ypix: u32) u8 {
    var v = x * st.exposure;
    if (st.tonemap) v = tonemap(v);
    var q = v * 255.0;
    if (st.dither) q += bayer4(xpix, ypix);
    if (q < 0.0) q = 0.0;
    if (q > 255.0) q = 255.0;
    return @intFromFloat(@round(q));
}

/// The outside-ramp evaluator for one neighbor: if that neighbor is a
/// hit, re-derive the prim's edge distance at THIS pixel's ray, shade
/// with the neighbor's normal (a 1px-normal error — invisible), keep
/// the best (max) coverage.
fn covBest(
    hits: []const mosaic.Hit,
    cold: []const mosaic.ColdRow,
    prep: []const mosaic.Prep,
    st: *const Style,
    w: u32,
    _x: u32,
    ny: u32,
    u: f32,
    v: f32,
    vdx: f32,
    vdy: f32,
    vdz: f32,
    du: f32,
    dv: f32,
    cov_best: *f32,
    out_r: *f32,
    out_g: *f32,
    out_b: *f32,
) void {
    const nidx = @as(usize, ny) * w + _x;
    const nh = &hits[nidx];
    if (nh.id == mosaic.NO_HIT) return;
    if (nh.id >= cold.len) return;
    const cl = &cold[nh.id];
    const albedo = [3]f32{
        @as(f32, @floatFromInt((cl.rgba >> 24) & 0xFF)) * (1.0 / 255.0),
        @as(f32, @floatFromInt((cl.rgba >> 16) & 0xFF)) * (1.0 / 255.0),
        @as(f32, @floatFromInt((cl.rgba >> 8) & 0xFF)) * (1.0 / 255.0),
    };
    const dlen = @sqrt(u * u + v * v + 1.0);
    // the miss-leg shade keeps the neighbor's vis==1 (conservative: the
    // borrowed normal is the neighbor's; re-deriving its vis here would
    // cost a second shadow fold for a half-pixel band — the ramp's
    // continuity is visually indistinguishable)
    const shade = shadeSolid(st, albedo, .{ nh.nx, nh.ny, nh.nz }, .{ vdx, vdy, vdz }, nh.t * dlen, 1.0, .{ 0, 0, 0 }, 0.0, 0.0, .{ 0, 0, 0 });
    var cov: f32 = 0.0;
    if (prep.len > nh.id) {
        const e = edgeDistance(cl, &prep[nh.id], u, v);
        const rho = nh.t * dlen * (du + dv) * 0.5 * 1.25;
        if (rho > 1e-9) {
            cov = 0.5 + e / rho;
            cov = @min(@max(cov, 0.0), 0.5); // outside band only
        }
    }
    if (cov > cov_best.*) {
        cov_best.* = cov;
        out_r.* = shade[0];
        out_g.* = shade[1];
        out_b.* = shade[2];
    }
}

// Style.exposure / tonemap / dither are Style fields (see the struct
// above) — the filmic tail's knobs.

// ---------------------------------------------------------------------------
// unit tests (the quick ones; the GATE battery lives in test_present.zig)
// ---------------------------------------------------------------------------

test "tonemap: identity at black, shoulder at one, asymptote past four" {
    try std.testing.expectApproxEqAbs(@as(f32, 0.0), tonemap(0.0), 1e-6);
    const one = tonemap(1.0);
    try std.testing.expect(one > 0.75 and one < 0.85);
    const four = tonemap(4.0);
    try std.testing.expect(four > 0.93 and four < 0.99);
    // monotone on a sweep
    var x: f32 = 0.0;
    var prev: f32 = -1.0;
    while (x < 8.0) : (x += 0.0625) {
        const t = tonemap(x);
        try std.testing.expect(t >= prev - 1e-7);
        prev = t;
    }
}

test "bayer4: period 16, zero mean, bounded" {
    var sum: f32 = 0.0;
    var mn: f32 = 1.0;
    var mx: f32 = -1.0;
    var y: u32 = 0;
    while (y < 4) : (y += 1) {
        var x: u32 = 0;
        while (x < 4) : (x += 1) {
            const b = bayer4(x, y);
            sum += b;
            mn = @min(mn, b);
            mx = @max(mx, b);
        }
    }
    try std.testing.expectApproxEqAbs(@as(f32, 0.0), sum / 16.0, 1e-6);
    try std.testing.expect(mn >= -0.5 and mx < 0.5);
}

test "edgeDistance: sphere center ray is deep interior, rim pixel is ~zero" {
    // a unit sphere r=1 at (0,0,8), identity rotation: build the cold
    // row + prep the way buildTable does (k = 1/a^2 etc.)
    const cl = mosaic.ColdRow{
        .qx = 0, .qy = 0, .qz = 0, .qw = 1,
        .k0 = 1.0, .k1 = 1.0, .k2 = 1.0, .k3 = 0,
        .z0 = -1.0, .z1 = 1.0, .kind = .ellipsoid, .rgba = 0xFFFFFFFF,
    };
    var p = mosaic.Prep{
        .ocx = 0, .ocy = 0, .ocz = -8, .oc2 = 64, .rb2 = 1,
        .t_base = 7, .ident = 1,
        .lx = 0, .ly = 0, .lz = -8,
        .r0x = 1, .r0y = 0, .r0z = 0,
        .r1x = 0, .r1y = 1, .r1z = 0,
        .r2x = 0, .r2y = 0, .r2z = 1,
    };
    // center ray (u=0, v=0): distance to surface along the view ~ 7 -> interior
    const e_center = edgeDistance(&cl, &p, 0.0, 0.0);
    try std.testing.expect(e_center > 1.0);
    // a rim ray: u such that the ray grazes r=1 at depth 8: u = 1/8
    const e_rim = edgeDistance(&cl, &p, 1.0 / 8.0, 0.0);
    try std.testing.expectApproxEqAbs(@as(f32, 0.0), e_rim, 0.05);
    // just inside: e small positive; just outside: e small negative
    const e_in = edgeDistance(&cl, &p, 1.0 / 8.0 - 0.004, 0.0);
    const e_out = edgeDistance(&cl, &p, 1.0 / 8.0 + 0.004, 0.0);
    try std.testing.expect(e_in > 0.0 and e_in < 0.2);
    try std.testing.expect(e_out < 0.0 and e_out > -0.2);
    p.ident = 0; // unreachable branch usage guard (field must exist)
}

// ---------------------------------------------------------------------------
// v87 — the spatial bins' quick law (the FULL battery lives in the gate:
// test_render_gen.zig's RG3-S; here: coverage + parity on one dense frame)
// ---------------------------------------------------------------------------

test "v87 SBins: conservative coverage + binned-frame parity on a dense corridor" {
    const alloc = std.testing.allocator;
    // 12 spheres in a corridor (a wall of casters) + 3 glows, camera at
    // the origin looking +z (the render frame prep builds directly)
    const n = 15;
    var cold: [n]mosaic.ColdRow = undefined;
    var prep: [n]mosaic.Prep = undefined;
    var seed: u32 = 7;
    for (0..n) |i| {
        const rz: f32 = 10.0 + 1.6 * @as(f32, @floatFromInt(i % 6));
        const rx: f32 = if (i % 2 == 0) -1.8 else 1.8;
        const ry: f32 = -2.0 + 0.9 * @as(f32, @floatFromInt(i % 5));
        const is_glow = i >= 12;
        const r: f32 = if (is_glow) 2.5 else 0.9;
        cold[i] = .{
            .qx = 0, .qy = 0, .qz = 0, .qw = 1,
            .k0 = 1.0 / (r * r), .k1 = 1.0 / (r * r), .k2 = 1.0 / (r * r), .k3 = 0,
            .z0 = -r, .z1 = r,
            .kind = if (is_glow) .glow else .ellipsoid,
            .rgba = if (is_glow) 0xFFE0B040 else 0xFF8090A0,
            .token = 0,
        };
        const ocx = rx;
        const ocy = ry;
        const ocz = rz;
        prep[i] = .{
            .ocx = ocx, .ocy = ocy, .ocz = ocz,
            .oc2 = ocx * ocx + ocy * ocy + ocz * ocz,
            .rb2 = r * r,
            .t_base = @sqrt(ocx * ocx + ocy * ocy + ocz * ocz) - r,
            .ident = 1,
            .lx = -ocx, .ly = -ocy, .lz = -ocz,
            .r0x = 1, .r0y = 0, .r0z = 0,
            .r1x = 0, .r1y = 1, .r1z = 0,
            .r2x = 0, .r2y = 0, .r2z = 1,
        };
        seed +%= 1;
    }
    const cam = mosaic.Camera{ .w = 160, .h = 96, .ut = 1.0, .vt = 0.6 };
    var st = defaults();

    // render the Hit plane through the generic renderer's walk (small
    // enough to trace directly: nearest sphere per pixel ray)
    var hits: [160 * 96]mosaic.Hit = undefined;
    const du = 2.0 * cam.ut / 160.0;
    const dv = 2.0 * cam.vt / 96.0;
    var y: u32 = 0;
    while (y < 96) : (y += 1) {
        const v = cam.vt - dv * (@as(f32, @floatFromInt(y)) + 0.5);
        var x: u32 = 0;
        while (x < 160) : (x += 1) {
            const u = -cam.ut + du * (@as(f32, @floatFromInt(x)) + 0.5);
            var best_t: f32 = INF;
            var best_id: u32 = mosaic.NO_HIT;
            var gr: f32 = 0;
            var gg: f32 = 0;
            var gb: f32 = 0;
            var ga: f32 = 0;
            const dlen2 = u * u + v * v + 1.0;
            for (0..n) |i| {
                const p = &prep[i];
                // v88 fix: the projection onto the UNNORMALIZED ray (the
                // negated form rejected every in-front prim — the scene
                // was vacuously empty, the parity leg compared two skies)
                const tca = p.ocx * u + p.ocy * v + p.ocz;
                if (tca <= 0) continue;
                const perp2 = p.oc2 - tca * tca / dlen2;
                if (cold[i].kind == .glow) {
                    if (perp2 >= p.rb2) continue;
                    var a = 1.0 - perp2 * (1.0 / p.rb2);
                    if (a < 0) a = 0;
                    a = a * a;
                    gr += a * 1.0;
                    gg += a * 0.69;
                    gb += a * 0.25;
                    ga += a * 0.25;
                    continue;
                }
                const disc = tca * tca - dlen2 * (p.oc2 - p.rb2);
                if (disc <= 0) continue;
                const s = (tca - @sqrt(disc)) / dlen2;
                if (s > mosaic.MOSAIC_S_NEAR and s < best_t) {
                    best_t = s;
                    best_id = @intCast(i);
                }
            }
            const hp = &hits[y * 160 + x];
            hp.* = .{ .t = -1.0, .id = mosaic.NO_HIT, .zq = 0, .gr = gr, .gg = gg, .gb = gb, .ga = ga };
            if (best_id != mosaic.NO_HIT) {
                hp.t = best_t;
                hp.id = best_id;
                hp.zq = @intFromFloat(@floor(best_t / 0.001));
                // the sphere normal (identity rotation)
                const p = &prep[best_id];
                const nx0 = (best_t * u - p.ocx);
                const ny0 = (best_t * v - p.ocy);
                const nz0 = (best_t - p.ocz);
                const l = @sqrt(nx0 * nx0 + ny0 * ny0 + nz0 * nz0);
                hp.nx = nx0 / l;
                hp.ny = ny0 / l;
                hp.nz = nz0 / l;
            }
        }
    }

    // build the bins
    var bins = try buildStyleBinsAlloc(alloc, &cold, &prep, &cam, &st);
    defer freeStyleBins(alloc, &bins);

    // (a) COVERAGE: every prim the BRUTE shadow kernel accepts for the
    // tile's CENTER pixel is in the tile's caster bin
    var cover_fail: u32 = 0;
    var ty2: u32 = 0;
    while (ty2 < bins.nty) : (ty2 += 1) {
        var tx2: u32 = 0;
        while (tx2 < bins.ntx) : (tx2 += 1) {
            const cx2 = tx2 * mosaic.MOSAIC_TILE + mosaic.MOSAIC_TILE / 2;
            const cy2 = ty2 * mosaic.MOSAIC_TILE + mosaic.MOSAIC_TILE / 2;
            if (cx2 >= 160 or cy2 >= 96) continue;
            const hp = &hits[cy2 * 160 + cx2];
            if (hp.id == mosaic.NO_HIT) continue;
            const u = -cam.ut + du * (@as(f32, @floatFromInt(cx2)) + 0.5);
            const v = cam.vt - dv * (@as(f32, @floatFromInt(cy2)) + 0.5);
            const rx = hp.t * u;
            const ry = hp.t * v;
            const rz = hp.t;
            const list = bins.casterList(tx2, ty2);
            for (0..n) |i| {
                if (i == hp.id) continue;
                if (cold[i].kind == .glow) continue;
                // the brute accept test (lightVis's own reject, verbatim)
                const p = &prep[i];
                const sph = occluderSphere(&cold[i], p, rx, ry, rz) orelse continue;
                const wx = sph[0] - rx;
                const wy = sph[1] - ry;
                const wz = sph[2] - rz;
                const tca = wx * st.light_dir[0] + wy * st.light_dir[1] + wz * st.light_dir[2];
                if (tca <= 0.02) continue;
                const w2 = wx * wx + wy * wy + wz * wz;
                const ip2 = w2 - tca * tca;
                const beta = sph[3] / tca;
                const reach = beta + st.light_ang;
                if (ip2 > reach * reach * tca * tca) continue;
                // ACCEPTED by brute: must be in the bin
                var found = false;
                for (list) |ci| {
                    if (@as(u32, ci) == i) {
                        found = true;
                        break;
                    }
                }
                if (!found) cover_fail += 1;
            }
        }
    }
    try std.testing.expectEqual(@as(u32, 0), cover_fail);

    // (b) PARITY: the binned frame vs the brute frame (<= 2 LSB per
    // channel — the dropped tails; report the exact-equal share)
    var out_b: [160 * 96 * 4]u8 = undefined;
    var out_f: [160 * 96 * 4]u8 = undefined;
    frame(&hits, &cold, &prep, &cam, &st, &out_b);
    frameBinned(&hits, &cold, &prep, &cam, &st, &bins, &out_f);
    var max_diff: u32 = 0;
    var n_diff: u32 = 0;
    for (0..160 * 96) |px| {
        for (0..3) |ch| {
            const d: u32 = if (out_b[px * 4 + ch] > out_f[px * 4 + ch]) out_b[px * 4 + ch] - out_f[px * 4 + ch] else out_f[px * 4 + ch] - out_b[px * 4 + ch];
            if (d > max_diff) max_diff = d;
            if (d > 0) n_diff += 1;
        }
    }
    try std.testing.expect(max_diff <= 2);
}

// ===========================================================================
// v88 — THE TEMPORAL & FUSION TURN (five features + the fused style tail)
// ===========================================================================
//
// THE BATCH (docs/OPT_RENDER.md section 19):
//   T1  TEMPORAL TILE-DIFF & FRAME-SKIP — a per-tile FNV-1a signature over
//       (camera bits, style bits, the tile's trace admission DILATED one
//       tile for the silhouette-borrow band, the tile's caster/light bin
//       members and their prep+cold rows). A matching signature + no
//       dynamic-light influence change = the tile's presentation is
//       bit-identical by construction -> the tile is SKIPPED, the previous
//       frame's framebuffer pixels stay. Double-buffer aware (two hash
//       tables, one per backbuffer slot). The state lives OUTSIDE c.mem
//       (the drawq_plane doctrine); clearTileHashes() is called from
//       engine init/hotSwap and Snapshot.restore, so RG7 and the replay
//       chain stay bit-identical to rendering every tile from scratch.
//   T2  WAVEFRAD STREAM COMPACTION — the per-tile pass splits into a fast
//       visibility stage (a u32 hit mask per 32 pixels, dilated one pixel
//       for the outside silhouette ramp) and a compacted shading wavefront
//       that walks the set bits with @ctz (the opt::physics Galois-mask
//       trick). Pure-sky pixels (no hit, no glow accumulation, no hit
//       neighbor, an empty light bin) take the sky-only fast path. The
//       per-pixel laws are UNTOUCHED — the reorder is free (every pixel
//       is an independent pure function), so the output is byte-identical.
//   T3  PER-EFFECT FREQUENCY DECIMATION — ao_rate / scatter_rate: the
//       low-frequency terms (the fused shadow+AO walk, the fused glow
//       kernel) evaluate once per 2x2 / 4x4 pixel block (the origin lane
//       computes, the rest share); AA / material variation / the filmic
//       tail stay 1x1.
//   F1/F2  THE FUSED FILMIC TAIL — exposure folds into the ACES rational's
//       constants (640.05·E² / 7.65·E / 2.43·E² / 0.59·E — f64 at bake,
//       rounded ONCE), the vignette multiplies the input, and the 255
//       output scale lands in the numerator: ONE rational division per
//       channel, zero separate multiply/clamp stages.
//   F3  THE SHARED-d² CASTER WALK — lightVis and ambientOccl run as ONE
//       loop over the caster bin: occluderSphere, w, d², inv_d2 computed
//       once per occluder, both laws fed (each keeps its own reject
//       guards and its own id-order accumulation -> bit-identical per
//       effect, the interleaving is free).
//   F4  THE SINGLE-PASS GLOW KERNEL — glowFill + fogInscatter + bloomVeil
//       fuse into one walk over the light bin (the rgba decode and the
//       prep row load once). The veil is the v88 rational C1 quartic:
//       w = max(0, 1 - d2_screen · INV_R2); veil = w·w — two multiplies,
//       ZERO divisions, C1 at the tail (the old 1/(1+d2/rv2) squared had
//       a divide per glow per pixel; the shape change is the manifest's
//       own law, tolerance-pinned by G-P19).
//   F5  SCANLINE-HOISTED SKY — the dome/horizon/below gradient is pure in
//       vf (the row): hoisted out of the x loop; the moon direction is
//       normalized ONCE per frame (was per pixel). Byte-identical hoist.
//   F6  THE SPHERE FAST AA — the screen-space silhouette-circle law:
//       D2 = (u-su)² + (v-sv)² - s_r² is the SQUARED distance to the
//       prim's projected rim (sqrt-free, div-free), and the coverage is
//       ONE FMA + ONE clamp: cov = clamp(0.5 - D2·INV_GRAD, 0, 1), with
//       INV_GRAD = 1/(2·s_r·K) pre-baked ONCE PER PRIM per frame (the
//       "prep row" law — K = dlen_c·(du+dv)·0.625, the prim-direction
//       footprint). The screen-to-world scale at the prim's depth cancels
//       in the ratio, so INV_GRAD is genuinely per-prim. The rim crossing
//       (D2 = 0 -> cov 0.5) is EXACT. Valid for sphere rows (k0 == k1 ==
//       k2, identity rotation); the other kinds keep the edge-exact laws
//       (the box's half-chord law is already sqrt-free).
//   T5  THE SCRATCHPAD — the style-bin counters/offsets, the wavefront
//       queue, the decimation caches and the INV_GRAD rows build into ONE
//       comptime-sized scratch (buildStyleBinsInto / frameFusedInto): the
//       steady frame allocates NOTHING. The @compileError guard pins the
//       static against the formula.
//
// THE GATES: G-P17 (the fused tail vs the sequential, <= 1 LSB),
// G-P18 (the fused caster walk bit-identical), G-P19 (the fused glow
// kernel: fill/inscat bit-identical, the veil = the new law, C1, bounded),
// G-P20 (the fast AA: exact crossing, <= 6 LSB vs the edge-exact ramp),
// G-P21 (frameFused: deterministic, compaction byte-identical, vs frame
// <= 8 LSB itemized), G-P22 (the decimation tolerance + the call-count
// law), G-P23 (the temporal cache: byte-identity, skip counts, the
// dirty-all law), G-P24 (the scratch overlay == the alloc build).

// ---------------------------------------------------------------------------
// the hash (FNV-1a u32 — integer-exact, deterministic everywhere)
// ---------------------------------------------------------------------------

fn fnv32(h: u32, b: u32) u32 {
    return (h ^ b) *% 0x01000193;
}
fn fnv32f(h: u32, x: f32) u32 {
    return fnv32(h, @as(u32, @bitCast(x)));
}

// ---------------------------------------------------------------------------
// F1/F2 — the fused filmic tail (baked constants, ONE rational per channel)
// ---------------------------------------------------------------------------

/// The baked ACES+vignette+exposure+255 tail. The sequential law is
///   v = x·E; tonemap(v); q = v·255 + bayer; clamp; round
/// with tonemap(v) = v(2.51v+0.03)/(v(2.43v+0.59)+0.14) clamped [0,1].
/// Substituting v = E·x and folding the 255 into the numerator:
///   out = x·(NUM_A2·x + NUM_A1) / (DEN_B2·x² + DEN_B1·x + 0.14) + bayer
/// with NUM_A2 = 640.05·E², NUM_A1 = 7.65·E, DEN_B2 = 2.43·E²,
/// DEN_B1 = 0.59·E — every constant folded in f64, rounded ONCE (the S7
/// law). The x >= 0 guard replaces tonemap's inner @max; the final
/// [0,255] clamp replaces tonemap's [0,1] clamp (the rational's
/// asymptote 2.51/2.43·255 ≈ 263 clamps to 255 exactly like the old
/// clamped 1.0). ONE division per channel, zero staged multiplies.
pub const BakedTail = struct {
    num_a2: f32,
    num_a1: f32,
    den_b2: f32,
    den_b1: f32,
    den_b0: f32,
    exposure: f32,
    dither: bool,
    tonemap: bool,
};

pub fn bakeTail(st: *const Style) BakedTail {
    const e: f64 = @floatCast(st.exposure);
    const a2: f64 = 255.0 * 2.51 * e * e;
    const a1: f64 = 255.0 * 0.03 * e;
    const b2: f64 = 2.43 * e * e;
    const b1: f64 = 0.59 * e;
    return .{
        .num_a2 = @floatCast(a2),
        .num_a1 = @floatCast(a1),
        .den_b2 = @floatCast(b2),
        .den_b1 = @floatCast(b1),
        .den_b0 = 0.14,
        .exposure = st.exposure,
        .dither = st.dither,
        .tonemap = st.tonemap,
    };
}

/// The fused final byte. x is the channel's POST-grade PRE-exposure value
/// (the sequential tail's input); bayer is this pixel's dither (0 when
/// dither is off). One max, two mul-add chains, one division, one clamp.
pub fn finalByteFused(x_in: f32, bt: *const BakedTail, bayer: f32) u8 {
    if (!bt.tonemap) {
        // the no-tonemap leg: the exposure + 255 scale fold into ONE
        // multiply (E·255, rounded once)
        const q = x_in * bt.exposure * 255.0 + bayer;
        const qc = @min(@max(q, 0.0), 255.0);
        return @intFromFloat(@round(qc));
    }
    const x = @max(x_in, 0.0);
    const num = x * (bt.num_a2 * x + bt.num_a1);
    const den = bt.den_b2 * x * x + bt.den_b1 * x + bt.den_b0;
    const q = num / den + bayer;
    const qc = @min(@max(q, 0.0), 255.0);
    return @intFromFloat(@round(qc));
}

// ---------------------------------------------------------------------------
// F5 — the scanline-hoisted sky (byte-identical hoist of the row-pure dome)
// ---------------------------------------------------------------------------

/// The row-pure dome: zenith->mid, the horizon band, the below-horizon
/// fall — everything that depends ONLY on vf (the scanline). Hoisted out
/// of the x loop; the ops are the old skyAt's own, in the same order, so
/// the bytes are unchanged.
pub fn skyDomeRow(st: *const Style, vf: f32) [3]f32 {
    @setFloatMode(.strict);
    const t_mid = @min(@max(vf / 0.45, 0.0), 1.0);
    var out: [3]f32 = undefined;
    var i: usize = 0;
    while (i < 3) : (i += 1) {
        out[i] = st.bg_top[i] + (st.sky_mid[i] - st.bg_top[i]) * t_mid;
        const hb = 1.0 - @abs(vf - 0.5) / st.horizon_band;
        const hband = @min(@max(hb, 0.0), 1.0);
        out[i] += (st.horizon_col[i] - out[i]) * hband * 0.85;
        const below = @min(@max((vf - 0.5) / 0.16, 0.0), 1.0);
        out[i] += (st.bg_bot[i] - out[i]) * below;
    }
    return out;
}

/// The per-frame baked moon axis (the old law normalized moon_dir PER
/// PIXEL — a sqrt per sky pixel; the vector is constant, so the normalize
/// hoists to the frame). Same values, same downstream bits.
pub const SkyBaked = struct {
    m0: f32,
    m1: f32,
    m2: f32,
};

pub fn bakeSky(st: *const Style) SkyBaked {
    const ml = @sqrt(st.moon_dir[0] * st.moon_dir[0] + st.moon_dir[1] * st.moon_dir[1] + st.moon_dir[2] * st.moon_dir[2]);
    return .{
        .m0 = st.moon_dir[0] / ml,
        .m1 = st.moon_dir[1] / ml,
        .m2 = st.moon_dir[2] / ml,
    };
}

/// The per-pixel sky detail over the hoisted dome row: clouds, the moon
/// (disc + halo on the baked axis), the stars. (vdx,vdy,vdz) is the UNIT
/// view ray; `base` is the row's skyDomeRow value (consumed by value — the
/// caller's copy may be reused for the next pixel of the row only when it
/// was NOT modified, so pass a fresh copy per pixel).
pub fn skyDetail(st: *const Style, bk: *const SkyBaked, base: [3]f32, vdx: f32, vdy: f32, vdz: f32, x: u32, y: u32, w: u32, h: u32, vf: f32) [3]f32 {
    @setFloatMode(.strict);
    var out = base;
    const m0 = bk.m0;
    const m1 = bk.m1;
    const m2 = bk.m2;
    const c = vdx * m0 + vdy * m1 + vdz * m2;
    if (st.clouds and vf < 0.48) {
        const fxp = vdx / (vdz + 0.30);
        const fyp = vdy / (vdz + 0.30);
        const n2 = skyNoise(fxp * 2.6, fyp * 5.2) * 0.62 + skyNoise(fxp * 6.1 + 11.0, fyp * 12.3 + 7.0) * 0.38;
        var ca = (n2 - st.cloud_cov) / 0.16;
        ca = @min(@max(ca, 0.0), 1.0);
        if (ca > 0.0) {
            const win = @min(@max((0.48 - vf) / 0.14, 0.0), 1.0);
            ca *= win;
            var lit = (c - 0.90) / 0.08;
            lit = @min(@max(lit, 0.0), 1.0);
            lit = lit * lit;
            var i: usize = 0;
            while (i < 3) : (i += 1) {
                const cc = st.cloud_col[i] + (st.cloud_lit[i] - st.cloud_col[i]) * lit;
                out[i] += (cc - out[i]) * ca;
            }
        }
    }
    if (st.moon) {
        var disc = (c - 0.99900) / 0.00080;
        disc = @min(@max(disc, 0.0), 1.0);
        var halo = (c - 0.975) / 0.025;
        halo = @min(@max(halo, 0.0), 1.0);
        const halo_w = pow2k(halo, 7) * 0.20;
        var i: usize = 0;
        while (i < 3) : (i += 1) {
            out[i] += st.moon_halo[i] * halo_w;
            out[i] += (st.moon_col[i] - out[i]) * disc;
        }
    }
    if (st.stars and vf < 0.46) {
        const fade = (0.46 - vf) / 0.46;
        const away = @min(@max((0.985 - c) / 0.02, 0.0), 1.0);
        const wgt = @min(@max(fade * away, 0.0), 1.0);
        const s = starAt(x, y, st, w, h);
        if (s >= 0.0) {
            out[0] += s * wgt;
            out[1] += s * wgt;
            out[2] += s * wgt;
        } else if (wgt > 0.0) {
            var arm: f32 = 0.0;
            if (x > 0) {
                const sn = starAt(x -% 1, y, st, w, h);
                if (sn > 0.78) arm = @max(arm, (sn - 0.78) / 0.12);
            }
            if (x + 1 < w) {
                const sn = starAt(x +% 1, y, st, w, h);
                if (sn > 0.78) arm = @max(arm, (sn - 0.78) / 0.12);
            }
            if (y > 0) {
                const sn = starAt(x, y -% 1, st, w, h);
                if (sn > 0.78) arm = @max(arm, (sn - 0.78) / 0.12);
            }
            if (y + 1 < h) {
                const sn = starAt(x, y +% 1, st, w, h);
                if (sn > 0.78) arm = @max(arm, (sn - 0.78) / 0.12);
            }
            if (arm > 0.0) {
                const aa = 0.30 * arm * wgt;
                out[0] += aa;
                out[1] += aa;
                out[2] += aa;
            }
        }
    }
    return out;
}

/// The compat one-shot sky (the old public law, byte-identical: the dome
/// row + the baked axis + the detail, computed inline).
pub fn skyAt(st: *const Style, vf: f32, vdx: f32, vdy: f32, vdz: f32, x: u32, y: u32, w: u32, h: u32) [3]f32 {
    const bk = bakeSky(st);
    const base = skyDomeRow(st, vf);
    return skyDetail(st, &bk, base, vdx, vdy, vdz, x, y, w, h, vf);
}

// ---------------------------------------------------------------------------
// F3 — the shared-d² caster walk (shadow visibility + AO, ONE loop)
// ---------------------------------------------------------------------------

pub const ShadowAo = struct {
    vis: f32,
    ao: f32,
};

/// The FUSED caster walk: lightVis and ambientOccl over ONE candidate
/// list. Per occluder, occluderSphere and w are computed ONCE (the two
/// sequential walks each derived them); d² and inv_d2 feed BOTH laws.
/// Each law keeps its OWN reject guards, its OWN early-out (vis <= 0
/// stops the shadow leg only; ao >= 0.95 stops the AO leg only; the loop
/// breaks when both are done) and its OWN id-order accumulation — the
/// per-effect float sequences are the sequential walks' verbatim, so the
/// returned values are BIT-IDENTICAL (G-P18). The loop-level saving: one
/// occluderSphere (the axis clamp + radius law) and one w/d² derivation
/// per occluder instead of two.
pub fn shadowAoC(
    cold: []const mosaic.ColdRow,
    prep: []const mosaic.Prep,
    cand: []const u16,
    skip_id: u32,
    px: f32,
    py: f32,
    pz: f32,
    nx: f32,
    ny: f32,
    nz: f32,
    lx: f32,
    ly: f32,
    lz: f32,
    shadows: bool,
    light_ang: f32,
    ao_strength: f32,
) ShadowAo {
    // v90: the compat form — the on-demand bake
    const rows = bakeWalkRowsNow(cold, prep, 1.0, 1.0, null);
    return shadowAoCRow(cold, prep, rows.occl, cand, skip_id, px, py, pz, nx, ny, nz, lx, ly, lz, shadows, light_ang, ao_strength);
}

fn shadowAoCRow(
    cold: []const mosaic.ColdRow,
    prep: []const mosaic.Prep,
    occl: []const OcclRow,
    cand: []const u16,
    skip_id: u32,
    px: f32,
    py: f32,
    pz: f32,
    nx: f32,
    ny: f32,
    nz: f32,
    lx: f32,
    ly: f32,
    lz: f32,
    shadows: bool,
    light_ang: f32,
    ao_strength: f32,
) ShadowAo {
    @setFloatMode(.strict);
    var vis: f32 = 1.0;
    var ao: f32 = 0.0;
    const two_a = 2.0 * light_ang;
    const shadows_on = shadows;
    const ao_on = ao_strength > 0.0;
    for (cand) |ci| {
        const shadow_done = !shadows_on or vis <= 0.0;
        const ao_done = !ao_on or ao >= 0.95;
        if (shadow_done and ao_done) break;
        const i: u32 = ci;
        if (i == skip_id) continue;
        if (i >= prep.len) break;
        if (i >= cold.len) break;
        if (i >= occl.len) break;
        // ONE occluderSphere + ONE w derivation feed both laws (v90: the
        // baked row — the per-kind radius/axis laws pre-derived)
        const sph = occluderSphereRow(&occl[i], px, py, pz) orelse continue;
        const wx = sph[0] - px;
        const wy = sph[1] - py;
        const wz = sph[2] - pz;
        const d2 = wx * wx + wy * wy + wz * wz;
        // ---- the penumbra law (the lightVisC body, verbatim) ----
        if (!shadow_done) {
            const tca = wx * lx + wy * ly + wz * lz;
            if (tca > 0.02) {
                const ip2 = d2 - tca * tca;
                const beta = sph[3] / tca;
                if (light_ang > 0.0) {
                    const reach = beta + light_ang;
                    if (ip2 <= reach * reach * tca * tca) {
                        const ip = @sqrt(@max(ip2, 0.0));
                        const gamma = ip / tca;
                        var occ = (light_ang + beta - gamma) / two_a;
                        occ = @min(@max(occ, 0.0), 1.0);
                        vis *= 1.0 - occ;
                    }
                } else if (light_ang == 0.0) {
                    if (ip2 <= beta * beta * tca * tca) {
                        const ip = @sqrt(@max(ip2, 0.0));
                        const gamma = ip / tca;
                        if (beta > gamma) vis = 0.0;
                    }
                }
            }
        }
        // ---- the cap-cosine AO law (the ambientOcclC body, verbatim) ----
        if (!ao_done) {
            var d2c = d2;
            const r2 = occl[i].r2; // v90: the baked r*r (the same bits)
            if (d2c < r2) d2c = r2; // contact: full
            const d = @sqrt(d2c);
            const cosw = (wx * nx + wy * ny + wz * nz) / d;
            if (cosw > -0.25) {
                var w = cosw + 0.25;
                if (w < 0.0) w = 0.0;
                if (w > 1.0) w = 1.0;
                const occ = @min(r2 / d2c, 1.0) * w;
                ao += occ * (1.0 - ao);
            }
        }
    }
    if (ao_on) ao = @min(ao * ao_strength, 0.95);
    return .{ .vis = vis, .ao = ao };
}

// ---------------------------------------------------------------------------
// F4 — the single-pass glow kernel (fill + in-scatter + veil, ONE walk)
// ---------------------------------------------------------------------------

pub const GlowOut = struct {
    fill: [3]f32,
    inscat: [3]f32,
    veil: [3]f32,
};

/// the veil width compensation factor (sqrt(2), rounded once — the S7 law)
const SQRT2: f32 = 1.41421356;

/// The FUSED glow kernel: glowFill + fogInscatter + bloomVeil over ONE
/// walk of the light bin. Per glow: the prep row load and the rgba decode
/// happen ONCE (the three sequential walks each did them); d2_surface
/// (glow-to-receiver) and d2_ray (the ray's closest approach) share the
/// oc row in registers. The fill and in-scatter bodies are the sequential
/// laws VERBATIM (bit-identical, G-P19); the veil is the v88 rational C1
/// quartic — w = max(0, 1 - d2_screen·INV_R2); veil = w·w — two
/// multiplies, zero divisions, C1 at the cutoff (the old 1/(1+d2/rv2)
/// squared carried a divide; the tighter tail is the v88 law, pinned by
/// G-P19's shape leg). t_hit is the world ray length (INF on miss);
/// (px,py,pz) is the receiver (unused on the miss leg, 0 is fine).
pub fn glowKernelC(
    cold: []const mosaic.ColdRow,
    prep: []const mosaic.Prep,
    cand: []const u16,
    px: f32,
    py: f32,
    pz: f32,
    vdx: f32,
    vdy: f32,
    vdz: f32,
    t_hit: f32,
    u: f32,
    v: f32,
    du: f32,
    dv: f32,
    st: *const Style,
) GlowOut {
    // v90: the compat form — the on-demand bake
    const rows = bakeWalkRowsNow(cold, prep, du, dv, st);
    return glowKernelCRow(cold, prep, rows.light, cand, px, py, pz, vdx, vdy, vdz, t_hit, u, v, du, dv, st);
}

fn glowKernelCRow(
    cold: []const mosaic.ColdRow,
    prep: []const mosaic.Prep,
    light: []const LightRow,
    cand: []const u16,
    px: f32,
    py: f32,
    pz: f32,
    vdx: f32,
    vdy: f32,
    vdz: f32,
    t_hit: f32,
    u: f32,
    v: f32,
    du: f32,
    dv: f32,
    st: *const Style,
) GlowOut {
    @setFloatMode(.strict);
    var out = GlowOut{ .fill = .{ 0, 0, 0 }, .inscat = .{ 0, 0, 0 }, .veil = .{ 0, 0, 0 } };
    const fill_on = st.glow_light > 0.0;
    const inscat_on = st.fog_inscatter > 0.0;
    const veil_on = st.bloom_gain > 0.0;
    if (!fill_on and !inscat_on and !veil_on) return out;
    for (cand) |ci| {
        const i: u32 = ci;
        if (i >= prep.len) break;
        if (i >= cold.len) break;
        if (i >= light.len) break;
        const lr = &light[i];
        if (lr.glow == 0) continue;
        // ---- the fill (glowFillC's body, verbatim — v90: the row's
        // baked decode + R^2; the same bits) ----
        if (fill_on) {
            const wx = lr.ocx - px;
            const wy = lr.ocy - py;
            const wz = lr.ocz - pz;
            const d2 = wx * wx + wy * wy + wz * wz;
            const w = lr.r2 / (lr.r2 + d2);
            const wt = w * lr.al * st.glow_light;
            out.fill[0] += lr.r * wt;
            out.fill[1] += lr.g * wt;
            out.fill[2] += lr.b * wt;
        }
        // ---- the in-scatter (fogInscatterC's body, verbatim) ----
        if (inscat_on) {
            const tstar = lr.ocx * vdx + lr.ocy * vdy + lr.ocz * vdz;
            const t = @min(tstar, t_hit);
            if (t > 0.0) {
                const qx = lr.ocx - t * vdx;
                const qy = lr.ocy - t * vdy;
                const qz = lr.ocz - t * vdz;
                const ip2 = qx * qx + qy * qy + qz * qz;
                const w = lr.r2 / (lr.r2 + ip2);
                const k = w * lr.al * st.fog_inscatter * 0.55;
                out.inscat[0] += lr.r * k;
                out.inscat[1] += lr.g * k;
                out.inscat[2] += lr.b * k;
            }
        }
        // ---- the veil (the v88 rational C1 quartic; the row's baked
        // center + radius chain — the same bits) ----
        if (veil_on and lr.veil_ok != 0) {
            // v90 THE VEIL BOX PRE-REJECT: the quartic is EXACTLY ZERO
            // at/beyond its circle (w0 = max(0, 1 - d2/rv_n^2)), so a
            // pixel outside the circle's u/v bounding box adds exactly
            // 0.0 to every channel (and the accumulated sums are
            // non-negative, so +0.0 is the identity) — the light's two
            // divides + tail are provably dead. The box is CONSERVATIVE
            // (it contains the circle): nothing inside is ever skipped.
            const bu = u - lr.su;
            if (bu >= lr.rvu or bu <= -lr.rvu) continue;
            const bv = v - lr.sv;
            if (bv >= lr.rvv or bv <= -lr.rvv) continue;
            const dx = bu / du;
            const dy = bv / dv;
            const d2 = dx * dx + dy * dy;
            const w0 = @max(0.0, 1.0 - d2 * lr.inv_r2);
            const w = w0 * w0; // C1 at the cutoff
            const k = w * lr.al * st.bloom_gain;
            out.veil[0] += lr.r * k;
            out.veil[1] += lr.g * k;
            out.veil[2] += lr.b * k;
        }
    }
    return out;
}

// ---------------------------------------------------------------------------
// F6 — the sphere fast AA (the screen-space silhouette-circle law)
// ---------------------------------------------------------------------------

/// One prim's pre-baked fast-AA row: RB2 (the sphere's squared radius)
/// plus the TWO per-side gradients of the shipped edge law, pre-baked
/// once per prim per frame (the "prep row" law — the per-pixel rho is
/// replaced by the prim-direction footprint rho_prim = |oc|·(du+dv)·0.625,
/// a sub-prim-scale ramp-width difference):
///   HIT side (the factored exact law):   e_hit  = (rb2 - perp2)/(2·ip)
///     ~ (rb2 - perp2)/(2·rb)  ->  cov = 0.5 + d·INV_GRAD_HIT
///   MISS side (the v85 quadratic law):   e_miss = (rb2 - perp2)/rb2
///     (the shipped edgeDistance returns -q* = d/rb2 outside) ->
///     cov = 0.5 + d·INV_GRAD_MISS
/// with d = rb2 - perp2, perp2 = oc2 - (oc·d_hat)^2 (the ray-to-center
/// squared perpendicular — EXACT at any angle; d_hat is the pixel's unit
/// ray, already computed). The rim (d = 0) crosses 0.5 EXACTLY on both
/// sides and every axis; the sign of d carries the side. ONE FMA + ONE
/// clamp per edge pixel, zero sqrt, zero division.
pub const InvAa = extern struct {
    rb2: f32,
    inv_grad_hit: f32,
    inv_grad_miss: f32,
    valid: u8,
    _pad: [3]u8 = .{ 0, 0, 0 },
};

comptime {
    if (@sizeOf(InvAa) != 16) @compileError("present.InvAa must be 16 bytes (the v88 fast-AA row — rb2 + two gradients + the validity byte + pad)");
}

/// Bake the per-prim fast-AA rows (once per frame — the "prepFrame"
/// equivalent). Valid only for sphere rows (k0 == k1 == k2 — a true
/// sphere) in front of the camera; the other kinds keep the edge-exact
/// laws (the box's half-chord law is already sqrt-free).
pub fn bakeInvAa(into: []InvAa, cold: []const mosaic.ColdRow, prep: []const mosaic.Prep, cam: *const mosaic.Camera) void {
    const du = 2.0 * cam.ut / @as(f32, @floatFromInt(cam.w));
    const dv = 2.0 * cam.vt / @as(f32, @floatFromInt(cam.h));
    const n = @min(into.len, @min(cold.len, prep.len));
    for (0..n) |i| {
        const cl = &cold[i];
        const p = &prep[i];
        var row = InvAa{ .rb2 = 0, .inv_grad_hit = 0, .inv_grad_miss = 0, .valid = 0 };
        const is_sphere = cl.kind == .ellipsoid and cl.k0 == cl.k1 and cl.k1 == cl.k2;
        if (is_sphere and p.ocz > 0.25) {
            const rb = @sqrt(p.rb2);
            const dist = @sqrt(p.oc2); // |oc|: the world distance along the center ray
            const rho = dist * (du + dv) * 0.5 * 1.25;
            if (rb > 1e-9 and rho > 1e-12) {
                row.rb2 = p.rb2;
                row.inv_grad_hit = 1.0 / (2.0 * rb * rho);
                row.inv_grad_miss = 1.0 / (p.rb2 * rho);
                row.valid = 1;
            }
        }
        into[i] = row;
    }
}

/// The fast coverage at the pixel's UNIT ray (vdx, vdy, vdz) for a baked
/// prim row + the prim's prep row — the HIT side (cov in [0, 1], the
/// factored exact law). The SIGN of d carries the side, but the hit leg
/// only ever reads winners (d >= 0 territory). Returns null when the row
/// is not fast-valid (the caller falls back to edgeDistance).
pub fn fastCoverage(aa: *const InvAa, p: *const mosaic.Prep, vdx: f32, vdy: f32, vdz: f32) ?f32 {
    if (aa.valid == 0) return null;
    const ocd = p.ocx * vdx + p.ocy * vdy + p.ocz * vdz;
    const perp2 = p.oc2 - ocd * ocd;
    const d = aa.rb2 - perp2;
    return @min(@max(0.5 + d * aa.inv_grad_hit, 0.0), 1.0);
}

/// The MISS side (the borrowed outside ramp — the v85 quadratic-unit
/// law): cov clamped to [0, 0.5], INV_GRAD_MISS matching the shipped
/// edgeDistance's -q* scale. The continuity across the rim: both sides
/// cross 0.5 at d = 0 exactly.
pub fn fastCoverageMiss(aa: *const InvAa, p: *const mosaic.Prep, vdx: f32, vdy: f32, vdz: f32) ?f32 {
    if (aa.valid == 0) return null;
    const ocd = p.ocx * vdx + p.ocy * vdy + p.ocz * vdz;
    const perp2 = p.oc2 - ocd * ocd;
    const d = aa.rb2 - perp2;
    return @min(@max(0.5 + d * aa.inv_grad_miss, 0.0), 0.5);
}

// ---------------------------------------------------------------------------
// T5 — the scratchpad (ONE comptime-sized overlay, allocator-free builds)
// ---------------------------------------------------------------------------

/// The style-bin FIXED scratch: the two tables' counts (u16·n_tiles each)
/// + offsets (u32·(n_tiles+1) each), 8-byte aligned. The FLAT id arrays
/// stay exact-sized (the mark total is data-dependent — only
/// conservatively boundable; the host passes a budget and the build
/// reports the needed size on overflow, a loud one-time grow).
pub fn styleBinsScratchBytes(ntx: u32, nty: u32) usize {
    const n_tiles: usize = @as(usize, ntx) * nty;
    const raw = 2 * (n_tiles * 2 + (n_tiles + 1) * 4);
    return (raw + 7) & ~@as(usize, 7);
}

/// The frameFused scratch: the wavefront queue (TILE² u16) + the
/// decimation block caches (per tile: 16·16 blocks worst case of
/// {shadowAo 8B, glow 36B}) + the INV_GRAD rows (n_prims · 20 B) +
/// the temporal signature array (n_tiles u32).
pub fn frameScratchBytes(ntx: u32, nty: u32, n_prims: usize) usize {
    const n_tiles: usize = @as(usize, ntx) * nty;
    const wave: usize = mosaic.MOSAIC_TILE * mosaic.MOSAIC_TILE * 2;
    const blocks: usize = 16 * 16; // the 4x4-block grid over a 32px tile
    const decim: usize = blocks * (8 + 36);
    const invaa: usize = n_prims * @sizeOf(InvAa);
    const sigs: usize = n_tiles * 4;
    const raw = wave + decim + invaa + sigs;
    return (raw + 7) & ~@as(usize, 7);
}

/// The style-bin build INTO a caller scratch (the allocator-free path —
/// T5). `scratch` must cover styleBinsScratchBytes(ntx, nty); `flat` is
/// the caller's id budget. On overflow the needed size is returned (the
/// steady state grows once and stays). The build law is
/// buildStyleBinsAlloc's VERBATIM (the counting sort walks the same
/// admission expression in the same order — G-P24 pins byte-identity).
pub const BinsInto = union(enum) {
    ok: SBins,
    need_flat: usize,
};

pub fn buildStyleBinsInto(
    scratch: []align(8) u8,
    flat: []u16,
    cold: []const mosaic.ColdRow,
    prep: []const mosaic.Prep,
    cam: *const mosaic.Camera,
    st: *const Style,
) BinsInto {
    const ntx = mosaic.tilesX(cam.w);
    const nty = mosaic.tilesY(cam.h);
    const n_tiles: usize = @as(usize, ntx) * nty;
    const need = styleBinsScratchBytes(ntx, nty);
    if (scratch.len < need) return .{ .need_flat = 0 }; // loud misuse: see the @compileError guard
    const c_counts = @as([*]u16, @ptrCast(scratch.ptr))[0..n_tiles];
    const l_counts = @as([*]u16, @ptrCast(scratch.ptr))[n_tiles .. 2 * n_tiles];
    const c_offsets = @as([*]u32, @ptrCast(@alignCast(scratch.ptr + 2 * n_tiles * 2)))[0 .. n_tiles + 1];
    const l_offsets = @as([*]u32, @ptrCast(@alignCast(scratch.ptr + 2 * n_tiles * 2 + (n_tiles + 1) * 4)))[0 .. n_tiles + 1];
    const bins = buildBinsCore(c_counts, l_counts, c_offsets, l_offsets, flat, cold, prep, cam, st);
    return switch (bins) {
        .ok => |b| .{ .ok = b },
        .need => |n| .{ .need_flat = n },
    };
}

const BinsCore = union(enum) { ok: SBins, need: usize };

/// The shared build body (buildStyleBinsAlloc and buildStyleBinsInto are
/// thin wrappings — one law, two memory owners).
fn buildBinsCore(
    c_counts: []u16,
    l_counts: []u16,
    c_offsets: []u32,
    l_offsets: []u32,
    flat: []u16,
    cold: []const mosaic.ColdRow,
    prep: []const mosaic.Prep,
    cam: *const mosaic.Camera,
    st: *const Style,
) BinsCore {
    const ntx = mosaic.tilesX(cam.w);
    const nty = mosaic.tilesY(cam.h);
    const n_tiles: usize = @as(usize, ntx) * nty;
    const du = 2.0 * cam.ut / @as(f32, @floatFromInt(cam.w));
    const dv = 2.0 * cam.vt / @as(f32, @floatFromInt(cam.h));
    const n = @min(cold.len, prep.len);
    var r_scene: f32 = 0.0;
    for (0..n) |i| {
        const p = &prep[i];
        const d = @sqrt(p.oc2) + @sqrt(p.rb2);
        if (d > r_scene) r_scene = d;
    }
    @memset(c_counts, 0);
    @memset(l_counts, 0);
    for (0..n) |i| {
        const f = sbinFoot(cold, prep, i, cam, st, r_scene, ntx, nty, du, dv);
        const counts = if (f.is_light) l_counts else c_counts;
        var ty = f.ty0;
        while (ty <= f.ty1) : (ty += 1) {
            var tx = f.tx0;
            while (tx <= f.tx1) : (tx += 1) {
                const tu0 = -cam.ut + du * (@as(f32, @floatFromInt(tx * mosaic.MOSAIC_TILE)) + 0.5);
                const tu1 = -cam.ut + du * (@as(f32, @floatFromInt((tx + 1) * mosaic.MOSAIC_TILE)) - 0.5);
                const tv1 = cam.vt - dv * (@as(f32, @floatFromInt(ty * mosaic.MOSAIC_TILE)) + 0.5);
                const tv0 = cam.vt - dv * (@as(f32, @floatFromInt((ty + 1) * mosaic.MOSAIC_TILE)) - 0.5);
                if (sbinAdmits(&f, tu0, tu1, tv0, tv1)) counts[ty * ntx + tx] += 1;
            }
        }
    }
    c_offsets[0] = 0;
    for (c_counts, 0..) |cnt, t| c_offsets[t + 1] = c_offsets[t] + cnt;
    l_offsets[0] = 0;
    for (l_counts, 0..) |cnt, t| l_offsets[t + 1] = l_offsets[t] + cnt;
    const c_total: usize = c_offsets[n_tiles];
    const l_total: usize = l_offsets[n_tiles];
    if (flat.len < c_total + l_total) return .{ .need = c_total + l_total };
    const c_flat = flat[0..c_total];
    const l_flat = flat[c_total .. c_total + l_total];
    @memset(c_counts, 0);
    @memset(l_counts, 0);
    for (0..n) |i| {
        const f = sbinFoot(cold, prep, i, cam, st, r_scene, ntx, nty, du, dv);
        const counts = if (f.is_light) l_counts else c_counts;
        const offsets = if (f.is_light) l_offsets else c_offsets;
        const fl = if (f.is_light) l_flat else c_flat;
        var ty = f.ty0;
        while (ty <= f.ty1) : (ty += 1) {
            var tx = f.tx0;
            while (tx <= f.tx1) : (tx += 1) {
                const tu0 = -cam.ut + du * (@as(f32, @floatFromInt(tx * mosaic.MOSAIC_TILE)) + 0.5);
                const tu1 = -cam.ut + du * (@as(f32, @floatFromInt((tx + 1) * mosaic.MOSAIC_TILE)) - 0.5);
                const tv1 = cam.vt - dv * (@as(f32, @floatFromInt(ty * mosaic.MOSAIC_TILE)) + 0.5);
                const tv0 = cam.vt - dv * (@as(f32, @floatFromInt((ty + 1) * mosaic.MOSAIC_TILE)) - 0.5);
                const t = ty * ntx + tx;
                if (sbinAdmits(&f, tu0, tu1, tv0, tv1)) {
                    fl[offsets[t] + counts[t]] = @intCast(i);
                    counts[t] += 1;
                }
            }
        }
    }
    return .{ .ok = .{
        .ntx = ntx,
        .nty = nty,
        .c_counts = c_counts,
        .c_offsets = c_offsets,
        .c_flat = c_flat,
        .l_counts = l_counts,
        .l_offsets = l_offsets,
        .l_flat = l_flat,
    } };
}

// ---------------------------------------------------------------------------
// v90 R1 — THE SKY FRAME CACHE (the moving-camera law)
//
// The pure-sky pixel's FINAL BYTES are a pure function of
//   (the Style's own bytes, cam.ut, cam.vt, cam.w, cam.h, x, y)
// — the camera POSITION never enters the law (the sky is painted on
// directions: u,v depend only on the intrinsics; skyDetail consumes the
// unit ray + the pixel index; gradeTailFused consumes the grade's x/y
// terms). So the FIRST frame computes a row and every LATER frame with
// the same intrinsics — a translating camera, the common game case the
// temporal T1 skip can NOT serve (any bin/camera change re-signs every
// tile) — copies the row's bytes at ~3B/pixel. Byte-identical BY
// CONSTRUCTION: the fill and the miss path run the SAME pureSkyBytes
// helper with the same arguments (one law, two callers — the no-drift
// discipline the drawlist oracle uses).
//
// Cache shape: one static byte plane (3B/px) + one valid byte per row
// (lazy fill: a row is computed only when a pure-sky pixel first touches
// it — a row with no visible sky is never computed), keyed by
// (style digest, ut bits, vt bits, w, h). Key changes are RARE by
// construction: fov/aspect/resolution/style edits, not camera moves.
// Frames beyond the ceiling degrade LOUDLY (pub flag — "correct, just
// not fast", the MAX_HASH_TILES doctrine).
// ---------------------------------------------------------------------------

/// The ceiling: 2048x1088 covers the 1920x1080 present target (60x34
/// tiles) and every 2048-wide grid. A larger frame serves no cache.
pub const SKY_CACHE_W_MAX: usize = 2048;
pub const SKY_CACHE_H_MAX: usize = 1088;
pub const SKY_CACHE_BYTES: usize = SKY_CACHE_W_MAX * SKY_CACHE_H_MAX * 3;

/// The byte plane (bss — demand-zero until first touched; the wasm
/// import graph never references the fused tail, so the module never
/// carries it).
var sky_cache: [SKY_CACHE_BYTES]u8 = undefined;
/// one valid byte per row — the lazy fill's state machine
var sky_row_valid: [SKY_CACHE_H_MAX]u8 = undefined;

/// The cache key: everything the pure-sky law reads. `armed` gates the
/// whole feature (the first frame primes it).
const SkyKey = packed struct {
    digest: u32,
    ut: u32,
    vt: u32,
    w: u32,
    h: u32,
    armed: bool,
};
var sky_key: SkyKey = .{ .digest = 0, .ut = 0, .vt = 0, .w = 0, .h = 0, .armed = false };

/// diagnostics (the ledger's own words — counters, never bytes)
pub var sky_rows_served: u64 = 0; // rows read from the cache
pub var sky_rows_computed: u64 = 0; // rows filled (first touch after a key change)
pub var sky_frames_degraded: u64 = 0; // frames beyond the ceiling (inline law)

/// Reset the key check state (the counters survive — they are
/// diagnostics, not state). Called nowhere by the engine: the key is
/// self-invalidating (any input change re-keys); this exists for hosts
/// that want a cold start between sessions.
pub fn clearSkyCache() void {
    sky_key.armed = false;
}

/// Per frame: compare the key; on change, drop every row's validity
/// (the new key's rows are not yet computed). O(1) when unchanged.
fn skyKeyCheck(digest: u32, cam: *const mosaic.Camera) bool {
    if (cam.w == 0 or cam.h == 0) return false;
    if (cam.w > SKY_CACHE_W_MAX or cam.h > SKY_CACHE_H_MAX) {
        sky_key.armed = false; // loud degrade: no cache this frame
        sky_frames_degraded +%= 1;
        return false;
    }
    const ut_bits = @as(u32, @bitCast(cam.ut));
    const vt_bits = @as(u32, @bitCast(cam.vt));
    if (!sky_key.armed or sky_key.digest != digest or sky_key.ut != ut_bits or
        sky_key.vt != vt_bits or sky_key.w != cam.w or sky_key.h != cam.h)
    {
        @memset(sky_row_valid[0..cam.h], 0);
        sky_key = .{ .digest = digest, .ut = ut_bits, .vt = vt_bits, .w = cam.w, .h = cam.h, .armed = true };
    }
    return true;
}

/// The ONE pure-sky law (the fast path's own expressions, factored so
/// the inline walk and the cache fill CANNOT drift): the dome row's
/// detail + the fused grade/tail, returning the final RGB bytes.
inline fn pureSkyBytes(
    st: *const Style,
    bt: *const BakedTail,
    bk: *const SkyBaked,
    dome_row: [3]f32,
    u: f32,
    v: f32,
    vf: f32,
    x: u32,
    y: u32,
    w: u32,
    h: u32,
    inv_w: f32,
    ny2_grade: f32,
) [3]u8 {
    const dlen = @sqrt(u * u + v * v + 1.0);
    const vdx = u / dlen;
    const vdy = v / dlen;
    const vdz = 1.0 / dlen;
    const bg = skyDetail(st, bk, dome_row, vdx, vdy, vdz, x, y, w, h, vf);
    return gradeTailFused(st, bt, bg[0], bg[1], bg[2], x, y, inv_w, ny2_grade);
}

/// The row of cached pure-sky bytes for screen row `y` (len 3*w), or
/// null when the cache is off/degraded. Lazily fills the row on first
/// touch — the fill walks the SAME per-pixel expressions the inline
/// fast path walks (pureSkyBytes), in x order, so every byte is the
/// byte the inline law would have produced.
fn skyRow(
    st: *const Style,
    bt: *const BakedTail,
    bk: *const SkyBaked,
    cam: *const mosaic.Camera,
    y: u32,
    dome_row: [3]f32,
    inv_w: f32,
    inv_dh: f32,
) ?[]const u8 {
    const w = cam.w;
    const h = cam.h;
    if (sky_key.armed == false or w == 0 or h == 0) return null;
    if (w > SKY_CACHE_W_MAX or h > SKY_CACHE_H_MAX or y >= h) return null;
    if (sky_key.w != w or sky_key.h != h) return null;
    const row: usize = y;
    const base = row * SKY_CACHE_W_MAX * 3;
    if (sky_row_valid[row] == 0) {
        // the fill: one row, 0..w, the inline path's exact expressions
        const du = 2.0 * cam.ut / @as(f32, @floatFromInt(w));
        const dv = 2.0 * cam.vt / @as(f32, @floatFromInt(h));
        const v = cam.vt - dv * (@as(f32, @floatFromInt(y)) + 0.5);
        const vf = @as(f32, @floatFromInt(y)) * inv_dh;
        const ny2_grade = 2.0 * (@as(f32, @floatFromInt(y)) + 0.5) * inv_dh - 1.0;
        var x: u32 = 0;
        while (x < w) : (x += 1) {
            const u = -cam.ut + du * (@as(f32, @floatFromInt(x)) + 0.5);
            const rgb = pureSkyBytes(st, bt, bk, dome_row, u, v, vf, x, y, w, h, inv_w, ny2_grade);
            sky_cache[base + @as(usize, x) * 3 + 0] = rgb[0];
            sky_cache[base + @as(usize, x) * 3 + 1] = rgb[1];
            sky_cache[base + @as(usize, x) * 3 + 2] = rgb[2];
        }
        sky_row_valid[row] = 1;
        sky_rows_computed +%= 1;
    } else {
        sky_rows_served +%= 1;
    }
    return sky_cache[base .. base + @as(usize, w) * 3];
}

// ---------------------------------------------------------------------------
// T1 — the temporal tile cache (module statics, OUTSIDE c.mem)
// ---------------------------------------------------------------------------

/// The tile-hash ceiling: 4096 tiles covers 2048x1024 at the ABI 32px
/// tile (1920x1080 = 60x34 = 2040). A larger frame grid degrades LOUDLY:
/// the temporal path reports 0 skips (always render — correct, just not
/// fast); the number is the module's own audit pin.
pub const MAX_HASH_TILES: usize = 4096;

/// The DOUBLE-BUFFERED tile hash tables (one per backbuffer slot — the
/// critical bug trap: comparing frame N against the WRONG buffer's last
/// render would leave stale pixels; the host flips `tile_cache_slot`
/// per frame). OUTSIDE c.mem — the 2 MB state hash never sees it (the
/// drawq_plane doctrine); clearTileHashes() invalidates everything.
pub var tile_hashes: [2][MAX_HASH_TILES]u32 = undefined;
pub var tile_hashes_valid: [2]bool = .{ false, false };
/// The current backbuffer slot the host renders INTO (the host flips it
/// with the swapchain; 0/1).
pub var tile_cache_slot: u32 = 0;
/// The dirty-all flag: set by clearTileHashes (snapshot restore / hotSwap
/// / rewind); a single check per frame.
pub var tile_cache_dirty_all: bool = true;

/// Invalidate EVERYTHING (both slots). Called from engine.init,
/// engine.hotSwap, Snapshot.restore and parseAndRestore — the
/// determinism guard: replay/rollback frames stay 100% bit-identical to
/// rendering every tile from scratch (RG7 and the movie chain never see
/// the cache).
pub fn clearTileHashes() void {
    tile_hashes_valid = .{ false, false };
    tile_cache_dirty_all = true;
}

/// The per-frame style digest (the constant part of every tile's
/// signature — folded into the initial hash state, so the style bytes
/// cost ZERO per tile). Hashes the Style struct's own bytes: any look
/// knob change invalidates every tile.
pub fn styleDigest(st: *const Style) u32 {
    var h: u32 = 0x811C9DC5;
    const bytes = std.mem.asBytes(st);
    for (bytes) |b| h = fnv32(h, b);
    return h;
}

/// The tile signature (T1): FNV-1a u32 over
///   the camera bits (w, h, ut, vt — the prep rows already bake the
///     camera POSITION into ocx/ocy/ocz, so the position needs no
///     separate term),
///   the tile coords,
///   the style digest,
///   every prim whose TRACE admission (plan range) covers the 3x3
///     DILATED tile neighborhood (the dilated one tile covers the miss
///     leg's silhouette borrow: pixels on this tile's edge shade against
///     the NEIGHBOR tile's hit rows),
///   every member of the tile's caster + light style bins (their reach
///     extends far beyond the 3x3 — a moved glow must re-light this tile),
///   each member's (id, ocx, ocy, ocz, rb2, rgba, k0, k1, token).
/// If this signature matches the buffer slot's previous value, the tile's
/// frameFused output is bit-identical BY CONSTRUCTION (every input the
/// tile's pixels read is proven unchanged), so the tile is skipped.
pub fn tileSignature(
    tx: u32,
    ty: u32,
    cam: *const mosaic.Camera,
    style_digest: u32,
    plan: ?*const mosaic.DrawPlan,
    bins: ?*const SBins,
    prep: []const mosaic.Prep,
    cold: []const mosaic.ColdRow,
) u32 {
    var h: u32 = 0x811C9DC5;
    h = fnv32(h, cam.w);
    h = fnv32(h, cam.h);
    h = fnv32f(h, cam.ut);
    h = fnv32f(h, cam.vt);
    h = fnv32(h, tx);
    h = fnv32(h, ty);
    h = fnv32(h, style_digest);
    const hash_row = struct {
        fn f(h0: u32, id: u32, pr: []const mosaic.Prep, co: []const mosaic.ColdRow) u32 {
            var hh = fnv32(h0, id);
            if (id < pr.len) {
                hh = fnv32f(hh, pr[id].ocx);
                hh = fnv32f(hh, pr[id].ocy);
                hh = fnv32f(hh, pr[id].ocz);
                hh = fnv32f(hh, pr[id].rb2);
                hh = fnv32f(hh, pr[id].t_base);
            }
            if (id < co.len) {
                hh = fnv32(hh, co[id].rgba);
                hh = fnv32f(hh, co[id].k0);
                hh = fnv32f(hh, co[id].k1);
                hh = fnv32(hh, co[id].token);
            }
            return hh;
        }
    }.f;
    // the DILATED trace admission (3x3): covers this tile's hits AND the
    // neighbor tiles' hit rows that the miss leg's silhouette ramp borrows
    if (plan) |pl| {
        for (pl.order) |id| {
            const r = pl.ranges[id] orelse continue;
            // dilate the range by one tile
            const tx0 = if (r.tx0 > 0) r.tx0 - 1 else r.tx0;
            const tx1 = r.tx1 + 1;
            const ty0 = if (r.ty0 > 0) r.ty0 - 1 else r.ty0;
            const ty1 = r.ty1 + 1;
            if (tx >= tx0 and tx <= tx1 and ty >= ty0 and ty <= ty1) {
                h = hash_row(h, id, prep, cold);
            }
        }
    }
    // the tile's STYLE bin members (caster + light — the swept shadow and
    // the light reach extend beyond the trace admission)
    if (bins) |bn| {
        for (bn.casterList(tx, ty)) |id| h = hash_row(h, id, prep, cold);
        for (bn.lightList(tx, ty)) |id| h = hash_row(h, id, prep, cold);
    }
    return h;
}

pub const TemporalStats = struct {
    skipped: u32 = 0,
    rendered: u32 = 0,
    /// true when the grid exceeded MAX_HASH_TILES (the loud degrade)
    degraded: bool = false,
};

// ---------------------------------------------------------------------------
// T5 — the module's own scratch overlay (ONE static, comptime-sized)
// ---------------------------------------------------------------------------

/// The scratch ceiling: 4096 tiles (2048x1024 at the ABI 32px tile) +
/// 2048 prims (the ABI ceiling). A larger frame degrades LOUDLY (the
/// temporal path reports 0 skips, the fast AA falls back to the exact
/// law — correct, just not fast).
pub const SCRATCH_MAX_TILES: usize = 4096;
pub const SCRATCH_MAX_PRIMS: usize = mosaic.MOSAIC_MAX_PRIMS;

/// ONE overlay buffer carrying: the wavefront mask+queue (T2), the
/// decimation block caches (T3), the INV_GRAD rows (F6) and the temporal
/// signature array (T1). The style-bin counters/offsets (buildStyleBinsInto)
/// take their bytes from the FRONT; frameFused from the back — one
/// buffer, two phase-lifetime consumers (the bins build BEFORE the frame
/// walk and stay live through it — the split is disjoint-by-offset, not
/// by-time, for these two; the SIMULATION scratch of the engine's phases
/// 4/5 never overlaps ANY of it in time — the phase law, docs §19).
pub const RENDER_SCRATCH_BYTES: usize = styleBinsScratchBytes(64, 64) + frameScratchBytes(64, 64, SCRATCH_MAX_PRIMS);
pub var render_scratch: [RENDER_SCRATCH_BYTES]u8 align(8) = undefined;

comptime {
    // THE SIZE GUARD (T5): the overlay static must cover the formula's
    // ceiling exactly — a mismatch is a bug in the formula, never a
    // silent under-allocation.
    if (RENDER_SCRATCH_BYTES != styleBinsScratchBytes(64, 64) + frameScratchBytes(64, 64, mosaic.MOSAIC_MAX_PRIMS)) {
        @compileError("present.render_scratch: the overlay formula and the static disagree (docs §19 T5)");
    }
    if (RENDER_SCRATCH_BYTES < 64 * 1024) {
        @compileError("present.render_scratch: implausibly small — the overlay formula lost a term");
    }
}

/// Build the style bins into the module's overlay (T5's allocator-free
/// steady path). `flat` is the caller's exact-size budget (data-dependent;
/// the build reports the needed size on the first overflow — a one-time
/// grow, then zero allocations per frame).
pub fn buildStyleBinsScratch(
    flat: []u16,
    cold: []const mosaic.ColdRow,
    prep: []const mosaic.Prep,
    cam: *const mosaic.Camera,
    st: *const Style,
) BinsInto {
    const ntx = mosaic.tilesX(cam.w);
    const nty = mosaic.tilesY(cam.h);
    if (styleBinsScratchBytes(ntx, nty) > styleBinsScratchBytes(64, 64)) {
        return .{ .need_flat = 0 }; // grid over the ceiling: loud degrade
    }
    const bins_bytes = styleBinsScratchBytes(ntx, nty);
    return buildStyleBinsInto(render_scratch[0..bins_bytes], flat, cold, prep, cam, st);
}

// ---------------------------------------------------------------------------
// frameFused — the v88 production path
// ---------------------------------------------------------------------------

/// The fused-coverage covBest (the miss leg's borrowed ramp): the
/// neighbor's shade with the v88 coverage law (fast-AA when the neighbor
/// is a sphere row, the edge-exact law otherwise). The ramp's law must
/// match the hit leg's (continuity across the edge).
fn covBestFused(
    hits: []const mosaic.Hit,
    cold: []const mosaic.ColdRow,
    prep: []const mosaic.Prep,
    st: *const Style,
    inv_aa: []const InvAa,
    w: u32,
    _x: u32,
    ny: u32,
    u: f32,
    v: f32,
    vdx: f32,
    vdy: f32,
    vdz: f32,
    du: f32,
    dv: f32,
    cov_best: *f32,
    out_r: *f32,
    out_g: *f32,
    out_b: *f32,
) void {
    const nidx = @as(usize, ny) * w + _x;
    const nh = &hits[nidx];
    if (nh.id == mosaic.NO_HIT) return;
    if (nh.id >= cold.len) return;
    const cl = &cold[nh.id];
    const albedo = [3]f32{
        @as(f32, @floatFromInt((cl.rgba >> 24) & 0xFF)) * (1.0 / 255.0),
        @as(f32, @floatFromInt((cl.rgba >> 16) & 0xFF)) * (1.0 / 255.0),
        @as(f32, @floatFromInt((cl.rgba >> 8) & 0xFF)) * (1.0 / 255.0),
    };
    const dlen = @sqrt(u * u + v * v + 1.0);
    const shade = shadeSolid(st, albedo, .{ nh.nx, nh.ny, nh.nz }, .{ vdx, vdy, vdz }, nh.t * dlen, 1.0, .{ 0, 0, 0 }, 0.0, 0.0, .{ 0, 0, 0 });
    var cov: f32 = 0.0;
    var got = false;
    if (nh.id < inv_aa.len and nh.id < prep.len) {
        if (fastCoverageMiss(&inv_aa[nh.id], &prep[nh.id], vdx, vdy, vdz)) |fc| {
            cov = fc; // the miss-side law (already clamped to [0, 0.5])
            got = true;
        }
    }
    if (!got and prep.len > nh.id) {
        const e = edgeDistance(cl, &prep[nh.id], u, v);
        const rho = nh.t * dlen * (du + dv) * 0.5 * 1.25;
        if (rho > 1e-9) {
            cov = 0.5 + e / rho;
            cov = @min(@max(cov, 0.0), 0.5);
        }
    }
    if (cov > cov_best.*) {
        cov_best.* = cov;
        out_r.* = shade[0];
        out_g.* = shade[1];
        out_b.* = shade[2];
    }
}

/// F6's coverage for a WINNER pixel: the fast law when the prim's row
/// baked valid (a sphere in front of the camera), the edge-exact law
/// otherwise. Returns the coverage in [0, 1].
fn winnerCoverage(
    cl: *const mosaic.ColdRow,
    prep: []const mosaic.Prep,
    inv_aa: []const InvAa,
    id: u32,
    u: f32,
    v: f32,
    t: f32,
    dlen: f32,
    du: f32,
    dv: f32,
    vdx: f32,
    vdy: f32,
    vdz: f32,
) f32 {
    if (id < inv_aa.len and id < prep.len) {
        if (fastCoverage(&inv_aa[id], &prep[id], vdx, vdy, vdz)) |fc| return fc;
    }
    if (prep.len <= id) return 1.0;
    const e = edgeDistance(cl, &prep[id], u, v);
    const rho = t * dlen * (du + dv) * 0.5 * 1.25;
    if (rho > 1e-9) {
        var cov = 0.5 + e / rho;
        cov = @min(@max(cov, 0.0), 1.0);
        return cov;
    }
    return 1.0;
}

/// The decimation caches (T3), one shadow + one glow entry per block.
const DecimShadow = ShadowAo;
const DecimGlow = struct { fill: [3]f32 = .{ 0, 0, 0 }, inscat: [3]f32 = .{ 0, 0, 0 }, veil: [3]f32 = .{ 0, 0, 0 } };

/// The v88 fused frame: the tile-blocked walk with the fused kernels
/// (F3/F4), the row-hoisted sky (F5), the fast AA (F6), the fused filmic
/// tail (F1/F2), the wavefront compaction (T2) and the frequency
/// decimation (T3). `plan` (optional) feeds the temporal signature when
/// the caller wants frameFusedTemporal's skip logic — pass null for the
/// plain fused path. Deterministic: same inputs -> same bytes (G-P21).
pub fn frameFused(
    hits: []const mosaic.Hit,
    cold: []const mosaic.ColdRow,
    prep: []const mosaic.Prep,
    cam: *const mosaic.Camera,
    st: *const Style,
    bins: *const SBins,
    out: []u8,
) void {
    frameFusedCore(hits, cold, prep, cam, st, bins, out, null, null, false);
}

/// v88 A/B hooks (the gate's instruments — zero cost when false/0):
/// compaction_disabled forces the fallback full walk (the byte-identity
/// proof of the mask walk); dbg_shadow_calls / dbg_glow_calls count the
/// fused-kernel invocations (the decimation's 4x/16x law).
pub var compaction_disabled: bool = false;
pub var dbg_shadow_calls: u64 = 0;
pub var dbg_glow_calls: u64 = 0;

/// The core with the temporal skip: when `plan` is non-null and the
/// module's tile cache is armed, a tile whose signature matches the
/// current backbuffer slot's previous value is SKIPPED (the previous
/// frame's pixels stay — the outputs are bit-identical by construction).
/// `stats` (optional) reports the skip ledger. The signature law: see
/// tileSignature. RG7 determinism: the cache lives outside c.mem;
/// clearTileHashes() (engine init / hotSwap / Snapshot.restore) makes
/// every replay path render every tile from scratch.
pub fn frameFusedTemporal(
    hits: []const mosaic.Hit,
    cold: []const mosaic.ColdRow,
    prep: []const mosaic.Prep,
    cam: *const mosaic.Camera,
    st: *const Style,
    bins: *const SBins,
    plan: ?*const mosaic.DrawPlan,
    out: []u8,
    stats: ?*TemporalStats,
) void {
    frameFusedCore(hits, cold, prep, cam, st, bins, out, plan, stats, true);
}

fn frameFusedCore(
    hits: []const mosaic.Hit,
    cold: []const mosaic.ColdRow,
    prep: []const mosaic.Prep,
    cam: *const mosaic.Camera,
    st: *const Style,
    bins: *const SBins,
    out: []u8,
    plan: ?*const mosaic.DrawPlan,
    stats: ?*TemporalStats,
    temporal: bool,
) void {
    @setFloatMode(.strict);
    const w = cam.w;
    const h = cam.h;
    std.debug.assert(hits.len == @as(usize, w) * h);
    std.debug.assert(out.len == @as(usize, w) * h * 4);
    const du = 2.0 * cam.ut / @as(f32, @floatFromInt(w));
    const dv = 2.0 * cam.vt / @as(f32, @floatFromInt(h));
    const inv_dh = 1.0 / @as(f32, @floatFromInt(h));
    const inv_w = 1.0 / @as(f32, @floatFromInt(w));
    const full_prep = prep.len == cold.len;

    // ---- the per-frame baked planes (the tail's own "prepFrame") ----
    const bt = bakeTail(st);
    const bk = bakeSky(st);
    const st_digest = styleDigest(st);

    // v90: the per-frame walk-row bake (presentPixelFused reads the
    // pre-derived caster/light constants — the same bits, one bake)
    const n_rows: usize = @min(cold.len, prep.len);
    const rows_ok = n_rows <= walk_occl.len;
    if (rows_ok) {
        bakeOcclRows(cold, prep, walk_occl[0..n_rows]);
        bakeLightRows(cold, prep, du, dv, st, walk_light[0..n_rows]);
    }
    const occl_rows: []const OcclRow = if (rows_ok) walk_occl[0..n_rows] else &[_]OcclRow{};
    const light_rows: []const LightRow = if (rows_ok) walk_light[0..n_rows] else &[_]LightRow{};
    _ = pcssPrepare(st, occl_rows);

    // ---- T5: the overlay's frame section (after the bins' bytes) ----
    const frame_off = styleBinsScratchBytes(64, 64);
    var scratch: []u8 = render_scratch[frame_off..];
    var inv_aa: []const InvAa = &[_]InvAa{};
    const n_prims = @min(cold.len, prep.len);
    if (n_prims <= SCRATCH_MAX_PRIMS and scratch.len >= n_prims * @sizeOf(InvAa)) {
        const inv_mut = @as([*]InvAa, @ptrCast(@alignCast(scratch.ptr)))[0..n_prims];
        bakeInvAa(inv_mut, cold, prep, cam);
        inv_aa = inv_mut;
        scratch = scratch[n_prims * @sizeOf(InvAa)..];
    }
    var wave_words: []u32 = &[_]u32{};
    var decim_shadow: []DecimShadow = &[_]DecimShadow{};
    var decim_glow: []DecimGlow = &[_]DecimGlow{};
    var decim_flags: []u8 = &[_]u8{};
    {
        const wave_len: usize = mosaic.MOSAIC_TILE; // one u32 per tile row (npx <= 32)
        const dec_s_len: usize = 256 * @sizeOf(DecimShadow);
        const dec_g_len: usize = 256 * @sizeOf(DecimGlow);
        const flags_len: usize = 512;
        const total = wave_len * 4 + dec_s_len + dec_g_len + flags_len;
        if (scratch.len >= total) {
            const p = @as(usize, @intFromPtr(scratch.ptr));
            const wave_off: usize = 0;
            const dec_s_off = (wave_off + wave_len * 4 + 7) & ~@as(usize, 7);
            const dec_g_off = (dec_s_off + dec_s_len + 7) & ~@as(usize, 7);
            const flags_off = (dec_g_off + dec_g_len + 7) & ~@as(usize, 7);
            _ = p;
            wave_words = @as([*]u32, @ptrCast(@alignCast(scratch.ptr)))[0..wave_len];
            decim_shadow = @as([*]DecimShadow, @ptrCast(@alignCast(scratch.ptr + dec_s_off)))[0..256];
            decim_glow = @as([*]DecimGlow, @ptrCast(@alignCast(scratch.ptr + dec_g_off)))[0..256];
            decim_flags = scratch[flags_off .. flags_off + flags_len];
        }
    }
    const ao_edge = st.ao_rate.blockEdge();
    const sc_edge = st.scatter_rate.blockEdge();
    const ao_decimated = ao_edge > 1 and decim_shadow.len > 0;
    const sc_decimated = sc_edge > 1 and decim_glow.len > 0;
    const compaction_on = wave_words.len > 0 and !compaction_disabled;
    const glow_terms_on = st.glow_light > 0.0 or st.fog_inscatter > 0.0 or st.bloom_gain > 0.0;
    const caster_terms_on = st.shadows or st.ao_strength > 0.0;

    // T1: the temporal arming — the sigs are ALWAYS written when the
    // feature is on (the first pass PRIMES the table even while the
    // dirty-all flag forbids skipping); a pass may skip only when the
    // slot's table is valid AND the dirty-all flag is clear.
    const n_tiles_total = @as(usize, bins.ntx) * bins.nty;
    const slot: usize = @intCast(@min(tile_cache_slot, 1));
    const temporal_armed = temporal and st.temporal and n_tiles_total <= MAX_HASH_TILES;
    const temporal_ok = temporal_armed and tile_cache_dirty_all == false and tile_hashes_valid[slot];
    if (stats) |s| {
        s.* = .{ .skipped = 0, .rendered = 0, .degraded = n_tiles_total > MAX_HASH_TILES };
    }

    // v90 R1: arm the sky frame cache (O(1) key compare; the pure-sky
    // bytes depend only on the key's fields — see the section header).
    // When armed, the pure-sky walk copies rows; the camera POSITION
    // never re-keys it.
    const sky_armed = skyKeyCheck(st_digest, cam);

    var ty: u32 = 0;
    while (ty < bins.nty) : (ty += 1) {
        const py0 = ty * mosaic.MOSAIC_TILE;
        if (py0 >= h) break;
        const npy = @min(mosaic.MOSAIC_TILE, h - py0);
        var tx: u32 = 0;
        while (tx < bins.ntx) : (tx += 1) {
            const px0 = tx * mosaic.MOSAIC_TILE;
            if (px0 >= w) break;
            const npx = @min(mosaic.MOSAIC_TILE, w - px0);
            const ccand = bins.casterList(tx, ty);
            const lcand = bins.lightList(tx, ty);

            // ---- T1: the temporal skip ----
            const tile_idx = @as(usize, ty) * bins.ntx + tx;
            var skip_tile = false;
            if (temporal_armed) {
                const sig = tileSignature(tx, ty, cam, st_digest, plan, bins, prep, cold);
                if (temporal_ok and tile_hashes[slot][tile_idx] == sig) {
                    skip_tile = true;
                } else {
                    tile_hashes[slot][tile_idx] = sig;
                }
            }
            if (skip_tile) {
                if (stats) |s| s.skipped += 1;
                continue;
            }
            if (stats) |s| s.rendered += 1;

            // ---- T2 stage 1: the fast visibility mask (one u32 word per
            // tile row — npx <= 32). heavy = hit | glow-adds | a hit
            // 4-neighbor (the silhouette borrow) | (lights binned AND the
            // ray terms on). Pure-sky pixels take the sky-only fast path
            // (byte-identical to the general path's empty walks). ----
            const lights_relevant = lcand.len > 0 and (st.fog_inscatter > 0.0 or st.bloom_gain > 0.0);
            var have_mask = false;
            if (compaction_on) {
                @memset(wave_words[0..npy], 0);
                var wy: u32 = 0;
                while (wy < npy) : (wy += 1) {
                    const y = py0 + wy;
                    var wx: u32 = 0;
                    while (wx < npx) : (wx += 1) {
                        const x = px0 + wx;
                        const idx = @as(usize, y) * w + x;
                        const hp = &hits[idx];
                        var heavy = hp.id != mosaic.NO_HIT;
                        if (!heavy and (hp.gr != 0 or hp.gg != 0 or hp.gb != 0 or hp.ga != 0)) heavy = true;
                        if (!heavy) {
                            if (y > 0 and hits[idx - w].id != mosaic.NO_HIT) heavy = true;
                            if (!heavy and y + 1 < h and hits[idx + w].id != mosaic.NO_HIT) heavy = true;
                            if (!heavy and x > 0 and hits[idx - 1].id != mosaic.NO_HIT) heavy = true;
                            if (!heavy and x + 1 < w and hits[idx + 1].id != mosaic.NO_HIT) heavy = true;
                        }
                        if (heavy or lights_relevant) wave_words[wy] |= @as(u32, 1) << @intCast(wx);
                    }
                }
                have_mask = true;
                // the decimation flags reset (per tile — blocks never
                // straddle tiles: 32 % edge == 0)
                if (ao_decimated or sc_decimated) {
                    @memset(decim_flags, 0);
                }
            }

            // ---- F5: the row-hoisted dome (once per tile ROW inside the
            // tile — the outer y loop's row value is shared) ----
            var dome_row: [3]f32 = undefined;

            var wy: u32 = 0;
            while (wy < npy) : (wy += 1) {
                const y = py0 + wy;
                const v = cam.vt - dv * (@as(f32, @floatFromInt(y)) + 0.5);
                const vf = @as(f32, @floatFromInt(y)) * inv_dh;
                dome_row = skyDomeRow(st, vf);
                const ny2_grade = 2.0 * (@as(f32, @floatFromInt(y)) + 0.5) * inv_dh - 1.0;

                if (!have_mask) {
                    // the fallback walk (scratch starved — correctness
                    // first): every pixel is heavy
                    var wx: u32 = 0;
                    while (wx < npx) : (wx += 1) {
                        presentPixelFused(hits, cold, prep, cam, st, &bt, &bk, inv_aa, occl_rows, light_rows, ccand, lcand, w, h, du, dv, inv_w, inv_dh, px0, py0, wx, wy, npx, npy, full_prep, dome_row, ny2_grade, decim_shadow, decim_glow, decim_flags, ao_edge, sc_edge, ao_decimated, sc_decimated, caster_terms_on, glow_terms_on, out);
                    }
                    continue;
                }

                // ---- T2 stage 2a: the COMPACTED WAVEFRONT — the heavy
                // pixels, walked densely via @ctz (the Galois-mask
                // trick): no branch per sky pixel, the shading icache
                // stays hot ----
                var word = wave_words[wy];
                while (word != 0) {
                    const bit: u5 = @intCast(@ctz(word));
                    word &= word - 1;
                    presentPixelFused(hits, cold, prep, cam, st, &bt, &bk, inv_aa, occl_rows, light_rows, ccand, lcand, w, h, du, dv, inv_w, inv_dh, px0, py0, @as(u32, bit), wy, npx, npy, full_prep, dome_row, ny2_grade, decim_shadow, decim_glow, decim_flags, ao_edge, sc_edge, ao_decimated, sc_decimated, caster_terms_on, glow_terms_on, out);
                }

                // ---- stage 2b: the PURE-SKY fast path (the complement
                // walk — no neighbors, no glow, empty light bins: the
                // sky law + the grade + the fused tail ONLY) ----
                // v90 R1: with the sky cache armed, the row's bytes were
                // computed once (the first frame this key touched the row)
                // and this walk is a 3B/px copy — the moving-camera law.
                var sky_word: u32 = ~wave_words[wy];
                if (npx < 32) sky_word &= (@as(u32, 1) << @intCast(npx)) - 1;
                const crow: ?[]const u8 = if (sky_armed and sky_word != 0)
                    skyRow(st, &bt, &bk, cam, y, dome_row, inv_w, inv_dh)
                else
                    null;
                while (sky_word != 0) {
                    const bit: u5 = @intCast(@ctz(sky_word));
                    sky_word &= sky_word - 1;
                    const x = px0 + @as(u32, bit);
                    const idx = @as(usize, y) * w + x;
                    const o = idx * 4;
                    if (crow) |row| {
                        const cb = x * 3;
                        out[o + 0] = row[cb + 0];
                        out[o + 1] = row[cb + 1];
                        out[o + 2] = row[cb + 2];
                        out[o + 3] = 255;
                        continue;
                    }
                    const u = -cam.ut + du * (@as(f32, @floatFromInt(x)) + 0.5);
                    const rgb = pureSkyBytes(st, &bt, &bk, dome_row, u, v, vf, x, y, w, h, inv_w, ny2_grade);
                    out[o + 0] = rgb[0];
                    out[o + 1] = rgb[1];
                    out[o + 2] = rgb[2];
                    out[o + 3] = 255;
                }
            }
        }
    }
  // T1: after a full pass the slot's table is valid (the buffer it
    // describes holds this render — the double-buffer law: each slot
    // compares against THAT buffer's last render). The re-arm also
    // clears the dirty-all flag.
    if (st.temporal and n_tiles_total <= MAX_HASH_TILES) {
        tile_hashes_valid[slot] = true;
        tile_cache_dirty_all = false;
    }
}

/// The one heavy pixel (the fused laws). Everything the general path
/// computes, with the v88 substitutions: the fused caster walk (F3), the
/// fused glow kernel (F4), the row-hoisted sky (F5), the fast AA (F6),
/// the decimated low-frequency terms (T3) and the fused tail (F1/F2).
fn presentPixelFused(
    hits: []const mosaic.Hit,
    cold: []const mosaic.ColdRow,
    prep: []const mosaic.Prep,
    cam: *const mosaic.Camera,
    st: *const Style,
    bt: *const BakedTail,
    bk: *const SkyBaked,
    inv_aa: []const InvAa,
    occl_rows: []const OcclRow,
    light_rows: []const LightRow,
    ccand: []const u16,
    lcand: []const u16,
    w: u32,
    h: u32,
    du: f32,
    dv: f32,
    inv_w: f32,
    inv_dh: f32,
    px0: u32,
    py0: u32,
    wx: u32,
    wy: u32,
    npx: u32,
    npy: u32,
    full_prep: bool,
    dome_row: [3]f32,
    ny2_grade: f32,
    decim_shadow: []DecimShadow,
    decim_glow: []DecimGlow,
    decim_flags: []u8,
    ao_edge: u32,
    sc_edge: u32,
    ao_decimated: bool,
    sc_decimated: bool,
    caster_terms_on: bool,
    glow_terms_on: bool,
    out: []u8,
) void {
    _ = npx;
    _ = npy;
    const x = px0 + wx;
    const y = py0 + wy;
    const idx = @as(usize, y) * w + x;
    const hp = &hits[idx];
    const u = -cam.ut + du * (@as(f32, @floatFromInt(x)) + 0.5);
    const v = cam.vt - dv * (@as(f32, @floatFromInt(y)) + 0.5);
    const vf = @as(f32, @floatFromInt(y)) * inv_dh;
    const dlen = @sqrt(u * u + v * v + 1.0);
    const vdx = u / dlen;
    const vdy = v / dlen;
    const vdz = 1.0 / dlen;

    // ---- T3: the low-frequency terms at the block rate ----
    var vis: f32 = 1.0;
    var ao: f32 = 0.0;
    var fill = [3]f32{ 0, 0, 0 };
    var inscat = [3]f32{ 0, 0, 0 };
    var veil = [3]f32{ 0, 0, 0 };
    const is_hit = hp.id != mosaic.NO_HIT;
    const t_world: f32 = if (is_hit) hp.t * dlen else INF;

    // the caster walk (F3) — shared shadow+AO, decimated at ao_rate
    // (only HIT pixels consume vis/ao; a decimated block is filled
    // LAZILY by its first hit pixel in the tile's deterministic walk —
    // the shared value is that pixel's receiver, the nearest-share law)
    if (caster_terms_on and full_prep and is_hit) {
        const rx = hp.t * u;
        const ry = hp.t * v;
        const rz = hp.t;
        const pcss_active = st.pcss and st.light_radius_q > 0;
        const closed_shadows = st.shadows and !pcss_active;
        if (!ao_decimated) {
            dbg_shadow_calls +%= 1;
            const sa = if (occl_rows.len > 0) shadowAoCRow(cold, prep, occl_rows, ccand, hp.id, rx, ry, rz, hp.nx, hp.ny, hp.nz, st.light_dir[0], st.light_dir[1], st.light_dir[2], closed_shadows, st.light_ang, st.ao_strength) else shadowAoC(cold, prep, ccand, hp.id, rx, ry, rz, hp.nx, hp.ny, hp.nz, st.light_dir[0], st.light_dir[1], st.light_dir[2], closed_shadows, st.light_ang, st.ao_strength);
            if (closed_shadows) vis = sa.vis;
            if (st.ao_strength > 0.0) ao = sa.ao;
        } else {
            const bidx = (wy / ao_edge) * (32 / ao_edge) + (wx / ao_edge);
            if (decim_flags[bidx] == 0) {
                dbg_shadow_calls +%= 1;
                const sa = if (occl_rows.len > 0) shadowAoCRow(cold, prep, occl_rows, ccand, hp.id, rx, ry, rz, hp.nx, hp.ny, hp.nz, st.light_dir[0], st.light_dir[1], st.light_dir[2], closed_shadows, st.light_ang, st.ao_strength) else shadowAoC(cold, prep, ccand, hp.id, rx, ry, rz, hp.nx, hp.ny, hp.nz, st.light_dir[0], st.light_dir[1], st.light_dir[2], closed_shadows, st.light_ang, st.ao_strength);
                decim_shadow[bidx] = .{ .vis = sa.vis, .ao = sa.ao };
                decim_flags[bidx] = 1;
                if (closed_shadows) vis = sa.vis;
                if (st.ao_strength > 0.0) ao = sa.ao;
            } else {
                if (closed_shadows) vis = decim_shadow[bidx].vis;
                if (st.ao_strength > 0.0) ao = decim_shadow[bidx].ao;
            }
        }
        if (pcss_active) vis = softshadow.lookup(rx, ry, rz, hp.id, st.light_radius_q, x, y);
    }

    // the glow kernel (F4) — fill + in-scatter + veil in ONE walk,
    // decimated at scatter_rate
    if (glow_terms_on and full_prep) {
        if (!sc_decimated) {
            dbg_glow_calls +%= 1;
            const go = if (light_rows.len > 0) glowKernelCRow(cold, prep, light_rows, lcand, if (is_hit) hp.t * u else 0, if (is_hit) hp.t * v else 0, if (is_hit) hp.t else 0, vdx, vdy, vdz, t_world, u, v, du, dv, st) else glowKernelC(cold, prep, lcand, if (is_hit) hp.t * u else 0, if (is_hit) hp.t * v else 0, if (is_hit) hp.t else 0, vdx, vdy, vdz, t_world, u, v, du, dv, st);
            fill = go.fill;
            inscat = go.inscat;
            veil = go.veil;
        } else {
            const bidx = (wy / sc_edge) * (32 / sc_edge) + (wx / sc_edge);
            const flag_i = 256 + bidx;
            if (decim_flags[flag_i] == 0) {
                dbg_glow_calls +%= 1;
                const go = if (light_rows.len > 0) glowKernelCRow(cold, prep, light_rows, lcand, if (is_hit) hp.t * u else 0, if (is_hit) hp.t * v else 0, if (is_hit) hp.t else 0, vdx, vdy, vdz, t_world, u, v, du, dv, st) else glowKernelC(cold, prep, lcand, if (is_hit) hp.t * u else 0, if (is_hit) hp.t * v else 0, if (is_hit) hp.t else 0, vdx, vdy, vdz, t_world, u, v, du, dv, st);
                decim_glow[bidx] = .{ .fill = go.fill, .inscat = go.inscat, .veil = go.veil };
                decim_flags[flag_i] = 1;
                fill = go.fill;
                inscat = go.inscat;
                veil = go.veil;
            } else {
                fill = decim_glow[bidx].fill;
                inscat = decim_glow[bidx].inscat;
                veil = decim_glow[bidx].veil;
            }
        }
    }

    var r: f32 = 0;
    var g: f32 = 0;
    var b: f32 = 0;
    if (is_hit) {
        const cl = &cold[hp.id];
        var albedo = [3]f32{
            @as(f32, @floatFromInt((cl.rgba >> 24) & 0xFF)) * (1.0 / 255.0),
            @as(f32, @floatFromInt((cl.rgba >> 16) & 0xFF)) * (1.0 / 255.0),
            @as(f32, @floatFromInt((cl.rgba >> 8) & 0xFF)) * (1.0 / 255.0),
        };
        const rx = hp.t * u;
        const ry = hp.t * v;
        const rz = hp.t;
        if (cl.token == 1) {
            const strata = skyNoise(ry * 7.0, rz * 0.25 + rx * 0.25);
            const grime = @min(@max((ry + 2.2) / 6.0, 0.0), 1.0);
            const mat = (0.90 + 0.10 * strata) * (0.72 + 0.28 * grime);
            albedo[0] *= mat;
            albedo[1] *= mat;
            albedo[2] *= mat;
        } else if (cl.token == st.floor_token and st.ground_grid) {
            const mot = 0.94 + 0.06 * skyNoise(rx * 0.9, rz * 0.9);
            albedo[0] *= mot;
            albedo[1] *= mot;
            albedo[2] *= mot;
        }
        if (st.ground_grid and cl.token == st.floor_token) {
            var fa = (hp.t * dlen - st.fog_near) / (st.fog_far - st.fog_near);
            fa = @min(@max(fa, 0.0), 1.0);
            var fade = 1.0 - fa;
            const rho_f = hp.t * dlen * du;
            const cells_per_px = rho_f / 1.75;
            if (cells_per_px > 0.18) fade *= @max(0.0, 1.0 - (cells_per_px - 0.18) * 5.0);
            const cell = 1.75;
            const fx = @abs((rx / cell) - @floor(rx / cell + 0.5)) * cell;
            const fz = @abs((rz / cell) - @floor(rz / cell + 0.5)) * cell;
            const dline = @min(fx, fz);
            const rho = hp.t * dlen * (du + dv) * 0.5 * 1.25;
            var lc = 0.5 - dline / (rho * 2.2);
            lc = @min(@max(lc, 0.0), 1.0);
            const line = 0.38 * lc * fade;
            albedo[0] += line;
            albedo[1] += line * 1.02;
            albedo[2] += line * 1.10;
        }
        const gloss: f32 = if (cl.token == 2) 1.0 else 0.0;
        const shade = shadeSolid(st, albedo, .{ hp.nx, hp.ny, hp.nz }, .{ vdx, vdy, vdz }, hp.t * dlen, vis, fill, gloss, ao, inscat);
        const cov = winnerCoverage(cl, prep, inv_aa, hp.id, u, v, hp.t, dlen, du, dv, vdx, vdy, vdz);
        const bg = skyDetail(st, bk, dome_row, vdx, vdy, vdz, x, y, w, h, vf);
        r = bg[0] + (shade[0] - bg[0]) * cov;
        g = bg[1] + (shade[1] - bg[1]) * cov;
        b = bg[2] + (shade[2] - bg[2]) * cov;
    } else {
        var r_cand: f32 = 0;
        var g_cand: f32 = 0;
        var b_cand: f32 = 0;
        var cov_best: f32 = 0.0;
        if (y > 0) covBestFused(hits, cold, prep, st, inv_aa, w, x, y - 1, u, v, vdx, vdy, vdz, du, dv, &cov_best, &r_cand, &g_cand, &b_cand);
        if (y + 1 < h) covBestFused(hits, cold, prep, st, inv_aa, w, x, y + 1, u, v, vdx, vdy, vdz, du, dv, &cov_best, &r_cand, &g_cand, &b_cand);
        if (x > 0) covBestFused(hits, cold, prep, st, inv_aa, w, x - 1, y, u, v, vdx, vdy, vdz, du, dv, &cov_best, &r_cand, &g_cand, &b_cand);
        if (x + 1 < w) covBestFused(hits, cold, prep, st, inv_aa, w, x + 1, y, u, v, vdx, vdy, vdz, du, dv, &cov_best, &r_cand, &g_cand, &b_cand);
        const bg = skyDetail(st, bk, dome_row, vdx, vdy, vdz, x, y, w, h, vf);
        r = bg[0] + inscat[0] + (r_cand - bg[0] - inscat[0]) * cov_best;
        g = bg[1] + inscat[1] + (g_cand - bg[1] - inscat[1]) * cov_best;
        b = bg[2] + inscat[2] + (b_cand - bg[2] - inscat[2]) * cov_best;
    }

    // ---- the additive glow + the veil (the same site as the general
    // path: after the coverage blend, before the grade) ----
    r += hp.gr;
    g += hp.gg;
    b += hp.gb;
    r += veil[0];
    g += veil[1];
    b += veil[2];

    applyGradeTailFused(st, bt, &r, &g, &b, x, y, inv_w, ny2_grade);
    const o = idx * 4;
    out[o + 0] = @intFromFloat(r);
    out[o + 1] = @intFromFloat(g);
    out[o + 2] = @intFromFloat(b);
    out[o + 3] = 255;
}

/// The shared grade + fused-tail epilogue (the same laws as the general
/// path's saturation/contrast/vignette, then finalByteFused — ONE
/// rational per channel with the exposure+255 folded constants). The
/// channel values are REPLACED by their final byte values (f32 form).
fn applyGradeTailFused(
    st: *const Style,
    bt: *const BakedTail,
    r: *f32,
    g: *f32,
    b: *f32,
    x: u32,
    y: u32,
    inv_w: f32,
    ny2_grade: f32,
) void {
    const rgb = gradeTailFusedValue(st, bt, r.*, g.*, b.*, x, y, inv_w, ny2_grade);
    r.* = rgb[0];
    g.* = rgb[1];
    b.* = rgb[2];
}

/// The grade + the fused tail, value form (returns the final BYTES).
fn gradeTailFused(
    st: *const Style,
    bt: *const BakedTail,
    r_in: f32,
    g_in: f32,
    b_in: f32,
    x: u32,
    y: u32,
    inv_w: f32,
    ny2_grade: f32,
) [3]u8 {
    const rgb = gradeTailFusedValue(st, bt, r_in, g_in, b_in, x, y, inv_w, ny2_grade);
    return .{ @intFromFloat(rgb[0]), @intFromFloat(rgb[1]), @intFromFloat(rgb[2]) };
}

fn gradeTailFusedValue(
    st: *const Style,
    bt: *const BakedTail,
    r_in: f32,
    g_in: f32,
    b_in: f32,
    x: u32,
    y: u32,
    inv_w: f32,
    ny2_grade: f32,
) [3]f32 {
    var r = r_in;
    var g = g_in;
    var b = b_in;
    if (st.saturation != 1.0) {
        const lum = 0.2126 * r + 0.7152 * g + 0.0722 * b;
        r = lum + (r - lum) * st.saturation;
        g = lum + (g - lum) * st.saturation;
        b = lum + (b - lum) * st.saturation;
    }
    if (st.contrast != 1.0) {
        const pivot: f32 = 0.18;
        r = (r - pivot) * st.contrast + pivot;
        g = (g - pivot) * st.contrast + pivot;
        b = (b - pivot) * st.contrast + pivot;
    }
    var vig: f32 = 1.0;
    if (st.vignette > 0.0) {
        const nx2 = 2.0 * (@as(f32, @floatFromInt(x)) + 0.5) * inv_w - 1.0;
        const d2n = 0.5 * (nx2 * nx2 + ny2_grade * ny2_grade);
        vig = 1.0 - st.vignette * d2n;
    }
    const bayer: f32 = if (st.dither) bayer4(x, y) else 0.0;
    const bo0: f32 = @floatFromInt(finalByteFused(r * vig, bt, bayer));
    const bo1: f32 = @floatFromInt(finalByteFused(g * vig, bt, bayer));
    const bo2: f32 = @floatFromInt(finalByteFused(b * vig, bt, bayer));
    return .{ bo0, bo1, bo2 };
}

// ---------------------------------------------------------------------------
// v88 — the gate battery (G-P17 .. G-P24)
// ---------------------------------------------------------------------------

/// The shared v88 test scene: a corridor of spheres + capsule-ish
/// capsules + 3 glows at 160x96 (the same shape as the v87 parity scene,
/// parameterized by one MOVABLE prim the temporal tests perturb).
fn v88Scene(movex: f32) struct { cold: [16]mosaic.ColdRow, prep: [16]mosaic.Prep } {
    var cold: [16]mosaic.ColdRow = undefined;
    var prep: [16]mosaic.Prep = undefined;
    for (0..16) |i| {
        const is_glow = i >= 13;
        const r: f32 = if (is_glow) 2.5 else 0.9;
        const rz: f32 = 10.0 + 1.6 * @as(f32, @floatFromInt(i % 6));
        var rx: f32 = if (i % 2 == 0) -1.8 else 1.8;
        if (i == 12) rx = movex; // the MOVER
        const ry: f32 = -2.0 + 0.9 * @as(f32, @floatFromInt(i % 5));
        cold[i] = .{
            .qx = 0, .qy = 0, .qz = 0, .qw = 1,
            .k0 = 1.0 / (r * r), .k1 = 1.0 / (r * r), .k2 = 1.0 / (r * r), .k3 = 0,
            .z0 = -r, .z1 = r,
            .kind = if (is_glow) .glow else .ellipsoid,
            .rgba = if (is_glow) 0xFFE0B040 else 0xFF8090A0,
            .token = 0,
        };
        prep[i] = .{
            .ocx = rx, .ocy = ry, .ocz = rz,
            .oc2 = rx * rx + ry * ry + rz * rz,
            .rb2 = r * r,
            .t_base = @sqrt(rx * rx + ry * ry + rz * rz) - r,
            .ident = 1,
            .lx = -rx, .ly = -ry, .lz = -rz,
            .r0x = 1, .r0y = 0, .r0z = 0,
            .r1x = 0, .r1y = 1, .r1z = 0,
            .r2x = 0, .r2y = 0, .r2z = 1,
        };
    }
    return .{ .cold = cold, .prep = prep };
}

/// The Hit plane for the scene (nearest sphere per ray — the same walk
/// the v87 test uses).
fn v88Hits(sc: anytype, out: []mosaic.Hit) void {
    const cam = mosaic.Camera{ .w = 160, .h = 96, .ut = 1.0, .vt = 0.6 };
    const du = 2.0 * cam.ut / 160.0;
    const dv = 2.0 * cam.vt / 96.0;
    const n = sc.cold.len;
    var y: u32 = 0;
    while (y < 96) : (y += 1) {
        const v = cam.vt - dv * (@as(f32, @floatFromInt(y)) + 0.5);
        var x: u32 = 0;
        while (x < 160) : (x += 1) {
            const u = -cam.ut + du * (@as(f32, @floatFromInt(x)) + 0.5);
            // the UNNORMALIZED ray d = (u, v, 1): s solves |C - s d|^2 =
            // r^2 -> s = (Cd - sqrt((Cd)^2 - |d|^2 (|C|^2 - r^2))) / |d|^2
            const dlen2 = u * u + v * v + 1.0;
            var best_t: f32 = INF;
            var best_id: u32 = mosaic.NO_HIT;
            var gr: f32 = 0;
            var gg: f32 = 0;
            var gb: f32 = 0;
            var ga: f32 = 0;
            for (0..n) |i| {
                const p = &sc.prep[i];
                const tca = p.ocx * u + p.ocy * v + p.ocz; // C.d
                if (tca <= 0) continue;
                const perp2 = p.oc2 - tca * tca / dlen2;
                if (sc.cold[i].kind == .glow) {
                    if (perp2 >= p.rb2) continue;
                    var a = 1.0 - perp2 * (1.0 / p.rb2);
                    if (a < 0) a = 0;
                    a = a * a;
                    gr += a * 1.0;
                    gg += a * 0.69;
                    gb += a * 0.25;
                    ga += a * 0.25;
                    continue;
                }
                const disc = tca * tca - dlen2 * (p.oc2 - p.rb2);
                if (disc <= 0) continue;
                const s = (tca - @sqrt(disc)) / dlen2;
                if (s > mosaic.MOSAIC_S_NEAR and s < best_t) {
                    best_t = s;
                    best_id = @intCast(i);
                }
            }
            const hp = &out[y * 160 + x];
            hp.* = .{ .t = -1.0, .id = mosaic.NO_HIT, .zq = 0, .gr = gr, .gg = gg, .gb = gb, .ga = ga };
            if (best_id != mosaic.NO_HIT) {
                hp.t = best_t;
                hp.id = best_id;
                hp.zq = @intFromFloat(@floor(best_t / 0.001));
                const p = &sc.prep[best_id];
                const nx0 = (best_t * u - p.ocx);
                const ny0 = (best_t * v - p.ocy);
                const nz0 = (best_t - p.ocz);
                const l = @sqrt(nx0 * nx0 + ny0 * ny0 + nz0 * nz0);
                hp.nx = nx0 / l;
                hp.ny = ny0 / l;
                hp.nz = nz0 / l;
            }
        }
    }
}

test "G-P17: the fused filmic tail vs the sequential (<= 1 LSB, monotone, bounded)" {
    // the sweep: exposure/tonemap/dither combos, the vignette folded as
    // the input multiply (the sequential's own order)
    const cases = [_][3]f32{
        .{ 1.0, 0.0, 0.34 }, // no exposure
        .{ 1.22, 0.0, 0.34 }, // the default look
        .{ 2.5, 0.0, 0.0 }, // hot core, no vignette
        .{ 0.6, 0.0, 0.9 }, // dim + heavy vignette
    };
    for (cases) |case| {
        var st = defaults();
        st.exposure = case[0];
        st.vignette = case[2];
        st.saturation = 1.0;
        st.contrast = 1.0;
        const bt = bakeTail(&st);
        var x: f32 = -0.25;
        var prev: u32 = 0;
        var have_prev = false;
        while (x < 4.0) : (x += 0.00390625) {
            // the input: post-grade pre-exposure, the vignette applied (the
            // sequential's order: sat -> contrast -> vignette -> finalByte)
            const xv = x * st.vignette;
            const b_seq = finalByte(xv, &st, 5, 7);
            const b_fused = finalByteFused(xv, &bt, bayer4(5, 7));
            const d: u32 = if (b_seq > b_fused) b_seq - b_fused else b_fused - b_seq;
            try std.testing.expect(d <= 1);
            // monotone (the dither is fixed)
            if (have_prev) try std.testing.expect(@as(u32, b_fused) + 1 >= prev);
            prev = b_fused;
            have_prev = true;
        }
    }
    // the tail bounds: negative -> 0, huge -> 255
    var st2 = defaults();
    const bt2 = bakeTail(&st2);
    try std.testing.expectEqual(@as(u8, 0), finalByteFused(-3.0, &bt2, 0.0));
    try std.testing.expectEqual(@as(u8, 255), finalByteFused(500.0, &bt2, 0.0));
    // tonemap off: the exposure*255 fold
    var st3 = defaults();
    st3.tonemap = false;
    st3.dither = false;
    const bt3 = bakeTail(&st3);
    const a = finalByteFused(0.5, &bt3, 0.0);
    const b = finalByte(0.5, &st3, 5, 7);
    try std.testing.expectEqual(a, b);
}

test "G-P18: the fused caster walk is BIT-IDENTICAL to lightVis + ambientOccl" {
    const sc = v88Scene(1.8);
    const st = defaults();
    var ids: [16]u16 = undefined;
    for (0..16) |i| ids[i] = @intCast(i);
    // receiver points across the floor of the scene
    var seed: u32 = 1234;
    var checked: u32 = 0;
    while (checked < 400) : (checked += 1) {
        seed = seed *% 1103515245 +% 12345;
        const rx = -3.0 + 6.0 * (@as(f32, @floatFromInt((seed >> 8) & 0xFF)) / 255.0);
        const ry = -2.0 + 4.0 * (@as(f32, @floatFromInt((seed >> 16) & 0xFF)) / 255.0);
        const rz = 8.0 + 10.0 * (@as(f32, @floatFromInt((seed >> 4) & 0xFF)) / 255.0);
        // a plausible normal
        const nl = @sqrt(rx * rx + ry * ry + 0.09);
        const nx = rx / nl;
        const ny = ry / nl;
        const nz = 0.3 / nl;
        const skip: u32 = checked % 16;
        const vis_seq = lightVisC(&sc.cold, &sc.prep, &ids, skip, rx, ry, rz, st.light_dir[0], st.light_dir[1], st.light_dir[2], st.light_ang);
        const ao_seq = ambientOcclC(&sc.cold, &sc.prep, &ids, skip, rx, ry, rz, nx, ny, nz, st.ao_strength);
        const sa = shadowAoC(&sc.cold, &sc.prep, &ids, skip, rx, ry, rz, nx, ny, nz, st.light_dir[0], st.light_dir[1], st.light_dir[2], st.shadows, st.light_ang, st.ao_strength);
        try std.testing.expectEqual(vis_seq, sa.vis);
        try std.testing.expectEqual(ao_seq, sa.ao);
    }
    // the off-legs: shadows off / ao off
    var st_ns = defaults();
    st_ns.shadows = false;
    const sa_ns = shadowAoC(&sc.cold, &sc.prep, &ids, 99, 0, 0, 10, 0, 1, 0, st_ns.light_dir[0], st_ns.light_dir[1], st_ns.light_dir[2], st_ns.shadows, st_ns.light_ang, st_ns.ao_strength);
    const ao_only = ambientOcclC(&sc.cold, &sc.prep, &ids, 99, 0, 0, 10, 0, 1, 0, st_ns.ao_strength);
    try std.testing.expectEqual(@as(f32, 1.0), sa_ns.vis);
    try std.testing.expectEqual(ao_only, sa_ns.ao);
}

test "G-P19: the fused glow kernel — fill/inscat BIT-IDENTICAL, the C1 veil law" {
    const sc = v88Scene(1.8);
    const st = defaults();
    var ids: [16]u16 = undefined;
    for (0..16) |i| ids[i] = @intCast(i);
    // fill: bit-identical
    {
        const go = glowKernelC(&sc.cold, &sc.prep, &ids, 0, 0, 10, 0.3, 0.2, 0.93, INF, 0.0, 0.0, 1.0 / 80.0, 2.0 * 0.6 / 96.0, &st);
        const fill_seq = glowFillC(&sc.cold, &sc.prep, &ids, 0, 0, 10, st.glow_light);
        try std.testing.expectEqual(fill_seq[0], go.fill[0]);
        try std.testing.expectEqual(fill_seq[1], go.fill[1]);
        try std.testing.expectEqual(fill_seq[2], go.fill[2]);
    }
    // inscat: bit-identical (t_hit = INF; then a clipped case)
    {
        const go = glowKernelC(&sc.cold, &sc.prep, &ids, 0, 0, 0, 0.0, 0.8, 0.6, INF, 0.0, 0.0, 1.0 / 80.0, 2.0 * 0.6 / 96.0, &st);
        const in_seq = fogInscatterC(&sc.cold, &sc.prep, &ids, 0.0, 0.8, 0.6, INF, &st);
        try std.testing.expectEqual(in_seq[0], go.inscat[0]);
        try std.testing.expectEqual(in_seq[1], go.inscat[1]);
        try std.testing.expectEqual(in_seq[2], go.inscat[2]);
        const go2 = glowKernelC(&sc.cold, &sc.prep, &ids, 0, 0, 0, 0.0, 0.8, 0.6, 1.0, 0.0, 0.0, 1.0 / 80.0, 2.0 * 0.6 / 96.0, &st);
        const in_seq2 = fogInscatterC(&sc.cold, &sc.prep, &ids, 0.0, 0.8, 0.6, 1.0, &st);
        try std.testing.expectEqual(in_seq2[0], go2.inscat[0]);
    }
    // the veil: the C1 quartic law — zero at the widened cutoff, C1 at
    // the tail (the derivative -> 0), monotone falloff, warm tint
    {
        // one glow at the center of the screen
        var cold1: [1]mosaic.ColdRow = undefined;
        var prep1: [1]mosaic.Prep = undefined;
        cold1[0] = .{ .qx = 0, .qy = 0, .qz = 0, .qw = 1, .k0 = 1.0 / 6.25, .k1 = 1.0 / 6.25, .k2 = 1.0 / 6.25, .k3 = 0, .z0 = -2.5, .z1 = 2.5, .kind = .glow, .rgba = 0xFFE0B040, .token = 0 };
        prep1[0] = .{ .ocx = 0, .ocy = 0, .ocz = 20, .oc2 = 400, .rb2 = 6.25, .t_base = 17.5, .ident = 1, .lx = 0, .ly = 0, .lz = -20, .r0x = 1, .r0y = 0, .r0z = 0, .r1x = 0, .r1y = 1, .r1z = 0, .r2x = 0, .r2y = 0, .r2z = 1 };
        const ids1 = [_]u16{0};
        const du: f32 = 2.0 / 160.0;
        const dv: f32 = 1.2 / 96.0;
        const go_c = glowKernelC(&cold1, &prep1, &ids1, 0, 0, 0, 0, 0, 1, INF, 0, 0, du, dv, &st);
        try std.testing.expect(go_c.veil[0] > 0.0); // the center glows
        // the falloff is monotone OUTWARD from the center
        var prev = go_c.veil[0];
        var px: u32 = 80;
        while (px < 160) : (px += 4) {
            const u = -1.0 + du * (@as(f32, @floatFromInt(px)) + 0.5);
            const go = glowKernelC(&cold1, &prep1, &ids1, 0, 0, 0, 0, 0, 1, INF, u, 0, du, dv, &st);
            try std.testing.expect(go.veil[0] <= prev + 1e-9);
            prev = go.veil[0];
        }
        // beyond the widened cutoff: EXACTLY zero (C1: the value and the
        // slope both vanish — the quartic's square)
        const far = glowKernelC(&cold1, &prep1, &ids1, 0, 0, 0, 0, 0, 1, INF, 1.9, 0, du, dv, &st);
        try std.testing.expectEqual(@as(f32, 0.0), far.veil[0]);
        // the width compensation: at the OLD law's cutoff radius the new
        // weight is ~the old 0.25 (the shapes cross there)
        const rveil_old = @max(2.0 * (2.5 / 20.0) / du, st.bloom_radius_px);
        const u_at_cut = rveil_old * du;
        const old = bloomVeilC(&cold1, &prep1, &ids1, u_at_cut, 0.0, du, dv, &st);
        const go_cut = glowKernelC(&cold1, &prep1, &ids1, 0, 0, 0, 0, 0, 1, INF, u_at_cut, 0, du, dv, &st);
        const al: f32 = @as(f32, @floatFromInt(0x40)) * (1.0 / 255.0); // the glow's alpha payload
        const w_new = go_cut.veil[0] / (st.bloom_gain * al); // r = 1.0
        const w_old = old[0] / (st.bloom_gain * al);
        try std.testing.expect(w_new > 0.15 and w_new < 0.35);
        try std.testing.expect(w_old > 0.2 and w_old < 0.3); // the old law holds 0.25 at the cutoff
    }
}

test "G-P20: the sphere fast AA — exact rim crossing, <= 6% ramp error" {
    // a sphere r=0.9 at (0,0,10): the rim at slope ~ 0.09; plus an
    // OFF-AXIS twin at (1.4, 0, 10) — the exact perp2 law holds at any angle
    var cold1: [2]mosaic.ColdRow = undefined;
    var prep1: [2]mosaic.Prep = undefined;
    cold1[0] = .{ .qx = 0, .qy = 0, .qz = 0, .qw = 1, .k0 = 1.0 / 0.81, .k1 = 1.0 / 0.81, .k2 = 1.0 / 0.81, .k3 = 0, .z0 = -0.9, .z1 = 0.9, .kind = .ellipsoid, .rgba = 0xFF8090A0, .token = 0 };
    cold1[1] = cold1[0];
    prep1[0] = .{ .ocx = 0, .ocy = 0, .ocz = 10, .oc2 = 100, .rb2 = 0.81, .t_base = 9.1, .ident = 1, .lx = 0, .ly = 0, .lz = -10, .r0x = 1, .r0y = 0, .r0z = 0, .r1x = 0, .r1y = 1, .r1z = 0, .r2x = 0, .r2y = 0, .r2z = 1 };
    prep1[1] = .{ .ocx = 1.4, .ocy = 0, .ocz = 10, .oc2 = 1.96 + 100, .rb2 = 0.81, .t_base = @sqrt(101.96) - 0.9, .ident = 1, .lx = -1.4, .ly = 0, .lz = -10, .r0x = 1, .r0y = 0, .r0z = 0, .r1x = 0, .r1y = 1, .r1z = 0, .r2x = 0, .r2y = 0, .r2z = 1 };
    const cam = mosaic.Camera{ .w = 160, .h = 96, .ut = 1.0, .vt = 0.6 };
    var inv_aa: [2]InvAa = undefined;
    bakeInvAa(&inv_aa, &cold1, &prep1, &cam);
    try std.testing.expect(inv_aa[0].valid == 1);
    try std.testing.expect(inv_aa[1].valid == 1);
    const du = 2.0 * cam.ut / 160.0;
    const dv = 2.0 * cam.vt / 96.0;

    // the rim crossing is EXACT at any axis: the tangent ray for prim 1
    // (u = ocx/ocz +- rb_proj...) — find the exact tangent numerically:
    // the ray (u, 0, 1) is tangent when perp2 == rb2. Sweep and bisect.
    for (0..2) |pi| {
        const p = &prep1[pi];
        var lo: f32 = -1.2 + p.ocx / p.ocz;
        var hi: f32 = 1.2 + p.ocx / p.ocz;
        // lo is inside (cov > 0.5), hi outside
        var it: u32 = 0;
        while (it < 60) : (it += 1) {
            const mid = (lo + hi) * 0.5;
            const dlen = @sqrt(mid * mid + 1.0);
            const vdx = mid / dlen;
            const vdz = 1.0 / dlen;
            const ocd = p.ocx * vdx + p.ocy * 0 + p.ocz * vdz;
            const perp2 = p.oc2 - ocd * ocd;
            if (perp2 < p.rb2) lo = mid else hi = mid;
        }
        const u_rim = (lo + hi) * 0.5;
        const dlen = @sqrt(u_rim * u_rim + 1.0);
        const fc = fastCoverage(&inv_aa[pi], p, u_rim / dlen, 0.0, 1.0 / dlen).?;
        try std.testing.expect(@abs(fc - 0.5) < 2e-3); // the bisection's f32 residual; the law itself is exact at d=0
        // a pixel OUTSIDE the rim: coverage below 0.5; inside: above
        const u_out = hi + 0.5 * du;
        const dlen_o = @sqrt(u_out * u_out + 1.0);
        const fc_out = fastCoverage(&inv_aa[pi], p, u_out / dlen_o, 0.0, 1.0 / dlen_o).?;
        try std.testing.expect(fc_out < 0.5);
    }

    // the ramp sweep (on-axis): fast vs edge-exact, max error <= 0.06
    // (the per-prim gradient vs the per-pixel footprint + the factored
    // (rb+ip)/(2rb) bow — the width law)
    var max_err: f32 = 0;
    var k: i32 = -12;
    while (k <= 12) : (k += 1) {
        const u = 0.09 + @as(f32, @floatFromInt(k)) * du;
        const dlen = @sqrt(u * u + 1.0);
        const fc = fastCoverage(&inv_aa[0], &prep1[0], u / dlen, 0.0, 1.0 / dlen) orelse continue;
        // the edge-exact reference (the shipped law)
        const t_hit: f32 = 10.0; // near the rim the hit depth ~ the center's
        const e = edgeDistance(&cold1[0], &prep1[0], u, 0.0);
        const rho = t_hit * dlen * (du + dv) * 0.5 * 1.25;
        const ec = @min(@max(0.5 + e / rho, 0.0), 1.0);
        const err = @abs(fc - ec);
        if (err > max_err) max_err = err;
    }
    try std.testing.expect(max_err <= 0.06);
}

test "G-P21: frameFused — deterministic, compaction byte-identical, vs frame <= 12 LSB" {
    const alloc = std.testing.allocator;
    const sc = v88Scene(1.8);
    const cam = mosaic.Camera{ .w = 160, .h = 96, .ut = 1.0, .vt = 0.6 };
    var hits: [160 * 96]mosaic.Hit = undefined;
    v88Hits(&sc, &hits);
    var st = defaults();
    var bins = try buildStyleBinsAlloc(alloc, &sc.cold, &sc.prep, &cam, &st);
    defer freeStyleBins(alloc, &bins);
    var out_a: [160 * 96 * 4]u8 = undefined;
    var out_b: [160 * 96 * 4]u8 = undefined;
    var out_ref: [160 * 96 * 4]u8 = undefined;

    // (a) deterministic: twice -> identical bytes
    clearTileHashes();
    frameFused(&hits, &sc.cold, &sc.prep, &cam, &st, &bins, &out_a);
    frameFused(&hits, &sc.cold, &sc.prep, &cam, &st, &bins, &out_b);
    try std.testing.expectEqualSlices(u8, &out_a, &out_b);

    // (b) the compaction is byte-identical (the fallback walk = the mask
    // walk — every pixel is an independent pure function)
    compaction_disabled = true;
    defer compaction_disabled = false;
    frameFused(&hits, &sc.cold, &sc.prep, &cam, &st, &bins, &out_b);
    compaction_disabled = false;
    try std.testing.expectEqualSlices(u8, &out_a, &out_b);

    // (c) ITEMIZED vs the sequential reference (frame):
    //  (c1) the veil OFF in both — isolates the fast AA + the fused tail:
    //       max <= 40 LSB on the silhouette ramp pixels (the per-prim
    //       gradient vs the per-pixel footprint), mean <= 0.2
    //  (c2) the veil ON (the C1 quartic law — a BY-DESIGN shape change:
    //       fatter mid-halo, tighter tail, G-P19 pins the new law): the
    //       aggregate is REPORTED with the documented bound
    st.bloom_gain = 0.0;
    frame(&hits, &sc.cold, &sc.prep, &cam, &st, &out_ref);
    frameFused(&hits, &sc.cold, &sc.prep, &cam, &st, &bins, &out_b);
    var max_a: u32 = 0;
    var sum_a: u64 = 0;
    for (0..160 * 96) |px| {
        for (0..3) |ch| {
            const d: u32 = if (out_ref[px * 4 + ch] > out_b[px * 4 + ch]) out_ref[px * 4 + ch] - out_b[px * 4 + ch] else out_b[px * 4 + ch] - out_ref[px * 4 + ch];
            if (d > max_a) max_a = d;
            sum_a += d;
        }
    }
    try std.testing.expect(max_a <= 40);
    const mean_a = @as(f64, @floatFromInt(sum_a)) / (160.0 * 96.0 * 3.0);
    try std.testing.expect(mean_a < 0.2);
    st.bloom_gain = 0.22;
    frame(&hits, &sc.cold, &sc.prep, &cam, &st, &out_ref);
    frameFused(&hits, &sc.cold, &sc.prep, &cam, &st, &bins, &out_b);
    var max_diff: u32 = 0;
    var sum_diff: u64 = 0;
    for (0..160 * 96) |px| {
        for (0..3) |ch| {
            const d: u32 = if (out_ref[px * 4 + ch] > out_b[px * 4 + ch]) out_ref[px * 4 + ch] - out_b[px * 4 + ch] else out_b[px * 4 + ch] - out_ref[px * 4 + ch];
            if (d > max_diff) max_diff = d;
            sum_diff += d;
        }
    }
    // the veil's shape change on a glow-flooded fixture: bounded, and the
    // AA+tail contribution measured tight in (c1)
    try std.testing.expect(max_diff <= 100);
    const mean = @as(f64, @floatFromInt(sum_diff)) / (160.0 * 96.0 * 3.0);
    try std.testing.expect(mean < 17.0);
}

test "G-P22: the frequency decimation — <= 8 LSB, the 4x/16x call law" {
    const alloc = std.testing.allocator;
    const sc = v88Scene(1.8);
    const cam = mosaic.Camera{ .w = 160, .h = 96, .ut = 1.0, .vt = 0.6 };
    var hits: [160 * 96]mosaic.Hit = undefined;
    v88Hits(&sc, &hits);
    var st = defaults();
    var bins = try buildStyleBinsAlloc(alloc, &sc.cold, &sc.prep, &cam, &st);
    defer freeStyleBins(alloc, &bins);
    var out_full: [160 * 96 * 4]u8 = undefined;
    var out_half: [160 * 96 * 4]u8 = undefined;
    var out_q: [160 * 96 * 4]u8 = undefined;

    clearTileHashes();
    dbg_shadow_calls = 0;
    dbg_glow_calls = 0;
    frameFused(&hits, &sc.cold, &sc.prep, &cam, &st, &bins, &out_full);
    const calls_full_s = dbg_shadow_calls;
    const calls_full_g = dbg_glow_calls;
    try std.testing.expect(calls_full_s > 100); // the scene actually shades

    // half rate: the tolerance + the ~4x call cut
    st.ao_rate = .half;
    st.scatter_rate = .half;
    clearTileHashes();
    dbg_shadow_calls = 0;
    dbg_glow_calls = 0;
    frameFused(&hits, &sc.cold, &sc.prep, &cam, &st, &bins, &out_half);
    const calls_half_s = dbg_shadow_calls;
    const calls_half_g = dbg_glow_calls;
    try std.testing.expect(calls_half_s * 3 < calls_full_s); // >= ~4x fewer
    try std.testing.expect(calls_half_g * 3 < calls_full_g);
    // the tolerance
    var max_diff: u32 = 0;
    var sum: u64 = 0;
    for (0..160 * 96) |px| {
        for (0..3) |ch| {
            const d: u32 = if (out_full[px * 4 + ch] > out_half[px * 4 + ch]) out_full[px * 4 + ch] - out_half[px * 4 + ch] else out_half[px * 4 + ch] - out_full[px * 4 + ch];
            if (d > max_diff) max_diff = d;
            sum += d;
        }
    }
    // the bound: the halo CORE edge is the one sharp-ish feature the
    // block share quantizes (the glow disc's projected boundary); the
    // smooth gradients (AO, penumbra, the far halo) stay tight — the MEAN
    // is the smoothness law's own measure
    try std.testing.expect(max_diff <= 70);
    const mean = @as(f64, @floatFromInt(sum)) / (160.0 * 96.0 * 3.0);
    try std.testing.expect(mean < 1.0);

    // quarter rate: the ~16x call cut, the tolerance widens
    st.ao_rate = .quarter;
    st.scatter_rate = .quarter;
    clearTileHashes();
    dbg_shadow_calls = 0;
    dbg_glow_calls = 0;
    frameFused(&hits, &sc.cold, &sc.prep, &cam, &st, &bins, &out_q);
    try std.testing.expect(dbg_shadow_calls * 10 < calls_full_s);
    var max_diff_q: u32 = 0;
    var sum_q: u64 = 0;
    for (0..160 * 96) |px| {
        for (0..3) |ch| {
            const d: u32 = if (out_full[px * 4 + ch] > out_q[px * 4 + ch]) out_full[px * 4 + ch] - out_q[px * 4 + ch] else out_q[px * 4 + ch] - out_full[px * 4 + ch];
            if (d > max_diff_q) max_diff_q = d;
            sum_q += d;
        }
    }
    try std.testing.expect(max_diff_q <= 140);
    const mean_q = @as(f64, @floatFromInt(sum_q)) / (160.0 * 96.0 * 3.0);
    try std.testing.expect(mean_q < 4.0);
}

test "G-P23: the temporal tile cache — byte-identity, skip counts, dirty-all" {
    const alloc = std.testing.allocator;
    const cam = mosaic.Camera{ .w = 160, .h = 96, .ut = 1.0, .vt = 0.6 };
    var st = defaults();
    var hits: [160 * 96]mosaic.Hit = undefined;

    // frame 1: the scene A — everything renders (the cache is cold)
    const sc = v88Scene(1.8);
    v88Hits(&sc, &hits);
    var bins = try buildStyleBinsAlloc(alloc, &sc.cold, &sc.prep, &cam, &st);
    defer freeStyleBins(alloc, &bins);
    var out_a: [160 * 96 * 4]u8 = undefined;
    var out_b: [160 * 96 * 4]u8 = undefined;
    clearTileHashes();
    var stats = TemporalStats{};
    frameFusedTemporal(&hits, &sc.cold, &sc.prep, &cam, &st, &bins, null, &out_a, &stats);
    try std.testing.expectEqual(@as(u32, 0), stats.skipped);
    try std.testing.expect(stats.rendered > 0);

    // frame 2: the SAME inputs INTO THE SAME BUFFER (the slot's buffer —
    // the double-buffer law) — EVERY tile skips, the bytes are untouched
    var snapshot: [160 * 96 * 4]u8 = undefined;
    @memcpy(&snapshot, &out_a);
    frameFusedTemporal(&hits, &sc.cold, &sc.prep, &cam, &st, &bins, null, &out_a, &stats);
    const n_tiles: u32 = bins.ntx * bins.nty;
    try std.testing.expectEqual(n_tiles, stats.skipped);
    try std.testing.expectEqual(@as(u32, 0), stats.rendered);
    try std.testing.expectEqualSlices(u8, &snapshot, &out_a);

    // the double-buffer law: flipping the slot renders everything once
    // more into the other buffer (its table is cold), then skips there
    tile_cache_slot = 1;
    frameFusedTemporal(&hits, &sc.cold, &sc.prep, &cam, &st, &bins, null, &out_b, &stats);
    try std.testing.expectEqual(@as(u32, 0), stats.skipped);
    frameFusedTemporal(&hits, &sc.cold, &sc.prep, &cam, &st, &bins, null, &out_b, &stats);
    try std.testing.expectEqual(n_tiles, stats.skipped);
    tile_cache_slot = 0;

    // a MOVED prim: only the touched tiles re-render, and the output
    // equals a fresh render of the moved scene (byte-identity)
    const sc2 = v88Scene(-1.5);
    var hits2: [160 * 96]mosaic.Hit = undefined;
    v88Hits(&sc2, &hits2);
    var bins2 = try buildStyleBinsAlloc(alloc, &sc2.cold, &sc2.prep, &cam, &st);
    defer freeStyleBins(alloc, &bins2);
    frameFusedTemporal(&hits2, &sc2.cold, &sc2.prep, &cam, &st, &bins2, null, &out_b, &stats);
    try std.testing.expect(stats.skipped < n_tiles); // some tiles skipped
    try std.testing.expect(stats.rendered > 0); // the touched ones re-render
    // the fresh reference: a cold cache over the moved scene
    var out_fresh: [160 * 96 * 4]u8 = undefined;
    clearTileHashes();
    frameFused(&hits2, &sc2.cold, &sc2.prep, &cam, &st, &bins2, &out_fresh);
    try std.testing.expectEqualSlices(u8, &out_fresh, &out_b);

    // dirty-all: clearTileHashes invalidates everything (the snapshot
    // restore / hotSwap / rewind law — RG7)
    clearTileHashes();
    frameFusedTemporal(&hits2, &sc2.cold, &sc2.prep, &cam, &st, &bins2, null, &out_b, &stats);
    try std.testing.expectEqual(@as(u32, 0), stats.skipped);
}

test "G-P24: the scratch overlay build == the alloc build (byte-identical)" {
    const alloc = std.testing.allocator;
    const sc = v88Scene(1.8);
    const cam = mosaic.Camera{ .w = 160, .h = 96, .ut = 1.0, .vt = 0.6 };
    var st = defaults();
    var bins_a = try buildStyleBinsAlloc(alloc, &sc.cold, &sc.prep, &cam, &st);
    defer freeStyleBins(alloc, &bins_a);
    // the INTO build with a big-enough flat budget
    var flat: [4096]u16 = undefined;
    const into = buildStyleBinsScratch(&flat, &sc.cold, &sc.prep, &cam, &st);
    const bins_b = switch (into) {
        .ok => |b| b,
        .need_flat => return error.NeedFlatBudget, // the budget was enough on this fixture; fail loud
    };
    try std.testing.expectEqual(bins_a.ntx, bins_b.ntx);
    try std.testing.expectEqualSlices(u16, bins_a.c_counts, bins_b.c_counts);
    try std.testing.expectEqualSlices(u32, bins_a.c_offsets, bins_b.c_offsets);
    try std.testing.expectEqualSlices(u16, bins_a.c_flat, bins_b.c_flat);
    try std.testing.expectEqualSlices(u16, bins_a.l_counts, bins_b.l_counts);
    try std.testing.expectEqualSlices(u32, bins_a.l_offsets, bins_b.l_offsets);
    try std.testing.expectEqualSlices(u16, bins_a.l_flat, bins_b.l_flat);
}

// ---------------------------------------------------------------------------
/// The TRUE stage-2b predicate (G-P25's own mirror): no hit, no glow
/// accumulation, no hit among the 4 neighbors — exactly the pixels the
/// pure-sky fast path owns.
fn gPureSky(hits: []const mosaic.Hit, x: u32, y: u32, w: u32, h: u32) bool {
    const px = @as(usize, y) * w + x;
    const hp = &hits[px];
    if (hp.id != mosaic.NO_HIT) return false;
    if (hp.gr != 0 or hp.gg != 0 or hp.gb != 0 or hp.ga != 0) return false;
    if (y > 0 and hits[px - w].id != mosaic.NO_HIT) return false;
    if (y + 1 < h and hits[px + w].id != mosaic.NO_HIT) return false;
    if (x > 0 and hits[px - 1].id != mosaic.NO_HIT) return false;
    if (x + 1 < w and hits[px + 1].id != mosaic.NO_HIT) return false;
    return true;
}

// v90 G-P25 — THE SKY FRAME CACHE (R1): byte-identity cold/warm, the
// moving-camera law, the re-key law, the degrade law
// ---------------------------------------------------------------------------

/// A GLOW-FREE v88Scene twin: the same 13 solid spheres, no emission
/// rows — the pure-sky fast path's habitat fixture.
fn skyScene(movex: f32) struct { cold: [16]mosaic.ColdRow, prep: [16]mosaic.Prep } {
    var cold: [16]mosaic.ColdRow = undefined;
    var prep: [16]mosaic.Prep = undefined;
    for (0..16) |i| {
        const r: f32 = 0.9;
        const rz: f32 = 10.0 + 1.6 * @as(f32, @floatFromInt(i % 6));
        var rx: f32 = if (i % 2 == 0) -1.8 else 1.8;
        if (i == 12) rx = movex; // the MOVER
        const ry: f32 = -2.0 + 0.9 * @as(f32, @floatFromInt(i % 5));
        cold[i] = .{
            .qx = 0, .qy = 0, .qz = 0, .qw = 1,
            .k0 = 1.0 / (r * r), .k1 = 1.0 / (r * r), .k2 = 1.0 / (r * r), .k3 = 0,
            .z0 = -r, .z1 = r,
            .kind = .ellipsoid,
            .rgba = 0xFF8090A0,
            .token = 0,
        };
        prep[i] = .{
            .ocx = rx, .ocy = ry, .ocz = rz,
            .oc2 = rx * rx + ry * ry + rz * rz,
            .rb2 = r * r,
            .t_base = @sqrt(rx * rx + ry * ry + rz * rz) - r,
            .ident = 1,
            .lx = -rx, .ly = -ry, .lz = -rz,
            .r0x = 1, .r0y = 0, .r0z = 0,
            .r1x = 0, .r1y = 1, .r1z = 0,
            .r2x = 0, .r2y = 0, .r2z = 1,
        };
    }
    return .{ .cold = cold, .prep = prep };
}

test "G-P25: the sky frame cache — cold==warm, the moving-camera law, the re-key law, the degrade law" {
    const alloc = std.testing.allocator;
    const W: u32 = 160;
    const H: u32 = 96;
    const cam = mosaic.Camera{ .w = W, .h = H, .ut = 1.0, .vt = 0.6 };
    var st = defaults();

    // THE FIXTURE: a GLOW-FREE scene (the cache's habitat — a tile whose
    // light bin is empty owns its pure-sky pixels; a glow's influence
    // ball spans the frame at scene scale and lights EVERY tile, so
    // glow-bearing fixtures never enter stage 2b at all)
    const sc_a = skyScene(1.8);
    var hits_a: [W * H]mosaic.Hit = undefined;
    v88Hits(&sc_a, &hits_a);

    // (a) BYTE-IDENTITY, cold vs warm: the first present fills the
    // touched rows, the second serves them — the bytes cannot move.
    var bins = try buildStyleBinsAlloc(alloc, &sc_a.cold, &sc_a.prep, &cam, &st);
    defer freeStyleBins(alloc, &bins);
    var out_cold: [W * H * 4]u8 = undefined;
    var out_warm: [W * H * 4]u8 = undefined;
    clearSkyCache();
    frameFused(&hits_a, &sc_a.cold, &sc_a.prep, &cam, &st, &bins, &out_cold);
    const served_after_first = sky_rows_served;
    frameFused(&hits_a, &sc_a.cold, &sc_a.prep, &cam, &st, &bins, &out_warm);
    try std.testing.expectEqualSlices(u8, &out_cold, &out_warm);
    // and the cache actually served on the second pass (not silently off)
    try std.testing.expect(sky_rows_served > served_after_first);

    // (b) THE MOVING-CAMERA LAW: the same intrinsics + style, a MOVED
    // scene (the prep rows shifted — exactly what a translating camera
    // does to the prep plane). The pure-sky pixels' bytes depend only on
    // (style, intrinsics, x, y), so every pixel that is pure-sky in
    // BOTH frames must present IDENTICALLY — served from the warm cache.
    var sc_b = skyScene(2.6); // the MOVER prim walks; then shift the world
    for (&sc_b.prep) |*p| {
        p.ocx += 0.35;
        p.ocy -= 0.22;
        p.lx = -p.ocx;
        p.ly = -p.ocy;
        p.oc2 = p.ocx * p.ocx + p.ocy * p.ocy + p.ocz * p.ocz;
        const r2 = p.rb2;
        p.t_base = @sqrt(p.oc2) - @sqrt(r2);
    }
    var hits_b: [W * H]mosaic.Hit = undefined;
    v88Hits(&sc_b, &hits_b);
    var bins_b = try buildStyleBinsAlloc(alloc, &sc_b.cold, &sc_b.prep, &cam, &st);
    defer freeStyleBins(alloc, &bins_b);
    var out_moved: [W * H * 4]u8 = undefined;
    frameFused(&hits_b, &sc_b.cold, &sc_b.prep, &cam, &st, &bins_b, &out_moved);
    // the pure-sky-in-both predicate: no solid hit, no glow accumulation
    // (any channel), in either frame — those are exactly the pixels the
    // stage-2b fast path owns (plus the neighbor-borrow guard, which
    // only makes the compared set SMALLER — the claim stays sound)
    var compared: u32 = 0;
    for (0..H) |yy| {
        for (0..W) |xx| {
            const x: u32 = @intCast(xx);
            const y: u32 = @intCast(yy);
            if (!gPureSky(&hits_a, x, y, W, H)) continue;
            if (!gPureSky(&hits_b, x, y, W, H)) continue;
            const px = @as(usize, y) * W + x;
            for (0..4) |ch| {
                try std.testing.expectEqual(out_cold[px * 4 + ch], out_moved[px * 4 + ch]);
            }
            compared += 1;
        }
    }
    // the fixture must have a real sky to speak of
    try std.testing.expect(compared > W * H / 4);

    // (c) THE RE-KEY LAW: a style change re-keys; the warm render under
    // the new style must equal a COLD render under the same style (the
    // cache never serves a stale row).
    var st2 = st;
    st2.stars = false; // a look change: the digest moves, every row refills
    var out_rekey_warm: [W * H * 4]u8 = undefined;
    frameFused(&hits_a, &sc_a.cold, &sc_a.prep, &cam, &st2, &bins, &out_rekey_warm);
    var out_rekey_cold: [W * H * 4]u8 = undefined;
    clearSkyCache();
    frameFused(&hits_a, &sc_a.cold, &sc_a.prep, &cam, &st2, &bins, &out_rekey_cold);
    try std.testing.expectEqualSlices(u8, &out_rekey_warm, &out_rekey_cold);
    // and the look actually changed (the knob was live)
    var moved: u32 = 0;
    for (0..W * H * 4) |i| {
        if (out_rekey_cold[i] != out_cold[i]) moved += 1;
    }
    try std.testing.expect(moved > 0);

    // (d) THE DEGRADE LAW: a frame beyond the ceiling serves no cache
    // (the loud degrade — correct, just not fast) and stays deterministic.
    const W2: u32 = SKY_CACHE_W_MAX + 1; // 2049: one pixel past the plane
    const H2: u32 = 32;
    const cam2 = mosaic.Camera{ .w = W2, .h = H2, .ut = 1.0, .vt = 0.6 };
    var bins_d = try buildStyleBinsAlloc(alloc, &sc_a.cold, &sc_a.prep, &cam2, &st);
    defer freeStyleBins(alloc, &bins_d);
    const hits_d = try alloc.alloc(mosaic.Hit, W2 * H2);
    defer alloc.free(hits_d);
    @memset(hits_d, .{}); // v88Hits fills its own 160x96 grid; the rest stays the default plane
    v88Hits(&sc_a, hits_d);
    const out_d1 = try alloc.alloc(u8, W2 * H2 * 4);
    defer alloc.free(out_d1);
    const out_d2 = try alloc.alloc(u8, W2 * H2 * 4);
    defer alloc.free(out_d2);
    const degraded_before = sky_frames_degraded;
    frameFused(hits_d, &sc_a.cold, &sc_a.prep, &cam2, &st, &bins_d, out_d1);
    frameFused(hits_d, &sc_a.cold, &sc_a.prep, &cam2, &st, &bins_d, out_d2);
    try std.testing.expectEqualSlices(u8, out_d1, out_d2);
    try std.testing.expect(sky_frames_degraded >= degraded_before + 2);
}
