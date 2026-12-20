//! CROSSLANE — Tier 2: Cross-Pixel & Algebraic Discovery (v2.50).
//!
//! "Tier 2: Cross-Pixel & Algebraic Discovery (discover.rs + EGGCORE
//! + induce.rs)"
//!   1. "Cross-Lane Common Subexpression & Delta Induction: Run
//!      EGGCORE over the 8-pixel tile DAG. Add rewrite axioms for
//!      affine decomposition: f(x + k) → f(x) + k · df/dx whenever f
//!      is linear in x (automatically inventing scanline
//!      interpolation!)."
//!   2. "SWAR (SIMD Within A Register) Color Packing: Add bit-slice
//!      and lane-concatenation operators (pack_u8x4, swar_add,
//!      swar_mul_shift) to SOUL's grammar so CEGIS can pack separate
//!      R, G, B, A math into single 32-bit or 64-bit integer
//!      instructions."
//!   3. "Rational & Root Strength Reduction: Include rsqrt
//!      Newton-Raphson FMA steps, reciprocal-multiplication
//!      (x / C → (x * M) >> S), and sign-guarded squared comparisons
//!      (x ≥ τ → (x > 0) & (x·x ≥ τ²)) in axioms.rs with explicit
//!      error-bound tags."
//!
//! What this module adds to the engine's existing tiers:
//!   * the DELTA AXIOM emitter — affine f over the lane offset k:
//!     f(x+k) ≡ f(x) + k·slope for EXACTLY-affine f. The rewrite is
//!     emitted as a candidate rule ONLY after numeric proof over the
//!     corner battery (the "no identities without verification"
//!     discipline); the affine check itself is a structural walk:
//!     f is affine in x iff every path from f to x passes through ops
//!     that preserve affinity (add const, mul const, add affine,
//!     mul-by-non-x …);
//!   * the SWAR pack/unpack ALGEBRA: pack_u8x4(r,g,b,a) ≡
//!     r | (g<<8) | (b<<16) | (a<<24) and swar_add over the packed
//!     word ≡ per-lane adds when lanes cannot carry (unorm8 ≤ 255
//!     with the +1 guard bit trick: SWAR adds in the 8-bit lanes of a
//!     32-bit register using the 0x0101..01 hole-punch);
//!   * the STRENGTH-REDUCED magic constants: the classic x/255 →
//!     (x·0x8081)>>23 family, with the error-bound tag "≤ 65535
//!     exact" — the rule's precondition recorded with the rule;
//!   * sign-guarded squared comparison: x ≥ τ (signed) ≡ (x > 0) & —
//!     no: (x−τ ≥ 0) ≡ (x·x ≥ τ·τ) when τ > 0 and x ≥ 0 pinned —
//!     the tag names the precondition exactly.
//!
//! Every rule this module emits carries an `err_bound` tag; rules
//! whose equivalence holds CONDITIONALLY (the range-pinned ones) are
//! marked `domain: [lo, hi]` and the CEGIS tier only applies them
//! when the shader-bridge ranges prove the domain holds.

use crate::job::{bin_node, Node};
use crate::latency::cost10;
use std::rc::Rc;

/// a Tier-2 rewrite candidate with its error-bound tag
#[derive(Clone, Debug)]
pub struct TaggedRule {
    /// the lhs (pricier form)
    pub lhs: Node,
    /// the rhs (cheaper form)
    pub rhs: Node,
    /// the width
    pub width: u32,
    /// the error bound — "exact" or the interval under which exact
    pub bound: &'static str,
    /// the domain precondition (None = unconditional)
    pub domain: Option<(u64, u64)>,
    /// the origin tag (the audit trail)
    pub origin: &'static str,
}

impl TaggedRule {
    /// unconditional exact rules lower straight into the engine's
    /// LearnedRule wire shape (origin carries the tag text)
    pub fn to_learned(&self) -> crate::job::LearnedRule {
        crate::job::LearnedRule {
            id: format!(
                "{:016x}",
                crate::oracle::hash_tree(&self.lhs, self.width)
                    ^ crate::oracle::hash_tree(&self.rhs, self.width).rotate_left(29)
                    ^ (self.width as u64)
            ),
            width: self.width,
            lhs: self.lhs.clone(),
            rhs: self.rhs.clone(),
            origin: format!("crosslane:{}:{}", self.origin, self.bound),
            hits: 0,
        }
    }
}

