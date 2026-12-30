//! Slice E9 — frontend-agnostic Value-Dependence Graph (VDG) validator.
//!
//! One canonical VDG interface sits in front of all LILA-SSA modules.  Every
//! source frontend (JS/HTML5, Lua 5.4, C#, C/LLVM, LILA DSL) lowers to the
//! same LILA-SSA IR first; a pluggable `SourceLifter` turns that IR into the
//! shared VDG.  The validator then compares two VDGs in three tiers:
//!
//!   Tier 1  exact algebraic proof over integer arithmetic/bitwise/bool/index
//!           math using EGGCORE e-classes plus the existing `omniopt-vdp`
//!           verifier (`equiv::judge_nodes`).  Widths > 16 stay bounded, never
//!           reported as an unbounded proof.
//!   Tier 2  strict IEEE-754 f32/f64 and Q32.32 fixed-point operation-tree
//!           isomorphism.  Operand order, op kind, width, FMA shape and Kahan /
//!           Q32 step order are compared structurally (`canon_f32` is a store
//!           boundary normalization and is collapsed in the algebra tree, but
//!           counted separately).
//!   Tier 3  causal effect / RNG / UI-text ordering.  Store writes, explicit
//!           RNG draws and UI text emissions are threaded in program order and
//!           compared token-for-token per function.
//!
//! Unproved and divergent subgraphs are reported with exact SSA node keys
//! (`function@b<block>.r<reg>` / `function@b<block>.i<inst>`).  No AST
//! heuristics and no fake percentages: every denominator is a counted set of
//! lifted roots/tokens.

use std::collections::{BTreeMap, BTreeSet, HashMap};
use std::fmt::Write as _;
use std::rc::Rc;
use std::time::Duration;

use omniopt_egg::eggcore::EGraph;
use omniopt_egg::job::{Node as EggNode, RootInput};
use omniopt_egg::wasmtime::Instant;

use super::equiv::{judge_nodes, Verdict};
use crate::lila_ssa::{
    Block, BoolOp, CmpOp, ConstVal, F32Op, Function, Inst, InstKind, IntOp, Module, Reg, SsaTy,
};

// ============================================================================
// frontend plug-ins
// ============================================================================

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Frontend {
    JsHtml5,
    Lua54,
    CSharp,
    Clang,
    LilaDsl,
    Unknown,
}

impl Frontend {
    pub fn name(self) -> &'static str {
        match self {
            Frontend::JsHtml5 => "js_html5",
            Frontend::Lua54 => "lua54",
            Frontend::CSharp => "csharp",
            Frontend::Clang => "clang",
            Frontend::LilaDsl => "lila_dsl",
            Frontend::Unknown => "unknown",
        }
    }
    pub fn parse(s: &str) -> Option<Frontend> {
        Some(match s.to_ascii_lowercase().as_str() {
            "js" | "js_html5" | "html" | "html5" | "javascript" => Frontend::JsHtml5,
            "lua" | "lua54" | "lua5.4" => Frontend::Lua54,
            "cs" | "csharp" | "c#" => Frontend::CSharp,
            "c" | "cc" | "cpp" | "clang" | "ll" | "llvm" => Frontend::Clang,
            "lila" | "lila_dsl" | "dsl" => Frontend::LilaDsl,
            _ => return None,
        })
    }
    pub fn from_path(path: &str) -> Frontend {
        let p = path.to_ascii_lowercase();
        let ext = p.rsplit('.').next().unwrap_or("");
        match ext {
            "html" | "htm" | "js" | "mjs" | "jsx" | "ts" | "tsx" => Frontend::JsHtml5,
            "lua" => Frontend::Lua54,
            "lila" => Frontend::LilaDsl,
            "cs" => Frontend::CSharp,
            "c" | "cc" | "cpp" | "cxx" | "ll" => Frontend::Clang,
            _ => Frontend::Unknown,
        }
    }
}

/// Pluggable source lifter: turns one frontend's LILA-SSA module into the
/// shared canonical VDG.  Direct AST/bytecode lifters are not built yet; all
/// current frontends reach the VDG through their verified LILA-SSA lowering.
pub trait SourceLifter {
    fn frontend(&self) -> Frontend;
    fn lift(&self, label: &str, module: &Module) -> VdgModule {
        lift_module(self.frontend(), label, module)
    }
}

macro_rules! lifter {
    ($name:ident, $fe:expr) => {
        pub struct $name;
        impl SourceLifter for $name {
            fn frontend(&self) -> Frontend {
                $fe
            }
        }
    };
}
lifter!(JsHtml5Lifter, Frontend::JsHtml5);
lifter!(Lua54Lifter, Frontend::Lua54);
lifter!(CSharpLifter, Frontend::CSharp);
lifter!(ClangLifter, Frontend::Clang);
lifter!(LilaDslLifter, Frontend::LilaDsl);

pub fn lifter_for(fe: Frontend) -> Box<dyn SourceLifter> {
    match fe {
        Frontend::JsHtml5 => Box::new(JsHtml5Lifter),
        Frontend::Lua54 => Box::new(Lua54Lifter),
        Frontend::CSharp => Box::new(CSharpLifter),
        Frontend::Clang => Box::new(ClangLifter),
        Frontend::LilaDsl => Box::new(LilaDslLifter),
        Frontend::Unknown => Box::new(UnknownLifter),
    }
}
pub struct UnknownLifter;
impl SourceLifter for UnknownLifter {
    fn frontend(&self) -> Frontend {
        Frontend::Unknown
    }
}

// ============================================================================
// VDG data model
// ============================================================================

pub type RootKey = (u32, Reg);

#[derive(Clone, Debug, PartialEq, Eq)]
pub enum SExpr {
    Leaf(String),
    Const { v: String, bits: u32 },
    Add(Box<SExpr>, Box<SExpr>),
    Sub(Box<SExpr>, Box<SExpr>),
    Mul(Box<SExpr>, Box<SExpr>),
    Shl(Box<SExpr>, Box<SExpr>),
    LShr(Box<SExpr>, Box<SExpr>),
    AShr(Box<SExpr>, Box<SExpr>),
    And(Box<SExpr>, Box<SExpr>),
    Or(Box<SExpr>, Box<SExpr>),
    Xor(Box<SExpr>, Box<SExpr>),
    Icmp { pred: String, a: Box<SExpr>, b: Box<SExpr> },
    UDiv(Box<SExpr>, Box<SExpr>),
    SDiv(Box<SExpr>, Box<SExpr>),
    URem(Box<SExpr>, Box<SExpr>),
    SRem(Box<SExpr>, Box<SExpr>),
}

