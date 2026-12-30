//! LILA codegen: typed AST -> instruction stream.
//! Types are computed via the checker's typing rules (expr_type) so codegen
//! and the checker can never disagree.

use crate::ast::*;

/// v92 6.5: pseudo-tf that marks the synthetic parent cell in a spawn tf
/// list. Never a real field: both the loader walk and the VM treat it as
/// ONE cell, so b stays the true cell count.
pub const PARENT_TF: u16 = 0x3FFF;
/// v92 6.11 UI pseudo-tfs (never real fields; one cell each).
pub const UI_VBOX_TF: u16 = 0x3FFE;
pub const UI_HBOX_TF: u16 = 0x3FFD;
pub const UI_ANCHOR_TF: u16 = 0x3FFC;
pub const UI_MARGIN_TF: u16 = 0x3FFB;
pub const UI_W_TF: u16 = 0x3FFA;
pub const UI_H_TF: u16 = 0x3FF9;
pub const UI_BAR_TF: u16 = 0x3FF8;
pub const UI_LABEL_TF: u16 = 0x3FF7;
pub const SOLID_TF: u16 = 0x3FF6;
pub const SLIDE_TF: u16 = 0x3FF5;
pub const SLOPE_TF: u16 = 0x3FF4;
pub const SLOPE_LIMIT_TF: u16 = 0x3FF3;
pub const RAY_TFS: [u16; 5] = [0x3FF2, 0x3FF1, 0x3FF0, 0x3FEF, 0x3FEE];
pub const AREA_W_TF: u16 = 0x3FED; // dedicated cell (v92 6.22)
pub const AREA_H_TF: u16 = 0x3FEC; // dedicated cell
pub const ON_ENTER_TF: u16 = 0x3FEB; // dedicated cell
pub const ON_LEAVE_TF: u16 = 0x3FEA; // dedicated cell
pub const GRAVITY_TF: u16 = 0x3FE9; // dedicated cell (fixed px/frame^2)
pub const UI_LABEL_STR_TF: u16 = 0x3FE8; // Slice C1: dynamic label string id
pub const UI_LABEL_KERN_TF: u16 = 0x3FE7; // Slice C2: kerning flag
pub const UI_LABEL_SCALE_TF: u16 = 0x3FE6; // Slice C2: Q24.8 scale
pub const UI_LABEL_SCREEN_TF: u16 = 0x3FE5; // Slice C2: screen-space flag
pub const UI_CONTROL_TF: u16 = 0x3FE4; // Slice 2b: control kind (1..6)
pub const UI_CTL_ID_TF: u16 = 0x3FE3; // Slice 2b: stable control id

/// v92 6.12: same nine names as checker::stmt::anchor_index.
fn anchor_idx(n: &str) -> Option<i32> {
    match n {
        "top_left" => Some(0), "top_center" => Some(1), "top_right" => Some(2),
        "mid_left" => Some(3), "center" => Some(4), "mid_right" => Some(5),
        "bottom_left" => Some(6), "bottom_center" => Some(7), "bottom_right" => Some(8),
        _ => None,
    }
}
use crate::checker::{Ctx, CtxRefs, FnInfo, FnKind, VT, GLOBAL_ENT};
use std::collections::HashMap;

// ---- opcodes (must match the Zig VM) ----
// v81 TABLE-DRIVEN SYNTHESIS (docs/OPT_RENDER.md section 13): the wire
// vocabulary is GENERATED from spec/render_spec.toml into gen_opcodes.rs
// (the OP_* constants, sig()'s operand forms, opname()'s disasm
// mnemonics) and glob-re-exported here — every codegen::OP_* /
// codegen::sig / codegen::OpK path keeps compiling unchanged. The
// manifest is the one source of truth; gen_spec_gates pins every
// constant against the spec (the drift alarm), and core.zig's own OP_*
// table is cross-pinned from the Zig side. The emit arms below stay
// handwritten (R4: the semantics, not the vocabulary).
pub use crate::gen_opcodes::*;

// F1/F2 — 0xFE11 MATH_EXT sub-opcode ids are spec-generated now
// ([[math_ext]] in spec/render_spec.toml -> gen_opcodes::MATH_*).

#[derive(Debug, Clone)]
pub struct Instr {
    pub op: u16,
    pub a: i32,
    pub b: i32,
    pub c: i32,
    pub extra: Vec<u16>, // SPAWN tf list
}

impl Instr {
    fn new(op: u16) -> Instr { Instr { op, a: 0, b: 0, c: 0, extra: Vec::new() } }
    fn a(op: u16, a: i32) -> Instr { Instr { op, a, b: 0, c: 0, extra: Vec::new() } }
    fn ab(op: u16, a: i32, b: i32) -> Instr { Instr { op, a, b, c: 0, extra: Vec::new() } }
    fn abc(op: u16, a: i32, b: i32, c: i32) -> Instr { Instr { op, a, b, c, extra: Vec::new() } }
}

pub struct FnCode {
    pub kind: FnKind,
    pub entity: u8,      // 0xFF none
    pub nparams: u8,
    pub nlocals: u8,     // total slots incl params
    pub start: u32,      // instr index into global stream
    pub len: u32,
}

pub struct Code {
    pub instrs: Vec<Instr>,
    pub pool: Vec<i32>,
    pub fns: Vec<FnCode>,
}

struct Gen<'a> {
    ctx: &'a Ctx,
    cur_max_locals: usize,
    tf: HashMap<(u8, String), usize>,
    gidx: HashMap<String, usize>,
    eidx: HashMap<String, usize>,
    fidx: HashMap<String, usize>,
    /// index of the fn currently being emitted (vec4fixed return slot lookup).
    cur_fi: usize,
    arrs: HashMap<(u8, String), usize>,
    /// v20 POOLS: pool name -> pool id (the registry order).
    pidx: HashMap<String, usize>,
    /// v21 DICTS: dict name -> dict id.
    didx: HashMap<String, usize>,
    instrs: Vec<Instr>,
    pool: Vec<i32>,
    pool_map: HashMap<i32, u16>,
    /// mask local name -> 32-lane window base (v9 multi-window Galois)
    mask_base: HashMap<String, i32>,
}

struct Env {
    locals: Vec<(String, VT)>,
    /// v17: stack of enclosing loops for break/continue binding. Each entry
    /// collects the jump sites to patch once the loop's exit/continue target
    /// is known, plus whether leaving needs an ITER_POP (entity for-loops
    /// keep an iterator on the VM's iterator stack).
    loops: Vec<LoopCtx>,
    /// fresh-name source for compiler temporaries ('#' can't appear in user
    /// identifiers, so these can never collide)
    temp_n: u32,
    /// v23.1: number of OP_TRY handlers currently registered lexically
    /// around the emission point. break/continue must emit one OP_TRY_END
    /// per try they unwind past, or the VM's handler stack would keep a
    /// stale entry pointing into an abandoned region.
    try_depth: usize,
}

#[derive(Default)]
struct LoopCtx {
    /// jump indices awaiting the loop-exit address (break)
    break_jumps: Vec<usize>,
    /// jump indices awaiting the continue-target address
    continue_jumps: Vec<usize>,
    /// entity for-loops must pop their iterator when breaking out
    break_pops_iter: bool,
    /// v23.1: try-depth when the loop was entered (break/continue unwind
    /// handlers down to THIS level)
    try_depth: usize,
}

pub fn gen(ctx: &Ctx) -> Result<Code, String> {
    let mut tf = HashMap::new();
    for (i, t) in ctx.typed_fields.iter().enumerate() {
        let fname = if t.ent == GLOBAL_ENT {
            ctx.globals[t.field as usize].name.clone()
        } else {
            ctx.entities[t.ent as usize].fields[t.field as usize].name.clone()
        };
        tf.insert((t.ent, fname), i);
    }
    let gidx: HashMap<String, usize> = ctx.globals.iter().enumerate()
        .map(|(i, g)| (g.name.clone(), i)).collect();
    let eidx: HashMap<String, usize> = ctx.entities.iter().enumerate()
        .map(|(i, e)| (e.name.clone(), i)).collect();
    let fidx: HashMap<String, usize> = ctx.fns.iter().enumerate()
        .map(|(i, f)| (f.name.clone(), i)).collect();
    let arrs: HashMap<(u8, String), usize> = ctx.arrays.iter().enumerate()
        .map(|(i, a)| ((a.ent, a.name.clone()), i)).collect();
    let pidx: HashMap<String, usize> = ctx.pools.iter().enumerate()
        .map(|(i, p)| (p.name.clone(), i)).collect();
    let didx: HashMap<String, usize> = ctx.dicts.iter().enumerate()
        .map(|(i, d)| (d.name.clone(), i)).collect();

    let mut g = Gen { ctx, tf, gidx, eidx, fidx, cur_fi: 0, arrs, pidx, didx, instrs: Vec::new(), pool: Vec::new(), pool_map: HashMap::new(), cur_max_locals: 0, mask_base: HashMap::new() };

    // refs for typing (reuse checker typing rules)
    let refs = ctx.refs();

    let mut fns_meta = Vec::new();
    for (fi, f) in ctx.fns.iter().enumerate() {
        g.cur_fi = fi;
        let start = g.instrs.len() as u32;
        // F4 ABI v3: an f64/i64/u64 param is ONE 64-bit slot; a dd param is
        // TWO wide slots (hi then lo). callFn copies the caller's cells in
        // order, so the slot layout matches the push order.
        let mut param_slots: Vec<(String, VT)> = Vec::with_capacity(f.params.len() * 2);
        let mut cell_off: usize = 0;
        for (pn, pvt) in &f.params {
            param_slots.push((pn.clone(), *pvt));
            if *pvt == VT::DD {
                param_slots.push((format!("#dd1_{}", pn), VT::Int));
                cell_off += 2;
            } else {
                cell_off += 1;
            }
        }
        g.cur_max_locals = cell_off;
        let mut env = Env { locals: param_slots, loops: Vec::new(), temp_n: 0, try_depth: 0 };
        g.gen_block(&f.body, &mut env, f, &refs)?;
        // v17 RETURN VALUES: falling off the end of a VALUED fn returns 0
        // (the language's forgiving-arithmetic style; `return;` does too).
        // Void fns keep the plain implicit RET — byte-identical to v16.
        if f.ret.is_some() {
            // F4 ABI v3: the wide ret register holds one 64-bit cell, so +0.0
            // (f64) / 0 (i64/u64) is just the 0 literal. vec4fixed still uses
            // its hidden __ret128 slot.
            if f.ret == Some(VT::Vec4Fixed) {
                g.emit_vec4_ret_zero();
            }
            if f.ret == Some(VT::DD) {
                g.instrs.push(Instr::a(OP_PUSH_S8, 0));
                g.instrs.push(Instr::a(OP_PUSH_S8, 0));
                g.instrs.push(Instr::new(OP_RET_DD));
            } else {
                g.instrs.push(Instr::a(OP_PUSH_S8, 0));
                g.instrs.push(Instr::new(OP_RET_V));
            }
        } else {
            g.instrs.push(Instr::new(OP_RET));
        }
        // v12 LOUD LIMIT: the VM frame holds MAX_LOCALS slots. Codegen used
        // to silently drop stores past the limit (reads returned 0) — a
        // miscompile that hangs loops. Reject at build time instead.
        // v67: the frame limit is 32 LOCAL slots; LIFTS beyond that spill
        // to page-0 soup cells instead of failing the build (the cart's
        // deep draw chains need 40+).
        if g.cur_max_locals > 32 {
            return Err(format!(
                "fn '{}' needs {} local slots but the engine frame holds 32 (split the fn or shrink its scope)",
                f.name, g.cur_max_locals
            ));
        }
        fns_meta.push(FnCode {
            kind: f.kind,
            entity: f.entity.map(|e| e as u8).unwrap_or(0xFF),
            nparams: f.params.len() as u8,
            nlocals: g.cur_max_locals as u8,
            start,
            len: (g.instrs.len() as u32) - start,
        });
    }

    let mut code = Code { instrs: g.instrs, pool: g.pool, fns: fns_meta };
    // v23.2: reachability DCE — unreachable tails (code after `return`,
    // abandoned loop scaffolding) never reach the cartridge.
    dce(&mut code);
    Ok(code)
}



impl<'a> Gen<'a> {
    fn pool_idx(&mut self, v: i32) -> u16 {
        if let Some(&i) = self.pool_map.get(&v) { return i; }
        let i = self.pool.len() as u16;
        self.pool.push(v);
        self.pool_map.insert(v, i);
        i
    }

    /// rotor_pt / rotor_nrm: pushes d,doff,q,qoff,x,y,z (the same stack
    /// shape both ops declare) and emits the one op.
    fn gen_rotor_apply(&mut self, d: &str, doff: &crate::ast::Expr, q: &str, qoff: &crate::ast::Expr,
                       x: &crate::ast::Expr, y: &crate::ast::Expr, z: &crate::ast::Expr,
                       op: u16, what: &str, env: &mut crate::codegen::Env, f: &FnInfo,
                       refs: &crate::checker::CtxRefs) -> Result<(), String> {
        let did = *self.arrs.get(&(GLOBAL_ENT, d.to_string()))
            .ok_or_else(|| crate::diag::internal(&format!("{} array {} missing", what, d)))?;
        let qid = *self.arrs.get(&(GLOBAL_ENT, q.to_string()))
            .ok_or_else(|| crate::diag::internal(&format!("{} array {} missing", what, q)))?;
        self.push_const(did as i32);
        self.gen_expr(doff, env, f, refs)?;
        self.push_const(qid as i32);
        self.gen_expr(qoff, env, f, refs)?;
        self.gen_num_fixed(x, env, f, refs)?;
        self.gen_num_fixed(y, env, f, refs)?;
        self.gen_num_fixed(z, env, f, refs)?;
        self.instrs.push(Instr::new(op));
        Ok(())
    }

    fn push_const(&mut self, v: i32) {
        if (-128..=127).contains(&v) {
            self.instrs.push(Instr::a(OP_PUSH_S8, v));
        } else {
            let pi = self.pool_idx(v);
            self.instrs.push(Instr::a(OP_PUSH_POOL, pi as i32));
        }
    }

    /// F4: push ONE 64-bit cell. PUSH64 reads two adjacent pool u32 words
    /// (lo first, hi second). Existing identical pairs are reused.
    fn push_const64(&mut self, bits: u64) {
        let lo = (bits & 0xFFFF_FFFF) as u32 as i32;
        let hi = ((bits >> 32) & 0xFFFF_FFFF) as u32 as i32;
        let mut i = 0usize;
        let pi = loop {
            if i + 1 >= self.pool.len() { break None; }
            if self.pool[i] == lo && self.pool[i + 1] == hi { break Some(i as u16); }
            i += 1;
        };
        let pi = match pi {
            Some(p) => p,
            None => {
                let p = self.pool.len() as u16;
                self.pool.push(lo);
                self.pool.push(hi);
                p
            }
        };
        self.instrs.push(Instr::a(OP_PUSH64, pi as i32));
    }

    fn tf_of(&self, ent: u8, name: &str) -> Result<usize, String> {
        self.tf.get(&(ent, name.to_string())).copied()
            .ok_or_else(|| crate::diag::internal(&format!("no typed field {}.{}", ent, name)))
    }

    /// v20 POOLS: the GLOBAL pfield id (pool_idx * 16 + field_idx) for a
    /// pool field reference. The checker proved it exists; this is the
    /// codegen-side lookup in registry order.
    fn pf_of(&self, pi: usize, fname: &str) -> Result<u16, String> {
        let p = self.ctx.pools.get(pi)
            .ok_or_else(|| crate::diag::internal("bad pool id"))?;
        let fi = p.fields.iter().position(|f| f.name == fname)
            .ok_or_else(|| crate::diag::internal(&format!("pool {} has no field {}", p.name, fname)))?;
        Ok(((pi * 16) + fi) as u16)
    }

    fn dom_pos(&self, dom: &[u16], atom: u16, what: &str) -> Result<u16, String> {
        dom.iter().position(|&x| x == atom)
            .map(|p| p as u16)
            .ok_or_else(|| crate::diag::internal(&format!("atom {} not in {} domain", atom, what)))
    }

    fn gen_block(&mut self, stmts: &[Stmt], env: &mut Env, f: &FnInfo, refs: &CtxRefs) -> Result<(), String> {
        // v23.1: STATEMENT-LEVEL TEMP RECYCLING (see the pop below). The
        // floor is this block's entry depth: temps allocated by an OUTER
        // statement that is still being emitted (a switch scrutinee read
        // inside its own arms, a loop's bounds temps) are protected — only
        // temps this block itself created become recyclable.
        let temp_floor = env.locals.len();
        for s in stmts {
            // v23.2 SPANS: publish the statement position for codegen errors
            // (locals-limit, arity-on-call-lowering, ...) exactly like the
            // checker does.
            match s {
                Stmt::At { line, col, .. } => crate::diag::set_pos(*line, *col),
                _ => crate::diag::set_pos(f.line, 0),
            }
            self.gen_stmt(s, env, f, refs)?;
            // Temps ('#' names) are stack-disciplined: their slots are dead
            // once the statement's code is emitted, so trailing temps pop
            // here and the slots are reused by the next statement.
            // smoothstep alone consumed six slots before this; a fn mixing
            // a few Mathf builtins blew the 32-local frame with a confusing
            // error. Slots are only ever popped from the END, so
            // already-emitted slot indices stay valid. Wide scalar locals and
            // dd's #dd slot stay live across statements.
            while env.locals.len() > temp_floor {
                let (name, vt) = env.locals.last().unwrap();
                if name.starts_with("#dd") || name.starts_with("#lp")
                    || matches!(vt, VT::F64 | VT::I64 | VT::U64) || !name.starts_with('#') {
                    break;
                }
                env.locals.pop();
            }
        }
        Ok(())
    }

