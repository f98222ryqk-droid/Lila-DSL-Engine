//! ============================================================================
//! MOSAIC — v72: the analytic pass of the Mosaic graphics layer. Born QUILL
//! (v70–71: the QUadric Intersect Lightweight Layer, rebuilt from zero after
//! the AWF retirement); renamed MOSAIC by the author's word — it joins
//! render.zig (Mosaic 2D), render3d.zig (Mosaic 3D) and drawlist.zig (the
//! Mosaic GPU feed) as the analytic pass of the one graphics layer.
//! ============================================================================
//!
//! v72 ("make it better; bold choices allowed") — three measured moves,
//! each borrowed from a different family's playbook:
//!   1. THE CAPSULE (the new kind): a segment + radius — the character-limb
//!      primitive — as a CONVEX UNION of one cylinder piece and two sphere
//!      caps, all quadratic, all closed form. The line's inside-set of a
//!      convex body is ONE interval: [min of the pieces' entries, max of
//!      the pieces' exits] — no CSG tree, no merges, ~75 flops, ONE 64 B
//!      table row (the same shape as a 3-prim cylinder+sphere composite
//!      would cost 192 B + three list entries; a meshlet capsule is ~1.4 KB
//!      of vertex stream). The seam is normal-continuous by construction
//!      (the sphere gradient at the seam circle IS the cylinder's radial
//!      gradient), so shading has no visible crease.
//!   2. THE FRONT-TO-BACK DRAW ORDER (the early-Z idea, software-side): the
//!      prims are counting-sorted per frame by a t_base bucket (near first,
//!      id-stable within a bucket — glow carries the -1e30 sentinel so
//!      emission still sums in pure id order), and the bins fill in that
//!      order. Every tile list becomes near-to-far, so the v71 skip (the
//!      provably-conservative front-to-back reject) fires on the FIRST walk
//!      instead of after a random prefix of full solves. Outputs are
//!      byte-identical unless two solids share an EXACT f32 hit t (the
//!      tie-break moves from id to (bucket, id) — pinned by G11).
//!   3. THE PROJECTED-CORNER HULL (the rasterizer's conservative bound, now
//!      per-kind): a BOX bins by the exact screen AABB of its 8 projected
//!      corners (the perspective image of a convex polytope IS the hull of
//!      its projected vertices — proven below), not its bounding sphere's
//!      tangent cone. An oblong corridor box's sphere is up to ~1.7x too
//!      fat in angle on EVERY axis; the hull hugs the actual sliver. A
//!      CAPSULE bins by the per-axis UNION of its two end spheres' exact
//!      tangent ranges (the capsule is the convex hull of its two cap
//!      balls, and hull(images) ⊆ AABB(union of per-ball bounds)). Plus the
//!      behind-cull: a prim whose whole body sits at z < S_NEAR bins to
//!      null (v71 binned fully-behind spheres across the WHOLE screen —
//!      the tangent math has no sign check — wasted list entries, then
//!      rejected per pixel for nothing).
//!
//! THE BRIF (verbatim from the author): "very low memory usage and very low
//! compute usage" — match SOTA graphics methods on both axes at once.
//!
//! THE METHOD (a hybrid, by design — one idea borrowed from each family):
//!   1. ALGEBRAIC SURFACES / QUADRICS (the solid half): every solid kind is
//!      a quadratic form; ray-vs-kind is a QUADRATIC IN t — solved in closed
//!      form with the numerically stable root pairing. NO marching, NO
//!      bisection, NO iteration, NO field evaluation: one solve is the
//!      entire per-primitive cost, and the op tree is FIXED — bit-exact
//!      cross-platform by construction (the ffast contract: strict IEEE,
//!      correctly-rounded add/sub/mul/div/sqrt only; the pixel path is
//!      transcendental-free).
//!         kinds: ELLIPSOID, CYLINDER (elliptical, capped), CONE (elliptical
//!         frustum), PARABOLOID (elliptical, capped), HYPERBOLOID-1
//!         (elliptical, capped), BOX (oriented, 3 slabs — the degenerate
//!         quadric), DISC (flat ellipse — the vector-graphics/conic
//!         coverage primitive: a plane solve + a 2D conic inside test),
//!         CAPSULE (v72: the spherocylinder — the convex-union law, see
//!         tracePrim's .capsule arm).
//!   2. RAY-SPACE OCCUPANCY (the composition rule): a solid primitive IS a
//!      t-interval [entry, exit] of the ray (the quadric interval
//!      intersected with the slab interval); the pixel keeps the MIN entry
//!      — z-buffer semantics over closed-form intervals. A ray that starts
//!      inside a solid sees its EXIT surface (honest solid semantics).
//!   3. GAUSSIAN-SPLATTING-INSPIRED EMISSION (the soft half): GLOW — a
//!      compact C1 polynomial kernel evaluated at the ray's closest
//!      approach to the splat center. Additive and commutative, so it
//!      composes SORT-FREE (the starfield doctrine: emission adds over the
//!      world without depth). Transcendental-free: no exp, no atan — the
//!      kernel IS the definition, so bit-exactness needs no protocol.
//!   4. SCREEN-SPACE BINNING (the one rasterizer structure AWF got right,
//!      and it is a rasterizer concept, not an AWF concept): 32x32 tiles,
//!      counting-sort CSR lists in the frame's front-to-back DRAW ORDER
//!      (v72: near-first via the t_base bucket sort, id-stable within a
//!      bucket — which keeps the glow sums in pure id order), zero module
//!      statics — the host owns every slice. Rebuilt per frame; the
//!      per-pixel loop walks only the tile's list, and the walk is
//!      near-to-far so the provably-conservative v71 skip fires early
//!      (the early-Z idea, software-side).
//!   5. SDF/UDF CONCEPTS where they are free: normals are ANALYTIC
//!      GRADIENTS of the implicit (no 4-tap tetrahedron trick), and the
//!      bounding-sphere reject per prim is a distance lower bound — but
//!      there is no field march anywhere.
//!
//! WHY THIS BEATS THE MARCH IT REPLACES (the AWF ledger, for the record):
//! AWF's every hit cost a Lipschitz trace (mean 3.3 canonical-field evals)
//! + a snap walk + 12 bisection iterations — measured 4.0 ms refine +
//! ~2 ms trace/walk per 1080p frame, plus a per-tile frontier/chunk arena
//! (~3 KB + 48 KB cap per worker) to schedule it. MOSAIC's every hit costs
//! ONE closed-form solve: reject ~8 flops, solid solve ~45 flops (rotate +
//! quadratic + interval + select), glow ~12 flops — and the only scratch
//! is the per-prim frame prep (76 B/prim, one buffer) + the host-owned
//! bins. The march's whole scheduling structure is gone because there is
//! nothing left to schedule.
//!
//! THE BINNING IS CONSERVATIVE WHERE AWF'S WAS NOT (a real hole, found and
//! closed while designing this): AWF projected a 14-point hull of the
//! relevance sphere to a screen AABB — which UNDER-covers spheres that are
//! edge-on (the silhouette's u-extreme is a TANGENT ray, not a projected
//! hull point: a sphere at (10,0,1) r=1 has a true image u-max of ~12.2
//! but a 14-point AABB of ~11) and behaves badly when the sphere straddles
//! the camera plane (behind points were skipped, losing the wrap-around
//! rays entirely). MOSAIC's binPrim uses the TANGENT CONE: the sphere
//! subtends a cone of half-angle alpha = asin(rb/|c|) around c's
//! direction; every ray direction has polar angle psi <= psi_max =
//! angle(c_hat, +z) + alpha (the spherical triangle inequality — exact),
//! and |u| = |dx/dz| <= tan(psi) <= tan(psi_max) for every hit ray
//! (dz > 0 on the pinhole ray set). So +-tan(psi_max) bounds the image in
//! BOTH u and v, provably. The bound carries a 0.1% margin so that
//! platform asin/atan2 noise (NOT correctly rounded, a few ulp apart on
//! x86-64 vs aarch64) can never flip a tile index — binning output is
//! integer-deterministic everywhere while the pixel path is
//! transcendental-free. (The transcendentals live in binPrim only: once
//! per prim per frame, ~20 flops at P=2K, noise.)
//!
//! DETERMINISM CONTRACT (the whole point of the closed form):
//!   - @setFloatMode(.strict) on every compute fn; fixed expression trees;
//!     the only transcendentals are binPrim's cone bound (slacked, see
//!     above) — the pixel path is +,-,*,/,sqrt,abs,min,max,select only.
//!   - ONE code path per kind (the loop's solve and the shade recompute
//!     call the SAME tracePrim — no dual implementations to keep in
//!     agreement, the differential that pinned AWF's two marchers is not
//!     needed; the oracle differential still exists in test_mosaic_analytic as an
//!     INDEPENDENT implementation of the geometry).
//!   - glow accumulates in id order (the bins contract) — float add is
//!     not associative, but ONE fixed order is deterministic everywhere.
//!   - the recompute-then-shade of the winning prim re-executes the same
//!     fixed ops on the same values: identical t, by IEEE, everywhere.
//!   - v72 draw order: (t_base bucket, id). The bucket is floor() of a
//!     strict-float value (bit-identical everywhere) and the counting
//!     sort is integer — the order itself is deterministic by
//!     construction. Outputs differ from v71's pure-id order ONLY when
//!     two solids share an EXACT f32 hit t (the tie-break moves); G11
//!     pins the test scenes carry zero such ties, so the reorder is
//!     byte-invisible there.
//!
//! MEMORY LEDGER (the whole resident + transient cost, at the 2K cap):
//!   resident  hot rows   2048 x 16 B = 32 KB  (binning + reject reads)
//!             cold rows  2048 x 48 B = 96 KB  (quat, k-coeffs, slab,
//!                                               kind/token/rgba — one
//!                                               64B cache line per prim)
//!             total                  = 128 KB (AWF was 80 KB + arena)
//!   transient prep       2048 x 76 B = 152 KB ONE buffer per frame (the
//!                                             world/local camera consts
//!                                             + inverse rotation rows)
//!             plan       2048 x (2 + 20) B = 44 KB ONE pass per frame
//!                                             (the draw order + the
//!                                             cached tile ranges —
//!                                             freed after the bins fill)
//!             bins       host slices sized to content (~16-32K u16
//!                                             entries at 2K prims) —
//!                                             zero statics in the module
//!   NO frontier, NO chunk arena, NO per-worker scratch, NO derived state
//!   that outlives the frame. At hero scale (P=48) the whole layer is
//!   ~3 KB resident + ~3 KB prep. Quantization stays a SERIALIZED-form
//!   idea only (the AWF v68 bench measured the dequant tax at +30% of the
//!   skip loop — the same op-bound verdict applies to the solve; the
//!   loader may pack 8 B rows and expand at load, deterministically).
//!
//! FLOAT POLICY: f32 everywhere, @setFloatMode(.strict) — the ffast
//! contract (v69: hardware IEEE on the whole deployment set, softfloat is
//! a test-only oracle). The ray parameter s IS view depth (pinhole
//! d = (u, v, 1)), the AWF coordinate convention kept: S_NEAR 0.5 m,
//! S_FAR 50.0 m, z quantizes at 0.25 mm (zq = floor(z / 2.5e-4)).
//!
//! WHAT THIS DOES NOT CLAIM (honest, as always):
//!   - tori, knots, gyroids and other non-quadric implicits stay MESHLET
//!     (the lilac rule admits per-object: formula bytes < meshlet bytes);
//!     a quartic torus solve costs ~60-100 flops with case analysis — the
//!     wrong side of the ledger for a hero-object codec. (The elliptical
//!     capsule — the quartic stadium — joins it there, which is why the
//!     v72 capsule is circular-only, a == b enforced loudly at pack.)
//!   - no CSG unions (separate prims compose via min-hit); intersections
//!     exist only as the slab clip that makes cylinders capped.
//!   - glow is deliberately UNOCCLUDED (the starfield doctrine) — occluded
//!     emission needs ordered compositing, which is the host shader's job
//!     (it has the z); this layer emits, it does not sort.
//!   - no LOD of any kind (it would break bit-exactness, same verdict as
//!     AWF): every prim solves at full precision on every platform.
//!
//! STATUS (the AWF slot): an engine module + the test_oracle differential
//! gate (test_mosaic_analytic.zig) + the bench (bench_mosaic_analytic.zig).
//! v70-v73 shipped it standalone ("not wired into the VM or any host ABI —
//! same integration posture AWF had"); v74 CLOSES THE HOST HALF — the C
//! ABI bridge (lila_mosaic.zig behind lila.h's ABI 8 surface + the wasm
//! twins) serves the table, the per-frame constants, the near-to-far walk
//! lists, the oracle tile render and the exact probes to GPU hosts, with
//! test_mosaic_abi.zig pinning every served byte against this module's
//! own fns. The VM-opcode half (game code authoring prims) stays future
//! work. The WGSL shader path (compiler/src/opt/wgsl.rs + wgslpgo.rs)
//! is untouched and independent.

const std = @import("std");

// ---------------- constants ----------------

pub const MOSAIC_MAX_PRIMS: u32 = 2048; // the 2K content cap (lilac-rule scale)
pub const MOSAIC_TILE: u32 = 32; // screen-space bin edge (px)
/// v71: the per-tile admission cap is now the WHOLE table — the bins are
/// content-sized (buildBinsAlloc), so nothing is silently dropped on deep
/// stacks (v70's 256 cap visibly dropped glows on the dense bench; the
/// vs-field comparison caught it). The cap still bounds `flat` for hosts
/// that insist on sizing it themselves.
pub const MOSAIC_MAX_LIST: u32 = MOSAIC_MAX_PRIMS;
pub const MOSAIC_S_NEAR: f32 = 0.5;
pub const MOSAIC_S_FAR: f32 = 50.0;
pub const MOSAIC_EPS: f32 = 2.5e-4; // 0.25 mm — the z quantization step
/// binPrim's cone bound slack: 0.1% swallows ~10^4 ulp of platform
/// asin/atan2 noise, so a tile index can never flip across platforms.
pub const MOSAIC_BIN_SLACK: f32 = 1.001;
/// v71 front-to-back skip slack: a prim is skipped only when its
/// t-interval LOWER bound exceeds best_t by 0.1% + 0.1mm. The bound
/// chain (oc2 -> sqrt -> subtract -> multiply by rcp_d) accrues < ~5 ulp
/// (~3e-7 relative) of rounding; the 1e-3 relative slack covers it with
/// ~3000x headroom, so a skipped prim PROVABLY cannot beat best_t (it
/// would need t < best_t strictly) — the skip cannot change any output,
/// only avoid work. Pinned byte-for-byte by G8.
pub const MOSAIC_SKIP_R: f32 = 1.001;
pub const MOSAIC_SKIP_A: f32 = 1.0e-4;

pub fn tilesX(w: u32) u32 {
    return (w + MOSAIC_TILE - 1) / MOSAIC_TILE;
}
pub fn tilesY(h: u32) u32 {
    return (h + MOSAIC_TILE - 1) / MOSAIC_TILE;
}

// ---------------- the primitive table (load-time, immutable, SoA) --------
//
// Hot/cold split, the v68-measured doctrine: the reject path streams 16 B
// rows; the cold row is touched once per solve and is exactly one cache
// line. Nothing derived is resident.

pub const Kind = enum(u8) {
    ellipsoid = 0,
    cylinder = 1,
    cone = 2,
    paraboloid = 3,
    hyperboloid = 4,
    box = 5,
    disc = 6,
    glow = 7,
    /// v72: the spherocylinder — local-z segment [z0, z1] + radius a.
    /// CIRCULAR only (a == b enforced at pack): the caps are then spheres
    /// and every piece is quadratic; an elliptical capsule is a quartic
    /// stadium (the torus verdict: the wrong side of the ledger).
    capsule = 8,
};

/// Everything the per-pixel reject and the binning read (16 B).
/// v74: extern — the row crosses the C/wasm ABI verbatim (lila.h's
/// LILA_MOSAIC_HOT_STRIDE pins the same 16; the host uploads it straight
/// to the GPU as the reject/binding data).
pub const HotRow = extern struct {
    cx: f32,
    cy: f32,
    cz: f32,
    rb: f32, // bounding-sphere radius (computed at pack — callers cannot lie)
};

comptime {
    if (@sizeOf(HotRow) != 16) @compileError("HotRow must be 16 bytes (ABI-stable: lila.h promises LILA_MOSAIC_HOT_STRIDE=16)");
}

/// The formula's own coefficients (48 B). Local frame: +z is the kind's
/// axis; q rotates local->world (unit quaternion, normalized at pack).
/// v74: extern — the row crosses the C/wasm ABI verbatim (48 B pinned;
/// one cache line per prim, the resident upload for the GPU solver).
pub const ColdRow = extern struct {
    qx: f32,
    qy: f32,
    qz: f32,
    qw: f32,
    // k[] semantics per kind (see tracePrim):
    //   ellipsoid    1/a^2, 1/b^2, 1/c^2            (self-bounded)
    //   cylinder     1/a^2, 1/b^2                   + z-slab [z0,z1]
    //   cone         1/a^2, 1/b^2, m, b0            r(z) = m*z + b0
    //                                              (r in semi-axis units:
    //                                               section = ellipse
    //                                               (a*r(z), b*r(z)))
    //   paraboloid   1/a^2, 1/b^2                   z = k0 x^2 + k1 y^2,
    //                                               vertex at 0, opens +z
    //   hyperboloid  1/a^2, 1/b^2, 1/c^2            throat at z=0
    //                                              (x/a)^2+(y/b)^2-(z/c)^2=1
    //   box          1/hx, 1/hy, 1/hz               (reciprocal half
    //                                               extents — the unit-cube
    //                                               scaling trick)
    //   disc         1/a^2, 1/b^2                   plane z = z0
    //   glow         1/sigma^2, 1/R^2               (sigma = falloff,
    //                                               R = support radius = rb)
    //   capsule      1/a^2                          (a = radius = b;
    //                                               segment [z0, z1]; k1..k3
    //                                               unused)
    k0: f32,
    k1: f32,
    k2: f32,
    k3: f32,
    z0: f32,
    z1: f32,
    kind: Kind,
    flags: u8 = 0, // reserved (bit0: emissive hint — glow implies it)
    token: u16 = 0, // shading payload (host contract)
    rgba: u32 = 0xFFFFFFFF,
};

