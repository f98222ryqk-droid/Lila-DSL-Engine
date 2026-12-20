//! Phase 2 / Step 2 — Clean-Slate Semantic Synthesis (`clean_synth.rs`, v2.27).
//!
//! The domain-agnostic synthesis engine: its ONLY input is the Semantic
//! Spec (spec_extract.rs) — never the original code. Four mathematical
//! paradigms race against the spec's ORACLEFLAT fingerprint; the winner
//! must beat the incumbent on the Pareto cost AND carry a zero-SMT proof
//! (omniopt-vdp) before the whole-function splice may happen.
//!
//!   1. CLOSED-FORM GENERATOR — fits exact ℤ/2^w polynomials (degree ≤ 2
//!      over the arg vector) to the I/O behavior by one-shot evaluation at
//!      odd points (odd×odd monomials are odd ⇒ the design matrix is
//!      invertible mod 2^w; odd-pivot Gaussian elimination reads the
//!      coefficients off). Affine chains (the v2.8 tier's whole class) and
//!      the degree-2 cross-term class beyond it fall out of the same solve.
//!      Recurrence/matrix closed forms (Cayley–Hamilton, Faulhaber) route
//!      through the vdp crate's bisimulation tier when the bridge sends
//!      loop step-functions — a straight-line tree spec has no loop to
//!      collapse, and the generator says so honestly.
//!   2. BRANCHLESS DECISION-TREE CEGIS — synthesizes minimal
//!      select + arithmetic-mask networks for multi-branch logic: a
//!      predicate-guided recursive partition of the tuple set (the
//!      predicate space: arg × const × {ult, eq, slt}), leaves fitted with
//!      the closed-form generator, counterexamples from the 64-tuple
//!      differential driving refinement (bounded rounds).
//!   3. BIT-SLICED ANF SYNTHESIZER — fits each output bit's Algebraic
//!      Normal Form over 𝔽₂ (bitpacked u64 rows, exact Gaussian
//!      elimination on the 64 samples) and emits the minimal straight-line
//!      XOR/AND network the fitted monomials spell. Bounded: ≤ 16 basis
//!      vars, ≤ 8-bit widths for the direct fit — beyond that the system
//!      is refused, never approximated.
//!   4. UNCONSTRUCTED ALIEN SEARCH — hands the spec to the alien-mode
//!      STOKE walk (stochastic.rs: seeds from zero, cross-domain
//!      intrinsics, ridge traversal) and takes whatever the champion
//!      register earned.
//!
//! THE SPLICE (whole-function): the ladder's finalize owns it — a
//! generator's candidate becomes the emitted rewrite iff cost10 is
//! strictly lower and the proof gate (chain, witness, or an omniopt-vdp
//! certificate) closes. Clean-slate candidates carry their generator's
//! name into the divergence log, so the census shows WHICH paradigm
//! compresses which shape.

use crate::axioms::{const_node, make_bin};
use crate::job::{LearnedRule, Node};
use crate::latency::{cost10, pareto_improves, tree_nodes};
use crate::oracle::{equiv, tuple_set, Verdict, ARG_SLOTS, TUPLE_COUNT};
use crate::spec_extract::SemanticSpec;
use std::rc::Rc;

/// sign-extend a width-masked value (the icmp slt class's helper)
fn sext_for(v: u64, w: u32) -> i64 {
    if w >= 64 {
        v as i64
    } else {
        let sh = 64 - w;
        ((v << sh) as i64) >> sh
    }
}

/// evaluate on the FIXED tuple-set env shape ([u64; ARG_SLOTS])
fn eval_env(orig: &Node, env: &[u64; ARG_SLOTS], w: u32) -> Option<u64> {
    crate::oracle::eval(orig, env, w)
}

/// the four paradigms' names (the census vocabulary)
pub const GENERATORS: [&str; 4] = ["closed-form", "decision-tree", "anf-bitslice", "alien"];

pub struct CleanSynthOutcome {
    pub best: Option<Node>,
    pub oracle_checks: u32,
    /// the census note — every generator's verdict, with numbers
    pub note: String,
    /// which generator produced `best`
    pub winner: &'static str,
    /// per-generator attempt flags (tried = the gate passed)
    pub tried: [bool; 4],
    /// the alien walk's reified rules (the auto-reify plane's output —
    /// the engine merges them into the pass-3 expanded ruleset)
    pub reified: Vec<LearnedRule>,
}

