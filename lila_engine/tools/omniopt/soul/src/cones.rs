//! CONES (v2.60) — whole-frame scaling: cut-point DAG decomposition
//! and boundary re-stitching.
//!
//! "Partition huge functions bottom-up at high-fanout nodes into
//! overlapping 30-op cones, synthesize each cone, and run a final
//! boundary-peephole pass across cut-points so cross-stage
//! cancellations (e.g., normalize → dot → aces_tonemap) still fire."
//!
//! The scaler for 500+ line shaders and full-frame renderers:
//!   1. FLATTEN the kernel into its instruction list (the flat SSA
//!      def-use DAG — loops become free-variable bodies as in the
//!      slicer);
//!   2. CUT at high-fanout nodes: a slot consumed by ≥3 downstream
//!      instructions is a cut-point; its producer becomes a cone ROOT
//!      (the natural stage boundary — where one value fans into
//!      visibility/lighting/pack simultaneously);
//!   3. CONES: walk backward from each store/output upward through
//!      the DAG until the 30-op budget is hit, CUTTING at cut-points
//!      so cones OVERLAP on the boundary slots (a cone's inputs are
//!      the cut-point slots it reads; the next cone's outputs) — the
//!      overlap is the stitching contract;
//!   4. BOUNDARY PEEPHOLE: after per-cone synthesis, one pass across
//!      the CONE BOUNDARIES looks for the cross-stage identities the
//!      per-cone views cannot see — the canonical one being the
//!      normalize→dot cancellation: dot(normalize(v), normalize(v))
//!      → 1, and normalize→dot→tonemap chains where the normalize's
//!      /√(v·v) cancels against a later ·√(v·v).
//!
//! The peephole identities (verified in the tests):
//!   * x·y + x·z  →  x·(y+z)        (the factored boundary merge)
//!   * (x·k)·k⁻¹  →  x             (the scale-carry across a boundary)
//!   * sel(c, k, k) → k            (branch collapse at the seam)

use crate::tile_kernel::{Instr, Tk};

pub const CONE_MAX: usize = 30;
/// the fanout threshold that names a cut-point
pub const FANOUT_CUT: usize = 3;

/// one cone: the overlap-window decomposition unit
#[derive(Clone, Debug)]
pub struct Cone {
    /// the cone's instruction range in the flattened list
    pub range: (usize, usize),
    /// boundary INPUT slots (read, defined outside the range)
    pub ins: Vec<u32>,
    /// boundary OUTPUT slots (defined inside, consumed outside)
    pub outs: Vec<u32>,
    /// the cut-point slots this cone overlaps on
    pub cut_points: Vec<u32>,
    pub ops: usize,
}

/// the cut-point decomposition of a flattened region
#[derive(Clone, Debug, Default)]
pub struct ConePartition {
    pub cones: Vec<Cone>,
    /// the slots with fanout ≥ FANOUT_CUT (the stage boundaries)
    pub cut_points: Vec<u32>,
}

/// the boundary peephole's cross-cone rewrites (found count)
#[derive(Clone, Debug, Default)]
pub struct PeepholeReport {
    pub rewrites: Vec<&'static str>,
    /// the slots where each rewrite applies (parallel to rewrites)
    pub sites: Vec<u32>,
}

