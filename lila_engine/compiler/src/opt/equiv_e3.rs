//! Slice E3 — integer rewrite coverage and range-width bounds for the oracle.
//! Kept in a child module of `opt::equiv` so the E2 verdict/sabotage machinery
//! stays unchanged; this module adds width metadata, integer-expression
//! extraction from real LILA-SSA, and the E3 wider-than-16-bit rule.

use super::*;

/// Slice E3 width/range metadata derived from the checker Ctx after the range
/// pass (narrowed field widths) and from declared integer array element widths.
#[derive(Debug, Clone, Default)]
pub struct WidthInfo {
    /// per typed field index: declared/narrowed integer width
    pub tf_bits: Vec<Option<u32>>,
    /// per array id: declared integer element width
    pub arr_bits: Vec<Option<u32>>,
    /// per function name: optional declared width per parameter register
    pub param_bits: HashMap<String, Vec<Option<u32>>>,
    /// max width synthesized by the range pass for narrowed fields
    pub synth_width: Option<u32>,
}

fn field_bits(f: &crate::checker::FieldInfo) -> Option<u32> {
    use crate::checker::VT;
    match f.vt {
        VT::Int => Some(f.bits as u32),
        VT::Bool => Some(1),
        _ => None,
    }
}

fn ty_bits(t: &crate::ast::Ty) -> Option<u32> {
    use crate::ast::Ty;
    match t {
        Ty::UInt(b) | Ty::SInt(b) => Some(*b as u32),
        Ty::Bool => Some(1),
        _ => None,
    }
}

impl WidthInfo {
    /// Build from the post-optimizer Ctx. `narrowed` is the range pass output
    /// `(field, declared_bits, synthesized_bits)`; the synthesized width is
    /// used as the program-wide range bound when all candidate values fit it.
    pub fn from_ctx(ctx: &crate::checker::Ctx, narrowed: &[(String, u8, u8)]) -> Self {
        let mut tf_bits = Vec::new();
        for g in &ctx.globals {
            tf_bits.push(field_bits(g));
        }
        for e in &ctx.entities {
            for f in &e.fields {
                tf_bits.push(field_bits(f));
            }
        }
        let arr_bits = ctx.arrays.iter().map(|a| ty_bits(&a.elem_ty)).collect();
        let synth_width = narrowed
            .iter()
            .map(|(_, _, w)| *w as u32)
            .filter(|w| *w > 0)
            .max();
        WidthInfo { tf_bits, arr_bits, param_bits: HashMap::new(), synth_width }
    }
}

fn natural_ty_bits(t: SsaTy) -> u32 {
    match t {
        SsaTy::Bool => 1,
        SsaTy::U64 => 64,
        _ => 32,
    }
}

fn bits_needed(v: u128) -> u32 {
    let mut n = 1u32;
    let mut x = v;
    while x > 1 {
        x >>= 1;
        n += 1;
    }
    n
}

#[derive(Clone)]
pub struct WNode {
    pub node: EggNode,
    /// max width needed by any intermediate value in this tree
    pub max_bits: u32,
    /// natural SSA/declared source width (for the "bounded" distinction)
    pub natural: u32,
    lo: i128,
    hi: i128,
    exact: bool,
    has_op: bool,
}

fn leaf_wnode(node: EggNode, natural: u32, hint: Option<u32>, has_op: bool) -> WNode {
    if let Some(h) = hint {
        if h <= 16 {
            return WNode {
                node, max_bits: h, natural, lo: 0, hi: (1i128 << h) - 1,
                exact: true, has_op,
            };
        }
        return WNode { node, max_bits: h, natural, lo: 0, hi: 0, exact: false, has_op };
    }
    if natural <= 16 {
        WNode { node, max_bits: natural, natural, lo: 0, hi: (1i128 << natural) - 1, exact: true, has_op }
    } else {
        WNode { node, max_bits: natural, natural, lo: 0, hi: 0, exact: false, has_op }
    }
}

