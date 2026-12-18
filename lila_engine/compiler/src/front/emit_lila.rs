//! front/emit_lila.rs — the LilaFrontIr -> .lila pretty-printer.
//!
//! `--emit-lila` is the debugging tool: it prints EXACTLY what the
//! compiler consumes (lower.rs runs the emitted text through the real
//! .lila parser, so the pretty-printer and the lowering can never drift —
//! what you inspect is what runs).
//!
//! The emitter also builds the LINE MAP: every emitted line remembers
//! which host (file, line) it came from. When the .lila checker rejects
//! something at emitted line N, diag::render_with_files resolves N
//! through this map and points at the exact line in the developer's
//! .ts/.cs file. One statement per line keeps the mapping statement-
//! granular.

use crate::front::ir::*;

/// Emit the .lila text + the parallel host line map
/// (`line_map[emitted_line - 1] = (file_idx, host_line)`).
pub fn emit(ir: &LilaFrontIr) -> (String, Vec<(u16, u32)>) {
    let mut em = Em { lines: Vec::new(), map: Vec::new() };

    // ---- game block (always present; defaults from the file stem) ----
    let stem = ir
        .files
        .first()
        .map(|f| f.path.rsplit('.').next().map(|_| f.path.rsplit('/').next().unwrap_or(&f.path)))
        .flatten()
        .map(|s| s.trim_end_matches(".ts").trim_end_matches(".cs").to_string())
        .unwrap_or_else(|| "LILA".into());
    let g = ir.game.clone().unwrap_or(GameSpec {
        title: stem,
        width: 96,
        height: 64,
        wrap: false,
        span: Span::default(),
    });
    em.line(
        g.span,
        format!(
            "game {{ title: \"{}\"  width: {}  height: {}  wrap: {} }}",
            g.title, g.width, g.height, g.wrap
        ),
    );

    // ---- global block + channels ----
    if !ir.globals.is_empty() {
        em.line(g.span, "global {".into());
        for f in &ir.globals {
            if let Some(cap) = f.arr {
                em.line(f.span, format!("  arr {}[{}] {};", f.ty.lila_spelling(), cap, f.mangled));
            } else {
                let d = f
                    .default
                    .as_ref()
                    .map(|d| format!(" = {}", d.text))
                    .unwrap_or_default();
                em.line(f.span, format!("  {}: {}{}", f.mangled, f.ty.lila_spelling(), d));
            }
        }
        em.line(g.span, "}".into());
    }
    for c in &ir.chans {
        let kw = if c.is_queue { "queue" } else { "stack" };
        em.line(c.span, format!("{} {} ({});", kw, c.name, c.cap));
    }

    // ---- pools + entities ----
    for e in &ir.entities {
        match e.role {
            Role::Pool(cap) => {
                em.line(e.span, format!("pool {} ({}) {{", e.name, cap));
            }
            Role::Entity => {
                em.line(e.span, format!("entity {} {{", e.name));
            }
        }
        for f in &e.fields {
            if let Some(cap) = f.arr {
                em.line(f.span, format!("  arr {}[{}] {};", f.ty.lila_spelling(), cap, f.mangled));
            } else {
                let d = f
                    .default
                    .as_ref()
                    .map(|d| format!(" = {}", d.text))
                    .unwrap_or_default();
                em.line(f.span, format!("  {}: {}{}", f.mangled, f.ty.lila_spelling(), d));
            }
        }
        em.line(e.span, "}".into());
    }

    // ---- the render world spec (opt_render v2's surface) ----
    if let Some(rs) = &ir.render_spec {
        if let Some(w) = &rs.world {
            let space = &w.space;
            let camera = match (w.camera.as_str(), w.angle) {
                ("fixed_angle", Some(a)) => format!("fixed_angle({})", trim_f64(a)),
                (c, _) => c.to_string(),
            };
            let bounds = w
                .bounds
                .map(|(x, y, z)| format!(" bounds: {} {} {};", x, y, z))
                .unwrap_or_default();
            em.line(
                w.span,
                format!("world {{ space: {}; camera: {};{} }}", space, camera, bounds),
            );
        }
        if !rs.layers.is_empty() {
            let rows: Vec<String> = rs
                .layers
                .iter()
                .map(|l| format!("{}: {}({});", l.name, l.class, l.max_n))
                .collect();
            em.line(rs.layers[0].span, format!("entities {{ {} }}", rows.join(" ")));
        }
        if let Some(l) = &rs.lighting {
            let sun = match &l.sun {
                Some((dir, soft)) => {
                    let comps: Vec<String> = dir.split_whitespace().map(|s| s.to_string()).collect();
                    let pen = if *soft { "soft_penumbra" } else { "hard" };
                    format!(" sun: directional({}, {});", comps.join(", "), pen)
                }
                None => String::new(),
            };
            let lamps = if l.lamps > 0 {
                format!(" lamps: dynamic_point({});", l.lamps)
            } else {
                String::new()
            };
            em.line(l.span, format!("lighting {{{}{} }}", sun, lamps));
        }
        let style_name = rs
            .style
            .as_ref()
            .and_then(|s| s.name.clone())
            .unwrap_or_else(|| "main".into());
        if let Some(st) = &rs.style {
            let mut rows: Vec<String> = Vec::new();
            if let Some(cel) = &st.cel {
                let bands: Vec<String> = cel.iter().map(|c| trim_f64(*c)).collect();
                rows.push(format!("light: cel {};", bands.join(" ")));
            }
            if let Some(sun) = &st.sun {
                let comps: Vec<String> = sun.iter().map(|s| s.to_string()).collect();
                rows.push(format!("sun: {};", comps.join(" ")));
            }
            if let Some(ramp) = &st.ramp {
                let stops: Vec<String> = ramp
                    .iter()
                    .map(|(k, c)| format!("{}: {}", trim_f64(*k), hex_u32(*c)))
                    .collect();
                rows.push(format!("ramp: curve {{ {} }};", stops.join("  ")));
            }
            if let Some((rgb, start, end)) = &st.fog {
                rows.push(format!("fog: {} {} {};", hex_u32(*rgb), trim_f64(*start), trim_f64(*end)));
            }
            if let Some(q) = &st.quantize {
                rows.push(format!("quantize: {};", q));
            }
            em.line(st.span, format!("style #{} {{", style_name));
            for r in rows {
                em.line(st.span, format!("  {}", r));
            }
            em.line(st.span, "}".into());
        }
        if let Some(rc) = &rs.render {
            em.line(rc.span, "render #scene {".into());
            for (kind, arch, cap) in &rc.prims {
                em.line(rc.span, format!("  prim {} {} ({});", kind, arch, cap));
            }
            let style_ref = rc.style.clone().unwrap_or_else(|| style_name.clone());
            em.line(rc.span, format!("  style: #{};", style_ref));
            if let Some(m) = rc.max_prims {
                em.line(rc.span, format!("  max_prims: {};", m));
            }
            if let Some(t) = rc.tile {
                em.line(rc.span, format!("  tile: {};", t));
            }
            em.line(rc.span, "}".into());
        }
        if !rs.keys.is_empty() {
            let keys: Vec<String> = rs.keys.iter().map(|k| format!("#{}", k)).collect();
            em.line(rs.keys.first().map(|_| Span::default()).unwrap_or_default(), format!("key {{ {} }}", keys.join(", ")));
        }
        if !rs.texts.is_empty() {
            let texts: Vec<String> = rs
                .texts
                .iter()
                .map(|(n, t)| format!("#{}: \"{}\"", n, t))
                .collect();
            em.line(Span::default(), format!("text {{ {} }}", texts.join("  ")));
        }
        for (name, keys) in &rs.anims {
            let stops: Vec<String> = keys.iter().map(|(t, v)| format!("({},{})", t, v)).collect();
            em.line(Span::default(), format!("anim #{} {{ keys: [ {} ] }}", name, stops.join(", ")));
        }
    }

    // ---- fns ----
    for f in &ir.fns {
        let params: Vec<String> = f
            .params
            .iter()
            .map(|p| match &p.ty {
                ParamTy::Entity(n) => format!("{}: {}", p.name, n),
                ParamTy::Scalar(t) => format!("{}: {}", p.name, t.lila_spelling()),
            })
            .collect();
        em.line(f.span, format!("fn {}({}) {{", f.lila_name, params.join(", ")));
        emit_stmts(&mut em, &f.body, 1);
        em.line(f.span, "}".into());
    }

    // THE NUMBER RULE's f32 helpers: one line per helper the retype pass
    // used (declared after the user fns; .lila resolves calls regardless of
    // order). Nothing is emitted for a fixed-only / C# / .lila program.
    for h in &ir.f32_helpers {
        if let Some(body) = crate::front::retype::helper_body(h) {
            em.line(Span::default(), body.to_string());
        }
    }

    (em.text(), em.map)
}

