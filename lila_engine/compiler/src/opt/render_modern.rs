//! render_modern.rs — opt::render SLICE 1: THE MODERN MOSAIC KERNEL.
//!
//! The v1 emitter (render_emit.rs) stamps the analytic ABI-8 drop-in: the
//! SoA table, the per-kind trace, the bins and the style epilogue. This
//! module adds the SECOND surface the modern Mosaic run needs — the kernel
//! that reads the 64-byte OutArena `drawq` rows directly (spec
//! [[drawq_row]] row64), not the ColdRow table:
//!
//!   * one specialized arm per declared kind: sphere, glow, capsule, box,
//!     mesh (the meshlet arm decodes the spec's 10-byte [[meshlet_row]]),
//!   * the transform is specialized per kind by its own symmetry —
//!     isotropic bodies (sphere, glow) get `translate`, an axisymmetric
//!     body (capsule) gets `yaw`, a body with three distinct axes (box,
//!     mesh) gets `rotor3d`. A 4x4 matrix is emitted ONLY where an arm
//!     needs it (mesh + rotor3d); every other arm rotates the ray with the
//!     same formula's folded form, and the translate arm has no rotation
//!     term at all,
//!   * octahedral snorm16x2 normals decoded once per row,
//!   * row/column `[x0, x1] x [y0, y1]` tile clamping,
//!   * a tangent-cone cull driven by `mqFastRsqrtFma` (one bit estimate plus
//!     two mul/add Newton steps — historical name, not a fused FMA, so Zig
//!     and WGSL stay bit-equal).
//!
//! THE SAME KERNEL IS EMITTED TWICE: `@Vector(8, f32)` Zig (8 rays in
//! flight) and scalar WGSL (8 lanes unrolled in a loop). Both write the
//! same words: 6 u32 per lane — the t BITS, the id, the three normal BITS
//! and the colour/emission word. The gate (scripts/test_opt_render_modern.sh,
//! RG10) runs both on the same cases and compares the bytes; the WSGSL file
//! is naga-validated by the compiler like every other emitted kernel.
//!
//! WHAT THIS SECTION IS NOT: it never replaces the legacy trace. The legacy
//! geometry plane is emitted unchanged (RG1 re-checks it against the
//! pre-change artifact).
//!
//! THE MESH ARM DRAWS TRIANGLES (this slice). A mesh row is ONE TRIANGLE of
//! a meshlet, in world space: the caller walks the mesh's own vertex list
//! (three vertices per triangle) and writes one row per triangle. The row's
//! `r` is the triangle's bound and it is used ONLY by the cone reject — the
//! bound is never drawn. Before this slice the arm solved that bound as a
//! sphere, so every mesh drew as a ball and no arm needed a matrix; the 4x4
//! is gone with it.

use crate::opt::render::RenderManifest;
use crate::opt::render_analyze::{transform_class_for, TransformClass};

/// One emitted arm: the row kind, the transform class the arm specializes
/// to, and whether the arm materializes a 4x4 matrix.
#[derive(Debug, Clone, PartialEq)]
pub struct ModernArm {
    pub kind: &'static str,
    /// the [[drawq_kind]] wire id (sphere 0, glow 1, box 2, capsule 4, mesh 5)
    pub id: u8,
    pub transform: TransformClass,
}

/// The derived modern plan — pure function of the manifest's declared kinds.
#[derive(Debug, Clone, PartialEq)]
pub struct ModernPlan {
    pub arms: Vec<ModernArm>,
    /// the tile edge the clamp runs against (the manifest's tile)
    pub tile: u32,
}

impl ModernPlan {
    pub fn has(&self, kind: &str) -> bool {
        self.arms.iter().any(|a| a.kind == kind)
    }
    pub fn arm(&self, kind: &str) -> Option<&ModernArm> {
        self.arms.iter().find(|a| a.kind == kind)
    }
}

/// The arm order the emitter stamps (declaration order is the manifest's;
/// this is the canonical vocabulary order, so two carts with the same kinds
/// in a different order emit the same arms in the same order).
const ARM_ORDER: [(&str, u8); 6] = [
    ("sphere", 0),
    ("glow", 1),
    ("capsule", 4),
    ("box", 2),
    ("mesh", 5),
    // v95: the HUD's text arm — one 5x7 glyph cell per row, screen space
    ("glyph", 6),
];

/// Derive the modern plan. A kind the manifest does not declare gets no
/// arm — the kernel's `else` is `unreachable` (a foreign kind byte can
/// never be resident: the table is the manifest's own).
pub fn plan_modern(m: &RenderManifest) -> ModernPlan {
    let mut arms: Vec<ModernArm> = Vec::with_capacity(6);
    for (name, id) in ARM_ORDER {
        if !m.kinds.iter().any(|k| k.name() == name) {
            continue;
        }
        let transform = transform_class_for(name, None);
        // A mesh row carries WORLD-space triangle corners, so no arm needs a
        // 4x4 any more (the mesh arm used to place a local bound through it).
        arms.push(ModernArm { kind: name, id, transform });
    }
    ModernPlan { arms, tile: m.tile }
}

