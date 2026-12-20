//! Phase 5 — the hybrid pipeline, v2.17: the WHOLE-PROGRAM cascade.
//!
//!   Pass 1 · the RULE plane, on SHARED e-graphs — all blocks of one width
//!            saturate in ONE term algebra (inter-block e-class stitching:
//!            an equivalence class discovered under any block's facts is
//!            visible to every other block's extraction, across modules —
//!            the bridge additionally flattens straight-line block chains
//!            into trace regions / hyper-blocks before they arrive here):
//!     1. basic pass (const-fold + identities, bottom-up fixpoint)
//!     2. generic axiom e-graph — saturation + extraction
//!     2b. linear-form synthesis (v2.8) — {add,sub,mul-const} chains
//!     2c. division/remainder strength reduction (v2.11)
//!   Pass 2 · the SEARCH plane — enumeration (Phase 4), CEGIS (2b),
//!            stochastic (Phase 2) on the remaining bottleneck roots;
//!            every search discovery is a candidate for Phase 3 induction.
//!   Pass 3 · REIFICATION — the rules Phase 3 induced from the search
//!            discoveries are compiled back into the saturation as dynamic
//!            axioms (the `learned` ruleset) and the shared e-graphs are
//!            RE-SATURATED: every root is re-extracted under the expanded
//!            ruleset, exploring rule combinations that were unreachable
//!            in Pass 1 (the machine optimizes with its own output).
//!   Final   · best-of-tiers with TRUST-ORDERED ties → chain proof
//!            (BFS through axioms+learned, incl. the fresh rules) or
//!            witness certificate → Pareto gate → divergence record.
//!
//! The cascade contract (what "domino effect" means here, counted): a rule
//! induced from a search discovery on block A may fire in Pass 3 on block
//! B — a different function, a different module — with a full chain proof
//! citing `learned:<id>`. `cascade_fired` counts exactly that.
//!
//! Determinism: the saturation has fixed iteration caps; the search tiers
//! have fixed candidate/iteration counts; the PRNG is content-seeded; the
//! pass structure is a pure function of the job. The wall-clock budget is
//! a safety valve that in practice never fires for catalog-sized blocks.
//!
//! Safety valve: every failure mode (saturation yield, budget exceeded, no
//! honest win, unprovable rewrite) degrades to a clean no-op — the
//! cascade incumbent stays in place. The engine never emits a rewrite it
//! cannot at least witness, and the TS prover re-validates everything.

use std::rc::Rc;
use crate::axioms::rewrites_at;
use crate::affine::affine_optimize;
use crate::bits::bits_optimize;
use crate::divrem::divrem_optimize;
use crate::cegis::cegis_optimize;
use crate::divergence::DivergenceLog;
use crate::eggcore::EGraph as CoreGraph;
use crate::enumerate::enumerate_optimal;
use crate::induce::{induce_rule, merge_library};
use crate::job::*;
use crate::latency::{cost10, pareto_improves, tree_nodes};
use crate::oracle::{equiv, witness, Verdict, TUPLE_COUNT};
use crate::proof::derive_chain;
use crate::stochastic::{stochastic_optimize, stochastic_optimize_alien, StochasticOutcome};
use crate::job::Node;
use crate::vdpterm::to_vdp;
use std::collections::HashMap;
use std::sync::OnceLock;
use crate::wasmtime::{Duration, Instant};

/// v2.27 — ALIEN MODE (Phase 3): the process-level switch the CLI sets
/// (`--mode alien`). Alien mode runs the unconstrained walk (seed-from-
/// zero, cross-domain intrinsics, the deep ridge window) AND the
/// clean-slate synthesis tier on every detached spec.
static ALIEN_MODE: OnceLock<bool> = OnceLock::new();
/// v2.27 — clean-slate synthesis without the full alien package
/// (`--clean-synth`).
static CLEAN_SYNTH: OnceLock<bool> = OnceLock::new();

pub fn set_alien_mode(on: bool) {
    let _ = ALIEN_MODE.set(on);
}
pub fn set_clean_synth(on: bool) {
    let _ = CLEAN_SYNTH.set(on);
}
pub fn alien_mode() -> bool {
    *ALIEN_MODE.get().unwrap_or(&false)
}
pub fn clean_synth_on() -> bool {
    *CLEAN_SYNTH.get().unwrap_or(&false) || alien_mode()
}

/// v2.40 — SPEC MODE: the spec front door (specfront.rs) lowers a
/// SemanticSpec JSON into a job whose root is a SEED (the spec's intent:
/// examples lifted into an example-ladder). In spec mode the engine's
/// own equivalence judge (random oracle tuples) is NOT enough: a
/// cheaper tree can agree with the seed on every random tuple yet
/// disagree on the spec's exact examples — the adversarial tuples
/// random sampling misses by construction. So the caller registers the
/// examples here, and the ladder's winner must verify against EVERY
/// registered example or the seed ships instead (the seed passes its
/// own examples by construction). This is the essay's "omniopt-vdp
/// proves equivalence to the spec" boundary, inside the trusted core.
use std::cell::RefCell;
use std::sync::atomic::{AtomicBool, Ordering};
static SPEC_MODE: AtomicBool = AtomicBool::new(false);
thread_local! {
    /// (input vector, expected output) pairs; ARG_SLOTS-slot layout
    static SPEC_EXAMPLES: RefCell<Vec<([u64; crate::oracle::ARG_SLOTS], u64)>> =
        RefCell::new(Vec::new());
}
pub fn set_spec_mode(on: bool) {
    SPEC_MODE.store(on, Ordering::Relaxed);
    if !on {
        SPEC_EXAMPLES.with(|e| e.borrow_mut().clear());
    }
}
pub fn spec_mode() -> bool {
    SPEC_MODE.load(Ordering::Relaxed)
}
/// register the spec's examples (input vector in ARG_SLOTS layout,
/// expected output) — called by specfront::lower_to_job
pub fn set_spec_examples(examples: Vec<([u64; crate::oracle::ARG_SLOTS], u64)>) {
    SPEC_EXAMPLES.with(|e| *e.borrow_mut() = examples);
}
/// the judge: does `tree` reproduce every registered example?
fn spec_examples_hold(tree: &Node, w: u32) -> bool {
    SPEC_EXAMPLES.with(|ex| {
        for (env, want) in ex.borrow().iter() {
            match crate::oracle::eval(tree, env, w) {
                Some(v) if v == *want => {}
                _ => return false,
            }
        }
        true
    })
}

/// iteration caps reported in the stats — the values EGGCORE saturates
/// under (parity with the text layer; the engine no longer burns the
/// remaining no-op rounds, so these are ceilings, not fixed costs)
const AXIOM_ITERS: u32 = 12;
const SHIFT_ITERS: u32 = 15;
const LEARNED_ITERS: u32 = 10;

/// tiny-block gate for the enumeration tier (Phase 4)
const ENUM_MAX_NODES: u32 = 12;
const ENUM_MAX_ARGS: u32 = 4;
/// stochastic tier gate: hot blocks always; cold blocks need some body
const STO_COLD_MIN_NODES: u32 = 4;

