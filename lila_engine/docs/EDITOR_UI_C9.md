# Visual Studio Editor UI — Slice C9

Status: C9 (Agent-C). All UI work is in the existing `web/editor.html`; no
engine runtime, compiler, golden manifest, prebuilt Wasm, or existing gate
script was changed. Normal boot stays WebGL2 unless the user picks WebGPU and a
real WebGPU adapter exists. The C5 gate path `?gate=...&c5=1&suite=1` (and the
single `&c5=1` gate path) is unchanged and is re-checked inside the C9 gate
harness.

## What changed in `web/editor.html`

- Topbar:
  - new `build` button (`#c9build`): compiles the current source only. It does
    not hot-swap, does not run, and does not advance or change engine state;
  - existing `run` button still compiles + hot-swaps/cold-boots and runs;
  - new render backend selector `#backend` with `WebGL2` and `WebGPU` options,
    plus a visible reason/status line `#backendreason`.
- Inspector tabs: added `project` and `preview` before the existing `watch`,
  `entities`, `pools`, `sprites`, `pak` tabs. The existing five tabs remain real
  panels and still read live state.
- `project` panel (`#c9ptable`):
  - `open project` opens one `.lila` source through the existing `#file` input;
  - `build` runs the build-only path (`c9BuildOnly`) with no state change;
  - `run` compiles + hot-swaps/cold-boots and runs (`c9.runCount++`);
  - real fields: project name, source bytes, cart bytes, build count, run
    count, last build status, active/saved backend, and the backend reason.
- `preview` panel (`#c9pvtable` + `#c9pvcanvas`):
  - `step +1` advances exactly one paused frame using the same path as the
    topbar `step` button;
  - `reset` cold-resets the current cart (`lila_init`) using the same path as
    the topbar `reset` button;
  - real fields: engine frame, `0x`-prefixed 64-bit state hash
    (`lila_state_hash`), actual backend, stream vertex count, backend reason;
  - `#c9pvcanvas` is a 160x120 preview copied from the active stage canvas
    (WebGL2 canvas when WebGL2 is active, WebGPU-presented `#screen` when
    WebGPU is active). With WebGL2 active the stream is redrawn immediately
    before the copy so a non-preserved WebGL drawing buffer cannot make the
    paused preview black on a later refresh.
- Paused loop: when `running` is false the rAF loop no longer re-renders the
  stream every tick; it only refreshes panels. Single steps, reset, backend
  switching and build/run still render on demand. This removes idle busy-work
  while paused and makes the headless gate fast and stable. The preview panel
  redraws the WebGL2 stream immediately before copying to its 2D canvas, so a
  later paused refresh never copies a cleared drawing buffer (black preview).
- `build()` cold and hot paths now set `paused = false` and reset the pause
  button label when they set `running = true`, so pause state and the loop
  cannot disagree after a cold open or hot swap.

## Existing panels and controls (state after C4/C5 and in C9)

| Panel / control | Real? | What it does |
|---|---|---|
| `watch` | real | decodes registers/globals from live engine memory |
| `entities` | real | entity list + selected entity fields from live memory |
| `pools` | real | pool/vec4 readback from engine exports |
| `sprites` | real | sprite thumbnails built from cart debug report |
| `pak` | real | loads `.lilapak`, verifies regions, draws 3D WebGL2 viewport |
| `project` (new) | real | open one `.lila` project, build-only, run; real counters/bytes |
| `preview` (new) | real | frame/hash/backend/stream readout, 160x120 frame copy, step/reset |
| topbar `run`, `pause`, `step`, `reset`, sample/open/save/share/ref, speed, png | real | existing editor controls |
| topbar `build` (new) | real | compile only; no hot-swap, no frame/state change |
| topbar `#backend` + `#backendreason` (new) | real | WebGL2/WebGPU selection and honest status |
| C5 WebGPU gate path | real, gate-only | `?gate=...&c5=1[&suite=1]`; unchanged, verified by C9 gate |

`web/editor_app.html` (separate Mosaic editor shell) and the VS Code extension
are not changed by C9.

## Backend selector semantics

- Persisted key: `localStorage["lila_backend_c9"]` stores the **requested**
  preference (`webgl2` or `webgpu`). Default when absent is `webgl2`.
- `#backend.value` shows the requested preference. `#backend.dataset.actual`
  and `document.body.dataset.c9Backend` show the **actual** backend in use.
  `#backendreason` shows the reason text and mirrors
  `data-actual` / `data-requested` / `data-available`.
- Normal boot with no saved preference: WebGL2 is active even when a real
  adapter exists. Reason: `WebGL2 active (default); WebGPU available
  (<vendor>/<architecture>); choose WebGPU to switch.` or `WebGL2 active
  (default); WebGPU unavailable: <reason>; ...`.
- Adapter probe: `navigator.gpu` missing -> `navigator.gpu is not available`;
  `requestAdapter()` returns null -> `requestAdapter() returned null`;
  exception -> `requestAdapter failed: ...`; present -> `adapter present
  (vendor/architecture)`.
