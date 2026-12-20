//! OmniMath·ast — expression AST, structural equality/hashing, the flop
//! ledger, and the pretty printer (the Rust port of `ast.py`).
//!
//! The op contract mirrors MOSAIC's determinism contract: the pixel path
//! uses only `+ - * / sqrt abs min max select` (plus copysign, which the
//! Kahan solve uses, and boolean compares inside selects).  Every rewrite
//! either preserves the IEEE-754 binary32 result bits by construction, or
//! is guarded by a machine-checked condition; anything else is rejected.
//!
//! `Const` stores the f32 BIT PATTERN (NaNs canonicalized), which is what
//! Python's `_key()` achieves with its struct-pack key: -0.0 ≠ 0.0,
//! all NaNs equal.

use super::f32 as F;

// op → (unit flops, weighted cost) — unit matches the report's ledger
// style (every arithmetic/op counts 1); weighted prices div/sqrt like
// real HW.
pub fn unit_cost(op: &str) -> u32 {
    match op {
        "+" | "-" | "*" | "/" | "sqrt" | "abs" | "min" | "max" | "copysign"
        | "sel" | "cmp" | "and" | "or" | "not" => 1,
        "neg" | "const" | "var" | "fma" => 0, // fma priced where applied
        _ => 0,
    }
}

pub fn weighted_cost(op: &str) -> f64 {
    match op {
        "+" | "-" | "*" | "abs" | "min" | "max" | "copysign" | "sel" | "cmp"
        | "and" | "or" | "not" => 1.0,
        "/" | "sqrt" => 4.0,
        "neg" | "const" | "var" | "fma" => 0.0,
        _ => 0.0,
    }
}

#[derive(Clone, Debug, PartialEq, Eq, Hash)]
pub enum Node {
    /// f32 bit pattern (NaN canonicalized to 0x7FC00000)
    Const(u32),
    Var(String),
    /// + - * / min max copysign
    Bin(BinOp, Box<Node>, Box<Node>),
    /// neg abs sqrt
    Un(UnOp, Box<Node>),
    Cmp(CmpOp, Box<Node>, Box<Node>),
    And(Box<Node>, Box<Node>),
    Or(Box<Node>, Box<Node>),
    /// select(cond, then, else) — the ternary
    Sel(Box<Node>, Box<Node>, Box<Node>),
    /// fused multiply-add (tier B only — never in the strict contract)
    Fma(Box<Node>, Box<Node>, Box<Node>),
}

#[derive(Clone, Copy, Debug, PartialEq, Eq, Hash)]
pub enum BinOp {
    Add,
    Sub,
    Mul,
    Div,
    Min,
    Max,
    Copysign,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq, Hash)]
pub enum UnOp {
    Neg,
    Abs,
    Sqrt,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq, Hash)]
pub enum CmpOp {
    Lt,
    Le,
    Gt,
    Ge,
    Eq,
    Ne,
}

impl BinOp {
    pub fn as_str(self) -> &'static str {
        match self {
            BinOp::Add => "+",
            BinOp::Sub => "-",
            BinOp::Mul => "*",
            BinOp::Div => "/",
            BinOp::Min => "min",
            BinOp::Max => "max",
            BinOp::Copysign => "copysign",
        }
    }
    pub fn name(self) -> &'static str {
        self.as_str()
    }
}

impl UnOp {
    pub fn as_str(self) -> &'static str {
        match self {
            UnOp::Neg => "neg",
            UnOp::Abs => "abs",
            UnOp::Sqrt => "sqrt",
        }
    }
}

impl CmpOp {
    pub fn as_str(self) -> &'static str {
        match self {
            CmpOp::Lt => "<",
            CmpOp::Le => "<=",
            CmpOp::Gt => ">",
            CmpOp::Ge => ">=",
            CmpOp::Eq => "==",
            CmpOp::Ne => "!=",
        }
    }
}

impl Node {
    pub fn constant(v: f64) -> Node {
        if v.is_nan() {
            return Node::Const(0x7FC0_0000);
        }
        Node::Const((v as f32).to_bits())
    }

    /// the f32-valued f64 this Const carries
    pub fn const_value(&self) -> Option<f64> {
        match self {
            Node::Const(bits) => Some(f32::from_bits(*bits) as f64),
            _ => None,
        }
    }

    pub fn var(name: &str) -> Node {
        Node::Var(name.to_string())
    }