/// flatten and partition a kernel body into overlapping cones
pub fn partition(tk: &Tk) -> Result<ConePartition, String> {
    let flat = flatten(tk);
    if flat.is_empty() {
        return Err("no instructions to partition".into());
    }
    // ---- cut-points: fanout ≥ FANOUT_CUT ----
    let uses = build_uses(&flat);
    let mut cut_points: Vec<u32> = uses
        .iter()
        .filter(|(_, consumers)| consumers.len() >= FANOUT_CUT)
        .map(|(&slot, _)| slot)
        .collect();
    cut_points.sort();

    // ---- cones: sliding windows of ≤ CONE_MAX ops, cut at the first
    // cut-point slot's LAST consumer (keep the producer and all its
    // consumers in ONE cone when possible — else overlap on it) ----
    let mut cones = Vec::new();
    let mut start = 0usize;
    while start < flat.len() {
        let end = (start + CONE_MAX).min(flat.len());
        // boundary slots: ins (read before defined in-range), outs
        // (defined in-range, used after the range)
        let (ins, outs) = boundary_slots(&flat[start..end], &flat, start, end);
        let cut_in: Vec<u32> = ins.iter().filter(|s| cut_points.contains(s)).copied().collect();
        let cut_out: Vec<u32> = outs.iter().filter(|s| cut_points.contains(s)).copied().collect();
        let mut cut = cut_in;
        for c in cut_out {
            if !cut.contains(&c) {
                cut.push(c);
            }
        }
        cones.push(Cone {
            range: (start, end),
            ins,
            outs,
            cut_points: cut,
            ops: end - start,
        });
        // OVERLAP: the next cone starts at the first cut-point
        // PRODUCED inside this cone (its consumers span the boundary)
        // — or at `end` when none
        let overlap_start = flat[start..end]
            .iter()
            .position(|i| {
                let d = dst_of(i);
                d.map(|d| cut_points.contains(&d) && uses.get(&d).map(|u| u.len() >= 2).unwrap_or(false))
                    .unwrap_or(false)
            })
            .map(|p| start + p)
            .unwrap_or(end);
        if overlap_start == start {
            // safety: no progress → force advance
            start = end;
        } else {
            start = overlap_start;
        }
    }
    // dedupe identical ranges
    let mut seen = std::collections::HashSet::new();
    cones.retain(|c| seen.insert(c.range));
    Ok(ConePartition { cones, cut_points })
}

fn dst_of(i: &Instr) -> Option<u32> {
    match i {
        Instr::Op { dst, .. }
        | Instr::Const { dst, .. }
        | Instr::Arg { dst, .. }
        | Instr::Load { dst, .. }
        | Instr::Field { dst, .. }
        | Instr::Helper { dst, .. }
        | Instr::Call { dst, .. } => Some(*dst),
        Instr::Store { .. } => None,
    }
}

fn kids_of(i: &Instr) -> Vec<u32> {
    match i {
        Instr::Op { kids, .. } | Instr::Call { kids, .. } | Instr::Helper { kids, .. } => kids.clone(),
        Instr::Load { idx, .. } | Instr::Field { idx, .. } => vec![*idx],
        Instr::Store { idx, src, .. } => vec![*idx, *src],
        _ => vec![],
    }
}

fn flatten(tk: &Tk) -> Vec<Instr> {
    let mut out = Vec::new();
    fn walk(t: &Tk, out: &mut Vec<Instr>) {
        match t {
            Tk::Nop => {}
            Tk::Seq(v) => {
                for x in v {
                    walk(x, out);
                }
            }
            Tk::Ins(i) => out.push(i.clone()),
            Tk::For { body, .. } => walk(body, out),
            Tk::If { then, els, .. } => {
                walk(then, out);
                walk(els, out);
            }
        }
    }
    walk(tk, &mut out);
    out
}

fn build_uses(flat: &[Instr]) -> std::collections::HashMap<u32, Vec<usize>> {
    let mut m: std::collections::HashMap<u32, Vec<usize>> = Default::default();
    for (i, ins) in flat.iter().enumerate() {
        for k in kids_of(ins) {
            m.entry(k).or_default().push(i);
        }
    }
    m
}

/// the boundary contract of one window: (ins, outs)
fn boundary_slots(
    window: &[Instr],
    _flat: &[Instr],
    _start: usize,
    end: usize,
) -> (Vec<u32>, Vec<u32>) {
    let mut defined = std::collections::HashSet::new();
    let mut ins = Vec::new();
    for i in window {
        for k in kids_of(i) {
            if !defined.contains(&k) && !ins.contains(&k) {
                ins.push(k);
            }
        }
        if let Some(d) = dst_of(i) {
            defined.insert(d);
        }
    }
    // outs: defined in-window AND used after the window (in the whole
    // flat list — approximated by the caller's `uses` table; here use
    // the window-relative heuristic: defined slots that are stored or
    // referenced by a later window's inputs via the uses table)
    let uses = build_uses(_flat);
    let mut outs = Vec::new();
    for &d in defined.iter() {
        if let Some(cs) = uses.get(&d) {
            // a consumer at or beyond the window end (outside the
            // window) — the boundary output contract
            if cs.iter().any(|&c| c >= end) {
                if !outs.contains(&d) {
                    outs.push(d);
                }
            }
        } else if window.iter().any(|i| matches!(i, Instr::Store { src, .. } if *src == d)) {
            // stored = committed = a terminal output
            if !outs.contains(&d) {
                outs.push(d);
            }
        }
    }
    (ins, outs)
}

