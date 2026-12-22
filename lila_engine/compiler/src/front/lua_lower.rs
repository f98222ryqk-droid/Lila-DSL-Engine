//! Lua -> LILA-SSA lowering (child module of `front::lua`).

use super::*;
use crate::front::lua_lex::lerr;
use crate::lila_ssa::*;

pub struct LuaOutput {
    pub module: Module,
    pub texts: Vec<String>,
    pub globals: Vec<(String, LTy)>,
}

/// Build the synthetic LILA source that matches the prebuilt module's
/// function/global/text tables. It is only a carrier for the pipeline: the
/// module itself is what executes; bodies here are empty.
pub fn synthetic_source(out: &LuaOutput) -> String {
    let mut s = String::new();
    s.push_str("game { title: \"LUA\" width: 96 height: 64 wrap: false }\n");
    let has_handle = out.globals.iter().any(|(_, t)| *t == LTy::Table)
        || out.module.functions.iter().any(|f| f.params.iter().any(|p| p.ty == SsaTy::Handle));
    if has_handle { s.push_str("entity LuaTbl {}\n"); }
    s.push_str("global {\n  arr u32[16384] __ssa_regs;\n  __ssa_fp: u16 = 0\n");
    for (i, (name, ty)) in out.globals.iter().enumerate() {
        let _ = i;
        match ty {
            LTy::Num => s.push_str(&format!("  {}: f32 = 0.0\n", name)),
            LTy::Bool => s.push_str(&format!("  {}: bool = false\n", name)),
            LTy::Table => s.push_str(&format!("  {}: LuaTbl = 0\n", name)),
            _ => {}
        }
    }
    s.push_str("}\n");
    if !out.texts.is_empty() {
        s.push_str("text {");
        for (i, t) in out.texts.iter().enumerate() {
            if i > 0 { s.push(','); }
            let esc = t.replace('\\', "\\\\").replace('"', "\\\"");
            s.push_str(&format!(" #t{}: \"{}\"", i, esc));
        }
        s.push_str(" }\n");
    }
    for f in &out.module.functions {
        s.push_str(&format!("fn {}(", f.name));
        for (i, p) in f.params.iter().enumerate() {
            if i > 0 { s.push_str(", "); }
            let lt = match p.ty {
                SsaTy::F32 => "f32",
                SsaTy::Bool => "bool",
                SsaTy::Handle => "LuaTbl",
                SsaTy::I32 => "s16",
                SsaTy::U32 => "u16",
                _ => "f32",
            };
            s.push_str(&format!("{}: {}", p.name, lt));
        }
        s.push_str(") { }\n");
    }
    s
}

#[derive(Clone, Debug)]
enum Val {
    Void,
    Str(String),
    Closure(usize, Vec<Val>),
    Reg(u32, LTy),
}

#[derive(Clone)]
struct Plan {
    id: usize,
    name: String,
    params: Vec<(String, SsaTy)>,
    own_params: Vec<LTy>,
    caps: Vec<(String, LTy)>,
    ret_ssa: SsaTy,
    ret_lt: LTy,
    body: Vec<LStmt>,
}

struct Lowerer {
    types: Types,
    defs: HashMap<usize, FuncDef>,
    globals: HashMap<String, (u32, LTy)>,
    tf_types: Vec<SsaTy>,
    funcs_by_name: HashMap<String, usize>,
    func_index: HashMap<usize, usize>,
    plans: Vec<Plan>,
    function_names: Vec<String>,
    texts: Vec<String>,
    text_index: HashMap<String, u32>,
    key_index: HashMap<String, u32>,
    next_key: u32,
    pin: f32,
}

fn ssaty(t: &LTy, pos: Pos) -> Result<SsaTy, String> {
    match t {
        LTy::Num => Ok(SsaTy::F32),
        LTy::Bool => Ok(SsaTy::Bool),
        LTy::Table => Ok(SsaTy::Handle),
        _ => Err(lerr("TYPE", pos.line, pos.col, format!("value of type {} cannot be a LILA-SSA register", t.name()))),
    }
}

impl Lowerer {
    fn intern_text(&mut self, s: &str, pos: Pos) -> Result<u32, String> {
        if let Some(i) = self.text_index.get(s) { return Ok(*i); }
        if s.len() > 62 {
            return Err(lerr("TEXT_TOO_LONG", pos.line, pos.col, "printed string exceeds 62 bytes"));
        }
        if self.texts.len() >= 64 {
            return Err(lerr("TEXT_LIMIT", pos.line, pos.col, "more than 64 distinct printed strings"));
        }
        let i = self.texts.len() as u32;
        self.texts.push(s.to_string());
        self.text_index.insert(s.to_string(), i);
        Ok(i)
    }
    fn intern_key(&mut self, s: &str) -> u32 {
        if let Some(i) = self.key_index.get(s) { return *i; }
        let i = self.next_key;
        self.next_key += 1;
        self.key_index.insert(s.to_string(), i);
        i
    }
}

pub fn compile_lua(src: &str) -> Result<LuaOutput, String> {
    let prog = parse(src)?;
    let types = infer(&prog)?;
    let mut l = Lowerer {
        types,
        defs: HashMap::new(),
        globals: HashMap::new(),
        tf_types: vec![SsaTy::U32],
        funcs_by_name: HashMap::new(),
        func_index: HashMap::new(),
        plans: Vec::new(),
        function_names: Vec::new(),
        texts: Vec::new(),
        text_index: HashMap::new(),
        key_index: HashMap::new(),
        next_key: 0,
        pin: std::f32::consts::PI,
    };
    for f in &prog.funcs {
        l.defs.insert(f.id, f.clone());
        if let Some(n) = &f.name {
            l.funcs_by_name.insert(n.clone(), f.id);
        }
    }
    // Globals: sorted names for deterministic tf layout.
    let mut gnames: Vec<String> = l.types.globals.keys().cloned().collect();
    gnames.sort();
    for n in gnames {
        let ty = l.types.globals.get(&n).cloned().unwrap_or(LTy::Num);
        if !ty.is_runtime() {
            return Err(format!("E_LUA_UNSUPPORTED_GLOBAL: global '{}' has compile-time type {}", n, ty.name()));
        }
        let tf = l.tf_types.len() as u32;
        l.tf_types.push(ssaty(&ty, Pos { line: 1, col: 1 })?);
        l.globals.insert(n, (tf, ty));
    }

    let init_id = l.funcs_by_name.get("init").cloned();
    let update_id = l.funcs_by_name.get("update").cloned();
    let mut init_body = prog.main.clone();
    if let Some(id) = init_id {
        if let Some(d) = l.defs.get(&id) { init_body.extend(d.body.clone()); }
    }
    l.plans.push(Plan { id: usize::MAX, name: "init".into(), params: vec![], own_params: vec![], caps: vec![], ret_ssa: SsaTy::Void, ret_lt: LTy::Void, body: init_body });
    let update_body = update_id.and_then(|id| l.defs.get(&id).map(|d| d.body.clone())).unwrap_or_default();
    l.plans.push(Plan { id: usize::MAX - 1, name: "update".into(), params: vec![], own_params: vec![], caps: vec![], ret_ssa: SsaTy::Void, ret_lt: LTy::Void, body: update_body });
    if let Some(id) = init_id { l.func_index.insert(id, 0); }
    if let Some(id) = update_id { l.func_index.insert(id, 1); }

    // Top-level helper functions, in source order.
    for f in &prog.funcs {
        if let Some(n) = &f.name {
            if n == "init" || n == "update" { continue; }
            let plan = l.make_plan(f, false)?;
            let idx = l.plans.len();
            l.plans.push(plan);
            l.func_index.insert(f.id, idx);
        }
    }
    // Closures / local functions in id order.
    for f in &prog.funcs {
        if f.name.is_none() {
            let plan = l.make_plan(f, true)?;
            let idx = l.plans.len();
            l.plans.push(plan);
            l.func_index.insert(f.id, idx);
        }
    }
    let mut functions = Vec::new();
    let plans = l.plans.clone();
    for p in &plans {
        let f = l.lower_plan(p)?;
        functions.push(f);
    }
    let module = Module {
        version: SSA_VERSION,
        entity_count: 0,
        tf_types: l.tf_types.clone(),
        drawq_count: 0,
        functions,
    };
    verify_to_string(&module)?;
    let mut gv: Vec<(u32, String, LTy)> = l.globals.iter().map(|(n, (tf, t))| (*tf, n.clone(), t.clone())).collect();
    gv.sort_by_key(|(tf, _, _)| *tf);
    let globals: Vec<(String, LTy)> = gv.into_iter().map(|(_, n, t)| (n, t)).collect();
    Ok(LuaOutput { module, texts: l.texts.clone(), globals })
}

