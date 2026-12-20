//! Tier 1d — division/remainder strength reduction (v2.11): the last
//! unmodeled ALU class enters the term language, and the one subclass
//! with an exact rewrite gets a closed-form tier (the affine precedent).
//!
//! WHY THIS TIER EXISTS (the v2.11 census). The three-pass census of the
//! v2.10 job artifacts (scripts/census-alu-gate.py, census-alu-detail.py,
//! census-divrem.py) closed the posted-root plane: every family is
//! op-minimal or intrinsic-serial (splitmix64 finalizers, FNV-1a chains —
//! serial dependencies no reassociation can cross; huff_canonical Horner
//! forms tie their factored forms exactly under the sum-cost model). The
//! one place the LANGUAGE was still blind is division: udiv/sdiv/urem/
//! srem were unmodeled end-to-end (the bridge skipped them, the Node
//! language could not express them, the oracle could not evaluate them).
//!
//! THE EXACT SUBCLASS. For a Const divisor 2^k (k ∈ [1, w−1]):
//!   udiv x 2^k  →  lshr x k
//!   urem x 2^k  →  and x (2^k−1)
//!   sdiv x 2^k  →  ashr (add x (and (ashr x w−1) (2^k−1))) k
//!       (round-toward-zero bias: the sign bit replicated by ashr x w−1,
//!        masked, biases the floor shift into truncation — Hacker's
//!        Delight §10-1's identity)
//!   srem x 2^k  →  sub x (shl (sdiv form) k)
//!       (srem ≡ x − sdiv·2^k by definition; the subtraction form is the
//!        exact branchless identity)
//! Each is an ALGEBRAIC IDENTITY over the whole width domain — no
//! evaluation needed to construct it (zero extraction cost, unlike the
//! affine tier's (args+1) evals); the 64-tuple differential still
//! re-verifies before the ladder may accept (predict and reject, never
//! bless).
//!
//! THE HONEST BOUNDARIES (all recorded in the census note, all measured):
//!   * divisor not a power of two (e.g. the suite's `% 1000000`, 8 hits):
//!     the magic-number form needs a double-width mulhi — Granlund–
//!     Montgomery PLDI'94's construction is not expressible at single
//!     width; skipped with the reason.
//!   * non-Const (SSA/runtime) divisor: nothing to reduce; skipped.
//!   * negative divisors (−2^k is NOT +2^k — round-toward-zero differs);
//!     skipped.
//!   * MACHINE-LEVEL NEUTRALITY, proven this round on LLVM 19: clang -O2
//!     already lowers every by-2^k form (leal/cmov/and/sub for srem,
//!     leal/cmov/sar for sdiv, and/lshr for the unsigned pair — the
//!     probe is in docs/alu-divrem-research.md). This tier therefore
//!     buys term-language completeness and cross-op visibility, NOT a
//!     binary speedup; the whole-program gate keeps owning the final
//!     call exactly as it did for the affine tier's ben-hash rewrite.
//!
//! IRON RULES INTACT: no PRNG, no wall clock — the tier's entire cost is
//! ONE 64-tuple differential per rewritten root (a pure function of the
//! tree). A tree with no rewritable div node is skipped HONESTLY with the
//! numbers in the census note.

use std::rc::Rc;
use crate::axioms::{const_node, const_u64};
use crate::job::Node;
use crate::latency::{cost10, pareto_improves, tree_latency, tree_nodes};
use crate::oracle::{eval, equiv_outs, outputs, Verdict, TUPLE_COUNT};

pub struct DivremOutcome {
    pub best: Option<Node>,
    /// tuples spent: one 64-tuple differential per rewritten root
    pub oracle_checks: u32,
    /// census: why the tier ran or skipped, with the numbers
    pub note: String,
    /// the tree contains ≥1 div/rem node (the gate fired)
    pub tried: bool,
    /// ≥1 by-2^k node was swapped AND the candidate accepted
    pub rewritten: bool,
}

