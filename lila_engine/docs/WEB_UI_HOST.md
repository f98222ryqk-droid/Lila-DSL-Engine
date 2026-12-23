# Web UI host input (Slice 3a)

Browser host wiring for the Slice 2b UI controls on the Wasm build. A person
can open `web/ui_preview.html` from a plain static server and click, scroll,
drag, type and touch the `ui_kit` demo controls. No build step runs at open
time: the page fetches the committed `web/lila.wasm` and `web/ui_kit.libyte`
plus `web/ui_host.js` and `web/input_actions.js`.

## Files

- `web/ui_host.js` — DOM event bridge. Imports the Slice 2a raw input helper
  (`web/input_actions.js`) and calls additive Wasm exports (`lila_ui_*`).
  `createUiHost({ canvas, window, exports, input, getDpr })` returns a host;
  call `host.attach()` once, `host.pollInput()` before each `lila_frame()`
  (polls gamepads and writes raw keys to the cart's `__InputRaw` pool), and
  `host.readFrameRgba()` after it for the 64x48 RGBA frame.
- `web/ui_preview.html` — static preview page: responsive 4:3 canvas, short
  on-page help, loads `ui_kit.libyte`, draws the 64x48 frame scaled to the
  backing store with nearest-neighbour sampling.
- `web/ui_kit.libyte` — shipped build of `demo/ui_kit.lila` (4,450 B). The
  gate rebuilds the demo and compares bytes so the shipped cart cannot go
  stale.
- `runtime/src/ui_controls.zig` + `runtime/src/wasm.zig` — additive `lila_ui_*`
  exports: pointer/wheel/hit/focus, text char/key/shift, state getters used by
  the gate, and `lila_ui_present_rgba()` which packs the last drawn 64x48 f32
  RGB frame into RGBA8 in a static Wasm buffer. Existing exports and the
  hidden-array/cart ABI are unchanged.

## Event mapping

| DOM event | Where listened | Maps to |
|---|---|---|
| `pointerdown` | canvas | `lila_ui_pointer(x, y, 1)`; a hit control becomes the single captured owner; starts pointer capture when the target supports it |
| `pointermove` | window (fallback canvas) | captured owner: clamped `lila_ui_pointer(x, y, 1)` even outside the canvas; otherwise hover `(x, y, 0)` inside, neutral `(-1, -1, 0)` outside |
| `pointerup` / `pointercancel` | window (fallback canvas) | owner only: clamped `lila_ui_pointer(x, y, 0)` and release capture; other pointer ids are ignored |
| `wheel` | canvas, `{ passive: false }` | only when inside the canvas and over a scroll control: hover update + `lila_ui_wheel(deltaUi)`; otherwise nothing (no page scroll is blocked outside a scroll container) |
| `touchstart` | canvas, `{ passive: false }` | first touch drives the same pointer layer and capture owner; a second finger while a drag is active is ignored |
| `touchmove` / `touchend` / `touchcancel` | window (fallback canvas), `{ passive: false }` | owner touch only, clamped while dragging; other touch ids cannot move or release the owner |
| `keydown` / `keyup` | window | text-focus rule below; non-text keys go to the Slice 2a raw action pool |
| `blur` | window | clears held keys/consumed keys, zeroes raw keys/touch, clears text shift, releases any captured pointer/touch |
| `focus` | window | wired (state starts clean after blur) |
| `resize` | window | refits the canvas backing store to CSS size x `devicePixelRatio`; the next event maps against the fresh rect |

## Coordinates

`fitCanvas(canvas, dpr)` sets `canvas.width/height = round(css width/height *
dpr)`. `mapClientToUi` converts a CSS `clientX/clientY` to the 64x48 UI
framebuffer:

1. `client - rect.left/top` -> CSS pixels inside the canvas (uses the live
   `getBoundingClientRect()`, so window resize / CSS scaling is included);
2. multiply by `devicePixelRatio` -> device pixels;
3. divide by the fitted backing size and multiply by 64x48 -> UI logical
   pixels.

At a 400x300 CSS canvas with DPR 2 the backing store is 800x600 and a click
at the same CSS point maps to the same 64x48 control as at DPR 1. Input
outside the canvas (before any captured drag) maps to neutral `(-1, -1)`; a
point already captured clamps to the canvas edge so a drag keeps updating its
owner control until `pointerup`/`touchend`. UI framebuffer and controls stay
64x48 regardless of CSS size or DPR; the page draws the 64x48 frame stretched
into the backing store.

## Key rule

- When the focused control is a text input (`lila_ui_focus_is_text()`), the
  host consumes printable ASCII, `Backspace`, `Delete`, `Enter`,
  `ArrowLeft`, `ArrowRight`, `Home` and `End`, and sends them directly to
  `lila_ui_text_char`/`lila_ui_text_key`. They are **not** written to the raw
  input pool, so they cannot also fire game actions (including the demo's
  `ui_type_*`, `ui_delete`, `ui_backspace`, `ui_accept`, `ui_tab_next`
  bindings for `KeyE` etc.).
- `Shift` stays in the raw pool (so `Shift+Tab` still fires `ui_focus_prev`)
  and also drives `lila_ui_text_shift` for selection.
- Non-editing keys (`Tab`, `Escape`, etc.) go to the raw action layer as
  usual; when focus is not a text input every key goes to the raw layer.
- A `keydown` with `repeat === true`, or a `keydown` whose `code` is already
  held, is ignored. Only the first keydown performs a text edit or sets a raw
  key bit, so a held key fires once. `keyup` clears the held entry; blur
  clears all held/consumed keys and raw state.
- No DOM `<input>` is used; text is edited in the LILA UI control only.

## Gate: `scripts/test_web_host_input.sh`

Runs `scripts/ui_host_test.mjs` in Node with synthetic DOM events on mock
window/canvas objects (EventTarget-style listeners, `getBoundingClientRect`,
DPR, pointer capture calls, client coordinates) against `web/lila.wasm`,
`web/ui_host.js`, `web/input_actions.js` and the shipped `web/ui_kit.libyte`.
No real browser is used.

Legs:

1. files, static preview references (no build step at open), JS parse,
   existing pages untouched, shipped cart byte-equal to a fresh demo build.
2. `web/lila.wasm == runtime/wasm.wasm` and narrow size/sha pins in
   `test_input_actions.sh` + `test_scene_format.sh` (1,002,440 B, sha256
   `f3556548...`).
3. Node synthetic DOM checks (25 checks): 64x48 RGBA frame non-blank; click
   lands on select/tabs/slider at 3 canvas/window sizes x DPR 1 and 2; wheel
   over scroll moves and over another control/outside canvas does nothing;
   drag leaving the canvas keeps owner control id, second finger cannot steal
   capture, pointer up releases and the next click lands; typing changes the
   text once, `KeyE` inserts text without firing `ui_tab_next`, Enter submits
   through the text layer, Backspace edits text, raw keys stay zero, held key
   repeat fires once, action `KeyE` still works outside text and fires once
   while held, `Tab` moves focus, blur clears held keys; touch start/move/end
   drive the slider and a second touch is ignored; resize at DPR 1.5 refits
   the backing store and keeps hit boxes correct.
4. anti-vacuous: `--sabotage` doubles the mapped coordinate. The host prints
   `SABOTAGE ui-scale landed` as the first stdout line and the click check
   misses (`focus=0 select_open=0`, exit 1); the gate asserts both.
5. existing gates: `test_state_gate.sh` 90/90 + 9/9, `test_fp_rules.sh`,
   `test_input_actions.sh` 51/0, `test_scene_format.sh` 22/0 (updated Wasm
   pin), `test_ui_controls.sh` 55/0 (includes `render_gate.sh --strict` ALL
   GREEN).

## Limitations / what a real browser must still prove

- The Node gate uses mock DOM/canvas objects, not a real browser rendering or
  event engine. A real browser still has to prove: actual pointer capture
  with a mouse leaving the canvas, multi-touch hardware behaviour, wheel
  `deltaMode`/browser scrolling interactions, keyboard layout/IME and
  `preventDefault` effects, canvas `ImageData`/`drawImage` presentation, CSS
  responsive sizing, DPR changes from zoom/monitor moves, and that
  `web/index.html`, `web/turbo_rush.html`, `web/editor.html` still render and
  respond as before.
- `ui_preview.html` serves the static demo only; the editor shell integration
  and gizmo drag are Slice 3b/3c. Focus order remains the linear `ctl_id`
  cycle from Slice 2b.
- Native runner pointer/wheel legs remain scripted test-cart calls; no real
  OS window input was tested here.
- Existing gate assertion changes for this slice: only the narrow Wasm
  size/sha pins in `test_input_actions.sh` and `test_scene_format.sh`
  (`998,201 B / 38e08d53...` -> `1,000,060 B / 6278cd99...` in Slice 3a,
  then `1,002,440 B / f3556548...` in Slice 3b, then `1,007,870 B / a0a5350e...` in Slice 3c,
  then `1,013,637 B / 8d4542d8...` in Slice 3d); no other
  existing assertion changed.

## Slice 3d — viewport pointer bridge (`web/editor_host.js`)

`createEditorHost` now attaches `pointerdown` on the viewport canvas and
`pointermove`/`pointerup`/`pointercancel` on the window. CSS client coordinates
are mapped linearly into the 128x96 game viewport and forwarded to
`lila_ui_gizmo_pointer_down/move/up`; the runtime performs the VP/ray pick and
drag. `gizmo_drag`/`undo`/`redo`/`snap_toggle` are named actions in
`demo/editor_kit.lilainput` (Ctrl+Shift+Z redo uses the new `ctrl+shift`
modifier string); `editor_kit.lila` uses named actions only. The `--sabotage`
leg of `scripts/test_editor_gizmo.sh` sets `sabotageGizmo`, prints
`SABOTAGE editor-gizmo landed` first, and corrupts the pointer x mapping by
+14 game pixels so handle picking misses and the Node gate fails.
Engine Wasm remains shared and unchanged by the editor page/app; Slice 3d
Wasm is `1,013,637 B` sha256 `8d4542d8...`, editor cart is a separate
`.libyte` (size printed by `scripts/test_editor_gizmo.sh`), and a tiny
no-editor cart is still `108 B`. Node tests use synthetic DOM events; a real
browser still needs a person to check pointer capture feel, CSS/DPR scaling,
gizmo colours, and key repeat.

## Slice 3c — editor shell host (`web/editor_app.html`)

`web/editor_host.js` wraps `createUiHost` and adds a Mosaic viewport and the
TOML save bridge:

- `createEditorHost({ panelCanvas, viewportCanvas, exports, input, window,
  onSave, sabotageEditor })` attaches both canvases. `panelCanvas` receives the
  64x48 RGBA UI panel (`lila_ui_present_rgba`); `viewportCanvas` receives the
  loaded scene rendered through the Mosaic analytic plane
  (`lila_present_frame`) at the cart's screen size (128x96 for
  `editor_kit`, so the Slice 3b oriented `DRAWQ_OBOX` rows draw rotation and
  non-uniform scale correctly).
