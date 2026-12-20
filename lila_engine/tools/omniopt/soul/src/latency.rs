//! Instruction-latency cost model (per node, arbitrary latency units ≈
//! reciprocal throughput on a generic out-of-order core):
//!
//!   add/sub/shl/lshr/ashr/and/or/xor/icmp = 1   (single-uop ALU)
//!   select                                = 2   (cmov — 2 uops, no branch)
//!   mul                                   = 3   (3-cycle imul chain)
//!   arg/const leaves                      = 0   (register read / immediate)
//!
//! Phase 5 adds the weighted Pareto cost: cost10 = 10 × latency + nodes
//! (the roadmap's `latency + 0.1 × instruction_count`, scaled ×10 to stay
//! in integers). The acceptance gate: cost10 must strictly improve AND
//! latency may never regress — size may grow when latency strictly wins
//! (that is exactly what the 0.1×size term prices in: mul(x,3) →
//! add(shl(x,1),x) trades +1 node for −1 latency, 31 → 22 on cost10).
//!
//! The cost walk is single-pass with a pointer list for shared-subterm
//! detection (trees are catalog-sized — ≤40 nodes — so a linear scan of
//! previously-seen subtree references beats hashing Node values with
//! their String payloads).

use crate::job::Node;

pub fn node_latency(n: &Node) -> u32 {
    match n {
        Node::Arg { .. } | Node::Const { .. } => 0,
        Node::Mul { .. } => 3,
        Node::Sel { .. } => 2,
        // v2.11: division/remainder is the ALU's slowest class — on the
        // order of 20-90 cycles across recent x86 µarchs (Agner Fog's
        // instruction tables, agner.org/optimize/instruction_tables.pdf:
        // Skylake DIV r64 ≈ 24-cycle reciprocal, ≈ 2 orders above and/or
        // at 0.25). The engine's units put add=1, mul=3; the conservative
        // floor 40/44 keeps every by-2ᵏ Pareto decision intact for any
        // value ≥ 15 — the calibration claim is the RATIO (two orders),
        // not the absolute constant; the tier's replacement forms cost
        // ≤ 6, so no decision flips anywhere in [15, 96].
        Node::UDiv { .. } | Node::URem { .. } => 40,
        Node::SDiv { .. } | Node::SRem { .. } => 44,
        // v2.27 — the alien intrinsics: tzcnt/lzcnt/popcnt are single-uop
        // (1); PCLMULQDQ prices like imul on the serial chain (3); the
        // `ovf` carry expands to add + icmp (2 — the zext folds).
        Node::Cttz { .. } | Node::Ctlz { .. } | Node::Ctpop { .. } => 1,
        Node::ClMul { .. } => 3,
        Node::Ovf { .. } => 2,
        Node::Add { .. }
        | Node::Sub { .. }
        | Node::Shl { .. }
        | Node::LShr { .. }
        | Node::AShr { .. }
        | Node::And { .. }
        | Node::Or { .. }
        | Node::Xor { .. }
        | Node::Icmp { .. } => 1,
    }
}

/// the op-name view of node_latency — the target cost models key off
/// op names (wasm/avx2/wgsl tables), so the generic per-op table needs
/// a by-name access point. One source of truth: this table and
/// node_latency CANNOT disagree (the test pins the pair).
pub fn node_latency_named(op: &str) -> u32 {
    match op {
        "arg" | "const" => 0,
        "mul" => 3,
        "sel" => 2,
        "udiv" | "urem" => 40,
        "sdiv" | "srem" => 44,
        "cttz" | "ctlz" | "ctpop" => 1,
        "clmul" => 3,
        "ovf" => 2,
        _ => 1,
    }
}

