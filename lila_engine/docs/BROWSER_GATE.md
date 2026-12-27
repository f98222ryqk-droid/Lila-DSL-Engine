# Real-browser gate (Playwright Chromium)

`scripts/test_browser_pages.sh` opens every web page and an exported web
bundle in real headless Chromium. It is the first gate that runs the pages in
a browser instead of a Node synthetic DOM.

## What the gate does

1. Runs `lilac export demo/micro.lila --target web --title "Browser Gate Micro"`
   into a temp dir (5 files: `index.html`, `loader.js`, `game.wasm`,
   `manifest.json`, `README.txt`).
2. Starts a local HTTP server (never `file://`) serving `/web/` (repo `web/`),
   `/export/` (the exported bundle) and `/repo/` (old demo pages). External
   URLs (the Google Fonts link in the old Turbo Rush page) get an empty local
   response, so the gate is offline-safe.
3. Opens each page in a fresh Playwright context. Any page error, any
   `console.error` or any HTTP status >= 400 fails the leg.
4. Asserts real behaviour with real pointer, wheel, keyboard and clipboard
   input, including canvas pixel samples (2D `getImageData`, and a pure-JS PNG
   decoder for WebGL element screenshots and full-page screenshots).
5. Anti-vacuous sabotage: for every leg the server swaps in a mutated copy of
   one served file (bad element id or broken call). The script first asserts
   the mutation exists in the file and that the mutated bytes were really
   served to the browser (server hit count and marker), then asserts the same
   leg FAILS on it. A leg whose sabotage does not land, or that still passes
   under sabotage, fails the gate.

Exit code 0 only when every normal leg passes and every sabotage leg lands and
is killed. The script prints `LEG <name>: PASS n FAIL m SKIP k` for every leg
and one `BROWSER PAGES GATE: PASS|FAIL` line.

## Pages and legs

