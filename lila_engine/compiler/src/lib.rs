//! lilac — the LILA compiler LIBRARY.
//!
//! v23.11 Stage 2: the pipeline lives here so the compiler can be built as a
//! wasm32-unknown-unknown cdylib and run INSIDE the browser editor
//! (`web/editor.html`). The CLI (`main.rs`) is a thin skin over the same
//! functions — one compiler, two hosts, zero drift by construction.
//!
//! The pipeline (all DEV-TIME — the player never runs any of this; the
//! runtime executes only the finished math baked into the .libyte):
//!
//!   [lex/parse] -> [AUDIO: .wav -> O(1) f(t) fits] -> [checker]
//!     -> opt::ranges  (minimum bit-width synthesis, `optimize: true`)
//!     -> opt::soa     (cache-line SoA repack + Zig comptime manifest)
//!     -> opt::physics (Chebyshev guards + Galois 32-lane collision masks)
//!     -> opt::fsm     (bit-plane transition tables + branchless expansion)
//!     -> [codegen] -> [huffman + .libyte v3]
//!
//! LEGACY CONTRACT: a game that uses NONE of the new features (no
//! `optimize: true`, no `fsm` blocks, no `sfx ... from:`) takes NO passes and
//! produces byte-identical .libyte output to the pre-optimizer compiler.

pub mod lexer;
pub mod include;
/// Slice 1 (Godot-parity roadmap): the `.lilascene` scene format, tree
/// model, compile-time validation and save path (dev-time only).
pub mod scene_format;
/// Slice 8a: compile-time NavMesh bake and `.linav` format.
pub mod nav_format;
pub mod skel_format;
pub mod gltf_format;
pub mod terrain_format;
pub mod tilemap_format;
pub mod wav_format;
pub mod vorbis_format;
/// Slice 14d-1: Ogg Opus header/TOC parse wrapper and `__opus_dataN` bake.
pub mod opus_format;
/// Slice 2a: `.lainput` named input actions (compile-time parser + bake).
pub mod input_format;
/// Slice 6a: `.lilafsm` state-machine graph format, compile-time parser and lowering.
pub mod fsm_format;
/// Slice 6b: `.lilaanim` animation clip format, compile-time parser and lowering.
pub mod anim_format;
pub mod ast;
pub mod parser;
pub mod checker;
pub mod codegen;
pub mod huffman;
pub mod libyte;
pub mod disasm;
pub mod diag;
pub mod opt;
/// O3: `.lilacache/` content-addressed build cache.
pub mod cache;
pub mod states;
pub mod synth;
pub mod gameplay;
/// v53 NAMESPACES + VISIBILITY: the scope layer (see scope.rs docs).
pub mod scope;
pub mod mathfn;
pub mod collide_class;
pub mod dreamtrace;
pub mod forge;
pub mod front;
/// Slice 15d: LSP server (`lilac lsp --stdio`).
pub mod lsp;
/// Slice 16: one-command export bundles (`lilac export`).
pub mod export;
/// Slice 1 (Sanad part 3): LILA-SSA — the canonical multi-language IR,
/// its versioned binary + JSON interchange forms, its static verifier and
/// the mechanical .lila/.ts -> SSA lowering.
pub mod lila_ssa;
pub mod host_surface;
/// v80 OPT_RENDER §13 — the Table-Driven Synthesis: the Feature Manifest
/// (spec/render_spec.toml) and its generated registries. build.rs stamps
/// these files on every build; they are COMMITTED (R1) and line-stamped
/// (R2). The prim vocabulary, the style limits and the opcode pin flow
/// from here; the math stays handwritten (R4).
pub mod gen_spec_registry;
/// v81: the VM opcode vocabulary (OP_* consts, sig forms, disasm
/// mnemonics) — generated from the same manifest, glob-re-exported by
/// codegen.rs so the constants did not move namespace-wise.
pub mod f2_ids;
pub mod ddnum;
pub mod gen_opcodes;
#[path = "gen_spec_gates.rs"]
#[cfg(test)]
mod gen_spec_gates;

#[derive(Debug)]
pub struct BuildReport {
    pub source_bytes: usize,
    pub libyte_bytes: usize,
    pub libyte: Vec<u8>,
    pub code_uncompressed: usize,
    pub code_huffman: usize,
    pub opt: opt::OptReport,
    /// file format version emitted (1, 2 or 3)
    pub version: u16,
    /// v19: the cartridge fn table in WIRE ORDER — (name, nparams). Index i
    /// here IS fn_idx i in the cartridge records (codegen emits ctx.fns in
    /// order; libyte writes the records in that same order). FORGE's table
    /// promotion relies on this identity.
    pub fn_table: Vec<(String, u8)>,
    /// v23.7 VEC4FIXED RETURNS: (array id of the hidden `__ret128` global
    /// fixed array, per-fn slot). Present iff at least one fn returns
    /// vec4fixed. The forge's table promotion uses this to SKIP vec4 fns
    /// loudly (the probe cache stores one cell — a vec4 result is four).
    pub ret128: Option<(u16, Vec<Option<u16>>)>,
    /// v23: --emit-bridges report (pointer-overlay layouts written to disk)
    pub interop: Option<forge::interop::InteropReport>,
    /// v23.5 ABI v2: optional AOT artifacts emitted from the SAME Code that
    /// was packed above — the AOT view and the shipped cartridge can never
    /// drift again (the old `lilac aot` re-ran a SHORTER pipeline).
    pub aot: Option<AotArtifacts>,
    /// v23.13 EDITOR DEBUG INFO: the reflection table the browser editor's
    /// watch / entity / pool / sprite panels decode. Built from the FINAL
    /// post-SoA Ctx — the same field offsets the .libyte schema carries —
    /// so the editor's view of memory can never disagree with the wire.
    /// Pure metadata: carts, replays and goldens are byte-identical with or
    /// without it (it rides the BuildReport, never the cartridge).
    pub debug: DebugInfo,
    /// Slice E10.2: static VDG auto-repairs (verbatim SSA reverts), build order.
    pub auto_repairs: Vec<opt::vdg::AutoRepair>,
    /// Slice E10.2: total auto-repairs in this build.
    pub auto_repairs_total: usize,
    /// Slice E10.2b: Tier-1 whole-module VDG counts from the build repair loop.
    pub auto_vdg_tier1_total: usize,
    pub auto_vdg_tier1_proved: usize,
    pub auto_vdg_refuted: usize,
}

// ============================================================================
// v23.13: DEBUG INFO — the editor's symbol + layout table
// ============================================================================
// The runtime already ships a NAMES trailer (host reflection labels) and a
// pool introspection ABI, but the *layouts* — which global lives at which
// bit offset, which entity field at which row bit — only ever existed in
// the Ctx. This section reflects the final Ctx into plain data the editor
// serializes as JSON. VT codes mirror the .libyte pool-field tags exactly
// (0 fixed, 1 int, 2 bool, 3 ang, 4 f32, 5 f64, 6 vec4u8, 7 vec4fixed) so
// there is ONE numbering to learn, not two.
#[derive(Debug, Clone)]
pub struct DebugField {
    pub name: String,
    pub vt: u8,        // VT code (see the table above)
    pub bits: u8,      // packed width (vec4fixed = 128)
    pub off_bits: u16, // dense offset (globals: within the 0x80 block)
    pub cold: bool,
    pub c_off_bits: u16,
    pub signed: bool,
    pub default: i32,  // raw value bits (fixed = Q24.8)
}

