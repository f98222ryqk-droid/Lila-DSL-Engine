//! ============================================================================
//! LILA OPTIMIZER PIPELINE — the compile-time metaprogramming core.
//! ============================================================================
//!
//! EVERYTHING IN THIS TREE RUNS WHEN THE DEVELOPER WRITES/COMPILES THE CODE
//! (`lilac build` / `lilac shader` / `lilac wavfit`). The player's runtime is
//! a pre-baked executor: it performs ZERO analysis, ZERO fitting, ZERO layout
//! — it only executes the finished math the compiler baked into the .libyte
//! and the emitted artifacts.
//!
//! Pipeline order (driven by main.rs::compile_pipeline):
//!
//!   [parse] ──> [checker] ──> OPT PASSES ──> [codegen] ──> [huffman+libyte]
//!                                  │
//!    opt::ranges   subsystem 1a    global value-range analysis ->
//!                                  minimum bit-widths (u8 declared, u2 needed)
//!    opt::soa      subsystem 1b    cache-line SoA synthesis: zero-hole
//!                                  packing, hot fields into the first 16
//!                                  bytes (one 128-bit register window),
//!                                  physics+render data share the cache line;
//!                                  emits the comptime Zig manifest.
//!    opt::physics  subsystem 3     inequality transformation: Chebyshev
//!                                  guards on dist(), Galois 32-lane collision
//!                                  bitmasks, swept interval tests.
//!    opt::fsm      subsystem 5     AI bit-plane synthesis: state machines ->
//!                                  transition tables evaluated with one
//!                                  shift+mask per entity, branchless.
//!    opt::audio    subsystem 4     (asset phase, before checker) .wav PCM ->
//!                                  O(1) f(t) synthesis programs at build time.
//!    opt::sdf      subsystem 2     (shader phase, separate CLI verb) CSG ->
//!                                  fold + smin-consolidate + autodiff ->
//!                                  branchless WGSL sphere tracer.

pub mod sdf;
pub mod ranges;
/// Slice E10.3b: range-narrowed storage planning for Q32.32 values
/// (standalone analysis; not wired into the default pipeline).
pub mod q32_storage;
pub mod soa;
pub mod physics;
pub mod fsm;
pub mod audio;
pub mod wgsl;
pub mod glsl;
pub mod select;
/// v93 slice 6: Auto-FMA (mul + add/sub -> OP_FMA_F32). OFF by default:
/// `LILA_AUTO_FMA=1` / `lilac build --auto-fma` turns it on for one build.
pub mod fma;
pub mod arena;
pub mod tier;
pub mod cbackend;
pub mod llvm_backend;
/// v77 OPT_RENDER (subsystem 12): the per-game synthesized renderer — the
/// render/style declaration AST, the collector, the cache key, and the
/// `lilac render` verb body (see docs/OPT_RENDER.md).
pub mod render;
pub mod render_analyze; // v83 OPT_RENDER v2: Stage 1 — the Structural World Analyzer
pub mod render_synth; // v83 OPT_RENDER v2: Stage 2 — the Rendering Method Synthesizer
pub mod render_emit_v2;
/// v2.62.2 — the `--soul-opt` hook: the isolated, opt-in bridge to the
/// OmniOpt/soul gfx-synth gate (append-only ledger splice; default builds
/// byte-identical).
pub mod render_soul;
/// v77 OPT_RENDER stage 3: the flat single-pass emitter (generated_renderer
/// .zig / .wgsl / render_manifest.json). Split from render.rs because the
/// emitter is output-only and versioned independently (EMITTER_VERSION
/// rides the cache key).
pub mod render_emit;
/// opt::render slice 1: the MODERN MOSAIC KERNEL — the 64 B drawq row plane
/// (one specialized arm per kind, rotor transforms, octahedral normals, the
/// meshlet bound, the tile clamp and the tangent-cone cull), emitted as a
/// `@Vector(8, f32)` Zig kernel and its scalar WGSL twin.
pub mod render_modern;
/// Slice 3: whole-program AST/ctx optimization over verified LILA-SSA
/// (dead function/shim elimination, cross-block const folding + FMA
/// contraction, Mosaic primitive-kind specialization).
pub mod ssa_ctx;
/// Slice E2: in-process integer equivalence oracle (`omniopt-vdp` + EGGCORE)
/// with verdicts, auto-repair and BuildReport lines.
pub mod equiv;
/// Slice E9: frontend-agnostic VDG static translation validator.
pub mod vdg;
/// Slice E9b: DifferentialHost trait and 4-channel runtime oracle.
pub mod diff_host;