| Leg | Page | Main assertions |
|---|---|---|
| `index` | `web/index.html?game=turbo_rush_s3.libyte` | HUD frame advances, zero dropped/denied calls, 512x512 canvas scene non-blank (1000+ colours), keyboard input keeps the loop alive |
| `turbo_rush_frozen` | `web/turbo_rush.html?auto=1&frame=150` | `__LILA_DEMO__` ready, frame 150, framesRun 151, seed 7, rows written, state hash `0x4A529B660BDE761B` (native pin), canvas 512x384 scene non-blank/not white, HUD shows 150, second load gives the same hash |
| `turbo_rush_live` | `web/turbo_rush.html` | rAF loop runs, real `KeyX` starts the race and changes the state hash, canvas frames differ |
| `ui_preview` | `web/ui_preview.html` | backing = round(CSS x DPR) at DPR 1 and DPR 2, 4:3 CSS aspect, select open/close pointer toggle, tabs/slider click, wheel over scroll, drag inside scroll, short real Tab taps move focus (order + Shift+Tab back), text click + typing, Tab leaves text control, clipboard round-trip, viewport resize refits backing and click mapping |
| `editor_app` | `web/editor_app.html` | 64x48 panel frame scaled to fill the backing store, viewport non-blank, Pause freezes, Ctrl+S exports TOML without moving the tree selection, Escape removes the selection overlay (pixel diff), tree click moves the gizmo, panel click focuses the canvas, pointer capture on axis drag (down/move/up), real X drag 32->40, drag keeps tracking outside the canvas, Ctrl+Z / Ctrl+Shift+Z undo/redo, real Alt-held drag snaps to exact 44.25, real Y and Z axis drags, **selected X/Y/Z axis tips and mid-lines render pure red `[255,0,0]`, green `[0,255,0]` and blue `[0,0,255]` (each main channel >= 200, the other two <= 60) and the three colours differ by >= 300 in L1**, inspector value box text focus + typed `41,32,0`, W/S/Escape, timeline Step/Overlay, timeline bar is one visible ordered non-overlapping row, focused range inputs own their arrow keys (timeline + material, swatch colour changes), Copy puts the saved TOML on the clipboard |
| `editor` | `web/editor.html` | boots and status `running`, `#console` shows `engine booted: wasm abi 7`, WebGL `#screenGL` visible (`#screen` hidden), real rendered WebGL pixels via element screenshot + PNG decode, five side tabs switch distinct panel text, source textarea focus, Ctrl+F find bar (count, focus stays in find box while selecting, Enter jumps to next match without editing the source, Escape closes and returns focus), F1 reference from the source editor and from its filter, Escape closes it, F1 toggles, source edit + Ctrl+Enter hot-swap, WebGL still renders after the swap, share button copies a `#s=` link to the clipboard |
| `export_bundle` | `/export/index.html` | title from `--title`, loader logs `LILA micro build ... abi 7`, 512x512 canvas non-blank, frames animate, keyboard input accepted |
| `turbo_rush_source` | `demo/turbo_rush/turbo_rush_source.html` | title, full-screen canvas, menu screenshot non-blank/colourful, START with a driver name starts the race and hides the menu, the running game animates |
| `lila_demo` | `turbo_rush/lila_demo.html` | Play tab iframe loads the old WebGL game, Lila tab boots the engine (`running frame N`), non-blank 512x384 canvas, frames advance, zero dropped/denied calls, no HTTP 404 |
| `transpiled_cart` | `web/js_cart.html?cart=../turbo_rush/turbo_rush_html.libyte&compare=1` | Pinned cart `.libyte` `0c6058ae...` (543,941 B), `.lila` `fd4d2404...` (1,370,875 B), `web/lila_domjs.wasm` `fc9fc5e7...` (1,087,366 B); boots on the general browser-JS host (512x384, `jsActive=1`); frame 0 menu hash `5EC091A48C71B084` with real menu pixels; Enter at frame 1 -> frame 10 race hash `BABCFE71699110CD`; ArrowRight (bit 1) frames 4..10 -> `216C0381F06DBEEE`; reset + replay reproduces; live rAF loop advances with real Enter + ArrowRight; sabotage empties the frame copy in served `web/js_cart.html` and must fail the frame-0 menu scene assertion |
| `turbo_compare` | `web/turbo_compare.html` (default right = transpiled; `?right=s3` = S3 baseline) | Right side defaults to `js_cart.html?compare=1&cart=../turbo_rush/turbo_rush_html.libyte`; both sides boot at frame 0 (seed 7); frame 0, 60, 150, restart, real `ArrowRight` from frame 20 to 60, Step 61 and Play/Pause lockstep; both 512x384; state hashes + HUD readouts (score/speed/hearts/coins) real; page pixel numbers equal the gate's independent 512x384 pixel diff; verdict is `DIFF` and quotes the measured numbers; heat map draws differing pixels; `?right=s3` still reaches `turbo_rush.html?compare=1` with original hash `8ECCB1855B79D83B`; sabotage replaces the verdict with a fake `MATCH` and must fail the verdict assertion |
| `transpiled_compare` | `web/turbo_compare.html` (short, shared map) | Pins the shared `web/turbo_compare_map.json` actions/RNG constants; page loaded the shared map; frame 0 and frame 12 HUD values equal on both sides (score/speed/hearts/coins); frame 12 `DIFF` verdict quotes the numbers; Restart deterministic; real `ArrowRight` via the map's original key changes the original state and the transpiled canvas pixels; one Step (12 -> 13); sabotage changes the `right` transpiled bit 1 -> 14 in the served map and must fail the mapped-ArrowRight canvas assertion |

## What ran on the cloud machine

- Playwright 1.49.1 with Chromium 131 headless shell. The run needs the
  Chromium shared libraries and a fontconfig file; on the cloud machine these
  are extracted without root into `$HOME/sysroot` and exported through
  `$HOME/.lila_browser_env` (sourced by the gate if present).
- Chromium ran WebAssembly and WebGL2 through ANGLE/SwiftShader (software).
- Local HTTP gives a secure context: `navigator.clipboard` write/read works
  with `clipboard-read`/`clipboard-write` granted to the context.
- No sound card: audio is created and the game loop runs; sound output itself
  is NOT VERIFIED.
- No GPU: WebGL runs on SwiftShader; hardware GPU rendering and real display
  scaling are NOT VERIFIED.
- Real gamepad and touch hardware are NOT VERIFIED (the UI does not need them
  for this gate).
- Key auto-repeat, IME text input, screen readers, real mobile browsers and
  the Google Fonts rendering of the old Turbo Rush page are NOT VERIFIED
  (external requests are answered locally with empty bodies).

## How to run

```
scripts/test_browser_pages.sh                 # full gate (needs ~3 min)
scripts/test_browser_pages.sh --only editor   # one leg (+ its sabotage twin)
```

Requirements:

- Node.js and Playwright with Chromium:
  `mkdir -p ~/browser && cd ~/browser && npm i playwright@1.49.1 && npx playwright install chromium`
  The script looks for Playwright in `$LILA_PLAYWRIGHT_DIR`,
  `~/browser/node_modules`, `$ROOT/node_modules`, `$ROOT/../node_modules`.