#[derive(Debug, Clone)]
pub struct DebugEntity {
    pub name: String,
    pub row_bytes: u16,
    pub cold_bytes: u16,
    pub max_live: u32,
    pub fields: Vec<DebugField>,
}

#[derive(Debug, Clone)]
pub struct DebugPool {
    pub name: String,
    pub cap: u32,
    pub fields: Vec<(String, u8)>, // (name, VT code) — rows are 32-bit cells
}

#[derive(Debug, Clone)]
pub struct DebugSprite {
    pub name: String,
    /// triangle soup: flat [x, y, rgba, tok, ...] — x/y are sprite-local
    /// i16 pixels, rgba is 0xRRGGBBAA, tok bit0 = additive
    pub verts: Vec<i32>,
}

#[derive(Debug, Clone)]
pub struct DebugFn {
    pub name: String,
    pub kind: u8,               // 0 init 1 update0 2 update-ent 3 draw0 4 draw-ent 5 helper 6 scene 7 table
    pub params: Vec<(String, u8)>, // (name, VT code) — Ent/Pool params use 255
    pub ret: u8,                // VT code, 255 = void
}

#[derive(Debug, Clone)]
pub struct DebugInfo {
    pub title: String,
    pub width: u32,
    pub height: u32,
    pub world_w: u32,
    pub world_h: u32,
    pub globals: Vec<DebugField>,
    pub entities: Vec<DebugEntity>,
    pub pools: Vec<DebugPool>,
    pub sprites: Vec<DebugSprite>,
    pub texts: Vec<(String, String)>,
    pub keys: Vec<String>,
    pub fns: Vec<DebugFn>,
}

/// VT -> the shared wire-tag numbering (mirrors libyte.rs pool fields).
pub fn vt_code(vt: &checker::VT) -> u8 {
    use checker::VT::*;
    match vt {
        Fixed => 0, Int => 1, Bool => 2, Ang => 3, F32 => 4, F64 => 5,
        Vec4U8 => 6, Vec4Fixed => 7,
        _ => 8, // Ent/Pool/Thread params — rare in editors, labeled generically
    }
}

fn debug_field(f: &checker::FieldInfo) -> DebugField {
    DebugField {
        name: f.name.clone(),
        vt: vt_code(&f.vt),
        bits: f.bits,
        off_bits: f.off_bits,
        cold: f.cold,
        c_off_bits: f.c_off_bits,
        signed: f.signed,
        default: f.default,
    }
}

fn debug_info(ctx: &checker::Ctx) -> DebugInfo {
    let atom = |id: u16| -> String {
        ctx.atom_names.get(id as usize).cloned().unwrap_or_default()
    };
    DebugInfo {
        title: ctx.game.title.clone(),
        width: ctx.game.width,
        height: ctx.game.height,
        world_w: ctx.game.world_w.unwrap_or(ctx.game.width),
        world_h: ctx.game.world_h.unwrap_or(ctx.game.height),
        globals: ctx.globals.iter().map(debug_field).collect(),
        entities: ctx.entities.iter().map(|e| DebugEntity {
            name: e.name.clone(),
            row_bytes: e.row_bytes,
            cold_bytes: e.cold_bytes,
            max_live: e.max_live,
            fields: e.fields.iter().map(debug_field).collect(),
        }).collect(),
        pools: ctx.pools.iter().map(|p| DebugPool {
            name: p.name.clone(),
            cap: p.cap,
            fields: p.fields.iter().map(|f| (f.name.clone(), vt_code(&f.vt))).collect(),
        }).collect(),
        sprites: ctx.sprites.iter().map(|s| DebugSprite {
            name: atom(s.atom),
            verts: s.verts.iter().flat_map(|v| [v.x as i32, v.y as i32, v.rgba as i32, v.tok as i32]).collect(),
        }).collect(),
        texts: ctx.texts.iter().map(|(a, t)| (atom(*a), t.clone())).collect(),
        keys: ctx.keys.iter().map(|a| atom(*a)).collect(),
        fns: ctx.fns.iter().map(|f| DebugFn {
            name: f.name.clone(),
            kind: match f.kind {
                checker::FnKind::Init => 0,
                checker::FnKind::Update0 => 1,
                checker::FnKind::FsmUpdate => 8,
                checker::FnKind::UpdateEnt => 2,
                checker::FnKind::Draw0 => 3,
                checker::FnKind::DrawEnt => 4,
                checker::FnKind::Helper => 5,
                checker::FnKind::Scene => 6,
                checker::FnKind::Table => 7,
            },
            params: f.params.iter().map(|(n, vt)| (n.clone(), vt_code(vt))).collect(),
            ret: f.ret.as_ref().map(|vt| vt_code(vt)).unwrap_or(255),
        }).collect(),
    }
}

/// Serialize DebugInfo as the JSON the editor embeds in its build report.
/// Hand-rolled (the crate deliberately has no serde): identifiers are
/// [A-Za-z0-9_] by construction; only TEXT STRINGS can carry specials, and
/// those go through `jstr`.
pub fn debug_info_json(d: &DebugInfo) -> String {
    let mut s = String::with_capacity(1024);
    let jstr = |v: &str| -> String {
        let mut out = String::with_capacity(v.len() + 2);
        out.push('"');
        for ch in v.chars() {
            match ch {
                '"' => out.push_str("\\\""),
                '\\' => out.push_str("\\\\"),
                '\n' => out.push_str("\\n"),
                '\r' => out.push_str("\\r"),
                '\t' => out.push_str("\\t"),
                c if (c as u32) < 0x20 => out.push_str(&format!("\\u{:04x}", c as u32)),
                c => out.push(c),
            }
        }
        out.push('"');
        out
    };
    let field = |f: &DebugField| -> String {
        format!("{{\"n\":{},\"vt\":{},\"b\":{},\"o\":{},\"c\":{},\"co\":{},\"s\":{},\"d\":{}}}",
            jstr(&f.name), f.vt, f.bits, f.off_bits, f.cold as u8, f.c_off_bits, f.signed as u8, f.default)
    };
    s.push_str(&format!("{{\"title\":{},\"w\":{},\"h\":{},\"ww\":{},\"wh\":{}", jstr(&d.title), d.width, d.height, d.world_w, d.world_h));
    s.push_str(",\"globals\":[");
    for (i, f) in d.globals.iter().enumerate() { if i > 0 { s.push(','); } s.push_str(&field(f)); }
    s.push_str("],\"entities\":[");
    for (i, e) in d.entities.iter().enumerate() {
        if i > 0 { s.push(','); }
        s.push_str(&format!("{{\"n\":{},\"rb\":{},\"cb\":{},\"ml\":{},\"f\":[", jstr(&e.name), e.row_bytes, e.cold_bytes, e.max_live));
        for (j, f) in e.fields.iter().enumerate() { if j > 0 { s.push(','); } s.push_str(&field(f)); }
        s.push_str("]}");
    }
    s.push_str("],\"pools\":[");
    for (i, p) in d.pools.iter().enumerate() {
        if i > 0 { s.push(','); }
        s.push_str(&format!("{{\"n\":{},\"cap\":{},\"f\":[", jstr(&p.name), p.cap));
        for (j, (n, vt)) in p.fields.iter().enumerate() {
            if j > 0 { s.push(','); }
            s.push_str(&format!("{{\"n\":{},\"vt\":{}}}", jstr(n), vt));
        }
        s.push_str("]}");
    }
    s.push_str("],\"sprites\":[");
    for (i, sp) in d.sprites.iter().enumerate() {
        if i > 0 { s.push(','); }
        s.push_str(&format!("{{\"n\":{},\"v\":[", jstr(&sp.name)));
        for (j, v) in sp.verts.iter().enumerate() { if j > 0 { s.push(','); } s.push_str(&v.to_string()); }
        s.push_str("]}");
    }
    s.push_str("],\"texts\":[");
    for (i, (n, t)) in d.texts.iter().enumerate() { if i > 0 { s.push(','); } s.push_str(&format!("[{},{}]", jstr(n), jstr(t))); }
    s.push_str("],\"keys\":[");
    for (i, k) in d.keys.iter().enumerate() { if i > 0 { s.push(','); } s.push_str(&jstr(k)); }
    s.push_str("],\"fns\":[");
    for (i, f) in d.fns.iter().enumerate() {
        if i > 0 { s.push(','); }
        s.push_str(&format!("{{\"n\":{},\"k\":{},\"p\":[", jstr(&f.name), f.kind));
        for (j, (n, vt)) in f.params.iter().enumerate() { if j > 0 { s.push(','); } s.push_str(&format!("[{},{}]", jstr(n), vt)); }
        s.push_str(&format!("],\"r\":{}}}", f.ret));
    }
    s.push_str("]}");
    s
}

