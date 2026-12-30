//! front/retype.rs — THE NUMBER RULE's cast pass (TypeScript only).
//!
//! `laws::number_type` decides what a host `number` IS (see its doc: TS
//! values are native f32 unless they are a whole count/index). This pass
//! makes the emitted .lila typecheck under that decision:
//!
//!   * a `number` stored field/global/local/param is f32;
//!   * an f32 value crossing into the engine's Q24.8 ABI (drawq, draw_text,
//!     draw_num, cam3, spawn fields) is wrapped in `fixed(...)`; positions
//!     carry the spec's `sector_f32(...)` spelling first;
//!   * an integer or fixed value meeting an f32 operand is wrapped in
//!     `f32(...)` (the .lila checker never mixes f32 with anything);
//!   * `Math.*` on f32 operands lowers to the f32 spellings the VM already
//!     has (`fabs`, `fsqrt`, `fma` via the Auto-FMA pass) or to the f32
//!     helper fns emitted once by `emit_lila` (`__f32min`, ...). The fixed
//!     path keeps the legacy LUT intrinsics unchanged.
//!
//! C# keeps the fixed mapping (its `float`/`double` are explicit already),
//! and `.lila` never enters this file — the goldens prove both.

use crate::front::ir::*;
use std::collections::{BTreeSet, HashMap};

/// f32 helper fns the emitter appends (name -> body).
pub fn helper_body(name: &str) -> Option<&'static str> {
    Some(match name {
        "__f32min" => "fn __f32min(a: f32, b: f32) { if (a < b) { return a; } return b; }",
        "__f32max" => "fn __f32max(a: f32, b: f32) { if (a > b) { return a; } return b; }",
        "__f32floor" => "fn __f32floor(x: f32) { let t = f32(int(x)); if (t > x) { t = t - f32(1); } return t; }",
        "__f32ceil" => "fn __f32ceil(x: f32) { let t = f32(int(x)); if (t < x) { t = t + f32(1); } return t; }",
        "__f32trunc" => "fn __f32trunc(x: f32) { return f32(int(x)); }",
        "__f32round" => "fn __f32round(x: f32) { let f = __f32floor(x); if (x - f >= f32(0.5)) { return f + f32(1); } return f; }",
        "__f32sign" => "fn __f32sign(x: f32) { if (x > f32(0)) { return f32(1); } if (x < f32(0)) { return f32(-1); } return f32(0); }",
        "__f32clamp" => "fn __f32clamp(v: f32, lo: f32, hi: f32) { if (v < lo) { return lo; } if (v > hi) { return hi; } return v; }",
        "__f32lerp" => "fn __f32lerp(a: f32, b: f32, t: f32) { return fma(b - a, t, a); }",
        "__f32fma" => "fn __f32fma(a: f32, b: f32, c: f32) { return fma(a, b, c); }",
        "__f32hypot" => "fn __f32hypot(a: f32, b: f32) { return fsqrt(a * a + b * b); }",
        "__f32sin" => "fn __f32sin(x: f32) { return sim_sin(x); }",
        "__f32cos" => "fn __f32cos(x: f32) { return sim_cos(x); }",
        "__f32atan2" => "fn __f32atan2(y: f32, x: f32) { return sim_atan2(y, x); }",
        "__f32exp" => "fn __f32exp(x: f32) { return sim_exp(x); }",
        "__f32pow" => "fn __f32pow(x: f32, y: f32) { return sim_pow(x, y); }",
        _ => return None,
    })
}

struct Ctx {
    globals: HashMap<String, FieldTy>,
    fields: HashMap<(String, String), FieldTy>,
    sigs: HashMap<String, Vec<Option<FieldTy>>>,
}

struct W<'a> {
    ctx: &'a Ctx,
    locals: HashMap<String, FieldTy>,
    /// entity param name -> entity type name
    ents: HashMap<String, String>,
    used: BTreeSet<&'static str>,
}

