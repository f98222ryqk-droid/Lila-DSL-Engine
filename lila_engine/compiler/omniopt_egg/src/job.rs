//! Minimal SOUL job types for the in-compiler EGGCORE wiring (Node/LearnedRule/RootInput).
//! The Node enum and its accessors mirror tools/omniopt/soul/src/job.rs.
use std::rc::Rc;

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
}

#[derive(Clone, Debug, PartialEq, Eq, Hash)]
pub struct LearnedRule {
    pub id: String,
    pub width: u32,
    pub lhs: Node,
    pub rhs: Node,
    pub origin: String,
    pub hits: u32,
}

#[derive(Debug, Clone)]
pub struct RootInput {
    pub id: String,
    pub tree: Node,
}
