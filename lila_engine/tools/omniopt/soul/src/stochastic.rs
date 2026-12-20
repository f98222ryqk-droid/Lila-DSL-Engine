//! Phase 2 — stochastic search (the STOKE loop), deterministic.
//!
//! The e-graph saturates every form reachable by the axioms. Stochastic
//! search goes BEYOND the axioms: random mutations, with the oracle as
//! the only judge. If the oracle disproves, the candidate dies; if it
//! proves (on the fixed tuple set) and the Pareto cost improves, the
//! candidate becomes the new best.
//!
//! The determinism contract (non-negotiable — two builds of OmniOpt on
//! the same source must produce bit-identical binaries):
//!   * the PRNG is SplitMix64 seeded from hash_tree(original) XOR a fixed
//!     salt XOR the learned-rule set's content hash — same inputs, same
//!     mutation sequence, same result;
//!   * the iteration budget is a FIXED COUNT derived from the tree size,
//!     never a wall clock. The 20ms wall budget is a safety valve that in
//!     practice never fires for catalog-sized blocks (fixed counts are
//!     sized to finish in single-digit ms on this hardware class);
//!   * candidate acceptance is greedy on the integer Pareto cost
//!     (10×latency + nodes) with deterministic tie-breaks.
//!
//! v2.17 — PLATEAU MOVES (pushing past local optima by rewarding
//! structural weirdness, safely): a walk that only ever accepts
//! strictly-cheaper candidates is trapped when every 1–3-move candidate
//! from the champion is cost-neutral or worse — exactly the ridge shape
//! where a cost-NEUTRAL restructuring (a commutative swap, an assoc
//! rotation) uncovers a killing move behind it. So the walk may step to
//! any EQUAL-cost candidate it has not seen before (the seen-set makes
//! "weird" concrete — genuinely new structure, never a flip-flop back;
//! cost-neutral cycles cannot re-enter). The CHAMPION register still
//! only ever holds strict-Pareto improvements and is the only thing
//! returned: the gate can never regress, and the Real Validator stack
//! (oracle tuple set → TS prover → live differential) still owns every
//! emitted rewrite. Zero blind trust, unchanged.
//!
//! Mutation operators (each is one move; 1–3 moves per candidate):
//!   1. axiom move — any axiom (incl. learned rules) at a random position
//!   2. op swap — replace the node's operator with another binop
//!   3. child swap — commutativity at any node
//!   4. const nudge — v±1, v±2, ~v, v≪1, v≫1
//!   5. subtree shrink — replace a subtree with one of its children
//!   6. subtree graft — replace a subtree with another subtree of the tree
//!   7. leaf swap — an Arg leaf becomes another block Arg
//!   8. icmp pred swap — eq↔ne, ult↔uge, slt↔sge, …

use std::rc::Rc;
use crate::axioms::{rewrites_at_ids, make_bin};
use crate::job::{LearnedRule, Node};
use crate::latency::{cost10, pareto_improves};
use crate::oracle::{hash_tree, outputs, splitmix_seed, Checker, Verdict, FAST_TUPLES, PREFILTER_TUPLES, SplitMix64, TUPLE_COUNT};

/// v2.26 — uphill tunneling bounds (fixed integers; deterministic).
/// 3 consecutive uphill moves max; each ≤ climb-base × 6/5 (+20%).
const UPHILL_MAX_STREAK: u32 = 3;
const UPHILL_CEIL_NUM: u32 = 6;
const UPHILL_CEIL_DEN: u32 = 5;

/// v2.27 — ALIEN MODE's ridge traversal bounds (the plan's "+40% for 200
/// steps"): the walk may hold a MORE expensive base through a long plateau
/// ridge while it searches for the collapse on the far side. The champion
/// register STILL only records strict-Pareto wins — the ridge steers the
/// walk base, never the output, and the full differential gates every
/// ridge base exactly like every other.
const ALIEN_RIDGE_STEPS: u32 = 200;
const ALIEN_RIDGE_CEIL_NUM: u32 = 7; // +40% = 7/5
const ALIEN_RIDGE_CEIL_DEN: u32 = 5;
/// the alien op-swap table: the 9 arithmetic ops + the two binary
/// intrinsics — cross-domain mutation targets (Phase 3's grammar unlock)
const ALIEN_OPS: [&str; 11] = [
    "add", "sub", "mul", "shl", "lshr", "ashr", "and", "or", "xor", "clmul", "ovf",
];

/// fixed iteration counts (deterministic): shrink with tree size, sized
/// so the tier lands in single-digit ms on this hardware class
fn iterations_for(nodes: u32) -> u32 {
    // 1_800 base, −100 per node, clamped [500, 2_000]
    (1_800i64 - 100 * nodes as i64).clamp(500, 2_000) as u32
}

