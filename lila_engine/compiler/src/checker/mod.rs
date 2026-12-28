//! LILA semantic checker.
//! - context-sensitive #Atom resolution into per-domain u16 tables
//! - Q24.8 / int / bool / ang / entity typing with implicit int→fixed widening
//! - bit-width inference for `u`/`s` fields (min 4 bits)
//! - typed-field registry (bit offsets in dense rows / cold rows / globals)
//! - sprite baking: polygon → triangle fan → 14-byte quantized vertices
//! - anim compression: RDP simplify + Catmull-Rom → Hermite control points

use crate::ast::*;
use std::collections::{HashMap, HashSet};

mod assets;
pub(crate) mod expr;
pub(crate) mod layout;
mod stmt;

// internal wiring (the split modules call each other through here)
pub(crate) use layout::{bits_for_uint, build_fields, wrap_entity_fields};
pub(crate) use assets::{bake_sprite, compress_anim};
pub(crate) use stmt::check_block;
use expr::expr_type;

#[derive(Debug, Clone, Copy, PartialEq)]
pub enum VT { Fixed, Int, Bool, Ang, Ent(usize), Pool(usize), F32, F64, DD, Vec4Fixed, Vec4U8, Thread(usize), I64, U64 }

pub const GLOBAL_ENT: u8 = 0xFF;

/// v53 NAMESPACES: the typed privacy rule for private entity/pool FIELDS.
/// The owner's declaring namespace is compared against the ACCESSING fn's
/// namespace (a nested namespace sees its ancestors' private members).
/// Identifier-level privacy (fns/globals/arrays/pools/dicts) is enforced
/// by the scope layer, which resolves those references; fields need the
/// checker because base-variable types only exist here.
pub(crate) fn check_field_privacy(
    pos: &str, owner_name: &str, owner_ns: &Option<String>,
    field: &str, private: bool, f: &FnInfo,
) -> Result<(), String> {
    if !private {
        return Ok(());
    }
    if !crate::scope::within(&f.ns, owner_ns) {
        return Err(format!(
            "{}: field '{}.{}' is private to namespace '{}'",
            pos, owner_name, field, owner_ns.as_deref().unwrap_or("")));
    }
    Ok(())
}

/// v20 POOLS: max pools per game and max fields per pool. MUST mirror
/// runtime core.zig MAX_POOLS / MAX_PFIELDS (the Rust side has no view of
/// the Zig constants; the sync is pinned by the zig test suite).
pub const MAX_POOLS_SYNC: usize = 32;
pub const MAX_PFIELDS_SYNC: usize = 16;

#[derive(Debug, Clone)]
pub struct FieldInfo {
    pub name: String,
    pub vt: VT,        // Fixed | Int | Bool | Ang (never Ent)
    pub signed: bool,  // sN fields: sign-extended loads (bits|0x80 on wire)
    pub bits: u8,
    pub cold: bool,
    pub off_bits: u16, // bit offset within dense row (or cold row, or globals block)
    pub c_off_bits: u16,
    pub default: i32,  // raw value bits
    /// v53 NAMESPACES: `private hp: u8` — reachable only from the declaring
    /// namespace (check_field_privacy). Compile-time only: never reaches
    /// codegen or the wire.
    pub private: bool,
}

#[derive(Debug, Clone)]
pub struct EntityInfo {
    pub name: String,
    pub fields: Vec<FieldInfo>,
    pub row_bytes: u16,     // dense row size
    pub cold_bytes: u16,    // cold row size
    pub max_live: u32,
    /// v53: the declaring namespace (None = root) — the privacy rule for
    /// private fields compares this against the accessing fn's namespace.
    pub ns: Option<String>,
}

/// v11 ARRAYS: a validated fixed-capacity array. `ent` = GLOBAL_ENT for
/// game-wide arrays, else the owning entity type. Elements are RAW 32-bit
/// cells (the VM value model) in a dedicated flat-memory plane — arrays
/// never touch the bit-packed field layout or the SoA repack.
#[derive(Debug, Clone)]
pub struct ArrInfo {
    pub name: String,
    pub elem: VT,
    /// v32.1: the ORIGINAL element type (the VT collapses every int width
    /// to VT::Int, losing the store-mask width). The draw3di/draw3dit
    /// index and uv planes are read as raw i32 cells by the engine: a
    /// `fixed` element stores 2 as 512 (Q24.8) so every index lands past
    /// nv and every tri drops SILENTLY (the vacuous-cart lesson), and a
    /// narrow int element masks high indices (300 stores as 44 in u8).
    /// The checker enforces both from this field.
    pub elem_ty: Ty,
    pub cap: u32,
    /// v17: per-axis extents (EMPTY = 1-D legacy). For 2-D grids this is
    /// [rows, cols]; `cap` stays the total cell count so the wire format
    /// and the runtime plane layout are untouched.
    pub dims: Vec<u32>,
    pub ent: u8,
}

/// v20 POOLS: a validated dynamic side table. Fields are full 32-bit cells
/// (no bit packing — the SoA repacker's core entity rows are untouched by
/// design; pools ARE the append-only side-table escape hatch).
#[derive(Debug, Clone)]
pub struct PoolFieldInfo {
    pub name: String,
    pub vt: VT,
    pub default: i32, // raw cell value (fixed = Q24.8 raw)
    /// v53: private pool field — namespace-scoped visibility, checked like
    /// entity fields.
    pub private: bool,
}

#[derive(Debug, Clone)]
pub struct PoolInfo {
    pub name: String,
    pub cap: u32,
    pub fields: Vec<PoolFieldInfo>,
    /// v53: the declaring namespace (None = root).
    pub ns: Option<String>,
}

/// v21 DICTS: a validated deterministic table — u32 keys -> u32 values,
/// power-of-two slot count, engine-side linear probing. Snapshot-safe by
/// construction (the table lives in the flat image tail inside c.mem).
#[derive(Debug, Clone)]
pub struct DictInfo {
    pub name: String,
    pub cap: u32, // slots (power of two)
}

/// v20 SIGNALS: a validated event binding — atom -> handler fn indices
/// (declaration order = fire order). The atom is compile-time glue only.
#[derive(Debug, Clone)]
pub struct SignalInfo {
    pub atom: u16,
    pub handlers: Vec<usize>, // fn indices
}

#[derive(Debug, Clone)]
pub struct TypedField {
    pub ent: u8,       // entity index or GLOBAL_ENT
    pub field: u16,    // index into entity fields (or globals)
    pub off_bits: u16, // dense offset (globals use this too)
    pub signed: bool,
    pub bits: u8,
    pub vt: VT,
    pub cold: bool,
    pub c_off_bits: u16,
}

#[derive(Debug, Clone, Copy)]
pub struct V16 {
    pub x: i16, pub y: i16, // i16 pixel-space (sprite-local)
    pub u: u16, pub v: u16, // u16 texture/procedural coords
    pub rgba: u32,
    pub tok: u16, // bit0 additive, bits1-2 pattern, bits3+ reserved
}

#[derive(Debug, Clone)]
pub struct SpriteInfo {
    pub atom: u16,
    pub verts: Vec<V16>, // triangle soup
}

#[derive(Debug, Clone)]
pub struct VoiceInfo {
    pub wave: u8, // 0 square 1 tri 2 noise 3 saw
    pub vol: u8,
    pub rows: Vec<u16>,
}

#[derive(Debug, Clone)]
pub struct MusicInfo {
    pub atom: u16,
    pub bpm: u32,
    pub voices: Vec<VoiceInfo>,
}

#[derive(Debug, Clone)]
pub struct SfxInfo {
    pub atom: u16,
    pub wave: u8,
    pub freq: i32,
    pub sweep: i32,
    pub decay: i32,
    pub vol: u32,
    /// v8 OPTIMIZER subsystem 4: build-time fitted synthesis program.
    /// kind: 0..3 legacy waves (square/tri/noise/saw), 4 = FM, 5 = additive.
    /// `fitted` is None for legacy programs (identical v1..v2 wire format).
    pub kind: u8,
    pub fitted: Option<crate::opt::audio::FittedModel>,
}

/// v8 OPTIMIZER subsystem 5: a validated, compiled-into-tables state machine.
#[derive(Debug, Clone)]
pub struct FsmInfo {
    pub atom: u16,
    pub name: String,
    pub entity: usize,   // owning entity type index
    pub states: Vec<String>,
    /// per state: (predicate expr over the owning entity's fields, target state index)
    pub guards: Vec<Vec<(Expr, usize)>>,
    pub line: u32,
}

#[derive(Debug, Clone)]
pub struct AnimSeg {
    pub t0: u16,
    pub p0: i32, pub m0: i32,
    pub p1: i32, pub m1: i32,
}

#[derive(Debug, Clone)]
pub struct AnimInfo {
    pub atom: u16,
    pub duration: u16,
    pub segs: Vec<AnimSeg>,
}

#[derive(Debug, Clone, Copy, PartialEq)]
pub enum FnKind { Init, Update0, FsmUpdate, UpdateEnt, Draw0, DrawEnt, Helper, Scene, Table }

#[derive(Debug, Clone)]
pub struct FnInfo {
    pub name: String,
    pub params: Vec<(String, VT)>,
    pub body: Vec<Stmt>,
    pub kind: FnKind,
    pub entity: Option<usize>, // for Ent param
    /// v17: the fn's RETURN type — None = void (statement/procedure).
    /// Inferred by unifying every `return expr;` in the body BEFORE body
    /// checking, iterating to a fixpoint so forward/mutual calls resolve.
    /// Auto-run fns (init/update/draw/table) must stay void.
    pub ret: Option<VT>,
    pub line: u32,
    /// v23.13 PRESENTATION HELPERS: true iff this fn is a Helper whose
    /// EVERY call path originates in a draw fn (transitive proof) — such
    /// helpers may contain draw statements (shared HUDs, glyph fonts,
    /// overlays). Computed by `compute_draw_helper_ok` after fn collection;
    /// false for every other kind (draw fns don't need the flag —
    /// `is_draw_fn` covers them).
    pub draw_ok: bool,
    /// v53 NAMESPACES: the declaring namespace (None = root) — the typed
    /// privacy rules (private entity/pool fields) compare this against the
    /// owning entity's namespace.
    pub ns: Option<String>,
}

/// v23.13 PRESENTATION HELPERS — the reachability proof.
///
/// A helper may contain draw statements iff every call path originates in
/// a draw fn. Proof strategy: two BFS sets over the (name-resolved) call
/// graph — `draw_reach` from Draw0/DrawEnt roots, `sim_reach` from every
/// auto-run/root fn (Init/Update0/UpdateEnt/Scene/Table). A helper is
/// `draw_ok` iff it is in draw_reach, NOT in sim_reach, and is draw_safe
/// (contains no sim-side statements — the v17 fixpoint already proves
/// that half, so spawn-in-a-presentation-helper stays impossible).
///
/// Why both sets: draw_reach alone would bless a helper called from BOTH
/// draw() and update() — emitting verts mid-update, where the stream is
/// reset before the draw pass and the draws would silently vanish. The
/// sim_reach exclusion makes that case a compile error instead.
fn compute_draw_helper_ok(fns: &mut [FnInfo], fn_index: &HashMap<String, usize>, draw_safe: &[bool]) {
    let n = fns.len();
    // resolve call names -> fn indices, per fn (walk includes expression
    // calls via the shared ast walker)
    let edges: Vec<Vec<usize>> = fns.iter().map(|f| {
        let mut out = Vec::new();
        crate::ast::walk_call_names_stmts(&f.body, &mut |name| {
            if let Some(&i) = fn_index.get(name) { out.push(i); }
        });
        out.sort_unstable();
        out.dedup();
        out
    }).collect();
    // (no `mut`: the closure captures only shared refs — the v48.1 build
    // warning audit; calling a Fn-bound closure needs no rebinding)
    let reach = |roots: &[usize]| -> Vec<bool> {
        let mut seen = vec![false; n];
        let mut stack: Vec<usize> = roots.to_vec();
        while let Some(i) = stack.pop() {
            if seen[i] { continue; }
            seen[i] = true;
            for &j in &edges[i] { if !seen[j] { stack.push(j); } }
        }
        seen
    };
    let draw_reach = reach(&(0..n).filter(|&i| matches!(fns[i].kind, FnKind::Draw0 | FnKind::DrawEnt)).collect::<Vec<_>>());
    let sim_reach = reach(&(0..n).filter(|&i| matches!(fns[i].kind,
        FnKind::Init | FnKind::Update0 | FnKind::FsmUpdate | FnKind::UpdateEnt | FnKind::Scene | FnKind::Table)).collect::<Vec<_>>());
    for i in 0..n {
        if fns[i].kind == FnKind::Helper && draw_reach[i] && !sim_reach[i] && draw_safe[i] {
            fns[i].draw_ok = true;
        }
    }
}

#[derive(Debug, Clone)]
pub struct TableInfo {
    pub name: String,
    /// v55: key -> fn index, key widened u8 -> u16 (0..65535). Entries are
    /// sorted by key; duplicate keys are REJECTED loudly below (the old
    /// silent last-wins class — two entries for one key emitted both, the
    /// loader wrote the slot twice, file order won, nobody was told).
    pub entries: Vec<(u16, u16)>, // key -> fn index
}

