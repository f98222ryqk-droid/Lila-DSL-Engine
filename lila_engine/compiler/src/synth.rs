//! ============================================================================
//! LILA v10 LANGUAGE SYNTHESIS — prefabs + particles, resolved BEFORE check.
//! ============================================================================
//!
//! Two engine-grade authoring features that UE/Unity ship as RUNTIME
//! subsystems, lowered here into plain AST so the checker, codegen, VM and
//! file format never know they existed:
//!
//! 1. PREFAB INHERITANCE (Unity prefab analog)
//!       entity FastDrone from Drone { speed: 2.0  regen: u3 = 1 }
//!    merges the parent's fields (recursively, cycles rejected) under the
//!    child's overrides — same name must keep the parent's type, new names
//!    append. The child's `fsm:` wins if declared, otherwise inherited.
//!    After expansion every entity is flat: inheritance costs ZERO bytes
//!    and ZERO runtime work — it is authoring sugar, compiled away.
//!
//! 2. DECLARATIVE PARTICLES (Niagara/VFX-Graph analog)
//!       particles #boomfx (192) { sprite: #pspark  life: 22  speed: 1.8
//!                                 jitter: 0.5  drag: 0.92  grav: 0.0
//!                                 burst: 12  color: 0xFFB040  fade: true }
//!       emit(#boomfx, ex, ey);          // <- anywhere an update can run
//!    lowers to an ordinary entity type (`boomfx`: x/y/vx/vy/ttl), an
//!    `emit_boomfx` helper (burst spawns with deterministic LCG angle +
//!    speed jitter), an `update(boomfx)` (drag / gravity / ttl / kill) and
//!    a `draw(boomfx)` (sprite with ttl-driven scale + alpha fade).
//!    Everything downstream treats them as hand-written code: SoA packing,
//!    spawn budgets, compiler-emitted integration (particles get the
//!    auto-integration pass for free), draw batching. There is no particle
//!    ENGINE in the runtime — the particle system IS the bytecode.

use crate::ast::*;

/// Entry point: resolve prefab chains, then lower every particles decl.
/// Returns (kind, detail) rows for the build report. After this, no `from`
/// and no `particles` remain in the program.
pub fn expand(prog: &mut Program, atom_names: &[String], base_dir: &str) -> Result<Vec<(String, String)>, String> {
    let mut rows = Vec::new();
    rows.extend(apply_mixins(prog)?);
    rows.extend(resolve_prefabs(prog)?);
    rows.extend(lower_meshes(prog, base_dir)?);
    rows.extend(lower_structs(prog)?);
    rows.extend(lower_particles(prog, atom_names)?);
    Ok(rows)
}

// ============================================================================
// v23.2 MESH IMPORT — Wavefront OBJ -> generated init code
// ============================================================================
//
//     mesh cube from "pyramid.obj" scale 1.0;
//
// lowers to a global `arr fixed[N] cube` (N = triangle_count * 18) whose
// quantized Q24.8 cells ride the v6 BAKED COLD-DATA trailer (v23.5); the
// loader copies them into the GARR plane before init() runs.
//
// The v23.2 lowering generated one constant-indexed ST_GARR per cell (DATA
// AS CODE, ~3 instructions/cell) — the max_instr budget (8192 default)
// capped a single import at roughly 150 triangles and ~450 across a game.
// Baking costs ZERO instructions: the cap is now the GARR plane itself
// (32768 cells = ~1819 tris), enforced loudly by the loader's
// ERR_LIMIT_ARRAYS against the COMBINED plane budget. Old runtimes reject
// v6 carts by version (ERR_VERSION) — the same loud contract as every
// prior wire bump.
//
// Compile-time quantization: cell = round(v * scale_q8 / 256) in Q24.8.
// Same .obj + same compiler version = bit-identical cartridge bytes.

/// One parsed triangle (three OBJ vertex positions).
struct Tri([[f64; 3]; 3]);

fn parse_obj(text: &str, path: &str) -> Result<Vec<Tri>, String> {
    let mut verts: Vec<[f64; 3]> = Vec::new();
    let mut tris: Vec<Tri> = Vec::new();
    for (ln, raw) in text.lines().enumerate() {
        let line = raw.trim();
        if line.is_empty() || line.starts_with('#') { continue; }
        let mut it = line.split_whitespace();
        match it.next() {
            Some("v") => {
                let mut c = [0.0f64; 3];
                for k in 0..3 {
                    let t = it.next().ok_or_else(|| format!("{}:{}: 'v' needs x y z", path, ln + 1))?;
                    c[k] = t.parse::<f64>().map_err(|_| format!("{}:{}: bad vertex coordinate '{}'", path, ln + 1, t))?;
                }
                verts.push(c); // w, if present, is ignored (homogeneous 1.0)
            }
            Some("f") => {
                // gather 1-based corner indices (v or v/vt or v/vt/vn or
                // v//vn; negative = relative)
                let mut idx: Vec<i64> = Vec::new();
                for t in it {
                    let corner = t.split('/').next().unwrap_or("");
                    let i: i64 = corner.parse().map_err(|_| {
                        format!("{}:{}: bad face index '{}'", path, ln + 1, t)
                    })?;
                    let n = verts.len() as i64;
                    let abs = if i > 0 { i - 1 } else { n + i };
                    if abs < 0 || abs >= n {
                        return Err(format!("{}:{}: face index {} out of range ({} vertices so far)", path, ln + 1, i, n));
                    }
                    idx.push(abs);
                }
                if idx.len() < 3 {
                    return Err(format!("{}:{}: face needs at least 3 corners, got {}", path, ln + 1, idx.len()));
                }
                // fan triangulation (convex-polygon OBJ convention)
                for k in 1..idx.len() - 1 {
                    tris.push(Tri([
                        verts[idx[0] as usize],
                        verts[idx[k] as usize],
                        verts[idx[k + 1] as usize],
                    ]));
                }
            }
            _ => {} // vn/vt/o/g/s/usemtl/mtllib and anything else: skipped
        }
    }
    if verts.is_empty() {
        return Err(format!("{}: no 'v' vertices found", path));
    }
    if tris.is_empty() {
        return Err(format!("{}: no 'f' faces found (LILA imports triangle/polygon meshes, not point clouds)", path));
    }
    Ok(tris)
}

/// Q24.8 quantize with round-half-away-from-zero (deterministic, and what
/// the fixed literals in hand-written demos read as).
fn quant_fix(v: f64, scale_q8: i32) -> Result<i32, String> {
    let scaled = v * (scale_q8 as f64) / 256.0;
    let r = scaled.round();
    if !r.is_finite() || r < -(2f64.powi(31)) || r >= 2f64.powi(31) {
        return Err(format!("mesh vertex coordinate {} (scaled {}) overflows Q24.8", v, scaled));
    }
    Ok(r as i32)
}

// v91 BROWSER MESH VFS: wasm32 has no std::fs, so the browser compiler ABI
// (lib.rs `web`) injects mesh bytes through `lilac_web_mesh_set` BEFORE the
// compile call. The override is keyed by the mesh declaration's file path
// AS WRITTEN (the same string the `mesh X from "..."` carries), so path
// resolution never has to agree between host JS and target Rust. Native
// builds leave this empty and keep the fs path — bit-identical carts.
pub(crate) static MESH_VFS: std::sync::Mutex<Vec<(String, Vec<u8>)>> = std::sync::Mutex::new(Vec::new());

fn lower_meshes(prog: &mut Program, base_dir: &str) -> Result<Vec<(String, String)>, String> {
    if prog.meshes.is_empty() { return Ok(vec![]); }
    let mut rows = Vec::new();
    for m in prog.meshes.drain(..) {
        // v58: split a `#mesh-name` selector off the declared path BEFORE
        // the file read and the door dispatch — "ship.gltf#wing" resolves
        // the FILE ship.gltf and selects the mesh named 'wing' inside it.
        // Malformed selectors are named fires here (never a bogus
        // file-not-found for a filename that happens not to exist).
        let (file_path, selector) = crate::forge::gltf::split_mesh_selector(&m.path)
            .map_err(|e| format!("line {}: mesh '{}': {}", m.line, m.name, e))?;
        // resolve relative to the entry source's directory — EXCEPT when
        // the browser VFS carries the bytes under the declared name (the
        // wasm path: no filesystem exists to read).
        let vfs_hit = MESH_VFS.lock().unwrap().iter().any(|(n, _)| n == &file_path);
        // v96: keep the RESOLVED path (base_dir joined). The buffer resolver
        // below takes its directory, so a glTF that names an external buffer
        // (`multirig.bin`) is read BESIDE ITS OWN FILE, never from the
        // process working directory — the shadowed bare path made the same
        // scene load or fail depending on where the tool was started.
        let resolved = std::path::Path::new(base_dir).join(&file_path);
        let bytes: Vec<u8> = if vfs_hit {
            MESH_VFS.lock().unwrap().iter()
                .find(|(n, _)| n == &file_path)
                .map(|(_, b)| b.clone())
                .unwrap_or_default()
        } else {
            std::fs::read(&resolved).map_err(|e| {
                format!("line {}: mesh '{}': cannot read '{}': {}", m.line, m.name, resolved.display(), e)
            })?
        };
        let p = resolved.as_path();
        // v46: the door dispatch is shared with FORGE (extension first,
        // content sniff for unknown ones). The OBJ path below is the OLD
        // f64 reader UNCHANGED — every existing .obj cart must keep
        // building bit-identically (goldens).
        let (tris, notes) = match crate::forge::gltf::door_for(&p, &bytes) {
            crate::forge::gltf::Door::Obj => {
                // v58: named-mesh selection is a glTF concept; an OBJ file
                // is one soup. A selector on the OBJ door is a named fire,
                // not a silently-ignored suffix (the loud contract).
                if selector.is_some() {
                    return Err(format!(
                        "line {}: mesh '{}': the '#mesh-name' selector is glTF-only — an OBJ file is one mesh (the soup); export named meshes as .gltf/.glb to select one",
                        m.line, m.name
                    ));
                }
                let text = std::str::from_utf8(&bytes).map_err(|_| {
                    format!("line {}: mesh '{}': '{}' is not UTF-8 text (the OBJ door reads text; the glTF door reads .gltf/.glb)",
                        m.line, m.name, p.display())
                })?;
                (parse_obj(text, m.path.as_str())?, Vec::new())
            }
            crate::forge::gltf::Door::Gltf => {
                let dir = p.parent().map(|d| d.to_path_buf()).unwrap_or_default();
                let g = crate::forge::gltf::load_geometry_sel(&bytes, &|uri| {
                    std::fs::read(dir.join(uri)).map_err(|e| {
                        format!("cannot read '{}': {}", dir.join(uri).display(), e)
                    })
                }, selector.as_deref())
                .map_err(|e| {
                    format!("line {}: mesh '{}': {}: {}", m.line, m.name, p.display(), e)
                })?;
                // v47: the RIG landing — a skinned import never becomes a
                // soup. The rig form matches the v12/v32 vocabulary the
                // DSL rig ops already speak: unique verts + an index
                // buffer, posed in place by skinv and drawn by
                // draw3di/draw3dit (the wgpu host's SAME-FRAME-LIVE
                // re-upload class covers it, proven v34).
                if crate::forge::gltf::is_skinned(&g) {
                    if m.scale.unwrap_or(256) != 256 {
                        return Err(format!(
                            "line {}: mesh '{}': `scale` is not claimed on skinned imports — the IBM and the pose matrices are in the file's units; re-export the rig at the authored scale",
                            m.line, m.name
                        ));
                    }
                    let (rig_rows, rig_arrays) = lower_skin_rig(m, g)?;
                    rows.extend(rig_rows);
                    for (name, cells) in rig_arrays {
                        // v47: the idx lands as u32 RAW INT cells — draw3di's
                        // checker demands an int-cell index buffer (the v32.1
                        // vacuous-cart lesson: a fixed idx stores 2 as 512,
                        // every tri drops silently) AND the baked trailer
                        // writes 4B plane cells, so only 4B-cell arrays can
                        // ride it (u8/u16 would corrupt the plane silently).
                        let elem = if name.ends_with("_idx") { Ty::UInt(32) } else { Ty::Fixed };
                        prog.garrs.push(ArrDecl {
                            name: name.clone(),
                            elem,
                            cap: cells.len() as u32,
                            dims: vec![],
                            line: 0, // synth-generated (no user line)
                        });
                        prog.baked.push((name, cells));
                    }
                    continue;
                }
                // v57: a STATIC mesh carrying morph targets lands the
                // INDEXED form (verts + idx + the delta/weight arrays) —
                // the soup has no per-vertex addressing for the blend to
                // walk. Same doctrine: zero engine bytes, the standing
                // Q0.8 blend idiom consumes the arrays.
                if !g.morph_deltas.is_empty() {
                    let (morph_rows, morph_arrays) = lower_static_morph(m, g)?;
                    rows.extend(morph_rows);
                    for (name, cells) in morph_arrays {
                        let elem = if name.ends_with("_idx") { Ty::UInt(32) } else { Ty::Fixed };
                        prog.garrs.push(ArrDecl {
                            name: name.clone(),
                            elem,
                            cap: cells.len() as u32,
                            dims: vec![],
                            line: 0,
                        });
                        prog.baked.push((name, cells));
                    }
                    continue;
                }
                // f64 widening of the f32 payload is EXACT (glTF positions
                // are f32 by spec) — the Q24.8 quantizer sees values that
                // are representable at both widths.
                let tris: Vec<Tri> = g
                    .indices
                    .chunks_exact(3)
                    .map(|c| {
                        Tri([[
                            g.positions[c[0] as usize][0] as f64,
                            g.positions[c[0] as usize][1] as f64,
                            g.positions[c[0] as usize][2] as f64,
                        ], [
                            g.positions[c[1] as usize][0] as f64,
                            g.positions[c[1] as usize][1] as f64,
                            g.positions[c[1] as usize][2] as f64,
                        ], [
                            g.positions[c[2] as usize][0] as f64,
                            g.positions[c[2] as usize][1] as f64,
                            g.positions[c[2] as usize][2] as f64,
                        ]])
                    })
                    .collect();
                (tris, g.notes)
            }
        };
        let ncells = tris.len() * 18;
        // 32768 = the GARR plane in 4B cells (GARR_BYTES 0x20000). The mesh
        // shares the plane with the game's own arrays; the loader enforces
        // the COMBINED budget loudly (ERR_LIMIT_ARRAYS).
        if ncells > 32768 {
            return Err(format!("line {}: mesh '{}': {} triangles = {} cells exceeds the GARR plane (32768 cells) — split the mesh",
                m.line, m.name, tris.len(), ncells));
        }
        let scale_q8 = m.scale.unwrap_or(256);
        // the global array (plain fixed cells, 1-D)
        prog.garrs.push(ArrDecl {
            name: m.name.clone(),
            elem: Ty::Fixed,
            cap: ncells as u32,
            dims: vec![],
            line: m.line,
        });
        // v23.5: bake the quantized cells — no filler fn, no init calls.
        let mut cells: Vec<i32> = Vec::with_capacity(ncells);
        for t in &tris {
            for vtx in &t.0 {
                for k in 0..3 {
                    let q = quant_fix(vtx[k], scale_q8)
                        .map_err(|e| format!("line {}: mesh '{}': {}", m.line, m.name, e))?;
                    cells.push(q);
                }
            }
        }
        prog.baked.push((m.name.clone(), cells));
        let mut row = format!("'{}' <- {} ({} tris, {} cells, scale {}, baked v6)",
            m.name, m.path, tris.len(), ncells, scale_q8 as f64 / 256.0);
        // v46: the glTF door's review notes ride the report row (dropped
        // materials/COLOR_0, concatenated primitives) — OBJ rows unchanged
        for n in &notes {
            row.push_str("; ");
            row.push_str(n);
        }
        rows.push(("mesh".to_string(), row));
    }
    Ok(rows)
}

// ============================================================================
// v47/v48 THE RIG LANDING — a skinned glTF import becomes baked global fixed
// arrays, the exact form the v12 rig vocabulary already speaks (the
// design Task 40 named: joints/weights gained a runtime consumer, and it
// is the CARTRIDGE — zero engine bytes):
//
//   <name>        3 cells/vertex — the bind-pose UNIQUE verts, Q24.8
//   <name>_idx    3 cells/tri   — triangle corner vertex ids
//   <name>_jw     8 cells/vertex — [j0..j3] joint ids as FIXED-INTEGER
//                                 cells (cell = id * 256; int() recovers the
//                                 id — a raw id cell would truncate to 0),
//                                 then [w0..w3] weights as Q0.8-of-256
//                                 cells with Σw == 256 EXACTLY (round(w*256)
//                                 then the LARGEST weight absorbs the
//                                 residue) — so the DSL blend
//                                 Σ (w_i * posed_i) — a fixed mul256 plus
//                                 plain adds — carries NO scale error and
//                                 NO renormalize term
//   <name>_ibm   16 cells/joint — the inverse bind matrices, Q24.8, in
//                                 the glTF column-major order CELL-FOR-CELL
//                                 (that IS the LILA m4 [16] layout: skinv's
//                                 row i reads m[i], m[4+i], m[8+i], m[12+i];
//                                 m4mul/skinv consume the IBM with NO
//                                 transpose)
//
// The author composes S_j = M_j * IBM_j with m4mul (their pose M_j from
// the v12 quat ops, exactly the v34 pattern), applies each active
// influence with skinv into scratch, and combines with fixed muls. The
// GPU host mirrors the posed array through the SAME-FRAME-LIVE re-upload
// class v34 proved — no host change, no engine change.
//
// v48 THE CLIPS LANDING (the same doctrine: baked cells the standing ops
// pose — zero engine bytes, zero host bytes, zero wire changes):
//
//   <name>_par    1 cell/joint — the parent joint's SLOT as a FIXED-INTEGER
//                                cell (slot*256; int() recovers it); the
//                                root row lands -256 (int() = -1: no parent)
//   <name>_rtr    3 cells/joint — the node rest translation, Q24.8 file units
//   <name>_rqt    4 cells/joint — the node rest rotation, Q24.8, glTF xyzw
//                                = the LILA quat order CELL-FOR-CELL
//   <name>_c<i>_t    nk cells — the clip's SHARED keyframe grid, Q24.8
//                                SECONDS (t*256); strictly increasing
//   <name>_c<i>_tr  nk x nj x 3 — translation track, keyframe-major
//                                ([k][j] = cells (k*nj+j)*3): an unanimated
//                                joint's row is its REST value repeated — a
//                                CONSTANT TRACK — so the authored interp
//                                loop stays branchless
//   <name>_c<i>_rq  nk x nj x 4 — rotation track, same layout/ordering
//   <name>_c<i>_mw  nk x nt cells (v60, ONLY when the clip carries a
//                                weights channel) — the morph weight track,
//                                Q0.8-of-256 keyframe-major ([k][t] =
//                                cell k*nt+t): the static mw row's law,
//                                interpolated with the translation law (pure
//                                fixed lerp on the cells)
//
// The slots are PARENTS-FIRST (the importer's stable depth sort), so the
// authored chain walk is ONE plain forward loop:
//   L_j = m4qt(wq, 0, lerped tr cells, nlerped rq cells)   (T*R in one op)
//   M_j = par[j] < 0 ? L_j : M_{par[j]} * L_j            (m4mul; ordered slots)
// and the clip interp: span search + fixed-domain alpha for T; the quat
// lands through NLERP (the f32 software ops — LILA has no slerp opcode)
// with the normalize MANDATORY before m4qt (which assumes a unit quat: an
// un-normalized lerp of two unit quats shrinks the pose by up to
// 1-cos(θ/4)). GPU host: the v34 same-frame-live re-upload class. The
// morph weight track interps with the TRANSLATION law (a pure fixed lerp
// — weights are scalars, no quat geometry).
//
// UNIT CONTRACT: the rig lands in Q24.8 FILE UNITS (cells = value x 256,
// the `scale 256.0` semantics baked in as the rig default) — NOT the
// static soup door's raw-unit convention — because skinv adds the m4
// translation cells RAW to the vertex cells: every rig cell (verts, IBM,
// the author's pose matrices) must already BE Q24.8 for the algebra to
// compose. `scale` on a rig stays FIRED (a unit change would scale the
// verts but not the IBM's translation — an exploding rig, silently).
// ============================================================================

