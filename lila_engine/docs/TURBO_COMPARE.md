# Turbo Rush compare page (original vs Lila) — parity report

> **Part 2 status — Slice D (2026-12-25):** the transpiled cart can draw on a
> REAL WebGL context (`web/js_cart.html?gl=real` on the on-demand
> `DOMJS_GLREAL` wasm `web/lila_domjs_glreal.wasm`; host-side bridge on the
> same `dom_js` → `dom_gl` boundary; software raster stays the default).
> `web/turbo_compare.html?gl=real` compares the two canvases rasterized by the
> same SwiftShader/ANGLE renderer with the in-canvas overlay off: canvas pixel
> parity is **100.0000% / 100.0000% / 100.0000%** identical on frames 0/60/150
> (diff 0 / 0 / 0 px, max delta 0 / 0 / 0, mean abs 0 / 0 / 0.0000); HUD DOM
> numbers stay equal. The `transpiled_calls` verdict is now two-part:
> `STRUCT-MATCH` (counts, order, methods, non-float args, shader source bytes,
> draw granularity, no unknowns) plus a strict float budget of **<= 8 ULP at
> field scale on every float field including `uModel`** (measured max 1 / 2 /
> 8 ULP, over-1 count 0 / 1 / 3). Trace and real wasm are built on demand by
> the gate and gitignored; `web/lila_domjs_trace.wasm` is no longer committed.
> Details: "Part 2 — Slice D" and the Slice E1 update in
> `docs/BROWSER_GATE.md`.
>
> **Part 2 status — Slice C (2026-12-24):** per-frame WebGL call-stream diff
> between the original's real WebGL context (page-level tracer wrapping
> `canvas.getContext('webgl')`) and the transpiled cart's browser-JS runtime
> (`DOMJS_TRACE` knob in `runtime/src/dom_gl.zig`, traced wasm
> `web/lila_domjs_trace.wasm`). Call counts and the WebGL method sequence are
> EQUAL on frames 0, 60, 150 (947/947, 760/760, 749/749; every method at the
> same index; every non-float argument equal). Verdict stays `CALLS-DIFF`
> because float payload VALUES differ: the original computes in JS doubles
> and WebGL rounds to f32, the transpiled runtime computes in f32 — matrix /
> color uniforms differ by 1..~1000 ULP and 18 of 21 vertex buffers differ in
> bits. One real mechanical divergence was found and fixed
> (`getUniformLocation` returned non-null for uniforms not declared by the
> program's shaders); fixed shader-source byte hashing in the original-side
> tracer. No renderer or pixel change (pixel diff numbers identical to Slice
> B). Details: "Part 2 — Slice C" at the end.
>
> **Slice B (2026-12-24):** the compare page's default right
> side is now the REAL transpiled cart (`web/js_cart.html?compare=1&cart=../turbo_rush/turbo_rush_html.libyte`
> on `web/lila_domjs.wasm`); `?right=s3` keeps the hand-written S3 baseline
> reachable on the same page. One shared table (`web/turbo_compare_map.json`)
> maps each logical action to each side's own key/bit and is read by both the
> page and the Playwright gate. Seed 7 now drives the SAME xorshift32 RNG on
> both sides (original `Math.random` shim reset from the same frame-0 input
> word the browser-JS runtime seeds from). Measured in headless Chromium:
> HUD values (score, speed, hearts, coins) and frame numbers are EQUAL on both
> sides at frames 0, 60, 150, after Restart, after real ArrowRight from frame
> 20, and after one Step; gameplay state matches. Pixels still differ (~21.2%
> identical, max delta 229) because of the renderer and HUD presentation — see
> the Slice B table at the end of this file. Verdict stays `DIFF`, never a fake
> `MATCH`. Details: "Part 2 — Slice B" at the end.
>
> **Slice A (2026-12-24):** the real transpiled cart + general browser-JS host
> were added; the Slice A pins were superseded in Slice B (cart rebuilt with
> `--seed-name "COMPARE"`, wasm gains two read-only DOM accessor exports).
> The Slice 19 text below describes the original compare page structure and
> the S3 baseline numbers (still reachable with `?right=s3`).

`web/turbo_compare.html` runs the original WebGL Turbo Rush game (left) and
the Lila cart (right) side by side in one page. It starts both from the same
seed, sends the same input to both, steps both one 60 Hz tick at a time, and
shows a verdict that comes from the real comparison.

## Open it

```sh
scripts/serve_turbo_compare.sh          # port 8006 by default
# Turbo Rush compare page: http://127.0.0.1:8006/web/turbo_compare.html
```

No build step. The page uses files already in the repo: `web/turbo_rush.html`,
`web/lila.wasm`, `web/turbo_rush_s3.libyte` and
`demo/turbo_rush/turbo_rush_source.html`.

## What the page does

- **Left side**: the original WebGL game. The pinned file
  `demo/turbo_rush/turbo_rush_source.html` (sha256 pinned by
  `test_turbo_rush_full.sh`, 175,236 B, unchanged on disk) is fetched and
  loaded into an iframe in memory. A test shim runs before the game script:
  `requestAnimationFrame`, `performance.now`, `Math.random` (seeded PRNG with
  the chosen seed), `localStorage` (isolated in-memory copy, quiz off) and
  `AudioContext` (no audio in the harness) are replaced, and the WebGL context
  keeps its drawing buffer. A hook at the end of the game script exposes the
  closure state (state, time, speed, dist, score, coinsGot, hearts, boost, px,
  steer, playerY, vy, invuln, shake, combo, topSpeed, traffic/coins/ramps/
  magnets/parts counts).
- **Right side**: `web/turbo_rush.html?compare=1` — the same cart
  (`turbo_rush_s3.libyte`) and the same `web/lila.wasm`, in manual step mode.
  Normal mode (`web/turbo_rush.html`, `?auto=1`, `?frame=N`) is unchanged.
  Compare mode exposes `window.__LILA_COMPARE__` (`reset`, `step(mask)`,
  `read`), does not start a rAF loop and does not auto-step.
- **Shared controls**: seed (default 7), Start/Restart, Play/Pause, Step, Go
  to frame (runs both to frame N and stops), and live keyboard input captured
  on the page (`←/A`, `→/D`, `Space/W/↑` boost, `Enter/X` restart, `P`/`Esc`
  play/pause). Every tick applies the same logical input to both sides.
- **Readouts**: frame number of each side, state hash of each side, HUD values
  each version shows, identical pixel %, different pixel count, max channel
  delta, mean absolute channel delta, and a 512x384 diff heat map.
- **Verdict**: `MATCH (exact)` only when 100% of the 512x384 pixels are equal,
  max delta is 0, and the compared state values (frame, score, speed, coins)
  are equal. Any difference shows `DIFF` with the exact numbers beside it.
- **Test hook**: `window.__COMPARE__` exposes `ready`, `state()`, `metrics()`
  for the Playwright gate.

### Seed and input conventions (conservative choices)

- Seed N seeds the original's `Math.random` (the original has no seed
  parameter; its only random source is `Math.random`).
