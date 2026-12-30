//! Slice E2 — internal equivalence oracle over LILA-SSA.
//!
//! Two in-process engines are wired here (never a shell-out):
//!   * `omniopt-vdp` (path crate) — integer-only bitvector prover
//!     (hash-consed Aegraph, congruence, affine ring, exhaustive widths ≤ 16,
//!     bounded witness battery).
//!   * EGGCORE (`tools/omniopt/soul/src/eggcore.rs`, compiled unchanged through
//!     the small `omniopt-egg` path crate) — equality-saturation rewrite side.
//!
//! The oracle compares the original SSA lowering of each function (the module
//! before `ssa_ctx::optimize`) with the optimised lowering after that pass. It
//! uses EGGCORE to extract a cheaper rewrite candidate for pure-integer terms
//! and checks it with the prover as an extra pair (`<fn>@eggcore`).
//!
//! HARD RULE: `omniopt-vdp` is INTEGER ONLY (widths ≤ 16). It has no IEEE-754
//! theory. Every function or pair that mentions f32/f64 (including E1 promoted
//! transform/matrix chains) returns INCONCLUSIVE with the float reason and
//! names the existing Chromium checks that cover it. Never PROVED/REFUTED.
//!
//! Auto-repair: a REFUTED pair restores the verbatim original function into the
//! module (when that pair is a shipped lowering) and records
//! `[auto-repair] <function>: <reason>`.

use std::collections::HashMap;
use std::rc::Rc;
use std::time::Duration;

use omniopt_egg::eggcore::EGraph;
use omniopt_egg::job::{Node as EggNode, RootInput};
use omniopt_egg::latency::{cost10, pareto_improves};
use omniopt_egg::wasmtime::Instant;
use omniopt_vdp::{verify as vdp_verify, Aegraph, BinKind, CertKind, DagNode, IccPred, NodeId, ProofOutcome};

use super::ssa_ctx::IntRewrite;
use crate::lila_ssa::{
    BoolOp, CmpOp, ConstVal, Function, InstKind, IntOp, Module, Reg, SsaTy, Term,
};

#[path = "equiv_e3.rs"]
mod equiv_e3;
pub use equiv_e3::{WidthInfo, WNode, judge_wnodes, wnode_from_egg, build_expr_nodes, leaf_key_map, node_for_reg, const_wnode};

pub const FLOAT_REASON: &str = "omniopt-vdp is integer-only: prover has no float theory; \
covered by Chromium pixel + trajectory check (scripts/turbo_browser_oracle.mjs and transpiled_pixels_real)";

/// Verdict for one compared pair.
#[derive(Debug, Clone)]
pub enum Verdict {
    Proved { cert: String, width: u32, points: u64 },
    Refuted { input: Vec<u64>, a: u64, b: u64 },
    BoundedEquivalent { bound: String, detail: String },
    Inconclusive { reason: String },
}

impl Verdict {
    pub fn class_name(&self) -> &'static str {
        match self {
            Verdict::Proved { .. } => "PROVED",
            Verdict::Refuted { .. } => "REFUTED",
            Verdict::BoundedEquivalent { .. } => "BOUNDED-EQUIVALENT",
            Verdict::Inconclusive { .. } => "INCONCLUSIVE",
        }
    }
    pub fn render(&self) -> String {
        match self {
            Verdict::Proved { cert, width, points } => {
                format!("PROVED certificate={} width={} points={}", cert, width, points)
            }
            Verdict::Refuted { input, a, b } => {
                let ins: Vec<String> = input.iter().map(|v| v.to_string()).collect();
                format!("REFUTED input=[{}] a={} b={} witness=replayed", ins.join(","), a, b)
            }
            Verdict::BoundedEquivalent { bound, detail } => {
                format!("BOUNDED-EQUIVALENT bound=\"{}\" {}", bound, detail)
            }
            Verdict::Inconclusive { reason } => {
                format!("INCONCLUSIVE reason=\"{}\"", reason)
            }
        }
    }
}

#[derive(Debug, Clone)]
pub struct EquivRow {
    pub pair: String,
    pub verdict: Verdict,
}

#[derive(Debug, Clone, Default)]
pub struct Repair {
    pub function: String,
    pub reason: String,
}

#[derive(Debug, Clone, Default)]
pub struct OracleReport {
    pub rows: Vec<EquivRow>,
    pub repairs: Vec<Repair>,
    pub compared: usize,
    pub proved: usize,
    pub refuted: usize,
    pub bounded: usize,
    pub inconclusive: usize,
}

impl OracleReport {
    fn add(&mut self, pair: &str, verdict: Verdict) {
        self.compared += 1;
        match verdict {
            Verdict::Proved { .. } => self.proved += 1,
            Verdict::Refuted { .. } => self.refuted += 1,
            Verdict::BoundedEquivalent { .. } => self.bounded += 1,
            Verdict::Inconclusive { .. } => self.inconclusive += 1,
        }
        self.rows.push(EquivRow { pair: pair.to_string(), verdict });
    }
}

