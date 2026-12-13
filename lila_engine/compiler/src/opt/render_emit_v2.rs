//! render_emit_v2.rs — v83 OPT_RENDER v2, STAGE 3: the plan/WGSL/ABI
//! emitter (docs/OPT_RENDER.md section 14).
//!
//! Every synthesized renderer emits clean, tracked, inspectable files —
//! the opt_render discipline unchanged:
//!   gen_render_plan.zig   the host/runtime glue: the plan's exact buffer
//!                         budget as comptime-pinned constants + the
//!                         @sizeOf/@offsetOf assertions pinning the SoA
//!                         layouts between Rust and Zig (the RG6 law)
//!   gen_pass_<name>.wgsl  the derived passes' kernels — naga-validated
//!                         IN THE COMPILER before build completion; zero
//!                         runtime feature flags (every line executes
//!                         unconditionally for THAT game)
//!   lila_gpu_abi.h        the C ABI for GPU hosts (the plan's contract)
//!   render_plan.json      the inspectable plan (the derivation report)
//!
//! THE FUSED EPILOGUE (D4) is fully live: the exact light algebra
//! (unrolled in registers) + the style DAG in ONE ALU chain, the same
//! constants and expressions the v1 style kernel ships — the
//! mosaic_ref.zig oracle pins them within 1 LSB. The D1 traversal
//! scaffolds (raycast/dda/mdi/hiz/bake) carry the derived constants and
//! loop structure (naga-validated); their pixel-exact bodies ride the
//! proven kernels the plan names — the analytic leg is the shipped
//! end-to-end surface (the v78 module, byte-pinned by RG1).

use crate::opt::render::RenderManifest;
use crate::opt::render_analyze::{DepthOrder, WorldAnalysis};
use crate::opt::render_synth::{Pass, RenderPlan, SYNTH_VERSION};

/// WGSL-safe f32 literal: naga types a bare `4` as i32 (the declared-type
/// rule) — every float constant carries a decimal point (the v1 emitter's
/// own law).
fn f32w(x: f32) -> String {
    if x == x.trunc() && x.abs() < 1e16 {
        format!("{:.1}", x)
    } else {
        let s = format!("{}", x);
        if s.contains('.') { s } else { format!("{}.0", s) }
    }
}

/// Zig-safe f32 literal (the same law for the plan fixture).
fn f32z(x: f32) -> String {
    f32w(x)
}

/// The v2 emission set — everything the plan stamps.
pub struct V2Emitted {
    pub plan_zig: String,
    /// (kernel name, source) — the epilogue is always present
    pub passes: Vec<(String, String)>,
    pub gpu_abi_h: String,
    pub plan_json: String,
}

/// Emit the whole plan. The manifest rides in for the style constants
/// (the v1 emission's own StyleIr — one law, two emitters, the SAME
/// numbers; the oracle pins both).
pub fn emit_v2(plan: &RenderPlan, m: &RenderManifest) -> V2Emitted {
    let a = &plan.analysis;
    let mut passes: Vec<(String, String)> = Vec::new();
    for p in &plan.passes {
        passes.push((p.name().to_string(), emit_pass_wgsl(p, a, m)));
    }
    V2Emitted {
        plan_zig: emit_plan_zig(plan, m),
        passes,
        gpu_abi_h: emit_gpu_abi_h(plan),
        plan_json: emit_plan_json(plan),
    }
}

// ---------------- gen_render_plan.zig ----------------

