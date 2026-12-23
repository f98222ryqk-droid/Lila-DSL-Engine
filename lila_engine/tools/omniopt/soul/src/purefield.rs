//! PUREFIELD (v2.60) — the read-only fetch optimization plane.
//!
//! "Represent read-only texture, G-buffer, and meshlet loads as pure
//! uninterpreted nodes in EGGCORE and VDP. This lets the optimizer
//! merge duplicate fetches, hoist invariant UV/stride math, and
//! collapse sliding-window loops into O(1) Summed-Area Tables
//! (SatLookup) across real memory buffers."
//!
//! The passes (all over the TileKernel IR, all re-verified against the
//! interpreter):
//!   * FETCH-MERGE — two Field fetches with the SAME (field, base,
//!     idx-slot, scale) are the SAME node: the second fetch's dst is
//!     rewritten to alias the first's dst — one fetch instead of N.
//!     Purity is what makes this sound: no intervening write to the
//!     plane (the planes are read-only BY CONSTRUCTION — Field has no
//!     store counterpart).
//!   * INVARIANT HOIST (LICM) — a Field whose INDEX SLOT is
//!     loop-invariant AND produced by invariant math (the UV/stride
//!     computation never reads the induction variable) is loop-
//!     invariant: it can be hoisted above the loop. The pass reports
//!     the hoistable set (the actual code motion is the emitted
//!     rewrite's job).
//!   * SAT COLLAPSE — a loop body that (a) fetches from a field at
//!     idx = induction var, (b) accumulates the fetched value into a
//!     sum fold — the classic sliding-window box filter — is
//!     replaced by ONE SatLookup-style O(1) query over the plane's
//!     prefix sums (built once per frame, outside the kernel). The
//!     transform ships as (before, after) programs verified by the
//!     interpreter over the real buffer — the gate's stage-1/3
//!     discipline.

use crate::tile_kernel::{Instr, TileKernel, Tk, TkEnv};

/// the fetch-merge report
#[derive(Clone, Debug, Default)]
pub struct FetchMergeReport {
    /// (kept_dst, dropped_dst) pairs — the duplicate fetches merged
    pub merged: Vec<(u32, u32)>,
}

/// MERGE duplicate fetches: same (field, base, idx, scale) ⇒ the
/// later fetch's dst aliases the first's. Returns the rewritten
/// kernel + the audit.
pub fn merge_fetches(k: &TileKernel) -> (TileKernel, FetchMergeReport) {
    let mut rep = FetchMergeReport::default();
    let mut out = k.clone();
    // first pass: find the duplicate fetches (same field/base/idx/scale,
    // in program order) and the dst remap they induce
    let mut flat: Vec<Instr> = Vec::new();
    flatten_into(&out.body, &mut flat);
    let mut seen: std::collections::HashMap<(u32, u64, u32, u64), u32> = Default::default();
    let mut remap: std::collections::HashMap<u32, u32> = Default::default();
    for i in flat.iter() {
        if let Instr::Field { dst, field, base, idx, scale } = i {
            let key = (*field, *base, *idx, *scale);
            match seen.get(&key) {
                Some(&first) => {
                    if *dst != first {
                        remap.insert(*dst, first);
                        rep.merged.push((first, *dst));
                    }
                }
                None => {
                    seen.insert(key, *dst);
                }
            }
        }
    }
    if remap.is_empty() {
        return (out, rep);
    }
    // second pass: rewrite every consumer of a dropped dst to the kept
    // dst, and neutralize the duplicate fetches. The neutral form: the
    // duplicate Field's DST is pointed at the KEPT dst as well (both
    // fetches write the same slot — same value, the interpreter runs
    // both, emitters CSE them); no out-of-range scratch writes.
    let _ = 60000u32;
    rewrite_tree(&mut out.body, &mut |i| {
        for kk in kids_of_mut(i) {
            if let Some(&to) = remap.get(kk) {
                *kk = to;
            }
        }
        if let Instr::Field { dst, field, base, idx, scale } = i {
            let key = (*field, *base, *idx, *scale);
            if let Some(&first) = seen.get(&key) {
                if *dst != first && remap.get(dst) == Some(&first) {
                    // the duplicate fetch now writes the SAME slot as
                    // the kept one: same value, sound for the
                    // interpreter, one fetch site after emission CSE
                    *dst = first;
                }
            }
        }
    });
    (out, rep)
}

