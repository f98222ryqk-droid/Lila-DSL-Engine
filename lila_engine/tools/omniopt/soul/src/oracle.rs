//! The oracle — a canonical algebra validator that runs in microseconds.
//!
//! Equivalence of two term trees over wrapping integer semantics is
//! checked by evaluating BOTH on a FIXED, deterministic tuple set (64
//! input tuples: corner values + splitmix64-generated patterns from a
//! fixed seed). Every leaf (Arg idx / Const) is bound per tuple; ops are
//! width-masked; shifts ≥ width are POISON (LLVM semantics) and reject
//! the candidate outright — the original tree comes from valid IR, so a
//! candidate that can poison where the original cannot is wrong.
//!
//! This is the STOKE insight implemented without an SMT solver: the
//! validator is so cheap that search can call it thousands of times per
//! block. It is NOT the final authority — every accepted rewrite also
//! carries its witness tuples to the TS prover (re-evaluated with BigInt
//! semantics) and the live differential gate owns the final byte-exact
//! call. Layered defense: engine oracle → TS re-validation → differential.

use crate::axioms::{const_u64, width_mask};
use crate::job::Node;

pub const TUPLE_COUNT: usize = 64;
pub const FAST_TUPLES: usize = 16; // pre-filter subset (prefix of the set)
/// v2.24 — the corner-signature stage: the first 8 tuples ARE the corner
/// inputs (0, 1, 2, 0x7F, all-ones, −1, sign-bit…). A candidate that
/// disagrees on any corner dies there — nanoseconds, no 16-tuple walk.
pub const PREFILTER_TUPLES: usize = 8;
pub const ARG_SLOTS: usize = 6; // bridge LEAF_CAP

/// splitmix64 — tiny, deterministic, no dependencies
pub struct SplitMix64(pub u64);
impl SplitMix64 {
    pub fn next(&mut self) -> u64 {
        self.0 = self.0.wrapping_add(0x9E3779B97F4A7C15);
        let mut z = self.0;
        z = (z ^ (z >> 30)).wrapping_mul(0xBF58476D1CE4E5B9);
        z = (z ^ (z >> 27)).wrapping_mul(0x94D049BB133111EB);
        z ^ (z >> 31)
    }
}

/// The FIXED tuple set — same for every run, every machine. Corner values
/// first (0, 1, all-ones, sign bit, min/max…), then deterministic stream
/// values. Tuple i slot j = mix(i, j). Cached (OnceLock) — generating it
/// per check was pure waste on the hot path.
pub fn tuple_set() -> &'static [[u64; ARG_SLOTS]; TUPLE_COUNT] {
    static SET: std::sync::OnceLock<[[u64; ARG_SLOTS]; TUPLE_COUNT]> = std::sync::OnceLock::new();
    SET.get_or_init(|| {
        let mut set = [[0u64; ARG_SLOTS]; TUPLE_COUNT];
        let corners: [u64; 8] = [
            0,
            1,
            2,
            0x7F,
            u64::MAX,
            u64::MAX - 1,
            1u64 << 63,
            (1u64 << 63) - 1,
        ];
        for (i, t) in set.iter_mut().enumerate() {
            for (j, slot) in t.iter_mut().enumerate() {
                if i < corners.len() {
                    *slot = corners[i].rotate_left((j as u32) * 7);
                } else {
                    let mut rng = SplitMix64(0x243F6A8885A308D3 ^ (i as u64 * 31 + 7) ^ (j as u64).wrapping_mul(0x9E3779B9));
                    *slot = rng.next();
                }
            }
        }
        set
    })
}

fn sign_extend(v: u64, w: u32) -> i64 {
    if w >= 64 {
        v as i64
    } else {
        let shift = 64 - w;
        ((v << shift) as i64) >> shift
    }
}

/// INT_MIN at width w — the sdiv/srem overflow bound. Computed without
/// the negation overflow `-(1 << 63)` would have at w=64.
fn int_min(w: u32) -> i64 {
    if w >= 64 {
        i64::MIN
    } else {
        -(1i64 << (w - 1))
    }
}

/* ------------------------------------------------------------------ */
/* v2.21 — the flat program: compile ONCE, evaluate many              */
/*                                                                    */
/* The tree walk (`eval` below) re-did three kinds of work on every    */
/* tuple of every candidate: it re-CHased Box<(Node,Node)> kids, it    */
/* re-PARSED every Const leaf (i64::from_str on a String), and it     */
/* re-MATCHED every Icmp pred against ten &str literals. With the     */
/* engine oracle-dominated (the honest ledger of v2.19/v2.20: parity   */
/* wall time because the oracle owns the milliseconds), the flat       */
/* program is where those milliseconds go to die: a candidate is       */
/* compiled to a postfix stack program ONCE (consts pre-masked to     */
/* u64 immediates, preds resolved to a 1-byte opcode, kids contiguous */
/* in one Box<[Instr]>), then every tuple evaluation is a linear scan  */
/* with a small stack — no pointers to chase, no strings, no Option    */
/* wrapping per node. Instruction order is the tree's own post-order,  */
/* so every value is computed by the same arithmetic in the same      */
/* order as the walk: Verdicts are bit-identical by construction.     */
/* ------------------------------------------------------------------ */