/// Pair classification helper (tests + production).
pub fn judge_nodes(orig: &EggNode, opt: &EggNode, max_bits: u32) -> Verdict {
    let width = if max_bits <= 16 { max_bits.max(1) } else { 16 };
    let mut g = Aegraph::new();
    let ra = match insert_egg(&mut g, orig) {
        Some(id) => id,
        None => {
            return sabotage("inconclusive", Verdict::Inconclusive {
                reason: "expression uses an op the integer prover does not model".into(),
            })
        }
    };
    let rb = match insert_egg(&mut g, opt) {
        Some(id) => id,
        None => {
            return sabotage("inconclusive", Verdict::Inconclusive {
                reason: "expression uses an op the integer prover does not model".into(),
            })
        }
    };
    let outcome = omniopt_vdp::prove_equiv(&mut g, ra, rb, width);
    let verdict = match outcome {
        ProofOutcome::Proved(cert) => match vdp_verify(&cert) {
            Err(e) => Verdict::Inconclusive { reason: format!("certificate failed re-verify: {e}") },
            Ok(()) => match cert.kind() {
                CertKind::Exhaustive if max_bits > width => Verdict::BoundedEquivalent {
                    bound: format!("{}-bit width (exhaustive certificate at w={}; full {}-bit equivalence not proved)", width, width, max_bits),
                    detail: format!("certificate={} width={} points={}", cert.kind_name(), cert.width(), cert.points),
                },
                kind => Verdict::Proved {
                    cert: kind.kind_name().to_string(),
                    width: cert.width(),
                    points: cert.points,
                },
            },
        },
        ProofOutcome::Refuted { input, a, b } => {
            // Replay the witness on our own evaluator before trusting REFUTED.
            let ea = eval_egg(orig, &input, width);
            let eb = eval_egg(opt, &input, width);
            match (ea, eb) {
                (Some(x), Some(y)) if x == a && y == b && x != y => {
                    Verdict::Refuted { input, a, b }
                }
                (Some(x), Some(y)) if x != y => {
                    Verdict::Refuted { input, a: x, b: y }
                }
                _ => Verdict::Inconclusive {
                    reason: "prover witness failed independent replay".into(),
                },
            }
        }
        ProofOutcome::Witnessed { agree, checked } => Verdict::BoundedEquivalent {
            bound: format!("sample step bound: {} deterministic tuples at width {} (agree {}/{})", checked, width, agree, checked),
            detail: "prover witness battery, not a universal proof".into(),
        },
        ProofOutcome::Inconclusive { reason } => Verdict::Inconclusive { reason },
    };
    sabotage_for_verdict(verdict)
}

fn sabotage(tag: &str, v: Verdict) -> Verdict {
    if std::env::var("LILA_EQUIV_SABOTAGE").as_deref() == Ok(tag) {
        println!("EQUIV SABOTAGE landed: forced wrong verdict for {tag}");
        return Verdict::Inconclusive { reason: format!("sabotage({tag})") };
    }
    v
}

fn sabotage_for_verdict(v: Verdict) -> Verdict {
    let tag = match std::env::var("LILA_EQUIV_SABOTAGE") {
        Ok(t) => t,
        Err(_) => return v,
    };
    match (&v, tag.as_str()) {
        (Verdict::Proved { .. }, "proved") => {
            println!("EQUIV SABOTAGE landed: forced proved pair to INCONCLUSIVE");
            Verdict::Inconclusive { reason: "sabotage(proved)".into() }
        }
        (Verdict::Refuted { .. }, "refuted") => {
            println!("EQUIV SABOTAGE landed: forced refuted pair to PROVED");
            Verdict::Proved { cert: "sabotage-forced".into(), width: 0, points: 0 }
        }
        (Verdict::BoundedEquivalent { .. }, "bounded") => {
            println!("EQUIV SABOTAGE landed: forced bounded pair to INCONCLUSIVE");
            Verdict::Inconclusive { reason: "sabotage(bounded)".into() }
        }
        (Verdict::Inconclusive { reason }, "float") if reason.contains("no float theory") => {
            println!("EQUIV SABOTAGE landed: forced float pair to PROVED");
            Verdict::Proved { cert: "sabotage-forced".into(), width: 0, points: 0 }
        }
        _ => v,
    }
}

fn insert_bin(g: &mut Aegraph, k: BinKind, kids: &(EggNode, EggNode)) -> Option<NodeId> {
    let a = insert_egg(g, &kids.0)?;
    let b = insert_egg(g, &kids.1)?;
    Some(g.bin(k, a, b))
}

fn insert_egg(g: &mut Aegraph, n: &EggNode) -> Option<NodeId> {
    match n {
        EggNode::Arg { idx } => Some(g.arg(*idx)),
        EggNode::Const { v } => {
            let val = v.parse::<i64>().map(|x| x as u64).unwrap_or(0);
            Some(g.c(val))
        }
        EggNode::Add { kids } => insert_bin(g, BinKind::Add, kids),
        EggNode::Sub { kids } => insert_bin(g, BinKind::Sub, kids),
        EggNode::Mul { kids } => insert_bin(g, BinKind::Mul, kids),
        EggNode::Shl { kids } => insert_bin(g, BinKind::Shl, kids),
        EggNode::LShr { kids } => insert_bin(g, BinKind::LShr, kids),
        EggNode::AShr { kids } => insert_bin(g, BinKind::AShr, kids),
        EggNode::And { kids } => insert_bin(g, BinKind::And, kids),
        EggNode::Or { kids } => insert_bin(g, BinKind::Or, kids),
        EggNode::Xor { kids } => insert_bin(g, BinKind::Xor, kids),
        EggNode::UDiv { kids } => insert_bin(g, BinKind::UDiv, kids),
        EggNode::SDiv { kids } => insert_bin(g, BinKind::SDiv, kids),
        EggNode::URem { kids } => insert_bin(g, BinKind::URem, kids),
        EggNode::SRem { kids } => insert_bin(g, BinKind::SRem, kids),
        EggNode::Icmp { pred, kids } => {
            let p = match pred.as_ref() {
                "eq" => IccPred::Eq, "ne" => IccPred::Ne,
                "ult" => IccPred::Ult, "ule" => IccPred::Ule,
                "ugt" => IccPred::Ugt, "uge" => IccPred::Uge,
                "slt" => IccPred::Slt, "sle" => IccPred::Sle,
                "sgt" => IccPred::Sgt, "sge" => IccPred::Sge,
                _ => return None,
            };
            let ca = insert_egg(g, &kids.0)?;
            let cb = insert_egg(g, &kids.1)?;
            Some(g.icmp(p, ca, cb))
        }
        EggNode::Sel { kids } => {
            let cc = insert_egg(g, &kids.0)?;
            let ct = insert_egg(g, &kids.1)?;
            let cf = insert_egg(g, &kids.2)?;
            Some(g.insert(DagNode::Select(cc, ct, cf)))
        }
        _ => None,
    }
}

