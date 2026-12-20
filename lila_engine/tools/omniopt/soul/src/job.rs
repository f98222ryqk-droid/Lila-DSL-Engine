//! SOUL job contract — the JSON bridge between the OmniOpt TS pipeline
//! (src/lib/engine/soul.ts) and this engine.
//!
//! The TS side parses the hot function's LLVM IR, extracts the live-out
//! data-flow DAG of the hot basic block as term trees, and posts them here.
//! The engine answers with per-root rewrites, each carrying either a full
//! axiom derivation chain (VDP term syntax, re-validated step by step by
//! the TS prover — never trusted) or a witness certificate (the fixed
//! oracle tuple set + expected outputs, re-evaluated by the TS prover with
//! BigInt semantics and then owned by the live differential gate).
//!
//! SOUL v2 (the hybrid superoptimizer) extends the contract with:
//!   - `hot` per block (PGO top blocks → stochastic search tier)
//!   - proof kinds: "chain" (derivable axioms) | "witness" (oracle tuples)
//!   - a learned-rule library flowing in (--rules) and out (--rules-out):
//!     machine-induced, oracle-validated generic rewrites (Phase 3)
//!   - a divergence log (Phase 0): per-block rule-gap records
//!
//! v2.20 — the codecs are hand-written (OMNIJSON, json.rs): no serde
//! derive, no generic Value tree at the schema boundary. Decode is
//! STRICT: unknown fields refused, duplicate keys refused (the scanner),
//! floats refused where the schema wants integers, and the job's
//! `version` field — dead weight under serde — is now the version guard
//! it was always meant to be. Emission follows declaration order, the
//! exact shapes the old derive produced.

use crate::json::{self, Emit, Json, Path, Writer};
use std::rc::Rc;

/* ------------------------------------------------------------------ */
/* term trees                                                          */
/* ------------------------------------------------------------------ */

/// A pure-integer value expression. One width per block (blocks that mix
/// widths are skipped by the bridge — the catalog is single-width).
#[derive(Clone, Debug, PartialEq, Eq, Hash)]
pub enum Node {
    Arg { idx: u32 },
    /// two's-complement decimal text of the constant, as written in the .ll
    /// (may be negative for large unsigned values). v2.22 — `Rc<str>`: the
    /// generation tiers clone their leaves thousands of times per block
    /// (every pairing in enumerate's buckets, every mutate in the
    /// stochastic walk); the refcount bump replaces a heap allocation per
    /// const-leaf clone. Same bytes, same Hash/Eq, same emission.
    Const { v: Rc<str> },
    // v2.22 — the kid pairs/tuples are `Rc`: a subtree clone bumps
    // refcounts instead of deep-copying the spine. THE OWNED-NODE CONTRACT
    // IS UNCHANGED at the API surface (Node: Clone/PartialEq/Eq/Hash,
    // structural equality) — only the cost of Clone moved. Generation
    // (enumerate's pairings, stochastic's replace_at spine rebuilds,
    // seen-set inserts) was the last per-candidate deep-copy wall.
    Add { kids: Rc<(Node, Node)> },
    Sub { kids: Rc<(Node, Node)> },
    Mul { kids: Rc<(Node, Node)> },
    Shl { kids: Rc<(Node, Node)> },
    LShr { kids: Rc<(Node, Node)> },
    AShr { kids: Rc<(Node, Node)> },
    And { kids: Rc<(Node, Node)> },
    Or { kids: Rc<(Node, Node)> },
    Xor { kids: Rc<(Node, Node)> },
    /// integer comparison; pred is the LLVM predicate (slt, ugt, …)
    Icmp { pred: Rc<str>, kids: Rc<(Node, Node)> },
    /// select — kids: (condition, if-true, if-false); the condition is an
    /// icmp node (evaluates to 1/0)
    Sel { kids: Rc<(Node, Node, Node)> },
    /// division/remainder (v2.11) — kids: (value, divisor). kids.0 is the
    /// dividend, kids.1 the divisor — exactly the .ll operand order. The
    /// divisor may be a Const (the tier's strength-reduction class) or any
    /// tree (then no by-2ᵏ rule can fire — honest skip). Division by zero
    /// and sdiv/srem of INT_MIN by −1 are POISON (LLVM UB) in the oracle,
    /// mirroring vdp.ts foldInt.
    UDiv { kids: Rc<(Node, Node)> },
    SDiv { kids: Rc<(Node, Node)> },
    URem { kids: Rc<(Node, Node)> },
    SRem { kids: Rc<(Node, Node)> },
    // v2.27 — ALIEN MODE's cross-domain intrinsics. The unary trio are the
    // single-uop bit-counting class (tzcnt/lzcnt/popcnt; the non-poison
    // convention: cttz(0)/ctlz(0) = width). `clmul` is carry-less
    // multiplication over GF(2) (PCLMULQDQ semantics). `ovf` is the
    // full-width wrapping-overflow carry of an unsigned add (the SWAR
    // carry-out bit). "signed ashr sign-masking" needs no new op — ashr
    // with a (w−1) const already sits in the mutation grammar.
    Cttz { kids: Rc<Node> },
    Ctlz { kids: Rc<Node> },
    Ctpop { kids: Rc<Node> },
    ClMul { kids: Rc<(Node, Node)> },
    Ovf { kids: Rc<(Node, Node)> },
}

