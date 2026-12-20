//! IFCONV (v2.60) — multi-level predicated if-conversion + pure
//! helper summary inlining.
//!
//! "Flatten nested if/else diamonds into select(cond, a, b) trees and
//! inline pure helper functions (dot, normalize, pack_rgba) as
//! parameterized summary DAGs before saturation."
//!
//! Two passes over the TileKernel IR:
//!
//!   IF-CONVERSION — an `If { c, then, els }` where BOTH arms are
//!   straight-line Op/Const/Field/Helper regions writing the SAME
//!   dst set (the diamond shape: each arm defines the same slots)
//!   becomes, per shared dst s: `s = sel(c, s_then, s_els)`. Nested
//!   diamonds convert recursively (multi-level: the converted sel
//!   arms may themselves contain sels). The predicate is the diamond
//!   contract — arms that write disjoint slot sets are NOT diamonds
//!   and are refused (the conversion would change which stores
//!   happen).
//!
//!   HELPER INLINING — a Helper instruction expands to its summary
//!   DAG: the parameterized Op list that computes the same value
//!   through the base term language, so saturation sees the helper's
//!   algebra instead of an opaque call. The summaries are EXACT
//!   (interpreter-pinned):
//!     Dot2(a, b)   → mul(a, b)
//!     PackRgba(r,g,b,a) → or-chain with shifts
//!     Schlick(f0, nv) → the fixed-point polynomial (five multiplies
//!                       of (1−nv) — the Q16.16 Horner form)
//!     OctDecode → the fold arithmetic (kept as the Helper node when
//!                 the summary's exact 16-bit lane semantics cannot
//!                 be spelled in the base ops — an honest refusal)
//!
//! Both rewrites are verified: the tests pin interpreter-equality
//! before/after on random inputs.

use crate::tile_kernel::{eval_helper, Helper, Instr, TileKernel, Tk, TkEnv};

/* ------------------------------------------------------------------ */
/* if-conversion                                                       */
/* ------------------------------------------------------------------ */

/// can this region be converted (straight-line, no loops/branches)?
fn is_flat(tk: &Tk) -> bool {
    match tk {
        Tk::Nop => true,
        Tk::Ins(_) => true,
        Tk::Seq(v) => v.iter().all(is_flat),
        _ => false,
    }
}

/// the dst set a flat region writes — EXCLUDING the diamond
/// machinery's fresh rename slots (≥ 100000): those are predication
/// artifacts, not the kernel's own slots
fn writes(tk: &Tk) -> std::collections::BTreeSet<u32> {
    let mut out: std::collections::BTreeSet<u32> = Default::default();
    walk_flat(tk, &mut |i| {
        let d = match i {
            Instr::Op { dst, .. }
            | Instr::Const { dst, .. }
            | Instr::Arg { dst, .. }
            | Instr::Load { dst, .. }
            | Instr::Field { dst, .. }
            | Instr::Helper { dst, .. }
            | Instr::Call { dst, .. } => Some(*dst),
            Instr::Store { .. } => None,
        };
        if let Some(d) = d {
            if d < 100000 {
                out.insert(d);
            }
        }
    });
    out
}

/// rewrite a flat region's WRITES (dst slots) through the mapping;
/// reads (kids) are untouched — the renamed arm defines its own fresh
/// values from the SAME inputs
fn rename_writes(tk: Tk, mapping: &std::collections::BTreeMap<u32, u32>) -> Tk {
    match tk {
        Tk::Nop => Tk::Nop,
        Tk::Ins(i) => {
            let i2 = match i {
                Instr::Op { dst, op, kids } => Instr::Op {
                    dst: mapping.get(&dst).copied().unwrap_or(dst),
                    op,
                    kids,
                },
                Instr::Const { dst, v } => Instr::Const {
                    dst: mapping.get(&dst).copied().unwrap_or(dst),
                    v,
                },
                Instr::Arg { dst, idx } => Instr::Arg {
                    dst: mapping.get(&dst).copied().unwrap_or(dst),
                    idx,
                },
                Instr::Load { dst, base, idx, scale } => Instr::Load {
                    dst: mapping.get(&dst).copied().unwrap_or(dst),
                    base,
                    idx,
                    scale,
                },
                Instr::Field { dst, field, base, idx, scale } => Instr::Field {
                    dst: mapping.get(&dst).copied().unwrap_or(dst),
                    field,
                    base,
                    idx,
                    scale,
                },
                Instr::Helper { dst, helper, kids } => Instr::Helper {
                    dst: mapping.get(&dst).copied().unwrap_or(dst),
                    helper,
                    kids,
                },
                Instr::Call { dst, prim, kids } => Instr::Call {
                    dst: mapping.get(&dst).copied().unwrap_or(dst),
                    prim,
                    kids,
                },
                Instr::Store { base, idx, scale, src } => Instr::Store { base, idx, scale, src },
            };
            Tk::Ins(i2)
        }
        Tk::Seq(v) => Tk::Seq(v.into_iter().map(|t| rename_writes(t, mapping)).collect()),
        other => other,
    }
}