    fn gen_stmt(&mut self, s: &Stmt, env: &mut Env, f: &FnInfo, refs: &CtxRefs) -> Result<(), String> {
        match s {
            // v23.2 SPANS: positional wrapper — recurse (position already set).
            Stmt::At { inner, .. } => self.gen_stmt(inner, env, f, refs),
            Stmt::Let(name, e) => {
                let vt = self.gen_expr(e, env, f, refs)?;
                // remember the window base of a Galois mask let so the
                // matching ForMask can carry it into the loop opcode
                if let Expr::Intrin(crate::ast::INTR_COLL_MASK, _, _, consts) = e {
                    self.mask_base.insert(name.clone(), consts.get(2).copied().unwrap_or(0));
                }
                let existing = env.locals.iter().rposition(|(n, _)| n == name);
                // v23.1: f64 locals occupy TWO slots. A let that rebinds a
                // non-f64 local AS f64 would need two ADJACENT slots it does
                // not have — loud gate (redeclaring under a fresh name works).
                // v54: the same law for the 64-bit integers.
                if matches!(vt, VT::F64 | VT::I64 | VT::U64 | VT::DD) {
                    if let Some(s) = existing {
                        if !matches!(env.locals[s].1, VT::F64 | VT::I64 | VT::U64 | VT::DD) || (vt == VT::DD) != (env.locals[s].1 == VT::DD) {
                            return Err(format!("cannot rebind local '{}' from {} to {:?} in place (a wide scalar needs one slot; dd needs two) — use a fresh name", name,
                                if env.locals[s].1 == VT::Fixed { "fixed" } else { "int/other" }, vt));
                        }
                    }
                }
                match vt {
                    VT::DD => {
                        let slot = match existing {
                            Some(s) => s,
                            None => {
                                let s = env.locals.len();
                                env.locals.push((name.clone(), VT::DD));
                                env.locals.push((format!("#dd1_{}", name), VT::Int));
                                s
                            }
                        };
                        // stack: hi then lo (top) -> store lo first, then hi
                        self.instrs.push(Instr::a(OP_ST_LOCAL, (slot + 1) as i32));
                        self.instrs.push(Instr::a(OP_ST_LOCAL, slot as i32));
                    }
                    VT::F64 | VT::I64 | VT::U64 => {
                        let slot = match existing {
                            Some(s) => s,
                            None => {
                                let s = env.locals.len();
                                env.locals.push((name.clone(), vt));
                                s
                            }
                        };
                        // F4: one wide cell -> one ST_LOCAL
                        self.instrs.push(Instr::a(OP_ST_LOCAL, slot as i32));
                    }
                    _ => {
                        let slot = match existing {
                            Some(s) => s,
                            None => env.locals.len(),
                        };
                        self.instrs.push(Instr::a(OP_ST_LOCAL, slot as i32));
                        env_set(env, name, vt);
                    }
                }
                if env.locals.len() > self.cur_max_locals {
                    self.cur_max_locals = env.locals.len();
                }
                Ok(())
            }
            Stmt::Assign(target, op, val) => {
                self.gen_assign(target, *op, val, env, f, refs)
            }
            Stmt::If(cond, then_b, else_b) => {
                let cvt = self.gen_expr(cond, env, f, refs)?;
                debug_assert_eq!(cvt, VT::Bool);
                let jz = self.instrs.len();
                self.instrs.push(Instr::a(OP_JZ, 0)); // patch target
                self.gen_block(then_b, env, f, refs)?;
                let jend: Option<usize> = if !else_b.is_empty() {
                    let j = self.instrs.len();
                    self.instrs.push(Instr::a(OP_JMP, 0));
                    Some(j)
                } else { None };
                // else starts here
                let else_start = self.instrs.len();
                self.instrs[jz].a = else_start as i32; // rel computed at pack time from indices
                if !else_b.is_empty() {
                    self.gen_block(else_b, env, f, refs)?;
                    let end = self.instrs.len();
                    self.instrs[jend.unwrap()].a = end as i32;
                }
                Ok(())
            }
            Stmt::While(cond, body) => {
                let top = self.instrs.len();
                let cond_base = env.locals.len();
                let cvt = self.gen_expr(cond, env, f, refs)?;
                // v23.1: every temp the condition allocated is re-read by
                // the back edge — rename them to the persistent #lp prefix
                // so the statement-level recycler can never free them.
                for i in cond_base..env.locals.len() {
                    if env.locals[i].0.starts_with("#t") {
                        env.locals[i].0 = format!("#lp{}", env.temp_n);
                        env.temp_n += 1;
                    }
                }
                debug_assert_eq!(cvt, VT::Bool);
                let jz = self.instrs.len();
                self.instrs.push(Instr::a(OP_JZ, 0));
                env.loops.push(LoopCtx { try_depth: env.try_depth, ..Default::default() });
                self.gen_block(body, env, f, refs)?;
                // v17 continue: jumps to the condition re-eval at `top`
                let lc = env.loops.pop().unwrap();
                for j in lc.continue_jumps { self.instrs[j].a = top as i32; }
                self.instrs.push(Instr::a(OP_JMP, top as i32));
                let end = self.instrs.len();
                self.instrs[jz].a = end as i32;
                for j in lc.break_jumps { self.instrs[j].a = end as i32; }
                Ok(())
            }
            Stmt::For(var, ent, body) => {
                let slot = match env.locals.iter().rposition(|(n, _)| n == var) {
                    Some(s) => s,
                    None => env.locals.len(),
                };
                // v20 POOLS: the same `for (v: T)` shape iterates a POOL when
                // T names one (checker guarantees pools and entities never
                // share names). Pool loops are count-ordered (push order);
                // same iterator stack, same break/continue shape.
                // v24 SCOPING FIX (mirror of the checker): truncate back to
                // the pre-push depth instead of a blind pop — a body `let`
                // made the pop remove the wrong entry and leaked the loop
                // var, which then mis-resolved the NEXT same-named loop.
                if let Some(&pi) = self.pidx.get(ent) {
                    let d = env.locals.len();
                    env.locals.push((var.clone(), VT::Pool(pi)));
                    if env.locals.len() > self.cur_max_locals {
                        self.cur_max_locals = env.locals.len();
                    }
                    let bgn = self.instrs.len();
                    self.instrs.push(Instr::abc(OP_PL_FOR_BGN, pi as i32, slot as i32, 0)); // c patched to exit
                    env.loops.push(LoopCtx { break_pops_iter: true, try_depth: env.try_depth, ..Default::default() });
                    self.gen_block(body, env, f, refs)?;
                    let for_adv = self.instrs.len();
                    self.instrs.push(Instr::a(OP_PL_FOR_ADV, (bgn + 1) as i32));
                    let lc = env.loops.pop().unwrap();
                    for j in lc.continue_jumps { self.instrs[j].a = for_adv as i32; }
                    let exit = self.instrs.len();
                    self.instrs[bgn].c = exit as i32;
                    for j in lc.break_jumps { self.instrs[j].a = exit as i32; }
                    env.locals.truncate(d);
                    return Ok(());
                }
                let ei = *self.eidx.get(ent).ok_or_else(|| format!("unknown entity {}", ent))?;
                let d = env.locals.len();
                env.locals.push((var.clone(), VT::Ent(ei)));
                if env.locals.len() > self.cur_max_locals {
                    self.cur_max_locals = env.locals.len();
                }
                let bgn = self.instrs.len();
                self.instrs.push(Instr::abc(OP_FOR_BGN, ei as i32, slot as i32, 0)); // c patched to exit
                env.loops.push(LoopCtx { break_pops_iter: true, try_depth: env.try_depth, ..Default::default() });
                self.gen_block(body, env, f, refs)?;
                let for_adv = self.instrs.len();
                self.instrs.push(Instr::a(OP_FOR_ADV, (bgn + 1) as i32)); // back to body start
                let lc = env.loops.pop().unwrap();
                // v17 continue: jumps INTO the FOR_ADV (it advances + re-enters
                // or pops the iterator when exhausted — exactly the next
                // iteration semantics)
                for j in lc.continue_jumps { self.instrs[j].a = for_adv as i32; }
                let exit = self.instrs.len();
                self.instrs[bgn].c = exit as i32;
                for j in lc.break_jumps { self.instrs[j].a = exit as i32; }
                env.locals.truncate(d);
                Ok(())
            }
            // v17: `for (i: A..B) { ... }` — bounds evaluated ONCE into temps,
            // then the classic cond/inc loop shape. continue -> the increment;
            // break -> the exit. The loop var binds LIKE A `let` (Python
            // for-loop semantics: rebinds the name, stays in scope after) —
            // matching the checker, unlike entity for-loops (v16 pop rule).
            Stmt::ForNum(var, from, to, body) => {
                // v23.1: loop-carried — the ADV code after the body
                // re-reads these via the back edge
                let from_t = self.temp_local_loop(env);
                let to_t = self.temp_local_loop(env);
                let vt0 = self.gen_expr(from, env, f, refs)?;
                if vt0 == VT::Fixed { self.instrs.push(Instr::new(OP_F2I)); }
                self.instrs.push(Instr::a(OP_ST_LOCAL, from_t as i32));
                let vt1 = self.gen_expr(to, env, f, refs)?;
                if vt1 == VT::Fixed { self.instrs.push(Instr::new(OP_F2I)); }
                self.instrs.push(Instr::a(OP_ST_LOCAL, to_t as i32));
                // the loop var: let-style slot (reuse when the name exists)
                let slot = match env.locals.iter().rposition(|(n, _)| n == var) {
                    Some(s) => s,
                    None => env.locals.len(),
                };
                if slot == env.locals.len() {
                    env.locals.push((var.clone(), VT::Int));
                } else {
                    env.locals[slot].1 = VT::Int;
                }
                if env.locals.len() > self.cur_max_locals {
                    self.cur_max_locals = env.locals.len();
                }
                // INITIALIZE the counter from the (once-evaluated) lower
                // bound — the loop var reuses its slot across loops, so it
                // must be seeded every entry (found by test_v17: loop 2
                // started from loop 1's leftover counter!)
                self.instrs.push(Instr::a(OP_LD_LOCAL, from_t as i32));
                self.instrs.push(Instr::a(OP_ST_LOCAL, slot as i32));
                let top = self.instrs.len();
                self.instrs.push(Instr::a(OP_LD_LOCAL, slot as i32));
                self.instrs.push(Instr::a(OP_LD_LOCAL, to_t as i32));
                self.instrs.push(Instr::new(OP_LT_I));
                let jz = self.instrs.len();
                self.instrs.push(Instr::a(OP_JZ, 0));
                env.loops.push(LoopCtx { try_depth: env.try_depth, ..Default::default() });
                self.gen_block(body, env, f, refs)?;
                let inc = self.instrs.len();
                self.instrs.push(Instr::a(OP_LD_LOCAL, slot as i32));
                self.instrs.push(Instr::a(OP_PUSH_S8, 1));
                self.instrs.push(Instr::new(OP_ADD_I));
                self.instrs.push(Instr::a(OP_ST_LOCAL, slot as i32));
                self.instrs.push(Instr::a(OP_JMP, top as i32));
                let lc = env.loops.pop().unwrap();
                for j in lc.continue_jumps { self.instrs[j].a = inc as i32; }
                let end = self.instrs.len();
                self.instrs[jz].a = end as i32;
                for j in lc.break_jumps { self.instrs[j].a = end as i32; }
                Ok(())
            }
            // v17 LOOP CONTROL. break: (pop the iterator for entity for-
            // loops — the loop head pushed one) then jump to the exit,
            // patched when the loop closes. continue: jump to the continue
            // target (condition for while, increment for for-num, FOR_ADV
            // for entity for).
            Stmt::Break => {
                let lc = env.loops.last().expect("checker proved break is in a loop");
                // v23.1: drop every try handler registered INSIDE the loop
                // (lexical unwind — innermost first, which is exactly the
                // VM's handler-stack order).
                for _ in lc.try_depth..env.try_depth {
                    self.instrs.push(Instr::new(OP_TRY_END));
                }
                if lc.break_pops_iter {
                    self.instrs.push(Instr::new(OP_ITER_POP));
                }
                let j = self.instrs.len();
                self.instrs.push(Instr::a(OP_JMP, 0));
                env.loops.last_mut().unwrap().break_jumps.push(j);
                Ok(())
            }
            Stmt::Continue => {
                let lc = env.loops.last().expect("checker proved continue is in a loop");
                for _ in lc.try_depth..env.try_depth {
                    self.instrs.push(Instr::new(OP_TRY_END));
                }
                let j = self.instrs.len();
                self.instrs.push(Instr::a(OP_JMP, 0));
                env.loops.last_mut().unwrap().continue_jumps.push(j);
                Ok(())
            }
            // v17: switch — scrutinee evaluated ONCE into a temp local, then
            // a chain of equality tests per arm (labels OR-joined on the bool
            // stack). Int labels against a fixed scrutinee widen like `==`
            // (v << 8).
            Stmt::Switch(x, arms, dflt) => {
                let xvt = self.gen_expr(x, env, f, refs)?;
                // v23.1: the scrutinee temp is re-read by the search AND the
                // leaves on every re-execution — a switch inside a loop
                // replays it via back edges, so it must be persistent.
                let t = self.temp_local_loop(env);
                self.instrs.push(Instr::a(OP_ST_LOCAL, t as i32));
                // v23.1: BINARY-SEARCH dispatch. The old lowering was a
                // linear == chain — an N-arm switch cost O(N) comparisons
                // every frame. Labels are flattened (value -> arm), sorted,
                // and probed in a balanced binary search; the first arm
                // wins for duplicate labels (chain semantics preserved).
                // v23.1: labels are widened to the scrutinee's domain
                // FIRST (int literal vs fixed scrutinee widens like `==`),
                // then sorted — a total order, so a binary search over the
                // widened values is semantics-identical to the old chain.
                let is_fixed_scrut = xvt == VT::Fixed;
                let widen = |raw: i64, is_fix: bool| -> i64 {
                    if is_fix || !is_fixed_scrut { raw } else { raw << 8 }
                };
                let mut entries: Vec<(i64, usize)> = Vec::new();
                for (ai, (labels, _)) in arms.iter().enumerate() {
                    for (raw, is_fix) in labels {
                        let v = widen(*raw, *is_fix);
                        if !entries.iter().any(|(ev, _)| *ev == v) {
                            entries.push((v, ai));
                        }
                    }
                }
                entries.sort_by_key(|(v, _)| *v);
                let mut end_jumps: Vec<usize> = Vec::new();
                let mut leaf_jumps: Vec<Vec<usize>> = vec![Vec::new(); arms.len()];
                // v23.1: when NO label matches, execution must reach the
                // DEFAULT arm — the old chain fell into it naturally; the
                // search tree routes every exhausted subtree to the no-match
                // target explicitly (the draft version fell into the FIRST
                // arm's leaf — caught by the replay equivalence harness).
                let mut nomatch_jumps: Vec<usize> = Vec::new();
                if !entries.is_empty() {
                    self.emit_switch_search(&entries, t, is_fixed_scrut, &mut leaf_jumps, &mut nomatch_jumps, 0, entries.len());
                }
                // leaves: each arm's body emitted ONCE, reached by direct jump
                for (ai, (_, body)) in arms.iter().enumerate() {
                    if leaf_jumps[ai].is_empty() { continue; }
                    for j in &leaf_jumps[ai] { self.instrs[*j].a = self.instrs.len() as i32; }
                    self.gen_block(body, env, f, refs)?;
                    let j = self.instrs.len();
                    self.instrs.push(Instr::a(OP_JMP, 0));
                    end_jumps.push(j);
                }
                // no-match route: to the default if present, else the end
                let dflt_pos = self.instrs.len();
                for j in &nomatch_jumps { self.instrs[*j].a = dflt_pos as i32; }
                if let Some(d) = dflt {
                    self.gen_block(d, env, f, refs)?;
                }
                let end = self.instrs.len();
                for j in end_jumps { self.instrs[j].a = end as i32; }
                self.release_temp(env, t);
                Ok(())
            }
            Stmt::Spawn(ent, inits) => {
                let ei = *self.eidx.get(ent).ok_or_else(|| format!("unknown entity {}", ent))?;
                let ent_info = &self.ctx.entities[ei];
                let mut tfs = Vec::new();
                let mut cells: i32 = 0;
                // v92 6.5: `parent:` is a SYNTHETIC FIRST CELL, described
                // by the pseudo-tf PARENT_TF in the tf list. b stays the
                // true cell count (the loader walks the list by b).
                let mut has_parent = false;
                for (fname, e) in inits {
                    if fname == "parent" {
                        self.gen_expr(e, env, f, refs)?;
                        tfs.push(PARENT_TF);
                        cells += 1;
                        has_parent = true;
                    }
                }
                // v92 6.11 UI: pseudo cells for container/anchor directives.
                for (pname, ptf) in [("vbox", UI_VBOX_TF), ("hbox", UI_HBOX_TF), ("anchor", UI_ANCHOR_TF), ("margin", UI_MARGIN_TF), ("size_w", UI_W_TF), ("size_h", UI_H_TF), ("bar", UI_BAR_TF), ("label", UI_LABEL_TF), ("label_str", UI_LABEL_STR_TF), ("label_scale", UI_LABEL_SCALE_TF), ("label_kern", UI_LABEL_KERN_TF), ("label_screen", UI_LABEL_SCREEN_TF), ("solid", SOLID_TF), ("move_and_slide", SLIDE_TF), ("slope", SLOPE_TF), ("slope_limit", SLOPE_LIMIT_TF), ("ray0", RAY_TFS[0]), ("ray1", RAY_TFS[1]), ("ray2", RAY_TFS[2]), ("ray3", RAY_TFS[3]), ("ray4", RAY_TFS[4]), ("area_w", AREA_W_TF), ("area_h", AREA_H_TF), ("on_enter", ON_ENTER_TF), ("on_leave", ON_LEAVE_TF), ("gravity", GRAVITY_TF), ("control", UI_CONTROL_TF), ("ctl_id", UI_CTL_ID_TF)] {
                    for (fname, e) in inits {
                        if fname == pname {
                            if pname == "on_enter" || pname == "on_leave" {
                                if let Expr::Ident(n) = e {
                                    if let Some(&fi) = self.fidx.get(n) { self.push_const(fi as i32 + 1); }
                                    else { return Err(format!("internal: unknown fn {}", n)); }
                                } else { self.gen_expr(e, env, f, refs)?; }
                            } else if pname == "label" {
                                if let Expr::Atom(a) = e {
                                    let ta: Vec<u16> = self.ctx.texts.iter().map(|(t, _)| *t).collect();
                                    let p = self.dom_pos(&ta, *a, "text")?;
                                    self.push_const(p as i32);
                                }
                                else { self.gen_expr(e, env, f, refs)?; }
                            } else if pname == "anchor" {
                                if let Expr::Ident(n) = e {
                                    if let Some(ix) = anchor_idx(n) { self.push_const(ix); }
                                    else { self.gen_expr(e, env, f, refs)?; }
                                } else {
                                    self.gen_expr(e, env, f, refs)?;
                                }
                            } else if pname == "label_scale" {
                                let svt = self.gen_expr(e, env, f, refs)?;
                                if svt == VT::Int { self.instrs.push(Instr::new(OP_I2F)); }
                            } else {
                                self.gen_expr(e, env, f, refs)?;
                            }
                            tfs.push(ptf);
                            cells += 1;
                        }
                    }
                }
                // evaluate in source order; convert to field types
                for (fname, e) in inits {
                    if fname == "parent" || fname == "vbox" || fname == "hbox" || fname == "anchor" || fname == "margin" || fname == "size_w" || fname == "size_h" || fname == "bar" || fname == "label" || fname == "label_str" || fname == "label_scale" || fname == "label_kern" || fname == "label_screen" || fname == "solid" || fname == "move_and_slide" || fname == "slope" || fname == "slope_limit" || fname == "ray0" || fname == "ray1" || fname == "ray2" || fname == "ray3" || fname == "ray4" || fname == "area_w" || fname == "area_h" || fname == "on_enter" || fname == "on_leave" || fname == "gravity" || fname == "control" || fname == "ctl_id" { continue; }
                    let fi = ent_info.fields.iter().position(|x| &x.name == fname)
                        .ok_or_else(|| format!("entity {} has no field {}", ent, fname))?;
                    let fvt = ent_info.fields[fi].vt;
                    let vt = self.gen_expr(e, env, f, refs)?;
                    self.convert(vt, fvt);
                    // v23.1: f64 fields occupy TWO stack cells (lo, hi); the
                    // VM's SPAWN walks the tf list and consumes 1 or 2 cells
                    // per field by schema width. v23.7 (wire v9): a vec4fixed
                    // field consumes FOUR (x, y, z, w) — the VM's walk
                    // dispatches on schema vt tag 7 before the width test.
                    cells += if fvt == VT::Vec4Fixed { 4 } else if fvt == VT::DD { 2 } else { 1 };
                    tfs.push(self.tf_of(ei as u8, fname)? as u16);
                }
                // v23.1: b = total STACK CELLS (f64 fields carry two).
                // The loader/VM walk the tf list, consuming 1 or 2 cells
                // per field by schema width — legacy carts (all 1-cell
                // fields) encode exactly the same bytes as before.
                let _ = cells;
                self.instrs.push(Instr { op: OP_SPAWN, a: ei as i32, b: cells, c: 0, extra: tfs });
                Ok(())
            }
            Stmt::Kill(e) => {
                // entity expr must be a variable; static type gives entity id
                if let Expr::Ident(v) = e {
                    let slot = self.slot_of(env, v);
                    let ei = match env.locals.iter().rev().find(|(n, _)| n == v).map(|(_, vt)| *vt) {
                        Some(VT::Ent(i)) => i,
                        _ => return Err(crate::diag::internal("kill target has no entity type")),
                    };
                    self.instrs.push(Instr::ab(OP_KILL, slot as i32, ei as i32));
                    Ok(())
                } else {
                    Err(crate::diag::internal("kill target must be a variable"))
                }
            }
            // v20 SIGNALS: `emit #death;` — compiled to a SEQUENCE of plain
            // CALL_FN opcodes (one per handler, declaration order). The
            // runtime has no signal machinery at all: events are just
            // calls the compiler lined up. (A dedicated opcode was tried
            // and discarded — sequential handler firing falls out of the
            // CALL_FN ret_pc chain for free.)
            Stmt::Emit(atom) => {
                let si = *self.ctx.signal_index.get(atom)
                    .ok_or_else(|| crate::diag::internal("emit of undeclared signal"))?;
                let handlers = self.ctx.signals[si].handlers.clone();
                for &fi in &handlers {
                    self.instrs.push(Instr::ab(OP_CALL_FN, fi as i32, 0));
                }
                Ok(())
            }
            // v20 COROUTINES: lowered pre-check; reaching codegen is a bug
            Stmt::State(..) | Stmt::Wait(_) | Stmt::GotoState(_) => {
                Err(crate::diag::internal("coroutine statement reached codegen"))
            }
            // v21 DICTS: `mput(D, k, v);` — key then value on the stack (VM
            // pops val, key; raw 32-bit cells, ints stay raw, fixed stays Q24.8).
            Stmt::MapPut(d, k, v) => {
                let di = *self.didx.get(d)
                    .ok_or_else(|| crate::diag::internal("mput of unknown dict"))?;
                let _ = self.gen_expr(k, env, f, refs)?;
                let _ = self.gen_expr(v, env, f, refs)?;
                self.instrs.push(Instr::a(OP_M_PUT, di as i32));
                Ok(())
            }
            // v21 DICTS: `mdel(D, k);` — backward-shift delete (deterministic).
            Stmt::MapDel(d, k) => {
                let di = *self.didx.get(d)
                    .ok_or_else(|| crate::diag::internal("mdel of unknown dict"))?;
                let _ = self.gen_expr(k, env, f, refs)?;
                self.instrs.push(Instr::a(OP_M_DEL, di as i32));
                Ok(())
            }
            // v21 SORT: `psort(Pool, field);` — the global pfield id (pool*16+f)
            // names the key column; dir rides in c.
            Stmt::PSort(pool, field, dir) => {
                let pi = *self.pidx.get(pool)
                    .ok_or_else(|| crate::diag::internal("psort of unknown pool"))?;
                let pf = self.pf_of(pi, field)?;
                self.instrs.push(Instr::abc(OP_PSORT, pi as i32, pf as i32, *dir as i32));
                Ok(())
            }
            // v22 QUEUES: `qpush(Q, val);` — value on the stack, array id in a.
            Stmt::QPush(q, v) => {
                let ai = *self.arrs.get(&(GLOBAL_ENT, q.clone()))
                    .ok_or_else(|| crate::diag::internal(&format!("qpush of unknown queue {}", q)))?;
                let _ = self.gen_expr(v, env, f, refs)?;
                self.instrs.push(Instr::a(OP_QPUSH, ai as i32));
                Ok(())
            }
            // v22 STACKS: `spush(S, val);`
            Stmt::SPush(s, v) => {
                let ai = *self.arrs.get(&(GLOBAL_ENT, s.clone()))
                    .ok_or_else(|| crate::diag::internal(&format!("spush of unknown stack {}", s)))?;
                let _ = self.gen_expr(v, env, f, refs)?;
                self.instrs.push(Instr::a(OP_SPUSH, ai as i32));
                Ok(())
            }
            // v22 ARRAYS: `afill(A, val);` — value on the stack, fills cap cells.
            Stmt::AFill(a, v) => {
                let ai = *self.arrs.get(&(GLOBAL_ENT, a.clone()))
                    .ok_or_else(|| crate::diag::internal(&format!("afill of unknown array {}", a)))?;
                let _ = self.gen_expr(v, env, f, refs)?;
                self.instrs.push(Instr::a(OP_AFILL, ai as i32));
                Ok(())
            }
            // v22 ARRAYS: `acopy(dst, src, n);` — count on the stack, ids in a/b.
            Stmt::ACopy(d, s, n) => {
                let di = *self.arrs.get(&(GLOBAL_ENT, d.clone()))
                    .ok_or_else(|| crate::diag::internal(&format!("acopy dst {}", d)))?;
                let si = *self.arrs.get(&(GLOBAL_ENT, s.clone()))
                    .ok_or_else(|| crate::diag::internal(&format!("acopy src {}", s)))?;
                let _ = self.gen_expr(n, env, f, refs)?;
                self.instrs.push(Instr::ab(OP_ACOPY, di as i32, si as i32));
                Ok(())
            }
            // v22 ARRAYS: `ashuffle(A, n);` — count on the stack, array id in a.
            Stmt::AShuf(a, n) => {
                let ai = *self.arrs.get(&(GLOBAL_ENT, a.clone()))
                    .ok_or_else(|| crate::diag::internal(&format!("ashuffle of unknown array {}", a)))?;
                let _ = self.gen_expr(n, env, f, refs)?;
                self.instrs.push(Instr::a(OP_ASHUF, ai as i32));
                Ok(())
            }
            // v20 POOLS: `push Trail { x: 1.0, life: 30 };` — values evaluated
            // in written order (converted to field types), one opcode appends
            // the row with defaults filling the unlisted fields.
            Stmt::PoolPush(pool, inits) => {
                let pi = *self.pidx.get(pool).ok_or_else(|| format!("unknown pool {}", pool))?;
                let pinfo = &self.ctx.pools[pi];
                let mut fields = Vec::new();
                let mut cells: i32 = 0;
                for (fname, e) in inits {
                    let fi = pinfo.fields.iter().position(|x| &x.name == fname)
                        .ok_or_else(|| format!("pool {} has no field {}", pool, fname))?;
                    let fvt = pinfo.fields[fi].vt;
                    let vt = self.gen_expr(e, env, f, refs)?;
                    self.convert(vt, fvt);
                    fields.push(fi as u16);
                    // v23.6: b counts CELLS — f64 fields carry (lo, hi); for
                    // legacy 1-cell fields cells == values, byte-identical.
                    // v23.7 part 3 FIX: a vec4fixed field carries FOUR cells
                    // (x, y, z, w) — it was counted as ONE, so the emitted
                    // block was 3 cells short, the walk drained hue's lanes
                    // from past the block (stack garbage), and every push
                    // left 3 stale cells on the stack. The interpreter, C
                    // and LLVM all agreed on the same scrambled bytes, which
                    // is why the cross-tier diff gate never saw it.
                    cells += match fvt {
                        VT::DD => 2,
                        VT::Vec4Fixed => 4,
                        _ => 1,
                    };
                }
                self.instrs.push(Instr { op: OP_PL_PUSH, a: pi as i32, b: cells, c: fields.len() as i32, extra: fields });
                Ok(())
            }
            // v20 POOLS: `remove(t);` — the handle variable's pool rides in
            // the operand (checker proved the type).
            Stmt::PoolRemove(e) => {
                if let Expr::Ident(v) = e {
                    let slot = self.slot_of(env, v);
                    let pi = match env.locals.iter().rev().find(|(n, _)| n == v).map(|(_, vt)| *vt) {
                        Some(VT::Pool(i)) => i,
                        _ => return Err(crate::diag::internal("remove target has no pool type")),
                    };
                    self.instrs.push(Instr::ab(OP_PL_REM, slot as i32, pi as i32));
                    Ok(())
                } else {
                    Err(crate::diag::internal("remove target must be a variable"))
                }
            }
            Stmt::Sfx(a) => {
                let p = self.dom_pos(&self.ctx.sound, *a, "sound")?;
                self.instrs.push(Instr::a(OP_SFX, p as i32));
                Ok(())
            }
            Stmt::Music(a) => {
                let p = self.dom_pos(&self.ctx.music.iter().map(|m| m.atom).collect::<Vec<_>>(), *a, "music")?;
                self.instrs.push(Instr::a(OP_MUSIC, p as i32));
                Ok(())
            }
            Stmt::StopMusic => { self.instrs.push(Instr::new(OP_STOP_MUSIC)); Ok(()) }
            Stmt::Shake(amp) => {
                self.instrs.push(Instr::a(OP_SHAKE, *amp as i32));
                Ok(())
            }
            Stmt::Camera(x, y) => {
                // both args to fixed; engine clamps to the world
                self.gen_num_fixed(x, env, f, refs)?;
                self.gen_num_fixed(y, env, f, refs)?;
                self.instrs.push(Instr::new(OP_CAMERA));
                Ok(())
            }
            Stmt::Cam3(x, y, z, yaw, pitch) => {
                // v11 3D: push x, y, z (fixed), yaw, pitch (ang as-is) —
                // VM pops pitch, yaw, z, y, x into the page-0 registers.
                self.gen_num_fixed(x, env, f, refs)?;
                self.gen_num_fixed(y, env, f, refs)?;
                self.gen_num_fixed(z, env, f, refs)?;
                self.gen_expr(yaw, env, f, refs)?;
                self.gen_expr(pitch, env, f, refs)?;
                self.instrs.push(Instr::new(OP_CAM3));
                Ok(())
            }
            Stmt::Draw3d { arr, n, x, y, z, yaw, rgba } => {
                // v11 3D mesh pass: array id rides in `a`; stack args are
                // n (int), x/y/z (fixed), yaw (ang), rgba (int) — the VM
                // pops rgba, yaw, z, y, x, n and hands off to render3d.
                let id = *self.arrs.get(&(GLOBAL_ENT, arr.clone()))
                    .ok_or_else(|| crate::diag::internal(&format!("draw3d array {} missing", arr)))?;
                self.gen_expr(n, env, f, refs)?;
                self.gen_num_fixed(x, env, f, refs)?;
                self.gen_num_fixed(y, env, f, refs)?;
                self.gen_num_fixed(z, env, f, refs)?;
                self.gen_expr(yaw, env, f, refs)?;
                self.gen_expr(rgba, env, f, refs)?;
                self.instrs.push(Instr::a(OP_DRAW3D, id as i32));
                Ok(())
            }
            Stmt::DrawQ { kind, arch, x, y, z, r, tok, rgba, obox, emitter } => {
                if let Some(em) = emitter {
                    // Slice 13c: drawq(#slot, emitter, x,y,dir,spread,speed,
                    // rate,life,size0,size1,col0,col1,grav,max). Simulation/
                    // presentation state lives in OutArena; the bridge
                    // registers the emitter for this tick.
                    for e in [&em.x, &em.y, &em.dir, &em.spread, &em.speed, &em.rate, &em.life, &em.size0, &em.size1] {
                        self.gen_num_fixed(e, env, f, refs)?;
                    }
                    self.gen_expr(&em.col0, env, f, refs)?;
                    self.gen_expr(&em.col1, env, f, refs)?;
                    self.gen_num_fixed(&em.grav, env, f, refs)?;
                    self.gen_expr(&em.max, env, f, refs)?;
                    self.instrs.push(Instr::a(OP_PHYS_BODY, 28));
                    self.instrs.push(Instr::new(OP_DROP));
                    return Ok(());
                }
                // v78 STAGED-B / v79 WAVE 3: a = the archetype SLOT
                // (declaration order); stack args pushed in source order —
                // the VM pops rgba, tok, r, z, y, x and appends the packed
                // 24 B row to the slot's ring on the analytic draw plane
                // (tok clamped to the row's u16 — the capsule's Q8.8
                // half-length; ignored by sphere/glow/box).
                let aname = self.ctx.atom_names.get(*arch as usize).cloned()
                    .ok_or_else(|| crate::diag::internal("drawq atom name missing"))?;
                let slot = self.ctx.drawq_slots.iter().find(|(n, _)| *n == aname)
                    .map(|(_, s)| *s)
                    .ok_or_else(|| crate::diag::internal(&format!(
                        "drawq(#{}) unresolved — the checker should have caught this", aname)))?;
                self.gen_num_fixed(x, env, f, refs)?;
                self.gen_num_fixed(y, env, f, refs)?;
                self.gen_num_fixed(z, env, f, refs)?;
                // the slot is 4 bits; the kind rides the high bits (0 = the
                // 6-arg form, k+1 = the spec kind k). v18 carts encode a
                // plain slot (high bits zero) and take the legacy row path.
                let kc: i32 = match kind {
                    Some(k) => (*k as i32) + 1,
                    None => 0,
                };
                if let Some(lk) = crate::gen_spec_registry::drawq_kind_id("light") {
                    if *kind == Some(lk) && obox.is_none() {
                        // x,y,z (aim) already pushed above as fixed values.
                        self.gen_num_fixed(r, env, f, refs)?;
                        self.gen_expr(rgba, env, f, refs)?;
                        self.instrs.push(Instr::a(OP_DRAWQ_SUN, slot as i32));
                        return Ok(());
                    }
                }
                if let Some(o) = obox {
                    if let Some(lk) = crate::gen_spec_registry::drawq_kind_id("light") {
                        if *kind == Some(lk) && matches!(o.rx, crate::ast::Expr::IntLit(12346)) {
                            // Slice 13a: 2D light flag on DRAWQ_LIGHT. Push lk=3,x,y,radius,0,intensity,rgba.
                            self.gen_num_fixed(&o.hx, env, f, refs)?;
                            self.gen_num_fixed(x, env, f, refs)?;
                            self.gen_num_fixed(y, env, f, refs)?;
                            self.gen_num_fixed(z, env, f, refs)?;
                            self.gen_num_fixed(&Expr::IntLit(0), env, f, refs)?;
                            self.gen_num_fixed(r, env, f, refs)?;
                            self.gen_expr(rgba, env, f, refs)?;
                            self.instrs.push(Instr::a(OP_DRAWQ_LIGHT, slot as i32));
                            return Ok(());
                        }
                        if *kind == Some(lk) && !matches!(o.rx, crate::ast::Expr::IntLit(12345)) {
                            // Slice 12a-3a: spot data row (shading not implemented yet).
                            self.gen_num_fixed(&Expr::IntLit(1), env, f, refs)?;
                            self.gen_num_fixed(x, env, f, refs)?;
                            self.gen_num_fixed(y, env, f, refs)?;
                            self.gen_num_fixed(z, env, f, refs)?;
                            for e in [&o.hx, &o.hy, &o.hz, &o.rx, &o.ry, &o.rz] {
                                let inner = match e { crate::ast::Expr::Call(_, a) if a.len() == 1 => &a[0], _ => e };
                                self.gen_num_fixed(inner, env, f, refs)?;
                            }
                            self.gen_num_fixed(r, env, f, refs)?;
                            self.gen_num_fixed(tok, env, f, refs)?;
                            self.gen_expr(rgba, env, f, refs)?;
                            self.instrs.push(Instr::a(OP_DRAWQ_SPOT, slot as i32));
                            return Ok(());
                        }
                        if *kind == Some(lk) {
                            self.gen_num_fixed(&o.hx, env, f, refs)?;
                            self.gen_num_fixed(x, env, f, refs)?;
                            self.gen_num_fixed(y, env, f, refs)?;
                            self.gen_num_fixed(z, env, f, refs)?;
                            self.gen_num_fixed(tok, env, f, refs)?;
                            self.gen_num_fixed(r, env, f, refs)?;
                            self.gen_expr(rgba, env, f, refs)?;
                            self.instrs.push(Instr::a(OP_DRAWQ_LIGHT, slot as i32));
                            return Ok(());
                        }
                    }
                    if let Some(tk) = crate::gen_spec_registry::drawq_kind_id("terrain") {
                        if *kind == Some(tk) {
                            let tid = *self.arrs.get(&(GLOBAL_ENT, "__terrain_data".to_string()))
                                .ok_or_else(|| crate::diag::internal("terrain_file directive is missing __terrain_data"))?;
                            self.gen_num_fixed(&Expr::IntLit(tid as u32), env, f, refs)?;
                            self.gen_num_fixed(tok, env, f, refs)?;
                            self.gen_expr(&o.rx, env, f, refs)?;
                            self.gen_expr(&o.ry, env, f, refs)?;
                            self.gen_expr(&o.rz, env, f, refs)?;
                            self.gen_expr(rgba, env, f, refs)?;
                            self.instrs.push(Instr::a(OP_DRAWQ_TERRAIN, (slot as i32) | (((tk as i32) + 1) << 4)));
                            return Ok(());
                        }
                    }
                    if let Some(mk) = crate::gen_spec_registry::drawq_kind_id("mesh") {
                        if *kind == Some(mk) {
                            // Slice 11: baked triangle mesh. Push mesh slot, material,
                            // three Euler angles, x/y/z and colour.
                            self.gen_num_fixed(r, env, f, refs)?;
                            self.gen_num_fixed(tok, env, f, refs)?;
                            self.gen_expr(&o.rx, env, f, refs)?;
                            self.gen_expr(&o.ry, env, f, refs)?;
                            self.gen_expr(&o.rz, env, f, refs)?;
                            self.gen_expr(rgba, env, f, refs)?;
                            self.instrs.push(Instr::a(OP_DRAWQ_TMESH, (slot as i32) | (((mk as i32) + 1) << 4)));
                            return Ok(());
                        }
                    }
                    // Slice 3b oriented box: push half extents (fixed) then
                    // Euler angles (raw ang cells) then colour — the VM pops
                    // rgba, rz, ry, rx, hz, hy, hx, z, y, x.
                    self.gen_num_fixed(&o.hx, env, f, refs)?;
                    self.gen_num_fixed(&o.hy, env, f, refs)?;
                    self.gen_num_fixed(&o.hz, env, f, refs)?;
                    self.gen_expr(&o.rx, env, f, refs)?;
                    self.gen_expr(&o.ry, env, f, refs)?;
                    self.gen_expr(&o.rz, env, f, refs)?;
                    self.gen_expr(rgba, env, f, refs)?;
                    self.instrs.push(Instr::a(OP_DRAWQ_OBOX, (slot as i32) | (kc << 4)));
                    return Ok(());
                }
                self.gen_num_fixed(r, env, f, refs)?;
                self.gen_num_fixed(tok, env, f, refs)?;
                self.gen_expr(rgba, env, f, refs)?;
                self.instrs.push(Instr::a(OP_DRAWQ, (slot as i32) | (kc << 4)));
                Ok(())
            }
            Stmt::Draw3DI { verts, nv, idx, ni, x, y, z, yaw, rgba } => {
                // v12 indexed mesh pass: a = vertex buffer id, b = index
                // buffer id; stack args nv, ni, x, y, z, yaw, rgba pushed in
                // source order — the VM pops rgba, yaw, z, y, x, ni, nv.
                let vid = *self.arrs.get(&(GLOBAL_ENT, verts.clone()))
                    .ok_or_else(|| crate::diag::internal(&format!("draw3di vertex buffer {} missing", verts)))?;
                let iid = *self.arrs.get(&(GLOBAL_ENT, idx.clone()))
                    .ok_or_else(|| crate::diag::internal(&format!("draw3di index buffer {} missing", idx)))?;
                self.gen_expr(nv, env, f, refs)?;
                self.gen_expr(ni, env, f, refs)?;
                self.gen_num_fixed(x, env, f, refs)?;
                self.gen_num_fixed(y, env, f, refs)?;
                self.gen_num_fixed(z, env, f, refs)?;
                self.gen_expr(yaw, env, f, refs)?;
                self.gen_expr(rgba, env, f, refs)?;
                self.instrs.push(Instr::ab(OP_DRAW3DI, vid as i32, iid as i32));
                Ok(())
            }
            Stmt::Draw3DIT { verts, uvs, nv, idx, ni, x, y, z, yaw, tex, rgba } => {
                // v32 textured indexed mesh pass: a = vertex buffer id,
                // b = index buffer id, c = uv buffer id; stack args nv, ni,
                // x, y, z, yaw, tex, rgba pushed in source order — the VM
                // pops rgba, tex, yaw, z, y, x, ni, nv (tex one below the
                // color, exactly where the runtime handler expects it).
                let vid = *self.arrs.get(&(GLOBAL_ENT, verts.clone()))
                    .ok_or_else(|| crate::diag::internal(&format!("draw3dit vertex buffer {} missing", verts)))?;
                let uid = *self.arrs.get(&(GLOBAL_ENT, uvs.clone()))
                    .ok_or_else(|| crate::diag::internal(&format!("draw3dit uv buffer {} missing", uvs)))?;
                let iid = *self.arrs.get(&(GLOBAL_ENT, idx.clone()))
                    .ok_or_else(|| crate::diag::internal(&format!("draw3dit index buffer {} missing", idx)))?;
                self.gen_expr(nv, env, f, refs)?;
                self.gen_expr(ni, env, f, refs)?;
                self.gen_num_fixed(x, env, f, refs)?;
                self.gen_num_fixed(y, env, f, refs)?;
                self.gen_num_fixed(z, env, f, refs)?;
                self.gen_expr(yaw, env, f, refs)?;
                self.gen_expr(tex, env, f, refs)?;
                self.gen_expr(rgba, env, f, refs)?;
                self.instrs.push(Instr::abc(OP_DRAW3DIT, vid as i32, iid as i32, uid as i32));
                Ok(())
            }
            Stmt::QuatAA { q, off, ax, ay, az, ang } => {
                // v12: quat_aa(q, off, ax, ay, az, ang) — array id pushed as
                // a raw int constant, then off/axis/angle. One native op.
                let qid = *self.arrs.get(&(GLOBAL_ENT, q.clone()))
                    .ok_or_else(|| crate::diag::internal(&format!("quat_aa array {} missing", q)))?;
                self.push_const(qid as i32);
                self.gen_expr(off, env, f, refs)?;
                self.gen_num_fixed(ax, env, f, refs)?;
                self.gen_num_fixed(ay, env, f, refs)?;
                self.gen_num_fixed(az, env, f, refs)?;
                self.gen_expr(ang, env, f, refs)?;
                self.instrs.push(Instr::new(OP_QUAT_AA));
                Ok(())
            }
            Stmt::QMul { d, doff, a, aoff, b, boff } => {
                let did = *self.arrs.get(&(GLOBAL_ENT, d.clone()))
                    .ok_or_else(|| crate::diag::internal(&format!("qmul array {} missing", d)))?;
                let aid = *self.arrs.get(&(GLOBAL_ENT, a.clone()))
                    .ok_or_else(|| crate::diag::internal(&format!("qmul array {} missing", a)))?;
                let bid = *self.arrs.get(&(GLOBAL_ENT, b.clone()))
                    .ok_or_else(|| crate::diag::internal(&format!("qmul array {} missing", b)))?;
                self.push_const(did as i32);
                self.gen_expr(doff, env, f, refs)?;
                self.push_const(aid as i32);
                self.gen_expr(aoff, env, f, refs)?;
                self.push_const(bid as i32);
                self.gen_expr(boff, env, f, refs)?;
                self.instrs.push(Instr::new(OP_Q_MUL));
                Ok(())
            }
            Stmt::RotorMul { d, doff, a, aoff, b, boff } => {
                // rotor_mul(d, doff, a, aoff, b, boff) — ONE op that also
                // renormalizes, so a long composition chain stays unit
                let did = *self.arrs.get(&(GLOBAL_ENT, d.clone()))
                    .ok_or_else(|| crate::diag::internal(&format!("rotor_mul array {} missing", d)))?;
                let aid = *self.arrs.get(&(GLOBAL_ENT, a.clone()))
                    .ok_or_else(|| crate::diag::internal(&format!("rotor_mul array {} missing", a)))?;
                let bid = *self.arrs.get(&(GLOBAL_ENT, b.clone()))
                    .ok_or_else(|| crate::diag::internal(&format!("rotor_mul array {} missing", b)))?;
                self.push_const(did as i32);
                self.gen_expr(doff, env, f, refs)?;
                self.push_const(aid as i32);
                self.gen_expr(aoff, env, f, refs)?;
                self.push_const(bid as i32);
                self.gen_expr(boff, env, f, refs)?;
                self.instrs.push(Instr::new(OP_ROTOR_MUL));
                Ok(())
            }
            Stmt::RotorPt { d, doff, q, qoff, x, y, z } => {
                self.gen_rotor_apply(d, doff, q, qoff, x, y, z, OP_ROTOR_PT, "rotor_pt", env, f, refs)
            }
            Stmt::RotorNrm { d, doff, q, qoff, x, y, z } => {
                self.gen_rotor_apply(d, doff, q, qoff, x, y, z, OP_ROTOR_NRM, "rotor_nrm", env, f, refs)
            }
            Stmt::PhysReset => {
                self.instrs.push(Instr::new(OP_PHYS_RESET));
                Ok(())
            }
            Stmt::AudioReset => {
                self.instrs.push(Instr::new(OP_AUDIO_RESET));
                Ok(())
            }
            Stmt::AudioListener(args) => {
                // D2: positions stay raw Q24.8 cells and vectors raw Q8.8 cells
                // (fixed literals 1.0 = 256; ints are already raw).
                for a in args { self.gen_expr(a, env, f, refs)?; }
                self.instrs.push(Instr::new(OP_AUDIO_LISTENER));
                Ok(())
            }
            Stmt::LightRadius(v) => {
                // E1: raw Q24.8 radians cell (fixed literal 0.25 = 64).
                self.gen_expr(v, env, f, refs)?;
                self.instrs.push(Instr::new(OP_LIGHT_RADIUS));
                Ok(())
            }
            Stmt::ShadowPcss(v) => {
                self.gen_expr(v, env, f, refs)?;
                self.instrs.push(Instr::new(OP_SHADOW_PCSS));
                Ok(())
            }
            Stmt::ShadowCasters(v) => {
                self.gen_expr(v, env, f, refs)?;
                self.instrs.push(Instr::new(OP_SHADOW_CASTERS));
                Ok(())
            }
            Stmt::AudioLoad { id, src, off, len, rate } => {
                let sid = *self.arrs.get(&(GLOBAL_ENT, src.clone()))
                    .ok_or_else(|| crate::diag::internal(&format!("audio source array {} missing", src)))?;
                let vt = self.gen_expr(id, env, f, refs)?;
                if vt == VT::Fixed { self.instrs.push(Instr::new(OP_F2I)); }
                self.push_const(-(sid as i32) - 1);
                for e in [off, len, rate] {
                    let t = self.gen_expr(e, env, f, refs)?;
                    if t == VT::Fixed { self.instrs.push(Instr::new(OP_F2I)); }
                }
                self.instrs.push(Instr::new(OP_AUDIO_LOAD));
                Ok(())
            }
            Stmt::AudioStop(v) => {
                let vt = self.gen_expr(v, env, f, refs)?;
                if vt == VT::Fixed { self.instrs.push(Instr::new(OP_F2I)); }
                if refs.arrays.iter().any(|a| a.name.starts_with("__wav_data")) {
                    self.instrs.push(Instr::a(OP_PHYS_BODY, 31));
                } else {
                    self.instrs.push(Instr::new(OP_AUDIO_STOP));
                }
                Ok(())
            }
            Stmt::AudioGain(v, g) => {
                let vt = self.gen_expr(v, env, f, refs)?;
                if vt == VT::Fixed { self.instrs.push(Instr::new(OP_F2I)); }
                let gt = self.gen_expr(g, env, f, refs)?;
                if gt == VT::Fixed { self.instrs.push(Instr::new(OP_F2I)); }
                self.instrs.push(Instr::new(OP_AUDIO_GAIN));
                Ok(())
            }
            Stmt::AudioMix(n) => {
                let nt = self.gen_expr(n, env, f, refs)?;
                if nt == VT::Fixed { self.instrs.push(Instr::new(OP_F2I)); }
                self.instrs.push(Instr::new(OP_AUDIO_MIX));
                Ok(())
            }
            Stmt::StrSet(id, src) | Stmt::StrAppend(id, src) => {
                let is_set = matches!(s, Stmt::StrSet(..));
                let ivt = self.gen_expr(id, env, f, refs)?;
                if ivt == VT::Fixed { self.instrs.push(Instr::new(OP_F2I)); }
                match src {
                    StrSource::Text(a) => {
                        let ta: Vec<u16> = self.ctx.texts.iter().map(|(t, _)| *t).collect();
                        let p = self.dom_pos(&ta, *a, "text")? as i32;
                        let tlen = self.ctx.texts[p as usize].1.len() as i32;
                        self.push_const(p);
                        self.push_const(0);
                        self.push_const(tlen);
                    }
                    StrSource::Arr(arr, off, len) => {
                        let aid = *self.arrs.get(&(GLOBAL_ENT, arr.clone()))
                            .ok_or_else(|| crate::diag::internal(&format!("str source array {} missing", arr)))?;
                        self.push_const(-(aid as i32) - 1);
                        let ovt = self.gen_expr(off, env, f, refs)?;
                        if ovt == VT::Fixed { self.instrs.push(Instr::new(OP_F2I)); }
                        let lvt = self.gen_expr(len, env, f, refs)?;
                        if lvt == VT::Fixed { self.instrs.push(Instr::new(OP_F2I)); }
                    }
                }
                self.instrs.push(Instr::new(if is_set { OP_STR_SET } else { OP_STR_APPEND }));
                Ok(())
            }
            Stmt::StrClear(id) => {
                let ivt = self.gen_expr(id, env, f, refs)?;
                if ivt == VT::Fixed { self.instrs.push(Instr::new(OP_F2I)); }
                self.instrs.push(Instr::new(OP_STR_CLEAR));
                Ok(())
            }
            Stmt::StrInt(id, v, slot, width) => {
                let ivt = self.gen_expr(id, env, f, refs)?;
                if ivt == VT::Fixed { self.instrs.push(Instr::new(OP_F2I)); }
                let vvt = self.gen_expr(v, env, f, refs)?;
                if vvt == VT::Fixed { self.instrs.push(Instr::new(OP_F2I)); }
                let svt = self.gen_expr(slot, env, f, refs)?;
                if svt == VT::Fixed { self.instrs.push(Instr::new(OP_F2I)); }
                let wvt = self.gen_expr(width, env, f, refs)?;
                if wvt == VT::Fixed { self.instrs.push(Instr::new(OP_F2I)); }
                self.instrs.push(Instr::new(OP_STR_INT));
                Ok(())
            }
            Stmt::TexSet { tile, src, off, w, h } => {
                let sid = *self.arrs.get(&(GLOBAL_ENT, src.clone()))
                    .ok_or_else(|| crate::diag::internal(&format!("tex_set source array {} missing", src)))?;
                self.gen_expr(tile, env, f, refs)?;
                self.push_const(sid as i32);
                self.gen_expr(off, env, f, refs)?;
                self.gen_expr(w, env, f, refs)?;
                self.gen_expr(h, env, f, refs)?;
                self.instrs.push(Instr::new(OP_TEX_SET));
                Ok(())
            }
            Stmt::MeshTile { verts, tile, repeat, filter } => {
                let vid = *self.arrs.get(&(GLOBAL_ENT, verts.clone()))
                    .ok_or_else(|| crate::diag::internal(&format!("mesh_tile array {} missing", verts)))?;
                self.push_const(vid as i32);
                self.gen_expr(tile, env, f, refs)?;
                match filter {
                    None => {
                        // Legacy 3-argument form: byte-for-byte the B1 emit.
                        self.gen_expr(repeat, env, f, refs)?;
                    }
                    Some(fe) => {
                        // 4-argument B2 form packed into the same MESH_TILE
                        // opcode's repeat stack slot:
                        //   flags = (repeat & 1) | ((filter & 3) << 1) | 8
                        // bit 3 marks the B2 perspective-correct path.
                        self.gen_expr(repeat, env, f, refs)?;
                        self.push_const(1);
                        self.instrs.push(Instr::new(OP_AND_I));
                        self.gen_expr(fe, env, f, refs)?;
                        self.push_const(3);
                        self.instrs.push(Instr::new(OP_AND_I));
                        self.push_const(1);
                        self.instrs.push(Instr::new(OP_SHL));
                        self.push_const(8);
                        self.instrs.push(Instr::new(OP_OR_I));
                        self.instrs.push(Instr::new(OP_OR_I));
                    }
                }
                self.instrs.push(Instr::new(OP_MESH_TILE));
                Ok(())
            }
            Stmt::PhysAddBox { cx, cy, cz, hx, hy, hz, q, qoff } => {
                let qid = *self.arrs.get(&(GLOBAL_ENT, q.clone()))
                    .ok_or_else(|| crate::diag::internal(&format!("phys_add_box rotor array {} missing", q)))?;
                for e in [cx, cy, cz, hx, hy, hz] {
                    self.gen_expr(e, env, f, refs)?;
                }
                self.push_const(qid as i32);
                self.gen_expr(qoff, env, f, refs)?;
                self.instrs.push(Instr::new(OP_PHYS_ADD_BOX));
                Ok(())
            }
            Stmt::PhysAddSphere { cx, cy, cz, r } => {
                for e in [cx, cy, cz, r] {
                    self.gen_expr(e, env, f, refs)?;
                }
                self.instrs.push(Instr::new(OP_PHYS_ADD_SPHERE));
                Ok(())
            }
            Stmt::PhysAddCapsule { ax, ay, az, bx, by, bz, r } => {
                for e in [ax, ay, az, bx, by, bz, r] {
                    self.gen_expr(e, env, f, refs)?;
                }
                self.instrs.push(Instr::new(OP_PHYS_ADD_CAPSULE));
                Ok(())
            }
            Stmt::PhysHit { out, off, index } => {
                let oid = *self.arrs.get(&(GLOBAL_ENT, out.clone()))
                    .ok_or_else(|| crate::diag::internal(&format!("phys_hit output array {} missing", out)))?;
                self.push_const(oid as i32);
                self.gen_expr(off, env, f, refs)?;
                self.gen_expr(index, env, f, refs)?;
                self.instrs.push(Instr::new(OP_PHYS_HIT));
                Ok(())
            }
            Stmt::PhysRayHit { out, off } => {
                let oid = *self.arrs.get(&(GLOBAL_ENT, out.clone()))
                    .ok_or_else(|| crate::diag::internal(&format!("phys_ray_hit output array {} missing", out)))?;
                self.push_const(oid as i32);
                self.gen_expr(off, env, f, refs)?;
                self.instrs.push(Instr::new(OP_PHYS_RAY_HIT));
                Ok(())
            }
            Stmt::PhysGravity { x, y, z } => {
                for e in [x, y, z] { self.gen_expr(e, env, f, refs)?; }
                self.instrs.push(Instr::new(OP_PHYS_GRAVITY));
                Ok(())
            }
            Stmt::PhysSetBodyVel { id, vx, vy, vz } => {
                for e in [id, vx, vy, vz] { self.gen_expr(e, env, f, refs)?; }
                self.instrs.push(Instr::a(OP_PHYS_BODY, 0));
                Ok(())
            }
            Stmt::PhysGetBodyPos { id, out, off } => {
                let oid = *self.arrs.get(&(GLOBAL_ENT, out.clone()))
                    .ok_or_else(|| crate::diag::internal(&format!("phys_get_body_pos output array {} missing", out)))?;
                self.gen_expr(id, env, f, refs)?;
                self.push_const(oid as i32);
                self.gen_expr(off, env, f, refs)?;
                self.instrs.push(Instr::a(OP_PHYS_BODY, 1));
                Ok(())
            }
            Stmt::PhysGetBodyVel { id, out, off } => {
                let oid = *self.arrs.get(&(GLOBAL_ENT, out.clone()))
                    .ok_or_else(|| crate::diag::internal(&format!("phys_get_body_vel output array {} missing", out)))?;
                self.gen_expr(id, env, f, refs)?;
                self.push_const(oid as i32);
                self.gen_expr(off, env, f, refs)?;
                self.instrs.push(Instr::a(OP_PHYS_BODY, 2));
                Ok(())
            }
            Stmt::PhysSetBodyAngVel { id, wx, wy, wz } => {
                for e in [id, wx, wy, wz] { self.gen_expr(e, env, f, refs)?; }
                self.instrs.push(Instr::a(OP_PHYS_BODY, 5));
                Ok(())
            }
            Stmt::PhysGetBodyAngVel { id, out, off } | Stmt::PhysGetBodyRot { id, out, off } => {
                let rot = matches!(s, Stmt::PhysGetBodyRot { .. });
                let what = if rot { "get_rot" } else { "get_ang_vel" };
                let oid = *self.arrs.get(&(GLOBAL_ENT, out.clone()))
                    .ok_or_else(|| crate::diag::internal(&format!("{} output array {} missing", what, out)))?;
                self.gen_expr(id, env, f, refs)?;
                self.push_const(oid as i32);
                self.gen_expr(off, env, f, refs)?;
                self.instrs.push(Instr::a(OP_PHYS_BODY, if rot { 7 } else { 6 }));
                Ok(())
            }
            Stmt::PhysApplyImpulse { id, ix, iy, iz, px, py, pz } => {
                for e in [id, ix, iy, iz, px, py, pz] { self.gen_expr(e, env, f, refs)?; }
                self.instrs.push(Instr::a(OP_PHYS_BODY, 8));
                Ok(())
            }
            Stmt::PhysApplyTorqueImpulse { id, tx, ty, tz } => {
                for e in [id, tx, ty, tz] { self.gen_expr(e, env, f, refs)?; }
                self.instrs.push(Instr::a(OP_PHYS_BODY, 9));
                Ok(())
            }
            Stmt::PhysSetSolver { iterations, slop, threshold } => {
                let vt = self.gen_expr(iterations, env, f, refs)?;
                self.convert(vt, VT::Int);
                self.gen_expr(slop, env, f, refs)?;
                self.gen_expr(threshold, env, f, refs)?;
                self.instrs.push(Instr::a(OP_PHYS_BODY, 10));
                Ok(())
            }
            Stmt::M4QT { m, moff, q, qoff, tx, ty, tz } => {
                let mid = *self.arrs.get(&(GLOBAL_ENT, m.clone()))
                    .ok_or_else(|| crate::diag::internal(&format!("m4qt array {} missing", m)))?;
                let qid = *self.arrs.get(&(GLOBAL_ENT, q.clone()))
                    .ok_or_else(|| crate::diag::internal(&format!("m4qt array {} missing", q)))?;
                self.push_const(mid as i32);
                self.gen_expr(moff, env, f, refs)?;
                self.push_const(qid as i32);
                self.gen_expr(qoff, env, f, refs)?;
                self.gen_num_fixed(tx, env, f, refs)?;
                self.gen_num_fixed(ty, env, f, refs)?;
                self.gen_num_fixed(tz, env, f, refs)?;
                self.instrs.push(Instr::new(OP_M4_QT));
                Ok(())
            }
            Stmt::M4Mul { d, doff, a, aoff, b, boff } => {
                let did = *self.arrs.get(&(GLOBAL_ENT, d.clone()))
                    .ok_or_else(|| crate::diag::internal(&format!("m4mul array {} missing", d)))?;
                let aid = *self.arrs.get(&(GLOBAL_ENT, a.clone()))
                    .ok_or_else(|| crate::diag::internal(&format!("m4mul array {} missing", a)))?;
                let bid = *self.arrs.get(&(GLOBAL_ENT, b.clone()))
                    .ok_or_else(|| crate::diag::internal(&format!("m4mul array {} missing", b)))?;
                self.push_const(did as i32);
                self.gen_expr(doff, env, f, refs)?;
                self.push_const(aid as i32);
                self.gen_expr(aoff, env, f, refs)?;
                self.push_const(bid as i32);
                self.gen_expr(boff, env, f, refs)?;
                self.instrs.push(Instr::new(OP_M4_MUL));
                Ok(())
            }
            Stmt::SkinV { v, voff, m, moff, x, y, z } => {
                let vid = *self.arrs.get(&(GLOBAL_ENT, v.clone()))
                    .ok_or_else(|| crate::diag::internal(&format!("skinv array {} missing", v)))?;
                let mid = *self.arrs.get(&(GLOBAL_ENT, m.clone()))
                    .ok_or_else(|| crate::diag::internal(&format!("skinv array {} missing", m)))?;
                self.push_const(vid as i32);
                self.gen_expr(voff, env, f, refs)?;
                self.push_const(mid as i32);
                self.gen_expr(moff, env, f, refs)?;
                self.gen_num_fixed(x, env, f, refs)?;
                self.gen_num_fixed(y, env, f, refs)?;
                self.gen_num_fixed(z, env, f, refs)?;
                self.instrs.push(Instr::new(OP_SKIN3));
                Ok(())
            }
            Stmt::MusicVol(vol) => {
                self.instrs.push(Instr::a(OP_MUSIC_VOL, *vol as i32));
                Ok(())
            }
            Stmt::Save(ix, v) => {
                // push slot index, then the RAW value (no conversion — slots
                // are untyped 32-bit words; the read side picks the type)
                self.gen_expr(ix, env, f, refs)?;
                self.gen_expr(v, env, f, refs)?;
                self.instrs.push(Instr::new(OP_SAVE));
                Ok(())
            }
            Stmt::Goto(a) => {
                let scene_atoms: Vec<u16> = self.ctx.scenes.iter().map(|(s, _)| *s).collect();
                let p = self.dom_pos(&scene_atoms, *a, "scene")?;
                self.instrs.push(Instr::a(OP_GOTO, p as i32));
                Ok(())
            }
            Stmt::Draw(spr, x, y, rot, scale, rgba) => {
                let spr_atoms: Vec<u16> = self.ctx.sprites.iter().map(|s| s.atom).collect();
                let p = self.dom_pos(&spr_atoms, *spr, "sprite")?;
                // x, y: to fixed
                self.gen_num_fixed(x, env, f, refs)?;
                self.gen_num_fixed(y, env, f, refs)?;
                // rot: ang value or int literal
                let rvt = self.gen_expr(rot, env, f, refs)?;
                if rvt == VT::Int {
                    // int literal -> ang units 1:1 (already pushed)
                }
                self.gen_num_fixed(scale, env, f, refs)?;
                // rgba
                let _cvt = self.gen_expr(rgba, env, f, refs)?;
                self.instrs.push(Instr::a(OP_DRAW, p as i32));
                Ok(())
            }
            Stmt::DrawText(a, x, y, rgba) => {
                let text_atoms: Vec<u16> = self.ctx.texts.iter().map(|(t, _)| *t).collect();
                let p = self.dom_pos(&text_atoms, *a, "text")?;
                self.gen_num_fixed(x, env, f, refs)?;
                self.gen_num_fixed(y, env, f, refs)?;
                self.gen_expr(rgba, env, f, refs)?;
                self.instrs.push(Instr::a(OP_DRAW_TEXT, p as i32));
                Ok(())
            }
            Stmt::DrawNum(v, x, y, rgba) => {
                let vvt = self.gen_expr(v, env, f, refs)?;
                if vvt == VT::Fixed {
                    self.instrs.push(Instr::new(OP_F2I));
                }
                self.gen_num_fixed(x, env, f, refs)?;
                self.gen_num_fixed(y, env, f, refs)?;
                self.gen_expr(rgba, env, f, refs)?;
                self.instrs.push(Instr::new(OP_DRAW_NUM));
                Ok(())
            }
            // v21 ARCADE: draw_numz(v, digits, x, y, rgba) — zero-padded
            // integer draw (the scoreboard form). Same stack shape as
            // DRAW_NUM; the digit count rides in `a`.
            Stmt::DrawNumZ(v, digits, x, y, rgba) => {
                let vvt = self.gen_expr(v, env, f, refs)?;
                if vvt == VT::Fixed {
                    self.instrs.push(Instr::new(OP_F2I));
                }
                self.gen_num_fixed(x, env, f, refs)?;
                self.gen_num_fixed(y, env, f, refs)?;
                self.gen_expr(rgba, env, f, refs)?;
                self.instrs.push(Instr::a(OP_DRAW_NUMZ, *digits as i32));
                Ok(())
            }
            Stmt::CallStmt(name, args) => {
                if name.starts_with("host_") {
                    self.gen_host_call(name, args, env, f, refs, false)?;
                    return Ok(());
                }
                if name.starts_with("dom_") || name == "jsrt" {
                    self.gen_dom_call(name, args, env, f, refs, false)?;
                    return Ok(());
                }
                if name == "print" {
                    let t = self.gen_expr(&args[0], env, f, refs)?;
                    debug_assert_eq!(t, VT::DD);
                    self.instrs.push(Instr::a(OP_MATH_EXT, DD_PRINT));
                    return Ok(());
                }
                let fi = *self.fidx.get(name)
                    .ok_or_else(|| format!("unknown fn {}", name))?;
                let target = &self.ctx.fns[fi];
                let mut arg_cells: i32 = 0;
                for (i, (_, pvt)) in target.params.iter().enumerate() {
                    let vt = self.gen_expr(&args[i], env, f, refs)?;
                    self.convert(vt, *pvt);
                    // v23.5: the arg window counts CELLS — f64 args carry two
                    arg_cells += if *pvt == VT::DD { 2 } else { 1 };
                }
                self.instrs.push(Instr::ab(OP_CALL_FN, fi as i32, arg_cells));
                Ok(())
            }
            Stmt::CallTable(tname, key, entvar) => {
                let ti = self.ctx.tables.iter().position(|t| &t.name == tname)
                    .ok_or_else(|| format!("unknown table {}", tname))?;
                self.gen_expr(key, env, f, refs)?;
                let slot = self.slot_of(env, entvar);
                self.instrs.push(Instr::ab(OP_CALL_TBL, ti as i32, slot as i32));
                Ok(())
            }
            Stmt::Return(None) => {
                // v17: void return in a VALUED fn means `return 0;`
                if f.ret.is_some() {
                    if f.ret == Some(VT::Vec4Fixed) {
                        // v23.7: `return;` in a vec4fixed fn yields (0,0,0,0).
                        self.emit_vec4_ret_zero();
                    }
                    if f.ret == Some(VT::DD) {
                        self.instrs.push(Instr::a(OP_PUSH_S8, 0));
                        self.instrs.push(Instr::a(OP_PUSH_S8, 0));
                        self.instrs.push(Instr::new(OP_RET_DD));
                    } else {
                        self.instrs.push(Instr::a(OP_PUSH_S8, 0));
                        self.instrs.push(Instr::new(OP_RET_V));
                    }
                } else {
                    self.instrs.push(Instr::new(OP_RET));
                }
                Ok(())
            }
            Stmt::Return(Some(e)) => {
                // v17 RETURN VALUES: evaluate, convert to the fn's inferred
                // type, park it in the threadlocal ret register, pop frame.
                let want = f.ret.expect("checker inferred a type for every valued fn");
                if want == VT::DD {
                    let evt = self.gen_expr(e, env, f, refs)?;
                    debug_assert_eq!(evt, VT::DD, "checker guarantees dd returns carry dd");
                    self.instrs.push(Instr::new(OP_RET_DD));
                    return Ok(());
                }
                if matches!(want, VT::F64 | VT::I64 | VT::U64) {
                    // F4 ABI v3: the return register is one 64-bit cell.
                    let evt = self.gen_expr(e, env, f, refs)?;
                    debug_assert_eq!(evt, want, "checker guarantees wide returns carry the fn's type");
                    self.instrs.push(Instr::new(OP_RET_V));
                    return Ok(());
                }
                if want == VT::Vec4Fixed {
                    // v23.7 VEC4FIXED RETURN: the ret register is one
                    // 32-bit cell, so the four Q24.8 lanes ride the hidden
                    // `__ret128` table (one 4-cell slot per vec4 fn). The
                    // value is already on the stack as x,y,z,w (w on top);
                    // each ST_GARR pops (idx, val), so the lanes are stored
                    // TOP-DOWN: k+3 first (w), then z, y, x. The ret register
                    // gets a dummy 0 — callers NEVER read it; they load the
                    // four cells right after the call (see the call site).
                    let k = self.vec4_ret_cell(self.cur_fi)?;
                    let arr = self.ret128_arr()
                        .ok_or_else(|| "internal: __ret128 array missing".to_string())?;
                    let evt = self.gen_expr(e, env, f, refs)?; // x,y,z,w
                    debug_assert_eq!(evt, VT::Vec4Fixed, "checker guarantees vec4 returns are vec4fixed");
                    for lane in (0..4).rev() {
                        self.push_const(k + lane);
                        self.instrs.push(Instr::a(OP_ST_GARR, arr as i32));
                    }
                    self.instrs.push(Instr::a(OP_PUSH_S8, 0));
                    self.instrs.push(Instr::new(OP_RET_V));
                    return Ok(());
                }
                let evt = self.gen_expr(e, env, f, refs)?;
                if want == VT::Fixed && evt == VT::Int {
                    self.instrs.push(Instr::new(OP_I2F));
                }
                self.instrs.push(Instr::new(OP_RET_V));
                Ok(())
            }
            // v17 3D: m4look — one native opcode over the rig arrays
            Stmt::M4Look { m, moff, ex, ey, ez, tx, ty, tz } => {
                let mid = *self.arrs.get(&(GLOBAL_ENT, m.clone()))
                    .ok_or_else(|| crate::diag::internal(&format!("m4look array {} missing", m)))?;
                self.push_const(mid as i32);
                self.gen_expr(moff, env, f, refs)?;
                self.gen_num_fixed(ex, env, f, refs)?;
                self.gen_num_fixed(ey, env, f, refs)?;
                self.gen_num_fixed(ez, env, f, refs)?;
                self.gen_num_fixed(tx, env, f, refs)?;
                self.gen_num_fixed(ty, env, f, refs)?;
                self.gen_num_fixed(tz, env, f, refs)?;
                self.instrs.push(Instr::new(OP_M4_LOOK));
                Ok(())
            }
            // v8 OPTIMIZER subsystem 3: Galois-lane candidate loop.
            // Emitted by opt::physics; the mask local was materialized by the
            // COLLIDE_MASK let right before this statement.
            Stmt::ForMask(var, ent_name, mask_local, body) => {
                let ei = *self.eidx.get(ent_name)
                    .ok_or_else(|| format!("unknown entity {}", ent_name))?;
                let slot = match env.locals.iter().rposition(|(n, _)| n == var) {
                    Some(s) => s,
                    None => env.locals.len(),
                };
                // v24 SCOPING FIX: truncate, not pop (mirror of the For fix)
                let d = env.locals.len();
                env.locals.push((var.clone(), VT::Ent(ei)));
                if env.locals.len() > self.cur_max_locals {
                    self.cur_max_locals = env.locals.len();
                }
                // push the mask, then open the ctz-scan loop. The window
                // base (from the mask's Let) rides in b's high bits.
                let mslot = self.slot_of(env, mask_local);
                self.instrs.push(Instr::a(OP_LD_LOCAL, mslot as i32));
                let base = self.mask_base.get(mask_local).copied().unwrap_or(0);
                let bgn = self.instrs.len();
                self.instrs.push(Instr::abc(OP_FOR_MASK_BGN, slot as i32, ei as i32 | (base << 8), 0));
                self.gen_block(body, env, f, refs)?;
                self.instrs.push(Instr::a(OP_FOR_MASK_ADV, (bgn + 1) as i32));
                let exit = self.instrs.len();
                self.instrs[bgn].c = exit as i32;
                env.locals.truncate(d);
                Ok(())
            }
            // v24 SPATIAL COLLIDE SCAN: one host opcode performs the merged
            // enter/exit edge scan (spatial.zig). All indices resolve here;
            // the 8 extra words ride the instruction stream. No stack effect.
            Stmt::SpatScan(a_name, b_name, radius, touch, enter, exit) => {
                let ai = *self.eidx.get(a_name)
                    .ok_or_else(|| crate::diag::internal(&format!("spatscan: unknown entity {}", a_name)))?;
                let bi = *self.eidx.get(b_name)
                    .ok_or_else(|| crate::diag::internal(&format!("spatscan: unknown entity {}", b_name)))?;
                let ax = self.tf_of(ai as u8, "x")?;
                let ay = self.tf_of(ai as u8, "y")?;
                let bx = self.tf_of(bi as u8, "x")?;
                let by = self.tf_of(bi as u8, "y")?;
                let touch_tf = self.tf_of(ai as u8, touch)?;
                let enter_id: u16 = match enter {
                    Some((h, _)) => {
                        let fi = *self.fidx.get(h)
                            .ok_or_else(|| crate::diag::internal(&format!("spatscan: unknown enter handler {}", h)))?;
                        fi as u16
                    }
                    None => 0xFFFF,
                };
                let exit_id: u16 = match exit {
                    Some((h, _)) => {
                        let fi = *self.fidx.get(h)
                            .ok_or_else(|| crate::diag::internal(&format!("spatscan: unknown exit handler {}", h)))?;
                        fi as u16
                    }
                    None => 0xFFFF,
                };
                let rad: i32 = (*radius as i32) << 8; // px -> Q24.8 raw
                let rad_lo = (rad & 0xFFFF) as u16;
                let rad_hi = ((rad >> 16) & 0xFFFF) as u16;
                self.instrs.push(Instr {
                    op: OP_SPATSCAN,
                    a: ai as i32,
                    b: bi as i32,
                    c: touch_tf as i32,
                    extra: vec![rad_lo, rad_hi, enter_id, exit_id, ax as u16, ay as u16, bx as u16, by as u16],
                });
                Ok(())
            }
            // v31 MERGED SAME-A PASS: N rows the collide_class pass proved
            // order-invariant (Pure/Add) — or ONE Mut-class row proved
            // B-position-write-free (the solo tight window). Rows keep the
            // SpatScan payload; the shared (a_type, radius, A's x/y) is
            // resolved once and every row contributes 6 extra words.
            // Row count is capped at 15 by gameplay::lower_collides (the
            // engine scratch is [15][MAX_ENT]) — larger same-key runs split
            // into multiple ops, which is always correct (each op reorders
            // only within its own rows).
            Stmt::SpatScanMerged(a_name, radius, rows) => {
                const MAX_MERGED_ROWS: usize = 15;
                if rows.is_empty() || rows.len() > MAX_MERGED_ROWS {
                    return Err(crate::diag::internal(&format!(
                        "spatscan_merged: {} rows (empty or > {})", rows.len(), MAX_MERGED_ROWS)));
                }
                let ai = *self.eidx.get(a_name)
                    .ok_or_else(|| crate::diag::internal(&format!("spatscan_merged: unknown entity {}", a_name)))?;
                let ax = self.tf_of(ai as u8, "x")?;
                let ay = self.tf_of(ai as u8, "y")?;
                let rad: i32 = (*radius as i32) << 8; // px -> Q24.8 raw
                let mut extra: Vec<u16> = vec![
                    (rad & 0xFFFF) as u16,
                    ((rad >> 16) & 0xFFFF) as u16,
                    ax as u16,
                    ay as u16,
                ];
                for row in rows {
                    let Stmt::SpatScan(_, b_name, row_radius, touch, enter, exit) = row else {
                        return Err(crate::diag::internal("spatscan_merged: non-SpatScan row"));
                    };
                    if row_radius != radius {
                        return Err(crate::diag::internal("spatscan_merged: row radius mismatch"));
                    }
                    let bi = *self.eidx.get(b_name)
                        .ok_or_else(|| crate::diag::internal(&format!("spatscan_merged: unknown entity {}", b_name)))?;
                    let bx = self.tf_of(bi as u8, "x")?;
                    let by = self.tf_of(bi as u8, "y")?;
                    let touch_tf = self.tf_of(ai as u8, touch)?;
                    let enter_id: u16 = match enter {
                        Some((h, _)) => {
                            let fi = *self.fidx.get(h)
                                .ok_or_else(|| crate::diag::internal(&format!("spatscan_merged: unknown enter handler {}", h)))?;
                            fi as u16
                        }
                        None => 0xFFFF,
                    };
                    let exit_id: u16 = match exit {
                        Some((h, _)) => {
                            let fi = *self.fidx.get(h)
                                .ok_or_else(|| crate::diag::internal(&format!("spatscan_merged: unknown exit handler {}", h)))?;
                            fi as u16
                        }
                        None => 0xFFFF,
                    };
                    extra.extend_from_slice(&[
                        bi as u16, touch_tf as u16, enter_id, exit_id,
                        bx as u16, by as u16,
                    ]);
                }
                self.instrs.push(Instr {
                    op: OP_SPATSCAN_MERGED,
                    a: ai as i32,
                    b: rows.len() as i32,
                    c: 0,
                    extra,
                });
                Ok(())
            }
            // opt::fsm replaces these before codegen; reaching here is a bug.
            Stmt::FsmStep(_) => Err("internal: FsmStep survived the fsm pass".into()),
            // v23 STEP 8: try/catch + throw codegen. These are Tier-1
            // statements — the tier purity fixpoint has already demoted
            // the fn to Tier-1, and the optimizer gates have skipped it.
            // Codegen lowers try/catch to zero-cost unwind tables:
            //   - The try body emits normally
            //   - A landing pad is registered for the catch
            //   - throw lowers to a jump to the landing pad
            // For the v23 bridge, we emit the body + catch_body inline
            // (the unwind table machinery is the host's job — the AOT
            // backend's C/LLVM output handles it natively via __builtin_setjmp).
            // v23.1: REAL exception lowering against the VM's handler
            // stack (OP_TRY registers {catch pc, sp, fp, slot}; OP_THROW
            // unwinds to it; OP_TRY_END drops it on normal completion).
            // The handler stack is threadlocal interpreter state — the
            // snapshot hash chain never sees it.
            Stmt::TryCatch { body, catch_var, catch_body } => {
                // catch var: one Int slot
                env.locals.push((catch_var.clone(), VT::Int));
                let slot = env.locals.len() - 1;
                if env.locals.len() > self.cur_max_locals {
                    self.cur_max_locals = env.locals.len();
                }
                let try_idx = self.instrs.len();
                self.instrs.push(Instr::ab(OP_TRY, 0, slot as i32)); // a patched below
                env.try_depth += 1;
                self.gen_block(body, env, f, refs)?;
                env.try_depth -= 1;
                self.instrs.push(Instr::new(OP_TRY_END));
                // jump over the catch body on normal completion
                let jend = self.instrs.len();
                self.instrs.push(Instr::a(OP_JMP, 0));
                // catch landing pad: the VM pushes the error value here
                let catch_pc = self.instrs.len();
                self.instrs[try_idx].a = catch_pc as i32;
                self.instrs.push(Instr::a(OP_ST_LOCAL, slot as i32));
                self.gen_block(catch_body, env, f, refs)?;
                let after = self.instrs.len();
                self.instrs[jend].a = after as i32;
                Ok(())
            }
            Stmt::Throw(e) => {
                let _ = self.gen_expr(e, env, f, refs)?; // Int error code
                self.instrs.push(Instr::new(OP_THROW));
                Ok(())
            }
        }
    }

