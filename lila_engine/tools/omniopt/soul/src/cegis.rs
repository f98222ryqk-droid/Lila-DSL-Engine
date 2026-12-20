//! Phase 2b — CEGIS: counterexample-guided inductive synthesis.
//!
//! The 2026 endgame architecture (CapOpt's PGSS, Prism, SympleX) replaces
//! blind random mutation with a solver that PROPOSES and a verifier that
//! feeds counterexamples back. At this block plane the oracle IS the cheap
//! canonical equivalence checker (the STOKE insight this engine already
//! uses — no SMT needed):
//!
//!   * PROPOSE — a deterministic grammar enumerator (v2.6: stratified
//!     round-robin across (op × split) buckets so every op group gets
//!     its share of the budget; v2.7: memo levels deduped to one
//!     behavioral representative per 64-tuple output class) generates
//!     candidates from the same component libraries the enumeration
//!     tier uses, but WITHOUT its tiny-block gates: the middle band
//!     (3–6 args, any node count) is exactly where the random walk was
//!     the only other option;
//!   * PRUNE — every proposal is pre-checked on the accumulated
//!     constraint set E = FAST prefix ∪ {every counterexample tuple
//!     discovered so far}, divergent tuples FIRST (the known killers
//!     fire immediately). A candidate that disagrees anywhere in E dies
//!     before the oracle is spent — the work moves INTO the solver;
//!   * VERIFY — an E-consistent proposal gets the full 64-tuple
//!     differential check. Verdict::Disproved(i, ..) hands back the
//!     counterexample: tuple i joins E and prunes every later proposal.
//!
//! No PRNG, no wall clock: the tier is a pure function of (orig, width,
//! pools) — determinism is structural. Budgets are fixed COUNTS (the
//! candidate cap), the same discipline as the enumeration tier. Every
//! accepted candidate is Pareto-gated (cost10 strict improvement,
//! latency never worse) and the engine's ladder re-proves it (chain or
//! witness) before anything is emitted.
//!
//! v2.7 — the research round (docs/program-synthesis-research.md): the
//! tier now runs the literature's bottom-up search in full —
//!   * elimEquivalents (Solar-Lezama's Lecture 3; Albarghouthi–Gulwani–
//!     Kinkaid, and independently Udupa et al.): the generator's memo
//!     levels keep one behavioral representative per 64-tuple output
//!     class (min cost), so every yield the budget pays for is a
//!     DISTINCT behavior — the duplicate burn the v2.6 census exposed
//!     (24k proposals, 0 E-consistent) is gone at the source;
//!   * anytime tightening (branch-and-bound): the cost gate drops to
//!     every accepted win's cost INSIDE the tier, so a candidate that
//!     cannot beat the running tier-best dies at the gate without
//!     spending a single tuple — same winners, strictly less oracle.

use crate::axioms::{const_node, const_whitelist};
use crate::enumerate::{args_of, for_each_subtree, subterms, OeReport};
use crate::gpuoracle::{GpuCand, Plane};
use crate::job::{Node, RootInput};
use crate::latency::{cost10, pareto_improves, tree_nodes};
use crate::oracle::{outputs, tuple_set, Checker, Verdict, FAST_TUPLES, TUPLE_COUNT};

/// grammar tiers n = 1..=3 (same shape as the enumeration tier)
/// deterministic candidate budget (cost-gated trees) — a COUNT, never a clock
pub const CANDIDATE_CAP: usize = 24_000;
/// PER-TIER slices of CANDIDATE_CAP (sum = the cap). The omnibench
/// re-measure showed the shared sequential budget starves tier 3 to ZERO
/// on every real block — the n=2 cross-product alone is 83k+ for an
/// 8-leaf pool, so the walk never left tier 2 before the cap. Fixed
/// slices guarantee every ELIGIBLE tier its share of the search.
const TIER_CAPS: [usize; 3] = [4_800, 9_600, 9_600];
/// middle band: enumeration stops at args ≤ 2 for n ≥ 2; CEGIS reaches
/// every block the bridge can send (ARG_SLOTS)
const N2_MAX_ARGS: usize = 6;
const N3_MAX_POOL: usize = 8;
/// tier-2 subterm-fusion leaves: how many of the original's smallest
/// subterms join the pool (mirrors what pool_n1 does for tier 1 — the
/// inconsistency the benchmarks exposed: the middle band had no access
/// to the original's own building blocks)
const FUSION_LEAVES: usize = 4;

