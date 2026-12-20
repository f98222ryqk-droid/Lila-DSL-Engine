# Changelog

All notable changes to LILA Engine are recorded here.

## [Unreleased] - 2026-12-20 (Godot-parity Slice 3a: web UI host input)

### Added

- Browser host bridge `web/ui_host.js` wiring pointer down/move/up/cancel,
  wheel, keydown/keyup, touch start/move/end/cancel, window focus/blur and
  resize into the Slice 2b UI controls and the Slice 2a raw action pool.
  CSS -> DPR -> backing-store -> 64x48 framebuffer coordinate mapping,
  neutral outside input, clamped captured drags, single-owner pointer/touch
  capture (second finger cannot steal it), wheel only over scroll controls.
- Key rule: editing keys in a focused text control go directly to the text
  layer and are kept out of the raw action pool; Shift stays raw for
  Shift+Tab and drives text selection; held/repeat keydowns are ignored so a
  held key fires once; blur clears held/raw state and capture.
- Additive Wasm exports `lila_ui_*` in `runtime/src/ui_controls.zig` +
  `runtime/src/wasm.zig` (pointer/wheel/hit/focus/text/state getters and a
  64x48 RGBA frame staging export). Committed demo cart
  `web/ui_kit.libyte` (4,450 B) and static preview page
  `web/ui_preview.html` (no build step at open time).
- Gate `scripts/test_web_host_input.sh` (**PASS 42 FAIL 0**) with Node
  synthetic DOM events (no real browser): click at 3 window sizes x 2 DPRs,
  wheel in/out, drag capture leave/release/second finger, typing/held key,
  action layer outside text, touch, resize, 64x48 RGBA frame; anti-vacuous
  broken coordinate scale (`--sabotage` prints notice first and click
  misses); existing state/fp/input/scene/ui-controls gates all pass. Docs:
  `docs/WEB_UI_HOST.md`.
- Rebuilt `web/lila.wasm` + `runtime/wasm.wasm` at 1,000,060 B sha256
  `6278cd99...`; only the narrow Wasm size/sha pins in
  `test_input_actions.sh` and `test_scene_format.sh` changed among existing
  assertions.

## [Unreleased] - 2026-12-20 (Godot-parity Slice 2b: UI controls)

### Added

- Editor UI controls built on the existing vbox/hbox/anchor layout pass:
  scroll container (clipped content, wheel + drag, clamped, scrollbar), text
  input (caret, insert/backspace/delete, left/right/home/end, shift selection,
  Enter submit, single/multi line, polled value), rich text label
  (`<color=#RRGGBB>` + `<b>`), dropdown/select, 0..1 step slider, tab
  container, and a focus graph with a visible ring. Demo screen
  `demo/ui_kit.lila` + `demo/ui_kit.lilainput` (14 actions, 28 bindings);
  every layout/animation value and the 64x48 framebuffer live in the new
  OutArena `.ui` section, so UI state never enters hashed sim memory.
- Runtime `runtime/src/ui_controls.zig` (selectors 66..97, `dom_ui_*`
  builtins), pure `dom_2d.paintQuad`, `dom_webgl` selector routing,
  `strings.insertChar/deleteAt`, spawn pseudo fields `control:`/`ctl_id:`,
  `engine.uiLayoutPass` rect publication, runner `--probe` UI rows, `--ppm`
  UI frame fallback and `--corrupt-ui-clamp` sabotage tooth.
- Gate `scripts/test_ui_controls.sh` (**PASS 55 FAIL 0**) covering layout math
  at 64x48/80x60/96x72, scroll clamp 0/mid/39 + no overshoot, text editing and
  final strings, dropdown/slider/tab choices, action-driven focus order
  Tab/Shift+Tab/arrows/gamepad d-pad/stick, PPM colour-cluster floor (17
  clusters >= 12, 74 yellow ring px only on focused control), rich bold/colour
  pixels, UI-vs-sim hash isolation, state goldens 90/90 + 9/9, render gate
  ALL GREEN, and anti-vacuous scroll sabotage. Docs: `docs/UI_CONTROLS.md`.
- Existing gate pins updated narrowly: `test_input_actions.sh` and
  `test_scene_format.sh` pin the rebuilt Wasm (998,201 B, sha256
  `38e08d53...`) and use Wasm source checks instead of an old-commit file
  diff.

## [Unreleased] - 2026-12-20 (Godot-parity Slice 2a: named input actions)

### Added

- Human-readable `.lainput` action map (strict TOML subset, `version = 1`):
  named `axis`/`button` actions with axis deadzones and keyboard (with
  `none|shift|ctrl|alt` modifiers), gamepad button/axis and touch-area
  bindings. Schema and tables in `docs/INPUT_ACTIONS.md`; demo
  `demo/sample.lilainput` + `demo/input_actions.lila`.
- Compile-time parser/validator in `compiler/src/input_format.rs` with 14
  named `E_INPUT_*` errors carrying `file:line`; `lilac input check|dump`,
  `input_map "file.lainput"` directive, and bake into ordinary LILA (hidden
  raw-device pool + action state arrays). Runtime never parses map text.
- Gameplay action builtins `action_value(#a)` (fixed),
  `action_pressed/just_pressed/just_released(#a)` (bool); exact Q24.8
  deadzone law (`abs(v) <= d -> 0`), first-nonzero merge over keyboard file
  order, gamepad controllers 0..3, then touch; up to 4 controllers, missing =
  neutral.
- Native runner shims `--keys` (scripted keyboard events) and `--device`
  (23-word raw device stream) via `runtime/src/input_actions.zig`; web/mobile
  shim `web/input_actions.js` (DOM key events, Gamepad API polling, touch
  pointer areas, `lila_pool_cell_write`). LIR2 v4 movie format (104 B/frame)
  records raw device words; v3 and no-map carts unchanged.
- Gate `scripts/test_input_actions.sh` (PASS 51 FAIL 0), helpers
  `scripts/input_actions_replay.mjs` (Wasm replay of v4 movie on unchanged
  `web/lila.wasm`) and `scripts/input_shim_test.mjs` (Node shim mapping + Wasm
  pool write); anti-vacuous `--corrupt-input deadzone|merge`.
- Feature-off bytes unchanged: tiny no-input `.libyte` 108 B sha256
  `d15544cb...`; `web/lila.wasm`/`runtime/wasm.wasm` 983,715 B sha256
  `cd8f1030...`. Untested here: real browser keyboard/Gamepad API events and
  real mobile touch hardware (shim logic + Wasm integration covered in Node).

## [Unreleased] - 2026-12-20 (Godot-parity Slice 1: `.lilascene` scene format)

### Added

