//! EGGCORE — the vertically integrated saturation core (v2.19).
//!
//! WHAT THIS REPLACES: the generic `egglog` crate. SOUL used egglog through
//! a text program built per width (datatype + `(Ground …)` facts + ~30
//! hand-written rules + generated strength-reduction rules + learned
//! rules), parsed into egglog's generic AST, executed by its generic
//! relational engine (string intern tables, timestamped primitives,
//! container datatypes — none of which the catalog ever uses), and read
//! back through `Term::App(String, Vec<TermId>)` conversions. Every one of
//! those layers is generic machinery the catalog does not need; this
//! module is the same saturation, specialized down to OmniOpt's actual
//! term language — and extended where the generic engine could never go.
//!
//! THE TERM LANGUAGE IS CLOSED: seventeen constructors, one width per
//! graph, constants are raw two's-complement i64 payloads (bit-identical
//! to what the old `(Const lit)` text carried), icmp predicates are the
//! ten LLVM integer predicates. That closure is what makes the
//! specialization honest: no strings in the hot path, `u32` class handles,
//! flat arenas, one enum match where egglog walked a hash of `String`
//! heads.
//!
//! VERTICAL INTEGRATION — what the port does that the library could not:
//!
//!   1 · GATE-EXACT EXTRACTION. egglog's extractor minimizes its own
//!       `:cost` sum (children deduplicated, egg-paper semantics) and the
//!       bridge then re-ranked its best + 8 variants under the REAL
//!       metric — `latency::cost10`, DAG-aware (shared subterms CSE'd) —
//!       and the REAL acceptance predicate — `pareto_improves`. EGGCORE
//!       enumerates candidate trees natively under the per-node cost10
//!       table (k-best by tree cost, plus one greedy completion per class
//!       member) and hands the bridge enough candidates that the final
//!       DAG-aware ranking is decided by the gate's own arithmetic, not by
//!       an upstream approximation with a variant cap of 8.
//!   2 · WIDTH AS A RUNTIME PARAMETER. The rule constants that depend on
//!       the width (the all-ones mask, the w−1 of the branchless-abs
//!       axiom) are baked into compiled `Pat`s per graph — no program
//!       text, no per-width parse, and the poison-isolation rebuild loop
//!       re-asserts facts into a fresh arena instead of re-running a
//!       parser over megabytes of rules.
//!   3 · MEMBER-CORRECT MATCHING. egglog matches patterns against
//!       canonical representatives — after `(Xor x x)` unions into the
//!       `(Const 0)` class, a class whose representative became the Xor
//!       term stops matching the literal `(Const 0)`. EGGCORE matches the
//!       way the e-graph mathematics says matching works: a literal
//!       matches a class iff the class CONTAINS it. Monotone, sound, and
//!       strictly more complete — the saturation finds everything the old
//!       engine found, plus equivalences its representative-chasing lost.
//!   4 · FIXPOINT EARLY-EXIT. The iteration caps (12/15/10, preserved)
//!       were guesses at how many rounds a width needs. A round that
//!       produces no union cannot produce one later — EGGCORE stops the
//!       ruleset the moment it is saturated (deterministic: the fixpoint
//!       of a monotone system does not depend on the order that reached
//!       it) instead of burning the remaining no-op rounds.
//!   5 · A FINER SAFETY VALVE. The wall-clock deadline is checked between
//!       rules and inside the match loops, not once per step: a
//!       pathological block yields in ~budget instead of holding the
//!       slice hostage inside one oversized join.
//!   6 · ONE COST LANGUAGE, FOR REAL. The extraction cost table IS
//!       `latency::cost10_op` — the same table the search tiers, the
//!       ladder and the Pareto gate use. The v2.12 unification made the
//!       numbers agree; this port removes the last place they were
//!       translated through a foreign extractor.
//!
//! WHAT DID NOT CHANGE — the compat contract: the three rulesets (axioms,
//! shift, learned), the rule inventory (every rule the text layer emitted,
//! compiled 1:1 into `Pat` form), the raw-constant payloads, the per-block
//! saturation slices with their own deadlines, the poison-isolation
//! rebuild, the yield notes' text, the row cap, and the output JSON. Same
//! job in, same shapes out — under a smaller, faster, more complete core.
//!
//! Determinism: node ids are allocation-ordered, rules apply in compile
//! order, matches enumerate in ascending node-id order, unions pick their
//! winner by (member count, id) and merges append in order, extraction
//! tie-breaks on (cost, generation index). No HashMap iteration anywhere
//! in a result-bearing path. Same job in, bit-identical output out.

use crate::axioms::{shift_amounts, sub_consts, width_mask};
use crate::fxhash::{fx_map, FxBuild, FxMap, FxSet};
use crate::job::Node;
use crate::latency::cost10_op;
use std::rc::Rc;
use crate::wasmtime::Instant;

/* ------------------------------------------------------------------ */
/* the closed term language                                            */
/* ------------------------------------------------------------------ */

/// binary ops — the catalog's fifteen two-operand constructors (the v2.27
/// alien pair `ClMul`/`Ovf` included)
#[derive(Clone, Copy, PartialEq, Eq, Hash, Debug)]
pub enum BinOp {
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
    Ovf,
}

/// unary ops — the v2.27 bit-counting intrinsics (tzcnt/lzcnt/popcnt)
#[derive(Clone, Copy, PartialEq, Eq, Hash, Debug)]
pub enum UnOp {
    Cttz,
    Ctlz,
    Ctpop,
}

impl UnOp {
    pub fn cost(self) -> u32 {
        cost10_op(self.node_op_name())
    }
    pub fn node_op_name(self) -> &'static str {
        match self {
            UnOp::Cttz => "cttz",
            UnOp::Ctlz => "ctlz",
            UnOp::Ctpop => "ctpop",
        }
    }
    pub fn from_name(s: &str) -> Option<UnOp> {
        Some(match s {
            "cttz" => UnOp::Cttz,
            "ctlz" => UnOp::Ctlz,
            "ctpop" => UnOp::Ctpop,
            _ => return None,
        })
    }
}

impl BinOp {
    /// per-op cost10 contribution — THE unified metric's table, shared
    /// with the tiers and the gate (vertical integration point #6)
    pub fn cost(self) -> u32 {
        cost10_op(self.node_op_name())
    }
    pub fn node_op_name(self) -> &'static str {
        match self {
            BinOp::Add => "add",
            BinOp::Sub => "sub",
            BinOp::Mul => "mul",
            BinOp::Shl => "shl",
            BinOp::LShr => "lshr",
            BinOp::AShr => "ashr",
            BinOp::And => "and",
            BinOp::Or => "or",
            BinOp::Xor => "xor",
            BinOp::UDiv => "udiv",
            BinOp::SDiv => "sdiv",
            BinOp::URem => "urem",
            BinOp::SRem => "srem",
            BinOp::ClMul => "clmul",
            BinOp::Ovf => "ovf",
        }
    }
}

/// the ten LLVM integer comparison predicates — the closed set the
/// catalog can carry (anything else is rejected at insertion, exactly as
/// the old text layer would have failed the program parse)
#[derive(Clone, Copy, PartialEq, Eq, Hash, Debug)]
pub enum Pred {
    Eq,
    Ne,
    Sgt,
    Sge,
    Slt,
    Sle,
    Ugt,
    Uge,
    Ult,
    Ule,
}

impl Pred {
    pub fn from_name(s: &str) -> Option<Pred> {
        Some(match s {
            "eq" => Pred::Eq,
            "ne" => Pred::Ne,
            "sgt" => Pred::Sgt,
            "sge" => Pred::Sge,
            "slt" => Pred::Slt,
            "sle" => Pred::Sle,
            "ugt" => Pred::Ugt,
            "uge" => Pred::Uge,
            "ult" => Pred::Ult,
            "ule" => Pred::Ule,
            _ => return None,
        })
    }
    pub fn name(self) -> &'static str {
        match self {
            Pred::Eq => "eq",
            Pred::Ne => "ne",
            Pred::Sgt => "sgt",
            Pred::Sge => "sge",
            Pred::Slt => "slt",
            Pred::Sle => "sle",
            Pred::Ugt => "ugt",
            Pred::Uge => "uge",
            Pred::Ult => "ult",
            Pred::Ule => "ule",
        }
    }
    pub fn cost() -> u32 {
        cost10_op("icmp")
    }
}

/// an e-node: children are CLASS handles (canonicalized at insert, kept
/// canonical by `rebuild`). 16 bytes for bins, no heap, no strings — the
/// whole arena is a `Vec<ENode>` of these.
#[derive(Clone, Copy, PartialEq, Eq, Hash, Debug)]
pub enum ENode {
    Arg(u32),
    /// raw two's-complement payload, exactly the i64 the old egglog
    /// `(Const lit)` constructor held (masking is the bridge's business;
    /// only the generated width-dependent rule constants are masked)
    Const(i64),
    Bin(BinOp, ClassId, ClassId),
    Icmp(Pred, ClassId, ClassId),
    Sel(ClassId, ClassId, ClassId),
    /// v2.27 — the unary intrinsics
    Un(UnOp, ClassId),
}

impl ENode {
    /// v2.29 — the e-node's child count (0/1/2/3), the flat analogue of
    /// Node::kid_count (the extractor's fixed-arity walks read it)
    pub fn kid_arity(&self) -> usize {
        match self {
            ENode::Arg(_) | ENode::Const(_) => 0,
            ENode::Sel(..) => 3,
            ENode::Un(..) => 1,
            _ => 2,
        }
    }
    pub fn op_cost(&self) -> u32 {
        match self {
            ENode::Arg(_) | ENode::Const(_) => 0,
            ENode::Bin(op, _, _) => op.cost(),
            ENode::Icmp(..) => Pred::cost(),
            ENode::Sel(..) => cost10_op("sel"),
            ENode::Un(op, _) => op.cost(),
        }
    }
}

/// operator tag for bucket indexing (0=Arg … 16=Sel)
#[derive(Clone, Copy, PartialEq, Eq)]
enum OpTag {
    Arg,
    Const,
    Add,
    Sub,
    Mul,
    Shl,
    LShr,
    AShr,
    And,
    Or,
    Xor,
    Icmp,
    Sel,
    UDiv,
    SDiv,
    URem,
    SRem,
    Cttz,
    Ctlz,
    Ctpop,
    ClMul,
    Ovf,
}

const NUM_TAGS: usize = 22;

fn tag_of(n: &ENode) -> OpTag {
    match n {
        ENode::Arg(_) => OpTag::Arg,
        ENode::Const(_) => OpTag::Const,
        ENode::Bin(op, _, _) => match op {
            BinOp::Add => OpTag::Add,
            BinOp::Sub => OpTag::Sub,
            BinOp::Mul => OpTag::Mul,
            BinOp::Shl => OpTag::Shl,
            BinOp::LShr => OpTag::LShr,
            BinOp::AShr => OpTag::AShr,
            BinOp::And => OpTag::And,
            BinOp::Or => OpTag::Or,
            BinOp::Xor => OpTag::Xor,
            BinOp::UDiv => OpTag::UDiv,
            BinOp::SDiv => OpTag::SDiv,
            BinOp::URem => OpTag::URem,
            BinOp::SRem => OpTag::SRem,
            BinOp::ClMul => OpTag::ClMul,
            BinOp::Ovf => OpTag::Ovf,
        },
        ENode::Icmp(..) => OpTag::Icmp,
        ENode::Sel(..) => OpTag::Sel,
        ENode::Un(op, _) => match op {
            UnOp::Cttz => OpTag::Cttz,
            UnOp::Ctlz => OpTag::Ctlz,
            UnOp::Ctpop => OpTag::Ctpop,
        },
    }
}