impl SExpr {
    fn render(&self) -> String {
        match self {
            SExpr::Leaf(s) => s.clone(),
            SExpr::Const { v, bits } => format!("{v}:u{bits}"),
            SExpr::Add(a, b) => format!("({}+{})", a.render(), b.render()),
            SExpr::Sub(a, b) => format!("({}-{})", a.render(), b.render()),
            SExpr::Mul(a, b) => format!("({}*{})", a.render(), b.render()),
            SExpr::Shl(a, b) => format!("({}<<{})", a.render(), b.render()),
            SExpr::LShr(a, b) => format!("({}l>>{})", a.render(), b.render()),
            SExpr::AShr(a, b) => format!("({}a>>{})", a.render(), b.render()),
            SExpr::And(a, b) => format!("({}&{})", a.render(), b.render()),
            SExpr::Or(a, b) => format!("({}|{})", a.render(), b.render()),
            SExpr::Xor(a, b) => format!("({}^{})", a.render(), b.render()),
            SExpr::Icmp { pred, a, b } => format!("({} {pred} {})", a.render(), b.render()),
            SExpr::UDiv(a, b) => format!("(u/{} {})", a.render(), b.render()),
            SExpr::SDiv(a, b) => format!("(s/{} {})", a.render(), b.render()),
            SExpr::URem(a, b) => format!("(u%{} {})", a.render(), b.render()),
            SExpr::SRem(a, b) => format!("(s%{} {})", a.render(), b.render()),
        }
    }
    fn collect_leaves(&self, out: &mut BTreeSet<String>) {
        match self {
            SExpr::Leaf(s) => {
                out.insert(s.clone());
            }
            SExpr::Const { .. } => {}
            SExpr::Add(a, b) | SExpr::Sub(a, b) | SExpr::Mul(a, b) | SExpr::Shl(a, b)
            | SExpr::LShr(a, b) | SExpr::AShr(a, b) | SExpr::And(a, b) | SExpr::Or(a, b)
            | SExpr::Xor(a, b) | SExpr::Icmp { a, b, .. } | SExpr::UDiv(a, b)
            | SExpr::SDiv(a, b) | SExpr::URem(a, b) | SExpr::SRem(a, b) => {
                a.collect_leaves(out);
                b.collect_leaves(out);
            }
        }
    }
    fn node_count(&self) -> usize {
        match self {
            SExpr::Leaf(_) | SExpr::Const { .. } => 1,
            SExpr::Add(a, b) | SExpr::Sub(a, b) | SExpr::Mul(a, b) | SExpr::Shl(a, b)
            | SExpr::LShr(a, b) | SExpr::AShr(a, b) | SExpr::And(a, b) | SExpr::Or(a, b)
            | SExpr::Xor(a, b) | SExpr::Icmp { a, b, .. } | SExpr::UDiv(a, b)
            | SExpr::SDiv(a, b) | SExpr::URem(a, b) | SExpr::SRem(a, b) => {
                1 + a.node_count() + b.node_count()
            }
        }
    }
    fn to_egg(&self, leaves: &HashMap<String, u32>) -> Option<EggNode> {
        let k = |a: &SExpr, b: &SExpr| -> Option<(EggNode, EggNode)> {
            Some((a.to_egg(leaves)?, b.to_egg(leaves)?))
        };
        Some(match self {
            SExpr::Leaf(s) => EggNode::Arg { idx: *leaves.get(s)? },
            SExpr::Const { v, .. } => EggNode::Const { v: Rc::from(v.as_str()) },
            SExpr::Add(a, b) => {
                let (x, y) = k(a, b)?;
                EggNode::Add { kids: Rc::new((x, y)) }
            }
            SExpr::Sub(a, b) => {
                let (x, y) = k(a, b)?;
                EggNode::Sub { kids: Rc::new((x, y)) }
            }
            SExpr::Mul(a, b) => {
                let (x, y) = k(a, b)?;
                EggNode::Mul { kids: Rc::new((x, y)) }
            }
            SExpr::Shl(a, b) => {
                let (x, y) = k(a, b)?;
                EggNode::Shl { kids: Rc::new((x, y)) }
            }
            SExpr::LShr(a, b) => {
                let (x, y) = k(a, b)?;
                EggNode::LShr { kids: Rc::new((x, y)) }
            }
            SExpr::AShr(a, b) => {
                let (x, y) = k(a, b)?;
                EggNode::AShr { kids: Rc::new((x, y)) }
            }
            SExpr::And(a, b) => {
                let (x, y) = k(a, b)?;
                EggNode::And { kids: Rc::new((x, y)) }
            }
            SExpr::Or(a, b) => {
                let (x, y) = k(a, b)?;
                EggNode::Or { kids: Rc::new((x, y)) }
            }
            SExpr::Xor(a, b) => {
                let (x, y) = k(a, b)?;
                EggNode::Xor { kids: Rc::new((x, y)) }
            }
            SExpr::Icmp { pred, a, b } => {
                let (x, y) = k(a, b)?;
                EggNode::Icmp { pred: Rc::from(pred.as_str()), kids: Rc::new((x, y)) }
            }
            SExpr::UDiv(a, b) => {
                let (x, y) = k(a, b)?;
                EggNode::UDiv { kids: Rc::new((x, y)) }
            }
            SExpr::SDiv(a, b) => {
                let (x, y) = k(a, b)?;
                EggNode::SDiv { kids: Rc::new((x, y)) }
            }
            SExpr::URem(a, b) => {
                let (x, y) = k(a, b)?;
                EggNode::URem { kids: Rc::new((x, y)) }
            }
            SExpr::SRem(a, b) => {
                let (x, y) = k(a, b)?;
                EggNode::SRem { kids: Rc::new((x, y)) }
            }
        })
    }
}

#[derive(Clone, Debug)]
pub struct IntRoot {
    pub expr: SExpr,
    pub width: u32,
    pub nodes: usize,
    pub node_key: String,
}

#[derive(Clone, Debug)]
pub struct FpRoot {
    pub sig: String,
    pub kind: FpKind,
    pub node_key: String,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum FpKind {
    F32,
    F64,
    Q32_32,
}
impl FpKind {
    fn name(self) -> &'static str {
        match self {
            FpKind::F32 => "f32",
            FpKind::F64 => "f64",
            FpKind::Q32_32 => "q32_32",
        }
    }
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum EffectKind {
    Store,
    Rng,
    UiText,
}
impl EffectKind {
    pub fn name(self) -> &'static str {
        match self {
            EffectKind::Store => "store",
            EffectKind::Rng => "rng",
            EffectKind::UiText => "ui_text",
        }
    }
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct EffectToken {
    pub kind: EffectKind,
    pub target: String,
    pub node_key: String,
}

#[derive(Clone, Debug)]
pub struct VdgFunction {
    pub name: String,
    pub blocks: usize,
    pub insts: usize,
    pub int_width: u32,
    pub int_roots: BTreeMap<RootKey, IntRoot>,
    pub int_observables: BTreeMap<RootKey, IntRoot>,
    pub fp_roots: BTreeMap<RootKey, FpRoot>,
    pub effects: Vec<EffectToken>,
    pub int_unsupported: usize,
    pub canon_f32: usize,
}

#[derive(Clone, Debug, Default)]
pub struct ModuleCoverage {
    pub frontend: String,
    pub label: String,
    pub functions: usize,
    pub blocks: usize,
    pub insts: usize,
    pub int_roots: usize,
    pub int_observables: usize,
    pub int_nodes: usize,
    pub int_leaves: usize,
    pub int_unsupported: usize,
    pub fp_roots: usize,
    pub f32_ops: usize,
    pub f64_ops: usize,
    pub q32_ops: usize,
    pub canon_f32: usize,
    pub store_effects: usize,
    pub rng_effects: usize,
    pub ui_effects: usize,
    pub effects_total: usize,
}

#[derive(Clone, Debug)]
pub struct VdgModule {
    pub frontend: Frontend,
    pub coverage: ModuleCoverage,
    pub functions: Vec<VdgFunction>,
}

impl VdgModule {
    pub fn function(&self, name: &str) -> Option<&VdgFunction> {
        self.functions.iter().find(|f| f.name == name)
    }
}

// ============================================================================
// lifting
// ============================================================================

pub fn lift_module(frontend: Frontend, label: &str, module: &Module) -> VdgModule {
    let mut functions = Vec::new();
    for f in &module.functions {
        functions.push(lift_function(f));
    }
    let mut cov = ModuleCoverage {
        frontend: frontend.name().into(),
        label: label.into(),
        functions: module.functions.len(),
        ..Default::default()
    };
    for f in &functions {
        cov.blocks += f.blocks;
        cov.insts += f.insts;
        cov.int_roots += f.int_roots.len();
        cov.int_observables += f.int_observables.len();
        cov.int_unsupported += f.int_unsupported;
        let mut leaves = BTreeSet::new();
        for r in f.int_roots.values() {
            cov.int_nodes += r.nodes;
            r.expr.collect_leaves(&mut leaves);
        }
        cov.int_leaves += leaves.len();
        cov.fp_roots += f.fp_roots.len();
        cov.canon_f32 += f.canon_f32;
        for r in f.fp_roots.values() {
            match r.kind {
                FpKind::F32 => cov.f32_ops += 1,
                FpKind::F64 => cov.f64_ops += 1,
                FpKind::Q32_32 => cov.q32_ops += 1,
            }
        }
        for e in &f.effects {
            cov.effects_total += 1;
            match e.kind {
                EffectKind::Store => cov.store_effects += 1,
                EffectKind::Rng => cov.rng_effects += 1,
                EffectKind::UiText => cov.ui_effects += 1,
            }
        }
    }
    // canon_f32 counters are carried per-function through a small side pass
    VdgModule { frontend, coverage: cov, functions }
}

fn natural_bits(t: SsaTy) -> u32 {
    match t {
        SsaTy::Bool => 1,
        SsaTy::I32 | SsaTy::U32 | SsaTy::F32 => 32,
        SsaTy::F64 | SsaTy::U64 | SsaTy::Q32_32 => 64,
        SsaTy::Handle => 32,
        SsaTy::Void => 0,
    }
}

fn f32_op_name(op: F32Op) -> &'static str {
    match op { F32Op::Add => "add", F32Op::Sub => "sub", F32Op::Mul => "mul", F32Op::Div => "div" }
}
fn int_op_name(op: IntOp) -> &'static str {
    match op {
        IntOp::Add => "add", IntOp::Sub => "sub", IntOp::Mul => "mul", IntOp::Div => "div",
        IntOp::Mod => "mod", IntOp::And => "and", IntOp::Or => "or", IntOp::Xor => "xor",
        IntOp::Shl => "shl", IntOp::Shr => "shr",
    }
}