    /// v23.1: balanced binary-search dispatch for `switch`. Emits
    /// equality probes against the sorted, widened label values; equality
    /// jumps straight to the arm's leaf (patched later), less-than recurses
    /// left, fallthrough recurses right. O(log N) comparisons per frame
    /// instead of the old O(N) linear chain.
    fn emit_switch_search(
        &mut self,
        entries: &[(i64, usize)],
        t: usize,
        is_fixed_scrut: bool,
        leaf_jumps: &mut [Vec<usize>],
        nomatch_jumps: &mut Vec<usize>,
        lo: usize,
        hi: usize,
    ) {
        // empty range: nothing can match here — route to the default
        if lo >= hi {
            let j = self.instrs.len();
            self.instrs.push(Instr::a(OP_JMP, 0));
            nomatch_jumps.push(j);
            return;
        }
        let mid = (lo + hi) / 2;
        let (val, arm) = entries[mid];
        // probe: x == val ?
        self.instrs.push(Instr::a(OP_LD_LOCAL, t as i32));
        self.push_const(val as i32);
        self.instrs.push(Instr::new(if is_fixed_scrut { OP_EQ_F } else { OP_EQ_I }));
        let jeq = self.instrs.len();
        self.instrs.push(Instr::a(OP_JNZ, 0));
        if hi - lo > 1 {
            // x < val ? -> left half; fallthrough -> right half
            self.instrs.push(Instr::a(OP_LD_LOCAL, t as i32));
            self.push_const(val as i32);
            self.instrs.push(Instr::new(if is_fixed_scrut { OP_LT_F } else { OP_LT_I }));
            let jlt = self.instrs.len();
            self.instrs.push(Instr::a(OP_JNZ, 0));
            self.emit_switch_search(entries, t, is_fixed_scrut, leaf_jumps, nomatch_jumps, mid + 1, hi);
            let next = self.instrs.len();
            self.instrs[jlt].a = next as i32;
            self.emit_switch_search(entries, t, is_fixed_scrut, leaf_jumps, nomatch_jumps, lo, mid);
        } else {
            // single-entry range: not-equal means no match anywhere
            let j = self.instrs.len();
            self.instrs.push(Instr::a(OP_JMP, 0));
            nomatch_jumps.push(j);
        }
        // equality lands here — jump to the arm's leaf (emitted later)
        self.instrs[jeq].a = self.instrs.len() as i32;
        let j = self.instrs.len();
        self.instrs.push(Instr::a(OP_JMP, 0));
        leaf_jumps[arm].push(j);
    }

    fn gen_assign(&mut self, target: &Expr, op: AssignOp, val: &Expr, env: &mut Env, f: &FnInfo, refs: &CtxRefs) -> Result<(), String> {
        // v11 ARRAYS: element store / compound element update. The index is
        // evaluated exactly ONCE (DUP keeps it under the element for the
        // store), so rand()-carrying indices stay deterministic.
        // v17: gen_arr_index flattens 2-D accesses and emits the wrapped
        // linear cell index (each axis evaluated once on its own).
        if let Expr::Index(_base, _ix) = target {
            let (arr_id, elem_vt, ent_var) = self.gen_arr_index(target, env, f, refs)?;
            let earr_slot = ent_var.as_ref().map(|v| self.slot_of(env, v)).unwrap_or(0);
            match op {
                AssignOp::Set => {
                    // [idx] -> push val -> store
                    let vvt = self.gen_expr(val, env, f, refs)?;
                    self.convert(vvt, elem_vt);
                }
                _ => {
                    // [idx] -> DUP -> load elem -> push val -> op -> store
                    self.instrs.push(Instr::new(OP_DUP));
                    let ld_op = if self.ctx.arrays[arr_id].ent == GLOBAL_ENT { OP_LD_GARR } else { OP_LD_EARR };
                    if self.ctx.arrays[arr_id].ent == GLOBAL_ENT {
                        self.instrs.push(Instr::a(ld_op, arr_id as i32));
                    } else {
                        self.instrs.push(Instr::ab(ld_op, earr_slot as i32, arr_id as i32));
                    }
                    let vvt = self.gen_expr(val, env, f, refs)?;
                    if let (VT::Fixed, VT::Int) = (elem_vt, vvt) { self.instrs.push(Instr::new(OP_I2F)); }
                    let opn = match (elem_vt, op) {
                        (VT::Fixed, AssignOp::Add) => OP_ADD_F,
                        (VT::Fixed, AssignOp::Sub) => OP_SUB_F,
                        (VT::Fixed, AssignOp::Mul) => OP_MUL_F,
                        // v23.1: the full compound-assign family
                        (VT::Fixed, AssignOp::Div) => OP_DIV_F,
                        (_, AssignOp::Add) => OP_ADD_I,
                        (_, AssignOp::Sub) => OP_SUB_I,
                        (_, AssignOp::Mul) => OP_MUL_I,
                        (_, AssignOp::Div) => OP_DIV_I,
                        (_, AssignOp::Mod) => OP_MOD_I,
                        (_, AssignOp::And) => OP_AND_I,
                        (_, AssignOp::Or) => OP_OR_I,
                        (_, AssignOp::Xor) => OP_XOR_I,
                        (_, AssignOp::Shl) => OP_SHL,
                        (_, AssignOp::Shr) => OP_SHR,
                        // v66.1 >>>: same i32 shift (see the binop note) —
                        // the game's >>> operands are non-negative payloads.
                        (_, AssignOp::UShr) => OP_SHR,
                        (VT::Fixed, AssignOp::Set) | (_, AssignOp::Set) => unreachable!(),
                    };
                    self.instrs.push(Instr::new(opn));
                }
            }
            // store: pops result, pops idx
            if self.ctx.arrays[arr_id].ent == GLOBAL_ENT {
                self.instrs.push(Instr::a(OP_ST_GARR, arr_id as i32));
            } else {
                self.instrs.push(Instr::ab(OP_ST_EARR, earr_slot as i32, arr_id as i32));
            }
            return Ok(());
        }
        // determine target kind + type
        let (tvt, ent_u8, tf_or_slot, is_local, name) = match target {
            Expr::Ident(name) => {
                if let Some(slot) = env.locals.iter().rposition(|(n, _)| n == name) {
                    let vt = env.locals[slot].1;
                    (vt, 0xFFu8, slot, true, name.clone())
                } else if let Some(gi) = self.gidx.get(name) {
                    (self.ctx.globals[*gi].vt, GLOBAL_ENT, *gi, false, name.clone())
                } else { return Err(format!("unknown variable {}", name)); }
            }
            Expr::Field(base, fname) => {
                match &**base {
                    Expr::Ident(v) => {
                        // v20 POOLS: `t.x` where t is a pool handle — its own
                        // load/store opcode pair (a=handle slot, b=global pfield)
                        if let Some((_, VT::Pool(pi))) = env.locals.iter().rev().find(|(n, _)| n == v) {
                            let fi = self.ctx.pools[*pi].fields.iter().position(|x| &x.name == fname)
                                .ok_or_else(|| format!("pool {} has no field {}", v, fname))?;
                            let pf = self.pf_of(*pi, fname)?;
                            let pvt = self.ctx.pools[*pi].fields[fi].vt;
                            let slot = self.slot_of(env, v);
                            // v23.6: f64 fields move (lo, hi) via the 64 ops.
                            // v23.7 Gate 1 (wire v10): vec4fixed fields move
                            // FOUR lane cells via the LD4/ST4 whole-vector ops.
                            // v54: i64/u64 pool fields move (lo, hi) via the
                            // SAME 64 ops (the tag-8/9 schema widths are 2).
                            let ld_op = match pvt { VT::F64 | VT::I64 | VT::U64 => OP_PL_LD64, VT::Vec4Fixed => OP_PL_LD4, _ => OP_PL_LD };
                            let st_op = match pvt { VT::F64 | VT::I64 | VT::U64 => OP_PL_ST64, VT::Vec4Fixed => OP_PL_ST4, _ => OP_PL_ST };
                            // load current (compound ops)
                            if op != AssignOp::Set {
                                self.instrs.push(Instr::ab(ld_op, slot as i32, pf as i32));
                            }
                            let vvt = self.gen_expr(val, env, f, refs)?;
                            if op != AssignOp::Set {
                                match (pvt, vvt) {
                                    (VT::Fixed, VT::Int) => { self.instrs.push(Instr::new(OP_I2F)); }
                                    (VT::F64, VT::Int) => { self.instrs.push(Instr::new(OP_I2F64)); }
                                    (VT::F64, VT::Fixed) => { self.instrs.push(Instr::new(OP_FIX2F64)); }
                                    (VT::F64, VT::F32) => { self.instrs.push(Instr::new(OP_F322F64)); }
                                    // v54: int widens into the 64-bit pair
                                    (VT::I64, VT::Int) => { self.instrs.push(Instr::new(OP_I2I64)); }
                                    (VT::U64, VT::Int) => { self.instrs.push(Instr::new(OP_U2I64)); }
                                    _ => {}
                                }
                            } else {
                                self.convert(vvt, pvt);
                            }
                            use AssignOp::*;
                            match (pvt, op) {
                                (VT::Fixed, Add) => self.instrs.push(Instr::new(OP_ADD_F)),
                                (VT::Fixed, Sub) => self.instrs.push(Instr::new(OP_SUB_F)),
                                (VT::Fixed, Mul) => self.instrs.push(Instr::new(OP_MUL_F)),
                                (VT::F32, Add) => self.instrs.push(Instr::new(OP_F32_ADD)),
                                (VT::F32, Sub) => self.instrs.push(Instr::new(OP_F32_SUB)),
                                (VT::F32, Mul) => self.instrs.push(Instr::new(OP_F32_MUL)),
                                (VT::F32, Set) => {}
                                (VT::F64, Add) => self.instrs.push(Instr::new(OP_F64_ADD)),
                                (VT::F64, Sub) => self.instrs.push(Instr::new(OP_F64_SUB)),
                                (VT::F64, Mul) => self.instrs.push(Instr::new(OP_F64_MUL)),
                                (VT::F64, Div) => self.instrs.push(Instr::new(OP_F64_DIV)),
                                (VT::F64, Set) => {}
                                // v54: the 64-bit integer compound family
                                (VT::I64, Add) | (VT::U64, Add) => self.instrs.push(Instr::new(OP_I64_ADD)),
                                (VT::I64, Sub) | (VT::U64, Sub) => self.instrs.push(Instr::new(OP_I64_SUB)),
                                (VT::I64, Mul) | (VT::U64, Mul) => self.instrs.push(Instr::new(OP_I64_MUL)),
                                (VT::I64, Div) => self.instrs.push(Instr::new(OP_I64_DIV_S)),
                                (VT::U64, Div) => self.instrs.push(Instr::new(OP_I64_DIV_U)),
                                (VT::I64, Mod) => self.instrs.push(Instr::new(OP_I64_MOD_S)),
                                (VT::U64, Mod) => self.instrs.push(Instr::new(OP_I64_MOD_U)),
                                (VT::I64, And) | (VT::U64, And) => self.instrs.push(Instr::new(OP_I64_AND)),
                                (VT::I64, Or) | (VT::U64, Or) => self.instrs.push(Instr::new(OP_I64_OR)),
                                (VT::I64, Xor) | (VT::U64, Xor) => self.instrs.push(Instr::new(OP_I64_XOR)),
                                (VT::I64, Shl) | (VT::U64, Shl) => self.instrs.push(Instr::new(OP_I64_SHL)),
                                (VT::I64, Shr) => self.instrs.push(Instr::new(OP_I64_SHR_S)),
                                (VT::U64, Shr) => self.instrs.push(Instr::new(OP_I64_SHR_U)),
                                (VT::I64, Set) | (VT::U64, Set) => {}
                                // v23.7 Gate 1: whole-vector pool compound assign
                                (VT::Vec4Fixed, Add) => self.instrs.push(Instr::new(OP_VEC4F_ADD)),
                                (VT::Vec4Fixed, Sub) => self.instrs.push(Instr::new(OP_VEC4F_SUB)),
                                (VT::Vec4Fixed, Mul) => self.instrs.push(Instr::new(OP_VEC4F_MUL)),
                                (VT::Vec4Fixed, Div) => self.instrs.push(Instr::new(OP_VEC4F_DIV)),
                                (VT::Vec4Fixed, Set) => {}
                                // v23.7 part 5: packed-u8 pool compound assign —
                                // the one-cell load feeds VEC4U_ADD (lane-wise,
                                // per-lane wrap) and the one-cell store lands it.
                                (VT::Vec4U8, Add) => self.instrs.push(Instr::new(OP_VEC4U_ADD)),
                                (VT::Vec4U8, Set) => {}
                                (VT::Int, Add) | (VT::Ang, Add) => self.instrs.push(Instr::new(OP_ADD_I)),
                                (VT::Int, Sub) | (VT::Ang, Sub) => self.instrs.push(Instr::new(OP_SUB_I)),
                                (VT::Int, Mul) => self.instrs.push(Instr::new(OP_MUL_I)),
                                (VT::Bool, Set) | (VT::Ang, Set) | (VT::Int, Set) | (VT::Fixed, Set) => {}
                                _ => return Err(format!("internal: bad compound pool assign {:?} {:?}", pvt, op)),
                            }
                            self.instrs.push(Instr::ab(st_op, slot as i32, pf as i32));
                            return Ok(());
                        }
                        if let Some((_, VT::Ent(ei))) = env.locals.iter().rev().find(|(n, _)| n == v) {
                            let fi = self.ctx.entities[*ei].fields.iter().position(|x| &x.name == fname)
                                .ok_or_else(|| format!("entity {} no field {}", v, fname))?;
                            (self.ctx.entities[*ei].fields[fi].vt, *ei as u8, fi, false, fname.clone())
                        } else { return Err(format!("{} not entity", v)); }
                    }
                    _ => return Err("bad target".into()),
                }
            }
            _ => return Err("bad target".into()),
        };
        // tf index for non-local targets
        let tf_idx = if is_local { None } else {
            Some(self.tf_of(ent_u8, &name)?)
        };

        // load current value for compound ops
        if op != AssignOp::Set {
            if is_local {
                // F4 ABI v3: wide scalar = one slot, dd = two wide slots.
                if matches!(tvt, VT::F64 | VT::I64 | VT::U64) {
                    self.instrs.push(Instr::a(OP_LD_LOCAL, tf_or_slot as i32));
                } else if tvt == VT::DD {
                    for k in 0..2 { self.instrs.push(Instr::a(OP_LD_LOCAL, (tf_or_slot + k) as i32)); }
                } else {
                    self.instrs.push(Instr::a(OP_LD_LOCAL, tf_or_slot as i32));
                }
            } else if ent_u8 == GLOBAL_ENT {
                self.instrs.push(Instr::a(OP_LD_GLBL, tf_idx.unwrap() as i32));
            } else {
                let slot = self.slot_of(env, &field_var_name(target));
                self.instrs.push(Instr::ab(OP_LD_ENT, slot as i32, tf_idx.unwrap() as i32));
            }
        }

        // value
        let vvt = self.gen_expr(val, env, f, refs)?;

        use AssignOp::*;
        // conversion for compound arithmetic
        if op != Set {
            if let (VT::Fixed, VT::Int) = (tvt, vvt) { self.instrs.push(Instr::new(OP_I2F)); }
            // v54: an int compound value widens onto the loaded 64-bit pair
            if let (VT::I64, VT::Int) = (tvt, vvt) { self.instrs.push(Instr::new(OP_I2I64)); }
            if let (VT::U64, VT::Int) = (tvt, vvt) { self.instrs.push(Instr::new(OP_U2I64)); }
            if tvt == VT::DD { self.convert_to_dd(vvt); }
        } else {
            self.convert(vvt, tvt);
        }
        // apply op
        match (tvt, op) {
            // v23.7 M2: WHOLE-VECTOR compound assign — the load pushed four
            // lane cells, the value pushed four, the vec4 op folds them and
            // the tag-7 store consumes four (schema-dispatched).
            (VT::Vec4Fixed, Add) => self.instrs.push(Instr::new(OP_VEC4F_ADD)),
            (VT::Vec4Fixed, Sub) => self.instrs.push(Instr::new(OP_VEC4F_SUB)),
            (VT::Vec4Fixed, Mul) => self.instrs.push(Instr::new(OP_VEC4F_MUL)),
            (VT::Vec4Fixed, Div) => self.instrs.push(Instr::new(OP_VEC4F_DIV)),
            (VT::Vec4Fixed, Set) => {}
            (VT::Fixed, Add) => self.instrs.push(Instr::new(OP_ADD_F)),
            (VT::Fixed, Sub) => self.instrs.push(Instr::new(OP_SUB_F)),
            (VT::Fixed, Mul) => self.instrs.push(Instr::new(OP_MUL_F)),
            (VT::F32, Add) => self.instrs.push(Instr::new(OP_F32_ADD)),
            (VT::F32, Sub) => self.instrs.push(Instr::new(OP_F32_SUB)),
            (VT::F32, Mul) => self.instrs.push(Instr::new(OP_F32_MUL)),
            (VT::F32, Set) => {}
            // v23.1: f64 compound ops (two-cell operands, two-cell result)
            (VT::F64, Add) => self.instrs.push(Instr::new(OP_F64_ADD)),
            (VT::F64, Sub) => self.instrs.push(Instr::new(OP_F64_SUB)),
            (VT::F64, Mul) => self.instrs.push(Instr::new(OP_F64_MUL)),
            (VT::F64, Div) => self.instrs.push(Instr::new(OP_F64_DIV)),
            (VT::F64, Set) => {}
            (VT::DD, Add) => self.instrs.push(Instr::a(OP_MATH_EXT, DD_ADD)),
            (VT::DD, Sub) => self.instrs.push(Instr::a(OP_MATH_EXT, DD_SUB)),
            (VT::DD, Mul) => self.instrs.push(Instr::a(OP_MATH_EXT, DD_MUL)),
            (VT::DD, Div) => self.instrs.push(Instr::a(OP_MATH_EXT, DD_DIV)),
            (VT::DD, Set) => {}
            // v54: the 64-bit integer compound family — MUST sit before the
            // wildcard (_, Div/Mod/...) arms below (those emit the 32-bit ops,
            // which would fold two-cell operands wrongly).
            (VT::I64, Add) | (VT::U64, Add) => self.instrs.push(Instr::new(OP_I64_ADD)),
            (VT::I64, Sub) | (VT::U64, Sub) => self.instrs.push(Instr::new(OP_I64_SUB)),
            (VT::I64, Mul) | (VT::U64, Mul) => self.instrs.push(Instr::new(OP_I64_MUL)),
            (VT::I64, Div) => self.instrs.push(Instr::new(OP_I64_DIV_S)),
            (VT::U64, Div) => self.instrs.push(Instr::new(OP_I64_DIV_U)),
            (VT::I64, Mod) => self.instrs.push(Instr::new(OP_I64_MOD_S)),
            (VT::U64, Mod) => self.instrs.push(Instr::new(OP_I64_MOD_U)),
            (VT::I64, And) | (VT::U64, And) => self.instrs.push(Instr::new(OP_I64_AND)),
            (VT::I64, Or) | (VT::U64, Or) => self.instrs.push(Instr::new(OP_I64_OR)),
            (VT::I64, Xor) | (VT::U64, Xor) => self.instrs.push(Instr::new(OP_I64_XOR)),
            (VT::I64, Shl) | (VT::U64, Shl) => self.instrs.push(Instr::new(OP_I64_SHL)),
            (VT::I64, Shr) => self.instrs.push(Instr::new(OP_I64_SHR_S)),
            (VT::U64, Shr) => self.instrs.push(Instr::new(OP_I64_SHR_U)),
            (VT::I64, Set) | (VT::U64, Set) => {}
            // v23.1: the full compound-assign family
            (VT::Fixed, Div) => self.instrs.push(Instr::new(OP_DIV_F)),
            (VT::F32, Div) => self.instrs.push(Instr::new(OP_F32_DIV)),
            (_, Div) => self.instrs.push(Instr::new(OP_DIV_I)),
            (_, Mod) => self.instrs.push(Instr::new(OP_MOD_I)),
            (_, And) => self.instrs.push(Instr::new(OP_AND_I)),
            (_, Or) => self.instrs.push(Instr::new(OP_OR_I)),
            (_, Xor) => self.instrs.push(Instr::new(OP_XOR_I)),
            (_, Shl) => self.instrs.push(Instr::new(OP_SHL)),
            (_, Shr) => self.instrs.push(Instr::new(OP_SHR)),
            // v66.1: >>> — the VM has no unsigned-shift opcode; the game's
            // >>> operates on non-negative Q24.8/u32 payloads where >>> == >>
            // exactly (all rgba unpacking sites). Positive-only: LAWFUL.
            (_, UShr) => self.instrs.push(Instr::new(OP_SHR)),
            // v23.1: vec4u8 lane-wise +=
            (VT::Vec4U8, Add) => self.instrs.push(Instr::new(OP_VEC4U_ADD)),
            (VT::Vec4U8, Set) => {}
            (VT::Int, Add) | (VT::Ang, Add) => self.instrs.push(Instr::new(OP_ADD_I)),
            (VT::Int, Sub) | (VT::Ang, Sub) => self.instrs.push(Instr::new(OP_SUB_I)),
            (VT::Int, Mul) => self.instrs.push(Instr::new(OP_MUL_I)),
            (VT::Bool, Set) | (VT::Ang, Set) | (VT::Int, Set) | (VT::Fixed, Set) => {}
            _ => return Err(format!("internal: bad compound assign {:?} {:?} (name={}, is_local={})", tvt, op, name, is_local)),
        }
        // auto-wrap injection: POSITION fields — exactly "x"/"y", matching
        // the auto-integrator's registered x/vx, y/vy pairs — get a bitwise
        // AND mask on store (the documented "you never write the wrap" rule).
        //
        // CRITICAL: match EXACT names, never suffixes. The old ends_with('x'/'y')
        // test also caught vx/vy (velocities!) — masking those corrupted their
        // sign domain: a stored -98px/frame became 130,974 raw, after which
        // every drag (`v -= v/40`), clamp, and accumulation operated on a
        // garbage magnitude. Negative velocities then "unwound" through the
        // wrap domain at up to 250px/frame — the ships-and-enemies-
        // teleporting bug. Only integrator-managed positions wrap; velocities
        // stay pure Q24.8 two's-complement.
        if self.ctx.game.wrap && tvt == VT::Fixed && (name == "x" || name == "y") {
            // v7: wrap domain is the WORLD (defaults to the screen — v1
            // behavior when no world_w/world_h is declared)
            let dim = if name == "x" {
                self.ctx.game.world_w.unwrap_or(self.ctx.game.width)
            } else {
                self.ctx.game.world_h.unwrap_or(self.ctx.game.height)
            };
            let mask = ((dim as i64) << 8) - 1;
            let mask = mask as i32;
            if (-128..=127).contains(&mask) {
                self.instrs.push(Instr::a(OP_PUSH_S8, mask));
            } else {
                let pi = self.pool_idx(mask);
                self.instrs.push(Instr::a(OP_PUSH_POOL, pi as i32));
            }
            self.instrs.push(Instr::new(OP_AND_I));
        }
        // store
        if is_local {
            // F4 ABI v3: wide scalar store = one cell, dd = two cells.
            if matches!(tvt, VT::F64 | VT::I64 | VT::U64) {
                self.instrs.push(Instr::a(OP_ST_LOCAL, tf_or_slot as i32));
            } else if tvt == VT::DD {
                self.instrs.push(Instr::a(OP_ST_LOCAL, (tf_or_slot + 1) as i32));
                self.instrs.push(Instr::a(OP_ST_LOCAL, tf_or_slot as i32));
            } else {
                self.instrs.push(Instr::a(OP_ST_LOCAL, tf_or_slot as i32));
            }
        } else if ent_u8 == GLOBAL_ENT {
            self.instrs.push(Instr::a(OP_ST_GLBL, tf_idx.unwrap() as i32));
        } else {
            let slot = self.slot_of(env, &field_var_name(target));
            self.instrs.push(Instr::ab(OP_ST_ENT, slot as i32, tf_idx.unwrap() as i32));
        }
        Ok(())
    }