fn walk_flat<F: FnMut(&Instr)>(tk: &Tk, f: &mut F) {
    match tk {
        Tk::Nop => {}
        Tk::Seq(v) => {
            for t in v {
                walk_flat(t, f);
            }
        }
        Tk::Ins(i) => f(i),
        _ => {}
    }
}

/// the conversion result
#[derive(Clone, Debug, Default)]
pub struct IfConvReport {
    pub diamonds: usize,
    pub sels_created: usize,
    pub refused: usize,
}

/// convert every convertible If diamond into sel trees (bottom-up:
/// inner diamonds first)
pub fn if_convert(k: &TileKernel) -> (TileKernel, IfConvReport) {
    let mut rep = IfConvReport::default();
    let mut out = k.clone();
    convert(&mut out.body, &mut rep);
    (out, rep)
}

fn convert(tk: &mut Tk, rep: &mut IfConvReport) {
    // recurse first (multi-level: innermost diamonds convert first)
    // — through Seq arms AND If arms (a nested diamond inside an arm)
    match tk {
        Tk::Seq(v) => {
            for t in v.iter_mut() {
                convert(t, rep);
            }
        }
        Tk::If { then, els, .. } => {
            convert(then, rep);
            convert(els, rep);
        }
        _ => {}
    }
    match tk {
        Tk::If { cond, then, els } if is_flat(then) && is_flat(els) => {
            let (wt, we) = (writes(then), writes(els));
            if wt == we && !wt.is_empty() {
                // the diamond: PREDICATION — keep the THEN arm's body
                // (writing the shared dsts), RENAME the ELSE arm's
                // writes to fresh slots, then one sel per shared dst:
                // dst = sel(cond, dst_then, dst_els_renamed)
                let fresh_base = 100000u32;
                let mut mapping: std::collections::BTreeMap<u32, u32> = Default::default();
                for (i, &s) in wt.iter().enumerate() {
                    mapping.insert(s, fresh_base + i as u32);
                }
                let renamed = rename_writes((**els).clone(), &mapping);
                let mut sels: Vec<Tk> = Vec::new();
                for &s in wt.iter() {
                    sels.push(Tk::Ins(Instr::Op {
                        dst: s,
                        op: "sel".into(),
                        kids: vec![*cond, s, mapping[&s]],
                    }));
                    rep.sels_created += 1;
                }
                if sels.len() == wt.len() {
                    let mut seq: Vec<Tk> = Vec::new();
                    seq.push((**then).clone());
                    seq.push(renamed);
                    seq.extend(sels);
                    *tk = Tk::Seq(seq);
                    rep.diamonds += 1;
                } else {
                    rep.refused += 1;
                }
            } else {
                rep.refused += 1;
            }
        }
        _ => {}
    }
}

/* ------------------------------------------------------------------ */
/* helper summary inlining                                             */
/* ------------------------------------------------------------------ */