- The Lila cart has no host RNG seed hook. Seed N enters the Lila side the
  same way the runner and `web/turbo_rush.html?auto=1&seed=N` do: XOR
  `truncate(N * 0x9E3779B97F4A7C15)` into the first 8 input words. The compare
  page masks the cart's own pause bit (bit 4) out of that input because Pause
  is the shared master transport here, and it always sends the fire/start bit
  on frame 0. Why: with seed 7 the mix has bit 4 set, which left the cart in
  its PAUSED state when driven with explicit input (the first pick ran and
  measured all-zero HUD values); masking bit 4 and forcing start on frame 0
  fixed the harness. The cart, wasm and golden hashes are unchanged.
- Frame 0 is the start tick for both. The original starts `PLAY` in the start
  event and moves during its frame 0; the Lila cart consumes its frame 0 to
  create the entities and returns (`state = 1`), so its HUD speed is still 0
  at frame 0. This one-tick start difference is cart behaviour and cannot be
  changed without moving the pinned s3 hashes.
- The original's HUD is DOM (not in its canvas pixels); the Lila cart draws
  its glyph HUD inside the 512x384 canvas. Pixel comparison is therefore
  "original WebGL canvas vs Lila canvas including its drawn HUD".

## Measured parity (real headless Chromium, seed 7)

Measured by the `turbo_compare` leg of `scripts/test_browser_pages.sh` at
512x384 pixels (196,608 pixels per frame). The gate recomputes the pixel diff
itself from both canvases and compares it with the page's numbers.

| Step | identical pixels | diff px | max delta | mean abs delta | original state hash | Lila state hash |
|---|---|---|---|---|---|---|
| frame 0 (start) | 0.0000% (0) | 196,608 | 218 | 51.554 | `8ECCB1855B79D83B` | `8E8B0E2426FE4793` |
| frame 60 (no input) | 0.0000% (0) | 196,608 | 218 | 52.447 | `C257EB89941181BA` | `E5EE21800F67999D` |
| frame 150 (no input) | 0.0000% (0) | 196,608 | 218 | 52.002 | `FD54B951A7E9282D` | `0833112A03C59407` |
| frame 0 after Restart | 0.0000% (0) | 196,608 | 218 | 51.554 | `8ECCB1855B79D83B` | `8E8B0E2426FE4793` |
| frame 60 after real `ArrowRight` from frame 20 | 0.0000% (0) | 196,608 | 218 | 53.979 | `47EA97351029C70A` | `2F0A777949C496A9` |
| frame 61 (Step from 60) | 0.0000% (0) | 196,608 | 218 | 53.169 | `1DB6943395C98DBB` | `E683EAA9280B3618` |

HUD values read at the same steps:

| Step | original (DOM HUD) | Lila (SRAM HUD) |
|---|---|---|
| frame 0 | score 0 · speed 34 km/h · hearts 3 · coins 0 | score 0 · speed 0 · dist 0 · combo x0 · coins 0 |
| frame 60 | score 11 · speed 81 km/h · hearts 3 · coins 0 | score 57 · speed 82 · dist 20 · combo x2 · coins 3 |
| frame 150 | score 32 · speed 88 km/h · hearts 3 · coins 0 | score 78 · speed 87 · dist 56 · combo x2 · coins 3 |
| frame 60 + ArrowRight | score 11 · speed 81 km/h · hearts 3 · coins 0 | score 57 · speed 82 · dist 20 · combo x2 · coins 3 |

Restart with the same seed reproduces both frame-0 state hashes and the pixel
numbers exactly. Real `ArrowRight` input reaches both sides (original `px`
moves right; both state hashes change from the no-input frame-60 run). Step
advances both frames by one; Play runs both in lockstep and Pause stops both
on the same frame.

## Verdict: DIFF — exact parity is NOT achieved

The page never shows `MATCH (exact)` for the measured runs. It shows `DIFF`
with the numbers above.

What differs and by how much:

1. **Pixels (rendering)**: 0 of 196,608 pixels are identical on every measured
   frame; max channel delta 218; mean absolute channel delta 51.554 to 53.979.
   The original clears to `[158,217,245]` and draws with its WebGL shaders and
   camera; the Lila cart renders through the Mosaic/Canvas2D stream with its
   own camera, colours, geometry and an in-canvas HUD. Even the sky/grass
   shades differ by more than 1, so no pixel matches.
2. **State / HUD (gameplay)**: the two sides are different simulations, not
   the same code path. Speed is close (81 vs 82 km/h at frame 60, 88 vs 87 at
   frame 150) but score (11 vs 57 at frame 60, 32 vs 78 at frame 150), coins
   (0 vs 3), start behaviour (frame 0 speed 34 vs 0) and HUD fields (original
   has hearts; Lila SRAM has dist and combo) differ. State hashes use
   different state spaces and algorithms (original harness hash over the
   exported closure fields; Lila engine `lila_state_hash`), so they never
   match.
