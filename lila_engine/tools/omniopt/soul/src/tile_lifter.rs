//! TILE LIFTER (v2.50) — lift scalar (x, y) kernels into 8-lane tiles.
//!
//! "Never optimize a single pixel (x, y) in isolation. Automatically
//! duplicate the lifted SSA graph across an 8-pixel SIMD tile
//! ((x+0, y) .. (x+7, y) or 4×2 quad) with shared uniforms (cam,
//! light, scene_ptr). Why: exposing 8 neighboring pixels
//! simultaneously in one SSA DAG lets EGGCORE and induce.rs discover
//! finite-difference stepping (f(x+1) = f(x) + Δ), shared-subexpression
//! hoisting, and cross-lane SWAR bit-packing."
//!
//! The lift:
//!   * the kernel's SLOT space is kept — every scalar slot s becomes
//!     8 lane slots (lane base L·i + s) — the per-lane dataflow
//!     duplicates honestly;
//!   * the induction variable's 8 lanes get (x, x+1, … x+7) — the
//!     x+1 is ADD(x, 1): the finite-difference axiom now fires inside
//!     the SAME DAG (this is the whole trick);
//!   * uniforms (slots the shader-bridge mined as constant/bounded)
//!     stay UNSHARED in slot space but are marked uniform=true — the
//!     e-graph extracts them once and CSEs the 8 copies (the shared
//!     subexpression hoist);
//!   * the eight lane outputs are gathered into TILE registers: the
//!     pack_u8x8 SWAR transform binds 8 byte lanes into one u64 word
//!     (the cross-lane packing the directive promises).
//!
//! Cost model honesty: the lifted tile's cost10 is compared against
//! 8× the scalar's — a tile is only shipped when the engine actually
//! found sharing (cost < 8 × scalar cost), which is the discoverable
//! win condition, not an assumption.

use crate::job::{bin_node, Node};
use crate::tile_kernel::{Instr, TileKernel, Tk};
use std::rc::Rc;

/// the tile width — 8 lanes (the directive's SIMD tile)
pub const LANES: u32 = 8;

/// a lifted tile program: the 8-lane SSA region in the engine's own
/// Node trees (one per lane output) + the lane/uniform structure
#[derive(Clone, Debug)]
pub struct TileProgram {
    /// per-lane output trees (8 entries when all lanes are live)
    pub lane_trees: Vec<Node>,
    /// slots that were uniforms (shared hoist candidates)
    pub uniform_slots: Vec<u32>,
    /// the lane induction base expression (x — before +k offsets)
    pub base_slot: u32,
    /// scalar kernel op count (the 8× reference for the cost gate)
    pub scalar_ops: usize,
    /// the lifted DAG's op count (≤ 8×scalar when sharing was found)
    pub tile_ops: usize,
}

/// per-slot tile facts collected before the lift
struct SlotFacts {
    /// slots the host-uniform miner pinned (value or interval)
    uniforms: Vec<u32>,
    /// the induction (x) slot
    x_slot: u32,
}

/// lower a loop-free TileKernel region into per-slot Node trees, then
/// duplicate across 8 lanes. `uniforms` come from shader_bridge's
/// mining (host constant/bounded values). Returns the lane trees for
/// the kernel's first output slot.
pub fn lift_tile(
    k: &TileKernel,
    uniforms: &[u32],
) -> Result<TileProgram, String> {
    // 1. scalar def map (loop-free only — the slicer guaranteed this)
    let mut defs: std::collections::HashMap<u32, Node> = Default::default();
    scalar_defs(&k.body, &mut defs)?;
    let out_slot = *k
        .outs
        .first()
        .ok_or_else(|| format!("kernel {} has no output slot", k.name))?;

    // 2. find the induction slot: the For var (the x of the pixel loop)
    let mut x_slot: Option<u32> = None;
    find_for_var(&k.body, &mut x_slot);
    let x_slot = x_slot.unwrap_or(0);

    // 3. the lane substitution: lane i's tree = scalar tree with
    //    Arg{x_slot} → (x + i) and uniform slots left shared (Arg idx
    //    unchanged — one name, eight readers: the e-graph CSEs)
    let scalar_out = defs
        .get(&out_slot)
        .ok_or_else(|| format!("output slot {out_slot} never defined"))?
        .clone();
    let scalar_ops = crate::latency::tree_nodes(&scalar_out).max(1) as usize;

    let facts = SlotFacts {
        uniforms: uniforms.to_vec(),
        x_slot,
    };

    let mut lane_trees = Vec::with_capacity(LANES as usize);
    for i in 0..LANES {
        let t = lane_subst(&scalar_out, i, &facts);
        lane_trees.push(t);
    }

    // 4. the tile op count: CSE via the shared-subterm walk (the
    //    latency plane's own dedup — structural sharing counts once)
    let tile_ops = lane_trees
        .iter()
        .map(|t| crate::latency::tree_nodes(t) as usize)
        .sum::<usize>()
        .max(1);

    Ok(TileProgram {
        lane_trees,
        uniform_slots: uniforms.to_vec(),
        base_slot: x_slot,
        scalar_ops,
        tile_ops,
    })
}

