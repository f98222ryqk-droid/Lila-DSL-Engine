//! front/ir.rs — LilaFrontIr, the ONE frontend IR every host language lowers
//! into (docs/FRONTENDS.md).
//!
//! THE ARCHITECTURE (v84, "many frontends, one IR"):
//!
//!   .lila ──lexer/parser──▶ ast::Program ─┐
//!                                        ├─▶ checker::check ─▶ synth/codegen
//!   .ts ──oxc (prod) / host_parse (here)─▶│
//!   .cs ──Roslyn (prod) / host_parse ────▶│
//!                LilaFrontIr ──lower.rs──▶┘
//!
//! Host-language adapters never generate .lila TEXT. Each parses its native
//! AST and lowers into THIS Rust data structure, which sits right above
//! checker::check. Two properties make the diagnostics honest:
//!
//!   * every node carries the ORIGINAL host Span (file, line, col) — when
//!     the checker or the arena spawn-budget proof rejects something,
//!     diag::render_with_files resolves the position back to the exact
//!     line in the developer's .ts / .cs file;
//!   * FieldDecl carries `mangled` AND `display` — the global field
//!     uniqueness law (Enemy.hp vs Player.hp) name-mangles to
//!     `Enemy__hp`, but diagnostics and LilaInterop.h/.cs keep showing
//!     `Enemy.hp` (the `__` never leaks to the developer).
//!
//! The IR also carries `render_spec: Option<RenderWorldSpec>` — the
//! opt_render v2 world/lighting/style declarations, populated from
//! `Lila.world({...})` config calls (TS) or `[LilaWorld(...)]` attributes
//! (C#). render_analyze.rs then reads the SAME structure whether the user
//! wrote .lila, .ts, or .cs.

use std::fmt;

// ============================================================================
// languages, files, spans
// ============================================================================

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum HostLang {
    TypeScript,
    CSharp,
}

impl HostLang {
    /// Dispatch by file extension — the front door of `lilac build game.ts`.
    pub fn from_path(path: &str) -> Option<HostLang> {
        if path.ends_with(".ts") {
            Some(HostLang::TypeScript)
        } else if path.ends_with(".cs") {
            Some(HostLang::CSharp)
        } else {
            None
        }
    }

    pub fn display(self) -> &'static str {
        match self {
            HostLang::TypeScript => "TypeScript",
            HostLang::CSharp => "C#",
        }
    }
}

/// One host source file (the diagnostics excerpt source).
#[derive(Debug, Clone)]
pub struct HostFile {
    pub path: String,
    pub text: String,
}

/// The ORIGINAL host position of a node. `file` indexes `LilaFrontIr.files`.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Default)]
pub struct Span {
    pub file: u32,
    pub line: u32,
    pub col: u32,
}

impl fmt::Display for Span {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        write!(f, "{}:{}", self.line, self.col)
    }
}

/// Render a span against the file table: "game.ts:12:9".
pub fn span_pos(files: &[HostFile], sp: Span) -> String {
    let name = files
        .get(sp.file as usize)
        .map(|f| f.path.rsplit('/').next().unwrap_or(&f.path))
        .unwrap_or("?");
    format!("{}:{}:{}", name, sp.line, sp.col)
}

// ============================================================================
// frontend diagnostics (shared by the parser and the laws)
// ============================================================================

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum DiagCode {
    /// LAW 1 — State & Entities: reference types rejected with guidance.
    Law1State,
    /// LAW 2 — Numbers & Determinism: narrowing, untracked/blocked math.
    Law2Numbers,
    /// LAW 3 — Collections: heap shapes rejected, fixed shapes lowered.
    Law3Collections,
    /// LAW 4 — Systems & Loops: fn-kind mapping + draw purity.
    Law4Systems,
    /// Surface syntax outside the deterministic subset.
    FrontSyntax,
}

impl DiagCode {
    pub fn label(self) -> &'static str {
        match self {
            DiagCode::Law1State => "law-1/state",
            DiagCode::Law2Numbers => "law-2/numbers",
            DiagCode::Law3Collections => "law-3/collections",
            DiagCode::Law4Systems => "law-4/systems",
            DiagCode::FrontSyntax => "front/syntax",
        }
    }
}

