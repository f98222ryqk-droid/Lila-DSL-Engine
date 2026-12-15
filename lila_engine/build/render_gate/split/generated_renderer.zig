//! ============================================================================
//! generated_renderer.zig — opt::render v89 synthesis
//! ============================================================================
//! cart      : demo/render_sphere_split.lila
//! manifest  : #scene  hash 39b118d4eea62070
//! kinds     : sphere+glow (a kind byte outside the declared set is a BadSpec at
//!             build — the manifest IS the contract, RG5)
//! style    : #toon cel 2-band 0.3515625 (squared tests + sign guard), baked sun, 1024-entry ramp LUT
//! plane     : 192 prims (the bridge statics size by MOSAIC_MAX_PRIMS;
//!             lila.h's 2048 stays the ABI ceiling)
//!
//! ABI       : drop-in replacement for runtime/src/mosaic.zig. lila_mosaic.zig
//!             imports THIS file as `mosaic`; lila_c.zig / wasm.zig and every
//!             host stay untouched. Every extern row is comptime-pinned; the
//!             gate cross-pins the sizes against mosaic.zig (RG6).
//!
//! THE LAWS THIS MODULE IS SPECIALIZED UNDER (docs/OPT_RENDER.md section 0):
//!   L1 same-tree substitution — the sphere's k0 = k1 = k2 (buildTable
//!      computes 1/(a*a) three times, identical bits); ONE value feeds the
//!      verbatim generic tree. No reassociation, no factoring.
//!   L2 dead-branch elimination — the kind arms outside the manifest never
//!      exist; the A < 0 two-nappe law never exists in the vectorized
//!      sphere solve (A = k*(dx^2+dy^2+dz^2) >= 0; NaN A keeps the generic
//!      behavior because a NaN compare is false, which IS the not-taken
//!      arm the specialization hardcodes).
//!   L3 identity-op elimination — the sphere archetype's prep rows are
//!      EXACTLY identity, so the loop's ident fast path always fires.
//!   L4 equivalence-class normalization — a sphere's quaternion cannot
//!      change its geometry (a == b == c); prep stores identity rows and
//!      l = -oc. The gate pins equality against generic-mosaic-fed-the-
//!      same-spec-with-identity-quat.
//!   The binning exemption — the synthesized exact-conic bound (v78: ONE
//!      sqrt + ONE division per axis, camera-relative; the generic tangent
//!      cone costs asin+atan2+tan per axis) is conservative — an added
//!      visit is rejected by the exact bounding-sphere reject or
//!      contributes exactly 0 to the glow sums, so outputs stay
//!      byte-identical (RG1) while bins are pinned by the coverage
//!      battery (RG2) against brute-force ray truth.
//!
//! THE STYLE PLANE: gr..ga carry the FUSED final color (style(winner) + additive glow) — different bits BY DESIGN, pinned by RG3's independent reference.
//!
//! GENERATED FILE — do not edit. Regenerate: lilac render demo/render_sphere_split.lila -o <dir>
//! Gate: runtime/src/test_render_gen.zig via scripts/render_gate.sh
const std = @import("std");

// ---------------- constants (the ABI plane) ----------------

/// the manifest's plane cap. The bridge's statics size by this symbol
/// (lila_mosaic.zig: hot/cold/prep/order/ranges/list_scratch) — a 320-prim
/// game carries 320-prim statics, not 2048. lila.h's LILA_MOSAIC_MAX_PRIMS
/// (2048) stays the ABI CEILING: a host over-feeding the declared plane is
/// answered ERR_BAD_COUNT, loudly (the manifest is the contract).
pub const MOSAIC_MAX_PRIMS: u32 = 192;
pub const MOSAIC_MAX_LIST: u32 = MOSAIC_MAX_PRIMS;
/// ABI-pinned (lila.h LILA_MOSAIC_TILE; per-game tiling is roadmap wave 3)
pub const MOSAIC_TILE: u32 = 32;
pub const MOSAIC_S_NEAR: f32 = 0.5;
pub const MOSAIC_S_FAR: f32 = 50.0;
pub const MOSAIC_EPS: f32 = 2.5e-4; // 0.25 mm — the z quantization step
pub const MOSAIC_BIN_SLACK: f32 = 1.001;
pub const MOSAIC_SKIP_R: f32 = 1.001;
pub const MOSAIC_SKIP_A: f32 = 1.0e-4;

pub fn tilesX(w: u32) u32 {
    return (w + MOSAIC_TILE - 1) / MOSAIC_TILE;
}
pub fn tilesY(h: u32) u32 {
    return (h + MOSAIC_TILE - 1) / MOSAIC_TILE;
}

// ---------------- the primitive table (load-time, immutable, SoA) ----------------

pub const Kind = enum(u8) {
    ellipsoid = 0,
    cylinder = 1,
    cone = 2,
    paraboloid = 3,
    hyperboloid = 4,
    box = 5,
    disc = 6,
    glow = 7,
    capsule = 8,
};