comptime {
    if (@sizeOf(ColdRow) != 48) @compileError("ColdRow must be 48 bytes (ABI-stable: lila.h promises LILA_MOSAIC_COLD_STRIDE=48)");
}

pub const PrimTable = struct {
    hot: []const HotRow,
    cold: []const ColdRow,

    pub fn count(self: *const PrimTable) u32 {
        return @intCast(self.hot.len);
    }
};

/// The author-side input; buildTable validates, normalizes, computes rb.
/// v74: extern + grouped field order (scalars first, small tags last) —
/// the host hands `LilaPrimSpec[]` straight to lila_mosaic_build: 13 f32
/// (52 B) + kind u8 + pad + token u16 + rgba u32 = 60 B, no hidden
/// padding. Field ORDER moved in v74 (kind now trails z1); every in-tree
/// construction is by field name, so the reorder is inert.
pub const PrimSpec = extern struct {
    cx: f32 = 0,
    cy: f32 = 0,
    cz: f32 = 0,
    /// orientation, local->world (any nonzero length; normalized at pack)
    qx: f32 = 0,
    qy: f32 = 0,
    qz: f32 = 0,
    qw: f32 = 1,
    /// per-kind (see ColdRow.k): semi-axes / half-extents / glow sigma
    a: f32 = 1,
    b: f32 = 1,
    c: f32 = 1,
    /// cone only: the top radius FACTOR (base factor is 1 at z0; r1=0 is a
    /// full cone to a point at z1). Must differ from 1 unless z1==z0 (that
    /// degenerate frustum is rejected loudly).
    r1: f32 = 0,
    /// the z slab [z0, z1] (cylinder/cone/paraboloid/hyperboloid/capsule;
    /// the disc's plane is z0). Enforced z0 <= z1 at pack. For the capsule
    /// the slab IS the segment (z0 == z1 degenerates to a sphere — legal).
    z0: f32 = -1,
    z1: f32 = 1,
    kind: Kind = .ellipsoid,
    token: u16 = 0,
    rgba: u32 = 0xFFFFFFFF,
};

comptime {
    if (@sizeOf(PrimSpec) != 60) @compileError("PrimSpec must be 60 bytes (ABI-stable: lila.h promises LILA_MOSAIC_SPEC_STRIDE=60)");
}

pub const PackError = error{CountMismatch, BadSpec};

/// Validate + pack a spec table into the SoA rows. The bounding radius is
/// COMPUTED here (per kind, from the params) — a wrong bound would be a
/// silent culling bug, so the caller has no say in it.
pub fn buildTable(
    spec: []const PrimSpec,
    hot: []HotRow,
    cold: []ColdRow,
) PackError!void {
    if (spec.len != hot.len or spec.len != cold.len) return error.CountMismatch;
    for (spec, hot, cold) |p, *h, *cl| {
        if (!(p.a > 0 and p.b > 0 and p.c > 0)) return error.BadSpec;
        // normalize the orientation (a zero quat is a BadSpec, loudly)
        const ql = @sqrt(p.qx * p.qx + p.qy * p.qy + p.qz * p.qz + p.qw * p.qw);
        if (!(ql > 0)) return error.BadSpec;
        const qx = p.qx / ql;
        const qy = p.qy / ql;
        const qz = p.qz / ql;
        const qw = p.qw / ql;

        var k0: f32 = 0;
        var k1: f32 = 0;
        var k2: f32 = 0;
        var k3: f32 = 0;
        const z0 = p.z0;
        var z1 = p.z1;
        var rb: f32 = 0;

        switch (p.kind) {
            .ellipsoid => {
                k0 = 1.0 / (p.a * p.a);
                k1 = 1.0 / (p.b * p.b);
                k2 = 1.0 / (p.c * p.c);
                // v71.1: the TIGHT bound — the support of an ellipsoid in
                // any direction is sqrt(a^2 dx^2 + ...) <= max(a,b,c)|d|,
                // attained at the longest vertex. v70 used sqrt(a^2+b^2+c^2),
                // which for a SPHERE (a=b=c=r) is r*sqrt(3) — 73% too fat:
                // every ellipsoid's tile range and reject sphere carried
                // ~1.73x the necessary angle (found by the G10 battery
                // audit — its "exact" oracle was suddenly far inside the
                // product's cone, exposing the gap as a vacuous test).
                rb = @max(p.a, @max(p.b, p.c));
            },
            .cylinder => {
                if (z1 < z0) return error.BadSpec;
                k0 = 1.0 / (p.a * p.a);
                k1 = 1.0 / (p.b * p.b);
                const ax = @max(p.a, p.b);
                const zt = @max(@abs(z0), @abs(z1));
                rb = @sqrt(ax * ax + zt * zt);
            },
            .cone => {
                if (!(z1 > z0)) return error.BadSpec; // frustum needs height
                if (p.r1 < 0.0) return error.BadSpec; // radius factor: [0..] (0 = apex at z1)
                // r(z) = 1 + (r1-1)*(z-z0)/(z1-z0) = m*z + b0
                const m = (p.r1 - 1.0) / (z1 - z0);
                const b0 = 1.0 - m * z0;
                k0 = 1.0 / (p.a * p.a);
                k1 = 1.0 / (p.b * p.b);
                k2 = m;
                k3 = b0;
                // rb at one of the two ends (the radius blend is linear,
                // so the extent max is at an end): max-axis at z0 is
                // max(a,b)*1, at z1 it is max(a,b)*r1.
                const ax = @max(p.a, p.b);
                const ax1 = ax * p.r1;
                const e0b = @sqrt(ax * ax + z0 * z0);
                const e1b = @sqrt(ax1 * ax1 + z1 * z1);
                rb = @max(e0b, e1b);
            },
            .paraboloid => {
                if (z1 < z0) return error.BadSpec;
                if (z1 <= 0) return error.BadSpec; // opens +z: needs z1 > 0
                k0 = 1.0 / (p.a * p.a);
                k1 = 1.0 / (p.b * p.b);
                // z = k0 x^2 + k1 y^2 (vertex 0): at z, semi-axes are
                // a*sqrt(z), b*sqrt(z) — the extent max is at the z1 end.
                const ax = @max(p.a, p.b) * @sqrt(@max(z1, 0.0));
                const zt = @max(@abs(z0), @abs(z1));
                rb = @sqrt(ax * ax + zt * zt);
            },
            .hyperboloid => {
                if (z1 < z0) return error.BadSpec;
                k0 = 1.0 / (p.a * p.a);
                k1 = 1.0 / (p.b * p.b);
                k2 = 1.0 / (p.c * p.c);
                const zt = @max(@abs(z0), @abs(z1));
                const ax = @max(p.a, p.b) * @sqrt(1.0 + (zt / p.c) * (zt / p.c));
                rb = @sqrt(ax * ax + zt * zt);
            },
            .box => {
                k0 = 1.0 / p.a; // reciprocal half extents (unit-cube trick)
                k1 = 1.0 / p.b;
                k2 = 1.0 / p.c;
                rb = @sqrt(p.a * p.a + p.b * p.b + p.c * p.c);
            },
            .disc => {
                k0 = 1.0 / (p.a * p.a);
                k1 = 1.0 / (p.b * p.b);
                // z0 is the plane; z1 unused (keep z0 for the ABI)
                z1 = z0;
                const ax = @max(p.a, p.b);
                rb = @sqrt(ax * ax + z0 * z0);
            },
            .glow => {
                // a = sigma (falloff), support radius R rides c
                if (!(p.c > 0)) return error.BadSpec;
                k0 = 1.0 / (p.a * p.a); // 1/sigma^2
                k1 = 1.0 / (p.c * p.c); // 1/R^2
                rb = p.c; // support radius IS the bound (compact kernel)
            },
            .capsule => {
                // v72: the spherocylinder. CIRCULAR cross-section only —
                // the caps are spheres (quadratic) exactly because a == b;
                // an elliptical capsule is a quartic stadium (torus verdict).
                if (p.a != p.b) return error.BadSpec; // loud, not silent
                if (z1 < z0) return error.BadSpec;
                k0 = 1.0 / (p.a * p.a);
                // the tight bounding sphere: max |p| over the capsule =
                // max end-center distance + a (the capsule is the segment
                // dilated by the ball; the far end's far pole wins).
                rb = @max(@abs(z0), @abs(z1)) + p.a;
            },
        }

        h.* = .{ .cx = p.cx, .cy = p.cy, .cz = p.cz, .rb = rb };
        cl.* = .{
            .qx = qx,
            .qy = qy,
            .qz = qz,
            .qw = qw,
            .k0 = k0,
            .k1 = k1,
            .k2 = k2,
            .k3 = k3,
            .z0 = z0,
            .z1 = z1,
            .kind = p.kind,
            .flags = if (p.kind == .glow) 1 else 0,
            .token = p.token,
            .rgba = p.rgba,
        };
    }
}

// ---------------- camera + per-frame prep ----------------

/// Pinhole camera, the AWF convention kept: rays d = (u, v, 1), so the ray
/// parameter IS view depth. ut/vt = tan(fov/2) horizontally/vertically.
pub const Camera = struct {
    w: u32,
    h: u32,
    ut: f32,
    vt: f32,
};

/// Per-prim per-frame constants: the world-frame reject data and the
/// local-frame solve data. ONE buffer for the whole frame; nothing in the
/// module owns memory. v74: extern — the bridge serves it to GPU hosts as
/// the per-frame constant upload (76 B/prim; the shader may recompute it
/// from the cold row instead — both are the same fixed expressions).
pub const Prep = extern struct {
    // world frame: c - cam (the reject + glow path; glow never rotates)
    ocx: f32,
    ocy: f32,
    ocz: f32,
    oc2: f32, // |oc|^2
    rb2: f32, // bounding radius squared (the reject's compare)
    // v71 front-to-back skip: a LOWER BOUND on the prim's visible t in
    // world units — (|oc| - rb): any point of the prim on the ray is at
    // least this far along the UNIT ray. Glow rows carry the sentinel
    // -1e30 (emission is additive — never skippable).
    t_base: f32,
    // v71 identity fast path: 1 when the packed rotation rows are
    // EXACTLY the identity (checked with float equality at prep — a
    // deterministic data property, same bits on every platform). The
    // pixel loop then uses the ray dir as the local dir verbatim, saving
    // the 9-flop rotation (15 vector ops in the 8-lane loop) on the
    // common unrotated-prims case.
    ident: u8,
    _pad: [3]u8 = .{ 0, 0, 0 },
    // local frame: the camera position in prim-local coords
    lx: f32,
    ly: f32,
    lz: f32,
    // R^-1 rows (world -> local), from the packed quaternion
    r0x: f32,
    r0y: f32,
    r0z: f32,
    r1x: f32,
    r1y: f32,
    r1z: f32,
    r2x: f32,
    r2y: f32,
    r2z: f32,
};

comptime {
    if (@sizeOf(Prep) != 76) @compileError("Prep must be 76 bytes (ABI-stable: lila.h promises LILA_MOSAIC_PREP_STRIDE=76)");
}

/// Fill the prep buffer for one frame (one call, P rows). cam_pos is the
/// pinhole origin in world space.
pub fn prepFrame(tab: *const PrimTable, cam_pos: [3]f32, out: []Prep) void {
    const n = tab.count();
    var i: u32 = 0;
    while (i < n) : (i += 1) {
        const h = &tab.hot[i];
        const cl = &tab.cold[i];
        const ocx = h.cx - cam_pos[0];
        const ocy = h.cy - cam_pos[1];
        const ocz = h.cz - cam_pos[2];
        // R(q) for q rotating local->world; R^-1 = R^T. Row i of R^-1 is
        // column i of R. Standard quaternion-to-matrix.
        const xx = cl.qx * cl.qx;
        const yy = cl.qy * cl.qy;
        const zz = cl.qz * cl.qz;
        const xy = cl.qx * cl.qy;
        const xz = cl.qx * cl.qz;
        const yz = cl.qy * cl.qz;
        const wx = cl.qw * cl.qx;
        const wy = cl.qw * cl.qy;
        const wz = cl.qw * cl.qz;
        // R(q) rotates local->world. We store M := R^T (world->local) by
        // ROWS — m_i is column i of R:
        //   m0 = (1-2(yy+zz), 2(xy+wz),  2(xz-wy))
        //   m1 = (2(xy-wz),   1-2(xx+zz), 2(yz+wx))
        //   m2 = (2(xz+wy),   2(yz-wx),   1-2(xx+yy))
        // Then d_local = m_i . d (renderTile) and n_world = column i of M
        // dotted with n_local (shadeNormal) — R and R^T in one storage.
        // (The off-diagonal w-signs are the TRANSPOSE of the textbook R:
        // swapping them inverts the rotation — pinned by test_mosaic_analytic's
        // rotated-prim differential.)
        const r0x = 1.0 - 2.0 * (yy + zz);
        const r0y = 2.0 * (xy + wz);
        const r0z = 2.0 * (xz - wy);
        const r1x = 2.0 * (xy - wz);
        const r1y = 1.0 - 2.0 * (xx + zz);
        const r1z = 2.0 * (yz + wx);
        const r2x = 2.0 * (xz + wy);
        const r2y = 2.0 * (yz - wx);
        const r2z = 1.0 - 2.0 * (xx + yy);
        // camera in local: R^-1 * (cam - c) = R^-1 * (-oc)
        const nx = -ocx;
        const ny = -ocy;
        const nz = -ocz;
        const oc2 = ocx * ocx + ocy * ocy + ocz * ocz;
        // v71: t_base lower bound (solids); glow gets the never-skip sentinel
        const is_glow = cl.kind == .glow;
        const t_base: f32 = if (is_glow) -1.0e30 else @sqrt(oc2) - h.rb;
        // v71: exact-identity check on the ROWS (the quaternion math above
        // yields exactly 1/0 for the identity quat under strict IEEE, so
        // this is a data property, not a floating-point judgment call)
        const ident: u8 = if (!is_glow and
            r0x == 1.0 and r0y == 0.0 and r0z == 0.0 and
            r1x == 0.0 and r1y == 1.0 and r1z == 0.0 and
            r2x == 0.0 and r2y == 0.0 and r2z == 1.0) 1 else 0;
        out[i] = .{
            .ocx = ocx,
            .ocy = ocy,
            .ocz = ocz,
            .oc2 = oc2,
            .rb2 = h.rb * h.rb,
            .t_base = t_base,
            .ident = ident,
            .lx = r0x * nx + r0y * ny + r0z * nz,
            .ly = r1x * nx + r1y * ny + r1z * nz,
            .lz = r2x * nx + r2y * ny + r2z * nz,
            .r0x = r0x,
            .r0y = r0y,
            .r0z = r0z,
            .r1x = r1x,
            .r1y = r1y,
            .r1z = r1z,
            .r2x = r2x,
            .r2y = r2y,
            .r2z = r2z,
        };
    }
}

// ---------------- the stable quadratic ----------------

/// Solve A t^2 + 2h t + C = 0. Returns false when there is no real root.
/// The stable pairing (Kahan): q = -(h + copysign(sqrt(disc), h)) avoids
/// the catastrophic cancellation of the naive (-h +- s)/A form when the
/// roots have very different magnitudes (near-tangent rays): the LARGE
/// root comes from q/A (h and s add, same sign — no cancellation) and the
/// SMALL root from C/q (the product relation t1*t2 = C/A carries it at
/// full precision). Edge paths, all explicit and NaN-free:
///   A == 0: linear, t = -C/(2h) (double root; h == 0 too -> no root)
///   q == 0: disc == 0 with h == 0 (origin exactly on the surface) — a
///           double root at 0; the near plane rejects it downstream.
/// Roots are returned SORTED (min, max).
inline fn solveQuad(A: f32, h: f32, C: f32, out: *[2]f32) bool {
    if (A == 0.0) {
        if (h == 0.0) return false;
        const t = -C / (2.0 * h);
        out[0] = t;
        out[1] = t;
        return true;
    }
    const disc = h * h - A * C;
    if (disc < 0.0) return false;
    const s = @sqrt(disc);
    const q = -(h + std.math.copysign(s, h));
    if (q == 0.0) {
        out[0] = 0.0;
        out[1] = 0.0;
        return true;
    }
    const t1 = q / A;
    const t2 = C / q;
    out[0] = @min(t1, t2);
    out[1] = @max(t1, t2);
    return true;
}