/// The .lila text of one expression (the precedence-aware printer shared
/// with the mangle tests).
pub fn emit_expr(e: &FExpr) -> String {
    emit_prec(e, 0)
}

// ----------------------------------------------------------------------------
// the emitter state
// ----------------------------------------------------------------------------

struct Em {
    lines: Vec<String>,
    map: Vec<(u16, u32)>,
}

impl Em {
    fn line(&mut self, span: Span, text: String) {
        self.lines.push(text);
        self.map.push((span.file as u16, span.line));
    }
    fn text(&self) -> String {
        let mut s = self.lines.join("\n");
        s.push('\n');
        s
    }
}

/// The engine statements that are spelled as a bare call in .lila
/// (`sfx(#x);`, `shake(5);`) — everything else needs the `call` keyword.
fn lila_statement_builtin(name: &str) -> bool {
    matches!(
        name,
        "sfx" | "music" | "stop_music" | "music_vol" | "shake" | "camera" | "save" | "goto"
            | "cam3" | "draw3d" | "draw3di" | "draw3dit" | "quat_aa" | "qmul" | "m4qt"
            | "m4mul" | "skinv" | "clear" | "sound_off"
            | "phys_reset" | "phys_add_box" | "phys_add_sphere" | "phys_add_capsule"
            | "phys_hit" | "phys_ray_hit" | "phys_gravity" | "phys_set_body_vel"
            | "phys_get_body_pos" | "phys_get_body_vel" | "phys_set_body_ang_vel"
            | "phys_set_ang_vel" | "phys_get_body_ang_vel" | "phys_get_body_rot"
            | "phys_get_rot" | "phys_get_ang_vel"
            | "phys_apply_impulse" | "phys_apply_torque_impulse" | "phys_set_solver"
    )
}