fn tag_binop(tag: OpTag) -> Option<BinOp> {
    Some(match tag {
        OpTag::Add => BinOp::Add,
        OpTag::Sub => BinOp::Sub,
        OpTag::Mul => BinOp::Mul,
        OpTag::Shl => BinOp::Shl,
        OpTag::LShr => BinOp::LShr,
        OpTag::AShr => BinOp::AShr,
        OpTag::And => BinOp::And,
        OpTag::Or => BinOp::Or,
        OpTag::Xor => BinOp::Xor,
        OpTag::UDiv => BinOp::UDiv,
        OpTag::SDiv => BinOp::SDiv,
        OpTag::URem => BinOp::URem,
        OpTag::SRem => BinOp::SRem,
        OpTag::ClMul => BinOp::ClMul,
        OpTag::Ovf => BinOp::Ovf,
        _ => return None,
    })
}

/* ------------------------------------------------------------------ */
/* the rule language                                                   */
/* ------------------------------------------------------------------ */

/// a rule pattern. Variables bind classes; constants are raw payloads;
/// `Term` carries the constructor. Every rule the text layer ever emitted
/// had exactly the shape `(= m LHS) → (union m RHS)` — so a rule IS a
/// pattern pair.
#[derive(Clone, Debug, PartialEq, Eq)]
pub enum Pat {
    Var(u32),
    Const(i64),
    Arg(u32),
    Bin(BinOp, Box<Pat>, Box<Pat>),
    Icmp(Pred, Box<Pat>, Box<Pat>),
    Sel(Box<Pat>, Box<Pat>, Box<Pat>),
    Un(UnOp, Box<Pat>),
}

impl Pat {
    /// compile a bridge pattern Node (Arg leaves are FREE VARIABLES — the
    /// same convention `egglog_pattern` encoded as `x{idx}` text)
    pub fn from_node(n: &Node) -> Result<Pat, String> {
        Ok(match n {
            Node::Arg { idx } => Pat::Var(*idx),
            Node::Const { v } => Pat::Const(parse_raw_const(v)?),
            Node::Add { kids } => Pat::Bin(BinOp::Add, Box::new(Pat::from_node(&kids.0)?), Box::new(Pat::from_node(&kids.1)?)),
            Node::Sub { kids } => Pat::Bin(BinOp::Sub, Box::new(Pat::from_node(&kids.0)?), Box::new(Pat::from_node(&kids.1)?)),
            Node::Mul { kids } => Pat::Bin(BinOp::Mul, Box::new(Pat::from_node(&kids.0)?), Box::new(Pat::from_node(&kids.1)?)),
            Node::Shl { kids } => Pat::Bin(BinOp::Shl, Box::new(Pat::from_node(&kids.0)?), Box::new(Pat::from_node(&kids.1)?)),
            Node::LShr { kids } => Pat::Bin(BinOp::LShr, Box::new(Pat::from_node(&kids.0)?), Box::new(Pat::from_node(&kids.1)?)),
            Node::AShr { kids } => Pat::Bin(BinOp::AShr, Box::new(Pat::from_node(&kids.0)?), Box::new(Pat::from_node(&kids.1)?)),
            Node::And { kids } => Pat::Bin(BinOp::And, Box::new(Pat::from_node(&kids.0)?), Box::new(Pat::from_node(&kids.1)?)),
            Node::Or { kids } => Pat::Bin(BinOp::Or, Box::new(Pat::from_node(&kids.0)?), Box::new(Pat::from_node(&kids.1)?)),
            Node::Xor { kids } => Pat::Bin(BinOp::Xor, Box::new(Pat::from_node(&kids.0)?), Box::new(Pat::from_node(&kids.1)?)),
            Node::Icmp { pred, kids } => Pat::Icmp(
                Pred::from_name(pred).ok_or_else(|| format!("unknown icmp predicate \"{}\"", pred))?,
                Box::new(Pat::from_node(&kids.0)?),
                Box::new(Pat::from_node(&kids.1)?),
            ),
            Node::Sel { kids } => Pat::Sel(Box::new(Pat::from_node(&kids.0)?), Box::new(Pat::from_node(&kids.1)?), Box::new(Pat::from_node(&kids.2)?)),
            Node::UDiv { kids } => Pat::Bin(BinOp::UDiv, Box::new(Pat::from_node(&kids.0)?), Box::new(Pat::from_node(&kids.1)?)),
            Node::SDiv { kids } => Pat::Bin(BinOp::SDiv, Box::new(Pat::from_node(&kids.0)?), Box::new(Pat::from_node(&kids.1)?)),
            Node::URem { kids } => Pat::Bin(BinOp::URem, Box::new(Pat::from_node(&kids.0)?), Box::new(Pat::from_node(&kids.1)?)),
            Node::SRem { kids } => Pat::Bin(BinOp::SRem, Box::new(Pat::from_node(&kids.0)?), Box::new(Pat::from_node(&kids.1)?)),
            // v2.27 — the alien intrinsics are first-class patterns, so a
            // learned rule may carry them (the anti-unify round needs it)
            Node::Cttz { kids } => Pat::Un(UnOp::Cttz, Box::new(Pat::from_node(kids)?)),
            Node::Ctlz { kids } => Pat::Un(UnOp::Ctlz, Box::new(Pat::from_node(kids)?)),
            Node::Ctpop { kids } => Pat::Un(UnOp::Ctpop, Box::new(Pat::from_node(kids)?)),
            Node::ClMul { kids } => Pat::Bin(BinOp::ClMul, Box::new(Pat::from_node(&kids.0)?), Box::new(Pat::from_node(&kids.1)?)),
            Node::Ovf { kids } => Pat::Bin(BinOp::Ovf, Box::new(Pat::from_node(&kids.0)?), Box::new(Pat::from_node(&kids.1)?)),
        })
    }

    /// deterministic structural key — the content-dedup identity for
    /// learned rules (the second line of the three-layer dedup; the text
    /// layer's `seen_rules` set, structural)
    pub fn key(&self) -> String {
        match self {
            Pat::Var(v) => format!("v{}", v),
            Pat::Const(c) => format!("c{}", c),
            Pat::Arg(a) => format!("a{}", a),
            Pat::Bin(op, a, b) => format!("({:?} {} {})", op, a.key(), b.key()),
            Pat::Icmp(p, a, b) => format!("(i{:?} {} {})", p, a.key(), b.key()),
            Pat::Sel(a, b, c) => format!("(s {} {} {})", a.key(), b.key(), c.key()),
            Pat::Un(op, a) => format!("(u{:?} {})", op, a.key()),
        }
    }

    /// highest variable index + 1 (binding array size)
    fn nvars(&self) -> u32 {
        match self {
            Pat::Var(v) => v + 1,
            Pat::Arg(_) | Pat::Const(_) => 0,
            Pat::Bin(_, a, b) => a.nvars().max(b.nvars()),
            Pat::Icmp(_, a, b) => a.nvars().max(b.nvars()),
            Pat::Sel(a, b, c) => a.nvars().max(b.nvars()).max(c.nvars()),
            Pat::Un(_, a) => a.nvars(),
        }
    }
}

/// raw two's-complement payload of a bridge constant — the exact parse
/// the old `to_egglog` performed (i64 text first, u64 fallback reinterpreted)
fn parse_raw_const(v: &str) -> Result<i64, String> {
    if let Ok(x) = v.parse::<i64>() {
        return Ok(x);
    }
    v.parse::<u64>()
        .map(|x| x as i64)
        .map_err(|_| format!("unparseable constant \"{}\"", v))
}

#[derive(Clone, Debug)]
pub struct Rule {
    pub lhs: Pat,
    pub rhs: Pat,
}

#[derive(Clone, Copy, PartialEq, Eq)]
pub enum Ruleset {
    Axioms,
    Shift,
    Learned,
}

/* ------------------------------------------------------------------ */
/* the e-graph                                                         */
/* ------------------------------------------------------------------ */

/// v2.26 (fused from the sibling line's v2.20) — the known-bits lattice:
/// per-class (known_zeros, known_ones) at this graph's width. Bits above
/// the width are zero in both masks by construction. Soundness: every
/// bit the lattice CLAIMS is proved by the transfer function below
/// (structural, conservative — unknown in, unknown out for the free
/// bits); the union meet is intersection of knowledge (a bit is known
/// only when EVERY member class knows it). This is the CLASS-WIDE plane
/// — it complements the per-node tree plane (bits.rs, Pass 1e): the
/// tree pass sees one root cheaply, the lattice sees what the whole
/// e-class can reach (multi-root sharing, union-derived equalities).
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct Lattice {
    /// bits that are 0 in every value the class can take
    pub zeros: u64,
    /// bits that are 1 in every value the class can take
    pub ones: u64,
}

impl Lattice {
    /// union's meet: knowledge survives only if both sides agree
    fn meet(a: Lattice, b: Lattice) -> Lattice {
        Lattice { zeros: a.zeros & b.zeros, ones: a.ones & b.ones }
    }
    /// unknown bits: neither claimed zero nor one
    fn unknown(&self, mask: u64) -> u64 {
        mask & !(self.zeros | self.ones)
    }
}

pub type NodeId = u32;
pub type ClassId = u32;

/// saturation iteration caps — v2.18 parity (SOUL_DEEP_SAT=1 raises them
/// to fixpoint-mode: cap 64 per ruleset, plan loops up to 6×)
const CAP_AXIOMS: u32 = 12;
const CAP_SHIFT: u32 = 15;
const CAP_LEARNED: u32 = 10;
const DEEP_CAP: u32 = 64;
const DEEP_PLAN_LOOPS: u32 = 6;
pub const ROW_CAP: usize = 50_000;
/// extraction breadth: k-best tree candidates under the cost10 table
/// (the text layer's extractor returned best + 8 variants = 9; 24 keeps
/// the final DAG-aware ranking comfortably wider than that at a fraction
/// of the enumeration cost, and the greedy member completions cover the
/// shapes the cost order starves)
pub const EXTRACT_K: usize = 24;
/// depth bound for k-best unfolding (cyclic classes have infinite tree
/// languages; catalog trees are ≤ ~40 deep)
const EXTRACT_DEPTH: u32 = 40;
pub struct EGraph {
    width: u32,
    nodes: Vec<ENode>,
    parent: Vec<NodeId>,
    members: Vec<Vec<NodeId>>,
    /// v2.29 — FxHash (fixed-key): the profile's SipHash+RandomState pair
    /// held ~20% of the alien bench; keys are engine-generated (no
    /// adversary), and no result path iterates a map.
    hashcons: FxMap<ENode, NodeId>,
    /// per-OpTag bucket of node ids (ascending) — the match index
    buckets: Vec<Vec<NodeId>>,
    rules: Vec<(Ruleset, Rule)>,
    /// v2.29 — per-ruleset RULE INDEX: rule indices into `rules`, built
    /// once at compile_rules. The old run_round re-collected the index
    /// (a Vec<usize> alloc per round per ruleset) and DEEP-CLONED every
    /// rule it ran (`self.rules[i].1.clone()` — Pat trees, Box payloads)
    /// on every saturation round; the fix indexes once.
    rules_by_set: [Vec<usize>; 3],
    /// learned-rule content-dedup (structural keys, both directions)
    seen_learned: FxSet<(String, String)>,
    deep: bool,
    /// unions applied since construction (the change signal)
    unions: u64,
    /// TRUE after a complete plan pass that unioned nothing — later
    /// slices on the same facts are provably vacuous and skip their scans
    at_fixpoint: bool,
    /// v2.26 — per-class known-bits lattice (parallel to `members`),
    /// recomputed inside rebuild(); drives the lattice_round rewrites
    lattices: Vec<Lattice>,
    /// v2.26 — lattice-derived unions this saturation (census)
    lattice_unions: u64,
    /// v2.26 — the unions count at the last lattice recompute (staleness
    /// signal: any union since → recompute before the next round reads)
    lattice_epoch: u64,
    /// E10.1 — successful rule unions across the graph's lifetime (census
    /// for the bounded VDG saturation path; old saturation ignores it)
    rule_applications: u64,
    /// E10.1 — hard node budget for `saturate_bounded`; usize::MAX disables
    node_budget: usize,
    /// E10.1 — set when the bounded node budget was reached
    budget_hit: bool,
}

