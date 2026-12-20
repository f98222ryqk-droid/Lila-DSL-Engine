//! Phase 1 — the generic axiom library.
//!
//! ONE source of truth for three consumers:
//!   1. the egglog saturation program (rules text, below)
//!   2. the chain prover (proof.rs BFS over `rewrites_at`)
//!   3. the stochastic mutation operator ("peephole" moves, axioms as
//!      one move among many)
//!
//! The axioms are the mathematical laws of wrapping integer arithmetic —
//! they apply to every instruction, not to one program's patterns. The
//! LILA-specific showcase rules (abs-branchless) stay as domain axioms;
//! everything general (commutativity, associativity, identities,
//! annihilation, idempotence, absorption, cancellation, distributivity,
//! strength reduction, constant folding) is expressed ONCE here.
//!
//! Count: 5 comm + 5 assoc + 6 identity + 3 annihilation + 2 idempotence
//!       + 3 cancellation + 2 absorption + 1 factoring (reverse distrib.)
//!       + 2 strength reduction (per-j, generated) + 1 domain (abs)
//!       + constant folding (basic pass)  ≈ 30 general axioms.

use std::rc::Rc;
use crate::job::{LearnedRule, Node};

pub fn width_mask(w: u32) -> u64 {
    if w >= 64 {
        u64::MAX
    } else {
        (1u64 << w) - 1
    }
}

pub fn const_u64(n: &Node, w: u32) -> Option<u64> {
    match n {
        Node::Const { v } => v
            .parse::<i64>()
            .ok()
            .map(|i| (i as u64) & width_mask(w))
            .or_else(|| v.parse::<u64>().ok().map(|x| x & width_mask(w))),
        _ => None,
    }
}

pub fn const_node(val: u64) -> Node {
    Node::Const {
        v: (val as i64).to_string().into(),
    }
}

fn bin(op: &str, a: Node, b: Node) -> Option<Node> {
    Some(match op {
        "add" => Node::Add { kids: Rc::new((a, b)) },
        "sub" => Node::Sub { kids: Rc::new((a, b)) },
        "mul" => Node::Mul { kids: Rc::new((a, b)) },
        "shl" => Node::Shl { kids: Rc::new((a, b)) },
        "lshr" => Node::LShr { kids: Rc::new((a, b)) },
        "ashr" => Node::AShr { kids: Rc::new((a, b)) },
        "and" => Node::And { kids: Rc::new((a, b)) },
        "or" => Node::Or { kids: Rc::new((a, b)) },
        "xor" => Node::Xor { kids: Rc::new((a, b)) },
        _ => return None,
    })
}

fn op_of(n: &Node) -> Option<&'static str> {
    Some(match n {
        Node::Add { .. } => "add",
        Node::Sub { .. } => "sub",
        Node::Mul { .. } => "mul",
        Node::Shl { .. } => "shl",
        Node::LShr { .. } => "lshr",
        Node::AShr { .. } => "ashr",
        Node::And { .. } => "and",
        Node::Or { .. } => "or",
        Node::Xor { .. } => "xor",
        _ => return None,
    })
}

