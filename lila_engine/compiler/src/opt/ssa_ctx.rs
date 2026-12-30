//! ============================================================================
//! opt::ssa_ctx — whole-program LILA-AST + ctx optimization over LILA-SSA
//! ============================================================================
//!
//! Slice 3 unites the whole-program optimizer with the canonical LILA-SSA IR.
//! Every build that lowers to SSA (all general TS/JS carts and every `.lila`
//! cart whose syntax the SSA lowerer already covers) runs the SAME mechanical
//! passes over a *verified* `lila_ssa::Module` before any codegen:
//!
//!   1. **Dead function + unused shim-method elimination (DFE)** — build the
//!      call graph from the static root set (init/start/update/draw overloads,
//!      scenes, tables, signals, math fns), keep only reachable functions and
//!      remap every `Call.fn_idx`.  Native `dom_*` shim selectors are not
//!      emitted from a separate library: they live only in the callers, so a
//!      dead shim thunk removes its native opcode from the module (0 bytes in
//!      `.libyte`, 0 runtime instructions).  The reachable index set is then
//!      applied to the AST before the checker so the legacy codegen path gets
//!      the same pruning (identical wire bytes, no duplicate function table).
//!
//!   2. **Cross-block constant folding + FMA contraction** — SSA values flow
//!      across basic-block boundaries by definition (a Const defined in a
//!      dominator block is visible in successors; a Phi whose incoming values
//!      are all the same constant folds too).  Pure ops whose operands are all
//!      compile-time constants are evaluated with the VM's exact semantics and
//!      replaced by `Const` (never folding NaN payloads or `-0.0`, which are
//!      deliberately left to the canonical runtime path).  A `mul` followed by
//!      an `add` contracts to `F32Fma` only when strict IEEE-754 binary32
//!      semantics prove the bits equal:
//!        * all three operands constant: evaluate `fl(fl(a*b)+c)` and
//!          `fl(a*b+c)` (Rust `mul_add`) and fuse only when the bits match —
//!          the exact Auto-FMA rule of `opt::fma`;
//!        * dynamic sites are provably equal only when multiplication is
//!          exact for every binary32 input: multiply by `±0.0`, `±1.0`, or
//!          adding `+0.0` (`fma(a,1,c) = a+c` etc; NaN payloads are compared
//!          modulo the LILA `canonF32` store contract).
//!      Every other candidate is counted as skipped and keeps mul + add.
//!
//!   3. **Automatic Mosaic kernel specialization** — scan the optimized SSA
//!      for the exact primitive paths the cart can emit (`dom_canvas_*` ->
//!      2D quads, WebGL/mesh rows -> meshlets, `DrawQ`/manifest analytic kinds
//!      -> SDF, `glyph` -> text arm) and record which kernel paths are dead.
//!
//! ## Soundness / axioms
//!
//! * Inputs are verified by `lila_ssa::verify` before optimization and the
//!   result is verified again before lowering to bytecode.
//! * Constant folding evaluates only pure instructions.  Integer folding uses
//!   wrapping i32/u32 semantics and skips division/modulo by zero; F32 folding
//!   skips NaN and `-0.0` results (the verifier's canonF32 domain); casts and
//!   Q32.32 arithmetic are intentionally not folded (their runtime rounding
//!   rules are wider than this pass needs).
//! * Phi folding requires every incoming value to be the same constant; a
//!   CondBr is folded only when its condition is a Bool constant, and the
//!   now-dead edge's Phi entries are removed with it.
//! * DCE removes only unused, pure instructions; every store, call, native
//!   op, DrawQ, arena side effect and stateful builtin is retained.
//!
//! ## Kill switches (used by the anti-vacuous gate legs)
//!
//! `LILA_NO_SSA_DFE=1`, `LILA_NO_SSA_FOLD=1`, `LILA_NO_SSA_FMA=1`,
//! `LILA_NO_SSA_DCE=1`, `LILA_NO_MOSAIC_SPEC=1`; `LILA_SABOTAGE_FOLD=1`
//! perturbs every folded numeric constant by one ulp/one to prove the gate's
//! hash witness observes a folded value.

use std::collections::{BTreeSet, HashMap, HashSet, VecDeque};

use crate::ast::{self, AssignOp, BinOp, Expr, Program, Stmt, Ty, UnOp};
use crate::lila_ssa::{
    canon_f32_bits, BoolOp, CmpOp, ConstVal, F32Op, Function, Inst, InstKind, IntOp, Module,
    Reg, SsaTy, Term,
};

// ---------------------------------------------------------------------------
// flags + report
// ---------------------------------------------------------------------------

#[derive(Debug, Clone, Copy)]
pub struct Flags {
    pub dfe: bool,
    pub fold: bool,
    pub fma: bool,
    pub dce: bool,
    pub mosaic_spec: bool,
    pub sabotage_fold: bool,
}

impl Flags {
    pub fn from_env() -> Flags {
        let off = |name: &str| matches!(std::env::var(name), Ok(v) if v == "1" || v == "true" || v == "yes");
        Flags {
            dfe: !off("LILA_NO_SSA_DFE"),
            fold: !off("LILA_NO_SSA_FOLD"),
            fma: !off("LILA_NO_SSA_FMA"),
            dce: !off("LILA_NO_SSA_DCE"),
            mosaic_spec: !off("LILA_NO_MOSAIC_SPEC"),
            sabotage_fold: off("LILA_SABOTAGE_FOLD"),
        }
    }
}

#[derive(Debug, Clone, Default)]
pub struct MosaicReport {
    /// broad engine paths the program can hit
    pub analytic_sdf: bool,
    pub meshlet: bool,
    pub quad2d: bool,
    pub glyph: bool,
    pub audio: bool,
    /// declared/observed primitive kind names
    pub kinds: Vec<String>,
    /// paths eliminated by specialization (empty = none unused)
    pub dropped_paths: Vec<String>,
    /// kernel source bytes before / after specialization (filled by gate)
    pub kernel_bytes_before: usize,
    pub kernel_bytes_after: usize,
}

/// Slice E3: one integer/bool rewrite performed by the SSA constant folder,
/// phi folder or branch folder. The equivalence oracle reconstructs the pre
/// expression from the pre-module (same function/block/dst or branch cond)
/// and the post form from the post-module / branch value.
#[derive(Debug, Clone)]
pub struct IntRewrite {
    pub function: String,
    pub block: u32,
    pub dst: Option<Reg>,
    /// "const" | "phi" | "branch"
    pub kind: &'static str,
    pub branch_val: Option<bool>,
    /// folded constant text for const/phi rewrites (None for branch)
    pub folded: Option<String>,
}

#[derive(Debug, Clone, Default)]
pub struct Report {
    pub fns_before: usize,
    pub fns_after: usize,
    pub dead_fns_removed: usize,
    pub dead_fn_names: Vec<String>,
    /// module-order indices (in the *input* module) that survived DFE.
    pub keep_fn_indices: Vec<usize>,
    pub dead_blocks: usize,
    pub dead_insts: usize,
    pub const_folds: usize,
    pub f32_folds: usize,
    pub int_folds: usize,
    pub phi_folds: usize,
    pub branch_folds: usize,
    /// Slice E3: rewrite pairs routed to the equivalence oracle.
    pub int_rewrites: Vec<IntRewrite>,
    pub fma_contracted: usize,
    pub fma_skipped: usize,
    pub fma_all_const: usize,
    pub sabotaged_folds: usize,
    pub shim_ops_before: Vec<String>,
    pub shim_ops_after: Vec<String>,
    pub shim_ops_removed: Vec<String>,
    pub shim_methods_dead: Vec<String>,
    pub mosaic: MosaicReport,
}

#[derive(Debug, Clone, Default)]
pub struct Meta {
    /// root function indices aligned with the input module's function order.
    /// Empty = derive roots from canonical names (init/start/update/draw).
    pub root_fn_indices: Vec<usize>,
    /// primitive kind names declared by the cart's render manifest.
    pub render_kinds: Vec<String>,
}

/// Native DOM shim selectors (the typed bindings in runtime/shims/*.ts).
pub const KNOWN_SHIM_OPS: &[&str] = &[
    "dom_create_shader", "dom_shader_source", "dom_compile_shader", "dom_create_program",
    "dom_attach_shader", "dom_link_program", "dom_use_program", "dom_get_attrib_location",
    "dom_get_uniform_location", "dom_enable_vertex_attrib_array", "dom_vertex_attrib_pointer",
    "dom_uniform_matrix4fv", "dom_uniform3f", "dom_uniform4f", "dom_uniform1f", "dom_uniform1i",
    "dom_clear_color", "dom_clear", "dom_cap", "dom_viewport", "dom_draw_elements",
    "dom_draw_arrays", "dom_create_buffer", "dom_bind_buffer", "dom_buffer_data", "dom_present",
    "dom_canvas_clear", "dom_canvas_set_fill", "dom_canvas_set_stroke", "dom_canvas_fill_rect",
    "dom_canvas_stroke_rect", "dom_canvas_fill_text", "dom_canvas_arc", "dom_canvas_round_rect",
    "dom_canvas_create_linear_gradient", "dom_canvas_create_radial_gradient",
    "dom_canvas_add_color_stop", "dom_canvas_set_fill_gradient", "dom_canvas_save",
    "dom_canvas_restore", "dom_canvas_translate", "dom_canvas_scale", "dom_canvas_rotate",
    "dom_canvas_present",
    "dom_audio_create_gain", "dom_audio_create_oscillator", "dom_audio_create_buffer_source",
    "dom_audio_set_gain", "dom_audio_set_frequency", "dom_audio_set_waveform",
    "dom_audio_set_buffer", "dom_audio_connect", "dom_audio_start", "dom_audio_stop",
    "dom_audio_destination", "dom_audio_render",
    "dom_input_begin_frame", "dom_input_key_down", "dom_input_key_pressed",
    "dom_input_touch_active", "dom_input_touch_phase", "dom_input_touch_x", "dom_input_touch_y",
    "dom_input_request_animation_frame", "dom_input_now_ms", "dom_js", "jsrt",
];

fn shim_op_of(name: &str) -> Option<String> {
    if KNOWN_SHIM_OPS.iter().any(|k| *k == name) {
        Some(name.to_string())
    } else if name.starts_with("dom_") {
        Some(name.to_string())
    } else {
        None
    }
}

// ---------------------------------------------------------------------------
// tiny SSA utilities
// ---------------------------------------------------------------------------

fn inst_uses(inst: &Inst, out: &mut Vec<Reg>) {
    match &inst.kind {
        InstKind::F32Bin { lhs, rhs, .. } | InstKind::IntBin { lhs, rhs, .. }
        | InstKind::Cmp { lhs, rhs, .. } | InstKind::BoolBin { lhs, rhs, .. } => {
            out.push(*lhs);
            out.push(*rhs);
        }
        InstKind::F32Fma { a, b, c } => {
            out.push(*a);
            out.push(*b);
            out.push(*c);
        }
        InstKind::CanonF32 { src } | InstKind::Cast { src } => out.push(*src),
        InstKind::GlobalStore { val, .. } => out.push(*val),
        InstKind::FieldLoad { handle, .. } => out.push(*handle),
        InstKind::FieldStore { handle, val, .. } => {
            out.push(*handle);
            out.push(*val);
        }
        InstKind::Kill { handle } | InstKind::HandleValid { handle }
        | InstKind::ArenaFree { handle } | InstKind::ArenaLoad { handle, .. } => out.push(*handle),
        InstKind::ArenaStore { handle, val, .. } => {
            out.push(*handle);
            out.push(*val);
        }
        InstKind::Call { args, .. } | InstKind::Builtin { args, .. }
        | InstKind::DrawQ { args, .. } | InstKind::Native { args, .. } => {
            out.extend_from_slice(args);
        }
        InstKind::Phi { incoming } => for (_, r) in incoming {
            out.push(*r);
        },
        InstKind::Const(_) | InstKind::GlobalLoad { .. } | InstKind::Spawn { .. }
        | InstKind::ArenaAlloc { .. } => {}
    }
}