3. **What was fixed in this slice** (no golden hash moved):
   - `web/turbo_rush.html` gained an opt-in `?compare=1` manual step mode
     (no rAF loop, no autostep) with `__LILA_COMPARE__`; normal play and
     pinned frame-150 hash are unchanged.
   - the compare page harness: in-memory seeded/steppable original, identical
     512x384 canvas size on both sides, same logical input mapping to both,
     seed-mix pause-bit masking (see above), restart determinism, honest
     verdict and heat map.
   - no cart, wasm, compiler or runtime file was changed.
4. **What is left (not fixed here)**: exact state/pixel parity. The right side
   is the S3 Lila cart (`turbo_rush_s3.libyte`, the cart `web/turbo_rush.html`
   runs; it has SRAM HUD readouts and the `lila_turbo_frame` canvas), not the
   transpiled sim cart `turbo_rush_sim.libyte` used in the `lila_demo.html`
   tab. The S3 cart's scoring, coin spawning, start tick and renderer are
   pinned by `test_turbo_rush_mosaic_s3.sh` (`0x0B6BC0DFAF30037E`, PPM/WAV
   pins) and the state gate; changing them would move golden hashes, which
   this slice forbids. Rendering differences between WebGL and Mosaic are a
   separate question and are measured above, not hidden.

## Browser gate leg and sabotage

`scripts/browser_pages.mjs` leg `turbo_compare` opens
`/repo/web/turbo_compare.html` and checks: frame 0, frame 60, frame 150, frame
0 after Restart, frame 60 after real `ArrowRight`, frame 61 after Step, Play/
Pause lockstep, heat map pixels, real state hash/HUD readouts, both canvases
512x384, page pixel numbers equal the gate's independent pixel diff, and the
verdict is `DIFF` and quotes the measured numbers. It records the measured
numbers in the gate log (`MEASURED ...` lines).

Sabotage twin: the server serves `web/turbo_compare.html` with the verdict
line replaced by `const ok = true; /* SABOTAGE: fake MATCH */`. The gate first
asserts the mutated file was really served (hit count + marker), then asserts
the leg fails and the specific assertion
`verdict is DIFF and matches the measured numbers` fails. A fake `MATCH` is
therefore rejected by the gate.

NOT VERIFIED: real hardware GPU and display scaling (measurements use
SwiftShader at device pixel ratio 1), sound output (audio is off in the
harness), real mobile/touch input, and key auto-repeat.

## Part 2 — Slice A: the real transpiled cart + general browser-JS host

The Slice 19 right side (`turbo_rush_s3.libyte`) is a hand-written Lila cart.
This slice adds the real transpiled output and a general host for it.

### Provenance (reproducible build from the unmodified HTML)

```sh
scripts/build_transpiled_turbo.sh           # rebuild .lila + .libyte
scripts/build_transpiled_turbo.sh --check   # rebuild in temp, compare bytes
scripts/build_web_js_wasm.sh                # rebuild web/lila_domjs.wasm
```

`scripts/build_transpiled_turbo.sh`:
1. asserts `demo/turbo_rush/turbo_rush_source.html` is 175,236 B and sha256
   `b331a246c15f4bc316c4de04b0b63d3eb7fca8d5605aa6e6761b804be659b396`;
2. runs `node --expose-internals scripts/js_front.mjs <html> -o ... --seed-name
   "Gate Driver"` (Acorn HTML/JS frontend -> LILA, DOM_OP/js runtime);
3. `lilac ssa --verify` (225 fns, 4,693 blocks, 219,619 insts verified);
4. `lilac build` -> `turbo_rush/turbo_rush_html.libyte` (489,539 B, sha256
   `3546ad5e448c8e1c42fe4658eb6504873ce34be9a03978658d7ad15085424ef0`).
   The committed `.lila` is `turbo_rush/turbo_rush_html.lila` (1,237,566 B,
   sha256 `56446b5304eb91250e6c6f8c9ba00cad2dba18a43f9db7222659d2153ab71f39`).

`--check` was run twice on this machine and is byte-identical.

The cart needs the larger general engine profile (mem_mb=8, max_fns=512,
max_instr=400000, max_pool=65535; the cart has 225 fns and 334,369 instr code,
above the default 128 fns / 8192 instrs). The build scripts write that profile
to `runtime/src/engine_config.zig` only for the build and restore the default
config on exit.

### General browser-JS engine wasm and host (no game code)

- `runtime/src/wasm_domjs.zig` (new, general): the standard LILA wasm ABI
  (through `wasm.zig`) plus four getters over the browser-JS runtime frame:
  `lila_js_frame_ptr` (linear address of 512x384 RGB), `lila_js_frame_w`,
  `lila_js_frame_h`, `lila_js_active`. No existing runtime file changed.
- `scripts/build_web_js_wasm.sh` builds `web/lila_domjs.wasm` (1,082,263 B,
  sha256 `2781a32d9e60bafd3ba238dc3e3085822f501eb2a47212ce2c3ebece78cb1b35`)
  from that entry with the profile above; rebuild is byte-identical.
  `web/lila.wasm` and `runtime/wasm.wasm` stay byte-identical
  (`2d684f2f...`, 1,081,610 B).
- `web/js_cart.html` (new, general): loads `?cart=<path>` on `?wasm=<path>`
  (default `lila_domjs.wasm`), feeds the input word (`lila_input_set`) and
  presents the JS runtime frame on a 512x384 canvas. Input bits are the
  browser-JS runtime's DOM key bits (bit 0 ArrowLeft, 1 ArrowRight, 2 ArrowUp,
  3 ArrowDown, 4 Space, 5 w, 6 a, 7 b, 8 Enter, 9 Escape). Normal mode runs a
  60 Hz rAF loop with real keyboard events; `?compare=1` is manual step mode
  (`window.__JS_COMPARE__`: `reset`, `step(mask)`, `read`); `?frames=N` runs N
  frames and stops. No Turbo Rush names or game glue.