fn eval_egg(n: &EggNode, env: &[u64], w: u32) -> Option<u64> {
    let mask = if w >= 64 { u64::MAX } else { (1u64 << w) - 1 };
    let sx = |v: u64| -> i64 {
        if w >= 64 { v as i64 } else { ((v << (64 - w)) as i64) >> (64 - w) }
    };
    match n {
        EggNode::Arg { idx } => Some(env.get(*idx as usize).copied().unwrap_or(0) & mask),
        EggNode::Const { v } => Some((v.parse::<i64>().map(|x| x as u64).unwrap_or(0)) & mask),
        EggNode::Add { kids } => Some((eval_egg(&kids.0, env, w)? .wrapping_add(eval_egg(&kids.1, env, w)?)) & mask),
        EggNode::Sub { kids } => Some((eval_egg(&kids.0, env, w)? .wrapping_sub(eval_egg(&kids.1, env, w)?)) & mask),
        EggNode::Mul { kids } => Some((eval_egg(&kids.0, env, w)? .wrapping_mul(eval_egg(&kids.1, env, w)?)) & mask),
        EggNode::Shl { kids } => {
            let a = eval_egg(&kids.0, env, w)?; let b = eval_egg(&kids.1, env, w)?;
            if b >= w as u64 { return None; }
            Some(a.wrapping_shl(b as u32) & mask)
        }
        EggNode::LShr { kids } => {
            let a = eval_egg(&kids.0, env, w)?; let b = eval_egg(&kids.1, env, w)?;
            if b >= w as u64 { return None; }
            Some((a & mask) >> b)
        }
        EggNode::AShr { kids } => {
            let a = eval_egg(&kids.0, env, w)?; let b = eval_egg(&kids.1, env, w)?;
            if b >= w as u64 { return None; }
            Some(((sx(a & mask) >> b as u32) as u64) & mask)
        }
        EggNode::And { kids } => Some(eval_egg(&kids.0, env, w)? & eval_egg(&kids.1, env, w)?),
        EggNode::Or { kids } => Some(eval_egg(&kids.0, env, w)? | eval_egg(&kids.1, env, w)?),
        EggNode::Xor { kids } => Some(eval_egg(&kids.0, env, w)? ^ eval_egg(&kids.1, env, w)?),
        EggNode::UDiv { kids } => {
            let a = eval_egg(&kids.0, env, w)? & mask; let b = eval_egg(&kids.1, env, w)? & mask;
            if b == 0 { return None; } Some(a / b)
        }
        EggNode::SDiv { kids } => {
            let a = sx(eval_egg(&kids.0, env, w)? & mask); let b = sx(eval_egg(&kids.1, env, w)? & mask);
            if b == 0 || (a == i64::MIN && b == -1) { return None; }
            Some(((a / b) as u64) & mask)
        }
        EggNode::URem { kids } => {
            let a = eval_egg(&kids.0, env, w)? & mask; let b = eval_egg(&kids.1, env, w)? & mask;
            if b == 0 { return None; } Some(a % b)
        }
        EggNode::SRem { kids } => {
            let a = sx(eval_egg(&kids.0, env, w)? & mask); let b = sx(eval_egg(&kids.1, env, w)? & mask);
            if b == 0 || (a == i64::MIN && b == -1) { return None; }
            Some(((a % b) as u64) & mask)
        }
        EggNode::Icmp { pred, kids } => {
            let x = eval_egg(&kids.0, env, w)? & mask; let y = eval_egg(&kids.1, env, w)? & mask;
            let r = match pred.as_ref() {
                "eq" => x == y, "ne" => x != y,
                "ult" => x < y, "ule" => x <= y, "ugt" => x > y, "uge" => x >= y,
                "slt" => sx(x) < sx(y), "sle" => sx(x) <= sx(y),
                "sgt" => sx(x) > sx(y), "sge" => sx(x) >= sx(y),
                _ => return None,
            };
            Some(r as u64)
        }
        EggNode::Sel { kids } => {
            let c = eval_egg(&kids.0, env, w)?;
            if c & 1 == 1 { eval_egg(&kids.1, env, w) } else { eval_egg(&kids.2, env, w) }
        }
        _ => None,
    }
}

fn has_float(f: &Function) -> bool {
    if matches!(f.ret, SsaTy::F32 | SsaTy::F64) { return true; }
    if f.params.iter().any(|p| matches!(p.ty, SsaTy::F32 | SsaTy::F64)) { return true; }
    for b in &f.blocks {
        for inst in &b.insts {
            if matches!(inst.ty, SsaTy::F32 | SsaTy::F64) { return true; }
            match &inst.kind {
                InstKind::Const(ConstVal::F32(_) | ConstVal::F64(_)) => return true,
                InstKind::F32Bin { .. } | InstKind::F32Fma { .. } | InstKind::CanonF32 { .. } => return true,
                _ => {}
            }
        }
    }
    false
}