- Human-readable `.lilascene` scene format (TOML, `version = 1`) with a tree
  model, named error codes with `file:line`, canonical save path, and bake
  into ordinary `.libyte`; schema in `docs/SCENE_FORMAT.md`, example
  `demo/sample.lilascene` (3 parented nodes, 2D/2D/3D, visual + gameplay
  fields).
- `lilac scene check|dump|save <file> [-o out] [--corrupt-scene]`,
  `lilac build <file.lilascene>`, `lilac build --scene <file.lilascene>`, and
  the compile-time `.lila` directive `scene_file "file.lilascene"`. Runtime
  never parses scene text; existing `.lila` syntax and render/FORGE manifests
  are unchanged.
- `demo/scene_game.lila` (scene-built) and `demo/scene_hand.lila` (hand-built
  twin) demonstrate bit-exact parity: same 882-byte `.libyte`, final state
  hash `0x5c9be5630b553b47`, and byte-identical 36,878-byte PPM.
- `scripts/test_scene_format.sh`: **PASS 22 FAIL 0**, covering canonical
  round-trip, baked state/render parity, all 14 named `E_SCENE_*` errors,
  `--corrupt-scene` anti-vacuous sabotage, and unchanged no-scene baseline
  (tiny `.libyte` 108 B; runtime wasm 983,715 B; head pin `990e444`).

### Gates

- `cargo test --release`: 406 lib + 195 bin pass, 0 failed, 2 ignored;
  `test_state_gate.sh`: 90/90 + 9/9; `test_fp_rules.sh` PASS;
  `render_gate.sh --strict`: ALL GREEN (124 goldens, zero drift);
  `test_scene_format.sh`: PASS 22 FAIL 0. `runtime/` and `web/lila.wasm`
  unchanged from `990e444`.

---

## [Unreleased] - 2026-12-20 (Slice 6: horizon occlusion, FMA cleanup, hygiene)

### Added

- Road-gate horizon occlusion in front of the Mosaic kernel
  (`runtime/src/turbo_boot.zig`, `runtime/src/runner.zig`): per-row conservative
  ray-distance lower bound (`row_min_t`) and a row-group skip when the row's
  bound is strictly farther than every lane's current nearest hit. Seed 7,
  300 frames: **5,011,547 row-group calls rejected** (16,705.2/frame; non-mesh
  1,827,433, mesh triangle rows 3,184,114; 40,092,376 lane tests). 5-run frame
  time (min/median/max): shadow-off total **8.0070 -> 7.9592 ms** (spread
  1.5540 -> 1.1457), kernel **2.6745 -> 2.4815 ms** (spread 0.4440 -> 0.2419),
  shadow-on total **9.3591 -> 7.7982 ms**. 0 differing pixels in 6 of 6 frames
  (0/150/299 x seeds 7 and 8) against the HEAD runner; no golden re-recorded.
  `--corrupt-occlusion` disables the pass; new `[8b]` anti-vacuous leg in
  `scripts/test_turbo_rush_full.sh` (Turbo PASS 44 FAIL 0).
- Root `LICENSE` (MIT, Copyright (c) 2026 Sanad Issa) and root `.gitattributes`
  (`lila_engine/compiler/vendor/** linguist-vendored`).

### Changed

- FMA render cleanup: `localFastRsqrt1` in `turbo_boot.zig` now reuses lane 0
  of the generated `gen.mqFastRsqrtFma` (one definition, not two); comments in
  `turbo_boot.zig` and `compiler/src/opt/render_modern.rs` clarify the historical
  name and mul/add Newton steps (not fused FMA). Emitted Zig/WGSL, `OP_FMA_F32`,
  auto-FMA contraction and all hashes unchanged. A real-fused-FMA cleanup was
  dropped because WGSL has no bit-stable fma and it would change output.
- Rebuilt tracked default `runtime/runner`, `runtime/wasm.wasm` and
  `web/lila.wasm` from the updated runtime.

### Gates

- `cargo test --release`: 401 lib + 195 bin pass, 0 failed, 2 ignored;
  `test_state_gate.sh`: 90/90 + 9/9; `test_fp_rules.sh` PASS;
  `render_gate.sh --strict`: ALL GREEN (124 goldens, zero drift);
  `test_lila_ssa_abi.sh` PASS 30/0; `test_shim_sim.sh` PASS 19/0;
  `test_ts_completeness.sh` 76/76 + fuzz 500/500; `test_shim_webgl.sh` PASS
  26/0; `test_shim_2d_audio.sh` PASS 35/0; `test_ssa_ctx_opt.sh` PASS 35/0
  (internal Turbo PASS 44/0); `test_ts_realworld.sh` PASS (realworld 60/60,
  fuzz 500/500, turbo 1/1, sabotage 1/1, named-error 2/2, timing median
  738.1 ms);
  `test_second_transpiled_game.sh` PASS 46/0; `test_turbo_rush_full.sh` PASS
  44/0 (seed 7 `0xDB342CDA8A7A521B`, seed 8 `0xFB0F6724AA8A5746`, rollback
  step60 `0xFE2CEDB0389895A5`, step61 `0x4CCEB308ED97C6AE`, RG10 0-diff);
  `test_wasm_diff.sh` ALL GREEN (31 checks, 21 carts, 630 samples, movie);
  `test_omniopt_gfx.sh` PASS 17/0.

---

## [Unreleased] - 2026-12-19 (OmniOpt v2.62 integration)

### Added

- `tools/omniopt/` holds Sanad's OmniOpt/SOUL v2.62 source as a separate
  crate/tool: `soul/` (binary `soul`), its `rust/crates/omniopt-vdp/` path
  dependency, upstream manifests/WORKLOGs and the exact LILA `.ll` pair
  fixtures (`kernels/renderTileVecCore.ll`, `kernels/shadeHit.ll`). It stays
  outside the engine cargo workspace, so `compiler` totals stay 401 + 195.
- `scripts/test_omniopt_gfx.sh`: runs soul's 191-test release suite and
  selftest, `gfx-synth` on the LILA pair and Mosaic corpus kernels (`meshlet`,
  `raster`) for `wgsl` and `wasm-simd`, checks the real Mosaic WGSL rejection
  by the `.ll`-only frontend, asserts unchanged-pipeline invariants (no path
  references, state 90/90 + 9/9, render gate ALL GREEN), and has two
  anti-vacuous sabotage legs (corrupted kernel input, tampered emit verdict).
  Result: **PASS 17 FAIL 0**.
- `docs/OMNIOPT.md` documents what the tool is, how to run it, where it
  lives, the per-kernel results and what is not wired.

### Changed

- `.gitignore` ignores the `lila_engine/tools/omniopt-scratch/` build scratch
  and the tool's `target/` outputs.