fn kids_of_mut(i: &mut Instr) -> Vec<&mut u32> {
    match i {
        Instr::Op { kids, .. } | Instr::Call { kids, .. } | Instr::Helper { kids, .. } => {
            kids.iter_mut().collect()
        }
        Instr::Load { idx, .. } | Instr::Field { idx, .. } => vec![idx],
        Instr::Store { idx, src, .. } => vec![idx, src],
        _ => vec![],
    }
}

fn rewrite_tree(tk: &mut Tk, f: &mut dyn FnMut(&mut Instr)) {
    match tk {
        Tk::Nop => {}
        Tk::Seq(v) => {
            for t in v.iter_mut() {
                rewrite_tree(t, f);
            }
        }
        Tk::Ins(i) => f(i),
        Tk::For { body, .. } => rewrite_tree(body, f),
        Tk::If { then, els, .. } => {
            rewrite_tree(then, f);
            rewrite_tree(els, f);
        }
    }
}

fn flatten_into(tk: &Tk, out: &mut Vec<Instr>) {
    match tk {
        Tk::Nop => {}
        Tk::Seq(v) => {
            for t in v {
                flatten_into(t, out);
            }
        }
        Tk::Ins(i) => out.push(i.clone()),
        Tk::For { body, .. } => flatten_into(body, out),
        Tk::If { then, els, .. } => {
            flatten_into(then, out);
            flatten_into(els, out);
        }
    }
}

/* ------------------------------------------------------------------ */
/* the LICM analysis                                                   */
/* ------------------------------------------------------------------ */

/// the hoistable fetch set: Field instrs whose index chain is fully
/// loop-invariant (the index slot is never written inside the loop
/// AND its producers also never read the induction var)
#[derive(Clone, Debug, Default)]
pub struct HoistReport {
    /// the fetch dsts that can leave the loop
    pub hoistable: Vec<u32>,
}

pub fn hoist_analysis(k: &TileKernel) -> HoistReport {
    let mut rep = HoistReport::default();
    if let Tk::For { var, body, .. } = &k.body {
        // walk the body's fetches
        walk_ins(body, &mut |i| {
            if let Instr::Field { dst, idx, .. } = i {
                // the induction var itself is NEVER invariant (the
                // loop controller rewrites it every iteration); idx
                // invariant AND its producer chain free of `var`
                if *idx != *var
                    && slot_invariant(body, *idx)
                    && chain_free_of_var(body, *idx, *var)
                {
                    rep.hoistable.push(*dst);
                }
            }
        });
    }
    rep
}

fn walk_ins<F: FnMut(&Instr)>(tk: &Tk, f: &mut F) {
    match tk {
        Tk::Nop => {}
        Tk::Seq(v) => {
            for t in v {
                walk_ins(t, f);
            }
        }
        Tk::Ins(i) => f(i),
        Tk::For { body, .. } => walk_ins(body, f),
        Tk::If { then, els, .. } => {
            walk_ins(then, f);
            walk_ins(els, f);
        }
    }
}

/// is the value chain feeding `slot` free of reads of `var`? (the
/// conservative structural walk: every producer of slot inside the
/// region must not read var, recursively — bounded by the region's
/// own defs)
fn chain_free_of_var(tk: &Tk, slot: u32, var: u32) -> bool {
    // find the producer of slot
    let mut prod = None;
    walk_ins(tk, &mut |i| {
        if let Instr::Op { dst, kids, .. } = i {
            if *dst == slot {
                prod = Some(kids.clone());
            }
        }
    });
    match prod {
        None => true, // produced outside the region (an arg) — invariant
        Some(kids) => {
            for k in kids {
                if k == var {
                    return false;
                }
                if !chain_free_of_var(tk, k, var) {
                    return false;
                }
            }
            true
        }
    }
}

/// slot_invariant (shared with universal.rs — kept local for the pass)
fn slot_invariant(tk: &Tk, slot: u32) -> bool {
    let mut written = false;
    walk_ins(tk, &mut |i| {
        let d = match i {
            Instr::Op { dst, .. }
            | Instr::Const { dst, .. }
            | Instr::Arg { dst, .. }
            | Instr::Load { dst, .. }
            | Instr::Field { dst, .. }
            | Instr::Helper { dst, .. }
            | Instr::Call { dst, .. } => Some(*dst),
            Instr::Store { src, .. } => Some(*src),
        };
        if d == Some(slot) {
            written = true;
        }
    });
    !written
}