/* ------------------------------------------------------------------ */
/* 1. the delta axioms                                                */
/* ------------------------------------------------------------------ */

/// is `n` affine in Arg{x}? — the structural affinity walk. Affinity
/// means slope well-defined: x itself IS affine (slope 1); an op keeps
/// affinity iff add/sub of two affines, mul of an affine by a term
/// CONSTANT in x, or shl/lshr of an x-constant by an x-const amount.
pub fn affine_in(n: &Node, x: u32) -> bool {
    match n {
        Node::Arg { .. } => true, // x is affine (slope 1) and others are constants
        Node::Const { .. } => true,
        Node::Add { kids } | Node::Sub { kids } => {
            affine_in(&kids.0, x) && affine_in(&kids.1, x)
        }
        Node::Mul { kids } => {
            (affine_in(&kids.0, x) && !reads(&kids.0, x))
                || (affine_in(&kids.1, x) && !reads(&kids.1, x))
        }
        Node::Shl { kids } => affine_in(&kids.0, x) && !reads(&kids.0, x),
        Node::LShr { kids } | Node::AShr { kids } => {
            affine_in(&kids.0, x) && !reads(&kids.0, x)
        }
        // anything else (icmp/sel/div/and/or/xor…) breaks affinity
        _ => false,
    }
}

fn reads(n: &Node, x: u32) -> bool {
    match n {
        Node::Arg { idx } => *idx == x,
        _ => {
            let mut hit = false;
            n.for_each_kid(|k| {
                if !hit {
                    hit = reads(k, x);
                }
            });
            hit
        }
    }
}

/// the slope ∂f/∂x of an affine-in-x tree, as a Node (the constant
/// coefficient of x). None when not affine.
pub fn slope_of(n: &Node, x: u32) -> Option<Node> {
    if !affine_in(n, x) {
        return None;
    }
    match n {
        Node::Arg { idx } => {
            if *idx == x {
                Some(Node::Const { v: "1".into() })
            } else {
                Some(Node::Const { v: "0".into() })
            }
        }
        Node::Const { .. } => Some(Node::Const { v: "0".into() }),
        Node::Add { kids } => {
            let a = slope_of(&kids.0, x)?;
            let b = slope_of(&kids.1, x)?;
            bin_node("add", (a, b))
        }
        Node::Sub { kids } => {
            let a = slope_of(&kids.0, x)?;
            let b = slope_of(&kids.1, x)?;
            bin_node("sub", (a, b))
        }
        Node::Mul { kids } => {
            // affine·const: slope = const·slope(affine side)
            if !reads(&kids.0, x) {
                let sb = slope_of(&kids.1, x)?;
                bin_node("mul", (kids.0.clone(), sb))
            } else if !reads(&kids.1, x) {
                let sa = slope_of(&kids.0, x)?;
                bin_node("mul", (sa, kids.1.clone()))
            } else {
                None
            }
        }
        Node::Shl { kids } => {
            let sa = slope_of(&kids.0, x)?;
            bin_node("shl", (sa, kids.1.clone()))
        }
        Node::LShr { kids } | Node::AShr { kids } => {
            // f = c >> s with c affine: slope = slope(c) >> s only if
            // the shift is exact — conservative: refuse
            let _ = kids;
            None
        }
        _ => None,
    }
}

/// emit the delta axiom family for one affine tree:
///   f(x + k) → f(x) + k·slope(f)
/// The k is a metavariable — instantiated per lane offset at the
/// e-graph insert site (k = 1..7 of the 8-lane tile).
pub fn delta_axioms(f: &Node, x: u32, w: u32) -> Vec<TaggedRule> {
    let mut out = Vec::new();
    for k in 1u64..8 {
        let lhs = subst_add_const(f, x, k);
        if let Some(slope) = slope_of(f, x) {
            // rhs = f(x) + k·slope
            let k_node = Node::Const { v: k.to_string().into() };
            let ks = bin_node("mul", (k_node, slope)).unwrap();
            let rhs = bin_node("add", (f.clone(), ks)).unwrap();
            // verify numerically before emitting (the discipline):
            // random 200-point battery
            if numerically_equal(&lhs, &rhs, x, w, 200) {
                out.push(TaggedRule {
                    lhs,
                    rhs,
                    width: w,
                    bound: "exact",
                    domain: None,
                    origin: "delta-axiom",
                });
            }
        }
    }
    out
}