- No engine render-path code, spec or generated renderer changed. No kernel
  is wired: soul's gate leaves the LILA pair incumbent standing (no Tier-1
  collapse candidate) and soul's frontend accepts only `.ll`/built-in kernel
  ids, rejecting direct WGSL input; accepted Mosaic corpus kernels are
  reconstructed demo kernels, not our generated Mosaic WGSL.

---

## [Unreleased] - 2026-12-19 (Slice 5)

### Added

- `liblila_hal`: 15 entry points in `runtime/src/lila_hal.zig` with matching
  C (`hosting/include/lila.h`, `runtime/src/lila_c.zig`) and WASM
  (`runtime/src/wasm.zig`) exports, declared in `spec/render_spec.toml`
  (`group = "hal"`, `public = true`, regenerated ABI files via `cargo build`):
  `init`, `version`, `submit_meshlets`, `submit_analytic`,
  `submit_hud_glyphs`, `submit_2d_quads`, `present_rgba`,
  `play_spatial_voice`, `pull_audio`, `read_input`, `step_tick`,
  `state_hash`, `snapshot_size`, `snapshot_save`, `snapshot_load`.
  `docs/LILA_HAL.md` documents every call, record layout, guarantees and a
  minimal host loop. Integer-only rasterizer/audio, 256-command presentation
  queue, 16 spatial voices, rollback snapshots.
- `liblila_dom` (`runtime/src/dom_2d.zig`) stays layered on shared pure
  helpers from `lila_hal.zig` (`glyphRows`, `inputDown`, `inputPressed`,
  blend/fixed-pixel conventions); DOM selectors and ABI unchanged.
- `liblila_sim` bridge for JS carts (`runtime/src/dom_js.zig` +
  `runtime/src/astar_core.zig`, also used by `vm21.astar`): lazy global
  `liblila_sim` with `gridCircle`, `gridBox` and `astar` backed by
  `spatial_grid.Grid` and deterministic 8-way A*; lazy global resolution
  keeps the startup heap layout and golden Turbo state hashes identical.
- Second transpiled game `demo/front/ts_kestrel_run.ts`: 445-line top-down
  lane shooter KESTREL RUN using `Map`, `Set`, closures, pooled particles,
  Canvas2D drawing, WebAudio oscillator/gain graph, `liblila_dom_input` and
  `liblila_sim.gridCircle`/`gridBox`/`astar`. General `scripts/js_front.mjs`
  DOM shim lowering emits raw `dom_canvas_*`/`dom_audio_*`/`dom_input_*`
  intrinsics and hidden arrays only when the shim is used; non-shim carts
  keep byte-identical output.
- Gate `scripts/test_second_transpiled_game.sh`: 300 frames, 4-tier
  bit-exact hashes, 4 KiB Merkle root, rollback parity on WASM + native C,
  HAL presentation/audio parity, >=4 colour clusters with no blank/white
  frames, deterministic 4-tier WAV, anti-vacuous sabotage legs, and
  median-of-5 timing with spread. Result: **PASS 46 FAIL 0**.

### Changed

- `scripts/test_ssa_ctx_opt.sh` `dom_2d.zig` size pin updated 49300 -> 49316
  bytes after layering on `liblila_hal`; 2D/audio state, audio and 360-PPM
  hashes remain byte-identical.
- `scripts/wasm_dom_aux.mjs` honors `LILA_WASM` for alternate engine builds.
- Rebuilt tracked default `runtime/runner`, `runtime/wasm.wasm` and
  `web/lila.wasm` from the updated runtime.

---

## [Unreleased] - 2026-12-19 (Slice 4)

### Added

- General JS/TS lowering for real-world code: optional chaining `?.`,
  nullish coalescing `??`, array/object nested destructuring with defaults
  and rest, call/new spread and array spread, `sort(comparator)` total-order
  enforcement, and `try`/`catch`/`finally` + `throw` via op48/op49 exception
  cells with targeted reachability guards. `Number()` hex/exponent,
  `parseFloat` exponents, `parseInt` radix validation, `Number.toString(radix)`,
  and lazy `Math.imul`/`clz32`/`fround`/`trunc`. Unsupported constructs raise
  named `E_TS_*` errors in `ts_general.rs`.
- New gate `scripts/test_ts_realworld.sh` with 60 realistic programs under
  `demo/ts_realworld/`, four-tier equality (Zig VM, WASM, C AOT, LLVM AOT),
  differential fuzz 500, Turbo Rush pinned hashes, anti-vacuous wrong-lowering
  sabotage, named-error checks, and median-of-5 timing with spread.
- `docs/SLICE6_JS_ABI.md` documents op48/op49, lazy Math builtins,
  conversions, and sort total-order/stability. Rebuilt tracked
  `runtime/runner` and `runtime/wasm.wasm` = `web/lila.wasm`.

### Changed

- `scripts/test_ts_completeness.sh` default/minimum `FUZZ_N` is 500 (was 250)
  and supports `TS_COMPLETENESS_ONLY_FUZZ=1` early exit. Turbo Rush `.lila`,
  `.libyte`, and state hashes stay byte-identical (targeted guards and
  legacy f32-exact literal band).
- `scripts/test_ssa_ctx_opt.sh` anti-vacuous DFE-off WebGL probe builds via
  the legacy path without `LILAC_FORCE_GENERAL_TS=1`; strict forced-general
  now rejects its object literal with `E_TS_OBJECT_LITERAL`. Assertion
  (1280 B before vs 715 B after) is unchanged. `front/mod.rs` keeps legacy
  `E_GLSL_*` diagnostics instead of replacing them with `E_TS_*`.

---

## [Unreleased] - 2026-12-17

### Fixed

- AST-mirror constant folding no longer folds loop conditions from pre-loop
  values of variables assigned in the loop body (`Stmt::While` invalidates
  body-assigned names before folding the condition), fixing the Turbo Rush
  `while (more != 0.0f) { ... more = 0.0f; }` miscompile that turned the loop
  unconditional. The Turbo `.libyte` is byte-identical to the all-off
  baseline (489,539 B).
- Display epilogue `/255` colour scaling bug: `pixelCtx`, `runMulti` and
  `pixel8` in the hand-written `runtime/src/display_epilogue.zig` / `.wgsl`
  evaluated `clamp01(gr*255+d) / 255`, so clamp01 ran in 0..255 code space,
  returned at most 1.0, and the final `/255` collapsed every colour to near
  zero (regression pin before: flat `(16,16,16)`, default `(16,16,16)`).
  Corrected grouping is `clamp01((gr*255+d) / 255)` (vector and WGSL match);
  after: flat `(156,200,229)`, default `(148,200,229)`. `spec/render_spec.toml`
  only declares epilogue order/default, so no generated file or opcode was
  edited. The WGSL twin now uses residual-refined `div_rn`/`sqrt_rn` because
  WGSL `/` is only guaranteed to 2.5 ULP and `sqrt` to 2 ULP (the restored
  full-range values exposed 2 last-ULP byte crossings); byte parity is now
  0 diff over 900000 bytes and 0 diff over 300000 RG10 words (`first=0xC0000000`),
  with the new `probe_epilogue_rg10.zig` exercising `pixel8`. Added regression
  test and `/255` sabotage leg. No state golden changed (90/90 + 9/9).