fn tword(t: TransformClass) -> &'static str {
    match t {
        TransformClass::Translate => "translate",
        TransformClass::Yaw => "yaw",
        TransformClass::Rotor3d => "rotor3d",
    }
}

fn f32w(x: f32) -> String {
    if x == x.trunc() && x.abs() < 1e16 {
        format!("{:.1}", x)
    } else {
        let s = format!("{}", x);
        if s.contains('.') {
            s
        } else {
            format!("{}.0", s)
        }
    }
}

// ---------------------------------------------------------------------------
// the Zig twin
// ---------------------------------------------------------------------------

/// The Zig side of the modern section: the 64-byte row, the eight-lane
/// kernel, and one arm function per declared kind.
pub fn emit_modern_zig(m: &RenderManifest, p: &ModernPlan) -> String {
    let mut s = String::with_capacity(12 * 1024);
    let arm_list = p
        .arms
        .iter()
        .map(|a| {
            format!(
                "    .{{ .kind = {}, .name = \"{}\", .transform = .{} }},",
                a.id,
                a.kind,
                tword(a.transform)
            )
        })
        .collect::<Vec<_>>()
        .join("\n");
    s.push_str(&format!(
        r#"
// ============================================================================
// MODERN MOSAIC KERNEL (opt::render slice 1) — the 64 B drawq row plane
// ============================================================================
// The rows below ARE the OutArena drawq rows (spec [[drawq_row]] row64):
// 64 B, kind byte at 22, identity quat at 24..40, four param words at
// 40..56. One specialized arm per declared kind; the transform is folded
// per arm ({{translate}} = no rotation term, {{yaw}} = the 2x2 heading form,
// {{rotor3d}} = the full unit-rotor sandwich). The MESH arm reads one
// TRIANGLE per row in world space and needs no transform at all; its bound
// radius only feeds the cone reject.
//
// The kernel is 8 rays in flight (Zig @Vector(8, f32)); the WGSL twin below
// runs the same 8 lanes one by one. Both write 6 u32 per lane, so the two
// can be compared BIT FOR BIT (RG10): t bits, id, n bits x3, colour word.
pub const MQ_LANES: usize = 8;
pub const MQ_ROW_BYTES: usize = 64;
pub const MQ_TILE: u32 = {tile};
pub const MQ_NEAR: f32 = 0.5;
pub const MQ_FAR: f32 = 50.0;
pub const MQ_MISS: f32 = -3.0e38; // the tree's finite miss marker (WGSL cannot spell -inf in a constant)
pub const MQ_MESH_STEP: f32 = 0.25;
/// v95: a text cell's hit depth. It is positive (the caller's winner law is
/// `t > 0`) and in FRONT of MQ_NEAR, so the HUD wins over every world row.
pub const MQ_TEXT_T: f32 = 0.25;

/// The transform each arm specializes to (derived from the kind's own
/// symmetry, render_analyze::transform_class_for).
pub const MqTransform = enum(u8) {{ translate = 0, yaw = 1, rotor3d = 2 }};

pub const MqArm = struct {{ kind: u8, name: []const u8, transform: MqTransform }};
pub const MQ_ARMS = [_]MqArm{{
{arm_list}
}};

/// The 64-byte row (the spec's [[drawq_row]] row64, byte for byte).
pub const MqRow = extern struct {{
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
}};

comptime {{
    if (@sizeOf(MqRow) != MQ_ROW_BYTES) @compileError("modern: MqRow must stay 64 B ([[drawq_row]] row64)");
    if (@offsetOf(MqRow, "kind") != 22) @compileError("modern: MqRow.kind must sit at offset 22");
    if (@offsetOf(MqRow, "qx") != 24) @compileError("modern: MqRow.qx must sit at offset 24");
}}

pub const VF8 = @Vector(MQ_LANES, f32);
pub const VB8 = @Vector(MQ_LANES, bool);
pub const VU8 = @Vector(MQ_LANES, u32);

inline fn mq8(x: f32) VF8 {{
    return @splat(x);
}}

pub const MqVec3 = struct {{ x: VF8, y: VF8, z: VF8 }};

/// The tile-clamp result: an inclusive span plus its count (0 = empty).
pub const MqSpan = struct {{ lo: u32, hi: u32, n: u32 }};

/// Row/column tile clamping: turn an inclusive span that may leave the
/// grid into the addressable one. The only arithmetic is integer
/// min/max — the same law in the WGSL twin.
pub fn mqTileClamp(v0: i32, v1: i32, n: u32) MqSpan {{
    if (n == 0 or v1 < v0) return .{{ .lo = 0, .hi = 0, .n = 0 }};
    const top: i32 = @intCast(n - 1);
    if (v0 > top or v1 < 0) return .{{ .lo = 0, .hi = 0, .n = 0 }};
    const lo = @max(v0, 0);
    const hi = @min(v1, top);
    if (hi < lo) return .{{ .lo = 0, .hi = 0, .n = 0 }};
    return .{{ .lo = @intCast(lo), .hi = @intCast(hi), .n = @intCast(hi - lo + 1) }};
}}

pub fn mqTileClampCol(x0: i32, x1: i32, ntx: u32) MqSpan {{
    return mqTileClamp(x0, x1, ntx);
}}

pub fn mqTileClampRow(y0: i32, y1: i32, nty: u32) MqSpan {{
    return mqTileClamp(y0, y1, nty);
}}

/// 1/sqrt(x) lane-wise: one bit estimate + two Newton steps. The steps are
/// written as mul/add (not a fused op) because WGSL has no bit-stable fma,
/// and byte parity with the WGSL twin is the stronger law here.
pub fn mqFastRsqrtFma(x: VF8) VF8 {{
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
}}

/// 1/sqrt(x) for ONE scalar: the same bit estimate and the same two Newton
/// steps as mqFastRsqrtFma, so a value hoisted out of the eight lanes is
/// bit-identical to the lane-wise one it replaces.
inline fn mqFastRsqrt1(x: f32) f32 {{
    @setFloatMode(.strict);
    var i: u32 = @bitCast(x);
    i = 0x5f3759df - (i >> 1);
    var y: f32 = @bitCast(i);
    y = y * (1.5 + (-0.5) * x * y * y);
    y = y * (1.5 + (-0.5) * x * y * y);
    return y;
}}

/// The octahedral snorm16x2 decode (the spec's 2-byte normal). The two
/// codes are the row's p0 low/high half-words.
pub fn mqOctaDecode(sx: i16, sy: i16) [3]f32 {{
    @setFloatMode(.strict);
    const sc: f32 = 1.0 / 32767.0;
    var fx = std.math.clamp(@as(f32, @floatFromInt(sx)) * sc, -1.0, 1.0);
    var fy = std.math.clamp(@as(f32, @floatFromInt(sy)) * sc, -1.0, 1.0);
    const z = 1.0 - (@abs(fx) + @abs(fy));
    if (z < 0.0) {{
        const ox = fx;
        fx = (1.0 - @abs(fy)) * (if (ox < 0.0) -@as(f32, 1.0) else 1.0);
        fy = (1.0 - @abs(ox)) * (if (fy < 0.0) -@as(f32, 1.0) else 1.0);
    }}
    const len = @sqrt(fx * fx + fy * fy + z * z);
    if (!(len > 0.0)) return .{{ 0.0, 0.0, 1.0 }};
    return .{{ fx / len, fy / len, z / len }};
}}

/// The rotation matrix, EXACTLY the prep law (r0x..r2z, row-major) — the
/// legacy prepFrame builds these nine expressions and the arms reuse them,
/// so the modern arm rotates the ray to the same bits the legacy trace did.
pub fn mqRotorMatrix(qx: f32, qy: f32, qz: f32, qw: f32) [9]f32 {{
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
    return .{{
        1.0 - 2.0 * (yy + zz), 2.0 * (xy + wz), 2.0 * (xz - wy),
        2.0 * (xy - wz), 1.0 - 2.0 * (xx + zz), 2.0 * (yz + wx),
        2.0 * (xz + wy), 2.0 * (yz - wx), 1.0 - 2.0 * (xx + yy),
    }};
}}
"#,
        tile = p.tile,
        arm_list = arm_list,
    ));

    // the 4x4 is GONE: a mesh row carries world-space triangle corners, so
    // no arm needs a matrix any more (see the header).

    s.push_str(
        r#"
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

"#,
    );

    // ---- the per-kind arms (only the declared ones) ----
    let sphere = p.arm("sphere").is_some();
    let glow = p.arm("glow").is_some();
    let capsule = p.arm("capsule").is_some();
    let boxk = p.arm("box").is_some();
    let mesh = p.arm("mesh").is_some();
    let text = p.arm("glyph").is_some();

    s.push_str("\n// ---------------- the arms (one per declared kind) ----------------\n");

    if sphere {
        s.push_str(
            r#"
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
"#,
        );
    }
    if glow {
        s.push_str(
            r#"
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
"#,
        );
    }
    if capsule {
        s.push_str(
            r#"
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
"#,
        );
    }
    if boxk {
        s.push_str(
            r#"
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
"#,
        );
    }
    if mesh {
        s.push_str(
            r#"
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
"#,
        );
    }

    if text {
        s.push_str(
            r#"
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
"#,
        );
    }

    // ---- the kernel ----
    let mut arms = String::new();
    if sphere {
        arms.push_str(
            "        0 => { // sphere\n            t = mqArmSphere(cl, cam, dxv, dyv, dzv);\n            aux_v = @splat(cl.rgba);\n        },\n",
        );
    }
    if glow {
        arms.push_str(
            "        1 => { // glow\n            t = mq8(MQ_MISS);\n            const a = mqArmGlow(cl, cam, dxv, dyv, dzv);\n            aux_v = @bitCast(a);\n        },\n",
        );
    }
    if capsule {
        arms.push_str(
            "        4 => { // capsule\n            t = mqArmCapsule(cl, cam, dxv, dyv, dzv);\n            aux_v = @splat(cl.rgba);\n        },\n",
        );
    }
    if boxk {
        arms.push_str(
            "        2 => { // box\n            t = mqArmBox(cl, cam, dxv, dyv, dzv);\n            aux_v = @splat(cl.rgba);\n        },\n",
        );
    }
    if mesh {
        arms.push_str(
            "        5 => { // mesh\n            t = mqArmMesh(cl, cam, dxv, dyv, dzv);\n            aux_v = @splat(cl.rgba);\n        },\n",
        );
    }
    if text {
        arms.push_str(
            "        6 => { // text: the lane's pixel, not its ray\n            var tl: [MQ_LANES]f32 = undefined;\n            var ti: usize = 0;\n            while (ti < MQ_LANES) : (ti += 1) tl[ti] = mqTextLane(cl, pix[ti][0], pix[ti][1]);\n            t = tl;\n            aux_v = @splat(cl.rgba);\n        },\n",
        );
    }

    s.push_str(&format!(
        r#"
/// THE KERNEL — one row, eight rays, six words per lane. `dirs` are world
/// directions (the caller's pixel rays); `pix` are those same lanes' screen
/// pixel centres (x, y), which the TEXT arm tests the glyph cell against.
/// `out` is MQ_OUT_WORDS u32: for each lane, t bits | id | nx bits | ny bits
/// | nz bits | colour word.
pub fn mqKernel8(cl: *const MqRow, cam: [3]f32, dirs: [MQ_LANES][3]f32, pix: [MQ_LANES][2]f32, out: *[MQ_OUT_WORDS]u32) void {{
    @setFloatMode(.strict);
    var dxs: [MQ_LANES]f32 = undefined;
    var dys: [MQ_LANES]f32 = undefined;
    var dzs: [MQ_LANES]f32 = undefined;
    var l: usize = 0;
    while (l < MQ_LANES) : (l += 1) {{
        dxs[l] = dirs[l][0];
        dys[l] = dirs[l][1];
        dzs[l] = dirs[l][2];
    }}
    mqKernel8SoA(cl, cam, dxs, dys, dzs, pix, out);
}}

/// The same kernel with the eight rays already in lane order. The paint loop
/// builds those three vectors once a lane group, so the transpose above is
/// not repeated for every row of the group.
pub fn mqKernel8SoA(cl: *const MqRow, cam: [3]f32, dxv: VF8, dyv: VF8, dzv: VF8, pix: [MQ_LANES][2]f32, out: *[MQ_OUT_WORDS]u32) void {{
    @setFloatMode(.strict);
{pix_discard}
    const dx_a: [MQ_LANES]f32 = dxv;
    const dy_a: [MQ_LANES]f32 = dyv;
    const dz_a: [MQ_LANES]f32 = dzv;

    var t: VF8 = mq8(MQ_MISS);
    // the colour word is PER LANE: a solid arm splats its row colour, the
    // glow arm carries that lane's emission
    var aux_v: VU8 = @splat(0);
    switch (@as(u8, cl.kind)) {{
{arms}        else => unreachable, // a kind byte outside the plan cannot be resident
    }}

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
    if (!identity) {{
        const m = mqRotorMatrix(cl.qx, cl.qy, cl.qz, cl.qw);
        const vx = nrm[0];
        const vy = nrm[1];
        const vz = nrm[2];
        nx_s = m[0] * vx + m[1] * vy + m[2] * vz;
        ny_s = m[3] * vx + m[4] * vy + m[5] * vz;
        nz_s = m[6] * vx + m[7] * vy + m[8] * vz;
    }}
    const nx: VF8 = mq8(nx_s);
    const ny: VF8 = mq8(ny_s);
    const nz: VF8 = mq8(nz_s);

    // the map's frustum words are the same for all eight lanes of this row:
    // read them once, not once a lane
    const shp = mqShadowPre();
    // an inline lane loop keeps the eight lanes in registers: a runtime index
    // into a vector forces the whole vector to memory first
    inline for (0..MQ_LANES) |lane| {{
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
    }}
}}
"#,
        arms = arms,
        // a cart with no glyph arm never reads the lane pixels; Zig rejects
        // an unused parameter, so the emitted kernel discards it by name
        pix_discard = if text { "" } else { "    _ = pix; // this cart declares no glyph arm\n" }
    ));
    prune_zig_paths(s, p)
}