/// E10.1 — result of the bounded saturation entry point used by the VDG.
#[derive(Clone, Debug)]
pub struct BoundedSatResult {
    pub capped: bool,
    pub reason: Option<String>,
    pub iterations: u32,
    pub rule_applications: u64,
    pub nodes: usize,
}

impl EGraph {
    pub fn new(width: u32) -> EGraph {
        EGraph {
            width,
            nodes: Vec::with_capacity(4096),
            parent: Vec::with_capacity(4096),
            members: Vec::with_capacity(4096),
            hashcons: fx_map(4096),
            buckets: vec![Vec::new(); NUM_TAGS],
            rules: Vec::new(),
            rules_by_set: [Vec::new(), Vec::new(), Vec::new()],
            seen_learned: FxSet::with_hasher(FxBuild),
            deep: std::env::var("SOUL_DEEP_SAT").is_ok(),
            unions: 0,
            at_fixpoint: false,
            lattices: Vec::new(),
            lattice_unions: 0,
            lattice_epoch: 0,
            rule_applications: 0,
            node_budget: usize::MAX,
            budget_hit: false,
        }
    }

    pub fn width(&self) -> u32 {
        self.width
    }

    /// the row proxy for the cap valve: e-nodes resident in the arena
    pub fn rows(&self) -> usize {
        self.nodes.len()
    }

    /* ---------------- union-find ---------------- */

    fn find(&self, mut x: NodeId) -> ClassId {
        // plain iterative walk (read-only contexts); bulk compression
        // happens in find_mut on the mutable paths
        while self.parent[x as usize] != x {
            x = self.parent[x as usize];
        }
        x
    }

    fn find_mut(&mut self, mut x: NodeId) -> ClassId {
        // iterative two-pass path compression
        let mut root = x;
        while self.parent[root as usize] != root {
            root = self.parent[root as usize];
        }
        while self.parent[x as usize] != x {
            let next = self.parent[x as usize];
            self.parent[x as usize] = root;
            x = next;
        }
        root
    }

    /// union two classes. Winner: more members, tie → smaller id. The
    /// loser's member list is appended to the winner's (order preserved).
    fn union(&mut self, a: ClassId, b: ClassId) -> bool {
        if a == b {
            return false;
        }
        let ra = self.find_mut(a);
        let rb = self.find_mut(b);
        if ra == rb {
            return false;
        }
        let (win, lose) = {
            let la = self.members[ra as usize].len();
            let lb = self.members[rb as usize].len();
            if la != lb {
                if la > lb { (ra, rb) } else { (rb, ra) }
            } else if ra < rb {
                (ra, rb)
            } else {
                (rb, ra)
            }
        };
        self.parent[lose as usize] = win;
        let drained: Vec<NodeId> = std::mem::take(&mut self.members[lose as usize]);
        self.members[win as usize].extend(drained);
        self.unions += 1;
        true
    }

    fn make_node(&mut self, n: ENode) -> NodeId {
        if let Some(&id) = self.hashcons.get(&n) {
            return id;
        }
        let id = self.nodes.len() as NodeId;
        self.nodes.push(n);
        self.parent.push(id);
        self.members.push(vec![id]);
        self.hashcons.insert(n, id);
        self.buckets[tag_of(&n) as usize].push(id);
        id
    }

    /// class of a leaf constant (materializing it if absent)
    fn const_class(&mut self, c: i64) -> ClassId {
        self.make_node(ENode::Const(c))
    }

    /// class of a leaf argument (materializing it if absent)
    fn arg_class(&mut self, a: u32) -> ClassId {
        self.make_node(ENode::Arg(a))
    }

    /* ---------------- insertion / lookup ---------------- */

    /// insert a bridge tree as facts (children canonical through find).
    /// Errors on the two things the old text layer's parse would have
    /// rejected: unknown icmp predicates, unparseable constants.
    pub fn insert_tree(&mut self, n: &Node) -> Result<ClassId, String> {
        self.at_fixpoint = false; // new facts can re-open the saturation
        Ok(match n {
            Node::Arg { idx } => self.arg_class(*idx),
            Node::Const { v } => self.const_class(parse_raw_const(v)?),
            Node::Add { kids } => self.insert_bin(BinOp::Add, &kids.0, &kids.1)?,
            Node::Sub { kids } => self.insert_bin(BinOp::Sub, &kids.0, &kids.1)?,
            Node::Mul { kids } => self.insert_bin(BinOp::Mul, &kids.0, &kids.1)?,
            Node::Shl { kids } => self.insert_bin(BinOp::Shl, &kids.0, &kids.1)?,
            Node::LShr { kids } => self.insert_bin(BinOp::LShr, &kids.0, &kids.1)?,
            Node::AShr { kids } => self.insert_bin(BinOp::AShr, &kids.0, &kids.1)?,
            Node::And { kids } => self.insert_bin(BinOp::And, &kids.0, &kids.1)?,
            Node::Or { kids } => self.insert_bin(BinOp::Or, &kids.0, &kids.1)?,
            Node::Xor { kids } => self.insert_bin(BinOp::Xor, &kids.0, &kids.1)?,
            Node::Icmp { pred, kids } => {
                let p = Pred::from_name(pred).ok_or_else(|| format!("unknown icmp predicate \"{}\"", pred))?;
                let a = self.insert_tree(&kids.0)?;
                let b = self.insert_tree(&kids.1)?;
                self.make_node(ENode::Icmp(p, self.find(a), self.find(b)))
            }
            Node::Sel { kids } => {
                let a = self.insert_tree(&kids.0)?;
                let b = self.insert_tree(&kids.1)?;
                let c = self.insert_tree(&kids.2)?;
                self.make_node(ENode::Sel(self.find(a), self.find(b), self.find(c)))
            }
            Node::UDiv { kids } => self.insert_bin(BinOp::UDiv, &kids.0, &kids.1)?,
            Node::SDiv { kids } => self.insert_bin(BinOp::SDiv, &kids.0, &kids.1)?,
            Node::URem { kids } => self.insert_bin(BinOp::URem, &kids.0, &kids.1)?,
            Node::SRem { kids } => self.insert_bin(BinOp::SRem, &kids.0, &kids.1)?,
            // v2.27 — the alien intrinsics as first-class facts
            Node::Cttz { kids } => self.insert_un(UnOp::Cttz, kids)?,
            Node::Ctlz { kids } => self.insert_un(UnOp::Ctlz, kids)?,
            Node::Ctpop { kids } => self.insert_un(UnOp::Ctpop, kids)?,
            Node::ClMul { kids } => self.insert_bin(BinOp::ClMul, &kids.0, &kids.1)?,
            Node::Ovf { kids } => self.insert_bin(BinOp::Ovf, &kids.0, &kids.1)?,
        })
    }

    fn insert_un(&mut self, op: UnOp, a: &Node) -> Result<ClassId, String> {
        let ca = self.insert_tree(a)?;
        Ok(self.make_node(ENode::Un(op, self.find(ca))))
    }

    fn insert_bin(&mut self, op: BinOp, a: &Node, b: &Node) -> Result<ClassId, String> {
        let ca = self.insert_tree(a)?;
        let cb = self.insert_tree(b)?;
        Ok(self.make_node(ENode::Bin(op, self.find(ca), self.find(cb))))
    }

    /// canonical class of a tree that must already be resident (a fact or
    /// a saturation product). None = not present (the old extractor's
    /// program would have errored; the caller treats it as no candidates).
    pub fn lookup_class(&self, n: &Node) -> Option<ClassId> {
        let canon = self.canonical_enode(n)?;
        let id = *self.hashcons.get(&canon)?;
        Some(self.find(id))
    }

    fn canonical_enode(&self, n: &Node) -> Option<ENode> {
        Some(match n {
            Node::Arg { idx } => ENode::Arg(*idx),
            Node::Const { v } => ENode::Const(parse_raw_const(v).ok()?),
            Node::Add { kids } => ENode::Bin(BinOp::Add, self.lookup_class(&kids.0)?, self.lookup_class(&kids.1)?),
            Node::Sub { kids } => ENode::Bin(BinOp::Sub, self.lookup_class(&kids.0)?, self.lookup_class(&kids.1)?),
            Node::Mul { kids } => ENode::Bin(BinOp::Mul, self.lookup_class(&kids.0)?, self.lookup_class(&kids.1)?),
            Node::Shl { kids } => ENode::Bin(BinOp::Shl, self.lookup_class(&kids.0)?, self.lookup_class(&kids.1)?),
            Node::LShr { kids } => ENode::Bin(BinOp::LShr, self.lookup_class(&kids.0)?, self.lookup_class(&kids.1)?),
            Node::AShr { kids } => ENode::Bin(BinOp::AShr, self.lookup_class(&kids.0)?, self.lookup_class(&kids.1)?),
            Node::And { kids } => ENode::Bin(BinOp::And, self.lookup_class(&kids.0)?, self.lookup_class(&kids.1)?),
            Node::Or { kids } => ENode::Bin(BinOp::Or, self.lookup_class(&kids.0)?, self.lookup_class(&kids.1)?),
            Node::Xor { kids } => ENode::Bin(BinOp::Xor, self.lookup_class(&kids.0)?, self.lookup_class(&kids.1)?),
            Node::Icmp { pred, kids } => ENode::Icmp(
                Pred::from_name(pred)?,
                self.lookup_class(&kids.0)?,
                self.lookup_class(&kids.1)?,
            ),
            Node::Sel { kids } => ENode::Sel(
                self.lookup_class(&kids.0)?,
                self.lookup_class(&kids.1)?,
                self.lookup_class(&kids.2)?,
            ),
            Node::UDiv { kids } => ENode::Bin(BinOp::UDiv, self.lookup_class(&kids.0)?, self.lookup_class(&kids.1)?),
            Node::SDiv { kids } => ENode::Bin(BinOp::SDiv, self.lookup_class(&kids.0)?, self.lookup_class(&kids.1)?),
            Node::URem { kids } => ENode::Bin(BinOp::URem, self.lookup_class(&kids.0)?, self.lookup_class(&kids.1)?),
            Node::SRem { kids } => ENode::Bin(BinOp::SRem, self.lookup_class(&kids.0)?, self.lookup_class(&kids.1)?),
            Node::Cttz { kids } => ENode::Un(UnOp::Cttz, self.lookup_class(kids)?),
            Node::Ctlz { kids } => ENode::Un(UnOp::Ctlz, self.lookup_class(kids)?),
            Node::Ctpop { kids } => ENode::Un(UnOp::Ctpop, self.lookup_class(kids)?),
            Node::ClMul { kids } => ENode::Bin(BinOp::ClMul, self.lookup_class(&kids.0)?, self.lookup_class(&kids.1)?),
            Node::Ovf { kids } => ENode::Bin(BinOp::Ovf, self.lookup_class(&kids.0)?, self.lookup_class(&kids.1)?),
        })
    }

    /* ---------------- rebuild (canonicalization) ---------------- */

