//! v17 INCLUDES — multi-file games.
//!
//! `include "sprites.lila"` on its own line splices another source file at
//! that point. Implemented as a comment/string-aware textual splice BEFORE
//! lexing, with a per-line map back to (file, local line) — diagnostics
//! render through `diag::render_with_files` and show the REAL file and line.
//!
//! Rules (deliberately strict — a game is a small, loadable unit):
//!   - the directive must be alone on its line (trailing `// comment` ok):
//!         include "assets.lila"
//!   - paths resolve relative to the INCLUDING file's directory, then the
//!     main file's directory, then the CWD
//!   - include cycles are hard errors with the full chain named
//!   - depth is capped at 16, total files at 128 (loud, not silent)
//!   - the include line itself becomes a blank line in the spliced source,
//!     so every other line keeps its offset — one map, no arithmetic
//!
//! The runtime is untouched: includes are a DEV-TIME concept, gone by the
//! time the .libyte exists. `sfx ... from:` asset paths stay relative to the
//! MAIN file (existing behavior).

use std::path::{Path, PathBuf};

#[derive(Debug)]
pub struct FileSrc {
    pub path: String,
    pub text: String,
}

#[derive(Debug)]
pub struct Source {
    /// the spliced source handed to the lexer
    pub text: String,
    /// every source file, in load order ([0] = the root)
    pub files: Vec<FileSrc>,
    /// per SPLICED line (1-based indexing: line_map[L-1]): (file idx, local line)
    pub line_map: Vec<(u16, u32)>,
    /// Slice 2a: parsed action map from an `input_map "x.lainput"` line.
    pub input_actions: Option<crate::input_format::InputMap>,
    /// Slice 14a: baked cold-data arrays from `wav_file` clips.
    pub baked: Vec<(String, Vec<i32>)>,
    /// Slice 15a: verified prebuilt LILA-SSA module (Lua front end).
    pub prebuilt_ssa: Option<crate::lila_ssa::Module>,
    /// Slice A7: Lua source files included by a LILA root. Their pure scalar
    /// functions are linked over generated LILA stubs before SSA verification.
    pub lua_imports: Vec<LuaImport>,
}

#[derive(Debug, Clone)]
pub struct LuaImport {
    pub path: String,
    pub file_idx: u16,
    pub module: crate::lila_ssa::Module,
}

const MAX_DEPTH: usize = 16;
const MAX_FILES: usize = 128;

/// Parse one include directive line: `include "path"` (+ optional comment).
/// Returns the quoted path, or None when the line is not a directive.
fn parse_directive(line: &str) -> Option<Result<String, String>> {
    let t = line.trim();
    if !t.starts_with("include") {
        return None;
    }
    let rest = t[7..].trim_start();
    if !rest.starts_with('"') {
        return Some(Err(format!(
            "include directive must be `include \"file.lila\"` (alone on its line), got '{}'",
            t
        )));
    }
    let end = match rest[1..].find('"') {
        Some(e) => 1 + e,
        None => {
            return Some(Err(format!(
                "include path is missing its closing quote: '{}'",
                t
            )))
        }
    };
    let path = rest[1..end].to_string();
    let tail = rest[end + 1..].trim();
    if !tail.is_empty() && !tail.starts_with("//") {
        return Some(Err(format!(
            "include directive must be alone on its line (trailing junk '{}')",
            tail
        )));
    }
    Some(Ok(path))
}

/// Parse one `scene_file "path.lilascene"` directive line (alone on its
/// line, trailing `// comment` allowed). Returns None when the line is not
/// a scene directive.
fn parse_scene_file_directive(line: &str) -> Option<Result<String, String>> {
    let t = line.trim();
    if !t.starts_with("scene_file") {
        return None;
    }
    if t.len() > 10 {
        let b = t.as_bytes()[10];
        if !b.is_ascii_whitespace() && b != b'"' {
            return None;
        }
    }
    let rest = t[10..].trim_start();
    if !rest.starts_with('"') {
        return Some(Err(format!(
            "scene_file directive must be `scene_file \"file.lilascene\"` (alone on its line), got '{}'",
            t
        )));
    }
    let end = match rest[1..].find('"') {
        Some(e) => 1 + e,
        None => return Some(Err(format!("scene_file path is missing its closing quote: '{}'", t))),
    };
    let path = rest[1..end].to_string();
    let tail = rest[end + 1..].trim();
    if !tail.is_empty() && !tail.starts_with("//") {
        return Some(Err(format!(
            "scene_file directive must be alone on its line (trailing junk '{}')",
            tail
        )));
    }
    Some(Ok(path))
}

/// Parse one `input_map "path.lainput"` directive line (alone on its line,
/// trailing `// comment` allowed). Returns None when the line is not one.
fn parse_input_map_directive(line: &str) -> Option<Result<String, String>> {
    let t = line.trim();
    if !t.starts_with("input_map") {
        return None;
    }
    if t.len() > 9 {
        let b = t.as_bytes()[9];
        if !b.is_ascii_whitespace() && b != b'"' {
            return None;
        }
    }
    let rest = t[9..].trim_start();
    if !rest.starts_with('"') {
        return Some(Err(format!(
            "input_map directive must be `input_map \"file.lainput\"` (alone on its line), got '{}'",
            t
        )));
    }
    let end = match rest[1..].find('"') {
        Some(e) => 1 + e,
        None => return Some(Err(format!("input_map path is missing its closing quote: '{}'", t))),
    };
    let path = rest[1..end].to_string();
    let tail = rest[end + 1..].trim();
    if !tail.is_empty() && !tail.starts_with("//") {
        return Some(Err(format!(
            "input_map directive must be alone on its line (trailing junk '{}')",
            tail
        )));
    }
    Some(Ok(path))
}

