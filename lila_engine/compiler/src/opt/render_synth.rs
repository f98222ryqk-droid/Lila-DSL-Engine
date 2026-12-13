//! render_synth.rs — v83 OPT_RENDER v2, STAGE 2: the Rendering Method
//! Synthesizer (docs/OPT_RENDER.md section 14).
//!
//! Instead of picking from a fixed list of renderers, the synthesizer
//! COMPOSES a bespoke pass graph + traversal kernel from the six
//! structural invariants (render_analyze.rs) by deterministic derivation
//! rules. Every rule DELETES work the game provably cannot need — the
//! eliminated passes never exist in the plan, so the emitted shaders have
//! zero runtime feature flags (every line executes unconditionally for
//! THAT game):
//!
//!   D1 TOPOLOGY -> TRAVERSAL SYNTHESIS
//!     heightmap + fixed_tilt   -> a column-stepping horizon raycaster
//!                                  (zero triangles, zero Z-buffer)
//!     voxel_grid               -> bitmask-skipping 3D DDA traversal
//!     free_3D + dynamic_meshes -> hardware MDI triangle rasterization
//!                                  (drawIndexedIndirect) reading LILA's
//!                                  SoA transforms directly
//!     analytic_fields          -> the tiled analytic solver for the EXACT
//!                                  field equations present (the v78
//!                                  mosaic module — one solver, any mix)
//!
//!   D2 MUTABILITY -> THE STATIC/DYNAMIC SPLIT
//!     static rows > 50% of the world volume -> a PASS 0 load-time bake
//!     (visibility/shadow/albedo atlas); per-frame GPU work is restricted
//!     strictly to the dynamic overlay.
//!
//!   D3 OCCLUSION -> DEPTH & CULLING ELIMINATION
//!     painter_strict or monotonic_axis (camera + topology GUARANTEE
//!     back-to-front) -> the depth buffer AND the Hi-Z pass are DELETED.
//!     arbitrary_3d with high depth complexity -> a Hi-Z depth pre-pass
//!     precedes shading.
//!
//!   D4 SHADING + STYLE -> ONE FUSED EPILOGUE
//!     the exact light count (unrolled in registers, zero light loops) +
//!     the style DAG compile to ONE register-resident WGSL epilogue —
//!     zero G-buffer writes, zero intermediate VRAM textures, zero
//!     post-process passes.

use crate::opt::render_analyze::{
    DepthOrder, LayerInvariant, LightInvariant, StyleNodeKind, Traversal, WorldAnalysis,
};
use crate::ast::LayerClass;

/// The bump every emitted plan carries (a plan from an older synthesizer
/// never silently reuses a cache entry — the same law as EMITTER_VERSION).
pub const SYNTH_VERSION: &str = "v83";

/// One derived pass in the bespoke graph. Each variant names the exact
/// kernel the emitter stamps (gen_pass_<name>.wgsl) — never a flag.
#[derive(Debug, Clone, PartialEq)]
pub enum Pass {
    /// D2: the 1-time load bake of the static partition (a compressed
    /// visibility/albedo atlas; runs at load, never per frame)
    LoadBake {
        /// static rows baked (the exact N — the atlas is sized to it)
        rows: u32,
        /// the baked layers' names (order = declaration order)
        layers: Vec<String>,
    },
    /// D1 heightmap: the column-stepping horizon raycaster
    ColumnRaycast {
        /// the heightfield's (w, h) in cells (the traversal grid)
        grid: (u32, u32),
    },
    /// D1 voxel: the bitmask-skipping DDA traversal
    DdaTraversal {
        /// the lattice's (w, h, d) in cells
        grid: (u32, u32, u32),
    },
    /// D1 free-3D: MDI triangle rasterization over the SoA transforms
    MdiRaster {
        /// the exact instance budget (the indirect buffer's N)
        max_instances: u32,
        /// u8 or u16 instance indices (the cardinality pin)
        index_bits: u8,
    },
    /// D1 analytic: the tiled analytic solver (the v78 mosaic module —
    /// the ABI-8 drop-in already emitted by the v1 path)
    AnalyticTiles {
        /// the solver's plane cap (the render manifest's max_prims)
        plane: u32,
        /// the tile edge (ABI-pinned 32)
        tile: u32,
    },
    /// D3: the Hi-Z depth pre-pass (ONLY when depth complexity demands it)
    HizPrepass,
    /// D4: the fused lighting+style epilogue — ONE ALU chain, always the
    /// LAST pass; reads the winner's (t, id, n·l) and writes the final
    /// color (zero G-buffer, zero intermediate textures)
    FusedEpilogue {
        /// the unrolled light count (sun + N point lights)
        lights: u32,
        /// soft penumbra model (the sun's shadow term)
        soft_penumbra: bool,
        /// the style chain's nodes in application order
        nodes: Vec<StyleNodeKind>,
    },
}

