//! ============================================================================
//! LILA OPTIMIZER — SUBSYSTEM 12: opt::render (v77) — THE PER-GAME
//! SYNTHESIZED RENDERER
//! ============================================================================
//!
//! THE THESIS (docs/OPT_RENDER.md, the full design): a game engine ships ONE
//! renderer and bends every game to fit it. LILA inverts this — the compiler
//! reads what the game DECLARES it draws (the `render #name { ... }` block,
//! section 4) and how it wants it shaded (the `style #name { ... }` block,
//! section 3), then SYNTHESIZES the renderer as game-specific source:
//!
//!   generated_renderer.zig    the ABI-8 drop-in for runtime/src/mosaic.zig
//!                             (lila_mosaic.zig imports IT as `mosaic`; the
//!                             C/wasm skins and every host stay untouched)
//!   generated_renderer.wgsl   the GPU consumer mirror, naga-validated
//!   render_manifest.json      the host contract, machine-readable
//!
//! WHAT SYNTHESIS MAY DO — the four laws (OPT_RENDER.md section 0), every
//! rewrite partitioned into exactly one legal class:
//!   L1 same-tree substitution (k0=k1=k2: one load, identical bits)
//!   L2 dead-branch elimination (kind arms outside the manifest never exist)
//!   L3 identity-op elimination (the exact-identity rotation rows)
//!   L4 equivalence-class normalization (a sphere's quat cannot change its
//!      geometry: prep stores identity, the oracle is pinned on the
//!      NORMALIZED spec)
//! Everything STYLE (cel thresholds, LUTs, baked suns) computes different
//! bits BY DESIGN — the style plane, pinned by a second independent
//! reference with measured tolerances, never by byte-comparison.
//! The binning exemption: a conservative bin set may differ freely from the
//! generic tangent cone (it can only add visits; every added visit is
//! rejected by the exact bounding-sphere reject or contributes exactly 0 to
//! the glow sums) — pinned by the coverage battery (RG2), not bytes.
//!
//! THE GATE: runtime/src/test_render_gen.zig (RG1-RG7), driven by
//! scripts/render_gate.sh. A generated renderer that has not passed the gate
//! does not ship — the softfloat doctrine, applied to graphics.
//!
//! Everything here runs when the DEVELOPER compiles (`lilac render`); the
//! player's runtime executes the finished Zig source, zero analysis left.

use std::time::Instant;
use crate::ast::{Program, Stmt};

use crate::opt::render_emit;

// ---------------- the declaration AST (filled by parser.rs) ----------------

/// The wave-1 light vocabulary (OPT_RENDER.md section 3) + v79 wave 3's
/// multi-band generalization. `flat` emits no light shaping (inside a
/// kernel-bearing style — fog/quantize present — the solid leg shades the
/// UNLIT albedo; alone, flat emits no style kernel at all: gr..ga stay the
/// legacy glow accumulation, bit-identical to generic — RG4); `cel` emits
/// the fused kernel.
#[derive(Debug, Clone, PartialEq)]
pub enum LightKind {
    Flat,
    /// MULTI-BAND cel (v79 wave 3): 1..=MAX_CEL_BANDS ascending thresholds
    /// in (0,1), Q24.8-parsed. THE LAW (the shipped 2-band form is exactly
    /// the N=1 case): lum = 0 below t0 (or nl <= 0); lum = t_k inside band
    /// k ([t_k, t_k+1) — mid bands SNAP to their floor threshold, the
    /// classic toon step); lum = nl in the TOP band (continuous — the
    /// 2-band law's character preserved). Every band test is the squared
    /// form (nl*nl >= t_k^2) behind the SAME sign guard (nl > 0).
    Cel(Vec<f32>),
}

/// The cel band ceiling (the emitted chain is unrolled; 8 bands is every
/// look a toon ramp can express — more is noise, not shading).
/// v80: THE LIMIT now flows from the Feature Manifest —
/// spec/render_spec.toml's `[[style_node]] light` `max_bands` (the
/// Table-Driven Synthesis, docs/OPT_RENDER.md §13).
pub use crate::gen_spec_registry::MAX_CEL_BANDS;

/// v79 wave 3 — FOG: the depth blend. `fog: 0xRRGGBB <start> <end>;` —
/// the WINNER's final color (style + additive glow, the whole winner
/// branch) mixes toward the fog color by f = clamp((t - start)/(end -
/// start), 0, 1) where t is the winner's ray parameter. A SURFACE law:
/// the no-winner emission branch (pure glow) is deliberately unfogged
/// (the additive accumulation has no single depth — "lights in the
/// mist", documented in the manifest).
#[derive(Debug, Clone, Copy, PartialEq)]
pub struct FogDecl {
    pub color: u32, // 0xRRGGBB
    pub start: f32, // Q24.8-parsed, >= 0
    pub end: f32,   // Q24.8-parsed, > start
}

/// v79 wave 3 — QUANTIZE: the output posterize. `quantize: <levels>;` —
/// gr/gg/gb snap to round(c * (levels-1)) / (levels-1) as the LAST step
/// of the kernel (after fog); alpha is NEVER quantized (coverage law).
/// Applies to every pixel the kernel writes (winner AND pure-glow).
pub const QUANT_MIN_LEVELS: u32 = crate::gen_spec_registry::QUANT_MIN_LEVELS;
pub const QUANT_MAX_LEVELS: u32 = crate::gen_spec_registry::QUANT_MAX_LEVELS;

/// Piecewise-linear control points: (x ascending in [0,1], 0xRRGGBB).
#[derive(Debug, Clone)]
pub struct RampCurve {
    pub stops: Vec<(f32, u32)>,
}

/// v86 wave 4 — THE MATERIAL TURN. The three techniques that buy the most
/// perceived physicality per flop (docs/OPT_RENDER.md §17, the Unity/Unreal
/// research map): the analytic HEMISPHERE BOUNCE (ground/sky colors),
/// the closed-form GGX specular (roughness folded to ALPHA_SQ and
/// INV_PI_ALPHA_SQ in f64 at collect time — the kernel divides twice,
/// never calls pow), the METALLIC spec tint, and the Schlick^5 FRESNEL
/// RIM (f2 = f*f; fres = f2*f2*f — three multiplies, zero pow, tinted
/// with the sky so silhouettes read as material inside the dome).
#[derive(Debug, Clone, Copy, PartialEq)]
pub struct HemiDecl {
    pub ground: u32, // 0xRRGGBB
    pub sky: u32, // 0xRRGGBB
}

/// v88 T3 — the evaluation frequency of a low-frequency lighting term:
/// `full` (1x1 per pixel), `half` (once per 2x2 pixel block — 4x fewer
/// evaluations), `quarter` (once per 4x4 block — 16x fewer). The AO +
/// shadow-penumbra walk rides `ao`, the glow fill + in-scatter + veil
/// ride `scatter`. Parsed from `ao: half_rate; scatter: quarter_rate;`.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Rate {
    Full,
    Half,
    Quarter,
}

impl Rate {
    /// The enum's wire word (the manifest + the emitted const).
    pub fn word(&self) -> &'static str {
        match self {
            Rate::Full => "full",
            Rate::Half => "half",
            Rate::Quarter => "quarter",
        }
    }
}

/// v88 T4 — THE ZERO-COPY SoA ALIAS: `prim sphere bullets (128) from
/// Bullet;` binds the slot to the entity type. At collect time the
/// compiler resolves the type's ordinal + the x/y/z(/r) FIELD
/// DESCRIPTORS (bit offset + width in the dense row) and bakes them;
/// the emitted module's prepFrameSoa reads the DENSE plane directly
/// (Q24.8 >> 8 inside the walk) with the META bitmap as the active
/// list — strictly read-only (the 2 MB state hash is untouched), zero
/// drawq ring rows, zero VM-side copies.
#[derive(Debug, Clone, PartialEq)]
pub struct SoaField {
    pub bit_off: u32,
    pub bits: u8,
    pub signed: bool,
}

#[derive(Debug, Clone, PartialEq)]
pub struct SoaBinding {
    pub entity: String,
    /// the SLOT's ordinal in the render block (the ring's slot table
    /// index — the bridge's bound-slot skip and the mixed-cart staging
    /// key off it)
    pub slot: u32,
    /// the entity type's ordinal (the loader's type index)
    pub type_index: u32,
    pub x: SoaField,
    pub y: SoaField,
    pub z: SoaField,
    /// the radius: None = the baked constant (the cold rows are then
    /// FULLY constant — built once); Some = a Q24.8 field (the cold rows
    /// rebuild per frame)
    pub r: Option<SoaField>,
    /// the baked constants (the cold row's payload)
    pub r_const: f32,
    pub rgba: u32,
    pub token: u16,
    /// the dense row's byte stride
    pub row_stride: u32,
    /// the ABSOLUTE base addresses (the default 512-entity profile's —
    /// pinned by the bridge's comptime cross-check)
    pub bm_base: u32,
    pub bm_words: u32,
    pub row_base: u32,
    pub line: u32,
}

/// The Schlick rim: strength + the OPTIONAL tint (0xRRGGBB). An omitted
/// tint resolves to the hemi SKY color when hemi is declared (the
/// "sit inside your sky dome" idiom) — the fold is recorded in the
/// manifest, so the resolution is part of the contract.
#[derive(Debug, Clone, Copy, PartialEq)]
pub struct RimDecl {
    pub strength: f32, // >= 0
    pub tint: Option<u32>,
}

/// v86 wave 4 — CUSTOM MATH. `vignette: poly c0 c1 ... cN;` — the user's
/// own polynomial over the normalized screen radius squared (0 at center,
/// <= 1 at the corners: r2n = 0.5*((2x/w-1)^2 + (2y/h-1)^2)), emitted in
/// Horner form (c0 + x*(c1 + x*(c2 + ...))) with ZERO pow() calls. The
/// factor multiplies gr/gg/gb as the LAST output step (alpha never).
pub const VIGNETTE_MAX_COEFFS: usize = 7;

