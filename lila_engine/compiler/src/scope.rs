//! v53 NAMESPACES + VISIBILITY — the scope layer.
//!
//! `namespace N { ... }` blocks give LILA library-scale name scoping, and
//! `private` markers give per-namespace visibility, WITHOUT moving a single
//! wire byte: this pass runs immediately after the parser (before synth,
//! states, gameplay, the checker, codegen) and leaves behind a namespace-free
//! Program in which every namespaced declaration carries its QUALIFIED name
//! (`a::b::tick`) and every reference resolves to that same spelling. The
//! registries downstream (synth's struct/mixin resolution, the checker's
//! entity/global/fn tables, codegen's index maps, the AOT backends) are all
//! name-keyed — they consume the qualified spellings without knowing they
//! exist, and the .libyte (which carries INDICES, never names) comes out
//! byte-identical to the same declarations spelled flat at the root.
//! That byte-identity is the rung's proof: namespaces compile away exactly.
//!
//! THE LOOKUP LAW (one rule, inner-to-outer):
//!   - a BARE name resolves in the current namespace first, then each
//!     enclosing namespace, then the root (lexical scoping; an inner
//!     declaration shadows an outer one);
//!   - a QUALIFIED name (`a::b::x`) resolves from the ROOT of the namespace
//!     tree — the only way to reach INTO a namespace from outside it;
//!   - locals (params, lets, for-loop vars) shadow everything, exactly as
//!     the checker's env-first resolution already orders it.
//!
//! THE VISIBILITY LAW: `private` marks a declaration visible only within its
//! declaring namespace — including nested namespaces inside it. A bare
//! reference can never violate privacy (you can only bare-reference what
//! encloses you); a qualified one can, and fires by name. Private ENTITY and
//! POOL FIELDS are the one typed case — base-variable types only exist after
//! the checker, so the marker rides FieldDecl.private and the CHECKER
//! enforces it (see check_field_privacy). The marker itself has no wire
//! footprint: a cart with and without `private` compiles byte-identically.
//!
//! THE ROOT-ONLY LAW (parser-enforced, restated here for the record): host
//! entry fns (init/start/update/draw, scene fns, table members) and host
//! blocks (game/sprite/music/scene/table/collide/...) live at the root
//! namespace. Engine-invoked LIBRARY hooks — every-timers, collide handlers,
//! signal handlers, level legends — may be namespaced and are referenced by
//! qualified name.
//!
//! THE SIDE TABLE: the parser records one ScopeMark per namespaced (or
//! `private`) declaration. Marks are append-stable through the later passes
//! (synth/gameplay/states only push), so the surviving marks also serve the
//! checker's typed privacy rules.

use crate::ast::*;
use std::collections::{HashMap, HashSet};

/// Which registry a member lives in (for kind-checked reference positions).
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum Reg {
    Entity,
    Fn,
    Global,
    Garr,
    Pool,
    Dict,
    Struct,
    Mixin,
}

impl Reg {
    fn what(&self) -> &'static str {
        match self {
            Reg::Entity => "an entity",
            Reg::Fn => "a fn",
            Reg::Global => "a global",
            Reg::Garr => "an array",
            Reg::Pool => "a pool",
            Reg::Dict => "a dict",
            Reg::Struct => "a struct",
            Reg::Mixin => "a mixin",
        }
    }
}

#[derive(Debug, Clone)]
struct Member {
    reg: Reg,
    /// declaring namespace (None = root)
    ns: Option<String>,
    private: bool,
}