### Measured in Chromium (headless, SwiftShader, DPR 1)

| Check | Result |
|---|---|
| boot (cart + `web/lila_domjs.wasm`) | 512x384, `jsActive=1`, no page/console errors |
| frame 0 | frame 0, state hash `2BB15F1FDFCE3AC9`, menu scene (196,608 non-black px, 6,517 colours, 51,630 white ink px) |
| Enter bit (1<<8) at frame 1 -> frame 10 | frame 10, state hash `7E8027A99DE041DF`, race scene (sky 37,629 px, road 53,797 px, red car 830 px, HUD yellow 2,316 px, 10,576 white px, 2,364 colours) |
| ArrowRight bit (1<<1) frames 4..10 | frame 10, state hash `B8057B976E7571EB` (input reaches the transpiled cart) |
| reset + replay | frame 10 hash `7E8027A99DE041DF` again |
| live rAF loop | frames advance; real keyboard Enter + ArrowRight change the state hash |

A browser-JS frame costs about 0.36 s in software wasm on this machine
(225 interpreted functions + the software WebGL/DOM frame), so the boot gate
leg measures frame 0 -> 10; longer runs belong to the compare gate.

### Gate leg

`scripts/browser_pages.mjs` new leg `transpiled_cart` (10 checks): pins the
committed cart/.lila/wasm hashes, boots `web/js_cart.html`, checks the frame-0
menu and frame-10 race pixels, the state hashes above, input, replay and the
live rAF loop. Sabotage twin: the served `web/js_cart.html` gets an empty
frame copy (`new Uint8Array(ex.memory.buffer, ptr, 0)`); the gate asserts the
mutation landed (served 2x + marker) and that
`transpiled cart: frame 0 canvas is the real menu scene` fails.

### What is still missing after Slice A

- The compare page right side still points at `web/turbo_rush.html?compare=1`
  / `turbo_rush_s3.libyte`. Slice B switches the default to the transpiled
  cart (`web/js_cart.html?compare=1&cart=../turbo_rush/turbo_rush_html.libyte`),
  maps the same logical input to both, and keeps the S3 choice as a selector.
- Seed/input parity, HUD readouts from the transpiled side, and every
  state/pixel gap are measured and fixed in the next slices.
- NOT VERIFIED: hardware GPU, display scaling, sound (the browser-JS runtime
  has no audio output in this host), touch input, real mobile.

## Part 2 — Slice B: the real transpiled cart on the compare page, shared input/seed map, measured parity

### What changed

- **Default right side** is now the transpiled cart:
  `web/turbo_compare.html` points the existing right iframe at
  `web/js_cart.html?compare=1&cart=../turbo_rush/turbo_rush_html.libyte`
  (the Slice A host + `web/lila_domjs.wasm` + committed cart from the
  unmodified HTML). No second compare page. `?right=s3` selects the old
  hand-written S3 baseline (`turbo_rush.html?compare=1` /
  `turbo_rush_s3.libyte`); the S3 pins are untouched and the selector still
  reaches the manual step mode.
- **One shared mapping table**: `web/turbo_compare_map.json` maps each
  logical action to the original's DOM key, the transpiled cart's input-word
  bit and the S3 bit, plus browser key code -> logical action and the RNG
  convention. The page fetches this file; the Playwright gate reads the same
  file (and the `transpiled_compare` sabotage mutates it). No per-side input
  bits live in the page or the gate.
  | Logical action | Original key | Transpiled bit | S3 bit |
  |---|---|---|---|
  | start | Enter | 8 | 3 |
  | restart | Enter | 8 | 3 |
  | left | ArrowLeft | 0 | 0 |
  | right | ArrowRight | 1 | 1 |
  | space (boost) | `" "` | 4 | 2 |
  | pause | p | 9 | 4 |
  | step | (transport: one tick) | — | — |
- **Seed mapping (mechanical, same RNG both sides)**: the transpiled
  browser-JS runtime (`runtime/src/dom_js.zig`) starts its xorshift32
  `Math.random` at `0x1234567` during cart init, and at tick 1 sets
  `state = 0x9E3779B9 ^ frame0InputWord`. The compare page puts seed N's
  runner mix (`truncate(N * 0x9E3779B97F4A7C15)`, masked `0xFFFFFC00`) into
  the free input bits 10..31 of the frame-0 word (bits 0..9 stay DOM key
  bits); the original's `Math.random` shim is the same xorshift32 (init state
  `0x1234567`) and is reset with `__ORIG_RESET_RNG__(word0)` to
  `0x9E3779B9 ^ word0` before `startGame()` at frame 0. Seed 7 gives word0
  `0x7B096500` (RNG state `0xE53E1CB9`) and reproduces the original's Slice 19
  hashes exactly. The S3 baseline keeps the Slice 19 mulberry32/XOR-mix
  convention. Frame 0 also carries the logical `start` bit (transpiled bit 8
  = Enter; original receives Enter).