#[derive(Debug, Clone)]
pub struct FrontDiag {
    pub span: Span,
    pub code: DiagCode,
    pub msg: String,
    pub hint: String,
}

/// Batch-render a diagnostic set the way rustc does: one block per error,
/// each pointing at the exact host file/line/col.
pub fn render_diags(files: &[HostFile], diags: &[FrontDiag]) -> String {
    let mut out = String::new();
    for (i, d) in diags.iter().enumerate() {
        if i > 0 {
            out.push('\n');
        }
        out.push_str(&format!(
            "error[{}]: {}\n  --> {}\n   note: {}",
            d.code.label(),
            d.msg,
            span_pos(files, d.span),
            d.hint
        ));
    }
    out
}

/// Same shape as `render_diags`, with `warning` in place of `error`: a
/// warning never stops the build, it names a real risk and its fix.
pub fn render_warnings(files: &[HostFile], warns: &[FrontDiag]) -> String {
    let mut out = String::new();
    for w in warns {
        out.push_str(&format!(
            "warning[{}]: {}\n  --> {}\n   note: {}\n",
            w.code.label(),
            w.msg,
            span_pos(files, w.span),
            w.hint
        ));
    }
    out
}

// ============================================================================
// types & literals (LAW 2's target vocabulary)
// ============================================================================

/// The LILA scalar type family host annotations lower into. The mapping is
/// TOTAL and loud: host types that do not fit (`int`/`u32` — the engine's
/// narrow ints cap at 16 bits) are rejected at parse time with guidance,
/// never silently widened.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum FieldTy {
    Fixed, // Q24.8 — the default number system
    F32,   // software-IEEE binary32
    F64,   // software-IEEE binary64 (Tier-1)
    U(u8), // 1..=16
    S(u8), // 1..=16
    I64,   // v54 wide
    U64,   // v54 wide
    Bool,
    Ang,
}

impl FieldTy {
    /// The exact .lila spelling (emit_lila prints this).
    pub fn lila_spelling(&self) -> String {
        match self {
            FieldTy::Fixed => "fixed".into(),
            FieldTy::F32 => "f32".into(),
            FieldTy::F64 => "f64".into(),
            FieldTy::U(w) => format!("u{}", w),
            FieldTy::S(w) => format!("s{}", w),
            FieldTy::I64 => "i64".into(),
            FieldTy::U64 => "u64".into(),
            FieldTy::Bool => "bool".into(),
            FieldTy::Ang => "ang".into(),
        }
    }

