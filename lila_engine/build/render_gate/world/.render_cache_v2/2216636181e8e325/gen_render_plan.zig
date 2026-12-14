//! gen_render_plan.zig — opt::render v2 synthesis (2216636181e8e325)
//! ============================================================================
//! AUTO-GENERATED from v83's ::world/::entities/::lighting blocks — DO NOT EDIT.
//! Regenerate: lilac render 2.5D_isometric -o <dir>
//! Gate: runtime/src/test_render_v2.zig via scripts/render_gate.sh
//!
//! THE STRUCTURAL HASH (the cache key): only the six invariants feed it —
//!     2216636181e8e325
//! gameplay/level edits reuse the cached artifacts in <50 ms (the key
//! covers the STRUCTURE, not the bytes; the gate pins this).
//!
//! THE DERIVED PLAN (rules D1-D4, docs/OPT_RENDER.md section 14):
//!   D2: 2048 static rows (96% of the world) -> PASS 0 load-time bake; per-frame work is the dynamic overlay only
//!   D1: analytic_fields -> the tiled analytic solver (the v78 module: plane 224, tile 32)
//!   D3: monotonic_axis (one counting-sort key replaces the depth test) -> the depth buffer is DELETED
//!   D4: 5 light(s) unrolled in registers + 5 style node(s) -> ONE fused epilogue (zero G-buffer, zero intermediate VRAM, zero post passes)
//!   I4: 2 layer(s) at N <= 64 -> register-unrolled loops (zero loop overhead)
//!
//! Everything below is comptime-pinned: a drift between this plan and the
//! analysis is a COMPILE error, never a silent misrender.
const std = @import("std");

// ---------------- the six invariants (comptime-pinned) ----------------

pub const ANALYZER_VERSION: u32 = 2;
pub const SYNTH_VERSION = "v83";

/// 1. the coordinate topology (the D1 routing word)
pub const TOPOLOGY = "2.5D_isometric";
/// 2. the camera DOF class
pub const CAMERA_DOF = "fixed_angle";
/// 3. the static fraction (D2's bake threshold input), quantized to 1/64k
pub const STATIC_FRAC_Q16: u32 = 62602;
/// 4. the per-layer cardinality bounds (declaration order)
pub const LayerBound = struct { name: []const u8, class: []const u8, max_n: u32, index_bits: u8, unrolled: bool };
pub const LAYERS = [_]LayerBound{
    .{ .name = "terrain", .class = "static_grid", .max_n = 2048, .index_bits = 16, .unrolled = false },
    .{ .name = "actors", .class = "dynamic_sprites", .max_n = 64, .index_bits = 8, .unrolled = true },
    .{ .name = "vfx", .class = "analytic_fields", .max_n = 32, .index_bits = 8, .unrolled = true },};
/// 5. the depth-order contract (D3's verdict — the depth buffer's existence)
pub const DEPTH_ORDER = "monotonic_axis";
pub const DEPTH_BUFFER: bool = false;
/// 6. the light algebra (D4's input — unrolled, never looped)
pub const LIGHTS: u32 = 5;
pub const POINT_LIGHTS: u32 = 4;
pub const SOFT_PENUMBRA: bool = true;
/// the style DAG's node kinds, in application order
pub const STYLE_NODES = [_][]const u8{
    "cel",
    "sun",
    "ramp",
    "fog",
    "quantize",};

// ---------------- the derived pass graph ----------------

pub const PassKind = enum { bake, raycast, dda, mdi, analytic, hiz, epilogue };
pub const PassDecl = struct { kind: PassKind, kernel: []const u8 };
pub const PASSES = [_]PassDecl{
    .{ .kind = .bake, .kernel = "gen_pass_bake.wgsl" },
    .{ .kind = .analytic, .kernel = "gen_pass_analytic.wgsl" },
    .{ .kind = .epilogue, .kernel = "gen_pass_epilogue.wgsl" },};