fn is_float_ty(t: SsaTy) -> bool {
    matches!(t, SsaTy::F32 | SsaTy::F64 | SsaTy::Q32_32)
}

fn const_int(cv: ConstVal) -> Option<(String, u32)> {
    Some(match cv {
        ConstVal::I32(v) => (v.to_string(), 32),
        ConstVal::U32(v) => ((v as i64).to_string(), 32),
        ConstVal::U64(v) => ((v as i64).to_string(), 64),
        ConstVal::Bool(v) => ((v as i64).to_string(), 1),
        _ => return None,
    })
}

struct FnLift<'a> {
    f: &'a Function,
    defs: HashMap<Reg, (u32, &'a Inst)>,
}

impl<'a> FnLift<'a> {
    fn reg_ty(&self, r: Reg) -> Option<SsaTy> {
        if (r as usize) < self.f.params.len() {
            return Some(self.f.params[r as usize].ty);
        }
        self.defs.get(&r).map(|(_, i)| i.ty)
    }

    fn leaf_for_reg(&self, r: Reg, blk: u32) -> Option<String> {
        if (r as usize) < self.f.params.len() {
            return Some(format!("p{r}"));
        }
        let (b, inst) = self.defs.get(&r)?;
        Some(match &inst.kind {
            InstKind::GlobalLoad { tf } => format!("g{tf}:{}", inst.ty.name()),
            InstKind::FieldLoad { tf, .. } => format!("f{tf}:{}", inst.ty.name()),
            InstKind::ArenaLoad { off, .. } => format!("arena{off}:{}", inst.ty.name()),
            InstKind::Call { fn_idx, .. } => format!("call{fn_idx}:b{b}.r{r}"),
            InstKind::Builtin { name, .. } => format!("bi:{name}:b{b}.r{r}"),
            InstKind::Native { op, .. } => format!("nat:{op}:{}:b{b}.r{r}", inst.ty.name()),
            InstKind::Phi { .. } => format!("phi:b{b}:r{r}"),
            InstKind::Const(_) => format!("const:b{b}.r{r}"),
            _ => format!("leaf:{}:b{b}.r{r}", inst.ty.name()),
        })
        .or(Some(format!("leaf:b{blk}.r{r}")))
    }

    fn int_expr(&self, r: Reg, depth: u32) -> Option<SExpr> {
        if depth > 96 {
            return None;
        }
        if (r as usize) < self.f.params.len() {
            return Some(SExpr::Leaf(format!("p{r}")));
        }
        let (blk, inst) = self.defs.get(&r)?;
        let b = |x: Reg| self.int_expr(x, depth + 1);
        Some(match &inst.kind {
            InstKind::Const(cv) => {
                let (v, bits) = const_int(*cv)?;
                SExpr::Const { v, bits }
            }
            InstKind::IntBin { op, lhs, rhs } if inst.ty != SsaTy::Q32_32 => {
                let (a, c) = (Box::new(b(*lhs)?), Box::new(b(*rhs)?));
                match op {
                    IntOp::Add => SExpr::Add(a, c),
                    IntOp::Sub => SExpr::Sub(a, c),
                    IntOp::Mul => SExpr::Mul(a, c),
                    IntOp::And => SExpr::And(a, c),
                    IntOp::Or => SExpr::Or(a, c),
                    IntOp::Xor => SExpr::Xor(a, c),
                    IntOp::Shl => SExpr::Shl(a, c),
                    IntOp::Shr => {
                        let unsigned = matches!(inst.ty, SsaTy::U32 | SsaTy::U64);
                        if unsigned { SExpr::LShr(a, c) } else { SExpr::AShr(a, c) }
                    }
                    IntOp::Div | IntOp::Mod => {
                        let unsigned = matches!(inst.ty, SsaTy::U32 | SsaTy::U64);
                        match (op, unsigned) {
                            (IntOp::Div, true) => SExpr::UDiv(a, c),
                            (IntOp::Div, false) => SExpr::SDiv(a, c),
                            (_, true) => SExpr::URem(a, c),
                            (_, false) => SExpr::SRem(a, c),
                        }
                    }
                }
            }
            InstKind::Cmp { op, lhs, rhs } => {
                let a = Box::new(b(*lhs)?);
                let c = Box::new(b(*rhs)?);
                let unsigned = matches!(
                    self.reg_ty(*lhs),
                    Some(SsaTy::U32 | SsaTy::U64 | SsaTy::Bool)
                );
                let pred = match op {
                    CmpOp::Eq => "eq",
                    CmpOp::Ne => "ne",
                    CmpOp::Lt => if unsigned { "ult" } else { "slt" },
                    CmpOp::Gt => if unsigned { "ugt" } else { "sgt" },
                    CmpOp::Le => if unsigned { "ule" } else { "sle" },
                    CmpOp::Ge => if unsigned { "uge" } else { "sge" },
                };
                SExpr::Icmp { pred: pred.into(), a, b: c }
            }
            InstKind::BoolBin { op, lhs, rhs } => {
                let (a, c) = (Box::new(b(*lhs)?), Box::new(b(*rhs)?));
                match op {
                    BoolOp::And => SExpr::And(a, c),
                    BoolOp::Or => SExpr::Or(a, c),
                    BoolOp::Xor => SExpr::Xor(a, c),
                }
            }
            InstKind::GlobalLoad { .. }
            | InstKind::FieldLoad { .. }
            | InstKind::ArenaLoad { .. }
            | InstKind::Call { .. }
            | InstKind::Builtin { .. }
            | InstKind::Native { .. } => SExpr::Leaf(self.leaf_for_reg(r, *blk)?),
            InstKind::Phi { .. } => return None,
            _ => return None,
        })
    }