#[derive(Debug, Clone)]
pub struct StyleDecl {
    pub name: String,
    pub light: LightKind,
    /// the declared INTEGER direction — normalized in f64 at collect time,
    /// rounded ONCE to f32 at emission (the rounding is the manifest's)
    pub sun: (f64, f64, f64),
    pub ramp: Option<RampCurve>,
    /// v79 wave 3: the depth blend (None = no fog node)
    pub fog: Option<FogDecl>,
    /// v79 wave 3: the output posterize levels (None = no quantize node)
    pub quantize: Option<u32>,
    /// v86 wave 4: the material turn (None per node = the node is off)
    pub hemi: Option<HemiDecl>,
    /// roughness in (0, 1] — folded to ALPHA_SQ = (r*r)^2 (f64, one round)
    pub gloss: Option<f64>,
    /// the metallic spec tint factor [0, 1]
    pub metallic: Option<f32>,
    /// the Schlick^5 rim
    pub rim: Option<RimDecl>,
    /// the custom equation: the vignette Horner polynomial (1..=7 coeffs)
    pub vignette: Option<Vec<f32>>,
    /// v88 T3: the low-frequency terms' evaluation rates
    pub ao_rate: Rate,
    pub scatter_rate: Rate,
    pub line: u32,
}

/// The prim vocabulary — GENERATED since v80: the single definition lives
/// in spec/render_spec.toml (`[[primitive]]` blocks), stamped into
/// crate::gen_spec_registry by compiler/build.rs and re-exported here so
/// the checker / codegen / libyte / emitter surface is unchanged. Adding a
/// primitive is now ONE spec block + the handwritten mosaic.zig solver the
/// block points at (docs/OPT_RENDER.md §13, the Table-Driven Synthesis).
pub use crate::gen_spec_registry::PrimKind;

/// v87 SPATIAL — the DEAD-FIELD fold: when EVERY drawq(#arch, ...) call
/// site in the cart passes the SAME literal for r / rgba / tok, the
/// field is a CONSTANT of the slot: the ring row drops it (24 B -> 12 B —
/// the VM-to-renderer traffic halves) and the staged bridge re-injects
/// the baked value at read time (the DQPL dump reconstitutes it — the
/// format is unchanged, the e2e byte-compares stay green). `r` folds as
/// the Q24.8 raw -> the exact f32 the VM leaf would compute; `rgba` is
/// the u32 bit pattern; `tok` is the clamped u16 payload.
#[derive(Debug, Clone, Copy, PartialEq)]
pub struct DrawqConst {
    pub r: Option<f32>,
    pub rgba: Option<u32>,
    pub token: Option<u16>,
}

impl DrawqConst {
    pub fn is_any(&self) -> bool {
        self.r.is_some() || self.rgba.is_some() || self.token.is_some()
    }
}

#[derive(Debug, Clone)]
pub struct PrimSlot {
    pub kind: PrimKind,
    pub name: String,
    /// advisory (the audit trail); the PLANE is sized by max_prims
    pub capacity: u32,
    /// v87: `prim static ...` — level geometry. The compact pipeline's
    /// split surface bakes the slot's rows/prep/ranges ONCE (the first
    /// frame at a given camera); per frame only dynamics transform, and
    /// the merged (bucket, id) plan reproduces the all-dynamic order
    /// EXACTLY (RG1-S byte-identity).
    pub is_static: bool,
    /// v87: `prim packed ...` — the u16/f16/RGB565 storage surface (the
    /// 3-4x bandwidth cut for splat-heavy scenes; RG3-Q pins the
    /// round-trip error under 0.5 px / 1 LSB).
    pub is_packed: bool,
    /// v87: the folded constants (None per field = the field varies)
    pub drawq_const: Option<DrawqConst>,
    /// v88 T4: the zero-copy SoA alias (`from <Entity>`)
    pub soa_bind: Option<String>,
}

#[derive(Debug, Clone)]
pub struct RenderDecl {
    pub name: String,
    pub prims: Vec<PrimSlot>,
    pub style: Option<String>,
    pub max_prims: Option<u32>,
    pub tile: Option<u32>,
    pub line: u32,
    /// v90 AUTO RENDER: the block was DERIVED from the draw calls
    /// (`checker::infer_render_decl`), not written by the developer. It is a
    /// real declaration downstream — this flag only tells the report and the
    /// `lilac render` summary where it came from. Always false when parsed.
    pub inferred: bool,
}

/// Bumped whenever emission output changes shape — part of the cache key, so
/// a new emitter never silently reuses a stale artifact. v79: the wave-3
/// style nodes (multi-band cel / fog / quantize) + the drawq token wire.
/// v80: the Table-Driven Synthesis — the prim vocabulary, style limits and
/// manifest routing columns now flow from spec/render_spec.toml via the
/// generated registry (§13). v86: THE MATERIAL TURN (wave 4) — the hemi
/// bounce / folded-GGX / metallic / Schlick^5 rim style nodes, the custom
/// equation (the vignette Horner polynomial — emit_horner_poly, zero pow()
/// calls), and the PER-ARCHETYPE ROW SHRINKING (SphereRow 24 B / GlowRow
/// 20 B compact statics + the 24 B type-specific prep rows + the compact
/// GPU bindings — the ABI-8 surface stays drop-in; RG-C1/C2 pin the
/// compact path byte-identical to the ABI path).
/// v87: THE SPATIAL TURN — the LIGHT & OCCLUDER CSR TILE BINS (the style
/// kernels' candidate lists: present.buildStyleBinsAlloc/frameBinned, the
/// caster sweep along the baked sun + the light cutoffs, RG3-S), the
/// STATIC/DYNAMIC ARCHETYPE SPLIT (prim static — the baked split surface,
/// RG1-S), the DRAWQ DEAD-FIELD ELIMINATION (the folded-constant ring row
/// 24 -> 12 B, RG-DQ), the PACKED u16/f16/RGB565 STORAGE SURFACE (prim
/// packed — SphereRowQ 12 B, RG3-Q), and the KERNEL DEAD-CODE
/// SPECIALIZATION audit (the flat-light WGSL normal skip + the zero-
/// style-flag-branch unit gate).
/// v89: opt::render SLICE 1 — the MODERN MOSAIC KERNEL section (the 64 B
/// drawq row plane: one specialized arm per kind incl. the meshlet bound,
/// rotor transforms, octahedral snorm16x2 normals, the tile clamp and the
/// tangent-cone cull) appended to both artifacts. The legacy plane is
/// unchanged; the version bump keeps a stale cached artifact unshippable.
pub const EMITTER_VERSION: &str = "v89";

/// The lila.h ABI ceiling for the plane (LILA_MOSAIC_MAX_PRIMS).
pub const ABI_MAX_PRIMS: u32 = 2048;

// ---------------- the synthesized style (what the emitter bakes) ----------------

/// The ramp curve baked into three per-channel LUTs. Entries are EXACT
/// (v/255.0) f32 floats — the glow-arm quantization form, deterministic on
/// every platform. Table size from the slope bound (OPT_RENDER.md section 3):
/// n >= 1 + max|slope| * 256 (so the lerp between samples costs < 1/2 LSB of
/// the 8-bit output), clamped [64, 1024].
#[derive(Debug, Clone)]
pub struct LutIr {
    pub n: usize,
    pub r: Vec<f32>,
    pub g: Vec<f32>,
    pub b: Vec<f32>,
}

/// v79 wave 3 — the baked fog (the S7 pattern: constants synthesized in
/// f64, rounded ONCE to f32; the rounding is part of the contract).
#[derive(Debug, Clone, Copy, PartialEq)]
pub struct FogIr {
    pub r: f32,
    pub g: f32,
    pub b: f32,
    pub start: f32,
    pub end: f32,
    /// 1/(end - start), f64-computed, rounded once — the kernel's blend
    /// scale (the gate cross-pins it against end - start)
    pub inv: f32,
}

/// v86 wave 4 — the folded HEMISPHERE BOUNCE (the S7 pattern: the
/// per-channel glow-arm decode form (v/255) as exact f32s). The kernel:
/// amb = ground + (sky - ground) * (ny * 0.5 + 0.5) — one lerp per
/// channel, the "cheap GI" that kills black shadows.
#[derive(Debug, Clone, Copy, PartialEq)]
pub struct HemiIr {
    pub ground: [f32; 3],
    pub sky: [f32; 3],
}

/// v86 wave 4 — the closed-form GGX material, FOLDED (the S7 law):
/// ALPHA_SQ = (roughness * roughness)^2 (f64, one f32 round) and
/// A2_OVER_PI = ALPHA_SQ / pi (f64, one f32 round). The kernel:
/// d = nh2 * (ALPHA_SQ - 1) + 1; spec = A2_OVER_PI / (d * d) — the
/// EXACT rational D_GGX (spec = a2 / (pi * d * d)): peak 1/(pi*a2),
/// floor a2/pi. Divides and multiplies only, ZERO pow() calls.
#[derive(Debug, Clone, Copy, PartialEq)]
pub struct GlossIr {
    pub alpha_sq: f32,
    pub a2_over_pi: f32,
}

/// v86 wave 4 — the Schlick^5 rim: strength + the RESOLVED tint (explicit,
/// or the hemi sky color, or white — the fold is the manifest's).
#[derive(Debug, Clone, Copy, PartialEq)]
pub struct RimIr {
    pub strength: f32,
    pub tint: [f32; 3],
}