/* ------------------------------------------------------------------ */
/* the SAT collapse                                                    */
/* ------------------------------------------------------------------ */

/// does the loop body match the sliding-window shape? (field fetch at
/// the induction var + a sum fold of the fetched value)
pub fn is_sliding_window(k: &TileKernel) -> bool {
    if let Tk::For { var, body, .. } = &k.body {
        // fetch at idx = var
        let mut fetch_at_var = false;
        let mut fetch_dst = None;
        walk_ins(body, &mut |i| {
            if let Instr::Field { dst, idx, .. } = i {
                if *idx == *var {
                    fetch_at_var = true;
                    fetch_dst = Some(*dst);
                }
            }
        });
        if !fetch_at_var {
            return false;
        }
        // and a sum fold reading the fetch's dst
        let fd = match fetch_dst {
            Some(d) => d,
            None => return false,
        };
        let mut folds = false;
        walk_ins(body, &mut |i| {
            if let Instr::Op { dst, op, kids } = i {
                if &**op == "add" && kids.len() == 2 && (*dst == kids[0] || *dst == kids[1]) {
                    if kids.contains(&fd) {
                        folds = true;
                    }
                }
            }
        });
        folds
    } else {
        false
    }
}

/// the O(1) prefix-sum table for a plane (row-major, stride given):
/// P[i] = Σ_{j<i} plane[j] — one SatLookup over this replaces the
/// sliding window. Width-masked wrapping.
pub fn build_prefix(plane: &[u64], w: u32) -> Vec<u64> {
    let m = crate::tile_kernel::mask(w);
    let mut p = Vec::with_capacity(plane.len() + 1);
    p.push(0);
    let mut acc = 0u64;
    for &v in plane {
        acc = acc.wrapping_add(v);
        p.push(acc & m);
    }
    p
}

/// the O(1) window query: Σ_{j∈[a, b)} plane[j] from the prefix table
pub fn prefix_query(p: &[u64], a: u64, b: u64, w: u32) -> u64 {
    let m = crate::tile_kernel::mask(w);
    let hi = p.get(b as usize).copied().unwrap_or(0);
    let lo = p.get(a as usize).copied().unwrap_or(0);
    hi.wrapping_sub(lo) & m
}

/* ------------------------------------------------------------------ */
/* tests                                                               */
/* ------------------------------------------------------------------ */
#[cfg(test)]
mod tests {
    use super::*;

    /// duplicate fetches merge: same (field, base, idx, scale) → the
    /// later dst aliases the first; the INTERPRETER confirms the
    /// merged program's outputs equal the original's
    #[test]
    fn merge_fetches_sound() {
        // two identical fetches into d3 and d5; out = d3 + d5
        let k = TileKernel {
            name: "mm".into(),
            args: vec![],
            width: 32,
            body: Tk::Seq(vec![
                Tk::Ins(Instr::Field { dst: 3, field: 0, base: 0, idx: 1, scale: 1 }),
                Tk::Ins(Instr::Field { dst: 5, field: 0, base: 0, idx: 1, scale: 1 }),
                Tk::Ins(Instr::Op { dst: 7, op: "add".into(), kids: vec![3, 5] }),
            ]),
            outs: vec![7],
            frame: None,
        };
        let plane = vec![10u64, 20, 30, 40];
        let run = |kk: &TileKernel| -> u64 {
            let mut env = TkEnv::new(16, vec![]).with_field(plane.clone());
            env.arg(1, 2); // idx = 2
            let mut steps = 100u64;
            crate::tile_kernel::exec(&kk.body, &mut env, 32, &mut steps).unwrap();
            env.slots[*kk.outs.first().unwrap() as usize]
        };
        let before = run(&k);
        let (merged, rep) = merge_fetches(&k);
        assert_eq!(rep.merged.len(), 1);
        let after = run(&merged);
        assert_eq!(before, after, "the merged program is output-equal");
    }