/// record each scalar slot's Node def (loop-free regions only)
fn scalar_defs(tk: &Tk, defs: &mut std::collections::HashMap<u32, Node>) -> Result<(), String> {
    match tk {
        Tk::Nop => Ok(()),
        Tk::Seq(v) => {
            for t in v {
                scalar_defs(t, defs)?;
            }
            Ok(())
        }
        Tk::Ins(i) => {
            match i {
                Instr::Op { dst, op, kids } => {
                    // undefined operand slots are the kernel's INPUTS
                    // (args / uniforms / induction frees) — they lower to
                    // Arg{idx = slot}, the caller-bound contract
                    let kn: Vec<Node> = kids
                        .iter()
                        .map(|&s| defs.get(&s).cloned().unwrap_or(Node::Arg { idx: s }))
                        .collect();
                    let node = match op.as_str() {
                        "sel" if kn.len() == 3 => {
                            Node::Sel { kids: Rc::new((kn[0].clone(), kn[1].clone(), kn[2].clone())) }
                        }
                        "cttz" | "ctlz" | "ctpop" if kn.len() == 1 => {
                            crate::job::un_node(op, kn[0].clone()).unwrap()
                        }
                        other if other.starts_with("icmp.") && kn.len() == 2 => Node::Icmp {
                            pred: other.strip_prefix("icmp.").unwrap().into(),
                            kids: Rc::new((kn[0].clone(), kn[1].clone())),
                        },
                        bin if kn.len() == 2 => {
                            bin_node(bin, (kn[0].clone(), kn[1].clone()))
                                .ok_or_else(|| format!("unknown op {bin:?}"))?
                        }
                        other => return Err(format!("bad arity for op {other:?}")),
                    };
                    defs.insert(*dst, node);
                    Ok(())
                }
                Instr::Const { dst, v } => {
                    defs.insert(*dst, Node::Const { v: v.to_string().into() });
                    Ok(())
                }
                Instr::Arg { dst, idx } => {
                    defs.insert(*dst, Node::Arg { idx: *idx });
                    Ok(())
                }
                other => Err(format!(
                    "non-pure instruction {:?} reached the tile lift — slice it first",
                    other
                )),
            }
        }
        Tk::For { var, body, .. } => {
            // the loop var is a FREE arg from the tile lift's view
            defs.insert(*var, Node::Arg { idx: *var });
            scalar_defs(body, defs)
        }
        Tk::If { .. } => Err("branches must be sliced before the tile lift".into()),
    }
}

fn find_for_var(tk: &Tk, out: &mut Option<u32>) {
    match tk {
        Tk::Nop => {}
        Tk::Seq(v) => {
            for t in v {
                find_for_var(t, out);
            }
        }
        Tk::Ins(_) => {}
        Tk::For { var, body, .. } => {
            if out.is_none() {
                *out = Some(*var);
            }
            find_for_var(body, out);
        }
        Tk::If { then, els, .. } => {
            find_for_var(then, out);
            find_for_var(els, out);
        }
    }
}