fn mk_bin(op: &str, l: &WNode, r: &WNode, natural: u32, node: EggNode) -> WNode {
    let (mut lo, mut hi, mut exact) = (0i128, 0i128, l.exact && r.exact);
    let mut bits = l.max_bits.max(r.max_bits);
    if exact && l.max_bits <= 16 && r.max_bits <= 16 {
        match op {
            "add" => { lo = l.lo + r.lo; hi = l.hi + r.hi; }
            "sub" => { lo = l.lo - r.hi; hi = l.hi - r.lo; }
            "mul" => {
                let c = [l.lo * r.lo, l.lo * r.hi, l.hi * r.lo, l.hi * r.hi];
                lo = *c.iter().min().unwrap(); hi = *c.iter().max().unwrap();
            }
            "and" => { lo = 0; hi = l.hi.min(r.hi); }
            "or" | "xor" => {
                let m = bits_needed(l.hi.max(r.hi) as u128);
                lo = 0; hi = (1i128 << m) - 1;
            }
            _ => {}
        }
        if lo < 0 || hi < 0 {
            exact = false;
            bits = 32;
        } else {
            let b = bits_needed(hi as u128);
            bits = bits.max(b);
            if bits > 16 { exact = false; }
        }
    }
    WNode {
        node, max_bits: bits, natural, lo: if exact { lo } else { 0 }, hi: if exact { hi } else { 0 },
        exact, has_op: true,
    }
}

fn mk_cmp(l: &WNode, r: &WNode, natural: u32, node: EggNode) -> WNode {
    let bits = l.max_bits.max(r.max_bits).max(1);
    let exact = l.exact && r.exact && bits <= 16;
    WNode { node, max_bits: bits, natural, lo: 0, hi: 1, exact, has_op: true }
}

fn leaf_arg_map(pre: &Function) -> HashMap<String, u32> {
    let mut keys: Vec<String> = Vec::new();
    for (i, p) in pre.params.iter().enumerate() {
        if !matches!(p.ty, SsaTy::F32 | SsaTy::F64 | SsaTy::Void) {
            keys.push(format!("p{i}"));
        }
    }
    for b in &pre.blocks {
        for inst in &b.insts {
            match &inst.kind {
                InstKind::GlobalLoad { tf } if !matches!(inst.ty, SsaTy::F32 | SsaTy::F64) => {
                    keys.push(format!("g{tf}"));
                }
                InstKind::Native { op, refs, args }
                    if op == "arr_load" && args.len() == 1 && refs.len() == 1
                        && !matches!(inst.ty, SsaTy::F32 | SsaTy::F64) => {
                    keys.push(format!("a{}", refs[0]));
                }
                _ => {}
            }
        }
    }
    keys.sort();
    keys.dedup();
    keys.into_iter().enumerate().map(|(i, k)| (k, i as u32)).collect()
}

fn arg_idx(map: &HashMap<String, u32>, key: &str) -> u32 {
    map.get(key).copied().unwrap_or(0)
}