/// AOT backend output, produced from the post-optimizer Code.
#[derive(Debug)]
pub struct AotArtifacts {
    pub header: String,
    pub source: String,
    /// LLVM backend: the .ll text (None for the C backend)
    pub ir: Option<String>,
    pub fns_compiled: usize,
    pub fns_skipped: usize,
    pub ops_lowered: usize,
}

/// v23.2 ERROR RECOVERY: the parser records every syntax error it can
/// recover from; this drains them as one rendered report. A non-empty list
/// means the AST is PARTIAL — the caller must stop before checking/codegen.
pub fn drain_parse_errors(p: &parser::Parser) -> Result<(), String> {
    if p.errors.is_empty() { return Ok(()); }
    let mut joined = String::new();
    for (i, e) in p.errors.iter().enumerate() {
        if i > 0 { joined.push_str("\n\n"); }
        joined.push_str(e);
    }
    joined.push_str(&format!("\n({} parse errors total — fix these before semantic checks run)", p.errors.len()));
    Err(joined)
}

/// The in-process build entry: one source string -> .libyte bytes.
pub fn compile_to_libyte(src: &str, zig_opt_path: Option<&str>, base_dir: Option<&str>) -> Result<(Vec<u8>, BuildReport), String> {
    let source = include::Source {
        text: src.to_string(),
        files: vec![include::FileSrc { path: String::new(), text: src.to_string() }],
        line_map: Vec::new(),
        input_actions: None,
        baked: Vec::new(),
            prebuilt_ssa: None,
            lua_imports: Vec::new(),
    };
    compile_source(&source, zig_opt_path, base_dir, None, None)
}

// v24 PLANE SPLIT: the --embed-asset bytes for the NEXT compile_source call.
// A set-then-drain channel scoped to the `build` verb ONLY (the CLI parses
// --embed-asset, sets this, compiles, and compile_source takes the bytes
// the moment the checker returns and Ctx exists). Single-threaded CLI, set
// exactly once per process — no other verb ever sets it, so every other
// call site compiles exactly as before. (The alternative — a 12-site
// signature change — is churn with no contract value.)
pub(crate) static EMBED_ASSET: std::sync::Mutex<Vec<u8>> = std::sync::Mutex::new(Vec::new());
pub fn set_embed_asset(bytes: Vec<u8>) {
    *EMBED_ASSET.lock().unwrap() = bytes;
}

/// v17: the real entry — a (possibly multi-file) Source. Single-file callers
/// wrap a string through compile_to_libyte above.
/// The optimizer pipeline, SHARED by `build`, `aot` and `aot-llvm`.
///
/// v23.5 ABI v2 fix: the AOT verbs previously ran tier purity ONLY — while
/// `lilac build` ran the full optimizer. For `optimize: true` games the SoA
/// repack (and friends) REORDER the schema and remap typed-field indices,
/// so the packed cartridge the interpreter executes disagreed with the
/// in-memory stream the C/IR emitters baked — the AOT wrote the right
/// values into the WRONG fields (the fixture differential caught it).
/// Running the identical passes here makes the AOT view the same stream
/// the packer ships. Deterministic passes: same source in, same stream out.
pub fn run_opt_passes(
    ctx: &mut checker::Ctx,
    zig_opt_path: Option<&str>,
) -> Result<(opt::OptReport, Vec<Vec<u8>>, Vec<Vec<u16>>), String> {
    let mut report = opt::OptReport::default();
    let mut fsm_tables: Vec<Vec<u8>> = Vec::new();

    // ---- SUBSYSTEM 0: TIER PURITY FIXPOINT ----
    // Runs unconditionally so the report is always available and every game
    // exercises the pass. The report is stashed on Ctx so each subsequent
    // opt pass can consult it via `ctx.tier_purity_ctx`.
    {
        let tp = opt::tier::compute_tier_purity(ctx);
        ctx.tier_purity_ctx = Some(tp.clone());
        report.tier_purity = Some(tp);
    }

    if ctx.game.optimize {
        // [1a] minimum bit-width synthesis over every assignment site
        let r = opt::ranges::narrow(ctx);
        report.narrowed = r.narrowed;

        // [1b] access-density SoA reorder + zero-hole repack + comptime manifest
        let r = opt::soa::synthesize(ctx, zig_opt_path);
        report.row_bytes_saved = r.row_bytes_saved;
        report.hot_segments = r.hot_segments;

        // [3] physics: Chebyshev guards + Galois 32-lane collision masks
        let r = opt::physics::rewrite(ctx);
        report.physics = r.rewrites;

        // [6] superoptimization: conditional assignment diamonds and
        // cond-moves -> single branchless SEL data edges
        report.sel_moves = opt::select::rewrite(ctx);

        // [7] static arena & lifetime synthesis
        {
            let a = opt::arena::synthesize(ctx)?;
            report.arena = a.rows.iter().map(|r| {
                (r.entity.clone(), r.proven, r.capacity, r.dynamic)
            }).collect();
            report.arena_bytes = a.entity_region_bytes;
        }

        // [8] graph-theory schedule proof
        let s = opt::arena::schedule_proof(ctx);
        report.schedule = Some((s.systems, s.raw_edges, s.war_pairs));
    }

    if !ctx.fsms.is_empty() {
        // [5] AI: bake bit-plane transition tables + expand fsm_step
        let r = opt::fsm::expand(ctx);
        report.fsms = r.report;
        fsm_tables = r.tables;
    }

    // [10] compile-proven parallel systems
    let mut par_plan: Vec<Vec<u16>> = Vec::new();
    if ctx.game.optimize {
        let plan = opt::arena::parallel_groups(ctx);
        let members: usize = plan.groups.iter().map(|g| g.len()).sum();
        if !plan.groups.is_empty() {
            report.parallel = Some((members, plan.groups.len()));
            par_plan = plan.groups.iter()
                .map(|g| g.iter().map(|&fi| fi as u16).collect())
                .collect();
        }
    }

    Ok((report, fsm_tables, par_plan))
}