/// fold a binary op over two constants (width-masked). Shifts ≥ width are
/// poison — folding returns None (the caller must not rewrite to poison).
pub fn fold_bin(op: &str, a: u64, b: u64, w: u32) -> Option<u64> {
    let m = width_mask(w);
    Some(match op {
        "add" => a.wrapping_add(b) & m,
        "sub" => a.wrapping_sub(b) & m,
        "mul" => a.wrapping_mul(b) & m,
        "shl" => {
            if b >= w as u64 {
                return None;
            }
            a.wrapping_shl(b as u32) & m
        }
        "lshr" => {
            if b >= w as u64 {
                return None;
            }
            (a >> b) & m
        }
        "ashr" => {
            if b >= w as u64 {
                return None;
            }
            let sx = ((a << (64 - w)) as i64) >> (64 - w); // sign-extend to w bits
            ((sx >> b) as u64) & m
        }
        "and" => a & b,
        "or" => a | b,
        "xor" => a ^ b,
        // v2.11: division/remainder joins the fold table — same poison
        // semantics as the oracle (÷0; sdiv/srem INT_MIN/−1) so a
        // constant-by-constant division const-folds at the axiom tier.
        "udiv" => {
            if b == 0 {
                return None;
            }
            a / b
        }
        "urem" => {
            if b == 0 {
                return None;
            }
            a % b
        }
        "sdiv" | "srem" => {
            if b == 0 {
                return None;
            }
            let shift = 64 - w;
            let sa = (((a << shift) as i64) >> shift) as i64;
            let sb = (((b << shift) as i64) >> shift) as i64;
            let imin: i64 = if w >= 64 { i64::MIN } else { -(1i64 << (w - 1)) };
            if sb == -1 && sa == imin {
                return None;
            }
            if op == "sdiv" {
                ((sa / sb) as u64) & m
            } else {
                ((sa % sb) as u64) & m
            }
        }
        _ => return None,
    })
}

/* ------------------------------------------------------------------ */
/* single-step rewrites at a node                                      */
/* ------------------------------------------------------------------ */

/// v2.29 — THE AXIOM ID TABLE. rewrites_at allocated a fresh String per
/// applicable axiom per call (~6 per mutation step in the stochastic
/// walk, more in the chain prover's BFS); the walkers now carry (u8 id,
/// Node) and resolve the name only for the CHOSEN entry. Ids are frozen:
/// the table is append-only, every name keeps its slot.
pub const AXIOM_NAMES: [&str; 31] = [
    "const-fold",      // 0
    "comm-add",        // 1
    "id-add-0",        // 2
    "assoc-add",       // 3
    "absorb-add",      // 4
    "factor-mul",      // 5
    "add-shl-mul",     // 6
    "comm-mul",        // 7
    "id-mul-1",        // 8
    "annihil-mul-0",   // 9
    "assoc-mul",       // 10
    "comm-and",        // 11
    "id-and-ones",     // 12
    "annihil-and-0",   // 13
    "idem-and",        // 14
    "assoc-and",       // 15
    "comm-or",         // 16
    "id-or-0",         // 17
    "annihil-or-ones", // 18
    "idem-or",         // 19
    "assoc-or",        // 20
    "comm-xor",        // 21
    "id-xor-0",        // 22
    "cancel-xor",      // 23
    "cancel-xor-self", // 24
    "assoc-xor",       // 25
    "sub-const-neg",   // 26
    "abs-branchless",  // 27
    "cancel-sub",      // 28
    "absorb-sub",      // 29
    "mul-pow2",        // 30
];
// dedicated ids appended past the 31-slot table
pub const AX_ID_SUB_0: u8 = 31;

/// the learned-rule sentinel id (the entry carries the rule INDEX; the
/// name resolves as format!("learned:{}", learned[idx].id))
pub const AXIOM_LEARNED: u8 = 0xFF;

/// one axiom application's identity: the table id (or AXIOM_LEARNED with
/// idx = the learned rule's index into the caller's slice)
#[derive(Clone, Copy)]
pub struct AxiomStep {
    pub id: u8,
    pub idx: u8,
}

/// resolve an id + learned index to its name (the String boundary — only
/// the chosen rewrite ever pays it)
pub fn axiom_name(id: u8, learned_idx: usize, learned: &[LearnedRule]) -> String {
    if id == AXIOM_LEARNED {
        match learned.get(learned_idx) {
            Some(r) => format!("learned:{}", r.id),
            None => "learned:?".into(),
        }
    } else if id == AX_ID_SUB_0 {
        "id-sub-0".into()
    } else {
        AXIOM_NAMES[id as usize].into()
    }
}

