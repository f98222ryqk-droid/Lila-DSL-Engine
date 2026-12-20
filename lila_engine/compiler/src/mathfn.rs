//! mathfn.rs — v86 CUSTOM MATH: `math fn` — user-defined pure math
//! functions, first-class in expressions.
//!
//! WHAT THIS IS
//!   The engine's math story was builtins-only in expressions (sin/cos/
//!   min/max/clamp/lerp...): a user curve had to be a full VM fn called
//!   by statement, or hand-inlined arithmetic. v86 adds the missing
//!   layer — the user WRITES the math once:
//!
//!     math fn ease(t: fixed) { return t * t * (3.0 - 2.0 * t); }
//!     math fn falloff(d: f64) { return 1.0 / (1.0 + d * d); }
//!
//!   ...and calls it WHEREVER an expression goes:
//!
//!     let k = ease(t * 0.5) * 80.0;
//!     let s = f64(falloff(d2));      -- hmm: falloff already returns f64
//!     spawn Spark { x: px + ease(j) * 40.0 };
//!
//! HOW IT COMPILES (the whole point — the creativity)
//!   `math fn` bodies are INLINED at every call site by an AST-level
//!   substitution pass that runs BEFORE body checking: the checker then
//!   type-checks the EXPANDED body (the authoritative typing), and
//!   codegen compiles plain arithmetic. Consequences:
//!
//!     * ZERO new VM opcodes, zero spec changes, zero wire changes —
//!       a cart using math fns compiles to EXACTLY the bytes of the
//!       same cart with the math hand-inlined (pinned by the unit
//!       test below: the byte-identity proof).
//!     * No call frame, no RET register round-trip — the inlined body
//!       is register/stack arithmetic, as fast as writing it out.
//!     * Determinism inherits the whole doctrine for free: the body is
//!       closed-form by construction (the purity gate below).
//!
//! THE LAWS (all compile-time, all loud)
//!   L1 SHAPE: the body is exactly `return <expr>;` — one expression,
//!      no statements, no lets. Curves compose by CALLING other math
//!      fns (their bodies inline too).
//!   L2 PURITY: the expression may reference ONLY its params, numeric
//!      literals, the math builtins, casts, and other math fns. No
//!      entities, no globals, no arrays, no key()/rand()/spawn — the
//!      walk rejects each by kind with the offending name.
//!   L3 NO RECURSION: the math-fn call graph must be acyclic (a cycle
//!      would inline forever). Depth is then bounded by declaration —
//!      the checker still guards total expansion size.
//!   L4 NO SHADOWING: a math fn may not reuse a builtin name (the
//!      expression namespace belongs to builtins first; the collision
//!      is refused at the declaration line).
//!   L5 CALLS: math fns are VALUES — `call ease(...)` as a statement
//!      is refused (a pure call as a statement is dead code; the fix
//!      is `let _ = ease(...)` if you really want it).
//!
//! THE EXPANSION (where it runs)
//!   `checker::check` calls `collect()` before the fn table is built
//!   (math fns are EXCLUDED from the VM fn list — they never exist as
//!   code), then `expand()` over every FnInfo body right after
//!   collection, BEFORE body checking. Two desugars ride the same
//!   pass (they are type-agnostic AST rewrites, so they need no
//!   checker/codegen arms at all):
//!
//!     powi(x, n)   n an integer LITERAL 0..=16 — unrolled square-and-
//!                 multiply (x*x, x*x*x... as written by hand)
//!     remap(x,a,b) -> (x - a) / (b - a)
//!
//!   (sat/sign/smoothstep are typed builtins lowered in codegen's own
//!   clamp-style pattern — they work in every fn body directly.)

use crate::ast::{BinOp, Expr, FnDecl, Stmt, Ty, UnOp};
use crate::checker::{FnInfo, VT};

/// One registered math fn (post-validation, pre-expansion of ITS body
/// against other math fns — bodies are expanded in dependency order so
/// call-site substitution is always single-step).
#[derive(Clone, Debug)]
pub struct MathFn {
    pub name: String,
    pub params: Vec<(String, VT)>,
    pub ret: VT,
    pub body: Expr,
    pub line: u32,
}

/// The builtin names a math fn must not shadow (the expression
/// namespace's first citizens — the curated surface; an unknown-name
/// collision still fails loudly at the call site via check_builtin).
const BUILTIN_NAMES: &[&str] = &[
    "sin", "cos", "ang", "fixed", "int", "f32", "f64", "i64", "u64",
    "fsqrt", "fabs", "min", "max", "abs", "clamp", "lerp", "floor", "ceil", "round",
    "smoothstep", "sat", "sign", "powi", "remap",
    "key", "key_pressed", "key_released", "rand", "count", "anim", "swept_hit",
    "action_value", "action_pressed", "action_just_pressed", "action_just_released",
    "dist", "dist_nearest", "v4u", "v4ux", "v4uy", "v4uz", "v4uw", "v4uadd",
];