impl Pass {
    /// The pass's kernel name (the emitted artifact's stem).
    pub fn name(&self) -> &'static str {
        match self {
            Pass::LoadBake { .. } => "bake",
            Pass::ColumnRaycast { .. } => "raycast",
            Pass::DdaTraversal { .. } => "dda",
            Pass::MdiRaster { .. } => "mdi",
            Pass::AnalyticTiles { .. } => "analytic",
            Pass::HizPrepass => "hiz",
            Pass::FusedEpilogue { .. } => "epilogue",
        }
    }
}

/// THE RENDER PLAN — the bespoke graph the emitter stamps.
#[derive(Debug, Clone)]
pub struct RenderPlan {
    /// the analysis the plan derived from (the six invariants + hash)
    pub analysis: WorldAnalysis,
    /// the derived passes, in execution order (bake first, epilogue last)
    pub passes: Vec<Pass>,
    /// D3's verdict: is the depth buffer in the plan at all?
    pub depth_buffer: bool,
    /// D2's verdict: does the static bake exist?
    pub has_bake: bool,
    /// the register-unrolled loop count (layers with N <= 64)
    pub unrolled_layers: u32,
    /// the plan's own derivation report (human-readable, printed once)
    pub report: Vec<String>,
}

/// THE SYNTHESIZER — the deterministic rules, one function, no guesses.
/// The render manifest's `max_prims`/`tile` ride in for the analytic leg
/// (the v1 emission already owns those numbers; D1 reuses them, never
/// re-derives).
pub fn synthesize(a: WorldAnalysis, plane: u32, tile: u32) -> Result<RenderPlan, String> {
    let mut report: Vec<String> = Vec::new();
    let mut passes: Vec<Pass> = Vec::new();

    // ---- D2: the static/dynamic split (the bake is a derived PASS, not a
    // flag — static rows > 50% of the declared world volume) ----
    let static_layers: Vec<&LayerInvariant> =
        a.layers.iter().filter(|l| l.class == LayerClass::StaticGrid).collect();
    let has_bake = a.static_frac > 0.5 && !static_layers.is_empty();
    if has_bake {
        let rows: u32 = static_layers.iter().map(|l| l.max_n).sum();
        passes.push(Pass::LoadBake { rows, layers: static_layers.iter().map(|l| l.name.clone()).collect() });
        report.push(format!(
            "D2: {} static rows ({:.0}% of the world) -> PASS 0 load-time bake; per-frame work is the dynamic overlay only",
            rows,
            a.static_frac * 100.0
        ));
    } else if !static_layers.is_empty() {
        report.push(format!(
            "D2: {:.0}% static — under the bake threshold; the whole world stays per-frame",
            a.static_frac * 100.0
        ));
    } else {
        report.push("D2: fully dynamic world — no bake pass exists".to_string());
    }

    // ---- D1: topology -> traversal (the analytic layer rides the v78
    // solver in EVERY topology; the family kernel feeds it) ----
    match a.traversal {
        Traversal::SpriteStream => {
            report.push("D1: 2D_plane -> the sprite stream (the engine's classic path; no traversal kernel derived)".to_string());
        }
        Traversal::ColumnRaycast => {
            passes.push(Pass::ColumnRaycast { grid: (a.bounds.0, a.bounds.1) });
            report.push(format!(
                "D1: heightmap + {} -> column-stepping horizon raycaster (zero triangles, zero Z-buffer)",
                dof_word(&a)
            ));
        }
        Traversal::DdaTraversal => {
            passes.push(Pass::DdaTraversal { grid: a.bounds });
            report.push("D1: voxel_grid -> bitmask-skipping 3D DDA traversal".to_string());
        }
        Traversal::MdiRaster => {
            let mesh_layers: Vec<&LayerInvariant> =
                a.layers.iter().filter(|l| l.class == LayerClass::DynamicMeshes).collect();
            let max_instances: u32 = mesh_layers.iter().map(|l| l.max_n).sum();
            let index_bits = mesh_layers.iter().map(|l| l.index_bits).max().unwrap_or(16);
            passes.push(Pass::MdiRaster { max_instances, index_bits });
            report.push(format!(
                "D1: free_3D + dynamic_meshes -> MDI raster ({} instances, u{} indices, reads the SoA transforms directly)",
                max_instances, index_bits
            ));
        }
        Traversal::AnalyticTiles => {
            passes.push(Pass::AnalyticTiles { plane, tile });
            report.push(format!(
                "D1: analytic_fields -> the tiled analytic solver (the v78 module: plane {}, tile {})",
                plane, tile
            ));
        }
    }

    // ---- D3: occlusion -> depth & culling elimination ----
    let depth_buffer = match a.depth_order {
        DepthOrder::PainterStrict => {
            report.push("D3: painter_strict (camera+topology guarantee the order) -> the depth buffer AND Hi-Z are DELETED".to_string());
            false
        }
        DepthOrder::MonotonicAxis => {
            report.push("D3: monotonic_axis (one counting-sort key replaces the depth test) -> the depth buffer is DELETED".to_string());
            false
        }
        DepthOrder::Arbitrary3d => {
            // the Hi-Z pre-pass only pays at high depth complexity: more
            // than one mesh-bearing layer (the multi-layer overlap case)
            let mesh_layers = a.layers.iter().filter(|l| l.class == LayerClass::DynamicMeshes).count();
            if mesh_layers >= 2 {
                passes.push(Pass::HizPrepass);
                report.push("D3: arbitrary_3d + multi-layer depth complexity -> a Hi-Z depth pre-pass precedes shading".to_string());
            } else {
                report.push("D3: arbitrary_3d, single-layer complexity -> the depth buffer stays; no Hi-Z (it would not pay)".to_string());
            }
            true
        }
    };

    // ---- D4: shading + style -> the ONE fused epilogue ----
    let lights = a.light.point_lights + if a.light.sun_dir.is_some() { 1 } else { 0 };
    passes.push(Pass::FusedEpilogue {
        lights,
        soft_penumbra: a.light.soft_penumbra,
        nodes: a.light.style_nodes.clone(),
    });
    report.push(format!(
        "D4: {} light(s) unrolled in registers + {} style node(s) -> ONE fused epilogue (zero G-buffer, zero intermediate VRAM, zero post passes)",
        lights,
        a.light.style_nodes.len()
    ));

    let unrolled_layers = a.layers.iter().filter(|l| l.unrolled).count() as u32;
    if unrolled_layers > 0 {
        report.push(format!(
            "I4: {} layer(s) at N <= 64 -> register-unrolled loops (zero loop overhead)",
            unrolled_layers
        ));
    }

    Ok(RenderPlan { analysis: a, passes, depth_buffer, has_bake, unrolled_layers, report })
}

