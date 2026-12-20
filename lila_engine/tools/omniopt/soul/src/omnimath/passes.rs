//! OmniMath·passes — the bit-exact rewrite engine (the Rust port of
//! `passes.py`).
//!
//! Two exactness tiers:
//!
//!  TIER A (unconditional): the rewrite preserves IEEE-754 binary32
//!  output bits for EVERY input, NaNs, infinities and signed zeros
//!  included.  CSE, constant folding, dead-code elimination, stage
//!  hoisting (pure motion), and the always-true algebraic identities.
//!
//!  TIER G (guarded): exact only under a machine-checked condition
//!  derived from interval analysis over the DECLARED input domain.
//!  x-x → 0 needs x finite; x+0 → x needs x ≠ -0; select elimination
//!  needs the condition provable from the domains.  The guarantee
//!  becomes: bit-identical for all inputs IN THE DECLARED DOMAIN — and
//!  the verifier samples that domain, its boundary shell included.
//!
//!  TIER B (approximate, opt-in, DEFAULT OFF): rewrites that change
//!  rounding (reciprocal multiply, FMA formation).  Reported separately
//!  with measured ULP histograms; they would break MOSAIC's determinism
//!  contract and are never part of the default pipeline.

use super::ast::*;
use super::f32 as F;
use super::interval::{analyze, bmay_zero, Bound, Iv};
use std::collections::{HashMap, HashSet};

fn is_one_const(n: &Node) -> bool {
    matches!(n.const_value(), Some(v) if v == 1.0)
}

fn is_zero_const(n: &Node) -> bool {
    matches!(n.const_value(), Some(v) if v == 0.0 && !v.is_nan())
}

/// +1 for +0.0, -1 for -0.0 (callers checked it is a zero)
fn zero_sign(n: &Node) -> i8 {
    match n.const_value() {
        Some(v) if v.is_sign_negative() => -1,
        _ => 1,
    }
}

pub fn program_eq(a: &Program, b: &Program) -> bool {
    a == b
}

// ---------------------------------------------------------------------------
// static constant evaluation  (TIER A: same ops, same rounding, earlier)

pub fn const_eval(n: &Node) -> Option<f64> {
    match n {
        Node::Const(bits) => Some(f32::from_bits(*bits) as f64),
        Node::Var(_) => None,
        Node::Bin(op, a, b) => {
            let (a, b) = (const_eval(a)?, const_eval(b)?);
            Some(match op {
                BinOp::Add => F::add(a, b),
                BinOp::Sub => F::sub(a, b),
                BinOp::Mul => F::mul(a, b),
                BinOp::Div => F::div(a, b),
                BinOp::Min => F::amin(a, b),
                BinOp::Max => F::amax(a, b),
                BinOp::Copysign => F::copysign(a, b),
            })
        }
        Node::Un(op, a) => {
            let a = const_eval(a)?;
            Some(match op {
                UnOp::Sqrt => F::sqrt(a),
                UnOp::Abs => a.abs(),
                UnOp::Neg => -a,
            })
        }
        Node::Sel(c, t, e) => {
            let c = bool_const(c)?;
            if c {
                const_eval(t)
            } else {
                const_eval(e)
            }
        }
        _ => None,
    }
}

/// True / false / unknown — for select conditions
pub fn bool_const(n: &Node) -> Option<bool> {
    match n {
        Node::Const(_) => None, // a float const is not a bool (Python parity)
        Node::Cmp(op, a, b) => {
            let (a, b) = (const_eval(a)?, const_eval(b)?);
            Some(match op {
                CmpOp::Lt => a < b,
                CmpOp::Le => a <= b,
                CmpOp::Gt => a > b,
                CmpOp::Ge => a >= b,
                CmpOp::Eq => a == b,
                CmpOp::Ne => a != b,
            })
        }
        Node::And(a, b) => {
            match (bool_const(a), bool_const(b)) {
                (Some(false), _) | (_, Some(false)) => Some(false),
                (Some(true), Some(true)) => Some(true),
                _ => None,
            }
        }
        Node::Or(a, b) => {
            match (bool_const(a), bool_const(b)) {
                (Some(true), _) | (_, Some(true)) => Some(true),
                (Some(false), Some(false)) => Some(false),
                _ => None,
            }
        }
        _ => None,
    }
}