/// Parse one `fsm_file "path.lilafsm"` directive line (alone on its line,
/// trailing `// comment` allowed). Returns None when the line is not one.
fn parse_fsm_file_directive(line: &str) -> Option<Result<String, String>> {
    let t = line.trim();
    if !t.starts_with("fsm_file") {
        return None;
    }
    if t.len() > 8 {
        let b = t.as_bytes()[8];
        if !b.is_ascii_whitespace() && b != b'"' {
            return None;
        }
    }
    let rest = t[8..].trim_start();
    if !rest.starts_with('"') {
        return Some(Err(format!(
            "fsm_file directive must be `fsm_file \"file.lilafsm\"` (alone on its line), got '{}'",
            t
        )));
    }
    let end = match rest[1..].find('"') {
        Some(e) => 1 + e,
        None => return Some(Err(format!("fsm_file path is missing its closing quote: '{}'", t))),
    };
    let path = rest[1..end].to_string();
    let tail = rest[end + 1..].trim();
    if !tail.is_empty() && !tail.starts_with("//") {
        return Some(Err(format!(
            "fsm_file directive must be alone on its line (trailing junk '{}')",
            tail
        )));
    }
    Some(Ok(path))
}

fn parse_anim_file_directive(line: &str) -> Option<Result<String, String>> {
    let t = line.trim();
    if !t.starts_with("anim_file") {
        return None;
    }
    if t.len() > 9 {
        let b = t.as_bytes()[9];
        if !b.is_ascii_whitespace() && b != b'"' {
            return None;
        }
    }
    let rest = t[9..].trim_start();
    if !rest.starts_with('"') {
        return Some(Err(format!(
            "anim_file directive must be `anim_file \"file.lilaanim\"` (alone on its line), got '{}'",
            t
        )));
    }
    let end = match rest[1..].find('"') {
        Some(e) => 1 + e,
        None => return Some(Err(format!("anim_file path is missing its closing quote: '{}'", t))),
    };
    let path = rest[1..end].to_string();
    let tail = rest[end + 1..].trim();
    if !tail.is_empty() && !tail.starts_with("//") {
        return Some(Err(format!(
            "anim_file directive must be alone on its line (trailing junk '{}')",
            tail
        )));
    }
    Some(Ok(path))
}

fn parse_gltf_file_directive(line: &str) -> Option<Result<String, String>> {
    let t = line.trim();
    if !t.starts_with("gltf_file") {
        return None;
    }
    if t.len() > 9 {
        let b = t.as_bytes()[9];
        if !b.is_ascii_whitespace() && b != b'"' {
            return None;
        }
    }
    let rest = t[9..].trim_start();
    if !rest.starts_with('"') {
        return Some(Err(format!(
            "gltf_file directive must be `gltf_file \"file.lilamesh\"` (alone on its line), got '{}'",
            t
        )));
    }
    let end = match rest[1..].find('"') {
        Some(e) => 1 + e,
        None => return Some(Err(format!("gltf_file path is missing its closing quote: '{}'", t))),
    };
    let path = rest[1..end].to_string();
    let tail = rest[end + 1..].trim();
    if !tail.is_empty() && !tail.starts_with("//") {
        return Some(Err(format!("gltf_file directive must be alone on its line (trailing junk '{}')", tail)));
    }
    Some(Ok(path))
}

fn parse_skel_file_directive(line: &str) -> Option<Result<String, String>> {
    let t = line.trim();
    if !t.starts_with("skel_file") {
        return None;
    }
    if t.len() > 9 {
        let b = t.as_bytes()[9];
        if !b.is_ascii_whitespace() && b != b'"' {
            return None;
        }
    }
    let rest = t[9..].trim_start();
    if !rest.starts_with('"') {
        return Some(Err(format!(
            "skel_file directive must be `skel_file \"file.lilaskel\"` (alone on its line), got '{}'",
            t
        )));
    }
    let end = match rest[1..].find('"') {
        Some(e) => 1 + e,
        None => return Some(Err(format!("skel_file path is missing its closing quote: '{}'", t))),
    };
    let path = rest[1..end].to_string();
    let tail = rest[end + 1..].trim();
    if !tail.is_empty() && !tail.starts_with("//") {
        return Some(Err(format!(
            "skel_file directive must be alone on its line (trailing junk '{}')",
            tail
        )));
    }
    Some(Ok(path))
}

fn parse_nav_file_directive(line: &str) -> Option<Result<String, String>> {
    let t = line.trim();
    if !t.starts_with("nav_file") {
        return None;
    }
    if t.len() > 8 {
        let b = t.as_bytes()[8];
        if !b.is_ascii_whitespace() && b != b'"' {
            return None;
        }
    }
    let rest = t[8..].trim_start();
    if !rest.starts_with('"') {
        return Some(Err(format!(
            "nav_file directive must be `nav_file \"file.linav\"` (alone on its line), got '{}'",
            t
        )));
    }
    let end = match rest[1..].find('"') {
        Some(e) => 1 + e,
        None => return Some(Err(format!("nav_file path is missing its closing quote: '{}'", t))),
    };
    let path = rest[1..end].to_string();
    let tail = rest[end + 1..].trim();
    if !tail.is_empty() && !tail.starts_with("//") {
        return Some(Err(format!(
            "nav_file directive must be alone on its line (trailing junk '{}')",
            tail
        )));
    }
    Some(Ok(path))
}

fn load_file(path: &Path) -> Result<String, String> {
    std::fs::read_to_string(path).map_err(|e| format!("cannot read '{}': {}", path.display(), e))
}