/// Tier 1 result for one root: the cheapest e-class form that passes the
/// Pareto gate (or None).
///
/// EGGCORE extraction (v2.19): the core enumerates the root's e-class
/// under the unified per-node cost10 table — k-best trees plus one greedy
/// completion per class member — and THIS side applies the real
/// acceptance predicate (DAG-aware cost10 strictly better, latency never
/// worse) and picks the minimum. The text layer extracted one best +
/// eight variants under a foreign cost function and re-ranked nine
/// candidates; the core now hands us the class, and the gate's own
/// arithmetic decides. First-seen wins cost ties (deterministic order).
fn axiom_best_for_root(eg: &CoreGraph, orig: &Node, w: u32) -> Option<Node> {
    let _ = w;
    let t_ex = if std::env::var("SOUL_DEBUG").is_ok() { Some(std::time::Instant::now()) } else { None };
    let candidates = eg.extract_candidates(orig);
    if let Some(t) = t_ex {
        eprintln!("[soul-timing] extract {:?} cands={}", t.elapsed(), candidates.len());
    }
    let orig_cost = cost10(orig);
    let mut best: Option<Node> = None;
    let mut best_cost = orig_cost;
    for c in candidates {
        let c10 = cost10(&c);
        if c10 < best_cost && pareto_improves(&c, orig) {
            best_cost = c10;
            best = Some(c);
        }
    }
    best
}

/* ------------------------------------------------------------------ */
/* the shared term algebra — inter-block e-class stitching              */
/* ------------------------------------------------------------------ */

/// ONE e-graph per width, carrying EVERY healthy block's facts. This is
/// the inter-block stitch: blocks (and stitched trace regions) that share
/// a width share e-classes — an equivalence opened under one block's
/// saturation is visible to every other block's extraction, including
/// blocks from other modules in the same job. Widths are kept separate
/// because the term language is width-parameterized (masks, shift
/// legality).
///
/// POISON ISOLATION (the v2.5 lesson, preserved): saturation is driven in
/// per-block SLICES — each block's facts are added and saturated under
/// that block's own deadline. A pathological block (the junk2 class: a
/// single saturation round needs far more than any budget) yields ITS
/// slice only; its facts are then EXCLUDED and the shared graph is
/// rebuilt without them. The pathological block degrades to exactly the
/// old per-block yield (search tiers still run; the axiom tier goes dark
/// for it alone) — one bad block can never darken the rule plane of its
/// width. With EGGCORE the rebuild is a native re-assert into a fresh
/// arena (no program text, no parse) — the isolation loop costs facts,
/// not parsing.
pub struct SharedGraph {
    pub eg: CoreGraph,
    /// block indices (into the job's block list) whose facts were
    /// excluded after their saturation slice yielded
    pub dark: std::collections::HashSet<usize>,
    /// per-dark-block note (the yield reason, surfaced on that block)
    pub dark_notes: HashMap<usize, String>,
    /// the whole program was rejected (rules/facts level — every block
    /// of the width goes dark, as in the old engine)
    pub note: Option<String>,
}

pub fn build_shared_graphs(
    blocks: &[BlockInput],
    learned: &[LearnedRule],
    budget_ms: u32,
) -> HashMap<u32, SharedGraph> {
    let mut by_width: HashMap<u32, Vec<usize>> = HashMap::new();
    for (i, b) in blocks.iter().enumerate() {
        by_width.entry(b.width).or_default().push(i);
    }
    let mut out: HashMap<u32, SharedGraph> = HashMap::new();
    for (w, idxs) in by_width {
        let mut excluded: Vec<usize> = Vec::new();
        let mut dark_notes: HashMap<usize, String> = HashMap::new();
        let mut rejection: Option<String> = None;
        let mut eg = CoreGraph::new(w);
        loop {
            let live: Vec<usize> = idxs.iter().copied().filter(|i| !excluded.contains(i)).collect();
            let mut roots: Vec<RootInput> = Vec::new();
            for &i in &live {
                roots.extend(blocks[i].roots.iter().cloned());
            }
            eg = CoreGraph::new(w);
            // compile the rule inventory for this width (native `Pat`
            // structures — the generated strength-reduction rules derive
            // from the LIVE roots, exactly as the text layer's per-j /
            // per-c generation did), then assert every live block's facts
            if let Err(e) = eg.compile_rules(&roots, learned) {
                rejection = Some(format!("schema/rules rejected by eggcore: {}", e));
                break;
            }
            let mut facts_err: Option<String> = None;
            for r in &roots {
                if let Err(e) = eg.insert_tree(&r.tree) {
                    facts_err = Some(format!("facts rejected by eggcore: {}", e));
                    break;
                }
            }
            if let Some(e) = facts_err {
                rejection = Some(e);
                break;
            }
            if std::env::var("SOUL_DEBUG").is_ok() {
                eprintln!(
                    "==== SOUL shared graph w{} ({} block(s), {} root(s), {} rules) ====",
                    w,
                    live.len(),
                    roots.len(),
                    eg.rule_count()
                );
            }
            // per-block saturation slices: every live block's facts are in
            // the arena from the start; the slices give each block's yield
            // attribution its own deadline
            let mut yielded_block: Option<(usize, String)> = None;
            for &bi in live.iter() {
                let deadline = Instant::now() + Duration::from_millis(budget_ms.max(1) as u64);
                let (y, note) = eg.saturate(deadline);
                if y {
                    yielded_block = Some((bi, note.unwrap_or_else(|| "saturation yielded".into())));
                    break;
                }
            }
            if std::env::var("SOUL_DEBUG").is_ok() {
                eprintln!(
                    "==== SOUL shared graph w{} saturated: {} rows, {} classes ====",
                    w,
                    eg.rows(),
                    eg.class_count()
                );
            }
            match yielded_block {
                Some((bi, note)) => {
                    // isolate the pathological block and rebuild — its
                    // search tiers still run; only its axiom plane goes
                    // dark (the old per-block yield, exactly)
                    excluded.push(bi);
                    dark_notes.insert(bi, note);
                    continue;
                }
                None => break,
            }
        }
        out.insert(
            w,
            SharedGraph {
                eg,
                dark: excluded.into_iter().collect(),
                dark_notes,
                note: rejection,
            },
        );
    }
    out
}

/* per-root work state (the cascade's accumulator)                      */
/* ------------------------------------------------------------------ */

/// everything the cascade learned about ONE root, tier by tier. The
/// finalizer picks the best candidate under the trust order.
struct RootWork {
    id: String,
    orig: Node,
    before_lat: u32,
    before_vdp: String,
    orig_c10: u32,
    /// rule-plane candidates (pass 1)
    ax: Option<Node>,
    ax_from_pass3: bool,
    affine: Option<Node>,
    divrem: Option<Node>,
    /// v2.25 — the known-bits plane's verified winner (dead masks,
    /// provable bounds) — arbitrates in best() like every other tier
    bits: Option<Node>,
    /// search-plane candidates (pass 2)
    enum_: Option<Node>,
    cegis: Option<Node>,
    sto: Option<Node>,
    /// v2.27 — the clean-slate synthesis tier's candidate (pass 2e)
    clean: Option<Node>,
}