    pub fn op_name(&self) -> &'static str {
        match self {
            Node::Const(_) => "const",
            Node::Var(_) => "var",
            Node::Bin(o, ..) => o.name(),
            Node::Un(o, _) => o.as_str(),
            Node::Cmp(..) => "cmp",
            Node::And(..) => "and",
            Node::Or(..) => "or",
            Node::Sel(..) => "sel",
            Node::Fma(..) => "fma",
        }
    }

    pub fn kids(&self) -> Vec<&Node> {
        match self {
            Node::Const(_) | Node::Var(_) => vec![],
            Node::Bin(_, a, b) | Node::Cmp(_, a, b) | Node::And(a, b)
            | Node::Or(a, b) => vec![a, b],
            Node::Un(_, a) => vec![a],
            Node::Sel(c, t, e) | Node::Fma(c, t, e) => vec![c, t, e],
        }
    }

    pub fn map_kids(&self, f: &mut impl FnMut(&Node) -> Node) -> Node {
        let mut m = |b: &Box<Node>| Box::new(f(b));
        match self {
            Node::Const(_) | Node::Var(_) => self.clone(),
            Node::Bin(op, a, b) => Node::Bin(*op, m(a), m(b)),
            Node::Un(op, a) => Node::Un(*op, m(a)),
            Node::Cmp(op, a, b) => Node::Cmp(*op, m(a), m(b)),
            Node::And(a, b) => Node::And(m(a), m(b)),
            Node::Or(a, b) => Node::Or(m(a), m(b)),
            Node::Sel(c, t, e) => Node::Sel(m(c), m(t), m(e)),
            Node::Fma(x, y, z) => Node::Fma(m(x), m(y), m(z)),
        }
    }

    /// Python ledger semantics: `table.get(getattr(self, "op", "const"), 0)`
    /// — a Cmp node's op attribute is the operator STRING ("<"), which is
    /// not in the table (0), and Sel/And/Or have no op attribute at all
    /// ("const" → 0).  Fma overrides cost() = 1 + kids.
    pub fn node_unit_cost(n: &Node) -> u32 {
        match n {
            Node::Fma(..) => 1,
            Node::Bin(op, ..) => unit_cost(op.name()),
            Node::Un(op, _) => unit_cost(op.as_str()),
            _ => 0, // Cmp/And/Or/Sel/Const/Var
        }
    }

    pub fn node_weighted_cost(n: &Node) -> f64 {
        match n {
            Node::Fma(..) => 1.0,
            Node::Bin(op, ..) => weighted_cost(op.name()),
            Node::Un(op, _) => weighted_cost(op.as_str()),
            _ => 0.0,
        }
    }

    pub fn cost(&self) -> u32 {
        Self::node_unit_cost(self) + self.kids().iter().map(|k| k.cost()).sum::<u32>()
    }

    pub fn wcost(&self) -> f64 {
        Self::node_weighted_cost(self)
            + self.kids().iter().map(|k| k.wcost()).sum::<f64>()
    }

    pub fn size(&self) -> u32 {
        1 + self.kids().iter().map(|k| k.size()).sum::<u32>()
    }
}

#[derive(Clone, Debug, PartialEq, Eq, Hash)]
pub struct Let {
    pub name: String,
    pub expr: Node,
}

#[derive(Clone, Debug, PartialEq, Eq, Hash)]
pub struct Program {
    pub lets: Vec<Let>,
    pub ret: Node,
}

impl Program {
    pub fn cost(&self) -> u32 {
        self.lets.iter().map(|l| l.expr.cost()).sum::<u32>() + self.ret.cost()
    }

    pub fn wcost(&self) -> f64 {
        self.lets.iter().map(|l| l.expr.wcost()).sum::<f64>() + self.ret.wcost()
    }

    /// Cost with every let inlined once (the honest per-visit count when a
    /// binding is used multiple times).
    pub fn flat_ops(&self) -> u32 {
        let cache: std::collections::HashMap<&str, &Node> =
            self.lets.iter().map(|l| (l.name.as_str(), &l.expr)).collect();
        fn expand(n: &Node, cache: &std::collections::HashMap<&str, &Node>) -> u32 {
            if let Node::Var(name) = n {
                if let Some(e) = cache.get(name.as_str()) {
                    return expand(e, cache);
                }
            }
            Node::node_unit_cost(n)
                + n.kids().iter().map(|k| expand(k, cache)).sum::<u32>()
        }
        self.lets.iter().map(|l| expand(&l.expr, &cache)).sum::<u32>()
            + expand(&self.ret, &cache)
    }

    /// free variables (Vars not bound by any let)
    pub fn free_vars(&self) -> std::collections::BTreeSet<String> {
        let mut out = std::collections::BTreeSet::new();
        fn walk(n: &Node, out: &mut std::collections::BTreeSet<String>) {
            if let Node::Var(v) = n {
                out.insert(v.clone());
            }
            for k in n.kids() {
                walk(k, out);
            }
        }
        for l in &self.lets {
            walk(&l.expr, &mut out);
        }
        walk(&self.ret, &mut out);
        let bound: std::collections::HashSet<&String> =
            self.lets.iter().map(|l| &l.name).collect();
        out.retain(|v| !bound.contains(v));
        out
    }
}