// v61: quant_weights_q8 MOVED to forge::mesh — ONE law, TWO doors (the
// v47 cartridge landing here and the v61 RIG1 emit share the exact
// function, so the same file lands the same cells through either door).
use crate::forge::mesh::quant_weights_q8;

fn lower_skin_rig(
    m: MeshDecl,
    g: crate::forge::gltf::GltfGeometry,
) -> Result<
    (
        Vec<(String, String)>,
        Vec<(String, Vec<i32>)>,
    ),
    String,
> {
    let nv = g.positions.len();
    let ni = g.indices.len();
    let nj = g.joint_mats.len();
    debug_assert_eq!(g.joints.len(), nv, "the importer lands joints per-vertex");
    debug_assert_eq!(g.weights.len(), nv, "the importer lands weights per-vertex");
    if ni % 3 != 0 || ni == 0 {
        return Err(format!(
            "line {}: mesh '{}': the skinned mesh carries {} index cells — the rig form needs whole triangles",
            m.line, m.name, ni
        ));
    }
    // the GARR plane in 4B cells — the SAME budget the soup path enforces;
    // the rig's arrays share it (and the game's arrays too, checked
    // loudly by the loader's ERR_LIMIT_ARRAYS at load). v48: the chassis
    // (par/rtr/rqt) and the clip grids/tracks join the budget — a big clip
    // is a big rig. v60: a clip's morph weight track joins too (nk x nt
    // cells when the clip carries a weights channel)
    let nt = g.morph_deltas.len();
    let clip_cells: usize = g
        .clips
        .iter()
        .map(|c| {
            let ntw = if c.mw.is_empty() { 0 } else { nt };
            c.times.len() * (1 + 7 * nj + ntw)
        })
        .sum();
    // v57: the morph landing joins the SAME budget — per-target deltas
    // 3c/v plus the ONE weight row 1c/target. A big morph set is a big
    // rig (the loud split says which half to trim).
    let morph_cells = nt * (3 * nv + 1);
    let need = 3 * nv + ni + 8 * nv + 16 * nj + 8 * nj + clip_cells + morph_cells;
    if need > 32768 {
        return Err(format!(
            "line {}: mesh '{}': the rig needs {} cells (verts {} x3, idx {}, jw {} x8, ibm {} x16, chassis {} (par 1c + rtr 3c + rqt 4c per joint), clips {}, morph {} ({} targets x (3c/v + 1c/t))) — exceeds the GARR plane (32768 cells); split the mesh or trim the clips/targets",
            m.line, m.name, need, nv, ni, nv, nj, 8 * nj, clip_cells, morph_cells, nt
        ));
    }
    let mut rows = Vec::new();
    // build the four cell vectors — verts and IBM at Q24.8 file units
    // (quant scale_q8 = 65536 = value x 256); the unit contract above
    let mut verts_cells = Vec::with_capacity(nv * 3);
    for p in &g.positions {
        for k in 0..3 {
            let q = quant_fix(p[k] as f64, 65536)
                .map_err(|e| format!("line {}: mesh '{}': {}", m.line, m.name, e))?;
            verts_cells.push(q);
        }
    }
    let idx_cells: Vec<i32> = g.indices.iter().map(|&i| i as i32).collect();
    let mut jw_cells = Vec::with_capacity(nv * 8);
    for v in 0..nv {
        for slot in 0..4 {
            // JOINT IDS LAND AS FIXED-INTEGER CELLS: cell = id * 256 (a
            // fixed cell holding the VALUE id) — `int(jw[...])` (F2I,
            // truncate) recovers the id exactly. A RAW id cell would read
            // as the fixed VALUE id/256 and int() would truncate EVERY
            // joint to 0 — the exact bug the runtime cell probe caught on
            // the first rung (every vertex posed by joint 0).
            jw_cells.push(g.joints[v][slot] as i32 * 256);
        }
        let wq = quant_weights_q8(&g.weights[v]);
        for slot in 0..4 {
            jw_cells.push(wq[slot]);
        }
    }
    let mut ibm_cells = Vec::with_capacity(nj * 16);
    for jm in &g.joint_mats {
        for k in 0..16 {
            let q = quant_fix(jm[k] as f64, 65536)
                .map_err(|e| format!("line {}: mesh '{}': {}", m.line, m.name, e))?;
            ibm_cells.push(q);
        }
    }
    // v48: the chassis — parents as fixed-integer cells (slot*256; the
    // root row -256, int() = -1), rest TRS at Q24.8 file units
    let mut par_cells = Vec::with_capacity(nj);
    for &p in &g.joint_parents {
        par_cells.push(if p < 0 { -256 } else { p * 256 });
    }
    let mut rtr_cells = Vec::with_capacity(nj * 3);
    for t in &g.joint_rest_tr {
        for k in 0..3 {
            let q = quant_fix(t[k] as f64, 65536)
                .map_err(|e| format!("line {}: mesh '{}': {}", m.line, m.name, e))?;
            rtr_cells.push(q);
        }
    }
    let mut rqt_cells = Vec::with_capacity(nj * 4);
    for r in &g.joint_rest_rq {
        for k in 0..4 {
            let q = quant_fix(r[k] as f64, 65536)
                .map_err(|e| format!("line {}: mesh '{}': {}", m.line, m.name, e))?;
            rqt_cells.push(q);
        }
    }
    // v48: the clips — grids at Q24.8 SECONDS, tracks keyframe-major at
    // Q24.8 file units / Q24.8 quat cells (glTF xyzw = the LILA order).
    // v60: a clip carrying a weights channel lands its morph weight
    // track too — nk x nt cells, Q0.8-of-256 (round(w*256), unclamped —
    // the static mw row's law verbatim), keyframe-major [k*nt + t]
    let mut clip_cells_list: Vec<(String, Vec<i32>)> = Vec::new();
    let mut clip_tags: Vec<String> = Vec::new();
    for (ci, c) in g.clips.iter().enumerate() {
        let nk = c.times.len();
        let base = format!("{}_c{}", m.name, ci);
        let mut t_cells = Vec::with_capacity(nk);
        for &t in &c.times {
            let q = quant_fix(t as f64, 65536)
                .map_err(|e| format!("line {}: mesh '{}': {}", m.line, m.name, e))?;
            t_cells.push(q);
        }
        let mut tr_cells = Vec::with_capacity(nk * nj * 3);
        for row3 in &c.tr {
            for k in 0..3 {
                let q = quant_fix(row3[k] as f64, 65536)
                    .map_err(|e| format!("line {}: mesh '{}': {}", m.line, m.name, e))?;
                tr_cells.push(q);
            }
        }
        let mut rq_cells = Vec::with_capacity(nk * nj * 4);
        for row4 in &c.rq {
            for k in 0..4 {
                let q = quant_fix(row4[k] as f64, 65536)
                    .map_err(|e| format!("line {}: mesh '{}': {}", m.line, m.name, e))?;
                rq_cells.push(q);
            }
        }
        // v60: the weights-track tag — only when the clip carries one
        let wt_tag = if c.mw.is_empty() {
            String::new()
        } else {
            debug_assert_eq!(
                c.mw.len(),
                nk * nt,
                "the clip's weight track is keys x the file's target count"
            );
            format!(" +mw {}c/key", nt)
        };
        clip_tags.push(format!(
            "c{} {} keys{}{}",
            ci,
            nk,
            c.name
                .as_ref()
                .map(|n| format!(" '{}'", n))
                .unwrap_or_default(),
            wt_tag
        ));
        clip_cells_list.push((format!("{}_t", base), t_cells));
        clip_cells_list.push((format!("{}_tr", base), tr_cells));
        clip_cells_list.push((format!("{}_rq", base), rq_cells));
        // v60: the weight track rides the clip's arrays LAST (the doc
        // table's order) — only when the clip carries a weights channel
        if !c.mw.is_empty() {
            let mut mw_cells = Vec::with_capacity(nk * nt);
            for &w in &c.mw {
                mw_cells.push((w as f64 * 256.0).round() as i32);
            }
            clip_cells_list.push((format!("{}_mw", base), mw_cells));
        }
    }
    let clips_txt = if clip_tags.is_empty() {
        "none".to_string()
    } else {
        clip_tags.join(", ")
    };
    // v57: the morph landing — per-target POSITION deltas parallel to the
    // verts (the SAME Q24.8 file units the rig contract fixes), plus the
    // ONE initial-weight row. The blend `pos += mw * delta` is the v47
    // Q0.8 idiom verbatim: mw lands Q0.8-of-256 (round(w*256), unclamped
    // — glTF does not bound morph weights), so the fixed mul256 renorms
    // the product into cell units with no division, no new opcode.
    let mut morph_cells_list: Vec<(String, Vec<i32>)> = Vec::new();
    let mut morph_tags: Vec<String> = Vec::new();
    if nt > 0 {
        debug_assert_eq!(
            g.morph_weights.len(),
            nt,
            "the importer lands one weight per target"
        );
        for (ti, deltas) in g.morph_deltas.iter().enumerate() {
            debug_assert_eq!(
                deltas.len(),
                nv,
                "the importer lands deltas parallel to positions"
            );
            let mut mc = Vec::with_capacity(nv * 3);
            for d in deltas {
                for k in 0..3 {
                    let q = quant_fix(d[k] as f64, 65536)
                        .map_err(|e| format!("line {}: mesh '{}': {}", m.line, m.name, e))?;
                    mc.push(q);
                }
            }
            morph_cells_list.push((format!("{}_m{}", m.name, ti), mc));
            morph_tags.push(format!("m{}", ti));
        }
        let mut mw = Vec::with_capacity(nt);
        for &w in &g.morph_weights {
            mw.push((w as f64 * 256.0).round() as i32);
        }
        morph_cells_list.push((format!("{}_mw", m.name), mw));
    }
    let morph_txt = if morph_tags.is_empty() {
        "none".to_string()
    } else {
        format!(
            "{} targets ({}, mw 1c/t Q0.8-of-256)",
            nt,
            morph_tags.join(", ")
        )
    };
    let names = [
        m.name.clone(),
        format!("{}_idx", m.name),
        format!("{}_jw", m.name),
        format!("{}_ibm", m.name),
        format!("{}_par", m.name),
        format!("{}_rtr", m.name),
        format!("{}_rqt", m.name),
    ];
    let mut row = format!(
        "'{}' <- {} (RIG v48: {} verts / {} tris / {} joints; {} 3c/v Q24.8 file-units, {} u32 3c/t int cells, {} 8c/v (jw Q0.8-of-256, sum==256 exact), {} 16c/j Q24.8 column-major, {} 1c/j parent rows (fixed-int, root=-256), {} 3c/j rest T, {} 4c/j rest R; CLIPS: {}; MORPH: {}; baked v6)",
        m.name, m.path, nv, ni / 3, nj, names[0], names[1], names[2], names[3], names[4], names[5], names[6], clips_txt, morph_txt,
    );
    for n in &g.notes {
        row.push_str("; ");
        row.push_str(n);
    }
    rows.push(("mesh".to_string(), row));
    let mut arrays = vec![
        (names[0].clone(), verts_cells),
        (names[1].clone(), idx_cells),
        (names[2].clone(), jw_cells),
        (names[3].clone(), ibm_cells),
        (names[4].clone(), par_cells),
        (names[5].clone(), rtr_cells),
        (names[6].clone(), rqt_cells),
    ];
    arrays.extend(clip_cells_list);
    arrays.extend(morph_cells_list);
    Ok((rows, arrays))
}

// ============================================================================
// v57 THE STATIC MORPH LANDING — a morph-carrying glTF with NO skin lands
// the indexed form instead of the soup (the blend needs per-vertex
// addressing): verts at the static door's scale (the soup's own unit
// contract — `scale` stays claimed, deltas and verts share it), idx as
// u32 raw int cells (the v32.1 contract), per-target delta arrays at the
// SAME scale, and the ONE mw row (Q0.8-of-256, unclamped).
//
//   <name>       3 cells/vertex — the base verts, Q-scale (default 1.0)
//   <name>_idx   3 cells/tri   — corner vertex ids, u32 raw int cells
//   <name>_m<i>  3 cells/vertex — target i's POSITION deltas, same scale
//   <name>_mw    1 cell/target  — the initial weights, Q0.8-of-256
//
// v60 THE WEIGHTS CHANNEL: the file's animations land here too — every
// surviving clip is weights-only (translation/rotation channels drop at
// the decode: no rig on this door), and each lands:
//
//   <name>_c<i>_t   nk cells — the clip's SHARED keyframe grid, Q24.8
//                             SECONDS (t*256), strictly increasing
//   <name>_c<i>_mw  nk x nt cells — the morph weight track, Q0.8-of-256,
//                             keyframe-major ([k][t] = cell k*nt+t)
//
// The authoring recipe is the v47 idiom minus the rig, with the weights
// driven by the clip (LAW: the interp is PURE FIXED algebra — the clips
// recipe's translation law applied to the weight cells):
//   w[t]    = mwt[k*nt+t] + (mwt[(k+1)*nt+t] - mwt[k*nt+t]) * al
//   pos[v*3+k] = base[v*3+k] + Σ_i (w[i] * m_i[v*3+k])
// (fixed mul256 renorms each term into cell units), then draw3di. The
// static mw row stays the INITIAL state (the v57 law); the clip's first
// key is its own start — a disciplined export authors key 0 == the rest
// weights, so frame 1 blends identically either way.
// ============================================================================
fn lower_static_morph(
    m: MeshDecl,
    g: crate::forge::gltf::GltfGeometry,
) -> Result<
    (
        Vec<(String, String)>,
        Vec<(String, Vec<i32>)>,
    ),
    String,
> {
    let nv = g.positions.len();
    let ni = g.indices.len();
    let nt = g.morph_deltas.len();
    debug_assert_eq!(
        g.morph_weights.len(),
        nt,
        "the importer lands one weight per target"
    );
    if ni % 3 != 0 || ni == 0 {
        return Err(format!(
            "line {}: mesh '{}': the morph mesh carries {} index cells — the indexed form needs whole triangles",
            m.line, m.name, ni
        ));
    }
    let scale_q8 = m.scale.unwrap_or(256);
    let morph_cells = nt * (3 * nv + 1);
    // v60: the clips join the SAME budget — a static clip lands its grid
    // (nk cells) + its weight track (nk x nt cells); a big clip is a big
    // morph mesh (the loud split says which half to trim)
    let clip_cells: usize = g
        .clips
        .iter()
        .map(|c| {
            debug_assert!(!c.mw.is_empty(), "a static clip carries the weight track");
            c.times.len() * (1 + nt)
        })
        .sum();
    let need = 3 * nv + ni + morph_cells + clip_cells;
    if need > 32768 {
        return Err(format!(
            "line {}: mesh '{}': the morph landing needs {} cells (verts {} x3, idx {}, morph {} ({} targets x (3c/v + 1c/t)), clips {}) — exceeds the GARR plane (32768 cells); split the mesh or trim the targets/clips",
            m.line, m.name, need, nv, ni, morph_cells, nt, clip_cells
        ));
    }
    let mut rows = Vec::new();
    let mut verts_cells = Vec::with_capacity(nv * 3);
    for p in &g.positions {
        for k in 0..3 {
            let q = quant_fix(p[k] as f64, scale_q8)
                .map_err(|e| format!("line {}: mesh '{}': {}", m.line, m.name, e))?;
            verts_cells.push(q);
        }
    }
    let idx_cells: Vec<i32> = g.indices.iter().map(|&i| i as i32).collect();
    let mut morph_cells_list: Vec<(String, Vec<i32>)> = Vec::new();
    let mut morph_tags: Vec<String> = Vec::new();
    for (ti, deltas) in g.morph_deltas.iter().enumerate() {
        debug_assert_eq!(
            deltas.len(),
            nv,
            "the importer lands deltas parallel to positions"
        );
        let mut mc = Vec::with_capacity(nv * 3);
        for d in deltas {
            for k in 0..3 {
                let q = quant_fix(d[k] as f64, scale_q8)
                    .map_err(|e| format!("line {}: mesh '{}': {}", m.line, m.name, e))?;
                mc.push(q);
            }
        }
        morph_cells_list.push((format!("{}_m{}", m.name, ti), mc));
        morph_tags.push(format!("m{}", ti));
    }
    let mut mw = Vec::with_capacity(nt);
    for &w in &g.morph_weights {
        mw.push((w as f64 * 256.0).round() as i32);
    }
    morph_cells_list.push((format!("{}_mw", m.name), mw));
    // v60: THE CLIPS — the static morph door's weights channels. Every
    // landed static clip carries the track (the only keepable path on
    // this door), so each lands its shared grid at Q24.8 SECONDS plus
    // the weight track at Q0.8-of-256, keyframe-major [k*nt + t] — the
    // initial `mw` row stays the INITIAL state (the v57 law); a clip's
    // first key is its own start (a disciplined export authors key 0 ==
    // the rest weights, so frame 1 blends identically either way).
    let mut clip_cells_list: Vec<(String, Vec<i32>)> = Vec::new();
    let mut clip_tags: Vec<String> = Vec::new();
    for (ci, c) in g.clips.iter().enumerate() {
        let nk = c.times.len();
        debug_assert_eq!(
            c.mw.len(),
            nk * nt,
            "the static clip's weight track is keys x the file's target count"
        );
        let base = format!("{}_c{}", m.name, ci);
        let mut t_cells = Vec::with_capacity(nk);
        for &t in &c.times {
            let q = quant_fix(t as f64, 65536)
                .map_err(|e| format!("line {}: mesh '{}': {}", m.line, m.name, e))?;
            t_cells.push(q);
        }
        let mut mwt_cells = Vec::with_capacity(nk * nt);
        for &w in &c.mw {
            mwt_cells.push((w as f64 * 256.0).round() as i32);
        }
        clip_tags.push(format!(
            "c{} {} keys{} (mw track {}c/key)",
            ci,
            nk,
            c.name
                .as_ref()
                .map(|n| format!(" '{}'", n))
                .unwrap_or_default(),
            nt
        ));
        clip_cells_list.push((format!("{}_t", base), t_cells));
        clip_cells_list.push((format!("{}_mw", base), mwt_cells));
    }
    let clips_txt = if clip_tags.is_empty() {
        "none".to_string()
    } else {
        clip_tags.join(", ")
    };
    let names = [
        m.name.clone(),
        format!("{}_idx", m.name),
        format!("{}_mw", m.name),
    ];
    let delta_names = morph_tags
        .iter()
        .map(|t| format!("{}_{}", m.name, t))
        .collect::<Vec<_>>()
        .join(", ");
    let mut row = format!(
        "'{}' <- {} (MORPH v57: {} verts / {} tris / {} targets; {} 3c/v Q-scale, {} u32 3c/t int cells, {} 3c/v Q-scale deltas, {} 1c/t Q0.8-of-256; CLIPS(v60): {}; scale {}; baked v6)",
        m.name, m.path, nv, ni / 3, nt, names[0], names[1], delta_names, names[2], clips_txt, scale_q8 as f64 / 256.0,
    );
    for n in &g.notes {
        row.push_str("; ");
        row.push_str(n);
    }
    rows.push(("mesh".to_string(), row));
    let mut arrays = vec![
        (names[0].clone(), verts_cells),
        (names[1].clone(), idx_cells),
    ];
    arrays.extend(morph_cells_list);
    arrays.extend(clip_cells_list);
    Ok((rows, arrays))
}

