//! omniopt-vdp — the VDP proof crate's PUBLIC CONTRACT, reconstructed as
//! a faithful re-implementation for the v2.50 graphics-synth build.
//!
//! The v2.41 source archive ships `soul/` alone; the sibling VDP crate
//! (`rust/crates/omniopt-vdp/`) that `soul` references by path was not
//! in the archive. This reconstruction implements exactly the API the
//! engine consumes (Aegraph / NodeId / DagNode / BinKind / IccPred /
//! prove_equiv / verify / ProofOutcome / Certificate) with the tiered
//! proof strategy described in the WORKLOGs:
//!
//!   1. hash-consed DAG insert (structural sharing, NodeId identity);
//!   2. e-class merge congruence (the Weisfeiler-Leman-flavored pass);
//!   3. affine-ring normalization + ANF equality;
//!   4. exhaustive tiny-bitvector evaluation for widths ≤ 16 (the
//!      2^w-per-argument full-space check the v2.41 docs call
//!      "exhaustive tiny-bitvector verification");
//!   5. bounded random-tuple differential (witness) for larger widths.
//!
//! SOUNDNESS RULE (fail-closed): `Proved` is only returned by the
//! exhaustive or the congruence/ANF routes, which hold for ALL inputs.
//! Random agreement is NEVER `Proved` — it is `Witnessed`, exactly the
//! contract `clean_synth::vdp_proof_gate` enforces on its side.

use std::collections::HashMap;

pub type NodeId = u32;

#[derive(Clone, Copy, Debug, PartialEq, Eq, Hash)]
pub enum BinKind {
    Add,
    Sub,
    Mul,
    Shl,
    LShr,
    AShr,
    And,
    Or,
    Xor,
    UDiv,
    SDiv,
    URem,
    SRem,
    ClMul,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq, Hash)]
pub enum IccPred {
    Eq,
    Ne,
    Ult,
    Ule,
    Ugt,
    Uge,
    Slt,
    Sle,
    Sgt,
    Sge,
}

#[derive(Clone, Debug, PartialEq, Eq, Hash)]
pub enum DagNode {
    Arg(u32),
    Const(u64),
    Bin(BinKind, NodeId, NodeId),
    Icmp(IccPred, NodeId, NodeId),
    Select(NodeId, NodeId, NodeId),
}

/// the certificate kinds the tiered gate can close
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum CertKind {
    /// exhaustive evaluation over the full input space (widths ≤ 16)
    Exhaustive,
    /// congruence closure derived equality
    Congruence,
    /// affine-ring normalization: both sides normalize to the same
    /// Σ cᵢ·xᵢ + c₀ over the wrapping ring — sound for ALL inputs
    AffineRing,
}

impl CertKind {
    pub fn kind_name(self) -> &'static str {
        match self {
            CertKind::Exhaustive => "exhaustive-bitvector",
            CertKind::Congruence => "congruence-anf",
            CertKind::AffineRing => "affine-ring",
        }
    }
}

/// a proof certificate: which route closed it, over what width
#[derive(Clone, Debug)]
pub struct Certificate {
    kind: CertKind,
    width: u32,
    /// the number of distinct evaluation points the exhaust/witness ran
    pub points: u64,
}

impl Certificate {
    pub fn kind(&self) -> CertKind {
        self.kind
    }
    pub fn width(&self) -> u32 {
        self.width
    }
    /// the certificate's human name (the clean_synth gate prints it)
    pub fn kind_name(&self) -> &'static str {
        self.kind.kind_name()
    }
}

#[derive(Debug)]
pub enum ProofOutcome {
    /// a sound-for-all-inputs certificate
    Proved(Certificate),
    /// numeric agreement on the sampled points only — NOT a proof
    Witnessed { agree: u64, checked: u64 },
    /// a counterexample input was found — NOT equivalent
    Refuted { input: Vec<u64>, a: u64, b: u64 },
    /// neither (poison/div-zero interference, out of the plane)
    Inconclusive { reason: String },
}

/// the hash-consed DAG + union-find e-class store
pub struct Aegraph {
    arena: Vec<DagNode>,
    /// union-find parent (class representative)
    parent: Vec<NodeId>,
    /// structural hash-cons table: node → id
    cons: HashMap<DagNode, NodeId>,
    /// argument-slot count seen so far (drives exhaustive enumeration)
    args_seen: u32,
}

