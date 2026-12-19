const std = @import("std");

// Modern-only Mosaic kernel (specialized by emitted primitive kinds).
// Undeclared kind arms and their helpers are not emitted; the legacy SDF
// plane is dead because every declared kind has a modern arm.
pub const MOSAIC_S_NEAR: f32 = 0.5;
pub const MOSAIC_S_FAR: f32 = 50.0;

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

/// The z-slab'd quadric kinds (cylinder/cone/paraboloid/hyperboloid):
/// build the slab interval per lane (the scalar zSlab's rcp form, with
/// the dz==0 axis-parallel case select-sanitized — no NaN), then
/// solidTraceVec.

/// The box: the scalar 3-slab with per-axis reciprocals, the d==0
/// axis-parallel case select-sanitized (inside -> no clip, outside ->
/// miss), then the solidPick near/far rule.
/// The vectorized quadInside + solidPick, fused, per lane — the scalar
/// law verbatim (two branches for A<0, always-inside for A<0 & no
/// roots, the linear half-line for A==0). slab_lo/slab_hi are VALUES
/// (pass +-inf for the ellipsoid's no-slab case). Returns the visible t
/// or -inf (miss).

/// The z-slab'd quadric kinds (cylinder/cone/paraboloid/hyperboloid):
/// build the slab interval per lane (the scalar zSlab's rcp form, with
/// the dz==0 axis-parallel case select-sanitized — no NaN), then
/// solidTraceVec.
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
    const oin = (lz >= v0) & (lz <= v1);
    const slo = @select(f32, din & oin, NEG_INF, lo);
    const shi = @select(f32, din & oin, POS_INF, hi);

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
    const c_ok = a_ok & (c_lo <= c_hi);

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
    const entry = (~behind) & (t_in > NEAR) & (t_in <= FAR);
    const exit = (~behind) & (~entry) & (t_out <= FAR);
    const t = @select(f32, t_in > NEAR, t_in, t_out);
    return @select(f32, valid & (~behind) & (entry | exit), t, NEG_INF);
}

/// Render one tile with the 8-lane pixel batcher. BIT-IDENTICAL to
/// renderTile (G7); the list walk, glow order and first-wins tie-break
/// are the scalar contract verbatim.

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
        const oin = (o >= -one) & (o <= one);
        miss = miss | (din & (~oin));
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
        const oin = (o >= -one) & (o <= one);
        miss = miss | (din & (~oin));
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
        const oin = (o >= -one) & (o <= one);
        miss = miss | (din & (~oin));
        const rcp = vsplat(1.0) / d;
        const ta = @select(f32, din, NEG_INF, (vsplat(-1.0) - o) * rcp);
        const tb = @select(f32, din, POS_INF, (one - o) * rcp);
        lo = @max(lo, @min(ta, tb));
        hi = @min(hi, @max(ta, tb));
    }
    const overlap = (lo <= hi) & (~miss);
    const behind = hi <= NEAR;
    const entry = (~behind) & (lo > NEAR) & (lo <= FAR);
    const exit = (~behind) & (~entry) & (hi <= FAR);
    const t = @select(f32, lo > NEAR, lo, hi);
    return @select(f32, overlap & (~behind) & (entry | exit), t, NEG_INF);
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
    .{ .kind = 4, .name = "capsule", .transform = .yaw },
    .{ .kind = 2, .name = "box", .transform = .rotor3d },
    .{ .kind = 5, .name = "mesh", .transform = .rotor3d },
    .{ .kind = 6, .name = "glyph", .transform = .translate },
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