fn trim_f64(v: f64) -> String {
    if (v - v.round()).abs() < 1e-9 {
        format!("{}", v.round() as i64)
    } else {
        format!("{}", v)
    }
}

fn hex_u32(v: u32) -> String {
    format!("0x{:06X}", v)
}

// ----------------------------------------------------------------------------
// statements (one per line — the line map's statement granularity)
// ----------------------------------------------------------------------------

fn emit_stmts(em: &mut Em, stmts: &[FStmt], ind: usize) {
    for s in stmts {
        emit_stmt(em, s, ind);
    }
}

fn emit_stmt(em: &mut Em, s: &FStmt, ind: usize) {
    let pad = "  ".repeat(ind);
    let sp = s.span;
    match &s.kind {
        FStmtKind::Let { name, expr, .. } => {
            em.line(sp, format!("{}let {} = {};", pad, name, emit_expr(expr)));
        }
        FStmtKind::Assign { target, op, expr } => match op {
            AssignKind::Set => {
                em.line(sp, format!("{}{} = {};", pad, emit_expr(target), emit_expr(expr)));
            }
            op => {
                // .lila has no compound assignment — expand it. Targets in
                // the subset are idents/fields (side-effect-free), so the
                // double spelling is safe.
                em.line(
                    sp,
                    format!(
                        "{}{} = {} {} {};",
                        pad,
                        emit_expr(target),
                        emit_expr(target),
                        op.lila(),
                        emit_expr(expr)
                    ),
                );
            }
        },
        FStmtKind::If { cond, then, els } => {
            em.line(sp, format!("{}if ({}) {{", pad, emit_expr(cond)));
            emit_stmts(em, then, ind + 1);
            emit_if_tail(em, els, &pad, ind);
        }
        FStmtKind::While { cond, body } => {
            em.line(sp, format!("{}while ({}) {{", pad, emit_expr(cond)));
            emit_stmts(em, body, ind + 1);
            em.line(sp, format!("{}}}", pad));
        }
        FStmtKind::ForEnt { var, ty, body } => {
            em.line(sp, format!("{}for ({}: {}) {{", pad, var, ty));
            emit_stmts(em, body, ind + 1);
            em.line(sp, format!("{}}}", pad));
        }
        FStmtKind::ForNum { var, from, to, body } => {
            em.line(
                sp,
                format!("{}for ({}: {}..{}) {{", pad, var, emit_expr(from), emit_expr(to)),
            );
            emit_stmts(em, body, ind + 1);
            em.line(sp, format!("{}}}", pad));
        }
        FStmtKind::Break => em.line(sp, format!("{}break;", pad)),
        FStmtKind::Continue => em.line(sp, format!("{}continue;", pad)),
        FStmtKind::Return(None) => em.line(sp, format!("{}return;", pad)),
        FStmtKind::Return(Some(e)) => em.line(sp, format!("{}return {};", pad, emit_expr(e))),
        FStmtKind::Spawn { ty, fields } => {
            let inits: Vec<String> = fields
                .iter()
                .map(|(n, e)| format!("{}: {}", n, emit_expr(e)))
                .collect();
            em.line(sp, format!("{}spawn {} {{ {} }};", pad, ty, inits.join("  ")));
        }
        FStmtKind::Kill(e) => em.line(sp, format!("{}kill({});", pad, emit_expr(e))),
        FStmtKind::DrawQ { arch, args } => {
            let a: Vec<String> = args.iter().map(emit_expr).collect();
            em.line(sp, format!("{}drawq(#{}, {});", pad, arch, a.join(", ")));
        }
        FStmtKind::DrawText { atom, args } => {
            let a: Vec<String> = args.iter().map(emit_expr).collect();
            em.line(sp, format!("{}draw_text(#{}, {});", pad, atom, a.join(", ")));
        }
        FStmtKind::DrawNum { value, args } => {
            let mut a: Vec<String> = vec![emit_expr(value)];
            a.extend(args.iter().map(emit_expr));
            em.line(sp, format!("{}draw_num({});", pad, a.join(", ")));
        }
        FStmtKind::Cam3(args) => {
            let a: Vec<String> = args.iter().map(emit_expr).collect();
            em.line(sp, format!("{}cam3({});", pad, a.join(", ")));
        }
        FStmtKind::PoolPush { pool, fields } => {
            let inits: Vec<String> = fields
                .iter()
                .map(|(n, e)| format!("{}: {}", n, emit_expr(e)))
                .collect();
            em.line(sp, format!("{}push {} {{ {} }};", pad, pool, inits.join("  ")));
        }
        FStmtKind::PoolRemove(e) => em.line(sp, format!("{}remove({});", pad, emit_expr(e))),
        FStmtKind::QPush { name, val } => {
            em.line(sp, format!("{}qpush({}, {});", pad, name, emit_expr(val)));
        }
        FStmtKind::SPush { name, val } => {
            em.line(sp, format!("{}spush({}, {});", pad, name, emit_expr(val)));
        }
        FStmtKind::CallStmt { name, args } => {
            let a: Vec<String> = args.iter().map(emit_expr).collect();
            // a helper call is a statement only with the `call` keyword;
            // the engine's own statement forms spell bare
            let kw = if lila_statement_builtin(name) { "" } else { "call " };
            em.line(sp, format!("{}{}{}({});", pad, kw, name, a.join(", ")));
        }
        // a dropped host statement (console.log) — a comment keeps the
        // line map one-to-one and shows the reader what went away
        FStmtKind::Nop { note } => {
            em.line(sp, format!("{}// {}", pad, note.trim()));
        }
    }
}