- WebAudio shim PCM now reaches engine audio output: the 44100 Hz integer
  mixer's 735-sample frames recorded in `dom_2d.zig` aux PCM are pulled by
  `audio.pull` (host statics outside `c.mem`, reset on init and timetravel
  restore) without changing the legacy audio hash or state. Runner output is
  a real mono 16-bit `game.wav`; `test_shim_2d_audio.sh` verifies header,
  sample count, RMS/peak and 4-tier byte identity (360 frames -> 529244 B,
  264600 samples, RMS 0.367040, peak 0.687500, FNV `1278BE90ADBCB27B` ==
  `audio_hash`) and asserts a `+1 LSB` `pullPcm` sabotage fails.

### Added

- Whole-program optimizer `compiler/src/opt/ssa_ctx.rs` over verified LILA-SSA
  (plus AST mirror): dead-function elimination + unused WebGL/Canvas2D/Audio/
  DOM shim method removal, cross-basic-block constant folding, strict IEEE
  f32 FMA contraction (bit-equality proven; conservative dynamic rules), DCE,
  and shim/Mosaic-kind inventories. Probe `.libyte`: WebGL 1280 -> 715 B,
  Canvas2D 1112 -> 550 B, Audio 1022 -> 595 B; Turbo Rush 225 fns with 910
  folds / 935 dead insts; 77 TS conformance files with 274 folds / 7 FMA;
  `lilac ssa --opt` reports per-pass counts.
- Automatic Mosaic kernel specialization by emitted primitive kinds
  (`lilac render --modern-only`, `LILA_NO_MOSAIC_SPEC=1` disables): Turbo
  kernel Zig 108,853 -> 39,061 B (-64.12%), WGSL 30,266 -> 19,445 B
  (naga-valid), single-kind kernels SDF 18,965 B / mesh 19,474 B / glyph
  17,778 B; `regenerate_turbo_render.sh` and shipped
  `runtime/src/turbo_rush_render.zig` regenerated; 2D-quad-only `dom_2d.zig`
  49,870 -> 49,300 B. Output bit-identical across old/new renderers
  (Turbo RGB/state, 2D/audio 360 frames state/audio/PPMs; ReleaseFast
  2D/audio 0.1773 ms/frame, median 63.82 ms / 360f, spread 10.75). Automatic
  pruning also removes the unused `MqMeshlet` helper from 8 meshless
  `render_gate` fixtures (-28 lines each).
- New gate `scripts/test_ssa_ctx_opt.sh` with exact-size, fold/FMA, speedup
  (median of 5 with spread; ReleaseFast transpiled bench 1431.18 ms after vs
  1970.18 ms before = 1.3766x / 37.66%), anti-vacuous disabled-pass copies
  and corrupted-folded-constant sabotage legs, plus standing four-runtime
  300-frame seeds 7/8 + rollback and TS conformance gates.
- Rebuilt tracked `runtime/runner` (12,742,960 B) and `runtime/wasm.wasm` /
  `web/lila.wasm` (974,015 B, sha256 `6857880a...e46e`).

- WASM `simd128`: enabled `-mcpu=generic+simd128` in `scripts/build_engine.sh`,
  `scripts/test_wasm_fresh.sh` (approved edit) and the other wasm build/probe
  scripts; rebuilt tracked `runtime/wasm.wasm` and `web/lila.wasm` (974447 B,
  sha256 `6c562424...124f2e`). `test_wasm_diff.sh` ALL GREEN (630 samples
  zero diffs + movie arm), `test_turbo_rush_full.sh` PASS 40 FAIL 0 with
  unchanged seed 7/8 hashes, Merkle roots, rollback and RG10 0-diff. Web frame
  time (60 frames, 512x384, median of 5 idle runs with spread): before
  **14.4240 ms/frame** (13.4980..17.8781, spread 4.3801), after
  **13.9949 ms/frame** (12.5941..15.7967, spread 3.2026), rows/fnv/state
  identical (`rows=863 fnv=A50D85A135CDE603 state=F6165DBF096B0082`).

- LILA-SSA Slice 1 full Turbo Rush hardening: new gate
  `scripts/test_turbo_rush_full.sh` (PASS 40 FAIL 0) runs the exact unmodified
  175236-byte `turbo_rush_source.html` (sha256 `b331a246...b396`) through
  JS frontend -> verified LILA-SSA -> lilac -> 4-tier 300-frame chains (seeds
  7 and 8 identical across Zig VM/WASM/C AOT/LLVM AOT), 4 KiB Merkle roots,
  rollback parity, frame-150 regions, visual sanity, RG10 0-diff, sabotage
  legs, Slice 1 subsystem checks (start menu, 6 swatches/paints, default and
  custom CSV quiz state machine, CSV/TSV parser, traffic car/truck, coins,
  ramps, magnet pickup timer, Wrecked summary), timing median of 5 with spread
  (runner 1207.56 ms, WASM node 3733.65 ms) and memory KB (`mem_kb=8192.0`,
  `heap_kb=785.3`). General additions: CSS flex/grid/scroll layout,
  `:nth-child` selectors, `clamp()/min()/max()` folding, regex engine,
  `JSON.parse/stringify`, recursive dynamic DOM query/class collection,
  UTF-8/code-point pixel wrapping, computed-property cache, and deterministic
  `--js-events` / `--js-dom-dump` / `--js-dom-dump-samples` debug hooks in
  `runner.zig`/`dom_js.zig`. Legacy `scripts/test_turbo_rush_mosaic.sh` stays
  green.