impl Lowerer {
    fn make_plan(&mut self, f: &FuncDef, closure: bool) -> Result<Plan, String> {
        let name = f.name.clone().unwrap_or_else(|| format!("closure_{}", f.id));
        let ptys = self.types.params.get(&f.id).cloned().unwrap_or_default();
        let mut params = Vec::new();
        let mut own_params = Vec::new();
        for (i, pn) in f.params.iter().enumerate() {
            let ty = ptys.get(i).cloned().unwrap_or(LTy::Num);
            if !ty.is_runtime() {
                return Err(lerr("TYPE", f.pos.line, f.pos.col, format!("parameter '{}' has unsupported type {}", pn, ty.name())));
            }
            own_params.push(ty.clone());
            params.push((pn.clone(), ssaty(&ty, f.pos)?));
        }
        let mut caps = Vec::new();
        if closure {
            let cps = self.types.caps.get(&f.id).cloned().unwrap_or_default();
            for (cn, cty) in cps {
                let cty = if cty == LTy::Unknown { LTy::Num } else { cty };
                if !cty.is_runtime() {
                    return Err(lerr("UNSUPPORTED_UPVALUE", f.pos.line, f.pos.col, format!("captured '{}' has unsupported type {}", cn, cty.name())));
                }
                caps.push((cn.clone(), cty.clone()));
                params.push((cn, ssaty(&cty, f.pos)?));
            }
        }
        let ret_lt = self.types.rets.get(&f.id).cloned().unwrap_or(LTy::Void);
        let ret_ssa = if ret_lt == LTy::Void || ret_lt == LTy::Unknown { SsaTy::Void } else { ssaty(&ret_lt, f.pos)? };
        Ok(Plan { id: f.id, name, params, own_params, caps, ret_ssa, ret_lt, body: f.body.clone() })
    }
}

struct Builder {
    blocks: Vec<Block>,
    cur: Option<u32>,
    next_reg: u32,
}

impl Builder {
    fn new(first_reg: u32) -> Builder {
        Builder { blocks: Vec::new(), cur: None, next_reg: first_reg }
    }
    fn new_block(&mut self) -> u32 {
        let id = self.blocks.len() as u32;
        self.blocks.push(Block { id, insts: Vec::new(), term: Term::Br(0) });
        id
    }
    fn switch(&mut self, id: u32) { self.cur = Some(id); }
    fn emit(&mut self, ty: SsaTy, kind: InstKind) -> Result<Reg, String> {
        let Some(cur) = self.cur else { return Err("E_LUA_LOWER: instruction emitted after terminator".into()); };
        if self.next_reg > 65000 { return Err("E_LUA_LOWER: LILA-SSA register bound exceeded".into()); }
        let dst = self.next_reg;
        self.next_reg += 1;
        self.blocks[cur as usize].insts.push(Inst { dst, ty, kind });
        Ok(dst)
    }
    fn term(&mut self, t: Term) -> Result<(), String> {
        let Some(cur) = self.cur else { return Err("E_LUA_LOWER: double terminator".into()); };
        self.blocks[cur as usize].term = t;
        self.cur = None;
        Ok(())
    }
    fn cur_block(&self) -> Option<u32> { self.cur }
    fn patch_phi(&mut self, block: u32, dst: Reg, pred: u32, reg: Reg) -> Result<(), String> {
        for inst in &mut self.blocks[block as usize].insts {
            if inst.dst == dst {
                if let InstKind::Phi { incoming } = &mut inst.kind {
                    incoming.push((pred, reg));
                    return Ok(());
                }
            }
        }
        Err("E_LUA_LOWER: phi to patch not found".into())
    }
}

fn assigned_names(stmts: &[LStmt]) -> Vec<String> {
    let mut set = std::collections::BTreeSet::new();
    fn walk(stmts: &[LStmt], set: &mut std::collections::BTreeSet<String>) {
        for s in stmts {
            match s {
                LStmt::Assign(ts, _) => for t in ts { if let LExpr::Ident(n) = &t.k { set.insert(n.clone()); } },
                LStmt::If(arms, eb) => {
                    for (_, b) in arms { walk(b, set); }
                    walk(eb, set);
                }
                LStmt::While(_, b) => walk(b, set),
                LStmt::Repeat(b, _) => walk(b, set),
                LStmt::ForNum(_, _, _, _, b) => walk(b, set),
                LStmt::ForGen(_, _, b) => walk(b, set),
                LStmt::Do(b) => walk(b, set),
                _ => {}
            }
        }
    }
    walk(stmts, &mut set);
    set.into_iter().collect()
}

struct FnLower<'a> {
    l: &'a mut Lowerer,
    b: Builder,
    scopes: Vec<HashMap<String, Val>>,
    ret_lt: LTy,
    ret_ssa: SsaTy,
    extra_regs: HashMap<String, (u32, LTy)>,
    loop_depth: usize,
    canon_ok: std::collections::HashSet<u32>,
}

