//! Tier 1c — linear-form synthesis (v2.8): flatten `{add, sub, mul-const}`
//! chains into their exact affine normal form over Z/2^w.
//!
//! WHY THIS TIER EXISTS (the benchmark + research round v2.8). The v2.7
//! census said the CEGIS grammar samples all 9 op groups and still finds
//! 0 E-consistent candidates on the suite's hot blocks — the binding
//! constraint is grammar DEPTH. The divergence log's #1 ranked search gap
//! (ben-hash main:156, cost10 245 vs floor 40) is a 12-deep unrolled
//! CPython-string-hash chain,
//!
//!   h = (((arg0·M + 11 + arg1)·M + 11 + arg3)·M + 11 + arg4)·M + 11 + arg5
//!
//! which clang -O2 AND -O3 leave untouched (verified on LLVM 19: the IR
//! keeps all four serial muls). The chain is not reachable by any
//! engine tier: the axiom library has no cross-chain reassociation, the
//! 3-deep grammar cannot rebuild a 9-node flat form, and the random walk
//! cannot cross the cost ridge either. But the tree is AFFINE — and for
//! affine trees the synthesis problem has a closed-form solution.
//!
//! THE IDEA (two research lineages, one deterministic construction):
//!   * Solar-Lezama's sketching (UCB/EECS-2008-177): synthesize from the
//!     program's OWN structure instead of a blank slate — the original
//!     IS the sketch, the linear form is the hole being filled.
//!   * Gulwani–Necula's random interpretation (POPL'03): discover affine
//!     equalities by EVALUATING the code on a few well-chosen inputs and
//!     reading the coefficients off the results. Their version accepts
//!     "a small probability of unsoundness" as the price of randomization;
//!     this engine forbids that price — so the tier is random
//!     interpretation WITH THE RANDOMNESS REMOVED: the structural gate
//!     makes the affine hypothesis EXACT (not probabilistic), and the
//!     full 64-tuple differential still re-verifies the candidate before
//!     the ladder may accept it (predict and reject, never bless).
//!
//! SOUNDNESS (the theorem the gate enforces). If every internal node of
//! the tree is Add/Sub/Mul and every Mul has ≥1 Const child, then the
//! tree's value is an affine function of its args over the ring Z/2^w:
//!     h(x) = Σᵢ Cᵢ·xᵢ + C₀
//! Proof: coefficient vectors (c₀..c₅, c_const) compose homomorphically —
//! Arg contributes eᵢ, Const contributes its constant, Add/Sub add/
//! subtract vectors, Mul-with-const-c scales the other child's vector by
//! c. Wrapping arithmetic IS the ring, so the algebra is exact. Reading
//! the coefficients off is then ONE deterministic evaluation per arg:
//!     C₀ = h(0),   Cᵢ = h(eᵢ) − h(0)   (eᵢ = indicator vector of arg i)
//! — the "one-shot CEGIS": no enumeration, no counterexamples, the
//! candidate is CONSTRUCTED, then oracle-verified like any proposal.
//!
//! STRENGTH REDUCTION (deterministic, in the same cost language): a
//! coefficient that is a power of two becomes a shift (latency 1 vs
//! mul's 3), a coefficient of 1 becomes the bare arg, a coefficient of
//! 0 drops the term. The add spine is BALANCED (Estrin's insight —
//! shorter dependency chains for the same op count; here BOTH improve).
//!
//! Iron rules intact: no PRNG, no wall clock — the tier's cost is a
//! fixed count (args+1 extraction evals + one 64-tuple differential),
//! a pure function of (tree, width). A tree that fails the gate, or a
//! flattened form that is not Pareto-better, is skipped HONESTLY with
//! the numbers recorded in the census note.

use std::rc::Rc;
use crate::axioms::const_node;
use crate::enumerate::args_of;
use crate::job::Node;
use crate::latency::{cost10, pareto_improves, tree_latency, tree_nodes};
use crate::oracle::{eval, equiv_outs, outputs, Verdict, ARG_SLOTS, TUPLE_COUNT};

pub struct AffineOutcome {
    pub best: Option<Node>,
    /// tuples spent: (args+1) extraction evals + one full differential
    pub oracle_checks: u32,
    /// census: why the tier ran or skipped, with the numbers
    pub note: String,
    /// the structural gate fired (tree is affine-shaped)
    pub tried: bool,
    /// a flattened form was produced (before the Pareto gate)
    pub flattened: bool,
}

/// The structural gate: every internal node Add/Sub/Mul, every Mul with
/// ≥1 Const child. Returns the skip reason if the tree is not affine.
fn affine_gate(n: &Node) -> Option<&'static str> {
    match n {
        Node::Arg { .. } | Node::Const { .. } => None,
        Node::Add { kids } | Node::Sub { kids } => {
            let (l, r) = &**kids;
            affine_gate(l).or_else(|| affine_gate(r))
        }
        Node::Mul { kids } => {
            let (l, r) = &**kids;
            let const_child = matches!(l, Node::Const { .. }) || matches!(r, Node::Const { .. });
            if !const_child {
                return Some("mul of two non-consts (not affine)");
            }
            affine_gate(l).or_else(|| affine_gate(r))
        }
        _ => Some("op outside {add, sub, mul} (not affine)"),
    }
}

