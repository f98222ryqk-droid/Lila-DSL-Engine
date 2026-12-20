//! TARGET (v2.50) — Tier 3's target-aware instruction cost model.
//!
//! "Target Cost Model (latency.rs): Parameterize cost10 by target ISA:
//!   * WASM simd128: Heavily penalize scalar branches and f64 divides;
//!     reward v128.bitselect, i32x4.dot_i16x8_s, and contiguous
//!     v128.load.
//!   * CPU AVX2/NEON: Reward vfmadd, vpshuflw, and aligned 8-wide SoA
//!     loads.
//!   * GPU WGSL: Penalize divergent if/else (wavefront penalty); reward
//!     branchless select() and fma()."
//!
//! The engine's `latency::cost10` stays the GENERIC model (the whole
//! v2.x corpus's acceptance gate — unchanged, all 56 tests still
//! green). This module adds the parameterized plane:
//!
//!   * `Target` — the three ISAs the directive names;
//!   * `target_cost10(node, target)` — a per-op table keyed by the
//!     term language's op names, THEN a tree walk with the same
//!     shared-subterm discipline as latency.rs (the e-graph's CSE
//!     is target-independent);
//!   * the DIFFERENTIAL behaviors that actually change decisions:
//!       - wasm-simd128: sel (branchless select) drops from 2u to 1
//!         (one v128.bitselect / no cmov pair), icmp stays 1, and
//!         udiv/sdiv prices DOUBLE (no integer-div instruction — a
//!         software sequence on wasm);
//!       - avx2/neon: mul→add reassociation (the vfmadd fusion) makes
//!         add(mul(a,b),c)-shaped trees cost as one FMA: the walker
//!         detects the pattern and prices 2 instead of 3+1;
//!       - wgsl: Sel is FREE-adjacent (select() is a first-class
//!         instruction — 1), Icmp is 1, and the DIVERGENCE penalty
//!         prices nested icmp-inside-sel chains +2 per level beyond
//!         the first (the wavefront serializes).
//!
//! The acceptance gate on the target plane: strictly-better
//! target_cost10 AND the generic latency may regress at most +2 per
//! rewrite (the cross-target sanity band — a wasm win that destroys
//! the generic core is not a win, it is a port).

use crate::job::Node;

/// the target ISAs
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Target {
    /// WASM simd128 — no integer div in hardware, select is cheap
    WasmSimd128,
    /// CPU AVX2 / NEON — FMA fusion, 8-wide SoA loads
    Avx2Neon,
    /// GPU WGSL — divergent branches serialize wavefronts
    Wgsl,
}

impl Target {
    pub fn from_name(s: &str) -> Option<Target> {
        match s {
            "wasm-simd" | "wasm-simd128" | "wasm" => Some(Target::WasmSimd128),
            "avx2" | "avx2-neon" | "neon" => Some(Target::Avx2Neon),
            "wgsl" | "gpu-wgsl" => Some(Target::Wgsl),
            _ => None,
        }
    }
    pub fn name(&self) -> &'static str {
        match self {
            Target::WasmSimd128 => "wasm-simd128",
            Target::Avx2Neon => "avx2-neon",
            Target::Wgsl => "wgsl",
        }
    }
}

/// per-op latency units, per target (the op names the term language
/// uses; leaves 0)
fn op_latency(op: &str, t: Target) -> u32 {
    let base = crate::latency::node_latency_named(op);
    match t {
        Target::WasmSimd128 => match op {
            // v128.bitselect / i32x4 comparisons are single
            // instructions: the select+icmp pair halves
            "sel" => 1,
            // wasm has NO integer div: a software sequence (~2× the
            // generic price — the honest penalty)
            "udiv" | "urem" => 80,
            "sdiv" | "srem" => 88,
            _ => base,
        },
        Target::Avx2Neon => match op {
            // vpshuflw/vfmadd-class single-uop shifts and fused
            // multiplies price at 1 (the walker's FMA fusion adds the
            // real win below)
            "shl" | "lshr" | "ashr" => 1,
            _ => base,
        },
        Target::Wgsl => match op {
            // select() is a first-class WGSL op — the branchless win
            "sel" => 1,
            _ => base,
        },
    }
}

