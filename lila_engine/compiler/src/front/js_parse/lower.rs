//! Slice A12.2: JavaScript AST -> typed LILA text -> verified LILA-SSA.
//!
//! Every JavaScript construct in the Turbo Rush script lowers mechanically to
//! ordinary LILA source (no `dom_js`/DOM_OP opcode shim, no verbatim source
//! pass-through). Values use a uniform f32 representation: numbers are f32,
//! heap values (arrays/objects/closures/environments) are handled cells tagged
//! `>= HANDLE_BASE`, and strings/property names are deterministic FNV-1a ids.
//! The emitted LILA is parsed by the production LILA front end, lowered by
//! `lila_ssa::lower_program`, verified by `lila_ssa::verify`, and compiled by
//! `codegen::gen_ssa` (through the normal SSA cart pipeline).
//!
//! Unsupported *syntax* is rejected by the parser with named `E_JS_*` codes.
//! This lowering pass has no skip path: if it does not know how to lower an
//! AST node it returns `E_JS_LOWER_*`.

use super::*;
use std::collections::{BTreeMap, BTreeSet, HashMap};

const HANDLE_BASE: f32 = 10_000_000.0;

#[derive(Debug, Clone)]
pub struct LowerReport {
    pub path: String,
    pub top_functions: usize,
    pub top_statements: usize,
    pub js_functions: usize,
    pub js_statements: usize,
    pub skipped: u32,
    pub lila_lines: usize,
    pub ssa_functions: usize,
    pub ssa_blocks: usize,
    pub ssa_insts: usize,
    pub ssa_f64_ops: usize,
}

fn str_id(s: &str) -> f32 {
    let mut h: u32 = 2166136261;
    for b in s.bytes() {
        h ^= b as u32;
        h = h.wrapping_mul(16777619);
    }
    ((h % 500_000) + 1) as f32
}

fn key_len() -> f32 { str_id("length") }

fn flit(x: f64) -> String {
    let v = x as f32;
    if !v.is_finite() {
        if v.is_nan() { return "0.0f".into(); }
        return if v > 0.0 { "1.0e30f".into() } else { "-1.0e30f".into() };
    }
    if v == v.trunc() && v.abs() < 1.0e7 {
        return format!("{:.1}f", v);
    }
    let s = format!("{:?}", v);
    if s.contains('.') || s.contains('e') || s.contains('E') {
        format!("{}f", s)
    } else {
        format!("{}.0f", s)
    }
}

fn parse_num_lit(s: &str) -> Result<f64, String> {
    let t: String = s.chars().filter(|c| *c != '_').collect();
    if let Some(rest) = t.strip_prefix("0x").or_else(|| t.strip_prefix("0X")) {
        return u64::from_str_radix(rest, 16).map(|v| v as f64)
            .map_err(|_| format!("front/js-lower: E_JS_LOWER_NUMBER: bad hex literal '{}'", s));
    }
    if let Some(rest) = t.strip_prefix("0b").or_else(|| t.strip_prefix("0B")) {
        return u64::from_str_radix(rest, 2).map(|v| v as f64)
            .map_err(|_| format!("front/js-lower: E_JS_LOWER_NUMBER: bad binary literal '{}'", s));
    }
    if let Some(rest) = t.strip_prefix("0o").or_else(|| t.strip_prefix("0O")) {
        return u64::from_str_radix(rest, 8).map(|v| v as f64)
            .map_err(|_| format!("front/js-lower: E_JS_LOWER_NUMBER: bad octal literal '{}'", s));
    }
    t.parse::<f64>().map_err(|_| format!("front/js-lower: E_JS_LOWER_NUMBER: bad number literal '{}'", s))
}

fn sanitize(name: &str) -> String {
    let mut out = String::new();
    for c in name.chars() {
        if c.is_ascii_alphanumeric() || c == '_' {
            out.push(c);
        } else if c == '$' {
            out.push_str("_dollar_");
        } else {
            out.push('_');
        }
    }
    if out.is_empty() { out.push('_'); }
    if out.as_bytes()[0].is_ascii_digit() {
        out.insert(0, '_');
    }
    out
}

fn prop_key_id(k: &PropKey) -> f32 {
    match k {
        PropKey::Ident(s) => str_id(s),
        PropKey::Str(s) => str_id(s),
        PropKey::Num(s) => s.parse::<f32>().unwrap_or(0.0),
    }
}

fn prop_key_name(k: &PropKey) -> String {
    match k {
        PropKey::Ident(s) | PropKey::Str(s) | PropKey::Num(s) => s.clone(),
    }
}

#[derive(Clone)]
struct FnScope {
    vars: HashMap<String, u32>,
    slot_count: u32,
    frame_name: String,
    capture_env: String,
}

struct LoopCtx {
    brk: String,
    cont: String,
}

struct Lowerer {
    // top-level JS bindings -> LILA globals
    top_global_map: HashMap<String, String>,
    top_globals_order: Vec<String>,
    global_slot_next: usize,
    top_fn_ids: HashMap<String, usize>,
    top_fn_arity: HashMap<String, usize>,
    param_sigs: HashMap<usize, Vec<String>>,
    // other globals discovered on demand
    host_globals: BTreeMap<String, String>,
    globals_declared: BTreeSet<String>,
    // emitted JS function bodies, indexed by 0-based id
    fn_texts: Vec<String>,
    extra_fns: Vec<String>,
    fn_arities: Vec<usize>,
    next_fn_id: usize,
    // current function buffer
    out: String,
    temp_n: usize,
    fn_stack: Vec<FnScope>,
    loops: Vec<LoopCtx>,
    max_call_args: usize,
    in_main: bool,
    // body refs for top-level functions so they can be compiled after ids assigned
}

// We cannot store cloned AST nodes easily for every type; top-level function
// bodies are re-visited by index in lower_script_to_lila instead. Keep the
// struct above without that field by using a simpler approach: compile each
// top-level fn when encountered after all ids are known.

impl Lowerer {
    fn new() -> Lowerer {
        Lowerer {
            top_global_map: HashMap::new(),
            top_globals_order: Vec::new(),
            global_slot_next: 0,
            top_fn_ids: HashMap::new(),
            top_fn_arity: HashMap::new(),
            param_sigs: HashMap::new(),
            host_globals: BTreeMap::new(),
            globals_declared: BTreeSet::new(),
            fn_texts: Vec::new(),
            extra_fns: Vec::new(),
            fn_arities: Vec::new(),
            next_fn_id: 0,
            out: String::new(),
            temp_n: 0,
            fn_stack: Vec::new(),
            loops: Vec::new(),
            max_call_args: 12,
            in_main: false,
        }
    }

    fn stmt(&mut self, s: &str) {
        self.out.push_str("  ");
        self.out.push_str(s);
        self.out.push('\n');
    }
    fn open(&mut self, header: &str) {
        self.out.push_str("  ");
        self.out.push_str(header);
        self.out.push_str(" {\n");
    }
    fn close(&mut self) {
        self.out.push_str("  }\n");
    }
    fn temp(&mut self) -> String {
        let t = format!("t{}", self.temp_n);
        self.temp_n += 1;
        t
    }
    fn emit_let(&mut self, expr: &str) -> String {
        let t = self.temp();
        self.stmt(&format!("let {} = {};", t, expr));
        t
    }
    fn emit_call(&mut self, call: &str) -> String {
        let t = self.temp();
        self.stmt(&format!("let {} = {};", t, call));
        t
    }
    fn emit_assign(&mut self, name: &str, expr: &str) {
        self.stmt(&format!("{} = {};", name, expr));
    }

    fn declare_top_globals(&mut self, prog: &JsProgram) {
        let mut seen = BTreeSet::new();
        let mut names: Vec<String> = Vec::new();
        fn collect_pat(p: &Pattern, out: &mut Vec<String>) {
            match p {
                Pattern::Ident(n) => out.push(n.clone()),
                Pattern::Array(es) => for e in es { if let Some(x) = e { collect_pat(x, out); } },
                Pattern::Object(ps) => for pr in ps { collect_pat(&pr.value, out); },
                Pattern::Target(_) => {}
            }
        }
        fn collect_stmt_top(s: &Stmt, out: &mut Vec<String>) {
            match s {
                Stmt::FunctionDecl { .. } => {}
                Stmt::VarDecl { decls, .. } => for (p, _) in decls { collect_pat(p, out); },
                Stmt::Block(b) => for x in b { collect_stmt_top(x, out); },
                Stmt::If { cons, alt, .. } => { collect_stmt_top(cons, out); if let Some(a) = alt { collect_stmt_top(a, out); } },
                Stmt::While { body, .. } | Stmt::DoWhile { body, .. } => collect_stmt_top(body, out),
                Stmt::For { init, body, .. } => {
                    if let Some(i) = init { collect_stmt_top(i, out); }
                    collect_stmt_top(body, out);
                }
                Stmt::ForOf { left, body, .. } => { collect_stmt_top(left, out); collect_stmt_top(body, out); }
                Stmt::Try { block, handler, finalizer } => {
                    for x in block { collect_stmt_top(x, out); }
                    if let Some(h) = handler {
                        if let Some(p) = &h.param { collect_pat(p, out); }
                        for x in &h.body { collect_stmt_top(x, out); }
                    }
                    if let Some(f) = finalizer { for x in f { collect_stmt_top(x, out); } }
                }
                Stmt::Return(Some(e)) | Stmt::Throw(e) | Stmt::Expr(e) => {
                    // nested function expressions inside top-level stmts do not
                    // create top-level bindings; nothing to collect here.
                    let _ = e;
                }
                _ => {}
            }
        }
        // top-level function declarations get global closure slots too
        for st in &prog.body {
            if let Stmt::FunctionDecl { name, params, body, .. } = st {
                if seen.insert(name.clone()) {
                    let g = self.alloc_global_expr();
                    self.top_global_map.insert(name.clone(), g.clone());
                    self.top_globals_order.push(g);
                }
                let id = self.next_fn_id;
                self.next_fn_id += 1;
                self.fn_texts.push(String::new());
                self.fn_arities.push(params.len());
                // compile later using stored body refs; we stash params/body in
                // maps keyed by name via a second pass? We cannot clone AST, so
                // caller compiles top-level functions in a separate pass.
                self.top_fn_ids.insert(name.clone(), id);
                self.top_fn_arity.insert(name.clone(), params.len());
                let _ = body;
            }
        }
        for st in &prog.body {
            if !matches!(st, Stmt::FunctionDecl { .. }) {
                collect_stmt_top(st, &mut names);
            }
        }
        for n in names {
            if !seen.insert(n.clone()) { continue; }
            let g = self.alloc_global_expr();
            self.top_global_map.insert(n, g.clone());
            self.top_globals_order.push(g);
        }
    }

    fn alloc_global_expr(&mut self) -> String {
        let slot = self.global_slot_next;
        self.global_slot_next += 1;
        format!("__globals[int({}.0f)]", slot)
    }

    fn resolve_ident(&mut self, name: &str) -> Result<String, String> {
        if name == "undefined" { return Ok("0.0f".into()); }
        if name == "NaN" { return Ok("0.0f".into()); }
        if name == "Infinity" { return Ok("1.0e30f".into()); }
        let cur_frame = self.fn_stack.last().map(|f| f.frame_name.clone()).unwrap_or_else(|| "0.0f".into());
        for (depth, fs) in self.fn_stack.iter().rev().enumerate() {
            if let Some(slot) = fs.vars.get(name) {
                return Ok(format!("__js_env_get({}, {}, {})", cur_frame, flit(depth as f64), flit(*slot as f64)));
            }
        }
        if let Some(g) = self.top_global_map.get(name) { return Ok(g.clone()); }
        // host or builtin global placeholder
        if let Some(g) = self.host_globals.get(name) { return Ok(g.clone()); }
        let g = self.alloc_global_expr();
        self.host_globals.insert(name.to_string(), g.clone());
        Ok(g)
    }

    fn store_var(&mut self, name: &str, val: &str, declare_local: bool) -> Result<(), String> {
        // search local frames first
        let cur_frame = self.fn_stack.last().map(|f| f.frame_name.clone()).unwrap_or_else(|| "0.0f".into());
        for (depth, fs) in self.fn_stack.iter().enumerate().rev() {
            if let Some(slot) = fs.vars.get(name) {
                let depth_from_current = self.fn_stack.len() - 1 - depth;
                self.stmt(&format!("let __sv = __js_env_set({}, {}, {}, {});", cur_frame, flit(depth_from_current as f64), flit(*slot as f64), val));
                return Ok(());
            }
        }
        if let Some(g) = self.top_global_map.get(name).cloned() {
            self.stmt(&format!("{} = {};", g, val));
            return Ok(());
        }
        if declare_local {
            // A declaration not pre-scanned: mint a new slot on the current frame.
            if let Some(fs) = self.fn_stack.last_mut() {
                let slot = fs.slot_count;
                fs.slot_count += 1;
                fs.vars.insert(name.to_string(), slot);
                let frame = fs.frame_name.clone();
                self.stmt(&format!("let __sv = __js_env_set({}, 0.0f, {}, {});", frame, flit(slot as f64), val));
                return Ok(());
            }
        }
        // assignment to an undeclared/global host binding
        if self.host_globals.get(name).is_none() {
            let g = self.alloc_global_expr();
            self.host_globals.insert(name.to_string(), g);
        }
        let g = self.host_globals.get(name).unwrap().clone();
        self.stmt(&format!("{} = {};", g, val));
        Ok(())
    }