pub struct Ctx {
    pub atom_names: Vec<String>,
    pub game: GameDecl,
    pub sound: Vec<u16>,       // atom ids in order
    pub keys: Vec<u16>,
    pub texts: Vec<(u16, String)>,
    /// v56 LOCALE VARIANTS: (text HANDLE — the index into `texts` — locale,
    /// string), handle-resolved + validated here. Locale 0 never appears
    /// (the parser rejects @0); every variant's atom has a locale-0 row
    /// (the fallback law: every handle resolves at every locale).
    pub text_variants: Vec<(u16, u8, String)>,
    pub scenes: Vec<(u16, u16)>, // atom id -> fn index
    pub sprites: Vec<SpriteInfo>,
    pub music: Vec<MusicInfo>,
    pub sfx: Vec<SfxInfo>,
    pub anims: Vec<AnimInfo>,
    pub entities: Vec<EntityInfo>,
    pub globals: Vec<FieldInfo>,
    pub globals_bits: u32,
    pub arrays: Vec<ArrInfo>,
    /// v23.5 MESH BAKING (v6 wire): (array id, Q24.8 cells) copied into the
    /// GARR plane by the loader's baked cold-data trailer — see libyte.rs.
    pub baked: Vec<(usize, Vec<i32>)>,
    /// v24 PLANE SPLIT (P24): the cartridge-embedded ASSET blob
    /// (--embed-asset FILE at build time). Rides the v11 wire trailer; the
    /// loader copies it to the asset plane OUTSIDE c.mem — never hashed,
    /// never snapshotted, never rolled back. Games read it with asset(i).
    pub assets: Vec<u8>,
    /// v20 POOLS: dynamic append-only side tables (see PoolInfo).
    pub pools: Vec<PoolInfo>,
    /// v21 DICTS: deterministic u32->u32 tables (see DictInfo).
    pub dicts: Vec<DictInfo>,
    pub typed_fields: Vec<TypedField>,
    pub fns: Vec<FnInfo>,
    /// v23.6 BAKED-TABLE f64 RETURNS: per-fn slot in the hidden `__ret64`
    /// f64 array (None = the fn does not return f64). The return register
    /// is one 32-bit cell, so an f64 result rides the baked table instead:
    /// the fn's return stores (lo, hi) into `__ret64[slot]` and the call
    /// site loads the pair immediately after OP_CALL_FN. Snapshot-safe
    /// (the table lives in the GARR plane, inside the hashed 2MB) and
    /// reentrancy-safe (each activation writes its own slot exactly once,
    /// at its return; the reader loads immediately after the call).
    pub ret64_slot: Vec<Option<u16>>,
    /// v23.7 VEC4FIXED RETURNS: per-fn slot in the hidden `__ret128` fixed
    /// array (None = the fn does not return vec4fixed). A vec4fixed result
    /// is FOUR 32-bit cells, so it rides a 4-cell slot: the fn's return
    /// stores x,y,z,w into `__ret128[slot*4 .. slot*4+4]` and the call site
    /// loads all four immediately after OP_CALL_FN. The array is a plain
    /// 1-cell Fixed array, so it rides EVERY existing GARR machine: v3+
    /// wire, snapshots/rollback, both AOT backends' native LD/ST_GARR.
    /// Snapshot-safe and reentrancy-safe under the same discipline as
    /// ret64_slot.
    pub ret128_slot: Vec<Option<u16>>,
    pub tables: Vec<TableInfo>,
    pub fsms: Vec<FsmInfo>,
    // index maps (reborrowed by codegen via CtxRefs::from_ctx)
    pub ent_index: HashMap<String, usize>,
    pub global_index: HashMap<String, usize>,
    pub tf_index: HashMap<(u8, String), usize>,
    /// v17: per-fn transitive draw-safety (mirrors the checking-time vec so
    /// codegen/future passes can consult it).
    pub draw_safe_ctx: Vec<bool>,
    /// v78 OPT_RENDER STAGED-B: the render block's drawq slot table —
    /// (slot name, slot index) in declaration order, from prog.renders[0].
    /// Empty for carts with no render block (any drawq is then a loud
    /// checker error — the archetype atom has nothing to resolve to).
    pub drawq_slots: Vec<(String, u16)>,
    /// v78.2: the WIRE table — (kind byte, hard ring capacity) per slot,
    /// declaration order. libyte::emit writes it as the .libyte's drawq
    /// trailer when (and only when) the code carries OP_DRAWQ (the
    /// zero-bytes law: declarations alone cost nothing).
    pub drawq_wire: Vec<(u8, u16)>,
    /// v90 AUTO RENDER: the render block was inferred from the draw calls
    /// (`infer_render_decl`) — no authored `render` block. Carries no wire
    /// bytes; it tells reports and `lilac render` where the manifest came
    /// from. False for every hand-written block.
    pub render_inferred: bool,
    /// v23 TIER PURITY (subsystem 0): per-fn tier classification. Tier 0 =
    /// full optimization; Tier 1 = basic only. None = pass hasn't run yet
    /// (only the case briefly between checker completion and opt::tier running).
    /// Indexed parallel to `fns`.
    pub tier_purity_ctx: Option<crate::opt::tier::TierPurityReport>,
    pub arr_index: HashMap<(u8, String), usize>,
    /// v20 POOLS: name -> pool id.
    pub pool_index: HashMap<String, usize>,
    /// v21 DICTS: name -> dict id.
    pub dict_index: HashMap<String, usize>,
    /// v20 SIGNALS: atom -> signal id.
    pub signals: Vec<SignalInfo>,
    pub signal_index: HashMap<u16, usize>,
    pub fn_index: HashMap<String, usize>,
    pub scene_atom_ids: Vec<u16>,
    pub sprite_atoms: Vec<u16>,
    pub music_atoms: Vec<u16>,
    pub anim_atoms: Vec<u16>,
    /// Slice 2a: the baked action map (None = cart has no `input_map`).
    pub input_actions: Option<crate::input_format::InputMap>,
}

pub(crate) struct FnEnv {
    pub(crate) locals: Vec<(String, VT)>,
    /// v17: nesting depth of enclosing loops (while/for/for-num) — proves
    /// break/continue are inside a loop and lets codegen bind them to the
    /// innermost one.
    pub(crate) loop_depth: u32,
}

// ============================================================================
// v90 AUTO RENDER — infer the render declaration from the draw calls
// ============================================================================

/// Visit every statement in a body, descending through control flow.
fn walk_draws(stmts: &[crate::ast::Stmt], f: &mut impl FnMut(&crate::ast::Stmt)) {
    for s in stmts {
        // every statement is wrapped in line-tracking `At` nodes; unwrap them
        // first so the caller always sees the real statement
        if let crate::ast::Stmt::At { inner, .. } = s {
            walk_draws(std::slice::from_ref(&**inner), f);
            continue;
        }
        f(s);
        match s {
            crate::ast::Stmt::If(_, then, els) => {
                walk_draws(then, f);
                walk_draws(els, f);
            }
            crate::ast::Stmt::While(_, body)
            | crate::ast::Stmt::For(_, _, body)
            | crate::ast::Stmt::ForNum(_, _, _, body) => walk_draws(body, f),
            crate::ast::Stmt::Switch(_, arms, default) => {
                for (_, body) in arms {
                    walk_draws(body, f);
                }
                if let Some(d) = default {
                    walk_draws(d, f);
                }
            }
            _ => {}
        }
    }
}

/// THE AUTO RENDER INFERENCE (round 5, item 1).
///
/// A cart that draws but declares no `render #name { … }` block used to be
/// refused: `drawq(#x, …)` needs a slot table, and no table means no
/// synthesized renderer at all. That is boilerplate the compiler can derive,
/// so it does: this walks every draw call in the program (through if/while/
/// for/switch), collects the archetype atoms the `drawq` rows name, and
/// returns the render declaration they imply. The caller pushes it and the
/// rest of the pipeline (checker slots, wire trailer, `lilac render`) runs
/// unchanged — the cart gets a specialized renderer with zero declarations.
///
/// WHAT IS INFERRED, and why each choice is safe:
///   * one slot per DISTINCT archetype atom, in first-use order (the plane's
///     16-slot ceiling is intact: a cart with more than 16 archetypes is
///     refused by the checker exactly as before);
///   * kind = `glow` — the emission field: additive, no material, the row
///     contract `drawq` was designed around. A hand-written `prim sphere`
///     block is how a game opts into a lit archetype, and it still wins
///     (this function returns None when any render block exists);
///   * capacity = 2048/n, clamped [16, 256] per slot, so the ring pool sum
///     stays inside the plane's 2048-row budget by construction;
///   * NO static split (`prim static`): the split surface changes which rows
///     are baked, and the gate that pins it (RG1-S) is not in this checkout.
///     Nothing is specialized on an unproven contract;
///   * no style — prose is the authored surface; a style block still fuses
///     its features exactly as before.
///
/// Returns None when a render block already exists, or when the cart has no
/// `drawq` rows at all (sprite/2D carts keep the generic path — an analytic
/// renderer with zero prims would specialize nothing).
pub fn infer_render_decl(
    prog: &crate::ast::Program,
    atom_names: &[String],
) -> Option<crate::opt::render::RenderDecl> {
    use crate::opt::render::{PrimKind, PrimSlot, RenderDecl};

    if !prog.renders.is_empty() {
        return None;
    }
    // one slot per archetype, carrying the FIRST explicit row kind its
    // draws name (the spec's six-kind vocabulary). A draw with no kind
    // argument keeps the historical Glow fallback.
    let mut slots: Vec<(String, Option<u8>)> = Vec::new();
    for f in &prog.fns {
        walk_draws(&f.body, &mut |s| {
            if let crate::ast::Stmt::DrawQ { kind, arch, emitter, .. } = s {
                if emitter.is_some() { return; }
                let name = atom_names
                    .get(*arch as usize)
                    .cloned()
                    .unwrap_or_else(|| format!("#{}", arch));
                match slots.iter_mut().find(|(n, _)| *n == name) {
                    Some((_, existing)) => {
                        if existing.is_none() {
                            *existing = *kind;
                        }
                    }
                    None => slots.push((name, *kind)),
                }
            }
        });
    }
    if slots.is_empty() {
        return None;
    }
    let n = slots.len() as u32;
    // The plane's capacity is the OutArena's size at load; the inferred
    // wire cap is only the author's ceiling. There is no 2048 pool law any
    // more, so the cap leaves room for a >10,000-row frame.
    let cap = (65535 / n).max(16);
    let prims = slots
        .into_iter()
        .map(|(name, kind)| {
            let pk = kind
                .and_then(crate::gen_spec_registry::drawq_kind_prim)
                .and_then(PrimKind::from_name)
                .unwrap_or(PrimKind::Glow);
            PrimSlot {
                kind: pk,
                name,
                capacity: cap,
                is_static: false,
                is_packed: false,
                drawq_const: None,
                soa_bind: None,
            }
        })
        .collect::<Vec<_>>();
    Some(RenderDecl {
        name: "auto".into(),
        prims,
        style: None,
        max_prims: None,
        tile: None,
        line: 0,
        inferred: true,
    })
}

/// The plain-words warning for an inferred declaration that fell back to the
/// glow kind. A glow row is additive and unlit, so a game that wanted a lit or
/// occluding archetype must say so in an authored block. Returns None for an
/// authored block (nothing was guessed) and for an inferred block with no glow
/// slot.
pub fn inferred_glow_warning(decl: &crate::opt::render::RenderDecl) -> Option<String> {
    use crate::opt::render::PrimKind;
    if !decl.inferred {
        return None;
    }
    let names: Vec<&str> = decl
        .prims
        .iter()
        .filter(|p| p.kind == PrimKind::Glow)
        .map(|p| p.name.as_str())
        .collect();
    if names.is_empty() {
        return None;
    }
    Some(format!(
        "warning: no render block — inferred `render #{}` with the glow kind for slot(s) {}; a glow row is additive and unlit. For a lit or occluding archetype write `render #{} {{ prim sphere {} (64); }}`.",
        decl.name,
        names.join(", "),
        decl.name,
        names[0]
    ))
}

/// The ONE place that announces an inferred block: the notice on stdout and
/// the glow warning on stderr. The library build and `lilac render` both call
/// it, and neither prints anything of its own — so the two messages appear at
/// most once per compile, and an authored block produces neither.
pub fn announce_auto_render(
    prog: &crate::ast::Program,
    atom_names: &[String],
) -> Option<crate::opt::render::RenderDecl> {
    let rd = infer_render_decl(prog, atom_names)?;
    println!(
        "  auto render: no render block declared — inferred `render #{}` ({} slot(s)) from the drawq calls",
        rd.name,
        rd.prims.len()
    );
    if let Some(w) = inferred_glow_warning(&rd) {
        eprintln!("{}", w);
    }
    Some(rd)
}

#[cfg(test)]
mod auto_render_tests {
    use super::{announce_auto_render, infer_render_decl, inferred_glow_warning};

    fn parse(src: &str) -> (crate::ast::Program, Vec<String>) {
        let (toks, atoms) = crate::lexer::Lexer::new(src).tokenize().expect("lex");
        let mut p = crate::parser::Parser::new(toks, atoms);
        let prog = p.parse_program().expect("parse");
        let names = p.atom_names.clone();
        (prog, names)
    }

    #[test]
    fn drawq_without_a_render_block_infers_the_declaration() {
        let src = "game { title: \"A\"  width: 96  height: 64  wrap: false }\n\
                   fn draw() {\n\
                     drawq(#orbs, 48, 32, 0, 12, 0, 0x66CCFF00);\n\
                     drawq(#sparks, 20, 40, 0, 8, 0, 0xFFCC4400);\n\
                     drawq(#orbs, 8, 8, 0, 4, 0, 0xFFFFFF00);\n\
                   }\n";
        let (mut prog, atoms) = parse(src);
        let rd = infer_render_decl(&prog, &atoms).expect("inferred declaration");
        assert!(rd.inferred, "the block is derived, not authored");
        assert_eq!(rd.prims.len(), 2, "one slot per distinct archetype atom");
        assert_eq!(rd.prims[0].name, "orbs");
        assert_eq!(rd.prims[1].name, "sparks");
        // no 2048 pool law any more: the arena's rows are the ceiling, so
        // the inferred wire caps leave room for a >10,000-row frame
        assert!(rd.prims.iter().all(|p| p.capacity == 65535 / 2), "inferred caps: {:?}", rd.prims.iter().map(|p| p.capacity).collect::<Vec<_>>());
        assert!(rd.prims.iter().all(|p| !p.is_static), "nothing specializes on an unproven split");
        // the glow fallback is loud, and the warning names the fix
        let w = inferred_glow_warning(&rd).expect("an inferred glow slot must warn");
        assert!(w.contains("glow kind for slot(s) orbs"), "{}", w);
        assert!(w.contains("prim sphere orbs"), "the warning must name the fix: {}", w);
        // the point of the inference: the checker now accepts the drawq calls
        prog.renders.push(rd);
        let ctx = crate::checker::check(&prog, atoms, &Default::default())
            .expect("the inferred block must satisfy the checker");
        assert!(ctx.render_inferred, "the Ctx records where the block came from");
        assert_eq!(ctx.drawq_slots.len(), 2, "one slot per archetype");
        assert_eq!(ctx.drawq_wire.len(), 2, "the wire trailer carries both slots");
    }

    #[test]
    fn an_authored_render_block_always_wins() {
        let src = "game { title: \"A\"  width: 96  height: 64  wrap: false }\n\
                   render #scene {\n  prim glow orbs (64);\n}\n\
                   fn draw() { drawq(#orbs, 48, 32, 0, 12, 0, 0x66CCFF00); }\n";
        let (prog, atoms) = parse(src);
        assert!(!prog.renders.is_empty(), "the block parsed");
        assert!(infer_render_decl(&prog, &atoms).is_none(), "authored block wins");
        // the single announcement site must stay silent for an authored block:
        // it returns None, so neither the notice nor the glow warning prints
        assert!(announce_auto_render(&prog, &atoms).is_none(), "authored block announces nothing");
    }