/// Everything the per-pixel reject and the binning read (16 B).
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
/// THE MANIFEST'S CLASSES: only the declared kinds can ever be resident
/// (buildTable enforces it); the other kind codes stay ABI-documented.
pub const ColdRow = extern struct {
    qx: f32,
    qy: f32,
    qz: f32,
    qw: f32,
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
pub const PrimSpec = extern struct {
    cx: f32 = 0,
    cy: f32 = 0,
    cz: f32 = 0,
    qx: f32 = 0,
    qy: f32 = 0,
    qz: f32 = 0,
    qw: f32 = 1,
    a: f32 = 1,
    b: f32 = 1,
    c: f32 = 1,
    r1: f32 = 0,
    z0: f32 = -1,
    z1: f32 = 1,
    kind: Kind = .ellipsoid,
    token: u16 = 0,
    rgba: u32 = 0xFFFFFFFF,
};

comptime {
    if (@sizeOf(PrimSpec) != 60) @compileError("PrimSpec must be 60 bytes (ABI-stable: lila.h promises LILA_MOSAIC_SPEC_STRIDE=60)");
}

pub const PackError = error{ CountMismatch, BadSpec };

/// Validate + pack a spec table into the SoA rows — the generic contract
/// (same accept/reject on the same rows) PLUS the manifest's loud classes:
/// a kind byte outside the declared set, or an a != b != c row under the
/// sphere archetype (or a != b under capsule), is a BadSpec that names its
/// row through the bridge's badRow(). The bounding radius is COMPUTED here
/// (callers cannot lie). Wave 2: the capsule/box arms are the generic
/// buildTable's math VERBATIM (same expressions, same bits).
pub fn buildTable(
    spec: []const PrimSpec,
    hot: []HotRow,
    cold: []ColdRow,
) PackError!void {
    if (spec.len != hot.len or spec.len != cold.len) return error.CountMismatch;
    for (spec, hot, cold) |p, *h, *cl| {
        if (!(p.a > 0 and p.b > 0 and p.c > 0)) return error.BadSpec;
        // the wire's kind byte is FOREIGN DATA (the v75 lesson): read the
        // RAW byte first, answer loudly, never trap. THE MANIFEST IS THE
        // CONTRACT — only this game's declared classes build here.
        const row_bytes: [*]const u8 = @ptrCast(&p);
        const kind_byte = row_bytes[@offsetOf(PrimSpec, "kind")];
        if (kind_byte != 0 and kind_byte != 7) return error.BadSpec;
        const is_glow = kind_byte == 7;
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
        const k3: f32 = 0;
        const z0 = p.z0;
        const z1 = p.z1;
        var rb: f32 = 0;

        switch (kind_byte) {
            0 => { // the SPHERE archetype: the manifest declares a == b == c
                // (the L4 equivalence class) — a squashed ellipsoid is a
                // LOUD BadSpec, never a silently-wrong render
                if (p.a != p.b or p.b != p.c) return error.BadSpec;
                // S1 (L1 same-tree substitution): the generic computes
                // 1/(a*a), 1/(b*b), 1/(c*c) — identical bits under
                // a == b == c — so ONE value feeds all three slots
                const k = 1.0 / (p.a * p.a);
                k0 = k;
                k1 = k;
                k2 = k;
                // v71.1: the TIGHT bound — max(a,b,c) (verbatim: same
                // expression, same bits, even though a == b == c makes
                // it p.a)
                rb = @max(p.a, @max(p.b, p.c));
            },
            7 => { // glow: a = sigma (falloff), support radius R rides c
                // (the generic validation verbatim)
                if (!(p.c > 0)) return error.BadSpec;
                k0 = 1.0 / (p.a * p.a); // 1/sigma^2
                k1 = 1.0 / (p.c * p.c); // 1/R^2
                rb = p.c; // support radius IS the bound (compact kernel)
            },

            else => unreachable, // the guard above rejected every foreign byte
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
            .kind = @enumFromInt(kind_byte),
            .flags = if (is_glow) 1 else 0,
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

/// Per-prim per-frame constants (76 B, ABI-pinned). ONE buffer for the whole
/// frame; nothing in the module owns memory.
pub const Prep = extern struct {
    ocx: f32,
    ocy: f32,
    ocz: f32,
    oc2: f32,
    rb2: f32,
    t_base: f32,
    ident: u8,
    _pad: [3]u8 = .{ 0, 0, 0 },
    lx: f32,
    ly: f32,
    lz: f32,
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
/// pinhole origin in world space. v78: the row shapes dispatch on the
/// manifest's declared kinds (sphere = the L4 identity; capsule/box = the
/// generic rotation rows verbatim; glow = the never-skip sentinel).
pub fn prepFrame(tab: *const PrimTable, cam_pos: [3]f32, out: []Prep) void {
    const n = tab.count();
    var i: u32 = 0;
    while (i < n) : (i += 1) {
        const h = &tab.hot[i];
        const cl = &tab.cold[i];
        const ocx = h.cx - cam_pos[0];
        const ocy = h.cy - cam_pos[1];
        const ocz = h.cz - cam_pos[2];
        const oc2 = ocx * ocx + ocy * ocy + ocz * ocz;
        // per-kind shapes (the oracle's prepFrame math, verbatim per arm):
        switch (cl.kind) {
            .glow => {
            const xx = cl.qx * cl.qx;
            const yy = cl.qy * cl.qy;
            const zz = cl.qz * cl.qz;
            const xy = cl.qx * cl.qy;
            const xz = cl.qx * cl.qz;
            const yz = cl.qy * cl.qz;
            const wx = cl.qw * cl.qx;
            const wy = cl.qw * cl.qy;
            const wz = cl.qw * cl.qz;
            const r0x = 1.0 - 2.0 * (yy + zz);
            const r0y = 2.0 * (xy + wz);
            const r0z = 2.0 * (xz - wy);
            const r1x = 2.0 * (xy - wz);
            const r1y = 1.0 - 2.0 * (xx + zz);
            const r1z = 2.0 * (yz + wx);
            const r2x = 2.0 * (xz + wy);
            const r2y = 2.0 * (yz - wx);
            const r2z = 1.0 - 2.0 * (xx + yy);
            const nx = -ocx;
            const ny = -ocy;
            const nz = -ocz;
            out[i] = .{
                .ocx = ocx,
                .ocy = ocy,
                .ocz = ocz,
                .oc2 = oc2,
                .rb2 = h.rb * h.rb,
                .t_base = -1.0e30, // emission is additive — never skippable
                .ident = 0,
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
            },
            .ellipsoid => {
            const nx = -ocx;
            const ny = -ocy;
            const nz = -ocz;
            out[i] = .{
                .ocx = ocx,
                .ocy = ocy,
                .ocz = ocz,
                .oc2 = oc2,
                .rb2 = h.rb * h.rb,
                .t_base = @sqrt(oc2) - h.rb,
                .ident = 1,
                .lx = 1.0 * nx + 0.0 * ny + 0.0 * nz,
                .ly = 0.0 * nx + 1.0 * ny + 0.0 * nz,
                .lz = 0.0 * nx + 0.0 * ny + 1.0 * nz,
                .r0x = 1.0,
                .r0y = 0.0,
                .r0z = 0.0,
                .r1x = 0.0,
                .r1y = 1.0,
                .r1z = 0.0,
                .r2x = 0.0,
                .r2y = 0.0,
                .r2z = 1.0,
            };
            },
            else => unreachable, // a foreign resident kind cannot be resident
        }
    }
}

// ---------------- the stable quadratic ----------------

/// Solve A t^2 + 2h t + C = 0. Returns false when there is no real root.
/// The stable pairing (Kahan): q = -(h + copysign(sqrt(disc), h)) avoids
/// the catastrophic cancellation of the naive (-h +- s)/A form when the
/// roots have very different magnitudes (near-tangent rays).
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
    cap_z0 = 9,
    cap_z1 = 10,
};

pub const DetailPub = Detail;
pub const TracePub = Trace;

const Trace = struct { t: f32, detail: Detail };

const Slab = struct { lo: f32, hi: f32, dlo: Detail, dhi: Detail };

const INF: f32 = std.math.inf(f32);

const QuadIv = struct { n: u2 = 0, seg: [2]QSeg = .{ .{ .lo = 0, .hi = 0 }, .{ .lo = 0, .hi = 0 } } };
const QSeg = struct { lo: f32, hi: f32 };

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
            return out;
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
        if (A < 0.0) {
            out.n = 1;
            out.seg[0] = .{ .lo = -INF, .hi = INF };
        }
        return out;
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

inline fn solidPick(quad: QuadIv, slab: Slab) ?Trace {
    var i: u2 = 0;
    while (i < quad.n) : (i += 1) {
        const qs = quad.seg[i];
        const lo = @max(qs.lo, slab.lo);
        const hi = @min(qs.hi, slab.hi);
        if (lo > hi) continue;
        if (hi <= MOSAIC_S_NEAR) continue;
        if (lo > MOSAIC_S_NEAR) {
            if (lo > MOSAIC_S_FAR) return null;
            const det = if (slab.lo > qs.lo) slab.dlo else .quadric;
            return .{ .t = lo, .detail = det };
        }
        if (hi > MOSAIC_S_FAR) return null;
        const det = if (slab.hi < qs.hi) slab.dhi else .quadric;
        return .{ .t = hi, .detail = det };
    }
    return null;
}

// ---------------- per-kind trace (the ONE code path) ----------------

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
            // the SPHERE archetype (the manifest's a == b == c contract).
            // S1 (L1): k = k0 = k1 = k2 (identical bits, enforced at pack) —
            // one load feeds the verbatim generic tree. The tree itself is
            // untouched: same association, same ops, same bits.
            const k = cl.k0;
            var r: [2]f32 = undefined;
            const has = solveQuad(
                k * dx * dx + k * dy * dy + k * dz * dz,
                k * lx * dx + k * ly * dy + k * lz * dz,
                k * lx * lx + k * ly * ly + k * lz * lz - 1.0,
                &r,
            );
            const A = k * dx * dx + k * dy * dy + k * dz * dz;
            const h = k * lx * dx + k * ly * dy + k * lz * dz;
            const C = k * lx * lx + k * ly * ly + k * lz * lz - 1.0;
            // self-bounded: the slab is everything (a sphere's A >= 0; the
            // generic quadInside's A < 0 branches are unreachable dead code
            // but kept VERBATIM here — this is the cold path, and verbatim
            // is the strongest proof)
            const slab = Slab{ .lo = -INF, .hi = INF, .dlo = .slab_z0, .dhi = .slab_z1 };
            return solidPick(quadInside(A, h, C, has, r[0], r[1]), slab);
        },
        .glow => unreachable, // handled on the world-frame path (the bridge answers ERR_GLOW)
        else => unreachable, // a kind byte outside this manifest's classes cannot be resident
    }
}

// ---------------- public world-frame single-ray probes ----------------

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
            // S1 (L1): one k load, the generic tree verbatim
            const k = cl.k0;
            nx = k * hx;
            ny = k * hy;
            nz = k * hz;
        },
        .glow => {},
        else => unreachable, // a kind byte outside this manifest's classes cannot be resident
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

/// The store step's direct normal — shadeNormal's sphere tree verbatim,
/// with t supplied by the caller (the vec solve's bt; G7-pinned equal to
/// the scalar tree's t). No detail code: a sphere's gradient is k*(l+t*d).
pub fn shadeNormalSphereFromT(
    cl: *const ColdRow,
    p: *const Prep,
    dx: f32,
    dy: f32,
    dz: f32,
    t: f32,
) [3]f32 {
    @setFloatMode(.strict);
    // local ray (shadeNormal's expressions verbatim)
    const ldx = p.r0x * dx + p.r0y * dy + p.r0z * dz;
    const ldy = p.r1x * dx + p.r1y * dy + p.r1z * dz;
    const ldz = p.r2x * dx + p.r2y * dy + p.r2z * dz;
    // local hit point + the gradient (S1: one k load, the generic tree)
    const k = cl.k0;
    const hx = p.lx + t * ldx;
    const hy = p.ly + t * ldy;
    const hz = p.lz + t * ldz;
    const nx = k * hx;
    const ny = k * hy;
    const nz = k * hz;
    // to world (shadeNormal's tail verbatim)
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
/// accumulation (unoccluded, sort-free, id order). gr..ga semantics per the
/// manifest: the legacy glow accumulation (no style — bit-identical, RG4) or
/// the FUSED final color (style(winner) + additive glow — the style plane,
/// RG3). 40 B, ABI-pinned.
pub const Hit = extern struct {
    t: f32 = -1.0, // solid hit t; < 0 = no solid (glow may still be > 0)
    id: u32 = NO_HIT,
    zq: u32 = 0, // floor(t / 0.25mm), the deterministic surface
    nx: f32 = 0,
    ny: f32 = 0,
    nz: f32 = 0,
    gr: f32 = 0,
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
    visited: u64 = 0,
    rejected: u64 = 0,
    skipped: u64 = 0,
    glow_adds: u64 = 0,
    solid_traces: u64 = 0,
    solid_hits: u64 = 0,
};

comptime {
    if (@sizeOf(Stats) != 48) @compileError("Stats must be 48 bytes (ABI-stable: lila.h promises LILA_MOSAIC_STATS_STRIDE=48)");
}

// ---------------- pass 0: binning (per-kind conservative bounds) ----------------

pub const TileRange = struct {
    tx0: u32,
    ty0: u32,
    tx1: u32, // inclusive
    ty1: u32,
};

/// A (u, v) slope box -> the tile box, shared by every bound. Unbounded
/// sides arrive as the +-1e30 sentinels and are clamped in FLOAT space
/// before the int conversion.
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

/// v72/v78: the SPHERE/GLOW arm — the EXACT projected-conic bound in
/// the CAMERA frame (prepFrame's oc = c − cam_pos; the §11 finding #2
/// fix). Per axis, the image's slope extremes are the two tangent lines
/// from the origin to the circle (c_axis, cz, r) — the x-z cross-section
/// argument: the tangent PLANE through the origin containing the y-axis
/// is tangent to the sphere <=> the LINE nx*x + nz*z = 0 is tangent to
/// the cross-section circle (the same distance equation), so the u-range
/// of the image is EXACTLY the u-range of the 2D tangent pair, which
/// axisConicRange solves in closed form (the quadratic's roots — one
/// sqrt + one division, zero asin/atan2/tan). null = that axis's shadow
/// wraps (the origin inside the axis disk) — unbounded, e.g. a sphere
/// above the camera genuinely spans the horizon. The finite sides carry
/// the sign-independent 0.1% outward slack (lo − |lo|*eps − abs,
/// hi + |hi|*eps + abs — v71.1: the slack must point OUTWARD regardless
/// of each bound's SIGN; v70 multiplied, which shrank positive
/// intervals, and the first repair divided, which shrank negative ones —
/// two razors, one per sign, both found by the vs-bench's splat arm as
/// single lost glow terms in 230k/2M pixels) so the ~1-2 ulp drift
/// between the closed-form roots and the oracle's atan2/asin/tan values
/// can never flip a tile index (RG2's ray-truth battery pins coverage;
/// +,-,*,/,sqrt are correctly rounded — the bound is platform-bit-stable
/// where the transcendentals were not).
fn binPrimSphereExact(
    tab: *const PrimTable,
    i: usize,
    cam: *const Camera,
    cam_pos: [3]f32,
    ntx: u32,
    nty: u32,
) ?TileRange {
    const h = &tab.hot[i];
    // the prep frame (prepFrame's oc expressions verbatim)
    const ox = h.cx - cam_pos[0];
    const oy = h.cy - cam_pos[1];
    const oz = h.cz - cam_pos[2];
    const rb = h.rb;
    // behind-cull (the generic law, camera-relative): the whole body at
    // z < S_NEAR is unreachable by the pinhole rays (their t IS their z)
    if (oz + rb < MOSAIC_S_NEAR) return null;
    // camera inside the support ball: the image really wraps the horizon
    const oc2 = ox * ox + oy * oy + oz * oz;
    if (oc2 <= rb * rb) return .{ .tx0 = 0, .ty0 = 0, .tx1 = ntx - 1, .ty1 = nty - 1 };
    var u_lo: f32 = -1e30;
    var u_hi: f32 = 1e30;
    var v_lo: f32 = -1e30;
    var v_hi: f32 = 1e30;
    if (axisConicRange(ox, oz, rb)) |r| {
        u_lo = r[0];
        u_hi = r[1];
    }
    if (axisConicRange(oy, oz, rb)) |r| {
        v_lo = r[0];
        v_hi = r[1];
    }
    return slopeBoxToTiles(u_lo, u_hi, v_lo, v_hi, cam, ntx, nty);
}

/// One axis's EXACT hit-slope interval of the support ball, closed form
/// (null = unbounded/wrapped — the ±1e30 sentinels stay). TWO regimes,
/// separated exactly by |z| vs r: fully forward = the finite tangent-slope
/// interval (the quadratic's two roots); camera-plane straddler = the
/// ONE-SIDED forward arc. NaN inputs fall into the sentinel arms.
inline fn axisConicRange(c_ax: f32, z: f32, r: f32) ?[2]f32 {
    const sx = c_ax * c_ax + z * z - r * r;
    if (!(sx > 0.0)) return null; // the axis disk contains the origin: wrapped
    const q = @sqrt(sx);
    const denom = z * z - r * r;
    if (denom > 0.0) {
        // fully forward: the exact finite tangent-slope interval
        const inv = 1.0 / denom;
        const lo = (c_ax * z - r * q) * inv;
        const hi = (c_ax * z + r * q) * inv;
        return .{
            lo - @abs(lo) * (MOSAIC_BIN_SLACK - 1.0) - 1e-6,
            hi + @abs(hi) * (MOSAIC_BIN_SLACK - 1.0) + 1e-6,
        };
    }
    // camera-plane straddler: the one-sided forward arc
    const zq = z * q;
    const cr = c_ax * r;
    if (c_ax > 0.0) {
        const lo = (c_ax * q - z * r) / (zq + cr);
        return .{ lo - @abs(lo) * (MOSAIC_BIN_SLACK - 1.0) - 1e-6, 1e30 };
    }
    const hi = (c_ax * q + z * r) / (zq - cr);
    return .{ -1e30, hi + @abs(hi) * (MOSAIC_BIN_SLACK - 1.0) + 1e-6 };
}


/// The shipped bound for THIS manifest, per declared kind: sphere/glow ->
/// the exact conic (S4 — the quadratic-root closed form), capsule -> the
/// per-axis union of the two end balls' exact conic intervals (closed
/// form, camera-relative), box -> the projected-corner hull. ZERO
/// transcendentals anywhere in the module's binning. The visit ORDER is
/// untouched — binning is the exemption's domain, pinned conservative by
/// RG2's ray-truth battery.
pub fn binPrim(
    tab: *const PrimTable,
    i: usize,
    cam: *const Camera,
    cam_pos: [3]f32,
    ntx: u32,
    nty: u32,
) ?TileRange {{
    return binPrimSphereExact(tab, i, cam, cam_pos, ntx, nty);
}}

/// v72: the front-to-back draw-order bucket (0.25 m buckets over
/// [-8 m, +56 m)). floor() of a strict-float value is bit-identical on
/// every platform, and the sort itself is integer — the draw order is
/// deterministic by construction.
pub fn tBucket(t: f32) u8 {
    const b = @floor((t + 8.0) * 4.0);
    if (b <= 0.0) return 0;
    if (b >= 255.0) return 255;
    return @intFromFloat(b);
}

pub const DrawPlan = struct {
    order: []u16,
    ranges: []?TileRange,
};

/// Sort the frame near-first + bound every prim once (into CALLER-OWNED
/// slices; the bridge passes its statics). v78: cam_pos feeds the bounds —
/// the binning runs in the PREP frame (the camera-relative oc), exactly
/// like the oracle's (the §11 finding #2 fix, both modules).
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
    var bcnt = std.mem.zeroes([256]u16);
    var i: u32 = 0;
    while (i < n) : (i += 1) {
        ranges[i] = binPrim(tab, i, cam, cam_pos, ntx, nty);
        bcnt[tBucket(prep[i].t_base)] += 1;
    }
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

pub const Bins = struct {
    counts: []u16, // ntx*nty; doubles as the fill cursor
    offsets: []u32, // ntx*nty + 1
    flat: []u16,

    pub const OutOfMarks = error{OutOfMarks};

    pub fn beginFrame(self: *Bins) void {
        @memset(self.counts, 0);
    }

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

    pub fn build(self: *Bins) OutOfMarks!void {
        self.offsets[0] = 0;
        for (self.counts, 0..) |cnt, t| self.offsets[t + 1] = self.offsets[t] + cnt;
        if (self.offsets[self.counts.len] > self.flat.len) return error.OutOfMarks;
        @memset(self.counts, 0);
    }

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

    pub fn list(self: *const Bins, t: u32) []const u16 {
        return self.flat[self.offsets[t]..self.offsets[t] + self.counts[t]];
    }
};

/// The whole binning pass from a plan: count from the cached ranges,
/// prefix, fill in draw order. bins.counts/offsets/flat are the host's.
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

// ---------------- the 8-lane pixel-batched renderer ----------------

const VL = 8; // lane count (AVX2 ymm / two wasm v128s)
const VF = @Vector(VL, f32);
const VB = @Vector(VL, bool);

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

/// The vectorized stable quadratic — the scalar tree, lane for lane.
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

/// The SPHERE's vectorized solve — the generic solidTraceVec with the
/// archetype's comptime facts applied (L2):
///   * slab = +-inf (self-bounded): the @max/@min clip stays (NaN parity —
///     @max(NaN, -inf) = -inf is a defined Zig semantic the generic relies
///     on, and the 2 ops are noise);
///   * A < 0 never happens (A = k*(dx^2+dy^2+dz^2) >= 0 for k > 0), and a
///     NaN A compares false — which IS the not-taken arm hardcoded here —
///     so the two-nappe interval B and its selects never exist. Bit-exact
///     against the generic tree on every input, proven by RG1's
///     randomized + adversarial battery.
inline fn solidTraceVecSphere(A: VF, h: VF, C: VF) VF {
    const NEG_INF = vsplat(-std.math.inf(f32));
    const POS_INF = vsplat(std.math.inf(f32));
    const NEAR = vsplat(MOSAIC_S_NEAR);
    const FAR = vsplat(MOSAIC_S_FAR);
    const zero = vsplat(0.0);

    const rq = solveQuadVec(A, h, C);
    const az = A == zero;
    const hpos = h > zero;
    const lin = -C / (vsplat(2.0) * h);
    const lin_g = @select(f32, h == zero, zero, lin);

    // interval A (the scalar quadInside's law, the not-A<0 arm verbatim):
    //   A>0 & roots : [t0, t1]      A==0 & h!=0 : h>0 ? [-inf,tr] : [tr,+inf]
    //   A>0 & !roots: empty         A==0 & h==0 : C<0 ? [-inf,+inf] : empty
    const a_lo = @select(f32, az, @select(f32, hpos, NEG_INF, lin_g), rq.t0);
    const a_hi = @select(f32, az, @select(f32, hpos, lin_g, POS_INF), rq.t1);
    const a_ok = @select(bool, az, @select(bool, h == zero, C < zero, h != zero), rq.has);

    // clip to the +-inf slab (exact identities, kept for NaN parity)
    const A_lo = @max(a_lo, NEG_INF);
    const A_hi = @min(a_hi, POS_INF);
    const A_ok = a_ok & (A_lo <= A_hi);

    const A_behind = A_hi <= NEAR;
    const A_entry = (~A_behind) & (A_lo > NEAR) & (A_lo <= FAR);
    const A_exit = (~A_behind) & (~A_entry) & (A_hi <= FAR);
    const t_A = @select(f32, A_lo > NEAR, A_lo, A_hi);

    const hit_A = A_ok & (~A_behind) & (A_entry | A_exit);
    return @select(f32, hit_A, t_A, NEG_INF);
}

// ---------------- the style plane (S6-S10) ----------------
// S7: the BAKED sun — the declared integer direction, normalized in f64 at
// synthesis, rounded ONCE to f32 (the rounding is written into
// render_manifest.json; there is no runtime light load). PUB: the gate and
// hosts cross-pin these against the manifest.
pub const SUN_X: f32 = 0.4082483;
pub const SUN_Y: f32 = 0.8164966;
pub const SUN_Z: f32 = 0.4082483;
// S6: the squared cel threshold. The sign guard is LOAD-BEARING: tau > 0
// makes back-facing normals pass the squared test ((N.L)^2 >= tau^2 has
// solutions N.L <= -tau); `nl > 0.0` kills them. TAU_SQ is the comptime
// f32 product (deterministic everywhere; RG3 measures the band edge
// against the direct `nl >= tau` reference).
pub const TAU: f32 = 0.3515625;
pub const TAU_SQ: f32 = TAU * TAU;
// ---------------- v88 T3: the frequency decimation ----------------
// AO_RATE / SCATTER_RATE: the low-frequency lighting terms' evaluation
// blocks (full = 1x1, half = 2x2, quarter = 4x4 pixel blocks — the
// origin lane computes, the rest share). PUB: the manifest cross-pins.
pub const AO_RATE: u32 = 1;
pub const SCATTER_RATE: u32 = 1;

// S8: the ramp LUT — slope-sized at synthesis (n = 1 + max|slope|*256,
// clamped [64,1024]), entries are EXACT (v/255.0) f32 floats (the glow-arm
// quantization form), domain clamped [0,1], ONE read + one lerp.
const RAMP_N = 1024;
const RAMP_R = [_]f32{
    0.37647063, 0.37647063, 0.37647063, 0.37647063, 0.3803922, 0.3803922, 0.3803922, 0.3803922, 
    0.3803922, 0.3803922, 0.3803922, 0.38431376, 0.38431376, 0.38431376, 0.38431376, 0.38431376, 
    0.38431376, 0.38431376, 0.38823533, 0.38823533, 0.38823533, 0.38823533, 0.38823533, 0.38823533, 
    0.38823533, 0.3921569, 0.3921569, 0.3921569, 0.3921569, 0.3921569, 0.3921569, 0.3921569, 
    0.39607847, 0.39607847, 0.39607847, 0.39607847, 0.39607847, 0.39607847, 0.39607847, 0.40000004, 
    0.40000004, 0.40000004, 0.40000004, 0.40000004, 0.40000004, 0.40000004, 0.4039216, 0.4039216, 
    0.4039216, 0.4039216, 0.4039216, 0.4039216, 0.4039216, 0.40784317, 0.40784317, 0.40784317, 
    0.40784317, 0.40784317, 0.40784317, 0.40784317, 0.41176474, 0.41176474, 0.41176474, 0.41176474, 
    0.41176474, 0.41176474, 0.41176474, 0.4156863, 0.4156863, 0.4156863, 0.4156863, 0.4156863, 
    0.4156863, 0.4156863, 0.41960788, 0.41960788, 0.41960788, 0.41960788, 0.41960788, 0.41960788, 
    0.41960788, 0.42352945, 0.42352945, 0.42352945, 0.42352945, 0.42352945, 0.42352945, 0.42352945, 
    0.42352945, 0.427451, 0.427451, 0.427451, 0.427451, 0.427451, 0.427451, 0.427451, 
    0.43137258, 0.43137258, 0.43137258, 0.43137258, 0.43137258, 0.43137258, 0.43137258, 0.43529415, 
    0.43529415, 0.43529415, 0.43529415, 0.43529415, 0.43529415, 0.43529415, 0.43921572, 0.43921572, 
    0.43921572, 0.43921572, 0.43921572, 0.43921572, 0.43921572, 0.4431373, 0.4431373, 0.4431373, 
    0.4431373, 0.4431373, 0.4431373, 0.4431373, 0.44705886, 0.44705886, 0.44705886, 0.44705886, 
    0.44705886, 0.44705886, 0.44705886, 0.45098042, 0.45098042, 0.45098042, 0.45098042, 0.45098042, 
    0.45098042, 0.45098042, 0.454902, 0.454902, 0.454902, 0.454902, 0.454902, 0.454902, 
    0.454902, 0.45882356, 0.45882356, 0.45882356, 0.45882356, 0.45882356, 0.45882356, 0.45882356, 
    0.46274513, 0.46274513, 0.46274513, 0.46274513, 0.46274513, 0.46274513, 0.46274513, 0.4666667, 
    0.4666667, 0.4666667, 0.4666667, 0.4666667, 0.4666667, 0.4666667, 0.47058827, 0.47058827, 
    0.47058827, 0.47058827, 0.47058827, 0.47058827, 0.47058827, 0.47450984, 0.47450984, 0.47450984, 
    0.47450984, 0.47450984, 0.47450984, 0.47450984, 0.4784314, 0.4784314, 0.4784314, 0.4784314, 
    0.4784314, 0.4784314, 0.4784314, 0.48235297, 0.48235297, 0.48235297, 0.48235297, 0.48235297, 
    0.48235297, 0.48235297, 0.48627454, 0.48627454, 0.48627454, 0.48627454, 0.48627454, 0.48627454, 
    0.48627454, 0.4901961, 0.4901961, 0.4901961, 0.4901961, 0.4901961, 0.4901961, 0.4901961, 
    0.49411768, 0.49411768, 0.49411768, 0.49411768, 0.49411768, 0.49411768, 0.49411768, 0.49803925, 
    0.49803925, 0.49803925, 0.49803925, 0.49803925, 0.49803925, 0.49803925, 0.5019608, 0.5019608, 
    0.5019608, 0.5019608, 0.5019608, 0.5019608, 0.5019608, 0.5058824, 0.5058824, 0.5058824, 
    0.5058824, 0.5058824, 0.5058824, 0.5058824, 0.50980395, 0.50980395, 0.50980395, 0.50980395, 
    0.50980395, 0.50980395, 0.50980395, 0.5137255, 0.5137255, 0.5137255, 0.5137255, 0.5137255, 
    0.5137255, 0.5137255, 0.5137255, 0.5176471, 0.5176471, 0.5176471, 0.5176471, 0.5176471, 
    0.5176471, 0.5176471, 0.52156866, 0.52156866, 0.52156866, 0.52156866, 0.52156866, 0.52156866, 
    0.52156866, 0.5254902, 0.5254902, 0.5254902, 0.5254902, 0.5254902, 0.5254902, 0.5254902, 
    0.5294118, 0.5294118, 0.5294118, 0.5294118, 0.5294118, 0.5294118, 0.5294118, 0.53333336, 
    0.53333336, 0.53333336, 0.53333336, 0.53333336, 0.53333336, 0.53333336, 0.5372549, 0.5372549, 
    0.5372549, 0.5372549, 0.5372549, 0.5372549, 0.5372549, 0.5411765, 0.5411765, 0.5411765, 
    0.5411765, 0.5411765, 0.5411765, 0.5411765, 0.54509807, 0.54509807, 0.54509807, 0.54509807, 
    0.54509807, 0.54509807, 0.54509807, 0.54901963, 0.54901963, 0.54901963, 0.54901963, 0.54901963, 
    0.54901963, 0.54901963, 0.5529412, 0.5529412, 0.5529412, 0.5529412, 0.5529412, 0.5529412, 
    0.5529412, 0.5568628, 0.5568628, 0.5568628, 0.5568628, 0.5568628, 0.5568628, 0.5568628, 
    0.56078434, 0.56078434, 0.56078434, 0.56078434, 0.56078434, 0.56078434, 0.56078434, 0.5647059, 
    0.5647059, 0.5647059, 0.5647059, 0.5647059, 0.5647059, 0.5647059, 0.5686275, 0.5686275, 
    0.5686275, 0.5686275, 0.5686275, 0.5686275, 0.5686275, 0.57254905, 0.57254905, 0.57254905, 
    0.57254905, 0.57254905, 0.57254905, 0.57254905, 0.5764706, 0.5764706, 0.5764706, 0.5764706, 
    0.5764706, 0.5764706, 0.5764706, 0.5803922, 0.5803922, 0.5803922, 0.5803922, 0.5803922, 
    0.5803922, 0.5803922, 0.58431375, 0.58431375, 0.58431375, 0.58431375, 0.58431375, 0.58431375, 
    0.58431375, 0.5882353, 0.5882353, 0.5882353, 0.5882353, 0.5882353, 0.5882353, 0.5882353, 
    0.5921569, 0.5921569, 0.5921569, 0.5921569, 0.5921569, 0.5921569, 0.5921569, 0.59607846, 
    0.59607846, 0.59607846, 0.59607846, 0.59607846, 0.59607846, 0.59607846, 0.6, 0.6, 
    0.6, 0.6, 0.6, 0.6, 0.6, 0.6039216, 0.6039216, 0.6039216, 
    0.6039216, 0.6039216, 0.6039216, 0.6039216, 0.6039216, 0.60784316, 0.60784316, 0.60784316, 
    0.60784316, 0.60784316, 0.60784316, 0.60784316, 0.6117647, 0.6117647, 0.6117647, 0.6117647, 
    0.6117647, 0.6117647, 0.6117647, 0.6156863, 0.6156863, 0.6156863, 0.6156863, 0.6156863, 
    0.6156863, 0.6156863, 0.61960787, 0.61960787, 0.61960787, 0.61960787, 0.61960787, 0.61960787, 
    0.61960787, 0.62352943, 0.62352943, 0.62352943, 0.62352943, 0.62352943, 0.62352943, 0.62352943, 
    0.627451, 0.627451, 0.627451, 0.627451, 0.627451, 0.627451, 0.627451, 0.6313726, 
    0.6313726, 0.6313726, 0.6313726, 0.6313726, 0.6313726, 0.6313726, 0.63529414, 0.63529414, 
    0.63529414, 0.63529414, 0.63529414, 0.63529414, 0.63529414, 0.6392157, 0.6392157, 0.6392157, 
    0.6392157, 0.6392157, 0.6392157, 0.6392157, 0.6431373, 0.6431373, 0.6431373, 0.6431373, 
    0.6431373, 0.6431373, 0.6431373, 0.64705884, 0.64705884, 0.64705884, 0.64705884, 0.64705884, 
    0.64705884, 0.64705884, 0.6509804, 0.6509804, 0.6509804, 0.6509804, 0.6509804, 0.6509804, 
    0.6509804, 0.654902, 0.654902, 0.654902, 0.654902, 0.654902, 0.654902, 0.654902, 
    0.65882355, 0.65882355, 0.65882355, 0.65882355, 0.65882355, 0.65882355, 0.65882355, 0.6627451, 
    0.6627451, 0.6627451, 0.6627451, 0.6627451, 0.6627451, 0.6627451, 0.6666667, 0.6666667, 
    0.6666667, 0.6666667, 0.6666667, 0.6666667, 0.6666667, 0.67058825, 0.67058825, 0.67058825, 
    0.67058825, 0.67058825, 0.67058825, 0.67058825, 0.6745098, 0.6745098, 0.6745098, 0.6745098, 
    0.6745098, 0.6745098, 0.6745098, 0.6784314, 0.6784314, 0.6784314, 0.6784314, 0.6784314, 
    0.6784314, 0.6784314, 0.68235296, 0.68235296, 0.68235296, 0.68235296, 0.68235296, 0.68235296, 
    0.68235296, 0.6862745, 0.6862745, 0.6862745, 0.6862745, 0.6862745, 0.6862745, 0.6862745, 
    0.6901961, 0.6901961, 0.6901961, 0.6901961, 0.6901961, 0.6901961, 0.6901961, 0.69411767, 
    0.69411767, 0.69411767, 0.69411767, 0.69411767, 0.69411767, 0.69803923, 0.69803923, 0.69803923, 
    0.69803923, 0.69803923, 0.7019608, 0.7019608, 0.7019608, 0.7019608, 0.7019608, 0.7019608, 
    0.7058824, 0.7058824, 0.7058824, 0.7058824, 0.7058824, 0.7058824, 0.70980394, 0.70980394, 
    0.70980394, 0.70980394, 0.70980394, 0.70980394, 0.7137255, 0.7137255, 0.7137255, 0.7137255, 
    0.7137255, 0.7137255, 0.7176471, 0.7176471, 0.7176471, 0.7176471, 0.7176471, 0.7176471, 
    0.72156864, 0.72156864, 0.72156864, 0.72156864, 0.72156864, 0.7254902, 0.7254902, 0.7254902, 
    0.7254902, 0.7254902, 0.7254902, 0.7294118, 0.7294118, 0.7294118, 0.7294118, 0.7294118, 
    0.7294118, 0.73333335, 0.73333335, 0.73333335, 0.73333335, 0.73333335, 0.73333335, 0.7372549, 
    0.7372549, 0.7372549, 0.7372549, 0.7372549, 0.7372549, 0.7411765, 0.7411765, 0.7411765, 
    0.7411765, 0.7411765, 0.74509805, 0.74509805, 0.74509805, 0.74509805, 0.74509805, 0.74509805, 
    0.7490196, 0.7490196, 0.7490196, 0.7490196, 0.7490196, 0.7490196, 0.75294125, 0.75294125, 
    0.75294125, 0.75294125, 0.75294125, 0.75294125, 0.7568628, 0.7568628, 0.7568628, 0.7568628, 
    0.7568628, 0.7568628, 0.7607844, 0.7607844, 0.7607844, 0.7607844, 0.7607844, 0.7607844, 
    0.76470596, 0.76470596, 0.76470596, 0.76470596, 0.76470596, 0.7686275, 0.7686275, 0.7686275, 
    0.7686275, 0.7686275, 0.7686275, 0.7725491, 0.7725491, 0.7725491, 0.7725491, 0.7725491, 
    0.7725491, 0.77647066, 0.77647066, 0.77647066, 0.77647066, 0.77647066, 0.77647066, 0.7803922, 
    0.7803922, 0.7803922, 0.7803922, 0.7803922, 0.7803922, 0.7843138, 0.7843138, 0.7843138, 
    0.7843138, 0.7843138, 0.78823537, 0.78823537, 0.78823537, 0.78823537, 0.78823537, 0.78823537, 
    0.79215693, 0.79215693, 0.79215693, 0.79215693, 0.79215693, 0.79215693, 0.7960785, 0.7960785, 
    0.7960785, 0.7960785, 0.7960785, 0.7960785, 0.8000001, 0.8000001, 0.8000001, 0.8000001, 
    0.8000001, 0.8000001, 0.80392164, 0.80392164, 0.80392164, 0.80392164, 0.80392164, 0.80392164, 
    0.8078432, 0.8078432, 0.8078432, 0.8078432, 0.8078432, 0.8117648, 0.8117648, 0.8117648, 
    0.8117648, 0.8117648, 0.8117648, 0.81568635, 0.81568635, 0.81568635, 0.81568635, 0.81568635, 
    0.81568635, 0.8196079, 0.8196079, 0.8196079, 0.8196079, 0.8196079, 0.8196079, 0.8235295, 
    0.8235295, 0.8235295, 0.8235295, 0.8235295, 0.8235295, 0.82745105, 0.82745105, 0.82745105, 
    0.82745105, 0.82745105, 0.8313726, 0.8313726, 0.8313726, 0.8313726, 0.8313726, 0.8313726, 
    0.8352942, 0.8352942, 0.8352942, 0.8352942, 0.8352942, 0.8352942, 0.83921576, 0.83921576, 
    0.83921576, 0.83921576, 0.83921576, 0.83921576, 0.8431373, 0.8431373, 0.8431373, 0.8431373, 
    0.8431373, 0.8431373, 0.8470589, 0.8470589, 0.8470589, 0.8470589, 0.8470589, 0.8470589, 
    0.85098046, 0.85098046, 0.85098046, 0.85098046, 0.85098046, 0.854902, 0.854902, 0.854902, 
    0.854902, 0.854902, 0.854902, 0.8588236, 0.8588236, 0.8588236, 0.8588236, 0.8588236, 
    0.8588236, 0.86274517, 0.86274517, 0.86274517, 0.86274517, 0.86274517, 0.86274517, 0.86666673, 
    0.86666673, 0.86666673, 0.86666673, 0.86666673, 0.86666673, 0.8705883, 0.8705883, 0.8705883, 
    0.8705883, 0.8705883, 0.8745099, 0.8745099, 0.8745099, 0.8745099, 0.8745099, 0.8745099, 
    0.87843144, 0.87843144, 0.87843144, 0.87843144, 0.87843144, 0.87843144, 0.882353, 0.882353, 
    0.882353, 0.882353, 0.882353, 0.882353, 0.8862746, 0.8862746, 0.8862746, 0.8862746, 
    0.8862746, 0.8862746, 0.89019614, 0.89019614, 0.89019614, 0.89019614, 0.89019614, 0.89019614, 
    0.8941177, 0.8941177, 0.8941177, 0.8941177, 0.8941177, 0.8980393, 0.8980393, 0.8980393, 
    0.8980393, 0.8980393, 0.8980393, 0.90196085, 0.90196085, 0.90196085, 0.90196085, 0.90196085, 
    0.90196085, 0.9058824, 0.9058824, 0.9058824, 0.9058824, 0.9058824, 0.9058824, 0.909804, 
    0.909804, 0.909804, 0.909804, 0.909804, 0.909804, 0.91372555, 0.91372555, 0.91372555, 
    0.91372555, 0.91372555, 0.9176471, 0.9176471, 0.9176471, 0.9176471, 0.9176471, 0.9176471, 
    0.9215687, 0.9215687, 0.9215687, 0.9215687, 0.9215687, 0.9215687, 0.92549026, 0.92549026, 
    0.92549026, 0.92549026, 0.92549026, 0.92549026, 0.9294118, 0.9294118, 0.9294118, 0.9294118, 
    0.9294118, 0.9294118, 0.9333334, 0.9333334, 0.9333334, 0.9333334, 0.9333334, 0.9333334, 
    0.93725497, 0.93725497, 0.93725497, 0.93725497, 0.93725497, 0.94117653, 0.94117653, 0.94117653, 
    0.94117653, 0.94117653, 0.94117653, 0.9450981, 0.9450981, 0.9450981, 0.9450981, 0.9450981, 
    0.9450981, 0.9490197, 0.9490197, 0.9490197, 0.9490197, 0.9490197, 0.9490197, 0.95294124, 
    0.95294124, 0.95294124, 0.95294124, 0.95294124, 0.95294124, 0.9568628, 0.9568628, 0.9568628, 
    0.9568628, 0.9568628, 0.9607844, 0.9607844, 0.9607844, 0.9607844, 0.9607844, 0.9607844, 
    0.96470594, 0.96470594, 0.96470594, 0.96470594, 0.96470594, 0.96470594, 0.9686275, 0.9686275, 
    0.9686275, 0.9686275, 0.9686275, 0.9686275, 0.9725491, 0.9725491, 0.9725491, 0.9725491, 
    0.9725491, 0.9725491, 0.97647065, 0.97647065, 0.97647065, 0.97647065, 0.97647065, 0.97647065, 
    0.9803922, 0.9803922, 0.9803922, 0.9803922, 0.9803922, 0.9843138, 0.9843138, 0.9843138, 
    0.9843138, 0.9843138, 0.9843138, 0.98823535, 0.98823535, 0.98823535, 0.98823535, 0.98823535, 
    0.98823535, 0.9921569, 0.9921569, 0.9921569, 0.9921569, 0.9921569, 0.9921569, 0.9960785, 
    0.9960785, 0.9960785, 0.9960785, 0.9960785, 0.9960785, 1, 1, 1, 
};
const RAMP_G = [_]f32{
    0.37647063, 0.37647063, 0.37647063, 0.37647063, 0.3803922, 0.3803922, 0.3803922, 0.3803922, 
    0.3803922, 0.3803922, 0.3803922, 0.38431376, 0.38431376, 0.38431376, 0.38431376, 0.38431376, 
    0.38431376, 0.38431376, 0.38823533, 0.38823533, 0.38823533, 0.38823533, 0.38823533, 0.38823533, 
    0.38823533, 0.3921569, 0.3921569, 0.3921569, 0.3921569, 0.3921569, 0.3921569, 0.3921569, 
    0.39607847, 0.39607847, 0.39607847, 0.39607847, 0.39607847, 0.39607847, 0.39607847, 0.40000004, 
    0.40000004, 0.40000004, 0.40000004, 0.40000004, 0.40000004, 0.40000004, 0.4039216, 0.4039216, 
    0.4039216, 0.4039216, 0.4039216, 0.4039216, 0.4039216, 0.40784317, 0.40784317, 0.40784317, 
    0.40784317, 0.40784317, 0.40784317, 0.40784317, 0.41176474, 0.41176474, 0.41176474, 0.41176474, 
    0.41176474, 0.41176474, 0.41176474, 0.4156863, 0.4156863, 0.4156863, 0.4156863, 0.4156863, 
    0.4156863, 0.4156863, 0.41960788, 0.41960788, 0.41960788, 0.41960788, 0.41960788, 0.41960788, 
    0.41960788, 0.42352945, 0.42352945, 0.42352945, 0.42352945, 0.42352945, 0.42352945, 0.42352945, 
    0.42352945, 0.427451, 0.427451, 0.427451, 0.427451, 0.427451, 0.427451, 0.427451, 
    0.43137258, 0.43137258, 0.43137258, 0.43137258, 0.43137258, 0.43137258, 0.43137258, 0.43529415, 
    0.43529415, 0.43529415, 0.43529415, 0.43529415, 0.43529415, 0.43529415, 0.43921572, 0.43921572, 
    0.43921572, 0.43921572, 0.43921572, 0.43921572, 0.43921572, 0.4431373, 0.4431373, 0.4431373, 
    0.4431373, 0.4431373, 0.4431373, 0.4431373, 0.44705886, 0.44705886, 0.44705886, 0.44705886, 
    0.44705886, 0.44705886, 0.44705886, 0.45098042, 0.45098042, 0.45098042, 0.45098042, 0.45098042, 
    0.45098042, 0.45098042, 0.454902, 0.454902, 0.454902, 0.454902, 0.454902, 0.454902, 
    0.454902, 0.45882356, 0.45882356, 0.45882356, 0.45882356, 0.45882356, 0.45882356, 0.45882356, 
    0.46274513, 0.46274513, 0.46274513, 0.46274513, 0.46274513, 0.46274513, 0.46274513, 0.4666667, 
    0.4666667, 0.4666667, 0.4666667, 0.4666667, 0.4666667, 0.4666667, 0.47058827, 0.47058827, 
    0.47058827, 0.47058827, 0.47058827, 0.47058827, 0.47058827, 0.47450984, 0.47450984, 0.47450984, 
    0.47450984, 0.47450984, 0.47450984, 0.47450984, 0.4784314, 0.4784314, 0.4784314, 0.4784314, 
    0.4784314, 0.4784314, 0.4784314, 0.48235297, 0.48235297, 0.48235297, 0.48235297, 0.48235297, 
    0.48235297, 0.48235297, 0.48627454, 0.48627454, 0.48627454, 0.48627454, 0.48627454, 0.48627454, 
    0.48627454, 0.4901961, 0.4901961, 0.4901961, 0.4901961, 0.4901961, 0.4901961, 0.4901961, 
    0.49411768, 0.49411768, 0.49411768, 0.49411768, 0.49411768, 0.49411768, 0.49411768, 0.49803925, 
    0.49803925, 0.49803925, 0.49803925, 0.49803925, 0.49803925, 0.49803925, 0.5019608, 0.5019608, 
    0.5019608, 0.5019608, 0.5019608, 0.5019608, 0.5019608, 0.5058824, 0.5058824, 0.5058824, 
    0.5058824, 0.5058824, 0.5058824, 0.5058824, 0.50980395, 0.50980395, 0.50980395, 0.50980395, 
    0.50980395, 0.50980395, 0.50980395, 0.5137255, 0.5137255, 0.5137255, 0.5137255, 0.5137255, 
    0.5137255, 0.5137255, 0.5137255, 0.5176471, 0.5176471, 0.5176471, 0.5176471, 0.5176471, 
    0.5176471, 0.5176471, 0.52156866, 0.52156866, 0.52156866, 0.52156866, 0.52156866, 0.52156866, 
    0.52156866, 0.5254902, 0.5254902, 0.5254902, 0.5254902, 0.5254902, 0.5254902, 0.5254902, 
    0.5294118, 0.5294118, 0.5294118, 0.5294118, 0.5294118, 0.5294118, 0.5294118, 0.53333336, 
    0.53333336, 0.53333336, 0.53333336, 0.53333336, 0.53333336, 0.53333336, 0.5372549, 0.5372549, 
    0.5372549, 0.5372549, 0.5372549, 0.5372549, 0.5372549, 0.5411765, 0.5411765, 0.5411765, 
    0.5411765, 0.5411765, 0.5411765, 0.5411765, 0.54509807, 0.54509807, 0.54509807, 0.54509807, 
    0.54509807, 0.54509807, 0.54509807, 0.54901963, 0.54901963, 0.54901963, 0.54901963, 0.54901963, 
    0.54901963, 0.54901963, 0.5529412, 0.5529412, 0.5529412, 0.5529412, 0.5529412, 0.5529412, 
    0.5529412, 0.5568628, 0.5568628, 0.5568628, 0.5568628, 0.5568628, 0.5568628, 0.5568628, 
    0.56078434, 0.56078434, 0.56078434, 0.56078434, 0.56078434, 0.56078434, 0.56078434, 0.5647059, 
    0.5647059, 0.5647059, 0.5647059, 0.5647059, 0.5647059, 0.5647059, 0.5686275, 0.5686275, 
    0.5686275, 0.5686275, 0.5686275, 0.5686275, 0.5686275, 0.57254905, 0.57254905, 0.57254905, 
    0.57254905, 0.57254905, 0.57254905, 0.57254905, 0.5764706, 0.5764706, 0.5764706, 0.5764706, 
    0.5764706, 0.5764706, 0.5764706, 0.5803922, 0.5803922, 0.5803922, 0.5803922, 0.5803922, 
    0.5803922, 0.5803922, 0.58431375, 0.58431375, 0.58431375, 0.58431375, 0.58431375, 0.58431375, 
    0.58431375, 0.5882353, 0.5882353, 0.5882353, 0.5882353, 0.5882353, 0.5882353, 0.5882353, 
    0.5921569, 0.5921569, 0.5921569, 0.5921569, 0.5921569, 0.5921569, 0.5921569, 0.59607846, 
    0.59607846, 0.59607846, 0.59607846, 0.59607846, 0.59607846, 0.59607846, 0.6, 0.6, 
    0.6, 0.6, 0.6, 0.6, 0.6, 0.6039216, 0.6039216, 0.6039216, 
    0.6039216, 0.6039216, 0.6039216, 0.6039216, 0.6039216, 0.60784316, 0.60784316, 0.60784316, 
    0.60784316, 0.60784316, 0.60784316, 0.60784316, 0.6117647, 0.6117647, 0.6117647, 0.6117647, 
    0.6117647, 0.6117647, 0.6117647, 0.6156863, 0.6156863, 0.6156863, 0.6156863, 0.6156863, 
    0.6156863, 0.6156863, 0.61960787, 0.61960787, 0.61960787, 0.61960787, 0.61960787, 0.61960787, 
    0.61960787, 0.62352943, 0.62352943, 0.62352943, 0.62352943, 0.62352943, 0.62352943, 0.62352943, 
    0.627451, 0.627451, 0.627451, 0.627451, 0.627451, 0.627451, 0.627451, 0.6313726, 
    0.6313726, 0.6313726, 0.6313726, 0.6313726, 0.6313726, 0.6313726, 0.63529414, 0.63529414, 
    0.63529414, 0.63529414, 0.63529414, 0.63529414, 0.63529414, 0.6392157, 0.6392157, 0.6392157, 
    0.6392157, 0.6392157, 0.6392157, 0.6392157, 0.6431373, 0.6431373, 0.6431373, 0.6431373, 
    0.6431373, 0.6431373, 0.6431373, 0.64705884, 0.64705884, 0.64705884, 0.64705884, 0.64705884, 
    0.64705884, 0.64705884, 0.6509804, 0.6509804, 0.6509804, 0.6509804, 0.6509804, 0.6509804, 
    0.6509804, 0.654902, 0.654902, 0.654902, 0.654902, 0.654902, 0.654902, 0.654902, 
    0.65882355, 0.65882355, 0.65882355, 0.65882355, 0.65882355, 0.65882355, 0.65882355, 0.6627451, 
    0.6627451, 0.6627451, 0.6627451, 0.6627451, 0.6627451, 0.6627451, 0.6666667, 0.6666667, 
    0.6666667, 0.6666667, 0.6666667, 0.6666667, 0.6666667, 0.67058825, 0.67058825, 0.67058825, 
    0.67058825, 0.67058825, 0.67058825, 0.67058825, 0.6745098, 0.6745098, 0.6745098, 0.6745098, 
    0.6745098, 0.6745098, 0.6745098, 0.6784314, 0.6784314, 0.6784314, 0.6784314, 0.6784314, 
    0.6784314, 0.6784314, 0.68235296, 0.68235296, 0.68235296, 0.68235296, 0.68235296, 0.68235296, 
    0.68235296, 0.6862745, 0.6862745, 0.6862745, 0.6862745, 0.6862745, 0.6862745, 0.6862745, 
    0.6901961, 0.6901961, 0.6901961, 0.6901961, 0.6901961, 0.6901961, 0.6901961, 0.69411767, 
    0.69411767, 0.69411767, 0.69411767, 0.69411767, 0.69411767, 0.69803923, 0.69803923, 0.69803923, 
    0.69803923, 0.69803923, 0.7019608, 0.7019608, 0.7019608, 0.7019608, 0.7019608, 0.7019608, 
    0.7058824, 0.7058824, 0.7058824, 0.7058824, 0.7058824, 0.7058824, 0.70980394, 0.70980394, 
    0.70980394, 0.70980394, 0.70980394, 0.70980394, 0.7137255, 0.7137255, 0.7137255, 0.7137255, 
    0.7137255, 0.7137255, 0.7176471, 0.7176471, 0.7176471, 0.7176471, 0.7176471, 0.7176471, 
    0.72156864, 0.72156864, 0.72156864, 0.72156864, 0.72156864, 0.7254902, 0.7254902, 0.7254902, 
    0.7254902, 0.7254902, 0.7254902, 0.7294118, 0.7294118, 0.7294118, 0.7294118, 0.7294118, 
    0.7294118, 0.73333335, 0.73333335, 0.73333335, 0.73333335, 0.73333335, 0.73333335, 0.7372549, 
    0.7372549, 0.7372549, 0.7372549, 0.7372549, 0.7372549, 0.7411765, 0.7411765, 0.7411765, 
    0.7411765, 0.7411765, 0.74509805, 0.74509805, 0.74509805, 0.74509805, 0.74509805, 0.74509805, 
    0.7490196, 0.7490196, 0.7490196, 0.7490196, 0.7490196, 0.7490196, 0.75294125, 0.75294125, 
    0.75294125, 0.75294125, 0.75294125, 0.75294125, 0.7568628, 0.7568628, 0.7568628, 0.7568628, 
    0.7568628, 0.7568628, 0.7607844, 0.7607844, 0.7607844, 0.7607844, 0.7607844, 0.7607844, 
    0.76470596, 0.76470596, 0.76470596, 0.76470596, 0.76470596, 0.7686275, 0.7686275, 0.7686275, 
    0.7686275, 0.7686275, 0.7686275, 0.7725491, 0.7725491, 0.7725491, 0.7725491, 0.7725491, 
    0.7725491, 0.77647066, 0.77647066, 0.77647066, 0.77647066, 0.77647066, 0.77647066, 0.7803922, 
    0.7803922, 0.7803922, 0.7803922, 0.7803922, 0.7803922, 0.7843138, 0.7843138, 0.7843138, 
    0.7843138, 0.7843138, 0.78823537, 0.78823537, 0.78823537, 0.78823537, 0.78823537, 0.78823537, 
    0.79215693, 0.79215693, 0.79215693, 0.79215693, 0.79215693, 0.79215693, 0.7960785, 0.7960785, 
    0.7960785, 0.7960785, 0.7960785, 0.7960785, 0.8000001, 0.8000001, 0.8000001, 0.8000001, 
    0.8000001, 0.8000001, 0.80392164, 0.80392164, 0.80392164, 0.80392164, 0.80392164, 0.80392164, 
    0.8078432, 0.8078432, 0.8078432, 0.8078432, 0.8078432, 0.8117648, 0.8117648, 0.8117648, 
    0.8117648, 0.8117648, 0.8117648, 0.81568635, 0.81568635, 0.81568635, 0.81568635, 0.81568635, 
    0.81568635, 0.8196079, 0.8196079, 0.8196079, 0.8196079, 0.8196079, 0.8196079, 0.8235295, 
    0.8235295, 0.8235295, 0.8235295, 0.8235295, 0.8235295, 0.82745105, 0.82745105, 0.82745105, 
    0.82745105, 0.82745105, 0.8313726, 0.8313726, 0.8313726, 0.8313726, 0.8313726, 0.8313726, 
    0.8352942, 0.8352942, 0.8352942, 0.8352942, 0.8352942, 0.8352942, 0.83921576, 0.83921576, 
    0.83921576, 0.83921576, 0.83921576, 0.83921576, 0.8431373, 0.8431373, 0.8431373, 0.8431373, 
    0.8431373, 0.8431373, 0.8470589, 0.8470589, 0.8470589, 0.8470589, 0.8470589, 0.8470589, 
    0.85098046, 0.85098046, 0.85098046, 0.85098046, 0.85098046, 0.854902, 0.854902, 0.854902, 
    0.854902, 0.854902, 0.854902, 0.8588236, 0.8588236, 0.8588236, 0.8588236, 0.8588236, 
    0.8588236, 0.86274517, 0.86274517, 0.86274517, 0.86274517, 0.86274517, 0.86274517, 0.86666673, 
    0.86666673, 0.86666673, 0.86666673, 0.86666673, 0.86666673, 0.8705883, 0.8705883, 0.8705883, 
    0.8705883, 0.8705883, 0.8745099, 0.8745099, 0.8745099, 0.8745099, 0.8745099, 0.8745099, 
    0.87843144, 0.87843144, 0.87843144, 0.87843144, 0.87843144, 0.87843144, 0.882353, 0.882353, 
    0.882353, 0.882353, 0.882353, 0.882353, 0.8862746, 0.8862746, 0.8862746, 0.8862746, 
    0.8862746, 0.8862746, 0.89019614, 0.89019614, 0.89019614, 0.89019614, 0.89019614, 0.89019614, 
    0.8941177, 0.8941177, 0.8941177, 0.8941177, 0.8941177, 0.8980393, 0.8980393, 0.8980393, 
    0.8980393, 0.8980393, 0.8980393, 0.90196085, 0.90196085, 0.90196085, 0.90196085, 0.90196085, 
    0.90196085, 0.9058824, 0.9058824, 0.9058824, 0.9058824, 0.9058824, 0.9058824, 0.909804, 
    0.909804, 0.909804, 0.909804, 0.909804, 0.909804, 0.91372555, 0.91372555, 0.91372555, 
    0.91372555, 0.91372555, 0.9176471, 0.9176471, 0.9176471, 0.9176471, 0.9176471, 0.9176471, 
    0.9215687, 0.9215687, 0.9215687, 0.9215687, 0.9215687, 0.9215687, 0.92549026, 0.92549026, 
    0.92549026, 0.92549026, 0.92549026, 0.92549026, 0.9294118, 0.9294118, 0.9294118, 0.9294118, 
    0.9294118, 0.9294118, 0.9333334, 0.9333334, 0.9333334, 0.9333334, 0.9333334, 0.9333334, 
    0.93725497, 0.93725497, 0.93725497, 0.93725497, 0.93725497, 0.94117653, 0.94117653, 0.94117653, 
    0.94117653, 0.94117653, 0.94117653, 0.9450981, 0.9450981, 0.9450981, 0.9450981, 0.9450981, 
    0.9450981, 0.9490197, 0.9490197, 0.9490197, 0.9490197, 0.9490197, 0.9490197, 0.95294124, 
    0.95294124, 0.95294124, 0.95294124, 0.95294124, 0.95294124, 0.9568628, 0.9568628, 0.9568628, 
    0.9568628, 0.9568628, 0.9607844, 0.9607844, 0.9607844, 0.9607844, 0.9607844, 0.9607844, 
    0.96470594, 0.96470594, 0.96470594, 0.96470594, 0.96470594, 0.96470594, 0.9686275, 0.9686275, 
    0.9686275, 0.9686275, 0.9686275, 0.9686275, 0.9725491, 0.9725491, 0.9725491, 0.9725491, 
    0.9725491, 0.9725491, 0.97647065, 0.97647065, 0.97647065, 0.97647065, 0.97647065, 0.97647065, 
    0.9803922, 0.9803922, 0.9803922, 0.9803922, 0.9803922, 0.9843138, 0.9843138, 0.9843138, 
    0.9843138, 0.9843138, 0.9843138, 0.98823535, 0.98823535, 0.98823535, 0.98823535, 0.98823535, 
    0.98823535, 0.9921569, 0.9921569, 0.9921569, 0.9921569, 0.9921569, 0.9921569, 0.9960785, 
    0.9960785, 0.9960785, 0.9960785, 0.9960785, 0.9960785, 1, 1, 1, 
};
const RAMP_B = [_]f32{
    0.37647063, 0.37647063, 0.37647063, 0.3803922, 0.3803922, 0.3803922, 0.3803922, 0.3803922, 
    0.38431376, 0.38431376, 0.38431376, 0.38431376, 0.38431376, 0.38823533, 0.38823533, 0.38823533, 
    0.38823533, 0.38823533, 0.3921569, 0.3921569, 0.3921569, 0.3921569, 0.3921569, 0.39607847, 
    0.39607847, 0.39607847, 0.39607847, 0.39607847, 0.40000004, 0.40000004, 0.40000004, 0.40000004, 
    0.40000004, 0.4039216, 0.4039216, 0.4039216, 0.4039216, 0.4039216, 0.40784317, 0.40784317, 
    0.40784317, 0.40784317, 0.40784317, 0.41176474, 0.41176474, 0.41176474, 0.41176474, 0.41176474, 
    0.4156863, 0.4156863, 0.4156863, 0.4156863, 0.4156863, 0.41960788, 0.41960788, 0.41960788, 
    0.41960788, 0.41960788, 0.42352945, 0.42352945, 0.42352945, 0.42352945, 0.42352945, 0.427451, 
    0.427451, 0.427451, 0.427451, 0.427451, 0.43137258, 0.43137258, 0.43137258, 0.43137258, 
    0.43137258, 0.43529415, 0.43529415, 0.43529415, 0.43529415, 0.43529415, 0.43921572, 0.43921572, 
    0.43921572, 0.43921572, 0.43921572, 0.43921572, 0.4431373, 0.4431373, 0.4431373, 0.4431373, 
    0.4431373, 0.44705886, 0.44705886, 0.44705886, 0.44705886, 0.44705886, 0.45098042, 0.45098042, 
    0.45098042, 0.45098042, 0.45098042, 0.454902, 0.454902, 0.454902, 0.454902, 0.454902, 
    0.45882356, 0.45882356, 0.45882356, 0.45882356, 0.45882356, 0.46274513, 0.46274513, 0.46274513, 
    0.46274513, 0.46274513, 0.4666667, 0.4666667, 0.4666667, 0.4666667, 0.4666667, 0.47058827, 
    0.47058827, 0.47058827, 0.47058827, 0.47058827, 0.47450984, 0.47450984, 0.47450984, 0.47450984, 
    0.47450984, 0.4784314, 0.4784314, 0.4784314, 0.4784314, 0.4784314, 0.48235297, 0.48235297, 
    0.48235297, 0.48235297, 0.48235297, 0.48627454, 0.48627454, 0.48627454, 0.48627454, 0.48627454, 
    0.4901961, 0.4901961, 0.4901961, 0.4901961, 0.4901961, 0.49411768, 0.49411768, 0.49411768, 
    0.49411768, 0.49411768, 0.49803925, 0.49803925, 0.49803925, 0.49803925, 0.49803925, 0.5019608, 
    0.5019608, 0.5019608, 0.5019608, 0.5019608, 0.5058824, 0.5058824, 0.5058824, 0.5058824, 
    0.5058824, 0.50980395, 0.50980395, 0.50980395, 0.50980395, 0.50980395, 0.5137255, 0.5137255, 
    0.5137255, 0.5137255, 0.5137255, 0.5176471, 0.5176471, 0.5176471, 0.5176471, 0.5176471, 
    0.52156866, 0.52156866, 0.52156866, 0.52156866, 0.52156866, 0.5254902, 0.5254902, 0.5254902, 
    0.5254902, 0.5254902, 0.5294118, 0.5294118, 0.5294118, 0.5294118, 0.5294118, 0.53333336, 
    0.53333336, 0.53333336, 0.53333336, 0.53333336, 0.5372549, 0.5372549, 0.5372549, 0.5372549, 
    0.5372549, 0.5411765, 0.5411765, 0.5411765, 0.5411765, 0.5411765, 0.54509807, 0.54509807, 
    0.54509807, 0.54509807, 0.54509807, 0.54901963, 0.54901963, 0.54901963, 0.54901963, 0.54901963, 
    0.5529412, 0.5529412, 0.5529412, 0.5529412, 0.5529412, 0.5568628, 0.5568628, 0.5568628, 
    0.5568628, 0.5568628, 0.56078434, 0.56078434, 0.56078434, 0.56078434, 0.56078434, 0.5647059, 
    0.5647059, 0.5647059, 0.5647059, 0.5647059, 0.5686275, 0.5686275, 0.5686275, 0.5686275, 
    0.5686275, 0.5686275, 0.57254905, 0.57254905, 0.57254905, 0.57254905, 0.57254905, 0.5764706, 
    0.5764706, 0.5764706, 0.5764706, 0.5764706, 0.5803922, 0.5803922, 0.5803922, 0.5803922, 
    0.5803922, 0.58431375, 0.58431375, 0.58431375, 0.58431375, 0.58431375, 0.5882353, 0.5882353, 
    0.5882353, 0.5882353, 0.5882353, 0.5921569, 0.5921569, 0.5921569, 0.5921569, 0.5921569, 
    0.59607846, 0.59607846, 0.59607846, 0.59607846, 0.59607846, 0.6, 0.6, 0.6, 
    0.6, 0.6, 0.6039216, 0.6039216, 0.6039216, 0.6039216, 0.6039216, 0.60784316, 
    0.60784316, 0.60784316, 0.60784316, 0.60784316, 0.6117647, 0.6117647, 0.6117647, 0.6117647, 
    0.6117647, 0.6156863, 0.6156863, 0.6156863, 0.6156863, 0.6156863, 0.61960787, 0.61960787, 
    0.61960787, 0.61960787, 0.61960787, 0.62352943, 0.62352943, 0.62352943, 0.62352943, 0.62352943, 
    0.627451, 0.627451, 0.627451, 0.627451, 0.627451, 0.6313726, 0.6313726, 0.6313726, 
    0.6313726, 0.6313726, 0.63529414, 0.63529414, 0.63529414, 0.63529414, 0.63529414, 0.6392157, 
    0.6392157, 0.6392157, 0.6392157, 0.6392157, 0.6431373, 0.6431373, 0.6431373, 0.6431373, 
    0.6431373, 0.64705884, 0.64705884, 0.64705884, 0.64705884, 0.64705884, 0.6509804, 0.6509804, 
    0.6509804, 0.6509804, 0.6509804, 0.654902, 0.654902, 0.654902, 0.654902, 0.654902, 
    0.65882355, 0.65882355, 0.65882355, 0.65882355, 0.65882355, 0.6627451, 0.6627451, 0.6627451, 
    0.6627451, 0.6627451, 0.6666667, 0.6666667, 0.6666667, 0.6666667, 0.6666667, 0.67058825, 
    0.67058825, 0.67058825, 0.67058825, 0.67058825, 0.6745098, 0.6745098, 0.6745098, 0.6745098, 
    0.6745098, 0.6784314, 0.6784314, 0.6784314, 0.6784314, 0.6784314, 0.68235296, 0.68235296, 
    0.68235296, 0.68235296, 0.68235296, 0.6862745, 0.6862745, 0.6862745, 0.6862745, 0.6862745, 
    0.6901961, 0.6901961, 0.6901961, 0.6901961, 0.6901961, 0.69411767, 0.69411767, 0.69411767, 
    0.69411767, 0.69411767, 0.69411767, 0.69803923, 0.69803923, 0.69803923, 0.69803923, 0.69803923, 
    0.7019608, 0.7019608, 0.7019608, 0.7019608, 0.7019608, 0.7058824, 0.7058824, 0.7058824, 
    0.7058824, 0.7058824, 0.70980394, 0.70980394, 0.70980394, 0.70980394, 0.70980394, 0.7137255, 
    0.7137255, 0.7137255, 0.7137255, 0.7137255, 0.7176471, 0.7176471, 0.7176471, 0.7176471, 
    0.7176471, 0.72156864, 0.72156864, 0.72156864, 0.72156864, 0.72156864, 0.7254902, 0.7254902, 
    0.7254902, 0.7254902, 0.7254902, 0.7294118, 0.7294118, 0.7294118, 0.7294118, 0.7294118, 
    0.73333335, 0.73333335, 0.73333335, 0.73333335, 0.73333335, 0.7372549, 0.7372549, 0.7372549, 
    0.7372549, 0.7372549, 0.7411765, 0.7411765, 0.7411765, 0.7411765, 0.7411765, 0.74509805, 
    0.74509805, 0.74509805, 0.74509805, 0.74509805, 0.7490196, 0.7490196, 0.7490196, 0.7490196, 
    0.7490196, 0.75294125, 0.75294125, 0.75294125, 0.75294125, 0.75294125, 0.7568628, 0.7568628, 
    0.7568628, 0.7568628, 0.7568628, 0.7607844, 0.7607844, 0.7607844, 0.7607844, 0.7607844, 
    0.76470596, 0.76470596, 0.76470596, 0.76470596, 0.76470596, 0.7686275, 0.7686275, 0.7686275, 
    0.7686275, 0.7686275, 0.7725491, 0.7725491, 0.7725491, 0.7725491, 0.7725491, 0.77647066, 
    0.77647066, 0.77647066, 0.77647066, 0.77647066, 0.7803922, 0.7803922, 0.7803922, 0.7803922, 
    0.7803922, 0.7843138, 0.7843138, 0.7843138, 0.7843138, 0.7843138, 0.78823537, 0.78823537, 
    0.78823537, 0.78823537, 0.78823537, 0.79215693, 0.79215693, 0.79215693, 0.79215693, 0.79215693, 
    0.7960785, 0.7960785, 0.7960785, 0.7960785, 0.7960785, 0.8000001, 0.8000001, 0.8000001, 
    0.8000001, 0.8000001, 0.80392164, 0.80392164, 0.80392164, 0.80392164, 0.80392164, 0.8078432, 
    0.8078432, 0.8078432, 0.8078432, 0.8078432, 0.8117648, 0.8117648, 0.8117648, 0.8117648, 
    0.8117648, 0.81568635, 0.81568635, 0.81568635, 0.81568635, 0.81568635, 0.81568635, 0.81568635, 
    0.81568635, 0.8196079, 0.8196079, 0.8196079, 0.8196079, 0.8196079, 0.8196079, 0.8196079, 
    0.8196079, 0.8196079, 0.8196079, 0.8235295, 0.8235295, 0.8235295, 0.8235295, 0.8235295, 
    0.8235295, 0.8235295, 0.8235295, 0.8235295, 0.82745105, 0.82745105, 0.82745105, 0.82745105, 
    0.82745105, 0.82745105, 0.82745105, 0.82745105, 0.82745105, 0.82745105, 0.8313726, 0.8313726, 
    0.8313726, 0.8313726, 0.8313726, 0.8313726, 0.8313726, 0.8313726, 0.8313726, 0.8313726, 
    0.8352942, 0.8352942, 0.8352942, 0.8352942, 0.8352942, 0.8352942, 0.8352942, 0.8352942, 
    0.8352942, 0.8352942, 0.83921576, 0.83921576, 0.83921576, 0.83921576, 0.83921576, 0.83921576, 
    0.83921576, 0.83921576, 0.83921576, 0.83921576, 0.8431373, 0.8431373, 0.8431373, 0.8431373, 
    0.8431373, 0.8431373, 0.8431373, 0.8431373, 0.8431373, 0.8470589, 0.8470589, 0.8470589, 
    0.8470589, 0.8470589, 0.8470589, 0.8470589, 0.8470589, 0.8470589, 0.8470589, 0.85098046, 
    0.85098046, 0.85098046, 0.85098046, 0.85098046, 0.85098046, 0.85098046, 0.85098046, 0.85098046, 
    0.85098046, 0.854902, 0.854902, 0.854902, 0.854902, 0.854902, 0.854902, 0.854902, 
    0.854902, 0.854902, 0.854902, 0.8588236, 0.8588236, 0.8588236, 0.8588236, 0.8588236, 
    0.8588236, 0.8588236, 0.8588236, 0.8588236, 0.86274517, 0.86274517, 0.86274517, 0.86274517, 
    0.86274517, 0.86274517, 0.86274517, 0.86274517, 0.86274517, 0.86274517, 0.86666673, 0.86666673, 
    0.86666673, 0.86666673, 0.86666673, 0.86666673, 0.86666673, 0.86666673, 0.86666673, 0.86666673, 
    0.8705883, 0.8705883, 0.8705883, 0.8705883, 0.8705883, 0.8705883, 0.8705883, 0.8705883, 
    0.8705883, 0.8705883, 0.8745099, 0.8745099, 0.8745099, 0.8745099, 0.8745099, 0.8745099, 
    0.8745099, 0.8745099, 0.8745099, 0.8745099, 0.87843144, 0.87843144, 0.87843144, 0.87843144, 
    0.87843144, 0.87843144, 0.87843144, 0.87843144, 0.87843144, 0.882353, 0.882353, 0.882353, 
    0.882353, 0.882353, 0.882353, 0.882353, 0.882353, 0.882353, 0.882353, 0.8862746, 
    0.8862746, 0.8862746, 0.8862746, 0.8862746, 0.8862746, 0.8862746, 0.8862746, 0.8862746, 
    0.8862746, 0.89019614, 0.89019614, 0.89019614, 0.89019614, 0.89019614, 0.89019614, 0.89019614, 
    0.89019614, 0.89019614, 0.89019614, 0.8941177, 0.8941177, 0.8941177, 0.8941177, 0.8941177, 
    0.8941177, 0.8941177, 0.8941177, 0.8941177, 0.8980393, 0.8980393, 0.8980393, 0.8980393, 
    0.8980393, 0.8980393, 0.8980393, 0.8980393, 0.8980393, 0.8980393, 0.90196085, 0.90196085, 
    0.90196085, 0.90196085, 0.90196085, 0.90196085, 0.90196085, 0.90196085, 0.90196085, 0.90196085, 
    0.9058824, 0.9058824, 0.9058824, 0.9058824, 0.9058824, 0.9058824, 0.9058824, 0.9058824, 
    0.9058824, 0.9058824, 0.909804, 0.909804, 0.909804, 0.909804, 0.909804, 0.909804, 
    0.909804, 0.909804, 0.909804, 0.909804, 0.91372555, 0.91372555, 0.91372555, 0.91372555, 
    0.91372555, 0.91372555, 0.91372555, 0.91372555, 0.91372555, 0.9176471, 0.9176471, 0.9176471, 
    0.9176471, 0.9176471, 0.9176471, 0.9176471, 0.9176471, 0.9176471, 0.9176471, 0.9215687, 
    0.9215687, 0.9215687, 0.9215687, 0.9215687, 0.9215687, 0.9215687, 0.9215687, 0.9215687, 
    0.9215687, 0.92549026, 0.92549026, 0.92549026, 0.92549026, 0.92549026, 0.92549026, 0.92549026, 
    0.92549026, 0.92549026, 0.92549026, 0.9294118, 0.9294118, 0.9294118, 0.9294118, 0.9294118, 
    0.9294118, 0.9294118, 0.9294118, 0.9294118, 0.9333334, 0.9333334, 0.9333334, 0.9333334, 
    0.9333334, 0.9333334, 0.9333334, 0.9333334, 0.9333334, 0.9333334, 0.93725497, 0.93725497, 
    0.93725497, 0.93725497, 0.93725497, 0.93725497, 0.93725497, 0.93725497, 0.93725497, 0.93725497, 
    0.94117653, 0.94117653, 0.94117653, 0.94117653, 0.94117653, 0.94117653, 0.94117653, 0.94117653, 
    0.94117653, 0.94117653, 0.9450981, 0.9450981, 0.9450981, 0.9450981, 0.9450981, 0.9450981, 
    0.9450981, 0.9450981, 0.9450981, 0.9450981, 0.9490197, 0.9490197, 0.9490197, 0.9490197, 
    0.9490197, 0.9490197, 0.9490197, 0.9490197, 0.9490197, 0.95294124, 0.95294124, 0.95294124, 
    0.95294124, 0.95294124, 0.95294124, 0.95294124, 0.95294124, 0.95294124, 0.95294124, 0.9568628, 
    0.9568628, 0.9568628, 0.9568628, 0.9568628, 0.9568628, 0.9568628, 0.9568628, 0.9568628, 
    0.9568628, 0.9607844, 0.9607844, 0.9607844, 0.9607844, 0.9607844, 0.9607844, 0.9607844, 
    0.9607844, 0.9607844, 0.9607844, 0.96470594, 0.96470594, 0.96470594, 0.96470594, 0.96470594, 
    0.96470594, 0.96470594, 0.96470594, 0.96470594, 0.9686275, 0.9686275, 0.9686275, 0.9686275, 
    0.9686275, 0.9686275, 0.9686275, 0.9686275, 0.9686275, 0.9686275, 0.9725491, 0.9725491, 
    0.9725491, 0.9725491, 0.9725491, 0.9725491, 0.9725491, 0.9725491, 0.9725491, 0.9725491, 
    0.97647065, 0.97647065, 0.97647065, 0.97647065, 0.97647065, 0.97647065, 0.97647065, 0.97647065, 
    0.97647065, 0.97647065, 0.9803922, 0.9803922, 0.9803922, 0.9803922, 0.9803922, 0.9803922, 
    0.9803922, 0.9803922, 0.9803922, 0.9803922, 0.9843138, 0.9843138, 0.9843138, 0.9843138, 
    0.9843138, 0.9843138, 0.9843138, 0.9843138, 0.9843138, 0.98823535, 0.98823535, 0.98823535, 
    0.98823535, 0.98823535, 0.98823535, 0.98823535, 0.98823535, 0.98823535, 0.98823535, 0.9921569, 
    0.9921569, 0.9921569, 0.9921569, 0.9921569, 0.9921569, 0.9921569, 0.9921569, 0.9921569, 
    0.9921569, 0.9960785, 0.9960785, 0.9960785, 0.9960785, 0.9960785, 0.9960785, 0.9960785, 
    0.9960785, 0.9960785, 0.9960785, 1, 1, 1, 1, 1, 
};

inline fn rampLookup(lut: *const [RAMP_N]f32, x: f32) f32 {
    const xc = @max(@min(x, 1.0), 0.0);
    const fi = xc * @as(f32, RAMP_N - 1);
    const fl = @floor(fi);
    const idx0: usize = if (fl >= @as(f32, RAMP_N - 1)) RAMP_N - 2 else @intFromFloat(fl);
    const fr = fi - @as(f32, @floatFromInt(idx0));
    const a = lut[idx0];
    const b = lut[idx0 + 1];
    return a + (b - a) * fr;
}

inline fn rampR(x: f32) f32 {
    return rampLookup(&RAMP_R, x);
}
inline fn rampG(x: f32) f32 {
    return rampLookup(&RAMP_G, x);
}
inline fn rampB(x: f32) f32 {
    return rampLookup(&RAMP_B, x);
}

/// v76 form: the PACKED-TILE store of the 8-lane loop — the ABI oracle
/// render's entry (row-major npx*npy Hit rows within the tile).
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

/// The one 8-lane tile renderer core, SPECIALIZED for this manifest
/// (S5: only the declared arms exist; the 9-way kind switch never does).
/// v78: the KIND-PLANE PASS SPLIT — the glow plane and the solid race are
/// provably state-disjoint inside one list walk (glow rows never skip:
/// t_base = -1e30; never touch best_t; add in list order), so walking the
/// SAME list once per plane reproduces the unified loop byte-for-byte
/// (RG1 pins it on every scene x camera) with a HALF-SIZE loop body — the
/// fused two-arm body cost ~11% per visit in pure codegen (the v78 bench
/// finding: single-arm parity 0.997x, two-arm 1.11x, identical inputs).
/// Stats semantics preserved: visited counts every entry once (the glow
/// pass walks the whole list), skipped/rejected/solid_* count in the pass
/// whose arm owns them.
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
            // v71: 1/|d| for the front-to-back skip (per lane)
            const rcp_dv = one / @sqrt(dxv * dxv + dyv * dyv + one);

            var best_t = POS_INF;
            var best_id: @Vector(VL, u32) = @splat(NO_HIT);
            var glow_gr = vsplat(0.0);
            var glow_gg = vsplat(0.0);
            var glow_gb = vsplat(0.0);
            var glow_ga = vsplat(0.0);

            // ---- pass 1: the emission plane (glow adds in list order) ----
            for (list) |id| {
                const p = &prep[id];
                if (st) |s| s.visited += VL;
                if (tab.cold[id].kind != .glow) continue;
                // world-frame reject (the kernel reads tca/dmin2; a miss
                // contributes exactly 0 — skipping the arm is the same 0)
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
                // the kernel, the scalar tree lane-wise (VERBATIM)
                const tt = tcav * inv_d2v;
                const clamp_lo = tt < NEAR;
                const clamp_hi = tt > FAR;
                const tt_c = @select(f32, clamp_lo, NEAR, @select(f32, clamp_hi, FAR, tt));
                const rx = ocx - tt_c * dxv;
                const ry = ocy - tt_c * dyv;
                const rz = ocz - tt_c * dzv;
                const dd_c = rx * rx + ry * ry + rz * rz;
                const dd = @select(f32, clamp_lo | clamp_hi, dd_c, dmin2v);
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
                    const z32: @Vector(VL, u32) = @splat(0);
                    const o32: @Vector(VL, u32) = @splat(1);
                    s.glow_adds += @reduce(.Add, @select(u32, a > vsplat(0.0), o32, z32));
                }
            }
            // ---- pass 2: the solid race (the tie law's order, verbatim) ----
            for (list) |id| {
                const p = &prep[id];
                if (tab.cold[id].kind == .glow) continue;
                // v71 front-to-back skip, per lane — all-lanes-skip required
                // to continue (a lane that would skip but solves anyway
                // cannot win — the skip is provably conservative)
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
                if (st) |s| s.solid_traces += VL;
                // rotate the 8 dirs into local — the ident fast path is
                // DATA-DRIVEN (sphere rows are EXACTLY identity (S2/L4);
                // capsule/box rows carry real rotations and take the
                // rotation path)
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
                // S5+S1: the ONLY solid arm (the manifest's sphere class);
                // k = k0 = k1 = k2 (identical bits at pack) — ONE splat
                // feeds the verbatim generic tree
                const t_cand: VF = blk: {
                    const k = vsplat(cl.k0);
                    break :blk solidTraceVecSphere(
                        k * ldx * ldx + k * ldy * ldy + k * ldz * ldz,
                        k * lx * ldx + k * ly * ldy + k * lz * ldz,
                        k * lx * lx + k * ly * ly + k * lz * lz - one,
                    );
                };
                // min-hit update: strict <, first-listed wins ties — and
                // ONLY real hits participate (t_cand = -inf is the miss
                // marker)
                const better = (t_cand < best_t) & (t_cand > NEG_INF);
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
            // v88 T2 — THE WAVEFRAD STREAM COMPACTION: one sweep builds the
            // WINNER mask (the lanes whose bt lands in the depth window)
            // + the valid mask and initializes every slot; the style
            // wavefront then walks ONLY the winner lanes densely (the
            // @ctz Galois-mask trick from opt::physics — no branch per
            // sky lane, the shading icache stays hot), and the glow-only
            // lanes take the complement walk. The per-slot work is
            // UNCHANGED (each slot is a pure function of its traced
            // lanes — the reorder is free; RG1 pins it).
            var wmask: u32 = 0;
            var vmask: u32 = 0;
            lane = 0;
            while (lane < VL) : (lane += 1) {
                if (!valid[lane]) continue;
                vmask |= @as(u32, 1) << @intCast(lane);
                if (bt_arr[lane] > MOSAIC_S_NEAR and bt_arr[lane] <= MOSAIC_S_FAR) wmask |= @as(u32, 1) << @intCast(lane);
                const x = px0 + px_base + lane;
                const slot = &out[@as(usize, y - oy) * stride + (x - ox)];
                slot.* = .{ .t = -1.0, .id = NO_HIT, .zq = 0 };
            }
            // the COMPACTED STYLE WAVEFRONT — the winner lanes, densely
            var wm = wmask;
            while (wm != 0) {
                lane = @ctz(wm);
                wm &= wm - 1;
                const x = px0 + px_base + lane;
                const slot = &out[@as(usize, y - oy) * stride + (x - ox)];
                {
                    const bt: f32 = bt_arr[lane];
                    const bid = bid_arr[lane];
                    // v78: the winner's normal comes STRAIGHT from the vec
                    // solve's t — the per-winner-pixel scalar re-trace is
                    // gone. The G7 law pins the vec t bit-identical to the
                    // scalar tree's t (same tree, lane-wise; RG1's
                    // full-frame compare of slot.t itself is the standing
                    // proof), and a sphere's normal needs NO detail code —
                    // so the scalar solve was ~25% of the whole kernel for
                    // zero information. The tree below is shadeNormal's
                    // verbatim (same association, same bits), fed t = bt.
                    const n = shadeNormalSphereFromT(&tab.cold[bid], &prep[bid], dxs[lane], dys[lane], 1.0, bt);
                    slot.t = bt;
                    slot.id = bid;
                    slot.zq = @intFromFloat(@floor(bt / MOSAIC_EPS));
                    slot.nx = n[0];
                    slot.ny = n[1];
                    slot.nz = n[2];
                    // ---- the fused style kernel (the STYLE plane: S6-S14) ----
                    // Geometry above is byte-identical to the oracle (RG1);
                    // gr..ga become the FUSED final color — style(winner) +
                    // additive glow + the v86 material terms (S11-S13), then
                    // fog (S9, the winner's depth), then the output quantize
                    // (S10) and the custom vignette (S14) — BY DESIGN (the
                    // manifest's ABI note; RG3/RG3w3/RG3-M pin the math
                    // against independent f64 references: direct band
                    // comparisons, exact curve eval, the exact blend and
                    // grid, the exact Schlick/GGX/hemi/Horner laws).
                    const nl = n[0] * SUN_X + n[1] * SUN_Y + n[2] * SUN_Z;
                    // S6: the squared threshold + the sign guard (tau > 0
                    // makes back-facing normals pass the squared test — the
                    // guard kills them; it is load-bearing)
                    const lit = (nl > 0.0) and (nl * nl >= TAU_SQ);
                    const lum: f32 = if (lit) nl else 0.0;
                    const rgba = tab.cold[bid].rgba;
                    const pr = @as(f32, @floatFromInt((rgba >> 24) & 0xFF)) * (1.0 / 255.0);
                    const pg = @as(f32, @floatFromInt((rgba >> 16) & 0xFF)) * (1.0 / 255.0);
                    const pb = @as(f32, @floatFromInt((rgba >> 8) & 0xFF)) * (1.0 / 255.0);
                    const pa = @as(f32, @floatFromInt(rgba & 0xFF)) * (1.0 / 255.0);
                    slot.gr = rampR(lum) * pr + gr_arr[lane];
                    slot.gg = rampG(lum) * pg + gg_arr[lane];
                    slot.gb = rampB(lum) * pb + gb_arr[lane];
                    slot.ga = pa + ga_arr[lane];
                }
            }
            // the complement walk: the glow-only lanes (no winner — the
            // additive glow IS the final color; the emission leg rides
            // ABOVE the fog — no single depth; the quantize + the custom
            // vignette still apply: they are the OUTPUT nodes)
            var gm = vmask & ~wmask;
            while (gm != 0) {
                lane = @ctz(gm);
                gm &= gm - 1;
                const x = px0 + px_base + lane;
                const slot = &out[@as(usize, y - oy) * stride + (x - ox)];
                slot.gr = gr_arr[lane];
                slot.gg = gg_arr[lane];
                slot.gb = gb_arr[lane];
                slot.ga = ga_arr[lane];
            }
        }
    }
}
// ---------------- v86 R1: the compact plane (per-archetype rows) ----------------