/// Optimizer build report — printed by `lilac build` so the dev SEES what the
/// compiler did to their "naive" code (the unoptimized -> elite story).
#[derive(Default)]
#[derive(Debug)]
pub struct OptReport {
    /// subsystem 1: (field, declared width, synthesized width) narrowings
    pub narrowed: Vec<(String, u8, u8)>,
    /// subsystem 1: bytes saved per entity row by zero-hole repacking
    pub row_bytes_saved: Vec<(String, u16, u16)>, // (entity, before, after)
    /// subsystem 1: hot-register-segment description per entity
    pub hot_segments: Vec<(String, u32, Vec<String>)>, // (entity, bytes, hot fields)
    /// subsystem 3: physics rewrites (site, what)
    pub physics: Vec<(String, String)>,
    /// subsystem 6: branchless SEL rewrites (conditional diamonds + cond-moves)
    pub sel_moves: usize,
    /// v93 slice 6: Auto-FMA (fused sites, skipped sites) — None when the
    /// pass did not run (the default: the flag was off)
    pub auto_fma: Option<(usize, usize)>,
    /// subsystem 7: static spawn budget (entity, proven, capacity, has-dynamic)
    pub arena: Vec<(String, u32, u32, bool)>,
    /// subsystem 7: exact entity-region bytes (Σ live·(row+cold))
    pub arena_bytes: u32,
    /// subsystem 8: schedule proof (systems, RAW edges served, WAR orderings)
    pub schedule: Option<(usize, usize, usize)>,
    /// subsystem 10: compile-proven parallel systems (members, groups)
    pub parallel: Option<(usize, usize)>,
    /// subsystem 11: language synthesis (prefabs + particles) — (kind, detail)
    pub synth: Vec<(String, String)>,
    /// subsystem 9: dictionary synthesis on the text payload (raw, packed)
    pub text_pack: Option<(usize, usize)>,
    /// subsystem 5: fsm synthesis (name, states, table bytes, minimization note)
    pub fsms: Vec<(String, usize, usize, String)>,
    /// subsystem 4: audio fits (atom, model, residual %)
    pub audio: Vec<(String, String, f32)>,
    /// subsystem 2: shader synthesis notes (emitted by `lilac shader`)
    pub shaders: Vec<(String, String)>,
    /// subsystem 0 (TIER PURITY): per-fn tier classification. Tier 0 = full
    /// optimization; Tier 1 = basic only. In v23 every fn is Tier 0 because
    /// no Tier-1 types exist yet; the pass is exercised for the day they do.
    pub tier_purity: Option<tier::TierPurityReport>,
    /// Slice 3: whole-program optimization over verified LILA-SSA.
    pub ssa_ctx: Option<ssa_ctx::Report>,
    /// Slice 3: legacy-AST mirror report (fold/FMA/DFE on `.lila` / host TS).
    pub ast_ctx: Option<ssa_ctx::AstReport>,
    /// Slice E2: original-vs-optimised SSA equivalence oracle report.
    pub equiv: Option<equiv::OracleReport>,
}