fn dof_word(a: &WorldAnalysis) -> &'static str {
    use crate::ast::CameraDof::*;
    match a.camera {
        Locked => "locked camera",
        TranslateOnly => "translate-only camera",
        FixedAngle(_) => "fixed tilt",
        Free6dof => "free camera",
    }
}

/// The fused-epilogue ALU chain in source order — the contract the
/// mosaic_ref.zig oracle and the emitted WGSL must agree on BIT-LEVEL
/// (the D4 law):  nl = n.SUN -> cel bands -> ramp lerp -> fog blend ->
/// quantize. Nodes absent from the style DAG are absent here (the chain
/// is the DAG, not a superset).
pub fn epilogue_chain(nodes: &[StyleNodeKind]) -> Vec<&'static str> {
    let mut v = Vec::new();
    for n in nodes {
        v.push(match n {
            StyleNodeKind::Cel => "nl -> cel bands (squared tests + sign guard)",
            StyleNodeKind::Sun => "nl = dot(n, SUN) — the baked normalized dir",
            StyleNodeKind::Ramp => "ramp lerp (the slope-sized LUT)",
            StyleNodeKind::Fog => "fog blend on the winner's depth (t in [start, end])",
            StyleNodeKind::Quantize => "quantize gr..gb to the levels grid (alpha never)",
        });
    }
    v
}

// ---------------- the synthesizer's own gates ----------------

#[cfg(test)]
mod tests {
    use super::*;
    use crate::opt::render_analyze::analyze;
    use crate::parser::Parser;

