//! front/mod.rs — MANY FRONTENDS, ONE IR, ONE COMPILER (v84).
//!
//! ```text
//!   .lila ──(lexer/parser)──────────────▶ ast::Program ─┐
//!                                                       ├─▶ checker::check
//!   .ts  ──(oxc in prod, host_parse here)──▶           │      └▶ synth/codegen
//!   .cs  ──(Roslyn in prod, host_parse here)─▶ LilaFrontIr ──(lower.rs)─┘
//! ```
//!
//! Every host-language frontend parses its NATIVE AST and lowers into the
//! exact same Rust data structure right above `checker::check` — there is
//! no ".lila text generator" step, no per-language codegen, no drift.
//! The architecture's two hard promises:
//!
//!   * NATIVE ERROR DIAGNOSTICS — LilaFrontIr carries the original
//!     (file, line, col) on every node; when the checker, the draw-safety
//!     fixpoint, or the arena spawn-budget proof rejects something,
//!     `diag::render_with_files` points at the exact line of the .cs/.ts
//!     file the developer actually wrote.
//!   * ONE RENDER SPEC — LilaFrontIr carries `render_spec` populated from
//!     `Lila.world({...})` config calls (TS) or `[LilaWorld(...)]`
//!     attributes (C#); render_analyze.rs reads it identically to a .lila
//!     `world { }` block — one structural hash, one synthesized renderer.
//!
//! THE 4 UNIVERSAL MAPPING LAWS (front/laws.rs, front/host_parse.rs):
//!   LAW 1 state      reference types (class/string/object/closures) are
//!                    rejected with guided errors; fields mangle globally
//!                    on collision (Enemy__hp) with display names kept
//!   LAW 2 numbers    fixed/number/float -> Q24.8, double -> f64,
//!                    byte..ushort -> u8..u16, long -> i64; i32/u32 REJECTED
//!                    (16-bit cap); Math.* -> deterministic LUT intrinsics;
//!                    DateTime/Random/console/fetch BLOCKED at compile time
//!   LAW 3 collections FixedArray -> arr, Pool -> pool, RingQueue ->
//!                    queue, LilaStack -> stack; new List/[]/malloc
//!                    REJECTED
//!   LAW 4 systems    Update(ref T)/Update() -> UpdateEnt/Update0,
//!                    Draw(in T)/Draw() -> DrawEnt/Draw0, Init() -> Init;
//!                    Draw* purity enforced
//!
//! The CLI doors: `lilac build game.ts` (transparent — same pipeline as
//! .lila), `lilac front game.ts [--emit-lila out]` (adapter + laws +
//! pretty-print), `lilac render game.cs` (the v2 synthesis reads the
//! frontend's render_spec).

pub mod emit_lila;
pub mod host_lex;
pub mod lua;
pub mod lua_lex;
pub mod lua_link;
pub mod host_parse;
pub mod ir;
pub mod js_parse;
pub mod laws;
pub mod lower;
pub mod mangle;
pub mod math_map;
pub mod retype;
pub mod ts_general;

pub use ir::{HostLang, LilaFrontIr};

/// Compile host source TEXT into a validated (laws-passed, mangled) IR.
/// This is the whole frontend pipeline minus the file IO.
pub fn compile_host_text(lang: HostLang, path: &str, text: &str) -> Result<LilaFrontIr, String> {
    let mut ir = host_parse::parse_host(lang, path, text)?;
    laws::apply(&mut ir)?;
    Ok(ir)
}

/// Compile a host source FILE (.ts/.cs) into the validated IR.
pub fn compile_host_file(path: &std::path::Path) -> Result<LilaFrontIr, String> {
    let p = path.to_string_lossy();
    let lang = HostLang::from_path(&p)
        .ok_or_else(|| format!("'{}' is not a frontend source (.ts/.cs)", p))?;
    let text = std::fs::read_to_string(path)
        .map_err(|e| format!("cannot read '{}': {}", p, e))?;
    compile_host_text(lang, &p, &text)
}