    #[test]
    fn explicit_row_kinds_infer_all_six_prims() {
        // the SIX spec kinds, each on its own archetype atom, with no
        // render block: inference must map kind -> prim, not fall back to
        // glow for everything (the root cause: Stmt::DrawQ carried no kind)
        let src = "game { title: \"A\"  width: 96  height: 64  wrap: false }\n\
                   fn draw() {\n\
                     drawq(#s, sphere,   1, 1, 0, 1, 0, 0xFFFFFFFF);\n\
                     drawq(#g, glow,     2, 1, 0, 1, 0, 0xFFFFFFFF);\n\
                     drawq(#b, box,      3, 1, 0, 1, 0, 0xFFFFFFFF);\n\
                     drawq(#c, cylinder, 4, 1, 0, 1, 2, 0xFFFFFFFF);\n\
                     drawq(#p, capsule,  5, 1, 0, 1, 2, 0xFFFFFFFF);\n\
                     drawq(#m, mesh,     6, 1, 0, 1, 0, 0xFFFFFFFF);\n\
                   }\n";
        let (prog, atoms) = parse(src);
        let rd = infer_render_decl(&prog, &atoms).expect("inferred declaration");
        use crate::opt::render::PrimKind;
        let kinds: Vec<PrimKind> = rd.prims.iter().map(|p| p.kind).collect();
        assert_eq!(
            kinds,
            vec![PrimKind::Sphere, PrimKind::Glow, PrimKind::Box, PrimKind::Cylinder, PrimKind::Capsule, PrimKind::Mesh],
            "all six spec kinds must infer their own prim"
        );
        // only the glow slot is unlit, so only it warns
        let w = inferred_glow_warning(&rd).expect("the glow slot still warns");
        assert!(w.contains("slot(s) g"), "{}", w);
    }

    #[test]
    fn carts_without_drawq_rows_keep_the_generic_path() {
        let src = "game { title: \"A\"  width: 96  height: 64  wrap: false }\n\
                   fn draw() { draw_text(#hud, 0, 0, 0xFFFFFF); }\n";
        let (prog, atoms) = parse(src);
        assert!(
            infer_render_decl(&prog, &atoms).is_none(),
            "no analytic archetypes: the 2D path is the right one"
        );
    }
}

/// v92 PHASE 6.1 — scene-tree parent validation (parse + check only).
/// `parent: Name` names a sibling entity DECLARATION with the same field
/// schema; local offsets stay local (no transform walk yet).
pub fn scene_tree_check(prog: &Program) -> Result<(), String> {
    use std::collections::HashMap;
    let by_name: HashMap<&str, &crate::ast::EntityDecl> =
        prog.entities.iter().map(|e| (e.name.as_str(), e)).collect();
    let shape = |e: &crate::ast::EntityDecl| -> Vec<String> {
        e.fields.iter().map(|f| format!("{}:{:?}", f.name, f.ty)).collect()
    };
    for e in &prog.entities {
        let Some(pname) = &e.parent else { continue };
        let Some(pe) = by_name.get(pname.as_str()) else {
            return Err(format!(
                "entity {}: parent `{}` is not an entity in this cart",
                e.name, pname
            ));
        };
        if shape(pe) != shape(e) {
            return Err(format!(
                "entity {}: parent `{}` is a different type — a child must have the same type as its parent",
                e.name, pname
            ));
        }
        // walk the chain: cycle first, then depth
        let mut depth: u32 = 1;
        let mut seen: Vec<&str> = vec![e.name.as_str()];
        let mut cur = *pe;
        loop {
            if seen.contains(&cur.name.as_str()) {
                return Err(format!(
                    "entity {}: parent chain loops through `{}` — a scene tree cannot have a loop",
                    e.name, cur.name
                ));
            }
            seen.push(cur.name.as_str());
            match &cur.parent {
                None => break,
                Some(n) => {
                    depth += 1;
                    if depth > 16 {
                        return Err(format!(
                            "entity {}: parent chain is deeper than 16 — flatten the hierarchy",
                            e.name
                        ));
                    }
                    cur = match by_name.get(n.as_str()) {
                        Some(x) => *x,
                        None => {
                            return Err(format!(
                                "entity {}: parent `{}` is not an entity in this cart",
                                e.name, n
                            ))
                        }
                    };
                }
            }
        }
    }
    Ok(())
}

