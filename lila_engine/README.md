# LILA ENGINE v1.0.0 — Source Bundle (Engine + DSL)

The complete engine: the **LILA DSL** and its two implementations.
**No games included** — this is the tool and the machine, not content,
except the opt-in S3 Turbo Rush demo cart and its static browser page in
`web/turbo_rush.html`.

```
LILA source (.lila)          The DSL — one file, declarations + fns
      │
      ▼
compiler/  (Rust)            DSL front/back-end -> .libyte bytecode
      │
      ▼
runtime/   (Zig)             VM + Mosaic graphics (GPU-only) + audio, native + wasm
```

## Quick start (v1.0.0)

Build the compiler and runtime, then run the S3 cart:

```sh
cd compiler && cargo build --release
cd ..
bash scripts/build_engine.sh mem_mb=2
./runtime/runner turbo_rush/turbo_rush_s3.libyte --boot mosaic --seed 7 --frames 300 --no-audio --ppm-dir build/turbo
```

`build/turbo/preview.png` is written by the S3 gate. The gate renders frame
150 and converts the PPM to PNG:

```sh
./scripts/test_turbo_rush_mosaic.sh
```

## Web demo (v1.0.0)

`web/turbo_rush.html` runs `turbo_rush_s3.libyte` on the current v1.0.0
wasm engine. It is a static file set: `turbo_rush.html`, `lila.wasm` and
`turbo_rush_s3.libyte` sit in `web/` with no build step. Start a local server
from `lila_engine/` and open the page:

```sh
python3 -m http.server 8005 --directory web
```

Open `http://127.0.0.1:8005/turbo_rush.html`.

The page boots `web/lila.wasm` with `lila_init`, sets the cart into the same
draw-capture mode as the native runner, and calls `lila_frame` plus
`lila_turbo_frame` each tick. The wasm draws the whole 3D scene and the cart's
live glyph HUD on the 512x384 canvas; page text below the canvas reads the
cart's SRAM values (frame, speed, score, combo, distance, coins).

- **Controls:** A or ← steer left; D or → steer right; W, Space or ↑ boost;
  X or Enter start/restart; P pause.
- **Fixed frame for screenshots:** open
  `http://127.0.0.1:8005/turbo_rush.html?auto=1&seed=7&frame=150` to run the
  native runner's seed-7 autopilot and freeze at frame 150.
- **Preview:** `build/turbo/web_preview.png` (512x384, 23,141 B, sha256
  `1a3358407bd49147d9619b8788fff953435efb5c9349fe4e4ef20a250f7db367`) is a
  headless Chromium screenshot of that frame; its pixels match the native
  frame-150 PPM (`ade6e304...`) exactly (0 differing pixels).
- **Gate:** `./scripts/test_web_turbo.sh` checks the assets, wasm load,
  native pixel and state-hash parity, car red pixels, live HUD ink, geometry
  sanity, determinism and an old `1/h²` sabotage leg.

## Turbo Rush compare page (original vs Lila)

`web/turbo_compare.html` runs the original WebGL game (left) and the REAL
transpiled cart (right: `web/js_cart.html?compare=1&cart=../turbo_rush/turbo_rush_html.libyte`
on `web/lila_domjs.wasm`) side by side with the same seed, the same logical
input (one shared table, `web/turbo_compare_map.json`) and the same frame,
and shows live state hashes, HUD values, pixel-diff numbers, a diff heat map
and an honest `MATCH (exact)` / `DIFF` verdict. `?right=s3` selects the old
hand-written S3 baseline cart. Open it with:

```sh
scripts/serve_turbo_compare.sh
# http://127.0.0.1:8006/web/turbo_compare.html
```

Measured parity in Chromium (seed 7): HUD values (score, speed, hearts,
coins) and frame numbers are equal on both sides at frames 0, 60, 150, after
Restart, after real ArrowRight from frame 20, and after one Step. Pixels are
not identical: about 21.2% identical, max channel delta 229, mean absolute
delta ~19 (WebGL shaders + DOM HUD vs the browser-JS runtime's software
canvas with its HUD drawn in-canvas). The verdict is honestly `DIFF`. A
second panel, GL CALL STREAM, diffs every WebGL call the two sides make per
frame (the compare page's right side loads `web/lila_domjs_trace.wasm`, the
`DOMJS_TRACE` build; the original side is wrapped at `getContext('webgl')`,
original HTML untouched): call counts and the method sequence are equal on
frames 0/60/150, while float payload values still differ (f64-then-round vs
f32 pipeline), so the honest verdict is `CALLS-DIFF` with the first divergent
record. Details, numbers and what is left are in
[docs/TURBO_COMPARE.md](docs/TURBO_COMPARE.md).

## What the engine can do now (v1.0.0, 2026-12-15)

The v1.0.0 release (2026-12-15) includes six opt-in areas and the S1-S4
release slices. Old carts emit no new opcode and behave exactly as before;
state hashes and snapshots are unchanged (90/90 and 9/9).

- **3D physics:** 4096 static colliders, 512 dynamic bodies, box/sphere/
  capsule shapes, exact overlap and ray queries, 15-axis SAT box–box
  manifolds, capsule manifolds, sequential impulse solver and a driveable car
  demo. See [docs/PHYSICS.md](docs/PHYSICS.md) and [docs/PHYS3D.md](docs/PHYS3D.md).
- **Textured meshes:** 512 × 512 RGBA8 atlas with 16 tiles and mips, 5-cell
  mesh rows `[x,y,z,u,v]`, perspective UVs and nearest, bilinear, trilinear
  and per-triangle LOD filters. See [docs/TEXTURES.md](docs/TEXTURES.md) and
  [docs/TEXTURE.md](docs/TEXTURE.md).
- **Dynamic text and HUD:** 64 runtime strings (48 bytes each), a 95-glyph
  ASCII font, kerning, label scale and screen-space labels. See
  [docs/TEXT.md](docs/TEXT.md).
- **Audio mixing:** deterministic integer mixer with 8 samples, 32 voices,
  pan/ramp/loop, spatial attenuation and physics-ray occlusion. See
  [docs/AUDIO.md](docs/AUDIO.md).
- **Soft shadows:** opt-in PCSS soft shadows and all-caster shadows for wide
  boxes, meshes and world labels. Exact optimisation makes soft shadows cost
  the same as hard shadows. See [docs/LIGHTING.md](docs/LIGHTING.md).
- **Run report:** commits, demos, gates, measured numbers and known gaps are
  in [docs/RUN_2026-12-15.md](docs/RUN_2026-12-15.md).

## What each half is

### `docs/` — the DSL definition
| File | Contents |
|---|---|
| `LANGUAGE.md` | The full language reference (v7 base + v11/v12 3D + v53 namespaces): source layout, types, `#atoms`, entities, statements, expressions, arrays, mat4/quat, indexed meshes, namespaces & visibility, Z-buffer profile knob, determinism rules |
| `SPEC.md` | Bytecode/engine spec |

### `compiler/` — the DSL, implemented in Rust (~12.9k lines)
Pipeline: `lexer -> parser -> checker -> codegen -> huffman -> .libyte`

```
src/lexer.rs      219   tokens: #atoms, Q24.8 decimals, 0xRRGGBBAA
src/parser.rs   1,529   full grammar incl. arrays, mat4/quat stmts, dotted refs
src/checker.rs  1,990   type rules, compile-time BOUNDS PROOFS, budgets, placement
src/ast.rs        402   AST
src/codegen.rs  1,200   stack-VM codegen, emitted entity integration, locals proof
src/libyte.rs     508   .libyte v3 container (code + sprites + music + sfx + text)
src/huffman.rs    169   canonical Huffman opcode stream (8-bit limited)
src/synth.rs      528   tracker music + SFX baking
src/disasm.rs     476   100+ opcode validator/dumper
src/main.rs       894   CLI: build / disasm / watch / wavfit / shader
src/opt/        ~4,300  optimizer stack:
                          soa.rs      hot/cold SoA split (16B register window)
                          ranges.rs   interval arithmetic -> value-width proofs
                          arena.rs    static arena synthesis + array traffic analysis
                          fsm.rs      AI state machines -> flat transfer tables
                          audio.rs    WAV -> FM parameters (39.7KB -> 9B)
                          physics.rs  integration patterns
                          sdf.rs      CSG tree simplification
                          select.rs   branch elimination (if -> select)
                          wgsl.rs     WGSL shader emission + naga validation
```