pub struct CegisOutcome {
    pub best: Option<Node>,
    /// candidates that passed the cost gate (spent at least one E-eval)
    pub proposals: u32,
    /// tuples examined (E pre-checks + full differential checks)
    pub oracle_checks: u32,
    /// counterexample tuples the loop LEARNED (|E| − FAST prefix)
    pub counterexamples: u32,
    /// valid candidates yielded per op group, ENUM_OPS order
    /// [add, sub, mul, shl, lshr, ashr, and, or, xor] — the coverage
    /// honesty: what the tier actually sampled (the v2.5 order left the
    /// bit groups at zero on every real benchmark)
    pub coverage: [u32; 9],
    /// proposals that matched the original on the FULL constraint set E
    /// — the grammar-depth signal: 0 ⇒ nothing this tier can build
    /// reproduces even the FAST tuple outputs (the hash-avalanche case)
    pub e_consistent: u32,
    /// level trees the generator built (all tiers summed) vs the
    /// behavioral representatives that survived elimEquivalents —
    /// the v2.7 duplicate-burn visibility
    pub oe_built: u32,
    pub oe_kept: u32,
}

/// ENUM_OPS index of a node's op — for coverage accounting (yielded
/// trees are always bin ops; leaves are never yielded at k ≥ 1)
fn node_op_idx(n: &Node) -> usize {
    match n {
        Node::Add { .. } => 0,
        Node::Sub { .. } => 1,
        Node::Mul { .. } => 2,
        Node::Shl { .. } => 3,
        Node::LShr { .. } => 4,
        Node::AShr { .. } => 5,
        Node::And { .. } => 6,
        Node::Or { .. } => 7,
        Node::Xor { .. } => 8,
        _ => 0, // unreachable for yielded bin trees; deterministic anyway
    }
}

/// The accumulated constraint set: FAST prefix + discovered counterexamples.
struct Constraints {
    divergent: Vec<usize>,
}

impl Constraints {
    /// E-check a compiled candidate against the cached spec outputs.
    /// Divergent tuples first (cheapest kill), then the FAST prefix.
    /// v2.21: the candidate arrives as a Checker — compiled once by the
    /// caller, evaluated flat per tuple.
    fn accepts(&self, ck: &mut Checker, spec: &[u64]) -> bool {
        for &i in &self.divergent {
            match ck.eval_i(i) {
                Some(v) if v == spec[i] => {}
                // poison in the candidate = wrong (the original is valid IR)
                _ => return false,
            }
        }
        for i in 0..FAST_TUPLES {
            match ck.eval_i(i) {
                Some(v) if v == spec[i] => {}
                _ => return false,
            }
        }
        true
    }

    /// v2.35 — the matrix-row twin of `accepts`: the GPU batch's verdict
    /// row stands in for the per-tuple eval_i walk. IDENTICAL order and
    /// poison discipline (divergent first, then the FAST prefix; None =
    /// poison = reject) — the census counts the caller performs are the
    /// same numbers the sequential path printed.
    fn accepts_row(&self, row: &[Option<u64>], spec: &[u64]) -> bool {
        for &i in &self.divergent {
            match row[i] {
                Some(v) if v == spec[i] => {}
                _ => return false,
            }
        }
        for i in 0..FAST_TUPLES {
            match row[i] {
                Some(v) if v == spec[i] => {}
                _ => return false,
            }
        }
        true
    }

