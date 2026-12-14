//! render_analyze.rs — v83 OPT_RENDER v2, STAGE 1: the Structural World
//! Analyzer (docs/OPT_RENDER.md section 14).
//!
//! THE THESIS: the compiler inspects the game's STATIC world constraints
//! and derives the six mathematical invariants every later decision hangs
//! on — WHAT EXISTS, never HOW to draw it. The Rendering Method
//! Synthesizer (render_synth.rs) turns these into a bespoke pass graph;
//! the emitter stamps the zero-overhead glue. The invariants are also the
//! STRUCTURAL HASH (the cache key): gameplay/level edits reuse the cached
//! artifacts in <50 ms because the key covers the STRUCTURE, not the
//! bytes.
//!
//! THE SIX INVARIANTS (each unlocks a family of eliminations):
//!   1. Coordinate Topology  — 2D_plane | 2.5D_isometric | heightmap |
//!      voxel_grid | free_3D: eliminates unused axes, perspective
//!      matrices, or general 3D traversal.
//!   2. Camera DOF — locked | translate_only | fixed_angle | free_6dof:
//!      enables screen-space reprojection, fixed-axis sorting, or
//!      horizon-ray casting.
//!   3. Mutability Partition — the static/dynamic row split: a 1-time
//!      load bake + a thin dynamic overlay (D2).
//!   4. Cardinality & Bounds — exact MAX_N per layer: u8 vs u16 indices,
//!      unrolled loops when N <= 64.
//!   5. Occlusion & Depth Order — painter_strict | monotonic_axis |
//!      arbitrary_3d: drops the Z-buffer entirely when the camera and
//!      topology GUARANTEE strict back-to-front order.
//!   6. Shading & Light Algebra — the exact light count + the style DAG:
//!      unrolls every light into registers; fuses lighting + style into
//!      ONE ALU chain (D4).

use crate::ast::{CameraDof, LayerClass, Program, SpaceKind};
use std::time::Instant;

/// The transform class an ANALYTIC ARM specializes to (opt::render slice 1).
///
/// The class is a property of the BODY's own symmetry, not of a flag:
///   * `Translate` — the body looks the same from every direction (sphere,
///     glow): no rotation term exists, so the arm emits none,
///   * `Yaw` — one axis is the body's own (capsule, cylinder): a heading
///     about the body axis is the whole rotation, and the arm folds it to
///     the 2x2 form (cos = 1 - 2qz^2, sin = 2 qz qw — no trig call),
///   * `Rotor3d` — three distinct axes (box, mesh): the unit rotor's nine
///     matrix entries carry the orientation, and only a meshlet arm ever
///     materializes a 4x4.
///
/// A camera that cannot rotate (locked / translate-only) narrows every body
/// to `Translate`; a fixed-angle camera narrows everything to `Yaw`.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum TransformClass {
    Translate,
    Yaw,
    Rotor3d,
}

/// Derive one arm's transform class from the kind's symmetry and the
/// camera's DOF (None = the manifest carried no world block; the kind's own
/// symmetry decides).
pub fn transform_class_for(kind: &str, camera: Option<CameraDof>) -> TransformClass {
    use crate::ast::CameraDof as C;
    let by_symmetry = match kind {
        // isotropic bodies
        "sphere" | "glow" => TransformClass::Translate,
        // one axis is the body's own
        "capsule" | "cylinder" => TransformClass::Yaw,
        // three distinct axes
        "box" | "mesh" => TransformClass::Rotor3d,
        // v95: a text cell is screen space — it carries no rotation at all
        "glyph" => TransformClass::Translate,
        // an unknown spelling cannot be specialized — the general class
        _ => TransformClass::Rotor3d,
    };
    match camera {
        Some(C::Locked) | Some(C::TranslateOnly) => TransformClass::Translate,
        Some(C::FixedAngle(_)) => {
            if by_symmetry == TransformClass::Rotor3d {
                TransformClass::Yaw
            } else {
                by_symmetry
            }
        }
        _ => by_symmetry,
    }
}