// ---------------- per-kind trace (the ONE code path) ----------------
//
// tracePrim returns the VISIBLE surface t of a solid primitive along a
// local-frame ray (origin prep.l*, dir dloc*), or null. Interval logic:
//   lo = max(quadric entry, slab entry)      the interior span
//   hi = min(quadric exit,  slab exit)
//   miss when lo > hi (quadric and slab disagree)
//   visible t = lo when lo > S_NEAR (a true entry in front of us)
//             = hi otherwise (we are inside, or the entry is behind the
//               near plane: the visible surface is the exit) — but only
//               if hi > S_NEAR, else the whole solid is behind us.
//   miss when t > S_FAR.
//
// `detail` reports WHICH bound produced t (for the cap/face normal in
// shade): 0 = quadric side surface, 1 = slab z0 (bottom cap), 2 = slab
// z1 (top cap), 3..8 = box faces (-x,+x,-y,+y,-z,+z).

const Detail = enum(u8) {
    quadric = 0,
    slab_z0 = 1,
    slab_z1 = 2,
    box_neg_x = 3,
    box_pos_x = 4,
    box_neg_y = 5,
    box_pos_y = 6,
    box_neg_z = 7,
    box_pos_z = 8,
    /// v72 capsule: the entry/exit surface is the z0-end SPHERE (never a
    /// flat cap — a capsule has none; the piece priority on exact-t ties
    /// is side > z0-cap > z1-cap, deterministic).
    cap_z0 = 9,
    cap_z1 = 10,
};

const Trace = struct { t: f32, detail: Detail };

/// z-slab interval of the local ray: t where z0 <= z <= z1, WITH the
/// cap identities (which end of [z0,z1] each interval end came through
/// — dz < 0 swaps them, and the cap normal must not lie about its
/// face). dz == 0: the whole ray is inside (no clip) or outside (empty).
const Slab = struct { lo: f32, hi: f32, dlo: Detail, dhi: Detail };

inline fn zSlab(
    oz: f32,
    dz: f32,
    z0: f32,
    z1: f32,
) ?Slab {
    if (dz == 0.0) {
        if (oz < z0 or oz > z1) return null;
        return .{ .lo = -std.math.inf(f32), .hi = std.math.inf(f32), .dlo = .slab_z0, .dhi = .slab_z1 };
    }
    // ONE reciprocal for both planes (v70 phase-1: divisions were the
    // measured hotspot; x*(1/d) is a different-but-fixed rounding than
    // x/d, deterministic everywhere, and the oracle tolerance covers it)
    const rcp = 1.0 / dz;
    const ta = (z0 - oz) * rcp; // t of the z0 plane
    const tb = (z1 - oz) * rcp; // t of the z1 plane
    if (ta <= tb) {
        return .{ .lo = ta, .hi = tb, .dlo = .slab_z0, .dhi = .slab_z1 };
    }
    return .{ .lo = tb, .hi = ta, .dlo = .slab_z1, .dhi = .slab_z0 };
}

/// One inside-interval of the quadric along the ray (bounds carry the
/// quadric detail; slabs are applied later).
const QSeg = struct { lo: f32, hi: f32 };

/// The quadric's INSIDE SET (f < 0) along the ray, as up to TWO disjoint
/// intervals in ascending t. THE LAW (found by the G1 differential on a
/// tapering cone with a near-axial ray — A < 0 is real and common):
///   A > 0, roots:  inside BETWEEN the roots (the sphere-like case)
///   A < 0, roots:  inside OUTSIDE the roots — the line crosses BOTH
///                  nappes of the double surface: two disjoint branches,
///                  and a frustum's visible slice can be [cap, side]
///   A < 0, d<0:    f < 0 EVERYWHERE (the vertex value -disc/A < 0) —
///                  e.g. a ray down a cylinder's/hyperboloid's axis-ish:
///                  the SLAB caps are the only visible surface
///   A > 0, d<0:    never inside
///   A == 0:        linear: one half-line at t = -C/(2h) (h == 0 too:
///                  inside everywhere iff C < 0)
/// All fixed-op, no data-dependent expressions.
const QuadIv = struct { n: u2 = 0, seg: [2]QSeg = .{ .{ .lo = 0, .hi = 0 }, .{ .lo = 0, .hi = 0 } } };

const INF: f32 = std.math.inf(f32);

inline fn quadInside(
    A: f32,
    h: f32,
    C: f32,
    has_roots: bool,
    r0: f32,
    r1: f32,
) QuadIv {
    var out = QuadIv{};
    if (A == 0.0) {
        if (h == 0.0) {
            if (C < 0.0) {
                out.n = 1;
                out.seg[0] = .{ .lo = -INF, .hi = INF };
            }
            return out; // C >= 0: never inside
        }
        const tr = -C / (2.0 * h);
        out.n = 1;
        if (h > 0.0) {
            out.seg[0] = .{ .lo = -INF, .hi = tr };
        } else {
            out.seg[0] = .{ .lo = tr, .hi = INF };
        }
        return out;
    }
    if (!has_roots) {
        if (A < 0.0) { // vertex value = -disc/A < 0: inside everywhere
            out.n = 1;
            out.seg[0] = .{ .lo = -INF, .hi = INF };
        }
        return out; // A > 0, no roots: never inside
    }
    if (A > 0.0) {
        out.n = 1;
        out.seg[0] = .{ .lo = r0, .hi = r1 };
    } else {
        out.n = 2;
        out.seg[0] = .{ .lo = -INF, .hi = r0 };
        out.seg[1] = .{ .lo = r1, .hi = INF };
    }
    return out;
}

/// Clip the quadric's inside-intervals to the slab and pick the visible
/// boundary: the first ENTRY at t > S_NEAR across the (sorted, disjoint)
/// solid segments, or the first EXIT when the ray starts inside one.
/// The detail names WHICH surface produced t (side vs cap) — exact float
/// equality against the bound that won, never a recompute.
inline fn solidPick(quad: QuadIv, slab: Slab) ?Trace {
    var i: u2 = 0;
    while (i < quad.n) : (i += 1) {
        const qs = quad.seg[i];
        const lo = @max(qs.lo, slab.lo);
        const hi = @min(qs.hi, slab.hi);
        if (lo > hi) continue; // this branch never meets the slab
        if (hi <= MOSAIC_S_NEAR) continue; // entirely behind us
        if (lo > MOSAIC_S_NEAR) {
            if (lo > MOSAIC_S_FAR) return null; // later branches are farther
            const det = if (slab.lo > qs.lo) slab.dlo else .quadric;
            return .{ .t = lo, .detail = det };
        }
        // the ray is inside this segment at the near plane: its EXIT
        // is the visible surface (or nothing, if it runs past S_FAR)
        if (hi > MOSAIC_S_FAR) return null;
        const det = if (slab.hi < qs.hi) slab.dhi else .quadric;
        return .{ .t = hi, .detail = det };
    }
    return null;
}

/// The closed-form trace. l* = local ray origin (prep), dl* = local dir.
fn tracePrim(
    cl: *const ColdRow,
    lx: f32,
    ly: f32,
    lz: f32,
    dx: f32,
    dy: f32,
    dz: f32,
) ?Trace {
    @setFloatMode(.strict);
    switch (cl.kind) {
        .ellipsoid => {
            var r: [2]f32 = undefined;
            const has = solveQuad(
                cl.k0 * dx * dx + cl.k1 * dy * dy + cl.k2 * dz * dz,
                cl.k0 * lx * dx + cl.k1 * ly * dy + cl.k2 * lz * dz,
                cl.k0 * lx * lx + cl.k1 * ly * ly + cl.k2 * lz * lz - 1.0,
                &r,
            );
            const A = cl.k0 * dx * dx + cl.k1 * dy * dy + cl.k2 * dz * dz;
            const h = cl.k0 * lx * dx + cl.k1 * ly * dy + cl.k2 * lz * dz;
            const C = cl.k0 * lx * lx + cl.k1 * ly * ly + cl.k2 * lz * lz - 1.0;
            // self-bounded: the slab is everything (ellipsoid A > 0 always)
            const slab = Slab{ .lo = -INF, .hi = INF, .dlo = .slab_z0, .dhi = .slab_z1 };
            return solidPick(quadInside(A, h, C, has, r[0], r[1]), slab);
        },
        .cylinder => {
            var r: [2]f32 = undefined;
            const has = solveQuad(
                cl.k0 * dx * dx + cl.k1 * dy * dy,
                cl.k0 * lx * dx + cl.k1 * ly * dy,
                cl.k0 * lx * lx + cl.k1 * ly * ly - 1.0,
                &r,
            );
            const A = cl.k0 * dx * dx + cl.k1 * dy * dy;
            const h = cl.k0 * lx * dx + cl.k1 * ly * dy;
            const C = cl.k0 * lx * lx + cl.k1 * ly * ly - 1.0;
            const s: Slab = zSlab(lz, dz, cl.z0, cl.z1) orelse return null;
            return solidPick(quadInside(A, h, C, has, r[0], r[1]), s);
        },
        .cone => {
            // f = k0 x^2 + k1 y^2 - (k2 z + k3)^2
            const rz = cl.k2 * lz + cl.k3;
            const rdz = cl.k2 * dz;
            var r: [2]f32 = undefined;
            const has = solveQuad(
                cl.k0 * dx * dx + cl.k1 * dy * dy - rdz * rdz,
                cl.k0 * lx * dx + cl.k1 * ly * dy - rz * rdz,
                cl.k0 * lx * lx + cl.k1 * ly * ly - rz * rz,
                &r,
            );
            const A = cl.k0 * dx * dx + cl.k1 * dy * dy - rdz * rdz;
            const h = cl.k0 * lx * dx + cl.k1 * ly * dy - rz * rdz;
            const C = cl.k0 * lx * lx + cl.k1 * ly * ly - rz * rz;
            const s: Slab = zSlab(lz, dz, cl.z0, cl.z1) orelse return null;
            return solidPick(quadInside(A, h, C, has, r[0], r[1]), s);
        },
        .paraboloid => {
            // f = k0 x^2 + k1 y^2 - z  (quadratic in t)
            var r: [2]f32 = undefined;
            const has = solveQuad(
                cl.k0 * dx * dx + cl.k1 * dy * dy,
                cl.k0 * lx * dx + cl.k1 * ly * dy - 0.5 * dz,
                cl.k0 * lx * lx + cl.k1 * ly * ly - lz,
                &r,
            );
            const A = cl.k0 * dx * dx + cl.k1 * dy * dy;
            const h = cl.k0 * lx * dx + cl.k1 * ly * dy - 0.5 * dz;
            const C = cl.k0 * lx * lx + cl.k1 * ly * ly - lz;
            const s: Slab = zSlab(lz, dz, cl.z0, cl.z1) orelse return null;
            return solidPick(quadInside(A, h, C, has, r[0], r[1]), s);
        },
        .hyperboloid => {
            // f = k0 x^2 + k1 y^2 - k2 z^2 - 1
            var r: [2]f32 = undefined;
            const has = solveQuad(
                cl.k0 * dx * dx + cl.k1 * dy * dy - cl.k2 * dz * dz,
                cl.k0 * lx * dx + cl.k1 * ly * dy - cl.k2 * lz * dz,
                cl.k0 * lx * lx + cl.k1 * ly * ly - cl.k2 * lz * lz - 1.0,
                &r,
            );
            const A = cl.k0 * dx * dx + cl.k1 * dy * dy - cl.k2 * dz * dz;
            const h = cl.k0 * lx * dx + cl.k1 * ly * dy - cl.k2 * lz * dz;
            const C = cl.k0 * lx * lx + cl.k1 * ly * ly - cl.k2 * lz * lz - 1.0;
            const s: Slab = zSlab(lz, dz, cl.z0, cl.z1) orelse return null;
            return solidPick(quadInside(A, h, C, has, r[0], r[1]), s);
        },
        .box => {
            // unit-cube trick: scale local coords by the reciprocal half
            // extents, then 3 slabs to +-1. NaN-free: axis-parallel rays
            // (d'_i == 0) are an explicit inside/outside branch.
            const ox = lx * cl.k0;
            const oy = ly * cl.k1;
            const oz = lz * cl.k2;
            const ddx = dx * cl.k0;
            const ddy = dy * cl.k1;
            const ddz = dz * cl.k2;
            var lo = -std.math.inf(f32);
            var hi = std.math.inf(f32);
            var dlo: Detail = .quadric;
            var dhi: Detail = .quadric;
            // x slab
            if (ddx == 0.0) {
                if (ox < -1.0 or ox > 1.0) return null;
            } else {
                const rcp = 1.0 / ddx;
                const ta = (-1.0 - ox) * rcp;
                const tb = (1.0 - ox) * rcp;
                const ta2 = @min(ta, tb);
                const tb2 = @max(ta, tb);
                if (ta2 > lo) {
                    lo = ta2;
                    dlo = if (ta <= tb) .box_neg_x else .box_pos_x;
                }
                if (tb2 < hi) {
                    hi = tb2;
                    dhi = if (ta <= tb) .box_pos_x else .box_neg_x;
                }
            }
            // y slab
            if (ddy == 0.0) {
                if (oy < -1.0 or oy > 1.0) return null;
            } else {
                const rcp = 1.0 / ddy;
                const ta = (-1.0 - oy) * rcp;
                const tb = (1.0 - oy) * rcp;
                const ta2 = @min(ta, tb);
                const tb2 = @max(ta, tb);
                if (ta2 > lo) {
                    lo = ta2;
                    dlo = if (ta <= tb) .box_neg_y else .box_pos_y;
                }
                if (tb2 < hi) {
                    hi = tb2;
                    dhi = if (ta <= tb) .box_pos_y else .box_neg_y;
                }
            }
            // z slab
            if (ddz == 0.0) {
                if (oz < -1.0 or oz > 1.0) return null;
            } else {
                const rcp = 1.0 / ddz;
                const ta = (-1.0 - oz) * rcp;
                const tb = (1.0 - oz) * rcp;
                const ta2 = @min(ta, tb);
                const tb2 = @max(ta, tb);
                if (ta2 > lo) {
                    lo = ta2;
                    dlo = if (ta <= tb) .box_neg_z else .box_pos_z;
                }
                if (tb2 < hi) {
                    hi = tb2;
                    dhi = if (ta <= tb) .box_pos_z else .box_neg_z;
                }
            }
            if (lo > hi) return null;
            if (lo > MOSAIC_S_NEAR) {
                if (lo > MOSAIC_S_FAR) return null;
                return .{ .t = lo, .detail = dlo };
            }
            if (hi <= MOSAIC_S_NEAR or hi > MOSAIC_S_FAR) return null;
            return .{ .t = hi, .detail = dhi };
        },
        .disc => {
            // plane z = z0 + conic inside test (the 2D coverage form)
            if (dz == 0.0) return null;
            const t = (cl.z0 - lz) * (1.0 / dz);
            if (t <= MOSAIC_S_NEAR or t > MOSAIC_S_FAR) return null;
            const px = lx + t * dx;
            const py = ly + t * dy;
            if (cl.k0 * px * px + cl.k1 * py * py > 1.0) return null;
            return .{ .t = t, .detail = .quadric };
        },
        .capsule => {
            // v72: the CONVEX-UNION LAW. The capsule = cylinder(z-slab) ∪
            // sphere@(0,0,z0,a) ∪ sphere@(0,0,z1,a) — a convex body, so
            // the ray's inside-set is ONE interval:
            //   T_in  = min over pieces of the piece's interval entry
            //   T_out = max over pieces of the piece's interval exit
            // (pointwise-OR membership: the union of the pieces' intervals
            // is one interval because the body is convex; its ends are the
            // min entry / max exit.) Then the usual near/far pick. The
            // slab-bound entry can never win against the cap sphere's in
            // exact math (a point crossing the cap plane inside the radius
            // is strictly inside that sphere) — in float it can win by an
            // ulp on seam-razor rays; the detail then names the flat cap
            // normal at a point that is visually the seam (both normals
            // agree there in exact math — the seam is continuous).
            const k0 = cl.k0; // 1/a^2
            var t_in: f32 = INF;
            var t_out: f32 = -INF;
            var det_in: Detail = .quadric;
            var det_out: Detail = .quadric;
            // --- the cylinder piece (A >= 0: dx^2+dy^2 >= 0) ---
            if (zSlab(lz, dz, cl.z0, cl.z1)) |s| {
                var rc: [2]f32 = undefined;
                const A = k0 * (dx * dx + dy * dy);
                const h = k0 * (lx * dx + ly * dy);
                const C = k0 * (lx * lx + ly * ly) - 1.0;
                const has = solveQuad(A, h, C, &rc);
                const qiv = quadInside(A, h, C, has, rc[0], rc[1]);
                var bi: u2 = 0;
                while (bi < qiv.n) : (bi += 1) {
                    const lo = @max(qiv.seg[bi].lo, s.lo);
                    const hi = @min(qiv.seg[bi].hi, s.hi);
                    if (lo > hi) continue;
                    if (lo < t_in) {
                        t_in = lo;
                        det_in = if (s.lo > qiv.seg[bi].lo) s.dlo else .quadric;
                    }
                    if (hi > t_out) {
                        t_out = hi;
                        det_out = if (s.hi < qiv.seg[bi].hi) s.dhi else .quadric;
                    }
                }
            }
            // --- the two cap spheres ---
            inline for (.{ .{ cl.z0, Detail.cap_z0 }, .{ cl.z1, Detail.cap_z1 } }) |cap| {
                const oz = lz - cap[0];
                var rs: [2]f32 = undefined;
                const As = k0 * (dx * dx + dy * dy + dz * dz);
                const hs = k0 * (lx * dx + ly * dy + oz * dz);
                const Cs = k0 * (lx * lx + ly * ly + oz * oz) - 1.0;
                if (solveQuad(As, hs, Cs, &rs)) {
                    if (rs[0] < t_in) {
                        t_in = rs[0];
                        det_in = cap[1];
                    }
                    if (rs[1] > t_out) {
                        t_out = rs[1];
                        det_out = cap[1];
                    }
                }
            }
            if (t_in > t_out) return null; // the empty union
            // the solidPick near/far rule over the ONE interval
            if (t_out <= MOSAIC_S_NEAR) return null;
            if (t_in > MOSAIC_S_NEAR) {
                if (t_in > MOSAIC_S_FAR) return null;
                return .{ .t = t_in, .detail = det_in };
            }
            if (t_out > MOSAIC_S_FAR) return null;
            return .{ .t = t_out, .detail = det_out };
        },
        .glow => unreachable, // handled on the world-frame path
    }
}