pub fn check(prog: &Program, atom_names: Vec<String>, fitted_audio: &std::collections::HashMap<u16, crate::opt::audio::FittedSfx>) -> Result<Ctx, String> {
    let input_actions = prog.input_actions.clone();
    scene_tree_check(prog)?;
    // v90 AUTO RENDER: no authored block? derive it from the draw calls, so
    // the slot table, the wire trailer and the reports all read ONE
    // declaration. This is the fallback for EVERY compile path (the binary's
    // own pipeline, the library, the AOT verbs) — `lilac render` uses the
    // same function for its artifacts.
    let auto_render = if prog.renders.is_empty() {
        infer_render_decl(prog, &atom_names)
    } else {
        None
    };
    // The fallback is SILENT: `announce_auto_render` is the one place that
    // speaks, so a caller cannot print the notice or the glow warning twice.
    let render_decl = prog.renders.first().or(auto_render.as_ref());
    // v78 STAGED-B: the render block's drawq slot table (hoisted — every
    // CtxRefs view and the final Ctx share ONE copy)
    let drawq_slots: Vec<(String, u16)> = render_decl
        .map(|rd| rd.prims.iter().enumerate()
            .map(|(i, p)| (p.name.clone(), i as u16)).collect())
        .unwrap_or_default();
    // v78.2: the WIRE table + the loader's mirror validation (a manifest
    // the runtime would refuse dies HERE, loudly, at the block's line —
    // the same doctrine as every other capacity limit in the checker).
    //   MAX_SLOTS 16 / MAX_RING 2048 are the plane's ceilings
    //   (runtime/src/drawq_plane.zig); the loader enforces the same two
    //   numbers (ERR_LIMIT_DRAWQ) — this is the compile-time twin.
    let drawq_wire: Vec<(u8, u16)> = match render_decl {
        Some(rd) => {
            if rd.prims.len() > 16 {
                return Err(format!(
                    "line {}: render #{} declares {} prim slots (max 16 — the drawq plane's slot ceiling)",
                    rd.line, rd.name, rd.prims.len()));
            }
            let mut wire: Vec<(u8, u16)> = Vec::with_capacity(rd.prims.len());
            for p in &rd.prims {
                // the wire cap is u16; the LOADER clamps the sum to the
                // OutArena's real row capacity (the 2048 pool law is gone)
                if p.capacity > 65535 {
                    return Err(format!(
                        "line {}: render #{} slot #{} capacity ({}) exceeds the u16 wire cap 65535",
                        rd.line, rd.name, p.name, p.capacity));
                }
                wire.push((p.kind.wire_byte(), p.capacity as u16));
            }
            wire
        }
        None => Vec::new(),
    };
    let game = prog.game.clone().unwrap_or(GameDecl {
        title: String::new(), width: 512, height: 512, wrap: true,
        world_w: None, world_h: None, capacity: None, optimize: false,
        mem_mb: None, reflection: false, spatial: true,
    });
    // v20 SCALE: memory tier sanity (1..=64 MB; the loader is the real
    // authority against the build profile — this catches fat-fingers early)
    if let Some(mb) = game.mem_mb {
        if mb > 64 {
            return Err(format!(
                "game.capacity.mem: {} MB out of range 0..=64 (0 = engine default 2MB; build profiles raise it via mem_mb=...)",
                mb));
        }
    }
    // v7 effective simulation bounds: world defaults to the screen size
    // (v1 behavior — byte-compatible); a bigger world is a scrolling world
    // driven by camera(x, y).
    let world_w = game.world_w.unwrap_or(game.width);
    let world_h = game.world_h.unwrap_or(game.height);
    for (dim, what) in [(world_w, "world_w"), (world_h, "world_h")] {
        if !(16..=32768).contains(&dim) {
            return Err(format!("game: {} must be 16..=32768 (got {})", what, dim));
        }
    }
    if game.wrap && (!world_w.is_power_of_two() || !world_h.is_power_of_two()) {
        return Err("game: wrap=true requires power-of-two world dims (world_w/world_h, default = width/height; bitwise AND wrap)".into());
    }
    if prog.entities.len() > 64 {
        return Err(format!("{} entity types declared (max 64 — build profiles raise max_types up to 64; see scripts/build_engine.sh)",
            prog.entities.len()));
    }
    // v14 format guards: screen dims ride the header as u16 and feed every
    // projection path; anim segs ride a u8 count AND the runtime reserves
    // MAX_SEGS=32 slots per curve (ANIM_STRIDE). Both were silently
    // truncatable before — loud now, mirroring the runtime's own contract.
    if !(16..=32768).contains(&game.width) || !(16..=32768).contains(&game.height) {
        return Err(format!(
            "game: width/height must be 16..=32768 (got {}x{}) — the .libyte header stores u16 dims",
            game.width, game.height));
    }
    // v2 capacity: per-type live-entity slots the game is built for.
    // Structural bounds: entity slot index is a 20-bit handle field and the
    // emitted schema stores max_live as u16. The engine build profile is the
    // real authority — a runtime with fewer slots rejects the file loudly
    // (ERR_LIMIT_ENTITIES) instead of clamping.
    let cap_ent: u32 = game.capacity.unwrap_or(512);
    if !(16..=65535).contains(&cap_ent) {
        return Err(format!(
            "game.capacity.entities: {} out of range 16..=65535 (engine default is 512; \
             build a bigger profile with scripts/build_engine.sh)", cap_ent));
    }

    let atom_name = |a: u16| -> String {
        atom_names.get(a as usize).cloned().unwrap_or_else(|| format!("#{}", a))
    };

    // ---- v8 OPTIMIZER subsystem 5: fsm declarations (structure only; the
    // entity binding + guard validation happen after the entities build) ----
    let mut fsms: Vec<FsmInfo> = Vec::new();
    {
        let mut fsm_names: std::collections::HashSet<&str> = std::collections::HashSet::new();
        for fd in &prog.fsms {
            let name = atom_name(fd.atom);
            if fd.states.len() < 2 || fd.states.len() > 16 {
                return Err(format!("line {}: fsm {}: needs 2..=16 states (got {})", fd.line, name, fd.states.len()));
            }
            if !fsm_names.insert(fd.name.as_str()) {
                return Err(format!("line {}: duplicate fsm '{}'", fd.line, fd.name));
            }
            let mut state_seen: std::collections::HashSet<&str> = std::collections::HashSet::new();
            for (sname, _) in &fd.states {
                if !state_seen.insert(sname.as_str()) {
                    return Err(format!("line {}: fsm {}: duplicate state '{}'", fd.line, name, sname));
                }
            }
            for (_, gs) in &fd.states {
                if gs.len() > 4 {
                    return Err(format!("line {}: fsm {}: max 4 guards per state (bit-plane width)", fd.line, name));
                }
            }
            fsms.push(FsmInfo {
                atom: fd.atom, name: fd.name.clone(), entity: usize::MAX,
                states: fd.states.iter().map(|(s, _)| s.clone()).collect(),
                guards: Vec::new(), line: fd.line,
            });
        }
    }

    // ---- domains ----
    let sound = prog.sound_atoms.clone();
    let keys = prog.key_atoms.clone();
    if keys.len() > 32 {
        return Err("key {}: max 32 key atoms (4-byte input bitmask)".into());
    }
    let texts = prog.text_atoms.clone();
    let scene_atom_ids: Vec<u16> = prog.scene_atoms.iter().map(|(a, _)| *a).collect();

    // dup check within domains
    let dup = |v: &[u16], dom: &str| -> Option<String> {
        let mut seen = std::collections::HashSet::new();
        for a in v {
            if !seen.insert(a) {
                return Some(format!("duplicate atom #{} in {} domain", atom_name(*a), dom));
            }
        }
        None
    };
    if let Some(e) = dup(&sound, "sound") { return Err(e); }
    if let Some(e) = dup(&keys, "key") { return Err(e); }
    // v56: the text domain joins sound/keys in the LOUD dup law — two rows
    // for one text atom previously shipped BOTH strings (dom_pos bound
    // draws to the first; the second rode the wire as a dead, drawable-
    // only-by-index row) — the same silent last-wins class v55 closed for
    // dispatch keys, closed here for the domain the loc rung matures.
    {
        let text_ids: Vec<u16> = texts.iter().map(|(a, _)| *a).collect();
        if let Some(e) = dup(&text_ids, "text") { return Err(e); }
    }
    // v56: the 62-byte law goes LOUD at the checker (both the default and
    // every variant). The loader has always clamped strings to TEXT_STRIDE-2
    // = 62 bytes silently — a 100-char label drew its first 62 glyphs with
    // zero diagnostics. The corpus carries no string over 62 bytes (verified
    // by scan before this law landed), so the closure breaks no banked cart;
    // the loader's clamp stays as crafted-cart defense-in-depth.
    for (a, s) in &texts {
        if s.len() > 62 {
            return Err(format!("text atom {} is {} bytes (max 62 — the 64-byte text row: 1 length byte + 62 chars)",
                atom_name(*a), s.len()));
        }
    }
    // v56 LOCALE VARIANTS: resolve each variant's atom to its text HANDLE
    // (the index into `texts`), and enforce the three laws — a variant
    // without its locale-0 default (the fallback law requires every handle
    // to resolve at every locale), a duplicate (atom, locale) pair, and the
    // 62-byte law (above, same row shape). The locale range itself fired
    // at the parser (@N is spellable only as 1..=63 there).
    let mut text_variants: Vec<(u16, u8, String)> = Vec::new();
    {
        let text_pos: HashMap<u16, u16> = texts.iter().enumerate()
            .map(|(i, (a, _))| (*a, i as u16)).collect();
        let mut seen: HashSet<(u16, u8)> = HashSet::new();
        for (a, loc, s) in &prog.text_variants {
            let handle = *text_pos.get(a).ok_or_else(|| format!(
                "text atom {}@{} has no locale-0 declaration — the default `#{}: ...` is required (the fallback law)",
                atom_name(*a), loc, atom_name(*a)))?;
            if !seen.insert((*a, *loc)) {
                return Err(format!("text atom {}@{} declared twice (one handle, one locale, one string)",
                    atom_name(*a), loc));
            }
            if s.len() > 62 {
                return Err(format!("text atom {}@{} is {} bytes (max 62 — the 64-byte text row: 1 length byte + 62 chars)",
                    atom_name(*a), loc, s.len()));
            }
            text_variants.push((handle, *loc, s.clone()));
        }
        // sorted by (locale, handle) — the wire rides locale-major,
        // handle-ascending inside each locale (the loader enforces strict
        // increase as its dup/order door, the v55 adjacent-scan law)
        text_variants.sort_by_key(|(h, l, _)| (*l, *h));
        // THE WIRE LAW: the v56 locale trailer keys each entry by HANDLE u8
        // and counts a locale's entries in a u8 — a game with more than 256
        // texts used to emit a TRUNCATED handle (`#t299@1` landed as handle
        // 43) and silently overrode the WRONG string at runtime. Geometry
        // that cannot ride the wire fires here, loudly.
        for (h, l, _) in &text_variants {
            if *h > 255 {
                return Err(format!(
                    "text atom {}@{} is text handle {} but the locale trailer keys entries by u8 — a game with more than 256 texts can carry locale variants only on texts 0..255",
                    atom_name(texts[*h as usize].0), l, h));
            }
        }
        for l in 1..=63u8 {
            let n = text_variants.iter().filter(|(_, vl, _)| *vl == l).count();
            if n > 255 {
                return Err(format!(
                    "locale {} carries {} variants but the locale trailer counts a locale's entries in a u8 (max 255 per locale)",
                    l, n));
            }
        }
    }

    // ---- entities & globals: widths, defaults, offsets ----
    // cam_x / cam_y are engine registers (readable fixed expressions) —
    // user declarations of those names are rejected to keep them unambiguous.
    for g in &prog.globals {
        if g.name == "cam_x" || g.name == "cam_y" {
            return Err(format!("global '{}' is reserved (engine camera registers; read via cam_x/cam_y expressions)", g.name));
        }
    }
    for fd in &prog.fns {
        for (pn, _) in &fd.params {
            if pn == "cam_x" || pn == "cam_y" {
                return Err(format!("line {}: param '{}' is reserved (engine camera registers)", fd.line, pn));
            }
        }
    }
    // ---- v86 CUSTOM MATH: collect + validate the `math fn`s (the pure
    // inlined layer — see compiler/src/mathfn.rs). They are EXCLUDED from
    // the VM fn list below (they never exist as code; expand() inlines
    // them into every body BEFORE checking, so the checker validates the
    // EXPANDED bodies — one law, two witnesses).
    let math_table = crate::mathfn::collect(&prog.fns)?;
    // ---- v53 NAMESPACES: the declaring namespace of each entity/pool/fn
    // (root decls carry no mark — None). The scope layer resolved and
    // qualified everything already; these maps carry the remaining typed
    // privacy rules (private entity/pool fields) their enforcement context.
    let ent_ns: Vec<Option<String>> = (0..prog.entities.len())
        .map(|ei| prog.scope_marks.iter().find_map(|m| match m.kind {
            crate::ast::ScopeKind::Entity { ei: idx } if idx == ei => m.ns.clone(),
            _ => None,
        }))
        .collect();
    let pool_ns: Vec<Option<String>> = (0..prog.pools.len())
        .map(|pi| prog.scope_marks.iter().find_map(|m| match m.kind {
            crate::ast::ScopeKind::Pool { pi: idx } if idx == pi => m.ns.clone(),
            _ => None,
        }))
        .collect();
    let fn_ns: Vec<Option<String>> = (0..prog.fns.len())
        .map(|fi| prog.scope_marks.iter().find_map(|m| match m.kind {
            crate::ast::ScopeKind::Fn { fi: idx } if idx == fi => m.ns.clone(),
            _ => None,
        }))
        .collect();
    // a private field on a ROOT entity/pool protects nothing — fire it so
    // the marker is never silently meaningless
    for (ei, ed) in prog.entities.iter().enumerate() {
        if ent_ns[ei].is_none() {
            if let Some(f) = ed.fields.iter().find(|f| f.private) {
                return Err(format!(
                    "field '{}' of root entity '{}' is marked private — 'private' only means something inside a namespace (wrap the entity in `namespace N {{ ... }}`)",
                    f.name, ed.name));
            }
        }
    }
    for (pi, pd) in prog.pools.iter().enumerate() {
        if pool_ns[pi].is_none() {
            if let Some(f) = pd.fields.iter().find(|f| f.private) {
                return Err(format!(
                    "line {}: pool '{}' at the root has a private field '{}' — 'private' only means something inside a namespace",
                    pd.line, pd.name, f.name));
            }
        }
    }
    let mut entities = Vec::new();
    for (ei, ed) in prog.entities.iter().enumerate() {
        let mut fields = ed.fields.clone();
        // v8 OPTIMIZER subsystem 5: an entity driving an fsm gets its state
        // bitfield synthesized into the schema — minimum width for the state
        // count (5 states -> u3), packed into the SoA row like any field.
        if let Some(fname) = &ed.fsm {
            let fi = fsms.iter().position(|f| &f.name == fname)
                .ok_or_else(|| format!("entity {}: unknown fsm '{}'", ed.name, fname))?;
            if fsms[fi].entity != usize::MAX {
                return Err(format!(
                    "fsm '{}': already drives entity {} (one fsm owns one entity type)",
                    fsms[fi].name, prog.entities[fsms[fi].entity].name));
            }
            fsms[fi].entity = ei;
            let nstates = fsms[fi].states.len();
            let bits = bits_for_uint((nstates - 1) as u64).max(1);
            fields.push(FieldDecl {
                name: "fsm_state".into(), ty: Ty::UInt(bits),
                default_int: Some(0), default_fix: None, default_bool: None, cold: false, private: false,
            });
        }
        // v10: per-type capacity override (particles pools declare their own
        // slot count; everything else uses game.capacity).
        let (mut ent, _) = build_fields(&fields, None, &ed.name, cap_ent, ed.max_live_override)?;
        ent.ns = ent_ns[ei].clone(); // v53: the declaring namespace
        entities.push(ent);
    }
    let (globals_ent, globals_bits) = build_fields(&prog.globals, None, "global", 0, None)?;
    // v13 guard: the globals block is the 128-byte register-free gap
    // 0x80..0x100 in page 0 (GLOBALS_BYTES in core.zig). Before this check
    // existed, a game with >1024 bits of globals silently overran the
    // shake/cam3/proj registers and corrupted the engine (found by LILA
    // DRIVE: ~1500 bits of globals zeroed the shake decay into an overflow
    // panic). Fail the build with the numbers instead.
    // Mirrors runtime/src/core.zig GLOBALS_BYTES (128) — the Rust side has
    // no view of the Zig constants, so the two MUST be kept in sync; the
    // zig test_map suite pins the layout from the engine side.
    const GLOBALS_BYTES_SYNC: u32 = 128;
    if globals_bits > GLOBALS_BYTES_SYNC * 8 {
        return Err(format!(
            "globals block overflow: the game needs {} bits ({} bytes) but the engine reserves {} bytes ({} bits) at page-0 0x80..0x100 — move bulk data (colors, tables, scratch) into arrays",
            globals_bits,
            globals_bits / 8,
            GLOBALS_BYTES_SYNC,
            GLOBALS_BYTES_SYNC * 8
        ));
    }
    let globals = globals_ent.fields;

    // ---- v11 ARRAYS registry ----
    // Element type checked + capacity validated; ids assigned in declaration
    // order (global arrays first, then per-entity in entity order). Name
    // uniqueness is per scope and never collides with a field name.
    fn arr_elem_vt(ty: &Ty, name: &str, line: u32) -> Result<VT, String> {
        match ty {
            Ty::Struct(s) => Err(format!("line {}: array '{}': internal: struct element '{}' survived lowering — a lilac bug, please report it", line, name, s)),
            Ty::Fixed => Ok(VT::Fixed),
            Ty::UInt(_) | Ty::SInt(_) => Ok(VT::Int),
            Ty::Bool => Ok(VT::Bool),
            Ty::Ang => Ok(VT::Ang),
            Ty::F32 => Ok(VT::F32),
            // v23.1: f64 works for literals/arithmetic/globals/entity
            // fields/locals. v23.5: ARRAY elements too — the v6 wire's
            // arrays schema carries an elem-width byte (2 cells per f64),
            // the loader sizes the plane cap*4*width, and the VM's
            // LD/ST_GARR / LD/ST_EARR move (lo, hi) pairs. Logical cap and
            // mask/mod wrap semantics are unchanged.
            Ty::F64 => Ok(VT::F64),
            // v54 (P26.4 rung 2): 64-bit integer array elements — the same
            // two-cell element law as f64 (elem-width 2 in the v6 arrays
            // schema; LD/ST_GARR / LD/ST_EARR move the (lo, hi) pair).
            Ty::I64 => Ok(VT::I64),
            Ty::U64 => Ok(VT::U64),
            // v23 STEP 5: SIMD vector types — Tier-0 (pure data, no aliasing).
            // The SoA repacker detects 4 consecutive same-type fields and
            // emits vec4 layout for SSE/NEON AOT compilation.
            Ty::Vec4Fixed => Ok(VT::Vec4Fixed),
            Ty::Vec4U8 => Ok(VT::Vec4U8),
            // v23 STEP 7: thread<T> in arrays is forbidden (threads can't
            // be array elements — they're spawn-once handles).
            Ty::Thread(_) => Err(format!(
                "line {}: array '{}': thread<T> elements are forbidden (threads are spawn-once handles)",
                line, name
            )),
            Ty::Entity(_) => Err(format!(
                "line {}: array '{}': entity elements are forbidden (handle-free design)",
                line, name
            )),
        }
    }
    let mut arrays: Vec<ArrInfo> = Vec::new();
    // v23.1: (ent, name) -> decl line, so the duplicate error can point at
    // the array's actual line. The old message printed the array CAPACITY
    // as the line number (`a.cap` was passed where a line belonged).
    let mut arr_line: std::collections::HashMap<(usize, String), u32> = std::collections::HashMap::new();
    for ad in &prog.garrs {
        if ad.name == "__ret64" {
            return Err(format!("line {}: array name '__ret64' is reserved (the compiler's f64 return table)", ad.line));
        }
        if ad.name == "__ret128" {
            return Err(format!("line {}: array name '__ret128' is reserved (the compiler's vec4fixed return table)", ad.line));
        }
        let vt = arr_elem_vt(&ad.elem, &ad.name, ad.line)?;
        arr_line.insert((GLOBAL_ENT as usize, ad.name.clone()), ad.line);
        arrays.push(ArrInfo { name: ad.name.clone(), elem: vt, elem_ty: ad.elem.clone(), cap: ad.cap, dims: ad.dims.clone(), ent: GLOBAL_ENT });
    }
    for (ei, ed) in prog.entities.iter().enumerate() {
        for ad in &ed.arrs {
            let vt = arr_elem_vt(&ad.elem, &ad.name, ad.line)?;
            arr_line.insert((ei, ad.name.clone()), ad.line);
            arrays.push(ArrInfo { name: ad.name.clone(), elem: vt, elem_ty: ad.elem.clone(), cap: ad.cap, dims: ad.dims.clone(), ent: ei as u8 });
        }
    }
    {
        let mut seen = std::collections::HashSet::new();
        for a in &arrays {
            if !seen.insert((a.ent, a.name.clone())) {
                let line = arr_line.get(&(a.ent as usize, a.name.clone())).copied().unwrap_or(0);
                return Err(format!("line {}: duplicate array '{}' in the same scope", line, a.name));
            }
        }
        // an array must not shadow a field name in its own scope (the tf
        // index is keyed by (ent, name) too — ambiguity would be unsound)
        for a in &arrays {
            if a.ent == GLOBAL_ENT {
                if globals.iter().any(|g| g.name == a.name) {
                    return Err(format!("global: array '{}' collides with a global field name", a.name));
                }
            } else {
                let e = &entities[a.ent as usize];
                if e.fields.iter().any(|f| f.name == a.name) {
                    return Err(format!("entity {}: array '{}' collides with a field name", e.name, a.name));
                }
            }
        }
    }
    let arr_index: HashMap<(u8, String), usize> = {
        let mut m = HashMap::new();
        for (i, a) in arrays.iter().enumerate() {
            m.insert((a.ent, a.name.clone()), i);
        }
        m
    };

    // v23.5 MESH BAKING: resolve each baked payload (array NAME, cells) to
    // its global array id now that the id map exists. Mesh arrays are always
    // global (lower_meshes pushes them into prog.garrs); a miss is an
    // internal invariant break, not an author error.
    let baked: Vec<(usize, Vec<i32>)> = prog.baked.iter().map(|(name, cells)| {
        match arr_index.get(&(GLOBAL_ENT, name.clone())) {
            Some(&idx) => Ok((idx, cells.clone())),
            None => Err(format!("internal: baked array '{}' has no array decl — a lilac bug, please report it", name)),
        }
    }).collect::<Result<Vec<_>, String>>()?;

    // per-entity field name uniqueness
    for e in &entities {
        let mut seen = std::collections::HashSet::new();
        for f in &e.fields {
            if !seen.insert(f.name.clone()) {
                return Err(format!("entity {}: duplicate field '{}'", e.name, f.name));
            }
        }
    }
    {
        let mut seen = std::collections::HashSet::new();
        for f in &globals {
            if !seen.insert(f.name.clone()) {
                return Err(format!("global: duplicate field '{}'", f.name));
            }
        }
    }

    // ---- typed-field registry ----
    let mut typed_fields = Vec::new();
    for (ei, e) in entities.iter().enumerate() {
        for (fi, f) in e.fields.iter().enumerate() {
            typed_fields.push(TypedField {
                ent: ei as u8,
                field: fi as u16,
                off_bits: f.off_bits,
                signed: f.signed,
                bits: f.bits,
                vt: f.vt,
                cold: f.cold,
                c_off_bits: f.c_off_bits,
            });
        }
    }
    for (fi, f) in globals.iter().enumerate() {
        typed_fields.push(TypedField {
            ent: GLOBAL_ENT,
            field: fi as u16,
            off_bits: f.off_bits,
            signed: f.signed,
            bits: f.bits,
            vt: f.vt,
            cold: false, // globals always dense
            c_off_bits: 0,
        });
    }
    let tf_index: HashMap<(u8, String), usize> = {
        let mut m = HashMap::new();
        for (i, tf) in typed_fields.iter().enumerate() {
            let fname = if tf.ent == GLOBAL_ENT {
                globals[tf.field as usize].name.clone()
            } else {
                entities[tf.ent as usize].fields[tf.field as usize].name.clone()
            };
            m.insert((tf.ent, fname), i);
        }
        m
    };
    let global_index: HashMap<String, usize> = {
        let mut m = HashMap::new();
        for (i, g) in globals.iter().enumerate() {
            m.insert(g.name.clone(), i);
        }
        m
    };

    // ---- validate fsm guards against the owning entity's context ----
    // Guards are written against the entity's fields BARE (implicit self):
    // `hp <= 0`, `key(#fire)`. For validation they are re-written onto a
    // synthetic param; opt::fsm rewrites them onto the REAL param name of
    // whichever fn executes fsm_step at expansion time.
    let ent_index: HashMap<String, usize> = prog.entities.iter()
        .enumerate().map(|(i, e)| (e.name.clone(), i)).collect();

    // ---- v20 POOLS registry ----
    // Dynamic append-only side tables. Capacity is checked against the
    // engine build profile at LOAD time (ERR_LIMIT_POOLS) — the same loud
    // contract as entity capacity. Fields are scalar cells with defaults.
    if prog.pools.len() > MAX_POOLS_SYNC {
        return Err(format!("{} pools declared (engine reserves {})", prog.pools.len(), MAX_POOLS_SYNC));
    }
    let mut pools: Vec<PoolInfo> = Vec::new();
    for (pi, pd) in prog.pools.iter().enumerate() {
        if ent_index.contains_key(&pd.name) {
            return Err(format!("line {}: pool '{}' collides with an entity type name (for-loops resolve both)",
                pd.line, pd.name));
        }
        if !(1..=65535).contains(&pd.cap) {
            return Err(format!("line {}: pool '{}': capacity {} out of range 1..=65535",
                pd.line, pd.name, pd.cap));
        }
        if pd.fields.len() > MAX_PFIELDS_SYNC {
            return Err(format!("line {}: pool '{}': {} fields declared (max {})",
                pd.line, pd.name, pd.fields.len(), MAX_PFIELDS_SYNC));
        }
        if pd.fields.is_empty() {
            return Err(format!("line {}: pool '{}' needs at least one field", pd.line, pd.name));
        }
        let mut seen = std::collections::HashSet::new();
        let mut fields = Vec::new();
        for f in &pd.fields {
            if !seen.insert(f.name.clone()) {
                return Err(format!("line {}: pool '{}': duplicate field '{}'", pd.line, pd.name, f.name));
            }
            if f.cold {
                return Err(format!("line {}: pool '{}': field '{}' — cold is an entity-row concept; pool fields are always cells",
                    pd.line, pd.name, f.name));
            }
            let (vt, default) = match &f.ty {
                Ty::Struct(_) => return Err(format!("internal: struct type survived lowering (field '{}') — a lilac bug, please report it", f.name)),
                Ty::Fixed => {
                    // int defaults widen <<8 like entity fields (Q24.8);
                    // a raw fix default wins.
                    let raw: i64 = f.default_fix.map(|v| v as i64)
                        .or(f.default_int.map(|v| v << 8))
                        .unwrap_or(0);
                    (VT::Fixed, raw as i32)
                }
                Ty::UInt(_) | Ty::SInt(_) => {
                    let raw = f.default_int.unwrap_or(0);
                    if f.default_fix.is_some() {
                        return Err(format!("line {}: pool '{}': field '{}': fixed default on an int field",
                            pd.line, pd.name, f.name));
                    }
                    (VT::Int, raw as i32)
                }
                Ty::Bool => {
                    let raw = f.default_bool.map(|b| if b { 1 } else { 0 }).unwrap_or(0);
                    (VT::Bool, raw)
                }
                Ty::Ang => (VT::Ang, f.default_int.unwrap_or(0) as i32),
                Ty::F32 => (VT::F32, f.default_int.unwrap_or(0) as i32), // raw IEEE bits
                // v23.6: f64 pool fields are SUPPORTED — each claims TWO
                // cell planes (lo, hi columns, the same order as every f64
                // value on the stack). The v7 wire format carries the width
                // in the schema vt tag (5 = f64); PL_LD64/PL_ST64 (0xBC/
                // 0xBD) move the pair; PL_PUSH/PL_REM/psort are width-aware.
                // Defaults stay +0.0 (both cells zero) — the pool default
                // cell is one i32 wide by design.
                Ty::F64 => {
                    if f.default_fix.is_some() || f.default_int.is_some() || f.default_bool.is_some() {
                        return Err(format!("line {}: pool '{}': field '{}': f64 fields default to +0.0 (explicit defaults are one 32-bit cell wide by design)",
                            pd.line, pd.name, f.name));
                    }
                    (VT::F64, 0)
                }
                // v54: 64-bit integer pool fields — two cell planes (schema
                // vt tag 8/9), PL_LD64/PL_ST64 move the pair, PL_PUSH/psort
                // width-aware. Explicit defaults fire (the one-cell law).
                Ty::I64 | Ty::U64 => {
                    if f.default_fix.is_some() || f.default_int.is_some() || f.default_bool.is_some() {
                        return Err(format!("line {}: pool '{}': field '{}': i64/u64 fields default to 0 (explicit defaults are one 32-bit cell wide by design)",
                            pd.line, pd.name, f.name));
                    }
                    (if matches!(f.ty, Ty::I64) { VT::I64 } else { VT::U64 }, 0)
                }
                // v23.7 Gate 1 (wire v10): vec4 pool fields LIFTED — a
                // vec4fixed field is FOUR cell planes (schema fw 4), accessed
                // whole-vector via PL_LD4/PL_ST4. The old gate ("host overlay
                // generators have no multi-lane pool schema") was stale — the
                // interop overlay covers ENTITY types only; pools never had a
                // host lane schema. Explicit defaults stay rejected: the
                // default record is one 32-bit cell wide (all four lanes
                // default to 0).
                Ty::Vec4Fixed => {
                    if f.default_fix.is_some() || f.default_int.is_some() || f.default_bool.is_some() {
                        return Err(format!("line {}: pool '{}': field '{}': vec4fixed fields default to all-zero lanes (explicit defaults are one 32-bit cell wide by design)",
                            pd.line, pd.name, f.name));
                    }
                    (VT::Vec4Fixed, 0)
                }
                // v23.7 part 5: vec4u8 pool fields LIFTED — the packed u8x4
                // IS one 32-bit cell (schema tag 6, width 1), so the SCALAR
                // pool ops (PL_LD/PL_ST, live since v20) address it
                // whole-cell and the packed-u8 arithmetic (VEC4U_ADD, 0xB5)
                // rides between them. The old gate ("a packed u8 cell has no
                // whole-vector pool op") was stale — a packed cell never
                // needed one; unlike vec4fixed (four planes) there is no new
                // opcode and NO wire bump (old readers already derive width 1
                // for any non-5/7 tag, and a pre-v23.1 runtime fails loudly
                // on the VEC4U_ADD opcode instead). Defaults mirror entity
                // fields exactly: the packed i32 cell (an int literal —
                // 0xAABBCCDD packs w<<24 | z<<16 | y<<8 | x).
                Ty::Vec4U8 => {
                    if f.default_fix.is_some() || f.default_bool.is_some() {
                        return Err(format!("line {}: pool '{}': field '{}': vec4u8 fields default to the packed cell (an int literal, e.g. 0x04030201 packs x=1 y=2 z=3 w=4)",
                            pd.line, pd.name, f.name));
                    }
                    (VT::Vec4U8, f.default_int.unwrap_or(0) as i32)
                }
                // v23 STEP 7: thread<T> in pools is forbidden.
                Ty::Thread(_) => {
                    return Err(format!("line {}: pool '{}': field '{}': thread<T> fields are forbidden in pools",
                        pd.line, pd.name, f.name));
                }
                Ty::Entity(_) => {
                    return Err(format!("line {}: pool '{}': field '{}': entity handles are forbidden in pools (handle-free cell design)",
                        pd.line, pd.name, f.name));
                }
            };
            fields.push(PoolFieldInfo { name: f.name.clone(), vt, default, private: f.private });
        }
        pools.push(PoolInfo { name: pd.name.clone(), cap: pd.cap, fields, ns: pool_ns[pi].clone() });
    }
    {
        let mut seen = std::collections::HashSet::new();
        for p in &pools {
            if !seen.insert(p.name.clone()) {
                return Err(format!("duplicate pool '{}'", p.name));
            }
        }
    }
    let pool_index: HashMap<String, usize> = pools.iter().enumerate()
        .map(|(i, p)| (p.name.clone(), i)).collect();

    // ---- v21 DICTS registry ----
    // Deterministic u32->u32 open-addressing tables in the flat image tail.
    // Capacity is the SLOT count and must be a power of two (the probe is a
    // bitmask); the loader checks the plane fit (ERR_LIMIT_DICTS).
    if prog.dicts.len() > 16 {
        return Err(format!("{} dicts declared (engine reserves 16)", prog.dicts.len()));
    }
    let mut dicts: Vec<DictInfo> = Vec::new();
    for dd in &prog.dicts {
        if !(2..=65536).contains(&dd.cap) || !dd.cap.is_power_of_two() {
            return Err(format!("line {}: dict '{}': capacity {} must be a power of two in 2..=65536 (the probe is a bitmask)",
                dd.line, dd.name, dd.cap));
        }
        if ent_index.contains_key(&dd.name) || pool_index.contains_key(&dd.name) {
            return Err(format!("line {}: dict '{}' collides with an entity or pool name",
                dd.line, dd.name));
        }
        dicts.push(DictInfo { name: dd.name.clone(), cap: dd.cap });
    }
    {
        let mut seen = std::collections::HashSet::new();
        for d in &dicts {
            if !seen.insert(d.name.clone()) {
                return Err(format!("duplicate dict '{}'", d.name));
            }
        }
    }
    let dict_index: HashMap<String, usize> = dicts.iter().enumerate()
        .map(|(i, d)| (d.name.clone(), i)).collect();

    // ---- v20 SIGNALS registry ----
    // Handlers must be existing 0-param helpers (fired by emit in order).
    // Validated fully here; the runtime sees only fn indices in the EMIT
    // opcode's extra words (no signal sections, no dispatch tables).
    let mut signals: Vec<SignalInfo> = Vec::new();
    for sd in &prog.signals {
        if signals.iter().any(|s| s.atom == sd.atom) {
            return Err(format!("line {}: duplicate signal #{}",
                sd.line, atom_name(sd.atom)));
        }
        let mut hs = Vec::new();
        for h in &sd.handlers {
            let fi = prog.fns.iter().position(|f| &f.name == h)
                .ok_or_else(|| format!("line {}: signal handler '{}' is not a declared fn",
                    sd.line, h))?;
            let f = &prog.fns[fi];
            if !f.params.is_empty() {
                return Err(format!("line {}: signal handler '{}' must take no parameters (globals carry the payload)",
                    sd.line, h));
            }
            hs.push(fi);
        }
        signals.push(SignalInfo { atom: sd.atom, handlers: hs });
    }
    let signal_index: HashMap<u16, usize> = signals.iter().enumerate()
        .map(|(i, s)| (s.atom, i)).collect();

    // Guard predicates are plain field/key/dist expressions — fsm_step cannot
    // appear inside one, so validation passes an EMPTY fsm list (also avoids
    // aliasing fsms while it is being mutated below).
    let no_fsms: Vec<FsmInfo> = Vec::new();
    let all_safe: Vec<bool> = Vec::new();
    for f in fsms.iter_mut() {
        if f.entity == usize::MAX {
            return Err(format!(
                "fsm '{}': no entity drives it (bind with `fsm: {}` in an entity block)",
                f.name, f.name));
        }
        let ei = f.entity;
        let fd = prog.fsms.iter().find(|d| d.atom == f.atom).unwrap();
        let dummy_fn = FnInfo {
            name: format!("<fsm:{}>", f.name), params: vec![("__ent".into(), VT::Ent(ei))],
            body: Vec::new(), kind: FnKind::UpdateEnt, entity: Some(ei), ret: None, line: f.line,
            draw_ok: false, ns: None,
        };
        let env = vec![("__ent".to_string(), VT::Ent(ei))];
        let refs = CtxRefs {
            atom_names: &atom_names, entities: &entities, globals: &globals, global_index: &global_index,
            ent_index: &ent_index, fn_index: &HashMap::new(), fns: &Vec::new(),
            tables: &Vec::new(), sound: &sound, keys: &keys, texts: &texts,
            scene_atom_ids: &scene_atom_ids, sprites: &Vec::new(),
            input_actions: &input_actions,
            music_atoms: &Vec::new(), anim_atoms: &Vec::new(),
            fsms: &no_fsms,
            arrays: &arrays, arr_index: &arr_index,
            pools: &pools, pool_index: &pool_index,
            dicts: &dicts, dict_index: &dict_index,
            signals: &signals, signal_index: &signal_index,
            draw_safe: &all_safe,
            drawq_slots: &drawq_slots,
        };
        let mut guards: Vec<Vec<(Expr, usize)>> = Vec::new();
        for (sname, gs) in &fd.states {
            let mut out = Vec::new();
            for (pred, target) in gs {
                let ti = f.states.iter().position(|s| s == target)
                    .ok_or_else(|| format!(
                        "line {}: fsm {}: state '{}' transitions to unknown state '{}'",
                        fd.line, f.name, sname, target))?;
                let rewritten = wrap_entity_fields(pred, ei, &entities);
                let vt = expr_type(&rewritten, &env, &dummy_fn, &refs).map_err(|e| {
                    format!("fsm {}: guard in state '{}': {}", f.name, sname, e)
                })?;
                if vt != VT::Bool {
                    return Err(format!("fsm {}: guard in state '{}' must be bool, got {:?}", f.name, sname, vt));
                }
                out.push((pred.clone(), ti));
            }
            guards.push(out);
        }
        f.guards = guards;
    }

    // ---- fn kinds ----
    // v14 wire guard: the fn count rides a u16 — 65,536+ fns would wrap
    // to zero and desync the whole file. Profile limits (default 128, up
    // to 512) are the loader's business; this is the format's hard floor.
    if prog.fns.len() > 65535 {
        return Err(format!("{} fns declared (max 65535 — u16 count on the wire)", prog.fns.len()));
    }
    let mut referenced: HashMap<String, FnKind> = HashMap::new();
    for (_, fname) in &prog.scene_atoms { referenced.insert(fname.clone(), FnKind::Scene); }
    for t in &prog.tables {
        for (_, fname) in &t.entries { referenced.insert(fname.clone(), FnKind::Table); }
    }

    let mut fns = Vec::new();
    for (fi, fd) in prog.fns.iter().enumerate() {
        if fd.math {
            continue; // v86: math fns live in the math table, not the VM fn list
        }
        let mut params: Vec<(String, VT)> = Vec::new();
        for (pn, pt) in &fd.params {
            let vt = match pt {
                Ty::Struct(_) => return Err(format!("internal: struct-typed param '{}' survived lowering — a lilac bug, please report it", pn)),
                Ty::Fixed => VT::Fixed,
                Ty::Bool => VT::Bool,
                Ty::Ang => VT::Ang,
                Ty::F32 => VT::F32,
                // v23.5: f64 params are SUPPORTED — 2 cells, pushed (lo, hi),
                // the callee's frame reserves two adjacent slots (value +
                // hidden high) exactly like an f64 local. vec4fixed (4 cells)
                // stays gated: the win is small and the churn is not.
                Ty::F64 => VT::F64,
                // v54: i64/u64 params — two cells each, exactly the f64
                // param law (the callee reserves the value + hidden-high
                // slot pair; the arg-window budget counts them double).
                Ty::I64 => VT::I64,
                Ty::U64 => VT::U64,
                Ty::Vec4Fixed => {
                    return Err(format!("line {}: fn '{}': param '{}' is vec4fixed — 4-cell params are not supported (args move 16 cells max total); use a global or entity field",
                        fd.line, fd.name, pn));
                }
                Ty::Vec4U8 => VT::Vec4U8,
                // v23.1: thread<T> is reserved (no spawn/join exists — see
                // the parser gate).
                Ty::Thread(_) => {
                    return Err(format!("line {}: fn '{}': param '{}': the thread<T> type is reserved for a future version (no spawn/join exists yet)",
                        fd.line, fd.name, pn));
                }
                Ty::UInt(_) | Ty::SInt(_) => VT::Int,
                Ty::Entity(name) => {
                    match ent_index.get(name) {
                        Some(i) => VT::Ent(*i),
                        None => return Err(format!("line {}: unknown entity type '{}' for param '{}'", fd.line, name, pn)),
                    }
                }
            };
            params.push((pn.clone(), vt));
        }
        // v23.1: 3 -> 7. Args ride the value stack; the VM frame's arg
        // window is 16 cells (v23.5 — widened from 8 for f64 params).
        if fd.params.len() > 7 {
            return Err(format!("line {}: fn '{}' has too many params (max 7)", fd.line, fd.name));
        }
        // v23.5: f64 params carry TWO cells each — the CALL-SITE arg window
        // (and the callee's param slots) is 16 cells. Enforced here so the
        // failure is a line-accurate compile error, not a runtime surprise.
        let arg_cells: usize = params.iter().map(|(_, vt)| if matches!(vt, VT::F64 | VT::I64 | VT::U64) { 2 } else { 1 }).sum();
        if arg_cells > 16 {
            return Err(format!("line {}: fn '{}' args move {} cells (max 16 — f64 params carry two); drop a param or narrow a type",
                fd.line, fd.name, arg_cells));
        }
        let kind = if let Some(k) = referenced.get(&fd.name) {
            *k
        } else {
            match fd.name.as_str() {
                // Slice 2a: generated input entry points run before the game.
                "__input_map_init" => {
                    if !params.is_empty() {
                        return Err(format!("line {}: __input_map_init() takes no params", fd.line));
                    }
                    FnKind::Init
                }
                "__input_map_update" => {
                    if !params.is_empty() {
                        return Err(format!("line {}: __input_map_update() takes no params", fd.line));
                    }
                    FnKind::Update0
                }
                "__fsm_init" => {
                    if !params.is_empty() {
                        return Err(format!("line {}: __fsm_init() takes no params", fd.line));
                    }
                    FnKind::Init
                }
                "__fsm_update" => {
                    if !params.is_empty() {
                        return Err(format!("line {}: __fsm_update() takes no params", fd.line));
                    }
                    FnKind::FsmUpdate
                }
                "__anim_init" => {
                    if !params.is_empty() {
                        return Err(format!("line {}: __anim_init() takes no params", fd.line));
                    }
                    FnKind::Init
                }
                "__anim_update" => {
                    if !params.is_empty() {
                        return Err(format!("line {}: __anim_update() takes no params", fd.line));
                    }
                    FnKind::FsmUpdate
                }
                "__nav_init" => {
                    if !params.is_empty() {
                        return Err(format!("line {}: __nav_init() takes no params", fd.line));
                    }
                    FnKind::Init
                }
                "__skel_init" => {
                    if !params.is_empty() {
                        return Err(format!("line {}: __skel_init() takes no params", fd.line));
                    }
                    FnKind::Init
                }
                "__gltf_init" => {
                    if !params.is_empty() {
                        return Err(format!("line {}: __gltf_init() takes no params", fd.line));
                    }
                    FnKind::Init
                }
                "__terrain_init" => {
                    if !params.is_empty() {
                        return Err(format!("line {}: __terrain_init() takes no params", fd.line));
                    }
                    FnKind::Init
                }
                name if name.starts_with("__wav_init") => {
                    if !params.is_empty() {
                        return Err(format!("line {}: __wav_init_N() takes no params", fd.line));
                    }
                    FnKind::Init
                }
                "__tilemap_init" => {
                    if !params.is_empty() {
                        return Err(format!("line {}: __tilemap_init() takes no params", fd.line));
                    }
                    FnKind::Init
                }
                "init" | "start" => {
                    if !params.is_empty() {
                        return Err(format!("line {}: init() takes no params", fd.line));
                    }
                    FnKind::Init
                }
                "update" => {
                    if params.is_empty() { FnKind::Update0 }
                    else if params.len() == 1 && matches!(params[0].1, VT::Ent(_)) { FnKind::UpdateEnt }
                    else { return Err(format!("line {}: update() must be () or (e: Entity)", fd.line)); }
                }
                "draw" => {
                    if params.is_empty() { FnKind::Draw0 }
                    else if params.len() == 1 && matches!(params[0].1, VT::Ent(_)) { FnKind::DrawEnt }
                    else { return Err(format!("line {}: draw() must be () or (e: Entity)", fd.line)); }
                }
                _ => FnKind::Helper,
            }
        };
        // param shape validation per kind
        match kind {
            FnKind::Scene => if !params.is_empty() {
                return Err(format!("line {}: scene fn '{}' must take no params", fd.line, fd.name));
            },
            FnKind::Table
                if (params.len() != 1 || !matches!(params[0].1, VT::Ent(_))) => {
                    return Err(format!("line {}: table fn '{}' must take one entity param", fd.line, fd.name));
                }
            _ => {}
        }
        let entity = params.iter().find_map(|(_, vt)| match vt {
            VT::Ent(i) => Some(*i),
            _ => None,
        });
        // helper max 7 params (matches the parser / 16-cell arg window; 15e
        // dynamic-ABI mirror programs declare up to 6); entity fns exactly 1
        if kind == FnKind::Helper && params.len() > 7 {
            return Err(format!("line {}: helper '{}' max 7 params", fd.line, fd.name));
        }
        if matches!(kind, FnKind::UpdateEnt | FnKind::DrawEnt) && params.len() != 1 {
            return Err(format!("line {}: entity fn '{}' takes exactly one entity param", fd.line, fd.name));
        }
        // table fns of one table must share entity type
        fns.push(FnInfo { name: fd.name.clone(), params, body: fd.body.clone(), kind, entity, ret: None, line: fd.line, draw_ok: false, ns: fn_ns[fi].clone() });
    }

    // fn uniqueness: keyed by (name, entity param). Entity fns (`update(e: T)`,
    // `draw(e: T)`) may overload the same name across entity types.
    {
        let mut seen = std::collections::HashSet::new();
        for f in &fns {
            if !seen.insert((f.name.clone(), f.entity)) {
                return Err(format!("line {}: duplicate fn '{}' for the same param type", f.line, f.name));
            }
        }
    }
    // fn_index for REFERENCES (call/scene/table): only unambiguous names.
    // Overloaded names (e.g. multiple `update(e: T)`) are not referenceable.
    let fn_index: HashMap<String, usize> = {
        let mut m = HashMap::new();
        let mut counts: HashMap<String, usize> = HashMap::new();
        for f in &fns { *counts.entry(f.name.clone()).or_insert(0) += 1; }
        for (i, f) in fns.iter().enumerate() {
            if counts[&f.name] == 1 {
                m.insert(f.name.clone(), i);
            }
        }
        m
    };

    // ---- v86 CUSTOM MATH: the INLINING pass — every math-fn call in
    // every VM fn body becomes the substituted body expression; powi/
    // remap desugar in the same walk. Runs BEFORE body checking (the
    // checker below then validates the expanded AST) and BEFORE return-
    // type inference (expanded returns are plain returns).
    crate::mathfn::expand(&mut fns, &math_table)?;

    // ---- v17 RETURN-TYPE INFERENCE (fixpoint) ----
    // Scan every fn's valued returns and unify them into a return type
    // BEFORE any body is checked, so calls in earlier-declared fns see
    // later-declared (and mutually-recursive) callees. Rounds alternate
    // "collect returns -> infer newly-resolvable fns" until stable; anything
    // still unresolved after that is a genuine error (return type depends on
    // an uninferable value or a call cycle) and is reported from the first
    // hard typing failure we saw.
    let mut rets: Vec<Option<VT>> = vec![None; fns.len()];
    {
        let empty_tables: Vec<TableInfo> = Vec::new();
        let empty_sprites: Vec<SpriteInfo> = Vec::new();
        let empty_music_atoms: Vec<u16> = Vec::new();
        let empty_anim_atoms: Vec<u16> = Vec::new();
        let empty_safe: Vec<bool> = Vec::new();
        let mut last_err: Option<String> = None;
        loop {
            let mut progressed = false;
            for fi in 0..fns.len() {
                if rets[fi].is_some() { continue; }
                // snapshot the current inference state into a VIEW the
                // typing rules can read (fns[].ret itself is only written
                // back after the loop stabilizes). A fresh view per fn lets
                // a fn resolved earlier in THIS round be seen by later ones.
                let mut fns_view = fns.clone();
                for (i, fv) in fns_view.iter_mut().enumerate() { fv.ret = rets[i]; }
                let refs = CtxRefs {
                    atom_names: &atom_names, entities: &entities, globals: &globals,
                    global_index: &global_index, ent_index: &ent_index,
                    fn_index: &fn_index, fns: &fns_view,
                    tables: &empty_tables, sound: &sound, keys: &keys, texts: &texts,
                    scene_atom_ids: &scene_atom_ids, sprites: &empty_sprites,
                    input_actions: &input_actions,
                    music_atoms: &empty_music_atoms, anim_atoms: &empty_anim_atoms,
                    fsms: &fsms, arrays: &arrays, arr_index: &arr_index,
                    pools: &pools, pool_index: &pool_index,
                    dicts: &dicts, dict_index: &dict_index,
                    signals: &signals, signal_index: &signal_index,
                    draw_safe: &empty_safe,
                    drawq_slots: &drawq_slots,
                };
                let f = &fns[fi];
                let mut env: Vec<(String, Option<VT>)> = f.params.iter()
                    .map(|(n, t)| (n.clone(), Some(*t))).collect();
                let mut collected: Vec<Option<VT>> = Vec::new();
                let mut err = None;
                walk_infer_returns(&f.body, &mut env, f, &refs, &rets, &mut collected, &mut err);
                if collected.is_empty() { continue; } // void fn: ret stays None
                if let Some(e) = err { if last_err.is_none() { last_err = Some(format!("line {}: fn '{}': {}", f.line, f.name, e)); } }
                if collected.iter().all(|t| t.is_some()) {
                    // unify: int widens to fixed (same rule as ternary arms);
                    // bool/ang must be homogeneous; entities cannot return
                    let mut unified: Option<VT> = None;
                    let mut bad = false;
                    for t in collected.iter().flatten() {
                        unified = match (unified, t) {
                            (None, t) => Some(*t),
                            (Some(VT::Fixed), VT::Int) | (Some(VT::Int), VT::Fixed) => Some(VT::Fixed),
                            (Some(VT::Ang), VT::Int) | (Some(VT::Int), VT::Ang) => Some(VT::Ang),
                            (Some(a), b) if a == *b => Some(*t),
                            (Some(a), b) => {
                                if last_err.is_none() {
                                    last_err = Some(format!("line {}: fn '{}' returns inconsistent types {:?} and {:?}",
                                        f.line, f.name, a, b));
                                }
                                bad = true;
                                break;
                            }
                        };
                    }
                    if !bad {
                        rets[fi] = unified;
                        progressed = true;
                    }
                }
            }
            if !progressed { break; }
        }
        // auto-run fns cannot return values (the value would be discarded);
        // unresolved valued fns surface their deferred error here
        for fi in 0..fns.len() {
            let f = &fns[fi];
            let has_valued = {
                let mut found = false;
                walk_valued_returns(&f.body, &mut found);
                found
            };
            if has_valued && matches!(f.kind, FnKind::Init | FnKind::Update0 | FnKind::FsmUpdate | FnKind::UpdateEnt
                                      | FnKind::Draw0 | FnKind::DrawEnt | FnKind::Table) {
                return Err(format!("line {}: fn '{}' is auto-run ({}); it cannot return a value",
                    f.line, f.name, fn_kind_name(f.kind)));
            }
            if has_valued && rets[fi].is_none() {
                return Err(last_err.unwrap_or_else(|| format!(
                    "line {}: cannot infer the return type of fn '{}' (call cycle?)", f.line, f.name)));
            }
        }
        for (f, r) in fns.iter_mut().zip(rets.iter()) {
            f.ret = *r;
        }
    }

    // ---- v23.6: baked-table f64 returns ----
    // Fns returning f64 are now SUPPORTED. The return register is one
    // 32-bit cell, so the f64 result rides a hidden global f64 array
    // `__ret64` — one slot per f64-returning fn, in fn declaration order.
    // Codegen lowers `return e` (f64) to: push slot; eval e (lo, hi);
    // ST_GARR __ret64; push 0; RET_V — and every expression-context call
    // of such a fn to: CALL_FN; push slot; LD_GARR __ret64 (pushes lo, hi).
    // The array rides ALL the existing wide-array machinery: v6+ schema
    // elem-width byte, GARR plane layout, snapshots/rollback, LD/ST_GARR
    // 64-bit helpers in both AOT backends, forge/tables bake-probe.
    // v54: i64/u64-returning fns ride the SAME channel (the array is a
    // raw two-cell slot plane — the bits are opaque; the elem tag stays
    // F64 as the width marker, so zero wire/loader/backend movement).
    let f64_ret_fns: Vec<usize> = fns.iter().enumerate()
        .filter(|(_, f)| matches!(f.ret, Some(VT::F64) | Some(VT::I64) | Some(VT::U64)))
        .map(|(i, _)| i).collect();
    let mut ret64_slot: Vec<Option<u16>> = vec![None; fns.len()];
    if !f64_ret_fns.is_empty() {
        for (slot, &fi) in f64_ret_fns.iter().enumerate() {
            ret64_slot[fi] = Some(slot as u16);
        }
        arrays.push(ArrInfo {
            name: "__ret64".to_string(),
            elem: VT::F64,
            elem_ty: Ty::F64,
            cap: f64_ret_fns.len() as u32,
            dims: vec![],
            ent: GLOBAL_ENT,
        });
    }

    // ---- v23.7: vec4fixed returns ----
    // Fns returning vec4fixed are now SUPPORTED. The ret register is one
    // 32-bit cell and a vec4fixed is FOUR cells, so the result rides a
    // hidden global fixed array `__ret128` — one 4-CELL slot per
    // vec4-returning fn, in fn declaration order (cap = 4 * count).
    // Codegen lowers `return e` (vec4fixed) to: eval e (x,y,z,w);
    // ST_GARR __ret128[k+3]; ST_GARR [k+2]; ST_GARR [k+1]; ST_GARR [k+0]
    // (descending lanes — each store pops idx+val); push 0; RET_V — and
    // every expression-context call of such a fn to: CALL_FN; then four
    // ascending LD_GARR loads (pushes x,y,z,w). Plain 1-cell stores/loads
    // only: no wire, VM, or backend change for the return channel itself.
    let vec4_ret_fns: Vec<usize> = fns.iter().enumerate()
        .filter(|(_, f)| f.ret == Some(VT::Vec4Fixed))
        .map(|(i, _)| i).collect();
    let mut ret128_slot: Vec<Option<u16>> = vec![None; fns.len()];
    if !vec4_ret_fns.is_empty() {
        for (slot, &fi) in vec4_ret_fns.iter().enumerate() {
            ret128_slot[fi] = Some(slot as u16);
        }
        arrays.push(ArrInfo {
            name: "__ret128".to_string(),
            elem: VT::Fixed,
            elem_ty: Ty::Fixed,
            cap: (vec4_ret_fns.len() as u32) * 4,
            dims: vec![],
            ent: GLOBAL_ENT,
        });
    }

    // ---- tables ----
    let mut tables = Vec::new();
    for td in &prog.tables {
        // v55: the count cap moves 255 -> 65535. The legacy section's count
        // byte (u8) carries only the first 255 NARROW entries; everything
        // beyond that rides the v15 wide dispatch trailer (flags bit 7),
        // whose per-table count is u16. Dup keys are now loud (below) so
        // 65535 distinct u16 keys is the honest ceiling the wire can spell.
        if td.entries.len() > 65535 {
            return Err(format!("table {}: {} entries (max 65535 — u16 count on the wire)",
                td.name, td.entries.len()));
        }
        let mut entries = Vec::new();
        let mut ent_ty: Option<usize> = None;
        for (key, fname) in &td.entries {
            let fi = *fn_index.get(fname)
                .ok_or_else(|| format!("table {}: unknown fn '{}'", td.name, fname))?;
            if fns[fi].kind != FnKind::Table {
                return Err(format!("table {}: fn '{}' is not a table fn (needs one entity param)", td.name, fname));
            }
            let et = fns[fi].entity
                .ok_or_else(|| format!("table {}: fn '{}' lost entity param", td.name, fname))?;
            if let Some(prev) = ent_ty {
                if prev != et {
                    return Err(format!("table {}: fns must share one entity type", td.name));
                }
            } else {
                ent_ty = Some(et);
            }
            entries.push((*key, fi as u16));
        }
        entries.sort_by_key(|(k, _)| *k);
        // v55: duplicate keys are LOUD (sorted + adjacent scan — O(n log n),
        // not the O(n^2) any()-in-loop that a 65535-entry table would turn
        // into two billion comparisons). The old pipeline emitted both
        // entries; the loader wrote the same slot twice and file order
        // silently won — a typo'd table meant the WRONG behavior ran with
        // zero diagnostics. One key, one entry, one dispatch.
        for w in entries.windows(2) {
            if w[0].0 == w[1].0 {
                return Err(format!("table {}: duplicate key {} (one key, one entry — the old silent last-wins overwrite is closed)", td.name, w[0].0));
            }
        }
        tables.push(TableInfo { name: td.name.clone(), entries });
    }

    // ---- scenes ----
    let mut scenes = Vec::new();
    for (atom, fname) in &prog.scene_atoms {
        let fi = *fn_index.get(fname)
            .ok_or_else(|| format!("scene {}: unknown fn '{}'", atom_name(*atom), fname))?;
        if fns[fi].kind != FnKind::Scene {
            return Err(format!("scene {}: fn '{}' must take no params", atom_name(*atom), fname));
        }
        scenes.push((*atom, fi as u16));
    }

    // ---- sprites (bake) ----
    let mut sprites = Vec::new();
    if prog.sprites.len() > 65535 {
        return Err(format!("{} sprites declared (max 65535 — u16 count on the wire)", prog.sprites.len()));
    }
    for sd in &prog.sprites {
        sprites.push(bake_sprite(sd)?);
    }

    // ---- music ----
    let mut music = Vec::new();
    for md in &prog.music {
        // runtime contract: 4 voice kinds (square/tri/noise/saw) and the
        // 40B voice slot fits 16 steps — both mirrored here, loud
        if md.voices.len() > 4 {
            return Err(format!("music #{}: {} voices (max 4: square/tri/noise/saw)",
                md.atom, md.voices.len()));
        }
        let mut voices = Vec::new();
        for v in &md.voices {
            let wave = match v.wave { Wave::Square => 0, Wave::Tri => 1, Wave::Noise => 2, Wave::Saw => 3 };
            let mut rows = Vec::new();
            for s in &v.steps {
                let r = match s {
                    Step::Note(n) => ((*n as u16) << 4) | v.vol as u16,
                    Step::Hold => 0xFFE0 | v.vol as u16,
                    Step::Silence => 0xFFF0 | v.vol as u16,
                    Step::Hit => v.vol as u16,   // high nibble 0: no note (row = note<<4 | vol)
                };
                rows.push(r);
            }
            voices.push(VoiceInfo { wave, vol: v.vol, rows });
        }
        if !(30..=400).contains(&md.bpm) {
            return Err(format!("music {}: bpm {} out of range 30..400", atom_name(md.atom), md.bpm));
        }
        music.push(MusicInfo { atom: md.atom, bpm: md.bpm, voices });
    }

    // ---- sfx ----
    let mut sfx = Vec::new();
    for sd in &prog.sfx {
        if !sound.contains(&sd.atom) {
            return Err(format!("sfx #{}: atom not declared in sound {{}} block", atom_name(sd.atom)));
        }
        // v8 OPTIMIZER subsystem 4: a build-time-fitted program replaces the
        // legacy wave params (main.rs ran the WAV analysis BEFORE checking;
        // the runtime consumes only the baked numbers).
        if let Some(fit) = fitted_audio.get(&sd.atom) {
            let kind = match &fit.model {
                crate::opt::audio::FittedModel::Fm(_) => 4u8,
                crate::opt::audio::FittedModel::Add(_) => 5u8,
            };
            sfx.push(SfxInfo {
                atom: sd.atom, wave: kind, kind, freq: 0, sweep: 0, decay: 1, vol: 0,
                fitted: Some(fit.model.clone()),
            });
            continue;
        }
        let wave = match sd.wave { Wave::Square => 0, Wave::Tri => 1, Wave::Noise => 2, Wave::Saw => 3 };
        sfx.push(SfxInfo {
            atom: sd.atom, wave, kind: wave, freq: sd.freq, sweep: sd.sweep,
            decay: sd.decay.max(1), vol: sd.vol, fitted: None,
        });
    }

    // ---- anims ----
    let mut anims = Vec::new();
    for ad in &prog.anims {
        let info = compress_anim(ad)?;
        // runtime sync: ANIM_STRIDE reserves MAX_SEGS=32 segments per curve
        // (mirrors GLOBALS_BYTES_SYNC below — keep the two in lockstep)
        if info.segs.len() > 32 {
            return Err(format!("anim #{}: RDP compression left {} segments (max 32 — the engine's ANIM_STRIDE reserves 32; add keys or simplify the curve)",
                ad.atom, info.segs.len()));
        }
        anims.push(info);
    }

    // ---- statement/expression checking per fn ----
    // v17 DRAW-SAFETY FIXPOINT (see stmt::compute_draw_safe): computed once
    // before any body is checked so CallStmt sites can gate draw fns on it.
    let draw_safe: Vec<bool> = stmt::compute_draw_safe(&fns);
    // v23.13 PRESENTATION HELPERS: prove, per helper, that every call path
    // starts in a draw fn. A helper that passes may contain draw statements
    // (draw/draw_text/draw_num/draw_numz/draw3d/draw3di) — shared glyph
    // fonts and HUD builders become legal WITHOUT widening what update()
    // may do. The proof is two BFS reachability sets over the call graph:
    //   draw_reach — reachable from Draw0/DrawEnt fns
    //   sim_reach  — reachable from Init/Update0/UpdateEnt/Scene/Table fns
    // A helper is draw_ok iff (in draw_reach) && (NOT in sim_reach) &&
    // (contains no sim-side statements — spawn/kill/push/save/goto/...).
    // The draw_safe fixpoint already computes the "no sim statements"
    // half; reachability adds the "called only from draw" half.
    compute_draw_helper_ok(&mut fns, &fn_index, &draw_safe);
    for f in &fns {
        let mut env = FnEnv { locals: f.params.clone(), loop_depth: 0 };
        check_block(&f.body, &mut env, f, &CtxRefs {
            atom_names: &atom_names, entities: &entities, globals: &globals, global_index: &global_index, ent_index: &ent_index,
            fn_index: &fn_index, fns: &fns, tables: &tables, sound: &sound, keys: &keys,
            texts: &texts, scene_atom_ids: &scene_atom_ids,
            input_actions: &input_actions,
            sprites: &sprites, music_atoms: &music.iter().map(|m| m.atom).collect::<Vec<_>>(),
            anim_atoms: &anims.iter().map(|a| a.atom).collect::<Vec<_>>(), fsms: &fsms,
            arrays: &arrays, arr_index: &arr_index,
            pools: &pools, pool_index: &pool_index,
            dicts: &dicts, dict_index: &dict_index,
            signals: &signals, signal_index: &signal_index, draw_safe: &draw_safe,
            drawq_slots: &drawq_slots,
        })?;
    }

    let sprite_atoms: Vec<u16> = sprites.iter().map(|s| s.atom).collect();
    let music_atoms: Vec<u16> = music.iter().map(|m| m.atom).collect();
    let anim_atoms: Vec<u16> = anims.iter().map(|a| a.atom).collect();
    Ok(Ctx {
        atom_names, game, sound, keys, texts, text_variants, scenes, sprites, music, sfx, anims,
        entities, globals, globals_bits, arrays, baked, pools, dicts, typed_fields, fns, ret64_slot, ret128_slot, tables, fsms,
        ent_index, global_index, tf_index, arr_index, pool_index, dict_index, fn_index,
                scene_atom_ids,
        sprite_atoms,
        music_atoms,
        anim_atoms,
        input_actions,
        signals, signal_index,
        // v24 plane split: empty here — compile_source injects the
        // --embed-asset bytes AFTER check (the source language has no
        // asset syntax yet; P26's content pipeline designs that surface).
        assets: Vec::new(),
        draw_safe_ctx: draw_safe,
        // v78 STAGED-B: the render block's slot table (empty = no render
        // block = drawq is refused loudly downstream)
        drawq_slots,
        drawq_wire,
        render_inferred: render_decl.map(|r| r.inferred).unwrap_or(false),
        // v23 TIER PURITY: populated by opt::tier::compute_tier_purity after
        // the checker returns. None here = "pass not yet run" — main.rs
        // invokes it immediately after check().
        tier_purity_ctx: None,
    })
}