    /// Full differential check. A numeric divergence becomes a new
    /// counterexample in E (the feedback step); poison just kills.
    fn verify(&mut self, ck: &mut Checker, spec: &[u64]) -> bool {
        match ck.equiv_outs(spec) {
            Verdict::Proved(_) => true,
            Verdict::Disproved(i, _, _) => {
                if !self.divergent.contains(&i) {
                    self.divergent.push(i);
                }
                false
            }
            Verdict::Poison => false,
        }
    }

    /// the matrix-row twin of `verify` (0..64, the selftest probe's span)
    fn verify_row(&mut self, row: &[Option<u64>], spec: &[u64]) -> bool {
        for i in 0..spec.len() {
            match row[i] {
                Some(v) if v == spec[i] => {}
                Some(_) => {
                    if !self.divergent.contains(&i) {
                        self.divergent.push(i);
                    }
                    return false;
                }
                None => return false,
            }
        }
        true
    }

    /// verify resuming at `from` — the prefix (the E pre-check's FAST
    /// span) was proven by `accepts` seconds ago on the SAME Checker;
    /// a divergence there is impossible (accepts already filtered it).
    /// Used by the tier loop only; the selftest probe keeps the full 0..64.
    fn verify_from(&mut self, ck: &mut Checker, spec: &[u64], from: usize) -> bool {
        match ck.equiv_outs_from(spec, from) {
            Verdict::Proved(_) => true,
            Verdict::Disproved(i, _, _) => {
                if !self.divergent.contains(&i) {
                    self.divergent.push(i);
                }
                false
            }
            Verdict::Poison => false,
        }
    }

    /// v2.35 — the matrix-row twin of `verify_from`: resume at FAST_TUPLES
    /// (accepts_row just proved that prefix on this row), feed any
    /// divergence into E. The order the tuple indices join E matches
    /// verify_from exactly (ascending scan) — the E-set contents are
    /// identical, so every later prune is too.
    fn verify_from_row(&mut self, row: &[Option<u64>], spec: &[u64]) -> bool {
        for i in FAST_TUPLES..spec.len() {
            match row[i] {
                Some(v) if v == spec[i] => {}
                Some(_) => {
                    if !self.divergent.contains(&i) {
                        self.divergent.push(i);
                    }
                    return false;
                }
                None => return false,
            }
        }
        true
    }

    /// |E| — the pre-check size
    fn len(&self) -> usize {
        FAST_TUPLES + self.divergent.len()
    }
}