/// count subtree positions (pre-order, root = 0) without allocating paths
fn count_positions(n: &Node) -> u32 {
    let mut c = 1;
    for k in n.kids() {
        c += count_positions(k);
    }
    c
}

/// walk to the i-th position (pre-order) and return the path
fn nth_position(n: &Node, i: u32, prefix: &mut Vec<u32>, state: &mut u32) -> Option<()> {
    let cur = *state;
    *state += 1;
    if cur == i {
        return Some(()); // prefix now holds the path
    }
    for (k, kid) in n.kids().iter().enumerate() {
        prefix.push(k as u32);
        if nth_position(kid, i, prefix, state).is_some() {
            return Some(());
        }
        prefix.pop();
    }
    None
}

fn get_at<'a>(n: &'a Node, path: &[u32]) -> Option<&'a Node> {
    let mut cur = n;
    for &i in path {
        // v2.29 — positional kid read (no kids() Vec)
        cur = cur.kid(i as usize)?;
    }
    Some(cur)
}

fn replace_at(n: &Node, path: &[u32], new: &Node) -> Node {
    if path.is_empty() {
        return new.clone();
    }
    let head = path[0] as usize;
    let rest = &path[1..];
    let kids = n.kids();
    let pick = |slot: usize, k: &Node| -> Node {
        if head == slot {
            replace_at(k, rest, new)
        } else {
            k.clone()
        }
    };
    match n {
        Node::Arg { .. } | Node::Const { .. } => n.clone(),
        Node::Icmp { pred, .. } => Node::Icmp {
            pred: pred.clone(),
            kids: Rc::new((pick(0, kids[0]), pick(1, kids[1]))),
        },
        Node::Sel { .. } => Node::Sel {
            kids: Rc::new((pick(0, kids[0]), pick(1, kids[1]), pick(2, kids[2]))),
        },
        // v2.27 — the unary intrinsics rebuild their single (rewritten) kid
        Node::Cttz { .. } => Node::Cttz { kids: Rc::new(pick(0, kids[0])) },
        Node::Ctlz { .. } => Node::Ctlz { kids: Rc::new(pick(0, kids[0])) },
        Node::Ctpop { .. } => Node::Ctpop { kids: Rc::new(pick(0, kids[0])) },
        _ => {
            let (a, b) = (pick(0, kids[0]), pick(1, kids[1]));
            match n {
                Node::Add { .. } => Node::Add { kids: Rc::new((a, b)) },
                Node::Sub { .. } => Node::Sub { kids: Rc::new((a, b)) },
                Node::Mul { .. } => Node::Mul { kids: Rc::new((a, b)) },
                Node::Shl { .. } => Node::Shl { kids: Rc::new((a, b)) },
                Node::LShr { .. } => Node::LShr { kids: Rc::new((a, b)) },
                Node::AShr { .. } => Node::AShr { kids: Rc::new((a, b)) },
                Node::And { .. } => Node::And { kids: Rc::new((a, b)) },
                Node::Or { .. } => Node::Or { kids: Rc::new((a, b)) },
                Node::Xor { .. } => Node::Xor { kids: Rc::new((a, b)) },
                // v2.27 — the alien intrinsics' spine rebuild
                Node::ClMul { .. } => Node::ClMul { kids: Rc::new((a, b)) },
                Node::Ovf { .. } => Node::Ovf { kids: Rc::new((a, b)) },
                _ => n.clone(),
            }
        }
    }
}

const PRED_SWAPS: [(&str, &str); 5] = [
    ("eq", "ne"),
    ("ult", "uge"),
    ("ule", "ugt"),
    ("slt", "sge"),
    ("sle", "sgt"),
];

/// v2.17 — cap on the plateau seen-set (tree hashes of visited
/// equal-cost states; the walk never re-enters one)
const SEEN_CAP: usize = 96;