// ---------------- public world-frame single-ray probes ----------------
//
// v70.1: hosts (and the measurement harnesses) need the closed-form trace
// for ONE ray against ONE prim in world frame — e.g. a voxel-DDA refine
// step that lands on prim `id`. These are thin wrappers over the ONE code
// path (rotate the world dir into the local frame with the prep rows,
// then tracePrim/shadeNormal): no new math, no second implementation to
// drift. Strict float, same op trees as the pixel loop.

pub const DetailPub = Detail;
pub const TracePub = Trace;

/// Visible-surface t of prim `id` along the world ray (dx, dy, dz)|1,
/// camera at the prep's cam_pos. null = miss.
pub fn traceWorld(
    tab: *const PrimTable,
    prep: []const Prep,
    id: u32,
    dx: f32,
    dy: f32,
    dz: f32,
) ?Trace {
    @setFloatMode(.strict);
    const p = &prep[id];
    const ldx = p.r0x * dx + p.r0y * dy + p.r0z * dz;
    const ldy = p.r1x * dx + p.r1y * dy + p.r1z * dz;
    const ldz = p.r2x * dx + p.r2y * dy + p.r2z * dz;
    return tracePrim(&tab.cold[id], p.lx, p.ly, p.lz, ldx, ldy, ldz);
}

/// World normal of that hit (outward convention) — same recompute-then-
/// gradient contract as the pixel loop's winner shading.
pub fn normalWorld(
    tab: *const PrimTable,
    prep: []const Prep,
    id: u32,
    dx: f32,
    dy: f32,
    dz: f32,
    tr: Trace,
) [3]f32 {
    return shadeNormal(&tab.cold[id], &prep[id], dx, dy, dz, tr);
}

// ---------------- shading (the winner's normal) ----------------

/// World normal of the winning hit (outward convention). Recomputes the
/// SAME trace (one code path — identical t by IEEE) for the cap/face
/// detail, then the analytic gradient of the kind's implicit at the hit
/// point. Unnormalized gradients are normalized once here.
fn shadeNormal(
    cl: *const ColdRow,
    p: *const Prep,
    dx: f32,
    dy: f32,
    dz: f32, // WORLD ray dir
    tr: Trace,
) [3]f32 {
    @setFloatMode(.strict);
    // local ray
    const ldx = p.r0x * dx + p.r0y * dy + p.r0z * dz;
    const ldy = p.r1x * dx + p.r1y * dy + p.r1z * dz;
    const ldz = p.r2x * dx + p.r2y * dy + p.r2z * dz;
    // local hit point
    const hx = p.lx + tr.t * ldx;
    const hy = p.ly + tr.t * ldy;
    const hz = p.lz + tr.t * ldz;
    var nx: f32 = 0;
    var ny: f32 = 0;
    var nz: f32 = 0;
    switch (cl.kind) {
        .ellipsoid => {
            nx = cl.k0 * hx;
            ny = cl.k1 * hy;
            nz = cl.k2 * hz;
        },
        .cylinder => {
            if (tr.detail == .slab_z0) {
                nz = -1.0;
            } else if (tr.detail == .slab_z1) {
                nz = 1.0;
            } else {
                nx = cl.k0 * hx;
                ny = cl.k1 * hy;
            }
        },
        .cone => {
            if (tr.detail == .slab_z0) {
                nz = -1.0;
            } else if (tr.detail == .slab_z1) {
                nz = 1.0;
            } else {
                const rz = cl.k2 * hz + cl.k3;
                nx = cl.k0 * hx;
                ny = cl.k1 * hy;
                nz = -rz * cl.k2;
            }
        },
        .paraboloid => {
            if (tr.detail == .slab_z0) {
                nz = -1.0;
            } else if (tr.detail == .slab_z1) {
                nz = 1.0;
            } else {
                nx = cl.k0 * hx;
                ny = cl.k1 * hy;
                nz = -0.5;
            }
        },
        .hyperboloid => {
            if (tr.detail == .slab_z0) {
                nz = -1.0; // the clipped tube's flat end (outward = -z)
            } else if (tr.detail == .slab_z1) {
                nz = 1.0;
            } else {
                nx = cl.k0 * hx;
                ny = cl.k1 * hy;
                nz = -cl.k2 * hz;
            }
        },
        .box, .disc => {
            // flat faces: the detail IS the normal (disc: the plane's,
            // facing the ray origin side)
            switch (tr.detail) {
                .box_neg_x => nx = -1.0,
                .box_pos_x => nx = 1.0,
                .box_neg_y => ny = -1.0,
                .box_pos_y => ny = 1.0,
                .box_neg_z => nz = -1.0,
                .box_pos_z => nz = 1.0,
                .quadric => nz = if (ldz > 0.0) -1.0 else 1.0, // disc plane
                else => {},
            }
        },
        .capsule => {
            // v72: side = the cylinder's radial gradient (hx, hy, 0); cap =
            // the sphere's (hit - cap_center). At the seam circle the two
            // agree (the sphere gradient there is radial with z-component
            // 0) — normal-continuous by construction, no crease to shade.
            if (tr.detail == .cap_z0 or tr.detail == .cap_z1) {
                const zc = if (tr.detail == .cap_z0) cl.z0 else cl.z1;
                nx = hx;
                ny = hy;
                nz = hz - zc;
            } else {
                nx = hx;
                ny = hy;
            }
        },
        .glow => {},
    }
    // to world (R rows are R^-1's rows; R * n uses them column-wise)
    var wx = p.r0x * nx + p.r1x * ny + p.r2x * nz;
    var wy = p.r0y * nx + p.r1y * ny + p.r2y * nz;
    var wz = p.r0z * nx + p.r1z * ny + p.r2z * nz;
    const len = @sqrt(wx * wx + wy * wy + wz * wz);
    if (len > 0.0) {
        wx /= len;
        wy /= len;
        wz /= len;
    }
    return .{ wx, wy, wz };
}

// ---------------- the pixel / tile renderer ----------------

pub const NO_HIT: u32 = 0xFFFFFFFF;

/// One output pixel: the solid winner (min entry t) + the additive glow
/// accumulation (unoccluded, sort-free, id order). v74: extern — the
/// oracle render crosses the C/wasm ABI (40 B pinned).
pub const Hit = extern struct {
    t: f32 = -1.0, // solid hit t; < 0 = no solid (glow may still be > 0)
    id: u32 = NO_HIT,
    zq: u32 = 0, // floor(t / 0.25mm), the deterministic surface
    nx: f32 = 0,
    ny: f32 = 0,
    nz: f32 = 0,
    gr: f32 = 0, // glow accumulation (premultiplied by the kernel)
    gg: f32 = 0,
    gb: f32 = 0,
    ga: f32 = 0,
};

comptime {
    if (@sizeOf(Hit) != 40) @compileError("Hit must be 40 bytes (ABI-stable: lila.h promises LILA_MOSAIC_HIT_STRIDE=40)");
}

/// v74: extern — crosses the ABI as the oracle render's opt-in counters
/// (48 B: six u64 lanes; lila.h pins the layout).
pub const Stats = extern struct {
    visited: u64 = 0, // list entries walked
    rejected: u64 = 0, // bounding-sphere rejects
    skipped: u64 = 0, // v71 front-to-back skips (provably-cannot-win prims)
    glow_adds: u64 = 0,
    solid_traces: u64 = 0, // closed-form solves entered
    solid_hits: u64 = 0, // winner updates
};

comptime {
    if (@sizeOf(Stats) != 48) @compileError("Stats must be 48 bytes (ABI-stable: lila.h promises LILA_MOSAIC_STATS_STRIDE=48)");
}

/// Render one tile into the frame buffer `out` (len >= w*h, row-major,
/// row stride cam.w). Pixels outside the frame are skipped. `list` is the
/// tile's id-sorted prim list (Bins.list). `prep` is the frame's prep
/// buffer. Strict float; one fixed op tree per kind; no allocation.
/// v74: the body lives in renderTileCore (shared with renderTilePacked,
/// the ABI oracle form — ONE code path, the no-drift law); this entry
/// writes the FULL-FRAME view exactly as before (G1-G13 pin it).
pub fn renderTile(
    tab: *const PrimTable,
    prep: []const Prep,
    cam: *const Camera,
    tx: u32,
    ty: u32,
    list: []const u16,
    out: []Hit,
    st: ?*Stats,
) void {
    renderTileCore(tab, prep, cam, tx, ty, list, out, 0, 0, cam.w, st);
}

/// v74: the ABI oracle form — same fixed op tree, but the tile's hits land
/// PACKED at out[0 .. npx*npy] (row-major within the tile, no frame-sized
/// buffer needed). Identical outputs to renderTile's tile sub-rectangle,
/// byte for byte (the write index is not part of the float math).
pub fn renderTilePacked(
    tab: *const PrimTable,
    prep: []const Prep,
    cam: *const Camera,
    tx: u32,
    ty: u32,
    list: []const u16,
    out: []Hit, // len >= min(TILE, w-px0) * min(TILE, h-py0)
    st: ?*Stats,
) void {
    const px0 = tx * MOSAIC_TILE;
    const py0 = ty * MOSAIC_TILE;
    if (px0 >= cam.w or py0 >= cam.h) return;
    const npx = @min(MOSAIC_TILE, cam.w - px0);
    renderTileCore(tab, prep, cam, tx, ty, list, out, px0, py0, npx, st);
}

/// The one tile renderer: writes out[(y - oy) * stride + (x - ox)] for the
/// tile's in-frame pixels. renderTile passes (0, 0, cam.w) — the full-frame
/// view; renderTilePacked passes (px0, py0, npx) — the packed tile view.
fn renderTileCore(
    tab: *const PrimTable,
    prep: []const Prep,
    cam: *const Camera,
    tx: u32,
    ty: u32,
    list: []const u16,
    out: []Hit,
    ox: u32,
    oy: u32,
    stride: u32,
    st: ?*Stats,
) void {
    @setFloatMode(.strict);
    const px0 = tx * MOSAIC_TILE;
    const py0 = ty * MOSAIC_TILE;
    if (px0 >= cam.w or py0 >= cam.h) return;
    const du = 2.0 * cam.ut / @as(f32, @floatFromInt(cam.w));
    const dv = 2.0 * cam.vt / @as(f32, @floatFromInt(cam.h));
    const npx = @min(MOSAIC_TILE, cam.w - px0);
    const npy = @min(MOSAIC_TILE, cam.h - py0);

    // v90 THE EMPTY-BIN TEMPLATE FILL: a tile whose list is empty writes
    // the default NO_HIT row for every pixel — the same bytes the walk
    // below writes (t=-1, id=NO_HIT, zq=0, normals zero, glow zero) —
    // but as per-row 40B copies instead of the per-pixel ray setup
    // (a divide + a sqrt + 40B of stores per pixel). Sky tiles are the
    // common case at scene scale; the stats stay zero for the same
    // reason (no list entries walked).
    if (list.len == 0) {
        const tpl: Hit = .{};
        var py: u32 = 0;
        while (py < npy) : (py += 1) {
            const y = py0 + py;
            const row = @as(usize, y - oy) * stride + (px0 - ox);
            var k: usize = 0;
            while (k < npx) : (k += 1) out[row + k] = tpl;
        }
        return;
    }

    var py: u32 = 0;
    while (py < npy) : (py += 1) {
        const y = py0 + py;
        const v = cam.vt - dv * (@as(f32, @floatFromInt(y)) + 0.5);
        var px: u32 = 0;
        while (px < npx) : (px += 1) {
            const x = px0 + px;
            const u = -cam.ut + du * (@as(f32, @floatFromInt(x)) + 0.5);
            const dx = u;
            const dy = v;
            const dz = 1.0;
            const d2 = u * u + v * v + 1.0;
            const inv_d2 = 1.0 / d2;
            // v71: 1/|d| for the front-to-back skip (t-units <-> world units)
            const rcp_d = 1.0 / @sqrt(d2);
            var best_t = MOSAIC_S_FAR;
            var best_id: u32 = NO_HIT;
            var best_tr: Trace = .{ .t = 0, .detail = .quadric };
            var gr: f32 = 0;
            var gg: f32 = 0;
            var gb: f32 = 0;
            var ga: f32 = 0;
            for (list) |id| {
                const p = &prep[id];
                if (st) |s| s.visited += 1;
                // v71 front-to-back skip: the prim's whole t-interval is
                // beyond the current winner (plus slack) — it cannot win.
                // Glow rows carry t_base = -1e30 (never skipped).
                if (p.t_base * rcp_d > best_t * MOSAIC_SKIP_R + MOSAIC_SKIP_A) {
                    if (st) |s| s.skipped += 1;
                    continue;
                }
                // world-frame bounding-sphere reject (exact vs rb — the
                // bound was computed at pack, so this can never cull a
                // true hit)
                const tca = p.ocx * dx + p.ocy * dy + p.ocz * dz;
                const dmin2 = p.oc2 - tca * tca * inv_d2;
                if (dmin2 > p.rb2) {
                    if (st) |s| s.rejected += 1;
                    continue;
                }
                const cl = &tab.cold[id];
                if (cl.kind == .glow) {
                    // closest approach on the [S_NEAR, S_FAR] segment;
                    // the unclamped distance is dmin2 (reuse) when the
                    // parameter is in range, else recompute at the clamp.
                    var tt = tca * inv_d2;
                    var dd = dmin2;
                    if (tt < MOSAIC_S_NEAR) {
                        tt = MOSAIC_S_NEAR;
                        const rx = p.ocx - tt * dx;
                        const ry = p.ocy - tt * dy;
                        const rz = p.ocz - tt * dz;
                        dd = rx * rx + ry * ry + rz * rz;
                    } else if (tt > MOSAIC_S_FAR) {
                        tt = MOSAIC_S_FAR;
                        const rx = p.ocx - tt * dx;
                        const ry = p.ocy - tt * dy;
                        const rz = p.ocz - tt * dz;
                        dd = rx * rx + ry * ry + rz * rz;
                    }
                    var a = 1.0 - dd * cl.k1; // k1 = 1/R^2
                    if (a < 0.0) a = 0.0;
                    a = a * a; // the C1 compact kernel
                    if (a > 0.0) {
                        const r = @as(f32, @floatFromInt((cl.rgba >> 24) & 0xFF)) * (1.0 / 255.0);
                        const g = @as(f32, @floatFromInt((cl.rgba >> 16) & 0xFF)) * (1.0 / 255.0);
                        const b = @as(f32, @floatFromInt((cl.rgba >> 8) & 0xFF)) * (1.0 / 255.0);
                        const al = @as(f32, @floatFromInt(cl.rgba & 0xFF)) * (1.0 / 255.0);
                        gr += a * r;
                        gg += a * g;
                        gb += a * b;
                        ga += a * al;
                        if (st) |s| s.glow_adds += 1;
                    }
                    continue;
                }
                if (st) |s| s.solid_traces += 1;
                // rotate the dir into the prim's local frame (v71: the
                // identity fast path — the prep rows are EXACTLY identity,
                // so the rotation is a verbatim copy of the dir)
                const ldx: f32 = if (p.ident != 0) dx else (p.r0x * dx + p.r0y * dy + p.r0z * dz);
                const ldy: f32 = if (p.ident != 0) dy else (p.r1x * dx + p.r1y * dy + p.r1z * dz);
                const ldz: f32 = if (p.ident != 0) dz else (p.r2x * dx + p.r2y * dy + p.r2z * dz);
                if (tracePrim(cl, p.lx, p.ly, p.lz, ldx, ldy, ldz)) |tr| {
                    if (tr.t < best_t) {
                        best_t = tr.t;
                        best_id = id;
                        best_tr = tr;
                        if (st) |s| s.solid_hits += 1;
                    }
                }
            }
            const slot = &out[@as(usize, y - oy) * stride + (x - ox)];
            slot.* = .{ .t = -1.0, .id = NO_HIT, .zq = 0 };
            if (best_id != NO_HIT) {
                const n = shadeNormal(&tab.cold[best_id], &prep[best_id], dx, dy, dz, best_tr);
                slot.t = best_t;
                slot.id = best_id;
                slot.zq = @intFromFloat(@floor(best_t / MOSAIC_EPS));
                slot.nx = n[0];
                slot.ny = n[1];
                slot.nz = n[2];
            }
            slot.gr = gr;
            slot.gg = gg;
            slot.gb = gb;
            slot.ga = ga;
        }
    }
}

// ---------------- pass 0: binning (per-kind conservative bounds) -------------

pub const TileRange = struct {
    tx0: u32,
    ty0: u32,
    tx1: u32, // inclusive
    ty1: u32,
};