/// The sphere archetype's static row — 24 B (the ABI's HotRow+ColdRow are
/// 64 B: a 62.5% cut; 320 spheres = 7,680 B vs 20,480 B). The quat is NOT
/// stored (L4: a sphere's rotation cannot change its geometry — the ABI
/// buildTable already solves it identically); k is the S1 collapse
/// (k0 = k1 = k2 at pack, ONE load); rgba is the shading payload.
pub const SphereRow = extern struct {
    cx: f32,
    cy: f32,
    cz: f32,
    rb: f32, // the computed bounding radius (callers cannot lie)
    k: f32, // 1/(a*a) — the S1 collapse
    rgba: u32,
};

comptime {
    if (@sizeOf(SphereRow) != 24) @compileError("SphereRow must be 24 bytes (v86 R1: the compact static plane)");
}

/// The glow archetype's static row — 20 B: the center, the support radius
/// (the bound) and the shading payload. k1 = 1/R^2 is folded into the
/// PER-FRAME prep (same expression as buildTable's own pack).
pub const GlowRow = extern struct {
    cx: f32,
    cy: f32,
    cz: f32,
    r: f32, // the support radius (the bound AND the falloff's scale)
    rgba: u32,
};

comptime {
    if (@sizeOf(GlowRow) != 20) @compileError("GlowRow must be 20 bytes (v86 R1: the compact static plane)");
}