fn is_pure_builtin(name: &str) -> bool {
    matches!(
        name,
        "sin" | "cos" | "abs" | "min" | "max" | "floor" | "ceil" | "round" | "sqrt" | "fsqrt"
            | "fabs" | "fmin" | "fmax" | "lerp" | "clamp" | "atan2" | "hypot" | "rad" | "ang"
            | "f32" | "fixed" | "int" | "sector_f32" | "fma"
    )
}

fn is_pure(kind: &InstKind) -> bool {
    match kind {
        InstKind::Const(_)
        | InstKind::F32Bin { .. }
        | InstKind::F32Fma { .. }
        | InstKind::CanonF32 { .. }
        | InstKind::IntBin { .. }
        | InstKind::Cmp { .. }
        | InstKind::BoolBin { .. }
        | InstKind::Cast { .. }
        | InstKind::GlobalLoad { .. }
        | InstKind::FieldLoad { .. }
        | InstKind::HandleValid { .. }
        | InstKind::ArenaLoad { .. }
        | InstKind::Phi { .. } => true,
        InstKind::Builtin { name, .. } => is_pure_builtin(name),
        InstKind::Native { op, .. } if op == "arr_load" => true,
        _ => false,
    }
}

fn scan_shim_ops(m: &Module) -> BTreeSet<String> {
    let mut set = BTreeSet::new();
    for f in &m.functions {
        for b in &f.blocks {
            for i in &b.insts {
                if let InstKind::Native { op, .. } = &i.kind {
                    if let Some(s) = shim_op_of(op) {
                        set.insert(s);
                    }
                }
            }
        }
    }
    set
}

fn name_is_root(name: &str) -> bool {
    let base = name.split('$').next().unwrap_or(name);
    matches!(base, "init" | "start" | "update" | "draw")
}

// ---------------------------------------------------------------------------
// DFE
// ---------------------------------------------------------------------------

/// Return the keep mask (one bool per input function) and removed names.
fn reachability(m: &Module, meta: &Meta) -> (Vec<bool>, Vec<String>) {
    let n = m.functions.len();
    let mut keep = vec![false; n];
    let mut q: VecDeque<usize> = VecDeque::new();
    let mut mark = |i: usize, keep: &mut Vec<bool>, q: &mut VecDeque<usize>| {
        if i < keep.len() && !keep[i] {
            keep[i] = true;
            q.push_back(i);
        }
    };
    if meta.root_fn_indices.is_empty() {
        for (i, f) in m.functions.iter().enumerate() {
            if name_is_root(&f.name) {
                mark(i, &mut keep, &mut q);
            }
        }
        // No conventional entry names: every function is a possible entry.
        if q.is_empty() {
            for i in 0..n {
                mark(i, &mut keep, &mut q);
            }
        }
    } else {
        for &i in &meta.root_fn_indices {
            mark(i, &mut keep, &mut q);
        }
    }
    // math fns are usually inlined/absent, but if present they are pure roots
    for (i, f) in m.functions.iter().enumerate() {
        if f.name.starts_with("math$") || f.name.starts_with("__math_") {
            mark(i, &mut keep, &mut q);
        }
    }
    while let Some(fi) = q.pop_front() {
        for b in &m.functions[fi].blocks {
            for inst in &b.insts {
                if let InstKind::Call { fn_idx, .. } = &inst.kind {
                    mark(*fn_idx as usize, &mut keep, &mut q);
                }
            }
        }
    }
    let removed = m
        .functions
        .iter()
        .enumerate()
        .filter(|(i, _)| !keep[*i])
        .map(|(_, f)| f.name.clone())
        .collect();
    (keep, removed)
}

fn apply_dfe(m: &mut Module, meta: &Meta, orig: &mut Vec<usize>, report: &mut Report) -> Result<bool, String> {
    let (keep, removed) = reachability(m, meta);
    if !keep.iter().any(|k| !*k) {
        return Ok(false);
    }
    // Pass 1: assign every kept function's compacted index BEFORE rewriting
    // calls. A forward call (caller index < callee index) would otherwise read
    // a still-MAX remap slot. Reachability is a closure over all calls, so every
    // call in a kept function targets a kept function.
    let mut remap = vec![u32::MAX; keep.len()];
    let mut next = 0u32;
    for old in 0..m.functions.len() {
        if keep[old] {
            remap[old] = next;
            next += 1;
        }
    }
    let mut new_fns = Vec::with_capacity(next as usize);
    let mut new_orig = Vec::new();
    for (old, f) in m.functions.iter().enumerate() {
        if keep[old] {
            let mut nf = Function {
                name: f.name.clone(),
                params: f.params.clone(),
                ret: f.ret,
                entry: f.entry,
                blocks: f.blocks.clone(),
            };
            for b in &mut nf.blocks {
                for inst in &mut b.insts {
                    if let InstKind::Call { fn_idx, .. } = &mut inst.kind {
                        let dst = remap
                            .get(*fn_idx as usize)
                            .copied()
                            .filter(|v| *v != u32::MAX)
                            .ok_or_else(|| format!("DFE: call to unkept fn {} (internal)", fn_idx))?;
                        *fn_idx = dst;
                    }
                }
            }
            new_fns.push(nf);
            new_orig.push(orig.get(old).copied().unwrap_or(old));
        }
    }
    m.functions = new_fns;
    *orig = new_orig;
    report.dead_fn_names.extend(removed);
    Ok(true)
}

// ---------------------------------------------------------------------------
// unreachable blocks
// ---------------------------------------------------------------------------

fn cleanup_unreachable(f: &mut Function) -> usize {
    let n = f.blocks.len();
    if n == 0 {
        return 0;
    }
    let mut reach = vec![false; n];
    let mut q: VecDeque<usize> = VecDeque::new();
    let entry = f.entry as usize;
    if entry < n {
        reach[entry] = true;
        q.push_back(entry);
    }
    while let Some(bi) = q.pop_front() {
        match &f.blocks[bi].term {
            Term::Br(t) => {
                let t = *t as usize;
                if t < n && !reach[t] {
                    reach[t] = true;
                    q.push_back(t);
                }
            }
            Term::CondBr { then_bb, else_bb, .. } => {
                for t in [*then_bb as usize, *else_bb as usize] {
                    if t < n && !reach[t] {
                        reach[t] = true;
                        q.push_back(t);
                    }
                }
            }
            Term::Ret(_) => {}
        }
    }
    let dead: usize = reach.iter().filter(|r| !**r).count();
    if dead == 0 {
        return 0;
    }
    let mut map = vec![u32::MAX; n];
    let mut next = 0u32;
    for (old, &r) in reach.iter().enumerate() {
        if r {
            map[old] = next;
            next += 1;
        }
    }
    let mut blocks = Vec::with_capacity(next as usize);
    for (old, b) in f.blocks.iter().enumerate() {
        if !reach[old] {
            continue;
        }
        let mut nb = b.clone();
        nb.id = map[old];
        for inst in &mut nb.insts {
            if let InstKind::Phi { incoming } = &mut inst.kind {
                incoming.retain(|(pb, _)| (*pb as usize) < n && reach[*pb as usize]);
                for (pb, _) in incoming.iter_mut() {
                    *pb = map[*pb as usize];
                }
            }
        }
        nb.term = match nb.term {
            Term::Br(t) => Term::Br(map[t as usize]),
            Term::CondBr { cond, then_bb, else_bb } => Term::CondBr {
                cond,
                then_bb: map[then_bb as usize],
                else_bb: map[else_bb as usize],
            },
            other => other,
        };
        blocks.push(nb);
    }
    f.blocks = blocks;
    if !f.blocks.is_empty() {
        f.entry = 0;
    }
    dead
}

// ---------------------------------------------------------------------------
// FMA contraction
// ---------------------------------------------------------------------------

fn const_f32_bits(cv: &ConstVal) -> Option<u32> {
    match cv {
        ConstVal::F32(b) => Some(*b),
        _ => None,
    }
}

fn reg_ty_map(f: &Function) -> HashMap<Reg, SsaTy> {
    let mut m = HashMap::new();
    for (i, p) in f.params.iter().enumerate() {
        m.insert(i as Reg, p.ty);
    }
    for b in &f.blocks {
        for inst in &b.insts {
            m.insert(inst.dst, inst.ty);
        }
    }
    m
}

/// The dynamic exactness rules for fma(a,b,c) == fl(fl(a*b)+c) for ALL canonical
/// binary32 inputs.  These are the only dynamic forms this pass contracts;
/// everything else stays a separate mul + add.
fn dynamic_fma_sound(a_const: Option<u32>, b_const: Option<u32>, c_const: Option<u32>) -> bool {
    // c == +0.0: fl(fl(a*b) + 0) == fl(a*b), and fma(a,b,+0) is the same
    // single-rounded product (signed-zero results agree under RN).
    if c_const == Some(0) {
        return true;
    }
    // multiplication by +0.0 / -0.0 / +1.0 / -1.0 is exact for every input
    // (inf*0 / NaN remain canonical NaN; x*±1 is exact including sign flip).
    let exact_mul_const = |b: u32| matches!(b, 0x0000_0000 | 0x8000_0000 | 0x3F80_0000 | 0xBF80_0000);
    if let Some(b) = a_const {
        if exact_mul_const(b) {
            return true;
        }
    }
    if let Some(b) = b_const {
        if exact_mul_const(b) {
            return true;
        }
    }
    false
}