/// The per-axis EXACT tangent-slope range of a circle (c_axis, cz, rb) as
/// seen from the origin — the cross-section tangent trick:
///
///   The sphere's image u-extreme is the image point whose tangent line
///   is parallel to v. That tangent line spans directions d and (0,1,0),
///   i.e. it lies in a tangent PLANE through the origin that contains
///   the y-axis — and a plane through the origin with normal (nx, 0, nz)
///   is tangent to the sphere  <==>  the LINE nx*x + nz*z = 0 is tangent
///   to the sphere's x-z CROSS-SECTION CIRCLE (the distance conditions
///   are the same equation). So the u-range of the image is EXACTLY the
///   u-range of the two 2D tangent lines from the origin to the circle
///   (c_axis, cz, r):
///
///     theta_lo/hi = atan2(c_axis, cz) -/+ asin(r / dist)
///
///   null = that axis's shadow wraps (dist <= r, or a tangent past
///   vertical) — unbounded (e.g. a sphere above the camera genuinely
///   spans the horizon). The finite sides carry the sign-independent
///   0.1% slack (lo - |lo|*eps - abs, hi + |hi|*eps + abs — v71.1: the
///   slack must point OUTWARD regardless of each bound's SIGN; v70
///   multiplied, which shrank positive intervals, and the first repair
///   divided, which shrank negative ones — two razors, one per sign,
///   both found by the vs-bench's splat arm as single lost glow terms in
///   230k/2M pixels) so platform asin/atan2/tan ulp noise can never flip
///   a tile index. These are the module's only transcendentals, once per
///   prim per frame (twice for a capsule: one per end sphere).
fn axisTangentRange(c_axis: f32, cz: f32, rb: f32) ?[2]f32 {
    const d = @sqrt(c_axis * c_axis + cz * cz);
    if (d <= rb) return null; // the axis disk contains the origin: wrapped
    const th = std.math.atan2(c_axis, cz);
    const al = std.math.asin(rb / d);
    var lo: f32 = -1e30;
    var hi: f32 = 1e30;
    const th_lo = th - al;
    const th_hi = th + al;
    // tan(1.5704) ~ 12500 >> any sane ut: past that, unbounded
    if (th_lo > -1.5704) {
        const t = @tan(th_lo);
        lo = t - @abs(t) * (MOSAIC_BIN_SLACK - 1.0) - 1e-6;
    }
    if (th_hi < 1.5704) {
        const t = @tan(th_hi);
        hi = t + @abs(t) * (MOSAIC_BIN_SLACK - 1.0) + 1e-6;
    }
    return .{ lo, hi };
}

/// A (u, v) slope box -> the tile box, shared by every bound. Unbounded
/// sides arrive as the +-1e30 sentinels and are clamped in FLOAT space
/// before the int conversion (safe-mode @intFromFloat would panic; +-1e8
/// is far past any screen and fits i32).
///   u = -ut + du*(x+0.5)  =>  x = (u + ut)/du - 0.5
///   v =  vt - dv*(y+0.5)  =>  y = (vt - v)/dv - 0.5  (v high = y low)
fn slopeBoxToTiles(
    u_lo: f32,
    u_hi: f32,
    v_lo: f32,
    v_hi: f32,
    cam: *const Camera,
    ntx: u32,
    nty: u32,
) ?TileRange {
    const du = 2.0 * cam.ut / @as(f32, @floatFromInt(cam.w));
    const dv = 2.0 * cam.vt / @as(f32, @floatFromInt(cam.h));
    const inv_du = 1.0 / du;
    const inv_dv = 1.0 / dv;
    const tl = @as(f32, @floatFromInt(MOSAIC_TILE));
    const x_lo_f = @max(@min(((u_lo + cam.ut) * inv_du - 0.5) / tl, 1e8), -1e8);
    const x_hi_f = @max(@min(((u_hi + cam.ut) * inv_du - 0.5) / tl, 1e8), -1e8);
    const y_lo_f = @max(@min(((cam.vt - v_hi) * inv_dv - 0.5) / tl, 1e8), -1e8);
    const y_hi_f = @max(@min(((cam.vt - v_lo) * inv_dv - 0.5) / tl, 1e8), -1e8);
    var tx0: i32 = @intFromFloat(@floor(x_lo_f));
    var tx1: i32 = @intFromFloat(@floor(x_hi_f));
    var ty0: i32 = @intFromFloat(@floor(y_lo_f));
    var ty1: i32 = @intFromFloat(@floor(y_hi_f));
    if (tx0 < 0) tx0 = 0;
    if (ty0 < 0) ty0 = 0;
    const txm: i32 = @intCast(ntx - 1);
    const tym: i32 = @intCast(nty - 1);
    if (tx1 > txm) tx1 = txm;
    if (ty1 > tym) ty1 = tym;
    if (tx1 < tx0 or ty1 < ty0) return null;
    return .{
        .tx0 = @intCast(tx0),
        .ty0 = @intCast(ty0),
        .tx1 = @intCast(tx1),
        .ty1 = @intCast(ty1),
    };
}

/// The v71 bound: the bounding sphere's exact tangent cone, per axis.
/// v72 roles: the shipped bound for the compact kinds (ellipsoid,
/// cylinder, cone, paraboloid, hyperboloid, disc, glow), the fallback for
/// a straddling box, and the A/B baseline arm for the benches. Plus the
/// new BEHIND-CULL: a prim whose whole body sits at z < S_NEAR cannot be
/// hit by the pinhole rays (their t IS their z), so it bins to null — v71
/// binned fully-behind spheres across the WHOLE screen (the tangent math
/// has no sign check; the per-pixel reject then threw those entries away,
/// one visit per pixel per prim, for nothing).
pub fn binPrimSphere(
    tab: *const PrimTable,
    i: usize,
    cam: *const Camera,
    cam_pos: [3]f32,
    ntx: u32,
    nty: u32,
) ?TileRange {
    const h = &tab.hot[i];
    // v78 CAMERA FRAME (the §11 finding #2 fix, oracle side): the tangent
    // cone runs on the prep frame's oc = c - cam_pos (prepFrame's own
    // expressions) — the rays leave cam_pos, so the TRUE cone is around
    // the camera-relative center. World coordinates were only right for
    // origin cameras; an offset camera broke the oracle's OWN coverage.
    const cx = h.cx - cam_pos[0];
    const cy = h.cy - cam_pos[1];
    const cz = h.cz - cam_pos[2];
    const rb = h.rb;
    // v72 behind-cull: the sphere's z-extent is [cz-rb, cz+rb]; hit
    // points need z = t > S_NEAR, so cz+rb < S_NEAR is unreachable.
    if (cz + rb < MOSAIC_S_NEAR) return null;
    const oc2 = cx * cx + cy * cy + cz * cz;
    if (oc2 <= rb * rb) return .{ .tx0 = 0, .ty0 = 0, .tx1 = ntx - 1, .ty1 = nty - 1 };
    var u_lo: f32 = -1e30;
    var u_hi: f32 = 1e30;
    var v_lo: f32 = -1e30;
    var v_hi: f32 = 1e30;
    if (axisTangentRange(cx, cz, rb)) |r| {
        u_lo = r[0];
        u_hi = r[1];
    }
    if (axisTangentRange(cy, cz, rb)) |r| {
        v_lo = r[0];
        v_hi = r[1];
    }
    return slopeBoxToTiles(u_lo, u_hi, v_lo, v_hi, cam, ntx, nty);
}

/// v72: the BOX's exact projected-corner hull. The perspective image of a
/// convex polytope whose vertices are all in front of the camera IS the
/// convex hull of the projected vertices. Proof: the gnomonic map takes
/// q = sum(l_i v_i) (a convex combination) to sum(mu_i pi(v_i)) with
/// mu_i = l_i z_i / sum(l_j z_j) >= 0, sum(mu_i) = 1 — still a convex
/// combination, just renormalized by depth. So pi(body) =
/// hull(pi(vertices)) EXACTLY, and the AABB of the 8 projected corners
/// bounds the image on both axes. ZERO transcendentals: the whole path
/// is +,-,*,/ (correctly rounded -> bit-identical on every platform);
/// the 0.1% slack only has to cover the ~1/2-ulp rounding of the 8
/// divisions (it covers asin/atan2/tan noise on the sphere path — the
/// same constant, one slack policy). An oblong corridor box's bounding
/// sphere is up to ~1.73x too fat in ANGLE on every axis (rb =
/// sqrt(a^2+b^2+c^2) vs the actual sliver) — the hull hugs the real
/// footprint. (The half extents are recovered as 1/k — within 1 ulp of
/// the packed values, ~7000x inside the slack.)
fn binBoxHull(
    tab: *const PrimTable,
    i: usize,
    cam: *const Camera,
    cam_pos: [3]f32,
    ntx: u32,
    nty: u32,
) ?TileRange {
    const h = &tab.hot[i];
    const cl = &tab.cold[i];
    // R's columns (local->world), the prepFrame expressions verbatim:
    // m0/m1/m2 are the images of the local x/y/z axes. R*(sx,sy,sz) =
    // sx*m0 + sy*m1 + sz*m2 (column form).
    const xx = cl.qx * cl.qx;
    const yy = cl.qy * cl.qy;
    const zz = cl.qz * cl.qz;
    const xy = cl.qx * cl.qy;
    const xz = cl.qx * cl.qz;
    const yz = cl.qy * cl.qz;
    const wx = cl.qw * cl.qx;
    const wy = cl.qw * cl.qy;
    const wz = cl.qw * cl.qz;
    const m0x = 1.0 - 2.0 * (yy + zz);
    const m0y = 2.0 * (xy + wz);
    const m0z = 2.0 * (xz - wy);
    const m1x = 2.0 * (xy - wz);
    const m1y = 1.0 - 2.0 * (xx + zz);
    const m1z = 2.0 * (yz + wx);
    const m2x = 2.0 * (xz + wy);
    const m2y = 2.0 * (yz - wx);
    const m2z = 1.0 - 2.0 * (xx + yy);
    // the half extents ride the reciprocal k rows (1/k0 = hx, +-1 ulp —
    // ~7000x inside the 0.1% slack below)
    const hx = 1.0 / cl.k0;
    const hy = 1.0 / cl.k1;
    const hz = 1.0 / cl.k2;
    var u_lo: f32 = 1e30;
    var u_hi: f32 = -1e30;
    var v_lo: f32 = 1e30;
    var v_hi: f32 = -1e30;
    var zmax: f32 = -1e30;
    var behind = false;
    var cb: u8 = 0;
    while (cb < 8) : (cb += 1) {
        const sx: f32 = if (cb & 1 != 0) hx else -hx;
        const sy: f32 = if (cb & 2 != 0) hy else -hy;
        const sz: f32 = if (cb & 4 != 0) hz else -hz;
        const px = h.cx - cam_pos[0] + sx * m0x + sy * m1x + sz * m2x;
        const py = h.cy - cam_pos[1] + sx * m0y + sy * m1y + sz * m2y;
        const pz = h.cz - cam_pos[2] + sx * m0z + sy * m1z + sz * m2z;
        if (pz <= 0.0) {
            behind = true; // the hull argument needs every vertex in front
            break;
        }
        if (pz > zmax) zmax = pz;
        const inv_z = 1.0 / pz;
        const u = px * inv_z;
        const v = py * inv_z;
        if (u < u_lo) u_lo = u;
        if (u > u_hi) u_hi = u;
        if (v < v_lo) v_lo = v;
        if (v > v_hi) v_hi = v;
    }
    if (behind) {
        // the box straddles the camera plane: its image wraps the horizon
        // — the conservative sphere bound takes over
        return binPrimSphere(tab, i, cam, cam_pos, ntx, nty);
    }
    if (zmax < MOSAIC_S_NEAR) return null; // entirely behind the near plane
    // the sign-independent slack (the module's one policy)
    u_lo -= @abs(u_lo) * (MOSAIC_BIN_SLACK - 1.0) + 1e-6;
    u_hi += @abs(u_hi) * (MOSAIC_BIN_SLACK - 1.0) + 1e-6;
    v_lo -= @abs(v_lo) * (MOSAIC_BIN_SLACK - 1.0) + 1e-6;
    v_hi += @abs(v_hi) * (MOSAIC_BIN_SLACK - 1.0) + 1e-6;
    return slopeBoxToTiles(u_lo, u_hi, v_lo, v_hi, cam, ntx, nty);
}

/// v72: the CAPSULE's bound — the per-axis UNION of its two end spheres'
/// exact tangent ranges. Sound because the capsule IS the convex hull of
/// its two cap balls: image(capsule) = hull(image(ball0) ∪ image(ball1))
/// ⊆ AABB(image(ball0) ∪ image(ball1)) ⊆ the per-axis union of the two
/// balls' exact tangent ranges (each ball's per-axis image extremes ARE
/// its tangent slopes — the v71 exact bound, twice). Unbounded if either
/// ball is unbounded on that axis; whole-screen if the camera is inside
/// either end ball (then it is inside the capsule, whose image really
/// does wrap the horizon).
fn binCapsule(
    tab: *const PrimTable,
    i: usize,
    cam: *const Camera,
    cam_pos: [3]f32,
    ntx: u32,
    nty: u32,
) ?TileRange {
    const h = &tab.hot[i];
    const cl = &tab.cold[i];
    const r = 1.0 / @sqrt(cl.k0); // the radius (k0 = 1/a^2; +-1 ulp, slack eats it)
    // R's column 2 (the local z axis, in world) — the segment direction
    const xx = cl.qx * cl.qx;
    const yy = cl.qy * cl.qy;
    const xz = cl.qx * cl.qz;
    const yz = cl.qy * cl.qz;
    const wx = cl.qw * cl.qx;
    const wy = cl.qw * cl.qy;
    const ax = 2.0 * (xz + wy);
    const ay = 2.0 * (yz - wx);
    const az = 1.0 - 2.0 * (xx + yy);
    const e0x = h.cx - cam_pos[0] + cl.z0 * ax;
    const e0y = h.cy - cam_pos[1] + cl.z0 * ay;
    const e0z = h.cz - cam_pos[2] + cl.z0 * az;
    const e1x = h.cx - cam_pos[0] + cl.z1 * ax;
    const e1y = h.cy - cam_pos[1] + cl.z1 * ay;
    const e1z = h.cz - cam_pos[2] + cl.z1 * az;
    // behind-cull: the capsule's z-extent tops out at max(end z) + r
    if (@max(e0z, e1z) + r < MOSAIC_S_NEAR) return null;
    // camera inside either end ball -> inside the capsule -> whole screen
    const in0 = e0x * e0x + e0y * e0y + e0z * e0z <= r * r;
    const in1 = e1x * e1x + e1y * e1y + e1z * e1z <= r * r;
    if (in0 or in1) return .{ .tx0 = 0, .ty0 = 0, .tx1 = ntx - 1, .ty1 = nty - 1 };
    // v78.1 STRADDLE GUARD (the wave-2 gate's finding): the union-of-
    // tangent-ranges argument needs every piece IN FRONT of the camera —
    // a convex combination of a forward point and a behind point maps
    // projectively with a NEGATIVE weight (an extrapolation, not an
    // interpolation), so the hull's forward image can exceed BOTH end
    // balls' ranges (the same law binBoxHull's `behind` guard enforces:
    // the gnomonic map preserves convex combinations only when every
    // vertex has z > 0). A capsule whose z-extent [min(end z)-r,
    // max(end z)+r] contains 0 crosses the camera plane: its image wraps
    // the horizon, and the conservative bounding-sphere cone takes over
    // (it also answers the middle-cylinder camera-inside case: the
    // sphere's own inside check fires whole-screen).
    if (@min(e0z, e1z) - r <= 0.0 and @max(e0z, e1z) + r >= 0.0) {
        return binPrimSphere(tab, i, cam, cam_pos, ntx, nty);
    }
    var u_lo: f32 = -1e30;
    var u_hi: f32 = 1e30;
    var v_lo: f32 = -1e30;
    var v_hi: f32 = 1e30;
    if (axisTangentRange(e0x, e0z, r)) |a| {
        if (axisTangentRange(e1x, e1z, r)) |b| {
            u_lo = @min(a[0], b[0]);
            u_hi = @max(a[1], b[1]);
        }
    }
    if (axisTangentRange(e0y, e0z, r)) |a| {
        if (axisTangentRange(e1y, e1z, r)) |b| {
            v_lo = @min(a[0], b[0]);
            v_hi = @max(a[1], b[1]);
        }
    }
    return slopeBoxToTiles(u_lo, u_hi, v_lo, v_hi, cam, ntx, nty);
}

/// The shipped bound, per kind (v72): BOX -> the projected-corner hull
/// (the rasterizer's conservative bound — the tight one for the
/// architectural primitive), CAPSULE -> the dual-tangent union, every
/// other kind -> the bounding sphere's exact tangent cone (already tight
/// for compact kinds; the edge-on DISC is the known remaining fat — the
/// exact conic-dual bound is future work, see docs/MOSAIC.md).
pub fn binPrim(
    tab: *const PrimTable,
    i: usize,
    cam: *const Camera,
    cam_pos: [3]f32,
    ntx: u32,
    nty: u32,
) ?TileRange {
    switch (tab.cold[i].kind) {
        .box => return binBoxHull(tab, i, cam, cam_pos, ntx, nty),
        .capsule => return binCapsule(tab, i, cam, cam_pos, ntx, nty),
        else => return binPrimSphere(tab, i, cam, cam_pos, ntx, nty),
    }
}