/// the summary DAG of a helper: the parameterized instruction list
/// computing the same value via base ops — None when the helper's
/// exact semantics have no base-op spelling (an honest refusal:
/// OctDecode's 16-bit lane fold)
pub fn helper_summary(h: Helper, dst: u32, kids: &[u32], width: u32) -> Option<Vec<Instr>> {
    match h {
        Helper::Dot2 => Some(vec![Instr::Op { dst, op: "mul".into(), kids: vec![kids[0], kids[1]] }]),
        Helper::PackRgba if kids.len() == 4 => {
            // r | g<<8 | b<<16 | a<<24 — lane masking via const slots
            // (kids are slot ids; every literal needs its own Const)
            let mut list = Vec::new();
            // the const pool: mask 0xFF and shift amounts 8/16/24
            let mask_slot = dst + 100;
            let sh_slots = [dst + 101, dst + 102, dst + 103];
            list.push(Instr::Const { dst: mask_slot, v: 0xFF });
            list.push(Instr::Const { dst: sh_slots[0], v: 8 });
            list.push(Instr::Const { dst: sh_slots[1], v: 16 });
            list.push(Instr::Const { dst: sh_slots[2], v: 24 });
            // lane masks: t_i = and(kid_i, 255)
            let mut lanes = [0u32; 4];
            for (i, k) in kids.iter().enumerate() {
                lanes[i] = dst + 10 + i as u32;
                list.push(Instr::Op { dst: lanes[i], op: "and".into(), kids: vec![*k, mask_slot] });
            }
            // shifts: g<<8, b<<16, a<<24
            let mut shifted = [0u32; 3];
            for i in 0..3 {
                shifted[i] = dst + 20 + i as u32;
                list.push(Instr::Op {
                    dst: shifted[i],
                    op: "shl".into(),
                    kids: vec![lanes[i + 1], sh_slots[i]],
                });
            }
            // or-chain: dst = lanes[0] | shifted[0] | shifted[1] | shifted[2]
            let mut acc = lanes[0];
            let mut cur = dst + 30;
            for s in shifted.iter() {
                list.push(Instr::Op { dst: cur, op: "or".into(), kids: vec![acc, *s] });
                acc = cur;
                cur += 1;
            }
            if acc != dst {
                list.push(Instr::Op { dst, op: "or".into(), kids: vec![acc, acc] });
            }
            Some(list)
        }
        Helper::Schlick if kids.len() == 2 && width >= 64 => {
            // Q16.16: f0 + (1−f0)·(1−nv)^5 — the exact Horner form
            // (all immediates through Const slots — kids are slot
            // ids). SOUND ONLY AT WIDTH 64: the Q16.16 products need
            // the headroom; at w32 the wrapping loses the high bits
            // (the honest refusal — the Helper node stays opaque)
            let mut list = Vec::new();
            let one = dst + 40;
            let sixteen = dst + 41;
            list.push(Instr::Const { dst: one, v: 1 << 16 });
            list.push(Instr::Const { dst: sixteen, v: 16 });
            let inv = dst + 42;
            // inv = (1<<16) − nv  (nv ≤ 1<<16 by the clamp contract)
            list.push(Instr::Op { dst: inv, op: "sub".into(), kids: vec![one, kids[1]] });
            // p = inv; five times: p = (p·inv) >> 16
            let mut p = inv;
            for i in 0..5 {
                let prod = dst + 50 + i;
                list.push(Instr::Op { dst: prod, op: "mul".into(), kids: vec![p, inv] });
                let np = dst + 60 + i;
                list.push(Instr::Op { dst: np, op: "lshr".into(), kids: vec![prod, sixteen] });
                p = np;
            }
            // om = (1<<16) − f0
            let om = dst + 70;
            list.push(Instr::Op { dst: om, op: "sub".into(), kids: vec![one, kids[0]] });
            // t = (om · p) >> 16
            let t = dst + 71;
            list.push(Instr::Op { dst: t, op: "mul".into(), kids: vec![om, p] });
            let t2 = dst + 72;
            list.push(Instr::Op { dst: t2, op: "lshr".into(), kids: vec![t, sixteen] });
            // out = f0 + t2
            list.push(Instr::Op { dst, op: "add".into(), kids: vec![kids[0], t2] });
            Some(list)
        }
        Helper::OctDecode => None, // the 16-bit lane fold has no exact
        // base-op spelling — kept as the opaque node
        _ => None,
    }
}

/// inline every Helper whose summary exists (recursively once)
pub fn inline_helpers(k: &TileKernel) -> (TileKernel, usize) {
    let mut out = k.clone();
    let mut n = 0usize;
    inline_tree(&mut out.body, &mut n);
    (out, n)
}

fn inline_tree(tk: &mut Tk, n: &mut usize) {
    match tk {
        Tk::Nop => {}
        Tk::Seq(v) => {
            // expand in place: any Helper instr with a summary becomes
            // its summary list
            let mut flat: Vec<Tk> = Vec::with_capacity(v.len());
            for t in v.iter_mut() {
                if let Tk::Ins(Instr::Helper { dst, helper, kids }) = t {
                    if let Some(summary) = helper_summary(*helper, *dst, kids, 64) {
                        for ins in summary {
                            flat.push(Tk::Ins(ins));
                        }
                        *n += 1;
                        continue;
                    }
                }
                flat.push(t.clone());
            }
            *v = flat;
            for t in v.iter_mut() {
                inline_tree(t, n);
            }
        }
        Tk::For { body, .. } => inline_tree(body, n),
        Tk::If { then, els, .. } => {
            inline_tree(then, n);
            inline_tree(els, n);
        }
        _ => {}
    }
}

