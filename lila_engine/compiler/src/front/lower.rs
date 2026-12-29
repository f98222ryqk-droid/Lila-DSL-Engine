//! front/lower.rs — the bridge from LilaFrontIr into the REAL pipeline.
//!
//! The lowering is deliberately boring: emit the .lila text (the same
//! bytes `--emit-lila` shows) and run it through the production
//! .lila lexer + parser. That buys three properties for free:
//!
//!   1. the pretty-printer and the lowering can NEVER drift — what you
//!      inspect with --emit-lila is bit-for-bit what the compiler
//!      consumes;
//!   2. the entire existing front half (parser recovery, synth/gameplay/
//!      states/scope expansion passes, the checker, the arena spawn-budget
//!      proof) runs UNCHANGED — the host language is just another front
//!      door into `checker::check`;
//!   3. diagnostics flow through diag::render_with_files with the host
//!      line map: a checker rejection at emitted line N points at the
//!      exact .ts/.cs line N came from.
//!
//! (A future direct in-memory `Program` constructor can skip the parse —
//! the contract to preserve is that --emit-lila output and the consumed
//! form stay identical.)

use crate::ast::Program;
use crate::include::{FileSrc, Source};

/// Lower the IR into a spliced multi-file Source: the emitted .lila text
/// with a line map that resolves every emitted line back to its host
/// (file, line).
pub fn to_source(ir: &crate::front::ir::LilaFrontIr) -> Source {
    let (text, line_map) = crate::front::emit_lila::emit(ir);
    Source {
        text,
        files: ir
            .files
            .iter()
            .map(|f| FileSrc { path: f.path.clone(), text: f.text.clone() })
            .collect(),
        line_map,
        input_actions: None,
        baked: Vec::new(),
            prebuilt_ssa: None,
            lua_imports: Vec::new(),
    }
}