/// v72: the front-to-back draw-order bucket. t_base (prepFrame) is a
/// per-prim LOWER bound on the visible t in world units; 0.25 m buckets
/// over [-8 m, +56 m) cover [0, S_FAR] with margin (t_base < -8 means
/// the camera is deep inside a huge bounding sphere — bucket 0, admitted
/// first, which is exactly right). floor() of a strict-float value is
/// bit-identical on every platform, and the sort itself is integer —
/// the draw order is deterministic by construction.
pub fn tBucket(t: f32) u8 {
    const b = @floor((t + 8.0) * 4.0);
    if (b <= 0.0) return 0;
    if (b >= 255.0) return 255;
    return @intFromFloat(b);
}

/// v72: one frame's draw order + cached bounds. The order is
/// (bucket, id) — near-first, id-stable within a bucket; the bins fill
/// in this order so every tile list is front-to-back (the early-Z idea,
/// software-side: the first solves set best_t, everything provably-far
/// behind the winner becomes a 3-flop skip). Glow rows carry
/// t_base = -1e30 -> bucket 0 -> the emission still sums in PURE id
/// order (bucket 0 is id-sorted and only glows ever add to the glow
/// channels), so the v71 glow sums are byte-identical. The ranges are
/// computed ONCE per prim (v71 ran binPrim twice — count pass + fill
/// pass); the count and fill walks below are pure integer.
/// All slices are owned by the caller; free with freePlan.
pub const DrawPlan = struct {
    order: []u16,
    ranges: []?TileRange,
};

pub fn freePlan(alloc: std.mem.Allocator, plan: *DrawPlan) void {
    alloc.free(plan.order);
    alloc.free(plan.ranges);
    plan.* = .{ .order = &.{}, .ranges = &.{} };
}

/// Sort the frame near-first + bound every prim once. prep must be THIS
/// frame's prep (the buckets come from its t_base rows).
pub fn planFrame(
    alloc: std.mem.Allocator,
    tab: *const PrimTable,
    prep: []const Prep,
    cam: *const Camera,
    cam_pos: [3]f32,
) !DrawPlan {
    const n: usize = tab.count();
    const order = try alloc.alloc(u16, n);
    errdefer alloc.free(order);
    const ranges = try alloc.alloc(?TileRange, n);
    planFrameInto(tab, prep, cam, cam_pos, order, ranges);
    return .{ .order = order, .ranges = ranges };
}

/// v74: the allocator-free core of planFrame — the same counting sort +
/// ONE bound per prim, into CALLER-OWNED slices (the lila_mosaic bridge
/// passes its statics; planFrame passes heap slices — ONE code path, the
/// no-drift law). order.len and ranges.len must both be >= the table
/// count (the bridge pins them at MOSAIC_MAX_PRIMS; planFrame sizes them
/// exactly).
pub fn planFrameInto(
    tab: *const PrimTable,
    prep: []const Prep,
    cam: *const Camera,
    cam_pos: [3]f32,
    order: []u16,
    ranges: []?TileRange,
) void {
    const n: usize = tab.count();
    const ntx = tilesX(cam.w);
    const nty = tilesY(cam.h);
    // bounds once + bucket counts (n <= MOSAIC_MAX_PRIMS = 2048 < 65536,
    // so u16 counts are safe)
    var bcnt = std.mem.zeroes([256]u16);
    var i: u32 = 0;
    while (i < n) : (i += 1) {
        ranges[i] = binPrim(tab, i, cam, cam_pos, ntx, nty);
        bcnt[tBucket(prep[i].t_base)] += 1;
    }
    // stable counting sort: prefix, then place in ascending id order
    var bstart = std.mem.zeroes([257]u16);
    var acc: u16 = 0;
    var b: u32 = 0;
    while (b < 256) : (b += 1) {
        bstart[b] = acc;
        acc += bcnt[b];
    }
    bstart[256] = acc;
    i = 0;
    while (i < n) : (i += 1) {
        const bk = tBucket(prep[i].t_base);
        order[bstart[bk]] = @intCast(i);
        bstart[bk] += 1;
    }
}

/// Per-tile prim lists in counting-sort (CSR) form, in the frame's DRAW
/// ORDER ((bucket, id): near-first for the skip, id-stable for the glow
/// sums). ZERO statics: the host owns counts/offsets/flat and sizes them
/// to the frame (ntx*nty counts; flat to the frame's mark count — the
/// degenerate bound is ntx*nty*min(n, MOSAIC_MAX_LIST); buildBinsAlloc
/// sizes it to content exactly). The admission cap MOSAIC_MAX_LIST drops
/// the LATEST entries in draw order — on overflow that means the
/// FARTHEST prims, which is exactly the set the skip would have thrown
/// away anyway.
pub const Bins = struct {
    counts: []u16, // ntx*nty; doubles as the fill cursor
    offsets: []u32, // ntx*nty + 1
    flat: []u16,

    pub const OutOfMarks = error{OutOfMarks};

    pub fn beginFrame(self: *Bins) void {
        @memset(self.counts, 0);
    }

    /// count pass: tally per-tile admission for one CACHED range
    /// (capped at MOSAIC_MAX_LIST)
    pub fn countMark(self: *Bins, r: *const TileRange, ntx: u32) void {
        var ty = r.ty0;
        while (ty <= r.ty1) : (ty += 1) {
            var tx = r.tx0;
            while (tx <= r.tx1) : (tx += 1) {
                const t = ty * ntx + tx;
                if (self.counts[t] < MOSAIC_MAX_LIST) self.counts[t] += 1;
            }
        }
    }

    /// prefix sum; fails loudly if flat is too small for the frame's marks
    pub fn build(self: *Bins) OutOfMarks!void {
        self.offsets[0] = 0;
        for (self.counts, 0..) |cnt, t| self.offsets[t + 1] = self.offsets[t] + cnt;
        if (self.offsets[self.counts.len] > self.flat.len) return error.OutOfMarks;
        @memset(self.counts, 0);
    }

    /// fill pass: admit one prim (by its CACHED range) into its tiles.
    /// Call in plan.order — the list order IS the draw order.
    pub fn fillMark(self: *Bins, id: u16, r: *const TileRange, ntx: u32) void {
        var ty = r.ty0;
        while (ty <= r.ty1) : (ty += 1) {
            var tx = r.tx0;
            while (tx <= r.tx1) : (tx += 1) {
                const t = ty * ntx + tx;
                if (self.counts[t] < MOSAIC_MAX_LIST) {
                    self.flat[self.offsets[t] + self.counts[t]] = id;
                    self.counts[t] += 1;
                }
            }
        }
    }

    /// the tile's binned list (draw order, capped at MOSAIC_MAX_LIST)
    pub fn list(self: *const Bins, t: u32) []const u16 {
        return self.flat[self.offsets[t]..self.offsets[t] + self.counts[t]];
    }
};

/// The whole binning pass from a plan: count from the cached ranges,
/// prefix, fill in draw order. bins.counts/offsets/flat are the host's
/// (flat must fit the frame's marks — OutOfMarks is loud).
pub fn buildBinsPlanned(
    plan: *const DrawPlan,
    cam: *const Camera,
    bins: *Bins,
) Bins.OutOfMarks!void {
    const ntx = tilesX(cam.w);
    bins.beginFrame();
    for (plan.ranges) |r| {
        if (r) |*rg| bins.countMark(rg, ntx);
    }
    try bins.build();
    for (plan.order) |id| {
        if (plan.ranges[id]) |*rg| bins.fillMark(id, rg, ntx);
    }
}

/// v71 content-sized binning, v72 planned: the host hands over an
/// allocator; the frame is planned (draw order + one bound per prim),
/// `flat` is sized to the exact mark count, and the fill walks the draw
/// order. Deep stacks are admitted in full and the memory is still
/// bounded by the actual coverage. The returned slices (counts/offsets/
/// flat) are owned by the caller.
pub fn buildBinsAlloc(
    alloc: std.mem.Allocator,
    tab: *const PrimTable,
    prep: []const Prep,
    cam: *const Camera,
    cam_pos: [3]f32,
) !Bins {
    var plan = try planFrame(alloc, tab, prep, cam, cam_pos);
    defer freePlan(alloc, &plan);
    const ntx = tilesX(cam.w);
    const nty = tilesY(cam.h);
    const counts = try alloc.alloc(u16, ntx * nty);
    errdefer alloc.free(counts);
    const offsets = try alloc.alloc(u32, ntx * nty + 1);
    errdefer alloc.free(offsets);
    var bins = Bins{ .counts = counts, .offsets = offsets, .flat = &[_]u16{} };
    // count from the plan, prefix by hand (Bins.build wants a flat
    // already sized), exact-size flat, fill in draw order
    bins.beginFrame();
    for (plan.ranges) |r| {
        if (r) |*rg| bins.countMark(rg, ntx);
    }
    offsets[0] = 0;
    for (counts, 0..) |cnt, t| offsets[t + 1] = offsets[t] + cnt;
    const flat = try alloc.alloc(u16, offsets[counts.len]);
    bins.flat = flat;
    @memset(counts, 0);
    for (plan.order) |id| {
        if (plan.ranges[id]) |*rg| bins.fillMark(id, rg, ntx);
    }
    return bins;
}

// ---------------- v71: the packed serialized hot row ----------------
//
// The transport/streaming form of the reject data (the doc's "loader may
// pack 8 B rows" promise, implemented): centers as q7.8 fixed point
// (i16 / 256 — +-128 m at 3.9 mm resolution), rb as q7.8 rounded UP so
// the decoded bound is still conservative. Decode is EXACT (i16 -> f32
// is exact, * 2^-8 is a power of two) and bit-identical on every
// platform — the packed form renders at full determinism, just with
// centers quantized to the 3.9 mm grid (a content decision made once at
// pack, like a texture format).

pub const HotRowPacked = extern struct {
    cx: i16,
    cy: i16,
    cz: i16,
    rb: i16,
};

pub const PackHotError = error{CountMismatch, PackRange};

/// q7.8 round-to-nearest, loud on out-of-range.
inline fn q78_nearest(v: f32) PackHotError!i16 {
    const x = @round(v * 256.0);
    if (!(x >= -32768.0 and x <= 32767.0)) return error.PackRange;
    return @intFromFloat(x);
}

/// q7.8 ceiling — for the bounding radius (the decoded sphere must still
/// contain the solid).
inline fn q78_ceil(v: f32) PackHotError!i16 {
    const x = @ceil(v * 256.0);
    if (!(x >= -32768.0 and x <= 32767.0)) return error.PackRange;
    return @intFromFloat(x);
}

pub fn packHotRows(
    hot: []const HotRow,
    out: []HotRowPacked,
) PackHotError!void {
    if (hot.len != out.len) return error.CountMismatch;
    for (hot, out) |h, *o| {
        // rb rounds UP: the decoded sphere must still contain the solid
        o.cx = try q78_nearest(h.cx);
        o.cy = try q78_nearest(h.cy);
        o.cz = try q78_nearest(h.cz);
        o.rb = try q78_ceil(h.rb);
    }
}

pub fn unpackHotRows(
    packed_rows: []const HotRowPacked,
    out: []HotRow,
) void {
    for (packed_rows, out) |p, *o| {
        o.* = .{
            .cx = @as(f32, @floatFromInt(p.cx)) * (1.0 / 256.0),
            .cy = @as(f32, @floatFromInt(p.cy)) * (1.0 / 256.0),
            .cz = @as(f32, @floatFromInt(p.cz)) * (1.0 / 256.0),
            .rb = @as(f32, @floatFromInt(p.rb)) * (1.0 / 256.0),
        };
    }
}

// ---------------- unit tests (run via test_mosaic_analytic.zig's import graph) ----

const testing = std.testing;

test "solveQuad: exact roots, sorted, all edge paths" {
    var r: [2]f32 = undefined;
    // (t-2)(t-8) = t^2 -10t +16  ->  A=1, h=-5, C=16
    try testing.expect(solveQuad(1.0, -5.0, 16.0, &r));
    try testing.expectApproxEqAbs(@as(f32, 2.0), r[0], 1e-6);
    try testing.expectApproxEqAbs(@as(f32, 8.0), r[1], 1e-6);
    // double root
    try testing.expect(solveQuad(1.0, -2.0, 4.0, &r)); // (t-2)^2
    try testing.expectApproxEqAbs(@as(f32, 2.0), r[0], 1e-6);
    try testing.expectApproxEqAbs(@as(f32, 2.0), r[1], 1e-6);
    // no real root
    try testing.expect(!solveQuad(1.0, 0.0, 4.0, &r));
    // linear path (A == 0): 2h t + C = 0
    try testing.expect(solveQuad(0.0, 2.0, -8.0, &r)); // t = 2
    try testing.expectApproxEqAbs(@as(f32, 2.0), r[0], 1e-6);
    try testing.expectApproxEqAbs(@as(f32, 2.0), r[1], 1e-6);
    // fully degenerate (A == 0, h == 0): no root
    try testing.expect(!solveQuad(0.0, 0.0, 1.0, &r));
    // origin on the surface (q == 0 path): double root at 0
    try testing.expect(solveQuad(1.0, 0.0, 0.0, &r));
    try testing.expectEqual(@as(f32, 0.0), r[0]);
    try testing.expectEqual(@as(f32, 0.0), r[1]);
    // the cancellation case: roots 1e-4 and 1e4 (naive form loses the
    // small one; the stable pairing must not)
    // (t - 1e-4)(t - 1e4) = t^2 - 10000.0001 t + 1
    try testing.expect(solveQuad(1.0, -5000.00005, 1.0, &r));
    try testing.expectApproxEqAbs(@as(f32, 1e-4), r[0], 1e-6);
    try testing.expectApproxEqAbs(@as(f32, 1e4), r[1], 0.01);
}

test "zSlab: cap identities survive dz < 0" {
    // ray at local z=5 moving -z through slab [1,3]: entry is the z1 cap
    const s = zSlab(5.0, -1.0, 1.0, 3.0).?;
    try testing.expectApproxEqAbs(@as(f32, 2.0), s.lo, 1e-6); // z1 at t=2
    try testing.expectApproxEqAbs(@as(f32, 4.0), s.hi, 1e-6); // z0 at t=4
    try testing.expectEqual(Detail.slab_z1, s.dlo); // entry THROUGH z1
    try testing.expectEqual(Detail.slab_z0, s.dhi);
    // +z ray: entry through z0
    const s2 = zSlab(0.0, 1.0, 1.0, 3.0).?;
    try testing.expectEqual(Detail.slab_z0, s2.dlo);
    try testing.expectEqual(Detail.slab_z1, s2.dhi);
    // parallel inside: no clip
    const s3 = zSlab(2.0, 0.0, 1.0, 3.0).?;
    try testing.expect(s3.lo < -1e30 and s3.hi > 1e30);
    // parallel outside: empty
    try testing.expect(zSlab(5.0, 0.0, 1.0, 3.0) == null);
}

test "capsule: the convex-union law on hand-derived rays (v72)" {
    // One unrotated capsule at (0,0,8), segment z in [-1,1], r = 0.5.
    const spec = PrimSpec{
        .cx = 0, .cy = 0, .cz = 8,
        .kind = .capsule,
        .a = 0.5, .b = 0.5,
        .z0 = -1, .z1 = 1,
    };
    var hot: [1]HotRow = undefined;
    var cold: [1]ColdRow = undefined;
    try buildTable(&[_]PrimSpec{spec}, hot[0..], cold[0..]);
    // the tight bounding sphere: max(|z0|,|z1|) + a = 1.5
    try testing.expectApproxEqAbs(@as(f32, 1.5), hot[0].rb, 1e-6);
    const tab = PrimTable{ .hot = hot[0..], .cold = cold[0..] };
    var prep: [1]Prep = undefined;
    prepFrame(&tab, .{ 0, 0, 0 }, prep[0..]);
    // (1) dead-center ray: hits the FRONT cap sphere's near pole:
    //     world z of the z0 cap center = 8-1 = 7; pole at 7-0.5 = 6.5
    {
        const tr = traceWorld(&tab, prep[0..], 0, 0, 0, 1).?;
        try testing.expectApproxEqAbs(@as(f32, 6.5), tr.t, 1e-6);
        try testing.expectEqual(Detail.cap_z0, tr.detail);
        const n = normalWorld(&tab, prep[0..], 0, 0, 0, 1, tr);
        try testing.expectApproxEqAbs(@as(f32, 0.0), n[0], 1e-6);
        try testing.expectApproxEqAbs(@as(f32, -1.0), n[2], 1e-6);
    }
    // (2) offset ray through the cap region (x=0.3): the cap sphere
    //     entry at local z = -1 - sqrt(0.25-0.09) = -1.4 -> t = 6.6;
    //     normal = (hit - center)/r = (0.3, 0, -0.4)/0.5 = (0.6, 0, -0.8)
    {
        var prep2: [1]Prep = undefined;
        prepFrame(&tab, .{ 0.3, 0, 0 }, prep2[0..]);
        const tr = traceWorld(&tab, prep2[0..], 0, 0, 0, 1).?;
        try testing.expectApproxEqAbs(@as(f32, 6.6), tr.t, 1e-5);
        try testing.expectEqual(Detail.cap_z0, tr.detail);
        const n = normalWorld(&tab, prep2[0..], 0, 0, 0, 1, tr);
        try testing.expectApproxEqAbs(@as(f32, 0.6), n[0], 1e-5);
        try testing.expectApproxEqAbs(@as(f32, -0.8), n[2], 1e-5);
    }
    // (3) clear miss past the whole capsule (x = 0.9 > r)
    {
        var prep3: [1]Prep = undefined;
        prepFrame(&tab, .{ 0.9, 0, 0 }, prep3[0..]);
        try testing.expect(traceWorld(&tab, prep3[0..], 0, 0, 0, 1) == null);
    }
    // (4) camera INSIDE at the center: the exit is the far cap's far
    //     pole, 1 + 0.5 = 1.5 units along the ray (local t == world t
    //     here: the dir is unit and unrotated), outward normal +z
    {
        var prep4: [1]Prep = undefined;
        prepFrame(&tab, .{ 0, 0, 8 }, prep4[0..]);
        const tr = traceWorld(&tab, prep4[0..], 0, 0, 0, 1).?;
        try testing.expectApproxEqAbs(@as(f32, 1.5), tr.t, 1e-6);
        try testing.expectEqual(Detail.cap_z1, tr.detail);
        const n = normalWorld(&tab, prep4[0..], 0, 0, 0, 1, tr);
        try testing.expectApproxEqAbs(@as(f32, 1.0), n[2], 1e-6);
    }
    // (5) a side hit: camera at (2, 0, 8) looking -x: the side entry at
    //     x=0.5 -> t = 1.5, radial normal +x
    {
        var prep5: [1]Prep = undefined;
        prepFrame(&tab, .{ 2, 0, 8 }, prep5[0..]);
        const tr = traceWorld(&tab, prep5[0..], 0, -1, 0, 0).?;
        try testing.expectApproxEqAbs(@as(f32, 1.5), tr.t, 1e-6);
        try testing.expectEqual(Detail.quadric, tr.detail);
        const n = normalWorld(&tab, prep5[0..], 0, -1, 0, 0, tr);
        try testing.expectApproxEqAbs(@as(f32, 1.0), n[0], 1e-6);
    }
    // (6) pack rejects the elliptical capsule loudly (quartic stadium)
    {
        const bad = PrimSpec{ .kind = .capsule, .a = 0.5, .b = 0.7, .z0 = -1, .z1 = 1 };
        try testing.expectError(error.BadSpec, buildTable(&[_]PrimSpec{bad}, hot[0..], cold[0..]));
    }
    // (7) the z0 == z1 degenerate IS legal: a sphere
    {
        const sph = PrimSpec{ .cx = 0, .cy = 0, .cz = 5, .kind = .capsule, .a = 0.5, .b = 0.5, .z0 = 1, .z1 = 1 };
        try buildTable(&[_]PrimSpec{sph}, hot[0..], cold[0..]);
        try testing.expectApproxEqAbs(@as(f32, 1.5), hot[0].rb, 1e-6);
    }
}