/// Expression-call builtin names — a BARE call name that matches one of
/// these keeps the root-namespace semantics (the builtin wins in expression
/// position; a namespaced fn with the same name is reached by qualifying).
/// Mirrors check_builtin's match arms; the qualified form always wins.
const BUILTIN_CALLS: &[&str] = &[
    "key", "sin", "cos", "ang", "f32", "f64", "fsin", "fcos", "fsqrt", "fabs", "v4u", "v4uadd",
    "v4f", "v4fdot", "fixed", "int", "rand", "asset", "anim", "count", "mget",
    "mlen", "noise1", "noise2", "mnext", "frame", "ray", "astar", "sign",
    "smoothstep", "move_to", "repeat", "pingpong", "delta_ang", "lerp_ang",
    "damp", "saved", "savedf", "dist", "atan2", "rad", "swept_hit", "proj3", "projx",
    "projy", "projok", "alen", "min", "max", "abs", "clamp", "lerp",
    "key_pressed", "key_released", "dist_nearest",
    "action_value", "action_pressed", "action_just_pressed", "action_just_released",
    "sim_seed", "sim_random", "sim_rng_u32", "sim_dt", "sim_elapsed", "sim_now_ms",
    "sim_sin", "sim_cos", "sim_atan2", "sim_exp", "sim_pow",
    "sim_grid_circle", "sim_grid_box",
    "phys_overlap", "phys_ray", "phys_status", "phys_add_body", "phys_step",
    "phys_body_grounded",
    "nav_load", "nav_agent_init", "nav_set_goal", "nav_path_len", "nav_agent_read", "nav_avoid_step",
    "skel_load", "skel_step", "ik_two_bone", "gltf_load",
    "tile_load", "tile_solid_at", "tile_draw",
    "audio_clip_load", "audio_bus", "audio_play", "audio_stop",
    "ogg_decode_load",
    "audio_fx_add", "audio_fx_clear",
    "dom_create_shader", "dom_shader_source", "dom_compile_shader", "dom_create_program",
    "dom_attach_shader", "dom_link_program", "dom_use_program", "dom_get_attrib_location",
    "dom_get_uniform_location", "dom_enable_vertex_attrib_array", "dom_vertex_attrib_pointer",
    "dom_uniform_matrix4fv", "dom_uniform3f", "dom_uniform4f", "dom_uniform1f", "dom_uniform1i",
    "dom_clear_color", "dom_clear", "dom_cap", "dom_viewport", "dom_draw_elements",
    "dom_draw_arrays", "dom_create_buffer", "dom_bind_buffer", "dom_buffer_data", "dom_present",
    "dom_canvas_clear", "dom_canvas_set_fill", "dom_canvas_set_stroke", "dom_canvas_fill_rect",
    "dom_canvas_stroke_rect", "dom_canvas_fill_text", "dom_canvas_arc", "dom_canvas_round_rect",
    "dom_canvas_create_linear_gradient", "dom_canvas_create_radial_gradient",
    "dom_canvas_add_color_stop", "dom_canvas_set_fill_gradient", "dom_canvas_save",
    "dom_canvas_restore", "dom_canvas_translate", "dom_canvas_scale", "dom_canvas_rotate",
    "dom_canvas_present",
    "dom_audio_create_gain", "dom_audio_create_oscillator", "dom_audio_create_buffer_source",
    "dom_audio_set_gain", "dom_audio_set_frequency", "dom_audio_set_waveform",
    "dom_audio_set_buffer", "dom_audio_connect", "dom_audio_start", "dom_audio_stop",
    "dom_audio_destination", "dom_audio_render",
    "dom_input_begin_frame", "dom_input_key_down", "dom_input_key_pressed",
    "dom_input_touch_active", "dom_input_touch_phase", "dom_input_touch_x",
    "dom_input_touch_y", "dom_input_request_animation_frame", "dom_input_now_ms",
    "dom_js",
    "jsrt",
    "dom_ui_set_text", "dom_ui_text_char", "dom_ui_text_key", "dom_ui_text_shift",
    "dom_ui_text_len", "dom_ui_text_char_at", "dom_ui_text_caret", "dom_ui_text_sel",
    "dom_ui_text_submitted", "dom_ui_set_rich", "dom_ui_set_select", "dom_ui_set_slider",
    "dom_ui_set_tabs", "dom_ui_set_scroll", "dom_ui_scroll_to", "dom_ui_scroll_by",
    "dom_ui_pointer", "dom_ui_wheel", "dom_ui_nav", "dom_ui_nav_stick", "dom_ui_accept",
    "dom_ui_tab_step", "dom_ui_focus_set", "dom_ui_draw", "dom_ui_focus", "dom_ui_rect",
    "dom_ui_scroll_of", "dom_ui_scroll_max", "dom_ui_slider_value", "dom_ui_select_index",
    "dom_ui_select_open", "dom_ui_tab_index",
    "dom_ui_tree_index", "dom_ui_tree_step", "dom_ui_set_tree", "dom_ui_tree_changed",
    "dom_ui_editor_dirty", "dom_ui_editor_set_dirty", "dom_ui_parse_fixed", "dom_ui_parse_int",
    "dom_ui_copy_str", "dom_ui_append_str", "dom_ui_append_int", "dom_ui_append_fixed",
    "dom_ui_export_begin", "dom_ui_export_str", "dom_ui_export_int", "dom_ui_export_fixed",
    "dom_ui_editor_save_done", "dom_ui_editor_save_seq", "dom_ui_editor_export_len",
    "dom_ui_export_nl", "dom_ui_str_eq", "dom_ui_str_append_char", "dom_ui_export_hex2",
    "dom_ui_str_append_hex2",
    "dom_ui_gizmo_set_node", "dom_ui_gizmo_pos_x", "dom_ui_gizmo_pos_y", "dom_ui_gizmo_pos_z",
    "dom_ui_gizmo_active", "dom_ui_gizmo_released", "dom_ui_gizmo_finish", "dom_ui_gizmo_set_snap",
    "dom_ui_undo_begin", "dom_ui_undo_before", "dom_ui_undo_after", "dom_ui_undo_name_before",
    "dom_ui_undo_name_after", "dom_ui_undo_commit", "dom_ui_undo_pop", "dom_ui_redo_pop",
    "dom_ui_applied_node", "dom_ui_applied_field", "dom_ui_applied_fixed", "dom_ui_applied_int",
    "dom_ui_applied_copy_name", "dom_ui_applied_clear",
    "dom_ui_tt_toggle_pause", "dom_ui_tt_step", "dom_ui_tt_scrub", "dom_ui_tt_overlay",
    "dom_ui_tt_overlay_on", "dom_ui_tt_read_only", "dom_ui_tt_live_frame",
    "dom_ui_fsm_set_counts", "dom_ui_fsm_set_node", "dom_ui_fsm_set_edge",
    "dom_ui_fsm_set_current", "dom_ui_fsm_sel_kind", "dom_ui_fsm_sel_index",
    "dom_ui_fsm_dirty", "dom_ui_fsm_clear_dirty", "dom_ui_fsm_pan",
    "dom_ui_fsm_set_dirty", "dom_ui_fsm_sel_changed",
    "dom_ui_anim_set_info", "dom_ui_anim_set_track", "dom_ui_anim_set_kf",
    "dom_ui_anim_set_playhead", "dom_ui_anim_sel_kind", "dom_ui_anim_sel_index",
    "dom_ui_anim_sel_changed", "dom_ui_anim_dirty", "dom_ui_anim_clear_dirty",
    "dom_ui_anim_drag_active", "dom_ui_anim_drag_index", "dom_ui_anim_drag_tick",
    "dom_ui_anim_drag_finished", "dom_ui_anim_kf_tick", "dom_ui_anim_kf_value",
    "dom_ui_anim_kf_count", "dom_ui_anim_playhead",
    "dom_ui_tt_view_frame", "dom_ui_tt_depth", "dom_ui_tt_paused",
];

/// Engine-readable register names — a member with one of these names would
/// be shadowed (or shadow something) in exactly the confusing way, so the
/// scope layer fires at declaration time. (Root members already fire in the
/// checker; namespaced members would slip past its literal-name check.)
const ENGINE_REGS: &[&str] = &["cam_x", "cam_y"];

/// Is `current` inside `owner`? (Same namespace, or a nested one.)
/// Shared with the checker's typed privacy rules.
pub(crate) fn within(current: &Option<String>, owner: &Option<String>) -> bool {
    match (current, owner) {
        (Some(c), Some(o)) => c == o || c.starts_with(&format!("{}::", o)),
        // a root declaration is inside nothing but the root
        (None, None) => true,
        _ => false,
    }
}

/// The scope layer's resolver: the member table + the namespace tree.
struct Scope {
    /// qualified spelling -> member
    table: HashMap<String, Member>,
    /// every namespace path that exists (each prefix of every declaring ns)
    ns_set: HashSet<String>,
}