- Built compiler: `compiler/target/release/lilac`.
- Optional `$HOME/.lila_browser_env` (or `$LILA_BROWSER_ENV`) with
  `LD_LIBRARY_PATH` / `FONTCONFIG_FILE` when the machine lacks the Chromium
  system libraries or fonts.

Screenshots of each page are written to `$OUT/shots` under the gate temp dir
(`/tmp/browser_pages_gate/shots` by default).

## Browser-found bugs fixed in this slice

1. `web/ui_host.js`: a focused DOM form control (range, button, select,
   textarea) lost its keys because the window `keydown` handler called
   `preventDefault` and fed the game pool. Such targets are now ignored by the
   UI layer; a pointerdown on the canvas explicitly focuses it so later keys
   reach the game again.
2. `web/ui_host.js`: key presses shorter than one frame were dropped (raw
   state was sampled at frame time). Down bits are now latched until at least
   one `pollInput()` write, then a pending release is applied.
3. `web/editor_host.js`: `paintPanel()` drew the 64x48 UI frame unscaled in
   the top-left corner of the panel canvas. It now scales through a 64x48
   scratch canvas with smoothing off (the Node mock keeps `putImageData`).
4. `web/editor.html`: F1 reference help and Escape-close were unreachable
   while the source editor, find box or reference filter had focus; both are
   now handled before the text-field early return.
5. `web/editor.html`: find-as-you-type stole focus from the find box into the
   source, so Enter in the find box inserted a newline and could corrupt the
   source. Search now keeps focus in the find box while it selects the match.
6. `demo/editor_kit.lila` (rebuilt `web/editor_kit.libyte`): Ctrl+S also fired
   the unmodified `S` tree-step action and moved the selection. The tree-step
   now ignores `S` while `editor_save` is pressed.
7. `turbo_rush/lila_demo.html`: the Play iframe and the lazy Lila boot fetched
   `turbo-rush.html`, `lila.wasm` and `lilac.wasm` relative to `turbo_rush/`
   (404). They now point to `../demo/turbo_rush/turbo_rush_source.html` and
   `../web/{lila,lilac}.wasm`.

## Gizmo colours (fixed in Slice 18)

The cart draws the gizmo inside the Mosaic scene, where the default night-sky
depth fog washed its axis colours to blue-grey (`~[109,131,155]`,
`[108,132,155]`, `[106,127,152]`). The fix is a screen-space overlay in
`web/editor_host.js`: after `lila_present_frame` (pixel colour only, no scene
change), `paintViewport()` draws the selected node's three axes again in
canvas pixels with pure RGB `[255,0,0]`, `[0,255,0]`, `[0,0,255]` and 5x5
handle squares with a dark ring, using the documented camera law
(`docs/EDITOR_GIZMO.md`). It is active only when `lila_ui_tree_index(0) >= 0`
and uses `lila_ui_gizmo_origin_x/y/z()`, the same origin as the wasm picker.
`present.defaults()`, `web/lila.wasm`, the cart and every golden hash are
unchanged. The fogged in-scene gizmo pixels are still drawn underneath, so the
Node `captureMosaic` gizmo-pixel checks keep their meaning.

Measured in Chromium at the projected axis tips and mid-lines (backing pixels,
128x96 viewport): X tip `(83,16)` `[255,0,0]`, X mid `(76,16)` `[255,0,0]`;
Y tip `(70,3)` `[0,255,0]`, Y mid `(70,9)` `[0,255,0]`; Z tip `(69,21)`
`[0,0,255]`, Z mid `(69,18)` `[0,0,255]`. After Escape the same pixels return
to the blue-grey scene (`[130,141,166]`, `[137,144,169]`, `[108,132,155]`,
`[126,140,164]`, `[151,152,176]`, `[147,150,174]`).

Anti-vacuous leg for this assertion: the `editor_app` sabotage serves
`web/editor_host.js` with `GIZMO_OVERLAY_RGB` replaced by three identical
fog-grey triplets `[109,131,155]`. The gate asserts that the mutated file was
served (4 hits and the marker string), that the leg failed, and that the
failure is the specific assertion
`editor_app: selected X/Y/Z gizmo axis tips render pure red, green and blue`.

## Turbo Rush compare leg (Part 2 Slice B: default right = transpiled cart)

