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
use omniopt_egg::job::{LearnedRule, Node as EggNode, RootInput};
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

/// E10.1 — domain of an integer/bool/float root.  Only `Int` and `Bool` may
/// enter the e-graph; `F32`, `F64` and saturating Q24.8 are rejected by a
/// code-level guard before any rule can run.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum EgDomain {
    Int,
    Bool,
    Float32,
    Float64,
    Q24_8,
}
impl EgDomain {
    pub fn name(self) -> &'static str {
        match self {
            EgDomain::Int => "int",
            EgDomain::Bool => "bool",
            EgDomain::Float32 => "f32",
            EgDomain::Float64 => "f64",
            EgDomain::Q24_8 => "q24_8",
        }
    }
    pub fn algebraic_allowed(self) -> bool {
        matches!(self, EgDomain::Int | EgDomain::Bool)
    }
}

#[derive(Clone, Debug)]
pub struct IntRoot {
    pub expr: SExpr,
    pub width: u32,
    pub nodes: usize,
    pub node_key: String,
    pub domain: EgDomain,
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
    pub int_observables: BTreeMap<String, IntRoot>,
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
        functions.push(lift_function_in(module, f));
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

fn domain_of_ty(t: SsaTy) -> EgDomain {
    match t {
        SsaTy::Bool => EgDomain::Bool,
        SsaTy::F32 => EgDomain::Float32,
        SsaTy::F64 => EgDomain::Float64,
        SsaTy::Q32_32 => EgDomain::Q24_8,
        _ => EgDomain::Int,
    }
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
    module: Option<&'a Module>,
    defs: HashMap<Reg, (u32, &'a Inst)>,
}

impl<'a> FnLift<'a> {
    fn reg_ty(&self, r: Reg) -> Option<SsaTy> {
        if (r as usize) < self.f.params.len() {
            return Some(self.f.params[r as usize].ty);
        }
        self.defs.get(&r).map(|(_, i)| i.ty)
    }

    fn leaf_for_reg(&self, r: Reg, _blk: u32) -> Option<String> {
        if (r as usize) < self.f.params.len() {
            return Some(format!("p{r}"));
        }
        let (_b, inst) = self.defs.get(&r)?;
        Some(match &inst.kind {
            InstKind::GlobalLoad { tf } => format!("g{tf}:{}", inst.ty.name()),
            InstKind::FieldLoad { tf, .. } => format!("f{tf}:{}", inst.ty.name()),
            InstKind::ArenaLoad { off, .. } => format!("arena{off}:{}", inst.ty.name()),
            InstKind::Call { fn_idx, .. } => {
                let callee = self
                    .module
                    .and_then(|m| m.functions.get(*fn_idx as usize))
                    .map(|f| f.name.as_str())
                    .map(|n| n.to_string())
                    .unwrap_or_else(|| format!("fn#{fn_idx}"));
                format!("call:{callee}:r{r}")
            }
            InstKind::Builtin { name, .. } => format!("bi:{name}:r{r}"),
            InstKind::Native { op, .. } => format!("nat:{op}:{}:r{r}", inst.ty.name()),
            InstKind::Phi { .. } => format!("phi:r{r}"),
            InstKind::Const(_) => format!("const:r{r}"),
            _ => format!("leaf:{}:r{r}", inst.ty.name()),
        })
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
            InstKind::IntBin { op, lhs, rhs } if !is_float_ty(inst.ty) => {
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

/// E10.2b — stable branch-condition origin identity.  A branch condition is
/// identified by the SSA register that defines the condition expression and
/// by the observable origins of the two continuations it guards.  Block ids,
/// block names and observable order are deliberately not part of this key, so
/// dead-block removal and branch folding cannot drift it.  Continuation
/// anchors look only at source-definition registers and follow unconditional
/// edges, never at the numeric block id.
fn block_origin_anchor(f: &Function, bid: u32, depth: u32) -> String {
    if depth > 16 {
        return "cycle".into();
    }
    let Some(b) = f.blocks.iter().find(|b| b.id == bid) else {
        return "missing".into();
    };
    for inst in &b.insts {
        match &inst.kind {
            InstKind::GlobalStore { .. }
            | InstKind::FieldStore { .. }
            | InstKind::ArenaStore { .. } => return format!("store:r{}", inst.dst),
            InstKind::Native { op, .. } if op == "arr_store" => {
                return format!("arr_store:r{}", inst.dst);
            }
            _ => {}
        }
    }
    match &b.term {
        crate::lila_ssa::Term::CondBr { cond, .. } => format!("cond:r{cond}"),
        crate::lila_ssa::Term::Ret(Some(r)) => format!("ret:r{r}"),
        crate::lila_ssa::Term::Ret(None) => "ret:void".into(),
        crate::lila_ssa::Term::Br(t) => block_origin_anchor(f, *t, depth + 1),
    }
}

fn cond_observable_origin(f: &Function, cond: Reg, then_bb: u32, else_bb: u32) -> String {
    let then_a = block_origin_anchor(f, then_bb, 0);
    let else_a = block_origin_anchor(f, else_bb, 0);
    format!("cond:{}:r{}:then={}:else={}", f.name, cond, then_a, else_a)
}

fn lift_function(f: &Function) -> VdgFunction {
    lift_function_with_module(None, f)
}

fn lift_function_in(module: &Module, f: &Function) -> VdgFunction {
    lift_function_with_module(Some(module), f)
}

fn lift_function_with_module(module: Option<&Module>, f: &Function) -> VdgFunction {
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
    let ctx = FnLift { f, module, defs };
    let mut int_roots = BTreeMap::new();
    let mut int_observables = BTreeMap::new();
    let mut fp_roots = BTreeMap::new();
    let mut effects = Vec::new();
    let mut int_unsupported = 0usize;
    let mut canon_f32 = 0usize;
    let mut obs_ord = 0u32;
    for b in &f.blocks {
        let mut fp_ord = 0u32;
        let mut add_obs = |r: Reg, is_branch: bool, origin: String, node_key: String| {
            let domain = ctx.reg_ty(r).map(domain_of_ty).unwrap_or(EgDomain::Int);
            let expr = match ctx.int_expr(r, 0) {
                Some(e) if e.node_count() > 1 => e,
                _ => return,
            };
            let nodes = expr.node_count();
            let key = if is_branch {
                origin
            } else {
                let k = format!("ord#{}", obs_ord);
                obs_ord += 1;
                k
            };
            int_observables.insert(key, IntRoot { expr, width: int_width, nodes, node_key, domain });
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
                    add_obs(*val, false, String::new(), format!("{}@b{}.store{}", f.name, b.id, idx));
                }
                InstKind::Native { op, args, .. } if op == "arr_store" => {
                    if let Some(v) = args.last() {
                        add_obs(*v, false, String::new(), format!("{}@b{}.arr_store{}", f.name, b.id, idx));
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
                        int_roots.insert((b.id, inst.dst), IntRoot { expr, width: int_width, nodes, node_key, domain: domain_of_ty(inst.ty) });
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
        match &b.term {
            crate::lila_ssa::Term::CondBr { cond, then_bb, else_bb } => {
                let origin = cond_observable_origin(f, *cond, *then_bb, *else_bb);
                let node_key = format!("{}@cond:{}", f.name, origin.trim_start_matches(&format!("cond:{}:", f.name)));
                add_obs(*cond, true, origin, node_key);
            }
            crate::lila_ssa::Term::Ret(Some(r)) => {
                add_obs(*r, false, String::new(), format!("{}@b{}.ret", f.name, b.id));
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

/// E10.1 — hard caps for the Tier-1 e-graph saturation.  Every cap is
/// checked by `saturate_bounded`; a trip marks the observable capped and
/// never egraph-proved.
#[derive(Clone, Copy, Debug)]
pub struct EgCaps {
    pub max_iters: u32,
    pub max_nodes: usize,
    pub observable_ms: u64,
    pub module_ms: u64,
}
pub const EGRAPH_CAPS: EgCaps = EgCaps {
    max_iters: 6,
    max_nodes: 512,
    observable_ms: 10,
    module_ms: 5000,
};

#[derive(Clone, Debug)]
pub struct EgRootProof {
    pub node: String,
    pub rules_applied: u64,
    pub iterations: u32,
}

#[derive(Clone, Debug)]
pub enum EgOutcome {
    Proved { rules_applied: u64, iterations: u32 },
    Capped { reason: String },
    NotProved,
    Rejected { reason: String },
    Unsupported { reason: String },
}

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
    // E10.1 Tier 1 prover split (additive fields; existing counters keep shape)
    pub int_egraph_proved: usize,
    pub int_egraph_capped: usize,
    pub int_vdp_proved: usize,
    pub int_vdp_bounded: usize,
    pub egraph_root_rules: Vec<EgRootProof>,
    /// Root node keys whose Tier-1 observable was PROVED (egraph or VDP).
    /// Used by E10.2 to require PROVED after a repair; never guessed.
    pub int_proved_nodes: BTreeSet<String>,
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
                let module_deadline =
                    Instant::now() + Duration::from_millis(EGRAPH_CAPS.module_ms);
                compare_int_function(lf, rf, &mut rep, module_deadline);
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

// ============================================================================
// Slice E10.2 — static auto-repair loop (revert implicated functions to E2
// verbatim SSA, then re-lift and re-verify from scratch)
// ============================================================================

pub const MAX_AUTO_REPAIR_PASSES: usize = 3;

#[derive(Clone, Debug)]
pub struct AutoRepair {
    pub name: String,
    pub root: String,
    pub tier: String,
    pub reason: String,
    pub pass: u32,
}

#[derive(Clone, Debug)]
pub struct AutoRepairOutcome {
    pub repairs: Vec<AutoRepair>,
    pub report: TierReport,
}

fn root_owner(root: &str) -> &str {
    root.split_once('@').map(|(f, _)| f).unwrap_or(root)
}

/// E10.2 repair loop. `pre` is the verbatim unoptimized SSA (the E2
/// pre-optimization module) and `post` is the candidate lowering. Each pass
/// takes the first Tier-1 REFUTED observable in deterministic order, reverts
/// only the function that owns that root to the verbatim `pre` function, and
/// then lifts/compares the whole module again from scratch. Hard cap: at most
/// `max_passes` (3 in production) reverts; pass numbers start at 1. A repaired
/// root must be PROVED in the final comparison; a surviving REFUTED root fails
/// with its node key and witness reason named.
pub fn auto_repair_modules(
    pre: &Module,
    post: &mut Module,
    max_passes: usize,
) -> Result<AutoRepairOutcome, String> {
    let mut repairs: Vec<AutoRepair> = Vec::new();
    let mut pass = 0usize;
    loop {
        let left = lift_module(Frontend::Unknown, "verbatim", pre);
        let right = lift_module(Frontend::Unknown, "candidate", post);
        let rep = compare(&left, &right);
        let refuted: Vec<&Mapping> = rep
            .mappings
            .iter()
            .filter(|m| m.tier == 1 && m.reason.contains("REFUTED"))
            .collect();
        if refuted.is_empty() {
            for a in &repairs {
                if !rep.int_proved_nodes.contains(&a.root) {
                    return Err(format!(
                        "E10.2 auto-repair re-verification failed: '{}' root {} is not PROVED after repair",
                        a.name, a.root
                    ));
                }
            }
            return Ok(AutoRepairOutcome { repairs, report: rep });
        }
        if pass >= max_passes {
            let mut msg = String::new();
            for a in &repairs {
                msg.push_str(&format!(
                    "[auto-healed] reverted '{}' to verbatim SSA after {} witness at {}\n",
                    a.name, a.tier, a.root
                ));
            }
            msg.push_str(&format!(
                "E10.2 auto-repair failed after {} passes: {} refuted observable(s) survive:",
                max_passes, refuted.len()
            ));
            for m in &refuted {
                msg.push_str(&format!(" {} -> {};", m.node, m.reason));
            }
            return Err(msg);
        }
        pass += 1;
        let m = refuted[0];
        let fname = root_owner(&m.node).to_string();
        let root = m.node.clone();
        let reason = m.reason.clone();
        let no_op = std::env::var("LILA_E10_2_SABOTAGE").as_deref() == Ok("no-revert");
        let restored = if no_op {
            println!(
                "E10.2 SABOTAGE landed: skipped verbatim revert for '{}' at {}",
                fname, root
            );
            true
        } else {
            super::equiv::restore_verbatim(pre, post, &fname)
        };
        if !restored {
            return Err(format!(
                "E10.2 auto-repair cannot revert '{}' for root {} ({}): no matching verbatim function",
                fname, root, reason
            ));
        }
        repairs.push(AutoRepair {
            name: fname,
            root,
            tier: "tier1".into(),
            reason,
            pass: pass as u32,
        });
    }
}

fn auto_repairs_json(repairs: &[AutoRepair]) -> String {
    let rows: Vec<String> = repairs
        .iter()
        .map(|r| {
            format!(
                "{{\"name\": {}, \"root\": {}, \"tier\": {}, \"reason\": {}, \"pass\": {}}}",
                jstr(&r.name), jstr(&r.root), jstr(&r.tier), jstr(&r.reason), r.pass
            )
        })
        .collect();
    format!("[{}]", rows.join(", "))
}

/// E10.2b sabotage only: collapse every leaf and constant to one placeholder so
/// two expressions with the same operator shape compare equal.  This models a
/// verifier that matches branches by operator only and is used only by the
/// E10.2b --sabotage gate to prove the genuine branch fixture can slip through.
fn operator_shape(e: &SExpr) -> String {
    match e {
        SExpr::Leaf(_) => "_".into(),
        SExpr::Const { .. } => "c".into(),
        SExpr::Add(a, b) => format!("(+{} {})", operator_shape(a), operator_shape(b)),
        SExpr::Sub(a, b) => format!("(-{} {})", operator_shape(a), operator_shape(b)),
        SExpr::Mul(a, b) => format!("(*{} {})", operator_shape(a), operator_shape(b)),
        SExpr::Shl(a, b) => format!("(<<{} {})", operator_shape(a), operator_shape(b)),
        SExpr::LShr(a, b) => format!("(l>>{} {})", operator_shape(a), operator_shape(b)),
        SExpr::AShr(a, b) => format!("(a>>{} {})", operator_shape(a), operator_shape(b)),
        SExpr::And(a, b) => format!("(&{} {})", operator_shape(a), operator_shape(b)),
        SExpr::Or(a, b) => format!("(|{} {})", operator_shape(a), operator_shape(b)),
        SExpr::Xor(a, b) => format!("(^{} {})", operator_shape(a), operator_shape(b)),
        SExpr::Icmp { pred, a, b } => format!("({pred} {} {})", operator_shape(a), operator_shape(b)),
        SExpr::UDiv(a, b) => format!("(u/{} {})", operator_shape(a), operator_shape(b)),
        SExpr::SDiv(a, b) => format!("(s/{} {})", operator_shape(a), operator_shape(b)),
        SExpr::URem(a, b) => format!("(u%{} {})", operator_shape(a), operator_shape(b)),
        SExpr::SRem(a, b) => format!("(s%{} {})", operator_shape(a), operator_shape(b)),
    }
}

fn compare_int_function(
    lf: &VdgFunction,
    rf: &VdgFunction,
    rep: &mut TierReport,
    module_deadline: Instant,
) {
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
    let keys: BTreeSet<String> = lf.int_observables.keys().chain(rf.int_observables.keys()).cloned().collect();
    let sabotage_operator = std::env::var("LILA_E10_2B_SABOTAGE").as_deref() == Ok("operator-only");
    for key in keys {
        match (lf.int_observables.get(&key), rf.int_observables.get(&key)) {
            (Some(a), Some(b)) => {
                rep.int_pairs_total += 1;
                let node = a.node_key.clone();
                if sabotage_operator && operator_shape(&a.expr) == operator_shape(&b.expr) {
                    rep.int_pairs_proved += 1;
                    rep.int_egraph_proved += 1;
                    rep.int_proved_nodes.insert(node.clone());
                    println!(
                        "E10.2b SABOTAGE landed: operator-only key matched {} as PROVED (operand difference ignored)",
                        node
                    );
                    continue;
                }
                let outcome = egraph_prove_pair(a, b, &leaf_map, &EGRAPH_CAPS, module_deadline);
                let capped_reason = match outcome {
                    EgOutcome::Proved { rules_applied, iterations } => {
                        rep.int_pairs_proved += 1;
                        rep.int_egraph_proved += 1;
                        rep.int_egg_eclass_proved += 1;
                        rep.egraph_root_rules.push(EgRootProof {
                            node: node.clone(),
                            rules_applied,
                            iterations,
                        });
                        rep.int_proved_nodes.insert(node.clone());
                        continue;
                    }
                    EgOutcome::Capped { reason } => {
                        rep.int_egraph_capped += 1;
                        Some(reason)
                    }
                    EgOutcome::Rejected { reason } => {
                        rep.int_pairs_inconclusive += 1;
                        rep.mappings.push(Mapping {
                            tier: 1,
                            node,
                            left: a.expr.render(),
                            right: b.expr.render(),
                            reason: format!("EGRAPH-REJECTED: {reason}"),
                        });
                        continue;
                    }
                    EgOutcome::Unsupported { reason } => {
                        rep.int_pairs_inconclusive += 1;
                        rep.mappings.push(Mapping {
                            tier: 1,
                            node,
                            left: a.expr.render(),
                            right: b.expr.render(),
                            reason,
                        });
                        continue;
                    }
                    EgOutcome::NotProved => None,
                };
                let (Some(ea), Some(eb)) = (a.expr.to_egg(&leaf_map), b.expr.to_egg(&leaf_map)) else {
                    rep.int_pairs_inconclusive += 1;
                    rep.mappings.push(Mapping {
                        tier: 1, node, left: a.expr.render(), right: b.expr.render(),
                        reason: "expression uses an op EGGCORE/prover does not model".into(),
                    });
                    continue;
                };
                let width = a.width.max(b.width).min(64).max(1);
                let cap_prefix = capped_reason
                    .as_ref()
                    .map(|r| format!("EGRAPH-CAPPED: {r}; "))
                    .unwrap_or_default();
                // Fallback: the existing VDP/VDP-bounded verifier judges the
                // pair.  E-graph saturation alone never returns REFUTED.
                let verdict = judge_nodes(&ea, &eb, width);
                match verdict {
                    Verdict::Proved { .. } => {
                        rep.int_pairs_proved += 1;
                        rep.int_vdp_proved += 1;
                        rep.int_proved_nodes.insert(node.clone());
                    }
                    Verdict::BoundedEquivalent { bound, .. } => {
                        rep.int_pairs_bounded += 1;
                        rep.int_vdp_bounded += 1;
                        if let Some(r) = &capped_reason {
                            rep.mappings.push(Mapping {
                                tier: 1, node, left: a.expr.render(), right: b.expr.render(),
                                reason: format!("EGRAPH-CAPPED: {r}; VDP BOUNDED-EQUIVALENT {bound}"),
                            });
                        }
                    }
                    Verdict::Refuted { input, a: va, b: vb } => {
                        rep.int_pairs_refuted += 1;
                        let ins: Vec<String> = input.iter().map(|v| v.to_string()).collect();
                        rep.mappings.push(Mapping {
                            tier: 1, node, left: a.expr.render(), right: b.expr.render(),
                            reason: format!(
                                "{cap_prefix}REFUTED width={width} witness input=[{}] original={} optimised={}",
                                ins.join(","), va, vb
                            ),
                        });
                    }
                    Verdict::Inconclusive { reason } => {
                        rep.int_pairs_inconclusive += 1;
                        rep.mappings.push(Mapping {
                            tier: 1, node, left: a.expr.render(), right: b.expr.render(),
                            reason: format!("{cap_prefix}INCONCLUSIVE: {reason}"),
                        });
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

/* ---------------- E10.1 e-graph saturation helpers ---------------- */

fn eg_var(i: u32) -> EggNode {
    EggNode::Arg { idx: i }
}
fn eg_const(v: i64) -> EggNode {
    EggNode::Const { v: Rc::from(v.to_string()) }
}
fn eg_add(a: EggNode, b: EggNode) -> EggNode {
    EggNode::Add { kids: Rc::new((a, b)) }
}
fn eg_sub(a: EggNode, b: EggNode) -> EggNode {
    EggNode::Sub { kids: Rc::new((a, b)) }
}
fn eg_mul(a: EggNode, b: EggNode) -> EggNode {
    EggNode::Mul { kids: Rc::new((a, b)) }
}
fn eg_shl(a: EggNode, b: EggNode) -> EggNode {
    EggNode::Shl { kids: Rc::new((a, b)) }
}
fn eg_lshr(a: EggNode, b: EggNode) -> EggNode {
    EggNode::LShr { kids: Rc::new((a, b)) }
}
fn eg_ashr(a: EggNode, b: EggNode) -> EggNode {
    EggNode::AShr { kids: Rc::new((a, b)) }
}
fn eg_and(a: EggNode, b: EggNode) -> EggNode {
    EggNode::And { kids: Rc::new((a, b)) }
}
fn eg_or(a: EggNode, b: EggNode) -> EggNode {
    EggNode::Or { kids: Rc::new((a, b)) }
}
fn eg_udiv(a: EggNode, b: EggNode) -> EggNode {
    EggNode::UDiv { kids: Rc::new((a, b)) }
}
fn eg_sdiv(a: EggNode, b: EggNode) -> EggNode {
    EggNode::SDiv { kids: Rc::new((a, b)) }
}
fn eg_urem(a: EggNode, b: EggNode) -> EggNode {
    EggNode::URem { kids: Rc::new((a, b)) }
}
fn eg_srem(a: EggNode, b: EggNode) -> EggNode {
    EggNode::SRem { kids: Rc::new((a, b)) }
}
fn eg_sel(a: EggNode, b: EggNode, c: EggNode) -> EggNode {
    EggNode::Sel { kids: Rc::new((a, b, c)) }
}
fn eg_icmp(pred: &str, a: EggNode, b: EggNode) -> EggNode {
    EggNode::Icmp { pred: Rc::from(pred), kids: Rc::new((a, b)) }
}

fn collect_eg_consts(n: &EggNode, mask: u64, out: &mut BTreeSet<u64>) {
    if let EggNode::Const { v } = n {
        let raw = v
            .parse::<i64>()
            .map(|x| x as u64)
            .or_else(|_| v.parse::<u64>());
        if let Ok(x) = raw {
            out.insert(x & mask);
        }
    }
    n.for_each_kid(|k| collect_eg_consts(k, mask, out));
}

/// E10.1 sound integer/boolean rule set added on top of EGGCORE's built-in
/// commutativity, associativity, identity, annihilation, idempotence,
/// cancellation, absorption, shift strength-reduction and lattice rules.
/// Rules are generated for the exact graph width; no float/Q24.8 node can
/// reach this function because `egraph_prove_pair` rejects those domains.
fn e10_egraph_rules(a: &EggNode, b: &EggNode, width: u32) -> Vec<LearnedRule> {
    let mut rules: Vec<LearnedRule> = Vec::new();
    let mut push = |id: &str, lhs: EggNode, rhs: EggNode| {
        rules.push(LearnedRule {
            id: id.to_string(),
            width,
            lhs,
            rhs,
            origin: "e10_1".to_string(),
            hits: 0,
        });
    };
    let v0 = || eg_var(0);
    let v1 = || eg_var(1);
    let v2 = || eg_var(2);
    // ---- distributivity (integer ring + bitwise lattice), forward forms ----
    // EGGCORE's built-in axioms already factor add-of-muls; the forward rules
    // cover expanded targets without the explosion of bidirectional closure.
    push("dist_mul_add_lr", eg_mul(v0(), eg_add(v1(), v2())), eg_add(eg_mul(v0(), v1()), eg_mul(v0(), v2())));
    push("dist_mul_sub_lr", eg_mul(v0(), eg_sub(v1(), v2())), eg_sub(eg_mul(v0(), v1()), eg_mul(v0(), v2())));
    push("dist_and_or_lr", eg_and(v0(), eg_or(v1(), v2())), eg_or(eg_and(v0(), v1()), eg_and(v0(), v2())));
    push("dist_or_and_lr", eg_or(v0(), eg_and(v1(), v2())), eg_and(eg_or(v0(), v1()), eg_or(v0(), v2())));
    // ---- shift identities ----
    push("shl_zero", eg_shl(v0(), eg_const(0)), v0());
    push("lshr_zero", eg_lshr(v0(), eg_const(0)), v0());
    push("ashr_zero", eg_ashr(v0(), eg_const(0)), v0());
    push("shl1_add", eg_shl(v0(), eg_const(1)), eg_add(v0(), v0()));
    push("add_shl1", eg_add(v0(), v0()), eg_shl(v0(), eg_const(1)));
    // ---- multiply/divide identities (no division by zero / INT_MIN cases) ----
    push("udiv_one", eg_udiv(v0(), eg_const(1)), v0());
    push("sdiv_one", eg_sdiv(v0(), eg_const(1)), v0());
    push("urem_one", eg_urem(v0(), eg_const(1)), eg_const(0));
    push("srem_one", eg_srem(v0(), eg_const(1)), eg_const(0));
    // ---- select normalization ----
    push("sel_same_arms", eg_sel(v0(), v1(), v1()), v1());
    push("sel_true", eg_sel(eg_const(1), v1(), v2()), v1());
    push("sel_false", eg_sel(eg_const(0), v1(), v2()), v2());
    push("sel_eq_self", eg_sel(eg_icmp("eq", v0(), v0()), v1(), v2()), v1());
    push("sel_ne_self", eg_sel(eg_icmp("ne", v0(), v0()), v1(), v2()), v2());
    // ---- mask normalization (full width mask + select/mask movement) ----
    let mask: u64 = if width >= 64 { u64::MAX } else { (1u64 << width) - 1 };
    let fm = mask as i64;
    push(
        "sel_mask_movement",
        eg_sel(v0(), eg_and(v1(), eg_const(fm)), eg_and(v2(), eg_const(fm))),
        eg_and(eg_sel(v0(), v1(), v2()), eg_const(fm)),
    );
    // ---- constant-specific multiply/shift/divide identities ----
    let mut consts = BTreeSet::new();
    collect_eg_consts(a, mask, &mut consts);
    collect_eg_consts(b, mask, &mut consts);
    for c in consts {
        if c == 0 || c == 1 {
            continue;
        }
        if c & (c - 1) == 0 {
            let k = c.trailing_zeros();
            if k > 0 && k < width {
                push(
                    &format!("mul_pow2_to_shl_{c}"),
                    eg_mul(v0(), eg_const(c as i64)),
                    eg_shl(v0(), eg_const(k as i64)),
                );
                push(
                    &format!("shl_to_mul_pow2_{c}"),
                    eg_shl(v0(), eg_const(k as i64)),
                    eg_mul(v0(), eg_const(c as i64)),
                );
                push(
                    &format!("udiv_pow2_to_lshr_{c}"),
                    eg_udiv(v0(), eg_const(c as i64)),
                    eg_lshr(v0(), eg_const(k as i64)),
                );
                push(
                    &format!("urem_pow2_to_and_{c}"),
                    eg_urem(v0(), eg_const(c as i64)),
                    eg_and(v0(), eg_const((c - 1) as i64)),
                );
            }
        }
    }
    rules
}

/// Try to prove one integer/boolean observable pair with bounded EGGCORE
/// equality saturation.  Proved ONLY when both roots are in the same e-class
/// after saturation; any cap returns Capped so the caller falls back to VDP.
fn egraph_prove_pair(
    a: &IntRoot,
    b: &IntRoot,
    leaf_map: &HashMap<String, u32>,
    caps: &EgCaps,
    module_deadline: Instant,
) -> EgOutcome {
    // Code-level float/Q24.8 guard: algebraic rewrites are integer/bool only.
    if !a.domain.algebraic_allowed() || !b.domain.algebraic_allowed() {
        return EgOutcome::Rejected {
            reason: format!(
                "egraph accepts integer/boolean roots only; got left={} right={}",
                a.domain.name(),
                b.domain.name()
            ),
        };
    }
    if Instant::now() >= module_deadline {
        return EgOutcome::Capped {
            reason: format!("module wall-clock budget {}ms exceeded", caps.module_ms),
        };
    }
    let obs_deadline = {
        let d = Instant::now() + Duration::from_millis(caps.observable_ms);
        if d > module_deadline { module_deadline } else { d }
    };
    let (Some(ea), Some(eb)) = (a.expr.to_egg(leaf_map), b.expr.to_egg(leaf_map)) else {
        return EgOutcome::Unsupported {
            reason: "expression uses an op EGGCORE/prover does not model".into(),
        };
    };
    let width = a.width.max(b.width).min(64).max(1);
    let roots = [
        RootInput { id: "left".into(), tree: ea.clone() },
        RootInput { id: "right".into(), tree: eb.clone() },
    ];
    let rules = e10_egraph_rules(&ea, &eb, width);
    let mut g = EGraph::new(width);
    if let Err(e) = g.compile_rules(&roots, &rules) {
        return EgOutcome::Unsupported { reason: format!("EGGCORE rule compile failed: {e}") };
    }
    if g.insert_tree(&ea).is_err() || g.insert_tree(&eb).is_err() {
        return EgOutcome::Unsupported {
            reason: "expression uses an op EGGCORE/prover does not model".into(),
        };
    }
    if g.rows() > caps.max_nodes {
        return EgOutcome::Capped {
            reason: format!("node budget {} exceeded on insert (nodes={})", caps.max_nodes, g.rows()),
        };
    }
    if caps.max_iters == 0 {
        return EgOutcome::Capped { reason: "iteration budget 0 exceeded".into() };
    }
    if Instant::now() >= obs_deadline {
        return EgOutcome::Capped {
            reason: format!("observable wall-clock budget {}ms exceeded", caps.observable_ms),
        };
    }
    // Run one bounded saturation pass at a time and stop as soon as the two
    // roots share an e-class. A proof needs only e-class equality; continuing
    // to fixpoint after equality can only grow the graph.
    let mut total_apps = 0u64;
    let mut total_iters = 0u32;
    for _ in 0..caps.max_iters {
        if Instant::now() >= obs_deadline {
            return EgOutcome::Capped {
                reason: format!("observable wall-clock budget {}ms exceeded", caps.observable_ms),
            };
        }
        let sat = g.saturate_bounded(obs_deadline, 1, caps.max_nodes);
        total_apps += sat.rule_applications;
        total_iters += sat.iterations;
        if sat.capped {
            return EgOutcome::Capped {
                reason: format!(
                    "{} after {} iterations (nodes={})",
                    sat.reason.unwrap_or_else(|| "budget hit".into()),
                    total_iters,
                    sat.nodes
                ),
            };
        }
        if let (Some(x), Some(y)) = (g.lookup_class(&ea), g.lookup_class(&eb)) {
            if x == y {
                return EgOutcome::Proved { rules_applied: total_apps, iterations: total_iters };
            }
        }
        if sat.iterations == 0 {
            return EgOutcome::NotProved;
        }
    }
    EgOutcome::Capped {
        reason: format!("iteration budget {} exceeded (nodes={})", caps.max_iters, g.rows()),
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

pub fn render_pair_text(left: &VdgModule, right: &VdgModule, r: &TierReport, repairs: &[AutoRepair]) -> String {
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
        "  TIER 1 egraph/vdp: egraph_proved={} egraph_capped={} vdp_proved={} vdp_bounded={} refuted={} inconclusive={}",
        r.int_egraph_proved,
        r.int_egraph_capped,
        r.int_vdp_proved,
        r.int_vdp_bounded,
        r.int_pairs_refuted,
        r.int_pairs_inconclusive
    );
    if !r.egraph_root_rules.is_empty() {
        let _ = writeln!(s, "  EGRAPH RULES APPLIED PER PROVED ROOT:");
        for x in &r.egraph_root_rules {
            let _ = writeln!(s, "    {} rules_applied={} iterations={}", x.node, x.rules_applied, x.iterations);
        }
    }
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
    let _ = writeln!(s, "  auto_repairs_total={}", repairs.len());
    for a in repairs {
        let _ = writeln!(s, "[auto-healed] reverted '{}' to verbatim SSA after {} witness at {}", a.name, a.tier, a.root);
    }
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

pub fn render_json(left: &VdgModule, right: Option<&VdgModule>, rep: Option<&TierReport>, per_function: Option<&[FunctionReport]>, repairs: &[AutoRepair]) -> String {
    let mut s = String::from("{\n");
    let _ = write!(s, "  \"version\": 1,\n");
    let _ = write!(s, "  \"left\": {},\n", module_json(left));
    if let Some(rm) = right {
        let _ = write!(s, "  \"right\": {},\n", module_json(rm));
    } else {
        let _ = write!(s, "  \"right\": null,\n");
    }
    let _ = write!(s, "  \"auto_repairs\": {},\n", auto_repairs_json(repairs));
    let _ = write!(s, "  \"auto_repairs_total\": {},\n", repairs.len());
    if let Some(r) = rep {
        let _ = writeln!(s, "  \"pair\": {{");
        let _ = writeln!(s, "    \"functions_compared\": {},", r.functions_compared);
        let _ = writeln!(s, "    \"functions_left_only\": {},", r.functions_left_only);
        let _ = writeln!(s, "    \"functions_right_only\": {},", r.functions_right_only);
        let roots_json: Vec<String> = r
            .egraph_root_rules
            .iter()
            .map(|x| {
                format!(
                    "{{\"node\": {}, \"rules_applied\": {}, \"iterations\": {}}}",
                    jstr(&x.node), x.rules_applied, x.iterations
                )
            })
            .collect();
        let _ = writeln!(s, "    \"tier1\": {{\"pairs_total\": {}, \"proved\": {}, \"bounded\": {}, \"refuted\": {}, \"inconclusive\": {}, \"egg_eclass_proved\": {}, \"unmatched_left\": {}, \"unmatched_right\": {}, \"pct_proved\": {:.4}, \"egraph_proved\": {}, \"egraph_capped\": {}, \"vdp_proved\": {}, \"vdp_bounded\": {}, \"rules_per_proved_root\": [{}]}},",
            r.int_pairs_total, r.int_pairs_proved, r.int_pairs_bounded, r.int_pairs_refuted, r.int_pairs_inconclusive, r.int_egg_eclass_proved, r.int_unmatched_left, r.int_unmatched_right, r.int_pct(),
            r.int_egraph_proved, r.int_egraph_capped, r.int_vdp_proved, r.int_vdp_bounded, roots_json.join(", "));
        let _ = writeln!(s, "    \"tier2\": {{\"pairs_total\": {}, \"isomorphic\": {}, \"divergent\": {}, \"f32_divergent\": {}, \"f64_divergent\": {}, \"q32_divergent\": {}, \"unmatched_left\": {}, \"unmatched_right\": {}, \"pct_isomorphic\": {:.4}}},",
            r.fp_pairs_total, r.fp_isomorphic, r.fp_divergent, r.fp_f32_divergent, r.fp_f64_divergent, r.fp_q32_divergent, r.fp_unmatched_left, r.fp_unmatched_right, r.fp_pct());
        let _ = writeln!(s, "    \"tier3\": {{\"tokens_left\": {}, \"tokens_right\": {}, \"pairs_total\": {}, \"order_matched\": {}, \"functions_divergent\": {}, \"store_order_mismatch\": {}, \"rng_order_mismatch\": {}, \"ui_order_mismatch\": {}, \"pct_matched\": {:.4}}},",
            r.effect_tokens_left, r.effect_tokens_right, r.effect_pairs_total, r.effect_order_matched, r.effect_functions_divergent, r.store_order_mismatch, r.rng_order_mismatch, r.ui_order_mismatch, r.effect_pct());
        let _ = writeln!(s, "    \"egraph_proved\": {}, \"egraph_capped\": {}, \"vdp_proved\": {}, \"vdp_bounded\": {}, \"refuted\": {}, \"inconclusive\": {},",
            r.int_egraph_proved, r.int_egraph_capped, r.int_vdp_proved, r.int_vdp_bounded, r.int_pairs_refuted, r.int_pairs_inconclusive);
        let _ = writeln!(s, "    \"mismatches\": {}, \"unproved\": {},", r.mismatches(), r.unproved());
        let _ = writeln!(s, "    \"auto_repairs\": {}, \"auto_repairs_total\": {},", auto_repairs_json(repairs), repairs.len());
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
                "    {{\"fn\": {}, \"left\": {}, \"right\": {}, \"tier1\": {{\"pairs_total\": {}, \"proved\": {}, \"bounded\": {}, \"refuted\": {}, \"inconclusive\": {}, \"unmatched_left\": {}, \"unmatched_right\": {}, \"egraph_proved\": {}, \"egraph_capped\": {}, \"vdp_proved\": {}, \"vdp_bounded\": {}}}, \"tier2\": {{\"pairs_total\": {}, \"isomorphic\": {}, \"divergent\": {}, \"unmatched_left\": {}, \"unmatched_right\": {}}}, \"tier3\": {{\"pairs_total\": {}, \"order_matched\": {}, \"functions_divergent\": {}, \"store_order_mismatch\": {}, \"rng_order_mismatch\": {}, \"ui_order_mismatch\": {}}}, \"mismatches\": {}, \"unproved\": {}, \"mappings\": {}}}{}",
                jstr(&fr.name), fr.present_left, fr.present_right,
                t.int_pairs_total, t.int_pairs_proved, t.int_pairs_bounded, t.int_pairs_refuted, t.int_pairs_inconclusive, t.int_unmatched_left, t.int_unmatched_right, t.int_egraph_proved, t.int_egraph_capped, t.int_vdp_proved, t.int_vdp_bounded,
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

    fn t_root(expr: SExpr, width: u32, domain: EgDomain) -> IntRoot {
        let nodes = expr.node_count();
        IntRoot { expr, width, nodes, node_key: "test@b0.store".into(), domain }
    }
    fn t_caps() -> EgCaps {
        EGRAPH_CAPS
    }
    fn t_prove(a: &IntRoot, b: &IntRoot, caps: EgCaps) -> EgOutcome {
        let mut leaves = BTreeSet::new();
        a.expr.collect_leaves(&mut leaves);
        b.expr.collect_leaves(&mut leaves);
        let lm: HashMap<String, u32> = leaves.into_iter().enumerate().map(|(i, k)| (k, i as u32)).collect();
        let deadline = Instant::now() + Duration::from_millis(caps.module_ms.max(1));
        egraph_prove_pair(a, b, &lm, &caps, deadline)
    }

    #[test]
    fn eggs_prove_add_commutativity_and_refute_reassociation() {
        let leaf = |s: &str| SExpr::Leaf(s.into());
        let a = SExpr::Add(Box::new(leaf("a")), Box::new(leaf("b")));
        let b = SExpr::Add(Box::new(leaf("b")), Box::new(leaf("a")));
        assert!(matches!(t_prove(&t_root(a, 32, EgDomain::Int), &t_root(b, 32, EgDomain::Int), t_caps()), EgOutcome::Proved { .. }));
        // (a + b) + c  vs  a + (b + c): associativity holds for wrapping ints.
        let l = SExpr::Add(Box::new(SExpr::Add(Box::new(leaf("a")), Box::new(leaf("b")))), Box::new(leaf("c")));
        let r = SExpr::Add(Box::new(leaf("a")), Box::new(SExpr::Add(Box::new(leaf("b")), Box::new(leaf("c")))));
        assert!(matches!(t_prove(&t_root(l, 32, EgDomain::Int), &t_root(r, 32, EgDomain::Int), t_caps()), EgOutcome::Proved { .. }));
        // subtraction order is not equivalent
        let c = SExpr::Sub(Box::new(leaf("a")), Box::new(leaf("b")));
        let d = SExpr::Sub(Box::new(leaf("b")), Box::new(leaf("a")));
        assert!(matches!(t_prove(&t_root(c, 32, EgDomain::Int), &t_root(d, 32, EgDomain::Int), t_caps()), EgOutcome::NotProved));
    }

    #[test]
    fn eggs_prove_e10_rules_distributivity_shift_mask() {
        let leaf = |s: &str| SExpr::Leaf(s.into());
        let c = |v: &str| SExpr::Const { v: v.into(), bits: 32 };
        // a * (b + c) == a*b + a*c (forward distributivity)
        let l = SExpr::Mul(Box::new(leaf("a")), Box::new(SExpr::Add(Box::new(leaf("b")), Box::new(leaf("c")))));
        let r = SExpr::Add(
            Box::new(SExpr::Mul(Box::new(leaf("a")), Box::new(leaf("b")))),
            Box::new(SExpr::Mul(Box::new(leaf("a")), Box::new(leaf("c")))),
        );
        match t_prove(&t_root(l, 32, EgDomain::Int), &t_root(r, 32, EgDomain::Int), t_caps()) {
            EgOutcome::Proved { rules_applied, .. } => assert!(rules_applied > 0, "rules applied must be counted"),
            other => panic!("distributivity must be egraph-proved: {other:?}"),
        }
        // a << 3 == a * 8
        let sh = SExpr::Shl(Box::new(leaf("a")), Box::new(c("3")));
        let m = SExpr::Mul(Box::new(leaf("a")), Box::new(c("8")));
        assert!(matches!(t_prove(&t_root(sh, 32, EgDomain::Int), &t_root(m, 32, EgDomain::Int), t_caps()), EgOutcome::Proved { .. }));
        // (a | b) & 255 == (a & 255) | (b & 255)
        let m255 = || c("255");
        let l = SExpr::And(
            Box::new(SExpr::Or(Box::new(leaf("a")), Box::new(leaf("b")))),
            Box::new(m255()),
        );
        let r = SExpr::Or(
            Box::new(SExpr::And(Box::new(leaf("a")), Box::new(m255()))),
            Box::new(SExpr::And(Box::new(leaf("b")), Box::new(m255()))),
        );
        match t_prove(&t_root(l, 32, EgDomain::Int), &t_root(r, 32, EgDomain::Int), t_caps()) {
            EgOutcome::Proved { .. } => {}
            other => panic!("mask distribution must be egraph-proved: {other:?}"),
        }
        // select normalization: sel(x, a, a) == a
        let sel_l = eg_sel(eg_var(0), eg_var(1), eg_var(1));
        let sel_r = eg_var(1);
        let roots = [
            RootInput { id: "left".into(), tree: sel_l.clone() },
            RootInput { id: "right".into(), tree: sel_r.clone() },
        ];
        let mut g = EGraph::new(32);
        g.compile_rules(&roots, &e10_egraph_rules(&sel_l, &sel_r, 32)).unwrap();
        g.insert_tree(&sel_l).unwrap();
        g.insert_tree(&sel_r).unwrap();
        let sat = g.saturate_bounded(Instant::now() + Duration::from_millis(100), 4, 128);
        assert!(!sat.capped, "select normalization should saturate cleanly: {sat:?}");
        assert_eq!(g.lookup_class(&sel_l), g.lookup_class(&sel_r), "sel(c,a,a) must union with a");
    }

    #[test]
    fn egraph_rejects_float_and_q24_8_roots() {
        let leaf = |s: &str| SExpr::Leaf(s.into());
        let expr = || SExpr::Add(Box::new(leaf("a")), Box::new(leaf("b")));
        for dom in [EgDomain::Float32, EgDomain::Float64, EgDomain::Q24_8] {
            let a = t_root(expr(), 32, dom);
            let b = t_root(expr(), 32, EgDomain::Int);
            let before = a.expr.render();
            match t_prove(&a, &b, t_caps()) {
                EgOutcome::Rejected { reason } => {
                    assert!(reason.contains("integer/boolean"), "rejection must name the guard: {reason}");
                    assert!(reason.contains(dom.name()), "rejection must name the domain {}: {reason}", dom.name());
                }
                other => panic!("{} root must be rejected, not rewritten: {other:?}", dom.name()),
            }
            assert_eq!(a.expr.render(), before, "rejected root must not be rewritten");
            assert!(!dom.algebraic_allowed());
        }
        assert!(EgDomain::Int.algebraic_allowed());
        assert!(EgDomain::Bool.algebraic_allowed());
    }

    #[test]
    fn egraph_hard_caps_hit_on_huge_expression() {
        let leaf = |s: &str| SExpr::Leaf(s.into());
        // 300 nested additions = 601 tree nodes > 512 node budget.
        let mut huge = leaf("x");
        for _ in 0..300 {
            huge = SExpr::Add(Box::new(huge), Box::new(SExpr::Const { v: "1".into(), bits: 32 }));
        }
        let a = t_root(huge, 32, EgDomain::Int);
        let b = t_root(SExpr::Add(Box::new(leaf("x")), Box::new(SExpr::Const { v: "300".into(), bits: 32 })), 32, EgDomain::Int);
        match t_prove(&a, &b, t_caps()) {
            EgOutcome::Capped { reason } => assert!(reason.contains("node budget"), "node cap reason: {reason}"),
            other => panic!("huge expression must hit node budget cap: {other:?}"),
        }
        // Iteration cap.
        let small_a = t_root(SExpr::Add(Box::new(leaf("a")), Box::new(leaf("b"))), 32, EgDomain::Int);
        let small_b = t_root(SExpr::Add(Box::new(leaf("b")), Box::new(leaf("a"))), 32, EgDomain::Int);
        let mut caps = t_caps();
        caps.max_iters = 0;
        match t_prove(&small_a, &small_b, caps) {
            EgOutcome::Capped { reason } => assert!(reason.contains("iteration budget"), "iteration cap reason: {reason}"),
            other => panic!("zero iteration cap must cap: {other:?}"),
        }
        // Module wall-clock cap.
        let lm = HashMap::new();
        match egraph_prove_pair(&small_a, &small_b, &lm, &t_caps(), Instant::now()) {
            EgOutcome::Capped { reason } => assert!(reason.contains("module wall-clock"), "module cap reason: {reason}"),
            other => panic!("expired module deadline must cap: {other:?}"),
        }
    }

    fn repair_fn(name: &str, wrong: bool) -> Function {
        Function {
            name: name.into(),
            params: vec![crate::lila_ssa::Param { name: "x".into(), ty: SsaTy::I32 }],
            ret: SsaTy::I32,
            entry: 0,
            blocks: vec![Block {
                id: 0,
                insts: vec![
                    Inst { dst: 1, ty: SsaTy::I32, kind: InstKind::Const(ConstVal::I32(1)) },
                    Inst {
                        dst: 2,
                        ty: SsaTy::I32,
                        kind: InstKind::IntBin {
                            op: if wrong { IntOp::Sub } else { IntOp::Add },
                            lhs: 0,
                            rhs: 1,
                        },
                    },
                ],
                term: crate::lila_ssa::Term::Ret(Some(2)),
            }],
        }
    }
    fn repair_mod(names: &[&str], wrong: bool) -> Module {
        Module {
            version: 1,
            entity_count: 0,
            tf_types: vec![],
            drawq_count: 0,
            functions: names.iter().map(|n| repair_fn(n, wrong)).collect(),
        }
    }

    #[test]
    fn e10_2_repair_cap_exactly_three_and_passes_start_at_one() {
        let pre = repair_mod(&["f1", "f2", "f3"], false);
        let mut post = repair_mod(&["f1", "f2", "f3"], true);
        let out = auto_repair_modules(&pre, &mut post, MAX_AUTO_REPAIR_PASSES)
            .expect("three broken functions must repair in three passes");
        assert_eq!(out.repairs.len(), 3);
        assert_eq!(out.repairs.iter().map(|r| r.pass).collect::<Vec<_>>(), vec![1, 2, 3]);
        assert_eq!(post.functions, pre.functions, "each repaired function is verbatim pre SSA");
        assert!(out.report.mappings.iter().all(|m| !(m.tier == 1 && m.reason.contains("REFUTED"))));

        let pre4 = repair_mod(&["f1", "f2", "f3", "f4"], false);
        let mut post4 = repair_mod(&["f1", "f2", "f3", "f4"], true);
        let err = auto_repair_modules(&pre4, &mut post4, MAX_AUTO_REPAIR_PASSES)
            .expect_err("a fourth broken function must exceed the hard cap");
        assert_eq!(err.matches("[auto-healed]").count(), 3, "cap is exactly 3 passes: {err}");
        assert!(err.contains("f4@b0.ret"), "surviving observable must be named: {err}");
        assert_eq!(post4.functions.iter().filter(|f| pre4.functions.contains(f)).count(), 3);
    }

    fn branch_fn(name: &str, bound: i32, block_base: u32) -> Function {
        let b = block_base;
        Function {
            name: name.into(),
            params: vec![crate::lila_ssa::Param { name: "x".into(), ty: SsaTy::I32 }],
            ret: SsaTy::Void,
            entry: b,
            blocks: vec![
                Block {
                    id: b,
                    insts: vec![
                        Inst { dst: 1, ty: SsaTy::I32, kind: InstKind::Const(ConstVal::I32(bound)) },
                        Inst { dst: 2, ty: SsaTy::Bool, kind: InstKind::Cmp { op: crate::lila_ssa::CmpOp::Eq, lhs: 0, rhs: 1 } },
                    ],
                    term: crate::lila_ssa::Term::CondBr { cond: 2, then_bb: b + 1, else_bb: b + 2 },
                },
                Block {
                    id: b + 1,
                    insts: vec![Inst { dst: 3, ty: SsaTy::I32, kind: InstKind::Const(ConstVal::I32(7)) }],
                    term: crate::lila_ssa::Term::Ret(None),
                },
                Block {
                    id: b + 2,
                    insts: vec![Inst { dst: 4, ty: SsaTy::I32, kind: InstKind::Const(ConstVal::I32(9)) }],
                    term: crate::lila_ssa::Term::Ret(None),
                },
            ],
        }
    }
    fn one_fn_mod(f: Function) -> Module {
        Module {
            version: 1,
            entity_count: 0,
            tf_types: vec![],
            drawq_count: 0,
            functions: vec![f],
        }
    }

    #[test]
    fn e10_2b_branch_origin_key_stable_and_genuine_diff_refuted() {
        let a = one_fn_mod(branch_fn("update", 3, 0));
        let a_renum = one_fn_mod(branch_fn("update", 3, 100));
        let key_a = lift_module(Frontend::LilaDsl, "a", &a).functions[0]
            .int_observables.keys().next().cloned().expect("branch observable");
        let key_renum = lift_module(Frontend::LilaDsl, "a2", &a_renum).functions[0]
            .int_observables.keys().next().cloned().expect("branch observable");
        assert_eq!(key_a, key_renum, "branch origin key must not depend on block id/order");
        assert!(key_renum.contains("cond:update:r2"), "key names condition origin: {key_renum}");

        let b = one_fn_mod(branch_fn("update", 4, 0));
        let left = lift_module(Frontend::LilaDsl, "left", &a);
        let right = lift_module(Frontend::LilaDsl, "right", &b);
        let rep = compare(&left, &right);
        assert_eq!(rep.int_pairs_refuted, 1, "genuine branch operand difference must REFUTE: {:?}", rep.mappings);
        assert_eq!(rep.int_pairs_proved, 0);
        let m = &rep.mappings[0];
        assert!(m.node.starts_with("update@cond:"), "root named by origin: {}", m.node);
        assert!(m.reason.contains("REFUTED") && m.reason.contains("witness input="), "{}", m.reason);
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