impl Scope {
    /// Resolve a BARE name from namespace context `cur` (None = root),
    /// inner-to-outer. Returns the qualified spelling on a hit.
    fn resolve_bare(&self, cur: &Option<String>, name: &str) -> Option<String> {
        if let Some(c) = cur {
            // try "a::b::name", then "a::name", then the root spelling
            let mut parts: Vec<&str> = c.split("::").collect();
            while !parts.is_empty() {
                let q = format!("{}::{}", parts.join("::"), name);
                if self.table.contains_key(&q) {
                    return Some(q);
                }
                parts.pop();
            }
        }
        if self.table.contains_key(name) {
            return Some(name.to_string());
        }
        None
    }

    /// Is this path (any prefix of it) a namespace?
    fn ns_exists(&self, path: &str) -> bool {
        self.ns_set.contains(path)
    }
}

/// Build the member table from the parser's marks. Also fires the loud
/// declaration-time contract: duplicate members within one namespace (the
/// previously-SILENT duplicate-entity class), engine-register collisions,
/// and `private` at the root (protects nothing).
fn build_scope(prog: &Program) -> Result<Scope, String> {
    let mut table: HashMap<String, Member> = HashMap::new();
    let mut ns_set: HashSet<String> = HashSet::new();
    // the ns of each entity (by index) — root entities have no mark
    let ent_ns: Vec<Option<String>> = (0..prog.entities.len())
        .map(|ei| prog.scope_marks.iter().find_map(|m| match m.kind {
            ScopeKind::Entity { ei: idx } if idx == ei => m.ns.clone(),
            _ => None,
        }))
        .collect();
    // TYPE-NAME uniqueness across entity/struct/mixin, per scope: two
    // entities with the same name in the same namespace used to be SILENT
    // (the checker never compared entity names — the last one won every
    // spawn resolution and the first became unreachable). The scope layer
    // is where names became scoped, so the check lives here.
    {
        let mut seen: HashMap<(Option<String>, String), &'static str> = HashMap::new();
        for (ei, e) in prog.entities.iter().enumerate() {
            let key = (ent_ns[ei].clone(), e.name.clone());
            if let Some(prev) = seen.insert(key, "entity") {
                let where_ = match &ent_ns[ei] {
                    Some(ns) => format!("namespace '{}'", ns),
                    None => "the root namespace".to_string(),
                };
                let _ = prev;
                return Err(format!(
                    "duplicate entity '{}' in {} — rename one of them (or move it to another namespace)",
                    e.name, where_));
            }
        }
        for si in 0..prog.structs.len() {
            let ns = prog.scope_marks.iter().find_map(|m| match m.kind {
                ScopeKind::Struct { si: idx } if idx == si => m.ns.clone(),
                _ => None,
            });
            let key = (ns.clone(), prog.structs[si].name.clone());
            if let Some(prev) = seen.insert(key, "struct") {
                return Err(format!(
                    "duplicate struct '{}' in {} — '{}' and '{}' names must not collide in one scope",
                    prog.structs[si].name,
                    match &ns { Some(n) => format!("namespace '{}'", n), None => "the root namespace".to_string() },
                    prev, "struct"));
            }
        }
        for mi in 0..prog.mixins.len() {
            let ns = prog.scope_marks.iter().find_map(|m| match m.kind {
                ScopeKind::Mixin { mi: idx } if idx == mi => m.ns.clone(),
                _ => None,
            });
            let key = (ns.clone(), prog.mixins[mi].name.clone());
            if let Some(prev) = seen.insert(key, "mixin") {
                return Err(format!(
                    "duplicate mixin '{}' in {} — '{}' and '{}' names must not collide in one scope",
                    prog.mixins[mi].name,
                    match &ns { Some(n) => format!("namespace '{}'", n), None => "the root namespace".to_string() },
                    prev, "mixin"));
            }
        }
    }
    for m in &prog.scope_marks {
        let (name, reg): (String, Reg) = match m.kind {
            ScopeKind::Entity { ei } => (prog.entities[ei].name.clone(), Reg::Entity),
            ScopeKind::Fn { fi } => (prog.fns[fi].name.clone(), Reg::Fn),
            ScopeKind::Global { gi } => (prog.globals[gi].name.clone(), Reg::Global),
            ScopeKind::Garr { gi } => (prog.garrs[gi].name.clone(), Reg::Garr),
            ScopeKind::Pool { pi } => (prog.pools[pi].name.clone(), Reg::Pool),
            ScopeKind::Dict { di } => (prog.dicts[di].name.clone(), Reg::Dict),
            ScopeKind::Struct { si } => (prog.structs[si].name.clone(), Reg::Struct),
            ScopeKind::Mixin { mi } => (prog.mixins[mi].name.clone(), Reg::Mixin),
        };
        // the qualified spelling this declaration will take
        let q = match &m.ns {
            Some(ns) => format!("{}::{}", ns, name),
            None => name.clone(),
        };
        if m.ns.is_none() && m.private {
            return Err(format!(
                "'private' only means something inside a namespace — '{}' at the root is already visible everywhere (wrap it in a `namespace N {{ ... }}` block)",
                name));
        }
        if ENGINE_REGS.contains(&name.as_str()) {
            return Err(format!(
                "namespace member '{}' collides with an engine register (cam_x/cam_y are readable builtins — rename the member)",
                q));
        }
        if let Some(prev) = table.get(&q) {
            if prev.reg == reg {
                let where_ = match &m.ns {
                    Some(ns) => format!("namespace '{}'", ns),
                    None => "the root namespace".to_string(),
                };
                return Err(format!(
                    "duplicate {} '{}' in {} — rename one of them (or move it to another namespace)",
                    reg.what(), name, where_));
            }
        }
        // register every prefix of the declaring namespace in the tree
        if let Some(ns) = &m.ns {
            let mut acc = String::new();
            for seg in ns.split("::") {
                if !acc.is_empty() {
                    acc.push_str("::");
                }
                acc.push_str(seg);
                ns_set.insert(acc.clone());
            }
        }
        table.insert(q, Member { reg, ns: m.ns.clone(), private: m.private });
    }
    Ok(Scope { table, ns_set })
}