    /// F3: promote a scalar numeric value on the stack to dd. Values are
    /// assumed already on the stack in their native representation. Exact
    /// where the scalar type allows (int/i64/f32/fixed); u64 goes through
    /// f64 (documented: exact only to 2^53).
    fn convert_to_dd(&mut self, from: VT) {
        match from {
            VT::DD => {}
            VT::F64 => self.instrs.push(Instr::a(OP_MATH_EXT, DD_FROM_F64)),
            VT::F32 => self.instrs.push(Instr::a(OP_MATH_EXT, DD_FROM_F32)),
            VT::Int => { self.instrs.push(Instr::new(OP_I2I64)); self.instrs.push(Instr::a(OP_MATH_EXT, DD_FROM_I64)); }
            VT::Fixed => { self.instrs.push(Instr::new(OP_FIX2F64)); self.instrs.push(Instr::a(OP_MATH_EXT, DD_FROM_F64)); }
            VT::I64 => self.instrs.push(Instr::a(OP_MATH_EXT, DD_FROM_I64)),
            VT::U64 => { self.instrs.push(Instr::new(OP_U642F64)); self.instrs.push(Instr::a(OP_MATH_EXT, DD_FROM_F64)); }
            _ => {}
        }
    }

    fn convert(&mut self, from: VT, to: VT) {
        match (from, to) {
            (_, VT::DD) => { self.convert_to_dd(from); }
            (VT::DD, VT::F64) => self.instrs.push(Instr::a(OP_MATH_EXT, DD_TO_F64)),
            (VT::DD, VT::I64) => self.instrs.push(Instr::a(OP_MATH_EXT, DD_TO_I64)),
            (VT::DD, VT::F32) => self.instrs.push(Instr::a(OP_MATH_EXT, DD_TO_F32)),
            (VT::Int, VT::Fixed) => self.instrs.push(Instr::new(OP_I2F)),
            (VT::Fixed, VT::Int) => self.instrs.push(Instr::new(OP_F2I)),
            // v23.5: f64 arg widening (2-cell results, lo then hi)
            (VT::Int, VT::F64) => self.instrs.push(Instr::new(OP_I2F64)),
            (VT::Fixed, VT::F64) => self.instrs.push(Instr::new(OP_FIX2F64)),
            (VT::F32, VT::F64) => self.instrs.push(Instr::new(OP_F322F64)),
            // v54: the 64-bit integer lattice (i64 <-> u64 is a bit-exact
            // retag — NO opcode, the two-cell pair passes through).
            (VT::Int, VT::I64) => self.instrs.push(Instr::new(OP_I2I64)),
            (VT::Int, VT::U64) => self.instrs.push(Instr::new(OP_U2I64)),
            (VT::I64, VT::Int) | (VT::U64, VT::Int) => self.instrs.push(Instr::new(OP_I642I)),
            (VT::I64, VT::F64) => self.instrs.push(Instr::new(OP_I642F64)),
            (VT::U64, VT::F64) => self.instrs.push(Instr::new(OP_U642F64)),
            (VT::F64, VT::I64) => self.instrs.push(Instr::new(OP_F642I64)),
            (VT::F64, VT::U64) => self.instrs.push(Instr::new(OP_F642U64)),
            // F5c: i64 -> legacy Q24.8 via the exact f64 bridge.
            (VT::I64, VT::Fixed) => { self.instrs.push(Instr::new(OP_I642F64)); self.instrs.push(Instr::new(OP_F642FIX)); }
            _ => {}
        }
    }

    /// v23.7: the `__ret128` array id (the hidden vec4fixed return channel).
    /// Present iff at least one fn returns vec4fixed.
    fn ret128_arr(&self) -> Option<usize> {
        self.arrs.get(&(GLOBAL_ENT, "__ret128".to_string())).copied()
    }

    /// v23.7: the FIRST cell index of the current fn's `__ret128` slot
    /// (cells k..k+4 hold x,y,z,w).
    fn vec4_ret_cell(&self, fi: usize) -> Result<i32, String> {
        let slot = self.ctx.ret128_slot.get(fi).copied().flatten()
            .ok_or_else(|| "internal: vec4fixed fn has no __ret128 slot".to_string())?;
        Ok(slot as i32 * 4)
    }

    /// v23.7: store (0,0,0,0) into the current fn's __ret128 slot (for
    /// `return;` and fall-off-the-end in a vec4fixed fn). Stack-neutral.
    fn emit_vec4_ret_zero(&mut self) {
        let k = self.vec4_ret_cell(self.cur_fi).expect("internal: vec4fixed fn has no __ret128 slot");
        let arr = self.ret128_arr().expect("internal: __ret128 array missing");
        for lane in 0..4 {
            self.push_const(0);
            self.push_const(k + lane);
            self.instrs.push(Instr::a(OP_ST_GARR, arr as i32));
        }
    }

    fn slot_of(&self, env: &Env, name: &str) -> usize {
        env.locals.iter().rposition(|(n, _)| n == name)
            .unwrap_or(0) // checker guarantees existence
    }

    /// v17: allocate a compiler temporary local. The name carries '#', which
    /// the lexer can never produce in an identifier, so it can't collide
    /// with user locals. Temps are NOT recycled (user `let`s inside
    /// expressions' enclosing statements push between allocations — index
    /// shifts would corrupt already-emitted LD/ST slots); they count toward
    /// the 32-slot frame exactly like hand-written locals, loudly.
    fn temp_local(&mut self, env: &mut Env) -> usize {
        let name = format!("#t{}", env.temp_n);
        env.temp_n += 1;
        env.locals.push((name, VT::Int));
        if env.locals.len() > self.cur_max_locals {
            self.cur_max_locals = env.locals.len();
        }
        env.locals.len() - 1
    }

    /// v23.1: loop-carried temps (while conditions, for-num bounds) are
    /// referenced by BACK-EDGES — code that re-executes after the statement
    /// ends — so they use the '#lp_' prefix the recycler skips and live for
    /// the fn's lifetime (a few slots per loop, bounded by the frame limit
    /// exactly like the pre-recycling status quo).
    fn temp_local_loop(&mut self, env: &mut Env) -> usize {
        let name = format!("#lp{}", env.temp_n);
        env.temp_n += 1;
        env.locals.push((name, VT::Int));
        if env.locals.len() > self.cur_max_locals {
            self.cur_max_locals = env.locals.len();
        }
        env.locals.len() - 1
    }

    /// temps stay allocated for the fn's lifetime (see temp_local) — release
    /// is a no-op kept for call-site readability.
    fn release_temp(&mut self, _env: &mut Env, _slot: usize) {}

    /// v17 2-D ARRAYS: emit the (wrapped, linear) element index for an access
    /// — `grid[i][j]` evaluates i and j ONCE each, wraps every axis on its own
    /// extent (AND when the extent is a power of two, MOD otherwise — the
    /// same no-trap contract as 1-D), and combines row-major
    /// (linear = i*W + j). Literal indices fold to one constant.
    /// Returns (array id, elem type, entity handle var for entity arrays).
    fn gen_arr_index(
        &mut self,
        base: &Expr,
        env: &mut Env,
        f: &FnInfo,
        refs: &CtxRefs,
    ) -> Result<(usize, VT, Option<String>), String> {
        use crate::checker::flatten_arr_access;
        let (root, indices) = flatten_arr_access(base);
        let ent_var = match root {
            Expr::Field(inner, _) => match &**inner {
                Expr::Ident(v) => Some(v.clone()),
                _ => return Err(crate::diag::internal("bad array base")),
            },
            _ => None,
        };
        let key = match root {
            Expr::Ident(name) => (GLOBAL_ENT, name.clone()),
            Expr::Field(_inner, fname) => {
                let v = ent_var.clone().ok_or_else(|| crate::diag::internal("bad array base"))?;
                let ei = match env.locals.iter().rev().find(|(n, _)| *n == v).map(|(_, vt)| *vt) {
                    Some(VT::Ent(ei)) => ei,
                    _ => return Err(format!("'{}' is not an entity variable", v)),
                };
                (ei as u8, fname.clone())
            }
            _ => return Err(crate::diag::internal("bad array base")),
        };
        let arr_id = *self.arrs.get(&key)
            .ok_or_else(|| String::from("internal: array id missing"))?;
        let a = &self.ctx.arrays[arr_id];
        let elem = a.elem;

        if a.dims.is_empty() {
            // 1-D (the v11 path): evaluate the single index as before
            let ix = indices.into_iter().next()
                .ok_or_else(|| crate::diag::internal("1-D access with no index"))?;
            self.gen_expr(ix, env, f, refs)?;
            return Ok((arr_id, elem, ent_var));
        }

        // 2-D: fold literals; otherwise per-axis wrap + row-major combine.
        let all_lit = indices.iter().all(|ix| matches!(ix, Expr::IntLit(_)));
        if all_lit {
            let mut lin: i64 = 0;
            for (d, ix) in indices.iter().enumerate() {
                if let Expr::IntLit(v) = ix {
                    lin = lin * (a.dims[d] as i64) + (*v as i64);
                }
            }
            self.push_const(lin as i32);
            return Ok((arr_id, elem, ent_var));
        }
        // first axis: evaluate + wrap
        let wrap_axis = |g: &mut Gen, extent: u32| {
            if extent.is_power_of_two() {
                g.push_const((extent - 1) as i32);
                g.instrs.push(Instr::new(OP_AND_I));
            } else {
                g.push_const(extent as i32);
                g.instrs.push(Instr::new(OP_MOD_I));
            }
        };
        self.gen_expr(indices[0], env, f, refs)?;
        wrap_axis(self, a.dims[0]);
        // subsequent axes: lin = lin * extent + idx (idx wrapped)
        for (d, ix) in indices.iter().enumerate().skip(1) {
            let extent = a.dims[d];
            // stack: [lin] -> temp, evaluate + wrap idx, multiply, add back
            let t = self.temp_local(env);
            self.instrs.push(Instr::a(OP_ST_LOCAL, t as i32));
            self.gen_expr(ix, env, f, refs)?;
            wrap_axis(self, extent);
            self.push_const(extent as i32);
            self.instrs.push(Instr::new(OP_MUL_I));
            self.instrs.push(Instr::a(OP_LD_LOCAL, t as i32));
            self.instrs.push(Instr::new(OP_ADD_I));
        }
        Ok((arr_id, elem, ent_var))
    }

    fn dom_arg_f32(&mut self, e: &Expr, env: &mut Env, f: &FnInfo, refs: &CtxRefs) -> Result<(), String> {
        let vt = self.gen_expr(e, env, f, refs)?;
        match vt {
            VT::F32 => {}
            VT::Fixed => self.instrs.push(Instr::new(OP_FIX2F32)),
            VT::Int | VT::Bool => self.instrs.push(Instr::new(OP_I2F32)),
            other => return Err(format!("DOM argument has unsupported type {:?}", other)),
        }
        Ok(())
    }

    fn gen_host_call(&mut self, name: &str, args: &[Expr], env: &mut Env, f: &FnInfo, refs: &CtxRefs, want: bool) -> Result<VT, String> {
        let sig = crate::host_surface::lookup(name)
            .ok_or_else(|| crate::diag::internal(&format!("unknown host intrinsic {}", name)))?;
        if args.len() != sig.params.len() {
            return Err(format!("host intrinsic {} takes {} args, got {}", name, sig.params.len(), args.len()));
        }
        let state_id: i32 = *self.arrs.get(&(GLOBAL_ENT, "__dom_ro".to_string()))
            .ok_or_else(|| crate::diag::internal("missing hidden __dom_ro array for host intrinsic"))? as i32;
        let mut pushed = 0usize;
        self.push_const(sig.op as i32);
        pushed += 1;
        if sig.op == 39 {
            self.push_const(sig.sub as i32);
            pushed += 1;
        }
        for a in args {
            self.dom_arg_f32(a, env, f, refs)?;
            pushed += 1;
        }
        while pushed < 6 {
            self.push_const(0);
            pushed += 1;
        }
        self.instrs.push(Instr::abc(OP_DOM_OP, 65, state_id, 0));
        if sig.ret == crate::host_surface::HT::V {
            self.instrs.push(Instr::new(OP_DROP));
            return Ok(VT::Fixed);
        }
        let _ = want;
        Ok(VT::F32)
    }

    fn gen_dom_call(&mut self, name: &str, args: &[Expr], env: &mut Env, f: &FnInfo, refs: &CtxRefs, want: bool) -> Result<VT, String> {
        let (sel, ret_kind): (u8, u8) = match name {
            "dom_create_shader" => (0, 1),
            "dom_shader_source" => (1, 0),
            "dom_compile_shader" => (2, 0),
            "dom_create_program" => (3, 1),
            "dom_attach_shader" => (4, 0),
            "dom_link_program" => (5, 0),
            "dom_use_program" => (6, 0),
            "dom_get_attrib_location" => (7, 1),
            "dom_get_uniform_location" => (8, 1),
            "dom_enable_vertex_attrib_array" => (9, 0),
            "dom_vertex_attrib_pointer" => (10, 0),
            "dom_uniform_matrix4fv" => (11, 0),
            "dom_uniform3f" => (12, 0),
            "dom_uniform4f" => (13, 0),
            "dom_uniform1f" => (14, 0),
            "dom_uniform1i" => (15, 0),
            "dom_clear_color" => (16, 0),
            "dom_clear" => (17, 0),
            "dom_cap" => (18, 0),
            "dom_viewport" => (19, 0),
            "dom_draw_elements" => (20, 0),
            "dom_draw_arrays" => (21, 0),
            "dom_create_buffer" => (22, 1),
            "dom_bind_buffer" => (23, 0),
            "dom_buffer_data" => (24, 0),
            "dom_present" => (25, 0),
            "dom_canvas_clear" => (26, 0),
            "dom_canvas_set_fill" => (27, 0),
            "dom_canvas_set_stroke" => (28, 0),
            "dom_canvas_fill_rect" => (29, 0),
            "dom_canvas_stroke_rect" => (30, 0),
            "dom_canvas_fill_text" => (31, 0),
            "dom_canvas_arc" => (32, 0),
            "dom_canvas_round_rect" => (33, 0),
            "dom_canvas_create_linear_gradient" => (34, 1),
            "dom_canvas_create_radial_gradient" => (35, 1),
            "dom_canvas_add_color_stop" => (36, 0),
            "dom_canvas_set_fill_gradient" => (37, 0),
            "dom_canvas_save" => (38, 0),
            "dom_canvas_restore" => (39, 0),
            "dom_canvas_translate" => (40, 0),
            "dom_canvas_scale" => (41, 0),
            "dom_canvas_rotate" => (42, 0),
            "dom_canvas_present" => (43, 0),
            "dom_audio_create_gain" => (44, 1),
            "dom_audio_create_oscillator" => (45, 1),
            "dom_audio_create_buffer_source" => (46, 1),
            "dom_audio_set_gain" => (47, 0),
            "dom_audio_set_frequency" => (48, 0),
            "dom_audio_set_waveform" => (49, 0),
            "dom_audio_set_buffer" => (50, 0),
            "dom_audio_connect" => (51, 0),
            "dom_audio_start" => (52, 0),
            "dom_audio_stop" => (53, 0),
            "dom_audio_destination" => (54, 1),
            "dom_audio_render" => (55, 0),
            "dom_input_begin_frame" => (56, 0),
            "dom_input_key_down" => (57, 1),
            "dom_input_key_pressed" => (58, 1),
            "dom_input_touch_active" => (59, 1),
            "dom_input_touch_phase" => (60, 1),
            "dom_input_touch_x" => (61, 2),
            "dom_input_touch_y" => (62, 2),
            "dom_input_request_animation_frame" => (63, 1),
            "dom_input_now_ms" => (64, 2),
            "dom_js" | "jsrt" => (65, 2),
            "dom_ui_set_text" => (66, 0),
            "dom_ui_text_char" => (67, 0),
            "dom_ui_text_key" => (68, 0),
            "dom_ui_text_shift" => (69, 0),
            "dom_ui_text_len" => (70, 1),
            "dom_ui_text_char_at" => (71, 1),
            "dom_ui_text_caret" => (72, 1),
            "dom_ui_text_sel" => (73, 1),
            "dom_ui_text_submitted" => (74, 1),
            "dom_ui_set_rich" => (75, 0),
            "dom_ui_set_select" => (76, 0),
            "dom_ui_set_slider" => (77, 0),
            "dom_ui_set_tabs" => (78, 0),
            "dom_ui_set_scroll" => (79, 0),
            "dom_ui_scroll_to" => (80, 0),
            "dom_ui_scroll_by" => (81, 0),
            "dom_ui_pointer" => (82, 0),
            "dom_ui_wheel" => (83, 0),
            "dom_ui_nav" => (84, 0),
            "dom_ui_nav_stick" => (85, 0),
            "dom_ui_accept" => (86, 0),
            "dom_ui_tab_step" => (87, 0),
            "dom_ui_focus_set" => (88, 0),
            "dom_ui_draw" => (89, 0),
            "dom_ui_focus" => (90, 1),
            "dom_ui_rect" => (91, 2),
            "dom_ui_scroll_of" => (92, 2),
            "dom_ui_scroll_max" => (93, 2),
            "dom_ui_slider_value" => (94, 2),
            "dom_ui_select_index" => (95, 1),
            "dom_ui_select_open" => (96, 1),
            "dom_ui_tab_index" => (97, 1),
            "dom_ui_tree_index" => (98, 1),
            "dom_ui_tree_step" => (99, 1),
            "dom_ui_set_tree" => (100, 0),
            "dom_ui_tree_changed" => (101, 1),
            "dom_ui_editor_dirty" => (102, 1),
            "dom_ui_editor_set_dirty" => (103, 0),
            "dom_ui_parse_fixed" => (104, 2),
            "dom_ui_parse_int" => (105, 1),
            "dom_ui_copy_str" => (106, 0),
            "dom_ui_append_str" => (107, 0),
            "dom_ui_append_int" => (108, 0),
            "dom_ui_append_fixed" => (109, 0),
            "dom_ui_export_begin" => (110, 0),
            "dom_ui_export_str" => (111, 0),
            "dom_ui_export_int" => (112, 0),
            "dom_ui_export_fixed" => (113, 0),
            "dom_ui_editor_save_done" => (114, 0),
            "dom_ui_editor_save_seq" => (115, 1),
            "dom_ui_editor_export_len" => (116, 1),
            "dom_ui_export_nl" => (117, 0),
            "dom_ui_str_eq" => (118, 1),
            "dom_ui_str_append_char" => (119, 0),
            "dom_ui_export_hex2" => (120, 0),
            "dom_ui_str_append_hex2" => (121, 0),
            "dom_ui_gizmo_set_node" => (122, 0),
            "dom_ui_gizmo_pos_x" => (123, 2),
            "dom_ui_gizmo_pos_y" => (124, 2),
            "dom_ui_gizmo_pos_z" => (125, 2),
            "dom_ui_gizmo_active" => (126, 1),
            "dom_ui_gizmo_released" => (127, 1),
            "dom_ui_gizmo_finish" => (128, 1),
            "dom_ui_gizmo_set_snap" => (129, 0),
            "dom_ui_undo_begin" => (130, 0),
            "dom_ui_undo_before" => (131, 0),
            "dom_ui_undo_after" => (132, 0),
            "dom_ui_undo_name_before" => (133, 0),
            "dom_ui_undo_name_after" => (134, 0),
            "dom_ui_undo_commit" => (135, 0),
            "dom_ui_undo_pop" => (136, 1),
            "dom_ui_redo_pop" => (137, 1),
            "dom_ui_applied_node" => (138, 1),
            "dom_ui_applied_field" => (139, 1),
            "dom_ui_applied_fixed" => (140, 2),
            "dom_ui_applied_int" => (141, 1),
            "dom_ui_applied_copy_name" => (142, 0),
            "dom_ui_applied_clear" => (143, 0),
            "dom_ui_tt_toggle_pause" => (144, 1),
            "dom_ui_tt_step" => (145, 0),
            "dom_ui_tt_scrub" => (146, 0),
            "dom_ui_tt_overlay" => (147, 1),
            "dom_ui_tt_overlay_on" => (148, 1),
            "dom_ui_tt_read_only" => (149, 1),
            "dom_ui_tt_live_frame" => (150, 1),
            "dom_ui_tt_view_frame" => (151, 1),
            "dom_ui_tt_depth" => (152, 1),
            "dom_ui_tt_paused" => (153, 1),
            "dom_ui_fsm_set_counts" => (154, 0),
            "dom_ui_fsm_set_node" => (155, 0),
            "dom_ui_fsm_set_edge" => (156, 0),
            "dom_ui_fsm_set_current" => (157, 0),
            "dom_ui_fsm_sel_kind" => (158, 1),
            "dom_ui_fsm_sel_index" => (159, 1),
            "dom_ui_fsm_dirty" => (160, 1),
            "dom_ui_fsm_clear_dirty" => (161, 0),
            "dom_ui_fsm_pan" => (162, 0),
            "dom_ui_fsm_set_dirty" => (163, 0),
            "dom_ui_fsm_sel_changed" => (164, 1),
            "dom_ui_anim_set_info" => (165, 0),
            "dom_ui_anim_set_track" => (166, 0),
            "dom_ui_anim_set_kf" => (167, 0),
            "dom_ui_anim_set_playhead" => (168, 0),
            "dom_ui_anim_sel_kind" => (169, 1),
            "dom_ui_anim_sel_index" => (170, 1),
            "dom_ui_anim_sel_changed" => (171, 1),
            "dom_ui_anim_dirty" => (172, 1),
            "dom_ui_anim_clear_dirty" => (173, 0),
            "dom_ui_anim_drag_active" => (174, 1),
            "dom_ui_anim_drag_index" => (175, 1),
            "dom_ui_anim_drag_tick" => (176, 1),
            "dom_ui_anim_drag_finished" => (177, 1),
            "dom_ui_anim_kf_tick" => (178, 1),
            "dom_ui_anim_kf_value" => (179, 2),
            "dom_ui_anim_kf_count" => (180, 1),
            "dom_ui_anim_playhead" => (181, 1),
            other => return Err(crate::diag::internal(&format!("unknown DOM intrinsic {}", other))),
        };
        let aux = name.starts_with("dom_canvas_") || name.starts_with("dom_audio_") || name.starts_with("dom_input_");
        let is_ui = name.starts_with("dom_ui_");
        let state_arr = if name == "dom_js" || name == "jsrt" { "__dom_ro" } else if aux { "__dom_aux" } else { "__dom_state" };
        let state_id: i32 = if is_ui { 0 } else {
            *self.arrs.get(&(GLOBAL_ENT, state_arr.to_string()))
                .ok_or_else(|| crate::diag::internal(&format!("missing hidden {} array", state_arr)))? as i32
        };
        let mut extra: i32 = 0;
        match name {
            "dom_shader_source" => {
                self.dom_arg_f32(&args[0], env, f, refs)?;
                self.dom_arg_f32(&args[1], env, f, refs)?;
                extra = *self.arrs.get(&(GLOBAL_ENT, "__dom_prog".to_string()))
                    .ok_or_else(|| crate::diag::internal("missing hidden __dom_prog array"))? as i32;
            }
            "dom_uniform_matrix4fv" => {
                self.dom_arg_f32(&args[0], env, f, refs)?;
                self.dom_arg_f32(&args[1], env, f, refs)?;
                extra = match &args[2] {
                    Expr::Ident(g) => {
                        let id = *self.arrs.get(&(GLOBAL_ENT, g.clone()))
                            .ok_or_else(|| crate::diag::internal(&format!("DOM matrix array {}", g)))?;
                        let code: i32 = match self.ctx.arrays[id].elem {
                            VT::F32 => 0, VT::Fixed => 1, _ => 2,
                        };
                        (id as i32) | (code << 6)
                    }
                    _ => return Err("internal: DOM uniformMatrix4fv array".into()),
                };
            }
            "dom_canvas_fill_text" => {
                for a in args {
                    self.dom_arg_f32(a, env, f, refs)?;
                }
                extra = *self.arrs.get(&(GLOBAL_ENT, "__dom_prog".to_string()))
                    .ok_or_else(|| crate::diag::internal("missing hidden __dom_prog array"))? as i32;
            }
            "dom_canvas_present" => {
                extra = *self.arrs.get(&(GLOBAL_ENT, "__dom_state".to_string()))
                    .ok_or_else(|| crate::diag::internal("missing hidden __dom_state array"))? as i32;
            }
            "dom_audio_set_buffer" => {
                self.dom_arg_f32(&args[0], env, f, refs)?;
                extra = match &args[1] {
                    Expr::Ident(g) => {
                        let id = *self.arrs.get(&(GLOBAL_ENT, g.clone()))
                            .ok_or_else(|| crate::diag::internal(&format!("DOM audio buffer array {}", g)))?;
                        let code: i32 = match self.ctx.arrays[id].elem {
                            VT::F32 => 0, VT::Fixed => 1, _ => 2,
                        };
                        (id as i32) | (code << 6)
                    }
                    _ => return Err("internal: DOM audio setBuffer array".into()),
                };
            }
            "dom_buffer_data" => {
                self.dom_arg_f32(&args[0], env, f, refs)?;
                self.dom_arg_f32(&args[2], env, f, refs)?;
                extra = match &args[1] {
                    Expr::Ident(g) => {
                        let id = *self.arrs.get(&(GLOBAL_ENT, g.clone()))
                            .ok_or_else(|| crate::diag::internal(&format!("DOM buffer array {}", g)))?;
                        let code: i32 = match self.ctx.arrays[id].elem {
                            VT::F32 => 0, VT::Fixed => 1, _ => 2,
                        };
                        (id as i32) | (code << 6)
                    }
                    _ => return Err("internal: DOM bufferData array".into()),
                };
            }
            _ => {
                for a in args {
                    self.dom_arg_f32(a, env, f, refs)?;
                }
            }
        }
        self.instrs.push(Instr::abc(OP_DOM_OP, sel as i32, state_id, extra));
        if !want && ret_kind != 0 {
            self.instrs.push(Instr::new(OP_DROP));
        }
        if want && ret_kind == 0 {
            self.push_const(0);
        }
        Ok(match ret_kind { 1 => VT::Int, 2 => VT::F32, _ => VT::Fixed })
    }

    fn gen_num_fixed(&mut self, e: &Expr, env: &mut Env, f: &FnInfo, refs: &CtxRefs) -> Result<(), String> {
        let vt = self.gen_expr(e, env, f, refs)?;
        if vt == VT::Int {
            self.instrs.push(Instr::new(OP_I2F));
        }
        Ok(())
    }

    /// Typed view for codegen decisions: optimizer intrinsics carry their
    /// proven result type; everything else re-derives via the checker.
    fn ty_of(&self, e: &Expr, env: &Env, f: &FnInfo, refs: &CtxRefs) -> VT {
        match e {
            Expr::Intrin(kind, _, args, _) if *kind == crate::ast::INTR_SEL => {
                // SEL takes the type of its THEN value (the select pass
                // proved both branches share one value class)
                refs.expr_type(&args[1], &env.locals, f).unwrap_or(VT::Int)
            }
            Expr::Intrin(kind, _, _, _) => match *kind {
                crate::ast::INTR_BIT01 | crate::ast::INTR_FSM_NEXT | crate::ast::INTR_COLL_MASK => VT::Int,
                _ => VT::Int,
            },
            _ => refs.expr_type(e, &env.locals, f).unwrap_or(VT::Int),
        }
    }