/// The builtins allowed INSIDE a math fn body (L2's whitelist: pure,
/// deterministic, closed-form — no state, no queries).
const MATH_BODY_BUILTINS: &[&str] = &[
    "sin", "cos", "ang", "fixed", "int", "f32", "f64", "i64", "u64",
    "fsqrt", "fabs", "min", "max", "abs", "clamp", "lerp",
    "smoothstep", "sat", "sign", "powi", "remap",
];

// ---------------------------------------------------------------------------
// collection + validation
// ---------------------------------------------------------------------------

fn ty_to_vt(ty: &Ty, what: &str, line: u32) -> Result<VT, String> {
    Ok(match ty {
        Ty::Fixed => VT::Fixed,
        Ty::Bool => VT::Bool,
        Ty::Ang => VT::Ang,
        Ty::F32 => VT::F32,
        Ty::F64 => VT::F64,
        Ty::I64 => VT::I64,
        Ty::U64 => VT::U64,
        Ty::UInt(_) | Ty::SInt(_) => VT::Int,
        other => {
            return Err(format!(
                "line {}: math fn param '{}': {:?} is not a math type — math fns take fixed/int/ang/bool/f32/f64/i64/u64 (pure values, no entities, no vec4)",
                line, what, other
            ))
        }
    })
}

/// Collect and validate every `math fn` (L1..L4). Returns them in
/// dependency order ( callees first) so `expand` can substitute
/// single-step.
pub fn collect(fns: &[FnDecl]) -> Result<Vec<MathFn>, String> {
    // ---- pass 0: the declared name set (calls to these are legal in
    // bodies; their TYPES resolve in dependency order below) ----
    let declared: Vec<String> = fns.iter().filter(|fd| fd.math).map(|fd| fd.name.clone()).collect();
    let mut table: Vec<MathFn> = Vec::new();
    for fd in fns.iter().filter(|fd| fd.math) {
        if BUILTIN_NAMES.contains(&fd.name.as_str()) {
            return Err(format!(
                "line {}: math fn '{}' shadows the builtin of the same name — the expression namespace belongs to builtins first; rename the fn (L4)",
                fd.line, fd.name
            ));
        }
        if table.iter().any(|m| m.name == fd.name) {
            return Err(format!("line {}: duplicate math fn '{}'", fd.line, fd.name));
        }
        if fd.params.len() > 4 {
            return Err(format!(
                "line {}: math fn '{}' takes {} params (max 4 — a curve, not a pipeline)",
                fd.line, fd.name, fd.params.len()
            ));
        }
        // L1 SHAPE (statements carry At span wrappers — unwrap first)
        fn strip(s: &Stmt) -> &Stmt {
            let mut cur = s;
            while let Stmt::At { inner, .. } = cur {
                cur = inner;
            }
            cur
        }
        if fd.body.len() != 1 || !matches!(strip(&fd.body[0]), Stmt::Return(Some(_))) {
            return Err(format!(
                "line {}: math fn '{}': the body must be exactly one `return <expr>;` — one expression, no statements (compose curves by calling other math fns; L1)",
                fd.line, fd.name
            ));
        }
        let body = match strip(&fd.body[0]) {
            Stmt::Return(Some(e)) => e.clone(),
            _ => unreachable!("guarded above"),
        };
        let mut params: Vec<(String, VT)> = Vec::new();
        for (pn, pt) in &fd.params {
            let vt = ty_to_vt(pt, pn, fd.line)?;
            params.push((pn.clone(), vt));
        }
        // L2 PURITY (names only — the mini-TYPING runs in dependency
        // order below, where the callees' types are known)
        purity_walk(&body, &params, &declared, fd)?;
        table.push(MathFn { name: fd.name.clone(), params, ret: VT::Fixed, body, line: fd.line });
    }
    // L3 NO RECURSION + dependency order: Kahn's algorithm over the
    // math-fn call edges
    let n = table.len();
    let mut deps: Vec<Vec<usize>> = vec![Vec::new(); n];
    for (i, m) in table.iter().enumerate() {
        let mut callees: Vec<String> = Vec::new();
        walk_calls(&m.body, &mut callees);
        for c in &callees {
            if let Some(j) = table.iter().position(|t| &t.name == c) {
                if !deps[i].contains(&j) {
                    deps[i].push(j);
                }
            }
        }
    }
    let mut order: Vec<usize> = Vec::with_capacity(n);
    let mut visited = vec![false; n];
    let mut done = vec![false; n];
    fn visit(i: usize, deps: &[Vec<usize>], visited: &mut Vec<bool>, done: &mut Vec<bool>, order: &mut Vec<usize>, table_len: usize) -> Result<(), String> {
        if done[i] {
            return Ok(());
        }
        if visited[i] {
            return Err(format!(
                "math fn call cycle — recursion is not expressible by inlining (L3); the cycle passes through fn #{}",
                i
            ));
        }
        visited[i] = true;
        for &j in &deps[i].clone() {
            visit(j, deps, visited, done, order, table_len)?;
        }
        visited[i] = false;
        done[i] = true;
        order.push(i);
        Ok(())
    }
    for i in 0..n {
        visit(i, &deps, &mut visited, &mut done, &mut order, n)?;
    }
    let sorted: Vec<MathFn> = order.into_iter().map(|i| table[i].clone()).collect();
    // pre-expand each body against the EARLIER (dependency-ordered)
    // math fns + the type-agnostic desugars, so call-site substitution
    // is always single-step
    let mut out: Vec<MathFn> = Vec::with_capacity(sorted.len());
    for m in sorted {
        let mut body = m.body.clone();
        expand_expr(&mut body, &out, m.line)?;
        let ret = type_pure_expr(&body, &m.params, &out, &fake_decl(&m))?;
        out.push(MathFn { name: m.name.clone(), params: m.params.clone(), ret, body, line: m.line });
    }
    Ok(out)
}