/// one div node + what the tier can do with it
enum DivKind {
    /// 2^k const divisor, k in [1, w-1] — rewritable
    Pow2 { k: u32 },
    /// present but not rewritable — the reason is recorded
    Skip(&'static str),
}

fn classify_div(n: &Node, w: u32) -> DivKind {
    let divisor = match n {
        Node::UDiv { kids } | Node::SDiv { kids } | Node::URem { kids } | Node::SRem { kids } => {
            &kids.1
        }
        _ => unreachable!("classify_div called on a non-div node"),
    };
    if !matches!(divisor, Node::Const { .. }) {
        return DivKind::Skip("non-const divisor");
    }
    let d = match const_u64(divisor, w) {
        Some(d) => d,
        None => return DivKind::Skip("unparsable const divisor"),
    };
    if d == 0 || !d.is_power_of_two() {
        // negative divisors land here too: -64 at w=64 is 0xFF..C0 — not
        // a power of two as a bit pattern, which is exactly right
        return DivKind::Skip("divisor not a power of two");
    }
    let k = d.trailing_zeros();
    if k == 0 {
        return DivKind::Skip("k=0 (x/1) — folded by construction");
    }
    if k >= w {
        return DivKind::Skip("k >= width");
    }
    DivKind::Pow2 { k }
}

/// the exact replacement form for one rewritable div node
fn form_for(n: &Node, k: u32, w: u32) -> Node {
    let x = match n {
        Node::UDiv { kids } | Node::SDiv { kids } | Node::URem { kids } | Node::SRem { kids } => {
            kids.0.clone()
        }
        _ => unreachable!(),
    };
    let mask = const_node((1u64 << k) - 1);
    let sign = || Node::AShr { kids: Rc::new((x.clone(), const_node((w - 1) as u64))) };
    let bias = || {
        // and (ashr x w-1) (2^k - 1)  — the sign bit, masked to k bits
        Node::And {
            kids: Rc::new((sign(), mask.clone())),
        }
    };
    let sdiv_form = || {
        // ashr (add x bias) k  — trunc(x / 2^k)
        Node::AShr {
            kids: Rc::new((
                Node::Add {
                    kids: Rc::new((x.clone(), bias())),
                },
                const_node(k as u64),
            )),
        }
    };
    match n {
        Node::UDiv { .. } => Node::LShr {
            kids: Rc::new((x, const_node(k as u64))),
        },
        Node::URem { .. } => Node::And {
            kids: Rc::new((x, mask)),
        },
        Node::SDiv { .. } => sdiv_form(),
        Node::SRem { .. } => {
            // sub x (shl (sdiv form) k)  — x − trunc(x/2^k)·2^k.
            // Build the sdiv form BEFORE moving x into the Sub (the
            // closures borrow x — evaluation order matters).
            let sf = sdiv_form();
            Node::Sub {
                kids: Rc::new((
                    x,
                    Node::Shl {
                        kids: Rc::new((sf, const_node(k as u64))),
                    },
                )),
            }
        }
        _ => unreachable!(),
    }
}

/// rebuild the tree with every rewritable div node swapped for its form;
/// non-rewritable div nodes and everything else pass through unchanged
fn swap_divs(n: &Node, w: u32, stats: &mut SwapStats) -> Node {
    match n {
        Node::UDiv { .. } | Node::SDiv { .. } | Node::URem { .. } | Node::SRem { .. } => {
            match classify_div(n, w) {
                DivKind::Pow2 { k } => {
                    stats.rewritten += 1;
                    stats.ops.push(n.op_name());
                    form_for(n, k, w)
                }
                DivKind::Skip(why) => {
                    stats.skips.push(why);
                    n.clone()
                }
            }
        }
        other => {
            let kids = other.kids();
            if kids.is_empty() {
                return other.clone();
            }
            // rebuild with swapped kids (structure-preserving for non-div
            // nodes: the constructor is recovered from the node itself)
            let new_kids: Vec<Node> = kids.iter().map(|c| swap_divs(c, w, stats)).collect();
            rebuild(other, new_kids)
        }
    }
}

struct SwapStats {
    rewritten: u32,
    skips: Vec<&'static str>,
    ops: Vec<&'static str>,
}

/// reconstruct `n` with the given kid list (n has ≥1 kid)
fn rebuild(n: &Node, kids: Vec<Node>) -> Node {
    match n {
        Node::Add { .. } => Node::Add { kids: Rc::new((kids[0].clone(), kids[1].clone())) },
        Node::Sub { .. } => Node::Sub { kids: Rc::new((kids[0].clone(), kids[1].clone())) },
        Node::Mul { .. } => Node::Mul { kids: Rc::new((kids[0].clone(), kids[1].clone())) },
        Node::Shl { .. } => Node::Shl { kids: Rc::new((kids[0].clone(), kids[1].clone())) },
        Node::LShr { .. } => Node::LShr { kids: Rc::new((kids[0].clone(), kids[1].clone())) },
        Node::AShr { .. } => Node::AShr { kids: Rc::new((kids[0].clone(), kids[1].clone())) },
        Node::And { .. } => Node::And { kids: Rc::new((kids[0].clone(), kids[1].clone())) },
        Node::Or { .. } => Node::Or { kids: Rc::new((kids[0].clone(), kids[1].clone())) },
        Node::Xor { .. } => Node::Xor { kids: Rc::new((kids[0].clone(), kids[1].clone())) },
        Node::Icmp { pred, .. } => Node::Icmp {
            pred: pred.clone(),
            kids: Rc::new((kids[0].clone(), kids[1].clone())),
        },
        Node::Sel { .. } => Node::Sel {
            kids: Rc::new((kids[0].clone(), kids[1].clone(), kids[2].clone())),
        },
        Node::UDiv { .. } => Node::UDiv { kids: Rc::new((kids[0].clone(), kids[1].clone())) },
        Node::SDiv { .. } => Node::SDiv { kids: Rc::new((kids[0].clone(), kids[1].clone())) },
        Node::URem { .. } => Node::URem { kids: Rc::new((kids[0].clone(), kids[1].clone())) },
        Node::SRem { .. } => Node::SRem { kids: Rc::new((kids[0].clone(), kids[1].clone())) },
        // v2.27 — the alien intrinsics pass through the div-rem plane
        Node::Cttz { .. } => Node::Cttz { kids: Rc::new(kids[0].clone()) },
        Node::Ctlz { .. } => Node::Ctlz { kids: Rc::new(kids[0].clone()) },
        Node::Ctpop { .. } => Node::Ctpop { kids: Rc::new(kids[0].clone()) },
        Node::ClMul { .. } => Node::ClMul { kids: Rc::new((kids[0].clone(), kids[1].clone())) },
        Node::Ovf { .. } => Node::Ovf { kids: Rc::new((kids[0].clone(), kids[1].clone())) },
        Node::Arg { .. } | Node::Const { .. } => n.clone(),
    }
}

fn count_divs(n: &Node) -> u32 {
    let mut c = 0;
    fn walk(n: &Node, c: &mut u32) {
        if matches!(
            n,
            Node::UDiv { .. } | Node::SDiv { .. } | Node::URem { .. } | Node::SRem { .. }
        ) {
            *c += 1;
        }
        for k in n.kids() {
            walk(k, c);
        }
    }
    walk(n, &mut c);
    c
}

/// Tier 1d entry. Deterministic; budgeted by counts (never a clock).
/// The caller's ladder owns acceptance (Pareto + proof/witness).
pub fn divrem_optimize(orig: &Node, w: u32) -> DivremOutcome {
    let mut out = DivremOutcome {
        best: None,
        oracle_checks: 0,
        note: String::new(),
        tried: false,
        rewritten: false,
    };
    let total = count_divs(orig);
    if total == 0 {
        out.note = "divrem: no div/rem node".into();
        return out;
    }
    out.tried = true;
    let mut stats = SwapStats { rewritten: 0, skips: Vec::new(), ops: Vec::new() };
    let cand = swap_divs(orig, w, &mut stats);
    if stats.rewritten == 0 {
        let mut seen: Vec<&str> = Vec::new();
        for s in &stats.skips {
            if !seen.contains(s) {
                seen.push(s);
            }
        }
        out.note = format!(
            "divrem: {total} div/rem node(s), 0 rewritable ({} — magic-number form needs double width; skipped honestly)",
            seen.join(", ")
        );
        return out;
    }
    let (oc, ol, on) = (cost10(orig), tree_latency(orig), tree_nodes(orig));
    let (cc, cl, cn) = (cost10(&cand), tree_latency(&cand), tree_nodes(&cand));
    if !pareto_improves(&cand, orig) {
        out.note = format!(
            "divrem: {} of {total} swapped ({}) — cost {cc} (lat {cl}, {cn} nodes) NOT Pareto-better than {oc} (lat {ol}, {on} nodes) — skipped",
            stats.rewritten,
            stats.ops.join("+"),
        );
        return out;
    }
    // the mandatory differential: the algebra says identity; the protocol
    // says the oracle decides (predict and reject, never bless)
    let spec = match outputs(orig, w, TUPLE_COUNT) {
        Some(s) => s,
        None => {
            out.note.push_str("divrem: spec poisoned (honest skip)");
            return out;
        }
    };
    out.oracle_checks += TUPLE_COUNT as u32;
    if equiv_outs(&spec, &cand, w) != Verdict::Proved(TUPLE_COUNT) {
        out.note = format!(
            "divrem: {} of {total} swapped — FAILED the 64-tuple differential (discarded)",
            stats.rewritten
        );
        return out;
    }
    out.rewritten = true;
    out.note = format!(
        "divrem: {}/{} swapped ({}) — cost {oc}→{cc} (lat {ol}→{cl}, {on}→{cn} nodes) verified",
        stats.rewritten,
        total,
        stats.ops.join("+"),
    );
    out.best = Some(cand);
    out
}

/// Selftest probe — the identity, exercised directly on an explicit
/// (tree, w): returns (gate fired, candidate accepted).
pub fn probe_divrem(tree: &Node, w: u32) -> (bool, bool) {
    let out = divrem_optimize(tree, w);
    (out.tried, out.best.is_some())
}

/// used by the selftest to pin the differential on adversarial inputs:
/// evaluates both trees on one explicit env (no tuple-set dependency)
pub fn eval_pair(n: &Node, m: &Node, env: &[u64; 6], w: u32) -> (Option<u64>, Option<u64>) {
    (eval(n, env, w), eval(m, env, w))
}