/// one instruction: opcode + immediate. 16 bytes, no padding.
#[derive(Clone, Copy, Debug)]
pub struct Instr {
    pub op: Op,
    pub imm: u64,
}

/// the closed opcode set — the 17-op term language, flattened. Icmp
/// predicates become their OWN opcodes (the ten-way string match
/// happens once, at compile time). Unparseable consts and unknown
/// predicates compile to `Poison` — the whole subtree evaluates None,
/// exactly as the walk's `?`/`_ => return None` did.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Op {
    Const, // imm = pre-masked value
    Arg,   // imm = slot index (bounds-checked at eval: idx >= 6 poisons)
    Poison,
    Add,
    Sub,
    Mul,
    Shl,
    LShr,
    AShr,
    And,
    Or,
    Xor,
    IcmpEq,
    IcmpNe,
    IcmpUlt,
    IcmpUle,
    IcmpUgt,
    IcmpUge,
    IcmpSlt,
    IcmpSle,
    IcmpSgt,
    IcmpSge,
    Sel,
    UDiv,
    SDiv,
    URem,
    SRem,
    // v2.27 — the alien intrinsics' opcodes (semantics pinned by
    // `intrin_eval` below; the tree walk and the flat program share it)
    Cttz,
    Ctlz,
    Ctpop,
    ClMul,
    Ovf,
}

fn pred_op(pred: &str) -> Op {
    match pred {
        "eq" => Op::IcmpEq,
        "ne" => Op::IcmpNe,
        "ult" => Op::IcmpUlt,
        "ule" => Op::IcmpUle,
        "ugt" => Op::IcmpUgt,
        "uge" => Op::IcmpUge,
        "slt" => Op::IcmpSlt,
        "sle" => Op::IcmpSle,
        "sgt" => Op::IcmpSgt,
        "sge" => Op::IcmpSge,
        _ => Op::Poison,
    }
}

/// a compiled tree: contiguous postfix instructions + the compile-time
/// facts (width, its mask, INT_MIN at that width) + the exact stack
/// depth the program needs.
pub struct Prog {
    code: Box<[Instr]>,
    max_stack: u32,
    w: u32,
    m: u64,
    imin: i64,
}

fn emit(n: &Node, w: u32, code: &mut Vec<Instr>, depth: u32, max: &mut u32) {
    let new_depth = depth + 1;
    if new_depth > *max {
        *max = new_depth;
    }
    match n {
        Node::Arg { idx } => code.push(Instr { op: Op::Arg, imm: *idx as u64 }),
        Node::Const { v } => {
            // const_u64's exact semantics: i64 parse, else u64 parse, else
            // poison — masked at width. Resolved ONCE, here.
            let m = width_mask(w);
            let val = v
                .parse::<i64>()
                .ok()
                .map(|i| (i as u64) & m)
                .or_else(|| v.parse::<u64>().ok().map(|x| x & m));
            match val {
                Some(x) => code.push(Instr { op: Op::Const, imm: x }),
                None => code.push(Instr { op: Op::Poison, imm: 0 }),
            }
        }
        Node::Icmp { pred, kids } => {
            let op = pred_op(pred);
            emit(&kids.0, w, code, new_depth, max);
            emit(&kids.1, w, code, new_depth, max);
            code.push(Instr { op, imm: 0 });
        }
        Node::Sel { kids } => {
            emit(&kids.0, w, code, new_depth, max);
            emit(&kids.1, w, code, new_depth, max);
            emit(&kids.2, w, code, new_depth, max);
            code.push(Instr { op: Op::Sel, imm: 0 });
        }
        Node::Cttz { kids } => {
            emit(kids, w, code, new_depth, max);
            code.push(Instr { op: Op::Cttz, imm: w as u64 });
        }
        Node::Ctlz { kids } => {
            emit(kids, w, code, new_depth, max);
            code.push(Instr { op: Op::Ctlz, imm: w as u64 });
        }
        Node::Ctpop { kids } => {
            emit(kids, w, code, new_depth, max);
            code.push(Instr { op: Op::Ctpop, imm: 0 });
        }
        other => {
            let (op, k0, k1) = match other {
                Node::Add { kids } => (Op::Add, &kids.0, &kids.1),
                Node::Sub { kids } => (Op::Sub, &kids.0, &kids.1),
                Node::Mul { kids } => (Op::Mul, &kids.0, &kids.1),
                Node::Shl { kids } => (Op::Shl, &kids.0, &kids.1),
                Node::LShr { kids } => (Op::LShr, &kids.0, &kids.1),
                Node::AShr { kids } => (Op::AShr, &kids.0, &kids.1),
                Node::And { kids } => (Op::And, &kids.0, &kids.1),
                Node::Or { kids } => (Op::Or, &kids.0, &kids.1),
                Node::Xor { kids } => (Op::Xor, &kids.0, &kids.1),
                Node::UDiv { kids } => (Op::UDiv, &kids.0, &kids.1),
                Node::SDiv { kids } => (Op::SDiv, &kids.0, &kids.1),
                Node::URem { kids } => (Op::URem, &kids.0, &kids.1),
                Node::SRem { kids } => (Op::SRem, &kids.0, &kids.1),
                Node::ClMul { kids } => (Op::ClMul, &kids.0, &kids.1),
                Node::Ovf { kids } => (Op::Ovf, &kids.0, &kids.1),
                _ => unreachable!("leaf handled above"),
            };
            emit(k0, w, code, new_depth, max);
            emit(k1, w, code, new_depth, max);
            code.push(Instr { op, imm: 0 });
        }
    }
}