/// The five traversal families D1 derives from (the topology's word).
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Traversal {
    /// 2D_plane: the engine's classic sprite stream (nothing to derive)
    SpriteStream,
    /// heightmap + fixed tilt: column-stepping horizon raycaster (zero
    /// triangles, zero Z-buffer)
    ColumnRaycast,
    /// voxel_grid: bitmask-skipping 3D DDA traversal
    DdaTraversal,
    /// free_3D + dynamic meshes: hardware MDI triangle rasterization
    /// reading LILA's SoA transforms directly
    MdiRaster,
    /// analytic fields: the tiled analytic solver for the EXACT field
    /// equations present (the v78 mosaic module — one generated solver,
    /// any mixture of sphere/glow/capsule/box)
    AnalyticTiles,
}

/// The depth-order contract D3 derives from.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum DepthOrder {
    /// camera/topology guarantee strict back-to-front (painter's order) —
    /// the Z-buffer and Hi-Z are DELETED from the plan
    PainterStrict,
    /// one monotonic axis (the iso/heightmap y- or z-order) — a counting
    /// sort on ONE integer key replaces the depth buffer
    MonotonicAxis,
    /// arbitrary 3D — the depth buffer stays; high depth complexity adds
    /// the Hi-Z pre-pass
    Arbitrary3d,
}

/// Invariant 3 + 4 fused: the per-layer partition with exact bounds.
#[derive(Debug, Clone)]
pub struct LayerInvariant {
    pub name: String,
    pub class: LayerClass,
    pub max_n: u32,
    /// the index bit-width the plan pins for this layer's rows (8 or 16)
    pub index_bits: u8,
    /// true when the whole loop is register-unrollable (N <= 64)
    pub unrolled: bool,
}