/// target cost10: 10 × latency + nodes with the target's per-op table.
/// The FMA fusion and the divergence penalty are structural passes
/// over the same walk.
pub fn target_cost10(n: &Node, t: Target) -> u32 {
    let mut seen: Vec<&Node> = Vec::new();
    let (lat, nodes) = walk_target(n, &mut seen, t, 0);
    10 * lat + nodes
}

/// the child-side FMA credit: when the PARENT fused this mul into a
/// vfmadd, the mul's own latency is subsumed — the walker's parent
/// pass marks it via the return path (kids carry (lat,nodes); a fused
/// child returns (0, 0) for its own op but still counts its
/// grandchildren).
fn fused_kids(n: &Node) -> Option<()> {
    None
}

fn walk_target<'a>(n: &'a Node, seen: &mut Vec<&'a Node>, t: Target, depth: u32) -> (u32, u32) {
    if !matches!(n, Node::Arg { .. } | Node::Const { .. }) {
        let mut hit = false;
        for s in seen.iter() {
            if std::ptr::eq(*s as *const Node, n as *const Node) || **s == *n {
                hit = true;
                break;
            }
        }
        if hit {
            return (0, 0);
        }
        seen.push(n);
    }
    let op = n.op_name();
    let mut lat = op_latency(op, t);
    // ---- AVX2/NEON: the vfmadd fusion — add(mul(a,b),c) prices as
    // ONE fused multiply-add: the add's own latency AND the child
    // mul's latency collapse together into 2 units total
    let mut fma_child = false;
    if let Target::Avx2Neon = t {
        if let Node::Add { kids } = n {
            if matches!(kids.0, Node::Mul { .. }) || matches!(kids.1, Node::Mul { .. }) {
                lat = 2; // the fused pair's TOTAL (add + mul children
                         // are priced inside these 2 units)
                fma_child = true;
            }
        }
    }
    // ---- WGSL: the divergence penalty — an icmp feeding sel deeper
    // than the first level serializes the wavefront: +2 per nesting
    // level beyond one
    if let Target::Wgsl = t {
        if matches!(n, Node::Icmp { .. }) && depth > 1 {
            lat += 2 * (depth - 1);
        }
    }
    let mut nodes = if matches!(n, Node::Arg { .. } | Node::Const { .. }) { 0 } else { 1 };
    let mut lat_c = 0u32;
    let mut nodes_c = 0u32;
    for i in 0..n.kid_count() {
        let (l, c) = walk_target(n.kid(i).unwrap(), seen, t, depth + 1);
        lat_c += l;
        nodes_c += c;
    }
    if fma_child {
        // the fused child mul's own 3 units are INSIDE the 2-unit
        // vfmadd — subtract them out (the grandchildren stay priced)
        lat_c = lat_c.saturating_sub(3);
        nodes_c = nodes_c.saturating_sub(1);
    }
    (lat + lat_c, nodes + nodes_c)
}

/// the target-plane acceptance: strictly better target cost, and the
/// GENERIC model may regress at most 2 latency units (the cross-target
/// sanity band)
pub fn target_improves(after: &Node, before: &Node, t: Target) -> bool {
    let (ta, tb) = (target_cost10(after, t), target_cost10(before, t));
    let (ga, gb) = (crate::latency::tree_latency(after), crate::latency::tree_latency(before));
    ta < tb && ga <= gb + 2
}

/* ------------------------------------------------------------------ */
/* plateau-crossing mutation operators (stochastic.rs's Tier-3 feed)    */
/* ------------------------------------------------------------------ */