/// v2.35 — the GPU plane's read access to the compiled program (the
/// WGSL packer mirrors these instructions verbatim; the field privacy
/// previously stopped the packer from reusing the flat form). Read-only
/// by contract: nothing outside the oracle ever mutates a Prog.
impl Prog {
    pub fn instrs(&self) -> &[Instr] {
        &self.code
    }
    pub fn max_stack(&self) -> u32 {
        self.max_stack
    }
    pub fn width(&self) -> u32 {
        self.w
    }
}

/// compile a tree at width w into a flat program
pub fn compile(n: &Node, w: u32) -> Prog {
    let mut code = Vec::new();
    let mut max = 0u32;
    emit(n, w, &mut code, 0, &mut max);
    Prog {
        code: code.into_boxed_slice(),
        max_stack: max.max(1),
        w,
        m: width_mask(w),
        imin: int_min(w),
    }
}

/// Evaluate a compiled program under one tuple. `stk` is CALLER-OWNED and
/// reused across calls (the whole point: zero allocation per evaluation).
/// None = poison — same cases as the tree walk.
pub fn eval_prog(p: &Prog, env: &[u64; ARG_SLOTS], stk: &mut Vec<u64>) -> Option<u64> {
    // v2.29 — THE SP-INDEXED STACK: the old body popped/pushed a Vec per
    // ALU op (an Option::unwrap + len/cap write per operand — ×5.5M
    // checks × ~20 instrs on the alien bench). The stack pointer walks a
    // flat index over the SAME Vec (grown once at max_stack), pops are
    // two reads + sp -= 2, pushes one write. Same postfix order, same
    // arithmetic, same poison cases — Verdicts bit-identical by
    // construction (the selftest's flat ≡ tree-walk pin re-proves it).
    let (w, m, imin) = (p.w as u64, p.m, p.imin);
    // sign-extend precomputed: sx(v) = ((v << s) as i64) >> s covers w=64
    // too (s=0 is the identity) — one shift pair replaces the branchy
    // per-op sign_extend calls
    let sxs: u32 = if w >= 64 { 0 } else { (64 - w) as u32 };
    let mut sp: usize = 0;
    macro_rules! push {
        ($v:expr) => {{
            if sp == stk.len() {
                stk.push($v);
            } else {
                stk[sp] = $v;
            }
            sp += 1;
        }};
    }
    macro_rules! pop2 {
        () => {{
            if sp < 2 {
                return None;
            }
            sp -= 2;
            (stk[sp], stk[sp + 1])
        }};
    }
    for ins in p.code.iter() {
        match ins.op {
            Op::Const => push!(ins.imm),
            Op::Arg => {
                let i = ins.imm as usize;
                if i >= ARG_SLOTS {
                    return None; // outside the bridge LEAF_CAP plane
                }
                push!(env[i]);
            }
            Op::Poison => return None,
            Op::Add => {
                let (a, b) = pop2!();
                push!(a.wrapping_add(b) & m);
            }
            Op::Sub => {
                let (a, b) = pop2!();
                push!(a.wrapping_sub(b) & m);
            }
            Op::Mul => {
                let (a, b) = pop2!();
                push!(a.wrapping_mul(b) & m);
            }
            Op::Shl => {
                let (a, b) = pop2!();
                if b >= w {
                    return None;
                }
                push!(a.wrapping_shl(b as u32) & m);
            }
            Op::LShr => {
                let (a, b) = pop2!();
                if b >= w {
                    return None;
                }
                push!((a >> b) & m);
            }
            Op::AShr => {
                let (a, b) = pop2!();
                if b >= w {
                    return None;
                }
                let sa = ((a << sxs) as i64) >> sxs;
                push!(((sa >> b) as u64) & m);
            }
            Op::And => {
                let (a, b) = pop2!();
                push!(a & b);
            }
            Op::Or => {
                let (a, b) = pop2!();
                push!(a | b);
            }
            Op::Xor => {
                let (a, b) = pop2!();
                push!(a ^ b);
            }
            Op::IcmpEq => {
                let (a, b) = pop2!();
                push!((a == b) as u64);
            }
            Op::IcmpNe => {
                let (a, b) = pop2!();
                push!((a != b) as u64);
            }
            Op::IcmpUlt => {
                let (a, b) = pop2!();
                push!((a < b) as u64);
            }
            Op::IcmpUle => {
                let (a, b) = pop2!();
                push!((a <= b) as u64);
            }
            Op::IcmpUgt => {
                let (a, b) = pop2!();
                push!((a > b) as u64);
            }
            Op::IcmpUge => {
                let (a, b) = pop2!();
                push!((a >= b) as u64);
            }
            Op::IcmpSlt => {
                let (a, b) = pop2!();
                let (sa, sb) = (((a << sxs) as i64) >> sxs, ((b << sxs) as i64) >> sxs);
                push!((sa < sb) as u64);
            }
            Op::IcmpSle => {
                let (a, b) = pop2!();
                let (sa, sb) = (((a << sxs) as i64) >> sxs, ((b << sxs) as i64) >> sxs);
                push!((sa <= sb) as u64);
            }
            Op::IcmpSgt => {
                let (a, b) = pop2!();
                let (sa, sb) = (((a << sxs) as i64) >> sxs, ((b << sxs) as i64) >> sxs);
                push!((sa > sb) as u64);
            }
            Op::IcmpSge => {
                let (a, b) = pop2!();
                let (sa, sb) = (((a << sxs) as i64) >> sxs, ((b << sxs) as i64) >> sxs);
                push!((sa >= sb) as u64);
            }
            Op::Sel => {
                if sp < 3 {
                    return None;
                }
                sp -= 3;
                let (c, t, f) = (stk[sp], stk[sp + 1], stk[sp + 2]);
                if c == 1 {
                    push!(t);
                } else if c == 0 {
                    push!(f);
                } else {
                    return None; // cond not boolean — outside the modeled plane
                }
            }
            Op::UDiv => {
                let (a, b) = pop2!();
                if b == 0 {
                    return None;
                }
                // v2.38 bugfix: mask to the block width (the old
                // unmasked push leaked 64-bit quotients into w32
                // trees — udiv(x,32) at w32 disagreed with lshr(x,5)
                // and the divrem tier honestly refused the swap)
                push!((a / b) & m);
            }
            Op::SDiv => {
                let (a, b) = pop2!();
                let (sa, sb) = (((a << sxs) as i64) >> sxs, ((b << sxs) as i64) >> sxs);
                if sb == 0 || (sa == imin && sb == -1) {
                    return None;
                }
                push!(((sa / sb) as u64) & m);
            }
            Op::URem => {
                let (a, b) = pop2!();
                if b == 0 {
                    return None;
                }
                // v2.38 bugfix: same width-mask discipline as UDiv
                push!((a % b) & m);
            }
            Op::SRem => {
                let (a, b) = pop2!();
                let (sa, sb) = (((a << sxs) as i64) >> sxs, ((b << sxs) as i64) >> sxs);
                if sb == 0 || (sa == imin && sb == -1) {
                    return None;
                }
                push!(((sa % sb) as u64) & m);
            }
            // v2.27 — the alien intrinsics. imm carries the width for the
            // zero-convention count ops (cttz(0)/ctlz(0) = width — the
            // llvm.cttz(x, false) / llvm.ctlz(x, false) semantics).
            Op::Cttz => {
                if sp < 1 {
                    return None;
                }
                sp -= 1;
                let a = stk[sp];
                push!(if a == 0 { w } else { a.trailing_zeros() as u64 } & m);
            }
            Op::Ctlz => {
                if sp < 1 {
                    return None;
                }
                sp -= 1;
                let a = stk[sp];
                let lead = if w < 64 { 64 - w } else { 0 };
                let lead = if a == 0 {
                    w
                } else {
                    a.leading_zeros() as u64 - lead
                };
                push!(lead & m);
            }
            Op::Ctpop => {
                if sp < 1 {
                    return None;
                }
                sp -= 1;
                let a = stk[sp];
                push!(a.count_ones() as u64 & m);
            }
            Op::ClMul => {
                let (a, b) = pop2!();
                let mut acc = 0u64;
                let (mut xx, mut yy) = (a, b);
                for _ in 0..64 {
                    if yy & 1 == 1 {
                        acc ^= xx;
                    }
                    yy >>= 1;
                    if yy == 0 {
                        break;
                    }
                    xx = xx.wrapping_shl(1);
                }
                push!(acc & m);
            }
            Op::Ovf => {
                let (a, b) = pop2!();
                // the carry OUT of the width-w add (a and b are already
                // masked by every producer on this stack)
                push!((a.wrapping_add(b) < a) as u64 & m);
            }
        }
    }
    if sp == 0 {
        None
    } else {
        Some(stk[sp - 1])
    }
}