fn fold_node(n: &Node) -> Node {
    if matches!(n, Node::Const(_) | Node::Var(_)) {
        return n.clone();
    }
    let n = n.map_kids(&mut fold_node);
    if let Node::Sel(c, t, e) = &n {
        if let Some(c) = bool_const(c) {
            return if c { t.as_ref().clone() } else { e.as_ref().clone() };
        }
    }
    if let Some(v) = const_eval(&n) {
        return Node::constant(v);
    }
    n
}

pub fn fold(p: &Program) -> Program {
    Program {
        lets: p
            .lets
            .iter()
            .map(|l| Let { name: l.name.clone(), expr: fold_node(&l.expr) })
            .collect(),
        ret: fold_node(&p.ret),
    }
}

// ---------------------------------------------------------------------------
// common subexpression elimination
// TIER A: an identical subexpression is the same ops on the same inputs, so
// computing it once and reusing the value is bit-exact by construction.

pub fn cse(p: &Program) -> Program {
    // occurrence counts over the whole program
    let mut counts: HashMap<Node, usize> = HashMap::new();
    fn walk(n: &Node, counts: &mut HashMap<Node, usize>) {
        *counts.entry(n.clone()).or_insert(0) += 1;
        for k in n.kids() {
            walk(k, counts);
        }
    }
    for l in &p.lets {
        walk(&l.expr, &mut counts);
    }
    walk(&p.ret, &mut counts);

    let shareable: HashSet<Node> = counts
        .iter()
        .filter(|(n, c)| **c >= 2 && n.cost() >= 1 && !matches!(n, Node::Const(_) | Node::Var(_)))
        .map(|(n, _)| n.clone())
        .collect();

    let mut names: HashMap<Node, String> = HashMap::new();
    let mut taken: HashSet<String> = p.lets.iter().map(|l| l.name.clone()).collect();
    let mut counter = 0usize;
    let mut pending: Vec<Let> = Vec::new();

    fn fresh(taken: &mut HashSet<String>, counter: &mut usize) -> String {
        loop {
            *counter += 1;
            let nm = format!("t{}", counter);
            if taken.insert(nm.clone()) {
                return nm;
            }
        }
    }

    fn rewrite(
        n: &Node,
        shareable: &HashSet<Node>,
        names: &mut HashMap<Node, String>,
        taken: &mut HashSet<String>,
        counter: &mut usize,
        pending: &mut Vec<Let>,
    ) -> Node {
        // children first: deps before users
        let n2 = n.map_kids(&mut |k| {
            rewrite(k, shareable, names, taken, counter, pending)
        });
        if shareable.contains(n) {
            if let Some(nm) = names.get(n) {
                return Node::Var(nm.clone());
            }
            let nm = fresh(taken, counter);
            names.insert(n.clone(), nm.clone());
            pending.push(Let { name: nm, expr: n2 });
            return Node::Var(names.get(n).unwrap().clone());
        }
        n2
    }

    let mut out: Vec<Let> = Vec::new();
    for l in &p.lets {
        let e = rewrite(
            &l.expr,
            &shareable,
            &mut names,
            &mut taken,
            &mut counter,
            &mut pending,
        );
        out.append(&mut pending);
        out.push(Let { name: l.name.clone(), expr: e });
    }
    let ret = rewrite(
        &p.ret,
        &shareable,
        &mut names,
        &mut taken,
        &mut counter,
        &mut pending,
    );
    out.append(&mut pending);
    Program { lets: out, ret }
}

// ---------------------------------------------------------------------------
// identities (TIER A + TIER G, each rule guarded or unguarded as in Python)