/// v23.10 whole-game AOT: FNV-1a 64 over the packed cart bytes. The runner
/// computes the same hash over the file it loaded and refuses a mismatch —
/// a compiled fn table is only valid for the exact image it was emitted
/// from (fn indices, pool layout, and typed-field ids are all image-
/// relative). Mirrored in runner.zig; both sides must stay in lockstep.
pub fn fnv1a64(bytes: &[u8]) -> u64 {
    let mut h: u64 = 0xcbf2_9ce4_8422_2325;
    for &b in bytes {
        h ^= b as u64;
        h = h.wrapping_mul(0x0000_0100_0000_01b3);
    }
    h
}

/// Lightweight front validation used by the TS fallback: parse + check the
/// emitted LILA without codegen, so a legacy-subset program whose lowered
/// LILA fails the checker can still fall through to the general TS lowering.
pub fn validate_lila_text(src: &str) -> Result<(), String> {
    let (toks, atom_names) = lexer::Lexer::new(src).tokenize()?;
    let mut p = parser::Parser::new(toks, atom_names);
    let mut prog = p.parse_program()?;
    drain_parse_errors(&p)?;
    let atom_names = std::mem::take(&mut p.atom_names);
    let _ = scope::expand(&mut prog)?;
    let _ = synth::expand(&mut prog, &atom_names, ".")?;
    let _ = states::expand(&mut prog)?;
    let _ = gameplay::expand(&mut prog)?;
    let fitted: std::collections::HashMap<u16, opt::audio::FittedSfx> = std::collections::HashMap::new();
    let _ = checker::check(&prog, atom_names, &fitted)?;
    Ok(())
}