`turbo_compare` opens `web/turbo_compare.html`: the original WebGL game (left,
loaded in memory from the pinned `demo/turbo_rush/turbo_rush_source.html` with
a seeded/steppable test shim) and the REAL transpiled cart (right,
`web/js_cart.html?compare=1&cart=../turbo_rush/turbo_rush_html.libyte` on
`web/lila_domjs.wasm`). `?right=s3` keeps the old S3 baseline reachable
(`web/turbo_rush.html?compare=1`, cart `turbo_rush_s3.libyte`) and is checked
in the same leg. Both sides run one fixed 60 Hz tick at a time with the same
seed and the same logical input from `web/turbo_compare_map.json`. See
`docs/TURBO_COMPARE.md` (Part 2 Slice B) for the page, seed mapping and the
measured parity table.

Measured in headless Chromium (seed 7, 512x384 = 196,608 pixels per frame):
frame 0 identical 21.2357% / diff 154,857 px / max delta 229 / mean abs delta
19.212; frame 60 21.2794% / 154,771 / 229 / 19.531; frame 150 21.2748% /
154,780 / 229 / 19.703; frame 60 after real `ArrowRight` from frame 20
21.2250% / 154,878 / 229 / 19.055; frame 61 after Step 21.2102% / 154,907 /
229 / 18.995. HUD values and frame numbers are EQUAL on both sides at every
point (frame 0: 0 / 34 / 3 / 0; frame 60: 11 / 81 / 3 / 0; frame 150:
32 / 88 / 3 / 0; frame 60 + ArrowRight: 11 / 81 / 3 / 0; frame 61:
11 / 81 / 3 / 0 — score / speed / hearts / coins). State hashes use different
state spaces and differ on every step. The verdict is `DIFF` on every measured
step; exact pixel parity is NOT achieved (renderer + HUD presentation, explained
in `docs/TURBO_COMPARE.md`). Restart reproduces both frame-0 hashes and pixel
numbers. `?right=s3`: frame 0 original hash `8ECCB1855B79D83B`, HUD 0/34/3/0.

Sabotage twin: the server serves `web/turbo_compare.html` with the verdict
line replaced by `const ok = true; /* SABOTAGE: fake MATCH */`. The gate
asserts the mutated file was served (hit + marker), the leg fails, and the
specific assertion `verdict is DIFF and matches the measured numbers` fails.

## Transpiled calls leg (Part 2 Slice C, WebGL call-stream diff)

`transpiled_calls` opens the default `web/turbo_compare.html` (right side =
transpiled cart on `web/lila_domjs_trace.wasm`) and runs frames 0, 60 and 150
with the shared map seed/input. Slice D: the trace wasm is built on demand by
`scripts/test_browser_pages.sh` (`build_web_js_wasm.sh --trace`, gitignored);
the leg asserts the module is the trace build and not the committed default.
For each frame it reads both tracers' call counts, per-frame FNV-1a-32 digests
and whole-frame canonical JSON-lines streams through
`window.__COMPARE__.callStream("original"|"transpiled")`. Independently in the
gate it recomputes the digest over each stream's UTF-8 bytes, the identical
prefix count, the first divergent record (index/side/method) and the record
diff; asserts the page's numbers equal the independent result; asserts the
two-part verdict: **(a) `STRUCT-MATCH`** — equal call counts, same call
order, same method at every index, every non-float argument, shader source
bytes, draw granularity, no `unknown` records; **(b) float budget** — every
non-`uModel` float field differs by at most 8 ULP at field magnitude scale
(measured max 1 / 1 / 5 ULP, over-1 counts 0 / 0 / 2), while `uModel` matrices
are asserted against pinned measured bounds 1 / 35 / 4900 ULP (measured 1 /
34.063 / 4895.545 ULP, over-1 0/95/225; a strict 8 ULP bound on all fields
would fail on `uModel` due to rotation drift on long translation levers).
`bufferData` float payload is fnv-only (18/0/0 diffs reported separately).
It also asserts the frame-0 record shape (4 `shaderSource`: 3 first-sight full
texts + 1 repeat with len+fnv only, 42 `bufferData`, `clear`, 4
`createShader`, >50 `drawElements`), HUD equality, and the pinned table:

| Frame | original / transpiled calls | identical records | first divergence | digests (orig / transpiled) | verdict |
|---|---|---|---|---|---|
| 0 | 947 / 947 | 75 | #75 both `bufferData` | `a88828e3` / `6087dd67` | `CALLS-DIFF` |
| 60 | 760 / 760 | 2 | #2 both `uniformMatrix4fv` | `fa88536d` / `e65d1433` | `CALLS-DIFF` |
| 150 | 749 / 749 | 2 | #2 both `uniformMatrix4fv` | `84240701` / `d4a1e4a0` | `CALLS-DIFF` |