### `runtime/` — the engine, implemented in Zig (~7k lines)
One flat memory buffer (profile-sized at comptime), snapshot/rewind-safe,
bit-identical output native and wasm.

```
src/vm.zig          900   stack VM — pre-decoded dispatch (v23.9) +
                        v69 superoperator fusion: the 16 measured hot
                        opcode PAIRS execute as one decoded op (the arms
                        are the same shared inline fns dispatch() calls)
src/ffast.zig      460   THE float surface (v69): hardware IEEE on the
                        deployment set (x86-64/aarch64/wasm — a non-IEEE
                        target fails the build, a PORT not a knob); the
                        RNE boundary conversions live here; the softfloat
                        oracle differential still proves it (test_ffast)
src/softfloat.zig  1285  v69: TEST-ONLY ORACLE — pure-integer IEEE 754
                        reference outside every shipped import graph (the
                        mosaic.zig pattern); the differential proof's anchor
src/loader.zig      795   .libyte decode, Huffman tables, capacity checks;
                        arms the pre-decoded+FUSED cache on success
src/core.zig        970   flat memory map + v23.9 instruction cache +
                        v69 fusion table/peephole (code_dec/decodeCode,
                        comptime layout pin); v69: zero-init doctrine —
                        sentinel planes reset at LOAD, never in the image
src/runner.zig      792   native host: --frames --watch --sram --snapshot
                        --decode-unfused (v69 A/B flag)
src/test_predecode.zig 276 v23.9 fidelity + fast-vs-legacy differentials
                        (now fused-by-construction) + v69: fusion shape,
                        fused==unfused, debugger interior-breakpoint
                        exactness + gate discipline
src/render.zig      290   MOSAIC 2D: the vertex-stream producer (camera/shake
                        baked screen-space, starfield, vector font)
src/render3d.zig    512   MOSAIC 3D: model->view->project->cull->clip->depth->emit
src/drawlist.zig   1054   MOSAIC GPU feed: 20B instanced sprite records,
                        counting-sort batches, the wgpu/GL host contract
src/mosaic.zig       2630  v72 MOSAIC analytic — the closed-form analytic pass
                        of the Mosaic layer (born QUILL v70, renamed v72):
                        quadric solids + slab boxes + conic discs + v72
                        CAPSULES (the convex-union law) + kernel glow,
                        ray-solved in O(1)/prim (no march, no frontier,
                        no iteration) + the 8-lane pixel-batched SIMD
                        path, byte-identical to scalar (G7); front-to-back
                        draw-order bins (the early-Z idea) + per-kind
                        conservative bounds (projected-corner hull for
                        boxes); the WGSL tracer's test oracle (zero
                        runtime cost: imported by the gate suite only)
src/test_mosaic_analytic.zig 1878 v72 MOSAIC analytic gate: differential
                        vs an independent oracle (t/id/glow, fine-scan
                        arbitration, capsule via distance-to-segment) +
                        exact pins + determinism + the bins batteries
                        (sphere/hull/capsule) + normals-FD + the G7 SIMD
                        byte-identity + G11 draw-order byte-invisibility
src/test_loader.zig 200   loader robustness: truncation sweep + 2000-round
                        mutation fuzz + hotSwap rollback proof
src/entity.zig      264   u32 handles (20-bit slot + 12-bit gen), bitmap freelist
src/audio.zig       551   integer mixer, IMA-ADPCM ring, tracker/FM playback
src/engine.zig      446   frame orchestration
src/engine_config.zig 44  comptime profile constants (regenerated by build script)
src/timetravel.zig  127   snapshot / rewind
src/wasm.zig        157   same engine -> wasm32-freestanding module
src/test_*.zig     ~700   golden tests (quat identity, projection, z-knob, VM)
```

### `scripts/` — build system
| File | Role |
|---|---|
| `build_engine.sh` | Profile knob -> regenerates `engine_config.zig` -> builds runner + wasm. Profiles: default/big/huge; knobs: `mem_mb max_ent max_verts max_instr ... zbuffer3d=0/1` |
| `build_game.sh` | v23.10 whole-game AOT: cart -> `lilac aot` -> `cc -O2` -> ONE statically-linked native game binary (runner + compiled Tier-0 fns), with a built-in differential that must pass before the build ships. `--bench` A/B-times --aot vs interpreter; `--backend llvm` uses the IR backend |
| `run_diff.sh` | AOT-vs-interpreter differential gate: per-cart C + LLVM builds, frame-for-frame state-hash bit-identity at 600 frames (run after ANY compiler/bridge/runtime change) |
| `wasm_compiler_test.mjs` | v23.12: the browser compiler is the native compiler — compiles 15 corpus carts in `web/lilac.wasm` and byte-compares against the CLI; v23.13 also proves the `debug` report section matches `lilac debug-json` exactly |
| `editor_flow_test.mjs` | v23.12: the editor's exact flow headless — wasm-compile samples, run 120 frames each, same-schema hot-swap preserves pools, cross-schema cold-resets, snapshot round-trip; v23.14 adds a scripted VOIDRUNNER end-to-end session (waves, death, initials, SRAM, replay hash) |
| `sync_game_sample.py` | v23.14: mirrors demo/voidrunner.lila into the editor's sample list (editor_flow_test fails on drift) |
| `bench_mosaic_analytic.zig` | v72 MOSAIC analytic measurement harness — perf ledger (hero/corridor/dense, order/bound/scalar/unbinned A/B), memory ledger, and the PPM eyeball probes (docs/MOSAIC.md) |
| `mkhtml.py` | Bundles `lila.wasm` + a `.libyte` into one self-contained HTML page |
| `ab_fusion.sh` | v69 interpreter A/B: fused vs `--decode-unfused` decode, median wall time over the corpus (the perf-bisect harness) |
| `baseline_artifacts.sh` | v69 byte-identity harness: records the 23-cart movie corpus with a runner binary (the before/after SHA256 proof used by every reform gate) |

## Build

Compiler (Rust):
```sh
cd compiler && cargo build --release
# -> target/release/lilac
# ./lilac build game.lila -o out.libyte ; ./lilac disasm out.libyte
```

Runtime (Zig 0.16):
```sh
ZIG=/path/to/zig scripts/build_engine.sh            # default profile
ZIG=/path/to/zig scripts/build_engine.sh zbuffer3d=1 # Z-buffer profile
# -> runtime/runner (native) + web/lila.wasm
zig test runtime/src/test_v12.zig                    # engine test suites
```

Whole-game native build (v23.10):
```sh
scripts/build_game.sh demo/demo19.lila --bench
# -> build/demo19/demo19 (single binary: runner + compiled Tier-0 fns)
# run:   build/demo19/demo19 build/demo19/game.libyte --aot
# ships only if its own differential (movie A/B + replay + hash guard) passes
```

Browser editor (v23.12, polished v23.13 — syntax highlighting, autocomplete, F1 reference, watch/entities/pools/sprites inspector, find, share links):
```sh
cd compiler && cargo build --release --target wasm32-unknown-unknown --lib
cp target/wasm32-unknown-unknown/release/lilac.wasm ../web/lilac.wasm
cd ../web && python3 -m http.server      # open http://localhost:8000/editor.html
node ../scripts/wasm_compiler_test.mjs   # byte-identity + debug-json gate vs the CLI
node ../scripts/editor_flow_test.mjs     # headless editor-flow gate
```

Requires: Rust (edition 2021), Zig 0.16.x. No other dependencies — the whole
engine builds with the two toolchains alone.

## Invariants the codebase maintains

- **Integers only**: all spatial math Q24.8 fixed-point; trig = 4096-entry LUT;
  no floats in game state -> bit-exact determinism across platforms.