pub fn compile_source(source: &include::Source, zig_opt_path: Option<&str>, base_dir: Option<&str>, bridges: Option<&str>, aot: Option<(&str, &str)>) -> Result<(Vec<u8>, BuildReport), String> {
    let src: &str = &source.text;
    let (toks, atom_names) = lexer::Lexer::new(src).tokenize()?;
    let mut p = parser::Parser::new(toks, atom_names);
    let mut prog = p.parse_program()?;
    drain_parse_errors(&p)?; // v23.2: report EVERY syntax error, not the first
    let atom_names = std::mem::take(&mut p.atom_names);
    prog.input_actions = source.input_actions.clone();
    prog.baked.extend(source.baked.iter().cloned());

    // ---- v53 NAMESPACES + VISIBILITY (the scope layer) — FIRST, before
    // every synthesis pass: resolve every reference through the namespace
    // tree, qualify the namespaced declaration names, enforce privacy, and
    // strip. Everything downstream (synth, states, gameplay, the checker,
    // codegen, the AOT backends) sees a namespace-free Program whose names
    // are already final — zero downstream changes, zero wire bytes. The
    // marks survive for the checker's typed privacy rules.
    let scope_rows: Vec<(String, String)> = scope::expand(&mut prog)?;

    // ---- v10 LANGUAGE SYNTHESIS (before checking) — prefabs + particles
    // + v20 mixins lower to plain entities/fns; the rest of the pipeline
    // never knows. v20: UNCONDITIONAL — the old condition skipped expand
    // for prefab-only/no-particles games, leaving `from` unresolved.
    let synth_rows: Vec<(String, String)> = synth::expand(&mut prog, &atom_names, base_dir.unwrap_or("."))?;

    // ---- v20 COROUTINE STATES: lower state/wait/-> into switch + fields
    // (pure sugar — the checker, codegen and runtime never see them)
    let state_rows = states::expand(&mut prog)?;
    let mut synth_rows = synth_rows;
    synth_rows.extend(state_rows);
    synth_rows.extend(scope_rows);

    // ---- v21 GAMEPLAY FUNDAMENTALS: timers (every), collide, body physics
    // and levels — all lowered to plain AST before the checker (the v10
    // synth doctrine: the runtime never knows they existed).
    let gp_rows = gameplay::expand(&mut prog)?;
    synth_rows.extend(gp_rows);

    // Slice 2a: the generated input poll runs before the game's own init and
    // update (function index order = run order in the VM). Move the hidden
    // entry points to the front, init first, update second.
    // Slice 6a: the generated FSM entry points run after the input poll and
    // before the game's own init/update. One ordering rule covers both:
    // input init -> fsm init -> input update -> fsm update -> game code.
    {
        let has_generated = prog.fns.iter().any(|f| {
            matches!(f.name.as_str(), "__input_map_init" | "__input_map_update" | "__fsm_init" | "__fsm_update" | "__anim_init" | "__anim_update" | "__nav_init" | "__skel_init" | "__gltf_init" | "__terrain_init" | "__tilemap_init") || f.name.starts_with("__wav_init")
        });
        if has_generated {
            let mut generated: Vec<crate::ast::FnDecl> = Vec::new();
            let mut rest: Vec<crate::ast::FnDecl> = Vec::new();
            for f in prog.fns.drain(..) {
                if matches!(f.name.as_str(), "__input_map_init" | "__input_map_update" | "__fsm_init" | "__fsm_update" | "__anim_init" | "__anim_update" | "__nav_init" | "__skel_init" | "__gltf_init" | "__terrain_init" | "__tilemap_init") || f.name.starts_with("__wav_init") {
                    generated.push(f);
                } else {
                    rest.push(f);
                }
            }
            generated.sort_by_key(|f| match f.name.as_str() {
                "__input_map_init" => 0,
                "__fsm_init" => 1,
                "__anim_init" => 2,
                "__input_map_update" => 3,
                "__fsm_update" => 4,
                "__anim_update" => 5,
                "__nav_init" => 6,
                "__skel_init" => 2,
                "__gltf_init" => 2,
                "__terrain_init" => 2,
                "__tilemap_init" => 2,
                n if n.starts_with("__wav_init") => 2,
                _ => 7,
            });
            generated.extend(rest);
            prog.fns = generated;
        }
    }

    // ---- SUBSYSTEM 4 (audio): fit every `sfx #x { from: "y.wav" }` NOW, at
    // build time. The .wav is a dev asset: it never ships, and the runtime
    // only ever sees the fitted O(1) synthesis parameters in the bytecode.
    let mut fitted_audio: std::collections::HashMap<u16, opt::audio::FittedSfx> =
        std::collections::HashMap::new();
    let mut audio_rows: Vec<(String, String, f32)> = Vec::new();
    for sd in &prog.sfx {
        if let Some(path) = &sd.from {
            let name = atom_names.get(sd.atom as usize)
                .map(|s| s.as_str()).unwrap_or("sfx").to_string();
            // asset paths are relative to the SOURCE file (then CWD)
            let resolved: String = {
                let cand = match base_dir {
                    Some(d) if !d.is_empty() => format!("{}/{}", d, path),
                    _ => path.clone(),
                };
                if std::path::Path::new(&cand).exists() { cand } else { path.clone() }
            };
            let bytes = std::fs::read(&resolved)
                .map_err(|e| format!("sfx #{}: cannot read '{}': {}", name, resolved, e))?;
            let wav_key = cache::wavfit_key(&bytes);
            let payload = cache::get_or_compute_validated(
                "wavfit",
                &wav_key,
                |p| opt::audio::decode_fit_outcome(p).is_some(),
                || {
                    let pcm = opt::audio::parse_wav(&bytes)?;
                    match opt::audio::fit_any(&name, &pcm)? {
                        opt::audio::FitOutcome::Silent(_) => Err(format!("{}: wav is (near) silent", name)),
                        opt::audio::FitOutcome::Fitted(f) => Ok(opt::audio::encode_fit_outcome(&opt::audio::FitOutcome::Fitted(f))),
                    }
                },
            ).map_err(|e| format!("sfx #{} ({}): {}", name, resolved, e))?;
            let fit = match opt::audio::decode_fit_outcome(&payload)
                .ok_or_else(|| format!("sfx #{} ({}): bad cached wavfit payload", name, resolved))?
            {
                opt::audio::FitOutcome::Fitted(f) => f,
                opt::audio::FitOutcome::Silent(_) => {
                    return Err(format!("sfx #{} ({}): {}: wav is (near) silent", name, resolved, name));
                }
            };
            if fit.residual > 0.6 {
                eprintln!("warning: sfx #{}: fit residual {:.1}% is high — the baked f(t) will be a loose approximation of '{}'",
                    name, fit.residual * 100.0, resolved);
            }
            audio_rows.push((name, fit.equation.clone(), fit.residual));
            fitted_audio.insert(sd.atom, fit);
        }
    }

    // ---- v90 AUTO RENDER: a cart with drawq rows but no `render` block gets
    // the declaration its own draw calls imply (checker::infer_render_decl).
    // Run AFTER every synthesis pass (so synthesized draws are included) and
    // BEFORE the checker, which is where the slot table and the wire trailer
    // are derived — the cart then builds and renders with zero boilerplate.
    // The ONE place that prints the notice and the glow warning (checker::
    // announce_auto_render) also derives the block; the checker's own
    // fallback stays silent, so the two messages cannot print twice.
    if prog.renders.is_empty() {
        if let Some(rd) = checker::announce_auto_render(&prog, &atom_names) {
            prog.renders.push(rd);
        }
    }

    // ---- SLICE 3: whole-program optimization over VERIFIED LILA-SSA ----
    // Lower the post-synthesis AST to SSA, verify it, and run the unified
    // opt::ssa_ctx passes (DFE, cross-block constant folding, strict FMA,
    // Mosaic primitive inventory).  The reachable function set is applied to
    // the AST before the checker, so `.lila`/host-TS legacy codegen and the
    // general-TS SSA codegen all get the same dead-function/shim pruning.
    // Legacy-syntax carts that the SSA lowerer does not cover yet keep the
    // pre-slice pipeline byte-for-byte: no optimization runs without the
    // LILA-SSA verifier before lowering (the state-gate goldens for those
    // carts pin that bytecode layout, including the loaded FN table).
    let want_ssa = prog.globals.iter().any(|g| g.name == "__ssa_fp")
        && prog.garrs.iter().any(|a| a.name == "__ssa_regs");
    let ssa_flags = opt::ssa_ctx::Flags::from_env();
    let mut ssa_module: Option<lila_ssa::Module> = None;
    let mut ssa_ctx_report: Option<opt::ssa_ctx::Report> = None;
    let mut ast_ctx_report: Option<opt::ssa_ctx::AstReport> = None;
    let mut equiv_report: Option<opt::equiv::OracleReport> = None;
    let mut auto_repairs: Vec<opt::vdg::AutoRepair> = Vec::new();
    let mut auto_vdg_tier1_total = 0usize;
    let mut auto_vdg_tier1_proved = 0usize;
    let mut auto_vdg_refuted = 0usize;
    let mut pre_opt_module: Option<lila_ssa::Module> = None;
    if let Some(module) = source.prebuilt_ssa.clone() {
        // Slice 15a: Lua front end supplies a verified module directly; the
        // synthetic source only carries globals/fns/texts into the checker
        // and codegen. No AST SSA lowering or DFE may touch it.
        lila_ssa::verify(&module).map_err(|ds| {
            ds.iter().map(|d| d.render()).collect::<Vec<_>>().join("\n")
        })?;
        ssa_module = Some(module);
    } else {
    match lila_ssa::lower_program(&prog, &atom_names) {
        Ok(mut module) => {
            if !source.lua_imports.is_empty() {
                crate::front::lua_link::apply_lua_imports(&mut module, &source.lua_imports)?;
            }
            lila_ssa::verify(&module).map_err(|ds| {
                ds.iter().map(|d| d.render()).collect::<Vec<_>>().join("\n")
            })?;
            let meta = opt::ssa_ctx::Meta {
                root_fn_indices: opt::ssa_ctx::roots_from_prog(&prog),
                render_kinds: opt::ssa_ctx::render_kinds_from_prog(&prog),
            };
            // Slice E2/E3: keep the verbatim lowering for the in-process
            // equivalence oracle (original vs optimised, plus auto-repair).
            pre_opt_module = Some(module.clone());
            let r = opt::ssa_ctx::optimize(&mut module, &meta, ssa_flags)?;
            lila_ssa::verify(&module).map_err(|ds| {
                ds.iter().map(|d| d.render()).collect::<Vec<_>>().join("\n")
            })?;
            if ssa_flags.dfe && r.keep_fn_indices.len() != prog.fns.len() {
                let keep: std::collections::HashSet<usize> =
                    r.keep_fn_indices.iter().copied().collect();
                let old = std::mem::take(&mut prog.fns);
                prog.fns = old
                    .into_iter()
                    .enumerate()
                    .filter(|(i, _)| keep.contains(i))
                    .map(|(_, f)| f)
                    .collect();
            }
            if !want_ssa {
                // Legacy codegen consumes the AST: mirror folding/FMA there.
                ast_ctx_report = Some(opt::ssa_ctx::optimize_ast(
                    &mut prog,
                    None,
                    opt::ssa_ctx::Flags { dfe: false, ..ssa_flags },
                ));
            }
            ssa_ctx_report = Some(r);
            ssa_module = Some(module);
        }
        Err(e) => {
            if want_ssa {
                return Err(e);
            }
            // Unsupported legacy syntax: no verified SSA module exists, so no
            // whole-program pass runs. The legacy codegen path is unchanged.
            let _ = e;
        }
    }
    }

    let mut ctx = checker::check(&prog, atom_names.clone(), &fitted_audio)?;

    // v24 PLANE SPLIT: drain the build verb's --embed-asset bytes into the
    // post-check Ctx (empty for every other call site — see EMBED_ASSET).
    ctx.assets = std::mem::take(&mut *EMBED_ASSET.lock().unwrap());

    // ---- OPT PASSES (shared with the aot/aot-llvm verbs — see run_opt_passes) ----
    let (mut report, fsm_tables, par_plan) = run_opt_passes(&mut ctx, zig_opt_path)?;

    // Slice E10.2: static VDG Tier-1 auto-repair loop. The left module is the
    // verbatim E2 pre-optimisation lowering; each pass reverts only the
    // function owned by the current REFUTED root and re-verifies from scratch.
    // A hard cap of 3 passes fails the build loudly with surviving witnesses.
    // Slice E10.2c: the static VDG loop runs on EVERY build by default. Keep
    // `LILA_E10_2_BUILD_REPAIR=0` (also `false`/`no`/`off`, case-insensitive)
    // as the opt-out for a build that must bypass the loop. The pair verifier
    // (`lilac vdg --repair`) is always available separately.
    let build_vdg_repair = !std::env::var("LILA_E10_2_BUILD_REPAIR")
        .map(|v| matches!(v.trim().to_ascii_lowercase().as_str(), "0" | "false" | "no" | "off"))
        .unwrap_or(false);
    if build_vdg_repair {
        if let (Some(pre), Some(post)) = (pre_opt_module.as_ref(), ssa_module.as_mut()) {
            match opt::vdg::auto_repair_modules(pre, post, opt::vdg::MAX_AUTO_REPAIR_PASSES) {
                Ok(out) => {
                    auto_vdg_tier1_total = out.report.int_pairs_total;
                    auto_vdg_tier1_proved = out.report.int_pairs_proved;
                    auto_vdg_refuted = out.report.int_pairs_refuted;
                    auto_repairs = out.repairs;
                }
                Err(e) => { return Err(e); }
            }
            lila_ssa::verify(post).map_err(|ds| {
                ds.iter().map(|d| d.render()).collect::<Vec<_>>().join("\n")
            })?;
        }
    }

    // Slice E3: run the equivalence oracle after the range-width pass so the
    // synthesized widths and SSA integer rewrite records are available. Auto-
    // repair restores pre-optimisation functions before codegen.
    if let (Some(pre), Some(post)) = (pre_opt_module.as_ref(), ssa_module.as_mut()) {
        let widths = opt::equiv::WidthInfo::from_ctx(&ctx, &report.narrowed);
        let rewrites = ssa_ctx_report.as_ref()
            .map(|r| r.int_rewrites.clone()).unwrap_or_default();
        equiv_report = Some(opt::equiv::check_and_repair(pre, post, &widths, &rewrites));
        lila_ssa::verify(post).map_err(|ds| {
            ds.iter().map(|d| d.render()).collect::<Vec<_>>().join("\n")
        })?;
    }

    // ---- v23 BRIDGE EMITTER (--emit-bridges): pointer-overlay layouts ----
    // Derived from the FINAL post-SoA Ctx — the same field order and bit
    // offsets the .libyte schema carries — so the host's LilaInterop.h /
    // LilaInterop.cs can never disagree with the cartridge (a stale pair
    // fails the host's static asserts AND lila_overlay_install's hash).
    let interop = match bridges {
        Some(dir) => Some(forge::interop::emit(&ctx, dir)?),
        None => None,
    };

    report.audio = audio_rows;
    report.synth = synth_rows;
    report.ssa_ctx = ssa_ctx_report;
    report.ast_ctx = ast_ctx_report;
    report.equiv = equiv_report;

    // Slice E10.3c: plan Q32.32 storage widths once, before the SSA module is
    // moved into codegen, ONLY when v21 emission is enabled. Unproven ranges
    // stay at full 64-bit width; legacy carts with no verified SSA module
    // carry no entries. An ordinary build with the switch off does no planner
    // work and emits the exact legacy wire.
    let storage_widths: Vec<(u16, u8)> = if libyte::wire_v21_enabled() {
        ssa_module.as_ref().map(|m| {
            let plan = opt::q32_storage::plan_module(m);
            plan.slots.iter()
                .map(|s| (s.tf as u16, libyte::encode_storage_width(s.width)))
                .collect()
        }).unwrap_or_default()
    } else {
        Vec::new()
    };

    // Slice 3: general TS lowering emits the hidden `__ssa_fp` /
    // `__ssa_regs` pair and is compiled straight from the VERIFIED,
    // OPTIMIZED LILA-SSA Module; legacy carts (no marker) use the legacy
    // codegen on the AST that received the mirrored whole-program passes.
    let use_ssa = want_ssa && ctx.arrays.iter().any(|a| a.name == "__ssa_regs");
    let mut code = if use_ssa {
        let module = ssa_module.take()
            .ok_or_else(|| "internal: SSA module missing after optimization".to_string())?;
        if module.functions.len() != ctx.fns.len() {
            return Err(format!(
                "ssa-ctx: module/ctx function count drift ({} vs {} after DFE)",
                module.functions.len(), ctx.fns.len()
            ));
        }
        codegen::gen_ssa(&ctx, &module)?
    } else {
        codegen::gen(&ctx)?
    };

    // ---- v93 slice 6: AUTO-FMA (opt-in per build) ----
    // Off by default: with LILA_AUTO_FMA unset this block does not run and
    // the bytes are exactly the bytes this tree emitted before the slice.
    if opt::fma::enabled() {
        let r = opt::fma::rewrite(&mut code);
        report.auto_fma = Some((r.fused, r.skipped));
    }

    // v23.10: pack FIRST — the AOT artifacts stamp the packed cart's FNV-1a
    // hash so a runner can refuse to execute a linked-in AOT table against
    // any other image (whole-game builds are pinned to their exact bytes).
    let res = libyte::emit(&ctx, &code, &fsm_tables, &par_plan, &storage_widths);
    let cart_hash = fnv1a64(&res.bytes);

    // ---- v23.5 AOT EMIT (same Code that was packed above — zero drift) ----
    let aot_out = match aot {
        Some(("c", _)) => {
            let tp = ctx.tier_purity_ctx.clone()
                .ok_or_else(|| "internal: tier purity missing after opt passes".to_string())?;
            let o = opt::cbackend::emit(&ctx, &code, &tp, cart_hash);
            Some(AotArtifacts {
                header: o.header, source: o.source, ir: None,
                fns_compiled: o.fns_compiled, fns_skipped: o.fns_skipped,
                ops_lowered: o.ops_lowered,
            })
        }
        Some(("llvm", _)) => {
            let tp = ctx.tier_purity_ctx.clone()
                .ok_or_else(|| "internal: tier purity missing after opt passes".to_string())?;
            let o = opt::llvm_backend::emit(&ctx, &code, &tp, cart_hash);
            Some(AotArtifacts {
                header: String::new(), source: String::new(),
                ir: Some(o.ir),
                fns_compiled: o.fns_compiled, fns_skipped: o.fns_skipped,
                ops_lowered: 0,
            })
        }
        Some((b, _)) => return Err(format!("unknown AOT backend '{}'", b)),
        None => None,
    };

    let n = res.bytes.len();
    let out_bytes = res.bytes.clone();
    let fn_table: Vec<(String, u8)> =
        ctx.fns.iter().map(|f| (f.name.clone(), f.params.len() as u8)).collect();
    // v23.7: the __ret128 vec4fixed return channel (id + per-fn slots)
    let ret128: Option<(u16, Vec<Option<u16>>)> = {
        let arr = ctx.arrays.iter().position(|a| a.name == "__ret128")
            .map(|i| i as u16);
        match arr {
            Some(arr) => Some((arr, ctx.ret128_slot.clone())),
            None => None,
        }
    };
    Ok((out_bytes, BuildReport {
        source_bytes: src.len(),
        libyte_bytes: n,
        libyte: res.bytes.clone(),
        code_uncompressed: res.code_uncompressed,
        code_huffman: res.code_packed,
        opt: {
            let mut r = report;
            if res.text_uncompressed > 0 {
                r.text_pack = Some((res.text_uncompressed, res.text_packed));
            }
            r
        },
        version: libyte::emitted_version(&ctx, &fsm_tables, !par_plan.is_empty(), Some(&code)),
        fn_table,
        ret128,
        interop,
        aot: aot_out,
        auto_repairs_total: auto_repairs.len(),
        auto_repairs,
        auto_vdg_tier1_total,
        auto_vdg_tier1_proved,
        auto_vdg_refuted,
        // v23.13: from the FINAL ctx — after every pass that can rewrite
        // field offsets (opt::soa). Same moment the .libyte schema is
        // written, so the two can never disagree.
        debug: debug_info(&ctx),
    }))
}