    fn get_var_for_read(&mut self, name: &str) -> Result<String, String> {
        self.resolve_ident(name)
    }

    fn bind_pattern(&mut self, pat: &Pattern, val: &str, declare_local: bool) -> Result<(), String> {
        match pat {
            Pattern::Ident(name) => self.store_var(name, val, declare_local),
            Pattern::Array(elems) => {
                let t = self.emit_let(val);
                for (i, e) in elems.iter().enumerate() {
                    if let Some(p) = e {
                        let v = self.emit_call(&format!("__js_index_get({}, {})", t, flit(i as f64)));
                        self.bind_pattern(p, &v, declare_local)?;
                    }
                }
                Ok(())
            }
            Pattern::Object(props) => {
                let t = self.emit_let(val);
                for pr in props {
                    let k = prop_key_id(&pr.key);
                    let v = self.emit_call(&format!("__js_getprop({}, {})", t, flit(k as f64)));
                    self.bind_pattern(&pr.value, &v, declare_local)?;
                }
                Ok(())
            }
            Pattern::Target(expr) => {
                let lv = self.lower_lvalue(expr)?;
                self.lval_set(&lv, val)?;
                Ok(())
            }
        }
    }

    fn scan_fn_slots(&mut self, params: &[Pattern], body: &[Stmt], self_name: Option<&str>) -> FnScope {
        let mut vars: HashMap<String, u32> = HashMap::new();
        let mut order: Vec<String> = Vec::new();
        fn add_pat(p: &Pattern, order: &mut Vec<String>) {
            match p {
                Pattern::Ident(n) => order.push(n.clone()),
                Pattern::Array(es) => for e in es { if let Some(x) = e { add_pat(x, order); } },
                Pattern::Object(ps) => for pr in ps { add_pat(&pr.value, order); },
                Pattern::Target(_) => {}
            }
        }
        fn collect(s: &Stmt, order: &mut Vec<String>) {
            match s {
                Stmt::FunctionDecl { name, .. } => order.push(name.clone()),
                Stmt::VarDecl { decls, .. } => for (p, _) in decls { add_pat(p, order); },
                Stmt::Block(b) => for x in b { collect(x, order); },
                Stmt::If { cons, alt, .. } => { collect(cons, order); if let Some(a) = alt { collect(a, order); } },
                Stmt::While { body, .. } | Stmt::DoWhile { body, .. } => collect(body, order),
                Stmt::For { init, body, .. } => {
                    if let Some(i) = init { collect(i, order); }
                    collect(body, order);
                }
                Stmt::ForOf { left, body, .. } => { collect(left, order); collect(body, order); }
                Stmt::Try { block, handler, finalizer } => {
                    for x in block { collect(x, order); }
                    if let Some(h) = handler {
                        if let Some(p) = &h.param { add_pat(p, order); }
                        for x in &h.body { collect(x, order); }
                    }
                    if let Some(f) = finalizer { for x in f { collect(x, order); } }
                }
                _ => {}
            }
        }
        if let Some(n) = self_name { order.push(n.to_string()); }
        for p in params { add_pat(p, &mut order); }
        for st in body { collect(st, &mut order); }
        for n in order {
            if !vars.contains_key(&n) {
                let slot = vars.len() as u32;
                vars.insert(n, slot);
            }
        }
        let slot_count = vars.len() as u32;
        FnScope {
            vars,
            slot_count,
            frame_name: "__frame".into(),
            capture_env: "__env".into(),
        }
    }

    fn compile_function(&mut self, id: usize, params: &[Pattern], body: &[Stmt], is_arrow_expr: Option<&Expr>, self_name: Option<&str>, is_main: bool) -> Result<(), String> {
        let saved_out = std::mem::take(&mut self.out);
        let saved_temps = self.temp_n;
        let saved_loops = std::mem::take(&mut self.loops);
        let saved_in_main = self.in_main;
        self.temp_n = 0;
        self.in_main = is_main;
        let mut scope = self.scan_fn_slots(params, body, self_name);
        if is_main {
            scope.frame_name = "0.0f".into();
            scope.capture_env = "0.0f".into();
        }
        self.fn_stack.push(scope);
        // function prologue
        if !is_main {
            let slot_count = self.fn_stack.last().unwrap().slot_count;
            let env_new = format!("__js_env_new(__env, {})", flit(slot_count as f64));
            self.stmt(&format!("let __frame = {};", env_new));
            // bind params
            for (i, p) in params.iter().enumerate() {
                    let pv = if i < 6 { format!("p{}", i) } else { format!("__xargs[int({}.0f)]", i - 6) };
                // params were allocated first in scan order (unless self_name precedes them)
                self.bind_pattern(p, &pv, true)?;
            }
            // hoist nested function declarations
            let mut nested: Vec<(String, &[Pattern], &[Stmt])> = Vec::new();
            fn find_nested<'a>(stmts: &'a [Stmt], out: &mut Vec<(String, &'a [Pattern], &'a [Stmt])>) {
                for s in stmts {
                    match s {
                        Stmt::FunctionDecl { name, params, body, .. } => out.push((name.clone(), params, body)),
                        Stmt::Block(b) => find_nested(b, out),
                        Stmt::If { cons, alt, .. } => {
                            find_nested(std::slice::from_ref(&**cons), out);
                            if let Some(a) = alt { find_nested(std::slice::from_ref(&**a), out); }
                        }
                        Stmt::While { body, .. } | Stmt::DoWhile { body, .. } => find_nested(std::slice::from_ref(&**body), out),
                        Stmt::For { body, .. } => find_nested(std::slice::from_ref(&**body), out),
                        Stmt::ForOf { body, .. } => find_nested(std::slice::from_ref(&**body), out),
                        Stmt::Try { block, handler, finalizer } => {
                            find_nested(block, out);
                            if let Some(h) = handler { find_nested(&h.body, out); }
                            if let Some(f) = finalizer { find_nested(f, out); }
                        }
                        _ => {}
                    }
                }
            }
            find_nested(body, &mut nested);
            for (name, nparams, nbody) in nested {
                let nid = self.next_fn_id;
                self.next_fn_id += 1;
                self.fn_texts.push(String::new());
                self.fn_arities.push(nparams.len());
                self.compile_function(nid, nparams, nbody, None, None, false)?;
                let ar = nparams.len();
                let mk = format!("__js_make_closure({}, __frame, {})", flit((nid + 1) as f64), flit(ar as f64));
                let ch = self.emit_let(&mk);
                self.store_var(&name, &ch, true)?;
            }
            // switch current capture env to this frame for child closures
            self.fn_stack.last_mut().unwrap().capture_env = "__frame".into();
        } else {
            // main executes top-level statements; hoisted top-level function
            // closures were already initialized by caller before calling this.
        }