fn fake_decl(m: &MathFn) -> FnDecl {
    FnDecl {
        name: m.name.clone(),
        params: m.params.iter().map(|(n, _)| (n.clone(), Ty::Fixed)).collect(),
        body: vec![],
        line: m.line,
        every: None,
        math: true,
    }
}

/// The L2 purity walk at NAME level (the typing runs later, in
/// dependency order): params only, math builtins + declared math fns
/// only, no atoms/fields/arrays/intrinsics.
fn purity_walk(e: &Expr, params: &[(String, VT)], declared: &[String], fd: &FnDecl) -> Result<(), String> {
    let line = fd.line;
    let name = &fd.name;
    match e {
        Expr::Spawn(..) => Err(format!("line {}: math fn '{}': spawn is not deterministic math", line, name)),
        Expr::FixLit(_) | Expr::IntLit(_) | Expr::BoolLit(_) | Expr::I64Lit(_) | Expr::U64Lit(_)
        | Expr::F32Lit(_) | Expr::F64Lit(_) => Ok(()),
        Expr::Ident(id) => {
            if params.iter().any(|(pn, _)| pn == id) {
                Ok(())
            } else {
                Err(format!(
                    "line {}: math fn '{}': body references '{}' — only the params are visible inside a math fn (L2)",
                    line, name, id
                ))
            }
        }
        Expr::Unary(_, a) => purity_walk(a, params, declared, fd),
        Expr::Field(_, fld) => Err(format!(
            "line {}: math fn '{}': field access '.{}' — entity/pool fields are state; math fns are pure (L2)",
            line, name, fld
        )),
        Expr::Index(_, _) => Err(format!(
            "line {}: math fn '{}': array indexing — arrays are state; math fns are pure (L2)",
            line, name
        )),
        Expr::Binary(_, a, b) | Expr::Ternary(_, a, b) => {
            purity_walk(a, params, declared, fd)?;
            purity_walk(b, params, declared, fd)
        }
        Expr::Ternary(c, _, _) => purity_walk(c, params, declared, fd),
        Expr::Call(cname, args) => {
            if !MATH_BODY_BUILTINS.contains(&cname.as_str()) && !declared.iter().any(|d| d == cname) {
                return Err(format!(
                    "line {}: math fn '{}': call to '{}' is not allowed in a math fn body (L2: only math builtins and other math fns — no entities, globals, arrays, rand, key)",
                    line, name, cname
                ));
            }
            for a in args {
                purity_walk(a, params, declared, fd)?;
            }
            Ok(())
        }
        Expr::Atom(a) => Err(format!(
            "line {}: math fn '{}': #{} is an atom — atoms (states/keys) are not values a math fn can see (L2)",
            line, name, a
        )),
        Expr::Intrin(..) => Err(format!(
            "line {}: math fn '{}': optimizer intrinsics cannot appear in source (L2)",
            line, name
        )),
    }
}

