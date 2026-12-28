//! Statement checking: per-fn body rules, placement (draw fns), spawn
//! field typing, v11/v12 statement validation, assignment compatibility.
//! (split out of the checker monolith)

use super::*;

/// v92 6.12: the nine named anchor points, index 0..8.
pub(crate) fn anchor_index(n: &str) -> Option<i32> {
    match n {
        "top_left" => Some(0), "top_center" => Some(1), "top_right" => Some(2),
        "mid_left" => Some(3), "center" => Some(4), "mid_right" => Some(5),
        "bottom_left" => Some(6), "bottom_center" => Some(7), "bottom_right" => Some(8),
        _ => None,
    }
}
use super::expr::{expr_type, lvalue_type};

/// v32.1: the narrow-index trap. Index cells store MASKED to their
/// element width (arr u8: 300 stores as 44 — silently the wrong vertex).
/// When the vertex count is a literal and the mesh has more verts than
/// the buffer can address, reject loudly.
fn check_idx_width(r: &CtxRefs, iid: usize, nv: &Expr, idx: &str, op: &str) -> Result<(), String> {
    let (bits, signed) = match r.arrays[iid].elem_ty {
        Ty::UInt(w) => (w as u64, false),
        Ty::SInt(w) => (w as u64, true),
        _ => return Ok(()),
    };
    if bits >= 32 {
        return Ok(());
    }
    let max_storable: u64 = if signed { (1u64 << (bits - 1)) - 1 } else { (1u64 << bits) - 1 };
    if let Expr::IntLit(v) = nv {
        if (*v as u64) >= 1 && (*v as u64) - 1 > max_storable {
            return Err(format!(
                "line {}: {} index buffer '{}' is {} bits wide but the mesh has {} vertices — indices beyond {} store masked and point at the WRONG vertex silently; widen the array (u16/u32)",
                crate::diag::cur_pos(), op, idx, bits, v, max_storable
            ));
        }
    }
    Ok(())
}

pub(crate) fn check_block(stmts: &[Stmt], env: &mut FnEnv, f: &FnInfo, r: &CtxRefs) -> Result<(), String> {
    for s in stmts {
        // v23.2 SPANS: publish the statement's own position before checking
        // it — error sites render diag::cur_pos() so semantic errors point
        // at the statement, not the fn. Synth/gameplay-generated statements
        // carry no At wrapper; they fall back to the fn's line (no worse
        // than before).
        match s {
            Stmt::At { line, col, .. } => crate::diag::set_pos(*line, *col),
            _ => crate::diag::set_pos(f.line, 0),
        }
        check_stmt(s, env, f, r)?;
    }
    Ok(())
}

pub(crate) fn is_draw_fn(f: &FnInfo) -> bool {
    matches!(f.kind, FnKind::Draw0 | FnKind::DrawEnt)
}

/// v23.13 PRESENTATION HELPERS: may this fn contain draw statements?
/// True for draw fns themselves and for helpers whose every call path is
/// proven to originate in a draw fn (see checker::compute_draw_helper_ok).
/// Shared HUDs / glyph fonts / overlays live in such helpers.
#[inline]
fn may_draw(f: &FnInfo) -> bool {
    is_draw_fn(f) || f.draw_ok
}

/// v17: which statements DISQUALIFY a fn from being callable from draw fns.
fn has_banned_draw_stmt(s: &Stmt) -> bool {
    match s {
        Stmt::Spawn(..) | Stmt::Kill(_) | Stmt::Save(..) | Stmt::Goto(_)
        | Stmt::FsmStep(_) | Stmt::CallTable(..)
        | Stmt::PoolPush(..) | Stmt::PoolRemove(_)
        | Stmt::Emit(_)
        | Stmt::MapPut(..) | Stmt::MapDel(..) | Stmt::PSort(..)
        | Stmt::QPush(..) | Stmt::SPush(..)
        | Stmt::AFill(..) | Stmt::ACopy(..) | Stmt::AShuf(..)
        | Stmt::QuatAA { .. } | Stmt::QMul { .. } | Stmt::M4QT { .. }
        | Stmt::M4Mul { .. } | Stmt::SkinV { .. } | Stmt::M4Look { .. }
        | Stmt::TexSet { .. } | Stmt::MeshTile { .. } => true,
        // v31 hygiene: the collide scans (solo + merged) are mutating engine
        // services — unreachable in draw fns by construction (lower_collides
        // only emits into update()), but the ban is defense in depth.
        Stmt::SpatScan(..) | Stmt::SpatScanMerged(..) => true,
        Stmt::If(_, a, b) => a.iter().any(has_banned_draw_stmt) || b.iter().any(has_banned_draw_stmt),
        Stmt::While(_, b) | Stmt::For(_, _, b) | Stmt::ForNum(_, _, _, b) | Stmt::ForMask(_, _, _, b)
            => b.iter().any(has_banned_draw_stmt),
        Stmt::Switch(_, arms, dflt) => {
            arms.iter().any(|(_, body)| body.iter().any(has_banned_draw_stmt))
                || dflt.as_ref().is_some_and(|d| d.iter().any(has_banned_draw_stmt))
        }
        // v23.2 SPANS: look through the positional wrapper — a wrapped spawn
        // is still a spawn. (Same class of bug as the old walk_calls leak:
        // a catch-all here would let draw fns smuggle side effects.)
        Stmt::At { inner, .. } => has_banned_draw_stmt(inner),
        _ => false,
    }
}

/// v17 DRAW-SAFETY FIXPOINT: a fn is draw-safe when every statement in it is
/// presentation-only AND every fn it calls is draw-safe too (closes the old
/// bypass where a draw fn could `call` a helper that spawns). Mutual
/// recursion stays unsafe unless every member qualifies — the fixpoint
/// starts optimistic and removes violators until stable.
pub(crate) fn compute_draw_safe(fns: &[FnInfo]) -> Vec<bool> {
    let mut safe: Vec<bool> = fns.iter()
        .map(|f| !f.body.iter().any(has_banned_draw_stmt))
        .collect();
    // resolve call edges until stable (bounded by n^2 worst case — fine for
    // the 65535-fn ceiling in practice, games have tens)
    let mut changed = true;
    while changed {
        changed = false;
        for (i, f) in fns.iter().enumerate() {
            if !safe[i] { continue; }
            let mut calls_banned = false;
            walk_calls(&f.body, fns, &mut |name| {
                if let Some(fi) = fns.iter().position(|x| x.name == name && matches!(x.kind, FnKind::Helper | FnKind::Scene)) {
                    if !safe[fi] { calls_banned = true; }
                }
            });
            if calls_banned { safe[i] = false; changed = true; }
        }
    }
    safe
}

/// Render a raw Q24.8 literal for error messages ("1.5", "-0.25").
fn fixed_label_str(raw: i64) -> String {
    let v = raw as f64 / 256.0;
    format!("{}", v)
}

// v23.1: delegated to the shared TOTAL walker in ast.rs — the hand-rolled
// version visited only Stmt::CallStmt, so a call in expression position
// (`let d = helper(e);`, `x = f() + 1;`) could smuggle a spawning helper
// into a draw fn past this fixpoint.
fn walk_calls(stmts: &[Stmt], fns: &[FnInfo], f: &mut impl FnMut(&str)) {
    let _ = fns;
    crate::ast::walk_call_names_stmts(stmts, f);
}