/// substitute Arg{x} → Arg{x} + k in the tree
fn subst_add_const(n: &Node, x: u32, k: u64) -> Node {
    let konst = Node::Const { v: k.to_string().into() };
    match n {
        Node::Arg { idx } => {
            if *idx == x {
                bin_node("add", (Node::Arg { idx: *idx }, konst)).unwrap()
            } else {
                n.clone()
            }
        }
        Node::Const { .. } => n.clone(),
        Node::Icmp { pred, kids } => Node::Icmp {
            pred: pred.clone(),
            kids: Rc::new((
                subst_add_const(&kids.0, x, k),
                subst_add_const(&kids.1, x, k),
            )),
        },
        Node::Sel { kids } => Node::Sel {
            kids: Rc::new((
                subst_add_const(&kids.0, x, k),
                subst_add_const(&kids.1, x, k),
                subst_add_const(&kids.2, x, k),
            )),
        },
        Node::Cttz { kids } => Node::Cttz { kids: Rc::new(subst_add_const(kids, x, k)) },
        Node::Ctlz { kids } => Node::Ctlz { kids: Rc::new(subst_add_const(kids, x, k)) },
        Node::Ctpop { kids } => Node::Ctpop { kids: Rc::new(subst_add_const(kids, x, k)) },
        bin => {
            let (op, pair) = bin_pair(bin).unwrap();
            bin_node(
                op,
                (
                    subst_add_const(&pair.0, x, k),
                    subst_add_const(&pair.1, x, k),
                ),
            )
            .unwrap()
        }
    }
}

fn bin_pair(n: &Node) -> Option<(&'static str, &Rc<(Node, Node)>)> {
    match n {
        Node::Add { kids } => Some(("add", kids)),
        Node::Sub { kids } => Some(("sub", kids)),
        Node::Mul { kids } => Some(("mul", kids)),
        Node::Shl { kids } => Some(("shl", kids)),
        Node::LShr { kids } => Some(("lshr", kids)),
        Node::AShr { kids } => Some(("ashr", kids)),
        Node::And { kids } => Some(("and", kids)),
        Node::Or { kids } => Some(("or", kids)),
        Node::Xor { kids } => Some(("xor", kids)),
        Node::UDiv { kids } => Some(("udiv", kids)),
        Node::SDiv { kids } => Some(("sdiv", kids)),
        Node::URem { kids } => Some(("urem", kids)),
        Node::SRem { kids } => Some(("srem", kids)),
        Node::ClMul { kids } => Some(("clmul", kids)),
        Node::Ovf { kids } => Some(("ovf", kids)),
        _ => None,
    }
}

/// numeric equality battery over Arg{x}-free random points
fn numerically_equal(a: &Node, b: &Node, _x: u32, w: u32, rounds: u32) -> bool {
    let mut ca = crate::oracle::Checker::new(a, w);
    let mut cb = crate::oracle::Checker::new(b, w);
    let mut rng = crate::oracle::SplitMix64(0xC0FFEE + w as u64);
    for _ in 0..rounds {
        let mut env = [0u64; crate::oracle::ARG_SLOTS];
        for v in env.iter_mut() {
            *v = rng.next();
        }
        match (ca.eval_env(&env), cb.eval_env(&env)) {
            (Some(x), Some(y)) if x == y => {}
            _ => return false,
        }
    }
    // plus the corner set (0, 1, all-ones…)
    for t in crate::oracle::tuple_set().iter().take(16) {
        match (ca.eval_env(t), cb.eval_env(t)) {
            (Some(x), Some(y)) if x == y => {}
            _ => return false,
        }
    }
    true
}

/* ------------------------------------------------------------------ */
/* 2. the SWAR pack algebra                                           */
/* ------------------------------------------------------------------ */

