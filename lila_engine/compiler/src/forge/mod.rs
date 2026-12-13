//! ============================================================================
//! FORGE — THE WHOLE-GAME OPTIMIZER (v18)
//! ============================================================================
//!
//!    ┌────────────────────────  FORGE  ────────────────────────────┐
//!    │  everything the game is: source, sprites, meshes, textures,  │
//!    │  sounds, recorded playtests — ONE analysis->decide->verify    │
//!    │  ->emit machine. Same discipline for every resource class:    │
//!    │  measure the residual, print it, demote when it exceeds the   │
//!    │  platform card's budget.                                      │
//!    └───────────────────────────────────────────────────────────────┘
//!
//!   lilac build   : v17 pipeline (bit widths, SoA, FSM planes, physics
//!                   rewrites, arena budgets) — cartridge untouched by
//!                   FORGE, so cartridges stay byte-identical.
//!   lilac forge   : NEW. Compiles the game (for the atom/usage view +
//!                   hash stamping), reads the side-car asset mapping and
//!                   the replay corpus, then emits:
//!
//!     game.forgepack    binary, zero-parse-cost sections: texture
//!                       payloads, palette banks, SDF/normal derivations,
//!                       FGM1 meshes, ADPCM audio.
//!     game.lilamanifest JSON, the DECISIONS LOCKFILE: every asset's
//!                       chosen format, measured residual, usage bounds
//!                       and render interpretation (quad/mesh/fx/light),
//!                       plus corpus digest + libyte SHA-256. Hosts
//!                       verify everything against it.
//!
//!   The manifest is the token interpretation layer: the same cartridge
//!   can be re-forged (HD textures, mesh swaps, palette banks, FX) without
//!   touching a single simulation byte — the hash chain could not care
//!   less what the television looks like.

pub mod audio;
pub mod corpus;
pub mod gltf;
pub mod img;
pub mod interop;
pub mod logic;
pub mod mesh;
pub mod pak;
pub mod pgx;
pub mod tables;
pub mod texture;
pub mod wgslpgo;

use crate::ast::Program;
use std::collections::BTreeMap;
use std::path::Path;

// ---------------- platform cards ----------------

#[derive(Debug, Clone)]
pub struct PlatformCard {
    pub name: &'static str,
    pub tex: texture::TexPolicy,
    pub mesh: mesh::MeshPolicy,
    pub audio: audio::AudioPolicy,
}

impl PlatformCard {
    pub fn get(name: &str) -> Result<PlatformCard, String> {
        match name {
            "desktop" | "" => Ok(PlatformCard::desktop()),
            "mobile" => Ok(PlatformCard::mobile()),
            "cloud_min" | "cloud-min" => Ok(PlatformCard::cloud_min()),
            other => Err(format!(
                "unknown card '{}' (want desktop | mobile | cloud_min)",
                other
            )),
        }
    }

    /// Desktop/console: BC7 available, generous budgets.
    pub fn desktop() -> PlatformCard {
        PlatformCard {
            name: "desktop",
            tex: texture::TexPolicy {
                max_dim: 2048,
                host_block: Some("bc7"),
                tolerance: 8,
                want_sdf: true,
                want_normal: true,
                gradient_min: 0.995,
                usage: None,
            },
            mesh: mesh::MeshPolicy::default(),
            audio: audio::AudioPolicy::default(),
        }
    }

    /// Mobile/Quest-class: ASTC 6x6, tighter pixel budgets, 1024px ceiling.
    pub fn mobile() -> PlatformCard {
        PlatformCard {
            name: "mobile",
            tex: texture::TexPolicy {
                max_dim: 1024,
                host_block: Some("astc-6x6"),
                tolerance: 6,
                want_sdf: true,
                want_normal: false, // no per-pixel lights on low tier
                gradient_min: 0.99,
                usage: None,
            },
            mesh: mesh::MeshPolicy {
                max_err_px: 0.75,
                usage_dist: 4.0,
                vfov_deg: 60.0,
                screen_h: 720.0,
                lod_max_err_px: 4.0,
            },
            audio: audio::AudioPolicy { synth_max_residual: 0.4, adpcm_min_snr_db: 22.0, hrm_min_snr_db: 20.0, hrm_max_partials: 16 },
        }
    }

    /// The 2-core cloud reference box (same class as the bench suite):
    /// conservative ceilings, no host block compression, raw formats.
    pub fn cloud_min() -> PlatformCard {
        PlatformCard {
            name: "cloud_min",
            tex: texture::TexPolicy {
                max_dim: 1024,
                host_block: None,
                tolerance: 4,
                want_sdf: false,
                want_normal: false,
                gradient_min: 0.998,
                usage: None,
            },
            mesh: mesh::MeshPolicy {
                max_err_px: 0.35,
                usage_dist: 5.0,
                vfov_deg: 60.0,
                screen_h: 1080.0,
                lod_max_err_px: 3.0,
            },
            audio: audio::AudioPolicy { synth_max_residual: 0.3, adpcm_min_snr_db: 26.0, hrm_min_snr_db: 20.0, hrm_max_partials: 16 },
        }
    }
}

// ---------------- SHA-256 (manifest integrity pinning) ----------------

/// Hex SHA-256 — the manifest's pinning form (hosts verify forgepack
/// integrity with their own stdlib against this field). The compression
/// function lives ONCE, in pak.rs (raw digest form — what the .lilapak's
/// region manifest stores); this is just its hex rendering.
pub fn sha256(bytes: &[u8]) -> String {
    sha256_hex_of_raw(&pak::sha256_raw(bytes))
}

/// Hex rendering of raw digest bytes (full or a prefix — fingerprint()).
pub(crate) fn sha256_hex_of_raw(d: &[u8]) -> String {
    d.iter().map(|b| format!("{:02x}", b)).collect()
}

// ---------------- tiny pretty-JSON emitter (hand-rolled, zero deps) ---------

pub struct Json {
    s: String,
    depth: usize,
}

impl Json {
    pub fn new() -> Json {
        Json { s: String::new(), depth: 0 }
    }
    fn pad(&mut self) {
        for _ in 0..self.depth {
            self.s.push_str("  ");
        }
    }
    pub fn obj(&mut self, key: &str) {
        self.pad();
        self.s.push_str(&format!("\"{}\": {{\n", esc(key)));
        self.depth += 1;
    }
    pub fn arr(&mut self, key: &str) {
        self.pad();
        self.s.push_str(&format!("\"{}\": [\n", esc(key)));
        self.depth += 1;
    }
    /// anonymous object — the element form inside arrays
    pub fn obj_anon(&mut self) {
        self.pad();
        self.s.push_str("{\n");
        self.depth += 1;
    }
    pub fn end_obj(&mut self) {
        self.depth -= 1;
        // JSON forbids trailing commas: strip the last member's comma first
        while self.s.ends_with('\n') || self.s.ends_with(',') || self.s.ends_with(' ') {
            self.s.pop();
        }
        self.s.push('\n');
        self.pad();
        self.s.push_str("},\n");
    }
    pub fn end_arr(&mut self) {
        self.depth -= 1;
        while self.s.ends_with('\n') || self.s.ends_with(',') || self.s.ends_with(' ') {
            self.s.pop();
        }
        self.s.push('\n');
        self.pad();
        self.s.push_str("],\n");
    }
    pub fn str(&mut self, key: &str, val: &str) {
        self.pad();
        self.s.push_str(&format!("\"{}\": \"{}\",\n", esc(key), esc(val)));
    }
    pub fn num(&mut self, key: &str, val: i64) {
        self.pad();
        self.s.push_str(&format!("\"{}\": {},\n", esc(key), val));
    }
    pub fn fnum(&mut self, key: &str, val: f32) {
        self.pad();
        // {} = shortest round-trip repr for f32. The old {:.4} silently
        // truncated small values to 0.0000 — max_pos_err of 4.8e-5 (a real,
        // honest quantization error) shipped as "0.0" in the decisions
        // lockfile, hiding exactly the number the manifest exists to report.
        self.s.push_str(&format!("\"{}\": {},\n", esc(key), val));
    }
    pub fn raw(&mut self, key: &str, val: &str) {
        self.pad();
        self.s.push_str(&format!("\"{}\": {},\n", esc(key), val));
    }
    pub fn into_string(mut self) -> String {
        // strip the root's trailing comma (JSON forbids it)
        while self.s.ends_with('\n') || self.s.ends_with(',') || self.s.ends_with(' ') {
            self.s.pop();
        }
        self.s.push('\n');
        self.s
    }
}