impl RootWork {
    /// the ladder: strict cost10 decides; on TIES the trust order is
    /// axiom (chain-provable, incl. the pass-3 re-saturation) first, then
    /// the constructed-and-verified affine form, then divrem, then the
    /// systematic oracle-witnessed tiers (enumeration, CEGIS), then the
    /// random walk (stochastic)
    fn best(&self) -> Option<(&Node, &'static str)> {
        let mut best: Option<(&Node, &'static str)> = None;
        for (cand, tier) in [
            (self.ax.as_ref(), "axiom"),
            (self.affine.as_ref(), "affine"),
            (self.divrem.as_ref(), "divrem"),
            (self.bits.as_ref(), "bits"),
            (self.enum_.as_ref(), "enumerate"),
            (self.cegis.as_ref(), "cegis"),
            (self.sto.as_ref(), "stochastic"),
            (self.clean.as_ref(), "clean-synth"),
        ] {
            if let Some(c) = cand {
                let c10 = cost10(c);
                if best.as_ref().map(|(bn, _)| c10 < cost10(bn)).unwrap_or(true) {
                    best = Some((c, tier));
                }
            }
        }
        best
    }
}

/// tier priority for the per-block winner summary — FIXED order, not
/// HashMap iteration (the determinism contract: same job → bit-identical
/// output, and the summary tie-break must not depend on hash layout)
const TIER_ORDER: [&str; 6] = ["axiom", "affine", "divrem", "enumerate", "cegis", "stochastic"];

/* ------------------------------------------------------------------ */
/* the cascade                                                          */
/* ------------------------------------------------------------------ */

pub fn run_job(job: &Job) -> SoulOutput {
    let t0 = Instant::now();
    let dbg = std::env::var("SOUL_DEBUG").is_ok();

    // ---------------- Pass 1 · shared e-graphs (the rule plane) --------
    // Every block of one width saturates in ONE term algebra: the
    // inter-block e-class stitch. Trace regions arrive as single blocks
    // (the bridge flattened them); their facts join the same algebra.
    let mut graphs = build_shared_graphs(&job.blocks, &job.rules, job.budget_ms);
    let mut yield_notes: Vec<String> = Vec::new();
    for g in graphs.values() {
        if let Some(n) = &g.note {
            yield_notes.push(n.clone());
        }
    }

    // per-block, per-root work
    let mut works: Vec<Vec<RootWork>> = Vec::with_capacity(job.blocks.len());
    let mut notes_per_block: Vec<Vec<String>> = Vec::with_capacity(job.blocks.len());

    // v2.35 — THE GPU PLANE: created once per job, owned by the run.
    // Every CEGIS batch of every block flows through it (the WGSL
    // oracle mirror; native vulkan / browser WebGPU). The plane falls
    // back to CPU honestly (no adapter / default build / clamps /
    // parity mismatch) — decisions and census never change, only the
    // verifier plane is reported. SOUL_GPU=0 pins the CPU plane (the
    // parity harness and the e2e gate use this to isolate the plane).
    let gpu_on = std::env::var("SOUL_GPU").map(|v| v != "0").unwrap_or(true);
    let mut plane = crate::gpuoracle::Plane::new(gpu_on);
    let mut gpu_batches_total = 0u32;
    let mut gpu_cells_total = 0u64;
    let mut gpu_parity_fails_total = 0u32;
    let mut gpu_fallbacks_total = 0u32;

    // stats accumulators
    let mut oracle_checks = 0u32;
    let mut rule_hit_ids: Vec<String> = Vec::new();
    let mut block_cegis_cx_total = 0u32;
    let mut cegis_cov_total: [u32; 9] = [0; 9];
    let mut cegis_ec_total = 0u32;
    let mut cegis_oe_built_total = 0u32;
    let mut cegis_oe_kept_total = 0u32;
    let mut affine_tried_total = 0u32;
    let mut affine_flattened_total = 0u32;
    let mut divrem_tried_total = 0u32;
    let mut divrem_rewritten_total = 0u32;
    // v2.25 — the known-bits plane census (tried / fired / verified)
    // plus the two-engine split: roots handed to the deep engine
    let mut deep_triggered_total = 0u32;
    let mut bits_tried_total = 0u32;
    let mut bits_rewritten_total = 0u32;
    let mut bits_fired_total = 0u32;
    let mut plateau_moves_total = 0u32;
    // v2.26 — uphill tunneling census
    let mut uphill_moves_total = 0u32;
    // v2.24 — search-pruning counters (rejected-eclass skips + corner-signature kills)
    let mut dedup_skips_total = 0u32;
    let mut prefilter_kills_total = 0u32;
    // v2.24 — rules reified by the stochastic walk, collected at its call
    // site and merged into the library at pass 3 (declared ABOVE the tier
    // loop for that reason — the tier loop fills it, the merge consumes it)
    let mut induced_all: Vec<LearnedRule> = Vec::new();
    // v2.27 — the clean-slate synthesis tier's census
    let mut clean_tried_total = 0u32;
    let mut clean_won_total = 0u32;
    let mut clean_winner_counts: HashMap<&'static str, u32> = HashMap::new();
    // v2.27 — the alien walk's census (ridge moves, zero seeds, intrinsics)
    let mut alien_ridge_total = 0u32;
    let mut alien_zero_total = 0u32;
    let mut alien_intrinsic_total = 0u32;
    let mut stitched_regions = 0u32;

    for (bi, b) in job.blocks.iter().enumerate() {
        if b.region {
            stitched_regions += 1;
        }
        let mut notes: Vec<String> = Vec::new();
        let mut works_b: Vec<RootWork> = Vec::with_capacity(b.roots.len());

        // the shared graph's diagnostics: a width-level rejection hits
        // every block of that width; a dark (isolated) block carries its
        // own yield note — the old per-block notes, preserved exactly
        if let Some(g) = graphs.get(&b.width) {
            if let Some(n) = &g.note {
                notes.push(n.clone());
            }
            if let Some(n) = g.dark_notes.get(&bi) {
                notes.push(format!("{} (block isolated from the shared graph — axiom tier dark, search tiers live)", n));
            }
        }

        for r in &b.roots {
            let orig = r.tree.clone();
            let before_lat = crate::latency::tree_latency(&orig);
            let before_vdp = to_vdp(&orig, b.width);
            let orig_c10 = cost10(&orig);

            let mut work = RootWork {
                id: r.id.clone(),
                orig,
                before_lat,
                before_vdp,
                orig_c10,
                ax: None,
                ax_from_pass3: false,
                affine: None,
                divrem: None,
                bits: None,
                enum_: None,
                cegis: None,
                sto: None,
                clean: None,
            };

            // ---- Pass 1 · axiom extraction from the SHARED e-graph ----
            // (fresh get_mut per root; dark blocks — isolated pathological
            // saturators — and rejected programs keep the old no-op)
            let ax_extract = match graphs.get(&b.width) {
                Some(g) if g.note.is_none() && !g.dark.contains(&bi) => {
                    axiom_best_for_root(&g.eg, &work.orig, b.width)
                }
                _ => None,
            };
            // ---- Pass 1b · structural normalize pass (greedy descent,
            // learned rules + every axiom applied on the TREE) ----
            let norm = normalize(&work.orig, b.width, &job.rules);
            let norm_best = if pareto_improves(&norm, &work.orig) { Some(norm) } else { None };
            work.ax = if norm_best
                .as_ref()
                .map(|n| cost10(n) < ax_extract.as_ref().map(cost10).unwrap_or(u32::MAX))
                .unwrap_or(false)
            {
                norm_best
            } else {
                ax_extract
            };

            // ---- Pass 1c · linear-form synthesis (v2.8) ----
            {
                let t_aff = Instant::now();
                let out = affine_optimize(&work.orig, b.width);
                if dbg {
                    eprintln!(
                        "[soul-timing] {}:{} affine {:?} {}",
                        b.function,
                        b.label,
                        t_aff.elapsed(),
                        out.note
                    );
                }
                oracle_checks += out.oracle_checks;
                if out.tried {
                    affine_tried_total += 1;
                    notes.push(format!("{}: {}", r.id, out.note));
                }
                if out.flattened {
                    affine_flattened_total += 1;
                }
                work.affine = out.best;
            }

            // ---- Pass 1d · division/remainder strength reduction (v2.11) ----
            {
                let out = divrem_optimize(&work.orig, b.width);
                if dbg {
                    eprintln!("[soul-timing] {}:{} divrem {}", b.function, b.label, out.note);
                }
                oracle_checks += out.oracle_checks;
                if out.tried {
                    divrem_tried_total += 1;
                    notes.push(format!("{}: {}", r.id, out.note));
                }
                if out.rewritten {
                    divrem_rewritten_total += 1;
                }
                work.divrem = out.best;
            }

            // ---- Pass 1e · known-bits narrowing (v2.25) ----
            // the fast-plane engine of the two-engine design: one O(N)
            // forward mask analysis (known-ones / known-zeros per node) +
            // dead-mask / provable-bound rewrites, oracle-gated like every
            // tier. Runs on EVERY root — linear cost, no e-graph — while
            // the deep engine (enumerate/CEGIS/stochastic) keeps its
            // hot/size trigger below.
            {
                let t_bits = Instant::now();
                let out = bits_optimize(&work.orig, b.width);
                if dbg {
                    eprintln!("[soul-timing] {}:{} bits {:?} {}", b.function, b.label, t_bits.elapsed(), out.note);
                }
                oracle_checks += out.oracle_checks;
                if out.fired > 0 {
                    bits_tried_total += 1;
                }
                bits_fired_total += out.fired;
                if out.rewritten {
                    bits_rewritten_total += 1;
                    notes.push(format!("{}: {}", r.id, out.note));
                }
                work.bits = out.best;
            }

            // ---- Pass 2 · the search plane on the remaining gap ----
            // tiny blocks: enumeration
            let arg_count = {
                let mut args: Vec<u32> = Vec::new();
                fn walk(n: &Node, args: &mut Vec<u32>) {
                    if let Node::Arg { idx } = n {
                        if !args.contains(idx) {
                            args.push(*idx);
                        }
                    }
                    for k in n.kids() {
                        walk(k, args);
                    }
                }
                walk(&work.orig, &mut args);
                args.len() as u32
            };
            if tree_nodes(&work.orig) <= ENUM_MAX_NODES && arg_count <= ENUM_MAX_ARGS {
                let out = enumerate_optimal(&work.orig, b.width, &b.roots);
                oracle_checks += out.oracle_checks;
                work.enum_ = out.best;
            }

            // hot / bodied blocks: the stochastic walk
            // v2.25 — the TWO-ENGINE census: the deep engine's trigger line.
            // The fast planes (axiom/normalize/affine/divrem/bits — all
            // linear or bounded) have already run; a root that is hot or
            // still large after them is exactly the paste's "AeGraph left
            // complex arithmetic/bitwise chains unsimplified" case, and it
            // is what buys the expensive search. Counted, named, and
            // reported — the split is a measured decision, not a guess.
            if b.hot || tree_nodes(&work.orig) >= STO_COLD_MIN_NODES {
                deep_triggered_total += 1;
                let t_sto = Instant::now();
                // v2.27 — ALIEN MODE swaps the walk, not the ladder slot:
                // the unconstrained walk's champion lands in work.sto like
                // the classic one, so the gate/prove pipeline is untouched
                let (out_alien, out, alien_reified) = if alien_mode() {
                    let a = stochastic_optimize_alien(&work.orig, b.width, &job.rules);
                    alien_ridge_total += a.ridge_moves;
                    alien_zero_total += a.zero_seeded;
                    alien_intrinsic_total += a.intrinsic_fired;
                    let r = a.reified.clone();
                    (
                        Some(a),
                        StochasticOutcome {
                            best: None,
                            iterations: 0,
                            oracle_checks: 0,
                            hit_ids: Vec::new(),
                            plateau_moves: 0,
                            uphill_moves: 0,
                            reified: Vec::new(),
                            dedup_skips: 0,
                            prefilter_kills: 0,
                        },
                        r,
                    )
                } else {
                    (None, stochastic_optimize(&work.orig, b.width, &job.rules), Vec::new())
                };
                let out = out;
                if dbg {
                    eprintln!("[soul-timing] {}:{} sto {:?} checks={} alien={}", b.function, b.label, t_sto.elapsed(), out.oracle_checks, out_alien.is_some());
                }
                if let Some(a) = &out_alien {
                    oracle_checks += a.oracle_checks;
                    if a.best.is_some() {
                        work.sto = a.best.clone();
                    }
                }
                // the alien walk's reified rules join the same induction plane
                induced_all.extend(alien_reified);
                oracle_checks += out.oracle_checks;
                plateau_moves_total += out.plateau_moves;
                uphill_moves_total += out.uphill_moves;
                dedup_skips_total += out.dedup_skips;
                prefilter_kills_total += out.prefilter_kills;
                rule_hit_ids.extend(out.hit_ids);
                // v2.24 — the walk's own strict-Pareto discoveries, already
                // distilled into validated rules; feed them into the same
                // reification pass the other tiers use (dedup-by-id in the
                // merge keeps the library stable)
                induced_all.extend(out.reified);
                // v2.27 — in alien mode the walk slot is already filled by
                // the unconstrained champion; the classic dummy stays None
                if out_alien.is_none() {
                    work.sto = out.best;
                }
            }

            // CEGIS — counterexample-guided inductive synthesis
            if b.hot || tree_nodes(&work.orig) >= STO_COLD_MIN_NODES {
                let t_ceg = Instant::now();
                let out = cegis_optimize(&work.orig, b.width, &b.roots, Some(&mut plane));
                if dbg {
                    eprintln!("[soul-timing] {}:{} cegis {:?} proposals={} checks={} cov={:?} e_ok={} oe={}/{}", b.function, b.label, t_ceg.elapsed(), out.proposals, out.oracle_checks, out.coverage, out.e_consistent, out.oe_kept, out.oe_built);
                }
                oracle_checks += out.oracle_checks;
                block_cegis_cx_total += out.counterexamples;
                for i in 0..9 {
                    cegis_cov_total[i] += out.coverage[i];
                }
                cegis_ec_total += out.e_consistent;
                cegis_oe_built_total += out.oe_built;
                cegis_oe_kept_total += out.oe_kept;
                work.cegis = out.best;
            }

            // ---- Pass 2e · CLEAN-SLATE SYNTHESIS (v2.27) ----
            // The Universal Clean-Slate tier: detach the Semantic Spec
            // (spec_extract), race the four generators against it, and
            // gate the winner through the zero-SMT proof pair (the oracle
            // differential here; the omniopt-vdp certificate plane is the
            // rust/crates/omniopt-vdp crate the workspace builds beside
            // this engine). Runs on --clean-synth / --mode alien.
            if clean_synth_on() {
                match crate::spec_extract::extract_spec(&b.function, &b.label, b.width, std::slice::from_ref(&work.orig)) {
                    Some(spec) => {
                        clean_tried_total += 1;
                        let t_clean = Instant::now();
                        let cs = crate::clean_synth::clean_synth(&work.orig, &spec, b.width, &job.rules);
                        if dbg {
                            eprintln!(
                                "[soul-timing] {}:{} clean-synth {:?} winner={} {}",
                                b.function, b.label, t_clean.elapsed(), cs.winner, cs.note
                            );
                        }
                        oracle_checks += cs.oracle_checks;
                        // the alien walk's own reified rules join the same
                        // induction plane (the auto-reify → pass-3 loop)
                        induced_all.extend(cs.reified.clone());
                        if let Some(t) = cs.best.clone() {
                            // the mandatory differential — the generator's
                            // internal check re-run at the ladder's authority
                            oracle_checks += TUPLE_COUNT as u32;
                            if equiv(&work.orig, &t, b.width, TUPLE_COUNT) == Verdict::Proved(TUPLE_COUNT) {
                                let c = cost10(&t);
                                if c < cost10(&work.orig) {
                                    // the ladder slot: clean_synth arbitrates
                                    // like every other tier in best()
                                    if work.clean.is_none()
                                        || cost10(work.clean.as_ref().unwrap()) > c
                                    {
                                        // v2.32 — winner_name: the
                                        // outcome's own helper is the
                                        // one authority for the census
                                        // note (never a re-typed copy)
                                        clean_winner_counts.entry(crate::clean_synth::winner_name(&cs)).or_insert(0);
                                        *clean_winner_counts.get_mut(crate::clean_synth::winner_name(&cs)).unwrap() += 1;
                                        clean_won_total += 1;
                                        work.clean = Some(t);
                                        notes.push(format!("{}: clean-synth {} — {}", r.id, crate::clean_synth::winner_name(&cs), cs.note));
                                    }
                                }
                            } else {
                                notes.push(format!("{}: clean-synth candidate FAILED the final differential — discarded", r.id));
                            }
                        }
                    }
                    None => {
                        notes.push(format!("{}: spec refused (impure or poisoned region) — clean-synth skipped", r.id));
                    }
                }
            }

            works_b.push(work);
        }
        works.push(works_b);
        notes_per_block.push(notes);
    }
    // v2.22 — per-block retention: the pass-1 shared e-graphs are dead the
    // moment the per-root loop ends (every consumer below reads works /
    // works3 / the induced rules). Pass 3 RE-BUILDS and RE-SATURATES the
    // same widths — without this drop the two generations of graphs (the
    // job's whole retained term algebra, twice) coexisted at the pass-3
    // peak; the junk-fuzz shape put that in the tens of MB.
    drop(graphs);

    // ---------------- Phase 3 · induction from the search discoveries --
    // (collected AFTER the tiers ran; a rule induced here is a candidate
    // for the pass-3 reification below and is merged into the output
    // library either way)
    // NOTE: declared above the tier loop (v2.24) — the stochastic call
    // site extends it with walk-reified rules as they are found.
    for (bi, b) in job.blocks.iter().enumerate() {
        for work in &works[bi] {
            if let Some((tree, tier)) = work.best() {
                if tier != "axiom" {
                    let origin = format!("{}:{}", b.function, b.label);
                    if let Some(rule) = induce_rule(&work.orig, tree, b.width, &origin) {
                        induced_all.push(rule);
                    }
                }
            }
        }
    }

    // ---------------- Pass 3 · REIFICATION -----------------------------
    // The freshly induced rules are compiled back into the saturation as
    // dynamic axioms (eggcore compiles them into the `learned` ruleset),
    // the shared e-graphs are RE-BUILT and RE-SATURATED, and every root
    // is re-extracted under the expanded ruleset. Combinations of base
    // rules × fresh rules that were unreachable in pass 1 become
    // extractable — the machine optimizes with its own output.
    let fresh_ids: std::collections::HashSet<String> =
        induced_all.iter().map(|r| r.id.clone()).collect();
    // v2.32 — the re-validation gate: every freshly induced rule is
    // RE-PROVED at its own width before it may enter the saturation
    // (rule_proved_on — the 64-tuple differential, the same authority
    // the tiers use). A rule that fails here was a lucky pass-2 witness
    // fit, not a theorem; it is dropped with a note instead of being
    // reified into the graph where it could poison every block that
    // mentions its shape.
    let mut revalidate_dropped = 0u32;
    let mut revalidate_notes: Vec<String> = Vec::new();
    let revalidated: Vec<crate::job::LearnedRule> = induced_all
        .iter()
        .filter(|r| {
            if crate::induce::rule_proved_on(r, r.width) {
                true
            } else {
                revalidate_dropped += 1;
                revalidate_notes.push(format!(
                    "induced rule {} dropped at re-validation (not re-provable at w{}) — pass-3 refused",
                    r.id, r.width
                ));
                false
            }
        })
        .cloned()
        .collect();
    // the re-validation notes go to the FIRST block's note list (they
    // are job-global facts, not per-block ones; an empty block list
    // cannot happen — the codec refuses empty jobs)
    if !revalidate_notes.is_empty() {
        if let Some(first) = notes_per_block.first_mut() {
            first.extend(revalidate_notes);
        }
    }
    let mut expanded_rules = job.rules.clone();
    for r in &revalidated {
        if !expanded_rules.iter().any(|x| x.id == r.id) {
            expanded_rules.push(r.clone());
        }
    }
    let reified_rules = (expanded_rules.len() as u32).saturating_sub(job.rules.len() as u32);
    let mut resaturated = 0u32;
    if reified_rules > 0 {
        let mut graphs3 = build_shared_graphs(&job.blocks, &expanded_rules, job.budget_ms);
        for (bi, b) in job.blocks.iter().enumerate() {
            for work in &mut works[bi] {
                let ax_extract = match graphs3.get(&b.width) {
                    Some(g) if g.note.is_none() && !g.dark.contains(&bi) => {
                        axiom_best_for_root(&g.eg, &work.orig, b.width)
                    }
                    _ => None,
                };
                let norm = normalize(&work.orig, b.width, &expanded_rules);
                let norm_best = if pareto_improves(&norm, &work.orig) { Some(norm) } else { None };
                let ax3 = if norm_best
                    .as_ref()
                    .map(|n| cost10(n) < ax_extract.as_ref().map(cost10).unwrap_or(u32::MAX))
                    .unwrap_or(false)
                {
                    norm_best
                } else {
                    ax_extract
                };
                // the re-saturation wins only when it strictly beats the
                // pass-1 rule form (or fills a pass-1 void)
                let improved = match (&ax3, &work.ax) {
                    (Some(a3), Some(a1)) => cost10(a3) < cost10(a1),
                    (Some(_), None) => true,
                    _ => false,
                };
                if improved {
                    work.ax = ax3;
                    work.ax_from_pass3 = true;
                    resaturated += 1;
                }
            }
        }
    }

    // ---------------- Finalize · ladder, proof, gate -------------------
    let mut blocks: Vec<BlockResult> = Vec::with_capacity(job.blocks.len());
    let mut rewrites = 0u32;
    let mut proof_steps = 0u32;
    let mut any_rewritten = false;
    let mut any_yield = false;
    let mut tier_wins = TierWins::default();
    let mut cascade_fired = 0u32;
    let mut div = DivergenceLog::new();

    for (bi, b) in job.blocks.iter().enumerate() {
        let mut roots_out: Vec<RootRewrite> = Vec::new();
        let mut rewrote = false;
        let mut orig_cost_sum = 0u32;
        let mut axiom_cost_sum = 0u32;
        let mut final_cost_sum = 0u32;
        let mut winner_counts: HashMap<&'static str, u32> = HashMap::new();

        for work in &works[bi] {
            orig_cost_sum += work.orig_c10;
            axiom_cost_sum += work.ax.as_ref().map(cost10).unwrap_or(work.orig_c10);

            let (after_tree, winner) = match work.best() {
                Some((t, tier)) => (t.clone(), tier),
                None => {
                    final_cost_sum += work.orig_c10;
                    // v2.40 spec mode: the seed IS the deliverable — it
                    // passes every spec example by construction, so it
                    // ships as a verified zero-step synthesis instead of
                    // being dropped (the caller still re-verifies)
                    if spec_mode() {
                        roots_out.push(RootRewrite {
                            id: work.id.clone(),
                            before: work.before_vdp.clone(),
                            before_latency: work.before_lat,
                            after: work.before_vdp.clone(),
                            after_latency: work.before_lat,
                            tree: work.orig.clone(),
                            proof_kind: "seed".into(),
                            proof: vec![],
                            witness: None,
                        });
                    }
                    notes_per_block[bi].push(format!(
                        "{}: kept as-is (rules {}, affine {}, divrem {}, enum {}, cegis {}, sto {} — no Pareto win)",
                        work.id,
                        work.ax.is_some() as u8,
                        work.affine.is_some() as u8,
                        work.divrem.is_some() as u8,
                        work.enum_.is_some() as u8,
                        work.cegis.is_some() as u8,
                        work.sto.is_some() as u8
                    ));
                    continue;
                }
            };
            let after_lat = crate::latency::tree_latency(&after_tree);
            let after_c10 = cost10(&after_tree);
            if after_lat >= work.before_lat && after_c10 >= work.orig_c10 {
                final_cost_sum += work.orig_c10;
                if spec_mode() {
                    roots_out.push(RootRewrite {
                        id: work.id.clone(),
                        before: work.before_vdp.clone(),
                        before_latency: work.before_lat,
                        after: work.before_vdp.clone(),
                        after_latency: work.before_lat,
                        tree: work.orig.clone(),
                        proof_kind: "seed".into(),
                        proof: vec![],
                        witness: None,
                    });
                }
                continue; // honesty gate: no honest win on the Pareto cost
            }
            // v2.40 spec gate: in spec mode the winner must reproduce
            // every registered example (the seed does by construction;
            // a cheaper tree that flips even one example is DISCARDED —
            // random-tuple equivalence is not spec equivalence)
            if spec_mode() && !spec_examples_hold(&after_tree, b.width) {
                notes_per_block[bi].push(format!(
                    "{}: cheaper tier form failed a spec example — discarded (the seed ships)",
                    work.id
                ));
                roots_out.push(RootRewrite {
                    id: work.id.clone(),
                    before: work.before_vdp.clone(),
                    before_latency: work.before_lat,
                    after: work.before_vdp.clone(),
                    after_latency: work.before_lat,
                    tree: work.orig.clone(),
                    proof_kind: "seed".into(),
                    proof: vec![],
                    witness: None,
                });
                final_cost_sum += work.orig_c10;
                continue;
            }
            // DISCOVERY ATTRIBUTION: when the pass-3 re-saturation's form
            // merely matches (cost-wise) what a search tier already found
            // in pass 2, the search tier keeps the discovery credit — the
            // chain-provable form is still what ships (the better proof).
            let mut winner = winner;
            if winner == "axiom" && work.ax_from_pass3 {
                for (cand, tier) in [
                    (work.enum_.as_ref(), "enumerate"),
                    (work.cegis.as_ref(), "cegis"),
                    (work.sto.as_ref(), "stochastic"),
                    (work.affine.as_ref(), "affine"),
                    (work.divrem.as_ref(), "divrem"),
                ] {
                    if let Some(c) = cand {
                        if cost10(c) == after_c10 {
                            winner = tier;
                            break;
                        }
                    }
                }
            }
            final_cost_sum += after_c10;
            *winner_counts.entry(winner).or_insert(0) += 1;

            // ---- the proof: chain first (now through the EXPANDED rule
            // set — the fresh rules are legal chain steps), witness
            // fallback. A chain that cites a fresh rule on a block other
            // than its origin is the domino, counted. ----
            let chain = derive_chain(&work.orig, &after_tree, b.width, &expanded_rules);
            let mut cascade_here = false;
            if let Some(ch) = &chain {
                for st in ch {
                    if let Some(rid) = st.axiom.strip_prefix("learned:") {
                        if fresh_ids.contains(rid) {
                            let origin_of = expanded_rules
                                .iter()
                                .find(|r| r.id == rid)
                                .map(|r| r.origin.clone())
                                .unwrap_or_default();
                            if origin_of != format!("{}:{}", b.function, b.label) {
                                cascade_here = true;
                            }
                        }
                    }
                }
            }
            if cascade_here {
                cascade_fired += 1;
            }

            match chain {
                Some(chain) => {
                    let mut proof = Vec::new();
                    for (i, st) in chain.iter().enumerate() {
                        proof.push(ProofStep {
                            step: i as u32 + 1,
                            axiom: st.axiom.clone(),
                            a: to_vdp(&st.from, b.width),
                            b: to_vdp(&st.to, b.width),
                        });
                    }
                    roots_out.push(RootRewrite {
                        id: work.id.clone(),
                        before: work.before_vdp.clone(),
                        before_latency: work.before_lat,
                        after: to_vdp(&after_tree, b.width),
                        after_latency: after_lat,
                        tree: after_tree.clone(),
                        proof_kind: "chain".into(),
                        proof,
                        witness: None,
                    });
                    rewrote = true;
                }
                None => {
                    // oracle must fully agree before we may witness
                    oracle_checks += TUPLE_COUNT as u32;
                    if equiv(&work.orig, &after_tree, b.width, TUPLE_COUNT) != Verdict::Proved(TUPLE_COUNT) {
                        notes_per_block[bi].push(format!(
                            "{}: cheaper form failed the final oracle check — discarded",
                            work.id
                        ));
                        final_cost_sum = final_cost_sum.saturating_sub(after_c10) + work.orig_c10;
                        *winner_counts.entry(winner).or_insert(0) -= 1;
                        continue;
                    }
                    let argc = {
                        let mut args: Vec<u32> = Vec::new();
                        fn walk(n: &Node, args: &mut Vec<u32>) {
                            if let Node::Arg { idx } = n {
                                if !args.contains(idx) {
                                    args.push(*idx);
                                }
                            }
                            for k in n.kids() {
                                walk(k, args);
                            }
                        }
                        walk(&work.orig, &mut args);
                        args.len() as u32
                    };
                    match witness(&work.orig, &after_tree, b.width, argc) {
                        Some(wit) => {
                            roots_out.push(RootRewrite {
                                id: work.id.clone(),
                                before: work.before_vdp.clone(),
                                before_latency: work.before_lat,
                                after: to_vdp(&after_tree, b.width),
                                after_latency: after_lat,
                                tree: after_tree.clone(),
                                proof_kind: "witness".into(),
                                proof: vec![],
                                witness: Some(wit),
                            });
                            rewrote = true;
                        }
                        None => {
                            notes_per_block[bi].push(format!("{}: witness certificate failed — discarded", work.id));
                            final_cost_sum = final_cost_sum.saturating_sub(after_c10) + work.orig_c10;
                            *winner_counts.entry(winner).or_insert(0) -= 1;
                        }
                    }
                }
            }
        }

        if rewrote {
            any_rewritten = true;
            rewrites += roots_out.len() as u32;
            proof_steps += roots_out.iter().map(|r| r.proof.len() as u32).sum::<u32>();
        }
        // deterministic winner summary (fixed tier order, count then
        // priority — never HashMap iteration order)
        let block_winner: &'static str = if rewrote {
            let mut best: (&'static str, u32) = ("none", 0);
            for t in TIER_ORDER {
                let v = *winner_counts.get(t).unwrap_or(&0);
                if v > best.1 || (v == best.1 && v > 0 && best.0 == "none") {
                    best = (t, v);
                }
            }
            best.0
        } else {
            "none"
        };
        match block_winner {
            "axiom" => tier_wins.axiom += 1,
            "affine" => tier_wins.affine += 1,
            "divrem" => tier_wins.divrem += 1,
            "bits" => tier_wins.bits += 1,
            "enumerate" => tier_wins.enumerate += 1,
            "cegis" => tier_wins.cegis += 1,
            "stochastic" => tier_wins.stochastic += 1,
            _ => {}
        }

        let notes = notes_per_block[bi].clone();
        if notes.iter().any(|n| n.contains("budget hit") || n.contains("cap") || n.contains("failed")) {
            any_yield = true;
        }

        div.record(
            &b.function,
            &b.label,
            b.width,
            b.roots.len() as u32,
            orig_cost_sum,
            axiom_cost_sum,
            final_cost_sum,
            block_winner,
        );

        blocks.push(BlockResult {
            function: b.function.clone(),
            label: b.label.clone(),
            width: b.width,
            roots: roots_out,
            note: if notes.is_empty() { None } else { Some(notes.join("; ")) },
        });
    }

    // Phase 3 feedback: merge the induced rules into the library (credit
    // the rules that fired) — the caller persists the result
    let mut learned = merge_library(&job.rules, &induced_all, 64);
    crate::induce::credit_hits(&mut learned, &rule_hit_ids);
    let induced_count = learned.len() as u32 - job.rules.len() as u32;
    let rule_hits = rule_hit_ids.len() as u32;

    // ------------------------------------------------------------------
    // v2.31 — THE LIFT PLANE (whole-program semantic lifting). Runs
    // INSIDE the job pipeline (not beside it): the accepted pipelines'
    // deforested OUT terms are fed back as SYNTHETIC BLOCK ROOTS below,
    // so the same tier machinery that saturates block terms also
    // saturates the lifted pipelines' products. Empty job.pipelines =
    // a no-op (the v2.30 path, byte-identical).
    // ------------------------------------------------------------------
    let mut lift_fired_total = 0u32;
    let mut lift_stores_before = 0u32;
    let mut lift_stores_after = 0u32;
    let mut lift_checks = 0u32;
    let mut pipeline_results: Vec<crate::lift::PipelineResult> = Vec::new();
    if !job.pipelines.is_empty() {
        pipeline_results = crate::lift::run_pipelines(&job.pipelines, job.budget_ms);
        for pr in pipeline_results.iter() {
            lift_fired_total += pr.fired.len() as u32;
            lift_stores_before += pr.before.stores;
            lift_stores_after += pr.after.stores;
            lift_checks += pr.interp_checks + pr.circuit_checks;
        }
        // THE FEED-BACK: every VERIFIED winning pipeline whose stores
        // dropped contributes its final out terms as synthetic block
        // roots — the tier machinery that saturates block terms gets
        // the lifted pipelines' arithmetic too (the integration clause:
        // one engine, one proof plane). The bridge maps results back
        // through the "lift:<name>#<i>" label exactly like block picks.
        for pr in pipeline_results.iter() {
            if !pr.verified || pr.fired.is_empty() {
                continue; // unverified or unchanged — nothing to feed
            }
            for (oi, out_slot) in pr.best.outs.iter().enumerate() {
                // materialize the out term: the winning pipeline's Let
                // chain for this slot, evaluated to a pure term tree
                // over the pipeline's input leaves
                if let Some(term) = crate::lift::out_term_of(&pr.best, *out_slot) {
                    let w_bits = pr.best.elem_bits.min(64).max(1);
                    let vdp = crate::vdpterm::to_vdp(&term, w_bits);
                    let lat = crate::latency::cost10(&term);
                    // an honest witness: a few interp tuples + their outs
                    let mut witness = crate::job::Witness {
                        argc: pr.best.n_args,
                        tuples: Vec::new(),
                        outs: Vec::new(),
                    };
                    for (t, o) in crate::lift::witness_tuples(&pr.best, *out_slot, 4) {
                        witness.tuples.push(t.iter().map(|v| v.to_string()).collect());
                        witness.outs.push(o.to_string());
                    }
                    blocks.push(BlockResult {
                        function: format!("lift:{}", pr.name),
                        label: format!("lift:{}#{}", pr.name, oi),
                        width: w_bits,
                        roots: vec![RootRewrite {
                            id: format!("lift:{}#{}", pr.name, oi),
                            before: vdp.clone(),
                            before_latency: lat,
                            after: vdp,
                            after_latency: lat,
                            tree: term,
                            proof_kind: "witness".into(),
                            proof: Vec::new(),
                            witness: Some(witness),
                        }],
                        note: Some(format!(
                            "lift {} ({}): stores {}→{} · interp {} · circuit {}",
                            pr.name,
                            pr.fired.join("+"),
                            pr.before.stores,
                            pr.after.stores,
                            pr.interp_checks,
                            pr.circuit_checks
                        )),
                    });
                }
            }
        }
        any_rewritten = any_rewritten
            || pipeline_results.iter().any(|pr| pr.verified && !pr.fired.is_empty());
    }

    let status = if any_rewritten {
        "rewritten".to_string()
    } else if any_yield {
        "yield".to_string()
    } else {
        "unchanged".to_string()
    };

    // v2.35 — the GPU plane's census for this run (who verified the
    // CEGIS batteries, how many batches/cells, honest fallbacks)
    let (gpu_kind, gpu_batches, gpu_cells, gpu_parity, gpu_fb) = plane.census();
    gpu_batches_total = gpu_batches;
    gpu_cells_total = gpu_cells;
    gpu_parity_fails_total = gpu_parity;
    gpu_fallbacks_total = gpu_fb;
    let gpu_plane_name = match gpu_kind {
        crate::gpuoracle::PlaneKind::Gpu => "gpu",
        crate::gpuoracle::PlaneKind::Cpu => "cpu",
    };

    SoulOutput {
        status,
        blocks,
        divergence: div.ranked(),
        learned,
        pipelines: pipeline_results,
        stats: Stats {
            ms: (t0.elapsed().as_secs_f64() * 1000.0 * 10.0).round() / 10.0,
            blocks: job.blocks.len() as u32,
            rewrites,
            proof_steps,
            tier_wins,
            oracle_checks,
            induced: induced_count,
            rule_hits,
            cegis_counterexamples: block_cegis_cx_total,
            cegis_coverage: cegis_cov_total,
            cegis_e_consistent: cegis_ec_total,
            cegis_oe_built: cegis_oe_built_total,
            cegis_oe_kept: cegis_oe_kept_total,
            affine_tried: affine_tried_total,
            affine_flattened: affine_flattened_total,
            divrem_tried: divrem_tried_total,
            divrem_rewritten: divrem_rewritten_total,
            stitched_regions,
            reified_rules,
            resaturated,
            cascade_fired,
            plateau_moves: plateau_moves_total,
            uphill_moves: uphill_moves_total,
            dedup_skips: dedup_skips_total,
            prefilter_kills: prefilter_kills_total,
            bits_tried: bits_tried_total,
            bits_rewritten: bits_rewritten_total,
            bits_fired: bits_fired_total,
            deep_triggered: deep_triggered_total,
            // v2.34 — the two computed-but-never-emitted censuses, wired:
            // clean-synth (tried / won / per-generator wins in the
            // four-generator enumeration order) and the alien walk
            // (ridge / zero-seed / intrinsic). The e2e drivers and the
            // bench harness read these from the JSON — the census is
            // now part of the production contract, not engine internals.
            clean_tried: clean_tried_total,
            clean_won: clean_won_total,
            clean_winners: [
                *clean_winner_counts.get("closed-form").unwrap_or(&0),
                *clean_winner_counts.get("decision-tree").unwrap_or(&0),
                *clean_winner_counts.get("anf-bitslice").unwrap_or(&0),
                *clean_winner_counts.get("alien").unwrap_or(&0),
            ],
            alien_ridge: alien_ridge_total,
            alien_zero: alien_zero_total,
            alien_intrinsic: alien_intrinsic_total,
            lift_pipelines: job.pipelines.len() as u32,
            lift_fired: lift_fired_total,
            lift_stores_before,
            lift_stores_after,
            lift_checks,
            gpu_plane: gpu_plane_name.to_string(),
            gpu_batches: gpu_batches_total,
            gpu_cells: gpu_cells_total,
            gpu_parity_fails: gpu_parity_fails_total,
            gpu_fallbacks: gpu_fallbacks_total,
            iterations: Iterations {
                comm: AXIOM_ITERS,
                identity: SHIFT_ITERS,
                bitshift: SHIFT_ITERS,
                branch_elim: AXIOM_ITERS,
            },
        },
    }
}

/// re-export for the selftest: is a candidate equivalent per the oracle?
pub fn oracle_equiv(a: &Node, b: &Node, w: u32) -> bool {
    equiv(a, b, w, TUPLE_COUNT) == Verdict::Proved(TUPLE_COUNT)
}

/// Tier 1b — structural greedy descent: apply the single best
/// cost10-strictly-decreasing axiom step (incl. learned rules) at each
/// node, bottom-up, to a bounded fixpoint. Monotone (no oscillation),
/// deterministic (tie-break: axiom id, then term text).
pub fn normalize(n: &Node, w: u32, learned: &[LearnedRule]) -> Node {
    // bottom-up: normalize the kids first
    let kids: Vec<Node> = n.kids().iter().map(|k| normalize(k, w, learned)).collect();
    let rebuilt = match n {
        Node::Arg { .. } | Node::Const { .. } => n.clone(),
        Node::Icmp { pred, .. } => Node::Icmp {
            pred: pred.clone(),
            kids: Rc::new((kids[0].clone(), kids[1].clone())),
        },
        Node::Sel { .. } => Node::Sel {
            kids: Rc::new((kids[0].clone(), kids[1].clone(), kids[2].clone())),
        },
        // v2.27 — the unary intrinsics rebuild through un_node; every other
        // shape goes through the job codec's full bin_node table (15 ops —
        // make_bin's 9-op arithmetic set stays the AXIOM grammar's set)
        Node::Cttz { .. } => Node::Cttz { kids: Rc::new(kids[0].clone()) },
        Node::Ctlz { .. } => Node::Ctlz { kids: Rc::new(kids[0].clone()) },
        Node::Ctpop { .. } => Node::Ctpop { kids: Rc::new(kids[0].clone()) },
        _ => crate::job::bin_node(n.op_name(), (kids[0].clone(), kids[1].clone())).unwrap_or_else(|| n.clone()),
    };
    // greedy descent at this node (bounded)
    let mut cur = rebuilt;
    for _ in 0..16 {
        let c0 = cost10(&cur);
        let steps = rewrites_at(&cur, w, learned);
        let mut best_step: Option<(u32, String, Node)> = None;
        for (id, t) in steps {
            let c = cost10(&t);
            let better = match &best_step {
                None => true,
                Some((bc, bid, _)) => c < *bc || (c == *bc && id < *bid),
            };
            if c < c0 && better {
                best_step = Some((c, id, t));
            }
        }
        match best_step {
            Some((_, _, t)) => cur = t,
            None => break,
        }
    }
    cur
}