// ---------------- the 8-lane pixel-batched renderer ----------------
//
// v70 phase 2: the production inner loop. ONE prim against EIGHT rays
// (a tile row-slice) at a time, @Vector(8, f32) — the kind stays uniform
// inside the loop body (the switch is per-prim, outside the lanes), so
// there are no garbage lanes, no kind-mask trees, and NO cross-lane
// float ops: every lane runs the SCALAR expression tree verbatim,
// lane-wise — renderTileVec is BIT-IDENTICAL to renderTile by
// construction (pinned byte-for-byte by test_mosaic_analytic's G7 gate over the
// mixed scene AND a dense random scene; the winner re-trace below also
// asserts the agreement at runtime in safe builds).
//
// The one subtlety is copysign: the scalar solveQuad's copysign(s, h)
// is mirrored exactly, including h = -0.0 — the vector form extracts
// the sign BIT (signbit), which -0.0 sets and an `h < 0` compare would
// miss.

const VL = 8; // lane count (AVX2 ymm / two wasm v128s)
const VF = @Vector(VL, f32);
const VB = @Vector(VL, bool);

// v67 zig-0.14 shim: bool-vector AND/OR are not operators in 0.14 —
// express them as @select over splats (lane count inferred).
fn vbool_and(a: VB, b: VB) VB { return @select(bool, a, b, @as(VB, @splat(false))); }
fn vbool_or(a: VB, b: VB) VB { return @select(bool, a, @as(VB, @splat(true)), b); }

fn vbool_not(a: VB) VB { return @select(bool, a, @as(VB, @splat(false)), @as(VB, @splat(true))); }



inline fn vsplat(x: f32) VF {
    return @splat(x);
}

inline fn vsignbit(h: VF) VB {
    const bits = @as(@Vector(VL, u32), @bitCast(h));
    return (bits & @as(@Vector(VL, u32), @splat(0x80000000))) != @as(@Vector(VL, u32), @splat(0));
}

inline fn vtrue() VB {
    return @splat(true);
}

/// The vectorized stable quadratic — the scalar tree, lane for lane
/// (A==0 linear/const paths, q==0 double-root-at-0, sorted roots).
inline fn solveQuadVec(A: VF, h: VF, C: VF) struct { has: VB, t0: VF, t1: VF } {
    const zero = vsplat(0.0);
    const lin = -C / (vsplat(2.0) * h); // h==0 lanes: inf/NaN, masked next
    const lin_g = @select(f32, h == zero, zero, lin);
    const disc = h * h - A * C;
    const has_disc = disc >= zero;
    const s = @sqrt(@select(f32, has_disc, disc, zero));
    const q = -(h + @select(f32, vsignbit(h), -s, s)); // exact copysign
    const qz = q == zero;
    const r_a = @select(f32, A == zero, lin_g, q / A);
    const t1v = @select(f32, qz, zero, r_a);
    const t2v = @select(f32, qz, zero, C / q);
    const has = @select(bool, A == zero, h != zero, has_disc);
    return .{ .has = has, .t0 = @min(t1v, t2v), .t1 = @max(t1v, t2v) };
}

/// The vectorized quadInside + solidPick, fused, per lane — the scalar
/// law verbatim (two branches for A<0, always-inside for A<0 & no
/// roots, the linear half-line for A==0). slab_lo/slab_hi are VALUES
/// (pass +-inf for the ellipsoid's no-slab case). Returns the visible t
/// or -inf (miss).
inline fn solidTraceVec(A: VF, h: VF, C: VF, slab_lo: VF, slab_hi: VF) VF {
    const NEG_INF = vsplat(-std.math.inf(f32));
    const POS_INF = vsplat(std.math.inf(f32));
    const NEAR = vsplat(MOSAIC_S_NEAR);
    const FAR = vsplat(MOSAIC_S_FAR);
    const zero = vsplat(0.0);
    const tru = vtrue();

    const rq = solveQuadVec(A, h, C);
    const an = A < zero;
    const az = A == zero;
    const hpos = h > zero;
    const lin = -C / (vsplat(2.0) * h);
    const lin_g = @select(f32, h == zero, zero, lin);

    // interval A (see the scalar quadInside):
    //   A>0 & roots : [t0, t1]      A<0 & roots : [-inf, t0]
    //   A<0 & !roots: [-inf, +inf]  A==0 & h!=0 : h>0 ? [-inf,tr] : [tr,+inf]
    //   A==0 & h==0 : C<0 ? [-inf,+inf] : empty
    //   A>0 & !roots: empty
    const a_lo = @select(f32, az, @select(f32, hpos, NEG_INF, lin_g), @select(f32, an, NEG_INF, rq.t0));
    const a_hi = @select(f32, az, @select(f32, hpos, lin_g, POS_INF), @select(f32, an, @select(f32, rq.has, rq.t0, POS_INF), rq.t1));
    const a_ok = @select(bool, az, @select(bool, h == zero, C < zero, h != zero), @select(bool, an, tru, rq.has));
    // interval B: A<0 & roots only: [t1, +inf]
    const b_lo = rq.t1;
    const b_ok = vbool_and(an, rq.has);

    // clip both to the slab, then solidPick (segment A first, then B)
    const A_lo = @max(a_lo, slab_lo);
    const A_hi = @min(a_hi, slab_hi);
    const A_ok = vbool_and(a_ok, A_lo <= A_hi);
    const B_lo = @max(b_lo, slab_lo);
    const B_hi = slab_hi; // B is [t1, +inf): only the slab clips the top
    const B_ok = vbool_and(b_ok, B_lo <= B_hi);

    const A_behind = A_hi <= NEAR;
    const A_entry = vbool_and(vbool_not(A_behind), vbool_and(A_lo > NEAR, A_lo <= FAR));
    const A_exit = vbool_and(vbool_not(A_behind), vbool_and(vbool_not(A_entry), A_hi <= FAR));
    const t_A = @select(f32, A_lo > NEAR, A_lo, A_hi);
    const B_behind = B_hi <= NEAR;
    const B_entry = vbool_and(vbool_not(B_behind), vbool_and(B_lo > NEAR, B_lo <= FAR));
    const B_exit = vbool_and(vbool_not(B_behind), vbool_and(vbool_not(B_entry), B_hi <= FAR));
    const t_B = @select(f32, B_lo > NEAR, B_lo, B_hi);

    const hit_A = vbool_and(vbool_and(A_ok, vbool_not(A_behind)), vbool_or(A_entry, A_exit));
    const hit_B = vbool_and(vbool_and(B_ok, vbool_not(B_behind)), vbool_or(B_entry, B_exit));
    return @select(f32, hit_A, t_A, @select(f32, hit_B, t_B, NEG_INF));
}

/// The z-slab'd quadric kinds (cylinder/cone/paraboloid/hyperboloid):
/// build the slab interval per lane (the scalar zSlab's rcp form, with
/// the dz==0 axis-parallel case select-sanitized — no NaN), then
/// solidTraceVec.
inline fn zSlabTraceVec(
    z0: f32,
    z1: f32,
    lz: VF,
    ldz: VF,
    A: VF,
    h: VF,
    C: VF,
) VF {
    const NEG_INF = vsplat(-std.math.inf(f32));
    const POS_INF = vsplat(std.math.inf(f32));
    const din = ldz == vsplat(0.0);
    const rcp = vsplat(1.0) / ldz; // +-inf on din lanes, masked next
    const v0 = vsplat(z0);
    const v1 = vsplat(z1);
    const ta = @select(f32, din, NEG_INF, (v0 - lz) * rcp);
    const tb = @select(f32, din, POS_INF, (v1 - lz) * rcp);
    const lo = @min(ta, tb);
    const hi = @max(ta, tb);
    // parallel-and-outside -> the empty interval (lo>hi everywhere)
    const oin = vbool_and(lz >= v0, lz <= v1);
    const slo = @select(f32, vbool_and(din, oin), NEG_INF, lo);
    const shi = @select(f32, vbool_and(din, oin), POS_INF, hi);
    return solidTraceVec(A, h, C, slo, shi);
}

/// The box: the scalar 3-slab with per-axis reciprocals, the d==0
/// axis-parallel case select-sanitized (inside -> no clip, outside ->
/// miss), then the solidPick near/far rule.
inline fn boxTraceVec(
    k0: f32,
    k1: f32,
    k2: f32,
    lx: VF,
    ly: VF,
    lz: VF,
    ldx: VF,
    ldy: VF,
    ldz: VF,
) VF {
    const NEG_INF = vsplat(-std.math.inf(f32));
    const POS_INF = vsplat(std.math.inf(f32));
    const NEAR = vsplat(MOSAIC_S_NEAR);
    const FAR = vsplat(MOSAIC_S_FAR);
    const one = vsplat(1.0);
    var miss: VB = @splat(false);
    var lo = NEG_INF;
    var hi = POS_INF;
    // x axis
    {
        const d = ldx * vsplat(k0);
        const o = lx * vsplat(k0);
        const din = d == vsplat(0.0);
        const oin = vbool_and(o >= -one, o <= one);
        miss = vbool_or(miss, vbool_and(din, vbool_not(oin)));
        const rcp = vsplat(1.0) / d;
        const ta = @select(f32, din, NEG_INF, (vsplat(-1.0) - o) * rcp);
        const tb = @select(f32, din, POS_INF, (one - o) * rcp);
        lo = @max(lo, @min(ta, tb));
        hi = @min(hi, @max(ta, tb));
    }
    // y axis
    {
        const d = ldy * vsplat(k1);
        const o = ly * vsplat(k1);
        const din = d == vsplat(0.0);
        const oin = vbool_and(o >= -one, o <= one);
        miss = vbool_or(miss, vbool_and(din, vbool_not(oin)));
        const rcp = vsplat(1.0) / d;
        const ta = @select(f32, din, NEG_INF, (vsplat(-1.0) - o) * rcp);
        const tb = @select(f32, din, POS_INF, (one - o) * rcp);
        lo = @max(lo, @min(ta, tb));
        hi = @min(hi, @max(ta, tb));
    }
    // z axis
    {
        const d = ldz * vsplat(k2);
        const o = lz * vsplat(k2);
        const din = d == vsplat(0.0);
        const oin = vbool_and(o >= -one, o <= one);
        miss = vbool_or(miss, vbool_and(din, vbool_not(oin)));
        const rcp = vsplat(1.0) / d;
        const ta = @select(f32, din, NEG_INF, (vsplat(-1.0) - o) * rcp);
        const tb = @select(f32, din, POS_INF, (one - o) * rcp);
        lo = @max(lo, @min(ta, tb));
        hi = @min(hi, @max(ta, tb));
    }
    const overlap = vbool_and(lo <= hi, vbool_not(miss));
    const behind = hi <= NEAR;
    const entry = vbool_and(vbool_not(behind), vbool_and(lo > NEAR, lo <= FAR));
    const exit = vbool_and(vbool_not(behind), vbool_and(vbool_not(entry), hi <= FAR));
    const t = @select(f32, lo > NEAR, lo, hi);
    return @select(f32, vbool_and(vbool_and(overlap, vbool_not(behind)), vbool_or(entry, exit)), t, NEG_INF);
}

/// v72: the capsule, lane-wise — the scalar convex-union law verbatim:
/// cylinder piece (the solidTraceVec interval selects, clipped to the
/// z-slab) ∪ two cap spheres (solveQuadVec each), then
/// T_in = min(entries), T_out = max(exits), then the near/far pick.
/// Bit-identity notes vs the scalar path: (a) empty pieces map to
/// (+inf entry, -inf exit) so min/max skip them, exactly like the
/// scalar's "only update on a real piece"; (b) the az & h==0 & C<0
/// cylinder lane yields [0,+inf) here vs (-inf,+inf) in quadInside —
/// provably invisible: that lane needs dx==dy==0 AND lx==ly==0 (a
/// ray exactly ON the axis), and there the slab bounds / cap spheres
/// dominate both T_in and T_out (the [0 vs -inf] lower end is either
/// clipped by the slab or below S_NEAR on both paths — the boundary
/// decision is identical). G7 pins the whole contract byte-for-byte
/// over capsule-bearing scenes.
inline fn capsuleTraceVec(
    k0: f32,
    z0: f32,
    z1: f32,
    lx: VF,
    ly: VF,
    lz: VF,
    ldx: VF,
    ldy: VF,
    ldz: VF,
) VF {
    const NEG_INF = vsplat(-std.math.inf(f32));
    const POS_INF = vsplat(std.math.inf(f32));
    const NEAR = vsplat(MOSAIC_S_NEAR);
    const FAR = vsplat(MOSAIC_S_FAR);
    const zero = vsplat(0.0);
    const one = vsplat(1.0);
    const kv = vsplat(k0);

    // --- the cylinder piece (the solidTraceVec select trees verbatim) ---
    const Ac = kv * (ldx * ldx + ldy * ldy);
    const hc = kv * (lx * ldx + ly * ldy);
    const Cc = kv * (lx * lx + ly * ly) - one;
    const din = ldz == zero;
    const rcp = one / ldz; // +-inf on din lanes, masked next
    const v0 = vsplat(z0);
    const v1 = vsplat(z1);
    const ta = @select(f32, din, NEG_INF, (v0 - lz) * rcp);
    const tb = @select(f32, din, POS_INF, (v1 - lz) * rcp);
    const lo = @min(ta, tb);
    const hi = @max(ta, tb);
    const oin = vbool_and(lz >= v0, lz <= v1);
    const slo = @select(f32, vbool_and(din, oin), NEG_INF, lo);
    const shi = @select(f32, vbool_and(din, oin), POS_INF, hi);

    const rq = solveQuadVec(Ac, hc, Cc);
    const an = Ac < zero; // never true (A >= 0) — kept for tree parity
    const az = Ac == zero;
    const hpos = hc > zero;
    const lin = -Cc / (vsplat(2.0) * hc);
    const lin_g = @select(f32, hc == zero, zero, lin);
    const a_lo = @select(f32, az, @select(f32, hpos, NEG_INF, lin_g), rq.t0);
    const a_hi = @select(f32, az, @select(f32, hpos, lin_g, POS_INF), @select(f32, an, @select(f32, rq.has, rq.t0, POS_INF), rq.t1));
    const a_ok = @select(bool, az, @select(bool, hc == zero, Cc < zero, hc != zero), @select(bool, an, vtrue(), rq.has));
    const c_lo = @max(a_lo, slo);
    const c_hi = @min(a_hi, shi);
    const c_ok = vbool_and(a_ok, c_lo <= c_hi);

    // --- the two cap spheres (A > 0 strictly: has ? [t0,t1] : empty) ---
    const d2 = ldx * ldx + ldy * ldy + ldz * ldz;
    const Ad = kv * d2;
    // z0 end
    const oz0 = lz - v0;
    const r0 = solveQuadVec(Ad, kv * (lx * ldx + ly * ldy + oz0 * ldz), kv * (lx * lx + ly * ly + oz0 * oz0) - one);
    // z1 end
    const oz1 = lz - v1;
    const r1 = solveQuadVec(Ad, kv * (lx * ldx + ly * ldy + oz1 * ldz), kv * (lx * lx + ly * ly + oz1 * oz1) - one);

    // --- the convex-union interval (empty pieces neutralized) ---
    const INF_LO = POS_INF;
    const INF_HI = NEG_INF;
    const t_in = @min(
        @select(f32, c_ok, c_lo, INF_LO),
        @min(
            @select(f32, r0.has, r0.t0, INF_LO),
            @select(f32, r1.has, r1.t0, INF_LO),
        ),
    );
    const t_out = @max(
        @select(f32, c_ok, c_hi, INF_HI),
        @max(
            @select(f32, r0.has, r0.t1, INF_HI),
            @select(f32, r1.has, r1.t1, INF_HI),
        ),
    );
    const valid = t_in <= t_out;
    const behind = t_out <= NEAR;
    const entry = vbool_and(vbool_not(behind), vbool_and(t_in > NEAR, t_in <= FAR));
    const exit = vbool_and(vbool_not(behind), vbool_and(vbool_not(entry), t_out <= FAR));
    const t = @select(f32, t_in > NEAR, t_in, t_out);
    return @select(f32, vbool_and(vbool_and(valid, vbool_not(behind)), vbool_or(entry, exit)), t, NEG_INF);
}