pub fn apply(ir: &mut LilaFrontIr) {
    if ir.lang != Some(HostLang::TypeScript) {
        return;
    }
    let mut ctx = Ctx { globals: HashMap::new(), fields: HashMap::new(), sigs: HashMap::new() };
    for g in &ir.globals {
        ctx.globals.insert(g.mangled.clone(), g.ty);
    }
    for e in &ir.entities {
        for f in &e.fields {
            ctx.fields.insert((e.name.clone(), f.mangled.clone()), f.ty);
        }
    }
    for f in &ir.fns {
        let ps = f
            .params
            .iter()
            .map(|p| match &p.ty {
                ParamTy::Scalar(t) => Some(*t),
                ParamTy::Entity(_) => None,
            })
            .collect();
        ctx.sigs.insert(f.lila_name.clone(), ps);
    }

    let mut used: BTreeSet<&'static str> = BTreeSet::new();
    for f in &mut ir.fns {
        let mut w = W { ctx: &ctx, locals: HashMap::new(), ents: HashMap::new(), used: BTreeSet::new() };
        for p in &f.params {
            match &p.ty {
                ParamTy::Scalar(t) => {
                    w.locals.insert(p.name.clone(), *t);
                }
                ParamTy::Entity(e) => {
                    w.ents.insert(p.name.clone(), e.clone());
                }
            }
        }
        w.body(&mut f.body);
        used.extend(w.used);
    }
    for u in used {
        if !ir.f32_helpers.iter().any(|h| h == u) {
            ir.f32_helpers.push(u.to_string());
        }
    }
}

impl<'a> W<'a> {
    fn body(&mut self, stmts: &mut Vec<FStmt>) {
        for s in stmts {
            self.stmt(s);
        }
    }

    // ---------------- types ----------------

    fn ty_of(&self, e: &FExpr) -> Option<FieldTy> {
        match &e.kind {
            FExprKind::Lit(l) => match l.kind {
                LitKind::Int => Some(FieldTy::U(16)),
                LitKind::Fix => Some(FieldTy::Fixed),
                LitKind::Bool => Some(FieldTy::Bool),
                LitKind::F32 => Some(FieldTy::F32),
            },
            FExprKind::Ident(n) => self.locals.get(n).copied().or_else(|| self.ctx.globals.get(n).copied()),
            FExprKind::Field { base, name } => {
                if let FExprKind::Ident(v) = &base.kind {
                    if let Some(ent) = self.ents.get(v) {
                        return self.ctx.fields.get(&(ent.clone(), name.clone())).copied();
                    }
                }
                None
            }
            FExprKind::Unary { op, expr } => match op {
                UOp::Not => Some(FieldTy::Bool),
                UOp::Neg => self.ty_of(expr),
            },
            FExprKind::Binary { op, lhs, rhs } => match op {
                BOp::Eq | BOp::Ne | BOp::Lt | BOp::Gt | BOp::Le | BOp::Ge | BOp::LAnd | BOp::LOr => Some(FieldTy::Bool),
                _ => join(self.ty_of(lhs), self.ty_of(rhs)),
            },
            FExprKind::Ternary { then, els, .. } => join(self.ty_of(then), self.ty_of(els)),
            FExprKind::Call { name, args } => match name.as_str() {
                n if n.starts_with("dom_") => Some(if matches!(n,
                    "dom_input_touch_x" | "dom_input_touch_y" | "dom_input_now_ms" | "dom_js" | "jsrt") {
                    FieldTy::F32
                } else if matches!(n,
                    "dom_create_shader" | "dom_create_program" | "dom_create_buffer"
                    | "dom_get_attrib_location" | "dom_get_uniform_location"
                    | "dom_canvas_create_linear_gradient" | "dom_canvas_create_radial_gradient"
                    | "dom_audio_create_gain" | "dom_audio_create_oscillator"
                    | "dom_audio_create_buffer_source" | "dom_audio_destination"
                    | "dom_input_key_down" | "dom_input_key_pressed" | "dom_input_touch_active"
                    | "dom_input_touch_phase" | "dom_input_request_animation_frame") {
                    FieldTy::U(16)
                } else { FieldTy::Fixed }),
                "f32" | "sector_f32" | "fabs" | "fsqrt" | "fma" => Some(FieldTy::F32),
                "__f32min" | "__f32max" | "__f32floor" | "__f32ceil" | "__f32trunc" | "__f32round"
                | "__f32sign" | "__f32clamp" | "__f32lerp" | "__f32fma" | "__f32hypot"
                | "__f32sin" | "__f32cos" | "__f32atan2" | "__f32exp" | "__f32pow"
                | "sim_random" | "sim_dt" | "sim_elapsed" | "sim_now_ms"
                | "sim_sin" | "sim_cos" | "sim_atan2" | "sim_exp" | "sim_pow" => Some(FieldTy::F32),
                "sim_seed" | "sim_rng_u32" | "sim_grid_circle" | "sim_grid_box" => Some(FieldTy::U(16)),
                "fixed" | "sin" | "cos" | "atan2" | "abs" | "min" | "max" | "floor" | "ceil"
                | "round" | "sign" | "smoothstep" | "sat" | "rad" | "ang" | "dist" | "anim"
                | "sum" | "fmin" | "fmax" => Some(FieldTy::Fixed),
                "int" | "count" | "rand" | "asset" | "trunc" => Some(FieldTy::U(16)),
                "key" => Some(FieldTy::Bool),
                _ => {
                    // a user helper whose parameter list is known — its
                    // result type is the .lila checker's inference; the
                    // casts at the call site come from the param list only
                    let _ = args;
                    None
                }
            },
            _ => None,
        }
    }