- **Driver-name parity**: `scripts/build_transpiled_turbo.sh` now builds the
  cart with `--seed-name "COMPARE"` (same literal the harness puts in the
  original's name input), so both HUDs show `COMPARE`.
- **DOM readouts (general runtime exports, no game names)**: `dom_js.zig`
  adds `domTextById` and `domClassCount` (walks from every id-registered DOM
  root so dynamically created children count — this fixed `hearts` reading
  0); `wasm_domjs.zig` exports `lila_js_dom_text` and
  `lila_js_dom_class_count`; `web/js_cart.html` exposes general
  `domText(id)` / `domClassCount(cls, excl)` helpers. Rebuilt
  `web/lila_domjs.wasm` = 1,083,262 B, sha256
  `ca7527712ca5d3787b5a03a35a6d13fe8187dbb073dd1c9daf8f883cbc15805d`
  (default `web/lila.wasm` rebuild is still byte-identical
  `2d684f2f...`). Cart rebuilt with `--seed-name "COMPARE"`:
  `turbo_rush_html.libyte` 489,520 B sha256 `84179751...`,
  `turbo_rush_html.lila` 1,237,535 B sha256 `970bc90f...`.
  The source HTML is unchanged (175,236 B, sha256 `b331a246...`).
- **Stepped advance cost**: `goTo(n)` runs intermediate ticks without the
  per-frame pixel diff/render; only the target frame (and a single Step)
  pays for hashes, HUD readouts, pixel diff and render. A transpiled frame
  costs ~0.27–0.30 s in headless Chromium here.
- **Readouts/verdict**: the right HUD is read from the transpiled DOM
  (`#score`, `#speedVal`, `#coinCount`, class `heart` not `lost`); S3 uses
  its SRAM HUD as before. Verdict `MATCH (exact)` requires 100% equal pixels,
  max delta 0 and equal compared HUD values (frame, score, speed, coins, and
  hearts when the right side reports them). All measured runs are `DIFF`.

### Measured parity in Chromium (headless, SwiftShader, DPR 1, seed 7, 512x384 = 196,608 px)

Measured by the `turbo_compare` leg of `scripts/test_browser_pages.sh`
(`right=transpiled`); the gate recomputes the pixel diff independently and
the numbers equal the page's.

| Step | identical pixels | diff px | max delta | mean abs delta | original hash | transpiled hash | original HUD (score/speed/hearts/coins) | transpiled HUD |
|---|---|---|---|---|---|---|---|---|
| frame 0 (start) | 21.2357% (41,751) | 154,857 | 229 | 19.212 | `8ECCB1855B79D83B` | `386B3CFEED2F32F7` | 0 / 34 / 3 / 0 | 0 / 34 / 3 / 0 |
| frame 60 | 21.2794% (41,837) | 154,771 | 229 | 19.531 | `C257EB89941181BA` | `B43BB41C2DB979B9` | 11 / 81 / 3 / 0 | 11 / 81 / 3 / 0 |
| frame 150 | 21.2748% (41,828) | 154,780 | 229 | 19.703 | `FD54B951A7E9282D` | `B1071EA06661572B` | 32 / 88 / 3 / 0 | 32 / 88 / 3 / 0 |
| frame 0 after Restart | 21.2357% (41,751) | 154,857 | 229 | 19.212 | `8ECCB1855B79D83B` | `386B3CFEED2F32F7` | 0 / 34 / 3 / 0 | 0 / 34 / 3 / 0 |
| frame 60 after real `ArrowRight` from frame 20 | 21.2250% (41,730) | 154,878 | 229 | 19.055 | `47EA97351029C70A` | `47F3C38F8870EB97` | 11 / 81 / 3 / 0 | 11 / 81 / 3 / 0 |
| frame 61 after one Step | 21.2102% (41,701) | 154,907 | 229 | 18.995 | `1DB6943395C98DBB` | `8D59CD98139B34AC` | 11 / 81 / 3 / 0 | 11 / 81 / 3 / 0 |

- **HUD values and frame numbers are equal on both sides at every measured
  point** (score, speed, hearts, coins), and Restart reproduces both frame-0
  hashes and the pixel numbers exactly.
- Real `ArrowRight` (mapped through the shared table: original key
  `ArrowRight`, transpiled bit 1) reaches both sides: original `px` moves to
  5.3 and both hashes change from the no-input frame-60 run. The
  `transpiled_compare` leg additionally checks the transpiled canvas pixels
  change under the mapped key (frame 12: input `right`, HUD 1/53/3/0 on both
  sides, identical 21.1924%, diff 154,942 px, max delta 229; no-input frame 12:
  identical 21.1477%, diff 155,030 px, hashes `A9B21753521988AB` /
  `22EABC5B341B9D0A`).
- `?right=s3` baseline still runs `turbo_rush.html?compare=1`: frame 0
  original hash `8ECCB1855B79D83B`, HUD 0/34/3/0, S3 HUD score 0 speed 0.

### What still differs and why (honest list)

1. **Pixels: ~21.2% identical, diff ~154.8k px, max delta 229, mean abs
   delta ~19.0–19.7 so far.** The gameplay pixels (road, sky, car, traffic,
   HUD text shapes) are visibly the same scene, but not identical:
   - original draws with its WebGL shader programs (SwiftShader/ANGLE);
   - transpiled draws the same JavaScript calls through the browser-JS
     runtime's software WebGL/canvas raster path (`dom_js.zig`), so edge
     anti-aliasing, gradients/bloom/soft shadows, exact colour blending and
     rounding differ;
   - the original HUD (score, hearts, name plate, speed pill, boost button,
     HOLD labels, checkered page frame) is DOM outside the canvas; the
     transpiled runtime composites its DOM HUD into the 512x384 canvas, so
     those pixels differ structurally (the diff heat map is brightest on HUD
     shapes and soft shadows);
   - glyph rasterization differs (browser fonts on the left vs the runtime's
     glyph renderer in canvas on the right).
2. **State hashes never equal**: they are different state spaces (original
   harness FNV-1a over the exported closure fields; transpiled
   `lila_state_hash()` over its memory). The equal HUD/frame values at all
   six measured points are the honest gameplay-parity signal; hashes differ
   by definition, not because the simulation diverged.
3. **Not fixed here (would need renderer/shader parity work)**: exact
   pixel-for-pixel rendering parity between Chromium WebGL and the browser-JS
   software raster path, and moving the transpiled DOM HUD out of the canvas.
   No golden hash was moved, no existing gate assertion was edited or
   weakened, and the original HTML was not touched.

### Gate legs and sabotage

- `turbo_compare` (updated, default right = transpiled): checks the default
  right source is `js_cart.html?compare=1&cart=../turbo_rush/turbo_rush_html.libyte`;
  frames 0, 60, 150, Restart, real `ArrowRight` 20→60, Step 61, Play/Pause
  lockstep, heat map, real hashes/HUD (with hearts), independent pixel diff
  equals the page's, verdict is `DIFF` and quotes the numbers, and
  `?right=s3` reaches the manual-step S3 baseline with original hash
  `8ECCB1855B79D83B`. Records every point as a `MEASURED ...` line. Sabotage
  unchanged: fake `MATCH` in the served page must fail the verdict assertion.
- `transpiled_compare` (new, short ~25 s): pins the shared map entries
  (start/right/left/space and RNG constants), checks the page loaded the
  shared map file, frame 0 and frame 12 HUD equality, frame-12 `DIFF` verdict
  and numbers, Restart determinism, real `ArrowRight` through the map key
  reaching both sides, transpiled canvas pixels changing under the mapped
  key, and one Step (12 → 13). Sabotage twin: the served
  `web/turbo_compare_map.json` changes the `right` action's transpiled bit
  from 1 to 14 (a wrong input bit); the gate asserts the mutation landed
  (served + marker) and that
  `transpiled compare: transpiled canvas pixels change under the mapped ArrowRight key (steering reaches the cart)`
  fails.

## Part 2 — Slice C: per-frame WebGL call-stream proof

Both sides still draw through different rasterizers, so before any renderer
work the question is whether the DRAW CALLS are identical. Slice C traces
every WebGL call on both sides into one canonical record shape and diffs the
streams per frame.

### Tracers

- **Original side (page-level only, HTML untouched):** the compare page's
  `origShim` (already injected before the game script) wraps
  `HTMLCanvasElement.prototype.getContext` and returns a Proxy around the real
  WebGL context when mode is `transpiled`. Every method call is logged with
  the real return value. Exposes `window.__GLTRACE__` = `{enabled, count(),
  digest(), digestHex(), text(), records(), nextFrame()}`. Unknown methods are
  recorded as `{"m":name,"unknown":true,...}` so a method that exists on one
  side only is a finding, not a silent skip.
- **Transpiled side (runtime only, no game code):** `DOMJS_TRACE` knob
  (default off) in `runtime/src/dom_gl.zig`; hooks are called from
  `dom_js.biGL` after each real GL call. Records go to OutArena `.gltrace`
  (outside `c.mem`, outside the state hash). `wasm_domjs.zig` exports
  `lila_js_gltrace_enabled/frame_reset/count/digest/ptr/len`; `js_cart.html`
  exposes `glTrace()`/`glTraceNext()` and reports `glTrace`/`glCalls`/`glDigest`
  in `readState()`. `scripts/build_web_js_wasm.sh --trace
  web/lila_domjs_trace.wasm` builds the traced wasm; the knob-off
  `web/lila_domjs.wasm` carries no trace code. Record shape and digest:
  `docs/SLICE6_JS_ABI.md`.
- **Compare page:** `__COMPARE__.metrics().calls` and
  `__COMPARE__.callStream("original"|"transpiled")` (whole frame as JSON:
  records, text, count, digest); new panel "GL CALL STREAM" shows verdict,
  counts, frame digests and first divergent record.

### Per-frame call-diff table (headless Chromium, seed 7, shared map, frames 0/60/150)

Verdict rule: `CALLS-MATCH` only when call counts and every record are equal;
otherwise `CALLS-DIFF` with the first divergent record (index, side, method,
args).

| Frame | original calls | transpiled calls | identical records (prefix) | first divergence | original digest | transpiled digest | verdict |
|---|---|---|---|---|---|---|---|
| 0 | 947 | 947 | 75 | #75 both `bufferData` target 34962 usage 35044 bytes 1680 fnv `9b00bc75` vs `bd5cb24d` | `a88828e3` | `6087dd67` | `CALLS-DIFF` |
| 60 | 760 | 760 | 2 | #2 both `uniformMatrix4fv` loc `u:uProj` transpose false bytes `e3fa9a3f…` vs `e2fa9a3f…` | `fa88536d` | `e65d1433` | `CALLS-DIFF` |
| 150 | 749 | 749 | 2 | #2 both `uniformMatrix4fv` loc `u:uProj` transpose false bytes `0427973f…` vs `0327973f…` | `84240701` | `d4a1e4a0` | `CALLS-DIFF` |

What is identical on all three frames: call counts (947/760/749), every
WebGL method name at the same index (no missing/extra method), every
non-float argument (handles, locations, targets, usage, sizes, counts,
modes, offsets, transpose flags, clear masks, viewport), `clear`, shader
source byte-for-byte (frame 0 init), draw granularity (one `drawElements` per
draw on both sides), and no `unknown` methods.

What differs — only float payload values:

| Frame | differing records | `bufferData` (f32 vertex buffers) | `uniformMatrix4fv` | `uniform3fv` (`u:uColor`) | structural diffs |
|---|---|---|---|---|---|
| 0 | 199 | 18 of 21 float buffers (42 `bufferData` total; all 21 index buffers and 3 float buffers equal) | 175 (465 floats) | 6 (10 floats, max 1 ULP) | 0 |
| 60 | 204 | 0 | 198 (631 floats) | 6 (10 floats, max 1 ULP) | 0 |
| 150 | 214 | 0 | 208 (808 floats) | 6 (10 floats, max 1 ULP) | 0 |

Root cause: the original game computes in JS `double` and WebGL converts each
argument to f32; the transpiled runtime computes the whole simulation in f32
(`ffast` polynomials for `sin`/`cos`, f32 matrix math) and sends those bits.
Evidence: matrices differ mostly by 1–5 ULP; 44 values per frame are
near-zero cancellation residue (e.g. rotation matrix translational terms:
original double cancellation ~1e-18, f32 pipeline ~1e-8 — still visually
zero, sign differs); `u:uColor` differs by 1 ULP; vertex buffers built with
`Math.cos`/`Math.sin` (cylinders, wheels, stars, wedges) differ in low bits.
This is NOT an argument-order / layout / missing-call divergence, and fixing
it would need f64 arithmetic in the browser-JS runtime (or another numeric
model) — out of scope for this slice and reported honestly; no diff is
papered over.

### Divergences fixed in this slice (with record evidence)

1. **`getUniformLocation` returned a location for uniforms not declared by
   the program's shaders** (`runtime/src/dom_gl.zig`). Frame 0 records
   #36/#38/#39/#48: original `{"m":"getUniformLocation","p":1,
   "name":"uPlayerPos"|"uTShad[0]"|"uPShad","ret":null}` and
   `{"m":"getUniformLocation","p":2,"name":"uLight","ret":null}` vs
   transpiled `ret:"u:<name>"`. Real WebGL returns `null` for a uniform not
   active in that program (the world FS does not declare `uTShad`/`uPShad`/
   `uPlayerPos`; the car FS does not declare `uLight`). Fixed by checking the
   linked program's attached shader uniform hashes (`vs.unif_hash` /
   `fs.unif_hash`) before handing out a slot; inactive names now return -1
   (null), active ones still map to the same named slot. Effect: the four
   records now match; shader-source records match too. Side effect: the
   transpiled JS heap state changed because the game stores those location
   numbers (`u.player`, `ug.tshad`, ...), so transpiled state hashes moved
   (`frames 0/60/150`: `213F8BFBC26B3D21` / `16B3BF7FC3BE2843` /
   `A4610793CF9CFABE`; standalone cart pins `BF6D1926E685904B` /
   `9BAAEE87D5BAD65B` / `DECCF8FE70EC5D87`), while HUD values and ALL pixel
   numbers are unchanged from Slice B (identical 21.2357% / 21.2794% /
   21.2748%, diff 154,857 / 154,771 / 154,780 px, max delta 229, mean abs
   19.212 / 19.531 / 19.703).
2. **Original-side tracer byte hashing** (not a GL divergence, a tracer bug):
   the page tracer used JS UTF-16 `.length`/code units for shader source and
   info logs, while the runtime stores UTF-8 bytes; the VS contains an em
   dash (U+2014, 3 UTF-8 bytes, 1 UTF-16 unit), so frame 0 record #2 read
   `len:667 fnv:96ebdd7a` vs `len:669 fnv:d5fd9ccc` for identical text. The
   tracer now hashes UTF-8 bytes through `TextEncoder` (and the frame digest
   hashes UTF-8 line bytes too). After the fix record #2 matches; the
   remaining divergence moved to record #75 (`bufferData` float payload).
3. **No other mechanical divergence**: no missing uniforms, argument order,
   matrix layout, dropped clear, draw granularity or shader-text difference
   remains — the trace proves all of those are equal.

### Gate leg and sabotage

`transpiled_calls` in `scripts/test_browser_pages.mjs` (frames 0/60/150,
seed/input from `web/turbo_compare_map.json`): pins the trace wasm hash; reads
both sides' counts, digests and whole-frame JSON streams; independently
recomputes FNV-1a-32 over each stream, the prefix match count and the first
divergent record; asserts they equal the page's numbers; asserts call counts
and method sequence are equal and that the ONLY differing records are float
payload values; checks the record shape (4 `shaderSource` with full text on
first sight of each of the 3 sources, 1 repeated shaderSource with len+fnv only, 42 `bufferData`, `clear`, 4 `createShader`, >50 `drawElements`);
HUD equality; and the pinned measured table above. Prints one `MEASURED calls
frame N: ...` line per frame.

Sabotage twin: the server serves `web/js_cart.html` with `glTrace()`'s text
corrupted on the transpiled side only (`"kind":35633` -> `"kind":35632`, one
record value changed). The gate asserts the mutation landed (served 1x +
marker) and the leg fails on the expected assertion `transpiled calls frame 0:
first divergence is the measured #75 (both) bufferData` — the first
divergence moves to index #0 (both) `createShader` with the corrupted kind,
proving the diff detects a single changed value at the expected index. (With
the base stream already `CALLS-DIFF` on float values, the sabotage cannot
literal-flip `CALLS-MATCH` to `CALLS-DIFF`; it flips the first-divergence
index to the injected record and kills the pinned assertion.)