    fn plan_for(src: &str) -> RenderPlan {
        let (toks, atoms) = crate::lexer::Lexer::new(src).tokenize().expect("lex");
        let mut p = Parser::new(toks, atoms);
        let prog = p.parse_program().expect("parse");
        let a = analyze(&prog, "test.lila").expect("analyze");
        synthesize(a, 224, 32).expect("synthesize")
    }

    const ISO_WORLD: &str = r#"
game { title: "W" width: 96 height: 64 wrap: false }
world { space: iso_2_5d; camera: fixed_angle(35); bounds: 128 96 24; }
entities { terrain: static_grid(2048); actors: dynamic_sprites(64); vfx: analytic_fields(32); }
lighting { sun: directional(-4, -8, -3, soft_penumbra); lamps: dynamic_point(4); }
style #toon { light: cel 0.35; sun: 1 2 1; }
render #scene { prim sphere orbs (64); prim glow sparks (32); style: #toon; max_prims: 224; }
fn update() {}
fn draw() {}
"#;

    #[test]
    fn the_iso_world_plan_deletes_the_depth_buffer() {
        let plan = plan_for(ISO_WORLD);
        // D2: the bake exists (2048/2144 static)
        assert!(plan.has_bake);
        assert!(matches!(plan.passes[0], Pass::LoadBake { rows: 2048, .. }));
        // D1: analytic tiles (the v78 solver)
        assert!(plan.passes.iter().any(|p| matches!(p, Pass::AnalyticTiles { plane: 224, tile: 32 })));
        // D3: monotonic axis — NO depth buffer anywhere in the plan
        assert!(!plan.depth_buffer);
        assert!(!plan.passes.iter().any(|p| matches!(p, Pass::HizPrepass)));
        // D4: the fused epilogue is the LAST pass, 5 lights unrolled
        let last = plan.passes.last().expect("the epilogue");
        assert!(matches!(last, Pass::FusedEpilogue { lights: 5, soft_penumbra: true, .. }));
        // I4: the 64- and 32-row layers unroll (N <= 64)
        assert_eq!(plan.unrolled_layers, 2);
    }

    #[test]
    fn free3d_multi_layer_earns_hiz_and_mdi() {
        let src = ISO_WORLD
            .replace("space: iso_2_5d", "space: free_3D")
            .replace("camera: fixed_angle(35)", "camera: free_6dof")
            .replace("terrain: static_grid(2048); actors: dynamic_sprites(64); vfx: analytic_fields(32);",
                     "terrain: static_grid(2048); mechs: dynamic_meshes(64); props: dynamic_meshes(16); vfx: analytic_fields(32);");
        let plan = plan_for(&src);
        // D1: MDI with 80 instances over u8 indices
        assert!(plan.passes.iter().any(|p| matches!(p, Pass::MdiRaster { max_instances: 80, index_bits: 8 })));
        // D3: arbitrary_3d + two mesh layers -> depth buffer + Hi-Z
        assert!(plan.depth_buffer);
        assert!(plan.passes.iter().any(|p| matches!(p, Pass::HizPrepass)));
    }

    #[test]
    fn heightmap_gets_the_column_raycast_and_no_bake_below_threshold() {
        let src = ISO_WORLD
            .replace("space: iso_2_5d", "space: heightmap")
            .replace("terrain: static_grid(2048);", "terrain: static_grid(32);");
        // 32/2144 = 1.5% static — under the bake threshold
        let plan = plan_for(&src);
        assert!(!plan.has_bake);
        assert!(plan.passes.iter().any(|p| matches!(p, Pass::ColumnRaycast { grid: (128, 96) })));
        assert!(!plan.depth_buffer); // heightmap + fixed angle = monotonic
    }

    #[test]
    fn the_epilogue_chain_is_the_style_dag_not_a_superset() {
        let plan = plan_for(ISO_WORLD);
        let ep = plan.passes.iter().find_map(|p| match p {
            Pass::FusedEpilogue { nodes, .. } => Some(nodes.clone()),
            _ => None,
        }).expect("epilogue");
        let chain = epilogue_chain(&ep);
        assert_eq!(chain.len(), 2); // cel + sun only (no ramp/fog/quantize declared)
        assert!(chain[0].starts_with("nl -> cel"));
        // the full node set chains in application order
        let full = epilogue_chain(&[
            StyleNodeKind::Sun,
            StyleNodeKind::Cel,
            StyleNodeKind::Ramp,
            StyleNodeKind::Fog,
            StyleNodeKind::Quantize,
        ]);
        assert_eq!(full.len(), 5);
        assert!(full[3].starts_with("fog"));
    }
}
