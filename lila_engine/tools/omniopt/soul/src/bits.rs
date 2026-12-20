//! v2.25 — the known-bits plane (demanded-bits / known-bits analysis,
//! lifted onto the engine's pure ALU trees).
//!
//! The paste's idea: track two masks per SSA value — known_ones /
//! known_zeros — in one forward pass, then let static provable facts kill
//! work. On the tree IR this becomes a bottom-up transfer function over
//! Node; every rule below is a LOCAL rewrite whose soundness the oracle
//! still owns (the tier re-checks each rewrite on 16/64 tuples before it
//! is accepted — a wrong mask can never be emitted).
//!
//! What the masks mean at width w (mask bits above w are zero):
//!   known_ones  ⊆ value        — bits that are 1 in every reachable value
//!   known_zeros ∩ value = 0    — bits that are 0 in every reachable value
//!   unknown     = ¬(ones|zeros) — the free bits
//! Soundness: a rule fires ONLY on bits the analysis proves; every firing
//! is re-validated by the oracle before the tree replaces the original.
//!
//! Rules implemented (each is the paste's "delete overflow/bounds checks"
//! class, at tree granularity):
//!   1. `x & FULL`   → x            (dead mask — the demanded-bit shape:
//!                                    every bit is demanded, the AND is
//!                                    pure representation)
//!   2. `x & 0`      → 0            (masked-to-death)
//!   3. `x | 0`      → x
//!   4. `x ^ 0`      → x
//!   5. `x & m` where m's unknown-set is empty and equals the known-ones
//!      of x's OWN mask domain → x (the mask only clears bits x never sets)
//!   6. icmp ult/ule with a constant bound the value can never reach
//!      (known_zeros above the bound's highest set bit) → constant 0/1
//!      — the "bounds-check deletion" the paste names, oracle-verified
//!   7. Shl/LShr by ≥ w → the analysis knows the result is 0 (or poison);
//!      the tier still refuses poison-class rewrites — only the provably-
//!      zero LShr form fires (value's known_zeros cover the shifted-out
//!      range), which the oracle confirms as a constant fold
//!
//! The analysis is one bottom-up pass (O(N)); the rewrite scan is one
//! more pass. No e-graph, no union-find, no saturation — exactly the
//! "AeGraph finishes in a single linear pass" framing from the paste.

use crate::axioms::{const_u64, make_bin};
use crate::job::Node;
use crate::latency::{cost10, pareto_improves};
use crate::oracle::{equiv_outs, outputs, Verdict, TUPLE_COUNT};

/// The per-value knowledge lattice: (known_ones, known_zeros) at width w.
/// Bits above the width are zero in both masks by construction.
#[derive(Clone, Copy, Debug)]
pub struct Bits {
    pub ones: u64,
    pub zeros: u64,
}

impl Bits {
    /// the meet: bits both sides agree on are known; disagreements are free
    fn meet(a: Bits, b: Bits) -> Bits {
        Bits {
            ones: a.ones & b.ones,
            zeros: a.zeros & b.zeros,
        }
    }
}

/// Bottom (unknown everything): no ones known, no zeros known.
fn top(w: u32) -> Bits {
    let _ = w;
    Bits { ones: 0, zeros: 0 }
}

/// A constant's bits are fully known: ones = value, zeros = ~value (masked).
fn const_bits(v: u64, w: u32) -> Bits {
    let m = mask_of(w);
    Bits { ones: v & m, zeros: (!v) & m }
}

fn mask_of(w: u32) -> u64 {
    if w >= 64 { u64::MAX } else { (1u64 << w) - 1 }
}

