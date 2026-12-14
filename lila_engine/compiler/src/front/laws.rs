//! front/laws.rs — the 4 UNIVERSAL MAPPING LAWS, validation pass.
//!
//! LAW 1 (state) and LAW 3 (collections) fire at PARSE time — the adapter
//! records a violation the moment it sees a reference type or a heap
//! shape, with the exact host span. This pass adds the checks that need
//! the WHOLE program:
//!
//!   * LAW 2 numbers — field defaults, typed locals, and global writes
//!     that narrow a fixed-point literal into an integer are rejected
//!     loudly (never silently truncated);
//!   * LAW 4 systems — Draw* purity: no state writes inside Draw* fns
//!     (direct writes here; the checker's draw-safety fixpoint is the
//!     transitive backstop, reporting through the host line map);
//!   * the mangle pass (front/mangle.rs) runs LAST, only on a clean IR.
//!
//! Every rejection is a guided error pointing at the .ts/.cs position.

use crate::front::ir::*;
use crate::front::mangle;
use std::collections::HashSet;

/// THE NUMBER RULE (one function, every call site).
///
/// A TypeScript `number` is a native binary32 value (`f32`) — the JIT's
/// number, no Q24.8 round trip — EXCEPT when the value is a whole count or
/// an index: loop counters/bounds, capacities, array lengths and counts.
/// Those are `u16` (the engine's int cell). An explicit `fixed` annotation
/// stays Q24.8 everywhere, and C# keeps the legacy fixed mapping (its
/// `float`/`double` are already explicit). `.lila` never reaches this
/// function: `fixed` is untouched for the goldens.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum NumberRole {
    /// stored state: entity/global field, a typed local, a parameter
    Value,
    /// a whole count or an index (loop bound, capacity, length, counter)
    WholeCount,
    /// a whole count that a negative literal proves signed (`let d = -3`)
    SignedCount,
    /// the source wrote `fixed` (or the source language is C#)
    ExplicitFixed,
}

/// THE NUMBER RULE — the one place that decides what a TypeScript
/// `number`/`float` becomes. `Value` is native binary32 (f32); a whole
/// count or index stays an integer (u16, or s16 when a negative literal
/// proves it signed); `.lila` and an explicit `fixed` stay Q24.8.
pub fn number_type(lang: HostLang, role: NumberRole) -> FieldTy {
    match (lang, role) {
        (HostLang::TypeScript, NumberRole::Value) => FieldTy::F32,
        (HostLang::TypeScript, NumberRole::WholeCount) => FieldTy::U(16),
        (HostLang::TypeScript, NumberRole::SignedCount) => FieldTy::S(16),
        _ => FieldTy::Fixed,
    }
}

pub fn apply(ir: &mut LilaFrontIr) -> Result<(), String> {
    let mut diags: Vec<FrontDiag> = Vec::new();
    law2_field_defaults(ir, &mut diags);
    law2_narrowing(ir, &mut diags);
    law4_draw_purity(ir, &mut diags);
    if !diags.is_empty() {
        return Err(render_diags(&ir.files, &diags));
    }
    mangle::assign(ir);
    // THE NUMBER RULE's second half: insert the casts the f32 lowering
    // needs (TypeScript only; no-op for C#, and .lila never gets here)
    crate::front::retype::apply(ir);
    Ok(())
}

// ----------------------------------------------------------------------------
// LAW 2 — numbers: no silent fixed->int narrowing
// ----------------------------------------------------------------------------