impl Node {
    pub fn op_name(&self) -> &'static str {
        match self {
            Node::Arg { .. } => "arg",
            Node::Const { .. } => "const",
            Node::Add { .. } => "add",
            Node::Sub { .. } => "sub",
            Node::Mul { .. } => "mul",
            Node::Shl { .. } => "shl",
            Node::LShr { .. } => "lshr",
            Node::AShr { .. } => "ashr",
            Node::And { .. } => "and",
            Node::Or { .. } => "or",
            Node::Xor { .. } => "xor",
            Node::Icmp { .. } => "icmp",
            Node::Sel { .. } => "sel",
            Node::UDiv { .. } => "udiv",
            Node::SDiv { .. } => "sdiv",
            Node::URem { .. } => "urem",
            Node::SRem { .. } => "srem",
            Node::Cttz { .. } => "cttz",
            Node::Ctlz { .. } => "ctlz",
            Node::Ctpop { .. } => "ctpop",
            Node::ClMul { .. } => "clmul",
            Node::Ovf { .. } => "ovf",
        }
    }
    /// v2.29 — the allocation-free child plane. `kids()` allocated a
    /// `Vec<&Node>` on EVERY call (three heap allocs per mutation step in
    /// the stochastic walk, one per cost walk, one per hash walk — the
    /// profile's malloc/free pair). Every consumer now uses one of:
    ///   * `for_each_kid(n, |k| …)` — the zero-alloc visitor,
    ///   * `kid(n, i)` — the i-th child (paths, positional walks),
    ///   * `kid_count(n)` — arity (0/1/2/3),
    ///   * `kids2(n)` / `kid1(n)` — the (a,b) pair / single child refs.
    /// `kids()` stays as the cold-path compat shim (tests, JSON codecs).
    pub fn kids(&self) -> Vec<&Node> {
        match self {
            Node::Arg { .. } | Node::Const { .. } => vec![],
            Node::Add { kids }
            | Node::Sub { kids }
            | Node::Mul { kids }
            | Node::Shl { kids }
            | Node::LShr { kids }
            | Node::AShr { kids }
            | Node::And { kids }
            | Node::Or { kids }
            | Node::Xor { kids } => vec![&kids.0, &kids.1],
            Node::Icmp { kids, .. } => vec![&kids.0, &kids.1],
            Node::Sel { kids } => vec![&kids.0, &kids.1, &kids.2],
            Node::UDiv { kids }
            | Node::SDiv { kids }
            | Node::URem { kids }
            | Node::SRem { kids }
            | Node::ClMul { kids }
            | Node::Ovf { kids } => vec![&kids.0, &kids.1],
            Node::Cttz { kids } | Node::Ctlz { kids } | Node::Ctpop { kids } => vec![kids],
        }
    }
    /// arity — 0 (leaves), 1 (unary intrinsics), 2 (binops/icmp), 3 (sel)
    pub fn kid_count(&self) -> usize {
        match self {
            Node::Arg { .. } | Node::Const { .. } => 0,
            Node::Cttz { .. } | Node::Ctlz { .. } | Node::Ctpop { .. } => 1,
            Node::Sel { .. } => 3,
            _ => 2,
        }
    }
    /// the i-th child (None past arity) — the positional walk primitive
    pub fn kid(&self, i: usize) -> Option<&Node> {
        match (self, i) {
            (Node::Add { kids }, 0) | (Node::Sub { kids }, 0) | (Node::Mul { kids }, 0)
            | (Node::Shl { kids }, 0) | (Node::LShr { kids }, 0) | (Node::AShr { kids }, 0)
            | (Node::And { kids }, 0) | (Node::Or { kids }, 0) | (Node::Xor { kids }, 0)
            | (Node::Icmp { kids, .. }, 0) | (Node::UDiv { kids }, 0) | (Node::SDiv { kids }, 0)
            | (Node::URem { kids }, 0) | (Node::SRem { kids }, 0) | (Node::ClMul { kids }, 0)
            | (Node::Ovf { kids }, 0) => Some(&kids.0),
            (Node::Add { kids }, 1) | (Node::Sub { kids }, 1) | (Node::Mul { kids }, 1)
            | (Node::Shl { kids }, 1) | (Node::LShr { kids }, 1) | (Node::AShr { kids }, 1)
            | (Node::And { kids }, 1) | (Node::Or { kids }, 1) | (Node::Xor { kids }, 1)
            | (Node::Icmp { kids, .. }, 1) | (Node::UDiv { kids }, 1) | (Node::SDiv { kids }, 1)
            | (Node::URem { kids }, 1) | (Node::SRem { kids }, 1) | (Node::ClMul { kids }, 1)
            | (Node::Ovf { kids }, 1) => Some(&kids.1),
            (Node::Sel { kids }, 0) => Some(&kids.0),
            (Node::Sel { kids }, 1) => Some(&kids.1),
            (Node::Sel { kids }, 2) => Some(&kids.2),
            (Node::Cttz { kids }, 0) | (Node::Ctlz { kids }, 0) | (Node::Ctpop { kids }, 0) => Some(kids),
            _ => None,
        }
    }
    /// the two-child pair, borrowed (binops + icmp) — None on other shapes
    pub fn kids2(&self) -> Option<(&Node, &Node)> {
        match self {
            Node::Add { kids }
            | Node::Sub { kids }
            | Node::Mul { kids }
            | Node::Shl { kids }
            | Node::LShr { kids }
            | Node::AShr { kids }
            | Node::And { kids }
            | Node::Or { kids }
            | Node::Xor { kids }
            | Node::Icmp { kids, .. }
            | Node::UDiv { kids }
            | Node::SDiv { kids }
            | Node::URem { kids }
            | Node::SRem { kids }
            | Node::ClMul { kids }
            | Node::Ovf { kids } => Some((&kids.0, &kids.1)),
            _ => None,
        }
    }
    /// the single child, borrowed (unary intrinsics)
    pub fn kid1(&self) -> Option<&Node> {
        match self {
            Node::Cttz { kids } | Node::Ctlz { kids } | Node::Ctpop { kids } => Some(kids),
            _ => None,
        }
    }
    /// the zero-allocation visitor — replaces `for k in n.kids()`
    pub fn for_each_kid<F: FnMut(&Node)>(&self, mut f: F) {
        match self {
            Node::Arg { .. } | Node::Const { .. } => {}
            Node::Add { kids }
            | Node::Sub { kids }
            | Node::Mul { kids }
            | Node::Shl { kids }
            | Node::LShr { kids }
            | Node::AShr { kids }
            | Node::And { kids }
            | Node::Or { kids }
            | Node::Xor { kids }
            | Node::Icmp { kids, .. }
            | Node::UDiv { kids }
            | Node::SDiv { kids }
            | Node::URem { kids }
            | Node::SRem { kids }
            | Node::ClMul { kids }
            | Node::Ovf { kids } => {
                f(&kids.0);
                f(&kids.1);
            }
            Node::Sel { kids } => {
                f(&kids.0);
                f(&kids.1);
                f(&kids.2);
            }
            Node::Cttz { kids } | Node::Ctlz { kids } | Node::Ctpop { kids } => f(kids),
        }
    }
    /// the constant value as i64 (two's complement), when this is a Const
    pub fn as_const(&self) -> Option<i64> {
        match self {
            Node::Const { v } => v.parse::<i64>().ok(),
            _ => None,
        }
    }

    /// decode a tagged term node: {"op":"add","kids":[a,b]} and friends.
    /// Unknown op / unknown field / wrong arity are refusals naming the path.
    pub fn decode(v: &Json, p: &mut Path) -> Result<Node, json::JErr> {
        let slots = json::obj_fields(v, &["op", "idx", "v", "pred", "kids"], p)?;
        let op = req_op(&slots, p)?;
        p.push_key(op); // errors inside the op's fields name the op segment
        let out = match op {
            "arg" => {
                let idx = match slots[1] {
                    Some(Json::Int(i)) if *i >= 0 && *i <= u32::MAX as i64 => *i as u32,
                    Some(other) => {
                        return Err(p.err(format!(
                            "op 'arg' field \"idx\" must be an integer (found {})",
                            other.kind()
                        )))
                    }
                    None => return Err(p.err("op 'arg' requires field \"idx\"")),
                };
                Node::Arg { idx }
            }
            "const" => {
                let s = json::req_str(&slots, 2, "v", p)?;
                // the const plane: two's-complement decimal TEXT (not a JSON
                // number) — decode validates it parses so a corrupt constant
                // refuses here, at the boundary, not deep in the oracle
                if s.parse::<i64>().is_err() {
                    return Err(p.err(format!(
                        "op 'const' value {:?} is not two's-complement decimal i64 text",
                        s
                    )));
                }
                Node::Const { v: s.into() }
            }
            "icmp" => {
                let pred: Rc<str> = json::req_str(&slots, 3, "pred", p)?.into();
                let kids = decode_kids2(slots[4], p)?;
                Node::Icmp { pred, kids: Rc::new(kids) }
            }
            "sel" => {
                let kids = decode_kids3(slots[4], p)?;
                Node::Sel { kids: Rc::new(kids) }
            }
            "add" | "sub" | "mul" | "shl" | "lshr" | "ashr" | "and" | "or" | "xor" | "udiv"
            | "sdiv" | "urem" | "srem" | "clmul" | "ovf" => {
                let kids = decode_kids2(slots[4], p)?;
                match bin_node(op, kids) {
                    Some(n) => n,
                    None => return Err(p.err("internal: op validated but no constructor")),
                }
            }
            "cttz" | "ctlz" | "ctpop" => {
                let kid = decode_kids1(slots[4], p)?;
                match un_node(op, kid) {
                    Some(n) => n,
                    None => return Err(p.err("internal: op validated but no constructor")),
                }
            }
            other => {
                return Err(p.err(format!(
                    "unknown op {:?} — the term language is closed (22 ops)",
                    other
                )))
            }
        };
        p.pop();
        Ok(out)
    }
}

/// the tag string → the static op name (no unsafe lifetime laundering —
/// the parser's string is heap-owned; the dispatch table is static)
fn static_op(s: &str) -> Option<&'static str> {
    Some(match s {
        "arg" => "arg",
        "const" => "const",
        "add" => "add",
        "sub" => "sub",
        "mul" => "mul",
        "shl" => "shl",
        "lshr" => "lshr",
        "ashr" => "ashr",
        "and" => "and",
        "or" => "or",
        "xor" => "xor",
        "icmp" => "icmp",
        "sel" => "sel",
        "udiv" => "udiv",
        "sdiv" => "sdiv",
        "urem" => "urem",
        "srem" => "srem",
        "cttz" => "cttz",
        "ctlz" => "ctlz",
        "ctpop" => "ctpop",
        "clmul" => "clmul",
        "ovf" => "ovf",
        _ => return None,
    })
}