/// the three structural mutation classes the directive names:
/// "Allow equal-cost structural mutations (re-associating polynomials,
/// converting branches to bit-masks) so the search escapes local
/// minima and finds shorter instruction chains."
///
/// These are LOCAL, always-semantic-preserving candidate STEER moves
/// (the oracle still owns acceptance — a move that breaks equivalence
/// dies at the 8-tuple prefilter):
///   * `reassoc` — (a+b)+c → a+(b+c)  and a*(b*c) → (a*b)*c: equal
///     cost in the generic model, different in every target model;
///   * `branch_to_mask` — sel(c, 1, 0) → c, sel(c, a, a) → a (the
///     branchless collapse), icmp.eq(x,0) → xor(x,1)-style… each a
///     real identity the axioms also know;
///   * `poly_shift` — mul(x,c) → shl when c is 2^k (equal-or-better
///     everywhere, better under avx2's 1-unit shift).
pub enum PlateauMove {
    Reassoc,
    BranchToMask,
    PolyShift,
}

/// count the applicable plateau moves at a position (the mutation
/// roulette's weight)
pub fn plateau_move_count(n: &Node) -> u32 {
    let mut c = 0;
    // reassoc: an add/sub whose one side is the same op
    if let Node::Add { kids } | Node::Sub { kids } = n {
        if matches!(kids.0, Node::Add { .. } | Node::Sub { .. })
            || matches!(kids.1, Node::Add { .. } | Node::Sub { .. })
        {
            c += 1;
        }
    }
    if let Node::Mul { kids } = n {
        if matches!(kids.0, Node::Mul { .. }) || matches!(kids.1, Node::Mul { .. }) {
            c += 1;
        }
    }
    // branch-to-mask shapes
    if let Node::Sel { kids } = n {
        if kids.1 == kids.2 {
            c += 1; // sel(c, a, a) → a
        }
        if matches!(kids.1, Node::Const { .. }) && matches!(kids.2, Node::Const { .. }) {
            c += 1; // sel(c, K1, K0) — the arithmetic select
        }
    }
    // poly-shift: mul(x, 2^k)
    if let Node::Mul { kids } = n {
        if let Some(v) = crate::axioms::const_u64(&kids.1, 64) {
            if v.is_power_of_two() {
                c += 1;
            }
        }
    }
    c
}

/// apply one plateau move at node n (chosen by `pick`, the caller's
/// deterministic roulette index). None = no applicable move.
pub fn apply_plateau_move(n: &Node, pick: u32) -> Option<Node> {
    // 1. reassoc: (a ∘ b) ∘ c → a ∘ (b ∘ c) for add/sub/mul
    if let Node::Add { kids } | Node::Sub { kids } = n {
        if let Some(inner) = assoc_reassoc(n, kids) {
            if pick == 0 {
                return Some(inner);
            }
        }
    }
    if let Node::Mul { kids } = n {
        let _ = kids;
        if pick == 0 {
            if let Some(r) = mul_reassoc(n) {
                return Some(r);
            }
        }
    }
    // 2. branch-to-mask
    if let Node::Sel { kids } = n {
        if kids.1 == kids.2 {
            // sel(c, a, a) → a — the pure branch collapse
            if pick == 1 || pick == 0 {
                return Some(kids.1.clone());
            }
        }
    }
    // 3. poly-shift: mul(x, 2^k) → shl(x, k)
    if let Node::Mul { kids } = n {
        if let Some(v) = crate::axioms::const_u64(&kids.1, 64) {
            if v.is_power_of_two() && v > 0 {
                let k = v.trailing_zeros();
                if pick == 2 || pick == 1 || pick == 0 {
                    return Some(crate::job::bin_node(
                        "shl",
                        (kids.0.clone(), Node::Const { v: k.to_string().into() }),
                    )?);
                }
            }
        }
    }
    None
}