- LILA-SSA Slice 6: general browser-JS pipeline and `liblila_dom`
  DOM/WebGL/JS runtime — `scripts/js_front.mjs` (Acorn parser, general
  HTML/JS -> `.lila`, no game-specific names/heuristics), `runtime/src/dom_js.zig`
  (DOM/CSS/Canvas2D/WebAudio/WebGL/events/rAF helper behind DOM_OP selector 65,
  documented in `docs/SLICE6_JS_ABI.md`), `runtime/src/dom_gl.zig` (software
  WebGL/GLSL node renderer), compiler checker/scope/retype/codegen/LILA-SSA
  and GLSL subset extensions, general `engine.init` dom resets, 1 MiB blob
  staging in WASM/C hosts, and the incremental-Merkle dirty-page fix for pages
  that become active after a dynamic heap growth. Runner `--hashes-out`,
  `--js-ppm`, `--js-ppm-frame`, `--js-ppm-samples`; `wasm_diff.mjs`
  `LILA_WASM`/`--hashes-out`/full dump; `lila_aot_diff.c` aligned ABI hashes
  and movie input; RG10 probe/WGSL evaluator support for the game FS
  varyings/uniforms. Gate `scripts/test_turbo_rush_mosaic.sh` PASS 31 FAIL 0
  on the exact unmodified 175236-byte `turbo_rush_source.html` (sha256
  `b331a246c15f4bc316c4de04b0b63d3eb7fca8d5605aa6e6761b804be659b396`):
  300-frame seeds 7 and 8 all 300 chain lines identical across Zig VM, WASM,
  C AOT, LLVM AOT (seed 7 final `0xFED85A2040BD17E9`, seed 8
  `0x77528E726D34AF20`), AOT two-pass interp == AOT, 4 KiB Merkle roots
  `0xB41727FC628492B1`/`0xEB2F3C5B558995AF` tree==full over 1930 windows,
  rollback step60 `0xE524C3BBC8900FC9` / step61 `0x14132AEF408B3270` on
  WASM and native C ABI, 21/21 frame-150 512x384 pixel-region checks (actual
  source sky `#9ED9F5`; spec `#72B6E8` count 0 documented), 11 sampled frames
  0 blank/white with 72..82 clusters, game FS RG10 0-diff first
  `0xC94341DB`, WGSL literal and source-colour/sha sabotage legs landed,
  timing median of 5 runner 1183.77 ms / WASM node 3506.94 ms with spread.
  Legacy S3 gate preserved as `scripts/test_turbo_rush_mosaic_s3.sh`
  (HUD font decoder reads shared `font5x7.zig`); `test_lila_ssa_abi.sh`
  E_SSA_STACK negative case uses register 70000 under the raised 65536 bound.
- LILA-SSA Slice 5 (Sanad part 3): `liblila_dom` deterministic Canvas 2D,
  WebAudio and Input shims — new `runtime/shims/liblila_dom_2d_audio.ts`
  (`liblila_dom_canvas`/`liblila_dom_audio`/`liblila_dom_input`) and
  `runtime/src/dom_2d.zig`: Canvas2D fillRect/strokeRect/fillText/arc/
  roundRect/linear+radial gradients/colors+alpha/save-restore transforms with
  2D quads -> meshlet.Row10 OutArena stream -> display_epilogue present to
  64x48 `__dom_state` FB; shared `font5x7.zig` 95-glyph font (engine glyph5x7
  delegates); WebAudio gain/oscillator/buffer-source/destination graph with
  integer synthesis (core.SIN_LUT Q15, wrapping u32 phases, 735 samples/tick,
  start/stop timing, FNV-1a 64 audio hash) on the audio v2 synth contract;
  deterministic input beginFrame key/pressed/touch phase + requestAnimationFrame
  /nowMs; hidden `__dom_aux[11264]` array; DOM_OP selectors 26..64 (no new
  opcode/ABI) wired through frontend/checker/scope/retype/codegen/LILA-SSA;
  runner `domaux:` probe; env movie/aux dump in `lila_aot_diff.c`;
  `scripts/wasm_dom_aux.mjs`; gate cart `ts_dom_2d_audio_shim.ts`; new gate
  `scripts/test_shim_2d_audio.sh` (PASS 28 FAIL 0; 360-frame 4-tier hash
  `BE3F076B310B0511`, Merkle root `7EFB079B9BB5832C` windows 458, audio hash
  `1278BE90ADBCB27B` across tiers, rollback `CC31AC41425E5158`/step61
  `F54BC9394A842D0C`, visual 360/360 clusters 21..22 glyph_bad=0, RG10
  0-diff `D7857CE8`, sabotage text/audio/input landed and failed checks,
  timing median runner 97.90 ms / node 225.98 ms). Preexisting
  `display_epilogue.pixel` `/255` bug recorded in WORKLOG.md for Slice 7
  audit (not fixed in Slice 5).
- LILA-SSA Slice 4 (Sanad part 3): `liblila_dom` deterministic WebGL ->
  Mosaic shim + GLSL subset compiler — `compiler/src/opt/glsl.rs` compiles a
  GLSL subset to f32 Mosaic nodes and naga-validated WGSL with named
  `E_GLSL_*` errors (`lilac glsl`); new `DOM_OP` bridge opcode 0xFE07 in
  `spec/render_spec.toml`; frontend/SSA wiring for `dom_*` calls and hidden
  `__dom_state`/`__dom_prog` arrays; `runtime/src/dom_webgl.zig` implements
  buffers/shaders/programs/attribs/uniforms/drawElements/drawArrays,
  viewport/clear, depth+cull, 10-byte meshlets in OutArena, Unit Rotor vertex
  path, SAT soft shadows, bloom+ACES epilogue, 64x48 frames; runner PPM
  capture; typed `liblila_dom_webgl.ts` shim and `ts_dom_webgl_shim.ts` cart;
  WGSL vs Zig `@Vector(8,f32)` RG10 parity gate `scripts/test_shim_webgl.sh`
  (PASS 26 FAIL 0; 360-frame 3-tier hash `F1855753891FFF79`, Merkle root
  `1CB0E584CE4D41C5` over 458 windows, rollback `4EA44BFFA084D7B2`, visual
  360 frames with >=16 clusters, 0 blank/white, RG10 0-diff and sabotage legs).
- LILA-SSA Slice 3 (Sanad part 3): general TS/JS lowering —
  `compiler/src/front/ts_general.rs` mechanically lowers classes/inheritance/
  virtual dispatch, closures with upvalues, `Float32Array`/`Uint16Array`/
  `Uint8Array` (bounds-checked), `switch` fallthrough/default, `for-of`,
  `for-in`, `do-while`, labeled break/continue, early returns and arrays/
  pools into bounded LILA and verified LILA-SSA; unsupported constructs fail
  loudly. `codegen::gen_ssa` now consumes the verified `Module` directly
  (local-slot register allocation, phi copy optimization, flat CFG dispatch,
  helper pruning); legacy carts keep byte-identical old codegen. 76
  conformance TS cases + 250 deterministic differential fuzz programs + a
  360-frame 3-tier cart (`hash 34DDCD4E950CF633`, Merkle root
  `DF1E240444FD9EA5`, 458 windows, rollback `EDD07D2805616F70`), 5/5
  sabotage legs and timing median of 5 with spread in new gate
  `scripts/test_ts_completeness.sh` (PASS).