pub(crate) fn check_stmt(s: &Stmt, env: &mut FnEnv, f: &FnInfo, r: &CtxRefs) -> Result<(), String> {
    match s {
        // v23.2 SPANS: the parser wraps every statement in At — positional
        // metadata only, recurse through it (check_block already published
        // the position).
        Stmt::At { inner, .. } => check_stmt(inner, env, f, r),
        Stmt::Let(name, e) => {
            if name == "cam_x" || name == "cam_y" {
                return Err(format!("line {}: local '{}' is reserved (engine camera registers)", crate::diag::cur_pos(), name));
            }
            let vt = expr_type(e, &env.locals, f, r)?;
            // v23.7 (latent-bug fix): vec4fixed values are FOUR stack cells;
            // a local is ONE slot. Codegen's let would store one cell and
            // leave three strays on the stack — the documented design ("a
            // vec4fixed cannot live in one local (it is four)") intended a
            // gate that was never wired. Loud gate: feed vec4 values
            // straight into calls/returns, or store lanes individually.
            if vt == VT::Vec4Fixed {
                return Err(format!("line {}: local '{}' would be vec4fixed — vec4fixed values are stack-immediate (four cells) and cannot live in one local — pass them to calls/returns or store lanes individually", crate::diag::cur_pos(), name));
            }
            // `let` rebinds (Python-style): an existing local of the same name
            // is overwritten and re-typed; VM slots are untyped i32.
            if let Some(slot) = env.locals.iter_mut().find(|(n, _)| n == name) {
                slot.1 = vt;
            } else {
                env.locals.push((name.clone(), vt));
            }
            Ok(())
        }
        Stmt::Assign(target, op, val) => {
            let (tvt, desc) = lvalue_type(target, &env.locals, f, r)?;
            let vvt = expr_type(val, &env.locals, f, r)?;
            check_assign_compat(tvt, vvt, *op, &desc, crate::diag::cur_pos())?;
            Ok(())
        }
        Stmt::If(cond, a, b) => {
            let cvt = expr_type(cond, &env.locals, f, r)?;
            if cvt != VT::Bool {
                return Err(format!("line {}: if condition must be bool, got {:?}", crate::diag::cur_pos(), cvt));
            }
            check_block(a, env, f, r)?;
            check_block(b, env, f, r)?;
            Ok(())
        }
        Stmt::While(cond, body) => {
            let cvt = expr_type(cond, &env.locals, f, r)?;
            if cvt != VT::Bool {
                return Err(format!("line {}: while condition must be bool, got {:?}", crate::diag::cur_pos(), cvt));
            }
            // v67: while IS a loop — break/continue inside it are legal.
            // For/ForNum already count; While never did, so `continue` under
            // any while was rejected as outside a loop.
            env.loop_depth += 1;
            let rc = check_block(body, env, f, r);
            env.loop_depth -= 1;
            rc
        }
        Stmt::For(var, ent, body) => {
            // v20 POOLS: the same shape iterates a pool when the name is one
            // (pools and entity types never share names — checked earlier).
            // v24 SCOPING FIX: depth-save + truncate (was a blind pop). The
            // pop removed the LAST body binding, so a body containing `let`
            // made the pop eat the WRONG entry and the loop var LEAKED into
            // the enclosing scope; the next same-named loop then resolved
            // against the stale binding (the collide ring-chain bug: chained
            // scans died on "entity A has no field 'touch_C_6'" while stars
            // worked by type-coincidence). Truncate removes exactly the
            // loop's own window: var + everything the body pushed.
            if let Some(&pi) = r.pool_index.get(ent) {
                let d = env.locals.len();
                env.locals.push((var.clone(), VT::Pool(pi)));
                env.loop_depth += 1;
                let rc = check_block(body, env, f, r);
                env.loop_depth -= 1;
                env.locals.truncate(d);
                return rc;
            }
            let ei = *r.ent_index.get(ent)
                .ok_or_else(|| format!("line {}: for-loop over unknown entity or pool '{}'", crate::diag::cur_pos(), ent))?;
            let d = env.locals.len();
            env.locals.push((var.clone(), VT::Ent(ei)));
            env.loop_depth += 1;
            let rc = check_block(body, env, f, r);
            env.loop_depth -= 1;
            env.locals.truncate(d);
            rc
        }
        // v17: `for (i: A..B)` — integer counting loop (half-open, step +1).
        // Bounds are evaluated ONCE and must be int-typed; the loop var
        // binds LIKE A `let` (Python for-loop semantics: it rebinds an
        // existing name and stays in scope after the loop) — deliberately
        // unlike entity for-loops, whose variable is popped (v16 semantics).
        Stmt::ForNum(var, from, to, body) => {
            for (e, what) in [(from, "for range start"), (to, "for range end")] {
                let vt = expr_type(e, &env.locals, f, r)?;
                if vt != VT::Int {
                    return Err(format!("line {}: {} must be int (got {:?}) — use int() for fixed bounds", crate::diag::cur_pos(), what, vt));
                }
            }
            if let Some(slot) = env.locals.iter_mut().rev().find(|(n, _)| *n == *var) {
                slot.1 = VT::Int; // rebind (let-style; innermost binding wins)
            } else {
                env.locals.push((var.clone(), VT::Int));
            }
            env.loop_depth += 1;
            let rc = check_block(body, env, f, r);
            env.loop_depth -= 1;
            rc
        }
        // v17 LOOP CONTROL — the checker proves they are inside a loop;
        // codegen binds them to the innermost one.
        Stmt::Break | Stmt::Continue => {
            if env.loop_depth == 0 {
                return Err(format!("line {}: '{}' outside a loop", crate::diag::cur_pos(),
                    if matches!(s, Stmt::Break) { "break" } else { "continue" }));
            }
            Ok(())
        }
        // v17: switch — scrutinee evaluated once; labels must match its
        // value class (int labels widen against a fixed scrutinee exactly
        // like `==`; fixed labels against an int scrutinee are a mismatch).
        Stmt::Switch(x, arms, _dflt) => {
            let svt = expr_type(x, &env.locals, f, r)?;
            if !matches!(svt, VT::Int | VT::Fixed | VT::Ang) {
                return Err(format!("line {}: switch scrutinee must be int, fixed or ang, got {:?}", crate::diag::cur_pos(), svt));
            }
            for (labels, _) in arms {
                for (raw, is_fix) in labels {
                    if *is_fix && svt != VT::Fixed {
                        return Err(format!("line {}: switch label '{}' is a fixed literal but the scrutinee is {:?}",
                            crate::diag::cur_pos(), fixed_label_str(*raw), svt));
                    }
                    if !*is_fix && svt == VT::Fixed {
                        // int literal against fixed scrutinee: widens (v << 8)
                    }
                    let _ = raw;
                }
            }
            // bodies check with the loop depth intact but no new scope
            let mut dflt_err = None;
            for (_, body) in arms {
                check_block(body, env, f, r)?;
            }
            if let Some(d) = _dflt {
                if let Err(e) = check_block(d, env, f, r) { dflt_err = Some(e); }
            }
            dflt_err.map_or(Ok(()), Err)
        }
        Stmt::Spawn(ent, inits) => {
            if is_draw_fn(f) {
                return Err(format!("line {}: spawn is not allowed in draw fns", crate::diag::cur_pos()));
            }
            let ei = *r.ent_index.get(ent)
                .ok_or_else(|| format!("line {}: spawn of unknown entity '{}'", crate::diag::cur_pos(), ent))?;
            for (fname, e) in inits {
                if fname == "vbox" || fname == "hbox" || fname == "margin" || fname == "size_w" || fname == "size_h" || fname == "slope" || fname == "slope_limit" || fname == "ray0" || fname == "ray1" || fname == "ray2" || fname == "ray3" || fname == "ray4" || fname == "area_w" || fname == "area_h" || fname == "gravity" || fname == "control" || fname == "ctl_id" {
                    let vt2 = expr_type(e, &env.locals, f, r)?;
                    if !matches!(vt2, VT::Int | VT::Fixed) {
                        return Err(format!("line {}: spawn {}: `{}` needs a number of pixels", crate::diag::cur_pos(), ent, fname));
                    }
                    continue;
                }
                if fname == "solid" || fname == "move_and_slide" {
                    if !matches!(e, Expr::BoolLit(_)) {
                        return Err(format!("line {}: spawn {}: {} needs true or false", crate::diag::cur_pos(), ent, fname));
                    }
                    continue;
                }
                if fname == "on_enter" || fname == "on_leave" {
                    if !matches!(e, Expr::Ident(_)) {
                        return Err(format!("line {}: spawn {}: {} needs a function name", crate::diag::cur_pos(), ent, fname));
                    }
                    continue;
                }
                if fname == "label" {
                    if !matches!(e, Expr::Atom(_)) {
                        return Err(format!("line {}: spawn {}: label needs a text atom (#name)", crate::diag::cur_pos(), ent));
                    }
                    continue;
                }
                if fname == "label_str" {
                    let lvt = expr_type(e, &env.locals, f, r)?;
                    if !matches!(lvt, VT::Int | VT::Fixed) {
                        return Err(format!("line {}: spawn {}: label_str needs a string id 0..63", crate::diag::cur_pos(), ent));
                    }
                    continue;
                }
                if fname == "label_scale" {
                    let svt = expr_type(e, &env.locals, f, r)?;
                    if !matches!(svt, VT::Int | VT::Fixed) {
                        return Err(format!("line {}: spawn {}: label_scale needs a positive fixed scale", crate::diag::cur_pos(), ent));
                    }
                    continue;
                }
                if fname == "label_kern" || fname == "label_screen" {
                    if !matches!(e, Expr::BoolLit(_)) {
                        return Err(format!("line {}: spawn {}: {} needs true or false", crate::diag::cur_pos(), ent, fname));
                    }
                    continue;
                }
                if fname == "bar" {
                    let bvt = expr_type(e, &env.locals, f, r)?;
                    if !matches!(bvt, VT::Fixed | VT::Int | VT::F32) {
                        return Err(format!("line {}: spawn {}: bar needs a fill value 0..1", crate::diag::cur_pos(), ent));
                    }
                    continue;
                }
                if fname == "anchor" {
                    match e {
                        Expr::IntLit(a) if *a <= 8 => {}
                        Expr::Ident(n) if anchor_index(n).is_some() => {}
                        _ => return Err(format!("line {}: spawn {}: anchor must be 0..8 or a name (top_left, top_center, top_right, mid_left, center, mid_right, bottom_left, bottom_center, bottom_right)", crate::diag::cur_pos(), ent)),
                    }
                    continue;
                }
                if fname == "parent" {
                    let pvt = expr_type(e, &env.locals, f, r)?;
                    let pei = match pvt {
                        VT::Ent(pei) => pei,
                        _ => return Err(format!("line {}: spawn {}: parent must be an entity handle, got {:?}", crate::diag::cur_pos(), ent, pvt)),
                    };
                    if pei != ei {
                        return Err(format!("line {}: spawn {}: parent is a `{}` handle — a child needs the same type as its parent", crate::diag::cur_pos(), ent, r.entities[pei].name));
                    }
                    continue;
                }
                let fi = r.entities[ei].fields.iter().position(|x| &x.name == fname)
                    .ok_or_else(|| format!("line {}: entity {} has no field '{}'", crate::diag::cur_pos(), ent, fname))?;
                // v53: a private field is not spawnable from outside its namespace
                super::check_field_privacy(
                    &crate::diag::cur_pos(), &r.entities[ei].name, &r.entities[ei].ns,
                    fname, r.entities[ei].fields[fi].private, f)?;
                let fvt = r.entities[ei].fields[fi].vt;
                let vvt = expr_type(e, &env.locals, f, r)?;
                check_assign_compat(fvt, vvt, AssignOp::Set, &format!("spawn {}.{}", ent, fname), crate::diag::cur_pos())?;
            }
            Ok(())
        }
        Stmt::Kill(e) => {
            if is_draw_fn(f) {
                return Err(format!("line {}: kill is not allowed in draw fns", crate::diag::cur_pos()));
            }
            let vt = expr_type(e, &env.locals, f, r)?;
            match vt {
                VT::Ent(_) => Ok(()),
                _ => Err(format!("line {}: kill needs an entity reference, got {:?}", crate::diag::cur_pos(), vt)),
            }
        }
        // v20 POOLS: `push P { ... }` — append a row. Gameplay-side only; the
        // init list validates like spawn's (names + assign-compat + no dups).
        // v20 SIGNALS: `emit #death;` — the atom must be a declared signal.
        // Gameplay-side only: handlers are arbitrary helpers (may mutate).
        Stmt::Emit(atom) => {
            if is_draw_fn(f) {
                return Err(format!("line {}: emit is not allowed in draw fns (handlers may mutate game state)", crate::diag::cur_pos()));
            }
            if !r.signal_index.contains_key(atom) {
                return Err(format!("line {}: emit #{}: no such signal declared (signal #{} {{ handlers... }})",
                    crate::diag::cur_pos(), r.aname(*atom), r.aname(*atom)));
            }
            Ok(())
        }
        // v20 COROUTINES: lowered away by states::expand before checking;
        // reaching here means the pass missed a path — fail loudly.
        Stmt::State(..) | Stmt::Wait(_) | Stmt::GotoState(_) => {
            Err(format!("line {}: internal: coroutine statement reached the checker", crate::diag::cur_pos()))
        }
        // v21 DICTS: `mput(D, k, v);` — insert/overwrite. Gameplay-side only
        // (the table is game state). Keys and values are raw 32-bit cells:
        // int or fixed both legal (fixed keys hash their Q24.8 bit pattern).
        Stmt::MapPut(d, k, v) => {
            if is_draw_fn(f) {
                return Err(format!("line {}: mput is not allowed in draw fns", crate::diag::cur_pos()));
            }
            if !r.dict_index.contains_key(d) {
                return Err(format!("line {}: mput of unknown dict '{}' (dict {} (N))", crate::diag::cur_pos(), d, d));
            }
            let kvt = expr_type(k, &env.locals, f, r)?;
            if !matches!(kvt, VT::Fixed | VT::Int) {
                return Err(format!("line {}: mput key must be int or fixed, got {:?}", crate::diag::cur_pos(), kvt));
            }
            let vvt = expr_type(v, &env.locals, f, r)?;
            if !matches!(vvt, VT::Fixed | VT::Int | VT::Bool | VT::Ang | VT::F32) {
                return Err(format!("line {}: mput value must be a scalar, got {:?}", crate::diag::cur_pos(), vvt));
            }
            Ok(())
        }
        // v21 DICTS: `mdel(D, k);` — remove. Gameplay-side only.
        Stmt::MapDel(d, k) => {
            if is_draw_fn(f) {
                return Err(format!("line {}: mdel is not allowed in draw fns", crate::diag::cur_pos()));
            }
            if !r.dict_index.contains_key(d) {
                return Err(format!("line {}: mdel of unknown dict '{}' (dict {} (N))", crate::diag::cur_pos(), d, d));
            }
            let kvt = expr_type(k, &env.locals, f, r)?;
            if !matches!(kvt, VT::Fixed | VT::Int) {
                return Err(format!("line {}: mdel key must be int or fixed, got {:?}", crate::diag::cur_pos(), kvt));
            }
            Ok(())
        }
        // v21 SORT: `psort(Pool, field);` — stable engine-side radix sort of
        // the pool's live rows by the field key. Gameplay-side only (it
        // reorders rows — draw iteration sees the new order next frame).
        Stmt::PSort(pool, field, _dir) => {
            if is_draw_fn(f) {
                return Err(format!("line {}: psort is not allowed in draw fns", crate::diag::cur_pos()));
            }
            let pi = *r.pool_index.get(pool)
                .ok_or_else(|| format!("line {}: psort of unknown pool '{}'", crate::diag::cur_pos(), pool))?;
            let key_vt = r.pools[pi].fields.iter().find(|x| &x.name == field)
                .ok_or_else(|| format!("line {}: pool '{}' has no field '{}' (psort key)", crate::diag::cur_pos(), pool, field))?;
            // v53: a private pool field is not a legal sort key from outside
            super::check_field_privacy(
                &crate::diag::cur_pos(), &r.pools[pi].name, &r.pools[pi].ns,
                field, key_vt.private, f)?;
            let key_vt = key_vt.vt;
            // v23.7 Gate 1: a vec4fixed key has no scalar order (four lane
            // planes) — the radix keys ONE cell. Loud gate; sort by a scalar
            // companion field instead.
            if key_vt == VT::Vec4Fixed {
                return Err(format!("line {}: psort key '{}' is vec4fixed — a four-lane value has no scalar sort order; sort by a scalar field", crate::diag::cur_pos(), field));
            }
            // v23.7 part 5: same rule for vec4u8 — the packed cell is ONE
            // cell wide, but its numeric order is byte-endian lane soup, not
            // a lane-wise order. Sort by a scalar field.
            if key_vt == VT::Vec4U8 {
                return Err(format!("line {}: psort key '{}' is vec4u8 — the packed lanes have no scalar sort order; sort by a scalar field", crate::diag::cur_pos(), field));
            }
            Ok(())
        }
        // v21 ARCADE: `draw_numz(v, digits, x, y, rgba);` — zero-padded
        // integer. DRAW-PASS ONLY (like every draw statement).
        Stmt::DrawNumZ(v, _digits, x, y, rgba) => {
            if !may_draw(f) {
                return Err(format!("line {}: draw_numz is a draw-pass statement (move it into draw() or a presentation helper — one only ever called from draw)", crate::diag::cur_pos()));
            }
            let vvt = expr_type(v, &env.locals, f, r)?;
            if !matches!(vvt, VT::Fixed | VT::Int) {
                return Err(format!("line {}: draw_numz value must be int or fixed, got {:?}", crate::diag::cur_pos(), vvt));
            }
            check_num_arg(x, env, f, r, "draw_numz x")?;
            check_num_arg(y, env, f, r, "draw_numz y")?;
            check_num_arg(rgba, env, f, r, "draw_numz rgba")?;
            Ok(())
        }
        // v22 QUEUES: `qpush(Q, val);` — FIFO ring append onto the queue
        // decl's hidden array. Gameplay-side only. Any global array is a
        // legal substrate (the transparent-memory doctrine): cells 0/1 are
        // head/tail, data = 2 + i % (cap - 2). Full drops the value.
        Stmt::QPush(q, v) => {
            if is_draw_fn(f) {
                return Err(format!("line {}: qpush is not allowed in draw fns", crate::diag::cur_pos()));
            }
            let ai = *r.arr_index.get(&(GLOBAL_ENT, q.clone()))
                .ok_or_else(|| format!("line {}: qpush of unknown queue '{}' (declare `queue {} (N)` at top level)", crate::diag::cur_pos(), q, q))?;
            if r.arrays[ai].cap < 3 {
                return Err(format!("line {}: qpush: queue '{}' has no data cells (cap {} < 3)", crate::diag::cur_pos(), q, r.arrays[ai].cap));
            }
            let vvt = expr_type(v, &env.locals, f, r)?;
            if !matches!(vvt, VT::Fixed | VT::Int | VT::Bool | VT::Ang | VT::F32) {
                return Err(format!("line {}: qpush value must be a scalar, got {:?}", crate::diag::cur_pos(), vvt));
            }
            Ok(())
        }
        // v22 STACKS: `spush(S, val);` — LIFO append. Same substrate.
        Stmt::SPush(s, v) => {
            if is_draw_fn(f) {
                return Err(format!("line {}: spush is not allowed in draw fns", crate::diag::cur_pos()));
            }
            let ai = *r.arr_index.get(&(GLOBAL_ENT, s.clone()))
                .ok_or_else(|| format!("line {}: spush of unknown stack '{}' (declare `stack {} (N)` at top level)", crate::diag::cur_pos(), s, s))?;
            if r.arrays[ai].cap < 3 {
                return Err(format!("line {}: spush: stack '{}' has no data cells (cap {} < 3)", crate::diag::cur_pos(), s, r.arrays[ai].cap));
            }
            let vvt = expr_type(v, &env.locals, f, r)?;
            if !matches!(vvt, VT::Fixed | VT::Int | VT::Bool | VT::Ang | VT::F32) {
                return Err(format!("line {}: spush value must be a scalar, got {:?}", crate::diag::cur_pos(), vvt));
            }
            Ok(())
        }
        // v22 ARRAYS: `afill(A, val);` — fill the whole array (Array.Fill /
        // memset). Gameplay-side only.
        Stmt::AFill(a, v) => {
            if is_draw_fn(f) {
                return Err(format!("line {}: afill is not allowed in draw fns", crate::diag::cur_pos()));
            }
            if !r.arr_index.contains_key(&(GLOBAL_ENT, a.clone())) {
                return Err(format!("line {}: afill of unknown global array '{}'", crate::diag::cur_pos(), a));
            }
            let vvt = expr_type(v, &env.locals, f, r)?;
            if !matches!(vvt, VT::Fixed | VT::Int | VT::Bool | VT::Ang | VT::F32) {
                return Err(format!("line {}: afill value must be a scalar, got {:?}", crate::diag::cur_pos(), vvt));
            }
            Ok(())
        }
        // v22 ARRAYS: `acopy(dst, src, n);` — copy the first n cells
        // (Array.Copy / memcpy, clamped to both capacities).
        Stmt::ACopy(d, s, n) => {
            if is_draw_fn(f) {
                return Err(format!("line {}: acopy is not allowed in draw fns", crate::diag::cur_pos()));
            }
            if !r.arr_index.contains_key(&(GLOBAL_ENT, d.clone())) {
                return Err(format!("line {}: acopy of unknown global array '{}'", crate::diag::cur_pos(), d));
            }
            if !r.arr_index.contains_key(&(GLOBAL_ENT, s.clone())) {
                return Err(format!("line {}: acopy of unknown global array '{}'", crate::diag::cur_pos(), s));
            }
            let nvt = expr_type(n, &env.locals, f, r)?;
            if !matches!(nvt, VT::Int) {
                return Err(format!("line {}: acopy count must be int, got {:?}", crate::diag::cur_pos(), nvt));
            }
            Ok(())
        }
        // v22 ARRAYS: `ashuffle(A, n);` — Fisher-Yates over the first n
        // cells, driven by the hashed LCG chain (snapshot/rewind state).
        Stmt::AShuf(a, n) => {
            if is_draw_fn(f) {
                return Err(format!("line {}: ashuffle is not allowed in draw fns", crate::diag::cur_pos()));
            }
            if !r.arr_index.contains_key(&(GLOBAL_ENT, a.clone())) {
                return Err(format!("line {}: ashuffle of unknown global array '{}'", crate::diag::cur_pos(), a));
            }
            let nvt = expr_type(n, &env.locals, f, r)?;
            if !matches!(nvt, VT::Int) {
                return Err(format!("line {}: ashuffle count must be int, got {:?}", crate::diag::cur_pos(), nvt));
            }
            Ok(())
        }
        Stmt::PoolPush(pool, inits) => {
            if is_draw_fn(f) {
                return Err(format!("line {}: push is not allowed in draw fns", crate::diag::cur_pos()));
            }
            let pi = *r.pool_index.get(pool)
                .ok_or_else(|| format!("line {}: push of unknown pool '{}'", crate::diag::cur_pos(), pool))?;
            let mut seen = std::collections::HashSet::new();
            for (fname, e) in inits {
                let pf = r.pools[pi].fields.iter().find(|x| &x.name == fname)
                    .ok_or_else(|| format!("line {}: pool {} has no field '{}'", crate::diag::cur_pos(), pool, fname))?;
                // v53: a private pool field is not pushable from outside
                super::check_field_privacy(
                    &crate::diag::cur_pos(), &r.pools[pi].name, &r.pools[pi].ns,
                    fname, pf.private, f)?;
                if !seen.insert(fname.clone()) {
                    return Err(format!("line {}: push initializes '{}' twice", crate::diag::cur_pos(), fname));
                }
                let vvt = expr_type(e, &env.locals, f, r)?;
                check_assign_compat(pf.vt, vvt, AssignOp::Set, &format!("push {}.{}", pool, fname), crate::diag::cur_pos())?;
            }
            Ok(())
        }
        // v20 POOLS: `remove(t);` — gen-checked swap-remove. Gameplay-side only.
        Stmt::PoolRemove(e) => {
            if is_draw_fn(f) {
                return Err(format!("line {}: remove is not allowed in draw fns", crate::diag::cur_pos()));
            }
            if let Expr::Ident(_) = e {
                let vt = expr_type(e, &env.locals, f, r)?;
                match vt {
                    VT::Pool(_) => Ok(()),
                    _ => Err(format!("line {}: remove needs a pool handle variable (from for (t: Pool)), got {:?}", crate::diag::cur_pos(), vt)),
                }
            } else {
                Err(format!("line {}: remove takes a pool handle variable", crate::diag::cur_pos()))
            }
        }
        Stmt::Sfx(a) => {
            r.domain_pos(r.sound, *a, "sound")?;
            Ok(())
        }
        Stmt::Music(a) => {
            r.domain_pos(r.music_atoms, *a, "music")?;
            Ok(())
        }
        Stmt::StopMusic => Ok(()),
        Stmt::Shake(_) => Ok(()), // range enforced by parser (literal 0..255)
        Stmt::Camera(x, y) => {
            // v7: presentation-only — allowed in draw fns (like Unity moving
            // the camera in any pass); the write is clamped to the world.
            check_num_arg(x, env, f, r, "camera x")?;
            check_num_arg(y, env, f, r, "camera y")?;
            Ok(())
        }
        Stmt::Cam3(x, y, z, yaw, pitch) => {
            // v11 3D camera: gameplay-aimable presentation. x/y/z fixed|int,
            // yaw/pitch ang|int-literal (same rule as draw rot).
            check_num_arg(x, env, f, r, "cam3 x")?;
            check_num_arg(y, env, f, r, "cam3 y")?;
            check_num_arg(z, env, f, r, "cam3 z")?;
            for (e, what) in [(yaw, "cam3 yaw"), (pitch, "cam3 pitch")] {
                let vt = expr_type(e, &env.locals, f, r)?;
                match vt {
                    VT::Ang => {}
                    VT::Int => {
                        if !matches!(e, Expr::IntLit(_)) {
                            return Err(format!("line {}: {} must be ang-typed (or an int literal); use ang()", crate::diag::cur_pos(), what));
                        }
                    }
                    _ => return Err(format!("line {}: {} must be ang", crate::diag::cur_pos(), what)),
                }
            }
            Ok(())
        }
        Stmt::Draw3d { arr, n, x, y, z, yaw, rgba } => {
            // v11 3D mesh pass: DRAW-PASS ONLY (it emits into the per-frame
            // vertex stream — from update fns the verts would be reset away).
            if !may_draw(f) {
                return Err(format!("line {}: draw3d is a draw-pass statement (move it into draw() or a presentation helper)", crate::diag::cur_pos()));
            }
            let id = r.arr_index.get(&(GLOBAL_ENT, arr.clone())).copied()
                .ok_or_else(|| format!("line {}: draw3d mesh '{}' is not a global array (meshes are shared geometry)", crate::diag::cur_pos(), arr))?;
            let nvt = expr_type(n, &env.locals, f, r)?;
            if nvt != VT::Int {
                return Err(format!("line {}: draw3d vertex count must be int, got {:?}", crate::diag::cur_pos(), nvt));
            }
            if let Expr::IntLit(v) = n {
                if v > &768 {
                    return Err(format!("line {}: draw3d vertex count {} exceeds the per-call budget 768 (256 triangles)", crate::diag::cur_pos(), v));
                }
                if (*v as u64) * 3 > r.arrays[id].cap as u64 {
                    return Err(format!("line {}: draw3d needs {} x 3 cells but array '{}' holds only {}", crate::diag::cur_pos(), v, arr, r.arrays[id].cap));
                }
            }
            check_num_arg(x, env, f, r, "draw3d x")?;
            check_num_arg(y, env, f, r, "draw3d y")?;
            check_num_arg(z, env, f, r, "draw3d z")?;
            let rvt = expr_type(yaw, &env.locals, f, r)?;
            match rvt {
                VT::Ang => {}
                VT::Int => {
                    if !matches!(yaw, Expr::IntLit(_)) {
                        return Err(format!("line {}: draw3d yaw must be ang-typed (or an int literal); use ang()", crate::diag::cur_pos()));
                    }
                }
                _ => return Err(format!("line {}: draw3d yaw must be ang", crate::diag::cur_pos())),
            }
            let cvt = expr_type(rgba, &env.locals, f, r)?;
            // v34: Fixed colors pass the raw 32-bit word through (the
            // runtime reads the bits as 0xRRGGBBAA). Int stays the
            // documented form; Fixed now accepted so runtime-computed
            // colors (shade/fog chains in fixed cells) survive.
            if cvt != VT::Int && cvt != VT::Fixed {
                return Err(format!("line {}: draw3d color must be int-typed (0xRRGGBBAA; alpha 0 = wireframe)", crate::diag::cur_pos()));
            }
            Ok(())
        }
        Stmt::DrawQ { kind: _, arch, x, y, z, r: rad, tok, rgba, obox, emitter } => {
            // v78 OPT_RENDER STAGED-B: the analytic-plane feed. Draw-pass
            // only (rows die with the frame), and the #arch atom must name
            // a slot the cart's ::render block declared — codegen only
            // re-resolves the slot index; this arm is the authority.
            if !may_draw(f) {
                return Err(format!("line {}: drawq is a draw-pass statement (move it into draw() or a presentation helper)", crate::diag::cur_pos()));
            }
            if let Some(em) = emitter {
                for (e, what) in [
                    (&em.x, "emitter x"), (&em.y, "emitter y"),
                    (&em.dir, "emitter dir"), (&em.spread, "emitter spread"),
                    (&em.speed, "emitter speed"), (&em.rate, "emitter rate"),
                    (&em.life, "emitter life"), (&em.size0, "emitter size0"),
                    (&em.size1, "emitter size1"), (&em.grav, "emitter grav"),
                ] {
                    check_num_arg(e, env, f, r, what)?;
                }
                for (e, what) in [(&em.col0, "emitter col0"), (&em.col1, "emitter col1")] {
                    let vt = expr_type(e, &env.locals, f, r)?;
                    if vt != VT::Int {
                        return Err(format!("line {}: {} must be int-typed (0xRRGGBBAA)", crate::diag::cur_pos(), what));
                    }
                }
                let mvt = expr_type(&em.max, &env.locals, f, r)?;
                if mvt != VT::Int {
                    return Err(format!("line {}: emitter max must be int-typed (1..512)", crate::diag::cur_pos()));
                }
                return Ok(());
            }
            let aname = r.atom_names.get(*arch as usize).cloned()
                .unwrap_or_else(|| format!("#{}", arch));
            if !r.drawq_slots.iter().any(|(n, _)| *n == aname) {
                return Err(format!("line {}: drawq(#{}) — no ::render slot named '{}' (declare the archetype prim in ::render, or drop the call)", crate::diag::cur_pos(), aname, aname));
            }
            check_num_arg(x, env, f, r, "drawq x")?;
            check_num_arg(y, env, f, r, "drawq y")?;
            check_num_arg(z, env, f, r, "drawq z")?;
            if let Some(o) = obox {
                // Slice 3b: oriented box (fixed half extents + ang Euler XYZ)
                for (e, what) in [(&o.hx, "drawq hx"), (&o.hy, "drawq hy"), (&o.hz, "drawq hz")] {
                    check_num_arg(e, env, f, r, what)?;
                }
                for (e, what) in [(&o.rx, "drawq rx"), (&o.ry, "drawq ry"), (&o.rz, "drawq rz")] {
                    let vt = expr_type(e, &env.locals, f, r)?;
                    match vt {
                        VT::Ang => {}
                        VT::Int => {
                            if !matches!(e, Expr::IntLit(_)) {
                                return Err(format!("line {}: {} must be ang-typed (or an int literal); use ang()", crate::diag::cur_pos(), what));
                            }
                        }
                        _ => return Err(format!("line {}: {} must be ang", crate::diag::cur_pos(), what)),
                    }
                }
            } else {
                check_num_arg(rad, env, f, r, "drawq r")?;
                check_num_arg(tok, env, f, r, "drawq tok")?;
                if let Expr::FixLit(v) = tok {
                    // Q8.8 half-length: the row's u16 payload clamps at 65535 —
                    // a half-length beyond that is a silent visual bug, so
                    // refuse it at the source (capsule semantics only; the
                    // other kinds ignore the payload).
                    if *v > 65_535 {
                        return Err(format!("line {}: drawq tok {} exceeds the u16 payload (Q8.8 caps the capsule half-length at 255.99)", crate::diag::cur_pos(), v));
                    }
                }
            }
            let cvt = expr_type(rgba, &env.locals, f, r)?;
            if cvt != VT::Int {
                return Err(format!("line {}: drawq color must be int-typed (0xRRGGBBAA; alpha 0 = glow-only row)", crate::diag::cur_pos()));
            }
            Ok(())
        }
        Stmt::Draw3DI { verts, nv, idx, ni, x, y, z, yaw, rgba } => {
            // v12 indexed mesh pass — draw-pass only, same budget family as
            // draw3d: nv unique verts (3 cells each), ni indices (3 per tri).
            if !may_draw(f) {
                return Err(format!("line {}: draw3di is a draw-pass statement (move it into draw() or a presentation helper)", crate::diag::cur_pos()));
            }
            let vid = r.arr_index.get(&(GLOBAL_ENT, verts.clone())).copied()
                .ok_or_else(|| format!("line {}: draw3di vertex buffer '{}' is not a global array", crate::diag::cur_pos(), verts))?;
            let iid = r.arr_index.get(&(GLOBAL_ENT, idx.clone())).copied()
                .ok_or_else(|| format!("line {}: draw3di index buffer '{}' is not a global array", crate::diag::cur_pos(), idx))?;
            if iid == vid {
                return Err(format!("line {}: draw3di vertex and index buffers must be different arrays", crate::diag::cur_pos()));
            }
            // v32.1 element-type contract (the vacuous-cart lesson): the
            // engine reads the index plane as raw i32 cells. A `fixed`
            // element stores 2 as 512 (Q24.8), so every index lands past
            // nv and every tri drops SILENTLY — reject at compile time.
            // Narrow int cells (u8/u16) store masked (300 -> 44 in u8):
            // legal, but a literal nv beyond the width's range is caught.
            if r.arrays[vid].elem_ty != Ty::Fixed {
                return Err(format!("line {}: draw3di vertex buffer '{}' must be a fixed array (Q24.8 cells), element type is {:?}", crate::diag::cur_pos(), verts, r.arrays[vid].elem_ty));
            }
            if !matches!(r.arrays[iid].elem_ty, Ty::UInt(_) | Ty::SInt(_)) {
                return Err(format!("line {}: draw3di index buffer '{}' must be an int-cell array (arr u8/u16/u32/s...) — a FIXED array stores 2 as 512 and every index lands past nv, dropping all tris silently (the v32.1 vacuous-cart lesson)", crate::diag::cur_pos(), idx));
            }
            let nvt = expr_type(nv, &env.locals, f, r)?;
            if nvt != VT::Int {
                return Err(format!("line {}: draw3di vertex count must be int, got {:?}", crate::diag::cur_pos(), nvt));
            }
            let nit = expr_type(ni, &env.locals, f, r)?;
            if nit != VT::Int {
                return Err(format!("line {}: draw3di index count must be int, got {:?}", crate::diag::cur_pos(), nit));
            }
            if let Expr::IntLit(v) = nv {
                if v > &768 {
                    return Err(format!("line {}: draw3di vertex count {} exceeds the per-call budget 768", crate::diag::cur_pos(), v));
                }
                if (*v as u64) * 3 > r.arrays[vid].cap as u64 {
                    return Err(format!("line {}: draw3di needs {} x 3 vertex cells but array '{}' holds only {}", crate::diag::cur_pos(), v, verts, r.arrays[vid].cap));
                }
            }
            if let Expr::IntLit(v) = ni {
                if v % 3 != 0 {
                    return Err(format!("line {}: draw3di index count {} must be a multiple of 3 (one tri = 3 indices)", crate::diag::cur_pos(), v));
                }
                if v > &768 {
                    return Err(format!("line {}: draw3di index count {} exceeds the per-call budget 768 (256 triangles)", crate::diag::cur_pos(), v));
                }
                if (*v as u64) > r.arrays[iid].cap as u64 {
                    return Err(format!("line {}: draw3di needs {} index cells but array '{}' holds only {}", crate::diag::cur_pos(), v, idx, r.arrays[iid].cap));
                }
            }
            check_idx_width(r, iid, nv, idx, "draw3di")?;
            check_num_arg(x, env, f, r, "draw3di x")?;
            check_num_arg(y, env, f, r, "draw3di y")?;
            check_num_arg(z, env, f, r, "draw3di z")?;
            let rvt = expr_type(yaw, &env.locals, f, r)?;
            match rvt {
                VT::Ang => {}
                VT::Int => {
                    if !matches!(yaw, Expr::IntLit(_)) {
                        return Err(format!("line {}: draw3di yaw must be ang-typed (or an int literal); use ang()", crate::diag::cur_pos()));
                    }
                }
                _ => return Err(format!("line {}: draw3di yaw must be ang", crate::diag::cur_pos())),
            }
            let cvt = expr_type(rgba, &env.locals, f, r)?;
            if cvt != VT::Int {
                return Err(format!("line {}: draw3di color must be int-typed (0xRRGGBBAA; alpha 0 = wireframe)", crate::diag::cur_pos()));
            }
            Ok(())
        }
        Stmt::Draw3DIT { verts, uvs, nv, idx, ni, x, y, z, yaw, tex, rgba } => {
            // v32 TEXTURED indexed mesh pass — draw3di's whole rule set,
            // plus the UV plane (2 int cells per vertex, 0..65535
            // sprite-local normalized) and the texture id (int, sprite
            // domain — validated at draw time like every engine bound).
            if !may_draw(f) {
                return Err(format!("line {}: draw3dit is a draw-pass statement (move it into draw() or a presentation helper)", crate::diag::cur_pos()));
            }
            let vid = r.arr_index.get(&(GLOBAL_ENT, verts.clone())).copied()
                .ok_or_else(|| format!("line {}: draw3dit vertex buffer '{}' is not a global array", crate::diag::cur_pos(), verts))?;
            let uid = r.arr_index.get(&(GLOBAL_ENT, uvs.clone())).copied()
                .ok_or_else(|| format!("line {}: draw3dit uv buffer '{}' is not a global array", crate::diag::cur_pos(), uvs))?;
            let iid = r.arr_index.get(&(GLOBAL_ENT, idx.clone())).copied()
                .ok_or_else(|| format!("line {}: draw3dit index buffer '{}' is not a global array", crate::diag::cur_pos(), idx))?;
            if iid == vid {
                return Err(format!("line {}: draw3dit vertex and index buffers must be different arrays", crate::diag::cur_pos()));
            }
            if uid == vid || uid == iid {
                return Err(format!("line {}: draw3dit uv buffer must be different from the vertex and index buffers", crate::diag::cur_pos()));
            }
            // v32.1 element-type contract — see the draw3di rule. The uv
            // plane is raw i32 cells masked to u16 (0..65535) and the index
            // plane is raw i32 vertex indices; both must be int-cell
            // arrays, the vertex buffer fixed (Q24.8).
            if r.arrays[vid].elem_ty != Ty::Fixed {
                return Err(format!("line {}: draw3dit vertex buffer '{}' must be a fixed array (Q24.8 cells), element type is {:?}", crate::diag::cur_pos(), verts, r.arrays[vid].elem_ty));
            }
            if !matches!(r.arrays[uid].elem_ty, Ty::UInt(_) | Ty::SInt(_)) {
                return Err(format!("line {}: draw3dit uv buffer '{}' must be an int-cell array (arr u16/u32/s...) — a FIXED array stores 65535 scaled to Q24.8 and the masked u16 UVs are garbage", crate::diag::cur_pos(), uvs));
            }
            if !matches!(r.arrays[iid].elem_ty, Ty::UInt(_) | Ty::SInt(_)) {
                return Err(format!("line {}: draw3dit index buffer '{}' must be an int-cell array (arr u8/u16/u32/s...) — a FIXED array stores 2 as 512 and every index lands past nv, dropping all tris silently (the v32.1 vacuous-cart lesson)", crate::diag::cur_pos(), idx));
            }
            let nvt = expr_type(nv, &env.locals, f, r)?;
            if nvt != VT::Int {
                return Err(format!("line {}: draw3dit vertex count must be int, got {:?}", crate::diag::cur_pos(), nvt));
            }
            let nit = expr_type(ni, &env.locals, f, r)?;
            if nit != VT::Int {
                return Err(format!("line {}: draw3dit index count must be int, got {:?}", crate::diag::cur_pos(), nit));
            }
            if let Expr::IntLit(v) = nv {
                if v > &768 {
                    return Err(format!("line {}: draw3dit vertex count {} exceeds the per-call budget 768", crate::diag::cur_pos(), v));
                }
                if (*v as u64) * 3 > r.arrays[vid].cap as u64 {
                    return Err(format!("line {}: draw3dit needs {} x 3 vertex cells but array '{}' holds only {}", crate::diag::cur_pos(), v, verts, r.arrays[vid].cap));
                }
                if (*v as u64) * 2 > r.arrays[uid].cap as u64 {
                    return Err(format!("line {}: draw3dit needs {} x 2 uv cells but array '{}' holds only {}", crate::diag::cur_pos(), v, uvs, r.arrays[uid].cap));
                }
            }
            if let Expr::IntLit(v) = ni {
                if v % 3 != 0 {
                    return Err(format!("line {}: draw3dit index count {} must be a multiple of 3 (one tri = 3 indices)", crate::diag::cur_pos(), v));
                }
                if v > &768 {
                    return Err(format!("line {}: draw3dit index count {} exceeds the per-call budget 768 (256 triangles)", crate::diag::cur_pos(), v));
                }
                if (*v as u64) > r.arrays[iid].cap as u64 {
                    return Err(format!("line {}: draw3dit needs {} index cells but array '{}' holds only {}", crate::diag::cur_pos(), v, idx, r.arrays[iid].cap));
                }
            }
            check_idx_width(r, iid, nv, idx, "draw3dit")?;
            check_num_arg(x, env, f, r, "draw3dit x")?;
            check_num_arg(y, env, f, r, "draw3dit y")?;
            check_num_arg(z, env, f, r, "draw3dit z")?;
            let rvt = expr_type(yaw, &env.locals, f, r)?;
            match rvt {
                VT::Ang => {}
                VT::Int => {
                    if !matches!(yaw, Expr::IntLit(_)) {
                        return Err(format!("line {}: draw3dit yaw must be ang-typed (or an int literal); use ang()", crate::diag::cur_pos()));
                    }
                }
                _ => return Err(format!("line {}: draw3dit yaw must be ang", crate::diag::cur_pos())),
            }
            let tt = expr_type(tex, &env.locals, f, r)?;
            if tt != VT::Int {
                return Err(format!("line {}: draw3dit texture id must be int-typed (the sprite-domain atlas rect)", crate::diag::cur_pos()));
            }
            let cvt = expr_type(rgba, &env.locals, f, r)?;
            if cvt != VT::Int {
                return Err(format!("line {}: draw3dit color must be int-typed (0xRRGGBBAA; alpha 0 = wireframe)", crate::diag::cur_pos()));
            }
            Ok(())
        }
        Stmt::QuatAA { q, off, ax, ay, az, ang } => {
            // state mutation: gameplay-side only (draw fns are presentation)
            if is_draw_fn(f) {
                return Err(format!("line {}: quat_aa is not allowed in draw fns (it writes rig state)", crate::diag::cur_pos()));
            }
            let id = r.arr_index.get(&(GLOBAL_ENT, q.clone())).copied()
                .ok_or_else(|| format!("line {}: quat_aa target '{}' is not a global array (quats live in shared rig storage)", crate::diag::cur_pos(), q))?;
            check_arr_off(off, id, 4, "quat_aa", q, env, f, r)?;
            check_num_arg(ax, env, f, r, "quat_aa ax")?;
            check_num_arg(ay, env, f, r, "quat_aa ay")?;
            check_num_arg(az, env, f, r, "quat_aa az")?;
            let avt = expr_type(ang, &env.locals, f, r)?;
            match avt {
                VT::Ang => {}
                VT::Int => {
                    if !matches!(ang, Expr::IntLit(_)) {
                        return Err(format!("line {}: quat_aa angle must be ang-typed (or an int literal); use ang()", crate::diag::cur_pos()));
                    }
                }
                _ => return Err(format!("line {}: quat_aa angle must be ang", crate::diag::cur_pos())),
            }
            Ok(())
        }
        Stmt::QMul { d, doff, a, aoff, b, boff } => {
            if is_draw_fn(f) {
                return Err(format!("line {}: qmul is not allowed in draw fns (it writes rig state)", crate::diag::cur_pos()));
            }
            check_quat_operands(d, doff, a, aoff, b, boff, "qmul", env, f, r)?;
            Ok(())
        }
        Stmt::RotorMul { d, doff, a, aoff, b, boff } => {
            if is_draw_fn(f) {
                return Err(format!("line {}: rotor_mul is not allowed in draw fns (it writes rig state)", crate::diag::cur_pos()));
            }
            check_quat_operands(d, doff, a, aoff, b, boff, "rotor_mul", env, f, r)?;
            Ok(())
        }
        Stmt::RotorPt { d, doff, q, qoff, x, y, z } => {
            check_rotor_apply(d, doff, q, qoff, x, y, z, "rotor_pt", env, f, r)
        }
        Stmt::RotorNrm { d, doff, q, qoff, x, y, z } => {
            check_rotor_apply(d, doff, q, qoff, x, y, z, "rotor_nrm", env, f, r)
        }
        Stmt::AudioReset => Ok(()),
        Stmt::AudioListener(args) => {
            if args.len() != 9 {
                return Err(format!("line {}: audio_listener(px, py, pz, fx, fy, fz, rx, ry, rz) takes nine args", crate::diag::cur_pos()));
            }
            for (i, a) in args.iter().enumerate() {
                let vt = expr_type(a, &env.locals, f, r)?;
                if !matches!(vt, VT::Fixed | VT::Int) {
                    return Err(format!("line {}: audio_listener arg {} must be fixed or int, got {:?}", crate::diag::cur_pos(), i + 1, vt));
                }
            }
            Ok(())
        }
        Stmt::LightRadius(v) | Stmt::ShadowPcss(v) | Stmt::ShadowCasters(v) => {
            let vt = expr_type(v, &env.locals, f, r)?;
            if !matches!(vt, VT::Fixed | VT::Int) {
                return Err(format!("line {}: light_radius/shadow_pcss/shadow_casters must be fixed or int, got {:?}", crate::diag::cur_pos(), vt));
            }
            Ok(())
        }
        Stmt::AudioLoad { id, src, off, len, rate } => {
            check_num_arg(id, env, f, r, "audio_load id")?;
            if !r.arr_index.contains_key(&(GLOBAL_ENT, src.clone())) {
                return Err(format!("line {}: audio_load source '{}' is not a global array", crate::diag::cur_pos(), src));
            }
            check_num_arg(off, env, f, r, "audio_load offset")?;
            check_num_arg(len, env, f, r, "audio_load length")?;
            check_num_arg(rate, env, f, r, "audio_load rate")?;
            Ok(())
        }
        Stmt::AudioStop(v) => {
            check_num_arg(v, env, f, r, "audio_stop voice")?;
            Ok(())
        }
        Stmt::AudioGain(v, g) => {
            check_num_arg(v, env, f, r, "audio_gain voice")?;
            check_num_arg(g, env, f, r, "audio_gain gain")?;
            Ok(())
        }
        Stmt::AudioMix(n) => {
            check_num_arg(n, env, f, r, "audio_mix frames")?;
            Ok(())
        }
        Stmt::StrSet(id, src) | Stmt::StrAppend(id, src) => {
            check_num_arg(id, env, f, r, "str id")?;
            match src {
                StrSource::Text(a) => {
                    if !r.texts.iter().any(|(ta, _)| ta == a) {
                        return Err(format!("line {}: #{} is not a text atom", crate::diag::cur_pos(), r.aname(*a)));
                    }
                }
                StrSource::Arr(arr, off, len) => {
                    if !r.arr_index.contains_key(&(GLOBAL_ENT, arr.clone())) {
                        return Err(format!("line {}: str source '{}' is not a global array", crate::diag::cur_pos(), arr));
                    }
                    check_num_arg(off, env, f, r, "str source offset")?;
                    check_num_arg(len, env, f, r, "str source length")?;
                }
            }
            Ok(())
        }
        Stmt::StrClear(id) => {
            check_num_arg(id, env, f, r, "str id")?;
            Ok(())
        }
        Stmt::StrInt(id, v, slot, width) => {
            check_num_arg(id, env, f, r, "str id")?;
            check_num_arg(v, env, f, r, "str_int value")?;
            check_num_arg(slot, env, f, r, "str_int slot")?;
            check_num_arg(width, env, f, r, "str_int width")?;
            Ok(())
        }
        Stmt::PhysReset => Ok(()),
        Stmt::PhysAddBox { cx, cy, cz, hx, hy, hz, q, qoff } => {
            for (e, w) in [(cx, "cx"), (cy, "cy"), (cz, "cz"), (hx, "hx"), (hy, "hy"), (hz, "hz")] {
                check_phys_f32(e, env, f, r, &format!("phys_add_box {}", w))?;
            }
            let qid = r.arr_index.get(&(GLOBAL_ENT, q.clone())).copied()
                .ok_or_else(|| format!("line {}: phys_add_box rotor '{}' is not a global array", crate::diag::cur_pos(), q))?;
            check_arr_off(qoff, qid, 4, "phys_add_box rotor", q, env, f, r)?;
            Ok(())
        }
        Stmt::PhysAddSphere { cx, cy, cz, r: rad } => {
            for (e, w) in [(cx, "cx"), (cy, "cy"), (cz, "cz"), (rad, "r")] {
                check_phys_f32(e, env, f, &r, &format!("phys_add_sphere {}", w))?;
            }
            Ok(())
        }
        Stmt::PhysAddCapsule { ax, ay, az, bx, by, bz, r: rad } => {
            for (e, w) in [(ax, "ax"), (ay, "ay"), (az, "az"), (bx, "bx"), (by, "by"), (bz, "bz"), (rad, "r")] {
                check_phys_f32(e, env, f, &r, &format!("phys_add_capsule {}", w))?;
            }
            Ok(())
        }
        Stmt::PhysHit { out, off, index } => {
            let oid = r.arr_index.get(&(GLOBAL_ENT, out.clone())).copied()
                .ok_or_else(|| format!("line {}: phys_hit output '{}' is not a global array", crate::diag::cur_pos(), out))?;
            check_arr_off(off, oid, 7, "phys_hit output", out, env, f, r)?;
            check_phys_int(index, env, f, r, "phys_hit index")?;
            Ok(())
        }
        Stmt::PhysRayHit { out, off } => {
            let oid = r.arr_index.get(&(GLOBAL_ENT, out.clone())).copied()
                .ok_or_else(|| format!("line {}: phys_ray_hit output '{}' is not a global array", crate::diag::cur_pos(), out))?;
            check_arr_off(off, oid, 7, "phys_ray_hit output", out, env, f, r)?;
            Ok(())
        }
        Stmt::PhysGravity { x, y, z } => {
            for (e, w) in [(x, "x"), (y, "y"), (z, "z")] {
                check_phys_f32(e, env, f, r, &format!("phys_gravity {}", w))?;
            }
            Ok(())
        }
        Stmt::PhysSetBodyVel { id, vx, vy, vz } => {
            check_phys_int(id, env, f, r, "phys_set_body_vel id")?;
            for (e, w) in [(vx, "vx"), (vy, "vy"), (vz, "vz")] {
                check_phys_f32(e, env, f, r, &format!("phys_set_body_vel {}", w))?;
            }
            Ok(())
        }
        Stmt::PhysGetBodyPos { id, out, off } | Stmt::PhysGetBodyVel { id, out, off } => {
            let what = if matches!(s, Stmt::PhysGetBodyPos { .. }) { "phys_get_body_pos" } else { "phys_get_body_vel" };
            check_phys_int(id, env, f, r, &format!("{} id", what))?;
            let oid = r.arr_index.get(&(GLOBAL_ENT, out.clone())).copied()
                .ok_or_else(|| format!("line {}: {} output '{}' is not a global array", crate::diag::cur_pos(), what, out))?;
            check_arr_off(off, oid, 3, &format!("{} output", what), out, env, f, r)?;
            Ok(())
        }
        Stmt::PhysSetBodyAngVel { id, wx, wy, wz } => {
            check_phys_int(id, env, f, r, "set_ang_vel id")?;
            for (e, w) in [(wx, "wx"), (wy, "wy"), (wz, "wz")] {
                check_phys_f32(e, env, f, r, &format!("set_ang_vel {}", w))?;
            }
            Ok(())
        }
        Stmt::PhysGetBodyAngVel { id, out, off } | Stmt::PhysGetBodyRot { id, out, off } => {
            let rot = matches!(s, Stmt::PhysGetBodyRot { .. });
            let what = if rot { "get_rot" } else { "get_ang_vel" };
            check_phys_int(id, env, f, r, &format!("{} id", what))?;
            let oid = r.arr_index.get(&(GLOBAL_ENT, out.clone())).copied()
                .ok_or_else(|| format!("line {}: {} output '{}' is not a global array", crate::diag::cur_pos(), what, out))?;
            check_arr_off(off, oid, if rot { 4 } else { 3 }, &format!("{} output", what), out, env, f, r)?;
            Ok(())
        }
        Stmt::PhysApplyImpulse { id, ix, iy, iz, px, py, pz } => {
            check_phys_int(id, env, f, r, "apply_impulse id")?;
            for (e, w) in [(ix, "ix"), (iy, "iy"), (iz, "iz"), (px, "px"), (py, "py"), (pz, "pz")] {
                check_phys_f32(e, env, f, r, &format!("apply_impulse {}", w))?;
            }
            Ok(())
        }
        Stmt::PhysApplyTorqueImpulse { id, tx, ty, tz } => {
            check_phys_int(id, env, f, r, "apply_torque_impulse id")?;
            for (e, w) in [(tx, "tx"), (ty, "ty"), (tz, "tz")] {
                check_phys_f32(e, env, f, r, &format!("apply_torque_impulse {}", w))?;
            }
            Ok(())
        }
        Stmt::PhysSetSolver { iterations, slop, threshold } => {
            let it = expr_type(iterations, &env.locals, f, r)?;
            if !matches!(it, VT::Int | VT::F32 | VT::Fixed) {
                return Err(format!("line {}: set_solver iterations must be numeric, got {:?}", crate::diag::cur_pos(), it));
            }
            check_phys_f32(slop, env, f, r, "set_solver slop")?;
            check_phys_f32(threshold, env, f, r, "set_solver restitution_threshold")?;
            Ok(())
        }
        Stmt::TexSet { tile, src, off, w, h } => {
            check_phys_int(tile, env, f, r, "tex_set tile")?;
            let sid = r.arr_index.get(&(GLOBAL_ENT, src.clone())).copied()
                .ok_or_else(|| format!("line {}: tex_set source '{}' is not a global array", crate::diag::cur_pos(), src))?;
            check_arr_off(off, sid, 1, "tex_set source", src, env, f, r)?;
            check_phys_int(w, env, f, r, "tex_set width")?;
            check_phys_int(h, env, f, r, "tex_set height")?;
            Ok(())
        }
        Stmt::MeshTile { verts, tile, repeat, filter } => {
            let vid = r.arr_index.get(&(GLOBAL_ENT, verts.clone())).copied()
                .ok_or_else(|| format!("line {}: mesh_tile vertex buffer '{}' is not a global array", crate::diag::cur_pos(), verts))?;
            if r.arrays[vid].elem_ty != Ty::Fixed {
                return Err(format!("line {}: mesh_tile vertex buffer '{}' must be arr fixed", crate::diag::cur_pos(), verts));
            }
            check_phys_int(tile, env, f, r, "mesh_tile tile")?;
            check_phys_int(repeat, env, f, r, "mesh_tile repeat")?;
            if let Some(fe) = filter {
                check_phys_int(fe, env, f, r, "mesh_tile filter")?;
            }
            Ok(())
        }
        Stmt::M4QT { m, moff, q, qoff, tx, ty, tz } => {
            if is_draw_fn(f) {
                return Err(format!("line {}: m4qt is not allowed in draw fns (it writes rig state)", crate::diag::cur_pos()));
            }
            let mid = r.arr_index.get(&(GLOBAL_ENT, m.clone())).copied()
                .ok_or_else(|| format!("line {}: m4qt target '{}' is not a global array (matrices live in shared rig storage)", crate::diag::cur_pos(), m))?;
            let qid = r.arr_index.get(&(GLOBAL_ENT, q.clone())).copied()
                .ok_or_else(|| format!("line {}: m4qt quat '{}' is not a global array", crate::diag::cur_pos(), q))?;
            check_arr_off(moff, mid, 16, "m4qt mat", m, env, f, r)?;
            check_arr_off(qoff, qid, 4, "m4qt quat", q, env, f, r)?;
            check_num_arg(tx, env, f, r, "m4qt tx")?;
            check_num_arg(ty, env, f, r, "m4qt ty")?;
            check_num_arg(tz, env, f, r, "m4qt tz")?;
            Ok(())
        }
        Stmt::M4Mul { d, doff, a, aoff, b, boff } => {
            if is_draw_fn(f) {
                return Err(format!("line {}: m4mul is not allowed in draw fns (it writes rig state)", crate::diag::cur_pos()));
            }
            check_mat_operands(d, doff, a, aoff, b, boff, "m4mul", env, f, r)?;
            Ok(())
        }
        Stmt::SkinV { v, voff, m, moff, x, y, z } => {
            if is_draw_fn(f) {
                return Err(format!("line {}: skinv is not allowed in draw fns (it writes rig state)", crate::diag::cur_pos()));
            }
            let vid = r.arr_index.get(&(GLOBAL_ENT, v.clone())).copied()
                .ok_or_else(|| format!("line {}: skinv vertex buffer '{}' is not a global array", crate::diag::cur_pos(), v))?;
            let mid = r.arr_index.get(&(GLOBAL_ENT, m.clone())).copied()
                .ok_or_else(|| format!("line {}: skinv matrix '{}' is not a global array", crate::diag::cur_pos(), m))?;
            check_arr_off(voff, vid, 3, "skinv verts", v, env, f, r)?;
            check_arr_off(moff, mid, 16, "skinv mat", m, env, f, r)?;
            check_num_arg(x, env, f, r, "skinv x")?;
            check_num_arg(y, env, f, r, "skinv y")?;
            check_num_arg(z, env, f, r, "skinv z")?;
            Ok(())
        }
        Stmt::MusicVol(_) => Ok(()), // range enforced by parser (literal 0..16)
        Stmt::Save(ix, v) => {
            // v7: persistence is gameplay state, not presentation.
            if is_draw_fn(f) {
                return Err(format!("line {}: save is not allowed in draw fns", crate::diag::cur_pos()));
            }
            let ivt = expr_type(ix, &env.locals, f, r)?;
            if ivt != VT::Int {
                return Err(format!("line {}: save slot index must be int, got {:?}", crate::diag::cur_pos(), ivt));
            }
            let vvt = expr_type(v, &env.locals, f, r)?;
            if !matches!(vvt, VT::Int | VT::Fixed | VT::F32) {
                return Err(format!("line {}: save value must be int, fixed or f32, got {:?}", crate::diag::cur_pos(), vvt));
            }
            Ok(())
        }
        Stmt::Goto(a) => {
            if is_draw_fn(f) {
                return Err(format!("line {}: goto is not allowed in draw fns", crate::diag::cur_pos()));
            }
            r.domain_pos(r.scene_atom_ids, *a, "scene")?;
            Ok(())
        }
        Stmt::Draw(spr, x, y, rot, scale, rgba) => {
            // v23.13: draw/draw_text/draw_num were NEVER gated (a latent
            // footgun — verts emitted from update() are stream-reset away
            // before the draw pass, so the draws silently vanished). They
            // now carry the same draw-pass gate as draw_numz/draw3d, WITH
            // the presentation-helper escape hatch that makes shared HUD
            // code legal. Existing carts that kept the rules compile
            // unchanged (proven by the golden corpus).
            if !may_draw(f) {
                return Err(format!("line {}: draw is a draw-pass statement (move it into draw() or a presentation helper — one only ever called from draw)", crate::diag::cur_pos()));
            }
            if !r.sprites.iter().any(|s| s.atom == *spr) {
                return Err(format!("line {}: #{} is not a sprite", crate::diag::cur_pos(), r.aname(*spr)));
            }
            check_num_arg(x, env, f, r, "draw x")?;
            check_num_arg(y, env, f, r, "draw y")?;
            // rot: ang expr or int literal
            let rvt = expr_type(rot, &env.locals, f, r)?;
            match rvt {
                VT::Ang => {}
                VT::Int => {
                    if !matches!(rot, Expr::IntLit(_)) {
                        return Err(format!("line {}: draw rot must be ang-typed (or an int literal); use ang()", crate::diag::cur_pos()));
                    }
                }
                _ => return Err(format!("line {}: draw rot must be ang", crate::diag::cur_pos())),
            }
            check_num_arg(scale, env, f, r, "draw scale")?;
            let cvt = expr_type(rgba, &env.locals, f, r)?;
            // v10: rgba may be any int-typed expression (particles compute
            // per-particle alpha from ttl). Int literals remain the idiomatic
            // form; previously-rejected programs are the only delta, so
            // existing games keep byte-identical output.
            if cvt != VT::Int {
                return Err(format!("line {}: draw color must be int-typed (0xRRGGBBAA literal or expression)", crate::diag::cur_pos()));
            }
            Ok(())
        }
        Stmt::DrawText(a, x, y, rgba) => {
            if !may_draw(f) {
                return Err(format!("line {}: draw_text is a draw-pass statement (move it into draw() or a presentation helper)", crate::diag::cur_pos()));
            }
            if !r.texts.iter().any(|(ta, _)| ta == a) {
                return Err(format!("line {}: #{} is not a text atom", crate::diag::cur_pos(), r.aname(*a)));
            }
            check_num_arg(x, env, f, r, "draw_text x")?;
            check_num_arg(y, env, f, r, "draw_text y")?;
            let cvt = expr_type(rgba, &env.locals, f, r)?;
            // v17: relaxed to any int-typed expression (same rule `draw`
            // got in v10) — state-reactive HUD colors without workarounds
            if cvt != VT::Int {
                return Err(format!("line {}: draw_text color must be int-typed (0xRRGGBBAA)", crate::diag::cur_pos()));
            }
            Ok(())
        }
        Stmt::DrawNum(v, x, y, rgba) => {
            if !may_draw(f) {
                return Err(format!("line {}: draw_num is a draw-pass statement (move it into draw() or a presentation helper)", crate::diag::cur_pos()));
            }
            let vvt = expr_type(v, &env.locals, f, r)?;
            if !matches!(vvt, VT::Int | VT::Fixed) {
                return Err(format!("line {}: draw_num value must be int or fixed, got {:?}", crate::diag::cur_pos(), vvt));
            }
            check_num_arg(x, env, f, r, "draw_num x")?;
            check_num_arg(y, env, f, r, "draw_num y")?;
            let cvt = expr_type(rgba, &env.locals, f, r)?;
            // v17: relaxed to any int-typed expression (matches draw/draw_text)
            if cvt != VT::Int {
                return Err(format!("line {}: draw_num color must be int-typed (0xRRGGBBAA)", crate::diag::cur_pos()));
            }
            Ok(())
        }
        Stmt::CallStmt(name, args) => {
            if name == "lua_pad" {
                return Ok(());
            }
            // F3: print(dd_expr); — diagnostic 31-digit output.
            if name == "print" {
                if args.len() != 1 {
                    return Err(format!("line {}: print() takes exactly one dd argument", crate::diag::cur_pos()));
                }
                let vt = expr_type(&args[0], &env.locals, f, r)?;
                if vt != VT::DD {
                    return Err(format!("line {}: print() supports dd values only here (got {:?})", crate::diag::cur_pos(), vt));
                }
                return Ok(());
            }
            if name.starts_with("dom_") {
                let _ = super::expr::check_builtin(name, args, &env.locals, f, r)?;
                return Ok(());
            }
            let fi = *r.fn_index.get(name)
                .ok_or_else(|| format!("line {}: call to unknown fn '{}'", crate::diag::cur_pos(), name))?;
            let target = &r.fns[fi];
            match target.kind {
                FnKind::Scene | FnKind::Helper => {
                    // v17: draw fns may only call DRAW-SAFE helpers (no
                    // spawn/kill/save/goto/fsm/rig math, transitively) — the
                    // pass discipline was bypassable through helpers before.
                    if is_draw_fn(f) && !r.draw_safe[fi] {
                        return Err(format!(
                            "line {}: fn '{}' is not draw-safe (it spawns/kills/saves/goes-to or calls something that does) — draw fns may only call presentation helpers",
                            crate::diag::cur_pos(), name));
                    }
                    if target.params.len() != args.len() {
                        return Err(format!("line {}: fn '{}' takes {} args, got {}",
                            crate::diag::cur_pos(), name, target.params.len(), args.len()));
                    }
                    for (i, (pn, pvt)) in target.params.iter().enumerate() {
                        let avt = expr_type(&args[i], &env.locals, f, r)?;
                        check_call_arg(*pvt, avt, &format!("arg '{}' of {}", pn, name), crate::diag::cur_pos())?;
                        // entity arg must be a plain variable (slot resolvable)
                        if matches!(pvt, VT::Ent(_)) && !matches!(args[i], Expr::Ident(_)) {
                            return Err(format!("line {}: entity arg '{}' of {} must be a variable", crate::diag::cur_pos(), pn, name));
                        }
                    }
                    Ok(())
                }
                _ => Err(format!("line {}: cannot call fn '{}' directly (it is auto-run)", crate::diag::cur_pos(), name)),
            }
        }
        Stmt::CallTable(tname, key, entvar) => {
            let tinfo = r.tables.iter().find(|t| &t.name == tname)
                .ok_or_else(|| format!("line {}: unknown table '{}'", crate::diag::cur_pos(), tname))?;
            let kvt = expr_type(key, &env.locals, f, r)?;
            if kvt != VT::Int {
                return Err(format!("line {}: table key must be int, got {:?}", crate::diag::cur_pos(), kvt));
            }
            // entity var must exist and match the table fns' entity type
            let need_ent = tinfo.entries.first()
                .and_then(|(_, fi)| r.fns.get(*fi as usize))
                .and_then(|tf| tf.entity);
            let v = entvar.as_str();
            match env.locals.iter().rev().find(|(n, _)| n == v).map(|(_, vt)| *vt) {
                Some(VT::Ent(ei)) => {
                    if let Some(ne) = need_ent {
                        if ne != ei {
                            return Err(format!("line {}: table '{}' operates on a different entity type", crate::diag::cur_pos(), tname));
                        }
                    }
                    Ok(())
                }
                _ => Err(format!("line {}: '{}' is not an entity variable", crate::diag::cur_pos(), v)),
            }
        }
        Stmt::Return(None) => Ok(()),
        // v17 RETURN VALUES: the fn's inferred type (checker/mod.rs fixpoint)
        // is the contract — int widens to fixed, everything else must match.
        Stmt::Return(Some(e)) => {
            let evt = expr_type(e, &env.locals, f, r)?;
            match f.ret {
                Some(VT::Fixed) if matches!(evt, VT::Fixed | VT::Int) => Ok(()),
                Some(VT::Int) if evt == VT::Int => Ok(()),
                Some(VT::Bool) if evt == VT::Bool => Ok(()),
                Some(VT::Ang) if matches!(evt, VT::Ang | VT::Int) => Ok(()),
                // v23.6: f64 returns are SUPPORTED — the result rides the
                // baked `__ret64` table (the ret register stays one 32-bit
                // cell): the fn's return stores (lo, hi) into its slot and
                // the call site loads the pair right after the call. The
                // inferred type is the contract and f64 unifies only with
                // f64 (it mixes with nothing) — so the expression must
                // already be f64 here; cast with f64() if needed.
                // v93 F32 RETURNS: binary32 rides the same one-cell ret
                // register as fixed/int (the front's `number` functions are
                // f32). It mixes with nothing, so the expression must
                // already be f32.
                Some(VT::F32) if evt == VT::F32 => Ok(()),
                Some(VT::F32) => Err(format!("line {}: fn '{}' returns f32 — every return expression in an f32 fn must be f32 (f32 mixes with nothing); got {:?}",
                    crate::diag::cur_pos(), f.name, evt)),
                Some(VT::F64) if evt == VT::F64 => Ok(()),
                Some(VT::F64) => Err(format!("line {}: fn '{}' returns f64 — every return expression in an f64 fn must be f64 (f64 mixes with nothing); got {:?}",
                    crate::diag::cur_pos(), f.name, evt)),
                // v54: i64/u64 returns ride the SAME __ret64 channel (the
                // slot is a raw two-cell plane; the bits are opaque). The
                // inferred type is the contract and each mixes with itself
                // only — the return expression must already carry it.
                Some(VT::I64) if evt == VT::I64 => Ok(()),
                Some(VT::I64) => Err(format!("line {}: fn '{}' returns i64 — every return expression must be i64 (i64 mixes with nothing); got {:?}",
                    crate::diag::cur_pos(), f.name, evt)),
                Some(VT::U64) if evt == VT::U64 => Ok(()),
                Some(VT::U64) => Err(format!("line {}: fn '{}' returns u64 — every return expression must be u64 (u64 mixes with nothing); got {:?}",
                    crate::diag::cur_pos(), f.name, evt)),
                // v23.7: vec4fixed returns are SUPPORTED the same way — the
                // four Q24.8 lanes ride the hidden `__ret128` table (one
                // 4-cell slot per vec4-returning fn): the return stores
                // x,y,z,w into the slot's cells and the call site loads all
                // four right after the call. vec4fixed mixes with nothing.
                Some(VT::Vec4Fixed) if evt == VT::Vec4Fixed => Ok(()),
                Some(VT::Vec4Fixed) => Err(format!("line {}: fn '{}' returns vec4fixed — every return expression in a vec4fixed fn must be vec4fixed (it mixes with nothing); got {:?}",
                    crate::diag::cur_pos(), f.name, evt)),
                Some(want) => Err(format!("line {}: fn '{}' returns {:?} — cannot return {:?}",
                    crate::diag::cur_pos(), f.name, want, evt)),
                None => Err(crate::diag::internal("valued return in a fn with no inferred type")),
            }
        }
        // v17 3D: m4look — same placement + operand rules as m4qt (gameplay
        // side; writes rig state).
        Stmt::M4Look { m, moff, ex, ey, ez, tx, ty, tz } => {
            if is_draw_fn(f) {
                return Err(format!("line {}: m4look is not allowed in draw fns (it writes rig state)", crate::diag::cur_pos()));
            }
            let mid = r.arr_index.get(&(GLOBAL_ENT, m.clone())).copied()
                .ok_or_else(|| format!("line {}: m4look target '{}' is not a global array (matrices live in shared rig storage)", crate::diag::cur_pos(), m))?;
            check_arr_off(moff, mid, 16, "m4look mat", m, env, f, r)?;
            for (e, what) in [(ex, "m4look ex"), (ey, "m4look ey"), (ez, "m4look ez"),
                              (tx, "m4look tx"), (ty, "m4look ty"), (tz, "m4look tz")] {
                check_num_arg(e, env, f, r, what)?;
            }
            Ok(())
        }
        // v8 OPTIMIZER subsystem 5: `fsm_step(#name);` — must live in an
        // entity fn (update/table/helper with an entity param) whose entity
        // DRIVES that fsm. opt::fsm rewrites it into the branchless form.
        Stmt::FsmStep(atom) => {
            if is_draw_fn(f) {
                return Err(format!("line {}: fsm_step is not allowed in draw fns", crate::diag::cur_pos()));
            }
            let Some(ei) = f.entity else {
                return Err(format!("line {}: fsm_step needs an entity fn (update(e: T))", crate::diag::cur_pos()));
            };
            let fi = r.fsms.iter().find(|ff| ff.atom == *atom)
                .ok_or_else(|| format!("line {}: fsm_step: unknown fsm '{}'", crate::diag::cur_pos(), r.aname(*atom)))?;
            if fi.entity != ei {
                return Err(format!(
                    "line {}: fsm '{}' drives entity {}, not this fn's entity type",
                    crate::diag::cur_pos(), fi.name, r.entities[fi.entity].name));
            }
            Ok(())
        }
        // optimizer-only forms must never reach the checker from source
        Stmt::ForMask(..) => Err("internal: ForMask is produced only by the physics pass".into()),
        // v24: the spatial collide scan — synthesized by gameplay::lower_collides
        // AFTER it validated handler signatures and both sides' x/y fields.
        // One host opcode; nothing to type-check (names resolve at codegen).
        Stmt::SpatScan(..) => Ok(()),
        // v31: the merged same-A pass — synthesized by the same pass after
        // the collide_class proof (order-invariant handlers / B-position-
        // write-free). Rows are the already-validated SpatScan payloads.
        Stmt::SpatScanMerged(..) => Ok(()),
        // v23 STEP 8: try/catch + throw. Tier-1 statements — the tier
        // purity fixpoint demotes the fn to Tier-1. The checker validates
        // the body + catch_body recursively. Codegen lowers to zero-cost
        // unwind tables (Tier-0 fns cannot throw — the fixpoint guarantees
        // this, so the optimizer can assume no exceptions in Tier-0 code).
        // v23.1: REAL exception semantics. The catch variable binds as an
        // Int local (error values are i32 codes) for the catch body's
        // scope; throw requires an Int-typed value.
        Stmt::TryCatch { body, catch_var, catch_body } => {
            if catch_var == "cam_x" || catch_var == "cam_y" {
                return Err(format!("line {}: catch var '{}' is reserved (engine camera registers)", crate::diag::cur_pos(), catch_var));
            }
            // Coroutines and scene jumps SUSPEND or abandon the pc — a
            // handler registered inside a try body would go stale across
            // the suspension (return from a try body is fine: popFrame
            // prunes handlers by frame depth).
            fn forbid_suspend(stmts: &[Stmt], f: &FnInfo) -> Result<(), String> {
                for s in stmts {
                    match s {
                        Stmt::Wait(_) => {
                            return Err(format!("line {}: `wait` inside a try block is not supported (the suspension would abandon the exception handler)", crate::diag::cur_pos()));
                        }
                        Stmt::GotoState(_) => {
                            return Err(format!("line {}: state transitions inside a try block are not supported (the suspension would abandon the exception handler)", crate::diag::cur_pos()));
                        }
                        Stmt::Goto(_) => {
                            return Err(format!("line {}: goto(#scene) inside a try block is not supported (it would abandon the exception handler)", crate::diag::cur_pos()));
                        }
                        Stmt::TryCatch { body, catch_body, .. } => {
                            forbid_suspend(body, f)?;
                            forbid_suspend(catch_body, f)?;
                        }
                        Stmt::If(_, a, b) => { forbid_suspend(a, f)?; forbid_suspend(b, f)?; }
                        Stmt::While(_, b) | Stmt::For(_, _, b) | Stmt::ForNum(_, _, _, b)
                        | Stmt::ForMask(_, _, _, b) | Stmt::State(_, b) => forbid_suspend(b, f)?,
                        Stmt::Switch(_, arms, dflt) => {
                            for (_, body) in arms { forbid_suspend(body, f)?; }
                            if let Some(d) = dflt { forbid_suspend(d, f)?; }
                        }
                        Stmt::At { inner, .. } => forbid_suspend(std::slice::from_ref(inner.as_ref()), f)?,
                        _ => {}
                    }
                }
                Ok(())
            }
            forbid_suspend(body, f)?;
            check_block(body, env, f, r)?;
            let depth = env.locals.len();
            env.locals.push((catch_var.clone(), VT::Int));
            check_block(catch_body, env, f, r)?;
            env.locals.truncate(depth);
            Ok(())
        }
        Stmt::Throw(e) => {
            let vt = expr_type(e, &env.locals, f, r)?;
            if vt != VT::Int {
                return Err(format!("line {}: throw takes an int error code, got {:?}", crate::diag::cur_pos(), vt));
            }
            Ok(())
        }
    }
}