/// Invariant 6: the light algebra + the style DAG (the fused epilogue's
/// shape — D4's input).
#[derive(Debug, Clone)]
pub struct LightInvariant {
    /// normalized sun direction (None = no sun declared)
    pub sun_dir: Option<[f64; 3]>,
    /// soft penumbra shadow model vs hard
    pub soft_penumbra: bool,
    /// exact dynamic point-light bound (unrolled in registers)
    pub point_lights: u32,
    /// the style DAG's node count (cel/fog/quantize/ramp/sun — the v79
    /// vocabulary; the epilogue fuses ALL of it into one chain)
    pub style_nodes: Vec<StyleNodeKind>,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum StyleNodeKind {
    /// `light: cel <ts>...` (1..=8 bands)
    Cel,
    /// `sun: ax ay az` (the baked normalized dir)
    Sun,
    /// `ramp: curve {...}` (the slope-sized LUT)
    Ramp,
    /// `fog: 0xRRGGBB start end` (the depth blend)
    Fog,
    /// `quantize: N` (the output posterize)
    Quantize,
}

/// THE ANALYSIS — the six invariants + the structural hash.
#[derive(Debug, Clone)]
pub struct WorldAnalysis {
    pub cart: String,
    /// 1. topology (as declared, plus the derived traversal word)
    pub topology: SpaceKind,
    /// 2. camera DOF (as declared)
    pub camera: CameraDof,
    /// 3+4. the mutability partition with exact bounds
    pub layers: Vec<LayerInvariant>,
    /// static fraction (0.0 = fully dynamic; 1.0 = fully static)
    pub static_frac: f64,
    /// 5. the depth-order contract
    pub depth_order: DepthOrder,
    /// 6. the light algebra + style DAG
    pub light: LightInvariant,
    /// the derived traversal (D1's word — carried for the synthesizer)
    pub traversal: Traversal,
    /// the tight world envelope (defaults to the game screen)
    pub bounds: (u32, u32, u32),
    /// THE STRUCTURAL HASH: only the six invariants feed it — gameplay and
    /// level edits keep the key (the <50 ms cache-hit loop)
    pub structural_hash: u64,
}

/// FNV-1a 64 (the engine's own hash — the same law core.zig and
/// lila_aot_bridge use; one hash family across the whole stack).
fn fnv1a64(bytes: &[u8]) -> u64 {
    let mut h: u64 = 0xcbf29ce484222325;
    for &b in bytes {
        h ^= b as u64;
        h = h.wrapping_mul(0x100000001b3);
    }
    h
}

/// The structural hash's canonical serialization — the SIX invariants,
/// NOTHING else (no cart path, no style literal values, no entity
/// fields). Deterministic, versioned: the analyzer's derivation rules are
/// part of the key (a new rule set = a new cache generation).
fn structural_bytes(a: &WorldAnalysis) -> Vec<u8> {
    let mut b: Vec<u8> = Vec::with_capacity(128);
    b.extend_from_slice(b"WRld"); // the v2 structural domain tag
    b.extend_from_slice(&[2]); // the analyzer's derivation version
    b.extend_from_slice(&[match a.topology {
        SpaceKind::Plane2d => 0,
        SpaceKind::Iso25d => 1,
        SpaceKind::Heightmap => 2,
        SpaceKind::VoxelGrid => 3,
        SpaceKind::Free3d => 4,
    }]);
    b.extend_from_slice(&[match a.camera {
        CameraDof::Locked => 0,
        CameraDof::TranslateOnly => 1,
        CameraDof::FixedAngle(_) => 2, // the ANGLE is visual, not structural
        CameraDof::Free6dof => 3,
    }]);
    for l in &a.layers {
        b.extend_from_slice(l.name.as_bytes());
        b.push(0);
        b.extend_from_slice(&match l.class {
            LayerClass::StaticGrid => 0u32.to_le_bytes(),
            LayerClass::DynamicMeshes => 1u32.to_le_bytes(),
            LayerClass::AnalyticFields => 2u32.to_le_bytes(),
            LayerClass::DynamicSprites => 3u32.to_le_bytes(),
        });
        b.extend_from_slice(&l.max_n.to_le_bytes());
    }
    let sf: i64 = (a.static_frac * 65536.0).round() as i64;
    b.extend_from_slice(&sf.to_le_bytes());
    b.extend_from_slice(&[match a.depth_order {
        DepthOrder::PainterStrict => 0,
        DepthOrder::MonotonicAxis => 1,
        DepthOrder::Arbitrary3d => 2,
    }]);
    let sun_bytes: [u8; 8] = a.light.sun_dir.map_or([0u8; 8], |d| {
        // the direction is quantized to the structural grid: sign + octant
        // (an exact direction is style, not structure)
        let q = |v: f64| (if v > 0.0 { 1u8 } else if v < 0.0 { 2u8 } else { 0u8 });
        [q(d[0]), q(d[1]), q(d[2]), 0, 0, 0, 0, 0]
    });
    b.extend_from_slice(&sun_bytes);
    b.push(if a.light.soft_penumbra { 1 } else { 0 });
    b.extend_from_slice(&a.light.point_lights.to_le_bytes());
    for n in &a.light.style_nodes {
        b.push(match n {
            StyleNodeKind::Cel => 0,
            StyleNodeKind::Sun => 1,
            StyleNodeKind::Ramp => 2,
            StyleNodeKind::Fog => 3,
            StyleNodeKind::Quantize => 4,
        });
    }
    b.extend_from_slice(&a.bounds.0.to_le_bytes());
    b.extend_from_slice(&a.bounds.1.to_le_bytes());
    b.extend_from_slice(&a.bounds.2.to_le_bytes());
    b
}

impl WorldAnalysis {
    pub fn hash_hex(&self) -> String {
        format!("{:016x}", self.structural_hash)
    }
}

/// Derive invariant 5 (the depth-order contract) from invariants 1+2 —
/// the elimination is only legal when the camera and topology TOGETHER
/// guarantee the order:
///   * 2D_plane + locked/translate_only — the stream order IS the z-order
///     (painter_strict, the v27 drawlist law's own class)
///   * 2.5D_isometric/heightmap + fixed_angle/translate_only — one
///     monotonic axis (the counting-sort key; the mosaic plane's own
///     draw-order contract)
///   * anything with free_6dof (or free_3D space) — arbitrary_3d
fn derive_depth_order(topology: SpaceKind, camera: CameraDof) -> DepthOrder {
    use crate::ast::{CameraDof as C, SpaceKind as S};
    match (topology, camera) {
        (S::Plane2d, C::Locked) | (S::Plane2d, C::TranslateOnly) => DepthOrder::PainterStrict,
        (S::Iso25d, C::FixedAngle(_)) | (S::Iso25d, C::TranslateOnly) | (S::Iso25d, C::Locked)
        | (S::Heightmap, C::FixedAngle(_)) | (S::Heightmap, C::TranslateOnly)
        | (S::VoxelGrid, C::FixedAngle(_)) => DepthOrder::MonotonicAxis,
        _ => DepthOrder::Arbitrary3d,
    }
}

/// Derive D1's traversal word from the topology + the declared layers.
/// The ANALYTIC layer rides the existing generated solver (the v78
/// module) in EVERY topology — it is topology-orthogonal (the pinhole +
/// tiles); the traversal families differ only in what feeds them.
fn derive_traversal(topology: SpaceKind, layers: &[LayerInvariant]) -> Traversal {
    match topology {
        SpaceKind::Plane2d => Traversal::SpriteStream,
        SpaceKind::Heightmap => Traversal::ColumnRaycast,
        SpaceKind::VoxelGrid => Traversal::DdaTraversal,
        SpaceKind::Free3d => {
            if layers.iter().any(|l| l.class == LayerClass::DynamicMeshes) {
                Traversal::MdiRaster
            } else {
                Traversal::AnalyticTiles
            }
        }
        SpaceKind::Iso25d => {
            // the iso frame's mesh-free path: analytic fields + sprites;
            // declared dynamic meshes widen it to the MDI raster
            if layers.iter().any(|l| l.class == LayerClass::DynamicMeshes) {
                Traversal::MdiRaster
            } else {
                Traversal::AnalyticTiles
            }
        }
    }
}

/// THE ANALYZER: one pass over the Program's declared world semantics.
/// Loud on every contract violation (an unsized analytic layer, a missing
/// world block) — the synthesizer never guesses.
pub fn analyze(prog: &Program, cart: &str) -> Result<WorldAnalysis, String> {
    let t0 = Instant::now();
    let world = prog.world.as_ref().ok_or_else(|| {
        "no `world { ... }` block — the v2 synthesis is opt-in (declare space/camera, docs/OPT_RENDER.md section 14)".to_string()
    })?;

    // invariants 3+4: the partition with exact bounds (u8 indices at
    // <= 256 rows, u16 beyond; N <= 64 unrolls into registers)
    let mut layers: Vec<LayerInvariant> = Vec::with_capacity(prog.entity_layers.len());
    for l in &prog.entity_layers {
        layers.push(LayerInvariant {
            name: l.name.clone(),
            class: l.class,
            max_n: l.max_n,
            index_bits: if l.max_n <= 256 { 8 } else { 16 },
            unrolled: l.max_n <= 64,
        });
    }
    let static_rows: u64 = layers.iter().filter(|l| l.class == LayerClass::StaticGrid).map(|l| l.max_n as u64).sum();
    let all_rows: u64 = layers.iter().map(|l| l.max_n as u64).sum();
    let static_frac = if all_rows == 0 { 0.0 } else { static_rows as f64 / all_rows as f64 };

    // invariant 6: the light algebra + style DAG
    let style_nodes = prog.styles.first().map(|s| {
        let mut v = Vec::new();
        if !matches!(s.light, crate::opt::render::LightKind::Flat) {
            v.push(StyleNodeKind::Cel);
        }
        // StyleDecl.sun is non-optional (the documented default is from
        // above) — the node always rides the DAG when a style exists
        v.push(StyleNodeKind::Sun);
        if s.ramp.is_some() {
            v.push(StyleNodeKind::Ramp);
        }
        if s.fog.is_some() {
            v.push(StyleNodeKind::Fog);
        }
        if s.quantize.is_some() {
            v.push(StyleNodeKind::Quantize);
        }
        v
    }).unwrap_or_default();
    let light = match &prog.lighting {
        Some(l) => {
            let sun_dir = l.sun.map(|(d, _)| {
                let n = (d[0] * d[0] + d[1] * d[1] + d[2] * d[2]).sqrt();
                [d[0] / n, d[1] / n, d[2] / n]
            });
            LightInvariant {
                sun_dir,
                soft_penumbra: l.sun.map(|(_, soft)| soft).unwrap_or(false),
                point_lights: l.point_lights,
                style_nodes,
            }
        }
        None => LightInvariant { sun_dir: None, soft_penumbra: false, point_lights: 0, style_nodes },
    };

    let depth_order = derive_depth_order(world.space, world.camera);
    let traversal = derive_traversal(world.space, &layers);
    let bounds = world.bounds.unwrap_or_else(|| {
        let g = prog.game.as_ref();
        (g.map(|g| g.width).unwrap_or(512), g.map(|g| g.height).unwrap_or(512), 0)
    });

    let mut a = WorldAnalysis {
        cart: cart.to_string(),
        topology: world.space,
        camera: world.camera,
        layers,
        static_frac,
        depth_order,
        light,
        traversal,
        bounds,
        structural_hash: 0,
    };
    a.structural_hash = fnv1a64(&structural_bytes(&a));
    let _ = t0.elapsed();
    Ok(a)
}

// ---------------- the analyzer's own gates (Rust-side, ride cargo test) ----------------

#[cfg(test)]
mod tests {
    use super::*;
    use crate::parser::Parser;