/// single walk: (latency, unique non-leaf nodes) with shared subterms
/// counted once (the emitted code CSEs them)
///
/// v2.22 — the seen-scan gained a POINTER fast path: since the generation
/// tiers went Rc (kids are `Rc<(Node, Node)>`), structurally-shared
/// subterms are usually the SAME allocation — `std::ptr::eq` answers in
/// O(1) where the structural compare walked both trees. The structural
/// compare remains as the fallback (distinct allocations of equal trees
/// still dedup — semantics identical, only the constant factor moved).
fn walk_cost<'a>(n: &'a Node, seen: &mut Vec<&'a Node>) -> (u32, u32) {
    if !matches!(n, Node::Arg { .. } | Node::Const { .. }) {
        // v2.29 — ptr-eq FIRST (one load), structural compare only on
        // miss; the iterator chain allocated and branch-predicted worse
        // than the plain loop on the junk corpus
        let mut hit = false;
        for s in seen.iter() {
            if std::ptr::eq(*s as *const Node, n as *const Node) || **s == *n {
                hit = true;
                break;
            }
        }
        if hit {
            return (0, 0); // shared subterm — already paid
        }
        seen.push(n);
    }
    let mut lat = node_latency(n);
    let mut nodes = if matches!(n, Node::Arg { .. } | Node::Const { .. }) { 0 } else { 1 };
    // v2.29 — positional kid loop: no kids() Vec allocation per node
    // (cost10 runs once per candidate per tier — this was a per-node
    // heap alloc), and the plain index loop keeps the shared lifetime
    let mut lat_c = 0u32;
    let mut nodes_c = 0u32;
    for i in 0..n.kid_count() {
        let (l, c) = walk_cost(n.kid(i).unwrap(), seen);
        lat_c += l;
        nodes_c += c;
    }
    lat += lat_c;
    nodes += nodes_c;
    (lat, nodes)
}

pub fn tree_latency(n: &Node) -> u32 {
    walk_cost(n, &mut Vec::new()).0
}

/// number of unique non-leaf subterms ≈ instruction count of the emitted
/// sequence (the bridge CSEs shared subterms)
pub fn tree_nodes(n: &Node) -> u32 {
    walk_cost(n, &mut Vec::new()).1
}

/// the weighted Pareto cost, ×10 (integers): 10 × latency + nodes
pub fn cost10(n: &Node) -> u32 {
    let (lat, nodes) = walk_cost(n, &mut Vec::new());
    10 * lat + nodes
}

/// v2.22 — ONE walk for both acceptance-gate halves: the enumerate tier's
/// gate reads cost10(t) AND tree_latency(t); the old code walked the tree
/// twice (cost10 then tree_latency, each a fresh seen-scan). (lat, nodes)
/// in one pass; cost10 = 10·lat + nodes.
pub fn cost_both(n: &Node) -> (u32, u32) {
    let (lat, nodes) = walk_cost(n, &mut Vec::new());
    (lat, 10 * lat + nodes)
}

/// per-node cost10 contribution — THE unified metric's per-op table,
/// shared by the e-graph extraction (engine.rs emits it as the egglog
/// datatype :cost), the search tiers and the Pareto gate: leaves 0;
/// non-leaf 10×latency + 1. One cost language everywhere (the Meta-PIM
/// lesson: stages that share a cost model compound; stages with private
/// models fight).
pub fn cost10_op(op: &str) -> u32 {
    match op {
        "arg" | "const" => 0,
        "mul" => 31, // 10×3 + 1
        "sel" => 21, // 10×2 + 1
        // v2.11: the division class — see node_latency for the calibration.
        // 10×40 + 1 / 10×44 + 1.
        "udiv" | "urem" => 401,
        "sdiv" | "srem" => 441,
        // v2.27 — the alien intrinsics' unified-table entries
        "cttz" | "ctlz" | "ctpop" => 11, // 10×1 + 1
        "clmul" => 31,                   // 10×3 + 1
        "ovf" => 21,                     // 10×2 + 1
        // every other modeled op is a 1-latency op: 10×1 + 1
        _ => 11,
    }
}

/// the acceptance gate: strictly better cost10, latency never worse.
/// v2.22 — ONE walk per side (the old code walked each tree twice: the
/// latency half, then cost10's fresh walk — 4 walks where 2 suffice;
/// cost10 is a pure function of the same (lat, nodes) pair).
pub fn pareto_improves(after: &Node, before: &Node) -> bool {
    let (la, ca) = cost_both(after);
    let (lb, cb) = cost_both(before);
    la <= lb && ca < cb
}