fn fma_contract(m: &mut Module, report: &mut Report) {
    for f in &mut m.functions {
        let types = reg_ty_map(f);
        let mut consts: HashMap<Reg, u32> = HashMap::new();
        for b in &f.blocks {
            for inst in &b.insts {
                if let InstKind::Const(cv) = &inst.kind {
                    if let Some(bits) = const_f32_bits(cv) {
                        consts.insert(inst.dst, bits);
                    }
                }
            }
        }
        // Count all uses so we only contract a single-use mul (the saved mul is
        // guaranteed dead; shared muls stay untouched to avoid extra work).
        let mut uses: HashMap<Reg, usize> = HashMap::new();
        for b in &f.blocks {
            for inst in &b.insts {
                let mut u = Vec::new();
                inst_uses(inst, &mut u);
                for r in u {
                    *uses.entry(r).or_insert(0) += 1;
                }
            }
            match &b.term {
                Term::CondBr { cond, .. } => *uses.entry(*cond).or_insert(0) += 1,
                Term::Ret(Some(r)) => *uses.entry(*r).or_insert(0) += 1,
                _ => {}
            }
        }
        let mut mul_def: HashMap<Reg, InstKind> = HashMap::new();
        for b in &f.blocks {
            for inst in &b.insts {
                if matches!(inst.kind, InstKind::F32Bin { op: F32Op::Mul, .. }) {
                    mul_def.insert(inst.dst, inst.kind.clone());
                }
            }
        }
        // Collect (block, inst) rewrites first (borrow-free).
        let mut rewrites: Vec<(usize, usize, InstKind)> = Vec::new();
        for (bi, b) in f.blocks.iter().enumerate() {
            for (ii, inst) in b.insts.iter().enumerate() {
                let (add_l, add_r) = match inst.kind {
                    InstKind::F32Bin { op: F32Op::Add, lhs, rhs } => (lhs, rhs),
                    _ => continue,
                };
                let (mul_operand, c_reg) = if mul_def.contains_key(&add_l) && !mul_def.contains_key(&add_r) {
                    (add_l, add_r)
                } else if mul_def.contains_key(&add_r) && !mul_def.contains_key(&add_l) {
                    (add_r, add_l)
                } else if mul_def.contains_key(&add_l) && mul_def.contains_key(&add_r) {
                    // both are mul results: not a single a*b+c candidate
                    continue;
                } else {
                    continue;
                };
                let mk = &mul_def[&mul_operand];
                let (a, b) = match mk {
                    InstKind::F32Bin { op: F32Op::Mul, lhs, rhs } => (*lhs, *rhs),
                    _ => unreachable!(),
                };
                if uses.get(&mul_operand).copied().unwrap_or(0) != 1 {
                    continue;
                }
                // type proof: all operands and result f32
                if inst.ty != SsaTy::F32
                    || types.get(&a).copied() != Some(SsaTy::F32)
                    || types.get(&b).copied() != Some(SsaTy::F32)
                    || types.get(&c_reg).copied() != Some(SsaTy::F32)
                {
                    continue;
                }
                let ca = consts.get(&a).copied();
                let cb = consts.get(&b).copied();
                let cc = consts.get(&c_reg).copied();
                let contract = if let (Some(ab), Some(bb), Some(cb2)) = (ca, cb, cc) {
                    let (two, fused) = crate::opt::fma::two_step_and_fused(ab, bb, cb2, false);
                    if two == fused {
                        report.fma_all_const += 1;
                        true
                    } else {
                        report.fma_skipped += 1;
                        false
                    }
                } else if dynamic_fma_sound(ca, cb, cc) {
                    true
                } else {
                    report.fma_skipped += 1;
                    false
                };
                if contract {
                    report.fma_contracted += 1;
                    rewrites.push((bi, ii, InstKind::F32Fma { a, b, c: c_reg }));
                }
            }
        }
        for (bi, ii, kind) in rewrites {
            f.blocks[bi].insts[ii].kind = kind;
        }
    }
}

// ---------------------------------------------------------------------------
// constant folding
// ---------------------------------------------------------------------------

fn f32_const(v: f32) -> Option<ConstVal> {
    let bits = v.to_bits();
    if v.is_nan() || bits == 0x8000_0000 || canon_f32_bits(bits) != bits {
        return None;
    }
    Some(ConstVal::F32(bits))
}

fn eval_inst(inst: &Inst, consts: &HashMap<Reg, ConstVal>) -> Option<ConstVal> {
    let cv = |r: Reg| consts.get(&r).copied();
    let out = match &inst.kind {
        InstKind::F32Bin { op, lhs, rhs } => {
            let (ConstVal::F32(ab), ConstVal::F32(bb)) = (cv(*lhs)?, cv(*rhs)?) else { return None };
            let a = f32::from_bits(ab);
            let b = f32::from_bits(bb);
            let v = match op {
                F32Op::Add => a + b,
                F32Op::Sub => a - b,
                F32Op::Mul => a * b,
                F32Op::Div => a / b,
            };
            f32_const(v)?
        }
        InstKind::F32Fma { a, b, c } => {
            let (ConstVal::F32(ab), ConstVal::F32(bb), ConstVal::F32(cb)) =
                (cv(*a)?, cv(*b)?, cv(*c)?)
            else {
                return None;
            };
            f32_const(f32::from_bits(ab).mul_add(f32::from_bits(bb), f32::from_bits(cb)))?
        }
        InstKind::CanonF32 { src } => match cv(*src)? {
            ConstVal::F32(b) => ConstVal::F32(canon_f32_bits(b)),
            _ => return None,
        },
        InstKind::IntBin { op, lhs, rhs } => match (inst.ty, cv(*lhs)?, cv(*rhs)?) {
            (SsaTy::I32, ConstVal::I32(a), ConstVal::I32(b)) => {
                let v = match op {
                    IntOp::Add => a.wrapping_add(b),
                    IntOp::Sub => a.wrapping_sub(b),
                    IntOp::Mul => a.wrapping_mul(b),
                    IntOp::Div => {
                        if b == 0 {
                            return None;
                        }
                        a.wrapping_div(b)
                    }
                    IntOp::Mod => {
                        if b == 0 {
                            return None;
                        }
                        a.wrapping_rem(b)
                    }
                    IntOp::And => a & b,
                    IntOp::Or => a | b,
                    IntOp::Xor => a ^ b,
                    IntOp::Shl => a.wrapping_shl((b as u32) & 31),
                    IntOp::Shr => a.wrapping_shr((b as u32) & 31),
                };
                ConstVal::I32(v)
            }
            (SsaTy::U32, ConstVal::U32(a), ConstVal::U32(b)) => {
                let v = match op {
                    IntOp::Add => a.wrapping_add(b),
                    IntOp::Sub => a.wrapping_sub(b),
                    IntOp::Mul => a.wrapping_mul(b),
                    IntOp::Div => {
                        if b == 0 {
                            return None;
                        }
                        a / b
                    }
                    IntOp::Mod => {
                        if b == 0 {
                            return None;
                        }
                        a % b
                    }
                    IntOp::And => a & b,
                    IntOp::Or => a | b,
                    IntOp::Xor => a ^ b,
                    IntOp::Shl => a.wrapping_shl(b & 31),
                    IntOp::Shr => a.wrapping_shr(b & 31),
                };
                ConstVal::U32(v)
            }
            _ => return None,
        },
        InstKind::Cmp { op, lhs, rhs } => {
            let a = cv(*lhs)?;
            let b = cv(*rhs)?;
            let res = match (a, b) {
                (ConstVal::F32(ab), ConstVal::F32(bb)) => {
                    let x = f32::from_bits(ab);
                    let y = f32::from_bits(bb);
                    match op {
                        CmpOp::Eq => x == y,
                        CmpOp::Ne => x != y,
                        CmpOp::Lt => x < y,
                        CmpOp::Gt => x > y,
                        CmpOp::Le => x <= y,
                        CmpOp::Ge => x >= y,
                    }
                }
                (ConstVal::I32(a), ConstVal::I32(b)) => match op {
                    CmpOp::Eq => a == b,
                    CmpOp::Ne => a != b,
                    CmpOp::Lt => a < b,
                    CmpOp::Gt => a > b,
                    CmpOp::Le => a <= b,
                    CmpOp::Ge => a >= b,
                },
                (ConstVal::U32(a), ConstVal::U32(b)) => match op {
                    CmpOp::Eq => a == b,
                    CmpOp::Ne => a != b,
                    CmpOp::Lt => a < b,
                    CmpOp::Gt => a > b,
                    CmpOp::Le => a <= b,
                    CmpOp::Ge => a >= b,
                },
                (ConstVal::Bool(a), ConstVal::Bool(b)) => match op {
                    CmpOp::Eq => a == b,
                    CmpOp::Ne => a != b,
                    CmpOp::Lt => !a & b,
                    CmpOp::Gt => a & !b,
                    CmpOp::Le => !a | b,
                    CmpOp::Ge => a | !b,
                },
                _ => return None,
            };
            ConstVal::Bool(res)
        }
        InstKind::BoolBin { op, lhs, rhs } => {
            let (ConstVal::Bool(a), ConstVal::Bool(b)) = (cv(*lhs)?, cv(*rhs)?) else { return None };
            let v = match op {
                BoolOp::And => a && b,
                BoolOp::Or => a || b,
                BoolOp::Xor => a ^ b,
            };
            ConstVal::Bool(v)
        }
        _ => return None,
    };
    if out.ty() != inst.ty {
        return None;
    }
    Some(out)
}

fn sabotage_cv(cv: ConstVal) -> Option<ConstVal> {
    Some(match cv {
        ConstVal::Bool(b) => ConstVal::Bool(!b),
        ConstVal::I32(v) => ConstVal::I32(v.wrapping_add(1)),
        ConstVal::U32(v) => ConstVal::U32(v.wrapping_add(1)),
        ConstVal::U64(v) => ConstVal::U64(v.wrapping_add(1)),
        ConstVal::F32(b) => {
            let f = f32::from_bits(b);
            if !f.is_finite() {
                return None;
            }
            let nb = b ^ 1;
            if canon_f32_bits(nb) != nb || nb == 0x8000_0000 || f32::from_bits(nb).is_nan() {
                return None;
            }
            ConstVal::F32(nb)
        }
        ConstVal::Q32_32(v) => ConstVal::Q32_32(v.wrapping_add(1 << 24)),
        ConstVal::Handle(_) => return None,
        ConstVal::F64(_) => return None,
    })
}

fn fold_once(f: &mut Function, flags: Flags, report: &mut Report) -> bool {
    let fname = f.name.clone();
    let mut consts: HashMap<Reg, ConstVal> = HashMap::new();
    for b in &f.blocks {
        for inst in &b.insts {
            if let InstKind::Const(cv) = &inst.kind {
                consts.insert(inst.dst, *cv);
            }
        }
    }
    let mut changed = false;
    for b in &mut f.blocks {
        let bid = b.id;
        for inst in &mut b.insts {
            let new_cv: Option<ConstVal> = match &inst.kind {
                InstKind::Const(_) => None,
                InstKind::Phi { incoming } => {
                    let mut it = incoming.iter().map(|(_, r)| consts.get(r).copied());
                    match it.next() {
                        Some(Some(first)) if it.all(|c| c == Some(first)) => Some(first),
                        _ => None,
                    }
                }
                k => eval_inst(&Inst { dst: inst.dst, ty: inst.ty, kind: k.clone() }, &consts),
            };
            if let Some(mut cv) = new_cv {
                if cv.ty() != inst.ty {
                    continue;
                }
                if flags.sabotage_fold {
                    if let Some(bad) = sabotage_cv(cv) {
                        cv = bad;
                        report.sabotaged_folds += 1;
                    }
                }
                let is_int_fold = matches!(cv,
                    ConstVal::Bool(_) | ConstVal::I32(_) | ConstVal::U32(_) | ConstVal::U64(_));
                if is_int_fold {
                    let is_phi = matches!(inst.kind, InstKind::Phi { .. });
                    let folded = match cv {
                        ConstVal::Bool(v) => Some(if v { "1".to_string() } else { "0".to_string() }),
                        ConstVal::I32(v) => Some(v.to_string()),
                        ConstVal::U32(v) => Some(v.to_string()),
                        ConstVal::U64(v) => Some(v.to_string()),
                        _ => None,
                    };
                    report.int_rewrites.push(IntRewrite {
                        function: fname.clone(),
                        block: bid,
                        dst: Some(inst.dst),
                        kind: if is_phi { "phi" } else { "const" },
                        branch_val: None,
                        folded,
                    });
                }
                if matches!(inst.kind, InstKind::Phi { .. }) {
                    report.phi_folds += 1;
                } else {
                    report.const_folds += 1;
                    match cv {
                        ConstVal::F32(_) => report.f32_folds += 1,
                        ConstVal::I32(_) | ConstVal::U32(_) | ConstVal::U64(_) | ConstVal::Q32_32(_) => {
                            report.int_folds += 1;
                        }
                        _ => {}
                    }
                }
                inst.kind = InstKind::Const(cv);
                consts.insert(inst.dst, cv);
                changed = true;
            }
        }
    }
    changed
}

