//! front/host_parse.rs — the deterministic-subset host adapters.
//!
//! THE ADAPTER SHAPE (one thin pass per language, docs/FRONTENDS.md):
//! each adapter validates the deterministic subset of its native syntax
//! and emits LilaFrontIr with original source spans attached to every
//! node. In production the native parsers (oxc for TypeScript, Roslyn for
//! C#) replace this hand-written recursive-descent core — the FOUR MAPPING
//! LAWS and the IR emission are IDENTICAL either way, because the laws
//! live in the shared tables (math_map.rs, the dialect flags below), not
//! in the parser.
//!
//! THE 4 UNIVERSAL MAPPING LAWS (how any language fits LILA):
//!
//!  LAW 1  State & Entities   struct/interface of scalar fields -> EntityDecl
//!         + FieldDecl (globally disambiguated). Reference types (class,
//!         string, object, closures) are REJECTED with a guided error.
//!  LAW 2  Numbers            fixed/fp/number/float -> Q24.8; double -> f64;
//!         byte..ushort -> u8..u16; long -> i64. int/uint are REJECTED
//!         (the engine's narrow ints cap at 16 bits — guidance suggests
//!         s16/u16 or i64/u64). Host Math.* maps onto deterministic
//!         intrinsics; wall-clock / RNG / I/O APIs are BLOCKED at compile
//!         time.
//!  LAW 3  Collections        FixedArray<T,N> -> arr, Pool<T,N> -> pool,
//!         RingQueue<T,N> -> queue, LilaStack<T,N> -> stack. new List<T>(),
//!         dynamic push, malloc/new are REJECTED.
//!  LAW 4  Systems & Loops    Update(ref T)/Update() -> UpdateEnt/Update0,
//!         Draw(in T)/Draw() -> DrawEnt/Draw0, Init() -> Init. Draw* purity
//!         (no state writes) is enforced.

use crate::front::host_lex::{HostLexer, LexTok, Tok};
use crate::front::ir::*;
use crate::front::math_map;

// ============================================================================
// config values (TS object literals + C# attribute arguments, one shape)
// ============================================================================

#[derive(Debug, Clone)]
pub enum Val {
    Str(String),
    Int(String),
    Float(String),
    Bool(bool),
    Ident(String),
    Arr(Vec<Val>),
    Obj(Vec<(String, Val)>),
}

impl Val {
    fn as_str(&self) -> Option<&str> {
        match self {
            Val::Str(s) => Some(s),
            _ => None,
        }
    }
    fn as_i64(&self) -> Option<i64> {
        match self {
            Val::Int(t) => parse_int_text(t),
            _ => None,
        }
    }
    fn as_f64(&self) -> Option<f64> {
        match self {
            Val::Float(t) => t.parse().ok(),
            Val::Int(t) => parse_int_text(t).map(|i| i as f64),
            _ => None,
        }
    }
    fn as_arr(&self) -> Option<&[Val]> {
        match self {
            Val::Arr(v) => Some(v),
            _ => None,
        }
    }
}

/// The LILA width a module-level literal implies. Whole numbers become
/// 16-bit integers (the engine's narrow-int cap, sign picks u16/s16);
/// anything with a decimal point becomes Q24.8 fixed.
/// THE NUMBER RULE at literals: a TS decimal `number` is f32; a whole
/// number is the int width; C# keeps the fixed mapping.
fn number_literal_ty(lang: HostLang, l: &Lit) -> FieldTy {
    match (lang, l.kind) {
        (HostLang::TypeScript, LitKind::Fix) => crate::front::laws::number_type(lang, crate::front::laws::NumberRole::Value),
        (HostLang::TypeScript, LitKind::Int) => {
            let role = if l.text.trim_start().starts_with('-') {
                crate::front::laws::NumberRole::SignedCount
            } else {
                crate::front::laws::NumberRole::WholeCount
            };
            crate::front::laws::number_type(lang, role)
        }
        _ => lit_field_ty(l),
    }
}

fn lit_field_ty(l: &Lit) -> FieldTy {
    match l.kind {
        LitKind::Fix => FieldTy::Fixed,
        LitKind::F32 => FieldTy::F32,
        LitKind::Bool => FieldTy::Bool,
        LitKind::Int => {
            if l.text.trim_start().starts_with('-') {
                FieldTy::S(16)
            } else {
                FieldTy::U(16)
            }
        }
    }
}

fn parse_int_text(t: &str) -> Option<i64> {
    if let Some(hex) = t.strip_prefix("0x").or_else(|| t.strip_prefix("0X")) {
        i64::from_str_radix(hex, 16).ok()
    } else {
        t.parse().ok()
    }
}

/// Type resolution outcome (the LAW 2 vocabulary + collections + rejects).
enum TypeSpec {
    Ty(FieldTy),
    /// an identifier that names an entity/pool (params only)
    EntityRef(String),
    FixedArray(FieldTy, u32),
    /// a channel-typed global field (C# `RingQueue<u8, 64> q;`)
    Chan { cap: u32, is_queue: bool },
}

/// One method of a `class` — lowered to a flat helper fn.
struct ClassMethod {
    name: String,
    params: Vec<ParamIr>,
    body: Vec<FStmt>,
    span: Span,
}

/// A constructor — only `this.field = param;` lines are meaningful for a
/// compile-time instance.
struct ClassCtor {
    params: Vec<String>,
    body: Vec<FStmt>,
    span: Span,
}

struct ClassDecl {
    name: String,
    fields: Vec<FieldIr>,
    ctor: Option<ClassCtor>,
    methods: Vec<ClassMethod>,
    span: Span,
}

/// `const p = new Player(48, 32);` — one flat instance at module level:
/// its fields become globals (`p_x`) and its methods become helpers
/// (`p_move`). LILA cannot name a spawned row, so a module instance is
/// the faithful mapping for "one object the game talks to".
struct Singleton {
    var: String,
    class: String,
    args: Vec<FExpr>,
    span: Span,
}

fn call(sp: Span, name: &str, args: Vec<FExpr>) -> FExpr {
    FExpr { span: sp, kind: FExprKind::Call { name: name.to_string(), args } }
}

// ----------------------------------------------------------------------------
// class resolution: `this` / `instance.field` / `instance.method()` become
// flat globals and flat helper calls (LAW 1's target shape)
// ----------------------------------------------------------------------------

type InstMap = std::collections::HashMap<String, String>;
/// local/parameter name -> the entity type it carries (`e: Orb`, `for (b: Bullet)`)
type EntityVars = std::collections::HashMap<String, String>;
/// object-literal record name -> its field names
pub type Records = std::collections::HashMap<String, Vec<String>>;

fn resolve_stmts(
    stmts: &mut [FStmt],
    this_var: Option<&str>,
    inst: &InstMap,
    classes: &[ClassDecl],
    records: &Records,
    vars: &mut EntityVars,
    diags: &mut Vec<FrontDiag>,
) {
    for s in stmts {
        resolve_stmt(s, this_var, inst, classes, records, vars, diags);
    }
}

fn resolve_stmt(
    s: &mut FStmt,
    this_var: Option<&str>,
    inst: &InstMap,
    classes: &[ClassDecl],
    records: &Records,
    vars: &mut EntityVars,
    diags: &mut Vec<FrontDiag>,
) {
    match &mut s.kind {
        FStmtKind::Let { expr, .. } => {
            resolve_expr(expr, this_var, inst, classes, records, vars, diags)
        }
        FStmtKind::Assign { target, expr, .. } => {
            resolve_expr(target, this_var, inst, classes, records, vars, diags);
            resolve_expr(expr, this_var, inst, classes, records, vars, diags);
        }
        FStmtKind::If { cond, then, els } => {
            resolve_expr(cond, this_var, inst, classes, records, vars, diags);
            resolve_stmts(then, this_var, inst, classes, records, vars, diags);
            resolve_stmts(els, this_var, inst, classes, records, vars, diags);
        }
        FStmtKind::While { cond, body } => {
            resolve_expr(cond, this_var, inst, classes, records, vars, diags);
            resolve_stmts(body, this_var, inst, classes, records, vars, diags);
        }
        FStmtKind::ForEnt { var, ty, body } => {
            let mut inner = vars.clone();
            inner.insert(var.clone(), ty.clone());
            resolve_stmts(body, this_var, inst, classes, records, &mut inner, diags);
        }
        FStmtKind::ForNum { from, to, body, .. } => {
            resolve_expr(from, this_var, inst, classes, records, vars, diags);
            resolve_expr(to, this_var, inst, classes, records, vars, diags);
            resolve_stmts(body, this_var, inst, classes, records, vars, diags);
        }
        FStmtKind::Return(Some(e)) | FStmtKind::Kill(e) | FStmtKind::PoolRemove(e) => {
            resolve_expr(e, this_var, inst, classes, records, vars, diags)
        }
        FStmtKind::Spawn { fields, .. } | FStmtKind::PoolPush { fields, .. } => {
            for (_, e) in fields.iter_mut() {
                resolve_expr(e, this_var, inst, classes, records, vars, diags);
            }
        }
        FStmtKind::DrawQ { args, .. }
        | FStmtKind::DrawText { args, .. }
        | FStmtKind::Cam3(args) => {
            for e in args.iter_mut() {
                resolve_expr(e, this_var, inst, classes, records, vars, diags);
            }
        }
        FStmtKind::DrawNum { value, args } => {
            resolve_expr(value, this_var, inst, classes, records, vars, diags);
            for e in args.iter_mut() {
                resolve_expr(e, this_var, inst, classes, records, vars, diags);
            }
        }
        FStmtKind::QPush { val, .. } | FStmtKind::SPush { val, .. } => {
            resolve_expr(val, this_var, inst, classes, records, vars, diags)
        }
        FStmtKind::CallStmt { name, args } => {
            for e in args.iter_mut() {
                resolve_expr(e, this_var, inst, classes, records, vars, diags);
            }
            let sp = s.span;
            resolve_call_name(name, args, sp, this_var, inst, classes, vars, diags);
        }
        _ => {}
    }
}

/// `__m:<recv>.<method>` -> a flat helper.
///
/// * a module instance (`const p = new C();`) owns helpers named `<var>_<m>`;
/// * an entity value (`e: C`, `for (b: Bullet)`) calls `<C>_<m>(e, ...)` —
///   the receiver becomes the first argument, because LILA helpers can take
///   an entity parameter.
fn resolve_call_name(
    name: &mut String,
    args: &mut Vec<FExpr>,
    sp: Span,
    this_var: Option<&str>,
    inst: &InstMap,
    classes: &[ClassDecl],
    vars: &EntityVars,
    diags: &mut Vec<FrontDiag>,
) {
    let rest = match name.strip_prefix("__m:") {
        Some(r) => r.to_string(),
        None => return,
    };
    let (recv_raw, meth) = match rest.split_once('.') {
        Some((a, b)) => (a.to_string(), b.to_string()),
        None => (rest.clone(), String::new()),
    };
    let recv = if recv_raw == "__this" {
        this_var.map(|s| s.to_string()).unwrap_or(recv_raw)
    } else {
        recv_raw
    };
    // a module-level instance
    if let Some(cn) = inst.get(&recv) {
        match classes.iter().find(|c| &c.name == cn) {
            Some(cd) => {
                if cd.methods.iter().any(|m| m.name == meth) {
                    *name = format!("{}_{}", recv, meth);
                } else {
                    diags.push(FrontDiag {
                        span: sp,
                        code: DiagCode::FrontSyntax,
                        msg: format!("`{}.{}()` — class `{}` has no method `{}`", recv, meth, cd.name, meth),
                        hint: "declare the method on the class, or call a free function".into(),
                    });
                }
            }
            None => {}
        }
        return;
    }
    // an entity value: the entity-typed helper takes the row first
    if let Some(cn) = vars.get(&recv) {
        if let Some(cd) = classes.iter().find(|c| &c.name == cn) {
            if cd.methods.iter().any(|m| m.name == meth) {
                *name = format!("{}_{}", cd.name, meth);
                args.insert(
                    0,
                    FExpr { span: sp, kind: FExprKind::Ident(recv.clone()) },
                );
                return;
            }
        }
    }
    diags.push(FrontDiag {
        span: sp,
        code: DiagCode::Law1State,
        msg: format!("`{}.{}()` — no method `{}` is reachable on `{}`", recv, meth, meth, recv),
        hint: "LILA has no objects: declare the instance at module level (`const p = new Player();`) so its methods become flat helpers, call a method on an entity-typed value (`e: Type`, `for (b: Type)`), or call a free function / Lila.*".into(),
    });
    // mark it resolved so a later pass does not report the same call twice
    *name = "__badcall".into();
}

fn resolve_expr(
    e: &mut FExpr,
    this_var: Option<&str>,
    inst: &InstMap,
    classes: &[ClassDecl],
    records: &Records,
    vars: &mut EntityVars,
    diags: &mut Vec<FrontDiag>,
) {
    // children first
    match &mut e.kind {
        FExprKind::Field { base, .. } => {
            resolve_expr(base, this_var, inst, classes, records, vars, diags)
        }
        FExprKind::Index { base, idx } => {
            resolve_expr(base, this_var, inst, classes, records, vars, diags);
            resolve_expr(idx, this_var, inst, classes, records, vars, diags);
        }
        FExprKind::Unary { expr, .. } => {
            resolve_expr(expr, this_var, inst, classes, records, vars, diags)
        }
        FExprKind::Binary { lhs, rhs, .. } => {
            resolve_expr(lhs, this_var, inst, classes, records, vars, diags);
            resolve_expr(rhs, this_var, inst, classes, records, vars, diags);
        }
        FExprKind::Ternary { cond, then, els } => {
            resolve_expr(cond, this_var, inst, classes, records, vars, diags);
            resolve_expr(then, this_var, inst, classes, records, vars, diags);
            resolve_expr(els, this_var, inst, classes, records, vars, diags);
        }
        FExprKind::Call { args, .. } => {
            for a in args.iter_mut() {
                resolve_expr(a, this_var, inst, classes, records, vars, diags);
            }
        }
        _ => {}
    }
    // `this` inside a method body -> the instance variable / entity param
    if matches!(&e.kind, FExprKind::Ident(n) if n == "__this") {
        match this_var {
            Some(v) => e.kind = FExprKind::Ident(v.to_string()),
            None => {
                diags.push(FrontDiag {
                    span: e.span,
                    code: DiagCode::Law1State,
                    msg: "`this` outside a method body — there is no receiver".into(),
                    hint: "name the instance: `player.x`, where `const player = new Player();` lives at module level".into(),
                });
                e.kind = FExprKind::Ident("__badthis".into());
            }
        }
    }
    // `instance.method(...)` -> the flat helper
    if let FExprKind::Call { name, args } = &mut e.kind {
        let sp = e.span;
        resolve_call_name(name, args, sp, this_var, inst, classes, vars, diags);
    }
    // `instance.field` / `record.field` -> the flat global
    let mut flat: Option<FExprKind> = None;
    if let FExprKind::Field { base, name } = &e.kind {
        if let FExprKind::Ident(v) = &base.kind {
            if let Some(cn) = inst.get(v) {
                let has = classes
                    .iter()
                    .find(|c| &c.name == cn)
                    .map(|c| c.fields.iter().any(|f| f.display == *name))
                    .unwrap_or(false);
                if has {
                    flat = Some(FExprKind::Ident(format!("{}_{}", v, name)));
                }
            } else if let Some(fields) = records.get(v) {
                if fields.iter().any(|f| f == name) {
                    flat = Some(FExprKind::Ident(format!("{}_{}", v, name)));
                } else {
                    diags.push(FrontDiag {
                        span: e.span,
                        code: DiagCode::FrontSyntax,
                        msg: format!("`{}` has no field `{}`", v, name),
                        hint: format!(
                            "the object literal `{}` declares: {}",
                            v,
                            fields.join(", ")
                        ),
                    });
                }
            }
        }
    }
    if let Some(k) = flat {
        e.kind = k;
    }
}

/// The LILA intrinsics an arrow body may name without capturing anything.
const FRONT_BUILTINS: &[&str] = &[
    "sin", "cos", "abs", "min", "max", "floor", "ceil", "round", "ang", "int", "fixed",
    "f32", "f64", "fsqrt", "fabs", "key", "count", "rand", "anim", "dist", "atan2", "rad", "cam_x",
    "cam_y", "saved", "savedf", "sign", "smoothstep", "sat", "alen", "proj3", "projx", "projy",
    "projok", "clamp", "lerp", "powi", "remap",
];

// ============================================================================
// the parser
// ============================================================================

struct P {
    lang: HostLang,
    path: String,
    toks: Vec<LexTok>,
    pos: usize,
    /// pending C# attributes (`[LilaPool(...)]`), applied to the next struct
    pending_pool: Option<(u32, Span)>,
    /// TS `Lila.pool(Trail, N)` refs, resolved at finalize
    pool_refs: Vec<(String, u32, Span)>,
    /// module-level fixed arrays: name -> (cell type, capacity). `push`,
    /// `.length` and the generated `<name>_n` counter read this.
    arrays: std::collections::HashMap<String, (FieldTy, u32)>,
    /// array literals at module level, filled into the synthesized init()
    array_inits: Vec<FStmt>,
    /// extra statements a single host statement expands into (an array or
    /// record literal declared INSIDE a function fills its cells here)
    pending: Vec<FStmt>,
    /// object literals used as records: name -> field names. `p.x` reads
    /// and writes the flat global `p_x`.
    records: std::collections::HashMap<String, Vec<String>>,
    /// names declared by an array literal INSIDE a function — the cells are
    /// cart state, so a nested call would share them (a warning, not an error)
    local_arrays: std::collections::HashSet<String>,
    /// non-fatal notes (see `warn`)
    warns: Vec<FrontDiag>,
    /// unique index for the desugared `for (const x of arr)` counters
    loop_id: u32,
    /// `new X(...)` in a module-level declaration: a flat singleton
    singletons: Vec<Singleton>,
    /// class declarations (fields + constructor + methods)
    classes: Vec<ClassDecl>,
    /// C# static class names and their member names: `G.xs` in the host
    /// source addresses the flat global `xs` (the subset is one flat scope).
    static_classes: std::collections::HashSet<String>,
    static_members: std::collections::HashSet<String>,
    /// true while parsing a module-level `const` initializer
    in_module_var: bool,

    game: Option<GameSpec>,
    globals: Vec<FieldIr>,
    entities: Vec<EntityIr>,
    chans: Vec<ChanIr>,
    fns: Vec<FnIr>,
    rs: RenderWorldSpec,
    viol: Vec<FrontDiag>,
    /// Slice 4: liblila_dom_webgl lowered shader node programs
    dom_used: bool,
    /// Slice 5: liblila_dom Canvas2D/Audio/Input hidden __dom_aux array
    dom_aux_used: bool,
    dom_prog_words: Vec<f32>,
    dom_reg: crate::opt::glsl::SlotRegistry,
}

pub fn parse_host(lang: HostLang, path: &str, text: &str) -> Result<LilaFrontIr, String> {
    // TOTAL: a malformed token stream is a diagnostic with a fix, never a panic
    let toks = HostLexer::tokenize(text).map_err(|e| {
        if lang == HostLang::CSharp {
            let rest = e.strip_prefix("line ").unwrap_or(&e);
            format!(
                "error[E_CS_SYNTAX]: {}:{}: host C# lexer error — the adapter reports malformed input, it never crashes",
                path, rest
            )
        } else {
            format!(
                "error[front/syntax]: {}\n  --> {}\n   note: check the syntax at that position — the adapter reports lexer errors, it never crashes",
                e, path
            )
        }
    })?;
    let mut p = P {
        lang,
        path: path.to_string(),
        toks,
        pos: 0,
        pending_pool: None,
        pool_refs: Vec::new(),
        arrays: std::collections::HashMap::new(),
        array_inits: Vec::new(),
        pending: Vec::new(),
        records: std::collections::HashMap::new(),
        local_arrays: std::collections::HashSet::new(),
        warns: Vec::new(),
        loop_id: 0,
        singletons: Vec::new(),
        classes: Vec::new(),
        static_classes: std::collections::HashSet::new(),
        static_members: std::collections::HashSet::new(),
        in_module_var: false,
        game: None,
        globals: Vec::new(),
        entities: Vec::new(),
        chans: Vec::new(),
        fns: Vec::new(),
        rs: RenderWorldSpec::default(),
        viol: Vec::new(),
        dom_used: false,
        dom_aux_used: false,
        dom_prog_words: Vec::new(),
        dom_reg: crate::opt::glsl::SlotRegistry::new(),
    };
    p.parse_top()?;
    p.inject_dom_arrays();
    p.finalize_pools();
    p.finalize_arrays();
    p.finalize_classes()?;
    // calls first: the field reads of a destructured call must exist before
    // finalize_records mangles `p.x` into the flat global `p_x`
    p.finalize_calls();
    p.finalize_records();
    p.warn_local_array_recursion();

    let files = vec![HostFile { path: path.to_string(), text: text.to_string() }];
    if !p.viol.is_empty() {
        return Err(render_diags(&files, &p.viol));
    }
    let render_spec = if p.rs.world.is_some()
        || !p.rs.layers.is_empty()
        || p.rs.lighting.is_some()
        || p.rs.style.is_some()
        || p.rs.render.is_some()
        || !p.rs.keys.is_empty()
    {
        Some(p.rs)
    } else {
        None
    };
    Ok(LilaFrontIr {
        f32_helpers: Vec::new(),
        lang: Some(lang),
        files,
        game: p.game,
        globals: p.globals,
        entities: p.entities,
        chans: p.chans,
        fns: p.fns,
        render_spec,
        warns: p.warns,
    })
}

impl P {
    // ---------------- token plumbing ----------------

    fn sp(&self) -> Span {
        match self.toks.get(self.pos) {
            Some(t) => Span { file: 0, line: t.line, col: t.col },
            None => Span::default(),
        }
    }

    fn at_request_animation_frame_call(&self) -> bool {
        matches!(self.toks.get(self.pos + 1).map(|t| &t.tok), Some(Tok::Punct(p)) if *p == "(")
    }

    fn peek(&self) -> &Tok {
        &self.toks[self.pos.min(self.toks.len() - 1)].tok
    }

    fn bump(&mut self) -> Tok {
        let t = self.toks[self.pos.min(self.toks.len() - 1)].tok.clone();
        if self.pos < self.toks.len() - 1 {
            self.pos += 1;
        }
        t
    }

    fn at_punct(&self, p: &str) -> bool {
        matches!(self.peek(), Tok::Punct(q) if *q == p)
    }

    fn eat_punct(&mut self, p: &str) -> bool {
        if self.at_punct(p) {
            self.bump();
            true
        } else {
            false
        }
    }

    fn expect_punct(&mut self, p: &str) -> Result<(), String> {
        if self.eat_punct(p) {
            Ok(())
        } else {
            Err(self.hard(&format!("expected '{}', found {:?}", p, self.peek())))
        }
    }

    fn at_kw(&self, k: &str) -> bool {
        matches!(self.peek(), Tok::Ident(s) if s == k)
    }

    fn eat_kw(&mut self, k: &str) -> bool {
        if self.at_kw(k) {
            self.bump();
            true
        } else {
            false
        }
    }

    fn eat_any_kw(&mut self, ks: &[&str]) -> bool {
        ks.iter().any(|k| self.eat_kw(k))
    }

    fn ident(&mut self) -> Option<String> {
        if let Tok::Ident(s) = self.peek().clone() {
            self.bump();
            Some(s)
        } else {
            None
        }
    }

    fn expect_ident(&mut self) -> Result<String, String> {
        self.ident().ok_or_else(|| self.hard(&format!("expected identifier, found {:?}", self.peek())))
    }

    fn hard(&self, msg: &str) -> String {
        let sp = self.sp();
        if self.lang == HostLang::CSharp {
            format!("error[E_CS_SYNTAX]: {}:{}:{}: {}", self.path, sp.line, sp.col, msg)
        } else {
            format!("syntax error at {}:{}: {}", sp.line, sp.col, msg)
        }
    }

    fn cs_error(&self, sp: Span, code: &str, msg: &str, hint: &str) -> String {
        format!(
            "error[{}]: {}:{}:{}: {}\n  --> {}:{}:{}\n   note: {}",
            code, self.path, sp.line, sp.col, msg, self.path, sp.line, sp.col, hint
        )
    }

    fn vi(&mut self, span: Span, code: DiagCode, msg: &str, hint: &str) {
        self.viol.push(FrontDiag { span, code, msg: msg.to_string(), hint: hint.to_string() });
    }

    /// skip forward until the statement terminator (recovery after a
    /// violation, so one report carries every law breach in the file)
    fn skip_stmt(&mut self) {
        let mut depth = 0usize;
        loop {
            match self.peek() {
                Tok::Eof => return,
                Tok::Punct(";") if depth == 0 => {
                    self.bump();
                    return;
                }
                Tok::Punct("{") => {
                    depth += 1;
                    self.bump();
                }
                Tok::Punct("}") => {
                    if depth == 0 {
                        return;
                    }
                    depth -= 1;
                    self.bump();
                    if depth == 0 {
                        return;
                    }
                }
                _ => {
                    self.bump();
                }
            }
        }
    }

    /// Skip a balanced `{ ... }` block (recovery for rejected decls).
    fn skip_braces(&mut self) {
        if !self.eat_punct("{") {
            self.skip_stmt();
            return;
        }
        let mut depth = 1usize;
        while depth > 0 {
            match self.peek() {
                Tok::Eof => return,
                Tok::Punct("{") => {
                    depth += 1;
                    self.bump();
                }
                Tok::Punct("}") => {
                    depth -= 1;
                    self.bump();
                }
                _ => {
                    self.bump();
                }
            }
        }
    }

    fn skip_generics(&mut self) {
        if self.eat_punct("<") {
            let mut depth = 1;
            while depth > 0 {
                match self.peek() {
                    Tok::Eof => return,
                    Tok::Punct("<") => {
                        depth += 1;
                        self.bump();
                    }
                    Tok::Punct(">") => {
                        depth -= 1;
                        self.bump();
                    }
                    _ => {
                        self.bump();
                    }
                }
            }
        }
    }

    // ---------------- top level ----------------

    fn parse_top(&mut self) -> Result<(), String> {
        loop {
            match self.peek().clone() {
                Tok::Eof => return Ok(()),
                Tok::Punct(";") => {
                    self.bump();
                }
                // C# / TS header noise we skip silently (an import clause
                // has `{ ... } from "...";`, so consume through its `;`)
                Tok::Ident(k) if k == "import" => {
                    while !matches!(self.peek(), Tok::Eof) {
                        let done = self.at_punct(";");
                        self.bump();
                        if done {
                            break;
                        }
                    }
                }
                Tok::Ident(k) if k == "using" => {
                    self.skip_stmt();
                }
                Tok::Ident(k) if k == "export" => {
                    self.bump(); // `export function ...` — the export is host-only
                }
                Tok::Ident(k) if k == "namespace" && self.lang == HostLang::CSharp => {
                    // a C# namespace wrapper is transparent — parse inside
                    while !self.at_punct("{") && !matches!(self.peek(), Tok::Eof) {
                        self.bump();
                    }
                    self.skip_braces();
                }
                Tok::Ident(k) if k == "namespace" || k == "module" => {
                    let sp = self.sp();
                    self.vi(
                        sp,
                        DiagCode::FrontSyntax,
                        "TS `namespace`/`module` blocks are not in the deterministic subset",
                        "one flat module per file — qualify names in the identifiers themselves",
                    );
                    self.skip_braces();
                }
                Tok::Ident(k) if k == "class" && self.lang == HostLang::TypeScript => {
                    self.parse_class()?;
                }
                Tok::Ident(k) if k == "class" && self.lang == HostLang::CSharp => {
                    self.parse_cs_class()?;
                }
                Tok::Ident(k) if k == "include" && self.lang == HostLang::CSharp => {
                    let sp = self.sp();
                    return Err(self.cs_error(
                        sp,
                        "E_CS_LUA_MIX",
                        "host C# and Lua cannot be mixed in one cart",
                        "compile the Lua behaviour in its own .lua cart, or write the behaviour in C# — one cart has one front end",
                    ));
                }
                Tok::Ident(k) if k == "class" => {
                    let sp = self.sp();
                    self.vi(
                        sp,
                        DiagCode::Law1State,
                        "`class` declares a reference type — reference semantics are outside LILA's deterministic state model",
                        "declare a `struct` of scalar fields (C#) or an `interface` of scalar fields (TS) — value semantics, zero heap",
                    );
                    self.skip_braces();
                }
                Tok::Ident(k) if k == "interface" && self.lang == HostLang::TypeScript => {
                    self.parse_interface()?;
                }
                Tok::Ident(k) if k == "function" && self.lang == HostLang::TypeScript => {
                    self.parse_function()?;
                }
                // module-level `let`/`const`/`var` -> LILA globals (LAW 1)
                Tok::Ident(k)
                    if (k == "let" || k == "const" || k == "var")
                        && self.lang == HostLang::TypeScript =>
                {
                    self.parse_module_var()?;
                }
                Tok::Ident(k) if k == "let" || k == "const" => {
                    let sp = self.sp();
                    self.vi(
                        sp,
                        DiagCode::Law1State,
                        "module-level state — LILA state lives in declared globals, not host module variables",
                        "move it into `Lila.global({ name: \"u16\" })` (TS) or a static class field (C#)",
                    );
                    self.skip_stmt();
                }
                Tok::Ident(k) if k == "var" => {
                    let sp = self.sp();
                    self.vi(
                        sp,
                        DiagCode::Law1State,
                        "module-level state — LILA state lives in declared globals, not host module variables",
                        "move it into `Lila.global({ name: \"u16\" })` (TS) or a static class field (C#)",
                    );
                    self.skip_stmt();
                }
                Tok::Ident(k) if k == "type" || k == "enum" => {
                    let sp = self.sp();
                    self.vi(
                        sp,
                        DiagCode::FrontSyntax,
                        &format!("`{}` declarations are not in the deterministic subset", k),
                        "spell the field set directly — the interface IS the type",
                    );
                    self.skip_stmt();
                }
                Tok::Ident(k) if k == "Lila" => {
                    self.parse_lila_config_stmt()?;
                }
                // host bootstrap `requestAnimationFrame(step);` — the LILA
                // engine calls update() each tick; no host callback is needed.
                Tok::Ident(k) if k == "requestAnimationFrame"
                    && self.lang == HostLang::TypeScript
                    && self.at_request_animation_frame_call() =>
                {
                    self.skip_stmt();
                }
                // C# modifiers ahead of struct/class
                Tok::Ident(k) if k == "public" || k == "internal" || k == "partial" || k == "abstract" || k == "sealed" => {
                    self.bump();
                }
                Tok::Ident(k) if k == "static" => {
                    self.bump();
                    if self.lang == HostLang::CSharp && self.at_kw("class") {
                        self.parse_cs_static_class()?;
                    }
                }
                Tok::Ident(k) if k == "struct" && self.lang == HostLang::CSharp => {
                    self.parse_cs_struct()?;
                }
                Tok::Punct("[") => {
                    self.parse_cs_attribute()?;
                }
                other => {
                    return Err(self.hard(&format!(
                        "not in the deterministic subset: {:?} (see docs/FRONTENDS.md)",
                        other
                    )));
                }
            }
        }
    }