Each frame logs `MEASURED calls frame N: ...` with counts, identical records,
first divergence, both digests and the diff breakdown by method. The verdict
rule is `CALLS-MATCH` only when call counts and every record are equal;
otherwise `CALLS-DIFF` with the first divergence. `CALLS-DIFF` here is
value-level float precision (f64-then-round in the original vs f32 in the
transpiled runtime), documented in `docs/TURBO_COMPARE.md` Part 2 Slice C.

Sabotage twins (Slice D): (1) structural — served `web/js_cart.html` drops the
last `drawElements` record from the transpiled trace text; the gate asserts it
landed (served 1x + marker) and the leg fails `transpiled calls frame 0:
STRUCT-MATCH`; (2) float — served `web/js_cart.html` adds 1e-3 to the first
`uniformMatrix4fv` element in the transpiled trace text; landed 1x and the leg
fails the `float budget` assertion.

## Transpiled pixels real leg (Part 2 Slice D, real WebGL context)

`transpiled_pixels_real` opens `/repo/web/turbo_compare.html?gl=real` (right
side `js_cart.html?gl=real&...&wasm=lila_domjs_glreal.wasm`; the gate builds
`web/lila_domjs_glreal.wasm` on demand with `--glreal`, gitignored) and runs
frames 0, 60 and 150 with seed 7. Both canvases are rasterized by the same
SwiftShader/ANGLE renderer with the in-canvas overlay off. At each frame it
asserts the right canvas used the real context (`lilaGlReal === true`), HUD
DOM numbers equal, and identical canvas pixel fraction at or above the pinned
floor: frame 0 100%, frame 60 100%, frame 150 99.9984%. Measured: 100.0000%
(196,608 px, diff 0, max delta 0, mean abs 0), 100.0000% (same), 99.9985%
(196,605 px, 3 diff, max delta 25, mean abs 0.0002). Logs `MEASURED
transpiled pixels real frame N`.

Sabotage twin: served `web/js_cart.html` bridge defers the last draw of each
frame and drops it at the next clear; landed 1x and frame 0 identical pixels
fall to 94.2413% (< 100% floor), killing the frame 0 floor assertion (all
three floor assertions fail). The sabotage loop supports extra jobs per leg:
14 legs, 15 sabotage jobs.

## Transpiled compare leg (Part 2 Slice B, shared map)

`transpiled_compare` is the short (~25 s) leg for the shared
`web/turbo_compare_map.json`: it pins the logical-action rows (start/restart,
left, right, space, pause, step) and RNG constants, checks the page loaded the
same map, verifies frame 0 and frame 12 HUD equality (frame 0 0/34/3/0; frame
12 1/53/3/0), frame 12 `DIFF` verdict/numbers, real `ArrowRight` through the
map's original key changing the original state and the transpiled canvas
pixels, and one Step (12 -> 13). Sabotage twin: the served map changes the
`right` action's transpiled bit from 1 to 14; the gate asserts landed
(served + marker) and the specific assertion
`transpiled compare: transpiled canvas pixels change under the mapped ArrowRight key (steering reaches the cart)`
fails.

## Transpiled cart leg (Part 2 Slice A)

`transpiled_cart` opens `web/js_cart.html?cart=../turbo_rush/turbo_rush_html.libyte&compare=1`:
the REAL transpiled Turbo Rush cart (built from the unmodified HTML by
`scripts/build_transpiled_turbo.sh`: `js_front.mjs` -> `lilac ssa --verify` ->
`lilac build`) on the general browser-JS engine wasm `web/lila_domjs.wasm`
(built by `scripts/build_web_js_wasm.sh` from `runtime/src/wasm_domjs.zig`).
The leg pins the committed cart (543,529 B, sha256 `f1604f73...`), `.lila`
(1,370,875 B, sha256 `fd4d2404...`) and wasm (1,087,366 B, sha256
`fc9fc5e7...`) hashes, then checks: boot (512x384, `jsActive=1`), frame 0
`5EC091A48C71B084` with real menu pixels, Enter (bit 8) at frame 1 -> frame 10
`BABCFE71699110CD` with real race pixels (sky/road/red car/HUD ink), ArrowRight
(bit 1) frames 4..10 -> `216C0381F06DBEEE`, reset + replay equal, and the live
rAF loop advancing with real Enter + ArrowRight. A browser-JS frame costs
about 0.3 s in software wasm on this machine, so the leg measures frame 0 -> 10.
Pins are from Slice C (wasm gained the `lila_js_gltrace_*` getters and the
`getUniformLocation` active-uniform check; cart still `--seed-name "COMPARE"`;
transpiled state hashes moved with the GL fix, pixels/HUD unchanged).