fn simplify_terms(f: &mut Function, report: &mut Report) -> bool {
    let fname = f.name.clone();
    let mut consts: HashMap<Reg, ConstVal> = HashMap::new();
    for b in &f.blocks {
        for inst in &b.insts {
            if let InstKind::Const(cv) = &inst.kind {
                consts.insert(inst.dst, *cv);
            }
        }
    }
    let mut changed = false;
    for bi in 0..f.blocks.len() {
        let (cond, then_bb, else_bb) = match f.blocks[bi].term {
            Term::CondBr { cond, then_bb, else_bb } => (cond, then_bb, else_bb),
            _ => continue,
        };
        let Some(ConstVal::Bool(b)) = consts.get(&cond).copied() else { continue };
        let chosen = if b { then_bb } else { else_bb };
        let other = if b { else_bb } else { then_bb };
        let pred = f.blocks[bi].id;
        f.blocks[bi].term = Term::Br(chosen);
        if other != chosen {
            if let Some(ob) = f.blocks.get_mut(other as usize) {
                if ob.id == other {
                    for inst in &mut ob.insts {
                        if let InstKind::Phi { incoming } = &mut inst.kind {
                            incoming.retain(|(pb, _)| *pb != pred);
                        }
                    }
                }
            }
        }
        report.int_rewrites.push(IntRewrite {
            function: fname.clone(),
            block: f.blocks[bi].id,
            dst: None,
            kind: "branch",
            branch_val: Some(b),
            folded: None,
        });
        report.branch_folds += 1;
        changed = true;
    }
    changed
}

fn fold_function(f: &mut Function, flags: Flags, report: &mut Report) -> bool {
    let mut any = false;
    if flags.fold {
        for _ in 0..64 {
            let mut advanced = false;
            for _ in 0..8 {
                if fold_once(f, flags, report) {
                    advanced = true;
                } else {
                    break;
                }
            }
            if simplify_terms(f, report) {
                advanced = true;
            }
            if !advanced {
                break;
            }
            any = true;
        }
    } else {
        // Branch folding is part of constant folding; disabled with it.
    }
    let dead = cleanup_unreachable(f);
    if dead > 0 {
        report.dead_blocks += dead;
        any = true;
    }
    any
}

// ---------------------------------------------------------------------------
// DCE
// ---------------------------------------------------------------------------

fn dce_function(f: &mut Function, report: &mut Report) -> bool {
    let mut any = false;
    for _ in 0..64 {
        let mut uses: HashMap<Reg, usize> = HashMap::new();
        for b in &f.blocks {
            for inst in &b.insts {
                let mut u = Vec::new();
                inst_uses(inst, &mut u);
                for r in u {
                    *uses.entry(r).or_insert(0) += 1;
                }
            }
            match &b.term {
                Term::CondBr { cond, .. } => *uses.entry(*cond).or_insert(0) += 1,
                Term::Ret(Some(r)) => *uses.entry(*r).or_insert(0) += 1,
                _ => {}
            }
        }
        let mut removed = 0;
        for b in &mut f.blocks {
            let before = b.insts.len();
            b.insts.retain(|inst| {
                let unused = uses.get(&inst.dst).copied().unwrap_or(0) == 0;
                if unused && is_pure(&inst.kind) {
                    false
                } else {
                    true
                }
            });
            removed += before - b.insts.len();
        }
        if removed == 0 {
            break;
        }
        report.dead_insts += removed;
        any = true;
    }
    any
}

// ---------------------------------------------------------------------------
// Mosaic plan
// ---------------------------------------------------------------------------

pub fn detect_mosaic(m: &Module, meta: &Meta, flags: Flags) -> MosaicReport {
    let mut r = MosaicReport::default();
    let mut kinds: BTreeSet<String> = BTreeSet::new();
    for k in &meta.render_kinds {
        kinds.insert(k.clone());
        match k.as_str() {
            "sphere" | "glow" | "capsule" | "box" | "analytic" | "sdf" => r.analytic_sdf = true,
            "mesh" | "meshlet" => r.meshlet = true,
            "glyph" | "text" => r.glyph = true,
            "quad" | "quad2d" | "sprite" => r.quad2d = true,
            _ => {}
        }
    }
    for f in &m.functions {
        for b in &f.blocks {
            for inst in &b.insts {
                match &inst.kind {
                    InstKind::DrawQ { .. } => {
                        r.analytic_sdf = true;
                        kinds.insert("drawq".into());
                    }
                    InstKind::Native { op, .. } => {
                        if op.starts_with("dom_canvas_") {
                            r.quad2d = true;
                            kinds.insert("quad2d".into());
                            if op == "dom_canvas_fill_text" {
                                r.glyph = true;
                                kinds.insert("glyph".into());
                            }
                        } else if op.starts_with("dom_audio_") {
                            r.audio = true;
                            kinds.insert("audio".into());
                        } else if op.starts_with("dom_input_") || op == "dom_js" || op == "jsrt" || op == "dom_present" {
                            // input / JS bridge / bare present: no geometry path
                        } else if op.starts_with("dom_") {
                            // WebGL geometry/state → meshlet path
                            r.meshlet = true;
                            kinds.insert("meshlet".into());
                        }
                    }
                    _ => {}
                }
            }
        }
    }
    if flags.mosaic_spec {
        let mut dropped = Vec::new();
        if !r.analytic_sdf {
            dropped.push("analytic_sdf".to_string());
        }
        if !r.meshlet {
            dropped.push("meshlet".to_string());
        }
        if !r.quad2d {
            dropped.push("quad2d".to_string());
        }
        if !r.glyph {
            dropped.push("glyph".to_string());
        }
        // If the program has no observable primitive path at all, do not claim
        // a specialized kernel (generic fallback keeps all paths).
        if !r.analytic_sdf && !r.meshlet && !r.quad2d && !r.glyph && !r.audio {
            dropped.clear();
        }
        r.dropped_paths = dropped;
    }
    r.kinds = kinds.into_iter().collect();
    r
}

// ---------------------------------------------------------------------------
// public SSA entry point
// ---------------------------------------------------------------------------

pub fn optimize(m: &mut Module, meta: &Meta, flags: Flags) -> Result<Report, String> {
    let mut report = Report::default();
    report.fns_before = m.functions.len();
    let before_shim = scan_shim_ops(m);
    report.shim_ops_before = before_shim.iter().cloned().collect();

    let mut orig: Vec<usize> = (0..m.functions.len()).collect();

    if flags.dfe {
        let mut meta_dfe = meta.clone();
        // meta roots refer to input module order; after a DFE pass we remap
        // them by function order only on the first pass (roots survive by
        // construction, so indices become compacted; we re-run DFE only after
        // folding, where the same original root indices are mapped through
        // `orig`).
        if apply_dfe(m, &meta_dfe, &mut orig, &mut report)? {
            // remap meta roots for a possible second DFE below
            let kept: HashSet<usize> = orig.iter().copied().collect();
            meta_dfe.root_fn_indices = (0..meta.root_fn_indices.len())
                .filter_map(|i| {
                    let old = meta.root_fn_indices[i];
                    if kept.contains(&old) {
                        orig.iter().position(|&o| o == old)
                    } else {
                        None
                    }
                })
                .collect();
        }
    }

    // FMA contraction runs before constant folding so an all-constant
    // a*b+c site can be proven bit-equal and contracted (matching Auto-FMA)
    // before the constant folder collapses the pair to one Const.
    if flags.fma {
        fma_contract(m, &mut report);
    }

    for f in &mut m.functions {
        fold_function(f, flags, &mut report);
    }
    if flags.dce {
        for f in &mut m.functions {
            dce_function(f, &mut report);
        }
    }

    // A constant branch can make a whole function unreachable; prune again
    // (and remap the *input* indices through `orig`).
    if flags.dfe {
        let kept_old: Vec<usize> = orig.clone();
        let mut meta2 = Meta { root_fn_indices: Vec::new(), render_kinds: meta.render_kinds.clone() };
        if meta.root_fn_indices.is_empty() {
            // name-derived roots: after first DFE all remaining fns are in
            // compacted order; root by names again using a name-based meta
            // empty (same rule) but only if names still exist.  We derive
            // explicitly from current functions to avoid "no roots => all".
            for (i, f) in m.functions.iter().enumerate() {
                if name_is_root(&f.name) {
                    meta2.root_fn_indices.push(i);
                }
            }
            if meta2.root_fn_indices.is_empty() {
                meta2.root_fn_indices = (0..m.functions.len()).collect();
            }
        } else {
            for (new_i, &old_i) in kept_old.iter().enumerate() {
                if meta.root_fn_indices.contains(&old_i) {
                    meta2.root_fn_indices.push(new_i);
                }
            }
        }
        let mut orig2 = kept_old;
        if apply_dfe(m, &meta2, &mut orig2, &mut report)? {
            orig = orig2;
        }
    }

    report.fns_after = m.functions.len();
    report.dead_fns_removed = report.fns_before - report.fns_after;
    report.keep_fn_indices = orig;
    let after_shim = scan_shim_ops(m);
    report.shim_ops_after = after_shim.iter().cloned().collect();
    report.shim_ops_removed = before_shim.difference(&after_shim).cloned().collect();
    report.shim_methods_dead = KNOWN_SHIM_OPS
        .iter()
        .filter(|k| !after_shim.contains(**k))
        .map(|k| k.to_string())
        .collect();
    report.mosaic = detect_mosaic(m, meta, flags);
    Ok(report)
}

// ---------------------------------------------------------------------------
// AST whole-program mirror (legacy `.lila` / host TS codegen path)
// ---------------------------------------------------------------------------
//
// The legacy structured codegen consumes the typed AST (`ctx`) rather than
// the SSA Module.  So both paths receive the SAME transformations:
//   * DFE filters `prog.fns` using the SSA reachability result (or an
//     equivalent static call-graph reachability when a legacy cart uses a
//     syntax the SSA lowerer does not cover yet).
//   * The AST mirror below performs the same cross-block constant
//     propagation/folding and the same strict-FMA contraction.  Its value
//     domain is literal-based (IntLit/FixLit/F32Lit/BoolLit) and uses
//     `codegen::fold_binary` for int/fixed semantics; f32 folding applies the
//     same canon/NaN/-0 guard as the SSA pass.  Local constants propagate
//     through if/switch merges and ordinary statements; loops conservatively
//     invalidate assigned locals.

#[derive(Debug, Clone, Default)]
pub struct AstReport {
    pub fns_before: usize,
    pub fns_after: usize,
    pub dead_fns_removed: usize,
    pub folds: usize,
    pub propagated: usize,
    pub fma_contracted: usize,
    pub fma_skipped: usize,
}

#[derive(Debug, Clone, Default)]
struct AstEnv {
    /// local name -> constant literal
    consts: HashMap<String, Expr>,
    /// local name -> syntactically proven f32
    f32s: HashMap<String, bool>,
    /// local variable names (function params + lets)
    locals: HashSet<String>,
    /// independent kill switches for the AST mirror
    fold: bool,
    fma: bool,
}

impl AstEnv {
    fn invalidate(&mut self, name: &str) {
        self.consts.remove(name);
    }
}

fn expr_is_literal(e: &Expr) -> bool {
    matches!(
        e,
        Expr::IntLit(_) | Expr::FixLit(_) | Expr::F32Lit(_) | Expr::BoolLit(_)
    )
}