- LILA-SSA Slice 2 (Sanad part 3): `liblila_sim` deterministic bridge —
  `runtime/shims/liblila_sim.ts`, `runtime/src/sim_shim.zig`, and six
  generated extended opcodes (0xFE01..0xFE06, tier "bridge") for SplitMix64
  RNG, fixed 60 Hz clock, zero-libm FMA math, SpatialGrid queries, A*,
  3D rigid-body/car physics and move_and_slide. Host `Math.random`,
  `Date.now`, `performance.now`, `Math.sin/cos/atan2/exp/pow` route to the
  bridge; physics snapshot trailer extends LSA1 images only when active.
  LILA-SSA lowering covers arrays, special spawn fields, spatial/A* and
  phys statements/builtins via `Native` instructions. Gate
  `scripts/test_shim_sim.sh` PASS 19 FAIL 0: 360-frame Zig VM / C AOT /
  LLVM AOT / WASM end hash `0x49DD8909759AC503`, Merkle root
  `FB1060E22F2F0682` (458 windows), WASM+native rollback parity
  `0x8889FA159887C0E4` (physics trailer 1,344 B), sabotage legs landed,
  timing median of 5 with spread.
- LILA-SSA Slice 1 (Sanad part 3): `compiler/src/lila_ssa.rs` — canonical
  versioned binary (`LSSA` v1) + JSON (`"format":"LILA-SSA"`) typed SSA
  interchange IR (typed registers, `f32`/`q32_32`, `f32_fma` ->
  OP_FMA_F32, `canon_f32` store discipline, generational `u32` handles),
  mechanical `.lila`/`.ts` lowering, and `lila_ssa::verify()` static
  verifier with named `E_SSA_*` diagnostics (dominance, types, Phi
  completeness, canonF32 stores, bounded arena/stack/handles). New CLI
  verb `lilac ssa` (`--format bin|json`, `--out`, `--verify`).
- Slice 1 SimArena ABI: bounded generational `u32` handle table in
  `runtime/src/sim_arena.zig` (16-bit index / 16-bit generation, 4096
  slots, 64 KiB max allocation, zeroing free, fixed-size O(1)
  snapshot/restore) with 10,000-cycle + rollback parity tests in
  `runtime/src/test_sim_dynamic.zig`.
- Gate `scripts/test_lila_ssa_abi.sh`: identical `.lila`/`.ts` SSA +
  `.libyte` + AOT C/header/LLVM hashes, 16 named `E_SSA_*` rejections,
  10,000-cycle handle alloc/free + rollback parity, 360-frame 3-tier
  (Zig VM / C+LLVM AOT / WASM) state-hash + 4 KiB Merkle root parity,
  WASM cart rollback parity and anti-vacuous sabotage legs (PASS 30
  FAIL 0).

### Changed

- Performance (part 2 wrap-up): final run report added at
  `docs/PERF_RUN_2026-12-17.md` with every slice measurement, rejected
  experiments, output proof and final gate results. Final wasm 12.994 ms
  (113.644 -> 12.994, cut 100.650 ms, 8.75x); final native single
  21.4659 ms and multi 7.0189 ms. Final code head `da1d739`; all gates
  green including wasm_fresh.
- Performance (part 2 slice 31): wasm box-fast rows with the eye outside
  the vertical Z face (above or below, clearance > 0.6), inside one side
  slab and outside the other use a top/side fast trace: one division for
  the vertical face entry, a second division only for the side entry when
  needed, same strict math and FAR/limit checks, and full-trace fallback
  in a 0.001 boundary band. Covers the 4 remaining box-fast rows (all
  non-top box-fast calls). Final built wasm measured 13.096 -> 12.994 ms
  in separate processes over 41 pairs (pair-delta -0.080, 29/41 faster).
  Deferring the side-direction check was worse and rejected. Native path
  unchanged; recheck noisy/neutral. FNV and rows unchanged; state hashes,
  all gates and PPM proofs green.
- Performance (part 2 slice 30): wasm box-fast rows whose eye is above
  one face with the eye inside the other two slabs use a one-division
  top-face trace (same strict top-entry math, FAR/limit checks, and
  full-trace fallback in a 0.001 boundary band). Covers about 74% of
  box-fast row calls. Final built wasm measured 13.299 -> 13.047 ms in
  separate processes over 41 pairs (pair-delta -0.257, 29/41 faster).
  Hull padding, span caching, far-plane hull clipping and dead cone
  removal were neutral or worse and rejected. Native path unchanged;
  recheck neutral. FNV and rows unchanged; state hashes, all gates and
  PPM proofs green.
- Performance (part 2 slice 29): wasm box rows build the convex hull of
  their projected clipped box points; group bucket construction narrows
  each box row's x span per pixel row from the hull before adding it to
  bucket lists, so groups the projected box cannot reach never test the
  row. Final built wasm measured 14.348 -> 13.781 ms in separate
  processes over 41 pairs (pair-delta -0.572, 37/41 faster). Per-row
  lane-range trim and a per-group hull test were rejected. Native quiet
  recheck was neutral on single and multi. FNV and rows unchanged; state
  hashes, all gates and PPM proofs green.
- Performance (part 2 slice 28): early return 1.0 in `shadowVisS3` when
  all eight soft-shadow taps lie beyond one side of the map, group-local
  hit/texture/sabotage counters flushed once per 8-pixel group, and a
  single-advance ground blob node walk without duplicate next stores.
  Final built wasm measured 14.455 -> 14.216 ms in separate processes
  over 41 pairs (pair-delta -0.246, 36/41 faster). Native quiet recheck
  was neutral on single and faster on multi (pair-delta -0.241, 9/13).
  FNV and rows unchanged; state hashes, all gates and PPM proofs green.
- Performance (part 2 slice 27): fast mip-7 (1x1) texture shortcut in
  the bilinear repeat sampler, const sun direction table, `shadeHit`
  shadow flag argument, zero-global blob grid fast path, and tighter
  conservative blob ellipse/footprint margin (1.0001, still safe
  against f32 rounding). Final built wasm measured 14.443 -> 14.269 ms
  in separate processes over 41 pairs (pair-delta -0.228, 30/41
  faster); native quiet recheck also faster (single pair-delta -0.335,
  multi -0.785, 11/13 each). Per-channel and two-entry tone cache
  variants stayed neutral and were dropped. FNV and rows unchanged;
  state hashes, all gates and PPM proofs green.
- Performance (part 2 slice 26): per-frame shadow row cache shared by
  the shadow map, parallel prep and native shadow pool job; removed
  duplicate row-radius/light-space work and the redundant shadow
  kernel sqrt; hoisted build-loop clamps and terms; cached setup basis
  and bloom casts; wasm-only near-to-far row order (distance-squared
  shell sort) with exact row-id tie checks in both winner loops. Final
  built wasm measured 15.287 -> 14.782 ms in separate processes over 41
  pairs (pair-delta -0.678, 41/41 faster). FNV and rows unchanged;
  state hashes, all gates and PPM proofs green.