pub(crate) fn check_num_arg(e: &Expr, env: &mut FnEnv, f: &FnInfo, r: &CtxRefs, what: &str) -> Result<(), String> {
    let vt = expr_type(e, &env.locals, f, r)?;
    match vt {
        VT::Fixed | VT::Int => Ok(()),
        _ => Err(format!("line {}: {} must be fixed or int, got {:?}", crate::diag::cur_pos(), what, vt)),
    }
}

pub(crate) fn check_phys_f32(e: &Expr, env: &mut FnEnv, f: &FnInfo, r: &CtxRefs, what: &str) -> Result<(), String> {
    let vt = expr_type(e, &env.locals, f, r)?;
    if vt == VT::F32 { Ok(()) } else {
        Err(format!("line {}: {} must be f32, got {:?} (use an f-suffixed literal or f32(x))", crate::diag::cur_pos(), what, vt))
    }
}

pub(crate) fn check_phys_int(e: &Expr, env: &mut FnEnv, f: &FnInfo, r: &CtxRefs, what: &str) -> Result<(), String> {
    let vt = expr_type(e, &env.locals, f, r)?;
    if vt == VT::Int { Ok(()) } else {
        Err(format!("line {}: {} must be int, got {:?}", crate::diag::cur_pos(), what, vt))
    }
}