fn ident_node(n: &Node, domains: &HashMap<String, Iv>, changed: &mut bool) -> Node {
    let n = n.map_kids(&mut |k| ident_node(k, domains, changed));

    fn fire2(changed: &mut bool, rep: Node) -> Node {
        *changed = true;
        rep
    }

    match &n {
        Node::Bin(op, a, b) => match op {
            BinOp::Mul => {
                if is_one_const(a) {
                    return fire2(changed, b.as_ref().clone()); // 1*x = x
                }
                if is_one_const(b) {
                    return fire2(changed, a.as_ref().clone()); // x*1 = x
                }
                for (z, other) in [(a.as_ref(), b.as_ref()), (b.as_ref(), a.as_ref())] {
                    if is_zero_const(z) {
                        let iv = analyze(other, domains);
                        // x*0 = ±0 needs x finite (inf*0=NaN) and its sign known
                        if iv.finite() && iv.strictly_positive() {
                            let s = if zero_sign(z) > 0 { 0.0 } else { -0.0 };
                            return fire2(changed, Node::constant(F::copysign(0.0, s)));
                        }
                        if iv.finite() && iv.strictly_negative() {
                            let s = if zero_sign(z) > 0 { -0.0 } else { 0.0 };
                            return fire2(changed, Node::constant(F::copysign(0.0, s)));
                        }
                    }
                }
                n
            }
            BinOp::Div => {
                if is_one_const(b) {
                    return fire2(changed, a.as_ref().clone()); // x/1 = x
                }
                if a == b {
                    let iv = analyze(a, domains);
                    // x/x = 1 for every finite nonzero x
                    if iv.finite() && (pos(&iv.lo) || neg(&iv.hi)) {
                        return fire2(changed, Node::constant(1.0));
                    }
                }
                n
            }
            BinOp::Add => {
                if is_zero_const(b) && zero_sign(b) > 0 {
                    let iv = analyze(a, domains);
                    // (-0)+(+0) = +0 ≠ -0: require x ≠ -0
                    if iv.finite() && (pos(&iv.lo) || neg(&iv.hi)) {
                        return fire2(changed, a.as_ref().clone());
                    }
                }
                if is_zero_const(a) && zero_sign(a) > 0 {
                    let iv = analyze(b, domains);
                    if iv.finite() && (pos(&iv.lo) || neg(&iv.hi)) {
                        return fire2(changed, b.as_ref().clone());
                    }
                }
                n
            }
            BinOp::Sub => {
                if is_zero_const(b) && zero_sign(b) > 0 {
                    return fire2(changed, a.as_ref().clone()); // x-(+0) = x, bitwise for ALL x
                }
                if a == b {
                    let iv = analyze(a, domains);
                    // x-x = +0 exactly for finite x
                    if iv.finite() {
                        return fire2(changed, Node::constant(0.0));
                    }
                }
                n
            }
            BinOp::Min | BinOp::Max => {
                if a == b {
                    return fire2(changed, a.as_ref().clone());
                }
                n
            }
            BinOp::Copysign => {
                if let Node::Un(UnOp::Abs, inner) = a.as_ref() {
                    return fire2(
                        changed,
                        Node::Bin(BinOp::Copysign, inner.clone(), b.clone()),
                    ); // sign overwritten
                }
                n
            }
        },
        Node::Un(op, a) => match op {
            UnOp::Abs => {
                if let Node::Un(UnOp::Abs, inner) = a.as_ref() {
                    return fire2(changed, Node::Un(UnOp::Abs, inner.clone()));
                }
                n
            }
            UnOp::Neg => {
                if let Node::Un(UnOp::Neg, inner) = a.as_ref() {
                    return fire2(changed, inner.as_ref().clone()); // -(-x) = x
                }
                n
            }
            _ => n,
        },
        Node::Sel(c, t, e) => {
            if t == e {
                return fire2(changed, t.as_ref().clone()); // equal arms
            }
            let _ = c;
            n
        }
        _ => n,
    }
}

/// bound is a strictly positive finite rational
fn pos(b: &Bound) -> bool {
    b.as_fin().map(|f| !f.is_zero() && !f.is_neg()).unwrap_or(false)
}

/// bound is a strictly negative finite rational
fn neg(b: &Bound) -> bool {
    b.as_fin().map(|f| f.is_neg()).unwrap_or(false)
}