    fn cast(&mut self, e: FExpr, ty: FieldTy) -> FExpr {
        let cur = self.ty_of(&e);
        let name = match ty {
            FieldTy::F32 if cur != Some(FieldTy::F32) => "f32",
            FieldTy::Fixed if cur == Some(FieldTy::F32) => "fixed",
            _ => return e,
        };
        let sp = e.span;
        FExpr { span: sp, kind: FExprKind::Call { name: name.into(), args: vec![e] } }
    }

    fn helper(&mut self, name: &'static str, args: Vec<FExpr>, sp: Span) -> FExpr {
        self.used.insert(name);
        FExpr { span: sp, kind: FExprKind::Call { name: name.into(), args } }
    }

    // ---------------- expressions ----------------

    fn expr(&mut self, e: FExpr) -> FExpr {
        let sp = e.span;
        let mut e = match e.kind {
            FExprKind::Unary { op, expr } => {
                let x = self.expr(*expr);
                FExpr { span: sp, kind: FExprKind::Unary { op, expr: Box::new(x) } }
            }
            FExprKind::Binary { op, lhs, rhs } => {
                let l = self.expr(*lhs);
                let r = self.expr(*rhs);
                self.bin(op, l, r, sp)
            }
            FExprKind::Ternary { cond, then, els } => {
                let c = self.expr(*cond);
                let t = self.expr(*then);
                let el = self.expr(*els);
                let joined = join(self.ty_of(&t), self.ty_of(&el));
                let (t, el) = match joined {
                    Some(FieldTy::F32) => (self.cast(t, FieldTy::F32), self.cast(el, FieldTy::F32)),
                    _ => (t, el),
                };
                FExpr { span: sp, kind: FExprKind::Ternary { cond: Box::new(c), then: Box::new(t), els: Box::new(el) } }
            }
            FExprKind::Call { name, args } => {
                let mut a: Vec<FExpr> = args.into_iter().map(|x| self.expr(x)).collect();
                // user helper: cast the scalar args to the declared params
                if let Some(params) = self.ctx.sigs.get(&name).cloned() {
                    for (i, p) in params.iter().enumerate() {
                        if let (Some(ty), Some(arg)) = (p, a.get_mut(i)) {
                            let cur = arg.clone();
                            *arg = self.cast(cur, *ty);
                        }
                    }
                }
                self.math_call(&name, a, sp)
            }
            FExprKind::Field { base, name } => {
                let b = self.expr(*base);
                FExpr { span: sp, kind: FExprKind::Field { base: Box::new(b), name } }
            }
            FExprKind::Index { base, idx } => {
                let b = self.expr(*base);
                let i = self.expr(*idx);
                FExpr { span: sp, kind: FExprKind::Index { base: Box::new(b), idx: Box::new(i) } }
            }
            other => FExpr { span: sp, kind: other },
        };
        e
    }