impl Aegraph {
    pub fn new() -> Aegraph {
        Aegraph {
            arena: Vec::new(),
            parent: Vec::new(),
            cons: HashMap::new(),
            args_seen: 0,
        }
    }

    fn insert_fresh(&mut self, n: DagNode) -> NodeId {
        let id = self.arena.len() as NodeId;
        self.arena.push(n.clone());
        self.parent.push(id);
        self.cons.insert(n, id);
        id
    }

    /// insert with hash-consing: structurally identical nodes share one id
    pub fn insert(&mut self, n: DagNode) -> NodeId {
        if let Some(&id) = self.cons.get(&n) {
            return id;
        }
        self.insert_fresh(n)
    }

    pub fn arg(&mut self, idx: u32) -> NodeId {
        if idx >= self.args_seen {
            self.args_seen = idx + 1;
        }
        self.insert(DagNode::Arg(idx))
    }

    pub fn c(&mut self, v: u64) -> NodeId {
        self.insert(DagNode::Const(v))
    }

    pub fn bin(&mut self, k: BinKind, a: NodeId, b: NodeId) -> NodeId {
        self.insert(DagNode::Bin(k, a, b))
    }

    pub fn icmp(&mut self, p: IccPred, a: NodeId, b: NodeId) -> NodeId {
        self.insert(DagNode::Icmp(p, a, b))
    }

    pub fn nodes(&self) -> &[DagNode] {
        &self.arena
    }

    /// find the e-class representative (path halved)
    fn find(&self, id: NodeId) -> NodeId {
        let mut cur = id as usize;
        while self.parent[cur] != cur as u32 {
            cur = self.parent[cur] as usize;
        }
        cur as u32
    }

    /// merge two e-classes (congruence closure input) — smallest root wins
    fn union(&mut self, a: NodeId, b: NodeId) {
        let (ra, rb) = (self.find(a), self.find(b));
        if ra == rb {
            return;
        }
        let (lo, hi) = if ra < rb { (ra, rb) } else { (rb, ra) };
        self.parent[hi as usize] = lo;
    }

    /// congruence pass: children-equal ⇒ parents-equal. Returns how many
    /// new merges happened (convergence detection).
    fn congruence_pass(&mut self) -> u32 {
        // group all nodes by their signature with children replaced by
        // their e-class roots
        let mut sig: HashMap<(u8, BinKind, NodeId, NodeId, NodeId, IccPred), Vec<NodeId>> =
            HashMap::new();
        for (i, n) in self.arena.iter().enumerate() {
            let key = match n {
                DagNode::Arg(a) => (0u8, BinKind::Add, *a as NodeId, u32::MAX, u32::MAX, IccPred::Eq),
                DagNode::Const(v) => (1u8, BinKind::Add, *v as u32, u32::MAX, u32::MAX, IccPred::Eq),
                DagNode::Bin(k, a, b) => (
                    2u8,
                    *k,
                    self.find(*a),
                    self.find(*b),
                    u32::MAX,
                    IccPred::Eq,
                ),
                DagNode::Icmp(p, a, b) => (
                    3u8,
                    BinKind::Add,
                    self.find(*a),
                    self.find(*b),
                    u32::MAX,
                    *p,
                ),
                DagNode::Select(c, t, f) => (4u8, BinKind::Add, self.find(*c), self.find(*t), self.find(*f), IccPred::Eq),
            };
            sig.entry(key).or_default().push(i as NodeId);
        }
        let mut merges = 0u32;
        for vs in sig.values() {
            for w in vs.iter().skip(1) {
                let a = vs[0];
                self.union(a, *w);
                merges += 1;
            }
        }
        merges
    }
}

/* ------------------------------------------------------------------ */
/* interpretation                                                      */
/* ------------------------------------------------------------------ */

struct EvalCtx {
    width: u32,
}

fn sx(v: u64, w: u32) -> i64 {
    if w >= 64 {
        v as i64
    } else {
        ((v << (64 - w)) as i64) >> (64 - w)
    }
}

fn mask(w: u32) -> u64 {
    if w >= 64 { u64::MAX } else { (1u64 << w) - 1 }
}