fn req_op(slots: &[Option<&Json>], p: &Path) -> Result<&'static str, json::JErr> {
    match slots[0] {
        Some(Json::Str(s)) => static_op(s).ok_or_else(|| {
            p.err(format!(
                "unknown op {:?} — the term language is closed (22 ops)",
                s
            ))
        }),
        Some(other) => Err(p.err(format!("expected the \"op\" tag string (found {})", other.kind()))),
        None => Err(p.err("missing the \"op\" tag")),
    }
}

/// v2.27 — the unary kid slot (the intrinsics trio's shape)
fn decode_kids1(v: Option<&Json>, p: &mut Path) -> Result<Node, json::JErr> {
    match v {
        Some(Json::Arr(a)) if a.len() == 1 => {
            p.push_key("kids");
            p.push_idx(0);
            let n = Node::decode(&a[0], p)?;
            p.pop();
            p.pop();
            Ok(n)
        }
        Some(Json::Arr(a)) => Err(p.err(format!(
            "unary op expects exactly 1 kid (found {})",
            a.len()
        ))),
        Some(other) => Err(p.err(format!(
            "field \"kids\" must be an array (found {})",
            other.kind()
        ))),
        None => Err(p.err("missing required field \"kids\"")),
    }
}

fn decode_kids2(v: Option<&Json>, p: &mut Path) -> Result<(Node, Node), json::JErr> {
    let arr = match v {
        Some(Json::Arr(a)) => a,
        Some(other) => {
            return Err(p.err(format!(
                "field \"kids\" must be an array (found {})",
                other.kind()
            )))
        }
        None => return Err(p.err("missing required field \"kids\"")),
    };
    if arr.len() != 2 {
        return Err(p.err(format!("op expects exactly 2 kids (found {})", arr.len())));
    }
    p.push_key("kids");
    p.push_idx(0);
    let a = Node::decode(&arr[0], p)?;
    p.pop();
    p.push_idx(1);
    let b = Node::decode(&arr[1], p)?;
    p.pop();
    p.pop();
    Ok((a, b))
}

fn decode_kids3(v: Option<&Json>, p: &mut Path) -> Result<(Node, Node, Node), json::JErr> {
    let arr = match v {
        Some(Json::Arr(a)) => a,
        Some(other) => {
            return Err(p.err(format!(
                "field \"kids\" must be an array (found {})",
                other.kind()
            )))
        }
        None => return Err(p.err("missing required field \"kids\"")),
    };
    if arr.len() != 3 {
        return Err(p.err(format!("op 'sel' expects exactly 3 kids (found {})", arr.len())));
    }
    p.push_key("kids");
    p.push_idx(0);
    let a = Node::decode(&arr[0], p)?;
    p.pop();
    p.push_idx(1);
    let b = Node::decode(&arr[1], p)?;
    p.pop();
    p.push_idx(2);
    let c = Node::decode(&arr[2], p)?;
    p.pop();
    p.pop();
    Ok((a, b, c))
}

/* ------------------------------------------------------------------ */
/* learned rules (Phase 3)                                             */
/* ------------------------------------------------------------------ */

/// A machine-induced rewrite: `lhs` and `rhs` are PATTERN trees whose Arg
/// leaves are free variables (match anything). Validated by the oracle
/// over 256 deterministic tuples before it may enter the library; every
/// application is re-checked on the concrete block by the oracle, and the
/// live differential gate owns the final call.
#[derive(Clone, Debug, PartialEq, Eq, Hash)]
pub struct LearnedRule {
    /// stable content id (fnv-1a of lhs|rhs|width) — hex text
    pub id: String,
    pub width: u32,
    pub lhs: Node,
    pub rhs: Node,
    /// where it was first discovered
    pub origin: String,
    /// times this rule has fired across runs (survival signal)
    pub hits: u32,
}

/// the persisted library container (the TS side holds the file; this
/// struct is the in-memory shape)
#[derive(Clone, Debug, Default)]
pub struct RuleLibrary {
    pub rules: Vec<LearnedRule>,
}

impl LearnedRule {
    pub fn decode(v: &Json, p: &mut Path) -> Result<LearnedRule, json::JErr> {
        let slots = json::obj_fields(v, &["id", "width", "lhs", "rhs", "origin", "hits"], p)?;
        let id = json::req_str(&slots, 0, "id", p)?.to_string();
        let width = json::req_u32(&slots, 1, "width", p)?;
        p.push_key("lhs");
        let lhs = slots[2]
            .ok_or_else(|| p.err("missing required field \"lhs\""))
            .and_then(|v| Node::decode(v, p))?;
        p.pop();
        p.push_key("rhs");
        let rhs = slots[3]
            .ok_or_else(|| p.err("missing required field \"rhs\""))
            .and_then(|v| Node::decode(v, p))?;
        p.pop();
        let origin = json::req_str(&slots, 4, "origin", p)?.to_string();
        let hits = json::req_u32(&slots, 5, "hits", p)?;
        Ok(LearnedRule { id, width, lhs, rhs, origin, hits })
    }
}

impl Emit for LearnedRule {
    fn emit(&self, w: &mut Writer, depth: u16) {
        w.begin_obj(depth);
        w.obj_key("id", depth);
        w.str_val(&self.id);
        w.obj_key("width", depth);
        w.u32_val(self.width);
        w.obj_key("lhs", depth);
        self.lhs.emit(w, depth + 1);
        w.obj_key("rhs", depth);
        self.rhs.emit(w, depth + 1);
        w.obj_key("origin", depth);
        w.str_val(&self.origin);
        w.obj_key("hits", depth);
        w.u32_val(self.hits);
        w.end_obj(depth);
    }
}

/// a bare array of learned rules — the --rules wire shape (the --rules-out
/// side goes through the blanket [T] Emit impl)
pub fn rules_from_json(text: &str) -> Result<Vec<LearnedRule>, json::JErr> {
    let v = json::parse(text)?;
    let arr = match &v {
        Json::Arr(a) => a,
        other => {
            return Err(json::JErr::parse(
                format!("expected an array of rules (found {})", other.kind()),
                0,
            ))
        }
    };
    let mut out = Vec::with_capacity(arr.len());
    for (i, item) in arr.iter().enumerate() {
        let mut p = Path::new();
        p.push_idx(i);
        out.push(LearnedRule::decode(item, &mut p)?);
    }
    Ok(out)
}

/* ------------------------------------------------------------------ */
/* job input                                                           */
/* ------------------------------------------------------------------ */

#[derive(Debug, Clone)]
pub struct RootInput {
    /// the .ll SSA result name of the live-out instruction (e.g. "%t9")
    pub id: String,
    pub tree: Node,
}

#[derive(Debug)]
pub struct BlockInput {
    pub function: String,
    pub label: String,
    /// the single integer width of the block's arithmetic
    pub width: u32,
    /// PGO-hot block (top of the profile) → the stochastic tier runs
    pub hot: bool,
    /// v2.17 — WPO: this "block" is a stitched TRACE REGION (a chain of
    /// basic blocks flattened along the value dependence graph by the
    /// bridge — a hyper-block). Informational: the engine treats it as one
    /// saturation unit either way; the stat surfaces how much compile-time
    /// barrier flattening the bridge achieved.
    pub region: bool,
    pub roots: Vec<RootInput>,
}