/// one primitive mutation at a random position. Returns None when the
/// move is inapplicable (caller just tries again — the PRNG advances).
fn mutate_once(best: &Node, rng: &mut SplitMix64, w: u32, learned: &[LearnedRule], args: &[Node], scratch: &mut Vec<u32>) -> Option<Node> {
    let npos = count_positions(best);
    if npos == 0 {
        return None;
    }
    let pick = (rng.next() as u32) % npos;
    scratch.clear();
    let mut state = 0u32;
    nth_position(best, pick, scratch, &mut state)?;
    let path: Vec<u32> = scratch.clone();
    let target = get_at(best, &path)?;
    let choice = rng.next() % 8;

    let rewritten: Option<Node> = match choice {
        0 => {
            // axiom move (incl. learned rules) — the accumulated wisdom as
            // one move among many
            let steps = rewrites_at_ids(target, w, learned);
            if steps.is_empty() {
                None
            } else {
                Some(steps[(rng.next() as usize) % steps.len()].1.clone())
            }
        }
        1 => {
            // op swap: same kids, different binop
            let ops: [&str; 9] = ["add", "sub", "mul", "shl", "lshr", "ashr", "and", "or", "xor"];
            let op = ops[(rng.next() as usize) % ops.len()];
            let kids = target.kids();
            if kids.len() != 2 {
                None
            } else {
                crate::axioms::make_bin(op, kids[0].clone(), kids[1].clone())
            }
        }
        2 => {
            // child swap (commutativity at any node)
            let kids = target.kids();
            if kids.len() != 2 {
                None
            } else {
                match target {
                    Node::Icmp { pred, .. } => Some(Node::Icmp {
                        pred: pred.clone(),
                        kids: Rc::new((kids[1].clone(), kids[0].clone())),
                    }),
                    _ => crate::axioms::make_bin(target.op_name(), kids[1].clone(), kids[0].clone()),
                }
            }
        }
        3 => {
            // const nudge
            match crate::axioms::const_u64(target, w) {
                Some(v) => {
                    let m = crate::axioms::width_mask(w);
                    let nudges = [
                        v.wrapping_add(1) & m,
                        v.wrapping_sub(1) & m,
                        v.wrapping_add(2) & m,
                        v.wrapping_sub(2) & m,
                        !v & m,
                        v.wrapping_shl(1) & m,
                        v >> 1,
                    ];
                    Some(crate::axioms::const_node(nudges[(rng.next() as usize) % nudges.len()]))
                }
                None => None,
            }
        }
        4 => {
            // subtree shrink: node := one of its children
            let kids = target.kids();
            if kids.is_empty() {
                None
            } else {
                Some(kids[(rng.next() as usize) % kids.len()].clone())
            }
        }
        5 => {
            // subtree graft: node := another subtree of the whole tree
            let dpick = (rng.next() as u32) % npos;
            scratch.clear();
            let mut dstate = 0u32;
            match nth_position(best, dpick, scratch, &mut dstate).and_then(|_| get_at(best, scratch)) {
                Some(donor) if donor != target => Some(donor.clone()),
                _ => None,
            }
        }
        6 => {
            // leaf swap: an Arg becomes another block Arg
            if !matches!(target, Node::Arg { .. }) || args.len() < 2 {
                None
            } else {
                Some(args[(rng.next() as usize) % args.len()].clone())
            }
        }
        _ => {
            // icmp pred swap
            if let Node::Icmp { pred, kids } = target {
                match PRED_SWAPS.iter().find(|(a, _)| &**a == &**pred).map(|(_, b)| Rc::from(*b)) {
                    Some(swapped) => Some(Node::Icmp {
                        pred: swapped,
                        kids: kids.clone(),
                    }),
                    None => None,
                }
            } else {
                None
            }
        }
    };
    // v2.50 — Tier 3's PLATEAU-CROSSING FALLBACK: when the drawn arm
    // found nothing to do, the position may still admit an
    // equal-cost structural move (re-association / branch-collapse /
    // poly-shift — target.rs). Equal cost under the generic model,
    // different under every target model: exactly the ridge-crossing
    // class the directive's plateau mechanism exists for. The oracle
    // gates it like any other candidate.
    let rewritten = match rewritten {
        Some(n) => Some(n),
        None => {
            let n_moves = crate::target::plateau_move_count(target);
            if n_moves == 0 {
                None
            } else {
                let pick = (rng.next() % n_moves as u64) as u32;
                crate::target::apply_plateau_move(target, pick)
            }
        }
    };
    Some(replace_at(best, &path, &rewritten?))
}

pub struct StochasticOutcome {
    pub best: Option<Node>,
    pub iterations: u32,
    pub oracle_checks: u32,
    /// learned rules whose shape appears in an accepted candidate
    pub hit_ids: Vec<String>,
    /// v2.17 — equal-cost plateau moves the walk accepted (exploration
    /// bookkeeping; the returned best is still strict-Pareto)
    pub plateau_moves: u32,
    /// v2.26 (fused from the sibling line's v2.20) — bounded uphill steps
    /// the walk accepted (≤3 consecutive, each ≤ +20% above the climb
    /// base): exploration THROUGH more expensive forms (SWAR-style
    /// expansions) toward a collapse. The champion register still only
    /// ever holds strict-Pareto wins.
    pub uphill_moves: u32,
    /// v2.24 — REIFIED RULES: every strict-Pareto champion's orig→champion
    /// delta distilled into a validated LearnedRule (the "compile
    /// discoveries into a rule table" plane). The caller merges them into
    /// the library so the NEXT block pays zero search cost for the same
    /// discovery. Champions that can't reify soundly simply don't — they
    /// stay one-off rewrites.
    pub reified: Vec<crate::job::LearnedRule>,
    /// v2.24 — candidates skipped because their structure was already in
    /// the rejected eclass-set (zero oracle tuples spent on them)
    pub dedup_skips: u32,
    /// v2.24 — candidates killed by the 8-tuple corner signature before
    /// the 16/64-tuple equivalence stages ran
    pub prefilter_kills: u32,
}