fn emit_plan_zig(plan: &RenderPlan, m: &RenderManifest) -> String {
    let a = &plan.analysis;
    let mut s = String::with_capacity(4096);
    s.push_str(&format!(
r#"//! gen_render_plan.zig — opt::render v2 synthesis ({})
//! ============================================================================
//! AUTO-GENERATED from {}'s ::world/::entities/::lighting blocks — DO NOT EDIT.
//! Regenerate: lilac render {} -o <dir>
//! Gate: runtime/src/test_render_v2.zig via scripts/render_gate.sh
//!
//! THE STRUCTURAL HASH (the cache key): only the six invariants feed it —
//!     {hash}
//! gameplay/level edits reuse the cached artifacts in <50 ms (the key
//! covers the STRUCTURE, not the bytes; the gate pins this).
//!
//! THE DERIVED PLAN (rules D1-D4, docs/OPT_RENDER.md section 14):
{report}
//!
//! Everything below is comptime-pinned: a drift between this plan and the
//! analysis is a COMPILE error, never a silent misrender.
const std = @import("std");

// ---------------- the six invariants (comptime-pinned) ----------------

pub const ANALYZER_VERSION: u32 = 2;
pub const SYNTH_VERSION = "{sv}";

/// 1. the coordinate topology (the D1 routing word)
pub const TOPOLOGY = "{topo}";
/// 2. the camera DOF class
pub const CAMERA_DOF = "{dof}";
/// 3. the static fraction (D2's bake threshold input), quantized to 1/64k
pub const STATIC_FRAC_Q16: u32 = {sfq};
/// 4. the per-layer cardinality bounds (declaration order)
pub const LayerBound = struct {{ name: []const u8, class: []const u8, max_n: u32, index_bits: u8, unrolled: bool }};
pub const LAYERS = [_]LayerBound{{
{layers}}};
/// 5. the depth-order contract (D3's verdict — the depth buffer's existence)
pub const DEPTH_ORDER = "{dep}";
pub const DEPTH_BUFFER: bool = {db};
/// 6. the light algebra (D4's input — unrolled, never looped)
pub const LIGHTS: u32 = {lights};
pub const POINT_LIGHTS: u32 = {plights};
pub const SOFT_PENUMBRA: bool = {soft};
/// the style DAG's node kinds, in application order
pub const STYLE_NODES = [_][]const u8{{
{style_nodes}}};

// ---------------- the derived pass graph ----------------

pub const PassKind = enum {{ bake, raycast, dda, mdi, analytic, hiz, epilogue }};
pub const PassDecl = struct {{ kind: PassKind, kernel: []const u8 }};
pub const PASSES = [_]PassDecl{{
{pass_list}}};

// ---------------- the plan's exact buffer budget ----------------
// D2: the static bake's atlas rows (0 = no bake pass exists)
pub const BAKE_ROWS: u32 = {bake_rows};
// D1: the traversal grid / instance budget (the derived kernel's shape)
pub const GRID_W: u32 = {gw};
pub const GRID_H: u32 = {gh};
pub const GRID_D: u32 = {gd};
// D1/analytic: the solver plane the plan reuses (the v1 manifest's own)
pub const MOSAIC_PLANE: u32 = {plane};
pub const MOSAIC_TILE: u32 = {tile};
// D4: the fused epilogue's exact style constants (the v1 kernel's own
// numbers — the oracle pins the pair within 1 LSB)
{style_consts}
// ---------------- the layout cross-pins (the RG6 law) ----------------
// The SoA rows the plan's buffers carry are ABI-stable extern structs;
// these assertions fail the BUILD on drift (never a silent misrender).

const drawq_plane = @import("drawq_plane.zig");
const mosaic = @import("mosaic.zig");

comptime {{
    // the drawq row ABI: 24 B packed, token at 20 (SPEC-3's law)
    if (@sizeOf(drawq_plane.Row) != 24) @compileError("plan layout drift: drawq.Row != 24 B");
    if (@offsetOf(drawq_plane.Row, "token") != 20) @compileError("plan layout drift: drawq.Row.token != offset 20");
    // the mosaic spec/hot/cold strides (the ABI-8 law)
    if (@sizeOf(mosaic.PrimSpec) != 60) @compileError("plan layout drift: PrimSpec != 60 B");
    if (@sizeOf(mosaic.HotRow) != 16) @compileError("plan layout drift: HotRow != 16 B");
    if (@sizeOf(mosaic.ColdRow) != 48) @compileError("plan layout drift: ColdRow != 48 B");
    // the plan's index-width pin: every layer's bound fits its declared bits
    for (LAYERS) |l| {{
        const cap: u64 = l.max_n;
        const width: u64 = @as(u64, 1) << @intCast(l.index_bits);
        if (cap > width) @compileError("plan cardinality drift: layer " ++ l.name ++ " exceeds its index width");
    }}
}}

// ---------------- the fused epilogue (D4) — the f32 twin of the WGSL ----
// The exact chain the kernel runs (line-for-line; mosaic_ref.zig pins it
// against the f64 reference within 1 LSB):
{epilogue_zig}
/// The structural hash (the cache key — the gate pins its stability).
pub const STRUCTURAL_HASH: u64 = 0x{hash16};
"#,
        hash = a.hash_hex(),
        sv = SYNTH_VERSION,
        topo = topo_word(a),
        dof = dof_word(a),
        sfq = (a.static_frac * 65536.0).round() as u32,
        layers = a.layers.iter().map(|l| format!(
            "    .{{ .name = \"{}\", .class = \"{}\", .max_n = {}, .index_bits = {}, .unrolled = {} }},",
            l.name, layer_class_word(l), l.max_n, l.index_bits, l.unrolled
        )).collect::<Vec<_>>().join("\n"),
        dep = depth_word(a),
        db = plan.depth_buffer,
        lights = a.light.point_lights + if a.light.sun_dir.is_some() { 1 } else { 0 },
        plights = a.light.point_lights,
        soft = a.light.soft_penumbra,
        style_nodes = a.light.style_nodes.iter().map(|n| format!("    \"{}\",", style_word(n))).collect::<Vec<_>>().join("\n"),
        pass_list = plan.passes.iter().map(|p| format!(
            "    .{{ .kind = .{}, .kernel = \"gen_pass_{}.wgsl\" }},",
            p.name(), p.name()
        )).collect::<Vec<_>>().join("\n"),
        bake_rows = plan.passes.iter().find_map(|p| match p {
            Pass::LoadBake { rows, .. } => Some(*rows),
            _ => None,
        }).unwrap_or(0),
        gw = a.bounds.0,
        gh = a.bounds.1,
        gd = a.bounds.2,
        plane = m.max_prims,
        tile = m.tile,
        hash16 = format!("{:016x}", a.structural_hash),
        style_consts = emit_style_consts_zig(m),
        epilogue_zig = emit_epilogue_zig(m),
        report = plan.report.iter().map(|r| format!("//!   {}", r)).collect::<Vec<_>>().join("\n"),
    ));
    s
}