#[derive(Debug)]
pub struct Job {
    pub version: u32,
    pub budget_ms: u32,
    /// pre-seeded learned rules (the global library, Phase 3 feedback)
    pub rules: Vec<LearnedRule>,
    pub blocks: Vec<BlockInput>,
    /// v2.31 — whole lifted pipelines (the IR/graph plane). OPTIONAL:
    /// absent (or null) = the v2.30 behavior, byte-identical outputs.
    /// The bridge carves these from stitched trace regions whose temps
    /// and loop nests span blocks — shapes the per-block e-graph plane
    /// cannot even express (the directive's alien-jump unlock).
    pub pipelines: Vec<crate::lift::Pipeline>,
}

pub const JOB_VERSION: u32 = 1;

impl Job {
    /// decode the full job document. The bridge writes {version, budgetMs,
    /// rules, blocks, pipelines?}; every field is checked, unknown fields
    /// refuse, and `version` must be JOB_VERSION (the skew guard).
    pub fn decode(v: &Json, p: &mut Path) -> Result<Job, json::JErr> {
        let slots = json::obj_fields(
            v,
            &["version", "budgetMs", "rules", "blocks", "pipelines"],
            p,
        )?;
        let version = json::req_u32(&slots, 0, "version", p)?;
        if version != JOB_VERSION {
            return Err(p.err(format!(
                "job version {} unsupported — this engine speaks version {}",
                version, JOB_VERSION
            )));
        }
        let budget_ms = match slots[1] {
            None => 20,
            Some(_) => json::req_u32(&slots, 1, "budgetMs", p)?,
        };
        let rules = match slots[2] {
            None => Vec::new(),
            Some(Json::Arr(items)) => {
                let mut out = Vec::with_capacity(items.len());
                for (i, item) in items.iter().enumerate() {
                    p.push_key("rules");
                    p.push_idx(i);
                    out.push(LearnedRule::decode(item, p)?);
                    p.pop();
                    p.pop();
                }
                out
            }
            Some(other) => {
                return Err(p.err(format!(
                    "field \"rules\" must be an array (found {})",
                    other.kind()
                )))
            }
        };
        let blocks_arr = match slots[3] {
            Some(Json::Arr(a)) => a,
            Some(other) => {
                return Err(p.err(format!(
                    "field \"blocks\" must be an array (found {})",
                    other.kind()
                )))
            }
            None => return Err(p.err("missing required field \"blocks\"")),
        };
        let mut blocks = Vec::with_capacity(blocks_arr.len());
        for (i, item) in blocks_arr.iter().enumerate() {
            p.push_key("blocks");
            p.push_idx(i);
            blocks.push(BlockInput::decode(item, p)?);
            p.pop();
            p.pop();
        }
        // v2.31 — the OPTIONAL pipelines array (the lift plane). The
        // same strictness discipline: an array of pipeline objects or
        // nothing. A pipeline object is {name, args, elemBits, stmts,
        // outs}; every stmt decodes through the closed op set (see
        // lift::Stmt::decode — store/let/emit/filter only, terms in
        // the SAME 22-op codec as block roots).
        let pipelines = match slots[4] {
            None | Some(Json::Null) => Vec::new(),
            Some(Json::Arr(a)) => {
                let mut out = Vec::with_capacity(a.len());
                for (i, item) in a.iter().enumerate() {
                    p.push_key("pipelines");
                    p.push_idx(i);
                    out.push(crate::lift::Pipeline::decode(item, p)?);
                    p.pop();
                    p.pop();
                }
                out
            }
            Some(other) => {
                return Err(p.err(format!(
                    "field \"pipelines\" must be an array (found {})",
                    other.kind()
                )))
            }
        };
        Ok(Job { version, budget_ms, rules, blocks, pipelines })
    }
}

impl BlockInput {
    fn decode(v: &Json, p: &mut Path) -> Result<BlockInput, json::JErr> {
        let slots = json::obj_fields(v, &["fn", "label", "width", "hot", "region", "roots"], p)?;
        let function = json::req_str(&slots, 0, "fn", p)?.to_string();
        let label = json::req_str(&slots, 1, "label", p)?.to_string();
        let width = json::req_u32(&slots, 2, "width", p)?;
        let hot = json::opt_bool(&slots, 3, "hot", p)?;
        let region = json::opt_bool(&slots, 4, "region", p)?;
        let roots_arr = match slots[5] {
            Some(Json::Arr(a)) => a,
            Some(other) => {
                return Err(p.err(format!(
                    "field \"roots\" must be an array (found {})",
                    other.kind()
                )))
            }
            None => return Err(p.err("missing required field \"roots\"")),
        };
        let mut roots = Vec::with_capacity(roots_arr.len());
        for (i, item) in roots_arr.iter().enumerate() {
            p.push_key("roots");
            p.push_idx(i);
            let rslots = json::obj_fields(item, &["id", "tree"], p)?;
            let id = json::req_str(&rslots, 0, "id", p)?.to_string();
            let tree_v = rslots[1]
                .ok_or_else(|| p.err("missing required field \"tree\""))?;
            p.push_key("tree");
            let tree = Node::decode(tree_v, p)?;
            p.pop();
            p.pop();
            roots.push(RootInput { id, tree });
        }
        Ok(BlockInput { function, label, width, hot, region, roots })
    }
}

/* ------------------------------------------------------------------ */
/* result output                                                       */
/* ------------------------------------------------------------------ */

#[derive(Debug, Clone)]
pub struct ProofStep {
    pub step: u32,
    /// axiom id — must exist in the TS-side axiom registry
    /// (static/soul-proof.ts), or be a learned rule "learned:<id>" carried
    /// in the proof file's rule set
    pub axiom: String,
    /// left term, VDP syntax
    pub a: String,
    /// right term, VDP syntax — the axiom justifies a ≡ b
    pub b: String,
}

impl Emit for ProofStep {
    fn emit(&self, w: &mut Writer, depth: u16) {
        w.begin_obj(depth);
        w.obj_key("step", depth);
        w.u32_val(self.step);
        w.obj_key("axiom", depth);
        w.str_val(&self.axiom);
        w.obj_key("a", depth);
        w.str_val(&self.a);
        w.obj_key("b", depth);
        w.str_val(&self.b);
        w.end_obj(depth);
    }
}

/// witness certificate for oracle-accepted (not chain-derivable) rewrites:
/// the exact tuple set + the outputs BOTH trees must produce. The TS
/// prover re-evaluates both trees on these tuples with BigInt masking
/// semantics; the live differential gate remains the final authority.
#[derive(Debug, Clone)]
pub struct Witness {
    /// number of argument slots (leaves) the tuples carry
    pub argc: u32,
    /// tuples[ i ][ j ] — decimal text of the u64 arg values (JS-safe as strings)
    pub tuples: Vec<Vec<String>>,
    /// expected outputs per tuple — decimal text
    pub outs: Vec<String>,
}

impl Emit for Witness {
    fn emit(&self, w: &mut Writer, depth: u16) {
        w.begin_obj(depth);
        w.obj_key("argc", depth);
        w.u32_val(self.argc);
        w.obj_key("tuples", depth);
        w.begin_arr(depth + 1);
        for t in &self.tuples {
            w.arr_sep(depth + 1);
            t.emit(w, depth + 2);
        }
        w.end_arr(depth + 1);
        w.obj_key("outs", depth);
        w.begin_arr(depth + 1);
        for s in &self.outs {
            w.arr_sep(depth + 1);
            w.str_val(s);
        }
        w.end_arr(depth + 1);
        w.end_obj(depth);
    }
}

#[derive(Debug, Clone)]
pub struct RootRewrite {
    pub id: String,
    /// original expression, VDP syntax
    pub before: String,
    pub before_latency: u32,
    /// chosen expression, VDP syntax
    pub after: String,
    pub after_latency: u32,
    /// the chosen term tree — the bridge re-emits LLVM IR from this
    pub tree: Node,
    /// "chain": the full derivation chain before ≡ after (preferred)
    /// "witness": oracle tuples only (extraction/stochastic discoveries
    ///            the axiom BFS could not derive)
    pub proof_kind: String,
    /// the derivation chain (proof_kind = "chain")
    pub proof: Vec<ProofStep>,
    /// the witness certificate (proof_kind = "witness")
    pub witness: Option<Witness>,
}