- Selecting WebGPU with no adapter: actual backend stays WebGL2, no WebGPU
  frame is presented, requested preference `webgpu` is persisted, and the UI
  says `WebGL2 active (fallback); WebGPU requested but unavailable:
  requestAdapter() returned null; backend unchanged (remains WebGL2).`
  After reload the saved preference is restored, actual stays WebGL2, and the
  reason says `saved WebGPU unavailable ... remains WebGL2`.
- Selecting WebGPU with a real adapter: `gpuInit()` runs the real WGSL
  pipelines; actual backend becomes `webgpu`, the selector/body attributes
  change, `renderStream()` presents WebGPU frames through `#screen`, and the
  reason says `WebGPU active (selected); changed from WebGL2 to WebGPU; state
  hashes stay identical to WebGL2.` A GPU init/present failure falls back to
  WebGL2 and reports the error; it never silently claims WebGPU.
- After reload with saved `webgpu` and an adapter present: actual backend is
  WebGPU and the reason says `WebGPU active (restored saved selection);
  previous default was WebGL2; adapter present (...)`. This is the only case
  where normal boot is not WebGL2 without a click in the current session.
- Selecting WebGL2 persists `webgl2`, switches the visible stage back to the
  WebGL2 canvas, and reports the honest change (including the requested-only
  change when the actual backend was already WebGL2).
- Backend switching never calls the engine step path; frame and state hash are
  unchanged by the switch.

## Deterministic click sequence and pinned state hashes

Fixture: `build/c9_editor_ui/c9_project.lila` (generated by the gate script;
`C9PROJECT`, 320x240, `#box` sprite + text + score/t global).

Exact click sequence on a fresh context (engine paused after boot):

1. click `project` tab;
2. set `#file` to `c9_project.lila` (project open, cold boot);
3. pause;
4. click `#c9pbuild` (build-only; frame and hash must not change);
5. click `#c9prun` (run/hot-swap), pause;
6. click `preview` tab; click `#c9pvreset` (frame 0);
7. click `#c9pvstep` five times (frames 1..5);
8. click topbar `#step` three times (frames 6..8);
9. select `webgpu` in `#backend` (no state change), then click `#c9pvstep`
   twice (frames 9..10).

Pinned state hashes (`lila_state_hash` of the engine, 64-bit, `0x` prefixed):

| Checkpoint | Frame | Pinned hash |
|---|---:|---|
| `f0` | 0 | `0x8c4b939a4bf93871` |
| `f5` | 5 | `0x8ab5c1f084f7f5d7` |
| `f8` | 8 | `0x9efc8d1312ff3970` |
| `f10` | 10 (after WebGPU switch) | `0xafec6041838e4f4` |

The harness runs the sequence twice in two fresh browser contexts (same
adapter flags) and requires both runs to produce the exact same four hashes,
and that switching the renderer leaves the frame 8 hash unchanged.

## Gate: `scripts/test_C9_editor_ui.sh`

The gate builds the real engine Wasm (`runtime/src/wasm.zig`), the
`demo/web_probe.lila` C5 cart and the C9 project fixture from the current tree,
then runs `scripts/c9_editor_ui.mjs` headless through Playwright.

- No-adapter launch (default Chromium flags, no WebGPU flags):
  - confirms default launch has no real adapter and reports the explicit
    `requestAdapter() returned null` reason;
  - checks all 7 tabs/panels exist, project and preview panels render real
    values, preview canvas has a drawn frame;
  - selects WebGPU, checks actual stays WebGL2, no WebGPU frame, fallback
    reason quotes the adapter reason, requested preference persists;
  - reloads, checks saved WebGPU fallback reason and selector/actual
    attributes; switches back to WebGL2 and checks the honest change text;
  - no pageerror or console errors.
- Adapter launch (C5 flags: `--enable-unsafe-webgpu --use-angle=swiftshader
  --enable-features=Vulkan --enable-unsafe-swiftshader`):
  - confirms the real `google/swiftshader` adapter is present;
  - default boot is WebGL2, selector defaults to WebGL2, stage visibility is
    the WebGL2 canvas;
  - runs the deterministic click sequence, checks build-only leaves frame/hash
    unchanged, counters/bytes/panels, preview canvas pixels, preview
    frame/hash/backend/stream;
  - switches to WebGPU, waits for a real presented GPU frame, checks actual
    backend/selector/body attributes/reason/localStorage, frame and hash
    unchanged, visible stage is `#screen` and `#screenGL` is hidden; steps two
    more frames and checks `f10`;
  - reloads and checks saved WebGPU restore with real GPU frames; switches
    back to WebGL2 and checks persistence after reload;
  - runs the same click sequence in a second fresh context and compares all
    pinned hashes;
  - runs the C5 gate suite `?gate=web_probe&c5=1&suite=1&minstream=300&tol=1`
    in the same harness run and checks all 7 pinned C5 configs (GL/GPU pixel
    hashes, state hashes, maxDiff, diffCount=0, parity), plus the single gate
    path for `A_f1` (frame 1, knobs 0) with the pinned hashes;
  - no pageerror or console errors on any page.