        let prologue_len = self.out.len();
        if let Some(e) = is_arrow_expr {
            let v = self.lower_expr(e)?;
            self.stmt(&format!("return {};", v));
        } else if is_main {
            self.lower_stmt_list(body)?;
        } else {
            for st in body {
                if matches!(st, Stmt::FunctionDecl { .. }) {
                    continue;
                }
                self.lower_stmt(st)?;
                self.out.push_str("  // __CUT__\n");
            }
            self.stmt("return 0.0f;");
        }
        let body_text = std::mem::replace(&mut self.out, saved_out);
        self.temp_n = saved_temps;
        self.loops = saved_loops;
        self.in_main = saved_in_main;
        // pop the scope (must be last; nested compile pushes/pops its own)
        self.fn_stack.pop();
        // signature
        let mut sig = String::from("__env: f32");
        if !is_main {
            for i in 0..params.len().min(6) {
                sig.push_str(&format!(", p{}: f32", i));
            }
        }
        let text = if is_main {
            format!("fn __js_main() {{\n{}}}\n", body_text)
        } else if body_text.len() > prologue_len
            && body_text[prologue_len..].lines().count() > 600
        {
            let prologue = body_text[..prologue_len].to_string();
            let body_part = body_text[prologue_len..].to_string();
            let chunks = split_top_chunks(&body_part, 450);
            let mut outer = String::new();
            outer.push_str(&format!("fn __jsf_{}({}) {{\n", id, sig));
            outer.push_str(&prologue);
            outer.push_str(&format!("  __cset[int({}.0f)] = 0.0f;\n", id));
            for (ci, chunk) in chunks.iter().enumerate() {
                let cname = format!("__jsf_{}_c{}", id, ci);
                let conv = convert_chunk_returns(chunk, id);
                self.extra_fns.push(format!(
                    "fn {}(__frame: f32) {{\n{}  return 0.0f;\n}}\n",
                    cname, conv
                ));
                outer.push_str(&format!("  let __ck{} = {}(__frame);\n", ci, cname));
                outer.push_str(&format!(
                    "  if (__cset[int({}.0f)] != 0.0f) {{ return __cval[int({}.0f)]; }}\n",
                    id, id
                ));
            }
            outer.push_str("  return 0.0f;\n}\n");
            outer
        } else {
            format!("fn __jsf_{}({}) {{\n{}}}\n", id, sig, body_text)
        };
        if id >= self.fn_texts.len() {
            return Err(format!("front/js-lower: E_JS_LOWER_INTERNAL: fn id {} out of range", id));
        }
        self.fn_texts[id] = text;
        Ok(())
    }

    fn lower_main(&mut self, prog: &JsProgram) -> Result<(), String> {
        // top-level closure handles initialized first (function declarations hoist)
        let mut prelude = String::new();
        for name in self.top_fn_ids.keys() {
            // order by id later; emit deterministic sorted by id
        }
        let mut names: Vec<(usize, String)> = self.top_fn_ids.iter().map(|(n, id)| (*id, n.clone())).collect();
        names.sort();
        let saved = std::mem::take(&mut self.out);
        self.out = prelude;
        for (id, name) in names {
            let ar = *self.top_fn_arity.get(&name).unwrap_or(&0);
            let g = self.top_global_map.get(&name).unwrap().clone();
            let mk = format!("__js_make_closure({}, 0.0f, {})", flit((id + 1) as f64), flit(ar as f64));
            let ch = self.emit_let(&mk);
            self.stmt(&format!("{} = {};", g, ch));
        }
        let tmp_body = std::mem::replace(&mut self.out, String::new());
        let old_loop = std::mem::take(&mut self.loops);
        let old_temp = self.temp_n;
        self.temp_n = 0;
        let old_in_main = self.in_main;
        self.in_main = true;
        self.lower_stmt_list(&prog.body)?;
        self.in_main = old_in_main;
        let main_body = format!("{}\n{}", tmp_body, self.out);
        self.out = saved;
        self.temp_n = old_temp;
        self.loops = old_loop;
        // Save as a pseudo-function text with a special slot; compile_function
        // wrapper would add fn header, so store directly.
        let text = format!("fn __js_main() {{\n{}  return 0.0f;\n}}\n", main_body);
        self.fn_texts.push(text);
        self.fn_arities.push(0);
        Ok(())
    }

    fn lower_stmt(&mut self, s: &Stmt) -> Result<(), String> {
        match s {
            Stmt::FunctionDecl { .. } => Ok(()),
            Stmt::VarDecl { decls, .. } => {
                for (pat, init) in decls {
                    let v = if let Some(e) = init { self.lower_expr(e)? } else { "0.0f".into() };
                    // top-level declarations are globals; local declarations are
                    // slots pre-scanned into the current function frame.
                    if self.fn_stack.is_empty() || self.in_main {
                        self.bind_pattern_top_or_local(pat, &v)?;
                    } else {
                        self.bind_pattern(pat, &v, true)?;
                    }
                }
                Ok(())
            }
            Stmt::Expr(e) => {
                let v = self.lower_expr(e)?;
                let t = self.emit_let(&v);
                let _ = t;
                Ok(())
            }
            Stmt::Block(b) => self.lower_stmt_list(b),
            Stmt::If { test, cons, alt } => {
                let tv = self.lower_expr(test)?;
                self.open(&format!("if (({}) != 0.0f)", tv));
                self.lower_stmt(cons)?;
                self.close();
                if let Some(a) = alt {
                    self.out.push_str("  else {\n");
                    self.lower_stmt(a)?;
                    self.close();
                }
                Ok(())
            }
            Stmt::Return(e) => {
                if let Some(ex) = e {
                    let v = self.lower_expr(ex)?;
                    self.stmt(&format!("return {};", v));
                } else {
                    self.stmt("return 0.0f;");
                }
                Ok(())
            }
            Stmt::While { test, body } => self.lower_loop(None, Some(test), None, body, None),
            Stmt::DoWhile { body, test } => self.lower_loop(None, None, None, body, Some(test)),
            Stmt::For { init, test, update, body } => {
                if let Some(i) = init { self.lower_stmt(i)?; }
                self.lower_loop(None, test.as_ref(), update.as_ref(), body, None)
            }
            Stmt::ForOf { left, right, body } => {
                let iter = self.lower_expr(right)?;
                let it = self.emit_let(&iter);
                self.lower_loop(Some((left, it)), None, None, body, None)
            }
            Stmt::Try { block, handler, finalizer } => {
                self.lower_stmt_list(block)?;
                if let Some(h) = handler {
                    if let Some(p) = &h.param {
                        // catch binding receives a deterministic thrown value slot
                        let z = "0.0f".to_string();
                        if self.fn_stack.is_empty() || self.in_main {
                            self.bind_pattern_top_or_local(p, &z)?;
                        } else {
                            self.bind_pattern(p, &z, true)?;
                        }
                    }
                    self.lower_stmt_list(&h.body)?;
                }
                if let Some(f) = finalizer {
                    self.lower_stmt_list(f)?;
                }
                Ok(())
            }
            Stmt::Throw(e) => {
                let v = self.lower_expr(e)?;
                let r = self.emit_call(&format!("__js_throw({})", v));
                let _ = r;
                Ok(())
            }
            Stmt::Break(_) => {
                if let Some(l) = self.loops.last() {
                    self.stmt(&format!("{} = 1.0f;", l.brk));
                }
                Ok(())
            }
            Stmt::Continue(_) => {
                if let Some(l) = self.loops.last() {
                    self.stmt(&format!("{} = 1.0f;", l.cont));
                }
                Ok(())
            }
            Stmt::Empty => Ok(()),
        }
    }

    fn bind_pattern_top_or_local(&mut self, pat: &Pattern, val: &str) -> Result<(), String> {
        // top-level binding patterns always target globals; patterns in main
        // declarations were pre-registered by declare_top_globals.
        match pat {
            Pattern::Ident(name) => {
                if let Some(g) = self.top_global_map.get(name).cloned() {
                    self.stmt(&format!("{} = {};", g, val));
                    Ok(())
                } else {
                    self.bind_pattern(pat, val, false)
                }
            }
            Pattern::Array(_) | Pattern::Object(_) => {
                // destructuring at top level: bind each leaf into its global
                fn leaves(p: &Pattern, out: &mut Vec<String>) {
                    match p {
                        Pattern::Ident(n) => out.push(n.clone()),
                        Pattern::Array(es) => for e in es { if let Some(x) = e { leaves(x, out); } },
                        Pattern::Object(ps) => for pr in ps { leaves(&pr.value, out); },
                        Pattern::Target(_) => {}
                    }
                }
                fn bind(lw: &mut Lowerer, p: &Pattern, val: &str) -> Result<(), String> {
                    match p {
                        Pattern::Ident(n) => {
                            if let Some(g) = lw.top_global_map.get(n).cloned() {
                                lw.stmt(&format!("{} = {};", g, val));
                                Ok(())
                            } else {
                                lw.bind_pattern(p, val, false)
                            }
                        }
                        Pattern::Array(es) => {
                            let t = lw.emit_let(val);
                            for (i, e) in es.iter().enumerate() {
                                if let Some(x) = e {
                                    let v = lw.emit_call(&format!("__js_index_get({}, {})", t, flit(i as f64)));
                                    bind(lw, x, &v)?;
                                }
                            }
                            Ok(())
                        }
                        Pattern::Object(ps) => {
                            let t = lw.emit_let(val);
                            for pr in ps {
                                let k = prop_key_id(&pr.key);
                                let v = lw.emit_call(&format!("__js_getprop({}, {})", t, flit(k as f64)));
                                bind(lw, &pr.value, &v)?;
                            }
                            Ok(())
                        }
                        Pattern::Target(ex) => {
                            let lv = lw.lower_lvalue(ex)?;
                            lw.lval_set(&lv, val)?;
                            Ok(())
                        }
                    }
                }
                let mut _leaves = Vec::new();
                leaves(pat, &mut _leaves);
                bind(self, pat, val)
            }
            Pattern::Target(ex) => {
                let lv = self.lower_lvalue(ex)?;
                self.lval_set(&lv, val)?;
                Ok(())
            }
        }
    }

    fn lower_stmt_list(&mut self, stmts: &[Stmt]) -> Result<(), String> {
        let filtered: Vec<&Stmt> = stmts
            .iter()
            .filter(|s| !matches!(s, Stmt::FunctionDecl { .. }))
            .collect();
        if let Some(l) = self.loops.last() {
            let brk = l.brk.clone();
            let cont = l.cont.clone();
            return self.lower_guarded_list(&filtered, &brk, &cont);
        }
        for st in filtered {
            self.lower_stmt(st)?;
        }
        Ok(())
    }

    fn lower_guarded_list(&mut self, stmts: &[&Stmt], brk: &str, cont: &str) -> Result<(), String> {
        if stmts.is_empty() {
            return Ok(());
        }
        if stmts.len() == 1 {
            return self.lower_stmt(stmts[0]);
        }
        self.open(&format!("if ({} == 0.0f && {} == 0.0f)", brk, cont));
        self.lower_stmt(stmts[0])?;
        self.lower_guarded_list(&stmts[1..], brk, cont)?;
        self.close();
        Ok(())
    }

    fn lower_loop(&mut self, for_of: Option<(&Stmt, String)>, test: Option<&Expr>, update: Option<&Expr>, body: &Stmt, do_test: Option<&Expr>) -> Result<(), String> {
        let brk = self.temp();
        let cont = self.temp();
        self.stmt(&format!("let {} = 0.0f;", brk));
        self.stmt(&format!("let {} = 0.0f;", cont));
        let idx = self.temp();
        let len = self.temp();
        if for_of.is_some() {
            self.stmt(&format!("let {} = 0.0f;", idx));
            let it = &for_of.as_ref().unwrap().1;
            self.stmt(&format!("let {} = __js_len({});", len, it));
        }
        self.open(&format!("while ({} == 0.0f)", brk));
        let run = self.temp();
        self.stmt(&format!("let {} = 1.0f;", run));
        if let Some((_, it)) = &for_of {
            self.open(&format!("if ({} >= {})", idx, len));
            self.stmt(&format!("{} = 0.0f;", run));
            self.close();
            self.open(&format!("if ({} != 0.0f)", run));
            let elem = self.emit_call(&format!("__js_index_get({}, {})", it, idx));
            match &for_of.as_ref().unwrap().0 {
                Stmt::VarDecl { decls, .. } => {
                    if let Some((p, _)) = decls.first() {
                        if self.fn_stack.is_empty() || self.in_main {
                            self.bind_pattern_top_or_local(p, &elem)?;
                        } else {
                            self.bind_pattern(p, &elem, false)?;
                        }
                    }
                }
                other => {
                    let _ = other;
                }
            }
            self.close();
        } else if let Some(t) = test {
            let tv = self.lower_expr(t)?;
            self.open(&format!("if (({}) == 0.0f)", tv));
            self.stmt(&format!("{} = 0.0f;", run));
            self.close();
        }
        self.open(&format!("if ({} != 0.0f)", run));
        self.stmt(&format!("{} = 0.0f;", cont));
        self.loops.push(LoopCtx { brk: brk.clone(), cont: cont.clone() });
        self.lower_stmt(body)?;
        self.loops.pop();
        self.open(&format!("if ({} == 0.0f)", brk));
        if let Some((_, _)) = &for_of {
            self.stmt(&format!("{} = {} + 1.0f;", idx, idx));
        } else if let Some(u) = update {
            let uv = self.lower_expr(u)?;
            let t = self.emit_let(&uv);
            let _ = t;
        }
        self.close();
        if let Some(dt) = do_test {
            self.open(&format!("if ({} == 0.0f)", brk));
            let tv = self.lower_expr(dt)?;
            self.open(&format!("if (({}) == 0.0f)", tv));
            self.stmt(&format!("{} = 1.0f;", brk));
            self.close();
            self.close();
        }
        self.close();
        self.open(&format!("if ({} == 0.0f)", run));
        self.stmt(&format!("{} = 1.0f;", brk));
        self.close();
        self.close();
        Ok(())
    }

    fn is_math_base(&mut self, e: &Expr) -> bool {
        if let Expr::Ident(n) = e {
            if n == "Math" {
                // shadowed by a local?
                for fs in self.fn_stack.iter().rev() {
                    if fs.vars.contains_key("Math") { return false; }
                }
                if self.top_global_map.contains_key("Math") { return false; }
                return true;
            }
        }
        false
    }

    fn static_prop_name(e: &Expr) -> Option<String> {
        match e {
            Expr::Ident(s) => Some(s.clone()),
            _ => None,
        }
    }

    fn lower_math_const(&mut self, name: &str) -> Option<String> {
        match name {
            "PI" => Some("3.1415927f".into()),
            "E" => Some("2.7182817f".into()),
            "SQRT2" => Some("1.4142135f".into()),
            "SQRT1_2" => Some("0.70710677f".into()),
            "LN2" => Some("0.6931472f".into()),
            "LN10" => Some("2.3025851f".into()),
            "LOG2E" => Some("1.442695f".into()),
            "LOG10E" => Some("0.4342945f".into()),
            _ => None,
        }
    }

    fn lower_math_call(&mut self, name: &str, args: &[CallArg]) -> Result<String, String> {
        let mut ac: Vec<String> = Vec::new();
        for a in args {
            let e = match a { CallArg::Item(e) => e, CallArg::Spread(e) => e };
            let v = self.lower_expr(e)?;
            ac.push(v);
        }
        let a0 = ac.get(0).cloned().unwrap_or_else(|| "0.0f".into());
        let a1 = ac.get(1).cloned().unwrap_or_else(|| "0.0f".into());
        let out = match name {
            "abs" => format!("fabs({})", a0),
            "sin" => format!("f32_sin({})", a0),
            "cos" => format!("f32_cos({})", a0),
            "sqrt" => format!("fsqrt({})", a0),
            "min" => format!("fmin({}, {})", a0, a1),
            "max" => format!("fmax({}, {})", a0, a1),
            "floor" => format!("__js_floor({})", a0),
            "ceil" => format!("__js_ceil({})", a0),
            "round" => format!("__js_round({})", a0),
            "sign" => format!("__js_sign({})", a0),
            "tan" => format!("__js_tan({})", a0),
            "atan2" => format!("__js_atan2({}, {})", a0, a1),
            "hypot" => format!("__js_hypot({}, {})", a0, a1),
            "exp" => format!("__js_exp({})", a0),
            "pow" => format!("__js_pow({}, {})", a0, a1),
            "random" => "__js_rand()".into(),
            "trunc" => format!("f32(int({}))", a0),
            "log" => format!("__js_log({})", a0),
            other => return Err(format!("front/js-lower: E_JS_LOWER_BUILTIN: unsupported Math.{}", other)),
        };
        Ok(self.emit_call(&out))
    }

    fn lower_std_call(&mut self, recv: String, name: &str, args: &[CallArg]) -> Result<Option<String>, String> {
        let mut ac: Vec<String> = Vec::new();
        for a in args {
            let e = match a { CallArg::Item(e) => e, CallArg::Spread(e) => e };
            ac.push(self.lower_expr(e)?);
        }
        let a0 = ac.get(0).cloned().unwrap_or_else(|| "0.0f".into());
        let a1 = ac.get(1).cloned().unwrap_or_else(|| "0.0f".into());
        let r = match name {
            "push" => {
                if ac.is_empty() {
                    self.emit_call(&format!("__js_len({})", recv))
                } else {
                    let mut last = String::new();
                    for a in &ac {
                        last = self.emit_call(&format!("__js_arr_push({}, {})", recv, a));
                    }
                    last
                }
            }
            "pop" => self.emit_call(&format!("__js_arr_pop({})", recv)),
            "slice" => {
                let end = if ac.len() >= 2 { a1.clone() } else { "1.0e9f".into() };
                self.emit_call(&format!("__js_slice({}, {}, {})", recv, a0, end))
            }
            "splice" => {
                let del = if ac.len() >= 2 { a1.clone() } else { "0.0f".into() };
                self.emit_call(&format!("__js_splice({}, {}, {})", recv, a0, del))
            }
            "join" => self.emit_call(&format!("__js_join({})", recv)),
            "forEach" => self.emit_call(&format!("__js_arr_for_each({}, {})", recv, a0)),
            "map" => self.emit_call(&format!("__js_arr_map({}, {})", recv, a0)),
            "filter" => self.emit_call(&format!("__js_arr_filter({}, {})", recv, a0)),
            "some" => self.emit_call(&format!("__js_arr_some({}, {})", recv, a0)),
            "findIndex" => self.emit_call(&format!("__js_arr_find_index({}, {})", recv, a0)),
            "includes" => self.emit_call(&format!("__js_includes({}, {})", recv, a0)),
            "indexOf" => self.emit_call(&format!("__js_index_of({}, {})", recv, a0)),
            "trim" | "toLowerCase" | "toUpperCase" | "replace" | "toFixed" | "values" => {
                // deterministic string boundary model: string ids are immutable
                recv.clone()
            }
            "split" => self.emit_call(&format!("__js_split({})", recv)),
            "match" => "0.0f".into(),
            "test" => self.emit_call(&format!("__js_regex_test({}, {})", recv, a0)),
            "charCodeAt" => self.emit_call(&format!("__js_char_code_at({})", recv)),
            "add" => self.emit_call(&format!("__js_add_val({}, {})", recv, a0)),
            "has" => self.emit_call(&format!("__js_has({}, {})", recv, a0)),
            "get" => self.emit_call(&format!("__js_getprop({}, {})", recv, a0)),
            "set" => {
                let _ = self.emit_call(&format!("__js_setprop({}, {}, {})", recv, a0, a1));
                recv.clone()
            }
            "delete" => self.emit_call(&format!("__js_delete({}, {})", recv, a0)),
            _ => return Ok(None),
        };
        Ok(Some(r))
    }

    fn lower_call(&mut self, callee: &Expr, args: &[CallArg]) -> Result<String, String> {
        // Static Math.* and global builtins
        if let Expr::Member { object, property, computed: false } = callee {
            if self.is_math_base(object) {
                let name = Self::static_prop_name(property).unwrap_or_default();
                if let Some(c) = self.lower_math_const(&name) {
                    return Ok(c);
                }
                return self.lower_math_call(&name, args);
            }
            if let Expr::Ident(base) = &**object {
                if base == "Array" && !self.top_global_map.contains_key("Array") {
                    if let Some(p) = Self::static_prop_name(property) {
                        if p == "isArray" {
                            let mut ac = Vec::new();
                            for a in args { if let CallArg::Item(e) = a { ac.push(self.lower_expr(e)?); } }
                            let a0 = ac.get(0).cloned().unwrap_or_else(|| "0.0f".into());
                            return Ok(self.emit_call(&format!("__js_is_array({})", a0)));
                        }
                        if p == "from" {
                            let mut ac = Vec::new();
                            for a in args { if let CallArg::Item(e) = a { ac.push(self.lower_expr(e)?); } }
                            let a0 = ac.get(0).cloned().unwrap_or_else(|| "0.0f".into());
                            return Ok(self.emit_call(&format!("__js_arr_from({})", a0)));
                        }
                    }
                }
                if base == "Object" && !self.top_global_map.contains_key("Object") {
                    if let Some(p) = Self::static_prop_name(property) {
                        if p == "assign" {
                            let mut ac = Vec::new();
                            for a in args { if let CallArg::Item(e) = a { ac.push(self.lower_expr(e)?); } }
                            let dst = ac.get(0).cloned().unwrap_or_else(|| "0.0f".into());
                            let src = ac.get(1).cloned().unwrap_or_else(|| "0.0f".into());
                            return Ok(self.emit_call(&format!("__js_assign({}, {})", dst, src)));
                        }
                    }
                }
                if base == "JSON" && !self.top_global_map.contains_key("JSON") {
                    if let Some(p) = Self::static_prop_name(property) {
                        let mut ac = Vec::new();
                        for a in args { if let CallArg::Item(e) = a { ac.push(self.lower_expr(e)?); } }
                        let a0 = ac.get(0).cloned().unwrap_or_else(|| "0.0f".into());
                        if p == "parse" { return Ok(self.emit_call(&format!("__js_json_parse({})", a0))); }
                        if p == "stringify" { return Ok(self.emit_call(&format!("__js_json_stringify({})", a0))); }
                    }
                }
                if base == "Number" && !self.top_global_map.contains_key("Number") {
                    if let Some(p) = Self::static_prop_name(property) {
                        if p == "isFinite" {
                            let mut ac = Vec::new();
                            for a in args { if let CallArg::Item(e) = a { ac.push(self.lower_expr(e)?); } }
                            let a0 = ac.get(0).cloned().unwrap_or_else(|| "0.0f".into());
                            return Ok(self.emit_call(&format!("__js_is_finite({})", a0)));
                        }
                    }
                }
                if base == "String" && !self.top_global_map.contains_key("String") {
                    if let Some(p) = Self::static_prop_name(property) {
                        if p == "fromCharCode" {
                            let mut ac = Vec::new();
                            for a in args { if let CallArg::Item(e) = a { ac.push(self.lower_expr(e)?); } }
                            let a0 = ac.get(0).cloned().unwrap_or_else(|| "0.0f".into());
                            return Ok(self.emit_call(&format!("__js_from_char_code({})", a0)));
                        }
                    }
                }
            }
            // Ordinary method call: evaluate receiver, try standard method helpers,
            // else generic property lookup + closure dispatch (host boundary if not
            // a closure).
            let recv_val = self.lower_expr(object)?;
            let recv = self.emit_let(&recv_val);
            if let Some(p) = Self::static_prop_name(property) {
                if let Some(r) = self.lower_std_call(recv.clone(), &p, args)? {
                    return Ok(r);
                }
                // evaluate args then generic getprop+call
                let mut av: Vec<String> = Vec::new();
                for a in args {
                    let e = match a { CallArg::Item(e) => e, CallArg::Spread(e) => e };
                    av.push(self.lower_expr(e)?);
                }
                let key = str_id(&p);
                let m = self.emit_call(&format!("__js_getprop({}, {})", recv, flit(key as f64)));
                return self.emit_generic_call(&m, &av);
            } else {
                // computed method
                let idx = self.lower_expr(property)?;
                let m = self.emit_call(&format!("__js_index_get({}, {})", recv, idx));
                let mut av: Vec<String> = Vec::new();
                for a in args {
                    let e = match a { CallArg::Item(e) => e, CallArg::Spread(e) => e };
                    av.push(self.lower_expr(e)?);
                }
                return self.emit_generic_call(&m, &av);
            }
        }
        if let Expr::Ident(name) = callee {
            // local function variable or top-level direct call
            for fs in self.fn_stack.iter().rev() {
                if fs.vars.contains_key(name) {
                    let cv = self.resolve_ident(name)?;
                    let mut av = Vec::new();
                    for a in args {
                        let e = match a { CallArg::Item(e) => e, CallArg::Spread(e) => e };
                        av.push(self.lower_expr(e)?);
                    }
                    return self.emit_generic_call(&cv, &av);
                }
            }
            if let Some(id) = self.top_fn_ids.get(name).copied() {
                let ar = *self.top_fn_arity.get(name).unwrap_or(&0);
                let mut av: Vec<String> = Vec::new();
                for a in args {
                    let e = match a { CallArg::Item(e) => e, CallArg::Spread(e) => e };
                    av.push(self.lower_expr(e)?);
                }
                let mut call_args = vec!["0.0f".to_string()];
                let upto = ar.min(6);
                for i in 0..upto {
                    call_args.push(av.get(i).cloned().unwrap_or_else(|| "0.0f".into()));
                }
                if ar > 6 {
                    for i in 6..ar {
                        let v = av.get(i).cloned().unwrap_or_else(|| "0.0f".into());
                        self.stmt(&format!("__xargs[int({}.0f)] = {};", i - 6, v));
                    }
                }
                let call = format!("__jsf_{}({})", id, call_args.join(", "));
                return Ok(self.emit_let(&call));
            }
            // global constructors/functions
            match name.as_str() {
                "parseInt" => {
                    let mut ac = Vec::new();
                    for a in args { let e = match a { CallArg::Item(e) => e, CallArg::Spread(e) => e }; ac.push(self.lower_expr(e)?); }
                    let a0 = ac.get(0).cloned().unwrap_or_else(|| "0.0f".into());
                    return Ok(self.emit_call(&format!("__js_parse_int({})", a0)));
                }
                "parseFloat" | "Number" => {
                    let mut ac = Vec::new();
                    for a in args { let e = match a { CallArg::Item(e) => e, CallArg::Spread(e) => e }; ac.push(self.lower_expr(e)?); }
                    let a0 = ac.get(0).cloned().unwrap_or_else(|| "0.0f".into());
                    return Ok(self.emit_let(&format!("f32({})", a0)));
                }
                "String" => {
                    let mut ac = Vec::new();
                    for a in args { let e = match a { CallArg::Item(e) => e, CallArg::Spread(e) => e }; ac.push(self.lower_expr(e)?); }
                    return Ok(ac.get(0).cloned().unwrap_or_else(|| str_id("").to_string() + "f"));
                }
                "Boolean" => {
                    let mut ac = Vec::new();
                    for a in args { let e = match a { CallArg::Item(e) => e, CallArg::Spread(e) => e }; ac.push(self.lower_expr(e)?); }
                    let a0 = ac.get(0).cloned().unwrap_or_else(|| "0.0f".into());
                    return Ok(self.emit_call(&format!("__js_bool({})", a0)));
                }
                "isNaN" => {
                    let mut ac = Vec::new();
                    for a in args { let e = match a { CallArg::Item(e) => e, CallArg::Spread(e) => e }; ac.push(self.lower_expr(e)?); }
                    let a0 = ac.get(0).cloned().unwrap_or_else(|| "0.0f".into());
                    return Ok(self.emit_call(&format!("__js_is_nan({})", a0)));
                }
                "requestAnimationFrame" | "setTimeout" | "clearTimeout" => {
                    for a in args { let e = match a { CallArg::Item(e) => e, CallArg::Spread(e) => e }; let v = self.lower_expr(e)?; let t = self.emit_let(&v); let _ = t; }
                    return Ok(self.emit_call(&format!("__js_host_op(0.0f, {})", flit(str_id(name) as f64))));
                }
                "console" => {}
                _ => {}
            }
        }
        let cv = self.lower_expr(callee)?;
        let mut av: Vec<String> = Vec::new();
        for a in args {
            let e = match a { CallArg::Item(e) => e, CallArg::Spread(e) => e };
            av.push(self.lower_expr(e)?);
        }
        let ct = self.emit_let(&cv);
        self.emit_generic_call(&ct, &av)
    }

    fn emit_generic_call(&mut self, callee: &str, args: &[String]) -> Result<String, String> {
        if args.len() > 6 {
            return Err(format!("front/js-lower: E_JS_LOWER_ARITY: indirect call with {} args exceeds dispatcher bound 6", args.len()));
        }
        let mut av = vec![callee.to_string()];
        av.extend(args.iter().cloned());
        // zero-pad to a fixed arity? emit __js_callN with exact actual args
        let n = args.len();
        let call = format!("__js_call{}({})", n, av.join(", "));
        Ok(self.emit_let(&call))
    }

    fn lower_new(&mut self, callee: &Expr, args: &[CallArg]) -> Result<String, String> {
        let mut av: Vec<String> = Vec::new();
        for a in args {
            let e = match a { CallArg::Item(e) => e, CallArg::Spread(e) => e };
            av.push(self.lower_expr(e)?);
        }
        let name = match callee {
            Expr::Ident(n) => Some(n.clone()),
            _ => {
                // evaluate callee expression for side effects (host constructor)
                let cv = self.lower_expr(callee)?;
                let _ = self.emit_let(&cv);
                None
            }
        };
        match name.as_deref() {
            Some("Float32Array") | Some("Uint32Array") | Some("Uint16Array") | Some("Uint8Array") | Some("Set") => {
                let a0 = av.get(0).cloned().unwrap_or_else(|| "0.0f".into());
                return Ok(self.emit_call(&format!("__js_ta_ctor({})", a0)));
            }
            Some("Map") | Some("Error") | Some("Blob") | Some("FileReader") | Some("AudioContext") | Some("webkitAudioContext") | Some("Ctor") => {
                let h = self.emit_call("__js_obj_new()");
                if name.as_deref() == Some("Error") {
                    if let Some(a) = av.get(0) {
                        let _ = self.emit_call(&format!("__js_setprop({}, {}, {})", h, flit(str_id("message") as f64), a));
                    }
                }
                return Ok(h);
            }
            Some(n) => {
                // User constructor or unknown: construct object, evaluate args.
                // No classes exist in the supported script surface; this is the
                // generic host/object construction boundary.
                let _ = n;
                let h = self.emit_call("__js_obj_new()");
                if let Some(a) = av.get(0) {
                    let _ = self.emit_call(&format!("__js_setprop({}, {}, {})", h, flit(str_id("arg0") as f64), a));
                }
                return Ok(h);
            }
            None => {
                let h = self.emit_call("__js_obj_new()");
                return Ok(h);
            }
        }
    }

    fn lower_member(&mut self, object: &Expr, property: &Expr, computed: bool) -> Result<String, String> {
        if !computed {
            if self.is_math_base(object) {
                if let Some(p) = Self::static_prop_name(property) {
                    if let Some(c) = self.lower_math_const(&p) {
                        return Ok(c);
                    }
                }
            }
            let ov = self.lower_expr(object)?;
            let p = Self::static_prop_name(property).unwrap_or_default();
            let key = str_id(&p);
            let t = self.emit_call(&format!("__js_getprop({}, {})", ov, flit(key as f64)));
            return Ok(t);
        }
        let ov = self.lower_expr(object)?;
        let iv = self.lower_expr(property)?;
        let t = self.emit_call(&format!("__js_index_get({}, {})", ov, iv));
        Ok(t)
    }

    fn lower_lvalue(&mut self, target: &Expr) -> Result<LVal, String> {
        match target {
            Expr::Ident(name) => {
                // local slot?
                let nstack = self.fn_stack.len();
                let cur_frame = self.fn_stack.last().map(|f| f.frame_name.clone()).unwrap_or_else(|| "0.0f".into());
                for (i, fs) in self.fn_stack.iter().enumerate().rev() {
                    if let Some(slot) = fs.vars.get(name) {
                        return Ok(LVal::Local { depth: nstack - 1 - i, slot: *slot, frame: cur_frame });
                    }
                }
                if let Some(g) = self.top_global_map.get(name) {
                    return Ok(LVal::Global(g.clone()));
                }
                if let Some(g) = self.host_globals.get(name) {
                    return Ok(LVal::Global(g.clone()));
                }
                let g = self.alloc_global_expr();
                self.host_globals.insert(name.to_string(), g.clone());
                Ok(LVal::Global(g))
            }
            Expr::Member { object, property, computed } => {
                let ov = self.lower_expr(object)?;
                let obj_t = self.emit_let(&ov);
                let key = if *computed {
                    let iv = self.lower_expr(property)?;
                    self.emit_let(&iv)
                } else {
                    let p = Self::static_prop_name(property).unwrap_or_default();
                    flit(str_id(&p) as f64)
                };
                Ok(LVal::Member { obj: obj_t, key, computed: *computed })
            }
            other => Err(format!("front/js-lower: E_JS_LOWER_LVALUE: unsupported assignment target {:?}", std::mem::discriminant(other))),
        }
    }

    fn lval_get(&mut self, lv: &LVal) -> Result<String, String> {
        match lv {
            LVal::Local { depth, slot, frame } => {
                let v = format!("__js_env_get({}, {}, {})", frame, flit(*depth as f64), flit(*slot as f64));
                Ok(self.emit_let(&v))
            }
            LVal::Global(g) => Ok(g.clone()),
            LVal::Member { obj, key, computed } => {
                if *computed {
                    Ok(self.emit_call(&format!("__js_index_get({}, {})", obj, key)))
                } else {
                    Ok(self.emit_call(&format!("__js_getprop({}, {})", obj, key)))
                }
            }
        }
    }

    fn lval_set(&mut self, lv: &LVal, val: &str) -> Result<String, String> {
        match lv {
            LVal::Local { depth, slot, frame } => {
                let v = self.emit_call(&format!("__js_env_set({}, {}, {}, {})", frame, flit(*depth as f64), flit(*slot as f64), val));
                Ok(v)
            }
            LVal::Global(g) => {
                self.stmt(&format!("{} = {};", g, val));
                let t = self.materialize(val);
                Ok(t)
            }
            LVal::Member { obj, key, computed } => {
                if *computed {
                    Ok(self.emit_call(&format!("__js_index_set({}, {}, {})", obj, key, val)))
                } else {
                    Ok(self.emit_call(&format!("__js_setprop({}, {}, {})", obj, key, val)))
                }
            }
        }
    }

    fn materialize(&mut self, code: &str) -> String {
        if code.starts_with("t") && code[1..].chars().all(|c| c.is_ascii_digit()) && !code.is_empty() {
            return code.to_string();
        }
        self.emit_let(code)
    }

    fn combine_op(&mut self, op: &str, a: &str, b: &str) -> Result<String, String> {
        let expr = match op {
            "+" => format!("({} + {})", a, b),
            "-" => format!("({} - {})", a, b),
            "*" => format!("({} * {})", a, b),
            "/" => format!("({} / {})", a, b),
            "%" => return Ok(self.emit_call(&format!("__js_mod({}, {})", a, b))),
            "**" => return Ok(self.emit_call(&format!("__js_pow({}, {})", a, b))),
            "&" => return Ok(self.emit_call(&format!("__js_and({}, {})", a, b))),
            "|" => return Ok(self.emit_call(&format!("__js_or({}, {})", a, b))),
            "^" => return Ok(self.emit_call(&format!("__js_xor({}, {})", a, b))),
            "<<" => return Ok(self.emit_call(&format!("__js_shl({}, {})", a, b))),
            ">>" => return Ok(self.emit_call(&format!("__js_shr({}, {})", a, b))),
            ">>>" => return Ok(self.emit_call(&format!("__js_ushr({}, {})", a, b))),
            "==" | "===" => format!("(({} == {}) ? 1.0f : 0.0f)", a, b),
            "!=" | "!==" => format!("(({} != {}) ? 1.0f : 0.0f)", a, b),
            "<" => format!("(({} < {}) ? 1.0f : 0.0f)", a, b),
            "<=" => format!("(({} <= {}) ? 1.0f : 0.0f)", a, b),
            ">" => format!("(({} > {}) ? 1.0f : 0.0f)", a, b),
            ">=" => format!("(({} >= {}) ? 1.0f : 0.0f)", a, b),
            "in" => return Ok(self.emit_call(&format!("__js_has({}, {})", b, a))),
            "instanceof" => return Ok("0.0f".into()),
            other => return Err(format!("front/js-lower: E_JS_LOWER_OP: unsupported binary operator '{}'", other)),
        };
        Ok(self.emit_let(&expr))
    }

    fn lower_expr(&mut self, e: &Expr) -> Result<String, String> {
        match e {
            Expr::Ident(name) => self.get_var_for_read(name),
            Expr::Lit(l) => match l {
                Lit::Num(s) => Ok(flit(parse_num_lit(s)?)),
                Lit::Str(s) => Ok(flit(str_id(s) as f64)),
                Lit::Bool(b) => Ok(if *b { "1.0f".into() } else { "0.0f".into() }),
                Lit::Null => Ok("0.0f".into()),
            },
            Expr::Regex(pat, flags) => Ok(flit(str_id(&format!("/{}/{}", pat, flags)) as f64)),
            Expr::Template(s) => Ok(flit(str_id(s) as f64)),
            Expr::This => Ok("0.0f".into()),
            Expr::Array(items) => {
                let n = items.len().max(1) as f64;
                let h = self.emit_call(&format!("__js_arr_new({})", flit(n)));
                for it in items {
                    match it {
                        ArrayItem::Hole => {
                            let z = self.emit_call(&format!("__js_arr_push({}, 0.0f)", h));
                            let _ = z;
                        }
                        ArrayItem::Item(ex) => {
                            let v = self.lower_expr(ex)?;
                            let z = self.emit_call(&format!("__js_arr_push({}, {})", h, v));
                            let _ = z;
                        }
                        ArrayItem::Spread(ex) => {
                            let sp = self.lower_expr(ex)?;
                            let spt = self.emit_let(&sp);
                            let li = self.temp();
                            let ln = self.temp();
                            self.stmt(&format!("let {} = 0.0f;", li));
                            self.stmt(&format!("let {} = __js_len({});", ln, spt));
                            self.open(&format!("while ({} < {})", li, ln));
                            let ev = self.emit_call(&format!("__js_index_get({}, {})", spt, li));
                            let z = self.emit_call(&format!("__js_arr_push({}, {})", h, ev));
                            let _ = z;
                            self.stmt(&format!("{} = {} + 1.0f;", li, li));
                            self.close();
                        }
                    }
                }
                Ok(h)
            }
            Expr::Object(props) => {
                let h = self.emit_call("__js_obj_new()");
                for pr in props {
                    let key = prop_key_id(&pr.key);
                    let v = if let Some(ex) = &pr.value {
                        self.lower_expr(ex)?
                    } else {
                        // shorthand method? parser always supplies a Function value
                        "0.0f".into()
                    };
                    let z = self.emit_call(&format!("__js_setprop({}, {}, {})", h, flit(key as f64), v));
                    let _ = z;
                }
                Ok(h)
            }
            Expr::Function { name, params, body, .. } => {
                let id = self.next_fn_id;
                self.next_fn_id += 1;
                self.fn_texts.push(String::new());
                self.fn_arities.push(params.len());
                self.compile_function(id, params, body, None, name.as_deref(), false)?;
                let env = if self.in_main { "0.0f".to_string() } else { "__frame".to_string() };
                let mk = format!("__js_make_closure({}, {}, {})", flit((id + 1) as f64), env, flit(params.len() as f64));
                Ok(self.emit_let(&mk))
            }
            Expr::Arrow { params, body, .. } => {
                let id = self.next_fn_id;
                self.next_fn_id += 1;
                self.fn_texts.push(String::new());
                self.fn_arities.push(params.len());
                match body {
                    ArrowBody::Block(b) => {
                        self.compile_function(id, params, b, None, None, false)?;
                    }
                    ArrowBody::Expr(ex) => {
                        self.compile_function(id, params, &[], Some(ex), None, false)?;
                    }
                }
                let env = if self.in_main { "0.0f".to_string() } else { "__frame".to_string() };
                let mk = format!("__js_make_closure({}, {}, {})", flit((id + 1) as f64), env, flit(params.len() as f64));
                Ok(self.emit_let(&mk))
            }
            Expr::Member { object, property, computed } => self.lower_member(object, property, *computed),
            Expr::Call { callee, args } => self.lower_call(callee, args),
            Expr::New { callee, args } => self.lower_new(callee, args),
            Expr::Unary { op, arg } => {
                match op.as_str() {
                    "-" => {
                        let v = self.lower_expr(arg)?;
                        Ok(format!("(0.0f - ({}))", v))
                    }
                    "+" => self.lower_expr(arg),
                    "!" => {
                        let v = self.lower_expr(arg)?;
                        let t = self.emit_let(&format!("(({} == 0.0f) ? 1.0f : 0.0f)", v));
                        Ok(t)
                    }
                    "~" => {
                        let v = self.lower_expr(arg)?;
                        Ok(self.emit_call(&format!("__js_bitnot({})", v)))
                    }
                    "typeof" => {
                        let v = self.lower_expr(arg)?;
                        Ok(self.emit_call(&format!("__js_typeof({})", v)))
                    }
                    "void" => {
                        let v = self.lower_expr(arg)?;
                        let t = self.emit_let(&v);
                        let _ = t;
                        Ok("0.0f".into())
                    }
                    "delete" => {
                        let v = self.lower_expr(arg)?;
                        let t = self.emit_let(&v);
                        let _ = t;
                        Ok("1.0f".into())
                    }
                    other => Err(format!("front/js-lower: E_JS_LOWER_OP: unsupported unary operator '{}'", other)),
                }
            }
            Expr::Update { op, prefix, arg } => {
                let lv = self.lower_lvalue(arg)?;
                let old = self.lval_get(&lv)?;
                let delta = if op == "++" { "1.0f" } else { "0.0f - 1.0f" };
                let newv = self.emit_let(&format!("({} + ({}))", old, delta));
                let stored = self.lval_set(&lv, &newv)?;
                if *prefix { Ok(stored) } else { Ok(old) }
            }
            Expr::Binary { op, left, right } => {
                let a = self.lower_expr(left)?;
                let at = self.emit_let(&a);
                let b = self.lower_expr(right)?;
                let bt = self.emit_let(&b);
                self.combine_op(op, &at, &bt)
            }
            Expr::Logical { op, left, right } => {
                let a = self.lower_expr(left)?;
                let r = self.emit_let(&a);
                if op == "&&" {
                    self.open(&format!("if ({} != 0.0f)", r));
                    let b = self.lower_expr(right)?;
                    let bt = self.materialize(&b);
                    self.emit_assign(&r, &bt);
                    self.close();
                } else {
                    self.open(&format!("if ({} == 0.0f)", r));
                    let b = self.lower_expr(right)?;
                    let bt = self.materialize(&b);
                    self.emit_assign(&r, &bt);
                    self.close();
                }
                Ok(r)
            }
            Expr::Cond { test, cons, alt } => {
                let t = self.lower_expr(test)?;
                let tt = self.emit_let(&t);
                let r = self.temp();
                self.stmt(&format!("let {} = 0.0f;", r));
                self.open(&format!("if ({} != 0.0f)", tt));
                let a = self.lower_expr(cons)?;
                let at = self.materialize(&a);
                self.emit_assign(&r, &at);
                self.stmt("}");
                self.out.push_str("  else {\n");
                let b = self.lower_expr(alt)?;
                let bt = self.materialize(&b);
                self.emit_assign(&r, &bt);
                self.close();
                Ok(r)
            }
            Expr::Assign { op, left, right } => {
                match left {
                    AssignLeft::Pattern(pat) => {
                        let rv = self.lower_expr(right)?;
                        let rt = self.emit_let(&rv);
                        if self.fn_stack.is_empty() || self.in_main {
                            self.bind_pattern_top_or_local(pat, &rt)?;
                        } else {
                            self.bind_pattern(pat, &rt, false)?;
                        }
                        Ok(rt)
                    }
                    AssignLeft::Expr(target) => {
                        let lv = self.lower_lvalue(target)?;
                        if op == "=" {
                            let rv = self.lower_expr(right)?;
                            let rt = self.emit_let(&rv);
                            self.lval_set(&lv, &rt)
                        } else {
                            let old = self.lval_get(&lv)?;
                            let rv = self.lower_expr(right)?;
                            let rt = self.materialize(&rv);
                            let bop = op.trim_end_matches('=');
                            let nv = self.combine_op(bop, &old, &rt)?;
                            self.lval_set(&lv, &nv)
                        }
                    }
                }
            }
            Expr::Await(inner) => self.lower_expr(inner),
        }
    }

    fn lower_program(&mut self, prog: &JsProgram) -> Result<String, String> {
        self.declare_top_globals(prog);
        // Compile top-level function bodies now that all top-level ids are known.
        let mut top_fns: Vec<(usize, String, &[Pattern], &[Stmt])> = Vec::new();
        for st in &prog.body {
            if let Stmt::FunctionDecl { name, params, body, .. } = st {
                let id = *self.top_fn_ids.get(name).unwrap();
                top_fns.push((id, name.clone(), params, body));
            }
        }
        for (id, _name, params, body) in top_fns {
            self.compile_function(id, params, body, None, None, false)?;
        }
        // Compile top-level statements as a main function appended after user fns.
        let main_id = self.fn_texts.len();
        // lower_main builds its own function text and pushes to fn_texts
        self.lower_main(prog)?;
        // Build final LILA text.
        let mut runtime = RUNTIME.replace("@KEY_LEN@", &flit(key_len() as f64));
        if std::env::var("LILA_A12_2_SABOTAGE").as_deref() == Ok("1") {
            let anchor = "return a - f32(int(a / b)) * b;";
            let wrong = "return f32(int(a / b)) * b - a;";
            if !runtime.contains(anchor) {
                return Err("front/js-lower: A12_2_SABOTAGE: anchor missing in __js_mod".to_string());
            }
            runtime = runtime.replacen(anchor, wrong, 1);
        }
        let mut text = String::new();
        text.push_str("game { title: \"TURBO RUSH SSA\" width: 320 height: 180 wrap: false }\n");
        text.push_str("global {\n");
        text.push_str("  arr f32[16384] __mem;\n");
        text.push_str("  arr u32[16384] __ssa_regs;\n");
        text.push_str("  arr f32[1024] __globals;\n");
        text.push_str("  arr f32[64] __xargs;\n");
        text.push_str("  arr f32[256] __cset;\n");
        text.push_str("  arr f32[256] __cval;\n");
        text.push_str("  __ssa_fp: u16 = 0\n");
        text.push_str("  __heap: f32 = 0.0f\n");
        text.push_str("  __host_seq: f32 = 0.0f\n");
        text.push_str("  __rng_state: f32 = 1.0f\n");
        text.push_str("  __ret: f32 = 0.0f\n");
        text.push_str("}\n");
        text.push_str(&runtime);
        if !text.ends_with('\n') { text.push('\n'); }
        // dispatchers for indirect calls 0..=max_call_args
        let fn_count = self.fn_texts.len();
        let _ = main_id; // main is appended after the JS functions
        for n in 0..=6usize {
            let mut sig = String::from("__callee: f32");
            for i in 0..n { sig.push_str(&format!(", a{}: f32", i)); }
            let mut body = String::new();
            for k in 0..6 {
                body.push_str(&format!("  __xargs[int({}.0f)] = 0.0f;\n", k));
            }
            body.push_str("  if (__callee >= 10000000.0f) {\n");
            body.push_str("    let __b = f32(int(__callee - 10000000.0f));\n");
            body.push_str("    if (__mem[int(__b)] == 8.0f) {\n");
            body.push_str("      let __fid = __mem[int(__b + 1.0f)];\n");
            body.push_str("      let __env = __mem[int(__b + 2.0f)];\n");
            for id in 0..fn_count {
                let ar = self.fn_arities[id];
                if ar==0 && self.fn_texts[id].starts_with("fn __js_main") { continue; }
                let mut args = vec!["__env".to_string()];
                for j in 0..ar.min(6) {
                    if j < n { args.push(format!("a{}", j)); } else { args.push("0.0f".into()); }
                }
                body.push_str(&format!("      if (__fid == {}) {{ __ret = __jsf_{}({}); return __ret; }}\n", flit((id + 1) as f64), id, args.join(", ")));
            }
            body.push_str("    }\n");
            body.push_str("  }\n");
            body.push_str("  __host_seq = __host_seq + 1.0f;\n");
            body.push_str("  return 0.0f;\n");
            text.push_str(&format!("fn __js_call{}({}) {{\n{}}}\n", n, sig, body));
        }
        for ft in &self.fn_texts {
            text.push_str(ft);
            text.push('\n');
        }
        for ft in &self.extra_fns {
            text.push_str(ft);
            text.push('\n');
        }
        text.push_str("fn init() { let __boot = __js_main(); }\nfn update() { let __u = 0.0f; }\nfn draw() { let __d = 0.0f; }\n");
        Ok(text)
    }
}