impl Emit for RootRewrite {
    fn emit(&self, w: &mut Writer, depth: u16) {
        w.begin_obj(depth);
        w.obj_key("id", depth);
        w.str_val(&self.id);
        w.obj_key("before", depth);
        w.str_val(&self.before);
        w.obj_key("beforeLatency", depth);
        w.u32_val(self.before_latency);
        w.obj_key("after", depth);
        w.str_val(&self.after);
        w.obj_key("afterLatency", depth);
        w.u32_val(self.after_latency);
        w.obj_key("tree", depth);
        self.tree.emit(w, depth + 1);
        w.obj_key("proofKind", depth);
        w.str_val(&self.proof_kind);
        w.obj_key("proof", depth);
        w.begin_arr(depth + 1);
        for s in &self.proof {
            w.arr_sep(depth + 1);
            s.emit(w, depth + 2);
        }
        w.end_arr(depth + 1);
        if let Some(wit) = &self.witness {
            w.obj_key("witness", depth);
            wit.emit(w, depth + 1);
        }
        w.end_obj(depth);
    }
}

#[derive(Debug)]
pub struct BlockResult {
    pub function: String,
    pub label: String,
    pub width: u32,
    pub roots: Vec<RootRewrite>,
    /// human-readable notes (yield reasons, skipped roots, …)
    pub note: Option<String>,
}

impl Emit for BlockResult {
    fn emit(&self, w: &mut Writer, depth: u16) {
        w.begin_obj(depth);
        w.obj_key("fn", depth);
        w.str_val(&self.function);
        w.obj_key("label", depth);
        w.str_val(&self.label);
        w.obj_key("width", depth);
        w.u32_val(self.width);
        w.obj_key("roots", depth);
        w.begin_arr(depth + 1);
        for r in &self.roots {
            w.arr_sep(depth + 1);
            r.emit(w, depth + 2);
        }
        w.end_arr(depth + 1);
        if let Some(n) = &self.note {
            w.obj_key("note", depth);
            w.str_val(n);
        }
        w.end_obj(depth);
    }
}

/// Phase 0 — the divergence log: where the rules (axiom saturation) leave
/// cost on the table that search (enumeration/stochastic) recovers, and
/// how far the best-known form still is from the trivial floor.
#[derive(Debug, Clone)]
pub struct GapRecord {
    pub function: String,
    pub label: String,
    pub width: u32,
    pub roots: u32,
    /// cost (10×latency + nodes) of the original form
    pub original_cost: u32,
    /// cost after axiom saturation + extraction (Tier 1)
    pub axiom_cost: u32,
    /// cost after the full hybrid pipeline (all tiers)
    pub search_cost: u32,
    /// trivial lower bound: non-leaf roots each need ≥1 op
    pub floor_cost: u32,
    /// which tier produced the winner: "axiom"|"enumerate"|"cegis"|"stochastic"|"none"
    pub winner: String,
}

/// serde emitted GapRecord fields AS DECLARED (no rename_all): snake_case.
impl Emit for GapRecord {
    fn emit(&self, w: &mut Writer, depth: u16) {
        w.begin_obj(depth);
        w.obj_key("fn", depth);
        w.str_val(&self.function);
        w.obj_key("label", depth);
        w.str_val(&self.label);
        w.obj_key("width", depth);
        w.u32_val(self.width);
        w.obj_key("roots", depth);
        w.u32_val(self.roots);
        w.obj_key("original_cost", depth);
        w.u32_val(self.original_cost);
        w.obj_key("axiom_cost", depth);
        w.u32_val(self.axiom_cost);
        w.obj_key("search_cost", depth);
        w.u32_val(self.search_cost);
        w.obj_key("floor_cost", depth);
        w.u32_val(self.floor_cost);
        w.obj_key("winner", depth);
        w.str_val(&self.winner);
        w.end_obj(depth);
    }
}

#[derive(Debug)]
pub struct Stats {
    pub ms: f64,
    pub blocks: u32,
    pub rewrites: u32,
    pub proof_steps: u32,
    /// rewrite wins per tier
    pub tier_wins: TierWins,
    /// oracle checks performed (tuples × trees) — the throughput signal
    pub oracle_checks: u32,
    /// induced rules this run (validated, appended to the library)
    pub induced: u32,
    /// learned rules that fired this run
    pub rule_hits: u32,
    /// counterexample tuples the CEGIS tier learned this run
    pub cegis_counterexamples: u32,
    /// valid candidates the CEGIS tier sampled per op group, ENUM_OPS
    /// order [add, sub, mul, shl, lshr, ashr, and, or, xor] — the
    /// coverage honesty (v2.6)
    pub cegis_coverage: [u32; 9],
    /// CEGIS proposals that matched the FULL constraint set E across the
    /// run — the grammar-depth signal (0 ⇒ the grammar cannot reproduce
    /// even the FAST tuple outputs; the hash-avalanche case)
    pub cegis_e_consistent: u32,
    /// level trees the CEGIS generator built this run vs the behavioral
    /// representatives that survived elimEquivalents (v2.7) — the
    /// duplicate burn made visible
    pub cegis_oe_built: u32,
    pub cegis_oe_kept: u32,
    /// roots whose tree passed the affine structural gate this run
    /// (v2.8) — {add,sub,mul-const} shapes the linear-form tier can
    /// flatten exactly
    pub affine_tried: u32,
    /// roots where the flattened form was produced (pre-Pareto)
    pub affine_flattened: u32,
    /// roots whose tree contains ≥1 div/rem node this run (v2.11) — the
    /// last unmodeled ALU class, now in the term language
    pub divrem_tried: u32,
    /// roots where ≥1 by-2ᵏ div/rem node was swapped and accepted
    pub divrem_rewritten: u32,
    /// v2.17 — WPO: stitched trace regions (multi-block hyper-blocks)
    /// examined this run
    pub stitched_regions: u32,
    /// v2.17 — the multi-pass cascade: search discoveries (pass 2) that
    /// were REIFIED into the pass-3 saturation as dynamic axioms
    pub reified_rules: u32,
    /// roots whose pass-1 rule form was beaten by the pass-3 re-saturation
    /// (the expanded ruleset found what the base one could not)
    pub resaturated: u32,
    /// v2.17 — the domino effect, counted: induced rules whose chain proof
    /// fired on a block OTHER than the one that discovered them
    pub cascade_fired: u32,
    /// v2.17 — equal-cost plateau moves the stochastic walk accepted
    /// (structural-weirdness exploration; the champion stays strict-Pareto)
    pub plateau_moves: u32,
    /// v2.26 (fused) — bounded uphill steps the walk accepted (≤3
    /// consecutive, each ≤ +20% above the climb base): exploration
    /// THROUGH more expensive forms toward a collapse. The champion
    /// register still only ever holds strict-Pareto wins.
    pub uphill_moves: u32,
    /// v2.24 — candidates the stochastic walk skipped because their
    /// structure was already in the rejected eclass-set (0 tuples spent)
    pub dedup_skips: u32,
    /// v2.24 — candidates killed by the 8-tuple corner signature before
    /// the 16/64-tuple equivalence stages ran
    pub prefilter_kills: u32,
    /// v2.25 — roots where a known-bits rule fired (pre-oracle census)
    pub bits_tried: u32,
    /// v2.25 — bits rewrites that survived the 64-tuple differential
    pub bits_rewritten: u32,
    /// v2.25 — total known-bits rules fired across all roots
    pub bits_fired: u32,
    /// v2.25 — the two-engine census: roots handed to the DEEP engine
    /// (hot or still-complex after the fast planes ran) — the paste's
    /// AeGraph/CyclicEGraph split, measured
    pub deep_triggered: u32,
    /// v2.34 — the clean-slate synthesis census, WIRED (the v2.27
    /// counters were computed in the engine but never reached Stats —
    /// the e2e drivers read None). Roots the spec-extract admitted /
    /// roots where a generator's winner passed the final differential /
    /// per-generator win counts in ENUMERATION order
    /// [closed-form, decision-tree, anf-bitslice, alien]
    pub clean_tried: u32,
    pub clean_won: u32,
    pub clean_winners: [u32; 4],
    /// v2.34 — the alien walk's census, WIRED (same discipline): ridge
    /// moves accepted / zero-seeded candidates / intrinsic wraps fired
    pub alien_ridge: u32,
    pub alien_zero: u32,
    pub alien_intrinsic: u32,
    /// v2.31 — the lift plane: pipelines in the job / strategy steps
    /// that fired / stores erased across all accepted pipelines (the
    /// deforestation ledger) / interp+circuit gate tuples proven
    pub lift_pipelines: u32,
    pub lift_fired: u32,
    pub lift_stores_before: u32,
    pub lift_stores_after: u32,
    pub lift_checks: u32,
    /// v2.35 — the GPU oracle plane's census: which plane verified the
    /// CEGIS differential batteries ("gpu" = the WGSL mirror on
    /// wgpu — vulkan native / WebGPU in the browser; "cpu" = the
    /// default zero-dependency build or an honest fallback), how many
    /// batches and (candidate×tuple) cells the GPU answered, parity
    /// mismatches (a nonzero value ALSO means the plane degraded to
    /// cpu — a diverging GPU is never trusted), and CPU fallbacks
    /// (clamps exceeded / dispatch errors).
    pub gpu_plane: String,
    pub gpu_batches: u32,
    pub gpu_cells: u64,
    pub gpu_parity_fails: u32,
    pub gpu_fallbacks: u32,
    /// per-ruleset iteration caps actually used
    pub iterations: Iterations,
}