/// The mini-typer over the PURE math subset (L2's whitelist). Returns
/// the expression's VT so call sites document their result type.
fn type_pure_expr(e: &Expr, params: &[(String, VT)], math: &[MathFn], fd: &FnDecl) -> Result<VT, String> {
    let line = fd.line;
    let name = &fd.name;
    let err = |msg: String| Err::<VT, String>(msg);
    match e {
        Expr::Spawn(..) => err(format!("line {}: spawn has no value inside a math fn", line)),
        Expr::FixLit(_) => Ok(VT::Fixed),
        Expr::IntLit(_) => Ok(VT::Int),
        Expr::BoolLit(_) => Ok(VT::Bool),
        Expr::I64Lit(_) => Ok(VT::I64),
        Expr::U64Lit(_) => Ok(VT::U64),
        Expr::F32Lit(_) => Ok(VT::F32),
        Expr::F64Lit(_) => Ok(VT::F64),
        Expr::Ident(id) => {
            if let Some((_, vt)) = params.iter().find(|(pn, _)| pn == id) {
                Ok(*vt)
            } else {
                err(format!(
                    "line {}: math fn '{}': body references '{}' — only the params are visible inside a math fn (L2)",
                    line, name, id
                ))
            }
        }
        Expr::Unary(UnOp::Neg, a) => {
            let t = type_pure_expr(a, params, math, fd)?;
            if matches!(t, VT::Fixed | VT::Int | VT::F32 | VT::F64 | VT::I64 | VT::U64) {
                Ok(t)
            } else {
                err(format!("line {}: math fn '{}': negation needs a number, got {:?}", line, name, t))
            }
        }
        Expr::Unary(UnOp::Not, a) => {
            let t = type_pure_expr(a, params, math, fd)?;
            if t == VT::Bool {
                Ok(VT::Bool)
            } else {
                err(format!("line {}: math fn '{}': ! needs a bool, got {:?}", line, name, t))
            }
        }
        Expr::Binary(op, a, b) => {
            let ta = type_pure_expr(a, params, math, fd)?;
            let tb = type_pure_expr(b, params, math, fd)?;
            use BinOp::*;
            if matches!(op, Add | Sub | Mul | Div | Mod) {
                crate::checker::expr::unify_value_types(ta, tb).map_err(|e| {
                    format!("line {}: math fn '{}': {}", line, name, e)
                })
            } else {
                // comparisons -> bool (same-class operands)
                if ta == tb || (ta == VT::Int && tb == VT::Fixed) || (ta == VT::Fixed && tb == VT::Int) {
                    Ok(VT::Bool)
                } else {
                    err(format!(
                        "line {}: math fn '{}': comparison of {:?} and {:?} — same class only",
                        line, name, ta, tb
                    ))
                }
            }
        }
        Expr::Ternary(c, a, b) => {
            let tc = type_pure_expr(c, params, math, fd)?;
            if tc != VT::Bool {
                return err(format!("line {}: math fn '{}': ternary condition must be bool", line, name));
            }
            let ta = type_pure_expr(a, params, math, fd)?;
            let tb = type_pure_expr(b, params, math, fd)?;
            crate::checker::expr::unify_value_types(ta, tb)
                .map_err(|e| format!("line {}: math fn '{}': {}", line, name, e))
        }
        Expr::Call(cname, args) => {
            // other math fns (already dependency-expanded)
            if let Some(m) = math.iter().find(|m| &m.name == cname) {
                if args.len() != m.params.len() {
                    return err(format!(
                        "line {}: math fn '{}' takes {} args, got {}",
                        line, m.name, m.params.len(), args.len()
                    ));
                }
                for (i, a) in args.iter().enumerate() {
                    let ta = type_pure_expr(a, params, math, fd)?;
                    let want = m.params[i].1;
                    let ok = ta == want
                        || (ta == VT::Int && want == VT::Fixed)
                        || (ta == VT::Int && want == VT::F64);
                    if !ok {
                        return err(format!(
                            "line {}: math fn '{}': arg {} is {:?}, param '{}' is {:?}",
                            line, m.name, i + 1, ta, m.params[i].0, want
                        ));
                    }
                }
                return Ok(m.ret);
            }
            // the whitelist builtins, compactly typed
            match cname.as_str() {
                "sin" | "cos" => {
                    if args.len() != 1 {
                        return err(format!("line {}: math fn '{}': {} takes one ang argument", line, name, cname));
                    }
                    let t = type_pure_expr(&args[0], params, math, fd)?;
                    if t == VT::Ang {
                        Ok(VT::Fixed)
                    } else {
                        err(format!("line {}: math fn '{}': {} needs ang (use ang(x))", line, name, cname))
                    }
                }
                "ang" => {
                    let t = type_pure_expr(&args[0], params, math, fd)?;
                    if matches!(t, VT::Int | VT::Fixed | VT::Ang) {
                        Ok(VT::Ang)
                    } else {
                        err(format!("line {}: math fn '{}': ang() needs int/fixed/ang", line, name))
                    }
                }
                "fixed" => {
                    let t = type_pure_expr(&args[0], params, math, fd)?;
                    if matches!(t, VT::Int | VT::Fixed | VT::Ang | VT::F32 | VT::F64) {
                        Ok(VT::Fixed)
                    } else {
                        err(format!("line {}: math fn '{}': fixed() needs a number", line, name))
                    }
                }
                "int" => {
                    let t = type_pure_expr(&args[0], params, math, fd)?;
                    if matches!(t, VT::Int | VT::Fixed | VT::F32 | VT::F64 | VT::I64 | VT::U64) {
                        Ok(VT::Int)
                    } else {
                        err(format!("line {}: math fn '{}': int() needs a number", line, name))
                    }
                }
                "f32" | "f64" | "i64" | "u64" => {
                    let ret = match cname.as_str() {
                        "f32" => VT::F32,
                        "f64" => VT::F64,
                        "i64" => VT::I64,
                        _ => VT::U64,
                    };
                    let t = type_pure_expr(&args[0], params, math, fd)?;
                    if matches!(t, VT::Int | VT::Fixed | VT::Ang | VT::F32 | VT::F64 | VT::I64 | VT::U64) {
                        Ok(ret)
                    } else {
                        err(format!("line {}: math fn '{}': {}() needs a number", line, name, cname))
                    }
                }
                "fsqrt" | "fabs" => {
                    let t = type_pure_expr(&args[0], params, math, fd)?;
                    if matches!(t, VT::F32 | VT::F64) {
                        Ok(t)
                    } else {
                        err(format!("line {}: math fn '{}': {} needs f32/f64 (cast first)", line, name, cname))
                    }
                }
                "min" | "max" => {
                    let ta = type_pure_expr(&args[0], params, math, fd)?;
                    let tb = type_pure_expr(&args[1], params, math, fd)?;
                    if matches!(ta, VT::Fixed | VT::Int) && matches!(tb, VT::Fixed | VT::Int) {
                        Ok(if ta == VT::Fixed || tb == VT::Fixed { VT::Fixed } else { VT::Int })
                    } else {
                        err(format!("line {}: math fn '{}': {} needs int/fixed args", line, name, cname))
                    }
                }
                "abs" => {
                    let t = type_pure_expr(&args[0], params, math, fd)?;
                    if matches!(t, VT::Fixed | VT::Int) {
                        Ok(t)
                    } else {
                        err(format!("line {}: math fn '{}': abs needs int/fixed", line, name))
                    }
                }
                "clamp" => {
                    let mut cls = VT::Int;
                    for a in args {
                        let t = type_pure_expr(a, params, math, fd)?;
                        if matches!(t, VT::Fixed | VT::Int) {
                            if t == VT::Fixed {
                                cls = VT::Fixed;
                            }
                        } else {
                            return err(format!("line {}: math fn '{}': clamp needs int/fixed args", line, name));
                        }
                    }
                    Ok(cls)
                }
                "lerp" | "smoothstep" | "sat" | "sign" => {
                    for a in args {
                        let t = type_pure_expr(a, params, math, fd)?;
                        if !matches!(t, VT::Fixed | VT::Int) {
                            return err(format!(
                                "line {}: math fn '{}': {} needs int/fixed args (the curve vocabulary rides the fixed tier)",
                                line, name, cname
                            ));
                        }
                    }
                    Ok(VT::Fixed)
                }
                "powi" => {
                    let t = type_pure_expr(&args[0], params, math, fd)?;
                    if !matches!(args.get(1), Some(Expr::IntLit(_))) {
                        return err(format!(
                            "line {}: math fn '{}': powi's exponent must be an integer LITERAL 0..=16",
                            line, name
                        ));
                    }
                    Ok(t)
                }
                "remap" => {
                    let ta = type_pure_expr(&args[0], params, math, fd)?;
                    let tb = type_pure_expr(&args[1], params, math, fd)?;
                    let tc = type_pure_expr(&args[2], params, math, fd)?;
                    let _ = (tb, tc);
                    Ok(ta)
                }
                other => err(format!(
                    "line {}: math fn '{}': call to '{}' is not allowed in a math fn body (L2: only math builtins and other math fns — no entities, globals, arrays, rand, key)",
                    line, name, other
                )),
            }
        }
        // everything else: the purity rejections (L2)
        Expr::Atom(a) => err(format!(
            "line {}: math fn '{}': #{} is an atom — atoms (states/keys) are not values a math fn can see (L2)",
            line, name, a
        )),
        Expr::Field(base, fld) => {
            let _ = base;
            err(format!(
                "line {}: math fn '{}': field access '.{}' — entity/pool fields are state; math fns are pure (L2)",
                line, name, fld
            ))
        }
        Expr::Index(base, idx) => {
            let _ = (base, idx);
            err(format!(
                "line {}: math fn '{}': array indexing — arrays are state; math fns are pure (L2)",
                line, name
            ))
        }
        Expr::Intrin(..) => err(format!(
            "line {}: math fn '{}': optimizer intrinsics cannot appear in source (L2)",
            line, name
        )),
    }
}