/// v86 wave 4 — the custom equation (the vignette polynomial, Horner
/// coefficients in r2n). PUB: the gate cross-pins the coefficients.
#[derive(Debug, Clone, PartialEq)]
pub struct PolyIr {
    pub coeffs: Vec<f32>,
}

#[derive(Debug, Clone)]
pub struct StyleIr {
    pub name: String,
    pub light: LightKind,
    /// the f64-normalized, once-rounded sun direction (S7)
    pub sun: [f32; 3],
    /// the FIRST cel threshold (the manifest's legacy "tau" field; the
    /// full band list lives in `light`)
    pub tau: f32,
    pub ramp: Option<LutIr>,
    /// v79 wave 3: the depth blend
    pub fog: Option<FogIr>,
    /// v79 wave 3: the output posterize levels
    pub quantize: Option<u32>,
    /// v86 wave 4: the material turn (each node optional)
    pub hemi: Option<HemiIr>,
    pub gloss: Option<GlossIr>,
    pub metallic: Option<f32>,
    pub rim: Option<RimIr>,
    /// v86 wave 4: the custom equation (vignette Horner poly in r2n)
    pub vignette: Option<PolyIr>,
    /// v88 T3: the low-frequency terms' evaluation rates (the emitted
    /// consts + the manifest's contract)
    pub ao_rate: Rate,
    pub scatter_rate: Rate,
}

impl StyleIr {
    /// true when the fused style kernel is emitted: any cel band OR fog OR
    /// quantize (flat alone stays kernelless — the RG4 legacy posture), or
    /// any v86 wave-4 node (the material turn / the custom equation all
    /// change gr..gb by design — the RG3-M reference pins them).
    pub fn emits_kernel(&self) -> bool {
        matches!(self.light, LightKind::Cel(_))
            || self.fog.is_some()
            || self.quantize.is_some()
            || self.hemi.is_some()
            || self.gloss.is_some()
            || self.rim.is_some()
            || self.vignette.is_some()
    }
}

// ---------------- the manifest ----------------

/// What the program ACTUALLY draws — the derived-fallback audit (the "Both"
/// posture: carts with no authored style still get their inventory reported;
/// it is the trail for what a future authored style would have to cover).
#[derive(Debug, Clone, Default)]
pub struct Inventory {
    pub sprite_draws: usize,
    pub text_draws: usize,
    pub num_draws: usize,
    pub draw3d: usize,
    pub fill_tokens: usize,
    pub grad_tokens: usize,
    pub add_tokens: usize,
    pub pat_tokens: usize,
    pub sdfs: usize,
    pub fns: usize,
    pub drawq: usize,
}

pub struct RenderManifest {
    pub cart: String,
    pub render_name: String,
    /// declared classes, in declaration order (deduped; parser enforces one
    /// slot per kind)
    pub kinds: Vec<PrimKind>,
    pub slots: Vec<PrimSlot>,
    /// the module's plane cap (MOSAIC_MAX_PRIMS in the emitted module; the
    /// bridge statics shrink to it — lila.h's 2048 stays the ABI ceiling)
    pub max_prims: u32,
    pub tile: u32,
    /// None = no style ref (or light: flat) — no style kernel, gr..ga stay
    /// the legacy glow accumulation, bit-identical (RG4)
    pub style: Option<StyleIr>,
    /// v88 T4: the resolved zero-copy SoA bindings, in slot order
    pub soa_bindings: Vec<SoaBinding>,
    pub inventory: Inventory,
    /// FNV-1a over the canonical form + EMITTER_VERSION — the cache key
    pub hash: u64,
}

impl RenderManifest {
    pub fn has(&self, k: PrimKind) -> bool {
        self.kinds.contains(&k)
    }

    pub fn hash_hex(&self) -> String {
        format!("{:016x}", self.hash)
    }
}

// ---------------- hashing ----------------

pub fn fnv1a64(bytes: &[u8]) -> u64 {
    let mut h: u64 = 0xcbf29ce484222325;
    for &b in bytes {
        h ^= b as u64;
        h = h.wrapping_mul(0x100000001b3);
    }
    h
}

fn f32_bits(x: f32) -> String {
    format!("{:#010x}", x.to_bits())
}

/// The canonical manifest form — everything that changes the emitted bytes,
/// nothing that doesn't (gameplay code, levels, AI, entity counts never
/// touch the key; that is the whole point of the cache).
fn canonical_key(m: &RenderManifest) -> String {
    let mut s = String::new();
    s.push_str(EMITTER_VERSION);
    s.push('|');
    s.push_str(&format!("render={}", m.render_name));
    s.push_str(&format!("|kinds={}", m.kinds.iter().map(|k| k.name()).collect::<Vec<_>>().join(",")));
    s.push_str(&format!("|max={}", m.max_prims));
    s.push_str(&format!("|tile={}", m.tile));
    // v87: the slot modifiers + the drawq dead-field fold — every one of
    // these changes the emitted module's shape (the cache must never
    // reuse a stale artifact across a modifier edit)
    for sl in &m.slots {
        s.push_str(&format!("|slot={}:cap={}", sl.name, sl.capacity));
        if sl.is_static {
            s.push_str(":static");
        }
        if sl.is_packed {
            s.push_str(":packed");
        }
        if let Some(c) = &sl.drawq_const {
            if let Some(r) = c.r {
                s.push_str(&format!(":dq_r={}", f32_bits(r)));
            }
            if let Some(rgba) = c.rgba {
                s.push_str(&format!(":dq_rgba={:#x}", rgba));
            }
            if let Some(tok) = c.token {
                s.push_str(&format!(":dq_tok={}", tok));
            }
        }
    }
    // v88: the SoA bindings (the whole emitted alias surface) + the
    // frequency rates — both change the module's shape
    for b in &m.soa_bindings {
        s.push_str(&format!(
            "|soa={}:slot={}:t={}:x={}/{},y={}/{},z={}/{},r={},rgba={:#x},tok={},row={},bm={}/{},rb={}",
            b.entity,
            b.slot,
            b.type_index,
            b.x.bit_off,
            b.x.bits,
            b.y.bit_off,
            b.y.bits,
            b.z.bit_off,
            b.z.bits,
            match &b.r {
                Some(f) => format!("{}/{}", f.bit_off, f.bits),
                None => format!("const:{}", f32_bits(b.r_const)),
            },
            b.rgba,
            b.token,
            b.row_stride,
            b.bm_base,
            b.bm_words,
            b.row_base
        ));
    }
    match &m.style {
        None => s.push_str("|style=none"),
        Some(st) => {
            s.push_str(&format!("|style={}:{}", st.name, match &st.light {
                LightKind::Flat => "flat".to_string(),
                LightKind::Cel(ts) => format!(
                    "cel:{}",
                    ts.iter().map(|t| f32_bits(*t)).collect::<Vec<_>>().join(",")
                ),
            }));
            s.push_str(&format!(
                "|sun={},{},{}",
                f32_bits(st.sun[0]),
                f32_bits(st.sun[1]),
                f32_bits(st.sun[2])
            ));
            match &st.fog {
                None => s.push_str("|fog=none"),
                Some(f) => s.push_str(&format!(
                    "|fog={},{},{},{},{},{}",
                    f32_bits(f.r),
                    f32_bits(f.g),
                    f32_bits(f.b),
                    f32_bits(f.start),
                    f32_bits(f.end),
                    f32_bits(f.inv)
                )),
            }
            match st.quantize {
                None => s.push_str("|quant=none"),
                Some(q) => s.push_str(&format!("|quant={}", q)),
            }
            // v86 wave 4: the material turn + the custom equation — every
            // folded constant is a function of the declaration, and every
            // node changes the emitted kernel (the cache must never reuse
            // a stale artifact across a material edit)
            match &st.hemi {
                None => s.push_str("|hemi=none"),
                Some(h) => {
                    s.push_str(&format!(
                        "|hemi={},{},{}",
                        f32_bits(h.ground[0]),
                        f32_bits(h.ground[1]),
                        f32_bits(h.ground[2])
                    ));
                    s.push_str(&format!(
                        ",{},{},{}",
                        f32_bits(h.sky[0]),
                        f32_bits(h.sky[1]),
                        f32_bits(h.sky[2])
                    ));
                }
            }
            match &st.gloss {
                None => s.push_str("|gloss=none"),
                Some(g) => s.push_str(&format!(
                    "|gloss={},{}",
                    f32_bits(g.alpha_sq),
                    f32_bits(g.a2_over_pi)
                )),
            }
            match st.metallic {
                None => s.push_str("|metal=none"),
                Some(m) => s.push_str(&format!("|metal={}", f32_bits(m))),
            }
            match &st.rim {
                None => s.push_str("|rim=none"),
                Some(r) => s.push_str(&format!(
                    "|rim={},{},{},{}",
                    f32_bits(r.strength),
                    f32_bits(r.tint[0]),
                    f32_bits(r.tint[1]),
                    f32_bits(r.tint[2])
                )),
            }
            match &st.vignette {
                None => s.push_str("|vig=none"),
                Some(p) => {
                    s.push_str("|vig=");
                    for c in &p.coeffs {
                        s.push_str(&f32_bits(*c));
                    }
                }
            }
            match &st.ramp {
                None => s.push_str("|ramp=none"),
                Some(lut) => {
                    s.push_str(&format!("|lut={}", lut.n));
                    // the LUT is derived from the stops; pin the source (the
                    // entries follow deterministically, but pin anyway — the
                    // key must be a function of the DECLARATION)
                    for (st_name, st_lut) in [("r", &lut.r), ("g", &lut.g), ("b", &lut.b)] {
                        s.push_str(&format!("|{}=", st_name));
                        for v in st_lut.iter() {
                            s.push_str(&f32_bits(*v));
                        }
                    }
                }
            }
        }
    }
    s
}