Sabotage twin: the server serves `web/js_cart.html` with the frame copy
replaced by `new Uint8Array(ex.memory.buffer, ptr, 0)` (empty frame). The gate
asserts the mutated file was served (2 hits + marker), the leg fails, and the
specific assertion `transpiled cart: frame 0 canvas is the real menu scene`
fails.


## Slice E1 update (2026-12-25): strict 8 ULP all fields, real pixels 100%

- `transpiled_calls` now enforces one strict budget: **every** float field
  including `uModel` differs by at most 8 ULP at field magnitude scale, with
  per-field max and over-1 counts in the MEASURED line. The old `uModel`
  pinned bounds (1 / 35 / 4900 ULP) are removed.
- `transpiled_pixels_real` floors are now **100 / 100 / 100%** at frames
  0 / 60 / 150 with `?gl=real` and `"lilaGlReal":true`; measured 100.0000% on
  all three frames. The draw-drop sabotage fails the floor at frame 0
  (94.2413%).
- New sabotage job `transpiled_calls:f32chain` rebuilds a temp cart through
  the real pipeline with `JS_FRONT_SABOTAGE_F32_CHAIN=wheelSpin` (one promoted
  accumulator chain forced back to f32), asserts the served cart bytes differ
  from the committed cart, and requires the float-budget assertion to fail
  (measured `uModel` 99.8125 ULP at frame 60).
- `transpiled_cart` pins moved with the E1 cart: cart `0c6058ae...` (543,941 B),
  `.lila` `fd4d2404...` (1,370,875 B), `web/lila_domjs.wasm` `fc9fc5e7...`
  (1,087,366 B); frame 0 `5EC091A48C71B084`, frame 10 `BABCFE71699110CD`,
  ArrowRight frame 10 `216C0381F06DBEEE`.

## Slice E4: deterministic differential fuzzer (original vs cart)

`scripts/turbo_diff_fuzz.mjs` steps the unmodified original page
(`demo/turbo_rush/turbo_rush_source.html`, sha256 `b331a246...` unchanged) and
the transpiled cart (`web/js_cart.html?compare=1&gl=real` on the glreal wasm)
side by side, each in its own headless Chromium process (Playwright). It reuses
the E1 `addInitScript` clock/xorshift32 shim: seed bits 10..31 of frame-0 word
are `seed * 0x9E3779B97F4A7C15 & 0xffffffff` masked `0xFFFFFC00`; key bits 0..9
are left, right, up, down, Space, w, a, b, Enter, Escape. Fixed checked-in
runs (all `dtMs=1000/60`, `originMs=0`):

| run | seed | ticks | input script | samples |
|---|---:|---:|---|---:|
| r1_base40 | 148 | 40 | Enter start only | 6 |
| r2_steer | 7 | 140 | steer L/R, Space boost, Escape pause/resume, Enter pulse | 6 |
| r3_delay | 999999 | 100 | delayed Enter at tick 5, steer/boost, pause/resume | 5 |
| r4_quiz | 1234 | 900 | 6-tick L/R taps every 30 ticks, boost windows, pause/resume, quiz at 678 answered at 702, resume | 13 |
| r5_mix | 424242 | 160 | mixed steer + boost, pause/resume, Enter pulse | 5 |

At each sampled tick (22 checks) it compares: canonical FNV-1a-64 state hash
over tick + 11 DOM text fields + heartsAlive; each DOM text field; the six
canvas-rendered oracle region predicates from rows 8-13 (collisionRed,
rampOrange, magnetRed, trafficYellow, coinTrail, playerBody with the same
thresholds); the player car row-filtered bbox (rows with >=5 px, 2 px
tolerance); a 16x12 canvas block mean RGB fingerprint (max block/channel delta
<= 1.0); and page errors. Raw original/cart engine hashes live in different
state spaces and are recorded for diagnostics only. Measured final gate run:
5 runs, 1340 ticks, 35 samples, 770 checks, mismatches 0, wall 87.172 s
(86-208 s observed on the shared 2-core VM). On first mismatch it stops the
pair, prints run/seed/script/tick/both hashes/failed check, saves screenshots
and `mismatch_<run>.json` under the output dir, and exits 3.

`scripts/test_turbo_diff_fuzz.sh` (PASS 6 FAIL 0) asserts the main summary and
JSON plus three sabotage legs, each landed first and then killed at tick 0:
`orig_input` original-only Escape (state_hash, speedVal 0 vs 34), `cart_input`
cart-only Escape (state_hash, speedVal 34 vs 0), `cart_byte` served byte 0
`0x4c -> 0xb3` (disk sha `0c6058ae...` vs served `757bd8b7...`, cart_boot bad
magic). `scripts/test_turbo_rush_full.sh` `[8a2]` runs the reduced `--smoke`
leg (3 runs, 280 ticks, 17 samples, 374 checks) with its own `game.libyte`;
that gate is PASS 49 FAIL 0 (smoke 24.492 s).

