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
| `transpiled_cart` | `web/js_cart.html?cart=../turbo_rush/turbo_rush_html.libyte&compare=1` | Committed `turbo_rush_html.libyte`/`.lila`/`web/lila_domjs.wasm` hashes pinned; boots on the general browser-JS host (512x384, `jsActive=1`); frame 0 menu hash `2BB15F1FDFCE3AC9` with real menu pixels; Enter at frame 1 -> frame 10 race hash `7E8027A99DE041DF` with real sky/road/car/HUD pixels; ArrowRight (bit 1) frames 4..10 -> `B8057B976E7571EB`; reset + replay reproduces; live rAF loop advances with real Enter + ArrowRight; sabotage empties the frame copy in served `web/js_cart.html` and must fail the frame-0 menu scene assertion |
| `turbo_compare` | `web/turbo_compare.html` | Both sides boot at frame 0 (seed 7); frame 0, 60, 150, restart, real `ArrowRight` from frame 20 to 60, Step 61 and Play/Pause lockstep; both 512x384; state hashes + HUD readouts real; page pixel numbers equal the gate's independent 512x384 pixel diff; verdict is `DIFF` and quotes the measured numbers; heat map draws differing pixels; sabotage replaces the verdict with a fake `MATCH` and must fail the verdict assertion |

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

## Turbo Rush compare leg (Slice 19)

`turbo_compare` opens `web/turbo_compare.html`: the original WebGL game (left,
loaded in memory from the pinned `demo/turbo_rush/turbo_rush_source.html` with
a seeded/steppable test shim) and the Lila cart (right,
`web/turbo_rush.html?compare=1`, cart `turbo_rush_s3.libyte`). Both run one
fixed 60 Hz tick at a time with the same seed and the same input. See
`docs/TURBO_COMPARE.md` for the page, the measured parity table and what is
left.

Measured in headless Chromium (seed 7, 512x384 = 196,608 pixels per frame):
frame 0 identical 0.0000% / 196,608 diff px / max delta 218; frame 60
identical 0.0000% / max delta 218; frame 150 identical 0.0000% / max delta
218; frame 60 after real `ArrowRight` identical 0.0000%; frame 61 after Step
identical 0.0000%. State hashes differ on every step and HUD values differ
(original score 11 / speed 81 / hearts 3 / coins 0 at frame 60 vs Lila score
57 / speed 82 / dist 20 / combo x2 / coins 3). The verdict is `DIFF` on every
measured step; exact parity is NOT achieved (details and reasons in
`docs/TURBO_COMPARE.md`). Restart reproduces both frame-0 state hashes.

Sabotage twin: the server serves `web/turbo_compare.html` with the verdict
line replaced by `const ok = true; /* SABOTAGE: fake MATCH */`. The gate
asserts the mutated file was served (hit + marker), the leg fails, and the
specific assertion `verdict is DIFF and matches the measured numbers` fails.

## Transpiled cart leg (Part 2 Slice A)

`transpiled_cart` opens `web/js_cart.html?cart=../turbo_rush/turbo_rush_html.libyte&compare=1`:
the REAL transpiled Turbo Rush cart (built from the unmodified HTML by
`scripts/build_transpiled_turbo.sh`: `js_front.mjs` -> `lilac ssa --verify` ->
`lilac build`) on the general browser-JS engine wasm `web/lila_domjs.wasm`
(built by `scripts/build_web_js_wasm.sh` from `runtime/src/wasm_domjs.zig`).
The leg pins the committed cart (489,539 B, sha256 `3546ad5e...`), `.lila`
(1,237,566 B, sha256 `56446b53...`) and wasm (1,082,263 B, sha256
`2781a32d...`) hashes, then checks: boot (512x384, `jsActive=1`), frame 0
`2BB15F1FDFCE3AC9` with real menu pixels, Enter (bit 8) at frame 1 -> frame 10
`7E8027A99DE041DF` with real race pixels (sky/road/red car/HUD ink), ArrowRight
(bit 1) frames 4..10 -> `B8057B976E7571EB`, reset + replay equal, and the live
rAF loop advancing with real Enter + ArrowRight. A browser-JS frame costs
about 0.36 s in software wasm on this machine, so the leg measures frame 0 -> 10.

Sabotage twin: the server serves `web/js_cart.html` with the frame copy
replaced by `new Uint8Array(ex.memory.buffer, ptr, 0)` (empty frame). The gate
asserts the mutated file was served (2 hits + marker), the leg fails, and the
specific assertion `transpiled cart: frame 0 canvas is the real menu scene`
fails.