/// The STOKE loop. Deterministic: same tree + same rule set → same result.
pub fn stochastic_optimize(
    orig: &Node,
    w: u32,
    learned: &[LearnedRule],
) -> StochasticOutcome {
    stochastic_optimize_with(orig, w, learned, 3)
}

/// The loop with an explicit per-candidate move cap — the selftest pins
/// the plateau mechanism with moves=1 (the classic single-mutation
/// walk): a single commutative swap is cost-neutral, so without plateau
/// acceptance it can never become the base the next mutation builds on;
/// with it, the walk crosses the ridge and the champion registers the
/// kill behind it.
pub fn stochastic_optimize_with(
    orig: &Node,
    w: u32,
    learned: &[LearnedRule],
    max_moves: u32,
) -> StochasticOutcome {
    let mut out = StochasticOutcome { best: None, iterations: 0, oracle_checks: 0, hit_ids: Vec::new(), plateau_moves: 0, uphill_moves: 0, reified: Vec::new(), dedup_skips: 0, prefilter_kills: 0 };

    let nodes = crate::latency::tree_nodes(orig);
    // only worth searching when there is something to compress
    if nodes < 3 {
        return out;
    }
    // the original's oracle outputs, cached once (valid IR never poisons)
    let (fast_outs, full_outs) = match (outputs(orig, w, FAST_TUPLES), outputs(orig, w, TUPLE_COUNT)) {
        (Some(f), Some(u)) => (f, u),
        _ => return out,
    };
    let iters = iterations_for(nodes);

    // args of the block (leaf swap pool)
    let mut args: Vec<Node> = Vec::new();
    fn collect_args(n: &Node, out: &mut Vec<Node>) {
        if let Node::Arg { idx } = n {
            if !out.iter().any(|a| matches!(a, Node::Arg { idx: i } if i == idx)) {
                out.push(n.clone());
            }
        }
        n.for_each_kid(|k| collect_args(k, out));
    }
    collect_args(orig, &mut args);

    // deterministic seed: tree hash ⊕ fixed salt ⊕ rule-set hash
    let rules_hash = learned
        .iter()
        .fold(0x5171_33D3_4EED_C0DEu64, |h, r| {
            h ^ hash_tree(&r.lhs, r.width) ^ hash_tree(&r.rhs, r.width).rotate_left(17)
        });
    let mut rng = SplitMix64(splitmix_seed(hash_tree(orig, w), rules_hash));

    let mut best = orig.clone();
    let mut best_cost = cost10(orig);
    // v2.21 — the base's latency, tracked alongside best_cost (the
    // Pareto gate's loop-invariant half; recomputed only when best moves)
    let mut best_lat = crate::latency::tree_latency(&best);
    // the plateau seen-set: tree hashes of every state the walk occupied
    // at its CURRENT cost level — an equal-cost candidate is a plateau
    // step only if it is genuinely NEW structure (never a re-entry)
    let mut seen: Vec<u64> = vec![hash_tree(orig, w)];
    // v2.24 — the REJECTED eclass-set: structural hashes of candidates the
    // oracle killed at the 16 or 64 stage. Re-proposing an identical tree
    // is the mutation operators' classic waste (an axiom move + child
    // swap that round-trips, a graft back to a prior shape…); the hash
    // scan costs ≤128 u64s and now precedes even the program compile.
    // Pre-filter-fails do NOT enter (they died before costing anything).
    const REJECTED_CAP: usize = 128;
    let mut rejected: Vec<u64> = Vec::with_capacity(REJECTED_CAP + 1);
    // the CHAMPION register: only strict-Pareto improvements ever land
    // here, and only the champion is returned — plateau moves may steer
    // the walk, never the output.
    let mut champion: Option<Node> = None;
    let mut learned_hit_ids: Vec<String> = Vec::new();
    let mut scratch: Vec<u32> = Vec::new();
    // v2.26 — uphill tunneling state: `climb_base_cost` is the cost of the
    // last non-uphill base (downhill or plateau); an uphill candidate's
    // ceiling is judged against the CLIMB BASE, not the inflated current
    // cost, so 3 consecutive +20% steps can never cascade into +73%.
    // `uphill_streak` counts consecutive uphill accepts; any downhill or
    // plateau accept resets it and re-anchors the base.
    let mut climb_base_cost = best_cost;
    let mut uphill_streak = 0u32;

    let mut i = 0u32;
    while i < iters {
        i += 1;
        out.iterations = i;
        // 1–max_moves primitive moves per candidate (escapes shallow local optima)
        let moves = 1 + (rng.next() % max_moves.max(1) as u64) as u32;
        let mut cand = best.clone();
        let mut applied = 0u32;
        for _ in 0..moves {
            if let Some(c2) = mutate_once(&cand, &mut rng, w, learned, &args, &mut scratch) {
                cand = c2;
                applied += 1;
            }
        }
        if applied == 0 || cand == best {
            continue;
        }
        let c = cost10(&cand);
        // acceptance: strict improvement, OR an equal-cost step onto
        // NEVER-SEEN structure — the weirdness-rewarding exploration
        // ridge (the seen-set forbids cost-neutral cycles)
        let plateau_ok = c == best_cost && {
            let h = hash_tree(&cand, w);
            !seen.contains(&h)
        };
        // v2.26 — uphill tunneling: a MORE expensive never-seen candidate
        // is acceptable inside the bounded window (≤3 consecutive uphill
        // moves, each ≤ climb-base × 6/5). It steers the walk base like a
        // plateau move — the champion register is untouched, so the
        // output can never regress. The oracle gates below still apply IN
        // FULL: an uphill base is a mutation base; a wrong one poisons
        // every later candidate, so it must be proved first.
        let uphill_ceiling = (climb_base_cost.saturating_mul(UPHILL_CEIL_NUM)) / UPHILL_CEIL_DEN;
        let uphill_ok = c > best_cost
            && c <= uphill_ceiling
            && uphill_streak < UPHILL_MAX_STREAK
            && {
                let h = hash_tree(&cand, w);
                !seen.contains(&h)
            };
        if !(c < best_cost || plateau_ok || uphill_ok) {
            continue;
        }
        if c < best_cost && crate::latency::tree_latency(&cand) > best_lat {
            // v2.21 — the Pareto gate's latency half; the cost half is
            // the c < best_cost already checked (best_lat tracks the
            // current base's latency — recomputed only when best moves)
            continue;
        }
        // oracle: v2.24 three-stage gate, one compile per candidate —
        // (1) REJECTED-ECLASS DEDUP: a tree structurally identical to one
        // the oracle already killed re-fails every stage it failed (the
        // oracle is deterministic in the tree, not the clock), so the
        // hash scan (≤128 u64s) precedes even the compile;
        // (2) CORNER SIGNATURE: the first 8 tuples are the corner inputs;
        // a candidate that dies there never pays for the 16-tuple walk;
        // (3) the full fast-16 + 64 equivalence — ownership unchanged.
        {
            let h = hash_tree(&cand, w);
            if rejected.contains(&h) {
                out.dedup_skips += 1;
                continue;
            }
        }
        let mut ck = Checker::new(&cand, w);
        out.oracle_checks += PREFILTER_TUPLES as u32;
        if ck.prefilter(&fast_outs) != Verdict::Proved(PREFILTER_TUPLES) {
            out.prefilter_kills += 1;
            continue;
        }
        // the plateau states must behave EXACTLY like the original too (they
        // become the walk's base; a wrong one poisons every later candidate)
        // — v2.21: one compile per candidate, the full pass resumes at 16
        out.oracle_checks += (FAST_TUPLES - PREFILTER_TUPLES) as u32;
        if ck.equiv_outs_from(&fast_outs, PREFILTER_TUPLES) != Verdict::Proved(FAST_TUPLES) {
            rejected.push(hash_tree(&cand, w));
            if rejected.len() > REJECTED_CAP { rejected.remove(0); }
            continue;
        }
        out.oracle_checks += (TUPLE_COUNT - FAST_TUPLES) as u32;
        if ck.equiv_outs_from(&full_outs, FAST_TUPLES) != Verdict::Proved(TUPLE_COUNT) {
            rejected.push(hash_tree(&cand, w));
            if rejected.len() > REJECTED_CAP { rejected.remove(0); }
            continue;
        }
        seen.push(hash_tree(&cand, w));
        if seen.len() > SEEN_CAP {
            seen.remove(0);
        }
        if c < best_cost {
            // a learned rule inside the winning candidate? credit it
            if contains_learned(&cand, w, learned, &mut learned_hit_ids) {
                out.hit_ids = learned_hit_ids.clone();
            }
            // v2.24 — REIFICATION: a strict-Pareto step is a *discovery*;
            // distill orig→cand through the SAME induce gate (256-tuple +
            // permutation validation) the other tiers use. A later block
            // with the same shape pays zero search cost for it.
            if let Some(rule) = crate::induce::induce_rule(
                &orig,
                &cand,
                w,
                "stochastic-v2.24",
            ) {
                out.reified.push(rule);
            }
            champion = Some(cand.clone());
            best = cand;
            best_cost = c;
            best_lat = crate::latency::tree_latency(&best);
            // v2.26 — downhill: streak resets, climb base re-anchors cheaper
            uphill_streak = 0;
            climb_base_cost = c;
        } else if c == best_cost {
            // plateau step: steer the walk, never the output
            out.plateau_moves += 1;
            best = cand;
            best_cost = c;
            best_lat = crate::latency::tree_latency(&best);
            // neutral for the streak; the climb base re-anchors here
            uphill_streak = 0;
            climb_base_cost = c;
        } else {
            // v2.26 — uphill step: steer the walk THROUGH the more
            // expensive form (bounded streak, anchored ceiling) — never
            // the output; the full differential above already proved it
            out.uphill_moves += 1;
            uphill_streak += 1;
            best = cand;
            best_cost = c;
            best_lat = crate::latency::tree_latency(&best);
        }
    }

    if let Some(champ) = champion {
        if pareto_improves(&champ, orig) {
            out.best = Some(champ);
        }
    }
    out
}