pub fn print_build_report(report: &BuildReport) {
    for r in &report.auto_repairs {
        println!("[auto-healed] reverted '{}' to verbatim SSA after {} witness at {}", r.name, r.tier, r.root);
    }
    println!("  auto_repairs_total={}", report.auto_repairs_total);
    println!(
        "  auto_vdg_tier1_proved={} auto_vdg_tier1_total={} auto_vdg_refuted={}",
        report.auto_vdg_tier1_proved, report.auto_vdg_tier1_total, report.auto_vdg_refuted
    );
    let ratio = if report.code_uncompressed > 0 {
        100.0 - (report.code_huffman as f64 / report.code_uncompressed as f64 * 100.0)
    } else { 0.0 };
    println!("  code: {} B raw -> {} B huffman ({:.1}% smaller)",
        report.code_uncompressed, report.code_huffman, ratio);
    // v93 slice 6: the Auto-FMA pass report — the fused/skipped counts are a
    // build fact, so they print with every build (off by default).
    match report.opt.auto_fma {
        Some((fused, skipped)) => println!(
            "  auto-fma: ON (opcode 0xE6) fused {} site(s), skipped {} site(s)", fused, skipped),
        None => println!("  auto-fma: off (opcode 0xE6 available, pass did not run)"),
    }
    report.opt.print();
    if let Some(b) = &report.interop {
        println!("  bridges: LilaInterop.h + LilaInterop.cs ({} types, {} lanes, layout 0x{:08X})",
            b.types, b.lanes, b.hash);
    }
    if let Ok(b) = disasm::budget(&report.libyte) {
        print!("{}", b);
    }
}