/// Render one tile with the 8-lane pixel batcher. BIT-IDENTICAL to
/// renderTile (G7); the list walk, glow order and first-wins tie-break
/// are the scalar contract verbatim.
pub fn renderTileVec(
    tab: *const PrimTable,
    prep: []const Prep,
    cam: *const Camera,
    tx: u32,
    ty: u32,
    list: []const u16,
    out: []Hit,
    st: ?*Stats,
) void {
    renderTileVecCore(tab, prep, cam, tx, ty, list, out, 0, 0, cam.w, st);
}

/// v76: the PACKED-TILE store of the 8-lane loop — the form the ABI
/// oracle renders through (row-major npx*npy Hit rows within the tile;
/// the same (ox, oy, stride) split renderTileCore gives the scalar
/// path). The lila_mosaic bridge could not use renderTileVec before
/// this: its full-frame store demands a w*h Hit buffer the bridge's
/// ledger forbids, so the v74 oracle ran the SCALAR packed path —
/// measured 1.26x-2.96x the vec cost (bench_mosaic_abi, this sandbox).
/// BIT-IDENTICAL to renderTilePacked: same rays, same trees, lane-wise —
/// pinned by the analytic gate's packed-vec leg over the mixed + dense
/// scenes, and cross-checked THROUGH the ABI by test_mosaic_abi's A4
/// (the vec bridge against the module's scalar renderTilePacked, byte
/// for byte, every tile).
pub fn renderTilePackedVec(
    tab: *const PrimTable,
    prep: []const Prep,
    cam: *const Camera,
    tx: u32,
    ty: u32,
    list: []const u16,
    out: []Hit, // len >= min(TILE, w-px0) * min(TILE, h-py0)
    st: ?*Stats,
) void {
    const px0 = tx * MOSAIC_TILE;
    const py0 = ty * MOSAIC_TILE;
    if (px0 >= cam.w or py0 >= cam.h) return;
    const npx = @min(MOSAIC_TILE, cam.w - px0);
    renderTileVecCore(tab, prep, cam, tx, ty, list, out, px0, py0, npx, st);
}

/// The one 8-lane tile renderer core (renderTileVec is the full-frame
/// view: origin (0,0), stride cam.w; renderTilePackedVec is the packed
/// view: origin (px0, py0), stride npx) — writes
/// out[(y - oy) * stride + (x - ox)] for the tile's in-frame pixels.
fn renderTileVecCore(
    tab: *const PrimTable,
    prep: []const Prep,
    cam: *const Camera,
    tx: u32,
    ty: u32,
    list: []const u16,
    out: []Hit,
    ox: u32,
    oy: u32,
    stride: u32,
    st: ?*Stats,
) void {
    @setFloatMode(.strict);
    const px0 = tx * MOSAIC_TILE;
    const py0 = ty * MOSAIC_TILE;
    if (px0 >= cam.w or py0 >= cam.h) return;
    const du = 2.0 * cam.ut / @as(f32, @floatFromInt(cam.w));
    const dv = 2.0 * cam.vt / @as(f32, @floatFromInt(cam.h));
    const npx = @min(MOSAIC_TILE, cam.w - px0);
    const npy = @min(MOSAIC_TILE, cam.h - py0);

    // v90 THE EMPTY-BIN TEMPLATE FILL (renderTileCore's own law — the
    // vec lanes add nothing when there is nothing to trace)
    if (list.len == 0) {
        const tpl: Hit = .{};
        var py: u32 = 0;
        while (py < npy) : (py += 1) {
            const y = py0 + py;
            const row = @as(usize, y - oy) * stride + (px0 - ox);
            var k: usize = 0;
            while (k < npx) : (k += 1) out[row + k] = tpl;
        }
        return;
    }

    const NEG_INF = vsplat(-std.math.inf(f32));
    const POS_INF = vsplat(std.math.inf(f32));
    const NEAR = vsplat(MOSAIC_S_NEAR);
    const FAR = vsplat(MOSAIC_S_FAR);
    const one = vsplat(1.0);

    var py: u32 = 0;
    while (py < npy) : (py += 1) {
        const y = py0 + py;
        const v = cam.vt - dv * (@as(f32, @floatFromInt(y)) + 0.5);
        var gx: u32 = 0;
        while (gx * VL < npx) : (gx += 1) {
            const px_base = gx * VL;
            // per-lane ray dirs (out-of-frame lanes repeat the last
            // in-frame pixel: deterministic, their results are dropped)
            var dxs: [VL]f32 = undefined;
            var dys: [VL]f32 = undefined;
            var valid: [VL]bool = undefined;
            var lane: u32 = 0;
            while (lane < VL) : (lane += 1) {
                const x = px0 + px_base + lane;
                const xc = @min(x, cam.w - 1);
                dxs[lane] = -cam.ut + du * (@as(f32, @floatFromInt(xc)) + 0.5);
                dys[lane] = v;
                valid[lane] = x < cam.w;
            }
            const dxv: VF = dxs;
            const dyv: VF = dys;
            const dzv = one;
            const inv_d2v = one / (dxv * dxv + dyv * dyv + one);
            // v71: 1/|d| for the front-to-back skip (all 8 lanes share v,
            // but the x-extremes differ per lane — keep it per-lane)
            const rcp_dv = one / @sqrt(dxv * dxv + dyv * dyv + one);

            var best_t = POS_INF;
            var best_id: @Vector(VL, u32) = @splat(NO_HIT);
            var glow_gr = vsplat(0.0);
            var glow_gg = vsplat(0.0);
            var glow_gb = vsplat(0.0);
            var glow_ga = vsplat(0.0);

            for (list) |id| {
                const p = &prep[id];
                if (st) |s| s.visited += VL;
                // v71 front-to-back skip, per lane — all-lanes-skip required
                // to continue (a lane that would skip but solves anyway
                // cannot win — the skip is provably conservative — so the
                // extra solve is harmless and the outputs stay identical
                // to the scalar path's)
                const t_lo_v = vsplat(p.t_base) * rcp_dv;
                const skip_v = t_lo_v > best_t * vsplat(MOSAIC_SKIP_R) + vsplat(MOSAIC_SKIP_A);
                if (@reduce(.And, skip_v)) {
                    if (st) |s| s.skipped += VL;
                    continue;
                }
                // world-frame reject
                const ocx = vsplat(p.ocx);
                const ocy = vsplat(p.ocy);
                const ocz = vsplat(p.ocz);
                const tcav = ocx * dxv + ocy * dyv + ocz * dzv;
                const dmin2v = vsplat(p.oc2) - tcav * tcav * inv_d2v;
                const alive = dmin2v <= vsplat(p.rb2);
                if (st) |s| {
                    const z32: @Vector(VL, u32) = @splat(0);
                    const o32: @Vector(VL, u32) = @splat(1);
                    s.rejected += @reduce(.Add, @select(u32, alive, z32, o32));
                }
                if (!@reduce(.Or, alive)) continue;
                const cl = &tab.cold[id];
                if (cl.kind == .glow) {
                    // the kernel, the scalar tree lane-wise
                    const tt = tcav * inv_d2v;
                    const clamp_lo = tt < NEAR;
                    const clamp_hi = tt > FAR;
                    const tt_c = @select(f32, clamp_lo, NEAR, @select(f32, clamp_hi, FAR, tt));
                    const rx = ocx - tt_c * dxv;
                    const ry = ocy - tt_c * dyv;
                    const rz = ocz - tt_c * dzv;
                    const dd_c = rx * rx + ry * ry + rz * rz;
                    const dd = @select(f32, clamp_lo, dd_c, @select(f32, clamp_hi, dd_c, dmin2v));
                    var a = one - dd * vsplat(cl.k1);
                    a = @select(f32, a < vsplat(0.0), vsplat(0.0), a);
                    a = a * a;
                    const r = vsplat(@as(f32, @floatFromInt((cl.rgba >> 24) & 0xFF)) * (1.0 / 255.0));
                    const g = vsplat(@as(f32, @floatFromInt((cl.rgba >> 16) & 0xFF)) * (1.0 / 255.0));
                    const b = vsplat(@as(f32, @floatFromInt((cl.rgba >> 8) & 0xFF)) * (1.0 / 255.0));
                    const al = vsplat(@as(f32, @floatFromInt(cl.rgba & 0xFF)) * (1.0 / 255.0));
                    glow_gr += a * r;
                    glow_gg += a * g;
                    glow_gb += a * b;
                    glow_ga += a * al;
                    if (st) |s| {
                        // v71: count ACTIVE kernels only (the scalar path's
                        // semantics — v70 counted every visit here)
                        const z32: @Vector(VL, u32) = @splat(0);
                        const o32: @Vector(VL, u32) = @splat(1);
                        s.glow_adds += @reduce(.Add, @select(u32, a > vsplat(0.0), o32, z32));
                    }
                    continue;
                }
                if (st) |s| s.solid_traces += VL;
                // rotate the 8 dirs into local (v71 identity fast path:
                // 15 vector ops saved on exactly-unrotated prims)
                var ldx: VF = undefined;
                var ldy: VF = undefined;
                var ldz: VF = undefined;
                if (p.ident != 0) {
                    ldx = dxv;
                    ldy = dyv;
                    ldz = dzv;
                } else {
                    ldx = vsplat(p.r0x) * dxv + vsplat(p.r0y) * dyv + vsplat(p.r0z) * dzv;
                    ldy = vsplat(p.r1x) * dxv + vsplat(p.r1y) * dyv + vsplat(p.r1z) * dzv;
                    ldz = vsplat(p.r2x) * dxv + vsplat(p.r2y) * dyv + vsplat(p.r2z) * dzv;
                }
                const lx = vsplat(p.lx);
                const ly = vsplat(p.ly);
                const lz = vsplat(p.lz);
                var t_cand: VF = NEG_INF;
                switch (cl.kind) {
                    .ellipsoid => {
                        const k0 = vsplat(cl.k0);
                        const k1 = vsplat(cl.k1);
                        const k2 = vsplat(cl.k2);
                        t_cand = solidTraceVec(
                            k0 * ldx * ldx + k1 * ldy * ldy + k2 * ldz * ldz,
                            k0 * lx * ldx + k1 * ly * ldy + k2 * lz * ldz,
                            k0 * lx * lx + k1 * ly * ly + k2 * lz * lz - one,
                            NEG_INF,
                            POS_INF,
                        );
                    },
                    .cylinder => {
                        const k0 = vsplat(cl.k0);
                        const k1 = vsplat(cl.k1);
                        t_cand = zSlabTraceVec(cl.z0, cl.z1, lz, ldz, k0 * ldx * ldx + k1 * ldy * ldy, k0 * lx * ldx + k1 * ly * ldy, k0 * lx * lx + k1 * ly * ly - one);
                    },
                    .cone => {
                        const k0 = vsplat(cl.k0);
                        const k1 = vsplat(cl.k1);
                        const rz = vsplat(cl.k2) * lz + vsplat(cl.k3);
                        const rdz = vsplat(cl.k2) * ldz;
                        t_cand = zSlabTraceVec(cl.z0, cl.z1, lz, ldz, k0 * ldx * ldx + k1 * ldy * ldy - rdz * rdz, k0 * lx * ldx + k1 * ly * ldy - rz * rdz, k0 * lx * lx + k1 * ly * ly - rz * rz);
                    },
                    .paraboloid => {
                        const k0 = vsplat(cl.k0);
                        const k1 = vsplat(cl.k1);
                        t_cand = zSlabTraceVec(cl.z0, cl.z1, lz, ldz, k0 * ldx * ldx + k1 * ldy * ldy, k0 * lx * ldx + k1 * ly * ldy - vsplat(0.5) * ldz, k0 * lx * lx + k1 * ly * ly - lz);
                    },
                    .hyperboloid => {
                        const k0 = vsplat(cl.k0);
                        const k1 = vsplat(cl.k1);
                        const k2 = vsplat(cl.k2);
                        t_cand = zSlabTraceVec(cl.z0, cl.z1, lz, ldz, k0 * ldx * ldx + k1 * ldy * ldy - k2 * ldz * ldz, k0 * lx * ldx + k1 * ly * ldy - k2 * lz * ldz, k0 * lx * lx + k1 * ly * ly - k2 * lz * lz - one);
                    },
                    .box => {
                        t_cand = boxTraceVec(cl.k0, cl.k1, cl.k2, lx, ly, lz, ldx, ldy, ldz);
                    },
                    .disc => {
                        const rcp = one / ldz;
                        const t = (vsplat(cl.z0) - lz) * rcp;
                        const px = lx + t * ldx;
                        const pyy = ly + t * ldy;
                        const inside = vsplat(cl.k0) * px * px + vsplat(cl.k1) * pyy * pyy <= one;
                        const inrange = vbool_and(t > NEAR, t <= FAR);
                        const ok = vbool_and(vbool_and(ldz != vsplat(0.0), inside), inrange);
                        t_cand = @select(f32, ok, t, NEG_INF);
                    },
                    .capsule => {
                        t_cand = capsuleTraceVec(cl.k0, cl.z0, cl.z1, lx, ly, lz, ldx, ldy, ldz);
                    },
                    .glow => unreachable, // handled above
                }
                // min-hit update: strict <, first-listed wins ties — and
                // ONLY real hits participate (t_cand = -inf is the miss
                // marker; comparing it raw would let a LATER prim's miss
                // wipe an EARLIER prim's hit. The scalar path's
                // "if (tracePrim()) |tr|" guard, as a mask.)
                const better = vbool_and(t_cand < best_t, t_cand > NEG_INF);
                const idv: @Vector(VL, u32) = @splat(id);
                best_t = @select(f32, better, t_cand, best_t);
                best_id = @select(u32, better, idv, best_id);
                if (st) |s| {
                    const z32: @Vector(VL, u32) = @splat(0);
                    const o32: @Vector(VL, u32) = @splat(1);
                    s.solid_hits += @reduce(.Add, @select(u32, better, o32, z32));
                }
            }

            // store the lanes (vectors -> arrays for runtime indexing)
            const bt_arr: [VL]f32 = best_t;
            const bid_arr: [VL]u32 = best_id;
            const gr_arr: [VL]f32 = glow_gr;
            const gg_arr: [VL]f32 = glow_gg;
            const gb_arr: [VL]f32 = glow_gb;
            const ga_arr: [VL]f32 = glow_ga;
            lane = 0;
            while (lane < VL) : (lane += 1) {
                if (!valid[lane]) continue;
                const x = px0 + px_base + lane;
                // v76: the (ox, oy, stride) store — the full-frame view
                // (origin 0, stride cam.w) is the old expression verbatim;
                // the packed view (origin (px0, py0), stride npx) is the
                // ABI's row-major tile contract, same as renderTileCore's
                const slot = &out[@as(usize, y - oy) * stride + (x - ox)];
                slot.* = .{ .t = -1.0, .id = NO_HIT, .zq = 0 };
                const bt: f32 = bt_arr[lane];
                if (bt > MOSAIC_S_NEAR and bt <= MOSAIC_S_FAR) {
                    const bid = bid_arr[lane];
                    // scalar re-trace for the winner's detail + normal —
                    // the SAME trees, so t agrees bit-for-bit (the G7
                    // gate proves it; this orelse is the runtime assert)
                    const ldx = prep[bid].r0x * dxs[lane] + prep[bid].r0y * dys[lane] + prep[bid].r0z;
                    const ldy = prep[bid].r1x * dxs[lane] + prep[bid].r1y * dys[lane] + prep[bid].r1z;
                    const ldz = prep[bid].r2x * dxs[lane] + prep[bid].r2y * dys[lane] + prep[bid].r2z;
                    const tr = tracePrim(&tab.cold[bid], prep[bid].lx, prep[bid].ly, prep[bid].lz, ldx, ldy, ldz).?;
                    const n = shadeNormal(&tab.cold[bid], &prep[bid], dxs[lane], dys[lane], 1.0, tr);
                    slot.t = bt;
                    slot.id = bid;
                    slot.zq = @intFromFloat(@floor(bt / MOSAIC_EPS));
                    slot.nx = n[0];
                    slot.ny = n[1];
                    slot.nz = n[2];
                }
                slot.gr = gr_arr[lane];
                slot.gg = gg_arr[lane];
                slot.gb = gb_arr[lane];
                slot.ga = ga_arr[lane];
            }
        }
    }
}