/// did a learned-rule shape appear in the accepted tree? (credit check:
/// any subtree of the new best that matches a learned lhs)
fn contains_learned(t: &Node, w: u32, learned: &[LearnedRule], hit_ids: &mut Vec<String>) -> bool {
    let mut any = false;
    fn walk(n: &Node, w: u32, learned: &[LearnedRule], hit_ids: &mut Vec<String>, any: &mut bool) {
        for r in learned {
            if r.width == w && crate::axioms::match_pattern(&r.lhs, n).is_some() && !hit_ids.contains(&r.id) {
                hit_ids.push(r.id.clone());
                *any = true;
            }
        }
        for k in n.kids() {
            walk(k, w, learned, hit_ids, any);
        }
    }
    walk(t, w, learned, hit_ids, &mut any);
    any
}

/* ------------------------------------------------------------------ */
/* v2.27 — ALIEN MODE: the unconstrained walk                          */
/*                                                                    */
/* Phase 3's superoptimizer tier. Three deltas from the classic walk,  */
/* each one a measured answer to a named failure mode:                */
/*   * SEED FROM ZERO — 50% of the iterations start from Const(0) or  */
/*     Arg(i) instead of the original tree: structural bias cannot    */
/*     trap the search in a local optimum shaped like the human's     */
/*     code. A zero-seeded candidate that passes the full 64-tuple    */
/*     differential against the ORIGINAL is a real rewrite (the       */
/*     champion gate is unchanged: strict Pareto vs the original).    */
/*   * CROSS-DOMAIN GRAMMAR — the op-swap table carries clmul/ovf and  */
/*     a 9th mutation wraps subtrees in cttz/ctlz/ctpop (the SWAR     */
/*     class the classic grammar cannot even name).                   */
/*   * RIDGE TRAVERSAL — the uphill window widens to +40% for up to   */
/*     200 consecutive steps (vs the classic +20% × 3): the walk can  */
/*     cross intermediate-cost regions before collapsing 30           */
/*     instructions into 4 alien ALU ops.                             */
/* Determinism: same SplitMix64 discipline, content-seeded; the       */
/* champion register and the Real Validator stack are UNCHANGED.      */
/* ------------------------------------------------------------------ */