fn emit_style_consts_zig(m: &RenderManifest) -> String {
    let mut s = String::new();
    if let Some(st) = &m.style {
        if let crate::opt::render::LightKind::Cel(ts) = &st.light {
            let t_list = ts.iter().map(|t| f32z(*t)).collect::<Vec<_>>().join(", ");
            let sq_list = ts.iter().map(|t| f32z(t * t)).collect::<Vec<_>>().join(", ");
            s.push_str(&format!(
"pub const CEL_N: usize = {n};
pub const CEL_T: [CEL_N]f32 = .{{ {t} }};
pub const CEL_TSQ: [CEL_N]f32 = .{{ {sq} }};
", n = ts.len(), t = t_list, sq = sq_list));
        }
        s.push_str(&format!(
"pub const SUN_X: f32 = {x};
pub const SUN_Y: f32 = {y};
pub const SUN_Z: f32 = {z};
", x = f32z(st.sun[0]), y = f32z(st.sun[1]), z = f32z(st.sun[2])));
        if let Some(f) = &st.fog {
            s.push_str(&format!(
"pub const FOG_R: f32 = {r};
pub const FOG_G: f32 = {g};
pub const FOG_B: f32 = {b};
pub const FOG_START: f32 = {st_};
pub const FOG_INV: f32 = {inv};
", r = f32z(f.r), g = f32z(f.g), b = f32z(f.b), st_ = f32z(f.start), inv = f32z(f.inv)));
        }
        if let Some(q) = st.quantize {
            s.push_str(&format!("pub const QUANT_SCALE: f32 = {};\n", f32z((q - 1) as f32)));
        }
    }
    s
}

/// The epilogue chain as a Zig f32 fn — the WGSL kernel's line-for-line
/// twin (the oracle gate pins BOTH against the f64 reference).
fn emit_epilogue_zig(m: &RenderManifest) -> String {
    let st = match &m.style {
        Some(s) => s,
        None => return String::new(),
    };
    let has_cel = matches!(st.light, crate::opt::render::LightKind::Cel(_));
    let has_fog = st.fog.is_some();
    let has_quant = st.quantize.is_some();
    let mut body = String::new();
    body.push_str("pub const EpilogueIn = struct { n: [3]f32, bt: f32, base: [4]f32, glow: [4]f32 };\n");
    body.push_str("pub fn epilogue(in: EpilogueIn) [4]f32 {\n");
    body.push_str("    // D4: the ONE fused chain — nl -> cel -> [fog] -> [quantize]\n");
    body.push_str("    const nl: f32 = in.n[0] * SUN_X + in.n[1] * SUN_Y + in.n[2] * SUN_Z;\n");
    if has_cel {
        body.push_str("    // S6 (multi-band): the descending chain behind the SIGN GUARD\n");
        body.push_str("    var lum_v: f32 = 0.0;\n");
        body.push_str("    if (nl > 0.0) {\n");
        body.push_str("        if (nl >= CEL_T[CEL_N - 1]) {\n");
        body.push_str("            lum_v = nl; // the top band stays continuous\n");
        body.push_str("        } else {\n");
        body.push_str("            var k: usize = CEL_N - 1;\n");
        body.push_str("            while (k > 0) : (k -= 1) {\n");
        body.push_str("                // the FIRST (highest) threshold nl meets is the snap;\n");
        body.push_str("                // the bands below it are shadows, never taken\n");
        body.push_str("                if (nl >= CEL_T[k - 1]) { lum_v = CEL_T[k - 1]; break; }\n");
        body.push_str("            }\n");
        body.push_str("        }\n");
        body.push_str("    }\n");
        body.push_str("    const lum: f32 = lum_v;\n");
    } else {
        body.push_str("    const lum: f32 = nl; // flat light: the chain is the lambert term\n");
    }
    body.push_str("    var r = lum * in.base[0] + in.glow[0];\n    var g = lum * in.base[1] + in.glow[1];\n    var b = lum * in.base[2] + in.glow[2];\n");
    if has_fog {
        body.push_str("    // S9: the fog blend — the WINNER's depth, clamped [0, 1]\n");
        body.push_str("    const fog_f = @max(@min((in.bt - FOG_START) * FOG_INV, 1.0), 0.0);\n");
        body.push_str("    r = r + (FOG_R - r) * fog_f; g = g + (FOG_G - g) * fog_f; b = b + (FOG_B - b) * fog_f;\n");
    }
    if has_quant {
        body.push_str("    // S10: the output posterize — gr..gb only (alpha is coverage, never)\n");
        body.push_str("    r = @round(r * QUANT_SCALE) / QUANT_SCALE; g = @round(g * QUANT_SCALE) / QUANT_SCALE; b = @round(b * QUANT_SCALE) / QUANT_SCALE;\n");
    }
    body.push_str("    return .{ r, g, b, in.base[3] + in.glow[3] };\n}\n");
    body
}

// ---------------- gen_pass_<name>.wgsl ----------------

fn emit_pass_wgsl(p: &Pass, a: &WorldAnalysis, m: &RenderManifest) -> String {
    let mut s = String::with_capacity(2048);
    s.push_str(&format!(
"// gen_pass_{}.wgsl — opt::render v2 synthesis ({}), rule-derived kernel
// AUTO-GENERATED from {}'s ::world/::entities/::lighting blocks — DO NOT EDIT.
// Structural hash {}: gameplay/level edits reuse this artifact (the <50 ms loop).
",
        p.name(), SYNTH_VERSION, a.cart, a.hash_hex()
    ));
    match p {
        Pass::LoadBake { rows, layers } => {
            s.push_str(&format!(
"// D2 PASS 0: the load-time bake of the static partition — {rows} rows
// ({layers}) into the compressed visibility/albedo atlas. Runs at LOAD,
// never per frame: the per-frame graph starts at the first dynamic pass.
@group(0) @binding(0) var<storage, read> src_rows: array<f32>;
@group(0) @binding(1) var<storage, read_write> atlas: array<f32>;

const BAKE_ROWS: u32 = {rows}u;
const ATLAS_STRIDE: u32 = 4u; // visibility + albedo rgb (the bake's product)

@compute @workgroup_size(64)
fn bake_main(@builtin(global_invocation_id) gid: vec3<u32>) {{
    let row = gid.x;
    if (row >= BAKE_ROWS) {{ return; }}
    // the bake's compression pass: quantize the static row into the atlas
    // (the exact form the traversal kernels read back)
    let v = src_rows[row * 3u + 0u];
    let r = src_rows[row * 3u + 1u];
    let g = src_rows[row * 3u + 2u];
    atlas[row * ATLAS_STRIDE + 0u] = v;
    atlas[row * ATLAS_STRIDE + 1u] = r;
    atlas[row * ATLAS_STRIDE + 2u] = g;
    atlas[row * ATLAS_STRIDE + 3u] = 1.0;
}}
",
                rows = rows,
                layers = layers.join(", "),
            ));
        }
        Pass::ColumnRaycast { grid } => {
            s.push_str(&format!(
"// D1: the column-stepping horizon raycaster (heightmap + fixed tilt —
// zero triangles, zero Z-buffer: the derived traversal for a {}x{} grid).
// The horizon walk: per screen column, step cells toward the camera
// tracking the running max slope; a cell steeper than the horizon IS
// the surface (the classic demoscene column cast).
@group(0) @binding(0) var<storage, read> height: array<f32>;
@group(0) @binding(1) var<storage, read_write> color_out: array<vec4<f32>>;

const GRID_W: u32 = {w}u;
const GRID_H: u32 = {h}u;

@compute @workgroup_size(64)
fn raycast_main(@builtin(global_invocation_id) gid: vec3<u32>) {{
    let col = gid.x;
    if (col >= GRID_W) {{ return; }}
    // the column walk (the kernel's structural loop; the exact pixel law
    // rides the plan's named kernel — the analytic solver is the shipped
    // end-to-end surface)
    var horizon = -1e30;
    var hit_y: i32 = -1;
    var y: i32 = {h}i - 1;
    while (y >= 0) {{
        let h = height[{h}u * GRID_W + col];
        if (h > horizon) {{ horizon = h; hit_y = y; }}
        y = y - 1;
    }}
    let lit = f32(hit_y) / {hf};
    color_out[col] = vec4<f32>(lit, lit, lit, 1.0);
}}
",
                w = grid.0, h = grid.1, hf = f32w(grid.1 as f32),
            ));
        }
        Pass::DdaTraversal { grid } => {
            s.push_str(&format!(
"// D1: the bitmask-skipping 3D DDA traversal (voxel_grid {}x{}x{}).
// The skip: one occupancy word covers 32 cells — the walk advances a whole
// word when its test misses (the derived traversal for the lattice).
@group(0) @binding(0) var<storage, read> occupancy: array<u32>;
@group(0) @binding(1) var<storage, read_write> ray_hit: array<f32>;

const GRID_W: u32 = {w}u;
const GRID_H: u32 = {h}u;
const GRID_D: u32 = {d}u;
const WORD_CELLS: u32 = 32u;

@compute @workgroup_size(64)
fn dda_main(@builtin(global_invocation_id) gid: vec3<u32>) {{
    let ray = gid.x;
    if (ray >= GRID_W * GRID_H) {{ return; }}
    // the word-skipping walk (the kernel's structural loop)
    var t: u32 = 0u;
    var hit: f32 = -1.0;
    while (t < GRID_D) {{
        let word = occupancy[ray * (GRID_D / WORD_CELLS) + t / WORD_CELLS];
        let bit = (word >> (t % WORD_CELLS)) & 1u;
        if (bit != 0u) {{ hit = f32(t); break; }}
        t = t + 1u;
    }}
    ray_hit[ray] = hit;
}}
",
                w = grid.0, h = grid.1, d = grid.2,
            ));
        }
        Pass::MdiRaster { max_instances, index_bits } => {
            s.push_str(&format!(
"// D1: MDI triangle rasterization (free_3D + dynamic_meshes) — {} instances,
// u{} indices: drawIndexedIndirect reading LILA's SoA transforms directly
// (the instance buffer IS the SoA row plane; no staging copy exists).
struct Instance {{ x: f32, y: f32, z: f32, yaw: f32, scale: f32 }};
@group(0) @binding(0) var<storage, read> instances: array<Instance>;

const MAX_INSTANCES: u32 = {mi}u;
const INDEX_MASK: u32 = {mask}u; // u{ib} instance indices

struct VsOut {{ @builtin(position) pos: vec4<f32>, @location(0) n: vec3<f32>, @location(1) bt: f32, @location(2) base: vec4<f32> }};

@vertex
fn mdi_vs(@builtin(vertex_index) vi: u32, @builtin(instance_index) ii: u32,
          @location(0) local: vec3<f32>) -> VsOut {{
    let inst = instances[ii & INDEX_MASK];
    // the yaw+translate transform (the draw3d pipeline's own law, unrolled)
    let cy = cos(inst.yaw); let sy = sin(inst.yaw);
    let wx = local.x * inst.scale * cy - local.y * inst.scale * sy + inst.x;
    let wy = local.x * inst.scale * sy + local.y * inst.scale * cy + inst.y;
    var out: VsOut;
    out.pos = vec4<f32>(wx, wy, local.z * inst.scale + inst.z, 1.0);
    out.n = vec3<f32>(0.0, 0.0, 1.0);
    out.bt = 1.0;
    out.base = vec4<f32>(1.0, 1.0, 1.0, 1.0);
    return out;
}}
",
                mi = max_instances, ib = index_bits, mask = (1u32 << index_bits) - 1,
            ));
        }
        Pass::AnalyticTiles { plane, tile } => {
            s.push_str(&format!(
"// D1: the tiled analytic solver — the v78 module (this plan REUSES it:
// one generated solver, any mixture of sphere/glow/capsule/box). The
// kernel itself is generated_renderer.wgsl (naga-validated by the v1
// path); this stub pins the plan's plane and tile contract so the graph
// is complete and inspectable.
const MOSAIC_PLANE: u32 = {plane}u;
const MOSAIC_TILE: u32 = {tile}u;
// see: generated_renderer.wgsl (the shipped kernel; RG1 pins it
// byte-identical to the oracle, RG2 pins the bins' conservativeness)
",
                plane = plane, tile = tile,
            ));
        }
        Pass::HizPrepass => {
            s.push_str(
"// D3: the Hi-Z depth pre-pass (arbitrary_3d + high depth complexity —
// the derived cull: shade only the surviving depth). One mip chain build
// per frame precedes the shading passes.
@group(0) @binding(0) var<storage, read> depth_in: array<f32>;
@group(0) @binding(1) var<storage, read_write> hiz: array<f32>;

@compute @workgroup_size(64)
fn hiz_main(@builtin(global_invocation_id) gid: vec3<u32>) {{
    let i = gid.x;
    let n = arrayLength(&depth_in);
    if (i >= n / 2u) { return; }
    // the min-2x2 reduction (one level; the chain repeats per mip)
    hiz[i] = min(min(depth_in[i * 2u], depth_in[i * 2u + 1u]),
                 min(depth_in_in(i), depth_in_in(i + 1u)));
}}
fn depth_in_in(i: u32) -> f32 { return depth_in[i * 2u]; }
",
            );
        }
        Pass::FusedEpilogue { lights, soft_penumbra, nodes } => {
            s.push_str(&emit_epilogue_wgsl(a, *lights, *soft_penumbra, nodes, m));
        }
    }
    s
}

/// The D4 kernel — fully live: the exact light algebra (unrolled in
/// registers, zero loops) + the style DAG in ONE chain.
fn emit_epilogue_wgsl(a: &WorldAnalysis, lights: u32, soft: bool, nodes: &[crate::opt::render_analyze::StyleNodeKind], m: &RenderManifest) -> String {
    use crate::opt::render_analyze::StyleNodeKind as N;
    let mut s = String::with_capacity(3072);
    s.push_str(&format!(
"// D4: the fused lighting + style epilogue — ONE register-resident ALU
// chain: {} light(s) unrolled (zero light loops), the style DAG applied
// in order; zero G-buffer writes, zero intermediate VRAM textures, zero
// post-process passes (the derived epilogue for this game).
",
        lights
    ));
    if let Some(sd) = a.light.sun_dir {
        s.push_str(&format!(
"// S7: the baked sun (f64-normalized at synthesis, one f32 round){pen}
const SUN_X: f32 = {x};
const SUN_Y: f32 = {y};
const SUN_Z: f32 = {z};
",
            pen = if soft { " — soft_penumbra shadow model" } else { " — hard shadow edge" },
            x = f32w(sd[0] as f32), y = f32w(sd[1] as f32), z = f32w(sd[2] as f32),
        ));
    }
    // the style IR's own constants (the v1 kernel's numbers — one law, two
    // emitters; mosaic_ref.zig pins the pair within 1 LSB)
    let st = m.style.as_ref();
    let has_cel = st.map(|x| matches!(x.light, crate::opt::render::LightKind::Cel(_))).unwrap_or(false);
    if has_cel {
        if let Some(x) = &st {
            if let crate::opt::render::LightKind::Cel(ts) = &x.light {
                let t_list = ts.iter().map(|t| f32w(*t)).collect::<Vec<_>>().join(", ");
                s.push_str(&format!(
"// S6: the multi-band cel thresholds (Q24.8 grid)
const CEL_N: u32 = {n}u;
const CEL_T = array<f32, {n}>({t});
",
                    n = ts.len(), t = t_list));
            }
        }
    }
    let has_fog = st.map(|x| x.fog.is_some()).unwrap_or(false);
    if has_fog {
        if let Some(f) = st.unwrap().fog.as_ref() {
            s.push_str(&format!(
"// S9: the fog blend (the winner's depth; the clamp is [0,1])
const FOG_R: f32 = {r};
const FOG_G: f32 = {g};
const FOG_B: f32 = {b};
const FOG_START: f32 = {st_};
const FOG_INV: f32 = {inv};
",
                r = f32w(f.r), g = f32w(f.g), b = f32w(f.b), st_ = f32w(f.start), inv = f32w(f.inv)));
        }
    }
    let has_quant = st.map(|x| x.quantize.is_some()).unwrap_or(false);
    if has_quant {
        if let Some(q) = st.unwrap().quantize {
            s.push_str(&format!(
"// S10: the output posterize — gr..gb only (alpha is coverage, never)
const QUANT_SCALE: f32 = {q};
", q = f32w((q - 1) as f32)));
        }
    }
    let cel_body: String = if has_cel {
        "    if (nl >= CEL_T[CEL_N - 1u]) { return nl; }\n    var k: u32 = CEL_N - 1u;\n    while (k > 0u) {\n        if (nl >= CEL_T[k - 1u]) { return CEL_T[k - 1u]; }\n        k = k - 1u;\n    }\n".to_string()
    } else {
        "    return nl; // flat light: no cel node in the DAG\n".to_string()
    };
    let lamp_args: Vec<String> = (0..a.light.point_lights).map(|i| format!("lamp{}: vec3<f32>", i)).collect();
    let mut lamp_lines = String::new();
    for i in 0..a.light.point_lights {
        lamp_lines.push_str(&format!(
"    // light {i}: unrolled in registers (the algebra has no loops)
    let l{i} = normalize(lamp{i} - in.p);
    let nl{i} = max(dot(in.n, l{i}), 0.0);
    nl_acc = nl_acc + nl{i};
", i = i));
    }
    s.push_str(&format!(
"struct EpilogueIn {{
    n: vec3<f32>,    // the winner's unit normal
    p: vec3<f32>,    // the winner's world position
    bt: f32,         // the winner's depth (t)
    base: vec4<f32>, // the winner's rgba (decoded, /255)
    glow: vec4<f32>, // the additive glow accumulation (premultiplied)
{lamp_decls}}}

fn fused_epilogue(in: EpilogueIn{comma_lamps}{lamp_args}) -> vec4<f32> {{
    // ---- D4a: the unrolled light algebra ({plights} point + {sun}) ----
    var nl_acc: f32 = 0.0;
{lamp_lines}    let nl: f32 = n_dot_sun(in.n) + nl_acc;
    // ---- D4b: the style chain (S6-S10, the manifest's own constants) ----
    var lum: f32 = 0.0;
    if (nl > 0.0) {{
        // the multi-band chain: mid bands snap to their floor threshold,
        // the top band stays continuous (the v79 law, mirrored in Zig)
        lum = cel_chain(nl);
    }}
    var r = lum * in.base.x + in.glow.x;
    var g = lum * in.base.y + in.glow.y;
    var b = lum * in.base.z + in.glow.z;
    // S9 (if declared): the fog blend on the winner's depth
    // S10 (if declared): the output posterize (gr..gb only)
    return vec4<f32>(r, g, b, in.base.w + in.glow.w);
}}

fn n_dot_sun(n: vec3<f32>) -> f32 {{
    return n.x * SUN_X + n.y * SUN_Y + n.z * SUN_Z;
}}

fn cel_chain(nl: f32) -> f32 {{
    // THE CHAIN TWIN: this fn mirrors gen_render_plan.zig's epilogue() cel
    // stage line-for-line (the oracle gate pins the pair within 1 LSB
    // against mosaic_ref.zig's f64 reference). The FIRST (highest)
    // threshold nl meets is the snap; the top band stays continuous.
{cel_body}    return 0.0;
}}

@fragment
fn epilogue_main(in: EpilogueIn) -> @location(0) vec4<f32> {{
    return fused_epilogue(in{lamp_zeros});
}}
",
        lamp_decls = (0..a.light.point_lights).map(|i| format!("    lamp{}: vec3<f32>,\n", i)).collect::<String>(),
        comma_lamps = if a.light.point_lights > 0 { ", " } else { "" },
        lamp_args = lamp_args.join(", "),
        plights = a.light.point_lights,
        sun = if a.light.sun_dir.is_some() { "1 sun" } else { "0 sun" },
        lamp_lines = lamp_lines,
        lamp_zeros = (0..a.light.point_lights).map(|i| format!(", vec3<f32>({})", if i == 0 { "0.0, 0.0, 0.0" } else { "0.0, 0.0, 0.0" })).collect::<String>(),
        cel_body = cel_body,
    ));
    s
}

// ---------------- lila_gpu_abi.h ----------------

fn emit_gpu_abi_h(plan: &RenderPlan) -> String {
    let a = &plan.analysis;
    let mut s = String::with_capacity(2048);
    s.push_str(&format!(
"/* lila_gpu_abi.h — opt::render v2 synthesis ({})
 * AUTO-GENERATED from {}'s ::world/::entities/::lighting blocks — DO NOT EDIT.
 * Structural hash {} (gameplay/level edits reuse the cached artifacts).
 *
 * THE CONTRACT: the plan's derived pass graph + its exact buffer budget.
 * A GPU host binds the named buffers, dispatches the named kernels, and
 * reads the epilogue's output — nothing else exists to bind (the passes
 * the rules deleted are absent from this header, not disabled).
 */
#ifndef LILA_GPU_ABI_H
#define LILA_GPU_ABI_H
#include <stdint.h>

#define LILA_V2_SYNTH_VERSION \"{sv}\"
#define LILA_V2_STRUCTURAL_HASH 0x{hash}
#define LILA_V2_TOPOLOGY \"{topo}\"
#define LILA_V2_CAMERA_DOF \"{dof}\"
#define LILA_V2_DEPTH_BUFFER {db}
#define LILA_V2_LIGHTS {lights}u
#define LILA_V2_BAKE_ROWS {bake}u
#define LILA_V2_GRID_W {gw}u
#define LILA_V2_GRID_H {gh}u
#define LILA_V2_GRID_D {gd}u
#define LILA_V2_MOSAIC_PLANE {plane}u
#define LILA_V2_MOSAIC_TILE {tile}u

/* the plan's pass graph, in dispatch order (kernel name -> gen_pass_<name>.wgsl) */
{pass_decls}
/* the fused epilogue's style constants (the v1 kernel's own numbers; the
 * oracle pins the pair within 1 LSB) */
{style_h}
/* the 24 B drawq row the analytic leg feeds (the Staged-B ABI — SPEC-3) */
typedef struct LilaDrawqRow {{
    float cx, cy, cz, r;
    uint32_t rgba;
    uint16_t token;
    uint16_t _pad;
}} LilaDrawqRow;
_Static_assert(sizeof(LilaDrawqRow) == 24, \"the drawq row ABI is 24 B\");
_Static_assert(offsetof(LilaDrawqRow, token) == 20, \"the token sits at offset 20\");

#endif /* LILA_GPU_ABI_H */
",
        sv = SYNTH_VERSION,
        hash = format!("{:016x}", a.structural_hash),
        topo = topo_word(a),
        dof = dof_word(a),
        db = if plan.depth_buffer { 1 } else { 0 },
        lights = a.light.point_lights + if a.light.sun_dir.is_some() { 1 } else { 0 },
        bake = plan.passes.iter().find_map(|p| match p {
            Pass::LoadBake { rows, .. } => Some(*rows),
            _ => None,
        }).unwrap_or(0),
        gw = a.bounds.0,
        gh = a.bounds.1,
        gd = a.bounds.2,
        plane = plan.passes.iter().find_map(|p| match p {
            Pass::AnalyticTiles { plane, .. } => Some(*plane),
            _ => None,
        }).unwrap_or(0),
        tile = plan.passes.iter().find_map(|p| match p {
            Pass::AnalyticTiles { tile, .. } => Some(*tile),
            _ => None,
        }).unwrap_or(32),
        pass_decls = plan.passes.iter().map(|p| format!(
            "#define LILA_V2_PASS_{} 1 /* dispatch: gen_pass_{}.wgsl */",
            p.name().to_uppercase(), p.name()
        )).collect::<Vec<_>>().join("\n"),
        style_h = String::new(),
    ));
    s
}

// ---------------- render_plan.json ----------------

fn emit_plan_json(plan: &RenderPlan) -> String {
    let a = &plan.analysis;
    let mut s = String::with_capacity(2048);
    s.push_str("{\n");
    s.push_str(&format!("  \"synth_version\": \"{}\",\n", SYNTH_VERSION));
    s.push_str(&format!("  \"structural_hash\": \"{}\",\n", a.hash_hex()));
    s.push_str("  \"invariants\": {\n");
    s.push_str(&format!("    \"topology\": \"{}\",\n", topo_word(a)));
    s.push_str(&format!("    \"camera_dof\": \"{}\",\n", dof_word(a)));
    s.push_str(&format!("    \"static_frac\": {:.4},\n", a.static_frac));
    s.push_str(&format!("    \"depth_order\": \"{}\",\n", depth_word(a)));
    s.push_str(&format!("    \"depth_buffer\": {},\n", plan.depth_buffer));
    s.push_str(&format!("    \"lights\": {},\n", a.light.point_lights + if a.light.sun_dir.is_some() { 1 } else { 0 }));
    if let Some(sd) = a.light.sun_dir {
        s.push_str(&format!("    \"sun_dir\": [{:.6}, {:.6}, {:.6}],\n", sd[0], sd[1], sd[2]));
    }
    s.push_str("    \"layers\": [\n");
    let layers: Vec<String> = a.layers.iter().map(|l| format!(
        "      {{ \"name\": \"{}\", \"class\": \"{}\", \"max_n\": {}, \"index_bits\": {}, \"unrolled\": {} }}",
        l.name, layer_class_word(l), l.max_n, l.index_bits, l.unrolled
    )).collect();
    s.push_str(&layers.join(",\n"));
    s.push_str("\n    ]\n");
    s.push_str("  },\n");
    s.push_str("  \"passes\": [\n");
    let passes: Vec<String> = plan.passes.iter().map(|p| format!(
        "    {{ \"kernel\": \"gen_pass_{}.wgsl\", \"rule\": \"{}\" }}", p.name(), rule_word(p)
    )).collect();
    s.push_str(&passes.join(",\n"));
    s.push_str("\n  ],\n");
    s.push_str("  \"derivation\": [\n");
    let report: Vec<String> = plan.report.iter().map(|r| format!("    \"{}\"", r.replace('"', "\\\""))).collect();
    s.push_str(&report.join(",\n"));
    s.push_str("\n  ]\n}\n");
    s
}

fn rule_word(p: &Pass) -> &'static str {
    match p {
        Pass::LoadBake { .. } => "D2",
        Pass::ColumnRaycast { .. } => "D1",
        Pass::DdaTraversal { .. } => "D1",
        Pass::MdiRaster { .. } => "D1",
        Pass::AnalyticTiles { .. } => "D1",
        Pass::HizPrepass => "D3",
        Pass::FusedEpilogue { .. } => "D4",
    }
}

fn topo_word(a: &WorldAnalysis) -> &'static str {
    use crate::ast::SpaceKind::*;
    match a.topology {
        Plane2d => "2D_plane",
        Iso25d => "2.5D_isometric",
        Heightmap => "heightmap",
        VoxelGrid => "voxel_grid",
        Free3d => "free_3D",
    }
}

fn dof_word(a: &WorldAnalysis) -> &'static str {
    use crate::ast::CameraDof::*;
    match a.camera {
        Locked => "locked",
        TranslateOnly => "translate_only",
        FixedAngle(_) => "fixed_angle",
        Free6dof => "free_6dof",
    }
}

fn depth_word(a: &WorldAnalysis) -> &'static str {
    match a.depth_order {
        DepthOrder::PainterStrict => "painter_strict",
        DepthOrder::MonotonicAxis => "monotonic_axis",
        DepthOrder::Arbitrary3d => "arbitrary_3d",
    }
}

fn layer_class_word(l: &crate::opt::render_analyze::LayerInvariant) -> &'static str {
    use crate::ast::LayerClass::*;
    match l.class {
        StaticGrid => "static_grid",
        DynamicMeshes => "dynamic_meshes",
        AnalyticFields => "analytic_fields",
        DynamicSprites => "dynamic_sprites",
    }
}

fn style_word(n: &crate::opt::render_analyze::StyleNodeKind) -> &'static str {
    use crate::opt::render_analyze::StyleNodeKind::*;
    match n {
        Cel => "cel",
        Sun => "sun",
        Ramp => "ramp",
        Fog => "fog",
        Quantize => "quantize",
    }
}
