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

EXCLUDED FROM THIS ZIP (all regenerable, by design)
--------------------------------------------------
  build outputs: compiler/target/, the native runner binary, runtime
  object files (wasm.wasm.o etc.), audio dumps, zig caches
  the fixture/golden farm: baked fixture carts + goldens + their
  generators (scripts/gen_*.py, runtime gen_*.zig) — regenerate with
  the tools above
  turbo_rush_baseline/ — an earlier snapshot kept in the work tree for
  comparison; not part of the engine
  History: CHANGES.md documents every version to v90.