// ============================================================================
// v23.2 STRUCTS — user records, lowered to flattened transparent-memory
// fields BEFORE the checker runs. The checker/codegen/VM/wire-format never
// see a struct; a struct costs exactly its fields' bytes and nothing else.
// ============================================================================
//
//     struct Vec3 { x: fixed  y: fixed  z: fixed }
//     global { v: Vec3   arr Vec3[64] path }
//     entity Ship { pos: Vec3 }
//
// flattens to:
//     global { v.x: fixed  v.y: fixed  v.z: fixed }
//     global { arr fixed[64] "path.x"  arr fixed[64] "path.y" ... }
//     entity Ship { "pos.x": fixed  "pos.y": fixed  "pos.z": fixed }
//
// and every access rewrites:
//     v.x            -> Ident("v.x")
//     path[i].y      -> Index(Ident("path.y"), i)
//     s.pos.z        -> Field(Ident(s), "pos.z")
//     v2 = v         -> one scalar assignment per field (record copy)
//     path[i] = v    -> per-field element copy
//
// Dotted names CANNOT collide with user identifiers ('.' is not an ident
// character), so the flattening is unambiguous by construction. Locals that
// shadow a struct global suppress the rewrite (sequential let-rebind
// semantics — the checker then reports the access against the local's type,
// exactly what the unlowered program would have meant).

use std::collections::{HashMap, HashSet};

struct StructTable {
    /// struct name -> ordered field (name, ty) list
    fields: HashMap<String, Vec<(String, Ty)>>,
    /// struct-global instances: instance name -> struct name
    ginst: HashMap<String, String>,
    /// struct arrays: array name -> (struct name, dims)
    garr: HashMap<String, (String, Vec<u32>)>,
    /// struct-typed entity fields: (entity name, field name) -> struct name
    efield: HashMap<(String, String), String>,
    /// struct-typed entity ARRAYS: (entity name, arr name) -> (struct, dims)
    earr: HashMap<(String, String), (String, Vec<u32>)>,
}

impl StructTable {
    fn field_types(&self, sname: &str) -> Option<&Vec<(String, Ty)>> {
        self.fields.get(sname)
    }
}

pub fn lower_structs(prog: &mut Program) -> Result<Vec<(String, String)>, String> {
    if prog.structs.is_empty() { return Ok(vec![]); }

    // ---- validate + tabulate the declarations ----
    let mut table = StructTable {
        fields: HashMap::new(),
        ginst: HashMap::new(),
        garr: HashMap::new(),
        efield: HashMap::new(),
        earr: HashMap::new(),
    };
    for sd in &prog.structs {
        let flds: Vec<(String, Ty)> = sd.fields.iter().map(|f| (f.name.clone(), f.ty.clone())).collect();
        table.fields.insert(sd.name.clone(), flds);
    }
    // struct field defaults stay usable: flattened globals keep their
    // FieldDecl defaults (per scalar field), arrays start zeroed as always.

    // pools: struct-typed pool fields are rejected (v1: flatten manually)
    for p in &prog.pools {
        for f in &p.fields {
            if matches!(f.ty, Ty::Struct(_)) {
                return Err(format!("line {}: pool '{}' field '{}': structs in pools are not supported yet — declare the scalar fields directly", p.line, p.name, f.name));
            }
        }
    }

    // ---- flatten struct-typed GLOBALS ----
    let mut new_globals: Vec<FieldDecl> = Vec::new();
    for g in prog.globals.drain(..) {
        if let Ty::Struct(sname) = &g.ty {
            if g.default_int.is_some() || g.default_fix.is_some() || g.default_bool.is_some() {
                return Err(format!("struct global '{}' cannot have an initializer — assign its fields in init()", g.name));
            }
            let flds = table.field_types(sname)
                .ok_or_else(|| format!("global '{}': unknown struct '{}'", g.name, sname))?;
            for (fname, fty) in flds {
                new_globals.push(FieldDecl {
                    name: format!("{}.{}", g.name, fname),
                    ty: fty.clone(),
                    default_int: None, default_fix: None, default_bool: None,
                    cold: g.cold,
                    private: false, // v53: struct lowering runs after the scope pass
                });
            }
            table.ginst.insert(g.name, sname.clone());
        } else {
            new_globals.push(g);
        }
    }
    prog.globals = new_globals;

    // ---- flatten struct-typed GLOBAL ARRAYS ----
    let mut new_garrs: Vec<ArrDecl> = Vec::new();
    for a in prog.garrs.drain(..) {
        if let Ty::Struct(sname) = &a.elem {
            let flds = table.field_types(sname)
                .ok_or_else(|| format!("line {}: array '{}': unknown struct '{}'", a.line, a.name, sname))?;
            for (fname, fty) in flds {
                new_garrs.push(ArrDecl {
                    name: format!("{}.{}", a.name, fname),
                    elem: fty.clone(),
                    cap: a.cap, dims: a.dims.clone(), line: a.line,
                });
            }
            table.garr.insert(a.name, (sname.clone(), a.dims.clone()));
        } else {
            new_garrs.push(a);
        }
    }
    prog.garrs = new_garrs;

    // ---- flatten struct-typed ENTITY FIELDS + ENTITY ARRAYS ----
    for ed in prog.entities.iter_mut() {
        let mut new_fields: Vec<FieldDecl> = Vec::new();
        for f in ed.fields.drain(..) {
            if let Ty::Struct(sname) = &f.ty {
                let flds = table.field_types(sname).ok_or_else(|| {
                    format!("entity '{}' field '{}': unknown struct '{}'", ed.name, f.name, sname)
                })?;
                for (fname, fty) in flds {
                    new_fields.push(FieldDecl {
                        name: format!("{}.{}", f.name, fname),
                        ty: fty.clone(),
                        default_int: f.default_int, default_fix: f.default_fix,
                        default_bool: f.default_bool, cold: f.cold,
                        private: f.private, // v53: privacy rides the flattened field
                    });
                }
                table.efield.insert((ed.name.clone(), f.name.clone()), sname.clone());
            } else {
                new_fields.push(f);
            }
        }
        ed.fields = new_fields;

        let mut new_arrs: Vec<ArrDecl> = Vec::new();
        for a in ed.arrs.drain(..) {
            if let Ty::Struct(sname) = &a.elem {
                let flds = table.field_types(sname).ok_or_else(|| {
                    format!("line {}: entity '{}' array '{}': unknown struct '{}'", a.line, ed.name, a.name, sname)
                })?;
                for (fname, fty) in flds {
                    new_arrs.push(ArrDecl {
                        name: format!("{}.{}", a.name, fname),
                        elem: fty.clone(),
                        cap: a.cap, dims: a.dims.clone(), line: a.line,
                    });
                }
                table.earr.insert((ed.name.clone(), a.name.clone()), (sname.clone(), a.dims.clone()));
            } else {
                new_arrs.push(a);
            }
        }
        ed.arrs = new_arrs;
    }

    // ---- rewrite every fn body ----
    // Shadow suppression: params + lets that share a struct-global's name.
    let mut locals: HashSet<String> = HashSet::new();
    for f in prog.fns.iter_mut() {
        locals.clear();
        for (pn, pt) in &f.params {
            if matches!(pt, Ty::Struct(_)) {
                return Err(format!("line {}: fn '{}': struct-typed parameters are not supported yet — pass fields or use a global", f.line, f.name));
            }
            locals.insert(pn.clone());
        }
        let body = std::mem::take(&mut f.body);
        f.body = lower_block(body, &mut table, &mut locals)?;
    }

    prog.structs.clear();
    Ok(vec![("structs".to_string(), format!("lowered {} struct declarations to flat fields", table.fields.len()))])
}

// ---------------- expression lowering ----------------


/// Rewrite an expression's struct accesses. Returns Err for value-position
/// uses of whole structs (they don't produce values — fields do).
fn lower_expr(e: &mut Expr, t: &StructTable, locals: &HashSet<String>) -> Result<(), String> {
    match e {
        Expr::Spawn(_, inits) => {
            for (_, a) in inits {
                lower_expr(a, t, locals)?;
            }
            Ok(())
        }
        Expr::Field(base, fname) => {
            // PATTERN 1: `v.f` — struct global instance (not shadowed).
            if let Expr::Ident(v) = &**base {
                if !locals.contains(v) {
                    if let Some(sname) = t.ginst.get(v) {
                        let flds = t.field_types(sname).unwrap();
                        if !flds.iter().any(|(n, _)| n == fname) {
                            return Err(format!("struct '{}' has no field '{}' (fields: {})",
                                sname, fname, flds.iter().map(|(n, _)| n.as_str()).collect::<Vec<_>>().join(", ")));
                        }
                        *e = Expr::Ident(format!("{}.{}", v, fname));
                        return Ok(());
                    }
                }
            }
            // PATTERN 2: `path[i].f` — struct array element (1-D).
            if let Expr::Index(arr, idx) = &**base {
                if let Expr::Ident(a) = &**arr {
                    if t.garr.contains_key(a) && !locals.contains(a) {
                        let sname = t.garr[a].0.clone();
                        let flds = t.field_types(&sname).unwrap();
                        if !flds.iter().any(|(n, _)| n == fname) {
                            return Err(format!("struct '{}' has no field '{}'", sname, fname));
                        }
                        let mut flat_idx = (**idx).clone();
                        lower_expr(&mut flat_idx, t, locals)?;
                        *e = Expr::Index(Box::new(Expr::Ident(format!("{}.{}", a, fname))), Box::new(flat_idx));
                        return Ok(());
                    }
                }
            }
            // PATTERN 2D: `grid[i][j].f` — struct array element (2-D grid).
            if let Expr::Index(arr2, idx2) = &**base {
                if let Expr::Index(arr1, idx1) = &**arr2 {
                    if let Expr::Ident(a) = &**arr1 {
                        if t.garr.contains_key(a) && !locals.contains(a)
                            && t.garr[a].1.len() == 2 {
                                let sname = t.garr[a].0.clone();
                                let flds = t.field_types(&sname).unwrap();
                                if !flds.iter().any(|(n, _)| n == fname) {
                                    return Err(format!("struct '{}' has no field '{}'", sname, fname));
                                }
                                let mut i1 = (**idx1).clone();
                                let mut i2 = (**idx2).clone();
                                lower_expr(&mut i1, t, locals)?;
                                lower_expr(&mut i2, t, locals)?;
                                let inner = Expr::Index(Box::new(Expr::Ident(format!("{}.{}", a, fname))), Box::new(i1));
                                *e = Expr::Index(Box::new(inner), Box::new(i2));
                                return Ok(());
                            }
                    }
                }
            }
            // PATTERN 3: `d.pos.f` — struct-typed ENTITY field. Any entity
            // that owns a struct field named `pos` qualifies; a non-struct
            // `pos` would have been ill-typed before this pass anyway, so
            // the blanket rewrite only ever moves WHERE the error fires.
            if let Expr::Field(inner, sname) = &**base {
                if matches!(&**inner, Expr::Ident(_))
                    && t.efield.keys().any(|(_, f)| f == sname) {
                        *e = Expr::Field((*inner).clone(), format!("{}.{}", sname, fname));
                        return Ok(());
                    }
            }
            // PATTERN 4: `d.path[i].f` — struct-typed ENTITY array element.
            if let Expr::Index(arr, idx) = &**base {
                if let Expr::Field(inner, sname) = &**arr {
                    if matches!(&**inner, Expr::Ident(_))
                        && t.earr.keys().any(|(_, f)| f == sname) {
                            let mut flat_idx = (**idx).clone();
                            lower_expr(&mut flat_idx, t, locals)?;
                            *e = Expr::Index(
                                Box::new(Expr::Field((*inner).clone(), format!("{}.{}", sname, fname))),
                                Box::new(flat_idx),
                            );
                            return Ok(());
                        }
                }
            }
            // none of the struct patterns: ordinary field access — recurse.
            lower_expr(base, t, locals)
        }
        Expr::Index(a, idx) => {
            // whole-struct VALUE use (`let q = path[i];`) — reject loudly.
            // (Field/Index bases of struct patterns never reach here: the
            // Field arm rewrites them before recursing.)
            if let Expr::Ident(a_name) = &**a {
                if t.garr.contains_key(a_name) && !locals.contains(a_name) {
                    return Err(format!("array '{}' holds structs, which do not produce values — read a field ('{}[i].x') or copy whole elements with assignment", a_name, a_name));
                }
            }
            lower_expr(a, t, locals)?;
            lower_expr(idx, t, locals)
        }
        Expr::Ident(v) => {
            // whole-struct VALUE use (`let q = v;`) — reject loudly.
            if !locals.contains(v) {
                if let Some(sname) = t.ginst.get(v) {
                    return Err(format!("struct '{}' does not produce a value — read a field ('{}.x') or assign whole records to another '{}' record", sname, v, sname));
                }
            }
            Ok(())
        }
        Expr::Unary(_, a) => lower_expr(a, t, locals),
        Expr::Binary(_, a, b) => {
            lower_expr(a, t, locals)?;
            lower_expr(b, t, locals)
        }
        Expr::Ternary(c, a, b) => {
            lower_expr(c, t, locals)?;
            lower_expr(a, t, locals)?;
            lower_expr(b, t, locals)
        }
        Expr::Call(_, args) | Expr::Intrin(_, _, args, _) => {
            for a in args.iter_mut() { lower_expr(a, t, locals)?; }
            Ok(())
        }
        Expr::IntLit(_) | Expr::FixLit(_) | Expr::F32Lit(_) | Expr::F64Lit(_)
        | Expr::I64Lit(_) | Expr::U64Lit(_)  // v54: wide-int literals
        | Expr::BoolLit(_) | Expr::Atom(_) => Ok(()),
    }
}

// ---------------- statement lowering (with record-copy rewrites) ----------------