    /// re-canonicalize children of every e-node, deduping structurally
    /// equal nodes via union — the compacting pass that keeps the hashcons
    /// sound after unions. Runs to stability (bounded; monotone).
    fn rebuild(&mut self) {
        for _ in 0..8 {
            let before = self.unions;
            // v2.29 — FxMap at the old table's capacity: the fresh map
            // was a RandomState SipHash table rebuilt from zero capacity
            // every round (rehash-on-grow churn).
            let mut fresh: FxMap<ENode, NodeId> = fx_map(self.hashcons.len());
            let mut dups: Vec<(NodeId, NodeId)> = Vec::new();
            for id in 0..self.nodes.len() as NodeId {
                let canon = self.canonicalize_node(self.nodes[id as usize]);
                self.nodes[id as usize] = canon;
                match fresh.get(&canon) {
                    Some(&j) => dups.push((id, j)),
                    None => {
                        fresh.insert(canon, id);
                    }
                }
            }
            for (id, j) in dups {
                self.union(id, j);
            }
            self.hashcons = fresh;
            // v2.29 — the bucket rebuild is DELETED: a node's tag is a
            // pure function of its constructor (Arg/Const/Bin-op/…), and
            // canonicalize_node never changes a constructor — only the
            // child CLASS handles move. Buckets therefore stay correct
            // across every rebuild; the old clear+re-push of all ids
            // into 22 buckets per round was pure dead work. make_node
            // remains the single bucket-writer (append on insert).
            if self.unions == before {
                // rebuild converged — the v2.26 lattice fixpoint pass runs
                // HERE (the paste's placement: recomputed inside rebuild()).
                // One monotone forward pass to stability.
                self.recompute_lattices();
                break;
            }
        }
    }

    /// v2.26 — the known-bits lattice fixpoint. Monotone: knowledge only
    /// grows (meet), bounded by width bits per class, so it terminates
    /// in ≤ a few passes. Const classes are fully known; Arg classes are
    /// fully unknown; each Bin/Icmp/Sel class's lattice is the transfer
    /// of its canonical member enodes' input lattices.
    fn recompute_lattices(&mut self) {
        let n = self.members.len();
        if self.lattices.len() != n {
            self.lattices.resize(n, Lattice { zeros: 0, ones: 0 });
        }
        let mask = width_mask(self.width);
        for _ in 0..4 {
            let mut changed = false;
            for id in 0..n as ClassId {
                if self.members[id as usize].is_empty() {
                    continue;
                }
                let newlat = self.class_lattice(id, mask);
                if newlat != self.lattices[id as usize] {
                    self.lattices[id as usize] = newlat;
                    changed = true;
                }
            }
            if !changed {
                break;
            }
        }
    }

    /// one class's lattice from its member enodes (bottom-up transfer,
    /// children through their classes' current lattices)
    fn class_lattice(&self, cls: ClassId, mask: u64) -> Lattice {
        let mut acc: Option<Lattice> = None;
        for &nid in &self.members[cls as usize] {
            let lat = match self.nodes[nid as usize] {
                ENode::Arg(_) => Lattice { zeros: 0, ones: 0 }, // unknown
                ENode::Const(c) => {
                    let v = (c as u64) & mask;
                    Lattice { zeros: !v & mask, ones: v }
                }
                ENode::Bin(op, a, b) => {
                    let la = self.lattices.get(a as usize).copied().unwrap_or(Lattice { zeros: 0, ones: 0 });
                    let lb = self.lattices.get(b as usize).copied().unwrap_or(Lattice { zeros: 0, ones: 0 });
                    // v2.26 — Shl/LShr with a CONSTANT amount is exactly
                    // knowable (the structural fact the demanded-bits rule
                    // needs: x << c has c provable zero bits at the bottom)
                    let bconst = self.class_const(b);
                    match (op, bconst) {
                        (BinOp::Shl, Some(c)) if c < self.width as u64 => {
                            let sh = c as u32;
                            Lattice {
                                ones: 0,
                                zeros: ((la.zeros << sh) | ((1u64 << sh) - 1)) & mask,
                            }
                        }
                        (BinOp::LShr, Some(c)) if c < self.width as u64 => {
                            let sh = c as u32;
                            Lattice { ones: la.ones >> sh, zeros: la.zeros >> sh }
                        }
                        _ => Self::binop_lattice(op, la, lb, mask),
                    }
                }
                ENode::Icmp(..) => {
                    // boolean domain: only bit 0 live
                    Lattice { zeros: mask & !1, ones: 0 }
                }
                // v2.27 — the unary intrinsics stay conservative (ctpop's
                // ≤-width bound is a future refinement, not a soundness gap)
                ENode::Un(..) => Lattice { zeros: 0, ones: 0 },
                ENode::Sel(..) => {
                    // select's VALUE domain is its non-condition arms; the
                    // condition's own bits do not transfer — conservative:
                    // unknown until a sign_bits-style tier exists
                    Lattice { zeros: 0, ones: 0 }
                }
            };
            acc = Some(match acc {
                None => lat,
                Some(prev) => Lattice::meet(prev, lat),
            });
        }
        acc.unwrap_or(Lattice { zeros: 0, ones: 0 })
    }

    /// the per-op transfer over two input lattices (structural, sound)
    fn binop_lattice(op: BinOp, a: Lattice, b: Lattice, mask: u64) -> Lattice {
        match op {
            BinOp::And => Lattice { ones: a.ones & b.ones, zeros: a.zeros | b.zeros },
            BinOp::Or => Lattice { ones: a.ones | b.ones, zeros: a.zeros & b.zeros },
            BinOp::Xor => Lattice {
                ones: a.ones & b.zeros,
                zeros: (a.ones & b.ones) | (a.zeros & b.zeros),
            },
            BinOp::Add | BinOp::Sub => {
                // low bit survives only when both sides' bit0 is known-zero
                let low = (a.zeros & 1) != 0 && (b.zeros & 1) != 0;
                Lattice { ones: 0, zeros: if low { 1 } else { 0 } }
            }
            BinOp::Mul => Lattice { ones: 0, zeros: 0 }, // meet-of-trailing-zeros omitted: conservative
            BinOp::Shl => Lattice { ones: 0, zeros: 0 },
            BinOp::LShr | BinOp::AShr => Lattice { ones: 0, zeros: 0 },
            BinOp::UDiv | BinOp::SDiv | BinOp::URem | BinOp::SRem => Lattice { zeros: 0, ones: 0 },
            // v2.27 — the alien pair: no structural bit facts yet
            BinOp::ClMul | BinOp::Ovf => Lattice { zeros: 0, ones: 0 },
        }
    }

    fn canonicalize_node(&self, n: ENode) -> ENode {
        match n {
            ENode::Arg(_) | ENode::Const(_) => n,
            ENode::Bin(op, a, b) => ENode::Bin(op, self.find(a), self.find(b)),
            ENode::Icmp(p, a, b) => ENode::Icmp(p, self.find(a), self.find(b)),
            ENode::Sel(a, b, c) => ENode::Sel(self.find(a), self.find(b), self.find(c)),
            ENode::Un(op, a) => ENode::Un(op, self.find(a)),
        }
    }

    /* ---------------- rule compilation ---------------- */

    /// compile the FULL rule inventory for this width: the static axiom
    /// library (1:1 with the text layer's `rules_text`), the generated
    /// strength-reduction rules (per occurring j) and sub-const-neg rules
    /// (per occurring c), and the learned library (width-filtered,
    /// structurally deduped — the second layer of the three-layer dedup:
    /// the engine never states one rule twice, no matter what the caller
    /// passes in).
    pub fn compile_rules(
        &mut self,
        roots: &[crate::job::RootInput],
        learned: &[crate::job::LearnedRule],
    ) -> Result<(), String> {
        let w = self.width;
        let m = width_mask(w);
        let ones = m as i64;
        let w1 = (w - 1) as i64;
        let v = |i: u32| Pat::Var(i);
        let k = |c: i64| Pat::Const(c);
        let bin = |op: BinOp, a: Pat, b: Pat| Pat::Bin(op, Box::new(a), Box::new(b));
        let icmp = |p: Pred, a: Pat, b: Pat| Pat::Icmp(p, Box::new(a), Box::new(b));
        let sel = |a: Pat, b: Pat, c: Pat| Pat::Sel(Box::new(a), Box::new(b), Box::new(c));

        let mut rs: Vec<(Ruleset, Rule)> = Vec::new();
        macro_rules! axiom {
            ($l:expr, $r:expr) => {
                rs.push((Ruleset::Axioms, Rule { lhs: $l, rhs: $r }))
            };
        }
        macro_rules! shift {
            ($l:expr, $r:expr) => {
                rs.push((Ruleset::Shift, Rule { lhs: $l, rhs: $r }))
            };
        }

        // ---- commutativity (5) ----
        for op in [BinOp::Add, BinOp::Mul, BinOp::And, BinOp::Or, BinOp::Xor] {
            axiom!(bin(op, v(0), v(1)), bin(op, v(1), v(0)));
        }
        // ---- associativity (5) ----
        for op in [BinOp::Add, BinOp::Mul, BinOp::And, BinOp::Or, BinOp::Xor] {
            axiom!(bin(op, bin(op, v(0), v(1)), v(2)), bin(op, v(0), bin(op, v(1), v(2))));
        }
        // ---- identity (6) ----
        axiom!(bin(BinOp::Add, v(0), k(0)), v(0));
        axiom!(bin(BinOp::Sub, v(0), k(0)), v(0));
        axiom!(bin(BinOp::Mul, v(0), k(1)), v(0));
        axiom!(bin(BinOp::And, v(0), k(ones)), v(0));
        axiom!(bin(BinOp::Or, v(0), k(0)), v(0));
        axiom!(bin(BinOp::Xor, v(0), k(0)), v(0));
        // ---- annihilation (3) ----
        axiom!(bin(BinOp::Mul, v(0), k(0)), k(0));
        axiom!(bin(BinOp::And, v(0), k(0)), k(0));
        axiom!(bin(BinOp::Or, v(0), k(ones)), k(ones));
        // ---- idempotence (2) ----
        axiom!(bin(BinOp::And, v(0), v(0)), v(0));
        axiom!(bin(BinOp::Or, v(0), v(0)), v(0));
        // ---- cancellation (3) ----
        axiom!(bin(BinOp::Xor, bin(BinOp::Xor, v(0), v(1)), v(1)), v(0));
        axiom!(bin(BinOp::Xor, v(0), v(0)), k(0));
        axiom!(bin(BinOp::Sub, v(0), v(0)), k(0));
        // ---- absorption (2) ----
        axiom!(bin(BinOp::Add, bin(BinOp::Sub, v(0), v(1)), v(1)), v(0));
        axiom!(bin(BinOp::Sub, bin(BinOp::Add, v(0), v(1)), v(1)), v(0));
        // ---- factoring: reverse distributivity (1) ----
        axiom!(
            bin(BinOp::Add, bin(BinOp::Mul, v(0), v(1)), bin(BinOp::Mul, v(0), v(2))),
            bin(BinOp::Mul, v(0), bin(BinOp::Add, v(1), v(2)))
        );
        // ---- domain axiom: branchless |x| ----
        axiom!(
            sel(icmp(Pred::Slt, v(0), k(0)), bin(BinOp::Sub, k(0), v(0)), v(0)),
            bin(
                BinOp::Sub,
                bin(BinOp::Xor, v(0), bin(BinOp::AShr, v(0), k(w1))),
                bin(BinOp::AShr, v(0), k(w1))
            )
        );

        // ---- generated strength reduction (per occurring j) ----
        for j in shift_amounts(roots, w) {
            let p = ((1u128 << j) as u64 & m) as i64;
            let kk = (((1u128 << j) + 1) as u64 & m) as i64;
            shift!(bin(BinOp::Mul, v(0), k(p)), bin(BinOp::Shl, v(0), k(j as i64)));
            shift!(bin(BinOp::Shl, v(0), k(j as i64)), bin(BinOp::Mul, v(0), k(p)));
            shift!(bin(BinOp::Add, bin(BinOp::Shl, v(0), k(j as i64)), v(0)), bin(BinOp::Mul, v(0), k(kk)));
            shift!(bin(BinOp::Mul, v(0), k(kk)), bin(BinOp::Add, bin(BinOp::Shl, v(0), k(j as i64)), v(0)));
        }
        // ---- generated sub-const-neg (per occurring sub constant) ----
        for c in sub_consts(roots, w) {
            let nc = (c.wrapping_neg() & m) as i64;
            shift!(bin(BinOp::Sub, v(0), k(c as i64)), bin(BinOp::Add, v(0), k(nc)));
        }

        // ---- learned rules (width-filtered, structurally deduped) ----
        for r in learned {
            if r.width != w {
                continue;
            }
            let lhs = Pat::from_node(&r.lhs)?;
            let rhs = Pat::from_node(&r.rhs)?;
            // degenerate guards: a bare-variable or constant LHS cannot
            // head-match (and would be semantically vacuous)
            if matches!(lhs, Pat::Var(_) | Pat::Const(_) | Pat::Arg(_)) {
                continue;
            }
            let key = (lhs.key(), rhs.key());
            if !self.seen_learned.insert(key) {
                continue;
            }
            rs.push((Ruleset::Learned, Rule { lhs, rhs }));
        }

        if !rs.is_empty() {
            self.at_fixpoint = false; // new rules can re-open the graph
        }
        self.rules = rs;
        // v2.29 — the per-ruleset rule index, built ONCE per compile (the
        // old run_round re-collected it and deep-cloned every Rule — Pat
        // trees with Box children — on EVERY saturation round).
        self.rules_by_set = [Vec::new(), Vec::new(), Vec::new()];
        for (i, (set, _)) in self.rules.iter().enumerate() {
            let idx = match set {
                Ruleset::Axioms => 0,
                Ruleset::Shift => 1,
                Ruleset::Learned => 2,
            };
            self.rules_by_set[idx].push(i);
        }
        Ok(())
    }