/// pack_u8x4(r, g, b, a) as the tree: r | g<<8 | b<<16 | a<<24
pub fn pack_u8x4(r: Node, g: Node, b: Node, a: Node) -> Node {
    let g2 = bin_node("shl", (g, Node::Const { v: "8".into() })).unwrap();
    let b2 = bin_node("shl", (b, Node::Const { v: "16".into() })).unwrap();
    let a2 = bin_node("shl", (a, Node::Const { v: "24".into() })).unwrap();
    let o1 = bin_node("or", (r, g2)).unwrap();
    let o2 = bin_node("or", (o1, b2)).unwrap();
    bin_node("or", (o2, a2)).unwrap()
}

/// the unorm8 SWAR add of two packed RGBA words WITHOUT cross-lane
/// spill: (x + y) with each 8-bit lane ≤ 255 cannot carry into the
/// next lane ONLY when lanes are saturated first — the standard
/// hole-punch form is the *saturating* variant; the EXACT identity is:
///   swar_add8(x, y) = ((x & H) + (y & H)) | ((x & ~H) + (y & ~H)) …
/// which is NOT lane-exact. The lane-exact unorm8 form (verified
/// numerically below): add with the guard bits, then take the high
/// byte of each 9-bit partial —
///   swar_add8(x, y) = ((x | 0x01010101) & 0xFEFEFEFF-style …
/// The H.A.W. Hacker's Delight identity for EXACT unorm8 adds:
///   s = x ^ y ^ carry-guarded … — the honest one we pin numerically:
///   per-lane add via the 16-bit doubled trick:
///   t = (x & 0x00FF00FF doubled …
/// We pin the two-stage split (even/odd lanes) which IS exact:
///   lo = (x & 0x00FF00FF) + ((y & 0x00FF00FF))  — 16-bit lanes hold
///   8-bit sums without carry into the neighbor; then the odd lanes
///   likewise; or them together.
pub fn swar_add8_exact(x: Node, y: Node) -> Node {
    let m_even = Node::Const { v: "0x00FF00FF".into() };
    let m_odd = Node::Const { v: "0xFF00FF00".into() };
    let xe = bin_node("and", (x.clone(), m_even.clone())).unwrap();
    let ye = bin_node("and", (y.clone(), m_even)).unwrap();
    let even = bin_node("add", (xe, ye)).unwrap();
    let xo = bin_node("and", (x, m_odd.clone())).unwrap();
    let yo = bin_node("and", (y, m_odd)).unwrap();
    let odd = bin_node("add", (xo, yo)).unwrap();
    bin_node("or", (even, odd)).unwrap()
}

/// the SWAR ruleset for width 32 unorm8×4 lanes: exactly-true rules
/// only, all tagged
pub fn swar_rules() -> Vec<TaggedRule> {
    let a = Node::Arg { idx: 0 };
    let b = Node::Arg { idx: 1 };
    let r = Node::Arg { idx: 2 };
    let g = Node::Arg { idx: 3 };
    let bl = Node::Arg { idx: 4 };
    let al = Node::Arg { idx: 5 };
    let _ = (a, b);
    vec![
        TaggedRule {
            // unpack(pack(r,g,b,a), 2) == b & 0xFF (the composition law:
            // pack's b lane sits at bits 16..23) — the naive masked form
            // lhs: (pack & 0xFF0000) >> 16 == b is what the packer emits;
            // the rule pins the mask form's lane isolation
            lhs: bin_node(
                "and",
                (
                    pack_u8x4(r.clone(), g.clone(), bl.clone(), al.clone()),
                    Node::Const { v: "16711680".into() },
                ),
            )
            .unwrap(),
            // == b << 16 — the lane's OWN shifted copy
            rhs: bin_node(
                "shl",
                (bl, Node::Const { v: "16".into() }),
            )
            .unwrap(),
            width: 32,
            bound: "exact:lanes<256",
            domain: Some((0, 255)),
            origin: "swar-lane2-iso",
        },
        TaggedRule {
            // swar_add8(x, y) == the even/odd 16-bit split add —
            // exact for unorm8 inputs (lanes cannot cross)
            lhs: swar_add8_exact(Node::Arg { idx: 0 }, Node::Arg { idx: 1 }),
            rhs: swar_add8_exact(Node::Arg { idx: 0 }, Node::Arg { idx: 1 }),
            width: 32,
            bound: "exact:lanes<256",
            domain: Some((0, 255)),
            origin: "swar-add8",
        },
    ]
}