- **Determinism contract**: same input script -> identical frame stream and
  audio samples on native and wasm; optimizer on/off changes speed, never bits.
- **One flat buffer**: engine state is a comptime-laid-out flat map — hosts poke
  raw offsets; snapshot/rewind is a memcpy.
- **Mosaic, GPU-only (v66)**: the graphics layer is named **Mosaic** — the
  engine PRODUCES the draw data (14B vertex stream + 20B draw-list
  instances), and GPU hosts (WebGL, wgpu, Unity, Unreal) RENDER it. The
  CPU rasterizer is retired: the minimum target is integrated graphics.
- **Contracts**: legacy .libyte files load byte-identically across all engine
  versions (version-gated opcodes).


## v14 quality pass (robustness + visual fidelity)

The engine keeps its performance profile and determinism guarantees; what
changed is how it fails and how it looks:

**Never a panic.** The loader treats every .libyte as hostile: truncation
detection on every section (ERR_TRUNCATED, finally), validated typed-field
geometry, music/anim/sfx count limits, fn-table range checks, huffman
length neutralization, and a transactional load that zeroes the engine
counts on failure. The VM wraps jump arithmetic, guards stack underflows,
and soft-lands every masked operand. hotSwap rolls back the full engine
schema when a swap fails — watch mode never runs on corrupted state.
`scripts/build_engine.sh --test` runs the whole suite, including a
2000-round mutation fuzz against real compiler output.

**Diagnostics like a real toolchain.** `lilac` errors carry line:col and
render with the source excerpt and a caret:

```
error: parse error at line 2:8: expected expression (found Semi)
   1 | fn init() {
   2 |   px = ;
   2 |        ^
```

CLI flags missing values are usage errors, not panics. The checker
rejects format-overflow inputs (screen dims, anim segments, music voices,
table entries, fn counts) at compile time instead of corrupting the file.

**The rasterizer finally draws what the data says.** Gradient sprites
interpolate per-vertex RGBA (92 distinct colors where there used to be
2). Half-pixel sample centers kill the double-blended seams between
triangle pairs. Additive blending saturates instead of wrapping to
black. And it got 2.4x FASTER in the process — the per-pixel edge
functions are incremental (adds, not multiplies) and the clear is
precomputed row templates.

**Same bytes out.** The engine-state hash chain (input log + per-frame
Wyhash) is bit-identical across every one of these changes — verified
against a recorded 300-frame baseline. The .libyte output of the refactored
compiler is byte-identical too.

## v15 visual fidelity pass (depth cue + gamma-correct blending)

Two renderer-quality items, same rules as v14: keep the deterministic
engine untouched, keep performance, make the pixels tell the truth.

**The 3D depth shading curve was recalibrated to the engine's actual
scene scale.** The v1 curve faded linearly to a 31% floor by 6.5 world
units — but LILA scenes are authored at hundreds of units (the depth
token's horizon is 512), so every object in a real game rendered on the
floor: the demo's hero cube filled a third of the screen at 31%
brightness, with zero depth separation anywhere. The replacement is the
physical inverse-square law onto a 37.5% fog floor:

```
shade(d) = 96/256 + (160/256) * K / (K + e^2),  e = max(d - 1u, 0)
K = (400 units)^2          depth:   1    50   150  293(hero)  512
                           v15:  100%   99%   92%    78%      61%
                           v1:   100%   31%   31%    31%      31%
```

Smooth (no clamp knee), monotone, one i64 division per triangle (never
per pixel — rasterizer cost unchanged). The demo cube's luminance went
49 -> 128, and its near/far faces now differ (83% vs 74%): internal
depth gradient, visible for the first time. This is a deliberate,
documented change to rendered output: the 300-frame hash chain is
re-baselined (the vertex stream carries the shaded colors and lives in
engine memory); the .libyte format and compiler output are untouched
(still byte-identical, SHA256 72b8a82a).

**Gamma-correct blending, as an opt-in knob.** 8-bit sRGB values are
perceptual codes, not light: blending them directly puts every
intermediate in the mud (a 50/50 black/white mix lands on code 128 =
22% light, not 50%). `--gamma` on the runner (or `gamma_blend=1` /
`GAMMA_BLEND` in the build profile) switches the CPU rasterizer's
blends, additive accumulation, gradient interpolation and noise
darkening to LINEAR light through two comptime-baked sRGB LUTs
(256-entry decode, full 64K-entry encode; the hot path never touches a
float). Alpha stays coverage — it is never converted. The 50/50 blend
now lands on 188. The LUT pair round-trips exactly, so opaque and flat
pixels are bit-identical in both modes and take no conversion cost:
gamma-on measured 0.095 ms/frame vs 0.093 off (2%, this demo's blend
mix). Pixel-output-only: a `--gamma` run produces a byte-identical
hash-chain movie, and `test_raster.zig` pins that proof (plus the
128-vs-188 anchors, blend goldens in both spaces, and the c.mem
isolation check). The WebGL uber-shader should implement the identical
decode/blend/encode when the knob is on.

**Verification.** A/B build with the old curve reproduces the v14
300-frame movie bit-for-bit (proving the knob and all other v15 changes
are state-neutral); the new chain self-replays 300/300; Rust 58 tests +
Zig 61 test invocations (11 new) all pass with zero warnings in both
toolchains; wasm builds unchanged.

## v16 — the cinematic pass (lighting, fog, sky, dither, near-clip)

The "make it look like a real engine" round: five Unity-style quality
knobs, one genuine pipeline fix, and an art-directed showcase scene that
exercises all of it. Every knob defaults OFF — a default build replays
the v15 golden movie bit-for-bit — and one flag turns the stack on:

```
runner showcase.libyte --zbuffer --preset cinematic   # the showcase
scripts/run_showcase.sh                               # same, one command
```

- **`--light3d`** per-face directional lighting: each 3D tri's geometric
  normal is dotted against a warm world sun; the per-channel response
  (dim neutral ambient + strong warm lobe) sends lit faces gold and away
  faces to deep dusk (~2x spread). One cross + one dot per tri — the
  per-pixel cost is unchanged.
- **`--fog3d`** per-vertex distance fog: the inverse-square weight blends
  each vertex toward a horizon haze that exactly matches the sky's
  horizon stop — the far ground melts into the sunset instead of sinking
  into black. Rides the existing Gouraud interpolation.
- **`--sky`** engine skybox: a baked 9-stop dusk ramp replaces the
  checker clear (per-pixel, sub-LSB precision kept so the dither can
  threshold at the right place). Framebuffer-only: the state hash chain
  is identical with it on or off.
- **`--dither`** 4x4 Bayer ordered dither applied AT THE QUANTIZATION
  SITES — sky ramp, Gouraud interpolation, and every alpha/additive blend
  (the offset joins the pre-rounding numerator). Banding in slow
  gradients dissolves into fine texture; flat fills stay crisp; blend
  goldens move by at most 1 code (pinned by test).
- **`--vignette`** subtle radial post pass (~65% at the corners).
- **Near-plane clipping (always on):** tri straddling the view plane is
  Sutherland-Hodgman clipped to a 4-vert fan in view space instead of
  being whole-dropped — geometry sweeping past the camera renders its
  in-front fragment instead of popping out of existence. Clipped verts
  clamp to the stream's i16-safe range (the raster bbox does the real
  screen clip). v1..v15 content emits identical streams.

**The showcase** (`demo/showcase.lila`, one .lila file, ~330 lines): an
orbit camera around a pyramid necropolis at dusk — a sun built from 13
stacked additive discs (a true radial falloff in linear light), a pale
moon, ten pyramids receding into the haze, a checkered temple court, a
planar-projected shadow driven by the v12 quat/mat4/skinv rig math, and
firefly billboards. 4.2k verts/frame, well inside the 6000 budget.

**Bench** (this machine, 512x512): default knobs 0.089 ms/frame
(unchanged from v15 — the perf guarantee holds); the showcase with every
knob on 5.3 ms/frame raster + 39 us engine — ~3x real-time headroom.