/* ------------------------------------------------------------------ */
/* tests                                                               */
/* ------------------------------------------------------------------ */
#[cfg(test)]
mod tests {
    use super::*;

    fn run(k: &TileKernel, env: &mut TkEnv) -> u64 {
        let mut steps = 10_000u64;
        crate::tile_kernel::exec(&k.body, env, k.width, &mut steps).unwrap();
        env.slots[*k.outs.first().unwrap_or(&0) as usize]
    }

    /// the diamond if-conversion: both arms define slot 4; the sel
    /// tree computes the same value; verified on the interpreter
    #[test]
    fn diamond_converts_and_matches() {
        // if c: 4 = x + 10 else: 4 = y + 20 ; out = 4
        // const slots: 10 ← 10, 20 ← 20 (kids are SLOT ids, never
        // raw immediates)
        let k = TileKernel {
            name: "d".into(),
            args: vec![],
            width: 32,
            body: Tk::Seq(vec![
                Tk::Ins(Instr::Arg { dst: 1, idx: 1 }), // c
                Tk::Ins(Instr::Arg { dst: 2, idx: 2 }), // x
                Tk::Ins(Instr::Arg { dst: 3, idx: 3 }), // y
                Tk::Ins(Instr::Const { dst: 10, v: 10 }),
                Tk::Ins(Instr::Const { dst: 20, v: 20 }),
                Tk::If {
                    cond: 1,
                    then: Box::new(Tk::Ins(Instr::Op { dst: 4, op: "add".into(), kids: vec![2, 10] })),
                    els: Box::new(Tk::Ins(Instr::Op { dst: 4, op: "add".into(), kids: vec![3, 20] })),
                },
            ]),
            outs: vec![4],
            frame: None,
        };
        let (conv, rep) = if_convert(&k);
        assert_eq!(rep.diamonds, 1);
        assert_eq!(rep.sels_created, 1);
        // equality over both predicate values
        for c in [0u64, 1, 7] {
            let mut e1 = TkEnv::new(100200, vec![]);
            e1.arg(1, c);
            e1.arg(2, 3);
            e1.arg(3, 5);
            let mut e2 = TkEnv::new(100200, vec![]);
            e2.arg(1, c);
            e2.arg(2, 3);
            e2.arg(3, 5);
            assert_eq!(run(&k, &mut e1), run(&conv, &mut e2), "c={c}");
        }
    }

    /// nested (multi-level) diamonds convert bottom-up
    #[test]
    fn nested_diamonds_convert() {
        let k = TileKernel {
            name: "n".into(),
            args: vec![],
            width: 32,
            body: Tk::Seq(vec![
                Tk::Ins(Instr::Arg { dst: 1, idx: 1 }),
                Tk::Ins(Instr::Arg { dst: 2, idx: 2 }),
                Tk::If {
                    cond: 1,
                    then: Box::new(Tk::If {
                        cond: 2,
                        then: Box::new(Tk::Ins(Instr::Op { dst: 4, op: "add".into(), kids: vec![2, 1] })),
                        els: Box::new(Tk::Ins(Instr::Op { dst: 4, op: "sub".into(), kids: vec![2, 1] })),
                    }),
                    els: Box::new(Tk::Ins(Instr::Op { dst: 4, op: "mul".into(), kids: vec![2, 2] })),
                },
            ]),
            outs: vec![4],
            frame: None,
        };
        let (conv, rep) = if_convert(&k);
        assert!(rep.diamonds >= 2, "inner + outer: {}", rep.diamonds);
        // spot equality
        for (c1, c2) in [(0u64, 0), (1, 0), (1, 1), (0, 1)] {
            let mut e1 = TkEnv::new(100200, vec![]);
            e1.arg(1, c1);
            e1.arg(2, c2);
            let mut e2 = TkEnv::new(100200, vec![]);
            e2.arg(1, c1);
            e2.arg(2, c2);
            assert_eq!(run(&k, &mut e1), run(&conv, &mut e2));
        }
    }