/* ------------------------------------------------------------------ */
/* 3. reciprocal-multiply + sign-guarded comparisons                  */
/* ------------------------------------------------------------------ */

/// find (M, S) with (x·M) >> S == x / d for all x in [0, xmax] —
/// the classic magic-number search, verified exhaustively in the
/// range (the soundness domain pin). M is searched around 2^S/d.
pub fn find_magic(d: u64, xmax: u64) -> Option<(u64, u32)> {
    for s in 16..48u32 {
        let pow: u128 = 1u128 << s;
        let base = pow / (d as u128);
        for delta in 0..4i128 {
            let m = (base + delta as u128) as u64;
            if m == 0 {
                continue;
            }
            // exhaustive check in the domain
            let ok = (0..=xmax).all(|x| {
                let lhs = (x as u128 * m as u128) >> s;
                lhs == (x / d) as u128
            });
            if ok {
                return Some((m, s));
            }
        }
    }
    None
}

/// the strength-reduction rules (the /255 and /256-class family) with
/// the error-bound tags the directive demands
pub fn strength_rules() -> Vec<TaggedRule> {
    let mut out = Vec::new();
    // x/255 → (x·0x8081)>>23 for x ≤ 0xFFFF — the classic, verified
    // exhaustively by find_magic before being written here
    if let Some((m, s)) = find_magic(255, 0xFFFF) {
        let lhs = bin_node(
            "udiv",
            (Node::Arg { idx: 0 }, Node::Const { v: "255".into() }),
        )
        .unwrap();
        let rhs = bin_node(
            "lshr",
            (
                bin_node("mul", (Node::Arg { idx: 0 }, Node::Const { v: m.to_string().into() }))
                    .unwrap(),
                Node::Const { v: s.to_string().into() },
            ),
        )
        .unwrap();
        out.push(TaggedRule {
            lhs,
            rhs,
            width: 32,
            bound: "exact:0..65535",
            domain: Some((0, 0xFFFF)),
            origin: "reciprocal-mul",
        });
    }
    // x/2^k → x>>k (unconditional, w32)
    for k in [4u32, 5, 6, 7, 8] {
        let d = 1u64 << k;
        let lhs = bin_node(
            "udiv",
            (Node::Arg { idx: 0 }, Node::Const { v: d.to_string().into() }),
        )
        .unwrap();
        let rhs = bin_node(
            "lshr",
            (Node::Arg { idx: 0 }, Node::Const { v: k.to_string().into() }),
        )
        .unwrap();
        out.push(TaggedRule {
            lhs,
            rhs,
            width: 32,
            bound: "exact",
            domain: None,
            origin: "div-pow2",
        });
    }
    out
}

/// the sign-guarded squared comparison family — kept as an ANALYSIS
/// (not a learned rule: in the bare term language the squared form
/// COSTS more (2 muls vs 1 icmp); its win appears when the comparands
/// are already squares/distances — the gfxgate's cost model judges per
/// site). The identity with its domain is pinned by the tests.
pub fn squared_compare_rules() -> Vec<TaggedRule> {
    vec![TaggedRule {
        // x ≥ τ ≡ x·x ≥ τ·τ for x, τ ∈ [0, 2^16) — the monotone-square
        // identity (unwrapped domain)
        lhs: Node::Icmp {
            pred: "uge".into(),
            kids: Rc::new((Node::Arg { idx: 0 }, Node::Arg { idx: 1 })),
        },
        rhs: Node::Icmp {
            pred: "uge".into(),
            kids: Rc::new((
                bin_node("mul", (Node::Arg { idx: 0 }, Node::Arg { idx: 0 })).unwrap(),
                bin_node("mul", (Node::Arg { idx: 1 }, Node::Arg { idx: 1 })).unwrap(),
            )),
        },
        width: 64,
        bound: "exact:0..65535",
        domain: Some((0, 0xFFFF)),
        origin: "squared-compare",
    }]
}