    fn gen_expr(&mut self, e: &Expr, env: &mut Env, f: &FnInfo, refs: &CtxRefs) -> Result<VT, String> {
        // v92 6.2: `spawn Kid { ... }` in expression position. Same OP_SPAWN
        // as the statement form, but the handle cell is KEPT on the stack
        // (the statement form leaves it too — push-only contract).
        if let Expr::Spawn(ent, inits) = e {
            let ei = *self.eidx.get(ent)
                .ok_or_else(|| format!("unknown entity {}", ent))?;
            let ent_info = &self.ctx.entities[ei];
            let mut tfs = Vec::new();
            let mut cells: i32 = 0;
            let mut has_parent = false;
            for (fname, ex) in inits {
                if fname == "parent" {
                    self.gen_expr(ex, env, f, refs)?;
                    tfs.push(PARENT_TF);
                    cells += 1;
                    has_parent = true;
                }
            }
            for (pname, ptf) in [("vbox", UI_VBOX_TF), ("hbox", UI_HBOX_TF), ("anchor", UI_ANCHOR_TF), ("margin", UI_MARGIN_TF), ("size_w", UI_W_TF), ("size_h", UI_H_TF), ("bar", UI_BAR_TF), ("label", UI_LABEL_TF), ("label_str", UI_LABEL_STR_TF), ("label_scale", UI_LABEL_SCALE_TF), ("label_kern", UI_LABEL_KERN_TF), ("label_screen", UI_LABEL_SCREEN_TF), ("solid", SOLID_TF), ("move_and_slide", SLIDE_TF), ("slope", SLOPE_TF), ("slope_limit", SLOPE_LIMIT_TF), ("ray0", RAY_TFS[0]), ("ray1", RAY_TFS[1]), ("ray2", RAY_TFS[2]), ("ray3", RAY_TFS[3]), ("ray4", RAY_TFS[4]), ("area_w", AREA_W_TF), ("area_h", AREA_H_TF), ("on_enter", ON_ENTER_TF), ("on_leave", ON_LEAVE_TF), ("gravity", GRAVITY_TF), ("control", UI_CONTROL_TF), ("ctl_id", UI_CTL_ID_TF)] {
                for (fname, ex) in inits {
                    if fname == pname {
                        if pname == "on_enter" || pname == "on_leave" {
                            if let Expr::Ident(n) = ex {
                                if let Some(&fi) = self.fidx.get(n) { self.push_const(fi as i32 + 1); }
                                else { return Err(format!("internal: unknown fn {}", n)); }
                            } else { self.gen_expr(ex, env, f, refs)?; }
                        } else if pname == "label" {
                            if let Expr::Atom(a) = ex {
                                let ta: Vec<u16> = self.ctx.texts.iter().map(|(t, _)| *t).collect();
                                let p = self.dom_pos(&ta, *a, "text")?;
                                self.push_const(p as i32);
                            }
                            else { self.gen_expr(ex, env, f, refs)?; }
                        } else if pname == "anchor" {
                            if let Expr::Ident(n) = ex {
                                if let Some(ix) = anchor_idx(n) { self.push_const(ix); }
                                else { self.gen_expr(ex, env, f, refs)?; }
                            } else {
                                self.gen_expr(ex, env, f, refs)?;
                            }
                        } else if pname == "label_scale" {
                            let svt = self.gen_expr(ex, env, f, refs)?;
                            if svt == VT::Int { self.instrs.push(Instr::new(OP_I2F)); }
                        } else {
                            self.gen_expr(ex, env, f, refs)?;
                        }
                        tfs.push(ptf);
                        cells += 1;
                    }
                }
            }
            for (fname, ex) in inits {
                if fname == "parent" || fname == "vbox" || fname == "hbox" || fname == "anchor" || fname == "margin" || fname == "size_w" || fname == "size_h" || fname == "bar" || fname == "label" || fname == "label_str" || fname == "label_scale" || fname == "label_kern" || fname == "label_screen" || fname == "solid" || fname == "move_and_slide" || fname == "slope" || fname == "slope_limit" || fname == "ray0" || fname == "ray1" || fname == "ray2" || fname == "ray3" || fname == "ray4" || fname == "area_w" || fname == "area_h" || fname == "on_enter" || fname == "on_leave" || fname == "gravity" || fname == "control" || fname == "ctl_id" { continue; }
                let fi = ent_info.fields.iter().position(|x| &x.name == fname)
                    .ok_or_else(|| format!("entity {} has no field {}", ent, fname))?;
                let fvt = ent_info.fields[fi].vt;
                let vt = self.gen_expr(ex, env, f, refs)?;
                self.convert(vt, fvt);
                cells += if fvt == VT::Vec4Fixed { 4 } else if fvt == VT::DD { 2 } else { 1 };
                tfs.push(self.tf_of(ei as u8, fname)? as u16);
            }
            self.instrs.push(Instr { op: OP_SPAWN, a: ei as i32, b: cells, c: 0, extra: tfs });
            return Ok(VT::Ent(ei));
        }
        // optimizer intrinsics carry proven types: no checker re-derivation
        if let Expr::Intrin(kind, aux, args, consts) = e {
            return match *kind {
                crate::ast::INTR_BIT01 => {
                    // bools ARE 0/1 i32 at VM level: evaluate, retype to Int
                    self.gen_expr(&args[0], env, f, refs)?;
                    Ok(VT::Int)
                }
                crate::ast::INTR_FSM_NEXT => {
                    // stack: em, s -> OP_FSM_NEXT pops s then em
                    self.gen_expr(&args[0], env, f, refs)?;
                    self.gen_expr(&args[1], env, f, refs)?;
                    self.instrs.push(Instr::a(OP_FSM_NEXT, *aux as i32));
                    Ok(VT::Int)
                }
                crate::ast::INTR_COLL_MASK => {
                    // (cx, cy) fixed on the stack; hw/hh live in the pool;
                    // the type's x/y tf indices ride in `extra`, and the
                    // 32-lane WINDOW base rides in consts[2] (v9) — packed
                    // into the spare high bits of the `a` operand.
                    self.gen_expr(&args[0], env, f, refs)?;
                    self.gen_expr(&args[1], env, f, refs)?;
                    let hw = self.pool_idx(consts.first().copied().unwrap_or(0));
                    let hh = self.pool_idx(consts.get(1).copied().unwrap_or(0));
                    let base = consts.get(2).copied().unwrap_or(0);
                    let x_tf = self.tf_of(*aux as u8, "x")? as i32;
                    let y_tf = self.tf_of(*aux as u8, "y")? as i32;
                    self.instrs.push(Instr {
                        op: OP_COLLIDE_MASK, a: (*aux as i32) | (base << 8), b: hw as i32, c: hh as i32,
                        extra: vec![x_tf as u16, y_tf as u16],
                    });
                    Ok(VT::Int)
                }
                crate::ast::INTR_SEL => {
                    // branchless conditional move (subsystem 6): args are
                    // cond, then, else pushed in order -> OP_SEL pops else,
                    // then, cond and pushes the selected value. The result
                    // takes the THEN value's type (both branches were proven
                    // to share one value class by opt::select).
                    // v23.7: values WIDER than one cell ride OP_SEL_W —
                    // a = cells per value (2 = f64, 4 = vec4fixed); the VM
                    // selects cell-wise in place, preserving lane order
                    // bit-exactly. One-cell classes keep OP_SEL.
                    self.gen_expr(&args[0], env, f, refs)?;
                    self.gen_expr(&args[1], env, f, refs)?;
                    self.gen_expr(&args[2], env, f, refs)?;
                    let then_vt = refs.expr_type(&args[1], &env.locals, f).unwrap_or(VT::Int);
                    match then_vt {
                        VT::F64 | VT::I64 | VT::U64 => self.instrs.push(Instr::a(OP_SEL_W, 1)),
                        VT::Vec4Fixed => self.instrs.push(Instr::a(OP_SEL_W, 4)),
                        _ => self.instrs.push(Instr::new(OP_SEL)),
                    }
                    Ok(then_vt)
                }
                other => Err(format!("internal: unknown intrinsic kind {}", other)),
            };
        }
        // v20: f32 literal — raw bits as an i32 constant
        if let Expr::F32Lit(bits) = e {
            self.push_const(*bits as i32);
            return Ok(VT::F32);
        }
        let vt = refs.expr_type(e, &env.locals, f)?;
        match e {
            // optimizer intrinsics were handled (and returned) above; this arm
            // exists only for exhaustiveness — reaching it is a compiler bug.
            Expr::Intrin(..) => Err("internal: intrinsic reached late codegen".into()),
            Expr::Spawn(..) => Err("internal: spawn reached late codegen".into()),
            Expr::IntLit(v) => { self.push_const(*v as i32); Ok(VT::Int) }
            Expr::FixLit(v) => { self.push_const(*v); Ok(VT::Fixed) }
            Expr::F32Lit(bits) => { self.push_const(*bits as i32); Ok(VT::F32) } // (early path above)
            // v23 TIER-1: f64 literal codegen. The 64-bit IEEE value is
            // stored as TWO i32 cells on the VM stack (low bits, then high
            // bits). The f64 opcodes (OP_F64_ADD etc.) know to pop 2 cells
            // per operand. This is the "two-cell" convention — simpler than
            // adding a separate 64-bit stack, and the tier purity fixpoint
            // has already demoted this fn + the optimizer gates skipped it.
            // F4 ABI v3: one 64-bit literal = ONE wide cell via PUSH64.
            Expr::F64Lit(bits) => { self.push_const64(*bits); Ok(VT::F64) }
            Expr::I64Lit(bits) => { self.push_const64(*bits as u64); Ok(VT::I64) }
            Expr::U64Lit(bits) => { self.push_const64(*bits); Ok(VT::U64) }
            Expr::BoolLit(b) => { self.push_const(if *b { 1 } else { 0 }); Ok(VT::Bool) }
            Expr::Atom(_) => Err("internal: atom in expression".into()),
            Expr::Ident(name) => {
                if let Some(slot) = env.locals.iter().rposition(|(n, _)| n == name) {
                    let vt = env.locals[slot].1;
                    // F4 ABI v3: wide scalar = one slot; dd = two slots
                    // (hi at slot, lo at slot+1).
                    if matches!(vt, VT::F64 | VT::I64 | VT::U64) {
                        self.instrs.push(Instr::a(OP_LD_LOCAL, slot as i32));
                    } else if vt == VT::DD {
                        for k in 0..2 {
                            self.instrs.push(Instr::a(OP_LD_LOCAL, (slot + k) as i32));
                        }
                    } else {
                        self.instrs.push(Instr::a(OP_LD_LOCAL, slot as i32));
                    }
                    return Ok(vt);
                }
                if let Some(gi) = self.gidx.get(name) {
                    let tfi = self.tf_of(GLOBAL_ENT, name)?;
                    // v23.1: 64-bit globals push TWO cells — the VM's
                    // LD_GLBL is schema-width-aware (bits > 32 => 2 cells).
                    self.instrs.push(Instr::a(OP_LD_GLBL, tfi as i32));
                    return Ok(self.ctx.globals[*gi].vt);
                }
                // v7 engine registers (checker rejects user shadowing)
                match name.as_str() {
                    "cam_x" => { self.instrs.push(Instr::new(OP_CAM_X)); return Ok(VT::Fixed); }
                    "cam_y" => { self.instrs.push(Instr::new(OP_CAM_Y)); return Ok(VT::Fixed); }
                    _ => {}
                }
                Err(format!("unknown var {}", name))
            }
            Expr::Field(base, fname) => {
                if let Expr::Ident(v) = &**base {
                    // v20 POOLS: `t.x` — pool handle field read (stale handles
                    // read as 0, exactly like entity fields). v23.6: f64
                    // fields read (lo, hi) via OP_PL_LD64.
                    if let Some((slot, VT::Pool(pi))) = env.locals.iter().enumerate()
                        .find(|(_, (n, _))| n == v).map(|(s, (_, vt))| (s, *vt)) {
                        let pf = self.pf_of(pi, fname)?;
                        let fvt = self.ctx.pools[pi].fields.iter()
                            .find(|f| f.name == *fname).map(|f| f.vt).unwrap_or(VT::Int);
                        // v23.7 Gate 1 (wire v10): a vec4fixed pool field is
                        // FOUR cell planes — whole-vector LD/ST only.
                        // v54: i64/u64 pool fields read (lo, hi) via the
                        // SAME LD64 (their schema width is two cells).
                        let op = match fvt {
                            VT::F64 | VT::I64 | VT::U64 => OP_PL_LD64,
                            VT::Vec4Fixed => OP_PL_LD4,
                            _ => OP_PL_LD,
                        };
                        self.instrs.push(Instr::ab(op, slot as i32, pf as i32));
                        return Ok(fvt);
                    }
                    if let Some((slot, VT::Ent(ei))) = env.locals.iter().enumerate()
                        .find(|(_, (n, _))| n == v).map(|(s, (_, vt))| (s, *vt)) {
                        let tfi = self.tf_of(ei as u8, fname)?;
                        self.instrs.push(Instr::ab(OP_LD_ENT, slot as i32, tfi as i32));
                        return Ok(vt);
                    }
                }
                Err("internal: bad field access".into())
            }
            Expr::Index(_base, _ix) => {
                // v11 ARRAYS: resolve id, evaluate index (checker proved it
                // int + literal-in-range), then load the raw 32-bit cell.
                // v17: 2-D accesses flatten into one wrapped linear index
                // (the FULL access node is flattened — root + chained indices).
                let (arr_id, elem, ent_var) = self.gen_arr_index(e, env, f, refs)?;
                match self.ctx.arrays[arr_id].ent {
                    GLOBAL_ENT => self.instrs.push(Instr::a(OP_LD_GARR, arr_id as i32)),
                    _ => {
                        let slot = self.slot_of(env, ent_var.as_deref().unwrap_or(""));
                        self.instrs.push(Instr::ab(OP_LD_EARR, slot as i32, arr_id as i32));
                    }
                }
                Ok(elem)
            }
            // v17 TERNARY: lazy select — the taken arm evaluates, the other
            // never runs (identical to if/else semantics). One value is on
            // the stack at the end; conversions normalize arms to the
            // unified type the checker computed.
            Expr::Ternary(c, a, b) => {
                let cvt = self.gen_expr(c, env, f, refs)?;
                debug_assert_eq!(cvt, VT::Bool);
                let unified = refs.expr_type(e, &env.locals, f)?;
                let jz = self.instrs.len();
                self.instrs.push(Instr::a(OP_JZ, 0));
                let avt = self.gen_expr(a, env, f, refs)?;
                self.convert(avt, unified);
                let jend = self.instrs.len();
                self.instrs.push(Instr::a(OP_JMP, 0));
                let else_start = self.instrs.len();
                self.instrs[jz].a = else_start as i32;
                let bvt = self.gen_expr(b, env, f, refs)?;
                self.convert(bvt, unified);
                let end = self.instrs.len();
                self.instrs[jend].a = end as i32;
                Ok(unified)
            }
            Expr::Unary(UnOp::Neg, inner) => {
                let t = self.gen_expr(inner, env, f, refs)?;
                if t == VT::F32 {
                    // negate = flip the sign bit (exact IEEE negation)
                    self.push_const(0x8000_0000u32 as i32);
                    self.instrs.push(Instr::new(OP_XOR_I));
                } else if t == VT::F64 {
                    // v23.1: f64 negation — the value is two cells (lo, hi);
                    // XOR the sign bit into the HIGH cell only.
                    self.push_const(0x8000_0000u32 as i32);
                    self.instrs.push(Instr::new(OP_XOR_I));
                } else if t == VT::DD {
                    self.instrs.push(Instr::a(OP_MATH_EXT, DD_NEG));
                } else if matches!(t, VT::I64 | VT::U64) {
                    // v54: 64-bit integer negation (wrapping two's complement)
                    self.instrs.push(Instr::new(OP_I64_NEG));
                } else {
                    self.instrs.push(Instr::new(OP_NEG));
                }
                Ok(t)
            }
            Expr::Unary(UnOp::Not, inner) => {
                self.gen_expr(inner, env, f, refs)?;
                self.instrs.push(Instr::new(OP_NOT_B));
                Ok(VT::Bool)
            }
            Expr::Binary(op, a, b) => {
                // v23.1: compile-time constant folding on literal operands —
                // the VM's exact semantics, so folded code replays
                // bit-identically. Previously `2*3+1` executed a multiply
                // and an add every frame, forever.
                if std::env::var("LILA_NO_FOLD").is_err() {
                    if let Some(folded) = fold_binary(op, a, b) {
                        return self.gen_expr(&folded, env, f, refs);
                    }
                }
                let at = self.ty_of(a, env, f, refs);
                let bt = self.ty_of(b, env, f, refs);
                use BinOp::*;
                // F3: dd arithmetic / comparisons with simple promotion of the
                // other numeric operand to dd (dd wins; inequality/ordering
                // use dd_cmp: -1,0,1,2-unordered).
                if at == VT::DD || bt == VT::DD {
                    self.gen_expr(a, env, f, refs)?;
                    self.convert_to_dd(at);
                    self.gen_expr(b, env, f, refs)?;
                    self.convert_to_dd(bt);
                    match op {
                        Add | Sub | Mul | Div => {
                            let sub = match op { Add => DD_ADD, Sub => DD_SUB, Mul => DD_MUL, _ => DD_DIV };
                            self.instrs.push(Instr::a(OP_MATH_EXT, sub));
                            return Ok(VT::DD);
                        }
                        Eq | Ne | Lt | Gt | Le | Ge => {
                            self.instrs.push(Instr::a(OP_MATH_EXT, DD_CMP));
                            match op {
                                Eq => { self.push_const(0); self.instrs.push(Instr::new(OP_EQ_I)); }
                                Ne => { self.push_const(0); self.instrs.push(Instr::new(OP_NE_I)); }
                                Lt => { self.push_const(-1); self.instrs.push(Instr::new(OP_EQ_I)); }
                                Gt => { self.push_const(1); self.instrs.push(Instr::new(OP_EQ_I)); }
                                Le => { self.push_const(0); self.instrs.push(Instr::new(OP_LE_I)); }
                                _ => { self.push_const(1); self.instrs.push(Instr::new(OP_EQ_I)); } // Ge: cmp==1 (unordered 2 is false)
                            }
                            return Ok(VT::Bool);
                        }
                        other => return Err(format!("internal: dd op {:?}", other)),
                    }
                }
                // v23.1: f64 arithmetic — strict, dedicated opcodes, TWO-cell
                // stack convention (low first). The tier fixpoint has already
                // demoted this fn to Tier-1 (interpreter-only).
                if at == VT::F64 || bt == VT::F64 {
                    if at != VT::F64 || bt != VT::F64 {
                        return Err(format!("internal: f64 op with non-f64 operand {:?} {:?}", at, bt));
                    }
                    self.gen_expr(a, env, f, refs)?;
                    self.gen_expr(b, env, f, refs)?;
                    let opn = match op {
                        Add => OP_F64_ADD,
                        Sub => OP_F64_SUB,
                        Mul => OP_F64_MUL,
                        Div => OP_F64_DIV,
                        Eq => OP_F64_EQ,
                        Ne => OP_F64_NE,
                        Lt => OP_F64_LT,
                        Gt => OP_F64_GT,
                        Le => OP_F64_LE,
                        Ge => OP_F64_GE,
                        other => return Err(format!("internal: f64 op {:?}", other)),
                    };
                    self.instrs.push(Instr::new(opn));
                    return Ok(match op {
                        Eq | Ne | Lt | Gt | Le | Ge => VT::Bool,
                        _ => VT::F64,
                    });
                }
                // v54: the 64-bit integer arithmetic — strict, dedicated
                // opcodes, the same two-cell convention. The signedness
                // picks the _S/_U variant where they differ; add/sub/mul/
                // and/or/xor/shl/eq/ne are sign-agnostic bit operations.
                if matches!(at, VT::I64 | VT::U64) || matches!(bt, VT::I64 | VT::U64) {
                    if at != bt || !matches!(at, VT::I64 | VT::U64) {
                        return Err(format!("internal: 64-bit int op with mixed operands {:?} {:?}", at, bt));
                    }
                    self.gen_expr(a, env, f, refs)?;
                    self.gen_expr(b, env, f, refs)?;
                    let opn = match op {
                        Add => OP_I64_ADD,
                        Sub => OP_I64_SUB,
                        Mul => OP_I64_MUL,
                        Div => if at == VT::I64 { OP_I64_DIV_S } else { OP_I64_DIV_U },
                        Mod => if at == VT::I64 { OP_I64_MOD_S } else { OP_I64_MOD_U },
                        And => OP_I64_AND,
                        Or => OP_I64_OR,
                        Xor => OP_I64_XOR,
                        Shl => OP_I64_SHL,
                        Shr => if at == VT::I64 { OP_I64_SHR_S } else { OP_I64_SHR_U },
                        // v66.1 >>>: unsigned in every domain
                        UShr => OP_I64_SHR_U,
                        Eq => OP_I64_EQ,
                        Ne => OP_I64_NE,
                        Lt => if at == VT::I64 { OP_I64_LT_S } else { OP_I64_LT_U },
                        Gt => if at == VT::I64 { OP_I64_GT_S } else { OP_I64_GT_U },
                        Le => if at == VT::I64 { OP_I64_LE_S } else { OP_I64_LE_U },
                        Ge => if at == VT::I64 { OP_I64_GE_S } else { OP_I64_GE_U },
                        other => return Err(format!("internal: 64-bit int op {:?}", other)),
                    };
                    self.instrs.push(Instr::new(opn));
                    return Ok(match op {
                        Eq | Ne | Lt | Gt | Le | Ge => VT::Bool,
                        _ => at,
                    });
                }
                // v20: f32 arithmetic — strict, dedicated opcodes
                if at == VT::F32 || bt == VT::F32 {
                    self.gen_expr(a, env, f, refs)?;
                    self.gen_expr(b, env, f, refs)?;
                    let opn = match op {
                        Add => OP_F32_ADD,
                        Sub => OP_F32_SUB,
                        Mul => OP_F32_MUL,
                        Div => OP_F32_DIV,
                        Eq => OP_F32_EQ,
                        Ne => OP_F32_NE,
                        Lt => OP_F32_LT,
                        Gt => OP_F32_GT,
                        Le => OP_F32_LE,
                        Ge => OP_F32_GE,
                        other => return Err(format!("internal: f32 op {:?}", other)),
                    };
                    self.instrs.push(Instr::new(opn));
                    return Ok(match op {
                        Eq | Ne | Lt | Gt | Le | Ge => VT::Bool,
                        _ => VT::F32,
                    });
                }
                // emit with int->fixed widening on the int side
                match (at, bt) {
                    (VT::Fixed, VT::Int) => {
                        self.gen_expr(a, env, f, refs)?;
                        self.gen_expr(b, env, f, refs)?;
                        self.instrs.push(Instr::new(OP_I2F));
                    }
                    (VT::Int, VT::Fixed) => {
                        self.gen_expr(a, env, f, refs)?;
                        self.instrs.push(Instr::new(OP_I2F));
                        self.gen_expr(b, env, f, refs)?;
                    }
                    _ => {
                        self.gen_expr(a, env, f, refs)?;
                        self.gen_expr(b, env, f, refs)?;
                    }
                }
                // operator selection
                let is_fix = at == VT::Fixed || bt == VT::Fixed;
                let opn = match op {
                    Add => if is_fix { OP_ADD_F } else { OP_ADD_I },
                    Sub => if is_fix { OP_SUB_F } else { OP_SUB_I },
                    Mul => if is_fix { OP_MUL_F } else { OP_MUL_I },
                    Div => if is_fix { OP_DIV_F } else { OP_DIV_I },
                    Mod => OP_MOD_I,
                    And => OP_AND_I, Or => OP_OR_I, Xor => OP_XOR_I,
                    Shl => OP_SHL, Shr | UShr => OP_SHR,
                    Eq => if is_fix { OP_EQ_F } else { OP_EQ_I },
                    Ne => if is_fix { OP_NE_F } else { OP_NE_I },
                    Lt => if is_fix { OP_LT_F } else { OP_LT_I },
                    Gt => if is_fix { OP_GT_F } else { OP_GT_I },
                    Le => if is_fix { OP_LE_F } else { OP_LE_I },
                    Ge => if is_fix { OP_GE_F } else { OP_GE_I },
                    LAnd => OP_AND_B, LOr => OP_OR_B,
                };
                self.instrs.push(Instr::new(opn));
                Ok(match op {
                    LAnd | LOr | Eq | Ne | Lt | Gt | Le | Ge => VT::Bool,
                    _ => if is_fix { VT::Fixed } else { at },
                })
            }
            Expr::Call(name, args) => {
                if name.starts_with("host_") {
                    return self.gen_host_call(name, args, env, f, refs, true);
                }
                if name.starts_with("dom_") || name == "jsrt" {
                    return self.gen_dom_call(name, args, env, f, refs, true);
                }
                match name.as_str() {
                    // F5c: Q32.32 <-> i64/f64/Q24.8 conversions (0xFE11 75..80).
                    "q32_from_i64" | "q32_to_i64" | "q32_from_f64" | "q32_to_f64"
                    | "q32_from_fixed" | "q32_to_fixed" => {
                        let t = self.gen_expr(&args[0], env, f, refs)?;
                        let (want, sub, ret) = match name.as_str() {
                            "q32_from_i64" => (VT::I64, CONV_Q32_FROM_I64, VT::I64),
                            "q32_to_i64" => (VT::I64, CONV_Q32_TO_I64, VT::I64),
                            "q32_from_f64" => (VT::F64, CONV_Q32_FROM_F64, VT::I64),
                            "q32_to_f64" => (VT::I64, CONV_Q32_TO_F64, VT::F64),
                            "q32_from_fixed" => (VT::Fixed, CONV_Q32_FROM_FIXED, VT::I64),
                            _ => (VT::I64, CONV_Q32_TO_FIXED, VT::Fixed),
                        };
                        if t != want { return Err(format!("internal: {} arg type mismatch", name)); }
                        self.instrs.push(Instr::a(OP_MATH_EXT, sub));
                        return Ok(ret);
                    }
                    // F6c: direct dd <-> Q32.32 conversions (Lane A 0xFE24/0xFE25).
                    "q32_to_dd" | "q32_from_dd" => {
                        let t = self.gen_expr(&args[0], env, f, refs)?;
                        if name == "q32_to_dd" {
                            if t != VT::I64 { return Err(format!("internal: q32_to_dd arg type mismatch")); }
                            self.instrs.push(Instr::new(OP_DD_FROM_Q32));
                            return Ok(VT::DD);
                        }
                        if t != VT::DD { return Err(format!("internal: q32_from_dd arg type mismatch")); }
                        self.instrs.push(Instr::new(OP_Q32_FROM_DD));
                        return Ok(VT::I64);
                    }
                    // F5b: Q32.32 builtins — raw i64 cells through 0xFE11 sub-ops.
                    "q32_add" | "q32_sub" | "q32_mul" | "q32_div" | "q32_sqrt"
                    | "q32_eq" | "q32_ne" | "q32_lt" | "q32_gt" | "q32_le" | "q32_ge" => {
                        for a in args {
                            let t = self.gen_expr(a, env, f, refs)?;
                            if t != VT::I64 { return Err(format!("internal: {} arg not i64", name)); }
                        }
                        let sub = match name.as_str() {
                            "q32_add" => Q32_ADD,
                            "q32_sub" => Q32_SUB,
                            "q32_mul" => Q32_MUL,
                            "q32_div" => Q32_DIV,
                            "q32_sqrt" => Q32_SQRT,
                            "q32_eq" => Q32_EQ,
                            "q32_ne" => Q32_NE,
                            "q32_lt" => Q32_LT,
                            "q32_gt" => Q32_GT,
                            "q32_le" => Q32_LE,
                            _ => Q32_GE,
                        };
                        self.instrs.push(Instr::a(OP_MATH_EXT, sub));
                        let cmp = matches!(name.as_str(), "q32_eq" | "q32_ne" | "q32_lt" | "q32_gt" | "q32_le" | "q32_ge");
                        return Ok(if cmp { VT::Bool } else { VT::I64 });
                    }
                    // F3: parser-synthesized dd literal: push raw hi f64 pair,
                    // then raw lo f64 pair (the documented 4-cell slot order).
                    "dd_lit" => {
                        if let (Expr::F64Lit(hi), Expr::F64Lit(lo)) = (&args[0], &args[1]) {
                            // F4: two wide cells, hi first then lo (top = lo).
                            self.push_const64(*hi);
                            self.push_const64(*lo);
                            return Ok(VT::DD);
                        }
                        return Err("internal: malformed dd_lit".into());
                    }
                    "dd" => {
                        let t = self.gen_expr(&args[0], env, f, refs)?;
                        self.convert_to_dd(t);
                        return Ok(VT::DD);
                    }
                    "fmaDD" => {
                        for a in args.iter().take(3) {
                            let t = self.gen_expr(a, env, f, refs)?;
                            self.convert_to_dd(t);
                        }
                        self.instrs.push(Instr::new(OP_DD_FMA));
                        return Ok(VT::DD);
                    }
                    "sqrt" => {
                        let t = self.gen_expr(&args[0], env, f, refs)?;
                        if t == VT::DD {
                            self.instrs.push(Instr::a(OP_MATH_EXT, DD_SQRT));
                            return Ok(VT::DD);
                        }
                        if t == VT::F64 {
                            self.instrs.push(Instr::new(OP_F64_SQRT));
                            return Ok(VT::F64);
                        }
                        self.instrs.push(Instr::new(OP_F32_SQRT));
                        return Ok(VT::F32);
                    }
                    "key" => {
                        if let Expr::Atom(a) = &args[0] {
                            let p = self.dom_pos(&self.ctx.keys, *a, "key")?;
                            self.instrs.push(Instr::a(OP_KEY, p as i32));
                            Ok(VT::Bool)
                        } else { Err("internal: key()".into()) }
                    }
                    "sin" | "cos" => {
                        self.gen_expr(&args[0], env, f, refs)?;
                        self.instrs.push(Instr::new(if name == "sin" { OP_SIN } else { OP_COS }));
                        Ok(VT::Fixed)
                    }
                    "ang" => {
                        self.gen_expr(&args[0], env, f, refs)?;
                        Ok(VT::Ang) // int/ang 1:1 units
                    }
                    "fixed" => {
                        let t = self.gen_expr(&args[0], env, f, refs)?;
                        if t == VT::Int { self.instrs.push(Instr::new(OP_I2F)); }
                        else if t == VT::F32 { self.instrs.push(Instr::new(OP_F322FIX)); }
                        else if t == VT::F64 { self.instrs.push(Instr::new(OP_F642FIX)); }
                        else if t == VT::I64 { self.instrs.push(Instr::new(OP_I642F64)); self.instrs.push(Instr::new(OP_F642FIX)); }
                        Ok(VT::Fixed)
                    }
                    "int" => {
                        let t = self.gen_expr(&args[0], env, f, refs)?;
                        if t == VT::Fixed { self.instrs.push(Instr::new(OP_F2I)); }
                        else if t == VT::F32 { self.instrs.push(Instr::new(OP_F322I)); }
                        else if t == VT::F64 { self.instrs.push(Instr::new(OP_F642I)); }
                        // v54: the low 32 bits (wrap convention)
                        else if matches!(t, VT::I64 | VT::U64) { self.instrs.push(Instr::new(OP_I642I)); }
                        Ok(VT::Int)
                    }
                    "audio_play" => {
                        // Slice 14a: programs that bake `wav_file` clips use the
                        // 14a mixer voice allocator (`audio_play(bus, clip, gain,
                        // loop)`); Slice 14c-3 adds baked `ogg_file` programs
                        // and Slice 14d-2c adds baked `opus_file` programs to
                        // the same mixer ABI. Legacy carts keep the D1 opcode.
                        if refs.arrays.iter().any(|a| a.name.starts_with("__wav_data") || a.name.starts_with("__ogg_data") || a.name.starts_with("__opus_data")) {
                            for a in args { self.gen_expr(a, env, f, refs)?; }
                            self.instrs.push(Instr::a(OP_PHYS_BODY, 30));
                            return Ok(VT::Int);
                        }
                        for a in args {
                            let t = self.gen_expr(a, env, f, refs)?;
                            if t == VT::Fixed { self.instrs.push(Instr::new(OP_F2I)); }
                        }
                        self.instrs.push(Instr::new(OP_AUDIO_PLAY));
                        Ok(VT::Int)
                    }
                    "audio_play_at" => {
                        // D2: x/y/z and vectors are raw Q24.8/Q8.8 cells.
                        for a in args { self.gen_expr(a, env, f, refs)?; }
                        self.instrs.push(Instr::new(OP_AUDIO_PLAY_AT));
                        Ok(VT::Int)
                    }
                    // A2: 3D collision world expression queries
                    "phys_overlap" => {
                        for a in args { self.gen_expr(a, env, f, refs)?; }
                        self.instrs.push(Instr::new(OP_PHYS_OVERLAP));
                        Ok(VT::Int)
                    }
                    "phys_ray" => {
                        for a in args { self.gen_expr(a, env, f, refs)?; }
                        self.instrs.push(Instr::new(OP_PHYS_RAY));
                        Ok(VT::F32)
                    }
                    "phys_status" => {
                        self.instrs.push(Instr::new(OP_PHYS_STATUS));
                        Ok(VT::Int)
                    }
                    "phys_add_body" => {
                        // selector: 0=box, 1=sphere, 2=capsule, 3=aabb
                        match args.len() {
                            7 => {
                                for a in args { self.gen_expr(a, env, f, refs)?; }
                                self.instrs.push(Instr::a(OP_PHYS_ADD_BODY, 1));
                            }
                            9 => {
                                for a in args { self.gen_expr(a, env, f, refs)?; }
                                self.instrs.push(Instr::a(OP_PHYS_ADD_BODY, 3));
                            }
                            10 => {
                                for a in args { self.gen_expr(a, env, f, refs)?; }
                                self.instrs.push(Instr::a(OP_PHYS_ADD_BODY, 2));
                            }
                            11 => {
                                for a in &args[0..6] { self.gen_expr(a, env, f, refs)?; }
                                let qname = match &args[6] {
                                    Expr::Ident(n) => n.clone(),
                                    _ => return Err(crate::diag::internal("phys_add_body rotor not ident")),
                                };
                                let qid = *self.arrs.get(&(GLOBAL_ENT, qname))
                                    .ok_or_else(|| crate::diag::internal("phys_add_body rotor array missing"))?;
                                self.push_const(qid as i32);
                                for a in &args[7..11] { self.gen_expr(a, env, f, refs)?; }
                                self.instrs.push(Instr::a(OP_PHYS_ADD_BODY, 0));
                            }
                            _ => return Err(crate::diag::internal("phys_add_body bad arity")),
                        }
                        Ok(VT::Int)
                    }
                    "phys_add_joint" => {
                        for a in args { self.gen_expr(a, env, f, refs)?; }
                        self.instrs.push(Instr::a(OP_PHYS_BODY, 11));
                        Ok(VT::Int)
                    }
                    "phys_joint_read" | "phys_trigger_read" => {
                        let sel = if name == "phys_joint_read" { 12 } else { 14 };
                        let what = if sel == 12 { "phys_joint_read" } else { "phys_trigger_read" };
                        self.gen_expr(&args[0], env, f, refs)?;
                        let oname = match &args[1] {
                            Expr::Ident(n) => n.clone(),
                            _ => return Err(crate::diag::internal(&format!("{} output not ident", what))),
                        };
                        let oid = *self.arrs.get(&(GLOBAL_ENT, oname))
                            .ok_or_else(|| crate::diag::internal(&format!("{} output array missing", what)))?;
                        self.push_const(oid as i32);
                        self.gen_expr(&args[2], env, f, refs)?;
                        self.instrs.push(Instr::a(OP_PHYS_BODY, sel));
                        Ok(VT::Int)
                    }
                    "phys_add_trigger" => {
                        for a in args { self.gen_expr(a, env, f, refs)?; }
                        self.instrs.push(Instr::a(OP_PHYS_BODY, 13));
                        Ok(VT::Int)
                    }
                    "phys_step" => {
                        self.gen_expr(&args[0], env, f, refs)?;
                        self.instrs.push(Instr::a(OP_PHYS_BODY, 4));
                        Ok(VT::Int)
                    }
                    "phys_body_grounded" => {
                        self.gen_expr(&args[0], env, f, refs)?;
                        self.instrs.push(Instr::a(OP_PHYS_BODY, 3));
                        Ok(VT::Int)
                    }
                    "nav_load" => {
                        for a in &args[0..9] { self.gen_expr(a, env, f, refs)?; }
                        for ai in [9usize, 10] {
                            let aname = match &args[ai] {
                                Expr::Ident(n) => n.clone(),
                                _ => return Err(crate::diag::internal("nav_load array not ident")),
                            };
                            let aid = *self.arrs.get(&(GLOBAL_ENT, aname))
                                .ok_or_else(|| crate::diag::internal("nav_load array missing"))?;
                            self.push_const(aid as i32);
                        }
                        self.instrs.push(Instr::a(OP_PHYS_BODY, 19));
                        Ok(VT::Int)
                    }
                    "nav_agent_init" => {
                        for a in args { self.gen_expr(a, env, f, refs)?; }
                        self.instrs.push(Instr::a(OP_PHYS_BODY, 15));
                        Ok(VT::Int)
                    }
                    "nav_set_goal" => {
                        for a in args { self.gen_expr(a, env, f, refs)?; }
                        self.instrs.push(Instr::a(OP_PHYS_BODY, 16));
                        Ok(VT::Int)
                    }
                    "nav_path_len" => {
                        self.gen_expr(&args[0], env, f, refs)?;
                        self.instrs.push(Instr::a(OP_PHYS_BODY, 17));
                        Ok(VT::Int)
                    }
                    "nav_agent_read" => {
                        for a in args { self.gen_expr(a, env, f, refs)?; }
                        self.instrs.push(Instr::a(OP_PHYS_BODY, 18));
                        Ok(VT::Fixed)
                    }
                    "nav_avoid_step" => {
                        self.instrs.push(Instr::a(OP_PHYS_BODY, 20));
                        Ok(VT::Int)
                    }
                    "skel_load" => {
                        for ai in [0usize, 1] {
                            let aname = match &args[ai] {
                                Expr::Ident(n) => n.clone(),
                                _ => return Err(crate::diag::internal("skel_load array not ident")),
                            };
                            let aid = *self.arrs.get(&(GLOBAL_ENT, aname))
                                .ok_or_else(|| crate::diag::internal("skel_load array missing"))?;
                            self.push_const(aid as i32);
                        }
                        self.instrs.push(Instr::a(OP_PHYS_BODY, 21));
                        Ok(VT::Int)
                    }
                    "skel_step" => {
                        for a in args { self.gen_expr(a, env, f, refs)?; }
                        self.instrs.push(Instr::a(OP_PHYS_BODY, 22));
                        Ok(VT::Int)
                    }
                    "ik_two_bone" => {
                        for a in args { self.gen_expr(a, env, f, refs)?; }
                        self.instrs.push(Instr::a(OP_PHYS_BODY, 23));
                        Ok(VT::Int)
                    }
                    "gltf_load" => {
                        for ai in [0usize, 1] {
                            let aname = match &args[ai] {
                                Expr::Ident(n) => n.clone(),
                                _ => return Err(crate::diag::internal("gltf_load array not ident")),
                            };
                            let aid = *self.arrs.get(&(GLOBAL_ENT, aname))
                                .ok_or_else(|| crate::diag::internal("gltf_load array missing"))?;
                            self.push_const(aid as i32);
                        }
                        self.instrs.push(Instr::a(OP_PHYS_BODY, 24));
                        Ok(VT::Int)
                    }
                    "tile_load" => {
                        let aname = match &args[0] {
                            Expr::Ident(n) => n.clone(),
                            _ => return Err(crate::diag::internal("tile_load array not ident")),
                        };
                        let aid = *self.arrs.get(&(GLOBAL_ENT, aname))
                            .ok_or_else(|| crate::diag::internal("tile_load array missing"))?;
                        self.push_const(aid as i32);
                        self.instrs.push(Instr::a(OP_PHYS_BODY, 25));
                        Ok(VT::Int)
                    }
                    "ogg_decode_load" => {
                        let aname = match &args[0] {
                            Expr::Ident(n) => n.clone(),
                            _ => return Err(crate::diag::internal("ogg_decode_load array not ident")),
                        };
                        let aid = *self.arrs.get(&(GLOBAL_ENT, aname))
                            .ok_or_else(|| crate::diag::internal("ogg_decode_load array missing"))?;
                        self.push_const(aid as i32);
                        self.instrs.push(Instr::a(OP_PHYS_BODY, 35));
                        Ok(VT::Int)
                    }
                    "tile_solid_at" => {
                        for a in args { self.gen_expr(a, env, f, refs)?; }
                        self.instrs.push(Instr::a(OP_PHYS_BODY, 26));
                        Ok(VT::Int)
                    }
                    "tile_draw" => {
                        for a in args { self.gen_expr(a, env, f, refs)?; }
                        self.instrs.push(Instr::a(OP_PHYS_BODY, 27));
                        Ok(VT::Int)
                    }
                    "audio_bus" => {
                        for a in args { self.gen_expr(a, env, f, refs)?; }
                        self.instrs.push(Instr::a(OP_PHYS_BODY, 29));
                        Ok(VT::Int)
                    }
                    "audio_stop" => {
                        for a in args { self.gen_expr(a, env, f, refs)?; }
                        self.instrs.push(Instr::a(OP_PHYS_BODY, 31));
                        Ok(VT::Int)
                    }
                    "audio_fx_add" => {
                        for a in args { self.gen_expr(a, env, f, refs)?; }
                        self.instrs.push(Instr::a(OP_PHYS_BODY, 33));
                        Ok(VT::Int)
                    }
                    "audio_fx_clear" => {
                        for a in args { self.gen_expr(a, env, f, refs)?; }
                        self.instrs.push(Instr::a(OP_PHYS_BODY, 34));
                        Ok(VT::Int)
                    }
                    "audio_clip_load" => {
                        self.gen_expr(&args[0], env, f, refs)?;
                        let aname = match &args[1] {
                            Expr::Ident(n) => n.clone(),
                            _ => return Err(crate::diag::internal("audio_clip_load array not ident")),
                        };
                        let aid = *self.arrs.get(&(GLOBAL_ENT, aname))
                            .ok_or_else(|| crate::diag::internal("audio_clip_load array missing"))?;
                        self.push_const(aid as i32);
                        self.instrs.push(Instr::a(OP_PHYS_BODY, 32));
                        Ok(VT::Int)
                    }
                    // v93: the front's fused multiply-add — ONE opcode,
                    // same stack order (a, b, c) as the VM's contract
                    "fma" => {
                        // F1: f32 keeps the legacy OP_FMA_F32 (0xE6); f64 uses
                        // the 0xFE11 MATH_EXT family with sub-opcode 0.
                        let t0 = self.gen_expr(&args[0], env, f, refs)?;
                        for a in &args[1..] {
                            self.gen_expr(a, env, f, refs)?;
                        }
                        if t0 == VT::F64 {
                            self.instrs.push(Instr::a(OP_MATH_EXT, MATH_F64_FMA));
                            return Ok(VT::F64);
                        }
                        self.instrs.push(Instr::new(OP_FMA_F32));
                        Ok(VT::F32)
                    }
                    // v20: the f32 casts + exact sqrt + |x|. spec
                    // [[ir_type]] sector_f32 is the same binary32 lane.
                    "f32" | "sector_f32" => {
                        let t = self.gen_expr(&args[0], env, f, refs)?;
                        match t {
                            VT::Int => self.instrs.push(Instr::new(OP_I2F32)),
                            VT::Fixed => self.instrs.push(Instr::new(OP_FIX2F32)),
                            VT::F64 => self.instrs.push(Instr::new(OP_F642F32)),
                            _ => {}
                        }
                        Ok(VT::F32)
                    }
                    // v23.1: f64 cast + exact sqrt + |x| (two-cell convention)
                    "f64" => {
                        let t = self.gen_expr(&args[0], env, f, refs)?;
                        match t {
                            VT::Int => self.instrs.push(Instr::new(OP_I2F64)),
                            VT::Fixed => self.instrs.push(Instr::new(OP_FIX2F64)),
                            VT::F32 => self.instrs.push(Instr::new(OP_F322F64)),
                            // v54: exact to 2^53 then RNE / RNE
                            VT::I64 => self.instrs.push(Instr::new(OP_I642F64)),
                            VT::U64 => self.instrs.push(Instr::new(OP_U642F64)),
                            // F5c: dd -> f64 (DD_TO_F64, nearest).
                            VT::DD => self.instrs.push(Instr::a(OP_MATH_EXT, DD_TO_F64)),
                            _ => {}
                        }
                        Ok(VT::F64)
                    }
                    // v54: the 64-bit integer casts. i64 <-> u64 is a
                    // bit-exact retag — NO opcode, the two-cell pair passes
                    // straight through (the checker's strictness makes the
                    // signedness difference visible only at div/mod/cmp/shr).
                    "i64" => {
                        let t = self.gen_expr(&args[0], env, f, refs)?;
                        match t {
                            VT::Int => self.instrs.push(Instr::new(OP_I2I64)),
                            VT::U64 => {}
                            VT::F64 => self.instrs.push(Instr::new(OP_F642I64)),
                            // F5c: dd -> i64 (DD_TO_I64, truncate + saturate).
                            VT::DD => self.instrs.push(Instr::a(OP_MATH_EXT, DD_TO_I64)),
                            // F6b: direct Q24.8 fixed -> i64 (raw >> 8).
                            VT::Fixed => self.instrs.push(Instr::new(OP_I64_FROM_FIXED)),
                            _ => {}
                        }
                        Ok(VT::I64)
                    }
                    "u64" => {
                        let t = self.gen_expr(&args[0], env, f, refs)?;
                        match t {
                            VT::Int => self.instrs.push(Instr::new(OP_U2I64)),
                            VT::I64 => {}
                            VT::F64 => self.instrs.push(Instr::new(OP_F642U64)),
                            _ => {}
                        }
                        Ok(VT::U64)
                    }
                    // F2: transcendental source builtins -> 0xFE11 MATH_EXT sub-ops.
                    "fsin" | "fcos" | "ftan" | "fasin" | "facos" | "fexp" | "fexp2" | "flog" | "flog2"
                    | "fsinh" | "fcosh" | "ftanh" | "fcbrt" | "ffloor" | "fceil" | "ftrunc" | "fround" => {
                        let t = self.gen_expr(&args[0], env, f, refs)?;
                        let one = |s: &str| -> &'static str {
                            match s {
                                "fsin" => "SIN", "fcos" => "COS", "ftan" => "TAN",
                                "fasin" => "ASIN", "facos" => "ACOS", "fexp" => "EXP", "fexp2" => "EXP2",
                                "flog" => "LOG", "flog2" => "LOG2", "fsinh" => "SINH", "fcosh" => "COSH",
                                "ftanh" => "TANH", "fcbrt" => "CBRT", "ffloor" => "FLOOR", "fceil" => "CEIL",
                                "ftrunc" => "TRUNC", _ => "ROUND",
                            }
                        };
                        let vt = one(name);
                        if t == VT::F64 {
                            let sub = match vt {
                                "SIN" => MATH_F64_SIN, "COS" => MATH_F64_COS, "TAN" => MATH_F64_TAN,
                                "ASIN" => MATH_F64_ASIN, "ACOS" => MATH_F64_ACOS, "EXP" => MATH_F64_EXP,
                                "EXP2" => MATH_F64_EXP2, "LOG" => MATH_F64_LOG, "LOG2" => MATH_F64_LOG2,
                                "SINH" => MATH_F64_SINH, "COSH" => MATH_F64_COSH, "TANH" => MATH_F64_TANH,
                                "CBRT" => MATH_F64_CBRT, "FLOOR" => MATH_F64_FLOOR, "CEIL" => MATH_F64_CEIL,
                                "TRUNC" => MATH_F64_TRUNC, _ => MATH_F64_ROUND,
                            };
                            self.instrs.push(Instr::a(OP_MATH_EXT, sub));
                            return Ok(VT::F64);
                        }
                        if t == VT::F32 {
                            let sub = match vt {
                                "SIN" => MATH_F32_SIN, "COS" => MATH_F32_COS, "TAN" => MATH_F32_TAN,
                                "ASIN" => MATH_F32_ASIN, "ACOS" => MATH_F32_ACOS, "EXP" => MATH_F32_EXP,
                                "EXP2" => MATH_F32_EXP2, "LOG" => MATH_F32_LOG, "LOG2" => MATH_F32_LOG2,
                                "SINH" => MATH_F32_SINH, "COSH" => MATH_F32_COSH, "TANH" => MATH_F32_TANH,
                                "CBRT" => MATH_F32_CBRT, "FLOOR" => MATH_F32_FLOOR, "CEIL" => MATH_F32_CEIL,
                                "TRUNC" => MATH_F32_TRUNC, _ => MATH_F32_ROUND,
                            };
                            self.instrs.push(Instr::a(OP_MATH_EXT, sub));
                            return Ok(VT::F32);
                        }
                        return Err(crate::diag::internal("float builtin needs f32 or f64"));
                    }
                    "fatan2" | "fpow" | "fhypot" | "ffmod" | "fmin" | "fmax" => {
                        if name == "fmin" || name == "fmax" {
                            if let Expr::Ident(e) = &args[0] {
                                if self.eidx.contains_key(e) { /* fall through to aggregate arm below */ }
                                else { /* float */ }
                            }
                        }
                        // aggregate fmin/fmax were handled earlier only if guarded;
                        // here we only see the float binary forms (the aggregate arm
                        // is emitted below with its own guard check).
                        let is_agg = (name == "fmin" || name == "fmax") && args.len() == 2 && match &args[0] {
                            Expr::Ident(e) => self.eidx.contains_key(e),
                            _ => false,
                        };
                        if is_agg {
                            // emit the aggregate form here (same as the old arm)
                            let (ent, fld) = match (&args[0], &args[1]) {
                                (Expr::Ident(e), Expr::Ident(fl)) => (e, fl),
                                _ => return Err(crate::diag::internal("aggregate args")),
                            };
                            let ei = *self.eidx.get(ent).ok_or_else(|| format!("unknown entity {}", ent))?;
                            let tfi = self.tf_of(ei as u8, fld)? as i32;
                            let mode = if name == "fmin" { 1i32 } else { 2i32 };
                            self.instrs.push(Instr { op: OP_AGG, a: ei as i32, b: mode, c: 0, extra: vec![tfi as u16] });
                            let fvt = self.ctx.entities[ei].fields.iter().find(|x| &x.name == fld)
                                .map(|x| x.vt).unwrap_or(VT::Int);
                            return Ok(fvt);
                        }
                        let t0 = self.gen_expr(&args[0], env, f, refs)?;
                        let t1 = self.gen_expr(&args[1], env, f, refs)?;
                        let sub = if t0 == VT::F64 && t1 == VT::F64 {
                            match name.as_str() {
                                "fatan2" => MATH_F64_ATAN2, "fpow" => MATH_F64_POW, "fhypot" => MATH_F64_HYPOT,
                                "ffmod" => MATH_F64_FMOD, "fmin" => MATH_F64_MIN, _ => MATH_F64_MAX,
                            }
                        } else if t0 == VT::F32 && t1 == VT::F32 {
                            match name.as_str() {
                                "fatan2" => MATH_F32_ATAN2, "fpow" => MATH_F32_POW, "fhypot" => MATH_F32_HYPOT,
                                "ffmod" => MATH_F32_FMOD, "fmin" => MATH_F32_MIN, _ => MATH_F32_MAX,
                            }
                        } else {
                            return Err(crate::diag::internal("float binary builtin type mismatch"));
                        };
                        self.instrs.push(Instr::a(OP_MATH_EXT, sub));
                        return Ok(t0);
                    }
                    "fsqrt" => {
                        let t = self.gen_expr(&args[0], env, f, refs)?;
                        if t == VT::F64 {
                            self.instrs.push(Instr::new(OP_F64_SQRT));
                            return Ok(VT::F64);
                        }
                        self.instrs.push(Instr::new(OP_F32_SQRT));
                        Ok(VT::F32)
                    }
                    "fabs" => {
                        let t = self.gen_expr(&args[0], env, f, refs)?;
                        if t == VT::F64 {
                            self.instrs.push(Instr::a(OP_MATH_EXT, MATH_F64_ABS));
                            return Ok(VT::F64);
                        }
                        self.instrs.push(Instr::a(OP_MATH_EXT, MATH_F32_ABS));
                        Ok(VT::F32)
                    }
                    // ---------------- v23.1: vec4 builtins ----------------
                    "v4u" => {
                        // push x,y,z,w then PACK (top = w)
                        for a in args { self.gen_expr(a, env, f, refs)?; }
                        self.instrs.push(Instr::new(OP_VEC4U_PACK));
                        Ok(VT::Vec4U8)
                    }
                    "v4ux" | "v4uy" | "v4uz" | "v4uw" => {
                        // v23.7 part 5 FIX: the old lowering (UNPACK + drop
                        // the lanes ABOVE the wanted one) leaked the lanes
                        // BELOW it — +1/+2/+3 cells for y/z/w — and any
                        // ARITHMETIC consumer then paired the wanted lane
                        // with the lane under it (`sx += fixed(v4uy(p))`
                        // stored x + y*256 and stranded the accumulator).
                        // Direct-store contexts (`tintw = v4uw(p.tint)`)
                        // were accidentally balanced, which is why the
                        // v23.1 suite never saw it; the interpreter's
                        // saturating push/pop hid the leak while the AOT's
                        // unguarded stack turned it into a wild sp. The
                        // fix is pure arithmetic — no unpack residue,
                        // balanced in EVERY context: lane = (v >> 8k) &
                        // 0xFF. The 0xFF mask makes the shift's
                        // arithmetic-vs-logical flavor irrelevant (both
                        // tiers shift i32; the mask keeps the low byte).
                        self.gen_expr(&args[0], env, f, refs)?;
                        let keep: i32 = match name.as_str() {
                            "v4ux" => 0, "v4uy" => 1, "v4uz" => 2, _ => 3,
                        };
                        self.push_const(8 * keep);
                        self.instrs.push(Instr::new(OP_SHR));
                        self.push_const(0xFF);
                        self.instrs.push(Instr::new(OP_AND_I));
                        Ok(VT::Int)
                    }
                    "v4uadd" => {
                        self.gen_expr(&args[0], env, f, refs)?;
                        self.gen_expr(&args[1], env, f, refs)?;
                        self.instrs.push(Instr::new(OP_VEC4U_ADD));
                        Ok(VT::Vec4U8)
                    }
                    "v4f" => {
                        // pure sugar: four cells pushed x,y,z,w — no opcode
                        for a in args {
                            let t = self.gen_expr(a, env, f, refs)?;
                            if t == VT::Int { self.instrs.push(Instr::new(OP_I2F)); }
                        }
                        Ok(VT::Vec4Fixed)
                    }
                    "v4fadd" | "v4fsub" | "v4fmul" | "v4fdiv" => {
                        self.gen_expr(&args[0], env, f, refs)?;
                        self.gen_expr(&args[1], env, f, refs)?;
                        let opn = match name.as_str() {
                            "v4fadd" => OP_VEC4F_ADD,
                            "v4fsub" => OP_VEC4F_SUB,
                            "v4fmul" => OP_VEC4F_MUL,
                            _ => OP_VEC4F_DIV,
                        };
                        self.instrs.push(Instr::new(opn));
                        Ok(VT::Vec4Fixed)
                    }
                    "v4fdot" => {
                        self.gen_expr(&args[0], env, f, refs)?;
                        self.gen_expr(&args[1], env, f, refs)?;
                        self.instrs.push(Instr::new(OP_VEC4F_DOT));
                        Ok(VT::Fixed)
                    }
                    "rand" => {
                        self.gen_expr(&args[0], env, f, refs)?;
                        self.instrs.push(Instr::new(OP_RAND_MAX));
                        Ok(VT::Int)
                    }
                    "anim" => {
                        self.gen_expr(&args[1], env, f, refs)?;
                        if let Expr::Atom(a) = &args[0] {
                            let anim_atoms: Vec<u16> = self.ctx.anims.iter().map(|x| x.atom).collect();
                            let p = self.dom_pos(&anim_atoms, *a, "anim")?;
                            self.instrs.push(Instr::a(OP_ANIM, p as i32));
                            Ok(VT::Fixed)
                        } else { Err("internal: anim()".into()) }
                    }
                    // v24 plane split: asset(i) reads word i of the
                    // cartridge-embedded / host-fed ASSET plane. Pure
                    // (load-time constant), operand-free: index pops, word
                    // pushes. Past-extent reads soft-land to 0.
                    "asset" => {
                        self.gen_expr(&args[0], env, f, refs)?;
                        self.instrs.push(Instr::new(OP_AREAD));
                        Ok(VT::Int)
                    }
                    "count" => {
                        if let Expr::Ident(ent) = &args[0] {
                            let ei = *self.eidx.get(ent).ok_or_else(|| format!("unknown entity {}", ent))?;
                            self.instrs.push(Instr::a(OP_COUNT, ei as i32));
                            Ok(VT::Int)
                        } else { Err("internal: count()".into()) }
                    }
                    // v20 AGGREGATES: one scan opcode; tf rides extra
                    "sum" | "fmin" | "fmax" => {
                        let (ent, fld) = match (&args[0], &args[1]) {
                            (Expr::Ident(e), Expr::Ident(fl)) => (e, fl),
                            _ => return Err(crate::diag::internal("aggregate args")),
                        };
                        let ei = *self.eidx.get(ent).ok_or_else(|| format!("unknown entity {}", ent))?;
                        let tfi = self.tf_of(ei as u8, fld)? as i32;
                        let mode = match name.as_str() {
                            "sum" => 0i32,
                            "fmin" => 1,
                            _ => 2,
                        };
                        self.instrs.push(Instr { op: OP_AGG, a: ei as i32, b: mode, c: 0, extra: vec![tfi as u16] });
                        let fvt = self.ctx.entities[ei].fields.iter().find(|x| &x.name == fld)
                            .map(|x| x.vt).unwrap_or(VT::Int);
                        Ok(fvt)
                    }
                    // v20 POOLS: plen(P) = live rows, pfull(P) = count == cap
                    // (the C# List.Count / capacity parity — the whole API).
                    "plen" => {
                        if let Expr::Ident(pn) = &args[0] {
                            let pi = *self.pidx.get(pn).ok_or_else(|| format!("unknown pool {}", pn))?;
                            self.instrs.push(Instr::a(OP_PL_LEN, pi as i32));
                            Ok(VT::Int)
                        } else { Err("internal: plen()".into()) }
                    }
                    "pfull" => {
                        if let Expr::Ident(pn) = &args[0] {
                            let pi = *self.pidx.get(pn).ok_or_else(|| format!("unknown pool {}", pn))?;
                            self.instrs.push(Instr::a(OP_PL_LEN, pi as i32));
                            self.push_const(self.ctx.pools[pi].cap as i32);
                            self.instrs.push(Instr::new(OP_EQ_I));
                            Ok(VT::Bool)
                        } else { Err("internal: pfull()".into()) }
                    }
                    // ---------------- v21 DICTS ----------------
                    "mget" => {
                        if let Expr::Ident(d) = &args[0] {
                            let di = *self.didx.get(d)
                                .ok_or_else(|| crate::diag::internal("mget of unknown dict"))?;
                            let _ = self.gen_expr(&args[1], env, f, refs)?;
                            self.instrs.push(Instr::a(OP_M_GET, di as i32));
                            Ok(VT::Int) // raw cell — like saved()
                        } else { Err("internal: mget()".into()) }
                    }
                    "mlen" => {
                        if let Expr::Ident(d) = &args[0] {
                            let di = *self.didx.get(d)
                                .ok_or_else(|| crate::diag::internal("mlen of unknown dict"))?;
                            self.instrs.push(Instr::a(OP_M_LEN, di as i32));
                            Ok(VT::Int)
                        } else { Err("internal: mlen()".into()) }
                    }
                    // ---------------- v21 ENGINE: frame counter ----------------
                    "frame" => {
                        self.instrs.push(Instr::new(OP_FRAME));
                        Ok(VT::Int)
                    }
                    // ---------------- v21 QUERIES: raycast DDA ----------------
                    // ray(grid, gw, gh, x, y, ang, maxd): push gw, gh (raw
                    // ints), x, y (fixed), ang (raw), maxd (fixed) — the VM
                    // pops them reversed; the grid array id rides in `a`.
                    "ray" => {
                        let gid = match &args[0] {
                            Expr::Ident(g) => *self.arrs.get(&(GLOBAL_ENT, g.clone()))
                                .ok_or_else(|| crate::diag::internal(&format!("ray grid {}", g)))?,
                            _ => return Err("internal: ray grid".into()),
                        };
                        for a in args.iter().take(3).skip(1) {
                            let vt = self.gen_expr(a, env, f, refs)?;
                            if vt == VT::Fixed { self.instrs.push(Instr::new(OP_F2I)); }
                        }
                        self.gen_num_fixed(&args[3], env, f, refs)?;
                        self.gen_num_fixed(&args[4], env, f, refs)?;
                        let _ = self.gen_expr(&args[5], env, f, refs)?; // ang raw
                        self.gen_num_fixed(&args[6], env, f, refs)?;
                        self.instrs.push(Instr::a(OP_RAY, gid as i32));
                        Ok(VT::Fixed)
                    }
                    "rayx" => { self.instrs.push(Instr::new(OP_RAY_X)); Ok(VT::Int) }
                    "rayy" => { self.instrs.push(Instr::new(OP_RAY_Y)); Ok(VT::Int) }
                    // ---------------- v21 NAVIGATION: A* ----------------
                    // astar(grid, gw, gh, path, sx, sy, tx, ty): six int args
                    // on the stack; a=grid array, b=path array.
                    "astar" => {
                        let gid = match &args[0] {
                            Expr::Ident(g) => *self.arrs.get(&(GLOBAL_ENT, g.clone()))
                                .ok_or_else(|| crate::diag::internal(&format!("astar grid {}", g)))?,
                            _ => return Err("internal: astar grid".into()),
                        };
                        let pid = match &args[3] {
                            Expr::Ident(g) => *self.arrs.get(&(GLOBAL_ENT, g.clone()))
                                .ok_or_else(|| crate::diag::internal(&format!("astar path {}", g)))?,
                            _ => return Err("internal: astar path".into()),
                        };
                        for (i, a) in args.iter().enumerate() {
                            if i == 0 || i == 3 { continue; }
                            let vt = self.gen_expr(a, env, f, refs)?;
                            if vt == VT::Fixed {
                                self.instrs.push(Instr::new(OP_F2I));
                            }
                        }
                        self.instrs.push(Instr::ab(OP_ASTAR, gid as i32, pid as i32));
                        Ok(VT::Int)
                    }
                    // ---------------- v21 MATHF: Unity Mathf parity ----------------
                    // All lower to existing opcodes (branch diamonds over
                    // temps; opt::select may fuse later). Each argument is
                    // evaluated exactly once.
                    // ---------------- v22 NOISE: lattice value noise ----------------
                    // noise args are Q24.8 on the stack (int literals convert).
                    "noise1" => {
                        self.gen_num_fixed(&args[0], env, f, refs)?;
                        self.instrs.push(Instr::new(OP_NOISE1));
                        Ok(VT::Fixed)
                    }
                    "noise2" => {
                        self.gen_num_fixed(&args[0], env, f, refs)?;
                        self.gen_num_fixed(&args[1], env, f, refs)?;
                        self.instrs.push(Instr::new(OP_NOISE2));
                        Ok(VT::Fixed)
                    }
                    // ---------------- v22 DICT ITERATION ----------------
                    // mnext(D, cursor): cursor on the stack, dict id in a.
                    "mnext" => {
                        let di = match &args[0] {
                            Expr::Ident(d) => *self.didx.get(d)
                                .ok_or_else(|| crate::diag::internal(&format!("mnext dict {}", d)))?,
                            _ => return Err("internal: mnext dict".into()),
                        };
                        let _ = self.gen_expr(&args[1], env, f, refs)?;
                        self.instrs.push(Instr::a(OP_M_NEXT, di as i32));
                        Ok(VT::Int)
                    }
                    "mnextv" => { self.instrs.push(Instr::new(OP_M_NEXT_V)); Ok(VT::Int) }
                    "mnextc" => { self.instrs.push(Instr::new(OP_M_NEXT_C)); Ok(VT::Int) }
                    // ---------------- v22 QUEUES/STACKS/ARRAYS ----------------
                    "qpop" | "qlen" | "spop" | "slen" | "speek" | "afind" | "acount" => {
                        let ai = match &args[0] {
                            Expr::Ident(a) => *self.arrs.get(&(GLOBAL_ENT, a.clone()))
                                .ok_or_else(|| crate::diag::internal(&format!("{} array {}", name, a)))?,
                            _ => return Err("internal: array arg".into()),
                        };
                        if matches!(name.as_str(), "afind" | "acount") {
                            // value under the array id: evaluate it too
                            // (stack: val; VM pops val, then reads a)
                            let _ = self.gen_expr(&args[1], env, f, refs)?;
                        }
                        let op = match name.as_str() {
                            "qpop" => OP_QPOP, "qlen" => OP_QLEN,
                            "spop" => OP_SPOP, "slen" => OP_SLEN,
                            "speek" => OP_SPEEK, "afind" => OP_AFIND,
                            _ => OP_ACOUNT,
                        };
                        self.instrs.push(Instr::a(op, ai as i32));
                        Ok(VT::Int)
                    }
                    "floor" | "ceil" | "round" => {
                        self.gen_expr(&args[0], env, f, refs)?;
                        match name.as_str() {
                            "ceil" => { self.push_const(255); self.instrs.push(Instr::new(OP_ADD_I)); }
                            "round" => { self.push_const(128); self.instrs.push(Instr::new(OP_ADD_I)); }
                            _ => {}
                        }
                        self.push_const(-256); // 0xFFFFFF00: clears the 8 frac bits (two's-complement floor)
                        self.instrs.push(Instr::new(OP_AND_I));
                        Ok(VT::Fixed)
                    }
                    "sign" => {
                        let vt = self.gen_expr(&args[0], env, f, refs)?;
                        let t = self.temp_local(env);
                        self.instrs.push(Instr::a(OP_ST_LOCAL, t as i32));
                        let (lt, gt) = if vt == VT::Fixed { (OP_LT_F, OP_GT_F) } else { (OP_LT_I, OP_GT_I) };
                        // x > 0 ? 1 : (x < 0 ? -1 : 0) — constants in the
                        // value's class (fixed args yield fixed ±1.0)
                        let (one, negone) = if vt == VT::Fixed { (256i32, -256i32) } else { (1i32, -1i32) };
                        self.instrs.push(Instr::a(OP_LD_LOCAL, t as i32));
                        self.instrs.push(Instr::a(OP_PUSH_S8, 0));
                        self.instrs.push(Instr::new(gt));
                        let jz1 = self.instrs.len();
                        self.instrs.push(Instr::a(OP_JZ, 0));
                        self.push_const(one);
                        let je1 = self.instrs.len();
                        self.instrs.push(Instr::a(OP_JMP, 0));
                        self.instrs[jz1].a = self.instrs.len() as i32;
                        self.instrs.push(Instr::a(OP_LD_LOCAL, t as i32));
                        self.instrs.push(Instr::a(OP_PUSH_S8, 0));
                        self.instrs.push(Instr::new(lt));
                        let jz2 = self.instrs.len();
                        self.instrs.push(Instr::a(OP_JZ, 0));
                        self.push_const(negone);
                        let je2 = self.instrs.len();
                        self.instrs.push(Instr::a(OP_JMP, 0));
                        self.instrs[jz2].a = self.instrs.len() as i32;
                        self.instrs.push(Instr::a(OP_PUSH_S8, 0));
                        self.instrs[je1].a = self.instrs.len() as i32;
                        self.instrs[je2].a = self.instrs.len() as i32;
                        Ok(vt)
                    }
                    "smoothstep" => {
                        // t = clamp((x-e0)/(e1-e0), 0, 1); result = t*t*(3-2t)
                        let mut ts = [0usize; 3];
                        for (i, a) in args.iter().enumerate() {
                            let t = self.gen_expr(a, env, f, refs)?;
                            self.convert(t, VT::Fixed);
                            ts[i] = self.temp_local(env);
                            self.instrs.push(Instr::a(OP_ST_LOCAL, ts[i] as i32));
                        }
                        // q = (x - e0) / (e1 - e0)
                        self.instrs.push(Instr::a(OP_LD_LOCAL, ts[2] as i32));
                        self.instrs.push(Instr::a(OP_LD_LOCAL, ts[0] as i32));
                        self.instrs.push(Instr::new(OP_SUB_F));
                        self.instrs.push(Instr::a(OP_LD_LOCAL, ts[1] as i32));
                        self.instrs.push(Instr::a(OP_LD_LOCAL, ts[0] as i32));
                        self.instrs.push(Instr::new(OP_SUB_F));
                        self.instrs.push(Instr::new(OP_DIV_F));
                        // clamp(q, 0, 1): max(min(q, 1), 0) — fixed 1.0 = 256
                        let tq = self.temp_local(env);
                        self.instrs.push(Instr::a(OP_ST_LOCAL, tq as i32));
                        self.instrs.push(Instr::a(OP_LD_LOCAL, tq as i32));
                        self.push_const(256);
                        self.instrs.push(Instr::new(OP_GT_F));
                        let jz1 = self.instrs.len();
                        self.instrs.push(Instr::a(OP_JZ, 0));
                        self.push_const(256);
                        let je1 = self.instrs.len();
                        self.instrs.push(Instr::a(OP_JMP, 0));
                        self.instrs[jz1].a = self.instrs.len() as i32;
                        self.instrs.push(Instr::a(OP_LD_LOCAL, tq as i32));
                        self.instrs[je1].a = self.instrs.len() as i32;
                        let tm = self.temp_local(env);
                        self.instrs.push(Instr::a(OP_ST_LOCAL, tm as i32));
                        self.instrs.push(Instr::a(OP_LD_LOCAL, tm as i32));
                        self.instrs.push(Instr::a(OP_PUSH_S8, 0));
                        self.instrs.push(Instr::new(OP_LT_F));
                        let jz2 = self.instrs.len();
                        self.instrs.push(Instr::a(OP_JZ, 0));
                        self.instrs.push(Instr::a(OP_PUSH_S8, 0));
                        let je2 = self.instrs.len();
                        self.instrs.push(Instr::a(OP_JMP, 0));
                        self.instrs[jz2].a = self.instrs.len() as i32;
                        self.instrs.push(Instr::a(OP_LD_LOCAL, tm as i32));
                        self.instrs[je2].a = self.instrs.len() as i32;
                        let tt = self.temp_local(env);
                        self.instrs.push(Instr::a(OP_ST_LOCAL, tt as i32));
                        // t*t*(3 - 2t) — the 2 and 3 are FIXED literals
                        self.instrs.push(Instr::a(OP_LD_LOCAL, tt as i32));
                        self.instrs.push(Instr::a(OP_LD_LOCAL, tt as i32));
                        self.instrs.push(Instr::new(OP_MUL_F));
                        self.push_const(768); // 3.0
                        self.instrs.push(Instr::a(OP_LD_LOCAL, tt as i32));
                        self.push_const(512); // 2.0
                        self.instrs.push(Instr::new(OP_MUL_F));
                        self.instrs.push(Instr::new(OP_SUB_F));
                        self.instrs.push(Instr::new(OP_MUL_F));
                        Ok(VT::Fixed)
                    }
                    "move_to" => {
                        // move_to(cur, target, maxd) = |target-cur| <= maxd ? target
                        //   : cur + sign(target-cur) * maxd
                        let mut ts = [0usize; 3];
                        for (i, a) in args.iter().enumerate() {
                            let t = self.gen_expr(a, env, f, refs)?;
                            self.convert(t, VT::Fixed);
                            ts[i] = self.temp_local(env);
                            self.instrs.push(Instr::a(OP_ST_LOCAL, ts[i] as i32));
                        }
                        // d = target - cur
                        self.instrs.push(Instr::a(OP_LD_LOCAL, ts[1] as i32));
                        self.instrs.push(Instr::a(OP_LD_LOCAL, ts[0] as i32));
                        self.instrs.push(Instr::new(OP_SUB_F));
                        let td = self.temp_local(env);
                        self.instrs.push(Instr::a(OP_ST_LOCAL, td as i32));
                        // far = d > maxd || -d > maxd
                        self.instrs.push(Instr::a(OP_LD_LOCAL, td as i32));
                        self.instrs.push(Instr::a(OP_LD_LOCAL, ts[2] as i32));
                        self.instrs.push(Instr::new(OP_GT_F));
                        let jz1 = self.instrs.len();
                        self.instrs.push(Instr::a(OP_JZ, 0));
                        self.instrs.push(Instr::a(OP_PUSH_S8, 1)); // true
                        let je1 = self.instrs.len();
                        self.instrs.push(Instr::a(OP_JMP, 0));
                        self.instrs[jz1].a = self.instrs.len() as i32;
                        self.instrs.push(Instr::a(OP_LD_LOCAL, td as i32));
                        self.instrs.push(Instr::new(OP_NEG));
                        self.instrs.push(Instr::a(OP_LD_LOCAL, ts[2] as i32));
                        self.instrs.push(Instr::new(OP_GT_F));
                        self.instrs[je1].a = self.instrs.len() as i32;
                        let jz2 = self.instrs.len();
                        self.instrs.push(Instr::a(OP_JZ, 0));
                        // far branch: cur + sign(d)*maxd — the sign is selected
                        // branchingly (+1.0 / -1.0), multiplied by maxd, added to cur
                        self.instrs.push(Instr::a(OP_LD_LOCAL, td as i32));
                        self.instrs.push(Instr::a(OP_PUSH_S8, 0));
                        self.instrs.push(Instr::new(OP_GE_F));
                        let jz3 = self.instrs.len();
                        self.instrs.push(Instr::a(OP_JZ, 0));
                        self.push_const(256); // +1.0
                        let je3 = self.instrs.len();
                        self.instrs.push(Instr::a(OP_JMP, 0));
                        self.instrs[jz3].a = self.instrs.len() as i32;
                        self.push_const(-256); // -1.0
                        self.instrs[je3].a = self.instrs.len() as i32;
                        self.instrs.push(Instr::a(OP_LD_LOCAL, ts[2] as i32));
                        self.instrs.push(Instr::new(OP_MUL_F)); // sign * maxd
                        self.instrs.push(Instr::a(OP_LD_LOCAL, ts[0] as i32));
                        self.instrs.push(Instr::new(OP_ADD_F)); // + cur
                        let jend = self.instrs.len();
                        self.instrs.push(Instr::a(OP_JMP, 0));
                        // near branch: target
                        self.instrs[jz2].a = self.instrs.len() as i32;
                        self.instrs.push(Instr::a(OP_LD_LOCAL, ts[1] as i32));
                        self.instrs[jend].a = self.instrs.len() as i32;
                        Ok(VT::Fixed)
                    }
                    "repeat" => {
                        // repeat(t, len) = t - floor(t/len)*len (negative-safe).
                        // Push t FIRST so the final SUB_F computes t - prod.
                        let mut ts = [0usize; 2];
                        for (i, a) in args.iter().enumerate() {
                            let t = self.gen_expr(a, env, f, refs)?;
                            self.convert(t, VT::Fixed);
                            ts[i] = self.temp_local(env);
                            self.instrs.push(Instr::a(OP_ST_LOCAL, ts[i] as i32));
                        }
                        self.instrs.push(Instr::a(OP_LD_LOCAL, ts[0] as i32)); // t
                        self.instrs.push(Instr::a(OP_LD_LOCAL, ts[0] as i32));
                        self.instrs.push(Instr::a(OP_LD_LOCAL, ts[1] as i32));
                        self.instrs.push(Instr::new(OP_DIV_F));
                        self.push_const(-256);
                        self.instrs.push(Instr::new(OP_AND_I)); // floor(q)
                        self.instrs.push(Instr::a(OP_LD_LOCAL, ts[1] as i32));
                        self.instrs.push(Instr::new(OP_MUL_F)); // floor*len
                        self.instrs.push(Instr::new(OP_SUB_F)); // t - prod
                        Ok(VT::Fixed)
                    }
                    "pingpong" => {
                        // pingpong(t, len) = len - |repeat(t, 2len) - len|
                        let mut ts = [0usize; 2];
                        for (i, a) in args.iter().enumerate() {
                            let t = self.gen_expr(a, env, f, refs)?;
                            self.convert(t, VT::Fixed);
                            ts[i] = self.temp_local(env);
                            self.instrs.push(Instr::a(OP_ST_LOCAL, ts[i] as i32));
                        }
                        // L = t - floor(t/(2len))*(2len); t first, 2 fixed
                        self.instrs.push(Instr::a(OP_LD_LOCAL, ts[0] as i32)); // t
                        self.instrs.push(Instr::a(OP_LD_LOCAL, ts[1] as i32));
                        self.push_const(512); // 2.0
                        self.instrs.push(Instr::new(OP_MUL_F)); // 2len on stack
                        let tl2 = self.temp_local(env);
                        self.instrs.push(Instr::a(OP_ST_LOCAL, tl2 as i32));
                        self.instrs.push(Instr::a(OP_LD_LOCAL, ts[0] as i32));
                        self.instrs.push(Instr::a(OP_LD_LOCAL, tl2 as i32));
                        self.instrs.push(Instr::new(OP_DIV_F));
                        self.push_const(-256);
                        self.instrs.push(Instr::new(OP_AND_I)); // floor
                        self.instrs.push(Instr::a(OP_LD_LOCAL, tl2 as i32));
                        self.instrs.push(Instr::new(OP_MUL_F));
                        self.instrs.push(Instr::new(OP_SUB_F)); // t - prod = L
                        let tl = self.temp_local(env);
                        self.instrs.push(Instr::a(OP_ST_LOCAL, tl as i32));
                        // d = L - len
                        self.instrs.push(Instr::a(OP_LD_LOCAL, tl as i32));
                        self.instrs.push(Instr::a(OP_LD_LOCAL, ts[1] as i32));
                        self.instrs.push(Instr::new(OP_SUB_F));
                        let td = self.temp_local(env);
                        self.instrs.push(Instr::a(OP_ST_LOCAL, td as i32));
                        // |d| via branch (abs lowering)
                        self.instrs.push(Instr::a(OP_LD_LOCAL, td as i32));
                        self.instrs.push(Instr::a(OP_PUSH_S8, 0));
                        self.instrs.push(Instr::new(OP_LT_F));
                        let jz = self.instrs.len();
                        self.instrs.push(Instr::a(OP_JZ, 0));
                        self.instrs.push(Instr::a(OP_LD_LOCAL, td as i32));
                        self.instrs.push(Instr::new(OP_NEG));
                        let je = self.instrs.len();
                        self.instrs.push(Instr::a(OP_JMP, 0));
                        self.instrs[jz].a = self.instrs.len() as i32;
                        self.instrs.push(Instr::a(OP_LD_LOCAL, td as i32));
                        self.instrs[je].a = self.instrs.len() as i32;
                        // len - |d|  =  len + (-|d|)
                        self.instrs.push(Instr::new(OP_NEG));
                        self.instrs.push(Instr::a(OP_LD_LOCAL, ts[1] as i32));
                        self.instrs.push(Instr::new(OP_ADD_F));
                        Ok(VT::Fixed)
                    }
                    "delta_ang" => {
                        // (b - a + 2048) & 4095 - 2048  [signed wrap-correct]
                        // SUB computes first-pushed minus second: b then a
                        let _ = self.gen_expr(&args[1], env, f, refs)?;
                        let _ = self.gen_expr(&args[0], env, f, refs)?;
                        self.instrs.push(Instr::new(OP_SUB_I));
                        self.push_const(2048);
                        self.instrs.push(Instr::new(OP_ADD_I));
                        self.push_const(4095);
                        self.instrs.push(Instr::new(OP_AND_I));
                        self.push_const(2048);
                        self.instrs.push(Instr::new(OP_SUB_I));
                        Ok(VT::Ang)
                    }
                    "lerp_ang" => {
                        // a + int(delta_ang(a,b) as fixed * t) & 4095
                        let ta = self.temp_local(env);
                        let tt = self.temp_local(env);
                        self.gen_expr(&args[0], env, f, refs)?;
                        self.instrs.push(Instr::a(OP_ST_LOCAL, ta as i32));
                        self.gen_expr(&args[1], env, f, refs)?;
                        self.instrs.push(Instr::a(OP_ST_LOCAL, tt as i32));
                        // d = delta_ang(ta, tb): (tb - ta + 2048) & 4095 - 2048
                        self.instrs.push(Instr::a(OP_LD_LOCAL, tt as i32));
                        self.instrs.push(Instr::a(OP_LD_LOCAL, ta as i32));
                        self.instrs.push(Instr::new(OP_SUB_I));
                        self.push_const(2048);
                        self.instrs.push(Instr::new(OP_ADD_I));
                        self.push_const(4095);
                        self.instrs.push(Instr::new(OP_AND_I));
                        self.push_const(2048);
                        self.instrs.push(Instr::new(OP_SUB_I));
                        self.instrs.push(Instr::new(OP_I2F)); // fixed(d)
                        let tvt = self.gen_expr(&args[2], env, f, refs)?;
                        self.convert(tvt, VT::Fixed);
                        self.instrs.push(Instr::new(OP_MUL_F));
                        self.instrs.push(Instr::new(OP_F2I));
                        self.instrs.push(Instr::a(OP_LD_LOCAL, ta as i32));
                        self.instrs.push(Instr::new(OP_ADD_I));
                        self.push_const(4095);
                        self.instrs.push(Instr::new(OP_AND_I));
                        Ok(VT::Ang)
                    }
                    "damp" => {
                        // damp(cur, target, rate): k = 1 - e^(-rate/60) baked
                        // at compile time; lowering = cur + (target-cur)*k.
                        let rate_val: f64 = match &args[2] {
                            Expr::FixLit(raw) => *raw as f64 / 256.0,
                            Expr::IntLit(v) => *v as f64,
                            _ => return Err(crate::diag::internal("damp rate not a literal")),
                        };
                        let mut k = (256.0 * (1.0 - (-rate_val / 60.0).exp())).round() as i32;
                        if k < 1 { k = 1; }
                        if k > 255 { k = 255; }
                        let mut ts = [0usize; 2];
                        for (i, a) in args.iter().take(2).enumerate() {
                            let t = self.gen_expr(a, env, f, refs)?;
                            self.convert(t, VT::Fixed);
                            ts[i] = self.temp_local(env);
                            self.instrs.push(Instr::a(OP_ST_LOCAL, ts[i] as i32));
                        }
                        self.instrs.push(Instr::a(OP_LD_LOCAL, ts[1] as i32));
                        self.instrs.push(Instr::a(OP_LD_LOCAL, ts[0] as i32));
                        self.instrs.push(Instr::new(OP_SUB_F));
                        self.push_const(k); // k is already the Q24.8 raw of the fraction
                        self.instrs.push(Instr::new(OP_MUL_F));
                        self.instrs.push(Instr::a(OP_LD_LOCAL, ts[0] as i32));
                        self.instrs.push(Instr::new(OP_ADD_F));
                        Ok(VT::Fixed)
                    }
                    // v7: SRAM persistence (raw 32-bit slots)
                    "saved" | "savedf" => {
                        self.gen_expr(&args[0], env, f, refs)?;
                        self.instrs.push(Instr::new(OP_SAVED));
                        Ok(if name == "savedf" { VT::Fixed } else { VT::Int })
                    }
                    // v7: overflow-safe distance (i64 internals)
                    "dist" => {
                        for a in args { self.gen_num_fixed(a, env, f, refs)?; }
                        self.instrs.push(Instr::new(OP_DIST));
                        Ok(VT::Fixed)
                    }
                    // v7: screen-convention aim (integer CORDIC)
                    "atan2" => {
                        self.gen_num_fixed(&args[0], env, f, refs)?;
                        self.gen_num_fixed(&args[1], env, f, refs)?;
                        self.instrs.push(Instr::new(OP_ATAN2));
                        Ok(VT::Ang)
                    }
                    // v90: ang -> radians (Q24.8), composed from existing ops
                    // (no new opcode, so every backend already lowers it):
                    //   I2F(ang) = ang<<8; *1608 (Q24.8 2*pi) >>8 = ang*1608;
                    //   >>4 = ang*100.5 = Q24.8 radians (1608 = round(2*pi*256),
                    //   0.03% low — the nearest value on the fixed grid).
                    "rad" => {
                        let t = self.gen_expr(&args[0], env, f, refs)?;
                        if t == VT::Int { self.instrs.push(Instr::new(OP_I2F)); }
                        self.push_const(1608);
                        self.instrs.push(Instr::new(OP_MUL_F));
                        self.push_const(4);
                        self.instrs.push(Instr::new(OP_SHR));
                        Ok(VT::Fixed)
                    }
                    // ---------------- Slice 2: liblila_sim bridge ----------------
                    "sim_seed" => {
                        let vt = self.gen_expr(&args[0], env, f, refs)?;
                        if vt == VT::Fixed { self.instrs.push(Instr::new(OP_F2I)); }
                        self.instrs.push(Instr::new(OP_SIM_SEED));
                        Ok(VT::Int)
                    }
                    "sim_random" => {
                        self.instrs.push(Instr::new(OP_SIM_RANDOM));
                        Ok(VT::F32)
                    }
                    "sim_rng_u32" => {
                        self.instrs.push(Instr::new(OP_SIM_RNG_U32));
                        Ok(VT::Int)
                    }
                    "sim_dt" => {
                        self.instrs.push(Instr::a(OP_SIM_CLOCK, 0));
                        Ok(VT::F32)
                    }
                    "sim_elapsed" => {
                        self.instrs.push(Instr::a(OP_SIM_CLOCK, 1));
                        Ok(VT::F32)
                    }
                    "sim_now_ms" => {
                        self.instrs.push(Instr::a(OP_SIM_CLOCK, 2));
                        Ok(VT::F32)
                    }
                    "sim_sin" | "sim_cos" | "sim_exp" => {
                        self.gen_expr(&args[0], env, f, refs)?;
                        let sel = if name == "sim_sin" { 0 } else if name == "sim_cos" { 1 } else { 3 };
                        self.instrs.push(Instr::a(OP_SIM_MATH, sel));
                        Ok(VT::F32)
                    }
                    "sim_atan2" | "sim_pow" => {
                        self.gen_expr(&args[0], env, f, refs)?;
                        self.gen_expr(&args[1], env, f, refs)?;
                        let sel = if name == "sim_atan2" { 2 } else { 4 };
                        self.instrs.push(Instr::a(OP_SIM_MATH, sel));
                        Ok(VT::F32)
                    }
                    "sim_grid_circle" | "sim_grid_box" => {
                        let circle = name == "sim_grid_circle";
                        let pid = match &args[0] {
                            Expr::Ident(g) => *self.arrs.get(&(GLOBAL_ENT, g.clone()))
                                .ok_or_else(|| crate::diag::internal(&format!("{} pos array {}", name, g)))?,
                            _ => return Err("internal: sim_grid pos array".into()),
                        };
                        let oi = if circle { 5 } else { 6 };
                        let oid = match &args[oi] {
                            Expr::Ident(g) => *self.arrs.get(&(GLOBAL_ENT, g.clone()))
                                .ok_or_else(|| crate::diag::internal(&format!("{} out array {}", name, g)))?,
                            _ => return Err("internal: sim_grid out array".into()),
                        };
                        let cvt = self.gen_expr(&args[1], env, f, refs)?;
                        if cvt == VT::Fixed { self.instrs.push(Instr::new(OP_F2I)); }
                        for a in &args[2..oi] {
                            self.gen_num_fixed(a, env, f, refs)?;
                        }
                        self.instrs.push(Instr::abc(OP_SIM_GRID, pid as i32, oid as i32, if circle { 0 } else { 1 }));
                        Ok(VT::Int)
                    }
                    // v8 OPTIMIZER subsystem 3: swept Minkowski interval test
                    // (stack: ax ay avx avy bx by hw hh -> bool). ONE opcode,
                    // the whole continuous 1D inequality solve per axis.
                    "swept_hit" => {
                        for a in args { self.gen_num_fixed(a, env, f, refs)?; }
                        self.instrs.push(Instr::new(OP_SWEPT));
                        Ok(VT::Bool)
                    }
                    // ---------------- v11 3D + arrays ----------------
                    // proj3: pops z, y, x -> pushes scale; stash readable via
                    // projx/projy/projok (evaluation-order contract: they read
                    // the LAST proj3 in the same expression/statement).
                    "proj3" => {
                        for a in args { self.gen_num_fixed(a, env, f, refs)?; }
                        self.instrs.push(Instr::new(OP_PROJ3));
                        Ok(VT::Fixed)
                    }
                    "projx" => { self.instrs.push(Instr::new(OP_PROJ_X)); Ok(VT::Fixed) }
                    "projy" => { self.instrs.push(Instr::new(OP_PROJ_Y)); Ok(VT::Fixed) }
                    "projok" => { self.instrs.push(Instr::new(OP_PROJ_OK)); Ok(VT::Bool) }
                    // alen: the capacity is a compile-time constant — zero
                    // runtime bytes beyond the constant push.
                    "alen" => {
                        let cap = match &args[0] {
                            Expr::Ident(name) => {
                                let id = *self.arrs.get(&(GLOBAL_ENT, name.clone()))
                                    .ok_or_else(|| crate::diag::internal(&format!("alen array {}", name)))?;
                                self.ctx.arrays[id].cap as i32
                            }
                            Expr::Field(inner, fname) => {
                                let v = match &**inner {
                                    Expr::Ident(v) => v.clone(),
                                    _ => return Err("internal: alen base".into()),
                                };
                                let ei = match env.locals.iter().rev().find(|(n, _)| *n == v).map(|(_, vt)| *vt) {
                                    Some(VT::Ent(ei)) => ei,
                                    _ => return Err(format!("'{}' is not an entity variable", v)),
                                };
                                let id = *self.arrs.get(&(ei as u8, fname.clone()))
                                    .ok_or_else(|| crate::diag::internal(&format!("alen array {}", fname)))?;
                                self.ctx.arrays[id].cap as i32
                            }
                            _ => return Err("internal: alen arg".into()),
                        };
                        self.push_const(cap);
                        Ok(VT::Int)
                    }
                    // ---------------- v17: scalar math builtins ----------------
                    // All lower to existing opcodes (branch diamonds over
                    // temps; opt::select may fuse later). Each argument is
                    // evaluated exactly once — rand() stays deterministic.
                    "abs" => {
                        let vt = self.gen_expr(&args[0], env, f, refs)?;
                        let t = self.temp_local(env);
                        self.instrs.push(Instr::a(OP_ST_LOCAL, t as i32));
                        self.instrs.push(Instr::a(OP_LD_LOCAL, t as i32));
                        self.instrs.push(Instr::a(OP_PUSH_S8, 0));
                        self.instrs.push(Instr::new(if vt == VT::Fixed { OP_LT_F } else { OP_LT_I }));
                        let jz = self.instrs.len();
                        self.instrs.push(Instr::a(OP_JZ, 0));
                        self.instrs.push(Instr::a(OP_LD_LOCAL, t as i32));
                        self.instrs.push(Instr::new(OP_NEG));
                        let jend = self.instrs.len();
                        self.instrs.push(Instr::a(OP_JMP, 0));
                        self.instrs[jz].a = self.instrs.len() as i32;
                        self.instrs[jend].a = self.instrs.len() as i32;
                        Ok(vt)
                    }
                    "min" | "max" => {
                        let is_min = name == "min";
                        // normalize both to the unified class, evaluate once
                        let unified = refs.expr_type(e, &env.locals, f)?;
                        let at = self.gen_expr(&args[0], env, f, refs)?;
                        self.convert(at, unified);
                        let ta = self.temp_local(env);
                        self.instrs.push(Instr::a(OP_ST_LOCAL, ta as i32));
                        let bt = self.gen_expr(&args[1], env, f, refs)?;
                        self.convert(bt, unified);
                        let tb = self.temp_local(env);
                        self.instrs.push(Instr::a(OP_ST_LOCAL, tb as i32));
                        // cond = ta < tb (min) / ta > tb (max)
                        self.instrs.push(Instr::a(OP_LD_LOCAL, ta as i32));
                        self.instrs.push(Instr::a(OP_LD_LOCAL, tb as i32));
                        self.instrs.push(Instr::new(match (unified, is_min) {
                            (VT::Fixed, true) => OP_LT_F,
                            (VT::Fixed, false) => OP_GT_F,
                            (_, true) => OP_LT_I,
                            (_, false) => OP_GT_I,
                        }));
                        let jz = self.instrs.len();
                        self.instrs.push(Instr::a(OP_JZ, 0));
                        self.instrs.push(Instr::a(OP_LD_LOCAL, ta as i32));
                        let jend = self.instrs.len();
                        self.instrs.push(Instr::a(OP_JMP, 0));
                        self.instrs[jz].a = self.instrs.len() as i32;
                        self.instrs.push(Instr::a(OP_LD_LOCAL, tb as i32));
                        self.instrs[jend].a = self.instrs.len() as i32;
                        Ok(unified)
                    }
                    "clamp" => {
                        // clamp(v, lo, hi) = max(min(v, lo), hi)
                        let unified = refs.expr_type(e, &env.locals, f)?;
                        let cvt = |g: &mut Gen, a: &Expr, env: &mut Env| -> Result<(), String> {
                            let t = g.gen_expr(a, env, f, refs)?;
                            g.convert(t, unified);
                            Ok(())
                        };
                        let mut temps = [0usize; 3];
                        for (i, a) in args.iter().enumerate() {
                            cvt(self, a, env)?;
                            temps[i] = self.temp_local(env);
                            self.instrs.push(Instr::a(OP_ST_LOCAL, temps[i] as i32));
                        }
                        let lt = |g: &mut Gen, op: u16| g.instrs.push(Instr::new(op));
                        let (lt_f, gt_f) = (OP_LT_F, OP_GT_F);
                        let (lt_i, gt_i) = (OP_LT_I, OP_GT_I);
                        // m = v < lo ? lo : v
                        self.instrs.push(Instr::a(OP_LD_LOCAL, temps[0] as i32));
                        self.instrs.push(Instr::a(OP_LD_LOCAL, temps[1] as i32));
                        if unified == VT::Fixed { lt(self, lt_f); } else { lt(self, lt_i); }
                        let jz1 = self.instrs.len();
                        self.instrs.push(Instr::a(OP_JZ, 0));
                        self.instrs.push(Instr::a(OP_LD_LOCAL, temps[1] as i32));
                        let je1 = self.instrs.len();
                        self.instrs.push(Instr::a(OP_JMP, 0));
                        self.instrs[jz1].a = self.instrs.len() as i32;
                        self.instrs.push(Instr::a(OP_LD_LOCAL, temps[0] as i32));
                        self.instrs[je1].a = self.instrs.len() as i32;
                        let tm = self.temp_local(env);
                        self.instrs.push(Instr::a(OP_ST_LOCAL, tm as i32));
                        // r = m > hi ? hi : m
                        self.instrs.push(Instr::a(OP_LD_LOCAL, tm as i32));
                        self.instrs.push(Instr::a(OP_LD_LOCAL, temps[2] as i32));
                        if unified == VT::Fixed { lt(self, gt_f); } else { lt(self, gt_i); }
                        let jz2 = self.instrs.len();
                        self.instrs.push(Instr::a(OP_JZ, 0));
                        self.instrs.push(Instr::a(OP_LD_LOCAL, temps[2] as i32));
                        let je2 = self.instrs.len();
                        self.instrs.push(Instr::a(OP_JMP, 0));
                        self.instrs[jz2].a = self.instrs.len() as i32;
                        self.instrs.push(Instr::a(OP_LD_LOCAL, tm as i32));
                        self.instrs[je2].a = self.instrs.len() as i32;
                        Ok(unified)
                    }
                    "lerp" => {
                        // lerp(a, b, t) = a + (b - a) * t   [all Q24.8]
                        let mut lts = [0usize; 3];
                        for (i, a) in args.iter().enumerate() {
                            let t = self.gen_expr(a, env, f, refs)?;
                            self.convert(t, VT::Fixed);
                            lts[i] = self.temp_local(env);
                            self.instrs.push(Instr::a(OP_ST_LOCAL, lts[i] as i32));
                        }
                        // push b, a -> b - a
                        self.instrs.push(Instr::a(OP_LD_LOCAL, lts[1] as i32));
                        self.instrs.push(Instr::a(OP_LD_LOCAL, lts[0] as i32));
                        self.instrs.push(Instr::new(OP_SUB_F));
                        self.instrs.push(Instr::a(OP_LD_LOCAL, lts[2] as i32));
                        self.instrs.push(Instr::new(OP_MUL_F));
                        self.instrs.push(Instr::a(OP_LD_LOCAL, lts[0] as i32));
                        self.instrs.push(Instr::new(OP_ADD_F));
                        Ok(VT::Fixed)
                    }
                    // ---------------- v86: the curve vocabulary ----------------
                    // sat(x): clamp to [0.0, 1.0] — the clamp arm's own
                    // pattern with the constants folded in
                    "sat" => {
                        let unified = refs.expr_type(e, &env.locals, f)?;
                        let t = self.gen_expr(&args[0], env, f, refs)?;
                        self.convert(t, unified);
                        let tx = self.temp_local(env);
                        self.instrs.push(Instr::a(OP_ST_LOCAL, tx as i32));
                        // x < 0.0 ? 0.0 : (x > 1.0 ? 1.0 : x)
                        self.instrs.push(Instr::a(OP_LD_LOCAL, tx as i32));
                        self.push_const(0);
                        if unified == VT::Fixed { self.instrs.push(Instr::new(OP_LT_F)); } else { self.instrs.push(Instr::new(OP_LT_I)); }
                        let jz1 = self.instrs.len();
                        self.instrs.push(Instr::a(OP_JZ, 0));
                        self.push_const(0);
                        let je1 = self.instrs.len();
                        self.instrs.push(Instr::a(OP_JMP, 0));
                        self.instrs[jz1].a = self.instrs.len() as i32;
                        // inner: x > 1.0 ? 1.0 : x
                        self.instrs.push(Instr::a(OP_LD_LOCAL, tx as i32));
                        self.push_const(256); // 1.0 in Q24.8
                        if unified == VT::Fixed { self.instrs.push(Instr::new(OP_GT_F)); } else { self.instrs.push(Instr::new(OP_GT_I)); }
                        let jz2 = self.instrs.len();
                        self.instrs.push(Instr::a(OP_JZ, 0));
                        self.push_const(256);
                        let je2 = self.instrs.len();
                        self.instrs.push(Instr::a(OP_JMP, 0));
                        self.instrs[jz2].a = self.instrs.len() as i32;
                        self.instrs.push(Instr::a(OP_LD_LOCAL, tx as i32));
                        self.instrs[je2].a = self.instrs.len() as i32;
                        self.instrs[je1].a = self.instrs.len() as i32;
                        Ok(if unified == VT::Fixed { VT::Fixed } else { VT::Int })
                    }
                    // sign(x): (x > 0) ? 1 : ((x < 0) ? -1 : 0)
                    "sign" => {
                        let unified = refs.expr_type(e, &env.locals, f)?;
                        let t = self.gen_expr(&args[0], env, f, refs)?;
                        self.convert(t, unified);
                        let tx = self.temp_local(env);
                        self.instrs.push(Instr::a(OP_ST_LOCAL, tx as i32));
                        self.instrs.push(Instr::a(OP_LD_LOCAL, tx as i32));
                        self.push_const(0);
                        if unified == VT::Fixed { self.instrs.push(Instr::new(OP_GT_F)); } else { self.instrs.push(Instr::new(OP_GT_I)); }
                        let jz1 = self.instrs.len();
                        self.instrs.push(Instr::a(OP_JZ, 0));
                        self.push_const(1);
                        let je1 = self.instrs.len();
                        self.instrs.push(Instr::a(OP_JMP, 0));
                        self.instrs[jz1].a = self.instrs.len() as i32;
                        self.instrs.push(Instr::a(OP_LD_LOCAL, tx as i32));
                        self.push_const(0);
                        if unified == VT::Fixed { self.instrs.push(Instr::new(OP_LT_F)); } else { self.instrs.push(Instr::new(OP_LT_I)); }
                        let jz2 = self.instrs.len();
                        self.instrs.push(Instr::a(OP_JZ, 0));
                        self.push_const(-1);
                        let je2 = self.instrs.len();
                        self.instrs.push(Instr::a(OP_JMP, 0));
                        self.instrs[jz2].a = self.instrs.len() as i32;
                        self.push_const(0);
                        self.instrs[je2].a = self.instrs.len() as i32;
                        self.instrs[je1].a = self.instrs.len() as i32;
                        Ok(unified)
                    }
                    // smoothstep(e0, e1, x): s = clamp((x-e0)/(e1-e0), 0, 1);
                    // out = s*s*(3 - 2*s) — the hermite ramp, C1 at both
                    // ends. Three temps, one div, the clamp pair, the poly.
                    "smoothstep" => {
                        let unified = refs.expr_type(e, &env.locals, f)?;
                        let mut ts = [0usize; 3];
                        for (i, a) in args.iter().enumerate() {
                            let t = self.gen_expr(a, env, f, refs)?;
                            self.convert(t, unified);
                            ts[i] = self.temp_local(env);
                            self.instrs.push(Instr::a(OP_ST_LOCAL, ts[i] as i32));
                        }
                        // d = e1 - e0 ; s0 = (x - e0) / d
                        self.instrs.push(Instr::a(OP_LD_LOCAL, ts[1] as i32));
                        self.instrs.push(Instr::a(OP_LD_LOCAL, ts[0] as i32));
                        self.instrs.push(Instr::new(OP_SUB_F));
                        let td = self.temp_local(env);
                        self.instrs.push(Instr::a(OP_ST_LOCAL, td as i32));
                        self.instrs.push(Instr::a(OP_LD_LOCAL, ts[2] as i32));
                        self.instrs.push(Instr::a(OP_LD_LOCAL, ts[0] as i32));
                        self.instrs.push(Instr::new(OP_SUB_F));
                        self.instrs.push(Instr::a(OP_LD_LOCAL, td as i32));
                        self.instrs.push(Instr::new(OP_DIV_F));
                        // clamp to [0, 1]
                        let ts0 = self.temp_local(env);
                        self.instrs.push(Instr::a(OP_ST_LOCAL, ts0 as i32));
                        self.instrs.push(Instr::a(OP_LD_LOCAL, ts0 as i32));
                        self.push_const(0);
                        self.instrs.push(Instr::new(OP_LT_F));
                        let jz1 = self.instrs.len();
                        self.instrs.push(Instr::a(OP_JZ, 0));
                        self.push_const(0);
                        let je1 = self.instrs.len();
                        self.instrs.push(Instr::a(OP_JMP, 0));
                        self.instrs[jz1].a = self.instrs.len() as i32;
                        self.instrs.push(Instr::a(OP_LD_LOCAL, ts0 as i32));
                        self.push_const(256); // 1.0
                        self.instrs.push(Instr::new(OP_GT_F));
                        let jz2 = self.instrs.len();
                        self.instrs.push(Instr::a(OP_JZ, 0));
                        self.push_const(256);
                        let je2 = self.instrs.len();
                        self.instrs.push(Instr::a(OP_JMP, 0));
                        self.instrs[jz2].a = self.instrs.len() as i32;
                        self.instrs.push(Instr::a(OP_LD_LOCAL, ts0 as i32));
                        self.instrs[je2].a = self.instrs.len() as i32;
                        self.instrs[je1].a = self.instrs.len() as i32;
                        // s = the clamped value; out = s*s*(3 - 2s)
                        let tss = self.temp_local(env);
                        self.instrs.push(Instr::a(OP_ST_LOCAL, tss as i32));
                        // s*s
                        self.instrs.push(Instr::a(OP_LD_LOCAL, tss as i32));
                        self.instrs.push(Instr::a(OP_LD_LOCAL, tss as i32));
                        self.instrs.push(Instr::new(OP_MUL_F));
                        // (3 - 2s)
                        self.instrs.push(Instr::a(OP_LD_LOCAL, tss as i32));
                        self.push_const(2);
                        self.instrs.push(Instr::new(OP_MUL_F));
                        self.push_const(3);
                        self.instrs.push(Instr::new(OP_SUB_F));
                        self.instrs.push(Instr::new(OP_MUL_F));
                        Ok(VT::Fixed)
                    }
                    // ---------------- Slice 2a: named input actions ----------------
                    "action_value" | "action_pressed" | "action_just_pressed" | "action_just_released" => {
                        let Expr::Atom(a) = &args[0] else { return Err("internal: action builtin atom".into()); };
                        let aname = self.ctx.atom_names.get(*a as usize).cloned().unwrap_or_default();
                        let map = refs.input_actions.as_ref()
                            .ok_or_else(|| format!("internal: action '{}' without an input map", aname))?;
                        let idx = map.action_index(&aname)
                            .ok_or_else(|| format!("internal: unknown action '{}'", aname))?;
                        let arr_name = match name.as_str() {
                            "action_value" => "__in_val",
                            "action_pressed" => "__in_down",
                            "action_just_pressed" => "__in_jp",
                            _ => "__in_jr",
                        };
                        let arr = *self.ctx.arr_index.get(&(GLOBAL_ENT, arr_name.to_string()))
                            .ok_or_else(|| format!("internal: hidden input array '{}' missing", arr_name))?;
                        self.push_const(idx as i32);
                        self.instrs.push(Instr::a(OP_LD_GARR, arr as i32));
                        Ok(if name == "action_value" { VT::Fixed } else { VT::Bool })
                    }
                    // ---------------- v17: input edge detection ----------------
                    "key_pressed" | "key_released" => {
                        if let Expr::Atom(a) = &args[0] {
                            let p = self.dom_pos(&self.ctx.keys, *a, "key")?;
                            self.instrs.push(Instr::ab(OP_KEY_EDGE, p as i32, if name == "key_pressed" { 0 } else { 1 }));
                            Ok(VT::Bool)
                        } else { Err("internal: key edge()".into()) }
                    }
                    // ---------------- v17: nearest-entity query ----------------
                    "dist_nearest" => {
                        self.gen_num_fixed(&args[0], env, f, refs)?;
                        self.gen_num_fixed(&args[1], env, f, refs)?;
                        let ent_name = match &args[2] {
                            Expr::Ident(n) => n.clone(),
                            _ => return Err("internal: dist_nearest entity".into()),
                        };
                        let ei = *self.eidx.get(&ent_name)
                            .ok_or_else(|| format!("unknown entity {}", ent_name))?;
                        let x_tf = self.tf_of(ei as u8, "x")? as u16;
                        let y_tf = self.tf_of(ei as u8, "y")? as u16;
                        self.instrs.push(Instr { op: OP_DIST_NEAR, a: ei as i32, b: 0, c: 0, extra: vec![x_tf, y_tf] });
                        Ok(VT::Fixed)
                    }
                    // ---------------- v17: USER-FN CALLS IN EXPRESSIONS ----------------
                    // `let d = helper(x);` — call, then fetch the threadlocal
                    // return register. Statement-form calls (`call helper(x);`)
                    // skip the fetch (the register is write-only from their
                    // perspective), so both forms share one convention.
                    other => {
                        let Some(&fi) = self.fidx.get(other) else {
                            return Err(format!("internal: unknown call {}", other));
                        };
                        let target = &self.ctx.fns[fi];
                        let mut arg_cells: i32 = 0;
                        for (i, (_, pvt)) in target.params.iter().enumerate() {
                            let vt = self.gen_expr(&args[i], env, f, refs)?;
                            self.convert(vt, *pvt);
                            arg_cells += if *pvt == VT::DD { 2 } else { 1 }; // F4: one cell per scalar
                        }
                        self.instrs.push(Instr::ab(OP_CALL_FN, fi as i32, arg_cells));
                        if target.ret == Some(VT::Vec4Fixed) {
                            // v23.7 VEC4FIXED RETURN: the callee parked a
                            // dummy in the ret register and wrote x,y,z,w
                            // into its __ret128 slot (cells k..k+4) — load
                            // all four NOW, ascending (x first), before any
                            // other call can overwrite them.
                            let k = self.vec4_ret_cell(fi)
                                .map_err(|_| format!("internal: vec4fixed fn '{}' has no __ret128 slot", other))?;
                            let arr = self.ret128_arr()
                                .ok_or_else(|| "internal: __ret128 array missing".to_string())?;
                            for lane in 0..4 {
                                self.push_const(k + lane);
                                self.instrs.push(Instr::a(OP_LD_GARR, arr as i32));
                            }
                            return Ok(VT::Vec4Fixed);
                        }
                        if target.ret == Some(VT::DD) {
                            self.instrs.push(Instr::new(OP_RET_GET_DD));
                        } else {
                            self.instrs.push(Instr::new(OP_RET_GET));
                        }
                        Ok(target.ret.ok_or_else(|| format!("internal: fn '{}' lost its return type", other))?)
                    }
                }
            }
        }
    }
}