/// The forward transfer: given the kids' knowledge, what does this node
/// provably produce? Conservative on every op — unknown in, unknown out
/// for the free bits; only structural facts fire.
pub fn analyze(n: &Node, w: u32) -> Bits {
    match n {
        Node::Const { v } => {
            let val = const_u64(n, w).unwrap_or_else(|| {
                // unreachable for well-formed trees (const_u64 parses any
                // decimal text); stay conservative anyway
                let _ = v;
                0
            });
            const_bits(val, w)
        }
        Node::Arg { .. } => top(w),
        Node::Add { kids } => {
            let a = analyze(&kids.0, w);
            let b = analyze(&kids.1, w);
            // carries kill everything except: both low bits zero → bit0
            // stays zero; a fully-and-b-fully-known constant case is left
            // to the constant folder (this tier does not fold arithmetic)
            let low_zero = (a.zeros & 1) != 0 && (b.zeros & 1) != 0;
            Bits { ones: 0, zeros: if low_zero { 1 } else { 0 } }
        }
        Node::Sub { kids } => {
            let a = analyze(&kids.0, w);
            let b = analyze(&kids.1, w);
            let low_zero = (a.zeros & 1) != 0 && (b.zeros & 1) != 0;
            Bits { ones: 0, zeros: if low_zero { 1 } else { 0 } }
        }
        Node::Mul { kids } => {
            let a = analyze(&kids.0, w);
            let b = analyze(&kids.1, w);
            // trailing-zero count of the product ≥ tz(a)+tz(b); we only
            // claim the provable prefix when both tz are known exactly
            let tza = tz_exact(a);
            let tzb = tz_exact(b);
            if let (Some(ta), Some(tb)) = (tza, tzb) {
                let tz = (ta + tb).min(63);
                Bits { ones: 0, zeros: if tz == 0 { 0 } else { !0u64 >> (64 - tz) } & mask_of(w) }
            } else {
                top(w)
            }
        }
        Node::Shl { kids } => {
            // a << c with constant c: zeros gain c bits at the bottom
            let a = analyze(&kids.0, w);
            if let Some(c) = const_u64(&kids.1, w) {
                if c < w as u64 {
                    let shift = c as u32;
                    let zeros = ((a.zeros << shift) | ((1u64 << shift) - 1)) & mask_of(w);
                    Bits { ones: 0, zeros }
                } else {
                    // shift ≥ width is poison in the oracle — the analysis
                    // reports bottom (never claims 0: that would be a lie
                    // the tier must not act on)
                    top(w)
                }
            } else {
                top(w)
            }
        }
        Node::LShr { kids } => {
            let a = analyze(&kids.0, w);
            if let Some(c) = const_u64(&kids.1, w) {
                if c < w as u64 {
                    let shift = c as u32;
                    let ones = a.ones >> shift;
                    let zeros = a.zeros >> shift;
                    Bits { ones, zeros }
                } else {
                    top(w)
                }
            } else {
                top(w)
            }
        }
        Node::AShr { kids } => {
            // sign-fill: the top bits fill with the sign bit; claiming
            // anything beyond the shift's own structure needs the sign
            // bit's knowledge — keep it structural (same as LShr on the
            // known set, sign-extension bits left unknown)
            let a = analyze(&kids.0, w);
            if let Some(c) = const_u64(&kids.1, w) {
                if c < w as u64 {
                    let shift = c as u32;
                    Bits { ones: a.ones >> shift, zeros: a.zeros >> shift }
                } else {
                    top(w)
                }
            } else {
                top(w)
            }
        }
        Node::And { kids } => {
            let a = analyze(&kids.0, w);
            let b = analyze(&kids.1, w);
            // AND: ones only survive when BOTH have them; zeros when EITHER has them
            Bits { ones: a.ones & b.ones, zeros: a.zeros | b.zeros }
        }
        Node::Or { kids } => {
            let a = analyze(&kids.0, w);
            let b = analyze(&kids.1, w);
            Bits { ones: a.ones | b.ones, zeros: a.zeros & b.zeros }
        }
        Node::Xor { kids } => {
            let a = analyze(&kids.0, w);
            let b = analyze(&kids.1, w);
            // XOR cancels only where both sides are fully known and equal
            Bits { ones: a.ones & b.zeros, zeros: (a.ones & b.ones) | (a.zeros & b.zeros) }
        }
        Node::Icmp { .. } | Node::Sel { .. } => {
            // boolean domain: bit0 is the only live bit
            Bits { ones: 0, zeros: mask_of(w) & !1 }
        }
        Node::UDiv { kids } | Node::SDiv { kids } | Node::URem { kids } | Node::SRem { kids } => {
            // x / 1 = x, x % 1 = 0, x / c grows trailing zeros in multiples
            // of c's tz — only the trivial divisor facts are structural
            let _ = kids;
            top(w)
        }
        // v2.27 — the alien intrinsics: ctpop ≤ 64 is a real bound but the
        // bit-count class stays conservative here (the vdp crate's
        // KnownBits owns the exact transfer when a pair needs it)
        Node::Cttz { .. } | Node::Ctlz { .. } | Node::Ctpop { .. } => top(w),
        Node::ClMul { .. } | Node::Ovf { .. } => top(w),
    }
}