/// Substitute Var nodes per mapping (name → Node). Bottom-up rebuild.
pub fn subst(node: &Node, mapping: &std::collections::HashMap<String, Node>) -> Node {
    if let Node::Var(name) = node {
        if let Some(n) = mapping.get(name) {
            return n.clone();
        }
        return node.clone();
    }
    node.map_kids(&mut |k| subst(k, mapping))
}

// ---------------------------------------------------------------------------
// pretty printer (the "format" side: emits the cheaper program back out)

/// Python's repr() for finite floats: shortest round-trip digits, fixed
/// notation for -4 ≤ k < 16, else d.ddde±KK.  -0.0 stays signed.
pub fn py_repr(v: f64) -> String {
    if v.is_nan() || v.is_infinite() {
        // callers handle these before reaching here (const literal forms)
        return if v.is_nan() { "nan".into() } else if v > 0.0 { "inf".into() } else { "-inf".into() };
    }
    // shortest digits + decimal exponent via Rust's shortest-format LowerExp
    let s = format!("{:e}", v); // e.g. "-2.5e3" / "1e-7" / "0e0"
    let (neg, body) = if let Some(r) = s.strip_prefix('-') {
        (true, r)
    } else {
        (false, s.as_str())
    };
    let (mant, exp) = body.split_once('e').expect("LowerExp shape");
    let k: i64 = exp.parse().expect("exponent");
    let digits: String = mant.chars().filter(|c| *c != '.').collect();
    // strip trailing zeros of the digit string (e.g. "20" from "2.0e1")
    let digits = digits.trim_end_matches('0');
    let digits = if digits.is_empty() { "0" } else { digits };
    let n = digits.len() as i64;

    let mut out = String::new();
    if neg {
        out.push('-');
    }
    if k >= -4 && k < 16 {
        // fixed notation
        if k >= n - 1 {
            // integral: digits followed by zeros, then ".0"
            out.push_str(digits);
            for _ in 0..(k - n + 1) {
                out.push('0');
            }
            out.push_str(".0");
        } else if k >= 0 {
            out.push_str(&digits[..(k + 1) as usize]);
            out.push('.');
            out.push_str(&digits[(k + 1) as usize..]);
        } else {
            out.push_str("0.");
            for _ in 0..(-k - 1) {
                out.push('0');
            }
            out.push_str(digits);
        }
    } else {
        // exponent notation: d1[.d2…]e±KK
        out.push_str(&digits[..1]);
        if n > 1 {
            out.push('.');
            out.push_str(&digits[1..]);
        }
        out.push('e');
        if k < 0 {
            out.push('-');
        } else {
            out.push('+');
        }
        let ak = k.abs();
        if ak < 10 {
            out.push('0');
        }
        out.push_str(&ak.to_string());
    }
    out
}

/// Python `expr_str`: inf/NaN render as divisions (parseable literals).
pub fn expr_str(n: &Node) -> String {
    match n {
        Node::Const(bits) => {
            let v = f32::from_bits(*bits) as f64;
            if v.is_nan() {
                "(0.0/0.0)".into()
            } else if v == F::INF {
                "(1.0/0.0)".into()
            } else if v == F::NINF {
                "(-1.0/0.0)".into()
            } else {
                let s = py_repr(v);
                if s.contains('.') || s.contains('e') || s.contains('E') {
                    s
                } else {
                    s + ".0"
                }
            }
        }
        Node::Var(name) => name.clone(),
        Node::Bin(op, a, b) => match op {
            BinOp::Min | BinOp::Max | BinOp::Copysign => {
                format!("{}({}, {})", op.as_str(), expr_str(a), expr_str(b))
            }
            _ => format!("({} {} {})", expr_str(a), op.as_str(), expr_str(b)),
        },
        Node::Un(UnOp::Neg, a) => format!("(-{})", expr_str(a)),
        Node::Un(op, a) => format!("{}({})", op.as_str(), expr_str(a)),
        Node::Cmp(op, a, b) => {
            format!("({} {} {})", expr_str(a), op.as_str(), expr_str(b))
        }
        Node::And(a, b) => format!("({} && {})", expr_str(a), expr_str(b)),
        Node::Or(a, b) => format!("({} || {})", expr_str(a), expr_str(b)),
        Node::Sel(c, t, e) => format!(
            "({} ? {} : {})",
            expr_str(c),
            expr_str(t),
            expr_str(e)
        ),
        Node::Fma(x, y, z) => format!(
            "fma({}, {}, {})",
            expr_str(x),
            expr_str(y),
            expr_str(z)
        ),
    }
}

pub fn program_str(p: &Program, indent: &str) -> String {
    let mut lines: Vec<String> = p
        .lets
        .iter()
        .map(|l| format!("{}let {} = {};", indent, l.name, expr_str(&l.expr)))
        .collect();
    lines.push(format!("{}ret {}", indent, expr_str(&p.ret)));
    lines.join("\n")
}