pub fn identities(p: &Program, domains: &HashMap<String, Iv>) -> Program {
    let mut p = p.clone();
    for _ in 0..10 {
        let mut changed = false;
        let lets: Vec<Let> = p
            .lets
            .iter()
            .map(|l| Let {
                name: l.name.clone(),
                expr: ident_node(&l.expr, domains, &mut changed),
            })
            .collect();
        let ret = ident_node(&p.ret, domains, &mut changed);
        let p2 = fold(&Program { lets, ret });
        if !changed || program_eq(&p2, &p) {
            return p2;
        }
        p = p2;
    }
    p
}

// ---------------------------------------------------------------------------
// select elimination (TIER G: condition proven from the declared domain)

/// True / false / None (unknown).  Compares need NaN-free sides.
fn prove_bool(n: &Node, domains: &HashMap<String, Iv>) -> Option<bool> {
    match n {
        Node::And(a, b) => {
            match (prove_bool(a, domains), prove_bool(b, domains)) {
                (Some(false), _) | (_, Some(false)) => Some(false),
                (Some(true), Some(true)) => Some(true),
                _ => None,
            }
        }
        Node::Or(a, b) => {
            match (prove_bool(a, domains), prove_bool(b, domains)) {
                (Some(true), _) | (_, Some(true)) => Some(true),
                (Some(false), Some(false)) => Some(false),
                _ => None,
            }
        }
        Node::Cmp(op, a, b) => {
            let ia = analyze(a, domains);
            let ib = analyze(b, domains);
            if ia.nan || ib.nan {
                return None;
            }
            let (lo_a, hi_a, lo_b, hi_b) = (&ia.lo, &ia.hi, &ib.lo, &ib.hi);
            let disjoint =
                hi_a.cmp_b(lo_b) == std::cmp::Ordering::Less
                    || lo_a.cmp_b(hi_b) == std::cmp::Ordering::Greater;
            use std::cmp::Ordering::*;
            match op {
                CmpOp::Lt => {
                    if hi_a.cmp_b(lo_b) == Less {
                        return Some(true);
                    }
                    if lo_a.cmp_b(hi_b) != Less {
                        return Some(false);
                    }
                }
                CmpOp::Le => {
                    if hi_a.cmp_b(lo_b) != Greater {
                        return Some(true);
                    }
                    if lo_a.cmp_b(hi_b) == Greater {
                        return Some(false);
                    }
                }
                CmpOp::Gt => {
                    if lo_a.cmp_b(hi_b) == Greater {
                        return Some(true);
                    }
                    if hi_a.cmp_b(lo_b) != Greater {
                        return Some(false);
                    }
                }
                CmpOp::Ge => {
                    if lo_a.cmp_b(hi_b) != Less {
                        return Some(true);
                    }
                    if hi_a.cmp_b(lo_b) == Less {
                        return Some(false);
                    }
                }
                CmpOp::Eq => {
                    if disjoint {
                        return Some(false);
                    }
                    // point == point
                    if let (Bound::Fin(x), Bound::Fin(y)) = (lo_a, hi_a) {
                        if x == y {
                            if let (Bound::Fin(x2), Bound::Fin(y2)) = (lo_b, hi_b) {
                                if x2 == y2 && x == x2 {
                                    return Some(true);
                                }
                            }
                        }
                    }
                }
                CmpOp::Ne => {
                    if disjoint {
                        return Some(true);
                    }
                    if let (Bound::Fin(x), Bound::Fin(y)) = (lo_a, hi_a) {
                        if x == y {
                            if let (Bound::Fin(x2), Bound::Fin(y2)) = (lo_b, hi_b) {
                                if x2 == y2 && x == x2 {
                                    return Some(false);
                                }
                            }
                        }
                    }
                }
            }
            None
        }
        _ => None,
    }
}

pub fn select_elim(p: &Program, domains: &HashMap<String, Iv>) -> Program {
    fn rewrite(n: &Node, domains: &HashMap<String, Iv>) -> Node {
        let n = n.map_kids(&mut |k| rewrite(k, domains));
        if let Node::Sel(c, t, e) = &n {
            match prove_bool(c, domains) {
                Some(true) => return t.as_ref().clone(),
                Some(false) => return e.as_ref().clone(),
                None => {}
            }
        }
        n
    }
    Program {
        lets: p
            .lets
            .iter()
            .map(|l| Let { name: l.name.clone(), expr: rewrite(&l.expr, domains) })
            .collect(),
        ret: rewrite(&p.ret, domains),
    }
}