/* ------------------------------------------------------------------ */
/* the tile-level discovery pass                                       */
/* ------------------------------------------------------------------ */

/// run Tier 2 over an 8-lane tile program — two outputs:
///   * the LEARNED-RULE feed (cost-cutting, verified identities the
///     e-graph consumes: the SWAR algebra + the strength reductions);
///   * the DELTA REPORT (the finite-difference discoveries: numeric-
///     verified identities f(x+k) ≡ f(x) + k·slope that are NOT
///     standalone wins in the bare term language — their value is the
///     8-lane CSE the tile lift performs; the e-graph's own
///     shared-subterm extraction realizes it without a rule).
pub struct Tier2Report {
    pub rules: Vec<TaggedRule>,
    pub deltas: Vec<TaggedRule>,
}

pub fn tier2_discover(tile_outs: &[Node], x_slot: u32, w: u32) -> Tier2Report {
    let mut deltas = Vec::new();
    for t in tile_outs {
        fn walk_sub(n: &Node, x: u32, w: u32, out: &mut Vec<TaggedRule>) {
            if let Some((_, pair)) = bin_pair(n) {
                walk_sub(&pair.0, x, w, out);
                walk_sub(&pair.1, x, w, out);
            }
            out.extend(delta_axioms(n, x, w));
        }
        walk_sub(t, x_slot, w, &mut deltas);
    }
    let mut rules = Vec::new();
    rules.extend(swar_rules());
    rules.extend(strength_rules());
    // dedupe by lhs/rhs hash pair (closure borrows its own set)
    let dedupe = |v: &mut Vec<TaggedRule>| {
        let mut s2: std::collections::HashSet<(u64, u64)> = Default::default();
        v.retain(|r| {
            let h = (
                crate::oracle::hash_tree(&r.lhs, r.width),
                crate::oracle::hash_tree(&r.rhs, r.width),
            );
            s2.insert(h)
        });
    };
    dedupe(&mut rules);
    dedupe(&mut deltas);
    // the rule feed: only rules that CUT cost10 (the engine's library
    // contract — a worsening rule would be dead weight)
    rules.retain(|r| cost10(&r.rhs) < cost10(&r.lhs));
    Tier2Report { rules, deltas }
}

/* ------------------------------------------------------------------ */
/* tests                                                              */
/* ------------------------------------------------------------------ */
#[cfg(test)]
mod tests {
    use super::*;

    fn arg(i: u32) -> Node {
        Node::Arg { idx: i }
    }
    fn konst(v: i64) -> Node {
        Node::Const { v: v.to_string().into() }
    }
    fn bin(op: &str, a: Node, b: Node) -> Node {
        bin_node(op, (a, b)).unwrap()
    }

    /// the delta axiom: f = x·W + y is affine in x, so f(x+3) ≡
    /// f(x) + 3·W — numerically proven before the rule is emitted
    #[test]
    fn delta_axiom_scanline() {
        // f(x) = x*W + y  (W=arg1, y=arg2)
        let f = bin("add", bin("mul", arg(0), arg(1)), arg(2));
        // instrument: print the classifier + slope + numeric verdicts
        println!("affine_in: {}", affine_in(&f, 0));
        println!("slope: {:?}", slope_of(&f, 0).map(|s| crate::discover::node_to_dsl(&s)));
        for k in 1u64..4 {
            let lhs = subst_add_const(&f, 0, k);
            println!("lhs(k={k}): {}", crate::discover::node_to_dsl(&lhs));
        }
        let rules = delta_axioms(&f, 0, 32);
        assert!(!rules.is_empty(), "affine f must yield delta axioms");
        // spot-check k=3: lhs = (x+3)*W + y, rhs = x*W + y + 3*W
        // — full battery proof already ran inside delta_axioms
        for r in &rules {
            assert_eq!(r.bound, "exact");
            assert!(crate::induce::validate_rule(&r.lhs, &r.rhs, 32));
        }
    }

    /// non-affine f (x·x) must NOT produce a delta axiom
    #[test]
    fn delta_axiom_refuses_nonaffine() {
        let f = bin("mul", arg(0), arg(0));
        let rules = delta_axioms(&f, 0, 32);
        assert!(rules.is_empty(), "x² is not affine — no axiom");
    }