/// CAPSULE — axisymmetric, so the arm is `yaw`: the 2x2 heading form built
/// from qz/qw (cos = 1 - 2qz^2, sin = 2 qz qw) rotates the ray into the
/// body frame. No matrix, no fourth row: the z axis is the capsule's own
/// axis and yaw cannot move it. The solve is the module's capsule arm.
fn mqArmCapsule(cl: *const MqRow, cam: [3]f32, dx: VF8, dy: VF8, dz: VF8) VF8 {
    @setFloatMode(.strict);
    const nx = cam[0] - cl.cx;
    const ny = cam[1] - cl.cy;
    const nz = cam[2] - cl.cz;
    const c = 1.0 - 2.0 * (cl.qz * cl.qz);
    const s = 2.0 * (cl.qz * cl.qw);
    // the prep matrix's own convention (r0y = +sin, r1x = -sin): the
    // transpose of the textbook yaw, so the arm rotates the ray to the
    // SAME local frame the legacy prep did. The local ORIGIN does not depend
    // on the ray, so it is one scalar pass for the eight lanes.
    const lx = nx * c + ny * s;
    const ly = -nx * s + ny * c;
    const lz = nz;
    const ldx = dx * mq8(c) + dy * mq8(s);
    const ldy = -dx * mq8(s) + dy * mq8(c);
    const ldz = dz;
    const t = capsuleTraceVec(1.0 / (cl.r * cl.r), cl.p0, cl.p1, mq8(lx), mq8(ly), mq8(lz), ldx, ldy, ldz);
    // the capsule's bound is its own: the far end's far pole
    // (max|z| + r) — the row's r is the body radius, not the extent
    const bound = @max(@abs(cl.p0), @abs(cl.p1)) + cl.r;
    const alive = mqConeAlive(cl.cx, cl.cy, cl.cz, bound, cam, dx, dy, dz);
    return @select(f32, alive, t, mq8(MQ_MISS));
}

/// R5: bit 1 of a row's flags marks a rotor that is EXACTLY (0, 0, 0, 1).
/// Bit 0 is the emissive hint (see the row's own note), so the identity rotor
/// takes the next bit. It is set when the row is written and tested as a bit:
/// no float compare, so a -0.0 or a NaN can never be mistaken for the identity.
pub const MQ_FLAG_IDENT_ROTOR: u8 = 2;

/// BOX — three distinct axes, so the arm is `rotor3d`: the unit rotor's
/// nine matrix entries (the prep law, verbatim) rotate the ray into the
/// body frame; the solve is the module's 3-slab box arm (no roots at all).
///
/// R5: a row whose rotor is the identity needs NO matrix. The nine-entry
/// product is then the identity to the last bit — `1*x + 0*y + 0*z` is `x` for
/// every finite x — so the body frame IS the world frame and this arm passes
/// the world ray straight through. The general path stays for a rotated box:
/// a later scene will have one, and the flag says which path to take.
fn mqArmBox(cl: *const MqRow, cam: [3]f32, dx: VF8, dy: VF8, dz: VF8) VF8 {
    @setFloatMode(.strict);
    const nx = cam[0] - cl.cx;
    const ny = cam[1] - cl.cy;
    const nz = cam[2] - cl.cz;
    var lx: f32 = nx;
    var ly: f32 = ny;
    var lz: f32 = nz;
    var ldx: VF8 = dx;
    var ldy: VF8 = dy;
    var ldz: VF8 = dz;
    if ((cl.flags & MQ_FLAG_IDENT_ROTOR) == 0) {
        const m = mqRotorMatrix(cl.qx, cl.qy, cl.qz, cl.qw);
        // the local ORIGIN does not depend on the ray: one scalar pass for the
        // eight lanes, then three splats
        lx = m[0] * nx + m[1] * ny + m[2] * nz;
        ly = m[3] * nx + m[4] * ny + m[5] * nz;
        lz = m[6] * nx + m[7] * ny + m[8] * nz;
        ldx = mq8(m[0]) * dx + mq8(m[1]) * dy + mq8(m[2]) * dz;
        ldy = mq8(m[3]) * dx + mq8(m[4]) * dy + mq8(m[5]) * dz;
        ldz = mq8(m[6]) * dx + mq8(m[7]) * dy + mq8(m[8]) * dz;
    }
    const t = boxTraceVec(cl.p0, cl.p1, cl.p2, mq8(lx), mq8(ly), mq8(lz), ldx, ldy, ldz);
    const alive = mqConeAlive(cl.cx, cl.cy, cl.cz, cl.r, cam, dx, dy, dz);
    return @select(f32, alive, t, mq8(MQ_MISS));
}