Old table note: the Slice B table above keeps its original measured transpiled
state hashes for history; after the Slice C `getUniformLocation` fix the
transpiled state hashes moved as listed in "Divergences fixed", pixels and HUD
values did not.

---

## Part 2 — Slice D: real WebGL context on the transpiled side (canvas pixel parity)

Slice C left the call stream equal in structure with float payload differences,
and the software raster therefore stayed at ~21.3% identical pixels. Slice D
routes the cart's WebGL calls to a real browser WebGL context behind the same
call boundary, so both sides rasterize with the same SwiftShader/ANGLE
rasteriser. The cart source, transpiler output and original HTML are untouched;
the default software path (`?gl=soft`) and all existing pins are unchanged.

### Boundary and host bridge

- Build knob `DOMJS_GLREAL` (`runtime/src/engine_config.zig`, default false;
  `scripts/engine_profiles.sh` `domjs_glreal`) and
  `scripts/build_web_js_wasm.sh --glreal` produce `web/lila_domjs_glreal.wasm`
  on demand (1,085,756 B; imports `env.lila_gl_bridge`, export
  `lila_js_glreal_set`). The committed `web/lila_domjs.wasm` (trace off) stays
  the default and is not rebuilt or changed (`9ae3d23d...`, 1,083,917 B).
  Both `web/lila_domjs_trace.wasm` and `web/lila_domjs_glreal.wasm` are built
  by `scripts/test_browser_pages.sh` before the browser gate runs and are
  gitignored.