    // ---------------- C# attributes ----------------

    fn parse_cs_attribute(&mut self) -> Result<(), String> {
        let sp = self.sp();
        self.expect_punct("[")?;
        let mut attrs: Vec<(String, Vec<(String, Val)>)> = Vec::new();
        while !self.at_punct("]") {
            let mut name = self.expect_ident()?;
            // `[assembly: ...]` / `[module: ...]` target prefixes
            if self.eat_punct(":") {
                name = self.expect_ident()?;
            }
            let mut args: Vec<(String, Val)> = Vec::new();
            if self.eat_punct("(") {
                while !self.at_punct(")") {
                    let key = self.expect_ident()?;
                    self.expect_punct("=")?;
                    let v = self.parse_val()?;
                    args.push((key, v));
                    if !self.eat_punct(",") {
                        break;
                    }
                }
                self.expect_punct(")")?;
            }
            attrs.push((name, args));
            if !self.eat_punct(",") {
                break;
            }
        }
        self.expect_punct("]")?;
        for (name, args) in attrs {
            self.apply_attr(&name, &args, sp);
        }
        Ok(())
    }

    fn apply_attr(&mut self, name: &str, args: &[(String, Val)], sp: Span) {
        match name {
            "LilaGame" => self.apply_game_cfg(args, sp),
            "LilaWorld" => self.apply_world_cfg(args, sp),
            "LilaLayer" => self.apply_layer_cfg(args, sp),
            "LilaLighting" => self.apply_lighting_cfg(args, sp),
            "LilaStyle" => self.apply_style_cfg(args, sp),
            "LilaRender" => self.apply_render_cfg(args, sp),
            "LilaText" => {
                // [LilaText(Name = "hud", Value = "WORLD")] — a text atom
                let get = |k: &str| args.iter().find(|(key, _)| key.eq_ignore_ascii_case(k)).map(|(_, v)| v);
                if let (Some(n), Some(v)) = (
                    get("name").and_then(|v| v.as_str()),
                    get("value").and_then(|v| v.as_str()),
                ) {
                    self.rs.texts.push((n.to_string(), v.to_string()));
                }
            }
            "LilaAnim" => {
                // [LilaAnim(Name = "bob", Keys = "0 0; 32 20; 64 0")]
                let get = |k: &str| args.iter().find(|(key, _)| key.eq_ignore_ascii_case(k)).map(|(_, v)| v);
                if let (Some(n), Some(k)) = (
                    get("name").and_then(|v| v.as_str()),
                    get("keys").and_then(|v| v.as_str()),
                ) {
                    let mut rows = Vec::new();
                    for row in k.split(';') {
                        let mut it = row.split_whitespace();
                        if let (Some(t), Some(v)) = (it.next(), it.next()) {
                            if let (Ok(t), Ok(v)) = (t.parse::<u32>(), v.parse::<i32>()) {
                                rows.push((t, v));
                            }
                        }
                    }
                    if !rows.is_empty() {
                        self.rs.anims.push((n.to_string(), rows));
                    }
                }
            }
            "LilaPool" => {
                let cap = args
                    .iter()
                    .find(|(k, _)| k.eq_ignore_ascii_case("capacity"))
                    .and_then(|(_, v)| v.as_i64())
                    .unwrap_or(0) as u32;
                self.pending_pool = Some((cap, sp));
            }
            // non-Lila attributes are host metadata — ignored
            _ => {}
        }
    }

    // ---------------- TS interface / C# struct ----------------

    fn parse_interface(&mut self) -> Result<(), String> {
        let sp = self.sp();
        self.bump(); // `interface`
        let name = self.expect_ident()?;
        self.expect_punct("{")?;
        let mut fields = Vec::new();
        while !self.at_punct("}") {
            let fsp = self.sp();
            let fname = self.expect_ident()?;
            self.expect_punct(":")?;
            let (mut f, vi) = self.parse_field_after_name(&fname, fsp, false)?;
            if let Some((code, msg, hint)) = vi {
                self.vi(fsp, code, &msg, &hint);
            }
            if self.eat_punct("=") {
                f.default = self.parse_lit()?;
            }
            self.eat_punct(";");
            fields.push(f);
        }
        self.expect_punct("}")?;
        self.entities.push(EntityIr { name, role: Role::Entity, fields, span: sp });
        Ok(())
    }

    /// C# typed parameter list after `(` was consumed. `Type name`, with
    /// optional ref/in/out on entity parameters.
    fn parse_cs_params(&mut self) -> Result<Vec<ParamIr>, String> {
        let mut params = Vec::new();
        while !self.at_punct(")") {
            let psp = self.sp();
            let mut by_ref = false;
            while self.eat_any_kw(&["ref", "in", "out"]) {
                by_ref = true;
            }
            let tname = self.expect_ident()?;
            let spec = self.resolve_type_name(&tname, psp);
            let pname = self.expect_ident()?;
            let ty = match &spec {
                TypeSpec::EntityRef(n) => ParamTy::Entity(n.clone()),
                TypeSpec::Ty(t) => {
                    if by_ref {
                        self.vi(
                            psp,
                            DiagCode::FrontSyntax,
                            "`ref`/`in` is only meaningful on entity parameters",
                            "scalars pass by value; entities are the mutable row handles",
                        );
                    }
                    ParamTy::Scalar(*t)
                }
                _ => {
                    self.vi(psp, DiagCode::FrontSyntax, "bad parameter type", "scalar or entity");
                    ParamTy::Scalar(FieldTy::Fixed)
                }
            };
            params.push(ParamIr { name: pname, ty, span: psp });
            if !self.eat_punct(",") {
                break;
            }
        }
        Ok(params)
    }

    /// Parse a C# method whose return type was already validated; the method
    /// NAME is the next token and `(` follows it.
    fn parse_cs_method_named(&mut self, sp: Span) -> Result<ClassMethod, String> {
        let name = self.expect_ident()?;
        self.expect_punct("(")?;
        let params = self.parse_cs_params()?;
        self.expect_punct(")")?;
        let body = self.parse_block()?;
        Ok(ClassMethod { name, params, body, span: sp })
    }

    fn cs_member_type(&mut self, tname: &str, sp: Span, param_ctx: bool) -> (TypeSpec, Option<u32>) {
        let spec = self.resolve_type_name(tname, sp);
        let mut arr = match &spec {
            TypeSpec::FixedArray(_, cap) => Some(*cap),
            _ => None,
        };
        if self.eat_punct("[") {
            if !self.at_punct("]") {
                let _ = self.parse_expr();
            }
            self.eat_punct("]");
            arr = Some(arr.unwrap_or(0));
        }
        let vi = self.type_violation(&spec, tname, param_ctx);
        if let Some((code, msg, hint)) = vi {
            self.vi(sp, code, &msg, &hint);
        }
        (spec, arr)
    }

    fn cs_field_from_type(
        &mut self,
        name: &str,
        spec: &TypeSpec,
        arr: Option<u32>,
        sp: Span,
    ) -> FieldIr {
        let (ty, arr) = match spec {
            TypeSpec::Ty(t) => (*t, arr),
            TypeSpec::FixedArray(t, cap) => (*t, Some(*cap)),
            TypeSpec::EntityRef(_) | TypeSpec::Chan { .. } => (FieldTy::U(32), arr),
        };
        let mut f = FieldIr::new(name, ty, sp);
        f.arr = arr.filter(|c| *c > 0);
        f
    }

    fn parse_cs_struct(&mut self) -> Result<(), String> {
        let sp = self.sp();
        self.bump(); // `struct`
        let name = self.expect_ident()?;
        let mut role = Role::Entity;
        if let Some((cap, asp)) = self.pending_pool.take() {
            if cap == 0 {
                self.vi(asp, DiagCode::Law3Collections, "pool capacity must be >= 1", "pools are fixed-capacity by design");
            }
            role = Role::Pool(cap);
        }
        self.expect_punct("{")?;
        let mut fields = Vec::new();
        let mut methods: Vec<ClassMethod> = Vec::new();
        while !self.at_punct("}") {
            if self.eat_punct(";") {
                continue;
            }
            let fsp = self.sp();
            // modifiers: public/private/internal/static/readonly
            while self.eat_any_kw(&["public", "private", "internal", "static", "readonly", "const"]) {}
            let tname = self.expect_ident()?;
            if tname == "void" {
                methods.push(self.parse_cs_method_named(fsp)?);
                continue;
            }
            let (spec, arr) = self.cs_member_type(&tname, fsp, false);
            // a method has `name(` after the return type; a field does not
            let save = self.pos;
            if let Some(mname) = self.ident() {
                if self.at_punct("(") {
                    if let Some((code, msg, hint)) = self.type_violation(&spec, &tname, false) {
                        self.vi(fsp, code, &msg, &hint);
                    }
                    self.pos = save;
                    methods.push(self.parse_cs_method_named(fsp)?);
                    continue;
                }
                let fname = mname;
                let mut f = self.cs_field_from_type(&fname, &spec, arr, fsp);
                if self.eat_punct("=") {
                    f.default = self.parse_lit()?;
                }
                self.eat_punct(";");
                fields.push(f);
            } else {
                return Err(self.hard("expected struct member name"));
            }
        }
        self.expect_punct("}")?;
        self.entities.push(EntityIr { name: name.clone(), role, fields: fields.clone(), span: sp });
        if !methods.is_empty() {
            // methods of a C# struct become entity-parameter helpers, like
            // methods of a spawned class (LAW 1: the row is the receiver)
            self.classes.push(ClassDecl { name, fields, ctor: None, methods, span: sp });
        }
        Ok(())
    }

    /// C# `class Name { fields; constructor; methods }` — a class of scalar
    /// fields becomes a flat instance (globals + helpers) or a spawned entity,
    /// exactly like a TypeScript class. Inheritance stays a LAW-1 rejection.
    fn parse_cs_class(&mut self) -> Result<(), String> {
        let sp = self.sp();
        self.bump(); // class
        let name = self.expect_ident()?;
        if self.eat_punct(":") {
            self.vi(
                sp,
                DiagCode::Law1State,
                "inheritance is outside the deterministic subset",
                "declare every field you need on the one class — LILA state is flat",
            );
            while !self.at_punct("{") && !matches!(self.peek(), Tok::Eof) {
                self.bump();
            }
        }
        self.expect_punct("{")?;
        let mut fields: Vec<FieldIr> = Vec::new();
        let mut ctor: Option<ClassCtor> = None;
        let mut methods: Vec<ClassMethod> = Vec::new();
        while !self.at_punct("}") {
            if self.eat_punct(";") {
                continue;
            }
            if matches!(self.peek(), Tok::Eof) {
                return Err(self.hard("unterminated class"));
            }
            let msp = self.sp();
            while self.eat_any_kw(&["public", "private", "protected", "internal", "readonly"]) {}
            if self.at_kw("static") {
                return Err(self.cs_error(
                    msp,
                    "E_CS_UNSUPPORTED",
                    "static members inside a plain class are not in the C# subset",
                    "put global state in a static class, or use an instance field",
                ));
            }
            // constructor: `Name(params) { ... }`
            let save = self.pos;
            if self.at_kw(&name) {
                self.bump();
                if self.at_punct("(") {
                    self.bump();
                    let mut params: Vec<String> = Vec::new();
                    while !self.at_punct(")") {
                        while self.eat_any_kw(&["ref", "in", "out"]) {}
                        let _t = self.expect_ident()?;
                        let pn = self.expect_ident()?;
                        params.push(pn);
                        if !self.eat_punct(",") {
                            break;
                        }
                    }
                    self.expect_punct(")")?;
                    let body = self.parse_block()?;
                    ctor = Some(ClassCtor { params, body, span: msp });
                    continue;
                }
                self.pos = save;
            }
            let tname = self.expect_ident()?;
            if tname == "void" {
                methods.push(self.parse_cs_method_named(msp)?);
                continue;
            }
            let (spec, arr) = self.cs_member_type(&tname, msp, false);
            let mname = self.expect_ident()?;
            if self.at_punct("(") {
                if let Some((code, msg, hint)) = self.type_violation(&spec, &tname, false) {
                    self.vi(msp, code, &msg, &hint);
                }
                let params = {
                    self.expect_punct("(")?;
                    let p = self.parse_cs_params()?;
                    self.expect_punct(")")?;
                    p
                };
                let body = self.parse_block()?;
                methods.push(ClassMethod { name: mname, params, body, span: msp });
            } else {
                let mut f = self.cs_field_from_type(&mname, &spec, arr, msp);
                if self.eat_punct("=") {
                    f.default = self.parse_lit()?;
                }
                self.eat_punct(";");
                fields.push(f);
            }
        }
        self.expect_punct("}")?;
        self.classes.push(ClassDecl { name, fields, ctor, methods, span: sp });
        Ok(())
    }

    /// Read a TYPE (LAW 2 vocabulary) after the field name was consumed,
    /// and build the FieldIr. `param_ctx` also accepts entity references.
    /// C# NOTE: the caller reads TYPE before NAME and must pass the type
    /// ident itself — see `parse_cs_field`.
    fn parse_field_after_name(
        &mut self,
        field_name: &str,
        fsp: Span,
        param_ctx: bool,
    ) -> Result<(FieldIr, Option<(DiagCode, String, String)>), String> {
        let tname = self.expect_ident()?;
        self.parse_field_after_name_typed(field_name, fsp, &tname, param_ctx)
    }

    fn parse_field_after_name_typed(
        &mut self,
        field_name: &str,
        fsp: Span,
        tname: &str,
        param_ctx: bool,
    ) -> Result<(FieldIr, Option<(DiagCode, String, String)>), String> {
        let spec = self.resolve_type_name(tname, fsp);
        let vi = self.type_violation(&spec, tname, param_ctx);
        let field = match &spec {
            TypeSpec::Ty(t) => FieldIr::new(field_name, *t, fsp),
            TypeSpec::FixedArray(t, cap) => {
                let mut f = FieldIr::new(field_name, *t, fsp);
                f.arr = Some(*cap);
                f
            }
            TypeSpec::EntityRef(_) | TypeSpec::Chan { .. } => FieldIr::new(field_name, FieldTy::U(32), fsp),
        };
        Ok((field, vi))
    }

    /// Resolve a type identifier (with optional generics) into a TypeSpec.
    fn resolve_type_name(&mut self, tname: &str, sp: Span) -> TypeSpec {
        match tname {
            "fixed" | "fp" => return TypeSpec::Ty(FieldTy::Fixed),
            "number" | "float" | "Single" => {
                return TypeSpec::Ty(crate::front::laws::number_type(
                    self.lang,
                    crate::front::laws::NumberRole::Value,
                ))
            }
            "f32" => return TypeSpec::Ty(FieldTy::F32),
            "f64" | "double" | "Double" => return TypeSpec::Ty(FieldTy::F64),
            "bool" | "Boolean" | "boolean" => return TypeSpec::Ty(FieldTy::Bool),
            "ang" => return TypeSpec::Ty(FieldTy::Ang),
            "i64" | "long" | "Int64" => return TypeSpec::Ty(FieldTy::I64),
            "u64" | "ulong" | "UInt64" => return TypeSpec::Ty(FieldTy::U64),
            _ => {}
        }
        if let Some(w) = tname.strip_prefix('u') {
            if let Ok(w) = w.parse::<u8>() {
                if (1..=16).contains(&w) {
                    return TypeSpec::Ty(FieldTy::U(w));
                }
            }
        }
        if let Some(w) = tname.strip_prefix('s') {
            if let Ok(w) = w.parse::<u8>() {
                if (1..=16).contains(&w) {
                    return TypeSpec::Ty(FieldTy::S(w));
                }
            }
        }
        if let Some(w) = tname.strip_prefix('i') {
            if let Ok(w) = w.parse::<u8>() {
                if (1..=16).contains(&w) {
                    return TypeSpec::Ty(FieldTy::S(w));
                }
            }
        }
        match tname {
            "FixedArray" if self.at_punct("<") => {
                let (t, cap) = self.parse_generic_tn();
                return TypeSpec::FixedArray(t, cap);
            }
            "RingQueue" | "LilaQueue" if self.at_punct("<") => {
                let (_, cap) = self.parse_generic_tn();
                return TypeSpec::Chan { cap, is_queue: true };
            }
            "LilaStack" | "RingStack" if self.at_punct("<") => {
                let (_, cap) = self.parse_generic_tn();
                return TypeSpec::Chan { cap, is_queue: false };
            }
            "List" | "Dictionary" | "Map" | "Array" => {
                let hint = match tname {
                    "List" => "use FixedArray<T, N> (fixed capacity) or Lila.pool for dynamic rows",
                    "Dictionary" => "use the engine's deterministic dict: `dict Name (cap)` in .lila",
                    "Map" => "use the engine's deterministic dict",
                    _ => "fixed-capacity arrays are the LILA way: FixedArray<T, N>",
                };
                self.vi(
                    sp,
                    DiagCode::Law3Collections,
                    &format!("`{}<...>` is a heap collection — LILA state is flat and fixed-capacity", tname),
                    hint,
                );
                self.skip_generics();
                return TypeSpec::Ty(FieldTy::U(32));
            }
            "string" | "String" | "object" | "Object" | "dynamic" | "any" | "unknown" => {
                self.vi(
                    sp,
                    DiagCode::Law1State,
                    &format!("`{}` is a reference type — LILA has no runtime strings/boxes", tname),
                    "strings exist only as compile-time atoms: draw_text(#name, ...), key(#name) — data is numbers",
                );
                return TypeSpec::Ty(FieldTy::U(32));
            }
            "int" | "Int32" | "uint" | "UInt32" | "i32" | "u32" => {
                self.vi(
                    sp,
                    DiagCode::Law2Numbers,
                    &format!("`{}` does not fit LILA's narrow-int family (the engine caps narrow ints at 16 bits)", tname),
                    "use u16/s16 for the value, or i64/u64 when the range truly needs 32+ bits",
                );
                return TypeSpec::Ty(FieldTy::U(32));
            }
            _ => {}
        }
        // an identifier: entity reference (param context) or unknown
        TypeSpec::EntityRef(tname.to_string())
    }

    fn type_violation(
        &self,
        spec: &TypeSpec,
        tname: &str,
        param_ctx: bool,
    ) -> Option<(DiagCode, String, String)> {
        match spec {
            TypeSpec::EntityRef(_) if !param_ctx => Some((
                DiagCode::FrontSyntax,
                format!("`{}` is not a LILA scalar field type", tname),
                "fields are fixed/f32/f64/u1..u16/s1..s16/i64/u64/bool/ang (+ FixedArray<T, N>)".into(),
            )),
            TypeSpec::Chan { .. } => Some((
                DiagCode::Law3Collections,
                "channels are game-wide declarations, not per-entity fields".into(),
                "declare the queue/stack at module level: Lila.queue(name, cap) / a static RingQueue field".into(),
            )),
            _ => None,
        }
    }

    /// Parse `<T, N>` generic args (FixedArray<fixed, 16> etc.).
    fn parse_generic_tn(&mut self) -> (FieldTy, u32) {
        let _ = self.expect_punct("<");
        let tname = self.ident().unwrap_or_default();
        let t = match tname.as_str() {
            "fixed" | "fp" => FieldTy::Fixed,
            "number" | "float" => crate::front::laws::number_type(
                self.lang,
                crate::front::laws::NumberRole::Value,
            ),
            "f32" => FieldTy::F32,
            "f64" | "double" => FieldTy::F64,
            "bool" => FieldTy::Bool,
            "ang" => FieldTy::Ang,
            "i64" | "long" => FieldTy::I64,
            "u64" | "ulong" => FieldTy::U64,
            other => {
                let w = other.trim_start_matches(['u', 's', 'i']).parse::<u8>().unwrap_or(32);
                if other.starts_with('u') {
                    FieldTy::U(w.min(16))
                } else {
                    FieldTy::S(w.min(16))
                }
            }
        };
        self.eat_punct(",");
        let cap = match self.peek().clone() {
            Tok::Int(s) => {
                self.bump();
                parse_int_text(&s).unwrap_or(0) as u32
            }
            _ => {
                self.bump();
                0
            }
        };
        self.eat_punct(">");
        (t, cap)
    }

    // ---------------- functions ----------------

    fn parse_function(&mut self) -> Result<(), String> {
        let sp = self.sp();
        self.bump(); // `function`
        let name = self.expect_ident()?;
        self.expect_punct("(")?;
        let (params, defaults, destructured) = self.parse_params_ts()?;
        self.expect_punct(")")?;
        // optional return annotation — accepted, ignored (inferred .lila-side)
        if self.eat_punct(":") {
            let _ = self.ident().ok_or_else(|| self.hard("expected return type"))?;
        }
        let body = self.parse_block()?;
        self.push_fn(name, params, defaults, destructured, body, sp);
        Ok(())
    }

    fn parse_params_ts(
        &mut self,
    ) -> Result<(Vec<ParamIr>, Vec<Option<FExpr>>, Vec<Vec<String>>), String> {
        let mut params = Vec::new();
        let mut defaults: Vec<Option<FExpr>> = Vec::new();
        let mut destructured: Vec<Vec<String>> = Vec::new();
        while !self.at_punct(")") {
            let psp = self.sp();
            // `{ x, y }: Point` — one parameter per record field
            if self.at_punct("{") {
                self.bump();
                let mut field_names: Vec<String> = Vec::new();
                while !self.at_punct("}") {
                    let f = self.expect_ident()?;
                    let local = if self.eat_punct(":") { self.expect_ident()? } else { f.clone() };
                    field_names.push(f.clone());
                    params.push(ParamIr {
                        name: local,
                        ty: ParamTy::Scalar(FieldTy::Fixed),
                        span: psp,
                    });
                    defaults.push(None);
                    if !self.eat_punct(",") {
                        break;
                    }
                }
                self.expect_punct("}")?;
                self.expect_punct(":")?;
                let tname = self.expect_ident()?;
                // types are erased in this front: a record type is "known"
                // when a class/entity has that name OR a module record has
                // every field the pattern names
                let known = self.classes.iter().any(|c| c.name == tname)
                    || self.entities.iter().any(|e| e.name == tname)
                    || self.records.values().any(|fs| field_names.iter().all(|f| fs.contains(f)));
                if !known {
                    self.vi(
                        psp,
                        DiagCode::FrontSyntax,
                        &format!("destructured parameter type `{}` is not a known record", tname),
                        "declare the record first (const p = { x: 1.0, y: 2.0 }) — or take plain scalar parameters",
                    );
                }
                if field_names.len() > 1 {
                    destructured.push(field_names);
                }
            } else {
                let pname = self.expect_ident()?;
                // Untyped TS parameter (`function step(ts)`) is a `number`.
                let (spec, tname) = if self.eat_punct(":") {
                    let tname = self.expect_ident()?;
                    (self.resolve_type_name(&tname, psp), tname)
                } else {
                    (self.resolve_type_name("number", psp), "number".to_string())
                };
                let ty = match &spec {
                    TypeSpec::Ty(t) => ParamTy::Scalar(*t),
                    TypeSpec::EntityRef(n) => ParamTy::Entity(n.clone()),
                    _ => {
                        self.vi(
                            psp,
                            DiagCode::FrontSyntax,
                            &format!("parameter type `{}` is not scalar nor an entity", tname),
                            "params are entity references or LILA scalar types",
                        );
                        ParamTy::Scalar(FieldTy::Fixed)
                    }
                };
                let mut def: Option<FExpr> = None;
                if self.eat_punct("=") {
                    let dsp = self.sp();
                    let e = self.parse_expr()?;
                    if !matches!(e.kind, FExprKind::Lit(_)) {
                        self.vi(
                            dsp,
                            DiagCode::FrontSyntax,
                            "a default parameter value must be a literal",
                            "write a number or bool literal (b: number = 2) — the default is copied into every call",
                        );
                    }
                    def = Some(e);
                }
                params.push(ParamIr { name: pname, ty, span: psp });
                defaults.push(def);
            }
            if !self.eat_punct(",") {
                break;
            }
        }
        // trailing-only rule: no required parameter after a defaulted one
        let mut seen_default = false;
        for d in &defaults {
            if d.is_some() {
                seen_default = true;
            } else if seen_default {
                return Err(self.hard(
                    "a required parameter follows a parameter with a default — put every defaulted parameter last",
                ));
            }
        }
        Ok((params, defaults, destructured))
    }

    /// C# `static void Update(ref Enemy e)` / `static u8 helper(fixed a)`.
    fn parse_cs_method(&mut self) -> Result<(), String> {
        let sp = self.sp();
        let ret = self.expect_ident()?;
        if ret != "void" {
            let rspec = self.resolve_type_name(&ret, sp);
            if let Some((code, msg, hint)) = self.type_violation(&rspec, &ret, false) {
                self.vi(sp, code, &msg, &hint);
            }
        }
        let name = self.expect_ident()?;
        self.expect_punct("(")?;
        let mut params = Vec::new();
        while !self.at_punct(")") {
            let psp = self.sp();
            let mut by_ref = false;
            while self.eat_any_kw(&["ref", "in", "out"]) {
                by_ref = true;
            }
            let tname = self.expect_ident()?;
            let pname = self.expect_ident()?;
            let spec = self.resolve_type_name(&tname, psp);
            let ty = match &spec {
                TypeSpec::EntityRef(n) => ParamTy::Entity(n.clone()),
                TypeSpec::Ty(t) => {
                    if by_ref {
                        self.vi(
                            psp,
                            DiagCode::FrontSyntax,
                            "`ref`/`in` is only meaningful on entity parameters",
                            "scalars pass by value; entities are the mutable row handles",
                        );
                    }
                    ParamTy::Scalar(*t)
                }
                _ => {
                    self.vi(psp, DiagCode::FrontSyntax, "bad parameter type", "scalar or entity");
                    ParamTy::Scalar(FieldTy::Fixed)
                }
            };
            params.push(ParamIr { name: pname, ty, span: psp });
            if !self.eat_punct(",") {
                break;
            }
        }
        self.expect_punct(")")?;
        let body = self.parse_block()?;
        self.push_fn(name, params, Vec::new(), Vec::new(), body, sp);
        Ok(())
    }