/// The sphere archetype's PER-FRAME row — 24 B (the generic Prep is 76 B:
/// the 19-f32 row shrinks to the 6 the sphere arm actually reads; l = -oc
/// and the ident rotation are INLINED at the solve — a negation and the
/// identity matrix cost zero bytes and zero flops).
pub const SpherePrep = extern struct {
    ocx: f32,
    ocy: f32,
    ocz: f32,
    oc2: f32,
    rb2: f32,
    t_base: f32, // the front-to-back skip bound (|oc| - rb)
};

comptime {
    if (@sizeOf(SpherePrep) != 24) @compileError("SpherePrep must be 24 bytes (v86 R1)");
}

/// The glow archetype's per-frame row — 24 B (k1 = 1/(r*r) folded here:
/// buildTable's own expression, computed once per frame per prim).
pub const GlowPrep = extern struct {
    ocx: f32,
    ocy: f32,
    ocz: f32,
    oc2: f32,
    rb2: f32,
    k1: f32,
};

comptime {
    if (@sizeOf(GlowPrep) != 24) @compileError("GlowPrep must be 24 bytes (v86 R1)");
}

/// The compact table: per-kind planes in a SEGREGATED compact id space
/// (spheres 0..n_spheres, glows after). The segregation is order-preserving
/// within each kind (the scatter walks the specs in order), which preserves
/// the tie law (solid-solid ties keep their relative order) and the glow
/// accumulation order (the glow subsequence of the plan order is
/// unchanged) — the full frames stay byte-identical (RG-C1's proof).
/// unified_of (mixed manifests only) maps compact slot -> the unified
/// prim id (Hit.id's space); an EMPTY slice means identity (single-kind).
pub const CTable = struct {
    spheres: []const SphereRow,
    glows: []const GlowRow,
    n: u32,
    n_spheres: u32,
    unified_of: []const u32,

    pub fn unified(self: *const CTable, cid: u32) u32 {
        if (self.unified_of.len == 0) return cid;
        return self.unified_of[cid];
    }
};