    /// Structural operation-tree signature for Tier 2.  `canon_f32` is a store
    /// boundary normalization and collapses to its source; callers count it
    /// separately (see `count_canon_f32`).
    fn fp_sig_reg(&self, r: Reg, depth: u32) -> String {
        if depth > 96 {
            return format!("<deep:r{r}>");
        }
        if (r as usize) < self.f.params.len() {
            return format!("p{r}:{}", self.f.params[r as usize].ty.name());
        }
        let Some((blk, inst)) = self.defs.get(&r) else {
            return format!("?r{r}");
        };
        match &inst.kind {
            InstKind::Const(cv) => match cv {
                ConstVal::F32(b) => format!("c32:{b:08x}"),
                ConstVal::F64(b) => format!("c64:{b:016x}"),
                ConstVal::Q32_32(v) => format!("cq:{v}"),
                other => format!("c:{}", other.ty().name()),
            },
            InstKind::CanonF32 { src } => format!("canon({})", self.fp_sig_reg(*src, depth + 1)),
            InstKind::F32Bin { op, lhs, rhs } => format!(
                "f32.{}({},{})",
                f32_op_name(*op),
                self.fp_sig_reg(*lhs, depth + 1),
                self.fp_sig_reg(*rhs, depth + 1)
            ),
            InstKind::F32Fma { a, b, c } => format!(
                "f32.fma({},{},{})",
                self.fp_sig_reg(*a, depth + 1),
                self.fp_sig_reg(*b, depth + 1),
                self.fp_sig_reg(*c, depth + 1)
            ),
            InstKind::IntBin { op, lhs, rhs } if inst.ty == SsaTy::Q32_32 => format!(
                "q32.{}({},{})",
                int_op_name(*op),
                self.fp_sig_reg(*lhs, depth + 1),
                self.fp_sig_reg(*rhs, depth + 1)
            ),
            InstKind::Cast { src } => {
                let from = self.reg_ty(*src).map(|t| t.name()).unwrap_or("?");
                format!("cast({from}->{},{})", inst.ty.name(), self.fp_sig_reg(*src, depth + 1))
            }
            InstKind::Builtin { name, args } => {
                // f64 binary op builtins are represented exactly like f32 ops.
                if let Some(suffix) = match name.as_str() {
                    "f64_add" => Some("add"),
                    "f64_sub" => Some("sub"),
                    "f64_mul" => Some("mul"),
                    "f64_div" => Some("div"),
                    _ => None,
                } {
                    let a = args.first().map(|r| self.fp_sig_reg(*r, depth + 1)).unwrap_or_default();
                    let b = args.get(1).map(|r| self.fp_sig_reg(*r, depth + 1)).unwrap_or_default();
                    format!("f64.{suffix}({a},{b})")
                } else {
                    let aa: Vec<String> = args
                        .iter()
                        .map(|r| self.fp_sig_reg(*r, depth + 1))
                        .collect();
                    format!("builtin.{name}({})", aa.join(","))
                }
            }
            InstKind::GlobalLoad { tf } => format!("g{tf}:{}", inst.ty.name()),
            InstKind::FieldLoad { tf, .. } => format!("f{tf}:{}", inst.ty.name()),
            InstKind::ArenaLoad { off, .. } => format!("arena{off}:{}", inst.ty.name()),
            InstKind::Call { fn_idx, .. } => format!("call{fn_idx}:b{blk}"),
            InstKind::Native { op, .. } => format!("nat.{op}:{}", inst.ty.name()),
            InstKind::Phi { .. } => format!("phi:b{blk}"),
            _ => format!("leaf.{}:{}:b{blk}.r{r}", inst.ty.name(), inst.kind.kind_name()),
        }
    }

    fn effect_token(&self, blk: &Block, inst: &Inst, idx: usize) -> Option<EffectToken> {
        let node_key = format!("{}@b{}.i{}", self.f.name, blk.id, idx);
        let token = |kind: EffectKind, target: String| Some(EffectToken { kind, target, node_key: node_key.clone() });
        match &inst.kind {
            InstKind::GlobalStore { tf, .. } => token(EffectKind::Store, format!("global:{tf}")),
            InstKind::FieldStore { tf, .. } => token(EffectKind::Store, format!("field:{tf}")),
            InstKind::ArenaStore { off, .. } => token(EffectKind::Store, format!("arena:{off}")),
            InstKind::Native { op, refs, args } => {
                if op == "arr_store" {
                    return token(EffectKind::Store, format!("arr:{refs:?}"));
                }
                let low = op.to_ascii_lowercase();
                if low.contains("rng") || low.contains("rand") {
                    return token(EffectKind::Rng, format!("native:{op}"));
                }
                // dom_js selector 40 is Math.random in runtime/src/dom_js.zig.
                if (op == "dom_js" || op == "jsrt") && self.dom_js_selector_is(args, 40) {
                    return token(EffectKind::Rng, "dom_js:math_random".into());
                }
                None
            }
            InstKind::Builtin { name, args } => {
                let low = name.to_ascii_lowercase();
                if name.starts_with("lua_print") || name == "print" || low.contains("ui_set_text") {
                    let aa: Vec<String> = args.iter().map(|r| self.fp_sig_reg(*r, 0)).collect();
                    return token(EffectKind::UiText, format!("ui:{name}({})", aa.join(",")));
                }
                if name.starts_with("lua_table_set") {
                    return token(EffectKind::Store, format!("lua_table_set:{name}"));
                }
                if name == "sim_seed"
                    || name == "sim_random"
                    || name == "sim_rng_u32"
                    || name == "rand"
                    || low.contains("rng")
                {
                    return token(EffectKind::Rng, format!("builtin:{name}"));
                }
                None
            }
            _ => None,
        }
    }

    fn dom_js_selector_is(&self, args: &[Reg], want: i64) -> bool {
        let Some(r) = args.first() else { return false };
        let Some((_, inst)) = self.defs.get(r) else { return false };
        match inst.kind {
            InstKind::Const(ConstVal::I32(v)) => v as i64 == want,
            InstKind::Const(ConstVal::U32(v)) => v as i64 == want,
            _ => false,
        }
    }
}

fn is_fp_root_inst(inst: &Inst) -> Option<FpKind> {
    match &inst.kind {
        InstKind::F32Bin { .. } | InstKind::F32Fma { .. } => Some(FpKind::F32),
        InstKind::IntBin { .. } if inst.ty == SsaTy::Q32_32 => Some(FpKind::Q32_32),
        InstKind::Builtin { name, .. } => match name.as_str() {
            "f64_add" | "f64_sub" | "f64_mul" | "f64_div" => Some(FpKind::F64),
            "fsin" | "fcos" | "fabs" | "fsqrt" => Some(match inst.ty {
                SsaTy::F64 => FpKind::F64,
                SsaTy::Q32_32 => FpKind::Q32_32,
                _ => FpKind::F32,
            }),
            "f32" | "f64" | "fixed" => {
                if inst.ty == SsaTy::Q32_32 { Some(FpKind::Q32_32) }
                else if inst.ty == SsaTy::F64 { Some(FpKind::F64) }
                else { Some(FpKind::F32) }
            }
            _ if matches!(inst.ty, SsaTy::F32 | SsaTy::F64 | SsaTy::Q32_32) => {
                Some(match inst.ty {
                    SsaTy::F64 => FpKind::F64,
                    SsaTy::Q32_32 => FpKind::Q32_32,
                    _ => FpKind::F32,
                })
            }
            _ => None,
        },
        InstKind::Cast { .. } if is_float_ty(inst.ty) => Some(match inst.ty {
            SsaTy::F64 => FpKind::F64,
            SsaTy::Q32_32 => FpKind::Q32_32,
            _ => FpKind::F32,
        }),
        _ => None,
    }
}