    fn push_fn(
        &mut self,
        host_name: String,
        params: Vec<ParamIr>,
        defaults: Vec<Option<FExpr>>,
        destructured: Vec<Vec<String>>,
        body: Vec<FStmt>,
        sp: Span,
    ) {
        let lower = host_name.to_ascii_lowercase();
        let entity_param = params.iter().find_map(|p| match &p.ty {
            ParamTy::Entity(n) => Some(n.clone()),
            _ => None,
        });
        let (kind, lila_name): (FnKind, String) = match lower.as_str() {
            "init" => (FnKind::Init, "init".into()),
            "start" => (FnKind::Init, "start".into()),
            "update" => (
                if entity_param.is_some() { FnKind::UpdateEnt } else { FnKind::Update0 },
                "update".into(),
            ),
            "draw" => (
                if entity_param.is_some() { FnKind::DrawEnt } else { FnKind::Draw0 },
                "draw".into(),
            ),
            _ => (FnKind::Helper, host_name.clone()),
        };
        self.fns.push(FnIr { kind, host_name, lila_name, params, defaults, destructured, body, span: sp });
    }

    /// C# array initializer: `{ a, b }`, `new T[] { a, b }`, or `[a, b]`.
    fn cs_array_items(&mut self, sp: Span) -> Result<Vec<FExpr>, String> {
        if self.eat_punct("{") {
            let mut items = Vec::new();
            while !self.at_punct("}") {
                items.push(self.parse_expr()?);
                if !self.eat_punct(",") {
                    break;
                }
            }
            self.expect_punct("}")?;
            return Ok(items);
        }
        let e = self.parse_expr()?;
        match e.kind {
            FExprKind::Call { name, args } if name == "__arr" => Ok(args),
            _ => Err(self.cs_error(
                sp,
                "E_CS_SYNTAX",
                "array field needs an array literal initializer",
                "write `new fixed[] { 1.0, 2.0 }` or `[1.0, 2.0]`",
            )),
        }
    }

    fn cs_static_array_field(
        &mut self,
        mname: &str,
        t: FieldTy,
        cap: u32,
        arr: Option<u32>,
        tsp: Span,
    ) -> Result<(), String> {
        let _ = arr;
        if self.eat_punct("=") {
            let items = self.cs_array_items(tsp)?;
            if let Some(fill) = self.array_globals(mname, Some(t), items, tsp) {
                self.array_inits.extend(fill);
            }
        } else if cap > 0 {
            let mut f = FieldIr::new(mname, t, tsp);
            f.arr = Some(cap);
            self.globals.push(f);
            let mut n = FieldIr::new(&format!("{}_n", mname), FieldTy::U(16), tsp);
            n.default = Some(Lit { text: "0".into(), kind: LitKind::Int });
            self.globals.push(n);
            self.arrays.insert(mname.to_string(), (t, cap));
        } else {
            self.vi(tsp, DiagCode::Law3Collections, "array field needs a capacity or initializer", "write `new fixed[] { 1.0, 2.0 }`");
        }
        self.eat_punct(";");
        Ok(())
    }

    /// C# `public static class Sys { ... }` — static fields become globals,
    /// static methods become fns. Supports queue/stack fields, fixed arrays,
    /// and a flat class instance (`public static Player p = new Player();`).
    fn parse_cs_static_class(&mut self) -> Result<(), String> {
        self.bump(); // `class`
        let cname = self.expect_ident()?;
        self.static_classes.insert(cname);
        self.expect_punct("{")?;
        while !self.at_punct("}") {
            match self.peek().clone() {
                Tok::Eof => return Err(self.hard("unterminated class")),
                Tok::Punct(";") => {
                    self.bump();
                }
                Tok::Ident(k) if k == "public" || k == "private" || k == "internal" || k == "static" || k == "readonly" => {
                    self.bump();
                    if self.at_kw("class") {
                        self.vi(
                            self.sp(),
                            DiagCode::FrontSyntax,
                            "nested classes are not in the deterministic subset",
                            "one flat static class for the module",
                        );
                        self.skip_braces();
                        continue;
                    }
                }
                Tok::Ident(k) if k == "void" => {
                    self.parse_cs_method()?;
                }
                Tok::Ident(_) => {
                    let save = self.pos;
                    let tsp = self.sp();
                    let tyname = self.ident().unwrap_or_default();
                    if tyname == "var" {
                        if let Some(mname) = self.ident() {
                            if self.eat_punct("=") {
                                let expr = self.parse_expr()?;
                                self.expect_punct(";")?;
                                let fty = match &expr.kind {
                                    FExprKind::Lit(Lit { kind: LitKind::Fix, .. }) => FieldTy::Fixed,
                                    FExprKind::Lit(Lit { kind: LitKind::Bool, .. }) => FieldTy::Bool,
                                    _ => FieldTy::S(16),
                                };
                                self.globals.push(FieldIr::new(&mname, fty, tsp));
                                continue;
                            }
                        }
                        self.pos = save;
                        return Err(self.hard("bad class member"));
                    }
                    let spec = self.resolve_type_name(&tyname, tsp);
                    let mut arr = match &spec {
                        TypeSpec::FixedArray(_, cap) => Some(*cap),
                        _ => None,
                    };
                    if self.eat_punct("[") {
                        if !self.at_punct("]") {
                            let _ = self.parse_expr();
                        }
                        self.eat_punct("]");
                        arr = Some(arr.unwrap_or(0));
                    }
                    let mname = match self.ident() {
                        Some(n) => n,
                        None => {
                            self.pos = save;
                            return Err(self.hard("bad class member"));
                        }
                    };
                    if self.at_punct("(") {
                        self.pos = save;
                        self.parse_cs_method()?;
                        continue;
                    }
                    if !matches!(spec, TypeSpec::EntityRef(_) | TypeSpec::Chan { .. }) {
                        if let Some((code, msg, hint)) = self.type_violation(&spec, &tyname, false) {
                            self.vi(tsp, code, &msg, &hint);
                        }
                    }
                    self.static_members.insert(mname.clone());
                    match spec {
                        TypeSpec::Chan { cap, is_queue } => {
                            self.eat_punct(";");
                            if cap == 0 {
                                self.vi(tsp, DiagCode::Law3Collections, "queue/stack capacity must be >= 1", "write RingQueue<u8, 64> / LilaStack<u8, 64>");
                            } else {
                                self.chans.push(ChanIr { name: mname, cap, is_queue, span: tsp });
                            }
                        }
                        TypeSpec::EntityRef(cls) => {
                            // flat class instance: `static Player p = new Player(0.0);`
                            self.expect_punct("=")?;
                            let prev = self.in_module_var;
                            self.in_module_var = true;
                            let parsed = self.parse_expr();
                            self.in_module_var = prev;
                            let expr = parsed?;
                            self.expect_punct(";")?;
                            match expr.kind {
                                FExprKind::Call { name: cname, args } if cname == "__newargs" => {
                                    let mut it = args.into_iter();
                                    let _cls_again = it.next();
                                    self.singletons.push(Singleton {
                                        var: mname,
                                        class: cls,
                                        args: it.collect(),
                                        span: tsp,
                                    });
                                }
                                _ => {
                                    self.vi(
                                        tsp,
                                        DiagCode::Law3Collections,
                                        "a flat class instance is built once at compile time",
                                        "write `public static Player p = new Player(0.0);` — constructor arguments must be literals",
                                    );
                                }
                            }
                        }
                        TypeSpec::FixedArray(t, cap) => {
                            self.cs_static_array_field(&mname, t, cap, arr, tsp)?;
                        }
                        TypeSpec::Ty(t) if arr.is_some() => {
                            self.cs_static_array_field(&mname, t, arr.unwrap_or(0), arr, tsp)?;
                        }
                        TypeSpec::Ty(t) => {
                            let mut f = FieldIr::new(&mname, t, tsp);
                            if self.eat_punct("=") {
                                f.default = self.parse_lit()?;
                            }
                            self.eat_punct(";");
                            self.globals.push(f);
                        }
                        _ => {
                            self.skip_stmt();
                        }
                    }
                    continue;
                }
                other => return Err(self.hard(&format!("bad class member: {:?}", other))),
            }
        }
        self.expect_punct("}")?;
        Ok(())
    }

    /// Resolve a type WITHOUT consuming (the re-resolution for channels).
    fn resolve_peeked(&self, tname: &str, sp: Span) -> TypeSpec {
        match tname {
            "RingQueue" | "LilaQueue" => TypeSpec::Chan { cap: 0, is_queue: true },
            "LilaStack" | "RingStack" => TypeSpec::Chan { cap: 0, is_queue: false },
            _ => {
                let _ = sp;
                TypeSpec::EntityRef(tname.to_string())
            }
        }
    }

    // ---------------- statements ----------------

    fn parse_block(&mut self) -> Result<Vec<FStmt>, String> {
        self.expect_punct("{")?;
        let mut out = Vec::new();
        while !self.at_punct("}") {
            match self.peek() {
                Tok::Eof => return Err(self.hard("unterminated block")),
                _ => {
                    out.push(self.parse_stmt()?);
                    // one host statement can expand into several .lila ones
                    out.append(&mut self.pending);
                }
            }
        }
        self.expect_punct("}")?;
        out.append(&mut self.pending);
        Ok(out)
    }

    fn parse_stmt(&mut self) -> Result<FStmt, String> {
        let sp = self.sp();
        if let Tok::Ident(k) = self.peek().clone() {
            match k.as_str() {
                "let" | "const" | "var" => return self.parse_let(sp),
                "console" if self.lang == HostLang::TypeScript => return self.parse_console_stmt(sp),
                "requestAnimationFrame"
                    if self.lang == HostLang::TypeScript
                        && self.at_request_animation_frame_call() =>
                {
                    self.skip_stmt();
                    return Ok(FStmt {
                        span: sp,
                        kind: FStmtKind::Nop {
                            note: "host requestAnimationFrame(step) — the LILA engine calls update() each tick".into(),
                        },
                    });
                }
                "if" => return self.parse_if(sp),
                "else" => return Err(self.hard("`else` without a preceding `if`")),
                "while" => return self.parse_while(sp),
                "switch" => return self.parse_switch(sp),
                "for" if self.lang == HostLang::TypeScript => return self.parse_for_ts(sp),
                "foreach" if self.lang == HostLang::CSharp => return self.parse_foreach_cs(sp),
                "for" if self.lang == HostLang::CSharp => return self.parse_for_cs(sp),
                "return" => {
                    self.bump();
                    let val = if self.at_punct(";") { None } else { Some(self.parse_expr()?) };
                    self.expect_punct(";")?;
                    return Ok(FStmt { span: sp, kind: FStmtKind::Return(val) });
                }
                "break" | "continue" => {
                    self.bump();
                    self.expect_punct(";")?;
                    return Ok(FStmt {
                        span: sp,
                        kind: if k == "break" { FStmtKind::Break } else { FStmtKind::Continue },
                    });
                }
                _ => {}
            }
        }
        self.parse_expr_or_special(sp)
    }

    /// `let i = 0;` (TS) / `var i = 0;` (both)
    fn parse_let(&mut self, sp: Span) -> Result<FStmt, String> {
        self.bump(); // let/const/var
        // v91: flat-record destructuring `const { x, y } = p;` lowers to
        // one plain local per field (the record's fields are globals).
        if self.at_punct("{") {
            return self.parse_destructure(sp);
        }
        let name = self.expect_ident()?;
        let mut ty: Option<FieldTy> = None;
        if self.eat_punct(":") {
            let tname = self.expect_ident()?;
            let spec = self.resolve_type_name(&tname, sp);
            if let TypeSpec::Ty(t) = spec {
                ty = Some(t);
            } else {
                self.vi(
                    sp,
                    DiagCode::FrontSyntax,
                    &format!("local type `{}` is not a LILA scalar", tname),
                    "locals are inferred — drop the annotation or use a scalar type",
                );
            }
        }
        if !self.eat_punct("=") {
            self.vi(
                sp,
                DiagCode::FrontSyntax,
                "declarations without an initializer are not in the deterministic subset",
                "initialize at the declaration (`let i = 0;`) — zero-init is the .lila default anyway",
            );
            self.skip_stmt();
            return Ok(FStmt {
                span: sp,
                kind: FStmtKind::Let {
                    name,
                    ty,
                    expr: FExpr { span: sp, kind: FExprKind::Lit(Lit { text: "0".into(), kind: LitKind::Int }) },
                },
            });
        }
        // `const f = (a: number) => a * 2;` — a small helper, not state
        if self.at_arrow() {
            let st = self.arrow_helper(&name, sp)?;
            self.expect_punct(";")?;
            return Ok(st);
        }
        let expr = self.parse_expr()?;
        self.expect_punct(";")?;
        match expr.kind {
            // a local fixed array: the cells live in the cart's flat state,
            // so they are declared once and refilled here, every call
            FExprKind::Call { name: cname, args } if cname == "__arr" => {
                if self.globals.iter().any(|g| g.display == name) {
                    self.vi(
                        sp,
                        DiagCode::FrontSyntax,
                        &format!("`{}` is already a module-level name", name),
                        "rename the local array — a LILA array is declared once, under one name",
                    );
                } else if let Some(fill) = self.array_globals(&name, ty, args, sp) {
                    self.local_arrays.insert(name.clone());
                    self.pending.extend(fill);
                }
                Ok(FStmt {
                    span: sp,
                    kind: FStmtKind::Nop {
                        note: format!("`{}` is a fixed LILA array; its cells are filled here", name),
                    },
                })
            }
            // a local record: one flat global per scalar field
            FExprKind::Call { name: cname, args } if cname == "__obj" => {
                if let Some(resets) = self.object_record(&name, args, sp) {
                    self.pending.extend(resets);
                }
                Ok(FStmt {
                    span: sp,
                    kind: FStmtKind::Nop {
                        note: format!("`{}` is a flat record — one LILA global per field", name),
                    },
                })
            }
            other => Ok(FStmt {
                span: sp,
                kind: FStmtKind::Let { name, ty, expr: FExpr { span: sp, kind: other } },
            }),
        }
    }

    /// A C# typed local (`u8 i = 0;`, `fixed[] a = new fixed[] { ... };`).
    fn parse_typed_local(&mut self, sp: Span) -> Result<Option<FStmt>, String> {
        let save = self.pos;
        let tname = match self.ident() {
            Some(t) => t,
            None => {
                self.pos = save;
                return Ok(None);
            }
        };
        let spec = if tname == "FixedArray" && self.at_punct("<") {
            let (t, cap) = self.parse_generic_tn();
            TypeSpec::FixedArray(t, cap)
        } else {
            self.resolve_type_name_quiet(&tname)
        };
        let mut is_arr = matches!(spec, TypeSpec::FixedArray(_, _));
        if !is_arr && self.eat_punct("[") {
            if !self.at_punct("]") {
                let _ = self.parse_expr();
            }
            if self.eat_punct("]") {
                is_arr = true;
            }
        }
        let name = match self.ident() {
            Some(n) => n,
            None => {
                self.pos = save;
                return Ok(None);
            }
        };
        if !self.at_punct("=") {
            self.pos = save;
            return Ok(None);
        }
        let elem_ty = match &spec {
            TypeSpec::Ty(t) => Some(*t),
            TypeSpec::FixedArray(t, _) => Some(*t),
            _ => None,
        };
        let Some(t) = elem_ty else {
            self.pos = save;
            return Ok(None);
        };
        self.bump(); // =
        let expr = if is_arr && self.at_punct("{") {
            let items = self.cs_array_items(sp)?;
            FExpr { span: sp, kind: FExprKind::Call { name: "__arr".into(), args: items } }
        } else {
            self.parse_expr()?
        };
        self.expect_punct(";")?;
        if is_arr {
            let args = match expr.kind {
                FExprKind::Call { name, args } if name == "__arr" => args,
                _ => {
                    return Err(self.cs_error(
                        sp,
                        "E_CS_SYNTAX",
                        "array local needs an array literal initializer",
                        "write `fixed[] a = new fixed[] { 1.0, 2.0 };` or `fixed[] a = [1.0, 2.0];`",
                    ));
                }
            };
            if let Some(fill) = self.array_globals(&name, Some(t), args, sp) {
                self.local_arrays.insert(name.clone());
                self.pending.extend(fill);
            }
            return Ok(Some(FStmt {
                span: sp,
                kind: FStmtKind::Nop {
                    note: format!("`{}` is a fixed LILA array; its cells are filled here", name),
                },
            }));
        }
        Ok(Some(FStmt { span: sp, kind: FStmtKind::Let { name, ty: Some(t), expr } }))
    }

    fn resolve_type_name_quiet(&self, tname: &str) -> TypeSpec {
        match tname {
            "fixed" | "fp" => TypeSpec::Ty(FieldTy::Fixed),
            "number" | "float" => TypeSpec::Ty(crate::front::laws::number_type(
                self.lang,
                crate::front::laws::NumberRole::Value,
            )),
            "f32" => TypeSpec::Ty(FieldTy::F32),
            "f64" | "double" => TypeSpec::Ty(FieldTy::F64),
            "bool" | "Boolean" => TypeSpec::Ty(FieldTy::Bool),
            "ang" => TypeSpec::Ty(FieldTy::Ang),
            "i64" | "long" => TypeSpec::Ty(FieldTy::I64),
            "u64" | "ulong" => TypeSpec::Ty(FieldTy::U64),
            other => {
                if let Some(w) = other.strip_prefix('u') {
                    if let Ok(w) = w.parse::<u8>() {
                        if (1..=16).contains(&w) {
                            return TypeSpec::Ty(FieldTy::U(w));
                        }
                    }
                }
                if let Some(w) = other.strip_prefix('s') {
                    if let Ok(w) = w.parse::<u8>() {
                        if (1..=16).contains(&w) {
                            return TypeSpec::Ty(FieldTy::S(w));
                        }
                    }
                }
                TypeSpec::EntityRef(other.to_string())
            }
        }
    }

    /// `const { x, y } = p;` / `const { x: px, y: py } = p;` — one local
    /// per field. Flat records only: rest, nesting and defaults are named
    /// rejections with a plain fix.
    fn parse_destructure(&mut self, sp: Span) -> Result<FStmt, String> {
        self.expect_punct("{")?;
        let mut fields: Vec<(String, String)> = Vec::new();
        while !self.at_punct("}") {
            // the lexer splits `...` into three `.` tokens
            if self.at_punct(".") {
                return Err(self.hard(
                    "a rest element is not supported — destructure the record's scalars by name (const { x, y } = p)",
                ));
            }
            if self.at_punct("{") || self.at_punct("[") {
                return Err(self.hard(
                    "a nested pattern is not supported — records are flat; destructure one level (const { x, y } = p)",
                ));
            }
            let fname = self.expect_ident()?;
            let local = if self.eat_punct(":") { self.expect_ident()? } else { fname.clone() };
            if self.at_punct("=") {
                return Err(self.hard(
                    "a default value in a pattern is not supported — assign the value after the destructuring",
                ));
            }
            fields.push((local, fname));
            if !self.eat_punct(",") {
                break;
            }
        }
        self.expect_punct("}")?;
        self.expect_punct("=")?;
        let base = self.parse_expr()?;
        self.expect_punct(";")?;
        if fields.is_empty() {
            return Err(self.hard("an empty destructuring pattern binds nothing"));
        }
        let mut stmts: Vec<FStmt> = Vec::new();
        for (local, fname) in fields {
            stmts.push(FStmt {
                span: sp,
                kind: FStmtKind::Let {
                    name: local,
                    ty: None,
                    expr: FExpr {
                        span: sp,
                        kind: FExprKind::Field { base: Box::new(base.clone()), name: fname },
                    },
                },
            });
        }
        let last = stmts.pop().unwrap();
        self.pending.extend(stmts);
        Ok(last)
    }

    /// `switch (x) { case 1: ... break; default: ... }` -> an if/else-if
    /// chain on the discriminant. No fallthrough: a case without a break is
    /// a named rejection.
    fn parse_switch(&mut self, sp: Span) -> Result<FStmt, String> {
        self.bump(); // switch
        self.expect_punct("(")?;
        let disc = self.parse_expr()?;
        self.expect_punct(")")?;
        self.expect_punct("{")?;
        let mut cases: Vec<(FExpr, Vec<FStmt>)> = Vec::new();
        let mut default_body: Vec<FStmt> = Vec::new();
        let mut have_default = false;
        while !self.at_punct("}") {
            if self.at_kw("case") {
                self.bump();
                let lit = self.parse_expr()?;
                if !matches!(lit.kind, FExprKind::Lit(_)) {
                    return Err(self.hard(
                        "a case label must be a literal number — LILA lowers switch to an if-chain, so the label cannot be an expression",
                    ));
                }
                self.expect_punct(":")?;
                let body = self.parse_case_body(sp)?;
                cases.push((lit, body));
            } else if self.at_kw("default") {
                if have_default {
                    return Err(self.hard("a switch has one default — move the later case above it"));
                }
                have_default = true;
                self.bump();
                self.expect_punct(":")?;
                default_body = self.parse_case_body(sp)?;
            } else {
                return Err(self.hard("expected `case`, `default` or `}` in the switch body"));
            }
        }
        self.expect_punct("}")?;
        if cases.is_empty() {
            return Err(self.hard("a switch with no case does nothing — write the cases, or delete it"));
        }
        let mut els = default_body;
        for (lit, body) in cases.into_iter().rev() {
            els = vec![FStmt {
                span: sp,
                kind: FStmtKind::If {
                    cond: FExpr {
                        span: sp,
                        kind: FExprKind::Binary {
                            op: crate::front::ir::BOp::Eq,
                            lhs: Box::new(disc.clone()),
                            rhs: Box::new(lit),
                        },
                    },
                    then: body,
                    els,
                },
            }];
        }
        Ok(els.pop().unwrap())
    }

    /// Statements of one case, up to its `break`. A case that runs into the
    /// next case (or `}`) without a break is a named rejection.
    fn parse_case_body(&mut self, sp: Span) -> Result<Vec<FStmt>, String> {
        let mut out: Vec<FStmt> = Vec::new();
        loop {
            if self.at_punct("}") || self.at_kw("case") || self.at_kw("default") {
                return Err(self.hard(
                    "switch case falls through to the next case — add a break at the end of the case, or use if/else",
                ));
            }
            let st = self.parse_stmt()?;
            if matches!(st.kind, FStmtKind::Break) {
                return Ok(out);
            }
            out.push(st);
            out.append(&mut self.pending);
        }
    }

    fn parse_if(&mut self, sp: Span) -> Result<FStmt, String> {
        self.bump();
        self.expect_punct("(")?;
        let cond = self.parse_expr()?;
        self.expect_punct(")")?;
        let then = self.parse_body_block()?;
        let els = if self.at_kw("else") {
            self.bump();
            if self.at_kw("if") {
                vec![self.parse_stmt()?] // else-if chain nests one If stmt
            } else {
                self.parse_body_block()?
            }
        } else {
            Vec::new()
        };
        Ok(FStmt { span: sp, kind: FStmtKind::If { cond, then, els } })
    }

    fn parse_while(&mut self, sp: Span) -> Result<FStmt, String> {
        self.bump();
        self.expect_punct("(")?;
        let cond = self.parse_expr()?;
        self.expect_punct(")")?;
        let body = self.parse_body_block()?;
        Ok(FStmt { span: sp, kind: FStmtKind::While { cond, body } })
    }

    fn parse_for_ts(&mut self, sp: Span) -> Result<FStmt, String> {
        self.bump(); // for
        self.expect_punct("(")?;
        // form 1: for (const x of Lila.all(T)) { }
        if self.at_kw("const") || self.at_kw("let") {
            let save = self.pos;
            self.bump();
            let var = self.expect_ident()?;
            if self.eat_kw("of") {
                // for (const x of arr) — walk the cells of a fixed array
                if !self.at_kw("Lila") {
                    let asp = self.sp();
                    let arr = self.expect_ident()?;
                    self.expect_punct(")")?;
                    let body = self.parse_body_block()?;
                    let cap = match self.arrays.get(&arr) {
                        Some((_, c)) => *c,
                        None => {
                            self.vi(
                                asp,
                                DiagCode::Law3Collections,
                                &format!("`{}` is not a fixed array", arr),
                                &format!(
                                    "declare it once: `const {} = [0, 0, 0];` — for-of walks the cells of an array",
                                    arr
                                ),
                            );
                            0
                        }
                    };
                    self.loop_id += 1;
                    let idx = format!("__i{}", self.loop_id);
                    let mut inner = vec![FStmt {
                        span: asp,
                        kind: FStmtKind::Let {
                            name: var,
                            ty: None,
                            expr: FExpr {
                                span: asp,
                                kind: FExprKind::Index {
                                    base: Box::new(FExpr { span: asp, kind: FExprKind::Ident(arr) }),
                                    idx: Box::new(FExpr {
                                        span: asp,
                                        kind: FExprKind::Ident(idx.clone()),
                                    }),
                                },
                            },
                        },
                    }];
                    inner.extend(body);
                    return Ok(FStmt {
                        span: sp,
                        kind: FStmtKind::ForNum {
                            var: idx,
                            from: FExpr {
                                span: asp,
                                kind: FExprKind::Lit(Lit { text: "0".into(), kind: LitKind::Int }),
                            },
                            to: FExpr {
                                span: asp,
                                kind: FExprKind::Lit(Lit {
                                    text: cap.to_string(),
                                    kind: LitKind::Int,
                                }),
                            },
                            body: inner,
                        },
                    });
                }
                let ty = self.parse_lila_all_arg()?;
                self.expect_punct(")")?;
                let body = self.parse_body_block()?;
                return Ok(FStmt { span: sp, kind: FStmtKind::ForEnt { var, ty, body } });
            }
            // canonical numeric for: for (let i = A; i < B; i++)
            self.pos = save;
        }
        self.parse_for_numeric(sp, true)
    }

    fn parse_for_cs(&mut self, sp: Span) -> Result<FStmt, String> {
        self.bump(); // for
        self.expect_punct("(")?;
        self.parse_for_numeric(sp, false)
    }

    /// `for (let i = A; i < B; i++)` / C# `for (u8 i = A; i < B; i++)`.
    /// Callers have already consumed `for` and the opening `(`.
    fn parse_for_numeric(&mut self, sp: Span, has_let: bool) -> Result<FStmt, String> {
        if has_let {
            self.bump(); // let/const
        } else if !self.eat_kw("var") {
            // C# typed loop var: `for (u8 i = 0; ...)` — consumed as sugar
            let _ = self.ident().unwrap_or_default();
        }
        let var = self.expect_ident()?;
        self.expect_punct("=")?;
        let from = self.parse_expr()?;
        self.expect_punct(";")?;
        // cond: strictly `var < EXPR` (the safe canonical form — ForNum is
        // ascending step +1, and a `continue` cannot skip the increment)
        let cvar = self.ident().unwrap_or_default();
        if cvar != var {
            return Err(self.hard("canonical for-loops only: `for (let i = A; i < B; i++)` — otherwise use while"));
        }
        if !self.eat_punct("<") {
            self.vi(
                sp,
                DiagCode::FrontSyntax,
                "only the ascending `i < B` loop condition is canonical",
                "for other shapes use a while loop with the increment at the body end",
            );
            self.skip_stmt();
            return Ok(FStmt {
                span: sp,
                kind: FStmtKind::While {
                    cond: self.dummy_expr(sp),
                    body: Vec::new(),
                },
            });
        }
        let to = self.parse_expr()?;
        self.expect_punct(";")?;
        // update: strictly step-1 (i++ / ++i / i += 1 / i = i + 1)
        let usp = self.sp();
        if self.eat_punct("++") {
            let _ = self.ident();
        } else if self.eat_punct("--") {
            let _ = self.ident();
            self.vi(
                usp,
                DiagCode::FrontSyntax,
                "descending loops are not canonical (the numeric for is step +1)",
                "rewrite as a while loop with the decrement at the body end",
            );
        } else if self.ident().is_some() {
            if self.eat_punct("++") {
                // i++ — canonical
            } else if self.eat_punct("--") {
                self.vi(
                    usp,
                    DiagCode::FrontSyntax,
                    "descending loops are not canonical (the numeric for is step +1)",
                    "rewrite as a while loop with the decrement at the body end",
                );
            } else if self.eat_punct("+=") {
                let step = self.parse_expr()?;
                let is_one = matches!(&step.kind, FExprKind::Lit(Lit { kind: LitKind::Int, text }) if text == "1");
                if !is_one {
                    self.vi(
                        usp,
                        DiagCode::FrontSyntax,
                        "only step-1 for-loops are canonical",
                        "use a while loop for other step sizes",
                    );
                }
            } else if self.eat_punct("=") {
                let _ = self.parse_expr()?; // `i = i + 1` tolerated
            }
        }
        self.expect_punct(")")?;
        let body = self.parse_body_block()?;
        Ok(FStmt { span: sp, kind: FStmtKind::ForNum { var, from, to, body } })
    }