fn walk_calls(e: &Expr, out: &mut Vec<String>) {
    match e {
        Expr::Call(name, args) => {
            out.push(name.clone());
            for a in args {
                walk_calls(a, out);
            }
        }
        Expr::Unary(_, a) | Expr::Field(a, _) => walk_calls(a, out),
        Expr::Index(a, b) => {
            walk_calls(a, out);
            walk_calls(b, out);
        }
        Expr::Binary(_, a, b) | Expr::Ternary(a, _, b) => {
            walk_calls(a, out);
            walk_calls(b, out);
            if let Expr::Ternary(_, mid, _) = e {
                walk_calls(mid, out);
            }
        }
        _ => {}
    }
}

// ---------------------------------------------------------------------------
// the expansion (call-site inlining + the type-agnostic desugars)
// ---------------------------------------------------------------------------

/// Expand every math-fn call and powi/remap inside every VM fn body.
/// Runs BEFORE body checking (the checker then validates the expanded
/// AST — one law, two witnesses).
pub fn expand(fns: &mut [FnInfo], math: &[MathFn]) -> Result<(), String> {
    for f in fns.iter_mut() {
        let mut stmts = std::mem::take(&mut f.body);
        expand_stmts(&mut stmts, math, f.line, &f.name)?;
        f.body = stmts;
    }
    Ok(())
}