- `runtime/src/dom_js.zig` `biGL`: when the real build is loaded and the host
  calls `lila_js_glreal_set(1)`, every WebGL op forwards through one bridge
  import (`env.lila_gl_bridge(op, a, b, c, d, e, f)`, 33 ops) instead of the
  software raster. Strings and byte arrays are read by the bridge from wasm
  memory at call time; shader source is the cart's GLSL text (`gl_srcbuf`);
  compile/link status, info logs, attrib locations and uniform-location
  null/non-null come from the real driver; shader/program/buffer serials and
  buffer ids come from the software path. Uniform locations use one bridge
  handle per (program, name): software shares one slot per uniform name across
  programs, and reusing that handle for two programs makes WebGL ignore the
  first program's uniforms (this was found while bringing the real context up:
  car, mountains and trees were missing until the fix).
- `web/js_cart.html?gl=real` creates `canvas.getContext('webgl2', attrs)` with
  fallback `webgl`, `attrs = { alpha: true, antialias: true,
  preserveDrawingBuffer: true, powerPreference: 'high-performance' }` (same
  size 512×384, same attributes as the original side with a stable drawing
  buffer). It skips the 2D frame copy, so the canvas holds pure GL output and
  the in-canvas DOM overlay is off; HUD numbers remain DOM values read through
  `domText`/`domClassCount`. `web/js_cart.html?gl=soft` and no-param remain
  the 2D software present path. `web/turbo_compare.html?gl=real` loads the real
  wasm in the right iframe.