impl<'a> FnLower<'a> {
    fn emit(&mut self, ty: SsaTy, kind: InstKind) -> Result<Reg, String> { self.b.emit(ty, kind) }
    fn const_f32(&mut self, v: f32) -> Result<Val, String> {
        let bits = canon_f32_bits(v.to_bits());
        let r = self.emit(SsaTy::F32, InstKind::Const(ConstVal::F32(bits)))?;
        self.canon_ok.insert(r);
        Ok(Val::Reg(r, LTy::Num))
    }
    fn const_bool(&mut self, v: bool) -> Result<Val, String> {
        let r = self.emit(SsaTy::Bool, InstKind::Const(ConstVal::Bool(v)))?;
        Ok(Val::Reg(r, LTy::Bool))
    }
    fn const_i32(&mut self, v: i32) -> Result<Reg, String> {
        self.emit(SsaTy::I32, InstKind::Const(ConstVal::I32(v)))
    }
    fn emit_builtin(&mut self, name: &str, args: Vec<Reg>, ty: SsaTy) -> Result<(Reg, Option<Val>), String> {
        let dst = self.emit(ty, InstKind::Builtin { name: name.into(), args })?;
        Ok((dst, if ty == SsaTy::Void { None } else { Some(Val::Reg(dst, match ty { SsaTy::F32 => LTy::Num, SsaTy::Bool => LTy::Bool, SsaTy::Handle => LTy::Table, _ => LTy::Num })) }))
    }
    fn bool_reg(&mut self, v: &Val, pos: Pos) -> Result<Reg, String> {
        match v { Val::Reg(r, LTy::Bool) => Ok(*r), _ => Err(lerr("TYPE", pos.line, pos.col, "expected bool register")) }
    }
    fn num_reg(&mut self, v: &Val, pos: Pos) -> Result<Reg, String> {
        match v { Val::Reg(r, LTy::Num) => Ok(*r), _ => Err(lerr("TYPE", pos.line, pos.col, "expected number(f32) register")) }
    }
    fn table_reg(&mut self, v: &Val, pos: Pos) -> Result<Reg, String> {
        match v { Val::Reg(r, LTy::Table) => Ok(*r), _ => Err(lerr("TYPE", pos.line, pos.col, "expected table handle register")) }
    }
    fn lookup(&self, name: &str) -> Option<Val> {
        for s in self.scopes.iter().rev() {
            if let Some(v) = s.get(name) { return Some(v.clone()); }
        }
        None
    }
    fn declare(&mut self, name: &str, v: Val) {
        if let Some(s) = self.scopes.last_mut() { s.insert(name.to_string(), v); }
    }
    fn set_existing(&mut self, name: &str, v: Val) -> bool {
        for s in self.scopes.iter_mut().rev() {
            if s.contains_key(name) { s.insert(name.to_string(), v); return true; }
        }
        false
    }
    fn push_scope(&mut self) { self.scopes.push(HashMap::new()); }
    fn pop_scope(&mut self) { self.scopes.pop(); }
    fn snapshot(&self, names: &[String]) -> Result<HashMap<String, Val>, String> {
        let mut out = HashMap::new();
        for n in names {
            if let Some(v) = self.lookup(n) { out.insert(n.clone(), v); }
        }
        Ok(out)
    }
    fn canon_reg(&mut self, reg: Reg, ty: SsaTy) -> Result<Reg, String> {
        if ty != SsaTy::F32 || self.canon_ok.contains(&reg) { return Ok(reg); }
        let r = self.emit(SsaTy::F32, InstKind::CanonF32 { src: reg })?;
        self.canon_ok.insert(r);
        Ok(r)
    }
    fn global_load(&mut self, name: &str, pos: Pos) -> Result<Val, String> {
        let Some((tf, ty)) = self.l.globals.get(name).cloned() else {
            if self.l.funcs_by_name.contains_key(name) {
                return Err(lerr("UNSUPPORTED_CLOSURE_VALUE", pos.line, pos.col, format!("function '{}' used as a value", name)));
            }
            return Err(lerr("UNDEFINED", pos.line, pos.col, format!("undefined global '{}'", name)));
        };
        let sty = ssaty(&ty, pos)?;
        let r = self.emit(sty, InstKind::GlobalLoad { tf })?;
        Ok(Val::Reg(r, ty))
    }
    fn global_store(&mut self, name: &str, v: &Val, pos: Pos) -> Result<(), String> {
        let Some((tf, ty)) = self.l.globals.get(name).cloned() else {
            return Err(lerr("UNDEFINED", pos.line, pos.col, format!("undefined global '{}'", name)));
        };
        let Val::Reg(r, vt) = v else {
            return Err(lerr("TYPE", pos.line, pos.col, "dynamically typed values cannot be stored in a global"));
        };
        if *vt != ty {
            return Err(lerr("TYPE", pos.line, pos.col, format!("cannot store {} in global '{}' of type {}", vt.name(), name, ty.name())));
        }
        let sty = ssaty(&ty, pos)?;
        let vr = self.canon_reg(*r, sty)?;
        self.emit(SsaTy::Void, InstKind::GlobalStore { tf, val: vr })?;
        Ok(())
    }
    fn patch_merge_phi(&mut self, block: u32, dst: Reg, pred: u32, reg: Reg) -> Result<(), String> {
        self.b.patch_phi(block, dst, pred, reg)
    }
    /// Extend the live interval of a value that must survive a loop back-edge.
    /// gen_ssa uses linear live intervals; a real use just before the back-edge
    /// keeps later body definitions from reusing its local slot.
    fn emit_keep(&mut self, r: Reg, ty: SsaTy) -> Result<(), String> {
        match ty {
            SsaTy::F32 => { self.emit(SsaTy::F32, InstKind::CanonF32 { src: r })?; }
            SsaTy::Bool => { self.emit(SsaTy::Bool, InstKind::BoolBin { op: BoolOp::And, lhs: r, rhs: r })?; }
            SsaTy::I32 | SsaTy::U32 => { self.emit(ty, InstKind::Cast { src: r })?; }
            SsaTy::Handle => { self.emit_builtin("lua_table_len", vec![r], SsaTy::F32)?; }
            _ => {}
        }
        Ok(())
    }
    fn keep_range(&mut self, from: u32, to: u32) -> Result<(), String> {
        let mut regs: Vec<(Reg, SsaTy)> = Vec::new();
        for b in &self.b.blocks {
            for inst in &b.insts {
                if inst.dst >= from && inst.dst < to { regs.push((inst.dst, inst.ty)); }
            }
        }
        for (r, ty) in regs { self.emit_keep(r, ty)?; }
        Ok(())
    }
    fn keep_live(&mut self) -> Result<(), String> {
        let mut regs: Vec<(Reg, SsaTy)> = Vec::new();
        for s in &self.scopes {
            for v in s.values() {
                if let Val::Reg(r, ty) = v {
                    if let Ok(st) = ssaty(ty, Pos { line: 1, col: 1 }) { regs.push((*r, st)); }
                }
            }
        }
        let mut seen = std::collections::HashSet::new();
        for (r, ty) in regs {
            if seen.insert(r) { self.emit_keep(r, ty)?; }
        }
        Ok(())
    }
    fn set_extra(&mut self, name: &str, reg: Reg, ty: LTy) {
        self.extra_regs.insert(name.to_string(), (reg, ty.clone()));
        self.set_existing(name, Val::Reg(reg, ty));
    }
}

impl Lowerer {
    fn lower_plan(&mut self, p: &Plan) -> Result<Function, String> {
        let mut b = Builder::new(p.params.len() as u32);
        let entry = b.new_block();
        b.switch(entry);
        let mut scopes = vec![HashMap::new()];
        for (i, (n, sty)) in p.params.iter().enumerate() {
            let lty = match sty { SsaTy::F32 => LTy::Num, SsaTy::Bool => LTy::Bool, SsaTy::Handle => LTy::Table, _ => LTy::Num };
            scopes[0].insert(n.clone(), Val::Reg(i as u32, lty));
        }
        let mut f = FnLower {
            l: self,
            b,
            scopes,
            ret_lt: p.ret_lt.clone(),
            ret_ssa: p.ret_ssa,
            extra_regs: HashMap::new(),
            loop_depth: 0,
            canon_ok: std::collections::HashSet::new(),
        };
        f.push_scope();
        f.lower_stmts(&p.body)?;
        if f.b.cur_block().is_some() {
            let ret = if f.ret_ssa == SsaTy::Void {
                None
            } else {
                let zero = match f.ret_lt { LTy::Num => f.const_f32(0.0)?, LTy::Bool => f.const_bool(false)?, _ => return Err("E_LUA_LOWER: missing return for handle result".into()) };
                match zero { Val::Reg(r, _) => Some(r), _ => None }
            };
            f.b.term(Term::Ret(ret))?;
        }
        let blocks = f.b.blocks;
        Ok(Function {
            name: p.name.clone(),
            params: p.params.iter().map(|(n, t)| Param { name: n.clone(), ty: *t }).collect(),
            ret: p.ret_ssa,
            entry: 0,
            blocks,
        })
    }
}

impl<'a> FnLower<'a> {
    fn lower_stmts(&mut self, stmts: &[LStmt]) -> Result<(), String> {
        for s in stmts {
            if self.b.cur_block().is_none() { break; }
            self.lower_stmt(s)?;
        }
        Ok(())
    }

    fn lower_stmt(&mut self, s: &LStmt) -> Result<(), String> {
        match s {
            LStmt::Local(ds) => {
                let mut vals = Vec::new();
                for (_, e) in ds {
                    let v = if let Some(e) = e { self.lower_expr(e)? } else {
                        return Err("E_LUA_UNSUPPORTED_NIL: local declarations need an initializer".into());
                    };
                    vals.push(v);
                }
                for (i, (n, _)) in ds.iter().enumerate() {
                    self.declare(n, vals[i].clone());
                }
            }
            LStmt::LocalFunc(n, id) => {
                let v = self.make_closure(*id)?;
                self.declare(n, v);
            }
            LStmt::Assign(ts, vs) => {
                let mut vals = Vec::new();
                for v in vs { vals.push(self.lower_expr(v)?); }
                for (i, t) in ts.iter().enumerate() {
                    let v = vals.get(i).cloned().unwrap_or(Val::Void);
                    match &t.k {
                        LExpr::Ident(n) => {
                            if self.lookup(n).is_some() {
                                if let Some(old) = self.lookup(n) {
                                    match (&old, &v) {
                                        (Val::Reg(_, ot), Val::Reg(_, nt)) if ot == nt => { self.set_existing(n, v.clone()); }
                                        (Val::Str(_), Val::Str(_)) => { self.set_existing(n, v.clone()); }
                                        (Val::Closure(_, _), Val::Closure(_, _)) => { self.set_existing(n, v.clone()); }
                                        _ => return Err(lerr("TYPE", t.pos.line, t.pos.col, format!("assignment to '{}' changes type", n))),
                                    }
                                }
                            } else {
                                self.global_store(n, &v, t.pos)?;
                            }
                        }
                        LExpr::Index(base, idx) => {
                            let bv = self.lower_expr(base)?;
                            let h = self.table_reg(&bv, base.pos)?;
                            let kv = self.lower_expr(idx)?;
                            self.table_set(h, &kv, &v, t.pos)?;
                        }
                        LExpr::Field(base, field) => {
                            let bv = self.lower_expr(base)?;
                            if matches!(&base.k, LExpr::Ident(root) if root == "math" || root == "string") {
                                return Err(lerr("SYNTAX", t.pos.line, t.pos.col, "cannot assign a library field"));
                            }
                            let h = self.table_reg(&bv, base.pos)?;
                            let kv = Val::Str(field.clone());
                            self.table_set(h, &kv, &v, t.pos)?;
                        }
                        _ => return Err(lerr("SYNTAX", t.pos.line, t.pos.col, "invalid assignment target")),
                    }
                }
            }
            LStmt::Call(e) => { let _ = self.lower_expr(e)?; }
            LStmt::If(arms, eb) => self.lower_if(arms, eb)?,
            LStmt::While(c, body) => self.lower_while(c, body)?,
            LStmt::Repeat(body, c) => self.lower_repeat(body, c)?,
            LStmt::ForNum(v, a, b, st, body) => self.lower_for_num(v, a, b, st.as_ref(), body)?,
            LStmt::ForGen(vars, it, body) => self.lower_for_gen(vars, it, body)?,
            LStmt::Return(e) => {
                if self.ret_ssa == SsaTy::Void {
                    if let Some(e) = e {
                        // evaluate and discard? returning a value from void function is a type error
                        let _ = self.lower_expr(e)?;
                        return Err(lerr("UNSUPPORTED_RETURN", e.pos.line, e.pos.col, "init/update cannot return a value"));
                    }
                    self.b.term(Term::Ret(None))?;
                } else {
                    let Some(e) = e else { return Err(lerr("TYPE", self.cur_pos_or(), 1, "function with a value result needs return value")) };
                    let v = self.lower_expr(e)?;
                    let r = self.ret_reg(&v, e.pos)?;
                    self.b.term(Term::Ret(Some(r)))?;
                }
            }
            LStmt::Break => return Err("E_LUA_UNSUPPORTED_BREAK: break is not in the Lua subset".into()),
            LStmt::Do(body) => {
                self.push_scope();
                let pre = self.scopes.clone();
                let mods = self.modified_vars(body);
                self.lower_stmts(body)?;
                if self.b.cur_block().is_some() {
                    let _ = (pre, mods);
                }
                self.pop_scope();
            }
        }
        Ok(())
    }