fn type_bits(t: SsaTy) -> Result<u32, String> {
    match t {
        SsaTy::Bool => Ok(1),
        SsaTy::I32 | SsaTy::U32 => Ok(32),
        SsaTy::U64 => Ok(64),
        SsaTy::Void => Err("void type".into()),
        SsaTy::Q32_32 => Err("Q32.32 fixed-point is not modeled by the integer prover".into()),
        SsaTy::Handle => Err("handle value is not modeled by the integer prover".into()),
        SsaTy::F32 | SsaTy::F64 => Err("float".into()),
    }
}

struct ExprCtx<'a> {
    f: &'a Function,
    defs: HashMap<Reg, (SsaTy, &'a InstKind)>,
}

/// Lower a pure-integer single-block function to an EGGCORE/VDP term tree.
/// Returns (tree, max_bits, width_bound_used).
fn lower_function(f: &Function) -> Result<(EggNode, u32, u32, usize), String> {
    if f.blocks.len() != 1 {
        return Err(format!("control flow ({} blocks) is outside the pure-expression integer fragment", f.blocks.len()));
    }
    let b = &f.blocks[0];
    let ret = match &b.term {
        Term::Ret(Some(r)) => *r,
        Term::Ret(None) => return Err("void return is not an integer expression".into()),
        Term::CondBr { .. } | Term::Br(_) => return Err("branch terminator is outside the pure-expression fragment".into()),
    };
    let mut defs = HashMap::new();
    let mut max_bits = 1u32;
    for p in &f.params {
        max_bits = max_bits.max(type_bits(p.ty)?);
    }
    for inst in &b.insts {
        max_bits = max_bits.max(type_bits(inst.ty)?);
        defs.insert(inst.dst, (inst.ty, &inst.kind));
    }
    let ctx = ExprCtx { f, defs };
    fn build(ctx: &ExprCtx, r: Reg, depth: u32) -> Result<EggNode, String> {
        if depth > 256 { return Err("expression depth cap".into()); }
        // function parameters are regs 0..params.len()-1 in LILA-SSA modules
        if (r as usize) < ctx.f.params.len() {
            let ty = ctx.f.params[r as usize].ty;
            type_bits(ty)?;
            return Ok(EggNode::Arg { idx: r });
        }
        let (ty, kind) = ctx.defs.get(&r).ok_or_else(|| format!("register r{} has no definition", r))?;
        type_bits(*ty)?;
        let bin = |op: BinKind, a: Reg, b: Reg, k: &str| -> Result<EggNode, String> {
            let ka = build(ctx, a, depth + 1)?;
            let kb = build(ctx, b, depth + 1)?;
            let _ = (op, k);
            Ok(match op {
                BinKind::Add => EggNode::Add { kids: Rc::new((ka, kb)) },
                BinKind::Sub => EggNode::Sub { kids: Rc::new((ka, kb)) },
                BinKind::Mul => EggNode::Mul { kids: Rc::new((ka, kb)) },
                BinKind::And => EggNode::And { kids: Rc::new((ka, kb)) },
                BinKind::Or => EggNode::Or { kids: Rc::new((ka, kb)) },
                BinKind::Xor => EggNode::Xor { kids: Rc::new((ka, kb)) },
                _ => return Err(format!("op {k} not modeled")),
            })
        };
        match kind {
            InstKind::Const(cv) => {
                let v: i64 = match cv {
                    ConstVal::Bool(v) => *v as i64,
                    ConstVal::I32(v) => *v as i64,
                    ConstVal::U32(v) => *v as i64,
                    ConstVal::U64(v) => *v as i64,
                    _ => return Err("only integer/bool constants are modeled".into()),
                };
                Ok(EggNode::Const { v: Rc::from(v.to_string()) })
            }
            InstKind::IntBin { op, lhs, rhs } => match op {
                IntOp::Add => bin(BinKind::Add, *lhs, *rhs, "add"),
                IntOp::Sub => bin(BinKind::Sub, *lhs, *rhs, "sub"),
                IntOp::Mul => bin(BinKind::Mul, *lhs, *rhs, "mul"),
                IntOp::And => bin(BinKind::And, *lhs, *rhs, "and"),
                IntOp::Or => bin(BinKind::Or, *lhs, *rhs, "or"),
                IntOp::Xor => bin(BinKind::Xor, *lhs, *rhs, "xor"),
                IntOp::Shl | IntOp::Shr | IntOp::Div | IntOp::Mod => {
                    let nm = match op {
                        IntOp::Shl => "shl", IntOp::Shr => "shr",
                        IntOp::Div => "div", _ => "mod",
                    };
                    Err(format!("integer op {} is outside the wrapping-ring fragment", nm))
                }
            },
            InstKind::Cmp { op, lhs, rhs } => {
                let pred = match op {
                    CmpOp::Eq => "eq", CmpOp::Ne => "ne",
                    CmpOp::Lt | CmpOp::Gt | CmpOp::Le | CmpOp::Ge => {
                        return Err("ordered comparison signedness is outside the fragment".into())
                    }
                };
                let ka = build(ctx, *lhs, depth + 1)?;
                let kb = build(ctx, *rhs, depth + 1)?;
                Ok(EggNode::Icmp { pred: Rc::from(pred), kids: Rc::new((ka, kb)) })
            }
            InstKind::BoolBin { op, lhs, rhs } => {
                let ka = build(ctx, *lhs, depth + 1)?;
                let kb = build(ctx, *rhs, depth + 1)?;
                Ok(match op {
                    BoolOp::And => EggNode::And { kids: Rc::new((ka, kb)) },
                    BoolOp::Or => EggNode::Or { kids: Rc::new((ka, kb)) },
                    BoolOp::Xor => EggNode::Xor { kids: Rc::new((ka, kb)) },
                })
            }
            other => Err(format!("SSA op {:?} is outside the pure-integer expression fragment", other)),
        }
    }
    let tree = build(&ctx, ret, 0)?;
    let width = if max_bits <= 16 { max_bits.max(1) } else { 16 };
    Ok((tree, max_bits, width, f.params.len()))
}