/// All axioms applicable at THIS node (the subtree root). Every entry is
/// (axiom id, rewritten subtree) — the id must exist in the TS-side
/// registry (static/soul-proof.ts) or be a learned rule.
/// v2.29: the id-plane core; `rewrites_at` (String names) is the wrapper.
pub fn rewrites_at_ids(n: &Node, w: u32, learned: &[LearnedRule]) -> Vec<(AxiomStep, Node)> {
    let mut out: Vec<(AxiomStep, Node)> = Vec::new();
    let m = width_mask(w);
    let same = |a: &Node, b: &Node| a == b;

    // constant folding — the basic pass, as an axiom (id const-fold)
    if let Some(op) = op_of(n) {
        if let (Some(a), Some(b)) = (const_u64(n.kid(0).unwrap(), w), const_u64(n.kid(1).unwrap(), w)) {
            if let Some(v) = fold_bin(op, a, b, w) {
                out.push((AxiomStep { id: 0, idx: 0 }, const_node(v)));
            }
        }
    }

    match n {
        Node::Add { kids } => {
            let (x, y) = (&kids.0, &kids.1);
            if !same(x, y) {
                out.push((AxiomStep { id: 1, idx: 0 }, Node::Add { kids: Rc::new((y.clone(), x.clone())) }));
            }
            if const_u64(y, w) == Some(0) {
                out.push((AxiomStep { id: 2, idx: 0 }, x.clone()));
            }
            if let Node::Add { kids: inner } = x {
                out.push((
                    AxiomStep { id: 3, idx: 0 },
                    Node::Add {
                        kids: Rc::new((
                            inner.0.clone(),
                            Node::Add { kids: Rc::new((inner.1.clone(), y.clone())) },
                        )),
                    },
                ));
            }
            // absorption: (x-y)+y ≡ x
            if let Node::Sub { kids: sk } = x {
                if same(&sk.1, y) {
                    out.push((AxiomStep { id: 4, idx: 0 }, sk.0.clone()));
                }
            }
            // factoring (reverse distributivity): x*y + x*z ≡ x*(y+z)
            if let (Node::Mul { kids: a }, Node::Mul { kids: b }) = (x, y) {
                if same(&a.0, &b.0) {
                    out.push((
                        AxiomStep { id: 5, idx: 0 },
                        Node::Mul {
                            kids: Rc::new((
                                a.0.clone(),
                                Node::Add { kids: Rc::new((a.1.clone(), b.1.clone())) },
                            )),
                        },
                    ));
                }
            }
        }
        Node::Sub { kids } => {
            let (x, y) = (&kids.0, &kids.1);
            if const_u64(y, w) == Some(0) {
                out.push((AxiomStep { id: AX_ID_SUB_0, idx: 0 }, x.clone()));
            }
            // cancellation: x-x ≡ 0
            if same(x, y) {
                out.push((AxiomStep { id: 28, idx: 0 }, const_node(0)));
            }
            // sub(x, c) ≡ add(x, -c)
            if let Some(c) = const_u64(y, w) {
                out.push((
                    AxiomStep { id: 26, idx: 0 },
                    Node::Add { kids: Rc::new((x.clone(), const_node(c.wrapping_neg() & m))) },
                ));
            }
            // absorption: (x+y)-y ≡ x
            if let Node::Add { kids: ak } = x {
                if same(&ak.1, y) {
                    out.push((AxiomStep { id: 29, idx: 0 }, ak.0.clone()));
                }
            }
            // reverse abs-branchless: (x ^ (x >>s w-1)) - (x >>s w-1) ≡ |x| select
            let w1c = const_node((w - 1) as u64);
            if let Node::Xor { kids: xk } = x {
                if let Node::AShr { kids: ask } = y {
                    if same(&xk.1, y) && same(&ask.1, &w1c) && same(&xk.0, &ask.0) {
                        let xv = ask.0.clone();
                        out.push((
                            AxiomStep { id: 27, idx: 0 },
                            Node::Sel {
                                kids: Rc::new((
                                    Node::Icmp {
                                        pred: "slt".into(),
                                        kids: Rc::new((xv.clone(), const_node(0))),
                                    },
                                    Node::Sub { kids: Rc::new((const_node(0), xv.clone())) },
                                    xv,
                                )),
                            },
                        ));
                    }
                }
            }
        }
        Node::Mul { kids } => {
            let (x, y) = (&kids.0, &kids.1);
            if !same(x, y) {
                out.push((AxiomStep { id: 7, idx: 0 }, Node::Mul { kids: Rc::new((y.clone(), x.clone())) }));
            }
            if const_u64(y, w) == Some(1) {
                out.push((AxiomStep { id: 8, idx: 0 }, x.clone()));
            }
            if const_u64(y, w) == Some(0) {
                out.push((AxiomStep { id: 9, idx: 0 }, const_node(0)));
            }
            if let Some(val) = const_u64(y, w) {
                // strength reduction: x*2^j ≡ x<<j (and the 2^j+1 family)
                if val > 0 && (val & (val - 1)) == 0 {
                    let j = val.trailing_zeros();
                    if j < w {
                        out.push((
                            AxiomStep { id: 30, idx: 0 },
                            Node::Shl { kids: Rc::new((x.clone(), const_node(j as u64))) },
                        ));
                    }
                }
                if val >= 3 && val % 2 == 1 {
                    let km1 = val - 1;
                    if km1 & (km1 - 1) == 0 {
                        let j = km1.trailing_zeros();
                        if j < w {
                            out.push((
                                AxiomStep { id: 6, idx: 0 },
                                Node::Add {
                                    kids: Rc::new((
                                        Node::Shl { kids: Rc::new((x.clone(), const_node(j as u64))) },
                                        x.clone(),
                                    )),
                                },
                            ));
                        }
                    }
                }
            }
            if let Node::Mul { kids: inner } = x {
                out.push((
                    AxiomStep { id: 10, idx: 0 },
                    Node::Mul {
                        kids: Rc::new((
                            inner.0.clone(),
                            Node::Mul { kids: Rc::new((inner.1.clone(), y.clone())) },
                        )),
                    },
                ));
            }
        }
        Node::And { kids } => {
            let (x, y) = (&kids.0, &kids.1);
            if !same(x, y) {
                out.push((AxiomStep { id: 11, idx: 0 }, Node::And { kids: Rc::new((y.clone(), x.clone())) }));
            }
            if const_u64(y, w) == Some(m) {
                out.push((AxiomStep { id: 12, idx: 0 }, x.clone()));
            }
            if const_u64(y, w) == Some(0) {
                out.push((AxiomStep { id: 13, idx: 0 }, const_node(0)));
            }
            if same(x, y) {
                out.push((AxiomStep { id: 14, idx: 0 }, x.clone()));
            }
            if let Node::And { kids: inner } = x {
                out.push((
                    AxiomStep { id: 15, idx: 0 },
                    Node::And {
                        kids: Rc::new((
                            inner.0.clone(),
                            Node::And { kids: Rc::new((inner.1.clone(), y.clone())) },
                        )),
                    },
                ));
            }
        }
        Node::Or { kids } => {
            let (x, y) = (&kids.0, &kids.1);
            if !same(x, y) {
                out.push((AxiomStep { id: 16, idx: 0 }, Node::Or { kids: Rc::new((y.clone(), x.clone())) }));
            }
            if const_u64(y, w) == Some(0) {
                out.push((AxiomStep { id: 17, idx: 0 }, x.clone()));
            }
            if const_u64(y, w) == Some(m) {
                out.push((AxiomStep { id: 18, idx: 0 }, const_node(m)));
            }
            if same(x, y) {
                out.push((AxiomStep { id: 19, idx: 0 }, x.clone()));
            }
            if let Node::Or { kids: inner } = x {
                out.push((
                    AxiomStep { id: 20, idx: 0 },
                    Node::Or {
                        kids: Rc::new((
                            inner.0.clone(),
                            Node::Or { kids: Rc::new((inner.1.clone(), y.clone())) },
                        )),
                    },
                ));
            }
        }
        Node::Xor { kids } => {
            let (x, y) = (&kids.0, &kids.1);
            if !same(x, y) {
                out.push((AxiomStep { id: 21, idx: 0 }, Node::Xor { kids: Rc::new((y.clone(), x.clone())) }));
            }
            if const_u64(y, w) == Some(0) {
                out.push((AxiomStep { id: 22, idx: 0 }, x.clone()));
            }
            // cancellation: (x^y)^y ≡ x
            if let Node::Xor { kids: inner } = x {
                if same(&inner.1, y) {
                    out.push((AxiomStep { id: 23, idx: 0 }, inner.0.clone()));
                }
            }
            // self-cancel: x^x ≡ 0
            if same(x, y) {
                out.push((AxiomStep { id: 24, idx: 0 }, const_node(0)));
            }
            if let Node::Xor { kids: inner } = x {
                out.push((
                    AxiomStep { id: 25, idx: 0 },
                    Node::Xor {
                        kids: Rc::new((
                            inner.0.clone(),
                            Node::Xor { kids: Rc::new((inner.1.clone(), y.clone())) },
                        )),
                    },
                ));
            }
        }
        Node::Shl { kids } => {
            let (x, y) = (&kids.0, &kids.1);
            if let Some(j) = const_u64(y, w) {
                if j < w as u64 {
                    let p = (1u128 << j) as u64 & m;
                    // reverse strength reduction
                    out.push((
                        AxiomStep { id: 30, idx: 0 },
                        Node::Mul { kids: Rc::new((x.clone(), const_node(p))) },
                    ));
                    // add-shl-mul reverse: (x<<j) as part of x*(2^j+1) is handled
                    // at the Add node; here only the pure mul form
                }
            }
        }
        Node::Sel { kids } => {
            // domain axiom (the LILA showcase): branchless |x|
            let (c, t, f) = (&kids.0, &kids.1, &kids.2);
            if let Node::Icmp { pred, kids: ik } = c {
                if pred.as_ref() == "slt" && const_u64(&ik.1, w) == Some(0) && same(&ik.0, f) {
                    if let Node::Sub { kids: sk } = t {
                        if const_u64(&sk.0, w) == Some(0) && same(&sk.1, f) {
                            let w1 = const_node((w - 1) as u64);
                            let ashr = Node::AShr { kids: Rc::new((f.clone(), w1.clone())) };
                            out.push((
                                AxiomStep { id: 27, idx: 0 },
                                Node::Sub {
                                    kids: Rc::new((
                                        Node::Xor { kids: Rc::new((f.clone(), ashr.clone())) },
                                        ashr,
                                    )),
                                },
                            ));
                        }
                    }
                }
            }
        }
        Node::LShr { .. } | Node::AShr { .. } | Node::Icmp { .. } | Node::Arg { .. } | Node::Const { .. }
            | Node::UDiv { .. } | Node::SDiv { .. } | Node::URem { .. } | Node::SRem { .. }
            // v2.27 — the alien intrinsics carry no structural axioms of
            // their own yet; their const folds live in fold_bin/fold_un
            | Node::Cttz { .. } | Node::Ctlz { .. } | Node::Ctpop { .. }
            | Node::ClMul { .. } | Node::Ovf { .. } => {}
    }

    // add-shl-mul at Add nodes: (x<<j)+x ≡ x*(2^j+1)
    if let Node::Add { kids } = n {
        let (x, y) = (&kids.0, &kids.1);
        if let Node::Shl { kids: sk } = x {
            if let Some(j) = const_u64(&sk.1, w) {
                if j < w as u64 && same(&sk.0, y) {
                    let k = ((1u128 << j) + 1) as u64 & m;
                    out.push((
                        AxiomStep { id: 6, idx: 0 },
                        Node::Mul { kids: Rc::new((y.clone(), const_node(k))) },
                    ));
                }
            }
        }
    }

    // learned rules (Phase 3) — pattern-match the lhs, instantiate the rhs
    for (li, r) in learned.iter().enumerate() {
        if r.width != w {
            continue;
        }
        if let Some(bindings) = match_pattern(&r.lhs, n) {
            if let Some(inst) = instantiate(&r.rhs, &bindings) {
                if &inst != n {
                    out.push((AxiomStep { id: AXIOM_LEARNED, idx: li as u8 }, inst));
                }
            }
        }
    }

    out.retain(|(_, rewritten)| rewritten != n);
    out
}