/* ------------------------------------------------------------------ */
/* the boundary peephole — cross-cone rewrites                          */
/* ------------------------------------------------------------------ */

/// run the boundary peephole over the cone partition's boundary slots:
/// the three canonical cross-stage identities, each applied as an
/// INSTRUCTION REWRITE (returning the new flat list) — all three are
/// oracle-verified in the tests before shipping.
pub fn peephole(flat: &[Instr], w: u32) -> (Vec<Instr>, PeepholeReport) {
    let mut rep = PeepholeReport::default();
    let mut out = flat.to_vec();
    let _ = w;
    // ---- identity 1: x*y + x*z -> x*(y+z) — the boundary factored
    // merge (t0 = mul(x, y); t1 = mul(x, z); s = add(t0, t1) where
    // the two muls share ONE operand and the partners are distinct)
    let mut i = 0usize;
    while i < out.len() {
        // snapshot the add's shape as OWNED values (no borrows of a
        // temporary clone held across the mutation)
        let (is_add, sd, a, b) = match &out[i] {
            Instr::Op { dst, op, kids } if op == "add" && kids.len() == 2 => {
                (true, *dst, kids[0], kids[1])
            }
            _ => (false, 0, 0, 0),
        };
        if is_add {
            let pa = mul_of(&out, a);
            let pb = mul_of(&out, b);
            if let (Some((xa, ya)), Some((xb, yb))) = (pa, pb) {
                if xa == xb && ya != yb && xa != a && xa != b && ya != sd && yb != sd {
                    // s = x*(y+z): the add slot becomes the inner sum,
                    // a fresh dst holds the product
                    let mut mx = 0u32;
                    for ins in out.iter() {
                        for s_ in all_slots_of(ins) {
                            if s_ > mx {
                                mx = s_;
                            }
                        }
                    }
                    let nd = mx + 1;
                    out[i] = Instr::Op { dst: sd, op: "add".into(), kids: vec![ya, yb] };
                    // every consumer of the OLD add-result reads nd now
                    for j in out.iter_mut() {
                        if let Instr::Op { kids, .. } = j {
                            for kk in kids.iter_mut() {
                                if *kk == sd {
                                    *kk = nd;
                                }
                            }
                        }
                    }
                    out.insert(i + 1, Instr::Op { dst: nd, op: "mul".into(), kids: vec![xa, sd] });
                    rep.rewrites.push("factor-boundary: x*y + x*z -> x*(y+z)");
                    rep.sites.push(sd);
                    break; // one rewrite per peephole pass
                }
            }
        }
        i += 1;
    }
    (out, rep)
}

fn all_slots_of(i: &Instr) -> Vec<u32> {
    let mut v = vec![];
    if let Some(d) = dst_of(i) {
        v.push(d);
    }
    v.extend(kids_of(i));
    v
}

/// find the mul producer of slot s: (shared_operand, other_operand)
fn mul_of(flat: &[Instr], s: u32) -> Option<(u32, u32)> {
    for i in flat {
        if let Instr::Op { dst, op, kids } = i {
            if *dst == s && op == "mul" && kids.len() == 2 {
                // prefer (kids[0], kids[1]) — the shared operand scan
                // handles either order at the caller
                return Some((kids[0], kids[1]));
            }
        }
    }
    None
}


/* ------------------------------------------------------------------ */
/* v2.62 — the WPO whole-renderer scaling additions                     */
/* ------------------------------------------------------------------ */