fn esc(s: &str) -> String {
    let mut o = String::with_capacity(s.len() + 8);
    for c in s.chars() {
        match c {
            '"' => o.push_str("\\\""),
            '\\' => o.push_str("\\\\"),
            '\n' => o.push_str("\\n"),
            c => o.push(c),
        }
    }
    o
}

// ---------------- asset mapping side-car ----------------

#[derive(Debug, Clone, PartialEq)]
pub enum MapEntry {
    /// sprite #name = path [w h] (texture for the sprite's path-B rendering;
    /// the optional trailing dims are a per-sprite usage override)
    Sprite { name: String, path: String, usage: Option<(u32, u32)> },
    /// mesh EntityName = path [tex #name] (OBJ/glTF; entity renders via the
    /// bridge as 3D; v51: the optional `tex #name` binds the mesh's UVs to
    /// a sprite-bound atlas texture — the binding rides the manifest's
    /// render block, the ATLS row carries the rect)
    Mesh { entity: String, path: String, tex: Option<String> },
    /// texture name = path [w h] (standalone; optional usage override)
    Texture { name: String, path: String, usage: Option<(u32, u32)> },
    /// sfx #name = path (re-decide: synth fit vs ADPCM by card)
    Sfx { name: String, path: String },
    /// fx #name = burst=N,life=A-B,grav=G (cosmetic emitter rule)
    Fx { name: String, burst: u32, life: (u32, u32), grav: i32, spread_q8: u32 },
}

pub fn parse_mapping(text: &str) -> Result<Vec<MapEntry>, String> {
    let mut out = Vec::new();
    for (ln, line) in text.lines().enumerate() {
        let line = line.trim();
        if line.is_empty() || line.starts_with('#') || line.starts_with("//") {
            continue;
        }
        let bad = |what: &str| format!("mapping line {}: {}", ln + 1, what);
        let (key, val) = line
            .split_once('=')
            .ok_or_else(|| bad("want `key = value`"))?;
        let key = key.trim();
        let val = val.trim();
        if let Some(rest) = key.strip_prefix("sprite ") {
            let name = rest.trim().trim_start_matches('#').trim().to_string();
            // optional trailing "W H" usage override after the path
            let mut it = val.split_whitespace();
            let path = it.next().unwrap_or("").to_string();
            let usage = match (it.next(), it.next()) {
                (Some(w), Some(h)) => Some((
                    w.parse::<u32>().map_err(|_| bad("bad usage w"))?,
                    h.parse::<u32>().map_err(|_| bad("bad usage h"))?,
                )),
                _ => None,
            };
            out.push(MapEntry::Sprite { name, path, usage });
        } else if let Some(rest) = key.strip_prefix("mesh ") {
            // v51: optional trailing `tex #name` — the atlas texture the
            // mesh's UVs sample. Existing mappings (bare path) parse
            // byte-identically: the binding is additive.
            let mut it = val.split_whitespace();
            let path = it.next().unwrap_or("").to_string();
            let mut tex = None;
            match (it.next(), it.next()) {
                (None, _) => {}
                (Some(k), Some(n)) => {
                    if k != "tex" {
                        return Err(bad("mesh value: want `path [tex #name]`"));
                    }
                    tex = Some(n.trim_start_matches('#').trim().to_string());
                }
                _ => return Err(bad("mesh value: want `path [tex #name]`")),
            }
            out.push(MapEntry::Mesh {
                entity: rest.trim().to_string(),
                path,
                tex,
            });
        } else if let Some(rest) = key.strip_prefix("texture ") {
            // optional trailing "W H" usage override after the path
            let mut it = val.split_whitespace();
            let path = it.next().unwrap_or("").to_string();
            let usage = match (it.next(), it.next()) {
                (Some(w), Some(h)) => {
                    Some((w.parse::<u32>().map_err(|_| bad("bad usage w"))?,
                         h.parse::<u32>().map_err(|_| bad("bad usage h"))?))
                }
                _ => None,
            };
            out.push(MapEntry::Texture { name: rest.trim().to_string(), path, usage });
        } else if let Some(rest) = key.strip_prefix("sfx ") {
            out.push(MapEntry::Sfx { name: rest.trim().trim_start_matches('#').trim().to_string(), path: val.into() });
        } else if let Some(rest) = key.strip_prefix("fx ") {
            // fx #name = burst=600,life=8-40,grav=600,spread=3.5(q8)
            let name = rest.trim().trim_start_matches('#').trim().to_string();
            let mut burst = 128u32;
            let mut life = (16u32, 32u32);
            let mut grav = 0i32;
            let mut spread_q8 = 512u32;
            for kv in val.split(',') {
                let (k, v) = kv.trim().split_once('=').ok_or_else(|| bad("want k=v pairs"))?;
                match k.trim() {
                    "burst" => burst = v.trim().parse().map_err(|_| bad("bad burst"))?,
                    "life" => {
                        let (a, b) = v.trim().split_once('-').ok_or_else(|| bad("life=A-B"))?;
                        life = (
                            a.trim().parse().map_err(|_| bad("bad life a"))?,
                            b.trim().parse().map_err(|_| bad("bad life b"))?,
                        );
                    }
                    "grav" => grav = v.trim().parse().map_err(|_| bad("bad grav"))?,
                    "spread" => {
                        spread_q8 = (v.trim().parse::<f32>().map_err(|_| bad("bad spread"))? * 256.0) as u32;
                    }
                    _ => return Err(bad("unknown fx key")),
                }
            }
            out.push(MapEntry::Fx { name, burst, life, grav, spread_q8 });
        } else {
            return Err(bad("key must start with sprite | mesh | texture | sfx | fx"));
        }
    }
    Ok(out)
}

// ---------------- forgepack ----------------

#[derive(Debug, Clone, Copy, PartialEq)]
pub struct PackSection {
    pub tag: [u8; 4],
    pub index: u32,
    pub len: u32,
}

/// Forgepack writer: "FGP1", u32 count, directory of (tag, index, len),
/// then payloads in directory order. Hosts slice by directory — zero
/// parsing, pure offsets.
#[derive(Default)]
pub struct Forgepack {
    pub dir: Vec<PackSection>,
    pub data: Vec<u8>,
}

impl Forgepack {
    pub fn push(&mut self, tag: &[u8; 4], index: u32, payload: &[u8]) {
        self.dir.push(PackSection { tag: *tag, index, len: payload.len() as u32 });
        self.data.extend_from_slice(payload);
    }
    pub fn emit(&self) -> Vec<u8> {
        let mut o = Vec::with_capacity(8 + self.dir.len() * 12 + self.data.len());
        o.extend_from_slice(b"FGP1");
        o.extend_from_slice(&(self.dir.len() as u32).to_le_bytes());
        for s in &self.dir {
            o.extend_from_slice(&s.tag);
            o.extend_from_slice(&s.index.to_le_bytes());
            o.extend_from_slice(&s.len.to_le_bytes());
        }
        o.extend_from_slice(&self.data);
        o
    }
}

// ---------------- the forge report (print-your-work tradition) ----------------