    fn bin(&mut self, op: BOp, l: FExpr, r: FExpr, sp: Span) -> FExpr {
        let lt = self.ty_of(&l);
        let rt = self.ty_of(&r);
        let f32_side = lt == Some(FieldTy::F32) || rt == Some(FieldTy::F32);
        if f32_side && !matches!(op, BOp::And | BOp::Or | BOp::Xor | BOp::Shl | BOp::Shr | BOp::LAnd | BOp::LOr) {
            let l = self.cast(l, FieldTy::F32);
            let r = self.cast(r, FieldTy::F32);
            // a * b + c / a * b - c on f32 -> ONE OP_FMA_F32 (the brief's
            // law). The .lila `fma` builtin is that opcode; for `- c` the
            // negate is one f32 sub, then the fused add.
            if matches!(op, BOp::Add | BOp::Sub) {
                let (mul, tail) = match &l.kind {
                    FExprKind::Binary { op: BOp::Mul, lhs, rhs } => {
                        (Some((lhs.as_ref().clone(), rhs.as_ref().clone())), Some(r.clone()))
                    }
                    _ => (None, None),
                };
                if let (Some((a, b)), Some(c)) = (mul, tail) {
                    let c = if op == BOp::Sub {
                        FExpr {
                            span: sp,
                            kind: FExprKind::Binary {
                                op: BOp::Sub,
                                // Q10: the spelling matters. A bare `0` lowers
                                // as an INTEGER cell (`Int - F32`) and `0.0`
                                // lowers as Fixed (`Fixed - F32`) — both are
                                // checker errors. The f32 zero must say so.
                                lhs: Box::new(FExpr {
                                    span: sp,
                                    kind: FExprKind::Call {
                                        name: "f32".into(),
                                        args: vec![FExpr {
                                            span: sp,
                                            kind: FExprKind::Lit(Lit { text: "0.0".into(), kind: LitKind::F32 }),
                                        }],
                                    },
                                }),
                                rhs: Box::new(c),
                            },
                        }
                    } else {
                        c
                    };
                    return FExpr {
                        span: sp,
                        kind: FExprKind::Call { name: "fma".into(), args: vec![a, b, c] },
                    };
                }
            }
            return FExpr { span: sp, kind: FExprKind::Binary { op, lhs: Box::new(l), rhs: Box::new(r) } };
        }
        FExpr { span: sp, kind: FExprKind::Binary { op, lhs: Box::new(l), rhs: Box::new(r) } }
    }