**Verification.** Default-knob build replays the v15 golden movie
300/300 bit-identical; the showcase movie (`--record`) self-replays
300/300; .libyte output still byte-identical (SHA256 72b8a82a); Rust 58
tests, Zig 85 test invocations (8 new: fog curve, Lambert response,
near-clip unit + integration, sky ramp, dither pattern, vignette,
dithered blend goldens) — zero warnings in both toolchains; wasm builds
(60KB, default profile).

## v17 — the expression-language pass

The "make the language feel real" round: the thing standing between LILA
and C#-class gameplay authoring was never the engine — it was that you
couldn't write `let d = helper(e);`. v17 closes that, and keeps every
invariant: integers only, one flat buffer, snapshot/rollback as a memcpy,
bit-identical determinism (verified below).

**Function return values + calls in expressions.** `return expr;` infers a
type (int widens to fixed; forward and mutually-recursive helpers resolve
through an inference fixpoint; cycles are build errors). `let d = aim(e);`
compiles to `CALL_FN` + the new `RET_GET` opcode — the return register is
THREADLOCAL interpreter state (one per parallel worker), so it never
touches the flat memory image and the snapshot hash chain is unchanged.

**Control flow that reads like code.** `break` / `continue` in every loop
shape (entity for-loops pop their iterator with a new `ITER_POP` opcode —
iterator slots never leak), numeric `for (i: 0..n)` (bounds evaluated
once, loop var binds like a `let`), a lazy right-associative ternary
`c ? a : b`, and `switch` with multi-label arms (`2 | 3:`) and
`default:`.

**Scalar builtins.** `min` `max` `abs` `clamp` `lerp` — lowered to
existing opcodes, each argument evaluated exactly once (rand() stays
deterministic), fusable by the existing select superoptimizer.

**2-D arrays.** `arr u8[8][8] walls;` — row-major sugar over the existing
array plane: literal indices bounds-proven PER AXIS, dynamic indices wrap
per axis, and the wire format/runtime layout are completely unchanged
(2-D games ride the v3 arrays schema).

**Input edges.** `key_pressed(#fire)` / `key_released(#fire)` — true only
on the frame the key changed. The engine maintains press/release
registers in page 0, but ONLY when the game actually uses the opcode
(loader-detected): legacy games' memory image stays byte-identical, so
their recorded movies replay bit-for-bit on the new runtime.

**Nearest-entity query.** `dist_nearest(x, y, Enemy)` — one opcode scans
the type's live slots (i64 math, one sqrt for the winner). 0x7FFFFFFF
when none are alive.

**Look-at matrices.** `m4look(m, off, ex, ey, ez, tx, ty, tz)` — aims a
matrix at a point with +Z up. Turrets, rig cameras and planar shadows
without hand-rolled trig chains. Exact, deterministic degenerate cases.

**Multi-file games.** `include "lib.lila"` (alone on its line) splices at
build time — comment/string-aware, cycle-checked, depth-capped.
Diagnostics map through the line table and render the REAL file:line with
the caret. `lilac watch` hashes every included file.

**Draw-fn discipline is transitive now.** Draw fns may call helpers — but
only helpers the compiler PROVED presentation-only (no spawn/kill/save/
goto/fsm/rig math, transitively). The v16 bypass (draw calling a spawning
helper) is closed.

**The v4 file format.** Everything that lowers to existing opcodes
(ternary, switch, numeric for, break/continue, 2-D arrays, includes)
keeps v1/v2/v3 bytes. Using valued expression calls, key edges,
dist_nearest, or m4look emits v4 — same layout as v3 plus the six appended
opcodes 0x60..0x65. Pre-v17 runtimes reject v4 BY VERSION, loudly.

**Verification.** demo.lila and showcase.lila compile byte-identical to
their v16 outputs (the legacy contract, re-proven). The v17 demo
(demo/demo17.lila + demo17_lib.lila — includes, returns, switch AI,
numeric for, 2-D arrays, key edges, dist_nearest, m4look) compiles as v4
and replays its 300-frame hash chain 300/300. Rust 89 tests (31 new),
Zig 99 test invocations (14 new: exact-valued opcode results including
every m4look matrix cell), zero warnings in both toolchains; wasm builds
(64KB, unchanged path).

## v17.1 — the Host SDK: LILA inside Unity/Unreal