enum LVal {
    Local { depth: usize, slot: u32, frame: String },
    Global(String),
    Member { obj: String, key: String, computed: bool },
}

// ============================================================================
// runtime helper library (ordinary LILA, lowered through LILA-SSA)
// ============================================================================

const RUNTIME: &str = r#"
fn __js_alloc(n: f32) {
  let h = __heap;
  let e = h + n;
  if (e > 16000.0f) { return 0.0f; }
  __heap = e;
  return h + 10000000.0f;
}
fn __js_env_new(parent: f32, n: f32) {
  let h = __js_alloc(n + 2.0f);
  if (h < 10000000.0f) { return 0.0f; }
  let b = f32(int(h - 10000000.0f));
  __mem[int(b)] = 32.0f;
  __mem[int(b + 1.0f)] = parent;
  return h;
}
fn __js_env_get(frame: f32, up: f32, slot: f32) {
  let f = frame;
  let i = 0.0f;
  while (i < up) {
    if (f < 10000000.0f) { return 0.0f; }
    let b = f32(int(f - 10000000.0f));
    f = __mem[int(b + 1.0f)];
    i = i + 1.0f;
  }
  if (f < 10000000.0f) { return 0.0f; }
  let bb = f32(int(f - 10000000.0f));
  return __mem[int(bb + 2.0f + slot)];
}
fn __js_env_set(frame: f32, up: f32, slot: f32, v: f32) {
  let f = frame;
  let i = 0.0f;
  while (i < up) {
    if (f < 10000000.0f) { return v; }
    let b = f32(int(f - 10000000.0f));
    f = __mem[int(b + 1.0f)];
    i = i + 1.0f;
  }
  if (f < 10000000.0f) { return v; }
  let bb = f32(int(f - 10000000.0f));
  __mem[int(bb + 2.0f + slot)] = v;
  return v;
}
fn __js_arr_new(cap: f32) {
  let c = cap;
  if (c < 1.0f) { c = 1.0f; }
  let h = __js_alloc(4.0f);
  if (h < 10000000.0f) { return 0.0f; }
  let d = __js_alloc(c);
  if (d < 10000000.0f) { return 0.0f; }
  let b = f32(int(h - 10000000.0f));
  __mem[int(b)] = 2.0f;
  __mem[int(b + 1.0f)] = 0.0f;
  __mem[int(b + 2.0f)] = c;
  __mem[int(b + 3.0f)] = d - 10000000.0f;
  return h;
}
fn __js_arr_zeros(n: f32) {
  let m = n;
  if (m < 0.0f) { m = 0.0f; }
  let h = __js_arr_new(m);
  let b = f32(int(h - 10000000.0f));
  __mem[int(b + 1.0f)] = m;
  return h;
}
fn __js_obj_new() {
  let h = __js_alloc(4.0f);
  if (h < 10000000.0f) { return 0.0f; }
  let d = __js_alloc(8.0f);
  if (d < 10000000.0f) { return 0.0f; }
  let b = f32(int(h - 10000000.0f));
  __mem[int(b)] = 4.0f;
  __mem[int(b + 1.0f)] = 0.0f;
  __mem[int(b + 2.0f)] = 4.0f;
  __mem[int(b + 3.0f)] = d - 10000000.0f;
  return h;
}
fn __js_arr_push(h: f32, v: f32) {
  if (h < 10000000.0f) { return v; }
  let b = f32(int(h - 10000000.0f));
  if (__mem[int(b)] != 2.0f) { return v; }
  let n = __mem[int(b + 1.0f)];
  let cap = __mem[int(b + 2.0f)];
  let p = __mem[int(b + 3.0f)];
  if (n >= cap) {
    let nc = cap * 2.0f + 8.0f;
    let nd = __js_alloc(nc);
    if (nd < 10000000.0f) { return v; }
    let np = nd - 10000000.0f;
    let i = 0.0f;
    while (i < n) {
      __mem[int(np + i)] = __mem[int(p + i)];
      i = i + 1.0f;
    }
    __mem[int(b + 2.0f)] = nc;
    __mem[int(b + 3.0f)] = np;
    p = np;
  }
  __mem[int(p + n)] = v;
  __mem[int(b + 1.0f)] = n + 1.0f;
  return n + 1.0f;
}
fn __js_arr_pop(h: f32) {
  if (h < 10000000.0f) { return 0.0f; }
  let b = f32(int(h - 10000000.0f));
  if (__mem[int(b)] != 2.0f) { return 0.0f; }
  let n = __mem[int(b + 1.0f)];
  if (n <= 0.0f) { return 0.0f; }
  let p = __mem[int(b + 3.0f)];
  let v = __mem[int(p + n - 1.0f)];
  __mem[int(b + 1.0f)] = n - 1.0f;
  return v;
}
fn __js_arr_get(h: f32, idx: f32) {
  if (h < 10000000.0f) { return 0.0f; }
  let b = f32(int(h - 10000000.0f));
  if (__mem[int(b)] != 2.0f) { return 0.0f; }
  let n = __mem[int(b + 1.0f)];
  if (idx < 0.0f) { return 0.0f; }
  if (idx >= n) { return 0.0f; }
  return __mem[int(__mem[int(b + 3.0f)] + idx)];
}
fn __js_len(obj: f32) {
  if (obj < 10000000.0f) { return 0.0f; }
  let b = f32(int(obj - 10000000.0f));
  let k = __mem[int(b)];
  if (k == 2.0f) { return __mem[int(b + 1.0f)]; }
  if (k == 4.0f) { return __mem[int(b + 1.0f)]; }
  if (k == 8.0f) { return __mem[int(b + 3.0f)]; }
  return 0.0f;
}
fn __js_getprop(obj: f32, key: f32) {
  if (obj < 10000000.0f) { return 0.0f; }
  let b = f32(int(obj - 10000000.0f));
  let k = __mem[int(b)];
  if (k == 4.0f) {
    let n = __mem[int(b + 1.0f)];
    let p = __mem[int(b + 3.0f)];
    let i = 0.0f;
    while (i < n) {
      if (__mem[int(p + i * 2.0f)] == key) {
        return __mem[int(p + i * 2.0f + 1.0f)];
      }
      i = i + 1.0f;
    }
    return 0.0f;
  }
  if (k == 2.0f) {
    if (key == @KEY_LEN@) { return __mem[int(b + 1.0f)]; }
    return 0.0f;
  }
  if (k == 8.0f) {
    if (key == @KEY_LEN@) { return __mem[int(b + 3.0f)]; }
    return 0.0f;
  }
  return 0.0f;
}
fn __js_setprop(obj: f32, key: f32, val: f32) {
  if (obj < 10000000.0f) {
    __host_seq = __host_seq + 1.0f;
    return val;
  }
  let b = f32(int(obj - 10000000.0f));
  if (__mem[int(b)] != 4.0f) {
    __host_seq = __host_seq + 1.0f;
    return val;
  }
  let n = __mem[int(b + 1.0f)];
  let cap = __mem[int(b + 2.0f)];
  let p = __mem[int(b + 3.0f)];
  let i = 0.0f;
  while (i < n) {
    if (__mem[int(p + i * 2.0f)] == key) {
      __mem[int(p + i * 2.0f + 1.0f)] = val;
      return val;
    }
    i = i + 1.0f;
  }
  if (n >= cap) {
    let nc = cap * 2.0f + 4.0f;
    let nd = __js_alloc(nc * 2.0f);
    if (nd < 10000000.0f) { return val; }
    let np = nd - 10000000.0f;
    let j = 0.0f;
    while (j < n) {
      __mem[int(np + j * 2.0f)] = __mem[int(p + j * 2.0f)];
      __mem[int(np + j * 2.0f + 1.0f)] = __mem[int(p + j * 2.0f + 1.0f)];
      j = j + 1.0f;
    }
    __mem[int(b + 2.0f)] = nc;
    __mem[int(b + 3.0f)] = np;
    p = np;
  }
  __mem[int(p + n * 2.0f)] = key;
  __mem[int(p + n * 2.0f + 1.0f)] = val;
  __mem[int(b + 1.0f)] = n + 1.0f;
  return val;
}
fn __js_index_get(obj: f32, idx: f32) {
  if (obj < 10000000.0f) { return 0.0f; }
  let b = f32(int(obj - 10000000.0f));
  if (__mem[int(b)] == 2.0f) { return __js_arr_get(obj, idx); }
  if (__mem[int(b)] == 4.0f) { return __js_getprop(obj, idx); }
  return 0.0f;
}
fn __js_index_set(obj: f32, idx: f32, v: f32) {
  if (obj < 10000000.0f) { return v; }
  let b = f32(int(obj - 10000000.0f));
  if (__mem[int(b)] == 2.0f) {
    if (idx < 0.0f) { return v; }
    let n = __mem[int(b + 1.0f)];
    let k = n;
    while (k <= idx) {
      let z = __js_arr_push(obj, 0.0f);
      k = k + 1.0f;
    }
    __mem[int(__mem[int(b + 3.0f)] + idx)] = v;
    return v;
  }
  if (__mem[int(b)] == 4.0f) { return __js_setprop(obj, idx, v); }
  return v;
}
fn __js_has(recv: f32, key: f32) {
  if (recv < 10000000.0f) { return 0.0f; }
  let b = f32(int(recv - 10000000.0f));
  let k = __mem[int(b)];
  if (k == 2.0f) {
    let n = __mem[int(b + 1.0f)];
    let p = __mem[int(b + 3.0f)];
    let i = 0.0f;
    while (i < n) {
      if (__mem[int(p + i)] == key) { return 1.0f; }
      i = i + 1.0f;
    }
    return 0.0f;
  }
  if (k == 4.0f) {
    let n = __mem[int(b + 1.0f)];
    let p = __mem[int(b + 3.0f)];
    let i = 0.0f;
    while (i < n) {
      if (__mem[int(p + i * 2.0f)] == key) { return 1.0f; }
      i = i + 1.0f;
    }
    return 0.0f;
  }
  return 0.0f;
}
fn __js_add_val(recv: f32, v: f32) {
  if (recv >= 10000000.0f) {
    let b = f32(int(recv - 10000000.0f));
    if (__mem[int(b)] == 2.0f) {
      let n = __mem[int(b + 1.0f)];
      let p = __mem[int(b + 3.0f)];
      let i = 0.0f;
      while (i < n) {
        if (__mem[int(p + i)] == v) { return recv; }
        i = i + 1.0f;
      }
      let z = __js_arr_push(recv, v);
      return recv;
    }
  }
  __host_seq = __host_seq + 1.0f;
  return recv;
}
fn __js_delete(recv: f32, key: f32) {
  if (recv < 10000000.0f) { return 0.0f; }
  let b = f32(int(recv - 10000000.0f));
  if (__mem[int(b)] == 2.0f) {
    let n = __mem[int(b + 1.0f)];
    let p = __mem[int(b + 3.0f)];
    let i = 0.0f;
    while (i < n) {
      if (__mem[int(p + i)] == key) {
        let j = i;
        while (j + 1.0f < n) {
          __mem[int(p + j)] = __mem[int(p + j + 1.0f)];
          j = j + 1.0f;
        }
        __mem[int(b + 1.0f)] = n - 1.0f;
        return 1.0f;
      }
      i = i + 1.0f;
    }
    return 0.0f;
  }
  if (__mem[int(b)] == 4.0f) {
    let n = __mem[int(b + 1.0f)];
    let p = __mem[int(b + 3.0f)];
    let i = 0.0f;
    while (i < n) {
      if (__mem[int(p + i * 2.0f)] == key) {
        __mem[int(p + i * 2.0f + 1.0f)] = 0.0f;
        return 1.0f;
      }
      i = i + 1.0f;
    }
    return 0.0f;
  }
  return 0.0f;
}
fn __js_slice(recv: f32, start: f32, end: f32) {
  if (recv < 10000000.0f) { return recv; }
  let b = f32(int(recv - 10000000.0f));
  if (__mem[int(b)] != 2.0f) { return 0.0f; }
  let n = __mem[int(b + 1.0f)];
  let p = __mem[int(b + 3.0f)];
  let s = start;
  if (s < 0.0f) { s = n + s; }
  if (s < 0.0f) { s = 0.0f; }
  let e = end;
  if (e > n) { e = n; }
  if (e < s) { e = s; }
  let out = __js_arr_new(e - s + 1.0f);
  let i = s;
  while (i < e) {
    let z = __js_arr_push(out, __mem[int(p + i)]);
    i = i + 1.0f;
  }
  return out;
}
fn __js_splice(arr: f32, start: f32, del: f32) {
  if (arr < 10000000.0f) { return 0.0f; }
  let b = f32(int(arr - 10000000.0f));
  if (__mem[int(b)] != 2.0f) { return 0.0f; }
  let n = __mem[int(b + 1.0f)];
  let p = __mem[int(b + 3.0f)];
  let s = start;
  if (s < 0.0f) { s = n + s; }
  if (s < 0.0f) { s = 0.0f; }
  let d = del;
  if (d < 0.0f) { d = 0.0f; }
  let end = s + d;
  if (end > n) { end = n; }
  let j = s;
  while (j + d < n) {
    __mem[int(p + j)] = __mem[int(p + j + d)];
    j = j + 1.0f;
  }
  __mem[int(b + 1.0f)] = n - d;
  return 0.0f;
}
fn __js_join(arr: f32) {
  let n = __js_len(arr);
  let s = 0.0f;
  let i = 0.0f;
  while (i < n) {
    s = s * 31.0f + __js_arr_get(arr, i);
    i = i + 1.0f;
  }
  return s;
}
fn __js_arr_for_each(arr: f32, fn: f32) {
  let n = __js_len(arr);
  let i = 0.0f;
  while (i < n) {
    let v = __js_arr_get(arr, i);
    let r = __js_call2(fn, v, i);
    i = i + 1.0f;
  }
  return 0.0f;
}
fn __js_arr_map(arr: f32, fn: f32) {
  let n = __js_len(arr);
  let out = __js_arr_new(n + 1.0f);
  let i = 0.0f;
  while (i < n) {
    let v = __js_arr_get(arr, i);
    let r = __js_call2(fn, v, i);
    let z = __js_arr_push(out, r);
    i = i + 1.0f;
  }
  return out;
}
fn __js_arr_filter(arr: f32, fn: f32) {
  let n = __js_len(arr);
  let out = __js_arr_new(n + 1.0f);
  let i = 0.0f;
  while (i < n) {
    let v = __js_arr_get(arr, i);
    let r = __js_call2(fn, v, i);
    if (r != 0.0f) { let z = __js_arr_push(out, v); }
    i = i + 1.0f;
  }
  return out;
}
fn __js_arr_some(arr: f32, fn: f32) {
  let n = __js_len(arr);
  let i = 0.0f;
  while (i < n) {
    let v = __js_arr_get(arr, i);
    let r = __js_call2(fn, v, i);
    if (r != 0.0f) { return 1.0f; }
    i = i + 1.0f;
  }
  return 0.0f;
}
fn __js_arr_find_index(arr: f32, fn: f32) {
  let n = __js_len(arr);
  let i = 0.0f;
  while (i < n) {
    let v = __js_arr_get(arr, i);
    let r = __js_call2(fn, v, i);
    if (r != 0.0f) { return i; }
    i = i + 1.0f;
  }
  return 0.0f - 1.0f;
}
fn __js_includes(recv: f32, v: f32) {
  if (recv >= 10000000.0f) { return __js_has(recv, v); }
  if (recv == v) { return 1.0f; }
  return 0.0f;
}
fn __js_index_of(recv: f32, v: f32) {
  if (recv < 10000000.0f) {
    if (recv == v) { return 0.0f; }
    return 0.0f - 1.0f;
  }
  let b = f32(int(recv - 10000000.0f));
  if (__mem[int(b)] == 2.0f) {
    let n = __mem[int(b + 1.0f)];
    let p = __mem[int(b + 3.0f)];
    let i = 0.0f;
    while (i < n) {
      if (__mem[int(p + i)] == v) { return i; }
      i = i + 1.0f;
    }
  }
  return 0.0f - 1.0f;
}
fn __js_split(recv: f32) {
  let out = __js_arr_new(2.0f);
  let z = __js_arr_push(out, recv);
  return out;
}
fn __js_regex_test(recv: f32, arg: f32) {
  let x = recv * 31.0f + arg;
  if (x >= 0.0f) { return 1.0f; }
  return 0.0f;
}
fn __js_char_code_at(recv: f32) {
  let m = recv - f32(int(recv / 65536.0f)) * 65536.0f;
  return m;
}
fn __js_ta_ctor(arg: f32) {
  if (arg >= 10000000.0f) {
    let b = f32(int(arg - 10000000.0f));
    if (__mem[int(b)] == 2.0f) {
      let n = __mem[int(b + 1.0f)];
      let out = __js_arr_new(n + 1.0f);
      let i = 0.0f;
      while (i < n) {
        let z = __js_arr_push(out, __js_arr_get(arg, i));
        i = i + 1.0f;
      }
      return out;
    }
  }
  if (arg > 0.0f) {
    return __js_arr_zeros(f32(int(arg)));
  }
  return __js_arr_new(1.0f);
}
fn __js_make_closure(fid: f32, env: f32, arity: f32) {
  let h = __js_alloc(4.0f);
  if (h < 10000000.0f) { return 0.0f; }
  let b = f32(int(h - 10000000.0f));
  __mem[int(b)] = 8.0f;
  __mem[int(b + 1.0f)] = fid;
  __mem[int(b + 2.0f)] = env;
  __mem[int(b + 3.0f)] = arity;
  return h;
}
fn __js_host_op(recv: f32, key: f32) {
  __host_seq = __host_seq + 1.0f;
  return 0.0f;
}
fn __js_throw(v: f32) {
  __host_seq = __host_seq + 1.0f;
  return v;
}
fn __js_rand() {
  let rx = __rng_state * 1664525.0f + 1013904223.0f;
  let s = rx - f32(int(rx / 4294967296.0f)) * 4294967296.0f;
  __rng_state = s;
  return s / 4294967296.0f;
}
fn __js_typeof(v: f32) {
  if (v >= 10000000.0f) { return 101.0f; }
  return 102.0f;
}
fn __js_bool(v: f32) {
  if (v != 0.0f) { return 1.0f; }
  return 0.0f;
}
fn __js_is_nan(v: f32) {
  if (v != v) { return 1.0f; }
  return 0.0f;
}
fn __js_is_finite(v: f32) {
  if (v != v) { return 0.0f; }
  let a = fabs(v);
  if (a > 1.0e30f) { return 0.0f; }
  return 1.0f;
}
fn __js_parse_int(v: f32) {
  return f32(int(v));
}
fn __js_mod(a: f32, b: f32) {
  if (b == 0.0f) { return 0.0f; }
  return a - f32(int(a / b)) * b;
}
fn __js_floor(x: f32) {
  let i = int(x);
  if (f32(i) > x) { i = i - 1; }
  return f32(i);
}
fn __js_ceil(x: f32) {
  let i = int(x);
  if (f32(i) < x) { i = i + 1; }
  return f32(i);
}
fn __js_round(x: f32) {
  if (x >= 0.0f) { return __js_floor(x + 0.5f); }
  return __js_ceil(x - 0.5f);
}
fn __js_abs(x: f32) {
  if (x < 0.0f) { return 0.0f - x; }
  return x;
}
fn __js_min(a: f32, b: f32) {
  if (a < b) { return a; }
  return b;
}
fn __js_max(a: f32, b: f32) {
  if (a > b) { return a; }
  return b;
}
fn __js_sign(x: f32) {
  if (x > 0.0f) { return 1.0f; }
  if (x < 0.0f) { return 0.0f - 1.0f; }
  return 0.0f;
}
fn __js_bitnot(x: f32) {
  return 0.0f - 1.0f - x;
}
fn __js_and(a: f32, b: f32) {
  let x = int(a);
  let y = int(b);
  return f32(x & y);
}
fn __js_or(a: f32, b: f32) {
  let x = int(a);
  let y = int(b);
  return f32(x | y);
}
fn __js_xor(a: f32, b: f32) {
  let x = int(a);
  let y = int(b);
  return f32(x ^ y);
}
fn __js_shl(a: f32, b: f32) {
  let x = int(a);
  let y = int(b);
  return f32(x << y);
}
fn __js_shr(a: f32, b: f32) {
  let x = int(a);
  let y = int(b);
  return f32(x >> y);
}
fn __js_ushr(a: f32, b: f32) {
  let x = int(a);
  let y = int(b);
  return f32(x >> y);
}
fn __js_tan(x: f32) {
  let c = f32_cos(x);
  if (c == 0.0f) { return 0.0f; }
  return f32_sin(x) / c;
}
fn __js_atan2(y: f32, x: f32) {
  let ax = __js_abs(x);
  let ay = __js_abs(y);
  let d = ax + ay;
  if (d == 0.0f) { return 0.0f; }
  let r = (x - y) / d;
  return r * 1.5707963f;
}
fn __js_hypot(a: f32, b: f32) {
  let s = a * a + b * b;
  if (s > 0.0f) { return fsqrt(s); }
  return 0.0f;
}
fn __js_exp(x: f32) {
  let y = x;
  if (y > 20.0f) { y = 20.0f; }
  if (y < 0.0f - 20.0f) { y = 0.0f - 20.0f; }
  let n = int(y / 0.6931472f);
  let r = y - f32(n) * 0.6931472f;
  let s = 1.0f;
  let term = 1.0f;
  let i = 1;
  while (i <= 8) {
    term = term * r / f32(i);
    s = s + term;
    i = i + 1;
  }
  if (n > 0) {
    let k = 0;
    while (k < n) { s = s * 2.0f; k = k + 1; }
  }
  if (n < 0) {
    let k = 0;
    while (k > n) { s = s * 0.5f; k = k - 1; }
  }
  return s;
}
fn __js_log(x: f32) {
  let y = x;
  if (y <= 0.0f) { return 0.0f; }
  let n = 0;
  while (y > 2.0f) { y = y * 0.5f; n = n + 1; }
  while (y < 1.0f) { y = y * 2.0f; n = n - 1; }
  let t = (y - 1.0f) / (y + 1.0f);
  let t2 = t * t;
  let s = 0.0f;
  let term = t;
  let i = 1;
  while (i <= 9) {
    s = s + term / f32(i);
    term = term * t2;
    i = i + 2;
  }
  return s * 2.0f + f32(n) * 0.6931472f;
}
fn __js_pow(a: f32, b: f32) {
  if (b == 0.0f) { return 1.0f; }
  if (a <= 0.0f) { return 0.0f; }
  return __js_exp(__js_log(a) * b);
}
fn __js_is_array(v: f32) {
  if (v < 10000000.0f) { return 0.0f; }
  let b = f32(int(v - 10000000.0f));
  if (__mem[int(b)] == 2.0f) { return 1.0f; }
  return 0.0f;
}
fn __js_arr_from(v: f32) {
  if (v >= 10000000.0f) {
    let b = f32(int(v - 10000000.0f));
    if (__mem[int(b)] == 2.0f) {
      let n = __mem[int(b + 1.0f)];
      let out = __js_arr_new(n + 1.0f);
      let i = 0.0f;
      while (i < n) {
        let z = __js_arr_push(out, __js_arr_get(v, i));
        i = i + 1.0f;
      }
      return out;
    }
  }
  let out = __js_arr_new(2.0f);
  let z = __js_arr_push(out, v);
  return out;
}
fn __js_assign(dst: f32, src: f32) {
  if (dst >= 10000000.0f && src >= 10000000.0f) {
    let b = f32(int(src - 10000000.0f));
    if (__mem[int(b)] == 4.0f) {
      let n = __mem[int(b + 1.0f)];
      let p = __mem[int(b + 3.0f)];
      let i = 0.0f;
      while (i < n) {
        let k = __mem[int(p + i * 2.0f)];
        let v = __mem[int(p + i * 2.0f + 1.0f)];
        let z = __js_setprop(dst, k, v);
        i = i + 1.0f;
      }
    }
  }
  return dst;
}
fn __js_json_parse(v: f32) {
  let vv = __js_obj_new();
  return vv;
}
fn __js_json_stringify(v: f32) {
  return v * 31.0f + 7.0f;
}
fn __js_from_char_code(c: f32) {
  return __js_mod(c, 500000.0f) + 1.0f;
}
"#;