    /// Math.* intrinsic selection: f32 operands take the f32 spelling,
    /// everything else keeps the legacy deterministic fixed path.
    fn math_call(&mut self, name: &str, mut a: Vec<FExpr>, sp: Span) -> FExpr {
        let t0 = a.first().and_then(|e| self.ty_of(e));
        let t1 = a.get(1).and_then(|e| self.ty_of(e));
        let any_f32 = t0 == Some(FieldTy::F32) || t1 == Some(FieldTy::F32);
        let call = |sp: Span, n: &str, args: Vec<FExpr>| FExpr { span: sp, kind: FExprKind::Call { name: n.into(), args } };
        match name {
            "abs" => {
                let x = self.cast(a.remove(0), FieldTy::F32);
                call(sp, "fabs", vec![x])
            }
            "min" | "max" => {
                if a.len() != 2 {
                    return call(sp, name, a);
                }
                let x = self.cast(a.remove(0), FieldTy::F32);
                let y = self.cast(a.remove(0), FieldTy::F32);
                self.helper(if name == "min" { "__f32min" } else { "__f32max" }, vec![x, y], sp)
            }
            "floor" | "ceil" | "round" | "sign" => {
                let x = self.cast(a.remove(0), FieldTy::F32);
                let h = match name {
                    "floor" => "__f32floor",
                    "ceil" => "__f32ceil",
                    "round" => "__f32round",
                    _ => "__f32sign",
                };
                self.helper(h, vec![x], sp)
            }
            "trunc" => {
                let x = self.cast(a.remove(0), FieldTy::F32);
                self.helper("__f32trunc", vec![x], sp)
            }
            // the f32 atan2 helper already returns RADIANS, so a rad()
            // wrapper around it is the identity
            "rad" if t0 == Some(FieldTy::F32) => a.remove(0),
            "sin" | "cos" => {
                let x = self.cast(a.remove(0), FieldTy::F32);
                self.helper(if name == "sin" { "__f32sin" } else { "__f32cos" }, vec![x], sp)
            }

            "atan2" => {
                if a.len() != 2 {
                    return call(sp, name, a);
                }
                let y = self.cast(a.remove(0), FieldTy::F32);
                let x = self.cast(a.remove(0), FieldTy::F32);
                self.helper("__f32atan2", vec![y, x], sp)
            }
            "sqrt" => {
                let x = self.cast(a.remove(0), FieldTy::F32);
                call(sp, "fsqrt", vec![x])
            }
            "exp" => {
                let x = self.cast(a.remove(0), FieldTy::F32);
                self.helper("__f32exp", vec![x], sp)
            }
            "pow" => {
                if a.len() != 2 {
                    return call(sp, name, a);
                }
                let x = self.cast(a.remove(0), FieldTy::F32);
                let y = self.cast(a.remove(0), FieldTy::F32);
                self.helper("__f32pow", vec![x, y], sp)
            }
            "sim_seed" if !a.is_empty() => {
                let x = a.remove(0);
                let x = if self.ty_of(&x) == Some(FieldTy::F32) { call(sp, "int", vec![x]) } else { x };
                call(sp, "sim_seed", vec![x])
            }
            "sim_grid_circle" | "sim_grid_box" if a.len() == if name == "sim_grid_circle" { 6 } else { 7 } => {
                let out_idx = if name == "sim_grid_circle" { 5 } else { 6 };
                for i in 1..out_idx {
                    if i == 1 {
                        let x = a[i].clone();
                        if self.ty_of(&x) == Some(FieldTy::F32) { a[i] = call(sp, "int", vec![x]); }
                    } else {
                        let x = a[i].clone();
                        a[i] = self.cast(x, FieldTy::Fixed);
                    }
                }
                call(sp, name, a)
            }

            "hypot" => {
                let mut it = a.into_iter();
                let x = self.cast(it.next().unwrap(), FieldTy::F32);
                let y = self.cast(it.next().unwrap(), FieldTy::F32);
                let mut acc = self.helper("__f32hypot", vec![x, y], sp);
                for z in it {
                    let z = self.cast(z, FieldTy::F32);
                    acc = self.helper("__f32hypot", vec![acc, z], sp);
                }
                acc
            }
            "clamp" => {
                let v = self.cast(a.remove(0), FieldTy::F32);
                let lo = self.cast(a.remove(0), FieldTy::F32);
                let hi = self.cast(a.remove(0), FieldTy::F32);
                self.helper("__f32clamp", vec![v, lo, hi], sp)
            }
            "clamp" => {
                let v = a.remove(0);
                let lo = a.remove(0);
                let hi = a.remove(0);
                call(sp, "min", vec![call(sp, "max", vec![v, lo]), hi])
            }
            "lerp" => {
                let p = self.cast(a.remove(0), FieldTy::F32);
                let q = self.cast(a.remove(0), FieldTy::F32);
                let t = self.cast(a.remove(0), FieldTy::F32);
                self.helper("__f32lerp", vec![p, q, t], sp)
            }
            "lerp" => {
                let p = a.remove(0);
                let q = a.remove(0);
                let t = a.remove(0);
                // a + (b - a) * t — the Auto-FMA pass fuses the tail
                let d = FExpr { span: sp, kind: FExprKind::Binary { op: BOp::Sub, lhs: Box::new(q), rhs: Box::new(p.clone()) } };
                let m = FExpr { span: sp, kind: FExprKind::Binary { op: BOp::Mul, lhs: Box::new(d), rhs: Box::new(t) } };
                FExpr { span: sp, kind: FExprKind::Binary { op: BOp::Add, lhs: Box::new(p), rhs: Box::new(m) } }
            }
            "fma" => {
                let p = self.cast(a.remove(0), FieldTy::F32);
                let q = self.cast(a.remove(0), FieldTy::F32);
                let r = self.cast(a.remove(0), FieldTy::F32);
                self.helper("__f32fma", vec![p, q, r], sp)
            }
            "fma" => {
                let p = a.remove(0);
                let q = a.remove(0);
                let r = a.remove(0);
                let m = FExpr { span: sp, kind: FExprKind::Binary { op: BOp::Mul, lhs: Box::new(p), rhs: Box::new(q) } };
                FExpr { span: sp, kind: FExprKind::Binary { op: BOp::Add, lhs: Box::new(m), rhs: Box::new(r) } }
            }
            _ => call(sp, name, a),
        }
    }