/// A compiled candidate plus its reused evaluation stack — the oracle's
/// hot-path handle. Build ONCE per candidate, then check it against any
/// number of output vectors / tuples without touching the tree again.
pub struct Checker {
    prog: Prog,
    stk: Vec<u64>,
}

impl Checker {
    pub fn new(cand: &Node, w: u32) -> Checker {
        let prog = compile(cand, w);
        let mut stk = Vec::with_capacity(prog.max_stack as usize);
        stk.resize(prog.max_stack as usize, 0);
        Checker { prog, stk }
    }

    /// evaluate on tuple i of the fixed set
    pub fn eval_i(&mut self, i: usize) -> Option<u64> {
        let set = tuple_set();
        eval_prog(&self.prog, &set[i], &mut self.stk)
    }

    /// evaluate on an explicit environment (permutations, custom probes)
    pub fn eval_env(&mut self, env: &[u64; ARG_SLOTS]) -> Option<u64> {
        eval_prog(&self.prog, env, &mut self.stk)
    }

    /// first n tuples' outputs (None if any poisons — the `outputs`
    /// contract). Allocation-free variant fills a caller-owned buffer.
    pub fn outs_into(&mut self, n: usize, out: &mut Vec<u64>) -> bool {
        out.clear();
        out.reserve(n);
        let count = n.min(TUPLE_COUNT);
        for i in 0..count {
            match self.eval_i(i) {
                Some(v) => out.push(v),
                None => return false,
            }
        }
        true
    }