/// Is this assignment a WHOLE-RECORD copy? Returns the (dst, src) shape:
///   * Record(Ident dst, Ident src)                v2 = v
///   * RecordElem(dst place, Ident src)            path[i] = v
///   * Record(dst place, Elem(src place))          v = path[i]
///   * RecordElem(dst, Elem(src))                  path2[j] = path[i]
enum CopyShape {
    // the dst field of each shape is matched by is_rec_ident() at lowering
    // time and consumed there; only the src rides to emission (the field is
    // kept for shape symmetry with the doc table above).
    Records(#[allow(dead_code)] Expr, Expr),
    RecordElem(#[allow(dead_code)] Expr, Expr),
    ElemRecord(#[allow(dead_code)] Expr, Expr),
    ElemElem(#[allow(dead_code)] Expr, Expr),
}

fn copy_shape(dst: &Expr, src: &Expr, t: &StructTable, locals: &HashSet<String>) -> Option<CopyShape> {
    let is_rec_ident = |e: &Expr| matches!(e, Expr::Ident(v) if t.ginst.contains_key(v) && !locals.contains(v));
    let is_rec_elem = |e: &Expr| matches!(e, Expr::Index(b, _) if matches!(&**b, Expr::Ident(a) if t.garr.contains_key(a) && !locals.contains(a)));
    match (dst, src) {
        (d, s) if is_rec_ident(d) && is_rec_ident(s) => Some(CopyShape::Records(d.clone(), s.clone())),
        (d, s) if is_rec_elem(d) && is_rec_ident(s) => Some(CopyShape::RecordElem(d.clone(), s.clone())),
        (d, s) if is_rec_ident(d) && is_rec_elem(s) => Some(CopyShape::ElemRecord(d.clone(), s.clone())),
        (d, s) if is_rec_elem(d) && is_rec_elem(s) => Some(CopyShape::ElemElem(d.clone(), s.clone())),
        _ => None,
    }
}

/// Rewrite one field access of a whole-record PLACE (ident or element).
fn place_field(place: &Expr, fname: &str, _t: &StructTable, _locals: &HashSet<String>) -> Result<Expr, String> {
    Ok(match place {
        Expr::Ident(v) => Expr::Ident(format!("{}.{}", v, fname)),
        Expr::Index(b, idx) => {
            let Expr::Ident(a) = &**b else { unreachable!("copy_shape validated") };
            Expr::Index(Box::new(Expr::Ident(format!("{}.{}", a, fname))), idx.clone())
        }
        _ => unreachable!("copy_shape validated"),
    })
}

fn lower_block(stmts: Vec<Stmt>, t: &mut StructTable, locals: &mut HashSet<String>) -> Result<Vec<Stmt>, String> {
    let mut out: Vec<Stmt> = Vec::with_capacity(stmts.len());
    for s in stmts {
        // unwrap At so scope updates run in source order, re-wrap on emit
        let (line, col, inner) = match s {
            Stmt::At { line, col, inner } => (line, col, *inner),
            other => (0, 0, other),
        };
        let lowered = lower_stmt(inner, t, locals, line, col)?;
        out.extend(lowered);
    }
    Ok(out)
}

fn lower_stmt(s: Stmt, t: &mut StructTable, locals: &mut HashSet<String>, line: u32, col: u32) -> Result<Vec<Stmt>, String> {
    match s {
        Stmt::Let(name, mut e) => {
            lower_expr(&mut e, t, locals)?;
            // let rebinds: a later use targets the LOCAL, so the shadow set
            // gains the name from here on (sequential semantics preserved).
            locals.insert(name.clone());
            Ok(vec![Stmt::At { line, col, inner: Box::new(Stmt::Let(name, e)) }])
        }
        Stmt::Assign(mut target, op, mut val) => {
            if op == crate::ast::AssignOp::Set {
                if let Some(shape) = copy_shape(&target, &val, t, locals) {
                    // whole-record copy: per-field expansion (a compound op
                    // on records is meaningless — fall through to the
                    // expression rewriter, which rejects value-position
                    // structs with a clean message)
                    let flds_src = match &shape {
                        CopyShape::Records(_, s) | CopyShape::RecordElem(_, s) | CopyShape::ElemRecord(_, s) | CopyShape::ElemElem(_, s) => s.clone(),
                    };
                    let _ = flds_src;
                    // determine the struct name once from the DST side
                    let sname = match &target {
                        Expr::Ident(v) if t.ginst.contains_key(v) => t.ginst[v].clone(),
                        Expr::Index(b, _) => match &**b {
                            Expr::Ident(a) if t.garr.contains_key(a) => t.garr[a].0.clone(),
                            _ => unreachable!("copy_shape validated"),
                        },
                        _ => unreachable!("copy_shape validated"),
                    };
                    let flds = t.field_types(&sname).unwrap().clone();
                    let mut out = Vec::with_capacity(flds.len());
                    for (fname, _fty) in &flds {
                        let mut dst_f = place_field(&target, fname, t, locals)?;
                        let mut src_f = place_field(&val, fname, t, locals)?;
                        lower_expr(&mut dst_f, t, locals)?;
                        lower_expr(&mut src_f, t, locals)?;
                        out.push(Stmt::At { line, col, inner: Box::new(Stmt::Assign(dst_f, crate::ast::AssignOp::Set, src_f)) });
                    }
                    return Ok(out);
                }
            }
            lower_expr(&mut target, t, locals)?;
            lower_expr(&mut val, t, locals)?;
            Ok(vec![Stmt::At { line, col, inner: Box::new(Stmt::Assign(target, op, val)) }])
        }
        Stmt::If(mut c, a, b) => {
            lower_expr(&mut c, t, locals)?;
            let a = lower_block(a, t, locals)?;
            let b = lower_block(b, t, locals)?;
            Ok(vec![Stmt::At { line, col, inner: Box::new(Stmt::If(c, a, b)) }])
        }
        Stmt::While(mut c, b) => {
            lower_expr(&mut c, t, locals)?;
            let b = lower_block(b, t, locals)?;
            Ok(vec![Stmt::At { line, col, inner: Box::new(Stmt::While(c, b)) }])
        }
        Stmt::For(v, ty, b) => {
            locals.insert(v.clone());
            let b = lower_block(b, t, locals)?;
            Ok(vec![Stmt::At { line, col, inner: Box::new(Stmt::For(v, ty, b)) }])
        }
        Stmt::ForNum(v, mut a, mut b, body) => {
            lower_expr(&mut a, t, locals)?;
            lower_expr(&mut b, t, locals)?;
            locals.insert(v.clone());
            let body = lower_block(body, t, locals)?;
            Ok(vec![Stmt::At { line, col, inner: Box::new(Stmt::ForNum(v, a, b, body)) }])
        }
        Stmt::ForMask(v, ty, m, b) => {
            locals.insert(v.clone());
            let b = lower_block(b, t, locals)?;
            Ok(vec![Stmt::At { line, col, inner: Box::new(Stmt::ForMask(v, ty, m, b)) }])
        }
        Stmt::Switch(mut scrut, arms, dflt) => {
            lower_expr(&mut scrut, t, locals)?;
            let mut new_arms = Vec::with_capacity(arms.len());
            for (labels, body) in arms {
                new_arms.push((labels, lower_block(body, t, locals)?));
            }
            let dflt = match dflt {
                Some(d) => Some(lower_block(d, t, locals)?),
                None => None,
            };
            Ok(vec![Stmt::At { line, col, inner: Box::new(Stmt::Switch(scrut, new_arms, dflt)) }])
        }
        Stmt::TryCatch { body, catch_var, catch_body } => {
            let body = lower_block(body, t, locals)?;
            locals.insert(catch_var.clone());
            let catch_body = lower_block(catch_body, t, locals)?;
            Ok(vec![Stmt::At { line, col, inner: Box::new(Stmt::TryCatch { body, catch_var, catch_body }) }])
        }
        Stmt::Spawn(ty, mut inits) => {
            // struct-typed spawn inits are rejected (set flattened fields
            // after spawn); everything else rewrites normally
            for (_fname, e) in inits.iter_mut() {
                let mut e2 = e.clone();
                lower_expr(&mut e2, t, locals)?;
                *e = e2;
            }
            Ok(vec![Stmt::At { line, col, inner: Box::new(Stmt::Spawn(ty, inits)) }])
        }
        Stmt::State(name, b) => {
            let b = lower_block(b, t, locals)?;
            Ok(vec![Stmt::At { line, col, inner: Box::new(Stmt::State(name, b)) }])
        }
        mut other => {
            // remaining statement shapes: rewrite their expressions in place
            lower_stmt_exprs(&mut other, t, locals)?;
            Ok(vec![if line == 0 && col == 0 { other } else { Stmt::At { line, col, inner: Box::new(other) } }])
        }
    }
}

/// Rewrite the expressions of statements not covered by lower_stmt's
/// structural arms (draw/cam/rig/collections/...). Any variant carrying
/// Exprs gets them rewritten; the rest pass through.
fn lower_stmt_exprs(s: &mut Stmt, t: &StructTable, locals: &HashSet<String>) -> Result<(), String> {
    match s {
        Stmt::Kill(e) | Stmt::PoolRemove(e) | Stmt::Wait(e) | Stmt::Throw(e) => lower_expr(e, t, locals),
        Stmt::Cam3(a, b, c, d, e) => {
            for x in [a, b, c, d, e] { lower_expr(x, t, locals)?; }
            Ok(())
        }
        Stmt::Draw3d { n, x, y, z, yaw, rgba, .. } => {
            for x2 in [n, x, y, z, yaw, rgba] { lower_expr(x2, t, locals)?; }
            Ok(())
        }
        Stmt::Draw3DI { nv, ni, x, y, z, yaw, rgba, .. } => {
            for x2 in [nv, ni, x, y, z, yaw, rgba] { lower_expr(x2, t, locals)?; }
            Ok(())
        }
        Stmt::Draw3DIT { nv, ni, x, y, z, yaw, tex, rgba, .. } => {
            for x2 in [nv, ni, x, y, z, yaw, tex, rgba] { lower_expr(x2, t, locals)?; }
            Ok(())
        }
        Stmt::QuatAA { off, ax, ay, az, ang, .. } => {
            for x in [off, ax, ay, az, ang] { lower_expr(x, t, locals)?; }
            Ok(())
        }
        Stmt::QMul { doff, aoff, boff, .. } | Stmt::M4Mul { doff, aoff, boff, .. } => {
            for x in [doff, aoff, boff] { lower_expr(x, t, locals)?; }
            Ok(())
        }
        Stmt::RotorMul { doff, aoff, boff, .. } => {
            for x in [doff, aoff, boff] { lower_expr(x, t, locals)?; }
            Ok(())
        }
        Stmt::RotorPt { doff, qoff, x, y, z, .. } | Stmt::RotorNrm { doff, qoff, x, y, z, .. } => {
            for e in [doff, qoff, x, y, z] { lower_expr(e, t, locals)?; }
            Ok(())
        }
        Stmt::M4QT { moff, qoff, tx, ty, tz, .. } => {
            for x in [moff, qoff, tx, ty, tz] { lower_expr(x, t, locals)?; }
            Ok(())
        }
        Stmt::SkinV { voff, moff, x, y, z, .. } => {
            for x in [voff, moff, x, y, z] { lower_expr(x, t, locals)?; }
            Ok(())
        }
        Stmt::M4Look { moff, ex, ey, ez, tx, ty, tz, .. } => {
            for x in [moff, ex, ey, ez, tx, ty, tz] { lower_expr(x, t, locals)?; }
            Ok(())
        }
        Stmt::Camera(a, b) | Stmt::Save(a, b) => {
            lower_expr(a, t, locals)?;
            lower_expr(b, t, locals)
        }
        Stmt::Draw(_, a, b, c, d, e) => {
            for x in [a, b, c, d, e] { lower_expr(x, t, locals)?; }
            Ok(())
        }
        Stmt::DrawText(_, a, b, c) => {
            for x in [a, b, c] { lower_expr(x, t, locals)?; }
            Ok(())
        }
        Stmt::AudioReset => Ok(()),
        Stmt::AudioListener(args) => {
            for e in args { lower_expr(e, t, locals)?; }
            Ok(())
        }
        Stmt::LightRadius(v) | Stmt::ShadowPcss(v) | Stmt::ShadowCasters(v) => lower_expr(v, t, locals),
        Stmt::AudioLoad { id, off, len, rate, .. } => {
            for e in [id, off, len, rate] { lower_expr(e, t, locals)?; }
            Ok(())
        }
        Stmt::AudioStop(v) => lower_expr(v, t, locals),
        Stmt::AudioGain(v, g) => {
            lower_expr(v, t, locals)?;
            lower_expr(g, t, locals)
        }
        Stmt::AudioMix(n) => lower_expr(n, t, locals),
        Stmt::StrSet(id, src) | Stmt::StrAppend(id, src) => {
            lower_expr(id, t, locals)?;
            if let StrSource::Arr(_, off, len) = src {
                lower_expr(off, t, locals)?;
                lower_expr(len, t, locals)?;
            }
            Ok(())
        }
        Stmt::StrClear(id) => lower_expr(id, t, locals),
        Stmt::StrInt(id, v, slot, width) => {
            for e in [id, v, slot, width] { lower_expr(e, t, locals)?; }
            Ok(())
        }
        Stmt::DrawNum(a, b, c, d) => {
            for x in [a, b, c, d] { lower_expr(x, t, locals)?; }
            Ok(())
        }
        Stmt::DrawNumZ(a, _, b, c, d) => {
            for x in [a, b, c, d] { lower_expr(x, t, locals)?; }
            Ok(())
        }
        Stmt::CallStmt(_, args) => {
            for a in args.iter_mut() { lower_expr(a, t, locals)?; }
            Ok(())
        }
        Stmt::CallTable(_, k, _) => lower_expr(k, t, locals),
        Stmt::Return(Some(e)) => lower_expr(e, t, locals),
        Stmt::MapPut(_, k, v) => {
            lower_expr(k, t, locals)?;
            lower_expr(v, t, locals)
        }
        Stmt::MapDel(_, k) => lower_expr(k, t, locals),
        Stmt::QPush(_, v) | Stmt::SPush(_, v) | Stmt::AFill(_, v) | Stmt::AShuf(_, v) => lower_expr(v, t, locals),
        Stmt::ACopy(_, _, n) => lower_expr(n, t, locals),
        _ => Ok(()),
    }
}

// ============================================================================
// v20 MIXINS — C++ composition / Unity component analog
// ============================================================================

/// Splice `mixin` field groups into the entities that `use` them.
/// Composition is compile-time only: after this pass no mixin, no `use`
/// remains — the checker, SoA packer and codegen see one flat field list
/// (zero runtime bytes, zero layout surprises). Mixins may compose other
/// mixins; cycles and duplicate field names are loud build errors.
fn apply_mixins(prog: &mut Program) -> Result<Vec<(String, String)>, String> {
    if prog.mixins.is_empty() {
        return Ok(Vec::new());
    }
    // 1. resolve mixin-uses-mixin chains (memoized, cycle-checked).
    let n = prog.mixins.len();
    let mut resolved: Vec<Option<Vec<FieldDecl>>> = vec![None; n];
    for i in 0..n {
        resolve_mixin(prog, i, &mut resolved, &mut Vec::new())?;
    }
    // 2. splice into entities: use-order fields first, then the entity's
    //    own fields (matches reading order). Duplicates are errors — a
    //    mixin is a composition, not an override (that's `from:` prefabs).
    let mut rows = Vec::new();
    for ei in 0..prog.entities.len() {
        if prog.entities[ei].uses.is_empty() {
            continue;
        }
        let uses = prog.entities[ei].uses.clone();
        let mut merged: Vec<FieldDecl> = Vec::new();
        let mut sources: Vec<String> = Vec::new();
        for uname in &uses {
            let mi = prog.mixins.iter().position(|m| &m.name == uname).ok_or_else(|| {
                format!("entity '{}': unknown mixin '{}' (declared later is fine, missing is not)",
                        prog.entities[ei].name, uname)
            })?;
            for f in resolved[mi].clone().unwrap_or_default() {
                if merged.iter().any(|m| m.name == f.name) {
                    return Err(format!(
                        "entity '{}': field '{}' is provided twice by mixins ({}) — composition must be disjoint",
                        prog.entities[ei].name, f.name, uses.join(", ")));
                }
                merged.push(f);
            }
            sources.push(uname.clone());
        }
        for f in prog.entities[ei].fields.clone() {
            if merged.iter().any(|m| m.name == f.name) {
                return Err(format!(
                    "entity '{}': field '{}' already provided by mixin(s) {} — rename it or drop it from the mixin",
                    prog.entities[ei].name, f.name, sources.join(", ")));
            }
            merged.push(f);
        }
        rows.push((
            format!("mixin {}", prog.entities[ei].name),
            format!("{} fields from [{}] — composed away, 0 runtime bytes",
                    merged.len(), sources.join(", ")),
        ));
        prog.entities[ei].fields = merged;
        prog.entities[ei].uses.clear();
    }
    prog.mixins.clear();
    Ok(rows)
}

fn resolve_mixin(
    prog: &Program,
    i: usize,
    memo: &mut Vec<Option<Vec<FieldDecl>>>,
    visiting: &mut Vec<usize>,
) -> Result<Vec<FieldDecl>, String> {
    if let Some(r) = &memo[i] {
        return Ok(r.clone());
    }
    if visiting.contains(&i) {
        return Err(format!("mixin '{}': composes itself (cycle)", prog.mixins[i].name));
    }
    visiting.push(i);
    let mut fields: Vec<FieldDecl> = Vec::new();
    for uname in prog.mixins[i].uses.clone() {
        let mi = prog.mixins.iter().position(|m| m.name == uname).ok_or_else(|| {
            format!("mixin '{}': unknown mixin '{}'", prog.mixins[i].name, uname)
        })?;
        for f in resolve_mixin(prog, mi, memo, visiting)? {
            if fields.iter().any(|x| x.name == f.name) {
                return Err(format!("mixin '{}': field '{}' provided twice", prog.mixins[i].name, f.name));
            }
            fields.push(f);
        }
    }
    visiting.pop();
    for f in prog.mixins[i].fields.clone() {
        if fields.iter().any(|x| x.name == f.name) {
            return Err(format!("mixin '{}': field '{}' provided twice", prog.mixins[i].name, f.name));
        }
        fields.push(f);
    }
    memo[i] = Some(fields.clone());
    Ok(fields)
}

// ============================================================================
// 1. PREFAB INHERITANCE
// ============================================================================

fn resolve_prefabs(prog: &mut Program) -> Result<Vec<(String, String)>, String> {
    let n = prog.entities.len();
    let mut resolved: Vec<Option<(Vec<FieldDecl>, Vec<ArrDecl>, Option<String>)>> = vec![None; n];
    let mut visiting: Vec<usize> = Vec::new();

    for i in 0..n {
        resolve_one(prog, i, &mut resolved, &mut visiting)?;
    }
    // write the merged forms back (from: cleared — nothing downstream sees it)
    let mut rows = Vec::new();
    for (i, r) in resolved.into_iter().enumerate() {
        if let Some((fields, arrs, fsm)) = r {
            if prog.entities[i].from.is_none() {
                continue; // not a prefab (no parent): nothing to report
            }
            let parent = prog.entities[i].from.clone().unwrap_or_default();
            prog.entities[i].fields = fields;
            prog.entities[i].arrs = arrs;
            prog.entities[i].fsm = fsm;
            prog.entities[i].from = None;
            rows.push((
                format!("prefab {}", prog.entities[i].name),
                format!(
                    "{} fields merged from '{}' — inheritance compiled away, 0 runtime bytes",
                    prog.entities[i].fields.len(),
                    parent
                ),
            ));
        }
    }
    Ok(rows)
}

fn resolve_one(
    prog: &mut Program,
    i: usize,
    memo: &mut Vec<Option<(Vec<FieldDecl>, Vec<ArrDecl>, Option<String>)>>,
    visiting: &mut Vec<usize>,
) -> Result<(Vec<FieldDecl>, Vec<ArrDecl>, Option<String>), String> {
    if let Some(r) = &memo[i] {
        return Ok(r.clone());
    }
    let parent_name = prog.entities[i].from.clone();
    let (fields, arrs, fsm) = match parent_name {
        None => (
            prog.entities[i].fields.clone(),
            prog.entities[i].arrs.clone(),
            prog.entities[i].fsm.clone(),
        ),
        Some(pname) => {
            if visiting.contains(&i) {
                return Err(format!(
                    "prefab cycle: entity '{}' inherits through itself",
                    prog.entities[i].name
                ));
            }
            let pi = prog.entities.iter().position(|e| e.name == pname).ok_or_else(|| {
                format!(
                    "entity '{}': unknown prefab parent '{}' (declared later is fine, missing is not)",
                    prog.entities[i].name, pname
                )
            })?;
            visiting.push(i);
            let (mut merged, mut merged_arrs, pfsm) = resolve_one(prog, pi, memo, visiting)?;
            visiting.pop();
            // child fields: same-name = default override (type must match),
            // new names append in child order.
            for f in prog.entities[i].fields.clone() {
                if let Some(p) = merged.iter_mut().find(|p| p.name == f.name) {
                    if std::mem::discriminant(&p.ty) != std::mem::discriminant(&f.ty)
                        || p.ty != f.ty
                    {
                        return Err(format!(
                            "entity '{}': field '{}' must keep parent type {:?} (got {:?})",
                            prog.entities[i].name, f.name, p.ty, f.ty
                        ));
                    }
                    *p = f;
                } else {
                    merged.push(f);
                }
            }
            // v11 ARRAYS: prefab inheritance merges arrays the same way —
            // same (name, elem, cap) = redeclaration is fine, anything else
            // that clashes is a build error (arrays have no defaults to
            // override: capacity IS the type).
            for a in prog.entities[i].arrs.clone() {
                if let Some(p) = merged_arrs.iter_mut().find(|p| p.name == a.name) {
                    if p.elem != a.elem || p.cap != a.cap {
                        return Err(format!(
                            "entity '{}': array '{}' must keep parent type/capacity {:?}[{}] (got {:?}[{}])",
                            prog.entities[i].name, a.name, p.elem, p.cap, a.elem, a.cap
                        ));
                    }
                } else {
                    merged_arrs.push(a);
                }
            }
            (merged, merged_arrs, prog.entities[i].fsm.clone().or(pfsm))
        }
    };
    memo[i] = Some((fields.clone(), arrs.clone(), fsm.clone()));
    Ok((fields, arrs, fsm))
}

// ============================================================================
// 2. DECLARATIVE PARTICLES
// ============================================================================

fn width_for(v: u32) -> u8 {
    let mut w: u8 = 4;
    while w < 16 && (v as u64) >= (1u64 << w) {
        w += 1;
    }
    w
}

fn lower_particles(prog: &mut Program, atom_names: &[String]) -> Result<Vec<(String, String)>, String> {
    let mut rows: Vec<(String, String)> = Vec::new();
    if prog.particles.is_empty() {
        return Ok(rows);
    }
    let mut decls: Vec<(ParticleDecl, String)> = Vec::new();
    for pd in &prog.particles {
        let name = atom_names
            .get(pd.atom as usize)
            .cloned()
            .ok_or_else(|| format!("particles: unknown atom #{}", pd.atom))?;
        if prog.entities.iter().any(|e| e.name == name) {
            return Err(format!(
                "particles #{}: entity '{}' already exists — rename the particle atom",
                name, name
            ));
        }
        decls.push((pd.clone(), name));
    }

    for (pd, name) in decls {
        let f = |s: &str| format!("{}_{}", name, s); // field namer: boomfx_x ...
        let fx = f("x");
        let fy = f("y");
        let fvx = f("vx");
        let fvy = f("vy");
        let ft = f("t");

        // ---- entity: x/y/vx/vy fixed + ttl countdown ----
        prog.entities.push(EntityDecl {
            parent: None,
            name: name.clone(),
            fields: vec![
                FieldDecl { name: fx.clone(), ty: Ty::Fixed, default_int: None, default_fix: Some(0), default_bool: None, cold: false, private: false },
                FieldDecl { name: fy.clone(), ty: Ty::Fixed, default_int: None, default_fix: Some(0), default_bool: None, cold: false, private: false },
                FieldDecl { name: fvx.clone(), ty: Ty::Fixed, default_int: None, default_fix: Some(0), default_bool: None, cold: false, private: false },
                FieldDecl { name: fvy.clone(), ty: Ty::Fixed, default_int: None, default_fix: Some(0), default_bool: None, cold: false, private: false },
                FieldDecl {
                    name: ft.clone(),
                    ty: Ty::UInt(width_for(pd.life)),
                    default_int: Some(pd.life as i64),
                    default_fix: None,
                    default_bool: None,
                    cold: false,
                    private: false,
                },
            ],
            fsm: None,
            from: None,
            max_live_override: Some(pd.cap),
            arrs: Vec::new(),
            uses: Vec::new(), body: None,
        });

        // ---- emit_<name>(ex, ey): burst spawns, deterministic LCG angle ----
        // let i = 0; while (i < burst) {
        //     let a  = rand(4096);
        //     let sp = speed * (256 - rand(jitter));   // Q8: exact speed at jitter 0
        //     spawn <name> { x: ex, y: ey, vx: sin(ang(a))*sp, vy: cos(ang(a))*sp, t: life };
        //     i += 1;
        // }
        let mut loop_body = vec![
            Stmt::Let("a".into(), Expr::Call("rand".into(), vec![Expr::IntLit(4096)])),
            Stmt::Let(
                "sp".into(),
                Expr::Binary(
                    BinOp::Mul,
                    Box::new(Expr::FixLit(pd.speed_fix)),
                    Box::new(Expr::Binary(
                        BinOp::Sub,
                        Box::new(Expr::IntLit(256)),
                        Box::new(Expr::Call("rand".into(), vec![Expr::IntLit(pd.jitter_q8)])),
                    )),
                ),
            ),
            Stmt::Spawn(
                name.clone(),
                vec![
                    (fx.clone(), Expr::Ident("ex".into())),
                    (fy.clone(), Expr::Ident("ey".into())),
                    (
                        fvx.clone(),
                        Expr::Binary(
                            BinOp::Mul,
                            Box::new(Expr::Call(
                                "sin".into(),
                                vec![Expr::Call("ang".into(), vec![Expr::Ident("a".into())])],
                            )),
                            Box::new(Expr::Ident("sp".into())),
                        ),
                    ),
                    (
                        fvy.clone(),
                        Expr::Binary(
                            BinOp::Mul,
                            Box::new(Expr::Call(
                                "cos".into(),
                                vec![Expr::Call("ang".into(), vec![Expr::Ident("a".into())])],
                            )),
                            Box::new(Expr::Ident("sp".into())),
                        ),
                    ),
                    (ft.clone(), Expr::IntLit(pd.life)),
                ],
            ),
            Stmt::Assign(Expr::Ident("i".into()), AssignOp::Add, Expr::IntLit(1)),
        ];
        // jitter: 0 lowers to no rand call at all (constant speed, less code)
        if pd.jitter_q8 == 0 {
            loop_body[1] = Stmt::Let("sp".into(), Expr::FixLit(pd.speed_fix));
        }
        prog.fns.push(FnDecl {
            name: format!("emit_{}", name),
            params: vec![("ex".into(), Ty::Fixed), ("ey".into(), Ty::Fixed)],
            body: vec![
                Stmt::Let("i".into(), Expr::IntLit(0)),
                Stmt::While(
                    Expr::Binary(BinOp::Lt, Box::new(Expr::Ident("i".into())), Box::new(Expr::IntLit(pd.burst))),
                    loop_body,
                ),
                Stmt::Return(None),
            ],
            line: 0, every: None, math: false,
        });

        // ---- update(e: name): drag -> gravity -> ttl -> kill ----
        let ef = |s: &str| Expr::Field(Box::new(Expr::Ident("e".into())), s.to_string());
        let mut body: Vec<Stmt> = Vec::new();
        if pd.drag_q8 != 256 {
            // vx *= drag (Q8 multiply — exact no-op at 256, skipped above)
            body.push(Stmt::Assign(
                ef(&fvx),
                AssignOp::Set,
                Expr::Binary(BinOp::Mul, Box::new(ef(&fvx)), Box::new(Expr::IntLit(pd.drag_q8))),
            ));
            let vy = Expr::Binary(BinOp::Mul, Box::new(ef(&fvy)), Box::new(Expr::IntLit(pd.drag_q8)));
            body.push(Stmt::Assign(
                ef(&fvy),
                AssignOp::Set,
                if pd.grav_fix != 0 {
                    Expr::Binary(BinOp::Add, Box::new(vy), Box::new(Expr::FixLit(pd.grav_fix)))
                } else {
                    vy
                },
            ));
        } else if pd.grav_fix != 0 {
            body.push(Stmt::Assign(ef(&fvy), AssignOp::Add, Expr::FixLit(pd.grav_fix)));
        }
        body.push(Stmt::Assign(ef(&ft), AssignOp::Sub, Expr::IntLit(1)));
        body.push(Stmt::If(
            Expr::Binary(BinOp::Eq, Box::new(ef(&ft)), Box::new(Expr::IntLit(0))),
            vec![Stmt::Kill(Expr::Ident("e".into()))],
            vec![],
        ));
        prog.fns.push(FnDecl {
            name: "update".into(),
            params: vec![("e".into(), Ty::Entity(name.clone()))],
            body,
            line: 0, every: None,
            math: false,
        });

        // ---- draw(e: name): sprite, ttl-driven scale + alpha fade ----
        // draw(#sprite, e.x, e.y, ang(0), scale, color | ((t*255)/life)<<24)
        // scale MUST be a FIXED-typed expr: (t * 1.0) / life lowers to
        // mulF(t,256)=t then divF(t,life) = t*256/life Q8 — an int-typed
        // form would get an extra I2F (x256) from the int->fixed widening.
        let scale: Expr = if pd.fade {
            Expr::Binary(
                BinOp::Div,
                Box::new(Expr::Binary(
                    BinOp::Mul,
                    Box::new(ef(&ft)),
                    Box::new(Expr::FixLit(256)),
                )),
                Box::new(Expr::IntLit(pd.life)),
            )
        } else {
            Expr::FixLit(256)
        };
        let rgba: Expr = if pd.fade {
            Expr::Binary(
                BinOp::Or,
                Box::new(Expr::IntLit(pd.color)),
                Box::new(Expr::Binary(
                    BinOp::Shl,
                    Box::new(Expr::Binary(
                        BinOp::Div,
                        Box::new(Expr::Binary(
                            BinOp::Mul,
                            Box::new(ef(&ft)),
                            Box::new(Expr::IntLit(255)),
                        )),
                        Box::new(Expr::IntLit(pd.life)),
                    )),
                    Box::new(Expr::IntLit(24)),
                )),
            )
        } else {
            Expr::IntLit(pd.color | 0xFF000000)
        };
        prog.fns.push(FnDecl {
            name: "draw".into(),
            params: vec![("e".into(), Ty::Entity(name.clone()))],
            body: vec![Stmt::Draw(
                pd.sprite,
                ef(&fx),
                ef(&fy),
                Expr::Call("ang".into(), vec![Expr::IntLit(0)]),
                scale,
                rgba,
            )],
            line: 0, every: None,
            math: false,
        });
        rows.push((
            format!("particles #{}", name),
            format!(
                "{} slots, burst {}, life {}f — entity + emit/update/draw synthesized (drag {:.2}, grav {:.2}); 0 runtime bytes, 0 new opcodes",
                pd.cap, pd.burst, pd.life,
                pd.drag_q8 as f32 / 256.0,
                pd.grav_fix as f32 / 256.0
            ),
        ));
    }
    Ok(rows)
}

#[cfg(test)]
mod tests {
    use super::*;

    fn field(name: &str, ty: Ty, fix: i32) -> FieldDecl {
        FieldDecl { name: name.into(), ty, default_int: None, default_fix: Some(fix), default_bool: None, cold: false, private: false }
    }

    fn prog_with(entities: Vec<EntityDecl>) -> Program {
        Program { entities, ..Default::default() }
    }

    /// Child inherits every parent field; overrides swap defaults; new
    /// fields append; `from` is cleared so downstream sees flat entities.
    #[test]
    fn prefab_inherits_overrides_and_appends() {
        let mut p = prog_with(vec![
            EntityDecl {
                parent: None,
                name: "Drone".into(),
                fields: vec![field("x", Ty::Fixed, 0), field("hp", Ty::UInt(4), 3)],
                fsm: None, from: None, max_live_override: None, arrs: Vec::new(), uses: Vec::new(), body: None,
            },
            EntityDecl {
                parent: None,
                name: "FastDrone".into(),
                fields: vec![field("hp", Ty::UInt(4), 1), field("boost", Ty::Fixed, 128)],
                fsm: None,
                from: Some("Drone".into()),
                max_live_override: None,
                arrs: Vec::new(), uses: Vec::new(),
                body: None,
            },
        ]);
        let rows = expand(&mut p, &[], ".").unwrap();
        assert_eq!(rows.len(), 1, "one prefab row reported");
        let fd = &p.entities[1];
        assert!(fd.from.is_none(), "inheritance must be compiled away");
        assert_eq!(fd.fields.len(), 3, "x + hp + boost");
        assert_eq!(fd.fields[0].name, "x", "parent field first, parent default");
        assert_eq!(fd.fields[0].default_fix, Some(0));
        assert_eq!(fd.fields[1].name, "hp");
        assert_eq!(fd.fields[1].default_fix, Some(1), "child default overrides");
        assert_eq!(fd.fields[2].name, "boost", "new field appended");
        // parent untouched
        assert_eq!(p.entities[0].fields.len(), 2);
    }

    /// Forward references work (parent declared after the child) and unknown
    /// parents are loud build errors.
    #[test]
    fn prefab_forward_reference_and_unknown_parent() {
        let mut p = prog_with(vec![
            EntityDecl {
                parent: None,
                name: "B".into(),
                fields: vec![field("v", Ty::Fixed, 5)],
                fsm: None,
                from: Some("A".into()),
                max_live_override: None,
                arrs: Vec::new(), uses: Vec::new(),
                body: None,
            },
            EntityDecl {
                parent: None,
                name: "A".into(),
                fields: vec![field("x", Ty::Fixed, 0)],
                fsm: None, from: None, max_live_override: None, arrs: Vec::new(), uses: Vec::new(), body: None,
            },
        ]);
        expand(&mut p, &[], ".").unwrap();
        assert_eq!(p.entities[0].fields.len(), 2);
        assert_eq!(p.entities[0].fields[0].name, "x");

        let mut bad = prog_with(vec![EntityDecl {
            parent: None,
            name: "C".into(), fields: vec![], fsm: None,
            from: Some("Ghost".into()), max_live_override: None, arrs: Vec::new(), uses: Vec::new(), body: None,
        }]);
        assert!(expand(&mut bad, &[], ".").is_err(), "unknown parent must fail the build");
    }

    /// Cycles are rejected (A from B from A) — not infinite-looped.
    #[test]
    fn prefab_cycle_rejected() {
        let mut p = prog_with(vec![
            EntityDecl {
                parent: None,
                name: "A".into(), fields: vec![], fsm: None,
                from: Some("B".into()), max_live_override: None, arrs: Vec::new(), uses: Vec::new(), body: None,
            },
            EntityDecl {
                parent: None,
                name: "B".into(), fields: vec![], fsm: None,
                from: Some("A".into()), max_live_override: None, arrs: Vec::new(), uses: Vec::new(), body: None,
            },
        ]);
        assert!(expand(&mut p, &[], ".").is_err());
    }

    /// A particles decl lowers to entity + emit_ helper + update + draw;
    /// field names are atom-prefixed so they cannot collide with user
    /// fields; the ttl width fits the lifetime; the capacity override rides
    /// along for the checker.
    #[test]
    fn particles_lower_to_entity_and_fns() {
        let mut p = Program::default();
        p.particles.push(ParticleDecl {
            atom: 0,
            cap: 192,
            sprite: 3,
            life: 22,
            speed_fix: 460,
            jitter_q8: 0,
            drag_q8: 235,
            grav_fix: 32,
            burst: 12,
            color: 0xFFB040,
            fade: true,
        });
        expand(&mut p, &["boomfx".to_string()], ".").unwrap();
        assert_eq!(p.entities.len(), 1);
        let e = &p.entities[0];
        assert_eq!(e.name, "boomfx");
        assert_eq!(e.max_live_override, Some(192));
        let names: Vec<&str> = e.fields.iter().map(|f| f.name.as_str()).collect();
        assert_eq!(names, vec!["boomfx_x", "boomfx_y", "boomfx_vx", "boomfx_vy", "boomfx_t"]);
        assert_eq!(e.fields[4].default_int, Some(22), "ttl starts at life");
        assert!(e.fields[4].ty == Ty::UInt(5), "22 fits u5");
        assert_eq!(p.fns.len(), 3, "emit + update + draw");
        assert_eq!(p.fns[0].name, "emit_boomfx");
        assert_eq!(p.fns[1].name, "update");
        assert_eq!(p.fns[2].name, "draw");
        // update body: drag on vx (Q8 const), drag+grav on vy, ttl--, kill at 0
        let up = &p.fns[1].body;
        assert_eq!(up.len(), 4, "vx drag, vy drag+grav, ttl--, if/kill");
    }

    /// Duplicate entity name vs a particles atom is a loud error.
    #[test]
    fn particles_name_collision_is_loud() {
        let mut p = prog_with(vec![EntityDecl {
            parent: None,
            name: "boomfx".into(), fields: vec![], fsm: None, from: None, max_live_override: None, arrs: Vec::new(), uses: Vec::new(),
            body: None,
        }]);
        p.particles.push(ParticleDecl {
            atom: 0, cap: 64, sprite: 0, life: 10, speed_fix: 256, jitter_q8: 0,
            drag_q8: 256, grav_fix: 0, burst: 4, color: 0xFFFFFF, fade: false,
        });
        assert!(expand(&mut p, &["boomfx".to_string()], ".").is_err());
    }

    /// v47: the RIG landing — a skinned .glb import becomes FOUR global
    /// fixed arrays (verts/idx/jw/ibm) with exact Q24.8 cells and a Q0.8
    /// weight row that sums to 256; `scale` fires on skinned imports.
    #[test]
    fn skin_rig_lands_four_arrays_exact() {
        // build a minimal VALID two-joint skinned .gltf (data URI)
        let f32b = |v: &[f32]| -> Vec<u8> {
            let mut o = Vec::new();
            for x in v {
                o.extend_from_slice(&x.to_le_bytes());
            }
            o
        };
        let mut payload = f32b(&[0.0, 0.0, 0.0, 1.0, 0.0, 0.0, 1.0, 1.0, 0.0, 0.0, 1.0, 0.0]);
        payload.extend([0u16, 1, 2, 0, 2, 3].iter().flat_map(|i| i.to_le_bytes()));
        payload.extend([
            0u8, 0, 0, 0, // vert 0 -> joint 0
            0, 0, 0, 0, // vert 1 -> joint 0
            0, 1, 0, 0, // vert 2 -> the 50/50 blend pair
            1, 1, 1, 1, // vert 3 -> joint 1
        ]);
        payload.extend(f32b(&[
            1.0, 0.0, 0.0, 0.0,
            1.0, 0.0, 0.0, 0.0,
            0.5, 0.5, 0.0, 0.0,
            1.0, 0.0, 0.0, 0.0,
        ]));
        for _ in 0..2 {
            payload.extend(f32b(&[
                1.0, 0.0, 0.0, 0.0, 0.0, 1.0, 0.0, 0.0, 0.0, 0.0, 1.0, 0.0, 0.0, 0.0, 0.0, 1.0,
            ]));
        }
        const T: &[u8] =
            b"ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/";
        let mut b64 = String::new();
        for chunk in payload.chunks(3) {
            let b = [chunk[0], *chunk.get(1).unwrap_or(&0), *chunk.get(2).unwrap_or(&0)];
            let n = (b[0] as u32) << 16 | (b[1] as u32) << 8 | b[2] as u32;
            b64.push(T[(n >> 18) as usize & 63] as char);
            b64.push(T[(n >> 12) as usize & 63] as char);
            b64.push(if chunk.len() > 1 { T[(n >> 6) as usize & 63] as char } else { '=' });
            b64.push(if chunk.len() > 2 { T[n as usize & 63] as char } else { '=' });
        }
        let pos_len = 48;
        let idx_off = pos_len;
        let idx_len = 12;
        let jnt_off = 60;
        let jnt_len = 16;
        let wgt_off = 76;
        let wgt_len = 64;
        let ibm_off = 140;
        let ibm_len = 128;
        let doc = format!(
            r#"{{"asset":{{"version":"2.0"}},"nodes":[{{}},{{}}],"skins":[{{"joints":[0,1],"skeleton":0,"inverseBindMatrices":4}}],"buffers":[{{"byteLength":{},"uri":"data:application/octet-stream;base64,{}"}}],"bufferViews":[{{"buffer":0,"byteOffset":0,"byteLength":{}}},{{"buffer":0,"byteOffset":{},"byteLength":{}}},{{"buffer":0,"byteOffset":{},"byteLength":{}}},{{"buffer":0,"byteOffset":{},"byteLength":{}}},{{"buffer":0,"byteOffset":{},"byteLength":{}}}],"accessors":[{{"bufferView":0,"componentType":5126,"count":4,"type":"VEC3"}},{{"bufferView":1,"componentType":5123,"count":6,"type":"SCALAR"}},{{"bufferView":2,"componentType":5121,"count":4,"type":"VEC4"}},{{"bufferView":3,"componentType":5126,"count":4,"type":"VEC4"}},{{"bufferView":4,"componentType":5126,"count":2,"type":"MAT4"}}],"meshes":[{{"skin":0,"primitives":[{{"mode":4,"attributes":{{"POSITION":0,"JOINTS_0":2,"WEIGHTS_0":3}},"indices":1}}]}}]}}"#,
            payload.len(), b64,
            pos_len,
            idx_off, idx_len,
            jnt_off, jnt_len,
            wgt_off, wgt_len,
            ibm_off, ibm_len,
        );
        let dir = std::env::temp_dir().join("lila_v47_synth_rig_test");
        std::fs::create_dir_all(&dir).unwrap();
        let file = dir.join("skinned_quad.gltf");
        std::fs::write(&file, doc.as_bytes()).unwrap();

        let mk_prog = |scale: Option<i32>| Program {
            meshes: vec![MeshDecl {
                name: "rig".into(),
                path: "skinned_quad.gltf".into(),
                scale,
                line: 1,
            }],
            ..Default::default()
        };

        // the landing
        let mut p = mk_prog(None);
        let rows = expand(&mut p, &[], dir.to_str().unwrap()).unwrap();
        assert_eq!(rows.len(), 1, "one mesh row");
        let row = &rows[0].1;
        assert!(row.contains("RIG v48: 4 verts / 2 tris / 2 joints"), "row: {}", row);
        assert!(row.contains("the rig landed — 2 joints"), "the importer notes ride the row: {}", row);
        assert!(row.contains("CLIPS: none"), "no clips in this file: {}", row);
        assert_eq!(p.garrs.len(), 7, "the v48 seven-array landing (no clips here)");
        let names: Vec<&str> = p.garrs.iter().map(|a| a.name.as_str()).collect();
        assert_eq!(
            names,
            vec!["rig", "rig_idx", "rig_jw", "rig_ibm", "rig_par", "rig_rtr", "rig_rqt"]
        );
        assert_eq!(p.garrs[0].elem, Ty::Fixed, "verts fixed");
        assert_eq!(p.garrs[1].elem, Ty::UInt(32), "idx u32 int cells (the v32.1 lesson)");
        assert_eq!(p.garrs[2].elem, Ty::Fixed, "jw fixed");
        assert_eq!(p.garrs[3].elem, Ty::Fixed, "ibm fixed");
        assert_eq!(p.garrs[4].elem, Ty::Fixed, "par fixed (fixed-integer cells)");
        assert_eq!(p.garrs[5].elem, Ty::Fixed, "rtr fixed");
        assert_eq!(p.garrs[6].elem, Ty::Fixed, "rqt fixed");
        assert_eq!(p.garrs[0].cap, 12, "verts 3c/v");
        assert_eq!(p.garrs[1].cap, 6, "idx 3c/t");
        assert_eq!(p.garrs[2].cap, 32, "jw 8c/v");
        assert_eq!(p.garrs[3].cap, 32, "ibm 16c/j");
        assert_eq!(p.garrs[4].cap, 2, "par 1c/j");
        assert_eq!(p.garrs[5].cap, 6, "rtr 3c/j");
        assert_eq!(p.garrs[6].cap, 8, "rqt 4c/j");
        assert_eq!(p.baked.len(), 7, "all seven baked");
        let baked = |n: &str| -> Vec<i32> {
            p.baked.iter().find(|(k, _)| k == n).unwrap().1.clone()
        };
        // verts: the quad's 0/1 coords quantize to 0/256 exactly
        assert_eq!(&baked("rig")[..6], &[0, 0, 0, 256, 0, 0]);
        assert_eq!(baked("rig_idx"), vec![0, 1, 2, 0, 2, 3]);
        // jw: joint ids (x256 fixed-integer cells) then weights; the 50/50
        // pair lands 128/128, Σ == 256
        let jw = baked("rig_jw");
        assert_eq!(&jw[..4], &[0, 0, 0, 0], "vert 0 joints");
        assert_eq!(&jw[16..20], &[0, 256, 0, 0], "vert 2's blend pair (x256 cells)");
        assert_eq!(&jw[4..8], &[256, 0, 0, 0], "vert 0 weight 1.0 -> 256");
        assert_eq!(&jw[20..24], &[128, 128, 0, 0], "vert 2's 50/50");
        for v in 0..4 {
            let s: i64 = jw[v * 8 + 4..v * 8 + 8].iter().map(|&w| w as i64).sum();
            assert_eq!(s, 256, "vert {} weights sum to 256 exactly", v);
        }
        // ibm: identity -> 256 on the diagonal, 0 elsewhere
        let ibm = baked("rig_ibm");
        for j in 0..2 {
            for k in 0..16 {
                let diag = k == 0 || k == 5 || k == 10 || k == 15;
                assert_eq!(ibm[j * 16 + k], if diag { 256 } else { 0 }, "joint {} cell {}", j, k);
            }
        }
        // v48 chassis: parentless nodes -> root rows -256; rest TRS defaults
        // (zero translation, identity rotation in xyzw)
        assert_eq!(baked("rig_par"), vec![-256, -256], "both joints are roots (int() = -1)");
        assert_eq!(baked("rig_rtr"), vec![0; 6], "rest translation defaults");
        assert_eq!(
            baked("rig_rqt"),
            vec![0, 0, 0, 256, 0, 0, 0, 256],
            "rest rotation defaults (identity, xyzw = glTF order)"
        );

        // `scale` fires on skinned imports
        let mut scaled = mk_prog(Some(512));
        let err = expand(&mut scaled, &[], dir.to_str().unwrap()).unwrap_err();
        assert!(
            err.contains("scale` is not claimed on skinned imports"),
            "the scale rejection must be by name, got: {}",
            err
        );
        let _ = std::fs::remove_file(&file);
        let _ = std::fs::remove_dir(&dir);
    }

    #[test]
    fn multi_skin_selection_cartridges_both_rigs() {
        // v62: the PER-MESH SKIN through the CARTRIDGE door — one file,
        // two skins, two skinned meshes + one skinless prop. Each
        // #mesh-name selection rigs ITS OWN skin: 'Arm' (skin 0) lands
        // the standing 2-joint rig; 'Leg' (skin 1 — si != 0, the retired
        // "only skin 0" fire) lands a 1-joint rig whose IBM carries a
        // DISTINCT translation; 'Prop' (no `skin` member) lands the
        // static soup with the mixed-file note. Both rigs from ONE file
        // coexist in ONE program (the multi-mesh payoff, extended to
        // rigs).
        let dir = std::env::temp_dir().join("lila_v62_multirig_synth_test");
        std::fs::create_dir_all(&dir).unwrap();
        // the payload: shared quad (0/1 coords — exact Q24.8), Arm's
        // joints/weights/IBMs (the standing v47 table), then Leg's own
        // rigid-bind block + its DISTINCT one-matrix IBM (translation
        // (4,0,0) — cell 12 = 4.0 -> 1024 at Q24.8)
        let mut payload: Vec<u8> = Vec::new();
        for x in [
            0.0f32, 0.0, 0.0, 1.0, 0.0, 0.0, 1.0, 1.0, 0.0, 0.0, 1.0, 0.0,
        ] {
            payload.extend(x.to_le_bytes());
        }
        for x in [0u16, 1, 2, 0, 2, 3] {
            payload.extend(x.to_le_bytes());
        }
        payload.extend([
            0u8, 0, 0, 0, 0, 0, 0, 0, 0, 1, 0, 0, 1, 1, 1, 1,
        ]);
        for w in [
            [1.0f32, 0.0, 0.0, 0.0],
            [1.0, 0.0, 0.0, 0.0],
            [0.5, 0.5, 0.0, 0.0],
            [1.0, 0.0, 0.0, 0.0],
        ] {
            for x in w {
                payload.extend(x.to_le_bytes());
            }
        }
        for _ in 0..2 {
            for x in [
                1.0f32, 0.0, 0.0, 0.0, 0.0, 1.0, 0.0, 0.0, 0.0, 0.0, 1.0, 0.0, 0.0, 0.0, 0.0, 1.0,
            ] {
                payload.extend(x.to_le_bytes());
            }
        }
        let jnt_b_off = payload.len();
        payload.extend([0u8; 16]); // Leg: rigid on skin 1's slot 0
        let wgt_b_off = payload.len();
        for _ in 0..4 {
            for x in [1.0f32, 0.0, 0.0, 0.0] {
                payload.extend(x.to_le_bytes());
            }
        }
        let ibm_b_off = payload.len();
        for x in [
            1.0f32, 0.0, 0.0, 0.0, 0.0, 1.0, 0.0, 0.0, 0.0, 0.0, 1.0, 0.0, 4.0, 0.0, 0.0, 1.0,
        ] {
            payload.extend(x.to_le_bytes());
        }
        std::fs::write(dir.join("multirig.bin"), &payload).unwrap();
        let doc = format!(
            r#"{{"asset":{{"version":"2.0"}},
                "nodes":[{{"name":"j0"}},{{"name":"j1"}}],
                "skins":[{{"joints":[0,1],"skeleton":0,"inverseBindMatrices":4}},
                         {{"joints":[1],"inverseBindMatrices":7}}],
                "buffers":[{{"byteLength":{},"uri":"multirig.bin"}}],
                "bufferViews":[
                  {{"buffer":0,"byteOffset":0,"byteLength":48}},
                  {{"buffer":0,"byteOffset":48,"byteLength":12}},
                  {{"buffer":0,"byteOffset":60,"byteLength":16}},
                  {{"buffer":0,"byteOffset":76,"byteLength":64}},
                  {{"buffer":0,"byteOffset":140,"byteLength":128}},
                  {{"buffer":0,"byteOffset":{},"byteLength":16}},
                  {{"buffer":0,"byteOffset":{},"byteLength":64}},
                  {{"buffer":0,"byteOffset":{},"byteLength":64}}
                ],
                "accessors":[
                  {{"bufferView":0,"componentType":5126,"count":4,"type":"VEC3"}},
                  {{"bufferView":1,"componentType":5123,"count":6,"type":"SCALAR"}},
                  {{"bufferView":2,"componentType":5121,"count":4,"type":"VEC4"}},
                  {{"bufferView":3,"componentType":5126,"count":4,"type":"VEC4"}},
                  {{"bufferView":4,"componentType":5126,"count":2,"type":"MAT4"}},
                  {{"bufferView":5,"componentType":5121,"count":4,"type":"VEC4"}},
                  {{"bufferView":6,"componentType":5126,"count":4,"type":"VEC4"}},
                  {{"bufferView":7,"componentType":5126,"count":1,"type":"MAT4"}}
                ],
                "meshes":[
                  {{"name":"Arm","skin":0,"primitives":[{{"mode":4,
                    "attributes":{{"POSITION":0,"JOINTS_0":2,"WEIGHTS_0":3}},"indices":1}}]}},
                  {{"name":"Leg","skin":1,"primitives":[{{"mode":4,
                    "attributes":{{"POSITION":0,"JOINTS_0":5,"WEIGHTS_0":6}},"indices":1}}]}},
                  {{"name":"Prop","primitives":[{{"mode":4,
                    "attributes":{{"POSITION":0}},"indices":1}}]}}
                ]}}"#,
            payload.len(),
            jnt_b_off,
            wgt_b_off,
            ibm_b_off,
        );
        std::fs::write(dir.join("multirig.gltf"), doc.as_bytes()).unwrap();

        let mk_prog = |decls: &[(&str, &str)]| Program {
            meshes: decls
                .iter()
                .map(|(name, path)| MeshDecl {
                    name: (*name).into(),
                    path: (*path).into(),
                    scale: None,
                    line: 1,
                })
                .collect(),
            ..Default::default()
        };

        // (1) 'Leg' — skin 1 (si != 0): a 1-joint rig whose IBM is skin
        // 1's DISTINCT translation matrix
        let mut p = mk_prog(&[("leg", "multirig.gltf#Leg")]);
        let rows = expand(&mut p, &[], dir.to_str().unwrap()).unwrap();
        assert_eq!(rows.len(), 1);
        let row = &rows[0].1;
        assert!(row.contains("RIG v48: 4 verts / 2 tris / 1 joints"), "row: {}", row);
        assert!(
            row.contains("'Leg' selected by #mesh-name (2 of 3 meshes in this file)"),
            "the selection note rides the row: {}",
            row
        );
        assert!(
            row.contains("the rig is skin 1 of 2 in this file (the mesh's own 'skin' member resolves it — the per-mesh skin law)"),
            "the resolution note names skin 1: {}",
            row
        );
        assert_eq!(p.garrs.len(), 7, "the seven-array rig landing");
        let names: Vec<&str> = p.garrs.iter().map(|a| a.name.as_str()).collect();
        assert_eq!(
            names,
            vec!["leg", "leg_idx", "leg_jw", "leg_ibm", "leg_par", "leg_rtr", "leg_rqt"]
        );
        assert_eq!(p.garrs[3].cap, 16, "leg_ibm 16c/j — ONE joint");
        let baked = |p: &Program, n: &str| -> Vec<i32> {
            p.baked.iter().find(|(k, _)| k == n).unwrap().1.clone()
        };
        let ibm = baked(&p, "leg_ibm");
        assert_eq!(ibm.len(), 16);
        assert_eq!(ibm[0], 256, "skin 1's IBM diagonal");
        assert_eq!(ibm[5], 256);
        assert_eq!(ibm[12], 1024, "skin 1's DISTINCT translation (4.0 -> 4*256), not skin 0's identity");
        assert_eq!(baked(&p, "leg_par"), vec![-256], "the single joint is a root");
        let jw = baked(&p, "leg_jw");
        for v in 0..4 {
            let s: i64 = jw[v * 8 + 4..v * 8 + 8].iter().map(|&w| w as i64).sum();
            assert_eq!(s, 256, "vert {} rigid weights sum to 256", v);
        }

        // (2) 'Arm' — skin 0: the standing 2-joint rig, untouched by the
        // second skin's presence
        let mut p = mk_prog(&[("arm", "multirig.gltf#Arm")]);
        let rows = expand(&mut p, &[], dir.to_str().unwrap()).unwrap();
        let row = &rows[0].1;
        assert!(row.contains("RIG v48: 4 verts / 2 tris / 2 joints"), "row: {}", row);
        assert!(
            row.contains("the rig is skin 0 of 2 in this file"),
            "the resolution note names skin 0: {}",
            row
        );
        assert_eq!(p.garrs[3].cap, 32, "arm_ibm 16c/j x 2 joints");
        let ibm = baked(&p, "arm_ibm");
        assert_eq!(ibm.len(), 32, "skin 0's 2-joint IBM table, not skin 1's 1-joint shape");
        assert_eq!(ibm[12], 0, "skin 0's identity IBM — no translation");

        // (3) BOTH rigs from ONE file in ONE program — the multi-mesh
        // payoff extended to rigs: 14 arrays, two genuinely different rigs
        let mut p = mk_prog(&[
            ("arm", "multirig.gltf#Arm"),
            ("leg", "multirig.gltf#Leg"),
        ]);
        let rows = expand(&mut p, &[], dir.to_str().unwrap()).unwrap();
        assert_eq!(rows.len(), 2, "two mesh rows");
        assert_eq!(p.garrs.len(), 14, "two seven-array rig landings");
        let arm_ibm_cap = p.garrs.iter().find(|a| a.name == "arm_ibm").unwrap().cap;
        let leg_ibm_cap = p.garrs.iter().find(|a| a.name == "leg_ibm").unwrap().cap;
        assert_ne!(arm_ibm_cap, leg_ibm_cap, "two genuinely different rigs from ONE file");

        // (4) 'Prop' — the MIXED-FILE LAW: the skinless selection lands
        // the static soup with the note naming the law
        let mut p = mk_prog(&[("prop", "multirig.gltf#Prop")]);
        let rows = expand(&mut p, &[], dir.to_str().unwrap()).unwrap();
        assert_eq!(rows.len(), 1);
        let row = &rows[0].1;
        assert!(
            row.contains("'prop' <- multirig.gltf#Prop (2 tris, 36 cells, scale 1, baked v6)"),
            "the static soup row: {}",
            row
        );
        assert!(
            row.contains("mesh 'Prop' carries no 'skin' in a file with 2 skin(s) — landing STATIC (the mixed-file law: skins bind per-mesh; this selection is the prop beside the rigs)"),
            "the mixed-file note: {}",
            row
        );
        assert_eq!(p.garrs.len(), 1, "the soup only — no rig arrays for the prop");
        assert_eq!(p.garrs[0].name, "prop");

        // (5) the multi-skin class's own fire through the cartridge door:
        // a skin index out of range
        let bad = doc.replace(r#""name":"Leg","skin":1"#, r#""name":"Leg","skin":2"#);
        std::fs::write(dir.join("bad.gltf"), bad.as_bytes()).unwrap();
        let mut p = mk_prog(&[("leg", "bad.gltf#Leg")]);
        let err = expand(&mut p, &[], dir.to_str().unwrap()).unwrap_err();
        assert!(
            err.contains("'skin' index 2 out of range (2 skins)"),
            "the OOB fire must be by name, got: {}",
            err
        );
        for f in ["multirig.bin", "multirig.gltf", "bad.gltf"] {
            let _ = std::fs::remove_file(dir.join(f));
        }
        let _ = std::fs::remove_dir(&dir);
    }

    /// v48: a skinned file with TWO clips lands the clip arrays — grids at
    /// Q24.8 seconds, tracks keyframe-major with constant rows for the
    /// unanimated joints — and the report row names them.
    #[test]
    fn synth_skin_rig_lands_clips() {
        let f32b = |v: &[f32]| -> Vec<u8> {
            v.iter().flat_map(|f| f.to_le_bytes()).collect()
        };
        let u16b = |v: &[u16]| -> Vec<u8> {
            v.iter().flat_map(|x| x.to_le_bytes()).collect()
        };
        // the v47 skinned quad payload + the clip data, built by hand:
        //   grid [0,1,2]s; j0 rotation keys (ident, 45deg-y, 180deg-y);
        //   j0 translation keys (rest, rest, (-6,0,0)); c1 grid [0,2]s,
        //   j1 translation keys (rest, (12,4,0))
        let mut payload: Vec<u8> = Vec::new();
        payload.extend(f32b(&[0.0, 0.0, 0.0, 0.0, 1.0, 0.0, 0.0, 1.0, 0.0, 0.0, 0.0, 0.0]));
        payload.extend(u16b(&[0, 1, 2, 0, 2, 3]));
        payload.extend([
            0u8, 0, 0, 0, 0, 0, 0, 0, 0, 1, 0, 0, 1, 1, 1, 1,
        ]); // JOINTS_0 (u8 VEC4 x4)
        payload.extend(f32b(&[
            1.0, 0.0, 0.0, 0.0, 1.0, 0.0, 0.0, 0.0, 0.5, 0.5, 0.0, 0.0, 1.0, 0.0, 0.0, 0.0,
        ]));
        let s45 = 0.70710678f32;
        for _ in 0..2 {
            payload.extend(f32b(&[
                1.0, 0.0, 0.0, 0.0, 0.0, 1.0, 0.0, 0.0, 0.0, 0.0, 1.0, 0.0, 0.0, 0.0, 0.0, 1.0,
            ]));
        }
        let skin_len = payload.len();
        // c0 grid + tracks, c1 grid + track
        payload.extend(f32b(&[0.0, 1.0, 2.0])); // acc 5: c0 times
        payload.extend(f32b(&[0.0, 0.0, 0.0, 1.0, 0.0, s45, 0.0, s45, 0.0, 1.0, 0.0, 0.0])); // acc 6: c0 rot
        payload.extend(f32b(&[-2.0, 0.0, 0.0, -2.0, 0.0, 0.0, -6.0, 0.0, 0.0])); // acc 7: c0 tr
        payload.extend(f32b(&[0.0, 2.0])); // acc 8: c1 times
        payload.extend(f32b(&[4.0, 4.0, 0.0, 12.0, 4.0, 0.0])); // acc 9: c1 tr
        let b64 = {
            const T: &[u8] =
                b"ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/";
            let mut out = String::new();
            for chunk in payload.chunks(3) {
                let b = [chunk[0], *chunk.get(1).unwrap_or(&0), *chunk.get(2).unwrap_or(&0)];
                let n = (b[0] as u32) << 16 | (b[1] as u32) << 8 | b[2] as u32;
                out.push(T[(n >> 18) as usize & 63] as char);
                out.push(T[(n >> 12) as usize & 63] as char);
                out.push(if chunk.len() > 1 { T[(n >> 6) as usize & 63] as char } else { '=' });
                out.push(if chunk.len() > 2 { T[n as usize & 63] as char } else { '=' });
            }
            out
        };
        let off = |n: usize| skin_len + n;
        let doc = format!(
            r#"{{"asset":{{"version":"2.0"}},"nodes":[{{"translation":[-2,0,0],"children":[1]}},{{"translation":[4,4,0]}}],"skins":[{{"joints":[0,1],"skeleton":0,"inverseBindMatrices":4}}],"animations":[{{"name":"swing","channels":[{{"sampler":0,"target":{{"node":0,"path":"rotation"}}}},{{"sampler":1,"target":{{"node":0,"path":"translation"}}}}],"samplers":[{{"input":5,"output":6}},{{"input":5,"output":7}}]}},{{"name":"shift","channels":[{{"sampler":0,"target":{{"node":1,"path":"translation"}}}}],"samplers":[{{"input":8,"output":9}}]}}],"buffers":[{{"byteLength":{},"uri":"data:application/octet-stream;base64,{}"}}],"bufferViews":[{{"buffer":0,"byteOffset":0,"byteLength":48}},{{"buffer":0,"byteOffset":48,"byteLength":12}},{{"buffer":0,"byteOffset":60,"byteLength":16}},{{"buffer":0,"byteOffset":76,"byteLength":64}},{{"buffer":0,"byteOffset":{},"byteLength":128}},{{"buffer":0,"byteOffset":{},"byteLength":12}},{{"buffer":0,"byteOffset":{},"byteLength":48}},{{"buffer":0,"byteOffset":{},"byteLength":36}},{{"buffer":0,"byteOffset":{},"byteLength":8}},{{"buffer":0,"byteOffset":{},"byteLength":24}}],"accessors":[{{"bufferView":0,"componentType":5126,"count":4,"type":"VEC3"}},{{"bufferView":1,"componentType":5123,"count":6,"type":"SCALAR"}},{{"bufferView":2,"componentType":5121,"count":4,"type":"VEC4"}},{{"bufferView":3,"componentType":5126,"count":4,"type":"VEC4"}},{{"bufferView":4,"componentType":5126,"count":2,"type":"MAT4"}},{{"bufferView":5,"componentType":5126,"count":3,"type":"SCALAR"}},{{"bufferView":6,"componentType":5126,"count":3,"type":"VEC4"}},{{"bufferView":7,"componentType":5126,"count":3,"type":"VEC3"}},{{"bufferView":8,"componentType":5126,"count":2,"type":"SCALAR"}},{{"bufferView":9,"componentType":5126,"count":2,"type":"VEC3"}}],"meshes":[{{"skin":0,"primitives":[{{"mode":4,"attributes":{{"POSITION":0,"JOINTS_0":2,"WEIGHTS_0":3}},"indices":1}}]}}]}}"#,
            payload.len(),
            b64,
            140,
            off(0),
            off(12),
            off(60),
            off(96),
            off(104),
        );
        let dir = std::env::temp_dir().join("lila_v48_synth_clips_test");
        std::fs::create_dir_all(&dir).unwrap();
        let file = dir.join("clips_rig.gltf");
        std::fs::write(&file, doc.as_bytes()).unwrap();
        let mut p = Program {
            meshes: vec![MeshDecl {
                name: "rig".into(),
                path: "clips_rig.gltf".into(),
                scale: None,
                line: 1,
            }],
            ..Default::default()
        };
        let rows = expand(&mut p, &[], dir.to_str().unwrap()).unwrap();
        let row = &rows[0].1;
        assert!(row.contains("CLIPS: c0 3 keys 'swing', c1 2 keys 'shift'"), "row: {}", row);
        assert!(row.contains("clip 0 'swing' landed"), "the clip notes ride: {}", row);
        // 7 rig arrays + 3 clip arrays c0 + 3 c1
        assert_eq!(p.garrs.len(), 13, "seven chassis + two clips x three arrays");
        let baked = |n: &str| -> Vec<i32> {
            p.baked.iter().find(|(k, _)| k == n).unwrap().1.clone()
        };
        // grids: seconds x 256
        assert_eq!(baked("rig_c0_t"), vec![0, 256, 512]);
        assert_eq!(baked("rig_c1_t"), vec![0, 512]);
        // the chassis cells: par [-1,0] -> root -256, j1's parent slot 0 -> cell 0
        // (slot*256; slot 0 IS 0 — int() distinguishes it from the -1 root)
        assert_eq!(baked("rig_par"), vec![-256, 0], "j1 is j0's child (slot 0)");
        assert_eq!(baked("rig_rtr"), vec![-512, 0, 0, 1024, 1024, 0]);
        assert_eq!(baked("rig_rqt"), vec![0, 0, 0, 256, 0, 0, 0, 256]);
        // c0 translation track: keyframe-major [k][j]; j1 carries the
        // constant rest row every key
        let tr = baked("rig_c0_tr");
        assert_eq!(tr.len(), 3 * 2 * 3);
        assert_eq!(&tr[0..3], &[-512, 0, 0], "k0 j0 = rest");
        assert_eq!(&tr[3..6], &[1024, 1024, 0], "k0 j1 = constant rest");
        assert_eq!(&tr[6..9], &[-512, 0, 0], "k1 j0 unchanged");
        assert_eq!(&tr[12..15], &[-1536, 0, 0], "k2 j0 = (-6,0,0) x256");
        assert_eq!(&tr[15..18], &[1024, 1024, 0], "k2 j1 constant");
        // c0 rotation track: k1 j0 = (0, s45, 0, s45) quantized
        let rq = baked("rig_c0_rq");
        assert_eq!(rq.len(), 3 * 2 * 4);
        assert_eq!(&rq[0..4], &[0, 0, 0, 256], "k0 j0 identity");
        assert_eq!(&rq[8..12], &[0, 181, 0, 181], "k1 j0 = 45deg (s45 -> 181 cells)");
        assert_eq!(&rq[16..20], &[0, 256, 0, 0], "k2 j0 = 180deg (exact cells)");
        assert_eq!(&rq[20..24], &[0, 0, 0, 256], "k2 j1 constant identity");
        // c1: j1 animated on its own grid; j0 constant
        let tr1 = baked("rig_c1_tr");
        assert_eq!(tr1.len(), 2 * 2 * 3);
        assert_eq!(&tr1[0..3], &[-512, 0, 0], "c1 k0 j0 = its rest");
        assert_eq!(&tr1[3..6], &[1024, 1024, 0], "c1 k0 j1 = rest");
        assert_eq!(&tr1[9..12], &[3072, 1024, 0], "c1 k1 j1 = (12,4,0) x256");
        let rq1 = baked("rig_c1_rq");
        assert_eq!(&rq1[4..8], &[0, 0, 0, 256], "c1 keeps j1's rest rotation constant");
        let _ = std::fs::remove_file(&file);
        let _ = std::fs::remove_dir(&dir);
    }

    // ------------------------------------------------------------------
    // v57: the morph landing — a static morph-carrying glTF lands the
    // INDEXED form (verts + idx + per-target deltas + the mw row); a
    // skinned morph file extends the rig with the same arrays; the GARR
    // budget counts the morph cells.
    // ------------------------------------------------------------------

    /// The quad morph doc, written to a temp dir — the static (no-skin)
    /// variant: base quad + two targets (+2x, +2y, EVEN-INTEGER deltas) +
    /// mesh weights [0.5, 0.25].
    fn write_static_morph_gltf(dir: &std::path::Path) -> std::path::PathBuf {
        let f32b = |v: &[f32]| -> Vec<u8> {
            let mut o = Vec::new();
            for x in v {
                o.extend_from_slice(&x.to_le_bytes());
            }
            o
        };
        let mut payload = f32b(&[0.0, 0.0, 0.0, 1.0, 0.0, 0.0, 1.0, 1.0, 0.0, 0.0, 1.0, 0.0]);
        payload.extend(f32b(&[0.0, 0.0, 1.0, 0.0, 0.0, 1.0, 0.0, 0.0, 1.0, 0.0, 0.0, 1.0]));
        payload.extend(f32b(&[0.0, 0.0, 1.0, 0.0, 1.0, 1.0, 0.0, 1.0]));
        payload.extend([0u16, 1, 2, 0, 2, 3].iter().flat_map(|i| i.to_le_bytes()));
        payload.extend(f32b(&[2.0, 0.0, 0.0, 2.0, 0.0, 0.0, 2.0, 0.0, 0.0, 2.0, 0.0, 0.0]));
        payload.extend(f32b(&[0.0, 2.0, 0.0, 0.0, 2.0, 0.0, 0.0, 2.0, 0.0, 0.0, 2.0, 0.0]));
        const T: &[u8] =
            b"ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/";
        let mut b64 = String::new();
        for chunk in payload.chunks(3) {
            let b = [chunk[0], *chunk.get(1).unwrap_or(&0), *chunk.get(2).unwrap_or(&0)];
            let n = (b[0] as u32) << 16 | (b[1] as u32) << 8 | b[2] as u32;
            b64.push(T[(n >> 18) as usize & 63] as char);
            b64.push(T[(n >> 12) as usize & 63] as char);
            b64.push(if chunk.len() > 1 { T[(n >> 6) as usize & 63] as char } else { '=' });
            b64.push(if chunk.len() > 2 { T[n as usize & 63] as char } else { '=' });
        }
        let doc = format!(
            r#"{{"asset":{{"version":"2.0"}},"buffers":[{{"byteLength":{},"uri":"data:application/octet-stream;base64,{}"}}],"bufferViews":[{{"buffer":0,"byteOffset":0,"byteLength":48}},{{"buffer":0,"byteOffset":48,"byteLength":48}},{{"buffer":0,"byteOffset":96,"byteLength":32}},{{"buffer":0,"byteOffset":128,"byteLength":12}},{{"buffer":0,"byteOffset":140,"byteLength":48}},{{"buffer":0,"byteOffset":188,"byteLength":48}}],"accessors":[{{"bufferView":0,"componentType":5126,"count":4,"type":"VEC3"}},{{"bufferView":1,"componentType":5126,"count":4,"type":"VEC3"}},{{"bufferView":2,"componentType":5126,"count":4,"type":"VEC2"}},{{"bufferView":3,"componentType":5123,"count":6,"type":"SCALAR"}},{{"bufferView":4,"componentType":5126,"count":4,"type":"VEC3"}},{{"bufferView":5,"componentType":5126,"count":4,"type":"VEC3"}}],"meshes":[{{"name":"MQ","weights":[0.5,0.25],"primitives":[{{"mode":4,"attributes":{{"POSITION":0,"NORMAL":1,"TEXCOORD_0":2}},"indices":3,"targets":[{{"POSITION":4}},{{"POSITION":5}}]}}]}}]}}"#,
            payload.len(),
            b64
        );
        let file = dir.join("morph_quad.gltf");
        std::fs::write(&file, doc.as_bytes()).unwrap();
        file
    }

    #[test]
    fn static_morph_lands_indexed_form_exact() {
        let dir = std::env::temp_dir().join("lila_v57_synth_morph_test");
        std::fs::create_dir_all(&dir).unwrap();
        let file = write_static_morph_gltf(&dir);
        let mut p = Program {
            meshes: vec![MeshDecl {
                name: "mq".into(),
                path: "morph_quad.gltf".into(),
                scale: None,
                line: 1,
            }],
            ..Default::default()
        };
        let rows = expand(&mut p, &[], dir.to_str().unwrap()).unwrap();
        assert_eq!(rows.len(), 1, "one mesh row");
        let row = &rows[0].1;
        assert!(row.contains("MORPH v57: 4 verts / 2 tris / 2 targets"), "row: {}", row);
        assert!(row.contains("mq_m0, mq_m1 3c/v Q-scale deltas, mq_mw 1c/t Q0.8-of-256"), "row: {}", row);
        assert!(row.contains("the morph landing — 2 target(s)"), "the importer note rides: {}", row);
        // verts + idx + m0 + m1 + mw
        assert_eq!(p.garrs.len(), 5, "the indexed morph landing");
        let names: Vec<&str> = p.garrs.iter().map(|a| a.name.as_str()).collect();
        assert_eq!(names, vec!["mq", "mq_idx", "mq_m0", "mq_m1", "mq_mw"]);
        assert_eq!(p.garrs[0].elem, Ty::Fixed, "verts fixed");
        assert_eq!(p.garrs[1].elem, Ty::UInt(32), "idx u32 int cells (the v32.1 contract)");
        assert_eq!(p.garrs[2].elem, Ty::Fixed, "deltas fixed");
        assert_eq!(p.garrs[4].elem, Ty::Fixed, "mw fixed");
        let baked = |n: &str| -> Vec<i32> {
            p.baked.iter().find(|(k, _)| k == n).unwrap().1.clone()
        };
        // verts at the static door's default scale (1.0 = x256/256): the
        // quad's coordinates land EXACT (integer units)
        assert_eq!(baked("mq"), vec![0, 0, 0, 1, 0, 0, 1, 1, 0, 0, 1, 0]);
        assert_eq!(baked("mq_idx"), vec![0, 1, 2, 0, 2, 3]);
        // deltas at the same scale: +2x / +2y land as 2-cells (exact)
        assert_eq!(baked("mq_m0"), vec![2, 0, 0, 2, 0, 0, 2, 0, 0, 2, 0, 0]);
        assert_eq!(baked("mq_m1"), vec![0, 2, 0, 0, 2, 0, 0, 2, 0, 0, 2, 0]);
        // mw: round(w*256) — 0.5 -> 128, 0.25 -> 64
        assert_eq!(baked("mq_mw"), vec![128, 64]);
        // the blend algebra this landing serves (hand-derived): vert 0 at
        // full weights = (0,0,0) + 128*2/256 + 0 + 64*0/256 ... = (1, 0.5, 0)
        // — the probe proves it in a running engine; here the cells are
        // the landing's contract.
        let _ = std::fs::remove_file(&file);
        let _ = std::fs::remove_dir(&dir);
    }

    #[test]
    fn skinned_morph_extends_the_rig() {
        // the v47 two-joint skinned quad + one morph target (mesh weights)
        let f32b = |v: &[f32]| -> Vec<u8> {
            let mut o = Vec::new();
            for x in v {
                o.extend_from_slice(&x.to_le_bytes());
            }
            o
        };
        let mut payload = f32b(&[0.0, 0.0, 0.0, 1.0, 0.0, 0.0, 1.0, 1.0, 0.0, 0.0, 1.0, 0.0]);
        payload.extend([0u16, 1, 2, 0, 2, 3].iter().flat_map(|i| i.to_le_bytes()));
        payload.extend([0u8, 0, 0, 0, 0, 0, 0, 0, 0, 1, 0, 0, 1, 1, 1, 1]);
        payload.extend(f32b(&[
            1.0, 0.0, 0.0, 0.0, 1.0, 0.0, 0.0, 0.0, 0.5, 0.5, 0.0, 0.0, 1.0, 0.0, 0.0, 0.0,
        ]));
        for _ in 0..2 {
            payload.extend(f32b(&[
                1.0, 0.0, 0.0, 0.0, 0.0, 1.0, 0.0, 0.0, 0.0, 0.0, 1.0, 0.0, 0.0, 0.0, 0.0, 1.0,
            ]));
        }
        payload.extend(f32b(&[-2.0, 0.0, 0.0, -2.0, 0.0, 0.0, -2.0, 0.0, 0.0, -2.0, 0.0, 0.0]));
        const T: &[u8] =
            b"ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/";
        let mut b64 = String::new();
        for chunk in payload.chunks(3) {
            let b = [chunk[0], *chunk.get(1).unwrap_or(&0), *chunk.get(2).unwrap_or(&0)];
            let n = (b[0] as u32) << 16 | (b[1] as u32) << 8 | b[2] as u32;
            b64.push(T[(n >> 18) as usize & 63] as char);
            b64.push(T[(n >> 12) as usize & 63] as char);
            b64.push(if chunk.len() > 1 { T[(n >> 6) as usize & 63] as char } else { '=' });
            b64.push(if chunk.len() > 2 { T[n as usize & 63] as char } else { '=' });
        }
        let doc = format!(
            r#"{{"asset":{{"version":"2.0"}},"nodes":[{{}},{{}}],"skins":[{{"joints":[0,1],"skeleton":0,"inverseBindMatrices":4}}],"buffers":[{{"byteLength":{},"uri":"data:application/octet-stream;base64,{}"}}],"bufferViews":[{{"buffer":0,"byteOffset":0,"byteLength":48}},{{"buffer":0,"byteOffset":48,"byteLength":12}},{{"buffer":0,"byteOffset":60,"byteLength":16}},{{"buffer":0,"byteOffset":76,"byteLength":64}},{{"buffer":0,"byteOffset":140,"byteLength":128}},{{"buffer":0,"byteOffset":268,"byteLength":48}}],"accessors":[{{"bufferView":0,"componentType":5126,"count":4,"type":"VEC3"}},{{"bufferView":1,"componentType":5123,"count":6,"type":"SCALAR"}},{{"bufferView":2,"componentType":5121,"count":4,"type":"VEC4"}},{{"bufferView":3,"componentType":5126,"count":4,"type":"VEC4"}},{{"bufferView":4,"componentType":5126,"count":2,"type":"MAT4"}},{{"bufferView":5,"componentType":5126,"count":4,"type":"VEC3"}}],"meshes":[{{"skin":0,"weights":[0.75],"primitives":[{{"mode":4,"attributes":{{"POSITION":0,"JOINTS_0":2,"WEIGHTS_0":3}},"indices":1,"targets":[{{"POSITION":5}}]}}]}}]}}"#,
            payload.len(),
            b64
        );
        let dir = std::env::temp_dir().join("lila_v57_synth_rigmorph_test");
        std::fs::create_dir_all(&dir).unwrap();
        let file = dir.join("rig_morph.gltf");
        std::fs::write(&file, doc.as_bytes()).unwrap();
        let mut p = Program {
            meshes: vec![MeshDecl {
                name: "rig".into(),
                path: "rig_morph.gltf".into(),
                scale: None,
                line: 1,
            }],
            ..Default::default()
        };
        let rows = expand(&mut p, &[], dir.to_str().unwrap()).unwrap();
        let row = &rows[0].1;
        assert!(row.contains("RIG v48: 4 verts / 2 tris / 2 joints"), "row: {}", row);
        assert!(row.contains("MORPH: 1 targets (m0, mw 1c/t Q0.8-of-256)"), "row: {}", row);
        // the seven chassis + the morph pair
        assert_eq!(p.garrs.len(), 9, "7 rig arrays + m0 + mw");
        let names: Vec<&str> = p.garrs.iter().map(|a| a.name.as_str()).collect();
        assert_eq!(
            names,
            vec!["rig", "rig_idx", "rig_jw", "rig_ibm", "rig_par", "rig_rtr", "rig_rqt", "rig_m0", "rig_mw"]
        );
        let baked = |n: &str| -> Vec<i32> {
            p.baked.iter().find(|(k, _)| k == n).unwrap().1.clone()
        };
        // the rig lands Q24.8 FILE UNITS (scale_q8 = 65536): the deltas ride
        // the SAME units — -2 file units = -512 cells
        assert_eq!(
            baked("rig_m0"),
            vec![-512, 0, 0, -512, 0, 0, -512, 0, 0, -512, 0, 0]
        );
        assert_eq!(baked("rig_mw"), vec![192], "0.75 * 256 exact");
        assert_eq!(p.garrs[7].elem, Ty::Fixed, "deltas fixed");
        let _ = std::fs::remove_file(&file);
        let _ = std::fs::remove_dir(&dir);
    }

    #[test]
    fn morph_budget_counts_into_the_garr_fire() {
        // 3300 verts x 2 targets x (3c/v + 1c/t) + base cells > 32768 —
        // the fire names the morph half of the split
        let nv = 3300usize;
        let mut g = crate::forge::gltf::GltfGeometry::default();
        for i in 0..nv {
            g.positions.push([(i % 10) as f32, ((i / 10) % 10) as f32, 0.0]);
        }
        for t in 0..(nv / 3) as u32 {
            g.indices.extend([t, t + 1, t + 2]);
        }
        g.morph_deltas.push(vec![[1.0, 0.0, 0.0]; nv]);
        g.morph_deltas.push(vec![[0.0, 1.0, 0.0]; nv]);
        g.morph_weights = vec![0.5, 0.5];
        let m = MeshDecl {
            name: "big".into(),
            path: "big.gltf".into(),
            scale: None,
            line: 1,
        };
        let err = lower_static_morph(m, g).unwrap_err();
        assert!(
            err.contains("the morph landing needs") && err.contains("split the mesh or trim the targets"),
            "the fire names the morph half: {}",
            err
        );
    }

    // ------------------------------------------------------------------
    // v60: the weights ANIMATION channel — the static morph door lands
    // the clip's grid + weight track; the rig door lands it beside the
    // tr/rq tracks.
    // ------------------------------------------------------------------

    /// base64 of the payload (the inline helper the v57 tests use)
    fn b64_of(payload: &[u8]) -> String {
        const T: &[u8] =
            b"ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/";
        let mut b64 = String::new();
        for chunk in payload.chunks(3) {
            let b = [chunk[0], *chunk.get(1).unwrap_or(&0), *chunk.get(2).unwrap_or(&0)];
            let n = (b[0] as u32) << 16 | (b[1] as u32) << 8 | b[2] as u32;
            b64.push(T[(n >> 18) as usize & 63] as char);
            b64.push(T[(n >> 12) as usize & 63] as char);
            b64.push(if chunk.len() > 1 { T[(n >> 6) as usize & 63] as char } else { '=' });
            b64.push(if chunk.len() > 2 { T[n as usize & 63] as char } else { '=' });
        }
        b64
    }

    #[test]
    fn static_morph_clip_lands_the_weight_track() {
        // the v57 static morph quad + ONE weights-channel animation:
        // the clip lands as <name>_c0_t (Q24.8 seconds) + <name>_c0_mw
        // (Q0.8-of-256, keyframe-major) beside the indexed morph arrays
        let f32b = |v: &[f32]| -> Vec<u8> {
            let mut o = Vec::new();
            for x in v {
                o.extend_from_slice(&x.to_le_bytes());
            }
            o
        };
        // [pos 48 | nrm 48 | uv 32 | idx 12 | d0 48 | d1 48 | times 12 | wout 24]
        let mut payload = f32b(&[0.0, 0.0, 0.0, 1.0, 0.0, 0.0, 1.0, 1.0, 0.0, 0.0, 1.0, 0.0]);
        payload.extend(f32b(&[0.0, 0.0, 1.0, 0.0, 0.0, 1.0, 0.0, 0.0, 1.0, 0.0, 0.0, 1.0]));
        payload.extend(f32b(&[0.0, 0.0, 1.0, 0.0, 1.0, 1.0, 0.0, 1.0]));
        payload.extend([0u16, 1, 2, 0, 2, 3].iter().flat_map(|i| i.to_le_bytes()));
        payload.extend(f32b(&[2.0, 0.0, 0.0, 2.0, 0.0, 0.0, 2.0, 0.0, 0.0, 2.0, 0.0, 0.0]));
        payload.extend(f32b(&[0.0, 2.0, 0.0, 0.0, 2.0, 0.0, 0.0, 2.0, 0.0, 0.0, 2.0, 0.0]));
        payload.extend(f32b(&[0.0, 1.0, 2.0]));
        // k0 [0.5, 0.25] == the mesh's rest weights (the disciplined
        // export), k1 [0.25, 0.5], k2 [0.75, 0.0]
        payload.extend(f32b(&[0.5, 0.25, 0.25, 0.5, 0.75, 0.0]));
        let doc = format!(
            r#"{{"asset":{{"version":"2.0"}},"scene":0,"scenes":[{{"nodes":[0]}}],"nodes":[{{"mesh":0,"name":"MQ"}}],"animations":[{{"name":"wob","channels":[{{"sampler":0,"target":{{"node":0,"path":"weights"}}}}],"samplers":[{{"input":6,"output":7}}]}}],"buffers":[{{"byteLength":{},"uri":"data:application/octet-stream;base64,{}"}}],"bufferViews":[{{"buffer":0,"byteOffset":0,"byteLength":48}},{{"buffer":0,"byteOffset":48,"byteLength":48}},{{"buffer":0,"byteOffset":96,"byteLength":32}},{{"buffer":0,"byteOffset":128,"byteLength":12}},{{"buffer":0,"byteOffset":140,"byteLength":48}},{{"buffer":0,"byteOffset":188,"byteLength":48}},{{"buffer":0,"byteOffset":236,"byteLength":12}},{{"buffer":0,"byteOffset":248,"byteLength":24}}],"accessors":[{{"bufferView":0,"componentType":5126,"count":4,"type":"VEC3"}},{{"bufferView":1,"componentType":5126,"count":4,"type":"VEC3"}},{{"bufferView":2,"componentType":5126,"count":4,"type":"VEC2"}},{{"bufferView":3,"componentType":5123,"count":6,"type":"SCALAR"}},{{"bufferView":4,"componentType":5126,"count":4,"type":"VEC3"}},{{"bufferView":5,"componentType":5126,"count":4,"type":"VEC3"}},{{"bufferView":6,"componentType":5126,"count":3,"type":"SCALAR"}},{{"bufferView":7,"componentType":5126,"count":6,"type":"SCALAR"}}],"meshes":[{{"name":"MQ","weights":[0.5,0.25],"primitives":[{{"mode":4,"attributes":{{"POSITION":0,"NORMAL":1,"TEXCOORD_0":2}},"indices":3,"targets":[{{"POSITION":4}},{{"POSITION":5}}]}}]}}]}}"#,
            payload.len(),
            b64_of(&payload)
        );
        let dir = std::env::temp_dir().join("lila_v60_synth_static_test");
        std::fs::create_dir_all(&dir).unwrap();
        let file = dir.join("morph_quad.gltf");
        std::fs::write(&file, doc.as_bytes()).unwrap();
        let mut p = Program {
            meshes: vec![MeshDecl {
                name: "mq".into(),
                path: "morph_quad.gltf".into(),
                scale: None,
                line: 1,
            }],
            ..Default::default()
        };
        let rows = expand(&mut p, &[], dir.to_str().unwrap()).unwrap();
        let row = &rows[0].1;
        assert!(row.contains("MORPH v57: 4 verts / 2 tris / 2 targets"), "row: {}", row);
        assert!(row.contains("CLIPS(v60): c0 3 keys 'wob' (mw track 2c/key)"), "row: {}", row);
        // the arrays: [mq, mq_idx, m0, m1, mw, c0_t, c0_mw]
        let names: Vec<&str> = p.garrs.iter().map(|a| a.name.as_str()).collect();
        assert_eq!(
            names,
            vec!["mq", "mq_idx", "mq_m0", "mq_m1", "mq_mw", "mq_c0_t", "mq_c0_mw"]
        );
        let baked = |n: &str| -> Vec<i32> {
            p.baked.iter().find(|(k, _)| k == n).unwrap().1.clone()
        };
        // the grid: Q24.8 seconds
        assert_eq!(baked("mq_c0_t"), vec![0, 256, 512]);
        // the weight track: round(w*256), keyframe-major [k*nt+t]
        assert_eq!(baked("mq_c0_mw"), vec![128, 64, 64, 128, 192, 0]);
        // the static mw row stays the INITIAL state (the v57 law)
        assert_eq!(baked("mq_mw"), vec![128, 64]);
        let _ = std::fs::remove_file(&file);
        let _ = std::fs::remove_dir(&dir);
    }

    #[test]
    fn rigged_morph_clip_lands_the_weight_track() {
        // the v47 two-joint skinned quad + one morph target + a clip
        // carrying a weights channel (mesh node) + a translation channel
        // (joint) — BOTH tracks land on ONE shared grid
        let f32b = |v: &[f32]| -> Vec<u8> {
            let mut o = Vec::new();
            for x in v {
                o.extend_from_slice(&x.to_le_bytes());
            }
            o
        };
        // [skinned quad 268 | d0 48 | times 12 | wout 12 | tr-out 36]
        let mut payload = f32b(&[0.0, 0.0, 0.0, 1.0, 0.0, 0.0, 1.0, 1.0, 0.0, 0.0, 1.0, 0.0]);
        payload.extend([0u16, 1, 2, 0, 2, 3].iter().flat_map(|i| i.to_le_bytes()));
        payload.extend([0u8, 0, 0, 0, 0, 0, 0, 0, 0, 1, 0, 0, 1, 1, 1, 1]);
        payload.extend(f32b(&[
            1.0, 0.0, 0.0, 0.0, 1.0, 0.0, 0.0, 0.0, 0.5, 0.5, 0.0, 0.0, 1.0, 0.0, 0.0, 0.0,
        ]));
        for _ in 0..2 {
            payload.extend(f32b(&[
                1.0, 0.0, 0.0, 0.0, 0.0, 1.0, 0.0, 0.0, 0.0, 0.0, 1.0, 0.0, 0.0, 0.0, 0.0, 1.0,
            ]));
        }
        payload.extend(f32b(&[-2.0, 0.0, 0.0, -2.0, 0.0, 0.0, -2.0, 0.0, 0.0, -2.0, 0.0, 0.0]));
        payload.extend(f32b(&[0.0, 1.0, 2.0]));
        // k0 0.5 (== the mesh's rest weight), k1 0.25, k2 0.75
        payload.extend(f32b(&[0.5, 0.25, 0.75]));
        payload.extend(f32b(&[0.0, 0.0, 0.0, 1.0, 0.0, 0.0, 2.0, 0.0, 0.0]));
        let doc = format!(
            r#"{{"asset":{{"version":"2.0"}},"scene":0,"scenes":[{{"nodes":[0]}}],"nodes":[{{"mesh":0,"name":"Skin"}},{{"translation":[-2,0,0],"children":[2]}},{{"translation":[4,4,0]}}],"animations":[{{"name":"wob","channels":[{{"sampler":0,"target":{{"node":0,"path":"weights"}}}},{{"sampler":1,"target":{{"node":1,"path":"translation"}}}}],"samplers":[{{"input":6,"output":7}},{{"input":6,"output":8}}]}}],"skins":[{{"joints":[1,2],"skeleton":1,"inverseBindMatrices":4}}],"buffers":[{{"byteLength":{},"uri":"data:application/octet-stream;base64,{}"}}],"bufferViews":[{{"buffer":0,"byteOffset":0,"byteLength":48}},{{"buffer":0,"byteOffset":48,"byteLength":12}},{{"buffer":0,"byteOffset":60,"byteLength":16}},{{"buffer":0,"byteOffset":76,"byteLength":64}},{{"buffer":0,"byteOffset":140,"byteLength":128}},{{"buffer":0,"byteOffset":268,"byteLength":48}},{{"buffer":0,"byteOffset":316,"byteLength":12}},{{"buffer":0,"byteOffset":328,"byteLength":12}},{{"buffer":0,"byteOffset":340,"byteLength":36}}],"accessors":[{{"bufferView":0,"componentType":5126,"count":4,"type":"VEC3"}},{{"bufferView":1,"componentType":5123,"count":6,"type":"SCALAR"}},{{"bufferView":2,"componentType":5121,"count":4,"type":"VEC4"}},{{"bufferView":3,"componentType":5126,"count":4,"type":"VEC4"}},{{"bufferView":4,"componentType":5126,"count":2,"type":"MAT4"}},{{"bufferView":5,"componentType":5126,"count":4,"type":"VEC3"}},{{"bufferView":6,"componentType":5126,"count":3,"type":"SCALAR"}},{{"bufferView":7,"componentType":5126,"count":3,"type":"SCALAR"}},{{"bufferView":8,"componentType":5126,"count":3,"type":"VEC3"}}],"meshes":[{{"name":"SkinQuad","skin":0,"weights":[0.5],"primitives":[{{"mode":4,"attributes":{{"POSITION":0,"JOINTS_0":2,"WEIGHTS_0":3}},"indices":1,"targets":[{{"POSITION":5}}]}}]}}]}}"#,
            payload.len(),
            b64_of(&payload)
        );
        let dir = std::env::temp_dir().join("lila_v60_synth_rig_test");
        std::fs::create_dir_all(&dir).unwrap();
        let file = dir.join("rig_morphclip.gltf");
        std::fs::write(&file, doc.as_bytes()).unwrap();
        let mut p = Program {
            meshes: vec![MeshDecl {
                name: "rig".into(),
                path: "rig_morphclip.gltf".into(),
                scale: None,
                line: 1,
            }],
            ..Default::default()
        };
        let rows = expand(&mut p, &[], dir.to_str().unwrap()).unwrap();
        let row = &rows[0].1;
        assert!(row.contains("RIG v48: 4 verts / 2 tris / 2 joints"), "row: {}", row);
        assert!(row.contains("CLIPS: c0 3 keys 'wob' +mw 1c/key"), "row: {}", row);
        assert!(row.contains("MORPH: 1 targets (m0, mw 1c/t Q0.8-of-256)"), "row: {}", row);
        // the arrays: the 7 rig arrays + [c0_t, c0_tr, c0_rq, c0_mw] + [m0, mw]
        let names: Vec<&str> = p.garrs.iter().map(|a| a.name.as_str()).collect();
        assert_eq!(
            names,
            vec![
                "rig", "rig_idx", "rig_jw", "rig_ibm", "rig_par", "rig_rtr", "rig_rqt",
                "rig_c0_t", "rig_c0_tr", "rig_c0_rq", "rig_c0_mw", "rig_m0", "rig_mw"
            ]
        );
        let baked = |n: &str| -> Vec<i32> {
            p.baked.iter().find(|(k, _)| k == n).unwrap().1.clone()
        };
        // the weight track: round(w*256), 3 keys x 1 target
        assert_eq!(baked("rig_c0_mw"), vec![128, 64, 192]);
        // the initial row (the v57 law) and the deltas ride untouched
        assert_eq!(baked("rig_mw"), vec![128]);
        assert_eq!(
            baked("rig_m0"),
            vec![-512, 0, 0, -512, 0, 0, -512, 0, 0, -512, 0, 0]
        );
        // the tr track rides the SAME grid: slot 0 = node 1 (animated),
        // slot 1 = node 2 (the constant rest row)
        let tr = baked("rig_c0_tr");
        assert_eq!(&tr[0..3], &[0, 0, 0], "k0 j0");
        assert_eq!(&tr[3..6], &[1024, 1024, 0], "k0 j1 = rest (4,4,0) x256");
        assert_eq!(&tr[(2 * 2 + 0) * 3..][..3], &[512, 0, 0], "k2 j0 walked to 2");
        let _ = std::fs::remove_file(&file);
        let _ = std::fs::remove_dir(&dir);
    }

}