/// Validate + scatter the ABI-60 spec rows into the compact planes — the
/// SAME accept/reject as buildTable (the oracle rules: foreign kind bytes,
/// squashed spheres, zero quats, non-positive extents are named BadSpecs —
/// RG5's compact twin), with the quat validated then DROPPED (L4: a
/// sphere's rotation cannot change its geometry; the identity rows are
/// implicit). The scatter preserves spec order within each kind.
pub fn buildCompact(
    spec: []const PrimSpec,
    sph: []SphereRow,
    glo: []GlowRow,
    unified_of: []u32, // len >= spec.len; written only when BOTH kinds appear
) PackError!CTable {
    var n_s: u32 = 0;
    var n_g: u32 = 0;
    _ = &n_s; // single-kind manifests leave one counter unwritten
    _ = &n_g;
    for (spec) |p| {
        if (!(p.a > 0 and p.b > 0 and p.c > 0)) return error.BadSpec;
        const row_bytes: [*]const u8 = @ptrCast(&p);
        const kind_byte = row_bytes[@offsetOf(PrimSpec, "kind")];
        if (kind_byte != 0 and kind_byte != 7) return error.BadSpec;
        // the orientation contract: a zero quat is a BadSpec, loudly (the
        // same oracle rule — the quat cannot change a sphere's geometry
        // under L4, but a zero quat is corrupt data, not a rotation)
        const ql = @sqrt(p.qx * p.qx + p.qy * p.qy + p.qz * p.qz + p.qw * p.qw);
        if (!(ql > 0)) return error.BadSpec;
        switch (kind_byte) {
            0 => {
                if (p.a != p.b or p.b != p.c) return error.BadSpec; // the L4 class, loudly
                if (n_s >= sph.len) return error.CountMismatch;
                sph[n_s] = .{
                    .cx = p.cx,
                    .cy = p.cy,
                    .cz = p.cz,
                    .rb = @max(p.a, @max(p.b, p.c)), // the tight bound (buildTable verbatim)
                    .k = 1.0 / (p.a * p.a), // the S1 collapse
                    .rgba = p.rgba,
                };
                n_s += 1;
            },
            7 => {
                if (!(p.c > 0)) return error.BadSpec; // the support radius law
                if (n_g >= glo.len) return error.CountMismatch;
                glo[n_g] = .{
                    .cx = p.cx,
                    .cy = p.cy,
                    .cz = p.cz,
                    .r = p.c, // the support radius IS the bound
                    .rgba = p.rgba,
                };
                n_g += 1;
            },
            else => unreachable, // the guard above rejected every foreign byte
        }
    }
    const mixed = n_s > 0 and n_g > 0;
    if (mixed) {
        if (unified_of.len < spec.len) return error.CountMismatch;
        var i: u32 = 0;
        var si: u32 = 0;
        var gi: u32 = 0;
        for (spec) |p| {
            const row_bytes: [*]const u8 = @ptrCast(&p);
            const kind_byte = row_bytes[@offsetOf(PrimSpec, "kind")];
            if (kind_byte == 0) {
                unified_of[si] = i;
                si += 1;
            } else {
                unified_of[n_s + gi] = i;
                gi += 1;
            }
            i += 1;
        }
    }
    return .{
        .spheres = sph[0..n_s],
        .glows = glo[0..n_g],
        .n = n_s + n_g,
        .n_spheres = n_s,
        .unified_of = if (mixed) unified_of[0..spec.len] else unified_of[0..0],
    };
}