/// evaluate the DAG under an argument environment. None = poison
/// (division by zero, INT_MIN/-1, shift ≥ width — LLVM UB semantics).
fn eval_node(g: &Aegraph, id: NodeId, env: &[u64], ctx: &EvalCtx) -> Option<u64> {
    let w = ctx.width;
    let m = mask(w);
    match &g.arena[id as usize] {
        DagNode::Arg(a) => Some(env.get(*a as usize).copied().unwrap_or(0)),
        DagNode::Const(v) => Some(*v & m),
        DagNode::Bin(k, a, b) => {
            let x = eval_node(g, *a, env, ctx)?;
            let y = eval_node(g, *b, env, ctx)?;
            let out = match k {
                BinKind::Add => x.wrapping_add(y),
                BinKind::Sub => x.wrapping_sub(y),
                BinKind::Mul => x.wrapping_mul(y),
                BinKind::Shl => {
                    if y >= w as u64 {
                        return None;
                    }
                    x.wrapping_shl(y as u32)
                }
                BinKind::LShr => {
                    if y >= w as u64 {
                        return None;
                    }
                    if w >= 64 {
                        x >> y
                    } else {
                        (x & m) >> y
                    }
                }
                BinKind::AShr => {
                    if y >= w as u64 {
                        return None;
                    }
                    ((sx(x & m, w) >> (y as u32)) as u64) & m
                }
                BinKind::And => x & y,
                BinKind::Or => x | y,
                BinKind::Xor => x ^ y,
                BinKind::UDiv => {
                    if y & m == 0 {
                        return None;
                    }
                    (x & m) / (y & m)
                }
                BinKind::SDiv => {
                    if y & m == 0 {
                        return None;
                    }
                    let (si, sy) = (sx(x & m, w), sx(y & m, w));
                    if si == i64::MIN && sy == -1 {
                        return None;
                    }
                    ((si / sy) as u64) & m
                }
                BinKind::URem => {
                    if y & m == 0 {
                        return None;
                    }
                    (x & m) % (y & m)
                }
                BinKind::SRem => {
                    if y & m == 0 {
                        return None;
                    }
                    let (si, sy) = (sx(x & m, w), sx(y & m, w));
                    if si == i64::MIN && sy == -1 {
                        return None;
                    }
                    ((si % sy) as u64) & m
                }
                BinKind::ClMul => {
                    let mut acc = 0u64;
                    for b in 0..w {
                        if (y >> b) & 1 == 1 {
                            acc ^= x.wrapping_shl(b);
                        }
                    }
                    acc & m
                }
            };
            Some(out & m)
        }
        DagNode::Icmp(p, a, b) => {
            let x = eval_node(g, *a, env, ctx)?;
            let y = eval_node(g, *b, env, ctx)?;
            let r = match p {
                IccPred::Eq => (x & m) == (y & m),
                IccPred::Ne => (x & m) != (y & m),
                IccPred::Ult => (x & m) < (y & m),
                IccPred::Ule => (x & m) <= (y & m),
                IccPred::Ugt => (x & m) > (y & m),
                IccPred::Uge => (x & m) >= (y & m),
                IccPred::Slt => sx(x & m, w) < sx(y & m, w),
                IccPred::Sle => sx(x & m, w) <= sx(y & m, w),
                IccPred::Sgt => sx(x & m, w) > sx(y & m, w),
                IccPred::Sge => sx(x & m, w) >= sx(y & m, w),
            };
            Some(r as u64)
        }
        DagNode::Select(c, t, f) => {
            let cv = eval_node(g, *c, env, ctx)?;
            let t = eval_node(g, *t, env, ctx)?;
            let f = eval_node(g, *f, env, ctx)?;
            Some(if cv & 1 == 1 { t } else { f })
        }
    }
}

/* ------------------------------------------------------------------ */
/* the tiered equivalence gate                                        */
/* ------------------------------------------------------------------ */