/// the String-shaped API over rewrites_at_ids — the chain prover and any
/// cold path keep their names without paying the per-axiom alloc
pub fn rewrites_at(n: &Node, w: u32, learned: &[LearnedRule]) -> Vec<(String, Node)> {
    rewrites_at_ids(n, w, learned)
        .into_iter()
        .map(|(s, t)| (axiom_name(s.id, s.idx as usize, learned), t))
        .collect()
}

/* ------------------------------------------------------------------ */
/* pattern matching (learned rules)                                    */
/* ------------------------------------------------------------------ */

/// Match a pattern (Arg = free variable, Const = literal) against a node.
/// Returns the variable bindings in Arg-idx order, or None.
pub fn match_pattern(pattern: &Node, node: &Node) -> Option<Vec<Node>> {
    let mut bindings: Vec<Option<Node>> = Vec::new();
    fn walk(p: &Node, n: &Node, b: &mut Vec<Option<Node>>) -> bool {
        match p {
            Node::Arg { idx } => {
                let i = *idx as usize;
                while b.len() <= i {
                    b.push(None);
                }
                match &b[i] {
                    Some(prev) => prev == n,
                    None => {
                        b[i] = Some(n.clone());
                        true
                    }
                }
            }
            Node::Const { v } => match n {
                Node::Const { v: nv } => {
                    // equal numeric value (text may differ: -1 vs 18446744073709551615)
                    match (v.parse::<i64>(), nv.parse::<i64>()) {
                        (Ok(pv), Ok(xv)) => pv == xv,
                        _ => false,
                    }
                }
                _ => false,
            },
            Node::Icmp { pred, kids } => match n {
                Node::Icmp { pred: np, kids: nk } => {
                    pred == np && walk(&kids.0, &nk.0, b) && walk(&kids.1, &nk.1, b)
                }
                _ => false,
            },
            _ => {
                // v2.29 — positional kid reads (no kids() Vec allocs in
                // the learned-rule matcher: this runs per learned rule per
                // mutation step in the walk)
                if p.kid_count() != n.kid_count() || p.op_name() != n.op_name() {
                    return false;
                }
                for i in 0..p.kid_count() {
                    let (pc, nc) = (p.kid(i).unwrap(), n.kid(i).unwrap());
                    if !walk(pc, nc, b) {
                        return false;
                    }
                }
                true
            }
        }
    }
    if walk(pattern, node, &mut bindings) {
        Some(bindings.into_iter().map(|b| b.unwrap_or(Node::Arg { idx: 0 })).collect())
    } else {
        None
    }
}