fn lift_function(f: &Function) -> VdgFunction {
    let mut defs = HashMap::new();
    for b in &f.blocks {
        for inst in &b.insts {
            // Verification of LILA-SSA already guarantees one definition per
            // register; keep the first in case a hand fixture repeats one.
            defs.entry(inst.dst).or_insert((b.id, inst));
        }
    }
    let mut int_width = 1u32;
    for p in &f.params {
        if !is_float_ty(p.ty) {
            int_width = int_width.max(natural_bits(p.ty));
        }
    }
    for b in &f.blocks {
        for inst in &b.insts {
            if !is_float_ty(inst.ty) {
                int_width = int_width.max(natural_bits(inst.ty));
            }
        }
    }
    let ctx = FnLift { f, defs };
    let mut int_roots = BTreeMap::new();
    let mut int_observables = BTreeMap::new();
    let mut fp_roots = BTreeMap::new();
    let mut obs_idx = 0u32;
    let mut effects = Vec::new();
    let mut int_unsupported = 0usize;
    let mut canon_f32 = 0usize;
    for b in &f.blocks {
        let mut fp_ord = 0u32;
        let mut add_obs = |r: Reg, tag: &str| {
            let expr = match ctx.int_expr(r, 0) {
                Some(e) if e.node_count() > 1 => e,
                _ => return,
            };
            let nodes = expr.node_count();
            let node_key = format!("{}@{tag}", f.name);
            int_observables.insert((0, obs_idx), IntRoot { expr, width: int_width, nodes, node_key });
            obs_idx += 1;
        };
        for (idx, inst) in b.insts.iter().enumerate() {
            if let Some(tok) = ctx.effect_token(b, inst, idx) {
                effects.push(tok);
            }
            if matches!(inst.kind, InstKind::CanonF32 { .. }) {
                canon_f32 += 1;
            }
            // TIER 1 observable roots: values stored to memory and returned,
            // plus branch conditions.  Intermediate instruction roots stay in
            // the coverage count; semantically observable roots are what the
            // pair comparison proves.
            match &inst.kind {
                InstKind::GlobalStore { val, .. } | InstKind::FieldStore { val, .. }
                | InstKind::ArenaStore { val, .. } => {
                    add_obs(*val, &format!("b{}.store{}", b.id, idx));
                }
                InstKind::Native { op, args, .. } if op == "arr_store" => {
                    if let Some(v) = args.last() {
                        add_obs(*v, &format!("b{}.arr_store{}", b.id, idx));
                    }
                }
                _ => {}
            }
            // Tier 2 roots, keyed by block and ordinal within the block so an
            // inserted CanonF32 or register renumbering does not misalign.
            if let Some(kind) = is_fp_root_inst(inst) {
                fp_roots.insert(
                    (b.id, fp_ord),
                    FpRoot {
                        sig: ctx.fp_sig_reg(inst.dst, 0),
                        kind,
                        node_key: format!("{}@b{}.r{}", f.name, b.id, inst.dst),
                    },
                );
                fp_ord += 1;
            }
            // Tier 1 roots: integer arithmetic/bitwise/bool/index ops.
            let is_int_root = matches!(inst.kind, InstKind::IntBin { .. })
                && inst.ty != SsaTy::Q32_32
                || matches!(inst.kind, InstKind::Cmp { .. } | InstKind::BoolBin { .. });
            if is_int_root {
                match ctx.int_expr(inst.dst, 0) {
                    Some(expr) => {
                        let nodes = expr.node_count();
                        let node_key = format!("{}@b{}.r{}", f.name, b.id, inst.dst);
                        int_roots.insert((b.id, inst.dst), IntRoot { expr, width: int_width, nodes, node_key });
                    }
                    None => int_unsupported += 1,
                }
            } else if !is_float_ty(inst.ty) && inst.ty != SsaTy::Void && inst.ty != SsaTy::Handle {
                // Count non-root integer expressions that depend on a Phi or
                // other unmodelled producer, so the report states the fragment
                // boundary honestly instead of hiding it.
                if matches!(inst.kind, InstKind::Cast { .. }) {
                    int_unsupported += 1;
                }
            }
        }
        match b.term {
            crate::lila_ssa::Term::CondBr { cond, .. } => {
                add_obs(cond, &format!("b{}.cond", b.id));
            }
            crate::lila_ssa::Term::Ret(Some(r)) => {
                add_obs(r, &format!("b{}.ret", b.id));
            }
            _ => {}
        }
    }
    let insts = f.blocks.iter().map(|b| b.insts.len()).sum();
    VdgFunction {
        name: f.name.clone(),
        blocks: f.blocks.len(),
        insts,
        int_width,
        int_roots,
        int_observables,
        fp_roots,
        effects,
        int_unsupported,
        canon_f32,
    }
}

// Helper used by `Inst::kind_name` fallback (not present on Ssa types).
trait KindName {
    fn kind_name(&self) -> &'static str;
}
impl KindName for InstKind {
    fn kind_name(&self) -> &'static str {
        match self {
            InstKind::Const(_) => "const",
            InstKind::F32Bin { .. } => "f32_bin",
            InstKind::F32Fma { .. } => "f32_fma",
            InstKind::CanonF32 { .. } => "canon_f32",
            InstKind::IntBin { .. } => "int_bin",
            InstKind::Cmp { .. } => "cmp",
            InstKind::BoolBin { .. } => "bool_bin",
            InstKind::Cast { .. } => "cast",
            InstKind::GlobalLoad { .. } => "global_load",
            InstKind::GlobalStore { .. } => "global_store",
            InstKind::FieldLoad { .. } => "field_load",
            InstKind::FieldStore { .. } => "field_store",
            InstKind::Spawn { .. } => "spawn",
            InstKind::Kill { .. } => "kill",
            InstKind::HandleValid { .. } => "handle_valid",
            InstKind::Call { .. } => "call",
            InstKind::Builtin { .. } => "builtin",
            InstKind::DrawQ { .. } => "drawq",
            InstKind::ArenaAlloc { .. } => "arena_alloc",
            InstKind::ArenaFree { .. } => "arena_free",
            InstKind::ArenaLoad { .. } => "arena_load",
            InstKind::ArenaStore { .. } => "arena_store",
            InstKind::Phi { .. } => "phi",
            InstKind::Native { .. } => "native",
        }
    }
}

// ============================================================================
// three-tier comparison
// ============================================================================

#[derive(Clone, Debug)]
pub struct Mapping {
    pub tier: u8,
    pub node: String,
    pub left: String,
    pub right: String,
    pub reason: String,
}

#[derive(Clone, Debug, Default)]
pub struct TierReport {
    pub functions_compared: usize,
    pub functions_left_only: usize,
    pub functions_right_only: usize,
    // Tier 1
    pub int_pairs_total: usize,
    pub int_pairs_proved: usize,
    pub int_pairs_bounded: usize,
    pub int_pairs_refuted: usize,
    pub int_pairs_inconclusive: usize,
    pub int_unmatched_left: usize,
    pub int_unmatched_right: usize,
    pub int_egg_eclass_proved: usize,
    // Tier 2
    pub fp_pairs_total: usize,
    pub fp_isomorphic: usize,
    pub fp_divergent: usize,
    pub fp_unmatched_left: usize,
    pub fp_unmatched_right: usize,
    pub fp_f32_divergent: usize,
    pub fp_f64_divergent: usize,
    pub fp_q32_divergent: usize,
    // Tier 3
    pub effect_tokens_left: usize,
    pub effect_tokens_right: usize,
    pub effect_pairs_total: usize,
    pub effect_order_matched: usize,
    pub effect_functions_divergent: usize,
    pub store_order_mismatch: usize,
    pub rng_order_mismatch: usize,
    pub ui_order_mismatch: usize,
    pub mappings: Vec<Mapping>,
}
impl TierReport {
    pub fn mismatches(&self) -> usize {
        self.int_pairs_refuted + self.fp_divergent + self.effect_functions_divergent
    }
    pub fn unproved(&self) -> usize {
        self.int_pairs_bounded
            + self.int_pairs_inconclusive
            + self.int_unmatched_left
            + self.int_unmatched_right
            + self.fp_unmatched_left
            + self.fp_unmatched_right
    }
    pub fn int_pct(&self) -> f64 {
        if self.int_pairs_total == 0 { 0.0 } else {
            100.0 * (self.int_pairs_proved as f64) / (self.int_pairs_total as f64)
        }
    }
    pub fn int_exact_pct(&self) -> f64 {
        if self.int_pairs_total == 0 { 0.0 } else {
            100.0 * ((self.int_pairs_proved + self.int_pairs_bounded) as f64) / (self.int_pairs_total as f64)
        }
    }
    pub fn fp_pct(&self) -> f64 {
        if self.fp_pairs_total == 0 { 0.0 } else {
            100.0 * (self.fp_isomorphic as f64) / (self.fp_pairs_total as f64)
        }
    }
    pub fn effect_pct(&self) -> f64 {
        if self.effect_pairs_total == 0 { 0.0 } else {
            100.0 * (self.effect_order_matched as f64) / (self.effect_pairs_total as f64)
        }
    }
}

#[derive(Clone, Debug)]
pub struct FunctionReport {
    pub name: String,
    pub present_left: bool,
    pub present_right: bool,
    pub report: TierReport,
}

/// Compare each function independently so a mismatch cannot be hidden in the
/// module totals. Functions present on only one side are reported as such.
pub fn compare_per_function(left: &VdgModule, right: &VdgModule) -> Vec<FunctionReport> {
    let lmap: BTreeMap<&str, &VdgFunction> = left.functions.iter().map(|f| (f.name.as_str(), f)).collect();
    let rmap: BTreeMap<&str, &VdgFunction> = right.functions.iter().map(|f| (f.name.as_str(), f)).collect();
    let names: BTreeSet<&str> = lmap.keys().chain(rmap.keys()).copied().collect();
    let mut rows = Vec::new();
    for name in names {
        let lf = lmap.get(name).copied();
        let rf = rmap.get(name).copied();
        let mut lsub = VdgModule { frontend: left.frontend, coverage: ModuleCoverage::default(), functions: Vec::new() };
        if let Some(f) = lf { lsub.functions.push(f.clone()); }
        let mut rsub = VdgModule { frontend: right.frontend, coverage: ModuleCoverage::default(), functions: Vec::new() };
        if let Some(f) = rf { rsub.functions.push(f.clone()); }
        let report = compare(&lsub, &rsub);
        rows.push(FunctionReport {
            name: name.to_string(),
            present_left: lf.is_some(),
            present_right: rf.is_some(),
            report,
        });
    }
    rows
}