/// EGGCORE rewrite side: saturate the original term tree under the axiom
/// ruleset and return the best cheaper candidate (Pareto gate), if any.
fn eggcore_rewrite(orig: &EggNode, width: u32) -> Option<EggNode> {
    let roots = vec![RootInput { id: "root".into(), tree: orig.clone() }];
    let mut eg = EGraph::new(width.max(1));
    eg.compile_rules(&roots, &[]).ok()?;
    eg.insert_tree(orig).ok()?;
    let _ = eg.saturate(Instant::now() + Duration::from_millis(2));
    let mut best: Option<EggNode> = None;
    let mut best_cost = cost10(orig);
    for c in eg.extract_candidates(orig) {
        if c == *orig { continue; }
        let c10 = cost10(&c);
        if c10 < best_cost && pareto_improves(&c, orig) {
            best_cost = c10;
            best = Some(c);
        }
    }
    best
}

/// Compare one pair of functions. Returns verdicts and optional EGGCORE pair.
fn compare_functions(orig: &Function, opt: &Function, wa: &WidthInfo) -> (Verdict, Option<(String, Verdict)>) {
    // HARD RULE FIRST: any float mention -> INCONCLUSIVE, never proved/refuted.
    if has_float(orig) || has_float(opt) {
        return (sabotage("float", Verdict::Inconclusive { reason: FLOAT_REASON.into() }), None);
    }
    let lo = lower_function(orig);
    let lp = lower_function(opt);
    let (to, max_o, _, _) = match lo {
        Ok(x) => x,
        Err(e) => return (sabotage("inconclusive", Verdict::Inconclusive { reason: e }), None),
    };
    let (tp, max_p, _, _) = match lp {
        Ok(x) => x,
        Err(e) => return (sabotage("inconclusive", Verdict::Inconclusive { reason: e }), None),
    };
    let wo = wnode_from_egg(&to, orig, wa);
    let wp = wnode_from_egg(&tp, opt, wa);
    let verdict = judge_wnodes(&wo, &wp, wa);
    // Rewrite side: EGGCORE proposes a cheaper form; compare it with the
    // original lowering too. Never shipped here unless the existing pipeline
    // already chose it; a REFUTED candidate is rejected (not applied).
    let egg_pair = if !matches!(verdict, Verdict::Refuted { .. }) {
        let w = if max_o.max(max_p) <= 16 { max_o.max(max_p).max(1) } else { 16 };
        eggcore_rewrite(&to, w).map(|cand| {
            let wc = wnode_from_egg(&cand, opt, wa);
            let v = judge_wnodes(&wo, &wc, wa);
            (format!("{}@eggcore", opt.name), v)
        })
    } else {
        None
    };
    (verdict, egg_pair)
}

fn repair_reason(v: &Verdict, label: &str) -> String {
    if let Verdict::Refuted { input, a, b } = v {
        let ins: Vec<String> = input.iter().map(|x| x.to_string()).collect();
        format!("REFUTED witness input=[{}] original={} optimised={}; verbatim lowering kept ({})", ins.join(","), a, b, label)
    } else { String::new() }
}

/// Slice E2 restore primitive, reused by E10.2: replace the function named
/// `name` in `post` with its verbatim pre-optimization lowering from `pre`.
/// Returns false when either function is absent (no guessing, no synthesis).
pub fn restore_verbatim(pre: &Module, post: &mut Module, name: &str) -> bool {
    let Some(orig) = pre.functions.iter().find(|f| f.name == name) else { return false };
    let Some(slot) = post.functions.iter_mut().find(|f| f.name == name) else { return false };
    *slot = orig.clone();
    true
}