    /* ---------------- matching ---------------- */

    /// does `class` contain the leaf constant c? (member-correct: the
    /// literal matches iff SOME member of the class IS the literal —
    /// vertical integration point #3)
    fn class_has_const(&self, class: ClassId, c: i64) -> bool {
        match self.hashcons.get(&ENode::Const(c)) {
            Some(&id) => self.find(id) == class,
            None => false,
        }
    }

    /// match a sub-pattern against a CLASS (the pattern's position binds
    /// to a class; structure matches SOME member of it)
    fn match_pat(&self, class: ClassId, pat: &Pat, binds: &mut Vec<Option<ClassId>>) -> bool {
        match pat {
            Pat::Var(i) => {
                let slot = &mut binds[*i as usize];
                match slot {
                    Some(c) => *c == class,
                    None => {
                        *slot = Some(class);
                        true
                    }
                }
            }
            Pat::Const(c) => self.class_has_const(class, *c),
            Pat::Arg(a) => match self.hashcons.get(&ENode::Arg(*a)) {
                Some(&id) => self.find(id) == class,
                None => false,
            },
            Pat::Bin(op, a, b) => {
                // member scan (not the global bucket): the pattern matches
                // the class iff SOME MEMBER has the structure — O(|class|),
                // not O(|bucket|)
                for &nid in &self.members[class as usize] {
                    if let ENode::Bin(q, ca, cb) = self.nodes[nid as usize] {
                        if q != *op {
                            continue;
                        }
                        if self.match_pat(self.find(ca), a, binds) && self.match_pat(self.find(cb), b, binds) {
                            return true;
                        }
                    }
                }
                false
            }
            Pat::Icmp(p, a, b) => {
                for &nid in &self.members[class as usize] {
                    if let ENode::Icmp(q, ca, cb) = self.nodes[nid as usize] {
                        if q != *p {
                            continue;
                        }
                        if self.match_pat(self.find(ca), a, binds) && self.match_pat(self.find(cb), b, binds) {
                            return true;
                        }
                    }
                }
                false
            }
            Pat::Sel(a, b, c) => {
                for &nid in &self.members[class as usize] {
                    if let ENode::Sel(ca, cb, cc) = self.nodes[nid as usize] {
                        if self.match_pat(self.find(ca), a, binds)
                            && self.match_pat(self.find(cb), b, binds)
                            && self.match_pat(self.find(cc), c, binds)
                        {
                            return true;
                        }
                    }
                }
                false
            }
            // v2.27 — the unary intrinsics' member scan
            Pat::Un(op, a) => {
                for &nid in &self.members[class as usize] {
                    if let ENode::Un(q, ca) = self.nodes[nid as usize] {
                        if q != *op {
                            continue;
                        }
                        if self.match_pat(self.find(ca), a, binds) {
                            return true;
                        }
                    }
                }
                false
            }
        }
    }

    fn op_to_tag(op: BinOp) -> OpTag {
        match op {
            BinOp::Add => OpTag::Add,
            BinOp::Sub => OpTag::Sub,
            BinOp::Mul => OpTag::Mul,
            BinOp::Shl => OpTag::Shl,
            BinOp::LShr => OpTag::LShr,
            BinOp::AShr => OpTag::AShr,
            BinOp::And => OpTag::And,
            BinOp::ClMul => OpTag::ClMul,
            BinOp::Ovf => OpTag::Ovf,
            BinOp::Or => OpTag::Or,
            BinOp::Xor => OpTag::Xor,
            BinOp::UDiv => OpTag::UDiv,
            BinOp::SDiv => OpTag::SDiv,
            BinOp::URem => OpTag::URem,
            BinOp::SRem => OpTag::SRem,
        }
    }

    /// apply every match of one rule (deterministic: bucket order),
    /// two-phase: matches are collected against the pre-rule state, then
    /// the unions apply (monotone — phase order cannot lose a match the
    /// snapshot semantics would find at the next round anyway, and this
    /// is exactly how the text layer's step behaved).
    /// v2.34 WASM plane — wasm32-unknown-unknown has no wall clock
    /// (Instant::now is unimplemented there and panics). The deadline
    /// fuse becomes a no-op comparison: saturation still terminates by
    /// its own iteration CAPs (every loop is bounded — the fuse is a
    /// belt-and-suspenders valve, never the only stop). The engine's
    /// outputs are therefore CAP-driven on wasm, clock-driven on native
    /// — with the demo corpus both converge before either valve trips,
    /// so the results are bit-identical (verified: wasm parity driver).
    #[inline(always)]
    fn deadline_tripped(deadline: &Instant) -> bool {
        // the wasm Instant is the never-moving fake — the comparison is
        // constant-false there, so the fuse is off and the CAPs rule
        crate::wasmtime::Instant::now() >= *deadline
    }