    /// The `Lila.all(T)` / `Lila.All<T>()` argument of a for-of/foreach.
    fn parse_lila_all_arg(&mut self) -> Result<String, String> {
        if !self.eat_kw("Lila") {
            return Err(self.hard("for-of iterates Lila.all(EntityType)"));
        }
        self.expect_punct(".")?;
        let m = self.ident().unwrap_or_default();
        if m != "all" && m != "All" {
            return Err(self.hard("for-of iterates Lila.all(EntityType)"));
        }
        if self.eat_punct("<") {
            let t = self.expect_ident()?;
            self.expect_punct(">")?;
            self.expect_punct("(")?;
            if !self.at_punct(")") {
                let _ = self.expect_ident()?;
            }
            self.expect_punct(")")?;
            Ok(t)
        } else {
            self.expect_punct("(")?;
            let t = self.expect_ident()?;
            self.expect_punct(")")?;
            Ok(t)
        }
    }

    /// C# `foreach (var o in Lila.All<Orb>()) { ... }`
    fn parse_foreach_cs(&mut self, sp: Span) -> Result<FStmt, String> {
        self.bump(); // foreach
        self.expect_punct("(")?;
        while self.eat_any_kw(&["var", "const", "let", "each"]) {}
        let var = self.expect_ident()?;
        if !self.eat_kw("in") {
            return Err(self.hard("foreach (var x in Lila.All<T>())"));
        }
        let ty = self.parse_lila_all_arg()?;
        self.expect_punct(")")?;
        let body = self.parse_body_block()?;
        Ok(FStmt { span: sp, kind: FStmtKind::ForEnt { var, ty, body } })
    }

    // ---------------- expression statements & Lila.* statement forms ----------------

    fn parse_expr_or_special(&mut self, sp: Span) -> Result<FStmt, String> {
        // C# typed local?
        if self.lang == HostLang::CSharp {
            if let Some(s) = self.parse_typed_local(sp)? {
                return Ok(s);
            }
        }
        let e = self.parse_expr()?;
        let op = self.match_assign_op();
        if let Some(op) = op {
            match &e.kind {
                FExprKind::Ident(_) | FExprKind::Field { .. } | FExprKind::Index { .. } => {}
                _ => self.vi(
                    sp,
                    DiagCode::FrontSyntax,
                    "assignment target must be a variable, field, or array cell",
                    "LILA assignment addresses flat state — no rvalue targets",
                ),
            }
            let val = self.parse_expr()?;
            self.expect_punct(";")?;
            return Ok(FStmt { span: sp, kind: FStmtKind::Assign { target: e, op, expr: val } });
        }
        self.expect_punct(";")?;
        self.stmt_from_expr(e, sp)
    }

    fn match_assign_op(&mut self) -> Option<AssignKind> {
        let op = match self.peek() {
            Tok::Punct("=") => AssignKind::Set,
            Tok::Punct("+=") => AssignKind::Add,
            Tok::Punct("-=") => AssignKind::Sub,
            Tok::Punct("*=") => AssignKind::Mul,
            Tok::Punct("/=") => AssignKind::Div,
            Tok::Punct("%=") => AssignKind::Mod,
            Tok::Punct("&=") => AssignKind::And,
            Tok::Punct("|=") => AssignKind::Or,
            Tok::Punct("^=") => AssignKind::Xor,
            Tok::Punct("<<=") => AssignKind::Shl,
            Tok::Punct(">>=") => AssignKind::Shr,
            _ => return None,
        };
        self.bump();
        Some(op)
    }

    /// Convert a trailing expression-statement into a semantic statement:
    /// Lila.spawn/push/kill/... forms, Math.* calls, user helper calls.
    fn stmt_from_expr(&mut self, e: FExpr, sp: Span) -> Result<FStmt, String> {
        let kind = match e.kind {
            FExprKind::Call { name, args } => {
                let lower = name.to_ascii_lowercase();
                match lower.as_str() {
                    "spawn" => {
                        let (ty, fields) = self.take_spawn_args(args, sp);
                        FStmtKind::Spawn { ty, fields }
                    }
                    "push" => {
                        let (ty, fields) = self.take_spawn_args(args, sp);
                        FStmtKind::PoolPush { pool: ty, fields }
                    }
                    "kill" => {
                        let mut it = args.into_iter();
                        let target = it.next().unwrap_or_else(|| self.dummy_expr(sp));
                        FStmtKind::Kill(target)
                    }
                    "remove" => {
                        let mut it = args.into_iter();
                        let target = it.next().unwrap_or_else(|| self.dummy_expr(sp));
                        FStmtKind::PoolRemove(target)
                    }
                    "drawq" => {
                        let mut it = args.into_iter();
                        let arch = match it.next().map(|a| a.kind) {
                            Some(FExprKind::AtomRef(a)) => a,
                            _ => {
                                self.vi(
                                    sp,
                                    DiagCode::FrontSyntax,
                                    "drawq's first argument is the archetype atom (a string)",
                                    "Lila.drawq(\"orbs\", x, y, z, r, tok, rgba)",
                                );
                                "orbs".to_string()
                            }
                        };
                        FStmtKind::DrawQ { arch, args: it.collect() }
                    }
                    "text" | "drawtext" => {
                        let mut it = args.into_iter();
                        let atom = match it.next().map(|a| a.kind) {
                            Some(FExprKind::AtomRef(a)) => a,
                            _ => {
                                self.vi(sp, DiagCode::FrontSyntax, "draw_text's first argument is a string atom", "Lila.text(\"hud\", x, y, rgba)");
                                "hud".to_string()
                            }
                        };
                        FStmtKind::DrawText { atom, args: it.collect() }
                    }
                    "num" | "drawnum" => {
                        let mut it = args.into_iter();
                        let value = it.next().unwrap_or_else(|| self.dummy_expr(sp));
                        FStmtKind::DrawNum { value, args: it.collect() }
                    }
                    "cam3" => FStmtKind::Cam3(args),
                    "qpush" => {
                        let mut it = args.into_iter();
                        let name = match it.next().map(|a| a.kind) {
                            Some(FExprKind::Ident(n)) => n,
                            Some(FExprKind::AtomRef(n)) => n,
                            _ => {
                                self.vi(sp, DiagCode::FrontSyntax, "qpush(queue, value)", "declare it with Lila.queue(name, cap)");
                                "q".to_string()
                            }
                        };
                        let val = it.next().unwrap_or_else(|| self.dummy_expr(sp));
                        FStmtKind::QPush { name, val }
                    }
                    "spush" => {
                        let mut it = args.into_iter();
                        let name = match it.next().map(|a| a.kind) {
                            Some(FExprKind::Ident(n)) => n,
                            Some(FExprKind::AtomRef(n)) => n,
                            _ => {
                                self.vi(sp, DiagCode::FrontSyntax, "spush(stack, value)", "declare it with Lila.stack(name, cap)");
                                "s".to_string()
                            }
                        };
                        let val = it.next().unwrap_or_else(|| self.dummy_expr(sp));
                        FStmtKind::SPush { name, val }
                    }
                    // `x++;` / `x--;` — a real increment
                    "__inc" | "__dec" => {
                        let target = args.into_iter().next().unwrap_or_else(|| self.dummy_expr(sp));
                        FStmtKind::Assign {
                            target,
                            op: if lower == "__inc" { AssignKind::Add } else { AssignKind::Sub },
                            expr: FExpr {
                                span: sp,
                                kind: FExprKind::Lit(Lit { text: "1".into(), kind: LitKind::Int }),
                            },
                        }
                    }
                    // `xs.push(v)` on a module-level fixed array: store at
                    // the counter and step it, keeping the capacity bound
                    n if n.starts_with("__push:") => {
                        let arr = n.trim_start_matches("__push:").to_string();
                        let cap = self.arrays.get(&arr).map(|(_, c)| *c).unwrap_or(0);
                        let val = args.into_iter().next().unwrap_or_else(|| self.dummy_expr(sp));
                        let cnt = format!("{}_n", arr);
                        let cond = FExpr {
                            span: sp,
                            kind: FExprKind::Binary {
                                op: BOp::Lt,
                                lhs: Box::new(FExpr { span: sp, kind: FExprKind::Ident(cnt.clone()) }),
                                rhs: Box::new(FExpr {
                                    span: sp,
                                    kind: FExprKind::Lit(Lit { text: cap.to_string(), kind: LitKind::Int }),
                                }),
                            },
                        };
                        let store = FStmt {
                            span: sp,
                            kind: FStmtKind::Assign {
                                target: FExpr {
                                    span: sp,
                                    kind: FExprKind::Index {
                                        base: Box::new(FExpr { span: sp, kind: FExprKind::Ident(arr.clone()) }),
                                        idx: Box::new(FExpr { span: sp, kind: FExprKind::Ident(cnt.clone()) }),
                                    },
                                },
                                op: AssignKind::Set,
                                expr: val,
                            },
                        };
                        let step = FStmt {
                            span: sp,
                            kind: FStmtKind::Assign {
                                target: FExpr { span: sp, kind: FExprKind::Ident(cnt) },
                                op: AssignKind::Add,
                                expr: FExpr {
                                    span: sp,
                                    kind: FExprKind::Lit(Lit { text: "1".into(), kind: LitKind::Int }),
                                },
                            },
                        };
                        FStmtKind::If { cond, then: vec![store, step], els: Vec::new() }
                    }
                    "__nop" => FStmtKind::Nop { note: "dropped by the frontend".into() },
                    // a plain call statement — user helper or a Lila
                    // expression form used as a statement (the .lila
                    // checker is the semantic backstop, with host spans)
                    _ => FStmtKind::CallStmt { name, args },
                }
            }
            other => {
                self.vi(
                    sp,
                    DiagCode::FrontSyntax,
                    &format!("expression statement has no effect ({:?})", other),
                    "statements are calls, assignments, or control flow",
                );
                FStmtKind::CallStmt { name: "nop".into(), args: Vec::new() }
            }
        };
        Ok(FStmt { span: sp, kind })
    }

    fn dummy_expr(&self, sp: Span) -> FExpr {
        FExpr { span: sp, kind: FExprKind::Lit(Lit { text: "0".into(), kind: LitKind::Int }) }
    }

    /// Lila.spawn(Orb, { x: 1, y: 2 })  (TS)
    /// Lila.Spawn(new Orb { x = 1, y = 2 })  (C#)
    fn take_spawn_args(&mut self, args: Vec<FExpr>, sp: Span) -> (String, Vec<(String, FExpr)>) {
        let mut it = args.into_iter();
        match it.next().map(|a| a.kind) {
            Some(FExprKind::Ident(ty)) => {
                // TS form: second arg is the object literal
                let fields = match it.next().map(|a| a.kind) {
                    Some(FExprKind::Call { name, args }) if name == "__obj" => {
                        Self::obj_fields(args)
                    }
                    _ => Vec::new(),
                };
                (ty, fields)
            }
            Some(FExprKind::Call { name, args }) if name == "__new" => {
                // C# form: new Orb { ... } — flat (ty, name, val, name, val)
                let mut inner = args.into_iter();
                let ty = match inner.next().map(|a| a.kind) {
                    Some(FExprKind::Ident(t)) => t,
                    _ => String::new(),
                };
                let mut fields = Vec::new();
                while let Some(k) = inner.next() {
                    if let FExprKind::Ident(nm) = k.kind {
                        if let Some(v) = inner.next() {
                            fields.push((nm, v));
                        }
                    }
                }
                (ty, fields)
            }
            _ => {
                self.vi(
                    sp,
                    DiagCode::FrontSyntax,
                    "spawn needs the entity type and a field initializer",
                    "TS: Lila.spawn(Orb, { x: 1.0, y: 2.0 })   C#: Lila.Spawn(new Orb { x = 1.0, y = 2.0 })",
                );
                ("Enemy".to_string(), Vec::new())
            }
        }
    }

    fn obj_fields(args: Vec<FExpr>) -> Vec<(String, FExpr)> {
        let mut out = Vec::new();
        let mut it = args.into_iter();
        while let Some(k) = it.next() {
            if let FExprKind::Ident(name) = k.kind {
                if let Some(v) = it.next() {
                    out.push((name, v));
                }
            }
        }
        out
    }

    // ---------------- expressions ----------------

    fn parse_expr(&mut self) -> Result<FExpr, String> {
        self.parse_ternary()
    }

    fn parse_ternary(&mut self) -> Result<FExpr, String> {
        let cond = self.parse_binary(1)?;
        let sp = cond.span;
        if self.eat_punct("?") {
            let then = self.parse_expr()?;
            self.expect_punct(":")?;
            let els = self.parse_expr()?;
            return Ok(FExpr {
                span: sp,
                kind: FExprKind::Ternary { cond: Box::new(cond), then: Box::new(then), els: Box::new(els) },
            });
        }
        Ok(cond)
    }

    fn parse_binary(&mut self, min_prec: u8) -> Result<FExpr, String> {
        let mut lhs = self.parse_unary()?;
        loop {
            // closure syntax (TS `=>`, C# `->`) in ANY operator position is
            // a LAW-1 rejection — consume the body so recovery realigns
            if self.at_punct("=>") || self.at_punct("->") {
                let asp = self.sp();
                self.bump();
                let _ = self.parse_binary(1)?;
                self.vi(
                    asp,
                    DiagCode::Law1State,
                    "closures/lambdas are reference types — not in the deterministic subset",
                    "name the behavior: a helper fn is a first-class citizen and the checker proves its purity",
                );
                break;
            }
            let (op, prec) = match self.peek() {
                Tok::Punct("||") => (BOp::LOr, 1u8),
                Tok::Punct("&&") => (BOp::LAnd, 2),
                Tok::Punct("|") => (BOp::Or, 3),
                Tok::Punct("^") => (BOp::Xor, 4),
                Tok::Punct("&") => (BOp::And, 5),
                Tok::Punct("==") => (BOp::Eq, 6),
                // TS strict equality on LILA's number families is plain `==`:
                // there are no reference types to distinguish
                Tok::Punct("===") => (BOp::Eq, 6),
                Tok::Punct("!=") => (BOp::Ne, 6),
                Tok::Punct("!==") => (BOp::Ne, 6),
                Tok::Punct("<") => (BOp::Lt, 7),
                Tok::Punct(">") => (BOp::Gt, 7),
                Tok::Punct("<=") => (BOp::Le, 7),
                Tok::Punct(">=") => (BOp::Ge, 7),
                Tok::Punct("<<") => (BOp::Shl, 8),
                Tok::Punct(">>") => (BOp::Shr, 8),
                Tok::Punct("+") => (BOp::Add, 9),
                Tok::Punct("-") => (BOp::Sub, 9),
                Tok::Punct("*") => (BOp::Mul, 10),
                Tok::Punct("/") => (BOp::Div, 10),
                Tok::Punct("%") => (BOp::Mod, 10),
                _ => break,
            };
            if prec < min_prec {
                break;
            }
            self.bump();
            let rhs = self.parse_binary(prec + 1)?;
            let sp = lhs.span;
            lhs = FExpr {
                span: sp,
                kind: FExprKind::Binary { op, lhs: Box::new(lhs), rhs: Box::new(rhs) },
            };
        }
        Ok(lhs)
    }

    fn parse_unary(&mut self) -> Result<FExpr, String> {
        let sp = self.sp();
        if self.at_punct("++") || self.at_punct("--") {
            let inc = self.at_punct("++");
            self.bump();
            let e = self.parse_unary()?;
            return Ok(FExpr {
                span: sp,
                kind: FExprKind::Call {
                    name: if inc { "__inc".into() } else { "__dec".into() },
                    args: vec![e],
                },
            });
        }
        if self.eat_punct("-") {
            let e = self.parse_unary()?;
            return Ok(FExpr { span: sp, kind: FExprKind::Unary { op: UOp::Neg, expr: Box::new(e) } });
        }
        if self.eat_punct("!") {
            let e = self.parse_unary()?;
            return Ok(FExpr { span: sp, kind: FExprKind::Unary { op: UOp::Not, expr: Box::new(e) } });
        }
        if self.eat_punct("~") {
            self.vi(
                sp,
                DiagCode::FrontSyntax,
                "bitwise-NOT is not in the deterministic subset",
                "use ^ with an explicit mask (x ^ 0xFF...)",
            );
            let e = self.parse_unary()?;
            return Ok(e);
        }
        self.parse_postfix()
    }

    fn parse_postfix(&mut self) -> Result<FExpr, String> {
        let mut e = self.parse_primary()?;
        loop {
            let sp = self.sp();
            if self.eat_punct(".") {
                let name = self.expect_ident()?;
                if self.at_punct("(") {
                    // method call — Lila.* / Math.* / host object
                    let strings_ok = matches!(&e.kind, FExprKind::Ident(n) if n == "Lila" || n == "lila" || n == "liblila_dom_webgl" || n == "LilaDom" || n == "LilaWebGL" || n == "lila_dom" || n == "liblila_dom_canvas" || n == "LilaCanvas" || n == "liblila_dom_audio" || n == "LilaAudio" || n == "liblila_dom_input" || n == "LilaInput");
                    let args = self.parse_call_args(strings_ok)?;
                    e = self.convert_method_call(e, &name, args, sp)?;
                } else {
                    // `xs.length` on a module-level fixed array reads the
                    // counter the frontend owns (`xs_n`)
                    let counter = if name == "length" {
                        match &e.kind {
                            FExprKind::Ident(b) if self.arrays.contains_key(b) => {
                                Some(format!("{}_n", b))
                            }
                            _ => None,
                        }
                    } else {
                        None
                    };
                    e = match counter {
                        Some(c) => FExpr { span: e.span, kind: FExprKind::Ident(c) },
                        None => {
                            // C# `StaticClass.field` addresses the flat global.
                            let strip = matches!(&e.kind, FExprKind::Ident(b) if self.static_classes.contains(b) && self.static_members.contains(&name));
                            if strip {
                                FExpr { span: e.span, kind: FExprKind::Ident(name) }
                            } else {
                                FExpr {
                                    span: e.span,
                                    kind: FExprKind::Field { base: Box::new(e), name },
                                }
                            }
                        }
                    };
                }
            } else if self.eat_punct("[") {
                let idx = self.parse_expr()?;
                self.expect_punct("]")?;
                e = FExpr {
                    span: e.span,
                    kind: FExprKind::Index { base: Box::new(e), idx: Box::new(idx) },
                };
            } else if self.at_punct("++") || self.at_punct("--") {
                // `j++;` / `a[i]--;` — a real increment: the statement
                // lowering turns __inc/__dec into `x = x + 1`
                let inc = self.at_punct("++");
                self.bump();
                e = FExpr {
                    span: e.span,
                    kind: FExprKind::Call {
                        name: if inc { "__inc".into() } else { "__dec".into() },
                        args: vec![e],
                    },
                };
            } else {
                break;
            }
        }
        Ok(e)
    }

    fn parse_call_args(&mut self, strings_ok: bool) -> Result<Vec<FExpr>, String> {
        self.expect_punct("(")?;
        let mut args = Vec::new();
        while !self.at_punct(")") {
            if strings_ok && self.at_punct("{") {
                // TS spawn/push object literal second arg
                args.push(self.parse_object_literal()?);
            } else if strings_ok && matches!(self.peek(), Tok::Str(_)) {
                // string args in Lila.* calls are compile-time atoms
                let sp = self.sp();
                if let Tok::Str(s) = self.bump() {
                    args.push(FExpr { span: sp, kind: FExprKind::AtomRef(s) });
                }
            } else {
                args.push(self.parse_expr()?);
            }
            if !self.eat_punct(",") {
                break;
            }
        }
        self.expect_punct(")")?;
        Ok(args)
    }

    /// `{ x: 1.0, y: 2.0 }` (TS `:` / C# `=` inside new-exprs) — lowered
    /// into the marker call `__obj([Ident(x), v, ...])`.
    fn parse_object_literal(&mut self) -> Result<FExpr, String> {
        let sp = self.sp();
        self.expect_punct("{")?;
        let mut flat: Vec<FExpr> = Vec::new();
        while !self.at_punct("}") {
            let key = match self.peek().clone() {
                Tok::Ident(k) => {
                    self.bump();
                    k
                }
                Tok::Str(k) => {
                    self.bump();
                    k
                }
                other => return Err(self.hard(&format!("object literal key expected, found {:?}", other))),
            };
            if !self.eat_punct(":") && !self.eat_punct("=") {
                return Err(self.hard("expected ':' (or '=') in field initializer"));
            }
            let val = self.parse_expr()?;
            flat.push(FExpr { span: sp, kind: FExprKind::Ident(key) });
            flat.push(val);
            if !self.eat_punct(",") {
                break;
            }
        }
        self.expect_punct("}")?;
        Ok(FExpr { span: sp, kind: FExprKind::Call { name: "__obj".into(), args: flat } })
    }

    fn parse_primary(&mut self) -> Result<FExpr, String> {
        let sp = self.sp();
        match self.peek().clone() {
            Tok::Int(t) => {
                self.bump();
                Ok(FExpr { span: sp, kind: FExprKind::Lit(Lit { text: t, kind: LitKind::Int }) })
            }
            Tok::Float(t) => {
                self.bump();
                Ok(FExpr { span: sp, kind: FExprKind::Lit(Lit { text: t, kind: LitKind::Fix }) })
            }
            Tok::Str(s) => {
                self.bump();
                // A bare string in general expression position is a LAW-1
                // violation (the strings_ok path in parse_call_args handles
                // the legitimate Lila.* atom arguments before this fires).
                self.vi(
                    sp,
                    DiagCode::Law1State,
                    "runtime strings do not exist in LILA — strings are compile-time atoms",
                    "Lila.key(\"left\") / Lila.drawq(\"orbs\", ...) take strings; plain expressions take numbers",
                );
                Ok(FExpr { span: sp, kind: FExprKind::AtomRef(s) })
            }
            Tok::Ident(id) if id == "new" => self.parse_new_expr(sp),
            Tok::Ident(id) => self.parse_ident_expr(id, sp),
            Tok::Template(raw) => {
                self.bump();
                let _ = raw;
                self.vi(
                    sp,
                    DiagCode::Law1State,
                    "a template literal builds runtime text — LILA has no runtime strings",
                    "text is a compile-time atom: `Lila.textSource(\"hud\", \"SCORE\")` then `Lila.text(\"hud\", x, y, rgba)`; numbers go through `Lila.num(value, x, y, rgba)`",
                );
                Ok(FExpr { span: sp, kind: FExprKind::Call { name: "__tpl".into(), args: Vec::new() } })
            }
            Tok::Punct("(") => {
                // `(x: number) => ...` — catch the closure BEFORE the
                // parenthesised-expression path turns it into a syntax error
                if self.arrow_ahead() {
                    self.reject_arrow(sp)?;
                    return Ok(self.dummy_expr(sp));
                }
                self.bump();
                let e = self.parse_expr()?;
                self.expect_punct(")")?;
                Ok(e)
            }
            Tok::Punct("{") => self.parse_object_literal(),
            Tok::Punct("[") => {
                // an array literal — legal ONLY as a module-level fixed array
                // (`const xs = [1, 2, 3];`), which becomes `arr fixed[3] xs`
                self.bump();
                let mut items = Vec::new();
                while !self.at_punct("]") {
                    items.push(self.parse_expr()?);
                    if !self.eat_punct(",") {
                        break;
                    }
                }
                self.expect_punct("]")?;
                Ok(FExpr { span: sp, kind: FExprKind::Call { name: "__arr".into(), args: items } })
            }
            other => Err(self.hard(&format!("expected expression, found {:?}", other))),
        }
    }

    /// Skip a balanced `< ... >` generic argument list whose opening `<`
    /// has ALREADY been consumed (depth starts at 1).
    fn skip_generics_rest(&mut self) {
        let mut depth = 1;
        while depth > 0 {
            match self.peek() {
                Tok::Eof => return,
                Tok::Punct("<") => {
                    depth += 1;
                    self.bump();
                }
                Tok::Punct(">") => {
                    depth -= 1;
                    self.bump();
                }
                _ => {
                    self.bump();
                }
            }
        }
    }

    /// C# `new`-expression: spawn/push initializer, array literal, or a
    /// module-level constructor call. Runtime allocation stays rejected.
    fn parse_new_expr(&mut self, sp: Span) -> Result<FExpr, String> {
        self.bump(); // new
        let ty = self.expect_ident()?;
        // `new fixed[] { ... }` / `new fixed[4] { ... }` — a fixed array literal
        if self.eat_punct("[") {
            if !self.at_punct("]") {
                let _ = self.parse_expr();
            }
            self.expect_punct("]")?;
            let items = self.cs_array_items(sp)?;
            return Ok(FExpr { span: sp, kind: FExprKind::Call { name: "__arr".into(), args: items } });
        }
        let heap = |p: &mut P, sp: Span, ty: &str| {
            p.vi(
                sp,
                DiagCode::Law3Collections,
                &format!("`new {}()` inside a function allocates at runtime — LILA state is flat, fixed and snapshot-safe", ty),
                "use Lila.spawn(Type, { field: value }) for a pooled row, or build the instance once at module level: `const p = new Type(...)`",
            );
        };
        if self.eat_punct("<") {
            self.skip_generics_rest();
            if self.at_punct("(") {
                let _ = self.parse_call_args(false)?;
                heap(self, sp, &ty);
                return Ok(self.dummy_expr(sp));
            }
        }
        if self.at_punct("(") {
            let args = self.parse_call_args(false)?;
            if self.in_module_var {
                // `const p = new Player(1, 2);` -> flat globals + helpers
                let ty_expr = FExpr { span: sp, kind: FExprKind::Ident(ty) };
                return Ok(FExpr {
                    span: sp,
                    kind: FExprKind::Call {
                        name: "__newargs".into(),
                        args: std::iter::once(ty_expr).chain(args).collect(),
                    },
                });
            }
            heap(self, sp, &ty);
            return Ok(self.dummy_expr(sp));
        }
        let fields = if self.at_punct("{") {
            let obj = self.parse_object_literal()?;
            match obj.kind {
                FExprKind::Call { name, args } if name == "__obj" => args,
                _ => Vec::new(),
            }
        } else {
            Vec::new()
        };
        let ty_expr = FExpr { span: sp, kind: FExprKind::Ident(ty) };
        Ok(FExpr {
            span: sp,
            kind: FExprKind::Call { name: "__new".into(), args: std::iter::once(ty_expr).chain(fields).collect() },
        })
    }

    fn skip_brackets(&mut self) {
        if self.eat_punct("[") {
            let mut depth = 1;
            while depth > 0 {
                match self.peek() {
                    Tok::Eof => return,
                    Tok::Punct("[") => {
                        depth += 1;
                        self.bump();
                    }
                    Tok::Punct("]") => {
                        depth -= 1;
                        self.bump();
                    }
                    _ => {
                        self.bump();
                    }
                }
            }
        }
    }

    /// An identifier-led expression: keyword literals, blocked roots,
    /// calls, plain idents.
    fn parse_ident_expr(&mut self, id: String, sp: Span) -> Result<FExpr, String> {
        if id == "this" {
            self.bump();
            return Ok(FExpr { span: sp, kind: FExprKind::Ident("__this".into()) });
        }
        match id.as_str() {
            "true" | "false" => {
                self.bump();
                return Ok(FExpr {
                    span: sp,
                    kind: FExprKind::Lit(Lit { text: id, kind: LitKind::Bool }),
                });
            }
            "null" | "undefined" => {
                self.bump();
                self.vi(
                    sp,
                    DiagCode::Law1State,
                    &format!("`{}` — LILA state is always concrete (no nullable references)", id),
                    "declare the field with a default; the zero row IS the null state",
                );
                return Ok(self.dummy_expr(sp));
            }
            _ => {}
        }
        // Slice 2: Date.now() / performance.now() are intercepted into the
        // fixed tick clock in convert_method_call; let the root through so
        // the dotted call reaches it. Any other use is rejected loudly there.
        if self.lang == HostLang::TypeScript && (id == "Date" || id == "performance") {
            self.bump();
            return Ok(FExpr { span: sp, kind: FExprKind::Ident(id) });
        }
        if self.lang == HostLang::CSharp && id == "Lua" {
            return Err(self.cs_error(
                sp,
                "E_CS_LUA_MIX",
                "host C# and Lua cannot be mixed in one cart",
                "compile the Lua behaviour in its own .lua cart, or write the behaviour in C# — one cart has one front end",
            ));
        }
        // blocked host roots — ANY use is a LAW-2 rejection
        if let Some((why, hint)) = math_map::blocked_root(self.lang, &id) {
            self.bump();
            self.vi(sp, DiagCode::Law2Numbers, &format!("non-deterministic host API: {}", why), hint);
            return Ok(FExpr { span: sp, kind: FExprKind::Ident("__blocked".into()) });
        }
        self.bump();
        if self.at_punct("(") {
            let args = self.parse_call_args(false)?;
            return Ok(FExpr { span: sp, kind: FExprKind::Call { name: id, args } });
        }
        Ok(FExpr { span: sp, kind: FExprKind::Ident(id) })
    }