// ---------------- the derived inventory (the audit) ----------------

fn walk_stmts(stmts: &[Stmt], inv: &mut Inventory) {
    for s in stmts {
        walk_stmt(s, inv);
    }
}

fn walk_stmt(s: &Stmt, inv: &mut Inventory) {
    match s {
        Stmt::At { inner, .. } => walk_stmt(inner, inv),
        Stmt::If(_, a, b) => {
            walk_stmts(a, inv);
            walk_stmts(b, inv);
        }
        Stmt::While(_, body) | Stmt::For(_, _, body) | Stmt::ForNum(_, _, _, body) => {
            walk_stmts(body, inv);
        }
        Stmt::Switch(_, arms, default) => {
            for (_, body) in arms {
                walk_stmts(body, inv);
            }
            if let Some(d) = default {
                walk_stmts(d, inv);
            }
        }
        Stmt::TryCatch { body, catch_body, .. } => {
            walk_stmts(body, inv);
            walk_stmts(catch_body, inv);
        }
        Stmt::Draw(..) => inv.sprite_draws += 1,
        Stmt::DrawText(..) => inv.text_draws += 1,
        Stmt::DrawNum(..) | Stmt::DrawNumZ(..) => inv.num_draws += 1,
        Stmt::Draw3d { .. } | Stmt::Draw3DI { .. } | Stmt::Draw3DIT { .. } => inv.draw3d += 1,
        Stmt::DrawQ { .. } => inv.drawq += 1,
        _ => {}
    }
}

pub fn inventory(prog: &Program) -> Inventory {
    let mut inv = Inventory {
        sdfs: prog.sdfs.len(),
        fns: prog.fns.len(),
        ..Inventory::default()
    };
    for f in &prog.fns {
        walk_stmts(&f.body, &mut inv);
    }
    // sprite poly tokens (the 2D shading vocabulary the style would cover:
    // flat base / grad overlay / additive / noise pattern — PolyDecl's shape)
    for sp in &prog.sprites {
        for poly in &sp.polys {
            inv.fill_tokens += 1;
            if poly.grad.is_some() {
                inv.grad_tokens += 1;
            }
            if poly.add {
                inv.add_tokens += 1;
            }
            if matches!(poly.pat, crate::ast::Pat::Noise) {
                inv.pat_tokens += 1;
            }
        }
    }
    inv
}

// ---------------- LUT synthesis (S8) ----------------

pub fn synthesize_lut(curve: &RampCurve) -> LutIr {
    let stops = &curve.stops;
    // the slope bound: max |dv/dx| per channel (v in 8-bit units, x in [0,1])
    let mut max_slope: f64 = 1.0;
    for w in stops.windows(2) {
        let (x0, c0) = (w[0].0 as f64, w[0].1);
        let (x1, c1) = (w[1].0 as f64, w[1].1);
        let dx = x1 - x0;
        if dx <= 0.0 {
            continue;
        }
        for shift in [16u32, 8, 0] {
            let v0 = ((c0 >> shift) & 0xFF) as f64;
            let v1 = ((c1 >> shift) & 0xFF) as f64;
            max_slope = max_slope.max(((v1 - v0) / dx).abs());
        }
    }
    let n = ((1.0 + max_slope * 256.0).ceil() as usize).clamp(64, 1024);
    // the glow-arm quantization form: round to the 8-bit grid, then the
    // exact (v/255.0) f32 — deterministic everywhere
    const RCP_255: f32 = 1.0 / 255.0;
    let sample = |x: f64, shift: u32| -> f32 {
        let v = if x <= stops[0].0 as f64 {
            ((stops[0].1 >> shift) & 0xFF) as f64
        } else if x >= stops[stops.len() - 1].0 as f64 {
            ((stops[stops.len() - 1].1 >> shift) & 0xFF) as f64
        } else {
            let mut seg = 0usize;
            while seg + 2 < stops.len() && x > stops[seg + 1].0 as f64 {
                seg += 1;
            }
            let (x0, c0) = (stops[seg].0 as f64, stops[seg].1);
            let (x1, c1) = (stops[seg + 1].0 as f64, stops[seg + 1].1);
            let t = (x - x0) / (x1 - x0);
            let v0 = ((c0 >> shift) & 0xFF) as f64;
            let v1 = ((c1 >> shift) & 0xFF) as f64;
            v0 + t * (v1 - v0)
        };
        // round to the 8-bit grid (the entry quantization; the lerp between
        // entries adds < 1/2 LSB — the sizing rule)
        let q = (v + 0.5).floor().clamp(0.0, 255.0);
        (q as f32) * RCP_255
    };
    let mut r = Vec::with_capacity(n);
    let mut g = Vec::with_capacity(n);
    let mut b = Vec::with_capacity(n);
    for i in 0..n {
        let x = if n == 1 { 0.0 } else { i as f64 / (n - 1) as f64 };
        r.push(sample(x, 16));
        g.push(sample(x, 8));
        b.push(sample(x, 0));
    }
    LutIr { n, r, g, b }
}

// ---------------- stage 1: whole-program collection ----------------

/// v87 SPATIAL: the drawq call-site fold. Walks every drawq(#arch, ...)
/// statement in the program (all fn bodies), groups them by SLOT, and
/// folds r / rgba / tok into slot constants when EVERY call site passes
/// the same LITERAL (the Q24.8 raw for r — the exact f32 the VM leaf
/// computes; the u32 bit pattern for rgba; the clamped u16 for tok).
/// Any non-literal or differing site marks the field Varies (the ring
/// row keeps it — the fold never changes semantics, only storage).
#[derive(Clone, Copy)]
enum FoldState {
    Unknown,
    Const(i64),
    Varies,
}

/// The literal extractor for the drawq fold: IntLit/FixLit carry the
/// raw integer cells the VM pushes (the Q24.8 raw for r; the u32 bit
/// pattern for rgba; the pre-clamp payload for tok).
fn lit_i64(e: &crate::ast::Expr) -> Option<i64> {
    match e {
        crate::ast::Expr::IntLit(v) => Some(*v as i64),
        crate::ast::Expr::FixLit(v) => Some(*v as i64),
        _ => None,
    }
}

fn fold_drawq_consts(
    prog: &Program,
    atom_names: &[String],
    slots: &[PrimSlot],
) -> Vec<Option<DrawqConst>> {
    let mut r_state: Vec<FoldState> = slots.iter().map(|_| FoldState::Unknown).collect();
    let mut rgba_state: Vec<FoldState> = slots.iter().map(|_| FoldState::Unknown).collect();
    let mut tok_state: Vec<FoldState> = slots.iter().map(|_| FoldState::Unknown).collect();
    let mut seen: Vec<bool> = slots.iter().map(|_| false).collect();
    // the atom -> slot index map (declaration order — the checker's law)
    let mut slot_of: std::collections::HashMap<String, usize> = std::collections::HashMap::new();
    for (i, s) in slots.iter().enumerate() {
        slot_of.insert(s.name.clone(), i);
    }
    fn step(st: &mut FoldState, v: Option<i64>) {
        *st = match (*st, v) {
            (FoldState::Unknown, Some(x)) => FoldState::Const(x),
            (FoldState::Unknown, None) => FoldState::Varies,
            (FoldState::Const(prev), Some(x)) if prev == x => FoldState::Const(prev),
            _ => FoldState::Varies,
        };
    }
    fn fold_stmts(
        stmts: &[Stmt],
        atom_names: &[String],
        slot_of: &std::collections::HashMap<String, usize>,
        r_state: &mut [FoldState],
        rgba_state: &mut [FoldState],
        tok_state: &mut [FoldState],
        seen: &mut [bool],
    ) {
        for s in stmts {
            match s {
                Stmt::DrawQ { kind: _, arch, x: _, y: _, z: _, r, tok, rgba, obox, emitter } => {
                    if emitter.is_some() { continue; }
                    let name = atom_names.get(*arch as usize).cloned().unwrap_or_default();
                    if let Some(&si) = slot_of.get(&name) {
                        seen[si] = true;
                        if obox.is_some() {
                            r_state[si] = FoldState::Varies;
                            tok_state[si] = FoldState::Varies;
                        } else {
                            step(&mut r_state[si], lit_i64(r));
                            step(&mut tok_state[si], lit_i64(tok));
                        }
                        step(&mut rgba_state[si], lit_i64(rgba));
                    }
                }
                Stmt::At { inner, .. } => {
                    fold_stmts(std::slice::from_ref(inner), atom_names, slot_of, r_state, rgba_state, tok_state, seen)
                }
                Stmt::If(_, a, b) => {
                    fold_stmts(a, atom_names, slot_of, r_state, rgba_state, tok_state, seen);
                    fold_stmts(b, atom_names, slot_of, r_state, rgba_state, tok_state, seen);
                }
                Stmt::While(_, body) | Stmt::For(_, _, body) | Stmt::ForNum(_, _, _, body) => {
                    fold_stmts(body, atom_names, slot_of, r_state, rgba_state, tok_state, seen);
                }
                Stmt::Switch(_, arms, default) => {
                    for (_, body) in arms {
                        fold_stmts(body, atom_names, slot_of, r_state, rgba_state, tok_state, seen);
                    }
                    if let Some(d) = default {
                        fold_stmts(d, atom_names, slot_of, r_state, rgba_state, tok_state, seen);
                    }
                }
                _ => {}
            }
        }
    }
    for f in &prog.fns {
        fold_stmts(&f.body, atom_names, &slot_of, &mut r_state, &mut rgba_state, &mut tok_state, &mut seen);
    }
    (0..slots.len())
        .map(|i| {
            if !seen[i] {
                return None; // no call sites: nothing to fold (and nothing to drop)
            }
            let r = match r_state[i] {
                FoldState::Const(raw) => Some(raw as f32 / 256.0),
                _ => None,
            };
            let rgba = match rgba_state[i] {
                FoldState::Const(v) => Some(v as u32),
                _ => None,
            };
            let token = match tok_state[i] {
                FoldState::Const(v) => Some(v.clamp(0, 65535) as u16),
                _ => None,
            };
            let c = DrawqConst { r, rgba, token };
            if c.is_any() { Some(c) } else { None }
        })
        .collect()
}