struct Loader {
    files: Vec<FileSrc>,
    line_map: Vec<(u16, u32)>,
    out: String,
    /// canonical paths of the files currently on the include stack
    stack: Vec<PathBuf>,
    input_actions: Option<crate::input_format::InputMap>,
    /// Slice 6a: one deferred .lilafsm (validated/lowered after all files are
    /// read, so a later `input_map` is still visible).
    fsm: Option<(crate::fsm_format::Fsm, String, String, u16, u32)>,
    /// Slice 6b: one deferred .lilaanim (validated/lowered after all files are read).
    anim: Option<(crate::anim_format::AnimFile, String, String, u16, u32)>,
    /// Slice 8b: one deferred .linav navmesh.
    nav: Option<(crate::nav_format::NavMesh, String, String, u16, u32)>,
    /// Slice 9: one deferred .lilaskel skeleton.
    skel: Option<(crate::skel_format::SkelFile, String, String, u16, u32)>,
    /// Slice 10: one deferred baked .lilamesh mesh.
    gltf: Option<(crate::gltf_format::GltfDoc, String, String, u16, u32)>,
    /// Slice 11b: one deferred baked terrain heightmap.
    terrain: Option<(crate::terrain_format::Terrain, String, String, u16, u32)>,
    /// Slice 13b: one deferred baked .lilatile tile map.
    tile: Option<(crate::tilemap_format::TileMap, String, String, u16, u32)>,
    /// Slice 14a: baked .lilawav clips (max 8).
    wav: Vec<(crate::wav_format::WavClip, String, String, u16, u32)>,
    /// Slice 14c-2: baked .ogg streams (max 4, raw packet bytes in GARR cells).
    ogg: Vec<(Vec<u8>, String, String, u16, u32)>,
    /// Slice 14d-1: baked .opus streams (max 4, raw packet bytes in GARR cells).
    opus: Vec<(Vec<u8>, String, String, u16, u32)>,
    /// Slice A7: .lua files included by this build.
    lua_imports: Vec<LuaImport>,
}

