//! front/mangle.rs — the global field uniqueness fix (LAW 1's hard edge).
//!
//! THE PROBLEM: C# and TypeScript allow two structs to both have a field
//! named `hp` (per-type namespaces). The frontend IR — and the flattened
//! interop field registry (LilaInterop.h/.cs), and synth.rs's dotted-name
//! flattening — want ONE unambiguous spelling per field.
//!
//! THE FIX: the adapter name-mangles colliding entity/pool fields to
//! `TypeName__field` (`Enemy__hp`, `Player__hp`) when emitting LilaFrontIr,
//! exactly like synth.rs already flattens dotted struct fields — while the
//! ORIGINAL name survives on `FieldDecl.display`, so error messages and
//! the interop headers never leak the `__` mangling to the developer.
//!
//! SCOPE: only fields whose display name collides across two+ entities or
//! pools mangle; a unique name keeps its spelling (zero noise for the
//! 99% case). Accesses (`e.hp`), spawn initializers, and pool pushes are
//! rewritten to the mangled spelling using the fn's entity bindings
//! (params + for-loop variables).

use crate::front::ir::*;
use std::collections::HashMap;

/// Assign mangled names on collision and rewrite every access site.
/// Idempotent: runs once, right after the laws pass.
pub fn assign(ir: &mut LilaFrontIr) {
    // 1. count owners per display field name
    let mut owners: HashMap<String, Vec<String>> = HashMap::new();
    for e in &ir.entities {
        for f in &e.fields {
            owners.entry(f.display.clone()).or_default().push(e.name.clone());
        }
    }
    let colliding: Vec<String> = owners
        .into_iter()
        .filter(|(_, v)| v.len() > 1)
        .map(|(k, _)| k)
        .collect();

    // 2. mangle the colliding fields (display stays)
    for e in &mut ir.entities {
        let ename = e.name.clone();
        for f in &mut e.fields {
            if colliding.contains(&f.display) {
                f.mangled = format!("{}__{}", ename, f.display);
            }
        }
    }

    // 3. build per-entity display->mangled maps (only where they differ)
    let mut maps: HashMap<String, HashMap<String, String>> = HashMap::new();
    for e in &ir.entities {
        let m: HashMap<String, String> = e
            .fields
            .iter()
            .filter(|f| f.mangled != f.display)
            .map(|f| (f.display.clone(), f.mangled.clone()))
            .collect();
        if !m.is_empty() {
            maps.insert(e.name.clone(), m);
        }
    }

    // 4. rewrite accesses using the fn's entity bindings
    for f in ir.fns.iter_mut() {
        let mut binds: HashMap<String, String> = HashMap::new();
        for p in &f.params {
            if let ParamTy::Entity(t) = &p.ty {
                binds.insert(p.name.clone(), t.clone());
            }
        }
        rewrite_stmts(&mut f.body, &binds, &maps);
    }
}

fn rewrite_stmts(stmts: &mut [FStmt], binds: &HashMap<String, String>, maps: &HashMap<String, HashMap<String, String>>) {
    for s in stmts {
        rewrite_stmt(s, binds, maps);
    }
}

fn rewrite_stmt(
    s: &mut FStmt,
    binds: &HashMap<String, String>,
    maps: &HashMap<String, HashMap<String, String>>,
) {
    match &mut s.kind {
        FStmtKind::Let { expr, .. } => rewrite_expr(expr, binds, maps),
        FStmtKind::Assign { target, expr, .. } => {
            rewrite_expr(target, binds, maps);
            rewrite_expr(expr, binds, maps);
        }
        FStmtKind::If { cond, then, els } => {
            rewrite_expr(cond, binds, maps);
            rewrite_stmts(then, binds, maps);
            rewrite_stmts(els, binds, maps);
        }
        FStmtKind::While { cond, body } => {
            rewrite_expr(cond, binds, maps);
            rewrite_stmts(body, binds, maps);
        }
        FStmtKind::ForEnt { var, ty, body } => {
            let mut inner = binds.clone();
            inner.insert(var.clone(), ty.clone());
            rewrite_stmts(body, &inner, maps);
        }
        FStmtKind::ForNum { from, to, body, .. } => {
            rewrite_expr(from, binds, maps);
            rewrite_expr(to, binds, maps);
            rewrite_stmts(body, binds, maps);
        }
        FStmtKind::Return(Some(e)) | FStmtKind::Kill(e) | FStmtKind::PoolRemove(e) => {
            rewrite_expr(e, binds, maps);
        }
        FStmtKind::Return(None) | FStmtKind::Break | FStmtKind::Continue => {}
        FStmtKind::Spawn { ty, fields } => {
            if let Some(m) = maps.get(ty) {
                for (name, _) in fields.iter_mut() {
                    if let Some(mn) = m.get(name.as_str()) {
                        *name = mn.clone();
                    }
                }
            }
            for (_, e) in fields.iter_mut() {
                rewrite_expr(e, binds, maps);
            }
        }
        FStmtKind::PoolPush { pool, fields } => {
            if let Some(m) = maps.get(pool) {
                for (name, _) in fields.iter_mut() {
                    if let Some(mn) = m.get(name.as_str()) {
                        *name = mn.clone();
                    }
                }
            }
            for (_, e) in fields.iter_mut() {
                rewrite_expr(e, binds, maps);
            }
        }
        FStmtKind::DrawQ { args, .. }
        | FStmtKind::DrawText { args, .. }
        | FStmtKind::Cam3(args) => {
            for e in args.iter_mut() {
                rewrite_expr(e, binds, maps);
            }
        }
        FStmtKind::DrawNum { value, args } => {
            rewrite_expr(value, binds, maps);
            for e in args.iter_mut() {
                rewrite_expr(e, binds, maps);
            }
        }
        FStmtKind::QPush { val, .. } | FStmtKind::SPush { val, .. } => {
            rewrite_expr(val, binds, maps);
        }
        FStmtKind::CallStmt { args, .. } => {
            for e in args.iter_mut() {
                rewrite_expr(e, binds, maps);
            }
        }
        FStmtKind::Nop { .. } => {}
    }
}