- On each frame, when `lila_ui_editor_save_seq()` advances, the host reads the
  TOML bytes from OutArena (`lila_ui_editor_export_len/ptr`) and passes the
  text to `onSave(text)`; `web/editor_app.html` puts it in a readonly textarea
  and a "Copy TOML" button copies it to the clipboard.
- `web/editor_app.html` is a static page (no build step): it fetches
  `web/lila.wasm` and `web/editor_kit.libyte` (5,618 B, freshly gated against
  `demo/editor_kit.lila`), `input_actions.js`, `ui_host.js` and
  `editor_host.js`. Click a tree row to select; choose a field row
  (`NAME|POSITION|ROTATION|SCALE|COLOUR`), click the value box and type;
  `W`/`S` move selection, `Escape` clears it, `Q`/`E` cycle fields, and
  `Ctrl+S` exports TOML. The page calls `preventDefault` on mapped keys so
  the browser Save Page dialog does not open on `Ctrl+S`.
- `--sabotage` on `scripts/editor_app_test.mjs` is the gate's anti-vacuous
  switch: `editor_host.js` prints `SABOTAGE editor-shell landed` first and
  corrupts the exported position to `[0.0, 0.0, 0.0]`, so the Node gate fails.
- Engine Wasm is unchanged by the page/app (they are separate static assets):
  `web/lila.wasm` + `runtime/wasm.wasm` are `1,007,870 B` sha256
  `a0a5350e...` with or without the editor page; the editor app cartridge is
  `5,618 B`, and a tiny no-editor cart stays `108 B` with no editor strings.
  Node synthetic DOM tests prove the host logic only; a real browser still
  has to prove pointer hit-testing, keyboard focus, clipboard permission and
  canvas presentation.
- Real-browser verification (`docs/BROWSER_GATE.md`, `scripts/test_browser_pages.sh`,
  Playwright Chromium): covered in Chromium 131 headless. Two host bugs found
  and fixed there: (1) a focused DOM form control (`INPUT`/`TEXTAREA`/`SELECT`/
  `BUTTON`) now keeps its keys — the UI layer ignores those targets and a
  pointerdown on the canvas explicitly focuses it; (2) a key pressed and
  released between two frames is latched until one `pollInput()` write, so
  short taps and taps in text focus are not dropped. `editor_host.js`
  `paintPanel()` now scales the 64x48 frame to the panel backing store.
  Sound output, gamepad/touch hardware, IME and hardware GPU are NOT VERIFIED
  on the cloud machine (see BROWSER_GATE.md).