- Performance (part 2 slice 25): wasm box slab trace now assigns the
  first axis bounds directly, exits early when `lo` reaches the current
  lane winner, and uses ordered compare branches instead of strict
  `@max`/`@min`; wasm shade/tone clamps use `wmax`/`wmin` ordered
  compares while native keeps `@max`/`@min`. Final built wasm measured
  24.281 -> 15.653 ms in separate processes over 41 pairs (pair-delta
  -8.380, 41/41 faster); 21 pairs 23.500 -> 15.342 ms (pair-delta
  -8.164, 21/21 faster). FNV and rows unchanged; state hashes, all gates
  and PPM proofs green.
- Performance (part 2 slice 24): interval tone reuse on wasm with
  precomputed exact tone byte bounds (replaces the slice 23 exact-bit
  table), precomputed soft shadow diagonal and removed redundant ready
  check, fixed sun direction and comptime albedo table, and simplified
  the wasm box lane winner update. Final built wasm measured
  24.385 -> 24.063 ms in separate processes over 41 pairs (pair-delta
  -0.294, 29/41 faster) and 24.262 -> 23.881 ms in a second 41-pair run
  (pair-delta -0.384, 32/41 faster); in-process pair-delta -0.489
  (62/101). Same FNV and rows; state hashes pass; all gates and proofs
  green.
- Performance (part 2 slice 23): 256-entry exact-bit tone cache on
  wasm, removal of the always-false dead-row check in the group loop,
  and a precomputed box-fast row flag. Final built wasm measured
  26.245 -> 24.520 ms in separate processes over 41 pairs (pair-delta
  -1.780, 41/41 faster; 21 pairs -2.009, 20/21). Same FNV and rows;
  state hashes pass; all gates and proofs green.
- Performance (part 2 slice 22): scanline sky tone cache on wasm,
  fused scalar tone byte, and a shorter box trace scalar tail. Final
  built wasm measured 26.660 -> 25.664 ms in separate processes over
  41 pairs (pair-delta -0.982, 37/41 faster; 21 pairs -0.885, 19/21).
  Same FNV and rows; state hashes pass; all gates and proofs green.
- Performance (part 2 slice 21): lane shading and soft shadow cuts.
  Lazy albedo, unique tap-coordinate conversions in the wasm soft shadow
  query, unrolled fast texture blend, and exact power-of-two visibility
  scaling. Final built wasm measured 27.635 -> 27.102 ms in separate
  processes over 41 pairs (pair-delta -0.402, 27/41; 21-pair run -0.934,
  14/21); same FNV and rows; state hashes pass; all gates and proofs
  green.
- Performance (part 2 slice 20): sign-branch slab test in the wasm box
  trace. Final built wasm measured 31.670 -> 25.834 ms in-process
  (pair-delta -6.025, 200/201) and 32.917 -> 26.092 ms in separate
  processes over 41 pairs (pair-delta -6.095, 40/41; 21-pair run -5.765,
  21/21); same FNV and rows; state hashes pass; all gates and proofs
  green.
- Performance (part 2 slice 19): drop the `bid` lane array (use the hit
  distance as the sentinel) and skip the redundant row-cull bounds test
  on wasm. Final built wasm measured 34.911 -> 34.137 ms in-process
  (pair-delta -0.695, 132/201) and 33.299 -> 32.901 ms in separate
  processes over 41 pairs (pair-delta -0.081, 22/41; 21-pair run -1.135,
  15/21); same FNV and rows; all gates and proofs green.
- Performance (part 2 slice 18): reorder the wasm box slab trace axes to
  x, z, y and return early between axes when the interval is empty or out
  of range. Web wasm `lila_turbo_frame` measured 38.147 -> 34.023 ms
  in-process (pair-delta -3.845, 193/201) and 36.744 -> 32.473 ms in
  separate processes (pair-delta -3.730, 20/21, same FNV and rows);
  native code path unchanged, single/multi totals within noisy spread;
  all gates and proofs green.
- Performance (part 2 slice 17): remove the per-lane cone test pass from
  the wasm box fast lane loop; every lane runs the slab trace directly.
  Web wasm `lila_turbo_frame` measured 41.300 -> 40.449 ms in-process
  (pair-delta -0.664, 144/201) and 37.673 -> 37.232 ms in separate
  processes (pair-delta -0.511, 13/21, same FNV and rows); native code
  path unchanged, single/multi totals within noisy spread; all gates and
  proofs green.
- Performance (part 2 slice 16): skip the fog divide, clamp and lerp for
  wasm hits with `bt <= 130`, where the fog factor is exactly zero. Web
  wasm `lila_turbo_frame` measured 44.728 -> 42.887 ms in-process
  (pair-delta -0.688, 120/201) and 36.768 -> 35.941 ms in separate
  processes (pair-delta -0.782, 16/21, same FNV and rows); native code
  unchanged, single/multi total within noisy spread; all gates and proofs
  green.
- Performance (part 2 slice 15): skip the blob shadow union-box bounds
  test when the frame has no global blob bodies; the cell grid bounds
  check alone is exact. Web wasm `lila_turbo_frame` measured 40.618 ->
  38.567 ms (pair-delta -1.588, 154/201 in-process pairs, same FNV and
  rows); separate-process p10 38.161 -> 37.694 ms; native single/multi
  total stayed within spread; all gates and proofs green.
- Performance (part 2 slice 14): pack blob shadow cell entries into one
  `BlobBody` struct array and pack the body row plus next link into one
  `u32`, so each node step reads one entry block and one link word. Web
  wasm `lila_turbo_frame` measured 41.282 -> 39.130 ms (pair-delta -1.329,
  153/201 in-process pairs, same FNV and rows); native single total
  -0.225 ms, multi total -0.168 ms; all gates and proofs green.
- Performance (part 2 slice 13): reuse the computed wasm shadow tap
  coordinates in the slow border loop and unroll its eight taps; remove
  the wasm `any_box` pre-scan before the box kernel shadow query. Web wasm
  `lila_turbo_frame` measured 37.640 -> 37.409 ms (pair-delta -1.160,
  14/21 process pairs, same FNV and rows); all gates and proofs green.
- Performance (part 2 slice 12): remove the wasm box winner `bc`/`bk`
  stores and read the row in the shade loop, precompute glyph screen rects,
  compute shadow fast tap offsets from `rt`/`rtd`, precompute the sun
  direction cache, and hoist the S3/shadow flags. Web wasm
  `lila_turbo_frame` dropped from 39.978 to 39.029 ms (-0.95 ms, 22/25
  pairs, same FNV and rows); native paired once: single total -0.455 ms,
  multi total -0.617 ms; all gates and proofs green.