impl Ctx {
    /// Borrow view for codegen: typing rules without re-computation.
    pub fn refs(&self) -> CtxRefs<'_> {
        CtxRefs {
            atom_names: &self.atom_names,
            entities: &self.entities,
            globals: &self.globals,
            global_index: &self.global_index,
            ent_index: &self.ent_index,
            fn_index: &self.fn_index,
            fns: &self.fns,
            tables: &self.tables,
            sound: &self.sound,
            keys: &self.keys,
            texts: &self.texts,
            scene_atom_ids: &self.scene_atom_ids,
            input_actions: &self.input_actions,
            sprites: &self.sprites,
            music_atoms: &self.music_atoms,
            anim_atoms: &self.anim_atoms,
            fsms: &self.fsms,
            arrays: &self.arrays,
            arr_index: &self.arr_index,
            pools: &self.pools,
            pool_index: &self.pool_index,
            dicts: &self.dicts,
            dict_index: &self.dict_index,
            signals: &self.signals,
            signal_index: &self.signal_index,
            draw_safe: &self.draw_safe_ctx,
            drawq_slots: &self.drawq_slots,
        }
    }
}


// ---------------- statement/expression checking ----------------

pub struct CtxRefs<'a> {
    atom_names: &'a Vec<String>,
    /// v78 STAGED-B: the render block's drawq slot table — (slot name, slot
    /// index) in declaration order; empty = no render block (drawq refused).
    drawq_slots: &'a Vec<(String, u16)>,
    entities: &'a Vec<EntityInfo>,
    globals: &'a Vec<FieldInfo>,
    global_index: &'a HashMap<String, usize>,
    ent_index: &'a HashMap<String, usize>,
    fn_index: &'a HashMap<String, usize>,
    fns: &'a Vec<FnInfo>,
    tables: &'a Vec<TableInfo>,
    sound: &'a Vec<u16>,
    keys: &'a Vec<u16>,
    texts: &'a Vec<(u16, String)>,
    scene_atom_ids: &'a Vec<u16>,
    /// Slice 2a: baked action map for action_* builtins (None = no map).
    pub input_actions: &'a Option<crate::input_format::InputMap>,
    sprites: &'a Vec<SpriteInfo>,
    music_atoms: &'a Vec<u16>,
    anim_atoms: &'a Vec<u16>,
    fsms: &'a Vec<FsmInfo>,
    /// v11 ARRAYS: registry + (scope, name) -> id. Shared by expression
    /// typing, lvalue typing, alen() and draw3d validation.
    pub arrays: &'a Vec<ArrInfo>,
    pub arr_index: &'a HashMap<(u8, String), usize>,
    /// v20 POOLS: registry + name -> id. Shared by lvalue/expression typing
    /// and the plen/pfull builtins.
    pub pools: &'a Vec<PoolInfo>,
    pub pool_index: &'a HashMap<String, usize>,
    /// v21 DICTS: registry + name -> id (mput/mdel statements, mget/mlen
    /// expressions all resolve through this). Registry surface: hosts and
    /// later passes read the registry even when this pass matches by name.
    #[allow(dead_code)]
    pub dicts: &'a Vec<DictInfo>,
    pub dict_index: &'a HashMap<String, usize>,
    /// v20 SIGNALS: atom -> handler binding (checker-side emit validation).
    /// Registry surface (see dicts).
    #[allow(dead_code)]
    pub signals: &'a Vec<SignalInfo>,
    pub signal_index: &'a HashMap<u16, usize>,
    /// v17: per-fn draw-safety (transitive) — draw fns may only call fns
    /// that only contain presentation statements.
    pub draw_safe: &'a Vec<bool>,
}