// ============================================================================
// v23.11 STAGE 2: the BROWSER COMPILER ABI (wasm32-unknown-unknown)
// ============================================================================
//
// The editor (web/editor.html) instantiates this cdylib alongside the engine
// wasm and compiles carts ENTIRELY client-side — zero install, zero server.
// The ABI is deliberately tiny and C-shaped:
//
//   lilac_web_src_ptr() / lilac_web_src_cap()    1 MiB staging buffer
//   lilac_web_compile(ptr, len) -> i32           0 = ok, -1 = bad UTF-8,
//                                                 -2 = compile error
//   lilac_web_cart_ptr() / lilac_web_cart_len()  the .libyte (valid until
//                                                 the NEXT compile call)
//   lilac_web_err_ptr() / lilac_web_err_len()    rendered error text
//   lilac_web_report() -> *const u8              NUL-terminated JSON for
//                                                 the editor status bar
//
// PANIC POLICY: the boundary does not catch_unwind (wasm32-unknown-unknown
// builds abort on panic). The compile path is covered by the inline test
// suites AND the parser truncation fuzz (main.rs parser_truncation_tests:
// every byte offset of a real program + a stride sweep over the demo
// corpus — the EOF-overrun panic class that class of test exists for);
// if a trap ever fires anyway, the editor re-instantiates the compiler
// module (milliseconds) and surfaces the trap as a build failure.
// Single-threaded by design: wasm32 without threads.
#[cfg(target_arch = "wasm32")]
pub mod web {
    use super::*;

    const SRC_CAP: usize = 1 << 20; // 1 MiB of source — the CLI limit is similar

    static mut SRC: [u8; SRC_CAP] = [0; SRC_CAP];
    thread_local! {
        static CART: std::cell::RefCell<Vec<u8>> = std::cell::RefCell::new(Vec::new());
        static ERR: std::cell::RefCell<Vec<u8>> = std::cell::RefCell::new(Vec::new());
        static REPORT: std::cell::RefCell<String> = std::cell::RefCell::new(String::new());
    }

    fn set_err(msg: &str) {
        ERR.with(|e| *e.borrow_mut() = msg.as_bytes().to_vec());
    }

    /// Address of the 1 MiB source staging buffer (JS writes UTF-8 here).
    #[no_mangle]
    pub extern "C" fn lilac_web_src_ptr() -> *mut u8 {
        #[allow(static_mut_refs)]
        unsafe { SRC.as_mut_ptr() }
    }

    /// Size of the staging buffer.
    #[no_mangle]
    pub extern "C" fn lilac_web_src_cap() -> usize {
        SRC_CAP
    }

    /// Compile the source at [ptr, ptr+len). Returns 0 on success (fetch the
    /// cart via lilac_web_cart_ptr/len), -1 on bad UTF-8, -2 on a compile
    /// error (fetch the rendered text via lilac_web_err_ptr/len).
    #[no_mangle]
    pub extern "C" fn lilac_web_compile(ptr: *const u8, len: usize) -> i32 {
        if len > SRC_CAP {
            set_err(&format!("source is {} bytes — the browser staging buffer caps at {} bytes", len, SRC_CAP));
            return -2;
        }
        let slice = unsafe { std::slice::from_raw_parts(ptr, len) };
        let text = match std::str::from_utf8(slice) {
            Ok(t) => t,
            Err(_) => { set_err("source is not valid UTF-8"); return -1; }
        };
        // Rendered errors: diag::render adds the offending line + caret —
        // exactly what an editor wants to show.
        match compile_to_libyte(text, None, None) {
            Ok((cart, report)) => {
                CART.with(|c| *c.borrow_mut() = cart);
                let tier0 = report.opt.tier_purity.as_ref()
                    .map(|t| t.tier0_count).unwrap_or(0);
                let tier1 = report.opt.tier_purity.as_ref()
                    .map(|t| t.tier1_count).unwrap_or(0);
                let esc = |s: &str| -> String {
                    let mut o = String::new();
                    for c in s.chars() {
                        match c {
                            '"' => o.push_str("\\\""),
                            '\\' => o.push_str("\\\\"),
                            '\n' => o.push_str("\\n"),
                            '\r' => o.push_str("\\r"),
                            '\t' => o.push_str("\\t"),
                            c if (c as u32) < 0x20 => o.push_str(&format!("\\u{:04x}", c as u32)),
                            c => o.push(c),
                        }
                    }
                    o
                };
                let repairs_json: Vec<String> = report.auto_repairs.iter().map(|r| {
                    format!("{{\"name\":\"{}\",\"root\":\"{}\",\"tier\":\"{}\",\"reason\":\"{}\",\"pass\":{}}}",
                        esc(&r.name), esc(&r.root), esc(&r.tier), esc(&r.reason), r.pass)
                }).collect();
                let json = format!(
                    "{{\"libyte_bytes\":{},\"code_raw\":{},\"code_huffman\":{},\"fns\":{},\"tier0\":{},\"tier1\":{},\"version\":{},\"debug\":{},\"auto_repairs\":[{}],\"auto_repairs_total\":{}}}",
                    report.libyte_bytes, report.code_uncompressed, report.code_huffman,
                    report.fn_table.len(), tier0, tier1, report.version,
                    debug_info_json(&report.debug), repairs_json.join(","), report.auto_repairs_total,
                );
                REPORT.with(|r| *r.borrow_mut() = json);
                0
            }
            Err(e) => {
                let rendered = diag::render(text, &e);
                set_err(&rendered);
                -2
            }
        }
    }