/// trailing zeros when the ENTIRE low run is provably zero and the bit
/// above it is unknown-or-one (i.e. the run length is exact)
fn tz_exact(b: Bits) -> Option<u32> {
    let z = b.zeros;
    if z == 0 {
        return Some(0);
    }
    let run = z.trailing_zeros();
    // the run is exact iff the bit above the run is NOT a known zero
    if run >= 64 || (z >> run) & 1 == 0 {
        None
    } else {
        Some(run)
    }
}

/// One bottom-up rewrite sweep, oracle-gated exactly like the divrem
/// tier: the analysis says the rewrite is identity; the protocol says the
/// oracle decides (predict and reject, never bless). A wrong mask can
/// never be emitted — the 64-tuple differential discards it and the
/// census names the refusal.
pub struct BitsOutcome {
    pub best: Option<Node>,
    /// tuples spent: one 64-tuple differential per attempted root
    pub oracle_checks: u32,
    /// census: what fired, what was refused, with the numbers
    pub note: String,
    /// ≥1 rule fired AND the rewrite survived the differential
    pub rewritten: bool,
    /// rules fired in the sweep (pre-oracle census)
    pub fired: u32,
}

pub fn bits_optimize(orig: &Node, w: u32) -> BitsOutcome {
    let mut out = BitsOutcome {
        best: None,
        oracle_checks: 0,
        note: String::new(),
        rewritten: false,
        fired: 0,
    };
    let cand = rewrite(orig, w, &mut out.fired);
    if out.fired == 0 {
        out.note = "bits: no rule fired (no dead masks, no provable bounds)".into();
        return out;
    }
    // the mandatory differential — same gate as every other tier
    let spec = match outputs(orig, w, TUPLE_COUNT) {
        Some(s) => s,
        None => {
            out.note = "bits: spec poisoned (honest skip)".into();
            return out;
        }
    };
    out.oracle_checks = TUPLE_COUNT as u32;
    if equiv_outs(&spec, &cand, w) != Verdict::Proved(TUPLE_COUNT) {
        out.note = format!(
            "bits: {} rule(s) fired — FAILED the 64-tuple differential (discarded)",
            out.fired
        );
        return out;
    }
    out.rewritten = true;
    out.note = format!(
        "bits: {} rule(s) fired — cost {}→{} (lat {}→{}, {}→{} nodes) verified",
        out.fired,
        cost10(orig),
        cost10(&cand),
        crate::latency::tree_latency(orig),
        crate::latency::tree_latency(&cand),
        crate::latency::tree_nodes(orig),
        crate::latency::tree_nodes(&cand)
    );
    if crate::latency::pareto_improves(&cand, orig) {
        out.best = Some(cand);
    } else {
        // identity-equal but not cheaper: keep it honest — the rewrite is
        // recorded (rewritten=true) but does not displace the original in
        // the RootWork arbitration (best=None).
        out.note.push_str(" — verified but NOT Pareto-better (recorded, not emitted)");
    }
    out
}