impl<'a> CtxRefs<'a> {
    /// Resolve an array base expression to its registry id, FLATTENING v17
    /// nested indices (`grid[i][j]` -> base `grid` + 2 indices).
    /// `name[i]` names a global array; `e.name[i]` names an array of e's
    /// entity type. Anything else (expressions, unknown names, wrong scope)
    /// is a hard error.
    pub fn resolve_arr(&self, base: &Expr, env: &[(String, VT)]) -> Result<usize, String> {
        let (root, _indices) = flatten_arr_access(base);
        match root {
            Expr::Ident(name) => self.arr_index
                .get(&(GLOBAL_ENT, name.clone()))
                .copied()
                .ok_or_else(|| format!("unknown global array '{}' (entity arrays need the handle prefix, e.g. e.{})", name, name)),
            Expr::Field(inner, fname) => {
                let v = match &**inner {
                    Expr::Ident(v) => v,
                    _ => return Err("array base must be a variable or variable.field".into()),
                };
                let ei = match env.iter().find(|(n, _)| n == v).map(|(_, vt)| *vt) {
                    Some(VT::Ent(ei)) => ei,
                    _ => return Err(format!("'{}' is not an entity variable", v)),
                };
                self.arr_index.get(&(ei as u8, fname.clone())).copied().ok_or_else(|| {
                    format!("entity {} has no array '{}'", self.entities[ei].name, fname)
                })
            }
            _ => Err("array base must be a name or entity handle field".into()),
        }
    }