fn emit_if_tail(em: &mut Em, els: &[FStmt], pad: &str, ind: usize) {
    if els.is_empty() {
        em.line(els_span(els), format!("{}}}", pad));
        return;
    }
    if els.len() == 1 {
        if let FStmtKind::If { cond, then, els: inner_els } = &els[0].kind {
            // else-if chain on one line
            em.line(els[0].span, format!("{}}} else if ({}) {{", pad, emit_expr(cond)));
            emit_stmts(em, then, ind + 1);
            emit_if_tail(em, inner_els, pad, ind);
            return;
        }
    }
    em.line(els_span(els), format!("{}}} else {{", pad));
    emit_stmts(em, els, ind + 1);
    em.line(els_span(els), format!("{}}}", pad));
}

fn els_span(els: &[FStmt]) -> Span {
    els.first().map(|s| s.span).unwrap_or_default()
}

impl AssignKind {
    fn lila(&self) -> &'static str {
        match self {
            AssignKind::Add => "+",
            AssignKind::Sub => "-",
            AssignKind::Mul => "*",
            AssignKind::Div => "/",
            AssignKind::Mod => "%",
            AssignKind::And => "&",
            AssignKind::Or => "|",
            AssignKind::Xor => "^",
            AssignKind::Shl => "<<",
            AssignKind::Shr => ">>",
            AssignKind::Set => "=",
        }
    }
}