/// A2 PHYS_HIT / PHYS_RAY_HIT output check for a global array, used by the
/// statement and expression checker paths.
pub(crate) fn check_phys_out(out: &str, off: &Expr, what: &str, env: &mut FnEnv, f: &FnInfo, r: &CtxRefs) -> Result<(), String> {
    let oid = r.arr_index.get(&(GLOBAL_ENT, out.to_string())).copied()
        .ok_or_else(|| format!("line {}: {} output '{}' is not a global array", crate::diag::cur_pos(), what, out))?;
    check_arr_off(off, oid, 7, &format!("{} output", what), out, env, f, r)
}

// ---- v12 ARTICULATION helpers (mat4/quat over global arrays) ----

/// One (array, offset) pair: array must be global, offset int-typed; a
/// LITERAL offset is bounds-proven against `need` trailing cells exactly
/// like array indexing and the draw3d budgets — config errors are compile
/// errors, never runtime wraps.
pub(crate) fn check_arr_off(off: &Expr, id: usize, need: u32, what: &str, name: &str, env: &mut FnEnv, f: &FnInfo, r: &CtxRefs) -> Result<(), String> {
    let ovt = expr_type(off, &env.locals, f, r)?;
    if ovt != VT::Int {
        return Err(format!("line {}: {} offset must be int, got {:?}", crate::diag::cur_pos(), what, ovt));
    }
    if let Expr::IntLit(v) = off {
        if (*v as u64) + need as u64 > r.arrays[id].cap as u64 {
            return Err(format!("line {}: {} needs cells {}..{} but array '{}' holds only {}", crate::diag::cur_pos(), what, v, *v as i64 + need as i64 - 1, name, r.arrays[id].cap));
        }
    }
    Ok(())
}