fn law2_field_defaults(ir: &LilaFrontIr, diags: &mut Vec<FrontDiag>) {
    let check = |f: &FieldIr, owner: &str, diags: &mut Vec<FrontDiag>| {
        if f.ty.is_integer() {
            if let Some(d) = &f.default {
                if d.kind == LitKind::Fix {
                    diags.push(FrontDiag {
                        span: f.span,
                        code: DiagCode::Law2Numbers,
                        msg: format!(
                            "`{}.{}` is an integer field but its default `{}` is a fixed-point literal",
                            owner, f.display, d.text
                        ),
                        hint: "write the integer default (`= 3`, not `= 3.0`) — LILA never narrows silently".into(),
                    });
                }
            }
        }
    };
    for e in &ir.entities {
        for f in &e.fields {
            check(f, &e.name, diags);
        }
    }
    for f in &ir.globals {
        check(f, "global", diags);
    }
}

fn law2_narrowing(ir: &LilaFrontIr, diags: &mut Vec<FrontDiag>) {
    let global_ints: HashSet<&str> = ir
        .globals
        .iter()
        .filter(|g| g.ty.is_integer())
        .map(|g| g.display.as_str())
        .collect();
    // Q10: a write to an int global whose value is a DECIMAL is the same
    // silent narrowing the literal rule rejects, only spelled as an
    // expression (`n = n - 1.5`). Before this check it fell through to the
    // lowered-text stage and the file died with a checker message from a
    // line the author never wrote.
    let global_floats: HashSet<&str> = ir
        .globals
        .iter()
        .filter(|g| !g.ty.is_integer())
        .map(|g| g.display.as_str())
        .collect();
    for f in &ir.fns {
        let mut locals: HashSet<String> = HashSet::new();
        walk_narrow(&f.body, &mut locals, &global_ints, &global_floats, diags);
    }
}

/// Can this expression hold a decimal? A decimal literal, a decimal global,
/// or a call that returns one. Unknown calls and locals stay "no", so the
/// rule never guesses: what it rejects, it rejects with proof.
fn floaty(e: &FExpr, global_floats: &HashSet<&str>) -> bool {
    match &e.kind {
        FExprKind::Lit(l) => matches!(l.kind, LitKind::Fix | LitKind::F32),
        FExprKind::Ident(n) => global_floats.contains(n.as_str()),
        FExprKind::Unary { expr, .. } => floaty(expr, global_floats),
        FExprKind::Binary { lhs, rhs, .. } => {
            floaty(lhs, global_floats) || floaty(rhs, global_floats)
        }
        FExprKind::Ternary { then, els, .. } => {
            floaty(then, global_floats) || floaty(els, global_floats)
        }
        FExprKind::Call { name, .. } => matches!(
            name.as_str(),
            "f32" | "fixed" | "fsqrt" | "fabs" | "fma" | "sin" | "cos" | "atan2" | "sqrt"
                | "hypot" | "lerp" | "clamp" | "fmin" | "fmax"
        ),
        _ => false,
    }
}