    fn cur_pos_or(&self) -> u32 { 1 }
    fn ret_reg(&mut self, v: &Val, pos: Pos) -> Result<Reg, String> {
        let Val::Reg(r, ty) = v else { return Err(lerr("UNSUPPORTED_RETURN", pos.line, pos.col, "cannot return a compile-time value")); };
        if *ty != self.ret_lt {
            return Err(lerr("TYPE", pos.line, pos.col, format!("return type {} does not match {}", ty.name(), self.ret_lt.name())));
        }
        let sty = ssaty(ty, pos)?;
        self.canon_reg(*r, sty)
    }

    fn modified_vars(&self, body: &[LStmt]) -> Vec<String> {
        let mut out = Vec::new();
        for n in assigned_names(body) {
            if self.lookup(&n).is_some() { out.push(n); }
        }
        out
    }

    fn make_closure(&mut self, id: usize) -> Result<Val, String> {
        let cps = self.l.types.caps.get(&id).cloned().unwrap_or_default();
        let mut vals = Vec::new();
        for (n, _) in &cps {
            match self.lookup(n) {
                Some(Val::Reg(r, ty)) => vals.push(Val::Reg(r, ty)),
                Some(_) => return Err(format!("E_LUA_UNSUPPORTED_UPVALUE: upvalue '{}' is not a runtime value", n)),
                None => return Err(format!("E_LUA_UNDEFINED_UPVALUE: upvalue '{}' not found at closure creation", n)),
            }
        }
        Ok(Val::Closure(id, vals))
    }

    fn lower_if(&mut self, arms: &[(Expr, Vec<LStmt>)], else_b: &[LStmt]) -> Result<(), String> {
        let pre = self.scopes.clone();
        let mut all_body: Vec<LStmt> = Vec::new();
        for (_, b) in arms { all_body.extend(b.clone()); }
        all_body.extend(else_b.to_vec());
        let mods: Vec<String> = assigned_names(&all_body).into_iter().filter(|n| {
            for s in pre.iter().rev() { if s.contains_key(n) { return true; } }
            false
        }).collect();
        let mut incoming: Vec<(u32, HashMap<String, Val>)> = Vec::new();
        let mut ends: Vec<u32> = Vec::new();
        let mut cur_else: Option<u32> = None;
        for (cond, body) in arms {
            if let Some(eb) = cur_else { self.b.switch(eb); }
            self.scopes = pre.clone();
            let cv = self.lower_expr(cond)?;
            let cr = self.bool_reg(&cv, cond.pos)?;
            let then_bb = self.b.new_block();
            let else_bb = self.b.new_block();
            self.b.term(Term::CondBr { cond: cr, then_bb, else_bb })?;
            self.b.switch(then_bb);
            self.push_scope();
            self.lower_stmts(body)?;
            self.pop_scope();
            if let Some(end) = self.b.cur_block() {
                let snap = self.snapshot(&mods)?;
                incoming.push((end, snap));
                ends.push(end);
            }
            cur_else = Some(else_bb);
        }
        if let Some(eb) = cur_else { self.b.switch(eb); }
        self.scopes = pre.clone();
        self.push_scope();
        self.lower_stmts(else_b)?;
        self.pop_scope();
        if let Some(end) = self.b.cur_block() {
            let snap = self.snapshot(&mods)?;
            incoming.push((end, snap));
            ends.push(end);
        }
        if incoming.is_empty() {
            return Ok(());
        }
        let merge = self.b.new_block();
        for e in ends {
            self.b.blocks[e as usize].term = Term::Br(merge);
        }
        self.b.switch(merge);
        self.scopes = pre;
        for n in &mods {
            let first = incoming[0].1.get(n).cloned();
            let Some(Val::Reg(_, ty)) = first else {
                if let Some(Val::Str(s)) = first { self.set_existing(n, Val::Str(s)); continue; }
                if let Some(Val::Closure(id, vs)) = first { self.set_existing(n, Val::Closure(id, vs)); continue; }
                continue;
            };
            if incoming.iter().any(|(_, m)| !matches!(m.get(n), Some(Val::Reg(_, t)) if *t == ty)) {
                return Err(format!("E_LUA_TYPE: branch assignment to '{}' changes type", n));
            }
            if incoming.len() == 1 {
                if let Some(Val::Reg(r, t)) = incoming[0].1.get(n) {
                    let r = *r; let t = t.clone();
                    self.set_existing(n, Val::Reg(r, t));
                }
                continue;
            }
            let sty = ssaty(&ty, Pos { line: 1, col: 1 })?;
            let mut phi_inc = Vec::new();
            for (pred, m) in &incoming {
                if let Some(Val::Reg(r, _)) = m.get(n) { phi_inc.push((*pred, *r)); }
            }
            let dst = self.emit(sty, InstKind::Phi { incoming: phi_inc })?;
            self.set_existing(n, Val::Reg(dst, ty.clone()));
        }
        Ok(())
    }

    fn lower_while(&mut self, cond: &Expr, body: &[LStmt]) -> Result<(), String> {
        let pre = self.scopes.clone();
        let mods = self.modified_vars(body);
        let pre_bb = self.b.cur_block().ok_or("E_LUA_LOWER: unreachable while")?;
        let header = self.b.new_block();
        self.b.term(Term::Br(header))?;
        self.b.switch(header);
        self.scopes = pre.clone();
        let mut phis: Vec<(String, Reg, LTy)> = Vec::new();
        for n in &mods {
            let Some(Val::Reg(r, ty)) = self.lookup(n) else {
                return Err(format!("E_LUA_TYPE: loop mutates compile-time value '{}'", n));
            };
            let sty = ssaty(&ty, Pos { line: 1, col: 1 })?;
            let dst = self.emit(sty, InstKind::Phi { incoming: vec![(pre_bb, r)] })?;
            phis.push((n.clone(), dst, ty.clone()));
            self.set_existing(n, Val::Reg(dst, ty));
        }
        let cond_start = self.b.next_reg;
        let cv = self.lower_expr(cond)?;
        let cr = self.bool_reg(&cv, cond.pos)?;
        let cond_end = self.b.next_reg;
        let body_bb = self.b.new_block();
        let exit_bb = self.b.new_block();
        self.b.term(Term::CondBr { cond: cr, then_bb: body_bb, else_bb: exit_bb })?;
        self.b.switch(body_bb);
        self.push_scope();
        self.lower_stmts(body)?;
        self.pop_scope();
        if let Some(end) = self.b.cur_block() {
            self.keep_live()?;
            self.keep_range(cond_start, cond_end)?;
            for (n, dst, ty) in &phis {
                let Some(Val::Reg(r, _)) = self.lookup(n) else {
                    return Err(format!("E_LUA_TYPE: loop variable '{}' lost a value", n));
                };
                let sty = ssaty(ty, Pos { line: 1, col: 1 })?;
                let r = self.canon_reg(r, sty)?;
                self.patch_merge_phi(header, *dst, end, r)?;
            }
            self.b.term(Term::Br(header))?;
        }
        self.b.switch(exit_bb);
        self.scopes = pre;
        for (n, dst, ty) in &phis {
            self.set_existing(n, Val::Reg(*dst, ty.clone()));
        }
        Ok(())
    }

