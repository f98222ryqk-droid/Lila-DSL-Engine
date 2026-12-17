LILA ENGINE — zip contents and how to rebuild each part
==========================================================

WHAT IS IN HERE
----------------
  compiler/     the lilac Rust compiler: .lila source -> .libyte cart.
                src/ + Cargo.toml + Cargo.lock + build.rs + vendored crates
                (builds offline; no network, no crates.io).
                build:   cd compiler && cargo build --release
                use:     ./compiler/target/release/lilac build game.lila -o game.libyte
                         ./compiler/target/release/lilac disasm game.libyte
                         ./compiler/target/release/lilac watch game.lila
  runtime/      the engine core: src/ is the exact import closure of the two
                build roots (src/runner.zig native host, src/wasm.zig browser
                host). Everything is built FROM SOURCE; no build outputs ship.
                build:   ZIG=/path/to/zig scripts/build_engine.sh
                         (writes web/lila.wasm + the native runner)
  web/          the browser runs: lila.wasm (engine, prebuilt), lilac.wasm
                (compiler, prebuilt), editor.html (in-browser IDE), index.html.
                The two .wasm files are the CURRENT builds of this tree
                (the engine this cart/gate was verified against); rebuild
                with the commands above any time.
  docs/         LANGUAGE.md (the language), SPEC.md (bytecode + cart format),
                OPT_RENDER.md (Law-5 render surface), MOSAIC*.md (the GPU
                draw-data architecture), FORGE.md, FRONTENDS.md
  spec/         render_spec.toml
  hosting/      host bindings: C (hosting/include), Unity, Unreal, wgpu,
                net (lilanet) — see hosting/INTEGRATION.md
  demo/         example carts, .lila sources and their compiled .libyte twins,
                forge assets (meshes, clips, textures, rigs)
  scripts/      build_engine.sh, build_game.sh, verify_web.sh,
                engine_profiles.sh, wasm_compiler_test.mjs, editor_flow_test.mjs
  turbo_rush/   the Turbo Rush port: turbo_rush_sim.ts (deterministic sim
                core), the transpiler (transpiler.bundle.js) that lowers
                TS -> .lila, 43 baked .obj meshes, the compiled cart, and
                lila_demo.html (3-tab browser demo).
                run:  cd compiler && cargo build --release
                      cd ../turbo_rush
                      ../compiler/target/release/lilac build turbo_rush_sim.lila \
                          -o tr.libyte
                      python3 -m http.server  # open lila_demo.html / editor.html

TOOLCHAIN REQUIREMENTS
----------------------
  Rust (edition 2021) — any stable; vendor/ is checked in, cargo builds
  offline.    -> cd compiler && cargo build --release
  Zig 0.16.x  -> ZIG=/path/to/zig scripts/build_engine.sh
  No other dependencies. Engine math is Q24.8 fixed-point (bit-exact
  determinism native vs wasm); the optimizer changes speed, never bits.

VERIFY A BUILD IN 60 SECONDS
----------------------------
  # 1. compiler round-trip (byte-identity, web vs CLI):
  node scripts/wasm_compiler_test.mjs
  # 2. engine test suites:
  ZIG=/path/to/zig bash scripts/build_engine.sh --test
  # 3. end-to-end browser gate:
  bash scripts/verify_web.sh
  # 4. play something:  cd web && python3 -m http.server
     open http://localhost:8000/editor.html  (Ctrl+O demo/demo.lila, F5=run)

WHAT MUST SHIP: TEST & ASSET HARNESS
------------------------------------
  A source export is not complete without the harness. These files are
  tracked and must be present (git archive includes them; there is no
  export-ignore in .gitattributes and .gitignore excludes no test or bin):
    runtime/src/test_*.zig            36 suites (32 in build_engine.sh --test
                                      plus test_epilogue, test_hw_intrinsics,
                                      test_sim_carve, test_spatial_grid in
                                      their own gates)
    runtime/src/test_render_gen.zig   render_gate.sh step 4
    runtime/src/test_present.zig, test_render_v2.zig, test_mosaic_analytic.zig
    demo/forge_multirig/multirig.bin  1184 B, sha256
                                      b1e61fa15895bc3d764cecec6a6f3f8f36c48e700179220a1add124293e4f5ec
    runtime/src/test_v23_fixture.lila, demo/test_f32_fixture.lila,
    demo/test_states_fixture.lila, demo/test_v20_fixture.lila
    goldens_v23.14.sha256 + the 124 files it verifies
  scripts/preflight_harness.sh enforces all of this and is called by
  scripts/build_engine.sh, scripts/render_gate.sh and scripts/run_diff.sh.
  A missing or corrupt harness file fails the gate loudly; it is never a
  silent skip. Make source zips with:
    git archive HEAD lila_engine > lila_engine-src.tar

EXCLUDED FROM THIS ZIP (all regenerable, by design)
---------------------------------------------------
  build outputs: compiler/target/, the native runner binary, runtime
  object files (wasm.wasm.o etc.), audio dumps, zig caches
  turbo_rush_baseline/ — an earlier snapshot kept in the work tree for
  comparison; not part of the engine
  History: CHANGES.md documents every version to v90.