/// One reference-resolution step: rewrite `name` in namespace context `cur`
/// into its final spelling, firing the loud contract on the way.
/// `want` kinds-check the resolved member (type positions, calls, arrays...).
fn resolve_name(
    sc: &Scope,
    cur: &Option<String>,
    name: &str,
    want: Option<Reg>,
    line: u32,
) -> Result<String, String> {
    if name.contains("::") {
        // QUALIFIED: the path resolves against each enclosing namespace
        // (inner-to-outer, the same shadowing order as bare names), then
        // as written (the root form). Inside `fx`, `ui::count` finds
        // `fx::ui::count` before ever looking for a root `ui`.
        let mut candidates: Vec<String> = Vec::new();
        if let Some(c) = cur {
            let mut parts: Vec<&str> = c.split("::").collect();
            while !parts.is_empty() {
                candidates.push(format!("{}::{}", parts.join("::"), name));
                parts.pop();
            }
        }
        candidates.push(name.to_string());
        for q in &candidates {
            if let Some(m) = sc.table.get(q) {
                if m.private && !within(cur, &m.ns) {
                    return Err(format!(
                        "line {}: '{}' is private to namespace '{}'",
                        line, q, m.ns.as_deref().unwrap_or("")));
                }
                kind_check(m.reg, want, q, line)?;
                return Ok(q.clone());
            }
        }
        // miss: diagnose WHERE it went wrong — longest namespace prefix
        // of the AS-WRITTEN form
        let segs: Vec<&str> = name.split("::").collect();
        for cut in (1..segs.len()).rev() {
            let path = segs[..cut].join("::");
            if sc.ns_exists(&path) {
                return Err(format!(
                    "line {}: namespace '{}' has no member '{}' — unknown qualified name '{}'",
                    line, path, segs[cut], name));
            }
        }
        return Err(format!(
            "line {}: '{}' is not a namespace (unknown qualified name '{}')",
            line, segs[0], name));
    }
    // bare: inner-to-outer walk. A hit is always within the member's
    // namespace (you can only bare-reference what encloses you), so privacy
    // never fires here — only the kind check.
    if let Some(q) = sc.resolve_bare(cur, name) {
        let m = &sc.table[&q];
        kind_check(m.reg, want, name, line)?;
        return Ok(q);
    }
    // no member by that name: leave it alone — a local, an engine register,
    // an fsm field, or a checker-owned unknown (its error is loud too).
    Ok(name.to_string())
}

fn kind_check(got: Reg, want: Option<Reg>, name: &str, line: u32) -> Result<(), String> {
    if let Some(w) = want {
        // pools iterate in for-loops exactly like entities; both are
        // iteration domains as far as type positions care
        let ok = got == w || (w == Reg::Entity && got == Reg::Pool);
        if !ok {
            return Err(format!(
                "line {}: '{}' is {}, not {}",
                line, name, got.what(), w.what()));
        }
    }
    Ok(())
}

// ---------------------------------------------------------------------------
// the walker
// ---------------------------------------------------------------------------

struct Walker<'a> {
    sc: &'a Scope,
    /// the namespace context of the fn whose body we are walking
    cur: Option<String>,
    locals: Vec<String>,
    /// most recent At-position seen (every parsed statement is wrapped in
    /// one) — the line the fires cite
    cur_line: u32,
}

impl<'a> Walker<'a> {
    fn ident(&self, name: &str) -> bool {
        self.locals.iter().any(|l| l == name)
    }

    /// Rewrite an identifier in VALUE position (globals, arrays, dicts).
    fn value_name(&mut self, name: &mut String, line: u32) -> Result<(), String> {
        if self.ident(name) {
            return Ok(());
        }
        // bare builtin CALL names are handled at the call site; a bare VALUE
        // name never collides with a builtin (builtins only exist in call
        // position), so resolve straight through
        *name = resolve_name(self.sc, &self.cur, name, None, line)?;
        Ok(())
    }

    /// Rewrite a CALL-STATEMENT name: `call f(...)` resolves user fns only
    /// (the checker's call path never sees builtins — a root fn literally
    /// named `sin` is reachable exactly this way, per the v17 rule).
    fn call_name(&mut self, name: &mut String, line: u32) -> Result<(), String> {
        *name = resolve_name(self.sc, &self.cur, name, Some(Reg::Fn), line)?;
        Ok(())
    }

    /// Rewrite an EXPRESSION-call name: builtins take precedence over user
    /// fns in expression position (the root-namespace law). A BARE name
    /// that spells a builtin keeps the builtin; the namespaced fn with the
    /// same name is reached by qualifying (`a::sin(x)`).
    fn expr_call_name(&mut self, name: &mut String, line: u32) -> Result<(), String> {
        if !name.contains("::") && BUILTIN_CALLS.contains(&name.as_str()) {
            return Ok(());
        }
        *name = resolve_name(self.sc, &self.cur, name, Some(Reg::Fn), line)?;
        Ok(())
    }

    fn walk_expr(&mut self, e: &mut Expr, line: u32) -> Result<(), String> {
        match e {
            Expr::Spawn(_, inits) => {
                for (_, a) in inits {
                    self.walk_expr(a, line)?;
                }
            }
            Expr::Ident(name) => self.value_name(name, line)?,
            Expr::Field(base, _) => self.walk_expr(base, line)?,
            Expr::Index(base, ix) => {
                self.walk_expr(base, line)?;
                self.walk_expr(ix, line)?;
            }
            Expr::Unary(_, a) => self.walk_expr(a, line)?,
            Expr::Binary(_, a, b) => {
                self.walk_expr(a, line)?;
                self.walk_expr(b, line)?;
            }
            Expr::Ternary(c, a, b) => {
                self.walk_expr(c, line)?;
                self.walk_expr(a, line)?;
                self.walk_expr(b, line)?;
            }
            Expr::Call(name, args) => {
                self.expr_call_name(name, line)?;
                for a in args.iter_mut() {
                    self.walk_expr(a, line)?;
                }
            }
            Expr::Intrin(..) => {} // post-checking optimizer artifact
            Expr::IntLit(_) | Expr::FixLit(_) | Expr::F32Lit(_) | Expr::F64Lit(_)
            | Expr::I64Lit(_) | Expr::U64Lit(_)  // v54: wide-int literals (no names inside)
            | Expr::BoolLit(_) | Expr::Atom(_) => {}
        }
        Ok(())
    }