/// qmul/m4mul: three global (array, offset) pairs; quat ops need 4 cells,
/// mat ops 16.
pub(crate) fn check_quat_operands(d: &str, doff: &Expr, a: &str, aoff: &Expr, b: &str, boff: &Expr, what: &str, env: &mut FnEnv, f: &FnInfo, r: &CtxRefs) -> Result<(), String> {
    let did = r.arr_index.get(&(GLOBAL_ENT, d.to_string())).copied()
        .ok_or_else(|| format!("line {}: {} destination '{}' is not a global array", crate::diag::cur_pos(), what, d))?;
    let aid = r.arr_index.get(&(GLOBAL_ENT, a.to_string())).copied()
        .ok_or_else(|| format!("line {}: {} operand '{}' is not a global array", crate::diag::cur_pos(), what, a))?;
    let bid = r.arr_index.get(&(GLOBAL_ENT, b.to_string())).copied()
        .ok_or_else(|| format!("line {}: {} operand '{}' is not a global array", crate::diag::cur_pos(), what, b))?;
    check_arr_off(doff, did, 4, &format!("{} dest", what), d, env, f, r)?;
    check_arr_off(aoff, aid, 4, &format!("{} a", what), a, env, f, r)?;
    check_arr_off(boff, bid, 4, &format!("{} b", what), b, env, f, r)?;
    Ok(())
}