/// THE BUILD FRONT DOOR — `lilac build game.ts` and `lilac build game.cs`
/// route through here. .lila files go straight to include::load; host
/// files go adapter -> laws -> lower -> the same spliced Source shape the
/// rest of the pipeline already consumes (with the host line map, so
/// checker errors land on the host file).
pub fn load_source(path: &std::path::Path) -> Result<crate::include::Source, String> {
    let pstr = path.to_string_lossy().to_string();
    if pstr.ends_with(".lua") {
        let lua_text = std::fs::read_to_string(path)
            .map_err(|e| format!("cannot read '{}': {}", pstr, e))?;
        let out = lua::compile_lua(&lua_text).map_err(|e| format!("{}: {}", pstr, e))?;
        let synth = lua::synthetic_source(&out);
        let nlines = synth.lines().count() + 1;
        let baked = if out.pool_cells.is_empty() { Vec::new() } else { vec![("__lua_strpool".to_string(), out.pool_cells.clone())] };
        return Ok(crate::include::Source {
            text: synth,
            files: vec![crate::include::FileSrc { path: pstr, text: lua_text }],
            line_map: vec![(0, 1); nlines],
            input_actions: None,
            baked,
            prebuilt_ssa: Some(out.module),
            lua_imports: Vec::new(),
        });
    }
    if let Some(lang) = HostLang::from_path(&pstr) {
        let force_general = lang == HostLang::TypeScript
            && std::env::var("LILAC_FORCE_GENERAL_TS").is_ok();
        if force_general {
            let text = std::fs::read_to_string(path)
                .map_err(|e| format!("cannot read '{}': {}", pstr, e))?;
            let lila = ts_general::compile_general_ts(&pstr, &text)?;
            return Ok(general_source(&pstr, &text, &lila));
        }
        match compile_host_file(path) {
            Ok(ir) => {
                if !ir.warns.is_empty() {
                    eprint!("{}", ir::render_warnings(&ir.files, &ir.warns));
                }
                let legacy_src = lower::to_source(&ir);
                if lang == HostLang::TypeScript && crate::validate_lila_text(&legacy_src.text).is_err() {
                    let text = std::fs::read_to_string(path)
                        .map_err(|e| format!("cannot read '{}': {}", pstr, e))?;
                    if let Ok(lila) = ts_general::compile_general_ts(&pstr, &text) {
                        return Ok(general_source(&pstr, &text, &lila));
                    }
                }
                Ok(legacy_src)
            }
            Err(old_err) => {
                if lang == HostLang::TypeScript && !old_err.contains("E_GLSL_") && !old_err.contains("law-2") {
                    let text = std::fs::read_to_string(path)
                        .map_err(|e| format!("cannot read '{}': {}", pstr, e))?;
                    match ts_general::compile_general_ts(&pstr, &text) {
                        Ok(lila) => return Ok(general_source(&pstr, &text, &lila)),
                        Err(g_err) => {
                            if let Some(Ok(lila)) = compile_browser_js(&pstr, &text) {
                                return Ok(general_source(&pstr, &text, &lila));
                            }
                            if g_err.contains("E_TS_") { return Err(g_err); }
                        }
                    }
                } else if lang == HostLang::TypeScript && !old_err.contains("E_GLSL_") {
                    if let Ok(text) = std::fs::read_to_string(path) {
                        if let Some(Ok(lila)) = compile_browser_js(&pstr, &text) {
                            return Ok(general_source(&pstr, &text, &lila));
                        }
                    }
                }
                Err(old_err)
            }
        }
    } else {
        crate::include::load(path).map_err(|e| e.to_string())
    }
}

pub fn general_source(path: &str, ts_text: &str, lila: &str) -> crate::include::Source {
    let lines = lila.lines().count() + 1;
    crate::include::Source {
        text: lila.to_string(),
        files: vec![crate::include::FileSrc { path: path.to_string(), text: ts_text.to_string() }],
        line_map: vec![(0, 1); lines],
        input_actions: None,
        baked: Vec::new(),
            prebuilt_ssa: None,
            lua_imports: Vec::new(),
    }
}

/// Full browser-JS carts (`requestAnimationFrame(step)`, Map/Set, object
/// literals) are not in the deterministic subset. Hand them to the existing
/// general JS frontend (`scripts/js_front.mjs`) after both Rust adapters fail.
/// Returns `None` for every other file so their named rejections stay loud.
pub fn compile_browser_js(path: &str, text: &str) -> Option<Result<String, String>> {
    if !text.contains("requestAnimationFrame") {
        return None;
    }
    let mut candidates = vec![std::path::PathBuf::from("scripts/js_front.mjs")];
    if let Ok(exe) = std::env::current_exe() {
        let mut p = exe;
        for _ in 0..6 {
            p.pop();
            candidates.push(p.join("scripts/js_front.mjs"));
        }
    }
    let script = candidates.into_iter().find(|p| p.is_file())?;
    let stamp = std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .map(|d| d.as_nanos())
        .unwrap_or(0);
    let tmp = std::env::temp_dir().join(format!("lila_jsfront_{}_{}.lila", std::process::id(), stamp));
    let status = std::process::Command::new("node")
        .arg("--expose-internals")
        .arg(&script)
        .arg(path)
        .arg("-o")
        .arg(&tmp)
        .status();
    let out = match status {
        Ok(s) if s.success() => std::fs::read_to_string(&tmp).ok(),
        _ => None,
    };
    let _ = std::fs::remove_file(&tmp);
    out.map(Ok)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn dispatch_by_extension() {
        assert_eq!(HostLang::from_path("game.ts"), Some(HostLang::TypeScript));
        assert_eq!(HostLang::from_path("game.cs"), Some(HostLang::CSharp));
        assert_eq!(HostLang::from_path("game.lila"), None);
        assert_eq!(HostLang::from_path("game.tsx"), None);
    }

    #[test]
    fn unknown_extensions_are_rejected_loudly() {
        let err = compile_host_file(std::path::Path::new("nope.py")).expect_err("reject");
        assert!(err.contains("not a frontend source"), "{}", err);
    }
}