    /// Rewrite a TYPE reference in field/param position. The parser hands
    /// unknown type names to Ty::Entity; the scope layer owns the truth, so
    /// it also flips Entity<->Struct when resolution says so.
    fn walk_ty(&mut self, ty: &mut Ty, line: u32) -> Result<(), String> {
        let name = match ty {
            Ty::Entity(n) | Ty::Struct(n) => n,
            _ => return Ok(()),
        };
        if self.ident(name) {
            return Ok(());
        }
        let q = resolve_name(self.sc, &self.cur, name, None, line)?;
        if !q.contains("::") {
            // bare root spelling — nothing to rewrite; keep the variant the
            // parser chose (parse-time struct_names already did root types)
            return Ok(());
        }
        // namespaced: the scope table is the authority on which registry
        // the name lives in — set the variant accordingly
        let reg = self.sc.table[&q].reg;
        match reg {
            Reg::Struct => *ty = Ty::Struct(q),
            Reg::Entity | Reg::Pool => *ty = Ty::Entity(q),
            other => {
                return Err(format!(
                    "line {}: '{}' is {}, not a type",
                    line, q, other.what()));
            }
        }
        Ok(())
    }

    fn walk_block(&mut self, body: &mut Vec<Stmt>) -> Result<(), String> {
        for s in body.iter_mut() {
            self.walk_stmt(s)?;
        }
        Ok(())
    }