    /// Compile-time bounds PROOF for literal indices — the Lila flavor of
    /// safety: out-of-range literals are build errors, dynamic indices wrap.
    /// v17: one index per declared dimension (2 for grids), each proven
    /// against its own axis extent; the combined linear cell stays in range
    /// by construction (each axis wraps on its own extent).
    fn check_index(&self, arr_id: usize, indices: &[&Expr], env: &[(String, VT)], f: &FnInfo) -> Result<VT, String> {
        let a = &self.arrays[arr_id];
        let ndims = if a.dims.is_empty() { 1 } else { a.dims.len() };
        if indices.len() != ndims {
            let shape = if a.dims.is_empty() {
                format!("1-D ({} cells)", a.cap)
            } else {
                a.dims.iter().map(|d| d.to_string()).collect::<Vec<_>>().join("x")
            };
            return Err(format!(
                "line {}: array '{}' is {} and takes {} index(es), {} given",
                f.line, a.name, shape, ndims, indices.len()));
        }
        for (d, ix) in indices.iter().enumerate() {
            let ivt = expr_type(ix, env, f, self)?;
            if ivt != VT::Int {
                return Err(format!("line {}: array '{}' index must be int, got {:?}", f.line, a.name, ivt));
            }
            if let Expr::IntLit(v) = ix {
                let extent = if a.dims.is_empty() { a.cap } else { a.dims[d] };
                if (*v as u64) >= extent as u64 {
                    return Err(format!(
                        "line {}: array '{}' index {} out of bounds 0..{} (proven at compile time)",
                        f.line, a.name, v, extent
                    ));
                }
            }
        }
        Ok(a.elem)
    }
}