- Performance (part 2 slice 11): bucket glyph rows by their exact cell
  rect, add the `n_always == 0` row pick, scalarise wasm shadow taps,
  simplify the scalar box trace test, and drop redundant tone clamps.
  Web wasm `lila_turbo_frame` dropped from 43.303 to 40.754 ms (-2.55 ms,
  22/25 pairs, same FNV and rows); all gates and proofs green.
- Performance (part 2 slice 10): scalarise the wasm kernel shadow
  precompute and fuse fog, ACES and transfer writes into the main lane
  loop and empty-sky bloom loop. Web wasm `lila_turbo_frame` dropped from
  42.259 to 40.979 ms (-1.28 ms, 12/13 pairs, same FNV and rows); native
  inline gain not confirmed on the noisy machine; all gates and proofs
  green.
- Performance (part 2 slice 9): add a wasm-only scalar identity-box fast
  path with dead-lane cone culling, and inline the hot sun/alb/ACES/transfer
  helpers. Web wasm `lila_turbo_frame` dropped from 46.085 to 41.583 ms
  (-4.50 ms, 7/7 pairs, same FNV and rows); native single shade improved
  modestly (-0.24 ms pair delta, 6/9 runs); all gates and proofs green.
- Performance (part 2 slice 8): add a wasm-only scalar ACES tone and
  transfer path (native keeps the vector path). Web wasm `lila_turbo_frame`
  dropped from 51.422 to 47.942 ms (-3.48 ms, 5/5 pairs, same FNV and rows);
  native single-thread unchanged within spread; all gates and sabotage PPM
  proofs green.
- Performance (part 2 slice 7): make the texture atlas one contiguous
  block on wasm and always use the raw-pointer fast RGB sampler. Web wasm
  `lila_turbo_frame` dropped from 113.644 to 49.174 ms (-64.47 ms, 5/5
  pairs, same FNV and rows); native timing unchanged, all gates green.
- Performance (part 2 slice 6): empty-bucket groups skip ray setup, array
  init and the kernel, and shade sky plus bloom directly with a one-vector
  tone map when no bloom reaches the group; guarded the batched kernel
  shadow query with any_box. Quiet paired medians 8.1368 -> 6.5085 ms
  multi (-1.63 ms) and 24.8167 -> 20.9649 ms single (-3.85 ms); slice 5's
  vector texture blend loser was dropped in 7c4573f. All state, pixel and
  sabotage pins unchanged.
- Performance (part 2 slice 5): exact texture raw-word vector blend, fast
  RGB leaf and exponent-only LOD; vector precomputed soft-shadow and batch
  kernel-shadow queries; packed blob cell stamp with per-entry arrays;
  sky-only group fast path; shadow worker overlap with fixed setup. Final
  paired medians 8.5045 -> 7.8420 ms multi (move 0.66 ms, below slice 4's
  0.836 ms quiet spread, so marginal) and 25.3931 -> 25.4038 ms single;
  all state, pixel and sabotage pins unchanged.
- Performance (part 2 slice 4): 4-lane vector ACES/transfer and fog,
  shadow soft-tap skip at zero visibility, shift-only texture repeat
  sampling, linked-list blob grid with ellipse/cell reject, cached identity
  box row normals, and a persistent futex worker pool for render and
  parallel shadow-map bands. Paired same-load median 14.44 -> 10.89 ms/frame
  (-24.6%); single-thread 29.80 -> 27.88 ms (-6.4%); all state, pixel, audio
  and sabotage pins unchanged.
- Performance (part 2 slice 3): identity-rotor box kernel fast path,
  inlined soft-shadow taps, vectorized lane setup/tone map, fast texture
  repeat sampling/LOD, tighter blob grid and cached group buckets. Paired
  same-load median 13.92 -> 10.79 ms/frame (-22.5%); single-thread 39.40 ->
  27.97 ms (-29.0%); all state, pixel, audio and sabotage pins unchanged.
- Performance (part 2 slice 2): turbo_rush box rows now use exact
  near-plane-clipped box screen bounds instead of falling into the
  always-test list. Box kernel calls drop 7.3x and the 5-run median falls
  from 20.22 to 12.37 ms/frame; state, pixel and audio pins are unchanged.
- Performance (part 2 slice 1): `turbo_rush_s3` renders independent
  scanlines in parallel on native (atomic work queue, capped at available
  CPUs, `--threads 1`/`LILA_NO_THREADS` opt-out; wasm stays sequential).
  Output is bit-identical. Measured 5-run median 59.26 -> 19.91 ms/frame
  (2.98x) with all state, pixel and audio pins unchanged.
- SimArena carve complete: the v93 bump/transient scratch moved from the
  pool tail of `c.mem` to OutArena `.transients`; `code`, `extra`, `stream`,
  `spatial_grid` and `transients` are permanently outside the hashed 2 MB
  image. Carve gate covers all five with sabotage legs. Goldens re-blessed
  with zero hash change; `freeze_goldens.sh --check` verifies the manifest.
- Two-byte opcode escape: wire `0xFE` is `OP_EXT` followed by an 8-bit
  sub-opcode (`0xFE00..0xFEFF`, 256 slots); `SHADOW_CASTERS` moved to
  `0xFE00` via the spec, `0xFF` stays `FUSE0`, hot single-byte ops are
  unchanged. Extended carts are wire v20; old carts stay byte-identical.
- Test & asset harness enforced: `scripts/preflight_harness.sh` checks all
  36 test suites, render gate files, run_diff fixture sources,
  `demo/forge_multirig/multirig.bin` (1184 B pinned sha256) and the golden
  manifest; it runs at the start of `build_engine.sh`, `render_gate.sh`
  and `run_diff.sh`, so missing files fail loudly. `ZIP_CONTENTS.md` now
  documents the required harness and `git archive` export.

## [1.0.0] - 2026-12-15

### Added

- SimArena carve: `CODE`, `EXTRA` and `STREAM` moved to `OutArena`; only
  `SimArena[0..sim_used]` is hashed (`e718134`).
- Capsule rolling damping and wheel spin/steer visuals (`a60dc00`).
- `turbo_rush_s3` cart with textures, soft PCSS shadows, deterministic 3D
  audio and a live glyph HUD (`b7cb038`).
- Runtime test suites restored and extended (`a60dc00`, `b7cb038`).
- Release packaging: MIT licence, `.gitattributes`, this changelog and
  version 1.0.0.

### Known limits

- No `OP_EXT`: all 255 opcode bytes are used (`0x00`..`0xFE`; `0xFF` is
  `FUSE0`).
- Live ALSA playback is untested; this environment has no sound card.
- The car has no joints.