    /// The compiled .libyte — valid until the next lilac_web_compile.
    #[no_mangle]
    pub extern "C" fn lilac_web_cart_ptr() -> *const u8 {
        CART.with(|c| c.borrow().as_ptr())
    }

    #[no_mangle]
    pub extern "C" fn lilac_web_cart_len() -> usize {
        CART.with(|c| c.borrow().len())
    }

    /// The rendered error text (empty after a successful compile).
    #[no_mangle]
    pub extern "C" fn lilac_web_err_ptr() -> *const u8 {
        ERR.with(|e| e.borrow().as_ptr())
    }

    #[no_mangle]
    pub extern "C" fn lilac_web_err_len() -> usize {
        ERR.with(|e| e.borrow().len())
    }

    /// NUL-terminated JSON status for the editor's build bar.
    #[no_mangle]
    pub extern "C" fn lilac_web_report() -> *const u8 {
        REPORT.with(|r| {
            let mut s = r.borrow_mut();
            if !s.ends_with('\0') {
                s.push('\0');
            }
            // SAFETY: the string outlives the call (thread_local), and the
            // NUL guarantees JS can decode without the length.
            s.as_ptr()
        })
    }

    /// v91: inject one mesh file's bytes into the compile-time VFS. The
    /// browser fetches `mesh X from "name.obj"`'s target itself (same-dir
    /// fetch), calls this with the raw bytes, THEN calls
    /// lilac_web_compile. Keyed by the declared path AS WRITTEN. A compile
    /// drains nothing: the VFS persists across compiles (the editor keeps
    /// the same asset set), and `lilac_web_mesh_clear` empties it.
    #[no_mangle]
    pub extern "C" fn lilac_web_mesh_set(name_ptr: *const u8, name_len: usize, data_ptr: *const u8, data_len: usize) {
        let name = unsafe { std::slice::from_raw_parts(name_ptr, name_len) };
        let data = unsafe { std::slice::from_raw_parts(data_ptr, data_len) };
        if let Ok(n) = std::str::from_utf8(name) {
            let mut vfs = synth::MESH_VFS.lock().unwrap();
            vfs.retain(|(k, _)| k != n);
            vfs.push((n.to_string(), data.to_vec()));
        }
    }

    /// v91: empty the mesh VFS (a new cart load's asset set).
    #[no_mangle]
    pub extern "C" fn lilac_web_mesh_clear() {
        synth::MESH_VFS.lock().unwrap().clear();
    }
}

#[cfg(test)]
mod presentation_helper_tests {
    use super::*;

    const BASE: &str = r#"
game { title: "T"  width: 64  height: 64 }
key { #fire }
sprite #dot (2) { poly [ -1,-1, 1,-1, 1,1, -1,1 ] fill: 0xFFFFFF }
text { #lbl: "X" }
"#;

    #[test]
    fn presentation_helper_positive() {
        // draw_char is a Helper containing draw_text, called ONLY from
        // draw() (via another presentation helper) — must compile.
        let src = format!(r#"{BASE}
fn draw_char(x: fixed, y: fixed) {{
  draw_text(#lbl, x, y, 0xFFFFFFFF);
}}
fn draw_ui() {{
  call draw_char(4.0, 4.0);
}}
fn draw() {{
  call draw_ui();
}}
"#);
        let r = compile_to_libyte(&src, None, None);
        assert!(r.is_ok(), "presentation helper rejected: {:?}", r.err());
    }

    #[test]
    fn presentation_helper_rejects_update_caller() {
        // SAME helper, but update() also calls it — drawing mid-update
        // would be stream-reset away, so this MUST be a compile error.
        let src = format!(r#"{BASE}
fn draw_char(x: fixed, y: fixed) {{
  draw_text(#lbl, x, y, 0xFFFFFFFF);
}}
fn draw() {{
  call draw_char(4.0, 4.0);
}}
fn update() {{
  call draw_char(8.0, 8.0);
}}
"#);
        let r = compile_to_libyte(&src, None, None);
        let err = r.err().unwrap_or_default();
        assert!(err.contains("draw-pass statement"),
            "expected a draw-pass error, got: {}", err);
    }

    #[test]
    fn draw_in_update_is_rejected() {
        // v23.13: draw/draw_text/draw_num were ungated (silent missing
        // draws). Now loud.
        let src = format!(r#"{BASE}
fn update() {{
  draw(#dot, 4.0, 4.0, 0, 1.0, 0xFFFFFFFF);
}}
"#);
        let r = compile_to_libyte(&src, None, None);
        assert!(r.err().map_or(false, |e| e.contains("draw-pass")),
            "expected a draw-pass error");
    }

    #[test]
    fn sim_stmts_still_banned_in_presentation_helpers() {
        // draw_ok requires draw_safe: a presentation helper that spawns
        // must stay rejected.
        let src = format!(r#"{BASE}
fn draw_spawner(x: fixed) {{
  draw_text(#lbl, x, x, 0xFFFFFFFF);
  goto(#never);
}}
fn draw() {{
  call draw_spawner(4.0);
}}
"#);
        let r = compile_to_libyte(&src, None, None);
        let err = r.err().unwrap_or_default();
        // the draw_ok proof fails (goto is a sim statement -> draw_safe
        // false), so the draw statements are rejected first — exactly the
        // conservative order we want
        assert!(err.contains("draw-pass"),
            "expected the draw-pass rejection (the goto must disqualify draw_ok), got: {}", err);
    }

    #[test]
    fn drawq_with_no_render_block_compiles_end_to_end() {
        // v90 AUTO RENDER coverage: the cart declares no render block, so the
        // declaration comes from the draw calls — the checker derives the slot
        // table and the .libyte carries the drawq trailer.
        let src = "game { title: \"AUTO\"  width: 96  height: 64  wrap: false }\n\
                   fn draw() {\n\
                     drawq(#orbs, 48, 32, 0, 12, 0, 0x66CCFF00);\n\
                     drawq(#orbs, 20, 40, 0, 8, 0, 0xFFCC4400);\n\
                   }\n";
        let (bytes, _report) = compile_to_libyte(src, None, None)
            .expect("drawq with no render block must compile, not be refused");
        assert!(bytes.len() > 64, "a real cartridge, not a stub");
        // v18 is the drawq wire version — the trailer proves the slot table
        // made it into the cartridge
        assert_eq!(bytes[4], 18, "the cart must ride the drawq wire version");
    }
}