// ---------------------------------------------------------------------------
// dead code elimination (TIER A: dropping an unused value changes nothing)

pub fn dce(p: &Program) -> Program {
    let mut p = p.clone();
    for _ in 0..20 {
        let mut used: HashSet<String> = HashSet::new();
        fn mark(n: &Node, used: &mut HashSet<String>) {
            if let Node::Var(v) = n {
                used.insert(v.clone());
            }
            for k in n.kids() {
                mark(k, used);
            }
        }
        mark(&p.ret, &mut used);
        let mut keep: Vec<Let> = Vec::new();
        for l in p.lets.iter().rev() {
            if used.contains(&l.name) {
                keep.push(l.clone());
                mark(&l.expr, &mut used);
            }
        }
        keep.reverse();
        if keep.len() == p.lets.len() {
            return p;
        }
        p.lets = keep;
    }
    p
}

// ---------------------------------------------------------------------------
// stage hoisting (TIER A: pure motion — same ops on the same inputs at a
// different time produce the same bits; the consumer sees the same value)

/// a staged program: prep (per frame+prim), pixel (per pixel), kernel
/// (per (pixel, prim) visit)
#[derive(Clone, Debug)]
pub struct Staged {
    pub prep: Vec<Let>,
    pub pixel: Vec<Let>,
    pub kernel: Vec<Let>,
    pub ret: Node,
}

impl Staged {
    pub fn costs(&self) -> (u32, u32, u32) {
        let pc: u32 = self.prep.iter().map(|l| l.expr.cost()).sum();
        let xc: u32 = self.pixel.iter().map(|l| l.expr.cost()).sum();
        let kc: u32 = self.kernel.iter().map(|l| l.expr.cost()).sum::<u32>()
            + self.ret.cost();
        (pc, xc, kc)
    }
}

/// 0 = prim-plane only, 1 = pixel-plane only, 2 = mixed/kernel.
/// Consts are neutral (available in every stage).
pub fn node_stage(
    n: &Node,
    stages: &HashMap<String, u8>,
    let_stage: &HashMap<String, u8>,
) -> u8 {
    match n {
        Node::Const(_) => 0,
        Node::Var(name) => {
            if let Some(s) = let_stage.get(name) {
                return *s;
            }
            *stages.get(name).unwrap_or(&2)
        }
        _ => {
            let kids: Vec<u8> = n
                .kids()
                .iter()
                .map(|k| node_stage(k, stages, let_stage))
                .collect();
            if kids.iter().all(|&s| s == 0) {
                0
            } else if kids.iter().all(|&s| s == 1) {
                1
            } else {
                2
            }
        }
    }
}

pub fn hoist(p: &Program, stages: &HashMap<String, u8>) -> Staged {
    let mut let_stage: HashMap<String, u8> = HashMap::new();
    let (mut prep, mut pixel, mut kernel) = (Vec::new(), Vec::new(), Vec::new());
    for l in &p.lets {
        let st = node_stage(&l.expr, stages, &let_stage);
        let_stage.insert(l.name.clone(), st);
        let bucket = match st {
            0 => &mut prep,
            1 => &mut pixel,
            _ => &mut kernel,
        };
        bucket.push(l.clone());
    }
    Staged { prep, pixel, kernel, ret: p.ret.clone() }
}