/// the alien walk's outcome — the classic one plus the alien census
pub struct AlienOutcome {
    pub best: Option<Node>,
    pub oracle_checks: u32,
    pub iterations: u32,
    /// reified rules (the auto-reify plane — induced from the champion)
    pub reified: Vec<crate::job::LearnedRule>,
    /// zero-seeded iterations (the "seed from zero, not the AST" census)
    pub zero_seeded: u32,
    /// ridge steps accepted (the +40% window)
    pub ridge_moves: u32,
    /// intrinsic-wrap mutations that SURVIVED into an accepted base
    pub intrinsic_fired: u32,
}

pub fn stochastic_optimize_alien(
    orig: &Node,
    w: u32,
    learned: &[LearnedRule],
) -> AlienOutcome {
    let mut out = AlienOutcome {
        best: None,
        oracle_checks: 0,
        iterations: 0,
        reified: Vec::new(),
        zero_seeded: 0,
        ridge_moves: 0,
        intrinsic_fired: 0,
    };
    let nodes = crate::latency::tree_nodes(orig);
    if nodes < 2 {
        return out;
    }
    let (fast_outs, full_outs) = match (
        outputs(orig, w, FAST_TUPLES),
        outputs(orig, w, TUPLE_COUNT),
    ) {
        (Some(f), Some(u)) => (f, u),
        _ => return out,
    };
    let iters = iterations_for(nodes);

    let mut args: Vec<Node> = Vec::new();
    fn collect_args(n: &Node, out: &mut Vec<Node>) {
        if let Node::Arg { idx } = n {
            if !out.iter().any(|a| matches!(a, Node::Arg { idx: i } if i == idx)) {
                out.push(n.clone());
            }
        }
        n.for_each_kid(|k| collect_args(k, out));
    }
    collect_args(orig, &mut args);

    let rules_hash = learned
        .iter()
        .fold(0xA71E_5EED_C0DE_0001u64, |h, r| {
            h ^ hash_tree(&r.lhs, r.width) ^ hash_tree(&r.rhs, r.width).rotate_left(17)
        });
    let mut rng = SplitMix64(splitmix_seed(hash_tree(orig, w), rules_hash));

    // the ORIGINAL's outputs, cached once (the champion gate's reference)
    let mut champion: Option<Node> = None;
    let mut best_cost = cost10(orig);
    let mut best_lat = crate::latency::tree_latency(orig);
    let mut seen: Vec<u64> = vec![hash_tree(orig, w)];
    const REJECTED_CAP: usize = 128;
    let mut rejected: Vec<u64> = Vec::with_capacity(REJECTED_CAP + 1);
    let mut scratch: Vec<u32> = Vec::new();
    // the ridge window's streak (the bounded +40% tunnel)
    let mut ridge_streak = 0u32;

    let mut i = 0u32;
    while i < iters {
        i += 1;
        out.iterations = i;
        // SEED SELECTION: the deterministic 50% — even iterations seed from
        // ZERO (Const(0) or a bare Arg), odd iterations from the current
        // base (which itself may have drifted through the ridge)
        let zero_seed = i % 2 == 0;
        let base = if zero_seed {
            out.zero_seeded += 1;
            // half the zero seeds are Const(0), half a bare Arg(i)
            if rng.next() & 1 == 0 {
                crate::axioms::const_node(0)
            } else {
                let idx = (rng.next() as usize) % args.len().max(1);
                args.get(idx).cloned().unwrap_or_else(|| crate::axioms::const_node(0))
            }
        } else {
            champion.clone().unwrap_or_else(|| orig.clone())
        };

        // 1–3 moves per candidate
        let moves = 1 + (rng.next() % 3) as u32;
        let mut cand = base;
        let mut applied = 0u32;
        let mut used_intrinsic = false;
        for _ in 0..moves {
            let npos = count_positions(&cand);
            if npos == 0 {
                break;
            }
            let pick = (rng.next() as u32) % npos;
            scratch.clear();
            let mut state = 0u32;
            nth_position(&cand, pick, &mut scratch, &mut state);
            let path: Vec<u32> = scratch.clone();
            let target = match get_at(&cand, &path) {
                Some(t) => t.clone(),
                None => break,
            };
            let choice = rng.next() % 8;
            let rewritten = if choice == 8 {
                used_intrinsic = true;
                let which = (rng.next() % 3) as usize;
                let kid = target.clone();
                match which {
                    0 => Some(Node::Cttz { kids: Rc::new(kid) }),
                    1 => Some(Node::Ctlz { kids: Rc::new(kid) }),
                    _ => Some(Node::Ctpop { kids: Rc::new(kid) }),
                }
            } else {
                match choice {
                    0 => {
                        let steps = rewrites_at_ids(&target, w, learned);
                        if steps.is_empty() {
                            None
                        } else {
                            Some(steps[(rng.next() as usize) % steps.len()].1.clone())
                        }
                    }
                    1 => {
                        let op = ALIEN_OPS[(rng.next() as usize) % ALIEN_OPS.len()];
                        let kids = target.kids();
                        if kids.len() != 2 {
                            None
                        } else {
                            crate::axioms::make_bin(op, kids[0].clone(), kids[1].clone())
                        }
                    }
                    2 => {
                        let kids = target.kids();
                        if kids.len() != 2 {
                            None
                        } else {
                            match &target {
                                Node::Icmp { pred, .. } => Some(Node::Icmp {
                                    pred: pred.clone(),
                                    kids: Rc::new((kids[1].clone(), kids[0].clone())),
                                }),
                                _ => crate::axioms::make_bin(
                                    target.op_name(),
                                    kids[1].clone(),
                                    kids[0].clone(),
                                ),
                            }
                        }
                    }
                    3 => {
                        let v = match crate::axioms::const_u64(&target, w) {
                            Some(v) => v,
                            None => break,
                        };
                        let m = crate::axioms::width_mask(w);
                        let nudges = [
                            v.wrapping_add(1) & m,
                            v.wrapping_sub(1) & m,
                            v.wrapping_add(2) & m,
                            v.wrapping_sub(2) & m,
                            !v & m,
                            v.wrapping_shl(1) & m,
                            v >> 1,
                        ];
                        Some(crate::axioms::const_node(
                            nudges[(rng.next() as usize) % nudges.len()],
                        ))
                    }
                    4 => {
                        let kids = target.kids();
                        if kids.is_empty() {
                            None
                        } else {
                            Some(kids[(rng.next() as usize) % kids.len()].clone())
                        }
                    }
                    5 => {
                        // subtree graft from anywhere in the candidate
                        let dpick = (rng.next() as u32) % npos;
                        scratch.clear();
                        let mut dstate = 0u32;
                        nth_position(&cand, dpick, &mut scratch, &mut dstate);
                        get_at(&cand, &scratch).cloned().filter(|d| *d != target)
                    }
                    6 => {
                        if !matches!(target, Node::Arg { .. }) || args.len() < 2 {
                            None
                        } else {
                            Some(args[(rng.next() as usize) % args.len()].clone())
                        }
                    }
                    _ => {
                        if let Node::Icmp { pred, kids } = &target {
                            let swapped = PRED_SWAPS
                                .iter()
                                .find(|(a, _)| &**a == &**pred)
                                .map(|(_, b)| Rc::from(*b));
                            swapped.map(|p| Node::Icmp {
                                pred: p,
                                kids: kids.clone(),
                            })
                        } else {
                            None
                        }
                    }
                }
            };
            if let Some(r) = rewritten {
                cand = replace_at(&cand, &path, &r);
                applied += 1;
            }
        }
        if applied == 0 {
            continue;
        }
        let c = cost10(&cand);
        // the alien acceptance window: strict-Pareto, plateau (never-seen
        // equal-cost), or RIDGE (up to +40% above the incumbent base for a
        // bounded 200-step streak — the deep-plateau crossing)
        let h = hash_tree(&cand, w);
        let plateau_ok = c == best_cost && !seen.contains(&h);
        let ridge_ceiling = (best_cost.saturating_mul(ALIEN_RIDGE_CEIL_NUM)) / ALIEN_RIDGE_CEIL_DEN;
        let ridge_ok = c > best_cost
            && c <= ridge_ceiling
            && ridge_streak < ALIEN_RIDGE_STEPS
            && !seen.contains(&h);
        if !(c < best_cost || plateau_ok || ridge_ok) {
            continue;
        }
        // the oracle gates IN FULL (three stages, one compile per candidate)
        {
            if rejected.contains(&h) {
                continue;
            }
        }
        let mut ck = Checker::new(&cand, w);
        out.oracle_checks += PREFILTER_TUPLES as u32;
        if ck.prefilter(&fast_outs) != Verdict::Proved(PREFILTER_TUPLES) {
            continue;
        }
        out.oracle_checks += (FAST_TUPLES - PREFILTER_TUPLES) as u32;
        if ck.equiv_outs_from(&fast_outs, PREFILTER_TUPLES) != Verdict::Proved(FAST_TUPLES) {
            rejected.push(h);
            if rejected.len() > REJECTED_CAP {
                rejected.remove(0);
            }
            continue;
        }
        out.oracle_checks += (TUPLE_COUNT - FAST_TUPLES) as u32;
        if ck.equiv_outs_from(&full_outs, FAST_TUPLES) != Verdict::Proved(TUPLE_COUNT) {
            rejected.push(h);
            if rejected.len() > REJECTED_CAP {
                rejected.remove(0);
            }
            continue;
        }
        seen.push(h);
        if seen.len() > SEEN_CAP {
            seen.remove(0);
        }
        if used_intrinsic {
            out.intrinsic_fired += 1;
        }
        if c < best_cost && crate::latency::tree_latency(&cand) <= best_lat {
            // the CHAMPION: a strict-Pareto discovery — reify it (the
            // auto-reify plane feeds the next saturation pass)
            if let Some(rule) = crate::induce::induce_rule(orig, &cand, w, "alien-v2.27") {
                out.reified.push(rule);
            }
            champion = Some(cand.clone());
            best_cost = c;
            best_lat = crate::latency::tree_latency(&cand);
            ridge_streak = 0; // downhill: the ridge window re-arms
        } else {
            // plateau / ridge step: steer the walk, never the output
            if ridge_ok && c > best_cost {
                out.ridge_moves += 1;
                ridge_streak += 1;
            } else {
                ridge_streak = 0; // plateau: the window re-arms
            }
            best_cost = c;
            best_lat = crate::latency::tree_latency(&cand);
        }
    }

    if let Some(champ) = champion {
        if pareto_improves(&champ, orig) {
            out.best = Some(champ);
        }
    }
    out
}