    pub fn outs(&mut self, n: usize) -> Option<Vec<u64>> {
        let mut v = Vec::new();
        if self.outs_into(n.min(TUPLE_COUNT), &mut v) {
            Some(v)
        } else {
            None
        }
    }

    /// v2.24 — CORNER-SIGNATURE PRE-FILTER: die on the FIRST mismatch among
    /// the first PREFILTER_TUPLES corner tuples (0, 1, 2, 0x7F, all-ones,
    /// −1, sign-bit…), before the 16-tuple walk ever runs. Runs on the SAME
    /// flat program as the later stages — one compile per candidate still.
    /// Returns the kill count basis: Proved(PREFILTER) = all corners agree.
    pub fn prefilter(&mut self, orig_outs: &[u64]) -> Verdict {
        let n = PREFILTER_TUPLES.min(orig_outs.len());
        for i in 0..n {
            match self.eval_i(i) {
                Some(v) => {
                    if v != orig_outs[i] {
                        return Verdict::Disproved(i, orig_outs[i], v);
                    }
                }
                None => return Verdict::Poison,
            }
        }
        Verdict::Proved(n)
    }

    /// check against cached original outputs over `outs.len()` tuples
    pub fn equiv_outs(&mut self, orig_outs: &[u64]) -> Verdict {
        self.equiv_outs_from(orig_outs, 0)
    }

    /// check tuples `from..outs.len()` — the prefix is the caller's
    /// (already proven by a fast-filter pass). `Verdict::Proved` still
    /// carries outs.len(): "agrees on the whole set".
    pub fn equiv_outs_from(&mut self, orig_outs: &[u64], from: usize) -> Verdict {
        for i in from..orig_outs.len() {
            match self.eval_i(i) {
                Some(v) => {
                    if v != orig_outs[i] {
                        return Verdict::Disproved(i, orig_outs[i], v);
                    }
                }
                None => return Verdict::Poison,
            }
        }
        Verdict::Proved(orig_outs.len())
    }

    /// differential against ANOTHER compiled tree over n tuples —
    /// the `equiv` contract, shared stack discipline
    pub fn equiv_with(&mut self, other: &mut Checker, n: usize) -> Verdict {
        let count = n.min(TUPLE_COUNT);
        for i in 0..count {
            let (va, vb) = (self.eval_i(i), other.eval_i(i));
            match (va, vb) {
                (Some(x), Some(y)) => {
                    if x != y {
                        return Verdict::Disproved(i, x, y);
                    }
                }
                _ => return Verdict::Poison,
            }
        }
        Verdict::Proved(count)
    }
}