fn is_f32_expr(e: &Expr, env: &AstEnv) -> bool {
    match e {
        Expr::F32Lit(_) => true,
        Expr::Ident(n) => env.f32s.get(n).copied().unwrap_or(false),
        Expr::Unary(UnOp::Neg, x) => is_f32_expr(x, env),
        Expr::Binary(op, a, b) => {
            matches!(op, BinOp::Add | BinOp::Sub | BinOp::Mul | BinOp::Div)
                && is_f32_expr(a, env)
                && is_f32_expr(b, env)
        }
        Expr::Ternary(_, a, b) => is_f32_expr(a, env) && is_f32_expr(b, env),
        Expr::Call(n, args) => {
            n == "fma" && args.len() == 3 && args.iter().all(|a| is_f32_expr(a, env))
                || matches!(n.as_str(), "f32" | "sector_f32" | "fsqrt" | "fabs" | "fmin" | "fmax"
                    | "sim_random" | "sim_dt" | "sim_elapsed" | "sim_now_ms" | "sim_sin" | "sim_cos"
                    | "sim_atan2" | "sim_exp" | "sim_pow")
        }
        _ => false,
    }
}

fn f32_lit_bits(e: &Expr) -> Option<u32> {
    match e {
        Expr::F32Lit(b) => Some(*b),
        _ => None,
    }
}

fn try_contract_fma(a: &Expr, b: &Expr, c: &Expr, env: &AstEnv, report: &mut AstReport) -> Option<Expr> {
    if !(is_f32_expr(a, env) && is_f32_expr(b, env) && is_f32_expr(c, env)) {
        return None;
    }
    let ca = f32_lit_bits(a);
    let cb = f32_lit_bits(b);
    let cc = f32_lit_bits(c);
    let ok = if let (Some(ab), Some(bb), Some(cb2)) = (ca, cb, cc) {
        let (two, fused) = crate::opt::fma::two_step_and_fused(ab, bb, cb2, false);
        if two == fused {
            true
        } else {
            report.fma_skipped += 1;
            false
        }
    } else if cc == Some(0) {
        dynamic_fma_sound(ca, cb, cc)
    } else if dynamic_fma_sound(ca, cb, cc) {
        true
    } else {
        report.fma_skipped += 1;
        false
    };
    if ok {
        report.fma_contracted += 1;
        Some(Expr::Call("fma".to_string(), vec![a.clone(), b.clone(), c.clone()]))
    } else {
        None
    }
}

fn fold_ast_f32_bin(op: BinOp, a: &Expr, b: &Expr) -> Option<Expr> {
    let (Expr::F32Lit(ab), Expr::F32Lit(bb)) = (a, b) else { return None };
    let x = f32::from_bits(*ab);
    let y = f32::from_bits(*bb);
    match op {
        BinOp::Add | BinOp::Sub | BinOp::Mul | BinOp::Div => {
            let v = match op {
                BinOp::Add => x + y,
                BinOp::Sub => x - y,
                BinOp::Mul => x * y,
                BinOp::Div => x / y,
                _ => unreachable!(),
            };
            let bits = v.to_bits();
            if v.is_nan() || bits == 0x8000_0000 || canon_f32_bits(bits) != bits {
                return None;
            }
            Some(Expr::F32Lit(bits))
        }
        BinOp::Eq | BinOp::Ne | BinOp::Lt | BinOp::Gt | BinOp::Le | BinOp::Ge => {
            let r = match op {
                BinOp::Eq => x == y,
                BinOp::Ne => x != y,
                BinOp::Lt => x < y,
                BinOp::Gt => x > y,
                BinOp::Le => x <= y,
                BinOp::Ge => x >= y,
                _ => unreachable!(),
            };
            Some(Expr::BoolLit(r))
        }
        _ => None,
    }
}

fn fold_expr(e: &Expr, env: &AstEnv, report: &mut AstReport) -> Expr {
    match e {
        Expr::Ident(n) => {
            if env.fold {
                if let Some(v) = env.consts.get(n) {
                    report.propagated += 1;
                    return v.clone();
                }
            }
            e.clone()
        }
        Expr::F32Lit(b) => {
            // keep canonical bit patterns intact; never invent -0/NaN folds
            let _ = b;
            e.clone()
        }
        Expr::Binary(op, l, r) => {
            // FMA pattern is checked BEFORE simplifying the inner mul so an
            // all-literal a*b is not collapsed to a scalar before the strict
            // bit comparison runs.
            if env.fma && *op == BinOp::Add {
                if let Expr::Binary(BinOp::Mul, a, b) = &**l {
                    let a2 = fold_expr(a, env, report);
                    let b2 = fold_expr(b, env, report);
                    let c2 = fold_expr(r, env, report);
                    if let Some(fma) = try_contract_fma(&a2, &b2, &c2, env, report) {
                        return fma;
                    }
                } else if let Expr::Binary(BinOp::Mul, a, b) = &**r {
                    let a2 = fold_expr(a, env, report);
                    let b2 = fold_expr(b, env, report);
                    let c2 = fold_expr(l, env, report);
                    if let Some(fma) = try_contract_fma(&a2, &b2, &c2, env, report) {
                        return fma;
                    }
                }
            }
            let l2 = fold_expr(l, env, report);
            let r2 = fold_expr(r, env, report);
            if env.fold {
                if let Some(f) = fold_ast_f32_bin(*op, &l2, &r2) {
                    report.folds += 1;
                    return f;
                }
                if let Some(f) = crate::codegen::fold_binary(op, &l2, &r2) {
                    report.folds += 1;
                    return f;
                }
            }
            Expr::Binary(*op, Box::new(l2), Box::new(r2))
        }
        Expr::Unary(op, x) => {
            let x2 = fold_expr(x, env, report);
            if env.fold {
                if let Some(folded) = fold_ast_unary(*op, &x2) {
                    report.folds += 1;
                    return folded;
                }
            }
            Expr::Unary(*op, Box::new(x2))
        }
        Expr::Ternary(c, a, b) => Expr::Ternary(
            Box::new(fold_expr(c, env, report)),
            Box::new(fold_expr(a, env, report)),
            Box::new(fold_expr(b, env, report)),
        ),
        Expr::Field(x, n) => Expr::Field(Box::new(fold_expr(x, env, report)), n.clone()),
        Expr::Index(a, i) => Expr::Index(
            Box::new(fold_expr(a, env, report)),
            Box::new(fold_expr(i, env, report)),
        ),
        Expr::Call(n, args) => Expr::Call(
            n.clone(),
            args.iter().map(|a| fold_expr(a, env, report)).collect(),
        ),
        Expr::Intrin(a, b, args, consts) => Expr::Intrin(
            *a,
            *b,
            args.iter().map(|x| fold_expr(x, env, report)).collect(),
            consts.clone(),
        ),
        Expr::Spawn(ent, fields) => Expr::Spawn(
            ent.clone(),
            fields
                .iter()
                .map(|(n, x)| (n.clone(), fold_expr(x, env, report)))
                .collect(),
        ),
        other => other.clone(),
    }
}

fn fold_ast_unary(op: UnOp, x: &Expr) -> Option<Expr> {
    match (op, x) {
        (UnOp::Neg, Expr::IntLit(v)) => Some(Expr::IntLit((*v as i32).wrapping_neg() as u32)),
        (UnOp::Neg, Expr::FixLit(v)) => Some(Expr::FixLit(v.wrapping_neg())),
        (UnOp::Neg, Expr::F32Lit(b)) => {
            let nb = *b ^ 0x8000_0000;
            // keep the canonical domain: do not synthesize -0.0 / NaN
            let f = f32::from_bits(nb);
            if f.is_nan() || nb == 0x8000_0000 || canon_f32_bits(nb) != nb {
                None
            } else {
                Some(Expr::F32Lit(nb))
            }
        }
        (UnOp::Not, Expr::BoolLit(b)) => Some(Expr::BoolLit(!*b)),
        _ => None,
    }
}

fn collect_calls_expr(e: &Expr, calls: &mut Vec<String>) {
    match e {
        Expr::Call(n, args) => {
            calls.push(n.clone());
            for a in args {
                collect_calls_expr(a, calls);
            }
        }
        Expr::Field(x, _) => collect_calls_expr(x, calls),
        Expr::Index(a, i) => {
            collect_calls_expr(a, calls);
            collect_calls_expr(i, calls);
        }
        Expr::Unary(_, x) => collect_calls_expr(x, calls),
        Expr::Binary(_, a, b) => {
            collect_calls_expr(a, calls);
            collect_calls_expr(b, calls);
        }
        Expr::Ternary(c, a, b) => {
            collect_calls_expr(c, calls);
            collect_calls_expr(a, calls);
            collect_calls_expr(b, calls);
        }
        Expr::Intrin(_, _, args, _) => for a in args { collect_calls_expr(a, calls); },
        Expr::Spawn(_, fields) => for (_, a) in fields { collect_calls_expr(a, calls); },
        _ => {}
    }
}