/// Instantiate a pattern with variable bindings (missing binding → None:
/// the rhs used a variable the lhs does not bind — invalid rule).
pub fn instantiate(pattern: &Node, bindings: &[Node]) -> Option<Node> {
    Some(match pattern {
        Node::Arg { idx } => bindings.get(*idx as usize)?.clone(),
        Node::Const { v } => Node::Const { v: v.clone() },
        Node::Icmp { pred, kids } => Node::Icmp {
            pred: pred.clone(),
            kids: Rc::new((
                instantiate(&kids.0, bindings)?,
                instantiate(&kids.1, bindings)?,
            )),
        },
        Node::Add { kids } => Node::Add { kids: Rc::new((instantiate(&kids.0, bindings)?, instantiate(&kids.1, bindings)?)) },
        Node::Sub { kids } => Node::Sub { kids: Rc::new((instantiate(&kids.0, bindings)?, instantiate(&kids.1, bindings)?)) },
        Node::Mul { kids } => Node::Mul { kids: Rc::new((instantiate(&kids.0, bindings)?, instantiate(&kids.1, bindings)?)) },
        Node::Shl { kids } => Node::Shl { kids: Rc::new((instantiate(&kids.0, bindings)?, instantiate(&kids.1, bindings)?)) },
        Node::LShr { kids } => Node::LShr { kids: Rc::new((instantiate(&kids.0, bindings)?, instantiate(&kids.1, bindings)?)) },
        Node::AShr { kids } => Node::AShr { kids: Rc::new((instantiate(&kids.0, bindings)?, instantiate(&kids.1, bindings)?)) },
        Node::And { kids } => Node::And { kids: Rc::new((instantiate(&kids.0, bindings)?, instantiate(&kids.1, bindings)?)) },
        Node::Or { kids } => Node::Or { kids: Rc::new((instantiate(&kids.0, bindings)?, instantiate(&kids.1, bindings)?)) },
        Node::Xor { kids } => Node::Xor { kids: Rc::new((instantiate(&kids.0, bindings)?, instantiate(&kids.1, bindings)?)) },
        Node::Sel { kids } => Node::Sel {
            kids: Rc::new((
                instantiate(&kids.0, bindings)?,
                instantiate(&kids.1, bindings)?,
                instantiate(&kids.2, bindings)?,
            )),
        },
        Node::UDiv { kids } => Node::UDiv { kids: Rc::new((instantiate(&kids.0, bindings)?, instantiate(&kids.1, bindings)?)) },
        Node::SDiv { kids } => Node::SDiv { kids: Rc::new((instantiate(&kids.0, bindings)?, instantiate(&kids.1, bindings)?)) },
        Node::URem { kids } => Node::URem { kids: Rc::new((instantiate(&kids.0, bindings)?, instantiate(&kids.1, bindings)?)) },
        Node::SRem { kids } => Node::SRem { kids: Rc::new((instantiate(&kids.0, bindings)?, instantiate(&kids.1, bindings)?)) },
        Node::Cttz { kids } => Node::Cttz { kids: Rc::new(instantiate(kids, bindings)?) },
        Node::Ctlz { kids } => Node::Ctlz { kids: Rc::new(instantiate(kids, bindings)?) },
        Node::Ctpop { kids } => Node::Ctpop { kids: Rc::new(instantiate(kids, bindings)?) },
        Node::ClMul { kids } => Node::ClMul { kids: Rc::new((instantiate(&kids.0, bindings)?, instantiate(&kids.1, bindings)?)) },
        Node::Ovf { kids } => Node::Ovf { kids: Rc::new((instantiate(&kids.0, bindings)?, instantiate(&kids.1, bindings)?)) },
    })
}