// ---------------- the plan's exact buffer budget ----------------
// D2: the static bake's atlas rows (0 = no bake pass exists)
pub const BAKE_ROWS: u32 = 2048;
// D1: the traversal grid / instance budget (the derived kernel's shape)
pub const GRID_W: u32 = 128;
pub const GRID_H: u32 = 96;
pub const GRID_D: u32 = 24;
// D1/analytic: the solver plane the plan reuses (the v1 manifest's own)
pub const MOSAIC_PLANE: u32 = 224;
pub const MOSAIC_TILE: u32 = 32;
// D4: the fused epilogue's exact style constants (the v1 kernel's own
// numbers — the oracle pins the pair within 1 LSB)
pub const CEL_N: usize = 3;
pub const CEL_T: [CEL_N]f32 = .{ 0.30078125, 0.62109375, 0.8515625 };
pub const CEL_TSQ: [CEL_N]f32 = .{ 0.09046936, 0.38575745, 0.7251587 };
pub const SUN_X: f32 = 0.4082483;
pub const SUN_Y: f32 = 0.8164966;
pub const SUN_Z: f32 = 0.4082483;
pub const FOG_R: f32 = 0.5019608;
pub const FOG_G: f32 = 0.5647059;
pub const FOG_B: f32 = 0.65882355;
pub const FOG_START: f32 = 4.0;
pub const FOG_INV: f32 = 0.083333336;
pub const QUANT_SCALE: f32 = 23.0;

// ---------------- the layout cross-pins (the RG6 law) ----------------
// The SoA rows the plan's buffers carry are ABI-stable extern structs;
// these assertions fail the BUILD on drift (never a silent misrender).

const drawq_plane = @import("drawq_plane.zig");
const mosaic = @import("mosaic.zig");

comptime {
    // the drawq row ABI: 24 B packed, token at 20 (SPEC-3's law)
    if (@sizeOf(drawq_plane.Row) != 24) @compileError("plan layout drift: drawq.Row != 24 B");
    if (@offsetOf(drawq_plane.Row, "token") != 20) @compileError("plan layout drift: drawq.Row.token != offset 20");
    // the mosaic spec/hot/cold strides (the ABI-8 law)
    if (@sizeOf(mosaic.PrimSpec) != 60) @compileError("plan layout drift: PrimSpec != 60 B");
    if (@sizeOf(mosaic.HotRow) != 16) @compileError("plan layout drift: HotRow != 16 B");
    if (@sizeOf(mosaic.ColdRow) != 48) @compileError("plan layout drift: ColdRow != 48 B");
    // the plan's index-width pin: every layer's bound fits its declared bits
    for (LAYERS) |l| {
        const cap: u64 = l.max_n;
        const width: u64 = @as(u64, 1) << @intCast(l.index_bits);
        if (cap > width) @compileError("plan cardinality drift: layer " ++ l.name ++ " exceeds its index width");
    }
}

// ---------------- the fused epilogue (D4) — the f32 twin of the WGSL ----
// The exact chain the kernel runs (line-for-line; mosaic_ref.zig pins it
// against the f64 reference within 1 LSB):
pub const EpilogueIn = struct { n: [3]f32, bt: f32, base: [4]f32, glow: [4]f32 };
pub fn epilogue(in: EpilogueIn) [4]f32 {
    // D4: the ONE fused chain — nl -> cel -> [fog] -> [quantize]
    const nl: f32 = in.n[0] * SUN_X + in.n[1] * SUN_Y + in.n[2] * SUN_Z;
    // S6 (multi-band): the descending chain behind the SIGN GUARD
    var lum_v: f32 = 0.0;
    if (nl > 0.0) {
        if (nl >= CEL_T[CEL_N - 1]) {
            lum_v = nl; // the top band stays continuous
        } else {
            var k: usize = CEL_N - 1;
            while (k > 0) : (k -= 1) {
                // the FIRST (highest) threshold nl meets is the snap;
                // the bands below it are shadows, never taken
                if (nl >= CEL_T[k - 1]) { lum_v = CEL_T[k - 1]; break; }
            }
        }
    }
    const lum: f32 = lum_v;
    var r = lum * in.base[0] + in.glow[0];
    var g = lum * in.base[1] + in.glow[1];
    var b = lum * in.base[2] + in.glow[2];
    // S9: the fog blend — the WINNER's depth, clamped [0, 1]
    const fog_f = @max(@min((in.bt - FOG_START) * FOG_INV, 1.0), 0.0);
    r = r + (FOG_R - r) * fog_f; g = g + (FOG_G - g) * fog_f; b = b + (FOG_B - b) * fog_f;
    // S10: the output posterize — gr..gb only (alpha is coverage, never)
    r = @round(r * QUANT_SCALE) / QUANT_SCALE; g = @round(g * QUANT_SCALE) / QUANT_SCALE; b = @round(b * QUANT_SCALE) / QUANT_SCALE;
    return .{ r, g, b, in.base[3] + in.glow[3] };
}

/// The structural hash (the cache key — the gate pins its stability).
pub const STRUCTURAL_HASH: u64 = 0x2216636181e8e325;