fn collect_calls_stmt(s: &Stmt, calls: &mut Vec<String>) {
    match s {
        Stmt::Let(_, e) | Stmt::Kill(e) | Stmt::LightRadius(e) | Stmt::ShadowPcss(e)
        | Stmt::ShadowCasters(e) | Stmt::AudioStop(e) | Stmt::AudioMix(e) | Stmt::StrClear(e)
        | Stmt::PoolRemove(e) | Stmt::Wait(e) | Stmt::Throw(e) | Stmt::AShuf(_, e)
        | Stmt::AFill(_, e) | Stmt::QPush(_, e) | Stmt::SPush(_, e) => collect_calls_expr(e, calls),
        Stmt::Assign(l, _, r) => {
            collect_calls_expr(l, calls);
            collect_calls_expr(r, calls);
        }
        Stmt::If(c, a, b) => {
            collect_calls_expr(c, calls);
            for s in a { collect_calls_stmt(s, calls); }
            for s in b { collect_calls_stmt(s, calls); }
        }
        Stmt::While(c, body) => {
            collect_calls_expr(c, calls);
            for s in body { collect_calls_stmt(s, calls); }
        }
        Stmt::For(_, _, body) | Stmt::State(_, body) | Stmt::ForMask(_, _, _, body) => {
            for s in body { collect_calls_stmt(s, calls); }
        }
        Stmt::ForNum(_, a, b, body) => {
            collect_calls_expr(a, calls);
            collect_calls_expr(b, calls);
            for s in body { collect_calls_stmt(s, calls); }
        }
        Stmt::Switch(e, arms, dflt) => {
            collect_calls_expr(e, calls);
            for (_, body) in arms { for s in body { collect_calls_stmt(s, calls); } }
            if let Some(d) = dflt { for s in d { collect_calls_stmt(s, calls); } }
        }
        Stmt::Spawn(_, fields) => for (_, e) in fields { collect_calls_expr(e, calls); },
        Stmt::Cam3(a, b, c, d, e) => {
            for x in [a, b, c, d, e] { collect_calls_expr(x, calls); }
        }
        Stmt::DrawText(_, a, b, c) => {
            for x in [a, b, c] { collect_calls_expr(x, calls); }
        }
        Stmt::DrawNum(a, b, c, d) => {
            for x in [a, b, c, d] { collect_calls_expr(x, calls); }
        }
        Stmt::Draw(_, a, b, c, d, e) => {
            for x in [a, b, c, d, e] { collect_calls_expr(x, calls); }
        }
        Stmt::Draw3d { n, x, y, z, yaw, rgba, .. } => {
            for e in [n, x, y, z, yaw, rgba] { collect_calls_expr(e, calls); }
        }
        Stmt::DrawQ { x, y, z, r, tok, rgba, obox, emitter, .. } => {
            for e in [x, y, z, r, tok, rgba] { collect_calls_expr(e, calls); }
            if let Some(o) = obox {
                for e in [&o.hx, &o.hy, &o.hz, &o.rx, &o.ry, &o.rz] { collect_calls_expr(e, calls); }
            }
            if let Some(em) = emitter {
                for e in [&em.x, &em.y, &em.dir, &em.spread, &em.speed, &em.rate, &em.life, &em.size0, &em.size1, &em.col0, &em.col1, &em.grav, &em.max] { collect_calls_expr(e, calls); }
            }
        }
        Stmt::Draw3DI { nv, ni, x, y, z, yaw, rgba, .. } => {
            for e in [nv, ni, x, y, z, yaw, rgba] { collect_calls_expr(e, calls); }
        }
        Stmt::Draw3DIT { nv, ni, x, y, z, yaw, tex, rgba, .. } => {
            for e in [nv, ni, x, y, z, yaw, tex, rgba] { collect_calls_expr(e, calls); }
        }
        Stmt::QuatAA { off, ax, ay, az, ang, .. } => {
            for e in [off, ax, ay, az, ang] { collect_calls_expr(e, calls); }
        }
        Stmt::QMul { doff, aoff, boff, .. } => {
            for e in [doff, aoff, boff] { collect_calls_expr(e, calls); }
        }
        Stmt::RotorMul { doff, aoff, boff, .. } => {
            for e in [doff, aoff, boff] { collect_calls_expr(e, calls); }
        }
        Stmt::RotorPt { doff, qoff, x, y, z, .. }
        | Stmt::RotorNrm { doff, qoff, x, y, z, .. } => {
            for e in [doff, qoff, x, y, z] { collect_calls_expr(e, calls); }
        }
        Stmt::PhysAddBox { cx, cy, cz, hx, hy, hz, qoff, .. } => {
            for e in [cx, cy, cz, hx, hy, hz, qoff] { collect_calls_expr(e, calls); }
        }
        Stmt::PhysAddSphere { cx, cy, cz, r } => {
            for e in [cx, cy, cz, r] { collect_calls_expr(e, calls); }
        }
        Stmt::PhysAddCapsule { ax, ay, az, bx, by, bz, r } => {
            for e in [ax, ay, az, bx, by, bz, r] { collect_calls_expr(e, calls); }
        }
        Stmt::PhysHit { off, index, .. } => {
            collect_calls_expr(off, calls);
            collect_calls_expr(index, calls);
        }
        Stmt::PhysRayHit { off, .. } => collect_calls_expr(off, calls),
        Stmt::PhysGravity { x, y, z } => {
            for e in [x, y, z] { collect_calls_expr(e, calls); }
        }
        Stmt::PhysSetBodyVel { id, vx, vy, vz } => {
            for e in [id, vx, vy, vz] { collect_calls_expr(e, calls); }
        }
        Stmt::PhysSetBodyAngVel { id, wx, wy, wz } => {
            for e in [id, wx, wy, wz] { collect_calls_expr(e, calls); }
        }
        Stmt::PhysGetBodyPos { id, off, .. } | Stmt::PhysGetBodyVel { id, off, .. } => {
            collect_calls_expr(id, calls);
            collect_calls_expr(off, calls);
        }
        Stmt::PhysGetBodyAngVel { id, off, .. } | Stmt::PhysGetBodyRot { id, off, .. } => {
            collect_calls_expr(id, calls);
            collect_calls_expr(off, calls);
        }
        Stmt::PhysApplyImpulse { id, ix, iy, iz, px, py, pz } => {
            for e in [id, ix, iy, iz, px, py, pz] { collect_calls_expr(e, calls); }
        }
        Stmt::PhysApplyTorqueImpulse { id, tx, ty, tz } => {
            for e in [id, tx, ty, tz] { collect_calls_expr(e, calls); }
        }
        Stmt::PhysSetSolver { iterations, slop, threshold } => {
            for e in [iterations, slop, threshold] { collect_calls_expr(e, calls); }
        }
        Stmt::TexSet { tile, off, w, h, .. } => {
            for e in [tile, off, w, h] { collect_calls_expr(e, calls); }
        }
        Stmt::MeshTile { tile, repeat, filter, .. } => {
            collect_calls_expr(tile, calls);
            collect_calls_expr(repeat, calls);
            if let Some(f) = filter { collect_calls_expr(f, calls); }
        }
        Stmt::M4QT { moff, qoff, tx, ty, tz, .. } => {
            for e in [moff, qoff, tx, ty, tz] { collect_calls_expr(e, calls); }
        }
        Stmt::M4Mul { doff, aoff, boff, .. } => {
            for e in [doff, aoff, boff] { collect_calls_expr(e, calls); }
        }
        Stmt::SkinV { voff, moff, x, y, z, .. } => {
            for e in [voff, moff, x, y, z] { collect_calls_expr(e, calls); }
        }
        Stmt::M4Look { moff, ex, ey, ez, tx, ty, tz, .. } => {
            for e in [moff, ex, ey, ez, tx, ty, tz] { collect_calls_expr(e, calls); }
        }
        Stmt::Camera(a, b) | Stmt::Save(a, b) | Stmt::AudioGain(a, b) | Stmt::MapPut(_, a, b) => {
            collect_calls_expr(a, calls);
            collect_calls_expr(b, calls);
        }
        Stmt::CallTable(_, a, _) => collect_calls_expr(a, calls),
        Stmt::AudioListener(v) => {
            for e in v { collect_calls_expr(e, calls); }
        }
        Stmt::CallStmt(n, v) => {
            calls.push(n.clone());
            for e in v { collect_calls_expr(e, calls); }
        }
        Stmt::AudioLoad { id, off, len, rate, .. } => {
            for e in [id, off, len, rate] { collect_calls_expr(e, calls); }
        }
        Stmt::StrSet(a, src) | Stmt::StrAppend(a, src) => {
            collect_calls_expr(a, calls);
            if let ast::StrSource::Arr(_, e1, e2) = src {
                collect_calls_expr(e1, calls);
                collect_calls_expr(e2, calls);
            }
        }
        Stmt::StrInt(a, b, c, d) => {
            for e in [a, b, c, d] { collect_calls_expr(e, calls); }
        }
        Stmt::DrawNumZ(a, _, b, c, d) => {
            for e in [a, b, c, d] { collect_calls_expr(e, calls); }
        }
        Stmt::PoolPush(_, fields) => for (_, e) in fields { collect_calls_expr(e, calls); },
        Stmt::MapDel(_, e) | Stmt::ACopy(_, _, e) => collect_calls_expr(e, calls),
        Stmt::TryCatch { body, catch_body, .. } => {
            for s in body { collect_calls_stmt(s, calls); }
            for s in catch_body { collect_calls_stmt(s, calls); }
        }
        Stmt::SpatScanMerged(_, _, body) => for s in body { collect_calls_stmt(s, calls); },
        Stmt::Return(Some(e)) => collect_calls_expr(e, calls),
        Stmt::At { inner, .. } => collect_calls_stmt(inner, calls),
        _ => {}
    }
}


/// AST-only call graph reachability (used when a legacy cart does not lower
/// to SSA yet).  Roots mirror the checker's FnKind rules: init/start/update/
/// draw (all overloads), scene fns, table entries, signal handlers, math fns.
/// Root function indices derived from the LILA-AST static metadata: init /
/// start / update / draw overloads, scene entries, table entries, signal
/// handlers and math fns.  Aligned with `prog.fns` (and therefore with the
/// pre-checker SSA module function order).
pub fn roots_from_prog(prog: &Program) -> Vec<usize> {
    let mut roots = HashSet::new();
    for f in &prog.fns {
        if f.math || name_is_root(&f.name) {
            roots.insert(f.name.clone());
        }
    }
    for (_, f) in &prog.scene_atoms { roots.insert(f.clone()); }
    for t in &prog.tables {
        for (_, f) in &t.entries { roots.insert(f.clone()); }
    }
    for s in &prog.signals {
        for h in &s.handlers { roots.insert(h.clone()); }
    }
    prog.fns
        .iter()
        .enumerate()
        .filter(|(_, f)| roots.contains(&f.name))
        .map(|(i, _)| i)
        .collect()
}

/// Declared Mosaic primitive kinds from the cart's render manifest.
pub fn render_kinds_from_prog(prog: &Program) -> Vec<String> {
    let mut out = Vec::new();
    for r in &prog.renders {
        for p in &r.prims {
            out.push(p.kind.name().to_string());
        }
    }
    out
}

pub fn ast_reachable_fns(prog: &Program) -> Vec<bool> {
    let n = prog.fns.len();
    let mut keep = vec![false; n];
    let mut roots: HashSet<String> = HashSet::new();
    for f in &prog.fns {
        if f.math || name_is_root(&f.name) {
            roots.insert(f.name.clone());
        }
    }
    for (_, f) in &prog.scene_atoms { roots.insert(f.clone()); }
    for t in &prog.tables {
        for (_, f) in &t.entries { roots.insert(f.clone()); }
    }
    for s in &prog.signals {
        for h in &s.handlers { roots.insert(h.clone()); }
    }
    // fn name -> indices (overloads share a name; all kept conservatively)
    let mut by_name: HashMap<&str, Vec<usize>> = HashMap::new();
    for (i, f) in prog.fns.iter().enumerate() {
        by_name.entry(f.name.as_str()).or_default().push(i);
    }
    let mut q: VecDeque<usize> = VecDeque::new();
    for (name, idxs) in &by_name {
        if roots.contains(*name) {
            for &i in idxs {
                if !keep[i] {
                    keep[i] = true;
                    q.push_back(i);
                }
            }
        }
    }
    if q.is_empty() && n > 0 {
        // A cart with no conventional entry is fully conservative.
        for i in 0..n {
            keep[i] = true;
            q.push_back(i);
        }
    }
    while let Some(fi) = q.pop_front() {
        let mut calls = Vec::new();
        for s in &prog.fns[fi].body {
            collect_calls_stmt(s, &mut calls);
        }
        for c in calls {
            if let Some(idxs) = by_name.get(c.as_str()) {
                for &i in idxs {
                    if !keep[i] {
                        keep[i] = true;
                        q.push_back(i);
                    }
                }
            }
        }
    }
    keep
}

fn collect_assigned_stmt(s: &Stmt, out: &mut HashSet<String>) {
    match s {
        Stmt::Assign(Expr::Ident(n), _, _) | Stmt::Let(n, _) => {
            out.insert(n.clone());
        }
        Stmt::If(_, a, b) => {
            for s in a { collect_assigned_stmt(s, out); }
            for s in b { collect_assigned_stmt(s, out); }
        }
        Stmt::While(_, body) | Stmt::For(_, _, body) | Stmt::State(_, body)
        | Stmt::ForMask(_, _, _, body) => for s in body { collect_assigned_stmt(s, out); },
        Stmt::ForNum(v, _, _, body) => {
            out.insert(v.clone());
            for s in body { collect_assigned_stmt(s, out); }
        }
        Stmt::Switch(_, arms, dflt) => {
            for (_, b) in arms { for s in b { collect_assigned_stmt(s, out); } }
            if let Some(d) = dflt { for s in d { collect_assigned_stmt(s, out); } }
        }
        Stmt::TryCatch { body, catch_var, catch_body } => {
            out.insert(catch_var.clone());
            for s in body { collect_assigned_stmt(s, out); }
            for s in catch_body { collect_assigned_stmt(s, out); }
        }
        Stmt::SpatScanMerged(_, _, body) => for s in body { collect_assigned_stmt(s, out); },
        Stmt::At { inner, .. } => collect_assigned_stmt(inner, out),
        _ => {}
    }
}