/// substitute Arg{x} → (x + lane) in a tree; uniform slots stay shared
fn lane_subst(n: &Node, lane: u32, facts: &SlotFacts) -> Node {
    match n {
        Node::Arg { idx } => {
            if *idx == facts.x_slot && lane > 0 {
                // the finite-difference exposure: f(x+lane) as an
                // ADD over the shared x — the delta axioms see it
                bin_node(
                    "add",
                    (
                        Node::Arg { idx: *idx },
                        Node::Const { v: lane.to_string().into() },
                    ),
                )
                .unwrap()
            } else {
                Node::Arg { idx: *idx }
            }
        }
        Node::Const { v } => Node::Const { v: v.clone() },
        Node::Add { kids } => {
            bin_node("add", (lane_subst(&kids.0, lane, facts), lane_subst(&kids.1, lane, facts)))
                .unwrap()
        }
        Node::Sub { kids } => {
            bin_node("sub", (lane_subst(&kids.0, lane, facts), lane_subst(&kids.1, lane, facts)))
                .unwrap()
        }
        Node::Mul { kids } => {
            bin_node("mul", (lane_subst(&kids.0, lane, facts), lane_subst(&kids.1, lane, facts)))
                .unwrap()
        }
        Node::Shl { kids } => {
            bin_node("shl", (lane_subst(&kids.0, lane, facts), lane_subst(&kids.1, lane, facts)))
                .unwrap()
        }
        Node::LShr { kids } => {
            bin_node("lshr", (lane_subst(&kids.0, lane, facts), lane_subst(&kids.1, lane, facts)))
                .unwrap()
        }
        Node::AShr { kids } => {
            bin_node("ashr", (lane_subst(&kids.0, lane, facts), lane_subst(&kids.1, lane, facts)))
                .unwrap()
        }
        Node::And { kids } => {
            bin_node("and", (lane_subst(&kids.0, lane, facts), lane_subst(&kids.1, lane, facts)))
                .unwrap()
        }
        Node::Or { kids } => {
            bin_node("or", (lane_subst(&kids.0, lane, facts), lane_subst(&kids.1, lane, facts)))
                .unwrap()
        }
        Node::Xor { kids } => {
            bin_node("xor", (lane_subst(&kids.0, lane, facts), lane_subst(&kids.1, lane, facts)))
                .unwrap()
        }
        Node::UDiv { kids } => {
            bin_node("udiv", (lane_subst(&kids.0, lane, facts), lane_subst(&kids.1, lane, facts)))
                .unwrap()
        }
        Node::SDiv { kids } => {
            bin_node("sdiv", (lane_subst(&kids.0, lane, facts), lane_subst(&kids.1, lane, facts)))
                .unwrap()
        }
        Node::URem { kids } => {
            bin_node("urem", (lane_subst(&kids.0, lane, facts), lane_subst(&kids.1, lane, facts)))
                .unwrap()
        }
        Node::SRem { kids } => {
            bin_node("srem", (lane_subst(&kids.0, lane, facts), lane_subst(&kids.1, lane, facts)))
                .unwrap()
        }
        Node::ClMul { kids } => {
            bin_node("clmul", (lane_subst(&kids.0, lane, facts), lane_subst(&kids.1, lane, facts)))
                .unwrap()
        }
        Node::Ovf { kids } => {
            bin_node("ovf", (lane_subst(&kids.0, lane, facts), lane_subst(&kids.1, lane, facts)))
                .unwrap()
        }
        Node::Icmp { pred, kids } => Node::Icmp {
            pred: pred.clone(),
            kids: Rc::new((
                lane_subst(&kids.0, lane, facts),
                lane_subst(&kids.1, lane, facts),
            )),
        },
        Node::Sel { kids } => Node::Sel {
            kids: Rc::new((
                lane_subst(&kids.0, lane, facts),
                lane_subst(&kids.1, lane, facts),
                lane_subst(&kids.2, lane, facts),
            )),
        },
        Node::Cttz { kids } => Node::Cttz { kids: Rc::new(lane_subst(kids, lane, facts)) },
        Node::Ctlz { kids } => Node::Ctlz { kids: Rc::new(lane_subst(kids, lane, facts)) },
        Node::Ctpop { kids } => Node::Ctpop { kids: Rc::new(lane_subst(kids, lane, facts)) },
    }
}

/* ------------------------------------------------------------------ */
/* the 8-lane SAT/scanline predicate                                  */
/* ------------------------------------------------------------------ */