pub fn dce_staged(sg: &Staged) -> Staged {
    let mut sg = sg.clone();
    for _ in 0..20 {
        let mut used: HashSet<String> = HashSet::new();
        fn mark(n: &Node, used: &mut HashSet<String>) {
            if let Node::Var(v) = n {
                used.insert(v.clone());
            }
            for k in n.kids() {
                mark(k, used);
            }
        }
        mark(&sg.ret, &mut used);
        fn filt(grp: &[Let], used: &mut HashSet<String>) -> Vec<Let> {
            let mut keep = Vec::new();
            for l in grp.iter().rev() {
                if used.contains(&l.name) {
                    keep.push(l.clone());
                    mark(&l.expr, used);
                }
            }
            keep.reverse();
            keep
        }
        let kernel = filt(&sg.kernel, &mut used);
        let pixel = filt(&sg.pixel, &mut used);
        let prep = filt(&sg.prep, &mut used);
        if (prep.len(), pixel.len(), kernel.len())
            == (sg.prep.len(), sg.pixel.len(), sg.kernel.len())
        {
            return Staged { prep, pixel, kernel, ret: sg.ret.clone() };
        }
        sg = Staged { prep, pixel, kernel, ret: sg.ret.clone() };
    }
    sg
}

// ---------------------------------------------------------------------------
// subexpression stage-splitting (TIER A: pure motion of invariant subtrees)

pub fn extract_invariants(
    p: &Program,
    stages: &HashMap<String, u8>,
) -> Program {
    let mut let_stage: HashMap<String, u8> = HashMap::new();
    for l in &p.lets {
        let st = node_stage(&l.expr, stages, &let_stage);
        let_stage.insert(l.name.clone(), st);
    }

    let mut prep_lets: Vec<Let> = Vec::new();
    let mut pix_lets: Vec<Let> = Vec::new();
    let mut seen: HashMap<Node, String> = HashMap::new();
    let mut taken: HashSet<String> = p.lets.iter().map(|l| l.name.clone()).collect();
    let mut counter = 0usize;

    fn fresh(taken: &mut HashSet<String>, counter: &mut usize) -> String {
        loop {
            *counter += 1;
            let nm = format!("w{}", counter);
            if taken.insert(nm.clone()) {
                return nm;
            }
        }
    }

    fn split(
        n: &Node,
        target: u8,
        bucket: &mut Vec<Let>,
        stages: &HashMap<String, u8>,
        let_stage: &HashMap<String, u8>,
        seen: &mut HashMap<Node, String>,
        taken: &mut HashSet<String>,
        counter: &mut usize,
    ) -> Node {
        // Extract maximal stage-`target` subterms of n into bucket.
        if matches!(n, Node::Const(_) | Node::Var(_)) {
            return n.clone();
        }
        let st = node_stage(n, stages, let_stage);
        if st == target && n.cost() >= 1 {
            if let Some(nm) = seen.get(n) {
                return Node::Var(nm.clone());
            }
            let nm = fresh(taken, counter);
            seen.insert(n.clone(), nm.clone());
            bucket.push(Let { name: nm.clone(), expr: n.clone() });
            return Node::Var(nm);
        }
        n.map_kids(&mut |k| {
            split(k, target, bucket, stages, let_stage, seen, taken, counter)
        })
    }

    let mut new_lets: Vec<Let> = Vec::new();
    for l in &p.lets {
        let st = let_stage.get(&l.name).copied().unwrap_or(2);
        if st == 2 {
            let e = split(
                &l.expr, 0, &mut prep_lets, stages, &let_stage, &mut seen,
                &mut taken, &mut counter,
            );
            let e = split(
                &e, 1, &mut pix_lets, stages, &let_stage, &mut seen,
                &mut taken, &mut counter,
            );
            new_lets.push(Let { name: l.name.clone(), expr: e });
        } else {
            new_lets.push(l.clone());
        }
    }
    let ret = split(
        &p.ret, 0, &mut prep_lets, stages, &let_stage, &mut seen,
        &mut taken, &mut counter,
    );
    let ret = split(
        &ret, 1, &mut pix_lets, stages, &let_stage, &mut seen,
        &mut taken, &mut counter,
    );
    let mut all = prep_lets;
    all.append(&mut pix_lets);
    all.append(&mut new_lets);
    let out = topo_stable(all);
    Program { lets: out, ret }
}