fn merge_const_envs(envs: &[&AstEnv], base: &AstEnv) -> HashMap<String, Expr> {
    let mut out = HashMap::new();
    if envs.is_empty() {
        return out;
    }
    for (k, v) in &base.consts {
        let all_same = envs
            .iter()
            .all(|e| e.consts.get(k).map(|x| expr_eq(x, v)).unwrap_or(false));
        if all_same {
            out.insert(k.clone(), v.clone());
        }
    }
    for (k, v) in &envs[0].consts {
        if base.consts.get(k).map(|x| expr_eq(x, v)).unwrap_or(false) {
            continue;
        }
        let all_same = envs
            .iter()
            .all(|e| e.consts.get(k).map(|x| expr_eq(x, v)).unwrap_or(false));
        if all_same {
            out.insert(k.clone(), v.clone());
        }
    }
    out
}

fn expr_eq(a: &Expr, b: &Expr) -> bool {
    match (a, b) {
        (Expr::IntLit(x), Expr::IntLit(y)) => x == y,
        (Expr::FixLit(x), Expr::FixLit(y)) => x == y,
        (Expr::F32Lit(x), Expr::F32Lit(y)) => x == y,
        (Expr::BoolLit(x), Expr::BoolLit(y)) => x == y,
        _ => false,
    }
}

fn fold_block(stmts: &mut Vec<Stmt>, env: &mut AstEnv, report: &mut AstReport) {
    for s in stmts.iter_mut() {
        fold_stmt(s, env, report);
    }
}

fn fold_stmt(s: &mut Stmt, env: &mut AstEnv, report: &mut AstReport) {
    match s {
        Stmt::At { inner, .. } => fold_stmt(inner, env, report),
        Stmt::Let(name, e) => {
            let e2 = fold_expr(e, env, report);
            let f32v = is_f32_expr(&e2, env);
            env.locals.insert(name.clone());
            env.f32s.insert(name.clone(), f32v);
            if env.fold && expr_is_literal(&e2) {
                env.consts.insert(name.clone(), e2.clone());
            } else {
                env.invalidate(name);
            }
            *e = e2;
        }
        Stmt::Assign(lhs, op, rhs) => {
            let rhs2 = fold_expr(rhs, env, report);
            *rhs = rhs2;
            let f32_rhs = is_f32_expr(rhs, env);
            if let Expr::Ident(n) = &*lhs {
                if env.locals.contains(n) {
                    if env.fold && *op == AssignOp::Set && expr_is_literal(rhs) {
                        env.consts.insert(n.clone(), rhs.clone());
                    } else {
                        env.invalidate(n);
                    }
                    if *op == AssignOp::Set {
                        env.f32s.insert(n.clone(), f32_rhs);
                    }
                }
            } else if let Expr::Field(_, _) | Expr::Index(_, _) = &*lhs {
                // lhs expressions are lvalues; don't rewrite
            } else {
                let l2 = fold_expr(lhs, env, report);
                *lhs = l2;
            }
        }
        Stmt::If(cond, then_b, else_b) => {
            let c2 = fold_expr(cond, env, report);
            *cond = c2;
            if let Expr::BoolLit(b) = cond {
                let mut branch_env = env.clone();
                // Fold both branches for their own expression simplifications
                let mut other_env = env.clone();
                let bval = *b;
                if bval {
                    fold_block(then_b, &mut branch_env, report);
                    fold_block(else_b, &mut other_env, report);
                } else {
                    fold_block(else_b, &mut branch_env, report);
                    fold_block(then_b, &mut other_env, report);
                }
                // Only the taken branch's env is live afterwards.
                *env = branch_env;
            } else {
                let mut e_then = env.clone();
                let mut e_else = env.clone();
                fold_block(then_b, &mut e_then, report);
                fold_block(else_b, &mut e_else, report);
                let merged = merge_const_envs(&[&e_then, &e_else], env);
                env.consts = merged;
                // f32 types merge conservatively
                let names: HashSet<String> = e_then.f32s.keys().chain(e_else.f32s.keys()).cloned().collect();
                for n in names {
                    let v = e_then.f32s.get(&n).copied().unwrap_or(false)
                        && e_else.f32s.get(&n).copied().unwrap_or(false);
                    env.f32s.insert(n, v);
                }
            }
        }
        Stmt::While(cond, body) => {
            // Variables assigned in the body are not loop-invariant: even the
            // first evaluation of the condition may happen after a backedge,
            // so their pre-loop constants must not fold the loop condition
            // (e.g. `let more = 1.0f; while (more != 0.0f) { ... more = 0.0f; }`).
            let mut assigned = HashSet::new();
            for st in body.iter() { collect_assigned_stmt(st, &mut assigned); }
            let mut cond_env = env.clone();
            for n in &assigned { cond_env.invalidate(n); }
            *cond = fold_expr(cond, &mut cond_env, report);
            let mut inner = cond_env.clone();
            for n in &assigned { inner.invalidate(n); }
            fold_block(body, &mut inner, report);
            if matches!(cond, Expr::BoolLit(false)) {
                // body never executes; pre-loop constants stay valid
            } else {
                for n in assigned { env.invalidate(&n); }
            }
        }
        Stmt::For(var, _, body) => {
            let mut assigned = HashSet::new();
            assigned.insert(var.clone());
            for st in body.iter() { collect_assigned_stmt(st, &mut assigned); }
            let mut inner = env.clone();
            for n in &assigned { inner.invalidate(n); }
            fold_block(body, &mut inner, report);
            for n in assigned { env.invalidate(&n); }
        }
        Stmt::ForNum(var, a, b, body) => {
            *a = fold_expr(a, env, report);
            *b = fold_expr(b, env, report);
            let mut assigned = HashSet::new();
            assigned.insert(var.clone());
            for st in body.iter() { collect_assigned_stmt(st, &mut assigned); }
            let mut inner = env.clone();
            for n in &assigned { inner.invalidate(n); }
            fold_block(body, &mut inner, report);
            for n in assigned { env.invalidate(&n); }
        }
        Stmt::Switch(scrut, arms, dflt) => {
            *scrut = fold_expr(scrut, env, report);
            let mut assigned = HashSet::new();
            for (_, b) in arms.iter() { for st in b { collect_assigned_stmt(st, &mut assigned); } }
            if let Some(d) = dflt { for st in d { collect_assigned_stmt(st, &mut assigned); } }
            let mut arm_envs = Vec::new();
            for (_, b) in arms.iter_mut() {
                let mut e = env.clone();
                for n in &assigned { e.invalidate(n); }
                fold_block(b, &mut e, report);
                arm_envs.push(e);
            }
            if let Some(d) = dflt {
                let mut e = env.clone();
                for n in &assigned { e.invalidate(n); }
                fold_block(d, &mut e, report);
                arm_envs.push(e);
            } else {
                let mut e = env.clone();
                for n in &assigned { e.invalidate(n); }
                arm_envs.push(e);
            }
            if !assigned.is_empty() {
                let refs: Vec<&AstEnv> = arm_envs.iter().collect();
                let mut base = env.clone();
                for n in &assigned { base.consts.remove(n); }
                env.consts = merge_const_envs(&refs, &base);
            }
        }
        Stmt::TryCatch { body, catch_var, catch_body } => {
            let mut assigned = HashSet::new();
            for st in body.iter() { collect_assigned_stmt(st, &mut assigned); }
            for st in catch_body.iter() { collect_assigned_stmt(st, &mut assigned); }
            let mut e1 = env.clone();
            let mut e2 = env.clone();
            for n in &assigned { e1.invalidate(n); e2.invalidate(n); }
            e2.invalidate(catch_var);
            fold_block(body, &mut e1, report);
            fold_block(catch_body, &mut e2, report);
            env.consts = merge_const_envs(&[&e1, &e2], env);
        }
        Stmt::State(_, body) | Stmt::ForMask(_, _, _, body) | Stmt::SpatScanMerged(_, _, body) => {
            let mut assigned = HashSet::new();
            for st in body.iter() { collect_assigned_stmt(st, &mut assigned); }
            let mut inner = env.clone();
            for n in &assigned { inner.invalidate(n); }
            fold_block(body, &mut inner, report);
            for n in assigned { env.invalidate(&n); }
        }
        Stmt::Return(Some(e)) | Stmt::Kill(e) | Stmt::LightRadius(e) | Stmt::ShadowPcss(e)
        | Stmt::ShadowCasters(e) | Stmt::AudioStop(e) | Stmt::AudioMix(e) | Stmt::StrClear(e)
        | Stmt::PoolRemove(e) | Stmt::Wait(e) | Stmt::Throw(e) | Stmt::AShuf(_, e)
        | Stmt::AFill(_, e) | Stmt::QPush(_, e) | Stmt::SPush(_, e) | Stmt::MapDel(_, e)
        | Stmt::ACopy(_, _, e) => *e = fold_expr(e, env, report),
        Stmt::Spawn(_, fields) | Stmt::PoolPush(_, fields) => {
            for (_, e) in fields.iter_mut() { *e = fold_expr(e, env, report); }
        }
        Stmt::Cam3(a, b, c, d, e) => {
            for x in [a, b, c, d, e] { *x = fold_expr(x, env, report); }
        }
        Stmt::Draw(_, a, b, c, d, e) => {
            for x in [a, b, c, d, e] { *x = fold_expr(x, env, report); }
        }
        Stmt::DrawText(_, a, b, c) => {
            for x in [a, b, c] { *x = fold_expr(x, env, report); }
        }
        Stmt::DrawNum(a, b, c, d) | Stmt::DrawNumZ(a, _, b, c, d) => {
            for x in [a, b, c, d] { *x = fold_expr(x, env, report); }
        }
        Stmt::Draw3d { n, x, y, z, yaw, rgba, .. } => {
            for e in [n, x, y, z, yaw, rgba] { *e = fold_expr(e, env, report); }
        }
        Stmt::DrawQ { x, y, z, r, tok, rgba, obox, emitter, .. } => {
            for e in [x, y, z, r, tok, rgba] { *e = fold_expr(e, env, report); }
            if let Some(o) = obox {
                for e in [&mut o.hx, &mut o.hy, &mut o.hz, &mut o.rx, &mut o.ry, &mut o.rz] { *e = fold_expr(e, env, report); }
            }
            if let Some(em) = emitter {
                for e in [&mut em.x, &mut em.y, &mut em.dir, &mut em.spread, &mut em.speed, &mut em.rate, &mut em.life, &mut em.size0, &mut em.size1, &mut em.col0, &mut em.col1, &mut em.grav, &mut em.max] { *e = fold_expr(e, env, report); }
            }
        }
        Stmt::Draw3DI { nv, ni, x, y, z, yaw, rgba, .. } => {
            for e in [nv, ni, x, y, z, yaw, rgba] { *e = fold_expr(e, env, report); }
        }
        Stmt::Draw3DIT { nv, ni, x, y, z, yaw, tex, rgba, .. } => {
            for e in [nv, ni, x, y, z, yaw, tex, rgba] { *e = fold_expr(e, env, report); }
        }
        Stmt::QuatAA { off, ax, ay, az, ang, .. } => {
            for e in [off, ax, ay, az, ang] { *e = fold_expr(e, env, report); }
        }
        Stmt::QMul { doff, aoff, boff, .. } => {
            for e in [doff, aoff, boff] { *e = fold_expr(e, env, report); }
        }
        Stmt::RotorMul { doff, aoff, boff, .. } => {
            for e in [doff, aoff, boff] { *e = fold_expr(e, env, report); }
        }
        Stmt::RotorPt { doff, qoff, x, y, z, .. } | Stmt::RotorNrm { doff, qoff, x, y, z, .. } => {
            for e in [doff, qoff, x, y, z] { *e = fold_expr(e, env, report); }
        }
        Stmt::PhysAddBox { cx, cy, cz, hx, hy, hz, qoff, .. } => {
            for e in [cx, cy, cz, hx, hy, hz, qoff] { *e = fold_expr(e, env, report); }
        }
        Stmt::PhysAddSphere { cx, cy, cz, r } => {
            for e in [cx, cy, cz, r] { *e = fold_expr(e, env, report); }
        }
        Stmt::PhysAddCapsule { ax, ay, az, bx, by, bz, r } => {
            for e in [ax, ay, az, bx, by, bz, r] { *e = fold_expr(e, env, report); }
        }
        Stmt::PhysHit { out: _, off, index } => {
            *off = fold_expr(off, env, report);
            *index = fold_expr(index, env, report);
        }
        Stmt::PhysRayHit { off, .. } | Stmt::PhysGetBodyPos { off, .. }
        | Stmt::PhysGetBodyVel { off, .. } | Stmt::PhysGetBodyAngVel { off, .. }
        | Stmt::PhysGetBodyRot { off, .. } => *off = fold_expr(off, env, report),
        Stmt::PhysGravity { x, y, z } => {
            for e in [x, y, z] { *e = fold_expr(e, env, report); }
        }
        Stmt::PhysSetBodyVel { id, vx, vy, vz } => {
            for e in [id, vx, vy, vz] { *e = fold_expr(e, env, report); }
        }
        Stmt::PhysSetBodyAngVel { id, wx, wy, wz } => {
            for e in [id, wx, wy, wz] { *e = fold_expr(e, env, report); }
        }
        Stmt::PhysApplyImpulse { id, ix, iy, iz, px, py, pz } => {
            for e in [id, ix, iy, iz, px, py, pz] { *e = fold_expr(e, env, report); }
        }
        Stmt::PhysApplyTorqueImpulse { id, tx, ty, tz } => {
            for e in [id, tx, ty, tz] { *e = fold_expr(e, env, report); }
        }
        Stmt::PhysSetSolver { iterations, slop, threshold } => {
            for e in [iterations, slop, threshold] { *e = fold_expr(e, env, report); }
        }
        Stmt::TexSet { tile, off, w, h, .. } => {
            for e in [tile, off, w, h] { *e = fold_expr(e, env, report); }
        }
        Stmt::MeshTile { tile, repeat, filter, .. } => {
            *tile = fold_expr(tile, env, report);
            *repeat = fold_expr(repeat, env, report);
            if let Some(f) = filter { *f = fold_expr(f, env, report); }
        }
        Stmt::M4QT { moff, qoff, tx, ty, tz, .. } => {
            for e in [moff, qoff, tx, ty, tz] { *e = fold_expr(e, env, report); }
        }
        Stmt::M4Mul { doff, aoff, boff, .. } => {
            for e in [doff, aoff, boff] { *e = fold_expr(e, env, report); }
        }
        Stmt::SkinV { voff, moff, x, y, z, .. } => {
            for e in [voff, moff, x, y, z] { *e = fold_expr(e, env, report); }
        }
        Stmt::M4Look { moff, ex, ey, ez, tx, ty, tz, .. } => {
            for e in [moff, ex, ey, ez, tx, ty, tz] { *e = fold_expr(e, env, report); }
        }
        Stmt::Camera(a, b) | Stmt::Save(a, b) | Stmt::AudioGain(a, b) | Stmt::MapPut(_, a, b) => {
            *a = fold_expr(a, env, report);
            *b = fold_expr(b, env, report);
        }
        Stmt::CallTable(_, a, _) => **a = fold_expr(a, env, report),
        Stmt::AudioListener(v) | Stmt::CallStmt(_, v) => {
            for e in v.iter_mut() { *e = fold_expr(e, env, report); }
        }
        Stmt::AudioLoad { id, off, len, rate, .. } => {
            for e in [id, off, len, rate] { *e = fold_expr(e, env, report); }
        }
        Stmt::StrSet(a, src) | Stmt::StrAppend(a, src) => {
            *a = fold_expr(a, env, report);
            if let ast::StrSource::Arr(_, e1, e2) = src {
                *e1 = fold_expr(e1, env, report);
                *e2 = fold_expr(e2, env, report);
            }
        }
        Stmt::StrInt(a, b, c, d) => {
            for e in [a, b, c, d] { *e = fold_expr(e, env, report); }
        }
        Stmt::Return(None) | Stmt::Break | Stmt::Continue | Stmt::Sfx(_) | Stmt::Music(_)
        | Stmt::StopMusic | Stmt::Shake(_) | Stmt::MusicVol(_) | Stmt::Goto(_)
        | Stmt::AudioReset | Stmt::PhysReset | Stmt::FsmStep(_) | Stmt::Emit(_)
        | Stmt::GotoState(_) | Stmt::SpatScan(..) | Stmt::PSort(..) => {}
    }
}