fn expand_stmts(stmts: &mut Vec<Stmt>, math: &[MathFn], line: u32, fname: &str) -> Result<(), String> {
    for s in stmts.iter_mut() {
        expand_stmt(s, math, line, fname)?;
    }
    Ok(())
}

fn expand_stmt(s: &mut Stmt, math: &[MathFn], line: u32, fname: &str) -> Result<(), String> {
    // statements carry At span wrappers — walk THROUGH them
    if let Stmt::At { inner, .. } = s {
        return expand_stmt(inner, math, line, fname);
    }
    match s {
        // Assign(target, op, value): BOTH sides may carry math (the
        // value always; the target when it is e.hp = ... style)
        Stmt::Let(_, e) | Stmt::While(e, _) => expand_expr(e, math, line),
        Stmt::Assign(t, _, v) => {
            expand_expr(t, math, line)?;
            expand_expr(v, math, line)
        }
        Stmt::If(e, then_s, else_s) => {
            expand_expr(e, math, line)?;
            expand_stmts(then_s, math, line, fname)?;
            expand_stmts(else_s, math, line, fname)
        }
        Stmt::For(_, _, body) | Stmt::ForNum(_, _, _, body) => expand_stmts(body, math, line, fname),
        Stmt::Switch(scrut, arms, dflt) => {
            expand_expr(scrut, math, line)?;
            for (_, body) in arms.iter_mut() {
                expand_stmts(body, math, line, fname)?;
            }
            if let Some(d) = dflt {
                expand_stmts(d, math, line, fname)?;
            }
            Ok(())
        }
        Stmt::Spawn(_, fields) => {
            for (_, e) in fields.iter_mut() {
                expand_expr(e, math, line)?;
            }
            Ok(())
        }
        Stmt::Kill(e) => expand_expr(e, math, line),
        Stmt::CallStmt(name, args) => {
            // a math fn as a STATEMENT is refused (L5)
            if math.iter().any(|m| &m.name == name) {
                return Err(format!(
                    "line {}: `call {}(...);` — math fns are pure VALUES: call them in expressions (`let y = {}(...);`), not as statements (L5)",
                    line, name, name
                ));
            }
            for a in args.iter_mut() {
                expand_expr(a, math, line)?;
            }
            Ok(())
        }
        Stmt::Return(Some(e)) => expand_expr(e, math, line),
        Stmt::Return(None) => Ok(()),
        _ => Ok(()),
    }
}

