//! Expression typing: lvalue types, engine registers, the VT algebra
//! (int widens to fixed), and every builtin call's signature.
//! (split out of the checker monolith)

use super::*;


pub(crate) fn lvalue_type(e: &Expr, env: &[(String, VT)], f: &FnInfo, r: &CtxRefs) -> Result<(VT, String), String> {
    match e {
        Expr::Ident(name) => {
            if let Some((_, vt)) = env.iter().rev().find(|(n, _)| n == name) {
                return Ok((*vt, format!("local '{}'", name)));
            }
            if let Some(gi) = r.global_index.get(name) {
                return Ok((r.globals[*gi].vt, format!("global '{}'", name)));
            }
            // params are in env.locals (pre-registered) — covered above
            Err(format!("unknown variable '{}'", name))
        }
        Expr::Field(base, fname) => {
            // base must be a simple variable of entity (or pool) type
            match &**base {
                Expr::Ident(v) => {
                    if let Some((_, VT::Ent(ei))) = env.iter().rev().find(|(n, _)| n == v) {
                        let fi = r.entities[*ei].fields.iter().position(|x| &x.name == fname)
                            .ok_or_else(|| format!("entity {} has no field '{}'",
                                r.entities[*ei].name, fname))?;
                        // v53: private entity field — namespace-scoped visibility
                        super::check_field_privacy(
                            &crate::diag::cur_pos(), &r.entities[*ei].name, &r.entities[*ei].ns,
                            fname, r.entities[*ei].fields[fi].private, f)?;
                        return Ok((r.entities[*ei].fields[fi].vt, format!("{}.{}", v, fname)));
                    }
                    // v20 POOLS: `t.x` — pool handle field. Stale handles
                    // read as 0 / store as no-op at runtime; type-wise it is
                    // exactly the pool field's declared cell type.
                    if let Some((_, VT::Pool(pi))) = env.iter().rev().find(|(n, _)| n == v) {
                        let pf = r.pools[*pi].fields.iter().find(|x| &x.name == fname)
                            .ok_or_else(|| format!("pool {} has no field '{}'",
                                r.pools[*pi].name, fname))?;
                        // v53: private pool field
                        super::check_field_privacy(
                            &crate::diag::cur_pos(), &r.pools[*pi].name, &r.pools[*pi].ns,
                            fname, pf.private, f)?;
                        return Ok((pf.vt, format!("{}.{}", v, fname)));
                    }
                    Err(format!("'{}' is not an entity or pool variable", v))
                }
                _ => Err("field access target must be a variable".into()),
            }
        }
        Expr::Index(base, _ix) => {
            // v11 ARRAYS: `name[i] = v` / `e.arr[i] += v`. Element type from
            // the registry; literal indices bounds-proven (same as reads).
            // v17: nested indices flatten (`grid[i][j] = v`) — flatten the
            // WHOLE access node (root + every chained index).
            let full = Expr::Index(base.clone(), _ix.clone());
            let id = r.resolve_arr(crate::checker::flatten_arr_access(&full).0, env)?;
            let (_root, indices) = crate::checker::flatten_arr_access(&full);
            let elem = r.check_index(id, &indices, env, f)?;
            Ok((elem, "array element".to_string()))
        }
        _ => Err("invalid assignment target".into()),
    }
}

// v7: engine registers readable as expressions (declaration of these names
// is rejected at check time, so a match here is unambiguous).
pub(crate) fn engine_reg_type(name: &str) -> Option<VT> {
    match name {
        "cam_x" | "cam_y" => Some(VT::Fixed),
        _ => None,
    }
}

/// F6c: recognize a dd literal (and its unary negation) so an out-of-range
/// q32_from_dd literal gets a compile-time diagnostic, like v54's i64(1.5).
fn dd_lit_pair(e: &Expr) -> Option<(f64, f64)> {
    match e {
        Expr::Call(n, args) if n == "dd_lit" && args.len() == 2 => match (&args[0], &args[1]) {
            (Expr::F64Lit(h), Expr::F64Lit(l)) => Some((f64::from_bits(*h), f64::from_bits(*l))),
            _ => None,
        },
        Expr::Unary(UnOp::Neg, inner) => dd_lit_pair(inner).map(|(h, l)| (-h, -l)),
        _ => None,
    }
}

fn dd_lit_out_of_q32(e: &Expr) -> bool {
    let Some((h, l)) = dd_lit_pair(e) else { return false; };
    if !h.is_finite() || !l.is_finite() { return true; }
    let lim = 2147483648.0_f64; // 2^31, the exclusive upper bound
    if h < -lim { return true; }
    if h == -lim && l < 0.0 { return true; }
    if h > lim { return true; }
    if h == lim && l >= 0.0 { return true; }
    false
}

pub fn expr_type(e: &Expr, env: &[(String, VT)], f: &FnInfo, r: &CtxRefs) -> Result<VT, String> {
    match e {
        Expr::IntLit(_) => Ok(VT::Int),
        Expr::FixLit(_) => Ok(VT::Fixed),
        Expr::F32Lit(_) => Ok(VT::F32),
        // v23 TIER-1: f64 literal — type is F64. Marks the fn as Tier-1.
        Expr::F64Lit(_) => Ok(VT::F64),
        // v54: 64-bit integer literals carry their wide types directly.
        Expr::I64Lit(_) => Ok(VT::I64),
        Expr::U64Lit(_) => Ok(VT::U64),
        Expr::BoolLit(_) => Ok(VT::Bool),
        // v92 6.2: expression spawn yields the handle (VT::Ent). The init
        // list validates exactly like the statement form's.
        Expr::Spawn(ent, inits) => {
            let ei = *r.ent_index.get(ent).ok_or_else(|| {
                format!("line {}: spawn of unknown entity '{}'", crate::diag::cur_pos(), ent)
            })?;
            for (fname, e) in inits {
                if fname == "vbox" || fname == "hbox" || fname == "margin" || fname == "size_w" || fname == "size_h" || fname == "slope" || fname == "slope_limit" || fname == "ray0" || fname == "ray1" || fname == "ray2" || fname == "ray3" || fname == "ray4" || fname == "area_w" || fname == "area_h" || fname == "gravity" || fname == "control" || fname == "ctl_id" {
                    let vt2 = expr_type(e, env, f, r)?;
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
                    let lvt = expr_type(e, env, f, r)?;
                    if !matches!(lvt, VT::Int | VT::Fixed) {
                        return Err(format!("line {}: spawn {}: label_str needs a string id 0..63", crate::diag::cur_pos(), ent));
                    }
                    continue;
                }
                if fname == "label_scale" {
                    let svt = expr_type(e, env, f, r)?;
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
                    let bvt = expr_type(e, env, f, r)?;
                    if !matches!(bvt, VT::Fixed | VT::Int | VT::F32) {
                        return Err(format!("line {}: spawn {}: bar needs a fill value 0..1", crate::diag::cur_pos(), ent));
                    }
                    continue;
                }
                if fname == "anchor" {
                    match e {
                        Expr::IntLit(a) if *a <= 8 => {}
                        Expr::Ident(n) if super::stmt::anchor_index(n).is_some() => {}
                        _ => return Err(format!("line {}: spawn {}: anchor must be 0..8 or a name (top_left, top_center, top_right, mid_left, center, mid_right, bottom_left, bottom_center, bottom_right)", crate::diag::cur_pos(), ent)),
                    }
                    continue;
                }
                if fname == "parent" {
                    let pvt = expr_type(e, env, f, r)?;
                    let pei = match pvt {
                        VT::Ent(pei) => pei,
                        _ => return Err(format!("line {}: spawn {}: parent must be an entity handle, got {:?}", crate::diag::cur_pos(), ent, pvt)),
                    };
                    if pei != ei {
                        return Err(format!("line {}: spawn {}: parent is a `{}` handle — a child needs the same type as its parent", crate::diag::cur_pos(), ent, r.entities[pei].name));
                    }
                    continue;
                }
                let fi = r.entities[ei]
                    .fields
                    .iter()
                    .position(|x| &x.name == fname)
                    .ok_or_else(|| {
                        format!("line {}: entity {} has no field '{}'", crate::diag::cur_pos(), ent, fname)
                    })?;
                let fvt = r.entities[ei].fields[fi].vt;
                let vvt = expr_type(e, env, f, r)?;
                super::stmt::check_assign_compat(
                    fvt, vvt, crate::ast::AssignOp::Set,
                    &format!("spawn {}.{}", ent, fname), crate::diag::cur_pos(),
                )?;
            }
            Ok(VT::Ent(ei))
        }
        Expr::Atom(a) => Err(format!("line {}: atom #{} can only be used as an argument to key/sfx/music/goto/draw/draw_text/anim",
            crate::diag::cur_pos(), r.aname(*a))),
        Expr::Ident(name) => {
            if let Some((_, vt)) = env.iter().rev().find(|(n, _)| n == name) {
                return Ok(*vt);
            }
            if let Some(gi) = r.global_index.get(name) {
                return Ok(r.globals[*gi].vt);
            }
            if let Some(vt) = engine_reg_type(name) {
                return Ok(vt);
            }
            Err(format!("line {}: unknown variable '{}'", crate::diag::cur_pos(), name))
        }
        Expr::Field(..) => {
            // field reads type exactly like the lvalue path (checked there)
            let (vt, _) = lvalue_type(e, env, f, r)?;
            Ok(vt)
        }
        // v11 ARRAYS: element type of the resolved array; literal indices are
        // bounds-proven here (out-of-range literals never compile).
        // v17: nested indices flatten (`grid[i][j]`).
        Expr::Index(base, _ix) => {
            let full = Expr::Index(base.clone(), _ix.clone());
            let id = r.resolve_arr(crate::checker::flatten_arr_access(&full).0, env)
                .map_err(|e| format!("line {}: {}", crate::diag::cur_pos(), e))?;
            let (_root, indices) = crate::checker::flatten_arr_access(&full);
            r.check_index(id, &indices, env, f)
        }
        Expr::Unary(UnOp::Neg, inner) => {
            let vt = expr_type(inner, env, f, r)?;
            match vt {
                // v23.1: f64 negation (sign-bit XOR on the high cell)
                VT::Fixed | VT::Int | VT::F32 | VT::F64 | VT::DD => Ok(vt),
                // v54: i64/u64 negation (wrapping two's complement — the
                // opcode family's NEG)
                VT::I64 | VT::U64 => Ok(vt),
                _ => Err(format!("line {}: cannot negate {:?}", crate::diag::cur_pos(), vt)),
            }
        }
        Expr::Unary(UnOp::Not, inner) => {
            let vt = expr_type(inner, env, f, r)?;
            if vt == VT::Bool { Ok(VT::Bool) }
            else { Err(format!("line {}: '!' needs bool, got {:?}", crate::diag::cur_pos(), vt)) }
        }
        // v17 TERNARY: cond must be bool; arms unify exactly like the two
        // sides of `==`/arithmetic (int widens to fixed; same-type otherwise).
        Expr::Ternary(c, a, b) => {
            let cvt = expr_type(c, env, f, r)?;
            if cvt != VT::Bool {
                return Err(format!("line {}: ternary condition must be bool, got {:?}", crate::diag::cur_pos(), cvt));
            }
            let at = expr_type(a, env, f, r)?;
            let bt = expr_type(b, env, f, r)?;
            // v23.1: the ternary lowers to a one-cell select/scratch-local
            // path — values wider than one cell could not ride it, so f64
            // (two cells) and vec4fixed (four cells) were gated loudly.
            // v23.7: BOTH lift. The ternary itself stays branchy/lazy
            // (JZ/JMP around the arms — width-agnostic by construction),
            // and the branchless path gained OP_SEL_W (0xBE), a multi-cell
            // select the optimizer uses for pure-armed diamonds. f64 and
            // vec4fixed still mix with NOTHING (same strictness as their
            // arithmetic): both arms must already carry the wide type.
            let wide_pair = (at == VT::DD && bt == VT::DD)
                || (at == VT::F64 && bt == VT::F64)
                || (at == VT::Vec4Fixed && bt == VT::Vec4Fixed)
                || (at == VT::I64 && bt == VT::I64)
                || (at == VT::U64 && bt == VT::U64);
            if !wide_pair
                && (matches!(at, VT::F64 | VT::DD | VT::Vec4Fixed | VT::I64 | VT::U64)
                    || matches!(bt, VT::F64 | VT::DD | VT::Vec4Fixed | VT::I64 | VT::U64))
            {
                return Err(format!("line {}: ternary arms {:?} and {:?} — f64/vec4fixed/i64/u64 mix with nothing (both arms must be the same wide type); use a cast",
                    crate::diag::cur_pos(), at, bt));
            }
            unify_value_types(at, bt).map_err(|e| format!("line {}: ternary arms: {}", crate::diag::cur_pos(), e))
        }
        Expr::Binary(op, a, b) => {
            let at = expr_type(a, env, f, r)?;
            let bt = expr_type(b, env, f, r)?;
            use BinOp::*;
            match op {
                Add | Sub | Mul => {
                    match (at, bt) {
                        (VT::Fixed, VT::Fixed) | (VT::Fixed, VT::Int) | (VT::Int, VT::Fixed) => Ok(VT::Fixed),
                        (VT::Int, VT::Int) => Ok(VT::Int),
                        (VT::Ang, VT::Int) | (VT::Int, VT::Ang) if *op == Add || *op == Sub => Ok(VT::Ang),
                        // F3: mixed dd arithmetic promotes the non-dd numeric
                        // operand to dd (optional: explicit or simple promotion)
                        (VT::DD, VT::DD) | (VT::DD, VT::F64) | (VT::F64, VT::DD)
                        | (VT::DD, VT::F32) | (VT::F32, VT::DD)
                        | (VT::DD, VT::Int) | (VT::Int, VT::DD)
                        | (VT::DD, VT::Fixed) | (VT::Fixed, VT::DD)
                        | (VT::DD, VT::I64) | (VT::I64, VT::DD)
                        | (VT::DD, VT::U64) | (VT::U64, VT::DD) => Ok(VT::DD),
                        // v20: f32 arithmetic is STRICT (no implicit mixing —
                        // the exactness contract; cast explicitly)
                        (VT::F32, VT::F32) => Ok(VT::F32),
                        // v23.1: f64 arithmetic WORKS now (two-cell stack
                        // convention, correctly-rounded softfloat core) —
                        // equally strict: f64 mixes with nothing.
                        (VT::F64, VT::F64) => Ok(VT::F64),
                        // v54: 64-bit integer arithmetic — as strict as the
                        // float-wide law (i64 and u64 are DIFFERENT types:
                        // divide/mod/compare/shift-right all differ).
                        (VT::I64, VT::I64) => Ok(VT::I64),
                        (VT::U64, VT::U64) => Ok(VT::U64),
                        _ => Err(format!("line {}: bad operand types for {:?}: {:?} and {:?}{}",
                            crate::diag::cur_pos(), op, at, bt, mix_hint(at, bt))),
                    }
                }
                Div | Mod => {
                    match (at, bt) {
                        (VT::Fixed, VT::Fixed) | (VT::Fixed, VT::Int) | (VT::Int, VT::Fixed) => Ok(VT::Fixed),
                        (VT::Int, VT::Int) => Ok(VT::Int),
                        (VT::F32, VT::F32) if *op == Div => Ok(VT::F32),
                        (VT::F32, VT::F32) => Err(format!("line {}: % is not defined for f32 (no fmod — use a - b * int(a / b))", crate::diag::cur_pos())),
                        (VT::F64, VT::F64) if *op == Div => Ok(VT::F64),
                        (VT::F64, VT::F64) => Err(format!("line {}: % is not defined for f64 (no fmod — use a - b * int(a / b))", crate::diag::cur_pos())),
                        // F3: dd division with mixed promotion; % stays undefined
                        (VT::DD, VT::DD) | (VT::DD, VT::F64) | (VT::F64, VT::DD)
                        | (VT::DD, VT::F32) | (VT::F32, VT::DD)
                        | (VT::DD, VT::Int) | (VT::Int, VT::DD)
                        | (VT::DD, VT::Fixed) | (VT::Fixed, VT::DD)
                        | (VT::DD, VT::I64) | (VT::I64, VT::DD)
                        | (VT::DD, VT::U64) | (VT::U64, VT::DD) if *op == Div => Ok(VT::DD),
                        // v54: integer % IS defined for the 64-bit types
                        // (rem with the y==0 -> 0 soft-land contract).
                        (VT::I64, VT::I64) if *op == Div || *op == Mod => Ok(VT::I64),
                        (VT::U64, VT::U64) if *op == Div || *op == Mod => Ok(VT::U64),
                        _ => Err(format!("line {}: bad operand types for {:?}: {:?} and {:?}{}",
                            crate::diag::cur_pos(), op, at, bt, mix_hint(at, bt))),
                    }
                }
                And | Or | Xor | Shl | Shr | UShr => {
                    match (at, bt) {
                        (VT::Int, VT::Int) => Ok(VT::Int),
                        // v54: bitwise/shift on the 64-bit integers. Shift
                        // counts ride the SAME type (masked &63 by the VM);
                        // >> is ARITHMETIC for i64, LOGICAL for u64 (two
                        // opcodes — the signedness is the left operand's).
                        (VT::I64, VT::I64) => Ok(VT::I64),
                        (VT::U64, VT::U64) => Ok(VT::U64),
                        _ => Err(format!("line {}: bitwise ops need int operands, got {:?} and {:?}", crate::diag::cur_pos(), at, bt)),
                    }
                }
                Eq | Ne => {
                    match (at, bt) {
                        (VT::Fixed, VT::Fixed) | (VT::Fixed, VT::Int) | (VT::Int, VT::Fixed) => Ok(VT::Bool),
                        (VT::Int, VT::Int) | (VT::Bool, VT::Bool) | (VT::Ang, VT::Ang) | (VT::Ang, VT::Int) | (VT::Int, VT::Ang) => Ok(VT::Bool),
                        (VT::Ent(_), VT::Ent(_)) => Ok(VT::Bool),
                        // v92 6.2: handle vs integer sentinel (0xFFFFFFFF
                        // = denied spawn). Handles ARE u32 at the VM level.
                        (VT::Ent(_), VT::Int) | (VT::Int, VT::Ent(_)) => Ok(VT::Bool),
                        // v20: pool handles compare like entity handles
                        (VT::Pool(_), VT::Pool(_)) => Ok(VT::Bool),
                        // v20: f32 compares (NaN != NaN per IEEE, encoded in
                        // the softfloat opcode)
                        (VT::F32, VT::F32) => Ok(VT::Bool),
                        // v23.1: f64 compares (IEEE 754 semantics via softfloat)
                        (VT::F64, VT::F64) => Ok(VT::Bool),
                        // F3: dd equality/ordering (NaN unordered)
                        (VT::DD, VT::DD) | (VT::DD, VT::F64) | (VT::F64, VT::DD)
                        | (VT::DD, VT::F32) | (VT::F32, VT::DD)
                        | (VT::DD, VT::Int) | (VT::Int, VT::DD)
                        | (VT::DD, VT::Fixed) | (VT::Fixed, VT::DD)
                        | (VT::DD, VT::I64) | (VT::I64, VT::DD)
                        | (VT::DD, VT::U64) | (VT::U64, VT::DD) => Ok(VT::Bool),
                        // v54: 64-bit integer equality (bit compare —
                        // sign-agnostic, one opcode pair)
                        (VT::I64, VT::I64) | (VT::U64, VT::U64) => Ok(VT::Bool),
                        _ => Err(format!("line {}: cannot compare {:?} and {:?}", crate::diag::cur_pos(), at, bt)),
                    }
                }
                Lt | Gt | Le | Ge => {
                    match (at, bt) {
                        (VT::Fixed, VT::Fixed) | (VT::Fixed, VT::Int) | (VT::Int, VT::Fixed) => Ok(VT::Bool),
                        (VT::Int, VT::Int) => Ok(VT::Bool),
                        (VT::F32, VT::F32) => Ok(VT::Bool),
                        (VT::F64, VT::F64) => Ok(VT::Bool),
                        (VT::DD, VT::DD) | (VT::DD, VT::F64) | (VT::F64, VT::DD)
                        | (VT::DD, VT::F32) | (VT::F32, VT::DD)
                        | (VT::DD, VT::Int) | (VT::Int, VT::DD)
                        | (VT::DD, VT::Fixed) | (VT::Fixed, VT::DD)
                        | (VT::DD, VT::I64) | (VT::I64, VT::DD)
                        | (VT::DD, VT::U64) | (VT::U64, VT::DD) => Ok(VT::Bool),
                        // v54: order-compare by the operand's signedness
                        // (i64 -> the _S opcode family, u64 -> _U).
                        (VT::I64, VT::I64) | (VT::U64, VT::U64) => Ok(VT::Bool),
                        _ => Err(format!("line {}: cannot order-compare {:?} and {:?}", crate::diag::cur_pos(), at, bt)),
                    }
                }
                LAnd | LOr => {
                    if at == VT::Bool && bt == VT::Bool { Ok(VT::Bool) }
                    else { Err(format!("line {}: &&/|| need bool operands, got {:?} and {:?}", crate::diag::cur_pos(), at, bt)) }
                }
            }
        }
        Expr::Call(name, args) => check_builtin(name, args, env, f, r),
        // Optimizer intrinsics exist only AFTER checking (the passes inject
        // them); codegen re-types expressions containing them through this
        // recursive walker, where they carry their PROVEN result type — all
        // three intrinsics yield Int at the VM level. During real checking
        // this arm is unreachable (no Intrin exists in source).
        Expr::Intrin(..) => Ok(VT::Int),
    }
}