/// v88 T4 — THE DEFAULT PROFILE's entity-plane addresses (the runtime's
/// core.zig constants for the shipped 512-entity/16-type profile; pinned
/// by the bridge's comptime cross-check in lila_mosaic.zig — a different
/// engine profile fails the build LOUDLY, never silently mis-addresses).
pub const SOA_MAX_ENT: u32 = 512;
pub const SOA_MAX_TYPES: u32 = 16;
pub const SOA_BM_WORDS: u32 = (SOA_MAX_ENT + 63) / 64; // 8
pub const SOA_META_STRIDE: u32 = SOA_MAX_ENT * 2 + SOA_BM_WORDS * 8; // 1088
pub const SOA_ADDR_META: u32 = 0x0100;
pub const SOA_ADDR_DENSE: u32 = 0x8000; // alignUp(ADDR_META + MAX_TYPES * META_STRIDE, 0x8000)
pub const SOA_DENSE_STRIDE: u32 = SOA_MAX_ENT * 64; // 32768

/// Resolve every `from <Entity>` binding: the type ordinal, the x/y/z(/r)
/// field descriptors (bit offset + width in the DENSE row — the same
/// layout math the checker runs), and the baked base addresses. The
/// binding needs `x: fixed`, `y: fixed`, `z: fixed` dense fields (the
/// Q24.8 positions); `r: fixed` is optional (omitted, the radius bakes
/// as the constant 1.0 and the cold rows are FULLY constant — built
/// once). The rgba/token bake as the slot defaults (0xFFFFFFFF / 0): a
/// bound slot is a POSITION alias; the shading payload is the
/// manifest's own contract (the ABI host feed stays free to stage
/// colored twins).
fn resolve_soa_bindings(
    prog: &Program,
    render_name: &str,
    prims: &[PrimSlot],
) -> Result<Vec<SoaBinding>, String> {
    let mut out = Vec::new();
    for (si, p) in prims.iter().enumerate() {
        let Some(ent_name) = &p.soa_bind else { continue };
        let ei = prog
            .entities
            .iter()
            .position(|e| &e.name == ent_name)
            .ok_or_else(|| {
                format!(
                    "render #{}: `from {}` — no such entity type (declare `entity {} {{ ... }}`)",
                    render_name, ent_name, ent_name
                )
            })?;
        let ed = &prog.entities[ei];
        let cap_ent = prog
            .game
            .as_ref()
            .and_then(|g| g.capacity)
            .unwrap_or(512);
        let (info, row_bytes) = crate::checker::layout::build_fields(
            &ed.fields,
            None,
            &ed.name,
            cap_ent,
            ed.max_live_override,
        )?;
        let want = |name: &str| -> Result<SoaField, String> {
            let f = info
                .fields
                .iter()
                .find(|f| f.name == name)
                .ok_or_else(|| {
                    format!(
                        "render #{}: `from {}` — the entity needs a `{}` field (the Q24.8 position feed)",
                        render_name, ent_name, name
                    )
                })?;
            if f.cold {
                return Err(format!(
                    "render #{}: `from {}` — the `{}` field is COLD (side-table); the binding needs DENSE row fields",
                    render_name, ent_name, name
                ));
            }
            if f.vt != crate::checker::VT::Fixed || f.bits != 32 {
                return Err(format!(
                    "render #{}: `from {}` — the `{}` field must be `fixed` (the Q24.8 32-bit cell; the sign rides the bit pattern)",
                    render_name, ent_name, name
                ));
            }
            Ok(SoaField { bit_off: f.off_bits as u32, bits: f.bits, signed: f.signed })
        };
        let x = want("x")?;
        let y = want("y")?;
        let z = want("z")?;
        let r = match info.fields.iter().find(|f| f.name == "r" && !f.cold) {
            Some(f) => {
                if f.vt != crate::checker::VT::Fixed || f.bits != 32 {
                    return Err(format!(
                        "render #{}: `from {}` — the `r` field must be `fixed` (the Q24.8 radius cell)",
                        render_name, ent_name
                    ));
                }
                Some(SoaField { bit_off: f.off_bits as u32, bits: f.bits, signed: f.signed })
            }
            None => None,
        };
        let t = ei as u32;
        out.push(SoaBinding {
            entity: ent_name.clone(),
            slot: si as u32,
            type_index: t,
            x,
            y,
            z,
            r,
            r_const: 1.0,
            rgba: 0xFFFFFFFF,
            token: 0,
            row_stride: row_bytes as u32,
            bm_base: SOA_ADDR_META + t * SOA_META_STRIDE + SOA_MAX_ENT * 2,
            bm_words: SOA_BM_WORDS,
            row_base: SOA_ADDR_DENSE + t * SOA_DENSE_STRIDE,
            line: p.capacity, // audit slot only (the line isn't carried in PrimSlot)
        });
    }
    Ok(out)
}


/// The cart path as it is WRITTEN INTO the generated header: relative to the
/// project root (the nearest ancestor of the cart that holds `compiler/` and
/// `runtime/`), so the emitted file is the same bytes from any checkout root.
/// One source of truth: the header never carries a machine path.
fn cart_label(cart: &str) -> String {
    let p = std::path::Path::new(cart);
    let abs = if p.is_absolute() {
        p.to_path_buf()
    } else {
        match std::env::current_dir() {
            Ok(c) => c.join(p),
            Err(_) => return cart.to_string(),
        }
    };
    for anc in abs.ancestors() {
        if anc.join("compiler").is_dir() && anc.join("runtime").is_dir() {
            if let Ok(rel) = abs.strip_prefix(anc) {
                return rel.to_string_lossy().replace('\\', "/");
            }
        }
    }
    cart.to_string()
}