    fn lower_repeat(&mut self, body: &[LStmt], cond: &Expr) -> Result<(), String> {
        let pre = self.scopes.clone();
        let mods = self.modified_vars(body);
        let pre_bb = self.b.cur_block().ok_or("E_LUA_LOWER: unreachable repeat")?;
        let header = self.b.new_block();
        self.b.term(Term::Br(header))?;
        self.b.switch(header);
        self.scopes = pre.clone();
        let mut phis: Vec<(String, Reg, LTy)> = Vec::new();
        for n in &mods {
            let Some(Val::Reg(r, ty)) = self.lookup(n) else {
                return Err(format!("E_LUA_TYPE: repeat mutates compile-time value '{}'", n));
            };
            let sty = ssaty(&ty, Pos { line: 1, col: 1 })?;
            let dst = self.emit(sty, InstKind::Phi { incoming: vec![(pre_bb, r)] })?;
            phis.push((n.clone(), dst, ty.clone()));
            self.set_existing(n, Val::Reg(dst, ty));
        }
        let body_bb = self.b.new_block();
        self.b.term(Term::Br(body_bb))?;
        self.b.switch(body_bb);
        self.push_scope();
        self.lower_stmts(body)?;
        let cv = if self.b.cur_block().is_some() { self.lower_expr(cond)? } else { Val::Void };
        self.pop_scope();
        let exit_bb = self.b.new_block();
        if let Some(end) = self.b.cur_block() {
            let cr = self.bool_reg(&cv, cond.pos)?;
            self.keep_live()?;
            for (n, dst, ty) in &phis {
                let Some(Val::Reg(r, _)) = self.lookup(n) else {
                    return Err(format!("E_LUA_TYPE: repeat variable '{}' lost a value", n));
                };
                let sty = ssaty(ty, Pos { line: 1, col: 1 })?;
                let r = self.canon_reg(r, sty)?;
                self.patch_merge_phi(header, *dst, end, r)?;
            }
            self.b.term(Term::CondBr { cond: cr, then_bb: exit_bb, else_bb: header })?;
        }
        self.b.switch(exit_bb);
        self.scopes = pre;
        for (n, dst, ty) in &phis { self.set_existing(n, Val::Reg(*dst, ty.clone())); }
        Ok(())
    }

    fn lower_for_num(&mut self, var: &str, a: &Expr, b_expr: &Expr, step: Option<&Expr>, body: &[LStmt]) -> Result<(), String> {
        let pre = self.scopes.clone();
        let av = self.lower_expr(a)?;
        let bv = self.lower_expr(b_expr)?;
        let sv = if let Some(st) = step { self.lower_expr(st)? } else { self.const_f32(1.0)? };
        let ar = self.num_reg(&av, a.pos)?;
        let br = self.num_reg(&bv, b_expr.pos)?;
        let sr = self.num_reg(&sv, step.map(|s| s.pos).unwrap_or(a.pos))?;
        let ar = self.canon_reg(ar, SsaTy::F32)?;
        let br = self.canon_reg(br, SsaTy::F32)?;
        let sr = self.canon_reg(sr, SsaTy::F32)?;
        let mods = self.modified_vars(body);
        let pre_bb = self.b.cur_block().ok_or("E_LUA_LOWER: unreachable for")?;
        let header = self.b.new_block();
        self.b.term(Term::Br(header))?;
        self.b.switch(header);
        self.scopes = pre.clone();
        // i0 phi
        let i_phi = self.emit(SsaTy::F32, InstKind::Phi { incoming: vec![(pre_bb, ar)] })?;
        let mut phis: Vec<(String, Reg, LTy)> = Vec::new();
        for n in &mods {
            let Some(Val::Reg(r, ty)) = self.lookup(n) else {
                return Err(format!("E_LUA_TYPE: for loop mutates compile-time value '{}'", n));
            };
            let sty = ssaty(&ty, Pos { line: 1, col: 1 })?;
            let dst = self.emit(sty, InstKind::Phi { incoming: vec![(pre_bb, r)] })?;
            phis.push((n.clone(), dst, ty.clone()));
            self.set_existing(n, Val::Reg(dst, ty));
        }
        // continue if step >= 0 ? i <= stop : i >= stop
        let cond_start = self.b.next_reg;
        let zero = self.const_f32(0.0)?;
        let zr = self.num_reg(&zero, a.pos)?;
        let step_nonneg = self.emit(SsaTy::Bool, InstKind::Cmp { op: CmpOp::Ge, lhs: sr, rhs: zr })?;
        let step_neg = self.emit(SsaTy::Bool, InstKind::Cmp { op: CmpOp::Lt, lhs: sr, rhs: zr })?;
        let cmp_pos = self.emit(SsaTy::Bool, InstKind::Cmp { op: CmpOp::Le, lhs: i_phi, rhs: br })?;
        let cmp_neg = self.emit(SsaTy::Bool, InstKind::Cmp { op: CmpOp::Ge, lhs: i_phi, rhs: br })?;
        let cond_pos = self.emit(SsaTy::Bool, InstKind::BoolBin { op: BoolOp::And, lhs: step_nonneg, rhs: cmp_pos })?;
        let cond_neg = self.emit(SsaTy::Bool, InstKind::BoolBin { op: BoolOp::And, lhs: step_neg, rhs: cmp_neg })?;
        let cond2 = self.emit(SsaTy::Bool, InstKind::BoolBin { op: BoolOp::Or, lhs: cond_pos, rhs: cond_neg })?;
        let cond_end = self.b.next_reg;
        let body_bb = self.b.new_block();
        let exit_bb = self.b.new_block();
        self.b.term(Term::CondBr { cond: cond2, then_bb: body_bb, else_bb: exit_bb })?;
        self.b.switch(body_bb);
        self.push_scope();
        self.declare(var, Val::Reg(i_phi, LTy::Num));
        self.lower_stmts(body)?;
        self.pop_scope();
        if let Some(end) = self.b.cur_block() {
            let i_next = self.emit(SsaTy::F32, InstKind::F32Bin { op: F32Op::Add, lhs: i_phi, rhs: sr })?;
            let i_next = self.canon_reg(i_next, SsaTy::F32)?;
            self.keep_live()?;
            self.keep_range(cond_start, cond_end)?;
            self.emit_keep(i_phi, SsaTy::F32)?;
            self.emit_keep(sr, SsaTy::F32)?;
            self.emit_keep(br, SsaTy::F32)?;
            self.patch_merge_phi(header, i_phi, end, i_next)?;
            for (n, dst, ty) in &phis {
                let Some(Val::Reg(r, _)) = self.lookup(n) else {
                    return Err(format!("E_LUA_TYPE: for loop variable '{}' lost a value", n));
                };
                let sty = ssaty(ty, Pos { line: 1, col: 1 })?;
                let r = self.canon_reg(r, sty)?;
                self.patch_merge_phi(header, *dst, end, r)?;
            }
            self.b.term(Term::Br(header))?;
        }
        self.b.switch(exit_bb);
        self.scopes = pre;
        for (n, dst, ty) in &phis { self.set_existing(n, Val::Reg(*dst, ty.clone())); }
        Ok(())
    }