impl Loader {
    /// Append one file's lines, recursing into directives.
    fn append_file(&mut self, path: &Path, display: String, depth: usize) -> Result<(), String> {
        if depth > MAX_DEPTH {
            return Err(format!(
                "include depth exceeds {} (chain: {} -> {})",
                MAX_DEPTH,
                self.stack.iter().map(|p| p.display().to_string()).collect::<Vec<_>>().join(" -> "),
                display
            ));
        }
        let canonical = path.canonicalize().unwrap_or_else(|_| path.to_path_buf());
        if self.stack.contains(&canonical) {
            let mut chain: Vec<String> = self.stack.iter().map(|p| p.display().to_string()).collect();
            chain.push(display);
            return Err(format!("include cycle: {}", chain.join(" -> ")));
        }
        if self.files.len() >= MAX_FILES {
            return Err(format!("more than {} source files (include explosion?)", MAX_FILES));
        }
        let text = load_file(path)?;
        let file_idx = self.files.len() as u16;
        self.files.push(FileSrc { path: display.clone(), text: text.clone() });
        self.stack.push(canonical);

        for (li, line) in text.lines().enumerate() {
            // Slice 2a: `input_map "x.lainput"` — parse, validate and lower
            // the named action map now. The runtime never sees the text.
            if let Some(mres) = parse_input_map_directive(line) {
                match mres {
                    Ok(rel) => {
                        if self.input_actions.is_some() {
                            return Err(format!("{}:{}: duplicate input_map directive (one map per build)", display, li + 1));
                        }
                        self.out.push('\n');
                        self.line_map.push((file_idx, li as u32 + 1));
                        let base = path.parent().unwrap_or_else(|| Path::new("."));
                        let cand = base.join(&rel);
                        let resolved: PathBuf = if cand.exists() { cand } else { PathBuf::from(&rel) };
                        let display2 = resolved.display().to_string();
                        let mut map = crate::input_format::load_input_file(&display2)
                            .map_err(|e| e.render(&display2))?;
                        let mode = crate::input_format::current_sabotage_mode();
                        if let Some(msg) = crate::input_format::apply_sabotage(&mut map, mode) {
                            println!("{}", msg);
                        }
                        let snippet = crate::input_format::lower_snippet(&map);
                        for sl in snippet.lines() {
                            self.out.push_str(sl);
                            self.out.push('\n');
                            self.line_map.push((file_idx, li as u32 + 1));
                        }
                        self.input_actions = Some(map);
                        continue;
                    }
                    Err(e) => return Err(format!("{}:{}: {}", display, li + 1, e)),
                }
            }
            // Slice 6a: `fsm_file "x.lilafsm"` — parse now, validate/lower
            // once the whole root (including a later input_map) is loaded.
            if let Some(fres) = parse_fsm_file_directive(line) {
                match fres {
                    Ok(rel) => {
                        if self.fsm.is_some() {
                            return Err(format!(
                                "{}:{}: error[{}]: duplicate fsm_file directive (one FSM per build)",
                                display, li + 1, crate::fsm_format::E_DUP_FILE
                            ));
                        }
                        self.out.push('\n');
                        self.line_map.push((file_idx, li as u32 + 1));
                        let base = path.parent().unwrap_or_else(|| Path::new("."));
                        let cand = base.join(&rel);
                        let resolved: PathBuf = if cand.exists() { cand } else { PathBuf::from(&rel) };
                        let display2 = resolved.display().to_string();
                        let fsm = crate::fsm_format::load_fsm_file(&display2)
                            .map_err(|e| e.render(&display2))?;
                        // Track the .lilafsm file in Source.files so include/
                        // dev-reload dependency scans see edits to it.
                        self.files.push(FileSrc {
                            path: display2.clone(),
                            text: load_file(&resolved)?,
                        });
                        self.fsm = Some((fsm, display2, display.clone(), file_idx, li as u32 + 1));
                        continue;
                    }
                    Err(e) => return Err(format!("{}:{}: {}", display, li + 1, e)),
                }
            }
            // Slice 6b: `anim_file "x.lilaanim"` — parse now, lower after all
            // files are read so the generated entry points share the ordering rule.
            if let Some(ares) = parse_anim_file_directive(line) {
                match ares {
                    Ok(rel) => {
                        if self.anim.is_some() {
                            return Err(format!(
                                "{}:{}: error[{}]: duplicate anim_file directive (one animation file per build)",
                                display, li + 1, crate::anim_format::E_DUP_FILE
                            ));
                        }
                        self.out.push('\n');
                        self.line_map.push((file_idx, li as u32 + 1));
                        let base = path.parent().unwrap_or_else(|| Path::new("."));
                        let cand = base.join(&rel);
                        let resolved: PathBuf = if cand.exists() { cand } else { PathBuf::from(&rel) };
                        let display2 = resolved.display().to_string();
                        let anim = crate::anim_format::load_anim_file(&display2)
                            .map_err(|e| e.render(&display2))?;
                        self.files.push(FileSrc {
                            path: display2.clone(),
                            text: load_file(&resolved)?,
                        });
                        self.anim = Some((anim, display2, display.clone(), file_idx, li as u32 + 1));
                        continue;
                    }
                    Err(e) => return Err(format!("{}:{}: {}", display, li + 1, e)),
                }
            }
            // Slice 13b: `tile_file "x.lilatile"` — baked tile map at compile time.
            if line.trim_start().starts_with("tile_file") {
                let t = line.trim_start().strip_prefix("tile_file").unwrap().trim();
                if !t.starts_with('"') {
                    return Err(format!("{}:{}: error[{}]: tile_file directive must be `tile_file \"file.lilatile\"`", display, li + 1, crate::tilemap_format::E_TILE_BAD_FILE));
                }
                let end = t[1..].find('"').map(|e| 1 + e).ok_or_else(|| format!("{}:{}: error[{}]: tile_file path is missing its closing quote", display, li + 1, crate::tilemap_format::E_TILE_BAD_FILE))?;
                let rel = t[1..end].to_string();
                let tail = t[end + 1..].trim();
                if !tail.is_empty() && !tail.starts_with("//") {
                    return Err(format!("{}:{}: error[{}]: tile_file directive must be alone on its line", display, li + 1, crate::tilemap_format::E_TILE_BAD_FILE));
                }
                if self.tile.is_some() {
                    return Err(format!("{}:{}: error[{}]: duplicate tile_file directive (one tile map per build)", display, li + 1, crate::tilemap_format::E_TILE_BAD_FILE));
                }
                self.out.push('\n');
                self.line_map.push((file_idx, li as u32 + 1));
                let base = path.parent().unwrap_or_else(|| Path::new("."));
                let cand = base.join(&rel);
                let resolved: PathBuf = if cand.exists() { cand } else { PathBuf::from(&rel) };
                let display2 = resolved.display().to_string();
                let bytes = std::fs::read(&resolved).map_err(|e| format!("{}:{}: error[{}]: cannot read '{}': {}", display, li + 1, crate::tilemap_format::E_TILE_BAD_FILE, display2, e))?;
                let tm = crate::tilemap_format::read_lilatile(&bytes).map_err(|e| format!("{}:{}: {}", display, li + 1, e))?;
                self.files.push(FileSrc { path: display2.clone(), text: String::new() });
                self.tile = Some((tm, display2, display.clone(), file_idx, li as u32 + 1));
                continue;
            }
            // Slice 14a: `wav_file "x.lilawav"` — baked audio clip at compile time.
            if line.trim_start().starts_with("wav_file") {
                let t = line.trim_start().strip_prefix("wav_file").unwrap().trim();
                if !t.starts_with('"') {
                    return Err(format!("{}:{}: error[{}]: wav_file directive must be `wav_file \"file.lilawav\"`", display, li + 1, crate::wav_format::E_WAV_BAD_FILE));
                }
                let end = t[1..].find('"').map(|e| 1 + e).ok_or_else(|| format!("{}:{}: error[{}]: wav_file path is missing its closing quote", display, li + 1, crate::wav_format::E_WAV_BAD_FILE))?;
                let rel = t[1..end].to_string();
                let tail = t[end + 1..].trim();
                if !tail.is_empty() && !tail.starts_with("//") {
                    return Err(format!("{}:{}: error[{}]: wav_file directive must be alone on its line", display, li + 1, crate::wav_format::E_WAV_BAD_FILE));
                }
                if self.wav.len() >= crate::wav_format::MAX_CLIPS {
                    return Err(format!("{}:{}: error[{}]: too many wav_file directives (max {})", display, li + 1, crate::wav_format::E_WAV_BAD_FILE, crate::wav_format::MAX_CLIPS));
                }
                self.out.push('\n');
                self.line_map.push((file_idx, li as u32 + 1));
                let base = path.parent().unwrap_or_else(|| Path::new("."));
                let cand = base.join(&rel);
                let resolved: PathBuf = if cand.exists() { cand } else { PathBuf::from(&rel) };
                let display2 = resolved.display().to_string();
                let bytes = std::fs::read(&resolved).map_err(|e| format!("{}:{}: error[{}]: cannot read '{}': {}", display, li + 1, crate::wav_format::E_WAV_BAD_FILE, display2, e))?;
                let clip = crate::wav_format::read_lilawav(&bytes).map_err(|e| format!("{}:{}: {}", display, li + 1, e.render()))?;
                self.files.push(FileSrc { path: display2.clone(), text: String::new() });
                self.wav.push((clip, display2, display.clone(), file_idx, li as u32 + 1));
                continue;
            }
            // Slice 14c-2: `ogg_file "x.ogg"` — baked Ogg Vorbis bytes at compile time.
            if line.trim_start().starts_with("ogg_file") {
                let t = line.trim_start().strip_prefix("ogg_file").unwrap().trim();
                if !t.starts_with('"') {
                    return Err(format!("{}:{}: error[{}]: ogg_file directive must be `ogg_file \"file.ogg\"`", display, li + 1, crate::vorbis_format::E_OGG_BAD_FILE));
                }
                let end = t[1..].find('"').map(|e| 1 + e).ok_or_else(|| format!("{}:{}: error[{}]: ogg_file path is missing its closing quote", display, li + 1, crate::vorbis_format::E_OGG_BAD_FILE))?;
                let rel = t[1..end].to_string();
                let tail = t[end + 1..].trim();
                if !tail.is_empty() && !tail.starts_with("//") {
                    return Err(format!("{}:{}: error[{}]: ogg_file directive must be alone on its line", display, li + 1, crate::vorbis_format::E_OGG_BAD_FILE));
                }
                if self.ogg.len() >= crate::vorbis_format::MAX_OGG_FILES {
                    return Err(format!("{}:{}: error[{}]: too many ogg_file directives (max {})", display, li + 1, crate::vorbis_format::E_OGG_BAD_FILE, crate::vorbis_format::MAX_OGG_FILES));
                }
                self.out.push('\n');
                self.line_map.push((file_idx, li as u32 + 1));
                let base = path.parent().unwrap_or_else(|| Path::new("."));
                let cand = base.join(&rel);
                let resolved: PathBuf = if cand.exists() { cand } else { PathBuf::from(&rel) };
                let display2 = resolved.display().to_string();
                let bytes = std::fs::read(&resolved).map_err(|e| format!("{}:{}: error[{}]: cannot read '{}': {}", display, li + 1, crate::vorbis_format::E_OGG_BAD_FILE, display2, e))?;
                crate::vorbis_format::parse_ogg_vorbis(&bytes).map_err(|e| format!("{}:{}: {}", display, li + 1, e.render()))?;
                self.files.push(FileSrc { path: display2.clone(), text: String::new() });
                self.ogg.push((bytes, display2, display.clone(), file_idx, li as u32 + 1));
                continue;
            }
            // Slice 14d-1: `opus_file "x.opus"` — baked Ogg Opus bytes at compile time.
            if line.trim_start().starts_with("opus_file") {
                let t = line.trim_start().strip_prefix("opus_file").unwrap().trim();
                if !t.starts_with('"') {
                    return Err(format!("{}:{}: error[{}]: opus_file directive must be `opus_file \"file.opus\"`", display, li + 1, crate::opus_format::E_OPUS_BAD_FILE));
                }
                let end = t[1..].find('"').map(|e| 1 + e).ok_or_else(|| format!("{}:{}: error[{}]: opus_file path is missing its closing quote", display, li + 1, crate::opus_format::E_OPUS_BAD_FILE))?;
                let rel = t[1..end].to_string();
                let tail = t[end + 1..].trim();
                if !tail.is_empty() && !tail.starts_with("//") {
                    return Err(format!("{}:{}: error[{}]: opus_file directive must be alone on its line", display, li + 1, crate::opus_format::E_OPUS_BAD_FILE));
                }
                if self.opus.len() >= crate::opus_format::MAX_OPUS_FILES {
                    return Err(format!("{}:{}: error[{}]: too many opus_file directives (max {})", display, li + 1, crate::opus_format::E_OPUS_BAD_FILE, crate::opus_format::MAX_OPUS_FILES));
                }
                self.out.push('\n');
                self.line_map.push((file_idx, li as u32 + 1));
                let base = path.parent().unwrap_or_else(|| Path::new("."));
                let cand = base.join(&rel);
                let resolved: PathBuf = if cand.exists() { cand } else { PathBuf::from(&rel) };
                let display2 = resolved.display().to_string();
                let bytes = std::fs::read(&resolved).map_err(|e| format!("{}:{}: error[{}]: cannot read '{}': {}", display, li + 1, crate::opus_format::E_OPUS_BAD_FILE, display2, e))?;
                crate::opus_format::parse_opus(&bytes).map_err(|e| format!("{}:{}: {}", display, li + 1, e.render()))?;
                self.files.push(FileSrc { path: display2.clone(), text: String::new() });
                self.opus.push((bytes, display2, display.clone(), file_idx, li as u32 + 1));
                continue;
            }
            // Slice 10: `gltf_file "x.lilamesh"` — baked glTF mesh at compile time.
            if let Some(gres) = parse_gltf_file_directive(line) {
                match gres {
                    Ok(rel) => {
                        if self.gltf.is_some() {
                            return Err(format!(
                                "{}:{}: error[{}]: duplicate gltf_file directive (one mesh per build)",
                                display, li + 1, crate::gltf_format::E_BAD_REF
                            ));
                        }
                        self.out.push('\n');
                        self.line_map.push((file_idx, li as u32 + 1));
                        let base = path.parent().unwrap_or_else(|| Path::new("."));
                        let cand = base.join(&rel);
                        let resolved: PathBuf = if cand.exists() { cand } else { PathBuf::from(&rel) };
                        let display2 = resolved.display().to_string();
                        let bytes = std::fs::read(&resolved)
                            .map_err(|e| format!("{}:{}: {}", display, li + 1, crate::gltf_format::GltfError { code: crate::gltf_format::E_BAD_URI, msg: format!("cannot read '{}': {}", display2, e) }.render()))?;
                        let doc = crate::gltf_format::read_lilamesh(&bytes)
                            .map_err(|e| format!("{}:{}: {}", display, li + 1, e.render()))?;
                        self.files.push(FileSrc { path: display2.clone(), text: String::new() });
                        self.gltf = Some((doc, display2, display.clone(), file_idx, li as u32 + 1));
                        continue;
                    }
                    Err(e) => return Err(format!("{}:{}: {}", display, li + 1, e)),
                }
            }
            // Slice 11b: `terrain_file "x.toml"` — compile-time heightmap bake.
            if let Some(t) = line.trim_start().strip_prefix("terrain_file") {
                let t = t.trim();
                if t.starts_with('"') {
                    let rel = t.trim_matches('"').to_string();
                    if self.terrain.is_some() {
                        return Err(format!("{}:{}: error[E_TERRAIN_DUP]: duplicate terrain_file directive", display, li + 1));
                    }
                    self.out.push('\n');
                    self.line_map.push((file_idx, li as u32 + 1));
                    let base = path.parent().unwrap_or_else(|| Path::new("."));
                    let cand = base.join(&rel);
                    let resolved: PathBuf = if cand.exists() { cand } else { PathBuf::from(&rel) };
                    let text = load_file(&resolved)?;
                    let ter = crate::terrain_format::parse_toml(&text, &resolved.display().to_string())
                        .map_err(|e| format!("{}:{}: {}", display, li + 1, e))?;
                    self.files.push(FileSrc { path: resolved.display().to_string(), text });
                    self.terrain = Some((ter, resolved.display().to_string(), display.clone(), file_idx, li as u32 + 1));
                    continue;
                }
            }
            // Slice 9: `skel_file "x.lilaskel"` — compile-time skeleton.
            if let Some(sres) = parse_skel_file_directive(line) {
                match sres {
                    Ok(rel) => {
                        if self.skel.is_some() {
                            return Err(format!(
                                "{}:{}: error[{}]: duplicate skel_file directive (one skeleton per build)",
                                display, li + 1, crate::skel_format::E_DUP_FILE
                            ));
                        }
                        self.out.push('\n');
                        self.line_map.push((file_idx, li as u32 + 1));
                        let base = path.parent().unwrap_or_else(|| Path::new("."));
                        let cand = base.join(&rel);
                        let resolved: PathBuf = if cand.exists() { cand } else { PathBuf::from(&rel) };
                        let display2 = resolved.display().to_string();
                        let skel = crate::skel_format::load_skel_file(&display2)
                            .map_err(|e| e.render(&display2))?;
                        self.files.push(FileSrc { path: display2.clone(), text: load_file(&resolved)? });
                        self.skel = Some((skel, display2, display.clone(), file_idx, li as u32 + 1));
                        continue;
                    }
                    Err(e) => return Err(format!("{}:{}: {}", display, li + 1, e)),
                }
            }
            // Slice 8b: `nav_file "x.linav"` — load a baked navmesh at compile time.
            if let Some(nres) = parse_nav_file_directive(line) {
                match nres {
                    Ok(rel) => {
                        if !crate::nav_format::navmesh_knob_on() {
                            return Err(format!(
                                "{}:{}: error[{}]: nav_file needs the NAVMESH knob (set navmesh=1 / LILAC_NAVMESH=1)",
                                display, li + 1, crate::nav_format::E_NAV_KNOB_OFF
                            ));
                        }
                        if self.nav.is_some() {
                            return Err(format!(
                                "{}:{}: error[{}]: duplicate nav_file directive (one navmesh per build)",
                                display, li + 1, crate::nav_format::E_NAV_BAD_INPUT
                            ));
                        }
                        self.out.push('\n');
                        self.line_map.push((file_idx, li as u32 + 1));
                        let base = path.parent().unwrap_or_else(|| Path::new("."));
                        let cand = base.join(&rel);
                        let resolved: PathBuf = if cand.exists() { cand } else { PathBuf::from(&rel) };
                        let display2 = resolved.display().to_string();
                        let bytes = std::fs::read(&resolved)
                            .map_err(|e| format!("{}:{}: error[{}]: cannot read '{}': {}", display, li + 1, crate::nav_format::E_NAV_BAD_INPUT, display2, e))?;
                        let mesh = crate::nav_format::read_linav(&bytes)
                            .map_err(|e| format!("{}:{}: error[{}]: {}", display, li + 1, e.code, e.msg))?;
                        self.files.push(FileSrc { path: display2.clone(), text: String::new() });
                        self.nav = Some((mesh, display2, display.clone(), file_idx, li as u32 + 1));
                        continue;
                    }
                    Err(e) => return Err(format!("{}:{}: {}", display, li + 1, e)),
                }
            }
            // Slice 1: `scene_file "x.lilascene"` — the compiler parses,
            // validates and lowers the scene file; the spliced LILA is baked
            // into the normal .libyte. Nothing reaches the runtime.
            if let Some(sres) = parse_scene_file_directive(line) {
                match sres {
                    Ok(rel) => {
                        self.out.push('\n');
                        self.line_map.push((file_idx, li as u32 + 1));
                        let base = path.parent().unwrap_or_else(|| Path::new("."));
                        let cand = base.join(&rel);
                        let resolved: PathBuf = if cand.exists() { cand } else { PathBuf::from(&rel) };
                        let display2 = resolved.display().to_string();
                        let scene = crate::scene_format::load_scene_file(&display2)
                            .map_err(|e| e.render(&display2))?;
                        let snippet = crate::scene_format::lower_snippet(&scene);
                        for sl in snippet.lines() {
                            self.out.push_str(sl);
                            self.out.push('\n');
                            self.line_map.push((file_idx, li as u32 + 1));
                        }
                        continue;
                    }
                    Err(e) => return Err(format!("{}:{}: {}", display, li + 1, e)),
                }
            }
            match parse_directive(line) {
                Some(Ok(rel)) => {
                    // the directive line becomes a blank line (keeps offsets)
                    self.out.push('\n');
                    self.line_map.push((file_idx, li as u32 + 1));
                    // resolve: relative to the INCLUDING file's dir, then CWD
                    let base = path.parent().unwrap_or_else(|| Path::new("."));
                    let cand = base.join(&rel);
                    let resolved: PathBuf = if cand.exists() {
                        cand
                    } else {
                        PathBuf::from(&rel)
                    };
                    let display2 = resolved.display().to_string();
                    let lower_path = rel.to_ascii_lowercase();
                    if lower_path.ends_with(".cs") {
                        // Slice A7: a C# include is lowered through the host
                        // adapter and spliced as LILA functions. The emitted
                        // `game { ... }` header is dropped: the LILA root owns
                        // the cart header. Calls back into root LILA functions
                        // resolve after the splice (e.g. LilaCallback).
                        let text = load_file(&resolved)?;
                        let cs_idx = self.files.len() as u16;
                        self.files.push(FileSrc { path: display2.clone(), text: text.clone() });
                        let ir = crate::front::compile_host_text(
                            crate::front::HostLang::CSharp, &display2, &text,
                        ).map_err(|e| format!("{}:{}: {}", display, li + 1, e))?;
                        let lowered = crate::front::lower::to_source(&ir);
                        for (lno, l) in lowered.text.lines().enumerate() {
                            if l.starts_with("game ") || l.starts_with("game{") {
                                self.out.push('\n');
                                self.line_map.push((cs_idx, 1));
                                continue;
                            }
                            self.out.push_str(l);
                            self.out.push('\n');
                            let ln = lowered.line_map.get(lno).map(|(_, n)| *n).unwrap_or(1);
                            self.line_map.push((cs_idx, ln));
                        }
                        continue;
                    }
                    if lower_path.ends_with(".lua") {
                        // Slice A7: a Lua include compiles to a verified SSA
                        // module. Its non-lifecycle functions get LILA stubs
                        // appended after all files load; lua_link replaces the
                        // stubs with the Lua bodies before verification.
                        let text = load_file(&resolved)?;
                        let out = crate::front::lua::compile_lua(&text)
                            .map_err(|e| format!("{}: {}", display2, e))?;
                        let lua_idx = self.files.len() as u16;
                        self.files.push(FileSrc { path: display2.clone(), text });
                        self.lua_imports.push(LuaImport {
                            path: display2,
                            file_idx: lua_idx,
                            module: out.module,
                        });
                        continue;
                    }
                    self.append_file(&resolved, display2, depth + 1)?;
                }
                Some(Err(e)) => {
                    return Err(format!("{}:{}: {}", display, li + 1, e));
                }
                None => {
                    self.out.push_str(line);
                    self.out.push('\n');
                    self.line_map.push((file_idx, li as u32 + 1));
                }
            }
        }
        self.stack.pop();
        Ok(())
    }
}