/// MESH — ONE TRIANGLE PER ROW, in world space. The row carries the mesh's
/// own triangle (three vertices per triangle, transformed once when the row
/// is written):
///   cx,cy,cz = v0              p0,p1,p2 = e1 = v1 - v0
///   qx,qy,qz = e2 = v2 - v0    p3 = the octa16x2 FACE normal
///   r        = max(|e1|,|e2|)  — the bound around v0, used ONLY by the cone
///              reject. The bound is never drawn; that was the bug.
/// The solve is the two-sided Moller-Trumbore the rays already feed, in
/// mul/add/sub and ONE divide (both twins divide, so the bits match).
fn mqArmMesh(cl: *const MqRow, cam: [3]f32, dx: VF8, dy: VF8, dz: VF8) VF8 {
    @setFloatMode(.strict);
    const e1x = mq8(cl.p0);
    const e1y = mq8(cl.p1);
    const e1z = mq8(cl.p2);
    const e2x = mq8(cl.qx);
    const e2y = mq8(cl.qy);
    const e2z = mq8(cl.qz);
    const tx = mq8(cam[0] - cl.cx);
    const ty = mq8(cam[1] - cl.cy);
    const tz = mq8(cam[2] - cl.cz);
    // pvec = dir x e2, det = e1 . pvec
    const px = dy * e2z - dz * e2y;
    const py = dz * e2x - dx * e2z;
    const pz = dx * e2y - dy * e2x;
    const det = e1x * px + e1y * py + e1z * pz;
    // qvec = tvec x e1
    const qx2 = ty * e1z - tz * e1y;
    const qy2 = tz * e1x - tx * e1z;
    const qz2 = tx * e1y - ty * e1x;
    // both sides of the triangle: u, v and t share the 1/det, so the inside
    // test is sign-agnostic and t > NEAR still means "in front of the eye"
    const u = (tx * px + ty * py + tz * pz) / det;
    const v = (dx * qx2 + dy * qy2 + dz * qz2) / det;
    const th = (e2x * qx2 + e2y * qy2 + e2z * qz2) / det;
    const inside = (det != mq8(0.0)) & (u >= mq8(0.0)) & (v >= mq8(0.0)) &
        (u + v <= mq8(1.0)) & (th > mq8(MQ_NEAR)) & (th <= mq8(MQ_FAR));
    const alive = mqConeAlive(cl.cx, cl.cy, cl.cz, cl.r, cam, dx, dy, dz);
    return @select(f32, inside & alive, th, mq8(MQ_MISS));
}

/// TEXT: the lane's own pixel against ONE 5x7 glyph cell. The glyph bits are
/// the row's p0 (bits 0..31) and p1's low three bits (32..34); bit i set
/// means column i%5 of row i/5 is ink. The FONT is the engine's one table
/// (engine.zig's glyph5x7): the caller looks the glyph up, the kernel tests
/// the bits. Screen space — no ray, no cone, no tile clamp. The result is a
/// hit at MQ_TEXT_T (a tiny positive t, in FRONT of MQ_NEAR, so the HUD wins
/// the winner law) or the one finite miss sentinel.
pub fn mqTextLane(cl: *const MqRow, px: f32, py: f32) f32 {{
    @setFloatMode(.strict);
    if (!(cl.cz > 0.0)) return MQ_MISS;
    const inv = 1.0 / cl.cz;
    const fx = (px - cl.cx) * inv;
    const fy = (py - cl.cy) * inv;
    if (!(fx >= 0.0) or !(fx < 5.0) or !(fy >= 0.0) or !(fy < 7.0)) return MQ_MISS;
    const col: u32 = @intFromFloat(fx);
    const row: u32 = @intFromFloat(fy);
    const i: u32 = row * 5 + col;
    const lo: u32 = @as(u32, @bitCast(cl.p0));
    const hi: u32 = @as(u32, @bitCast(cl.p1)) & 0x7;
    const on: u32 = if (i < 32) (lo >> @intCast(i)) & 1 else (hi >> @intCast(i - 32)) & 1;
    return if (on != 0) MQ_TEXT_T else MQ_MISS;
}}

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
        4 => { // capsule
            t = mqArmCapsule(cl, cam, dxv, dyv, dzv);
            aux_v = @splat(cl.rgba);
        },
        2 => { // box
            t = mqArmBox(cl, cam, dxv, dyv, dzv);
            aux_v = @splat(cl.rgba);
        },
        5 => { // mesh
            t = mqArmMesh(cl, cam, dxv, dyv, dzv);
            aux_v = @splat(cl.rgba);
        },
        6 => { // text: the lane's pixel, not its ray
            var tl: [MQ_LANES]f32 = undefined;
            var ti: usize = 0;
            while (ti < MQ_LANES) : (ti += 1) tl[ti] = mqTextLane(cl, pix[ti][0], pix[ti][1]);
            t = tl;
            aux_v = @splat(cl.rgba);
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