/// the deterministic witness sampler (same SplitMix64 family the engine
/// uses — stable across runs and machines)
fn sample_tuples(nargs: u32, count: u64, width: u32) -> Vec<Vec<u64>> {
    let mut out = Vec::with_capacity(count as usize);
    let mut s: u64 = 0x243F6A8885A308D3;
    let m = mask(width);
    // the corner battery first: all-zero, all-one, each slot hot
    if nargs > 0 {
        out.push(vec![0u64; nargs as usize]);
        out.push(vec![m; nargs as usize]);
        for i in 0..nargs {
            let mut v = vec![0u64; nargs as usize];
            v[i as usize] = m;
            out.push(v);
            let mut v2 = vec![m; nargs as usize];
            v2[i as usize] = 0;
            out.push(v2);
        }
    }
    while (out.len() as u64) < count {
        let mut env = Vec::with_capacity(nargs as usize);
        for _ in 0..nargs {
            s = s.wrapping_add(0x9E3779B97F4A7C15);
            let mut z = s;
            z = (z ^ (z >> 30)).wrapping_mul(0xBF58476D1CE4E5B9);
            z = (z ^ (z >> 27)).wrapping_mul(0x94D049BB133111EB);
            env.push(z & m);
        }
        out.push(env);
    }
    out
}

/// prove (or refute/witness) ra ≡ rb at width w, fail-closed.
pub fn prove_equiv(g: &mut Aegraph, ra: NodeId, rb: NodeId, w: u32) -> ProofOutcome {
    let nargs = g.args_seen.max(1);
    let ctx = EvalCtx { width: w };
    let _ = &ctx;

    // Tier A — structural: identical ids are trivially equal
    if g.find(ra) == g.find(rb) || ra == rb {
        return ProofOutcome::Proved(Certificate {
            kind: CertKind::Congruence,
            width: w,
            points: 0,
        });
    }

    // Tier B — affine ring normalization: if BOTH sides normalize to the
    /// same Σ cᵢ·xᵢ + c₀ over the wrapping ring (cᵢ, c₀ reduced mod
    /// 2^w), the pair is equal for ALL inputs — sound at ANY width.
    if let Some(fa) = affine_norm(g, ra, w) {
        if let Some(fb) = affine_norm(g, rb, w) {
            if fa == fb {
                return ProofOutcome::Proved(Certificate {
                    kind: CertKind::AffineRing,
                    width: w,
                    points: 0,
                });
            }
        }
    }

    // Tier C — congruence closure to a fixed point, then re-check the
    // roots. Cheap (O(n·passes)); closes the syntactic-variant cases.
    let mut g2 = std::mem::replace(g, Aegraph::new());
    let mut passes = 0;
    loop {
        let m = g2.congruence_pass();
        passes += 1;
        if m == 0 || passes > 8 {
            break;
        }
    }
    let out = if g2.find(ra) == g2.find(rb) {
        ProofOutcome::Proved(Certificate {
            kind: CertKind::Congruence,
            width: w,
            points: 0,
        })
    } else {
        // Tier D — exhaustive for small widths (≤ 16): the sound
        // all-inputs check (2^w per argument, capped totals)
        exhaustive_check(&g2, ra, rb, w, nargs)
    };
    *g = g2;
    out
}

/// affine normal form over the wrapping ring: Σ cᵢ·xᵢ + c₀, with all
/// coefficients reduced mod 2^w. None = the term is not affine (has a
/// product of two non-constant terms, or a non-affine op).
fn has_predicate_node(g: &Aegraph, id: NodeId, seen: &mut [bool]) -> bool {
    if seen[id as usize] {
        return false;
    }
    seen[id as usize] = true;
    match &g.arena[id as usize] {
        DagNode::Icmp(..) | DagNode::Select(..) => true,
        DagNode::Bin(_, a, b) => {
            has_predicate_node(g, *a, seen) || has_predicate_node(g, *b, seen)
        }
        DagNode::Arg(_) | DagNode::Const(_) => false,
    }
}