/* ------------------------------------------------------------------ */
/* egglog program text                                                 */
/* ------------------------------------------------------------------ */

/// shift amounts worth generating strength-reduction rules for (every
/// pow2 / 2^j+1 mul constant and every shl constant occurring in the tree)
pub fn shift_amounts(roots: &[crate::job::RootInput], w: u32) -> Vec<u32> {
    let mut js: Vec<u32> = Vec::new();
    let m = width_mask(w);
    fn collect(n: &Node, w: u32, m: u64, js: &mut Vec<u32>) {
        match n {
            Node::Mul { kids } => {
                if let Some(val) = const_u64(&kids.1, w) {
                    if val > 0 && (val & (val - 1)) == 0 {
                        let j = val.trailing_zeros();
                        if j < w && !js.contains(&j) {
                            js.push(j);
                        }
                    } else if val >= 3 && val % 2 == 1 {
                        let km1 = val - 1;
                        if km1 & (km1 - 1) == 0 {
                            let j = km1.trailing_zeros();
                            if j < w && !js.contains(&j) {
                                js.push(j);
                            }
                        }
                    }
                }
            }
            Node::Shl { kids } => {
                if let Some(j) = const_u64(&kids.1, w) {
                    if j < w as u64 && !js.contains(&(j as u32)) {
                        js.push(j as u32);
                    }
                }
            }
            _ => {}
        }
        for k in n.kids() {
            collect(k, w, m, js);
        }
    }
    let _ = m;
    for r in roots {
        collect(&r.tree, w, m, &mut js);
    }
    js.sort_unstable();
    js
}