/// Automatic Mosaic kernel specialization: drop helper paths that only the
/// dropped primitive arms could call. Soundness: the emitted kernel dispatch
/// only calls an arm for a kind byte present in `MQ_ARMS` (the manifest is
/// the contract); an undeclared kind is `unreachable`. Therefore the
/// meshlet decoder is dead when no `mesh` arm exists, and the mesh arm's
/// bounding-sphere pick is dead when no sphere/glow arm exists.
fn prune_zig_paths(mut s: String, p: &ModernPlan) -> String {
    let strip = |s: &mut String, start: &str, end: &str| {
        if let (Some(a), Some(b)) = (s.find(start), s.find(end)) {
            if a < b {
                s.replace_range(a..b, "");
            }
        }
    };
    if !p.has("mesh") {
        strip(&mut s, "/// The spec's 10-byte [[meshlet_row]] m10", "/// The tangent-cone cull:");
    }
    if !(p.has("sphere") || p.has("glow")) {
        strip(&mut s, "/// The near/far entry pick for a bounding-sphere solve (the mesh arm).", "/// One lane's packed result:");
    }
    s
}

// ---------------------------------------------------------------------------
// the WGSL twin
// ---------------------------------------------------------------------------

/// The WGSL side: the same arms, the same 8 lanes, one case per invocation.
/// The cases buffer is the Zig probe's own file format, so a byte compare of
/// the two output buffers IS the parity proof.
pub fn emit_modern_wgsl(_m: &RenderManifest, p: &ModernPlan) -> String {
    let sphere = p.arm("sphere").is_some();
    let glow = p.arm("glow").is_some();
    let capsule = p.arm("capsule").is_some();
    let boxk = p.arm("box").is_some();
    let mesh = p.arm("mesh").is_some();
    let text = p.arm("glyph").is_some();

    let arm_list = p
        .arms
        .iter()
        .map(|a| {
            format!(
                "//   {} -> {} (kind {})",
                a.kind,
                tword(a.transform),
                a.id
            )
        })
        .collect::<Vec<_>>()
        .join("\n");

    let mut s = String::with_capacity(14 * 1024);
    s.push_str(&format!(
        r#"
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
{arm_list}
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

struct MqQuad {{
    has: bool,
    t0: f32,
    t1: f32,
}}

/// 1/sqrt(x): one bit estimate + two Newton steps. The steps are written as
/// mul/add, NOT a fused op: WGSL has no bit-stable fma, and byte parity with
/// the Zig twin is the stronger law.
fn mqFastRsqrtFma(x: f32) -> f32 {{
    var i: u32 = bitcast<u32>(x);
    i = 0x5f3759dfu - (i >> 1u);
    var y: f32 = bitcast<f32>(i);
    y = y * (1.5 + (-0.5) * x * y * y);
    y = y * (1.5 + (-0.5) * x * y * y);
    return y;
}}

/// The stable quadratic, exactly the Zig solveQuadVec's scalar law.
fn mqSolveQuad(a: f32, h: f32, c: f32) -> MqQuad {{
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
}}

/// Row/column tile clamping — the same integer law as mqTileClamp.
fn mqTileClamp(v0: i32, v1: i32, n: u32) -> vec3<u32> {{
    if (n == 0u || v1 < v0) {{ return vec3<u32>(0u, 0u, 0u); }}
    let top: i32 = i32(n - 1u);
    if (v0 > top || v1 < 0) {{ return vec3<u32>(0u, 0u, 0u); }}
    let lo = max(v0, 0);
    let hi = min(v1, top);
    if (hi < lo) {{ return vec3<u32>(0u, 0u, 0u); }}
    return vec3<u32>(u32(lo), u32(hi), u32(hi - lo + 1));
}}

fn mqTileClampCol(x0: i32, x1: i32, ntx: u32) -> vec3<u32> {{
    return mqTileClamp(x0, x1, ntx);
}}

fn mqTileClampRow(y0: i32, y1: i32, nty: u32) -> vec3<u32> {{
    return mqTileClamp(y0, y1, nty);
}}

fn mqOctaDecodeX(sx: i32) -> f32 {{
    return clamp(f32(sx) * (1.0 / 32767.0), -1.0, 1.0);
}}

/// The octahedral snorm16x2 decode (WGSL has no tuples: fix both components,
/// then read the vec3 back).
fn mqOctaFix(fx0: f32, fy0: f32) -> vec3<f32> {{
    var fx = fx0;
    var fy = fy0;
    let z = 1.0 - (abs(fx) + abs(fy));
    if (z < 0.0) {{
        let ox = fx;
        let sxf = select(1.0, -1.0, ox < 0.0);
        let syf = select(1.0, -1.0, fy < 0.0);
        fx = (1.0 - abs(fy)) * sxf;
        fy = (1.0 - abs(ox)) * syf;
    }}
    let len = sqrt(fx * fx + fy * fy + z * z);
    if (!(len > 0.0)) {{ return vec3<f32>(0.0, 0.0, 1.0); }}
    return vec3<f32>(fx / len, fy / len, z / len);
}}

/// The rotation matrix — the prep law's nine expressions (column-major in
/// WGSL; m[col][row] is the Zig array's m[row*3+col]).
fn mqRotorMatrix(qx: f32, qy: f32, qz: f32, qw: f32) -> mat3x3<f32> {{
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
}}

/// The tangent-cone cull (mqFastRsqrtFma drives sin(theta)).
fn mqConeAlive(cx: f32, cy: f32, cz: f32, r: f32, camx: f32, camy: f32, camz: f32, dx: f32, dy: f32, dz: f32) -> bool {{
    let lx = cx - camx;
    let ly = cy - camy;
    let lz = cz - camz;
    let d2 = lx * lx + ly * ly + lz * lz;
    if (!(d2 > 0.0)) {{ return true; }}
    let inv_d = mqFastRsqrtFma(d2);
    let inv_r = mqFastRsqrtFma(dx * dx + dy * dy + dz * dz);
    let cos_phi = (dx * lx + dy * ly + dz * lz) * inv_d * inv_r;
    let cos_t = 1.0 - r * inv_d;
    let inside = (r * r) >= d2;
    return (cos_phi >= cos_t) || inside;
}}

/// The bounding-sphere entry pick (the meshlet arm).
fn mqSphereT(A: f32, h: f32, C: f32) -> f32 {{
    var neg_inf: f32 = -3.0e38;
    let disc = h * h - A * C;
    let ok = (disc >= 0.0) && (A > 0.0);
    let s = sqrt(select(0.0, disc, ok));
    let t0 = (h - s) / A;
    let t1 = (h + s) / A;
    let t = select(t1, t0, t0 > MQ_NEAR);
    let win = ok && (t > MQ_NEAR) && (t <= MQ_FAR);
    return select(neg_inf, t, win);
}}
"#,
        arm_list = arm_list
    ));

    if sphere {
        s.push_str(
            r#"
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
"#,
        );
    }
    if glow {
        s.push_str(
            r#"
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
"#,
        );
    }
    if capsule {
        s.push_str(
            r#"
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
"#,
        );
    }
    if boxk {
        s.push_str(
            r#"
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
"#,
        );
    }
    if mesh {
        s.push_str(
            r#"
/// MESH — one TRIANGLE per row, world space (the Zig twin's exact ops).
fn mqArmMesh(cx: f32, cy: f32, cz: f32, r: f32, e1x: f32, e1y: f32, e1z: f32, e2x: f32, e2y: f32, e2z: f32, camx: f32, camy: f32, camz: f32, dx: f32, dy: f32, dz: f32) -> f32 {
    var neg_inf: f32 = -3.0e38;
    let tx = camx - cx;
    let ty = camy - cy;
    let tz = camz - cz;
    let px = dy * e2z - dz * e2y;
    let py = dz * e2x - dx * e2z;
    let pz = dx * e2y - dy * e2x;
    let det = e1x * px + e1y * py + e1z * pz;
    let qx2 = ty * e1z - tz * e1y;
    let qy2 = tz * e1x - tx * e1z;
    let qz2 = tx * e1y - ty * e1x;
    let u = (tx * px + ty * py + tz * pz) / det;
    let v = (dx * qx2 + dy * qy2 + dz * qz2) / det;
    let th = (e2x * qx2 + e2y * qy2 + e2z * qz2) / det;
    var t = neg_inf;
    let inside = (det != 0.0) && (u >= 0.0) && (v >= 0.0) && (u + v <= 1.0) &&
        (th > MQ_NEAR) && (th <= MQ_FAR);
    if (inside) { t = th; }
    if (!mqConeAlive(cx, cy, cz, r, camx, camy, camz, dx, dy, dz)) { t = neg_inf; }
    return t;
}
"#,
        );
    }

    let mut dispatch = String::new();
    if sphere {
        dispatch.push_str("        if (kind == 0u) { t = mqArmSphere(cx, cy, cz, r, camx, camy, camz, dx, dy, dz); aux = rgba; }\n");
    }
    if glow {
        dispatch.push_str("        if (kind == 1u) { t = -3.0e38; let a = mqArmGlow(cx, cy, cz, r, camx, camy, camz, dx, dy, dz); aux = bitcast<u32>(a); }\n");
    }
    if capsule {
        dispatch.push_str("        if (kind == 4u) { t = mqArmCapsule(cx, cy, cz, r, qz, qw, bitcast<f32>(cases[base + 10u]), bitcast<f32>(cases[base + 11u]), camx, camy, camz, dx, dy, dz); aux = rgba; }\n");
    }
    if boxk {
        dispatch.push_str("        if (kind == 2u) { t = mqArmBox(cx, cy, cz, bitcast<f32>(cases[base + 10u]), bitcast<f32>(cases[base + 11u]), bitcast<f32>(cases[base + 12u]), r, qx, qy, qz, qw, camx, camy, camz, dx, dy, dz); aux = rgba; }\n");
    }
    if mesh {
        dispatch.push_str("        if (kind == 5u) { t = mqArmMesh(cx, cy, cz, r, bitcast<f32>(cases[base + 10u]), bitcast<f32>(cases[base + 11u]), bitcast<f32>(cases[base + 12u]), qx, qy, qz, camx, camy, camz, dx, dy, dz); aux = rgba; }\n");
    }
    if text {
        s.push_str(
            r#"
/// TEXT — the lane's own pixel against one 5x7 glyph cell (the Zig twin's
/// exact ops and the engine's ONE font). Screen space: no ray, no cone.
fn mqTextLane(cx: f32, cy: f32, cz: f32, p0b: u32, p1b: u32, px: f32, py: f32) -> f32 {
    if (!(cz > 0.0)) { return -3.0e38; }
    let inv = 1.0 / cz;
    let fx = (px - cx) * inv;
    let fy = (py - cy) * inv;
    if (!(fx >= 0.0) || !(fx < 5.0) || !(fy >= 0.0) || !(fy < 7.0)) { return -3.0e38; }
    let col: u32 = u32(fx);
    let row: u32 = u32(fy);
    let i: u32 = row * 5u + col;
    let lo: u32 = p0b;
    let hi: u32 = p1b & 7u;
    var on: u32 = 0u;
    if (i < 32u) { on = (lo >> i) & 1u; } else { on = (hi >> (i - 32u)) & 1u; }
    if (on != 0u) { return MQ_TEXT_T; }
    return -3.0e38;
}
"#,
        );
        dispatch.push_str("        if (kind == 6u) { t = mqTextLane(cx, cy, cz, cases[base + 10u], cases[base + 11u], bitcast<f32>(cases[base + 44u + lane]), bitcast<f32>(cases[base + 52u + lane])); aux = rgba; }\n");
    }

    s.push_str(&format!(
        r#"
/// Q19: 4-tap PCF, the same law as the Zig twin's mqShadowVis — same
/// operations in the same order (mul/add, no fma: WGSL has no bit-stable fma).
fn mqShadowVis(p: vec3<f32>) -> f32 {{
    // Q21a: the twin spells the width out — one copy, `sb`. The frustum words
    // sit right after the depth map, so every offset below is relative to it.
    let sb = 256u * 256u;
    if (bitcast<f32>(shmap[sb + 3u]) == 0.0) {{
        return 1.0;
    }}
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
    if (!(uu >= 0.0) || !(uu < sn) || !(vv >= 0.0) || !(vv < sn)) {{ return 1.0; }}
    let x0 = i32(floor(uu - 0.5));
    let y0 = i32(floor(vv - 0.5));
    var lit: u32 = 0u;
    for (var i: i32 = 0; i < 2; i = i + 1) {{
        for (var j: i32 = 0; j < 2; j = j + 1) {{
            let x = x0 + j;
            let y = y0 + i;
            if (x < 0 || y < 0 || x >= 256 || y >= 256) {{
                lit = lit + 1u;
            }} else {{
                let d = bitcast<f32>(shmap[u32(y) * 256u + u32(x)]);
                if (pd <= d) {{
                    lit = lit + 1u;
                }}
            }}
        }}
    }}
    return f32(lit) / 4.0;
}}

@compute @workgroup_size(1)
fn mq_main(@builtin(global_invocation_id) gid: vec3<u32>) {{
    let c = gid.x;
    let n = params.x;
    if (c >= n) {{ return; }}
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
    if (!(kind == 5u || (qx == 0.0 && qy == 0.0 && qz == 0.0))) {{
        let m = mqRotorMatrix(qx, qy, qz, qw);
        n3 = m * n3;
    }}

    for (var lane: u32 = 0u; lane < 8u; lane = lane + 1u) {{
        let dx = bitcast<f32>(cases[base + 20u + lane * 3u]);
        let dy = bitcast<f32>(cases[base + 21u + lane * 3u]);
        let dz = bitcast<f32>(cases[base + 22u + lane * 3u]);
        var t: f32 = -3.0e38;
        var aux: u32 = 0u;
{dispatch}        // every miss lands on the ONE finite sentinel (the arm's solver may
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
        if (t != -3.0e38) {{
            vis = mqShadowVis(vec3<f32>(bitcast<f32>(cases[base + 16u]) + dx * t, bitcast<f32>(cases[base + 17u]) + dy * t, bitcast<f32>(cases[base + 18u]) + dz * t));
        }}
        outs[o + 6u] = bitcast<u32>(vis);
    }}
}}
"#,
        dispatch = dispatch
    ));
    s
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::opt::render::PrimKind;

    fn manifest(kinds: &[PrimKind]) -> RenderManifest {
        RenderManifest {
            cart: "t".into(),
            render_name: "s".into(),
            kinds: kinds.to_vec(),
            slots: kinds
                .iter()
                .map(|&k| crate::opt::render::PrimSlot {
                    kind: k,
                    name: k.name().to_string(),
                    capacity: 64,
                    is_static: false,
                    is_packed: false,
                    drawq_const: None,
                    soa_bind: None,
                })
                .collect(),
            max_prims: 224,
            tile: 32,
            style: None,
            soa_bindings: Vec::new(),
            inventory: Default::default(),
            hash: 0,
        }
    }

    /// One arm per declared kind, in wire-id order, each with the transform
    /// its own symmetry allows — and NO 4x4 anywhere: the mesh arm's rows are
    /// world-space triangles, so the matrix it used to place a local bound has
    /// no reader left.
    #[test]
    fn the_plan_specializes_every_kind_and_materializes_no_matrix() {
        let m = manifest(&[
            PrimKind::Sphere,
            PrimKind::Glow,
            PrimKind::Box,
            PrimKind::Capsule,
            PrimKind::Mesh,
        ]);
        let p = plan_modern(&m);
        let got: Vec<(&str, u8, TransformClass)> =
            p.arms.iter().map(|a| (a.kind, a.id, a.transform)).collect();
        assert_eq!(
            got,
            vec![
                ("sphere", 0, TransformClass::Translate),
                ("glow", 1, TransformClass::Translate),
                ("capsule", 4, TransformClass::Yaw),
                ("box", 2, TransformClass::Rotor3d),
                ("mesh", 5, TransformClass::Rotor3d),
            ]
        );
        let zig = emit_modern_zig(&m, &p);
        let wgsl = emit_modern_wgsl(&m, &p);
        assert!(!zig.contains("fn mqMat4"), "the Zig file still emits a 4x4");
        // the mesh arm IS a triangle solve (one row per triangle)
        assert!(zig.contains("fn mqArmMesh(cl: *const MqRow"));
        assert!(zig.contains("e2x * qx2 + e2y * qy2 + e2z * qz2"), "the Zig mesh arm lost Moller-Trumbore");
        assert!(wgsl.contains("let th = (e2x * qx2 + e2y * qy2 + e2z * qz2) / det;"));
    }

    /// The plan is a function of the DECLARED kinds only: no mesh, no 4x4,
    /// and the emitted files carry no mesh arm at all.
    #[test]
    fn a_cart_without_a_meshlet_needs_no_matrix() {
        let m = manifest(&[
            PrimKind::Sphere,
            PrimKind::Glow,
            PrimKind::Box,
            PrimKind::Capsule,
        ]);
        let p = plan_modern(&m);
        let zig = emit_modern_zig(&m, &p);
        let wgsl = emit_modern_wgsl(&m, &p);
        assert!(!zig.contains("fn mqArmMesh"), "no mesh arm in the Zig file");
        assert!(!wgsl.contains("fn mqArmMesh"), "no mesh arm in the WGSL file");
        for arm in ["mqArmSphere", "mqArmGlow", "mqArmCapsule", "mqArmBox"] {
            assert!(zig.contains(&format!("fn {arm}")), "the Zig file lost {arm}");
            assert!(wgsl.contains(&format!("fn {arm}")), "the WGSL file lost {arm}");
        }
    }

    /// The WGSL twin must stay naga-clean: no infinity literal can appear in
    /// a constant (naga's const evaluator rejects it), so the kernel spells
    /// the miss marker as a finite sentinel and both sides agree on it.
    #[test]
    fn the_wgsl_twin_spells_no_infinity_literal() {
        let m = manifest(&[PrimKind::Box, PrimKind::Capsule, PrimKind::Mesh]);
        let p = plan_modern(&m);
        let wgsl = emit_modern_wgsl(&m, &p);
        assert!(!wgsl.contains("0xff800000u"), "an -inf bitcast leaked into the WGSL");
        assert!(!wgsl.contains("0x7f800000u"), "a +inf bitcast leaked into the WGSL");
        assert!(!wgsl.contains("-1.0 / 0.0"), "a division by zero leaked into the WGSL");
        assert!(wgsl.contains("-3.0e38"), "no finite miss sentinel");
        // the cull, the clamp and the fast reciprocal square root are all there
        for f in ["fn mqConeAlive", "fn mqTileClampCol", "fn mqTileClampRow", "fn mqFastRsqrtFma", "fn mq_main"] {
            assert!(wgsl.contains(f), "the WGSL twin lost {f}");
        }
    }

    /// The modern plane is the spec's row: 64 bytes, 10-byte meshlet rows,
    /// 8 lanes, 6 words per lane.
    #[test]
    fn the_kernel_is_the_spec_row() {
        let m = manifest(&[PrimKind::Mesh, PrimKind::Glow]);
        let p = plan_modern(&m);
        let zig = emit_modern_zig(&m, &p);
        assert!(zig.contains("MQ_LANES: usize = 8"));
        assert!(zig.contains("MQ_ROW_BYTES: usize = 64"));
        assert!(zig.contains("pub fn mqMeshlet10("));
        assert!(zig.contains("MQ_MESH_STEP: f32 = 0.25"));
        // the meshlet row decodes from its own three words (10 bytes)
        assert!(zig.contains("fn mqMeshlet10(p0: u32, p1: u32, p2: u32) MqMeshlet"));
        let wgsl = emit_modern_wgsl(&m, &p);
        assert!(wgsl.contains("const MQ_LANES: u32 = 8u"));
        assert!(wgsl.contains("const MQ_MESH_STEP: f32 = 0.25"));
        // the mesh arm's payload: v0 in the row position, e1/e2 in the edges
        assert!(zig.contains("const e2x = mq8(cl.qx);"), "the q fields are not the second edge");
        assert!(wgsl.contains("e1x: f32, e1y: f32, e1z: f32, e2x: f32"), "the WGSL mesh arm lost the edges");
    }
}
