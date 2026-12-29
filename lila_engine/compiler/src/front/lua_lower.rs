//! Lua -> LILA-SSA lowering (child module of `front::lua`).

use super::*;
use crate::front::lua_lex::lerr;
use crate::lila_ssa::*;

pub struct LuaOutput {
    pub module: Module,
    pub texts: Vec<String>,
    pub globals: Vec<(String, LTy)>,
    pub pool_cells: Vec<i32>,
}

pub const TAG_NIL: i32 = 0;
pub const TAG_NUM: i32 = 1;
pub const TAG_BOOL: i32 = 2;
pub const TAG_TABLE: i32 = 3;
pub const TAG_STR: i32 = 4;
pub const TAG_FN: i32 = 5;

const FIXED_STRS: [&str; 6] = ["nil", "number", "string", "table", "function", "boolean"];

/// Build the synthetic LILA source that matches the prebuilt module's
/// function/global/text tables. It is only a carrier for the pipeline: the
/// module itself is what executes; bodies here are empty.
pub fn synthetic_source(out: &LuaOutput) -> String {
    let mut s = String::new();
    s.push_str("game { title: \"LUA\" width: 96 height: 64 wrap: false }\n");
    let has_handle = out.globals.iter().any(|(_, t)| *t == LTy::Table)
        || out.module.functions.iter().any(|f| f.params.iter().any(|p| p.ty == SsaTy::Handle));
    if has_handle { s.push_str("entity LuaTbl {}\n"); }
    s.push_str("global {\n");
    if !out.pool_cells.is_empty() {
        s.push_str(&format!("  arr u32[{}] __lua_strpool;\n", out.pool_cells.len()));
    }
    s.push_str("  arr u32[16384] __ssa_regs;\n  __ssa_fp: u16 = 0\n");
    for (name, ty) in out.globals.iter() {
        match ty {
            LTy::Num => s.push_str(&format!("  {}: f32 = 0.0\n", name)),
            LTy::Bool => s.push_str(&format!("  {}: bool = false\n", name)),
            LTy::Table => s.push_str(&format!("  {}: LuaTbl = 0\n", name)),
            LTy::Dyn | LTy::Str | LTy::Nil => {
                s.push_str(&format!("  {}: f32 = 0.0\n", name));
                s.push_str(&format!("  {}__tag: s16 = 0\n", name));
            }
            _ => {}
        }
    }
    s.push_str("}\n");
    for f in &out.module.functions {
        s.push_str(&format!("fn {}(", f.name));
        // The synthetic source is only a carrier for checker/codegen metadata;
        // a dynamic metamethod ABI can expand params past the source helper
        // limit (3).  Keep the real carrier for normal functions (entity and
        // handle params matter to checker metadata) and cap only an expanded
        // dynamic signature at 3.
        let shown = if f.params.len() <= 3 { f.params.len() } else { 3 };
        for i in 0..shown {
            if i > 0 { s.push_str(", "); }
            let p = &f.params[i];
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
    Dyn { tag: Reg, pay: Reg },
    Wrap(Reg),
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
    ret_count: usize,
    ret_types: Vec<LTy>,
    body: Vec<LStmt>,
    is_coro: bool,
}

struct Lowerer {
    types: Types,
    defs: HashMap<usize, FuncDef>,
    globals: HashMap<String, (u32, Option<u32>, LTy)>,
    tf_types: Vec<SsaTy>,
    funcs_by_name: HashMap<String, usize>,
    func_index: HashMap<usize, usize>,
    plans: Vec<Plan>,
    function_names: Vec<String>,
    texts: Vec<String>,
    str_pool: Vec<String>,
    str_index: HashMap<String, u32>,
    pin: f32,
    uses_mt: bool,
    uses_coro: bool,
    coro_ids: std::collections::HashSet<usize>,
    yield_site: u32,
    meta_fn_ids: std::collections::HashSet<usize>,
}

fn ssaty(t: &LTy, pos: Pos) -> Result<SsaTy, String> {
    match t {
        LTy::Num => Ok(SsaTy::F32),
        LTy::Bool => Ok(SsaTy::Bool),
        LTy::Table => Ok(SsaTy::Handle),
        LTy::Str | LTy::Nil | LTy::Dyn => Ok(SsaTy::F32),
        _ => Err(lerr("TYPE", pos.line, pos.col, format!("value of type {} cannot be a LILA-SSA register", t.name()))),
    }
}
fn is_dyn_ty(t: &LTy) -> bool { matches!(t, LTy::Str | LTy::Nil | LTy::Dyn) }

fn expr_call_name(callee: &Expr) -> Option<String> {
    match &callee.k {
        LExpr::Ident(n) => Some(n.clone()),
        LExpr::Field(base, m) => match &base.k {
            LExpr::Ident(root) => Some(format!("{}.{}", root, m)),
            _ => None,
        },
        _ => None,
    }
}

impl Lowerer {
    fn ensure_fixed_strings(&mut self) {
        if !self.str_pool.is_empty() { return; }
        for n in FIXED_STRS {
            let i = self.str_pool.len() as u32;
            self.str_pool.push(n.to_string());
            self.str_index.insert(n.to_string(), i);
        }
    }
    fn intern_str(&mut self, s: &str, _pos: Pos) -> Result<u32, String> {
        self.ensure_fixed_strings();
        if let Some(i) = self.str_index.get(s) { return Ok(*i); }
        if self.str_pool.len() >= 1024 {
            return Err(lerr("TEXT_LIMIT", 1, 1, "more than 1024 distinct Lua strings"));
        }
        let i = self.str_pool.len() as u32;
        self.str_pool.push(s.to_string());
        self.str_index.insert(s.to_string(), i);
        Ok(i)
    }
    fn intern_key(&mut self, s: &str) -> u32 {
        self.intern_str(s, Pos { line: 1, col: 1 }).unwrap_or(0)
    }
    fn build_pool_cells(&self) -> Vec<i32> {
        if self.str_pool.is_empty() { return Vec::new(); }
        let n = self.str_pool.len();
        let mut cells: Vec<i32> = Vec::new();
        cells.push(n as i32);
        let mut off: u32 = 0;
        for s in &self.str_pool {
            cells.push(off as i32);
            off += s.len() as u32;
        }
        cells.push(off as i32);
        let mut packed: Vec<u8> = Vec::new();
        for s in &self.str_pool { packed.extend_from_slice(s.as_bytes()); }
        while packed.len() % 4 != 0 { packed.push(0); }
        for chunk in packed.chunks(4) {
            let w = u32::from_le_bytes([chunk[0], chunk[1], chunk[2], chunk[3]]);
            cells.push(w as i32);
        }
        cells
    }
}

fn is_mt_field_name(n: &str) -> bool { n == "__index" || n == "__newindex" }

fn meta_value_id(
    e: &Expr,
    aliases: &HashMap<String, usize>,
    funcs_by_name: &HashMap<String, usize>,
) -> Option<usize> {
    match &e.k {
        LExpr::Func(id) => Some(*id),
        LExpr::Ident(n) => funcs_by_name.get(n).copied().or_else(|| aliases.get(n).copied()),
        _ => None,
    }
}

fn scan_mt_expr(
    e: &Expr,
    uses_mt: &mut bool,
    meta_ids: &mut std::collections::HashSet<usize>,
    aliases: &HashMap<String, usize>,
    funcs_by_name: &HashMap<String, usize>,
) {
    match &e.k {
        LExpr::Ident(_) | LExpr::Num(_) | LExpr::Bool(_) | LExpr::Str(_) | LExpr::Nil | LExpr::Func(_) => {}
        LExpr::Bin(_, a, b) | LExpr::Index(a, b) => {
            scan_mt_expr(a, uses_mt, meta_ids, aliases, funcs_by_name);
            scan_mt_expr(b, uses_mt, meta_ids, aliases, funcs_by_name);
        }
        LExpr::Un(_, a) => scan_mt_expr(a, uses_mt, meta_ids, aliases, funcs_by_name),
        LExpr::Field(a, _) => scan_mt_expr(a, uses_mt, meta_ids, aliases, funcs_by_name),
        LExpr::Call(callee, args) => {
            if matches!(&callee.k, LExpr::Ident(n) if n == "setmetatable") { *uses_mt = true; }
            scan_mt_expr(callee, uses_mt, meta_ids, aliases, funcs_by_name);
            for a in args { scan_mt_expr(a, uses_mt, meta_ids, aliases, funcs_by_name); }
        }
        LExpr::Table(fields) => {
            for (k, v) in fields {
                let mut is_mt_field = false;
                if let Some(ke) = k {
                    if let LExpr::Str(n) = &ke.k { if is_mt_field_name(n) { is_mt_field = true; } }
                    scan_mt_expr(ke, uses_mt, meta_ids, aliases, funcs_by_name);
                }
                if is_mt_field { if let Some(id) = meta_value_id(v, aliases, funcs_by_name) { meta_ids.insert(id); } }
                scan_mt_expr(v, uses_mt, meta_ids, aliases, funcs_by_name);
            }
        }
    }
}

fn scan_mt_stmts(
    stmts: &[LStmt],
    uses_mt: &mut bool,
    meta_ids: &mut std::collections::HashSet<usize>,
    aliases: &mut HashMap<String, usize>,
    funcs_by_name: &HashMap<String, usize>,
) {
    for st in stmts {
        match st {
            LStmt::Local(names, exprs) => {
                for (i, n) in names.iter().enumerate() {
                    if let Some(e) = exprs.get(i) {
                        if let Some(id) = meta_value_id(e, aliases, funcs_by_name) { aliases.insert(n.clone(), id); }
                    }
                }
                for e in exprs { scan_mt_expr(e, uses_mt, meta_ids, aliases, funcs_by_name); }
            }
            LStmt::LocalFunc(n, id) => { aliases.insert(n.clone(), *id); }
            LStmt::Assign(ts, vs) => {
                for (i, t) in ts.iter().enumerate() {
                    if let Some(v) = vs.get(i) {
                        let is_mt_target = match &t.k {
                            LExpr::Field(_, f) => is_mt_field_name(f),
                            LExpr::Index(_, k) => matches!(&k.k, LExpr::Str(n) if is_mt_field_name(n)),
                            _ => false,
                        };
                        if is_mt_target { if let Some(id) = meta_value_id(v, aliases, funcs_by_name) { meta_ids.insert(id); } }
                        if let LExpr::Ident(n) = &t.k {
                            if let Some(id) = meta_value_id(v, aliases, funcs_by_name) { aliases.insert(n.clone(), id); }
                        }
                    }
                    scan_mt_expr(t, uses_mt, meta_ids, aliases, funcs_by_name);
                }
                for v in vs { scan_mt_expr(v, uses_mt, meta_ids, aliases, funcs_by_name); }
            }
            LStmt::Call(e) => scan_mt_expr(e, uses_mt, meta_ids, aliases, funcs_by_name),
            LStmt::If(arms, eb) => {
                for (c, b) in arms {
                    scan_mt_expr(c, uses_mt, meta_ids, aliases, funcs_by_name);
                    scan_mt_stmts(b, uses_mt, meta_ids, aliases, funcs_by_name);
                }
                scan_mt_stmts(eb, uses_mt, meta_ids, aliases, funcs_by_name);
            }
            LStmt::While(c, b) => {
                scan_mt_expr(c, uses_mt, meta_ids, aliases, funcs_by_name);
                scan_mt_stmts(b, uses_mt, meta_ids, aliases, funcs_by_name);
            }
            LStmt::Repeat(b, c) => {
                scan_mt_stmts(b, uses_mt, meta_ids, aliases, funcs_by_name);
                scan_mt_expr(c, uses_mt, meta_ids, aliases, funcs_by_name);
            }
            LStmt::ForNum(_, a, b, stp, body) => {
                scan_mt_expr(a, uses_mt, meta_ids, aliases, funcs_by_name);
                scan_mt_expr(b, uses_mt, meta_ids, aliases, funcs_by_name);
                if let Some(x) = stp { scan_mt_expr(x, uses_mt, meta_ids, aliases, funcs_by_name); }
                scan_mt_stmts(body, uses_mt, meta_ids, aliases, funcs_by_name);
            }
            LStmt::ForGen(_, it, body) => {
                scan_mt_expr(it, uses_mt, meta_ids, aliases, funcs_by_name);
                scan_mt_stmts(body, uses_mt, meta_ids, aliases, funcs_by_name);
            }
            LStmt::Return(es) => for e in es { scan_mt_expr(e, uses_mt, meta_ids, aliases, funcs_by_name); },
            LStmt::Do(b) => scan_mt_stmts(b, uses_mt, meta_ids, aliases, funcs_by_name),
            LStmt::Break => {}
        }
    }
}

pub fn compile_lua(src: &str) -> Result<LuaOutput, String> {
    let prog = parse(src)?;
    let types = infer(&prog)?;
    let coro_ids = coro_targets(&prog);
    let uses_coro = !coro_ids.is_empty();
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
        str_pool: Vec::new(),
        str_index: HashMap::new(),
        pin: std::f32::consts::PI,
        uses_mt: false,
        uses_coro,
        coro_ids,
        yield_site: 0,
        meta_fn_ids: std::collections::HashSet::new(),
    };
    for f in &prog.funcs {
        l.defs.insert(f.id, f.clone());
        if let Some(n) = &f.name {
            l.funcs_by_name.insert(n.clone(), f.id);
        }
    }
    {
        let mut aliases: HashMap<String, usize> = HashMap::new();
        let fbn = l.funcs_by_name.clone();
        scan_mt_stmts(&prog.main, &mut l.uses_mt, &mut l.meta_fn_ids, &mut aliases, &fbn);
        for f in &prog.funcs {
            scan_mt_stmts(&f.body, &mut l.uses_mt, &mut l.meta_fn_ids, &mut aliases, &fbn);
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
        let st = ssaty(&ty, Pos { line: 1, col: 1 })?;
        l.tf_types.push(st);
        let tf_tag = if is_dyn_ty(&ty) {
            let tt = l.tf_types.len() as u32;
            l.tf_types.push(SsaTy::I32);
            Some(tt)
        } else { None };
        l.globals.insert(n, (tf, tf_tag, ty));
    }

    let init_id = l.funcs_by_name.get("init").cloned();
    let update_id = l.funcs_by_name.get("update").cloned();
    let mut init_body = prog.main.clone();
    if let Some(id) = init_id {
        if let Some(d) = l.defs.get(&id) { init_body.extend(d.body.clone()); }
    }
    l.plans.push(Plan { id: usize::MAX, name: "init".into(), params: vec![], own_params: vec![], caps: vec![], ret_ssa: SsaTy::Void, ret_lt: LTy::Void, ret_count: 0, ret_types: vec![], body: init_body, is_coro: false });
    let update_body = update_id.and_then(|id| l.defs.get(&id).map(|d| d.body.clone())).unwrap_or_default();
    l.plans.push(Plan { id: usize::MAX - 1, name: "update".into(), params: vec![], own_params: vec![], caps: vec![], ret_ssa: SsaTy::Void, ret_lt: LTy::Void, ret_count: 0, ret_types: vec![], body: update_body, is_coro: false });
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
    // Compute each coroutine body's fixed frame size with the exact formula
    // codegen uses, then patch the create-time marker constants.
    let mut fsizes: HashMap<usize, u32> = HashMap::new();
    for (p, f) in plans.iter().zip(functions.iter()) {
        if p.is_coro { fsizes.insert(p.id, ssa_frame_size(f)); }
    }
    for f in functions.iter_mut() {
        for b in f.blocks.iter_mut() {
            for inst in b.insts.iter_mut() {
                if let InstKind::Const(ConstVal::I32(v)) = &mut inst.kind {
                    if *v <= -1000000 {
                        let fid = (-*v - 1000000) as usize;
                        if let Some(fs) = fsizes.get(&fid) { *v = *fs as i32; }
                    }
                }
            }
        }
    }
    let module = Module {
        version: SSA_VERSION,
        entity_count: 0,
        tf_types: l.tf_types.clone(),
        drawq_count: 0,
        functions,
    };
    verify_to_string(&module)?;
    let mut gv: Vec<(u32, String, LTy)> = l.globals.iter().map(|(n, (tf, _, t))| (*tf, n.clone(), t.clone())).collect();
    gv.sort_by_key(|(tf, _, _)| *tf);
    let globals: Vec<(String, LTy)> = gv.into_iter().map(|(_, n, t)| (n, t)).collect();
    let pool_cells = l.build_pool_cells();
    Ok(LuaOutput { module, texts: l.texts.clone(), globals, pool_cells })
}

impl Lowerer {
    fn make_plan(&mut self, f: &FuncDef, closure: bool) -> Result<Plan, String> {
        let name = f.name.clone().unwrap_or_else(|| format!("closure_{}", f.id));
        let is_meta = self.meta_fn_ids.contains(&f.id);
        let is_coro = self.coro_ids.contains(&f.id);
        let ptys = self.types.params.get(&f.id).cloned().unwrap_or_default();
        let mut params = Vec::new();
        let mut own_params = Vec::new();
        for (i, pn) in f.params.iter().enumerate() {
            if is_coro {
                own_params.push(LTy::Dyn);
                params.push((pn.clone(), SsaTy::F32));
                params.push((format!("{}__tag", pn), SsaTy::I32));
                continue;
            }
            if is_meta {
                own_params.push(LTy::Dyn);
                params.push((pn.clone(), SsaTy::F32));
                params.push((format!("{}__tag", pn), SsaTy::I32));
                continue;
            }
            let ty = ptys.get(i).cloned().unwrap_or(LTy::Num);
            if !ty.is_runtime() {
                return Err(lerr("TYPE", f.pos.line, f.pos.col, format!("parameter '{}' has unsupported type {}", pn, ty.name())));
            }
            let ty = if is_dyn_ty(&ty) { LTy::Dyn } else { ty };
            own_params.push(ty.clone());
            if is_dyn_ty(&ty) {
                params.push((pn.clone(), SsaTy::F32));
                params.push((format!("{}__tag", pn), SsaTy::I32));
            } else {
                params.push((pn.clone(), ssaty(&ty, f.pos)?));
            }
        }
        let mut caps = Vec::new();
        if closure {
            let cps = self.types.caps.get(&f.id).cloned().unwrap_or_default();
            if is_meta && !cps.is_empty() {
                return Err(lerr("TYPE", f.pos.line, f.pos.col, "metamethod function cannot capture upvalues"));
            }
            for (cn, cty) in cps {
                let cty = if cty == LTy::Unknown { LTy::Num } else { cty };
                if !cty.is_runtime() {
                    return Err(lerr("UNSUPPORTED_UPVALUE", f.pos.line, f.pos.col, format!("captured '{}' has unsupported type {}", cn, cty.name())));
                }
                let cty = if is_dyn_ty(&cty) { LTy::Dyn } else { cty };
                caps.push((cn.clone(), cty.clone()));
                if is_dyn_ty(&cty) {
                    params.push((cn.clone(), SsaTy::F32));
                    params.push((format!("{}__tag", cn), SsaTy::I32));
                } else {
                    params.push((cn, ssaty(&cty, f.pos)?));
                }
            }
        }
        if is_meta {
            return Ok(Plan { id: f.id, name, params, own_params, caps, ret_ssa: SsaTy::Void, ret_lt: LTy::Void, ret_count: 2, ret_types: vec![LTy::Dyn, LTy::Dyn], body: f.body.clone(), is_coro });
        }
        let mut ret_types = self.types.ret_types_of(f.id);
        let mut ret_count = ret_types.len();
        let mut ret_lt = if ret_count == 1 { ret_types[0].clone() } else { LTy::Void };
        // A coroutine body that returns one dynamic/string/nil value uses the
        // multi-result buffer so the tag travels with the payload back to resume.
        if is_coro && ret_count == 1 && matches!(ret_lt, LTy::Dyn | LTy::Str | LTy::Nil) {
            ret_count = 2;
            ret_lt = LTy::Void;
            ret_types = vec![LTy::Dyn, LTy::Dyn];
        }
        let ret_ssa = if ret_count == 1 && ret_lt != LTy::Void && ret_lt != LTy::Unknown { ssaty(&ret_lt, f.pos)? } else { SsaTy::Void };
        Ok(Plan { id: f.id, name, params, own_params, caps, ret_ssa, ret_lt, ret_count, ret_types, body: f.body.clone(), is_coro })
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

fn ssa_frame_size(f: &Function) -> u32 {
    let mut reg_count = f.params.len() as u32;
    let mut max_phi = 0u32;
    for b in &f.blocks {
        let mut phis = 0u32;
        for inst in &b.insts {
            reg_count = reg_count.max(inst.dst + 1);
            if matches!(inst.kind, InstKind::Phi { .. }) { phis += 1; }
        }
        max_phi = max_phi.max(phis);
        match &b.term {
            Term::CondBr { cond, .. } => reg_count = reg_count.max(*cond + 1),
            Term::Ret(Some(r)) => reg_count = reg_count.max(*r + 1),
            _ => {}
        }
    }
    reg_count + max_phi.max(1) + 2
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
    ret_count: usize,
    ret_types: Vec<LTy>,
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
    fn const_bits(&mut self, bits: u32) -> Result<Reg, String> {
        let r = self.emit(SsaTy::F32, InstKind::Const(ConstVal::F32(bits)))?;
        self.canon_ok.insert(r);
        Ok(r)
    }
    fn nil_val(&mut self) -> Result<Val, String> {
        let tag = self.const_i32(TAG_NIL)?;
        let pay = self.const_bits(0)?;
        Ok(Val::Dyn { tag, pay })
    }
    fn raw_to_f32(&mut self, r: Reg) -> Result<Reg, String> {
        let (o, _) = self.emit_builtin("lua_raw", vec![r], SsaTy::F32)?;
        Ok(o)
    }
    fn materialize(&mut self, v: &Val, pos: Pos) -> Result<(Reg, Reg), String> {
        match v {
            Val::Dyn { tag, pay } => Ok((*tag, *pay)),
            Val::Str(st) => {
                let idx = self.l.intern_str(st, pos)?;
                let pay = self.const_bits(idx)?;
                let tag = self.const_i32(TAG_STR)?;
                Ok((tag, pay))
            }
            Val::Reg(r, LTy::Num) => {
                let tag = self.const_i32(TAG_NUM)?;
                let pay = self.canon_reg(*r, SsaTy::F32)?;
                Ok((tag, pay))
            }
            Val::Reg(r, LTy::Str) => {
                let tag = self.const_i32(TAG_STR)?;
                let pay = self.canon_reg(*r, SsaTy::F32)?;
                Ok((tag, pay))
            }
            Val::Reg(r, LTy::Bool) => {
                let tag = self.const_i32(TAG_BOOL)?;
                let pay = self.raw_to_f32(*r)?;
                Ok((tag, pay))
            }
            Val::Reg(r, LTy::Table) => {
                let tag = self.const_i32(TAG_TABLE)?;
                let pay = self.raw_to_f32(*r)?;
                Ok((tag, pay))
            }
            Val::Closure(id, _) => {
                let tag = self.const_i32(TAG_FN)?;
                let fi = self.l.func_index.get(id).copied().unwrap_or(*id) as u32;
                let payload = if self.l.meta_fn_ids.contains(id) { fi | 0x40000000 } else { fi };
                let pay = self.const_bits(payload)?;
                Ok((tag, pay))
            }
            Val::Reg(r, _) => {
                let tag = self.const_i32(TAG_NIL)?;
                let pay = self.raw_to_f32(*r)?;
                Ok((tag, pay))
            }
            Val::Void => Err(lerr("TYPE", pos.line, pos.col, "void has no value")),
            Val::Wrap(_) => Err(lerr("UNSUPPORTED_CALL", pos.line, pos.col, "wrapped coroutine must be called directly")),
        }
    }
    fn unwrap_num(&mut self, v: &Val, pos: Pos) -> Result<Reg, String> {
        match v {
            Val::Reg(r, LTy::Num) => Ok(*r),
            Val::Dyn { tag, pay } => {
                let (r, _) = self.emit_builtin("lua_to_num", vec![*tag, *pay], SsaTy::F32)?;
                Ok(r)
            }
            _ => Err(lerr("TYPE", pos.line, pos.col, "expected number")),
        }
    }
    fn unwrap_bool(&mut self, v: &Val, pos: Pos) -> Result<Reg, String> {
        match v {
            Val::Reg(r, LTy::Bool) => Ok(*r),
            Val::Dyn { tag, pay } => {
                let (r, _) = self.emit_builtin("lua_truthy", vec![*tag, *pay], SsaTy::Bool)?;
                Ok(r)
            }
            _ => Err(lerr("TYPE", pos.line, pos.col, "expected truth value")),
        }
    }
    fn table_payload(&mut self, v: &Val, pos: Pos) -> Result<Reg, String> {
        match v {
            Val::Reg(r, LTy::Table) => Ok(*r),
            Val::Dyn { tag, pay } => {
                self.emit_check_table(*tag, pos)?;
                Ok(*pay)
            }
            Val::Str(_) => Err(lerr("TYPE", pos.line, pos.col, "attempt to index a string")),
            _ => Err(lerr("TYPE", pos.line, pos.col, "attempt to index a non-table")),
        }
    }
    fn emit_builtin(&mut self, name: &str, args: Vec<Reg>, ty: SsaTy) -> Result<(Reg, Option<Val>), String> {
        let dst = self.emit(ty, InstKind::Builtin { name: name.into(), args })?;
        Ok((dst, if ty == SsaTy::Void { None } else { Some(Val::Reg(dst, match ty { SsaTy::F32 => LTy::Num, SsaTy::Bool => LTy::Bool, SsaTy::Handle => LTy::Table, _ => LTy::Num })) }))
    }
    fn bool_reg(&mut self, v: &Val, pos: Pos) -> Result<Reg, String> { self.unwrap_bool(v, pos) }
    fn num_reg(&mut self, v: &Val, pos: Pos) -> Result<Reg, String> { self.unwrap_num(v, pos) }
    fn table_reg(&mut self, v: &Val, pos: Pos) -> Result<Reg, String> {
        match v {
            Val::Reg(r, LTy::Table) => Ok(*r),
            Val::Dyn { .. } => self.table_payload(v, pos),
            _ => Err(lerr("TYPE", pos.line, pos.col, "expected table handle register")),
        }
    }
    fn emit_check_table(&mut self, tag: Reg, pos: Pos) -> Result<(), String> {
        if self.l.uses_mt {
            let l = self.const_i32(pos.line as i32)?;
            let c = self.const_i32(pos.col as i32)?;
            self.emit_builtin("lua_mt_check_table", vec![tag, l, c], SsaTy::Void)?;
            return Ok(());
        }
        if pos.line <= 255 && pos.col <= 255 {
            let name = format!("lua_check_table_pos_{}_{}", pos.line, pos.col);
            self.emit_builtin(&name, vec![tag], SsaTy::Void)?;
        } else {
            let l = self.const_i32(pos.line as i32)?;
            let c = self.const_i32(pos.col as i32)?;
            self.emit_builtin("lua_check_table_long", vec![tag, l, c], SsaTy::Void)?;
        }
        Ok(())
    }
    fn emit_error_value(&mut self, tag: Reg, pay: Reg, level: i32, pos: Pos) -> Result<(), String> {
        let lv = self.const_i32(level)?;
        if pos.line <= 255 && pos.col <= 255 {
            let name = format!("lua_error_pos_{}_{}", pos.line, pos.col);
            self.emit_builtin(&name, vec![tag, pay, lv], SsaTy::Void)?;
        } else {
            let l = self.const_i32(pos.line as i32)?;
            let c = self.const_i32(pos.col as i32)?;
            self.emit_builtin("lua_error_long", vec![tag, pay, lv, l, c], SsaTy::Void)?;
        }
        Ok(())
    }
    fn emit_call_non_function(&mut self, v: &Val, pos: Pos) -> Result<(), String> {
        let (tag, pay) = self.materialize(v, pos)?;
        if pos.line <= 255 && pos.col <= 255 {
            let name = format!("lua_call_non_function_pos_{}_{}", pos.line, pos.col);
            self.emit_builtin(&name, vec![tag, pay], SsaTy::Void)?;
        } else {
            let l = self.const_i32(pos.line as i32)?;
            let c = self.const_i32(pos.col as i32)?;
            self.emit_builtin("lua_call_non_function_long", vec![tag, pay, l, c], SsaTy::Void)?;
        }
        Ok(())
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
        let Some((tf, tf_tag, ty)) = self.l.globals.get(name).cloned() else {
            if self.l.funcs_by_name.contains_key(name) {
                return Err(lerr("UNSUPPORTED_CLOSURE_VALUE", pos.line, pos.col, format!("function '{}' used as a value", name)));
            }
            return Err(lerr("UNDEFINED", pos.line, pos.col, format!("undefined global '{}'", name)));
        };
        if is_dyn_ty(&ty) {
            let pay = self.emit(SsaTy::F32, InstKind::GlobalLoad { tf })?;
            let tag = self.emit(SsaTy::I32, InstKind::GlobalLoad { tf: tf_tag.unwrap() })?;
            return Ok(Val::Dyn { tag, pay });
        }
        let sty = ssaty(&ty, pos)?;
        let r = self.emit(sty, InstKind::GlobalLoad { tf })?;
        Ok(Val::Reg(r, ty))
    }
    fn global_store(&mut self, name: &str, v: &Val, pos: Pos) -> Result<(), String> {
        let Some((tf, tf_tag, ty)) = self.l.globals.get(name).cloned() else {
            return Err(lerr("UNDEFINED", pos.line, pos.col, format!("undefined global '{}'", name)));
        };
        if is_dyn_ty(&ty) {
            let (tag, pay) = self.materialize(v, pos)?;
            let pay = if matches!(v, Val::Dyn { .. } | Val::Reg(_, LTy::Num) | Val::Str(_)) { pay } else { pay };
            self.emit(SsaTy::Void, InstKind::GlobalStore { tf, val: pay })?;
            self.emit(SsaTy::Void, InstKind::GlobalStore { tf: tf_tag.unwrap(), val: tag })?;
            return Ok(());
        }
        let Val::Reg(r, vt) = v else {
            return Err(lerr("TYPE", pos.line, pos.col, format!("cannot assign dynamic value to global '{}' of type {}", name, ty.name())));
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
        let mut uniq: Vec<(Reg, SsaTy)> = Vec::new();
        for (r, ty) in regs {
            if seen.insert(r) { uniq.push((r, ty)); }
        }
        // Deterministic emit order: scopes are HashMaps, so values() order is
        // not stable across processes; the cart bytes (and AOT cart hash) must be.
        uniq.sort_by_key(|(r, _)| *r);
        for (r, ty) in uniq { self.emit_keep(r, ty)?; }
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
        let mut slot: u32 = 0;
        for oty in &p.own_params {
            if is_dyn_ty(oty) {
                let pay = slot; let tag = slot + 1;
                slot += 2;
                // find the matching own param name: payload param precedes tag
                // caller sets below via name scan
                let _ = (pay, tag);
            } else { slot += 1; }
        }
        let mut slot: u32 = 0;
        let mut own_i: usize = 0;
        while own_i < p.own_params.len() {
            let oty = &p.own_params[own_i];
            if is_dyn_ty(oty) {
                let (pn, _) = &p.params[slot as usize];
                let pay = slot;
                let tag = slot + 1;
                scopes[0].insert(pn.clone(), Val::Dyn { tag, pay });
                slot += 2;
            } else {
                let (pn, sty) = &p.params[slot as usize];
                let lty = match sty { SsaTy::F32 => LTy::Num, SsaTy::Bool => LTy::Bool, SsaTy::Handle => LTy::Table, _ => LTy::Num };
                scopes[0].insert(pn.clone(), Val::Reg(slot, lty));
                slot += 1;
            }
            own_i += 1;
        }
        for (cn, cty) in &p.caps {
            if is_dyn_ty(cty) {
                let (pn, _) = &p.params[slot as usize];
                let pay = slot; let tag = slot + 1;
                scopes[0].insert(pn.clone(), Val::Dyn { tag, pay });
                slot += 2;
            } else {
                let (pn, sty) = &p.params[slot as usize];
                let lty = match sty { SsaTy::F32 => LTy::Num, SsaTy::Bool => LTy::Bool, SsaTy::Handle => LTy::Table, _ => LTy::Num };
                scopes[0].insert(pn.clone(), Val::Reg(slot, lty));
                slot += 1;
            }
            let _ = cn;
        }
        let mut f = FnLower {
            l: self,
            b,
            scopes,
            ret_lt: p.ret_lt.clone(),
            ret_ssa: p.ret_ssa,
            ret_count: p.ret_count,
            ret_types: p.ret_types.clone(),
            extra_regs: HashMap::new(),
            loop_depth: 0,
            canon_ok: std::collections::HashSet::new(),
        };
        f.push_scope();
        if p.id == usize::MAX && f.l.uses_coro {
            f.emit_builtin("lua_coro_regs", vec![], SsaTy::Void)?;
            let spos = Pos { line: 1, col: 1 };
            let si = f.l.intern_str("suspended", spos)? as i32;
            let ri = f.l.intern_str("running", spos)? as i32;
            let ni = f.l.intern_str("normal", spos)? as i32;
            let di = f.l.intern_str("dead", spos)? as i32;
            let sreg = f.const_i32(si)?;
            let rreg = f.const_i32(ri)?;
            let nreg = f.const_i32(ni)?;
            let dreg = f.const_i32(di)?;
            f.emit_builtin("lua_coro_keys", vec![sreg, rreg, nreg, dreg], SsaTy::Void)?;
        }
        if p.id == usize::MAX && f.l.uses_mt {
            f.emit_builtin("lua_mt_regs", vec![], SsaTy::Void)?;
            let ipos = Pos { line: 1, col: 1 };
            let ii = f.l.intern_str("__index", ipos)? as i32;
            let ni = f.l.intern_str("__newindex", ipos)? as i32;
            let iir = f.const_i32(ii)?;
            let nir = f.const_i32(ni)?;
            f.emit_builtin("lua_mt_keys", vec![iir, nir], SsaTy::Void)?;
        }
        if p.ret_count >= 2 {
            f.emit_builtin("lua_reset", vec![], SsaTy::Void)?;
        }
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
        // Yield statements: bare call, `local ... = yield(...)`, or assignment
        // to identifiers. The resume point and live-register spill are handled
        // by the runtime selector using this source position and site id.
        match s {
            LStmt::Call(e) if is_yield_expr(e) => {
                self.lower_yield_stmt(e, None, None)?;
                return Ok(());
            }
            LStmt::Local(names, exprs) if exprs.len() == 1 && is_yield_expr(&exprs[0]) => {
                self.lower_yield_stmt(&exprs[0], Some(names), None)?;
                return Ok(());
            }
            LStmt::Assign(ts, vs) if vs.len() == 1 && is_yield_expr(&vs[0]) => {
                self.lower_yield_stmt(&vs[0], None, Some(ts))?;
                return Ok(());
            }
            _ => {}
        }
        match s {
            LStmt::Local(names, exprs) => {
                let vals = self.lower_value_list(exprs)?;
                for (i, n) in names.iter().enumerate() {
                    let v = if let Some(v) = vals.get(i) { v.clone() } else { self.nil_val()? };
                    self.declare(n, v);
                }
            }
            LStmt::LocalFunc(n, id) => {
                let v = self.make_closure(*id)?;
                self.declare(n, v);
            }
            LStmt::Assign(ts, vs) => {
                let vals = self.lower_value_list(vs)?;
                for (i, t) in ts.iter().enumerate() {
                    let v = if let Some(v) = vals.get(i) { v.clone() } else { self.nil_val()? };
                    match &t.k {
                        LExpr::Ident(n) => {
                            if self.lookup(n).is_some() {
                                self.set_existing(n, v.clone());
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
            LStmt::Return(exprs) => {
                if self.ret_count >= 2 {
                    let vals = self.lower_value_list(exprs)?;
                    self.emit_builtin("lua_reset", vec![], SsaTy::Void)?;
                    for i in 0..self.ret_count {
                        let v = if let Some(v) = vals.get(i) { v.clone() } else { self.nil_val()? };
                        let p = exprs.get(i).map(|e| e.pos).unwrap_or(Pos { line: 1, col: 1 });
                        let (tag, pay) = self.materialize(&v, p)?;
                        self.emit_builtin("lua_ret_push", vec![tag, pay], SsaTy::Void)?;
                    }
                    self.b.term(Term::Ret(None))?;
                } else if self.ret_ssa == SsaTy::Void {
                    if !exprs.is_empty() {
                        return Err(lerr("UNSUPPORTED_RETURN", exprs[0].pos.line, exprs[0].pos.col, "init/update or void function cannot return a value"));
                    }
                    self.b.term(Term::Ret(None))?;
                } else {
                    let Some(e) = exprs.first() else { return Err(lerr("TYPE", 1, 1, "function with a value result needs return value")) };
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

    fn lower_value_list(&mut self, exprs: &[Expr]) -> Result<Vec<Val>, String> {
        let mut vals = Vec::new();
        for (i, e) in exprs.iter().enumerate() {
            if i + 1 == exprs.len() {
                vals.extend(self.lower_expr_multi(e)?);
            } else {
                vals.push(self.lower_expr(e)?);
            }
        }
        Ok(vals)
    }
    fn read_result_values(&mut self, n: usize) -> Result<Vec<Val>, String> {
        let mut out = Vec::new();
        for i in 0..n {
            let idx = self.const_i32(i as i32)?;
            let (pay, _) = self.emit_builtin("lua_res_get_pay", vec![idx], SsaTy::F32)?;
            let (tag, _) = self.emit_builtin("lua_res_get_tag", vec![idx], SsaTy::I32)?;
            out.push(Val::Dyn { tag, pay });
        }
        Ok(out)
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
        let mods = self.modified_vars(body);
        for n in &mods {
            if let Some(Val::Str(st)) = self.lookup(n) {
                let idx = self.l.intern_str(&st, Pos { line: 1, col: 1 })?;
                let r = self.const_bits(idx)?;
                self.set_existing(n, Val::Reg(r, LTy::Str));
            }
        }
        let pre = self.scopes.clone();
        let pre_bb = self.b.cur_block().ok_or("E_LUA_LOWER: unreachable while")?;
        let header = self.b.new_block();
        self.b.term(Term::Br(header))?;
        self.b.switch(header);
        self.scopes = pre.clone();
        let mut phis: Vec<(String, Reg, LTy)> = Vec::new();
        for n in &mods {
            let (r, ty) = match self.lookup(n) {
                Some(Val::Reg(r, ty)) => (r, ty),
                Some(Val::Str(st)) => {
                    let idx = self.l.intern_str(&st, Pos { line: 1, col: 1 })?;
                    let r = self.const_bits(idx)?;
                    self.set_existing(n, Val::Reg(r, LTy::Str));
                    (r, LTy::Str)
                }
                _ => return Err(format!("E_LUA_TYPE: loop mutates compile-time value '{}'", n)),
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
        let mods = self.modified_vars(body);
        for n in &mods {
            if let Some(Val::Str(st)) = self.lookup(n) {
                let idx = self.l.intern_str(&st, Pos { line: 1, col: 1 })?;
                let r = self.const_bits(idx)?;
                self.set_existing(n, Val::Reg(r, LTy::Str));
            }
        }
        let pre = self.scopes.clone();
        let pre_bb = self.b.cur_block().ok_or("E_LUA_LOWER: unreachable repeat")?;
        let header = self.b.new_block();
        self.b.term(Term::Br(header))?;
        self.b.switch(header);
        self.scopes = pre.clone();
        let mut phis: Vec<(String, Reg, LTy)> = Vec::new();
        for n in &mods {
            let (r, ty) = match self.lookup(n) {
                Some(Val::Reg(r, ty)) => (r, ty),
                Some(Val::Str(st)) => {
                    let idx = self.l.intern_str(&st, Pos { line: 1, col: 1 })?;
                    let r = self.const_bits(idx)?;
                    self.set_existing(n, Val::Reg(r, LTy::Str));
                    (r, LTy::Str)
                }
                _ => return Err(format!("E_LUA_TYPE: repeat mutates compile-time value '{}'", n)),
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
        let mods = self.modified_vars(body);
        for n in &mods {
            if let Some(Val::Str(st)) = self.lookup(n) {
                let idx = self.l.intern_str(&st, Pos { line: 1, col: 1 })?;
                let r = self.const_bits(idx)?;
                self.set_existing(n, Val::Reg(r, LTy::Str));
            }
        }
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
        let pre_bb = self.b.cur_block().ok_or("E_LUA_LOWER: unreachable for")?;
        let header = self.b.new_block();
        self.b.term(Term::Br(header))?;
        self.b.switch(header);
        self.scopes = pre.clone();
        // i0 phi
        let i_phi = self.emit(SsaTy::F32, InstKind::Phi { incoming: vec![(pre_bb, ar)] })?;
        let mut phis: Vec<(String, Reg, LTy)> = Vec::new();
        for n in &mods {
            let (r, ty) = match self.lookup(n) {
                Some(Val::Reg(r, ty)) => (r, ty),
                Some(Val::Str(st)) => {
                    let idx = self.l.intern_str(&st, Pos { line: 1, col: 1 })?;
                    let r = self.const_bits(idx)?;
                    self.set_existing(n, Val::Reg(r, LTy::Str));
                    (r, LTy::Str)
                }
                _ => return Err(format!("E_LUA_TYPE: for loop mutates compile-time value '{}'", n)),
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
        let (tag, pay) = self.materialize(val, pos)?;
        let pay = match val { Val::Reg(_, LTy::Num) => self.canon_reg(pay, SsaTy::F32)?, _ => pay };
        let uses_mt = self.l.uses_mt;
        if uses_mt {
            let l = self.const_i32(pos.line as i32)?;
            let c = self.const_i32(pos.col as i32)?;
            match key {
                Val::Str(s) => {
                    let ki = self.l.intern_str(s, pos)? as i32;
                    let kid = self.const_i32(ki)?;
                    self.emit_builtin("lua_mt_set_str", vec![h, kid, tag, pay, l, c], SsaTy::Void)?;
                }
                Val::Reg(kr, LTy::Num) => {
                    let kr = self.canon_reg(*kr, SsaTy::F32)?;
                    self.emit_builtin("lua_mt_set_num", vec![h, kr, tag, pay, l, c], SsaTy::Void)?;
                }
                Val::Reg(kr, LTy::Str) => {
                    let kr = self.canon_reg(*kr, SsaTy::F32)?;
                    self.emit_builtin("lua_mt_set_str", vec![h, kr, tag, pay, l, c], SsaTy::Void)?;
                }
                Val::Dyn { .. } => {
                    let kr = self.num_reg(key, pos)?;
                    let kr = self.canon_reg(kr, SsaTy::F32)?;
                    self.emit_builtin("lua_mt_set_num", vec![h, kr, tag, pay, l, c], SsaTy::Void)?;
                }
                _ => return Err(lerr("TYPE", pos.line, pos.col, "table key must be a number or string")),
            }
            return Ok(());
        }
        match key {
            Val::Str(s) => {
                let ki = self.l.intern_str(s, pos)? as i32;
                let kid = self.const_i32(ki)?;
                self.emit_builtin("lua_table_set_str_tag", vec![h, kid, pay, tag], SsaTy::Void)?;
            }
            Val::Reg(kr, LTy::Num) => {
                let kr = self.canon_reg(*kr, SsaTy::F32)?;
                self.emit_builtin("lua_table_set_num_tag", vec![h, kr, pay, tag], SsaTy::Void)?;
            }
            Val::Reg(kr, LTy::Str) => {
                let kr = self.canon_reg(*kr, SsaTy::F32)?;
                self.emit_builtin("lua_table_set_str_tag", vec![h, kr, pay, tag], SsaTy::Void)?;
            }
            Val::Dyn { .. } => {
                let kr = self.num_reg(key, pos)?;
                let kr = self.canon_reg(kr, SsaTy::F32)?;
                self.emit_builtin("lua_table_set_num_tag", vec![h, kr, pay, tag], SsaTy::Void)?;
            }
            _ => return Err(lerr("TYPE", pos.line, pos.col, "table key must be a number or string")),
        }
        Ok(())
    }

    fn table_get(&mut self, base: &Expr, key: &Expr, field: Option<&str>, pos: Pos) -> Result<Val, String> {
        let bv = self.lower_expr(base)?;
        let h = self.table_payload(&bv, base.pos)?;
        let (name, kid, str_key): (&str, Reg, bool) = if let Some(f) = field {
            let ki = self.l.intern_str(f, base.pos)? as i32;
            ("str", self.const_i32(ki)?, true)
        } else {
            let kv = self.lower_expr(key)?;
            match kv {
                Val::Str(s) => {
                    let ki = self.l.intern_str(&s, key.pos)? as i32;
                    ("str", self.const_i32(ki)?, true)
                }
                Val::Reg(kr, LTy::Num) => {
                    let kr = self.canon_reg(kr, SsaTy::F32)?;
                    ("num", kr, false)
                }
                Val::Reg(kr, LTy::Str) => {
                    let kr = self.canon_reg(kr, SsaTy::F32)?;
                    ("str", kr, true)
                }
                Val::Dyn { .. } => {
                    let kr = self.num_reg(&kv, key.pos)?;
                    let kr = self.canon_reg(kr, SsaTy::F32)?;
                    ("num", kr, false)
                }
                _ => return Err(lerr("TYPE", key.pos.line, key.pos.col, "table key must be a number or string")),
            }
        };
        let _ = str_key;
        if self.l.uses_mt {
            let l = self.const_i32(pos.line as i32)?;
            let c = self.const_i32(pos.col as i32)?;
            let (pay_b, tag_b) = if name == "str" {
                ("lua_mt_get_str_pay", "lua_mt_get_str_tag")
            } else { ("lua_mt_get_num_pay", "lua_mt_get_num_tag") };
            let (pay, _) = self.emit_builtin(pay_b, vec![h, kid, l, c], SsaTy::F32)?;
            let (tag, _) = self.emit_builtin(tag_b, vec![h, kid, l, c], SsaTy::I32)?;
            return Ok(Val::Dyn { tag, pay });
        }
        let (pay_b, tag_b) = if name == "str" {
            ("lua_table_get_str_pay", "lua_table_get_str_tag")
        } else { ("lua_table_get_num_pay", "lua_table_get_num_tag") };
        let (pay, _) = self.emit_builtin(pay_b, vec![h, kid], SsaTy::F32)?;
        let (tag, _) = self.emit_builtin(tag_b, vec![h, kid], SsaTy::I32)?;
        Ok(Val::Dyn { tag, pay })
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
            LExpr::Str(s) => { let _ = self.l.intern_str(s, e.pos)?; Ok(Val::Str(s.clone())) }
            LExpr::Nil => self.nil_val(),
            LExpr::Ident(n) => {
                if let Some(v) = self.lookup(n) { return Ok(v); }
                if n == "math" || n == "string" { return Err(lerr("UNSUPPORTED_CALL", e.pos.line, e.pos.col, "library must be called as a member")); }
                if let Some(&id) = self.l.funcs_by_name.get(n) {
                    return Ok(Val::Closure(id, vec![]));
                }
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
                            Val::Reg(p, LTy::Str) => {
                                let p = self.canon_reg(p, SsaTy::F32)?;
                                let (r, _) = self.emit_builtin("lua_str_len", vec![p], SsaTy::F32)?;
                                Ok(Val::Reg(r, LTy::Num))
                            }
                            Val::Dyn { tag, pay } => {
                                let (r, _) = self.emit_builtin("lua_len", vec![tag, pay], SsaTy::F32)?;
                                Ok(Val::Reg(r, LTy::Num))
                            }
                            _ => Err(lerr("TYPE", x.pos.line, x.pos.col, "'#' needs a table or string")),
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
                        let av = self.lower_expr(a)?;
                        let bv = self.lower_expr(b)?;
                        // Keep the existing named gap for an unknown table-loaded
                        // value (the old dynamic_string/dynerr compile fixtures).
                        if matches!(av, Val::Dyn { .. }) || matches!(bv, Val::Dyn { .. }) {
                            return Err(lerr("UNSUPPORTED_DYNAMIC_STRING", e.pos.line, e.pos.col, "concatenation of runtime strings is not supported (dynamic strings are a named gap)"));
                        }
                        if let (Val::Str(sa), Val::Str(sb)) = (&av, &bv) {
                            let together = format!("{}{}", sa, sb);
                            let _ = self.l.intern_str(&together, e.pos)?;
                            return Ok(Val::Str(together));
                        }
                        let (at, ap) = self.materialize(&av, a.pos)?;
                        let (bt, bp) = self.materialize(&bv, b.pos)?;
                        let l = self.const_i32(e.pos.line as i32)?;
                        let c = self.const_i32(e.pos.col as i32)?;
                        let (r, _) = self.emit_builtin("lua_str_concat", vec![at, ap, bt, bp, l, c], SsaTy::F32)?;
                        Ok(Val::Reg(r, LTy::Str))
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
                        let cmp = match op.as_str() { "<" => CmpOp::Lt, ">" => CmpOp::Gt, "<=" => CmpOp::Le, _ => CmpOp::Ge };
                        let both_num = matches!((&av, &bv), (Val::Reg(_, LTy::Num), Val::Reg(_, LTy::Num)));
                        if !both_num {
                            let (at, ap) = self.materialize(&av, a.pos)?;
                            let (bt, bp) = self.materialize(&bv, b.pos)?;
                            let (cr, _) = self.emit_builtin("lua_str_cmp", vec![at, ap, bt, bp], SsaTy::I32)?;
                            let z = self.const_i32(0)?;
                            let r = self.emit(SsaTy::Bool, InstKind::Cmp { op: cmp, lhs: cr, rhs: z })?;
                            return Ok(Val::Reg(r, LTy::Bool));
                        }
                        let ar = self.num_reg(&av, a.pos)?;
                        let br = self.num_reg(&bv, b.pos)?;
                        let r = self.emit(SsaTy::Bool, InstKind::Cmp { op: cmp, lhs: ar, rhs: br })?;
                        Ok(Val::Reg(r, LTy::Bool))
                    }
                    "==" | "~=" => {
                        let av = self.lower_expr(a)?;
                        let bv = self.lower_expr(b)?;
                        let is_eq = op == "==";
                        if let (Val::Str(sa), Val::Str(sb)) = (&av, &bv) {
                            return self.const_bool(if is_eq { sa == sb } else { sa != sb });
                        }
                        if matches!(av, Val::Str(_)) || matches!(bv, Val::Str(_)) {
                            let (at, ap) = self.materialize(&av, a.pos)?;
                            let (bt, bp) = self.materialize(&bv, b.pos)?;
                            let (cr, _) = self.emit_builtin("lua_str_cmp", vec![at, ap, bt, bp], SsaTy::I32)?;
                            let z = self.const_i32(0)?;
                            let c = self.emit(SsaTy::Bool, InstKind::Cmp { op: if is_eq { CmpOp::Eq } else { CmpOp::Ne }, lhs: cr, rhs: z })?;
                            return Ok(Val::Reg(c, LTy::Bool));
                        }
                        let cmp = if is_eq { CmpOp::Eq } else { CmpOp::Ne };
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
                            _ => {
                                let (at, ap) = self.materialize(&av, a.pos)?;
                                let (bt, bp) = self.materialize(&bv, b.pos)?;
                                let (er, _) = self.emit_builtin("lua_val_eq", vec![at, ap, bt, bp], SsaTy::Bool)?;
                                if is_eq { Ok(Val::Reg(er, LTy::Bool)) } else {
                                    let f = self.const_bool(false)?;
                                    let fr = self.bool_reg(&f, a.pos)?;
                                    let r = self.emit(SsaTy::Bool, InstKind::Cmp { op: CmpOp::Eq, lhs: er, rhs: fr })?;
                                    Ok(Val::Reg(r, LTy::Bool))
                                }
                            }
                        }
                    }
                    _ => Err(lerr("UNSUPPORTED_OP", e.pos.line, e.pos.col, format!("operator '{}' unsupported", op))),
                }
            }
            LExpr::Index(base, idx) => self.table_get(base, idx, None, e.pos),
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
                self.table_get(base, e, Some(field), e.pos)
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
            LExpr::Call(callee, args) => {
                if let Some(name) = expr_call_name(callee) {
                    if name == "pcall" || name == "xpcall" || name == "assert" {
                        let vals = self.lower_expr_multi(e)?;
                        return Ok(vals.into_iter().next().unwrap_or(Val::Void));
                    }
                    if name == "error" {
                        self.lower_error_call(args, callee.pos)?;
                        return Ok(Val::Void);
                    }
                }
                self.lower_call(callee, args, e.pos)
            }
        }
    }

    fn lower_expr_multi(&mut self, e: &Expr) -> Result<Vec<Val>, String> {
        if let LExpr::Call(callee, args) = &e.k {
            if let Some(name) = expr_call_name(callee) {
                if name == "pcall" { return self.lower_pcall(args, callee.pos); }
                if name == "xpcall" { return self.lower_xpcall(args, callee.pos); }
                if name == "assert" { return self.lower_assert_multi(args, callee.pos); }
                if name == "error" { self.lower_error_call(args, callee.pos)?; return Ok(Vec::new()); }
                if name == "coroutine.resume" { return self.lower_coro_resume_builtin(args, callee.pos, "lua_coro_resume", None); }
                if let LExpr::Ident(n) = &callee.k {
                    if let Some(Val::Wrap(h)) = self.lookup(n) {
                        return self.lower_coro_resume_builtin(args, e.pos, "lua_coro_wrap_call", Some(h));
                    }
                }
                if let Some((fid, _caps)) = self.resolve_named_callee(&name) {
                    if let Some(plan) = self.l.plans.iter().find(|p| p.id == fid).cloned() {
                        if plan.ret_count >= 2 {
                            let _ = self.lower_call(callee, args, e.pos)?;
                            return self.read_result_values(plan.ret_count);
                        }
                    }
                }
            }
        }
        Ok(vec![self.lower_expr(e)?])
    }

    fn resolve_named_callee(&self, name: &str) -> Option<(usize, Option<Vec<Val>>)> {
        if let Some(Val::Closure(id, captured)) = self.lookup(name) {
            Some((id, Some(captured)))
        } else if let Some(&id) = self.l.funcs_by_name.get(name) {
            Some((id, None))
        } else {
            None
        }
    }

    fn truthy_reg(&mut self, v: &Val, pos: Pos) -> Result<Reg, String> {
        match v {
            Val::Reg(_, LTy::Bool) => self.bool_reg(v, pos),
            Val::Dyn { .. } => self.bool_reg(v, pos),
            _ => {
                let (t, p) = self.materialize(v, pos)?;
                let (r, _) = self.emit_builtin("lua_truthy", vec![t, p], SsaTy::Bool)?;
                Ok(r)
            }
        }
    }

    fn lower_error_call(&mut self, args: &[Expr], pos: Pos) -> Result<(), String> {
        if args.is_empty() || args.len() > 2 {
            return Err(lerr("ARITY", pos.line, pos.col, "error takes 1 or 2 args"));
        }
        let v = self.lower_expr(&args[0])?;
        if matches!(v, Val::Reg(_, LTy::Bool) | Val::Closure(_, _)) {
            return Err(lerr("UNSUPPORTED_ERROR_VALUE", args[0].pos.line, args[0].pos.col, "error value must be a string constant, number, table or nil"));
        }
        let (tag, pay) = self.materialize(&v, args[0].pos)?;
        let level = if args.len() == 2 { self.const_num_lit(&args[1])? as i32 } else { 1 };
        self.emit_error_value(tag, pay, level, pos)
    }

    fn lower_assert_multi(&mut self, args: &[Expr], pos: Pos) -> Result<Vec<Val>, String> {
        if args.is_empty() {
            return Err(lerr("ARITY", pos.line, pos.col, "assert takes at least 1 arg"));
        }
        let mut vals = Vec::new();
        for a in args { vals.push(self.lower_expr(a)?); }
        let cr = self.truthy_reg(&vals[0], args[0].pos)?;
        let ok_bb = self.b.new_block();
        let err_bb = self.b.new_block();
        self.b.term(Term::CondBr { cond: cr, then_bb: ok_bb, else_bb: err_bb })?;
        self.b.switch(err_bb);
        let msg_pos = args.get(1).map(|e| e.pos).unwrap_or(pos);
        let msg = if args.len() > 1 {
            vals[1].clone()
        } else {
            let _ = self.l.intern_str("assertion failed!", msg_pos)?;
            Val::Str("assertion failed!".into())
        };
        if matches!(msg, Val::Reg(_, LTy::Bool) | Val::Closure(_, _)) {
            return Err(lerr("UNSUPPORTED_ERROR_VALUE", msg_pos.line, msg_pos.col, "assert message must be a string constant, number, table or nil"));
        }
        let (mt, mp) = self.materialize(&msg, msg_pos)?;
        self.emit_error_value(mt, mp, 1, pos)?;
        self.b.term(Term::Br(ok_bb))?;
        self.b.switch(ok_bb);
        Ok(vals)
    }

    fn ret_mode_for_plan(plan: &Plan) -> i32 {
        if plan.ret_count >= 2 { return 5; }
        if plan.ret_count == 0 { return 0; }
        match plan.ret_lt {
            LTy::Num => 1,
            LTy::Bool => 2,
            LTy::Table => 3,
            LTy::Str | LTy::Dyn | LTy::Nil => 4,
            _ => 0,
        }
    }

    fn build_call_arg_regs(&mut self, plan: &Plan, args: &[Expr], caps: Option<&Vec<Val>>, pos: Pos) -> Result<Vec<Reg>, String> {
        if args.len() != plan.own_params.len() {
            return Err(lerr("ARITY", pos.line, pos.col, format!("call '{}' has {} args, function takes {}", plan.name, args.len(), plan.own_params.len())));
        }
        let mut arg_regs = Vec::new();
        for (i, a) in args.iter().enumerate() {
            let av = self.lower_expr(a)?;
            let want = &plan.own_params[i];
            if is_dyn_ty(want) {
                let (tag, pay) = self.materialize(&av, a.pos)?;
                arg_regs.push(pay);
                arg_regs.push(tag);
                continue;
            }
            let r = match want {
                LTy::Num => self.num_reg(&av, a.pos)?,
                LTy::Bool => self.bool_reg(&av, a.pos)?,
                LTy::Table => {
                    let h = self.table_payload(&av, a.pos)?;
                    if let Val::Reg(r, LTy::Table) = av { r } else { h }
                }
                _ => return Err(lerr("TYPE", a.pos.line, a.pos.col, "unsupported parameter type")),
            };
            let sty = ssaty(want, a.pos)?;
            let r = if sty == SsaTy::F32 { self.canon_reg(r, sty)? } else { r };
            arg_regs.push(r);
        }
        if !plan.caps.is_empty() {
            let Some(caps) = caps else { return Err(lerr("UNSUPPORTED_CALL", pos.line, pos.col, "closure needs captured values")); };
            if caps.len() != plan.caps.len() {
                return Err(lerr("UNSUPPORTED_UPVALUE", pos.line, pos.col, "closure capture count mismatch"));
            }
            for (i, cv) in caps.iter().enumerate() {
                let want = &plan.caps[i].1;
                if is_dyn_ty(want) {
                    let (tag, pay) = self.materialize(cv, pos)?;
                    arg_regs.push(pay);
                    arg_regs.push(tag);
                    continue;
                }
                let Val::Reg(r, _) = cv else { return Err(lerr("UNSUPPORTED_UPVALUE", pos.line, pos.col, "captured upvalue is not a runtime value")); };
                let sty = ssaty(want, pos)?;
                let r = self.canon_reg(*r, sty)?;
                arg_regs.push(r);
            }
        }
        Ok(arg_regs)
    }

    fn resolve_target_expr(&mut self, e: &Expr) -> Result<Result<(usize, Option<Vec<Val>>), Val>, String> {
        match &e.k {
            LExpr::Func(id) => match self.make_closure(*id)? {
                Val::Closure(id, caps) => Ok(Ok((id, Some(caps)))),
                v => Ok(Err(v)),
            },
            LExpr::Ident(name) => {
                if let Some(Val::Closure(id, caps)) = self.lookup(name) {
                    Ok(Ok((id, Some(caps))))
                } else if let Some(&id) = self.l.funcs_by_name.get(name) {
                    Ok(Ok((id, None)))
                } else if self.lookup(name).is_some() || self.l.globals.contains_key(name) {
                    Ok(Err(self.lower_expr(e)?))
                } else {
                    Err(lerr("UNDEFINED", e.pos.line, e.pos.col, format!("undefined function '{}'", name)))
                }
            }
            _ => {
                let v = self.lower_expr(e)?;
                if let Val::Closure(id, caps) = v {
                    Ok(Ok((id, Some(caps))))
                } else {
                    Ok(Err(v))
                }
            }
        }
    }

    fn lower_coro_create_handle(&mut self, args: &[Expr], pos: Pos) -> Result<Reg, String> {
        if args.len() != 1 { return Err(lerr("ARITY", pos.line, pos.col, "coroutine.create/wrap takes 1 arg")); }
        let tid = match &args[0].k {
            LExpr::Func(id) => Some(*id),
            LExpr::Ident(n) => self.l.funcs_by_name.get(n).copied().or_else(|| {
                if let Some(Val::Closure(id, _)) = self.lookup(n) { Some(id) } else { None }
            }),
            _ => None,
        };
        let Some(fid) = tid else {
            return Err(lerr("UNSUPPORTED_COROUTINE_TARGET", pos.line, pos.col, "coroutine body must be a plain Lua function"));
        };
        let Some(plan) = self.l.plans.iter().find(|p| p.id == fid).cloned() else {
            return Err(lerr("UNSUPPORTED_COROUTINE_TARGET", pos.line, pos.col, "coroutine body has no lowered body"));
        };
        let Some(&fn_idx) = self.l.func_index.get(&fid) else {
            return Err(lerr("UNSUPPORTED_COROUTINE_TARGET", pos.line, pos.col, "coroutine body has no function index"));
        };
        let marker = -(1000000i32 + fid as i32);
        let fi = self.const_i32(fn_idx as i32)?;
        let fs = self.const_i32(marker)?;
        let np = self.const_i32(plan.own_params.len() as i32)?;
        let rc = self.const_i32(plan.ret_count as i32)?;
        let rm = self.const_i32(FnLower::ret_mode_for_plan(&plan))?;
        let line = self.const_i32(pos.line as i32)?;
        let col = self.const_i32(pos.col as i32)?;
        let (h, _) = self.emit_builtin("lua_coro_create", vec![fi, fs, np, rc, rm, line, col], SsaTy::F32)?;
        Ok(h)
    }
    fn lower_yield_stmt(&mut self, e: &Expr, names: Option<&[String]>, assigns: Option<&[Expr]>) -> Result<(), String> {
        let LExpr::Call(_, args) = &e.k else { return Err(lerr("UNSUPPORTED_YIELD_SITE", e.pos.line, e.pos.col, "yield must be a call")); };
        let line = self.const_i32(e.pos.line as i32)?;
        let col = self.const_i32(e.pos.col as i32)?;
        let site = self.const_i32(self.l.yield_site as i32)?;
        self.l.yield_site += 1;
        let mut pairs: Vec<Reg> = Vec::new();
        for a in args {
            let v = self.lower_expr(a)?;
            let (tag, pay) = self.materialize(&v, a.pos)?;
            pairs.push(pay);
            pairs.push(tag);
        }
        let n = self.const_i32(args.len() as i32)?;
        let mut bregs = vec![line, col, site];
        bregs.extend(pairs);
        bregs.push(n);
        self.emit_builtin("lua_coro_yield", bregs, SsaTy::Void)?;
        if let Some(names) = names {
            for (i, nm) in names.iter().enumerate() {
                let idx = self.const_i32(i as i32)?;
                let (pay, _) = self.emit_builtin("lua_coro_arg_pay", vec![idx], SsaTy::F32)?;
                let (tag, _) = self.emit_builtin("lua_coro_arg_tag", vec![idx], SsaTy::I32)?;
                self.declare(nm, Val::Dyn { tag, pay });
            }
        }
        if let Some(ts) = assigns {
            for (i, t) in ts.iter().enumerate() {
                let idx = self.const_i32(i as i32)?;
                let (pay, _) = self.emit_builtin("lua_coro_arg_pay", vec![idx], SsaTy::F32)?;
                let (tag, _) = self.emit_builtin("lua_coro_arg_tag", vec![idx], SsaTy::I32)?;
                let v = Val::Dyn { tag, pay };
                if let LExpr::Ident(nm) = &t.k {
                    if self.lookup(nm).is_some() { self.set_existing(nm, v); } else { self.global_store(nm, &v, t.pos)?; }
                } else {
                    return Err(lerr("UNSUPPORTED_YIELD_SITE", e.pos.line, e.pos.col, "yield assignment target must be a name"));
                }
            }
        }
        Ok(())
    }
    fn lower_coro_resume_builtin(&mut self, args: &[Expr], pos: Pos, builtin: &str, wrap_reg: Option<Reg>) -> Result<Vec<Val>, String> {
        let (tag, pay) = if let Some(h) = wrap_reg {
            let t = self.const_i32(TAG_NUM)?;
            let p = self.canon_reg(h, SsaTy::F32)?;
            (t, p)
        } else {
            if args.is_empty() { return Err(lerr("ARITY", pos.line, pos.col, "coroutine.resume needs a coroutine handle")); }
            let v = self.lower_expr(&args[0])?;
            self.materialize(&v, args[0].pos)?
        };
        let tail: &[Expr] = if wrap_reg.is_some() { args } else { &args[1..] };
        let line = self.const_i32(pos.line as i32)?;
        let col = self.const_i32(pos.col as i32)?;
        let mut pairs: Vec<Reg> = Vec::new();
        for a in tail {
            let v = self.lower_expr(a)?;
            let (t, p) = self.materialize(&v, a.pos)?;
            pairs.push(p);
            pairs.push(t);
        }
        let n = self.const_i32(tail.len() as i32)?;
        let mut bregs = vec![tag, pay, line, col];
        bregs.extend(pairs);
        bregs.push(n);
        self.emit_builtin(builtin, bregs, SsaTy::F32)?;
        self.read_result_values(8)
    }
    fn lower_pcall(&mut self, args: &[Expr], pos: Pos) -> Result<Vec<Val>, String> {
        if args.is_empty() { return Err(lerr("ARITY", pos.line, pos.col, "pcall needs a function")); }
        if let LExpr::Ident(n) = &args[0].k {
            if let Some(Val::Wrap(h)) = self.lookup(n) {
                return self.lower_coro_resume_builtin(&args[1..], pos, "lua_coro_pcall_wrap", Some(h));
            }
        }
        let target = self.resolve_target_expr(&args[0])?;
        let (fid, caps) = match target {
            Ok(x) => x,
            Err(_) => return Ok(vec![self.const_bool(false)?, self.nil_val()?]),
        };
        let Some(plan) = self.l.plans.iter().find(|p| p.id == fid).cloned() else {
            return Err(lerr("UNSUPPORTED_CALL", pos.line, pos.col, "pcall target cannot be called"));
        };
        let Some(&fn_idx) = self.l.func_index.get(&fid) else {
            return Err(lerr("UNSUPPORTED_CALL", pos.line, pos.col, "pcall target has no lowered body"));
        };
        let arg_regs = self.build_call_arg_regs(&plan, &args[1..], caps.as_ref(), pos)?;
        let want_total = (1 + plan.ret_count).max(2);
        let fnr = self.const_i32(fn_idx as i32)?;
        let mode = self.const_i32(FnLower::ret_mode_for_plan(&plan))?;
        let want = self.const_i32(want_total as i32)?;
        let nargs = self.const_i32(arg_regs.len() as i32)?;
        let mut bregs = vec![fnr, mode, want];
        bregs.extend(arg_regs);
        bregs.push(nargs);
        self.emit_builtin("lua_pcall", bregs, SsaTy::F32)?;
        self.read_result_values(want_total)
    }

    fn lower_xpcall(&mut self, args: &[Expr], pos: Pos) -> Result<Vec<Val>, String> {
        if args.len() < 2 { return Err(lerr("ARITY", pos.line, pos.col, "xpcall needs f and handler")); }
        let target = self.resolve_target_expr(&args[0])?;
        let (fid, caps) = match target {
            Ok(x) => x,
            Err(_) => return Err(lerr("UNSUPPORTED_CALL", pos.line, pos.col, "xpcall target must be a plain Lua function")),
        };
        let handler = match &args[1].k {
            LExpr::Ident(n) => self.resolve_named_callee(n),
            LExpr::Func(id) => match self.make_closure(*id)? {
                Val::Closure(id, caps) => Some((id, Some(caps))),
                _ => None,
            },
            _ => None,
        };
        let Some((hid, hcaps)) = handler else {
            return Err(lerr("UNSUPPORTED_HANDLER", pos.line, pos.col, "xpcall handler must be a plain Lua function"));
        };
        let Some(hplan) = self.l.plans.iter().find(|p| p.id == hid).cloned() else {
            return Err(lerr("UNSUPPORTED_HANDLER", pos.line, pos.col, "xpcall handler must be a plain Lua function"));
        };
        if !hplan.caps.is_empty() || hcaps.as_ref().map(|c| !c.is_empty()).unwrap_or(false) {
            return Err(lerr("UNSUPPORTED_HANDLER", pos.line, pos.col, "xpcall handler must be a plain Lua function without captured upvalues"));
        }
        let Some(tplan) = self.l.plans.iter().find(|p| p.id == fid).cloned() else {
            return Err(lerr("UNSUPPORTED_CALL", pos.line, pos.col, "xpcall target cannot be called"));
        };
        let Some(&tfn_idx) = self.l.func_index.get(&fid) else {
            return Err(lerr("UNSUPPORTED_CALL", pos.line, pos.col, "xpcall target has no lowered body"));
        };
        let Some(&hfn_idx) = self.l.func_index.get(&hid) else {
            return Err(lerr("UNSUPPORTED_HANDLER", pos.line, pos.col, "xpcall handler has no lowered body"));
        };
        let arg_regs = self.build_call_arg_regs(&tplan, &args[2..], caps.as_ref(), pos)?;
        let want_total = (1 + tplan.ret_count).max(1 + hplan.ret_count);
        let tfnr = self.const_i32(tfn_idx as i32)?;
        let tmode = self.const_i32(FnLower::ret_mode_for_plan(&tplan))?;
        let hfnr = self.const_i32(hfn_idx as i32)?;
        let hmode = self.const_i32(FnLower::ret_mode_for_plan(&hplan))?;
        let want = self.const_i32(want_total as i32)?;
        let nargs = self.const_i32(arg_regs.len() as i32)?;
        let mut bregs = vec![tfnr, tmode, hfnr, hmode, want];
        bregs.extend(arg_regs);
        bregs.push(nargs);
        self.emit_builtin("lua_xpcall", bregs, SsaTy::F32)?;
        self.read_result_values(want_total)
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
        if let LExpr::Ident(_) = &callee.k {
            if let Some(Val::Wrap(h)) = self.lookup(&name) {
                let vals = self.lower_coro_resume_builtin(args, pos, "lua_coro_wrap_call", Some(h))?;
                return Ok(vals.into_iter().next().unwrap_or(Val::Void));
            }
        }
        if name == "coroutine.create" {
            let h = self.lower_coro_create_handle(args, pos)?;
            return Ok(Val::Reg(h, LTy::Num));
        }
        if name == "coroutine.wrap" {
            let h = self.lower_coro_create_handle(args, pos)?;
            return Ok(Val::Wrap(h));
        }
        if name == "coroutine.resume" {
            let vals = self.lower_coro_resume_builtin(args, pos, "lua_coro_resume", None)?;
            return Ok(vals.into_iter().next().unwrap_or(Val::Void));
        }
        if name == "coroutine.yield" {
            return Err(lerr("UNSUPPORTED_YIELD_SITE", pos.line, pos.col, "yield is only allowed as a statement"));
        }
        if name == "coroutine.status" {
            if args.len() != 1 { return Err(lerr("ARITY", pos.line, pos.col, "coroutine.status takes 1 arg")); }
            let v = self.lower_expr(&args[0])?;
            let (tag, pay) = self.materialize(&v, args[0].pos)?;
            let l = self.const_i32(pos.line as i32)?;
            let c = self.const_i32(pos.col as i32)?;
            let (payr, _) = self.emit_builtin("lua_coro_status_pay", vec![tag, pay, l, c], SsaTy::F32)?;
            let (tagr, _) = self.emit_builtin("lua_coro_status_tag", vec![tag, pay, l, c], SsaTy::I32)?;
            return Ok(Val::Dyn { tag: tagr, pay: payr });
        }
        if name == "coroutine.isyieldable" {
            if !args.is_empty() { return Err(lerr("ARITY", pos.line, pos.col, "coroutine.isyieldable takes no args")); }
            let (r, _) = self.emit_builtin("lua_coro_isyieldable", vec![], SsaTy::Bool)?;
            return Ok(Val::Reg(r, LTy::Bool));
        }
        if name == "coroutine.close" {
            if args.len() != 1 { return Err(lerr("ARITY", pos.line, pos.col, "coroutine.close takes 1 arg")); }
            let v = self.lower_expr(&args[0])?;
            let (tag, pay) = self.materialize(&v, args[0].pos)?;
            let l = self.const_i32(pos.line as i32)?;
            let c = self.const_i32(pos.col as i32)?;
            let (r, _) = self.emit_builtin("lua_coro_close", vec![tag, pay, l, c], SsaTy::Bool)?;
            return Ok(Val::Reg(r, LTy::Bool));
        }
        if name == "setmetatable" {
            if args.len() != 2 { return Err(lerr("ARITY", pos.line, pos.col, "setmetatable takes 2 args")); }
            let tv = self.lower_expr(&args[0])?;
            let mv = self.lower_expr(&args[1])?;
            let (tt, tp) = self.materialize(&tv, args[0].pos)?;
            let (mt, mp) = self.materialize(&mv, args[1].pos)?;
            let l = self.const_i32(pos.line as i32)?;
            let c = self.const_i32(pos.col as i32)?;
            self.emit_builtin("lua_mt_setmeta", vec![tt, tp, mt, mp, l, c], SsaTy::Void)?;
            return Ok(tv);
        }
        if name == "getmetatable" {
            if args.len() != 1 { return Err(lerr("ARITY", pos.line, pos.col, "getmetatable takes 1 arg")); }
            let tv = self.lower_expr(&args[0])?;
            let (tt, tp) = self.materialize(&tv, args[0].pos)?;
            let l = self.const_i32(pos.line as i32)?;
            let c = self.const_i32(pos.col as i32)?;
            let (tag, _) = self.emit_builtin("lua_mt_getmeta_tag", vec![tt, tp, l, c], SsaTy::I32)?;
            let (pay, _) = self.emit_builtin("lua_mt_getmeta_pay", vec![tt, tp, l, c], SsaTy::F32)?;
            return Ok(Val::Dyn { tag, pay });
        }
        if name == "rawget" || name == "rawset" {
            let want = if name == "rawget" { 2 } else { 3 };
            if args.len() != want { return Err(lerr("ARITY", pos.line, pos.col, format!("{} takes {} args", name, want))); }
            let tv = self.lower_expr(&args[0])?;
            let (tt, tp) = self.materialize(&tv, args[0].pos)?;
            let kv = self.lower_expr(&args[1])?;
            let (is_str, kid): (bool, Reg) = match &kv {
                Val::Str(st) => { let ki = self.l.intern_str(st, args[1].pos)? as i32; (true, self.const_i32(ki)?) }
                Val::Reg(kr, LTy::Num) => { let kr = self.canon_reg(*kr, SsaTy::F32)?; (false, kr) }
                Val::Reg(kr, LTy::Str) => { let kr = self.canon_reg(*kr, SsaTy::F32)?; (true, kr) }
                Val::Dyn { .. } => { let kr = self.num_reg(&kv, args[1].pos)?; let kr = self.canon_reg(kr, SsaTy::F32)?; (false, kr) }
                _ => return Err(lerr("TYPE", args[1].pos.line, args[1].pos.col, "table key must be a number or string")),
            };
            let l = self.const_i32(pos.line as i32)?;
            let c = self.const_i32(pos.col as i32)?;
            if name == "rawget" {
                let (pay_b, tag_b) = if is_str { ("lua_mt_rawget_str_pay", "lua_mt_rawget_str_tag") } else { ("lua_mt_rawget_num_pay", "lua_mt_rawget_num_tag") };
                let (tag, _) = self.emit_builtin(tag_b, vec![tt, tp, kid, l, c], SsaTy::I32)?;
                let (pay, _) = self.emit_builtin(pay_b, vec![tt, tp, kid, l, c], SsaTy::F32)?;
                return Ok(Val::Dyn { tag, pay });
            }
            let vv = self.lower_expr(&args[2])?;
            let (vt, vp) = self.materialize(&vv, args[2].pos)?;
            let vp = match vv { Val::Reg(_, LTy::Num) => self.canon_reg(vp, SsaTy::F32)?, _ => vp };
            let bname = if is_str { "lua_mt_rawset_str" } else { "lua_mt_rawset_num" };
            self.emit_builtin(bname, vec![tt, tp, kid, vt, vp, l, c], SsaTy::Void)?;
            return Ok(tv);
        }
        if is_unsupported_global(&name) { return Err(unsupported_err(&name, pos)); }
        if name == "print" {
            let mut vals: Vec<Val> = Vec::new();
            for a in args { vals.push(self.lower_expr(a)?); }
            if vals.is_empty() {
                self.emit_builtin("lua_print_nl", vec![], SsaTy::Void)?;
                return Ok(Val::Void);
            }
            for (i, v) in vals.iter().enumerate() {
                let (tag, pay) = self.materialize(v, args[i].pos)?;
                self.emit_builtin("lua_print_value", vec![tag, pay], SsaTy::Void)?;
                if i + 1 < vals.len() {
                    let sp = self.l.intern_str(" ", args[i].pos)?;
                    let st = self.const_i32(TAG_STR)?;
                    let spay = self.const_bits(sp)?;
                    self.emit_builtin("lua_print_value", vec![st, spay], SsaTy::Void)?;
                }
            }
            self.emit_builtin("lua_print_nl", vec![], SsaTy::Void)?;
            return Ok(Val::Void);
        }
        if name == "type" {
            if args.len() != 1 { return Err(lerr("ARITY", pos.line, pos.col, "type takes 1 arg")); }
            let static_name: Option<&str> = match &args[0].k {
                LExpr::Nil => Some("nil"),
                LExpr::Str(_) => Some("string"),
                LExpr::Func(_) => Some("function"),
                LExpr::Ident(n) if self.l.funcs_by_name.contains_key(n) => Some("function"),
                _ => match self.lower_expr(&args[0])? {
                    Val::Str(_) => Some("string"),
                    Val::Closure(_, _) => Some("function"),
                    Val::Reg(_, LTy::Num) => Some("number"),
                    Val::Reg(_, LTy::Bool) => Some("boolean"),
                    Val::Reg(_, LTy::Table) => Some("table"),
                    Val::Dyn { tag, pay } => {
                        let _ = pay;
                        self.l.ensure_fixed_strings();
                        let (idx, _) = self.emit_builtin("lua_type", vec![tag], SsaTy::F32)?;
                        let rt = self.const_i32(TAG_STR)?;
                        return Ok(Val::Dyn { tag: rt, pay: idx });
                    }
                    _ => None,
                },
            };
            if let Some(n) = static_name {
                let _ = self.l.intern_str(n, pos)?;
                return Ok(Val::Str(n.to_string()));
            }
            return Err(lerr("TYPE", pos.line, pos.col, "type argument has no value"));
        }
        if name.starts_with("string.") {
            if !matches!(name.as_str(), "string.len" | "string.byte" | "string.upper" | "string.lower" | "string.reverse" | "string.rep" | "string.sub" | "string.format" | "string.char") {
                return Err(lerr("UNSUPPORTED_FEATURE", pos.line, pos.col, format!("'{}' is not a supported string function", name)));
            }
            if name == "string.len" {
                if args.len() != 1 { return Err(lerr("ARITY", pos.line, pos.col, "string.len takes 1 arg")); }
                if let Ok(s) = self.eval_const_str(&args[0]) { return self.const_f32(s.len() as f32); }
                let v = self.lower_expr(&args[0])?;
                let (t, p) = self.materialize(&v, args[0].pos)?;
                let (r, _) = self.emit_builtin("lua_len", vec![t, p], SsaTy::F32)?;
                return Ok(Val::Reg(r, LTy::Num));
            }
            if name == "string.byte" {
                if args.is_empty() || args.len() > 2 { return Err(lerr("ARITY", pos.line, pos.col, "string.byte takes 1 or 2 args")); }
                let const_s = self.eval_const_str(&args[0]).ok();
                let const_idx = if let Some(a) = args.get(1) { self.const_num_lit(a).ok() } else { Some(1.0) };
                if let (Some(s), Some(idxv)) = (const_s, const_idx) {
                    let idx = idxv as i64;
                    let len = s.len() as i64;
                    let mut ii = if idx < 0 { len + idx + 1 } else { idx };
                    if ii < 1 { ii = 1; }
                    if ii > len { return self.const_f32(0.0); }
                    let b = s.as_bytes()[(ii - 1) as usize] as f32;
                    return self.const_f32(b);
                }
                let l = self.const_i32(pos.line as i32)?;
                let c = self.const_i32(pos.col as i32)?;
                let sv = self.lower_expr(&args[0])?;
                let (_st, sp) = self.materialize(&sv, args[0].pos)?;
                let (ir, hr) = if let Some(a) = args.get(1) {
                    let iv = self.lower_expr(a)?;
                    let ir = self.num_reg(&iv, a.pos)?;
                    let ir = self.canon_reg(ir, SsaTy::F32)?;
                    let one = self.const_f32(1.0)?;
                    let hr = self.num_reg(&one, pos)?;
                    (ir, hr)
                } else {
                    let z = self.const_bits(0)?;
                    let zero = self.const_f32(0.0)?;
                    let hr = self.num_reg(&zero, pos)?;
                    (z, hr)
                };
                let (r, _) = self.emit_builtin("lua_str_byte", vec![sp, ir, hr, l, c], SsaTy::F32)?;
                return Ok(Val::Reg(r, LTy::Num));
            }
            if name != "string.format" && name != "string.char" {
                let folded = self.eval_const_str(&Expr { k: LExpr::Call(Box::new(callee.clone()), args.to_vec()), pos });
                if let Ok(s) = folded {
                    let _ = self.l.intern_str(&s, pos)?;
                    return Ok(Val::Str(s));
                }
            }
            let l = self.const_i32(pos.line as i32)?;
            let c = self.const_i32(pos.col as i32)?;
            if name == "string.format" {
                if args.is_empty() || args.len() > 4 { return Err(lerr("ARITY", pos.line, pos.col, "string.format takes 1 to 4 args")); }
                let fv = self.lower_expr(&args[0])?;
                let (_ft, fp) = self.materialize(&fv, args[0].pos)?;
                let mut extra: Vec<(Reg, Reg)> = Vec::new();
                for i in 0..3 {
                    if let Some(a) = args.get(i + 1) {
                        let v = self.lower_expr(a)?;
                        extra.push(self.materialize(&v, a.pos)?);
                    } else {
                        let t = self.const_i32(TAG_NIL)?;
                        let p = self.const_bits(0)?;
                        extra.push((t, p));
                    }
                }
                let (r, _) = self.emit_builtin("lua_str_format", vec![fp, extra[0].0, extra[0].1, extra[1].0, extra[1].1, extra[2].0, extra[2].1, l, c], SsaTy::F32)?;
                return Ok(Val::Reg(r, LTy::Str));
            }
            if name == "string.char" {
                if args.len() > 4 { return Err(lerr("UNSUPPORTED_FEATURE", pos.line, pos.col, "string.char supports up to 4 arguments")); }
                let mut all_const = true;
                let mut bs: Vec<u8> = Vec::new();
                for a in args {
                    match self.const_num_lit(a) {
                        Ok(v) => {
                            let t = v.trunc();
                            if t < 0.0 || t > 255.0 { return Err(lerr("TYPE", a.pos.line, a.pos.col, "string.char value out of range")); }
                            bs.push(t as u8);
                        }
                        Err(_) => { all_const = false; break; }
                    }
                }
                if all_const {
                    let s = String::from_utf8(bs).unwrap_or_default();
                    let _ = self.l.intern_str(&s, pos)?;
                    return Ok(Val::Str(s));
                }
                let mut regs: Vec<Reg> = Vec::new();
                for i in 0..4 {
                    if let Some(a) = args.get(i) {
                        let v = self.lower_expr(a)?;
                        regs.push(self.num_reg(&v, a.pos)?);
                    } else {
                        let z = self.const_f32(0.0)?;
                        regs.push(self.num_reg(&z, pos)?);
                    }
                }
                let cnt = self.const_f32(args.len() as f32)?;
                let cr = self.num_reg(&cnt, pos)?;
                let (r, _) = self.emit_builtin("lua_str_char", vec![regs[0], regs[1], regs[2], regs[3], cr, l, c], SsaTy::F32)?;
                return Ok(Val::Reg(r, LTy::Str));
            }
            if (name == "string.upper" || name == "string.lower" || name == "string.reverse") && args.len() != 1 {
                return Err(lerr("ARITY", pos.line, pos.col, format!("{} takes 1 arg", name)));
            }
            if name == "string.rep" && args.len() != 2 {
                return Err(lerr("ARITY", pos.line, pos.col, "string.rep takes 2 args"));
            }
            if name == "string.sub" && (args.len() < 2 || args.len() > 3) {
                return Err(lerr("ARITY", pos.line, pos.col, "string.sub takes 2 or 3 args"));
            }
            let sv = self.lower_expr(&args[0])?;
            let (_st, sp) = self.materialize(&sv, args[0].pos)?;
            let r = match name.as_str() {
                "string.upper" | "string.lower" | "string.reverse" => {
                    let bname = match name.as_str() { "string.upper" => "lua_str_upper", "string.lower" => "lua_str_lower", _ => "lua_str_reverse" };
                    let (r, _) = self.emit_builtin(bname, vec![sp, l, c], SsaTy::F32)?;
                    r
                }
                "string.rep" => {
                    let cv = self.lower_expr(&args[1])?;
                    let cr = self.num_reg(&cv, args[1].pos)?;
                    let cr = self.canon_reg(cr, SsaTy::F32)?;
                    let (r, _) = self.emit_builtin("lua_str_rep", vec![sp, cr, l, c], SsaTy::F32)?;
                    r
                }
                "string.sub" => {
                    let iv = self.lower_expr(&args[1])?;
                    let ir = self.num_reg(&iv, args[1].pos)?;
                    let ir = self.canon_reg(ir, SsaTy::F32)?;
                    let (jr, hr) = if let Some(a) = args.get(2) {
                        let jv = self.lower_expr(a)?;
                        let jr = self.num_reg(&jv, a.pos)?;
                        let jr = self.canon_reg(jr, SsaTy::F32)?;
                        let one = self.const_f32(1.0)?;
                        let hr = self.num_reg(&one, pos)?;
                        (jr, hr)
                    } else {
                        let z = self.const_f32(0.0)?;
                        let zr = self.num_reg(&z, pos)?;
                        (zr, zr)
                    };
                    let (r, _) = self.emit_builtin("lua_str_sub", vec![sp, ir, jr, hr, l, c], SsaTy::F32)?;
                    r
                }
                _ => unreachable!(),
            };
            return Ok(Val::Reg(r, LTy::Str));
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
        if name == "tostring" {
            if args.len() != 1 { return Err(lerr("ARITY", pos.line, pos.col, "tostring takes 1 arg")); }
            let v = self.lower_expr(&args[0])?;
            let (t, p) = self.materialize(&v, args[0].pos)?;
            let l = self.const_i32(pos.line as i32)?;
            let c = self.const_i32(pos.col as i32)?;
            let (r, _) = self.emit_builtin("lua_tostring", vec![t, p, l, c], SsaTy::F32)?;
            return Ok(Val::Reg(r, LTy::Str));
        }
        if name == "tonumber" {
            return Err(lerr("UNSUPPORTED_DYNAMIC_STRING", pos.line, pos.col, "tonumber is not in the Lua subset"));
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
            // Known local/global value that is not a function: raise a catchable
            // runtime error at the call position (Lua value model: nil value).
            if let Some(v) = self.lookup(&name) {
                for a in args { let _ = self.lower_expr(a)?; }
                self.emit_call_non_function(&v, callee.pos)?;
                return self.nil_val();
            }
            if self.l.globals.contains_key(&name) {
                for a in args { let _ = self.lower_expr(a)?; }
                let v = self.global_load(&name, callee.pos)?;
                self.emit_call_non_function(&v, callee.pos)?;
                return self.nil_val();
            }
            return Err(lerr("UNDEFINED", pos.line, pos.col, format!("undefined function '{}'", name)));
        };
        let Some(plan) = self.l.plans.iter().find(|p| p.id == fid).cloned() else {
            return Err(lerr("UNSUPPORTED_CALL", pos.line, pos.col, format!("function '{}' cannot be called", name)));
        };
        let Some(&fn_idx) = self.l.func_index.get(&fid) else {
            return Err(lerr("UNSUPPORTED_CALL", pos.line, pos.col, format!("function '{}' has no lowered body", name)));
        };
        let arg_regs = self.build_call_arg_regs(&plan, args, caps.as_ref(), pos)?;
        let dst = self.emit(plan.ret_ssa, InstKind::Call { fn_idx: fn_idx as u32, args: arg_regs })?;
        if plan.ret_ssa == SsaTy::Void { Ok(Val::Void) } else { Ok(Val::Reg(dst, plan.ret_lt.clone())) }
    }
}