/// The compact per-frame constants (prepFrame's sphere/glow laws, the
/// same expressions, the same bits): oc = c - cam, oc2, rb2, t_base
/// (solids; the glow pass never skips — the sentinel is implicit), and
/// the glow k1 fold (buildTable's own 1/(r*r)).
pub fn prepFrameC(
    tab: *const CTable,
    cam_pos: [3]f32,
    sph_out: []SpherePrep,
    glo_out: []GlowPrep,
) void {
    var i: u32 = 0;
    while (i < tab.n_spheres) : (i += 1) {
        const r = &tab.spheres[i];
        const ocx = r.cx - cam_pos[0];
        const ocy = r.cy - cam_pos[1];
        const ocz = r.cz - cam_pos[2];
        const oc2 = ocx * ocx + ocy * ocy + ocz * ocz;
        sph_out[i] = .{
            .ocx = ocx,
            .ocy = ocy,
            .ocz = ocz,
            .oc2 = oc2,
            .rb2 = r.rb * r.rb,
            .t_base = @sqrt(oc2) - r.rb,
        };
    }
    var g: u32 = 0;
    while (g < tab.n - tab.n_spheres) : (g += 1) {
        const r = &tab.glows[g];
        const ocx = r.cx - cam_pos[0];
        const ocy = r.cy - cam_pos[1];
        const ocz = r.cz - cam_pos[2];
        const oc2 = ocx * ocx + ocy * ocy + ocz * ocz;
        glo_out[g] = .{
            .ocx = ocx,
            .ocy = ocy,
            .ocz = ocz,
            .oc2 = oc2,
            .rb2 = r.r * r.r,
            .k1 = 1.0 / (r.r * r.r),
        };
    }
}

/// The compact arm of the exact-conic bound (binPrimSphereExact's law
/// verbatim, fed the compact row fields — the SAME math for both kinds:
/// a glow's bound is its support ball).
fn binPrimConicC(
    cx: f32,
    cy: f32,
    cz: f32,
    rb: f32,
    cam: *const Camera,
    cam_pos: [3]f32,
    ntx: u32,
    nty: u32,
) ?TileRange {
    const ox = cx - cam_pos[0];
    const oy = cy - cam_pos[1];
    const oz = cz - cam_pos[2];
    if (oz + rb < MOSAIC_S_NEAR) return null;
    const oc2 = ox * ox + oy * oy + oz * oz;
    if (oc2 <= rb * rb) return .{ .tx0 = 0, .ty0 = 0, .tx1 = ntx - 1, .ty1 = nty - 1 };
    var u_lo: f32 = -1e30;
    var u_hi: f32 = 1e30;
    var v_lo: f32 = -1e30;
    var v_hi: f32 = 1e30;
    if (axisConicRange(ox, oz, rb)) |r| {
        u_lo = r[0];
        u_hi = r[1];
    }
    if (axisConicRange(oy, oz, rb)) |r| {
        v_lo = r[0];
        v_hi = r[1];
    }
    return slopeBoxToTiles(u_lo, u_hi, v_lo, v_hi, cam, ntx, nty);
}

/// The compact plan: the SAME counting sort + the SAME bounds, over the
/// compact slots (the order is a permutation of 0..n; the tie law and the
/// glow accumulation order are preserved by the order-preserving scatter
/// — RG-C1's full-frame byte-identity is the standing proof).
pub fn planFrameIntoC(
    tab: *const CTable,
    sph_prep: []const SpherePrep,
    cam: *const Camera,
    cam_pos: [3]f32,
    order: []u16,
    ranges: []?TileRange,
) void {
    const n: usize = tab.n;
    const ntx = tilesX(cam.w);
    const nty = tilesY(cam.h);
    var bcnt = std.mem.zeroes([256]u16);
    var i: u32 = 0;
    while (i < n) : (i += 1) {
        ranges[i] = if (i < tab.n_spheres) blk: {
            const r = &tab.spheres[i];
            break :blk binPrimConicC(r.cx, r.cy, r.cz, r.rb, cam, cam_pos, ntx, nty);
        } else blk: {
            const r = &tab.glows[i - tab.n_spheres];
            break :blk binPrimConicC(r.cx, r.cy, r.cz, r.r, cam, cam_pos, ntx, nty);
        };
        const tb: f32 = if (i < tab.n_spheres) sph_prep[i].t_base else -1.0e30;
        bcnt[tBucket(tb)] += 1;
    }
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
        const tb: f32 = if (i < tab.n_spheres) sph_prep[i].t_base else -1.0e30;
        const bk = tBucket(tb);
        order[bstart[bk]] = @intCast(i);
        bstart[bk] += 1;
    }
}
/// v86 R1: the compact tile renderer — the ABI core's law, lane for lane,
/// reading the compact rows (the per-visit traffic: 24 B prep + 24/20 B
/// static vs the ABI's 76 B prep + 48 B cold). The list carries COMPACT
/// slots (from the compact plan); Hit.id maps back to the unified space at
/// the store (one 4 B read per winner pixel).
pub fn renderTilePackedVecC(
    tab: *const CTable,
    sph_prep: []const SpherePrep,
    glo_prep: []const GlowPrep,
    cam: *const Camera,
    tx: u32,
    ty: u32,
    list: []const u16,
    out: []Hit,
    st: ?*Stats,
) void {
    const px0 = tx * MOSAIC_TILE;
    const py0 = ty * MOSAIC_TILE;
    if (px0 >= cam.w or py0 >= cam.h) return;
    const npx = @min(MOSAIC_TILE, cam.w - px0);
    renderTileVecCoreC(tab, sph_prep, glo_prep, cam, tx, ty, list, out, px0, py0, npx, st);
}

fn renderTileVecCoreC(
    tab: *const CTable,
    sph_prep: []const SpherePrep,
    glo_prep: []const GlowPrep,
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
            // v71: 1/|d| for the front-to-back skip (per lane)
            const rcp_dv = one / @sqrt(dxv * dxv + dyv * dyv + one);

            var best_t = POS_INF;
            var best_id: @Vector(VL, u32) = @splat(NO_HIT);
            var glow_gr = vsplat(0.0);
            var glow_gg = vsplat(0.0);
            var glow_gb = vsplat(0.0);
            var glow_ga = vsplat(0.0);

            // ---- pass 1: the emission plane (glow adds in list order) ----
            for (list) |cid| {
                if (st) |s| s.visited += VL;
                if (cid < tab.n_spheres) continue; // a sphere slot: counted, not this plane
                const gi = cid - tab.n_spheres;
                const gp = &glo_prep[gi];
                // world-frame reject (the kernel reads tca/dmin2; a miss
                // contributes exactly 0 — skipping the arm is the same 0)
                const ocx = vsplat(gp.ocx);
                const ocy = vsplat(gp.ocy);
                const ocz = vsplat(gp.ocz);
                const tcav = ocx * dxv + ocy * dyv + ocz * dzv;
                const dmin2v = vsplat(gp.oc2) - tcav * tcav * inv_d2v;
                const alive = dmin2v <= vsplat(gp.rb2);
                if (st) |s| {
                    const z32: @Vector(VL, u32) = @splat(0);
                    const o32: @Vector(VL, u32) = @splat(1);
                    s.rejected += @reduce(.Add, @select(u32, alive, z32, o32));
                }
                if (!@reduce(.Or, alive)) continue;
                const k1v = vsplat(gp.k1);
                const rgba = tab.glows[gi].rgba;
                // the kernel, the scalar tree lane-wise (VERBATIM)
                const tt = tcav * inv_d2v;
                const clamp_lo = tt < NEAR;
                const clamp_hi = tt > FAR;
                const tt_c = @select(f32, clamp_lo, NEAR, @select(f32, clamp_hi, FAR, tt));
                const rx = ocx - tt_c * dxv;
                const ry = ocy - tt_c * dyv;
                const rz = ocz - tt_c * dzv;
                const dd_c = rx * rx + ry * ry + rz * rz;
                const dd = @select(f32, clamp_lo | clamp_hi, dd_c, dmin2v);
                var a = one - dd * k1v;
                a = @select(f32, a < vsplat(0.0), vsplat(0.0), a);
                a = a * a;
                const r = vsplat(@as(f32, @floatFromInt((rgba >> 24) & 0xFF)) * (1.0 / 255.0));
                const g = vsplat(@as(f32, @floatFromInt((rgba >> 16) & 0xFF)) * (1.0 / 255.0));
                const b = vsplat(@as(f32, @floatFromInt((rgba >> 8) & 0xFF)) * (1.0 / 255.0));
                const al = vsplat(@as(f32, @floatFromInt(rgba & 0xFF)) * (1.0 / 255.0));
                glow_gr += a * r;
                glow_gg += a * g;
                glow_gb += a * b;
                glow_ga += a * al;
                if (st) |s| {
                    const z32: @Vector(VL, u32) = @splat(0);
                    const o32: @Vector(VL, u32) = @splat(1);
                    s.glow_adds += @reduce(.Add, @select(u32, a > vsplat(0.0), o32, z32));
                }
            }

            // ---- pass 2: the solid race (the tie law's order, verbatim) ----
            for (list) |cid| {
                if (cid >= tab.n_spheres) continue; // a glow slot: pass 1 owns it
                const p = &sph_prep[cid];
                // v71 front-to-back skip, per lane — all-lanes-skip required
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
                if (st) |s| s.solid_traces += VL;
                // L4: the sphere's local frame IS the world frame (the
                // identity rotation made structural — no rows to load)
                const ldx = dxv;
                const ldy = dyv;
                const ldz = dzv;
                const lx = -ocx; // prepFrame's l = -oc, inlined (bit-exact)
                const ly = -ocy;
                const lz = -ocz;
                // S5+S1: the ONLY solid arm; k from the compact static row
                const t_cand: VF = blk: {
                    const k = vsplat(tab.spheres[cid].k);
                    break :blk solidTraceVecSphere(
                        k * ldx * ldx + k * ldy * ldy + k * ldz * ldz,
                        k * lx * ldx + k * ly * ldy + k * lz * ldz,
                        k * lx * lx + k * ly * ly + k * lz * lz - one,
                    );
                };
                // min-hit update: strict <, first-listed wins ties — and
                // ONLY real hits participate (t_cand = -inf is the miss marker)
                const better = (t_cand < best_t) & (t_cand > NEG_INF);
                const idv: @Vector(VL, u32) = @splat(cid);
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
                const slot = &out[@as(usize, y - oy) * stride + (x - ox)];
                slot.* = .{ .t = -1.0, .id = NO_HIT, .zq = 0 };
                const bt: f32 = bt_arr[lane];
                if (bt > MOSAIC_S_NEAR and bt <= MOSAIC_S_FAR) {
                    const bid = bid_arr[lane];
                    // the winner's normal from the vec solve's t (the G7
                    // law; the ident rotation inlined — the ABI tree's bits).
                    // NOTE: the h locals are prefixed w- (the style kernel's
                    // half-vector locals keep the bare names — no collision)
                    const k = tab.spheres[bid].k;
                    const sp = &sph_prep[bid];
                    const whx = -sp.ocx + bt * dxs[lane];
                    const why = -sp.ocy + bt * dys[lane];
                    const whz = -sp.ocz + bt;
                    const nx0 = k * whx;
                    const ny0 = k * why;
                    const nz0 = k * whz;
                    var n: [3]f32 = .{ nx0, ny0, nz0 };
                    const len = @sqrt(nx0 * nx0 + ny0 * ny0 + nz0 * nz0);
                    if (len > 0.0) {
                        n[0] = nx0 / len;
                        n[1] = ny0 / len;
                        n[2] = nz0 / len;
                    }
                    slot.t = bt;
                    slot.id = tab.unified(bid);
                    slot.zq = @intFromFloat(@floor(bt / MOSAIC_EPS));
                    slot.nx = n[0];
                    slot.ny = n[1];
                    slot.nz = n[2];
                    // ---- the fused style kernel (the STYLE plane: S6-S14) ----
                    // Geometry above is byte-identical to the oracle (RG1);
                    // gr..ga become the FUSED final color — style(winner) +
                    // additive glow + the v86 material terms (S11-S13), then
                    // fog (S9, the winner's depth), then the output quantize
                    // (S10) and the custom vignette (S14) — BY DESIGN (the
                    // manifest's ABI note; RG3/RG3w3/RG3-M pin the math
                    // against independent f64 references: direct band
                    // comparisons, exact curve eval, the exact blend and
                    // grid, the exact Schlick/GGX/hemi/Horner laws).
                    const nl = n[0] * SUN_X + n[1] * SUN_Y + n[2] * SUN_Z;
                    // S6: the squared threshold + the sign guard (tau > 0
                    // makes back-facing normals pass the squared test — the
                    // guard kills them; it is load-bearing)
                    const lit = (nl > 0.0) and (nl * nl >= TAU_SQ);
                    const lum: f32 = if (lit) nl else 0.0;
                    const rgba = tab.spheres[bid].rgba;
                    const pr = @as(f32, @floatFromInt((rgba >> 24) & 0xFF)) * (1.0 / 255.0);
                    const pg = @as(f32, @floatFromInt((rgba >> 16) & 0xFF)) * (1.0 / 255.0);
                    const pb = @as(f32, @floatFromInt((rgba >> 8) & 0xFF)) * (1.0 / 255.0);
                    const pa = @as(f32, @floatFromInt(rgba & 0xFF)) * (1.0 / 255.0);
                    slot.gr = rampR(lum) * pr + gr_arr[lane];
                    slot.gg = rampG(lum) * pg + gg_arr[lane];
                    slot.gb = rampB(lum) * pb + gb_arr[lane];
                    slot.ga = pa + ga_arr[lane];
                } else {
                    // no winner: the additive glow IS the final color (the
                    // emission leg rides ABOVE the fog; the OUTPUT nodes
                    // still apply — the quantize + the custom vignette)
                    slot.gr = gr_arr[lane];
                    slot.gg = gg_arr[lane];
                    slot.gb = gb_arr[lane];
                    slot.ga = ga_arr[lane];
                }
            }
        }
    }
}
// ---------------- v87 R2: the STATIC/DYNAMIC SPLIT ----------------
// THE SPLIT LAW: the merged plan == the all-dynamic plan, exactly. The
// counting sort is (bucket, stable-id); the bake stores the statics'
// (bucket, id) list already sorted, the per-frame dynamic sort produces
// the same key for dynamics, and the 2-way merge of two sorted lists IS
// the global sort. The statics' ranges are the SAME conic-bound outputs
// (same camera — the bake invalidates loudly on a camera move), so the
// bins fill identically and renderTilePackedVecC reads the same lists:
// byte-identical frames (RG1-S), 100% of the statics' prep/transform/
// range/sort compute eliminated after the first frame.
pub const SplitBake = struct {
    baked: bool = false,
    cam_pos: [3]f32 = .{ 0, 0, 0 },
    plan_baked: bool = false, // v87.1: the ranges/buckets bake (inline)
    // v87.2: the bake's CAMERA key — the conic ranges depend on w/h/ut/vt
    // (not just the position); a same-position-different-lens camera
    // must re-bake (the prep cache stays position-keyed: prepFrameC
    // reads only cam_pos)
    cam_w: u32 = 0,
    cam_h: u32 = 0,
    cam_ut: f32 = 0,
    cam_vt: f32 = 0,
    n_static: u32 = 0,
    // the O(1) static -> ordinal map (0xFFFF = dynamic): the per-frame
    // lookups are array reads, not walks (the v87.3 perf fix — the first
    // cut's linear search made the split SLOWER than all-dynamic)
    ord: [192]u16 = @splat(0xFFFF),
    // by STATIC ORDINAL (ascending compact id):
    ids: [192]u16 = @splat(0),
    buckets: [192]u16 = @splat(0),
    ranges: [192]?TileRange = @splat(null),
    prep_s: [192]SpherePrep = undefined,
    prep_g: [192]GlowPrep = undefined,
    // the merge cursor state (per-frame, in the struct for reuse)
    is_static: [192]bool = @splat(false),
};

/// Validate + scatter (the SAME law as buildCompact) AND record the
/// static roster. is_static[i] applies to spec row i (the host's mask —
/// the manifest's `prim static` slots' rows).
pub fn buildCompactSplit(
    spec: []const PrimSpec,
    is_static: []const bool,
    bk: *SplitBake,
    sph: []SphereRow,
    glo: []GlowRow,
    unified_of: []u32,
) PackError!CTable {
    const tab = try buildCompact(spec, sph, glo, unified_of);
    bk.n_static = 0;
    @memset(&bk.is_static, false);
    // the spec-row -> compact-id map: the kinds are segregated (spheres
    // then glows, spec order within each) — the walk mirrors
    // buildCompact's scatter exactly
    {
        var i: u32 = 0;
        var s_count: u32 = 0;
        var g_count: u32 = 0;
        while (i < spec.len) : (i += 1) {
            const row_bytes: [*]const u8 = @ptrCast(&spec[i]);
            const kind_byte = row_bytes[@offsetOf(PrimSpec, "kind")];
            const cid: u32 = if (kind_byte == 0) s_count else tab.n_spheres + g_count;
            if (kind_byte == 0) s_count += 1 else g_count += 1;
            if (i < is_static.len and is_static[i]) {
                bk.is_static[cid] = true;
            }
        }
    }
    // the static roster by ordinal (ascending compact id) + the O(1)
    // reverse map
    bk.n_static = 0;
    for (0..tab.n) |cid| {
        if (bk.is_static[cid]) {
            bk.ord[cid] = @intCast(bk.n_static);
            bk.ids[bk.n_static] = @intCast(cid);
            bk.n_static += 1;
        }
    }
    bk.baked = false; // the bake runs at the next prepFrameCS
    return tab;
}

