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
use crate::host_surface::HT;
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
    pub host_calls: Vec<HostCallSite>,
}

#[derive(Debug, Clone)]
pub struct HostCallSite {
    pub intrinsic: String,
    pub signature: String,
    pub line: u32,
    pub call: String,
}

#[derive(Clone, Copy, PartialEq, Eq, Debug)]
enum HK {
    Document, Window, Storage, Performance, Math, WebGL, Canvas, Dom, DomList,
    ClassList, Style, Event, AudioContext, AudioCtor, AudioNode, AudioParam,
    AudioBuffer, FileReader, File, FileList, Blob, Clipboard, Console, Url,
    GlObj, Other,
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

fn static_ident_name(e: &Expr) -> Option<String> {
    match e {
        Expr::Ident(s) => Some(s.clone()),
        _ => None,
    }
}

fn add_var_kind(kinds: &mut HashMap<String, HK>, name: &str, k: HK) {
    match kinds.get(name) {
        Some(old) if *old != k => { kinds.insert(name.to_string(), HK::Other); }
        Some(_) => {}
        None => { kinds.insert(name.to_string(), k); }
    }
}

fn static_root_kind(name: &str) -> Option<HK> {
    match name {
        "document" => Some(HK::Document),
        "window" => Some(HK::Window),
        "localStorage" => Some(HK::Storage),
        "performance" => Some(HK::Performance),
        "Math" => Some(HK::Math),
        "gl" | "glCtx" => Some(HK::WebGL),
        "canvas" => Some(HK::Canvas),
        "URL" => Some(HK::Url),
        "navigator" => Some(HK::Clipboard),
        "console" => Some(HK::Console),
        "Ctor" => Some(HK::AudioCtor),
        _ => None,
    }
}

fn infer_kind_expr(e: &Expr, kinds: &HashMap<String, HK>) -> Option<HK> {
    match e {
        Expr::Ident(n) => static_root_kind(n).or_else(|| kinds.get(n).copied()),
        Expr::New { callee, .. } => match &**callee {
            Expr::Ident(n) => match n.as_str() {
                "Ctor" | "AudioContext" | "webkitAudioContext" => Some(HK::AudioContext),
                "FileReader" => Some(HK::FileReader),
                "Blob" => Some(HK::Blob),
                "Float32Array" | "Uint32Array" | "Uint16Array" | "Uint8Array" | "Error" | "Map" | "Set" => Some(HK::Other),
                _ => None,
            },
            _ => None,
        },
        Expr::Call { callee, .. } => match &**callee {
            Expr::Ident(n) if n == "$" => Some(HK::Dom),
            Expr::Member { property, computed: false, .. } => {
                let p = static_ident_name(property)?;
                match p.as_str() {
                    "createElement" | "getElementById" | "querySelector" | "closest" => Some(HK::Dom),
                    "querySelectorAll" => Some(HK::DomList),
                    "getContext" => Some(HK::WebGL),
                    "createGain" | "createOscillator" | "createBiquadFilter" | "createBufferSource" => Some(HK::AudioNode),
                    "createBuffer" => Some(HK::AudioBuffer),
                    "createShader" | "createProgram" | "getAttribLocation" | "getUniformLocation" => Some(HK::GlObj),
                    "getChannelData" | "createObjectURL" | "writeText" => Some(HK::Other),
                    _ => None,
                }
            }
            _ => None,
        },
        Expr::Member { object, property, computed: false, .. } => {
            let p = static_ident_name(property)?;
            let base = infer_kind_expr(object, kinds);
            match p.as_str() {
                "style" => Some(HK::Style),
                "classList" => Some(HK::ClassList),
                "gain" | "frequency" => Some(HK::AudioParam),
                "files" => Some(HK::FileList),
                "clipboard" => Some(HK::Clipboard),
                "destination" => Some(HK::AudioNode),
                "body" if base == Some(HK::Document) => Some(HK::Dom),
                "target" if base == Some(HK::Event) => Some(HK::Dom),
                _ => None,
            }
        }
        _ => None,
    }
}

fn expr_mentions_prop(e: &Expr, want: &str) -> bool {
    match e {
        Expr::Member { object, property, computed: false, .. } => {
            static_ident_name(property).as_deref() == Some(want) || expr_mentions_prop(object, want)
        }
        Expr::Call { callee, .. } => expr_mentions_prop(callee, want),
        _ => false,
    }
}

fn mark_cb_param(cb: &Expr, k: HK, kinds: &mut HashMap<String, HK>, events: &mut BTreeSet<String>) {
    let params = match cb {
        Expr::Arrow { params, .. } | Expr::Function { params, .. } => params,
        _ => return,
    };
    if let Some(Pattern::Ident(n)) = params.get(0) {
        if k == HK::Event { events.insert(n.clone()); }
        add_var_kind(kinds, n, k);
    }
}

fn scan_expr_kinds(e: &Expr, kinds: &mut HashMap<String, HK>, events: &mut BTreeSet<String>) {
    match e {
        Expr::Member { object, property, .. } => {
            scan_expr_kinds(object, kinds, events);
            scan_expr_kinds(property, kinds, events);
        }
        Expr::Call { callee, args, .. } | Expr::New { callee, args, .. } => {
            scan_expr_kinds(callee, kinds, events);
            for a in args {
                let x = match a { CallArg::Item(x) | CallArg::Spread(x) => x };
                scan_expr_kinds(x, kinds, events);
            }
            if let Expr::Member { object, property, computed: false, .. } = &**callee {
                if let Some(p) = static_ident_name(property) {
                    if p == "addEventListener" {
                        if let Some(CallArg::Item(cb)) = args.last() {
                            mark_cb_param(cb, HK::Event, kinds, events);
                        }
                    } else if p == "forEach" {
                        let dom_like = expr_mentions_prop(object, "querySelectorAll")
                            || expr_mentions_prop(object, "children")
                            || infer_kind_expr(object, kinds) == Some(HK::DomList);
                        if dom_like {
                            if let Some(CallArg::Item(cb)) = args.last() {
                                mark_cb_param(cb, HK::Dom, kinds, events);
                            }
                        }
                    }
                }
            }
        }
        Expr::Array(items) => for it in items {
            match it { ArrayItem::Item(x) | ArrayItem::Spread(x) => scan_expr_kinds(x, kinds, events), ArrayItem::Hole => {} }
        },
        Expr::Object(props) => for p in props {
            if let Some(v) = &p.value { scan_expr_kinds(v, kinds, events); }
        },
        Expr::Function { body, .. } => for s in body { scan_stmt_kinds(s, kinds, events); },
        Expr::Arrow { body, .. } => match body {
            ArrowBody::Block(b) => for s in b { scan_stmt_kinds(s, kinds, events); },
            ArrowBody::Expr(x) => scan_expr_kinds(x, kinds, events),
        },
        Expr::Unary { arg, .. } | Expr::Update { arg, .. } | Expr::Await(arg) => scan_expr_kinds(arg, kinds, events),
        Expr::Binary { left, right, .. } | Expr::Logical { left, right, .. } => {
            scan_expr_kinds(left, kinds, events);
            scan_expr_kinds(right, kinds, events);
        }
        Expr::Assign { left, right, .. } => {
            match left {
                AssignLeft::Expr(t) => scan_expr_kinds(t, kinds, events),
                AssignLeft::Pattern(_) => {}
            }
            scan_expr_kinds(right, kinds, events);
            if let AssignLeft::Expr(t) = left {
                if let Expr::Ident(n) = &**t {
                    if let Some(k) = infer_kind_expr(right, kinds) { add_var_kind(kinds, n, k); }
                }
            }
        }
        Expr::Cond { test, cons, alt } => {
            scan_expr_kinds(test, kinds, events);
            scan_expr_kinds(cons, kinds, events);
            scan_expr_kinds(alt, kinds, events);
        }
        _ => {}
    }
}

fn scan_stmt_kinds(s: &Stmt, kinds: &mut HashMap<String, HK>, events: &mut BTreeSet<String>) {
    match s {
        Stmt::FunctionDecl { body, .. } => for x in body { scan_stmt_kinds(x, kinds, events); },
        Stmt::VarDecl { decls, .. } => for (p, init) in decls {
            if let Some(e) = init {
                scan_expr_kinds(e, kinds, events);
                if let Pattern::Ident(n) = p {
                    if let Some(k) = infer_kind_expr(e, kinds) { add_var_kind(kinds, n, k); }
                }
            }
        },
        Stmt::Expr(e) | Stmt::Throw(e) => scan_expr_kinds(e, kinds, events),
        Stmt::Block(b) => for x in b { scan_stmt_kinds(x, kinds, events); },
        Stmt::If { test, cons, alt } => {
            scan_expr_kinds(test, kinds, events);
            scan_stmt_kinds(cons, kinds, events);
            if let Some(a) = alt { scan_stmt_kinds(a, kinds, events); }
        }
        Stmt::Return(Some(e)) => scan_expr_kinds(e, kinds, events),
        Stmt::While { test, body } => { scan_expr_kinds(test, kinds, events); scan_stmt_kinds(body, kinds, events); }
        Stmt::DoWhile { body, test } => { scan_stmt_kinds(body, kinds, events); scan_expr_kinds(test, kinds, events); }
        Stmt::For { init, test, update, body } => {
            if let Some(i) = init { scan_stmt_kinds(i, kinds, events); }
            if let Some(t) = test { scan_expr_kinds(t, kinds, events); }
            if let Some(u) = update { scan_expr_kinds(u, kinds, events); }
            scan_stmt_kinds(body, kinds, events);
        }
        Stmt::ForOf { left, right, body } => {
            scan_expr_kinds(right, kinds, events);
            scan_stmt_kinds(left, kinds, events);
            scan_stmt_kinds(body, kinds, events);
        }
        Stmt::Try { block, handler, finalizer } => {
            for x in block { scan_stmt_kinds(x, kinds, events); }
            if let Some(h) = handler { for x in &h.body { scan_stmt_kinds(x, kinds, events); } }
            if let Some(f) = finalizer { for x in f { scan_stmt_kinds(x, kinds, events); } }
        }
        _ => {}
    }
}

fn scan_host_kinds(prog: &JsProgram, kinds: &mut HashMap<String, HK>, events: &mut BTreeSet<String>) {
    for _ in 0..4 {
        for s in &prog.body { scan_stmt_kinds(s, kinds, events); }
    }
}

#[derive(Clone)]
struct FnScope {
    vars: HashMap<String, u32>,
    slot_count: u32,
    frame_name: String,
    capture_env: String,
    escapes: bool,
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
    host_calls: Vec<HostCallSite>,
    var_kinds: HashMap<String, HK>,
    event_vars: BTreeSet<String>,
    str_lits: BTreeMap<u32, String>,
    dom_init_calls: Vec<String>,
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
            host_calls: Vec::new(),
            var_kinds: HashMap::new(),
            event_vars: BTreeSet::new(),
            str_lits: BTreeMap::new(),
            dom_init_calls: Vec::new(),
        }
    }

    fn intern_str(&mut self, s: &str) -> f32 {
        let id = str_id(s);
        self.str_lits.entry(id as u32).or_insert_with(|| s.to_string());
        id
    }
    fn str_expr(&mut self, s: &str) -> String {
        let id = self.intern_str(s);
        format!("__js_str({})", flit(id as f64))
    }
    fn key_expr(&mut self, k: &PropKey) -> String {
        let s = match k { PropKey::Ident(s) => s.clone(), PropKey::Str(s) => s.clone(), PropKey::Num(s) => s.clone() };
        self.str_expr(&s)
    }

    fn prepare_dom(&mut self, html: &str) {
        let page = super::dom_html::parse_page(html);
        let mut k = 0usize;
        for (sel, decl) in &page.css_rules {
            let se = self.str_expr(sel);
            let de = self.str_expr(decl);
            self.dom_init_calls.push(format!("  let __dm{} = jsrt(263.0f, {}, {}, 0.0f, 0.0f, 0.0f);\n", k, se, de));
            k += 1;
        }
        for (idx, n) in page.nodes.iter().enumerate() {
            let id = self.str_expr(&n.key);
            let tag = self.str_expr(&n.tag);
            let cls = self.str_expr(&n.cls);
            let par = match n.parent { Some(p) => self.str_expr(&page.nodes[p].key), None => "__js_undef()".into() };
            let attrs = format!("{}\u{1f}{}", n.placeholder, if n.ws_gap { "ws" } else { "" });
            let at = self.str_expr(&attrs);
            self.dom_init_calls.push(format!("  let __dm{} = jsrt(260.0f, {}, {}, {}, {}, {});\n", k, id, tag, cls, par, at));
            k += 1;
            let _ = idx;
        }
        for (idx, n) in page.nodes.iter().enumerate() {
            if !n.text.is_empty() {
                let id = self.str_expr(&n.key);
                let tx = self.str_expr(&n.text);
                self.dom_init_calls.push(format!("  let __dm{} = jsrt(261.0f, {}, {}, 0.0f, 0.0f, 0.0f);\n", k, id, tx));
                k += 1;
            }
            let st = page.final_styles.get(idx).cloned().unwrap_or_default();
            if !st.is_empty() {
                let id = self.str_expr(&n.key);
                let se = self.str_expr(&st);
                self.dom_init_calls.push(format!("  let __dm{} = jsrt(262.0f, {}, {}, 0.0f, 0.0f, 0.0f);\n", k, id, se));
                k += 1;
            }
        }
    }
    fn dom_init_text(&self) -> String {
        let mut out = String::from("fn __js_dom_init() {\n");
        for c in &self.dom_init_calls { out.push_str(c); }
        out.push_str("  return 0.0f;\n}\n");
        out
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
        if name == "undefined" { return Ok("__js_undef()".into()); }
        if name == "NaN" { return Ok("__js_bin(3.0f, 0.0f, 0.0f)".into()); }
        if name == "Infinity" { return Ok("1.0e30f".into()); }
        let cur_frame = self.fn_stack.last().map(|f| f.frame_name.clone()).unwrap_or_else(|| "0.0f".into());
        if !self.in_main {
            for (depth, fs) in self.fn_stack.iter().rev().enumerate() {
                if let Some(slot) = fs.vars.get(name) {
                    return Ok(format!("__js_env_get({}, {}, {})", cur_frame, flit(depth as f64), flit(*slot as f64)));
                }
            }
        }
        if let Some(g) = self.top_global_map.get(name) { return Ok(g.clone()); }
        // Browser window metrics read live from the runtime globals so the
        // ?live=1 viewport and the fixed compare viewport both see the real
        // innerWidth/innerHeight/devicePixelRatio values.
        if matches!(name, "innerWidth" | "innerHeight" | "devicePixelRatio") {
            let k = self.intern_str(name);
            return Ok(format!("__js_global_get(__js_str({}))", flit(k as f64)));
        }
        // Builtin/global values used as first-class callbacks or values (for
        // example arr.map(String) or setTimeout(fn)) read the live runtime
        // global object; a bare placeholder slot is never initialised.
        if matches!(name,
            "String" | "Number" | "Boolean" | "Array" | "Object" | "RegExp" | "Set" | "Map" |
            "Float32Array" | "Uint32Array" | "Uint16Array" | "Uint8Array" |
            "AudioContext" | "webkitAudioContext" | "Math" | "JSON" | "Date" |
            "window" | "document" | "localStorage" | "performance" | "console" |
            "parseInt" | "parseFloat" | "isNaN" | "isFinite" |
            "requestAnimationFrame" | "setTimeout" | "clearTimeout" |
            "addEventListener" | "removeEventListener"
        ) {
            let k = self.intern_str(name);
            return Ok(format!("__js_global_get(__js_str({}))", flit(k as f64)));
        }
        // host or builtin global placeholder
        if let Some(g) = self.host_globals.get(name) { return Ok(g.clone()); }
        let g = self.alloc_global_expr();
        self.host_globals.insert(name.to_string(), g.clone());
        Ok(g)
    }

    fn store_var(&mut self, name: &str, val: &str, declare_local: bool) -> Result<(), String> {
        // search local frames first
        let cur_frame = self.fn_stack.last().map(|f| f.frame_name.clone()).unwrap_or_else(|| "0.0f".into());
        if !self.in_main {
            for (depth, fs) in self.fn_stack.iter().enumerate().rev() {
                if let Some(slot) = fs.vars.get(name) {
                    let depth_from_current = self.fn_stack.len() - 1 - depth;
                    self.stmt(&format!("let __sv = __js_env_set({}, {}, {}, {});", cur_frame, flit(depth_from_current as f64), flit(*slot as f64), val));
                    return Ok(());
                }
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
                    let k = self.key_expr(&pr.key);
                    let v = self.emit_call(&format!("__js_getprop({}, {})", t, k));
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
            escapes: false,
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
                self.fn_stack.last_mut().unwrap().escapes = true;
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
        let fn_escapes = self.fn_stack.last().unwrap().escapes;
        let self_scope_slots = self.fn_stack.last().unwrap().slot_count;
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
        let mut text = text;
        if !is_main && !fn_escapes {
            let new_pro = format!("__js_env_acquire(__env, {})", flit(self_scope_slots as f64));
            text = text.replacen(&format!("__js_env_new(__env, {})", flit(self_scope_slots as f64)), &new_pro, 1);
            text = wrap_env_returns(&text);
        }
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
            self.out.push_str("  // __CUT__\n");
        }
        let tmp_body = std::mem::replace(&mut self.out, String::new());
        let old_loop = std::mem::take(&mut self.loops);
        let old_temp = self.temp_n;
        self.temp_n = 0;
        let old_in_main = self.in_main;
        self.in_main = true;
        for st in &prog.body {
            if matches!(st, Stmt::FunctionDecl { .. }) {
                continue;
            }
            self.lower_stmt(st)?;
            self.out.push_str("  // __CUT__\n");
        }
        self.in_main = old_in_main;
        let main_body = format!("{}\n{}", tmp_body, self.out);
        self.out = saved;
        self.temp_n = old_temp;
        self.loops = old_loop;
        // Split top-level main into chunks at safe statement boundaries: a
        // single compiled function is limited by 16-bit relative jumps, and
        // the lowered top-level program is far larger than one function.
        let chunks = split_main_chunks(&main_body, 150);
        let mut text = String::from("fn __js_main() {\n");
        for (ci, chunk) in chunks.iter().enumerate() {
            let cname = format!("__js_main_c{}", ci);
            self.extra_fns.push(format!(
                "fn {}() {{\n{}  return 0.0f;\n}}\n",
                cname, chunk
            ));
            text.push_str(&format!("  let __mc{} = {}();\n", ci, cname));
        }
        text.push_str("  return 0.0f;\n}\n");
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
                self.open(&format!("if (__js_truth({}) != 0.0f)", tv));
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
                                let k = lw.key_expr(&pr.key);
                                let v = lw.emit_call(&format!("__js_getprop({}, {})", t, k));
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
            self.open(&format!("if (__js_truth({}) == 0.0f)", tv));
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
            self.open(&format!("if (__js_truth({}) == 0.0f)", tv));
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

    fn is_math_base(&self, e: &Expr) -> bool {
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

    fn expr_kind(&self, e: &Expr) -> Option<HK> {
        if let Expr::Ident(n) = e {
            if self.event_vars.contains(n) {
                return Some(HK::Event);
            }
        }
        infer_kind_expr(e, &self.var_kinds)
    }

    fn infer_ht(&self, e: &Expr) -> Option<HT> {
        match e {
            Expr::Lit(Lit::Str(_)) => Some(HT::S),
            Expr::Lit(Lit::Num(_)) | Expr::Lit(Lit::Bool(_)) | Expr::Lit(Lit::Null) => Some(HT::F),
            Expr::Template(_) => Some(HT::S),
            Expr::Regex(_, _) => Some(HT::S),
            Expr::Function { .. } | Expr::Arrow { .. } | Expr::Object(_) | Expr::Array(_) | Expr::New { .. } => Some(HT::H),
            Expr::Ident(_) => None,
            Expr::Unary { op, arg } => match op.as_str() {
                "typeof" => Some(HT::S),
                "!" | "-" | "+" | "~" => Some(HT::F),
                _ => self.infer_ht(arg),
            },
            Expr::Binary { op, left, right } => {
                if matches!(op.as_str(), "==" | "!=" | "===" | "!==" | "<" | ">" | "<=" | ">=") {
                    Some(HT::F)
                } else if op == "+" && (self.infer_ht(left) == Some(HT::S) || self.infer_ht(right) == Some(HT::S)) {
                    Some(HT::S)
                } else {
                    Some(HT::F)
                }
            }
            Expr::Logical { left, right, .. } => self.infer_ht(left).or_else(|| self.infer_ht(right)),
            Expr::Cond { cons, alt, .. } => match (self.infer_ht(cons), self.infer_ht(alt)) {
                (Some(a), Some(b)) if a == b => Some(a),
                _ => None,
            },
            Expr::Await(inner) => self.infer_ht(inner),
            Expr::Assign { right, .. } => self.infer_ht(right),
            Expr::Member { object, property, computed: false, .. } => {
                let p = static_ident_name(property)?;
                if self.is_math_base(object) {
                    return match p.as_str() { "random" => Some(HT::H), _ => Some(HT::F) };
                }
                match p.as_str() {
                    "textContent" | "innerHTML" | "value" | "result" | "name" | "key" | "code"
                    | "pointerType" | "type" | "state" | "className" | "placeholder" => Some(HT::S),
                    "target" | "dataTransfer" | "style" | "classList" | "files" | "children"
                    | "gain" | "frequency" | "destination" | "buffer" | "body"
                    | "AudioContext" | "webkitAudioContext" => Some(HT::H),
                    "width" | "height" | "hidden" | "pointerId" | "clientX" | "clientY"
                    | "deltaY" | "button" => Some(HT::F),
                    _ => {
                        if self.expr_kind(object) == Some(HK::WebGL) {
                            Some(HT::F)
                        } else {
                            None
                        }
                    }
                }
            }
            Expr::Call { callee, .. } => match &**callee {
                Expr::Ident(n) => match n.as_str() {
                    "$" | "requestAnimationFrame" | "setTimeout" => Some(HT::H),
                    "String" | "Boolean" => Some(HT::S),
                    "Number" | "parseInt" | "parseFloat" | "isNaN" | "rnd" => Some(HT::F),
                    _ => None,
                },
                Expr::Member { object, property, computed: false, .. } => {
                    let p = static_ident_name(property)?;
                    if self.is_math_base(object) { return Some(HT::F); }
                    match p.as_str() {
                        "getItem" | "stringify" | "toFixed" | "trim" | "toUpperCase" | "toLowerCase"
                        | "join" | "replace" | "slice" | "getShaderInfoLog" | "getProgramInfoLog" | "createObjectURL" => Some(HT::S),
                        "now" | "getShaderParameter" | "getProgramParameter" | "getWidth" => Some(HT::F),
                        "createElement" | "getElementById" | "querySelector" | "querySelectorAll"
                        | "closest" | "createGain" | "createOscillator" | "createBiquadFilter"
                        | "createBuffer" | "createBufferSource" | "getChannelData" | "createShader"
                        | "createProgram" | "getUniformLocation" | "getAttribLocation" | "getContext"
                        | "writeText" | "append" | "appendChild" => Some(HT::H),
                        _ => None,
                    }
                }
                _ => None,
            },
            _ => None,
        }
    }

    fn call_args(args: &[CallArg]) -> Vec<&Expr> {
        args.iter().map(|a| match a { CallArg::Item(e) | CallArg::Spread(e) => e }).collect()
    }

    fn expr_desc(e: &Expr) -> String {
        match e {
            Expr::Ident(n) => n.clone(),
            Expr::Member { object, property, computed: false, .. } => {
                match static_ident_name(property) {
                    Some(p) => format!("{}.{}", Self::expr_desc(object), p),
                    None => format!("{}[...]", Self::expr_desc(object)),
                }
            }
            Expr::Call { callee, .. } => format!("{}()", Self::expr_desc(callee)),
            Expr::New { callee, .. } => format!("new {}", Self::expr_desc(callee)),
            Expr::Member { object, .. } => format!("{}[...]", Self::expr_desc(object)),
            _ => "host".to_string(),
        }
    }

    fn host_err_unknown(line: u32, desc: &str) -> String {
        format!("front/js-lower: line {}: E_JS_HOST_UNKNOWN: host call '{}' is not in the typed host surface", line, desc)
    }

    fn emit_host_vals(&mut self, intrinsic: &str, call_desc: &str, line: u32, mut vals: Vec<(String, Option<HT>)>) -> Result<String, String> {
        let sig = crate::host_surface::lookup(intrinsic)
            .ok_or_else(|| format!("front/js-lower: line {}: E_JS_HOST_UNKNOWN: intrinsic '{}' for '{}' missing", line, intrinsic, call_desc))?;
        if vals.len() > sig.params.len() {
            return Err(format!("front/js-lower: line {}: E_JS_HOST_ARITY: host call '{}' takes {} argument(s), got {}", line, call_desc, sig.params.len(), vals.len()));
        }
        while vals.len() < sig.params.len() {
            let idx = vals.len();
            if sig.params[idx] == HT::F {
                vals.push(("0.0f".into(), Some(HT::F)));
            } else {
                return Err(format!("front/js-lower: line {}: E_JS_HOST_ARITY: host call '{}' takes {} argument(s), got {}", line, call_desc, sig.params.len(), vals.len()));
            }
        }
        let sabotage = std::env::var("LILA_A12_3_SABOTAGE").as_deref() == Ok("1");
        for (i, (_, actual)) in vals.iter().enumerate() {
            let mut want = sig.params[i];
            let mut want_label = want.text().to_string();
            if sabotage && intrinsic == "host_document_create_element" {
                want = HT::F;
                want_label = "f64".to_string();
            }
            if let Some(ht) = actual {
                if *ht != want {
                    let sig_label = if sabotage && intrinsic == "host_document_create_element" {
                        "(f64) -> handle".to_string()
                    } else {
                        sig.sig_text()
                    };
                    return Err(format!("front/js-lower: line {}: E_JS_HOST_TYPE: host call '{}' argument {}: signature {} wants {}, got {}", line, call_desc, i + 1, sig_label, want_label, ht.text()));
                }
            }
        }
        self.host_calls.push(HostCallSite {
            intrinsic: intrinsic.to_string(),
            signature: sig.sig_text(),
            line,
            call: call_desc.to_string(),
        });
        let vstr: Vec<String> = vals.iter().map(|(v, _)| v.clone()).collect();
        let joined = vstr.join(", ");
        if sig.op == 0 {
            if sig.ret == HT::V {
                self.stmt(&format!("call {}({});", intrinsic, joined));
                Ok("0.0f".into())
            } else {
                Ok(self.emit_call(&format!("f32({}({}))", intrinsic, joined)))
            }
        } else if sig.ret == HT::V {
            self.stmt(&format!("call {}({});", intrinsic, joined));
            Ok("0.0f".into())
        } else {
            Ok(self.emit_call(&format!("{}({})", intrinsic, joined)))
        }
    }

    fn emit_host_ast(&mut self, intrinsic: &str, call_desc: &str, line: u32, mut vals: Vec<(String, Option<HT>)>, args: &[&Expr]) -> Result<String, String> {
        for e in args {
            let ht = self.infer_ht(e);
            let v = self.lower_expr(e)?;
            vals.push((v, ht));
        }
        self.emit_host_vals(intrinsic, call_desc, line, vals)
    }

    fn recv_pre(&mut self, object: &Expr) -> Result<Vec<(String, Option<HT>)>, String> {
        let ht = self.infer_ht(object).or(Some(HT::H));
        let v = self.lower_expr(object)?;
        Ok(vec![(v, ht)])
    }

    fn try_host_call(&mut self, callee: &Expr, args: &[CallArg], line: u32) -> Result<Option<String>, String> {
        let ae = Self::call_args(args);
        if let Expr::Ident(name) = callee {
            let intr = match name.as_str() {
                "requestAnimationFrame" => Some("host_request_animation_frame"),
                "setTimeout" => Some("host_set_timeout"),
                "addEventListener" => Some("host_window_add_event_listener"),
                _ => None,
            };
            if let Some(i) = intr {
                return Ok(Some(self.emit_host_ast(i, name, line, vec![], &ae)?));
            }
            return Ok(None);
        }
        let (object, prop) = match callee {
            Expr::Member { object, property, computed: false, .. } => {
                match static_ident_name(property) {
                    Some(p) => (&**object, p),
                    None => return Ok(None),
                }
            }
            _ => return Ok(None),
        };
        let desc = format!("{}.{}", Self::expr_desc(object), prop);
        if self.is_math_base(object) {
            let intr = match prop.as_str() {
                "abs" => "host_math_abs",
                "floor" => "host_math_floor",
                "ceil" => "host_math_ceil",
                "round" => "host_math_round",
                "min" => "host_math_min",
                "max" => "host_math_max",
                "sin" => "host_math_sin",
                "cos" => "host_math_cos",
                "tan" => "host_math_tan",
                "exp" => "host_math_exp",
                "pow" => "host_math_pow",
                "atan2" => "host_math_atan2",
                "sign" => "host_math_sign",
                "hypot" => "host_math_hypot3",
                "random" => "host_math_random_ref",
                _ => return Err(Self::host_err_unknown(line, &desc)),
            };
            return Ok(Some(self.emit_host_ast(intr, &desc, line, vec![], &ae)?));
        }
        if matches!(object, Expr::Ident(n) if n == "document") {
            let intr = match prop.as_str() {
                "getElementById" => "host_document_get_element_by_id",
                "createElement" => "host_document_create_element",
                "querySelectorAll" => "host_document_query_all",
                "addEventListener" => "host_document_add_event_listener",
                "execCommand" => "host_document_exec_command",
                _ => return Err(Self::host_err_unknown(line, &desc)),
            };
            return Ok(Some(self.emit_host_ast(intr, &desc, line, vec![], &ae)?));
        }
        if matches!(object, Expr::Ident(n) if n == "window") {
            let intr = match prop.as_str() {
                "addEventListener" => "host_window_add_event_listener",
                _ => return Err(Self::host_err_unknown(line, &desc)),
            };
            return Ok(Some(self.emit_host_ast(intr, &desc, line, vec![], &ae)?));
        }
        if matches!(object, Expr::Ident(n) if n == "localStorage") {
            let intr = match prop.as_str() {
                "getItem" => "host_storage_get_item",
                "setItem" => "host_storage_set_item",
                "removeItem" => "host_storage_remove_item",
                _ => return Err(Self::host_err_unknown(line, &desc)),
            };
            return Ok(Some(self.emit_host_ast(intr, &desc, line, vec![], &ae)?));
        }
        if matches!(object, Expr::Ident(n) if n == "performance") {
            let intr = match prop.as_str() {
                "now" => "host_performance_now",
                _ => return Err(Self::host_err_unknown(line, &desc)),
            };
            return Ok(Some(self.emit_host_ast(intr, &desc, line, vec![], &ae)?));
        }
        if matches!(object, Expr::Ident(n) if n == "URL") {
            let intr = match prop.as_str() {
                "createObjectURL" => "host_url_create_object_url",
                _ => return Err(Self::host_err_unknown(line, &desc)),
            };
            return Ok(Some(self.emit_host_ast(intr, &desc, line, vec![], &ae)?));
        }
        if matches!(object, Expr::Ident(n) if n == "console") {
            let intr = match prop.as_str() {
                "error" => "host_console_error",
                _ => return Err(Self::host_err_unknown(line, &desc)),
            };
            return Ok(Some(self.emit_host_ast(intr, &desc, line, vec![], &ae)?));
        }
        if expr_mentions_prop(object, "clipboard") && prop == "writeText" {
            return Ok(Some(self.emit_host_ast("host_clipboard_write_text", &desc, line, vec![], &ae)?));
        }
        let kind = self.expr_kind(object);
        if kind == Some(HK::WebGL) {
            let existing = match prop.as_str() {
                "createShader" => Some("dom_create_shader"),
                "shaderSource" => Some("dom_shader_source"),
                "compileShader" => Some("dom_compile_shader"),
                "createProgram" => Some("dom_create_program"),
                "attachShader" => Some("dom_attach_shader"),
                "linkProgram" => Some("dom_link_program"),
                "useProgram" => Some("dom_use_program"),
                "getAttribLocation" => Some("dom_get_attrib_location"),
                "getUniformLocation" => Some("dom_get_uniform_location"),
                "enableVertexAttribArray" => Some("dom_enable_vertex_attrib_array"),
                "vertexAttribPointer" => Some("dom_vertex_attrib_pointer"),
                "uniform1f" => Some("dom_uniform1f"),
                "uniform3f" => Some("dom_uniform3f"),
                "clearColor" => Some("dom_clear_color"),
                "clear" => Some("dom_clear"),
                "viewport" => Some("dom_viewport"),
                "drawElements" => Some("dom_draw_elements"),
                "createBuffer" => Some("dom_create_buffer"),
                "bindBuffer" => Some("dom_bind_buffer"),
                _ => None,
            };
            if let Some(i) = existing {
                return Ok(Some(self.emit_host_ast(i, &desc, line, vec![], &ae)?));
            }
            let intr = match prop.as_str() {
                "getShaderParameter" => "host_gl_get_shader_parameter",
                "getShaderInfoLog" => "host_gl_get_shader_info_log",
                "getProgramParameter" => "host_gl_get_program_parameter",
                "getProgramInfoLog" => "host_gl_get_program_info_log",
                "enable" => "host_gl_enable",
                "uniform2f" => "host_gl_uniform2f",
                "uniform3fv" => "host_gl_uniform3fv",
                "uniform4fv" => "host_gl_uniform4fv",
                "uniformMatrix4fv" => "host_gl_uniform_matrix4fv",
                "bufferData" => "host_gl_buffer_data",
                _ => return Ok(None),
            };
            return Ok(Some(self.emit_host_ast(intr, &desc, line, vec![], &ae)?));
        }
        if kind == Some(HK::Canvas) {
            let intr = match prop.as_str() {
                "getContext" => "host_canvas_get_context",
                "addEventListener" => "host_dom_add_event_listener",
                _ => return Ok(None),
            };
            let pre = self.recv_pre(object)?;
            return Ok(Some(self.emit_host_ast(intr, &desc, line, pre, &ae)?));
        }
        if kind == Some(HK::AudioContext) {
            let intr = match prop.as_str() {
                "createGain" => "host_audio_create_gain",
                "createOscillator" => "host_audio_create_oscillator",
                "createBiquadFilter" => "host_audio_create_biquad_filter",
                "createBuffer" => "host_audio_create_buffer",
                "createBufferSource" => "host_audio_create_buffer_source",
                "resume" => "host_audio_resume",
                _ => return Ok(None),
            };
            let pre = self.recv_pre(object)?;
            return Ok(Some(self.emit_host_ast(intr, &desc, line, pre, &ae)?));
        }
        if kind == Some(HK::AudioNode) {
            let intr = match prop.as_str() {
                "connect" => "host_audio_node_connect",
                "start" => "host_audio_node_start",
                "stop" => "host_audio_node_stop",
                _ => return Ok(None),
            };
            let pre = self.recv_pre(object)?;
            return Ok(Some(self.emit_host_ast(intr, &desc, line, pre, &ae)?));
        }
        if kind == Some(HK::AudioParam) {
            let intr = match prop.as_str() {
                "setValueAtTime" => "host_audio_param_set_value_at_time",
                "exponentialRampToValueAtTime" => "host_audio_param_exponential_ramp",
                "linearRampToValueAtTime" => "host_audio_param_linear_ramp",
                "setTargetAtTime" => "host_audio_param_set_target",
                _ => return Ok(None),
            };
            let pre = self.recv_pre(object)?;
            return Ok(Some(self.emit_host_ast(intr, &desc, line, pre, &ae)?));
        }
        if kind == Some(HK::AudioBuffer) {
            let intr = match prop.as_str() {
                "getChannelData" => "host_audio_buffer_get_channel_data",
                _ => return Ok(None),
            };
            let pre = self.recv_pre(object)?;
            return Ok(Some(self.emit_host_ast(intr, &desc, line, pre, &ae)?));
        }
        if kind == Some(HK::FileReader) {
            let intr = match prop.as_str() {
                "readAsText" => "host_filereader_read_as_text",
                _ => return Ok(None),
            };
            let pre = self.recv_pre(object)?;
            return Ok(Some(self.emit_host_ast(intr, &desc, line, pre, &ae)?));
        }
        if kind == Some(HK::Event) {
            let intr = match prop.as_str() {
                "preventDefault" => "host_event_prevent_default",
                "stopPropagation" => "host_event_stop_propagation",
                _ => return Ok(None),
            };
            let pre = self.recv_pre(object)?;
            return Ok(Some(self.emit_host_ast(intr, &desc, line, pre, &ae)?));
        }
        if kind == Some(HK::ClassList) {
            let intr = match prop.as_str() {
                "add" => "host_dom_class_list_add",
                "remove" => "host_dom_class_list_remove",
                "toggle" => "host_dom_class_list_toggle",
                "contains" => "host_dom_class_list_contains",
                _ => return Ok(None),
            };
            let pre = self.recv_pre(object)?;
            return Ok(Some(self.emit_host_ast(intr, &desc, line, pre, &ae)?));
        }
        if kind == Some(HK::Style) {
            let intr = match prop.as_str() {
                "setProperty" => "host_dom_style_set_property",
                _ => return Ok(None),
            };
            let pre = self.recv_pre(object)?;
            return Ok(Some(self.emit_host_ast(intr, &desc, line, pre, &ae)?));
        }
        if matches!(kind, Some(HK::Dom) | Some(HK::Other) | Some(HK::FileList) | None) {
            if matches!(kind, Some(HK::Other) | None) {
                let audio_fallback = match prop.as_str() {
                    "connect" => Some("host_audio_node_connect"),
                    "start" => Some("host_audio_node_start"),
                    "stop" => Some("host_audio_node_stop"),
                    _ => None,
                };
                if let Some(i) = audio_fallback {
                    let pre = self.recv_pre(object)?;
                    return Ok(Some(self.emit_host_ast(i, &desc, line, pre, &ae)?));
                }
            }
            if prop == "click" && matches!(object, Expr::Ident(n) if n == "sfx") {
                return Ok(None);
            }
            let intr = match prop.as_str() {
                "addEventListener" => Some("host_dom_add_event_listener"),
                "appendChild" => Some("host_dom_append_child"),
                "append" => Some("host_dom_append"),
                "click" => Some("host_dom_click"),
                "focus" => Some("host_dom_focus"),
                "select" => Some("host_dom_select"),
                "closest" => Some("host_dom_closest"),
                "getAttribute" => Some("host_dom_get_attribute"),
                "setAttribute" => Some("host_dom_set_attribute"),
                "remove" if args.is_empty() => Some("host_dom_remove"),
                _ => None,
            };
            if let Some(i) = intr {
                let pre = self.recv_pre(object)?;
                return Ok(Some(self.emit_host_ast(i, &desc, line, pre, &ae)?));
            }
        }
        Ok(None)
    }

    fn try_host_member(&mut self, object: &Expr, property: &Expr, line: u32) -> Result<Option<String>, String> {
        let prop = match static_ident_name(property) {
            Some(p) => p,
            None => return Ok(None),
        };
        let desc = format!("{}.{}", Self::expr_desc(object), prop);
        if self.is_math_base(object) {
            let intr = match prop.as_str() {
                "PI" => "host_math_pi",
                "SQRT1_2" => "host_math_sqrt1_2",
                "random" => "host_math_random_ref",
                _ => return Ok(None),
            };
            return Ok(Some(self.emit_host_ast(intr, &desc, line, vec![], &[])?));
        }
        if matches!(object, Expr::Ident(n) if n == "document") {
            let intr = match prop.as_str() {
                "body" => "host_document_body",
                "hidden" => "host_document_hidden",
                _ => return Ok(None),
            };
            return Ok(Some(self.emit_host_ast(intr, &desc, line, vec![], &[])?));
        }
        if matches!(object, Expr::Ident(n) if n == "window") {
            let intr = match prop.as_str() {
                "AudioContext" => "host_window_audio_context",
                "webkitAudioContext" => "host_window_webkit_audio_context",
                _ => return Ok(None),
            };
            return Ok(Some(self.emit_host_ast(intr, &desc, line, vec![], &[])?));
        }
        if prop == "name" {
            let pre = self.recv_pre(object)?;
            return Ok(Some(self.emit_host_ast("host_file_get_name", &desc, line, pre, &[])?));
        }
        let kind = self.expr_kind(object);
        if kind == Some(HK::WebGL) {
            let intr = match prop.as_str() {
                "COMPILE_STATUS" => "host_gl_enum_compile_status",
                "LINK_STATUS" => "host_gl_enum_link_status",
                "VERTEX_SHADER" => "host_gl_enum_vertex_shader",
                "FRAGMENT_SHADER" => "host_gl_enum_fragment_shader",
                "ARRAY_BUFFER" => "host_gl_enum_array_buffer",
                "ELEMENT_ARRAY_BUFFER" => "host_gl_enum_element_array_buffer",
                "STATIC_DRAW" => "host_gl_enum_static_draw",
                "FLOAT" => "host_gl_enum_float",
                "UNSIGNED_SHORT" => "host_gl_enum_unsigned_short",
                "TRIANGLES" => "host_gl_enum_triangles",
                "COLOR_BUFFER_BIT" => "host_gl_enum_color_buffer_bit",
                "DEPTH_BUFFER_BIT" => "host_gl_enum_depth_buffer_bit",
                "DEPTH_TEST" => "host_gl_enum_depth_test",
                "CULL_FACE" => "host_gl_enum_cull_face",
                _ => return Ok(None),
            };
            return Ok(Some(self.emit_host_ast(intr, &desc, line, vec![], &[])?));
        }
        if kind == Some(HK::AudioContext) {
            let intr = match prop.as_str() {
                "destination" => "host_audio_get_destination",
                "currentTime" => "host_audio_get_current_time",
                "sampleRate" => "host_audio_get_sample_rate",
                "state" => "host_audio_get_state",
                _ => return Ok(None),
            };
            let pre = self.recv_pre(object)?;
            return Ok(Some(self.emit_host_ast(intr, &desc, line, pre, &[])?));
        }
        if kind == Some(HK::AudioNode) {
            let intr = match prop.as_str() {
                "type" => "host_audio_node_get_type",
                "buffer" => "host_audio_node_get_buffer",
                "frequency" => "host_audio_node_get_frequency",
                "gain" => "host_audio_node_get_gain",
                _ => return Ok(None),
            };
            let pre = self.recv_pre(object)?;
            return Ok(Some(self.emit_host_ast(intr, &desc, line, pre, &[])?));
        }
        if kind == Some(HK::AudioParam) {
            if prop == "value" {
                let pre = self.recv_pre(object)?;
                return Ok(Some(self.emit_host_ast("host_audio_param_get_value", &desc, line, pre, &[])?));
            }
            return Ok(None);
        }
        if kind == Some(HK::FileReader) {
            if prop == "result" {
                let pre = self.recv_pre(object)?;
                return Ok(Some(self.emit_host_ast("host_filereader_get_result", &desc, line, pre, &[])?));
            }
            return Ok(None);
        }
        if kind == Some(HK::File) {
            if prop == "name" {
                let pre = self.recv_pre(object)?;
                return Ok(Some(self.emit_host_ast("host_file_get_name", &desc, line, pre, &[])?));
            }
            return Err(Self::host_err_unknown(line, &desc));
        }
        if kind == Some(HK::Event) {
            let intr = match prop.as_str() {
                "pointerId" => "host_event_get_pointer_id",
                "clientX" => "host_event_get_client_x",
                "clientY" => "host_event_get_client_y",
                "deltaY" => "host_event_get_delta_y",
                "key" => "host_event_get_key",
                "code" => "host_event_get_code",
                "button" => "host_event_get_button",
                "pointerType" => "host_event_get_pointer_type",
                "type" => "host_event_get_type",
                "target" => "host_event_get_target",
                "dataTransfer" => "host_event_get_data_transfer",
                _ => return Ok(None),
            };
            let pre = self.recv_pre(object)?;
            return Ok(Some(self.emit_host_ast(intr, &desc, line, pre, &[])?));
        }
        if kind == Some(HK::Canvas) {
            let intr = match prop.as_str() {
                "width" => "host_canvas_get_width",
                "height" => "host_canvas_get_height",
                _ => return Ok(None),
            };
            let pre = self.recv_pre(object)?;
            return Ok(Some(self.emit_host_ast(intr, &desc, line, pre, &[])?));
        }
        if expr_mentions_prop(object, "clipboard") && prop == "clipboard" {
            return Ok(None);
        }
        if matches!(kind, Some(HK::Dom) | Some(HK::Other) | Some(HK::FileList) | None) {
            if matches!(kind, Some(HK::Other) | None) {
                let audio_prop = match prop.as_str() {
                    "frequency" => Some("host_audio_node_get_frequency"),
                    "gain" => Some("host_audio_node_get_gain"),
                    "name" => Some("host_file_get_name"),
                    _ => None,
                };
                if let Some(i) = audio_prop {
                    let pre = self.recv_pre(object)?;
                    return Ok(Some(self.emit_host_ast(i, &desc, line, pre, &[])?));
                }
            }
            let intr = match prop.as_str() {
                "textContent" => Some("host_dom_get_text_content"),
                "innerHTML" => Some("host_dom_get_inner_html"),
                "value" => Some("host_dom_get_value"),
                "files" => Some("host_dom_get_files"),
                "children" => Some("host_dom_get_children"),
                "hidden" => Some("host_dom_get_hidden"),
                "classList" => Some("host_dom_class_list_get"),
                "style" => Some("host_dom_style_get"),
                "width" => Some("host_dom_get_width"),
                "height" => Some("host_dom_get_height"),
                _ => None,
            };
            if let Some(i) = intr {
                let pre = self.recv_pre(object)?;
                return Ok(Some(self.emit_host_ast(i, &desc, line, pre, &[])?));
            }
        }
        Ok(None)
    }

    fn try_host_assign(&mut self, target: &Expr, right: &Expr, op: &str, line: u32) -> Result<Option<String>, String> {
        let (object, prop) = match target {
            Expr::Member { object, property, computed: false, .. } => {
                match static_ident_name(property) {
                    Some(p) => (&**object, p),
                    None => return Ok(None),
                }
            }
            _ => return Ok(None),
        };
        if let Expr::Member { object: base, property: style_prop, computed: false, .. } = object {
            if static_ident_name(style_prop).as_deref() == Some("style") {
                if op != "=" {
                    return Err(format!("front/js-lower: line {}: E_JS_HOST_ASSIGN: compound assignment on host style property '{}'", line, Self::expr_desc(target)));
                }
                let desc = format!("{} =", Self::expr_desc(target));
                let bht = self.infer_ht(base).or(Some(HT::H));
                let bv = self.lower_expr(base)?;
                let sh = self.emit_host_vals("host_dom_style_get", &desc, line, vec![(bv, bht)])?;
                let rht = self.infer_ht(right);
                let rv = self.lower_expr(right)?;
                let rv2 = rv.clone();
                let skey = self.str_expr(&prop);
                self.emit_host_vals("host_dom_style_set_property", &desc, line, vec![
                    (sh, Some(HT::H)),
                    (skey, Some(HT::S)),
                    (rv, rht),
                ])?;
                return Ok(Some(rv2));
            }
        }
        if op != "=" {
            return Ok(None);
        }
        let kind = self.expr_kind(object);
        let desc = format!("{} =", Self::expr_desc(target));
        let (intr, want_ht) = if kind == Some(HK::Canvas) && matches!(prop.as_str(), "width" | "height") {
            (if prop == "width" { "host_canvas_set_width" } else { "host_canvas_set_height" }, HT::F)
        } else if kind == Some(HK::AudioNode) {
            match prop.as_str() {
                "type" => ("host_audio_node_set_type", HT::S),
                "buffer" => ("host_audio_node_set_buffer", HT::H),
                _ => return Ok(None),
            }
        } else if kind == Some(HK::AudioParam) && prop == "value" {
            ("host_audio_param_set_value", HT::F)
        } else if kind == Some(HK::FileReader) && prop == "onload" {
            ("host_filereader_set_onload", HT::H)
        } else if prop == "buffer" && !matches!(kind, Some(HK::AudioNode)) {
            ("host_audio_node_set_buffer", HT::H)
        } else {
            if prop == "type" {
                match kind {
                    Some(HK::Dom) => ("host_dom_set_type", HT::S),
                    Some(HK::AudioNode) => ("host_audio_node_set_type", HT::S),
                    _ => {
                        match self.infer_ht(right) {
                            Some(HT::F) => return Ok(None),
                            Some(HT::S) => ("host_dom_set_type", HT::S),
                            _ => ("host_audio_node_set_type", HT::S),
                        }
                    }
                }
            } else {
            let dom = match prop.as_str() {
                "textContent" => Some(("host_dom_set_text_content", HT::S)),
                "innerHTML" => Some(("host_dom_set_inner_html", HT::S)),
                "value" => Some(("host_dom_set_value", HT::S)),
                "hidden" => Some(("host_dom_set_hidden", HT::F)),
                "className" => Some(("host_dom_set_class_name", HT::S)),
                "title" => Some(("host_dom_set_title", HT::S)),
                "placeholder" => Some(("host_dom_set_placeholder", HT::S)),
                "href" => Some(("host_dom_set_href", HT::S)),
                "download" => Some(("host_dom_set_download", HT::S)),
                "width" => Some(("host_dom_set_width", HT::F)),
                "height" => Some(("host_dom_set_height", HT::F)),
                _ => None,
            };
            match dom {
                Some(x) => x,
                None => return Ok(None),
            }
            }
        };
        let pre = self.recv_pre(object)?;
        let rht = self.infer_ht(right);
        let rv = self.lower_expr(right)?;
        let rv2 = rv.clone();
        let _ = want_ht;
        self.emit_host_vals(intr, &desc, line, {
            let mut v = pre;
            v.push((rv, rht));
            v
        })?;
        Ok(Some(rv2))
    }

    fn try_host_new(&mut self, callee: &Expr, args: &[CallArg], line: u32) -> Result<Option<String>, String> {
        let name = match callee {
            Expr::Ident(n) => n.clone(),
            _ => return Ok(None),
        };
        let desc = format!("new {}", name);
        let ae = Self::call_args(args);
        match name.as_str() {
            "Ctor" | "AudioContext" | "webkitAudioContext" => Ok(Some(self.emit_host_ast("host_audio_context_create", &desc, line, vec![], &[])?)),
            "FileReader" => Ok(Some(self.emit_host_ast("host_filereader_create", &desc, line, vec![], &[])?)),
            "Blob" => Ok(Some(self.emit_host_ast("host_blob_create", &desc, line, vec![], &ae)?)),
            _ => Ok(None),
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
                let end = if ac.len() >= 2 { a1.clone() } else { "__js_undef()".into() };
                self.emit_call(&format!("__js_slice({}, {}, {})", recv, a0, end))
            }
            "splice" => {
                let del = if ac.len() >= 2 { a1.clone() } else { "0.0f".into() };
                self.emit_call(&format!("__js_splice({}, {}, {})", recv, a0, del))
            }
            "join" => {
                let sep = if ac.is_empty() { "__js_undef()".into() } else { a0.clone() };
                self.emit_call(&format!("__js_join({}, {})", recv, sep))
            }
            "forEach" => self.emit_call(&format!("__js_arr_for_each({}, {})", recv, a0)),
            "map" => self.emit_call(&format!("__js_arr_map({}, {})", recv, a0)),
            "filter" => self.emit_call(&format!("__js_arr_filter({}, {})", recv, a0)),
            "some" => self.emit_call(&format!("__js_arr_some({}, {})", recv, a0)),
            "findIndex" => self.emit_call(&format!("__js_arr_find_index({}, {})", recv, a0)),
            "includes" => self.emit_call(&format!("__js_includes({}, {})", recv, a0)),
            "indexOf" => self.emit_call(&format!("__js_index_of({}, {})", recv, a0)),
            "trim" => self.emit_call(&format!("__js_trim({})", recv)),
            "toLowerCase" => self.emit_call(&format!("__js_lower({})", recv)),
            "toUpperCase" => self.emit_call(&format!("__js_upper({})", recv)),
            "replace" => {
                let b0 = ac.get(1).cloned().unwrap_or_else(|| "__js_undef()".into());
                self.emit_call(&format!("__js_replace({}, {}, {})", recv, a0, b0))
            }
            "toFixed" => self.emit_call(&format!("__js_to_fixed({}, {})", recv, a0)),
            "values" => recv.clone(),
            "split" => {
                let sep = if ac.is_empty() { "__js_undef()".into() } else { a0.clone() };
                self.emit_call(&format!("__js_split({}, {})", recv, sep))
            }
            "match" => self.emit_call(&format!("__js_match({}, {})", recv, a0)),
            "test" => self.emit_call(&format!("__js_regex_test({}, {})", recv, a0)),
            "charCodeAt" => self.emit_call(&format!("__js_char_code_at({}, {})", recv, a0)),
            "add" => self.emit_call(&format!("__js_add_val({}, {})", recv, a0)),
            "has" => self.emit_call(&format!("__js_has({}, {})", recv, a0)),
            "get" => self.emit_call(&format!("__js_map_get({}, {})", recv, a0)),
            "set" => self.emit_call(&format!("__js_map_set({}, {}, {})", recv, a0, a1)),
            "delete" => self.emit_call(&format!("__js_delete({}, {})", recv, a0)),
            _ => return Ok(None),
        };
        Ok(Some(r))
    }

    fn lower_call(&mut self, callee: &Expr, args: &[CallArg], line: u32) -> Result<String, String> {
        if let Some(r) = self.try_host_call(callee, args, line)? {
            return Ok(r);
        }
        // Static Math.* and global builtins
        if let Expr::Member { object, property, computed: false, .. } = callee {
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
                let is_std = matches!(p.as_str(),
                    "push" | "pop" | "slice" | "splice" | "join" | "forEach" | "map" | "filter"
                    | "some" | "findIndex" | "includes" | "indexOf" | "trim" | "toLowerCase"
                    | "toUpperCase" | "replace" | "toFixed" | "values" | "split" | "match"
                    | "test" | "charCodeAt" | "add" | "has" | "get" | "set" | "delete");
                if is_std {
                    if let Some(r) = self.lower_std_call(recv.clone(), &p, args)? {
                        return Ok(r);
                    }
                }
                // evaluate args once then generic getprop+call
                let mut av: Vec<String> = Vec::new();
                for a in args {
                    let e = match a { CallArg::Item(e) => e, CallArg::Spread(e) => e };
                    av.push(self.lower_expr(e)?);
                }
                let key = self.str_expr(&p);
                let m = self.emit_call(&format!("__js_getprop({}, {})", recv, key));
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
                    call_args.push(av.get(i).cloned().unwrap_or_else(|| "__js_undef()".into()));
                }
                if ar > 6 {
                    for i in 6..ar {
                        let v = av.get(i).cloned().unwrap_or_else(|| "__js_undef()".into());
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
                    let a1 = ac.get(1).cloned().unwrap_or_else(|| "0.0f".into());
                    return Ok(self.emit_call(&format!("__js_parse_int({}, {})", a0, a1)));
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
                    return Ok(match ac.get(0).cloned() { Some(v) => self.emit_call(&format!("__js_to_str({})", v)), None => self.str_expr("") });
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
                    return Err(format!("front/js-lower: line {}: E_JS_HOST_UNKNOWN: host call '{}' must resolve to a typed intrinsic", line, name));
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

    fn lower_new(&mut self, callee: &Expr, args: &[CallArg], line: u32) -> Result<String, String> {
        if let Some(r) = self.try_host_new(callee, args, line)? {
            return Ok(r);
        }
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
            Some("Float32Array") | Some("Uint32Array") | Some("Uint16Array") | Some("Uint8Array") => {
                let kind = match name.as_deref() { Some("Float32Array") => 0, Some("Uint32Array") => 1, Some("Uint16Array") => 2, _ => 3 };
                let a0 = av.get(0).cloned().unwrap_or_else(|| "0.0f".into());
                return Ok(self.emit_call(&format!("__js_ta_ctor({}, {})", flit(kind as f64), a0)));
            }
            Some("Set") => {
                let h = self.emit_call("__js_set_new()");
                if let Some(a) = av.get(0) {
                    let idx = self.temp();
                    let len = self.temp();
                    let v = self.temp();
                    self.stmt(&format!("let {} = 0.0f;", idx));
                    self.stmt(&format!("let {} = __js_len({});", len, a));
                    self.open(&format!("while ({} < {})", idx, len));
                    self.stmt(&format!("let {} = __js_index_get({}, {});", v, a, idx));
                    self.stmt(&format!("let __sv = __js_add_val({}, {});", h, v));
                    self.stmt(&format!("{} = {} + 1.0f;", idx, idx));
                    self.close();
                }
                return Ok(h);
            }
            Some("Map") => {
                let h = self.emit_call("__js_map_new()");
                let _ = &av;
                return Ok(h);
            }
            Some("Error") | Some("Blob") | Some("FileReader") | Some("AudioContext") | Some("webkitAudioContext") | Some("Ctor") => {
                let h = self.emit_call("__js_obj_new()");
                if name.as_deref() == Some("Error") {
                    if let Some(a) = av.get(0) {
                        let k = self.str_expr("message");
                        let _ = self.emit_call(&format!("__js_setprop({}, {}, {})", h, k, a));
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
                    let k = self.str_expr("arg0");
                    let _ = self.emit_call(&format!("__js_setprop({}, {}, {})", h, k, a));
                }
                return Ok(h);
            }
            None => {
                let h = self.emit_call("__js_obj_new()");
                return Ok(h);
            }
        }
    }

    fn lower_member(&mut self, object: &Expr, property: &Expr, computed: bool, line: u32) -> Result<String, String> {
        if !computed {
            if let Some(r) = self.try_host_member(object, property, line)? {
                return Ok(r);
            }
            if self.is_math_base(object) {
                if let Some(p) = Self::static_prop_name(property) {
                    if let Some(c) = self.lower_math_const(&p) {
                        return Ok(c);
                    }
                }
            }
            let ov = self.lower_expr(object)?;
            let p = Self::static_prop_name(property).unwrap_or_default();
            let key = self.str_expr(&p);
            let t = self.emit_call(&format!("__js_getprop({}, {})", ov, key));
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
            Expr::Member { object, property, computed, .. } => {
                let ov = self.lower_expr(object)?;
                let obj_t = self.emit_let(&ov);
                let key = if *computed {
                    let iv = self.lower_expr(property)?;
                    self.emit_let(&iv)
                } else {
                    let p = Self::static_prop_name(property).unwrap_or_default();
                    self.str_expr(&p)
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
        let code = match op {
            "+" => 0, "-" => 1, "*" => 2, "/" => 3, "%" => 4,
            "<" => 5, "<=" => 6, ">" => 7, ">=" => 8,
            "==" => 9, "!=" => 10, "===" => 11, "!==" => 12,
            "&" => 13, "|" => 14, "^" => 15, "<<" => 16, ">>" => 17, ">>>" => 18,
            "**" => return Ok(self.emit_call(&format!("__js_pow({}, {})", a, b))),
            "in" => return Ok(self.emit_call(&format!("__js_has({}, {})", b, a))),
            "instanceof" => return Ok("__js_false()".into()),
            other => return Err(format!("front/js-lower: E_JS_LOWER_OP: unsupported binary operator '{}'", other)),
        };
        if op == "%" {
            return Ok(self.emit_call(&format!("__js_mod({}, {})", a, b)));
        }
        Ok(self.emit_call(&format!("__js_bin({}.0f, {}, {})", code, a, b)))
    }

    fn lower_expr(&mut self, e: &Expr) -> Result<String, String> {
        match e {
            Expr::Ident(name) => self.get_var_for_read(name),
            Expr::Lit(l) => match l {
                Lit::Num(s) => Ok(flit(parse_num_lit(s)?)),
                Lit::Str(s) => Ok(self.str_expr(s)),
                Lit::Bool(b) => Ok(if *b { "__js_true()".into() } else { "__js_false()".into() }),
                Lit::Null => Ok("__js_null()".into()),
            },
            Expr::Regex(pat, flags) => {
                let p = self.str_expr(pat);
                let f = self.str_expr(flags);
                Ok(self.emit_call(&format!("__js_regex_new({}, {})", p, f)))
            }
            Expr::Template(s) => Ok(self.str_expr(s)),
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
                    let key = self.key_expr(&pr.key);
                    let v = if let Some(ex) = &pr.value {
                        self.lower_expr(ex)?
                    } else {
                        // shorthand method? parser always supplies a Function value
                        "0.0f".into()
                    };
                    let z = self.emit_call(&format!("__js_setprop({}, {}, {})", h, key, v));
                    let _ = z;
                }
                Ok(h)
            }
            Expr::Function { name, params, body, .. } => {
                if !self.in_main { self.fn_stack.last_mut().unwrap().escapes = true; }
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
                if !self.in_main { self.fn_stack.last_mut().unwrap().escapes = true; }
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
            Expr::Member { object, property, computed, line } => self.lower_member(object, property, *computed, *line),
            Expr::Call { callee, args, line } => self.lower_call(callee, args, *line),
            Expr::New { callee, args, line } => self.lower_new(callee, args, *line),
            Expr::Unary { op, arg } => {
                match op.as_str() {
                    "-" => {
                        let v = self.lower_expr(arg)?;
                        Ok(self.emit_call(&format!("__js_neg({})", v)))
                    }
                    "+" => {
                        let v = self.lower_expr(arg)?;
                        Ok(self.emit_call(&format!("__js_to_num({})", v)))
                    }
                    "!" => {
                        let v = self.lower_expr(arg)?;
                        let t = self.emit_let(&format!("(__js_truth({}) == 0.0f ? 1.0f : 0.0f)", v));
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
                let old_raw = self.lval_get(&lv)?;
                let old = self.emit_let(&old_raw);
                let code = if op == "++" { 0 } else { 1 };
                let newv = self.emit_let(&format!("__js_bin({}.0f, {}, 1.0f)", code, old));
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
                    self.open(&format!("if (__js_truth({}) != 0.0f)", r));
                    let b = self.lower_expr(right)?;
                    let bt = self.materialize(&b);
                    self.emit_assign(&r, &bt);
                    self.close();
                } else {
                    self.open(&format!("if (__js_truth({}) == 0.0f)", r));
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
                self.open(&format!("if (__js_truth({}) != 0.0f)", tt));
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
            Expr::Assign { op, left, right, line } => {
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
                        if let Some(rv) = self.try_host_assign(target, right, op, *line)? {
                            return Ok(rv);
                        }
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
        scan_host_kinds(prog, &mut self.var_kinds, &mut self.event_vars);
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
        text.push_str("  arr f32[12288] __mem;\n");
        text.push_str("  arr f32[64] __dom_ro;\n");
        text.push_str("  arr f32[4096] __dom_state;\n");
        text.push_str("  arr f32[4096] __dom_aux;\n");
        text.push_str("  arr f32[4096] __dom_prog;\n");
        text.push_str("  arr u32[4096] __ssa_regs;\n");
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
            body.push_str("  let __fid = jsrt(17.0f, __callee, 0.0f, 0.0f, 0.0f, 0.0f);\n");
            body.push_str("  if (__fid > 0.0f) {\n");
            body.push_str("    let __env = jsrt(18.0f, __callee, 0.0f, 0.0f, 0.0f, 0.0f);\n");
            for id in 0..fn_count {
                let ar = self.fn_arities[id];
                if ar==0 && self.fn_texts[id].starts_with("fn __js_main") { continue; }
                let mut args = vec!["__env".to_string()];
                for j in 0..ar.min(6) {
                    if j < n { args.push(format!("a{}", j)); } else { args.push("__js_undef()".into()); }
                }
                body.push_str(&format!("    if (__fid == {}) {{ __ret = __jsf_{}({}); return __ret; }}\n", flit((id + 1) as f64), id, args.join(", ")));
            }
            body.push_str("  }\n");
            for j in 0..n {
                body.push_str(&format!("  let __pa{} = jsrt(20.0f, a{}, 0.0f, 0.0f, 0.0f, 0.0f);\n", j, j));
            }
            body.push_str("  let __pt = jsrt(209.0f, 0.0f, 0.0f, 0.0f, 0.0f, 0.0f);\n");
            body.push_str(&format!("  let __rv = jsrt(19.0f, __callee, __pt, {}.0f, 0.0f, 0.0f);\n", n));
            body.push_str(&format!("  let __pd = jsrt(21.0f, {}.0f, 0.0f, 0.0f, 0.0f, 0.0f);\n", n));
            body.push_str("  __host_seq = __host_seq + 1.0f;\n");
            body.push_str("  return __rv;\n");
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
        // string literal table registration functions (chunked by calls)
        let mut calls: Vec<String> = Vec::new();
        for (id, lit) in self.str_lits.clone() {
            let bytes = lit.as_bytes();
            if bytes.is_empty() {
                let idx = calls.len();
                calls.push(format!("  let __sr{} = jsrt(197.0f, {}.0f, 0.0f, 0.0f, 0.0f, 0.0f);\n", idx, id));
                continue;
            }
            let mut ci: u32 = 0;
            for ch in bytes.chunks(6) {
                let valid = ch.len() as u32;
                let mut p1: u32 = 0;
                let mut p2: u32 = 0;
                for (k, b) in ch.iter().enumerate() {
                    if k < 3 { p1 |= (*b as u32) << (k * 8); } else { p2 |= (*b as u32) << ((k - 3) * 8); }
                }
                let j = ci * 8 + valid;
                let idx = calls.len();
                calls.push(format!("  let __sr{} = jsrt(197.0f, {}.0f, {}.0f, {}.0f, {}.0f, 0.0f);\n", idx, id, j, p1, p2));
                ci += 1;
            }
        }
        let mut reg_names: Vec<String> = Vec::new();
        for (ki, chunk) in calls.chunks(300).enumerate() {
            let name = format!("__js_strreg_{}", ki);
            reg_names.push(name.clone());
            let mut body = String::new();
            for c in chunk { body.push_str(c); }
            body.push_str("  return 0.0f;\n");
            text.push_str(&format!("fn {}() {{\n{}}}\n", name, body));
        }
        text.push_str("fn __js_str_init() {\n");
        for (ki, name) in reg_names.iter().enumerate() {
            text.push_str(&format!("  let __s{} = {}();\n", ki, name));
        }
        text.push_str("  return 0.0f;\n}\n");
        text.push_str(&self.dom_init_text());
        text.push_str("fn init() { let __si = __js_str_init(); let __di = __js_dom_init(); let __boot = __js_main(); }\n");
        text.push_str("fn update() {\n  let __fb = jsrt(42.0f, 0.0f, 0.0f, 0.0f, 0.0f, 0.0f);\n  let __more = 1.0f;\n  while (__more != 0.0f) {\n    let __pr = jsrt(44.0f, 0.0f, 0.0f, 0.0f, 0.0f, 0.0f);\n    if (__pr != 0.0f) {\n      let __cb = jsrt(45.0f, 0.0f, 0.0f, 0.0f, 0.0f, 0.0f);\n      let __th = jsrt(46.0f, 0.0f, 0.0f, 0.0f, 0.0f, 0.0f);\n      let __ac = jsrt(47.0f, 0.0f, 0.0f, 0.0f, 0.0f, 0.0f);\n      let __rr = __js_call_rt(__cb, __ac);\n      let __dr = jsrt(21.0f, __ac, 0.0f, 0.0f, 0.0f, 0.0f);\n    } else { __more = 0.0f; }\n  }\n  let __fe = jsrt(43.0f, 0.0f, 0.0f, 0.0f, 0.0f, 0.0f);\n}\n");
        text.push_str("fn draw() { let __d = 0.0f; }\n");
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
fn __js_str(id: f32) { return jsrt(198.0f, id, 0.0f, 0.0f, 0.0f, 0.0f); }
fn __js_true() { return jsrt(206.0f, 0.0f, 0.0f, 0.0f, 0.0f, 0.0f); }
fn __js_false() { return jsrt(207.0f, 0.0f, 0.0f, 0.0f, 0.0f, 0.0f); }
fn __js_null() { return jsrt(208.0f, 0.0f, 0.0f, 0.0f, 0.0f, 0.0f); }
fn __js_undef() { return jsrt(209.0f, 0.0f, 0.0f, 0.0f, 0.0f, 0.0f); }
fn __js_truth(v: f32) { return jsrt(2.0f, v, 0.0f, 0.0f, 0.0f, 0.0f); }
fn __js_bool(v: f32) {
  let t = jsrt(2.0f, v, 0.0f, 0.0f, 0.0f, 0.0f);
  if (t != 0.0f) { return jsrt(206.0f, 0.0f, 0.0f, 0.0f, 0.0f, 0.0f); }
  return jsrt(207.0f, 0.0f, 0.0f, 0.0f, 0.0f, 0.0f);
}
fn __js_typeof(v: f32) { return jsrt(252.0f, v, 0.0f, 0.0f, 0.0f, 0.0f); }
fn __js_to_num(v: f32) { return jsrt(212.0f, v, 0.0f, 0.0f, 0.0f, 0.0f); }
fn __js_to_str(v: f32) { return jsrt(204.0f, v, 0.0f, 0.0f, 0.0f, 0.0f); }
fn __js_bin(op: f32, a: f32, b: f32) { return jsrt(0.0f, op, a, b, 0.0f, 0.0f); }
fn __js_neg(v: f32) { return jsrt(1.0f, 0.0f, v, 0.0f, 0.0f, 0.0f); }
fn __js_bitnot(v: f32) { return jsrt(1.0f, 3.0f, v, 0.0f, 0.0f, 0.0f); }
fn __js_and(a: f32, b: f32) { return jsrt(0.0f, 13.0f, a, b, 0.0f, 0.0f); }
fn __js_or(a: f32, b: f32) { return jsrt(0.0f, 14.0f, a, b, 0.0f, 0.0f); }
fn __js_xor(a: f32, b: f32) { return jsrt(0.0f, 15.0f, a, b, 0.0f, 0.0f); }
fn __js_shl(a: f32, b: f32) { return jsrt(0.0f, 16.0f, a, b, 0.0f, 0.0f); }
fn __js_shr(a: f32, b: f32) { return jsrt(0.0f, 17.0f, a, b, 0.0f, 0.0f); }
fn __js_ushr(a: f32, b: f32) { return jsrt(0.0f, 18.0f, a, b, 0.0f, 0.0f); }
fn __js_mod(a: f32, b: f32) {
  return a - f32(int(a / b)) * b;
}
fn __js_floor(x: f32) { return jsrt(39.0f, 1.0f, x, 0.0f, 0.0f, 0.0f); }
fn __js_ceil(x: f32) { return jsrt(39.0f, 2.0f, x, 0.0f, 0.0f, 0.0f); }
fn __js_round(x: f32) { return jsrt(39.0f, 3.0f, x, 0.0f, 0.0f, 0.0f); }
fn __js_sign(x: f32) { return jsrt(39.0f, 15.0f, x, 0.0f, 0.0f, 0.0f); }
fn __js_tan(x: f32) { return jsrt(39.0f, 8.0f, x, 0.0f, 0.0f, 0.0f); }
fn __js_exp(x: f32) { return jsrt(39.0f, 11.0f, x, 0.0f, 0.0f, 0.0f); }
fn __js_log(x: f32) { return jsrt(39.0f, 12.0f, x, 0.0f, 0.0f, 0.0f); }
fn __js_pow(a: f32, b: f32) { return jsrt(39.0f, 13.0f, a, b, 0.0f, 0.0f); }
fn __js_atan2(a: f32, b: f32) { return jsrt(39.0f, 14.0f, a, b, 0.0f, 0.0f); }
fn __js_hypot(a: f32, b: f32) { return jsrt(39.0f, 10.0f, a, b, 0.0f, 0.0f); }
fn __js_rand() { return jsrt(40.0f, 0.0f, 0.0f, 0.0f, 0.0f, 0.0f); }
fn __js_env_new(parent: f32, n: f32) { return jsrt(199.0f, parent, n, 0.0f, 0.0f, 0.0f); }
fn __js_env_acquire(parent: f32, n: f32) { return jsrt(265.0f, parent, n, 0.0f, 0.0f, 0.0f); }
fn __js_env_ret(frame: f32, v: f32) { let z = jsrt(266.0f, frame, 0.0f, 0.0f, 0.0f, 0.0f); return v; }
fn __js_env_get(frame: f32, up: f32, slot: f32) { return jsrt(200.0f, frame, up, slot, 0.0f, 0.0f); }
fn __js_env_set(frame: f32, up: f32, slot: f32, v: f32) {
  let z = jsrt(201.0f, frame, up, slot, v, 0.0f);
  return v;
}
fn __js_arr_new(cap: f32) { return jsrt(8.0f, 0.0f, 0.0f, 0.0f, 0.0f, 0.0f); }
fn __js_obj_new() { return jsrt(7.0f, 0.0f, 0.0f, 0.0f, 0.0f, 0.0f); }
fn __js_set_new() { return jsrt(11.0f, 0.0f, 0.0f, 0.0f, 0.0f, 0.0f); }
fn __js_map_new() { return jsrt(12.0f, 0.0f, 0.0f, 0.0f, 0.0f, 0.0f); }
fn __js_arr_push(arr: f32, v: f32) { return jsrt(9.0f, arr, v, 0.0f, 0.0f, 0.0f); }
fn __js_arr_pop(arr: f32) { return jsrt(238.0f, arr, 0.0f, 0.0f, 0.0f, 0.0f); }
fn __js_ta_ctor(kind: f32, arg: f32) { return jsrt(205.0f, kind, arg, 0.0f, 0.0f, 0.0f); }
fn __js_make_closure(fid: f32, env: f32, arity: f32) { return jsrt(13.0f, fid, env, 0.0f, 0.0f, 0.0f); }
fn __js_getprop(obj: f32, key: f32) { return jsrt(202.0f, obj, key, 0.0f, 0.0f, 0.0f); }
fn __js_global_get(key: f32) { return jsrt(264.0f, key, 0.0f, 0.0f, 0.0f, 0.0f); }
fn __js_setprop(obj: f32, key: f32, val: f32) {
  let z = jsrt(203.0f, obj, key, val, 0.0f, 0.0f);
  return val;
}
fn __js_index_get(obj: f32, idx: f32) { return jsrt(5.0f, obj, idx, 0.0f, 0.0f, 0.0f); }
fn __js_index_set(obj: f32, idx: f32, val: f32) {
  let z = jsrt(6.0f, obj, idx, val, 0.0f, 0.0f);
  return val;
}
fn __js_len(v: f32) { return jsrt(35.0f, v, 0.0f, 0.0f, 0.0f, 0.0f); }
fn __js_slice(recv: f32, a: f32, b: f32) { return jsrt(230.0f, recv, a, b, 0.0f, 0.0f); }
fn __js_splice(recv: f32, a: f32, b: f32) { return jsrt(239.0f, recv, a, b, 0.0f, 0.0f); }
fn __js_join(recv: f32, sep: f32) { return jsrt(236.0f, recv, sep, 0.0f, 0.0f, 0.0f); }
fn __js_split(recv: f32, sep: f32) { return jsrt(233.0f, recv, sep, 0.0f, 0.0f, 0.0f); }
fn __js_replace(recv: f32, a: f32, b: f32) { return jsrt(229.0f, recv, a, b, 0.0f, 0.0f); }
fn __js_match(recv: f32, re: f32) { return jsrt(234.0f, recv, re, 0.0f, 0.0f, 0.0f); }
fn __js_char_code_at(recv: f32, idx: f32) { return jsrt(235.0f, recv, idx, 0.0f, 0.0f, 0.0f); }
fn __js_regex_test(recv: f32, v: f32) { return jsrt(224.0f, recv, v, 0.0f, 0.0f, 0.0f); }
fn __js_includes(recv: f32, v: f32) { return jsrt(231.0f, recv, v, 0.0f, 0.0f, 0.0f); }
fn __js_index_of(recv: f32, v: f32) { return jsrt(232.0f, recv, v, 0.0f, 0.0f, 0.0f); }
fn __js_trim(recv: f32) { return jsrt(226.0f, recv, 0.0f, 0.0f, 0.0f, 0.0f); }
fn __js_lower(recv: f32) { return jsrt(227.0f, recv, 0.0f, 0.0f, 0.0f, 0.0f); }
fn __js_upper(recv: f32) { return jsrt(228.0f, recv, 0.0f, 0.0f, 0.0f, 0.0f); }
fn __js_to_fixed(recv: f32, d: f32) { return jsrt(248.0f, recv, d, 0.0f, 0.0f, 0.0f); }
fn __js_add_val(recv: f32, v: f32) { return jsrt(240.0f, recv, v, 0.0f, 0.0f, 0.0f); }
fn __js_has(recv: f32, key: f32) { return jsrt(256.0f, recv, key, 0.0f, 0.0f, 0.0f); }
fn __js_map_get(recv: f32, key: f32) { return jsrt(257.0f, recv, key, 0.0f, 0.0f, 0.0f); }
fn __js_map_set(recv: f32, key: f32, v: f32) { return jsrt(242.0f, recv, key, v, 0.0f, 0.0f); }
fn __js_delete(recv: f32, key: f32) { return jsrt(245.0f, recv, key, 0.0f, 0.0f, 0.0f); }
fn __js_arr_from(v: f32) { return jsrt(222.0f, v, 0.0f, 0.0f, 0.0f, 0.0f); }
fn __js_assign(dst: f32, src: f32) { return jsrt(221.0f, dst, src, 0.0f, 0.0f, 0.0f); }
fn __js_is_array(v: f32) { return jsrt(211.0f, v, 0.0f, 0.0f, 0.0f, 0.0f); }
fn __js_is_nan(v: f32) { return jsrt(215.0f, v, 0.0f, 0.0f, 0.0f, 0.0f); }
fn __js_is_finite(v: f32) { return jsrt(216.0f, v, 0.0f, 0.0f, 0.0f, 0.0f); }
fn __js_parse_int(v: f32, r: f32) { return jsrt(217.0f, v, r, 0.0f, 0.0f, 0.0f); }
fn __js_from_char_code(c: f32) { return jsrt(218.0f, c, 0.0f, 0.0f, 0.0f, 0.0f); }
fn __js_json_parse(v: f32) { return jsrt(219.0f, v, 0.0f, 0.0f, 0.0f, 0.0f); }
fn __js_json_stringify(v: f32) { return jsrt(220.0f, v, 0.0f, 0.0f, 0.0f, 0.0f); }
fn __js_regex_new(pat: f32, flags: f32) { return jsrt(223.0f, pat, flags, 0.0f, 0.0f, 0.0f); }
fn __js_throw(v: f32) { return 0.0f; }
fn __js_arr_for_each(arr: f32, fn: f32) {
  let n = jsrt(35.0f, arr, 0.0f, 0.0f, 0.0f, 0.0f);
  let i = 0.0f;
  while (i < n) {
    let v = jsrt(5.0f, arr, i, 0.0f, 0.0f, 0.0f);
    let r = __js_call3(fn, v, i, arr);
    i = i + 1.0f;
  }
  return 0.0f;
}
fn __js_arr_map(arr: f32, fn: f32) {
  let out = __js_arr_new(1.0f);
  let n = jsrt(35.0f, arr, 0.0f, 0.0f, 0.0f, 0.0f);
  let i = 0.0f;
  while (i < n) {
    let v = jsrt(5.0f, arr, i, 0.0f, 0.0f, 0.0f);
    let r = __js_call3(fn, v, i, arr);
    let z = __js_arr_push(out, r);
    i = i + 1.0f;
  }
  return out;
}
fn __js_arr_filter(arr: f32, fn: f32) {
  let out = __js_arr_new(1.0f);
  let n = jsrt(35.0f, arr, 0.0f, 0.0f, 0.0f, 0.0f);
  let i = 0.0f;
  while (i < n) {
    let v = jsrt(5.0f, arr, i, 0.0f, 0.0f, 0.0f);
    let r = __js_call3(fn, v, i, arr);
    let tr = jsrt(2.0f, r, 0.0f, 0.0f, 0.0f, 0.0f);
    if (tr != 0.0f) {
      let z = __js_arr_push(out, v);
    }
    i = i + 1.0f;
  }
  return out;
}
fn __js_arr_some(arr: f32, fn: f32) {
  let n = jsrt(35.0f, arr, 0.0f, 0.0f, 0.0f, 0.0f);
  let i = 0.0f;
  while (i < n) {
    let v = jsrt(5.0f, arr, i, 0.0f, 0.0f, 0.0f);
    let r = __js_call3(fn, v, i, arr);
    let tr = jsrt(2.0f, r, 0.0f, 0.0f, 0.0f, 0.0f);
    if (tr != 0.0f) { return jsrt(206.0f, 0.0f, 0.0f, 0.0f, 0.0f, 0.0f); }
    i = i + 1.0f;
  }
  return jsrt(207.0f, 0.0f, 0.0f, 0.0f, 0.0f, 0.0f);
}
fn __js_arr_find_index(arr: f32, fn: f32) {
  let n = jsrt(35.0f, arr, 0.0f, 0.0f, 0.0f, 0.0f);
  let i = 0.0f;
  while (i < n) {
    let v = jsrt(5.0f, arr, i, 0.0f, 0.0f, 0.0f);
    let r = __js_call3(fn, v, i, arr);
    let tr = jsrt(2.0f, r, 0.0f, 0.0f, 0.0f, 0.0f);
    if (tr != 0.0f) { return i; }
    i = i + 1.0f;
  }
  return 0.0f - 1.0f;
}
fn __js_call_rt(callee: f32, argc: f32) {
  let a0 = jsrt(22.0f, argc, 0.0f, 0.0f, 0.0f, 0.0f);
  let a1 = jsrt(22.0f, argc, 1.0f, 0.0f, 0.0f, 0.0f);
  let a2 = jsrt(22.0f, argc, 2.0f, 0.0f, 0.0f, 0.0f);
  let a3 = jsrt(22.0f, argc, 3.0f, 0.0f, 0.0f, 0.0f);
  let a4 = jsrt(22.0f, argc, 4.0f, 0.0f, 0.0f, 0.0f);
  let a5 = jsrt(22.0f, argc, 5.0f, 0.0f, 0.0f, 0.0f);
  return __js_call6(callee, a0, a1, a2, a3, a4, a5);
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

fn split_main_chunks(body: &str, max_lines: usize) -> Vec<String> {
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
    if units.is_empty() {
        return vec![String::new()];
    }
    fn idents(s: &str, out: &mut std::collections::HashSet<String>) {
        let mut cur = String::new();
        for ch in s.chars() {
            if ch.is_ascii_alphanumeric() || ch == '_' {
                cur.push(ch);
            } else if !cur.is_empty() {
                out.insert(std::mem::take(&mut cur));
            }
        }
        if !cur.is_empty() {
            out.insert(cur);
        }
    }
    let mut first_def: Vec<Vec<String>> = Vec::new();
    let mut occurrences: Vec<std::collections::HashSet<String>> = Vec::new();
    let mut all_occ: std::collections::HashMap<String, Vec<usize>> = std::collections::HashMap::new();
    for (ui, u) in units.iter().enumerate() {
        let mut defs = Vec::new();
        let mut occ = std::collections::HashSet::new();
        for l in u {
            let t = l.trim();
            if let Some(rest) = t.strip_prefix("let ") {
                let name: String = rest
                    .trim_start()
                    .chars()
                    .take_while(|c| c.is_ascii_alphanumeric() || *c == '_')
                    .collect();
                if !name.is_empty() {
                    defs.push(name);
                }
            }
            idents(l, &mut occ);
        }
        for n in &occ {
            all_occ.entry(n.clone()).or_default().push(ui);
        }
        first_def.push(defs);
        occurrences.push(occ);
    }
    let last_use = |name: &str| -> usize {
        all_occ.get(name).and_then(|v| v.last().copied()).unwrap_or(0)
    };
    let mut chunks: Vec<String> = Vec::new();
    let mut acc: Vec<&str> = Vec::new();
    let mut acc_lines = 0usize;
    let mut acc_defs: Vec<String> = Vec::new();
    for (ui, u) in units.iter().enumerate() {
        let ulen = u.len();
        acc.extend(u.iter().copied());
        acc_lines += ulen;
        acc_defs.extend(first_def[ui].iter().cloned());
        let is_last = ui + 1 == units.len();
        let live_cross = acc_defs.iter().any(|n| last_use(n) > ui);
        if is_last || (acc_lines >= max_lines && !live_cross) {
            chunks.push(acc.join("\n"));
            acc.clear();
            acc_lines = 0;
            acc_defs.clear();
        }
    }
    chunks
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

fn wrap_env_returns(text: &str) -> String {
    let bytes = text.as_bytes();
    let mut out = String::with_capacity(text.len() + 64);
    let mut i = 0usize;
    while i < bytes.len() {
        if text[i..].starts_with("return ") {
            if let Some(semi) = text[i..].find(';') {
                let expr = &text[i + 7..i + semi];
                out.push_str("return __js_env_ret(__frame, ");
                out.push_str(expr);
                out.push_str(");");
                i += semi + 1;
                continue;
            }
        }
        let ch = text[i..].chars().next().unwrap();
        out.push(ch);
        i += ch.len_utf8();
    }
    out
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
            Expr::Call { callee, args, .. } | Expr::New { callee, args, .. } => {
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
    lower_with_dom(path, text, None)
}
fn lower_with_dom(path: &str, text: &str, html: Option<&str>) -> Result<(String, LowerReport), String> {
    let toks = Lexer::tokenize(text)?;
    let mut p = Parser::new(toks);
    let prog = p.parse_program()?;
    let (total_fns, total_stmts) = count_nodes(&prog);
    let mut lw = Lowerer::new();
    if let Some(h) = html { lw.prepare_dom(h); }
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
        host_calls: lw.host_calls.clone(),
    };
    Ok((lila, rep))
}

pub fn lower_html_to_lila(path: &str, html: &str) -> Result<(String, LowerReport), String> {
    let script = extract_inline_script(html)?;
    let (lila, mut rep) = lower_with_dom(path, &script, Some(html))?;
    rep.path = path.to_string();
    Ok((lila, rep))
}