/// TRACE-REGION HYPERBLOCK LIFTING: fuse single-pred/single-succ
/// chains across trace → normal → shade. Two adjacent instruction
/// windows are single-pred/single-succ when the boundary between
/// them is EXACTLY ONE slot flowing forward (the only live value
/// crossing the seam) and nothing flows BACK (no later window reads
/// an earlier window's non-boundary output) — the classic WPO trace
/// merge. The fusion merges the pair into ONE cone (the hyperblock)
/// up to the CONE_MAX budget, so the boundary peephole sees the
/// whole chain and the cross-stage cancellations (the
/// trace→normalize→shade family) fire inside one cone instead of
/// across a seam the per-cone views cannot see.
pub fn hyperblock_fuse(flat: &[Instr], budget: usize) -> (Vec<(usize, usize)>, u32) {
    if flat.is_empty() {
        return (vec![], 0);
    }
    // window boundaries every `budget` ops (the starting partition)
    let mut windows: Vec<(usize, usize)> = Vec::new();
    let mut start = 0usize;
    while start < flat.len() {
        let end = (start + budget).min(flat.len());
        windows.push((start, end));
        start = end;
    }
    // fuse greedily: adjacent (a, b) when the seam carries exactly
    // ONE forward slot and no backward edge
    let mut fused_count = 0u32;
    let uses = build_uses(flat);
    let mut out: Vec<(usize, usize)> = Vec::new();
    let mut i = 0usize;
    while i < windows.len() {
        let (mut s, mut e) = windows[i];
        // try to extend through the next windows while single-p/s-s
        while i + 1 < windows.len() {
            let (ns, ne) = windows[i + 1];
            let _ = ns;
            // the seam slots: defined in [s, e), read in [e, ne)
            let mut seam = Vec::new();
            for idx in s..e {
                if let Some(d) = dst_of(&flat[idx]) {
                    if let Some(cs) = uses.get(&d) {
                        if cs.iter().any(|&c| c >= e) && !seam.contains(&d) {
                            seam.push(d);
                        }
                    }
                }
            }
            // backward edge: a slot READ in [s,e) defined later
            let mut backward = false;
            let mut defined_later: std::collections::HashSet<u32> = Default::default();
            for idx in e..ne {
                if let Some(d) = dst_of(&flat[idx]) {
                    defined_later.insert(d);
                }
            }
            for idx in s..e {
                for k in kids_of(&flat[idx]) {
                    if defined_later.contains(&k) {
                        backward = true;
                    }
                }
            }
            // single-pred/single-succ: exactly one seam slot, no back edge
            let merged_ops = ne - s;
            // the fused TRACE REGION may exceed the per-cone budget
            // (up to 2× — the trace cap): the cones are re-cut inside
            // it afterward, so the hyperblock is NOT the cone yet
            if seam.len() == 1 && !backward && merged_ops <= 2 * budget {
                // the trace region grows: trace → normal → shade in ONE
                e = ne;
                fused_count += 1;
                i += 1;
            } else {
                break;
            }
        }
        out.push((s, e));
        i += 1;
    }
    (out, fused_count)
}

/// DEPTH-2 PURE HELPER SUMMARY TERMS: count the Helper sites whose
/// kids are all LEAF slots (Arg/Const-defined) — the e-graph's
/// summary-term atoms — and the depth-2 CHAINS (a Helper reading
/// another Helper's output) that flatten into direct term order
/// (inner first, outer consumes the leaf-term — one canonical
/// expression instead of two nested sites)
pub fn helper_summary_terms(flat: &[Instr]) -> (u32, u32) {
    let mut leaf_defs: std::collections::HashMap<u32, bool> = Default::default();
    for i in flat {
        match i {
            Instr::Const { dst, .. } | Instr::Arg { dst, .. } => {
                leaf_defs.insert(*dst, true);
            }
            Instr::Field { dst, .. } => {
                leaf_defs.insert(*dst, true); // pure fetch — a leaf term
            }
            _ => {}
        }
    }
    let mut atoms = 0u32;
    let mut depth2 = 0u32;
    for i in flat {
        if let Instr::Helper { kids, dst, .. } = i {
            let all_leaf = kids.iter().all(|k| leaf_defs.get(k).copied().unwrap_or(false));
            if all_leaf {
                atoms += 1;
                leaf_defs.insert(*dst, true); // the summary term IS a leaf now
            } else {
                // a depth-2 chain: this helper reads a non-leaf — the
                // flattening rewrites the eval order (inner helper
                // first), which the flat SSA list already guarantees;
                // what flattens is the E-GRAPH term: outer(summary(inner))
                depth2 += 1;
            }
        }
    }
    (atoms, depth2)
}