The honest version of "compete with Unity/Unreal": don't. Use them — as
the presentation layer around LILA's deterministic simulation core. This
is the industry-standard shape for deterministic games (lockstep RTS,
GGPO fighting games, Factorio's sim/render split): the engine's moat is
rendering/assets/platforms; determinism is the thing they DON'T sell, and
the one LILA is. v17.1 makes that embedding a one-link C ABI:

```
hosting/
  include/lila.h          the cartridge slot (documented C header)
  examples/c_host/        reference host + verify.sh (the proof)
  unity/                  LilaBridge.cs (P/Invoke mirror) + skeletons
                          + prebuilt win64 lila_c.dll/.lib
  unreal/                 module skeleton (Build.cs + ALilaVM actor)
  INTEGRATION.md          architecture, boundary rules, rollback recipe
runtime/src/lila_c.zig    the ABI surface over the same engine core
runtime/liblila_c.{so,a} prebuilt host libraries (ReleaseFast, -lc)
```

The frame contract is the runner's, one-to-one: `lila_input_set` →
`lila_frame` → `lila_audio_fill(735)` → `lila_state_hash(f)`. Save states
are `memcpy` (`lila_snapshot_save/load`), so F5/F9 in Unity/Unreal and
GGPO rollback are the same primitive. Presentation is two pure-read
paths: the 14-byte screen-space vertex stream (render what the game
drew) or the typed-field registry walk (drive YOUR prefabs; Q24.8 →
float only at that boundary, never back).

**The proof** (`hosting/examples/c_host/verify.sh`, green): the plain-C
host linked against `liblila_c` replays a runner-recorded movie —
**300/300 hash chain match**, a mid-run snapshot restores and re-runs
199 frames with all hashes matching, and the host's audio path is
**byte-identical** to the runner's `game.wav`. Cross-compile for Windows
is one line (verified: `lila_c.dll` PE32+ builds with no SDK). The
Unity/Unreal-side glue ships as reviewed skeletons — the ABI under them
has a standing proof.

**The `-lc` lesson** (documented so nobody relearns it): the VM state is
threadlocal; without libc Zig emits its freestanding TLS model, which
segfaults inside a glibc/UCRT host process. Build the library with
`-lc` — see INTEGRATION.md. The parallel-worker pool is now Linux-only
(futex); other OSes run the classic sequential sweep — bit-identical
results, single lane, and a portable park/wake shim is a listed gap.

## v17.2 — Host Services (rendering, assets, rewind)

Additive ABI 2 (engine core untouched — all new code lives OUTSIDE the
hashed 2MB, legacy hash chains bit-identical by construction):

- **Batched render feed**: the vert stream grouped by token, painter's
  order preserved — one instanced draw per sprite (3,258 verts -> 2 draws,
  0.5us scan, demo17 worst case).
- **Sprite manifest**: the loader's sprite table exposed in stream format —
  build placeholder textures/meshes at boot, zero per-game host code.
- **Delta snapshots (LDL1)**: changed-words-only saves — 10KB per 60
  frames (0.5% of full). Rollback rings stop costing 2MB/frame; netcode
  wire format included. Load = 325us vs 140us full (deltas buy depth and
  bandwidth, not latency).
- **History ring**: 512-frame opt-in recorder + `lila_history_seek()` —
  instant rewind with GGPO truncation semantics, ~500us/frame recording,
  788us seeks, hash-exact restores (input-word canonicalization included).
- **Budget report**: `lilac build` prints the worst-case per-frame VM
  instruction load against the measured 151M instr/s ceiling.
- wasm ABI fix: `lila_stream_ptr` now returns a LINEAR address like
  `lila_mem_ptr`/`lila_sram_ptr` (no JS host ever shipped, so no break).
- Verified: Rust 89, Zig 99 tests; c_host movie replay 300/300 + audio
  byte-identical; hostopt_test (batches/multiset/painter/stability,
  manifest, delta hash-roundtrip, 4-seek ring + replays, external-rollback
  ring reset, corrupt-input negatives) — all green.

## v18 — FORGE: the whole-game optimizer + the graphics foundry

The optimizer stops being "IR math passes" and becomes a whole-game
compiler: `analyze -> decide -> VERIFY -> emit` over every resource
class — textures, meshes, audio, logic, corpus — with the same
residual-measuring discipline `opt/audio` always had. New Rust module
`compiler/src/forge/` (~2.9k lines, 135 tests):

- **`lilac forge` verb**: source + `assets.lilaforge` side-car + replay
  corpus + platform card (`desktop|mobile|cloud_min`) ->
  `game.forgepack` (binary sections) + `game.lilamanifest` (JSON
  decisions lockfile: sha256-pinned, host-parseable, corpus digest).
- **Textures** (`img.rs` zero-dep QOI/BMP/PPM decoders): exact unique
  counts, palette 1/2/4/8bpp, R8/A8, RGB565, host-block directives,
  **procedural gradient promotion** (payload 0B — 4 corner texels, the
  GPU regenerates any resolution), SDF bake (alpha -> signed distance),
  normal bake (host dynamic lights on flat sprites), deterministic
  skyline atlas.
- **Meshes**: OBJ in -> weld (1e-5 hash) -> quantize with VERIFIED error
  in px at usage distance -> vertex-cache reorder (ACMR printed) ->
  meshlets (64v/124t, bounds) -> cluster-merge LOD ladder. FGM1 binary,
  12 B/vertex.
- **Audio decision layer**: decaying tones -> O(1) synth programs (the
  v17 way); sustained/unruly -> IMA ADPCM 4:1 with measured SNR; failure
  -> raw PCM16 flagged. Loop detection, silence trim.
- **Usage mining**: the compiler reads its own DRAW calls — textures are
  clamped to their proven on-screen ceiling before any other decision
  (1024px source drawn 64px ships as 64px). No other pipeline knows how
  you use the asset; FORGE does.
- **Corpus**: LIR1 movies parsed — input coverage, distinct masks,
  digests pinned into the manifest (determinism = exact measurements,
  not samples; instrumentation-grade PGO is the 19 plan).
- **Netcode reference** (`hosting/net/lilanet.c`): 8-player
  lockstep+rollback, two modes, ground-truth referee, ZERO divergences —
  ~1.02 ms mean / 5.6 ms worst rollback under a 0–8-frame hostile wire,
  240 B/s/player. The whole client state is a 64-slot delta ring.
- **Host graphics foundry**: `hosting/unity/LilaGraphics/` (manifest
  importer + graphics bridge with token reinterpretation: quad -> mesh /
  fx / light; cosmetic layer with zero feedback into the hashed 2MB) and
  `hosting/unreal/LilaGraphics/` (same pack, RDG/Niagara).
- **Cartridge untouched**: demo17 builds byte-identical (sha256
  `5424de1f…` verified against the v17.2 baseline before/after); legacy
  hash chains replay unchanged. FORGE is a side-car layer by design.
- Verified: Rust 135 (was 89 + 46 new forge tests), Zig suites unchanged
  and green, lilanet 2x60s runs with 0 divergences, manifest JSON
  stdlib-parseable, forgepack sha256 round-trip.

## v19 — EXECUTION BECOMES DATA: the optimizer at the theoretical maximum

A deterministic game is a pure function of its inputs — so v19 pushes the
whole-game optimizer to the theoretical limit: everything that can be
PROVEN immutable ships as DATA the runtime looks up instead of work it
performs. Four resource classes, one discipline (analyze -> decide ->
VERIFY -> emit), and the cartridge stays byte-identical throughout:

- **TBL — pure fns become VM-baked tables** (the v18 "owes" item, paid):
  an interprocedural purity fixpoint (params/locals/constants ONLY — no
  global/entity/array reads, no draws/audio/rng), domains mined from the
  replay corpus by the REAL VM (`--mine`), values BAKED by the real VM at
  install (~20B of decisions per table, no second implementation
  anywhere), hash-neutral by construction and PROVEN by corpus replay:
  `--replay movie --tables pack` = 300/300 hash chain MATCH. Out-of-domain
  args fall back to the real call; small tables are spot-verified on
  their first hits and retire on mismatch (the canary caught a real
  reentrancy bug in development — it works). Measured on the pure-call
  stress cart: **1.64x** (126.7 -> 77.2 us/frame, bake 65us one-time).
- **PGX — flat sprites become rect geometry**: exact-palette greedy
  maximal-rectangle covers, transparent pixels free, pixel-EXACT
  round-trip or demote; chosen only when it beats palette bytes
  (ship 48x48: 57 quads / 423B vs 596B; badge 64x40: 20 quads / 172B).
  The texture unit never touches the sprite — the host draws indexed
  quads (render.kind "pgx").
- **HRM — sustained tones become partial tables**: exact DFT-at-frequency
  harmonic projection with phase-slope f0 refinement (0.1 Hz of error
  costs 30 dB — recovered), attack + infinite sustain, SNR-verified:
  hum.wav = 161B @ 45.8 dB vs 33,073B ADPCM (**205x**, the v18
  sustained-tone gap closed). Decaying plucks and melodies still demote.
- **STEPS — the shader's march loop becomes a measured constant**: the
  orbit camera is a pure function of time, time is corpus-recorded, so
  the exact ray set is KNOWN; the forge CPU-marches it with the emitted
  node formulas, proves each ray's settling step, and emits
  STEPS = max x1.15 + 8 verified against the reference hit set over
  13,000 sampled rays (96 -> 76 on the demo scene, 0 diffs, still
  naga-validated).
- New demo **demo19.lila** ("ORBIT CELLS") exercises all of it; the
  loop is four commands (see FORGE.md "The loop").
- **ABI 3**: `lila_tables_install(pack, len)` + `lila_tables_stats(...)`
  for Unity/UE hosts. Runner: `--tables`, `--mine`, `--mine-out`.
- Verified: Rust 170 tests; Zig 117 tests; demo17 cartridge byte-identical
  (sha 5424de1f...); c_host gold standard through the new .so (300/300 +
  rollback + WAV byte-identical); hostopt_test all green; demo19
  tables-proof 300/300 with 4,820 hits / 0 misses / 0 mismatches.

## v20 — the C#/C++ parity pass

The "close every gap, keep every guarantee" round. The C++/C# feature set
researched, every gap rethought the LILA way (deterministic, flat-memory,
snapshot-safe — never by importing engine paradigms):

- **POOLS** (`pool Trail (512) { x: fixed, life: u8 = 30 }`): dynamic
  append-only SoA side tables inside the flat image — the List<T>/vector the
  "DSL prison" fix. u32 generational handles, gen-checked swap-remove,
  `plen/pfull`, push budgets. Snapshots/rollback/hash carry pools for free
  (they ARE memory bytes).
- **F32** (`let g = 9.81f`): software IEEE-754 binary32 in the VM — the
  Math Problem fix. Correctly rounded (RNE, subnormals exact, canonical
  NaN), bit-exact everywhere, no libm/FPU/FTZ. `fsqrt` is the exact root.
  Strict typing (no implicit mixing); int/fixed/f32 casts round-trip.
  Validated against the host IEEE f32 on 100k+ random bit patterns per op.
- **STATES** (`state hunt { ... wait(30); ... -> attack; }`): coroutines
  compiled to a switch + `st: u8`/`wt: u16` fields. ZERO new opcodes —
  a state-machine update is a v1 cartridge. Frame-exact suspension.
- **MIXINS** (`mixin movable { x, y, vx, vy }` + `use`): compile-time
  field composition (SoA untouched, auto-integration still fires).
- **WHERE** (`for (e: Enemy) where (e.hp < 3)`) — LINQ filters.
- **AGGREGATES** (`sum/fmin/fmax(Enemy, field)`): one engine-side scan
  opcode (OP_AGG, 0x7D), i64 accumulate, empty-set sentinels.
- **SIGNALS** (`signal #death { fn1, fn2 }` + `emit #death;`): C# events
  compiled to plain CALL_FN chains — zero runtime machinery.
- **REFLECTION** (`game { reflection: true }`): names trailer + ABI-4
  `lila_name()` (entity/field/fn/pool labels for host editors).
- **MEMORY TIERS** (`game { capacity { mem: 16 } }`): cartridge-declared
  image size, loader-validated (ERR_LIMIT_MEM); pool plane grows with it.
- **ABI 4**: `lila_name`, `lila_pool_count/cap/len`, `lila_mem_mb` +
  Unity bridge P/Invokes. Engine 20.

Format v5 (pool schema trailer, mem header word); pre-v20 runtimes reject
loudly. The three legacy goldens (demo, demo17, showcase) compile
byte-identical to v19 — proven by sha256 before/after.

Opcodes appended: 0x66..0x74 f32 (15), 0x76..0x7C pools (7), 0x7D AGG;
0x7E reserved (signals compile to CALL_FN). Bug fixes found by the new
tests along the way: synth::expand was SKIPPED for prefab-only games
(from-unresolved); hotSwap now rolls back array/pool schema (latent v11
arrays bug); add/sub sign-after-swap in the softfloat; the arena purity
walker merged-match regression.

New tests: softfloat vs native IEEE (5 suites, 100k randoms/op), pool
lifecycle + snapshot roundtrip + determinism (23), f32 spring-vs-oracle +
casts (21), coroutine frame-exact timing (17), aggregates/signals (18).

## v22 — the deterministic-collections round (C#/C++ parity, round 3)

Same doctrine as v21: everything is either pure sugar, pure bytecode, or
an appended opcode (0x8A..0x9A) on the v5 contract. Games that use none
of it compile byte-identical to v21 (golden regression: demo17/19/20,
showcase, bench19 + every fixture cartridge recompile to the same bytes;
the recorded movies replay 300/300 hash-identical).

- **NOISE** (`noise1(t)`, `noise2(x, y)`): C# `Mathf.PerlinNoise` /
  UE noise nodes — a splitmix32-style hash lattice with Perlin's quintic
  fade, interpolated in chained Q24.8 (no overflow, C2 joins, negative-
  coordinate-correct). Zero tables.
- **DICT ITERATION** (`mnext(D, cur)` + `mnextv()` / `mnextc()`): C#
  `foreach (kvp in dict)` / C++ iterators — deterministic slot-order
  scan, allocation-free. The canonical loop is a `while (k != -1)`.
- **QUEUES + STACKS** (`queue Q (N)` / `stack S (N)` + `qpush/qpop/
  qlen`, `spush/spop/slen/speek`): C# `Queue<T>`/`Stack<T>`,
  C++ `std::queue`/`std::stack`. The decls are PARSER SUGAR over a
  hidden `arr u32[cap+2]` (cell 0 = head, cell 1 = tail, ring data at
  `2 + i % dcap`; zero-init = empty — no schema, no init code).
  Wrap-safe u32 ring arithmetic (`len = tail -% head`, the frame-counter
  contract). Full drops the push (soft-land).
- **ARRAY OPS** (`afill`, `acopy`, `ashuffle`, `afind`, `acount`):
  `Array.Fill`/`memset`, `Array.Copy`/`memcpy`, `Random.Shuffle`/
  `std::shuffle` (Fisher-Yates over the hashed LCG — seedable, snapshot
  state), `Array.IndexOf`, count-if.
- **CONTACT EDGES** (`collide A vs B (r) enter { h }` / `exit { h }`):
  Unity `OnCollisionEnter2D`/`OnCollisionExit2D`, UE BeginOverlap/
  EndOverlap. Enter/exit decls MERGE into one pair scan with a
  synthesized `touch_<B>_<r>: u16` partner-count field on A — enter
  fires on 0->n (2-param handler, the first partner), exit on n->0
  (1-param: the departed partner is unreachable by design). The plain
  stay form keeps v21's exact scan. Zero runtime machinery.
- **u32 ARRAYS** (`arr u32[16]`): full-width raw cells as array element
  type (the queue substrate; SoA fields keep the 1..16-bit contract).

Opcodes appended: 0x8A NOISE1, 0x8B NOISE2, 0x8C M_NEXT, 0x8D M_NEXT_V,
0x8E M_NEXT_C, 0x8F QPUSH, 0x90 QPOP, 0x91 QLEN, 0x92 SPUSH, 0x93 SPOP,
0x94 SLEN, 0x95 SPEEK, 0x96 AFILL, 0x97 ACOPY, 0x98 ASHUF, 0x99 AFIND,
0x9A ACOUNT. File format UNCHANGED (v5; ops > 0x7E force it by the
existing rule). The mnext value/cursor stash uses the two free page-0
cells at 0x1C/0x20, written only by games containing the opcodes — the
v17 edge-register doctrine keeps legacy hash chains bit-identical.

Engine tests: 298 across 16 suites (16 new v22 tests: reference-exact
noise, slot-order iteration + exhaustion sentinel, FIFO/LIFO ring
semantics with overflow drops and the wrap-around crossing, LCG-exact
shuffle permutation + multiset proofs, the enter/exit/stay timeline with
re-entry, snapshot/rewind over the touch field + ring counters, and the
120-frame wyhash-chain replay). Bug found by the new tests: the Zig
loader's v22 decode arms initially used Rust-style `|` prong patterns —
Zig parses those as a single bitwise-OR value, so the operands
desynced the huffman stream; fixed to comma-separated prongs (and pinned
by the byte-identical golden recompiles + movie replays).

## v23 — the pointer-overlay round (zero-copy host memory, ABI 5)

The C#/C++ parity loop, round 4 — this time it's the MEMORY MODEL:
LILA deletes the marshalling boundary itself. The host (Unreal C++,
Unity C#, plain C) allocates the entity arrays ITSELF — `TArray`,
`NativeArray(Allocator.Persistent)`, `malloc` — and hands the raw
pointer across the C ABI. Every tick, the Zig runtime scatters the live
dense SoA rows straight into that memory, lane by lane, in place. The
C# GC never tracks a single row; no UObject, no property system, no
per-field FFI call ever sits in the loop.

- **`--emit-bridges`** (`compiler/src/forge/interop.rs`): the Rust
  compiler is the layout source of truth — it iterates the same post-SoA
  `Ctx` that built the .libyte and emits `LilaInterop.h` (pack(1) row
  structs + `_Static_assert`s on the size and `offsetof` of EVERY lane)
  and `LilaInterop.cs` (`[StructLayout(Pack = 1)]` twins +
  `Validate()` that throws on drift). Compiling the host IS the layout
  proof; a stale pair is a build error, never a silent garbage read.
- **Row layout**: lane 0 = `uint32_t lila_meta` (bit0 alive, bits 4..15
  slot generation); then every DENSE field in access-density order —
  x/y/vx/vy first, the same hot register window the SoA repacker
  computed. fixed Q24.8 -> `float` (exact ×2⁻⁸ — the multiply IS the LUT),
  f32 -> `float` (raw IEEE bits), int/bool/ang -> byte-rounded integer
  lanes. Cold fields stay behind `lila_field_read`: the row is the hot
  window and stays minimal.
- **ABI 5** (`runtime/src/overlay.zig` + `lila.h`):
  `lila_overlay_install/flush/tick`, the one-call
  `lila_tick_pipeline(ptr, count)`, and the import path
  `lila_overlay_spawn_from` (host rows -> spawns; floats quantize by the
  `lila_f_to_q` truncation AT the boundary — bit-identical to the host
  calling `lila_field_write` itself). An FNV-1a layout hash, stamped by
  the compiler into both emitted files and recomputed from the loaded
  cartridge's registry, refuses stale buffers with a loud `-2`.
- **Determinism, pinned not hoped**: the flush READS engine memory and
  WRITES host memory only — `test_v23.zig` runs a 32-frame chain with
  overlays installed+flushed every frame and asserts it BIT-IDENTICAL to
  a clean run; `overlay_test.c` proves the same thing through `cc`
  itself, plus every lane at the exact fixture value and the spawn
  quantization. Both red lines hold: snapshots and rollback are
  memcpy-grade with or without overlays.
- **Hosts**: `hosting/unreal/LilaOverlay/` — the hijack component
  (TickComponent feeds the row array's raw memory to
  `lila_tick_pipeline`; `HotSwapCartridge` flashes a fresh .libyte into
  the running process — gameplay iteration WITHOUT compiling Unreal).
  `hosting/unity/LilaOverlayClient.cs` — NativeArray +
  `GetUnsafeBufferPointerWithoutChecks`, zero GC, zero per-frame
  allocation. The whole gate is `verify.sh` step 6.

Tests: Rust 177 (3 new interop-emitter tests), Zig 347 across 17 suites
(8 new v23 tests: the cross-language layout-hash pin, install rejection
table, lane-exact flush against `fieldLoad` for every lane kind, the
no-ghost meta flip, the hash-chain invariance, spawn_from quantization,
cap clamping, the one-call pipeline). Gatekeepers: verify.sh FULL PASS
(300/300 movie chain, byte-identical audio, C-side overlay proof).

## v23.14 — VOIDRUNNER (Stage 3: a real game)

`demo/voidrunner.lila` — a complete arcade shooter: waves, a three-phase
boss, combo scoring, powerups, particles, chiptune + sfx, SRAM high
scores with initials entry, five-key full-2D flight. Ships as the
editor's 4th sample. The game flushed out real engine work: the
`emit(#fx, x, y)` particle trigger was unparseable (statement-form
regression), presentation helpers (draw statements in helpers proven
called-only-from-draw — shared HUD/font code), key-atom-aware browser
input, MAX_TEXTS 64, and a `lila_state_hash()` determinism export.
See CHANGES.md for the full story and the gate matrix.

## v23.13 — the editor polish round (Stage 2, part 2)

The v23.12 editor proved the loop; v23.13 makes it a tool you would
develop a real game in. See CHANGES.md for the full story.

- **Debug info as a compiler product**: the BuildReport carries a
  `DebugInfo` reflected from the FINAL post-SoA Ctx (globals/entities/
  pools/sprites/texts/keys/fns with exact bit offsets) — the same
  offsets the .libyte schema writes, so it can never disagree with the
  wire. Carts stay byte-identical (goldens re-proven). New CLI verb
  `lilac debug-json` is the native oracle for the browser's report.
- **Engine memory-map exports**: `lila_addr_globals/meta/dense/cold` +
  strides in the wasm ABI (pinned by wasm_abi_test.mjs) — the editor
  decodes packed state from the live image, no second layout copy.
- **Editor surface**: syntax highlighting with color swatches on hex
  literals, autocomplete (builtins + the game's own symbols), F1
  searchable reference, find bar with in-overlay match marks, clickable
  console errors, live inspector (watch / entities / pools / sprite
  thumbnails), timescale incl. turbo, frame-cost sparkline, key chips,
  PNG export, open/save/share.

## v23.12 — the browser editor (Stage 2: zero-install game dev)

`web/editor.html` — one page, two wasm modules, no server: a complete LILA
IDE that compiles and runs carts entirely in the browser.

- **The compiler as wasm** (`compiler/src/lib.rs` -> `web/lilac.wasm`,
  wasm32-unknown-unknown cdylib, 1.35 MB): the SAME Rust pipeline as the
  CLI behind a tiny C-shaped ABI (`lilac_web_compile` + buffer
  accessors). Byte-equivalence is a gate, not a hope:
  `scripts/wasm_compiler_test.mjs` compiles 15 corpus carts in the wasm
  module and byte-compares against the native CLI (15/15 identical).
- **The editor** (single file, zero dependencies): source pane with
  error-line highlighting, three sample carts (the starfield one
  exercises the pool+vec4 surface), auto-build 0.6 s after typing stops,
  Ctrl+Enter, pause/step/reset, F5/F9 full-state snapshots, SRAM
  battery, the Canvas2D vert-stream renderer + audio ring, live HUD.
  In-browser compile times: ~1-18 ms per cart.
- **`hotSwap` got honest** (engine fixes the editor's live-edit loop
  demanded): the schema signature now covers pools + arrays (the old
  entity-only sig let a cross-game swap "preserve" state and draw stale
  planes), and the data tail `[ADDR_GARR, MEM_SIZE)` — global arrays +
  entity arrays + every pool plane — is backed up and restored on
  same-sig swaps (previously EVERY swap emptied the pools while
  reporting success). `scripts/editor_flow_test.mjs` pins both: pool
  300 -> 300 rows across a same-schema swap, cold reset across
  schemas, snapshot round-trip.

## v23.11 — the f64/vec4/draw families go vreg (logic 1.85x–10.3x, + a segfault-class bug fixed)

The vreg pass's last spillers went native — and the rewrite flushed out a
shipped-segfault: the SEL_W snippet leaked one stack cell per execution
(net `sp -= N` vs the VM's `-(N+1)`), so a whole-game AOT build with
vec4/f64 ternaries crashed at ~500 frames (past the 512-slot ceiling —
out-of-bounds writes). 180/400-frame differentials passed clean; the leak
is a bug class only LONG runs expose, and the corpus default is now 600
frames. Two more latent stale-read bugs (VEC4F_ADD/SUB read below the
fallback's materialized window; the f32 conversions poked the top in
place while the value sat in a C local) are now impossible by
construction: `snippet_effect` grew a PEEK GUARD (below-window/in-place
snippets are unmodelable — the fn falls back to the always-correct
memory-stack emitter), and the true effects moved into the explicit
table. See CHANGES.md "v23.11" for the full story; the shape:

- **vreg arms for 60+ opcodes**: f64 (17), f32 (16), vec4 (7 arith + 8
  LD/ST forms), arrays (8), pools (8), draw (5), SEL/SEL_W — every one
  either calls a PURE bridge helper (explicit args, no `st`) or does
  inline lane math in C locals. Zero `st->stack` traffic between
  basic-block boundaries.
- **Two qualification blockers lifted**: SEL_W (every vec4/f64 ternary)
  and the for-loop family (entity/pool iteration) no longer force a fn
  onto the straight-line emitter — diff_vec4's update/draw went 0/2 to
  2/2 vreg. `LILA_CBACK_DEBUG=1` prints exactly why any fn bailed.
- **Logic speedups (in-session A/B, scheduled-fn time)**: demo19 1.85x,
  demo17 4.19x, bench19 6.14x, bench_f32 3.87x, bench_f64 10.34x,
  diff_vec4 2.20x (a cart that could not use vreg at all before — and
  segfaulted). Wall-clock is lower where render/audio dominate; only
  in-session pairs mean anything across machines.

## v23.10 — whole-game AOT: one cart, one native binary (1.35x–4.72x, bit-identical)

The AOT tier became a shipping workflow. See CHANGES.md "v23.10" for the
full story; the shape:

- **`scripts/build_game.sh <game.lila> [--bench] [--backend llvm]`** —
  cart -> `lilac aot` -> `cc -O2` -> `zig build-exe runner.zig
  lila_aot.o`: ONE statically-linked native game binary. The build ships
  only if its own differential passes (movies with/without `--aot`
  byte-identical, interpreter movie replays on the AOT build, foreign
  carts refused).
- **ABI v3 — cart-fingerprinted fn tables**: both backends emit
  `lila_aot_table_ptr/_len` + `lila_aot_cart_hash` (FNV-1a 64 of the
  packed cart); the runner weak-links these FUNCTION symbols (a
  weak-undefined function reads as null; data symbols do not) so one
  runner source builds with or without an AOT object. `--aot` with no
  object or a mismatched cart hard-errors; `--patch`/`--watch`
  hot-swaps uninstall the table first.
- **The stack-to-registers pass** (`cbackend.rs` vreg emitter): the first
  whole-game benchmark came back 0.90x — a v23.5 debug print inside
  `lila_ent_set_field` (one formatted stderr write per AOT field store —
  invisible to the hash differential) plus a stack-machine
  transliteration that round-tripped `st->sp` through memory on every
  push/pop. The vreg pass runs a compile-time depth simulation, keeps
  the operand stack in C locals within basic blocks, spills explicitly
  where bridge helpers consume the memory stack, and derives snippet
  stack effects FROM THE SNIPPET TEXT so the model cannot drift. All 12
  demo19 Tier-0 fns qualify; a stack-headroom prologue re-runs the fn
  interpreted when sp nears the 512-slot ceiling.
- **Numbers** (whole-game --aot vs interpreter, min of 7): demo19 1.35x
  (scheduled fn time 70.5->26.5ms = 2.66x; wall is audio/render-bound),
  demo17 1.66x, bench19 2.64x, bench_f32 2.71x, bench_f64 4.72x,
  table_f64 1.01x (v19 baked tables already replaced its hot calls).
  Verification: 20 Zig suites, 236 Rust tests, golden movies 600/600 x2,
  AOT differential 13/13 carts x both backends, wasm 339 assertions,
  --aot under --rewind/--snapshot/--patch.

## v23.9 — pre-decoded dispatch (1.13x-1.34x interpreter speedup, bit-identical)

The interpreter's fetch loop stopped paying per-instruction rent. Two
moves, one differential court, one caught-and-fixed wiring bug. See
CHANGES.md "v23.9" for the full story; the shape:

- **Pre-decoded instruction cache** (`core.zig` `code_dec`/`decodeCode`):
  the code section is decoded once at load into native-word structs; the
  per-instruction fetch collapses from 13 byte loads + shift/or chain to
  one struct load. Gated by `code_dec_n == instr_count` — loaded
  cartridges always run pre-decoded, hand-built code keeps the legacy
  byte fetch.
- **Hot-handler inlining**: an instrumented histogram (91.2M dynamic
  instructions on bench_f32) showed LD_LOCAL 38% + ST_LOCAL 15% — top-10
  ops ~85%. The hot bodies are now shared `inline fn`s called from BOTH
  `dispatch()` (the semantic table the AOT bridge shares) and the
  fetch-loop switch — zero call overhead for hot ops, zero drift by
  construction.
- **The pin** (`runtime/src/test_predecode.zig`, 5 tests): decode
  fidelity vs the code bytes; fast-vs-legacy differential (armed and
  disarmed runs hash identically over 120 frames, v23 + f32 fixtures);
  gate discipline; failed-load rollback safety.
- **Numbers** (3000 frames, best of 7): demo19 188->167ms (1.13x),
  bench19 571->463ms (1.23x), bench_f32 9206->6890ms (1.34x, 10.1->7.5
  ns/instr), bench_f64 12059->9075ms (1.33x). Verification: 20 Zig
  suites / 427 assertions, 236 Rust tests, golden movies 600/600 x2,
  AOT differential 13/13 (C + LLVM), wasm suites 339 assertions.

## v23.8 — the native IEEE fast path (+ eleven softfloat bugs it flushed out)

The float tier's speed round, and its correctness round — you cannot have
one without the other. See CHANGES.md "v23.8" for the full story; the
shape:

- **`runtime/src/ffast.zig`** (new): the float surface the VM and the AOT
  bridge call. On hard-IEEE targets (x86-64 SSE2, aarch64, wasm32 — wasm
  MANDATES full IEEE) f32/f64 add/sub/mul/div/sqrt, the compares, and the
  exact/correctly-rounded conversions run on the host FPU with NaN
  canonicalized to the softfloat contract. Everywhere else, or with
  `float_native=0` in the build profile, everything passes through to
  softfloat.zig — unchanged, the reference implementation, the oracle.
- **The proof** (`runtime/src/test_ffast.zig`): a full-space differential
  (mixed exponent scales — the dimension every previous oracle missed) +
  a corner lattice (signed zeros, SNaNs, subnormals, infs, saturation
  edges) + one named pin per found bug. Movies recorded on a softfloat
  build replay 300/300 hash-identical on the native build.
- **Eleven softfloat bugs, all fixed, all pinned**: f64_add misrounding
  mixed-scale cancellation by 1-2+ ULP; f642i returning 1808 for 10000
  (u64 alignment overflow for every value >= 4096); f322f64 PANICKING in
  ReleaseSafe for every f32 < 0.5 (u32 underflow); f32 `1.0 == -1.0`
  returning true; `finite * inf` returning NaN in both cores; shift-wrap
  garbage in toI32/toFix/f642fix for tiny inputs; f64_lt(-0,+0) true and
  f64_le/ge true on NaN; signed zeros lost in f64 add/mul; x+(-x) not
  being +0; f322f64 NaN payload propagation; toI32/toFix returning 0
  for inf instead of saturating.
- **Measured**: 3.6x (f32) / 4.5x (f64) per op; the AOT bridge calls are
  native now; the interpreter barely moves — its dispatch is the cost
  center (~9 ns/instr, five flat-memory loads per decode), which is the
  AOT-tier argument in its purest form.
- **Honest caveats, documented in the module**: hosts that set FTZ/DAZ
  flush flags break subnormal-exactness (build `float_native=0`); x87 is
  excluded; Zig never FMA-contracts.


## v66 — MOSAIC gets its name; the CPU rasterizer retires (GPU-only)

The one-goal round, straight from the author's chair: the graphics layer
is **named Mosaic** — that's the name, nothing more — and the CPU
rendering path is **removed**. The minimum target is integrated graphics:
every machine that can run the engine has a GPU, so a second, software
implementation of the pixel pipeline was pure weight — compute that no
frame ever needed and memory no frame ever touched.

**What was removed (all of it CPU-rendering-only):**

- `src/raster.zig` (949 lines) — the software rasterizer and its PNG
  dumper, including the **1,048,576-byte framebuffer and 524,288-byte
  z-buffer** statics (1.5 MB resident in every native runner process).
- `src/bench_raster.zig`, the `test_raster` gate suite, and test_v12's
  raster-determinism leg (the token-encoding leg stays — it is the live
  GPU contract).
- The three raster-only frozen LUTs — S2L (512 B), L2S (65,536 B),
  SKY_ROW (8,192 B): **74,240 bytes** of committed tables no production
  path read (the wasm build never referenced them; only the native
  rasterizer did). `gen_frozen_luts.zig` re-frozen; the four live tables
  re-verified byte-identical.
- The runner's four fb-only knob flags (`--gamma --sky --dither
  --vignette`), the `--preset` fb members, and the PNG frame dump: a
  headless determinism harness has no pixels to apply them to.

**What stayed, and why:**

- The **knob state** (`zbuf3d/sky_dusk/dither/vignette/gamma_blend`) —
  it is host-ABI surface: GPU hosts select their own shader arms through
  `lila_render_knobs` (the WebGL2 host's gamma/dither arms, the wgpu
  host's pins). A few booleans, zero render code.
- The **stream-content knobs** `--zbuffer --light3d --fog3d` and
  `--preset cinematic|retro` (now light+fog) — those change the emitted
  stream itself, which GPU hosts consume.
- **mosaic.zig** (v70 as QUILL, v72 renamed — it replaced the retired
  awf.zig) — the closed-form analytic pass's CPU oracle is test-only
  (imported by the gate suite, by nothing that ships); it is the WGSL GPU
  tracer's bit-exactness proof, not a renderer. Zero runtime weight.

**The determinism story is untouched**: the state hash is a Merkle chain
over engine memory and never included the framebuffer (the four fb-only
knobs were already proven hash-invariant). Movies, replays, snapshots,
AOT differentials — all bit-identical before and after.

**Net, measured**: −1,646,976 bytes static memory (fb + zbuf) and
−74,240 bytes frozen tables in the native runner; −~1,080 lines
(raster + bench + test legs + generators); wasm unchanged (never
imported the raster); every remaining byte of graphics code has exactly
one consumer: a GPU.