    fn apply_rule(&mut self, rule: &Rule, deadline: &Instant, rs_name: &str) -> Result<bool, String> {
        let nvars = rule.lhs.nvars().max(rule.rhs.nvars()) as usize;
        let mut changed = false;
        let head_tag = match &rule.lhs {
            Pat::Bin(op, _, _) => Self::op_to_tag(*op),
            Pat::Icmp(..) => OpTag::Icmp,
            Pat::Sel(..) => OpTag::Sel,
            // v2.27 — unary rules route to their own tag buckets
            Pat::Un(op, _) => match op {
                UnOp::Cttz => OpTag::Cttz,
                UnOp::Ctlz => OpTag::Ctlz,
                UnOp::Ctpop => OpTag::Ctpop,
            },
            _ => return Ok(false), // guarded at compile; defensive here
        };
        // phase 1 — scan (immutable; index-based bucket walk, no clone,
        // the binds vector REUSED across candidates — zero allocation in
        // the scan loop)
        let mut binds: Vec<Option<ClassId>> = vec![None; nvars.max(1)];
        // v2.29 — two parallel arrays instead of Vec<(ClassId, Vec<..>)>:
        // the old matched.clone()'d the whole binds Vec per hit (a fresh
        // allocation per match — the flood bound is 100k matches).
        let mut matched_heads: Vec<ClassId> = Vec::new();
        let mut matched_binds: Vec<Option<ClassId>> = Vec::new();
        {
            let bucket = &self.buckets[head_tag as usize];
            let mut checked = 0u32;
            'scan: for i in 0..bucket.len() {
                let nid = bucket[i];
                checked += 1;
                if checked % 512 == 0 && Self::deadline_tripped(deadline) {
                    return Err(format!("wall-clock budget hit in ruleset {}", rs_name));
                }
                for b in binds.iter_mut() {
                    *b = None;
                }
                let m = self.find(nid);
                let (ca, cb, cc) = match self.nodes[nid as usize] {
                    ENode::Bin(_, a, b) => (a, b, 0),
                    ENode::Icmp(_, a, b) => (a, b, 0),
                    ENode::Sel(a, b, c) => (a, b, c),
                    _ => continue,
                };
                let ok = match &rule.lhs {
                    Pat::Bin(op, a, b) => {
                        matches!(self.nodes[nid as usize], ENode::Bin(q, _, _) if q == *op)
                            && self.match_pat(self.find(ca), a, &mut binds)
                            && self.match_pat(self.find(cb), b, &mut binds)
                    }
                    Pat::Icmp(p, a, b) => {
                        matches!(self.nodes[nid as usize], ENode::Icmp(q, _, _) if q == *p)
                            && self.match_pat(self.find(ca), a, &mut binds)
                            && self.match_pat(self.find(cb), b, &mut binds)
                    }
                    Pat::Sel(a, b, c) => {
                        matches!(self.nodes[nid as usize], ENode::Sel(..))
                            && self.match_pat(self.find(ca), a, &mut binds)
                            && self.match_pat(self.find(cb), b, &mut binds)
                            && self.match_pat(self.find(cc), c, &mut binds)
                    }
                    _ => false,
                };
                if ok {
                    matched_heads.push(m);
                    matched_binds.extend_from_slice(&binds);
                    if matched_heads.len() >= 100_000 {
                        break 'scan; // match flood bound (defensive)
                    }
                }
            }
        }
        // phase 2 — build + union (the binds matrix slices per match)
        for (mi, &m) in matched_heads.iter().enumerate() {
            let b: &[Option<ClassId>] =
                &matched_binds[mi * binds.len()..(mi + 1) * binds.len()];
            if self.nodes.len() >= self.node_budget {
                self.budget_hit = true;
                break;
            }
            let built = self.build_pat(&rule.rhs, b);
            if self.union(m, built) {
                self.rule_applications += 1;
                changed = true;
            }
        }
        Ok(changed)
    }

    /// build the RHS enode from bound classes (materializing leaves)
    fn build_pat(&mut self, pat: &Pat, binds: &[Option<ClassId>]) -> ClassId {
        match pat {
            Pat::Var(i) => binds[*i as usize].unwrap_or(0),
            Pat::Const(c) => self.const_class(*c),
            Pat::Arg(a) => self.arg_class(*a),
            Pat::Bin(op, a, b) => {
                let ca = self.build_pat(a, binds);
                let cb = self.build_pat(b, binds);
                self.make_node(ENode::Bin(*op, self.find(ca), self.find(cb)))
            }
            Pat::Icmp(p, a, b) => {
                let ca = self.build_pat(a, binds);
                let cb = self.build_pat(b, binds);
                self.make_node(ENode::Icmp(*p, self.find(ca), self.find(cb)))
            }
            Pat::Sel(a, b, c) => {
                let ca = self.build_pat(a, binds);
                let cb = self.build_pat(b, binds);
                let cc = self.build_pat(c, binds);
                self.make_node(ENode::Sel(self.find(ca), self.find(cb), self.find(cc)))
            }
            Pat::Un(op, a) => {
                let ca = self.build_pat(a, binds);
                self.make_node(ENode::Un(*op, self.find(ca)))
            }
        }
    }

    /* ---------------- saturation ---------------- */
    /// the saturation plan under the iteration caps + wall-clock + row
    /// caps. Returns (yielded, note) — the engine-side contract unchanged
    /// from the text layer (same note strings, same valve semantics).
    ///
    /// A complete plan pass that unions nothing leaves the graph at the
    /// TRUE fixpoint (monotone rules, no external inputs) — `at_fixpoint`
    /// records that so vacuous later slices skip their full no-op scans
    /// (the facts were all asserted up front; a saturated graph cannot
    /// grow from re-saturating).
    /// v2.26 — the known-bits lattice's rewrite round: three rules,
    /// fired by UNION (indistinguishable from an axiom downstream: same
    /// extraction, same cost model, same zero-trust). Bucket-ascending,
    /// deterministic, O(nodes). The CLASS-WIDE complement to bits.rs's
    /// per-node plane — a fact needs only ONE of the two to fire.
    ///
    ///   1. x & m → x        m's lattice is fully known and every bit x
    ///                       can reach is kept by m (demanded-bits drop)
    ///   2. x | y → x ^ y     the classes' known-ones are disjoint
    ///   3. icmp ult/ugt x c → const-class(0/1)  the lattices prove the
    ///                       comparison's outcome for EVERY reachable value
    fn lattice_round(&mut self) -> bool {
        let mask = width_mask(self.width);
        // the lattice must reflect the CURRENT graph state before any
        // read: saturate's plan loop calls this BEFORE the first rebuild
        // of this plan pass (rebuild runs at the END of the pass), so the
        // fresh compute happens here — monotone, cheap, in sync with the
        // unions the previous round made.
        if self.lattices.len() != self.members.len() || self.unions != self.lattice_epoch {
            self.recompute_lattices();
            self.lattice_epoch = self.unions;
        }
        let mut fired: Vec<(NodeId, ClassId)> = Vec::new();
        // v2.29 — the three bucket scans: the buckets are id lists (Copy
        // u32s); each scan copies its bucket into ONE reusable buffer
        // (the old code cloned the bucket Vec on EVERY lattice round just
        // to appease the borrow checker around the &mut make_node /
        // const_class calls — a full Vec alloc per bucket per round).
        let mut scan: Vec<NodeId> = Vec::new();
        // And-tag bucket: rule 1
        scan.clear();
        scan.extend_from_slice(&self.buckets[OpTag::And as usize]);
        for i in 0..scan.len() {
            let nid = scan[i];
            if let ENode::Bin(BinOp::And, a, b) = self.nodes[nid as usize] {
                let m = self.find(nid);
                let _ = m;
                let la = self.find(a);
                let lb = self.find(b);
                let (mask_cls, x_cls) = if let Some(v) = self.class_const(lb) {
                    (v, la)
                } else if let Some(v) = self.class_const(la) {
                    (v, lb)
                } else {
                    continue;
                };
                let mv = mask & mask_cls;
                if mv == mask {
                    // full mask: x & all-ones → x
                    fired.push((nid, x_cls));
                    continue;
                }
                if mv == 0 {
                    // x & 0 → 0
                    let zero = self.const_class(0);
                    fired.push((nid, zero));
                    continue;
                }
                // partial mask: sound iff every bit x can set is kept:
                // unknown(x) ⊆ m AND ones(x) ⊆ m
                if let Some(xl) = self.lattices.get(x_cls as usize).copied() {
                    if (xl.unknown(mask) | xl.ones) & !mv == 0 {
                        fired.push((nid, x_cls));
                        continue;
                    }
                }
            }
        }
        // Or-tag bucket: rule 2 (disjoint or → xor)
        scan.clear();
        scan.extend_from_slice(&self.buckets[OpTag::Or as usize]);
        for i in 0..scan.len() {
            let nid = scan[i];
            if let ENode::Bin(BinOp::Or, a, b) = self.nodes[nid as usize] {
                let la = self.find(a);
                let lb = self.find(b);
                if la == lb {
                    continue; // x | x handled by axioms
                }
                let xa = self.lattices.get(la as usize).copied().unwrap_or(Lattice { zeros: 0, ones: 0 });
                let xb = self.lattices.get(lb as usize).copied().unwrap_or(Lattice { zeros: 0, ones: 0 });
                // disjoint provably: no bit can be 1 in both (a 1 in an
                // unknown of one side could collide with anything set
                // on the other side)
                let collide = (xa.ones | xa.unknown(mask)) & (xb.ones | xb.unknown(mask));
                if collide == 0
                    && (xa.ones | xa.unknown(mask)) != 0
                    && (xb.ones | xb.unknown(mask)) != 0
                {
                    let x = self.make_node(ENode::Bin(BinOp::Xor, la, lb));
                    fired.push((nid, self.find(x)));
                }
            }
        }
        // Icmp-tag bucket: rule 3 (impossible comparisons fold)
        scan.clear();
        scan.extend_from_slice(&self.buckets[OpTag::Icmp as usize]);
        for i in 0..scan.len() {
            let nid = scan[i];
            if let ENode::Icmp(p, a, b) = self.nodes[nid as usize] {
                let la = self.find(a);
                let lb = self.find(b);
                let Some(c) = self.class_const(lb) else { continue };
                let c = c & mask;
                let xl = self.lattices.get(la as usize).copied().unwrap_or(Lattice { zeros: 0, ones: 0 });
                let max_x = xl.ones | xl.unknown(mask);
                let min_x = xl.ones;
                let target: Option<u64> = match p {
                    Pred::Ult => {
                        if min_x >= c && c > 0 { Some(0) }         // x ≥ min_x ≥ c ⟹ never < c
                        else if max_x < c { Some(1) }              // x ≤ max_x < c ⟹ always < c
                        else { None }
                    }
                    Pred::Ule => {
                        if min_x > c { Some(0) }
                        else if max_x <= c { Some(1) }
                        else { None }
                    }
                    Pred::Ugt => {
                        if min_x > c { Some(1) }
                        else if max_x <= c { Some(0) }
                        else { None }
                    }
                    Pred::Uge => {
                        // min(x) = ones(x) is a LOWER bound: min ≥ c
                        // (with c > 0, else trivial) ⟹ always true
                        if min_x >= c && c > 0 { Some(1) }
                        else if max_x < c { Some(0) }
                        else { None }
                    }
                    _ => None,
                };
                if let Some(v) = target {
                    let t = self.const_class(v as i64);
                    fired.push((nid, t));
                }
            }
        }
        // apply (all unions through the standard path — census + signals)
        let mut changed = false;
        for (nid, target) in fired {
            let m = self.find(nid);
            if self.union(m, target) {
                self.lattice_unions += 1;
                changed = true;
            }
        }
        changed
    }

    /// the class's constant value if it is (or was unioned with) a Const
    /// class — reads through members (post-rebuild: canonical members
    /// hold the surviving enode)
    fn class_const(&self, cls: ClassId) -> Option<u64> {
        for &nid in &self.members[cls as usize] {
            if let ENode::Const(c) = self.nodes[nid as usize] {
                return Some(c as u64);
            }
        }
        None
    }

    /// v2.26 — lattice-derived unions this graph's saturation performed
    /// (the known-bits class-plane census)
    pub fn lattice_unions(&self) -> u64 {
        self.lattice_unions
    }

    /// E10.1 — bounded saturation for the VDG: hard iteration cap, hard
    /// e-node budget and a wall-clock deadline. Returns capped=true (never
    /// a proof) when any cap trips. Does not mutate the old `saturate` path.
    pub fn saturate_bounded(
        &mut self,
        deadline: Instant,
        max_iters: u32,
        max_nodes: usize,
    ) -> BoundedSatResult {
        let start_apps = self.rule_applications;
        let result = |capped: bool, reason: Option<String>, iterations: u32, apps: u64, nodes: usize| {
            BoundedSatResult { capped, reason, iterations, rule_applications: apps, nodes }
        };
        if self.rows() > max_nodes {
            return result(true, Some(format!("node budget {} exceeded", max_nodes)), 0, 0, self.rows());
        }
        if self.at_fixpoint {
            return result(false, None, 0, 0, self.rows());
        }
        self.node_budget = max_nodes;
        self.budget_hit = false;
        let mut iterations = 0u32;
        let mut capped_reason: Option<String> = None;
        for _ in 0..max_iters {
            iterations += 1;
            if Self::deadline_tripped(&deadline) {
                capped_reason = Some("wall-clock budget hit".to_string());
                break;
            }
            let mut any_change = false;
            if self.lattice_round() {
                any_change = true;
            }
            if self.rows() > max_nodes || self.budget_hit {
                capped_reason = Some(format!("node budget {} exceeded", max_nodes));
                break;
            }
            for (rs, name) in [
                (Ruleset::Axioms, "axioms"),
                (Ruleset::Shift, "shift"),
                (Ruleset::Learned, "learned"),
            ] {
                if Self::deadline_tripped(&deadline) {
                    capped_reason = Some(format!("wall-clock budget hit in ruleset {}", name));
                    break;
                }
                match self.run_round(rs, name, &deadline) {
                    Err(note) => {
                        capped_reason = Some(note);
                        break;
                    }
                    Ok(changed) => {
                        if changed {
                            any_change = true;
                        }
                    }
                }
                if self.rows() > max_nodes || self.budget_hit {
                    capped_reason = Some(format!("node budget {} exceeded", max_nodes));
                    break;
                }
            }
            if capped_reason.is_some() {
                break;
            }
            if !any_change {
                self.at_fixpoint = true;
                break;
            }
        }
        if capped_reason.is_none() && max_iters == 0 {
            capped_reason = Some("iteration budget 0 exceeded".to_string());
        }
        let capped = capped_reason.is_some();
        if !capped {
            self.rebuild();
        }
        let apps = self.rule_applications.saturating_sub(start_apps);
        self.node_budget = usize::MAX;
        self.budget_hit = false;
        result(capped, capped_reason, iterations, apps, self.rows())
    }

    pub fn saturate(&mut self, deadline: Instant) -> (bool, Option<String>) {
        if self.at_fixpoint {
            return (false, None); // provably vacuous slice
        }
        let (caps, plan_loops): ([(Ruleset, &'static str, u32); 3], u32) = if self.deep {
            (
                [
                    (Ruleset::Axioms, "axioms", DEEP_CAP),
                    (Ruleset::Shift, "shift", DEEP_CAP),
                    (Ruleset::Learned, "learned", DEEP_CAP),
                ],
                DEEP_PLAN_LOOPS,
            )
        } else {
            (
                [
                    (Ruleset::Axioms, "axioms", CAP_AXIOMS),
                    (Ruleset::Shift, "shift", CAP_SHIFT),
                    (Ruleset::Learned, "learned", CAP_LEARNED),
                ],
                1,
            )
        };
        for _plan in 0..plan_loops {
            let mut any_change = false;
            // v2.26 — the lattice round runs FIRST in every plan pass
            // (ruleset-free; pure lattice-driven unions). Its rewrites
            // are the same three unlocks the sibling line's v2.20 had;
            // soundness rests on the lattice transfer, pinned by gates.
            if self.lattice_round() {
                any_change = true;
            }
            for (rs, name, cap) in caps {
                for _ in 0..cap {
                    if Self::deadline_tripped(&deadline) {
                        return (true, Some(format!("wall-clock budget hit in ruleset {}", name)));
                    }
                    match self.run_round(rs, name, &deadline) {
                        Err(note) => return (true, Some(note)),
                        Ok(false) => break, // ruleset saturated — early exit (point #4)
                        Ok(true) => any_change = true,
                    }
                }
                if self.rows() > ROW_CAP * 4 {
                    // mid-plan runaway guard (stale-tolerant matching can
                    // carry duplicate nodes before the compacting rebuild)
                    return (true, Some(format!("row cap {} exceeded after saturation", ROW_CAP)));
                }
            }
            if !any_change {
                self.at_fixpoint = true;
                break; // a full plan made no union: the graph is saturated
            }
        }
        // one canonicalizing rebuild per saturate — compaction for the
        // extraction's lookups (matching itself is stale-tolerant)
        self.rebuild();
        if self.rows() > ROW_CAP {
            // the honest, compacted count — the valve the text layer had
            return (true, Some(format!("row cap {} exceeded after saturation", ROW_CAP)));
        }
        (false, None)
    }

    /// one round of a ruleset: apply every match of every rule (compile
    /// order). Monotone — the round's result is order-independent at the
    /// fixpoint; the order fixes the determinism of the path there. The
    /// canonicalizing rebuild runs ONCE per saturate (matching is
    /// stale-tolerant: every enode producer canonicalizes its children
    /// through find at creation, and every consumer canonicalizes on
    /// read — rebuild is compaction, not correctness).
    fn run_round(&mut self, rs: Ruleset, name: &'static str, deadline: &Instant) -> Result<bool, String> {
        let mut changed = false;
        // v2.29 — the pre-built rule index + take/apply/put-back: the old
        // code re-collected indices into a Vec<usize> per round and
        // CLONED every rule (`self.rules[i].1.clone()`) before applying.
        // Rules are never added during saturation (compile_rules is the
        // only writer), so the take/put-back pair is sound and the clone
        // is gone.
        let set_idx = match rs {
            Ruleset::Axioms => 0,
            Ruleset::Shift => 1,
            Ruleset::Learned => 2,
        };
        let idx: Vec<usize> = self.rules_by_set[set_idx].clone();
        for i in idx {
            if Instant::now() >= *deadline {
                return Err(format!("wall-clock budget hit in ruleset {}", name));
            }
            let rule = std::mem::replace(&mut self.rules[i].1, Rule { lhs: Pat::Var(0), rhs: Pat::Var(0) });
            let applied = self.apply_rule(&rule, deadline, name)?;
            self.rules[i].1 = rule;
            if applied {
                changed = true;
            }
        }
        Ok(changed)
    }

    /* ---------------- diagnostics ---------------- */

    pub fn rule_count(&self) -> usize {
        self.rules.len()
    }

    pub fn class_count(&self) -> usize {
        (0..self.nodes.len() as NodeId).filter(|&i| self.find(i) == i).count()
    }

    /* ---------------- extraction (vertical integration point #1) ----- */

    /// candidate trees of the root's e-class under the unified cost10
    /// table: the k cheapest trees (k-best, depth-bounded — cyclic
    /// classes have infinite tree languages), plus one greedy completion
    /// per class member. Deduped, deterministic order. The bridge re-ranks
    /// these with the DAG-aware cost10 + Pareto gate and picks the winner
    /// — extraction breadth 64 + member completions vs the text layer's
    /// best + 8 variants.
    pub fn extract_candidates(&self, root: &Node) -> Vec<Node> {
        let class = match self.lookup_class(root) {
            Some(c) => c,
            None => return Vec::new(),
        };
        let mut ex = Extractor {
            g: self,
            memo: fx_map(64),
            needed: fx_map(64),
        };
        let mut out: Vec<Node> = Vec::new();
        // v2.29 — FxSet: the SipHash dedup of whole Node trees (String
        // payloads, Rc pairs) was a visible profile line; FxHash hashes
        // the same bytes at a fraction of the cost. Only membership is
        // read — insertion order is irrelevant here.
        let mut seen: FxSet<Node> = FxSet::with_hasher(FxBuild);

        // (a) the k cheapest trees of the class (cost-ordered)
        for (t, _c) in ex.kbest(class, EXTRACT_K, EXTRACT_DEPTH) {
            if seen.insert(t.clone()) {
                out.push(t);
            }
        }

        // (b) one greedy completion per member: the member with every
        // child slot filled by that child class's cheapest tree — shape
        // diversity the pure cost order can starve (e.g. a same-cost
        // member the k-best tie-break skipped)
        // v2.29 — no member-list clone: greedy_complete needs &mut only
        // through the Extractor (its memo), NOT through the graph.
        let members: Vec<NodeId> = self.members[class as usize].clone();
        for nid in members {
            if let Some(t) = ex.greedy_complete(nid) {
                if seen.insert(t.clone()) {
                    out.push(t);
                }
            }
        }
        out
    }

    /// rebuild a bridge Node for e-node `nid` with child slots taken from
    /// the per-child candidate lists at the given indices
    fn rebuild_node(&self, nid: NodeId, lists: &[Vec<(Node, u32)>], idx: &[u32]) -> Option<Node> {
        let pick = |j: usize| -> Option<Node> {
            lists.get(j).and_then(|l| l.get(idx[j] as usize)).map(|(t, _)| t.clone())
        };
        Some(match self.nodes[nid as usize] {
            ENode::Arg(_) | ENode::Const(_) => match self.nodes[nid as usize] {
                ENode::Arg(a) => Node::Arg { idx: a },
                ENode::Const(c) => Node::Const { v: c.to_string().into() },
                _ => return None,
            },
            ENode::Bin(op, _, _) => {
                let kids = Rc::new((pick(0)?, pick(1)?));
                match op {
                    BinOp::Add => Node::Add { kids },
                    BinOp::Sub => Node::Sub { kids },
                    BinOp::Mul => Node::Mul { kids },
                    BinOp::Shl => Node::Shl { kids },
                    BinOp::LShr => Node::LShr { kids },
                    BinOp::AShr => Node::AShr { kids },
                    BinOp::And => Node::And { kids },
                    BinOp::Or => Node::Or { kids },
                    BinOp::Xor => Node::Xor { kids },
                    BinOp::UDiv => Node::UDiv { kids },
                    BinOp::SDiv => Node::SDiv { kids },
                    BinOp::URem => Node::URem { kids },
                    BinOp::SRem => Node::SRem { kids },
                    BinOp::ClMul => Node::ClMul { kids },
                    BinOp::Ovf => Node::Ovf { kids },
                }
            }
            ENode::Icmp(p, _, _) => Node::Icmp {
                pred: p.name().into(),
                kids: Rc::new((pick(0)?, pick(1)?)),
            },
            ENode::Sel(_, _, _) => Node::Sel {
                kids: Rc::new((pick(0)?, pick(1)?, pick(2)?)),
            },
            ENode::Un(op, _) => {
                let kid = pick(0)?;
                match op {
                    UnOp::Cttz => Node::Cttz { kids: Rc::new(kid) },
                    UnOp::Ctlz => Node::Ctlz { kids: Rc::new(kid) },
                    UnOp::Ctpop => Node::Ctpop { kids: Rc::new(kid) },
                }
            }
        })
    }

    /// v2.29 — the fixed-arity rebuild (the allocation-free k-best's
    /// partner): child option lists as array-of-slices, the index vector
    /// as [u32; 3]. Semantically identical to rebuild_node (same picks,
    /// same constructor table); the arity parameter slices the arrays.
    fn rebuild_node_at(
        &self,
        nid: NodeId,
        lists: &[&[(Node, u32)]; 3],
        idx: &[u32; 3],
        arity: usize,
    ) -> Option<Node> {
        let pick = |j: usize| -> Option<Node> {
            if j >= arity {
                return None;
            }
            lists[j].get(idx[j] as usize).map(|(t, _)| t.clone())
        };
        Some(match self.nodes[nid as usize] {
            ENode::Arg(_) | ENode::Const(_) => match self.nodes[nid as usize] {
                ENode::Arg(a) => Node::Arg { idx: a },
                ENode::Const(c) => Node::Const { v: c.to_string().into() },
                _ => return None,
            },
            ENode::Bin(op, _, _) => {
                let kids = Rc::new((pick(0)?, pick(1)?));
                match op {
                    BinOp::Add => Node::Add { kids },
                    BinOp::Sub => Node::Sub { kids },
                    BinOp::Mul => Node::Mul { kids },
                    BinOp::Shl => Node::Shl { kids },
                    BinOp::LShr => Node::LShr { kids },
                    BinOp::AShr => Node::AShr { kids },
                    BinOp::And => Node::And { kids },
                    BinOp::Or => Node::Or { kids },
                    BinOp::Xor => Node::Xor { kids },
                    BinOp::UDiv => Node::UDiv { kids },
                    BinOp::SDiv => Node::SDiv { kids },
                    BinOp::URem => Node::URem { kids },
                    BinOp::SRem => Node::SRem { kids },
                    BinOp::ClMul => Node::ClMul { kids },
                    BinOp::Ovf => Node::Ovf { kids },
                }
            }
            ENode::Icmp(p, _, _) => Node::Icmp {
                pred: p.name().into(),
                kids: Rc::new((pick(0)?, pick(1)?)),
            },
            ENode::Sel(_, _, _) => Node::Sel {
                kids: Rc::new((pick(0)?, pick(1)?, pick(2)?)),
            },
            ENode::Un(op, _) => {
                let kid = pick(0)?;
                match op {
                    UnOp::Cttz => Node::Cttz { kids: Rc::new(kid) },
                    UnOp::Ctlz => Node::Ctlz { kids: Rc::new(kid) },
                    UnOp::Ctpop => Node::Ctpop { kids: Rc::new(kid) },
                }
            }
        })
    }
}

/* ------------------------------------------------------------------ */
/* the extractor — k-best tree enumeration over the class DAG          */
/* ------------------------------------------------------------------ */

/// Per-extraction state: the e-graph (read-only) and the (class, depth)
/// memo. All costs are per-node cost10 contributions (leaves 0), summed
/// over the TREE — an upper bound on the DAG-aware cost the bridge's
/// final ranking computes (shared subtrees CSE down); the table itself
/// is the one true table, `latency::cost10_op`.
struct Extractor<'a> {
    g: &'a EGraph,
    /// (class, collapsed-depth) -> (k it was computed with, candidates)
    /// — a smaller-k hit takes a prefix; a larger-k hit on an entry
    /// computed at smaller k RECOMPUTES (the k=1 `best()` probes must
    /// never poison the breadth of a later 24-wide ask)
    memo: FxMap<(ClassId, u32), (usize, Vec<(Node, u32)>)>,
    /// per-class depth the language actually needs — collapses the
    /// memo cascade from EXTRACT_DEPTH levels to the class DAG's real
    /// depth (the artificial levels were the extraction hang: same
    /// lists recomputed at every depth)
    needed: FxMap<ClassId, u32>,
}