/// Build pure integer/bool expression DAGs for one function. Returns the map
/// of all built (block,dst) nodes and the maximal expression roots.
pub fn build_expr_nodes(
    f: &Function,
    wa: &WidthInfo,
    arg_map: &HashMap<String, u32>,
) -> (HashMap<(u32, Reg), WNode>, Vec<(u32, Reg, WNode)>) {
    let mut all: HashMap<(u32, Reg), WNode> = HashMap::new();
    let mut roots: Vec<(u32, Reg, WNode)> = Vec::new();
    let mut reg_ty: HashMap<Reg, SsaTy> = HashMap::new();
    for (i, p) in f.params.iter().enumerate() {
        reg_ty.insert(i as Reg, p.ty);
    }
    for b in &f.blocks {
        for inst in &b.insts {
            reg_ty.insert(inst.dst, inst.ty);
        }
    }
    let param_hint = wa.param_bits.get(&f.name);
    for b in &f.blocks {
        let mut regs: HashMap<Reg, WNode> = HashMap::new();
        let mut used: std::collections::HashSet<Reg> = std::collections::HashSet::new();
        let leaf_param = |r: Reg, regs: &HashMap<Reg, WNode>| -> Option<WNode> {
            if let Some(w) = regs.get(&r) { return Some(w.clone()); }
            if (r as usize) < f.params.len() {
                let ty = f.params[r as usize].ty;
                if matches!(ty, SsaTy::F32 | SsaTy::F64 | SsaTy::Void) { return None; }
                let hint = param_hint.and_then(|v| v.get(r as usize)).copied().flatten();
                let node = EggNode::Arg { idx: arg_idx(arg_map, &format!("p{r}")) };
                return Some(leaf_wnode(node, natural_ty_bits(ty), hint, false));
            }
            None
        };
        for inst in &b.insts {
            let ty = inst.ty;
            let int_ty = !matches!(ty, SsaTy::F32 | SsaTy::F64 | SsaTy::Q32_32 | SsaTy::Void | SsaTy::Handle);
            match &inst.kind {
                InstKind::Const(cv) if int_ty => {
                    let v: i128 = match cv {
                        ConstVal::Bool(v) => *v as i128,
                        ConstVal::I32(v) => *v as i128,
                        ConstVal::U32(v) => *v as i128,
                        ConstVal::U64(v) => *v as i128,
                        _ => continue,
                    };
                    let w = if v >= 0 { bits_needed(v as u128) } else { natural_ty_bits(ty) };
                    let w = w.max(1);
                    let node = EggNode::Const { v: Rc::from(v.to_string()) };
                    let exact = v >= 0 && w <= 16;
                    regs.insert(inst.dst, WNode {
                        node, max_bits: w, natural: natural_ty_bits(ty), lo: if exact { v } else { 0 },
                        hi: if exact { v } else { 0 }, exact, has_op: false,
                    });
                }
                InstKind::GlobalLoad { tf } if int_ty => {
                    let hint = wa.tf_bits.get(*tf as usize).copied().flatten();
                    let node = EggNode::Arg { idx: arg_idx(arg_map, &format!("g{tf}")) };
                    regs.insert(inst.dst, leaf_wnode(node, natural_ty_bits(ty), hint, false));
                }
                InstKind::Native { op, refs, args } if int_ty && op == "arr_load" && args.len() == 1 && refs.len() == 1 => {
                    let idx_const = match regs.get(&args[0]).map(|w| &w.node) {
                        Some(EggNode::Const { v }) => Some(v.to_string()),
                        _ => None,
                    };
                    if idx_const.is_some() {
                        let hint = wa.arr_bits.get(refs[0] as usize).copied().flatten();
                        let key = format!("a{}", refs[0]);
                        let node = EggNode::Arg { idx: arg_idx(arg_map, &key) };
                        regs.insert(inst.dst, leaf_wnode(node, natural_ty_bits(ty), hint, false));
                    }
                }
                InstKind::Cast { src } if int_ty => {
                    let src_int = reg_ty.get(src).map(|t| !matches!(t, SsaTy::F32 | SsaTy::F64 | SsaTy::Q32_32 | SsaTy::Handle)).unwrap_or(false);
                    if src_int {
                        if let Some(w) = leaf_param(*src, &regs).or_else(|| regs.get(src).cloned()) {
                            let mut out = w.clone();
                            out.natural = out.natural.max(natural_ty_bits(ty));
                            regs.insert(inst.dst, out);
                        }
                    }
                }
                InstKind::IntBin { op, lhs, rhs } if int_ty => {
                    let (Some(l), Some(r)) = (leaf_param(*lhs, &regs).or_else(|| regs.get(lhs).cloned()),
                                              leaf_param(*rhs, &regs).or_else(|| regs.get(rhs).cloned())) else { continue };
                    let name = match op {
                        IntOp::Add => "add", IntOp::Sub => "sub", IntOp::Mul => "mul",
                        IntOp::And => "and", IntOp::Or => "or", IntOp::Xor => "xor",
                        _ => continue,
                    };
                    let node = match name {
                        "add" => EggNode::Add { kids: Rc::new((l.node.clone(), r.node.clone())) },
                        "sub" => EggNode::Sub { kids: Rc::new((l.node.clone(), r.node.clone())) },
                        "mul" => EggNode::Mul { kids: Rc::new((l.node.clone(), r.node.clone())) },
                        "and" => EggNode::And { kids: Rc::new((l.node.clone(), r.node.clone())) },
                        "or" => EggNode::Or { kids: Rc::new((l.node.clone(), r.node.clone())) },
                        _ => EggNode::Xor { kids: Rc::new((l.node.clone(), r.node.clone())) },
                    };
                    let natural = natural_ty_bits(ty).max(l.natural).max(r.natural);
                    let w = mk_bin(name, &l, &r, natural, node);
                    used.insert(*lhs);
                    used.insert(*rhs);
                    regs.insert(inst.dst, w);
                }
                InstKind::Cmp { op, lhs, rhs } if int_ty => {
                    let pred = match op { CmpOp::Eq => "eq", CmpOp::Ne => "ne", _ => continue };
                    let (Some(l), Some(r)) = (leaf_param(*lhs, &regs).or_else(|| regs.get(lhs).cloned()),
                                              leaf_param(*rhs, &regs).or_else(|| regs.get(rhs).cloned())) else { continue };
                    let node = EggNode::Icmp { pred: Rc::from(pred), kids: Rc::new((l.node.clone(), r.node.clone())) };
                    let natural = natural_ty_bits(ty).max(l.natural).max(r.natural);
                    let w = mk_cmp(&l, &r, natural, node);
                    used.insert(*lhs);
                    used.insert(*rhs);
                    regs.insert(inst.dst, w);
                }
                InstKind::BoolBin { op, lhs, rhs } if int_ty => {
                    let (Some(l), Some(r)) = (leaf_param(*lhs, &regs).or_else(|| regs.get(lhs).cloned()),
                                              leaf_param(*rhs, &regs).or_else(|| regs.get(rhs).cloned())) else { continue };
                    let (nm, node) = match op {
                        BoolOp::And => ("and", EggNode::And { kids: Rc::new((l.node.clone(), r.node.clone())) }),
                        BoolOp::Or => ("or", EggNode::Or { kids: Rc::new((l.node.clone(), r.node.clone())) }),
                        BoolOp::Xor => ("xor", EggNode::Xor { kids: Rc::new((l.node.clone(), r.node.clone())) }),
                    };
                    let natural = l.natural.max(r.natural).max(1);
                    let mut w = mk_bin(nm, &l, &r, natural, node);
                    if l.max_bits <= 1 && r.max_bits <= 1 { w.max_bits = 1; w.hi = 1; w.exact = l.exact && r.exact; }
                    used.insert(*lhs);
                    used.insert(*rhs);
                    regs.insert(inst.dst, w);
                }
                _ => {}
            }
        }
        for (dst, w) in &regs {
            all.insert((b.id, *dst), w.clone());
            if w.has_op && !used.contains(dst) {
                roots.push((b.id, *dst, w.clone()));
            }
        }
    }
    roots.sort_by_key(|(b, d, _)| (*b, *d));
    (all, roots)
}

