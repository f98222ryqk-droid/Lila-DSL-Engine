# A12.5 — Turbo Rush SSA live host on iPhone: diagnostic and hardening

Page: `lila_engine/web/js_cart_ssa.html` (route `/js_cart_ssa`, production
`https://lila-web-one.vercel.app/js_cart_ssa`).
Branch: `agent/A12.5-ios`. No cart, wasm, compiler, runtime, golden or gate
script changed.

## 1. Symptom

On an iPhone in Safari the menu shows the 3D scene (road, car, trees,
mountains). After typing a name and pressing START ENGINE the race HUD works
(score rises, speed ~92 km/h, hearts, pause/sound, BOOST), but the canvas area
shows only the flat blue sky and the sun glow. The sky is the page background
(`--sky:#9FDDF7`) plus the DOM `.sun`/`.vignette` layers above the canvas, so
the visible result is what you see when the WebGL drawing buffer is no longer
produced: either a lost context (canvas transparent) or a context that only
clears to the sky colour (`0.62, 0.85, 0.96`).

## 2. Root cause status (honest)

**Not proven on the device yet.** The strongest candidate is a silent real
WebGL context loss on the host canvas:

- The cart's own `webglcontextlost` listener (`contextLost = true`, `nogl`
  message) lives in the cart's virtual DOM, not on the real `<canvas id="c">`.
  The host had no listener, so a real context loss was invisible, the host
  kept calling the frame loop and the cart kept drawing into a dead context.
  DOM/HUD mirroring kept running, which matches the report.
- The host sizes the backing store with full `devicePixelRatio`. On an iPhone
  at DPR 3 in a 390x844 CSS viewport that is **1170x2532 = 2,962,440 px**
  (plus MSAA/depth/preserveDrawingBuffer). The original game caps DPR at 2
  (`Math.min(devicePixelRatio, 2)`), i.e. **780x1688 = 1,316,640 px** — 44.5%
  of the pixels, 2.25x fewer. The host was larger than the original game on
  exactly the same device.
- Focusing the name field opens and closing the keyboard/URL bar fires
  `resize`; `liveApplyViewport()` reallocates the large WebGL backing store
  each time. iOS has tight per-context memory limits, so a reallocation around
  START is a plausible trigger.
- The alternative (draws happen but only sky is visible, e.g. driver-specific
  shader/uniform/precision failure) is not excluded.

What proves or rejects it: the `?diag=1` readout below on the iPhone. If
`ctxLost` / `contextlost ev` shows a loss, the candidate is proven. If
`ctxLost: false`, draw counts rise and `glErr` is clean, the loss theory is
rejected and the readout points at the GL state/precision path instead.

## 3. Diagnostic switch (`?diag=1`)

Opt-in overlay, fixed at the bottom, readable on a phone, no console needed.
Inert when `?diag=1` is absent: no element, no timer, no extra GL query, no
per-call opcode ring. Fields:

- `ctxLost`: `gl.isContextLost()` and the host flag.
- `canvas`: backing-store width x height and CSS viewport.
- `dpr`: device DPR, effective DPR, active cap, iOS flag, explicit `?dpr=`.
- `glErr`: `gl.getError()` code and name (diag mode only reads it).
- `lila_js_error_code`: when the wasm exports it (`n/a` otherwise).
- `draws/frame` and `total`: draw calls (opcodes 32/33) counted in the bridge.
- `contextlost ev` / `contextrestored ev`: event counts, age, status message.
- `loop`: live loop state (`running`/`STOPPED`/`idle`), `live.frame`, `framesRun`.
- `resize`: resize event count, age, reason, height-only skips, vp css/backing.
- `viewport`: inner size, visualViewport size/scale/offset, scroll position.
- `canvas dom`: connected flag, id, CSS rect, display, document visibility.
- `last input`: last real event type (+ pointer type), target id/tag, age, count.
- `last5 GL`: last five bridge opcodes with names.
- `gl state`, `mat4`, `readPixels`, `css over canvas @0.5,0.75`, `sky/bg`:
  A12.5c fields, see section 9.

## 4. Context-loss handling

- `webglcontextlost`: `preventDefault()`, records the event, sets
  `live.stopped = true`; the rAF loop stops scheduling.
- `webglcontextrestored`: re-runs `lila_js_glreal_set(1)`, rebuilds the bridge
  GL objects and state from a resource mirror under the **same handle ids**
  the cart holds in wasm memory, re-applies the viewport and resumes the loop.
  The bridge mirror records shader type/source, program shader attachments,
  buffer data copies, uniform location (program, name), uniform last values,
  enabled caps, clear colour, viewport, program/buffer bindings and vertex
  attrib pointers. Normal path issues no extra gl calls.
- The race continues from existing wasm state because the cart's cached
  program/buffer/uniform-cache values stay valid.

## 5. Conservative iOS path (`?dpr=`)

- iOS user agents (iPhone/iPad/iPod, and iPadOS `MacIntel` + touch) cap the
  backing-store DPR at 2. CSS size is unchanged (`width:100%;height:100%`).
  Non-iOS keeps full DPR.
- `?dpr=N` sets the cap explicitly; `?dpr=3` on an iPhone reproduces the old
  uncapped path (same DPR, same pixel count) to prove the cap is the only
  difference.