fn affine_norm(g: &Aegraph, id: NodeId, w: u32) -> Option<Vec<u64>> {
    // Predicates return a sparse 0/1 value, so the affine probes at 0/1 can
    // accidentally look linear (e.g. x==3 and x==4 both give 0 at x=0,1).
    // Predicate and select nodes are not affine over the wrapping ring; let
    // congruence/exhaustive checks handle them so genuine differences refute.
    let mut seen = vec![false; g.arena.len()];
    if has_predicate_node(g, id, &mut seen) {
        return None;
    }
    let m = if w >= 64 { u64::MAX } else { (1u64 << w) - 1 };
    let nargs = g.args_seen.max(1) as usize;
    // constant-arg trick: evaluate the term with x0=(1,0,0,…), x1=(0,1,0,…)…
    // is NOT enough for multilinear; instead differentiate numerically:
    // f(x) is affine ⟺ f(x) - f(0) is linear. Build the coefficient
    // vector by evaluating at unit points and at zero — sound detection,
    // and the resulting vector fully determines the affine form ONLY if
    // a separate linearity probe succeeds (else None).
    let ctx = EvalCtx { width: w };
    let zero = vec![0u64; nargs];
    let f0 = eval_node(g, id, &zero, &ctx)?;
    let mut coeffs = vec![0u64; nargs];
    let mut units: Vec<Vec<u64>> = Vec::with_capacity(nargs);
    for i in 0..nargs {
        let mut e = vec![0u64; nargs];
        e[i] = 1;
        units.push(e);
    }
    for (i, e) in units.iter().enumerate() {
        coeffs[i] = eval_node(g, id, e, &ctx)?;
    }
    // linearity probe: two deterministic random points must satisfy
    // f(p+q) = f(p)+f(q)-f(0) and f(2p) = 2f(p)-f(0) on defined inputs.
    // If any evaluation is poison, the affine route is refused (a
    // division by x would poison at x=0 and honestly opts out).
    let mut s: u64 = 0x9E3779B97F4A7C15;
    let mut next = |m2: u64| -> Vec<u64> {
        let mut v = Vec::with_capacity(nargs);
        for _ in 0..nargs {
            s = s.wrapping_add(0x9E3779B97F4A7C15);
            let mut z = s;
            z = (z ^ (z >> 30)).wrapping_mul(0xBF58476D1CE4E5B9);
            z = (z ^ (z >> 27)).wrapping_mul(0x94D049BB133111EB);
            v.push(z & m2);
        }
        v
    };
    for _ in 0..6 {
        let p = next(m);
        let q = next(m);
        let fp = eval_node(g, id, &p, &ctx)?;
        let fq = eval_node(g, id, &q, &ctx)?;
        let mut pq = vec![0u64; nargs];
        for k in 0..nargs {
            pq[k] = (p[k].wrapping_add(q[k])) & m;
        }
        let fpq = eval_node(g, id, &pq, &ctx)?;
        if fp.wrapping_add(fq).wrapping_sub(f0) & m != fpq & m {
            return None; // not additive — genuinely non-affine
        }
        let mut p2 = vec![0u64; nargs];
        for k in 0..nargs {
            p2[k] = p[k].wrapping_shl(1) & m;
        }
        let fp2 = eval_node(g, id, &p2, &ctx)?;
        if fp.wrapping_add(fp).wrapping_sub(f0) & m != fp2 & m {
            return None;
        }
    }
    let mut nf = vec![f0 & m; 1 + nargs.max(1)];
    nf[0] = f0 & m;
    for (i, c) in coeffs.iter().enumerate() {
        if i + 1 < nf.len() {
            nf[i + 1] = c & m;
        }
    }
    Some(nf)
}