fn walk_narrow(
    stmts: &[FStmt],
    locals: &mut HashSet<String>,
    global_ints: &HashSet<&str>,
    global_floats: &HashSet<&str>,
    diags: &mut Vec<FrontDiag>,
) {
    for s in stmts {
        match &s.kind {
            FStmtKind::Let { name, ty, expr } => {
                if let Some(t) = ty {
                    if t.is_integer() {
                        if let FExprKind::Lit(Lit { kind: LitKind::Fix, text }) = &expr.kind {
                            diags.push(FrontDiag {
                                span: s.span,
                                code: DiagCode::Law2Numbers,
                                msg: format!(
                                    "local `{}` is {} but the initializer `{}` is fixed-point",
                                    name,
                                    t.lila_spelling(),
                                    text
                                ),
                                hint: "drop the annotation (locals infer), or initialize with an integer".into(),
                            });
                        }
                    }
                }
                locals.insert(name.clone());
            }
            FStmtKind::Assign { target, expr, .. } => {
                if let FExprKind::Ident(n) = &target.kind {
                    if global_ints.contains(n.as_str()) && !locals.contains(n) {
                        if let FExprKind::Lit(Lit { kind: LitKind::Fix, text }) = &expr.kind {
                            diags.push(FrontDiag {
                                span: s.span,
                                code: DiagCode::Law2Numbers,
                                msg: format!(
                                    "global `{}` is an integer but `{}` is a fixed-point literal",
                                    n, text
                                ),
                                hint: "write the integer directly, or declare the global as fixed".into(),
                            });
                        } else if floaty(expr, global_floats) {
                            diags.push(FrontDiag {
                                span: s.span,
                                code: DiagCode::Law2Numbers,
                                msg: format!(
                                    "global `{}` is an integer (u16) but this write produces a decimal — LILA never narrows a decimal into an integer silently",
                                    n
                                ),
                                hint: format!(
                                    "make the global decimal (`let {} = 0.0;`) so the value keeps its fraction, or truncate on purpose (`{} = int(...)`)",
                                    n, n
                                ),
                            });
                        }
                    }
                }
            }
            FStmtKind::If { then, els, .. } => {
                walk_narrow(then, locals, global_ints, global_floats, diags);
                walk_narrow(els, locals, global_ints, global_floats, diags);
            }
            FStmtKind::While { body, .. } | FStmtKind::ForEnt { body, .. } => {
                walk_narrow(body, locals, global_ints, global_floats, diags);
            }
            FStmtKind::ForNum { body, .. } => {
                walk_narrow(body, locals, global_ints, global_floats, diags);
            }
            _ => {}
        }
    }
}

// ----------------------------------------------------------------------------
// LAW 4 — systems: Draw* purity (no state writes)
// ----------------------------------------------------------------------------

fn law4_draw_purity(ir: &LilaFrontIr, diags: &mut Vec<FrontDiag>) {
    let globals: HashSet<&str> = ir.globals.iter().map(|g| g.display.as_str()).collect();
    for f in &ir.fns {
        if !matches!(f.kind, FnKind::Draw0 | FnKind::DrawEnt) {
            continue;
        }
        let mut locals: HashSet<String> = HashSet::new();
        purity_walk(&f.body, &mut locals, &globals, diags);
    }
}