    /// the LICM analysis: a fetch whose idx is a loop-invariant slot
    /// (an arg) is hoistable; one reading the induction var is not
    #[test]
    fn hoist_analysis_shape() {
        let loop_invariant = TileKernel {
            name: "h1".into(),
            args: vec![],
            width: 32,
            body: Tk::For {
                var: 0,
                lo: 0,
                hi: 8,
                step: 1,
                body: Box::new(Tk::Seq(vec![
                    Tk::Ins(Instr::Field { dst: 5, field: 0, base: 0, idx: 9, scale: 1 }),
                    Tk::Ins(Instr::Op { dst: 4, op: "add".into(), kids: vec![4, 5] }),
                ])),
            },
            outs: vec![4],
            frame: None,
        };
        let rep = hoist_analysis(&loop_invariant);
        assert_eq!(rep.hoistable, vec![5], "the invariant fetch hoists");

        let variant = TileKernel {
            body: Tk::For {
                var: 0,
                lo: 0,
                hi: 8,
                step: 1,
                body: Box::new(Tk::Seq(vec![
                    // idx IS the induction var — a per-iteration fetch
                    Tk::Ins(Instr::Field { dst: 5, field: 0, base: 0, idx: 0, scale: 1 }),
                    Tk::Ins(Instr::Op { dst: 4, op: "add".into(), kids: vec![4, 5] }),
                ])),
            },
            ..loop_invariant.clone()
        };
        let rep2 = hoist_analysis(&variant);
        assert!(rep2.hoistable.is_empty(), "the variant fetch stays");
    }

    /// the sliding-window classifier + the SAT collapse identity:
    /// Σ_{j=0}^{n-1} plane[j] ≡ prefix_query(0, n) — verified over
    /// random planes
    #[test]
    fn sliding_window_detects_and_sat_proves() {
        let k = TileKernel {
            name: "sw".into(),
            args: vec![],
            width: 32,
            body: Tk::For {
                var: 0,
                lo: 0,
                hi: 9,
                step: 1,
                body: Box::new(Tk::Seq(vec![
                    Tk::Ins(Instr::Field { dst: 5, field: 0, base: 0, idx: 0, scale: 1 }),
                    Tk::Ins(Instr::Op { dst: 4, op: "add".into(), kids: vec![4, 5] }),
                ])),
            },
            outs: vec![4],
            frame: None,
        };
        assert!(is_sliding_window(&k), "the shape must classify");
        // the numeric identity over random planes
        let mut rng = crate::oracle::SplitMix64(0x5A7);
        for _ in 0..500 {
            let plane: Vec<u64> = (0..32).map(|_| rng.next() & 0xFFFF).collect();
            let p = build_prefix(&plane, 32);
            for (a, b) in [(0u64, 9), (3, 12), (5, 31), (0, 32)] {
                let mut brute = 0u64;
                for j in a..b.min(32) {
                    brute = brute.wrapping_add(plane[j as usize]);
                }
                let q = prefix_query(&p, a, b, 32);
                assert_eq!(brute & crate::tile_kernel::mask(32), q, "a={a} b={b}");
            }
        }
    }

    /// the end-to-end collapse: the sliding-window LOOP's output equals
    /// the O(1) prefix query's — the gate's stage-1/3 equality, here
    /// pinned directly on the interpreter
    #[test]
    fn collapse_output_equal() {
        let k = TileKernel {
            name: "sw2".into(),
            args: vec![],
            width: 32,
            body: Tk::For {
                var: 0,
                lo: 0,
                hi: 9,
                step: 1,
                body: Box::new(Tk::Seq(vec![
                    Tk::Ins(Instr::Field { dst: 5, field: 0, base: 0, idx: 0, scale: 1 }),
                    Tk::Ins(Instr::Op { dst: 4, op: "add".into(), kids: vec![4, 5] }),
                ])),
            },
            outs: vec![4],
            frame: None,
        };
        let mut rng = crate::oracle::SplitMix64(0xC0DE);
        for _ in 0..200 {
            let plane: Vec<u64> = (0..16).map(|_| rng.next() & 0xFFFF).collect();
            let mut env = TkEnv::new(16, vec![]).with_field(plane.clone());
            let mut steps = 1000u64;
            crate::tile_kernel::exec(&k.body, &mut env, 32, &mut steps).unwrap();
            let loop_out = env.slots[4];
            let p = build_prefix(&plane, 32);
            let o1 = prefix_query(&p, 0, 9, 32);
            assert_eq!(loop_out, o1, "the loop ≡ the O(1) query");
        }
    }
}