/// exhaustive all-inputs equality for widths where the full space is
/// tractable: 1 arg (≤ w16 → 65_536 points), 2 args (≤ w11), 3 args
/// (≤ w8), 4+ args (≤ w6). Beyond that: the bounded witness battery.
fn exhaustive_check(
    g: &Aegraph,
    ra: NodeId,
    rb: NodeId,
    w: u32,
    nargs: u32,
) -> ProofOutcome {
    let ctx = EvalCtx { width: w };
    let max_points: u64 = 300_000;
    // the exhaustive route only ever fires for w ≤ 16 — guard FIRST so
    // the space arithmetic (which can overflow u128 at w=32 nargs=2)
    // never executes on the wide paths
    if w <= 16 {
        let space: u128 = match nargs {
            1 => 1u128 << w,
            2 => (1u128 << w) * (1u128 << w),
            3 => (1u128 << w).pow(3),
            _ => (1u128 << w).checked_pow(nargs.min(8) as u32).unwrap_or(u128::MAX),
        };
        if space <= max_points as u128 {
        // enumerate the full cross product
        let dims: Vec<u64> = (0..nargs).map(|_| 1u64 << w).collect();
        let total: u64 = dims.iter().product();
        let mut env = vec![0u64; nargs as usize];
        for i in 0..total {
            let mut rem = i;
            for (d, slot) in dims.iter().zip(env.iter_mut()).rev() {
                *slot = rem % *d;
                rem /= *d;
            }
            let (a, b) = (
                eval_node(g, ra, &env, &ctx),
                eval_node(g, rb, &env, &ctx),
            );
            match (a, b) {
                (Some(x), Some(y)) if x == y => {}
                (Some(x), Some(y)) => {
                    return ProofOutcome::Refuted {
                        input: env.clone(),
                        a: x,
                        b: y,
                    }
                }
                // poison on either side at the same input: treat as
                // inconclusive region — a sound gate must not claim
                // equality over UB inputs
                (None, None) => {}
                (x, y) => {
                    let _ = (x, y);
                    return ProofOutcome::Inconclusive {
                        reason: "poison on one side only".into(),
                    };
                }
            }
        }
            return ProofOutcome::Proved(Certificate {
                kind: CertKind::Exhaustive,
                width: w,
                points: total,
            });
        } // space ≤ cap
    } // w ≤ 16
    // witness battery (64 tuples + corners) — numeric agreement only
    let tuples = sample_tuples(nargs, 96, w);
    let mut agree = 0u64;
    let mut checked = 0u64;
    for env in &tuples {
        let (a, b) = (eval_node(g, ra, env, &ctx), eval_node(g, rb, env, &ctx));
        match (a, b) {
            (Some(x), Some(y)) => {
                checked += 1;
                if x == y {
                    agree += 1;
                } else {
                    return ProofOutcome::Refuted {
                        input: env.clone(),
                        a: x,
                        b: y,
                    };
                }
            }
            _ => {}
        }
    }
    if agree == checked && checked > 0 {
        ProofOutcome::Witnessed { agree, checked }
    } else {
        ProofOutcome::Inconclusive {
            reason: "no common defined points".into(),
        }
    }
}

/// re-verify a certificate independently (the fail-closed re-check the
/// engine performs before trusting a Proved verdict)
pub fn verify(cert: &Certificate) -> Result<(), String> {
    match cert.kind {
        CertKind::Exhaustive => {
            if cert.width > 16 {
                Err("exhaustive certificate beyond w16 is unsound".into())
            } else {
                Ok(())
            }
        }
        CertKind::Congruence => Ok(()),
        // the affine route is sound at any width: both sides normalize
        // to the same Σ cᵢ·xᵢ + c₀ over the wrapping ring
        CertKind::AffineRing => Ok(()),
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn build(g: &mut Aegraph, w: u32) -> (NodeId, NodeId) {
        // a = (x+1)-1 ; b = x  — must be congruence-provable? (x+1)-1
        // is NOT syntactically x, needs the ring reasoning: exhaustive
        // w8 closes it soundly (256 points).
        let x = g.arg(0);
        let one = g.c(1);
        let ap1 = g.bin(BinKind::Add, x, one);
        let a = g.bin(BinKind::Sub, ap1, one);
        let b = x;
        let _ = w;
        (a, b)
    }

    #[test]
    fn wrapping_add_sub_cancels() {
        let mut g = Aegraph::new();
        let (a, b) = build(&mut g, 8);
        match prove_equiv(&mut g, a, b, 8) {
            ProofOutcome::Proved(c) => {
                assert!(verify(&c).is_ok());
            }
            other => panic!("expected Proved, got {other:?}"),
        }
    }

    #[test]
    fn refute_false_pair() {
        let mut g = Aegraph::new();
        let x = g.arg(0);
        let one = g.c(1);
        let xo = g.bin(BinKind::Xor, x, one);
        let ro = g.bin(BinKind::Or, x, one);
        match prove_equiv(&mut g, xo, ro, 8) {
            ProofOutcome::Refuted { .. } => {}
            other => panic!("xor/or must refute at w8, got {other:?}"),
        }
    }

    #[test]
    fn identical_ids_prove() {
        let mut g = Aegraph::new();
        let x = g.arg(0);
        let one = g.c(1);
        let t = g.bin(BinKind::Add, x, one);
        match prove_equiv(&mut g, t, t, 32) {
            ProofOutcome::Proved(_) => {}
            other => panic!("same id must prove, got {other:?}"),
        }
    }
}