    fn walk_stmt(&mut self, s: &mut Stmt) -> Result<(), String> {
        // every parsed statement is wrapped in At{line, col, ..} — carry the
        // position down so the fires are line-accurate
        if let Stmt::At { line, inner, .. } = s {
            let l = *line;
            self.cur_line = l;
            return self.walk_stmt(inner);
        }
        let line = self.cur_line;
        match s {
            Stmt::At { .. } => unreachable!(),
            Stmt::Let(n, e) => {
                self.walk_expr(e, line)?;
                self.locals.push(n.clone());
            }
            Stmt::Assign(target, _, value) => {
                self.walk_expr(target, line)?;
                self.walk_expr(value, line)?;
            }
            Stmt::If(c, t, e) => {
                self.walk_expr(c, line)?;
                self.walk_block(t)?;
                self.walk_block(e)?;
            }
            Stmt::While(c, b) => {
                self.walk_expr(c, line)?;
                self.walk_block(b)?;
            }
            Stmt::For(var, ent, body) => {
                *ent = resolve_name(self.sc, &self.cur, ent, Some(Reg::Entity), line)?;
                self.locals.push(var.clone());
                self.walk_block(body)?;
                self.locals.pop();
            }
            Stmt::ForNum(var, a, b, body) => {
                self.walk_expr(a, line)?;
                self.walk_expr(b, line)?;
                self.locals.push(var.clone());
                self.walk_block(body)?;
                self.locals.pop();
            }
            Stmt::Switch(scrut, arms, dflt) => {
                self.walk_expr(scrut, line)?;
                for (_, b) in arms.iter_mut() {
                    self.walk_block(b)?;
                }
                if let Some(d) = dflt {
                    self.walk_block(d)?;
                }
            }
            Stmt::Spawn(ent, inits) => {
                *ent = resolve_name(self.sc, &self.cur, ent, Some(Reg::Entity), line)?;
                for (_, e) in inits.iter_mut() {
                    self.walk_expr(e, line)?;
                }
            }
            Stmt::Kill(e) | Stmt::Throw(e) | Stmt::Wait(e) => self.walk_expr(e, line)?,
            Stmt::Cam3(a, b, c, d, e) => {
                for x in [a, b, c, d, e].iter_mut() {
                    self.walk_expr(x, line)?;
                }
            }
            Stmt::Draw3d { arr, n, x, y, z, yaw, rgba } => {
                *arr = resolve_name(self.sc, &self.cur, arr, Some(Reg::Garr), line)?;
                for x in [n, x, y, z, yaw, rgba].iter_mut() {
                    self.walk_expr(x, line)?;
                }
            }
            Stmt::DrawQ { x, y, z, r, tok, rgba, obox, emitter, .. } => {
                // v78 STAGED-B: the #arch atom is checker-resolved (an atom
                // id, not a name) — only the value args walk scopes.
                for x in [x, y, z, r, tok, rgba].iter_mut() {
                    self.walk_expr(x, line)?;
                }
                if let Some(o) = obox {
                    for x in [&mut o.hx, &mut o.hy, &mut o.hz, &mut o.rx, &mut o.ry, &mut o.rz] {
                        self.walk_expr(x, line)?;
                    }
                }
                if let Some(em) = emitter {
                    for x in [&mut em.x, &mut em.y, &mut em.dir, &mut em.spread, &mut em.speed, &mut em.rate, &mut em.life, &mut em.size0, &mut em.size1, &mut em.col0, &mut em.col1, &mut em.grav, &mut em.max].iter_mut() {
                        self.walk_expr(x, line)?;
                    }
                }
            }
            Stmt::Draw3DI { verts, idx, nv, ni, x, y, z, yaw, rgba } => {
                *verts = resolve_name(self.sc, &self.cur, verts, Some(Reg::Garr), line)?;
                *idx = resolve_name(self.sc, &self.cur, idx, Some(Reg::Garr), line)?;
                for x in [nv, ni, x, y, z, yaw, rgba].iter_mut() {
                    self.walk_expr(x, line)?;
                }
            }
            Stmt::Draw3DIT { verts, uvs, idx, nv, ni, x, y, z, yaw, tex, rgba } => {
                *verts = resolve_name(self.sc, &self.cur, verts, Some(Reg::Garr), line)?;
                *uvs = resolve_name(self.sc, &self.cur, uvs, Some(Reg::Garr), line)?;
                *idx = resolve_name(self.sc, &self.cur, idx, Some(Reg::Garr), line)?;
                for x in [nv, ni, x, y, z, yaw, tex, rgba].iter_mut() {
                    self.walk_expr(x, line)?;
                }
            }
            Stmt::QuatAA { q, off, ax, ay, az, ang } => {
                *q = resolve_name(self.sc, &self.cur, q, Some(Reg::Garr), line)?;
                for x in [off, ax, ay, az, ang].iter_mut() {
                    self.walk_expr(x, line)?;
                }
            }
            Stmt::QMul { d, doff, a, aoff, b, boff } => {
                for n in [d as &mut String, a as &mut String, b as &mut String] {
                    *n = resolve_name(self.sc, &self.cur, n, Some(Reg::Garr), line)?;
                }
                for x in [doff, aoff, boff].iter_mut() {
                    self.walk_expr(x, line)?;
                }
            }
            Stmt::RotorMul { d, doff, a, aoff, b, boff } => {
                for n in [d as &mut String, a as &mut String, b as &mut String] {
                    *n = resolve_name(self.sc, &self.cur, n, Some(Reg::Garr), line)?;
                }
                for x in [doff, aoff, boff].iter_mut() {
                    self.walk_expr(x, line)?;
                }
            }
            Stmt::RotorPt { d, doff, q, qoff, x, y, z }
            | Stmt::RotorNrm { d, doff, q, qoff, x, y, z } => {
                for n in [d as &mut String, q as &mut String] {
                    *n = resolve_name(self.sc, &self.cur, n, Some(Reg::Garr), line)?;
                }
                for e in [doff, qoff, x, y, z].iter_mut() {
                    self.walk_expr(e, line)?;
                }
            }
            Stmt::M4QT { m, moff, q, qoff, tx, ty, tz } => {
                for n in [m as &mut String, q as &mut String] {
                    *n = resolve_name(self.sc, &self.cur, n, Some(Reg::Garr), line)?;
                }
                for x in [moff, qoff, tx, ty, tz].iter_mut() {
                    self.walk_expr(x, line)?;
                }
            }
            Stmt::M4Mul { d, doff, a, aoff, b, boff } => {
                for n in [d as &mut String, a as &mut String, b as &mut String] {
                    *n = resolve_name(self.sc, &self.cur, n, Some(Reg::Garr), line)?;
                }
                for x in [doff, aoff, boff].iter_mut() {
                    self.walk_expr(x, line)?;
                }
            }
            Stmt::M4Look { m, moff, ex, ey, ez, tx, ty, tz } => {
                *m = resolve_name(self.sc, &self.cur, m, Some(Reg::Garr), line)?;
                for x in [moff, ex, ey, ez, tx, ty, tz].iter_mut() {
                    self.walk_expr(x, line)?;
                }
            }
            Stmt::SkinV { v, voff, m, moff, x, y, z } => {
                for n in [v as &mut String, m as &mut String] {
                    *n = resolve_name(self.sc, &self.cur, n, Some(Reg::Garr), line)?;
                }
                for e in [voff, moff, x, y, z].iter_mut() {
                    self.walk_expr(e, line)?;
                }
            }
            Stmt::Camera(a, b) | Stmt::Save(a, b) => {
                self.walk_expr(a, line)?;
                self.walk_expr(b, line)?;
            }
            Stmt::Draw(_, x, y, r, sc, rgba) => {
                for e in [x, y, r, sc, rgba].iter_mut() {
                    self.walk_expr(e, line)?;
                }
            }
            Stmt::DrawText(_, x, y, rgba) => {
                for e in [x, y, rgba].iter_mut() {
                    self.walk_expr(e, line)?;
                }
            }
            Stmt::DrawNum(v, x, y, rgba) | Stmt::DrawNumZ(v, _, x, y, rgba) => {
                for e in [v, x, y, rgba].iter_mut() {
                    self.walk_expr(e, line)?;
                }
            }
            Stmt::CallStmt(name, args) => {
                self.call_name(name, line)?;
                for a in args.iter_mut() {
                    self.walk_expr(a, line)?;
                }
            }
            // tables are root-only declarations — their names never mangle;
            // the entity var is a local of the call site
            Stmt::CallTable(_, key, _) => self.walk_expr(key, line)?,
            Stmt::Return(e) => {
                if let Some(e) = e {
                    self.walk_expr(e, line)?;
                }
            }
            // gameplay-generated (never present pre-synth); walked for
            // completeness — the entity names ride as plain strings
            Stmt::ForMask(_, _, _, body) => self.walk_block(body)?,
            Stmt::SpatScan(_, _, _, _, _, _) | Stmt::SpatScanMerged(_, _, _) => {}
            Stmt::PoolPush(pool, inits) => {
                *pool = resolve_name(self.sc, &self.cur, pool, Some(Reg::Pool), line)?;
                for (_, e) in inits.iter_mut() {
                    self.walk_expr(e, line)?;
                }
            }
            Stmt::PoolRemove(e) => self.walk_expr(e, line)?,
            Stmt::State(_, body) => self.walk_block(body)?,
            Stmt::GotoState(_) => {}
            Stmt::MapPut(d, k, v) => {
                *d = resolve_name(self.sc, &self.cur, d, Some(Reg::Dict), line)?;
                self.walk_expr(k, line)?;
                self.walk_expr(v, line)?;
            }
            Stmt::MapDel(d, k) => {
                *d = resolve_name(self.sc, &self.cur, d, Some(Reg::Dict), line)?;
                self.walk_expr(k, line)?;
            }
            Stmt::PSort(pool, _, _) => {
                *pool = resolve_name(self.sc, &self.cur, pool, Some(Reg::Pool), line)?;
            }
            Stmt::QPush(q, v) | Stmt::SPush(q, v) => {
                *q = resolve_name(self.sc, &self.cur, q, Some(Reg::Garr), line)?;
                self.walk_expr(v, line)?;
            }
            Stmt::AFill(a, v) => {
                *a = resolve_name(self.sc, &self.cur, a, Some(Reg::Garr), line)?;
                self.walk_expr(v, line)?;
            }
            Stmt::ACopy(d, s, n) => {
                *d = resolve_name(self.sc, &self.cur, d, Some(Reg::Garr), line)?;
                *s = resolve_name(self.sc, &self.cur, s, Some(Reg::Garr), line)?;
                self.walk_expr(n, line)?;
            }
            Stmt::AShuf(a, n) => {
                *a = resolve_name(self.sc, &self.cur, a, Some(Reg::Garr), line)?;
                self.walk_expr(n, line)?;
            }
            Stmt::TryCatch { body, catch_var, catch_body } => {
                self.walk_block(body)?;
                self.locals.push(catch_var.clone());
                self.walk_block(catch_body)?;
                self.locals.pop();
            }
            Stmt::AudioReset => {}
            Stmt::AudioListener(args) => {
                for x in args.iter_mut() { self.walk_expr(x, line)?; }
            }
            Stmt::LightRadius(v) | Stmt::ShadowPcss(v) | Stmt::ShadowCasters(v) => self.walk_expr(v, line)?,
            Stmt::AudioLoad { id, src, off, len, rate } => {
                *src = resolve_name(self.sc, &self.cur, src, Some(Reg::Garr), line)?;
                for x in [id, off, len, rate].iter_mut() { self.walk_expr(x, line)?; }
            }
            Stmt::AudioStop(v) => self.walk_expr(v, line)?,
            Stmt::AudioGain(v, g) => {
                self.walk_expr(v, line)?;
                self.walk_expr(g, line)?;
            }
            Stmt::AudioMix(n) => self.walk_expr(n, line)?,
            Stmt::StrSet(id, src) | Stmt::StrAppend(id, src) => {
                self.walk_expr(id, line)?;
                match src {
                    StrSource::Text(_) => {}
                    StrSource::Arr(arr, off, len) => {
                        *arr = resolve_name(self.sc, &self.cur, arr, Some(Reg::Garr), line)?;
                        self.walk_expr(off, line)?;
                        self.walk_expr(len, line)?;
                    }
                }
            }
            Stmt::StrClear(id) => self.walk_expr(id, line)?,
            Stmt::StrInt(id, v, slot, width) => {
                for x in [id, v, slot, width].iter_mut() { self.walk_expr(x, line)?; }
            }
            Stmt::TexSet { tile, src, off, w, h } => {
                *src = resolve_name(self.sc, &self.cur, src, Some(Reg::Garr), line)?;
                for x in [tile, off, w, h].iter_mut() { self.walk_expr(x, line)?; }
            }
            Stmt::MeshTile { verts, tile, repeat, filter } => {
                *verts = resolve_name(self.sc, &self.cur, verts, Some(Reg::Garr), line)?;
                for x in [tile, repeat].iter_mut() { self.walk_expr(x, line)?; }
                if let Some(fe) = filter { self.walk_expr(fe, line)?; }
            }
            Stmt::PhysReset => {}
            Stmt::PhysAddBox { cx, cy, cz, hx, hy, hz, q, qoff } => {
                *q = resolve_name(self.sc, &self.cur, q, Some(Reg::Garr), line)?;
                for x in [cx, cy, cz, hx, hy, hz, qoff].iter_mut() { self.walk_expr(x, line)?; }
            }
            Stmt::PhysAddSphere { cx, cy, cz, r } => {
                for x in [cx, cy, cz, r].iter_mut() { self.walk_expr(x, line)?; }
            }
            Stmt::PhysAddCapsule { ax, ay, az, bx, by, bz, r } => {
                for x in [ax, ay, az, bx, by, bz, r].iter_mut() { self.walk_expr(x, line)?; }
            }
            Stmt::PhysHit { out, off, index } => {
                *out = resolve_name(self.sc, &self.cur, out, Some(Reg::Garr), line)?;
                for x in [off, index].iter_mut() { self.walk_expr(x, line)?; }
            }
            Stmt::PhysRayHit { out, off } => {
                *out = resolve_name(self.sc, &self.cur, out, Some(Reg::Garr), line)?;
                self.walk_expr(off, line)?;
            }
            Stmt::PhysGravity { x, y, z } => {
                for e in [x, y, z].iter_mut() { self.walk_expr(e, line)?; }
            }
            Stmt::PhysSetBodyVel { id, vx, vy, vz } => {
                for e in [id, vx, vy, vz].iter_mut() { self.walk_expr(e, line)?; }
            }
            Stmt::PhysGetBodyPos { id, out, off } | Stmt::PhysGetBodyVel { id, out, off } => {
                *out = resolve_name(self.sc, &self.cur, out, Some(Reg::Garr), line)?;
                self.walk_expr(id, line)?;
                self.walk_expr(off, line)?;
            }
            Stmt::PhysSetBodyAngVel { id, wx, wy, wz } => {
                for e in [id, wx, wy, wz].iter_mut() { self.walk_expr(e, line)?; }
            }
            Stmt::PhysGetBodyAngVel { id, out, off } | Stmt::PhysGetBodyRot { id, out, off } => {
                *out = resolve_name(self.sc, &self.cur, out, Some(Reg::Garr), line)?;
                self.walk_expr(id, line)?;
                self.walk_expr(off, line)?;
            }
            Stmt::PhysApplyImpulse { id, ix, iy, iz, px, py, pz } => {
                for e in [id, ix, iy, iz, px, py, pz].iter_mut() { self.walk_expr(e, line)?; }
            }
            Stmt::PhysApplyTorqueImpulse { id, tx, ty, tz } => {
                for e in [id, tx, ty, tz].iter_mut() { self.walk_expr(e, line)?; }
            }
            Stmt::PhysSetSolver { iterations, slop, threshold } => {
                for e in [iterations, slop, threshold].iter_mut() { self.walk_expr(e, line)?; }
            }
            Stmt::Break | Stmt::Continue
            | Stmt::Sfx(_) | Stmt::Music(_) | Stmt::StopMusic | Stmt::Shake(_)
            | Stmt::Goto(_) | Stmt::Emit(_) | Stmt::MusicVol(_) | Stmt::FsmStep(_) => {}
        }
        Ok(())
    }
}