/// CEGIS tier entry. `roots` provide the constant whitelist (shared with
/// the block, as in the enumeration tier). Deterministic; budgeted by
/// counts. The caller's ladder owns acceptance (Pareto + proof).
/// v2.35: `plane` — the job's GPU plane handle (None on the default
/// build / no-adapter runs: the identical replay runs over the CPU
/// matrix; the decisions and the census are unchanged either way).
pub fn cegis_optimize(
    orig: &Node,
    w: u32,
    roots: &[RootInput],
    mut plane_opt: Option<&mut Plane>,
) -> CegisOutcome {
    let dbg_cegis = std::env::var("SOUL_DEBUG").is_ok();
    if dbg_cegis {
        eprintln!("[cegis] enter nodes={} lat={}", tree_nodes(orig), crate::latency::tree_latency(orig));
    }
    let mut out = CegisOutcome {
        best: None,
        proposals: 0,
        oracle_checks: 0,
        counterexamples: 0,
        coverage: [0; 9],
        e_consistent: 0,
        oe_built: 0,
        oe_kept: 0,
    };
    let nodes = tree_nodes(orig);
    // only worth synthesizing when there is something to compress
    if nodes < 3 {
        return out;
    }
    // the specification: the original's outputs on the FULL tuple set
    // (the original comes from valid IR — never poisons)
    let full_outs = match outputs(orig, w, TUPLE_COUNT) {
        Some(u) => u,
        None => return out,
    };

    // pools — same construction discipline as the enumeration tier
    let args = args_of(orig);
    let whitelist: Vec<Node> = const_whitelist(roots, w)
        .into_iter()
        .map(const_node)
        .collect();
    // n=1 pool: args + whitelist consts + original subterms (fusions)
    let orig_subterms = subterms(orig);
    let mut pool_n1: Vec<Node> = args.clone();
    for c in &whitelist {
        if !pool_n1.contains(c) {
            pool_n1.push(c.clone());
        }
    }
    for s in &orig_subterms {
        if !pool_n1.contains(s) {
            pool_n1.push(s.clone());
        }
    }
    // n=2/n=3 share a TIGHT pool (args + top-2 consts) so the full 9-op
    // sweep fits the deterministic candidate cap: the cap is the honest
    // budget — a looser pool burns it on add/sub/mul/shl trees before the
    // and/or/xor groups (where the bit-manipulation wins live) are ever
    // generated.
    let mut const_pool = whitelist;
    const_pool.truncate(2);
    let mut pool_mid: Vec<Node> = args.clone();
    for c in &const_pool {
        if !pool_mid.contains(c) {
            pool_mid.push(c.clone());
        }
    }
    // tier-2 FUSION pool (v2.6): pool_mid + the original's FUSION_LEAVES
    // smallest subterms — the pieces a 2-node tree can rebuild the body
    // from (the same fusion right pool_n1 gives tier 1; tier 3 keeps the
    // thin pool_mid so its ≤8 admission gate stays meaningful)
    let mut pool_fat: Vec<Node> = pool_mid.clone();
    for s in orig_subterms.iter().take(FUSION_LEAVES) {
        if !pool_fat.contains(s) {
            pool_fat.push(s.clone());
        }
    }

    let mut cons = Constraints { divergent: Vec::new() };
    // v2.7 — the OE report accumulates across all three tiers
    let mut oe = OeReport::default();
    let orig_lat = crate::latency::tree_latency(orig);
    let mut incumbent_cost = cost10(orig);
    if dbg_cegis {
        eprintln!("[cegis] pools n1={} mid={} fat={}", pool_n1.len(), pool_mid.len(), pool_fat.len());
    }

    // tier 2 now draws from the fusion pool; tier 3 keeps the thin pool
    // (its ≤8 admission gate stays meaningful — depth 3 over a fat pool
    // is the v2.4 memory lesson in a different shape)
    let tiers: [(u32, bool, &[Node]); 3] = [
        (1, true, &pool_n1),
        (2, args.len() <= N2_MAX_ARGS, &pool_fat),
        (
            3,
            args.len() <= N2_MAX_ARGS && pool_mid.len() <= N3_MAX_POOL,
            &pool_mid,
        ),
    ];
    for (ti, (n, run, pool)) in tiers.iter().enumerate() {
        if !*run {
            continue; // not affordably enumerable — skip honestly
        }
        let t_tier = crate::wasmtime::Instant::now();
        // acceptance budget (same shape as the enumeration tier):
        // cost10(t) < incumbent AND latency(t) ≤ original latency
        let max_lat = orig_lat.min(incumbent_cost.saturating_sub(*n + 1) / 10);
        // PER-TIER budget (v2.6): a fixed slice, never the shared cap —
        // see TIER_CAPS. The stratified for_each_subtree order spreads the
        // slice across all 9 op groups (the v2.5 op-major order burned the
        // whole budget inside add/sub/mul and never generated a single
        // and/or/xor candidate on the real benchmarks).
        let mut tier_budget = TIER_CAPS[ti];
        let mut tier_best: Option<(Node, u32)> = None;
        if dbg_cegis {
            eprintln!("[cegis] tier n={} ENTER pool={} max_lat={}", n, pool.len(), max_lat);
        }
        // v2.7 — anytime tightening: the gate starts at the incumbent and
        // drops to every accepted win's cost. A candidate that cannot
        // beat the running tier-best is killed here without spending a
        // single tuple — same winners, strictly less oracle.
        let mut gate_cost = incumbent_cost;

        // v2.35 — THE BATCH PLANE. The candidates are buffered IN
        // GENERATION ORDER and flushed through the Plane in
        // BATCH_CANDS chunks; flush_batch's replay then applies the
        // EXACT v2.34 discipline over each returned matrix: the cost
        // gate (against the CURRENT tightened gate — collecting it
        // early would drift the census, the v2.35-first-cut lesson),
        // the E pre-check, the resumed full differential, the
        // counterexample feedback into E, the anytime gate tightening,
        // and the census — all in the same order over the same values,
        // so decisions AND census are bit-identical to the sequential
        // oracle (the replay only ever consults matrix[c][i], and the
        // matrix's [c][i] IS eval_i(c) by the WGSL mirror's parity).
        // The plane may be CPU (default build / no adapter / clamps) —
        // the identical replay runs either way.
        let mut pend: Vec<Node> = Vec::with_capacity(crate::gpuoracle::BATCH_CANDS);
        for_each_subtree(*n, pool, max_lat, w, &mut oe, &mut |t: Node| {
            if tier_budget == 0 {
                return false; // the deterministic cap is spent — stop generating
            }
            tier_budget -= 1;
            out.coverage[node_op_idx(&t)] += 1;
            // the STATIC half of the gate (latency vs the original) can
            // never tighten — safe to apply at collection; the COST half
            // is dynamic (anytime tightening), so it belongs to the
            // replay where gate_cost is current
            if crate::latency::tree_latency(&t) > orig_lat {
                return true; // keep scanning
            }
            // buffer the E-candidate; the flush replays the cost gate
            // and the oracle stages (the census counts happen there,
            // in order, against the current gate)
            pend.push(t);
            if pend.len() >= crate::gpuoracle::BATCH_CANDS {
                flush_batch(&mut pend, w, &full_outs, &mut cons, &mut out,
                            &mut tier_best, &mut gate_cost, plane_opt.as_deref_mut());
            }
            true
        });

        // the tier's tail batch (the wasm NeedGpu seam is inside
        // flush_batch's Err arm — native never sees it)
        flush_batch(&mut pend, w, &full_outs, &mut cons, &mut out,
                    &mut tier_best, &mut gate_cost, plane_opt.as_deref_mut());

        if let Some((t, c)) = tier_best {
            out.best = Some(t);
            incumbent_cost = c;
        }
        if std::env::var("SOUL_DEBUG").is_ok() {
            eprintln!(
                "[cegis-tier] n={} pool={} max_lat={} cap={} elapsed={:?} cov={:?} props={} e_ok={}",
                n,
                pool.len(),
                max_lat,
                TIER_CAPS[ti],
                t_tier.elapsed(),
                out.coverage,
                out.proposals,
                out.e_consistent
            );
        }
        // deeper tiers only if they could still beat the incumbent
        // (n nodes cost ≥ 11n: latency ≥ 1 per node)
        if incumbent_cost <= 11 * (*n + 1) {
            break;
        }
    }
    out.oe_built = oe.built;
    out.oe_kept = oe.kept;
    out.counterexamples = cons.divergent.len() as u32;
    out
}