/// Run the prover for a pair of WNodes under the E3 width policy.
pub fn judge_wnodes(orig: &WNode, opt: &WNode, wa: &WidthInfo) -> Verdict {
    let max_bits = orig.max_bits.max(opt.max_bits);
    let mut width = max_bits.max(1);
    if let Some(sw) = wa.synth_width {
        width = width.max(sw);
    }
    let natural = orig.natural.max(opt.natural);
    if width > 16 {
        return sabotage("inconclusive", Verdict::Inconclusive {
            reason: format!("integer chain width {} exceeds exhaustive prover limit 16 (no guessed width)", width),
        });
    }
    let mut g = Aegraph::new();
    let ra = match insert_egg(&mut g, &orig.node) {
        Some(id) => id,
        None => return sabotage("inconclusive", Verdict::Inconclusive { reason: "expression uses an op the integer prover does not model".into() }),
    };
    let rb = match insert_egg(&mut g, &opt.node) {
        Some(id) => id,
        None => return sabotage("inconclusive", Verdict::Inconclusive { reason: "expression uses an op the integer prover does not model".into() }),
    };
    let outcome = omniopt_vdp::prove_equiv(&mut g, ra, rb, width);
    let bound_limited = natural > width;
    let verdict = match outcome {
        ProofOutcome::Proved(cert) => match vdp_verify(&cert) {
            Err(e) => Verdict::Inconclusive { reason: format!("certificate failed re-verify: {e}") },
            Ok(()) => match cert.kind() {
                CertKind::Exhaustive if bound_limited => Verdict::BoundedEquivalent {
                    bound: format!("{}-bit width (declared/range bound; full {}-bit SSA domain not proved)", width, natural),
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
            let ea = eval_egg(&orig.node, &input, width);
            let eb = eval_egg(&opt.node, &input, width);
            match (ea, eb) {
                (Some(x), Some(y)) if x == a && y == b && x != y => Verdict::Refuted { input, a, b },
                (Some(x), Some(y)) if x != y => Verdict::Refuted { input, a: x, b: y },
                _ => Verdict::Inconclusive { reason: "prover witness failed independent replay".into() },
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

/// Convert a whole-function integer expression tree to a WNode with width
/// bounds from declared params / range-synthesized range.
pub fn wnode_from_egg(n: &EggNode, f: &Function, wa: &WidthInfo) -> WNode {
    let param_hint = wa.param_bits.get(&f.name);
    fn rec(n: &EggNode, f: &Function, param_hint: Option<&Vec<Option<u32>>>) -> WNode {
        match n {
            EggNode::Const { v } => {
                let val: i128 = v.parse::<i64>().map(|x| x as i128).unwrap_or(0);
                let w = if val >= 0 { bits_needed(val as u128) } else { 32 };
                WNode { node: n.clone(), max_bits: w, natural: 32, lo: if val >= 0 && w <= 16 { val } else { 0 },
                    hi: if val >= 0 && w <= 16 { val } else { 0 }, exact: val >= 0 && w <= 16, has_op: false }
            }
            EggNode::Arg { idx } => {
                let ty = f.params.get(*idx as usize).map(|p| p.ty).unwrap_or(SsaTy::I32);
                let hint = param_hint.and_then(|v| v.get(*idx as usize)).copied().flatten();
                leaf_wnode(n.clone(), natural_ty_bits(ty), hint, false)
            }
            EggNode::Add { kids } => {
                let l = rec(&kids.0, f, param_hint); let r = rec(&kids.1, f, param_hint);
                mk_bin("add", &l, &r, l.natural.max(r.natural), n.clone())
            }
            EggNode::Sub { kids } => {
                let l = rec(&kids.0, f, param_hint); let r = rec(&kids.1, f, param_hint);
                mk_bin("sub", &l, &r, l.natural.max(r.natural), n.clone())
            }
            EggNode::Mul { kids } => {
                let l = rec(&kids.0, f, param_hint); let r = rec(&kids.1, f, param_hint);
                mk_bin("mul", &l, &r, l.natural.max(r.natural), n.clone())
            }
            EggNode::And { kids } => {
                let l = rec(&kids.0, f, param_hint); let r = rec(&kids.1, f, param_hint);
                mk_bin("and", &l, &r, l.natural.max(r.natural).max(1), n.clone())
            }
            EggNode::Or { kids } => {
                let l = rec(&kids.0, f, param_hint); let r = rec(&kids.1, f, param_hint);
                mk_bin("or", &l, &r, l.natural.max(r.natural).max(1), n.clone())
            }
            EggNode::Xor { kids } => {
                let l = rec(&kids.0, f, param_hint); let r = rec(&kids.1, f, param_hint);
                mk_bin("xor", &l, &r, l.natural.max(r.natural).max(1), n.clone())
            }
            EggNode::Icmp { kids, .. } => {
                let l = rec(&kids.0, f, param_hint); let r = rec(&kids.1, f, param_hint);
                mk_cmp(&l, &r, l.natural.max(r.natural).max(1), n.clone())
            }
            _ => WNode { node: n.clone(), max_bits: 32, natural: 32, lo: 0, hi: 0, exact: false, has_op: true },
        }
    }
    let mut w = rec(n, f, param_hint);
    if let Some(sw) = wa.synth_width {
        if w.max_bits <= 16 { w.max_bits = w.max_bits.max(sw); }
    }
    w
}

/// Build a synthetic const WNode (for branch/phi post forms).
pub fn const_wnode(v: i128, natural: u32) -> WNode {
    let val = v.max(0) as u128;
    let w = bits_needed(val).max(1);
    let node = EggNode::Const { v: Rc::from(v.to_string()) };
    WNode { node, max_bits: w, natural, lo: v, hi: v, exact: w <= 16, has_op: false }
}

pub fn leaf_key_map(pre: &Function) -> HashMap<String, u32> {
    leaf_arg_map(pre)
}

/// Build a leaf node for an instruction that is not itself in `all` (e.g. a
/// phi incoming constant or a branch condition that is a bare param/load).
pub fn node_for_reg(
    f: &Function,
    wa: &WidthInfo,
    arg_map: &HashMap<String, u32>,
    block_id: u32,
    reg: Reg,
    all: &HashMap<(u32, Reg), WNode>,
) -> Option<WNode> {
    if let Some(w) = all.get(&(block_id, reg)) {
        return Some(w.clone());
    }
    if let Some((_, w)) = all.iter().find(|((_, r), _)| *r == reg) {
        return Some(w.clone());
    }
    if (reg as usize) < f.params.len() {
        let ty = f.params[reg as usize].ty;
        if matches!(ty, SsaTy::F32 | SsaTy::F64 | SsaTy::Void) { return None; }
        let hint = wa.param_bits.get(&f.name).and_then(|v| v.get(reg as usize)).copied().flatten();
        let node = EggNode::Arg { idx: arg_idx(arg_map, &format!("p{reg}")) };
        return Some(leaf_wnode(node, natural_ty_bits(ty), hint, false));
    }
    // look for a defining GlobalLoad/Native/Cast in the block
    let b = f.blocks.iter().find(|b| b.id == block_id)?;
    let inst = b.insts.iter().find(|i| i.dst == reg)?;
    match &inst.kind {
        InstKind::Const(ConstVal::Bool(v)) => Some(const_wnode(*v as i128, 1)),
        InstKind::Const(ConstVal::I32(v)) => Some(const_wnode(*v as i128, 32)),
        InstKind::Const(ConstVal::U32(v)) => Some(const_wnode(*v as i128, 32)),
        InstKind::Const(ConstVal::U64(v)) => Some(const_wnode(*v as i128, 64)),
        InstKind::GlobalLoad { tf } if !matches!(inst.ty, SsaTy::F32 | SsaTy::F64) => {
            let hint = wa.tf_bits.get(*tf as usize).copied().flatten();
            let node = EggNode::Arg { idx: arg_idx(arg_map, &format!("g{tf}")) };
            Some(leaf_wnode(node, natural_ty_bits(inst.ty), hint, false))
        }
        _ => None,
    }
}