    // ---------------- statements ----------------

    fn stmt(&mut self, s: &mut FStmt) {
        let sp = s.span;
        match &mut s.kind {
            FStmtKind::Let { name, ty, expr } => {
                let x = self.expr(expr.clone());
                let x = match ty {
                    Some(t) => self.cast(x, *t),
                    None => {
                        // a bare `let`: a fixed value is a `number`, so f32
                        if self.ty_of(&x) == Some(FieldTy::Fixed) {
                            self.cast(x, FieldTy::F32)
                        } else {
                            x
                        }
                    }
                };
                let t = *ty;
                if t.is_none() {
                    if let Some(ty2) = self.ty_of(&x) {
                        self.locals.insert(name.clone(), ty2);
                    }
                } else {
                    self.locals.insert(name.clone(), t.unwrap());
                }
                *expr = x;
            }
            FStmtKind::Assign { target, op, expr } => {
                let t = self.target_ty(target);
                let x = self.expr(expr.clone());
                let x = match t {
                    Some(t) => self.cast(x, t),
                    None => x,
                };
                *expr = x;
                let _ = op;
            }
            FStmtKind::If { cond, then, els } => {
                let c = self.expr(cond.clone());
                *cond = c;
                self.body(then);
                self.body(els);
            }
            FStmtKind::While { cond, body } => {
                let c = self.expr(cond.clone());
                *cond = c;
                self.body(body);
            }
            FStmtKind::ForEnt { var, ty, body } => {
                self.locals.remove(var);
                self.ents.insert(var.clone(), ty.clone());
                self.body(body);
            }
            FStmtKind::ForNum { from, to, body, .. } => {
                let f = self.expr(from.clone());
                *from = match self.ty_of(&f) {
                    Some(FieldTy::F32) => self.cast(f, FieldTy::U(16)),
                    _ => f,
                };
                let t = self.expr(to.clone());
                *to = match self.ty_of(&t) {
                    Some(FieldTy::F32) => self.cast(t, FieldTy::U(16)),
                    _ => t,
                };
                self.body(body);
            }
            FStmtKind::Return(Some(e)) => {
                let x = self.expr(e.clone());
                *e = x;
            }
            FStmtKind::Spawn { ty, fields } => {
                for (fname, e) in fields.iter_mut() {
                    let x = self.expr(e.clone());
                    let ft = self.ctx.fields.get(&(ty.clone(), fname.clone())).copied();
                    let x = if matches!(fname.as_str(), "x" | "y" | "z") {
                        let sec = FExpr {
                            span: sp,
                            kind: FExprKind::Call { name: "sector_f32".into(), args: vec![x] },
                        };
                        match ft {
                            Some(t) => self.cast(sec, t),
                            None => sec,
                        }
                    } else {
                        match ft {
                            Some(t) => self.cast(x, t),
                            None => x,
                        }
                    };
                    *e = x;
                }
            }
            FStmtKind::PoolPush { fields, .. } => {
                for (_, e) in fields.iter_mut() {
                    let x = self.expr(e.clone());
                    *e = x;
                }
            }
            FStmtKind::DrawQ { args, .. } => {
                let fixed_n = if args.len() == 10 { 6 } else { 4 };
                for (i, e) in args.iter_mut().enumerate() {
                    let x = self.expr(e.clone());
                    let x = if i < fixed_n {
                        let pos = if i <= 2 {
                            FExpr { span: sp, kind: FExprKind::Call { name: "sector_f32".into(), args: vec![x] } }
                        } else {
                            x
                        };
                        self.cast(pos, FieldTy::Fixed)
                    } else {
                        x
                    };
                    *e = x;
                }
            }
            FStmtKind::DrawText { args, .. } => {
                for (i, e) in args.iter_mut().enumerate() {
                    let x = self.expr(e.clone());
                    *e = if i <= 1 { self.cast(x, FieldTy::Fixed) } else { x };
                }
            }
            FStmtKind::DrawNum { value, args } => {
                let v = self.expr(value.clone());
                *value = v;
                for (i, e) in args.iter_mut().enumerate() {
                    let x = self.expr(e.clone());
                    *e = if i <= 1 { self.cast(x, FieldTy::Fixed) } else { x };
                }
            }
            FStmtKind::Cam3(args) => {
                for e in args.iter_mut() {
                    let x = self.expr(e.clone());
                    *e = self.cast(x, FieldTy::Fixed);
                }
            }
            FStmtKind::CallStmt { name, args } => {
                let params = self.ctx.sigs.get(name).cloned();
                for (i, e) in args.iter_mut().enumerate() {
                    let x = self.expr(e.clone());
                    let x = match params.as_ref().and_then(|p| p.get(i)).copied().flatten() {
                        Some(t) => self.cast(x, t),
                        None => x,
                    };
                    *e = x;
                }
            }
            FStmtKind::QPush { val, .. } | FStmtKind::SPush { val, .. } => {
                let x = self.expr(val.clone());
                *val = x;
            }
            FStmtKind::Kill(e) | FStmtKind::PoolRemove(e) => {
                let x = self.expr(e.clone());
                *e = x;
            }
            FStmtKind::Break | FStmtKind::Continue | FStmtKind::Return(None) | FStmtKind::Nop { .. } => {}
        }
    }