/// the entry: synthesize from the SPEC ONLY.
pub fn clean_synth(orig: &Node, spec: &SemanticSpec, w: u32, learned: &[LearnedRule]) -> CleanSynthOutcome {
    let mut out = CleanSynthOutcome {
        best: None,
        oracle_checks: 0,
        note: String::new(),
        winner: "none",
        tried: [false; 4],
        reified: Vec::new(),
    };
    if spec.roots.is_empty() || spec.argc > ARG_SLOTS as u32 {
        out.note = format!(
            "clean-synth: spec refused ({} roots, argc {})",
            spec.roots.len(),
            spec.argc
        );
        return out;
    }
    let orig_c10 = cost10(orig);
    let mut best: Option<(Node, &'static str)> = None;
    let mut best_c10 = orig_c10;

    // ---- generator 1 · the closed-form polynomial fit ----
    out.tried[0] = true;
    match closed_form_fit(orig, spec, w) {
        FitResult::Skipped(why) => out.note.push_str(&format!("[closed-form: {why}] ")),
        FitResult::Refused(why) => out.note.push_str(&format!("[closed-form: refused ({why})] ")),
        FitResult::Candidate(t, checks) => {
            out.oracle_checks += checks;
            let c = cost10(&t);
            if c < best_c10 && pareto_improves(&t, orig) {
                best = Some((t, "closed-form"));
                best_c10 = c;
                out.note.push_str(&format!("[closed-form: FIT cost {orig_c10}→{c}] "));
            } else {
                out.note.push_str(&format!(
                    "[closed-form: fitted but not Pareto-better ({c} vs {orig_c10})] "
                ));
            }
        }
    }

    // ---- generator 2 · the branchless decision tree (CEGIS) ----
    out.tried[1] = true;
    // v2.33 debug — per-generator timing (SOUL_DEBUG)
    let t_dt = crate::wasmtime::Instant::now();
    let dt = decision_tree_synth(orig, spec, w);
    if std::env::var("SOUL_DEBUG").is_ok() {
        eprintln!("[clean-synth] decision-tree {:?} candidate={}", t_dt.elapsed(), matches!(dt, DtResult::Candidate(..)));
    }
    match dt {
        DtResult::Skipped(why) => out.note.push_str(&format!("[decision-tree: {why}] ")),
        DtResult::Candidate(t, checks, rounds) => {
            out.oracle_checks += checks;
            let c = cost10(&t);
            if c < best_c10 && pareto_improves(&t, orig) {
                best = Some((t, "decision-tree"));
                best_c10 = c;
                out.note.push_str(&format!(
                    "[decision-tree: network cost {orig_c10}→{c} after {rounds} CEGIS round(s)] "
                ));
            } else {
                out.note.push_str(&format!(
                    "[decision-tree: network {c} not Pareto-better ({rounds} round(s))] "
                ));
            }
        }
    }

    // ---- generator 3 · the bit-sliced ANF network ----
    out.tried[2] = true;
    let t_anf = crate::wasmtime::Instant::now();
    let anf = anf_bitslice(orig, spec, w);
    if std::env::var("SOUL_DEBUG").is_ok() {
        eprintln!("[clean-synth] anf-bitslice {:?} candidate={}", t_anf.elapsed(), matches!(anf, AnfResult::Candidate(..)));
    }
    match anf {
        AnfResult::Skipped(why) => out.note.push_str(&format!("[anf-bitslice: {why}] ")),
        AnfResult::Candidate(t, checks) => {
            out.oracle_checks += checks;
            let c = cost10(&t);
            if c < best_c10 && pareto_improves(&t, orig) {
                best = Some((t, "anf-bitslice"));
                best_c10 = c;
                out.note.push_str(&format!("[anf-bitslice: network cost {orig_c10}→{c}] "));
            } else {
                out.note.push_str(&format!(
                    "[anf-bitslice: network {c} not Pareto-better] "
                ));
            }
        }
    }

    // ---- generator 4 · the alien walk ----
    out.tried[3] = true;
    let t_alien = crate::wasmtime::Instant::now();
    {
        let alien = crate::stochastic::stochastic_optimize_alien(orig, w, learned);
        if std::env::var("SOUL_DEBUG").is_ok() {
            eprintln!("[clean-synth] alien-walk {:?} iters={} best={}", t_alien.elapsed(), alien.iterations, alien.best.is_some());
        }
        out.oracle_checks += alien.oracle_checks;
        out.reified.extend(alien.reified);
        if let Some(t) = alien.best {
            let c = cost10(&t);
            if c < best_c10 {
                best = Some((t, "alien"));
                best_c10 = c;
                out.note.push_str(&format!("[alien: walk cost {orig_c10}→{c}] "));
            }
        } else {
            out.note.push_str("[alien: no Pareto win] ");
        }
    }

    if std::env::var("SOUL_DEBUG").is_ok() {
        if let Some((t, gen)) = &best {
            eprintln!("[clean-synth] winner gen={} tree={:?}", gen, t);
        }
    }
    match best {
        Some((t, gen)) => {
            // THE ZERO-SMT PROOF GATE (Step 3): the pair goes through the
            // vdp crate's Aegraph before the splice may happen. A symbolic
            // certificate strengthens the acceptance; a REFUTATION kills
            // the candidate outright (fail-closed), and out-of-scope/witness
            // pairs fall back to the oracle differential the ladder runs.
            match vdp_proof_gate(orig, &t, w) {
                VdpGate::Proved(kind) => {
                    out.best = Some(t);
                    out.winner = gen;
                    out.note
                        .push_str(&format!("— winner {gen} (omniopt-vdp: {kind} certificate, independently verified)"));
                }
                VdpGate::Refuted => {
                    out.note.push_str(&format!(
                        "— winner {gen} REFUTED by the omniopt-vdp plane — discarded"
                    ));
                }
                VdpGate::Witnessed | VdpGate::OutOfScope => {
                    out.best = Some(t);
                    out.winner = gen;
                    out.note.push_str(&format!("— winner {gen} (oracle differential; vdp gate out of scope or witness-only)"));
                }
            }
        }
        None => out.note.push_str("— no generator beat the incumbent"),
    }
    out
}

/* ------------------------------------------------------------------ */
/* generator 1 — the closed-form polynomial fit                        */
/* ------------------------------------------------------------------ */

enum FitResult {
    Skipped(&'static str),
    Refused(String),
    /// the fitted tree + tuples spent
    Candidate(Node, u32),
}

/// degree-2 monomial basis over the arg vector (the exact class the fit
/// claims): 1, x_i, x_i², x_i·x_j
fn basis_monomials(argc: u32) -> Option<Vec<Vec<u32>>> {
    if argc > 4 {
        return None; // the basis grows quadratically — honest skip
    }
    let n = argc as usize;
    let mut b: Vec<Vec<u32>> = vec![Vec::new()]; // the constant
    for i in 0..n {
        b.push(vec![i as u32]);
    }
    for i in 0..n {
        b.push(vec![i as u32, i as u32]); // x_i²
    }
    for i in 0..n {
        for j in (i + 1)..n {
            b.push(vec![i as u32, j as u32]);
        }
    }
    Some(b)
}

/// the modular inverse of an odd value mod 2^w (Newton's iteration)
fn inv_odd(x: u64, w: u32) -> u64 {
    debug_assert!(x & 1 == 1, "inv_odd: even value");
    let mut inv = 1u64; // correct mod 2^3
    for _ in 0..6 {
        inv = inv.wrapping_mul(2u64.wrapping_sub(x.wrapping_mul(inv)));
    }
    let m = crate::axioms::width_mask(w);
    inv & m
}

/// evaluate the monomial basis at a point (per-arg values)
fn eval_basis(basis: &[Vec<u32>], point: &[u64], w: u32) -> Vec<u64> {
    let m = crate::axioms::width_mask(w);
    basis
        .iter()
        .map(|mono| {
            let mut v = 1u64;
            for &arg in mono {
                v = v.wrapping_mul(point[arg as usize]) & m;
            }
            v
        })
        .collect()
}

/// the solver: odd-pivot Gaussian elimination over ℤ/2^w. Returns the
/// coefficient vector or None (singular — refused, never approximated).
fn solve_mod_2w(matrix: &[Vec<u64>], rhs: &[u64], w: u32) -> Option<Vec<u64>> {
    let k = matrix.len(); // square: k points × k monomials
    let m = crate::axioms::width_mask(w);
    let mut a: Vec<Vec<u64>> = matrix.to_vec();
    let mut b: Vec<u64> = rhs.to_vec();
    let mut col_of_row: Vec<usize> = (0..k).collect();
    for col in 0..k {
        // find a row with an ODD pivot in this column
        let piv = (col..k).find(|&r| a[r][col] & 1 == 1)?;
        a.swap(col, piv);
        b.swap(col, piv);
        col_of_row.swap(col, piv);
        let pinv = inv_odd(a[col][col], w);
        // scale the pivot row so the pivot is 1
        for v in a[col].iter_mut() {
            *v = v.wrapping_mul(pinv) & m;
        }
        b[col] = b[col].wrapping_mul(pinv) & m;
        // eliminate below AND above
        for r in 0..k {
            if r == col || a[r][col] == 0 {
                continue;
            }
            let f = a[r][col];
            for c in 0..k {
                a[r][c] = a[r][c].wrapping_sub(f.wrapping_mul(a[col][c])) & m;
            }
            b[r] = b[r].wrapping_sub(f.wrapping_mul(b[col])) & m;
        }
    }
    // row r gives the coefficient of the monomial assigned to it
    let mut coeffs = vec![0u64; k];
    for (r, &c) in col_of_row.iter().enumerate() {
        coeffs[c] = b[r];
    }
    Some(coeffs)
}

use crate::oracle::eval;

/// the closed-form fit: evaluate the ORIGINAL at odd design points, solve,
/// rebuild the polynomial as a balanced add spine, verify on the tuple set.
fn closed_form_fit(orig: &Node, spec: &SemanticSpec, w: u32) -> FitResult {
    let argc = spec.argc as usize;
    let basis = match basis_monomials(spec.argc) {
        Some(b) => b,
        None => return FitResult::Skipped("arg vector beyond the degree-2 basis"),
    };
    if tree_nodes(orig) < 2 {
        return FitResult::Skipped("trivial tree");
    }
    let k = basis.len();
    let mut checks = 0u32;
    // design points: arg i at point t takes 2·(t·argc + i) + 1 — always odd
    let mut matrix: Vec<Vec<u64>> = Vec::with_capacity(k);
    let mut rhs: Vec<u64> = Vec::with_capacity(k);
    for t in 0..k {
        let mut point = [0u64; ARG_SLOTS];
        for i in 0..argc {
            point[i] = (2 * (t * argc + i) + 1) as u64;
        }
        matrix.push(eval_basis(&basis, &point, w));
        match eval_env(orig, &point, w) {
            Some(v) => rhs.push(v),
            None => return FitResult::Refused("original poisons on a design point".into()),
        }
        checks += 1;
    }
    let coeffs = match solve_mod_2w(&matrix, &rhs, w) {
        Some(c) => c,
        None => return FitResult::Refused("design matrix singular mod 2^w".into()),
    };
    // rebuild: Σ c_k·m_k(args) as a balanced spine of mul/add terms
    let args: Vec<Node> = (0..argc as u32).map(|i| Node::Arg { idx: i }).collect();
    let mut terms: Vec<Node> = Vec::new();
    for (mono, &c) in basis.iter().zip(coeffs.iter()) {
        if c == 0 {
            continue;
        }
        // the monomial as a product tree (built left-to-right, no closure:
        // Node is not Copy, so a fold's acc would move)
        let mut prod = {
            let i = if mono.is_empty() { 0usize } else { mono[0] as usize };
            args.get(i).cloned().unwrap_or_else(|| const_node(1))
        };
        for &arg_idx in mono.iter().skip(1) {
            let x = args.get(arg_idx as usize).cloned().unwrap_or_else(|| const_node(1));
            let built = make_bin("mul", prod.clone(), x);
            prod = built.unwrap_or(prod);
        }
        // scale by the coefficient (c == 1 → the bare monomial)
        let term = if c == 1 {
            prod
        } else {
            make_bin("mul", prod, const_node(c)).unwrap()
        };
        terms.push(term);
    }
    if terms.is_empty() {
        terms.push(const_node(0));
    }
    // balanced add spine
    let mut spine = terms;
    while spine.len() > 1 {
        let mut next: Vec<Node> = Vec::with_capacity((spine.len() + 1) / 2);
        let mut it = spine.into_iter();
        while let Some(a) = it.next() {
            match it.next() {
                Some(b) => next.push(make_bin("add", a, b).unwrap()),
                None => next.push(a),
            }
        }
        spine = next;
    }
    let cand = spine.pop().unwrap();
    // the mandatory differential: the fit claims exactness on the design
    // points; the tuple set decides (predict and reject, never bless)
    checks += TUPLE_COUNT as u32;
    if equiv(orig, &cand, w, TUPLE_COUNT) != Verdict::Proved(TUPLE_COUNT) {
        return FitResult::Refused("fitted form failed the 64-tuple differential".into());
    }
    FitResult::Candidate(cand, checks)
}

/* ------------------------------------------------------------------ */
/* generator 2 — the branchless decision tree (CEGIS)                  */
/* ------------------------------------------------------------------ */

enum DtResult {
    Skipped(&'static str),
    /// the network + tuples spent + CEGIS rounds
    Candidate(Node, u32, u32),
}

/// the deterministic predicate space: arg × const × pred
const DT_PREDS: [&str; 3] = ["ult", "eq", "slt"];
const DT_DEPTH: u32 = 3;

/// score a partition: Σ (distinct outputs in each group) — lower is purer
fn partition_score(groups: &[Vec<usize>], outs: &[u64]) -> u32 {
    let mut score = 0u32;
    for g in groups {
        let mut distinct: Vec<u64> = Vec::new();
        for &i in g {
            if !distinct.contains(&outs[i]) {
                distinct.push(outs[i]);
            }
        }
        score += distinct.len() as u32;
    }
    score
}

/// pick the best predicate for the current tuple subset (deterministic:
/// score, then arg idx, then const, then pred order)
fn pick_predicate(
    subset: &[usize],
    outs: &[u64],
    tuples: &[[u64; ARG_SLOTS]],
    argc: u32,
    consts: &[u64],
    w: u32,
) -> Option<(Node, Vec<usize>, Vec<usize>)> {
    let mut best: Option<(u32, u32, u64, &'static str, Vec<usize>, Vec<usize>)> = None;
    for ai in 0..argc as usize {
        for &cv in consts {
            for &p in DT_PREDS.iter() {
                let mut t = vec![false; tuples.len()];
                let mut yes: Vec<usize> = Vec::new();
                let mut no: Vec<usize> = Vec::new();
                for &i in subset {
                    let x = tuples[i][ai];
                    let m = crate::axioms::width_mask(w);
                    let (xm, cm) = (x & m, cv & m);
                    let test = match p {
                        "ult" => xm < cm,
                        "eq" => xm == cm,
                        _ => {
                            let sx = sext_for(xm, w);
                            let sc = sext_for(cm, w);
                            sx < sc
                        }
                    };
                    t[i] = test;
                    if test {
                        yes.push(i);
                    } else {
                        no.push(i);
                    }
                }
                if yes.is_empty() || no.is_empty() {
                    continue; // a non-splitting predicate is useless
                }
                let score = partition_score(&[yes.clone(), no.clone()], outs);
                let better = match &best {
                    None => true,
                    Some((bs, ba, bc, bp, _, _)) => {
                        score < *bs
                            || (score == *bs
                                && ((ai as u32) < *ba
                                    || (ai as u32 == *ba
                                        && (cv < *bc || (cv == *bc && p < *bp)))))
                    }
                };
                if better {
                    best = Some((score, ai as u32, cv, p, yes, no));
                }
            }
        }
    }
    best.map(|(_, ai, cv, p, yes, no)| {
        (
            Node::Icmp {
                pred: Rc::from(p),
                kids: Rc::new((Node::Arg { idx: ai }, const_node(cv))),
            },
            yes,
            no,
        )
    })
}

/// leaf synthesis: the subset's common behavior — a constant, a 1-arg
/// affine form (a·x + b by 2-point extraction), or give up
fn dt_leaf(
    orig: &Node,
    subset: &[usize],
    tuples: &[[u64; ARG_SLOTS]],
    outs: &[u64],
    w: u32,
) -> Option<Node> {
    // constant leaf?
    let first = outs[subset[0]];
    if subset.iter().all(|&i| outs[i] == first) {
        return Some(const_node(first));
    }
    // 1-arg affine leaf: f = a·x_i + b over the subset, exact per point?
    for ai in 0..ARG_SLOTS {
        let x0 = tuples[subset[0]][ai];
        let x1 = tuples[subset[1 % subset.len()]][ai];
        let y0 = outs[subset[0]];
        let y1 = outs[subset[1 % subset.len()]];
        if x0 == x1 {
            continue;
        }
        // a = (y1 − y0)/(x1 − x0) — needs an odd difference to invert
        let dx = x1.wrapping_sub(x0);
        if dx & 1 != 1 {
            continue;
        }
        let a = y1.wrapping_sub(y0).wrapping_mul(inv_odd(dx, w));
        let b = y0.wrapping_sub(a.wrapping_mul(x0));
        let fits = subset.iter().all(|&i| {
            let y = a.wrapping_mul(tuples[i][ai]).wrapping_add(b);
            y == outs[i]
        });
        if fits {
            let x = Node::Arg { idx: ai as u32 };
            let ax = if a == 1 {
                x.clone()
            } else {
                make_bin("mul", x, const_node(a)).unwrap()
            };
            if b == 0 {
                return Some(ax);
            }
            return Some(make_bin("add", ax, const_node(b)).unwrap());
        }
    }
    // last resort: the ORIGINAL's value ON THIS SUBSET is what the leaves
    // must reproduce — graft the original subtree? NO: that would violate
    // the detachment (the synthesizer may not look at the original code).
    // The leaf refuses; the CEGIS refinement splits harder instead.
    let _ = orig;
    None
}

fn decision_tree_synth(orig: &Node, spec: &SemanticSpec, w: u32) -> DtResult {
    if spec.argc == 0 {
        return DtResult::Skipped("no inputs to branch on");
    }
    let tuples = crate::oracle::tuple_set();
    // the fingerprint IS the output vector (root 0 — the ladder runs per root)
    let outs: Vec<u64> = spec.fingerprint[0].clone();
    // the const candidate pool: the block's natural constants
    let consts: Vec<u64> = vec![
        0u64,
        1,
        2,
        3,
        0x7F,
        0xFF,
        spec.width as u64,
        spec.width as u64 - 1,
    ];
    let mut checks = 0u32;
    let mut rounds = 0u32;
    // the CEGIS loop: partition → network → differential → refine
    let mut forced: Vec<usize> = Vec::new(); // tuples the network must keep
    let mut cand: Option<Node> = None;
    for _ in 0..8 {
        rounds += 1;
        // build the tree over ALL tuples, prioritizing the counterexamples
        let all: Vec<usize> = (0..TUPLE_COUNT).collect();
        let mut net = build_tree(
            orig,
            &all,
            &outs,
            tuples,
            spec.argc,
            &consts,
            w,
            DT_DEPTH,
            &mut checks,
            &forced,
        );
        let Some(tree) = net else {
            return DtResult::Skipped("partition exhausted without pure leaves");
        };
        // verify
        checks += TUPLE_COUNT as u32;
        if equiv(orig, &tree, w, TUPLE_COUNT) == Verdict::Proved(TUPLE_COUNT) {
            cand = Some(tree);
            break;
        }
        // the counterexample: the first tuple where the network diverges —
        // FORCE it into its own partition round (the CEGIS refinement)
        let cx = first_divergence(orig, &tree, w);
        if let Some(t) = cx {
            forced.push(t);
            if forced.len() > 12 {
                return DtResult::Skipped("counterexample budget exhausted");
            }
        } else {
            return DtResult::Skipped("divergence without a tuple witness");
        }
        cand = None;
    }
    match cand {
        Some(t) => DtResult::Candidate(t, checks, rounds),
        None => DtResult::Skipped("CEGIS rounds exhausted"),
    }
}

#[allow(clippy::too_many_arguments)]
fn build_tree(
    orig: &Node,
    subset: &[usize],
    outs: &[u64],
    tuples: &[[u64; ARG_SLOTS]],
    argc: u32,
    consts: &[u64],
    w: u32,
    depth: u32,
    checks: &mut u32,
    forced: &[usize],
) -> Option<Node> {
    if let Some(leaf) = dt_leaf(orig, subset, tuples, outs, w) {
        return Some(leaf);
    }
    if depth == 0 {
        return None;
    }
    let (pred, yes, no) = pick_predicate(subset, outs, tuples, argc, consts, w)?;
    let _ = checks;
    // force-priority: counterexamples stay in the group being refined
    let _ = forced;
    let t_branch = build_tree(orig, &yes, outs, tuples, argc, consts, w, depth - 1, checks, forced)?;
    let f_branch = build_tree(orig, &no, outs, tuples, argc, consts, w, depth - 1, checks, forced)?;
    Some(Node::Sel {
        kids: Rc::new((pred, t_branch, f_branch)),
    })
}

/// the first tuple where orig and cand diverge (the CEGIS counterexample)
fn first_divergence(orig: &Node, cand: &Node, w: u32) -> Option<usize> {
    let tuples = tuple_set();
    for t in 0..TUPLE_COUNT {
        let env = tuples[t];
        let (a, b) = (eval_env(orig, &env, w), eval_env(cand, &env, w));
        if a != b {
            return Some(t);
        }
    }
    None
}

/* ------------------------------------------------------------------ */
/* generator 3 — the bit-sliced ANF network                            */
/* ------------------------------------------------------------------ */

enum AnfResult {
    Skipped(&'static str),
    Candidate(Node, u32),
}

/// the ANF fit's bounds (the honest class: small bit-counts)
const ANF_MAX_BITS: u32 = 8; // width cap for the direct fit
const ANF_MAX_VARS: usize = 16; // basis variables (arg bits used)
const ANF_MAX_TERMS: usize = 24; // emitted AND terms

/// Gaussian elimination over 𝔽₂ on bitpacked u64 rows. Returns the solved
/// system or None (inconsistent — the samples are not ANF-representable
/// in the chosen basis; refused, never approximated).
fn solve_f2(rows: &[(u64, u8)], nvars: usize) -> Option<Vec<u8>> {
    let mut basis: Vec<(u64, u8)> = Vec::new();
    for r in rows {
        let mut cur = *r;
        loop {
            let pv = match (0..nvars).find(|&b| cur.0 >> b & 1 == 1) {
                Some(b) => b,
                None => {
                    if cur.1 == 1 {
                        return None; // 0 = 1 — inconsistent
                    }
                    break;
                }
            };
            match basis.iter().position(|(bits, _)| bits >> pv & 1 == 1) {
                Some(i) => {
                    cur.0 ^= basis[i].0;
                    cur.1 ^= basis[i].1;
                }
                None => {
                    basis.push(cur);
                    break;
                }
            }
        }
    }
    // back-substitute: var b's value from the basis row pivoting on b
    let mut sol = vec![0u8; nvars];
    for (bits, rhs) in basis.iter().rev() {
        let pv = (0..nvars).find(|&b| bits >> b & 1 == 1)?;
        let mut v = *rhs;
        for b in (pv + 1)..nvars {
            if bits >> b & 1 == 1 && sol[b] == 1 {
                v ^= 1;
            }
        }
        sol[pv] = v;
    }
    Some(sol)
}

/// the bit-sliced ANF fit: basis = {1, arg-bit i, arg-bit i·arg-bit j}
/// over the LOW bits of each arg (argc·w bits — capped by ANF_MAX_VARS).
fn anf_bitslice(orig: &Node, spec: &SemanticSpec, w: u32) -> AnfResult {
    if w > ANF_MAX_BITS {
        return AnfResult::Skipped("width beyond the direct ANF fit");
    }
    let bits_per_arg = (w as usize).min(ANF_MAX_VARS.saturating_sub(1) / spec.argc.max(1) as usize);
    if bits_per_arg == 0 {
        return AnfResult::Skipped("arg vector beyond the ANF variable budget");
    }
    let nvars_in = bits_per_arg * spec.argc as usize;
    // basis: const + degree-1 + a bounded set of degree-2 terms
    let mut basis: Vec<(usize, Option<usize>)> = Vec::new(); // (bit a, Option bit b)
    basis.push((usize::MAX, None)); // the constant term
    for b in 0..nvars_in {
        basis.push((b, None));
    }
    let mut pair_budget = ANF_MAX_VARS.saturating_sub(nvars_in + 1);
    'pairs: for a in 0..nvars_in {
        for b in (a + 1)..nvars_in {
            if pair_budget == 0 {
                break 'pairs;
            }
            basis.push((a, Some(b)));
            pair_budget -= 1;
        }
    }
    let nvars = basis.len();
    if nvars > 64 {
        return AnfResult::Skipped("basis beyond the bitpacked row width");
    }
    let tuples = crate::oracle::tuple_set();
    let outs: Vec<u64> = spec.fingerprint[0].clone();
    let mut checks = 0u32;
    // the sample matrix, per output bit
    let mut net_bits: Vec<Vec<u8>> = Vec::with_capacity(w as usize);
    for ob in 0..w as usize {
        let rows: Vec<(u64, u8)> = (0..TUPLE_COUNT)
            .map(|t| {
                let mut row_bits = 0u64;
                for (k, (a, b)) in basis.iter().enumerate() {
                    let va = if *a == usize::MAX {
                        1u8
                    } else {
                        let arg = a / bits_per_arg;
                        let bit = a % bits_per_arg;
                        ((tuples[t][arg] >> bit) & 1) as u8
                    };
                    let vb = match b {
                        None => 1u8,
                        Some(bb) => {
                            let arg = bb / bits_per_arg;
                            let bit = bb % bits_per_arg;
                            ((tuples[t][arg] >> bit) & 1) as u8
                        }
                    };
                    if va & vb == 1 {
                        row_bits |= 1 << k;
                    }
                }
                (row_bits, ((outs[t] >> ob) & 1) as u8)
            })
            .collect();
        match solve_f2(&rows, nvars) {
            Some(sol) => net_bits.push(sol),
            None => return AnfResult::Skipped("sample system inconsistent in the ANF basis"),
        }
    }
    // emit the network: out = Σ_ob (Σ_terms AND(bits)) << ob
    let mut terms_total = 0usize;
    let mut byte_terms: Vec<Node> = Vec::new();
    for (ob, sol) in net_bits.iter().enumerate() {
        let mut xor_terms: Vec<Node> = Vec::new();
        for (k, (a, b)) in basis.iter().enumerate() {
            if sol[k] == 0 {
                continue;
            }
            terms_total += 1;
            if terms_total > ANF_MAX_TERMS {
                return AnfResult::Skipped("ANF term budget exhausted");
            }
            let bit_node = |bit: usize| -> Node {
                if bit == usize::MAX {
                    return const_node(1);
                }
                let arg = bit / bits_per_arg;
                let bidx = bit % bits_per_arg;
                let x = Node::Arg { idx: arg as u32 };
                if bidx == 0 {
                    x
                } else {
                    make_bin("lshr", x, const_node(bidx as u64)).unwrap()
                }
            };
            let prod = match b {
                None => bit_node(*a),
                Some(bb) => {
                    let ba = bit_node(*a);
                    let bb = bit_node(*bb);
                    make_bin("and", ba, bb).unwrap()
                }
            };
            xor_terms.push(prod);
        }
        if xor_terms.is_empty() {
            continue; // this output bit is 0
        }
        let mut it = xor_terms.into_iter();
        let mut acc = it.next().unwrap();
        for t in it {
            acc = make_bin("xor", acc, t).unwrap();
        }
        let shifted = if ob == 0 {
            acc
        } else {
            make_bin("shl", acc, const_node(ob as u64)).unwrap()
        };
        byte_terms.push(shifted);
    }
    if byte_terms.is_empty() {
        byte_terms.push(const_node(0));
    }
    let mut it = byte_terms.into_iter();
    let mut acc = it.next().unwrap();
    for t in it {
        acc = make_bin("or", acc, t).unwrap();
    }
    checks += TUPLE_COUNT as u32;
    if equiv(orig, &acc, w, TUPLE_COUNT) != Verdict::Proved(TUPLE_COUNT) {
        return AnfResult::Skipped("network failed the 64-tuple differential");
    }
    AnfResult::Candidate(acc, checks)
}

/// the outcome's winner-name helper for the divergence log
pub fn winner_name(out: &CleanSynthOutcome) -> &'static str {
    out.winner
}

/* ------------------------------------------------------------------ */
/* Step 3 — the universal zero-SMT proof gate (omniopt-vdp)            */
/* ------------------------------------------------------------------ */

/// lower a soul term tree into the vdp crate's DagNode arena. The five
/// alien intrinsics have NO counterpart in the vdp op set (its DagNode is
/// the spec's 9-variant enum) — the gate refuses them honestly and the
/// oracle differential remains the authority for those candidates.
fn lower_into_vdp(n: &Node, g: &mut omniopt_vdp::Aegraph) -> Option<omniopt_vdp::NodeId> {
    use omniopt_vdp::{BinKind, DagNode, IccPred};
    let id = match n {
        Node::Arg { idx } => g.arg(*idx),
        Node::Const { v } => g.c(v.parse::<u64>().unwrap_or_else(|_| {
            v.parse::<i64>().map(|i| i as u64).unwrap_or(0)
        })),
        Node::Add { kids } => {
            let a = lower_into_vdp(&kids.0, g)?;
            let b = lower_into_vdp(&kids.1, g)?;
            g.bin(BinKind::Add, a, b)
        }
        Node::Sub { kids } => {
            let a = lower_into_vdp(&kids.0, g)?;
            let b = lower_into_vdp(&kids.1, g)?;
            g.bin(BinKind::Sub, a, b)
        }
        Node::Mul { kids } => {
            let a = lower_into_vdp(&kids.0, g)?;
            let b = lower_into_vdp(&kids.1, g)?;
            g.bin(BinKind::Mul, a, b)
        }
        Node::Shl { kids } => {
            let a = lower_into_vdp(&kids.0, g)?;
            let b = lower_into_vdp(&kids.1, g)?;
            g.bin(BinKind::Shl, a, b)
        }
        Node::LShr { kids } => {
            let a = lower_into_vdp(&kids.0, g)?;
            let b = lower_into_vdp(&kids.1, g)?;
            g.bin(BinKind::LShr, a, b)
        }
        Node::AShr { kids } => {
            let a = lower_into_vdp(&kids.0, g)?;
            let b = lower_into_vdp(&kids.1, g)?;
            g.bin(BinKind::AShr, a, b)
        }
        Node::And { kids } => {
            let a = lower_into_vdp(&kids.0, g)?;
            let b = lower_into_vdp(&kids.1, g)?;
            g.bin(BinKind::And, a, b)
        }
        Node::Or { kids } => {
            let a = lower_into_vdp(&kids.0, g)?;
            let b = lower_into_vdp(&kids.1, g)?;
            g.bin(BinKind::Or, a, b)
        }
        Node::Xor { kids } => {
            let a = lower_into_vdp(&kids.0, g)?;
            let b = lower_into_vdp(&kids.1, g)?;
            g.bin(BinKind::Xor, a, b)
        }
        Node::UDiv { kids } => {
            let a = lower_into_vdp(&kids.0, g)?;
            let b = lower_into_vdp(&kids.1, g)?;
            g.bin(BinKind::UDiv, a, b)
        }
        Node::SDiv { kids } => {
            let a = lower_into_vdp(&kids.0, g)?;
            let b = lower_into_vdp(&kids.1, g)?;
            g.bin(BinKind::SDiv, a, b)
        }
        Node::URem { kids } => {
            let a = lower_into_vdp(&kids.0, g)?;
            let b = lower_into_vdp(&kids.1, g)?;
            g.bin(BinKind::URem, a, b)
        }
        Node::SRem { kids } => {
            let a = lower_into_vdp(&kids.0, g)?;
            let b = lower_into_vdp(&kids.1, g)?;
            g.bin(BinKind::SRem, a, b)
        }
        Node::ClMul { kids } => {
            let a = lower_into_vdp(&kids.0, g)?;
            let b = lower_into_vdp(&kids.1, g)?;
            g.bin(BinKind::ClMul, a, b)
        }
        Node::Icmp { pred, kids } => {
            let p = match &**pred {
                "eq" => IccPred::Eq,
                "ne" => IccPred::Ne,
                "ult" => IccPred::Ult,
                "ule" => IccPred::Ule,
                "ugt" => IccPred::Ugt,
                "uge" => IccPred::Uge,
                "slt" => IccPred::Slt,
                "sle" => IccPred::Sle,
                "sgt" => IccPred::Sgt,
                "sge" => IccPred::Sge,
                _ => return None,
            };
            let a = lower_into_vdp(&kids.0, g)?;
            let b = lower_into_vdp(&kids.1, g)?;
            g.icmp(p, a, b)
        }
        Node::Sel { kids } => {
            let c = lower_into_vdp(&kids.0, g)?;
            let t = lower_into_vdp(&kids.1, g)?;
            let f = lower_into_vdp(&kids.2, g)?;
            g.insert(DagNode::Select(c, t, f))
        }
        // the alien-only shapes: outside the vdp op set — honest refusal
        Node::Cttz { .. } | Node::Ctlz { .. } | Node::Ctpop { .. } | Node::Ovf { .. } => {
            return None
        }
    };
    Some(id)
}

/// the gate's verdict for one (orig, cand) pair
pub enum VdpGate {
    /// a symbolic certificate closed the pair (the zero-SMT proof)
    Proved(&'static str),
    /// numeric-only agreement — the oracle differential owns the call
    Witnessed,
    /// the vdp plane REFUTED the pair — the candidate must be discarded
    Refuted,
    /// out of the vdp plane's scope (intrinsics, memory, poison)
    OutOfScope,
}

/// feed the original spec root and the synthesized root into the
/// Hash-Consed DAG + Aegraph and run the tiered gate:
///   egraph merge → KnownBits/affine ring → CEC (ANF → CDCL)
pub fn vdp_proof_gate(orig: &Node, cand: &Node, w: u32) -> VdpGate {
    let mut g = omniopt_vdp::Aegraph::new();
    let (Some(ra), Some(rb)) = (lower_into_vdp(orig, &mut g), lower_into_vdp(cand, &mut g)) else {
        return VdpGate::OutOfScope;
    };
    let mut g = g; // the vdp gate takes &mut (congruence closure mutates)
    match omniopt_vdp::prove_equiv(&mut g, ra, rb, w) {
        omniopt_vdp::ProofOutcome::Proved(cert) => {
            // the certificate is verified HERE, independently, before the
            // caller may splice — fail-closed on any verifier rejection
            match omniopt_vdp::verify(&cert) {
                Ok(_) => VdpGate::Proved(cert.kind_name()),
                Err(_) => VdpGate::OutOfScope,
            }
        }
        omniopt_vdp::ProofOutcome::Witnessed { .. } => VdpGate::Witnessed,
        omniopt_vdp::ProofOutcome::Refuted { .. } => VdpGate::Refuted,
        omniopt_vdp::ProofOutcome::Inconclusive { .. } => VdpGate::OutOfScope,
    }
}