    /// A method call `recv.name(args)`: map Lila.*/Math.* onto the IR,
    /// reject everything else with LAW-1 guidance.
    fn convert_method_call(
        &mut self,
        recv: FExpr,
        name: &str,
        args: Vec<FExpr>,
        sp: Span,
    ) -> Result<FExpr, String> {
        let recv_name = match &recv.kind {
            FExprKind::Ident(n) => n.clone(),
            _ => {
                self.vi(
                    sp,
                    DiagCode::Law1State,
                    "method calls on values — reference semantics are not in the deterministic subset",
                    "call free functions (helpers) or the Lila.* / Math.* API",
                );
                return Ok(self.dummy_expr(sp));
            }
        };
        match recv_name.as_str() {
            "__blocked" => Ok(self.dummy_expr(sp)), // root already reported
            "Lila" | "lila" => self.convert_lila_expr_call(name, args, sp),
            "liblila_dom_webgl" | "LilaDom" | "LilaWebGL" | "lila_dom" => self.convert_dom_call(name, args, sp),
            "liblila_dom_canvas" | "LilaCanvas" => self.convert_dom_aux_call("canvas", name, args, sp),
            "liblila_dom_audio" | "LilaAudio" => self.convert_dom_aux_call("audio", name, args, sp),
            "liblila_dom_input" | "LilaInput" => self.convert_dom_aux_call("input", name, args, sp),
            "liblila_sim" | "LilaSim" => {
                let lower = name.to_ascii_lowercase();
                let mapped = match lower.as_str() {
                    "seed" => "sim_seed",
                    "random" => "sim_random",
                    "rngu32" => "sim_rng_u32",
                    "dt" => "sim_dt",
                    "elapsed" => "sim_elapsed",
                    "nowms" => "sim_now_ms",
                    "sin" => "sim_sin",
                    "cos" => "sim_cos",
                    "atan2" => "sim_atan2",
                    "exp" => "sim_exp",
                    "pow" => "sim_pow",
                    "gridcircle" => "sim_grid_circle",
                    "gridbox" => "sim_grid_box",
                    "astar" => "astar",
                    _ => "",
                };
                if mapped.is_empty() {
                    self.vi(sp, DiagCode::FrontSyntax, &format!("liblila_sim.{} is not a deterministic simulation API", name),
                        "use seed/random/rngU32/dt/elapsed/nowMs/sin/cos/atan2/exp/pow/gridCircle/gridBox/astar");
                    return Ok(self.dummy_expr(sp));
                }
                Ok(FExpr { span: sp, kind: FExprKind::Call { name: mapped.into(), args } })
            }
            "Date" | "date" | "performance" => {
                if name == "now" && args.is_empty() {
                    return Ok(FExpr { span: sp, kind: FExprKind::Call { name: "sim_now_ms".into(), args: Vec::new() } });
                }
                self.vi(
                    sp,
                    DiagCode::Law2Numbers,
                    &format!("{}.{} is not intercepted — only Date.now()/performance.now() map to the fixed tick clock", recv_name, name),
                    "schedule from the fixed 60 Hz clock (Date.now/performance.now), never a host clock",
                );
                Ok(self.dummy_expr(sp))
            }
            "Math" | "math" => {
                let lower = name.to_ascii_lowercase();
                if self.lang == HostLang::CSharp {
                    let call = |sp: Span, n: &str, a: Vec<FExpr>| FExpr {
                        span: sp,
                        kind: FExprKind::Call { name: n.into(), args: a },
                    };
                    match lower.as_str() {
                        "sin" | "cos" if args.len() == 1 => {
                            let a = args.into_iter().next().unwrap();
                            let is_ang = matches!(&a.kind, FExprKind::Call { name: n, .. } if n == "ang");
                            let a = if is_ang { a } else { call(sp, "ang", vec![a]) };
                            return Ok(call(sp, if lower == "sin" { "sin" } else { "cos" }, vec![a]));
                        }
                        "sqrt" if args.len() == 1 => {
                            // Q24.8 path: the deterministic software root
                            let x = call(sp, "f32", args);
                            let r = call(sp, "fsqrt", vec![x]);
                            return Ok(call(sp, "fixed", vec![r]));
                        }
                        "pow" if args.len() == 2 => {
                            let mut it = args.into_iter();
                            let base = it.next().unwrap();
                            let exp = it.next().unwrap();
                            if let FExprKind::Lit(Lit { kind: LitKind::Int, text }) = &exp.kind {
                                if let Ok(n) = text.parse::<u32>() {
                                    if n <= 8 {
                                        if n == 0 {
                                            return Ok(FExpr { span: sp, kind: FExprKind::Lit(Lit { text: "1.0".into(), kind: LitKind::Fix }) });
                                        }
                                        let mut acc = base.clone();
                                        for _ in 1..n {
                                            acc = FExpr {
                                                span: sp,
                                                kind: FExprKind::Binary { op: BOp::Mul, lhs: Box::new(acc), rhs: Box::new(base.clone()) },
                                            };
                                        }
                                        return Ok(acc);
                                    }
                                }
                            }
                            self.vi(
                                sp,
                                DiagCode::Law2Numbers,
                                "Math.Pow needs a whole-number exponent 0..8 known at compile time",
                                "write the product (`x * x * x`), or precompute into a table — the fixed path has no runtime pow",
                            );
                            return Ok(self.dummy_expr(sp));
                        }
                        "hypot" if args.len() >= 2 => {
                            let mut it = args.into_iter();
                            let first = it.next().unwrap();
                            let mut acc = FExpr {
                                span: sp,
                                kind: FExprKind::Binary { op: BOp::Mul, lhs: Box::new(first.clone()), rhs: Box::new(first) },
                            };
                            for a in it {
                                let sq = FExpr {
                                    span: sp,
                                    kind: FExprKind::Binary { op: BOp::Mul, lhs: Box::new(a.clone()), rhs: Box::new(a) },
                                };
                                acc = FExpr {
                                    span: sp,
                                    kind: FExprKind::Binary { op: BOp::Add, lhs: Box::new(acc), rhs: Box::new(sq) },
                                };
                            }
                            let x = call(sp, "f32", vec![acc]);
                            let r = call(sp, "fsqrt", vec![x]);
                            return Ok(call(sp, "fixed", vec![r]));
                        }
                        _ => {}
                    }
                }
                // Slice 2: Math.random routes to liblila_sim SplitMix64.
                if lower == "random" {
                    if !args.is_empty() {
                        self.vi(sp, DiagCode::FrontSyntax, "Math.random takes no arguments", "call Math.random() with no arguments");
                    }
                    return Ok(FExpr { span: sp, kind: FExprKind::Call { name: "sim_random".into(), args: Vec::new() } });
                }
                // Slice 2: Math.pow routes to the deterministic FMA polynomial.
                if lower == "pow" {
                    if args.len() != 2 {
                        self.vi(sp, DiagCode::FrontSyntax, "Math.pow(base, exp) takes two arguments", "pass both operands: Math.pow(x, y)");
                        return Ok(self.dummy_expr(sp));
                    }
                    return Ok(FExpr { span: sp, kind: FExprKind::Call { name: "pow".into(), args } });
                }
                // min/max in LILA are binary: fold three or more arguments
                if (lower == "min" || lower == "max") && args.len() >= 2 {
                    let kw = if lower == "min" { "min" } else { "max" };
                    let mut it = args.into_iter();
                    let mut acc = it.next().unwrap_or_else(|| self.dummy_expr(sp));
                    for a in it {
                        acc = call(sp, kw, vec![acc, a]);
                    }
                    return Ok(acc);
                }
                if (lower == "min" || lower == "max") && args.len() < 2 {
                    self.vi(
                        sp,
                        DiagCode::Law2Numbers,
                        &format!("Math.{} needs at least two arguments", lower),
                        "write both values: `Math.min(a, b)` — three or more are folded into pairs",
                    );
                    return Ok(self.dummy_expr(sp));
                }
                match math_map::map_math_member(name) {
                    Some(math_map::MathOutcome::Map(intr)) => Ok(FExpr {
                        span: sp,
                        kind: FExprKind::Call { name: intr.to_string(), args },
                    }),
                    Some(math_map::MathOutcome::Block { why, hint }) => {
                        self.vi(sp, DiagCode::Law2Numbers, &format!("Math.{}: {}", name, why), hint);
                        Ok(self.dummy_expr(sp))
                    }
                    None => {
                        self.vi(
                            sp,
                            DiagCode::Law2Numbers,
                            &format!("Math.{} is not a tracked deterministic intrinsic", name),
                            "the LUT set is sin/cos/abs/min/max/floor/ceil/round — anything richer must be precomputed",
                        );
                        Ok(self.dummy_expr(sp))
                    }
                }
            }
            _ => {
                // `xs.push(v)` on a module-level fixed array: store at the
                // counter and step it (bounded by the capacity)
                if name == "push" && self.arrays.contains_key(&recv_name) {
                    return Ok(FExpr {
                        span: sp,
                        kind: FExprKind::Call {
                            name: format!("__push:{}", recv_name),
                            args,
                        },
                    });
                }
                // a call on an instance (`player.move(...)`, `this.hurt(1)`):
                // resolved to a flat helper by finalize_classes — a receiver
                // that is NOT a declared instance is rejected there with a
                // plain-words fix
                Ok(FExpr {
                    span: sp,
                    kind: FExprKind::Call {
                        name: format!("__m:{}.{}", recv_name, name),
                        args,
                    },
                })
            }
        }
    }

    /// Expression-position Lila.* API. Statement forms (spawn/push/...)
    /// pass through as plain calls — stmt_from_expr converts them; if one
    /// lands in a VALUE position, the .lila checker is the loud backstop
    /// (with host-mapped spans).
    /// Slice 4: liblila_dom_webgl WebGL shim -> native DOM intrinsics. GLSL
    /// sources are compiled at compile time (named E_GLSL_* errors); the
    /// lowered Mosaic node packets become the hidden __dom_prog array.
    fn convert_dom_call(&mut self, name: &str, mut args: Vec<FExpr>, sp: Span) -> Result<FExpr, String> {
        let lower = name.to_ascii_lowercase();
        let int_lit = |v: u32| FExpr {
            span: sp,
            kind: FExprKind::Lit(Lit { text: v.to_string(), kind: LitKind::Int }),
        };
        let call = |n: &str, a: Vec<FExpr>| FExpr { span: sp, kind: FExprKind::Call { name: n.into(), args: a } };
        let need = |what: &str, n: usize| -> Result<(), String> {
            if args.len() != n {
                Err(format!("liblila_dom_webgl.{}: {} takes {} arg(s), got {}", name, what, n, args.len()))
            } else { Ok(()) }
        };
        match lower.as_str() {
            "createshader" => { need("createShader", 1)?; Ok(call("dom_create_shader", args)) }
            "shadersource" => {
                need("shaderSource", 2)?;
                let src = match &args[1].kind {
                    FExprKind::AtomRef(s) => s.clone(),
                    _ => return Err("E_DOM_UNSUPPORTED: shaderSource(shader, source) needs a string literal GLSL source".into()),
                };
                let mut reg = std::mem::take(&mut self.dom_reg);
                let compiled = crate::opt::glsl::compile_shader(&src, None, &mut reg);
                self.dom_reg = reg;
                let compiled = compiled.map_err(|e| format!("error[{}]: {}", e.split(':').next().unwrap_or("E_GLSL"), e))?;
                let base = self.dom_prog_words.len() as u32;
                if base + compiled.node_words.len() as u32 > 4000 {
                    return Err("E_GLSL_UNSUPPORTED: total shader node program exceeds 4000 words".into());
                }
                if !self.dom_used {
                    self.dom_used = true;
                }
                self.dom_prog_words.extend_from_slice(&compiled.node_words);
                Ok(call("dom_shader_source", vec![args[0].clone(), int_lit(base)]))
            }
            "compileshader" => { need("compileShader", 1)?; Ok(call("dom_compile_shader", args)) }
            "createprogram" => { need("createProgram", 0)?; Ok(call("dom_create_program", args)) }
            "attachshader" => { need("attachShader", 2)?; Ok(call("dom_attach_shader", args)) }
            "linkprogram" => { need("linkProgram", 1)?; Ok(call("dom_link_program", args)) }
            "useprogram" => { need("useProgram", 1)?; Ok(call("dom_use_program", args)) }
            "getattriblocation" => {
                need("getAttribLocation", 2)?;
                let an = match &args[1].kind {
                    FExprKind::AtomRef(s) => s.clone(),
                    _ => return Err("E_GLSL_UNSUPPORTED: getAttribLocation needs an attribute name string literal".into()),
                };
                let slot = self.dom_reg.attr_slot(&an).map_err(|e| e.to_string())?;
                for i in 0..self.dom_reg.attributes.len() { if self.dom_reg.attributes[i] == an { return Ok(call("dom_get_attrib_location", vec![args[0].clone(), int_lit(i as u32)])); } }
                Ok(call("dom_get_attrib_location", vec![args[0].clone(), int_lit(slot as u32)]))
            }
            "getuniformlocation" => {
                need("getUniformLocation", 2)?;
                let un = match &args[1].kind {
                    FExprKind::AtomRef(s) => s.clone(),
                    _ => return Err("E_GLSL_UNSUPPORTED: getUniformLocation needs a uniform name string literal".into()),
                };
                let slot = self.dom_reg.uniforms.iter().position(|(n, _)| *n == un)
                    .ok_or_else(|| format!("E_GLSL_UNSUPPORTED: uniform '{}' is not declared in any compiled shader", un))?;
                Ok(call("dom_get_uniform_location", vec![args[0].clone(), int_lit(slot as u32)]))
            }
            "enablevertexattribarray" => { need("enableVertexAttribArray", 1)?; Ok(call("dom_enable_vertex_attrib_array", args)) }
            "vertexattribpointer" => { need("vertexAttribPointer", 6)?; Ok(call("dom_vertex_attrib_pointer", args)) }
            "uniformmatrix4fv" => {
                need("uniformMatrix4fv", 3)?;
                match &args[2].kind {
                    FExprKind::Ident(g) if self.arrays.contains_key(g) => {}
                    _ => return Err("E_DOM_UNSUPPORTED: uniformMatrix4fv needs a global fixed array as its 3rd argument".into()),
                }
                Ok(call("dom_uniform_matrix4fv", args))
            }
            "uniform3f" => { need("uniform3f", 4)?; Ok(call("dom_uniform3f", args)) }
            "uniform4f" => { need("uniform4f", 5)?; Ok(call("dom_uniform4f", args)) }
            "uniform1f" => { need("uniform1f", 2)?; Ok(call("dom_uniform1f", args)) }
            "uniform1i" => { need("uniform1i", 2)?; Ok(call("dom_uniform1i", args)) }
            "drawelements" => { need("drawElements", 4)?; Ok(call("dom_draw_elements", args)) }
            "drawarrays" => { need("drawArrays", 3)?; Ok(call("dom_draw_arrays", args)) }
            "viewport" => { need("viewport", 4)?; Ok(call("dom_viewport", args)) }
            "clearcolor" => { need("clearColor", 4)?; Ok(call("dom_clear_color", args)) }
            "clear" => { need("clear", 1)?; Ok(call("dom_clear", args)) }
            "enable" => { need("enable", 1)?; args.push(int_lit(1)); Ok(call("dom_cap", args)) }
            "disable" => { need("disable", 1)?; args.push(int_lit(0)); Ok(call("dom_cap", args)) }
            "bindbuffer" => { need("bindBuffer", 2)?; Ok(call("dom_bind_buffer", args)) }
            "createbuffer" => { need("createBuffer", 0)?; Ok(call("dom_create_buffer", args)) }
            "bufferdata" => {
                need("bufferData", 3)?;
                match &args[1].kind {
                    FExprKind::Ident(g) if self.arrays.contains_key(g) => {}
                    _ => return Err("E_DOM_UNSUPPORTED: bufferData needs a global fixed array as its 2nd argument".into()),
                }
                Ok(call("dom_buffer_data", args))
            }
            "present" => { need("present", 0)?; Ok(call("dom_present", args)) }
            _ => Err(format!("E_DOM_UNSUPPORTED: liblila_dom_webgl.{} is not a supported WebGL call", name)),
        }
    }

    fn inject_dom_arrays(&mut self) {
        if !self.dom_used { return; }
        let sp = Span::default();
        let mut st = FieldIr::new("__dom_state", FieldTy::Fixed, sp);
        st.arr = Some(16384);
        self.globals.push(st);
        let mut pr = FieldIr::new("__dom_prog", FieldTy::Fixed, sp);
        pr.arr = Some(4096);
        self.globals.push(pr);
        if self.dom_aux_used {
            let mut ax = FieldIr::new("__dom_aux", FieldTy::Fixed, sp);
            ax.arr = Some(11264);
            self.globals.push(ax);
        }
        let st_arr = FExpr { span: sp, kind: FExprKind::Ident("__dom_prog".into()) };
        for (i, w) in self.dom_prog_words.iter().enumerate() {
            let target = FExpr {
                span: sp,
                kind: FExprKind::Index {
                    base: Box::new(st_arr.clone()),
                    idx: Box::new(FExpr { span: sp, kind: FExprKind::Lit(Lit { text: i.to_string(), kind: LitKind::Int }) }),
                },
            };
            let val = FExpr {
                span: sp,
                kind: FExprKind::Lit(Lit { text: crate::opt::glsl::lit_f32(*w), kind: LitKind::Fix }),
            };
            self.array_inits.push(FStmt { span: sp, kind: FStmtKind::Assign { target, op: AssignKind::Set, expr: val } });
        }
    }

    /// Slice 5: liblila_dom Canvas2D/WebAudio/Input shim calls -> native DOM
    /// intrinsics (DOM_OP selectors 26..64 over the hidden __dom_aux array).
    fn convert_dom_aux_call(&mut self, kind: &str, name: &str, args: Vec<FExpr>, sp: Span) -> Result<FExpr, String> {
        let lower = name.to_ascii_lowercase();
        let int_lit = |v: u32| FExpr {
            span: sp,
            kind: FExprKind::Lit(Lit { text: v.to_string(), kind: LitKind::Int }),
        };
        let call = |n: &str, a: Vec<FExpr>| FExpr { span: sp, kind: FExprKind::Call { name: n.into(), args: a } };
        let need = |what: &str, n: usize| -> Result<(), String> {
            if args.len() != n {
                Err(format!("liblila_dom_{}.{}: {} takes {} arg(s), got {}", kind, name, what, n, args.len()))
            } else { Ok(()) }
        };
        let key_code = |a: &FExpr| -> Result<u32, String> {
            let s = match &a.kind {
                FExprKind::AtomRef(s) => s.to_ascii_lowercase(),
                _ => return Err(format!("E_DOM_UNSUPPORTED: liblila_dom_input.{} needs a string literal key name", name)),
            };
            match s.as_str() {
                "left" => Ok(0), "right" => Ok(1), "up" => Ok(2), "down" => Ok(3),
                "fire" | "action" => Ok(4), "jump" => Ok(5), "a" => Ok(6), "b" => Ok(7),
                "start" | "enter" => Ok(8), "select" | "shift" => Ok(9),
                _ => Err(format!("E_DOM_UNSUPPORTED: liblila_dom_input.{} unknown key '{}'", name, s)),
            }
        };
        let map: &str = match kind {
            "canvas" => match lower.as_str() {
                "clear" => { need("clear", 4)?; "dom_canvas_clear" },
                "setfill" => { need("setFill", 4)?; "dom_canvas_set_fill" },
                "setstroke" => { need("setStroke", 4)?; "dom_canvas_set_stroke" },
                "fillrect" => { need("fillRect", 4)?; "dom_canvas_fill_rect" },
                "strokerect" => { need("strokeRect", 4)?; "dom_canvas_stroke_rect" },
                "filltext" => {
                    need("fillText", 3)?;
                    let text = match &args[0].kind {
                        FExprKind::AtomRef(s) => s.clone(),
                        _ => return Err("E_DOM_UNSUPPORTED: liblila_dom_canvas.fillText(text, x, y) needs a string literal text".into()),
                    };
                    let bytes = text.as_bytes();
                    let base = self.dom_prog_words.len() as u32;
                    if base + 1 + bytes.len() as u32 > 4000 {
                        return Err("E_DOM_UNSUPPORTED: total shader/text program exceeds 4000 words".into());
                    }
                    self.dom_prog_words.push(bytes.len() as f32);
                    for b in bytes { self.dom_prog_words.push(*b as f32); }
                    self.dom_used = true;
                    self.dom_aux_used = true;
                    return Ok(call("dom_canvas_fill_text", vec![
                        args[1].clone(), args[2].clone(), int_lit(base),
                    ]));
                }
                "arc" => { need("arc", 5)?; "dom_canvas_arc" },
                "roundrect" => { need("roundRect", 5)?; "dom_canvas_round_rect" },
                "createlineargradient" => { need("createLinearGradient", 4)?; "dom_canvas_create_linear_gradient" },
                "createradialgradient" => { need("createRadialGradient", 6)?; "dom_canvas_create_radial_gradient" },
                "addcolorstop" => { need("addColorStop", 6)?; "dom_canvas_add_color_stop" },
                "setfillgradient" => { need("setFillGradient", 1)?; "dom_canvas_set_fill_gradient" },
                "save" => { need("save", 0)?; "dom_canvas_save" },
                "restore" => { need("restore", 0)?; "dom_canvas_restore" },
                "translate" => { need("translate", 2)?; "dom_canvas_translate" },
                "scale" => { need("scale", 2)?; "dom_canvas_scale" },
                "rotate" => { need("rotate", 1)?; "dom_canvas_rotate" },
                "present" => { need("present", 0)?; "dom_canvas_present" },
                _ => return Err(format!("E_DOM_UNSUPPORTED: liblila_dom_canvas.{} is not a supported Canvas2D call", name)),
            },
            "audio" => match lower.as_str() {
                "creategain" => { need("createGain", 0)?; "dom_audio_create_gain" },
                "createoscillator" => { need("createOscillator", 0)?; "dom_audio_create_oscillator" },
                "createbuffersource" => { need("createBufferSource", 0)?; "dom_audio_create_buffer_source" },
                "setgain" => { need("setGain", 2)?; "dom_audio_set_gain" },
                "setfrequency" => { need("setFrequency", 2)?; "dom_audio_set_frequency" },
                "setwaveform" => { need("setWaveform", 2)?; "dom_audio_set_waveform" },
                "setbuffer" => {
                    need("setBuffer", 2)?;
                    match &args[1].kind {
                        FExprKind::Ident(g) if self.arrays.contains_key(g) => {}
                        _ => return Err("E_DOM_UNSUPPORTED: liblila_dom_audio.setBuffer(node, data) needs a global fixed array".into()),
                    }
                    "dom_audio_set_buffer"
                }
                "connect" => { need("connect", 2)?; "dom_audio_connect" },
                "start" => { need("start", 2)?; "dom_audio_start" },
                "stop" => { need("stop", 2)?; "dom_audio_stop" },
                "destination" => { need("destination", 0)?; "dom_audio_destination" },
                "render" => { need("render", 0)?; "dom_audio_render" },
                _ => return Err(format!("E_DOM_UNSUPPORTED: liblila_dom_audio.{} is not a supported WebAudio call", name)),
            },
            "input" => match lower.as_str() {
                "beginframe" => { need("beginFrame", 0)?; "dom_input_begin_frame" },
                "keydown" => { need("keyDown", 1)?; let k = key_code(&args[0])?; self.dom_used = true; self.dom_aux_used = true; return Ok(call("dom_input_key_down", vec![int_lit(k)])); },
                "keypressed" => { need("keyPressed", 1)?; let k = key_code(&args[0])?; self.dom_used = true; self.dom_aux_used = true; return Ok(call("dom_input_key_pressed", vec![int_lit(k)])); },
                "touchactive" => { need("touchActive", 0)?; "dom_input_touch_active" },
                "touchphase" => { need("touchPhase", 0)?; "dom_input_touch_phase" },
                "touchx" => { need("touchX", 0)?; "dom_input_touch_x" },
                "touchy" => { need("touchY", 0)?; "dom_input_touch_y" },
                "requestanimationframe" => { need("requestAnimationFrame", 0)?; "dom_input_request_animation_frame" },
                "nowms" => { need("nowMs", 0)?; "dom_input_now_ms" },
                _ => return Err(format!("E_DOM_UNSUPPORTED: liblila_dom_input.{} is not a supported Input call", name)),
            },
            _ => return Err("E_DOM_UNSUPPORTED: unknown DOM aux shim".into()),
        };
        self.dom_used = true;
        self.dom_aux_used = true;
        Ok(call(map, args))
    }

    fn convert_lila_expr_call(&mut self, name: &str, args: Vec<FExpr>, sp: Span) -> Result<FExpr, String> {
        let lower = name.to_ascii_lowercase();
        match lower.as_str() {
            "key" => {
                let mut it = args.into_iter();
                let atom = match it.next().map(|a| a.kind) {
                    Some(FExprKind::AtomRef(a)) => a,
                    _ => {
                        self.vi(sp, DiagCode::FrontSyntax, "Lila.key(\"name\") takes the key atom string", "declared keys are checked at compile time");
                        "left".into()
                    }
                };
                if !self.rs.keys.contains(&atom) {
                    self.rs.keys.push(atom.clone());
                }
                Ok(FExpr {
                    span: sp,
                    kind: FExprKind::Call {
                        name: "key".into(),
                        args: vec![FExpr { span: sp, kind: FExprKind::AtomRef(atom) }],
                    },
                })
            }
            "count" => Ok(FExpr { span: sp, kind: FExprKind::Call { name: "count".into(), args } }),
            "rand" => {
                // LILA's rand(N) needs the upper bound. The host table spells
                // Lila.Rand() with no argument: keep that spelling and give it
                // the full 16-bit range, which is a plain deterministic LCG
                // draw and matches rand(65536). Rand(N) stays rand(N).
                let args = if args.is_empty() {
                    vec![FExpr { span: sp, kind: FExprKind::Lit(Lit { text: "65536".into(), kind: LitKind::Int }) }]
                } else {
                    args
                };
                Ok(FExpr { span: sp, kind: FExprKind::Call { name: "rand".into(), args } })
            }
            "qpop" => Ok(FExpr { span: sp, kind: FExprKind::Call { name: "qpop".into(), args } }),
            "qlen" => Ok(FExpr { span: sp, kind: FExprKind::Call { name: "qlen".into(), args } }),
            "spop" => Ok(FExpr { span: sp, kind: FExprKind::Call { name: "spop".into(), args } }),
            "slen" => Ok(FExpr { span: sp, kind: FExprKind::Call { name: "slen".into(), args } }),
            "lua" | "luaexec" | "runlua" => Err(self.cs_error(
                sp,
                "E_CS_LUA_MIX",
                "host C# and Lua cannot be mixed in one cart",
                "compile the Lua behaviour in its own .lua cart, or write the behaviour in C# — one cart has one front end",
            )),
            "ang" => Ok(FExpr { span: sp, kind: FExprKind::Call { name: "ang".into(), args } }),
            // v90: angle -> radians, the safe way to use an atan2 result as a
            // plain number (Math.atan2 returns engine angle units)
            "rad" => Ok(FExpr { span: sp, kind: FExprKind::Call { name: "rad".into(), args } }),
            "anim" => {
                let mut it = args.into_iter();
                let atom = match it.next().map(|a| a.kind) {
                    Some(FExprKind::AtomRef(a)) => a,
                    _ => {
                        self.vi(sp, DiagCode::FrontSyntax, "Lila.anim(\"name\", t) — first arg is the anim atom", "declare it with Lila.animSource(name, keys)");
                        "bob".into()
                    }
                };
                let rest: Vec<FExpr> = it.collect();
                Ok(FExpr {
                    span: sp,
                    kind: FExprKind::Call {
                        name: "anim".into(),
                        args: std::iter::once(FExpr { span: sp, kind: FExprKind::AtomRef(atom) })
                            .chain(rest)
                            .collect(),
                    },
                })
            }
            // statement forms + unknown names pass through unchanged
            _ => Ok(FExpr { span: sp, kind: FExprKind::Call { name: name.to_string(), args } }),
        }
    }

    // ---------------- config statements (TS Lila.* top-level calls) ----------------

    fn parse_lila_config_stmt(&mut self) -> Result<(), String> {
        let sp = self.sp();
        self.bump(); // Lila
        self.expect_punct(".")?;
        let name = self.expect_ident()?;
        // generic? `Lila.pool<Trail>(256)` — tolerate and ignore the brackets
        if self.eat_punct("<") {
            let _ = self.ident();
            self.eat_punct(">");
        }
        self.expect_punct("(")?;
        let vals = self.parse_call_vals()?;
        self.expect_punct(")")?;
        self.eat_punct(";");
        self.apply_config(&name, &vals, sp);
        Ok(())
    }