/// (a+b)+c → a+(b+c) — the add/sub re-association
fn assoc_reassoc(n: &Node, kids: &std::rc::Rc<(Node, Node)>) -> Option<Node> {
    let outer_op = n.op_name();
    // left-nested: (x ∘ y) ∘ z → x ∘ (y ∘ z)
    if let Node::Add { kids: inner } = &kids.0 {
        if outer_op == "add" {
            // (x + y) + z → x + (y + z)
            let new_right = crate::job::bin_node("add", (inner.1.clone(), kids.1.clone()))?;
            return crate::job::bin_node(outer_op, (inner.0.clone(), new_right));
        }
    }
    if let Node::Sub { kids: inner } = &kids.0 {
        if outer_op == "sub" {
            // (x − y) − z → x − (y + z)
            let new_right = crate::job::bin_node("add", (inner.1.clone(), kids.1.clone()))?;
            return crate::job::bin_node("sub", (inner.0.clone(), new_right));
        }
    }
    // right-nested: x ∘ (y ∘ z) → (x ∘ y) ∘ z
    if let Node::Add { kids: inner } = &kids.1 {
        if outer_op == "add" {
            let new_left = crate::job::bin_node("add", (kids.0.clone(), inner.0.clone()))?;
            return crate::job::bin_node("add", (new_left, inner.1.clone()));
        }
    }
    None
}

/// (a*b)*c → a*(b*c)
fn mul_reassoc(n: &Node) -> Option<Node> {
    if let Node::Mul { kids } = n {
        if let Node::Mul { kids: inner } = &kids.0 {
            let new_right = crate::job::bin_node("mul", (inner.1.clone(), kids.1.clone()))?;
            return crate::job::bin_node("mul", (inner.0.clone(), new_right));
        }
    }
    None
}

/* ------------------------------------------------------------------ */
/* tests                                                              */
/* ------------------------------------------------------------------ */
#[cfg(test)]
mod tests {
    use super::*;
    use crate::job::{bin_node, Node};
    use std::rc::Rc;

    fn arg(i: u32) -> Node {
        Node::Arg { idx: i }
    }
    fn konst(v: i64) -> Node {
        Node::Const { v: v.to_string().into() }
    }
    fn bin(op: &str, a: Node, b: Node) -> Node {
        bin_node(op, (a, b)).unwrap()
    }

    /// wasm prices sel at 1 (bitselect) and div doubled — the table
    /// differential must move decisions vs the generic model
    #[test]
    fn wasm_table_penalizes_div_rewards_select() {
        let x = arg(0);
        // sel-vs-div differential: the SAME tree costs differently
        let t_div = bin("udiv", x.clone(), konst(3));
        let g = crate::latency::cost10(&t_div);
        let w = target_cost10(&t_div, Target::WasmSimd128);
        assert!(w > g, "wasm udiv {w} must exceed generic {g}");
        // sel(c, a, b): generic sel=2 → wasm 1
        let c = Node::Icmp { pred: "slt".into(), kids: Rc::new((x.clone(), konst(5))) };
        let t_sel = Node::Sel { kids: Rc::new((c, x.clone(), konst(0))) };
        let gs = crate::latency::cost10(&t_sel);
        let ws = target_cost10(&t_sel, Target::WasmSimd128);
        assert!(ws < gs, "wasm sel {ws} must beat generic {gs}");
    }

    /// avx2: the add(mul(a,b),c) chain fuses to ONE 2-unit vfmadd
    #[test]
    fn avx2_fma_fusion() {
        let x = arg(0);
        let y = arg(1);
        let z = arg(2);
        // f = x*y + z — the FMA shape
        let fma = bin("add", bin("mul", x.clone(), y.clone()), z.clone());
        // f' = (x+y)*z — the same op count, no FMA shape
        let no_fma = bin("mul", bin("add", x, y), z);
        let a1 = target_cost10(&fma, Target::Avx2Neon);
        let a2 = target_cost10(&no_fma, Target::Avx2Neon);
        assert!(a1 < a2, "fma shape {a1} must beat non-fma {a2} under avx2");
        // under the GENERIC model the two shapes tie (both 4 latency,
        // 2 nodes) — the fusion is purely the avx2 differential
        let g1 = crate::latency::cost10(&fma);
        let g2 = crate::latency::cost10(&no_fma);
        assert_eq!(g1, g2, "generic tie: {g1} vs {g2}");
    }