/// serde's rename_all = "camelCase" spellings, declaration order
impl Emit for Stats {
    fn emit(&self, w: &mut Writer, depth: u16) {
        w.begin_obj(depth);
        w.obj_key("ms", depth);
        w.f64_val(self.ms);
        w.obj_key("blocks", depth);
        w.u32_val(self.blocks);
        w.obj_key("rewrites", depth);
        w.u32_val(self.rewrites);
        w.obj_key("proofSteps", depth);
        w.u32_val(self.proof_steps);
        w.obj_key("tierWins", depth);
        self.tier_wins.emit(w, depth + 1);
        w.obj_key("oracleChecks", depth);
        w.u32_val(self.oracle_checks);
        w.obj_key("induced", depth);
        w.u32_val(self.induced);
        w.obj_key("ruleHits", depth);
        w.u32_val(self.rule_hits);
        w.obj_key("cegisCounterexamples", depth);
        w.u32_val(self.cegis_counterexamples);
        w.obj_key("cegisCoverage", depth);
        w.begin_arr(depth + 1);
        for v in &self.cegis_coverage {
            w.arr_sep(depth + 1);
            w.u32_val(*v);
        }
        w.end_arr(depth + 1);
        w.obj_key("cegisEConsistent", depth);
        w.u32_val(self.cegis_e_consistent);
        w.obj_key("cegisOeBuilt", depth);
        w.u32_val(self.cegis_oe_built);
        w.obj_key("cegisOeKept", depth);
        w.u32_val(self.cegis_oe_kept);
        w.obj_key("affineTried", depth);
        w.u32_val(self.affine_tried);
        w.obj_key("affineFlattened", depth);
        w.u32_val(self.affine_flattened);
        w.obj_key("divremTried", depth);
        w.u32_val(self.divrem_tried);
        w.obj_key("divremRewritten", depth);
        w.u32_val(self.divrem_rewritten);
        w.obj_key("stitchedRegions", depth);
        w.u32_val(self.stitched_regions);
        w.obj_key("reifiedRules", depth);
        w.u32_val(self.reified_rules);
        w.obj_key("resaturated", depth);
        w.u32_val(self.resaturated);
        w.obj_key("cascadeFired", depth);
        w.u32_val(self.cascade_fired);
        w.obj_key("plateauMoves", depth);
        w.u32_val(self.plateau_moves);
        w.obj_key("uphillMoves", depth);
        w.u32_val(self.uphill_moves);
        w.obj_key("dedupSkips", depth);
        w.u32_val(self.dedup_skips);
        w.obj_key("prefilterKills", depth);
        w.u32_val(self.prefilter_kills);
        w.obj_key("bitsTried", depth);
        w.u32_val(self.bits_tried);
        w.obj_key("bitsRewritten", depth);
        w.u32_val(self.bits_rewritten);
        w.obj_key("bitsFired", depth);
        w.u32_val(self.bits_fired);
        w.obj_key("deepTriggered", depth);
        w.u32_val(self.deep_triggered);
        w.obj_key("cleanTried", depth);
        w.u32_val(self.clean_tried);
        w.obj_key("cleanWon", depth);
        w.u32_val(self.clean_won);
        w.obj_key("cleanWinners", depth);
        w.begin_arr(depth + 1);
        for v in &self.clean_winners {
            w.arr_sep(depth + 1);
            w.u32_val(*v);
        }
        w.end_arr(depth + 1);
        w.obj_key("alienRidge", depth);
        w.u32_val(self.alien_ridge);
        w.obj_key("alienZero", depth);
        w.u32_val(self.alien_zero);
        w.obj_key("alienIntrinsic", depth);
        w.u32_val(self.alien_intrinsic);
        w.obj_key("liftPipelines", depth);
        w.u32_val(self.lift_pipelines);
        w.obj_key("liftFired", depth);
        w.u32_val(self.lift_fired);
        w.obj_key("liftStoresBefore", depth);
        w.u32_val(self.lift_stores_before);
        w.obj_key("liftStoresAfter", depth);
        w.u32_val(self.lift_stores_after);
        w.obj_key("liftChecks", depth);
        w.u32_val(self.lift_checks);
        w.obj_key("gpuPlane", depth);
        w.str_val(&self.gpu_plane);
        w.obj_key("gpuBatches", depth);
        w.u32_val(self.gpu_batches);
        w.obj_key("gpuCells", depth);
        w.u64_val(self.gpu_cells);
        w.obj_key("gpuParityFails", depth);
        w.u32_val(self.gpu_parity_fails);
        w.obj_key("gpuFallbacks", depth);
        w.u32_val(self.gpu_fallbacks);
        w.obj_key("iterations", depth);
        self.iterations.emit(w, depth + 1);
        w.end_obj(depth);
    }
}

#[derive(Debug, Clone, Copy, Default)]
pub struct TierWins {
    pub axiom: u32,
    pub affine: u32,
    pub divrem: u32,
    /// v2.25 — the known-bits plane's wins (dead masks / provable bounds)
    pub bits: u32,
    pub enumerate: u32,
    pub cegis: u32,
    pub stochastic: u32,
}

impl Emit for TierWins {
    fn emit(&self, w: &mut Writer, depth: u16) {
        w.begin_obj(depth);
        w.obj_key("axiom", depth);
        w.u32_val(self.axiom);
        w.obj_key("affine", depth);
        w.u32_val(self.affine);
        w.obj_key("divrem", depth);
        w.u32_val(self.divrem);
        w.obj_key("bits", depth);
        w.u32_val(self.bits);
        w.obj_key("enumerate", depth);
        w.u32_val(self.enumerate);
        w.obj_key("cegis", depth);
        w.u32_val(self.cegis);
        w.obj_key("stochastic", depth);
        w.u32_val(self.stochastic);
        w.end_obj(depth);
    }
}

#[derive(Debug, Clone, Copy)]
pub struct Iterations {
    pub comm: u32,
    pub identity: u32,
    pub bitshift: u32,
    pub branch_elim: u32,
}