/// Load a root source file, splicing includes. When the root itself has no
/// includes, `files` stays single and the line map is the identity-ish
/// trivial one (still built — diag handles it uniformly).
pub fn load(root: &Path) -> Result<Source, String> {
    let display = root.display().to_string();
    let mut l = Loader { files: Vec::new(), line_map: Vec::new(), out: String::new(), stack: Vec::new(), input_actions: None, fsm: None, anim: None, nav: None, skel: None, gltf: None, terrain: None, tile: None, wav: Vec::new(), ogg: Vec::new(), opus: Vec::new(), lua_imports: Vec::new() };
    l.append_file(root, display, 0)?;
    if let Some((fsm, fsm_display, dir_display, dir_file, dir_line)) = l.fsm.take() {
        let map = match l.input_actions.as_ref() {
            Some(m) => m,
            None => {
                return Err(format!(
                    "{}:{}: error[{}]: fsm_file needs an input_map directive (triggers are named actions)",
                    dir_display, dir_line, crate::fsm_format::E_NO_INPUT_MAP
                ))
            }
        };
        let snippet = crate::fsm_format::lower_snippet(&fsm, map).map_err(|e| e.render(&fsm_display))?;
        for sl in snippet.lines() {
            l.out.push_str(sl);
            l.out.push('\n');
            l.line_map.push((dir_file, dir_line));
        }
    }
    let anim_for_skel = l.anim.as_ref().map(|t| t.0.clone());
    if let Some((anim, anim_display, _dir_display, dir_file, dir_line)) = l.anim.take() {
        let snippet = crate::anim_format::lower_snippet(&anim).map_err(|e| e.render(&anim_display))?;
        for sl in snippet.lines() {
            l.out.push_str(sl);
            l.out.push('\n');
            l.line_map.push((dir_file, dir_line));
        }
    }
    if let Some((skel, skel_display, _dir_display, dir_file, dir_line)) = l.skel.take() {
        let snippet = crate::skel_format::lower_snippet(&skel, anim_for_skel.as_ref())
            .map_err(|e| e.render(&skel_display))?;
        for sl in snippet.lines() {
            l.out.push_str(sl);
            l.out.push('\n');
            l.line_map.push((dir_file, dir_line));
        }
    }
    if let Some((gltf, _gltf_display, _dir_display, dir_file, dir_line)) = l.gltf.take() {
        let snippet = crate::gltf_format::lower_snippet(&gltf);
        for sl in snippet.lines() {
            l.out.push_str(sl);
            l.out.push('\n');
            l.line_map.push((dir_file, dir_line));
        }
    }
    if let Some((ter, _ter_display, _dir_display, dir_file, dir_line)) = l.terrain.take() {
        let snippet = crate::terrain_format::lower_snippet(&ter);
        for sl in snippet.lines() {
            l.out.push_str(sl);
            l.out.push('\n');
            l.line_map.push((dir_file, dir_line));
        }
    }
    if let Some((tile, _tile_display, _dir_display, dir_file, dir_line)) = l.tile.take() {
        let snippet = crate::tilemap_format::lower_snippet(&tile);
        for sl in snippet.lines() {
            l.out.push_str(sl);
            l.out.push('\n');
            l.line_map.push((dir_file, dir_line));
        }
    }
    if !l.wav.is_empty() {
        let clips: Vec<crate::wav_format::WavClip> = l.wav.iter().map(|(c, _, _, _, _)| c.clone()).collect();
        let (dir_file, dir_line) = (l.wav[0].3, l.wav[0].4);
        let snippet = crate::wav_format::lower_snippet(&clips);
        for sl in snippet.lines() {
            l.out.push_str(sl);
            l.out.push('\n');
            l.line_map.push((dir_file, dir_line));
        }
    }
    if !l.ogg.is_empty() {
        let oggs: Vec<Vec<u8>> = l.ogg.iter().map(|(b, _, _, _, _)| b.clone()).collect();
        let (dir_file, dir_line) = (l.ogg[0].3, l.ogg[0].4);
        let snippet = crate::vorbis_format::ogg_lower_snippet(&oggs);
        for sl in snippet.lines() {
            l.out.push_str(sl);
            l.out.push('\n');
            l.line_map.push((dir_file, dir_line));
        }
    }
    if !l.opus.is_empty() {
        let opuses: Vec<Vec<u8>> = l.opus.iter().map(|(b, _, _, _, _)| b.clone()).collect();
        let (dir_file, dir_line) = (l.opus[0].3, l.opus[0].4);
        let snippet = crate::opus_format::opus_lower_snippet(&opuses);
        for sl in snippet.lines() {
            l.out.push_str(sl);
            l.out.push('\n');
            l.line_map.push((dir_file, dir_line));
        }
    }
    if let Some((nav, _nav_display, _dir_display, dir_file, dir_line)) = l.nav.take() {
        let snippet = crate::nav_format::lower_snippet(&nav);
        for sl in snippet.lines() {
            l.out.push_str(sl);
            l.out.push('\n');
            l.line_map.push((dir_file, dir_line));
        }
    }
    let mut baked = if l.wav.is_empty() { Vec::new() } else {
        let clips: Vec<crate::wav_format::WavClip> = l.wav.iter().map(|(c, _, _, _, _)| c.clone()).collect();
        crate::wav_format::baked_cells(&clips)
    };
    if !l.ogg.is_empty() {
        let oggs: Vec<Vec<u8>> = l.ogg.iter().map(|(b, _, _, _, _)| b.clone()).collect();
        baked.extend(crate::vorbis_format::ogg_baked_cells(&oggs));
    }
    if !l.opus.is_empty() {
        let opuses: Vec<Vec<u8>> = l.opus.iter().map(|(b, _, _, _, _)| b.clone()).collect();
        baked.extend(crate::opus_format::opus_baked_cells(&opuses));
    }
    if !l.lua_imports.is_empty() {
        // Slice A7: mixed LILA+C#+Lua carts run on the SSA codegen path. Add
        // the hidden SSA state pair and one LILA stub per imported Lua helper.
        let first_lua = l.lua_imports[0].file_idx;
        let hidden = [
            "global {",
            "  arr u32[16384] __ssa_regs;",
            "  __ssa_fp: u16 = 0",
            "}",
        ];
        for sl in hidden {
            l.out.push_str(sl);
            l.out.push('\n');
            l.line_map.push((first_lua, 1));
        }
        for imp in &l.lua_imports {
            for f in &imp.module.functions {
                if f.name == "init" || f.name == "update" {
                    let nonempty = f.blocks.iter().any(|b| {
                        !b.insts.is_empty() || !matches!(b.term, crate::lila_ssa::Term::Ret(None))
                    });
                    if nonempty {
                        return Err(format!(
                            "error[E_A7_LUA_LINK]: {}: top-level Lua code in '{}' is not imported into a LILA root yet; put helpers in functions only",
                            imp.path, f.name
                        ));
                    }
                    continue;
                }
                if f.name.starts_with("__") {
                    continue;
                }
                let mut sig = String::new();
                for (i, p) in f.params.iter().enumerate() {
                    if i > 0 { sig.push_str(", "); }
                    let ty = match p.ty {
                        crate::lila_ssa::SsaTy::F32 => "f32",
                        crate::lila_ssa::SsaTy::Bool => "bool",
                        crate::lila_ssa::SsaTy::Void => "void",
                        other => return Err(format!(
                            "error[E_A7_LUA_TYPE]: {}: Lua function '{}' parameter '{}' has type {:?}; the A7 link supports f32/bool scalar helpers only",
                            imp.path, f.name, p.name, other
                        )),
                    };
                    sig.push_str(&format!("{}: {}", p.name, ty));
                }
                let ret = match f.ret {
                    crate::lila_ssa::SsaTy::F32 => "  return 0.0f;",
                    crate::lila_ssa::SsaTy::Bool => "  return false;",
                    crate::lila_ssa::SsaTy::Void => "",
                    ref other => return Err(format!(
                        "error[E_A7_LUA_TYPE]: {}: Lua function '{}' returns {:?}; the A7 link supports f32/bool/void scalar helpers only",
                        imp.path, f.name, other
                    )),
                };
                let decl = format!("fn {}({}) {{\n{}\n}}", f.name, sig, ret);
                for sl in decl.lines() {
                    l.out.push_str(sl);
                    l.out.push('\n');
                    l.line_map.push((imp.file_idx, 1));
                }
            }
        }
    }
    Ok(Source { text: l.out, files: l.files, line_map: l.line_map, input_actions: l.input_actions, baked, prebuilt_ssa: None, lua_imports: l.lua_imports })
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn directive_parsing() {
        assert_eq!(parse_directive("  include \"a.lila\"  ").unwrap().unwrap(), "a.lila");
        assert_eq!(parse_directive("include \"a.lila\" // x").unwrap().unwrap(), "a.lila");
        assert!(parse_directive("// include \"a.lila\"").is_none());
        assert!(parse_directive("let x = 1;").is_none());
        assert!(parse_directive("include \"a.lila\" ;").unwrap().is_err());
        assert!(parse_directive("include a.lila").unwrap().is_err());
    }

    #[test]
    fn splice_and_map() {
        let dir = std::env::temp_dir().join("lila_inc_test");
        let _ = std::fs::create_dir_all(&dir);
        std::fs::write(dir.join("lib.lila"), "global { a: u8 = 1 }\n// local 2\n").unwrap();
        std::fs::write(
            dir.join("main.lila"),
            "// main 1\ninclude \"lib.lila\"\n// main 3\n",
        )
        .unwrap();
        let src = load(&dir.join("main.lila")).unwrap();
        assert_eq!(src.files.len(), 2);
        // spliced lines: main1, blank(the directive), lib1, lib2, main3
        let lines: Vec<&str> = src.text.lines().collect();
        assert_eq!(lines[0], "// main 1");
        assert_eq!(lines[1], "");
        assert_eq!(lines[2], "global { a: u8 = 1 }");
        assert_eq!(lines[4], "// main 3");
        // map: line 3 -> lib.lila line 1
        assert_eq!(src.line_map[2], (1, 1));
        assert_eq!(src.line_map[4], (0, 3));
    }

    #[test]
    fn cycles_are_errors() {
        let dir = std::env::temp_dir().join("lila_cycle_test");
        let _ = std::fs::create_dir_all(&dir);
        std::fs::write(dir.join("a.lila"), "include \"b.lila\"\n").unwrap();
        std::fs::write(dir.join("b.lila"), "include \"a.lila\"\n").unwrap();
        let err = load(&dir.join("a.lila")).unwrap_err();
        assert!(err.contains("cycle"), "{}", err);
    }
}