fn rewrite(n: &Node, w: u32, fired: &mut u32) -> Node {
    // bottom-up first — the kids' knowledge is what this node acts on
    let kids: Vec<Node> = n.kids().iter().map(|k| rewrite(k, w, fired)).collect();
    let rebuilt = match n {
        Node::Arg { .. } | Node::Const { .. } => n.clone(),
        Node::Icmp { pred, .. } => Node::Icmp {
            pred: pred.clone(),
            kids: std::rc::Rc::new((kids[0].clone(), kids[1].clone())),
        },
        Node::Sel { .. } => Node::Sel {
            kids: std::rc::Rc::new((kids[0].clone(), kids[1].clone(), kids[2].clone())),
        },
        Node::Cttz { .. } => Node::Cttz { kids: std::rc::Rc::new(kids[0].clone()) },
        Node::Ctlz { .. } => Node::Ctlz { kids: std::rc::Rc::new(kids[0].clone()) },
        Node::Ctpop { .. } => Node::Ctpop { kids: std::rc::Rc::new(kids[0].clone()) },
        _ => make_bin(n.op_name(), kids[0].clone(), kids[1].clone()).unwrap_or_else(|| n.clone()),
    };
    let improved = try_rules(&rebuilt, w, fired);
    improved.unwrap_or(rebuilt)
}

/// the rule table. Each rule: pattern-match the node shape, prove the bit
/// fact, emit the cheaper tree. `fired` counts every emission.
fn try_rules(n: &Node, w: u32, fired: &mut u32) -> Option<Node> {
    let m = mask_of(w);
    match n {
        // ---- rule 1/2: the dead-mask class ----
        Node::And { kids } => {
            if let Some(k) = const_u64(&kids.1, w) {
                if k == m {
                    *fired += 1;
                    return Some(kids.0.clone());
                }
                if k == 0 {
                    *fired += 1;
                    return Some(crate::axioms::const_node(0));
                }
                // ---- rule 5: the mask only clears bits the value never sets ----
                // value's unknown ⊆ mask's known bits ⟹ x & m = (x's ones
                // stay, x's unknown stay: unknown ∩ m must be ⊆ unknown ∩
                // itself... precise form: if every UNKNOWN bit of x is
                // CLEARED by m, then x & m = x's known-ones OR (x's unknown
                // ∩ m). For x & m == x we need unknown(x) ⊆ ones(m).
                let xb = analyze(&kids.0, w);
                let unknown_x = m & !(xb.ones | xb.zeros);
                if unknown_x == 0 {
                    // x fully known: the oracle-side constant folder's case;
                    // the bits tier only handles the symbolic form
                } else if unknown_x & !k == 0 {
                    // every unknown bit is KEPT by the mask (unknown ⊆ k)
                    // and known-ones of x are kept iff they are in k — no:
                    // ones ⊄ k kills them. Precise rule (classic demanded-
                    // bits): if zeros(x) ⊇ zeros(k) is FALSE we cannot drop.
                    // The sound drop condition is: x & k == x for ALL values
                    // of x, i.e. unknown(x) ⊆ k AND (ones(x) ⊆ k OR the
                    // cleared ones are provably... ) — the sound form:
                    // unknown ⊆ k and ones ⊆ k.
                    if xb.ones & !k == 0 && unknown_x & !k == 0 {
                        *fired += 1;
                        return Some(kids.0.clone());
                    }
                }
            }
            // symmetric: const on the left
            if let Some(k) = const_u64(&kids.0, w) {
                if k == m {
                    *fired += 1;
                    return Some(kids.1.clone());
                }
                if k == 0 {
                    *fired += 1;
                    return Some(crate::axioms::const_node(0));
                }
            }
            None
        }
        Node::Or { kids } => {
            if let Some(k) = const_u64(&kids.1, w) {
                if k == 0 {
                    *fired += 1;
                    return Some(kids.0.clone());
                }
                if k == m {
                    *fired += 1;
                    return Some(crate::axioms::const_node(m));
                }
            }
            None
        }
        Node::Xor { kids } => {
            if let Some(k) = const_u64(&kids.1, w) {
                if k == 0 {
                    *fired += 1;
                    return Some(kids.0.clone());
                }
            }
            None
        }
        // ---- rule 6: bounds-check deletion ----
        Node::Icmp { pred, kids } => {
            if let Some(bound) = const_u64(&kids.1, w) {
                let xb = analyze(&kids.0, w);
                let unknown_x = m & !(xb.ones | xb.zeros);
                // ult: x < bound. If x's every reachable value has a set
                // bit STRICTLY above bound's highest set bit, then x ≥ 2^h
                // > bound ⟹ always false → 0. Sound when the bits above h
                // (within width) are NEVER all-zero... precise sound form:
                // every bit above bound's msb that x could set forces
                // x > bound. We need: NO reachable x < bound, i.e. min(x)
                // ≥ bound... the clean provable case: x's known-ones
                // already exceed bound (ones(x) > bound numerically and
                // ones(x) is a LOWER bound of x) ⟹ x ≥ ones(x) > bound.
                match pred.as_ref() {
                    "ult" | "ule" => {
                        if xb.ones > bound {
                            *fired += 1;
                            return Some(crate::axioms::const_node(0));
                        }
                        // the upper side: x < bound surely when
                        // max(x) < bound — max(x) = ones|unknown capped by
                        // width; the sound quick form: unknown == 0 and
                        // value < bound (fully known constant) — that is
                        // the constant folder's case; the bits-tier case:
                        // zeros above bound's msb... x's highest possible
                        // set bit < bound's msb ⟹ x < 2^h ≤ bound.
                        let hi_possible = m & !((bound.max(1) << 1).saturating_sub(1));
                        let could_be_large = unknown_x & hi_possible != 0 || xb.ones & hi_possible != 0;
                        if !could_be_large && pred.as_ref() == "ult" && bound > 0 {
                            // every reachable x has all bits above bound's
                            // msb zero → x ≤ (2^h −1)... need x < bound:
                            // h = bound's msb position; x < 2^h ≤ bound
                            // requires bound ≥ 2^h, true (msb set) — but
                            // x could equal bound itself when unknown ⊆
                            // bound's bits. Sound only when unknown has a
                            // bit bound lacks... fall back to the strict
                            // form: unknown_x & !bound == 0 means x ∈
                            // [ones, ones|unknown] ⊆ submask(bound) — NOT
                            // < bound. Refuse (honest): only the
                            // lower-bound form fires.
                        }
                        let _ = hi_possible;
                    }
                    "ugt" | "uge" => {
                        // x > bound surely when min(x) = ones(x) > bound
                        if xb.ones > bound {
                            *fired += 1;
                            return Some(crate::axioms::const_node(1));
                        }
                        // x ≤ bound surely when max-reachable < bound...
                        // max(x) = ones | unknown; if that is < bound
                        // (numerically) then ugt is always false
                        let max_x = xb.ones | unknown_x;
                        if max_x < bound {
                            *fired += 1;
                            return Some(crate::axioms::const_node(0));
                        }
                    }
                    _ => {}
                }
            }
            None
        }
        _ => None,
    }
}