fn f32_decls_from_prog(prog: &Program) -> (HashSet<String>, HashMap<String, HashMap<String, bool>>) {
    let mut globals = HashSet::new();
    for g in &prog.globals {
        if g.ty == Ty::F32 {
            globals.insert(g.name.clone());
        }
    }
    let mut ent_fields: HashMap<String, HashMap<String, bool>> = HashMap::new();
    for e in &prog.entities {
        let mut m = HashMap::new();
        for f in &e.fields {
            m.insert(f.name.clone(), f.ty == Ty::F32);
        }
        ent_fields.insert(e.name.clone(), m);
    }
    (globals, ent_fields)
}

fn seed_fn_env(f: &ast::FnDecl, globals: &HashSet<String>, ent_fields: &HashMap<String, HashMap<String, bool>>, prog: &Program, flags: Flags) -> AstEnv {
    let mut env = AstEnv { fold: flags.fold, fma: flags.fma, ..AstEnv::default() };
    for g in globals {
        env.f32s.insert(g.clone(), true);
    }
    // entity-typed params: track field f32 status by recording field lookups
    // as f32s under a synthetic dotted key is not used; keep a side map on the
    // env via closures instead: reserve `Field` check using this map.
    let _ = (ent_fields, prog);
    for (pn, pt) in &f.params {
        env.locals.insert(pn.clone());
        env.f32s.insert(pn.clone(), *pt == Ty::F32);
    }
    env
}

/// Run the AST mirror on one function.  `extra_f32` is a map from parameter/
/// variable name to its syntactic type; entity field checks are handled by a
/// small recursive pass on the function's typed params.
fn fold_fn_ast(f: &mut ast::FnDecl, prog: &Program, report: &mut AstReport, flags: Flags) {
    let (globals, ent_fields) = f32_decls_from_prog(prog);
    let mut env = seed_fn_env(f, &globals, &ent_fields, prog, flags);
    // Rebuild `is_f32_expr` field checks are done weakly (Ident maps + F32Lit);
    // for entity dotted parameters, insert their field booleans under names
    // like "e.x" so `Field(Ident(e), x)` can see them.
    let param_entities: HashMap<String, String> = f
        .params
        .iter()
        .filter_map(|(n, t)| match t {
            Ty::Entity(en) => Some((n.clone(), en.clone())),
            _ => None,
        })
        .collect();
    // wrap: use a tiny helper that folds Field by looking up field f32 status
    // via a pre-pass string rewrite? Instead fold expression with env extended
    // per Field is complex; we record `e.x` keys and teach a local version of
    // is_f32_expr via env.f32s lookup on dotted key in fold_ast functions.
    // The common probes use scalar F32 params/globals, so the typed field path
    // is only used by helper `is_f32_expr_field` below.
    let mut env_full = env.clone();
    for (vn, en) in &param_entities {
        if let Some(fields) = ent_fields.get(en) {
            for (fnm, &is_f32) in fields {
                env_full.f32s.insert(format!("{}.{}", vn, fnm), is_f32);
            }
        }
    }
    // Teach fold_expr via a small shim: we cannot change is_f32_expr's
    // signature; instead use env_full for locals/params and patch `is_f32_expr`
    // to consult dotted field keys when called from Field?  We handle it by
    // adding the dotted keys and accepting that `Field` folding still works
    // for the literal paths; the f32-contraction probe uses scalars.
    env = env_full;
    let mut body = std::mem::take(&mut f.body);
    fold_block(&mut body, &mut env, report);
    f.body = body;
}

/// Optimize the AST side.  When `keep_indices` is supplied (from the SSA DFE
/// pass) the program's function list is filtered to those input indices;
/// otherwise reachability is computed directly on the AST.
pub fn optimize_ast(prog: &mut Program, keep_indices: Option<&[usize]>, flags: Flags) -> AstReport {
    let mut report = AstReport { fns_before: prog.fns.len(), ..Default::default() };
    if flags.dfe {
        if let Some(keep) = keep_indices {
            let keep_set: HashSet<usize> = keep.iter().copied().collect();
            prog.fns = std::mem::take(&mut prog.fns)
                .into_iter()
                .enumerate()
                .filter(|(i, _)| keep_set.contains(i))
                .map(|(_, f)| f)
                .collect();
        } else {
            let keep = ast_reachable_fns(prog);
            prog.fns = std::mem::take(&mut prog.fns)
                .into_iter()
                .enumerate()
                .filter(|(i, _)| keep[*i])
                .map(|(_, f)| f)
                .collect();
        }
    }
    report.fns_after = prog.fns.len();
    report.dead_fns_removed = report.fns_before - report.fns_after;
    if flags.fold || flags.fma {
        let mut idx = 0;
        while idx < prog.fns.len() {
            // split borrow: take the decl out, fold with &prog's type maps
            let mut f = prog.fns[idx].clone();
            let mut r = AstReport::default();
            let mut fold_report = AstReport::default();
            if flags.fold || flags.fma {
                fold_fn_ast_masked(&mut f, prog, &mut fold_report, flags);
            }
            r.folds += fold_report.folds;
            r.propagated += fold_report.propagated;
            r.fma_contracted += fold_report.fma_contracted;
            r.fma_skipped += fold_report.fma_skipped;
            prog.fns[idx] = f;
            report.folds += r.folds;
            report.propagated += r.propagated;
            report.fma_contracted += r.fma_contracted;
            report.fma_skipped += r.fma_skipped;
            idx += 1;
        }
    }
    report
}

fn fold_fn_ast_masked(f: &mut ast::FnDecl, prog: &Program, report: &mut AstReport, flags: Flags) {
    fold_fn_ast(f, prog, report, flags);
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn dynamic_fma_rules_are_conservative() {
        assert!(dynamic_fma_sound(None, None, Some(0)));
        assert!(dynamic_fma_sound(Some(0x3F80_0000), None, None));
        assert!(dynamic_fma_sound(None, Some(0xBF80_0000), None));
        assert!(dynamic_fma_sound(Some(0), None, None));
        assert!(!dynamic_fma_sound(None, None, None));
        // 1.5 * x + c is not exact for every input
        assert!(!dynamic_fma_sound(Some(0x3FC0_0000), None, None));
    }

    #[test]
    fn f32_fold_guard_rejects_negative_zero_and_nan() {
        assert!(f32_const(-0.0).is_none());
        assert!(f32_const(f32::NAN).is_none());
        assert!(f32_const(1.5).is_some());
    }
}