    fn lower_for_gen(&mut self, vars: &[String], it: &Expr, body: &[LStmt]) -> Result<(), String> {
        let LExpr::Call(callee, args) = &it.k else { return Err("E_LUA_UNSUPPORTED_GENERIC_ITER: bad iterator".into()); };
        let LExpr::Ident(iname) = &callee.k else { return Err("E_LUA_UNSUPPORTED_GENERIC_ITER: bad iterator".into()); };
        let is_ipairs = iname == "ipairs";
        if !is_ipairs && iname != "pairs" { return Err("E_LUA_UNSUPPORTED_GENERIC_ITER: generic for needs pairs/ipairs".into()); }
        if args.len() != 1 { return Err("E_LUA_ARITY: pairs/ipairs takes one table".into()); }
        let tv = self.lower_expr(&args[0])?;
        let h = self.table_reg(&tv, args[0].pos)?;
        let pre = self.scopes.clone();
        let mut mods = self.modified_vars(body);
        mods.retain(|n| !vars.contains(n));
        let pre_bb = self.b.cur_block().ok_or("E_LUA_LOWER: unreachable generic for")?;
        let z = self.const_i32(0)?;
        let header = self.b.new_block();
        self.b.term(Term::Br(header))?;
        self.b.switch(header);
        self.scopes = pre.clone();
        let idx_phi = self.emit(SsaTy::I32, InstKind::Phi { incoming: vec![(pre_bb, z)] })?;
        let mut phis: Vec<(String, Reg, LTy)> = Vec::new();
        for n in &mods {
            let Some(Val::Reg(r, ty)) = self.lookup(n) else {
                return Err(format!("E_LUA_TYPE: generic for mutates compile-time value '{}'", n));
            };
            let sty = ssaty(&ty, Pos { line: 1, col: 1 })?;
            let dst = self.emit(sty, InstKind::Phi { incoming: vec![(pre_bb, r)] })?;
            phis.push((n.clone(), dst, ty.clone()));
            self.set_existing(n, Val::Reg(dst, ty));
        }
        // count = lua_table_count(h) (number of entries)
        let cond_start = self.b.next_reg;
        let (cnt_r, _) = self.emit_builtin("lua_table_count", vec![h], SsaTy::F32)?;
        let cnt = match cnt_r { r => r };
        let cnt_i = self.emit(SsaTy::I32, InstKind::Cast { src: cnt })?;
        // index < count
        let cond = self.emit(SsaTy::Bool, InstKind::Cmp { op: CmpOp::Lt, lhs: idx_phi, rhs: cnt_i })?;
        let cond_end = self.b.next_reg;
        let body_bb = self.b.new_block();
        let exit_bb = self.b.new_block();
        self.b.term(Term::CondBr { cond, then_bb: body_bb, else_bb: exit_bb })?;
        self.b.switch(body_bb);
        self.push_scope();
        let (kr, _) = self.emit_builtin("lua_table_key_at", vec![h, idx_phi], SsaTy::F32)?;
        let (vr, _) = self.emit_builtin("lua_table_val_at", vec![h, idx_phi], SsaTy::F32)?;
        // If the table has a numeric-dense array and ipairs, still iterate entries by index.
        // Both key and value are exposed; second var gets value, first gets key.
        // For ipairs, entries are ordered by insertion; array entries inserted in order 1..n.
        if !vars.is_empty() { self.declare(&vars[0], Val::Reg(kr, LTy::Num)); }
        if vars.len() > 1 { self.declare(&vars[1], Val::Reg(vr, LTy::Num)); }
        self.lower_stmts(body)?;
        self.pop_scope();
        if let Some(end) = self.b.cur_block() {
            let one = self.const_i32(1)?;
            let idx_next = self.emit(SsaTy::I32, InstKind::IntBin { op: IntOp::Add, lhs: idx_phi, rhs: one })?;
            self.keep_live()?;
            self.keep_range(cond_start, cond_end)?;
            self.emit_keep(idx_phi, SsaTy::I32)?;
            self.emit_keep(h, SsaTy::Handle)?;
            self.patch_merge_phi(header, idx_phi, end, idx_next)?;
            for (n, dst, ty) in &phis {
                let Some(Val::Reg(r, _)) = self.lookup(n) else {
                    return Err(format!("E_LUA_TYPE: generic for variable '{}' lost a value", n));
                };
                let sty = ssaty(ty, Pos { line: 1, col: 1 })?;
                let r = self.canon_reg(r, sty)?;
                self.patch_merge_phi(header, *dst, end, r)?;
            }
            self.b.term(Term::Br(header))?;
        }
        self.b.switch(exit_bb);
        self.scopes = pre;
        for (n, dst, ty) in &phis { self.set_existing(n, Val::Reg(*dst, ty.clone())); }
        Ok(())
    }

    fn table_set(&mut self, h: Reg, key: &Val, val: &Val, pos: Pos) -> Result<(), String> {
        let vr = self.num_reg(val, pos)?;
        let vr = self.canon_reg(vr, SsaTy::F32)?;
        match key {
            Val::Str(s) => {
                let ki = self.l.intern_key(s) as i32;
                let kid = self.const_i32(ki)?;
                self.emit_builtin("lua_table_set_str", vec![h, kid, vr], SsaTy::Void)?;
            }
            Val::Reg(kr, LTy::Num) => {
                let kr = self.canon_reg(*kr, SsaTy::F32)?;
                self.emit_builtin("lua_table_set_num", vec![h, kr, vr], SsaTy::Void)?;
            }
            _ => return Err(lerr("TYPE", pos.line, pos.col, "table key must be a number or compile-time string")),
        }
        Ok(())
    }

    fn table_get(&mut self, base: &Expr, key: &Expr, field: Option<&str>) -> Result<Val, String> {
        let bv = self.lower_expr(base)?;
        let h = self.table_reg(&bv, base.pos)?;
        if let Some(f) = field {
            let ki = self.l.intern_key(f) as i32;
            let kid = self.const_i32(ki)?;
            let (r, _) = self.emit_builtin("lua_table_get_str", vec![h, kid], SsaTy::F32)?;
            return Ok(Val::Reg(r, LTy::Num));
        }
        let kv = self.lower_expr(key)?;
        match kv {
            Val::Str(s) => {
                let ki = self.l.intern_key(&s) as i32;
                let kid = self.const_i32(ki)?;
                let (r, _) = self.emit_builtin("lua_table_get_str", vec![h, kid], SsaTy::F32)?;
                Ok(Val::Reg(r, LTy::Num))
            }
            Val::Reg(kr, LTy::Num) => {
                let kr = self.canon_reg(kr, SsaTy::F32)?;
                let (r, _) = self.emit_builtin("lua_table_get_num", vec![h, kr], SsaTy::F32)?;
                Ok(Val::Reg(r, LTy::Num))
            }
            _ => Err(lerr("TYPE", key.pos.line, key.pos.col, "table key must be a number or compile-time string")),
        }
    }

    fn eval_const_str(&mut self, e: &Expr) -> Result<String, String> {
        match &e.k {
            LExpr::Str(s) => Ok(s.clone()),
            LExpr::Bin(op, a, b) if op == ".." => {
                let sa = self.eval_const_str(a)?;
                let sb = self.eval_const_str(b)?;
                Ok(format!("{}{}", sa, sb))
            }
            LExpr::Call(callee, args) => {
                let name = match &callee.k {
                    LExpr::Field(base, m) => match &base.k {
                        LExpr::Ident(r) => format!("{}.{}", r, m),
                        _ => String::new(),
                    },
                    _ => String::new(),
                };
                if !name.starts_with("string.") {
                    return Err(lerr("UNSUPPORTED_DYNAMIC_STRING", e.pos.line, e.pos.col, "only compile-time string expressions are supported"));
                }
                if args.is_empty() { return Err(lerr("ARITY", e.pos.line, e.pos.col, "string function needs arguments")); }
                let s = self.eval_const_str(&args[0])?;
                match name.as_str() {
                    "string.upper" => Ok(s.to_ascii_uppercase()),
                    "string.lower" => Ok(s.to_ascii_lowercase()),
                    "string.reverse" => Ok(s.chars().rev().collect()),
                    "string.len" => Ok(s.len().to_string()),
                    "string.rep" => {
                        let n = self.const_num_lit(args.get(1).ok_or_else(|| lerr("ARITY", e.pos.line, e.pos.col, "string.rep needs a count"))?)? as i64;
                        Ok(s.repeat(n.max(0) as usize))
                    }
                    "string.sub" => {
                        let i = self.const_num_lit(args.get(1).ok_or_else(|| lerr("ARITY", e.pos.line, e.pos.col, "string.sub needs an index"))?)? as i64;
                        let j = if let Some(a) = args.get(2) { self.const_num_lit(a)? as i64 } else { s.len() as i64 };
                        let len = s.len() as i64;
                        let mut si = if i < 0 { len + i + 1 } else { i };
                        let mut sj = if j < 0 { len + j + 1 } else { j };
                        if si < 1 { si = 1; }
                        if sj > len { sj = len; }
                        if si > sj { return Ok(String::new()); }
                        Ok(s[(si - 1) as usize..sj as usize].to_string())
                    }
                    _ => Err(lerr("UNSUPPORTED_FEATURE", e.pos.line, e.pos.col, format!("'{}' is not a supported string function", name))),
                }
            }
            _ => Err(lerr("UNSUPPORTED_DYNAMIC_STRING", e.pos.line, e.pos.col, "string value must be compile-time constant in this subset")),
        }
    }