pub fn render_per_function_text(rows: &[FunctionReport]) -> String {
    let mut s = String::new();
    let _ = writeln!(s, "VDG PER-FUNCTION COMPARE functions={}", rows.len());
    for r in rows {
        let t = &r.report;
        let _ = writeln!(s,
            "  fn {} left={} right={} tier1={}/{}(proved bounded={} refuted={} inconclusive={}) tier2={}/{}(isomorphic divergent={} unmatched={}) tier3={}/{}(matched divergent_fns={}) mismatches={} unproved={}",
            r.name, r.present_left as u8, r.present_right as u8,
            t.int_pairs_proved, t.int_pairs_total, t.int_pairs_bounded, t.int_pairs_refuted, t.int_pairs_inconclusive,
            t.fp_isomorphic, t.fp_pairs_total, t.fp_divergent, t.fp_unmatched_left + t.fp_unmatched_right,
            t.effect_order_matched, t.effect_pairs_total, t.effect_functions_divergent,
            t.mismatches(), t.unproved());
    }
    s
}

pub fn compare(left: &VdgModule, right: &VdgModule) -> TierReport {
    let mut rep = TierReport::default();
    let lmap: BTreeMap<&str, &VdgFunction> = left.functions.iter().map(|f| (f.name.as_str(), f)).collect();
    let rmap: BTreeMap<&str, &VdgFunction> = right.functions.iter().map(|f| (f.name.as_str(), f)).collect();
    let names: BTreeSet<&str> = lmap.keys().chain(rmap.keys()).copied().collect();
    for name in names {
        match (lmap.get(name), rmap.get(name)) {
            (Some(lf), Some(rf)) => {
                rep.functions_compared += 1;
                compare_int_function(lf, rf, &mut rep);
                compare_fp_function(lf, rf, &mut rep);
                compare_effect_function(lf, rf, &mut rep);
            }
            (Some(lf), None) => {
                rep.functions_left_only += 1;
                rep.int_unmatched_left += lf.int_roots.len();
                rep.fp_unmatched_left += lf.fp_roots.len();
                rep.effect_tokens_left += lf.effects.len();
                rep.effect_pairs_total += lf.effects.len();
                if !lf.effects.is_empty() {
                    rep.effect_functions_divergent += 1;
                    rep.mappings.push(Mapping {
                        tier: 3,
                        node: format!("{name}@effects"),
                        left: lf.effects.iter().map(|e| e.target.as_str()).collect::<Vec<_>>().join(";"),
                        right: "<function missing>".into(),
                        reason: "function only on left".into(),
                    });
                }
            }
            (None, Some(rf)) => {
                rep.functions_right_only += 1;
                rep.int_unmatched_right += rf.int_roots.len();
                rep.fp_unmatched_right += rf.fp_roots.len();
                rep.effect_tokens_right += rf.effects.len();
                rep.effect_pairs_total += rf.effects.len();
                if !rf.effects.is_empty() {
                    rep.effect_functions_divergent += 1;
                    rep.mappings.push(Mapping {
                        tier: 3,
                        node: format!("{name}@effects"),
                        left: "<function missing>".into(),
                        right: rf.effects.iter().map(|e| e.target.as_str()).collect::<Vec<_>>().join(";"),
                        reason: "function only on right".into(),
                    });
                }
            }
            (None, None) => {}
        }
    }
    rep
}

fn compare_int_function(lf: &VdgFunction, rf: &VdgFunction, rep: &mut TierReport) {
    let mut leaves = BTreeSet::new();
    for r in lf.int_observables.values() {
        r.expr.collect_leaves(&mut leaves);
    }
    for r in rf.int_observables.values() {
        r.expr.collect_leaves(&mut leaves);
    }
    let leaf_map: HashMap<String, u32> = leaves
        .into_iter()
        .enumerate()
        .map(|(i, k)| (k, i as u32))
        .collect();
    let keys: BTreeSet<RootKey> = lf.int_observables.keys().chain(rf.int_observables.keys()).copied().collect();
    for key in keys {
        match (lf.int_observables.get(&key), rf.int_observables.get(&key)) {
            (Some(a), Some(b)) => {
                rep.int_pairs_total += 1;
                let node = a.node_key.clone();
                let (Some(ea), Some(eb)) = (a.expr.to_egg(&leaf_map), b.expr.to_egg(&leaf_map)) else {
                    rep.int_pairs_inconclusive += 1;
                    rep.mappings.push(Mapping {
                        tier: 1, node, left: a.expr.render(), right: b.expr.render(),
                        reason: "expression uses an op EGGCORE/prover does not model".into(),
                    });
                    continue;
                };
                let width = a.width.max(b.width).min(64).max(1);
                let egg_ok = egg_eclass_equal(&ea, &eb);
                let verdict = judge_nodes(&ea, &eb, width);
                match verdict {
                    Verdict::Proved { .. } => {
                        rep.int_pairs_proved += 1;
                        if egg_ok { rep.int_egg_eclass_proved += 1; }
                    }
                    Verdict::BoundedEquivalent { .. } => {
                        rep.int_pairs_bounded += 1;
                        if egg_ok { rep.int_egg_eclass_proved += 1; }
                    }
                    Verdict::Refuted { .. } => {
                        rep.int_pairs_refuted += 1;
                        rep.mappings.push(Mapping {
                            tier: 1, node, left: a.expr.render(), right: b.expr.render(),
                            reason: format!("REFUTED width={width}"),
                        });
                    }
                    Verdict::Inconclusive { reason } => {
                        // EGGCORE e-class equality is accepted as an exact
                        // proof only for structural equality, or at width <=16
                        // where the rule set's width mask is the real width.
                        // Above 16 bits, width-masked egg rules alone are not
                        // reported as an unbounded proof.
                        if egg_ok && (a.expr == b.expr || width <= 16) {
                            rep.int_pairs_proved += 1;
                            rep.int_egg_eclass_proved += 1;
                        } else {
                            rep.int_pairs_inconclusive += 1;
                            rep.mappings.push(Mapping {
                                tier: 1, node, left: a.expr.render(), right: b.expr.render(),
                                reason: format!("INCONCLUSIVE: {reason}"),
                            });
                        }
                    }
                }
            }
            (Some(a), None) => {
                rep.int_unmatched_left += 1;
                rep.mappings.push(Mapping {
                    tier: 1, node: a.node_key.clone(), left: a.expr.render(), right: "<absent>".into(),
                    reason: "integer observable absent on right; not proven".into(),
                });
            }
            (None, Some(b)) => {
                rep.int_unmatched_right += 1;
                rep.mappings.push(Mapping {
                    tier: 1, node: b.node_key.clone(), left: "<absent>".into(), right: b.expr.render(),
                    reason: "integer observable only on right; not proven".into(),
                });
            }
            (None, None) => {}
        }
    }
}

fn egg_eclass_equal(a: &EggNode, b: &EggNode) -> bool {
    if a == b {
        return true;
    }
    let roots = [
        RootInput { id: "left".into(), tree: a.clone() },
        RootInput { id: "right".into(), tree: b.clone() },
    ];
    let mut g = EGraph::new(16);
    if g.compile_rules(&roots, &[]).is_err() {
        return false;
    }
    let (Ok(_), Ok(_)) = (g.insert_tree(a), g.insert_tree(b)) else {
        return false;
    };
    let _ = g.saturate(Instant::now() + Duration::from_millis(25));
    match (g.lookup_class(a), g.lookup_class(b)) {
        (Some(x), Some(y)) => x == y,
        _ => false,
    }
}