#[derive(Default)]
pub struct ForgeReport {
    pub textures: Vec<texture::ForgedTexture>,
    pub meshes: Vec<mesh::ForgedMesh>,
    pub audio: Vec<(String, audio::AudioDecision, audio::AudioFacts)>,
    pub table_candidates: Vec<logic::TableCandidate>,
    /// v19: the REAL table plan (purity-proofed, domain-resolved, TBL1-ready)
    pub tables: Vec<tables::TablePlan>,
    /// v19: shader march-count proofs (STEPS = measured, not guessed)
    pub shaders: Vec<wgslpgo::WgslPgo>,
    pub entity_mix: Vec<logic::EntityMix>,
    pub corpus: Option<corpus::CorpusStats>,
    pub libyte_bytes: usize,
    pub forgepack_bytes: usize,
    /// v49: the sealed .lilapak's byte count (LMAN + sections + TOC)
    pub lilapak_bytes: usize,
    /// v29: the atlas page (w, used_h, rect count, occupancy) when any
    /// sprite-bound texture packed
    pub atlas: Option<(u32, u32, u32, f32)>,
}

impl ForgeReport {
    pub fn print(&self, card: &PlatformCard) {
        println!("  forge [card: {}]:", card.name);
        let mut tex_bytes = 0usize;
        let mut tex_src = 0usize;
        for t in &self.textures {
            tex_bytes += t.bytes();
            tex_src += t.source_bytes();
            match &t.format {
                texture::TexFormat::Gradient => println!(
                    "    texture {} ({}x{}): procedural gradient — payload 16B (4 corner texels, GPU bilinear regenerates any resolution){}",
                    t.name, t.facts.w, t.facts.h,
                    if t.sdf.is_some() || t.normal.is_some() { " + derivations" } else { "" }
                ),
                texture::TexFormat::Palette(bits) => println!(
                    "    texture {} ({}x{}): {} uniques -> palette{} ({}B) residual max {} mean {:.2}",
                    t.name, t.w, t.h, t.facts.unique_colors, bits, t.bytes(), t.residual.max, t.residual.mean
                ),
                texture::TexFormat::Pgx => {
                    if let Some(b) = &t.pgx {
                        println!(
                            "    texture {} ({}x{}): PGX — {} flat colors -> {} rect quads ({}B) — texture eliminated, pixel-exact",
                            t.name, t.w, t.h, b.palette.len(), b.rects.len(), t.bytes()
                        )
                    }
                }
                texture::TexFormat::HostBlock(d) => println!(
                    "    texture {} ({}x{}): -> {} (host transcode), pre-quant residual max {}",
                    t.name, t.w, t.h, d, t.residual.max
                ),
                other => println!(
                    "    texture {} ({}x{}): {:?} ({}B) residual max {} mean {:.2}",
                    t.name, t.w, t.h, other, t.bytes(), t.residual.max, t.residual.mean
                ),
            }
            if t.sdf.is_some() {
                println!("      + SDF {}x{} (smooth zoom / 2D shadows / outlines)", t.w, t.h);
            }
            if t.normal.is_some() {
                println!("      + normal map (host dynamic lights on a flat sprite)");
            }
            for n in &t.notes {
                println!("      - {}", n);
            }
        }
        if !self.textures.is_empty() {
            println!(
                "    textures total: {}B shipped vs {}B source ({:.1}%)",
                tex_bytes,
                tex_src,
                100.0 - tex_bytes as f64 / tex_src.max(1) as f64 * 100.0
            );
        }
        // v29: the atlas page — one RGBA32 upload for every sprite-bound
        // texture; rects ride ATLS, PGX sprites ride PGXS (geometry, no texels)
        if let Some((w, h, rects, occ)) = &self.atlas {
            println!(
                "    atlas: {}x{} page ({}B), {} sprite rects, occupancy {:.1}%",
                w, h, w * h * 4, rects, occ * 100.0
            );
        }
        for m in &self.meshes {
            println!(
                "    mesh {}: {} verts -> {} welded ({}B packed, {}B/v), {} tris in {} meshlets, ACMR {:.2} -> {:.2}",
                m.name,
                m.src_verts,
                m.packed.len() / mesh::VERT_BYTES,
                m.packed.len(),
                mesh::VERT_BYTES,
                m.indices.len() / 3,
                m.meshlets.len(),
                m.acmr_before,
                m.acmr_after
            );
            println!(
                "      quantized: {} (max err {:.4} world, normal err {:.2} deg), {} LOD levels",
                m.quantized, m.max_pos_err, m.max_normal_err_deg, m.lods.len()
            );
            // v61: the rig half's report line — the joints, the chassis vs
            // influence split, and the door-law reminder that clips ride
            // the cartridge path
            if let Some(r) = &m.rig {
                let chassis = 12 + r.parents.len() * 4 + r.joint_mats.len() * 64
                    + r.rest_tr.len() * 12
                    + r.rest_rq.len() * 16;
                println!(
                    "      rig: {} joints (RIG1 {}B: {}B chassis + {}B jw @ 12B/v, {} welded rows; clips ride the cartridge path)",
                    r.joint_count,
                    chassis + r.jw.len(),
                    chassis,
                    r.jw.len(),
                    r.jw.len() / 12
                );
            }
        }
        for (name, d, facts) in &self.audio {
            match d {
                audio::AudioDecision::Synth { residual, .. } => println!(
                    "    sfx {}: synth program (residual {:.1}%) — {}B sample RAM saved, {:.2}s source trimmed to fit",
                    name, residual * 100.0, facts.samples * 2, facts.seconds
                ),
                audio::AudioDecision::Harmonic { bytes, snr_db, partials, f0, .. } => println!(
                    "    sfx {}: HRM harmonic voice — {}B partial table (f0 {:.1} Hz, {} partials, SNR {:.1} dB) — a sustained tone as data, not samples",
                    name, bytes, f0, partials, snr_db
                ),
                audio::AudioDecision::Adpcm { bytes, snr_db, loop_len } => println!(
                    "    sfx {}: IMA ADPCM {}B (4:1, SNR {:.1} dB){}",
                    name, bytes, snr_db,
                    loop_len.map(|l| format!(", loop candidate {:.0} ms", l as f32 / 44.1)).unwrap_or_default()
                ),
                audio::AudioDecision::Pcm16 { bytes, reason } => println!(
                    "    sfx {}: RAW PCM16 {}B — {} (flagged, not silent)",
                    name, bytes, reason
                ),
            }
        }
        if !self.table_candidates.is_empty() {
            println!("    logic: {} pure-fn candidates (v18 report):", self.table_candidates.len());
            for c in self.table_candidates.iter().take(6) {
                println!("      fn {}({}) — {} entries precomputable", c.name, c.params.join(", "), c.entries);
            }
        }
        if !self.tables.is_empty() {
            println!("    tables (v19 execution-as-data):");
            for t in &self.tables {
                match &t.status {
                    tables::TableStatus::Promoted { spot_verify } => println!(
                        "      fn {} [{}] {} entries {} — calls become loads{}",
                        t.name, t.fn_idx, t.entries,
                        if t.n_args == 2 {
                            format!("[{}..{}]x[{}..{}]", t.lo[0], t.hi[0], t.lo[1], t.hi[1])
                        } else {
                            format!("[{}..{}]", t.lo[0], t.hi[0])
                        },
                        if *spot_verify { " (spot-verified on first hits)" } else { "" }
                    ),
                    tables::TableStatus::NeedsMine => println!(
                        "      fn {} [{}] pure + valued — mine the corpus to promote (--mine-file)",
                        t.name, t.fn_idx
                    ),
                    tables::TableStatus::Skipped(why) => println!(
                        "      fn {} [{}] skipped: {}", t.name, t.fn_idx, why
                    ),
                }
            }
        }
        if !self.shaders.is_empty() {
            println!("    shaders (v19 march-count PGO):");
            for s in &self.shaders {
                println!(
                    "      sdf {}: {} steps (max settling {} over {} rays, {} diffs) — measured, not guessed",
                    s.name, s.steps, s.max_required, s.rays, s.diffs
                );
            }
        }
        for e in &self.entity_mix {
            println!(
                "    entity {}: {} fields{} — mesh-ready",
                e.name,
                e.fields,
                e.fsm.as_ref().map(|f| format!(", fsm {}", f)).unwrap_or_default()
            );
        }
        if let Some(c) = &self.corpus {
            println!(
                "    corpus: {} movies, {} frames ({:.0}s), input coverage {}/32 bits, {} distinct masks, digest {:016x}",
                c.movies, c.total_frames, c.total_seconds, c.input_bits_used, c.distinct_masks, c.digest
            );
        }
        println!(
            "    game.lilamanifest + game.forgepack + game.lilapak: {}B + {}B + {}B — cartridge unchanged ({}B)",
            self.libyte_bytes, self.forgepack_bytes, self.lilapak_bytes, self.libyte_bytes
        );
    }
}