fn env_set(env: &mut Env, name: &str, vt: VT) {
    if let Some(slot) = env.locals.iter_mut().find(|(n, _)| n == name) {
        slot.1 = vt;
    } else {
        env.locals.push((name.to_string(), vt));
    }
}


fn field_var_name(target: &Expr) -> String {
    if let Expr::Field(base, _) = target {
        if let Expr::Ident(v) = &**base { return v.clone(); }
    }
    String::new()
}


// ---------------- v23.1: compile-time constant folding ----------------
/// Fold a binary op over literal operands with the VM's EXACT semantics.
/// Returns a replacement literal expression, or None (emit as before).
pub fn fold_binary(op: &BinOp, a: &Expr, b: &Expr) -> Option<Expr> {
    use BinOp::*;
    // bool fast paths
    if let (Expr::BoolLit(x), Expr::BoolLit(y)) = (a, b) {
        return match op {
            LAnd => Some(Expr::BoolLit(*x && *y)),
            LOr => Some(Expr::BoolLit(*x || *y)),
            _ => None,
        };
    }
    // integer-domain literals: IntLit (raw u32/i32) or FixLit (Q24.8 cell).
    // A mixed int/fixed pair widens the int like the emitted I2F (x << 8).
    let as_i32 = |e: &Expr, fixed: bool| -> Option<i32> {
        match e {
            Expr::IntLit(v) => {
                let raw = *v as i32;
                Some(if fixed { raw.wrapping_shl(8) } else { raw })
            }
            Expr::FixLit(v) => {
                if fixed { None } else { Some(*v) } // fixed path uses raw cell
            }
            _ => None,
        }
    };
    let (fa, fb) = match (a, b) {
        (Expr::FixLit(_), Expr::FixLit(_)) => (true, true),
        (Expr::IntLit(_), Expr::IntLit(_)) => (false, false),
        (Expr::FixLit(_), Expr::IntLit(_)) => (true, true),
        (Expr::IntLit(_), Expr::FixLit(_)) => (true, true),
        _ => return None,
    };
    let x = as_i32(a, fa)?;
    let y = as_i32(b, fb)?;
    let both_fixed = fa && fb; // fixed-domain (raw cells are widened already)
    let out: i32 = match op {
        Add => x.wrapping_add(y),
        Sub => x.wrapping_sub(y),
        Mul => {
            if both_fixed {
                // VM mulF: i64 product, >> 8 truncating
                (((x as i64) * (y as i64)) >> 8) as i32
            } else {
                x.wrapping_mul(y)
            }
        }
        Div => {
            if y == 0 {
                return None; // runtime soft-lands 0 — keep the canonical path
            }
            if both_fixed {
                // VM divF: (x << 8) / b truncating (i64)
                (((x as i64) << 8).wrapping_div(y as i64)) as i32
            } else {
                x.wrapping_div(y)
            }
        }
        Mod => {
            if y == 0 {
                return None;
            }
            x.wrapping_rem(y)
        }
        And => x & y,
        Or => x | y,
        // v66.1: >>> on non-negative payloads == >> (see the binop note)
        UShr => ((x as u32) >> (y as u32 & 31)) as i32,
        Xor => x ^ y,
        Shl => x.wrapping_shl((y as u32) & 31),
        Shr => x.wrapping_shr((y as u32) & 31),
        Eq => return Some(Expr::BoolLit(x == y)),
        Ne => return Some(Expr::BoolLit(x != y)),
        Lt => return Some(Expr::BoolLit(x < y)),
        Gt => return Some(Expr::BoolLit(x > y)),
        Le => return Some(Expr::BoolLit(x <= y)),
        Ge => return Some(Expr::BoolLit(x >= y)),
        LAnd | LOr => return None,
    };
    // preserve the domain: fixed ops yield a fixed literal, ints an int
    if both_fixed {
        Some(Expr::FixLit(out))
    } else if matches!(op, Eq | Ne | Lt | Gt | Le | Ge) {
        Some(Expr::BoolLit(out != 0))
    } else {
        Some(Expr::IntLit(out as u32))
    }
}