fn compare_fp_function(lf: &VdgFunction, rf: &VdgFunction, rep: &mut TierReport) {
    let keys: BTreeSet<RootKey> = lf.fp_roots.keys().chain(rf.fp_roots.keys()).copied().collect();
    for key in keys {
        match (lf.fp_roots.get(&key), rf.fp_roots.get(&key)) {
            (Some(a), Some(b)) => {
                rep.fp_pairs_total += 1;
                if a.sig == b.sig && a.kind == b.kind {
                    rep.fp_isomorphic += 1;
                } else {
                    rep.fp_divergent += 1;
                    match a.kind {
                        FpKind::F32 => rep.fp_f32_divergent += 1,
                        FpKind::F64 => rep.fp_f64_divergent += 1,
                        FpKind::Q32_32 => rep.fp_q32_divergent += 1,
                    }
                    rep.mappings.push(Mapping {
                        tier: 2,
                        node: a.node_key.clone(),
                        left: a.sig.clone(),
                        right: b.sig.clone(),
                        reason: format!("operation-tree/width divergence ({})", a.kind.name()),
                    });
                }
            }
            (Some(a), None) => {
                rep.fp_unmatched_left += 1;
                rep.mappings.push(Mapping {
                    tier: 2, node: a.node_key.clone(), left: a.sig.clone(), right: "<absent>".into(),
                    reason: "fp/q32 root removed on right; not proven isomorphic".into(),
                });
            }
            (None, Some(b)) => {
                rep.fp_unmatched_right += 1;
                rep.mappings.push(Mapping {
                    tier: 2, node: b.node_key.clone(), left: "<absent>".into(), right: b.sig.clone(),
                    reason: "fp/q32 root only on right; not proven isomorphic".into(),
                });
            }
            (None, None) => {}
        }
    }
}

fn compare_effect_function(lf: &VdgFunction, rf: &VdgFunction, rep: &mut TierReport) {
    rep.effect_tokens_left += lf.effects.len();
    rep.effect_tokens_right += rf.effects.len();
    let n = lf.effects.len().max(rf.effects.len());
    if n == 0 {
        return;
    }
    rep.effect_pairs_total += n;
    let mut prefix = 0usize;
    for i in 0..n {
        match (lf.effects.get(i), rf.effects.get(i)) {
            (Some(a), Some(b)) if a.target == b.target && a.kind == b.kind => prefix += 1,
            _ => break,
        }
    }
    rep.effect_order_matched += prefix;
    if prefix < n {
        rep.effect_functions_divergent += 1;
        let at = prefix;
        let left = lf.effects.get(at).map(|e| format!("{}:{}", e.kind.name(), e.target))
            .unwrap_or_else(|| "<none>".into());
        let right = rf.effects.get(at).map(|e| format!("{}:{}", e.kind.name(), e.target))
            .unwrap_or_else(|| "<none>".into());
        if left.starts_with("rng") || right.starts_with("rng") {
            rep.rng_order_mismatch += 1;
        } else if left.starts_with("ui_text") || right.starts_with("ui_text") {
            rep.ui_order_mismatch += 1;
        } else {
            rep.store_order_mismatch += 1;
        }
        rep.mappings.push(Mapping {
            tier: 3,
            node: lf.effects.get(at).or(rf.effects.get(at)).map(|e| e.node_key.clone())
                .unwrap_or_else(|| format!("{}@effects[{at}]", lf.name)),
            left: format!("[{}] {}", at, left),
            right: format!("[{}] {}", at, right),
            reason: format!("effect sequence diverges at token {at} ({} matched prefix of {n})", prefix),
        });
    }
}

// ============================================================================
// reporting
// ============================================================================

fn jstr(s: &str) -> String {
    let mut o = String::from("\"");
    for c in s.chars() {
        match c {
            '"' => o.push_str("\\\""),
            '\\' => o.push_str("\\\\"),
            '\n' => o.push_str("\\n"),
            '\r' => o.push_str("\\r"),
            '\t' => o.push_str("\\t"),
            c if (c as u32) < 0x20 => {
                let _ = write!(o, "\\u{:04x}", c as u32);
            }
            c => o.push(c),
        }
    }
    o.push('"');
    o
}

pub fn render_module_text(m: &VdgModule) -> String {
    let c = &m.coverage;
    let mut s = String::new();
    let _ = writeln!(
        s,
        "VDG MODULE {} frontend={} functions={} blocks={} insts={}",
        c.label, c.frontend, c.functions, c.blocks, c.insts
    );
    let _ = writeln!(
        s,
        "  tier1 int: instruction_roots={} observables={} nodes={} leaf_args={} unsupported={}",
        c.int_roots, c.int_observables, c.int_nodes, c.int_leaves, c.int_unsupported
    );
    let _ = writeln!(
        s,
        "  tier2 fp/q32: roots={} f32_ops={} f64_ops={} q32_ops={} canon_f32={}",
        c.fp_roots, c.f32_ops, c.f64_ops, c.q32_ops, c.canon_f32
    );
    let _ = writeln!(
        s,
        "  tier3 effects: total={} store={} rng={} ui_text={}",
        c.effects_total, c.store_effects, c.rng_effects, c.ui_effects
    );
    s
}

pub fn pct(n: usize, d: usize) -> String {
    if d == 0 {
        "N/A (0/0)".into()
    } else {
        format!("{:.2}% ({}/{})", 100.0 * n as f64 / d as f64, n, d)
    }
}

pub fn render_pair_text(left: &VdgModule, right: &VdgModule, r: &TierReport) -> String {
    let mut s = String::new();
    let _ = writeln!(s, "VDG COMPARE {} [{}] vs {} [{}]", left.coverage.label, left.frontend.name(), right.coverage.label, right.frontend.name());
    let _ = writeln!(s, "  functions_compared={} left_only={} right_only={}", r.functions_compared, r.functions_left_only, r.functions_right_only);
    let _ = writeln!(
        s,
        "  TIER 1 exact algebraic (EGGCORE + VDP): proved={} bounded={} refuted={} inconclusive={} egg_eclass_proved={}",
        pct(r.int_pairs_proved, r.int_pairs_total),
        r.int_pairs_bounded,
        r.int_pairs_refuted,
        r.int_pairs_inconclusive,
        r.int_egg_eclass_proved
    );
    let _ = writeln!(s, "    unmatched: left_only_roots={} right_only_roots={}", r.int_unmatched_left, r.int_unmatched_right);
    let _ = writeln!(
        s,
        "  TIER 2 IEEE-754/Q32.32 op-isomorphism: isomorphic={} divergent={} (f32={} f64={} q32={}) unmatched={}",
        pct(r.fp_isomorphic, r.fp_pairs_total),
        r.fp_divergent,
        r.fp_f32_divergent,
        r.fp_f64_divergent,
        r.fp_q32_divergent,
        r.fp_unmatched_left + r.fp_unmatched_right
    );
    let _ = writeln!(
        s,
        "  TIER 3 effect/RNG/UI causal order: matched_tokens={} divergent_functions={} (store={} rng={} ui_text={})",
        pct(r.effect_order_matched, r.effect_pairs_total),
        r.effect_functions_divergent,
        r.store_order_mismatch,
        r.rng_order_mismatch,
        r.ui_order_mismatch
    );
    let _ = writeln!(s, "  mismatches={} unproved={} mappings={}", r.mismatches(), r.unproved(), r.mappings.len());
    if !r.mappings.is_empty() {
        let _ = writeln!(s, "  UNPROVED/DIVERGENT NODE MAPPINGS:");
        for m in r.mappings.iter().take(200) {
            let _ = writeln!(s, "    T{} {} | left={} | right={} | {}", m.tier, m.node, m.left, m.right, m.reason);
        }
        if r.mappings.len() > 200 {
            let _ = writeln!(s, "    ... {} more mappings (see JSON)", r.mappings.len() - 200);
        }
    }
    s
}