    pub fn is_integer(&self) -> bool {
        matches!(self, FieldTy::U(_) | FieldTy::S(_) | FieldTy::I64 | FieldTy::U64)
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum LitKind {
    Int,
    Fix,
    Bool,
    /// native binary32 (TS `number` — THE NUMBER RULE)
    F32,
}

/// A literal kept as its ORIGINAL host text (`0x8844CCFF` stays hex,
/// `1.25` stays decimal) plus a kind hint for LAW 2's narrowing checks.
#[derive(Debug, Clone)]
pub struct Lit {
    pub text: String,
    pub kind: LitKind,
}

// ============================================================================
// declarations
// ============================================================================

/// A field with BOTH names (the global-uniqueness fix). `mangled` is what
/// the compiler consumes (`Enemy__hp` when Enemy.hp and Player.hp collide);
/// `display` is what diagnostics and LilaInterop.h/.cs show (`Enemy.hp`).
#[derive(Debug, Clone)]
pub struct FieldIr {
    pub mangled: String,
    pub display: String,
    pub ty: FieldTy,
    /// Some(cap): `FixedArray<T, cap>` — emitted as `arr T[cap] name;`.
    pub arr: Option<u32>,
    pub default: Option<Lit>,
    pub span: Span,
}

impl FieldIr {
    pub fn new(display: &str, ty: FieldTy, span: Span) -> Self {
        FieldIr {
            mangled: display.to_string(),
            display: display.to_string(),
            ty,
            arr: None,
            default: None,
            span,
        }
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Role {
    /// `interface X` (TS) / `public struct X` (C#) → `entity X { ... }`
    Entity,
    /// marked as a pool source (Lila.pool / [LilaPool]) → `pool X (cap) { ... }`
    Pool(u32),
}

#[derive(Debug, Clone)]
pub struct EntityIr {
    pub name: String,
    pub role: Role,
    pub fields: Vec<FieldIr>,
    pub span: Span,
}

/// LAW 3's channel shapes: `queue Q (64);` / `stack S (64);`
#[derive(Debug, Clone)]
pub struct ChanIr {
    pub name: String,
    pub cap: u32,
    pub is_queue: bool,
    pub span: Span,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum FnKind {
    Init,
    Update0,
    UpdateEnt,
    Draw0,
    DrawEnt,
    Helper,
}

impl FnKind {
    pub fn label(self) -> &'static str {
        match self {
            FnKind::Init => "Init",
            FnKind::Update0 => "Update0",
            FnKind::UpdateEnt => "UpdateEnt",
            FnKind::Draw0 => "Draw0",
            FnKind::DrawEnt => "DrawEnt",
            FnKind::Helper => "Helper",
        }
    }
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum ParamTy {
    Entity(String),
    Scalar(FieldTy),
}

#[derive(Debug, Clone)]
pub struct ParamIr {
    pub name: String,
    pub ty: ParamTy,
    pub span: Span,
}

#[derive(Debug, Clone)]
pub struct FnIr {
    pub kind: FnKind,
    /// the host-side spelling (`Update`, `update`) — kept for diagnostics
    pub host_name: String,
    /// the .lila-side name (`update`, `draw`, `init`, or the helper name)
    pub lila_name: String,
    pub params: Vec<ParamIr>,
    /// one entry per param: the literal default, or None (required). Only
    /// trailing parameters carry defaults (checked at parse time).
    pub defaults: Vec<Option<FExpr>>,
    /// a destructured parameter group: the record field names in order.
    /// `function f({x, y}: Point)` becomes two params; a call `f(p)` is
    /// expanded to `f(p.x, p.y)` by the defaults pass.
    pub destructured: Vec<Vec<String>>,
    pub body: Vec<FStmt>,
    pub span: Span,
}

#[derive(Debug, Clone)]
pub struct GameSpec {
    pub title: String,
    pub width: u32,
    pub height: u32,
    pub wrap: bool,
    pub span: Span,
}

// ============================================================================
// the render world spec (opt_render v2's declarative surface, host-side)
// ============================================================================

/// The (world, entities, lighting, style, render) declarations the host
/// frontend populates from `Lila.world({...})` calls / `[LilaWorld(...)]`
/// attributes. render_analyze.rs reads the SAME semantics whether they came
/// from a .lila `world { ... }` block or here — one structural hash, one
/// synthesized renderer.
#[derive(Debug, Clone, Default)]
pub struct RenderWorldSpec {
    pub world: Option<WorldSpec>,
    pub layers: Vec<LayerSpec>,
    pub lighting: Option<LightingSpec>,
    pub style: Option<StyleSpec>,
    pub render: Option<RenderCfg>,
    /// key atoms used via `Lila.key("left")` — emitted as `key { ... }`
    pub keys: Vec<String>,
    /// text atoms: (name, string) — emitted as `text { #name: "..." }`
    pub texts: Vec<(String, String)>,
    /// anim sources: (name, keys) — emitted as `anim #name { keys: [...] }`
    pub anims: Vec<(String, Vec<(u32, i32)>)>,
}

#[derive(Debug, Clone)]
pub struct WorldSpec {
    /// canonical .lila spelling: plane_2d | iso_2_5d | heightmap | voxel_grid | free_3d
    pub space: String,
    /// locked | translate_only | fixed_angle | free_6dof
    pub camera: String,
    /// degrees, only meaningful for fixed_angle
    pub angle: Option<f64>,
    pub bounds: Option<(u32, u32, u32)>,
    pub span: Span,
}

#[derive(Debug, Clone)]
pub struct LayerSpec {
    pub name: String,
    /// static_grid | dynamic_meshes | analytic_fields | dynamic_sprites
    pub class: String,
    pub max_n: u32,
    pub span: Span,
}

#[derive(Debug, Clone)]
pub struct LightingSpec {
    /// (direction text "-4 -8 -3", soft_penumbra)
    pub sun: Option<(String, bool)>,
    pub lamps: u32,
    pub span: Span,
}

#[derive(Debug, Clone)]
pub struct StyleSpec {
    /// the style block's atom name (None = "main")
    pub name: Option<String>,
    /// cel band thresholds (1..=8)
    pub cel: Option<Vec<f64>>,
    pub sun: Option<Vec<i64>>,
    pub fog: Option<(u32, f64, f64)>,
    pub quantize: Option<u32>,
    pub ramp: Option<Vec<(f64, u32)>>,
    pub span: Span,
}

#[derive(Debug, Clone)]
pub struct RenderCfg {
    /// (prim kind, archetype name, capacity)
    pub prims: Vec<(String, String, u32)>,
    pub style: Option<String>,
    pub max_prims: Option<u32>,
    pub tile: Option<u32>,
    pub span: Span,
}

// ============================================================================
// the IR root
// ============================================================================

#[derive(Debug, Clone, Default)]
pub struct LilaFrontIr {
    pub lang: Option<HostLang>,
    pub files: Vec<HostFile>,
    pub game: Option<GameSpec>,
    pub globals: Vec<FieldIr>,
    pub entities: Vec<EntityIr>,
    pub chans: Vec<ChanIr>,
    pub fns: Vec<FnIr>,
    pub render_spec: Option<RenderWorldSpec>,
    /// f32 helper fns the emitter must append (`__f32min`, ...) — filled by
    /// front/retype.rs when a TS `number` takes the native f32 path.
    pub f32_helpers: Vec<String>,
    /// Non-fatal notes: the mapping is right, but a risk exists (for example a
    /// recursive fn that declares a local array). It never stops a build.
    pub warns: Vec<FrontDiag>,
}

impl LilaFrontIr {
    /// Find an entity/pool declaration by name (for spawn/push validation).
    pub fn entity(&self, name: &str) -> Option<&EntityIr> {
        self.entities.iter().find(|e| e.name == name)
    }

    /// The mangling map for one entity: display name -> mangled name.
    pub fn field_map(&self, entity: &str) -> Option<Vec<(String, String)>> {
        self.entity(entity).map(|e| {
            e.fields
                .iter()
                .map(|f| (f.display.clone(), f.mangled.clone()))
                .collect()
        })
    }
}

// ============================================================================
// expressions & statements (the fn-body surface)
// ============================================================================

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum UOp {
    Neg,
    Not,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum BOp {
    Add,
    Sub,
    Mul,
    Div,
    Mod,
    And,
    Or,
    Xor,
    Shl,
    Shr,
    Eq,
    Ne,
    Lt,
    Gt,
    Le,
    Ge,
    LAnd,
    LOr,
}

impl BOp {
    /// The .lila spelling (identical to the host's — one family).
    pub fn lila(self) -> &'static str {
        match self {
            BOp::Add => "+",
            BOp::Sub => "-",
            BOp::Mul => "*",
            BOp::Div => "/",
            BOp::Mod => "%",
            BOp::And => "&",
            BOp::Or => "|",
            BOp::Xor => "^",
            BOp::Shl => "<<",
            BOp::Shr => ">>",
            BOp::Eq => "==",
            BOp::Ne => "!=",
            BOp::Lt => "<",
            BOp::Gt => ">",
            BOp::Le => "<=",
            BOp::Ge => ">=",
            BOp::LAnd => "&&",
            BOp::LOr => "||",
        }
    }

    /// Binding power for emit_lila's minimal-parenthesis printer.
    pub fn prec(self) -> u8 {
        match self {
            BOp::Mul | BOp::Div | BOp::Mod => 10,
            BOp::Add | BOp::Sub => 9,
            BOp::Shl | BOp::Shr => 8,
            BOp::Lt | BOp::Gt | BOp::Le | BOp::Ge => 7,
            BOp::Eq | BOp::Ne => 6,
            BOp::And => 5,
            BOp::Xor => 4,
            BOp::Or => 3,
            BOp::LAnd => 2,
            BOp::LOr => 1,
        }
    }
}

#[derive(Debug, Clone)]
pub struct FExpr {
    pub span: Span,
    pub kind: FExprKind,
}

#[derive(Debug, Clone)]
pub enum FExprKind {
    Lit(Lit),
    Ident(String),
    /// `base.name` — post-mangle, `name` is the mangled field spelling.
    Field { base: Box<FExpr>, name: String },
    Index { base: Box<FExpr>, idx: Box<FExpr> },
    Unary { op: UOp, expr: Box<FExpr> },
    Binary { op: BOp, lhs: Box<FExpr>, rhs: Box<FExpr> },
    Ternary { cond: Box<FExpr>, then: Box<FExpr>, els: Box<FExpr> },
    /// builtins + user helpers (post host-API mapping): sin, cos, abs, min,
    /// max, floor, ceil, round, key, count, rand, anim, helper names
    Call { name: String, args: Vec<FExpr> },
    /// a host string that names an ATOM ("orbs" -> #orbs)
    AtomRef(String),
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum AssignKind {
    Set,
    Add,
    Sub,
    Mul,
    Div,
    Mod,
    And,
    Or,
    Xor,
    Shl,
    Shr,
}

#[derive(Debug, Clone)]
pub struct FStmt {
    pub span: Span,
    pub kind: FStmtKind,
}

#[derive(Debug, Clone)]
pub enum FStmtKind {
    Let { name: String, ty: Option<FieldTy>, expr: FExpr },
    Assign { target: FExpr, op: AssignKind, expr: FExpr },
    If { cond: FExpr, then: Vec<FStmt>, els: Vec<FStmt> },
    While { cond: FExpr, body: Vec<FStmt> },
    /// `for (const o of Lila.all(Orb))` / `foreach (var o in Lila.All<Orb>())`
    ForEnt { var: String, ty: String, body: Vec<FStmt> },
    /// canonical `for (let i = A; i < B; i++)`
    ForNum { var: String, from: FExpr, to: FExpr, body: Vec<FStmt> },
    Break,
    Continue,
    Return(Option<FExpr>),
    Spawn { ty: String, fields: Vec<(String, FExpr)> },
    Kill(FExpr),
    /// `Lila.drawq("orbs", x, y, z, r, tok, rgba)`
    DrawQ { arch: String, args: Vec<FExpr> },
    DrawText { atom: String, args: Vec<FExpr> },
    DrawNum { value: FExpr, args: Vec<FExpr> },
    Cam3(Vec<FExpr>),
    PoolPush { pool: String, fields: Vec<(String, FExpr)> },
    PoolRemove(FExpr),
    QPush { name: String, val: FExpr },
    SPush { name: String, val: FExpr },
    CallStmt { name: String, args: Vec<FExpr> },
    /// A host statement that lowers to NOTHING in the cartridge (a
    /// `console.log` dropped as a no-op). The note rides the emitted
    /// source as a comment so a person reading `--emit-lila` sees what
    /// was dropped and why.
    Nop { note: String },
}

// ============================================================================
// walkers (LAW 4 purity + LAW 2 narrowing share these)
// ============================================================================

/// Visit every expression node rooted at `e` (post-order).
pub fn walk_expr(e: &FExpr, f: &mut impl FnMut(&FExpr)) {
    match &e.kind {
        FExprKind::Field { base, .. } | FExprKind::Index { base, .. } => walk_expr(base, f),
        FExprKind::Unary { expr, .. } => walk_expr(expr, f),
        FExprKind::Binary { lhs, rhs, .. } => {
            walk_expr(lhs, f);
            walk_expr(rhs, f);
        }
        FExprKind::Ternary { cond, then, els } => {
            walk_expr(cond, f);
            walk_expr(then, f);
            walk_expr(els, f);
        }
        FExprKind::Call { args, .. } => {
            for a in args {
                walk_expr(a, f);
            }
        }
        FExprKind::Lit(_) | FExprKind::Ident(_) | FExprKind::AtomRef(_) => {}
    }
    f(e);
}

/// Visit every statement in a body (recursing through control flow) plus
/// every expression inside them: `f(stmt, expr)`.
pub fn walk_stmts(stmts: &[FStmt], f: &mut impl FnMut(&FStmt, &FExpr)) {
    for s in stmts {
        walk_stmt(s, f);
    }
}

    fn walk_stmt(s: &FStmt, f: &mut impl FnMut(&FStmt, &FExpr)) {
    let dummy = || {
        FExpr {
            span: Span::default(),
            kind: FExprKind::Lit(Lit { text: "0".into(), kind: LitKind::Int }),
        }
    };
    f(s, &dummy());
    match &s.kind {
        FStmtKind::Let { expr, .. } => walk_expr(expr, &mut |e| f(s, e)),
        FStmtKind::Assign { target, expr, .. } => {
            walk_expr(target, &mut |e| f(s, e));
            walk_expr(expr, &mut |e| f(s, e));
        }
        FStmtKind::If { cond, then, els } => {
            walk_expr(cond, &mut |e| f(s, e));
            walk_stmts(then, f);
            walk_stmts(els, f);
        }
        FStmtKind::While { cond, body } => {
            walk_expr(cond, &mut |e| f(s, e));
            walk_stmts(body, f);
        }
        FStmtKind::ForEnt { body, .. } => walk_stmts(body, f),
        FStmtKind::ForNum { from, to, body, .. } => {
            walk_expr(from, &mut |e| f(s, e));
            walk_expr(to, &mut |e| f(s, e));
            walk_stmts(body, f);
        }
        FStmtKind::Return(Some(e)) | FStmtKind::Kill(e) | FStmtKind::PoolRemove(e) => {
            walk_expr(e, &mut |x| f(s, x))
        }
        FStmtKind::Return(None)
        | FStmtKind::Break
        | FStmtKind::Continue
        | FStmtKind::Nop { .. } => {}
        FStmtKind::Spawn { fields, .. } | FStmtKind::PoolPush { fields, .. } => {
            for (_, e) in fields {
                walk_expr(e, &mut |x| f(s, x));
            }
        }
        FStmtKind::DrawQ { args, .. } | FStmtKind::DrawText { args, .. } | FStmtKind::Cam3(args) => {
            for e in args {
                walk_expr(e, &mut |x| f(s, x));
            }
        }
        FStmtKind::DrawNum { value, args } => {
            walk_expr(value, &mut |x| f(s, x));
            for e in args {
                walk_expr(e, &mut |x| f(s, x));
            }
        }
        FStmtKind::QPush { val, .. } | FStmtKind::SPush { val, .. } => {
            walk_expr(val, &mut |x| f(s, x));
        }
        FStmtKind::CallStmt { args, .. } => {
            for e in args {
                walk_expr(e, &mut |x| f(s, x));
            }
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn span_pos_uses_the_short_file_name() {
        let files = vec![HostFile { path: "src/game.ts".into(), text: String::new() }];
        let sp = Span { file: 0, line: 12, col: 9 };
        assert_eq!(span_pos(&files, sp), "game.ts:12:9");
    }

    #[test]
    fn law_codes_render_compactly() {
        assert_eq!(DiagCode::Law2Numbers.label(), "law-2/numbers");
        let d = FrontDiag {
            span: Span { file: 0, line: 3, col: 7 },
            code: DiagCode::Law1State,
            msg: "reference type rejected".into(),
            hint: "use an interface of scalar fields".into(),
        };
        let out = render_diags(&[HostFile { path: "g.ts".into(), text: String::new() }], &[d]);
        assert!(out.contains("error[law-1/state]: reference type rejected"), "{}", out);
        assert!(out.contains("--> g.ts:3:7"), "{}", out);
        assert!(out.contains("note: use an interface"), "{}", out);
    }

    #[test]
    fn ty_spellings_are_the_lila_words() {
        assert_eq!(FieldTy::Fixed.lila_spelling(), "fixed");
        assert_eq!(FieldTy::U(16).lila_spelling(), "u16");
        assert_eq!(FieldTy::S(8).lila_spelling(), "s8");
        assert_eq!(FieldTy::I64.lila_spelling(), "i64");
        assert!(FieldTy::U(8).is_integer());
        assert!(!FieldTy::Fixed.is_integer());
    }

    #[test]
    fn walker_visits_every_expression_node() {
        let mk = |k: FExprKind| FExpr { span: Span::default(), kind: k };
        let bx = |e: FExpr| Box::new(e);
        let id = |n: &str| bx(mk(FExprKind::Ident(n.into())));
        let c = mk(FExprKind::Call {
            name: "f".into(),
            args: vec![mk(FExprKind::Binary {
                op: BOp::Mul,
                lhs: bx(mk(FExprKind::Binary {
                    op: BOp::Add,
                    lhs: id("a"),
                    rhs: id("b"),
                })),
                rhs: id("c"),
            })],
        });
        let mut n = 0;
        walk_expr(&c, &mut |_| n += 1);
        assert_eq!(n, 6);
    }
}