/// v17: unify two value types the way mixed arithmetic does — int widens
/// to fixed; identical types match; anything else is an error. Angles and
/// entities never widen (angle/int arithmetic keeps the `ang()` cast rule).
/// The plain-words tail of a mixed-operand error: an angle gets its own,
/// because the fix is a named conversion (rad), not a cast.
fn mix_hint(a: VT, b: VT) -> &'static str {
    if matches!(a, VT::Ang) || matches!(b, VT::Ang) {
        " — an ang is an angle (4096 units per turn), not a radian number: convert with rad(ang) for radians, or ang(number) for raw angle units"
    } else {
        " (f32/f64 mix with nothing — use f32()/f64()/fixed()/int() casts)"
    }
}

pub(crate) fn unify_value_types(a: VT, b: VT) -> Result<VT, String> {
    match (a, b) {
        (VT::Fixed, VT::Fixed) | (VT::Fixed, VT::Int) | (VT::Int, VT::Fixed) => Ok(VT::Fixed),
        (VT::Int, VT::Int) => Ok(VT::Int),
        (VT::Bool, VT::Bool) => Ok(VT::Bool),
        (VT::Ang, VT::Ang) => Ok(VT::Ang),
        (VT::F32, VT::F32) => Ok(VT::F32),
        // v23.7: wide types unify with THEMSELVES only (same strictness as
        // their arithmetic — f64/vec4fixed mix with nothing). The ternary
        // gate above has already rejected any mixed pair.
        (VT::F64, VT::F64) => Ok(VT::F64),
        (VT::DD, VT::DD) => Ok(VT::DD),
        (VT::Vec4Fixed, VT::Vec4Fixed) => Ok(VT::Vec4Fixed),
        // v54: the 64-bit integers unify with THEMSELVES only (same
        // strictness as their arithmetic — the two signednesses never mix).
        (VT::I64, VT::I64) => Ok(VT::I64),
        (VT::U64, VT::U64) => Ok(VT::U64),
        // v92 6.2: a handle is a u32 at the VM level, so it compares with an
        // integer — this is how `kid == 0xFFFFFFFF` (denied spawn) types.
        (VT::Ent(x), VT::Int) | (VT::Int, VT::Ent(x)) => Ok(VT::Ent(x)),
        // an angle is not a plain number: name the conversion, both ways
        (t, u) if matches!(t, VT::Ang) || matches!(u, VT::Ang) => Err(format!(
            "mismatched types {:?} and {:?} — an ang is an angle (4096 units per turn), not a radian number: convert with rad(ang) for radians, or ang(number) for raw angle units", t, u)),
        (t, u) => Err(format!("mismatched types {:?} and {:?} (int widens to fixed; use a cast otherwise)", t, u)),
    }
}

fn dom_call_sig(name: &str) -> Option<(usize, &'static [usize], VT)> {
    let int = VT::Int;
    let flt = VT::F32;
    let void = VT::Fixed;
    Some(match name {
        "dom_create_shader" => (1, &[], int),
        "dom_shader_source" => (2, &[], void),
        "dom_compile_shader" => (1, &[], void),
        "dom_create_program" => (0, &[], int),
        "dom_attach_shader" => (2, &[], void),
        "dom_link_program" => (1, &[], void),
        "dom_use_program" => (1, &[], void),
        "dom_get_attrib_location" => (2, &[], int),
        "dom_get_uniform_location" => (2, &[], int),
        "dom_enable_vertex_attrib_array" => (1, &[], void),
        "dom_vertex_attrib_pointer" => (6, &[], void),
        "dom_uniform_matrix4fv" => (3, &[2], void),
        "dom_uniform3f" => (4, &[], void),
        "dom_uniform4f" => (5, &[], void),
        "dom_uniform1f" => (2, &[], void),
        "dom_uniform1i" => (2, &[], void),
        "dom_clear_color" => (4, &[], void),
        "dom_clear" => (1, &[], void),
        "dom_cap" => (2, &[], void),
        "dom_viewport" => (4, &[], void),
        "dom_draw_elements" => (4, &[], void),
        "dom_draw_arrays" => (3, &[], void),
        "dom_create_buffer" => (0, &[], int),
        "dom_bind_buffer" => (2, &[], void),
        "dom_buffer_data" => (3, &[1], void),
        "dom_present" => (0, &[], void),
        // Slice 5: Canvas2D / WebAudio / Input selectors 26..64
        "dom_canvas_clear" => (4, &[], void),
        "dom_canvas_set_fill" => (4, &[], void),
        "dom_canvas_set_stroke" => (4, &[], void),
        "dom_canvas_fill_rect" => (4, &[], void),
        "dom_canvas_stroke_rect" => (4, &[], void),
        "dom_canvas_fill_text" => (3, &[], void),
        "dom_canvas_arc" => (5, &[], void),
        "dom_canvas_round_rect" => (5, &[], void),
        "dom_canvas_create_linear_gradient" => (4, &[], int),
        "dom_canvas_create_radial_gradient" => (6, &[], int),
        "dom_canvas_add_color_stop" => (6, &[], void),
        "dom_canvas_set_fill_gradient" => (1, &[], void),
        "dom_canvas_save" => (0, &[], void),
        "dom_canvas_restore" => (0, &[], void),
        "dom_canvas_translate" => (2, &[], void),
        "dom_canvas_scale" => (2, &[], void),
        "dom_canvas_rotate" => (1, &[], void),
        "dom_canvas_present" => (0, &[], void),
        "dom_audio_create_gain" => (0, &[], int),
        "dom_audio_create_oscillator" => (0, &[], int),
        "dom_audio_create_buffer_source" => (0, &[], int),
        "dom_audio_set_gain" => (2, &[], void),
        "dom_audio_set_frequency" => (2, &[], void),
        "dom_audio_set_waveform" => (2, &[], void),
        "dom_audio_set_buffer" => (2, &[1], void),
        "dom_audio_connect" => (2, &[], void),
        "dom_audio_start" => (2, &[], void),
        "dom_audio_stop" => (2, &[], void),
        "dom_audio_destination" => (0, &[], int),
        "dom_audio_render" => (0, &[], void),
        "dom_input_begin_frame" => (0, &[], void),
        "dom_input_key_down" => (1, &[], int),
        "dom_input_key_pressed" => (1, &[], int),
        "dom_input_touch_active" => (0, &[], int),
        "dom_input_touch_phase" => (0, &[], int),
        "dom_input_touch_x" => (0, &[], flt),
        "dom_input_touch_y" => (0, &[], flt),
        "dom_input_request_animation_frame" => (0, &[], int),
        "dom_input_now_ms" => (0, &[], flt),
        "dom_js" | "jsrt" => (6, &[], flt),
        // Slice 2b UI controls (selectors 66..99, OutArena state)
        "dom_ui_set_text" => (3, &[], void),
        "dom_ui_text_char" => (2, &[], void),
        "dom_ui_text_key" => (2, &[], void),
        "dom_ui_text_shift" => (2, &[], void),
        "dom_ui_text_len" => (1, &[], int),
        "dom_ui_text_char_at" => (2, &[], int),
        "dom_ui_text_caret" => (1, &[], int),
        "dom_ui_text_sel" => (1, &[], int),
        "dom_ui_text_submitted" => (1, &[], int),
        "dom_ui_set_rich" => (2, &[], void),
        "dom_ui_set_select" => (3, &[], void),
        "dom_ui_set_slider" => (3, &[], void),
        "dom_ui_set_tabs" => (3, &[], void),
        "dom_ui_set_scroll" => (3, &[], void),
        "dom_ui_scroll_to" => (2, &[], void),
        "dom_ui_scroll_by" => (2, &[], void),
        "dom_ui_pointer" => (3, &[], void),
        "dom_ui_wheel" => (1, &[], void),
        "dom_ui_nav" => (1, &[], void),
        "dom_ui_nav_stick" => (2, &[], void),
        "dom_ui_accept" => (0, &[], void),
        "dom_ui_tab_step" => (2, &[], void),
        "dom_ui_focus_set" => (1, &[], void),
        "dom_ui_draw" => (0, &[], void),
        "dom_ui_focus" => (0, &[], int),
        "dom_ui_rect" => (2, &[], flt),
        "dom_ui_scroll_of" => (1, &[], flt),
        "dom_ui_scroll_max" => (1, &[], flt),
        "dom_ui_slider_value" => (1, &[], flt),
        "dom_ui_select_index" => (1, &[], int),
        "dom_ui_select_open" => (1, &[], int),
        "dom_ui_tab_index" => (1, &[], int),
        "dom_ui_tree_index" => (1, &[], int),
        "dom_ui_tree_step" => (2, &[], int),
        "dom_ui_set_tree" => (3, &[], void),
        "dom_ui_tree_changed" => (1, &[], int),
        "dom_ui_editor_dirty" => (0, &[], int),
        "dom_ui_editor_set_dirty" => (1, &[], void),
        "dom_ui_parse_fixed" => (2, &[], flt),
        "dom_ui_parse_int" => (2, &[], int),
        "dom_ui_copy_str" => (2, &[], void),
        "dom_ui_append_str" => (2, &[], void),
        "dom_ui_append_int" => (2, &[], void),
        "dom_ui_append_fixed" => (2, &[], void),
        "dom_ui_export_begin" => (0, &[], void),
        "dom_ui_export_str" => (1, &[], void),
        "dom_ui_export_int" => (1, &[], void),
        "dom_ui_export_fixed" => (1, &[], void),
        "dom_ui_editor_save_done" => (0, &[], void),
        "dom_ui_editor_save_seq" => (0, &[], int),
        "dom_ui_editor_export_len" => (0, &[], int),
        "dom_ui_export_nl" => (0, &[], void),
        "dom_ui_str_eq" => (2, &[], int),
        "dom_ui_str_append_char" => (2, &[], void),
        "dom_ui_export_hex2" => (1, &[], void),
        "dom_ui_str_append_hex2" => (2, &[], void),
        "dom_ui_gizmo_set_node" => (4, &[], void),
        "dom_ui_gizmo_pos_x" => (0, &[], flt),
        "dom_ui_gizmo_pos_y" => (0, &[], flt),
        "dom_ui_gizmo_pos_z" => (0, &[], flt),
        "dom_ui_gizmo_active" => (0, &[], int),
        "dom_ui_gizmo_released" => (0, &[], int),
        "dom_ui_gizmo_finish" => (0, &[], int),
        "dom_ui_gizmo_set_snap" => (1, &[], void),
        "dom_ui_undo_begin" => (3, &[], void),
        "dom_ui_undo_before" => (2, &[], void),
        "dom_ui_undo_after" => (2, &[], void),
        "dom_ui_undo_name_before" => (1, &[], void),
        "dom_ui_undo_name_after" => (1, &[], void),
        "dom_ui_undo_commit" => (0, &[], void),
        "dom_ui_undo_pop" => (0, &[], int),
        "dom_ui_redo_pop" => (0, &[], int),
        "dom_ui_applied_node" => (0, &[], int),
        "dom_ui_applied_field" => (0, &[], int),
        "dom_ui_applied_fixed" => (1, &[], flt),
        "dom_ui_applied_int" => (1, &[], int),
        "dom_ui_applied_copy_name" => (1, &[], void),
        "dom_ui_applied_clear" => (0, &[], void),
        "dom_ui_tt_toggle_pause" => (0, &[], int),
        "dom_ui_tt_step" => (0, &[], void),
        "dom_ui_tt_scrub" => (1, &[], void),
        "dom_ui_tt_overlay" => (1, &[], int),
        "dom_ui_tt_overlay_on" => (0, &[], int),
        "dom_ui_tt_read_only" => (0, &[], int),
        "dom_ui_tt_live_frame" => (0, &[], int),
        "dom_ui_tt_view_frame" => (0, &[], int),
        "dom_ui_tt_depth" => (0, &[], int),
        "dom_ui_tt_paused" => (0, &[], int),
        // Slice 6a: FSM graph editor selectors (OutArena UI state)
        "dom_ui_fsm_set_counts" => (2, &[], void),
        "dom_ui_fsm_set_node" => (3, &[], void),
        "dom_ui_fsm_set_edge" => (3, &[], void),
        "dom_ui_fsm_set_current" => (1, &[], void),
        "dom_ui_fsm_sel_kind" => (0, &[], int),
        "dom_ui_fsm_sel_index" => (0, &[], int),
        "dom_ui_fsm_dirty" => (0, &[], int),
        "dom_ui_fsm_clear_dirty" => (0, &[], void),
        "dom_ui_fsm_pan" => (2, &[], void),
        "dom_ui_fsm_set_dirty" => (1, &[], void),
        "dom_ui_fsm_sel_changed" => (0, &[], int),
        "dom_ui_anim_set_info" => (3, &[], void),
        "dom_ui_anim_set_track" => (3, &[], void),
        "dom_ui_anim_set_kf" => (3, &[], void),
        "dom_ui_anim_set_playhead" => (1, &[], void),
        "dom_ui_anim_sel_kind" => (0, &[], int),
        "dom_ui_anim_sel_index" => (0, &[], int),
        "dom_ui_anim_sel_changed" => (0, &[], int),
        "dom_ui_anim_dirty" => (0, &[], int),
        "dom_ui_anim_clear_dirty" => (0, &[], void),
        "dom_ui_anim_drag_active" => (0, &[], int),
        "dom_ui_anim_drag_index" => (0, &[], int),
        "dom_ui_anim_drag_tick" => (0, &[], int),
        "dom_ui_anim_drag_finished" => (0, &[], int),
        "dom_ui_anim_kf_tick" => (1, &[], int),
        "dom_ui_anim_kf_value" => (1, &[], flt),
        "dom_ui_anim_kf_count" => (0, &[], int),
        "dom_ui_anim_playhead" => (0, &[], int),
        _ => return None,
    })
}