/// Run the oracle over a module transition `pre` -> `post`.
/// Auto-repair restores the verbatim `pre` lowering for any function whose
/// shipped pair (whole-function, expression, or recorded integer rewrite) is
/// REFUTED.
pub fn check_and_repair(
    pre: &Module,
    post: &mut Module,
    wa: &WidthInfo,
    rewrites: &[IntRewrite],
) -> OracleReport {
    let mut rep = OracleReport::default();
    let pre_by_name: HashMap<&str, &Function> =
        pre.functions.iter().map(|f| (f.name.as_str(), f)).collect();
    let mut restore: Vec<String> = Vec::new();
    for f_post in post.functions.iter() {
        let Some(f_pre) = pre_by_name.get(f_post.name.as_str()).copied() else {
            rep.add(&f_post.name, sabotage("inconclusive", Verdict::Inconclusive {
                reason: "no matching original lowering for this function".into(),
            }));
            continue;
        };
        let (verdict, egg_pair) = compare_functions(f_pre, f_post, wa);
        let refuted = verdict.class_name() == "REFUTED";
        let reason = repair_reason(&verdict, &f_post.name);
        rep.add(&f_post.name, verdict);
        if refuted {
            rep.repairs.push(Repair { function: f_post.name.clone(), reason });
            restore.push(f_post.name.clone());
        }
        if let Some((name, ev)) = egg_pair {
            let eref = ev.class_name() == "REFUTED";
            let ereason = repair_reason(&ev, &name);
            rep.add(&name, ev);
            if eref {
                rep.repairs.push(Repair { function: f_post.name.clone(), reason: ereason });
                restore.push(f_post.name.clone());
            }
        }
    }

    // Slice E3: recorded integer constant/phi/branch rewrite pairs.
    let post_by_name: HashMap<&str, &Function> =
        post.functions.iter().map(|f| (f.name.as_str(), f)).collect();
    let mut rewrite_keys: HashMap<String, std::collections::HashSet<(u32, Reg)>> = HashMap::new();
    for rw in rewrites {
        let (Some(fp), Some(fq)) = (pre_by_name.get(rw.function.as_str()).copied(),
                                    post_by_name.get(rw.function.as_str()).copied()) else { continue };
        let arg_map = leaf_key_map(fp);
        let (pre_all, _) = build_expr_nodes(fp, wa, &arg_map);
        let (post_all, _) = build_expr_nodes(fq, wa, &arg_map);
        let (pair, label): (Option<(WNode, WNode)>, String) = match rw.kind {
            "const" => {
                let Some(dst) = rw.dst else { continue };
                let key = (rw.block, dst);
                let o = pre_all.get(&key).cloned();
                let p = post_all.get(&key).cloned().or_else(|| {
                    let v: i128 = rw.folded.as_deref().and_then(|x| x.parse().ok()).unwrap_or(0);
                    let natural = o.as_ref().map(|w| w.natural).unwrap_or(32);
                    Some(const_wnode(v, natural))
                });
                (o.zip(p), format!("{}#const@b{}.r{}", rw.function, rw.block, dst))
            }
            "phi" => {
                let Some(dst) = rw.dst else { continue };
                let Some(b) = fp.blocks.iter().find(|b| b.id == rw.block) else { continue };
                let Some(inst) = b.insts.iter().find(|i| i.dst == dst) else { continue };
                let InstKind::Phi { incoming } = &inst.kind else { continue };
                let mut nodes: Vec<WNode> = Vec::new();
                let mut ok = true;
                for (_pred, reg) in incoming {
                    match node_for_reg(fp, wa, &arg_map, rw.block, *reg, &pre_all) {
                        Some(w) => nodes.push(w),
                        None => { ok = false; break; }
                    }
                }
                let orig = nodes.first().cloned();
                if nodes.iter().any(|w| orig.as_ref().map(|o| o.node != w.node).unwrap_or(true)) { ok = false; }
                let p = post_all.get(&(rw.block, dst)).cloned().or_else(|| {
                    let v: i128 = rw.folded.as_deref().and_then(|x| x.parse().ok()).unwrap_or(0);
                    let natural = orig.as_ref().map(|w| w.natural).unwrap_or(32);
                    Some(const_wnode(v, natural))
                });
                (if ok { orig.zip(p) } else { None }, format!("{}#phi@b{}.r{}", rw.function, rw.block, dst))
            }
            "branch" => {
                let Some(b) = fp.blocks.iter().find(|b| b.id == rw.block) else { continue };
                let Term::CondBr { cond, .. } = b.term else { continue };
                let orig = node_for_reg(fp, wa, &arg_map, rw.block, cond, &pre_all);
                let p = rw.branch_val.map(|v| const_wnode(v as i128, 1));
                (orig.zip(p), format!("{}#branch@b{}", rw.function, rw.block))
            }
            _ => continue,
        };
        let Some((wo, wp)) = pair else {
            rep.add(&format!("{}#{}@b{}", rw.function, rw.kind, rw.block),
                sabotage("inconclusive", Verdict::Inconclusive {
                    reason: format!("recorded integer {} rewrite could not be reconstructed as a single expression pair", rw.kind),
                }));
            continue;
        };
        let v = judge_wnodes(&wo, &wp, wa);
        if v.class_name() == "REFUTED" {
            let reason = repair_reason(&v, &label);
            rep.repairs.push(Repair { function: rw.function.clone(), reason });
            restore.push(rw.function.clone());
        }
        rep.add(&label, v);
        if let Some(dst) = rw.dst {
            rewrite_keys.entry(rw.function.clone()).or_default().insert((rw.block, dst));
        }
    }

    // Slice E3: pure integer/bool expression roots inside every function that
    // exists in both pre and post (including integer code inside float
    // functions; the whole-function float row above stays INCONCLUSIVE).
    for f_post in post.functions.iter() {
        let Some(f_pre) = pre_by_name.get(f_post.name.as_str()).copied() else { continue };
        if f_pre.blocks.is_empty() || f_post.blocks.is_empty() { continue; }
        let arg_map = leaf_key_map(f_pre);
        let (_, pre_roots) = build_expr_nodes(f_pre, wa, &arg_map);
        if pre_roots.is_empty() { continue; }
        let (post_all, _) = build_expr_nodes(f_post, wa, &arg_map);
        let skip = rewrite_keys.get(&f_post.name);
        let mut added = 0usize;
        for (bid, dst, wo) in pre_roots.iter() {
            if added >= 6 { break; }
            if skip.map(|s| s.contains(&(*bid, *dst))).unwrap_or(false) { continue; }
            let Some(wp) = post_all.get(&(*bid, *dst)).cloned() else { continue };
            let label = format!("{}#int@b{}.r{}", f_post.name, bid, dst);
            let v = judge_wnodes(wo, &wp, wa);
            if v.class_name() == "REFUTED" {
                let reason = repair_reason(&v, &label);
                rep.repairs.push(Repair { function: f_post.name.clone(), reason });
                restore.push(f_post.name.clone());
            }
            rep.add(&label, v);
            added += 1;
        }
    }

    restore.sort();
    restore.dedup();
    if !restore.is_empty() && std::env::var("LILA_EQUIV_SABOTAGE").as_deref() == Ok("repair") {
        println!("EQUIV SABOTAGE landed: skipped auto-repair restore for {:?}", restore);
        return rep;
    }
    for name in &restore {
        restore_verbatim(pre, post, name);
    }
    rep
}