// ============================================================================
// v23.2 — BYTECODE DEAD-CODE ELIMINATION
// ============================================================================
//
// The structured codegen emits each statement linearly, so code after a
// `return` inside a block is still emitted (the probe: `return; let dead =
// f(); x = 6;` produced six unreachable instructions). This pass sweeps each
// fn's [start, start+len) range for reachability from the entry, drops the
// unreachable tail, and re-lays the whole stream (later fns shift; the fn
// table is rewritten to match).
//
// Safety: jump operands are ABSOLUTE instruction indices at this stage (the
// S16-relative encoding happens at pack time in libyte.rs). Targets are
// intra-fn by construction; if any target escapes its fn range the pass
// bails and the stream stays untouched (DCE is an optimization, never a
// correctness risk). Determinism: the reachability sweep and the compaction
// order are both fixed — same input, same output bytes, always.

fn instr_succs(code: &Code, pc: usize, lo: usize, hi: usize, out: &mut Vec<usize>) {
    let ins = &code.instrs[pc];
    let (ka, kb, kc) = sig(ins.op);
    // unconditional ends: no fallthrough successor
    let terminal = ins.op == OP_JMP || ins.op == OP_RET || ins.op == OP_RET_V || ins.op == OP_RET_DD || ins.op == OP_THROW;
    if !terminal {
        out.push(pc + 1);
    }
    // S16-kind operands carry ABSOLUTE jump targets at codegen time
    for (k, v) in [(ka, ins.a), (kb, ins.b), (kc, ins.c)] {
        if k == OpK::S16 {
            let t = v as usize;
            if t >= lo && t < hi {
                out.push(t);
            }
        }
    }
}

/// Reachability DCE over the whole stream. Returns the number of
/// instructions removed (0 = nothing dead / pass bailed).
pub fn dce(code: &mut Code) -> usize {
    let total_before = code.instrs.len();
    let mut new_stream: Vec<Instr> = Vec::with_capacity(code.instrs.len());
    let mut new_fns: Vec<FnCode> = Vec::with_capacity(code.fns.len());
    // old absolute index -> new absolute index (populated per fn; targets
    // must stay intra-fn, verified below)

    for f in &code.fns {
        let lo = f.start as usize;
        let hi = lo + f.len as usize;
        // 1) reachability worklist from the fn entry
        let mut reach = vec![false; hi];
        let mut stack = vec![lo];
        reach[lo] = true;
        while let Some(pc) = stack.pop() {
            let mut succs = Vec::new();
            instr_succs(code, pc, lo, hi, &mut succs);
            for s in succs {
                if !reach[s] {
                    reach[s] = true;
                    stack.push(s);
                }
            }
        }
        // 2) compaction map: old (in-fn) index -> new ABSOLUTE stream index
        let mut map: Vec<i32> = vec![-1; hi];
        {
            let mut n = new_stream.len() as i32;
            for pc in lo..hi {
                if reach[pc] {
                    map[pc] = n;
                    n += 1;
                }
            }
        }
        // 3) safety: every S16 operand of a KEPT instr must target a KEPT
        //    instr inside this fn (intra-fn invariant)
        let mut ok = true;
        for pc in lo..hi {
            if !reach[pc] { continue; }
            let ins = &code.instrs[pc];
            let (ka, kb, kc) = sig(ins.op);
            for (k, v) in [(ka, ins.a), (kb, ins.b), (kc, ins.c)] {
                if k == OpK::S16 {
                    let t = v as usize;
                    if t < lo || t >= hi || map[t] < 0 {
                        ok = false;
                    }
                }
            }
        }
        let new_start = new_stream.len() as u32;
        if ok {
            for pc in lo..hi {
                if !reach[pc] { continue; }
                let mut ins = code.instrs[pc].clone();
                let (ka, kb, kc) = sig(ins.op);
                if ka == OpK::S16 { ins.a = map[ins.a as usize]; }
                if kb == OpK::S16 { ins.b = map[ins.b as usize]; }
                if kc == OpK::S16 { ins.c = map[ins.c as usize]; }
                new_stream.push(ins);
            }
        } else {
            // bail for this fn only: copy verbatim
            for pc in lo..hi {
                new_stream.push(code.instrs[pc].clone());
            }
        }
        let new_len = new_stream.len() as u32 - new_start;
        new_fns.push(FnCode {
            kind: f.kind, entity: f.entity, nparams: f.nparams, nlocals: f.nlocals,
            start: new_start, len: new_len,
        });
    }

    code.instrs = new_stream;
    code.fns = new_fns;
    total_before - code.instrs.len()
}