/// Evaluate a tree under one tuple. None = poison (shift ≥ width).
pub fn eval(n: &Node, env: &[u64; ARG_SLOTS], w: u32) -> Option<u64> {
    let m = width_mask(w);
    let v = match n {
        Node::Arg { idx } => *env.get(*idx as usize)?,
        Node::Const { .. } => const_u64(n, w)?,
        Node::Add { kids } => eval(&kids.0, env, w)?.wrapping_add(eval(&kids.1, env, w)?) & m,
        Node::Sub { kids } => eval(&kids.0, env, w)?.wrapping_sub(eval(&kids.1, env, w)?) & m,
        Node::Mul { kids } => eval(&kids.0, env, w)?.wrapping_mul(eval(&kids.1, env, w)?) & m,
        Node::Shl { kids } => {
            let (a, b) = (eval(&kids.0, env, w)?, eval(&kids.1, env, w)?);
            if b >= w as u64 {
                return None;
            }
            a.wrapping_shl(b as u32) & m
        }
        Node::LShr { kids } => {
            let (a, b) = (eval(&kids.0, env, w)?, eval(&kids.1, env, w)?);
            if b >= w as u64 {
                return None;
            }
            (a >> b) & m
        }
        Node::AShr { kids } => {
            let (a, b) = (eval(&kids.0, env, w)?, eval(&kids.1, env, w)?);
            if b >= w as u64 {
                return None;
            }
            ((sign_extend(a, w) >> b) as u64) & m
        }
        Node::And { kids } => eval(&kids.0, env, w)? & eval(&kids.1, env, w)?,
        Node::Or { kids } => eval(&kids.0, env, w)? | eval(&kids.1, env, w)?,
        Node::Xor { kids } => eval(&kids.0, env, w)? ^ eval(&kids.1, env, w)?,
        Node::Icmp { pred, kids } => {
            let (a, b) = (eval(&kids.0, env, w)?, eval(&kids.1, env, w)?);
            let r = match &**pred {
                "eq" => a == b,
                "ne" => a != b,
                "ult" => a < b,
                "ule" => a <= b,
                "ugt" => a > b,
                "uge" => a >= b,
                "slt" => sign_extend(a, w) < sign_extend(b, w),
                "sle" => sign_extend(a, w) <= sign_extend(b, w),
                "sgt" => sign_extend(a, w) > sign_extend(b, w),
                "sge" => sign_extend(a, w) >= sign_extend(b, w),
                _ => return None,
            };
            if r {
                1
            } else {
                0
            }
        }
        Node::Sel { kids } => {
            let c = eval(&kids.0, env, w)?;
            let t = eval(&kids.1, env, w)?;
            let f = eval(&kids.2, env, w)?;
            if c == 1 {
                t
            } else if c == 0 {
                f
            } else {
                return None; // cond not boolean — outside the modeled plane
            }
        }
        // v2.11 — the last unmodeled ALU class. POISON follows LLVM
        // LangRef exactly: division by zero is UB; sdiv/srem of INT_MIN
        // by −1 is UB (overflow). Unsigned ops have no overflow case.
        // The semantics mirror vdp.ts foldInt (the TS prover's table).
        Node::UDiv { kids } => {
            let (a, b) = (eval(&kids.0, env, w)?, eval(&kids.1, env, w)?);
            if b == 0 {
                return None;
            }
            // v2.38 bugfix: width-masked like every other op
            (a / b) & m
        }
        Node::SDiv { kids } => {
            let (a, b) = (eval(&kids.0, env, w)?, eval(&kids.1, env, w)?);
            let (sa, sb) = (sign_extend(a, w), sign_extend(b, w));
            if sb == 0 || (sa == int_min(w) && sb == -1) {
                return None;
            }
            ((sa / sb) as u64) & m
        }
        Node::URem { kids } => {
            let (a, b) = (eval(&kids.0, env, w)?, eval(&kids.1, env, w)?);
            if b == 0 {
                return None;
            }
            // v2.38 bugfix: width-masked like every other op
            (a % b) & m
        }
        Node::SRem { kids } => {
            let (a, b) = (eval(&kids.0, env, w)?, eval(&kids.1, env, w)?);
            let (sa, sb) = (sign_extend(a, w), sign_extend(b, w));
            if sb == 0 || (sa == int_min(w) && sb == -1) {
                return None;
            }
            ((sa % sb) as u64) & m
        }
        // v2.27 — the alien intrinsics (the flat program is the reference
        // twin of these arms; the selftest pins both planes bit-identical)
        Node::Cttz { kids } => {
            let a = eval(&kids, env, w)?;
            let r = if a == 0 {
                w as u64
            } else {
                a.trailing_zeros() as u64
            };
            r & m
        }
        Node::Ctlz { kids } => {
            let a = eval(&kids, env, w)?;
            let lead_bias = if w < 64 { 64 - w } else { 0 };
            let lead = if a == 0 {
                w as u32
            } else {
                a.leading_zeros() - lead_bias
            };
            (lead as u64) & m
        }
        Node::Ctpop { kids } => (eval(&kids, env, w)?.count_ones() as u64) & m,
        Node::ClMul { kids } => {
            let (a, b) = (eval(&kids.0, env, w)?, eval(&kids.1, env, w)?);
            let mut acc = 0u64;
            let (mut xx, mut yy) = (a, b);
            for _ in 0..64 {
                if yy & 1 == 1 {
                    acc ^= xx;
                }
                yy >>= 1;
                if yy == 0 {
                    break;
                }
                xx = xx.wrapping_shl(1);
            }
            acc & m
        }
        Node::Ovf { kids } => {
            let (a, b) = (eval(&kids.0, env, w)?, eval(&kids.1, env, w)?);
            (a.wrapping_add(b) < a) as u64 & m
        }
    };
    Some(v)
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum Verdict {
    /// agreed on all tuples (carries the tuple count checked)
    Proved(usize),
    /// tuple i disagrees — carries (index, a_val, b_val)
    Disproved(usize, u64, u64),
    /// the candidate hits poison where the original does not
    Poison,
}

/// the original's outputs on the first `n_tuples` tuples — computed ONCE
/// per root, then every candidate is checked against the cache (the
/// original's evaluation is pure waste on the hot path). v2.21: the tree
/// is compiled to a flat program first — one walk, then flat evals.
pub fn outputs(n: &Node, w: u32, n_tuples: usize) -> Option<Vec<u64>> {
    Checker::new(n, w).outs(n_tuples)
}

/// check a candidate against CACHED original outputs (fast path of equiv)
pub fn equiv_outs(orig_outs: &[u64], cand: &Node, w: u32) -> Verdict {
    Checker::new(cand, w).equiv_outs(orig_outs)
}

/// Check a ≡ b on the first `n_tuples` tuples. The original (`a`) coming
/// from valid IR is allowed to be poison-free by construction; ANY poison
/// in either tree on any tuple rejects (candidate poison = wrong).
pub fn equiv(a: &Node, b: &Node, w: u32, n_tuples: usize) -> Verdict {
    let mut ca = Checker::new(a, w);
    let mut cb = Checker::new(b, w);
    ca.equiv_with(&mut cb, n_tuples)
}

/// witness certificate of `after` vs `before` over the FULL tuple set
pub fn witness(before: &Node, after: &Node, w: u32, argc: u32) -> Option<crate::job::Witness> {
    let mut cb = Checker::new(before, w);
    let mut ca = Checker::new(after, w);
    let set = tuple_set();
    let mut tuples = Vec::with_capacity(TUPLE_COUNT);
    let mut outs = Vec::with_capacity(TUPLE_COUNT);
    for env in set.iter() {
        let (va, vb) = (ca.eval_env(env), cb.eval_env(env));
        match (va, vb) {
            (Some(x), Some(y)) if x == y => {
                let n = (argc as usize).min(ARG_SLOTS);
                tuples.push(env[..n].iter().map(|v| v.to_string()).collect());
                outs.push(x.to_string());
            }
            _ => return None,
        }
    }
    Some(crate::job::Witness { argc, tuples, outs })
}

/* ------------------------------------------------------------------ */
/* v2.21 — the streaming VDP hash                                     */
/*                                                                    */
/* `hash_tree` used to BUILD the full VDP text (a recursive format!    */
/* tree — dozens of intermediate Strings per call) and then FNV the    */
/* bytes. The stochastic walk hashes every candidate once or twice     */
/* per iteration; the text build was the tier's second-biggest cost    */
/* after the oracle itself. The streaming version feeds the SAME       */
/* bytes into the SAME FNV state in the SAME order — the u64 is       */
/* bit-identical (the selftest proves it against the reference below   */
/* on a full op-corpus), so every PRNG seed and seen-set entry is      */
/* unchanged.                                                         */
/* ------------------------------------------------------------------ */

fn fnv_byte(h: &mut u64, b: u8) {
    *h ^= b as u64;
    *h = h.wrapping_mul(0x100000001b3);
}

fn fnv_str(h: &mut u64, s: &str) {
    for b in s.bytes() {
        fnv_byte(h, b);
    }
}

/// FNV over the decimal digits of v (no allocation, no itoa dep)
fn fnv_u64(h: &mut u64, v: u64) {
    let mut buf = [0u8; 20];
    let mut n = 0usize;
    let mut x = v;
    loop {
        buf[n] = b'0' + (x % 10) as u8;
        n += 1;
        x /= 10;
        if x == 0 {
            break;
        }
    }
    for i in (0..n).rev() {
        fnv_byte(h, buf[i]);
    }
}

/// stream a tree's VDP text bytes into the FNV state — byte-identical
/// to `to_vdp(n, w)` (see vdpterm.rs), without building the String
fn hash_vdp_into(h: &mut u64, n: &Node, w: u32) {
    match n {
        Node::Arg { idx } => {
            fnv_byte(h, b'(');
            fnv_byte(h, b'a');
            fnv_u64(h, *idx as u64);
            fnv_byte(h, b'/');
            fnv_byte(h, b'w');
            fnv_u64(h, w as u64);
            fnv_byte(h, b')');
        }
        Node::Const { v } => {
            // to_vdp's exact const semantics: i64 parse → masked, else
            // u64 parse → masked, else 0 — then printed as UNSIGNED
            // decimal at the width's mask
            let m: u64 = if w >= 64 { u64::MAX } else { (1u64 << w) - 1 };
            let val = match v.parse::<i64>() {
                Ok(x) => (x as u64) & m,
                Err(_) => v.parse::<u64>().unwrap_or(0) & m,
            };
            fnv_byte(h, b'(');
            fnv_byte(h, b'c');
            fnv_u64(h, w as u64);
            fnv_byte(h, b':');
            fnv_u64(h, val);
            fnv_byte(h, b')');
        }
        Node::Icmp { pred, kids } => {
            fnv_byte(h, b'(');
            fnv_str(h, "icmp");
            fnv_u64(h, w as u64);
            fnv_byte(h, b':');
            fnv_str(h, pred);
            fnv_byte(h, b' ');
            hash_vdp_into(h, &kids.0, w);
            fnv_byte(h, b' ');
            hash_vdp_into(h, &kids.1, w);
            fnv_byte(h, b')');
        }
        Node::Sel { kids } => {
            fnv_byte(h, b'(');
            fnv_str(h, "sel");
            fnv_u64(h, w as u64);
            fnv_byte(h, b' ');
            hash_vdp_into(h, &kids.0, w);
            fnv_byte(h, b' ');
            hash_vdp_into(h, &kids.1, w);
            fnv_byte(h, b' ');
            hash_vdp_into(h, &kids.2, w);
            fnv_byte(h, b')');
        }
        Node::Cttz { kids } => {
            fnv_byte(h, b'(');
            fnv_str(h, "cttz");
            fnv_u64(h, w as u64);
            fnv_byte(h, b' ');
            hash_vdp_into(h, kids, w);
            fnv_byte(h, b')');
        }
        Node::Ctlz { kids } => {
            fnv_byte(h, b'(');
            fnv_str(h, "ctlz");
            fnv_u64(h, w as u64);
            fnv_byte(h, b' ');
            hash_vdp_into(h, kids, w);
            fnv_byte(h, b')');
        }
        Node::Ctpop { kids } => {
            fnv_byte(h, b'(');
            fnv_str(h, "ctpop");
            fnv_u64(h, w as u64);
            fnv_byte(h, b' ');
            hash_vdp_into(h, kids, w);
            fnv_byte(h, b')');
        }
        other => {
            let (op, k0, k1) = match other {
                Node::Add { kids } => ("add", &kids.0, &kids.1),
                Node::Sub { kids } => ("sub", &kids.0, &kids.1),
                Node::Mul { kids } => ("mul", &kids.0, &kids.1),
                Node::Shl { kids } => ("shl", &kids.0, &kids.1),
                Node::LShr { kids } => ("lshr", &kids.0, &kids.1),
                Node::AShr { kids } => ("ashr", &kids.0, &kids.1),
                Node::And { kids } => ("and", &kids.0, &kids.1),
                Node::Or { kids } => ("or", &kids.0, &kids.1),
                Node::Xor { kids } => ("xor", &kids.0, &kids.1),
                Node::UDiv { kids } => ("udiv", &kids.0, &kids.1),
                Node::SDiv { kids } => ("sdiv", &kids.0, &kids.1),
                Node::URem { kids } => ("urem", &kids.0, &kids.1),
                Node::SRem { kids } => ("srem", &kids.0, &kids.1),
                Node::ClMul { kids } => ("clmul", &kids.0, &kids.1),
                Node::Ovf { kids } => ("ovf", &kids.0, &kids.1),
                _ => unreachable!("leaves handled above"),
            };
            fnv_byte(h, b'(');
            fnv_str(h, op);
            fnv_u64(h, w as u64);
            fnv_byte(h, b' ');
            hash_vdp_into(h, k0, w);
            fnv_byte(h, b' ');
            hash_vdp_into(h, k1, w);
            fnv_byte(h, b')');
        }
    }
}

/// FNV-1a hash of a tree's VDP text — the deterministic PRNG seed source.
/// v2.21: streamed, no text built.
pub fn hash_tree(n: &Node, w: u32) -> u64 {
    let mut h: u64 = 0xcbf29ce484222325;
    hash_vdp_into(&mut h, n, w);
    h
}

/// the reference (text-building) hash — kept ONLY as the selftest's
/// differential oracle for the streaming version. Not on any hot path.
pub fn hash_tree_reference(n: &Node, w: u32) -> u64 {
    let text = crate::vdpterm::to_vdp(n, w);
    let mut h: u64 = 0xcbf29ce484222325;
    for b in text.bytes() {
        h ^= b as u64;
        h = h.wrapping_mul(0x100000001b3);
    }
    h
}

/// combine the tree hash and the rule-set hash into one PRNG seed
/// (fixed salt — the determinism anchor)
pub fn splitmix_seed(tree_hash: u64, rules_hash: u64) -> u64 {
    tree_hash ^ rules_hash.rotate_left(23) ^ 0xAD_A5_5E_ED_00_01_11
}