Plainly not compared / not faithful: clock step-pattern or origin variation
(cart `frameBegin` fixed 1000/60 f64; shifted origin or f32 timestamp flips
branches, measured score 168 vs 169 and quiz text at tick 678, so runs assert
`dtMs=1000/60`, `originMs=0`); canvas pointer/touch steering and DOM button
clicks (cart compare host exposes no such input); jump (Turbo Rush has none;
Space/Up/w boost used); Enter restart from OVER (not reached); qGrid DOM text
(cart `domText` returns own text only, empty vs original descendants); DOM
overlay pixel rows 5,6,14-16,24 (cart compare host renders no DOM overlay;
DOM text/class covers state, banner visibility not directly compared); exact
canvas pixel hash (clean runs show tiny GPU raster deltas; block fingerprint
with tolerance covers scenery/seed changes).

## Slice E5: clock control + pointer/touch/DOM-click channels

**Clock API (glreal compare host + runtime, default wasm unchanged).**
`runtime/src/dom_js.zig` gains, only in the `DOMJS_GLREAL` build:
`lila_js_clock_set_origin(origin_ms: f64)` (called before `lila_init`; sets the
initial `performance.now()` value; returns -1 if the f64 is not exactly
representable in f32 instead of rounding), `lila_js_clock_set_next(now_ms:
f64)` (exact timestamp for the next frame; `frameBegin` splits it into the
existing hi/mid/lo f32 limbs the E1 promoted rAF callback reconstructs as an
exact f64 sum), `lila_js_host_pointer(...)`, and `lila_js_host_click(...)`.
`web/js_cart.html` reads `window.__JS_CLOCK_ORIGIN__` before boot and exposes
`__JS_COMPARE__.step(mask, nowMs)` (optional exact timestamp),
`__JS_COMPARE__.clock()`, `.pointer({type,target,x,y,pointerId,pointerType})`
and `.click(elementId)`. With no host clock calls the old fixed 60 Hz path from
origin 0 is unchanged; the committed default `web/lila_domjs.wasm` stays
byte-identical (`fc9fc5e7...`). Root cause fixed: the compiled cart's initial
`let last = performance.now()` read an f32 clock cell fixed at 0, so a nonzero
origin shifted the first dt, and f32-truncated per-tick timestamps changed dt
in the last bits (E4 measured score 168 vs 169 and quiz text at tick 678).

**Input channels.** The original page listens only to Pointer Events (canvas
`pointerdown`/`pointermove`, `boostBtn` `pointerdown`, window `pointerup`/
`pointercancel`) and Element `click` on buttons. It has no `touchstart`/
`touchmove`/`touchend` or `mousedown`/`mousemove`/`mouseup` listeners, so
touch drags are compared as pointer events with `pointerType: "touch"`.
`__JS_COMPARE__.pointer` dispatches down/move to the target element's listeners
and up/cancel to global listeners; `.click(id)` dispatches click to that
element's listeners.