// ----------------------------------------------------------------------------
// expressions (precedence-aware, minimal parentheses)
// ----------------------------------------------------------------------------

fn emit_prec(e: &FExpr, min_prec: u8) -> String {
    let s = emit_inner(e);
    if prec_of(e) < min_prec {
        format!("({})", s)
    } else {
        s
    }
}

fn prec_of(e: &FExpr) -> u8 {
    match &e.kind {
        FExprKind::Binary { op, .. } => op.prec(),
        FExprKind::Unary { .. } => 10,
        FExprKind::Ternary { .. } => 0,
        _ => 11, // literals, idents, fields, indexes, calls
    }
}

fn emit_inner(e: &FExpr) -> String {
    match &e.kind {
        FExprKind::Lit(l) => l.text.clone(),
        FExprKind::Ident(s) => s.clone(),
        FExprKind::AtomRef(s) => format!("#{}", s),
        FExprKind::Field { base, name } => format!("{}.{}", emit_prec(base, 0), name),
        FExprKind::Index { base, idx } => format!("{}[{}]", emit_prec(base, 0), emit_prec(idx, 0)),
        FExprKind::Unary { op, expr } => {
            // guard -(-x): parenthesize a negated unary operand
            match op {
                UOp::Neg => {
                    if matches!(expr.kind, FExprKind::Unary { op: UOp::Neg, .. }) {
                        format!("-({})", emit_prec(expr, 0))
                    } else {
                        format!("-{}", emit_prec(expr, 10))
                    }
                }
                UOp::Not => format!("!{}", emit_prec(expr, 10)),
            }
        }
        FExprKind::Binary { op, lhs, rhs } => {
            // left-assoc: lhs at the op's own level, rhs one tighter
            format!(
                "{} {} {}",
                emit_prec(lhs, op.prec()),
                op.lila(),
                emit_prec(rhs, op.prec() + 1)
            )
        }
        FExprKind::Ternary { cond, then, els } => {
            format!(
                "{} ? {} : {}",
                emit_prec(cond, 1),
                emit_prec(then, 0),
                emit_prec(els, 0)
            )
        }
        FExprKind::Call { name, args } => {
            let a: Vec<String> = args.iter().map(|x| emit_prec(x, 0)).collect();
            format!("{}({})", name, a.join(", "))
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::front::host_parse::parse_host;
    use crate::front::laws;

    fn emit_ts(src: &str) -> (String, Vec<(u16, u32)>) {
        let mut ir = parse_host(HostLang::TypeScript, "game.ts", src).expect("parse");
        laws::apply(&mut ir).expect("laws");
        emit(&ir)
    }

    #[test]
    fn the_full_surface_prints_parseable_lila() {
        let src = r#"
            Lila.world({ space: "iso_2_5d", camera: "fixed_angle", angle: 35, bounds: [128, 96, 24] });
            Lila.entities({ terrain: ["static_grid", 2048], actors: ["dynamic_sprites", 64] });
            Lila.lighting({ sun: [-4, -8, -3, "soft_penumbra"], lamps: 4 });
            Lila.style({ name: "w3", light: [0.30, 0.62, 0.85], sun: [1, 2, 1], fog: [0x8090A8, 4.0, 16.0], quantize: 24 });
            Lila.render({ prims: [["sphere", "orbs", 64], ["capsule", "beams", 16]], style: "w3", maxPrims: 224, tile: 32 });
            interface Orb { x: fixed; y: fixed; z: fixed; r: fixed; life: u8 = 90; }
            Lila.global({ t: ["u16", 0], hits: ["u16", 0], aim: ["fixed", 48.0] });
            Lila.pool(Trail, 256);
            interface Trail { px: fixed; ttl: u8 = 30; }
            function init() {
              Lila.spawn(Orb, { x: 1.0, y: 2.0, z: 3.0, r: 1.25 });
            }
            function update() {
              t = t + 1;
              if (Lila.key("fire")) { hits = hits + 1; }
            }
            function draw(e: Orb) { Lila.drawq("orbs", e.x, e.y, e.z, e.r, 0, 0x8844CCFF); }
        "#;
        let (text, map) = emit_ts(src);
        assert!(text.contains("game { title: \"game\""), "{}", text);
        assert!(text.contains("world { space: iso_2_5d; camera: fixed_angle(35); bounds: 128 96 24; }"), "{}", text);
        assert!(text.contains("entities { terrain: static_grid(2048); actors: dynamic_sprites(64); }"), "{}", text);
        assert!(text.contains("sun: directional(-4, -8, -3, soft_penumbra);"), "{}", text);
        assert!(text.contains("style #w3 {"), "{}", text);
        assert!(text.contains("light: cel 0.3 0.62 0.85;"), "{}", text);
        assert!(text.contains("render #scene {"), "{}", text);
        assert!(text.contains("prim sphere orbs (64);"), "{}", text);
        assert!(text.contains("entity Orb {"), "{}", text);
        assert!(text.contains("life: u8 = 90"), "{}", text);
        assert!(text.contains("pool Trail (256) {"), "{}", text);
        assert!(text.contains("px: fixed"), "{}", text);
        assert!(text.contains("fn init() {"), "{}", text);
        // positions go through SectorF32 (spec [[ir_type]] sector_f32) and
        // come back to the entity's Q24.8 cell; r is not a position
        assert!(text.contains("spawn Orb { x: fixed(sector_f32(1.0))  y: fixed(sector_f32(2.0))  z: fixed(sector_f32(3.0))  r: 1.25 };"), "{}", text);
        assert!(text.contains("fn update() {"), "{}", text);
        assert!(text.contains("key(#fire)"), "{}", text);
        assert!(text.contains("drawq(#orbs, fixed(sector_f32(e.x)), fixed(sector_f32(e.y)), fixed(sector_f32(e.z)), e.r, 0, 0x8844CCFF);"), "{}", text);
        assert!(text.contains("fn draw(e: Orb) {"), "{}", text);
        // the line map: every emitted line carries a host line
        assert_eq!(map.len(), text.lines().count());
        // the world block came from host line 2
        let world_line = text.lines().position(|l| l.starts_with("world {")).unwrap();
        assert_eq!(map[world_line].1, 2);
        // the spawn statement came from the host's init body
        let spawn_line = text.lines().position(|l| l.contains("spawn Orb")).unwrap();
        assert!(map[spawn_line].1 >= 10);
    }

    #[test]
    fn precedence_printer_keeps_minimal_parens() {
        let mk = |k: FExprKind| FExpr { span: Span::default(), kind: k };
        let bx = |e: FExpr| Box::new(e);
        let a = || bx(mk(FExprKind::Ident("a".into())));
        let b = || bx(mk(FExprKind::Ident("b".into())));
        let c = || bx(mk(FExprKind::Ident("c".into())));
        // (a + b) * c  and  a + b * c
        let mul_of_add = mk(FExprKind::Binary {
            op: BOp::Mul,
            lhs: bx(mk(FExprKind::Binary { op: BOp::Add, lhs: a(), rhs: b() })),
            rhs: c(),
        });
        assert_eq!(emit_expr(&mul_of_add), "(a + b) * c");
        let add_of_mul = mk(FExprKind::Binary {
            op: BOp::Add,
            lhs: bx(mk(FExprKind::Binary { op: BOp::Mul, lhs: a(), rhs: b() })),
            rhs: c(),
        });
        assert_eq!(emit_expr(&add_of_mul), "a * b + c");
        // right-nested same-op keeps its parens (semantic preservation)
        let right = mk(FExprKind::Binary {
            op: BOp::Add,
            lhs: a(),
            rhs: bx(mk(FExprKind::Binary { op: BOp::Add, lhs: b(), rhs: c() })),
        });
        assert_eq!(emit_expr(&right), "a + (b + c)");
        // sub of sub
        let sub2 = mk(FExprKind::Binary {
            op: BOp::Sub,
            lhs: a(),
            rhs: bx(mk(FExprKind::Binary { op: BOp::Sub, lhs: b(), rhs: c() })),
        });
        assert_eq!(emit_expr(&sub2), "a - (b - c)");
        // -(-x)
        let negneg = mk(FExprKind::Unary {
            op: UOp::Neg,
            expr: bx(mk(FExprKind::Unary { op: UOp::Neg, expr: a() })),
        });
        assert_eq!(emit_expr(&negneg), "-(-a)");
        // -(a + b)
        let negadd = mk(FExprKind::Unary {
            op: UOp::Neg,
            expr: bx(mk(FExprKind::Binary { op: BOp::Add, lhs: a(), rhs: b() })),
        });
        assert_eq!(emit_expr(&negadd), "-(a + b)");
        // ternary in a binary
        let tern = mk(FExprKind::Ternary {
            cond: a(),
            then: b(),
            els: c(),
        });
        let sum = mk(FExprKind::Binary { op: BOp::Add, lhs: a(), rhs: bx(tern) });
        assert_eq!(emit_expr(&sum), "a + (a ? b : c)");
    }

    #[test]
    fn compound_assignments_expand() {
        let src = r#"
            interface E { x: fixed; }
            function update(e: E) { e.x += 1.5; e.x -= 0.5; }
        "#;
        let (text, _) = emit_ts(src);
        assert!(text.contains("e.x = e.x + 1.5;"), "{}", text);
        assert!(text.contains("e.x = e.x - 0.5;"), "{}", text);
    }

    #[test]
    fn else_if_chains_print_flat() {
        let src = r#"
            function update() {
              let v = 3;
              if (v == 0) { v = 1; } else if (v == 1) { v = 2; } else { v = 0; }
            }
        "#;
        let (text, _) = emit_ts(src);
        assert!(text.contains("} else if (v == 1) {"), "{}", text);
        assert!(text.contains("} else {"), "{}", text);
    }
}