impl Emit for Iterations {
    fn emit(&self, w: &mut Writer, depth: u16) {
        w.begin_obj(depth);
        w.obj_key("comm", depth);
        w.u32_val(self.comm);
        w.obj_key("identity", depth);
        w.u32_val(self.identity);
        w.obj_key("bitshift", depth);
        w.u32_val(self.bitshift);
        w.obj_key("branchElim", depth);
        w.u32_val(self.branch_elim);
        w.end_obj(depth);
    }
}

#[derive(Debug)]
pub struct SoulOutput {
    /// "rewritten" | "unchanged" | "yield"
    pub status: String,
    pub blocks: Vec<BlockResult>,
    /// Phase 0: ranked rule-gap records (worst first, top 20)
    pub divergence: Vec<GapRecord>,
    /// Phase 3: the merged rule library discovered/validated this run —
    /// the caller persists it (global file) so the next run saturates
    /// further (the learning loop)
    pub learned: Vec<LearnedRule>,
    /// v2.31 — the lift plane's accepted pipelines (name, fired chain,
    /// before/after ledger, verified flag) — the bridge plants the ones
    /// that changed; empty array = no pipelines in the job (v2.30
    /// behavior, and the field is then omitted from the JSON)
    pub pipelines: Vec<crate::lift::PipelineResult>,
    pub stats: Stats,
}

impl Emit for SoulOutput {
    fn emit(&self, w: &mut Writer, depth: u16) {
        w.begin_obj(depth);
        w.obj_key("status", depth);
        w.str_val(&self.status);
        w.obj_key("blocks", depth);
        w.begin_arr(depth + 1);
        for b in &self.blocks {
            w.arr_sep(depth + 1);
            b.emit(w, depth + 2);
        }
        w.end_arr(depth + 1);
        if !self.divergence.is_empty() {
            w.obj_key("divergence", depth);
            w.begin_arr(depth + 1);
            for g in &self.divergence {
                w.arr_sep(depth + 1);
                g.emit(w, depth + 2);
            }
            w.end_arr(depth + 1);
        }
        if !self.learned.is_empty() {
            w.obj_key("learned", depth);
            w.begin_arr(depth + 1);
            for r in &self.learned {
                w.arr_sep(depth + 1);
                r.emit(w, depth + 2);
            }
            w.end_arr(depth + 1);
        }
        // v2.31 — the lift plane's results (omitted when no pipelines
        // ran — the v2.30 JSON is byte-compatible)
        if !self.pipelines.is_empty() {
            w.obj_key("pipelines", depth);
            w.begin_arr(depth + 1);
            for pr in &self.pipelines {
                w.arr_sep(depth + 1);
                w.begin_obj(depth + 2);
                w.obj_key("name", depth + 2);
                w.str_val(&pr.name);
                w.obj_key("fired", depth + 2);
                w.begin_arr(depth + 3);
                for f in pr.fired.iter() {
                    // arr_sep is STATEFUL (first call marks the array
                    // open, later calls emit the comma) — call it before
                    // EVERY element, unguarded (the blocks plane's idiom)
                    w.arr_sep(depth + 3);
                    w.str_val(f);
                }
                w.end_arr(depth + 3);
                w.obj_key("declined", depth + 2);
                w.begin_arr(depth + 3);
                for f in pr.declined.iter() {
                    w.arr_sep(depth + 3);
                    w.str_val(f);
                }
                w.end_arr(depth + 3);
                w.obj_key("storesBefore", depth + 2);
                w.u32_val(pr.before.stores);
                w.obj_key("storesAfter", depth + 2);
                w.u32_val(pr.after.stores);
                w.obj_key("atomsBefore", depth + 2);
                w.u32_val(pr.before.atoms);
                w.obj_key("atomsAfter", depth + 2);
                w.u32_val(pr.after.atoms);
                w.obj_key("cyclesBefore", depth + 2);
                w.u64_val(pr.before.cycles);
                w.obj_key("cyclesAfter", depth + 2);
                w.u64_val(pr.after.cycles);
                w.obj_key("mdlBefore", depth + 2);
                w.u64_val(pr.before.mdl_bits);
                w.obj_key("mdlAfter", depth + 2);
                w.u64_val(pr.after.mdl_bits);
                w.obj_key("interpChecks", depth + 2);
                w.u32_val(pr.interp_checks);
                w.obj_key("circuitChecks", depth + 2);
                w.u32_val(pr.circuit_checks);
                w.obj_key("verified", depth + 2);
                w.bool_val(pr.verified);
                w.obj_key("best", depth + 2);
                pr.best.emit_json(w, depth + 3);
                w.end_obj(depth + 2);
            }
            w.end_arr(depth + 1);
        }
        w.obj_key("stats", depth);
        self.stats.emit(w, depth + 1);
        w.end_obj(depth);
    }
}

/* ------------------------------------------------------------------ */
/* Node emission                                                       */
/* ------------------------------------------------------------------ */

impl Emit for Node {
    fn emit(&self, w: &mut Writer, depth: u16) {
        w.begin_obj(depth);
        w.obj_key("op", depth);
        w.str_val(self.op_name());
        match self {
            Node::Arg { idx } => {
                w.obj_key("idx", depth);
                w.u32_val(*idx);
            }
            Node::Const { v } => {
                w.obj_key("v", depth);
                w.str_val(v);
            }
            Node::Icmp { pred, kids } => {
                w.obj_key("pred", depth);
                w.str_val(pred);
                emit_kids2(w, depth, kids);
            }
            Node::Sel { kids } => emit_kids3(w, depth, kids),
            Node::Add { kids }
            | Node::Sub { kids }
            | Node::Mul { kids }
            | Node::Shl { kids }
            | Node::LShr { kids }
            | Node::AShr { kids }
            | Node::And { kids }
            | Node::Or { kids }
            | Node::Xor { kids }
            | Node::UDiv { kids }
            | Node::SDiv { kids }
            | Node::URem { kids }
            | Node::SRem { kids }
            | Node::ClMul { kids }
            | Node::Ovf { kids } => emit_kids2(w, depth, kids),
            Node::Cttz { kids } | Node::Ctlz { kids } | Node::Ctpop { kids } => {
                emit_kids1(w, depth, kids)
            }
        }
        w.end_obj(depth);
    }
}

/// v2.27 — the unary kids array (one item)
fn emit_kids1(w: &mut Writer, obj_depth: u16, kids: &Node) {
    let d = obj_depth + 1;
    w.obj_key("kids", obj_depth);
    w.begin_arr(d);
    w.arr_sep(d);
    kids.emit(w, d + 1);
    w.end_arr(d);
}

fn emit_kids2(w: &mut Writer, obj_depth: u16, kids: &(Node, Node)) {
    // the kids array is the value of the node's "kids" key: it sits at
    // obj_depth + 1; its items (node objects) at obj_depth + 2
    let d = obj_depth + 1;
    w.obj_key("kids", obj_depth);
    w.begin_arr(d);
    w.arr_sep(d);
    kids.0.emit(w, d + 1);
    w.arr_sep(d);
    kids.1.emit(w, d + 1);
    w.end_arr(d);
}

fn emit_kids3(w: &mut Writer, obj_depth: u16, kids: &(Node, Node, Node)) {
    let d = obj_depth + 1;
    w.obj_key("kids", obj_depth);
    w.begin_arr(d);
    w.arr_sep(d);
    kids.0.emit(w, d + 1);
    w.arr_sep(d);
    kids.1.emit(w, d + 1);
    w.arr_sep(d);
    kids.2.emit(w, d + 1);
    w.end_arr(d);
}

/* ------------------------------------------------------------------ */
/* bin helper (constructor from op name)                               */
/* ------------------------------------------------------------------ */