    fn const_num_lit(&self, e: &Expr) -> Result<f32, String> {
        match &e.k {
            LExpr::Num(v) => Ok(*v),
            LExpr::Un(op, x) if op == "-" => Ok(-self.const_num_lit(x)?),
            _ => Err(lerr("TYPE", e.pos.line, e.pos.col, "expected numeric literal")),
        }
    }

    fn lower_expr(&mut self, e: &Expr) -> Result<Val, String> {
        match &e.k {
            LExpr::Num(v) => self.const_f32(*v),
            LExpr::Bool(v) => self.const_bool(*v),
            LExpr::Str(s) => Ok(Val::Str(s.clone())),
            LExpr::Ident(n) => {
                if let Some(v) = self.lookup(n) { return Ok(v); }
                if n == "math" || n == "string" { return Err(lerr("UNSUPPORTED_CALL", e.pos.line, e.pos.col, "library must be called as a member")); }
                self.global_load(n, e.pos)
            }
            LExpr::Func(id) => self.make_closure(*id),
            LExpr::Un(op, x) => {
                match op.as_str() {
                    "-" => {
                        let xv = self.lower_expr(x)?;
                        let xr = self.num_reg(&xv, x.pos)?;
                        let zero = self.const_f32(0.0)?;
                        let zr = self.num_reg(&zero, x.pos)?;
                        let r = self.emit(SsaTy::F32, InstKind::F32Bin { op: F32Op::Sub, lhs: zr, rhs: xr })?;
                        Ok(Val::Reg(r, LTy::Num))
                    }
                    "not" => {
                        let xv = self.lower_expr(x)?;
                        let xr = self.bool_reg(&xv, x.pos)?;
                        let f = self.const_bool(false)?;
                        let fr = self.bool_reg(&f, x.pos)?;
                        let r = self.emit(SsaTy::Bool, InstKind::Cmp { op: CmpOp::Eq, lhs: xr, rhs: fr })?;
                        Ok(Val::Reg(r, LTy::Bool))
                    }
                    "#" => {
                        let xv = self.lower_expr(x)?;
                        match xv {
                            Val::Str(s) => self.const_f32(s.len() as f32),
                            Val::Reg(h, LTy::Table) => {
                                let (r, _) = self.emit_builtin("lua_table_len", vec![h], SsaTy::F32)?;
                                Ok(Val::Reg(r, LTy::Num))
                            }
                            _ => Err(lerr("TYPE", x.pos.line, x.pos.col, "'#' needs a table or compile-time string")),
                        }
                    }
                    _ => Err(lerr("UNSUPPORTED_OP", e.pos.line, e.pos.col, format!("unary '{}' unsupported", op))),
                }
            }
            LExpr::Bin(op, a, b) => {
                match op.as_str() {
                    "and" | "or" => {
                        let av = self.lower_expr(a)?;
                        let bv = self.lower_expr(b)?;
                        let ar = self.bool_reg(&av, a.pos)?;
                        let br = self.bool_reg(&bv, b.pos)?;
                        let bop = if op == "and" { BoolOp::And } else { BoolOp::Or };
                        let r = self.emit(SsaTy::Bool, InstKind::BoolBin { op: bop, lhs: ar, rhs: br })?;
                        Ok(Val::Reg(r, LTy::Bool))
                    }
                    ".." => {
                        let sa = self.eval_const_str(a)?;
                        let sb = self.eval_const_str(b)?;
                        Ok(Val::Str(format!("{}{}", sa, sb)))
                    }
                    "+" | "-" | "*" | "/" => {
                        let av = self.lower_expr(a)?;
                        let bv = self.lower_expr(b)?;
                        let ar = self.num_reg(&av, a.pos)?;
                        let br = self.num_reg(&bv, b.pos)?;
                        let fop = match op.as_str() { "+" => F32Op::Add, "-" => F32Op::Sub, "*" => F32Op::Mul, _ => F32Op::Div };
                        let r = self.emit(SsaTy::F32, InstKind::F32Bin { op: fop, lhs: ar, rhs: br })?;
                        Ok(Val::Reg(r, LTy::Num))
                    }
                    "//" | "%" | "^" => {
                        let av = self.lower_expr(a)?;
                        let bv = self.lower_expr(b)?;
                        let ar = self.num_reg(&av, a.pos)?;
                        let br = self.num_reg(&bv, b.pos)?;
                        let name = match op.as_str() { "//" => "lua_math_floor_div", "%" => "lua_math_floor_mod", _ => "lua_math_pow" };
                        let (r, _) = self.emit_builtin(name, vec![ar, br], SsaTy::F32)?;
                        Ok(Val::Reg(r, LTy::Num))
                    }
                    "<" | ">" | "<=" | ">=" => {
                        let av = self.lower_expr(a)?;
                        let bv = self.lower_expr(b)?;
                        let ar = self.num_reg(&av, a.pos)?;
                        let br = self.num_reg(&bv, b.pos)?;
                        let cmp = match op.as_str() { "<" => CmpOp::Lt, ">" => CmpOp::Gt, "<=" => CmpOp::Le, _ => CmpOp::Ge };
                        let r = self.emit(SsaTy::Bool, InstKind::Cmp { op: cmp, lhs: ar, rhs: br })?;
                        Ok(Val::Reg(r, LTy::Bool))
                    }
                    "==" | "~=" => {
                        let av = self.lower_expr(a)?;
                        let bv = self.lower_expr(b)?;
                        let cmp = if op == "==" { CmpOp::Eq } else { CmpOp::Ne };
                        match (&av, &bv) {
                            (Val::Reg(ar, LTy::Num), Val::Reg(br, LTy::Num)) => {
                                let r = self.emit(SsaTy::Bool, InstKind::Cmp { op: cmp, lhs: *ar, rhs: *br })?;
                                Ok(Val::Reg(r, LTy::Bool))
                            }
                            (Val::Reg(ar, LTy::Bool), Val::Reg(br, LTy::Bool)) => {
                                let r = self.emit(SsaTy::Bool, InstKind::Cmp { op: cmp, lhs: *ar, rhs: *br })?;
                                Ok(Val::Reg(r, LTy::Bool))
                            }
                            (Val::Reg(ar, LTy::Table), Val::Reg(br, LTy::Table)) => {
                                let r = self.emit(SsaTy::Bool, InstKind::Cmp { op: cmp, lhs: *ar, rhs: *br })?;
                                Ok(Val::Reg(r, LTy::Bool))
                            }
                            (Val::Str(sa), Val::Str(sb)) => self.const_bool(if cmp == CmpOp::Eq { sa == sb } else { sa != sb }),
                            _ => Err(lerr("TYPE", e.pos.line, e.pos.col, "equality needs matching runtime types or compile-time strings")),
                        }
                    }
                    _ => Err(lerr("UNSUPPORTED_OP", e.pos.line, e.pos.col, format!("operator '{}' unsupported", op))),
                }
            }
            LExpr::Index(base, idx) => self.table_get(base, idx, None),
            LExpr::Field(base, field) => {
                if let LExpr::Ident(root) = &base.k {
                    if root == "math" {
                        if field == "pi" { let pi = self.l.pin; return self.const_f32(pi); }
                        return Err(lerr("UNSUPPORTED_FEATURE", e.pos.line, e.pos.col, format!("math.{} used as a value", field)));
                    }
                    if root == "string" {
                        return Err(lerr("UNSUPPORTED_CALL", e.pos.line, e.pos.col, "string member used as a value"));
                    }
                }
                self.table_get(base, e, Some(field))
            }
            LExpr::Table(fields) => {
                let h = self.emit(SsaTy::Handle, InstKind::ArenaAlloc { bytes: 4096 })?;
                let mut arr_idx: i32 = 1;
                for (k, v) in fields {
                    let vv = self.lower_expr(v)?;
                    match k {
                        None => {
                            let kv = self.const_f32(arr_idx as f32)?;
                            let kr = self.num_reg(&kv, v.pos)?;
                            self.table_set(h, &Val::Reg(kr, LTy::Num), &vv, v.pos)?;
                            arr_idx += 1;
                        }
                        Some(ke) => {
                            let kv = self.lower_expr(ke)?;
                            self.table_set(h, &kv, &vv, v.pos)?;
                        }
                    }
                }
                Ok(Val::Reg(h, LTy::Table))
            }
            LExpr::Call(callee, args) => self.lower_call(callee, args, e.pos),
        }
    }