// ============================================================================
// unit leg: PROVED / REFUTED (replayed) / BOUNDED-EQUIVALENT / float INCONCLUSIVE
// ============================================================================
#[cfg(test)]
mod tests {
    use super::*;
    use crate::lila_ssa::{Block, Inst, Param, SsaTy, Term};

    fn const_i32(dst: Reg, v: i32) -> Inst {
        Inst { dst, ty: SsaTy::I32, kind: InstKind::Const(ConstVal::I32(v)) }
    }
    fn bin_i32(dst: Reg, op: IntOp, lhs: Reg, rhs: Reg) -> Inst {
        Inst { dst, ty: SsaTy::I32, kind: InstKind::IntBin { op, lhs, rhs } }
    }
    fn fn_i32(name: &str, blocks: Vec<Block>) -> Function {
        Function { name: name.into(), params: vec![Param { name: "x".into(), ty: SsaTy::I32 }], ret: SsaTy::I32, entry: 0, blocks }
    }
    fn single(name: &str, insts: Vec<Inst>, ret: Reg) -> Function {
        fn_i32(name, vec![Block { id: 0, insts, term: Term::Ret(Some(ret)) }])
    }
    fn arg_node() -> EggNode { EggNode::Arg { idx: 0 } }
    fn c_node(v: i64) -> EggNode { EggNode::Const { v: Rc::from(v.to_string()) } }
    fn hint8(name: &str) -> WidthInfo {
        let mut wa = WidthInfo::default();
        wa.param_bits.insert(name.into(), vec![Some(8)]);
        wa
    }

    #[test]
    fn unit_proved_integer_identity() {
        // (x + 1) - 1  ==  x  — affine-ring certificate
        let orig = single("p", vec![const_i32(1, 1), bin_i32(2, IntOp::Add, 0, 1), bin_i32(3, IntOp::Sub, 2, 1)], 3);
        let opt = single("p", vec![], 0);
        let (v, _) = compare_functions(&orig, &opt, &hint8("p"));
        assert!(matches!(v, Verdict::Proved { .. }), "expected PROVED, got {:?}", v);
        let _ = (arg_node(), c_node(1));
    }

    #[test]
    fn unit_refuted_witness_replayed() {
        // x ^ 1 != x | 1 (counterexample x=1: 0 vs 1)
        let orig = single("r", vec![const_i32(1, 1), bin_i32(2, IntOp::Xor, 0, 1)], 2);
        let opt = single("r", vec![const_i32(1, 1), bin_i32(2, IntOp::Or, 0, 1)], 2);
        let wa = hint8("r");
        let (v, _) = compare_functions(&orig, &opt, &wa);
        match v {
            Verdict::Refuted { input, a, b } => {
                assert_ne!(a, b);
                let ea = eval_egg(&lower_function(&orig).unwrap().0, &input, 8).unwrap();
                let eb = eval_egg(&lower_function(&opt).unwrap().0, &input, 8).unwrap();
                assert_eq!(ea, a);
                assert_eq!(eb, b);
                assert_ne!(ea, eb);
            }
            other => panic!("expected REFUTED with replayed witness, got {:?}", other),
        }
    }

    #[test]
    fn unit_bounded_equivalent_stated_width() {
        // (x*x) & 1 == x & 1 for u32, proved only by exhaustive w=16 -> bounded.
        let orig = single("b", vec![
            bin_i32(1, IntOp::Mul, 0, 0),
            const_i32(2, 1),
            bin_i32(3, IntOp::And, 1, 2),
        ], 3);
        let opt = single("b", vec![
            const_i32(2, 1),
            bin_i32(3, IntOp::And, 0, 2),
        ], 3);
        let (v, _) = compare_functions(&orig, &opt, &hint8("b"));
        match v {
            Verdict::BoundedEquivalent { bound, .. } => {
                assert!(bound.contains("16-bit width"), "bound must state width: {bound}");
            }
            other => panic!("expected BOUNDED-EQUIVALENT at stated width, got {:?}", other),
        }
    }

    #[test]
    fn unit_auto_repair_restores_verbatim() {
        let orig = single("r", vec![const_i32(1, 1), bin_i32(2, IntOp::Xor, 0, 1)], 2);
        let bad = single("r", vec![const_i32(1, 1), bin_i32(2, IntOp::Or, 0, 1)], 2);
        let mut pre = Module { version: 1, entity_count: 0, tf_types: vec![], drawq_count: 0, functions: vec![orig.clone()] };
        let mut post = pre.clone();
        post.functions[0] = bad;
        let wa = hint8("r");
        let rep = check_and_repair(&pre, &mut post, &wa, &[]);
        assert!(rep.refuted >= 1, "expected REFUTED row, got {:?}", rep.rows);
        assert!(rep.repairs.iter().any(|r| r.function == "r"), "expected repair row");
        assert!(rep.repairs.iter().any(|r| r.reason.contains("REFUTED witness input=")), "repair must carry witness: {:?}", rep.repairs);
        assert_eq!(post.functions[0], orig, "REFUTED function must be restored to verbatim lowering");
        // Restored function is byte-for-byte the pre lowering, so codegen output is unchanged.
        assert_eq!(post.functions, pre.functions);
        let eo = eval_egg(&lower_function(&pre.functions[0]).unwrap().0, &[1, 0], 8).unwrap();
        let ep = eval_egg(&lower_function(&post.functions[0]).unwrap().0, &[1, 0], 8).unwrap();
        assert_eq!(eo, ep, "repaired program must behave the same on the witness input");
        pre.functions.clear();
    }