impl OptReport {
    pub fn print(&self) {
        if self.narrowed.is_empty() && self.physics.is_empty() && self.fsms.is_empty()
            && self.audio.is_empty() && self.row_bytes_saved.is_empty()
            && self.synth.is_empty() && self.ssa_ctx.is_none() && self.ast_ctx.is_none()
            && self.equiv.is_none()
        {
            return; // legacy game: optimizer found nothing to do — silence is golden
        }
        println!("  optimizer:");
        if let Some(s) = &self.ssa_ctx {
            println!(
                "    [3] ssa-ctx: fns {} -> {} ({} dead, {} shim ops removed, {} shim methods at 0 B); folds {} (f32 {}, int {}, phi {}, branch {}), fma fused {} skipped {}; dce {} dead insts, {} dead blocks; mosaic [{}] -> dropped [{}]",
                s.fns_before, s.fns_after, s.dead_fns_removed, s.shim_ops_removed.len(),
                s.shim_methods_dead.len(), s.const_folds, s.f32_folds, s.int_folds, s.phi_folds,
                s.branch_folds, s.fma_contracted, s.fma_skipped, s.dead_insts, s.dead_blocks,
                s.mosaic.kinds.join(","), s.mosaic.dropped_paths.join(",")
            );
        }
        if let Some(a) = &self.ast_ctx {
            println!(
                "    [3] ast-ctx mirror: fns {} -> {} ({} dead), folds {}, propagated {}, fma fused {} skipped {}",
                a.fns_before, a.fns_after, a.dead_fns_removed, a.folds, a.propagated,
                a.fma_contracted, a.fma_skipped
            );
        }
        if let Some(e) = &self.equiv {
            for row in &e.rows {
                println!("    [equiv] {}: {}", row.pair, row.verdict.render());
            }
            for r in &e.repairs {
                println!("    [auto-repair] {}: {}", r.function, r.reason);
            }
            println!(
                "    [equiv] summary: compared={} PROVED={} BOUNDED-EQUIVALENT={} REFUTED={} INCONCLUSIVE={} auto-repaired={}",
                e.compared, e.proved, e.bounded, e.refuted, e.inconclusive, e.repairs.len()
            );
        }
        if !self.narrowed.is_empty() {
            println!("    [1] bit-width synthesis:");
            for (f, d, w) in &self.narrowed {
                println!("        {} : u{} -> u{}", f, d, w);
            }
        }
        for (e, before, after) in &self.row_bytes_saved {
            println!("    [1] SoA row {}: {}B -> {}B (zero-hole, hot/cold split)", e, before, after);
        }
        for (e, bytes, fields) in &self.hot_segments {
            println!("    [1] {} register window: {}B [{}]", e, bytes, fields.join(", "));
        }
        for (site, what) in &self.physics {
            println!("    [3] {} -> {}", site, what);
        }
        if self.sel_moves > 0 {
            println!("    [6] superopt: {} conditional assignments -> branchless SEL (no JZ/JMP)", self.sel_moves);
        }
        for (name, proven, cap, dynamic) in &self.arena {
            let tail = if *dynamic { " + dynamic respawns (runtime-guarded)" } else { "" };
            println!("    [7] arena: {} spawn budget {}/{} proven{} — 0 runtime denials possible", name, proven, cap, tail);
        }
        if self.arena_bytes > 0 {
            println!("    [7] arena: entity region {}B of 2MB flat — allocation-free by construction", self.arena_bytes);
        }
        if let Some((systems, raw, war)) = &self.schedule {
            println!("    [8] schedule: {} systems, {} RAW dataflow edges + {} WAR orderings — single-worker topological order, 0 locks/0 barriers", systems, raw, war);
        }
        if let Some((members, groups)) = &self.parallel {
            println!("    [10] parallel: {} update systems in {} proven-disjoint group(s) — concurrent workers, 0 scheduler cost (R/W contracts proven at build time)", members, groups);
        }
        for (kind, detail) in &self.synth {
            println!("    [11] synth {}: {}", kind, detail);
        }
        if let Some((raw, packed)) = &self.text_pack {
            let pct = 100.0 - (*packed as f64 / *raw as f64 * 100.0);
            println!("    [9] dictionary: texts {}B -> {}B entropy-coded ({:.1}% smaller, per-game canonical Huffman)", raw, packed, pct);
        }
        for (name, states, bytes, note) in &self.fsms {
            println!("    [5] fsm {}: {} states, {}B bit-plane table — {}", name, states, bytes, note);
        }
        for (atom, model, res) in &self.audio {
            println!("    [4] sfx #{}: fitted {} (residual {:.1}%)", atom, model, res * 100.0);
        }
        for (name, what) in &self.shaders {
            println!("    [2] shader {}: {}", name, what);
        }
        if let Some(tp) = &self.tier_purity {
            if tp.tier1_count > 0 {
                println!("    [0] tier purity: {}/{} fns Tier 0 (full optimization); {} demoted to Tier 1: [{}]",
                    tp.tier0_count, tp.tiers.len(), tp.tier1_count, tp.demoted.join(", "));
            } else if !tp.tiers.is_empty() {
                // Silent in v23 — every fn is Tier 0 by construction. The line
                // surfaces only when Tier-1 types exist (roadmap Step 1).
            }
        }
    }
}