    /// Parse call arguments as literal VALUES (config calls are data).
    fn parse_call_vals(&mut self) -> Result<Vec<Val>, String> {
        let mut out = Vec::new();
        while !self.at_punct(")") {
            out.push(self.parse_val()?);
            if !self.eat_punct(",") {
                break;
            }
        }
        Ok(out)
    }

    fn parse_val(&mut self) -> Result<Val, String> {
        match self.peek().clone() {
            Tok::Str(s) => {
                self.bump();
                Ok(Val::Str(s))
            }
            Tok::Int(t) => {
                self.bump();
                Ok(Val::Int(t))
            }
            Tok::Float(t) => {
                self.bump();
                Ok(Val::Float(t))
            }
            Tok::Ident(id) => match id.as_str() {
                "true" => {
                    self.bump();
                    Ok(Val::Bool(true))
                }
                "false" => {
                    self.bump();
                    Ok(Val::Bool(false))
                }
                "new" => {
                    // C# attr array: new int[] { 1, 2, 3 }
                    self.bump();
                    while matches!(self.peek(), Tok::Ident(_)) {
                        self.bump();
                    }
                    while self.eat_punct("[") {
                        self.eat_punct("]");
                    }
                    if self.eat_punct("{") {
                        let mut items = Vec::new();
                        while !self.at_punct("}") {
                            items.push(self.parse_val()?);
                            if !self.eat_punct(",") {
                                break;
                            }
                        }
                        self.expect_punct("}")?;
                        return Ok(Val::Arr(items));
                    }
                    Err(self.hard("expected { ... } after new[]"))
                }
                _ => {
                    self.bump();
                    Ok(Val::Ident(id))
                }
            },
            Tok::Punct("-") => {
                self.bump();
                match self.peek().clone() {
                    Tok::Int(t) => {
                        self.bump();
                        Ok(Val::Int(format!("-{}", t)))
                    }
                    Tok::Float(t) => {
                        self.bump();
                        Ok(Val::Float(format!("-{}", t)))
                    }
                    _ => Err(self.hard("expected number after '-'")),
                }
            }
            Tok::Punct("[") => {
                self.bump();
                let mut items = Vec::new();
                while !self.at_punct("]") {
                    items.push(self.parse_val()?);
                    if !self.eat_punct(",") {
                        break;
                    }
                }
                self.expect_punct("]")?;
                Ok(Val::Arr(items))
            }
            Tok::Punct("{") => {
                self.bump();
                let mut fields = Vec::new();
                while !self.at_punct("}") {
                    let key = match self.peek().clone() {
                        Tok::Ident(k) => {
                            self.bump();
                            k
                        }
                        Tok::Str(k) => {
                            self.bump();
                            k
                        }
                        other => return Err(self.hard(&format!("config key expected, found {:?}", other))),
                    };
                    self.expect_punct(":")?;
                    let v = self.parse_val()?;
                    fields.push((key, v));
                    if !self.eat_punct(",") {
                        break;
                    }
                }
                self.expect_punct("}")?;
                Ok(Val::Obj(fields))
            }
            other => Err(self.hard(&format!("expected config value, found {:?}", other))),
        }
    }

    fn apply_config(&mut self, name: &str, vals: &[Val], sp: Span) {
        match name {
            "game" | "Game" => {
                if let Some(Val::Obj(o)) = vals.first() {
                    self.apply_game_cfg(o, sp);
                }
            }
            "world" | "World" => {
                if let Some(Val::Obj(o)) = vals.first() {
                    self.apply_world_cfg(o, sp);
                }
            }
            "entities" | "Entities" => {
                if let Some(Val::Obj(o)) = vals.first() {
                    self.apply_entities_cfg(o, sp);
                }
            }
            "lighting" | "Lighting" => {
                if let Some(Val::Obj(o)) = vals.first() {
                    self.apply_lighting_cfg(o, sp);
                }
            }
            "style" | "Style" => {
                if let Some(Val::Obj(o)) = vals.first() {
                    self.apply_style_cfg(o, sp);
                }
            }
            "render" | "Render" => {
                if let Some(Val::Obj(o)) = vals.first() {
                    self.apply_render_cfg(o, sp);
                }
            }
            "global" | "Global" => {
                if let Some(Val::Obj(o)) = vals.first() {
                    self.apply_global_cfg(o, sp);
                }
            }
            "pool" | "Pool" => {
                let ty = vals.first().and_then(|v| match v {
                    Val::Ident(i) => Some(i.clone()),
                    Val::Str(s) => Some(s.clone()),
                    _ => None,
                });
                let cap = vals.get(1).and_then(|v| v.as_i64()).unwrap_or(0) as u32;
                match ty {
                    Some(t) if cap >= 1 => self.pool_refs.push((t, cap, sp)),
                    _ => self.vi(sp, DiagCode::Law3Collections, "Lila.pool(Type, capacity)", "capacity is a compile-time constant >= 1"),
                }
            }
            "queue" | "Queue" | "stack" | "Stack" => {
                let is_queue = name.to_ascii_lowercase() == "queue";
                let nm = vals.first().and_then(|v| v.as_str()).map(|s| s.to_string());
                let cap = vals.get(1).and_then(|v| v.as_i64()).unwrap_or(0) as u32;
                match nm {
                    Some(n) if cap >= 1 => self.chans.push(ChanIr { name: n, cap, is_queue, span: sp }),
                    _ => self.vi(sp, DiagCode::Law3Collections, &format!("Lila.{}(name, capacity)", name.to_ascii_lowercase()), "fixed capacity — the ring is flat memory"),
                }
            }
            "arr" | "Arr" => {
                let nm = vals.first().and_then(|v| v.as_str()).map(|s| s.to_string());
                let ty = vals.get(1).and_then(|v| v.as_str()).map(|s| s.to_string());
                let cap = vals.get(2).and_then(|v| v.as_i64()).unwrap_or(0) as u32;
                match (nm, ty) {
                    (Some(n), Some(t)) if cap >= 1 => {
                        let fty = self.scalar_from_str(&t, sp);
                        let mut f = FieldIr::new(&n, fty, sp);
                        f.arr = Some(cap);
                        self.globals.push(f);
                    }
                    _ => self.vi(sp, DiagCode::Law3Collections, "Lila.arr(name, type, capacity)", "fixed capacity — flat memory"),
                }
            }
            "textSource" | "text_source" => {
                let nm = vals.first().and_then(|v| v.as_str()).map(|s| s.to_string());
                let text = vals.get(1).and_then(|v| v.as_str()).map(|s| s.to_string());
                if let (Some(n), Some(t)) = (nm, text) {
                    self.rs.texts.push((n, t));
                }
            }
            "animSource" | "anim_source" => {
                let nm = vals.first().and_then(|v| v.as_str()).map(|s| s.to_string());
                let keys = vals.get(1).and_then(|v| v.as_arr()).map(|rows| {
                    rows.iter()
                        .filter_map(|r| {
                            let a = r.as_arr()?;
                            let t = a.first()?.as_i64()? as u32;
                            let v = a.get(1)?.as_i64()? as i32;
                            Some((t, v))
                        })
                        .collect::<Vec<_>>()
                });
                if let (Some(n), Some(k)) = (nm, keys) {
                    if !k.is_empty() {
                        self.rs.anims.push((n, k));
                    }
                }
            }
            other => {
                self.vi(
                    sp,
                    DiagCode::FrontSyntax,
                    &format!("Lila.{} is not a config call", other),
                    "config calls: game/world/entities/lighting/style/render/global/pool/queue/stack/arr/textSource/animSource",
                );
            }
        }
    }

    // ---------------- config interpreters (shared by TS objects + C# attrs) ----------------

    fn apply_game_cfg(&mut self, obj: &[(String, Val)], sp: Span) {
        let get = |k: &str| obj.iter().find(|(key, _)| key.eq_ignore_ascii_case(k)).map(|(_, v)| v);
        let title = get("title").and_then(|v| v.as_str()).unwrap_or("LILA").to_string();
        let width = get("width").and_then(|v| v.as_i64()).unwrap_or(96) as u32;
        let height = get("height").and_then(|v| v.as_i64()).unwrap_or(64) as u32;
        let wrap = get("wrap").map(|v| matches!(v, Val::Bool(true))).unwrap_or(false);
        self.game = Some(GameSpec { title, width, height, wrap, span: sp });
    }

    fn apply_world_cfg(&mut self, obj: &[(String, Val)], sp: Span) {
        let get = |k: &str| obj.iter().find(|(key, _)| key.eq_ignore_ascii_case(k)).map(|(_, v)| v);
        let space = get("space").and_then(|v| v.as_str()).unwrap_or("plane_2d");
        let camera = get("camera").and_then(|v| v.as_str()).unwrap_or("locked");
        let angle = get("angle").and_then(|v| v.as_f64());
        // camera may carry the angle inline: "fixed_angle(35)"
        let (camera, inline_angle) = match camera
            .strip_suffix(')')
            .and_then(|c| c.strip_prefix("fixed_angle("))
        {
            Some(a) => ("fixed_angle", a.trim().parse::<f64>().ok()),
            None => (camera, None),
        };
        let bounds = get("bounds").and_then(|v| v.as_arr()).map(|a| {
            (
                a.first().and_then(|x| x.as_i64()).unwrap_or(0) as u32,
                a.get(1).and_then(|x| x.as_i64()).unwrap_or(0) as u32,
                a.get(2).and_then(|x| x.as_i64()).unwrap_or(0) as u32,
            )
        });
        // C# Bounds="128 96 24" string form
        let bounds = bounds.or_else(|| {
            get("bounds").and_then(|v| v.as_str()).map(|s| {
                let ns: Vec<u32> = s.split_whitespace().filter_map(|t| t.parse().ok()).collect();
                (
                    ns.first().copied().unwrap_or(0),
                    ns.get(1).copied().unwrap_or(0),
                    ns.get(2).copied().unwrap_or(0),
                )
            })
        });
        let space = self.canon_space(space, sp);
        let camera = self.canon_camera(camera, sp);
        if camera == "fixed_angle" && angle.is_none() && inline_angle.is_none() {
            self.vi(
                sp,
                DiagCode::FrontSyntax,
                "fixed_angle needs the tilt (angle: 35 / Angle = 35)",
                "the angle is part of the structural camera contract",
            );
        }
        self.rs.world = Some(WorldSpec {
            space,
            camera,
            angle: angle.or(inline_angle),
            bounds,
            span: sp,
        });
    }

    fn canon_space(&mut self, s: &str, sp: Span) -> String {
        let out = match s.to_ascii_lowercase().replace('-', "_").as_str() {
            "plane_2d" | "2d_plane" | "2d" | "plane" => "plane_2d",
            "iso_2_5d" | "2.5d_isometric" | "isometric" | "iso" => "iso_2_5d",
            "heightmap" | "height" => "heightmap",
            "voxel_grid" | "voxel" => "voxel_grid",
            "free_3d" | "3d" | "free" => "free_3d",
            other => {
                self.vi(
                    sp,
                    DiagCode::FrontSyntax,
                    &format!("unknown space topology `{}`", other),
                    "plane_2d | iso_2_5d | heightmap | voxel_grid | free_3d",
                );
                return "plane_2d".into();
            }
        };
        out.to_string()
    }

    fn canon_camera(&mut self, s: &str, sp: Span) -> String {
        let out = match s.to_ascii_lowercase().replace('-', "_").as_str() {
            "locked" | "fixed" => "locked",
            "translate_only" | "pan" => "translate_only",
            "fixed_angle" => "fixed_angle",
            "free_6dof" | "free" => "free_6dof",
            other => {
                self.vi(
                    sp,
                    DiagCode::FrontSyntax,
                    &format!("unknown camera DOF `{}`", other),
                    "locked | translate_only | fixed_angle | free_6dof",
                );
                return "locked".into();
            }
        };
        out.to_string()
    }

    fn apply_entities_cfg(&mut self, obj: &[(String, Val)], sp: Span) {
        for (name, v) in obj {
            let (class, max_n) = match v {
                Val::Arr(a) => {
                    let class = a.first().and_then(|x| x.as_str()).unwrap_or("dynamic_sprites");
                    let max_n = a.get(1).and_then(|x| x.as_i64()).unwrap_or(0) as u32;
                    (class, max_n)
                }
                Val::Str(s) => {
                    let mut it = s.split_whitespace();
                    let class = it.next().unwrap_or("dynamic_sprites");
                    let max_n = it.next().and_then(|t| t.parse().ok()).unwrap_or(0);
                    (class, max_n)
                }
                _ => ("dynamic_sprites", 0),
            };
            let class = self.canon_layer_class(class, sp);
            self.rs.layers.push(LayerSpec { name: name.clone(), class, max_n, span: sp });
        }
    }

    fn apply_layer_cfg(&mut self, obj: &[(String, Val)], sp: Span) {
        let get = |k: &str| obj.iter().find(|(key, _)| key.eq_ignore_ascii_case(k)).map(|(_, v)| v);
        let name = get("name").and_then(|v| v.as_str()).unwrap_or("layer").to_string();
        let class = get("kind").and_then(|v| v.as_str()).unwrap_or("dynamic_sprites");
        let max_n = get("max").and_then(|v| v.as_i64()).unwrap_or(0) as u32;
        let class = self.canon_layer_class(class, sp);
        self.rs.layers.push(LayerSpec { name, class, max_n, span: sp });
    }

    fn canon_layer_class(&mut self, s: &str, sp: Span) -> String {
        let out = match s.to_ascii_lowercase().replace('-', "_").as_str() {
            "static_grid" | "static" => "static_grid",
            "dynamic_meshes" | "meshes" => "dynamic_meshes",
            "analytic_fields" | "analytic" => "analytic_fields",
            "dynamic_sprites" | "sprites" => "dynamic_sprites",
            other => {
                self.vi(
                    sp,
                    DiagCode::FrontSyntax,
                    &format!("unknown layer class `{}`", other),
                    "static_grid | dynamic_meshes | analytic_fields | dynamic_sprites",
                );
                return "dynamic_sprites".into();
            }
        };
        out.to_string()
    }

    fn apply_lighting_cfg(&mut self, obj: &[(String, Val)], sp: Span) {
        let get = |k: &str| obj.iter().find(|(key, _)| key.eq_ignore_ascii_case(k)).map(|(_, v)| v);
        // sun: [-4, -8, -3, "soft_penumbra"] | "-4 -8 -3 soft"
        let sun: Option<(String, bool)> = get("sun").and_then(|v| match v {
            Val::Arr(a) => {
                let dir = a
                    .iter()
                    .take(3)
                    .filter_map(|x| x.as_i64())
                    .map(|i| i.to_string())
                    .collect::<Vec<_>>()
                    .join(" ");
                let soft = a
                    .iter()
                    .find(|x| x.as_str().is_some())
                    .and_then(|x| x.as_str())
                    .map(|s| s.starts_with("soft"))
                    .unwrap_or(false);
                Some((dir, soft))
            }
            Val::Str(s) => {
                let mut parts = s.split_whitespace();
                let d: Vec<String> = (0..3).filter_map(|_| parts.next()).map(|p| p.to_string()).collect();
                let tail = parts.next().unwrap_or("hard");
                Some((d.join(" "), tail.starts_with("soft")))
            }
            _ => None,
        });
        let lamps = get("lamps").and_then(|v| v.as_i64()).unwrap_or(0) as u32;
        self.rs.lighting = Some(LightingSpec { sun, lamps, span: sp });
    }

    fn apply_style_cfg(&mut self, obj: &[(String, Val)], sp: Span) {
        let get = |k: &str| obj.iter().find(|(key, _)| key.eq_ignore_ascii_case(k)).map(|(_, v)| v);
        let cel: Option<Vec<f64>> = get("cel").or_else(|| get("light")).and_then(|v| match v {
            Val::Arr(a) => {
                let xs: Vec<f64> = a.iter().filter_map(|x| x.as_f64()).collect();
                if xs.is_empty() {
                    None
                } else {
                    Some(xs)
                }
            }
            Val::Float(_) | Val::Int(_) => Some(vec![v.as_f64().unwrap_or(0.0)]),
            Val::Str(s) => {
                let xs: Vec<f64> = s.split_whitespace().filter_map(|t| t.parse().ok()).collect();
                if xs.is_empty() {
                    None
                } else {
                    Some(xs)
                }
            }
            _ => None,
        });
        let sun = get("sun").and_then(|v| match v {
            Val::Arr(a) => Some(a.iter().filter_map(|x| x.as_i64()).collect::<Vec<_>>()),
            Val::Str(s) => Some(s.split_whitespace().filter_map(|t| t.parse().ok()).collect::<Vec<_>>()),
            _ => None,
        });
        let fog = get("fog").and_then(|v| match v {
            Val::Arr(a) => {
                let rgb = a.first().and_then(|x| x.as_i64()).unwrap_or(0) as u32;
                let start = a.get(1).and_then(|x| x.as_f64())?;
                let end = a.get(2).and_then(|x| x.as_f64())?;
                Some((rgb, start, end))
            }
            Val::Str(s) => {
                let mut it = s.split_whitespace();
                let rgb = it.next().and_then(|t| parse_int_text(t))?;
                let start = it.next().and_then(|t| t.parse::<f64>().ok())?;
                let end = it.next().and_then(|t| t.parse::<f64>().ok())?;
                Some((rgb as u32, start, end))
            }
            _ => None,
        });
        let quantize = get("quantize").and_then(|v| v.as_i64()).map(|q| q as u32);
        let name = get("name").and_then(|v| v.as_str()).map(|s| s.to_string());
        let ramp = get("ramp").and_then(|v| match v {
            Val::Arr(a) => Some(
                a.iter()
                    .filter_map(|x| {
                        let pair = x.as_arr()?;
                        let k = pair.first()?.as_f64()?;
                        let c = pair.get(1)?.as_i64()? as u32;
                        Some((k, c))
                    })
                    .collect::<Vec<_>>(),
            ),
            Val::Str(s) => Some(
                s.split_whitespace()
                    .filter_map(|t| {
                        let (k, c) = t.split_once(':')?;
                        Some((k.parse::<f64>().ok()?, parse_int_text(c)? as u32))
                    })
                    .collect::<Vec<_>>(),
            ),
            _ => None,
        });
        self.rs.style = Some(StyleSpec { name, cel, sun, fog, quantize, ramp, span: sp });
    }

    fn apply_render_cfg(&mut self, obj: &[(String, Val)], sp: Span) {
        let get = |k: &str| obj.iter().find(|(key, _)| key.eq_ignore_ascii_case(k)).map(|(_, v)| v);
        let prims: Vec<(String, String, u32)> = match get("prims") {
            Some(Val::Arr(a)) => a
                .iter()
                .filter_map(|x| {
                    let r = x.as_arr()?;
                    let kind = r.first()?.as_str()?.to_string();
                    let arch = r.get(1)?.as_str()?.to_string();
                    let cap = r.get(2)?.as_i64()? as u32;
                    Some((kind, arch, cap))
                })
                .collect(),
            Some(Val::Str(s)) => s
                .split(';')
                .filter(|p| !p.trim().is_empty())
                .filter_map(|p| {
                    let mut it = p.trim().split_whitespace();
                    let kind = it.next()?.to_string();
                    let arch = it.next()?.to_string();
                    let cap = it.next().and_then(|t| t.parse().ok()).unwrap_or(0);
                    Some((kind, arch, cap))
                })
                .collect(),
            _ => Vec::new(),
        };
        let style = get("style").and_then(|v| v.as_str()).map(|s| s.to_string());
        let max_prims = get("maxprims").and_then(|v| v.as_i64()).map(|m| m as u32);
        let tile = get("tile").and_then(|v| v.as_i64()).map(|t| t as u32);
        self.rs.render = Some(RenderCfg { prims, style, max_prims, tile, span: sp });
    }

    fn apply_global_cfg(&mut self, obj: &[(String, Val)], sp: Span) {
        for (name, v) in obj {
            match v {
                Val::Str(t) => {
                    let fty = self.scalar_from_str(t, sp);
                    self.globals.push(FieldIr::new(name, fty, sp));
                }
                Val::Arr(a) if !a.is_empty() => {
                    // ["u16", 0] — type + default
                    let t = a.first().and_then(|x| x.as_str()).unwrap_or("fixed");
                    let fty = self.scalar_from_str(t, sp);
                    let mut f = FieldIr::new(name, fty, sp);
                    if let Some(d) = a.get(1) {
                        f.default = self.val_lit(d);
                    }
                    self.globals.push(f);
                }
                Val::Int(_) | Val::Float(_) | Val::Bool(_) => {
                    self.vi(
                        sp,
                        DiagCode::FrontSyntax,
                        &format!("global `{}` needs a type", name),
                        "Lila.global({ t: \"u16\" }) or [\"u16\", 0] for a default",
                    );
                    self.globals.push(FieldIr::new(name, FieldTy::U(16), sp));
                }
                _ => {
                    self.vi(sp, DiagCode::FrontSyntax, "bad global entry", "name: \"type\" or [\"type\", default]");
                }
            }
        }
    }

    fn scalar_from_str(&mut self, t: &str, sp: Span) -> FieldTy {
        match t {
            "fixed" | "fp" => FieldTy::Fixed,
            "number" | "float" => crate::front::laws::number_type(
                self.lang,
                crate::front::laws::NumberRole::Value,
            ),
            "f32" => FieldTy::F32,
            "f64" | "double" => FieldTy::F64,
            "bool" => FieldTy::Bool,
            "ang" => FieldTy::Ang,
            "i64" | "long" => FieldTy::I64,
            "u64" | "ulong" => FieldTy::U64,
            other => {
                if let Some(w) = other.strip_prefix('u') {
                    if let Ok(w) = w.parse::<u8>() {
                        if (1..=16).contains(&w) {
                            return FieldTy::U(w);
                        }
                    }
                }
                if let Some(w) = other.strip_prefix('s') {
                    if let Ok(w) = w.parse::<u8>() {
                        if (1..=16).contains(&w) {
                            return FieldTy::S(w);
                        }
                    }
                }
                if let Some(w) = other.strip_prefix('i') {
                    if let Ok(w) = w.parse::<u8>() {
                        if (1..=16).contains(&w) {
                            return FieldTy::S(w);
                        }
                    }
                }
                if matches!(other, "int" | "i32" | "uint" | "u32") {
                    self.vi(
                        sp,
                        DiagCode::Law2Numbers,
                        &format!("`{}` does not fit the narrow-int family (16-bit cap)", other),
                        "use u16/s16, or i64/u64 for the true 32+ range",
                    );
                } else {
                    self.vi(
                        sp,
                        DiagCode::FrontSyntax,
                        &format!("unknown scalar type `{}`", other),
                        "fixed | f32 | f64 | u1..16 | s1..16 | i64 | u64 | bool | ang",
                    );
                }
                FieldTy::U(16)
            }
        }
    }

    fn val_lit(&self, v: &Val) -> Option<Lit> {
        match v {
            Val::Int(t) => Some(Lit { text: t.clone(), kind: LitKind::Int }),
            Val::Float(t) => Some(Lit { text: t.clone(), kind: LitKind::Fix }),
            Val::Bool(b) => Some(Lit { text: b.to_string(), kind: LitKind::Bool }),
            Val::Str(s) => Some(Lit { text: s.clone(), kind: LitKind::Int }),
            _ => None,
        }
    }

    fn parse_lit(&mut self) -> Result<Option<Lit>, String> {
        match self.peek().clone() {
            Tok::Int(t) => {
                self.bump();
                Ok(Some(Lit { text: t, kind: LitKind::Int }))
            }
            Tok::Float(t) => {
                self.bump();
                Ok(Some(Lit { text: t, kind: LitKind::Fix }))
            }
            Tok::Ident(id) if id == "true" || id == "false" => {
                self.bump();
                Ok(Some(Lit { text: id, kind: LitKind::Bool }))
            }
            Tok::Punct("-") => {
                self.bump();
                match self.peek().clone() {
                    Tok::Int(t) => {
                        self.bump();
                        Ok(Some(Lit { text: format!("-{}", t), kind: LitKind::Int }))
                    }
                    Tok::Float(t) => {
                        self.bump();
                        Ok(Some(Lit { text: format!("-{}", t), kind: LitKind::Fix }))
                    }
                    _ => Err(self.hard("expected numeric default")),
                }
            }
            other => Err(self.hard(&format!("expected literal default, found {:?}", other))),
        }
    }

    // ---------------- module-level state (LAW 1) ----------------

    fn add_global(&mut self, name: &str, ty: FieldTy, default: Option<Lit>, sp: Span) {
        if self.globals.iter().any(|g| g.display == name) {
            self.vi(
                sp,
                DiagCode::FrontSyntax,
                &format!("`{}` is declared twice at module level", name),
                "one name, one LILA global — names are compile-time",
            );
            return;
        }
        let mut f = FieldIr::new(name, ty, sp);
        f.default = default;
        self.globals.push(f);
    }

    /// `const SIZE = 4;` / `let score = 0;` / `const speeds = [1, 2, 3];` /
    /// `const player = new Player(48, 32);` — every one becomes flat LILA
    /// state (a global, a fixed array, or a set of globals plus helpers).
    fn parse_module_var(&mut self) -> Result<(), String> {
        let sp = self.sp();
        self.bump(); // let / const / var
        let name = self.expect_ident()?;
        let mut ty: Option<FieldTy> = None;
        let mut is_arr = false;
        if self.eat_punct(":") {
            let tname = self.expect_ident()?;
            match self.resolve_type_name(&tname, sp) {
                TypeSpec::Ty(t) => ty = Some(t),
                TypeSpec::FixedArray(t, _) => {
                    ty = Some(t);
                    is_arr = true;
                }
                TypeSpec::EntityRef(n) => {
                    self.vi(
                        sp,
                        DiagCode::Law2Numbers,
                        &format!("`{}` is not a LILA scalar type for module state", n),
                        "module state is a number: write `const hp = 3;` and the frontend picks the LILA width",
                    );
                }
                TypeSpec::Chan { .. } => {
                    self.vi(
                        sp,
                        DiagCode::Law3Collections,
                        "a queue/stack is a game-wide channel, not a module variable",
                        "declare it with `Lila.queue(\"Q\", 64)`",
                    );
                }
            }
            if self.eat_punct("[") {
                self.expect_punct("]")?;
                is_arr = true;
            }
        }
        if !self.eat_punct("=") {
            self.vi(
                sp,
                DiagCode::FrontSyntax,
                &format!("module-level `{}` needs a value at the declaration", name),
                "write `const {} = 0;` — LILA needs the field's width at compile time",
            );
            self.skip_stmt();
            return Ok(());
        }
        // a module-level arrow is a helper function too
        if self.at_arrow() {
            let st = self.arrow_helper(&name, sp)?;
            let _ = st;
            self.eat_punct(";");
            return Ok(());
        }
        self.in_module_var = true;
        let parsed = self.parse_expr();
        self.in_module_var = false;
        let expr = parsed?;
        self.eat_punct(";");

        match expr.kind {
            FExprKind::Call { name: cname, args } if cname == "__arr" => {
                if let Some(fill) = self.array_globals(&name, ty, args, sp) {
                    self.array_inits.extend(fill);
                }
            }
            FExprKind::Call { name: cname, args } if cname == "__newargs" => {
                // `const p = new Player(48, 32);` — a flat singleton
                let mut it = args.into_iter();
                let cls = match it.next().map(|a| a.kind) {
                    Some(FExprKind::Ident(c)) => c,
                    _ => String::new(),
                };
                self.singletons.push(Singleton {
                    var: name,
                    class: cls,
                    args: it.collect(),
                    span: sp,
                });
            }
            FExprKind::Lit(l) => {
                let t = ty.unwrap_or_else(|| number_literal_ty(self.lang, &l));
                self.add_global(&name, t, Some(l), sp);
            }
            FExprKind::Unary { op: UOp::Neg, expr: inner } => {
                if let FExprKind::Lit(l) = &inner.kind {
                    let l = Lit { text: format!("-{}", l.text), kind: l.kind };
                    let t = ty.unwrap_or_else(|| number_literal_ty(self.lang, &l));
                    self.add_global(&name, t, Some(l), sp);
                } else {
                    self.vi(
                        sp,
                        DiagCode::FrontSyntax,
                        &format!("module-level `{}` must start from a number or bool literal", name),
                        "LILA needs the field's width at compile time — assign computed values from update()",
                    );
                }
            }
            FExprKind::AtomRef(_) => {
                self.vi(
                    sp,
                    DiagCode::Law1State,
                    "text is not runtime data in LILA — a string can only be a compile-time atom",
                    "declare it once: `Lila.textSource(\"hud\", \"SCORE\")`, then draw it with `Lila.text(\"hud\", x, y, rgba)`",
                );
            }
            FExprKind::Call { name: cname, .. } if cname == "__tpl" => {
                self.vi(
                    sp,
                    DiagCode::Law1State,
                    "text is not runtime data in LILA — a template literal cannot be stored",
                    "declare it once: `Lila.textSource(\"hud\", \"SCORE\")`, then draw it with `Lila.text(\"hud\", x, y, rgba)`",
                );
            }
            FExprKind::Call { name: cname, args } if cname == "__obj" => {
                if self.object_record(&name, args, sp).is_none() {
                    self.vi(
                        sp,
                        DiagCode::Law1State,
                        "an empty object literal has no fields",
                        "declare the fields you need: `const cfg = { width: 512 };` — each becomes a LILA global",
                    );
                }
            }
            FExprKind::Call { name: cname, .. } if cname == "__new" => {
                self.vi(
                    sp,
                    DiagCode::Law3Collections,
                    "`new X { ... }` at module level needs an instance",
                    "write `new X()` (a constructor call becomes flat globals), or spawn pooled rows with `Lila.spawn(X, { ... })`",
                );
            }
            _ => {
                self.vi(
                    sp,
                    DiagCode::FrontSyntax,
                    &format!("module-level `{}` must start from a number, bool or array literal", name),
                    "LILA picks a field's width from the literal; computed values are assigned from update()",
                );
            }
        }
        let _ = is_arr;
        Ok(())
    }

