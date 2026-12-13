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
pub mod host_parse;
pub mod ir;
pub mod laws;
pub mod lower;
pub mod mangle;
pub mod math_map;
pub mod retype;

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
    if HostLang::from_path(&path.to_string_lossy()).is_some() {
        let ir = compile_host_file(path)?;
        // warnings do not stop the build: they name a risk and its fix
        if !ir.warns.is_empty() {
            eprint!("{}", ir::render_warnings(&ir.files, &ir.warns));
        }
        Ok(lower::to_source(&ir))
    } else {
        crate::include::load(path).map_err(|e| e.to_string())
    }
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