impl<'a> Extractor<'a> {
    /// the k cheapest distinct trees of a class, nondecreasing cost.
    /// Deterministic: members in node-id order, children in slot order,
    /// heap ties broken by (cost, index vector) lexicographic order.
    fn kbest(&mut self, class: ClassId, k: usize, depth: u32) -> Vec<(Node, u32)> {
        if k == 0 {
            return Vec::new();
        }
        // collapse: a class whose language is exhausted at depth d' < d
        // has the SAME list at d' and at d — compute it once at d'
        let depth = depth.min(self.needed_depth(class));
        if let Some((ck, cached)) = self.memo.get(&(class, depth)) {
            if *ck >= k {
                return cached.iter().take(k).cloned().collect();
            }
            // under-coverage: fall through and recompute at the wider k
        }
        let mut cands: Vec<(u32, Node)> = Vec::new();
        if depth == 0 {
            // leaf members only — a class with no leaf member has an
            // empty depth-0 language
            for &nid in &self.g.members[class as usize] {
                match self.g.nodes[nid as usize] {
                    ENode::Arg(a) => cands.push((0, Node::Arg { idx: a })),
                    ENode::Const(c) => cands.push((0, Node::Const { v: c.to_string().into() })),
                    _ => {}
                }
            }
        } else {
            for &nid in &self.g.members[class as usize] {
                self.member_combos(nid, k, depth, &mut cands);
                if cands.len() > 2048 {
                    break; // sanity bound (pathological classes)
                }
            }
        }
        // STABLE sort by cost — ties keep generation order (member
        // node-id order): the candidate a rule CREATED FIRST outranks its
        // later commuted/associative siblings at equal cost. This is the
        // tie that decided the v2.18 winner shapes (the text layer's
        // extractor preferred the rule-produced form; the k-best's
        // cost-first order reproduces it deterministically). Dedup happens
        // in the same pass as the truncation — the intermediate set was
        // pure enumeration overhead.
        cands.sort_by(|a, b| a.0.cmp(&b.0));
        let mut seen: FxSet<Node> = FxSet::with_hasher(FxBuild);
        let mut out: Vec<(Node, u32)> = Vec::with_capacity(k);
        for (c, t) in cands {
            if seen.insert(t.clone()) {
                out.push((t, c));
                if out.len() >= k {
                    break;
                }
            }
        }
        self.memo.insert((class, depth), (k, out.clone()));
        out
    }