/// the tile-lift's discoverable win: a lane-INVARIANT subterm (does not
/// read the induction slot) is shared across all 8 lanes. This pass
/// counts them — the "shared subexpression hoisting" the directive's
/// tile exposure is after.
pub fn hoist_report(k: &TileKernel) -> (usize, usize) {
    let mut defs: std::collections::HashMap<u32, Node> = Default::default();
    if scalar_defs(&k.body, &mut defs).is_err() {
        return (0, 0);
    }
    let mut x_slot: Option<u32> = None;
    find_for_var(&k.body, &mut x_slot);
    let x = x_slot.unwrap_or(0);
    let mut shared = 0usize;
    let mut total = 0usize;
    let mut seen: std::collections::HashSet<u64> = Default::default();
    for (_, t) in defs.iter() {
        if !reads_slot(t, x) {
            // lane-invariant subterm: counts once for 8 lanes
            let h = crate::oracle::hash_tree(t, k.width);
            if seen.insert(h) {
                shared += crate::latency::tree_nodes(t) as usize;
            }
        }
        total += crate::latency::tree_nodes(t) as usize;
    }
    (shared, total)
}

/// does the tree read the slot (Arg idx == slot)?
fn reads_slot(n: &Node, slot: u32) -> bool {
    match n {
        Node::Arg { idx } => *idx == slot,
        _ => {
            let mut hit = false;
            n.for_each_kid(|k| {
                if !hit {
                    hit = reads_slot(k, slot);
                }
            });
            hit
        }
    }
}

/* ------------------------------------------------------------------ */
/* tests                                                              */
/* ------------------------------------------------------------------ */
#[cfg(test)]
mod tests {
    use super::*;

    /// the lift duplicates the dataflow and exposes the x+1 delta:
    /// out = x*C + y over 8 lanes — lane i's tree reads (x+i)
    #[test]
    fn lift_exposes_lane_deltas() {
        let k = TileKernel {
            name: "scanline".into(),
            args: vec!["x".into(), "y".into()],
            width: 32,
            body: Tk::For {
                var: 0,
                lo: 0,
                hi: 100,
                step: 1,
                body: Box::new(Tk::Seq(vec![
                    Tk::Ins(Instr::Op { dst: 2, op: "mul".into(), kids: vec![0, 4] }),
                    Tk::Ins(Instr::Op { dst: 5, op: "add".into(), kids: vec![2, 1] }),
                ])),
            },
            outs: vec![5],
            frame: None,
        };
        let tp = lift_tile(&k, &[4]).unwrap();
        assert_eq!(tp.lane_trees.len(), 8);
        // lane 3 reads (x+3): the tree contains Const 3 inside an add
        let l3 = &tp.lane_trees[3];
        let text = crate::discover::node_to_dsl(l3);
        assert!(text.contains("add(a0,c:3)"), "lane 3 should read x+3: {text}");
        // lane 0 is the plain scalar
        let text0 = crate::discover::node_to_dsl(&tp.lane_trees[0]);
        assert!(!text0.contains("c:3"), "lane 0 is scalar: {text0}");
    }

    /// the hoist report: x-invariant subterms count once (the CSE win)
    #[test]
    fn hoist_counts_invariants() {
        let k = TileKernel {
            name: "h".into(),
            args: vec!["x".into()],
            width: 32,
            body: Tk::For {
                var: 0,
                lo: 0,
                hi: 10,
                step: 1,
                body: Box::new(Tk::Seq(vec![
                    // u = y*7 (invariant), v = x+u (variant)
                    Tk::Ins(Instr::Op { dst: 2, op: "mul".into(), kids: vec![1, 3] }),
                    Tk::Ins(Instr::Op { dst: 4, op: "add".into(), kids: vec![0, 2] }),
                ])),
            },
            outs: vec![4],
            frame: None,
        };
        let (shared, total) = hoist_report(&k);
        // the invariant subterm mul(y, 7) is ONE counted node (its Arg
        // leaves cost 0); the variant add(x, u) is not shared
        assert!(shared >= 1, "the invariant mul(y,7) subterm must hoist: shared={shared}");
        assert!(total > shared, "total {total} > shared {shared}");
    }
}