/// Read the exact coefficients off the tree: C₀ = h(0), Cᵢ = h(eᵢ) − h(0).
/// None = an evaluation poisons (impossible for {add,sub,mul} — honest
/// abort anyway) or the arg count exceeds the eval slots.
fn extract(orig: &Node, w: u32, args: &[Node]) -> Option<(u64, Vec<u64>)> {
    if args.len() > ARG_SLOTS {
        return None;
    }
    let zero = [0u64; ARG_SLOTS];
    let h0 = eval(orig, &zero, w)?;
    let mut coeffs = Vec::with_capacity(args.len());
    for a in args {
        let idx = match a {
            Node::Arg { idx } => *idx as usize,
            _ => return None,
        };
        if idx >= ARG_SLOTS {
            return None;
        }
        let mut env = [0u64; ARG_SLOTS];
        env[idx] = 1;
        let hi = eval(orig, &env, w)?;
        coeffs.push(hi.wrapping_sub(h0));
    }
    Some((h0, coeffs))
}

/// One term of the flattened form: arg·C, strength-reduced.
/// C == 0 → None (dropped); C == 1 → the bare arg; C == 2^k → shl(arg, k);
/// otherwise mul(arg, C).
fn term_for(arg: &Node, c: u64, w: u32) -> Option<Node> {
    if c == 0 {
        return None;
    }
    if c == 1 {
        return Some(arg.clone());
    }
    if c.is_power_of_two() {
        let k = c.trailing_zeros();
        if (k as u32) < w {
            // shift by a Const amount < width: never poison
            return Some(Node::Shl {
                kids: Rc::new((arg.clone(), const_node(k as u64))),
            });
        }
    }
    Some(Node::Mul {
        kids: Rc::new((arg.clone(), const_node(c))),
    })
}

/// Balanced add spine over the terms — same op count as a left fold,
/// strictly shallower dependency chain (Estrin's trade, minus the extra
/// ops: here the constant folding already paid for everything).
fn balanced_add(mut terms: Vec<Node>) -> Node {
    while terms.len() > 1 {
        let mut next: Vec<Node> = Vec::with_capacity((terms.len() + 1) / 2);
        let mut it = terms.into_iter();
        while let Some(a) = it.next() {
            match it.next() {
                Some(b) => next.push(Node::Add { kids: Rc::new((a, b)) }),
                None => next.push(a),
            }
        }
        terms = next;
    }
    terms.pop().expect("terms is non-empty by construction")
}

/// Tier 1c entry. Deterministic; budgeted by counts (never a clock).
/// The caller's ladder owns acceptance (Pareto + proof/witness).
pub fn affine_optimize(orig: &Node, w: u32) -> AffineOutcome {
    let mut out = AffineOutcome {
        best: None,
        oracle_checks: 0,
        note: String::new(),
        tried: false,
        flattened: false,
    };
    // trivially nothing to flatten
    if tree_nodes(orig) < 2 {
        out.note = "affine: trivial tree".into();
        return out;
    }
    if let Some(why) = affine_gate(orig) {
        out.note = format!("affine: gate ({why})");
        return out;
    }
    out.tried = true;
    let args = args_of(orig);
    let (h0, coeffs) = match extract(orig, w, &args) {
        Some(x) => x,
        None => {
            out.note = "affine: extraction poisoned (honest skip)".into();
            return out;
        }
    };
    out.oracle_checks += (args.len() + 1) as u32;

    // build the flattened form: Σ Cᵢ·argᵢ + C₀, args in idx order, the
    // constant last — a pure function of the coefficients
    let mut terms: Vec<Node> = Vec::new();
    for (a, &c) in args.iter().zip(coeffs.iter()) {
        if let Some(t) = term_for(a, c, w) {
            terms.push(t);
        }
    }
    if h0 != 0 {
        terms.push(const_node(h0));
    }
    out.note = format!(
        "affine: {} terms ({} mul, {} shl, {} direct) over {} args",
        terms.len(),
        terms
            .iter()
            .filter(|t| matches!(t, Node::Mul { .. }))
            .count(),
        terms
            .iter()
            .filter(|t| matches!(t, Node::Shl { .. }))
            .count(),
        terms
            .iter()
            .filter(|t| matches!(t, Node::Arg { .. }))
            .count(),
        args.len(),
    );
    if terms.len() < 2 {
        // the whole expression IS one term — nothing to restructure
        out.note.push_str(" — single term, nothing to flatten");
        return out;
    }
    let cand = balanced_add(terms);
    out.flattened = true;
    let (oc, ol, on) = (cost10(orig), tree_latency(orig), tree_nodes(orig));
    let (cc, cl, cn) = (cost10(&cand), tree_latency(&cand), tree_nodes(&cand));
    if !pareto_improves(&cand, orig) {
        out.note.push_str(&format!(
            " — flat form cost {cc} (lat {cl}, {cn} nodes) NOT Pareto-better than {oc} (lat {ol}, {on} nodes) — skipped"
        ));
        return out;
    }
    // the mandatory differential: the theorem says it must pass; the
    // protocol says the oracle decides (predict and reject, never bless)
    let spec = match outputs(orig, w, TUPLE_COUNT) {
        Some(s) => s,
        None => {
            out.note.push_str(" — spec poisoned (honest skip)");
            return out;
        }
    };
    out.oracle_checks += TUPLE_COUNT as u32;
    if equiv_outs(&spec, &cand, w) != Verdict::Proved(TUPLE_COUNT) {
        out.note.push_str(" — flat form FAILED the 64-tuple differential (discarded)");
        return out;
    }
    out.note.push_str(&format!(
        " — flat form cost {oc}→{cc} (lat {ol}→{cl}, {on}→{cn} nodes) verified"
    ));
    out.best = Some(cand);
    out
}

/// Selftest probe — the closed-form identity, exercised directly on an
/// explicit (tree, w): returns (gate passed, candidate accepted).
pub fn probe_affine(tree: &Node, w: u32) -> (bool, bool) {
    let out = affine_optimize(tree, w);
    (out.tried, out.best.is_some())
}