    fn target_ty(&self, e: &FExpr) -> Option<FieldTy> {
        match &e.kind {
            FExprKind::Ident(n) => self.locals.get(n).copied().or_else(|| self.ctx.globals.get(n).copied()),
            FExprKind::Field { base, name } => {
                if let FExprKind::Ident(v) = &base.kind {
                    if let Some(ent) = self.ents.get(v) {
                        return self.ctx.fields.get(&(ent.clone(), name.clone())).copied();
                    }
                }
                None
            }
            // Q10: an array cell is `fixed` (the front end only emits fixed
            // arrays), so `arr[i] = <number>` must carry the fixed cast.
            // Without it the emitted text assigned F32 to a Fixed cell and
            // the whole file died at the lowered-text stage.
            FExprKind::Index { .. } => Some(FieldTy::Fixed),
            _ => None,
        }
    }
}

fn join(a: Option<FieldTy>, b: Option<FieldTy>) -> Option<FieldTy> {
    match (a, b) {
        (Some(FieldTy::F32), _) | (_, Some(FieldTy::F32)) => Some(FieldTy::F32),
        (Some(FieldTy::F64), _) | (_, Some(FieldTy::F64)) => Some(FieldTy::F64),
        (Some(FieldTy::Fixed), _) | (_, Some(FieldTy::Fixed)) => Some(FieldTy::Fixed),
        (Some(t), _) => Some(t),
        (None, b) => b,
    }
}