    /// depth the class's tree language needs: 1 + max over members'
    /// children (cycles conservatively EXTRACT_DEPTH). Memoized.
    fn needed_depth(&mut self, class: ClassId) -> u32 {
        if let Some(&d) = self.needed.get(&class) {
            return d;
        }
        // visiting marker: 0 is never a stored result (min real value
        // for a non-leaf is 1; leaves are 0 — use a sentinel)
        if self.needed.get(&class) == Some(&0) {
            return EXTRACT_DEPTH; // cycle in progress
        }
        self.needed.insert(class, 0); // mark visiting
        let mut maxn = 0u32;
        // v2.29 — the child-class walk is a fixed array now (the old
        // child_classes_of allocated a Vec per member per depth probe)
        let mut kids = [0u32; 3];
        'outer: for &nid in &self.g.members[class as usize] {
            let arity = self.g.nodes[nid as usize].kid_arity();
            for j in 0..arity {
                kids[j] = match self.g.nodes[nid as usize] {
                    ENode::Bin(_, a, b) => [a, b, 0][j],
                    ENode::Icmp(_, a, b) => [a, b, 0][j],
                    ENode::Sel(a, b, c) => [a, b, c][j],
                    ENode::Un(_, a) => [a, 0, 0][j],
                    _ => break,
                };
            }
            for j in 0..arity {
                let n = self.needed_depth(kids[j]).saturating_add(1);
                if n > maxn {
                    maxn = n;
                }
                if maxn >= EXTRACT_DEPTH {
                    break 'outer;
                }
            }
        }
        let d = maxn.min(EXTRACT_DEPTH);
        self.needed.insert(class, d);
        d
    }

    /// enumerate the member's cheapest child-choice combinations into
    /// `cands`: a Minkowski-sum walk over the children's k-best lists via
    /// a best-first heap on index vectors
    fn member_combos(&mut self, nid: NodeId, k: usize, depth: u32, cands: &mut Vec<(u32, Node)>) {
        // v2.29 — ZERO-ALLOC WALK: a combination is packed into a u32
        // (3 children x 8 options, 3 bits per child; child 0 sits in the
        // HIGH bits so numeric order on the packed value is EXACTLY the
        // lexicographic order on (i0, i1, i2) — the old BinaryHeap's tie
        // order, preserved); the heap holds (cost, packed) Copy pairs in
        // a 128-slot stack array; dedup is a 512-bit bitset keyed by the
        // packed index. Same best-first order, same emission, none of
        // the Vec<u32>/HashSet<Vec<u32>> churn that owned the profile.
        const OPT_BITS: u32 = 3; // bits per child slot (0..8 options)
        const OPT_MAX: u32 = 7; // max option index (8 options)
        const MAX_ARITY: usize = 3;
        let kids: [ClassId; MAX_ARITY] = match self.g.nodes[nid as usize] {
            ENode::Arg(_) | ENode::Const(_) => {
                // leaf member: its tree, cost 0
                if let Some(t) = self.greedy_complete(nid) {
                    cands.push((0, t));
                }
                return;
            }
            ENode::Bin(_, a, b) => [a, b, 0],
            ENode::Icmp(_, a, b) => [a, b, 0],
            ENode::Sel(a, b, c) => [a, b, c],
            ENode::Un(_, a) => [a, 0, 0],
        };
        let arity = self.g.nodes[nid as usize].kid_arity();
        // per-child k-best lists at depth-1 (memoized). The child breadth
        // DECAYS: the j-th cheapest combination never reaches past the
        // j-th option of a child, so min(k, 8) options per child cover
        // every combination the walk below can emit.
        let ck = k.min(8);
        let mut lists: [Vec<(Node, u32)>; MAX_ARITY] = [Vec::new(), Vec::new(), Vec::new()];
        let mut lens: [usize; MAX_ARITY] = [0; MAX_ARITY];
        for j in 0..arity {
            let l = self.kbest(kids[j], ck, depth - 1);
            if l.is_empty() {
                return; // this member cannot be completed at this depth
            }
            lens[j] = l.len();
            lists[j] = l;
        }
        let op_cost = self.g.nodes[nid as usize].op_cost();
        // pack/unpack: child j's option in bits (arity-1-j)*OPT_BITS —
        // child 0 HIGH, so numeric order == lexicographic on (i0,i1,i2)
        fn pack(idx: [u32; MAX_ARITY], arity: usize) -> u32 {
            let mut p = 0u32;
            for j in 0..arity {
                p |= idx[j] << ((arity - 1 - j) as u32 * OPT_BITS);
            }
            p
        }
        fn unpack(p: u32, arity: usize) -> [u32; MAX_ARITY] {
            let mut idx = [0u32; MAX_ARITY];
            for j in 0..arity {
                idx[j] = (p >> ((arity - 1 - j) as u32 * OPT_BITS)) & OPT_MAX;
            }
            idx
        }
        let cost_of = |idx: [u32; MAX_ARITY]| -> u32 {
            let mut c = op_cost;
            for j in 0..arity {
                c += lists[j][idx[j] as usize].1;
            }
            c
        };
        let start = [0u32; MAX_ARITY];
        let start_cost = cost_of(start);
        // seen: direct-indexed bitset over the packed space (9 bits =>
        // 512 entries; [u64; 8] on the stack)
        let mut seen_bits: [u64; 8] = [0; 8];
        seen_bits[0] = 1; // bit 0 = the all-zero start
        // the heap: fixed-capacity array-backed min-heap of (cost, packed)
        let mut heap_len = 0usize;
        let mut heap: [(u32, u32); 128] = [(0, 0); 128];
        let mut spill: Vec<(u32, u32)> = Vec::new();
        fn hpush(
            heap: &mut [(u32, u32); 128],
            heap_len: &mut usize,
            spill: &mut Vec<(u32, u32)>,
            e: (u32, u32),
        ) {
            if *heap_len < heap.len() {
                heap[*heap_len] = e;
                *heap_len += 1;
                // sift up (min-heap on (cost, packed) lexicographic)
                let mut i = *heap_len - 1;
                while i > 0 {
                    let par = (i - 1) / 2;
                    if heap[i].0 < heap[par].0 || (heap[i].0 == heap[par].0 && heap[i].1 < heap[par].1) {
                        heap.swap(i, par);
                        i = par;
                    } else {
                        break;
                    }
                }
            } else {
                spill.push(e); // defensive: structurally unreachable bound
            }
        }
        fn hpop(
            heap: &mut [(u32, u32); 128],
            heap_len: &mut usize,
            spill: &mut Vec<(u32, u32)>,
        ) -> Option<(u32, u32)> {
            if *heap_len == 0 {
                if spill.is_empty() {
                    return None;
                }
                let take = spill.len().min(heap.len());
                let rest = spill.split_off(spill.len() - take);
                for e in rest {
                    hpush(heap, heap_len, spill, e);
                }
            }
            if *heap_len == 0 {
                return None;
            }
            let top = heap[0];
            *heap_len -= 1;
            heap[0] = heap[*heap_len];
            let mut i = 0usize;
            loop {
                let (l, r) = (2 * i + 1, 2 * i + 2);
                let mut sm = i;
                if l < *heap_len && (heap[l].0 < heap[sm].0 || (heap[l].0 == heap[sm].0 && heap[l].1 < heap[sm].1)) {
                    sm = l;
                }
                if r < *heap_len && (heap[r].0 < heap[sm].0 || (heap[r].0 == heap[sm].0 && heap[r].1 < heap[sm].1)) {
                    sm = r;
                }
                if sm == i {
                    break;
                }
                heap.swap(i, sm);
                i = sm;
            }
            Some(top)
        }
        hpush(&mut heap, &mut heap_len, &mut spill, (start_cost, 0u32));
        let mut emitted = 0usize;
        let list_slices: [&[(Node, u32)]; MAX_ARITY] = [&lists[0], &lists[1], &lists[2]];
        while let Some((cost, packed)) = hpop(&mut heap, &mut heap_len, &mut spill) {
            let idx = unpack(packed, arity);
            let tree = match self.g.rebuild_node_at(nid, &list_slices, &idx, arity) {
                Some(t) => t,
                None => continue,
            };
            cands.push((cost, tree));
            emitted += 1;
            if emitted >= k {
                break;
            }
            for j in 0..arity {
                if (idx[j] as usize) + 1 < lens[j] {
                    let mut next = idx;
                    next[j] += 1;
                    let p = pack(next, arity);
                    let (w, b) = ((p / 64) as usize, p % 64);
                    if seen_bits[w] & (1u64 << b) == 0 {
                        seen_bits[w] |= 1u64 << b;
                        hpush(&mut heap, &mut heap_len, &mut spill, (cost_of(next), p));
                    }
                }
            }
        }
    }

    /// the member with every child slot filled by the child class's
    /// cheapest tree (memoized through kbest(1))
    fn greedy_complete(&mut self, nid: NodeId) -> Option<Node> {
        match self.g.nodes[nid as usize] {
            ENode::Arg(a) => Some(Node::Arg { idx: a }),
            ENode::Const(c) => Some(Node::Const { v: c.to_string().into() }),
            ENode::Bin(op, a, b) => {
                let ta = self.best(a)?;
                let tb = self.best(b)?;
                let kids = Rc::new((ta, tb));
                Some(match op {
                    BinOp::Add => Node::Add { kids },
                    BinOp::Sub => Node::Sub { kids },
                    BinOp::Mul => Node::Mul { kids },
                    BinOp::Shl => Node::Shl { kids },
                    BinOp::LShr => Node::LShr { kids },
                    BinOp::AShr => Node::AShr { kids },
                    BinOp::And => Node::And { kids },
                    BinOp::Or => Node::Or { kids },
                    BinOp::Xor => Node::Xor { kids },
                    BinOp::UDiv => Node::UDiv { kids },
                    BinOp::SDiv => Node::SDiv { kids },
                    BinOp::URem => Node::URem { kids },
                    BinOp::SRem => Node::SRem { kids },
                    BinOp::ClMul => Node::ClMul { kids },
                    BinOp::Ovf => Node::Ovf { kids },
                })
            }
            ENode::Un(op, a) => {
                let ta = self.best(a)?;
                match op {
                    UnOp::Cttz => Some(Node::Cttz { kids: Rc::new(ta) }),
                    UnOp::Ctlz => Some(Node::Ctlz { kids: Rc::new(ta) }),
                    UnOp::Ctpop => Some(Node::Ctpop { kids: Rc::new(ta) }),
                }
            }
            ENode::Icmp(p, a, b) => Some(Node::Icmp {
                pred: p.name().into(),
                kids: Rc::new((self.best(a)?, self.best(b)?)),
            }),
            ENode::Sel(a, b, c) => Some(Node::Sel {
                kids: Rc::new((self.best(a)?, self.best(b)?, self.best(c)?)),
            }),
        }
    }

    /// cheapest tree of a class (the extraction table's Dijkstra best)
    fn best(&mut self, class: ClassId) -> Option<Node> {
        self.kbest(class, 1, EXTRACT_DEPTH).into_iter().next().map(|(t, _)| t)
    }
}