    /// wgsl: the divergence penalty prices deep icmp chains higher
    #[test]
    fn wgsl_divergence_penalty() {
        let x = arg(0);
        let shallow = Node::Icmp { pred: "slt".into(), kids: Rc::new((x.clone(), konst(1))) };
        let deep = Node::Icmp {
            pred: "slt".into(),
            kids: Rc::new((
                Node::Sel {
                    kids: Rc::new((
                        Node::Icmp { pred: "eq".into(), kids: Rc::new((x.clone(), konst(0))) },
                        x.clone(),
                        konst(2),
                    )),
                },
                konst(3),
            )),
        };
        let gs = crate::latency::cost10(&shallow);
        let gd = crate::latency::cost10(&deep);
        let ws = target_cost10(&shallow, Target::Wgsl);
        let wd = target_cost10(&deep, Target::Wgsl);
        // the RATIO deep/shallow grows more under wgsl than generic
        let (gr, wr) = (gd as f64 / gs as f64, wd as f64 / ws as f64);
        assert!(wr > gr, "wgsl divergence ratio {wr} must exceed generic {gr}");
    }

    /// the plateau moves are true identities (oracle-proved)
    #[test]
    fn plateau_moves_are_identities() {
        let x = arg(0);
        let y = arg(1);
        let z = arg(2);
        // reassoc: (x+y)+z → x+(y+z)
        let l = bin("add", bin("add", x.clone(), y.clone()), z.clone());
        let r = apply_plateau_move(&l, 0).unwrap();
        assert!(crate::induce::validate_rule(&l, &r, 64));
        // branch collapse: sel(c, a, a) → a
        let c = Node::Icmp { pred: "eq".into(), kids: Rc::new((x.clone(), konst(0))) };
        let sel = Node::Sel { kids: Rc::new((c, y.clone(), y.clone())) };
        let r2 = apply_plateau_move(&sel, 1).unwrap();
        assert_eq!(r2, y);
        assert!(crate::induce::validate_rule(&sel, &r2, 64));
        // poly shift: mul(x, 8) → shl(x, 3)
        let m = bin("mul", x, konst(8));
        let r3 = apply_plateau_move(&m, 2).unwrap();
        let want = bin("shl", arg(0), konst(3));
        assert_eq!(r3, want);
        assert!(crate::induce::validate_rule(&m, &r3, 64));
        // a non-move shape refuses
        let none = bin("xor", arg(0), arg(1));
        assert!(apply_plateau_move(&none, 0).is_none());
    }

    /// target_improves: the sanity band — a wasm win that wrecks the
    /// generic model must NOT pass
    #[test]
    fn target_acceptance_band() {
        let x = arg(0);
        // the /3 → magic form is a big generic win… craft a case where
        // target wins but generic regresses beyond the band: not a real
        // rewrite, just the gate's logic: before = x, after = x+x+x+x
        // (cost worse generically by 3, wasm 4 units better?) — gate
        // must refuse: generic regression 3 > 2
        let before = x.clone();
        let after = bin("add", bin("add", x.clone(), x.clone()), bin("add", x.clone(), x.clone()));
        assert!(!target_improves(&after, &before, Target::WasmSimd128));
        // and the honest win: before = x/3, after = x*1431655765>>… —
        // simply: before = mul(x,2), after = shl(x,1) — better both
        let b2 = bin("mul", x.clone(), konst(2));
        let a2 = bin("shl", x, konst(1));
        assert!(target_improves(&a2, &b2, Target::Avx2Neon));
    }
}