    /// A module-level OR local array literal -> `arr T[N] name` + `<name>_n`.
    /// Returns the statements that fill the cells (init() at module level,
    /// the declaration point inside a function).
    fn array_globals(
        &mut self,
        name: &str,
        ty: Option<FieldTy>,
        items: Vec<FExpr>,
        sp: Span,
    ) -> Option<Vec<FStmt>> {
        if items.is_empty() {
            self.vi(
                sp,
                DiagCode::Law3Collections,
                "an empty array literal has no capacity — LILA arrays are fixed-size",
                "give it the cells it will hold: `const speeds = [0, 0, 0, 0];`",
            );
            return None;
        }
        let mut lits: Vec<Lit> = Vec::new();
        let mut any_fix = false;
        let mut any_neg = false;
        for it in &items {
            match &it.kind {
                FExprKind::Lit(l) => {
                    if l.kind == LitKind::Fix {
                        any_fix = true;
                    }
                    if l.text.trim_start().starts_with('-') {
                        any_neg = true;
                    }
                    lits.push(l.clone());
                }
                FExprKind::Unary { op: UOp::Neg, expr: inner } => match &inner.kind {
                    FExprKind::Lit(l) => {
                        if l.kind == LitKind::Fix {
                            any_fix = true;
                        }
                        any_neg = true;
                        lits.push(Lit { text: format!("-{}", l.text), kind: l.kind });
                    }
                    _ => {
                        self.vi(
                            sp,
                            DiagCode::Law3Collections,
                            "array-literal cells must be numbers known at compile time",
                            "write literals (`[1, 2, 3]`), then assign computed cells from update()",
                        );
                        return None;
                    }
                },
                _ => {
                    self.vi(
                        sp,
                        DiagCode::Law3Collections,
                        "array-literal cells must be numbers known at compile time",
                        "write literals (`[1, 2, 3]`), then assign computed cells from update()",
                    );
                    return None;
                }
            }
        }
        let cap = lits.len() as u32;
        let mut ety = ty
            .unwrap_or(if any_fix {
                // arrays are STORED state: their cells stay Q24.8 (the
                // retype pass casts a read into an f32 context)
                FieldTy::Fixed
            } else if any_neg {
                FieldTy::S(16)
            } else {
                FieldTy::U(16)
            });
        // a `number[]` is stored state too: its cells are Q24.8, and the
        // retype pass turns a read into f32 where the value is a number.
        if ety == FieldTy::F32 {
            ety = FieldTy::Fixed;
        }
        let mut f = FieldIr::new(name, ety, sp);
        f.arr = Some(cap);
        self.globals.push(f);
        // the length counter the frontend owns: bounds `push`, feeds `.length`
        let mut n = FieldIr::new(&format!("{}_n", name), FieldTy::U(16), sp);
        n.default = Some(Lit { text: "0".into(), kind: LitKind::Int });
        self.globals.push(n);
        self.arrays.insert(name.to_string(), (ety, cap));
        let mut fill = Vec::new();
        for (i, l) in lits.iter().enumerate() {
            let target = FExpr {
                span: sp,
                kind: FExprKind::Index {
                    base: Box::new(FExpr { span: sp, kind: FExprKind::Ident(name.to_string()) }),
                    idx: Box::new(FExpr {
                        span: sp,
                        kind: FExprKind::Lit(Lit { text: i.to_string(), kind: LitKind::Int }),
                    }),
                },
            };
            fill.push(FStmt {
                span: sp,
                kind: FStmtKind::Assign {
                    target,
                    op: AssignKind::Set,
                    expr: FExpr { span: sp, kind: FExprKind::Lit(l.clone()) },
                },
            });
        }
        Some(fill)
    }

    /// Fill missing trailing defaults at every call, and expand a single
    /// record argument into its fields for a destructured parameter group.
    /// Runs before the checker, so it sees the flat .lila shape.
    fn finalize_calls(&mut self) {
        type Defs = std::collections::HashMap<String, (usize, Vec<Option<FExpr>>)>;
        type Dests = std::collections::HashMap<String, Vec<String>>;
        let mut defs: Defs = std::collections::HashMap::new();
        let mut dests: Dests = std::collections::HashMap::new();
        for f in &self.fns {
            if f.defaults.iter().any(|d| d.is_some()) {
                defs.insert(f.lila_name.clone(), (f.params.len(), f.defaults.clone()));
            }
            for d in &f.destructured {
                dests.insert(f.lila_name.clone(), d.clone());
            }
        }
        if defs.is_empty() && dests.is_empty() {
            return;
        }
        for f in self.fns.iter_mut() {
            for s in f.body.iter_mut() {
                walk_stmt_calls(s, &defs, &dests);
            }
        }
    }

    /// Fill the array literals in a synthesized (or the user's) init().
    fn finalize_arrays(&mut self) {
        if self.array_inits.is_empty() {
            return;
        }
        let stmts: Vec<FStmt> = std::mem::take(&mut self.array_inits);
        match self.fns.iter_mut().position(|f| f.kind == FnKind::Init) {
            Some(i) => {
                let mut body = stmts;
                body.extend(std::mem::take(&mut self.fns[i].body));
                self.fns[i].body = body;
            }
            None => self.fns.insert(
                0,
                FnIr {
                    kind: FnKind::Init,
                    host_name: "init".into(),
                    lila_name: "init".into(),
                    params: Vec::new(),
                    defaults: Vec::new(),
                    destructured: Vec::new(),
                    body: stmts,
                    span: Span::default(),
                },
            ),
        }
    }

    // ---------------- classes (LAW 1: state & entities) ----------------

    fn parse_class(&mut self) -> Result<(), String> {
        let sp = self.sp();
        self.bump(); // class
        let name = self.expect_ident()?;
        if self.at_kw("extends") || self.at_kw("implements") {
            self.vi(
                sp,
                DiagCode::Law1State,
                "inheritance is outside the deterministic subset",
                "declare every field you need on the one class — LILA state is flat",
            );
            while !self.at_punct("{") && !matches!(self.peek(), Tok::Eof) {
                self.bump();
            }
        }
        self.expect_punct("{")?;
        let mut fields: Vec<FieldIr> = Vec::new();
        let mut ctor: Option<ClassCtor> = None;
        let mut methods: Vec<ClassMethod> = Vec::new();
        while !self.at_punct("}") {
            match self.peek().clone() {
                Tok::Eof => return Err(self.hard("unterminated class")),
                Tok::Punct(";") => {
                    self.bump();
                }
                Tok::Ident(k)
                    if k == "public" || k == "private" || k == "protected" || k == "readonly" =>
                {
                    self.bump();
                }
                Tok::Ident(k) if k == "static" => {
                    let s2 = self.sp();
                    self.bump();
                    self.vi(
                        s2,
                        DiagCode::FrontSyntax,
                        "static class members are not in the subset",
                        "a module-level `const` already means a LILA global — move it out of the class",
                    );
                    self.skip_member_tail();
                }
                Tok::Ident(k) if k == "constructor" => {
                    ctor = Some(self.parse_ctor(name.as_str())?);
                }
                Tok::Ident(k) if k == "get" || k == "set" => {
                    let s2 = self.sp();
                    self.bump();
                    self.vi(
                        s2,
                        DiagCode::Law1State,
                        "getters/setters are not in the subset",
                        "use a plain field plus a method",
                    );
                    self.skip_member_tail();
                }
                Tok::Ident(_) => {
                    let msp = self.sp();
                    let mname = self.expect_ident()?;
                    if self.at_punct("(") {
                        // a method -> a flat helper fn
                        self.expect_punct("(")?;
                        let params = self.parse_params_ts()?;
                        self.expect_punct(")")?;
                        if self.eat_punct(":") {
                            let _ = self.ident();
                        }
                        let body = self.parse_block()?;
                        // class methods do not carry defaults or destructured
                        // params yet; the parse still validates them
                        let (params, _defaults, _destructured) = params;
                        methods.push(ClassMethod { name: mname, params, body, span: msp });
                    } else {
                        // a field, with an optional type and default
                        let mut ty: Option<FieldTy> = None;
                        let mut is_arr = false;
                        if self.eat_punct(":") {
                            let tname = self.expect_ident()?;
                            match self.resolve_type_name(&tname, msp) {
                                TypeSpec::Ty(t) => ty = Some(t),
                                TypeSpec::FixedArray(t, _) => {
                                    ty = Some(t);
                                    is_arr = true;
                                }
                                TypeSpec::EntityRef(n) => {
                                    self.vi(
                                        msp,
                                        DiagCode::Law2Numbers,
                                        &format!("`{}` is not a LILA scalar type", n),
                                        "fields are numbers: fixed|f32|f64|u1..16|s1..16|i64|u64|bool|ang",
                                    );
                                }
                                TypeSpec::Chan { .. } => {
                                    self.vi(
                                        msp,
                                        DiagCode::Law3Collections,
                                        "a queue/stack is a game-wide channel, not a field",
                                        "declare it with `Lila.queue(\"Q\", 64)`",
                                    );
                                }
                            }
                            if self.eat_punct("[") {
                                self.expect_punct("]")?;
                                is_arr = true;
                            }
                        }
                        let mut default: Option<Lit> = None;
                        if self.eat_punct("=") {
                            default = self.parse_lit()?;
                        }
                        let _ = is_arr;
                        self.eat_punct(";");
                        let fty = ty
                            .or_else(|| default.as_ref().map(|l| number_literal_ty(self.lang, l)))
                            .unwrap_or(FieldTy::Fixed);
                        fields.push(FieldIr {
                            mangled: mname.clone(),
                            display: mname,
                            ty: fty,
                            arr: None,
                            default,
                            span: msp,
                        });
                    }
                }
                other => return Err(self.hard(&format!("bad class member: {:?}", other))),
            }
        }
        self.expect_punct("}")?;
        // the class becomes an entity only if something spawns it — a
        // module-level instance is flat globals + helpers instead
        self.classes.push(ClassDecl { name, fields, ctor, methods, span: sp });
        Ok(())
    }

    fn parse_ctor(&mut self, class: &str) -> Result<ClassCtor, String> {
        let sp = self.sp();
        self.bump(); // constructor
        self.expect_punct("(")?;
        let mut params: Vec<String> = Vec::new();
        while !self.at_punct(")") {
            let psp = self.sp();
            while self.eat_any_kw(&["public", "private", "protected", "readonly"]) {}
            let pn = self.expect_ident()?;
            if self.eat_punct(":") {
                let tname = self.expect_ident()?;
                let _ = self.resolve_type_name(&tname, psp);
            }
            params.push(pn);
            if !self.eat_punct(",") {
                break;
            }
        }
        self.expect_punct(")")?;
        if self.eat_punct(":") {
            let _ = self.ident();
        }
        let body = self.parse_block()?;
        let _ = class;
        Ok(ClassCtor { params, body, span: sp })
    }

    /// Skip the rest of a rejected class member (to `;` or a balanced block).
    fn skip_member_tail(&mut self) {
        while !self.at_punct(";") && !self.at_punct("{") && !self.at_punct("}") {
            if matches!(self.peek(), Tok::Eof) {
                return;
            }
            if self.at_punct("(") {
                self.skip_parens();
                continue;
            }
            self.bump();
        }
        if self.at_punct("{") {
            self.skip_braces();
        } else {
            self.eat_punct(";");
        }
    }

    /// Classes + module instances -> globals + helper fns (LAW 1's target).
    fn finalize_classes(&mut self) -> Result<(), String> {
        let classes = std::mem::take(&mut self.classes);
        let sngs = std::mem::take(&mut self.singletons);
        if classes.is_empty() && sngs.is_empty() {
            return Ok(());
        }
        let mut diags: Vec<FrontDiag> = Vec::new();
        let mut inst: InstMap = std::collections::HashMap::new();
        let mut extra: Vec<FnIr> = Vec::new();
        let records = self.records.clone();

        // pass 1 — validate every instance, resolve its fields to globals
        for s in &sngs {
            let cd = match classes.iter().find(|c| c.name == s.class) {
                Some(c) => c,
                None => {
                    diags.push(FrontDiag {
                        span: s.span,
                        code: DiagCode::FrontSyntax,
                        msg: format!("`new {}()` — no class named `{}` is declared", s.class, s.class),
                        hint: format!(
                            "declare `class {} {{ ... }}` in this file, or spawn pooled rows with `Lila.spawn({}, {{ ... }})`",
                            s.class, s.class
                        ),
                    });
                    continue;
                }
            };
            inst.insert(s.var.clone(), s.class.clone());
            let mut assigned: std::collections::HashMap<String, Lit> = std::collections::HashMap::new();
            let mut args: std::collections::HashMap<String, FExpr> = std::collections::HashMap::new();
            if let Some(ct) = &cd.ctor {
                if ct.params.len() != s.args.len() {
                    diags.push(FrontDiag {
                        span: s.span,
                        code: DiagCode::FrontSyntax,
                        msg: format!(
                            "`new {}()` takes {} argument(s), but {} were given",
                            cd.name,
                            ct.params.len(),
                            s.args.len()
                        ),
                        hint: "pass one value for every constructor parameter".into(),
                    });
                }
                for (p, a) in ct.params.iter().zip(s.args.iter()) {
                    args.insert(p.clone(), a.clone());
                }
                for st in &ct.body {
                    let mut ok = false;
                    if let FStmtKind::Assign { target, op: AssignKind::Set, expr } = &st.kind {
                        let field = match &target.kind {
                            FExprKind::Field { base, name }
                                if matches!(&base.kind, FExprKind::Ident(b) if b == "__this") =>
                            {
                                Some(name.clone())
                            }
                            _ => None,
                        };
                        let val = match &expr.kind {
                            FExprKind::Lit(l) => Some(l.clone()),
                            FExprKind::Ident(v) => match args.get(v).map(|e| &e.kind) {
                                Some(FExprKind::Lit(l)) => Some(l.clone()),
                                Some(FExprKind::Unary { op: UOp::Neg, expr: inner }) => match &inner.kind {
                                    FExprKind::Lit(l) => Some(Lit {
                                        text: format!("-{}", l.text),
                                        kind: l.kind,
                                    }),
                                    _ => None,
                                },
                                _ => None,
                            },
                            _ => None,
                        };
                        if let (Some(f), Some(v)) = (field, val) {
                            assigned.insert(f, v);
                            ok = true;
                        }
                    }
                    if !ok && !matches!(&st.kind, FStmtKind::Nop { .. }) {
                        diags.push(FrontDiag {
                            span: st.span,
                            code: DiagCode::Law1State,
                            msg: "a module-level instance is built at compile time — the constructor may only copy literal arguments into fields".into(),
                            hint: "keep the constructor to `this.field = param;` lines with literal arguments, and do the rest in update()".into(),
                        });
                    }
                }
            } else if !s.args.is_empty() {
                diags.push(FrontDiag {
                    span: s.span,
                    code: DiagCode::FrontSyntax,
                    msg: format!("class `{}` has no constructor, but `new {}(...)` passes values", cd.name, cd.name),
                    hint: "add a constructor, or initialize the fields where they are declared".into(),
                });
            }
            for f in &cd.fields {
                let gname = format!("{}_{}", s.var, f.display);
                let default = assigned.get(&f.display).cloned().or_else(|| f.default.clone());
                self.add_global(&gname, f.ty, default, f.span);
            }
        }

        // pass 2 — methods become flat helpers over those globals
        for s in &sngs {
            let cd = match classes.iter().find(|c| c.name == s.class) {
                Some(c) => c,
                None => continue,
            };
            for m in &cd.methods {
                let mut body = m.body.clone();
                let mut vars = EntityVars::new();
                resolve_stmts(
                    &mut body,
                    Some(s.var.as_str()),
                    &inst,
                    &classes,
                    &records,
                    &mut vars,
                    &mut diags,
                );
                extra.push(FnIr {
                    kind: FnKind::Helper,
                    host_name: format!("{}.{}", cd.name, m.name),
                    lila_name: format!("{}_{}", s.var, m.name),
                    params: m.params.clone(),
                    defaults: Vec::new(),
                    destructured: Vec::new(),
                    body,
                    span: m.span,
                });
            }
        }

        // pass 3 — resolve method/field accesses in every ordinary fn
        for f in self.fns.iter_mut() {
            let mut vars = EntityVars::new();
            for p in &f.params {
                if let ParamTy::Entity(t) = &p.ty {
                    vars.insert(p.name.clone(), t.clone());
                }
            }
            resolve_stmts(&mut f.body, None, &inst, &classes, &records, &mut vars, &mut diags);
        }

        // pass 4 — a SPAWNED class: its methods become entity-parameter
        // helpers (`Bullet_step(e: Bullet)`), because a LILA helper can take
        // an entity. `this` is that first parameter.
        for c in &classes {
            if inst.values().any(|n| n == &c.name) {
                continue;
            }
            if !c.methods.is_empty() && !self.entities.iter().any(|e| e.name == c.name) {
                self.entities.push(EntityIr {
                    name: c.name.clone(),
                    role: Role::Entity,
                    fields: c.fields.clone(),
                    span: c.span,
                });
            }
            for m in &c.methods {
                let self_name = "self_".to_string();
                let mut params = vec![ParamIr {
                    name: self_name.clone(),
                    ty: ParamTy::Entity(c.name.clone()),
                    span: m.span,
                }];
                params.extend(m.params.clone());
                let mut vars = EntityVars::new();
                vars.insert(self_name.clone(), c.name.clone());
                let mut body = m.body.clone();
                resolve_stmts(
                    &mut body,
                    Some(self_name.as_str()),
                    &inst,
                    &classes,
                    &records,
                    &mut vars,
                    &mut diags,
                );
                extra.push(FnIr {
                    kind: FnKind::Helper,
                    host_name: format!("{}.{}", c.name, m.name),
                    lila_name: format!("{}_{}", c.name, m.name),
                    params,
                    defaults: Vec::new(),
                    destructured: Vec::new(),
                    body,
                    span: m.span,
                });
            }
        }

        // a spawned class is an entity (pooled rows, per-entity update/draw)
        let spawned = self.spawned_names();
        for c in &classes {
            if spawned.contains(&c.name) && !self.entities.iter().any(|e| e.name == c.name) {
                self.entities.push(EntityIr {
                    name: c.name.clone(),
                    role: Role::Entity,
                    fields: c.fields.clone(),
                    span: c.span,
                });
            }
        }

        self.fns.extend(extra);
        self.viol.extend(diags);
        Ok(())
    }

    /// Every entity type this program spawns or pushes (classes use this to
    /// decide whether they need an entity declaration at all).
    fn spawned_names(&self) -> std::collections::HashSet<String> {
        fn walk(stmts: &[FStmt], out: &mut std::collections::HashSet<String>) {
            for s in stmts {
                match &s.kind {
                    FStmtKind::Spawn { ty, .. } => {
                        out.insert(ty.clone());
                    }
                    FStmtKind::PoolPush { pool, .. } => {
                        out.insert(pool.clone());
                    }
                    FStmtKind::If { then, els, .. } => {
                        walk(then, out);
                        walk(els, out);
                    }
                    FStmtKind::While { body, .. }
                    | FStmtKind::ForEnt { body, .. }
                    | FStmtKind::ForNum { body, .. } => walk(body, out),
                    _ => {}
                }
            }
        }
        let mut out: std::collections::HashSet<String> = self
            .pool_refs
            .iter()
            .map(|(n, _, _)| n.clone())
            .collect();
        for f in &self.fns {
            walk(&f.body, &mut out);
        }
        out
    }

    // ---------------- total-recovery helpers ----------------

    fn parse_body_block(&mut self) -> Result<Vec<FStmt>, String> {
        if self.at_punct("{") {
            self.parse_block()
        } else {
            let s = self.parse_stmt()?;
            let mut out = vec![s];
            out.append(&mut self.pending);
            Ok(out)
        }
    }

    fn skip_parens(&mut self) {
        if !self.eat_punct("(") {
            return;
        }
        let mut depth = 1usize;
        while depth > 0 {
            match self.peek() {
                Tok::Eof => return,
                Tok::Punct("(") => {
                    depth += 1;
                    self.bump();
                }
                Tok::Punct(")") => {
                    depth -= 1;
                    self.bump();
                }
                _ => {
                    self.bump();
                }
            }
        }
    }

    /// Is there an `=>` right after the parenthesised group at the cursor?
    fn arrow_ahead(&self) -> bool {
        let mut depth = 0usize;
        let mut i = self.pos;
        while i < self.toks.len() {
            match &self.toks[i].tok {
                Tok::Punct("(") => depth += 1,
                Tok::Punct(")") => {
                    depth -= 1;
                    if depth == 0 {
                        return matches!(self.toks.get(i + 1).map(|t| &t.tok), Some(Tok::Punct("=>")));
                    }
                }
                Tok::Eof => return false,
                _ => {}
            }
            i += 1;
        }
        false
    }

    fn reject_arrow(&mut self, sp: Span) -> Result<(), String> {
        self.skip_parens();
        self.eat_punct("=>");
        if self.at_punct("{") {
            self.skip_braces();
        } else {
            let _ = self.parse_expr();
        }
        self.vi(
            sp,
            DiagCode::Law1State,
            "arrow functions are values that carry captured state — LILA has no function values",
            "name the behaviour as a top-level function and call it: `function move(dx: number, dy: number) { ... }`",
        );
        Ok(())
    }

    fn parse_console_stmt(&mut self, sp: Span) -> Result<FStmt, String> {
        self.bump(); // console
        let mut what = String::new();
        if self.eat_punct(".") {
            what = self.ident().unwrap_or_default();
        }
        // the arguments have no effect in a cartridge — skip them whole
        // (strings and template literals included, so nothing is rejected)
        self.skip_parens();
        self.eat_punct(";");
        Ok(FStmt {
            span: sp,
            kind: FStmtKind::Nop {
                note: format!(
                    "console.{} dropped — a cartridge has no console; show state with Lila.num(...) or Lila.text(...)",
                    what
                ),
            },
        })
    }

    // ---------------- records (object literals) ----------------

    /// `{ a: 1.0, b: 2 }` -> one flat global per scalar field (`p_a`, `p_b`).
    /// Returns the statements that re-establish the values at the point the
    /// literal is written (module level: the defaults already are the values;
    /// inside a function: the cells are re-assigned, so the literal means
    /// what it says).
    fn object_record(&mut self, name: &str, flat: Vec<FExpr>, sp: Span) -> Option<Vec<FStmt>> {
        let mut it = flat.into_iter();
        let mut fields: Vec<String> = Vec::new();
        let mut resets: Vec<FStmt> = Vec::new();
        while let Some(k) = it.next() {
            let key = match k.kind {
                FExprKind::Ident(k) => k,
                _ => continue,
            };
            let val = match it.next() {
                Some(v) => v,
                None => break,
            };
            let lit = match &val.kind {
                FExprKind::Lit(l) => Some(l.clone()),
                FExprKind::Unary { op: UOp::Neg, expr: inner } => match &inner.kind {
                    FExprKind::Lit(l) => Some(Lit { text: format!("-{}", l.text), kind: l.kind }),
                    _ => None,
                },
                _ => None,
            };
            let lit = match lit {
                Some(l) => l,
                None => {
                    self.vi(
                        val.span,
                        DiagCode::Law1State,
                        &format!(
                            "record field `{}.{}` must start from a number or bool literal",
                            name, key
                        ),
                        "LILA needs each field's width at compile time — assign computed values from update()",
                    );
                    continue;
                }
            };
            let gname = format!("{}_{}", name, key);
            self.add_global(&gname, number_literal_ty(self.lang, &lit), Some(lit.clone()), sp);
            resets.push(FStmt {
                span: sp,
                kind: FStmtKind::Assign {
                    target: FExpr { span: sp, kind: FExprKind::Ident(gname) },
                    op: AssignKind::Set,
                    expr: FExpr { span: sp, kind: FExprKind::Lit(lit) },
                },
            });
            fields.push(key);
        }
        if fields.is_empty() {
            return None;
        }
        self.records.insert(name.to_string(), fields);
        Some(resets)
    }

    /// The final access pass: record fields (`p.x` -> `p_x`) everywhere, and
    /// any method marker left unresolved gets its plain-words diagnosis.
    fn finalize_records(&mut self) {
        let records = self.records.clone();
        let inst: InstMap = std::collections::HashMap::new();
        let classes: Vec<ClassDecl> = Vec::new();
        let mut diags: Vec<FrontDiag> = Vec::new();
        for f in self.fns.iter_mut() {
            let mut vars = EntityVars::new();
            for p in &f.params {
                if let ParamTy::Entity(t) = &p.ty {
                    vars.insert(p.name.clone(), t.clone());
                }
            }
            resolve_stmts(&mut f.body, None, &inst, &classes, &records, &mut vars, &mut diags);
        }
        self.viol.extend(diags);
    }

    // ---------------- arrow functions (as small helpers) ----------------

    /// Is the cursor at the start of an arrow function (`(a) => …` / `a => …`)?
    fn at_arrow(&self) -> bool {
        if self.at_punct("(") {
            return self.arrow_ahead();
        }
        if matches!(self.peek(), Tok::Ident(_)) {
            return matches!(
                self.toks.get(self.pos + 1).map(|t| &t.tok),
                Some(Tok::Punct("=>"))
            );
        }
        false
    }

    /// Parse `(a: number, b: number) => expr|{ … }` (or `a => expr`).
    fn parse_arrow_fn(&mut self) -> Result<(Vec<ParamIr>, Vec<FStmt>, Span), String> {
        let sp = self.sp();
        let mut params: Vec<ParamIr> = Vec::new();
        if self.eat_punct("(") {
            while !self.at_punct(")") {
                let psp = self.sp();
                let pname = self.expect_ident()?;
                let mut ty = ParamTy::Scalar(FieldTy::Fixed);
                if self.eat_punct(":") {
                    let tname = self.expect_ident()?;
                    ty = match self.resolve_type_name(&tname, psp) {
                        TypeSpec::Ty(t) => ParamTy::Scalar(t),
                        TypeSpec::EntityRef(n) => ParamTy::Entity(n),
                        _ => {
                            self.vi(
                                psp,
                                DiagCode::FrontSyntax,
                                &format!("arrow parameter type `{}` is not scalar", tname),
                                "params are a LILA scalar (`number`) or an entity type",
                            );
                            ParamTy::Scalar(FieldTy::Fixed)
                        }
                    };
                }
                params.push(ParamIr { name: pname, ty, span: psp });
                if !self.eat_punct(",") {
                    break;
                }
            }
            self.expect_punct(")")?;
        } else {
            let psp = self.sp();
            let pname = self.expect_ident()?;
            params.push(ParamIr {
                name: pname,
                ty: ParamTy::Scalar(FieldTy::Fixed),
                span: psp,
            });
        }
        self.expect_punct("=>")?;
        let body = if self.at_punct("{") {
            self.parse_block()?
        } else {
            let e = self.parse_expr()?;
            vec![FStmt { span: e.span, kind: FStmtKind::Return(Some(e)) }]
        };
        Ok((params, body, sp))
    }