/// sub constants worth generating sub-const-neg rules for
pub fn sub_consts(roots: &[crate::job::RootInput], w: u32) -> Vec<u64> {
    let mut cs: Vec<u64> = Vec::new();
    fn collect(n: &Node, w: u32, cs: &mut Vec<u64>) {
        if let Node::Sub { kids } = n {
            if let Some(c) = const_u64(&kids.1, w) {
                if c != 0 && !cs.contains(&c) {
                    cs.push(c);
                }
            }
        }
        for k in n.kids() {
            collect(k, w, cs);
        }
    }
    for r in roots {
        collect(&r.tree, w, &mut cs);
    }
    cs.sort_unstable();
    cs
}

/* ------------------------------------------------------------------ */
/* EGGCORE note (v2.19): the program-text layer (egglog_term,           */
/* egglog_pattern, rules_text) is DELETED — the rules compile to native  */
/* Pat structures in eggcore.rs, 1:1 with the inventory this file used   */
/* to emit as text. rewrites_at (below/above) remains the single source   */
/* of truth for the chain prover and the stochastic moves.               */
/* ------------------------------------------------------------------ */

/* ------------------------------------------------------------------ */
/* constant whitelist for enumeration (Phase 4)                        */
/* ------------------------------------------------------------------ */

/// The constants enumeration may use: every const in the tree, plus 0/1/-1,
/// plus ~c for each, plus 2^j and 2^j±1 tied to occurring mul constants
/// (bounded, deterministic — the search space must stay enumerable).
pub fn const_whitelist(roots: &[crate::job::RootInput], w: u32) -> Vec<u64> {
    let m = width_mask(w);
    let mut cs: Vec<u64> = vec![0, 1, m]; // 0, 1, ~0
    fn collect(n: &Node, w: u32, cs: &mut Vec<u64>) {
        if let Some(c) = const_u64(n, w) {
            if !cs.contains(&c) {
                cs.push(c);
            }
        }
        for k in n.kids() {
            collect(k, w, cs);
        }
    }
    for r in roots {
        collect(&r.tree, w, &mut cs);
    }
    // derived: ~c and pow2 neighbors of every collected constant
    let base: Vec<u64> = cs.clone();
    for c in base {
        for d in [(!c) & m, c.wrapping_add(1) & m, c.wrapping_sub(1) & m] {
            if !cs.contains(&d) {
                cs.push(d);
            }
        }
        if c > 0 && (c & (c - 1)) == 0 {
            for d in [c.wrapping_add(1) & m, c.wrapping_sub(1) & m] {
                if !cs.contains(&d) {
                    cs.push(d);
                }
            }
        }
    }
    // bound: keep the whitelist small (enumeration cost is exponential in it)
    cs.sort_unstable();
    cs.dedup();
    cs.truncate(12);
    cs
}

/// The op set enumeration may build with (deterministic order).
pub const ENUM_OPS: [&str; 9] = ["add", "sub", "mul", "shl", "lshr", "ashr", "and", "or", "xor"];

pub fn make_bin(op: &str, a: Node, b: Node) -> Option<Node> {
    bin(op, a, b)
}