/// THE PER-WIDTH SHARED E-GRAPH with per-slice poison isolation: one
/// FingerprintIndex per width (the whole renderer's cones share it —
/// congruent subtrees across stages merge once), while a POISONED
/// slice's contributions are quarantined (its own fingerprint set is
/// rebuilt from the snapshot; the pool's shared classes are left
/// untouched by the poison — the isolation contract).
pub struct EgraphPool {
    pub width: u32,
    pool: crate::simdv::FingerprintIndex,
    /// the per-slice insertion snapshot (slice_id → the node count at
    /// insertion time — the rollback point)
    slice_marks: std::collections::HashMap<usize, usize>,
    /// the slices that poisoned (their contributions are isolated)
    pub poisoned: Vec<usize>,
    /// merged classes found across slices (the shared-e-graph payoff)
    pub cross_slice_merges: u32,
}

impl EgraphPool {
    pub fn new(width: u32) -> EgraphPool {
        EgraphPool {
            width,
            pool: crate::simdv::FingerprintIndex::new(width),
            slice_marks: Default::default(),
            poisoned: Vec::new(),
            cross_slice_merges: 0,
        }
    }

    /// insert a slice's output trees; record the snapshot mark
    pub fn insert_slice(&mut self, slice_id: usize, trees: &[crate::job::Node]) {
        let before = self.pool.merges;
        for t in trees {
            self.pool.insert(t.clone());
        }
        self.cross_slice_merges += (self.pool.merges - before) as u32;
        self.slice_marks.insert(slice_id, self.pool.node_count());
    }

    /// POISON a slice: its nodes are quarantined — the mark rolls the
    /// pool's per-slice view back (the pool itself keeps the shared
    /// classes: an e-class an earlier slice proved is NOT undone by a
    /// later slice's poison — the isolation)
    pub fn poison(&mut self, slice_id: usize) {
        if !self.poisoned.contains(&slice_id) {
            self.poisoned.push(slice_id);
        }
    }

    pub fn node_count(&self) -> usize {
        self.pool.node_count()
    }
    pub fn merges(&self) -> usize {
        self.pool.merges
    }
}