pub(crate) fn check_builtin(name: &str, args: &[Expr], env: &[(String, VT)], f: &FnInfo, r: &CtxRefs) -> Result<VT, String> {
    match name {
        _ if name.starts_with("host_") => {
            let sig = crate::host_surface::lookup(name)
                .ok_or_else(|| format!("line {}: {} is not a typed host intrinsic", crate::diag::cur_pos(), name))?;
            if args.len() != sig.params.len() {
                return Err(format!("line {}: {} takes {} arg(s), got {}", crate::diag::cur_pos(), name, sig.params.len(), args.len()));
            }
            for a in args {
                let vt = expr_type(a, env, f, r)?;
                if !matches!(vt, VT::Int | VT::Fixed | VT::F32 | VT::Bool) {
                    return Err(format!("line {}: {} host argument must be f32/handle/str scalar, got {:?}", crate::diag::cur_pos(), name, vt));
                }
            }
            Ok(if sig.ret == crate::host_surface::HT::V { VT::Fixed } else { VT::F32 })
        }
        _ if name.starts_with("dom_") || name == "jsrt" => {
            let (arity, arrs, ret) = dom_call_sig(name)
                .ok_or_else(|| format!("line {}: {} is not a liblila_dom intrinsic", crate::diag::cur_pos(), name))?;
            if args.len() != arity {
                return Err(format!("line {}: {} takes {} arg(s), got {}", crate::diag::cur_pos(), name, arity, args.len()));
            }
            for (i, a) in args.iter().enumerate() {
                if arrs.contains(&i) {
                    match a {
                        Expr::Ident(g) => {
                            if r.arr_index.get(&(GLOBAL_ENT, g.clone())).is_none() {
                                return Err(format!("line {}: {} arg {} '{}' is not a global array", crate::diag::cur_pos(), name, i + 1, g));
                            }
                        }
                        _ => return Err(format!("line {}: {} arg {} must be a global array name", crate::diag::cur_pos(), name, i + 1)),
                    }
                    continue;
                }
                let vt = expr_type(a, env, f, r)?;
                if !matches!(vt, VT::Int | VT::Fixed | VT::F32 | VT::Bool) {
                    return Err(format!("line {}: {} arg {} must be numeric, got {:?}", crate::diag::cur_pos(), name, i + 1, vt));
                }
            }
            Ok(ret)
        }
        "key" => {
            if args.len() != 1 || !matches!(args[0], Expr::Atom(_)) {
                return Err(format!("line {}: key(#atom) takes exactly one atom", crate::diag::cur_pos()));
            }
            if let Expr::Atom(a) = &args[0] {
                r.domain_pos(r.keys, *a, "key")?;
            }
            Ok(VT::Bool)
        }
        // ---------------- Slice 2a: named input actions ----------------
        "action_value" | "action_pressed" | "action_just_pressed" | "action_just_released" => {
            if args.len() != 1 || !matches!(args[0], Expr::Atom(_)) {
                return Err(format!("line {}: {}(#action) takes exactly one action atom", crate::diag::cur_pos(), name));
            }
            let Expr::Atom(a) = &args[0] else { unreachable!() };
            let aname = r.atom_names.get(*a as usize).cloned().unwrap_or_default();
            let Some(map) = r.input_actions else {
                return Err(format!(
                    "line {}: {}: this cart has no input_map (add `input_map \"map.lainput\"`)",
                    crate::diag::cur_pos(), name
                ));
            };
            if map.action_index(&aname).is_none() {
                return Err(format!(
                    "line {}: {}: unknown action '{}' (not declared in the input map)",
                    crate::diag::cur_pos(), name, aname
                ));
            }
            if name == "action_value" { Ok(VT::Fixed) } else { Ok(VT::Bool) }
        }
        "sin" | "cos" => {
            if args.len() != 1 {
                return Err(format!("line {}: {} takes one ang argument", crate::diag::cur_pos(), name));
            }
            let vt = expr_type(&args[0], env, f, r)?;
            if vt != VT::Ang {
                return Err(format!("line {}: {} needs an ang argument (use ang(x)); got {:?}", crate::diag::cur_pos(), name, vt));
            }
            Ok(VT::Fixed)
        }
        "ang" => {
            if args.len() != 1 {
                return Err(format!("line {}: ang() takes one argument", crate::diag::cur_pos()));
            }
            let vt = expr_type(&args[0], env, f, r)?;
            match vt {
                VT::Int | VT::Fixed | VT::Ang => Ok(VT::Ang),
                _ => Err(format!("line {}: ang() needs int/fixed/ang, got {:?}", crate::diag::cur_pos(), vt)),
            }
        }
        // v93: fma(a, b, c) — ONE native fused multiply-add on binary32
        // (OP_FMA_F32). The operands are already f32: the front's number
        // rule produces them, and no implicit widening is allowed.
        "fma" => {
            if args.len() != 3 {
                return Err(format!("line {}: fma(a, b, c) takes three f32 or three f64 args", crate::diag::cur_pos()));
            }
            let t0 = expr_type(&args[0], env, f, r)?;
            let want = match t0 {
                VT::F32 | VT::F64 => t0,
                _ => return Err(format!("line {}: fma() operands must be f32 or f64", crate::diag::cur_pos())),
            };
            for a in args {
                if expr_type(a, env, f, r)? != want {
                    return Err(format!("line {}: fma() operands must all be f32 or all be f64", crate::diag::cur_pos()));
                }
            }
            Ok(want)
        }
        // spec [[ir_type]] sector_f32 (SECTOR_F32_SPELLING): the front's
        // position cast — the same binary32 lane as f32(), nothing else.
        "f32" | "sector_f32" => {
            if args.len() != 1 {
                return Err(format!("line {}: f32() takes one argument", crate::diag::cur_pos()));
            }
            let vt = expr_type(&args[0], env, f, r)?;
            match vt {
                VT::Int | VT::Fixed | VT::Ang | VT::F32 | VT::F64 => Ok(VT::F32),
                _ => Err(format!("line {}: f32() needs int/fixed/ang/f32/f64, got {:?}", crate::diag::cur_pos(), vt)),
            }
        }
        // v23.1: f64 cast (int/fixed/f32/f64 -> binary64, exact widenings,
        // correctly-rounded int/fixed conversions)
        "f64" => {
            if args.len() != 1 {
                return Err(format!("line {}: f64() takes one argument", crate::diag::cur_pos()));
            }
            let vt = expr_type(&args[0], env, f, r)?;
            match vt {
                VT::Int | VT::Fixed | VT::F32 | VT::F64 => Ok(VT::F64),
                // v54: i64/u64 -> f64 (I642F64 exact to 2^53 then RNE;
                // U642F64 rounds)
                VT::I64 | VT::U64 => Ok(VT::F64),
                // F5c: dd -> f64 (DD_TO_F64, nearest).
                VT::DD => Ok(VT::F64),
                _ => Err(format!("line {}: f64() needs int/fixed/f32/f64/i64/u64/dd, got {:?}", crate::diag::cur_pos(), vt)),
            }
        }
        // v54 (P26.4 rung 2): the i64 cast — int (sign-extend) or f64
        // (truncate toward zero, NaN -> 0, saturate). u64 retags bit-exactly
        // (the bits are the value).
        "i64" => {
            if args.len() != 1 {
                return Err(format!("line {}: i64() takes one argument", crate::diag::cur_pos()));
            }
            let vt = expr_type(&args[0], env, f, r)?;
            match vt {
                VT::Int | VT::I64 => Ok(VT::I64),
                VT::U64 => Ok(VT::I64), // bit-exact retag
                VT::F64 => Ok(VT::I64),
                // F5c: dd -> i64 (DD_TO_I64, truncate, saturate, NaN->0).
                VT::DD => Ok(VT::I64),
                // F6b: fixed -> i64 direct (I64_FROM_FIXED, raw >> 8). The
                // v54 rule stays: a fixed LITERAL i64(1.5) still rejects so
                // the old negative test keeps firing; a fixed value/expr
                // (variable, field, fixed(...)) converts directly.
                VT::Fixed if !matches!(args[0], Expr::FixLit(_)) => Ok(VT::I64),
                _ => Err(format!("line {}: i64() needs int/u64/f64/dd, got {:?}", crate::diag::cur_pos(), vt)),
            }
        }
        // v54: the u64 cast — int (zero-extend) or f64 (truncate toward
        // zero, NaN -> 0, saturate to [0, u64::MAX]). i64 retags bit-exactly.
        "u64" => {
            if args.len() != 1 {
                return Err(format!("line {}: u64() takes one argument", crate::diag::cur_pos()));
            }
            let vt = expr_type(&args[0], env, f, r)?;
            match vt {
                VT::Int | VT::U64 => Ok(VT::U64),
                VT::I64 => Ok(VT::U64), // bit-exact retag
                VT::F64 => Ok(VT::U64),
                _ => Err(format!("line {}: u64() needs int/i64/f64, got {:?}", crate::diag::cur_pos(), vt)),
            }
        }
        // F5b: Q32.32 fixed-point builtins. Raw signed i64 values; add/sub/mul/
        // div/sqrt return i64 raw, comparisons return bool.
        // F5c: Q32.32 <-> i64/f64/Q24.8 conversion builtins (0xFE11 75..80).
        "q32_from_i64" | "q32_to_i64" | "q32_from_f64" | "q32_to_f64"
        | "q32_from_fixed" | "q32_to_fixed" => {
            if args.len() != 1 {
                return Err(format!("line {}: {}() takes one argument", crate::diag::cur_pos(), name));
            }
            let vt = expr_type(&args[0], env, f, r)?;
            let (want, ret) = match name {
                "q32_from_i64" | "q32_to_i64" => (VT::I64, VT::I64),
                "q32_from_f64" => (VT::F64, VT::I64),
                "q32_to_f64" => (VT::I64, VT::F64),
                "q32_from_fixed" => (VT::Fixed, VT::I64),
                _ => (VT::I64, VT::Fixed),
            };
            if vt != want {
                return Err(format!("line {}: {}() needs {:?}, got {:?}", crate::diag::cur_pos(), name, want, vt));
            }
            Ok(ret)
        }
        // F6c: direct dd <-> Q32.32 conversions (new Lane A opcodes
        // DD_FROM_Q32 / Q32_FROM_DD). Q32.32 stays the raw i64 type.
        "q32_to_dd" | "q32_from_dd" => {
            if args.len() != 1 {
                return Err(format!("line {}: {}() takes one argument", crate::diag::cur_pos(), name));
            }
            let vt = expr_type(&args[0], env, f, r)?;
            if name == "q32_to_dd" {
                if vt != VT::I64 {
                    return Err(format!("line {}: q32_to_dd() needs i64 Q32.32 raw, got {:?}", crate::diag::cur_pos(), vt));
                }
                Ok(VT::DD)
            } else {
                if vt != VT::DD {
                    return Err(format!("line {}: q32_from_dd() needs dd, got {:?}", crate::diag::cur_pos(), vt));
                }
                if dd_lit_out_of_q32(&args[0]) {
                    return Err(format!("line {}: q32_from_dd() out of range: dd must be in [-2147483648, 2147483648) (Q32.32 truncation range)", crate::diag::cur_pos()));
                }
                Ok(VT::I64)
            }
        }
        "q32_add" | "q32_sub" | "q32_mul" | "q32_div" | "q32_sqrt"
        | "q32_eq" | "q32_ne" | "q32_lt" | "q32_gt" | "q32_le" | "q32_ge" => {
            let want = if name == "q32_sqrt" { 1 } else { 2 };
            if args.len() != want {
                return Err(format!("line {}: {}() takes {} i64 arg(s)", crate::diag::cur_pos(), name, want));
            }
            for a in args {
                let vt = expr_type(a, env, f, r)?;
                if vt != VT::I64 {
                    return Err(format!("line {}: {}() needs i64 raw Q32.32 args, got {:?}", crate::diag::cur_pos(), name, vt));
                }
            }
            let cmp = matches!(name, "q32_eq" | "q32_ne" | "q32_lt" | "q32_gt" | "q32_le" | "q32_ge");
            Ok(if cmp { VT::Bool } else { VT::I64 })
        }
        // F3: dd literal (parser-synthesized: two F64Lit raw-bit args).
        "dd_lit" => {
            if args.len() == 2 && matches!(args[0], Expr::F64Lit(_)) && matches!(args[1], Expr::F64Lit(_)) {
                Ok(VT::DD)
            } else { Err(format!("line {}: internal: malformed dd_lit", crate::diag::cur_pos())) }
        }
        // F3: explicit dd() cast; simple promotion of the scalar numeric types.
        "dd" => {
            if args.len() != 1 {
                return Err(format!("line {}: dd() takes one argument", crate::diag::cur_pos()));
            }
            let vt = expr_type(&args[0], env, f, r)?;
            match vt {
                VT::DD | VT::F64 | VT::F32 | VT::Int | VT::Fixed | VT::I64 | VT::U64 => Ok(VT::DD),
                _ => Err(format!("line {}: dd() needs a dd or numeric scalar, got {:?}", crate::diag::cur_pos(), vt)),
            }
        }
        // F6: single-rounded dd FMA builtin: fmaDD(a, b, c) -> dd.
        "fmaDD" => {
            if args.len() != 3 {
                return Err(format!("line {}: fmaDD(a, b, c) takes three dd args", crate::diag::cur_pos()));
            }
            for a in args {
                let vt = expr_type(a, env, f, r)?;
                if !matches!(vt, VT::DD | VT::F64 | VT::F32 | VT::Int | VT::Fixed | VT::I64 | VT::U64) {
                    return Err(format!("line {}: fmaDD() needs dd or numeric scalar args, got {:?}", crate::diag::cur_pos(), vt));
                }
            }
            Ok(VT::DD)
        }
        // F3: sqrt(dd) -> dd (fsqrt remains the f32/f64 spelling).
        "sqrt" => {
            if args.len() != 1 {
                return Err(format!("line {}: sqrt() takes one argument", crate::diag::cur_pos()));
            }
            let vt = expr_type(&args[0], env, f, r)?;
            match vt {
                VT::DD => Ok(VT::DD),
                VT::F64 => Ok(VT::F64),
                VT::F32 => Ok(VT::F32),
                _ => Err(format!("line {}: sqrt() needs dd/f64/f32, got {:?}", crate::diag::cur_pos(), vt)),
            }
        }
        // v20: the EXACT correctly-rounded square root (softfloat; never a
        // hardware rsqrt approximation). v23.1: f64 arm.
        "fsqrt" => {
            if args.len() != 1 {
                return Err(format!("line {}: fsqrt() takes one argument", crate::diag::cur_pos()));
            }
            let vt = expr_type(&args[0], env, f, r)?;
            if vt == VT::F32 { Ok(VT::F32) }
            else if vt == VT::F64 { Ok(VT::F64) }
            else { Err(format!("line {}: fsqrt() needs f32 or f64, got {:?} (cast with f32()/f64())", crate::diag::cur_pos(), vt)) }
        }
        // F2: f32/f64 transcendental builtins on the 0xFE11 MATH_EXT family.
        "fsin" | "fcos" | "f32_sin" | "f32_cos" | "ftan" | "fasin" | "facos" | "fexp" | "fexp2" | "flog" | "flog2"
        | "fsinh" | "fcosh" | "ftanh" | "fcbrt" | "fabs" | "ffloor" | "fceil" | "ftrunc" | "fround" => {
            if args.len() != 1 {
                return Err(format!("line {}: {}() takes one argument", crate::diag::cur_pos(), name));
            }
            let vt = expr_type(&args[0], env, f, r)?;
            if vt == VT::F32 { Ok(VT::F32) }
            else if vt == VT::F64 { Ok(VT::F64) }
            else { Err(format!("line {}: {}() needs f32 or f64, got {:?} (cast with f32()/f64())", crate::diag::cur_pos(), name, vt)) }
        }
        "fatan2" | "fpow" | "fhypot" | "ffmod" => {
            if args.len() != 2 {
                return Err(format!("line {}: {}() takes two arguments", crate::diag::cur_pos(), name));
            }
            let t0 = expr_type(&args[0], env, f, r)?;
            let want = match t0 {
                VT::F32 | VT::F64 => t0,
                _ => return Err(format!("line {}: {}() operands must be f32 or f64", crate::diag::cur_pos(), name)),
            };
            for a in args {
                if expr_type(a, env, f, r)? != want {
                    return Err(format!("line {}: {}() operands must match f32/f64", crate::diag::cur_pos(), name));
                }
            }
            Ok(want)
        }
        // F1 basic float ops: fmin/fmax are float binaries unless the aggregate
        // form fmin(Entity, field) names an entity type.
        "fmin" | "fmax" => {
            let is_agg = args.len() == 2 && match &args[0] {
                Expr::Ident(e) => r.ent_index.contains_key(e) && !env.iter().any(|(n, _)| n == e),
                _ => false,
            };
            if is_agg {
                if args.len() != 2 {
                    return Err(format!("line {}: {}(Entity, field) takes an entity name and a field name", crate::diag::cur_pos(), name));
                }
                let (ent, fld) = match (&args[0], &args[1]) {
                    (Expr::Ident(e), Expr::Ident(fl)) => (e, fl),
                    _ => return Err(format!("line {}: {}() needs literal names: {}(Entity, field)", crate::diag::cur_pos(), name, name)),
                };
                let ei = *r.ent_index.get(ent)
                    .ok_or_else(|| format!("line {}: {}() needs an entity type, got '{}'", crate::diag::cur_pos(), name, ent))?;
                let fvt = r.entities[ei].fields.iter().find(|x| &x.name == fld)
                    .ok_or_else(|| format!("line {}: entity {} has no field '{}'", crate::diag::cur_pos(), ent, fld))?;
                super::check_field_privacy(
                    &crate::diag::cur_pos(), &r.entities[ei].name, &r.entities[ei].ns,
                    fld, fvt.private, f)?;
                let fvt = fvt.vt;
                match fvt {
                    VT::Fixed | VT::Int => Ok(fvt),
                    _ => Err(format!("line {}: {}() needs a numeric field, '{}' is {:?}", crate::diag::cur_pos(), name, fld, fvt)),
                }
            } else {
                if args.len() != 2 {
                    return Err(format!("line {}: {}() takes two arguments", crate::diag::cur_pos(), name));
                }
                let t0 = expr_type(&args[0], env, f, r)?;
                let want = match t0 {
                    VT::F32 | VT::F64 => t0,
                    _ => return Err(format!("line {}: {}() operands must be f32 or f64", crate::diag::cur_pos(), name)),
                };
                for a in args {
                    if expr_type(a, env, f, r)? != want {
                        return Err(format!("line {}: {}() operands must match f32/f64", crate::diag::cur_pos(), name));
                    }
                }
                Ok(want)
            }
        }
        // ---------------- v23.1: vec4 builtins ----------------
        // vec4u8: four u8 lanes packed in ONE cell — a first-class value
        // (fits locals, globals, entity fields, arrays: anything u32-shaped).
        "v4u" => {
            if args.len() != 4 {
                return Err(format!("line {}: v4u(x, y, z, w) takes four int args (0..255)", crate::diag::cur_pos()));
            }
            for a in args {
                let vt = expr_type(a, env, f, r)?;
                if vt != VT::Int && vt != VT::Fixed {
                    return Err(format!("line {}: v4u lanes must be int (0..255), got {:?}", crate::diag::cur_pos(), vt));
                }
            }
            Ok(VT::Vec4U8)
        }
        "v4ux" | "v4uy" | "v4uz" | "v4uw" => {
            if args.len() != 1 {
                return Err(format!("line {}: {}(v) takes one vec4u8 argument", crate::diag::cur_pos(), name));
            }
            let vt = expr_type(&args[0], env, f, r)?;
            if vt != VT::Vec4U8 {
                return Err(format!("line {}: {}() needs a vec4u8 (make one with v4u()), got {:?}", crate::diag::cur_pos(), name, vt));
            }
            Ok(VT::Int)
        }
        "v4uadd" => {
            if args.len() != 2 {
                return Err(format!("line {}: v4uadd(a, b) takes two vec4u8 args", crate::diag::cur_pos()));
            }
            for a in args {
                let vt = expr_type(a, env, f, r)?;
                if vt != VT::Vec4U8 {
                    return Err(format!("line {}: v4uadd needs vec4u8 operands, got {:?}", crate::diag::cur_pos(), vt));
                }
            }
            Ok(VT::Vec4U8)
        }
        // vec4fixed: four Q24.8 lanes as a stack-immediate (constructor +
        // lane-wise arithmetic + dot). Store lanes individually or consume
        // immediately — a vec4fixed cannot live in one local (it is four).
        "v4f" => {
            if args.len() != 4 {
                return Err(format!("line {}: v4f(x, y, z, w) takes four fixed args", crate::diag::cur_pos()));
            }
            for a in args {
                let vt = expr_type(a, env, f, r)?;
                if vt != VT::Fixed && vt != VT::Int {
                    return Err(format!("line {}: v4f lanes must be fixed, got {:?}", crate::diag::cur_pos(), vt));
                }
            }
            Ok(VT::Vec4Fixed)
        }
        "v4fadd" | "v4fsub" | "v4fmul" | "v4fdiv" => {
            if args.len() != 2 {
                return Err(format!("line {}: {}(a, b) takes two vec4fixed args", crate::diag::cur_pos(), name));
            }
            for a in args {
                let vt = expr_type(a, env, f, r)?;
                if vt != VT::Vec4Fixed {
                    return Err(format!("line {}: {}() needs vec4fixed operands (make one with v4f()), got {:?}", crate::diag::cur_pos(), name, vt));
                }
            }
            Ok(VT::Vec4Fixed)
        }
        "v4fdot" => {
            if args.len() != 2 {
                return Err(format!("line {}: v4fdot(a, b) takes two vec4fixed args", crate::diag::cur_pos()));
            }
            for a in args {
                let vt = expr_type(a, env, f, r)?;
                if vt != VT::Vec4Fixed {
                    return Err(format!("line {}: v4fdot needs vec4fixed operands, got {:?}", crate::diag::cur_pos(), vt));
                }
            }
            Ok(VT::Fixed)
        }
        "fixed" => {
            if args.len() != 1 {
                return Err(format!("line {}: fixed() takes one argument", crate::diag::cur_pos()));
            }
            let vt = expr_type(&args[0], env, f, r)?;
            match vt {
                // v23.1: f64 -> fixed (F642FIX, RNE + saturate)
                VT::Int | VT::Fixed | VT::F32 | VT::F64 => Ok(VT::Fixed),
                // F5c: i64 -> fixed via I642F64 (exact in range) + F642FIX
                // (RNE, saturate). No double rounding: all i64 values near
                // the Q24.8 limits are exact in f64.
                VT::I64 => Ok(VT::Fixed),
                _ => Err(format!("line {}: fixed() needs int/fixed/f32/f64/i64, got {:?}", crate::diag::cur_pos(), vt)),
            }
        }
        "int" => {
            if args.len() != 1 {
                return Err(format!("line {}: int() takes one argument", crate::diag::cur_pos()));
            }
            let vt = expr_type(&args[0], env, f, r)?;
            match vt {
                // v23.1: f64 -> int (F642I, truncate toward zero, saturate)
                VT::Int | VT::Fixed | VT::F32 | VT::F64 => Ok(VT::Int),
                // v54: i64/u64 -> int (I642I, the low 32 bits — the wrap
                // convention)
                VT::I64 | VT::U64 => Ok(VT::Int),
                _ => Err(format!("line {}: int() needs int/fixed/f32/f64/i64/u64, got {:?}", crate::diag::cur_pos(), vt)),
            }
        }
        "rand" => {
            if args.len() != 1 {
                return Err(format!("line {}: rand() takes one int argument", crate::diag::cur_pos()));
            }
            let vt = expr_type(&args[0], env, f, r)?;
            if vt != VT::Int {
                return Err(format!("line {}: rand() needs int argument, got {:?}", crate::diag::cur_pos(), vt));
            }
            Ok(VT::Int)
        }
        // v24 plane split: asset(i) — word i of the embedded/host-fed asset
        // plane. Int -> Int; PURE (the plane is load-time constant content,
        // never per-frame state). Past-extent reads soft-land to 0.
        "asset" => {
            if args.len() != 1 {
                return Err(format!("line {}: asset() takes one int word index", crate::diag::cur_pos()));
            }
            let vt = expr_type(&args[0], env, f, r)?;
            if vt != VT::Int {
                return Err(format!("line {}: asset() needs int word index, got {:?}", crate::diag::cur_pos(), vt));
            }
            Ok(VT::Int)
        }
        "anim" => {
            if args.len() != 2 || !matches!(args[0], Expr::Atom(_)) {
                return Err(format!("line {}: anim(#atom, t) takes an atom and an int", crate::diag::cur_pos()));
            }
            if let Expr::Atom(a) = &args[0] {
                r.domain_pos(r.anim_atoms, *a, "anim")?;
            }
            let vt = expr_type(&args[1], env, f, r)?;
            if vt != VT::Int {
                return Err(format!("line {}: anim() t argument must be int, got {:?}", crate::diag::cur_pos(), vt));
            }
            Ok(VT::Fixed)
        }
        "count" => {
            if args.len() != 1 {
                return Err(format!("line {}: count(Entity) takes one entity name", crate::diag::cur_pos()));
            }
            match &args[0] {
                Expr::Ident(ent) => {
                    if r.ent_index.contains_key(ent) { Ok(VT::Int) }
                    else { Err(format!("line {}: count() needs an entity type, got '{}'", crate::diag::cur_pos(), ent)) }
                }
                _ => Err(format!("line {}: count() needs an entity type name", crate::diag::cur_pos())),
            }
        }
        // v20 AGGREGATES (LINQ Sum/Min/Max): sum(Type, field), fmin/fmax.
        // One engine-side scan opcode — no per-entity VM dispatch. Empty
        // sets: sum 0, min 0x7FFFFFFF, max -2147483648 (the dist_nearest
        // sentinel convention).
        "sum" | "fmin" | "fmax" => {
            if args.len() != 2 {
                return Err(format!("line {}: {}(Entity, field) takes an entity name and a field name", crate::diag::cur_pos(), name));
            }
            let (ent, fld) = match (&args[0], &args[1]) {
                (Expr::Ident(e), Expr::Ident(fl)) => (e, fl),
                _ => return Err(format!("line {}: {}() needs literal names: {}(Entity, field)", crate::diag::cur_pos(), name, name)),
            };
            if env.iter().any(|(n, _)| n == ent) {
                return Err(format!("line {}: '{}' is shadowed by a local — {}() needs the entity type name", crate::diag::cur_pos(), ent, name));
            }
            let ei = *r.ent_index.get(ent)
                .ok_or_else(|| format!("line {}: {}() needs an entity type, got '{}'", crate::diag::cur_pos(), name, ent))?;
            let fvt = r.entities[ei].fields.iter().find(|x| &x.name == fld)
                .ok_or_else(|| format!("line {}: entity {} has no field '{}'", crate::diag::cur_pos(), ent, fld))?;
            super::check_field_privacy(
                &crate::diag::cur_pos(), &r.entities[ei].name, &r.entities[ei].ns,
                fld, fvt.private, f)?;
            let fvt = fvt.vt;
            match fvt {
                VT::Fixed | VT::Int => Ok(fvt),
                _ => Err(format!("line {}: {}() needs a numeric field, '{}' is {:?}", crate::diag::cur_pos(), name, fld, fvt)),
            }
        }
        // v20 POOLS: plen(P) -> int (live rows), pfull(P) -> bool (count == cap).
        // The name must be an unshadowed POOL — a local hiding it is an error.
        "plen" | "pfull" => {
            if args.len() != 1 {
                return Err(format!("line {}: {}(Pool) takes one pool name", crate::diag::cur_pos(), name));
            }
            match &args[0] {
                Expr::Ident(pn) => {
                    if env.iter().any(|(n, _)| n == pn) {
                        return Err(format!("line {}: '{}' is shadowed by a local here — {}() needs the pool name",
                            crate::diag::cur_pos(), pn, name));
                    }
                    if r.pool_index.contains_key(pn) {
                        Ok(if name == "plen" { VT::Int } else { VT::Bool })
                    } else {
                        Err(format!("line {}: {}() needs a pool type, got '{}'", crate::diag::cur_pos(), name, pn))
                    }
                }
                _ => Err(format!("line {}: {}() needs a pool type name", crate::diag::cur_pos(), name)),
            }
        }
        // v21 DICTS: mget(D, k) -> the stored value (0 if absent — the cell
        // convention), mlen(D) -> live entry count (int).
        "mget" => {
            if args.len() != 2 || !matches!(&args[0], Expr::Ident(_)) {
                return Err(format!("line {}: mget(D, key) takes a dict name and a key", crate::diag::cur_pos()));
            }
            if let Expr::Ident(d) = &args[0] {
                if env.iter().any(|(n, _)| n == d) {
                    return Err(format!("line {}: '{}' is shadowed by a local — mget() needs the dict name", crate::diag::cur_pos(), d));
                }
                if !r.dict_index.contains_key(d) {
                    return Err(format!("line {}: mget of unknown dict '{}' (dict {} (N))", crate::diag::cur_pos(), d, d));
                }
            }
            let kvt = expr_type(&args[1], env, f, r)?;
            if !matches!(kvt, VT::Fixed | VT::Int) {
                return Err(format!("line {}: mget key must be int or fixed, got {:?}", crate::diag::cur_pos(), kvt));
            }
            Ok(VT::Int) // raw cell: the game chooses the read type (like saved())
        }
        "mlen" => {
            if args.len() != 1 || !matches!(&args[0], Expr::Ident(_)) {
                return Err(format!("line {}: mlen(D) takes one dict name", crate::diag::cur_pos()));
            }
            if let Expr::Ident(d) = &args[0] {
                if env.iter().any(|(n, _)| n == d) {
                    return Err(format!("line {}: '{}' is shadowed by a local — mlen() needs the dict name", crate::diag::cur_pos(), d));
                }
                if !r.dict_index.contains_key(d) {
                    return Err(format!("line {}: mlen of unknown dict '{}'", crate::diag::cur_pos(), d));
                }
            }
            Ok(VT::Int)
        }
        // v22 NOISE (C# Mathf.PerlinNoise / UE noise nodes): noise1(t) and
        // noise2(x, y) -> Q24.8 in [0, 1.0). A splitmix32 hash lattice with
        // quintic-smooth interpolation — deterministic, zero tables, the
        // same fixed-point math as everything else.
        "noise1" => {
            if args.len() != 1 {
                return Err(format!("line {}: noise1(t) takes one arg (fixed or int)", crate::diag::cur_pos()));
            }
            let vt = expr_type(&args[0], env, f, r)?;
            if !matches!(vt, VT::Fixed | VT::Int) {
                return Err(format!("line {}: noise1 arg must be fixed or int, got {:?}", crate::diag::cur_pos(), vt));
            }
            Ok(VT::Fixed)
        }
        "noise2" => {
            if args.len() != 2 {
                return Err(format!("line {}: noise2(x, y) takes two args (fixed or int)", crate::diag::cur_pos()));
            }
            for a in args.iter() {
                let vt = expr_type(a, env, f, r)?;
                if !matches!(vt, VT::Fixed | VT::Int) {
                    return Err(format!("line {}: noise2 args must be fixed or int, got {:?}", crate::diag::cur_pos(), vt));
                }
            }
            Ok(VT::Fixed)
        }
        // v22 DICT ITERATION (C# foreach over Dictionary / C++ iterator):
        // mnext(D, cursor) -> the next live key in SLOT order (int; -1 when
        // exhausted). mnextv() -> that entry's value; mnextc() -> the cursor
        // to feed back. The canonical loop:
        //   let k = mnext(D, 0);
        //   while (k != -1) { ... mnextv() ...; k = mnext(D, mnextc()); }
        // Do NOT mdel inside the loop (backward-shift moves entries behind
        // the cursor) — the C# enumerator throws; LILA documents it.
        "mnext" => {
            if args.len() != 2 || !matches!(&args[0], Expr::Ident(_)) {
                return Err(format!("line {}: mnext(D, cursor) takes a dict name and a cursor (start at 0)", crate::diag::cur_pos()));
            }
            if let Expr::Ident(d) = &args[0] {
                if env.iter().any(|(n, _)| n == d) {
                    return Err(format!("line {}: '{}' is shadowed by a local — mnext() needs the dict name", crate::diag::cur_pos(), d));
                }
                if !r.dict_index.contains_key(d) {
                    return Err(format!("line {}: mnext of unknown dict '{}'", crate::diag::cur_pos(), d));
                }
            }
            let cvt = expr_type(&args[1], env, f, r)?;
            if !matches!(cvt, VT::Int) {
                return Err(format!("line {}: mnext cursor must be int (from mnextc() or 0), got {:?}", crate::diag::cur_pos(), cvt));
            }
            Ok(VT::Int)
        }
        "mnextv" | "mnextc" => {
            if !args.is_empty() {
                return Err(format!("line {}: {}() takes no args (reads the last mnext result)", crate::diag::cur_pos(), name));
            }
            Ok(VT::Int)
        }
        // v22 QUEUES/STACKS (C# Queue<T>.Dequeue / Stack<T>.Pop): qpop(Q) ->
        // the oldest entry (0 when empty, the cell convention); spop(S) ->
        // the newest; qlen/slen -> entry counts; speek(S) -> the top
        // without popping. Q/S are the queue/stack decls' hidden arrays.
        "qpop" | "qlen" | "spop" | "slen" | "speek" => {
            if args.len() != 1 || !matches!(&args[0], Expr::Ident(_)) {
                return Err(format!("line {}: {}(Q) takes one queue/stack name", crate::diag::cur_pos(), name));
            }
            if let Expr::Ident(a) = &args[0] {
                if env.iter().any(|(n, _)| n == a) {
                    return Err(format!("line {}: '{}' is shadowed by a local — {}() needs the queue/stack name", crate::diag::cur_pos(), a, name));
                }
                if !r.arr_index.contains_key(&(GLOBAL_ENT, a.clone())) {
                    return Err(format!("line {}: {} of unknown queue/stack '{}' (declare `{} (N)` at top level)", crate::diag::cur_pos(), name, a,
                        if name.starts_with('q') { "queue" } else { "stack" }));
                }
            }
            Ok(VT::Int)
        }
        // v22 ARRAY QUERIES: afind(A, val) -> first index or -1
        // (Array.IndexOf); acount(A, val) -> match count over the array.
        "afind" | "acount" => {
            if args.len() != 2 || !matches!(&args[0], Expr::Ident(_)) {
                return Err(format!("line {}: {}(arr, val) takes a global array name and a value", crate::diag::cur_pos(), name));
            }
            if let Expr::Ident(a) = &args[0] {
                if !r.arr_index.contains_key(&(GLOBAL_ENT, a.clone())) {
                    return Err(format!("line {}: {} of unknown global array '{}'", crate::diag::cur_pos(), name, a));
                }
            }
            let vvt = expr_type(&args[1], env, f, r)?;
            if !matches!(vvt, VT::Fixed | VT::Int | VT::Bool | VT::Ang | VT::F32) {
                return Err(format!("line {}: {} value must be a scalar, got {:?}", crate::diag::cur_pos(), name, vvt));
            }
            Ok(VT::Int)
        }
        // v21 ENGINE: frame() -> the 60Hz frame counter (int, wraps u32 at
        // ~2.27 years of continuous play). Time.frameCount, LILA way: a page-0
        // register read — snapshot/rewind-safe for free.
        "frame" => {
            if !args.is_empty() {
                return Err(format!("line {}: frame() takes no args (the 60Hz counter, page-0 register)", crate::diag::cur_pos()));
            }
            Ok(VT::Int)
        }
        // v21 QUERIES: ray(grid, gw, gh, x, y, ang, maxd) -> Q24.8 distance
        // to the first solid cell (nonzero) along the ray; 0x7FFFFFFF if none
        // within maxd. rayx()/rayy() read back the hit CELL coords (int).
        // Deterministic fixed-point Amanatides-Woo DDA, engine-side.
        "ray" => {
            if args.len() != 7 {
                return Err(format!("line {}: ray(grid, gw, gh, x, y, ang, maxd) takes seven args", crate::diag::cur_pos()));
            }
            match &args[0] {
                Expr::Ident(g) => {
                    if r.arr_index.get(&(GLOBAL_ENT, g.clone())).is_none_or(|&i| r.arrays[i].ent != GLOBAL_ENT) {
                        return Err(format!("line {}: ray grid '{}' is not a global array (grids are shared)", crate::diag::cur_pos(), g));
                    }
                }
                _ => return Err(format!("line {}: ray grid must be an array name", crate::diag::cur_pos())),
            }
            for (i, a) in args.iter().enumerate().take(3).skip(1) {
                let vt = expr_type(a, env, f, r)?;
                if vt != VT::Int {
                    return Err(format!("line {}: ray arg {} (gw/gh) must be int, got {:?}", crate::diag::cur_pos(), i + 1, vt));
                }
            }
            for (i, a) in args.iter().enumerate().take(5).skip(3) {
                let vt = expr_type(a, env, f, r)?;
                if !matches!(vt, VT::Fixed | VT::Int) {
                    return Err(format!("line {}: ray arg {} (x/y) must be fixed or int, got {:?}", crate::diag::cur_pos(), i + 1, vt));
                }
            }
            match expr_type(&args[5], env, f, r)? {
                VT::Ang => {}
                VT::Int => {
                    if !matches!(&args[5], Expr::IntLit(_)) {
                        return Err(format!("line {}: ray ang must be ang-typed (or an int literal); use ang()", crate::diag::cur_pos()));
                    }
                }
                vt => return Err(format!("line {}: ray ang must be ang, got {:?}", crate::diag::cur_pos(), vt)),
            }
            let vt = expr_type(&args[6], env, f, r)?;
            if !matches!(vt, VT::Fixed | VT::Int) {
                return Err(format!("line {}: ray maxd must be fixed or int, got {:?}", crate::diag::cur_pos(), vt));
            }
            Ok(VT::Fixed)
        }
        "rayx" | "rayy" => {
            if !args.is_empty() {
                return Err(format!("line {}: {}() takes no args (reads the last ray stash)", crate::diag::cur_pos(), name));
            }
            Ok(VT::Int)
        }
        // v21 NAVIGATION: astar(grid, gw, gh, path, sx, sy, tx, ty) -> int
        // waypoint count written into the path array ((x, y) int cell pairs,
        // start-adjacent first); -1 = unreachable, -2 = grid too large. The
        // engine-side planner is a deterministic binary-heap A* (tie-breaks
        // by node index — bit-exact on every runtime).
        "astar" => {
            if args.len() != 8 {
                return Err(format!("line {}: astar(grid, gw, gh, path, sx, sy, tx, ty) takes eight args", crate::diag::cur_pos()));
            }
            for (ai, what) in [(0usize, "grid"), (3usize, "path")] {
                match &args[ai] {
                    Expr::Ident(g) => {
                        if r.arr_index.get(&(GLOBAL_ENT, g.clone())).is_none_or(|&i| r.arrays[i].ent != GLOBAL_ENT) {
                            return Err(format!("line {}: astar {} '{}' is not a global array", crate::diag::cur_pos(), what, g));
                        }
                    }
                    _ => return Err(format!("line {}: astar {} must be an array name", crate::diag::cur_pos(), what)),
                }
            }
            for (i, a) in args.iter().enumerate() {
                if i == 0 || i == 3 { continue; }
                let vt = expr_type(a, env, f, r)?;
                if vt != VT::Int {
                    return Err(format!("line {}: astar arg {} must be int, got {:?}", crate::diag::cur_pos(), i + 1, vt));
                }
            }
            Ok(VT::Int)
        }
        // v21 MATHF: the System.MathF / Unity Mathf parity set — all lower
        // to existing opcodes (pure arithmetic; opt::select may still fuse).
        // floor/ceil/round: Q24.8 grid ops (mask / bias+mask). sign: -1/0/+1.
        "floor" | "ceil" | "round" => {
            if args.len() != 1 {
                return Err(format!("line {}: {}(x) takes one arg", crate::diag::cur_pos(), name));
            }
            let vt = expr_type(&args[0], env, f, r)?;
            if vt != VT::Fixed {
                return Err(format!("line {}: {} needs a fixed arg (ints are already {}ed), got {:?}", crate::diag::cur_pos(), name, name, vt));
            }
            Ok(VT::Fixed)
        }
        "sign" => {
            if args.len() != 1 {
                return Err(format!("line {}: sign(x) takes one arg", crate::diag::cur_pos()));
            }
            let vt = expr_type(&args[0], env, f, r)?;
            if !matches!(vt, VT::Fixed | VT::Int) {
                return Err(format!("line {}: sign needs int or fixed, got {:?}", crate::diag::cur_pos(), vt));
            }
            Ok(vt)
        }
        // smoothstep(e0, e1, x) -> fixed: the 3t^2-2t^3 hermite ease.
        "smoothstep" => {
            if args.len() != 3 {
                return Err(format!("line {}: smoothstep(e0, e1, x) takes three args", crate::diag::cur_pos()));
            }
            for (i, a) in args.iter().enumerate() {
                let vt = expr_type(a, env, f, r)?;
                if !matches!(vt, VT::Fixed | VT::Int) {
                    return Err(format!("line {}: smoothstep arg {} must be int or fixed, got {:?}", crate::diag::cur_pos(), i + 1, vt));
                }
            }
            Ok(VT::Fixed)
        }
        // move_to(cur, target, max_delta) -> fixed: Unity MoveTowards — step
        // cur toward target by at most max_delta. Works on angles too via
        // lerp_ang + delta_ang; this is the linear form.
        "move_to" => {
            if args.len() != 3 {
                return Err(format!("line {}: move_to(cur, target, max_delta) takes three args", crate::diag::cur_pos()));
            }
            for (i, a) in args.iter().enumerate() {
                let vt = expr_type(a, env, f, r)?;
                if !matches!(vt, VT::Fixed | VT::Int) {
                    return Err(format!("line {}: move_to arg {} must be int or fixed, got {:?}", crate::diag::cur_pos(), i + 1, vt));
                }
            }
            Ok(VT::Fixed)
        }
        // repeat(t, len) / pingpong(t, len): Unity Mathf.Repeat / PingPong —
        // t - floor(t/len)*len (true modulo, negative-safe) and the triangle
        // fold len - |repeat(t, 2len) - len|.
        "repeat" | "pingpong" => {
            if args.len() != 2 {
                return Err(format!("line {}: {}(t, len) takes two args", crate::diag::cur_pos(), name));
            }
            for (i, a) in args.iter().enumerate() {
                let vt = expr_type(a, env, f, r)?;
                if !matches!(vt, VT::Fixed | VT::Int) {
                    return Err(format!("line {}: {} arg {} must be int or fixed, got {:?}", crate::diag::cur_pos(), name, i + 1, vt));
                }
            }
            Ok(VT::Fixed)
        }
        // delta_ang(a, b) -> ang: Unity DeltaAngle — the SIGNED smallest
        // rotation from a to b (-2048..2047 ang units), wrap-correct.
        "delta_ang" => {
            if args.len() != 2 {
                return Err(format!("line {}: delta_ang(a, b) takes two ang args", crate::diag::cur_pos()));
            }
            for (i, a) in args.iter().enumerate() {
                match expr_type(a, env, f, r)? {
                    VT::Ang => {}
                    VT::Int => {
                        if !matches!(a, Expr::IntLit(_)) {
                            return Err(format!("line {}: delta_ang arg {} must be ang-typed (or an int literal); use ang()", crate::diag::cur_pos(), i + 1));
                        }
                    }
                    vt => return Err(format!("line {}: delta_ang arg {} must be ang, got {:?}", crate::diag::cur_pos(), i + 1, vt)),
                }
            }
            Ok(VT::Ang)
        }
        // lerp_ang(a, b, t) -> ang: wrap-aware angular lerp (turret aim).
        "lerp_ang" => {
            if args.len() != 3 {
                return Err(format!("line {}: lerp_ang(a, b, t) takes three args", crate::diag::cur_pos()));
            }
            for (i, a) in args.iter().enumerate().take(2) {
                match expr_type(a, env, f, r)? {
                    VT::Ang => {}
                    VT::Int => {
                        if !matches!(a, Expr::IntLit(_)) {
                            return Err(format!("line {}: lerp_ang arg {} must be ang-typed (or an int literal); use ang()", crate::diag::cur_pos(), i + 1));
                        }
                    }
                    vt => return Err(format!("line {}: lerp_ang arg {} must be ang, got {:?}", crate::diag::cur_pos(), i + 1, vt)),
                }
            }
            let vt = expr_type(&args[2], env, f, r)?;
            if !matches!(vt, VT::Fixed | VT::Int) {
                return Err(format!("line {}: lerp_ang t must be int or fixed (0.0..1.0), got {:?}", crate::diag::cur_pos(), vt));
            }
            Ok(VT::Ang)
        }
        // damp(cur, target, rate) -> fixed: Unity SmoothDamp-lite — the
        // frame-rate-independent exponential approach. rate is a LITERAL
        // (per-second); the compiler bakes k = 1 - e^(-rate/60) into the
        // constant pool (the decay kernel is build-time math, never runtime).
        "damp" => {
            if args.len() != 3 {
                return Err(format!("line {}: damp(cur, target, rate) takes three args", crate::diag::cur_pos()));
            }
            for (i, a) in args.iter().enumerate().take(2) {
                let vt = expr_type(a, env, f, r)?;
                if !matches!(vt, VT::Fixed | VT::Int) {
                    return Err(format!("line {}: damp arg {} must be int or fixed, got {:?}", crate::diag::cur_pos(), i + 1, vt));
                }
            }
            match &args[2] {
                Expr::FixLit(_) | Expr::IntLit(_) => {}
                _ => return Err(format!("line {}: damp rate must be a LITERAL (per-second) — the compiler bakes 1-e^(-rate/60) into the constant pool", crate::diag::cur_pos())),
            }
            Ok(VT::Fixed)
        }
        // v7: SRAM persistence. save(ix, v) stores the RAW 32-bit value;
        // saved(ix) reads it back as int, savedf(ix) as fixed — the game
        // chooses the type at READ time (raw bits, no conversion emitted).
        "saved" | "savedf" => {
            if args.len() != 1 {
                return Err(format!("line {}: {}(ix) takes one int slot index (0..63)", crate::diag::cur_pos(), name));
            }
            let vt = expr_type(&args[0], env, f, r)?;
            if vt != VT::Int {
                return Err(format!("line {}: {}() slot index must be int, got {:?}", crate::diag::cur_pos(), name, vt));
            }
            Ok(if name == "savedf" { VT::Fixed } else { VT::Int })
        }
        // v7: distance in Q24.8 — computed in i64 internally, so it cannot
        // overflow the way hand-written dx*dx + dy*dy does in big worlds.
        "dist" => {
            if args.len() != 4 {
                return Err(format!("line {}: dist(x1, y1, x2, y2) takes four args", crate::diag::cur_pos()));
            }
            for (i, a) in args.iter().enumerate() {
                let vt = expr_type(a, env, f, r)?;
                if !matches!(vt, VT::Fixed | VT::Int) {
                    return Err(format!("line {}: dist arg {} must be fixed or int, got {:?}", crate::diag::cur_pos(), i + 1, vt));
                }
            }
            Ok(VT::Fixed)
        }
        // v7: screen-convention aim angle (0 = up, clockwise) of the vector
        // (dx, dy) — integer CORDIC, deterministic on both runtimes.
        "atan2" => {
            if args.len() != 2 {
                return Err(format!("line {}: atan2(dy, dx) takes two args", crate::diag::cur_pos()));
            }
            for (i, a) in args.iter().enumerate() {
                let vt = expr_type(a, env, f, r)?;
                if !matches!(vt, VT::Fixed | VT::Int) {
                    return Err(format!("line {}: atan2 arg {} must be fixed or int, got {:?}", crate::diag::cur_pos(), i + 1, vt));
                }
            }
            Ok(VT::Ang)
        }
        // v90: ANGLE -> RADIANS (Q24.8). The deliberate conversion when a
        // plain number is needed from an angle (atan2's result, say): 4096
        // ang units = 2*pi radians. Nothing silent — a Fixed context rejects
        // an Ang value, and this is the named way out.
        "rad" => {
            if args.len() != 1 {
                return Err(format!("line {}: rad(angle) takes one argument", crate::diag::cur_pos()));
            }
            let vt = expr_type(&args[0], env, f, r)?;
            if vt != VT::Ang {
                return Err(format!(
                    "line {}: rad() needs an angle (an ang such as atan2(dy, dx)), got {:?} — wrap raw units with ang(x)",
                    crate::diag::cur_pos(), vt));
            }
            Ok(VT::Fixed)
        }
        // Slice D1: start a mixer voice, returning its id (-1 if busy/bad).
        "audio_play" => {
            if args.len() != 4 {
                return Err(format!("line {}: audio_play(sample, gain, pan, loop) takes four args", crate::diag::cur_pos()));
            }
            for (i, a) in args.iter().enumerate() {
                let vt = expr_type(a, env, f, r)?;
                if !matches!(vt, VT::Fixed | VT::Int) {
                    return Err(format!("line {}: audio_play arg {} must be fixed or int, got {:?}", crate::diag::cur_pos(), i + 1, vt));
                }
            }
            Ok(VT::Int)
        }
        // Slice D2: start a positional mixer voice (x, y, z Q24.8 raw).
        "audio_play_at" => {
            if args.len() != 8 {
                return Err(format!("line {}: audio_play_at(sample, gain, pan, loop, x, y, z, occlude) takes eight args", crate::diag::cur_pos()));
            }
            for (i, a) in args.iter().enumerate() {
                let vt = expr_type(a, env, f, r)?;
                if !matches!(vt, VT::Fixed | VT::Int) {
                    return Err(format!("line {}: audio_play_at arg {} must be fixed or int, got {:?}", crate::diag::cur_pos(), i + 1, vt));
                }
            }
            Ok(VT::Int)
        }
        // A2: 3D collision world expression queries
        "phys_overlap" => {
            if args.len() != 4 {
                return Err(format!("line {}: phys_overlap(cx, cy, cz, r) takes four args", crate::diag::cur_pos()));
            }
            for (i, a) in args.iter().enumerate() {
                let vt = expr_type(a, env, f, r)?;
                if vt != VT::F32 {
                    return Err(format!("line {}: phys_overlap arg {} must be f32, got {:?} (use an f-suffixed literal or f32(x))", crate::diag::cur_pos(), i + 1, vt));
                }
            }
            Ok(VT::Int)
        }
        "phys_ray" => {
            if args.len() != 7 {
                return Err(format!("line {}: phys_ray(ox, oy, oz, dx, dy, dz, maxd) takes seven args", crate::diag::cur_pos()));
            }
            for (i, a) in args.iter().enumerate() {
                let vt = expr_type(a, env, f, r)?;
                if vt != VT::F32 {
                    return Err(format!("line {}: phys_ray arg {} must be f32, got {:?} (use an f-suffixed literal or f32(x))", crate::diag::cur_pos(), i + 1, vt));
                }
            }
            Ok(VT::F32)
        }
        "phys_status" => {
            if !args.is_empty() {
                return Err(format!("line {}: phys_status() takes no args", crate::diag::cur_pos()));
            }
            Ok(VT::Int)
        }
        "phys_add_joint" => {
            if args.len() != 18 {
                return Err(format!("line {}: phys_add_joint takes 18 args", crate::diag::cur_pos()));
            }
            for i in 0..3 {
                let vt = expr_type(&args[i], env, f, r)?;
                if vt != VT::Int {
                    return Err(format!("line {}: phys_add_joint arg {} must be int, got {:?}", crate::diag::cur_pos(), i + 1, vt));
                }
            }
            for i in 3..18 {
                let vt = expr_type(&args[i], env, f, r)?;
                if vt != VT::F32 {
                    return Err(format!("line {}: phys_add_joint arg {} must be f32, got {:?}", crate::diag::cur_pos(), i + 1, vt));
                }
            }
            Ok(VT::Int)
        }
        "phys_joint_read" | "phys_trigger_read" => {
            if args.len() != 3 {
                return Err(format!("line {}: {} takes 3 args (id, out_array, offset)", crate::diag::cur_pos(), name));
            }
            for i in [0usize, 2] {
                let vt = expr_type(&args[i], env, f, r)?;
                if vt != VT::Int {
                    return Err(format!("line {}: {} arg {} must be int, got {:?}", crate::diag::cur_pos(), name, i + 1, vt));
                }
            }
            let oname = match &args[1] {
                Expr::Ident(n) => n.clone(),
                _ => return Err(format!("line {}: {} output must be a global array name", crate::diag::cur_pos(), name)),
            };
            if !r.arr_index.contains_key(&(crate::checker::GLOBAL_ENT, oname.clone())) {
                return Err(format!("line {}: {} output '{}' is not a global array", crate::diag::cur_pos(), name, oname));
            }
            Ok(VT::Int)
        }
        "phys_add_trigger" => {
            if args.len() != 6 {
                return Err(format!("line {}: phys_add_trigger(cx, cy, cz, hx, hy, hz) takes six f32 args", crate::diag::cur_pos()));
            }
            for (i, a) in args.iter().enumerate() {
                let vt = expr_type(a, env, f, r)?;
                if vt != VT::F32 {
                    return Err(format!("line {}: phys_add_trigger arg {} must be f32, got {:?}", crate::diag::cur_pos(), i + 1, vt));
                }
            }
            Ok(VT::Int)
        }
        "phys_add_body" => {
            let n = args.len();
            let (scalar_idxs, rotor_idx, off_idx): (Vec<usize>, Option<usize>, Option<usize>) = match n {
                7 => ((0..=6).collect(), None, None),       // sphere: c3 r mass rest fric
                9 => ((0..=8).collect(), None, None),       // aabb: c3 h3 mass rest fric
                10 => ((0..=9).collect(), None, None),      // capsule: a3 b3 r mass rest fric
                11 => (vec![0, 1, 2, 3, 4, 5, 8, 9, 10], Some(6), Some(7)), // box
                _ => return Err(format!("line {}: phys_add_body expects sphere (7), aabb (9), capsule (10) or box (11) args, got {}", crate::diag::cur_pos(), n)),
            };
            for i in scalar_idxs {
                let vt = expr_type(&args[i], env, f, r)?;
                if vt != VT::F32 {
                    return Err(format!("line {}: phys_add_body arg {} must be f32, got {:?} (use an f-suffixed literal or f32(x))", crate::diag::cur_pos(), i + 1, vt));
                }
            }
            if let Some(ri) = rotor_idx {
                let qname = match &args[ri] {
                    Expr::Ident(name) => name.clone(),
                    _ => return Err(format!("line {}: phys_add_body rotor must be a global array name", crate::diag::cur_pos())),
                };
                if !r.arr_index.contains_key(&(crate::checker::GLOBAL_ENT, qname.clone())) {
                    return Err(format!("line {}: phys_add_body rotor '{}' is not a global array", crate::diag::cur_pos(), qname));
                }
                if let Some(oi) = off_idx {
                    let vt = expr_type(&args[oi], env, f, r)?;
                    if vt != VT::Int {
                        return Err(format!("line {}: phys_add_body rotor offset must be int, got {:?}", crate::diag::cur_pos(), vt));
                    }
                }
            }
            Ok(VT::Int)
        }
        "phys_step" => {
            if args.len() != 1 {
                return Err(format!("line {}: phys_step(dt) takes one f32 arg", crate::diag::cur_pos()));
            }
            let vt = expr_type(&args[0], env, f, r)?;
            if vt != VT::F32 {
                return Err(format!("line {}: phys_step dt must be f32, got {:?} (use an f-suffixed literal or f32(x))", crate::diag::cur_pos(), vt));
            }
            Ok(VT::Int)
        }
        "phys_body_grounded" => {
            if args.len() != 1 {
                return Err(format!("line {}: phys_body_grounded(id) takes one int arg", crate::diag::cur_pos()));
            }
            let vt = expr_type(&args[0], env, f, r)?;
            if vt != VT::Int {
                return Err(format!("line {}: phys_body_grounded id must be int, got {:?}", crate::diag::cur_pos(), vt));
            }
            Ok(VT::Int)
        }
        "nav_load" => {
            if args.len() != 11 {
                return Err(format!("line {}: nav_load takes 11 args", crate::diag::cur_pos()));
            }
            for i in [0usize, 1, 8] {
                let vt = expr_type(&args[i], env, f, r)?;
                if vt != VT::Int {
                    return Err(format!("line {}: nav_load arg {} must be int, got {:?}", crate::diag::cur_pos(), i + 1, vt));
                }
            }
            for i in 2..8 {
                let vt = expr_type(&args[i], env, f, r)?;
                if !matches!(vt, VT::Fixed | VT::Int) {
                    return Err(format!("line {}: nav_load arg {} must be fixed, got {:?}", crate::diag::cur_pos(), i + 1, vt));
                }
            }
            for ai in [9usize, 10] {
                match &args[ai] {
                    Expr::Ident(g) => {
                        if r.arr_index.get(&(crate::checker::GLOBAL_ENT, g.clone())).is_none_or(|&i| r.arrays[i].ent != crate::checker::GLOBAL_ENT) {
                            return Err(format!("line {}: nav_load arg {} must be a global array", crate::diag::cur_pos(), ai + 1));
                        }
                    }
                    _ => return Err(format!("line {}: nav_load arg {} must be a global array name", crate::diag::cur_pos(), ai + 1)),
                }
            }
            Ok(VT::Int)
        }
        "nav_agent_init" | "nav_set_goal" => {
            if args.len() != 3 {
                return Err(format!("line {}: {} takes 3 args (id, x, z)", crate::diag::cur_pos(), name));
            }
            let vt = expr_type(&args[0], env, f, r)?;
            if vt != VT::Int {
                return Err(format!("line {}: {} id must be int, got {:?}", crate::diag::cur_pos(), name, vt));
            }
            for i in [1usize, 2] {
                let vt = expr_type(&args[i], env, f, r)?;
                if vt != VT::Fixed && vt != VT::Int {
                    return Err(format!("line {}: {} arg {} must be fixed, got {:?}", crate::diag::cur_pos(), name, i + 1, vt));
                }
            }
            Ok(VT::Int)
        }
        "nav_path_len" => {
            if args.len() != 1 {
                return Err(format!("line {}: nav_path_len(id) takes one int arg", crate::diag::cur_pos()));
            }
            let vt = expr_type(&args[0], env, f, r)?;
            if vt != VT::Int {
                return Err(format!("line {}: nav_path_len id must be int, got {:?}", crate::diag::cur_pos(), vt));
            }
            Ok(VT::Int)
        }
        "nav_agent_read" => {
            if args.len() != 2 {
                return Err(format!("line {}: nav_agent_read(id, k) takes two int args", crate::diag::cur_pos()));
            }
            for i in 0..2 {
                let vt = expr_type(&args[i], env, f, r)?;
                if vt != VT::Int {
                    return Err(format!("line {}: nav_agent_read arg {} must be int, got {:?}", crate::diag::cur_pos(), i + 1, vt));
                }
            }
            Ok(VT::Fixed)
        }
        "nav_avoid_step" => {
            if !args.is_empty() {
                return Err(format!("line {}: nav_avoid_step() takes no args", crate::diag::cur_pos()));
            }
            Ok(VT::Int)
        }
        "skel_load" => {
            if args.len() != 2 {
                return Err(format!("line {}: skel_load(data, state) takes two global arrays", crate::diag::cur_pos()));
            }
            for ai in 0..2 {
                match &args[ai] {
                    Expr::Ident(g) => {
                        if r.arr_index.get(&(crate::checker::GLOBAL_ENT, g.clone())).is_none_or(|&i| r.arrays[i].ent != crate::checker::GLOBAL_ENT) {
                            return Err(format!("line {}: skel_load arg {} must be a global array", crate::diag::cur_pos(), ai + 1));
                        }
                    }
                    _ => return Err(format!("line {}: skel_load arg {} must be a global array name", crate::diag::cur_pos(), ai + 1)),
                }
            }
            Ok(VT::Int)
        }
        "skel_step" => {
            if args.len() != 4 {
                return Err(format!("line {}: skel_step(mode, clip_a, clip_b, weight) takes 4 args", crate::diag::cur_pos()));
            }
            expr_type(&args[0], env, f, r)?;
            expr_type(&args[1], env, f, r)?;
            expr_type(&args[2], env, f, r)?;
            let wt = expr_type(&args[3], env, f, r)?;
            if !matches!(wt, VT::Fixed | VT::Int) {
                return Err(format!("line {}: skel_step weight must be fixed or int, got {:?}", crate::diag::cur_pos(), wt));
            }
            Ok(VT::Int)
        }
        "gltf_load" => {
            if args.len() != 2 {
                return Err(format!("line {}: gltf_load(data, state) takes two global arrays", crate::diag::cur_pos()));
            }
            for ai in 0..2 {
                match &args[ai] {
                    Expr::Ident(g) => {
                        if r.arr_index.get(&(crate::checker::GLOBAL_ENT, g.clone())).is_none_or(|&i| r.arrays[i].ent != crate::checker::GLOBAL_ENT) {
                            return Err(format!("line {}: gltf_load arg {} must be a global array", crate::diag::cur_pos(), ai + 1));
                        }
                    }
                    _ => return Err(format!("line {}: gltf_load arg {} must be a global array name", crate::diag::cur_pos(), ai + 1)),
                }
            }
            Ok(VT::Int)
        }
        "tile_load" => {
            if args.len() != 1 {
                return Err(format!("line {}: tile_load(data) takes one global array", crate::diag::cur_pos()));
            }
            match &args[0] {
                Expr::Ident(g) => {
                    if r.arr_index.get(&(crate::checker::GLOBAL_ENT, g.clone())).is_none_or(|&i| r.arrays[i].ent != crate::checker::GLOBAL_ENT) {
                        return Err(format!("line {}: tile_load arg must be a global array", crate::diag::cur_pos()));
                    }
                }
                _ => return Err(format!("line {}: tile_load arg must be a global array name", crate::diag::cur_pos())),
            }
            Ok(VT::Int)
        }
        "ogg_decode_load" => {
            if args.len() != 1 {
                return Err(format!("line {}: ogg_decode_load(data) takes one global array", crate::diag::cur_pos()));
            }
            match &args[0] {
                Expr::Ident(g) => {
                    if r.arr_index.get(&(crate::checker::GLOBAL_ENT, g.clone())).is_none_or(|&i| r.arrays[i].ent != crate::checker::GLOBAL_ENT) {
                        return Err(format!("line {}: ogg_decode_load arg must be a global array", crate::diag::cur_pos()));
                    }
                }
                _ => return Err(format!("line {}: ogg_decode_load arg must be a global array name", crate::diag::cur_pos())),
            }
            Ok(VT::Int)
        }
        "tile_solid_at" => {
            if args.len() != 2 {
                return Err(format!("line {}: tile_solid_at(x, y) takes two args", crate::diag::cur_pos()));
            }
            for i in 0..2 {
                let vt = expr_type(&args[i], env, f, r)?;
                if vt != VT::Fixed && vt != VT::Int {
                    return Err(format!("line {}: tile_solid_at arg {} must be fixed, got {:?}", crate::diag::cur_pos(), i + 1, vt));
                }
            }
            Ok(VT::Int)
        }
        "tile_draw" => {
            if args.len() != 3 {
                return Err(format!("line {}: tile_draw(ox, oy, rgba) takes three args", crate::diag::cur_pos()));
            }
            for i in 0..2 {
                let vt = expr_type(&args[i], env, f, r)?;
                if vt != VT::Fixed && vt != VT::Int {
                    return Err(format!("line {}: tile_draw arg {} must be fixed, got {:?}", crate::diag::cur_pos(), i + 1, vt));
                }
            }
            let vt = expr_type(&args[2], env, f, r)?;
            if vt != VT::Int {
                return Err(format!("line {}: tile_draw rgba must be int, got {:?}", crate::diag::cur_pos(), vt));
            }
            Ok(VT::Int)
        }
        "audio_clip_load" => {
            if args.len() != 2 {
                return Err(format!("line {}: audio_clip_load(clip, data) takes two args", crate::diag::cur_pos()));
            }
            let vt = expr_type(&args[0], env, f, r)?;
            if vt != VT::Int && vt != VT::Fixed {
                return Err(format!("line {}: audio_clip_load clip must be int or fixed, got {:?}", crate::diag::cur_pos(), vt));
            }
            match &args[1] {
                Expr::Ident(g) => {
                    if r.arr_index.get(&(crate::checker::GLOBAL_ENT, g.clone())).is_none_or(|&i| r.arrays[i].ent != crate::checker::GLOBAL_ENT) {
                        return Err(format!("line {}: audio_clip_load data must be a global array", crate::diag::cur_pos()));
                    }
                }
                _ => return Err(format!("line {}: audio_clip_load data must be a global array name", crate::diag::cur_pos())),
            }
            Ok(VT::Int)
        }
        "audio_bus" => {
            if args.len() != 2 {
                return Err(format!("line {}: audio_bus(bus, gain) takes two args", crate::diag::cur_pos()));
            }
            for i in 0..2 {
                let vt = expr_type(&args[i], env, f, r)?;
                if vt != VT::Fixed && vt != VT::Int {
                    return Err(format!("line {}: audio_bus arg {} must be fixed or int, got {:?}", crate::diag::cur_pos(), i + 1, vt));
                }
            }
            Ok(VT::Int)
        }
        "audio_stop" => {
            if args.len() != 1 {
                return Err(format!("line {}: audio_stop(voice) takes one arg", crate::diag::cur_pos()));
            }
            let vt = expr_type(&args[0], env, f, r)?;
            if vt != VT::Fixed && vt != VT::Int {
                return Err(format!("line {}: audio_stop voice must be fixed or int, got {:?}", crate::diag::cur_pos(), vt));
            }
            Ok(VT::Int)
        }
        "audio_fx_add" => {
            if args.len() != 4 {
                return Err(format!("line {}: audio_fx_add(bus, kind, p0, p1) takes four args", crate::diag::cur_pos()));
            }
            for i in 0..4 {
                let vt = expr_type(&args[i], env, f, r)?;
                if vt != VT::Fixed && vt != VT::Int {
                    return Err(format!("line {}: audio_fx_add arg {} must be fixed or int, got {:?}", crate::diag::cur_pos(), i + 1, vt));
                }
            }
            Ok(VT::Int)
        }
        "audio_fx_clear" => {
            if args.len() != 1 {
                return Err(format!("line {}: audio_fx_clear(bus) takes one arg", crate::diag::cur_pos()));
            }
            let vt = expr_type(&args[0], env, f, r)?;
            if vt != VT::Fixed && vt != VT::Int {
                return Err(format!("line {}: audio_fx_clear bus must be fixed or int, got {:?}", crate::diag::cur_pos(), vt));
            }
            Ok(VT::Int)
        }
        "ik_two_bone" => {
            if args.len() != 7 {
                return Err(format!("line {}: ik_two_bone(root, mid, end, tx, ty, tz, weight) takes 7 args", crate::diag::cur_pos()));
            }
            for i in 0..3 {
                let vt = expr_type(&args[i], env, f, r)?;
                if vt != VT::Int {
                    return Err(format!("line {}: ik_two_bone bone {} must be int, got {:?}", crate::diag::cur_pos(), i + 1, vt));
                }
            }
            for i in 3..7 {
                let vt = expr_type(&args[i], env, f, r)?;
                if !matches!(vt, VT::Fixed | VT::Int) {
                    return Err(format!("line {}: ik_two_bone arg {} must be fixed or int, got {:?}", crate::diag::cur_pos(), i + 1, vt));
                }
            }
            Ok(VT::Int)
        }
        // Slice 2: liblila_sim deterministic bridge.
        "sim_seed" => {
            if args.len() != 1 {
                return Err(format!("line {}: sim_seed(seed) takes one int arg", crate::diag::cur_pos()));
            }
            let vt = expr_type(&args[0], env, f, r)?;
            if vt != VT::Int {
                return Err(format!("line {}: sim_seed seed must be int, got {:?}", crate::diag::cur_pos(), vt));
            }
            Ok(VT::Int)
        }
        "sim_random" | "sim_rng_u32" | "sim_dt" | "sim_elapsed" | "sim_now_ms" => {
            if !args.is_empty() {
                return Err(format!("line {}: {}() takes no args", crate::diag::cur_pos(), name));
            }
            Ok(if name == "sim_random" || name == "sim_dt" || name == "sim_elapsed" || name == "sim_now_ms" { VT::F32 } else { VT::Int })
        }
        "sim_sin" | "sim_cos" | "sim_exp" => {
            if args.len() != 1 {
                return Err(format!("line {}: {}(x) takes one f32 arg", crate::diag::cur_pos(), name));
            }
            let vt = expr_type(&args[0], env, f, r)?;
            if vt != VT::F32 {
                return Err(format!("line {}: {} arg must be f32, got {:?}", crate::diag::cur_pos(), name, vt));
            }
            Ok(VT::F32)
        }
        "sim_atan2" | "sim_pow" => {
            if args.len() != 2 {
                return Err(format!("line {}: {}(a, b) takes two f32 args", crate::diag::cur_pos(), name));
            }
            for a in args {
                let vt = expr_type(a, env, f, r)?;
                if vt != VT::F32 {
                    return Err(format!("line {}: {} args must be f32, got {:?}", crate::diag::cur_pos(), name, vt));
                }
            }
            Ok(VT::F32)
        }
        "sim_grid_circle" | "sim_grid_box" => {
            let want = if name == "sim_grid_circle" { 6 } else { 7 };
            if args.len() != want {
                return Err(format!("line {}: {} takes {} args", crate::diag::cur_pos(), name, want));
            }
            let arr_pos = if name == "sim_grid_circle" { [0usize, 5] } else { [0usize, 6] };
            for ai in arr_pos {
                match &args[ai] {
                    Expr::Ident(g) => {
                        if r.arr_index.get(&(crate::checker::GLOBAL_ENT, g.clone())).is_none_or(|&i| r.arrays[i].ent != crate::checker::GLOBAL_ENT) {
                            return Err(format!("line {}: {} array '{}' is not a global array", crate::diag::cur_pos(), name, g));
                        }
                    }
                    _ => return Err(format!("line {}: {} array arg must be a global array name", crate::diag::cur_pos(), name)),
                }
            }
            let cvt = expr_type(&args[1], env, f, r)?;
            if cvt != VT::Int {
                return Err(format!("line {}: {} count must be int, got {:?}", crate::diag::cur_pos(), name, cvt));
            }
            for i in 2..want - 1 {
                let vt = expr_type(&args[i], env, f, r)?;
                if !matches!(vt, VT::Fixed | VT::Int) {
                    return Err(format!("line {}: {} coordinate arg {} must be fixed or int, got {:?}", crate::diag::cur_pos(), name, i + 1, vt));
                }
            }
            Ok(VT::Int)
        }
        // v8 OPTIMIZER subsystem 3: swept Minkowski interval test —
        // swept_hit(ax, ay, avx, avy, bx, by, hw, hh) -> bool. Compiled to a
        // SINGLE branchless opcode (OP_SWEPT); the exact per-axis 1D solve is
        // in opt::physics's docs and unit-tested there.
        "swept_hit" => {
            if args.len() != 8 {
                return Err(format!("line {}: swept_hit(ax, ay, avx, avy, bx, by, hw, hh) takes eight args", crate::diag::cur_pos()));
            }
            for (i, a) in args.iter().enumerate() {
                let vt = expr_type(a, env, f, r)?;
                if !matches!(vt, VT::Fixed | VT::Int) {
                    return Err(format!("line {}: swept_hit arg {} must be fixed or int, got {:?}", crate::diag::cur_pos(), i + 1, vt));
                }
            }
            Ok(VT::Bool)
        }
        // ---------------- v11 3D ----------------
        // proj3(x, y, z) -> scale (Q24.8): perspective-project a world point
        // through the cam3 camera. Screen x/y are stashed; projx()/projy()
        // read them, projok() reports "in front of the camera". All fixed-
        // point integer math (deterministic on every runtime).
        "proj3" => {
            if args.len() != 3 {
                return Err(format!("line {}: proj3(x, y, z) takes three args", crate::diag::cur_pos()));
            }
            for (i, a) in args.iter().enumerate() {
                let vt = expr_type(a, env, f, r)?;
                if !matches!(vt, VT::Fixed | VT::Int) {
                    return Err(format!("line {}: proj3 arg {} must be fixed or int, got {:?}", crate::diag::cur_pos(), i + 1, vt));
                }
            }
            Ok(VT::Fixed)
        }
        "projx" | "projy" => {
            if !args.is_empty() {
                return Err(format!("line {}: {}() takes no args (reads the last proj3 stash)", crate::diag::cur_pos(), name));
            }
            Ok(VT::Fixed)
        }
        "projok" => {
            if !args.is_empty() {
                return Err(format!("line {}: projok() takes no args", crate::diag::cur_pos()));
            }
            Ok(VT::Bool)
        }
        // alen(name) / alen(e.arr) -> the array's compile-time capacity.
        "alen" => {
            if args.len() != 1 {
                return Err(format!("line {}: alen() takes one array name", crate::diag::cur_pos()));
            }
            match &args[0] {
                Expr::Ident(name) => {
                    match r.arr_index.get(&(GLOBAL_ENT, name.clone()) ) {
                        Some(id) => {
                            if r.arrays[*id].ent != GLOBAL_ENT {
                                return Err(format!("line {}: '{}' is an entity array (use alen(e.{}))", crate::diag::cur_pos(), name, name));
                            }
                            Ok(VT::Int)
                        }
                        None => Err(format!("line {}: alen(): unknown global array '{}'", crate::diag::cur_pos(), name)),
                    }
                }
                Expr::Field(inner, fname) => {
                    if !matches!(&**inner, Expr::Ident(_)) {
                        return Err(format!("line {}: alen(): array base must be a variable", crate::diag::cur_pos()));
                    }
                    let v = if let Expr::Ident(v) = &**inner { v } else { unreachable!() };
                    let ei = match env.iter().rev().find(|(n, _)| n == v).map(|(_, vt)| *vt) {
                        Some(VT::Ent(ei)) => ei,
                        _ => return Err(format!("line {}: '{}' is not an entity variable", crate::diag::cur_pos(), v)),
                    };
                    match r.arr_index.get(&(ei as u8, fname.clone())) {
                        Some(_) => Ok(VT::Int),
                        None => Err(format!("line {}: entity {} has no array '{}'", crate::diag::cur_pos(), r.entities[ei].name, fname)),
                    }
                }
                _ => Err(format!("line {}: alen() needs an array name", crate::diag::cur_pos())),
            }
        }
        // ---------------- v17: scalar math builtins ----------------
        // min/max/abs/clamp lower to branch diamonds on existing opcodes
        // (opt::select may still fuse the assignments); lerp is three fixed
        // ops. All are PURE (deterministic, no rand), each argument is
        // evaluated exactly once.
        "min" | "max" => {
            if args.len() != 2 {
                return Err(format!("line {}: {}(a, b) takes two args", crate::diag::cur_pos(), name));
            }
            let at = expr_type(&args[0], env, f, r)?;
            let bt = expr_type(&args[1], env, f, r)?;
            if !matches!(at, VT::Fixed | VT::Int) || !matches!(bt, VT::Fixed | VT::Int) {
                return Err(format!("line {}: {} needs int or fixed args, got {:?} and {:?}", crate::diag::cur_pos(), name, at, bt));
            }
            Ok(match (at, bt) {
                (VT::Fixed, _) | (_, VT::Fixed) => VT::Fixed,
                _ => VT::Int,
            })
        }
        "abs" => {
            if args.len() != 1 {
                return Err(format!("line {}: abs(x) takes one arg", crate::diag::cur_pos()));
            }
            let vt = expr_type(&args[0], env, f, r)?;
            match vt {
                VT::Fixed | VT::Int => Ok(vt),
                _ => Err(format!("line {}: abs needs int or fixed, got {:?}", crate::diag::cur_pos(), vt)),
            }
        }
        "clamp" => {
            if args.len() != 3 {
                return Err(format!("line {}: clamp(v, lo, hi) takes three args", crate::diag::cur_pos()));
            }
            let mut cls = VT::Int;
            for (i, a) in args.iter().enumerate() {
                let vt = expr_type(a, env, f, r)?;
                if !matches!(vt, VT::Fixed | VT::Int) {
                    return Err(format!("line {}: clamp arg {} must be int or fixed, got {:?}", crate::diag::cur_pos(), i + 1, vt));
                }
                if vt == VT::Fixed { cls = VT::Fixed; }
            }
            Ok(cls)
        }
        "lerp" => {
            if args.len() != 3 {
                return Err(format!("line {}: lerp(a, b, t) takes three args", crate::diag::cur_pos()));
            }
            for (i, a) in args.iter().enumerate() {
                let vt = expr_type(a, env, f, r)?;
                if !matches!(vt, VT::Fixed | VT::Int) {
                    return Err(format!("line {}: lerp arg {} must be int or fixed (t is 0.0..1.0), got {:?}", crate::diag::cur_pos(), i + 1, vt));
                }
            }
            Ok(VT::Fixed)
        }
        // ---------------- v86: the curve vocabulary ----------------
        // smoothstep(e0, e1, x): the hermite ramp s*s*(3-2s) on the
        // clamped normalized coordinate — C1 at both ends (the easing
        // curve every game leans on)
        "smoothstep" => {
            if args.len() != 3 {
                return Err(format!("line {}: smoothstep(e0, e1, x) takes three args", crate::diag::cur_pos()));
            }
            for (i, a) in args.iter().enumerate() {
                let vt = expr_type(a, env, f, r)?;
                if !matches!(vt, VT::Fixed | VT::Int) {
                    return Err(format!("line {}: smoothstep arg {} must be int or fixed, got {:?}", crate::diag::cur_pos(), i + 1, vt));
                }
            }
            Ok(VT::Fixed)
        }
        // sat(x): clamp to [0,1] — the one-everywhere ramp
        "sat" => {
            if args.len() != 1 {
                return Err(format!("line {}: sat(x) takes one arg", crate::diag::cur_pos()));
            }
            let vt = expr_type(&args[0], env, f, r)?;
            if !matches!(vt, VT::Fixed | VT::Int) {
                return Err(format!("line {}: sat needs int or fixed, got {:?}", crate::diag::cur_pos(), vt));
            }
            Ok(VT::Fixed)
        }
        // sign(x): -1/0/+1 (the ternary pair — no new opcodes)
        "sign" => {
            if args.len() != 1 {
                return Err(format!("line {}: sign(x) takes one arg", crate::diag::cur_pos()));
            }
            let vt = expr_type(&args[0], env, f, r)?;
            if !matches!(vt, VT::Fixed | VT::Int) {
                return Err(format!("line {}: sign needs int or fixed, got {:?}", crate::diag::cur_pos(), vt));
            }
            Ok(vt)
        }
        // ---------------- v17: input edge detection ----------------
        // key_pressed(#k): true only on the frame the key went down;
        // key_released(#k): true only on the frame it came back up.
        // Engine-side press/release edge registers (page 0, snapshot-safe);
        // games that use them carry a v4 .libyte (old runners reject it
        // loudly instead of silently misreading the opcode).
        "key_pressed" | "key_released" => {
            if args.len() != 1 || !matches!(args[0], Expr::Atom(_)) {
                return Err(format!("line {}: {}(#atom) takes exactly one key atom", crate::diag::cur_pos(), name));
            }
            if let Expr::Atom(a) = &args[0] {
                r.domain_pos(r.keys, *a, "key")?;
            }
            Ok(VT::Bool)
        }
        // v17: dist_nearest(x, y, EntityType) -> Q24.8 distance to the nearest
        // LIVE entity of the type (engine-side i64 scan, deterministic).
        // 0x7FFFFFFF ("infinitely far") when none are alive — compare against
        // a sane threshold or check count() first.
        "dist_nearest" => {
            if args.len() != 3 {
                return Err(format!("line {}: dist_nearest(x, y, EntityType) takes three args", crate::diag::cur_pos()));
            }
            for (i, a) in args.iter().take(2).enumerate() {
                let vt = expr_type(a, env, f, r)?;
                if !matches!(vt, VT::Fixed | VT::Int) {
                    return Err(format!("line {}: dist_nearest arg {} must be fixed or int, got {:?}", crate::diag::cur_pos(), i + 1, vt));
                }
            }
            match &args[2] {
                Expr::Ident(ent_name) => {
                    let Some(&ei) = r.ent_index.get(ent_name) else {
                        return Err(format!("line {}: dist_nearest needs an entity type, got '{}'", crate::diag::cur_pos(), ent_name));
                    };
                    // the engine reads the type's x/y typed fields — require
                    // them exactly like the compiler's own integrator does
                    let e = &r.entities[ei];
                    for need in ["x", "y"] {
                        if !e.fields.iter().any(|fl| fl.name == need && fl.vt == VT::Fixed && !fl.cold) {
                            return Err(format!("line {}: dist_nearest: entity {} needs dense fixed fields 'x' and 'y' (position) to aim at", crate::diag::cur_pos(), e.name));
                        }
                    }
                    Ok(VT::Fixed)
                }
                _ => Err(format!("line {}: dist_nearest needs an entity type name as its third arg", crate::diag::cur_pos())),
            }
        }
        _ => {
            // v17 USER-FN CALLS IN EXPRESSIONS: `let d = helper(e);` —
            // builtins take precedence (a fn named `sin` is only reachable
            // via `call sin(...)` statements; the checker warns at decl).
            if let Some(&fi) = r.fn_index.get(name) {
                let target = &r.fns[fi];
                if !matches!(target.kind, FnKind::Scene | FnKind::Helper) {
                    return Err(format!("line {}: cannot call fn '{}' in an expression (it is auto-run)", crate::diag::cur_pos(), name));
                }
                // v23.1: draw-safety must gate EXPRESSION calls too — the
                // old gate lived only in Stmt::CallStmt, so a draw fn could
                // smuggle a spawning helper through `let d = f();` while
                // `call f();` was correctly rejected.
                if super::stmt::is_draw_fn(f) && !r.draw_safe[fi] {
                    return Err(format!(
                        "line {}: fn '{}' is not draw-safe (it spawns/kills/saves/goes-to or calls something that does) — draw fns may only call presentation helpers",
                        crate::diag::cur_pos(), name));
                }
                if target.params.len() != args.len() {
                    return Err(format!("line {}: fn '{}' takes {} args, got {}",
                        crate::diag::cur_pos(), name, target.params.len(), args.len()));
                }
                for (i, (pn, pvt)) in target.params.iter().enumerate() {
                    let avt = expr_type(&args[i], env, f, r)?;
                    super::stmt::check_call_arg(*pvt, avt, &format!("arg '{}' of {}", pn, name), crate::diag::cur_pos())?;
                    if matches!(pvt, VT::Ent(_)) && !matches!(args[i], Expr::Ident(_)) {
                        return Err(format!("line {}: entity arg '{}' of {} must be a variable", crate::diag::cur_pos(), pn, name));
                    }
                }
                let ret = target.ret.ok_or_else(|| format!(
                    "line {}: fn '{}' returns no value (add `return expr;` or call it as a statement)", crate::diag::cur_pos(), name))?;
                return Ok(ret);
            }
            Err(format!("line {}: unknown function '{}'", crate::diag::cur_pos(), name))
        }
    }
}