### Measured canvas pixels (seed 7, frames 0/60/150, canvas-only, overlay off)

| Frame | identical pixels | diff px | max delta | mean abs | pinned floor |
|---|---|---|---|---|---|
| 0 | 100.0000% (196,608) | 0 | 0 | 0.0000 | 100% |
| 60 | 100.0000% (196,608) | 0 | 0 | 0.0000 | 100% |
| 150 | 100.0000% (196,608) | 0 | 0 | 0.0000 | 100% |

HUD DOM values equal on all frames (`score 0/11/32`, `speed 34/81/88`,
`hearts 3`, `coins 0`). All three frames boot on the real context
(`"lilaGlReal":true`) and are byte-exact canvas parity. Slice E1 promotion of
transform/matrix accumulator chains in the browser-JS lowering to f64 values
(rounded to f32 at the WebGL sinks, with F64_SIN/F64_COS and the f64 clock
bridge) removed the previous frame-150 off-by-one traffic frame and the
`uModel` drift. Software state pins moved with the E1 cart: frame 0
`CB5E158A1F381F8F`, frame 10 `82C5BD405D755F97`, ArrowRight frame 10
`CE76FCBCB39B656D` (was `BF6D1926E685904B` / `9BAAEE87D5BAD65B` /
`DECCF8FE70EC5D87`).

### Two-part call verdict (`transpiled_calls`)

(a) `STRUCT-MATCH` asserted: equal call counts per frame (947/947, 760/760,
749/749), same method at every index, same order, every non-float argument,
shader source bytes, draw granularity, no unknown methods — passes on all 3
frames (0 structural diffs).

(b) Float budget at field magnitude scale (ULP unit = 1 ULP of the field's
largest |component| in both records; each component charged |a-b|/unit; count
over 1 ULP and raw element ULP are reported):

Strict budget (every float field including `uModel` <= 8 ULP; no exception):

| Frame | overall max ULP (field) | overall over 1 | `uModel` max ULP | `uModel` over 1 | `uColor` max / over 1 | `uProj` max / over 1 | `uView` max / over 1 | bufferData fnv diffs |
|---|---|---|---|---|---|---|---|---|
| 0 | 1.000 (`uColor`) | 0 | 0.286 | 0 | 1.000 / 0 | 0.500 / 0 | 0.063 / 0 | 18 |
| 60 | 2.000 (`uModel`) | 1 | 2.000 | 1 | 1.000 / 0 | 1.000 / 0 | 0.750 / 0 | 0 |
| 150 | 8.000 (`uModel`) | 3 | 8.000 | 1 | 1.000 / 0 | 1.000 / 0 | 5.000 / 2 | 0 |

All other float fields (`uFog x/y`, `uFogC x/y/z`, `uLight x/y/z`, `uPShad x`,
`uPlayerPos x/y/z`, `uStretch x`, `uTShad[0]`) measured 0.000 ULP and 0 over 1
on all three frames. Raw element ULP and `bufferData` fnv diffs are still
reported separately; `bufferData` payloads are fnv-only and the 18 frame-0
payload diffs cannot be ULP-decoded from the stream. Measured necessity of
f64 trig: without F64_SIN/F64_COS `uModel` frame 150 reaches 32.75 ULP (> 8);
with them every field is <= 8 ULP.

### Gate leg, pins and sabotages

- `transpiled_pixels_real` opens `/repo/web/turbo_compare.html?gl=real` and at
  frames 0/60/150 asserts the right canvas draws on the real context
  (`lilaGlReal === true`), HUD numbers equal, and identical pixel fraction at
  or above the pinned floor (100 / 100 / 100%), logging `MEASURED
  transpiled pixels real frame N` with identical %, diff px, max delta, mean
  abs.
- `transpiled_calls` no longer pins a committed trace wasm sha; it asserts the
  on-demand trace module (not the default wasm) and its two-part verdict.
  Strict budget: every float field including `uModel` <= 8 ULP. Sabotage jobs:
  structural = served `web/js_cart.html` drops the last `drawElements` record
  from the transpiled trace text (landed 1x, failed `STRUCT-MATCH`); float =
  served `web/js_cart.html` adds 1e-3 to the first `uniformMatrix4fv` element
  in the transpiled trace text (landed 1x, failed the `float budget`
  assertion); f32chain = temp cart rebuilt through the real js_front + lilac
  pipeline with `JS_FRONT_SABOTAGE_F32_CHAIN=wheelSpin` forced back to f32
  (body differs from committed cart, landed; `uModel` reaches 99.8125 ULP at
  frame 60 and fails the budget).
- `transpiled_pixels_real` sabotage: served `web/js_cart.html` bridge defers
  the last draw of each frame and drops it at the next clear (landed 1x);
  frame 0 identical pixels fall to 94.2413% (< 100% floor) and all three floor
  assertions fail.
- The browser gate now supports extra sabotage jobs per leg: 14 legs, 16
  sabotage jobs.