    fn lower_call(&mut self, callee: &Expr, args: &[Expr], pos: Pos) -> Result<Val, String> {
        let cname = match &callee.k {
            LExpr::Ident(n) => Some(n.clone()),
            LExpr::Field(base, m) => match &base.k {
                LExpr::Ident(root) => Some(format!("{}.{}", root, m)),
                _ => None,
            },
            _ => None,
        };
        let Some(name) = cname else { return Err(lerr("UNSUPPORTED_CALL", pos.line, pos.col, "invalid call target")); };
        if is_unsupported_global(&name) { return Err(unsupported_err(&name, pos)); }
        if name == "print" {
            if args.is_empty() {
                self.emit_builtin("lua_print_nl", vec![], SsaTy::Void)?;
                return Ok(Val::Void);
            }
            for (i, a) in args.iter().enumerate() {
                let v = self.lower_expr(a)?;
                match v {
                    Val::Str(s) => {
                        let id = self.l.intern_text(&s, a.pos)?;
                        let k = self.const_i32(id as i32)?;
                        self.emit_builtin("lua_print_str", vec![k], SsaTy::Void)?;
                    }
                    Val::Reg(r, LTy::Num) => {
                        let r = self.canon_reg(r, SsaTy::F32)?;
                        self.emit_builtin("lua_print_num", vec![r], SsaTy::Void)?;
                    }
                    Val::Reg(r, LTy::Bool) => {
                        self.emit_builtin("lua_print_bool", vec![r], SsaTy::Void)?;
                    }
                    _ => return Err(lerr("TYPE", a.pos.line, a.pos.col, "print supports numbers, bools and compile-time strings only")),
                }
                if i + 1 < args.len() {
                    let sp = self.l.intern_text(" ", a.pos)?;
                    let k = self.const_i32(sp as i32)?;
                    self.emit_builtin("lua_print_str", vec![k], SsaTy::Void)?;
                }
            }
            self.emit_builtin("lua_print_nl", vec![], SsaTy::Void)?;
            return Ok(Val::Void);
        }
        if name.starts_with("string.") {
            if name == "string.len" {
                if args.len() != 1 { return Err(lerr("ARITY", pos.line, pos.col, "string.len takes 1 arg")); }
                let s = self.eval_const_str(&args[0])?;
                return self.const_f32(s.len() as f32);
            }
            if name == "string.byte" {
                if args.is_empty() || args.len() > 2 { return Err(lerr("ARITY", pos.line, pos.col, "string.byte takes 1 or 2 args")); }
                let s = self.eval_const_str(&args[0])?;
                let idx = if let Some(a) = args.get(1) { self.const_num_lit(a)? as i64 } else { 1 };
                let len = s.len() as i64;
                let mut ii = if idx < 0 { len + idx + 1 } else { idx };
                if ii < 1 { ii = 1; }
                if ii > len { return self.const_f32(0.0); }
                let b = s.as_bytes()[(ii - 1) as usize] as f32;
                return self.const_f32(b);
            }
            let s = self.eval_const_str(&Expr { k: LExpr::Call(Box::new(callee.clone()), args.to_vec()), pos })?;
            return Ok(Val::Str(s));
        }
        if name.starts_with("math.") {
            let fun = &name[5..];
            let mut regs = Vec::new();
            for a in args {
                let v = self.lower_expr(a)?;
                regs.push(self.num_reg(&v, a.pos)?);
            }
            let (bname, arity) = match fun {
                "floor" => ("lua_math_floor", 1), "ceil" => ("lua_math_ceil", 1),
                "sqrt" => ("lua_math_sqrt", 1), "sin" => ("lua_math_sin", 1), "cos" => ("lua_math_cos", 1),
                "abs" => ("lua_math_abs", 1), "pow" => ("lua_math_pow", 2),
                "min" => ("lua_math_min", 2), "max" => ("lua_math_max", 2),
                "fmod" => ("lua_math_floor_mod", 2),
                _ => return Err(lerr("UNSUPPORTED_FEATURE", pos.line, pos.col, format!("math.{} is not in the Lua subset", fun))),
            };
            if regs.len() != arity { return Err(lerr("ARITY", pos.line, pos.col, format!("math.{} takes {} arg(s)", fun, arity))); }
            let (r, _) = self.emit_builtin(bname, regs, SsaTy::F32)?;
            return Ok(Val::Reg(r, LTy::Num));
        }
        if name == "tostring" || name == "tonumber" {
            return Err(lerr("UNSUPPORTED_DYNAMIC_STRING", pos.line, pos.col, "tostring/tonumber are not in the Lua subset"));
        }
        if name == "pairs" || name == "ipairs" {
            return Err(lerr("UNSUPPORTED_GENERIC_ITER", pos.line, pos.col, "pairs/ipairs are only valid as a generic for iterator"));
        }
        // local closure?
        let local_closure = if let Some(Val::Closure(id, captured)) = self.lookup(&name) {
            Some((id, captured))
        } else { None };
        let target: Option<(usize, Option<Vec<Val>>)> = if let Some((id, cap)) = local_closure {
            Some((id, Some(cap)))
        } else if let Some(&id) = self.l.funcs_by_name.get(&name) {
            Some((id, None))
        } else {
            None
        };
        let Some((fid, caps)) = target else {
            return Err(lerr("UNDEFINED", pos.line, pos.col, format!("undefined function '{}'", name)));
        };
        let Some(plan) = self.l.plans.iter().find(|p| p.id == fid).cloned() else {
            return Err(lerr("UNSUPPORTED_CALL", pos.line, pos.col, format!("function '{}' cannot be called", name)));
        };
        let Some(&fn_idx) = self.l.func_index.get(&fid) else {
            return Err(lerr("UNSUPPORTED_CALL", pos.line, pos.col, format!("function '{}' has no lowered body", name)));
        };
        if args.len() != plan.own_params.len() {
            return Err(lerr("ARITY", pos.line, pos.col, format!("call '{}' has {} args, function takes {}", name, args.len(), plan.own_params.len())));
        }
        let mut arg_regs = Vec::new();
        for (i, a) in args.iter().enumerate() {
            let av = self.lower_expr(a)?;
            let want = &plan.own_params[i];
            let Val::Reg(r, ty) = av else {
                return Err(lerr("TYPE", a.pos.line, a.pos.col, format!("argument {} to '{}' must be a runtime value", i + 1, name)));
            };
            if &ty != want {
                return Err(lerr("TYPE", a.pos.line, a.pos.col, format!("argument {} to '{}' is {}, want {}", i + 1, name, ty.name(), want.name())));
            }
            let sty = ssaty(&ty, a.pos)?;
            let r = self.canon_reg(r, sty)?;
            arg_regs.push(r);
        }
        if !plan.caps.is_empty() {
            let Some(caps) = caps else { return Err(lerr("UNSUPPORTED_CALL", pos.line, pos.col, "closure needs captured values")); };
            if caps.len() != plan.caps.len() {
                return Err(lerr("UNSUPPORTED_UPVALUE", pos.line, pos.col, "closure capture count mismatch"));
            }
            for (i, cv) in caps.iter().enumerate() {
                let want = &plan.caps[i].1;
                let Val::Reg(r, ty) = cv else { return Err(lerr("UNSUPPORTED_UPVALUE", pos.line, pos.col, "captured upvalue is not a runtime value")); };
                if ty != want { return Err(lerr("TYPE", pos.line, pos.col, "upvalue type mismatch")); }
                let sty = ssaty(ty, pos)?;
                let r = self.canon_reg(*r, sty)?;
                arg_regs.push(r);
            }
        }
        let dst = self.emit(plan.ret_ssa, InstKind::Call { fn_idx: fn_idx as u32, args: arg_regs })?;
        if plan.ret_ssa == SsaTy::Void { Ok(Val::Void) } else { Ok(Val::Reg(dst, plan.ret_lt.clone())) }
    }
}