fn purity_walk(
    stmts: &[FStmt],
    locals: &mut HashSet<String>,
    globals: &HashSet<&str>,
    diags: &mut Vec<FrontDiag>,
) {
    for s in stmts {
        let sp = s.span;
        match &s.kind {
            FStmtKind::Let { name, .. } => {
                locals.insert(name.clone());
            }
            FStmtKind::Assign { target, .. } => {
                let bad = match &target.kind {
                    FExprKind::Ident(n) => globals.contains(n.as_str()) && !locals.contains(n),
                    FExprKind::Field { .. } => true, // entity field write
                    FExprKind::Index { .. } => true, // array cell write
                    _ => false,
                };
                if bad {
                    diags.push(FrontDiag {
                        span: sp,
                        code: DiagCode::Law4Systems,
                        msg: "Draw* must be pure — this statement writes game state".into(),
                        hint: "move the write into update(); Draw* reads state and submits draw rows (the checker's draw-safety fixpoint enforces the same law transitively)".into(),
                    });
                }
            }
            FStmtKind::If { then, els, .. } => {
                let mut then_locals = locals.clone();
                purity_walk(then, &mut then_locals, globals, diags);
                let mut els_locals = locals.clone();
                purity_walk(els, &mut els_locals, globals, diags);
            }
            FStmtKind::While { body, .. } | FStmtKind::ForEnt { body, .. } => {
                let mut body_locals = locals.clone();
                purity_walk(body, &mut body_locals, globals, diags);
            }
            FStmtKind::ForNum { var, body, .. } => {
                let mut body_locals = locals.clone();
                body_locals.insert(var.clone());
                purity_walk(body, &mut body_locals, globals, diags);
            }
            FStmtKind::Spawn { .. }
            | FStmtKind::Kill(_)
            | FStmtKind::PoolPush { .. }
            | FStmtKind::PoolRemove(_)
            | FStmtKind::QPush { .. }
            | FStmtKind::SPush { .. } => {
                diags.push(FrontDiag {
                    span: sp,
                    code: DiagCode::Law4Systems,
                    msg: "Draw* must be pure — this statement mutates the simulation".into(),
                    hint: "spawning/killing/pushing is update() work; Draw* only reads and draws".into(),
                });
            }
            // pure statements: draws, calls (the checker proves helper
            // purity transitively), control flow, return
            _ => {}
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::front::host_parse::parse_host;

    fn apply_ts(src: &str) -> Result<LilaFrontIr, String> {
        let mut ir = parse_host(HostLang::TypeScript, "game.ts", src).expect("parse");
        apply(&mut ir)?;
        Ok(ir)
    }

    #[test]
    fn law2_rejects_fixed_default_on_int_fields() {
        let err = apply_ts("interface E { hp: u8 = 3.0; }").expect_err("should fail");
        assert!(err.contains("law-2/numbers"), "{}", err);
        assert!(err.contains("hp"), "{}", err);
        assert!(err.contains("--> game.ts:1"), "{}", err);
    }

    #[test]
    fn law2_rejects_int_local_initialized_with_fixed_literal() {
        let err = apply_ts("function update() { let n: u8 = 1.5; }").expect_err("should fail");
        assert!(err.contains("local `n`"), "{}", err);
    }

    #[test]
    fn law2_rejects_fixed_literal_into_int_global() {
        let src = "Lila.global({ hits: [\"u16\", 0] });\nfunction update() {\n  hits = 3.0;\n}";
        let err = apply_ts(src).expect_err("should fail");
        assert!(err.contains("global `hits`"), "{}", err);
        assert!(err.contains("--> game.ts:3"), "{}", err);
    }

    #[test]
    fn law4_rejects_state_writes_in_draw() {
        let src = r#"
            interface Orb { x: fixed; r: fixed; }
            Lila.global({ hits: ["u16", 0] });
            function draw(e: Orb) { e.r = 1.0; }
            function draw() { hits = hits + 1; }
        "#;
        let err = apply_ts(src).expect_err("should fail");
        assert_eq!(err.matches("law-4/systems").count(), 2, "{}", err);
    }

    #[test]
    fn law4_rejects_spawn_and_pool_push_in_draw() {
        let src = r#"
            interface Orb { x: fixed; }
            function draw() { Lila.spawn(Orb, { x: 1.0 }); }
        "#;
        let err = apply_ts(src).expect_err("should fail");
        assert!(err.contains("mutates the simulation"), "{}", err);
    }

    #[test]
    fn law4_allows_pure_draws_and_local_writes() {
        let src = r#"
            interface Orb { x: fixed; r: fixed; }
            function draw(e: Orb) {
              let d = e.x + 1.0;
              d = d * 2.0;
              Lila.drawq("orbs", e.x, 1.0, 2.0, e.r, 0, 0x8844CCFF);
            }
        "#;
        apply_ts(src).expect("pure draw passes");
    }

    #[test]
    fn clean_irs_get_mangled_and_returned() {
        let src = r#"
            interface Enemy { x: fixed; hp: u8 = 3; }
            interface Player { x: fixed; hp: u8 = 9; }
            function update(e: Enemy) { e.hp = e.hp - 1; }
        "#;
        let ir = apply_ts(src).expect("clean");
        // the mangle pass ran: colliding hp mangled, unique fields kept
        assert_eq!(ir.entity("Enemy").unwrap().fields[1].mangled, "Enemy__hp");
        assert_eq!(ir.entity("Player").unwrap().fields[1].mangled, "Player__hp");
        match &ir.fns[0].body[0].kind {
            FStmtKind::Assign { target, .. } => {
                let s = crate::front::emit_lila::emit_expr(target);
                assert_eq!(s, "e.Enemy__hp");
            }
            other => panic!("expected assign, got {:?}", other),
        }
    }
}