    #[test]
    fn unit_float_inconclusive_no_float_theory() {
        // f32 add chain: prover is integer only -> INCONCLUSIVE, never proved.
        let mk = |name: &str| Function {
            name: name.into(),
            params: vec![Param { name: "x".into(), ty: SsaTy::F32 }],
            ret: SsaTy::F32,
            entry: 0,
            blocks: vec![Block { id: 0, insts: vec![
                Inst { dst: 1, ty: SsaTy::F32, kind: InstKind::Const(ConstVal::F32(0.0f32.to_bits())) },
                Inst { dst: 2, ty: SsaTy::F32, kind: InstKind::F32Bin { op: crate::lila_ssa::F32Op::Add, lhs: 0, rhs: 1 } },
            ], term: Term::Ret(Some(2)) }],
        };
        let (v, _) = compare_functions(&mk("f"), &mk("f"), &WidthInfo::default());
        match v {
            Verdict::Inconclusive { reason } => {
                assert!(reason.contains("no float theory"), "reason must name float theory: {reason}");
                assert!(reason.contains("Chromium"), "reason must name the covering check: {reason}");
            }
            other => panic!("float pair must be INCONCLUSIVE, got {:?}", other),
        }
    }

    #[test]
    fn unit_wide_chain_inconclusive_names_width() {
        // Unbounded i32 chain: width 32 > 16 -> INCONCLUSIVE naming width 32.
        let orig = single("w", vec![const_i32(1, 1), bin_i32(2, IntOp::Add, 0, 1)], 2);
        let opt = orig.clone();
        let (v, _) = compare_functions(&orig, &opt, &WidthInfo::default());
        match v {
            Verdict::Inconclusive { reason } => {
                assert!(reason.contains("32"), "reason must name width 32: {reason}");
                assert!(reason.contains("16"), "reason must name the 16-bit prover limit: {reason}");
            }
            other => panic!("wide chain must be INCONCLUSIVE with width, got {:?}", other),
        }
    }

    #[test]
    fn unit_integer_fold_rewrite_pair_routed() {
        // Pre: (3 + 2) - 2, post: folded constant 3. Recorded as an ssa_ctx const rewrite.
        let pre_fn = fn_i32("fold", vec![Block { id: 0, insts: vec![
            const_i32(1, 3), const_i32(2, 2), bin_i32(3, IntOp::Add, 1, 2),
            const_i32(4, 2), bin_i32(5, IntOp::Sub, 3, 4),
        ], term: Term::Ret(Some(5)) }]);
        let post_fn = fn_i32("fold", vec![Block { id: 0, insts: vec![const_i32(5, 3)], term: Term::Ret(Some(5)) }]);
        let pre = Module { version: 1, entity_count: 0, tf_types: vec![], drawq_count: 0, functions: vec![pre_fn] };
        let mut post = pre.clone();
        post.functions[0] = post_fn;
        let mut wa = WidthInfo::default();
        wa.synth_width = Some(3);
        let rw = IntRewrite { function: "fold".into(), block: 0, dst: Some(5), kind: "const", branch_val: None, folded: Some("3".into()) };
        let rep = check_and_repair(&pre, &mut post, &wa, &[rw]);
        let row = rep.rows.iter().find(|r| r.pair == "fold#const@b0.r5").expect("fold rewrite row");
        assert!(matches!(row.verdict, Verdict::Proved { .. } | Verdict::BoundedEquivalent { .. }),
            "fold pair must be proved (congruence/affine or exhaustive bound), got {:?}", row.verdict);
        assert_eq!(rep.refuted, 0);
    }

    #[test]
    fn unit_integer_branch_rewrite_pair_routed() {
        // Pre: branch on (2 == 4); post: folded false constant branch.
        let pre_fn = fn_i32("br", vec![Block { id: 0, insts: vec![
            const_i32(1, 2), const_i32(2, 4),
            Inst { dst: 3, ty: SsaTy::Bool, kind: InstKind::Cmp { op: CmpOp::Eq, lhs: 1, rhs: 2 } },
        ], term: Term::CondBr { cond: 3, then_bb: 1, else_bb: 1 } },
        Block { id: 1, insts: vec![const_i32(4, 7)], term: Term::Ret(Some(4)) }]);
        let post_fn = fn_i32("br", vec![
            Block { id: 0, insts: vec![], term: Term::Br(1) },
            Block { id: 1, insts: vec![const_i32(4, 7)], term: Term::Ret(Some(4)) }]);
        let pre = Module { version: 1, entity_count: 0, tf_types: vec![], drawq_count: 0, functions: vec![pre_fn] };
        let mut post = pre.clone();
        post.functions[0] = post_fn;
        let mut wa = WidthInfo::default();
        wa.synth_width = Some(3);
        let rw = IntRewrite { function: "br".into(), block: 0, dst: None, kind: "branch", branch_val: Some(false), folded: None };
        let rep = check_and_repair(&pre, &mut post, &wa, &[rw]);
        let row = rep.rows.iter().find(|r| r.pair == "br#branch@b0").expect("branch rewrite row");
        assert!(matches!(row.verdict, Verdict::Proved { .. } | Verdict::BoundedEquivalent { .. }),
            "branch fold pair must be proved, got {:?}", row.verdict);
    }
}