/// rotor_pt / rotor_nrm: a 4-cell rotor read, a 3-cell destination written,
/// and three Q24.8 coordinate arguments.
pub(crate) fn check_rotor_apply(d: &str, doff: &Expr, q: &str, qoff: &Expr, x: &Expr, y: &Expr, z: &Expr, what: &str, env: &mut FnEnv, f: &FnInfo, r: &CtxRefs) -> Result<(), String> {
    if is_draw_fn(f) {
        return Err(format!("line {}: {} is not allowed in draw fns (it writes rig state)", crate::diag::cur_pos(), what));
    }
    let did = r.arr_index.get(&(GLOBAL_ENT, d.to_string())).copied()
        .ok_or_else(|| format!("line {}: {} destination '{}' is not a global array", crate::diag::cur_pos(), what, d))?;
    let qid = r.arr_index.get(&(GLOBAL_ENT, q.to_string())).copied()
        .ok_or_else(|| format!("line {}: {} rotor '{}' is not a global array", crate::diag::cur_pos(), what, q))?;
    check_arr_off(doff, did, 3, &format!("{} dest", what), d, env, f, r)?;
    check_arr_off(qoff, qid, 4, &format!("{} rotor", what), q, env, f, r)?;
    for (e, which) in [(x, "x"), (y, "y"), (z, "z")] {
        check_num_arg(e, env, f, r, &format!("{} {}", what, which))?;
    }
    Ok(())
}