pub fn collect(prog: &Program, cart: &str, atom_names: &[String]) -> Result<RenderManifest, String> {
    if prog.renders.len() > 1 {
        let names: Vec<String> = prog.renders.iter().map(|r| format!("#{}", r.name)).collect();
        return Err(format!(
            "one render block per cart (found {}: {}) — the analytic plane is singular",
            prog.renders.len(),
            names.join(", ")
        ));
    }
    let rd = &prog.renders[0];

    // style resolution (forward refs are legal — resolve after parse)
    let mut style: Option<StyleIr> = None;
    if let Some(sname) = &rd.style {
        let matches: Vec<&StyleDecl> = prog.styles.iter().filter(|s| &s.name == sname).collect();
        let sd = match matches.len() {
            0 => {
                return Err(format!(
                    "render #{}: style #{} is not declared (add a `style #{} {{ ... }}` block)",
                    rd.name, sname, sname
                ))
            }
            1 => matches[0],
            _ => {
                return Err(format!(
                    "style #{} declared {} times (line {} first) — style names are cart-global",
                    sname,
                    matches.len(),
                    matches[0].line
                ))
            }
        };
        // S7: the baked sun — normalize in f64, round ONCE to f32 (written
        // into the manifest; the rounding is part of the contract)
        let (sx, sy, sz) = sd.sun;
        let len = (sx * sx + sy * sy + sz * sz).sqrt();
        let sun = [(sx / len) as f32, (sy / len) as f32, (sz / len) as f32];
        // tau = the FIRST cel threshold (the legacy manifest field; the
        // whole band list rides `light`)
        let tau = match &sd.light {
            LightKind::Cel(ts) => *ts.first().unwrap_or(&0.0),
            LightKind::Flat => 0.0,
        };
        let ramp = sd.ramp.as_ref().map(synthesize_lut);
        // v79 wave 3 — the fog IR: color /255 per channel (the kernel's
        // exact rgba-decode form), the blend scale 1/(end-start) computed
        // in f64 and rounded ONCE (the S7 law)
        let fog = sd.fog.map(|f| {
            let inv = 1.0 / ((f.end - f.start) as f64);
            FogIr {
                r: ((f.color >> 16) & 0xFF) as f32 * (1.0 / 255.0),
                g: ((f.color >> 8) & 0xFF) as f32 * (1.0 / 255.0),
                b: (f.color & 0xFF) as f32 * (1.0 / 255.0),
                start: f.start,
                end: f.end,
                inv: inv as f32,
            }
        });
        // v86 wave 4 — THE MATERIAL FOLD (every constant synthesized in
        // f64 at collect time, rounded ONCE to f32: the S7 law — there is
        // no runtime transcendental anywhere in the kernel)
        let hemi = sd.hemi.map(|h| HemiIr {
            ground: [
                ((h.ground >> 16) & 0xFF) as f32 * (1.0 / 255.0),
                ((h.ground >> 8) & 0xFF) as f32 * (1.0 / 255.0),
                (h.ground & 0xFF) as f32 * (1.0 / 255.0),
            ],
            sky: [
                ((h.sky >> 16) & 0xFF) as f32 * (1.0 / 255.0),
                ((h.sky >> 8) & 0xFF) as f32 * (1.0 / 255.0),
                (h.sky & 0xFF) as f32 * (1.0 / 255.0),
            ],
        });
        // GGX: ALPHA_SQ = (roughness * roughness)^2 = r^4 (f64, one
        // round); A2_OVER_PI = ALPHA_SQ / pi (f64, one round). The
        // kernel's d = nh2*(ALPHA_SQ-1)+1 in [ALPHA_SQ, 1] — never zero,
        // so spec = A2_OVER_PI/(d*d) is finite everywhere (peak 1/(pi*a2),
        // floor a2/pi — the exact rational D_GGX).
        let gloss = sd.gloss.map(|r| {
            let rr = r * r;
            let alpha_sq = rr * rr;
            let a2_over_pi = alpha_sq / std::f64::consts::PI;
            GlossIr {
                alpha_sq: alpha_sq as f32,
                a2_over_pi: a2_over_pi as f32,
            }
        });
        // the rim tint resolution (the manifest records the RESULT):
        // explicit > the hemi sky color > white
        let rim = sd.rim.map(|r| {
            let tint_rgb = r
                .tint
                .or(sd.hemi.map(|h| h.sky))
                .unwrap_or(0xFFFFFF);
            RimIr {
                strength: r.strength,
                tint: [
                    ((tint_rgb >> 16) & 0xFF) as f32 * (1.0 / 255.0),
                    ((tint_rgb >> 8) & 0xFF) as f32 * (1.0 / 255.0),
                    (tint_rgb & 0xFF) as f32 * (1.0 / 255.0),
                ],
            }
        });
        let vignette = sd.vignette.as_ref().map(|c| PolyIr { coeffs: c.clone() });
        style = Some(StyleIr {
            name: sd.name.clone(),
            light: sd.light.clone(),
            sun,
            tau,
            ramp,
            fog,
            quantize: sd.quantize,
            hemi,
            gloss,
            metallic: sd.metallic,
            rim,
            vignette,
            ao_rate: sd.ao_rate,
            scatter_rate: sd.scatter_rate,
        });
    }

    // the plane: declared max_prims (<= the ABI ceiling), else the slot sum
    let sum: u64 = rd.prims.iter().map(|p| p.capacity as u64).sum();
    let max_prims = match rd.max_prims {
        Some(v) => {
            if v > ABI_MAX_PRIMS {
                return Err(format!(
                    "render #{}: max_prims {} exceeds the ABI ceiling {} (lila.h LILA_MOSAIC_MAX_PRIMS)",
                    rd.name, v, ABI_MAX_PRIMS
                ));
            }
            v
        }
        None => {
            // The SLOT caps are the drawq plane's wire caps (their real
            // ceiling is the OutArena's row capacity at load, not a fixed
            // count). The analytic TABLE — the generated module's static
            // arrays — is still the ABI ceiling, so max_prims clamps to
            // it: a frame with more rows than the table renders nothing
            // while every row stays streamed in the plane.
            (sum.max(1) as u32).min(ABI_MAX_PRIMS)
        }
    };

    let mut kinds: Vec<PrimKind> = Vec::new();
    for p in &rd.prims {
        if !kinds.contains(&p.kind) {
            kinds.push(p.kind);
        }
    }
    if kinds.is_empty() {
        return Err(format!("render #{}: no prim kinds", rd.name));
    }
    // a cel style needs a SURFACE to shade — a glow-only manifest with a
    // style is a contract violation, refused loudly
    if let Some(st) = &style {
        if st.emits_kernel()
            && !kinds.contains(&PrimKind::Sphere)
            && !kinds.contains(&PrimKind::Capsule)
            && !kinds.contains(&PrimKind::Box)
            // a meshlet row carries a decoded normal, so it is a surface too
            && !kinds.contains(&PrimKind::Mesh)
        {
            return Err(format!(
                "render #{}: style #{} needs a surface class — add `prim sphere ...` (glow rows have no normals to shade)",
                rd.name, st.name
            ));
        }
    }

    let tile = rd.tile.unwrap_or(32);
    let inventory = inventory(prog);
    // v88 T4: resolve the zero-copy SoA bindings (the entity ordinal +
    // the x/y/z(/r) field descriptors + the baked profile addresses)
    let soa_bindings = resolve_soa_bindings(prog, &rd.name, &rd.prims)?;
    // v87 SPATIAL: the drawq dead-field fold (the constant r/rgba/tok per
    // slot — the ring row drops the folded fields; the staged bridge
    // re-injects them at read time)
    let drawq_consts = fold_drawq_consts(prog, atom_names, &rd.prims);
    let mut slots = rd.prims.clone();
    for (slot, c) in slots.iter_mut().zip(drawq_consts) {
        slot.drawq_const = c;
    }
    let mut m = RenderManifest {
        cart: cart_label(cart),
        render_name: rd.name.clone(),
        kinds,
        slots,
        max_prims,
        tile,
        style,
        soa_bindings,
        inventory,
        hash: 0,
    };
    m.hash = fnv1a64(canonical_key(&m).as_bytes());
    Ok(m)
}

// ---------------- stage 3/4: emission + the content-addressed cache ----------------

pub struct EmitResult {
    pub zig: String,
    pub wgsl: String,
    pub json: String,
}

/// Emit all three artifacts. Validation happens in render_verb (which can
/// keep the rejected shader next to the output for debugging).
pub fn emit_all(m: &RenderManifest) -> EmitResult {
    // opt::render slice 1: the modern drawq kernel is APPENDED to both
    // artifacts — the legacy geometry plane above it is emitted byte for
    // byte as before (RG1 diffs it against the pre-change artifact), so a
    // modern arm can never move a legacy pixel.
    let mp = crate::opt::render_modern::plan_modern(m);
    let mut zig = render_emit::emit_zig(m);
    zig.push_str(&crate::opt::render_modern::emit_modern_zig(m, &mp));
    let mut wgsl = render_emit::emit_wgsl(m);
    wgsl.push_str(&crate::opt::render_modern::emit_modern_wgsl(m, &mp));
    EmitResult {
        zig,
        wgsl,
        json: render_emit::emit_manifest_json(m),
    }
}

/// Kind-specialized emission. `modern_only` drops the legacy analytic-SDF
/// geometry plane: a cart whose render block declares modern primitive kinds
/// uses the 64 B drawq row kernel (`emit_modern_zig`) exclusively, so the
/// legacy plane is dead code. The modern WGSL section is self-contained
/// (bindings + entry point), so it is emitted alone too.
pub fn emit_specialized(m: &RenderManifest, modern_only: bool) -> EmitResult {
    if !modern_only {
        return emit_all(m);
    }
    let mp = crate::opt::render_modern::plan_modern(m);
    let mut zig = String::from(
        "const std = @import(\"std\");\n\n// Modern-only Mosaic kernel (specialized by emitted primitive kinds).\n// Undeclared kind arms and their helpers are not emitted; the legacy SDF\n// plane is dead because every declared kind has a modern arm.\npub const MOSAIC_S_NEAR: f32 = 0.5;\npub const MOSAIC_S_FAR: f32 = 50.0;\n",
    );
    // The modern arms call the same lane-wise vector solvers the legacy plane
    // defines. Extract ONLY those helpers from the same generated emission
    // (never hand-copied) and keep only the ones the declared arms can call.
    if mp.has("sphere") || mp.has("glow") || mp.has("capsule") || mp.has("box") {
        let full = render_emit::emit_zig(m);
        if let (Some(a), Some(b)) = (
            full.find("const VL = 8;"),
            full.find("// ---------------- the style plane"),
        ) {
            let mut helpers = full[a..b].to_string();
            let mut strip_fn = |s: &mut String, name: &str| {
                let pat_a = format!("inline fn {name}(");
                let pat_b = format!("pub fn {name}(");
                let st_opt = s.find(&pat_a).or_else(|| s.find(&pat_b));
                if let Some(st) = st_opt {
                    if let Some(rel) = s[st..].find('{') {
                        let open = st + rel;
                        let mut depth = 0i32;
                        let bytes = s.as_bytes();
                        let mut i = open;
                        while i < bytes.len() {
                            match bytes[i] {
                                b'{' => depth += 1,
                                b'}' => {
                                    depth -= 1;
                                    if depth == 0 {
                                        let mut end = i + 1;
                                        while end < bytes.len() && bytes[end] != b'\n' { end += 1; }
                                        if end < bytes.len() { end += 1; }
                                        s.replace_range(st..end, "");
                                        break;
                                    }
                                }
                                _ => {}
                            }
                            i += 1;
                        }
                    }
                }
            };
            strip_fn(&mut helpers, "zSlabTraceVec");
            strip_fn(&mut helpers, "solidTraceVec");
            strip_fn(&mut helpers, "renderTileVec");
            if !(mp.has("sphere") || mp.has("glow")) {
                strip_fn(&mut helpers, "solidTraceVecSphere");
            }
            if !mp.has("capsule") {
                strip_fn(&mut helpers, "capsuleTraceVec");
            }
            if !mp.has("box") {
                strip_fn(&mut helpers, "boxTraceVec");
            }
            zig.push_str("\n");
            zig.push_str(&helpers);
        }
    }
    zig.push_str(&crate::opt::render_modern::emit_modern_zig(m, &mp));
    let wgsl = crate::opt::render_modern::emit_modern_wgsl(m, &mp);
    EmitResult { zig, wgsl, json: render_emit::emit_manifest_json(m) }
}

fn write_atomic(path: &str, bytes: &[u8]) -> Result<(), String> {
    if let Some(dir) = std::path::Path::new(path).parent() {
        std::fs::create_dir_all(dir).map_err(|e| format!("cannot create '{}': {}", dir.display(), e))?;
    }
    std::fs::write(path, bytes).map_err(|e| format!("cannot write '{}': {}", path, e))
}

/// The `lilac render` verb body. Returns Ok(true) when artifacts were
/// emitted (a render block was present), Ok(false) when the run was the
/// derived-fallback audit only (nothing emitted — no existing cart's bytes
/// change).
pub fn render_verb(prog: &Program, cart: &str, out_dir: &str, atom_names: &[String]) -> Result<bool, String> {
    render_verb_opts(prog, cart, out_dir, atom_names, false, false)
}