    fn analyze_src(src: &str) -> WorldAnalysis {
        let (toks, atoms) = crate::lexer::Lexer::new(src).tokenize().expect("lex");
        let mut p = Parser::new(toks, atoms);
        let prog = p.parse_program().expect("parse");
        if !p.errors.is_empty() {
            panic!("parse errors recorded: {:?}", p.errors);
        }
        analyze(&prog, "test.lila").expect("analyze")
    }


    /// the loudness twin: parse failures AND analyzer refusals both land
    /// here (a loud refusal, never a guessed default)
    fn try_analyze_src(src: &str) -> Result<WorldAnalysis, String> {
        let (toks, atoms) = match crate::lexer::Lexer::new(src).tokenize() {
            Ok(t) => t,
            Err(_) => return Err("lex failed".to_string()),
        };
        let mut p = Parser::new(toks, atoms);
        let prog = p.parse_program()?;
        if !p.errors.is_empty() {
            // the v23.2 recovery RECORDS instead of returning Err — a loud
            // refusal lands here exactly like a hard parse failure
            return Err(p.errors.join("; "));
        }
        analyze(&prog, "test.lila")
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
    fn the_six_invariants_derive_from_the_iso_world() {
        let a = analyze_src(ISO_WORLD);
        assert_eq!(a.topology, SpaceKind::Iso25d);
        assert!(matches!(a.camera, CameraDof::FixedAngle(35.0)));
        assert_eq!(a.depth_order, DepthOrder::MonotonicAxis);
        assert_eq!(a.traversal, Traversal::AnalyticTiles);
        // the partition: 2048 static of 2144 total rows (~95.5%)
        assert!((a.static_frac - 2048.0 / 2144.0).abs() < 1e-12);
        assert_eq!(a.layers.len(), 3);
        assert_eq!(a.layers[0].index_bits, 16); // 2048 > 256
        assert_eq!(a.layers[1].index_bits, 8); // 64 <= 256
        assert!(a.layers[1].unrolled); // 64 <= 64
        // the light algebra: normalized sun + 4 unrolled point lights
        let sun = a.light.sun_dir.expect("sun");
        assert!((sun[0] * sun[0] + sun[1] * sun[1] + sun[2] * sun[2] - 1.0).abs() < 1e-12);
        assert!(a.light.soft_penumbra);
        assert_eq!(a.light.point_lights, 4);
        // the style DAG: cel + sun (the declared nodes)
        assert_eq!(a.light.style_nodes, vec![StyleNodeKind::Cel, StyleNodeKind::Sun]);
        assert_eq!(a.bounds, (128, 96, 24));
    }

    #[test]
    fn the_structural_hash_is_the_structure_not_the_bytes() {
        let a = analyze_src(ISO_WORLD);
        // a GAMEPLAY edit (an fn body, a title) keeps the key
        let edited = ISO_WORLD.replace("fn update() {}", "fn update() { t = t + 1; }");
        let b = analyze_src(&edited);
        assert_eq!(a.structural_hash, b.structural_hash);
        // a STRUCTURAL edit (the camera's DOF class) breaks it
        let structural = ISO_WORLD.replace("camera: fixed_angle(35)", "camera: free_6dof");
        let c = analyze_src(&structural);
        assert_ne!(a.structural_hash, c.structural_hash);
        // the angle itself is VISUAL, not structural: 35 vs 40 keep the key
        let angle = ISO_WORLD.replace("fixed_angle(35)", "fixed_angle(40)");
        let d = analyze_src(&angle);
        assert_eq!(a.structural_hash, d.structural_hash);
        // a cardinality change is structural
        let cap = ISO_WORLD.replace("actors: dynamic_sprites(64)", "actors: dynamic_sprites(65)");
        let e = analyze_src(&cap);
        assert_ne!(a.structural_hash, e.structural_hash);
    }

    #[test]
    fn depth_elimination_requires_the_guarantee() {
        // 2D + locked = painter_strict (the Z-buffer is deleted)
        let plane = ISO_WORLD
            .replace("space: iso_2_5d", "space: plane_2d")
            .replace("camera: fixed_angle(35)", "camera: locked");
        assert_eq!(analyze_src(&plane).depth_order, DepthOrder::PainterStrict);
        // free camera in the same plane = arbitrary (the guarantee is gone)
        let free = plane.replace("camera: locked", "camera: free_6dof");
        assert_eq!(analyze_src(&free).depth_order, DepthOrder::Arbitrary3d);
        // heightmap + fixed angle = the monotonic axis
        let hm = ISO_WORLD
            .replace("space: iso_2_5d", "space: heightmap")
            .replace("camera: fixed_angle(35)", "camera: translate_only");
        assert_eq!(analyze_src(&hm).depth_order, DepthOrder::MonotonicAxis);
    }

    #[test]
    fn d1_routes_the_traversal_by_topology_and_layers() {
        let mut src = ISO_WORLD.to_string();
        assert_eq!(analyze_src(&src).traversal, Traversal::AnalyticTiles);
        // declared dynamic meshes widen the iso frame to the MDI raster
        src = src.replace("vfx: analytic_fields(32);", "vfx: analytic_fields(32); mechs: dynamic_meshes(8);");
        assert_eq!(analyze_src(&src).traversal, Traversal::MdiRaster);
        // the heightmap is column-raycast country
        let hm = ISO_WORLD.replace("space: iso_2_5d", "space: heightmap");
        assert_eq!(analyze_src(&hm).traversal, Traversal::ColumnRaycast);
        let vox = ISO_WORLD.replace("space: iso_2_5d", "space: voxel_grid");
        assert_eq!(analyze_src(&vox).traversal, Traversal::DdaTraversal);
        let plane = ISO_WORLD.replace("space: iso_2_5d", "space: plane_2d");
        assert_eq!(analyze_src(&plane).traversal, Traversal::SpriteStream);
    }

    #[test]
    fn the_modern_arms_specialize_on_the_body_symmetry() {
        use crate::ast::CameraDof as C;
        // no camera: the kind's own symmetry decides
        assert_eq!(transform_class_for("sphere", None), TransformClass::Translate);
        assert_eq!(transform_class_for("glow", None), TransformClass::Translate);
        assert_eq!(transform_class_for("capsule", None), TransformClass::Yaw);
        assert_eq!(transform_class_for("box", None), TransformClass::Rotor3d);
        assert_eq!(transform_class_for("mesh", None), TransformClass::Rotor3d);
        // a camera that cannot rotate removes the rotation term entirely
        assert_eq!(transform_class_for("mesh", Some(C::Locked)), TransformClass::Translate);
        assert_eq!(transform_class_for("box", Some(C::TranslateOnly)), TransformClass::Translate);
        // a fixed-angle camera can only yaw
        assert_eq!(transform_class_for("mesh", Some(C::FixedAngle(35.0))), TransformClass::Yaw);
        assert_eq!(transform_class_for("capsule", Some(C::FixedAngle(35.0))), TransformClass::Yaw);
        assert_eq!(transform_class_for("sphere", Some(C::FixedAngle(35.0))), TransformClass::Translate);
        // a free camera keeps the general class
        assert_eq!(transform_class_for("box", Some(C::Free6dof)), TransformClass::Rotor3d);
    }

    #[test]
    fn the_analyzer_is_loud_not_lucky() {
        // no world block: refused, never guessed
        let (toks, atoms) = crate::lexer::Lexer::new("game { title: \"x\" } fn update() {}").tokenize().unwrap();
        let mut p = Parser::new(toks, atoms);
        let prog = p.parse_program().unwrap();
        assert!(analyze(&prog, "x.lila").is_err());
        // unknown field, bad class, zero-vector sun: all refused loudly
        assert!(try_analyze_src("game { title: \"x\" } world { space: bogus; }").is_err());
        assert!(try_analyze_src("game { title: \"x\" } world { space: plane_2d; camera: locked; } lighting { sun: directional(0, 0, 0, hard); }").is_err());
        assert!(try_analyze_src("game { title: \"x\" } world { space: plane_2d; camera: locked; } entities { a: nope(4); }").is_err());
        assert!(try_analyze_src("game { title: \"x\" } world { space: plane_2d; camera: locked; } lighting { lamps: dynamic_point(9); }").is_err());
    }
}