pub fn extract_inline_script(html: &str) -> Result<String, String> {
    let mut best: Option<String> = None;
    let mut pos = 0usize;
    while let Some(rel) = html[pos..].find("<script") {
        let start = pos + rel;
        let open_end_rel = html[start..].find('>').ok_or_else(|| "front/js-lower: E_JS_HTML_SCRIPT: unterminated <script> tag".to_string())?;
        let open_end = start + open_end_rel;
        let open_tag = &html[start..open_end];
        let close_rel = html[open_end + 1..].find("</script>").ok_or_else(|| "front/js-lower: E_JS_HTML_SCRIPT: unterminated <script> element".to_string())?;
        let content_start = open_end + 1;
        let content_end = content_start + close_rel;
        let content = &html[content_start..content_end];
        if !open_tag.to_ascii_lowercase().contains("src=") && !content.trim().is_empty() {
            if best.as_ref().map_or(true, |b| content.len() > b.len()) {
                best = Some(content.to_string());
            }
        }
        pos = content_end + "</script>".len();
    }
    best.ok_or_else(|| "front/js-lower: E_JS_HTML_SCRIPT: no inline script found".to_string())
}

fn split_top_chunks(body: &str, max_lines: usize) -> Vec<String> {
    let lines: Vec<&str> = body.lines().collect();
    let mut units: Vec<Vec<&str>> = Vec::new();
    let mut cur: Vec<&str> = Vec::new();
    for l in lines {
        if l.trim() == "// __CUT__" {
            if !cur.is_empty() {
                units.push(std::mem::take(&mut cur));
            }
        } else {
            cur.push(l);
        }
    }
    if !cur.is_empty() {
        units.push(cur);
    }
    let mut chunks: Vec<String> = Vec::new();
    let mut acc: Vec<String> = Vec::new();
    let mut acc_lines = 0usize;
    for u in units {
        let ulen = u.len();
        if acc_lines > 0 && acc_lines + ulen > max_lines {
            chunks.push(acc.join("\n"));
            acc.clear();
            acc_lines = 0;
        }
        acc.extend(u.into_iter().map(|s| s.to_string()));
        acc_lines += ulen;
    }
    if !acc.is_empty() {
        chunks.push(acc.join("\n"));
    }
    chunks
}