**New fuzzer runs** (`scripts/turbo_diff_fuzz.mjs`, 22 checks and stop-on-first-
mismatch unchanged; E4's five runs unchanged):

| run | seed | ticks | clock | input script | samples |
|---|---:|---:|---|---|---:|
| r6_clock | 20261227 | 700 | origin 12345 ms, pattern 1000/60, 16, 17 ms | key steer/boost | 10 |
| r7_pointer | 31337 | 112 | 60 Hz, origin 0 | mouse-pointer canvas drag (down/move/up) | 9 |
| r8_touch | 8181 | 112 | 60 Hz, origin 0 | touch pointerType drag, pointerIds 11/12 | 8 |
| r9_click | 5150 | 112 | 60 Hz, origin 0 | DOM clicks startBtn@0, pauseBtn@60, resumeBtn@70 | 8 |

Both sides get the same harness-computed f64 timestamp per tick and the same
scheduled pointer/click events before the frame callback. Measured final gate
run: 9 runs, 2376 ticks, 70 samples, 1540 checks, mismatches 0, wall 559.515 s
(shared-VM load; new runs 145.858 s, E4's five runs 413.589 s in the same run;
lighter probes 65-87 s E4, 93.5 s r6, 75.7 s r7-9). `test_turbo_diff_fuzz.sh`
PASS 9 FAIL 0: the three E4 sabotage legs stay unchanged; new legs
`cart_clock_origin` (cart origin 12345 -> 12349 ms, killed tick 0
`pixel.canvasBlocks`, maxDelta 4.650 over 43/576), `cart_pointer` (cart-only
sticky left pointerdown at tick 1, killed tick 14 `pixel.playerBodyBbox`,
orig x 226..322 vs cart 196..290), `cart_click` (extra cart-only pauseBtn click
tick 0, killed tick 0 `state_hash`, speedVal 34 vs 0, heartsAlive 3 vs 0).
Still not compared: DOM-overlay pixels and qGrid text (E4 reasons), boostBtn
pointer channel not used by a checked-in run, touchstart/mouse event names
(no listeners in the original), Enter restart from OVER; the origin must be
f32-exact because the compiled cart reads its initial `performance.now()`
through an f32 builtin.

E5 gate results: diff fuzz gate PASS 9 FAIL 0 (main 9 runs/2376 ticks/70
samples/1540 checks/0 mismatches, wall 559.515 s under shared-VM load; smoke
3 runs/280 ticks/17 samples/374 checks, 47.424 s); turbo_rush_full PASS 49
FAIL 0; browser_pages PASS 182 FAIL 0 SKIP 0 (16/16 sabotage legs); state
gate 90/90 + 9/9; fp rules PASS; render strict ALL GREEN; cargo test --release
195 passed, 0 failed, 2 ignored.

## Slice E6: why `turbo_diff_fuzz.mjs` was slow

`--timing` is a non-gate probe flag that logs per run and per side: boot/nav,
step in-page compute, CDP round-trip wait, pixel snapshot evaluate, JS compare,
and screenshot/JSON. Logs live in `build/turbo_diff_fuzz_timing/`. Before
probe (nproc=4, loadavg 0.27 1.01 1.33 -> 5.31 3.56 2.30): 223.093 s for 9
runs / 2376 ticks / 70 samples / 1540 checks / 0 mismatches. Breakdown: cart
in-page step compute 156,024 ms (70%; wasm interpreter CPU `nonGlMs` 72-74
ms/tick on r1/r2 micro probes, GL bridge `glMs` ~2-5 ms/tick; original page
~0.5-1 ms/tick); cart boot/nav 32,307 ms (14.5%); pixel snapshots 10,564 ms
(4.7%); CDP/step wait ~20 s (9%); JS compare 14 ms; screenshot/JSON 0. Thus
SwiftShader frame drawing, `preserveDrawingBuffer`, GL bridge and JS compare
were not the hotspot; r7-r9 (41-49 ms/tick) were not slower per tick than E4.

Fixes: (1) `--glreal` wasm uses `-O ReleaseFast` (generated
`web/lila_domjs_glreal.wasm` sha `04c52de1...`, 6,453,559 B); default and trace
builds stay ReleaseSmall and the default wasm pin `fc9fc5e7...` was rebuilt to
/tmp and matched; ReleaseSafe was rejected (boot hits `unreachable`).
(2) PIX_SRC uses precomputed x/y pixel maps (no per-pixel array); pixel phase
r1 2446.6 -> 806.9 ms, r2 2866.4 -> 680.6 ms; old/new full pixel-result
sha256 identical on all 6 r1 samples. (3) cart page/context reused per clock
origin, fresh boot skips the redundant second `lila_init` reset; cart boot sum
32,307 -> 13,767 ms (-57%). Tick batching was tested and reverted: it cut CDP
wait but made cart nonGl and pixel snapshot worse (r2 wall 11.776 -> 18.501 s,
nonGl 6930 -> 10303 ms, pixelIn 375 -> 2466 ms). `preserveDrawingBuffer` and
two-browser layout unchanged.

Before/after main wall: before 223.093 s (load 0.27 1.01 1.33 -> 5.31 3.56
2.30); after timing probe 236.570 s (load 2.46 1.62 1.43 -> 7.77 4.58 2.66,
higher load masked gains); final gate main 102.887 s (load 0.31 2.00 2.44 ->
0.40 2.29 2.61). Same-load r2 pair: old 9054 ms -> new 7382/7677 ms
(-15/-18%). Shared-VM load dominates absolute wall; remaining main cost is
the cart wasm interpreter CPU (30-80 ms/tick under load), not rewritten.
Gates: diff fuzz PASS 9 FAIL 0 (9 sabotage legs landed+killed); state 90/90 +
9/9; fp PASS; render strict ALL GREEN; cargo 195 passed/0 failed/2 ignored;
turbo_rush_full PASS 49 FAIL 0 (smoke 3 runs/280 ticks/17 samples/374 checks,
12.286 s).