/// Stable topological order: emit ready bindings in list order.
pub fn topo_stable(lets: Vec<Let>) -> Vec<Let> {
    let mut emitted: HashSet<String> = HashSet::new();
    let mut out: Vec<Let> = Vec::new();
    let mut pending: Vec<Let> = lets;

    fn free_of(l: &Let) -> HashSet<String> {
        let mut free = HashSet::new();
        fn walk(n: &Node, free: &mut HashSet<String>) {
            if let Node::Var(v) = n {
                free.insert(v.clone());
            }
            for k in n.kids() {
                walk(k, free);
            }
        }
        walk(&l.expr, &mut free);
        free
    }

    let frees: HashMap<String, HashSet<String>> =
        pending.iter().map(|l| (l.name.clone(), free_of(l))).collect();
    let defs: HashSet<String> = pending.iter().map(|l| l.name.clone()).collect();
    // inputs (names no let defines) are available from the start
    for f in frees.values() {
        emitted.extend(f.iter().cloned());
    }
    for d in &defs {
        emitted.remove(d);
    }
    let mut progress = true;
    while !pending.is_empty() && progress {
        progress = false;
        let mut rest = Vec::new();
        for l in pending {
            if frees.get(&l.name).map(|f| f.difference(&emitted).count() == 0).unwrap_or(false) {
                emitted.insert(l.name.clone());
                out.push(l);
                progress = true;
            } else {
                rest.push(l);
            }
        }
        pending = rest;
    }
    if !pending.is_empty() {
        // cyclic (impossible in SSA) — keep the original tail
        out.extend(pending);
    }
    out
}

// ---------------------------------------------------------------------------
// the default (bit-exact) pipeline

pub fn optimize(
    p: &Program,
    domains: &HashMap<String, Iv>,
    stages: &HashMap<String, u8>,
) -> Staged {
    let mut p = fold(p);
    for _ in 0..6 {
        let before = p.clone();
        p = cse(&p);
        p = identities(&p, domains);
        p = select_elim(&p, domains);
        p = fold(&p);
        p = dce(&p);
        if program_eq(&p, &before) {
            break;
        }
    }
    let mut p = extract_invariants(&p, stages);
    p = dce(&p);
    let staged = hoist(&p, stages);
    dce_staged(&staged)
}

// ---------------------------------------------------------------------------
// TIER B (approximate, opt-in only): rewrites that CHANGE rounding

pub fn approx_passes(p: &Program) -> (Program, Vec<String>) {
    let mut applied: Vec<String> = Vec::new();

    fn rewrite(n: &Node, applied: &mut Vec<String>) -> Node {
        let n = n.map_kids(&mut |k| rewrite(k, applied));
        if let Node::Bin(BinOp::Div, a, b) = &n {
            if let Some(v) = b.const_value() {
                if !v.is_nan() && v != 0.0 && !v.is_infinite() {
                    let rc = F::round_f32(&super::big::Frac::from_int(1).div(
                        &F::frac_of(v),
                    ));
                    applied.push(format!(
                        "recip-mul /{} -> *{}",
                        py_g(v),
                        py_repr(rc)
                    ));
                    return Node::Bin(
                        BinOp::Mul,
                        a.clone(),
                        Box::new(Node::constant(rc)),
                    );
                }
            }
        }
        if let Node::Bin(BinOp::Add, a, b) = &n {
            if let Node::Bin(BinOp::Mul, x, y) = a.as_ref() {
                applied.push("fma".into());
                return Node::Fma(x.clone(), y.clone(), b.clone());
            }
            if let Node::Bin(BinOp::Mul, x, y) = b.as_ref() {
                applied.push("fma".into());
                return Node::Fma(x.clone(), y.clone(), a.clone());
            }
        }
        n
    }

    let lets = p
        .lets
        .iter()
        .map(|l| Let { name: l.name.clone(), expr: rewrite(&l.expr, &mut applied) })
        .collect();
    let ret = rewrite(&p.ret, &mut applied);
    (Program { lets, ret }, applied)
}

/// Python's %g with default precision 6 (for the tier-B report lines)
fn py_g(v: f64) -> String {
    if v == 0.0 {
        return if v.is_sign_negative() { "-0".into() } else { "0".into() };
    }
    let s = py_repr(v);
    s.strip_suffix(".0").map(str::to_string).unwrap_or(s)
}