- Pixels on a 390x844 CSS viewport: old DPR 3 = 1170x2532 = 2,962,440 px;
  new cap 2 = 780x1688 = 1,316,640 px (saves 1,645,800 px, 44.5% remain).
  Other viewports scale by the same 2.25x area factor.

## 7. Touch-time blanking (A12.5b)

Clue from the device: the scene shows at the menu and goes empty when the
screen is touched to play. A Node probe of the SSA wasm cart with a recording
GL bridge started the race through the same touch path
(`lila_js_host_pointer_handle` + `lila_js_host_click_handle`) and got 162
draws/frame at the menu and 233 draws/frame after race start, with
`lila_js_error_code = 0`. So the cart does not clear the screen or stop issuing
GL frames at race start; the failure is in the host/browser layer.

Host fixes (safe for every path, default rendering unchanged):

- iOS height-only resize guard: Safari's toolbar/URL bar fires small
  height-only `resize` events around touch. Reallocating the WebGL drawing
  buffer there is the known iOS blank-canvas path, so on iOS a small
  height-only change keeps the backing store and stretches the canvas with CSS
  (explicit CSS box). Width changes (rotation) and big changes still resize.
  Non-iOS resizes exactly as before.
- Explicit canvas CSS width/height in px on resize + `gl.flush()` after a
  backing-store change, so iOS recomposites the canvas layer.
- `visualViewport` resize/scroll and `orientationchange` also drive the same
  guard; `resize` count and reason show in `?diag=1`.
- iOS system touch gestures blocked: viewport meta
  `maximum-scale=1, user-scalable=no, viewport-fit=cover`,
  `-webkit-touch-callout:none`, `touch-action:none` on the live root/canvas,
  `touchmove`/pinch `gesturestart`/`dblclick`/`contextmenu` `preventDefault`
  outside inputs. Inputs keep native text selection.
- Context restore now also sets the real GL viewport and flushes.

## 8. Diagnostic URL

- `https://lila-web-one.vercel.app/js_cart_ssa?live=1&gl=real&cart=turbo_rush_ssa_html.libyte&wasm=lila_domjs_ssa.wasm&diag=1`
- Old-DPR reproduction on the same build:
  `...&wasm=lila_domjs_ssa.wasm&dpr=3&diag=1`

## 9. A12.5c — device screenshot analysis and GL/CSS proof fields

Sanad's iPhone `?diag=1` screenshot after touching to steer: `ctxLost: false`,
`glErr: 0`, `lila_js_error_code: 0`, `draws/frame: 234`, `loop running`,
`live.frame 119`, `canvas 1640x2096`, `vp 820x1048`, `resize 2 (visual-resize)
skippedHeight 0`, `last input: touchend on c 5.84s ago`, HUD live (score 40).
So context loss, JS/GL error, stopped loop, dead canvas and wrong backing size
are all rejected. Only the flat blue sky + sun glow are visible.

**Sun glow and blue sky come from CSS, not from GL.** In
`demo/turbo_rush/turbo_rush_source.html`: `body{background:var(--sky)}` with
`--sky:#9FDDF7`; `.sun` is a `position:fixed` div with a `radial-gradient` and
`z-index:2` above the canvas; `.vignette` is another `z-index:2` gradient.
The GL clear colour is `(.62,.85,.96)` = `#9ED9F5`, near-identical to `--sky`.
Conclusion from the screenshot alone: the sun glow proves nothing about GL.
The image is equally consistent with the WebGL canvas presenting no pixels at
all (body sky visible through it) as with a GL clear that draws no world.

New `?diag=1` lines (inert without the query string, default path unchanged):

- `gl state`: `getParameter(VIEWPORT)`, `SCISSOR_BOX`, `SCISSOR_TEST`,
  `COLOR_CLEAR_VALUE`, `DEPTH_TEST`, `DEPTH_WRITEMASK`, `CULL_FACE`, `BLEND`
  and blend src/dst.
- `mat4`: per-frame count of `uniformMatrix4fv` uploads and of non-finite
  (NaN/Inf) elements, totals, and the last non-finite value with its uniform
  name (checked in the bridge only when `?diag=1`).
- `readPixels`: one 1x1 `gl.readPixels` RGBA at screen 0.5,0.75 converted to
  GL coordinates.
- `css over canvas @0.5,0.75`: mirrored CSS elements with `z-index > 0` and a
  background/gradient covering that point (for Turbo Rush: `.sun` and
  `.vignette`).
- `sky/bg`: body background colour/image and canvas CSS background + z-index.

## 7. Checks and limits

- `freeze_goldens.sh --check`: 124 files, zero drift.
- `test_fp_rules.sh`: PASS.
- `node --check` on the page script: OK.
- Bridge rebuild exercised with a synthetic fake WebGL (lose/restore, shader,
  program, two buffers, uniforms, state, handle reuse): all pass. This is not
  a real browser.
- NOT run in this environment (no cargo/zig/lilac/Playwright): `cargo test
  --release`, `test_state_gate.sh`, `render_gate.sh --strict`,
  `test_export.sh --checks-only`, `test_vdg_gate.sh`. No file they cover
  changed.
- NOT verified: real iPhone Safari, real context loss/restore, desktop visual
  re-check. Desktop route has no `?diag=1`, non-iOS DPR is unchanged and the
  bridge issues the same GL calls in the same order.
