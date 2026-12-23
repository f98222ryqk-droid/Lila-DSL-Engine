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
| `editor_app` | `web/editor_app.html` | 64x48 panel frame scaled to fill the backing store, viewport non-blank, Pause freezes, Ctrl+S exports TOML without moving the tree selection, Escape removes the selection overlay (pixel diff), tree click moves the gizmo, panel click focuses the canvas, pointer capture on axis drag (down/move/up), real X drag 32->40, drag keeps tracking outside the canvas, Ctrl+Z / Ctrl+Shift+Z undo/redo, real Alt-held drag snaps to exact 44.25, real Y and Z axis drags, inspector value box text focus + typed `41,32,0`, W/S/Escape, timeline Step/Overlay, timeline bar is one visible ordered non-overlapping row, focused range inputs own their arrow keys (timeline + material, swatch colour changes), Copy puts the saved TOML on the clipboard |
| `editor` | `web/editor.html` | boots and status `running`, `#console` shows `engine booted: wasm abi 7`, WebGL `#screenGL` visible (`#screen` hidden), real rendered WebGL pixels via element screenshot + PNG decode, five side tabs switch distinct panel text, source textarea focus, Ctrl+F find bar (count, focus stays in find box while selecting, Enter jumps to next match without editing the source, Escape closes and returns focus), F1 reference from the source editor and from its filter, Escape closes it, F1 toggles, source edit + Ctrl+Enter hot-swap, WebGL still renders after the swap, share button copies a `#s=` link to the clipboard |
| `export_bundle` | `/export/index.html` | title from `--title`, loader logs `LILA micro build ... abi 7`, 512x512 canvas non-blank, frames animate, keyboard input accepted |
| `turbo_rush_source` | `demo/turbo_rush/turbo_rush_source.html` | title, full-screen canvas, menu screenshot non-blank/colourful, START with a driver name starts the race and hides the menu, the running game animates |
| `lila_demo` | `turbo_rush/lila_demo.html` | Play tab iframe loads the old WebGL game, Lila tab boots the engine (`running frame N`), non-blank 512x384 canvas, frames advance, zero dropped/denied calls, no HTTP 404 |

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

## Known visual gap (not changed)

The editor gizmo/wire overlay is drawn with `0xFFFF0000`/`0xFF00FF00`/
`0xFF0000FF` axes and a yellow/cyan wire box. On the default Mosaic night-sky
profile the depth fog washes those colours toward the sky: the selected overlay
changes about 220 viewport pixels and all three axes are pickable and
draggable in Chromium, but the axis tips read as near-blue-grey
(`~[109,131,155]`, `[108,132,155]`, `[106,127,152]`) instead of red/green/blue.
Changing `present.defaults()` would move golden hashes, so this stays a logged
visual limitation, not a gate assertion.