/// The statics' ONE-TIME bake: their prep rows, conic ranges and
/// t-buckets, at THIS camera. Call after prepFrameCS's first (full)
/// pass; every later frame (same cam_pos) reuses it.
pub fn bakeSplit(
    tab: *const CTable,
    bk: *SplitBake,
    cam: *const Camera,
    cam_pos: [3]f32,
    sph_prep: []const SpherePrep,
    glo_prep: []const GlowPrep,
) void {
    const ntx = tilesX(cam.w);
    const nty = tilesY(cam.h);
    bk.cam_pos = cam_pos;
    var j: u32 = 0;
    while (j < bk.n_static) : (j += 1) {
        const cid = bk.ids[j];
        if (cid < tab.n_spheres) {
            const r = &tab.spheres[cid];
            bk.ranges[j] = binPrimConicC(r.cx, r.cy, r.cz, r.rb, cam, cam_pos, ntx, nty);
            bk.prep_s[j] = sph_prep[cid];
            bk.buckets[j] = tBucket(sph_prep[cid].t_base);
        } else {
            const r = &tab.glows[cid - tab.n_spheres];
            bk.ranges[j] = binPrimConicC(r.cx, r.cy, r.cz, r.r, cam, cam_pos, ntx, nty);
            bk.prep_g[j] = glo_prep[cid - tab.n_spheres];
            bk.buckets[j] = tBucket(-1.0e30); // the glow sentinel
        }
    }
    // the baked (bucket, id) list, SORTED (the merge's left input). The
    // ids were collected ASCENDING, so the bucket-stable insertion sort
    // keeps the within-bucket id order — the exact (bucket, id) law the
    // all-dynamic counting sort produces
    var jj: u32 = 1;
    while (jj < bk.n_static) : (jj += 1) {
        var k2: u32 = jj;
        while (k2 > 0 and
            (bk.buckets[k2 - 1] > bk.buckets[k2] or
                (bk.buckets[k2 - 1] == bk.buckets[k2] and bk.ids[k2 - 1] > bk.ids[k2]))) : (k2 -= 1)
        {
            const tb = bk.buckets[k2 - 1];
            bk.buckets[k2 - 1] = bk.buckets[k2];
            bk.buckets[k2] = tb;
            const id2 = bk.ids[k2 - 1];
            bk.ids[k2 - 1] = bk.ids[k2];
            bk.ids[k2] = id2;
            const rg = bk.ranges[k2 - 1];
            bk.ranges[k2 - 1] = bk.ranges[k2];
            bk.ranges[k2] = rg;
            const ps = bk.prep_s[k2 - 1];
            bk.prep_s[k2 - 1] = bk.prep_s[k2];
            bk.prep_s[k2] = ps;
            const pg = bk.prep_g[k2 - 1];
            bk.prep_g[k2 - 1] = bk.prep_g[k2];
            bk.prep_g[k2] = pg;
        }
    }
    // the ord map rebuild (the sort moved the ids)
    for (0..bk.n_static) |jj2| {
        bk.ord[bk.ids[jj2]] = @intCast(jj2);
    }
    bk.baked = true;
}

/// prepFrameC's split twin: the statics' rows are the BAKED memcpy (the
/// cache's law: same camera -> the same bits, zero recompute), the
/// dynamics' rows compute per frame. The FIRST call (or a camera move)
/// runs the full pass and re-bakes.
pub fn prepFrameCS(
    tab: *const CTable,
    bk: *SplitBake,
    cam_pos: [3]f32,
    sph_out: []SpherePrep,
    glo_out: []GlowPrep,
) void {
    const stale = !bk.baked or
        bk.cam_pos[0] != cam_pos[0] or bk.cam_pos[1] != cam_pos[1] or bk.cam_pos[2] != cam_pos[2];
    if (stale) {
        // the full pass (the statics' rows bake from it)
        prepFrameC(tab, cam_pos, sph_out, glo_out);
        bk.cam_pos = cam_pos;
        var j: u32 = 0;
        while (j < bk.n_static) : (j += 1) {
            const cid = bk.ids[j];
            if (cid < tab.n_spheres) {
                bk.prep_s[j] = sph_out[cid];
            } else {
                bk.prep_g[j] = glo_out[cid - tab.n_spheres];
            }
        }
        bk.baked = true;
        return;
    }
    // the split pass: statics from the bake (a 24 B memcpy — the bits
    // are the cache's, the compute is zero), dynamics computed; the
    // ord map is the O(1) lookup
    var i: u32 = 0;
    while (i < tab.n_spheres) : (i += 1) {
        const j = bk.ord[i];
        if (j != 0xFFFF) {
            sph_out[i] = bk.prep_s[j];
        } else {
            const r = &tab.spheres[i];
            const ocx = r.cx - cam_pos[0];
            const ocy = r.cy - cam_pos[1];
            const ocz = r.cz - cam_pos[2];
            const oc2 = ocx * ocx + ocy * ocy + ocz * ocz;
            sph_out[i] = .{
                .ocx = ocx,
                .ocy = ocy,
                .ocz = ocz,
                .oc2 = oc2,
                .rb2 = r.rb * r.rb,
                .t_base = @sqrt(oc2) - r.rb,
            };
        }
    }
    var g: u32 = 0;
    while (g < tab.n - tab.n_spheres) : (g += 1) {
        const cid = tab.n_spheres + g;
        const j = bk.ord[cid];
        if (j != 0xFFFF) {
            glo_out[g] = bk.prep_g[j];
        } else {
            const r = &tab.glows[g];
            const ocx = r.cx - cam_pos[0];
            const ocy = r.cy - cam_pos[1];
            const ocz = r.cz - cam_pos[2];
            const oc2 = ocx * ocx + ocy * ocy + ocz * ocz;
            glo_out[g] = .{
                .ocx = ocx,
                .ocy = ocy,
                .ocz = ocz,
                .oc2 = oc2,
                .rb2 = r.r * r.r,
                .k1 = 1.0 / (r.r * r.r),
            };
        }
    }
}

/// planFrameIntoC's split twin: the statics' ranges/buckets come from
/// the bake (zero conic-bound compute); the dynamics' compute per
/// frame; the ORDER is the 2-way (bucket, id) merge — the all-dynamic
/// counting sort's exact sequence (RG1-S's proof).
pub fn planFrameIntoCS(
    tab: *const CTable,
    bk: *SplitBake,
    cam: *const Camera,
    cam_pos: [3]f32,
    sph_prep: []const SpherePrep,
    glo_prep: []const GlowPrep,
    order: []u16,
    ranges: []?TileRange,
) void {
    const n: usize = tab.n;
    const ntx = tilesX(cam.w);
    const nty = tilesY(cam.h);
    // v87.1 THE INLINE PLAN BAKE: the statics' conic ranges + t-buckets
    // compute ONCE per camera (the first call at this cam_pos); every
    // later frame reuses the baked (bucket, id) list verbatim. The bake
    // is the SAME expressions the plain path runs — the bits are the
    // cache's, the compute is zero after the first frame.
    const plan_stale = !bk.plan_baked or
        bk.cam_pos[0] != cam_pos[0] or bk.cam_pos[1] != cam_pos[1] or bk.cam_pos[2] != cam_pos[2] or
        bk.cam_w != cam.w or bk.cam_h != cam.h or bk.cam_ut != cam.ut or bk.cam_vt != cam.vt;
    if (plan_stale) {
        var j: u32 = 0;
        while (j < bk.n_static) : (j += 1) {
            const cid = bk.ids[j];
            if (cid < tab.n_spheres) {
                const r = &tab.spheres[cid];
                bk.ranges[j] = binPrimConicC(r.cx, r.cy, r.cz, r.rb, cam, cam_pos, ntx, nty);
                bk.buckets[j] = tBucket(sph_prep[cid].t_base);
                bk.prep_s[j] = sph_prep[cid];
            } else {
                const r = &tab.glows[cid - tab.n_spheres];
                bk.ranges[j] = binPrimConicC(r.cx, r.cy, r.cz, r.r, cam, cam_pos, ntx, nty);
                bk.buckets[j] = tBucket(-1.0e30); // the glow sentinel
                bk.prep_g[j] = glo_prep[cid - tab.n_spheres];
            }
        }
        // the baked list, sorted (bucket, id) — the merge's left input
        // (the ids were collected ascending; the insertion sort's
        // stability preserves the within-bucket id order)
        var jj: u32 = 1;
        while (jj < bk.n_static) : (jj += 1) {
            var k2: u32 = jj;
            // v87.2: the (bucket, id) LEXICOGRAPHIC compare — a re-bake
            // (camera move) re-sorts an ALREADY-sorted list; a
            // bucket-stable sort would preserve the PREVIOUS bake's
            // order (wrong after bucket changes). The full key kills the
            // history dependence.
            while (k2 > 0 and
                (bk.buckets[k2 - 1] > bk.buckets[k2] or
                    (bk.buckets[k2 - 1] == bk.buckets[k2] and bk.ids[k2 - 1] > bk.ids[k2]))) : (k2 -= 1)
            {
                const tb = bk.buckets[k2 - 1];
                bk.buckets[k2 - 1] = bk.buckets[k2];
                bk.buckets[k2] = tb;
                const id2 = bk.ids[k2 - 1];
                bk.ids[k2 - 1] = bk.ids[k2];
                bk.ids[k2] = id2;
                const rg = bk.ranges[k2 - 1];
                bk.ranges[k2 - 1] = bk.ranges[k2];
                bk.ranges[k2] = rg;
                const ps = bk.prep_s[k2 - 1];
                bk.prep_s[k2 - 1] = bk.prep_s[k2];
                bk.prep_s[k2] = ps;
                const pg = bk.prep_g[k2 - 1];
                bk.prep_g[k2 - 1] = bk.prep_g[k2];
                bk.prep_g[k2] = pg;
            }
        }
        // the ord map rebuild (the sort moved the ids; ord is the
        // cid -> position index and must track the sorted layout)
        for (0..bk.n_static) |jj2| {
            bk.ord[bk.ids[jj2]] = @intCast(jj2);
        }
        bk.plan_baked = true;
        bk.cam_pos = cam_pos;
        bk.cam_w = cam.w;
        bk.cam_h = cam.h;
        bk.cam_ut = cam.ut;
        bk.cam_vt = cam.vt;
        bk.baked = true; // the prep cache rides the same camera law
    }
    // pass 1: the dynamics' ranges (the statics' are the bake's) + the
    // per-prim bucket
    var i: u32 = 0;
    while (i < n) : (i += 1) {
        const j = bk.ord[i];
        if (j != 0xFFFF) {
            // the baked range (the same conic bound, the same camera)
            ranges[i] = bk.ranges[j];
        } else {
            ranges[i] = if (i < tab.n_spheres) blk: {
                const r = &tab.spheres[i];
                break :blk binPrimConicC(r.cx, r.cy, r.cz, r.rb, cam, cam_pos, ntx, nty);
            } else blk: {
                const r = &tab.glows[i - tab.n_spheres];
                break :blk binPrimConicC(r.cx, r.cy, r.cz, r.r, cam, cam_pos, ntx, nty);
            };
        }
    }
    // pass 2: the dynamics' counting sort into (bucket, stable id)
    // order — the ids walk ASCENDING, the bucket cursor placement is
    // stable, so dyn_buf is exactly the (bucket, id) subsequence of the
    // all-dynamic sort
    var bcnt = std.mem.zeroes([256]u16);
    i = 0;
    while (i < n) : (i += 1) {
        if (bk.is_static[i]) continue;
        const tb: f32 = if (i < tab.n_spheres) sph_prep[i].t_base else -1.0e30;
        bcnt[tBucket(tb)] += 1;
    }
    var dstart = std.mem.zeroes([257]u16);
    var acc: u16 = 0;
    var b: u32 = 0;
    while (b < 256) : (b += 1) {
        dstart[b] = acc;
        acc += bcnt[b];
    }
    dstart[256] = acc;
    var dcur = std.mem.zeroes([256]u16);
    @memcpy(dcur[0..256], dstart[0..256]);
    var dyn_buf: [192]u16 = undefined;
    var n_dyn: u32 = 0;
    i = 0;
    while (i < n) : (i += 1) {
        if (bk.is_static[i]) continue;
        const tb: f32 = if (i < tab.n_spheres) sph_prep[i].t_base else -1.0e30;
        const bkt: u16 = tBucket(tb);
        dyn_buf[dcur[bkt]] = @intCast(i);
        dcur[bkt] += 1;
        n_dyn += 1;
    }
    // THE MERGE: statics (baked, sorted (bucket, id)) + dynamics (the
    // counting sort's (bucket, id)) -> the global (bucket, id) sequence
    // == the all-dynamic plan's order, EXACTLY (RG1-S's proof). The
    // dynamic's bucket at cursor k: recompute from the id (one array
    // read — the prep row's t_base; cheaper than a parallel buffer)
    var j: u32 = 0;
    var k: u32 = 0;
    var w: u32 = 0;
    while (w < n) : (w += 1) {
        const take_static = blk: {
            if (j >= bk.n_static) break :blk false;
            if (k >= n_dyn) break :blk true;
            const sb = bk.buckets[j];
            const did = dyn_buf[k];
            const db: u16 = if (did < tab.n_spheres) tBucket(sph_prep[did].t_base) else tBucket(-1.0e30);
            if (sb != db) break :blk sb < db;
            // same bucket: the ascending compact id (the tie law — the
            // global sort's within-bucket order)
            break :blk bk.ids[j] < did;
        };
        if (take_static) {
            order[w] = bk.ids[j];
            j += 1;
        } else {
            order[w] = dyn_buf[k];
            k += 1;
        }
    }
}
// ---------------------------------------------------------------------------
// v88 T5 — THE RENDER SCRATCH PEAK (the overlay's size contract)
// ---------------------------------------------------------------------------
// The fixed transient scratch the present tail needs for THIS manifest's
// plane at the scratch ceiling (4096 tiles): the style-bin counters +
// offsets, the wavefront queue, the decimation caches, the INV_GRAD rows
// and the temporal signature array. The HOST's overlay must cover it
// (the engine's phase law: the sim's phases 4/5 never overlap the render
// scratch in time — docs/OPT_RENDER.md section 19).
pub const RENDER_SCRATCH_FIXED: u32 = 82696;

// ============================================================================
// MODERN MOSAIC KERNEL (opt::render slice 1) — the 64 B drawq row plane
// ============================================================================
// The rows below ARE the OutArena drawq rows (spec [[drawq_row]] row64):
// 64 B, kind byte at 22, identity quat at 24..40, four param words at
// 40..56. One specialized arm per declared kind; the transform is folded
// per arm ({translate} = no rotation term, {yaw} = the 2x2 heading form,
// {rotor3d} = the full unit-rotor sandwich). The MESH arm reads one
// TRIANGLE per row in world space and needs no transform at all; its bound
// radius only feeds the cone reject.
//
// The kernel is 8 rays in flight (Zig @Vector(8, f32)); the WGSL twin below
// runs the same 8 lanes one by one. Both write 6 u32 per lane, so the two
// can be compared BIT FOR BIT (RG10): t bits, id, n bits x3, colour word.
pub const MQ_LANES: usize = 8;
pub const MQ_ROW_BYTES: usize = 64;
pub const MQ_TILE: u32 = 32;
pub const MQ_NEAR: f32 = 0.5;
pub const MQ_FAR: f32 = 50.0;
pub const MQ_MISS: f32 = -3.0e38; // the tree's finite miss marker (WGSL cannot spell -inf in a constant)
pub const MQ_MESH_STEP: f32 = 0.25;
/// v95: a text cell's hit depth. It is positive (the caller's winner law is
/// `t > 0`) and in FRONT of MQ_NEAR, so the HUD wins over every world row.
pub const MQ_TEXT_T: f32 = 0.25;

/// The transform each arm specializes to (derived from the kind's own
/// symmetry, render_analyze::transform_class_for).
pub const MqTransform = enum(u8) { translate = 0, yaw = 1, rotor3d = 2 };

pub const MqArm = struct { kind: u8, name: []const u8, transform: MqTransform };
pub const MQ_ARMS = [_]MqArm{
    .{ .kind = 0, .name = "sphere", .transform = .translate },
    .{ .kind = 1, .name = "glow", .transform = .translate },
};

/// The 64-byte row (the spec's [[drawq_row]] row64, byte for byte).
pub const MqRow = extern struct {
    cx: f32,
    cy: f32,
    cz: f32,
    r: f32,
    rgba: u32,
    token: u16,
    kind: u8,
    flags: u8,
    qx: f32,
    qy: f32,
    qz: f32,
    qw: f32,
    p0: f32,
    p1: f32,
    p2: f32,
    p3: f32,
    _reserved: [8]u8,
};

comptime {
    if (@sizeOf(MqRow) != MQ_ROW_BYTES) @compileError("modern: MqRow must stay 64 B ([[drawq_row]] row64)");
    if (@offsetOf(MqRow, "kind") != 22) @compileError("modern: MqRow.kind must sit at offset 22");
    if (@offsetOf(MqRow, "qx") != 24) @compileError("modern: MqRow.qx must sit at offset 24");
}

pub const VF8 = @Vector(MQ_LANES, f32);
pub const VB8 = @Vector(MQ_LANES, bool);
pub const VU8 = @Vector(MQ_LANES, u32);

inline fn mq8(x: f32) VF8 {
    return @splat(x);
}

pub const MqVec3 = struct { x: VF8, y: VF8, z: VF8 };

/// The tile-clamp result: an inclusive span plus its count (0 = empty).
pub const MqSpan = struct { lo: u32, hi: u32, n: u32 };

/// Row/column tile clamping: turn an inclusive span that may leave the
/// grid into the addressable one. The only arithmetic is integer
/// min/max — the same law in the WGSL twin.
pub fn mqTileClamp(v0: i32, v1: i32, n: u32) MqSpan {
    if (n == 0 or v1 < v0) return .{ .lo = 0, .hi = 0, .n = 0 };
    const top: i32 = @intCast(n - 1);
    if (v0 > top or v1 < 0) return .{ .lo = 0, .hi = 0, .n = 0 };
    const lo = @max(v0, 0);
    const hi = @min(v1, top);
    if (hi < lo) return .{ .lo = 0, .hi = 0, .n = 0 };
    return .{ .lo = @intCast(lo), .hi = @intCast(hi), .n = @intCast(hi - lo + 1) };
}

pub fn mqTileClampCol(x0: i32, x1: i32, ntx: u32) MqSpan {
    return mqTileClamp(x0, x1, ntx);
}

pub fn mqTileClampRow(y0: i32, y1: i32, nty: u32) MqSpan {
    return mqTileClamp(y0, y1, nty);
}

/// 1/sqrt(x) lane-wise: one bit estimate + two Newton steps. The steps are
/// written as mul/add (not a fused op) because WGSL has no bit-stable fma,
/// and byte parity with the WGSL twin is the stronger law here.
pub fn mqFastRsqrtFma(x: VF8) VF8 {
    @setFloatMode(.strict);
    var i: VU8 = @bitCast(x);
    const one: @Vector(MQ_LANES, u5) = @splat(1);
    i = @as(VU8, @splat(0x5f3759df)) - (i >> one);
    var y: VF8 = @bitCast(i);
    const half: VF8 = @splat(-0.5);
    const three: VF8 = @splat(1.5);
    y = y * (three + half * x * y * y);
    y = y * (three + half * x * y * y);
    return y;
}

/// 1/sqrt(x) for ONE scalar: the same bit estimate and the same two Newton
/// steps as mqFastRsqrtFma, so a value hoisted out of the eight lanes is
/// bit-identical to the lane-wise one it replaces.
inline fn mqFastRsqrt1(x: f32) f32 {
    @setFloatMode(.strict);
    var i: u32 = @bitCast(x);
    i = 0x5f3759df - (i >> 1);
    var y: f32 = @bitCast(i);
    y = y * (1.5 + (-0.5) * x * y * y);
    y = y * (1.5 + (-0.5) * x * y * y);
    return y;
}