    /// The first name an arrow body reads that is neither a parameter nor
    /// module-level state — that is a closure capture, which LILA cannot do.
    fn local_capture(&self, params: &[ParamIr], body: &[FStmt]) -> Option<(String, Span)> {
        let mut allowed: std::collections::HashSet<String> =
            params.iter().map(|p| p.name.clone()).collect();
        for g in &self.globals {
            allowed.insert(g.display.clone());
        }
        for a in self.arrays.keys() {
            allowed.insert(a.clone());
        }
        for r in self.records.keys() {
            allowed.insert(r.clone());
        }
        for s in &self.singletons {
            allowed.insert(s.var.clone());
        }
        for b in FRONT_BUILTINS {
            allowed.insert((*b).to_string());
        }
        let mut found: Option<(String, Span)> = None;
        walk_stmts(body, &mut |_s, e| {
            walk_expr(e, &mut |x| {
                if found.is_none() {
                    if let FExprKind::Ident(n) = &x.kind {
                        if !allowed.contains(n.as_str()) {
                            found = Some((n.clone(), x.span));
                        }
                    }
                }
            });
        });
        found
    }

    /// Register an arrow as a plain LILA helper. Returns a note for the
    /// emitted text, or a rejection when the arrow captures a local.
    fn arrow_helper(&mut self, name: &str, sp: Span) -> Result<FStmt, String> {
        let (params, body, asp) = self.parse_arrow_fn()?;
        if let Some((cap, csp)) = self.local_capture(&params, &body) {
            self.vi(
                csp,
                DiagCode::Law1State,
                &format!(
                    "the arrow function `{}` captures `{}` — a closure is not possible in LILA",
                    name, cap
                ),
                &format!(
                    "pass the value in as a parameter (add `{}: number` to the arrow's parameter list), or write the helper at module level and call it",
                    cap
                ),
            );
        }
        let _ = sp;
        self.fns.push(FnIr {
            kind: FnKind::Helper,
            host_name: name.to_string(),
            lila_name: name.to_string(),
            params,
            defaults: Vec::new(),
            destructured: Vec::new(),
            body,
            span: asp,
        });
        Ok(FStmt {
            span: asp,
            kind: FStmtKind::Nop {
                note: format!("`{}` is a helper function, not state — it becomes a top-level fn", name),
            },
        })
    }

    // ---------------- warnings ----------------

    /// A note that does not stop the build: the mapping is right, but the
    /// result carries a risk the developer must know about.
    fn warn(&mut self, span: Span, code: DiagCode, msg: &str, hint: &str) {
        self.warns.push(FrontDiag {
            span,
            code,
            msg: msg.to_string(),
            hint: hint.to_string(),
        });
    }

    /// A local array literal is declared once in the cartridge and refilled
    /// where the literal is written. That is exact for one call — but a fn
    /// that calls itself runs twice on the SAME cells, so the inner call
    /// overwrites what the outer call is still using. Warn; never reject.
    fn warn_local_array_recursion(&mut self) {
        if self.local_arrays.is_empty() || self.fns.is_empty() {
            return;
        }
        let n = self.fns.len();
        let mut idx: std::collections::HashMap<&str, usize> = std::collections::HashMap::new();
        for (i, f) in self.fns.iter().enumerate() {
            idx.entry(f.lila_name.as_str()).or_insert(i);
        }
        let mut callees: Vec<Vec<usize>> = vec![Vec::new(); n];
        let mut has_local: Vec<bool> = vec![false; n];
        for (i, f) in self.fns.iter().enumerate() {
            let mut out: Vec<usize> = Vec::new();
            let mut arr = false;
            walk_stmts(&f.body, &mut |s, e| {
                if let FStmtKind::CallStmt { name, .. } = &s.kind {
                    if let Some(j) = idx.get(name.as_str()) {
                        out.push(*j);
                    }
                }
                match &e.kind {
                    FExprKind::Call { name, .. } => {
                        if let Some(j) = idx.get(name.as_str()) {
                            out.push(*j);
                        }
                    }
                    FExprKind::Index { base, .. } => {
                        if let FExprKind::Ident(b) = &base.kind {
                            if self.local_arrays.contains(b) {
                                arr = true;
                            }
                        }
                    }
                    FExprKind::Ident(b) => {
                        if self.local_arrays.contains(b) {
                            arr = true;
                        }
                    }
                    _ => {}
                }
            });
            callees[i] = out;
            has_local[i] = arr;
        }
        // reachability, iterative so a deep chain can never overflow
        let mut hits: Vec<(Span, String)> = Vec::new();
        for start in 0..n {
            if !has_local[start] || callees[start].is_empty() {
                continue;
            }
            let mut seen = vec![false; n];
            let mut stack = callees[start].clone();
            let mut budget = 200_000usize;
            let mut recursive = false;
            while let Some(c) = stack.pop() {
                if c == start {
                    recursive = true;
                    break;
                }
                if seen[c] {
                    continue;
                }
                seen[c] = true;
                budget = budget.saturating_sub(1);
                if budget == 0 {
                    break;
                }
                for &nx in &callees[c] {
                    stack.push(nx);
                }
            }
            if recursive {
                hits.push((self.fns[start].span, self.fns[start].lila_name.clone()));
            }
        }
        for (span, name) in hits {
            self.warn(
                span,
                DiagCode::Law3Collections,
                &format!(
                    "`{}` declares a local array and calls itself — the array's cells are cart state, so a nested call overwrites the cells the outer call still uses",
                    name
                ),
                "keep the array literal out of the recursive path, or pass the one cell you need as a parameter — the lowering never allocates, so the same cells are shared by every call",
            );
        }
    }

    fn finalize_pools(&mut self) {
        for (name, cap, sp) in std::mem::take(&mut self.pool_refs) {
            match self.entities.iter_mut().find(|e| e.name == name) {
                Some(e) => e.role = Role::Pool(cap),
                None => {
                    self.vi(
                        sp,
                        DiagCode::FrontSyntax,
                        &format!("Lila.pool({}) — no such interface declared", name),
                        "declare `interface Name { ... }` first",
                    );
                }
            }
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn parse_ok(lang: HostLang, src: &str) -> LilaFrontIr {
        parse_host(lang, "game.ts", src).expect("parse should succeed")
    }

    fn parse_err(lang: HostLang, src: &str) -> String {
        parse_host(lang, "game.ts", src).expect_err("parse should fail")
    }

    #[test]
    fn ts_interface_lowers_to_entity_with_spans() {
        let ir = parse_ok(
            HostLang::TypeScript,
            "interface Enemy {\n  x: fixed;\n  hp: u8 = 3;\n  trail: FixedArray<fixed, 16>;\n}\n",
        );
        assert_eq!(ir.entities.len(), 1);
        let e = &ir.entities[0];
        assert_eq!(e.name, "Enemy");
        assert_eq!(e.fields[0].ty, FieldTy::Fixed);
        assert_eq!(e.fields[1].ty, FieldTy::U(8));
        assert_eq!(e.fields[1].default.as_ref().unwrap().text, "3");
        assert_eq!(e.fields[2].arr, Some(16));
        assert_eq!(e.span.line, 1);
        assert_eq!(e.fields[1].span.line, 3);
    }

    #[test]
    fn ts_config_calls_build_the_render_spec() {
        let src = r#"
            Lila.world({ space: "iso_2_5d", camera: "fixed_angle", angle: 35, bounds: [128, 96, 24] });
            Lila.entities({ terrain: ["static_grid", 2048], actors: ["dynamic_sprites", 64] });
            Lila.lighting({ sun: [-4, -8, -3, "soft_penumbra"], lamps: 4 });
            Lila.style({ light: [0.30, 0.62, 0.85], quantize: 24 });
        "#;
        let ir = parse_ok(HostLang::TypeScript, src);
        let rs = ir.render_spec.expect("render spec");
        let w = rs.world.expect("world");
        assert_eq!(w.space, "iso_2_5d");
        assert_eq!(w.camera, "fixed_angle");
        assert_eq!(w.angle, Some(35.0));
        assert_eq!(w.bounds, Some((128, 96, 24)));
        assert_eq!(rs.layers.len(), 2);
        assert_eq!(rs.layers[0].class, "static_grid");
        assert_eq!(rs.layers[0].max_n, 2048);
        let l = rs.lighting.expect("lighting");
        assert_eq!(l.sun.as_ref().unwrap().0, "-4 -8 -3");
        assert!(l.sun.as_ref().unwrap().1);
        assert_eq!(l.lamps, 4);
        assert_eq!(rs.style.unwrap().cel.unwrap().len(), 3);
    }

    #[test]
    fn ts_functions_map_the_fn_kinds() {
        let src = r#"
            interface Orb { x: fixed; }
            function init() {}
            function update() {}
            function update(e: Orb) {}
            function draw(e: Orb) {}
            function draw() {}
            function placeRock(c: u8) { return; }
        "#;
        let ir = parse_ok(HostLang::TypeScript, src);
        let kinds: Vec<FnKind> = ir.fns.iter().map(|f| f.kind).collect();
        assert_eq!(
            kinds,
            vec![
                FnKind::Init,
                FnKind::Update0,
                FnKind::UpdateEnt,
                FnKind::DrawEnt,
                FnKind::Draw0,
                FnKind::Helper
            ]
        );
        assert_eq!(ir.fns[5].lila_name, "placeRock");
    }

    #[test]
    fn law1_rejects_reference_types_with_spans() {
        // a class of scalar fields is now accepted — no longer a rejection
        // (an unspawned, uninstantiated class emits nothing)
        let ir = parse_ok(HostLang::TypeScript, "class Foo {\n  x: number;\n}\n");
        assert!(ir.entities.is_empty());

        let err = parse_err(HostLang::TypeScript, "interface E { name: string; }\n");
        assert!(err.contains("reference type"), "{}", err);
        assert!(err.contains("--> game.ts:1"), "{}", err);
    }

    #[test]
    fn module_state_becomes_flat_globals() {
        let ir = parse_ok(
            HostLang::TypeScript,
            "const SIZE = 4;\nlet aim = 1.5;\nlet dir = -3;\n",
        );
        assert_eq!(ir.globals.len(), 3);
        assert_eq!(ir.globals[0].display, "SIZE");
        assert_eq!(ir.globals[0].ty, FieldTy::U(16));
        // the number rule: a TS `number` value is native f32 (slice 1 part 2)
        assert_eq!(ir.globals[1].ty, FieldTy::F32);
        assert_eq!(ir.globals[2].ty, FieldTy::S(16));
        assert_eq!(ir.globals[2].default.as_ref().unwrap().text, "-3");
        // a string cannot be stored: named rejection with the text-atom fix
        let err = parse_err(HostLang::TypeScript, "const label = \"SCORE\";\n");
        assert!(err.contains("law-1/state"), "{}", err);
        assert!(err.contains("textSource"), "{}", err);
    }

    #[test]
    fn a_module_instance_becomes_globals_and_helpers() {
        let src = r#"
            class Player {
                x: number = 1;
                hp: number = 3;
                constructor(x: number) { this.x = x; }
                move(dx: number) { this.x += dx; }
                hurt(n: number) { this.hp -= n; }
            }
            const p = new Player(48);
            function update() { p.move(1.0); p.hurt(1); }
        "#;
        let ir = parse_ok(HostLang::TypeScript, src);
        // fields -> globals, the constructor argument wins over the default
        let x = ir.globals.iter().find(|g| g.display == "p_x").expect("p_x");
        assert_eq!(x.default.as_ref().unwrap().text, "48");
        assert!(ir.globals.iter().any(|g| g.display == "p_hp"));
        // methods -> helpers, calls resolved
        assert!(ir.fns.iter().any(|f| f.lila_name == "p_move"));
        assert!(ir.fns.iter().any(|f| f.lila_name == "p_hurt"));
        let update = ir.fns.iter().find(|f| f.kind == FnKind::Update0).expect("update");
        match &update.body[0].kind {
            FStmtKind::CallStmt { name, .. } => assert_eq!(name, "p_move"),
            other => panic!("expected a helper call, got {:?}", other),
        }
        // no entity was declared: nothing spawns a Player
        assert!(ir.entity("Player").is_none());
    }

    #[test]
    fn a_spawned_class_becomes_an_entity() {
        let src = r#"
            class Bullet { x: number = 0; y: number = 0; ttl: number = 60; }
            Lila.game({ title: "B", width: 96, height: 64, wrap: false });
            function init() { Lila.spawn(Bullet, { x: 1.0, y: 2.0 }); }
        "#;
        let ir = parse_ok(HostLang::TypeScript, src);
        let e = ir.entity("Bullet").expect("entity");
        assert_eq!(e.fields.len(), 3);
        assert_eq!(e.fields[0].ty, FieldTy::F32);
        // a method on a spawned-only class becomes an entity-param helper
        let ir = parse_ok(
            HostLang::TypeScript,
            "class B { x: number = 0; m(n: number) { this.x += n; } }\nLila.game({ title: \"B\", width: 96, height: 64, wrap: false });\nfunction init() { Lila.spawn(B, { x: 1.0 }); }\nfunction tick(e: B) { e.m(1.0); }\n",
        );
        let h = ir.fns.iter().find(|f| f.lila_name == "B_m").expect("B_m helper");
        assert_eq!(h.kind, FnKind::Helper);
        assert!(matches!(&h.params[0].ty, ParamTy::Entity(n) if n == "B"));
        let tick = ir.fns.iter().find(|f| f.lila_name == "tick").expect("tick");
        match &tick.body[0].kind {
            FStmtKind::CallStmt { name, args } => {
                assert_eq!(name, "B_m");
                assert!(matches!(&args[0].kind, FExprKind::Ident(n) if n == "e"));
            }
            other => panic!("expected a helper call, got {:?}", other),
        }
    }

    #[test]
    fn array_literals_become_fixed_arrays_with_an_init_fill() {
        let ir = parse_ok(HostLang::TypeScript, "const xs = [1.0, 2.0, 3.0];\n");
        let xs = ir.globals.iter().find(|g| g.display == "xs").expect("xs");
        assert_eq!(xs.arr, Some(3));
        assert_eq!(xs.ty, FieldTy::Fixed);
        assert!(ir.globals.iter().any(|g| g.display == "xs_n"));
        let init = ir.fns.iter().find(|f| f.kind == FnKind::Init).expect("init");
        assert_eq!(init.body.len(), 3);
        // a literal INSIDE a function is declared once and refilled where it
        // is written — the cells never allocate at run time
        let ir = parse_ok(HostLang::TypeScript, "function update() { let a = [1.0, 2.0]; }");
        let a = ir.globals.iter().find(|g| g.display == "a").expect("a");
        assert_eq!(a.arr, Some(2));
        let update = ir.fns.iter().find(|f| f.kind == FnKind::Update0).expect("update");
        let stores = update
            .body
            .iter()
            .filter(|s| matches!(&s.kind, FStmtKind::Assign { target, .. } if matches!(target.kind, FExprKind::Index { .. })))
            .count();
        assert_eq!(stores, 2);
    }

    #[test]
    fn math_lowers_to_deterministic_forms() {
        let mut ir = parse_ok(
            HostLang::TypeScript,
            "function update() { let a = Math.sqrt(4.0); let b = Math.pow(2, 3); }",
        );
        crate::front::laws::apply(&mut ir).expect("laws");
        let body = &ir.fns[0].body;
        match &body[0].kind {
            FStmtKind::Let { expr, .. } => {
                // Math.sqrt on a TS number is the hardware f32 root
                assert_eq!(crate::front::emit_lila::emit_expr(expr), "fsqrt(f32(4.0))");
            }
            other => panic!("expected let, got {:?}", other),
        }
        match &body[1].kind {
            FStmtKind::Let { expr, .. } => assert_eq!(crate::front::emit_lila::emit_expr(expr), "__f32pow(f32(2), f32(3))"),
            other => panic!("expected let, got {:?}", other),
        }
        // a runtime exponent routes to the deterministic FMA polynomial too
        let mut ir = parse_ok(
            HostLang::TypeScript,
            "function update() { let n = 2; let b = Math.pow(2, n); }",
        );
        crate::front::laws::apply(&mut ir).expect("laws");
        match &ir.fns[0].body[1].kind {
            FStmtKind::Let { expr, .. } => {
                let s = crate::front::emit_lila::emit_expr(expr);
                assert!(s.contains("__f32pow") || s.contains("sim_pow"), "{}", s);
            }
            other => panic!("expected let, got {:?}", other),
        }
    }

    #[test]
    fn console_log_is_dropped_and_never_rejects_its_arguments() {
        let ir = parse_ok(
            HostLang::TypeScript,
            "function update() { console.log(\"a\", 1.0); console.log(`x ${1.0}`); }",
        );
        match &ir.fns[0].body[0].kind {
            FStmtKind::Nop { note } => assert!(note.contains("console.log"), "{}", note),
            other => panic!("expected a no-op, got {:?}", other),
        }
    }

    #[test]
    fn increments_strict_equality_and_templates_are_total() {
        let ir = parse_ok(
            HostLang::TypeScript,
            "function update() { let j = 0; j++; if (j === 1) { j = 2; } }",
        );
        match &ir.fns[0].body[1].kind {
            FStmtKind::Assign { op, .. } => assert_eq!(*op, AssignKind::Add),
            other => panic!("expected an increment, got {:?}", other),
        }
        // a template literal outside console.log is a named rejection
        let err = parse_err(HostLang::TypeScript, "function update() { let s = `a`; }");
        assert!(err.contains("law-1/state"), "{}", err);
        // and it never panics the lexer
        let err = parse_err(HostLang::TypeScript, "function update() { let s = `a ${`; }");
        assert!(err.contains("error"), "{}", err);
    }

    #[test]
    fn law2_rejects_32bit_ints_and_maps_math() {
        let err = parse_err(HostLang::TypeScript, "interface E { big: i32; }\n");
        assert!(err.contains("law-2/numbers"), "{}", err);
        assert!(err.contains("16"), "{}", err);

        let ir = parse_ok(HostLang::TypeScript, "function update() { let s = Math.sin(0.5); }");
        let f = &ir.fns[0];
        match &f.body[0].kind {
            FStmtKind::Let { expr, .. } => match &expr.kind {
                FExprKind::Call { name, .. } => assert_eq!(name, "sin"),
                other => panic!("expected call, got {:?}", other),
            },
            other => panic!("expected let, got {:?}", other),
        }
    }

    #[test]
    fn law2_blocks_nondeterministic_apis_and_intercepts_ts_clock_rng() {
        // Slice 2: Date.now/performance.now/Math.random route to liblila_sim.
        let ir = parse_ok(
            HostLang::TypeScript,
            "function update() { let t = Date.now(); let r = Math.random(); let p = performance.now(); }",
        );
        let names: Vec<String> = ir.fns[0]
            .body
            .iter()
            .filter_map(|s| match &s.kind {
                FStmtKind::Let { expr, .. } => match &expr.kind {
                    FExprKind::Call { name, .. } => Some(name.clone()),
                    _ => None,
                },
                _ => None,
            })
            .collect();
        assert_eq!(names, vec!["sim_now_ms", "sim_random", "sim_now_ms"]);

        let err = parse_err(
            HostLang::CSharp,
            "public static class S { public static void Update() { var n = DateTime.Now; } }",
        );
        assert!(err.contains("wall-clock"), "{}", err);
    }

    #[test]
    fn law3_rejects_heap_collections() {
        let err = parse_err(HostLang::TypeScript, "function update() { let a = new List<number>(); }");
        assert!(err.contains("law-3/collections"), "{}", err);

        let err = parse_err(HostLang::TypeScript, "interface E { xs: List<number>; }");
        assert!(err.contains("heap collection"), "{}", err);
    }

    #[test]
    fn ts_statements_lower_to_the_ir_shapes() {
        let src = r#"
            interface Orb { x: fixed; y: fixed; r: fixed; }
            function update() {
              let i = 0;
              while (i < 4) {
                Lila.spawn(Orb, { x: 1.0, y: 2.0, r: 0.5 });
                i = i + 1;
              }
              for (const o of Lila.all(Orb)) {
                Lila.kill(o);
              }
              for (let k = 0; k < 8; k++) {
                let q = k % 2;
              }
            }
        "#;
        let ir = parse_ok(HostLang::TypeScript, src);
        let body = &ir.fns[0].body;
        assert!(matches!(body[0].kind, FStmtKind::Let { .. }));
        assert!(matches!(body[1].kind, FStmtKind::While { .. }));
        match &body[1].kind {
            FStmtKind::While { body, .. } => match &body[0].kind {
                FStmtKind::Spawn { ty, fields } => {
                    assert_eq!(ty, "Orb");
                    assert_eq!(fields.len(), 3);
                    assert_eq!(fields[0].0, "x");
                }
                other => panic!("spawn expected, got {:?}", other),
            },
            other => panic!("while expected, got {:?}", other),
        }
        match &body[2].kind {
            FStmtKind::ForEnt { var, ty, body } => {
                assert_eq!((var.as_str(), ty.as_str()), ("o", "Orb"));
                assert!(matches!(body[0].kind, FStmtKind::Kill(_)));
            }
            other => panic!("for-ent expected, got {:?}", other),
        }
        assert!(matches!(body[3].kind, FStmtKind::ForNum { .. }));
    }

    #[test]
    fn key_usage_collects_the_atom_table() {
        let ir = parse_ok(
            HostLang::TypeScript,
            "function update() { if (Lila.key(\"left\")) { } if (Lila.key(\"fire\")) { } }",
        );
        let rs = ir.render_spec.expect("rs");
        assert!(rs.keys.contains(&"left".to_string()));
        assert!(rs.keys.contains(&"fire".to_string()));
    }

    #[test]
    fn cs_structs_attributes_and_static_classes_parse() {
        let src = r#"
            using System;

            [LilaGame(Title = "CS FRONT", Width = 96, Height = 64, Wrap = false)]
            [LilaWorld(Space = "iso_2_5d", Camera = "fixed_angle", Angle = 35, Bounds = "128 96 24")]
            [LilaLayer(Name = "terrain", Kind = "static_grid", Max = 2048)]
            [LilaLighting(Sun = "-4 -8 -3 soft_penumbra", Lamps = 4)]
            [LilaStyle(Cel = "0.30 0.62 0.85", Sun = "1 2 1", Quantize = 24)]

            public struct Enemy {
                public fixed x;
                public u8 hp = 3;
            }

            [LilaPool(Capacity = 256)]
            public struct Trail {
                public fixed px;
                public u8 life = 30;
            }

            public static class Systems {
                public static u16 t = 0;
                public static fixed aim = 48.0;

                public static void Init() {
                    Lila.Spawn(new Enemy { x = 1.0, hp = 5 });
                }
                public static void Update(ref Enemy e) {
                    e.x = e.x + 1.5;
                    t = t + 1;
                }
                public static void Draw(in Enemy e) {
                    Lila.Drawq("orbs", e.x, 1.0, 2.0, 0.5, 0, 0x8844CCFF);
                }
            }
        "#;
        let ir = parse_ok(HostLang::CSharp, src);
        assert_eq!(ir.game.as_ref().unwrap().title, "CS FRONT");
        let rs = ir.render_spec.expect("rs");
        assert_eq!(rs.world.as_ref().unwrap().space, "iso_2_5d");
        assert_eq!(rs.layers[0].max_n, 2048);
        assert_eq!(ir.entities.len(), 2);
        assert!(matches!(ir.entities[1].role, Role::Pool(256)));
        assert_eq!(ir.globals.len(), 2);
        assert_eq!(ir.globals[0].ty, FieldTy::U(16));
        let kinds: Vec<FnKind> = ir.fns.iter().map(|f| f.kind).collect();
        assert_eq!(kinds, vec![FnKind::Init, FnKind::UpdateEnt, FnKind::DrawEnt]);
        match &ir.fns[0].body[0].kind {
            FStmtKind::Spawn { ty, fields } => {
                assert_eq!(ty, "Enemy");
                assert_eq!(fields.len(), 2);
            }
            other => panic!("spawn expected, got {:?}", other),
        }
        match &ir.fns[2].body[0].kind {
            FStmtKind::DrawQ { arch, args } => {
                assert_eq!(arch, "orbs");
                assert_eq!(args.len(), 6);
            }
            other => panic!("drawq expected, got {:?}", other),
        }
    }

    #[test]
    fn cs_foreach_and_math_map() {
        let src = r#"
            public struct Orb { public fixed x; }
            public static class S {
                public static void Update() {
                    foreach (var o in Lila.All<Orb>()) {
                        var d = Math.Abs(o.x);
                    }
                }
            }
        "#;
        let ir = parse_ok(HostLang::CSharp, src);
        match &ir.fns[0].body[0].kind {
            FStmtKind::ForEnt { var, ty, .. } => {
                assert_eq!((var.as_str(), ty.as_str()), ("o", "Orb"));
            }
            other => panic!("foreach expected, got {:?}", other),
        }
    }

    #[test]
    fn arrows_become_helpers_and_a_capture_is_rejected() {
        // no capture: a plain helper fn, and the `let` erases to a no-op
        let ir = parse_ok(
            HostLang::TypeScript,
            "const twice = (x: number) => x * 2;\nfunction update() { let y = twice(3.0); }",
        );
        let h = ir.fns.iter().find(|f| f.lila_name == "twice").expect("twice");
        assert_eq!(h.kind, FnKind::Helper);
        assert_eq!(h.params.len(), 1);
        let update = ir.fns.iter().find(|f| f.kind == FnKind::Update0).expect("update");
        match &update.body[0].kind {
            FStmtKind::Let { expr, .. } => match &expr.kind {
                FExprKind::Call { name, .. } => assert_eq!(name, "twice"),
                other => panic!("expected a call, got {:?}", other),
            },
            other => panic!("expected a let, got {:?}", other),
        }
        // a local arrow with no capture works too
        parse_ok(
            HostLang::TypeScript,
            "function update() { const f = (x) => x; let y = f(1.0); }",
        );
        // a capture is impossible in LILA: named rejection, plain fix
        let err = parse_err(
            HostLang::TypeScript,
            "function update() { let k = 2; const f = (x: number) => x * k; }",
        );
        assert!(err.contains("captures"), "{}", err);
        assert!(err.contains("parameter"), "{}", err);
    }
}

// ---- the defaults / destructured-call pass -------------------------------
// Module scope so it can run over every fn body after parsing.
fn walk_expr_calls(
    e: &mut FExpr,
    defs: &std::collections::HashMap<String, (usize, Vec<Option<FExpr>>)>,
    dests: &std::collections::HashMap<String, Vec<String>>,
) {
    match &mut e.kind {
        FExprKind::Call { name, args } => {
            for a in args.iter_mut() {
                walk_expr_calls(a, defs, dests);
            }
            if let Some(fields) = dests.get(name) {
                if args.len() == 1 && fields.len() > 1 {
                    let base = args[0].clone();
                    let sp = args[0].span;
                    *args = fields
                        .iter()
                        .map(|f| FExpr {
                            span: sp,
                            kind: FExprKind::Field { base: Box::new(base.clone()), name: f.clone() },
                        })
                        .collect();
                }
            }
            if let Some((n, ds)) = defs.get(name) {
                if args.len() < *n {
                    let from = args.len();
                    for d in &ds[from..*n] {
                        if let Some(d) = d {
                            args.push(d.clone());
                        }
                    }
                }
            }
        }
        FExprKind::Unary { expr, .. } => walk_expr_calls(expr, defs, dests),
        FExprKind::Binary { lhs, rhs, .. } => {
            walk_expr_calls(lhs, defs, dests);
            walk_expr_calls(rhs, defs, dests);
        }
        FExprKind::Ternary { cond, then, els } => {
            walk_expr_calls(cond, defs, dests);
            walk_expr_calls(then, defs, dests);
            walk_expr_calls(els, defs, dests);
        }
        FExprKind::Field { base, .. } => walk_expr_calls(base, defs, dests),
        FExprKind::Index { base, idx } => {
            walk_expr_calls(base, defs, dests);
            walk_expr_calls(idx, defs, dests);
        }
        _ => {}
    }
}

fn walk_stmt_calls(
    s: &mut FStmt,
    defs: &std::collections::HashMap<String, (usize, Vec<Option<FExpr>>)>,
    dests: &std::collections::HashMap<String, Vec<String>>,
) {
    match &mut s.kind {
        FStmtKind::Let { expr, .. } => walk_expr_calls(expr, defs, dests),
        FStmtKind::Assign { target, expr, .. } => {
            walk_expr_calls(target, defs, dests);
            walk_expr_calls(expr, defs, dests);
        }
        FStmtKind::If { cond, then, els } => {
            walk_expr_calls(cond, defs, dests);
            for s in then.iter_mut() {
                walk_stmt_calls(s, defs, dests);
            }
            for s in els.iter_mut() {
                walk_stmt_calls(s, defs, dests);
            }
        }
        FStmtKind::While { cond, body } => {
            walk_expr_calls(cond, defs, dests);
            for s in body.iter_mut() {
                walk_stmt_calls(s, defs, dests);
            }
        }
        FStmtKind::Return(Some(e)) => walk_expr_calls(e, defs, dests),
        FStmtKind::CallStmt { args, .. } => {
            for a in args.iter_mut() {
                walk_expr_calls(a, defs, dests);
            }
        }
        _ => {}
    }
}