pub fn render_verb_opts(
    prog: &Program,
    cart: &str,
    out_dir: &str,
    atom_names: &[String],
    modern_only: bool,
    soul_opt: bool,
) -> Result<bool, String> {
    // v90 AUTO RENDER: no authored block? derive one from the draw calls, so
    // `lilac render` specializes any game with zero manual declarations.
    // the announcement (notice + glow warning) comes from the one shared
    // call site — this verb prints nothing of its own
    let derived: Option<Program> = if prog.renders.is_empty() {
        crate::checker::announce_auto_render(prog, atom_names).map(|rd| {
            let mut p = prog.clone();
            p.renders.push(rd);
            p
        })
    } else {
        None
    };
    let prog: &Program = derived.as_ref().unwrap_or(prog);
    let inv = inventory(prog);
    if prog.renders.is_empty() {
        println!("{}: no render block — the derived audit (nothing synthesized; no bytes change):", cart);
        println!(
            "  draws: {} sprite, {} text, {} num, {} draw3d, {} drawq; sprite tokens: {} fill, {} grad, {} add, {} pat; sdf blocks: {}",
            inv.sprite_draws, inv.text_draws, inv.num_draws, inv.draw3d, inv.drawq,
            inv.fill_tokens, inv.grad_tokens, inv.add_tokens, inv.pat_tokens, inv.sdfs
        );
        println!("  an authored `render #name {{ prim sphere ... ; style: #s; }}` block is what opts in (docs/OPT_RENDER.md section 4)");
        return Ok(false);
    }

    let t0 = Instant::now();
    let m = collect(prog, cart, atom_names)?;
    std::fs::create_dir_all(out_dir).map_err(|e| format!("cannot create '{}': {}", out_dir, e))?;
    let cache_dir = format!(
        "{}/.render_cache/{}{}",
        out_dir,
        m.hash_hex(),
        if modern_only { "_modern_only" } else { "" }
    );
    let zig_path = format!("{}/generated_renderer.zig", out_dir);
    let wgsl_path = format!("{}/generated_renderer.wgsl", out_dir);
    let json_path = format!("{}/render_manifest.json", out_dir);

    // stage 4: the content-addressed cache. The key covers the render+style
    // blocks and the emitter version — editing gameplay code never touches
    // it, so the <50 ms loop is a hash + file copy (measured, printed).
    let cached = [
        format!("{}/generated_renderer.zig", cache_dir),
        format!("{}/generated_renderer.wgsl", cache_dir),
        format!("{}/render_manifest.json", cache_dir),
    ];
    let hit = cached.iter().all(|p| std::path::Path::new(p).exists());
    if hit {
        let t1 = Instant::now();
        for (src, dst) in cached.iter().zip([&zig_path, &wgsl_path, &json_path]) {
            if let Ok(bytes) = std::fs::read(src) {
                write_atomic(dst, &bytes)?;
            } else {
                return Err(format!("cache read failed: {}", src));
            }
        }
        let ms = t1.elapsed().as_secs_f64() * 1000.0;
        print_report(&m, true, ms, t0);
        v2_verb(prog, &m, cart, out_dir)?;
        return Ok(true);
    }

    let mut emitted = emit_specialized(&m, modern_only);
    // v2.62.2 — the `--soul-opt` splice lands BEFORE the naga
    // validation so the LEDGER itself is validated as part of the
    // emitted shader (fail-closed: if the append ever broke the WGSL,
    // the build fails here — the same broken-shader doctrine)
    let soul_ledger = if crate::opt::render_soul::soul_opt_enabled(soul_opt) {
        crate::opt::render_soul::splice_soul_ledger(&mut emitted)
    } else {
        String::new()
    };
    // a broken shader is a BROKEN BUILD (the `lilac shader` doctrine) — but
    // the rejected artifact stays next to the output so the dev can see it
    if let Err(e) = crate::opt::wgsl::validate_wgsl(&emitted.wgsl, "generated_renderer") {
        let _ = write_atomic(&format!("{}/generated_renderer.rejected.wgsl", out_dir), emitted.wgsl.as_bytes());
        return Err(e);
    }
    let ms = emitted_ms(t0);
    write_atomic(&zig_path, emitted.zig.as_bytes())?;
    write_atomic(&wgsl_path, emitted.wgsl.as_bytes())?;
    write_atomic(&json_path, emitted.json.as_bytes())?;
    // populate the cache (best-effort: a read-only out dir still emits)
    let _ = write_atomic(&cached[0], emitted.zig.as_bytes());
    let _ = write_atomic(&cached[1], emitted.wgsl.as_bytes());
    let _ = write_atomic(&cached[2], emitted.json.as_bytes());
    // v2.62.3 — the bounded render cache: every render/style edit
    // leaves a new hash dir (3 artifacts) and NOTHING ever removed
    // the old ones — the dir grows unboundedly across a project's
    // life (disk memory). Keep the newest N (default 8; the
    /// LILA_RENDER_CACHE_MAX env overrides; 0 = unbounded), remove
    // older ones best-effort. A pruned dir only loses its
    /// accelerator role — the emitter rebuilds it on demand.
    {
        let max: usize = std::env::var("LILA_RENDER_CACHE_MAX")
            .ok()
            .and_then(|v| v.parse().ok())
            .unwrap_or(8);
        if max > 0 {
            if let Ok(rd) = std::fs::read_dir(format!("{}/.render_cache", out_dir)) {
                let mut dirs: Vec<(std::time::SystemTime, std::path::PathBuf)> = rd
                    .filter_map(|e| e.ok())
                    .filter(|e| e.file_type().map(|t| t.is_dir()).unwrap_or(false))
                    .filter_map(|e| {
                        let meta = e.metadata().ok()?;
                        Some((meta.modified().ok()?, e.path()))
                    })
                    .collect();
                if dirs.len() > max {
                    dirs.sort();
                    let n_prune = dirs.len() - max;
                    for (_, path) in dirs.into_iter().take(n_prune) {
                        let _ = std::fs::remove_dir_all(path);
                    }
                }
            }
        }
    }
    print_report(&m, false, ms, t0);
    if !soul_ledger.is_empty() {
        println!("  soul-opt: ledger appended to generated_renderer.zig/.wgsl");
    }
    v2_verb(prog, &m, cart, out_dir)?;
    Ok(true)
}

/// v83 OPT_RENDER v2 — the World & Visual Semantics synthesis (Stage 1-3:
/// analyze -> synthesize -> emit). Presence of a `world { ... }` block
/// opts the cart in; the artifacts ride the v1 output dir with their OWN
/// content-addressed cache — keyed by the STRUCTURAL hash (the six
/// invariants), so gameplay/level edits reuse the cached plan in the
/// <50 ms loop while structural edits re-derive.
fn v2_verb(prog: &Program, m: &RenderManifest, cart: &str, out_dir: &str) -> Result<(), String> {
    if prog.world.is_none() {
        return Ok(()); // not a v2 cart — the v1 path is the whole story
    }
    let t0 = Instant::now();
    let a = crate::opt::render_analyze::analyze(prog, cart)?;
    let plan = crate::opt::render_synth::synthesize(a, m.max_prims, m.tile)?;

    // the STRUCTURAL cache: the key covers ONLY the six invariants (never
    // the cart's bytes — the cache-hit proof the gate pins)
    let v2_cache = format!("{}/.render_cache_v2/{}", out_dir, plan.analysis.hash_hex());
    let artifacts: Vec<(String, String)> = {
        let mut v: Vec<(String, String)> = vec![
            ("gen_render_plan.zig".into(), format!("{}/gen_render_plan.zig", out_dir)),
            ("lila_gpu_abi.h".into(), format!("{}/lila_gpu_abi.h", out_dir)),
            ("render_plan.json".into(), format!("{}/render_plan.json", out_dir)),
        ];
        for p in &plan.passes {
            let stem = p.name();
            v.push((format!("gen_pass_{}.wgsl", stem), format!("{}/gen_pass_{}.wgsl", out_dir, stem)));
        }
        v
    };
    let hit = artifacts
        .iter()
        .all(|(name, _)| std::path::Path::new(&format!("{}/{}", v2_cache, name)).exists());
    if hit {
        // the <50 ms loop: hash + copy (measured, printed)
        let t1 = Instant::now();
        for (name, dst) in &artifacts {
            let bytes = std::fs::read(format!("{}/{}", v2_cache, name))
                .map_err(|e| format!("v2 cache read failed: {}", e))?;
            write_atomic(dst, &bytes)?;
        }
        let ms = t1.elapsed().as_secs_f64() * 1000.0;
        v2_report(&plan, true, ms, t0);
        return Ok(());
    }

    let emitted = crate::opt::render_emit_v2::emit_v2(&plan, m);
    // a broken kernel is a BROKEN BUILD (the `lilac shader` doctrine)
    for (name, src) in &emitted.passes {
        if name != "analytic" { // the analytic stub carries no entry point
            crate::opt::wgsl::validate_wgsl(src, name)?;
        }
    }
    let ms = emitted_ms(t0);
    write_atomic(&artifacts[0].1, emitted.plan_zig.as_bytes())?;
    for (name, src) in &emitted.passes {
        let file = format!("gen_pass_{}.wgsl", name);
        let dst = artifacts.iter().find(|(n, _)| *n == file).expect("artifact list covers passes");
        write_atomic(&dst.1, src.as_bytes())?;
    }
    write_atomic(&format!("{}/lila_gpu_abi.h", out_dir), emitted.gpu_abi_h.as_bytes())?;
    write_atomic(&format!("{}/render_plan.json", out_dir), emitted.plan_json.as_bytes())?;
    // populate the structural cache (best-effort: read-only out dirs still emit)
    for (name, dst) in &artifacts {
        if let Ok(bytes) = std::fs::read(dst) {
            let _ = std::fs::create_dir_all(&v2_cache);
            let _ = write_atomic(&format!("{}/{}", v2_cache, name), &bytes);
        }
    }
    v2_report(&plan, false, ms, t0);
    Ok(())
}