// ============================================================================
// Slice 3: SSA Module -> bytecode.  Consumes the VERIFIED lila_ssa::Module
// directly.  SSA registers live in the hidden global array `__ssa_regs`; the
// current frame base is saved in local slot 31 and the global `__ssa_fp` is
// the running stack pointer into that array.  Calls advance `__ssa_fp` by
// the callee's frame size and restore it to the saved base on return, so
// recursion and calls cannot clobber caller registers.
// ============================================================================
#[derive(Clone, Copy, PartialEq, Eq)]
enum SsaLoc { Local(u8), Array(u32) }

struct SsaGen<'a> {
    ctx: &'a Ctx,
    arr_regs: i32,
    tf_fp: i32,
    instrs: Vec<Instr>,
    pool: Vec<i32>,
    pool_map: HashMap<i32, u16>,
    locs: Vec<SsaLoc>,
}

impl<'a> SsaGen<'a> {
    fn push_const(&mut self, v: i32) {
        if (-128..=127).contains(&v) {
            self.instrs.push(Instr::a(OP_PUSH_S8, v));
        } else {
            let pi = if let Some(&i) = self.pool_map.get(&v) {
                i
            } else {
                let i = self.pool.len() as u16;
                self.pool.push(v);
                self.pool_map.insert(v, i);
                i
            };
            self.instrs.push(Instr::a(OP_PUSH_POOL, pi as i32));
        }
    }
    fn push_f32(&mut self, bits: u32) {
        self.push_const(bits as i32);
    }
    fn arr_addr(&mut self, r: u32) {
        self.instrs.push(Instr::a(OP_LD_LOCAL, 31));
        self.push_const(r as i32);
        self.instrs.push(Instr::new(OP_ADD_I));
    }
    fn loc_of(&self, r: u32) -> SsaLoc {
        self.locs.get(r as usize).copied().unwrap_or(SsaLoc::Array(r))
    }
    fn reg_load(&mut self, r: u32) {
        match self.loc_of(r) {
            SsaLoc::Local(slot) => { self.instrs.push(Instr::a(OP_LD_LOCAL, slot as i32)); }
            SsaLoc::Array(idx) => {
                self.arr_addr(idx);
                self.instrs.push(Instr::a(OP_LD_GARR, self.arr_regs));
            }
        }
    }
    fn reg_store_begin(&mut self, r: u32) {
        if let SsaLoc::Array(idx) = self.loc_of(r) {
            self.arr_addr(idx);
        }
    }
    fn reg_store_end(&mut self, r: u32) {
        match self.loc_of(r) {
            SsaLoc::Local(slot) => { self.instrs.push(Instr::a(OP_ST_LOCAL, slot as i32)); }
            SsaLoc::Array(_) => { self.instrs.push(Instr::a(OP_ST_GARR, self.arr_regs)); }
        }
    }
    fn emit_phi_edge(&mut self, blocks: &std::collections::HashMap<u32, &crate::lila_ssa::Block>,
                     from: u32, to: u32, phi_base: u32) -> Result<(), String> {
        let tb = blocks.get(&to).ok_or_else(|| format!("ssa codegen: missing block {}", to))?;
        let mut copies: Vec<(u32, Option<u32>)> = Vec::new();
        for inst in &tb.insts {
            if let crate::lila_ssa::InstKind::Phi { incoming } = &inst.kind {
                let mut src = None;
                for (pb, sr) in incoming {
                    if *pb == from { src = Some(*sr); break; }
                }
                let dst = inst.dst;
                match src {
                    Some(r) if self.loc_of(r) == self.loc_of(dst) => continue,
                    _ => copies.push((dst, src)),
                }
            } else {
                break;
            }
        }
        if copies.is_empty() { return Ok(()); }
        // Check whether any source location collides with a destination location.
        let mut conflict = false;
        for (_, src) in &copies {
            if let Some(sr) = src {
                let sl = self.loc_of(*sr);
                if copies.iter().any(|(d, _)| self.loc_of(*d) == sl) { conflict = true; break; }
            }
        }
        if !conflict {
            for (dst, src) in &copies {
                self.reg_store_begin(*dst);
                match src {
                    Some(r) => self.reg_load(*r),
                    None => { self.push_const(0); }
                }
                self.reg_store_end(*dst);
            }
            return Ok(());
        }
        // save sources into the frame's scratch area first (parallel copy)
        for (j, (_, src)) in copies.iter().enumerate() {
            self.arr_addr(phi_base + j as u32);
            match src {
                Some(r) => self.reg_load(*r),
                None => { self.push_const(0); }
            }
            self.instrs.push(Instr::a(OP_ST_GARR, self.arr_regs));
        }
        for (j, (dst, _)) in copies.iter().enumerate() {
            self.reg_store_begin(*dst);
            self.arr_addr(phi_base + j as u32);
            self.instrs.push(Instr::a(OP_LD_GARR, self.arr_regs));
            self.reg_store_end(*dst);
        }
        Ok(())
    }
}

fn lua_builtin_sel(name: &str) -> Option<(i32, i32)> {
    Some(match name {
        "lua_table_set_num" => (2, 0), "lua_table_set_str" => (2, 1),
        "lua_table_get_num" => (3, 0), "lua_table_get_str" => (3, 1),
        "lua_table_len" => (4, 0), "lua_table_count" => (5, 0),
        "lua_table_key_at" => (6, 0), "lua_table_val_at" => (7, 0),
        "lua_print_num" => (8, 0), "lua_print_bool" => (9, 0),
        "lua_print_str" => (10, 0), "lua_print_nl" => (11, 0),
        "lua_math_floor" => (12, 0), "lua_math_floor_div" => (13, 0),
        "lua_math_floor_mod" => (14, 0), "lua_math_pow" => (15, 0),
        "lua_math_sqrt" => (16, 0), "lua_math_sin" => (17, 0),
        "lua_math_cos" => (18, 0), "lua_math_abs" => (19, 0),
        "lua_math_min" => (20, 0), "lua_math_max" => (21, 0),
        "lua_math_ceil" => (22, 0),
        "lua_table_set_num_tag" => (23, 0), "lua_table_set_str_tag" => (23, 1),
        "lua_table_get_num_pay" => (24, 0), "lua_table_get_str_pay" => (24, 1),
        "lua_table_get_num_tag" => (25, 0), "lua_table_get_str_tag" => (25, 1),
        "lua_print_value" => (26, 0),
        "lua_raw" => (27, 0), "lua_to_num" => (28, 0), "lua_truthy" => (29, 0),
        "lua_check_table" => (30, 0), "lua_type" => (31, 0), "lua_str_cmp" => (32, 0),
        "lua_str_len" => (33, 0), "lua_val_eq" => (34, 0), "lua_len" => (35, 0),
        "lua_pad" => (36, 0),
        "lua_pcall" => (37, 0), "lua_xpcall" => (38, 0),
        "lua_reset" => (40, 0), "lua_ret_push" => (41, 0),
        "lua_res_get_pay" => (42, 0), "lua_res_get_tag" => (43, 0),
        "lua_check_table_long" => (44, 0), "lua_error_long" => (45, 0),
        "lua_call_non_function_long" => (47, 0),
        "lua_mt_regs" => (48, 0), "lua_mt_keys" => (49, 0),
        "lua_mt_setmeta" => (50, 0),
        "lua_mt_getmeta_tag" => (51, 0), "lua_mt_getmeta_pay" => (52, 0),
        "lua_mt_rawget_str_tag" => (53, 0), "lua_mt_rawget_str_pay" => (54, 0),
        "lua_mt_rawget_num_tag" => (55, 0), "lua_mt_rawget_num_pay" => (56, 0),
        "lua_mt_rawset_str" => (57, 0), "lua_mt_rawset_num" => (58, 0),
        "lua_mt_get_str_pay" => (59, 0), "lua_mt_get_str_tag" => (60, 0),
        "lua_mt_get_num_pay" => (61, 0), "lua_mt_get_num_tag" => (62, 0),
        "lua_mt_set_str" => (63, 0), "lua_mt_set_num" => (64, 0),
        "lua_mt_check_table" => (65, 0),
        "lua_coro_keys" => (67, 0), "lua_coro_create" => (68, 0),
        "lua_coro_resume" => (69, 0), "lua_coro_yield" => (70, 0),
        "lua_coro_arg_pay" => (71, 0), "lua_coro_arg_tag" => (72, 0),
        "lua_coro_status_pay" => (73, 0), "lua_coro_status_tag" => (74, 0),
        "lua_coro_isyieldable" => (75, 0), "lua_coro_close" => (76, 0),
        "lua_coro_wrap_call" => (77, 0), "lua_coro_pcall_wrap" => (78, 0),
        "lua_str_concat" => (79, 0), "lua_str_upper" => (80, 0),
        "lua_str_lower" => (81, 0), "lua_str_reverse" => (82, 0),
        "lua_str_rep" => (83, 0), "lua_str_sub" => (84, 0),
        "lua_str_byte" => (85, 0), "lua_str_char" => (86, 0),
        "lua_str_format" => (87, 0), "lua_tostring" => (88, 0),
        _ => return None,
    })
}

fn ssa_inst_uses(inst: &crate::lila_ssa::Inst, out: &mut Vec<u32>) {
    use crate::lila_ssa::InstKind;
    match &inst.kind {
        InstKind::F32Bin { lhs, rhs, .. } => { out.push(*lhs); out.push(*rhs); }
        InstKind::F32Fma { a, b, c } => { out.push(*a); out.push(*b); out.push(*c); }
        InstKind::CanonF32 { src } => out.push(*src),
        InstKind::IntBin { lhs, rhs, .. } => { out.push(*lhs); out.push(*rhs); }
        InstKind::Cmp { lhs, rhs, .. } => { out.push(*lhs); out.push(*rhs); }
        InstKind::BoolBin { lhs, rhs, .. } => { out.push(*lhs); out.push(*rhs); }
        InstKind::Cast { src } => out.push(*src),
        InstKind::GlobalStore { val, .. } => out.push(*val),
        InstKind::ArenaFree { handle } => out.push(*handle),
        InstKind::ArenaLoad { handle, .. } => out.push(*handle),
        InstKind::ArenaStore { handle, val, .. } => { out.push(*handle); out.push(*val); }
        InstKind::Call { args, .. } => for a in args { out.push(*a); },
        InstKind::Builtin { args, .. } => for a in args { out.push(*a); },
        InstKind::Native { args, .. } => for a in args { out.push(*a); },
        InstKind::Phi { incoming } => for (_, r) in incoming { out.push(*r); },
        _ => {}
    }
}

pub fn gen_ssa(ctx: &Ctx, module: &crate::lila_ssa::Module) -> Result<Code, String> {
    if module.functions.len() != ctx.fns.len() {
        return Err(format!("ssa codegen: module has {} fns, ctx has {}", module.functions.len(), ctx.fns.len()));
    }
    let arr_regs = ctx.arrays.iter().position(|a| a.ent == GLOBAL_ENT && a.name == "__ssa_regs")
        .ok_or_else(|| "ssa codegen: hidden global array __ssa_regs missing".to_string())? as i32;
    let tf_fp = ctx.typed_fields.iter().position(|t| {
        t.ent == GLOBAL_ENT && ctx.globals.get(t.field as usize).map(|g| g.name.as_str()) == Some("__ssa_fp")
    }).ok_or_else(|| "ssa codegen: hidden global __ssa_fp missing".to_string())? as i32;

    let mut g = SsaGen { ctx, arr_regs, tf_fp, instrs: Vec::new(), pool: Vec::new(), pool_map: HashMap::new(), locs: Vec::new() };
    let mut fns_meta = Vec::new();
    use crate::lila_ssa::{InstKind, Term, SsaTy, F32Op, IntOp, CmpOp, ConstVal};

    for (fi, f) in module.functions.iter().enumerate() {
        let start = g.instrs.len() as u32;
        if f.params.len() > 30 {
            return Err(format!("ssa codegen: fn '{}' has {} params (max 30)", f.name, f.params.len()));
        }
        let mut reg_ty: Vec<SsaTy> = vec![SsaTy::Void; 1];
        let mut reg_count = f.params.len() as u32;
        let mut max_phi = 0u32;
        for b in &f.blocks {
            let mut phis = 0u32;
            for inst in &b.insts {
                reg_count = reg_count.max(inst.dst + 1);
                if (inst.dst as usize) >= reg_ty.len() { reg_ty.resize(inst.dst as usize + 1, SsaTy::Void); }
                reg_ty[inst.dst as usize] = inst.ty;
                if matches!(inst.kind, InstKind::Phi { .. }) { phis += 1; }
            }
            max_phi = max_phi.max(phis);
            match &b.term {
                Term::CondBr { cond, .. } => reg_count = reg_count.max(*cond + 1),
                Term::Ret(Some(r)) => reg_count = reg_count.max(*r + 1),
                _ => {}
            }
        }
        for (i, p) in f.params.iter().enumerate() {
            if i >= reg_ty.len() { reg_ty.resize(i + 1, SsaTy::Void); }
            reg_ty[i] = p.ty;
        }
        let phi_base = reg_count;
        let frame_size = reg_count + max_phi.max(1) + 2;
        if frame_size > 15000 {
            return Err(format!("ssa codegen: fn '{}' frame {} exceeds register array", f.name, frame_size));
        }

        // Allocate up to 31-nparams VM local slots to SSA registers with
        // non-overlapping linear live intervals; spill the rest to __ssa_regs.
        let mut blocks: std::collections::HashMap<u32, &crate::lila_ssa::Block> = std::collections::HashMap::new();
        for b in &f.blocks { blocks.insert(b.id, b); }
        let mut def_pos: Vec<Option<u32>> = vec![None; reg_count as usize];
        let mut last_use: Vec<Option<u32>> = vec![None; reg_count as usize];
        let mut pos = 0u32;
        for (i, _) in f.params.iter().enumerate() {
            if i < def_pos.len() { def_pos[i] = Some(0); }
        }
        for b in &f.blocks {
            for inst in &b.insts {
                if matches!(inst.kind, InstKind::Phi { .. }) {
                    let di = inst.dst as usize;
                    if di < def_pos.len() && def_pos[di].map_or(true, |p| pos < p) { def_pos[di] = Some(pos); }
                    pos += 1;
                } else {
                    let mut uses: Vec<u32> = Vec::new();
                    ssa_inst_uses(inst, &mut uses);
                    for u in uses {
                        let ui = u as usize;
                        if ui < last_use.len() && last_use[ui].map_or(true, |p| pos > p) { last_use[ui] = Some(pos); }
                    }
                    let di = inst.dst as usize;
                    if di < def_pos.len() && def_pos[di].map_or(true, |p| pos < p) { def_pos[di] = Some(pos); }
                    pos += 1;
                }
            }
            match &b.term {
                Term::CondBr { cond, .. } => {
                    let ui = *cond as usize;
                    if ui < last_use.len() && last_use[ui].map_or(true, |p| pos > p) { last_use[ui] = Some(pos); }
                }
                Term::Ret(Some(r)) => {
                    let ui = *r as usize;
                    if ui < last_use.len() && last_use[ui].map_or(true, |p| pos > p) { last_use[ui] = Some(pos); }
                }
                _ => {}
            }
            let succs: Vec<u32> = match &b.term {
                Term::Br(t) => vec![*t],
                Term::CondBr { then_bb, else_bb, .. } => vec![*then_bb, *else_bb],
                _ => Vec::new(),
            };
            for succ in succs {
                if let Some(tb) = blocks.get(&succ) {
                    for inst in &tb.insts {
                        if let InstKind::Phi { incoming } = &inst.kind {
                            for (pb, sr) in incoming {
                                if *pb == b.id {
                                    let ui = *sr as usize;
                                    if ui < last_use.len() && last_use[ui].map_or(true, |p| pos > p) { last_use[ui] = Some(pos); }
                                }
                            }
                        } else { break; }
                    }
                }
            }
            pos += 1;
        }
        let nparams = f.params.len() as u32;
        let mut locs: Vec<SsaLoc> = vec![SsaLoc::Array(0); reg_count as usize];
        for r in 0..reg_count { locs[r as usize] = SsaLoc::Array(r); }
        for i in 0..f.params.len() {
            locs[i] = SsaLoc::Local(i as u8);
        }
        let mut order: Vec<(u32, u32, u32)> = Vec::new();
        for r in nparams..reg_count {
            let st = def_pos[r as usize].unwrap_or(0);
            let en = last_use[r as usize].unwrap_or(st).max(st);
            order.push((st, en, r));
        }
        order.sort_by_key(|x| (x.0, x.1, x.2));
        let max_local = 31u8;
        let mut busy_until: Vec<Option<u32>> = vec![None; 32];
        for s in 0..(nparams as usize) { busy_until[s] = Some(u32::MAX); }
        busy_until[31] = Some(u32::MAX);
        for (st, en, r) in order {
            let mut chosen: Option<u8> = None;
            let mut s = nparams as usize;
            while s < max_local as usize {
                if busy_until[s].map_or(true, |b| b < st) {
                    chosen = Some(s as u8);
                    busy_until[s] = Some(en);
                    break;
                }
                s += 1;
            }
            if let Some(slot) = chosen {
                locs[r as usize] = SsaLoc::Local(slot);
            }
        }
        g.locs = locs;

        // ---- prologue: base = __ssa_fp; __ssa_fp = base + frame_size ----
        // Parameters arrive in locals 0..n-1 and are mapped to those slots
        // directly, so no parameter copies are needed.
        g.instrs.push(Instr::a(OP_LD_GLBL, tf_fp));
        g.instrs.push(Instr::a(OP_ST_LOCAL, 31));
        g.instrs.push(Instr::a(OP_LD_LOCAL, 31));
        g.push_const(frame_size as i32);
        g.instrs.push(Instr::new(OP_ADD_I));
        g.instrs.push(Instr::a(OP_ST_GLBL, tf_fp));

        let mut block_start: std::collections::HashMap<u32, i32> = std::collections::HashMap::new();
        // patches: (instr index, target block id)
        let mut patches: Vec<(usize, u32)> = Vec::new();

        for b in &f.blocks {
            block_start.insert(b.id, g.instrs.len() as i32);
            for inst in &b.insts {
                if matches!(inst.kind, InstKind::Phi { .. }) { continue; }
                let dst_void = inst.ty == SsaTy::Void;
                match &inst.kind {
                    InstKind::Const(cv) => {
                        if dst_void { continue; }
                        g.reg_store_begin(inst.dst);
                        let raw: i32 = match cv {
                            ConstVal::F32(bits) => *bits as i32,
                            ConstVal::F64(bits) => *bits as i32,
                            ConstVal::I32(v) => *v,
                            ConstVal::U32(v) => *v as i32,
                            ConstVal::Bool(v) => if *v { 1 } else { 0 },
                            ConstVal::Handle(h) => *h as i32,
                            ConstVal::U64(v) => *v as i32,
                            ConstVal::Q32_32(v) => {
                                // Q32.32 values are only produced from fixed literals;
                                // the VM fixed bridge is Q24.8, so keep the low raw cell.
                                (*v >> 24) as i32
                            }
                        };
                        g.push_const(raw);
                        g.reg_store_end(inst.dst);
                    }
                    InstKind::F32Bin { op, lhs, rhs } => {
                        g.reg_store_begin(inst.dst);
                        g.reg_load(*lhs);
                        g.reg_load(*rhs);
                        let opin = match op {
                            F32Op::Add => OP_F32_ADD,
                            F32Op::Sub => OP_F32_SUB,
                            F32Op::Mul => OP_F32_MUL,
                            F32Op::Div => OP_F32_DIV,
                        };
                        g.instrs.push(Instr::new(opin));
                        g.reg_store_end(inst.dst);
                    }
                    InstKind::F32Fma { a, b, c } => {
                        g.reg_store_begin(inst.dst);
                        g.reg_load(*a); g.reg_load(*b); g.reg_load(*c);
                        g.instrs.push(Instr::new(OP_FMA_F32));
                        g.reg_store_end(inst.dst);
                    }
                    InstKind::CanonF32 { src } => {
                        g.reg_store_begin(inst.dst);
                        g.reg_load(*src);
                        g.reg_store_end(inst.dst);
                    }
                    InstKind::IntBin { op, lhs, rhs } => {
                        g.reg_store_begin(inst.dst);
                        g.reg_load(*lhs); g.reg_load(*rhs);
                        // Slice A7: Q32.32 SSA values land in the VM's Q24.8
                        // fixed cell (see ConstVal::Q32_32 above). Arithmetic
                        // must use the fixed opcodes, not raw integer ops.
                        let opin = if inst.ty == SsaTy::Q32_32 {
                            match op {
                                IntOp::Add => OP_ADD_F, IntOp::Sub => OP_SUB_F,
                                IntOp::Mul => OP_MUL_F, IntOp::Div => OP_DIV_F,
                                other => return Err(format!("ssa codegen: fixed Q32_32 does not support int op {:?}", other)),
                            }
                        } else {
                            match op {
                                IntOp::Add => OP_ADD_I, IntOp::Sub => OP_SUB_I, IntOp::Mul => OP_MUL_I,
                                IntOp::Div => OP_DIV_I, IntOp::Mod => OP_MOD_I, IntOp::And => OP_AND_I,
                                IntOp::Or => OP_OR_I, IntOp::Xor => OP_XOR_I, IntOp::Shl => OP_SHL,
                                IntOp::Shr => OP_SHR,
                            }
                        };
                        g.instrs.push(Instr::new(opin));
                        g.reg_store_end(inst.dst);
                    }
                    InstKind::Cmp { op, lhs, rhs } => {
                        g.reg_store_begin(inst.dst);
                        g.reg_load(*lhs); g.reg_load(*rhs);
                        let lt = reg_ty.get(*lhs as usize).copied().unwrap_or(SsaTy::F32);
                        let is_f32 = lt == SsaTy::F32;
                        let is_fix = lt == SsaTy::Q32_32;
                        let opin = if is_fix {
                            match op {
                                CmpOp::Eq => OP_EQ_F, CmpOp::Ne => OP_NE_F,
                                CmpOp::Lt => OP_LT_F, CmpOp::Gt => OP_GT_F,
                                CmpOp::Le => OP_LE_F, CmpOp::Ge => OP_GE_F,
                            }
                        } else {
                            match (is_f32, op) {
                                (true, CmpOp::Eq) => OP_F32_EQ, (true, CmpOp::Ne) => OP_F32_NE,
                                (true, CmpOp::Lt) => OP_F32_LT, (true, CmpOp::Gt) => OP_F32_GT,
                                (true, CmpOp::Le) => OP_F32_LE, (true, CmpOp::Ge) => OP_F32_GE,
                                (false, CmpOp::Eq) => OP_EQ_I, (false, CmpOp::Ne) => OP_NE_I,
                                (false, CmpOp::Lt) => OP_LT_I, (false, CmpOp::Gt) => OP_GT_I,
                                (false, CmpOp::Le) => OP_LE_I, (false, CmpOp::Ge) => OP_GE_I,
                            }
                        };
                        g.instrs.push(Instr::new(opin));
                        g.reg_store_end(inst.dst);
                    }
                    InstKind::BoolBin { op, lhs, rhs } => {
                        g.reg_store_begin(inst.dst);
                        g.reg_load(*lhs); g.reg_load(*rhs);
                        match op {
                            crate::lila_ssa::BoolOp::And => g.instrs.push(Instr::new(OP_AND_B)),
                            crate::lila_ssa::BoolOp::Or => g.instrs.push(Instr::new(OP_OR_B)),
                            crate::lila_ssa::BoolOp::Xor => g.instrs.push(Instr::new(OP_NE_I)),
                        }
                        g.reg_store_end(inst.dst);
                    }
                    InstKind::Cast { src } => {
                        g.reg_store_begin(inst.dst);
                        g.reg_load(*src);
                        let st = reg_ty.get(*src as usize).copied().unwrap_or(SsaTy::F32);
                        let opin = match (st, inst.ty) {
                            (SsaTy::F32, SsaTy::I32 | SsaTy::U32) => Some(OP_F322I),
                            (SsaTy::I32 | SsaTy::U32, SsaTy::F32) => Some(OP_I2F32),
                            (SsaTy::Q32_32, SsaTy::F32) => Some(OP_FIX2F32),
                            (SsaTy::F32, SsaTy::Q32_32) => Some(OP_F322FIX),
                            _ => None,
                        };
                        if let Some(op) = opin { g.instrs.push(Instr::new(op)); }
                        g.reg_store_end(inst.dst);
                    }
                    InstKind::GlobalLoad { tf } => {
                        g.reg_store_begin(inst.dst);
                        g.instrs.push(Instr::a(OP_LD_GLBL, *tf as i32));
                        g.reg_store_end(inst.dst);
                    }
                    InstKind::GlobalStore { tf, val } => {
                        g.reg_load(*val);
                        g.instrs.push(Instr::a(OP_ST_GLBL, *tf as i32));
                    }
                    InstKind::Call { fn_idx, args } => {
                        if !dst_void { g.reg_store_begin(inst.dst); }
                        for a in args { g.reg_load(*a); }
                        g.instrs.push(Instr::ab(OP_CALL_FN, *fn_idx as i32, args.len() as i32));
                        if !dst_void {
                            g.instrs.push(Instr::new(OP_RET_GET));
                            g.reg_store_end(inst.dst);
                        }
                    }
                    InstKind::ArenaAlloc { bytes } => {
                        if !dst_void { g.reg_store_begin(inst.dst); }
                        g.push_const(*bytes as i32);
                        g.instrs.push(Instr::ab(OP_LUA_OP, 0, 0));
                        if !dst_void { g.reg_store_end(inst.dst); }
                    }
                    InstKind::ArenaFree { handle } => {
                        g.reg_load(*handle);
                        g.instrs.push(Instr::ab(OP_LUA_OP, 1, 0));
                    }
                    InstKind::Builtin { name, args } => {
                        if name == "lua_mt_regs" {
                            if !dst_void { g.reg_store_begin(inst.dst); }
                            g.push_const(g.arr_regs);
                            g.instrs.push(Instr::ab(OP_LUA_OP, 48, 0));
                            if !dst_void { g.reg_store_end(inst.dst); }
                            continue;
                        }
                        if name == "lua_coro_regs" {
                            if !dst_void { g.reg_store_begin(inst.dst); }
                            g.push_const(g.arr_regs);
                            g.push_const(g.tf_fp);
                            g.instrs.push(Instr::ab(OP_LUA_OP, 66, 0));
                            if !dst_void { g.reg_store_end(inst.dst); }
                            continue;
                        }
                        if let Some(rest) = name.strip_prefix("lua_pad_") {
                            if !dst_void { g.reg_store_begin(inst.dst); }
                            for a in args { g.reg_load(*a); }
                            let n: usize = rest.parse().unwrap_or(0);
                            for _ in 0..n { g.instrs.push(Instr::ab(OP_LUA_OP, 36, 0)); }
                            if !dst_void { g.reg_store_end(inst.dst); }
                            continue;
                        }
                        let pos_sel = if let Some(rest) = name.strip_prefix("lua_check_table_pos_") {
                            Some((30, rest))
                        } else if let Some(rest) = name.strip_prefix("lua_error_pos_") {
                            Some((39, rest))
                        } else if let Some(rest) = name.strip_prefix("lua_call_non_function_pos_") {
                            Some((46, rest))
                        } else { None };
                        if let Some((sel, rest)) = pos_sel {
                            let mut it = rest.split('_');
                            let l: i32 = it.next().and_then(|s| s.parse().ok()).unwrap_or(0);
                            let c: i32 = it.next().and_then(|s| s.parse().ok()).unwrap_or(0);
                            if !dst_void { g.reg_store_begin(inst.dst); }
                            for a in args { g.reg_load(*a); }
                            g.instrs.push(Instr::abc(OP_LUA_OP, sel, l, c));
                            if !dst_void { g.reg_store_end(inst.dst); }
                            continue;
                        }
                        if let Some((sel, imm)) = lua_builtin_sel(name) {
                            if !dst_void { g.reg_store_begin(inst.dst); }
                            for a in args { g.reg_load(*a); }
                            g.instrs.push(Instr::ab(OP_LUA_OP, sel, imm));
                            if !dst_void { g.reg_store_end(inst.dst); }
                            continue;
                        }
                        // F2: f32 F2 transcendentals + F1 basic ops in SSA
                        // module functions. Lower to the same OP_MATH_EXT
                        // sub-opcode the stack path uses; args are already
                        // in source order.
                        let (op, imm): (u16, i32) = match name.as_str() {
                            "fsqrt" | "sqrt" => (OP_F32_SQRT, 0),
                            "fma" if args.len() == 3 => (OP_FMA_F32, 0),
                            "fsin" | "f32_sin" => (OP_MATH_EXT, MATH_F32_SIN),
                            "fcos" | "f32_cos" => (OP_MATH_EXT, MATH_F32_COS),
                            "ftan" => (OP_MATH_EXT, MATH_F32_TAN),
                            "fasin" => (OP_MATH_EXT, MATH_F32_ASIN),
                            "facos" => (OP_MATH_EXT, MATH_F32_ACOS),
                            "fatan2" if args.len() == 2 => (OP_MATH_EXT, MATH_F32_ATAN2),
                            "fexp" => (OP_MATH_EXT, MATH_F32_EXP),
                            "fexp2" => (OP_MATH_EXT, MATH_F32_EXP2),
                            "flog" => (OP_MATH_EXT, MATH_F32_LOG),
                            "flog2" => (OP_MATH_EXT, MATH_F32_LOG2),
                            "fpow" if args.len() == 2 => (OP_MATH_EXT, MATH_F32_POW),
                            "fsinh" => (OP_MATH_EXT, MATH_F32_SINH),
                            "fcosh" => (OP_MATH_EXT, MATH_F32_COSH),
                            "ftanh" => (OP_MATH_EXT, MATH_F32_TANH),
                            "fhypot" if args.len() == 2 => (OP_MATH_EXT, MATH_F32_HYPOT),
                            "fcbrt" => (OP_MATH_EXT, MATH_F32_CBRT),
                            "ffmod" if args.len() == 2 => (OP_MATH_EXT, MATH_F32_FMOD),
                            "fabs" => (OP_MATH_EXT, MATH_F32_ABS),
                            "ffloor" => (OP_MATH_EXT, MATH_F32_FLOOR),
                            "fceil" => (OP_MATH_EXT, MATH_F32_CEIL),
                            "ftrunc" => (OP_MATH_EXT, MATH_F32_TRUNC),
                            "fround" => (OP_MATH_EXT, MATH_F32_ROUND),
                            "fmin" if args.len() == 2 => (OP_MATH_EXT, MATH_F32_MIN),
                            "fmax" if args.len() == 2 => (OP_MATH_EXT, MATH_F32_MAX),
                            _ => return Err(format!("ssa codegen: builtin '{}' not lowered for module fn '{}'", name, f.name)),
                        };
                        if !dst_void { g.reg_store_begin(inst.dst); }
                        for a in args { g.reg_load(*a); }
                        if imm == 0 { g.instrs.push(Instr::new(op)); } else { g.instrs.push(Instr::a(op, imm)); }
                        if !dst_void { g.reg_store_end(inst.dst); }
                    }
                    InstKind::Native { op, refs, args } => {
                        if op == "jsrt" || op == "dom_js" {
                            let st_id = g.ctx.arrays.iter().position(|a| a.ent == GLOBAL_ENT && a.name == "__dom_ro")
                                .ok_or_else(|| "ssa codegen: hidden __dom_ro array missing".to_string())? as i32;
                            if !dst_void { g.reg_store_begin(inst.dst); }
                            for a in args { g.reg_load(*a); }
                            g.instrs.push(Instr::abc(OP_DOM_OP, 65, st_id, 0));
                            if dst_void {
                                g.instrs.push(Instr::new(OP_DROP));
                            } else {
                                g.reg_store_end(inst.dst);
                            }
                            continue;
                        }
                        if op.starts_with("host_") {
                            let sig = crate::host_surface::lookup(op)
                                .ok_or_else(|| format!("ssa codegen: unknown host intrinsic '{}' for fn '{}'", op, f.name))?;
                            if !refs.is_empty() || args.len() != sig.params.len() {
                                return Err(format!("ssa codegen: host intrinsic '{}' arity mismatch for fn '{}'", op, f.name));
                            }
                            let st_id = g.ctx.arrays.iter().position(|a| a.ent == GLOBAL_ENT && a.name == "__dom_ro")
                                .ok_or_else(|| "ssa codegen: hidden __dom_ro array missing".to_string())? as i32;
                            if !dst_void { g.reg_store_begin(inst.dst); }
                            let mut pushed = 0usize;
                            // dom_js.exec reads the opcode (and math sub-op) as f32 bits.
                            g.push_const((sig.op as f32).to_bits() as i32);
                            pushed += 1;
                            if sig.op == 39 { g.push_const((sig.sub as f32).to_bits() as i32); pushed += 1; }
                            for a in args { g.reg_load(*a); pushed += 1; }
                            while pushed < 6 { g.push_const(0); pushed += 1; }
                            g.instrs.push(Instr::abc(OP_DOM_OP, 65, st_id, 0));
                            if dst_void {
                                g.instrs.push(Instr::new(OP_DROP));
                            } else {
                                g.reg_store_end(inst.dst);
                            }
                            continue;
                        }
                        // Scalar typed dom_* intrinsics emitted by the JS host lowering.
                        if let Some((sel, rk)) = match op.as_str() {
                            "dom_create_shader" => Some((0i32, 1u8)),
                            "dom_shader_source" => Some((1, 0)),
                            "dom_compile_shader" => Some((2, 0)),
                            "dom_create_program" => Some((3, 1)),
                            "dom_attach_shader" => Some((4, 0)),
                            "dom_link_program" => Some((5, 0)),
                            "dom_use_program" => Some((6, 0)),
                            "dom_get_attrib_location" => Some((7, 1)),
                            "dom_get_uniform_location" => Some((8, 1)),
                            "dom_enable_vertex_attrib_array" => Some((9, 0)),
                            "dom_vertex_attrib_pointer" => Some((10, 0)),
                            "dom_uniform3f" => Some((12, 0)),
                            "dom_uniform1f" => Some((14, 0)),
                            "dom_clear_color" => Some((16, 0)),
                            "dom_clear" => Some((17, 0)),
                            "dom_viewport" => Some((19, 0)),
                            "dom_draw_elements" => Some((20, 0)),
                            "dom_create_buffer" => Some((22, 1)),
                            "dom_bind_buffer" => Some((23, 0)),
                            _ => None,
                        } {
                            let st_id = g.ctx.arrays.iter().position(|a| a.ent == GLOBAL_ENT && a.name == "__dom_state")
                                .ok_or_else(|| "ssa codegen: hidden __dom_state array missing".to_string())? as i32;
                            if !dst_void && rk != 0 { g.reg_store_begin(inst.dst); }
                            for a in args { g.reg_load(*a); }
                            g.instrs.push(Instr::abc(OP_DOM_OP, sel, st_id, 0));
                            if !dst_void && rk != 0 { g.reg_store_end(inst.dst); }
                            continue;
                        }
                        match op.as_str() {
                            "arr_load" if refs.len() == 1 && args.len() == 1 => {
                                if !dst_void { g.reg_store_begin(inst.dst); }
                                g.reg_load(args[0]);
                                g.instrs.push(Instr::a(OP_LD_GARR, refs[0] as i32));
                                if !dst_void { g.reg_store_end(inst.dst); }
                            }
                            "arr_store" if refs.len() == 1 && args.len() == 2 => {
                                g.reg_load(args[0]);
                                g.reg_load(args[1]);
                                g.instrs.push(Instr::a(OP_ST_GARR, refs[0] as i32));
                            }
                            _ => return Err(format!("ssa codegen: native '{}' not lowered for module fn '{}'", op, f.name)),
                        }
                    }
                    other => return Err(format!("ssa codegen: instruction {:?} not lowered for module fn '{}'", other, f.name)),
                }
            }
            match &b.term {
                Term::Br(t) => {
                    g.emit_phi_edge(&blocks, b.id, *t, phi_base)?;
                    let ji = g.instrs.len();
                    g.instrs.push(Instr::a(OP_JMP, 0));
                    patches.push((ji, *t));
                }
                Term::CondBr { cond, then_bb, else_bb } => {
                    g.reg_load(*cond);
                    let jz = g.instrs.len();
                    g.instrs.push(Instr::a(OP_JZ, 0));
                    g.emit_phi_edge(&blocks, b.id, *then_bb, phi_base)?;
                    let jt = g.instrs.len();
                    g.instrs.push(Instr::a(OP_JMP, 0));
                    patches.push((jt, *then_bb));
                    let else_entry = g.instrs.len() as i32;
                    g.instrs[jz].a = else_entry;
                    g.emit_phi_edge(&blocks, b.id, *else_bb, phi_base)?;
                    let je = g.instrs.len();
                    g.instrs.push(Instr::a(OP_JMP, 0));
                    patches.push((je, *else_bb));
                }
                Term::Ret(opt) => {
                    if let Some(r) = opt {
                        g.reg_load(*r);
                        g.instrs.push(Instr::a(OP_LD_LOCAL, 31));
                        g.instrs.push(Instr::a(OP_ST_GLBL, tf_fp));
                        g.instrs.push(Instr::new(OP_RET_V));
                    } else {
                        g.instrs.push(Instr::a(OP_LD_LOCAL, 31));
                        g.instrs.push(Instr::a(OP_ST_GLBL, tf_fp));
                        g.instrs.push(Instr::new(OP_RET));
                    }
                }
            }
        }
        // resolve intra-fn block jumps (absolute indices; libyte makes them relative)
        for (idx, target) in patches {
            let tgt = *block_start.get(&target)
                .ok_or_else(|| format!("ssa codegen: fn '{}' jump to missing block {}", f.name, target))?;
            g.instrs[idx].a = tgt;
        }
        fns_meta.push(FnCode {
            kind: ctx.fns[fi].kind,
            entity: ctx.fns[fi].entity.map(|e| e as u8).unwrap_or(0xFF),
            nparams: f.params.len() as u8,
            nlocals: 32,
            start,
            len: (g.instrs.len() as u32) - start,
        });
    }
    let mut code = Code { instrs: g.instrs, pool: g.pool, fns: fns_meta };
    dce(&mut code);
    Ok(code)
}