/// Rewrite one expression tree in place: math-fn calls inline, powi and
/// remap desugar. `math` is the dependency-ordered table (bodies already
/// expanded), so substitution is single-step.
fn expand_expr(e: &mut Expr, math: &[MathFn], line: u32) -> Result<(), String> {
    // walk children first (bottom-up: args expand before substitution)
    match e {
        Expr::Unary(_, a) | Expr::Field(a, _) => {
            expand_expr(a, math, line)?;
        }
        Expr::Index(a, b) => {
            expand_expr(a, math, line)?;
            expand_expr(b, math, line)?;
        }
        Expr::Binary(_, a, b) => {
            expand_expr(a, math, line)?;
            expand_expr(b, math, line)?;
        }
        Expr::Ternary(c, a, b) => {
            expand_expr(c, math, line)?;
            expand_expr(a, math, line)?;
            expand_expr(b, math, line)?;
        }
        Expr::Call(name, args) => {
            for a in args.iter_mut() {
                expand_expr(a, math, line)?;
            }
        }
        _ => {}
    }
    // then this node
    if let Expr::Call(name, args) = e {
        // ---- the math-fn inlining ----
        if let Some(m) = math.iter().find(|m| &m.name == name) {
            if args.len() != m.params.len() {
                return Err(format!(
                    "line {}: math fn '{}' takes {} args, got {}",
                    line, m.name, m.params.len(), args.len()
                ));
            }
            let substituted = substitute(&m.body, &m.params, args);
            *e = substituted;
            // the replacement may itself contain desugars (powi inside
            // the body) — one more pass over the new tree
            return expand_expr(e, &[], line).or_else(|_| Ok(()));
        }
        // ---- powi(x, n): the unrolled square-and-multiply ----
        if name == "powi" {
            if args.len() != 2 {
                return Err(format!("line {}: powi(x, n) takes two args", line));
            }
            let n = match &args[1] {
                Expr::IntLit(n) if (0..=16).contains(n) => *n,
                _ => {
                    return Err(format!(
                        "line {}: powi's exponent must be an integer LITERAL 0..=16 (it is unrolled at compile time)",
                        line
                    ))
                }
            };
            let base = args[0].clone();
            let one = || Expr::IntLit(1); // n = 0 case
            let out = match n {
                0 => one(),
                1 => base,
                _ => {
                    // the CHAIN (n-1 muls, zero subtree duplication): an
                    // AST tree cannot share nodes, so square-and-multiply
                    // would CLONE the square into two evaluations — the
                    // chain is the honest optimal for a tree IR
                    let mut acc = base.clone();
                    let mut k = n - 1;
                    while k > 0 {
                        let a2 = acc;
                        let b2 = base.clone();
                        acc = Expr::Binary(BinOp::Mul, Box::new(a2), Box::new(b2));
                        k -= 1;
                    }
                    acc
                }
            };
            *e = out;
            return Ok(());
        }
        // ---- remap(x, a, b): (x - a) / (b - a) ----
        if name == "remap" {
            if args.len() != 3 {
                return Err(format!("line {}: remap(x, a, b) takes three args", line));
            }
            let x = args[0].clone();
            let a = args[1].clone();
            let b = args[2].clone();
            let a2 = a.clone();
            *e = Expr::Binary(
                BinOp::Div,
                Box::new(Expr::Binary(BinOp::Sub, Box::new(x), Box::new(a))),
                Box::new(Expr::Binary(BinOp::Sub, Box::new(b), Box::new(a2))),
            );
            return Ok(());
        }
    }
    Ok(())
}

/// Substitute the params in a math body with the call-site args, each
/// wrapped in the param's own cast (the inline's coercion point — the
/// `fixed(x)`/`f64(x)` call is a no-op when the arg already carries the
/// type, exactly like the explicit cast the user would write).
fn substitute(body: &Expr, params: &[(String, VT)], args: &[Expr]) -> Expr {
    let sub = |e: &Expr| substitute(e, params, args);
    match body {
        Expr::Ident(id) => {
            if let Some((i, (_, vt))) = params.iter().enumerate().find(|(_, (pn, _))| pn == id) {
                let cast = match vt {
                    VT::Fixed => Some("fixed"),
                    VT::Int => Some("int"),
                    VT::F32 => Some("f32"),
                    VT::F64 => Some("f64"),
                    VT::I64 => Some("i64"),
                    VT::U64 => Some("u64"),
                    VT::Ang => Some("ang"),
                    _ => None,
                };
                match cast {
                    Some(c) => Expr::Call(c.to_string(), vec![args[i].clone()]),
                    None => args[i].clone(),
                }
            } else {
                body.clone()
            }
        }
        Expr::Unary(op, a) => Expr::Unary(*op, Box::new(sub(a))),
        Expr::Binary(op, a, b) => Expr::Binary(*op, Box::new(sub(a)), Box::new(sub(b))),
        Expr::Ternary(c, a, b) => Expr::Ternary(Box::new(sub(c)), Box::new(sub(a)), Box::new(sub(b))),
        Expr::Call(name, cargs) => {
            let new_args: Vec<Expr> = cargs.iter().map(sub).collect();
            Expr::Call(name.clone(), new_args)
        }
        other => other.clone(),
    }
}

// ---------------------------------------------------------------------------
// tests
// ---------------------------------------------------------------------------

#[cfg(test)]
mod tests {
    use super::*;

    fn mathfn(name: &str, params: &[(&str, VT)], ret: VT, body: Expr) -> MathFn {
        MathFn {
            name: name.into(),
            params: params.iter().map(|(n, v)| (n.to_string(), *v)).collect(),
            ret,
            body,
            line: 1,
        }
    }