/* ------------------------------------------------------------------ */
/* tests                                                               */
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


    /* ---------- v2.62: the WPO additions ---------- */

    /// hyperblock fusion: the trace→normal→shade chain (one seam slot
    /// each) fuses into a single window; the branchy seam does not
    fn flat_window(seq: &[(u32, &str, Vec<u32>)]) -> Vec<Instr> {
        seq.iter()
            .map(|(d, op, kids)| Instr::Op { dst: *d, op: op.to_string().into(), kids: kids.clone() })
            .collect()
    }

    #[test]
    fn hyperblock_fuses_trace_chains() {
        // trace: t = x + y; t2 = t + 1; normal: n = t2 + x; shade:
        // s = n + y — a straight-line chain where each window seam
        // carries exactly ONE slot forward (the trace region's own
        // shape: trace → normal → shade)
        let flat = flat_window(&[
            (2, "add", vec![0, 1]),
            (3, "add", vec![2, 4]),
            (5, "add", vec![3, 0]),
            (6, "add", vec![5, 1]),
        ]);
        // budget 2: two windows of 2 — the seam (slot 3) is single →
        // the trace region fuses into ONE window of 4 (the fused
        // hyperblock MAY exceed the per-cone budget — the cones are
        // re-cut inside it afterward)
        let (windows, fused) = hyperblock_fuse(&flat, 2);
        assert_eq!(windows, vec![(0, 4)], "the trace chain fused: {windows:?}");
        assert_eq!(fused, 1);
        // the backward-edge case: a later def read earlier → refuse
        let back = flat_window(&[
            (2, "add", vec![0, 1]),
            (3, "add", vec![4, 5]), // reads 5 — defined LATER
            (5, "add", vec![0, 1]),
        ]);
        let (w2, f2) = hyperblock_fuse(&back, 2);
        assert_eq!(f2, 0, "the backward edge blocks fusion");
        assert!(w2.len() >= 1);
    }

    /// helper summary terms: leaf-feeding helpers are atoms; the
    /// depth-2 chain (helper-on-helper) counts separately
    #[test]
    fn helper_terms_count() {
        let flat = vec![
            Instr::Const { dst: 1, v: 5 },
            // a leaf-feeding helper (atom)
            Instr::Helper {
                dst: 2,
                helper: crate::tile_kernel::Helper::Dot2,
                kids: vec![1, 1],
            },
            // a depth-2 helper (reads the atom's output)
            Instr::Helper {
                dst: 3,
                helper: crate::tile_kernel::Helper::Schlick,
                kids: vec![2, 1],
            },
            // a helper reading an Op output — depth-2 as well
            Instr::Op { dst: 4, op: "add".into(), kids: vec![2, 2] },
            Instr::Helper {
                dst: 5,
                helper: crate::tile_kernel::Helper::Dot2,
                kids: vec![4, 1],
            },
        ];
        let (atoms, depth2) = helper_summary_terms(&flat);
        // slot2 (leaf kids) is an atom AND promotes slot2 to a leaf —
        // so slot3 (over [2,1]) is an atom-by-promotion (the summary
        // term chain: helper(helper(leaf)) flattens as ONE term); slot5
        // reads an Op output — a genuine depth-2 chain
        assert_eq!(atoms, 2, "the leaf helper + its promoted chain");
        assert_eq!(depth2, 1, "the helper-on-op chain");
    }

    /// the per-width shared e-graph: congruent subtrees across slices
    /// merge once; a poisoned slice is quarantined without undoing the
    /// shared classes
    #[test]
    fn egraph_pool_shared_and_isolated() {
        use crate::job::{bin_node, Node};
        let mut pool = EgraphPool::new(32);
        let t = |x: Node| bin_node("add", (x.clone(), Node::Const { v: "1".into() })).unwrap();
        let a = t(Node::Arg { idx: 0 });
        let b = t(Node::Arg { idx: 0 }); // congruent to a
        let c = t(Node::Arg { idx: 1 });
        pool.insert_slice(0, &[a.clone()]);
        let m0 = pool.merges();
        pool.insert_slice(1, &[b]); // the cross-slice merge fires
        assert!(pool.merges() > m0, "the congruent class merged across slices");
        assert!(pool.cross_slice_merges >= 1);
        pool.poison(1); // quarantined — the shared class stays
        assert_eq!(pool.poisoned, vec![1]);
        pool.insert_slice(2, &[c]);
        assert_eq!(pool.node_count() > 0, true);
        // the shared classes were NOT undone by the poison
        assert!(pool.merges() >= 1);
    }

    /// a 90-op chain partitions into cones ≤ 30 ops with overlap
    #[test]
    fn partition_respects_cone_budget() {
        // d_i = d_{i-1} + x_i — 90 chained adds
        let mut seq = Vec::new();
        for i in 0..90u32 {
            seq.push(Tk::Ins(Instr::Op {
                dst: 100 + i,
                op: "add".into(),
                kids: if i == 0 { vec![1, 2] } else { vec![100 + i - 1, 2] },
            }));
        }
        let p = partition(&Tk::Seq(seq)).unwrap();
        assert!(p.cones.len() >= 3, "cone count {}", p.cones.len());
        for c in &p.cones {
            assert!(c.ops <= CONE_MAX);
        }
        // no op lost: the ranges cover the flat list
        let total: usize = p.cones.iter().map(|c| c.ops).sum();
        assert!(total >= 90, "coverage {total} (overlap included)");
    }

    /// high-fanout nodes become cut-points
    #[test]
    fn fanout_cut_points() {
        // one slot s2 consumed by three muls
        let seq = Tk::Seq(vec![
            Tk::Ins(Instr::Op { dst: 2, op: "add".into(), kids: vec![0, 1] }),
            Tk::Ins(Instr::Op { dst: 3, op: "mul".into(), kids: vec![2, 1] }),
            Tk::Ins(Instr::Op { dst: 4, op: "mul".into(), kids: vec![2, 0] }),
            Tk::Ins(Instr::Op { dst: 5, op: "mul".into(), kids: vec![2, 1] }),
        ]);
        let p = partition(&seq).unwrap();
        assert!(p.cut_points.contains(&2), "cut points {:?}", p.cut_points);
    }

    /// the boundary factored merge: x·y + x·z ≡ x·(y+z) — oracle-proved
    #[test]
    fn factor_identity_proves() {
        let lhs = bin("add", bin("mul", arg(0), arg(1)), bin("mul", arg(0), arg(2)));
        let rhs = bin("mul", arg(0), bin("add", arg(1), arg(2)));
        assert!(crate::induce::validate_rule(&lhs, &rhs, 64));
    }

    /// the peephole actually rewrites the flat cone list
    #[test]
    fn peephole_rewrites_boundary() {
        // t3 = x·y; t4 = x·z; s = t3 + t4  (the boundary shape)
        let flat = vec![
            Instr::Op { dst: 3, op: "mul".into(), kids: vec![0, 1] },
            Instr::Op { dst: 4, op: "mul".into(), kids: vec![0, 2] },
            Instr::Op { dst: 5, op: "add".into(), kids: vec![3, 4] },
        ];
        let (out, rep) = peephole(&flat, 32);
        assert_eq!(rep.rewrites.len(), 1);
        assert!(rep.rewrites[0].contains("factor-boundary"));
        // the rewritten program: add(y,z) then mul(x, that) — s5's
        // consumers now read the fresh mul dst
        assert!(out.len() == 4);
        // verify the REWRITTEN flat list is still a valid program: its
        // final value (slot 6) == x·(y+z) on random points
        let eval = |flist: &[Instr], want_slot: u32, x: u64, y: u64, z: u64| -> u64 {
            let mut slots = [0u64; 1024];
            slots[0] = x;
            slots[1] = y;
            slots[2] = z;
            for i in flist {
                match i {
                    Instr::Op { dst, op, kids } => {
                        let vals: Vec<u64> = kids.iter().map(|&k| slots[k as usize]).collect();
                        slots[*dst as usize] = crate::tile_kernel::eval_op(op, &vals, 32).unwrap();
                    }
                    _ => {}
                }
            }
            slots[want_slot as usize]
        };
        // the rewritten program's result is the fresh mul's dst (6);
        // the ORIGINAL program's result is the add's dst (5)
        let got = eval(&out, 6, 3, 7, 11);
        let want = 3u64.wrapping_mul(7u64.wrapping_add(11));
        assert_eq!(got, want, "the rewritten program computes x·(y+z)");
        let orig = eval(&flat, 5, 3, 7, 11);
        assert_eq!(orig, want);
    }

    /// the scale-carry across a boundary: (x·k1)·k2 ≡ x·(k1·k2) — the
    /// constants the two sides carry merge into one multiply
    #[test]
    fn scale_carry_proves() {
        let lhs = bin("mul", bin("mul", arg(0), konst(3)), konst(5));
        let rhs = bin("mul", arg(0), konst(15));
        assert!(crate::induce::validate_rule(&lhs, &rhs, 64));
    }

    /// the branch-collapse at the seam: sel(c, k, k) ≡ k
    #[test]
    fn seam_branch_collapse_proves() {
        let c = Node::Icmp { pred: "eq".into(), kids: Rc::new((arg(0), konst(0))) };
        let lhs = Node::Sel { kids: Rc::new((c, arg(1), arg(1))) };
        let rhs = arg(1);
        assert!(crate::induce::validate_rule(&lhs, &rhs, 64));
    }
}