impl<'a> CtxRefs<'a> {
    /// Public typing entry (used by codegen).
    pub fn expr_type(&self, e: &Expr, env: &[(String, VT)], f: &FnInfo) -> Result<VT, String> {
        // Optimizer intrinsics (INTR_BIT01 / INTR_FSM_NEXT / INTR_COLLIDE_MASK)
        // are injected by the passes AFTER checking; codegen still types their
        // SURROUNDING expressions through here, so they carry their proven
        // result type (all three yield Int at the VM level).
        if matches!(e, Expr::Intrin(..)) {
            return Ok(VT::Int);
        }
        expr_type(e, env, f, self)
    }
    fn aname(&self, a: u16) -> String {
        self.atom_names.get(a as usize).cloned().unwrap_or_else(|| format!("#{}", a))
    }
    fn domain_pos(&self, dom: &[u16], a: u16, dom_name: &str) -> Result<u16, String> {
        dom.iter().position(|&x| x == a)
            .map(|p| p as u16)
            .ok_or_else(|| format!("#{} is not declared in the {} domain", self.aname(a), dom_name))
    }
}


// ---------------- v17: return-type inference helpers ----------------

/// Flatten `grid[i][j]` / `e.trail[i]` / `name` into (root, [indices]).
/// Peels chained Index nodes off the base; the root is what `resolve_arr`
/// accepts (Ident or entity field).
pub(crate) fn flatten_arr_access(e: &Expr) -> (&Expr, Vec<&Expr>) {
    let mut indices: Vec<&Expr> = Vec::new();
    let mut cur = e;
    while let Expr::Index(base, ix) = cur {
        indices.push(ix);
        cur = base;
    }
    indices.reverse();
    (cur, indices)
}

fn fn_kind_name(k: FnKind) -> &'static str {
    match k {
        FnKind::Init => "init",
        FnKind::Update0 => "update()",
        FnKind::FsmUpdate => "__fsm_update()",
        FnKind::UpdateEnt => "update(e)",
        FnKind::Draw0 => "draw()",
        FnKind::DrawEnt => "draw(e)",
        FnKind::Helper => "helper",
        FnKind::Scene => "scene",
        FnKind::Table => "table",
    }
}

/// Does any `return expr;` exist anywhere in this body?
fn walk_valued_returns(stmts: &[Stmt], found: &mut bool) {
    if *found { return; }
    for s in stmts {
        match s {
            // v23.2 SPANS: positional wrapper — look through.
            Stmt::At { inner, .. } => walk_valued_returns(std::slice::from_ref(inner), found),
            Stmt::Return(Some(_)) => { *found = true; return; }
            Stmt::If(_, a, b) => { walk_valued_returns(a, found); walk_valued_returns(b, found); }
            Stmt::While(_, b) | Stmt::For(_, _, b) | Stmt::ForNum(_, _, _, b) => walk_valued_returns(b, found),
            Stmt::ForMask(_, _, _, b) => walk_valued_returns(b, found),
            Stmt::Switch(_, arms, dflt) => {
                for (_, body) in arms { walk_valued_returns(body, found); }
                if let Some(d) = dflt { walk_valued_returns(d, found); }
            }
            _ => {}
        }
    }
}

/// Best-effort typing for the inference pre-pass: like expr_type, but any
/// failure (unknown local from an unresolved call, forward fn with no
/// inferred return yet, ...) yields None instead of an error — the real
/// check pass re-types everything and surfaces genuine errors later.
/// USER CALLS resolve through the LIVE `rets` table (the fixpoint's
/// in-progress state), so a callee resolved earlier in the same round is
/// visible — `fns[].ret` is only written back after the loop stabilizes.
fn infer_expr_opt(
    e: &Expr,
    env: &[(String, Option<VT>)],
    f: &FnInfo,
    r: &CtxRefs,
    rets: &[Option<VT>],
) -> Option<VT> {
    if let Expr::Call(name, args) = e {
        if let Some(&fi) = r.fn_index.get(name) {
            let target = &r.fns[fi];
            if matches!(target.kind, FnKind::Scene | FnKind::Helper) {
                let mut all = true;
                for a in args {
                    if infer_expr_opt(a, env, f, r, rets).is_none() { all = false; break; }
                }
                if !all { return None; }
                return rets.get(fi).copied().flatten();
            }
        }
    }
    let env_typed: Vec<(String, VT)> = env.iter()
        .filter_map(|(n, t)| t.map(|t| (n.clone(), t))).collect();
    expr_type(e, &env_typed, f, r).ok()
}

/// Walk a body maintaining an Option-typed local env (None = type depends on
/// something unresolved this round), collecting the types of valued returns.
fn walk_infer_returns(
    stmts: &[Stmt],
    env: &mut Vec<(String, Option<VT>)>,
    f: &FnInfo,
    r: &CtxRefs,
    rets: &[Option<VT>],
    out: &mut Vec<Option<VT>>,
    err: &mut Option<String>,
) {
    for s in stmts {
        match s {
            // v23.2 SPANS: positional wrapper — look through.
            Stmt::At { inner, .. } => walk_infer_returns(std::slice::from_ref(inner), env, f, r, rets, out, err),
            Stmt::Let(name, e) => {
                let t = match infer_expr_opt(e, env, f, r, rets) {
                    Some(t) => Some(t),
                    None => {
                        if err.is_none() {
                            let env_typed: Vec<(String, VT)> = env.iter()
                                .filter_map(|(n, t)| t.map(|t| (n.clone(), t))).collect();
                            if let Err(e2) = expr_type(e, &env_typed, f, r) {
                                *err = Some(e2);
                            }
                        }
                        None
                    }
                };
                if let Some(slot) = env.iter_mut().find(|(n, _)| n == name) {
                    slot.1 = t;
                } else {
                    env.push((name.clone(), t));
                }
            }
            Stmt::Return(Some(e)) => {
                let t = match infer_expr_opt(e, env, f, r, rets) {
                    Some(t) => Some(t),
                    None => {
                        if err.is_none() {
                            let env_typed: Vec<(String, VT)> = env.iter()
                                .filter_map(|(n, t)| t.map(|t| (n.clone(), t))).collect();
                            if let Err(e2) = expr_type(e, &env_typed, f, r) {
                                *err = Some(e2);
                            }
                        }
                        None
                    }
                };
                out.push(t);
            }
            Stmt::If(c, a, b) => {
                let _ = infer_expr_opt(c, env, f, r, rets);
                walk_infer_returns(a, env, f, r, rets, out, err);
                walk_infer_returns(b, env, f, r, rets, out, err);
            }
            Stmt::While(c, b) => {
                let _ = infer_expr_opt(c, env, f, r, rets);
                walk_infer_returns(b, env, f, r, rets, out, err);
            }
            Stmt::For(var, ent, b) => {
                if let Some(ei) = r.ent_index.get(ent) {
                    if let Some(slot) = env.iter_mut().find(|(n, _)| n == var) {
                        slot.1 = Some(VT::Ent(*ei));
                    } else {
                        env.push((var.clone(), Some(VT::Ent(*ei))));
                    }
                    walk_infer_returns(b, env, f, r, rets, out, err);
                    env.retain(|(n, _)| n != var);
                }
            }
            Stmt::ForNum(var, a, b, body) => {
                let _ = infer_expr_opt(a, env, f, r, rets);
                let _ = infer_expr_opt(b, env, f, r, rets);
                if let Some(slot) = env.iter_mut().find(|(n, _)| n == var) {
                    slot.1 = Some(VT::Int);
                } else {
                    env.push((var.clone(), Some(VT::Int)));
                }
                walk_infer_returns(body, env, f, r, rets, out, err);
                env.retain(|(n, _)| n != var);
            }
            Stmt::Switch(x, arms, dflt) => {
                let _ = infer_expr_opt(x, env, f, r, rets);
                for (_, body) in arms { walk_infer_returns(body, env, f, r, rets, out, err); }
                if let Some(d) = dflt { walk_infer_returns(d, env, f, r, rets, out, err); }
            }
            _ => {}
        }
    }
}

#[cfg(test)]
mod scene_tree_tests {
    use super::scene_tree_check;

    fn prog(src: &str) -> crate::ast::Program {
        let (toks, atoms) = crate::lexer::Lexer::new(src).tokenize().unwrap();
        let mut p = crate::parser::Parser::new(toks, atoms);
        p.parse_program().unwrap()
    }
    fn err(src: &str) -> String {
        scene_tree_check(&prog(src)).unwrap_err()
    }

    #[test]
    fn rejects_unknown_parent() {
        let e = err("entity A { x: fixed } entity B { x: fixed  parent: Zzz }");
        assert!(e.contains("parent `Zzz` is not an entity in this cart"), "{}", e);
    }

    #[test]
    fn rejects_cycle() {
        let e = err("entity A { x: fixed  parent: B } entity B { x: fixed  parent: A }");
        assert!(e.contains("parent chain loops through"), "{}", e);
    }

    #[test]
    fn rejects_different_type() {
        let e = err("entity A { x: fixed  parent: B } entity B { x: fixed  y: fixed }");
        assert!(e.contains("parent `B` is a different type — a child must have the same type as its parent"), "{}", e);
    }

    #[test]
    fn rejects_depth_over_16() {
        let mut src = String::new();
        src.push_str("entity N0 { x: fixed }\n");
        let mut i = 1;
        while i <= 17 {
            src.push_str(&format!("entity N{} {{ x: fixed  parent: N{} }}\n", i, i - 1));
            i += 1;
        }
        let e = err(&src);
        assert!(e.contains("parent chain is deeper than 16"), "{}", e);
    }

    #[test]
    fn accepts_a_three_node_chain() {
        let src = "entity N { x: fixed } entity K1 { x: fixed  parent: N } entity K2 { x: fixed  parent: K1 }";
        assert!(scene_tree_check(&prog(src)).is_ok());
    }
}