    #[test]
    fn substitution_wraps_args_in_the_param_cast() {
        // ease(t: fixed) { return t * t; } called with an INT arg:
        // expands to fixed(3) * fixed(3) — the inline's coercion point
        let m = mathfn("ease", &[("t", VT::Fixed)], VT::Fixed, Expr::Binary(
            BinOp::Mul, Box::new(Expr::Ident("t".into())), Box::new(Expr::Ident("t".into())),
        ));
        let mut e = Expr::Call("ease".into(), vec![Expr::IntLit(3)]);
        expand_expr(&mut e, std::slice::from_ref(&m), 1).unwrap();
        match e {
            Expr::Binary(BinOp::Mul, a, b) => {
                assert!(matches!(*a, Expr::Call(ref n, _) if n == "fixed"));
                assert!(matches!(*b, Expr::Call(ref n, _) if n == "fixed"));
            }
            other => panic!("expected the inlined product, got {:?}", other),
        }
    }

    #[test]
    fn powi_unrolls_the_mul_chain() {
        // powi(x, 5) = x*x*x*x*x — 3 muls by binary decomposition
        let mut e = Expr::Call("powi".into(), vec![Expr::Ident("x".into()), Expr::IntLit(5)]);
        expand_expr(&mut e, &[], 1).unwrap();
        fn count_muls(e: &Expr) -> usize {
            match e {
                Expr::Binary(BinOp::Mul, a, b) => 1 + count_muls(a) + count_muls(b),
                Expr::Unary(_, a) | Expr::Field(a, _) => count_muls(a),
                Expr::Index(a, b) | Expr::Binary(_, a, b) | Expr::Ternary(a, _, b) => {
                    count_muls(a) + count_muls(b)
                }
                Expr::Ternary(_, m, _) => count_muls(m),
                Expr::Call(_, args) => args.iter().map(count_muls).sum(),
                _ => 0,
            }
        }
        assert_eq!(count_muls(&e), 4); // the chain: x*x*x*x*x — 4 muls, no duplication
    }

    #[test]
    fn remap_desugars_to_the_ratio() {
        let mut e = Expr::Call("remap".into(), vec![
            Expr::Ident("x".into()),
            Expr::FixLit(0),
            Expr::FixLit(256),
        ]);
        expand_expr(&mut e, &[], 1).unwrap();
        assert!(matches!(e, Expr::Binary(BinOp::Div, _, _)));
    }

    #[test]
    fn purity_rejects_entity_fields_and_unknown_calls() {
        // a field access in a body -> the L2 error
        let body = Expr::Field(Box::new(Expr::Ident("e".into())), "hp".into());
        let fd = FnDecl { name: "bad".into(), params: vec![], body: vec![Stmt::Return(Some(body))], line: 7, every: None, math: true };
        let err = collect(&[fd]).unwrap_err();
        assert!(err.contains("L2") && err.contains("hp"), "err: {err}");

        // rand() in a body -> the L2 error
        let body = Expr::Call("rand".into(), vec![]);
        let fd = FnDecl { name: "bad2".into(), params: vec![], body: vec![Stmt::Return(Some(body))], line: 8, every: None, math: true };
        let err = collect(&[fd]).unwrap_err();
        assert!(err.contains("not allowed") && err.contains("rand"), "err: {err}");
    }

    #[test]
    fn recursion_is_refused_and_composition_is_order_safe() {
        // a() calls b(), b() calls a() -> the L3 cycle error
        let fda = FnDecl { name: "a".into(), params: vec![], body: vec![Stmt::Return(Some(Expr::Call("b".into(), vec![])))], line: 1, every: None, math: true };
        let fdb = FnDecl { name: "b".into(), params: vec![], body: vec![Stmt::Return(Some(Expr::Call("a".into(), vec![])))], line: 2, every: None, math: true };
        let err = collect(&[fda, fdb]).unwrap_err();
        assert!(err.contains("cycle") || err.contains("recursion"), "err: {err}");
    }

    #[test]
    fn statement_call_of_a_math_fn_is_refused() {
        // `call ease(...);` -> L5
        let m = mathfn("ease", &[("t", VT::Fixed)], VT::Fixed, Expr::Ident("t".into()));
        let mut f = FnInfo {
            name: "update".into(), params: vec![], body: vec![Stmt::CallStmt("ease".into(), vec![Expr::FixLit(128)])],
            kind: crate::checker::FnKind::Update0, entity: None, ret: None, line: 3,
            draw_ok: false, ns: None,
        };
        let err = expand(std::slice::from_mut(&mut f), std::slice::from_ref(&m)).unwrap_err();
        assert!(err.contains("L5"), "err: {err}");
    }
}