pub(crate) fn check_mat_operands(d: &str, doff: &Expr, a: &str, aoff: &Expr, b: &str, boff: &Expr, what: &str, env: &mut FnEnv, f: &FnInfo, r: &CtxRefs) -> Result<(), String> {
    let did = r.arr_index.get(&(GLOBAL_ENT, d.to_string())).copied()
        .ok_or_else(|| format!("line {}: {} destination '{}' is not a global array", crate::diag::cur_pos(), what, d))?;
    let aid = r.arr_index.get(&(GLOBAL_ENT, a.to_string())).copied()
        .ok_or_else(|| format!("line {}: {} operand '{}' is not a global array", crate::diag::cur_pos(), what, a))?;
    let bid = r.arr_index.get(&(GLOBAL_ENT, b.to_string())).copied()
        .ok_or_else(|| format!("line {}: {} operand '{}' is not a global array", crate::diag::cur_pos(), what, b))?;
    check_arr_off(doff, did, 16, &format!("{} dest", what), d, env, f, r)?;
    check_arr_off(aoff, aid, 16, &format!("{} a", what), a, env, f, r)?;
    check_arr_off(boff, bid, 16, &format!("{} b", what), b, env, f, r)?;
    Ok(())
}

pub(crate) fn check_call_arg(pvt: VT, avt: VT, what: &str, pos: String) -> Result<(), String> {
    match (pvt, avt) {
        (VT::Fixed, VT::Fixed) | (VT::Fixed, VT::Int) => Ok(()), // int widens
        (VT::Int, VT::Int) => Ok(()),
        (VT::Bool, VT::Bool) => Ok(()),
        // v93 F32 PARAMS: binary32 matches itself (no implicit widening —
        // the caller casts with f32()). Before the front's number rule an
        // f32-to-f32 call arg was refused, so no existing cart changes.
        (VT::F32, VT::F32) => Ok(()),
        (VT::Ang, VT::Ang) => Ok(()),
        (VT::Ang, VT::Int) => Ok(()), // int literal-ish widening for ang
        (VT::Ent(a), VT::Ent(b)) if a == b => Ok(()),
        // v23.5: f64 params (2 cells). int/fixed/f32 widen exactly like
        // int widens to fixed — the conversions are the VM's deterministic
        // I2F64/FIX2F64/F322F64 (round-to-nearest-even, saturating).
        (VT::F64, VT::F64) => Ok(()),
        (VT::F64, VT::Int) | (VT::F64, VT::Fixed) | (VT::F64, VT::F32) => Ok(()),
        (VT::DD, VT::DD) => Ok(()),
        // v54: i64/u64 params (2 cells). int widens (sign/zero-extend —
        // the deterministic I2I64/U2I64); the two 64-bit signednesses and
        // every other type stay a cast away.
        (VT::I64, VT::I64) | (VT::I64, VT::Int) => Ok(()),
        (VT::U64, VT::U64) | (VT::U64, VT::Int) => Ok(()),
        _ => Err(format!("{}: {}: expected {:?}, got {:?}", pos, what, pvt, avt)),
    }
}