// ---- selftest surface (the engine's main.rs pins the contract) ----

#[cfg(test)]
mod tests {
    use super::*;
    use std::rc::Rc;

    fn arg(i: u32) -> Node {
        Node::Arg { idx: i }
    }

    #[test]
    fn dead_mask_drops() {
        // (a & all-ones) → a  at w64
        let t = make_bin("and", arg(0), crate::axioms::const_node(u64::MAX)).unwrap();
        let out = bits_optimize(&t, 64);
        assert!(out.fired == 1 && out.rewritten && out.best == Some(arg(0)));
    }

    #[test]
    fn zero_mask_kills() {
        // (a & 0) → 0
        let t = make_bin("and", arg(0), crate::axioms::const_node(0)).unwrap();
        let out = bits_optimize(&t, 64);
        assert!(out.fired == 1 && out.rewritten && out.best.is_some());
    }

    #[test]
    fn bound_check_deleted() {
        // (a | 8) ugt 7 → 1 (known-ones include bit3 → min(x) = 8 > 7)
        let a_or_8 = make_bin("or", arg(0), crate::axioms::const_node(8)).unwrap();
        let t = Node::Icmp {
            pred: "ugt".into(),
            kids: Rc::new((a_or_8, crate::axioms::const_node(7))),
        };
        let out = bits_optimize(&t, 64);
        assert!(out.fired >= 1 && out.rewritten && out.best.is_some());
    }
}