/// Parse the lowered source into the ast::Program (the real parser).
/// Returns the program + the atom table the checker needs.
pub fn parse_lowered(source: &Source) -> Result<(Program, Vec<String>), String> {
    let (toks, atom_names) = crate::lexer::Lexer::new(&source.text).tokenize()?;
    let mut p = crate::parser::Parser::new(toks, atom_names.clone());
    let prog = p.parse_program()?;
    if !p.errors.is_empty() {
        return Err(p.errors.join("\n\n"));
    }
    Ok((prog, atom_names))
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::front::{compile_host_text, HostLang};
    use crate::diag;

    const TS_CART: &str = r#"
        Lila.game({ title: "TS FRONT", width: 96, height: 64, wrap: false });
        Lila.world({ space: "iso_2_5d", camera: "fixed_angle", angle: 35, bounds: [128, 96, 24] });
        Lila.entities({ actors: ["dynamic_sprites", 64], vfx: ["analytic_fields", 32] });
        Lila.lighting({ sun: [-4, -8, -3, "soft_penumbra"], lamps: 4 });
        Lila.style({ light: [0.30, 0.62, 0.85], sun: [1, 2, 1], fog: [0x8090A8, 4.0, 16.0], quantize: 24 });
        Lila.render({ prims: [["sphere", "orbs", 64], ["glow", "sparks", 32], ["box", "walls", 16]], style: "main", maxPrims: 112, tile: 32 });

        interface Orb  { x: fixed; y: fixed; z: fixed; r: fixed; life: u8 = 90; }
        interface Wall { x: fixed; y: fixed; z: fixed; }

        Lila.global({ t: ["u16", 0], hits: ["u16", 0], aim: ["fixed", 48.0] });
        Lila.textSource("hud", "WORLD");

        function init() {
          Lila.spawn(Wall, { x: 42.0, y: 26.0, z: 2.0 });
          Lila.spawn(Orb, { x: 48.0, y: 4.0, z: 10.0, r: 1.25 });
        }
        function update() {
          t = t + 1;
          if (Lila.key("fire")) { hits = hits + 1; }
        }
        function draw(e: Orb)  { Lila.drawq("orbs", e.x, e.y, e.z, e.r, 0, 0x8844CCFF); }
        function draw(e: Wall) { Lila.drawq("walls", e.x, e.y, e.z, 0.5, 0, 0xB0B0B0FF); }
        function draw() {
          Lila.text("hud", 2, 2, 0x88AAFF);
          Lila.num(hits, 2, 10, 0xFFFFFF);
        }
    "#;

    fn lowered(src: &str, lang: HostLang, path: &str) -> Source {
        let ir = compile_host_text(lang, path, src).expect("front compile");
        to_source(&ir)
    }

    #[test]
    fn the_emitted_lila_parses_with_the_production_parser() {
        let source = lowered(TS_CART, HostLang::TypeScript, "game.ts");
        let (prog, _atoms) = parse_lowered(&source).expect("parse lowered");
        assert!(prog.game.is_some());
        assert_eq!(prog.entities.len(), 2);
        assert_eq!(prog.fns.len(), 5);
        assert!(prog.world.is_some());
        assert_eq!(prog.entity_layers.len(), 2);
        assert!(prog.lighting.is_some());
        assert_eq!(prog.styles.len(), 1);
        assert_eq!(prog.renders.len(), 1);
    }

    #[test]
    fn the_full_pipeline_compiles_a_ts_cart_to_libyte_bytes() {
        let source = lowered(TS_CART, HostLang::TypeScript, "game.ts");
        let (bytes, report) = crate::compile_source(&source, None, None, None, None)
            .expect("the .ts cart compiles end to end");
        assert!(!bytes.is_empty());
        assert!(bytes.len() > 64, "a real cartridge, not a stub");
        let _ = report.version;
    }

    #[test]
    fn checker_rejections_point_at_the_host_file_line() {
        // bad field name — the .lila checker rejects it at an EMITTED line;
        // render_with_files resolves that line back to game.ts
        let bad = TS_CART.replace("t = t + 1;", "t = tt + 1;");
        let source = lowered(&bad, HostLang::TypeScript, "game.ts");
        let err = crate::compile_source(&source, None, None, None, None)
            .expect_err("unknown global must fail");
        let rendered = diag::render_with_files(&source, &err);
        assert!(rendered.contains("game.ts:"), "host file in the diagnostic: {}", rendered);
        // the write `t = tt + 1;` is on TS line 20 (1-based)
        let l = bad.lines().position(|l| l.contains("t = tt")).unwrap() + 1;
        assert!(rendered.contains(&format!("game.ts:{}", l)), "line {} in: {}", l, rendered);
    }

    #[test]
    fn law_failures_never_reach_the_pipeline() {
        let bad = "function update() { let r = localStorage.getItem(\"x\"); }";
        let err = compile_host_text(HostLang::TypeScript, "game.ts", bad).expect_err("blocked");
        assert!(err.contains("law-2/numbers"), "{}", err);
        assert!(err.contains("--> game.ts:1"), "{}", err);
    }

    #[test]
    fn the_world_analyzer_reads_the_frontend_render_spec() {
        // the SAME WorldAnalysis runs whether the world came from .lila or
        // from the TS config calls — one structural hash
        let source = lowered(TS_CART, HostLang::TypeScript, "game.ts");
        let (prog, _) = parse_lowered(&source).expect("parse");
        let a = crate::opt::render_analyze::analyze(&prog, "game.ts").expect("analyze");
        assert_eq!(a.topology, crate::ast::SpaceKind::Iso25d);
        assert!(matches!(a.camera, crate::ast::CameraDof::FixedAngle(_)));
        assert_eq!(a.depth_order, crate::opt::render_analyze::DepthOrder::MonotonicAxis);
        assert_eq!(a.traversal, crate::opt::render_analyze::Traversal::AnalyticTiles);
        assert_eq!(a.light.point_lights, 4);
        assert!(a.light.soft_penumbra);
        assert_eq!(a.bounds, (128, 96, 24));
    }

    /// THE END-TO-END GATE: both demo fixtures (the TS and C# faces of the
    /// same game) compile through the REAL pipeline into real .libyte
    /// bytes — `lilac build` on a .ts/.cs is `lilac build` on a .lila.
    #[test]
    fn the_demo_fixtures_compile_end_to_end() {
        let root = std::path::Path::new(env!("CARGO_MANIFEST_DIR")).join("../demo/front");
        for (name, lang) in [
            ("game.ts", HostLang::TypeScript),
            ("Game.cs", HostLang::CSharp),
        ] {
            let path = root.join(name);
            assert!(path.exists(), "missing fixture {}", path.display());
            let source = crate::front::load_source(&path).expect(name);
            let (bytes, _report) = crate::compile_source(&source, None, None, None, None)
                .unwrap_or_else(|e| panic!("{}: {}", name, e));
            assert!(!bytes.is_empty(), "{} produced no bytes", name);
            assert!(bytes.len() > 64, "{}: a real cartridge", name);
            let _ = lang;
        }
    }

    /// The C# fixture lowers to the same structural world the .lila and .ts
    /// fixtures declare (the render synthesis reads it identically).
    #[test]
    fn the_cs_fixture_declares_the_iso_world() {
        let root = std::path::Path::new(env!("CARGO_MANIFEST_DIR")).join("../demo/front/Game.cs");
        let source = crate::front::load_source(&root).expect("load");
        let (prog, _) = parse_lowered(&source).expect("parse");
        let a = crate::opt::render_analyze::analyze(&prog, "Game.cs").expect("analyze");
        assert_eq!(a.topology, crate::ast::SpaceKind::Iso25d);
        assert_eq!(a.layers.len(), 3);
        assert_eq!(a.light.point_lights, 4);
    }
}