- Shell checks add the pinned hash text lines and all four screenshot files.
- Clean run measured: **155 harness checks passed, 0 failed; 12/12 shell pin
  checks passed** (C5 suite 7/7 configs plus single gate inside the same run).

### Sabotage leg (`--sabotage`)

Two faults are patched into `web/editor.html`, both are proven landed by
grep, and the harness must exit 1 with both faults reported as `FAIL:` lines;
the gate script then exits 1 (caught). The file is restored in an EXIT trap.

- (a) `c9SelectBackend` adapter guard forced true: silently falls back to
  WebGL2 even when a real adapter exists. Caught by
  `FAIL: adapter: selecting WebGPU switches the real backend`.
- (b) the `entities` panel tab button is removed. Caught by
  `FAIL: no-adapter: all panels exist in tab bar` (and the adapter tab check).

Measured sabotage result: `SABOTAGE landed ...` and `SABOTAGE caught: (a)
adapter WebGPU switch failed and was reported, (b) dropped entities panel was
reported`, exit 1.

## Screenshots (text descriptions)

Screenshots are written to `build/c9_editor_ui/` (ignored build output, not
committed) by the clean gate run. The `--sabotage` leg writes its own failing
run screenshots to the same directory, so run the clean gate last when
inspecting them:

- `shot_no_adapter.png` (default launch, WebGPU requested, no adapter):
  1440x900 editor. Topbar shows `build`, `run`, `resume`, `WebGPU` in the
  selector, and an orange reason reading `WebGL2 active (fallback); WebGPU
  requested but unavailable: requestAdapter() returned null; backend
  unchanged (remains WebGL2).` Left is the hello-pulse source and console;
  center stage shows the checkerboard frame with live HUD counters (frame in
  the 50s, verts 954); right inspector has `preview` active with `step +1` and
  `reset` buttons and the 160x120 preview canvas showing the same checkerboard
  (frame/hash table partly below the fold).
- `shot_project_panel.png` (adapter launch, after project open + build-only):
  topbar selector is `WebGL2`, green reason `WebGL2 active (default); WebGPU
  available (google/swiftshader); choose WebGPU to switch.` Source is
  `c9_project.lila`; stage shows the blue `C9 PROJECT` box on the starfield
  checkerboard (HUD counters show a live frame in the 20s and verts 966).
  `project` tab is active; buttons
  `open project`, `build`, `run`; table shows project `c9_project.lila`,
  source bytes 594, cart bytes 360, builds 3, runs 0, last build `ok`,
  backend `webgl2 (requested webgl2)`.
- `shot_preview_panel.png` (adapter launch, WebGL2, after sequence frame 8):
  topbar selector `WebGL2`, default available reason; status `paused`; source
  `c9_project.lila`; stage HUD counters show a live frame and verts 966.
  `preview` tab is active with `step +1` / `reset`, the 160x120 preview canvas
  shows the mini `C9 PROJECT` frame, and the table begins with `frame 8` under
  `field/value`.
- `shot_webgpu_selected.png` (adapter launch, actual WebGPU, frame 10):
  topbar selector `WebGPU`, green reason `WebGPU active (selected); changed
  from WebGL2 to WebGPU; state hashes stay identical to WebGL2.` Status
  `paused`; source `c9_project.lila`; `preview` tab active; preview canvas
  shows the mini frame; table shows `frame 10`, state hash
  `0xafec6041838e4f4`, backend `webgpu`. The stage canvas (`#screen`) shows
  the WebGPU-presented `C9 PROJECT` frame while `#screenGL` is hidden.

## Honest benefit and what is not covered

Benefit:

- The editor now has a real project-open/build/run/frame-preview flow in one
  page, with explicit build-only that cannot silently change engine state.
- Users with a real WebGPU adapter can switch the visible renderer between
  WebGL2 and WebGPU, and the selection persists. Users without an adapter get
  an explicit, accurate reason and stay on WebGL2; the UI never silently
  pretends WebGPU is active.
- Deterministic click sequence hashes prove the new controls do not alter
  authoritative state and that WebGPU presentation matches the same state
  hashes as WebGL2 for the fixture.
- Pausing no longer burns CPU/GPU re-rendering the stream every rAF tick.

Not covered (not claimed by C9):

- Real human user input timing / playback smoothness / FPS under interactive
  use; the gate uses paused deterministic steps and synthetic clicks.
- Keyboard navigation, focus order, screen-reader/accessibility, color
  contrast, localization, responsive/touch layout.
- A hardware GPU backend: the adapter path runs on Chromium SwiftShader Vulkan
  in this sandbox; no NVIDIA/AMD/Apple GPU was tested, and GPU performance was
  not benchmarked.
- VS Code extension host UI: C4 headless LSP tests are unchanged; no real
  VS Code window was run in C9.
- Multi-file projects, folder trees, build artifact management, file watching,
  or a separate project/build panel beyond one `.lila` source and the new
  inspector tabs.
- `web/editor_app.html` Mosaic shell (unchanged; still covered by its own
  Node tests).
- C5's gate-only parity path is still gate-only for the C5 suite; C9 adds a
  normal-mode WebGPU presentation path but does not change C5's pinned configs
  or tolerance.