/// Selftest hook — exercise the Disproved→E feedback path directly on an
/// explicit (spec, candidate) pair: returns (E grew, candidate accepted).
/// A numerically divergent candidate must be rejected AND its tuple must
/// join the constraint set (that tuple then prunes every later proposal).
pub fn probe_feedback(spec: &Node, cand: &Node, w: u32) -> (bool, bool) {
    let full = match outputs(spec, w, TUPLE_COUNT) {
        Some(u) => u,
        None => return (false, false),
    };
    let mut cons = Constraints { divergent: Vec::new() };
    let mut ck = Checker::new(cand, w);
    let accepted = cons.verify(&mut ck, &full);
    (cons.divergent.len() > 0, accepted)
}

/// v2.35 — THE BATCH FLUSH + SEQUENTIAL REPLAY. One plane ask per
/// BATCH_CANDS candidates, then v2.34's exact per-candidate discipline
/// over the returned matrix rows. Every count the sequential path made
/// is made here over the same values in the same order: the census is
/// bit-identical, the winner is bit-identical (the proof is the module
/// header's). `plane` = the job's GPU handle, or None (default build /
/// GPU-less runs) — the CPU matrix feeds the identical replay.
///
/// The wasm NeedGpu seam: on wasm the plane's matrix() can return
/// NeedGpu; this native-shared path then computes the CPU matrix (the
/// CLI/selftest contract never strands a job) and counts a fallback.
/// The wasm DEMO driver pre-flushes batches before re-entry (web.rs),
/// so the browser path never lands here with a live GPU — the re-run
/// protocol's cache is filled by the awaited GPU dispatch instead.
fn flush_batch(
    pend: &mut Vec<Node>,
    w: u32,
    full_outs: &[u64],
    cons: &mut Constraints,
    out: &mut CegisOutcome,
    tier_best: &mut Option<(Node, u32)>,
    gate_cost: &mut u32,
    mut plane: Option<&mut Plane>,
) {
    if pend.is_empty() {
        return;
    }
    // pack every candidate; a tree over the WGSL clamps forces the
    // whole batch onto the oracle's own flat evaluator (counted —
    // honest fallback; the GPU never sees a tree it cannot mirror)
    let mut all_fit = true;
    let mut packed: Vec<GpuCand> = Vec::with_capacity(pend.len());
    for t in pend.iter() {
        match crate::gpuoracle::pack(t, w) {
            Some(p) => packed.push(p),
            None => {
                all_fit = false;
                break; // the batch goes CPU wholesale — no placeholders
            }
        }
    }
    let matrix: Vec<Vec<Option<u64>>> = if !all_fit {
        if let Some(p) = plane.as_deref_mut() {
            p.note_fallback();
        }
        // the oracle's own Checker per tree — the exact sequential
        // evaluator (pack's clamps are the ONLY difference between
        // this and the plane path)
        pend.iter()
            .map(|t| {
                let mut ck = Checker::new(t, w);
                (0..TUPLE_COUNT).map(|i| ck.eval_i(i)).collect::<Vec<_>>()
            })
            .collect()
    } else {
        let asked = plane.as_deref_mut().map(|p| p.matrix(&packed));
        match asked {
            Some(Ok(m)) => m,
            Some(Err(_need)) => {
                // the wasm seam (see the header comment): the run
                // must still complete — CPU rows, counted honestly
                if let Some(p) = plane.as_deref_mut() {
                    p.note_fallback();
                }
                crate::gpuoracle::cpu_matrix(&packed)
            }
            None => crate::gpuoracle::cpu_matrix(&packed),
        }
    };
    // THE REPLAY — v2.34's exact sequential discipline over the rows
    for (ci, t) in pend.iter().enumerate() {
        let row = &matrix[ci];
        // the cost gate FIRST, against the CURRENT tightened gate —
        // the collection pass could not know this value yet (the
        // anytime tightening inside a batch's replay changes it)
        let c = cost10(t);
        if c >= *gate_cost {
            continue; // proposals counts only cost-gate passers
        }
        out.proposals += 1;
        // E pre-check: divergent tuples first, then the FAST prefix —
        // the same order accepts() walked, the same counts
        out.oracle_checks += cons.len() as u32;
        if !cons.accepts_row(row, full_outs) {
            continue;
        }
        out.e_consistent += 1;
        // full differential resumed at FAST_TUPLES (accepts_row just
        // proved that prefix on this row)
        out.oracle_checks += (TUPLE_COUNT - FAST_TUPLES) as u32;
        if !cons.verify_from_row(row, full_outs) {
            continue;
        }
        if tier_best.as_ref().map(|(_, bc)| c < *bc).unwrap_or(true) {
            *tier_best = Some((t.clone(), c));
            *gate_cost = c; // anytime tightening
        }
    }
    pend.clear();
}