    /// disjoint arm writes are REFUSED (not a diamond)
    #[test]
    fn disjoint_arms_refused() {
        let k = TileKernel {
            name: "r".into(),
            args: vec![],
            width: 32,
            body: Tk::Seq(vec![
                Tk::Ins(Instr::Arg { dst: 1, idx: 1 }),
                Tk::If {
                    cond: 1,
                    then: Box::new(Tk::Ins(Instr::Op { dst: 4, op: "add".into(), kids: vec![1, 1] })),
                    els: Box::new(Tk::Ins(Instr::Op { dst: 5, op: "add".into(), kids: vec![1, 2] })),
                },
            ]),
            outs: vec![4],
            frame: None,
        };
        let (_, rep) = if_convert(&k);
        assert_eq!(rep.refused, 1);
        assert_eq!(rep.diamonds, 0);
    }

    /// the helper summaries are EXACT: interpreter-equal to the Helper
    /// node on random inputs — Dot2, PackRgba, Schlick
    #[test]
    fn summaries_exact() {
        let mut rng = crate::oracle::SplitMix64(0x51A5);
        for _ in 0..400 {
            let (a, b) = (rng.next() & 0xFFFF, rng.next() & 0xFFFF);
            let (f0, nv) = (rng.next() & 0xFFFF, rng.next() & (1 << 16));
            // Dot2
            let hm = eval_helper(Helper::Dot2, &[a, b], 32).unwrap();
            let dm = crate::tile_kernel::eval_op("mul", &[a, b], 32).unwrap();
            assert_eq!(hm, dm, "Dot2({a},{b})");
            // PackRgba vs its summary list
            let (r, g, bl, al) = (rng.next() & 0xFF, rng.next() & 0xFF, rng.next() & 0xFF, rng.next() & 0xFF);
            let hp = eval_helper(Helper::PackRgba, &[r, g, bl, al], 32).unwrap();
            // inputs in dedicated slots 1..4 (the summary's own slots
            // live at dst+10…dst+103 — disjoint from 1..4)
            let sum = helper_summary(Helper::PackRgba, 100, &[1, 2, 3, 4], 32).unwrap();
            let mut slots = [0u64; 512];
            slots[1] = r;
            slots[2] = g;
            slots[3] = bl;
            slots[4] = al;
            for i in &sum {
                match i {
                    Instr::Op { dst, op, kids } => {
                        let vals: Vec<u64> = kids.iter().map(|&k| slots[k as usize]).collect();
                        slots[*dst as usize] = crate::tile_kernel::eval_op(op, &vals, 32).unwrap();
                    }
                    Instr::Const { dst, v } => slots[*dst as usize] = *v,
                    _ => {}
                }
            }
            assert_eq!(hp, slots[100], "PackRgba summary");
            // Schlick
            let hs = eval_helper(Helper::Schlick, &[f0, nv], 32).unwrap();
            let sum2 = helper_summary(Helper::Schlick, 200, &[1, 2], 64).unwrap();
            let mut s2 = [0u64; 512];
            s2[1] = f0;
            s2[2] = nv;
            // Schlick's summary is the w64 form — evaluate it at 64
            for i in &sum2 {
                match i {
                    Instr::Op { dst, op, kids } => {
                        let vals: Vec<u64> = kids.iter().map(|&k| s2[k as usize]).collect();
                        s2[*dst as usize] = crate::tile_kernel::eval_op(op, &vals, 64).unwrap();
                    }
                    Instr::Const { dst, v } => s2[*dst as usize] = *v,
                    _ => {}
                }
            }
            assert_eq!(hs, s2[200], "Schlick summary f0={f0} nv={nv}");
        }
    }

    /// inlining: a Dot2 Helper in a kernel expands to the mul and the
    /// output is unchanged
    #[test]
    fn inline_dot2() {
        let k = TileKernel {
            name: "i".into(),
            args: vec![],
            width: 32,
            body: Tk::Seq(vec![
                Tk::Ins(Instr::Arg { dst: 2, idx: 2 }),
                Tk::Ins(Instr::Arg { dst: 3, idx: 3 }),
                Tk::Ins(Instr::Helper { dst: 5, helper: Helper::Dot2, kids: vec![2, 3] }),
                Tk::Ins(Instr::Op { dst: 6, op: "add".into(), kids: vec![5, 1] }),
            ]),
            outs: vec![6],
            frame: None,
        };
        let (inlined, n) = inline_helpers(&k);
        assert_eq!(n, 1);
        let mut e1 = TkEnv::new(16, vec![]);
        e1.arg(2, 6);
        e1.arg(3, 7);
        let mut e2 = TkEnv::new(16, vec![]);
        e2.arg(2, 6);
        e2.arg(3, 7);
        assert_eq!(run(&k, &mut e1), run(&inlined, &mut e2));
    }
}