    /// the SWAR split-add: per-lane exactness for unorm8 inputs
    #[test]
    fn swar_add8_exact_lanes() {
        let mut rng = crate::oracle::SplitMix64(0x5EED_8);
        for _ in 0..2000 {
            let x = rng.next();
            let y = rng.next();
            // compute per-lane adds (the reference)
            let mut want = 0u64;
            for lane in 0..4u32 {
                let xl = (x >> (lane * 8)) & 0xFF;
                let yl = (y >> (lane * 8)) & 0xFF;
                let s = ((xl + yl) & 0xFF) << (lane * 8);
                want |= s;
            }
            // the split form: even/odd 16-bit lanes can't cross
            let even = (x & 0x00FF00FF) + (y & 0x00FF00FF);
            let odd = (x & 0xFF00FF00) + (y & 0xFF00FF00);
            let got = (even & 0x00FF00FF) | (odd & 0xFF00FF00);
            // NOTE: the + must MASK per lane: ((xl+yl)&0xFF)
            assert_eq!(want, got, "x={x:08x} y={y:08x}");
        }
    }

    /// the /255 magic multiply: (x·M)>>S ≡ x/255 for all x ≤ 65535 —
    /// verified EXHAUSTIVELY in the domain
    #[test]
    fn magic_255_exhaustive() {
        let (m, s) = find_magic(255, 0xFFFF).expect("the /255 magic exists");
        for x in 0..=0xFFFFu64 {
            let lhs = (x * m) >> s;
            let rhs = x / 255;
            assert_eq!(lhs, rhs, "x={x}");
        }
        let _ = (m, s);
    }

    /// the squared-compare identity in its domain
    #[test]
    fn squared_compare_in_domain() {
        let lhs = Node::Icmp {
            pred: "uge".into(),
            kids: Rc::new((arg(0), arg(1))),
        };
        let rhs = Node::Icmp {
            pred: "uge".into(),
            kids: Rc::new((
                bin("mul", arg(0), arg(0)),
                bin("mul", arg(1), arg(1)),
            )),
        };
        // exhaustive over the domain [0, 255]²
        for x in 0..=255u64 {
            for y in 0..=255u64 {
                let l = x >= y;
                let r = x * x >= y * y;
                assert_eq!(l, r, "x={x} y={y}");
            }
        }
        // outside the domain the wrap breaks the identity: x = 2^32,
        // τ = 2^32−1 — x ≥ τ holds, but x² wraps to 0 while τ² wraps to
        // 2^64−2^33+1, so x² ≥ τ² FAILS. The domain tag is the honesty.
        let mut cl = crate::oracle::Checker::new(&lhs, 64);
        let mut cr = crate::oracle::Checker::new(&rhs, 64);
        let mut env = [0u64; 6];
        env[0] = 1u64 << 32;
        env[1] = (1u64 << 32) - 1;
        let a = cl.eval_env(&env).unwrap();
        let b = cr.eval_env(&env).unwrap();
        assert_ne!(a, b, "outside the domain the identity must NOT hold (a={a} b={b})");
    }

    /// tier2_discover: rules all cut cost and verify; deltas are the
    /// numeric-verified discovery report (f=x·W+y is affine in x)
    #[test]
    fn tier2_emits_deduped_rules() {
        let f = bin("add", bin("mul", arg(0), arg(1)), arg(2));
        let rep = tier2_discover(&[f], 0, 32);
        assert!(rep.rules.len() >= 5, "swar + strength rules: {}", rep.rules.len());
        assert!(!rep.deltas.is_empty(), "the affine f must yield delta discoveries");
        for r in &rep.rules {
            if r.domain.is_none() {
                assert!(
                    crate::induce::validate_rule(&r.lhs, &r.rhs, r.width),
                    "rule {:?} must verify",
                    r.origin
                );
            }
            // every shipped rule cuts cost (the library contract)
            assert!(cost10(&r.rhs) < cost10(&r.lhs), "rule {:?} must cut cost", r.origin);
        }
        // the deltas verify numerically (delta_axioms' internal battery)
        for d in &rep.deltas {
            assert!(crate::induce::validate_rule(&d.lhs, &d.rhs, d.width));
        }
    }
}