fn rewrite_expr(e: &mut FExpr, binds: &HashMap<String, String>, maps: &HashMap<String, HashMap<String, String>>) {
    match &mut e.kind {
        FExprKind::Field { base, name } => {
            // `e.hp` with e bound to Enemy -> `e.Enemy__hp` (mangled only
            // on collision; display stays everywhere else)
            let base_is_ident = matches!(&base.kind, FExprKind::Ident(_));
            if base_is_ident {
                if let FExprKind::Ident(v) = &base.kind {
                    if let Some(entity) = binds.get(v) {
                        if let Some(m) = maps.get(entity) {
                            if let Some(mn) = m.get(name.as_str()) {
                                *name = mn.clone();
                                return;
                            }
                        }
                    }
                }
            }
            rewrite_expr(base, binds, maps);
        }
        FExprKind::Index { base, idx } => {
            rewrite_expr(base, binds, maps);
            rewrite_expr(idx, binds, maps);
        }
        FExprKind::Unary { expr, .. } => rewrite_expr(expr, binds, maps),
        FExprKind::Binary { lhs, rhs, .. } => {
            rewrite_expr(lhs, binds, maps);
            rewrite_expr(rhs, binds, maps);
        }
        FExprKind::Ternary { cond, then, els } => {
            rewrite_expr(cond, binds, maps);
            rewrite_expr(then, binds, maps);
            rewrite_expr(els, binds, maps);
        }
        FExprKind::Call { args, .. } => {
            for a in args.iter_mut() {
                rewrite_expr(a, binds, maps);
            }
        }
        FExprKind::Lit(_) | FExprKind::Ident(_) | FExprKind::AtomRef(_) => {}
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::front::host_parse::parse_host;

    fn ir_of(src: &str) -> LilaFrontIr {
        let mut ir = parse_host(HostLang::TypeScript, "game.ts", src).expect("parse");
        assign(&mut ir);
        ir
    }

    const COLLIDE: &str = r#"
        interface Enemy { x: fixed; hp: u8 = 3; }
        interface Player { x: fixed; hp: u8 = 9; alive: bool; }
        interface Solo { z: fixed; }
        function update(e: Enemy) { e.hp = e.hp - 1; }
        function update(p: Player) { p.hp = p.hp + 1; p.alive = false; }
        function spawnOne() { Lila.spawn(Enemy, { x: 1.0, hp: 5 }); }
    "#;

    #[test]
    fn colliding_fields_mangle_unique_ones_do_not() {
        let ir = ir_of(COLLIDE);
        let enemy = ir.entity("Enemy").unwrap();
        let player = ir.entity("Player").unwrap();
        let solo = ir.entity("Solo").unwrap();
        // hp collides -> mangled, display preserved
        assert_eq!(enemy.fields[1].mangled, "Enemy__hp");
        assert_eq!(enemy.fields[1].display, "hp");
        assert_eq!(player.fields[1].mangled, "Player__hp");
        // x ALSO collides (both Enemy and Player have x)
        assert_eq!(enemy.fields[0].mangled, "Enemy__x");
        assert_eq!(player.fields[0].mangled, "Player__x");
        // alive is unique -> keeps its spelling
        assert_eq!(player.fields[2].mangled, "alive");
        // Solo's z is unique -> unmangled
        assert_eq!(solo.fields[0].mangled, "z");
    }

    #[test]
    fn accesses_are_rewritten_by_entity_binding() {
        let ir = ir_of(COLLIDE);
        // update(e: Enemy) { e.hp = e.hp - 1; }
        match &ir.fns[0].body[0].kind {
            FStmtKind::Assign { target, expr, .. } => {
                assert_eq!(emit_str(target), "e.Enemy__hp");
                match &expr.kind {
                    FExprKind::Binary { lhs, .. } => assert_eq!(emit_str(lhs), "e.Enemy__hp"),
                    other => panic!("expected binary, got {:?}", other),
                }
            }
            other => panic!("expected assign, got {:?}", other),
        }
        // update(p: Player) — same display name, different mangle
        match &ir.fns[1].body[0].kind {
            FStmtKind::Assign { target, .. } => assert_eq!(emit_str(target), "p.Player__hp"),
            other => panic!("expected assign, got {:?}", other),
        }
        // non-colliding field stays readable
        match &ir.fns[1].body[1].kind {
            FStmtKind::Assign { target, .. } => assert_eq!(emit_str(target), "p.alive"),
            other => panic!("expected assign, got {:?}", other),
        }
    }

    #[test]
    fn spawn_initializers_use_the_mangled_name() {
        let ir = ir_of(COLLIDE);
        match &ir.fns[2].body[0].kind {
            FStmtKind::Spawn { fields, .. } => {
                // x ALSO collides (Enemy.x + Player.x) — both mangled
                assert_eq!(fields[0].0, "Enemy__x");
                assert_eq!(fields[1].0, "Enemy__hp");
            }
            other => panic!("expected spawn, got {:?}", other),
        }
    }

    fn emit_str(e: &FExpr) -> String {
        crate::front::emit_lila::emit_expr(e)
    }
}