fn v2_report(plan: &crate::opt::render_synth::RenderPlan, hit: bool, ms: f64, t0: Instant) {
    let a = &plan.analysis;
    println!(
        "{}: opt::render v2 synthesis -> structural hash {} [{} + {} + {}]",
        a.cart,
        a.hash_hex(),
        topo_word_v2(a),
        dof_word_v2(a),
        depth_word_v2(a)
    );
    for line in &plan.report {
        println!("  {}", line);
    }
    println!(
        "  v2 artifacts: gen_render_plan.zig + {} pass kernel(s) + lila_gpu_abi.h + render_plan.json | cache: {} ({:.2} ms{})",
        plan.passes.len(),
        if hit { "HIT (structural — gameplay edits reuse)" } else { "MISS (emitted + cached)" },
        ms,
        {
            let total = t0.elapsed().as_secs_f64() * 1000.0;
            if hit { format!("; total {:.2} ms — the <50 ms loop", total) } else { format!("; total {:.2} ms", total) }
        }
    );
}

fn topo_word_v2(a: &crate::opt::render_analyze::WorldAnalysis) -> &'static str {
    use crate::ast::SpaceKind::*;
    match a.topology {
        Plane2d => "2D_plane",
        Iso25d => "2.5D_isometric",
        Heightmap => "heightmap",
        VoxelGrid => "voxel_grid",
        Free3d => "free_3D",
    }
}

fn dof_word_v2(a: &crate::opt::render_analyze::WorldAnalysis) -> &'static str {
    use crate::ast::CameraDof::*;
    match a.camera {
        Locked => "locked",
        TranslateOnly => "translate_only",
        FixedAngle(_) => "fixed_angle",
        Free6dof => "free_6dof",
    }
}

fn depth_word_v2(a: &crate::opt::render_analyze::WorldAnalysis) -> &'static str {
    match a.depth_order {
        crate::opt::render_analyze::DepthOrder::PainterStrict => "painter_strict",
        crate::opt::render_analyze::DepthOrder::MonotonicAxis => "monotonic_axis",
        crate::opt::render_analyze::DepthOrder::Arbitrary3d => "arbitrary_3d",
    }
}

fn emitted_ms(t0: Instant) -> f64 {
    t0.elapsed().as_secs_f64() * 1000.0
}

fn print_report(m: &RenderManifest, hit: bool, ms: f64, t0: Instant) {
    let kinds: Vec<&str> = m.kinds.iter().map(|k| k.name()).collect();
    println!("{}: opt::render {} synthesis -> manifest {} [{}]", m.cart, EMITTER_VERSION, m.hash_hex(), {
        let dirs: Vec<String> = m.slots.iter().map(|s| format!("{} {} ({})", s.kind.name(), s.name, s.capacity)).collect();
        dirs.join(", ")
    });
    println!("  render #{}: kinds {} ({}), plane {} prims{}",
        m.render_name,
        kinds.join("+"),
        m.tile,
        m.max_prims,
        if m.max_prims < ABI_MAX_PRIMS {
            format!(" (bridge statics shrink {} -> {})", ABI_MAX_PRIMS, m.max_prims)
        } else {
            String::new()
        }
    );
    match &m.style {
        None => println!("  style: none — gr..ga stay the legacy glow accumulation (bit-identical, RG4)"),
        Some(st) => {
            match &st.light {
                LightKind::Flat => println!(
                    "  style #{}: flat — {}",
                    st.name,
                    if st.fog.is_some() || st.quantize.is_some() {
                        "the unlit albedo under the wave-3 nodes".to_string()
                    } else {
                        "no style kernel emitted (the fallback contract)".to_string()
                    }
                ),
                LightKind::Cel(ts) => println!(
                    "  style #{}: cel {} ({}), sun baked ({:.7}, {:.7}, {:.7} — f64-normalized, one round), ramp {}",
                    st.name,
                    if ts.len() == 1 { "2-band".to_string() } else { format!("{}-band", ts.len() + 1) },
                    ts.iter().map(|t| format!("{}", t)).collect::<Vec<_>>().join(" "),
                    st.sun[0], st.sun[1], st.sun[2],
                    match &st.ramp {
                        Some(lut) => format!("-> {}-entry LUT (slope-sized, exact v/255 entries)", lut.n),
                        None => "none (linear lum)".to_string(),
                    }
                ),
            }
            if let Some(f) = &st.fog {
                println!(
                    "  fog: 0x{:06X} [{} .. {}] (the surface blend; f64 inv rounded once: {})",
                    (f.r * 255.0 + 0.5) as u32 * 0x10000 + (f.g * 255.0 + 0.5) as u32 * 0x100 + (f.b * 255.0 + 0.5) as u32,
                    f.start, f.end, f.inv
                );
            }
            if let Some(q) = st.quantize {
                println!("  quantize: {} levels (the output posterize, gr..gb only — alpha never)", q);
            }
            // v86 wave 4: the material turn
            if let Some(h) = &st.hemi {
                println!(
                    "  hemi: ground ({:.3}, {:.3}, {:.3}) sky ({:.3}, {:.3}, {:.3}) — the analytic bounce, one lerp + a ny mix per channel",
                    h.ground[0], h.ground[1], h.ground[2], h.sky[0], h.sky[1], h.sky[2]
                );
            }
            if let Some(g) = &st.gloss {
                println!(
                    "  gloss: ALPHA_SQ {} A2_OVER_PI {} (f64-folded, one round; the rational GGX: d = nh2*(A2-1)+1, spec = A2/pi/(d*d) — zero pow)",
                    g.alpha_sq, g.a2_over_pi
                );
            }
            if let Some(mt) = st.metallic {
                println!("  metallic: {} (spec tint = mix(white, albedo, m) — chrome at 1, plastic at 0)", mt);
            }
            if let Some(r) = &st.rim {
                println!(
                    "  rim: strength {} tint ({:.3}, {:.3}, {:.3}) (Schlick^5: f2 = f*f; fres = f2*f2*f — three multiplies, zero pow)",
                    r.strength, r.tint[0], r.tint[1], r.tint[2]
                );
            }
            if let Some(p) = &st.vignette {
                println!(
                    "  vignette: poly {} (the CUSTOM EQUATION — Horner form in r2n, zero pow; the last output step, alpha never)",
                    p.coeffs.iter().map(|c| format!("{}", c)).collect::<Vec<_>>().join(" ")
                );
            }
        }
    }
    // v86: the per-archetype row shrinking ledger (the manifest's own
    // numbers, from the DECLARED slot capacities — the gate's RG-C1/C2 pin
    // the compact path, the bench measures the per-visit traffic)
    if m.kinds.iter().all(|k| matches!(k, PrimKind::Sphere | PrimKind::Glow)) {
        let n = m.max_prims as usize;
        let n_sph: usize = m
            .slots
            .iter()
            .filter(|s| s.kind == PrimKind::Sphere)
            .map(|s| s.capacity as usize)
            .sum();
        let n_glo: usize = m
            .slots
            .iter()
            .filter(|s| s.kind == PrimKind::Glow)
            .map(|s| s.capacity as usize)
            .sum();
        let abi_bytes = 64 * n;
        let map_bytes = if n_sph > 0 && n_glo > 0 { 4 * n } else { 0 };
        let compact_bytes = 24 * n_sph + 20 * n_glo + map_bytes;
        println!(
            "  compact plane: SphereRow 24 B x {} + GlowRow 20 B x {}{} vs the ABI 64 B x {} — {} B -> {} B ({:.0}% cut; per-visit 124 B -> 48/44 B, GPU storage 140 B -> 24/20 B)",
            n_sph,
            n_glo,
            if map_bytes > 0 {
                format!(" + the id map {} B", map_bytes)
            } else {
                String::new()
            },
            n,
            abi_bytes,
            compact_bytes,
            100.0 * (1.0 - compact_bytes as f64 / abi_bytes as f64)
        );
    }
    println!("  derived audit: {} sprite, {} text, {} num, {} draw3d, {} drawq draws; tokens {}/{}/{}/{} (fill/grad/add/pat); {} sdf blocks",
        m.inventory.sprite_draws, m.inventory.text_draws, m.inventory.num_draws, m.inventory.draw3d, m.inventory.drawq,
        m.inventory.fill_tokens, m.inventory.grad_tokens, m.inventory.add_tokens, m.inventory.pat_tokens,
        m.inventory.sdfs);
    println!("  emitted: generated_renderer.zig (ABI-8 drop-in) + generated_renderer.wgsl (naga-validated) + render_manifest.json");
    println!("  specializations: S1 k-collapse  S2 rotation-normalization  S4 exact-conic-bound (camera-relative, zero transcendentals in binning)  S5 kind-narrowing  S6 cel-squared  S7 baked-sun  S8 ramp-LUT  S11 hemi-bounce (v86)  S12 folded-GGX+metallic (v86)  S13 Schlick^5-rim (v86)  S14 custom-equation Horner (v86)  R1 per-archetype row shrinking (v86)");
    println!("  cache: {} ({:.2} ms {}; total {:.2} ms)",
        if hit { "HIT — files reused" } else { "MISS — emitted + cached" },
        ms,
        if hit { "hash + copy" } else { "emission + naga" },
        t0.elapsed().as_secs_f64() * 1000.0);
    println!("  gate: scripts/render_gate.sh must pass before this ships (docs/OPT_RENDER.md section 10)");
}

// probe