// ---------------- the verb ----------------

pub struct ForgeOutput {
    pub manifest: String,
    pub forgepack: Vec<u8>,
    /// v49 (P26.1): the sealed pack — the manifest + every forgepack
    /// section as sha256-locked regions. Written as game.lilapak; the
    /// runtime consumer (lila_pak_* C ABI) verifies and serves it.
    pub lilapak: Vec<u8>,
    pub report: ForgeReport,
    /// v19: fn indices worth runtime mining (pure + valued, arity 1-2).
    /// One index per line — the runner's --mine list consumes this file.
    pub minelist: Vec<u16>,
}

#[allow(clippy::too_many_arguments)]
pub fn run(
    prog: &Program,
    atom_names: &[String],
    libyte: &[u8],
    mapping_text: &str,
    corpus_movies: &[Vec<u8>],
    base_dir: &Path,
    card: &PlatformCard,
    fn_table: &[(String, u8)],
    // v23.6 BAKED-TABLE f64 RETURNS: (array id of `__ret64`, per-fn slots).
    // Present iff any fn returns f64 — plan() bakes/probes the (lo, hi)
    // result pair through this channel.
    ret64: Option<(u16, Vec<Option<u16>>)>,
    // v23.7 VEC4FIXED RETURNS: (array id of `__ret128`, per-fn slots).
    // Present iff any fn returns vec4fixed — plan() uses this to SKIP those
    // fns loudly (a probe cache stores one cell; a vec4 result is four).
    ret128: Option<(u16, Vec<Option<u16>>)>,
    mine_file: Option<&[u8]>,
) -> Result<ForgeOutput, String> {
    let mapping = parse_mapping(mapping_text)?;
    let usage = logic::mine_usage(prog);

    // corpus
    let mut movies = Vec::new();
    for (i, m) in corpus_movies.iter().enumerate() {
        movies.push(corpus::parse_movie(m).map_err(|e| format!("corpus[{}]: {}", i, e))?);
    }
    let cstats = if movies.is_empty() { None } else { Some(corpus::stats(&movies)) };

    // resolve atom ids by name
    let atom_id = |name: &str| -> Option<u16> {
        atom_names.iter().position(|n| n == name).map(|i| i as u16)
    };
    let sprite_index_of_atom = |atom: u16| -> Option<usize> {
        prog.sprites.iter().position(|s| s.atom == atom)
    };

    let mut report = ForgeReport::default();
    let mut pack = Forgepack::default();
    let mut tex_i = 0u32;
    let mut mesh_i = 0u32;
    let mut aud_i = 0u32;
    // v29 ATLAS candidates: (sprite_index, tex_ordinal, w, h, decoded RGBA)
    // for sprite-bound, atlas-decodable formats (everything except PGX —
    // PGX's texture IS geometry, and host-block payloads are raw RGBA32
    // the host may still transcode per-section; the page is the universal
    // floor). Collected during the textures loop, packed after it.
    let mut atlas_candidates: Vec<(usize, u32, u32, u32, img::Surface)> = Vec::new();
    // v51: (name, tex_ordinal) of every texture that lands an ATLAS rect —
    // the mesh `tex #name` binding resolves against this (a standalone or
    // PGX texture has no rect to sample, so it cannot be mesh-bound).
    let mut atlas_tex_by_name: Vec<(String, u32)> = Vec::new();
    // v29 PGX candidates: (sprite_index, tex_ordinal) — the GPU host builds
    // rect-quad geometry from the PGX1 section instead of sampling pixels.
    let mut pgx_sprites: Vec<(usize, u32)> = Vec::new();
    let mut manifest = Json::new();
    manifest.raw(
        "forge",
        "1",
    );
    manifest.raw("card", &format!("\"{}\"", card.name));
    manifest.str("libyte_sha256", &sha256(libyte));
    if let Some(c) = &cstats {
        manifest.obj("corpus");
        manifest.num("movies", c.movies as i64);
        manifest.num("frames", c.total_frames as i64);
        manifest.fnum("seconds", c.total_seconds);
        manifest.num("input_bits_used", c.input_bits_used as i64);
        manifest.fnum("input_coverage", c.input_coverage);
        manifest.num("distinct_masks", c.distinct_masks as i64);
        manifest.str("digest", &format!("{:016x}", c.digest));
        manifest.end_obj();
    }
    manifest.arr("textures");
    for entry in &mapping {
        let path = base_dir.join(match entry {
            MapEntry::Sprite { path, .. } => path,
            MapEntry::Texture { path, .. } => path,
            _ => continue,
        });
        let (name, sprite_atom, usage_override) = match entry {
            MapEntry::Sprite { name, usage, .. } => {
                let atom = atom_id(name).ok_or(format!("sprite #{} not found", name))?;
                (name.clone(), Some(atom), *usage)
            }
            MapEntry::Texture { name, usage, .. } => (name.clone(), None, *usage),
            _ => unreachable!(),
        };
        let bytes = std::fs::read(&path).map_err(|e| format!("{}: {}", path.display(), e))?;
        let surface = img::decode(&bytes)
            .map_err(|e| format!("{}: {}", path.display(), e))?;
        let mut policy = card.tex.clone();
        if let Some(u) = usage_override {
            policy.usage = Some(u);
        } else if let Some(atom) = sprite_atom {
            // usage mining: this sprite's conservative on-screen ceiling
            policy.usage = usage.sprite.get(&atom).copied();
        }
        let tex = texture::forge_texture(&name, &surface, &policy)?;
        // v29: collect the atlas/PGX candidates for the post-loop pack.
        // The decode reuses the SAME reference decoder the residual was
        // measured with — what ships in the page is exactly what the
        // decision verified, not a second implementation.
        if let Some(atom) = sprite_atom {
            if let Some(si) = sprite_index_of_atom(atom) {
                if tex.pgx.is_some() {
                    pgx_sprites.push((si, tex_i));
                } else {
                    let pal = tex.palette.clone().unwrap_or_default();
                    let decoded = texture::decode_with(
                        &surface, &tex.format, &pal, &tex.data, tex.w, tex.h,
                    );
                    atlas_candidates.push((si, tex_i, tex.w, tex.h, decoded));
                    atlas_tex_by_name.push((name.clone(), tex_i));
                }
            }
        }
        // forgepack sections. EVERY section of this texture — main payload
        // AND satellites — carries the SAME index: the texture's ordinal in
        // the manifest's textures[] array. (The old code incremented tex_i
        // BEFORE pushing BANK/TSDF/TNRM, so every satellite landed on
        // index+1 — a host decoding by (tag, index) found no BANK for any
        // PALT texture and attached each SDF/normal map to its NEIGHBOR.
        // Unsurfaced until a host actually decoded the pack.)
        let sec_i = tex_i;
        let fmt_tag: [u8; 4] = match &tex.format {
            texture::TexFormat::Palette(_) => *b"PALT",
            texture::TexFormat::R8 => *b"TR08",
            texture::TexFormat::A8 => *b"TA08",
            texture::TexFormat::Rgb565 => *b"T565",
            texture::TexFormat::Rgba32 => *b"TRGB",
            texture::TexFormat::Gradient => *b"TGRD",
            texture::TexFormat::HostBlock(_) => *b"THST",
            // PGX's payload self-contains w/h (it is a complete section)
            texture::TexFormat::Pgx => *b"PGX1",
        };
        if !tex.data.is_empty() {
            if matches!(tex.format, texture::TexFormat::Pgx) {
                // complete section, no w/h wrapper
                pack.push(&fmt_tag, sec_i, &tex.data);
            } else {
                let mut payload = vec![];
                payload.extend_from_slice(&tex.w.to_le_bytes());
                payload.extend_from_slice(&tex.h.to_le_bytes());
                payload.extend_from_slice(&tex.data);
                pack.push(&fmt_tag, sec_i, &payload);
            }
            tex_i += 1;
        }
        if let Some(pal) = &tex.palette {
            let mut payload = vec![];
            payload.extend_from_slice(&(pal.len() as u32).to_le_bytes());
            for c in pal {
                payload.extend_from_slice(c);
            }
            pack.push(b"BANK", sec_i, &payload);
        }
        if let Some(sdf) = &tex.sdf {
            let mut payload = vec![];
            payload.extend_from_slice(&tex.w.to_le_bytes());
            payload.extend_from_slice(&tex.h.to_le_bytes());
            payload.extend_from_slice(sdf);
            pack.push(b"TSDF", sec_i, &payload);
        }
        if let Some(nrm) = &tex.normal {
            let mut payload = vec![];
            payload.extend_from_slice(&tex.w.to_le_bytes());
            payload.extend_from_slice(&tex.h.to_le_bytes());
            payload.extend_from_slice(nrm);
            pack.push(b"TNRM", sec_i, &payload);
        }
        // manifest entry
        manifest.obj_anon();
        manifest.str("name", &tex.name);
        if let Some(a) = sprite_atom {
            manifest.num("sprite_atom", a as i64);
            if let Some(si) = sprite_index_of_atom(a) {
                manifest.num("sprite_index", si as i64);
            }
        }
        let fmt_name = match &tex.format {
            texture::TexFormat::Palette(b) => format!("palette{}", b),
            texture::TexFormat::R8 => "r8".into(),
            texture::TexFormat::A8 => "a8".into(),
            texture::TexFormat::Rgb565 => "rgb565".into(),
            texture::TexFormat::Rgba32 => "rgba32".into(),
            texture::TexFormat::Gradient => "gradient".into(),
            texture::TexFormat::HostBlock(d) => format!("host:{}", d),
            texture::TexFormat::Pgx => "pgx".into(),
        };
        manifest.str("format", &fmt_name);
        manifest.num("w", tex.w as i64);
        manifest.num("h", tex.h as i64);
        manifest.num("bytes", tex.bytes() as i64);
        manifest.num("source_bytes", tex.source_bytes() as i64);
        manifest.num("residual_max", tex.residual.max as i64);
        manifest.fnum("residual_mean", tex.residual.mean);
        if let Some(u) = policy.usage {
            manifest.num("usage_w", u.0 as i64);
            manifest.num("usage_h", u.1 as i64);
        }
        if tex.sdf.is_some() {
            manifest.raw("sdf", "true");
        }
        if tex.normal.is_some() {
            manifest.raw("normal", "true");
        }
        if let Some(b) = &tex.pgx {
            manifest.num("pgx_rects", b.rects.len() as i64);
            manifest.num("pgx_colors", b.palette.len() as i64);
        }
        manifest.raw(
            "render",
            &format!(
                "{{\"kind\":\"{}\"}}",
                if tex.pgx.is_some() {
                    "pgx"
                } else if sprite_atom.is_some() {
                    "quad"
                } else {
                    "texture"
                }
            ),
        );
        manifest.end_obj();
        report.textures.push(tex);
    }
    manifest.end_arr();

    // ---- v29: THE ATLAS PAGE (one RGBA32 upload for every sprite-bound
    // texture FORGE decided) ----------------------------------------------
    // Deterministic skyline shelf: candidates sorted by height desc, then
    // width desc, then declaration order (the sort is stable, so equal
    // keys keep first-declaration). The page ships the USED ROWS ONLY
    // (used_height) — a host uploads it once and binds it for the whole
    // frame; per-sprite rects ride the ATLS section (zero-parse-cost:
    // u16 count + 12B rows keyed by sprite id) and the manifest's readable
    // "atlas" object. Sections carry index u32::MAX — the reserved page
    // marker no texture ordinal can collide with.
    if !atlas_candidates.is_empty() || !pgx_sprites.is_empty() {
        const ATLAS_W: u32 = 1024;
        const ATLAS_H: u32 = 1024;
        let mut order: Vec<usize> = (0..atlas_candidates.len()).collect();
        order.sort_by(|&a, &b| {
            // height desc, then width desc, then declaration: candidates are
            // (sprite, tex_i, w, h, decoded); stable sort keeps first-appearance
            let (_, ea, wa, ha, _) = &atlas_candidates[a];
            let (_, eb, wb, hb, _) = &atlas_candidates[b];
            hb.cmp(ha).then(wb.cmp(wa)).then(ea.cmp(eb))
        });
        let mut builder = texture::AtlasBuilder::new(ATLAS_W, ATLAS_H);
        let mut page: Vec<u8> = Vec::new();
        let mut rows: Vec<(usize, u32, texture::Rect)> = Vec::new();
        for &ci in &order {
            let (si, ti, w, h, _) = &atlas_candidates[ci];
            let rect = builder.alloc(*w, *h).map_err(|e| {
                format!(
                    "atlas: sprite {} texture ({}x{}): {} — raise ATLAS_W/H or drop textures",
                    si, w, h, e
                )
            })?;
            rows.push((*si, *ti, rect));
        }
        let used_h = builder.used_height().max(4);
        page.reserve((ATLAS_W * used_h * 4) as usize);
        for _ in 0..(ATLAS_W * used_h * 4) {
            page.push(0);
        }
        let mut blit = |rect: texture::Rect, decoded: &img::Surface| {
            for y in 0..rect.h {
                for x in 0..rect.w {
                    let p = decoded.px(x, y);
                    let dst = ((rect.y + y) * ATLAS_W + rect.x + x) as usize * 4;
                    page[dst] = p.r;
                    page[dst + 1] = p.g;
                    page[dst + 2] = p.b;
                    page[dst + 3] = p.a;
                }
            }
        };
        for (oi, &ci) in order.iter().enumerate() {
            let (_, _, _, _, decoded) = &atlas_candidates[ci];
            blit(rows[oi].2, decoded);
        }
        // ATL1: w u32, h u32, then RGBA rows
        let mut atl1 = Vec::with_capacity(8 + page.len());
        atl1.extend_from_slice(&ATLAS_W.to_le_bytes());
        atl1.extend_from_slice(&used_h.to_le_bytes());
        atl1.extend_from_slice(&page);
        pack.push(b"ATL1", u32::MAX, &atl1);
        // ATLS: u16 count + rows {sprite u16, tex u16, x,y,w,h u16}
        let mut atls = Vec::new();
        atls.extend_from_slice(&(rows.len() as u16).to_le_bytes());
        for (si, ti, r) in &rows {
            atls.extend_from_slice(&(*si as u16).to_le_bytes());
            atls.extend_from_slice(&(*ti as u16).to_le_bytes());
            for v in [r.x, r.y, r.w, r.h] {
                atls.extend_from_slice(&(v as u16).to_le_bytes());
            }
        }
        pack.push(b"ATLS", u32::MAX, &atls);
        // PGXS: u16 count + rows {sprite u16, tex u16}
        let mut pgxs = Vec::new();
        pgxs.extend_from_slice(&(pgx_sprites.len() as u16).to_le_bytes());
        for (si, ti) in &pgx_sprites {
            pgxs.extend_from_slice(&(*si as u16).to_le_bytes());
            pgxs.extend_from_slice(&(*ti as u16).to_le_bytes());
        }
        pack.push(b"PGXS", u32::MAX, &pgxs);
        // the manifest's readable mirror (decisions lockfile)
        manifest.obj("atlas");
        manifest.num("w", ATLAS_W as i64);
        manifest.num("h", used_h as i64);
        manifest.num("rects", rows.len() as i64);
        manifest.num("pgx_sprites", pgx_sprites.len() as i64);
        manifest.fnum("occupancy", builder.occupancy());
        manifest.arr("placements");
        for (si, ti, r) in &rows {
            manifest.obj_anon();
            manifest.num("sprite_index", *si as i64);
            manifest.num("tex", *ti as i64);
            manifest.num("x", r.x as i64);
            manifest.num("y", r.y as i64);
            manifest.num("rw", r.w as i64);
            manifest.num("rh", r.h as i64);
            manifest.end_obj();
        }
        manifest.end_arr();
        manifest.end_obj();
        report.atlas = Some((ATLAS_W, used_h, rows.len() as u32, builder.occupancy()));
    }

    manifest.arr("meshes");
    for entry in &mapping {
        let MapEntry::Mesh { entity, path, tex } = entry else { continue };
        // v51: resolve the optional `tex #name` binding to the texture's
        // ordinal in textures[] — the manifest's render block records it,
        // and the host pairs it with the ATLS row (same tex field) to get
        // the atlas rect the mesh's UVs sample. Loud when the name is not
        // a forged atlas texture (unknown name / standalone / PGX).
        let tex_binding = match tex {
            Some(name) => match atlas_tex_by_name.iter().find(|(n, _)| n == name) {
                Some((_, ord)) => format!(",\"tex\":{}", ord),
                None => {
                    return Err(format!(
                        "mesh {}: tex #{} is not a sprite-bound atlas texture \
                         (unknown name, standalone `texture` entry, or PGX — \
                         no ATLS rect to sample)",
                        entity, name
                    ))
                }
            },
            None => String::new(),
        };
        // v58: the mapping path may carry a `#mesh-name` selector — split
        // BEFORE the join/read (the forge door's twin of the DSL's
        // `mesh x from "file.gltf#wing"`); malformed selectors fire loud.
        let (file_path, selector) = crate::forge::gltf::split_mesh_selector(path)
            .map_err(|e| format!("mesh {}: {}", entity, e))?;
        let full = base_dir.join(&file_path);
        // v46: the shared door — OBJ text (unchanged) or glTF/GLB (P26.2).
        // The manifest row stays byte-stable for OBJ inputs (the notes go to
        // the build log, where a dropped COLOR_0 or material is reviewed).
        let (m, skin, notes) = mesh::load_mesh_file(&full, selector.as_deref())?;
        for n in &notes {
            println!("{}: {}: {}", path, entity, n);
        }
        let forged = mesh::forge_mesh(entity, &m, skin.as_ref(), &card.mesh)?;
        let blob = mesh::emit(&forged);
        pack.push(b"MESH", mesh_i, &blob);
        // v61: the rig rides as RIG1#mesh_i — the SAME ordinal as its MESH
        // half (the pairing law every reader checks; the pak builder packs
        // any section, the runtime skips non-MESH regions, so the sealed
        // .lilapak needs zero new bytes anywhere). The manifest row stays
        // UNTOUCHED (zero manifest bytes — the v59 pins hold bit-exact): a
        // host discovers the rig by looking RIG1#i up next to the MESH#i
        // it already renders.
        if let Some(rig) = &forged.rig {
            pack.push(b"RIG1", mesh_i, &mesh::emit_rig(rig));
        }
        manifest.obj_anon();
        manifest.str("entity", &forged.name);
        manifest.num("verts", (forged.packed.len() / mesh::VERT_BYTES) as i64);
        manifest.num("tris", (forged.indices.len() / 3) as i64);
        manifest.num("src_verts", forged.src_verts as i64);
        manifest.num("meshlets", forged.meshlets.len() as i64);
        manifest.num("lods", forged.lods.len() as i64);
        manifest.fnum("acmr_before", forged.acmr_before);
        manifest.fnum("acmr_after", forged.acmr_after);
        manifest.fnum("max_pos_err", forged.max_pos_err);
        manifest.fnum("max_normal_err_deg", forged.max_normal_err_deg);
        manifest.raw("quantized", if forged.quantized { "true" } else { "false" });
        manifest.raw("render", &format!("{{\"kind\":\"mesh\"{}}}", tex_binding));
        manifest.end_obj();
        report.meshes.push(forged);
        mesh_i += 1;
    }
    manifest.end_arr();

    manifest.arr("audio");
    for entry in &mapping {
        let MapEntry::Sfx { name, path } = entry else { continue };
        let full = base_dir.join(path);
        let bytes = std::fs::read(&full).map_err(|e| format!("{}: {}", full.display(), e))?;
        let (decision, facts) = audio::forge_audio(name, &bytes, &card.audio)?;
        // v19: the harmonic voice ships as an HRM1 section (a ~60B partial
        // table, infinite sustain — the sustained-tone gap ADPCM used to eat)
        if let audio::AudioDecision::Harmonic { .. } = &decision {
            let pcm = crate::opt::audio::parse_wav(&bytes)?;
            let keep_from = facts.lead_silence.min(pcm.samples.len().saturating_sub(1));
            let keep_to = pcm.samples.len().saturating_sub(facts.tail_silence);
            let trimmed = &pcm.samples[keep_from..keep_to];
            if let Some(v) = audio::fit_harmonic(trimmed, pcm.sr, card.audio.hrm_max_partials) {
                pack.push(b"HRM1", aud_i, &audio::emit_harmonic(&v, pcm.sr));
            }
        }
        if let audio::AudioDecision::Adpcm { .. } = &decision {
            // bank the encoded sample (re-encode to attach loop facts)
            let pcm = crate::opt::audio::parse_wav(&bytes)?;
            let keep_from = facts.lead_silence.min(pcm.samples.len().saturating_sub(1));
            let keep_to = pcm.samples.len().saturating_sub(facts.tail_silence);
            let to_i16 = |v: f32| (v.clamp(-1.0, 1.0) * 32767.0).round() as i16;
            let pcm16: Vec<i16> = pcm.samples[keep_from..keep_to].iter().map(|&v| to_i16(v)).collect();
            let enc = audio::adpcm_encode(&pcm16);
            let mut payload = vec![];
            payload.extend_from_slice(&(pcm.sr.to_le_bytes()));
            payload.extend_from_slice(&(pcm16.len() as u32).to_le_bytes());
            payload.extend_from_slice(&facts.loop_len.unwrap_or(0).to_le_bytes());
            payload.extend_from_slice(&enc);
            pack.push(b"ADPC", aud_i, &payload);
        }
        manifest.obj_anon();
        manifest.str("name", name);
        let (kind, note) = match &decision {
            audio::AudioDecision::Synth { residual, .. } => {
                ("synth", format!("residual {:.1}%", residual * 100.0))
            }
            audio::AudioDecision::Harmonic { snr_db, partials, f0, .. } => {
                ("harmonic", format!("f0 {:.1} Hz, {} partials, SNR {:.1} dB", f0, partials, snr_db))
            }
            audio::AudioDecision::Adpcm { snr_db, .. } => ("adpcm", format!("SNR {:.1} dB", snr_db)),
            audio::AudioDecision::Pcm16 { reason, .. } => ("pcm16", reason.clone()),
        };
        manifest.str("decision", kind);
        manifest.str("note", &note);
        manifest.fnum("seconds", facts.seconds);
        if facts.loop_len.is_some() {
            manifest.raw("loop", "true");
        }
        manifest.end_obj();
        report.audio.push((name.clone(), decision, facts));
        aud_i += 1;
    }
    manifest.end_arr();

    // fx rules (token reinterpretation — the cosmetic layer's contract)
    manifest.arr("fx");
    for entry in &mapping {
        let MapEntry::Fx { name, burst, life, grav, spread_q8 } = entry else { continue };
        let Some(atom) = atom_id(name) else { continue };
        manifest.obj_anon();
        manifest.str("name", name);
        manifest.num("sprite_atom", atom as i64);
        manifest.num("burst", *burst as i64);
        manifest.num("life_min", life.0 as i64);
        manifest.num("life_max", life.1 as i64);
        manifest.num("grav_q8", *grav as i64);
        manifest.num("spread_q8", *spread_q8 as i64);
        manifest.raw("render", "{\"kind\":\"fx\"}");
        manifest.end_obj();
    }
    manifest.end_arr();

    // ---- v19 TABLES: execution becomes data ----
    // purity fixpoint + domains (mined if available) + TBL1 pack sections.
    // The pack carries DECISIONS (domains, ~20B); the VM bakes VALUES at
    // install by running the real fn once per entry. No second implementation.
    let mine = match mine_file {
        Some(bytes) => Some(tables::parse_mine(bytes)?),
        None => None,
    };
    let table_plan = tables::plan(prog, fn_table, ret64.as_ref(), ret128.as_ref(), mine.as_ref());
    let minelist = tables::minelist(prog, fn_table, ret64.as_ref(), ret128.as_ref());
    let mut tbl_i = 0u32;
    manifest.arr("tables");
    for t in &table_plan {
        if let tables::TableStatus::Promoted { .. } = t.status {
            pack.push(b"TBL1", tbl_i, &t.payload);
            tbl_i += 1;
        }
        manifest.obj_anon();
        manifest.str("fn", &t.name);
        manifest.num("fn_idx", t.fn_idx as i64);
        manifest.num("args", t.n_args as i64);
        match &t.status {
            tables::TableStatus::Promoted { spot_verify } => {
                manifest.str("decision", "table");
                manifest.num("entries", t.entries as i64);
                manifest.num("lo0", t.lo[0] as i64);
                manifest.num("hi0", t.hi[0] as i64);
                if t.n_args == 2 {
                    manifest.num("lo1", t.lo[1] as i64);
                    manifest.num("hi1", t.hi[1] as i64);
                }
                manifest.raw("spot_verify", if *spot_verify { "true" } else { "false" });
                manifest.str(
                    "note",
                    "domains shipped; the VM bakes values at install (bake = execution of the real fn)",
                );
            }
            tables::TableStatus::NeedsMine => {
                manifest.str("decision", "needs-mine");
            }
            tables::TableStatus::Skipped(why) => {
                manifest.str("decision", "skipped");
                manifest.str("note", why);
            }
        }
        manifest.end_obj();
    }
    manifest.end_arr();

    // ---- v19 SHADER PGO: the march loop trip count becomes a measured
    // constant. The camera is a pure function of time; time is corpus-
    // recorded; so the exact ray set is known. March it on the CPU with the
    // same math, prove the settling count, emit the specialized WGSL (still
    // naga-validated — a broken shader breaks the forge).
    let corpus_seconds = cstats.as_ref().map(|c| c.total_seconds).unwrap_or(0.0);
    let mut shader_i = 0u32;
    let mut shader_pgo = Vec::new();
    manifest.arr("shaders");
    for sd in &prog.sdfs {
        let root = crate::opt::sdf::fold(sd.root.clone());
        let root = crate::opt::sdf::prune(root);
        let (root, _blends) = crate::opt::sdf::consolidate(root);
        let decl = crate::opt::sdf::SdfDecl { root, ..sd.clone() };
        let pgo = wgslpgo::specialize(&decl, corpus_seconds);
        let out = crate::opt::wgsl::emit_with_steps(&decl, pgo.steps);
        crate::opt::wgsl::validate_wgsl(&out.main_wgsl, &decl.name)?;
        if let Some(hud) = &out.hud_wgsl {
            crate::opt::wgsl::validate_wgsl(hud, &format!("{}_hud", decl.name))?;
        }
        pack.push(b"WGSL", shader_i, out.main_wgsl.as_bytes());
        if let Some(hud) = &out.hud_wgsl {
            pack.push(b"WSHD", shader_i, hud.as_bytes());
        }
        manifest.obj_anon();
        manifest.str("name", &pgo.name);
        manifest.num("steps", pgo.steps as i64);
        manifest.num("max_required", pgo.max_required as i64);
        manifest.num("rays", pgo.rays as i64);
        manifest.num("diffs", pgo.diffs as i64);
        manifest.raw("verified", if pgo.diffs == 0 { "true" } else { "false" });
        manifest.str(
            "note",
            "march trip count measured over the corpus camera path (CPU-marched, reference-verified)",
        );
        manifest.end_obj();
        shader_pgo.push(pgo);
        shader_i += 1;
    }
    manifest.end_arr();

    // logic + usage sections
    let candidates = logic::table_candidates(prog);
    let mix = logic::entity_mix(prog);
    manifest.arr("table_candidates");
    for c in &candidates {
        manifest.obj_anon();
        manifest.str("fn", &c.name);
        manifest.num("entries", c.entries as i64);
        manifest.end_obj();
    }
    manifest.end_arr();
    manifest.obj("usage");
    let mut sorted: BTreeMap<u16, (u32, u32)> = BTreeMap::new();
    for (k, v) in &usage.sprite {
        sorted.insert(*k, *v);
    }
    for (atom, (w, h)) in &sorted {
        manifest.raw(
            &atom.to_string(),
            &format!("[{}, {}]", w, h),
        );
    }
    manifest.end_obj();

    report.table_candidates = candidates;
    report.tables = table_plan;
    report.shaders = shader_pgo;
    report.entity_mix = mix;
    report.corpus = cstats;
    report.libyte_bytes = libyte.len();
    report.forgepack_bytes = pack.data.len();

    // forgepack sha256 pins the manifest to the bytes
    let pack_bytes = pack.emit();
    manifest.str("forgepack_sha256", &sha256(&pack_bytes));
    let m = manifest.into_string();
    // wrap in the root object (hosts parse with stdlib JSON)
    let m = format!("{{\n{}}}", m.trim_end());
    // v49 (P26.1): the sealed pack — the manifest rides INSIDE as region
    // 0 (LMAN), every forgepack section follows byte-identical, each
    // region sha256-locked, the TOC digest-locked by the header.
    let lilapak = pak::build(&m, &pack);
    report.lilapak_bytes = lilapak.len();
    Ok(ForgeOutput { manifest: m, forgepack: pack_bytes, lilapak, report, minelist })
}