/// The octahedral snorm16x2 decode (the spec's 2-byte normal). The two
/// codes are the row's p0 low/high half-words.
pub fn mqOctaDecode(sx: i16, sy: i16) [3]f32 {
    @setFloatMode(.strict);
    const sc: f32 = 1.0 / 32767.0;
    var fx = std.math.clamp(@as(f32, @floatFromInt(sx)) * sc, -1.0, 1.0);
    var fy = std.math.clamp(@as(f32, @floatFromInt(sy)) * sc, -1.0, 1.0);
    const z = 1.0 - (@abs(fx) + @abs(fy));
    if (z < 0.0) {
        const ox = fx;
        fx = (1.0 - @abs(fy)) * (if (ox < 0.0) -@as(f32, 1.0) else 1.0);
        fy = (1.0 - @abs(ox)) * (if (fy < 0.0) -@as(f32, 1.0) else 1.0);
    }
    const len = @sqrt(fx * fx + fy * fy + z * z);
    if (!(len > 0.0)) return .{ 0.0, 0.0, 1.0 };
    return .{ fx / len, fy / len, z / len };
}

/// The rotation matrix, EXACTLY the prep law (r0x..r2z, row-major) — the
/// legacy prepFrame builds these nine expressions and the arms reuse them,
/// so the modern arm rotates the ray to the same bits the legacy trace did.
pub fn mqRotorMatrix(qx: f32, qy: f32, qz: f32, qw: f32) [9]f32 {
    @setFloatMode(.strict);
    const xx = qx * qx;
    const yy = qy * qy;
    const zz = qz * qz;
    const xy = qx * qy;
    const xz = qx * qz;
    const yz = qy * qz;
    const wx = qw * qx;
    const wy = qw * qy;
    const wz = qw * qz;
    return .{
        1.0 - 2.0 * (yy + zz), 2.0 * (xy + wz), 2.0 * (xz - wy),
        2.0 * (xy - wz), 1.0 - 2.0 * (xx + zz), 2.0 * (yz + wx),
        2.0 * (xz + wy), 2.0 * (yz - wx), 1.0 - 2.0 * (xx + yy),
    };
}

/// The spec's 10-byte [[meshlet_row]] m10, read from the row's three
/// payload words (the 10 bytes as one little-endian stream: id u16,
/// vert_first u16, vert_count u8, tri_count u8, center q2 i8[3], radius
/// q2 u8). The bound centre/radius decode to world units (step 0.25).
pub const MqMeshlet = struct {
    id: u16,
    vert_first: u16,
    vert_count: u8,
    tri_count: u8,
    cx: f32,
    cy: f32,
    cz: f32,
    r: f32,
};

pub fn mqMeshlet10(p0: u32, p1: u32, p2: u32) MqMeshlet {
    return .{
        .id = @intCast(p0 & 0xFFFF),
        .vert_first = @intCast((p0 >> 16) & 0xFFFF),
        .vert_count = @intCast((p1 >> 0) & 0xFF),
        .tri_count = @intCast((p1 >> 8) & 0xFF),
        .cx = @as(f32, @floatFromInt(@as(i8, @bitCast(@as(u8, @intCast((p1 >> 16) & 0xFF)))))) * MQ_MESH_STEP,
        .cy = @as(f32, @floatFromInt(@as(i8, @bitCast(@as(u8, @intCast((p1 >> 24) & 0xFF)))))) * MQ_MESH_STEP,
        .cz = @as(f32, @floatFromInt(@as(i8, @bitCast(@as(u8, @intCast(p2 & 0xFF)))))) * MQ_MESH_STEP,
        .r = @as(f32, @floatFromInt((p2 >> 8) & 0xFF)) * MQ_MESH_STEP,
    };
}

/// The tangent-cone cull: is the row's bound inside the 8 rays' cones?
/// d = |centre - camera|, sin(theta) = r/d (mqFastRsqrtFma), and the ray is
/// alive when its angle to the centre is inside theta — or when the camera
/// sits inside the bound (every ray is). Pure mul/add/sqrt: the same bits
/// in the WGSL twin.
pub fn mqConeAlive(cx: f32, cy: f32, cz: f32, r: f32, cam: [3]f32, dx: VF8, dy: VF8, dz: VF8) VB8 {
    @setFloatMode(.strict);
    const lx = cx - cam[0];
    const ly = cy - cam[1];
    const lz = cz - cam[2];
    const d2 = lx * lx + ly * ly + lz * lz;
    if (!(d2 > 0.0)) return @splat(true);
    // inv_d, cos_t and the inside test do not depend on the ray: one scalar
    // pass for the eight lanes (mqFastRsqrt1 is the same estimate and the
    // same two Newton steps as the lane-wise mqFastRsqrtFma)
    const inv_d = mqFastRsqrt1(d2);
    // cos(phi) = dot(dir, centre - cam) / (|dir| * d) — the ray is NOT
    // assumed normalized (the pixel rays are |1 dirs, but the kernel takes
    // any direction)
    const inv_r = mqFastRsqrtFma(dx * dx + dy * dy + dz * dz);
    const cos_phi = (dx * mq8(lx) + dy * mq8(ly) + dz * mq8(lz)) * mq8(inv_d) * inv_r;
    // the tangent cone, in the CONSERVATIVE no-sqrt form: a ray that hits
    // the bound has cos(phi) >= sqrt(1 - (r/d)^2) >= 1 - r/d, so testing
    // against 1 - r/d can only KEEP rays (never cull a hit), and it uses
    // mqFastRsqrtFma directly
    const cos_t = mq8(1.0 - r * inv_d);
    const inside: VB8 = @splat(r * r >= d2); // camera inside the bound
    return (cos_phi >= cos_t) | inside;
}

/// The near/far entry pick for a bounding-sphere solve (the mesh arm).
pub fn mqSphereT(A: VF8, h: VF8, C: VF8) VF8 {
    @setFloatMode(.strict);
    const disc = h * h - A * C;
    const ok = (disc >= mq8(0.0)) & (A > mq8(0.0));
    const s = @sqrt(@select(f32, ok, disc, mq8(0.0)));
    const t0 = (h - s) / A;
    const t1 = (h + s) / A;
    const t = @select(f32, t0 > mq8(MQ_NEAR), t0, t1);
    const win = ok & (t > mq8(MQ_NEAR)) & (t <= mq8(MQ_FAR));
    return @select(f32, win, t, mq8(MQ_MISS));
}

/// One lane's packed result: 7 words (t bits, id, n bits x3, colour word,
/// vis bits — Q19: the sun's shadow visibility from the shared 64x64 map).
pub const MQ_WORDS_PER_LANE: usize = 7;
pub const MQ_OUT_WORDS: usize = MQ_LANES * MQ_WORDS_PER_LANE;
pub const MQ_SHADOW_N: u32 = 256;
pub const MQ_SHADOW_BASE: u32 = MQ_SHADOW_N * MQ_SHADOW_N;
pub const MQ_SHADOW_WORDS: u32 = MQ_SHADOW_BASE + 16;
pub var sh_on: bool = false;
var sh_words: [MQ_SHADOW_WORDS]u32 = [_]u32{0} ** MQ_SHADOW_WORDS;

/// Upload the shared map: 4096 depth words (f32 bitcast), then 16 frustum
/// words — min_u, min_v, scale, on, axis(3), u(3), v(3), bias, texel, pad.
pub fn setShadow(src: []const u32) void {
    const n = @min(src.len, MQ_SHADOW_WORDS);
    for (&sh_words, 0..) |*w, i| w.* = if (i < n) src[i] else 0;
    sh_on = n == MQ_SHADOW_WORDS and sh_words[MQ_SHADOW_BASE + 3] != 0;
    sh_pre = mqShadowPreRead();
}

/// The map's frustum words, read once. They are the same for every lane of
/// every row in a frame, so a row that hits eight lanes does not re-read
/// them eight times.
pub const MqShadowPre = struct {
    minu: f32,
    minv: f32,
    scale: f32,
    axx: f32,
    axy: f32,
    axz: f32,
    uhx: f32,
    uhy: f32,
    uhz: f32,
    vhx: f32,
    vhy: f32,
    vhz: f32,
    bias: f32,
};

fn mqShadowPreRead() MqShadowPre {
    return .{
        .minu = @bitCast(sh_words[MQ_SHADOW_BASE + 0]),
        .minv = @bitCast(sh_words[MQ_SHADOW_BASE + 1]),
        .scale = @bitCast(sh_words[MQ_SHADOW_BASE + 2]),
        .axx = @bitCast(sh_words[MQ_SHADOW_BASE + 4]),
        .axy = @bitCast(sh_words[MQ_SHADOW_BASE + 5]),
        .axz = @bitCast(sh_words[MQ_SHADOW_BASE + 6]),
        .uhx = @bitCast(sh_words[MQ_SHADOW_BASE + 7]),
        .uhy = @bitCast(sh_words[MQ_SHADOW_BASE + 8]),
        .uhz = @bitCast(sh_words[MQ_SHADOW_BASE + 9]),
        .vhx = @bitCast(sh_words[MQ_SHADOW_BASE + 10]),
        .vhy = @bitCast(sh_words[MQ_SHADOW_BASE + 11]),
        .vhz = @bitCast(sh_words[MQ_SHADOW_BASE + 12]),
        .bias = @bitCast(sh_words[MQ_SHADOW_BASE + 13]),
    };
}

/// The decoded frustum words. They change only when a map is uploaded, so the
/// kernel reads this 52-byte struct instead of thirteen words of a 256 KB map
/// on every call.
var sh_pre: MqShadowPre = .{
    .minu = 0.0,
    .minv = 0.0,
    .scale = 0.0,
    .axx = 0.0,
    .axy = 0.0,
    .axz = 0.0,
    .uhx = 0.0,
    .uhy = 0.0,
    .uhz = 0.0,
    .vhx = 0.0,
    .vhy = 0.0,
    .vhz = 0.0,
    .bias = 0.0,
};

pub fn mqShadowPre() MqShadowPre {
    return sh_pre;
}

/// Q19: 4-tap PCF, the CPU plane's law (mul/add only, no fma — the WGSL twin
/// has no bit-stable fma, so both twins must use the same operations).
pub fn mqShadowVis(px: f32, py: f32, pz: f32) f32 {
    return mqShadowVisPre(mqShadowPre(), px, py, pz);
}

/// The same lookup with the frustum words already in hand.
pub fn mqShadowVisPre(p: MqShadowPre, px: f32, py: f32, pz: f32) f32 {
    if (!sh_on) return 1.0;
    const uu = (px * p.uhx + py * p.uhy + pz * p.uhz - p.minu) * p.scale;
    const vv = (px * p.vhx + py * p.vhy + pz * p.vhz - p.minv) * p.scale;
    const pd = px * p.axx + py * p.axy + pz * p.axz - p.bias;
    // Q21a: a point outside the map is LIT. Test the f32 range BEFORE the
    // float-to-int, which traps on inf/NaN. `!(a >= 0)` also rejects NaN.
    const sn: f32 = @floatFromInt(MQ_SHADOW_N);
    const sn_i: i32 = @intCast(MQ_SHADOW_N);
    if (!(uu >= 0.0) or !(uu < sn) or !(vv >= 0.0) or !(vv < sn)) return 1.0;
    const x0: i32 = @intFromFloat(@floor(uu - 0.5));
    const y0: i32 = @intFromFloat(@floor(vv - 0.5));
    var lit: u32 = 0;
    var i: i32 = 0;
    while (i < 2) : (i += 1) {
        var j: i32 = 0;
        while (j < 2) : (j += 1) {
            const x = x0 + j;
            const y = y0 + i;
            if (x < 0 or y < 0 or x >= sn_i or y >= sn_i) {
                lit += 1;
            } else {
                const d: f32 = @bitCast(sh_words[@as(usize, @intCast(y)) * @as(usize, MQ_SHADOW_N) + @as(usize, @intCast(x))]);
                if (pd <= d) lit += 1;
            }
        }
    }
    return @as(f32, @floatFromInt(lit)) / 4.0;
}


// ---------------- the arms (one per declared kind) ----------------

/// SPHERE — isotropic, so the arm is `translate`: no rotation term exists
/// (the identity the legacy prep stamps), and the solve is the module's own
/// vectorized sphere arm with k = 1/r^2. Bit-identical to the legacy
/// ellipsoid trace by construction; RG1 re-checks it from traceWorld.
fn mqArmSphere(cl: *const MqRow, cam: [3]f32, dx: VF8, dy: VF8, dz: VF8) VF8 {
    @setFloatMode(.strict);
    const lx = cam[0] - cl.cx;
    const ly = cam[1] - cl.cy;
    const lz = cam[2] - cl.cz;
    const k = 1.0 / (cl.r * cl.r);
    const A = mq8(k) * (dx * dx + dy * dy + dz * dz);
    const h = mq8(k) * (mq8(lx) * dx + mq8(ly) * dy + mq8(lz) * dz);
    // |cam - centre|^2 is scalar, so C is the same in all eight lanes
    const C = mq8(k * (lx * lx + ly * ly + lz * lz) - 1.0);
    const t = solidTraceVecSphere(A, h, C);
    const alive = mqConeAlive(cl.cx, cl.cy, cl.cz, cl.r, cam, dx, dy, dz);
    return @select(f32, alive, t, mq8(MQ_MISS));
}

/// GLOW — isotropic and additive, so the arm is `translate` too. The
/// falloff is the module's own law (a = clamp(1 - dmin2/R^2)^2); the arm
/// has no hit (t = miss) and reports the emission in the colour word.
fn mqArmGlow(cl: *const MqRow, cam: [3]f32, dx: VF8, dy: VF8, dz: VF8) VF8 {
    @setFloatMode(.strict);
    const ocx = cl.cx - cam[0];
    const ocy = cl.cy - cam[1];
    const ocz = cl.cz - cam[2];
    const tca = mq8(ocx) * dx + mq8(ocy) * dy + mq8(ocz) * dz;
    const inv_d2 = mq8(1.0) / (dx * dx + dy * dy + dz * dz);
    const dmin2 = mq8(ocx * ocx + ocy * ocy + ocz * ocz) - tca * tca * inv_d2;
    var a = mq8(1.0) - dmin2 * mq8(1.0 / (cl.r * cl.r));
    a = @select(f32, a < mq8(0.0), mq8(0.0), a);
    a = a * a;
    return a; // the caller packs the emission bits; t stays MISS
}

/// THE KERNEL — one row, eight rays, six words per lane. `dirs` are world
/// directions (the caller's pixel rays); `pix` are those same lanes' screen
/// pixel centres (x, y), which the TEXT arm tests the glyph cell against.
/// `out` is MQ_OUT_WORDS u32: for each lane, t bits | id | nx bits | ny bits
/// | nz bits | colour word.
pub fn mqKernel8(cl: *const MqRow, cam: [3]f32, dirs: [MQ_LANES][3]f32, pix: [MQ_LANES][2]f32, out: *[MQ_OUT_WORDS]u32) void {
    @setFloatMode(.strict);
    var dxs: [MQ_LANES]f32 = undefined;
    var dys: [MQ_LANES]f32 = undefined;
    var dzs: [MQ_LANES]f32 = undefined;
    var l: usize = 0;
    while (l < MQ_LANES) : (l += 1) {
        dxs[l] = dirs[l][0];
        dys[l] = dirs[l][1];
        dzs[l] = dirs[l][2];
    }
    mqKernel8SoA(cl, cam, dxs, dys, dzs, pix, out);
}

/// The same kernel with the eight rays already in lane order. The paint loop
/// builds those three vectors once a lane group, so the transpose above is
/// not repeated for every row of the group.
pub fn mqKernel8SoA(cl: *const MqRow, cam: [3]f32, dxv: VF8, dyv: VF8, dzv: VF8, pix: [MQ_LANES][2]f32, out: *[MQ_OUT_WORDS]u32) void {
    @setFloatMode(.strict);
    _ = pix; // this cart declares no glyph arm

    const dx_a: [MQ_LANES]f32 = dxv;
    const dy_a: [MQ_LANES]f32 = dyv;
    const dz_a: [MQ_LANES]f32 = dzv;

    var t: VF8 = mq8(MQ_MISS);
    // the colour word is PER LANE: a solid arm splats its row colour, the
    // glow arm carries that lane's emission
    var aux_v: VU8 = @splat(0);
    switch (@as(u8, cl.kind)) {
        0 => { // sphere
            t = mqArmSphere(cl, cam, dxv, dyv, dzv);
            aux_v = @splat(cl.rgba);
        },
        1 => { // glow
            t = mq8(MQ_MISS);
            const a = mqArmGlow(cl, cam, dxv, dyv, dzv);
            aux_v = @bitCast(a);
        },
        else => unreachable, // a kind byte outside the plan cannot be resident
    }

    // every miss lands on the ONE finite sentinel (a solver may return -inf;
    // the WGSL twin normalizes the same way)
    t = @select(f32, t > mq8(MQ_MISS), t, mq8(MQ_MISS));

    // the row's octahedral normal (the snorm16x2 pair in p3), decoded once
    // and rotated by the arm's own transform class
    const code_x: i16 = @bitCast(@as(u16, @intCast(@as(u32, @bitCast(cl.p3)) & 0xFFFF)));
    const code_y: i16 = @bitCast(@as(u16, @intCast((@as(u32, @bitCast(cl.p3)) >> 16) & 0xFFFF)));
    const nrm = mqOctaDecode(code_x, code_y);
    // a MESH row has no rotor: its q fields are the triangle's second edge, so
    // the face normal in p3 is already world space (rotating it would be the bug)
    const identity = @as(u8, cl.kind) == 5 or (cl.qx == 0.0 and cl.qy == 0.0 and cl.qz == 0.0);
    // the normal is the same in all eight lanes, so the rotation is one
    // scalar pass and three splats, not nine vector products
    var nx_s = nrm[0];
    var ny_s = nrm[1];
    var nz_s = nrm[2];
    if (!identity) {
        const m = mqRotorMatrix(cl.qx, cl.qy, cl.qz, cl.qw);
        const vx = nrm[0];
        const vy = nrm[1];
        const vz = nrm[2];
        nx_s = m[0] * vx + m[1] * vy + m[2] * vz;
        ny_s = m[3] * vx + m[4] * vy + m[5] * vz;
        nz_s = m[6] * vx + m[7] * vy + m[8] * vz;
    }
    const nx: VF8 = mq8(nx_s);
    const ny: VF8 = mq8(ny_s);
    const nz: VF8 = mq8(nz_s);

    // the map's frustum words are the same for all eight lanes of this row:
    // read them once, not once a lane
    const shp = mqShadowPre();
    // an inline lane loop keeps the eight lanes in registers: a runtime index
    // into a vector forces the whole vector to memory first
    inline for (0..MQ_LANES) |lane| {
        const b = lane * MQ_WORDS_PER_LANE;
        out[b + 0] = @bitCast(t[lane]);
        out[b + 1] = @as(u32, cl.token);
        out[b + 2] = @bitCast(nx[lane]);
        out[b + 3] = @bitCast(ny[lane]);
        out[b + 4] = @bitCast(nz[lane]);
        out[b + 5] = aux_v[lane];
        // Q19: the sun's shadow — this lane's hit point, 1.0 on a miss
        const hit = t[lane];
        const vis: f32 = if (hit == MQ_MISS) 1.0 else mqShadowVisPre(shp, cam[0] + dx_a[lane] * hit, cam[1] + dy_a[lane] * hit, cam[2] + dz_a[lane] * hit);
        out[b + 6] = @bitCast(vis);
    }
}