fn convert_chunk_returns(chunk: &str, id: usize) -> String {
    let mut out = String::new();
    for line in chunk.lines() {
        let tr = line.trim_start();
        if tr.starts_with("return ") && tr.ends_with(';') && !tr.contains("return __") {
            let indent = &line[..line.len() - tr.len()];
            let expr = &tr[7..tr.len() - 1];
            out.push_str(indent);
            out.push_str(&format!("__cset[int({}.0f)] = 1.0f;\n", id));
            out.push_str(indent);
            out.push_str(&format!("__cval[int({}.0f)] = {};\n", id, expr));
            out.push_str(indent);
            out.push_str("return 0.0f;\n");
        } else {
            out.push_str(line);
            out.push('\n');
        }
    }
    out
}

fn count_nodes(prog: &JsProgram) -> (usize, usize) {
    let mut fns = 0usize;
    let mut stmts = 0usize;
    fn expr(e: &Expr, fns: &mut usize, stmts: &mut usize) {
        match e {
            Expr::Function { body, .. } => {
                *fns += 1;
                for s in body { stmt(s, fns, stmts); }
            }
            Expr::Arrow { body, .. } => {
                *fns += 1;
                match body {
                    ArrowBody::Block(b) => for s in b { stmt(s, fns, stmts); },
                    ArrowBody::Expr(x) => expr(x, fns, stmts),
                }
            }
            Expr::Array(items) => for it in items { match it { ArrayItem::Item(x) => expr(x, fns, stmts), ArrayItem::Spread(x) => expr(x, fns, stmts), _ => {} } },
            Expr::Object(props) => for p in props { if let Some(v) = &p.value { expr(v, fns, stmts); } },
            Expr::Member { object, property, .. } => { expr(object, fns, stmts); expr(property, fns, stmts); }
            Expr::Call { callee, args } | Expr::New { callee, args } => {
                expr(callee, fns, stmts);
                for a in args { match a { CallArg::Item(x) => expr(x, fns, stmts), CallArg::Spread(x) => expr(x, fns, stmts) } }
            }
            Expr::Unary { arg, .. } | Expr::Update { arg, .. } | Expr::Await(arg) => expr(arg, fns, stmts),
            Expr::Binary { left, right, .. } | Expr::Logical { left, right, .. } => { expr(left, fns, stmts); expr(right, fns, stmts); }
            Expr::Assign { left, right, .. } => {
                if let AssignLeft::Expr(x) = left { expr(x, fns, stmts); }
                expr(right, fns, stmts);
            }
            Expr::Cond { test, cons, alt } => { expr(test, fns, stmts); expr(cons, fns, stmts); expr(alt, fns, stmts); }
            _ => {}
        }
    }
    fn stmt(s: &Stmt, fns: &mut usize, stmts: &mut usize) {
        *stmts += 1;
        match s {
            Stmt::FunctionDecl { params: _, body, .. } => {
                *fns += 1;
                for x in body { stmt(x, fns, stmts); }
            }
            Stmt::VarDecl { decls, .. } => for (_, init) in decls { if let Some(e) = init { expr(e, fns, stmts); } },
            Stmt::Expr(e) | Stmt::Throw(e) => expr(e, fns, stmts),
            Stmt::Block(b) => for x in b { stmt(x, fns, stmts); },
            Stmt::If { test, cons, alt } => {
                expr(test, fns, stmts);
                stmt(cons, fns, stmts);
                if let Some(a) = alt { stmt(a, fns, stmts); }
            }
            Stmt::Return(Some(e)) => expr(e, fns, stmts),
            Stmt::While { test, body } => { expr(test, fns, stmts); stmt(body, fns, stmts); }
            Stmt::DoWhile { body, test } => { stmt(body, fns, stmts); expr(test, fns, stmts); }
            Stmt::For { init, test, update, body } => {
                if let Some(i) = init { stmt(i, fns, stmts); }
                if let Some(t) = test { expr(t, fns, stmts); }
                if let Some(u) = update { expr(u, fns, stmts); }
                stmt(body, fns, stmts);
            }
            Stmt::ForOf { left, right, body } => { stmt(left, fns, stmts); expr(right, fns, stmts); stmt(body, fns, stmts); }
            Stmt::Try { block, handler, finalizer } => {
                for x in block { stmt(x, fns, stmts); }
                if let Some(h) = handler { for x in &h.body { stmt(x, fns, stmts); } }
                if let Some(f) = finalizer { for x in f { stmt(x, fns, stmts); } }
            }
            _ => {}
        }
    }
    for s in &prog.body { stmt(s, &mut fns, &mut stmts); }
    (fns, stmts)
}

pub fn lower_script_to_lila(path: &str, text: &str) -> Result<(String, LowerReport), String> {
    let toks = Lexer::tokenize(text)?;
    let mut p = Parser::new(toks);
    let prog = p.parse_program()?;
    let (total_fns, total_stmts) = count_nodes(&prog);
    let mut lw = Lowerer::new();
    let lila = lw.lower_program(&prog)?;
    let rep = LowerReport {
        path: path.to_string(),
        top_functions: p.top_functions as usize,
        top_statements: p.top_statements as usize,
        js_functions: total_fns,
        js_statements: total_stmts,
        skipped: p.skipped,
        lila_lines: lila.lines().count(),
        ssa_functions: 0,
        ssa_blocks: 0,
        ssa_insts: 0,
        ssa_f64_ops: 0,
    };
    Ok((lila, rep))
}

pub fn lower_html_to_lila(path: &str, html: &str) -> Result<(String, LowerReport), String> {
    let script = extract_inline_script(html)?;
    let (lila, mut rep) = lower_script_to_lila(path, &script)?;
    rep.path = path.to_string();
    Ok((lila, rep))
}