// ---------------- tests ----------------

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn sha256_known_vectors() {
        assert_eq!(
            sha256(b""),
            "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855"
        );
        assert_eq!(
            sha256(b"abc"),
            "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad"
        );
        assert_eq!(
            sha256(b"The quick brown fox jumps over the lazy dog"),
            "d7a8fbb307d7809469ca9abcb0082e4f8d5651e46d3cdb762d02d0bf37c9e592"
        );
    }

    #[test]
    fn mapping_parses_all_kinds() {
        let m = parse_mapping(
            "# comment\nsprite #ship = art/ship.qoi\nmesh Drone = art/drone.obj\n\
             texture bg = art/bg.qoi 512 288\nsfx #boom = art/boom.wav\n\
             fx #spark = burst=600,life=8-40,grav=600,spread=3.5\n",
        )
        .unwrap();
        assert_eq!(m.len(), 5);
        assert!(matches!(&m[0], MapEntry::Sprite { name, .. } if name == "ship"));
        assert!(matches!(&m[1], MapEntry::Mesh { entity, tex: None, .. } if entity == "Drone"));
        assert!(matches!(&m[2], MapEntry::Texture { usage: Some((512, 288)), .. }));
        assert!(matches!(&m[3], MapEntry::Sfx { name, .. } if name == "boom"));
        assert!(matches!(&m[4], MapEntry::Fx { burst: 600, life: (8, 40), grav: 600, .. }));
    }

    #[test]
    fn mapping_parses_mesh_tex_binding() {
        // v51: `mesh E = path tex #name` — the '#' is optional (the sprite
        // family's trim discipline), a bare path parses tex: None.
        let m = parse_mapping("mesh Quilt = quilt.obj tex #tex0\n").unwrap();
        assert!(matches!(&m[0], MapEntry::Mesh { entity, tex: Some(t), .. } if entity == "Quilt" && t == "tex0"));
        let m = parse_mapping("mesh Q = q.obj tex tex1\n").unwrap();
        assert!(matches!(&m[0], MapEntry::Mesh { tex: Some(t), .. } if t == "tex1"));
        // unknown trailing keyword / missing name -> loud
        assert!(parse_mapping("mesh Q = q.obj pal #x\n").is_err());
        assert!(parse_mapping("mesh Q = q.obj tex\n").is_err());
        // glTF paths with no binding stay byte-identical
        let m = parse_mapping("mesh Lattice = ../forge_mesh/lattice.gltf\n").unwrap();
        assert!(matches!(&m[0], MapEntry::Mesh { tex: None, .. }));
    }

    #[test]
    fn mapping_rejects_garbage() {
        assert!(parse_mapping("ship = x").is_err());
        assert!(parse_mapping("fx #x = life=8").is_err()); // life=A-B
    }

    #[test]
    fn forgepack_layout() {
        let mut p = Forgepack::default();
        p.push(b"TEXA", 0, &[1, 2, 3]);
        p.push(b"MESH", 1, &[4]);
        let b = p.emit();
        assert_eq!(&b[0..4], b"FGP1");
        assert_eq!(u32::from_le_bytes([b[4], b[5], b[6], b[7]]), 2);
        // directory: 12B each, payloads after
        assert_eq!(b[8 + 12 + 12..], [1, 2, 3, 4]);
    }

    #[test]
    fn cards_exist() {
        assert!(PlatformCard::get("desktop").is_ok());
        assert!(PlatformCard::get("mobile").is_ok());
        assert!(PlatformCard::get("cloud_min").is_ok());
        assert!(PlatformCard::get("wat").is_err());
    }

    // ---------------- v29: the atlas page ----------------

    #[test]
    fn atlas_packer_deterministic_and_disjoint() {
        // same sizes, same order -> same rects; rects never overlap; the
        // 1px pad keeps neighbors off each other; used_height is honest.
        let sizes: Vec<(u32, u32)> = vec![(128, 128), (64, 64), (64, 64), (8, 8), (100, 40)];
        let mut a = texture::AtlasBuilder::new(1024, 1024);
        let mut rects_a = Vec::new();
        for (w, h) in &sizes {
            rects_a.push(a.alloc(*w, *h).unwrap());
        }
        let mut b = texture::AtlasBuilder::new(1024, 1024);
        let rects_b: Vec<texture::Rect> =
            sizes.iter().map(|(w, h)| b.alloc(*w, *h).unwrap()).collect();
        assert_eq!(rects_a, rects_b, "same input must pack identically");
        // pairwise disjoint (with the 1px pad the CONTENT rects are strict
        // subsets of the allocated cells, so disjoint cells -> disjoint rects)
        for i in 0..rects_a.len() {
            for j in (i + 1)..rects_a.len() {
                let r = rects_a[i];
                let s = rects_a[j];
                let disjoint = r.x + r.w <= s.x || s.x + s.w <= r.x
                    || r.y + r.h <= s.y || s.y + s.h <= r.y;
                assert!(disjoint, "rects {} and {} overlap", i, j);
            }
        }
        // every rect inside the page; used_height covers them all
        for r in &rects_a {
            assert!(r.x + r.w <= 1024 && r.y + r.h <= 1024);
        }
        let uh = a.used_height();
        assert!(uh >= rects_a.iter().map(|r| r.y + r.h).max().unwrap());
        assert!(uh <= 1024);
        // the fixture's layout: the 128x128 (tallest) starts at y=0 and the
        // 8x8 packs next to it on the same shelf — the used height is the
        // 128 shelf + the next shelf's 64, both under the pad semantics
        assert!(uh > 128, "used_height {} must cover the second shelf", uh);
    }

    #[test]
    fn atlas_sections_layout() {
        // ATL1: w u32, h u32, RGBA rows; ATLS: u16 count + 12B rows;
        // PGXS: u16 count + 4B rows — the zero-parse-cost shapes the GPU
        // host slices by (hosting/examples/wgpu_host depends on this).
        let mut pack = Forgepack::default();
        let w = 16u32;
        let h = 4u32;
        let mut atl1 = Vec::new();
        atl1.extend_from_slice(&w.to_le_bytes());
        atl1.extend_from_slice(&h.to_le_bytes());
        atl1.extend_from_slice(&vec![0u8; (w * h * 4) as usize]);
        pack.push(b"ATL1", u32::MAX, &atl1);
        let mut atls = Vec::new();
        atls.extend_from_slice(&1u16.to_le_bytes());
        atls.extend_from_slice(&0u16.to_le_bytes()); // sprite
        atls.extend_from_slice(&0u16.to_le_bytes()); // tex
        for v in [1u16, 1, 8, 8] {
            atls.extend_from_slice(&v.to_le_bytes()); // x y w h (u16 each)
        }
        pack.push(b"ATLS", u32::MAX, &atls);
        let mut pgxs = Vec::new();
        pgxs.extend_from_slice(&1u16.to_le_bytes());
        pgxs.extend_from_slice(&1u16.to_le_bytes()); // sprite 1
        pgxs.extend_from_slice(&1u16.to_le_bytes()); // tex 1
        pack.push(b"PGXS", u32::MAX, &pgxs);
        let bytes = pack.emit();
        // round-trip the shapes back out
        assert_eq!(&bytes[0..4], b"FGP1");
        let n = u32::from_le_bytes([bytes[4], bytes[5], bytes[6], bytes[7]]) as usize;
        let mut dir = Vec::new();
        let mut payload_off = 8 + n * 12;
        for i in 0..n {
            let s = 8 + i * 12;
            let tag = [bytes[s], bytes[s + 1], bytes[s + 2], bytes[s + 3]];
            let idx = u32::from_le_bytes([bytes[s + 4], bytes[s + 5], bytes[s + 6], bytes[s + 7]]);
            let len = u32::from_le_bytes([bytes[s + 8], bytes[s + 9], bytes[s + 10], bytes[s + 11]]) as usize;
            dir.push((tag, idx, len, payload_off));
            payload_off += len;
        }
        // find ATL1 by (tag, reserved index) and round-trip the shapes
        let (t, _i, l, o) = dir.iter().find(|(t, i, _, _)| t == b"ATL1" && *i == u32::MAX).unwrap();
        assert_eq!(t, b"ATL1");
        let pw = u32::from_le_bytes([bytes[*o], bytes[*o + 1], bytes[*o + 2], bytes[*o + 3]]);
        let ph = u32::from_le_bytes([bytes[*o + 4], bytes[*o + 5], bytes[*o + 6], bytes[*o + 7]]);
        assert_eq!((pw, ph), (16, 4));
        let (t, i, l, o) = dir.iter().find(|(t, i, _, _)| t == b"ATLS" && *i == u32::MAX).unwrap();
        assert_eq!(*l, 2 + 12);
        assert_eq!(u16::from_le_bytes([bytes[*o], bytes[*o + 1]]), 1);
        let (t, i, l, o) = dir.iter().find(|(t, i, _, _)| t == b"PGXS" && *i == u32::MAX).unwrap();
        assert_eq!(*l, 2 + 4);
        assert_eq!(u16::from_le_bytes([bytes[*o], bytes[*o + 1]]), 1);
        let _ = (t, i);
    }
}