/// build a binary node from the op name (the decode dispatch uses it;
/// the selftest has axioms::make_bin for the same purpose)
pub fn bin_node(op: &str, kids: (Node, Node)) -> Option<Node> {
    let k = Rc::new(kids);
    Some(match op {
        "add" => Node::Add { kids: k },
        "sub" => Node::Sub { kids: k },
        "mul" => Node::Mul { kids: k },
        "shl" => Node::Shl { kids: k },
        "lshr" => Node::LShr { kids: k },
        "ashr" => Node::AShr { kids: k },
        "and" => Node::And { kids: k },
        "or" => Node::Or { kids: k },
        "xor" => Node::Xor { kids: k },
        "udiv" => Node::UDiv { kids: k },
        "sdiv" => Node::SDiv { kids: k },
        "urem" => Node::URem { kids: k },
        "srem" => Node::SRem { kids: k },
        "clmul" => Node::ClMul { kids: k },
        "ovf" => Node::Ovf { kids: k },
        _ => return None,
    })
}

/// v2.27 — the unary constructor (the intrinsics trio; mirrors bin_node)
pub fn un_node(op: &str, kid: Node) -> Option<Node> {
    let k = Rc::new(kid);
    Some(match op {
        "cttz" => Node::Cttz { kids: k },
        "ctlz" => Node::Ctlz { kids: k },
        "ctpop" => Node::Ctpop { kids: k },
        _ => return None,
    })
}

/* ------------------------------------------------------------------ */
/* the workbench DSL parser (v2.38 — moved here so gfx and native      */
/* tests share ONE parser with the editor)                             */
/* ------------------------------------------------------------------ */

/// `id = expr` / `fn:label w64 hot region` header lines → a Job.
/// Pure: the budget comes from the caller (the UI reads its input).
pub fn parse_dsl(text: &str, budget_ms: u32) -> Result<Job, String> {
    let mut blocks: Vec<BlockInput> = Vec::new();
    let mut cur: Option<BlockInput> = None;
    for (lineno, raw) in text.lines().enumerate() {
        let line = raw.split(';').next().unwrap_or("").trim();
        if line.is_empty() {
            continue;
        }
        if let Some(rest) = line.strip_prefix("fn") {
            let rest = rest.strip_prefix(':').unwrap_or(rest);
            if rest.starts_with(|ch: char| ch.is_ascii_alphabetic() || ch == '_') {
                if let Some(b) = cur.take() {
                    if !b.roots.is_empty() {
                        blocks.push(b);
                    }
                }
                let mut parts = rest.split_whitespace();
                let tag = parts.next().unwrap_or("misc");
                let (function, label) = tag.split_once(':').unwrap_or((tag, "misc"));
                let mut width = 64u32;
                let mut hot = true;
                let mut region = false;
                for p in parts {
                    if let Some(w) = p.strip_prefix('w') {
                        width = w.parse().map_err(|_| format!("line {}: bad width {w:?}", lineno + 1))?;
                    } else if p == "cold" {
                        hot = false;
                    } else if p == "region" {
                        region = true;
                    }
                }
                cur = Some(BlockInput {
                    function: function.into(),
                    label: label.into(),
                    width,
                    hot,
                    region,
                    roots: Vec::new(),
                });
                continue;
            }
        }
        let (id, expr) = line
            .split_once('=')
            .ok_or_else(|| format!("line {}: want `id = expr` or `fn:label`", lineno + 1))?;
        let id = id.trim();
        let (tree, tail) = parse_expr_dsl(expr)?;
        if !tail.trim().is_empty() {
            return Err(format!("line {}: trailing junk {tail:?}", lineno + 1));
        }
        let b = cur.as_mut().ok_or_else(|| format!("line {}: root before any fn: header", lineno + 1))?;
        b.roots.push(RootInput { id: id.into(), tree });
    }
    if let Some(b) = cur.take() {
        if !b.roots.is_empty() {
            blocks.push(b);
        }
    }
    if blocks.is_empty() {
        return Err("no roots — add a `fn:label` header and `id = expr` lines".into());
    }
    Ok(Job { version: 1, budget_ms, rules: vec![], blocks, pipelines: vec![] })
}

/// one s-expression → (tree, remaining text). Ops: the 22 engine ops +
/// icmp.pred glue + sel(c,t,f); `a0..a9` args, `c:V` consts.
pub fn parse_expr_dsl(expr: &str) -> Result<(Node, &str), String> {
    parse_expr_inner(expr)
}

fn parse_expr_inner(expr: &str) -> Result<(Node, &str), String> {
    let s = expr.trim_start();
    // atom
    let atom_end = s.find(|ch: char| ch == '(' || ch == ')' || ch == ',' || ch.is_whitespace()).unwrap_or(s.len());
    let (atom, rest) = s.split_at(atom_end);
    let rest = rest.trim_start();
    if let Some(r) = rest.strip_prefix('(') {
        // fn application: atom is the op, r the kids
        let mut kids: Vec<Node> = Vec::new();
        let mut cur = r;
        loop {
            let c = cur.trim_start();
            if let Some(after) = c.strip_prefix(')') {
                return Ok((build_op_node(atom, kids)?, after));
            }
            if c.is_empty() {
                return Err("unbalanced parens".into());
            }
            // comma separator between kids (gfx DSL style: mul(a0, a2))
            let c = c.strip_prefix(',').unwrap_or(c);
            let c = c.trim_start();
            if let Some(after) = c.strip_prefix(')') {
                return Ok((build_op_node(atom, kids)?, after));
            }
            let (kid, next) = parse_expr_inner(c)?;
            kids.push(kid);
            cur = next;
        }
    }
    // leaf
    if let Some(idx) = atom.strip_prefix('a') {
        if let Ok(i) = idx.parse::<u32>() {
            return Ok((Node::Arg { idx: i }, rest));
        }
    }
    if let Some(v) = atom.strip_prefix("c:") {
        if v.parse::<i64>().is_ok() {
            return Ok((Node::Const { v: v.into() }, rest));
        }
        return Err(format!("bad const {atom:?}"));
    }
    if atom == "true" {
        return Ok((Node::Const { v: "1".into() }, rest));
    }
    if atom == "false" {
        return Ok((Node::Const { v: "0".into() }, rest));
    }
    if !atom.is_empty() {
        return Err(format!("unknown atom {atom:?}"));
    }
    Err("empty expression".into())
}

fn build_op_node(op: &str, mut kids: Vec<Node>) -> Result<Node, String> {
    match op {
        "add" | "sub" | "mul" | "shl" | "lshr" | "ashr" | "and" | "or" | "xor"
        | "udiv" | "sdiv" | "urem" | "srem" | "clmul" | "ovf" => {
            if kids.len() != 2 {
                return Err(format!("{op} wants 2 kids, got {}", kids.len()));
            }
            let (x, y) = (kids.remove(0), kids.remove(0));
            bin_node(op, (x, y)).ok_or(format!("bad op {op}"))
        }
        "cttz" | "ctlz" | "ctpop" => {
            if kids.len() != 1 {
                return Err(format!("{op} wants 1 kid, got {}", kids.len()));
            }
            un_node(op, kids.remove(0)).ok_or(format!("bad op {op}"))
        }
        "sel" => {
            if kids.len() != 3 {
                return Err(format!("sel wants 3 kids, got {}", kids.len()));
            }
            let c = kids.remove(0);
            let x = kids.remove(0);
            let y = kids.remove(0);
            Ok(Node::Sel { kids: std::rc::Rc::new((c, x, y)) })
        }
        other => {
            if let Some(pred) = other.strip_prefix("icmp.") {
                if kids.len() != 2 {
                    return Err(format!("icmp.{pred} wants 2 kids, got {}", kids.len()));
                }
                let (x, y) = (kids.remove(0), kids.remove(0));
                Ok(Node::Icmp { pred: pred.into(), kids: std::rc::Rc::new((x, y)) })
            } else {
                Err(format!("unknown op {other:?} (22 ops + icmp/sel)"))
            }
        }
    }
}