pub(crate) fn check_assign_compat(tvt: VT, vvt: VT, op: AssignOp, what: &str, pos: String) -> Result<(), String> {
    match op {
        AssignOp::Set => match (tvt, vvt) {
            (VT::Fixed, VT::Fixed) | (VT::Fixed, VT::Int) => Ok(()),
            (VT::Int, VT::Int) => Ok(()),
            // v21: an ang value stored into an int target rides raw (ang IS
            // a 16-bit int in storage) — delta_ang results land in int
            // fields for signed math without a cast dance.
            (VT::Int, VT::Ang) => Ok(()),
            (VT::Bool, VT::Bool) => Ok(()),
            // F3: dd locals (four cells)
            (VT::DD, VT::DD) => Ok(()),
            (VT::Ang, VT::Ang) | (VT::Ang, VT::Int) => Ok(()),
            (VT::F32, VT::F32) => Ok(()),
            // v23.1: f64 (two-cell) and vec4u8 (one packed cell) assign
            (VT::F64, VT::F64) => Ok(()),
            // v54: 64-bit integer assignment — same type only (casts are
            // explicit; i64 <- u64 is a retag the language wants VISIBLE).
            (VT::I64, VT::I64) => Ok(()),
            (VT::U64, VT::U64) => Ok(()),
            (VT::Vec4U8, VT::Vec4U8) => Ok(()),
            // v23.7 M2 (wire v9): WHOLE-VECTOR entity/global field stores —
            // a vec4fixed value (four stack cells) stores into a tag-7
            // typed field; the tag-7 LD/ST arms move all four lanes.
            (VT::Vec4Fixed, VT::Vec4Fixed) => Ok(()),
            (VT::Vec4Fixed, _) => Err(format!("{}: {}: vec4fixed values are stack-immediate (four cells) — store lanes individually", pos, what)),
            (t, v) => Err(format!("{}: {}: cannot assign {:?} to {:?}", pos, what, v, t)),
        },
        AssignOp::Div => match (tvt, vvt) {
            (VT::Fixed, VT::Fixed) | (VT::Fixed, VT::Int) => Ok(()),
            (VT::Int, VT::Int) => Ok(()),
            (VT::F32, VT::F32) => Ok(()),
            (VT::F64, VT::F64) => Ok(()),
            (VT::DD, VT::DD) => Ok(()),
            // v54: 64-bit integer /= (DIV_S / DIV_U by the target's type)
            (VT::I64, VT::I64) | (VT::U64, VT::U64) => Ok(()),
            // v23.7 M1: whole-vector /= (V4F_DIV — the divF contract per lane)
            (VT::Vec4Fixed, VT::Vec4Fixed) => Ok(()),
            (t, v) => Err(format!("{}: {}: cannot apply /= with {:?} to {:?}", pos, what, v, t)),
        },
        AssignOp::Mod => match (tvt, vvt) {
            (VT::Int, VT::Int) => Ok(()),
            // v54: 64-bit integer %= (MOD_S / MOD_U — integer rem is
            // defined, unlike the float fmods)
            (VT::I64, VT::I64) | (VT::U64, VT::U64) => Ok(()),
            (t, v) => Err(format!("{}: {}: cannot apply %= with {:?} to {:?} (int/i64/u64 only — fixed has no fmod)", pos, what, v, t)),
        },
        AssignOp::And | AssignOp::Or | AssignOp::Xor | AssignOp::Shl | AssignOp::Shr | AssignOp::UShr => match (tvt, vvt) {
            (VT::Int, VT::Int) => Ok(()),
            // v54: 64-bit bitwise/shift compound assign (SHR_S/SHR_U by type)
            (VT::I64, VT::I64) | (VT::U64, VT::U64) => Ok(()),
            (t, v) => Err(format!("{}: {}: bitwise compound assign needs int/i64/u64 operands, got {:?} -> {:?}", pos, what, v, t)),
        },
        AssignOp::Add | AssignOp::Sub => match (tvt, vvt) {
            (VT::Fixed, VT::Fixed) | (VT::Fixed, VT::Int) => Ok(()),
            (VT::Int, VT::Int) => Ok(()),
            (VT::Ang, VT::Int) => Ok(()),
            (VT::F32, VT::F32) => Ok(()),
            // v23.1: f64 compound arithmetic; vec4u8 supports += (lane-wise)
            (VT::F64, VT::F64) => Ok(()),
            (VT::DD, VT::DD) => Ok(()),
            // v54: 64-bit integer compound arithmetic (wrapping by
            // construction — the opcode family is wrap-defined)
            (VT::I64, VT::I64) | (VT::U64, VT::U64) => Ok(()),
            (VT::Vec4U8, VT::Vec4U8) if op == AssignOp::Add => Ok(()),
            (VT::Vec4U8, VT::Vec4U8) => Err(format!("{}: {}: vec4u8 has no -= (no lane-wise subtract opcode) — repack instead", pos, what)),
            // v23.7 M2: whole-vector compound arithmetic (V4F_ADD/SUB)
            (VT::Vec4Fixed, VT::Vec4Fixed) => Ok(()),
            (t, v) => Err(format!("{}: {}: cannot apply {} with {:?} to {:?}", pos, what,
                if op == AssignOp::Add { "+=" } else { "-=" }, v, t)),
        },
        AssignOp::Mul => match (tvt, vvt) {
            (VT::Fixed, VT::Fixed) | (VT::Fixed, VT::Int) | (VT::Int, VT::Int) => Ok(()),
            (VT::F32, VT::F32) => Ok(()),
            (VT::F64, VT::F64) => Ok(()),
            // v54: 64-bit integer *= (wrapping)
            (VT::I64, VT::I64) | (VT::U64, VT::U64) => Ok(()),
            // v23.7 M2: whole-vector *= (V4F_MUL)
            (VT::Vec4Fixed, VT::Vec4Fixed) => Ok(()),
            (t, v) => Err(format!("{}: {}: cannot apply *= with {:?} to {:?}", pos, what, v, t)),
        },
    }
}