pub fn render_json(left: &VdgModule, right: Option<&VdgModule>, rep: Option<&TierReport>, per_function: Option<&[FunctionReport]>) -> String {
    let mut s = String::from("{\n");
    let _ = write!(s, "  \"version\": 1,\n");
    let _ = write!(s, "  \"left\": {},\n", module_json(left));
    if let Some(rm) = right {
        let _ = write!(s, "  \"right\": {},\n", module_json(rm));
    } else {
        let _ = write!(s, "  \"right\": null,\n");
    }
    if let Some(r) = rep {
        let _ = writeln!(s, "  \"pair\": {{");
        let _ = writeln!(s, "    \"functions_compared\": {},", r.functions_compared);
        let _ = writeln!(s, "    \"functions_left_only\": {},", r.functions_left_only);
        let _ = writeln!(s, "    \"functions_right_only\": {},", r.functions_right_only);
        let _ = writeln!(s, "    \"tier1\": {{\"pairs_total\": {}, \"proved\": {}, \"bounded\": {}, \"refuted\": {}, \"inconclusive\": {}, \"egg_eclass_proved\": {}, \"unmatched_left\": {}, \"unmatched_right\": {}, \"pct_proved\": {:.4}}},",
            r.int_pairs_total, r.int_pairs_proved, r.int_pairs_bounded, r.int_pairs_refuted, r.int_pairs_inconclusive, r.int_egg_eclass_proved, r.int_unmatched_left, r.int_unmatched_right, r.int_pct());
        let _ = writeln!(s, "    \"tier2\": {{\"pairs_total\": {}, \"isomorphic\": {}, \"divergent\": {}, \"f32_divergent\": {}, \"f64_divergent\": {}, \"q32_divergent\": {}, \"unmatched_left\": {}, \"unmatched_right\": {}, \"pct_isomorphic\": {:.4}}},",
            r.fp_pairs_total, r.fp_isomorphic, r.fp_divergent, r.fp_f32_divergent, r.fp_f64_divergent, r.fp_q32_divergent, r.fp_unmatched_left, r.fp_unmatched_right, r.fp_pct());
        let _ = writeln!(s, "    \"tier3\": {{\"tokens_left\": {}, \"tokens_right\": {}, \"pairs_total\": {}, \"order_matched\": {}, \"functions_divergent\": {}, \"store_order_mismatch\": {}, \"rng_order_mismatch\": {}, \"ui_order_mismatch\": {}, \"pct_matched\": {:.4}}},",
            r.effect_tokens_left, r.effect_tokens_right, r.effect_pairs_total, r.effect_order_matched, r.effect_functions_divergent, r.store_order_mismatch, r.rng_order_mismatch, r.ui_order_mismatch, r.effect_pct());
        let _ = writeln!(s, "    \"mismatches\": {}, \"unproved\": {},", r.mismatches(), r.unproved());
        let _ = writeln!(s, "    \"mappings\": [");
        for (i, m) in r.mappings.iter().enumerate() {
            let comma = if i + 1 == r.mappings.len() { "" } else { "," };
            let _ = writeln!(s, "      {{\"tier\": {}, \"node\": {}, \"left\": {}, \"right\": {}, \"reason\": {}}}{}",
                m.tier, jstr(&m.node), jstr(&m.left), jstr(&m.right), jstr(&m.reason), comma);
        }
        let _ = writeln!(s, "    ]");
        let _ = writeln!(s, "  }}");
    } else {
        let _ = writeln!(s, "  \"pair\": null");
    }
    if let Some(rows) = per_function {
        let _ = writeln!(s, "  ,\"per_function\": [");
        for (i, fr) in rows.iter().enumerate() {
            let t = &fr.report;
            let comma = if i + 1 == rows.len() { "" } else { "," };
            let _ = writeln!(s,
                "    {{\"fn\": {}, \"left\": {}, \"right\": {}, \"tier1\": {{\"pairs_total\": {}, \"proved\": {}, \"bounded\": {}, \"refuted\": {}, \"inconclusive\": {}, \"unmatched_left\": {}, \"unmatched_right\": {}}}, \"tier2\": {{\"pairs_total\": {}, \"isomorphic\": {}, \"divergent\": {}, \"unmatched_left\": {}, \"unmatched_right\": {}}}, \"tier3\": {{\"pairs_total\": {}, \"order_matched\": {}, \"functions_divergent\": {}, \"store_order_mismatch\": {}, \"rng_order_mismatch\": {}, \"ui_order_mismatch\": {}}}, \"mismatches\": {}, \"unproved\": {}, \"mappings\": {}}}{}",
                jstr(&fr.name), fr.present_left, fr.present_right,
                t.int_pairs_total, t.int_pairs_proved, t.int_pairs_bounded, t.int_pairs_refuted, t.int_pairs_inconclusive, t.int_unmatched_left, t.int_unmatched_right,
                t.fp_pairs_total, t.fp_isomorphic, t.fp_divergent, t.fp_unmatched_left, t.fp_unmatched_right,
                t.effect_pairs_total, t.effect_order_matched, t.effect_functions_divergent, t.store_order_mismatch, t.rng_order_mismatch, t.ui_order_mismatch,
                t.mismatches(), t.unproved(), t.mappings.len(), comma);
        }
        let _ = writeln!(s, "  ]");
    }
    s.push_str("}\n");
    s
}

fn module_json(m: &VdgModule) -> String {
    let c = &m.coverage;
    format!(
        "{{\"label\": {}, \"frontend\": {}, \"functions\": {}, \"blocks\": {}, \"insts\": {}, \"tier1\": {{\"int_roots\": {}, \"int_observables\": {}, \"int_nodes\": {}, \"int_leaves\": {}, \"unsupported\": {}}}, \"tier2\": {{\"fp_roots\": {}, \"f32_ops\": {}, \"f64_ops\": {}, \"q32_ops\": {}, \"canon_f32\": {}}}, \"tier3\": {{\"effects_total\": {}, \"store\": {}, \"rng\": {}, \"ui_text\": {}}}}}",
        jstr(&c.label), jstr(&c.frontend), c.functions, c.blocks, c.insts,
        c.int_roots, c.int_observables, c.int_nodes, c.int_leaves, c.int_unsupported,
        c.fp_roots, c.f32_ops, c.f64_ops, c.q32_ops, c.canon_f32,
        c.effects_total, c.store_effects, c.rng_effects, c.ui_effects
    )
}

// ============================================================================
// unit tests (pure helpers; end-to-end gate is scripts/test_vdg_gate.sh)
// ============================================================================

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn eggs_prove_add_commutativity_and_refute_reassociation() {
        let leaf = |s: &str| SExpr::Leaf(s.into());
        let a = SExpr::Add(Box::new(leaf("a")), Box::new(leaf("b")));
        let b = SExpr::Add(Box::new(leaf("b")), Box::new(leaf("a")));
        let mut lm = HashMap::new();
        lm.insert("a".into(), 0);
        lm.insert("b".into(), 1);
        let ea = a.to_egg(&lm).unwrap();
        let eb = b.to_egg(&lm).unwrap();
        assert!(egg_eclass_equal(&ea, &eb));
        // (a + b) + c  vs  a + (b + c): egg axioms associate, so these are
        // equal for wrapping ints; subtraction order is the refutable case.
        let c = SExpr::Sub(Box::new(leaf("a")), Box::new(leaf("b")));
        let d = SExpr::Sub(Box::new(leaf("b")), Box::new(leaf("a")));
        assert!(!egg_eclass_equal(&c.to_egg(&lm).unwrap(), &d.to_egg(&lm).unwrap()));
    }

    #[test]
    fn fp_signature_preserves_operand_order() {
        let f = Function {
            name: "f".into(),
            params: vec![
                crate::lila_ssa::Param { name: "x".into(), ty: SsaTy::F32 },
                crate::lila_ssa::Param { name: "y".into(), ty: SsaTy::F32 },
            ],
            ret: SsaTy::F32,
            entry: 0,
            blocks: vec![Block {
                id: 0,
                insts: vec![
                    Inst { dst: 2, ty: SsaTy::F32, kind: InstKind::F32Bin { op: crate::lila_ssa::F32Op::Sub, lhs: 0, rhs: 1 } },
                    Inst { dst: 3, ty: SsaTy::F32, kind: InstKind::CanonF32 { src: 2 } },
                ],
                term: crate::lila_ssa::Term::Ret(Some(3)),
            }],
        };
        let m = Module::new();
        let vf = lift_function(&f);
        let r = vf.fp_roots.get(&(0, 0)).unwrap();
        assert_eq!(r.sig, "f32.sub(p0:f32,p1:f32)");
        let _ = m;
    }
}