/// The scope layer entry point: resolve, rewrite, qualify, strip. Runs
/// BEFORE synth::expand (every later pass sees a namespace-free Program).
/// Returns build-report rows in the synth convention.
pub fn expand(prog: &mut Program) -> Result<Vec<(String, String)>, String> {
    let sc = build_scope(prog)?;

    // pass 1: rewrite every reference through the scope table
    let fn_ns: Vec<Option<String>> = (0..prog.fns.len())
        .map(|fi| prog.scope_marks.iter().find_map(|m| match m.kind {
            ScopeKind::Fn { fi: idx } if idx == fi => m.ns.clone(),
            _ => None,
        }))
        .collect();
    for fi in 0..prog.fns.len() {
        let cur = fn_ns[fi].clone();
        let fline = prog.fns[fi].line;
        let params: Vec<String> = prog.fns[fi].params.iter().map(|(n, _)| n.clone()).collect();
        let mut w = Walker { sc: &sc, cur, locals: params, cur_line: fline };
        for (_, pty) in prog.fns[fi].params.iter_mut() {
            w.walk_ty(pty, fline)?;
        }
        w.walk_block(&mut prog.fns[fi].body)?;
    }

    // entity field types + prefab parents + mixin uses
    for ei in 0..prog.entities.len() {
        let cur = prog.scope_marks.iter().find_map(|m| match m.kind {
            ScopeKind::Entity { ei: idx } if idx == ei => m.ns.clone(),
            _ => None,
        });
        let mut w = Walker { sc: &sc, cur, locals: Vec::new(), cur_line: 0 };
        for f in prog.entities[ei].fields.iter_mut() {
            w.walk_ty(&mut f.ty, 0)?;
        }
        if let Some(from) = prog.entities[ei].from.as_mut() {
            *from = resolve_name(&sc, &w.cur, from, Some(Reg::Entity), 0)?;
        }
        for u in prog.entities[ei].uses.iter_mut() {
            *u = resolve_name(&sc, &w.cur, u, Some(Reg::Mixin), 0)?;
        }
    }
    // global + pool + struct + mixin field types
    for gi in 0..prog.globals.len() {
        let cur = prog.scope_marks.iter().find_map(|m| match m.kind {
            ScopeKind::Global { gi: idx } if idx == gi => m.ns.clone(),
            _ => None,
        });
        let mut w = Walker { sc: &sc, cur, locals: Vec::new(), cur_line: 0 };
        w.walk_ty(&mut prog.globals[gi].ty, 0)?;
    }
    for pi in 0..prog.pools.len() {
        let cur = prog.scope_marks.iter().find_map(|m| match m.kind {
            ScopeKind::Pool { pi: idx } if idx == pi => m.ns.clone(),
            _ => None,
        });
        let mut w = Walker { sc: &sc, cur, locals: Vec::new(), cur_line: 0 };
        for f in prog.pools[pi].fields.iter_mut() {
            w.walk_ty(&mut f.ty, 0)?;
        }
    }
    for si in 0..prog.structs.len() {
        let cur = prog.scope_marks.iter().find_map(|m| match m.kind {
            ScopeKind::Struct { si: idx } if idx == si => m.ns.clone(),
            _ => None,
        });
        let mut w = Walker { sc: &sc, cur, locals: Vec::new(), cur_line: 0 };
        for f in prog.structs[si].fields.iter_mut() {
            w.walk_ty(&mut f.ty, 0)?;
        }
    }
    for mi in 0..prog.mixins.len() {
        let cur = prog.scope_marks.iter().find_map(|m| match m.kind {
            ScopeKind::Mixin { mi: idx } if idx == mi => m.ns.clone(),
            _ => None,
        });
        let mut w = Walker { sc: &sc, cur, locals: Vec::new(), cur_line: 0 };
        for f in prog.mixins[mi].fields.iter_mut() {
            w.walk_ty(&mut f.ty, 0)?;
        }
        for u in prog.mixins[mi].uses.iter_mut() {
            *u = resolve_name(&sc, &w.cur, u, Some(Reg::Mixin), 0)?;
        }
    }

    // root-level constructs whose references may be qualified INTO
    // namespaces: collide sides + handlers, signal handlers, level legends,
    // fsm guards (fsms are root-only; their guards may still qualify)
    for c in prog.collides.iter_mut() {
        c.a = resolve_name(&sc, &None, &c.a, Some(Reg::Entity), 0)?;
        c.b = resolve_name(&sc, &None, &c.b, Some(Reg::Entity), 0)?;
        c.handler = resolve_name(&sc, &None, &c.handler, Some(Reg::Fn), 0)?;
    }
    for sig in prog.signals.iter_mut() {
        for h in sig.handlers.iter_mut() {
            *h = resolve_name(&sc, &None, h, Some(Reg::Fn), 0)?;
        }
    }
    for lv in prog.levels.iter_mut() {
        for (_, f) in lv.legend.iter_mut() {
            *f = resolve_name(&sc, &None, f, Some(Reg::Fn), 0)?;
        }
    }
    for fsm in prog.fsms.iter_mut() {
        let mut w = Walker { sc: &sc, cur: None, locals: Vec::new(), cur_line: 0 };
        for (_, guards) in fsm.states.iter_mut() {
            for (g, _) in guards.iter_mut() {
                w.walk_expr(g, 0)?;
            }
        }
    }

    // pass 2: qualify the declaration names themselves — the registries
    // downstream are name-keyed, so the qualified spelling IS the member
    for m in &prog.scope_marks {
        match m.kind {
            ScopeKind::Entity { ei } => {
                if let Some(ns) = &m.ns {
                    prog.entities[ei].name = format!("{}::{}", ns, prog.entities[ei].name);
                }
            }
            ScopeKind::Fn { fi } => {
                if let Some(ns) = &m.ns {
                    prog.fns[fi].name = format!("{}::{}", ns, prog.fns[fi].name);
                }
            }
            ScopeKind::Global { gi } => {
                if let Some(ns) = &m.ns {
                    prog.globals[gi].name = format!("{}::{}", ns, prog.globals[gi].name);
                }
            }
            ScopeKind::Garr { gi } => {
                if let Some(ns) = &m.ns {
                    prog.garrs[gi].name = format!("{}::{}", ns, prog.garrs[gi].name);
                }
            }
            ScopeKind::Pool { pi } => {
                if let Some(ns) = &m.ns {
                    prog.pools[pi].name = format!("{}::{}", ns, prog.pools[pi].name);
                }
            }
            ScopeKind::Dict { di } => {
                if let Some(ns) = &m.ns {
                    prog.dicts[di].name = format!("{}::{}", ns, prog.dicts[di].name);
                }
            }
            ScopeKind::Struct { si } => {
                if let Some(ns) = &m.ns {
                    prog.structs[si].name = format!("{}::{}", ns, prog.structs[si].name);
                }
            }
            ScopeKind::Mixin { mi } => {
                if let Some(ns) = &m.ns {
                    prog.mixins[mi].name = format!("{}::{}", ns, prog.mixins[mi].name);
                }
            }
        }
    }

    // report rows (the synth convention: (key, detail))
    let n_ns = sc.ns_set.len();
    let n_private = prog.scope_marks.iter().filter(|m| m.private).count();
    let n_marks = prog.scope_marks.len();
    let rows = vec![(
        "namespaces".to_string(),
        format!(
            "{} namespace(s), {} namespaced/private declaration(s), {} private — compiled away (wire untouched)",
            n_ns, n_marks, n_private),
    )];
    Ok(rows)
}
