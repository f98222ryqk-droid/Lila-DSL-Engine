# Slice A12.5c — device diag read, CSS-vs-GL proof fields for the touch-blank bug (2027-01-01)

- Page touched: `lila_engine/web/js_cart_ssa.html` only (opt-in `?diag=1`
  additions), plus this log and `docs/IOS_LIVE_HOST_A12_5.md`. No cart, wasm,
  compiler, runtime, golden, pin, kernel, default or gate script changed.
- **Device read from Sanad's iPhone `?diag=1` screenshot** (after touching to
  steer): `ctxLost false`, `hostFlag false`, `contextlost ev 0`,
  `glErr 0 NO_ERROR`, `lila_js_error_code 0`, `draws/frame 234 (live 234)`,
  `loop running live.frame 119`, `canvas 1640x2096 cvs 820x1048 dpr eff 2`,
  `resize 2 (visual-resize) skippedHeight 0`, `viewport 820x1048 vv 820x1048`,
  `canvas dom connected rect 820x1048`, `last input touchend on c`, HUD live
  (score 40). Context loss, JS/GL error, stopped loop, dead canvas, wrong DPR
  and the toolbar resize guard are all rejected. Only flat blue + sun glow show.
- **Finding from source**: the sun glow is CSS, not GL. In
  `demo/turbo_rush/turbo_rush_source.html` the body background is
  `var(--sky)` (`#9FDDF7`), `.sun` is a fixed `radial-gradient` div at
  `z-index:2` over the canvas, and `.vignette` is another `z-index:2` gradient.
  The GL clear colour `(.62,.85,.96)` is `#9ED9F5`, near-identical to `--sky`.
  So the screenshot does not prove GL drew the sky; the canvas may present no
  pixels at all. Remaining split: non-finite camera/model matrices (world
  draws issue 234 calls, no pixels) vs the canvas not presenting / only
  clearing. The new diag fields tell them apart on the phone.
- **Diag additions** (bridge checks run only when `?diag=1`): `gl state`
  (viewport, scissor box, scissorTest, clear colour, depthTest, depthMask,
  cull, blend src/dst); `mat4` (per-frame upload count, non-finite element
  count, totals, last non-finite value + uniform name); `readPixels` 1x1 RGBA
  at screen 0.5,0.75 in GL coords; `css over canvas @0.5,0.75` (mirrored
  elements with z-index > 0 and a background covering the point); `sky/bg`
  (body background, canvas CSS background/z-index).
- **Checks run**: inline script parse OK; script extract run; `git diff
  --check` clean; `test_fp_rules.sh` PASS; `freeze_goldens.sh --check` 124
  zero drift. NOT run: cargo/lilac/Playwright legs (not present here). NOT
  verified: real iPhone Safari. Need from Sanad: next `?diag=1` screenshot
  after touching to steer.

# Slice A12.5b — iPhone touch blank: resize guard, touch gesture block, extra diag (2027-01-01)

- Merge: `origin/main` (`5d91383`) merged into `agent/A12.5-ios` as `8a9ee99`
  (conflict in `web/js_cart_ssa.html` resolved by keeping BOTH the E10.4b
  `?fastmath=1` diag lines and the A12.5 diag/DPR/context-loss code). `main`
  fast-forwarded to `8a9ee99`. No golden, pin, kernel or default changed.
- **Clue**: the scene shows at the menu, the picture goes empty when the screen
  is touched to play; desktop Chromium 390x844 DPR 3 is fine.
- **Probe**: Node run of `lila_domjs_ssa.wasm` + `turbo_rush_ssa_html.libyte`
  with a recording GL bridge and the host touch path (set name, pointerdown/up
  on `#menu`, click `#menu`): 162 draws/frame at the menu, 233 draws/frame after
  race start, `lila_js_error_code = 0`, `#menu` gets `hidden`, `#hud` shows,
  speed/score rise. The cart does NOT clear the canvas or stop GL at race
  start; the failure is in the host/browser layer. Race start via touch/click
  path is therefore not the cause.
- **Root cause: NOT PROVEN on device.** Remaining candidates, both touch-only on
  iOS Safari: (1) the toolbar/URL bar fires a small height-only `resize` on
  touch and the host reallocates the WebGL drawing buffer (`cv.width/height`),
  the known iOS blank-canvas path; (2) system touch gestures (long-press
  callout / pinch / double-tap zoom / context menu) act on the mirrored DOM
  while a finger steers. Proof: `?diag=1` shows `resize` count + reason,
  `skippedHeight`, canvas/backing/style sizes, visualViewport, loop state,
  frames, last input. If it still fails with `skippedHeight > 0` and no
  height-only backing change, the resize candidate is rejected.
- **Host fixes** (`web/js_cart_ssa.html` only): iOS height-only resize guard
  (keep backing store, stretch with explicit CSS px box; width/rotation and big
  changes still resize; non-iOS unchanged); `gl.flush()` after a backing-store
  change; `visualViewport` resize/scroll + `orientationchange` drive the same
  guard; viewport meta `maximum-scale=1, user-scalable=no, viewport-fit=cover`,
  `-webkit-touch-callout:none`, `touch-action:none` on live root/canvas, and
  `preventDefault` for touchmove/pinch/gesture/dblclick/contextmenu outside
  inputs. Context restore also re-sets the real GL viewport and flushes.
- **Diag additions** (still inert without `?diag=1`): loop state + `live.frame`
  + `framesRun`; resize count/age/reason/skippedHeight/vp css+backing; inner vs
  visualViewport size/scale/offset + scroll; canvas connected/id/rect/display/
  visibility; last input type (+pointer type)/target/age/count.
- **Checks run**: script parse OK for both inline scripts; merge resolved with
  both fastmath and A12.5 code present; `test_fp_rules.sh` PASS;
  `freeze_goldens.sh --check` 124 zero drift; `test_e10_4b.sh` artifacts +
  zero-drift + fp PASS (its export/live legs fail only: no `lilac` binary, no
  Playwright); `git diff --check` clean. NOT run: `cargo test --release`,
  `test_state_gate.sh`, `render_gate.sh --strict`, `test_export.sh
  --checks-only` (no cargo/lilac), `test_a12_4.sh`/live browser (no Playwright),
  `test_vdg_gate.sh` (pre-existing Turbo Rush report pin mismatch, untouched).
  NOT verified: real iPhone Safari. Need from Sanad: screenshot of `?diag=1`
  now.

# Slice A12.5 — Turbo Rush SSA live host on iPhone: diagnostic + context-loss recovery + iOS DPR cap (2026-12-30)

- Page touched: `lila_engine/web/js_cart_ssa.html` only. Branch `agent/A12.5-ios`
  (commit 3e7e75f). No cart, wasm, compiler, runtime, golden or gate script edit.
- **Symptom/evidence**: menu 3D scene renders; after START ENGINE on iPhone
  Safari only `--sky` body background + DOM `.sun` glow show, while DOM/HUD
  logic continues. Host had no real `webglcontextlost` listener (the cart's
  listener is on its virtual DOM), and backing store used full DPR 3
  (1170x2532 = 2,962,440 px on 390x844) vs the original game's own cap 2
  (780x1688 = 1,316,640 px, 44.5%, 2.25x fewer).
- **Root cause: NOT PROVEN on device.** Strongest candidate: silent real WebGL
  context loss (e.g. iOS reallocation/memory pressure on resize/keyboard).
  Alternative (draws run but sky only, driver/shaders) not excluded. Proof is
  the `?diag=1` readout on the phone: `ctxLost`/`contextlost ev` > 0 proves the
  loss; clean values reject it.
- **Diagnostic `?diag=1`** (inert when absent: no DOM, no timer, no GL query,
  no opcode ring): shows `gl.isContextLost()`, canvas/CSS size, device/effective
  DPR and cap, `gl.getError()`, `lila_js_error_code()`, bridge draws/frame and
  total, `webglcontextlost`/`webglcontextrestored` event counts/age/message,
  and last 5 GL opcodes. `stepFrame`/`liveLoop` call `glBridge.beginFrame()`.
- **Context-loss fix**: host listens on real canvas; lost -> `preventDefault()`
  and stop live rAF loop; restored -> re-run `lila_js_glreal_set(1)`, rebuild
  all GL objects/state from a bridge mirror (shaders+sources, program
  attachments, buffer data copies, uniform locations/last values, caps, clear
  colour, viewport, bindings, attrib pointers) under the same handle ids the
  cart caches in wasm, re-apply viewport, resume loop. Normal path keeps the
  same GL calls/order; added bookkeeping only.
- **iOS DPR path**: iOS UA caps backing store DPR at 2 (CSS size unchanged);
  full DPR elsewhere. `?dpr=N` explicit override (e.g. `?dpr=3` reproduces old
  value on iPhone). Pixels 390x844: old 2,962,440 -> new 1,316,640 (-44.5%).
- **Deployed** to Vercel project `lila-web`, deployment
  `dpl_GxLaEiJVcQiyY3fgSpacDNMrfgc5` (READY, production alias
  `lila-web-one.vercel.app`). Diagnostic URL:
  `https://lila-web-one.vercel.app/js_cart_ssa?live=1&gl=real&cart=turbo_rush_ssa_html.libyte&wasm=lila_domjs_ssa.wasm&diag=1`
  (old-DPR repro adds `&dpr=3`).
- **Checks run**: `freeze_goldens.sh --check` 124 files zero drift;
  `test_fp_rules.sh` PASS; inline script `node --check` OK; synthetic fake-GL
  harness for bridge lose/restore passes 25/25 (shader/program/buffers/uniforms/
  state/handle reuse; not a real browser); `git diff --check` clean.
- **NOT run** (no cargo/zig/lilac/Playwright in this environment): `cargo test
  --release`, `test_state_gate.sh`, `render_gate.sh --strict`,
  `test_export.sh --checks-only`, `test_vdg_gate.sh`. **NOT verified**: real
  iPhone Safari, real context loss/restore, desktop visual re-check. Need from
  Sanad: screenshot of the `?diag=1` readout at race start (and with `&dpr=3`).
  Doc: `lila_engine/docs/IOS_LIVE_HOST_A12_5.md`.

## C8b claim — transport state before coding (2026-12-29, Agent-C)

- `runtime/src/netcode.zig` is the socket-free C8 core (max state 400 bytes,
  max packet 528 bytes, 22 named error codes); it must stay socket-free.
- `netcode_transport.zig` is the in-process reference simulator; `probe_netcode.zig`
  runs two clients + authority in one process; C8 docs list real TCP/WebSocket,
  local discovery and engine/timetravel wiring as not covered.
- `runner.zig` has only the older `--net2` in-process rollback harness; there is
  no socket transport and no `--net` engine option yet. The existing state gate
  uses the default single-process runner path and must not move.
- `timetravel.zig` provides `Snapshot.capture/restore/serialize` and
  `stateHash(frame)`; engine ticks go through `engine.frame()` with input at
  `core.ADDR_INPUT` and the frame counter at `core.ADDR_FRAME`.
- C8b claim commits only this row and survey; C8b code starts on `agent/C8b`.

# Slice C9 — editor UI: project open, build, run, preview, backend selector (2026-12-29, Agent-C)

Status: implemented, gated, accepted. Claim commit on `main`: `3947c51`
(added C8b carry-forward row to `BACKLOG.md`, C9 lock row, and the survey
below). Slice commit is on `agent/C9` (see final bookkeeping commit for the
merged SHA).

## What changed

- `web/editor.html`
  - topbar `#c9build` build-only button (compile, no hot-swap, no state change);
  - topbar `#backend` selector (WebGL2/WebGPU) + `#backendreason` status line;
  - `project` tab: open project (one `.lila` via `#file`), build-only, run;
    real project/source/cart/build/run/state/backend fields;
  - `preview` tab: step +1 / reset, 160x120 preview canvas copied from the
    active stage canvas, frame, `0x` state hash, actual backend, stream verts,
    backend reason;
  - backend probe/switch logic: persistent requested preference in
    `localStorage["lila_backend_c9"]`; actual backend is WebGL2 unless a real
    adapter exists and WebGPU init succeeds; no-adapter, saved-fallback and
    init-failure reasons are visible; normal boot stays WebGL2 by default;
  - paused rAF loop no longer re-renders the stream every tick (on-demand
    render only); cold/hot build paths now clear `paused` and reset the pause
    button when setting `running = true`; preview panel redraws the WebGL2
    stream immediately before copying to its 2D canvas so a cleared drawing
    buffer never leaves a black preview;
  - C5 gate path `?gate=...&c5=1&suite=1` / single `&c5=1` untouched and
    re-verified byte-for-byte via its pins in the C9 gate harness.
- New gate files: `lila_engine/scripts/test_C9_editor_ui.sh` and
  `lila_engine/scripts/c9_editor_ui.mjs`. The shell builds the current engine
  Wasm, `demo/web_probe.lila` cart and `c9_project.lila` fixture, installs
  Playwright/libs if needed, runs the harness, verifies pinned hash lines and
  screenshots, and implements `--sabotage`.
- Docs: `lila_engine/docs/EDITOR_UI_C9.md` (panels/controls, selector semantics,
  click sequence + hashes, screenshot text descriptions, benefit, limits).

## Deterministic hashes (measured, pinned in shell and harness)

Click sequence on a fresh paused context: project tab -> open `c9_project.lila`
-> pause -> build-only -> run/pause -> preview tab -> reset -> 5 preview steps
-> 3 topbar steps -> select WebGPU (no state change) -> 2 preview steps.

- frame 0: `0x8c4b939a4bf93871`
- frame 5: `0x8ab5c1f084f7f5d7`
- frame 8: `0x9efc8d1312ff3970`
- frame 10 (after WebGPU switch): `0xafec6041838e4f4`

Two fresh contexts in the same harness run produce identical hashes; switching
the renderer leaves frame 8 unchanged.

## Gate results

- `bash lila_engine/scripts/test_C9_editor_ui.sh`: **155 harness checks passed,
  0 failed; 12/12 shell pin checks passed**. No-adapter leg (default Chromium)
  and adapter leg (SwiftShader Vulkan) both clean: panels exist, selector
  reports no-adapter fallback and real adapter switch correctly, persistence
  across reload works, preview canvas is drawn, C5 suite (7/7 configs) and C5
  single gate (`A_f1`) pass inside the same run, zero page/console errors.
- `--sabotage`: patches (a) silent WebGL2 fallback with a real adapter and
  (b) dropping the entities panel tab; both patches land, harness exits 1 with
  both failures reported, gate exits 1 (`SABOTAGE caught`), file restored.
- Full battery before accept (run on this slice): `cargo test --release`
  464 lib + 195 bin pass, 2 ignored; `test_state_gate.sh` 90/90 + 9/9;
  `test_fp_rules.sh` pass; `render_gate.sh --strict` 26/26 ALL GREEN;
  `freeze_goldens.sh --check` 124 zero drift; `test_C5_webgpu.sh` 10/0;
  C9 gate clean 155/0 + 12/12 and sabotage caught (rc=1).

## Screenshots (text descriptions; stored ignored under `build/c9_editor_ui/`)

- `shot_no_adapter.png`: WebGPU selected in topbar, orange fallback reason
  `WebGL2 active (fallback); WebGPU requested but unavailable:
  requestAdapter() returned null; backend unchanged (remains WebGL2).`;
  preview tab with step/reset and the checkerboard preview canvas; live HUD
  frame counter.
- `shot_project_panel.png`: WebGL2 default, green reason WebGPU available
  (google/swiftshader); stage shows blue `C9 PROJECT` box; project tab table:
  `c9_project.lila`, source 594, cart 360, builds 3, runs 0, last build ok,
  backend webgl2.
- `shot_preview_panel.png`: WebGL2, paused, preview tab with the mini frame in
  the 160x120 canvas, table starts `frame 8`.
- `shot_webgpu_selected.png`: WebGPU selected, green reason `WebGPU active
  (selected); changed from WebGL2 to WebGPU; state hashes stay identical to
  WebGL2.`; preview tab table shows `frame 10`, state hash
  `0xafec6041838e4f4`, backend `webgpu`; mini preview frame visible.

## Not covered / limits

- Real user input timing, interactive smoothness/FPS, keyboard navigation,
  accessibility, color contrast, touch/responsive layout.
- Real hardware GPU: SwiftShader Vulkan only; no GPU benchmark.
- Multi-file project/folder management; project is still one `.lila` source.
- VS Code host UI unchanged (C4 headless LSP only); `web/editor_app.html`
  Mosaic shell unchanged.
- C5 gate path remains gate-only for C5 parity; C9 adds normal-mode WebGPU
  presentation but does not alter C5 pins or tolerance.

## C9 claim — editor UI state after C4 and C5 (2026-12-29, Agent-C)

### `web/editor.html` today

- Topbar: sample selector (`hello pulse`, `bouncer`, `starfield (vec4 pools)`,
  `voidrunner (the game)`), `run` (compile + hot-swap/cold boot), `auto`, `pause`,
  `step`, `reset`, `save state`, `load state`, speed selector, `png`, `open`
  (one `.lila`/`.txt` source via hidden `#file`), `save` (source download),
  `.libyte` download, `share`, `ref`, status. The source editor has syntax
  highlighting, autocomplete, find bar, clickable error lines, and a console.
- Left: `#left` source editor + console. Right stage: `canvas#screen`
  (Canvas2D fallback), `canvas#screenGL` (WebGL2 stream renderer), `canvas#pakcv`
  (pak tab WebGL2 viewport), hidden `#gateout`, HUD (frame/fps/ents/verts/dropped/
  denied/underrun), key chips, sparkline.
- Inspector tabs: `watch`, `entities`, `pools`, `sprites`, `pak` — all real
  panels reading live memory/exports; `pak` loads a `.lilapak` and draws the 3D
  viewport; `watch/entities/pools` decode the engine memory map; `sprites` draws
  sprite thumbnails. `#tabs` is driven by one click loop and `refreshPanels`.
- Normal boot: `glInit()` WebGL2 stream renderer if available, otherwise the
  Canvas2D flat-color fallback. Normal editor has no project concept beyond one
  `.lila` source; open/save work on one file; no explicit build-only button, no
  frame-preview panel with state hash, and no backend selector. The stage canvas
  is the only frame preview.
- WebGPU path today (C5): `gpuInit()` + `renderStreamGPU()` + WGSL shaders exist
  in `editor.html`, but are **gate-only** and offscreen: `?gate=...&c5=1&suite=1`
  (or single `&c5=1`) runs the C5 parity suite/gate through `runC5Suite()` /
  `runC5Gate()`, which boots the real engine, renders the same stream on WebGL2
  and WebGPU, and reads both frames. Normal editor boot never calls
  `gpuInit()`/`renderStreamGPU()` and keeps WebGL2. C5 pins 7 configs with 1 LSB
  pixel tolerance; docs/WEBGPU_C5.md says editor UI backend selection is not
  covered by C5.
- `web/editor_app.html` (Slice 3c/3d): separate static Mosaic editor shell —
  `canvas#viewport` (Mosaic obox viewport through `editor_host.js` /
  `lila_present_frame`), `canvas#panel` (64x48 LILA UI frame), time-travel bar
  (`lila_timetravel_*`), material preview controls, scene TOML textarea + copy;
  real in Node synthetic-DOM tests (`editor_app_test.mjs` 20/20,
  `editor_gizmo_test.mjs` 14/14).

### VS Code extension after C4

- `editors/vscode-lila/` is plain CommonJS `extension.js` (no npm deps/build):
  spawns `lilac lsp --stdio`, forwards JSON-RPC, registers documentSymbol
  (nested children mapped), definition, hover, completion providers for
  `.lila`/`.lua`, and command `lila.restartServer`; `package.json` contributes
  languages, TextMate grammar, `lila.lilacPath` setting, restart command.
- C4 (`7f6a076`) added hover/completion/nested-symbol mapping and the headless
  test `scripts/test_C4_vscode_lsp.sh` (28/0) with a mocked `vscode` module and
  the real `lilac lsp` process. No webview, no editor UI panels; real VS Code
  extension host was NOT run (missing Electron GUI libraries/Xvfb).
- C5 (`faa164c`) added the browser WebGPU parity leg and its docs; it did not
  change the editor's normal renderer selection.

## C9 claim decisions (2026-12-29, Agent-C)

- C9 stays in `web/editor.html` and must not alter the gate path
  `?gate=...&c5=1&suite=1`; normal boot stays WebGL2 unless the user picks
  WebGPU.
- Carry-forward C8b row added to `BACKLOG.md`; C8b is not started.

# Slice C8 — transport-agnostic multiplayer core + in-process reference transport (2026-12-29, Agent-C)

## What exists today for networking (survey)

- Zig runtime: no socket layer, no network module, no Wasm socket imports. The
  simulation is deterministic flat memory; the shipped Wasm module exports
  snapshot/history ABI in `wasm.zig`/`lila_c.zig`, and can compute state and
  hashes with no network at all. It cannot open sockets or WebSockets; a host
  must bridge any network bytes.
- Deterministic primitives already present: `runtime/src/timetravel.zig`
  (`Snapshot.capture/restore`, `stateHash`, LSA1 serialize/parse/restore),
  `runtime/src/hostopt.zig` (LDL1 `deltaSave`/`deltaLoad`, delta history ring),
  and `runtime/src/runner.zig` `--record`/`--replay` with LIR2 movies and hash
  chains. None of those had a transport or multi-client authority.
- Host-side C references: `hosting/net/lilanet.c` (393 lines, 8 players, fake
  deterministic arrival schedule, input-delay and zero-delay modes, 64-slot
  LDL1 delta ring, rollback, referee hash chain; docs report ~1.02 ms mean
  rollback, 240 B/s/player, 12 B/s gossip). `hosting/net/lilanet_udp.c` (624
  lines, POSIX UDP loopback, 3 peers, hello/input/hash gossip, no full resync,
  slot pinned at first contact). `scripts/net_rig.sh` runs 3 UDP peers on
  `demo/demo17.libyte` with manual bootstrap endpoints; `hosting/net` has no
  discovery layer and there is no built-in TCP transport.
- So before C8: no Zig transport-agnostic core, no versioned snapshot/delta
  format owned by a Zig core, and no in-process two-client deterministic gate.

## What was built

- `runtime/src/netcode.zig` — socket-free core (imports only `std` memory/integer
  helpers, no posix/net/@cImport): 8-byte deterministic input commands, `LC8S`
  snapshot format v1, `LC8D` delta format v1 with base tick/base hash and entry
  limits, `LC8N` packet format v1, authority, client prediction and rollback,
  22 named error codes. Limits: MAX_PLAYERS 4, MAX_STATE_BYTES 400,
  MAX_SNAPSHOT_BYTES 512, MAX_DELTA_BYTES 256, MAX_DELTA_ENTRIES 32,
  MAX_PACKET_BYTES 528, HISTORY_TICKS 64, MAX_ROLLBACK_DEPTH 16, MAX_JOIN_LEAD 8.
- Rollback restores authoritative state through `Sim.restoreFn` and replays
  pending local commands through `stepTick`, the same deterministic tick path
  used by prediction and authority stepping; it does not add a second replay
  implementation and does not call the engine LIR2/LDL1 code.
- `runtime/src/netcode_fixture.zig` — deterministic f32 fixture (84-byte state,
  two scripted players) behind the `Sim` callbacks.
- `runtime/src/netcode_transport.zig` — in-process reference transport with
  tick latency, deterministic packet loss, FIFO delivery, duplicate INPUT
  packets, counters, MAX_INFLIGHT 512. No sockets.
- `runtime/src/probe_netcode.zig` — 23 error checks and two 120-tick scenarios:
  two clients vs one authority, client B joins at tick 24, barriers at ticks
  60 and 120 under 0% and 10% loss.
- `scripts/test_C8_multiplayer.sh` — gate; `docs/MULTIPLAYER_C8.md` — full
  format/type/error/limit/security/not-covered reference.

## Decisions (Sanad)

- Keep canonical chunk-id load order for C7 for now; it stays deterministic.
- Carry-forward C7b row added to `BACKLOG.md` for wiring the chunk boundary into
  `.lilapak`/asset loading and `engine.frame()`, with a nearest-first priority
  option; decide at that slice. C7b not started.
- C8 reference transport is in-process (allowed by the slice requirements), not
  TCP/WebSocket; the client has an explicit `join_lead` option (2*latency = 4
  in the gate) so its first command tick lines up with the authority step.
  Stale authoritative state is re-ACKed so a lost ACK cannot stall the stream.

## Measured (gate clean run: 100 passed, 0 failed; sabotage exits 1, both caught)

- Probe (ReleaseFast, shared VM, 23 error checks + two scenarios): 3 ms wall;
  per-tick CPU not isolated. Core Wasm object (wasm32-freestanding,
  ReleaseSmall): 193 bytes; shipped engine Wasm unchanged (delta 0).
- 0% loss: authority hash frame 60 `0xb104d6e1101a9faa`, frame 120
  `0x50115096b533034b`; clients A and B match exactly at both frames; B joins
  from snapshot tick 24; max rollback depth 3 both; rollbacks 72/75; rollback
  frames 215/223; snapshots sent 16, deltas sent 224; authority inputs 212,
  duplicate inputs ignored 212, conflicts 0, late 0; packets 910 sent / 0
  dropped / 904 delivered; wire bytes 38,408 attempted (320.1 B/tick), 38,140
  delivered (317.8 B/tick).
- 10% loss: authority hash frame 60 `0xb104d6e1101a9faa`, frame 120
  `0x36d49672e946b2de`; clients A and B match exactly at both frames; max
  rollback depth 3 both; rollbacks 61/69; rollback frames 182/205; snapshots
  sent 14, deltas sent 224; authority inputs 209, duplicate ignored 174,
  conflicts 0, late 0; 96/876 packets dropped, 774 delivered; wire bytes 37,730
  attempted (314.4 B/tick), 33,072 delivered (275.6 B/tick). The loss-10
  frame-120 authority hash differs from loss-0 because 3 accepted inputs had
  both duplicate copies dropped; convergence to authority is still exact.
- Sabotage (a) duplicate input applied twice: landed (stepTick applies twice);
  caught, pinned hashes changed. Sabotage (b) silent last-delta-field drop:
  landed (applyDelta skips last entry memcpy); caught, client/authority hashes
  diverge. Both legs restored the core via EXIT trap; core matches clean.

## Honest gaps / not covered

Real internet transport, NAT traversal, encryption/TLS, authentication,
anti-cheat, WebSocket in the browser, LAN discovery, engine VM/LIR2/LDL1 wiring,
and a real two-process socket gate are not covered. The gate runs two clean
probe processes only to prove byte-identical determinism; the reference
transport is in-process. See `docs/MULTIPLAYER_C8.md` for the full list.

# Slice C7 — deterministic world chunk streaming (2026-12-29, Agent-C)

- **What exists today**: scenes are compile-time data (`.lilascene` parsed by
  `compiler/src/scene_format.rs`, baked into `.libyte` entities/spawns; runtime
  spawns all nodes at `init`); the world is a fixed `game_world_w/h` playfield
  and entity slots have fixed profile caps. `.libyte` is loaded whole into a 1 MB
  static blob. `asset.zig` is a whole static plane outside `c.mem` (16/64/128 MB)
  filled at boot, never hashed/snapshotted, read by `asset(i)`; `pak.zig`
  borrows the host `.lilapak` buffer, verifies every digest at `lila_pak_load`
  and serves zero-copy MESH/RIG1/region views; the browser export fetches the
  whole `game.lilapak` at boot. Ogg/Vorbis/Opus "streaming" is audio decoding
  only. `phys3d` is a cart-built collision world outside `c.mem`. No chunk
  residency or unload exists today. A streaming boundary belongs between the
  content source (pak regions / host asset blob / future IO) and world
  tables/draw submission, outside `c.mem`; C7 implements that boundary policy
  as a runtime law module, not an IO adapter or engine-frame wiring.
- **What**: `runtime/src/world_stream.zig` (fixed row-major chunk grid; f32
  centre distance with load/unload radius hysteresis; one active build; lowest
  needed chunk id first; `frame_budget` work units per tick; fixed
  `[MAX_RESIDENT]Slot` table outside `c.mem`; `visible()` returns declared
  placeholder until `.loaded`; staged partial buffer never visible; FNV-1a 64
  `frameHash`; 8 named error codes; no heap allocation). Fixture
  `runtime/src/world_stream_fixture.zig`: 128 x 128 world, 8 x 8 = 64 chunks,
  chunk size 16, radii 28/36, budget 8, build cost 16, max resident 24;
  circular camera radius 44 in f64 accumulator rounded to f32; 5-station dwell
  path. Probe `runtime/src/probe_world_stream.zig`; gate
  `scripts/test_C7_streaming.sh`; docs `docs/WORLD_STREAMING_C7.md`.
- **Options**: `world_w=128`, `world_h=128`, `chunk_size=16`, `load_radius=28`,
  `unload_radius=36`, `frame_budget=8`, `max_resident=24` (1..=32).
  **Error codes**: 0 OK, -1 NOT_INIT, -2 BAD_OPTIONS, -3 WORLD_TOO_LARGE,
  -4 SPEC_MISMATCH, -5 RESIDENT_CAP, -6 BAD_CAMERA, -7 EVENT_CAP; all
  exercised (`ERRORS ok=10/10`).
- **Numbers**: `C7 RESULT: 49 passed, 0 failed`; 720-tick circular path (3
  loops) = 177 loads / 166 unloads / 343 events in pinned order; peak resident
  chunks 13 (cap 24), peak resident bytes 1,196, loop-end resident bytes
  1012/1012/1012, manager fixed 3,024 B, no heap alloc; pending frames 177
  (circle), 675 (dwell budget 1), 45 (dwell budget 8), half_built=0 in all;
  11 pinned frame hashes (e.g. frame 0 `0x3BF05AFAA689D648`, frame 719
  `0x88F7016D57202C48`); dwell budget 1 vs 8: same 45 loads / 36 unloads, order
  hash `0xBFD66E65A267EE2A`, state hash `0x65C02FED3DC3470E`; clean probe binary
  run ~5-7 ms wall on shared VM (simulated build work, not IO). Two clean runs
  byte-identical.
- **Sabotage (gate exits 1, both caught)**: (a) `unloadIndex` reversed
  (`return nu - 1 - order;`) -> dwell unload order changes (starts
  `18,17,16,10,...`); the circular path unloads at most one chunk per tick so
  its unload string does not move; (b) `frame_budget` replaced by
  `0xFFFFFFFF` -> pending_frames 0 and frame-0 hash `0xBF5E9F2131E90EB6`.
- **Wasm size**: unchanged/delta 0 — `world_stream.zig` is not imported by
  `wasm.zig`; no shipped ABI or feature knob in this slice, so no feature-on
  Wasm build exists. No golden/gate assertion changed.
- **NOT VERIFIED**: real filesystem/network FS/async IO/threads; real large
  assets (80-byte visible record, simulated cost units); `.lilapak`/`.libyte`/
  asset-plane/engine.frame integration; entity spawn/despawn, collision, LOD,
  texture/mesh residency; failed-read recovery; nearest-first priority or
  prefetch; production streaming speed/memory.

# Slice C5 — native browser WebGPU backend leg + WebGL2 parity (2026-12-29, Agent-C)

- **Native rendering backend today**: WGSL shaders live in
  `lila_engine/runtime/src/display_epilogue.wgsl`, `modal_mesh_twin.wgsl`,
  `modal_mesh_terrain.wgsl`, `pbr_material.wgsl`, `postfx.wgsl`, generated
  `build/render_gate/**/generated_renderer.wgsl`, and embedded strings in
  `lila_engine/hosting/examples/wgpu_host/src/main.rs`. The native WebGPU
  renderer is the Rust crate `hosting/examples/wgpu_host` (`lila_wgpu_host`,
  wgpu 30, `vulkan`+`wgsl`, 9,122-line `main.rs`, 12-leg `verify_gpu.sh`); it
  needs a Vulkan ICD and did not run here (`~/tools/lavapipe`, system
  `/usr/share/vulkan/icd.d`, and a built host binary are absent, so
  `verify_gpu.sh` exits 3 SKIP). The browser renderer is `web/editor.html`
  WebGL2 (`glInit`/`renderStreamGL`) plus its separate WebGL2 pak viewport;
  before C5 there was no browser `navigator.gpu` path. Carts do not select
  WebGL vs WebGPU: the host selects the backend, and the five
  `lila_render_knobs` bits are the cart-visible renderer contract (bit 0
  zbuf3d is stream-content and must be set before frames; bits 1..4 are
  framebuffer-only). C5 adds a gate-only WebGPU arm in `editor.html`
  (`?gate=...&c5=1&suite=1`); normal editor boot still picks WebGL2, and
  `lila_wgpu_host` is a separate program.
- **Playwright Chromium here**: Chromium 161.0.8219.4 headless shell is cached
  under `~/.cache/ms-playwright`. The base image lacks Chromium shared libs
  and fonts; C5's gate installs Debian bookworm debs unprivileged for
  libglib/libX11/libxcb/libXrender/libXau/libXdmcp and uses the existing
  `~/sysroot` DejaVu/fontconfig tree (with a generated `fonts.conf`).
- **Adapter probe (exact)**: on a localhost page, default headless shell gave
  `{"secure":true,"hasGpu":true,"adapter":null}`. With
  `--enable-unsafe-webgpu --use-angle=swiftshader --enable-features=Vulkan
  --enable-unsafe-swiftshader` it gave
  `{"secure":true,"hasGpu":true,"adapter":{"hasInfo":true,"vendor":"google","architecture":"swiftshader","device":"","description":"","features":["depth32float-stencil8","rg11b10ufloat-renderable","bgra8unorm-storage","texture-compression-bc","core-features-and-limits"]},"device":true}`.
  With `--use-vulkan=swiftshader --disable-vulkan-surface
  --enable-webgpu-developer-features` device was `0xc0de`, description
  `SwiftShader Device (Subzero)`. This is a real `navigator.gpu` device on the
  SwiftShader software Vulkan adapter, not hardware GPU. The full Chromium
  binary did not launch in the probe; headless shell is the working target.
- **C5 changes**: `web/editor.html` adds WGSL modules `GPU_WGSL_SKY`,
  `GPU_WGSL_TRI_L`, `GPU_WGSL_TRI_G`, `GPU_WGSL_POST`, `gpuInit()`,
  `renderStreamGPU()` (same 14B stream, ping-pong + depth24plus + gamma LUT
  textures + readback), and `runC5Gate()`/`runC5Suite()`; a `gateFreeze` flag
  stops the rAF loop while the gate holds offline frames. New
  `scripts/c5_webgpu_parity.mjs` serves `web/`, fresh `lila.wasm`, and the
  cart over localhost and collects `GATEJSON`. New
  `scripts/test_C5_webgpu.sh` builds `runtime/src/wasm.zig` and
  `demo/web_probe.lila` fresh, bootstraps Playwright/Chromium + libs/fonts,
  runs the suite with timeout, and checks exact pins. `docs/WEBGPU_C5.md` has
  the full record.
- **Parity (7 configs, 512x512, 414 stream verts, fresh engine each)**:
  A_f1 knobs0 frame1 GL `b23ded943cf165d7` GPU `61fd14c23545d256` maxDiff 1;
  B_f1 knobs1 frame1 GL `cd54e60f5f93e2ee` GPU `b0fbe21e1252dc7b` maxDiff 1;
  C_f1 knobs14 frame1 both `2c65970ab6a8a63e` maxDiff 0;
  E_f1 knobs16 frame1 both `8006df079bb3d641` maxDiff 0;
  F_f1 knobs30 frame1 both `d1e1f614b57a0097` maxDiff 0;
  A_f4 knobs0 frame4 GL `c7170c8802cdb717` GPU `a4daab818ed14b16` maxDiff 1;
  E_f4 knobs16 frame4 both `3be4063c65657195` maxDiff 0.
  State hashes: frame1 `698aedff78f4af0a`, frame4 `ca29596d57d13757`.
  Tolerance is 1 LSB per RGB channel: the A/B frames differ on 11 gradient
  pixels (`[406,125]` first/worst) from f32 interpolation rounding between
  GLSL and WGSL on SwiftShader; zero pixels exceed tolerance 1, all integer
  legs are bit-identical. Gate result **10 passed, 0 failed**. Sabotage moves
  one WebGPU stream vertex 64 px (patch proven in `web/editor.html`), fails
  the parity gate, restores the file, exit **1** (caught).
- **Honest coverage / not covered**: browser WebGPU covers the flat stream
  pass (checker/dusk sky, z depth, gradient/pattern, legacy/gamma LUT
  blending, additive, dither, vignette, all five knobs, frames 1 and 4,
  state hash); it does not cover textured atlas/PGX pass 2.5, the 3D pak
  viewport, Canvas2D fallback, or in-editor backend selection. Native wgpu
  host (`verify_gpu.sh`) did not run (no Vulkan ICD). Real hardware GPU is
  still needed: the adapter that ran is SwiftShader CPU Vulkan; hardware
  driver interpolation/timing and hardware-specific pins are unverified.

# Slice C4 — headless VS Code extension tests for D1a LSP features (2026-12-29, Agent-C)

- **VS Code extension today (before C4)**: `lila_engine/editors/vscode-lila/`
  (`extension.js`, `package.json`, `language-configuration.json`,
  `syntaxes/lila.tmLanguage.json`, `README.md`); plain CommonJS, no npm deps,
  no build. `activate()` makes a DiagnosticCollection + OutputChannel;
  `startServer()` reads config `lila.lilacPath` (default `lilac`), uses the
  first workspace folder as cwd, and runs
  `child_process.spawn(lilacPath, ['lsp','--stdio'], {cwd, stdio:['pipe','pipe','pipe']})`.
  It frames JSON-RPC with Content-Length itself, sends `initialize`
  (processId, rootUri, capabilities) + `initialized`, forwards
  didOpen/didChange/didClose, decodes publishDiagnostics, and reopens open docs
  on restart. Declared client features before C4: initialize capabilities only
  synchronization/documentSymbol/definition; providers only documentSymbol and
  definition for lila+lua; command `lila.restartServer`; package contributes
  `.lila`/`.lua` languages, grammar, `lila.lilacPath`, restart command. The
  symbol provider kept only top-level entries (no children; kind 12 -> Function
  else Variable); no hover or completion provider. Tests before C4:
  `scripts/test_lsp.sh` only statically checked the extension JSON and ran
  `node --check extension.js`; its Python transcript talks directly to the
  server; no test loaded/ran `extension.js`. README said it was not run in a
  real VS Code session.
- **C4 changes**: `extension.js` now maps nested `children` recursively with
  LSP SymbolKind 1..26 -> VS Code 0..25, registers HoverProvider (plaintext
  server value in MarkdownString + range) and CompletionItemProvider (labels
  preserved sorted; kinds mapped to VS Code 0-based CompletionItemKind;
  `detail` kept) for lila+lua with `.`/`:` triggers, and adds hover/completion
  client capabilities to initialize. README updated with features/test limit.
- **Real VS Code: NOT RUN.** Downloaded official Linux x64 stable tarball
  (348 MB) from update.code.visualstudio.com, extracted under `/tmp`, ran
  `bin/code --version`: failed `error while loading shared libraries:
  libglib-2.0.so.0: cannot open shared object file`. `ldd code` showed many
  missing libs (libglib-2.0/libgobject-2.0/libgio-2.0, libnss3/nspr4/smime3,
  libatk/atk-bridge, libcups, libdbus, libcairo, libgtk-3, libpango,
  libX11). `DISPLAY` unset; no `xvfb-run`/`Xvfb`/`code`/`chromium`; no apt/root
  install path. Download/extract removed after the attempt. No real VS Code
  extension host or @vscode/test-electron run happened.
- **What ran**: new `scripts/c4_vscode_lsp_harness.mjs` + `scripts/test_C4_vscode_lsp.sh`.
  Harness loads the real `extension.js` in Node with a minimal mocked `vscode`
  API, lets it spawn the real `lilac lsp --stdio`, drives its registered
  providers, and inspects child stdin/stdout. Gate: **28 pass, 0 fail**
  (2 static + 25 harness assertions + 1 summary check).
- **Each assertion** (exact values/ranges in `docs/VSCODE_LSP_C4.md`):
  1. activate/spawn; 2. spawn command exactly `<lilac> lsp --stdio` with
  workspace cwd; 3. documentSymbol/definition/hover/completion providers
  registered for lila+lua; 4. didOpen proj_a+proj_b consumes empty
  diagnostics; 5. initialize declares hover and completion capabilities;
  6. nested documentSymbol: Panel Struct(22) with children w/h Field(7) exact
  ranges, mathx Module(1) with child twice Function(11) exact ranges, helper/
  init no children; 7. cross-file definition remote_fn in proj_a -> proj_b
  `0:0..2:1`; 8. hover helper `fn helper(x: fixed) -> fixed` `15:10..15:16`;
  9. hover local_delta inferred `local_delta: fixed` `16:20..16:31`; 10. hover
  field w `w: u8` `4:15..4:16`; 11. cross-file hover remote_fn
  `fn remote_fn(v: fixed) -> fixed` `16:10..16:19`; 12. completion exact
  sorted labels Panel,h,helper,init,local_delta,mathx,remote_fn,score,twice,w
  with mapped kinds + local detail fixed; 13. Lua documentSymbol triple exact;
  14. Lua hover signature; 15. Lua hover local result; 16. Lua completion
  result/triple/v sorted with details; 17. Lua cross-file definition lua_add
  from lua_def/use.lua -> lib.lua `0:0..2:3` (use.lua has real E_LUA_UNDEFINED
  current-file diagnostic; project scan is used for definition, not
  diagnostics); 18. negative symbols empty/blank.lila -> []; 19. negative
  completion blank -> []; 20. negative hover unknown missing_name -> null;
  21. negative definition unknown -> null; 22. bad requests (malformed JSON +
  unknown method) on same server -> E_LSP_BAD_JSON + E_LSP_UNKNOWN_METHOD,
  server alive/no panic/still answers valid hover; 23. all stdout bytes are
  valid Content-Length JSON-RPC 2.0 frames, no extra output; 24. deactivate
  stops server; 25. final stdout audit still valid. Static: node --check and
  sabotage anchor present.
- **Sabotage**: `--sabotage` patches `extension.js` to drop nested children
  (marker `SABOTAGE_C4_NESTED_CHILDREN_LANDED`), verifies the patch landed,
  runs the same harness, requires `FAIL: documentSymbol nested: ...`, restores
  `extension.js`, and exits **107**; normal gate 28/0 stays green.
- **Honest coverage / not covered**: real extension client code + real
  server protocol, spawn/cwd, initialize capabilities, provider registration,
  diagnostics intake, symbol/hover/completion/definition conversion and Lua
  cases, negatives, bad-request survival, stdout framing, shutdown. NOT a
  real VS Code extension host: mocked vscode API; no UI/hover/completion
  popup, TextMate rendering, real editor positions/selections, cancellation
  tokens, PATH lookup (we pass absolute lilac), didChange/didClose/restart
  command re-drive, activation events, packaging/install. A real VS Code run
  would add real extension-host API compatibility, real URI/fspath and
  document/selection objects, UI display/filtering/sorting, lifecycle, and
  packaging. Lua nested child symbols: D1a doc mentions them, but a probe of
  the current server emitted only top-level `outer` for nested Lua functions;
  C4 did not change `lsp.rs` and does not claim nested Lua children (reported
  for Sanad).
- **Battery (this branch)**: cargo test --release 195 passed, 0 failed,
  2 ignored; test_state_gate 90/90 hashes + 9/9 snapshots; test_fp_rules PASS;
  render_gate --strict ALL GREEN (26/26 mosaic); freeze_goldens --check 124
  files zero drift; C4 gate 28 pass 0 fail; C4 --sabotage exit 107.
- **Not verified**: real VS Code headless/UI session, extension packaging,
  and any feature outside the D1a LSP surface. No compiler/runtime/golden
  changes; no existing gate assertion changed.

# Slice O3 — `.lilacache/` content-hash build cache (2026-12-29, Agent-C)

- **Expensive steps today (before O3), inputs and cost**:
  - **WAV fit**: `compiler/src/opt/audio.rs` `parse_wav` + `fit_any`/`fit`;
    CLI `lilac wavfit` in `main.rs`; build-time `sfx #x { from: "y.wav" }`
    fit loop in `lib.rs` `compile_source`. Input: WAV bytes (no options).
    Measured cold CLI median 22.766 ms, warm 2.730 ms on the 0.50 s mono
    16-bit 440 Hz decay fixture (wall clock includes ~2 ms process start).
  - **glTF import**: `compiler/src/gltf_format.rs` `parse_gltf` +
    `write_lilamesh`; CLI `lilac gltf` in `main.rs`; build reads baked
    `.lilamesh` via `gltf_file` (not glTF). Inputs: main JSON/GLB bytes,
    readable external buffer and image bytes, `.glb` suffix flag. Measured
    cold 2.502 ms, warm 2.056 ms on the 4x4 grid (25 verts/32 tris, external
    `.bin`) fixture; process start dominates.
  - **NavMesh bake**: `compiler/src/nav_format.rs` `bake_scene`,
    `write_linav`/`read_linav`; CLI `lilac nav` in `main.rs`; build reads
    baked `.linav` via `nav_file`. Inputs: `.lilascene` bytes + Q32.32
    `cell`/`radius`/`height`/`slope`. Measured cold 2.497 ms, warm 2.129 ms
    on the 8x8 floor+wall fixture.
  - **WGSL validate**: `compiler/src/opt/wgsl.rs` `validate_wgsl_named`
    (naga 0.14); CLI `lilac wgsl` in `main.rs`. Inputs: WGSL source bytes +
    `--name`. Measured cold 7.677 ms, warm 2.624 ms on the 37 KB 300-helper
    fixture (naga reports 4.35 ms cold vs 0.287 ms warm).
- **Cache key**: SHA-256 over a length-prefixed field list (`u32 name_len`,
  name, `u64 value_len`, value): schema `o3-key-v1`, tool version
  `lilac-1.0.0+naga-0.14` (env `LILA_CACHE_TOOL_VERSION` override for tests),
  step, per-step algo version (`audio-fit-v1`, `gltf-lilamesh-v1`,
  `nav-bake-v1`, `wgsl-naga-0.14-allcaps-v1`), options and actual input
  bytes. wavfit: `input:wav` only. gltf: `option:suffix_is_glb`,
  `input:container`, `input:external_buffer:count/i` and
  `input:external_image:count/i` (readable non-`data:` files in JSON order;
  GLB BIN and data URIs stay in container bytes). nav:
  `option:cell_raw/radius_raw/height_raw/slope_raw` (i64 LE) +
  `input:scene`. wgsl: `option:name` + `input:wgsl`. Path and mtime are in
  no key, so a copy with new mtime hits. Entries:
  `.lilacache/<step>/<key>.entry` = `LILCACHE` magic, u32 format version 1,
  tool version, key, u64 payload len, payload, trailing SHA-256; written by
  temp file + atomic rename. Truncated, checksum/magic/key/format/tool-
  version-mismatched or payload-invalid entries are removed and treated as
  a miss (no error, no partial output), then recomputed and stored.
- **Cache location/clean/disable**: nearest ancestor of cwd with `.git` or
  `lila_engine/` + `/.lilacache` (fallback cwd); `LILA_CACHE_DIR` or
  `--cache-dir DIR` override; `--clean-cache <verb>` or deleting the dir
  cleans; `--no-cache` (before/after verb) or `LILA_NO_CACHE=1` disables;
  library callers stay uncached unless `LILA_CACHE_LIBRARY=1`; trace with
  `LILA_CACHE_TRACE=1`.
- **Cached / not cached**: cached = CLI wavfit `FitOutcome` (Fitted/Silent,
  shared with build-time `sfx from:` fit via same key, serialized `WAVFIT1`),
  CLI gltf `.lilamesh` bytes, CLI nav `.lilascene` -> `.linav` bytes, CLI
  wgsl success marker (`ok-v1`). Not cached = whole `lilac build`, codegen/
  pack, `gltf_file`/`nav_file` reads and snippets, `.linav` inputs, failed
  parses/invalid WGSL, output paths (`--out`/`-o`), `--dump`, `--corrupt-
  cell-height` (bypass), forge .obj imports, other directives.
- **Gate/fixtures**: new `compiler/src/cache.rs`, `scripts/gen_O3_fixtures.py`,
  `scripts/test_O3_build_cache.sh`, `docs/BUILD_CACHE_O3.md`; wiring in
  `compiler/src/main.rs`, `lib.rs`, `opt/audio.rs`, `gltf_format.rs`.
  Gate: 57 pass, 0 fail. Cold/clean/warm produced identical sha256 for
  `wavfit.txt` (`dfbf2346...`), `mesh.lilamesh` (`22cd8275...`), `nav.linav`
  (`4e9a8c06...`), `shader.wgsl` (`7c0137cd...`), `game.libyte`
  (`10852c64...`); 30-frame state hash `0x82C138D696DFA04B` for all three.
  Gate also checks copy hit, truncated/bit-flipped/wrong-format-version
  entries as misses, wrong tool version miss, nav `--cell 0.5` option miss
  with different output and hit on repeat, wgsl `--name` miss, external
  glTF buffer change miss, `--no-cache` bypass both placements,
  `--clean-cache`. `--sabotage` simulates a stale baseline `.linav` after a
  nav option change, lands `SABOTAGE o3-stale-after-option landed`, inner
  gate fails on `option-change nav`, outer exits 107.
- **Measured benchmark** (x86_64 VM, 7-run wall-clock medians including
  process start; **noisy**; cold/clean wipe `.lilacache`, warm hits):
  wavfit cold 22.766 / clean 23.087 / warm 2.730 ms (delta -20.036); gltf
  2.502 / 2.895 / 2.056 ms (-0.446); nav 2.497 / 2.415 / 2.129 ms (-0.368);
  wgsl 7.677 / 8.505 / 2.624 ms (-5.053). **Honest benefit**: unchanged
  repeats save ~20 ms wavfit and ~5 ms wgsl on this fixture; gltf/nav
  deltas are below process-start noise. No speedup claim beyond measured
  numbers; cart build/pack and `gltf_file`/`nav_file` reads still run on a
  warm build (only the `sfx from:` fit hits).
- **Not verified**: parallel builds writing the same entry at once (atomic
  rename intended, no lock/stress test), network filesystems, ARM64 (only
  x86_64 run), disk-full/permission/read-only cache errors, multi-user
  shared cache, cache size/eviction, SHA-256 collisions (assumed infeasible).
  Full battery results recorded in the final handoff.

# Slice A8 — AI-directed codegen verifier and gate check (2026-12-29)

- **AI codegen path today (facts before A8)**: No model/prompt/LLM code lives
  in this repo. Model-facing source doors: `lilac build <source>` calls
  `front::load_source` then `compile_source` (parse all errors, scope, synth,
  states, gameplay, LILA-SSA lower + `lila_ssa::verify` + opt, checker, opt,
  equivalence/verify, codegen); `lilac front <ts|cs> --emit-lila` calls
  `compile_source` on the emitted LILA before a clean exit; `lilac ssa
  <source>` ran only `load_source` + `parse_lowered` + `lower_program` +
  `lila_ssa::verify`; `lilac vdg <source>` ran the same without the checker;
  `lilac ssa --verify <file.ssa|.json>` runs decode + `lila_ssa::verify`;
  `export`/`aot`/`aot-llvm`/`watch` route through `compile_source`;
  `scripts/js_front.mjs` emits `.lila` text that its gates check with
  `lilac ssa --verify` + `lilac build`; `lilac render` parses AST only.
  `Math.random()` in TS/C# intentionally maps to deterministic `sim_random()`.
- **Gaps found and closed**: `lilac ssa <source>` and `lilac vdg <source>`
  accepted duplicate `update`, explicit `global { d: f64 = 0.0 }` and
  `spawn` in `draw` (exit 0), and `ssa` reported `LILA-SSA lower: cannot coerce
  bool to q32_32` instead of the build checker error. Small fix in
  `compiler/src/main.rs`: both source paths now run `compile_source` preflight
  and render the exact build diagnostic (`diag::render_with_files` +
  `print_error` for `ssa`; `Err(render_with_files)` for `vdg`); valid SSA
  output unchanged; prebuilt `.ssa/.json` stays verifier-only. No larger gap
  remained; no new BACKLOG slice added.
- **Probes/gate**: `tests/a8/**` + `scripts/test_A8_codegen_verifier.sh`.
  Bad source probes (`bad_wrong_type`, `bad_unbalanced`, `bad_host` with
  `pick.cs`, `bad_dup_update`, `bad_f64_default`, `bad_spawn_draw`) exit 1
  with byte-identical stderr through `lilac build` model vs hand twin and
  through `lilac ssa`/`lilac vdg` (`global 'x': cannot assign Bool to Fixed`;
  `parse error at line 6:1: expected identifier, found Eof`; `arg 'a' of Pick:
  expected Fixed, got Bool`; `duplicate fn 'update' ...`; `global field 'd':
  f64 fields default to +0.0 ...`; `spawn is not allowed in draw fns`).
  Direct SSA probes rejected with pinned codes: `E_SSA_TYPE`,
  `E_SSA_CANON_F32` (NaN bits 0x7FC00001), `E_SSA_TYPE` (swapped host-call
  args), `E_SSA_UNINIT` (incomplete phi), `E_SSA_FORMAT` (opcode tag 250).
  Good probes: `good_model`/`good_hand` hash `0x43B48BB106E4D88E`;
  `good_host`/`hand_good_host` `0xB8E0051CD64B288C`; `demo/ssa/cart.ts` vs
  `.lila` byte-identical `.libyte` + hash `0x3493138DA22FA49C`; identical SSA
  JSON. Golden probe: `demo/micro.lila` frame 0 `cb74b139259a31d6` matches
  `runtime/state_golden.txt`; `bad_golden_model.lila` (`score + 2`) drifts to
  `9bb2f5639167d3e3` and is caught.
- **Gate counts**: `test_A8_codegen_verifier.sh` 42/0; `--sabotage` wraps
  `lilac ssa` to skip the checker for `bad_wrong_type.lila`, marker
  `SABOTAGE_A8_AI_SKIP_CHECKER_LANDED` lands, gate fails and exits 107.
  Battery: `cargo test --release` 461 lib + 195 bin (2 ignored); state gate
  90/90 + 9/9; `test_fp_rules.sh` PASS; `render_gate.sh --strict` 26/26
  ALL GREEN; `freeze_goldens.sh --check` 124 files zero drift; focused
  `test_lila_ssa_abi.sh` 30/0 and `test_vdg_gate.sh` 22/0.
- **Honest benefit / NOT VERIFIED**: source `ssa`/`vdg` doors now return the
  exact build rejection for checker-invalid model-style carts. Not verified:
  real model outputs, Chat-side generator outside this repo, source-level
  rules on direct SSA interchange (verifier-only by design), and any timing
  claim for the preflight. Full probe table: `docs/AI_CODEGEN_GATE_A8.md`.

# Slice A7 — mixed C# / Lua / LILA host interop and glTF/OBJ importer parity (2026-12-29)

- **How host interop works today (facts before A7)**:
  - `compiler/src/forge/interop.rs` is the pointer-overlay emitter
    (`--emit-bridges`): it reads the final post-SoA `Ctx` and emits
    `LilaInterop.h` + `LilaInterop.cs` with dense entity row layouts (a
    `lila_meta` lane then dense fields in SoA order), lane sizes, and an FNV-1a
    `layout_hash` (`layout_hash`, `layouts`, `emit`). It is host memory
    overlay for entity rows, **not** a function-call bridge; a stale layout is
    rejected by `lila_overlay_install` hash.
  - `front/host_lex.rs` + `front/host_parse.rs` are the deterministic C#/TS
    front end: static methods lower to LILA `fn`s through `front/laws.rs` +
    `front/lower.rs`. Before A7, `Lila.Lua(...)`, a `Lua` identifier, or a
    top-level `.lua` include in C# failed with `E_CS_LUA_MIX`
    (`host C# and Lua cannot be mixed in one cart`), pinned by
    `scripts/test_front_cs.sh`; that rejection is unchanged. `front::load_source`
    routed `.cs/.ts` roots to that adapter and `.lua` roots to
    `front::lua::compile_lua` (a prebuilt verified LILA-SSA module plus a
    synthetic carrier source). A C# helper method could emit a call to an
    unknown `LilaCallback(x)` in IR/emitted LILA, but standalone validation
    failed until a root defined it; `.lila` `include` only spliced LILA text
    (no `.cs`/`.lua` include).
  - `compiler/build.rs` generates the spec registries and the host ABI
    registry from `spec/render_spec.toml` `[[host_intrinsic]]` rows: `public`
    rows must match `LILA_API` decls in `hosting/include/lila.h` (SPEC-10/12),
    `cs` rows must match `DllImport` decls in `hosting/unity/LilaBridge.cs`
    (SPEC-11); `HOST_ABI_HASH` is pinned by generated gates. `lila.h` exposes
    the C ABI (`lila_init`, `lila_frame`, `lila_state_hash`, field read/write,
    trace callback); `LilaBridge.cs` mirrors it.
  - **C# today**: compile-time subset front end + `LilaBridge.cs` P/Invoke
    wrappers + C host harnesses. No .NET runtime, Roslyn, or C# AOT exists
    here (`dotnet`/`mono`/`csc` absent). **Lua today**: `.lua` root compiles
    to verified LILA-SSA prebuilt module (`front/lua.rs` + `lua_lower.rs`),
    D2a dynamic strings in LUA_OP selectors 79..88; Lua ops require runner
    `LUA = true`; no Lua VM, and no Lua-to-LILA/C# calls.
- **Gaps A7 closed**: `.lila` `include` now accepts `.cs` and `.lua`.
  - `include.rs` `.cs` include lowers through `compile_host_text` +
    `lower::to_source`, drops the emitted `game { ... }` header, and splices
    the LILA functions; root LILA callbacks called by C#-lowered code resolve
    after the splice. `.lua` include compiles through `lua::compile_lua`,
    records the module in `Source.lua_imports`, and emits hidden SSA globals
    (`arr u32[16384] __ssa_regs; __ssa_fp: u16 = 0`) plus one stub per
    non-lifecycle Lua function. Non-empty Lua top-level `init`/`update` is
    rejected (`E_A7_LUA_LINK`) instead of silently dropped.
  - `front/lua_link.rs` replaces each LILA stub body with the verified Lua
    SSA body before verification, preserving the root function index. It
    checks stub/Lua signature equality and permits only pure scalar
    `f32`/`bool` helpers (const, f32/int/cmp/bool/cast/phi, calls between
    imported Lua helpers, Lua `print` builtins); globals/tables/strings/
    closures/entity/native/other builtins fail loudly with `E_A7_LUA_LINK`.
    Unsupported Lua param/return types fail with `E_A7_LUA_TYPE`. Hidden SSA
    globals force the SSA codegen path for the mixed cart.
  - `codegen.rs` `gen_ssa`: fixed-point `Q32_32` `IntBin` used raw integer
    opcodes and `Q32_32` `Cmp` used f32 compares although SSA Q32.32 constants
    land in the VM's Q24.8 fixed cell. The mixed program exposed this
    (expected `123`, got `24603`). Fixed to the fixed opcodes
    (`OP_ADD_F`/`SUB_F`/`MUL_F`/`DIV_F`, `OP_EQ_F`/`NE_F`/`LT_F`/`GT_F`/`LE_F`/
    `GE_F`); non-fixed types keep old opcodes, all 90+9 state hashes and 124
    frozen goldens unchanged.
  - CLI `lilac mesh <file> [--fgm1 out]` (`main.rs` + `forge/mesh.rs::dump_mesh`)
    prints decoded vertex/triangle counts, f32 hex-bit positions/normals,
    indices/n_idx/uv_idx; `--fgm1` forges through the shared `forge_mesh` +
    `emit` pipeline.
- **Exact calling conventions / programs used**: `tests/a7/interop.lila`
  includes `lua_part.lua` (before root helper definitions) and
  `host_part.cs` (after `fn LilaCallback`). `host_part.cs` exposes
  `CsMix(x,y)=x*2.0+y` and `CsViaLila(x)=LilaCallback(x)+1.0`; the root calls
  `CsMix(2.0,3.0)` (fixed positional left-to-right, result fixed), and C#
  lowered `CsViaLila` calls root `LilaCallback(4.0)` (compile-time LILA call;
  callbacks must be defined before the C# include for the SSA lowerer).
  `lua_part.lua` has `lua_mix(a,b)` with f32 params/return, `print(r)`, return
  `r`; root calls `lua_mix(f32(...), 6.0f)`. Frame-1 arithmetic: `CsMix=7`,
  `CsViaLila=13`, sum `20`, `lua_mix(20,6)=123`, print `123`, `acc=124`.
  VM and C AOT both print `123`, share state hash `0x8D55B667949FA8ED`, and C
  AOT reports `6/6 fns run as native code`. **Not supported yet**: Lua calling
  LILA/C#, Lua globals/tables/strings linked into roots, C#-root mixing
  (`E_CS_LUA_MIX` unchanged), live .NET reverse P/Invoke callbacks, real Lua
  VM. Host→LILA is the runner calling `init`/`update`/`draw` (and the C ABI
  in `lila.h` / `LilaBridge.cs`). Full details: `docs/HOST_INTEROP_A7.md`.
- **Importer parity**: `scripts/gen_A7_fixtures.py` exports one scene set as
  glTF and OBJ; `scripts/test_A7_interop.sh` checks raw decoded bit identity,
  FGM1 byte identity, byte-identical downstream `.libyte`, VM == C AOT output
  and state hash. Cases: `explicit` (4v/2t, copied normals, FGM1 148 B,
  hash `0x3527DB29DF7F0E9A`); `missing_normals` (4v/2t, shared flat-normal
  rule non-zero, FGM1 148 B, hash `0xC320FCC013E932EC`); `quad` (OBJ 4-corner
  face fan-triangulated to 0 1 2 / 0 2 3, 4v/2t, FGM1 148 B, hash
  `0x3527DB29DF7F0E9A`); `dups` (6 raw duplicated verts, 2 tris, FGM1 136 B,
  weld packs 3 verts, hash `0x97A6559A950499B1`). `oob.obj` exits 1 with
  `obj line 5: position index 99 OOB`; `oob.gltf` exits 1 with `index 8 out
  of range (3 vertices in this primitive)`; both also reject cleanly via a
  cart `mesh m from` declaration; no panics.
- **Gate / sabotage**: `scripts/test_A7_interop.sh` normal **PASS=67 FAIL=0**
  (builds LUA=true runner, mixed cart VM+C AOT, 4 fixture pairs with 8
  downstream VM/AOT cases, OOB rejections). `--sabotage` swaps temp
  `interop.lila` `CsMix(2.0, 3.0)` to `CsMix(3.0, 2.0)`, asserts marker
  `SABOTAGE_A7_HOST_CALL_ARG_ORDER_LANDED` landed before build, shows output
  `123` -> `129` and state hash change `0xBF7DB0B69F27C014`, exits **107**.
- **Battery on final tree**: `cargo test --release` 461 lib passed + 195 bin
  passed (2 ignored, 0 failed); `test_state_gate.sh` 90/90 hashes + 9/9
  snapshots; `test_fp_rules.sh` PASS; `render_gate.sh --strict` ALL GREEN
  26/26; `freeze_goldens.sh --check` 124 files zero drift; A7 gate PASS=67
  FAIL=0; A7 sabotage rc=107. No existing golden hash, old gate assertion,
  or existing script changed; claim files: `include.rs`, `lib.rs`,
  `codegen.rs`, `front/mod.rs`, `front/lower.rs`, `front/lua_link.rs`,
  `forge/mesh.rs`, `main.rs`, `diag.rs`, `scripts/gen_A7_fixtures.py`,
  `scripts/test_A7_interop.sh`, `tests/a7/**`, `docs/HOST_INTEROP_A7.md`,
  `docs/FRONTENDS.md`, `WORKLOG.md`.
- **Not verified**: real .NET runtime versions (no dotnet/mono/csc),
  `LilaBridge.cs` execution, C# AOT, ARM64, Wasm host calls, native Lua
  library/VM (only project Lua-to-SSA + `LUA=true` runner), general mixed
  C#/Lua state sharing.

# Slice D2a — Lua dynamic strings in a bounded OutArena pool (2026-12-29)

- **Where Lua strings live today (before D2a)**: every Lua string was a
  compile-time literal in the cart's baked `__lua_strpool` (array id 0), and
  `local s = "abc"` stayed a compile-time `Val::Str` with no runtime payload.
  `..` worked only by constant-folding two known strings; a runtime operand
  failed lowering with `E_LUA_UNSUPPORTED_DYNAMIC_STRING:<line>:<col>` (pinned
  at `3:8` by `tests/lua/dynamic_string.lua` and `dynerr.lua`). `string.len`,
  `byte`, `upper`, `lower`, `rep`, `reverse`, `sub` ran only through
  `eval_const_str` on literal arguments; `string.format`/`string.char` were not
  in the subset and `tostring` was not string-producing. Long bracket strings
  `[[...]]` were just literals in that baked pool. Dynamic table keys did not
  exist. **After D2a** literals stay in `__lua_strpool`, while runtime strings
  are F32-held handles (tag `TAG_STR`) backed by the OutArena `.strings`
  section: offset **3136** after C1's 3136-byte text rows, fixed **960-byte**
  bump-only pool (3136 + 960 = 4096, the page `strings.reset` already reserves
  on native and inside the first 64 KiB Wasm slab). Slot is
  `[len u32][bytes...]` padded to 4; handle is `0x80000000 | offset`; no free
  list, `resetVm()` resets the cursor. Largest single dynamic string is 956
  bytes (4-byte header inside the 960-byte cap). Content comparisons
  (`strEqual`/`strCmp`/`strIndexCmp`/`valEq`/`keyMatch`) use bytes, not
  handles. Loop-mutated compile-time strings are promoted to runtime registers
  before loop headers so accumulators work through phis. `out_arena.zig` and
  `strings.zig` were not changed.
- **Cap behaviour**: overflow is a clean Lua error, never a crash or silent
  truncation, and writes nothing. Uncaught `d2a_pool_full.lua` prints `okppp`
  then exits **1** with exactly `E_LUA_RUNTIME_ERROR:4:24: nil` and
  `E_LUA_STRING_POOL_FULL:4:24: dynamic string pool is full (960 bytes)`.
  Error codes added: 14 pool full, 15 string type expected, 16 `string.char`
  value out of range, 17 unsupported `string.format` specifier. `pcall`
  catches overflow as `false`; failed calls consume 0 bytes and earlier
  strings remain valid (`d2a_cap_boundary.lua` fills exactly 960 bytes with
  `string.rep("a", 956)`, next 1-byte rep fails inside `pcall`, old string
  still hashes to `#956` and byte `97`).
- **Lowering/runtime coverage**: new `LUA_OP` selectors 79..88 (concat,
  upper, lower, reverse, rep, sub, byte, char, format, tostring) in
  `compiler/src/codegen.rs` / `lila_ssa.rs`, helpers in
  `runtime/src/lua_rt.zig`, dispatch in `runtime/src/vm.zig`, type updates in
  `front/lua.rs` and lowering in `front/lua_lower.rs`. `..`, `#`, equality/
  order, table set/get/rawget, `print`, and dynamic string keys now accept
  `Val::Reg(_, LTy::Str)`. Tables, `pcall` and phis carry dynamic strings.
  Old `Val::Dyn` (table-loaded value) concat still raises the old
  `E_LUA_UNSUPPORTED_DYNAMIC_STRING` at `3:8` on purpose to preserve the old
  gate assertions; such values still print/length/compare/store and work as
  keys. `string.format` subset: `%s`, `%d`, `%i`, `%f`, `%%`, up to 3 value
  args (missing args padded with `nil`; `%s` also prints bool/nil).
  `string.char` accepts up to 4 dynamic args (literal-only calls still fold)
  and range 0..255. `string.byte` out-of-range still returns `0.0`.
- **Fixtures and exact expectations** (`tests/lua/`): `d2a_strings.lua` (45
  output lines, VM/C AOT state hash `0x50047B5EE3898D29`) covers empty concat
  `0/0/[]!`, number/tostring/format `n=42`, `42`, `3.5`, `v:7:%`, `flag=true`,
  literal and dynamic `string.rep("ab", 0)` (empty line + `0` each), rep
  `xyxyxyxyxy`, `zzz`, length `40` + 40-char line, `string.sub` negative and
  out-of-range `bcd/def/ab/ef` + two empty lines, `string.byte`/`char`
  roundtrip `65/A/Y`, `char(65,0,66)` length `3` bytes `65/0/66`, embedded-zero
  `#` (`3`, `3`), dynamic table keys `10/10/15`, `t[nk]`=`dynval`,
  `t.key`=`pre9` `#4`, and upper/lower/reverse/for-loop accumulator/format
  `4/ABC1/abc1/1cbA/123/[Abc1]`. `d2a_cap_boundary.lua` outputs
  `956/false/956/97`, hash `0x6702CB332B8D03D6`. `d2a_pool_pcall.lua` outputs
  `true/aaaaaaaaaa/ccccc`, hash `0x3D5CEBCEF4A878AA` (failed 5000-byte rep
  consumes 0 bytes, later allocations still work). `d2a_pool_full.lua` output/
  exit/error lines as above.
- **Gate `scripts/test_D2a_lua_strings.sh`**: new script. Normal run
  **PASS=43 FAIL=0**: builds LUA=true runner, four VM carts and four C AOT
  executables (`lilac aot` + `cc -O2` + `zig build-exe` link), pins exact
  outputs, checks VM == C AOT output and state hash, checks repeat VM bytes+
  hash determinism, pins uncaught pool-full exit 1 and exact error lines on
  both paths, and keeps old `dynamic_string.lua`/`dynerr.lua`
  `E_LUA_UNSUPPORTED_DYNAMIC_STRING:3:8` plus `math_string.lua` pinned output.
  `--sabotage` patches a temp `lua_rt.zig` copy so overflow resets the cursor
  to slot 0 (reuses an existing slot), confirms marker
  `SABOTAGE_D2A_POOL_REUSE_LANDED` landed before build, shows pinned boundary
  output change from `956/false/956/97` to `956/true/0/0`, and exits **107**
  with `SABOTAGE PROVEN`.
- **Battery on final tree**: `cargo test --release` 461 lib passed (0 failed,
  0 ignored) + 195 bin passed (0 failed, 2 ignored); `test_state_gate.sh`
  90/90 hashes + 9/9 snapshots; `test_fp_rules.sh` PASS; `render_gate.sh
  --strict` ALL GREEN 26/26; `freeze_goldens.sh --check` 124 files zero drift;
  D2a gate PASS=43 FAIL=0; D2a `--sabotage` rc=107 with proof. No golden hash,
  old gate assertion, existing script, Wasm or runtime file outside the claim
  changed.
- **Honest benefit / not verified**: runtime Lua strings now work inside a
  fixed 960-byte OutArena pool with deterministic bump allocation, content
  table-key hashing, a clean documented cap error, and byte+state-hash
  parity across VM and C AOT, while static literals and old pins stay
  untouched. Not verified: ARM64, Wasm printed output, GC or interaction with
  any future collector (pool is bump-only with per-init reset); not verified:
  `string.format` width/flags, non-scalar `tostring`, and dynamic strings in
  coroutines across yields beyond the exercised fixtures. No Sanad decision
  needed for this slice; D2a unblocks A7.

# Slice D1a — LSP nested symbols, cross-file definition, hover types, completion (2026-12-29)

- **How the LSP server is built today**: `lilac lsp --stdio` is the `lsp` arm
  in `compiler/src/main.rs` (:558) calling `lilac::lsp::run_stdio()` in
  `compiler/src/lsp.rs`; one subcommand of the existing `lilac` binary,
  JSON-RPC 2.0 with `Content-Length` framing. Diagnostics reuse the real
  front ends (`.lua`: `front::lua::compile_lua`; `.lila`: real `Lexer` +
  `Parser`). **Before D1a**, symbol lookup lived in `lsp.rs` (`symbols_for`,
  `lua_symbols`, `lila_symbols`/`lila_syms_from_tokens`), definition was
  same-file only (`definition_for`), and hover/completion did not exist.
  Now `lsp.rs` holds symbol lookup (`lua_symbols`, `scan_lila_scope`,
  `lila_field_children`, `lila_global_decls`, `lila_symbols`), hover
  (`hover_for`, `lila_hover_value`, `lua_hover_value`), completion
  (`completion_for`), and deterministic project discovery (`project_uris`).
- **Nested documentSymbol**: `Symbol` gained `children` (emitted only when
  non-empty, so old flat output is unchanged). LILA structs list Field
  children (`w`, `h`), namespaces/modules list nested functions/globals/
  structs, and the conventional `enum Name { A, B }` form lists EnumMember
  children; entity/pool/mixin fields also nest. Lua nested functions attach
  under their enclosing function. Gate exact ranges: `Panel`
  `4:0..4:29`/sel `4:7..4:12`, children `w` `4:15..4:20` and `h`
  `4:22..4:27`; `mathx` `5:0..9:1`/sel `5:10..5:15`, child `twice`
  `6:2..8:3`/sel `6:5..6:10`; enum `Mode` `0:0..0:21` with `OFF`
  `0:12..0:15` and `ON` `0:17..0:19`. Honest note: LILA has no `enum`
  keyword in the parser, so that fixture still gets the real
  `E_LILA_PARSE` diagnostic; the outline lists it and does not hide the
  error.
- **Cross-file definition**: `definition_for` checks the current document,
  then same-extension documents/files in the same directory sorted by URI
  (`project_uris`, non-recursive, no scoring). Returns `{uri, range}`;
  same-file results keep old shape/range. Gate: `remote_fn` call in
  `proj_a.lila` at line 16 col 12 -> `file:///workspace/proj_b.lila`
  range `0:0..2:1`.
- **Hover**: initialized advertises `hoverProvider: true`; plaintext value +
  identifier range. LILA infers local/param/global types from the real AST
  (literals, identifiers, calls, binary/unary/ternary, fields) and function
  signatures with return type (`void` if none); works on declarations, calls,
  struct fields and cross-file functions. Lua uses the real
  `front::lua::parse` + `infer` for function signatures and globals, and
  simple literal/scope scanning for locals. Gate exact values: `fn helper(x:
  fixed) -> fixed`; `local_delta: fixed` (from `2.5`); `w: u8`; `fn
  remote_fn(v: fixed) -> fixed`; Lua `function triple(v: number(f32)) ->
  number(f32)` and `result: number(f32)`.
- **Completion**: initialized advertises `completionProvider`
  (`resolveProvider:false`, triggers `.` and `:`). Returns sorted
  `{label,kind,detail?}` from current function parameters/locals declared
  before the cursor (kind 6, detail inferred type) plus outline symbols in
  the current file and other project files (first URI wins duplicates). Gate
  exact list on `proj_a.lila` line 16 col 4: `Panel`(23), `h`(8),
  `helper`(12), `init`(12), `local_delta`(6,`fixed`), `mathx`(2),
  `remote_fn`(12), `score`(13), `twice`(12), `w`(8); Lua: `result`(6,
  `number(f32)`), `triple`(12), `v`(6, `number(f32)`).
- **Gate `scripts/test_lsp.sh`**: extended, every old assertion/timeout/lock
  (V2 `flock` race fix) and cleanup trap kept. Normal run `LSP_GATE PASS=46
  FAIL=0`, real client transcript 30 `ok:` assertions (old 20 + 10 new). Old
  three sabotaged-binary legs still land and go red (`col_off_by_one`,
  `definition_wrong_range`, `document_symbol_empty`); added fourth normal leg
  `hover_wrong_type` (marker `SABOTAGE_LSP_HOVER_TYPE_LANDED`, fails with
  `local_delta: u8` vs `fixed`). Added `--sabotage` mode: patches the hover
  type line, asserts the marker/landed diff, builds the sabotaged binary,
  asserts the real client gate goes red, restores source + real binary, and
  exits 107 with `SABOTAGE PROVEN` in output.
- **Battery on final tree**: `cargo test --release` 461 lib + 195 bin passed
  (2 ignored); `test_state_gate.sh` 90/90 hashes + 9/9 snapshots;
  `test_fp_rules.sh` PASS; `render_gate.sh --strict` ALL GREEN (26/26);
  `freeze_goldens.sh --check` 124 files zero drift; `test_lsp.sh` PASS=46
  FAIL=0; `test_lsp.sh --sabotage` rc=107 with proof. No golden, Wasm,
  runtime, opcode, existing gate assertion, or pinned hash changed.
- **Honest benefit / not verified**: the LSP now exposes nested outline
  structure, cross-file definitions, type/signature hover and deterministic
  scope+project completion over the existing stdio protocol. Not verified:
  real editors (C4 headless VS Code tests are Lane C's), editor UI behavior,
  ranking/fuzzy completion, rename/references/formatting/workspace symbols,
  full checker diagnostics in the LSP, or performance. LILA enum outline is
  ahead of the parser. No Sanad decision needed for this slice.

# Slice O2 — packed, soul-optimized `lilac export` (2026-12-29)

- **Where the existing pieces live today (found before coding)**:
  - FORGE packing: `compiler/src/forge/mod.rs` — `parse_mapping` (:271)
    parses `assets.lilaforge` (`sprite`, `texture`, `mesh`, `sfx`, `fx`),
    `run` (:618) decides and emits `game.forgepack` + manifest; the sealed
    container writer is `compiler/src/forge/pak.rs::build` (:155). CLI:
    `lilac forge` in `compiler/src/main.rs` (:1942). Before O2 `lilac export`
    did not call FORGE.
  - `--soul-opt`: flag parsed in the `lilac render` arm
    (`compiler/src/main.rs` :1776); bridge is
    `compiler/src/opt/render_soul.rs` (`soul_opt_enabled` :28,
    `splice_soul_ledger` :63), called from
    `compiler/src/opt/render.rs::render_verb_opts` (:1367, splice :1443)
    before naga validation. It runs `tools/omniopt/soul/target/release/soul
    gfx-synth` on `tools/omniopt/kernels/*.ll` and appends the SOUL-OPT
    LEDGER to `generated_renderer.zig/.wgsl`; it does not modify the
    engine's emitted code (existing wiring law). Before O2 `lilac export`
    did not call it.
- **Decision — opt-in switch**: `lilac export --soul-opt` enables both the
  packed path and the soul bridge; without the flag the Slice 16 bundle is
  untouched (same 5 web files, same manifest key order, no pack/renderer
  files). `--assets <mapping>` overrides the default
  `<cart dir>/assets.lilaforge`; `--assets` without `--soul-opt` is
  `E_EXPORT_OPTION`. Export uses the desktop FORGE card and no corpus.
- **Wiring (`compiler/src/export.rs`)**: added `export_with_options` (keeps
  `export` as default wrapper) and `forge_and_soul` (:21): parse the exported
  cart -> existing `forge::run` with `build.fn_table` / `build.ret128` ->
  sealed `game.lilapak`; run existing `render_verb_opts(..., soul_opt=true)`
  in a temp dir -> read/verify `SOUL-OPT LEDGER` in both renderer files ->
  ship `game.lilapak`, `game.renderer.zig`, `game.renderer.wgsl` in web and
  linux bundles. Named failures: `E_EXPORT_ASSETS` (mapping missing),
  `E_EXPORT_FORGE`, `E_EXPORT_SOUL` (no render/declaration or missing
  ledger; loud, never silent). Harbor note: soul binary path is relative to
  the repo root, so the gate runs export from the root.
- **Web loader (`templates/export/web/loader.js`)**: added placeholders
  `{{PACK_ENABLED}}` and `{{PACK_FILE}}` (always substituted; default
  `false`). Packed boot fetches `game.lilapak`, grows Wasm memory, calls
  `lila_pak_load`, prints the engine's named refusal on failure, and walks
  region tags/indices/lengths/payload FNV digests through `lila_pak_*`.
  Added deterministic test API `?det=1` / `window.__LILA_EXPORT__.step(n)`
  returning per-frame `lila_state_hash`, audio energy/digest and canvas
  hash; normal rAF playback is unchanged.
- **Browser-found audio fix in the loader**: the Slice 16 scratch formula
  used `lila_stream_ptr() - lila_mem_ptr()`, but the vertex stream moved to
  the OutArena, so the offset was out of the engine's 2 MB `c.mem` and
  `lila_audio_fill` returned 0. The loader now uses the free tail padding
  before SRAM (`lila_sram_ptr() - mem_base - 4096`), so Chromium pulls real
  PCM and packed/unpacked audio digests match. No runtime change.
- **Measured sizes (gate fixture: committed `demo/forge_pak/tex8.ppm` 203 B
  + gate-generated 0.35 s chirp WAV 30,914 B; source assets 31,117 B)**:
  - unpacked default web bundle: **1,191,776 B** (`game.wasm` 1,179,195 B,
    `loader.js` 11,096 B, `index.html` 602 B, `manifest.json` 284 B,
    `README.txt` 599 B);
  - packed `--soul-opt` web bundle: **1,336,801 B** = +145,025 B (+12.17%):
    `game.lilapak` 50,601 B, `game.renderer.zig` 73,121 B,
    `game.renderer.wgsl` 21,304 B, `loader.js` 11,095 B, rest unchanged;
  - sealed pack: 9 regions `LMAN,PALT,BANK,TSDF,TNRM,ATL1,ATLS,PGXS,ADPC`;
    ATL1 page 40,968 B dominates the 50,601 B pack; ADPC audio 7,737 B vs
    30,914 B source WAV; engine Wasm unchanged (1,179,195 B both).
- **Browser parity (Playwright Chromium, `scripts/o2_browser.mjs`)**:
  60 deterministic frames packed vs unpacked -> **0 mismatches**, both
  `0x5636CD8811C432C1`; audio energy 103,425,212 and digest `0x0F670110`
  both; canvas hash `0x7F242F60` (359 non-black pixels) both; packed pack
  loaded=true with 9 regions, unpacked loaded=false.
- **Gate `scripts/test_O2_export.sh`**: normal `PASS=26 FAIL=0`
  (`O2_EXPORT_GATE_OK`); `--sabotage` rc=107 with both mutations proven to
  land: flipping one byte inside ATL1 -> Chromium gets
  `pak refused (rc -8: pak: region digest mismatch (tampered payload))`;
  stripping `SOUL-OPT LEDGER` from `game.renderer.wgsl` -> soul artifact
  check fails. Also checks packed reproducibility (two clean exports
  byte-identical), default export file set/manifest key order, and named
  errors (`E_EXPORT_ASSETS`, `E_EXPORT_OPTION`).
- **Battery on the final tree**: `cargo test --release` 461 lib + 195 bin
  passed, 2 ignored; `test_state_gate.sh` 90/90 hashes + 9/9 snapshots;
  `test_fp_rules.sh` PASS; `render_gate.sh --strict` ALL GREEN (8/8, 26/26);
  `freeze_goldens.sh --check` 124 files zero drift; O2 gate + sabotage green.
  No golden, prebuilt binary, existing gate script or self-merge assertion
  was edited.
- **Honest benefit / limits**: the export now ships a digest-locked
  asset/audio pack and the soul proof ledger, the browser loader verifies
  and loads them, and simulation/audio/canvas parity held exactly on the
  60-frame gate. Soul's ledger is documentation/proof (per the existing
  wiring law) and does not change engine bytes or cart, so no runtime speedup
  is claimed; on this tiny fixture the packed bundle is +145,025 B larger.
  Not verified: ARM64, GPU pixels (2D canvas stream only), timing, audio
  quality beyond non-zero PCM/digest, real OS installs, Android/iOS.
- **Observed on main before/after O2 — needs Sanad**: `scripts/test_export.sh
  --checks-only` is `PASS=33 FAIL=1` on main: it pins `web/lila.wasm` at
  1,081,610 B / `2d684f2f...` while current main's checked-in Wasm is
  1,179,195 B / `dc634d66...`. O2 did not touch the Wasm or that pin. Stale
  Turbo cart and old pins were left untouched per instruction.

# O1 — AOT glreal Wasm profile and dead-strip

- **What was profiled**: unstripped `linked.wasm` name/code sections + final
  stripped sections measured with a Python Wasm parser; no estimates. Two
  before numbers exist: the old committed/untracked prebuilt
  `web/lila_domjs_glreal.wasm` is **14,212,595 B** (old cart
  `0c6058ae…`, 543,941 B; pre-F4/F6b compiler; code 13,801,019 B of which
  cart `lila_fn_*` 12,684,144 B + engine 1,108,816 B; data 398,658 B; export
  10,331 B). Current main cannot rebuild that artifact: current `lilac`
  produces a fresh cart 540,906 B (`bd35491a…`) and the fresh pre-O1 AOT
  glreal build is **6,740,292 B** (code 6,316,625 B: cart 5,099,753 B +
  engine 1,214,461 B; data 409,114 B; export 11,782 B; no custom sections).
  The O1 ceiling is locked against the reproducible fresh baseline.
- **Post-O1**: **6,487,023 B**, sha256 `fa381c484ef0820c…` — **-253,269 B**
  (3.76% of fresh baseline; 1.78% of the old 14.2 MB file). Final code
  6,079,358 B (bodies 6,077,429 B / 1,022 funcs), data 399,478 B, export
  5,995 B (265 total exports incl. `memory`; was 590), element 404 B, 0
  custom bytes. Locked ceiling = 6,487,023 B.
- **Per-subsystem findings (measured module code deltas, unstripped)**:
  `lila_aot_bridge` 64,696 -> 19,640 B (324 -> 23 funcs, **-45,056 B**);
  `phys3d` 61,558 -> 1,073 B (18 -> 1, **-60,485 B**); `turbo_boot` 58,905
  -> 0 B (5 -> 0, **-58,905 B**, only reachable through render3d);
  `render3d` 27,981 -> 0 B (15 -> 0, **-27,981 B**); `ddmath` 7,319 -> 0 B
  (6 -> 0, **-7,319 B**); `vm` 124,839 -> 110,486 B (-14,353); `wasm` 51,992
  -> 37,708 B (-14,284); `texatlas` 8,225 -> 3,551 B (-4,674); `engine`
  34,323 -> 31,119 B (-3,204); `texraster` 525 -> 0; `turbo_rush_render` 474
  -> 0; `render` -139; `out_arena` -57; `timetravel` -4; `entity` -3;
  `spatial` +676 and `wasm_domjs` +2 (layout growth). Code total -236,785 B,
  data -9,636 B, export -5,787 B, element -2 B. Vorbis/Opus/celt, NavMesh,
  particles, Lua, skeleton and glTF are **0 B** in the fresh pre-O1 build
  too (no saving from them); no unused F2/MATH_EXT kernel was found to strip
  (`fmath64_*` still needed by the cart/runtime; `F2_KERNELS`/`DD_KERNELS`
  switches kept).
- **Changes**: (1) `compiler/src/opt/cbackend.rs`: fixed pre-existing AOT C
  snippet `redefinition of 'a'` in MATH_EXT/f64/i64 snippets (local vars
  renamed to `x`/`y`) — required to build fresh AOT glreal at all; added to
  O1 lock row (`6776db1`) before editing. (2) `scripts/wasm_aot_build.py`:
  embeds fresh generated cart identity instead of requiring the stale
  committed cart (prints a note when they differ); cache key now hashes all
  `runtime/src/*.zig|*.c|*.h`; `--cart-out` + cached `game.libyte`; appends
  `AOT_WASM_MIN_BRIDGE=true`, `PHYS3D=false`, `RENDER3D=false` to the
  temporary generated profile and restores it; `engine_profiles.sh` and the
  tracked default `engine_config.zig` are untouched. (3)
  `runtime/src/lila_aot_bridge.zig`: 336 `export fn` -> `pub fn ... callconv(.c)`
  + explicit export table; normal builds export all 336 names unchanged, AOT
  min mode exports only the 14 cart-C imports (11 in this file + 3 live
  elsewhere), stripping 325 bridge export roots and their exclusive helpers
  (glue saving 45,056 B; no duplicate bridge bodies found, so dedupe is one
  table + minimal export set). `PHYS3D`/`AOT_WASM_MIN_BRIDGE` read with
  `@hasDecl` fallback. (4) `engine.zig` + physics bridge helpers comptime-gated
  on `PHYS3D` (default true); (5) all 17 `render3d.zig` public entries
  comptime-gated on `RENDER3D` (default true). Strips are only active in the
  one-cart AOT glreal profile; every normal build keeps all subsystems/exports.
- **Gate `scripts/test_O1_wasm_size.sh`** (new; normal run rc=0):
  `O1_WASM_SIZE_GATE aot_bytes=6487023 ceiling=6487023 pre_o1=6740292
  old_committed=14212595 PASS=11 FAIL=0`, `O1_WASM_SIZE_GATE_OK`. Build
  fresh AOT (6,487,023 B, sha256 `fa381c484ef0820c…`), structure (0 custom,
  `env.lila_gl_bridge` import + `lila_js_glreal_set` kept, 265 exports,
  stripped `lila_phys_step`/`lila_phys_reset`/`lila_mesh_tile` absent).
  Parity: (a) AOT vs fresh standard web_js Wasm on the fresh Turbo cart —
  idle 60 frames both `0x0F7B4384B35A5CC7` (frame 30
  `0x225A0A63666D5A8C`) and 60-frame input movie both
  `0x78DF36593C433925`, every-frame hash files identical; (b) F6b oracle
  100,014 cases on fresh `DD_KERNELS=true` `wasm.zig` build =
  `0x0955DE10843CDB84` (native VM pin); DD off standard 1,182,641 B vs DD on
  wasm.zig 1,187,781 B, both build/run; (c) V1 `.libyte` e2e unchanged:
  12 demo carts x native/Node/Chromium, 30 frames, `V1_GATE carts=12
  mismatches=0 PASS=4 FAIL=0`; (d) `test_state_gate.sh`: 90/90 hashes +
  9/9 snapshots. `--sabotage` proves the size check rejects 6,487,024 B
  against the locked ceiling and 6,487,023 B against a wrong 6,487,022 B
  ceiling; prints sabotage marker and exits rc=1.
- **Full battery before accept**: `cargo test --release` (461 lib + 195 bin,
  2 ignored), `test_state_gate.sh` 90/90+9/9, `test_fp_rules.sh` PASS,
  `render_gate.sh --strict` ALL GREEN (8/8, 26/26), `freeze_goldens.sh
  --check` 124 files zero drift, O1 gate + `--sabotage` above.
- **NOT VERIFIED**: ARM64 execution; real GPU/WebGL pixel parity (AOT was
  checked in Node against standard Wasm, not in a browser WebGL context);
  any timing/speed claim (no benchmark run); snapshots from the AOT glreal
  module itself (state gate snapshots are native; V1 Chromium uses standard
  Wasm). The AOT profile's `PHYS3D=false`/`RENDER3D=false` depend on the
  linked cart not executing physics/3D opcodes; normal profiles keep both
  true.
- **Sanad notes**: stale committed `turbo_rush/turbo_rush_html.libyte`
  (`0c6058ae…`, 543,941 B, pre-F4) mismatches current lilac rebuild
  (`bd35491a…`, 540,906 B) and crashes current runtime (`old_rc=134`); fresh
  cart runs. Old pins in `test_turbo_diff_fuzz.sh` and `browser_pages.mjs`
  were not edited per zero-drift rule; refresh the committed cart/pins (or
  retire them). The `cbackend.rs` snippet fix is needed for fresh AOT on
  current main and was added to the O1 lock row. No tracked `.wasm`/golden
  was changed.

# F6b — direct i64(Q24.8 fixed) conversion

- **Source surface**: `i64(x)` now accepts a Q24.8 fixed **value** (variable,
  field, `fixed(...)`, expression) and converts it directly. A fixed
  **literal** still rejects: `i64(1.5)` fails with `i64() needs
  int/u64/f64/dd, got Fixed` (v54 rule and negative tests kept). `i64(i64)`
  stays identity; `i64(int(...))` still works for old carts and equals the
  new path. No Q32.32 source type exists; Q32.32 stays on the existing direct
  builtin `q32_to_i64` (F5c id 76).
- **Semantics / range**: Q24.8 raw i32 cell sign-extends to i64 and shifts
  arithmetically `raw >> 8` (floor for negative non-integers), exact; same
  value as `i64(int(x))`. Q32.32 `q32_to_i64` uses the pinned F5c
  `@divTrunc(raw, 2^32)` (truncation toward zero = plain magnitude shift
  `|raw| >> 32` with sign restored). Result is always a full i64, so
  out-of-range cannot happen.
- **Opcode**: Lane A window `I64_FROM_FIXED` = 0xFE23 declared in
  `spec/render_spec.toml`; `cargo build --release` regenerated Rust/Zig ids,
  gates, registry and host ABI (no generated file hand-edited). F6
  0xFE20..0xFE22 and F5b/F5c ids 64..80 untouched (asserted in the gate).
- **Single kernel**: `runtime/src/core.zig` `i64FromFixed(v: i32) u64 =
  @bitCast(@as(i64, v) >> 8)`; VM dispatch, C AOT old_stmt/vreg/snippet
  (`lila_i64_from_fixed`), LLVM AOT call, bridge export and header prototype
  all use it. Stack shape: one 32-bit cell in, one wide i64 cell out.
- **Fixtures/gate**: `tests/fixed/f6b_probe.lila` (14 Q24.8/Q32.32 corners),
  `tests/fixed/f6b_oracle.lila` (14 corners + 100,000 deterministic raw cases;
  each printed dd line is one exact integer encoding both direct and Q32.32
  results; `acc`/`accq` globals fold all 100,000 results into the ABI state
  hash), `tests/fixed/f6b_reject.lila`, `tests/fixed/f6b_oracle.py`,
  `scripts/test_f6b_i64fixed.sh`. Gate normal run rc=0: static pins pass;
  `i64(1.5)` rejected rc=1 with the v54 message, no cart; VM probe 14/14
  corners, 0 mismatches, old-path count 0; oracle 100,000 raw Q24.8 checked
  against plain `raw >> 8` and 100,000 raw Q32.32 checked against the
  magnitude-shift/trunc reference (+14 corners), 0 mismatches on VM, C
  interp, C AOT, LLVM interp, LLVM AOT (100,014 lines each, old-path count
  0); run_diff `C:OK LLVM:OK PASS 1 FAIL 0`; fresh Wasm build runs the oracle
  cart via Node with ABI hash `0x0955DE10843CDB84` equal to native VM; Wasm
  size with vs without the F6b dispatch arm 1,187,781 B vs 1,187,605 B,
  delta +176 B. `--sabotage` breaks `>> 8` to `>> 7`, proves the marker
  landed, probe reports 12 mismatches (11 values + old-path counter), gate
  exits rc=1.
- **Gates**: `cargo test --release` 461 lib + 195 bin pass (2 ignored);
  `test_state_gate.sh` 90/90 hashes + 9/9 snapshots; `test_fp_rules.sh` PASS;
  `render_gate.sh --strict` ALL GREEN (8/8 tests, 26/26 mosaic); 
  `freeze_goldens.sh --check` 124 files zero drift.
- **NOT VERIFIED**: ARM64 execution; Wasm stdout (dd.print is a no-op in
  Wasm, so the Wasm proof is execution of the 100k-conversion cart plus ABI
  state-hash parity with the VM, not printed lines); no Q32.32 source type
  added (out of scope; new opcode only for Q24.8 `i64(fixed)`).
- **Sanad notes**: brief says Q32.32 "`raw >> 32`" (plain shift). The pinned
  F5c `q32_to_i64` contract is truncation toward zero (`@divTrunc`), which
  differs from an arithmetic shift on negative non-integer raws (raw=-1:
  trunc 0 vs shift -1). The existing contract and fixture were kept; the gate
  checks the Q32.32 path against the magnitude-shift/trunc reference. Also
  the brief said "new opcodes" (plural), but only Q24.8 needed a new opcode:
  Q32.32 already has direct `q32_to_i64` (id 76) and no source type.

# F6 — dd source params/returns + single-rounded fmaDD

- **Sanad rulings carried forward from F5c** (logged here per instruction): keep
  the existing `i64(int(x))` source surface for Q24.8 -> i64; leave `dd` ->
  Q32.32 and `dd` -> Q24.8 deliberately unsupported (no direct opcode;
  f64 bridges would lose the low cell / double-round).
- **Source boundary**: `Ty::DD` added to `ast.rs`; parser accepts `dd` in
  param/field type position; checker maps `Ty::DD => VT::DD` and accepts dd
  returns; dd arrays/pool fields/entity fields are rejected loudly (pass dd as
  function params/returns or use locals). `fmaDD(a,b,c)` source builtin maps
  to `VT::DD` and codegen converts operands then emits `OP_DD_FMA`. dd params
  occupy two local cells (hi at slot, lo at slot+1) and call args pass both
  cells (`arg_cells += 2`); wrappers, two params, and return values keep both
  cells without a hidden global or widening step.
- **dd return channel**: existing State ABI prefix stays exactly 12568 B
  (`LilaState` size/ret_val offset asserts unchanged). A vm-internal tail field
  `State.ret_dd_lo` (after `try_slot`, never hashed/snapshotted) holds the low
  cell; `RET_DD` pops lo then hi, stores hi in `ret_val` and lo in
  `ret_dd_lo`, then pops the frame; `RET_GET_DD` pushes hi then lo. Bridge
  accessors `lila_ret_dd_lo_set/get` expose the tail register to AOT.
- **Spec/opcodes**: Lane A window 0xFE20..0xFE22 declared in
  `spec/render_spec.toml`: `DD_FMA` 0xFE20, `RET_DD` 0xFE21, `RET_GET_DD`
  0xFE22 (`form = [none,none,none]`, tier all). `cargo build --release`
  regenerated Rust/Zig ids, registry, gates and host ABI; no generated file
  hand-edited. F5b `Q32_MAX_SUB=74` and F5c ids 75..80 (`CONV_MAX_SUB=80`)
  pins unchanged (asserted in the new gate).
- **fmaDD correctness**: `runtime/src/ddmath.zig` `fmaDD` canonicalizes inputs,
  handles NaN/Inf/zero/overflow explicitly (NaN canonical `0x7ff8...`, inf
  passed through, zero-product exact add), then adds the addend z and all four
  exact product terms (`twoProd(x.hi,y.hi)`, `x.hi*y.lo`, `x.lo*y.hi`,
  `x.lo*y.lo`) into one `Exp` and calls `expRound` once. No mul-then-add
  double rounding; no std.math/@mulAdd/128-bit integer. `f3_eval.zig` adds
  native `f3_fma` export for the oracle; VM `OP_DD_FMA`/C snippet/LLVM call
  all use `lila_dd_fma` -> the same kernel.
- **Backends**: C old_stmt lowers DD_FMA (pop cl,ch,bl,bh,al,ah -> call
  lila_dd_fma -> push hi,lo), RET_DD (pop lo/hi -> ret_val + lila_ret_dd_lo_set
  -> return) and RET_GET_DD (push ret_val + lila_ret_dd_lo_get). LLVM lowers
  the same three ops with `%LilaDD` extractvalue and i64 declarations. DCE
  treats RET_DD as terminal; vreg model leaves the new ops on the straight
  line/fallback path. `lila_aot_runtime.h` declares the three new leaves.
- **Fixtures/oracle/gate**: `tests/dd/f6_probe.lila` (5 paths),
  `tests/dd/f6_oracle.lila` (20,000 cases x 5 paths: one(a), two(a,b),
  wrap(a,b), fma_dd(a,b,c), chain(a,b,c) using fma_dd return as fmaDD arg),
  `tests/dd/f6_oracle.py` (mpmath 110 digits; native f3_fma bit oracle every
  10th case crafted cancellation c = -round_dd(a*b); source path oracle),
  `scripts/test_f6_dd.sh`. Gate normal run: native oracle 20,000 cases
  0 mismatches / 0 noncanonical / worst 0.249799 dd ulp; source paths
  100,000 dd lines each on VM, C interp+AOT, LLVM interp+AOT, 0 mismatches on
  all five paths; run_diff C:OK LLVM:OK PASS 1 FAIL 0. Sabotage leg replaces
  fmaDD with double-rounded `add(mul(a,b),c)` in a temp runtime copy, proves
  the marker landed, native oracle reports 3,586 mismatches (oracle rc=1),
  gate exits rc=1. Wasm temp build: DD_KERNELS off default 1,180,607 B, on
  1,187,572 B, delta +6,965 B; tracked wasm blobs untouched.
- **Gates**: `cargo test --release` 461 lib + 195 bin pass (2 ignored);
  `test_state_gate.sh` 90/90 hashes + 9/9 snapshots; `test_fp_rules.sh` PASS;
  `render_gate.sh --strict` ALL GREEN (26/26); `freeze_goldens.sh --check`
  124 files zero drift; `test_abi_v3.sh` PASS rc=0 (27 checks, 3/3 F4 +
  2/2 F5c sabotage legs landed+killed, Wasm F5c off=1,178,941 on=1,180,607
  delta=1,666); `test_f6_dd.sh` PASS rc=0 and `--sabotage` rc=1.
- **NOT VERIFIED**: ARM64 execution; full engine Wasm execution of a .libyte
  cart in node/browser (only Wasm builds / kernel surfaces checked); no
  additional dd memory formats (dd arrays/pools/entity fields deliberately
  still rejected); no unary-minus f64-literal fix (source fixtures use
  subtraction; pre-existing F4 surface left untouched).

# B2 — WGSL twin for the Mosaic terrain draw path

- **Built**: `runtime/src/modal_mesh_terrain.wgsl` (compute entry `mt_main`)
  runs the `hitTerrain` law of `modal_mesh.zig`: the conservative AABB reject,
  two front-face Moller-Trumbore solves per cell, nearest t, miss -1. Every
  step is mul/add/div/sqrt in the same order; this path has no sin/cos.
  `modal_mesh.zig` gains `pub` on `Grid` and `hitTerrain` so the reference
  calls the shipped code.
- **Reference**: `runtime/src/probe_terrain_twin.zig` builds a deterministic
  32 x 32 heightmap (cell 0.25, origin (0.5,-0.5,1.0), translation
  (0.25,0.1,0.5)), 512 rays, and writes heights/grid/cases and the Zig words
  (hit, t bits).
- **Gate**: `scripts/test_B2.sh`; runner `tools/terrain_twin_wgsl.mjs` on Dawn /
  SwiftShader, both buffers compared word for word.
- **Measured**: `TERRAIN TWIN diff=0 words=1024 hits=106`. `--sabotage` catches
  both faults: the WGSL cell step on z gives diff 68; the shipped Zig cell step
  gives diff 68 (so the reference is `modal_mesh.hitTerrain` itself).
- **Not verified**: no `@Vector(8,f32)` SIMD kernel exists for this path; the
  device is SwiftShader, not a real GPU. The twin covers `hitTerrain` only, not
  the per-cell shading normal that render() recomputes from the hit cell.

# B1 — WGSL twin for the Mosaic mesh draw path

- **Built**: `runtime/src/modal_mesh_twin.wgsl` runs the DRAWQ_TMESH law of
  `modal_mesh.zig` (transform, front-face Moller-Trumbore, nearest t, summed
  normal, `shadeMesh`) as a WGSL compute entry `mm_main`. Every step is
  mul/add/div/sqrt in the same order. `modal_mesh.zig` gains `pub` on the
  shipped helpers plus `Rot` / `rotFromAngles` / `xformRot`, so sin/cos are
  computed once per row and both sides take the same six numbers; `xform` now
  calls `xformRot`, so there is one copy of the law.
- **Reference**: `runtime/src/probe_mesh_twin.zig` calls those shipped functions
  on a fixed octahedron row, 512 rays, and writes cases/verts/nrms/idx/row and
  the Zig words (hit, t bits, normal bits x3, shade bits, colour).
- **Gate**: `scripts/test_B1.sh`; runner `tools/modal_mesh_wgsl.mjs` on Dawn /
  SwiftShader from the playwright Chromium, both buffers compared word for word.
- **Measured**: `MESH TWIN diff=0 words=3584 hits=150`. 512 rays x 7 words, 150
  hits, zero mismatching words. `--sabotage` catches both faults: WGSL shade
  constant 0.65 -> 0.66 gives diff 150; the shipped Zig shade constant 0.35 ->
  0.36 also gives diff 150 (so the reference is `modal_mesh.zig` itself).
- **Not verified**: no `@Vector(8,f32)` SIMD kernel exists for this path, so no
  SIMD parity is claimed. The device is SwiftShader, not a real GPU.

# F5c — two-word memory formats and ABI v3 conversion matrix

- **Built**: new spec section `[[conv_math]]` ids 75..80 (`CONV_Q32_FROM_I64`,
  `CONV_Q32_TO_I64`, `CONV_Q32_FROM_F64`, `CONV_Q32_TO_F64`,
  `CONV_Q32_FROM_FIXED`, `CONV_Q32_TO_FIXED`) on the existing `0xFE11
  MATH_EXT` `a` field; F5b's `Q32_MAX_SUB=74` pin and gate stay untouched.
  `cargo build` regenerated Rust/Zig ids, registry, gates and host ABI; no
  generated file was hand-edited. `runtime/src/q32.zig` adds six boundary
  kernels (`rawFromI64/rawToI64/rawFromF64/rawToF64/rawFromFixed/rawToFixed`)
  wired through VM `hConv`, C snippets, LLVM lowering and six bridge exports +
  C prototypes. Source builtins `q32_from_i64/q32_to_i64/q32_from_f64/
  q32_to_f64/q32_from_fixed/q32_to_fixed` added; source casts `fixed(i64)`,
  `f64(dd)`, `i64(dd)` added. Existing v54 contract `i64(1.5)` rejection stays
  unchanged (not edited); legacy Q24.8 -> i64 is `i64(int(x))`.
- **Conversion matrix** (opcode/ABI id lives on `0xFE11` MATH_EXT `a` unless
  noted; spec `render_spec.toml` lines 4025..4053, generated
  `compiler/src/gen_opcodes.rs:415..420`):
  - i64 -> f64: `OP_I642F64` 0xE2, exact in `[-2^53, 2^53]`, RNE outside.
  - f64 -> i64: `OP_F642I64` 0xE1, trunc toward zero, NaN->0, saturates i64
    MIN/MAX; exact only for integer-valued f64 in `[-2^53, 2^53]`.
  - f64 -> dd: `DD_FROM_F64` id 57, exact. dd -> f64: `DD_TO_F64` id 58,
    rounded IEEE RNE.
  - i64 -> dd: `DD_FROM_I64` id 59, exact for all i64. dd -> i64:
    `DD_TO_I64` id 60, trunc toward zero, NaN->0, saturates i64 MIN/MAX.
  - i64 -> Q24.8: `fixed(i64)` = `OP_I642F64` + `OP_F642FIX` 0xAE, RNE,
    exact `[-8388608, 8388607]`, saturates outside.
  - Q24.8 -> i64: `i64(int(x))` = `OP_F2I` 0x3F (`raw >> 8`, floor toward
    -infinity) + `OP_I2I64` 0xDE; exact iff fraction is 0 (negative fractions
    floor, not truncate).
  - Q24.8 -> f64: `OP_FIX2F64` 0xAD, exact; f64 -> Q24.8: `OP_F642FIX` 0xAE,
    RNE, saturates i32. Q24.8 -> dd: `dd(f64(x))` exact.
  - i64 -> Q32.32: id 75, exact `[-2^31, 2^31-1]`, saturating outside.
  - Q32.32 -> i64: id 76, trunc toward zero, exact iff low 32 raw bits 0.
  - f64 -> Q32.32: id 77, nearest `@round` ties-away-from-zero, saturating,
    NaN->0. Q32.32 -> f64: id 78, rounded IEEE RNE `raw / 2^32`.
  - Q24.8 -> Q32.32: id 79, exact `raw << 24`. Q32.32 -> Q24.8: id 80, RNE
    ties-to-even from low 24 bits, saturates i32 MIN/MAX.
  - Deliberately unsupported: `dd -> Q24.8` (no direct opcode; f64 bridge can
    double-round, so `fixed(dd)` is rejected); `dd <-> Q32.32` both ways (no
    direct opcode; exact split not implemented and f64 bridge loses low bits/
    double-rounds).
- **Unified two-word memory**: `runtime/src/core.zig` adds `WideLoc`,
  `loadWide`, `storeWide` (bit-window and lo/hi word-pair variants). Entity
  64-bit `extractBits/depositBits` delegate to them; VM globals/entities use
  the entity helpers; VM arrays/pools and bridge array/entity-array/pool
  helpers call `core.loadWide/storeWide` directly. One code path for globals,
  entity fields, arrays and pools instead of four copies.
- **Fixtures/gate**: `tests/abi_v3/conversions.lila` (i64/f64/dd/Q32.32/
  Q24.8 round trips + global/array/pool two-word paths) and
  `tests/abi_v3/two_word_entity.lila` (entity f64 read/update/read). Both log
  `dd 0.000000000000000000000000000000e+000` and pass VM, C AOT and LLVM AOT
  in `scripts/test_abi_v3.sh` section 3b. New section 5 sabotage legs:
  (a) `F5C_SABOTAGE_CONV_LOW32_ONLY` (conv leaf masks low 32 bits) marker
  landed then killed by conversion fixture stdout mismatch (run_diff rc != 0);
  (b) `F5C_SABOTAGE_WIDE_HI_DROPPED` (loadWide drops high word) marker landed
  then killed by two-word fixture stdout mismatch (run_diff rc != 0).
- **Wasm**: gate section 6 measured conversion off **1,177,529 B**, on
  **1,179,195 B**, delta **+1,666 B**; fresh on binary sha256
  `dc634d66db3c60b236fefc604105822cef64f2a7f7ec460cf2d7c29ddcaf427e`,
  1,179,195 B, copied identically to `runtime/wasm.wasm` and `web/lila.wasm`.
- **Gates**: `cargo test --release` 461 lib + 195 bin pass (2 ignored);
  `test_state_gate.sh` 90/90 hashes + 9/9 snapshots; `test_fp_rules.sh` PASS;
  `render_gate.sh --strict` ALL GREEN (26/26; naga-validated);
  `freeze_goldens.sh --check` 124 files zero drift; `test_abi_v3.sh` PASS
  rc=0 (3/3 old + 2/2 new sabotage legs landed+killed, 27 checks). No existing
  gate text assertion was edited or loosened; no golden re-recorded; no
  3-strike reset needed.
- **NOT VERIFIED**: entity fixture combinations with `if` inside entity loops
  or combined entity + pool in one cart hit an existing apparent lowering/
  loader mismatch (`BADHDR` or missing print) and were kept out of this
  slice's fixtures; full Wasm engine cart execution (only Wasm build size and
  VM/AOT fixtures checked); ARM64 runtime execution.

# F5b — native Q32.32 fixed point, legacy Q24.8 proof, i64 mul/div/rem

- **Built**: new spec section `[[q32_math]]` (11 rows, ids 64..74 on the
  existing `0xFE11 MATH_EXT` `a` field; 49 `math_ext` + 15 `dd_math` rows
  unchanged). `cargo build` regenerated the Rust/Zig ids, registry, gates and
  ABI files; no generated file was hand-edited. `runtime/src/q32.zig` now has
  integer-only kernels used by every tier: `rawAdd`/`rawSub` saturating signed
  64-bit, `rawMul` exact i128 product then `>> 32` (floor, round toward
  -infinity) and saturate, `rawDiv` trunc((a<<32)/b) with b==0 -> 0 and
  saturate, `rawSqrt` 64-bit digit-by-digit floor(sqrt(raw<<32)) with
  negative -> 0, and signed raw comparisons; no f64/@sqrt/fromF64/toF64 in
  any operation body (`fromF64`/`toF64` stay boundary conversions). Source
  builtins `q32_add/sub/mul/div/sqrt` take raw i64 cells and return i64;
  `q32_eq/ne/lt/gt/le/ge` return bool. VM `hQ32`, C `math_ext_snip` (bridge
  leaves), LLVM declarations/calls, and the Wasm VM dispatch call the same
  kernels; `lila_aot_bridge.zig` exports and `lila_aot_runtime.h` prototypes
  add the 11 leaves.
- **Legacy Q24.8 and i64**: legacy `core.zig` `mulF`/`divF`, VM handlers and
  the C/LLVM Q24.8 snippets are unchanged (source formulas pinned in the
  gate). The existing i64 family in `core.zig` was already native and guarded:
  `i64Mul` wraps; `i64DivS` has /0 -> 0 and INT_MIN/-1 -> MIN wrap;
  `i64ModS` has /0 -> 0 and INT_MIN%-1 -> 0; VM and both AOT backends already
  call those same functions/bridge leaves. F5b pins that behaviour across
  VM, C AOT, LLVM AOT and Wasm and adds explicit edge coverage.
- **Exactness** (`scripts/f5b_accuracy.py`, 20,000 inputs per op, bit-exact
  vs a Python integer reference): Q32.32 11 ops x 20,000 = **220,000,
  0 mismatches**; legacy Q24.8 4 ops x 20,000 = **80,000, 0 mismatches**;
  i64 5 ops x 20,000 = **100,000, 0 mismatches**. Rules: add/sub/mul/div
  saturate to i64 MIN/MAX; mul is floor(product/2^32); div is
  trunc((a<<32)/b), b==0 -> 0; sqrt is floor(sqrt(raw<<32)), negative -> 0.
- **Bit identity**: legacy Q24.8 formulas are untouched and matched the
  reference on all 80,000 inputs, so **no legacy Q24.8 value changed bits**.
  An extra comparison of the existing Q32 API (`add/sub/mul/divOr/neg`)
  against `q32.zig@94d5c2d` over 10x10 edge corners plus 20,000 PRNG raw
  pairs = **100,400 checks, 0 mismatches**. The new Q32 opcodes had no old
  carts or values; all 124 goldens reported zero drift.
- **Backend / Wasm**: `tests/f5b/probe.lila` (Q32 saturation/div0/sqrt0 and
  all 11 leaves) and `tests/f5b/backend.lila` (20,000-iteration loop over all
  Q32 leaves, i64 wrapping mul and explicit INT_MIN/-1, /0, %0 corners, and
  legacy Q24.8 including runtime div-by-zero and extreme cells) both give
  `C:OK LLVM:OK`, `PASS 1  FAIL 0`; golden preflight 124 files zero drift.
  Wasm kernel surface (`runtime/src/q32_eval.zig` compiled to wasm32, same
  `q32.zig`/`core.zig` source): **20 ops x 20,000 = 400,000 inputs,
  wasm_mismatches=0**, `f5b_eval.wasm` 2,181 B. Fresh `wasm.zig` build sha256
  `17b8a09328fcdd409ad10056d29862affa83ef7e15e40be0c880afaeffb21cc7`,
  1,176,836 B, is byte-identical to both tracked `runtime/wasm.wasm` and
  `web/lila.wasm`.
- **Wasm size on/off**: F5b off (temp tree with Q32 dispatch + bridge leaves
  removed) **1,173,527 B**, on (default) **1,176,836 B**, delta **+3,309 B**;
  F4/Job1 baseline 1,173,527 B, after-before **+3,309 B**.
- **Speed** (`scripts/f5b_speed.py`, 60,000 iterations, 5 interleaved pairs,
  ReleaseFast, shared noisy VM; before = `q32.zig@94d5c2d`, after = current
  raw kernels; sqrt before is an explicitly labeled f64 boundary-round-trip
  proxy because old Q32 had no sqrt): medians before -> after, pair-delta
  median, ratio: add 0.120 -> 0.110 ms, -0.014 ms, 0.92x; sub 0.113 ->
  0.110 ms, -0.006 ms, 0.97x; mul 0.110 -> 0.107 ms, -0.004 ms, 0.98x;
  div 0.271 -> 0.260 ms, -0.011 ms, 0.96x; sqrt 0.279 -> 2.018 ms,
  +1.740 ms, 7.22x (integer digit-by-digit vs f64 proxy). Raw five pair
  deltas in pair order 0..4: add [+0.012 -0.014 -0.007 -0.035 -0.034] ms;
  sub [+0.000 -0.006 -0.011 -0.000 -0.007] ms; mul [-0.013 +0.002 -0.004
  -0.003 -0.004] ms; div [+0.031 +0.011 -0.019 -0.023 -0.011] ms; sqrt
  [+1.713 +1.741 +1.773 +1.740 +1.722] ms. No speedup claim for
  add/sub/mul/div; sqrt is slower than the f64 proxy.
- **Sabotage legs** (`scripts/test_fixed_native.sh`, each marker asserted
  landed before the failing run): (a) `i64DivS` INT_MIN/-1 guard made a
  panic -> accuracy process died rc=134 with `F5B SABOTAGE: trap on
  INT_MIN / -1`; (b) legacy `mulF` shift changed `>> 8` to `>> 7` -> legacy
  accuracy rc=1, `LEGACY_Q24_8_ACCURACY_FAIL ... total=4000
  mismatches=971`; (c) bridge `lila_q32_add` changed to call `rawSub` ->
  run_diff rc=1 (VM != C/LLVM AOT).
- **Gates**: `cargo test --release` 461 lib + 195 bin pass (2 ignored);
  `test_state_gate.sh` 90/90 hashes + 9/9 snapshots; `test_fp_rules.sh` PASS;
  `render_gate.sh --strict` ALL GREEN (26/26; generated WGSL naga-validated);
  `freeze_goldens.sh --check` 124 files zero drift; `test_fixed_native.sh`
  PASS rc=0. No gate text assertion was loosened; no golden was re-recorded;
  no 3-strike reset was needed.
- **NOT VERIFIED**: full engine Wasm execution of a `.libyte` cart in node /
  Wasm AOT cart harness (the shared Wasm kernel surface was executed and
  compared); ARM64 runtime execution; speed numbers are from a noisy shared
  VM; legacy Q24.8 has no new opcodes (existing operators only).

# F5a Job 2 negative result — native f32 DF kernels built, measured, reverted

- **What was built**: `runtime/src/fmath32_{df,trig,invtrig,explog,misc}.zig`
  (48-bit f32 double-float kernels for all 17 f32 transcendentals, with no
  binary64 value/op; explicit `ffast.fmaRaw32`; f32 add/sub/mul/div/sqrt/
  comparisons already direct locked ffast f32 hardware ops). `fmath64.zig` f32
  entry points routed to these kernels behind `F2_KERNELS`; fallback
  `fb.*F32` when off. Reverted in full because it bought nothing and cost size
  and speed: the 48-bit DF pair does more work than one hardware f64 evaluate
  plus exact RNE narrowing, while f32 accuracy was already 34/34 <=0.5 ULP.
- **Accuracy (mpmath, 20,000 inputs/op, edges included)**: 34/34 rows <=0.5
  ULP. f32 worst ULP: sin 0.499989, cos 0.499979, tan 0.499999, asin 0.499991,
  acos 0.499952, atan2 0.499976, exp 0.499983, exp2 0.499999, log 0.499961,
  log2 0.499971, pow 0.500000 displayed (`over_0.5=0`), sinh 0.499988,
  cosh 0.499995, tanh 0.499979, hypot 0.499901, cbrt 0.499992, fmod 0.000000.
  All 17 f32 rows changed 0 bits vs the f64 route (bit fixture `rows=34
  total_changed=9391`; only F4's fixed f64 rows asin 526, acos 4747, atan2
  3027, hypot 1091). Accuracy was already perfect before Job 2.
- **Per-op f32 vs f64 speed (ReleaseSafe, 200 frames, 5 interleaved pairs,
  shared noisy VM; medians and all five f32-f64 pair deltas in ms)**:
  sin f64 78.88 / f32 89.90 ms = 1.14x [-4.70 +30.12 -3.40 +64.75 +12.23];
  cos 68.60 / 86.61 = 1.26x [+1.14 +7.81 +21.00 +25.97 +15.92];
  exp 80.53 / 81.83 = 1.02x [+9.72 +13.83 -20.00 +10.20 +5.30];
  log 65.33 / 68.96 = 1.06x [+3.63 -19.01 -0.32 +5.91 +6.62];
  pow 76.00 / 104.89 = 1.38x [+14.50 +19.16 +10.14 +34.96 +37.59].
  No f32 op got a speed gain; every median was equal or slower than f64.
- **Gate ratio before/after**: `test_fmathex_speed.sh` on the F4/Job 1 tree
  was 2.08x (on 434.2 ms / off 209.1 ms, noisy); with Job 2 it was 3.48x
  (on 327.6 ms / off 94.2 ms, pair-delta +241.6 ms), above the 3.0x target
  F2a bought, under the 4.0x fail bar. The new f32-vs-f64 sabotage leg also
  landed and failed at 8.97x (`F32F64_SPEED_FAIL op=exp`), but the shipped
  ratios themselves show no gain.
- **Wasm cost**: F2_KERNELS on grew 1,173,527 B -> 1,224,329 B (+50,802 B);
  on/off delta 44,881 B -> 95,683 B; FP_NATIVE on 1,224,329 B / off 1,244,789 B
  (delta 20,460 B). Fresh Wasm twins grew to 1,224,329 B.
- **Decision**: revert Job 2 only, keep Job 1 gate re-runs and everything from
  `ecde168`. The revert commit restores the tree to `ecde168` except this
  record. No gate assertion was loosened, no golden hash moved.

# Slice 12a reset under the 3-strike rule

Gate: `scripts/test_lights_shadow.sh` (lights half).
Failing assertion: `FAIL: sabotage runner build failed`, after `PASS: SABOTAGE lights landed`.
Expected: the sabotaged temporary runner builds and then fails the lit probe check.
Real: the Zig build of the sabotaged runner failed, so the anti-vacuous leg could not run.

Root cause: the sabotage patch replaced `lit_q = lightSum(hp, best.n);` with `lit_q = 0; // SABOTAGE lights` inside a block that still declared `const hp = ...;`. In Zig an unused local constant is a compile error, so the temporary runner did not compile. The light law and the lit probe values were correct (sphere `(255,53,53)`, box `(47,205,62)`, mesh `(52,105,255)`, terrain `(210,195,60)`); the sabotage patch was wrong because it left `hp` unused.

Slice 12a is reset. The next attempt will be split into smaller slices.

# Slice 14c-2 — Vorbis PCM decode (native-only, fixed-point)

- Implemented `runtime/src/vorbis.zig` (streaming decoder, one packet at a
  time, overlap-add tail state, no whole-PCM buffer) and the checked-in
  fixed-point tables in `runtime/src/vorbis_twiddle.zig` (`COS_Q22[8192]`
  Q22, `FLOOR_DB_Q24[256]` Q24, `WINDOW_*_Q20` half-windows Q20). All decode
  arithmetic is integer: spectral/residue Q20, floor Q24, floor apply
  `(res*floor + 2^23) >> 24`, IMDCT Q20*Q22 accumulated i64 then
  `(acc + 2^26) >> 27` -> Q15, window/overlap `(a*w1 + b*w2 + 2^19) >> 20`
  -> Q15, clamp i16. 44.1 kHz returns `E_VORBIS_BAD_RATE`; unsupported
  features return named errors (`E_VORBIS_UNSUPPORTED_FLOOR0`,
  `E_VORBIS_UNSUPPORTED_CODEBOOK`, `E_VORBIS_UNSUPPORTED_FEATURE`, ...).
- `lilac forge ogg --decode <in.ogg> -o <out.wav>`: `runtime/src/vorbis_c.zig`
  is built by `compiler/build.rs` into a PIC static Zig library (`-O
  ReleaseFast -fPIC`) linked into `lilac`. Writes 16-bit PCM WAV at stream
  rate; birdsong -> 144,000 frames / 288,044 B / sha256 `2002c543...`; stereo
  fixture -> 4,800 frames / 19,244 B / sha256 `d21b0938...`.
- Added `ogg_file "file.ogg"` bake (`__ogg_dataN` GARR cells: cell 0 length
  then packed little-endian 4-byte words), Lila builtin `ogg_decode_load`
  using existing `OP_PHYS_BODY` selector 35 (VM + C AOT + LLVM AOT), native
  bridge `runtime/src/vorbis_rt.zig`, and `runner --ogg-decode-out`. No new
  opcode in `spec/render_spec.toml`; mixer/effects/`c.mem` untouched.
- Decoder is native-only behind `OGG and !isWasm()` inside the existing
  bridge comptime block; Wasm OGG off/on stay byte-identical at 14c-1 pins
  (`1,081,598 B / 32a23fd8...` and `1,082,237 B / b3169db6...`). Native OGG
  off links no decoder strings (gate checks absent `E_VORBIS_UNSUPPORTED_FLOOR0`).
- Fixture `tests/audio/stereo_couple.ogg`: 5,011 B sha256 `25593a4e...`,
  first 4,800 stereo frames of CC0 `tests/audio/music.wav`, soundfile/libvorbis
  Vorbis encode. Reference comparison soundfile 0.14.0 / libsndfile 1.2.2 /
  numpy 2.5.5: birdsong max abs 1, RMS 0.499229, corr 0.999999893411;
  stereo max abs 2, RMS 0.539869, corr 0.999999998328.
- `scripts/test_vorbis_decode.sh`: PASS=25 FAIL=0 SKIP=0, including cross-
  runtime Zig/C/LLVM hashes and 3 asserted sabotage legs (floor peak 0;
  overlap tail and stereo coupling skipped both change the WAV sha), all
  markers landed before compile.
- Root cause note: a separate new `comptime {}` block in `lila_aot_bridge.zig`
  changed the Wasm binary layout even when its branch was false; folding the
  native export selection into the existing 14c-1 comptime block restored
  both Wasm pins byte-for-byte.

# Slice 14c-3 — Ogg playback through the mixer ABI + output sink

- `audio_clip_load` accepts baked `__ogg_dataN` blobs (cell 0 length + `OggS`
  magic) as well as `.lilawav`. Native Ogg load streams packets directly into
  the bounded mixer sample store via `vorbis.decodeOggToSamples()` (no whole
  PCM intermediate, no new opcode/wire version; existing `OP_PHYS_BODY`
  selector 32). Cap: `MIX_CLIP_SAMPLES = 131,072` i16 samples shared across
  8 clips (65,536 stereo frames / 131,072 mono frames); overflow returns -2
  and prints `E_AUDIO_CLIP_CAP`; decode failure returns -3 + `E_VORBIS_*`.
- `compiler/src/codegen.rs`: `audio_play` uses the 14a mixer selector 30 when
  the cart bakes `__wav_dataN` or `__ogg_dataN`; Ogg-only carts previously
  fell into the legacy D1 player (returned -1).
- Ogg goes through the same Q8.8 bus gains, low-pass, delay and soft clip.
  Fixture `tests/audio/audio_ogg_fx.lila` (stereo_couple.ogg on three FX
  buses) renders 15,360 stereo frames / 61,484 B, peak 25,331, sha256
  `c0879b7f2cd22430e6a31b94f1c9dc543cca1fd2a5ddc243a95d5755f302e4b1` on
  Zig = C AOT = LLVM AOT.
- `runtime/src/audio_sink.zig` + runner `--audio-sink null|capture:<wav>|alsa`
  (and `alsa:<device>`): consumes the exact 256-frame mixer block also fed to
  `--audio-render`. Capture sink writes byte-identical 48 kHz stereo WAV
  (same sha `c0879b7f...`). ALSA is dynamically loaded, 48 kHz S16_LE stereo,
  256-frame blocks, behind `AUDIO_SINK` profile knob (default off); missing
  lib/device prints `E_AUDIO_NO_DEVICE` and keeps the game running. Sink does
  not touch `c.mem`; state hash stays `0x0EE8340D99DBA6FF` with sink off, null,
  missing ALSA, and across Zig/C AOT/LLVM AOT/Wasm.
- Device sink leg is a named **not-verified** leg on this headless cloud CPU:
  no `/dev/snd`, no `libasound.so.2`; no listening test or real ALSA playback
  was possible. No-device error path and capture proof passed.
- Wasm with AUDIO+AUDIO_FX: OGG playback off 1,085,212 B, on 1,085,947 B
  (+735 B detection only; decoder is native-only). Existing default 14c-2
  Wasm pins unchanged. Playback-off native runner object links no `E_VORBIS_*`
  decoder strings (dead-feature strip).
- Timings 128x96, 60 frames, `audio_ogg_fx.lila`, 5 runs each: sink off median
  2.200 ms (min 2.133, max 4.047, spread 1.914); sink on (`--audio-sink null`)
  median 2.146 ms (min 2.109, max 2.185, spread 0.076). Delta -0.054 ms <
  last spread: no speedup claim.
- Gate `scripts/test_ogg_playback.sh`: PASS=41 FAIL=0, three asserted sabotage
  legs landed before compile/run and were caught: skip bus gain sha
  `9e7fd28a...`, skip FX stage sha `b990c7a4...`, byte-swapped sink capture
  sha `6703aeaa...` != offline `c0879b7f...`. Folded into `test_audio.sh`.
- Fixed root causes during bring-up (no strike reset needed): (1) Zig inferred
  `u9` for `@min(..., 256)` in the sink block count, so `n * 4` panicked with
  integer overflow; typed `n: usize`. (2) The sink capture writer was switched
  to streaming mode after that fix. (3) Wasm build pulled `std.debug.print`
  through `Io.Threaded`; guarded the WAV cap print behind `!isWasm()`. (4) The
  dead-strip check initially matched the shared WAV cap string
  `E_AUDIO_CLIP_CAP`; narrowed it to `E_VORBIS_*` decoder strings.
- Final gate run (one at a time): `cargo test --release` 446 + 195 passed,
  0 failed, 2 ignored; `test_state_gate.sh` 90/90 hashes + 9/9 snapshots;
  `test_fp_rules.sh` PASS; `render_gate.sh --strict` ALL GREEN;
  `test_audio.sh` all green (D1 PASS, audio14 PASS=30, audio_fx PASS=48,
  Vorbis PASS=25, Ogg playback PASS=41, 0 FAIL); `test_ogg_parse.sh` PASS=58
  FAIL=0; Wasm-pin scripts: `test_input_actions.sh` 51/0,
  `test_scene_format.sh` 22/0, `test_editor_gizmo.sh` 19/0,
  `test_editor_shell.sh` 26/0, `test_time_travel.sh` 17/0,
  `test_dev_reload.sh` 20/0, all with engine Wasm `1,081,598 B` /
  `32a23fd8...` unchanged; no 3-strike reset needed.

# Slice 14d-1 — Ogg Opus container and header parse only

- Implemented `runtime/src/opus.zig` on top of the existing `ogg.zig` page
  reader/CRC (no second Ogg reader): OpusHead (version 0..15, channels,
  pre-skip, input rate, output gain, mapping family 0/1/255 with stream and
  mapping bounds), OpusTags (vendor length/string, comment count and lengths),
  and an audio-packet TOC scan (config 0..31, stereo flag, frame-count codes
  0..3, 48 kHz frame sizes 120/240/480/960/1920/2880, summed duration, packet
  length vs frame-count checks, <=120 ms per packet). Granules compare with
  the sum per audio page; the last page may trim at most the last packet's
  duration. Named errors: `E_OPUS_BAD_MAGIC`, `E_OPUS_BAD_VERSION`,
  `E_OPUS_BAD_CHANNELS`, `E_OPUS_BAD_MAPPING`, `E_OPUS_BAD_TAGS`,
  `E_OPUS_TRUNCATED`, `E_OPUS_BAD_PACKET`, `E_OPUS_BAD_GRANULE`; Ogg faults
  keep `E_OGG_*` names (`E_OGG_BAD_CRC` for the CRC fixture).
- Shared parser is exposed to the compiler through `runtime/src/opus_c.zig`,
  built into static `libopus_parse.a` by `compiler/build.rs`; `lilac forge
  opus --info <file>` prints channels, input sample rate, pre-skip, packets,
  total_frames_48k, toc_config, mapping_family, first_granule, last_granule.
  `opus_file "x.opus"` now bakes raw bytes to `__opus_dataN` (cell 0 length,
  packed little-endian words; max 4), validated at build time. No new opcode
  or wire-version change.
- Fixture `tests/audio/opus_music.opus`: 7,295 B sha256
  `34593252d36280a0676335c6fd613f60d5882ee4922a9239b3e316beca799f24`,
  built locally with the existing venv soundfile 0.14.0 / libsndfile 1.2.2
  (OGG subtype OPUS) from CC0 `tests/audio/music.wav` repeated 4x (19,200
  stereo frames, 48 kHz). Facts: version=1 channels=2 pre_skip=312 rate=48000
  gain=0 mapping_family=0 vendor_len=11 comments=0 pages=4 packets=21
  total_frames_48k=19680 toc_config=31 first_granule=12480 last_granule=19512.
  Nine derived error fixtures in `tests/audio/errors/opus_*.opus` cover all
  six named Opus errors, bad packet, bad granule and bad page CRC.
- `OPUS` knob default false in `engine_config.zig` and `engine_profiles.sh`
  (`opus` override); Wasm export `lila_opus_probe` only under comptime OPUS
  inside the existing bridge comptime block. Wasm SIMD off 1,081,598 B /
  `32a23fd8...` (unchanged default pin), on 1,084,722 B /
  `de12293031c6fb086d69ee6edcbe43f28ffa7c4d23d3f8cca7e40a268433d41c`
  (+3,124 B); off has no `lila_opus_probe` export and no `E_OPUS_*` strings.
  State hash stays `0x0EE8340D99DBA6FF` at tick 5 on Zig, C AOT, LLVM AOT,
  Wasm off/on; mixer/FX/c.mem untouched; no timings taken.
- Gate `scripts/test_opus_parse.sh`: PASS=74 FAIL=0 after fixing one test
  harness bug (the bake SRAM check compared SRAM slot numbers directly with
  array cell indices; slots 0..4 now map to cells 0,1,2,4,1824; the baked
  cells were correct). Three asserted sabotage legs landed before compile
  and were caught: skip TOC code-1 even-length check, force pre-skip to 0,
  and skip CRC in `ogg.zig` on `opus_bad_crc.opus` (accepted rc=0).
  Folded into `scripts/test_audio.sh`.
- Not implemented in this slice: Opus PCM decode, mixer playback, listening;
  Wasm OPUS on carries parse/probe only.
- Final gate sweep (one at a time): `cargo test --release` 449 lib + 195 bin
  passed, 0 failed, 2 ignored; `test_state_gate.sh` 90/90 hashes + 9/9
  snapshots; `test_fp_rules.sh` PASS; `render_gate.sh --strict` ALL GREEN;
  `test_audio.sh` all green (D1 PASS, audio14 30/0, audio_fx 48/0, Vorbis
  25/0, Ogg playback 41/0, Opus parse 74/0); standalone `test_ogg_playback.sh`
  41/0; standalone `test_ogg_parse.sh` 58/0; six Wasm-pin scripts:
  `test_input_actions.sh` 51/0, `test_scene_format.sh` 22/0,
  `test_editor_gizmo.sh` 19/0, `test_editor_shell.sh` 26/0,
  `test_time_travel.sh` 17/0, `test_dev_reload.sh` 20/0, all with engine Wasm
  `1,081,598 B` / `32a23fd8...` unchanged. Existing state/render goldens
  unchanged. No 3-strike reset; only one test-harness bug (SRAM slot vs cell
  index) fixed on the first Opus gate run.

# Slice 14d-2a — Opus entropy core (range decoder + CELT tables)

- Implemented `runtime/src/opus_range.zig`: integer-only RFC 6716 / libopus
  compatible range decoder (`init`, `decode`, `decodeBin`, `update`,
  `bitLogp`, `icdf`, `uint`, raw backward `bits`, Laplace and `tellFrac`).
  The `icdf` loop now follows `do { t = s; s = table[++ret]*ext; } while
  (d < s); val = d - s; rng = t - s;` exactly.
- Added checked-in fixed-point CELT tables in
  `runtime/src/opus_celt_tables.zig`: eBands, logN400, eMeans Q4, predictor and
  beta coefficients, eProbModel, band allocation, cache tables, TF/spread/
  bit-interleave tables, window120 Q15, cosine Q15, exp2 Q30, PVQ U table and
  the two small tables `log2FracTable` and `exp2Table8`. No floating point is
  used in the decode path. Tables were converted once offline from libopus
  constants and are fixed data.
- `runtime/src/opus_celt_core_test.zig` reads the real fixture
  `tests/audio/opus_music.opus` (7,295 B, sha256 `34593252...`), extracts its
  first audio packet (packet 2, 469 B, TOC `0xfc`), pins the first 24 payload
  bytes, and checks the range decoder bit for bit against the libopus trace:
  `tell=1`, 12 `bitLogp(1)` results `111111001011`, `icdf(spreadIcdf,5)=2`,
  final `tell=14`; table invariants are also asserted.
- Gate `scripts/test_opus_celt_core.sh` (folded into `scripts/test_audio.sh`):
  **PASS=6 FAIL=0**. Two anti-vacuous legs patch a temp source copy, assert
  the marker is present before compile, and require the sabotaged test to
  fail: (1) `icdf-short` changes `if (d >= s)` to `if (true)` with marker
  `SABOTAGE_ICDF_SHORT_LANDED`; (2) `bitlog-invert` negates `d < s` with
  marker `SABOTAGE_BITLOG_INVERT_LANDED`. Both landed before compile and both
  were caught by a test mismatch.
- Not implemented in this commit: CELT PCM decode (`opus_celt.zig`),
  SILK/hybrid `E_OPUS_UNSUPPORTED_MODE`, reference PCM comparison, and
  `scripts/test_opus_decode.sh`. Mixer wiring, timings and Wasm size remain
  for 14d-2b. No engine source or binary changed; existing golden hashes and
  Wasm pins are unchanged.

# Slice 14d-2b — CELT decode to PCM (fixed-point)

- Implemented `runtime/src/opus_celt.zig`: mapping family 0, mono/stereo,
  CELT configs 16..31 (20 ms config 31 and 10 ms config 30 in the fixture,
  long/short blocks, transient TF, allocation, band energy/shape, PVQ,
  stereo merge, anti-collapse, denormalise, inverse MDCT via checked-in
  `cosMdctQ15`, window/overlap-add, postfilter comb, de-emphasis, pre-skip
  and stop trim, de-interleave). Its `Decoder.decodePacket()` streams one
  packet at a time into the caller's bounded `[]i16` slice; it holds only
  per-channel overlap state and frame scratch, never whole-stream PCM.
  Configs 0..15 return `error.UnsupportedMode`; `errorMessage` formats
  `E_OPUS_UNSUPPORTED_MODE(config=N)` and the decoder keeps `last_config`.
- Fixed-point path only (integer helpers, no float in the decode path).
  `runtime/src/opus_range.zig` `uint()` widened the temporary `nbits` from
  `u5` to `u6` so valid 32-bit `ft` values (`EC_ILOG=32`) do not trap;
  existing range-core tests are unchanged and still pass.
- Bring-up root causes fixed without a reset (all verified against the
  Python fixed-point prototype and then PCM): direct MDCT block layout
  (`mem[o+60+NB-1-p]`, mirror block loop, `-((S+16384)>>15)`); anti-collapse
  threshold shift `-(depth<<7)`; allocation `trim_offset` uses signed `>>6`
  (not unsigned divide); `bitexact_log2tan` uses `FRAC_MUL16` and `ilog`
  (not `ilog2`); `bitexact_cos` returns `1+x2b` not `1+v`.
- New `runtime/src/opus_decode_probe.zig` reads an Ogg Opus file with
  `ogg.Reader` + `opus.parse`, decodes packets into a 131,072-i16 bounded
  store, writes raw s16le PCM and prints `channels/ frames/ samples`.
  Reference PCM was produced by Python soundfile 0.14.0 / libsndfile 1.2.2
  decoding `tests/audio/opus_music.opus` (19,200 stereo frames, 48 kHz,
  21 packets) and checked in as `tests/audio/opus_music_ref.pcm` (sha256
  `31f18388b6297a3f6ae95ac8ce5fefd4c9cb6692e3e2926a906af2382c999bfc`).
- Reference numbers vs soundfile: music 19200 stereo frames, max abs diff
  **5**, RMS diff **1.374583**, correlation **0.999999989449**, first PCM
  `[-107,-107,506,506]` vs ref `[-108,-108,504,504]`. Container difference
  stated plainly: soundfile/libopus already applies the same 312-sample
  pre-skip and 19512 granule end trim to 19200 frames; output gain is 0; no
  pre-skip/gain tuning was added. Residual is fixed-point rounding.
- Additional real fixtures (libopus v1.4 encoder + soundfile decoder, refs
  pinned by sha256): mono CELT 20 ms `tests/audio/opus_mono.opus` / ref
  `opus_mono_ref.pcm` -> 1608 mono frames, max abs **3**, RMS **1.303697**,
  corr **0.999999984583**; low-bitrate transient stereo CELT
  `opus_transient.opus` / ref `opus_transient_ref.pcm` -> 7368 frames, max
  abs **2**, RMS **0.444229**, corr **0.999999899807** (tighter bounds catch
  the anti-collapse sabotage).
- SILK/hybrid fixture set: 16 real libopus-encoded Ogg Opus fixtures
  `tests/audio/errors/opus_silk_c00.opus` .. `opus_silk_c15.opus` covering
  configs 0..15 (SILK NB/MB/WB 10/20/40/60 ms and Hybrid SWB/FB 10/20 ms;
  each pinned by sha256 and checked for its real first-packet TOC config).
  Each returns exactly `error[E_OPUS_UNSUPPORTED_MODE(config=N)]`.
- Gate `scripts/test_opus_decode.sh` (folded into `scripts/test_audio.sh`):
  **PASS=28 FAIL=0**. Uses pure-stdlib `scripts/check_opus_decode.py`.
  Three sabotage legs copy the decoder to a temp dir, assert markers land
  before compile, require the sabotaged probe to run, then require the
  checker to reject its PCM: skip overlap-add tail (`x2=0`, corr 0.9889),
  zero pre-skip trim (corr 0.6293), skip anti-collapse (transient RMS
  0.9036 > 0.8 / max abs 8 > 4). Not implemented here (14d-2c): mixer
  wiring, `__opus_dataN` buses/FX, `--audio-render`/capture, three-runtime
  WAV pins, timings, Wasm size on/off.
- Final gate sweep, one at a time: `cargo test --release` 449 lib + 195 bin
  pass, 0 failed, 2 ignored; `test_state_gate.sh` 90/90 hashes + 9/9
  snapshots; `test_fp_rules.sh` PASS; `render_gate.sh --strict` ALL GREEN
  (tracked `build/render_gate` temp edits restored); `test_audio.sh` rc=0
  (D1, audio14 30/0, audio_fx 48/0, Vorbis 25/0, Ogg playback 41/0, Opus
  parse 74/0, Opus celt core 6/0, Opus decode 28/0); standalone
  `test_ogg_parse.sh` 58/0, `test_ogg_playback.sh` 41/0, `test_opus_parse.sh`
  74/0, `test_opus_celt_core.sh` 6/0; six Wasm-pin scripts
  `test_input_actions` 51/0, `test_scene_format` 22/0, `test_editor_gizmo`
  19/0, `test_editor_shell` 26/0, `test_time_travel` 17/0, `test_dev_reload`
  20/0 with existing Wasm pins unchanged. Existing golden hashes are
  unchanged; state hash stays `0x0EE8340D99DBA6FF` at tick 5. No existing
  gate assertion was loosened; only `opus_range.zig` `uint()` widened a
  temporary `nbits` type from `u5` to `u6` for valid 32-bit `ft`.

# Slice 14d-2c — Opus mixer playback, WAV pins, timings, Wasm size (Slice 14 end)

- Added `runtime/src/opus_rt.zig`: native-only Ogg Opus clip decode into the
  bounded 131,072-i16 `MIX_CLIP_SAMPLES` store, streaming one packet at a
  time with `opus_celt.Decoder`; no whole-stream PCM buffer. `audio.zig`
  detects baked `__opus_dataN` blobs (OggS + `OpusHead`), returns -2 with
  `E_AUDIO_CLIP_CAP` on overflow and -3 with the named `E_OPUS_*` error on
  decode failure. `compiler/src/codegen.rs` includes `__opus_dataN` in the
  `audio_play` mixer route. Wasm keeps only the detection branch and returns
  -3; decode stays native-only like Vorbis.
- New fixtures `tests/audio/audio_opus_plain.lila`, `audio_opus_fx.lila`,
  `audio_opus_cap.lila`, `audio_opus_bad.lila`, and `opus_cap.opus`
  (23,987 B, sha256 `189e71a8...`, 144,000 samples > cap).
- Pinned 128x96 60-frame WAVs (15,360 stereo frames, 61,484 B): plain sha256
  `8c4ab503fbde5d5f6076c4d755b8dafafa3739e1a1ffe41c22ca12cb68127b55`
  (peak 14,447, nonzero 30,652); FX sha256
  `d0644ff0ffe2b0dc5adde8556f45b579d01a8ef668ecaad9c0b03929dd6c9797`
  (peak 25,263, nonzero 30,702). Zig = C AOT = LLVM AOT for both WAVs and
  both capture sinks; capture bytes equal offline `--audio-render` bytes.
- `scripts/test_opus_decode.sh` now **PASS=76 FAIL=0** (`scripts/check_opus_playback_probe.py`
  holds WAV/SRAM probes and wiring patches). Existing three decode sabotage
  legs pass. New asserted wiring legs: skip FX on Opus (`2aed40cf...` != pin)
  and drop last partial block (`7347dafb...` != pin). Cap fixture returns -2
  `E_AUDIO_CLIP_CAP`; SILK config 0 returns -3
  `E_OPUS_UNSUPPORTED_MODE(config=0)`.
- Wasm AUDIO+AUDIO_FX sizes: OPUS off 1,085,212 B, on 1,088,690 B, delta
  +3,478 B. Wasm on exports parse probe only and has no CELT decoder error
  strings/decode export; default Wasm pins unchanged (OPUS off 1,081,598 B
  `32a23fd8...`, parser-only on 1,084,722 B `de122930...`). Dead-feature
  strip checked on native OPUS-off runner object: no `E_OPUS_*` strings, no
  `lila_opus_probe`, no `opus_celt`/`opus_rt` symbols (`strings` + `nm -a`).
- Timings `audio_opus_fx.lila`, 128x96, 60 frames, 7 alternating runs,
  `turbo total` ms: OPUS off median **1.943** (1.912..2.124, spread 0.212,
  samples `[1.932,2.124,1.943,1.916,1.960,1.912,2.016]`); OPUS on median
  **2.063** (2.022..3.441, spread 1.419, samples
  `[2.204,3.441,2.210,2.063,2.025,2.022,2.055]`). Delta +0.120 ms is below
  the on spread; no speedup claim.
- State hash stays `0x0EE8340D99DBA6FF` at tick 5 on Zig, C AOT, LLVM AOT,
  Wasm with OPUS off/on. No sound card here: listening not possible.
- Final 14d-2c gate sweep, one at a time: compiler `cargo test --release`
  449 lib + 195 bin pass (2 ignored); `test_state_gate.sh` 90/90 + 9/9;
  `test_fp_rules.sh` PASS; `render_gate.sh --strict` ALL GREEN (tracked
  `build/render_gate` restored); full `test_audio.sh` rc=0 (D1, audio14
  30/0, audio_fx 48/0, Vorbis 25/0, Ogg playback 41/0, Opus parse 74/0,
  Opus celt core 6/0, Opus decode 76/0); standalone `test_ogg_parse.sh` 58/0,
  `test_ogg_playback.sh` 41/0, `test_opus_parse.sh` 74/0,
  `test_opus_celt_core.sh` 6/0, `test_opus_decode.sh` 76/0; six Wasm-pin
  scripts `test_input_actions` 51/0, `test_scene_format` 22/0,
  `test_editor_gizmo` 19/0, `test_editor_shell` 26/0, `test_time_travel` 17/0,
  `test_dev_reload` 20/0 with default Wasm pins unchanged.


# Slice 15a — Lua 5.4 subset front end, core

- **Front end**: `compiler/src/front/lua_lex.rs` (line/col tokens),
  `front/lua.rs` (recursive-descent parser, `LTy` inference fixpoint, named
  `E_LUA_UNSUPPORTED_*` errors), `front/lua_lower.rs` (direct lowering to
  `lila_ssa::Module` with typed registers, strict f32 values, loop phis,
  keep-alives for the linear live-interval allocator, closures as
  `closure_N` functions with captured args, table handlers over SimArena
  handles). `.lua` enters through `front::load_source`; the synthetic LILA
  source carries metadata and the prebuilt module sits in
  `Source.prebuilt_ssa`. `compile_source` and `lilac ssa` both verify the
  prebuilt module with `lila_ssa::verify` and skip AST lower/optimizer/DFE.
  Removed the temporary `LUA_DUMP_SSA` debug hook.
- **Number type and limits**: Lua `number` = strict IEEE-754 **f32**. No
  64-bit integer subtype. `//` and `%` use floor on f32 (division/modulo by
  zero returns NaN); global stores and phi inputs are canonicalized with
  `CanonF32`. Constant canonical values skip the extra copy, which also makes
  equivalent `.lua`/`.lila` init code lengths and therefore the FNS start
  table/hash match. `nil`, dynamic string building (`tostring`/`tonumber`/
  non-constant `..`), methods, multiple returns, varargs and bitwise ops are
  named unsupported errors. Named unsupported set includes `GOTO`,
  `COROUTINE`, `METATABLE`, `PCALL`, `ERROR`, `REQUIRE`, `IO`, `OS`, `NIL`,
  `VARARG`, `BITWISE`, `BREAK`, `DYNAMIC_STRING`, `METHOD`,
  `MULTI_RETURN`, with line:column (`E_LUA_UNSUPPORTED_GOTO:1:1`,
  `E_LUA_UNSUPPORTED_PCALL:1:6` checked).
- **Opcode/runtime**: `LUA_OP` (`0xFE0E`, form `u8,u8,u8`, tier bridge) added
  to `spec/render_spec.toml`; regenerated registry/gates/host ABI files via
  `cargo build` (no hand edits). `runtime/src/lua_rt.zig` implements table
  store (4096 B SimArena payload, 16 B header, 12 B entries, cap 340,
  compiler-interned string key ids), floor/math helpers and print bridge;
  `runtime/src/vm.zig` dispatches selectors 0..22 behind comptime `LUA`.
  `LUA` knob defaults **false** in `engine_config.zig` and
  `engine_profiles.sh`. `lua_rt` prints are no-ops on `wasm32-freestanding`
  so the Wasm LUA-on build compiles.
- **Fixtures/outputs pinned** in `tests/lua/`:
  `arith_loop` (35,3,-4,3,-3), `closure_capture` (15,50,30),
  `control_flow` (2,15,6), `functions_recursion` (720,55),
  `generic_for` (26,8), `logic_bool` (10 booleans), `math_string`
  (7,8,4,1024,9,3,8,-3,5,AB,cd,bcd,xyxyxy,65,abc), `numeric_for` (30,30,81),
  `table_array_hash` (100,15,4,15), plus `samehash.lua`/`samehash.lila`.
  Every emitted module prints `verified` through `lilac ssa`.
- **Same-hash proof**: `samehash.lua` and `samehash.lila` give
  **`0x60E229ADD1DADA5D`** at 60 ticks on Zig, C AOT and LLVM AOT (same hash
  with `--noauto --no-audio`, and `0x72CD002A4A205695` without those flags).
  Root cause of the earlier mismatch was the FNS table start offset in c.mem
  (Lua init had extra `CanonF32` copies; same `update` instructions). Skipping
  canon for constant canonical values equalized init code lengths, TLVs and
  FNS metadata.
- **Gate `scripts/test_lua_frontend.sh`**: **PASS=47 FAIL=0**; 10 fixtures
  pinned, all modules verified, exact unsupported codes, `E_SSA_VERSION`
  rejection, same-hash on three runtimes, Wasm off/on, dead-strip proof, and
  three sabotage legs asserted before build: floorMod +1 -> arith_loop
  `[45,3,-4,4,-2]`; string-key table get -> 0 -> table_array_hash
  `[100,0,4,15]`; call arg[1] zeroed -> closure_capture `[5,0,0]`.
- **Wasm size/strip**: LUA off **1,081,598 B**, sha256
  `32a23fd8f19301f43baf953bdb5c6f7e8578787360953fd2dea2c15132087dda`
  (default pin unchanged); LUA on **1,087,195 B**, sha256
  `904bffef2cf1fc911a1dcda98e7fb34e80fc9b8a268e7516235a1b56273f5165`
  (+5,597 B). Dead-strip proof: a LUA-off Wasm build succeeds with
  `lua_rt.zig` replaced by `comptime { @compileError(...) }`, and stays
  byte-identical to the pin, so a game with no Lua does not link the Lua
  runtime.
- **Not verified**: no C#/LSP work in this slice (planned after Lua); no
  real browser/Wasm execution of a Lua cart (Wasm leg is size/strip only);
  no dynamic strings/nil/metatables/coroutines/io/os by design; Lua numeric
  narrowing to f32 is a stated limit (first integer > 2^24 loses precision);
  no compiler fuzz corpus for `.lua` yet.
- **For 15b**: the remaining Lua surface would need runtime string objects
  (dynamic `tostring`/`tonumber`/concatenation), `nil` representation,
  error handling/`pcall`, coroutines, metatables/`__index`, `io`/`os`
  policies, and the LSP stdio JSON-RPC server + VS Code plain folder. The
  existing `LUA` opcode selector space (0..22 used) and `lua_rt` table layout
  can be extended; `nil`/strings need a typed value tag or side table.

- **Final Slice 15a gate sweep (one at a time)**: compiler `cargo test
  --release` 449 lib + 195 bin pass (2 ignored); `test_state_gate.sh` 90/90
  hashes + 9/9 snapshots; `test_fp_rules.sh` PASS; `render_gate.sh --strict`
  ALL GREEN; `test_lua_frontend.sh` PASS=47 FAIL=0; full `test_audio.sh`
  rc=0 (D1, audio14 30/0, audio_fx 48/0, Vorbis 25/0, Ogg playback 41/0,
  opus parse 74/0, celt core 6/0, opus decode 76/0); six Wasm-pin scripts
  `test_input_actions` 51/0, `test_scene_format` 22/0, `test_editor_gizmo`
  19/0, `test_editor_shell` 26/0, `test_time_travel` 17/0, `test_dev_reload`
  20/0 with the default Wasm pin unchanged. Existing golden hashes unchanged;
  state hash stays `0x0EE8340D99DBA6FF` at tick 5.

# Slice 15b — Lua value model: nil tag + interned strings

- **Value model**: `nil` is tag 0 with no payload on the tagged value word
  (tags 0 nil, 1 number, 2 boolean, 3 table handle, 4 string pool index,
  5 function). Dynamic values are SSA pairs `(tag: I32, payload: raw f32
  bits)`; static `Num`/`Bool`/`Table` keep the single-register fast path.
  Dynamic globals are encoded as `name: f32` + `name__tag: s16` in the
  synthetic source; dynamic call arguments pass an extra tag. `t[k] = nil`
  removes the entry and recomputes `#t`; missing keys return nil; indexing nil
  reports `E_LUA_RUNTIME_INDEX_NIL: attempt to index a nil value` (non-table
  `E_LUA_RUNTIME_INDEX_NON_TABLE`).
- **Interned strings**: one compile-time pool baked into the cart cold-data
  trailer as `arr u32[N] __lua_strpool = [...]` (array id 0, zero init
  instructions), cells `[count, offsets[0..count], total_bytes, packed LE
  bytes]`. Fixed type names `nil,number,string,table,function,boolean` occupy
  indices 0..5; user strings follow in lowering encounter order. Identity is
  the pool index (equality and ordering compare indices); `#s` byte length;
  `type()` returns interned names; `print` renders nil and strings. Dynamic
  string building returns `E_LUA_UNSUPPORTED_DYNAMIC_STRING` with line:column
  and is documented in `docs/FRONTENDS.md` as a named gap; no side table and
  no allocator.
- **Tables/bridge**: entries are 16 bytes with `key_kind@0, key@4, val@8`
  unchanged and new `val_tag@12`; header 16 bytes, capacity 255. `LUA_OP`
  selectors 23..36 added: set_tag, get_pay, get_tag, print_value, raw, to_num,
  truthy, check_table, type, str_cmp, str_len, val_eq, len, pad. No new
  opcode/wire version change; Lua off Wasm stays byte-identical to 15a.
- **Fixtures**: added `tests/lua/{nil_global,nil_remove,missing_key,
  string_eq_order,string_len,type_all,print_nil_string,string_index_eq,
  dynamic_string,nil_index_error}.lua`; each of the 8 pinned fixtures has a
  matching `.lila` program (same globals, baked `__lua_strpool`, tuned init
  lengths via `lua_pad`/`call lua_pad(N)` and exact constant pool order).
  Pinned outputs verified on the native Lua-on runner; matching `.lila`/`.lua`
  60-tick state hashes match on Zig, C AOT and LLVM AOT for all 9 pairs
  (`samehash 0x60E229ADD1DADA5D`, `nil_global 0x9080ECE9DE78D5A9`,
  `nil_remove 0x0A2B681AE2A3F076`, `missing_key 0xEE14EBC5AF93414A`,
  `string_eq_order 0xEA8D331522013804`, `string_len 0x234AA42195CA871F`,
  `type_all 0x4EBB3B193333BB66`, `print_nil_string 0xBD92ED2014F92483`,
  `string_index_eq 0x5FDA47D50A83B9EB`).
- **Gate `scripts/test_lua_frontend.sh`**: **PASS=167 FAIL=0**. AOT objects
  now generated for all 9 fixture pairs and linked against one prebuilt
  `runner.o` (fast links). Six sabotage legs assert their marker landed before
  build and change a pinned output: floorMod `[45,3,-4,4,-2]`, string-key
  table get `[100,0,4,15]`, call arg `[5,0,0]`, nil-remove stores nil entry
  `[3,nil,30]`, missing-key returns tag-number zero `[0,number,0,number]`,
  string compare first index byte `[true,true,false,false,2]`.
- **Wasm/strip**: LUA off **1,081,598 B / sha256
  `32a23fd8f19301f43baf953bdb5c6f7e8578787360953fd2dea2c15132087dda`** (pin
  unchanged); LUA on (with string-pool runtime) **1,090,722 B / sha256
  `c13d9be7ae4e7bfe85baae246353adbb118d5962131d10445547c8da99bd33b7`**
  (+9,124 B); pool present keeps the same Wasm artifact (pool is cart
  cold-data); pool-bearing `string_index_eq.libyte` **2,759 B / sha256
  `1fccf93dc9c44a4e5df799c811808cf7b5a9d3946e06c38cbbb587c731b65eb1`**.
  Dead-strip: LUA off builds with `lua_rt.zig` (including all new pool code)
  replaced by `@compileError` and matches the pin byte-for-byte.
- **Timing (no speedup claim)**: 128x96 `tests/particles/particles.lila`,
  60 frames, native ReleaseSafe, 9 alternating runs pinned to CPU 0: Lua off
  median **38.212 ms** (36.845..44.640, spread 7.795); Lua on median
  **38.557 ms** (36.573..42.934, spread 6.361); same state hash
  `0xE80D33E6A7BE5120`. Delta is inside overlapping spreads; no speedup claim.
- **Final Slice 15b gate sweep (one at a time)**: `cargo test --release` 449
  lib + 195 bin pass (2 ignored); `test_state_gate.sh` 90/90 hashes + 9/9
  snapshots; `test_fp_rules.sh` PASS; `render_gate.sh --strict` ALL GREEN;
  full `test_audio.sh` rc=0 (D1; audio14 30/0, audio_fx 48/0, Ogg playback
  41/0, opus parse 74/0, celt core 6/0, opus decode 76/0); six Wasm-pin
  scripts run sequentially, `test_dev_reload.sh` alone:
  `test_input_actions` 51/0, `test_scene_format` 22/0, `test_editor_gizmo`
  19/0, `test_editor_shell` 26/0, `test_time_travel` 17/0,
  `test_dev_reload` 20/0, with default Wasm pin unchanged (1,081,598 B /
  `32a23fd8...`). Golden state hash stays `0x0EE8340D99DBA6FF` at tick 5.
- **Not verified/not started**: LSP/VS Code extension/editor scope not started
  (confirmed for later); pcall/errors, metatables/`__index`, coroutines not
  started; `io`/`os` remain named unsupported errors; dynamic strings remain a
  named gap; Wasm is size/strip proof only (no Wasm Lua cart execution).

# Slice 15c — Lua errors and `pcall`

- **Errors**: Slice 15b's value model is unchanged. `error(value)` raises the
  value (interned string tag 4, number tag 1, table handle tag 3, nil tag 0)
  with the call's line/column; `error(v, 1)` and `error(v, 2)` both work and the
  level is recorded only (never used to build a traceback). `assert(cond, msg)`
  raises the message when `cond` is false/nil, and when true returns all its
  arguments. Runtime-built messages (runtime `..`, `tostring`, `tonumber`) still
  return `E_LUA_UNSUPPORTED_DYNAMIC_STRING` with line:column. `debug`/`debug.*`
  and `traceback` stay named unsupported errors
  (`E_LUA_UNSUPPORTED_DEBUG`, `E_LUA_UNSUPPORTED_TRACEBACK`).
- **pcall/xpcall**: `pcall(f, ...)` returns `true, results...` or
  `false, errvalue`; 15b runtime errors (indexing nil/non-table, calling a
  non-function) are catchable and carry the same value model. `xpcall(f,
  handler, ...)` calls a plain Lua handler (no captured upvalues) with the
  error value; a handler that raises itself ends the run with a named error.
  Multiple returns use compiler `Plan.ret_count`/`ret_types` and the runtime
  result buffer (`lua_reset`, `lua_ret_push`, `lua_res_get_pay/tag`); callers
  and pcall read result slots. Error state and result buffer live in static
  vars in `lua_rt.zig` outside hashed `c.mem`, so a caught error clears state
  and halted flag and leaves the rest of the tick's state hash unchanged.
- **Catch/rollback semantics**: **no rollback implemented**. A caught error
  leaves Lua tables and globals in the state they had at the point of the
  error: changes committed before the failed call remain (for example a table
  write before the throw stays). Partial table-write rollback is not done;
  this is stated plainly in STATE.md, WORKLOG.md and docs/FRONTENDS.md.
- **Uncaught errors**: runner prints fixed stderr line
  `E_LUA_RUNTIME_ERROR:<line>:<col>: <value>` where `<value>` is `nil`, a
  number, a string or `table`, then exits 1. Legacy 15b index/call lines
  follow the unified line for those runtime errors.
- **Bridge**: `LUA_OP` selectors 37..47 added (`lua_pcall`, `lua_xpcall`,
  `lua_error_pos`, `lua_reset`, `lua_ret_push`, `lua_res_get_pay`,
  `lua_res_get_tag`, `lua_check_table_long`, `lua_error_long`,
  `lua_call_non_function_pos`, `lua_call_non_function_long`); positioned
  checks/errors encode line/col in `b`/`c`. No new opcode, no wire version
  change, existing 15b hashes unchanged.
- **Fixtures**: 8 new completion `.lua` files (`error_string`,
  `error_number`, `error_table`, `assert_both`, `pcall_multi`,
  `pcall_runtime`, `pcall_nested`, `xpcall_handler`) each with matching `.lila`,
  plus 5 uncaught fixtures (`uncaught_error`, `uncaught_number`,
  `uncaught_table`, `uncaught_nil`, `uncaught_handler`). 60-tick hashes equal on
  Zig, C AOT and LLVM AOT: error_string `0x580B5D5EF465B75B`, error_number
  `0xA86526961C9EE2E7`, error_table `0xDBE32C261237B820`, assert_both
  `0x99E2EB58E108EA11`, pcall_multi `0xA64E1D3E4EE23751`, pcall_runtime
  `0x44585ACDEDAEA73F`, pcall_nested `0xC2E8261456D1FA42`, xpcall_handler
  `0xCBCE6FF6BEE02458`.
- **Gate `scripts/test_lua_frontend.sh`**: **PASS=292 FAIL=0**; 25 completion
  fixtures pinned and SSA verified; 5 uncaught exit/stderr checks pinned
  (`E_LUA_RUNTIME_ERROR:2:3: kaboom`, `:1:1: 42`, `:2:1: table`, `:2:1: nil`,
  `:5:3: handler-raised`); exact debug/traceback/dynamic-error unsupported
  checks; 17 `.lua`/`.lila` pairs hashed on Zig/C AOT/LLVM AOT. Nine sabotage
  legs asserted landed before build and each fails a pinned output: existing
  six plus pcall true after failed call (`error_string` ->
  `[true,string,boom]`), error value drops to nil (`error_string` ->
  `[false,nil,nil]`), uncaught error exits 0 (pinned rc!=0 fails, got rc=0).
  Parallel Zig compiles throttled to 4 at once to avoid OOM kills.
- **Wasm/strip**: LUA off **1,081,598 B**, sha256
  `32a23fd8f19301f43baf953bdb5c6f7e8578787360953fd2dea2c15132087dda` (pin
  unchanged); LUA on **1,094,580 B**, sha256
  `259a43590feccd95fb439b0dbe101dcca87f5d09233f09308c35d19a31b7cb8d`
  (+12,982 B vs off; **+3,858 B vs 15b's 1,090,722 B**). Pool-bearing cart
  `string_index_eq.libyte` still 2,759 B; Wasm unchanged with pool present.
  Dead-strip: LUA off builds with `lua_rt.zig` replaced by `@compileError` and
  matches the pin byte-for-byte.
- **Timing (no speedup claim)**: 128x96 `tests/particles/particles.lila`,
  60 frames, native ReleaseSafe, 9 alternating runs pinned to CPU 0: Lua off
  median **50.044 ms** (37.785..70.952, spread 33.167); Lua on median
  **39.739 ms** (38.477..69.492, spread 31.015); same state hash
  `0xE80D33E6A7BE5120`. Spreads overlap; no speedup claim.
- **Final Slice 15c gate sweep (one at a time)**: `cargo test --release` 449
  lib + 195 bin pass (2 ignored); `test_state_gate.sh` 90/90 hashes + 9/9
  snapshots; `test_fp_rules.sh` PASS; `render_gate.sh --strict` ALL GREEN;
  full `test_audio.sh` rc=0 (D1; audio14 30/0, audio_fx 48/0, Vorbis 25/0,
  Ogg playback 41/0, opus parse 74/0, celt core 6/0, opus decode 76/0); six
  Wasm-pin scripts run sequentially, `test_dev_reload.sh` alone:
  `test_input_actions` 51/0, `test_scene_format` 22/0, `test_editor_gizmo`
  19/0, `test_editor_shell` 26/0, `test_time_travel` 17/0, `test_dev_reload`
  20/0, default Wasm pin unchanged (1,081,598 B / `32a23fd8...`). Golden state
  hash stays `0x0EE8340D99DBA6FF` at tick 5.
- **Not verified/not started**: no LSP/VS Code extension/editor work; no
  metatables/`__index`, coroutines, `io`, `os`; dynamic strings remain a named
  gap; no traceback construction (levels recorded only); no partial table-write
  rollback; Wasm is size/strip proof only (no Wasm Lua cart execution); no
  compiler fuzz corpus for `.lua`.

# Slice 15d — LSP server and VS Code extension (plain folder)

- **LSP server**: added `compiler/src/lsp.rs` and the `lilac lsp --stdio`
  subcommand on the existing binary (`main.rs`, `lib.rs`). JSON-RPC 2.0 over
  stdin/stdout with byte-length `Content-Length` framing and `\r\n\r\n`
  header end. Supported methods: `initialize` (advertises
  `textDocumentSync: 1` Full, `documentSymbolProvider: true`,
  `definitionProvider: true`), `initialized`, `shutdown`, `exit`,
  `textDocument/didOpen`, `textDocument/didChange` (full text),
  `textDocument/didClose`, `textDocument/documentSymbol`,
  `textDocument/definition`.
- **Diagnostics (real front ends)**: `.lua` calls
  `front::lua::compile_lua` (existing `lua_lex.rs`, `lua.rs`,
  `lua_lower.rs` and LILA-SSA verifier); `.lila` calls the existing LILA
  `lexer::Lexer` and `parser::Parser`. No second parser, no duplicated error
  strings. Each `E_LUA_*` / `E_SSA_*` error is one diagnostic; LILA lex/parse
  errors get named codes `E_LILA_LEX` / `E_LILA_PARSE` with original text
  kept in the message. Severity 1, source `lila`, message contains the code,
  LSP 0-based line/column (1:1 fallback when a front-end error has no
  position). `publishDiagnostics` after open and each change; empty list on
  clean parse; unknown extension gets an empty list and does not crash.
- **Symbols / definition**: `documentSymbol` lists top-level functions and
  top-level globals (`function f` / `f =` in Lua main; `fn f` and
  `global { ... }` fields/arrays in Lila) with full range and selection
  range. `definition` matches the identifier under the cursor against those
  same-file declarations and returns the declaration range; returns null if
  not found. Nested Lua functions are not listed; cross-file definition is
  not done.
- **Protocol errors**: `E_LSP_BAD_FRAME`, `E_LSP_BAD_JSON`,
  `E_LSP_BAD_REQUEST`, `E_LSP_UNKNOWN_METHOD` with short plain messages.
  Bad frames/bad JSON answer with an error and keep reading. `exit` returns
  0 after `shutdown`, otherwise 1.
- **VS Code extension**: new plain folder `editors/vscode-lila/` with
  `package.json` (`lila` language id, `.lila`/`.lua` associations, TextMate
  grammar, configuration), `syntaxes/lila.tmLanguage.json`,
  `language-configuration.json` (comments, brackets, auto-close),
  `extension.js` (plain CommonJS, only Node built-ins + `vscode`, spawns
  `lilac lsp --stdio`, frames requests itself, maps
  `publishDiagnostics` to `DiagnosticCollection`, `lila.lilacPath` setting,
  `Lila: Restart Language Server` command), and `README.md`. No npm
  dependencies, bundler, compile step or vendored `vscode-languageclient`.
- **Gate `scripts/test_lsp.sh`**: **PASS=33 FAIL=0**. Python stdlib stdio
  client, 20 assertions against the real binary: initialize capabilities;
  bad frame (`E_LSP_BAD_FRAME`), bad JSON (`E_LSP_BAD_JSON`), unknown method
  (`E_LSP_UNKNOWN_METHOD`), bad request (`E_LSP_BAD_REQUEST`) with server
  staying alive; good `.lua` open -> empty diagnostics; known `E_LUA_LEX` at
  exact line/column; `didChange` fix -> empty; break again -> non-empty;
  exact documentSymbol names/ranges; definition on call and global
  reference; good `.lila` open/symbols/definition; unknown extension empty
  diagnostics; shutdown -> null; exit after shutdown status 0; exit without
  shutdown status 1. Static JSON checks and `node --check extension.js`
  (Node v24.22.1 on PATH). Three sabotage legs, each with marker asserted
  in `compiler/src/lsp.rs` before build and tree restored afterwards:
  diagnostic column off by one (red: column 7 vs expected 6), definition
  forced wrong range line 99 (red: range mismatch), documentSymbol forced
  empty (red: `[]` vs expected names).
- **No runtime/opcode/spec/wire change**: default Wasm pin stays
  byte-identical **1,081,598 B** sha256
  `32a23fd8f19301f43baf953bdb5c6f7e8578787360953fd2dea2c15132087dda`
  (`web/lila.wasm` and `runtime/wasm.wasm` both match); state/golden hashes
  unchanged.
- **Final Slice 15d gate sweep (one at a time)**: `cargo test --release`
  449 lib + 195 bin pass (0 failed, 2 ignored); `test_state_gate.sh` 90/90
  hashes + 9/9 snapshots; `test_fp_rules.sh` PASS; `render_gate.sh --strict`
  ALL GREEN (restored `build/render_gate`); full `test_audio.sh` rc=0 (D1;
  audio14 30/0, audio_fx 48/0, Vorbis 25/0, Ogg playback 41/0, opus parse
  74/0, celt core 6/0, opus decode 76/0); feature gates
  `test_input_actions` 51/0, `test_scene_format` 22/0, `test_editor_gizmo`
  19/0, `test_editor_shell` 26/0, `test_time_travel` 17/0, `test_dev_reload`
  20/0; own `scripts/test_lsp.sh` PASS=33 FAIL=0; default Wasm pin unchanged
  at 1,081,598 B / `32a23fd8...` in `web/lila.wasm` and `runtime/wasm.wasm`;
  golden state hash stays `0x0EE8340D99DBA6FF` at tick 5.
- **Not verified**: headless machine, so the extension itself is **NOT
  VERIFIED** in a real VS Code session; only the server, transcript gate and
  static checks are verified. `.lila` diagnostics do not run the full LILA
  checker/optimizer; completion, hover, formatting, rename, references,
  workspace symbols, nested-function symbols and cross-file definition are
  not done.

# Slice 15e — Lua metatables, `__index` and `__newindex`

- **Builtins**: `setmetatable(t, mt)`, `getmetatable(t)`, `rawget(t, k)`,
  `rawset(t, k, v)` in `front/lua.rs`, `front/lua_lower.rs`, `lila_ssa.rs` and
  `codegen.rs`. Named errors: `E_LUA_MT_BAD_TABLE` (first arg not a table),
  `E_LUA_MT_BAD_VALUE` (mt arg / field value wrong type or unmarked function),
  `E_LUA_MT_NOT_TABLE` (mt-aware index on non-table), `E_LUA_MT_DEPTH`
  (metatable chain over 8, with line and column). Uncaught lines are
  `E_LUA_MT_*:line:col: message` after the unified runtime line.
- **Lookup/write rules**: `__index` table (recursive) or function `f(t,k)`;
  `__newindex` table (recursive) or function `f(t,k,v)`; raw get/set bypass;
  `setmetatable` returns `t`; `getmetatable` returns nil on a plain table;
  `t[k]=nil`, `#t`, `type()`, `print` unchanged. `__call`, `__len`,
  `__tostring`, `__eq`, `__lt`, `__add` and arithmetic metamethods are not
  added and behave as plain misses (documented in `docs/FRONTENDS.md`).
- **Storage**: metatable links use the hashed tail of existing `__ssa_regs`
  cells `16000..16383` (192 slots x 2 cells, `[table_handle+1,
  metatable_handle]`, 0 free). These cells are zero in all existing fixtures;
  no table layout moved. Only `uses_mt` sources (a `setmetatable` in source)
  take the new path; old table get/set code and all 17 pinned 15a/15b/15c
  hashes are unchanged. Cost: 384 cells (1,536 B) reserved at the tail of the
  existing 16,384-cell array when metatables are present.
- **Function metamethods**: marked in `meta_fn_ids`; their SSA/VM ABI expands
  each dynamic value into payload/tag params and returns two cells through
  the result buffer; closure payload carries bit `0x40000000`. Calls use
  `luaProtectedExec`, so pcall catches metatable errors and resets the result
  buffer before each call.
- **Selectors**: `LUA_OP` selectors 48..65 only (regs, keys, setmeta,
  getmeta tag/pay, rawget str/num tag/pay, rawset str/num, mt get str/num
  pay/tag, mt set str/num, mt check table). No new opcode, no wire change.
- **Determinism fix**: `keep_live` iterated HashMap values, giving
  non-repeatable `.lua` cart bytes for loops with multiple live values and
  failing the AOT cart-hash guard. Live registers are now sorted by register
  before `emit_keep`; repeated builds are byte-identical.
- **Fixtures**: 10 new `.lua` + matching `.lila` (`mt_index_table`,
  `mt_index_func`, `mt_chain`, `mt_newindex_table`, `mt_newindex_func`,
  `mt_raw_bypass`, `mt_setmeta_return`, `mt_getmeta_plain`, `mt_nil_remove`,
  `mt_depth_over`) and 4 uncaught probes. 60-tick hashes, equal `.lua`/`.lila`
  and Zig/C AOT/LLVM AOT: `0x122DF3DE5FE78651`, `0xF5DE5013007A851B`,
  `0xAC71FA3A5529A79A`, `0x44A0DD4F96D774E2`, `0xFAF985AC603CCB8A`,
  `0x1AFADBACC617150A`, `0x1857C244919BEF2A`, `0x2BF25A09FF341618`,
  `0xC0CB19B03F9B3F52`, `0xAD221D7FFA29F7C5`.
- **Old hashes before = after** (17, all unchanged): samehash
  `0x60E229ADD1DADA5D`, nil_global `0x9080ECE9DE78D5A9`, nil_remove
  `0x0A2B681AE2A3F076`, missing_key `0xEE14EBC5AF93414A`, string_eq_order
  `0xEA8D331522013804`, string_len `0x234AA42195CA871F`, type_all
  `0x4EBB3B193333BB66`, print_nil_string `0xBD92ED2014F92483`, string_index_eq
  `0x5FDA47D50A83B9EB`, error_string `0x580B5D5EF465B75B`, error_number
  `0xA86526961C9EE2E7`, error_table `0xDBE32C261237B820`, assert_both
  `0x99E2EB58E108EA11`, pcall_multi `0xA64E1D3E4EE23751`, pcall_runtime
  `0x44585ACDEDAEA73F`, pcall_nested `0xC2E8261456D1FA42`, xpcall_handler
  `0xCBCE6FF6BEE02458`.
- **Gate**: `scripts/test_lua_frontend.sh` extended with fixtures, AOT pairs,
  uncaught cases and 3 new sabotage legs, each marker asserted landed before
  build and each gate-red: `__index` never consulted (mt_index_table output
  `[nil,nil,0,nil]`), `__newindex` writes original table (fixture output
  changes), depth cap removed (mt_depth_over output `[1,true,nil]`). Wasm:
  LUA off **1,081,598 B** sha256 `32a23fd8...` (pin unchanged); on **1,101,751
  B** sha256 `324ffe76...` (+20,153 B); dead-strip off build byte-identical to
  pin. Pool cart unchanged.
- **Gate sweep (all green)**: own `scripts/test_lua_frontend.sh` PASS=442
  FAIL=0 (all 12 sabotage legs landed before build and went red; Wasm LUA off
  1,081,598 B / on 1,101,751 B, delta +20,153 B, dead-strip byte-identical);
  `cargo test --release` from `compiler/` 449 + 195 passed, 0 failed, 2
  ignored; `scripts/test_state_gate.sh` 90/90 hashes and 9/9 snapshots;
  `scripts/test_fp_rules.sh` PASS; `scripts/render_gate.sh --strict` ALL
  GREEN; full `scripts/test_audio.sh` rc=0 (D1, audio14 30/0, audio_fx 48/0,
  Vorbis 25/0, Ogg playback 41/0, opus parse 74/0, celt core 6/0, opus
  decode 76/0). Feature gates: `test_input_actions` 51/0,
  `test_scene_format` 22/0, `test_editor_gizmo` 19/0, `test_editor_shell`
  26/0, `test_time_travel` 17/0, `test_dev_reload` 20/0, `test_lsp` 33/0
  (the dev-reload gate flaked once under audio-gate CPU load and passed 20/0
  when rerun alone). `build/render_gate` restored; only intended source,
  docs, script and test files committed.

# Slice 15f — Lua coroutines

- **API**: `coroutine.create`, `resume`, `yield`, `status`, `wrap`,
  `isyieldable`, `close` in `front/lua.rs` / `lua_lower.rs` / `lila_ssa.rs` /
  `codegen.rs` / `runtime/src/lua_rt.zig` / `vm.zig`. Selectors `LUA_OP`
  66..78 only; no new opcode, no wire change. `resume` returns `true, ...` or
  `false, <15c error value>`; `status` returns `suspended`, `running`,
  `normal`, `dead`; `wrap` re-raises a body failure at the call site; `yield`
  passes arguments to the resume caller and returns resumed arguments.
- **Named errors** (line:column, catchable by pcall, exit 1 uncaught):
  `E_LUA_CORO_CAP` (17th live create), `E_LUA_CORO_BAD_HANDLE`,
  `E_LUA_CORO_DEAD`, `E_LUA_CORO_NESTED_YIELD` (yield across pcall),
  `E_LUA_CORO_SELF_RESUME`, `E_LUA_UNSUPPORTED_YIELD_SITE` (yield in an
  expression at compile time; yield outside a coroutine body at run time).
- **Mechanical lowering**: coroutine bodies are normal verified LILA-SSA
  functions with a payload/tag parameter ABI. Yield statements lower to a
  selector carrying line, column and site id. Runtime yield saves the VM frame
  plus the body's fixed SSA register region outside `c.mem` into static arrays
  in `lua_rt.zig`, zeros the hashed region, and saves the next instruction pc
  as the resume point. Resume restores the frame/region at the current frame
  base and enters the interpreter at the saved pc. No AST heuristic, no second
  interpreter, no allocator, no dynamic stack. Frame size is computed at
  compile time from the body's maximum live register count and patched into
  create metadata; 16 live slots; no reuse or coroutine GC.
- **Storage/hash**: coroutine internals are static and outside `c.mem`, and
  are **not in the state hash**. Proof: a knob-on probe runner poisons the
  static coroutine spill/locals at yield; `coro_suspended_state` gives the same
  output and 60-tick hash (`0xC55D6D091C5BBD2D`) as knob-off. Gameplay
  globals/tables stay hashed.
- **Fixtures**: 18 positive `.lua` fixtures + `coro_close.lila` partner and 6
  uncaught probes. 60-tick pins equal Zig = C AOT = LLVM AOT (and `.lua` ==
  `.lila` for `coro_close`): `coro_plain` `0xB1AA708AB06F087E`,
  `coro_yield_values` `0xF6E21959013D2F67`, `coro_multi_yield`
  `0x3A4233883BC7353B`, `coro_loop` `0xFE8B2A910B669DFC`, `coro_nested`
  `0x50F0958DFC6BC528`, `coro_parameters` `0xBA5675A78E8D385F`,
  `coro_wrap_happy` `0x5D4CCE86E0BBCA20`, `coro_wrap_error`
  `0xCC81BA140B600EF6`, `coro_status_all` `0xFE18A2E34146A73A`, `coro_close`
  `0xE7D2186CEDF36F3D`, `coro_dead_error` `0xF851A678999D26B4`,
  `coro_cap_error` `0xD9E3B1A40F1784A2`, `coro_bad_handle`
  `0x1A68F5914F441D91`, `coro_yield_outside` `0xE5283AF96851FB60`,
  `coro_nested_pcall_yield` `0xBD2C32A6F343608F`, `coro_self_resume`
  `0x0DB5BFCCC1BFBF7E`, `coro_isyieldable` `0x6CD0887FD58E84E2`,
  `coro_suspended_state` `0xC55D6D091C5BBD2D`.
- **Compiler follow-up**: `pcall`/`xpcall` function-literal targets now run
  `expr_ty` so captured locals are computed; coroutine bodies returning one
  dynamic/string/nil value use the multi-result buffer so the tag survives.
  All old pinned hashes untouched.
- **Gate**: `scripts/test_lua_frontend.sh` PASS=592 FAIL=0 (53 pinned outputs,
  28 `.lua`/`.lila` pairs, 18 coroutine pins, 15 uncaught checks, compile-time
  yield-expression assertion, knob probe, 15 sabotage legs; new legs asserted
  landed before build and red: resume restart at top `[true,1,true,1,...]`,
  yield nil `[nil,nil,...]`, cap removed `[true,1,suspended]`). Wasm LUA off
  **1,081,598 B** sha256 `32a23fd8f19301f43baf953bdb5c6f7e8578787360953fd2dea2c15132087dda`
  (pin unchanged; dead-strip off build byte-identical), on **1,112,080 B**
  sha256 `56ec821f33008cabeace0c6aae34bb6ba58efb3aeb33b03efd7ccc5cc7207a2e`,
  delta **+30,482 B**.
- **Timings (median of 5 runs with spread, no speedup claimed)**: `lilac build
  coro_loop.lua` median 1.865 ms (samples 1.808, 1.846, 1.865, 2.320, 2.497;
  min 1.808 max 2.497 spread 0.689 ms); runner 60-tick `coro_loop` median
  35.193 ms (samples 35.071, 35.166, 35.193, 35.448, 35.566; min 35.071 max
  35.566 spread 0.495 ms).
- **Gate sweep**: own Lua gate PASS=592 FAIL=0; `cargo test --release` from
  `compiler/` 449 + 195 passed, 2 ignored; `test_state_gate.sh` 90/90 hashes
  + 9/9 snapshots; `test_fp_rules.sh` PASS; `render_gate.sh --strict` ALL
  GREEN; feature gates `test_input_actions` 51/0, `test_scene_format` 22/0,
  `test_editor_gizmo` 19/0, `test_editor_shell` 26/0, `test_time_travel`
  17/0, `test_lsp` 33/0, and `test_dev_reload` run alone 20/0. Full
  `test_audio.sh` rc=0 (D1, audio14 30/0, audio_fx 48/0, Vorbis 25/0, Ogg
  playback 41/0, Opus parse 74/0, Opus celt core 6/0, Opus decode 76/0).
- **Still missing**: no coroutine execution in Wasm; no `pcall`-across-yield
  continuation; no coroutine GC or slot reuse; no `coroutine.running`; yield
  is statement-only and wrapper handles are statically bound locals.

# Slice 15g — C# front end

- **Survey at 4809acc**: `lilac front/build demo/front/Game.cs` PASS (5
  entities, 17 fields, 3 globals, 8 fns, 1022 B). PASS: struct fields/spawn/
  pools/foreach/for/static class/attributes/compound assignment/basic Math and
  law rejections. FAIL: struct methods, flat plain-class instances,
  RingQueue/LilaStack, module/local arrays, switch, `Lila.Rand()`,
  `Math.Sin/Cos` non-ang, Sqrt/Pow/Hypot, `[LilaAnim]`, named malformed syntax
  diagnostics, C#+Lua mixing. Full table and concrete errors in
  `docs/FRONTENDS.md`.
- **Fixes** (`compiler/src/front/host_parse.rs` only for C#; shared IR, LAWS,
  mangle, text round-trip unchanged): struct/class methods lower to helpers,
  flat class fields globals; static queues/stacks/arrays lower to LILA queue/
  stack/arr; switch to if/else; `Lila.Rand()` -> `rand(65536)`; C# Math
  Sin/Cos wrap non-ang, Sqrt/Hypot use `fsqrt(f32(...))`, Pow expands whole
  exponent; `[LilaAnim]`; named `E_CS_SYNTAX`, `E_CS_LUA_MIX`,
  `E_CS_UNSUPPORTED` with file:line:column; no panic on malformed input.
- **Fixtures/gate**: `tests/front_cs/` has 12 accepted `.cs` carts + `Game.cs`
  and `.lila` equivalents, 6 rejections, and C#/TS byte-identical `cs_byte`
  (166 B, sha256 `f621fb7b...`). `scripts/test_front_cs.sh` PASS **48 checks**:
  front/emit/build on 13 carts, 60-tick pins equal Zig/C AOT/LLVM AOT/.lila,
  named rejections with positions, 8 malformed probes no panic, 3 sabotage legs
  landed/red (fixed->f32, Rand->host clock, mangle off). Pins in
  `docs/FRONTENDS.md`. Wasm **0 B delta** (1,081,598 B, sha256 `32a23fd8...`,
  dead-strip proof: compile-time adapter, no host_parse/HostLang/LilaFrontIr in
  `runtime/src`). Timings median of 7 runs, no speedup claim: front 1.749 ms
  (1.405..2.985, spread 1.580), build 1.789 ms (1.528..2.274, spread 0.747),
  native 60 ticks 38.912 ms (36.148..51.102, spread 14.954).
- **Preexisting TS gate repairs** (`compiler/src/front/host_parse.rs`,
  `front/mod.rs`, `main.rs`): untyped TS params default to `number`;
  `law-2/numbers` is not masked by general-TS fallback; browser-JS
  `requestAnimationFrame` carts route to `scripts/js_front.mjs` after both Rust
  adapters fail (KESTREL RUN). Named TS rejections stay loud; `test_front_ts.sh`
  PASS and `test_front_fuzz.sh` ALL GREEN (9 checks).
- **Gate sweep**: cargo test --release (449 lib + 195 bin, 2 ignored);
  test_state_gate.sh 90/90 + 9/9 snapshots; test_fp_rules.sh PASS;
  render_gate.sh --strict ALL GREEN; full test_audio.sh rc=0 (D1, audio14 30/0,
  audio_fx 48/0, Vorbis 25/0, Ogg playback 41/0, Opus parse 74/0, celt 6/0,
  Opus decode 76/0); six Wasm-pin scripts test_input_actions 51/0,
  test_scene_format 22/0, test_editor_gizmo 19/0, test_editor_shell 26/0,
  test_time_travel 17/0, test_dev_reload alone 20/0. Golden hashes unchanged;
  generated tracked files restored.
- **Still missing**: C#+Lua mixing (`E_CS_LUA_MIX`); plain classes are flat
  instances, not reference objects; `List`/`Dictionary` and `new X` inside
  functions rejected; switch labels literal + `break`; strict `i64` rules;
  `Math.Pow` only whole compile-time exponent 0..8; `Atan2`/`Tan`/`Exp`/`Log`
  rejected; dict/sprites/music/sfx authoring outside host subset; checker
  columns best-effort.

# Slice 16 — `lilac export` one-command bundles

- **CLI**: `lilac export <cart> [--target web|linux] -o <dir> [--zip]
  [--title "..."]`; default target `web`; `--zip` writes sibling `<dir>.zip`;
  help/usage updated. Only `web` and `linux`; other names return named
  `E_EXPORT_UNSUPPORTED_TARGET` with the target. Missing cart ->
  `E_EXPORT_NO_CART`; missing template/unknown/malformed/leftover placeholder
  -> `E_EXPORT_TEMPLATE` (file and placeholder named); IO/bad epoch ->
  `E_EXPORT_IO`. No downloads and no new crates.
- **Templates**: `templates/export/web/{index.html,loader.js,manifest.json,
  README.txt}`, `templates/export/linux/{run.sh,manifest.json,README.txt}`;
  own single-pass `{{NAME}}` substitution. Web page is standalone canvas +
  keyboard/pointer/touch, no HUD/demo comments; `loader.js` embeds compiled
  cart base64 and draws the 14-byte vertex stream; bundle has 5 files. Linux
  bundle has `run.sh` (`0755`), `lila-runner` (`0755`), `game.libyte`,
  `manifest.json`, `README.txt`.
- **Manifest/reproducibility**: fixed key order `target, cart_name,
  cart_sha256, engine_version, git_commit, build_id, source_date_epoch`; no
  absolute paths/wall-clock time; `source_date_epoch` default 0. Hand-written
  stored ZIP: sorted names, UTF-8 flag, fixed attrs/method, DOS UTC mtime
  from `SOURCE_DATE_EPOCH` (clamped to 1980-01-01 for 0/early). Two clean
  exports and two `--zip` runs byte-identical; `SOURCE_DATE_EPOCH=1700000000`
  gives zip mtime 2023-11-14 22:13:20.
- **Release path**: `front::load_source` + release `compile_source` (same door
  as `lilac build`, not `--dev`), checked-in release `web/lila.wasm` and
  `runtime/runner`. Web `game.wasm` is the pinned default **1,081,598 B**
  sha256 `32a23fd8f19301f43baf953bdb5c6f7e8578787360953fd2dea2c15132087dda`
  (dead-feature strip/knobs preserved, 0 B delta). Truthful scope recorded in
  `docs/EXPORT.md`: soul cannot enter this path (`docs/DEV_RELOAD.md`), full
  forge packing needs mapping/corpus and adds files outside these bundles, and
  the content-addressed render cache belongs to `lilac render`; no new
  optimizer/cache stage added.
- **Pins/sizes (`demo/micro.lila`, 60 ticks, `--title "Micro Test"`)**: ABI
  state hash `0x4FA28A2197DC3F38` equal on Node-instantiated web bundle Wasm +
  embedded cart, linux exported `run.sh` (rc=0), native runner. Sizes: web
  **1,090,055 B** (index 604, wasm 1,081,598, loader 6,977, manifest 280,
  README 596; web zip 1,090,559 B); linux **13,698,699 B** (run.sh 141,
  runner 13,697,648, game.libyte 138, manifest 282, README 490; linux zip
  13,699,203 B).
- **Gate `scripts/test_export.sh`**: `--checks-only` PASS=34 FAIL=0 (files,
  no `{{`, manifest, dir/zip reproducibility, epoch mtime, Node Wasm hash,
  linux run.sh hash, named errors); full gate ALL GREEN with 3 asserted
  sabotage legs landing then going red: skip `{{TITLE}}` substitution
  (leftover in `index.html`), wall-clock zip mtime (`two --zip exports
  differ`), drop `cart_sha256` (`web manifest: cart_sha256 ...`). `cargo test
  --release`: 451 lib + 195 bin pass, 2 ignored; `test_state_gate.sh` 90/90 +
  9/9; `test_fp_rules.sh` PASS; `render_gate.sh --strict` ALL GREEN;
  `test_front_cs.sh` 48 checks; `test_dev_reload.sh` alone PASS 20 FAIL 0.
- **Still missing / not verified**: no browser playback; no Windows/macOS/
  Android/iOS targets or real OS install; no signing/installer/icon/metadata
  packaging; no soul/forge asset pack in export; ZIP only checked via Python
  `zipfile`.

## Slice 17 (2026-12-23) — real-browser Playwright gate and browser-found page fixes

- Added `scripts/test_browser_pages.sh` + `scripts/browser_pages.mjs` and
  `docs/BROWSER_GATE.md`: Playwright Chromium loads `web/index.html`,
  `web/turbo_rush.html` (frozen frame 150 and live), `web/ui_preview.html`,
  `web/editor_app.html`, `web/editor.html`, an exported `demo/micro.lila` web
  bundle, `demo/turbo_rush/turbo_rush_source.html` and
  `turbo_rush/lila_demo.html` over local HTTP. Any page error, `console.error`
  or HTTP >= 400 fails. Each of the 9 legs has a sabotage twin: a mutated
  served file must be proven to have landed (pattern, server hit, marker) and
  must make the leg fail.
- Result: normal checks PASS 99 FAIL 0 SKIP 0; sabotage 9/9 landed + killed;
  `BROWSER PAGES GATE: PASS`.
- Environment choices (logged as conservative): Playwright 1.49.1 + Chromium
  131 installed in `$HOME/browser`; Chromium shared libraries and fonts
  extracted without root into `$HOME/sysroot`; `$HOME/.lila_browser_env`
  exports `LD_LIBRARY_PATH`/`FONTCONFIG_FILE`. Fontconfig was required to stop
  the renderer crashing on `<select>`; this is an environment fix only.
- Browser-found bugs fixed in page/demo files (no engine change): DOM form
  controls keep their keys and canvas pointerdown refocuses the canvas
  (`web/ui_host.js`); short key taps latch until one poll write
  (`web/ui_host.js`); panel frame scaled to the panel backing
  (`web/editor_host.js`); F1 reference and Escape-close reachable from text
  fields (`web/editor.html`); find-as-you-type keeps focus in the find box
  (`web/editor.html`); tree-step `S` ignored while `editor_save` is pressed
  (`demo/editor_kit.lila`, rebuilt `web/editor_kit.libyte`); `lila_demo.html`
  iframe and lazy wasm paths fixed (were 404).
- Known visual gap logged, not changed: gizmo axes are pickable and the
  selection overlay draws (~220 px) but the default Mosaic fog washes the
  axis colours to blue-grey; changing `present.defaults()` would move golden
  hashes. Documented in `docs/EDITOR_GIZMO.md` / `docs/BROWSER_GATE.md`.
- Gates before commit: `cargo test --release` 451 lib + 195 bin (2 ignored),
  state 90/90 + 9/9, `test_fp_rules.sh` PASS, `render_gate.sh --strict` ALL
  GREEN, `test_ui_controls.sh` 55/0, `test_editor_shell.sh` 26/0,
  `test_editor_gizmo.sh` 19/0, `input_shim_test.mjs` 14/14. No golden hash or
  existing gate assertion changed.
- NOT VERIFIED: sound output (no sound card), hardware GPU/real display
  scaling (SwiftShader), key auto-repeat, IME, screen readers, real mobile
  browsers, gamepad/touch hardware, Google Fonts rendering of the old Turbo
  Rush page (external requests answered locally with empty bodies).

## Slice 18 (2026-12-23) — true RGB gizmo axes (screen-space overlay)

- Problem: the in-scene gizmo (0xFFFF0000/0xFF00FF00/0xFF0000FF) was washed
  by the default Mosaic night-sky depth fog to blue-grey tips (~[109,131,155],
  [108,132,155], [106,127,152]).
- Decision (conservative, no hash movement): add a screen-space overlay in
  `web/editor_host.js` `paintViewport()` after `lila_present_frame`. The
  overlay draws only when `lila_ui_tree_index(0) >= 0`, uses
  `lila_ui_gizmo_origin_x/y/z()` and the documented camera law, and stamps
  3-px axis lines and 5x5 handle squares with a dark ring in pure RGB
  [255,0,0]/[0,255,0]/[0,0,255] into the RGBA copy. Rejected alternatives:
  per-primitive fog switch (none exists in the Mosaic style), colour headroom
  (cannot exceed 1.0 and survive the fog), moving the camera or changing
  `present.defaults()` (would move golden hashes). `web/lila.wasm`, the cart
  and `present.zig` are unchanged.
- Measured in Chromium: X tip (83,16) [255,0,0], X mid (76,16) [255,0,0];
  Y tip (70,3) [0,255,0], Y mid (70,9) [0,255,0]; Z tip (69,21) [0,0,255],
  Z mid (69,18) [0,0,255]. After Escape the pixels return to scene blue-grey
  ([130,141,166] ... [147,150,174]).
- Gate: `scripts/browser_pages.mjs` editor_app now asserts pure near-R/G/B
  tips and mid-lines (main channel >= 200, others <= 60) and pairwise L1
  distance >= 300. The editor_app sabotage now mutates
  `GIZMO_OVERLAY_RGB` in served `web/editor_host.js` to fog-grey
  [109,131,155] and the gate requires that exact new assertion to fail
  (landed 4 hits + marker). No existing assertion changed or weakened.
- Docs updated: `docs/EDITOR_GIZMO.md`, `docs/BROWSER_GATE.md` (no longer a
  known gap), `STATE.md`, `WORKLOG.md`.
- Sweep: cargo test 451 lib + 195 bin (2 ignored); state 90/90 + 9/9; fp
  PASS; render --strict ALL GREEN; test_editor_gizmo 19/0; test_ui_controls
  55/0; test_editor_shell 26/0; test_browser_pages PASS 101 FAIL 0 SKIP 0,
  sabotage 9/9 landed+killed. No golden hash changed. NOT VERIFIED unchanged
  (sound card, hardware GPU, auto-repeat/IME/screen readers/mobile devices,
  gamepad/touch, Google Fonts rendering).

## Slice 19 (2026-12-24) — Turbo Rush compare page + measured parity

- Built `web/turbo_compare.html`: original WebGL game (left, pinned
  `demo/turbo_rush/turbo_rush_source.html` loaded in memory with a test shim:
  seeded `Math.random`, virtual clock/steppable rAF, isolated storage with the
  quiz off, no audio, preserveDrawingBuffer; closure state exposed by an
  appended hook; file on disk unchanged) vs Lila cart (right,
  `web/turbo_rush.html?compare=1`, cart `turbo_rush_s3.libyte`). Shared seed,
  Start/Restart, Play/Pause, Step, Go to frame (stop), live keys sent to both.
  Live readouts: frame, both state hashes, both HUD sets, identical pixel %,
  diff count, max channel delta, mean abs delta, 512x384 heat map. Verdict
  `MATCH (exact)` only for 100% identical pixels + max delta 0 + equal
  compared state values (frame, score, speed, coins); else `DIFF` with exact
  numbers.
- Added `scripts/serve_turbo_compare.sh` (serves `lila_engine/` on 127.0.0.1,
  prints URL, no build step).
- `web/turbo_rush.html`: opt-in `?compare=1` manual step mode
  (`window.__LILA_COMPARE__` reset/step/read, no rAF loop, chrome hidden);
  normal mode, pinned frame-150 hash and every golden hash unchanged.
- Seed decision (conservative): seed N seeds the original's `Math.random` and
  enters Lila via the runner/web seed mix (XOR into first 8 input words). The
  seed-7 mix sets the cart pause bit (bit 4), which left the cart paused with
  explicit input (first pick measured all-zero HUD); the compare harness masks
  bit 4 (Pause is the shared transport) and forces fire/start on frame 0. The
  cart/wasm are unchanged. Frame 0 is the start tick for both; the original
  moves on frame 0, the Lila cart spawns and returns (start-tick difference
  logged, not fixed because the s3 cart hash is pinned).
- Measured parity in Chromium (seed 7, 512x384 = 196,608 px/frame; gate
  recomputes the pixel diff independently): verdict DIFF on every step; exact
  parity NOT achieved. Identical pixels 0.0000% (0 px) on frame 0, 60, 150,
  after Restart, after real ArrowRight (frames 20..60) and frame 61 (Step);
  diff 196,608 px; max channel delta 218; mean abs delta 51.554 / 52.447 /
  52.002 / 51.554 / 53.979 / 53.169. Hashes orig/Lila: f0
  `8ECCB1855B79D83B`/`8E8B0E2426FE4793`, f60 `C257EB89941181BA`/
  `E5EE21800F67999D`, f150 `FD54B951A7E9282D`/`0833112A03C59407`, ArrowRight
  f60 `47EA97351029C70A`/`2F0A777949C496A9`, Step61
  `1DB6943395C98DBB`/`E683EAA9280B3618`. HUD f60 original score 11 / speed 81
  km/h / hearts 3 / coins 0 vs Lila score 57 / speed 82 / dist 20 / combo x2 /
  coins 3; f150 original 32 / 88 / 3 / 0 vs Lila 78 / 87 / 56 / x2 / 3.
  Restart reproduces both frame-0 hashes and pixels; real ArrowRight changes
  both hashes and moves the original car.
- What is left: exact state and pixel parity. The right side is the pinned S3
  cart (scoring, coin spawns, start tick and renderer pinned by
  `test_turbo_rush_mosaic_s3.sh` `0x0B6BC0DFAF30037E` + PPM/WAV pins and the
  state gate); changing it would move golden hashes. Pixel differences are
  WebGL vs Mosaic/Canvas2D rendering, and the Lila HUD is in-canvas while the
  original HUD is DOM. The measurable speed output is close (81 vs 82 km/h at
  frame 60, 88 vs 87 at frame 150); score, coins and HUD fields differ.
- Gate: `scripts/browser_pages.mjs` new leg `turbo_compare` (28 checks) with
  a fake-MATCH sabotage (`const ok = true; /* SABOTAGE: fake MATCH */` in
  served `web/turbo_compare.html`, `expectFail` on `verdict is DIFF and
  matches the measured numbers`). Full browser gate PASS 129 FAIL 0 SKIP 0,
  sabotage 10/10 landed+killed. Docs: `docs/TURBO_COMPARE.md`,
  `docs/BROWSER_GATE.md`, `STATE.md`, `README.md`.
- NOT VERIFIED: hardware GPU/display scaling (SwiftShader, DPR 1), sound
  (audio off in the harness), real mobile/touch input, key auto-repeat.

## Slice 20 (2026-12-24, Part 2 Slice A) — real transpiled cart + general browser-JS host

- **Goal**: commit the REAL transpiled Turbo Rush cart (from the unmodified
  HTML, via js_front -> LILA-SSA verify -> lilac build) with provenance, plus
  a general browser host that runs DOM_OP/js_front carts in Chromium.
- **Provenance**: `scripts/build_transpiled_turbo.sh` (source pin 175,236 B
  sha256 b331a246..., `js_front.mjs --seed-name "Gate Driver"`, `lilac ssa
  --verify` 225 fns / 4,693 blocks / 219,619 insts, `lilac build`). Output:
  `turbo_rush/turbo_rush_html.lila` 1,237,566 B (sha256 56446b53...),
  `turbo_rush/turbo_rush_html.libyte` 489,539 B (sha256 3546ad5e...).
  `--check` rebuild byte-identical (two runs).
- **Constraint solved**: the default `web/lila.wasm` profile is 2 MB / 128 fns
  / 8192 instrs and is pinned by the gates (1,081,610 B, sha256 2d684f2f...);
  the cart has 225 fns and 334,369 instr code. Chosen approach: a NEW general
  wasm entry `runtime/src/wasm_domjs.zig` (comptime-imports the standard
  `wasm.zig` ABI; adds only four getters over the browser-JS runtime frame:
  `lila_js_frame_ptr/w/h/active`) built with the larger general profile
  (mem_mb=8 max_fns=512 max_instr=400000 max_pool=65535) into
  `web/lila_domjs.wasm` by `scripts/build_web_js_wasm.sh` (engine_config
  restored on exit; rebuild byte-identical 1,082,263 B, sha256 2781a32d...).
  No existing runtime source changed; default wasm untouched.
- **General host**: `web/js_cart.html` (no game names/glue). `?cart=`, `?wasm=`
  (default lila_domjs.wasm), input word bits = DOM runtime key bits (0
  ArrowLeft, 1 ArrowRight, 2 ArrowUp, 3 ArrowDown, 4 Space, 5 w, 6 a, 7 b,
  8 Enter, 9 Escape), 512x384 canvas from the JS frame, RGB->RGBA putImageData,
  live 60 Hz rAF + real keys, `?compare=1` manual step API `__JS_COMPARE__`
  (reset/step/read), `?frames=N`.
- **Measured in Chromium (headless, SwiftShader, DPR 1)**: boot ok, jsActive=1,
  512x384, no errors. f0 hash 2BB15F1FDFCE3AC9 (menu; 196,608 non-black px,
  6,517 colours); Enter@f1 -> f10 hash 7E8027A99DE041DF (race; sky 37,629, road
  53,797, red car 830, HUD yellow 2,316, 2,364 colours); ArrowRight frames
  4..10 -> f10 hash B8057B976E7571EB; reset+replay = 7E8027A99DE041DF; live
  rAF loop advances and real Enter+ArrowRight change the hash. A browser-JS
  frame is ~0.36 s in software wasm here (so the leg measures f0 -> f10).
- **Gate**: new `transpiled_cart` leg (10 checks) in `scripts/browser_pages.mjs`
  incl. pinned cart/.lila/wasm hashes; sabotage = empty frame copy in served
  `web/js_cart.html` (landed 2x + marker, killed leg on the frame-0 menu scene
  assertion). No existing assertion changed.
- **Sweep**: cargo test --release 451 lib + 195 bin (2 ignored); state gate
  90/90 + 9/9; test_fp_rules PASS; render_gate --strict ALL GREEN; browser
  gate PASS 139 FAIL 0 SKIP 0, sabotage 11/11 landed+killed.
- **Still left**: compare page right side still S3; next slice points it at
  the transpiled cart (default) with the same seed/input; then measure and
  close state/render gaps. NOT VERIFIED: hardware GPU/DPR scaling, sound
  (host has no audio), touch/mobile, key auto-repeat, IME.

## Slice 21 (2026-12-24, Part 2 Slice B) — transpiled cart on the compare page, shared input/seed map, measured parity

- **Goal**: put the REAL transpiled cart on the compare page's right side by
  default, map the same logical input/seed to both sides through one shared
  table, measure real-browser parity, fix mechanical gaps, keep S3 reachable.
- **Compare page** (`web/turbo_compare.html`): default right iframe =
  `js_cart.html?compare=1&cart=../turbo_rush/turbo_rush_html.libyte` (Slice A
  host + `web/lila_domjs.wasm`); `?right=s3` keeps `turbo_rush.html?compare=1`
  / `turbo_rush_s3.libyte` reachable (pins untouched, manual step mode still
  works). Same page, no fork. Readouts: transpiled HUD from its DOM via
  general `domText`/`domClassCount`; S3 via SRAM HUD as before. Verdict now
  compares frame, score, speed, coins and hearts (when reported) and still
  requires 100% pixels + max delta 0 for `MATCH (exact)`.
- **Shared map** `web/turbo_compare_map.json`: logical actions start/restart
  (orig Enter, transpiled bit 8, S3 bit 3), left (ArrowLeft, 0, 0), right
  (ArrowRight, 1, 1), space (orig " ", 4, 2), pause (p, 9, 4), step
  (transport); browser key codes -> action; RNG constants. Page fetches it;
  the Playwright legs read the same file; no per-side bits in page/gate.
- **Seed parity (mechanical)**: both sides run the same xorshift32 RNG
  (`dom_js.zig`). Transpiled runtime seeds `0x9E3779B9 ^ frame0InputWord` at
  tick 1 (init state `0x1234567`). The page puts seed N's runner mix
  (`N * 0x9E3779B97F4A7C15`, masked `0xFFFFFC00`) into free input bits 10..31
  of the frame-0 word; the original shim (same xorshift32, init `0x1234567`)
  gets `__ORIG_RESET_RNG__(word0)` before `startGame()`. Seed 7 -> word0
  `0x7B096500`, RNG `0xE53E1CB9`; original hashes reproduce Slice 19 values.
  S3 keeps mulberry32 + XOR-mix. No seed mismatch remains.
- **Mechanical fixes**: `dom_js.zig` `domTextById` + `domClassCount` (tree walk
  from id roots; fixes dynamic `#hearts` count 0 -> 3); `wasm_domjs.zig`
  exports `lila_js_dom_text` / `lila_js_dom_class_count`; `js_cart.html`
  exposes `domText`/`domClassCount`; rebuilt `web/lila_domjs.wasm`
  1,083,262 B sha256 `ca752771...` (default `web/lila.wasm` rebuild still
  `2d684f2f...`). Cart rebuilt with `--seed-name "COMPARE"` (matches the
  harness name input): `turbo_rush_html.libyte` 489,520 B sha256
  `84179751...`, `.lila` 1,237,535 B sha256 `970bc90f...`; source HTML
  unchanged (175,236 B `b331a246...`). `goTo(n)` intermediate ticks skip
  pixel diff/render; transpiled frame ~0.27-0.30 s here.
- **Measured parity (headless Chromium, seed 7, 512x384)**: HUD values and
  frame numbers EQUAL on both sides at frame 0 (0/34/3/0), 60 (11/81/3/0),
  150 (32/88/3/0), Restart frame 0, frame 60 + real ArrowRight from 20
  (11/81/3/0), frame 61 after Step (11/81/3/0). Pixels still DIFF: identical
  21.2357% / 21.2794% / 21.2748% / 21.2357% / 21.2250% / 21.2102%; diff
  154,857 / 154,771 / 154,780 / 154,857 / 154,878 / 154,907 px; max delta 229;
  mean abs delta 19.212 / 19.531 / 19.703 / 19.212 / 19.055 / 18.995.
  Original hashes `8ECCB1855B79D83B`, `C257EB89941181BA`, `FD54B951A7E9282D`,
  `8ECCB1855B79D83B`, `47EA97351029C70A`, `1DB6943395C98DBB`; transpiled
  hashes `386B3CFEED2F32F7`, `B43BB41C2DB979B9`, `B1071EA06661572B`,
  `386B3CFEED2F32F7`, `47F3C38F8870EB97`, `8D59CD98139B34AC`. Restart
  reproduces frame-0 hashes + pixels; real ArrowRight reaches both (orig px
  5.3). `?right=s3` frame 0: 0.0000% identical, orig hash `8ECCB1855B79D83B`,
  S3 hash `8E8B0E2426FE4793`.
- **Why pixels still differ**: original WebGL shaders (SwiftShader/ANGLE) vs
  the browser-JS runtime's software raster path (anti-aliasing, gradients/
  bloom/shadows, blending, rounding); original HUD is DOM outside the canvas,
  transpiled runtime draws its DOM HUD inside the 512x384 canvas; glyph
  rasterization differs. State hashes are different state spaces by
  definition. Exact pixel parity NOT reached; no golden hash moved; no
  existing gate assertion edited/weakened.
- **Gates**: `turbo_compare` updated (default transpiled; PASS 30 FAIL 0;
  sabotage fake MATCH landed 2x + killed). New `transpiled_compare` (shared
  map pins, frame 0/12 HUD equality, DIFF numbers, real ArrowRight through map
  key, transpiled canvas change, Step 12->13; PASS 8 FAIL 0; sabotage changes
  map right transpiled bit 1 -> 14, landed 1x + killed the mapped-ArrowRight
  canvas assertion).
- **Sweep before commit**: cargo test --release 451 lib + 195 bin pass (2 ignored); state gate
  90/90 hashes + 9/9 snapshots; fp PASS; render ALL GREEN; browser full PASS 149 FAIL 0 SKIP 0, sabotage 12/12 landed+killed.
- **Still left**: exact pixel parity (renderer/shader path parity; HUD out of
  canvas) is future work. NOT VERIFIED: hardware GPU/DPR scaling, sound,
  touch/mobile, key auto-repeat, IME.

## Slice 22 (2026-12-24, Part 2 Slice C) — per-frame WebGL call-stream proof (CALLS-MATCH/DIFF)

- **Goal**: prove per frame whether the original game and the transpiled cart
  issue the same WebGL calls (before any renderer work), with honest
  `CALLS-MATCH`/`CALLS-DIFF`, fixed mechanical divergences, and records
  complete enough for Slice D (real GL context on the transpiled side).
- **Original-side tracer (page-level only, HTML untouched)**:
  `web/turbo_compare.html` `origShim` wraps
  `HTMLCanvasElement.prototype.getContext` and returns a Proxy around the real
  WebGL context in transpiled mode. One canonical JSON line per method call:
  method name; handles as creation-order serials; uniform/attrib locations as
  `u:<name>`/`a:<name>`; f32 scalars as 8-hex bit patterns; matrices/uniform
  arrays as lowercase hex of little-endian f32 bytes; buffer data as length +
  FNV-1a-32; shader source as UTF-8 length + FNV-1a-32 + full text on first
  sight (seen-hash set); `drawElements`/`drawArrays` with mode/count/offset
  (and type/first); unknown methods recorded explicitly (`unknown:true`).
  Frame digest = FNV-1a-32 over the record lines (+ `\n`). Exposes
  `window.__GLTRACE__` (`count`, `digest`, `text`, `records`, `nextFrame`).
- **Transpiled-side tracer (runtime, `DOMJS_TRACE` off by default)**:
  `engine_profiles.sh` knob `domjs_trace` + `engine_config.zig`
  `DOMJS_TRACE`; trace hooks in `runtime/src/dom_gl.zig` called from
  `dom_js.biGL`; records in OutArena `.gltrace` (comptime-only section when
  the knob is on; `out_arena.resetUsed` added), outside `c.mem` and the state
  hash. `wasm_domjs.zig` getters `lila_js_gltrace_enabled/frame_reset/count/
  digest/ptr/len`; `web/js_cart.html` `glTrace()` / `glTraceNext()` and
  `readState()` fields. `scripts/build_web_js_wasm.sh --trace` builds
  `web/lila_domjs_trace.wasm` (1,098,310 B sha256 `96b104f0...`); knob-off
  `web/lila_domjs.wasm` 1,083,917 B sha256 `9ae3d23d...` (no trace code;
  default `web/lila.wasm` unchanged `2d684f2f...`). Compare page right side
  loads the trace wasm; metrics gain `calls`, `callStream(side)` dumps the
  whole frame JSON; new "GL CALL STREAM" panel.
- **Diff / gate**: new `transpiled_calls` leg uses frames 0/60/150 with the
  shared map seed/input; pins trace wasm; independently recomputes FNV
  digests, identical prefix and first divergence from the dumped streams;
  asserts counts and method sequence equal, only float payload records differ,
  record shape complete, HUD equal, pinned table. Measured:
  frame 0: 947/947 calls, 75 identical records, first diff #75 both
  `bufferData` (bytes 1680 fnv `9b00bc75` vs `bd5cb24d`), digests
  `a88828e3`/`6087dd67`, `CALLS-DIFF`; frame 60: 760/760, 2 identical,
  #2 both `uniformMatrix4fv` `u:uProj`, `fa88536d`/`e65d1433`, `CALLS-DIFF`;
  frame 150: 749/749, 2 identical, #2 both `uniformMatrix4fv` `u:uProj`,
  `84240701`/`d4a1e4a0`, `CALLS-DIFF`. Structural diffs 0; payload diffs
  199/204/214 (`uniformMatrix4fv` 175/198/208, `uniform3fv` 6, `bufferData`
  18 on frame 0 only; index buffers equal).
- **Mechanical fixes**:
  1. `dom_gl.getUniformLocation` now validates the uniform against the
     linked program's shader uniform hashes (base name for arrays) and returns
     -1 when absent, like real WebGL. Proven by frame-0 records #36/#38/#39/#48
     (original `ret:null` for `uPlayerPos`, `uTShad[0]`, `uPShad` on program 1
     and `uLight` on program 2; transpiled previously returned locations).
     After the fix all four match. Transpiled state hashes moved (loc numbers
     live in game state): frames 0/60/150 `213F8BFBC26B3D21` /
     `16B3BF7FC3BE2843` / `A4610793CF9CFABE`; standalone cart pins
     `BF6D1926E685904B` / `9BAAEE87D5BAD65B` / `DECCF8FE70EC5D87`. HUD and
     all pixel numbers unchanged (identical 21.2357%/21.2794%/21.2748%, diff
     154,857/154,771/154,780 px, max 229, mean abs 19.212/19.531/19.703).
  2. Original tracer now hashes shader source / info logs and frame digests as
     UTF-8 bytes (`TextEncoder`), not UTF-16 code units (em dash in the VS made
     record #2 read len 667/fnv `96ebdd7a` vs len 669/fnv `d5fd9ccc` for
     identical text). Record #2 now matches.
- **Remaining (honest)**: float value precision. Original computes in JS
  doubles then WebGL rounds to f32; the transpiled runtime computes in f32
  (`ffast` sin/cos, f32 matrices). Matrices mostly 1–5 ULP (44 near-zero
  cancellation fields per frame), `uColor` 1 ULP, 18/21 float vertex buffers
  differ in bits. Full `CALLS-MATCH` needs f64 arithmetic in the browser-JS
  runtime (numeric-model change), not a call-level fix; no diff papered over.
- **Sabotage twin**: served `web/js_cart.html` corrupts one transpiled record
  value (`"kind":35633` -> `"kind":35632`); landed 1x + marker and killed the
  leg on `transpiled calls frame 0: first divergence is the measured #75
  (both) bufferData` (first divergence moves to #0 both `createShader`).
  Base stream is already `CALLS-DIFF` on float values, so the sabotage shifts
  the first divergence to the expected injected index #0 (recorded honestly).
- **Docs**: `docs/TURBO_COMPARE.md` Part 2 Slice C (table, fixed, remaining),
  `docs/SLICE6_JS_ABI.md` (DOMJS_TRACE knob, getters, record shape, digest),
  `docs/BROWSER_GATE.md` (`transpiled_calls` leg + updated pins), `STATE.md`,
  `WORKLOG.md`.
- **Sweep before commit**: `cargo test --release` pass; `test_state_gate.sh`
  90/90 hashes + 9/9 snapshots; `test_fp_rules.sh` PASS; `render_gate.sh
  --strict` ALL GREEN; `test_browser_pages.sh` PASS 178 FAIL 0 SKIP 0,
  sabotage 13/13 landed+killed. Original HTML unchanged (175,236 B sha256
  `b331a246c15f4bc316c4de04b0b63d3eb7fca8d5605aa6e6761b804be659b396`).

## Slice 23 (2026-12-25, Part 2 Slice D) — real WebGL context, canvas pixel parity, two-part call verdict

- **Decisions (Sanad, logged, not re-asked)**: keep the f32 runtime numeric model;
  Slice C fixes and pin updates stand; route the cart's WebGL to a real context behind
  the same call boundary; do not commit `web/lila_domjs_trace.wasm` (build on demand,
  gitignore; committed default `web/lila_domjs.wasm` stays byte-identical); change the
  `transpiled_calls` verdict to STRUCT-MATCH + float budget with structural and float
  sabotages.
- **Real-context boundary**: `DOMJS_GLREAL` knob (`scripts/engine_profiles.sh`
  `domjs_glreal`, `runtime/src/engine_config.zig`), `--glreal` flag in
  `scripts/build_web_js_wasm.sh` -> on-demand `web/lila_domjs_glreal.wasm` (imports
  `env.lila_gl_bridge`, export `lila_js_glreal_set`). `dom_js.biGL` keeps the software
  raster as default; in real mode it forwards 33 ops through one bridge import to
  `web/js_cart.html`, which creates `canvas.getContext('webgl2') || getContext('webgl')`
  with the original attributes (alpha, antialias, preserveDrawingBuffer true,
  high-performance) and issues every call there. Strings/bytes cross by reading wasm
  memory at call time; shader source is the cart's GLSL text; compile/link status,
  info logs, attrib locations and uniform-location null/non-null come from the real
  driver; uniform locations get one bridge handle per (program, name) (the software
  table shares a slot per name across programs, which makes WebGL ignore uniforms of
  other programs); buffer handles/serials come from the software path. `?gl=real`
  skips the 2D frame copy, so the canvas holds pure GL output (in-canvas DOM overlay
  off). `?gl=soft` and existing pins stay byte-identical. `web/turbo_compare.html`
  gains `?gl=real` (right side `js_cart.html?gl=real...&wasm=lila_domjs_glreal.wasm`).
  Gate builds trace + real wasm on demand in `test_browser_pages.sh`; both artifacts
  gitignored.
- **Canvas pixel parity (seed 7, frames 0/60/150, canvas-only, overlay off)**: frame 0
  and frame 60 = 100.0000% identical (196,608 px, diff 0, max delta 0, mean abs 0);
  frame 150 = 99.9985% identical (196,605 px, 3 diff, max delta 25, mean abs 0.0002).
  Pinned floors 100 / 100 / 99.9984%. The 3 pixels are at (254,159), (255,159), (256,160)
  (horizon centre). Root cause of the 3 pixels: accepted f32 drift in
  `uModel` matrices amplified by a long translation lever (rotation differs ~0.0026 rad,
  translation ~0.15 units for one waving model). HUD numbers equal on all frames. The
  software state hash pins did not move (`213F8BFB...` / `16B3BF7F...` / `A4610793...`);
  real-mode JS state hashes are `602558EB...` / `6EE111D9...` / `06150E47...` because the
  real uniform-location handles live in the cart JS heap (rendering-only change).
- **Two-part verdict**: `transpiled_calls` now asserts (a) STRUCT-MATCH (counts, call
  order, method at each index, non-float args, shader source bytes, draw granularity, no
  unknown methods): passes on all frames; (b) float budget at field magnitude scale: all
  non-`uModel` fields <= 8 ULP (measured max 1.000 / 1.000 / 5.000 ULP, over-1 0/0/2) and
  `uModel` matrices <= pinned measured bounds 1 / 35 / 4900 ULP (measured 1.000 /
  34.063 / 4895.545 ULP, over-1 0/95/225); raw element ULP is reported too (large where
  an element is near zero or lever-amplified). `bufferData` float payload is fnv-only, 18
  payload diffs frame 0 / 0 / 0. A strict 8 ULP bound on ALL fields fails on frames 60
  and 150 because of `uModel`; reported, not hidden (needs Sanad decision: f64 model or
  keep `uModel` as tracked class).
- **Sabotages**: structural = served `js_cart.html` drops the last `drawElements` record
  from transpiled trace text (landed 1x, failed STRUCT-MATCH); float = served
  `js_cart.html` adds 1e-3 to the first `uniformMatrix4fv` element in transpiled trace
  text (landed 1x, failed float budget); pixels = served `js_cart.html` bridge defers the
  last draw of each frame and drops it at the next clear (landed 1x, frame 0 identical
  94.2413%, failed frame 0 floor assertion; all 3 floor assertions fail). Sabotage loop
  now supports extra jobs per leg (14 legs, 15 jobs).
- **Docs**: `docs/TURBO_COMPARE.md`, `docs/SLICE6_JS_ABI.md`, `docs/BROWSER_GATE.md`,
  `STATE.md`, `WORKLOG.md`. Original HTML and `web/lila.wasm` unchanged.
- **Sweep before commit**: `cargo test --release` pass; `test_state_gate.sh` 90/90
  hashes + 9/9 snapshots; `test_fp_rules.sh` PASS; `render_gate.sh --strict` ALL GREEN;
  full `test_browser_pages.sh` PASS 182 FAIL 0 SKIP 0, sabotage 15/15 landed+killed.

## Slice E1 final (2026-12-25) — strict 8 ULP incl uModel, real pixels 100%

- Mechanical promotion in `scripts/js_front.mjs`: backward demand from all WebGL
  float sinks through pure arithmetic/sqrt/select/min/max/fabs to source
  bindings and object fields; no name heuristics. Promoted bindings `arr f64
  __qg`, fields `arr f64 __qf<idx>` + u16 sidecar, `qt_*` f64 temporaries, f32
  cast at every sink. 207 `__qg` slots across top-level and 37 functions
  (e.g. `update` locals dt/target/rel/homeX/blocked/bored/nl/zMid/...,
  `render` locals, `mul/trans/ts/scale/rotX/rotZ/persp/lookAt` temporaries,
  top-level `wheelSpin`, `speed`, `px`, `playerY`, `driveT`, `time`, ...);
  41 promoted object fields (`x z y vy t speed ...`).
- Measured without F64_SIN/COS: frame60 7.46875 ULP pass, frame150 `uModel`
  32.75 ULP fail -> added `F64_SIN`/`F64_COS` to `spec/render_spec.toml`,
  shared `ffast.f64_sin/cos`, bridge exports and C/LLVM AOT arms; all tiers
  bit-exact. Frame150 traffic differed by one lane-change frame from an f32
  clock quantization (4e-8 s); fixed by `dom_js.frameBegin` double-clock
  accumulation split into 3 f32 cells and rAF f64 reconstruction.
- Resulting strict `transpiled_calls` (all float fields <=8 ULP incl `uModel`):
  frame0 max 1.000 (`uColor`), uModel 0.286/over1 0, total over1 0; frame60
  max 2.000 (`uModel`), uModel 2/over1 1, total over1 1; frame150 max 8.000
  (`uModel`), uModel 8/over1 1, uView 5/over1 2, total over1 3; all other
  fields 0. `transpiled_pixels_real` `?gl=real` (`lilaGlReal:true`) 100.0000%
  at 0/60/150 (diff 0, max delta 0, mean 0), floors 100/100/100%.
- Sabotages asserted landed before judged: drop last draw FAILS STRUCT-MATCH;
  +1e-3 first matrix element FAILS float budget; `f32chain` (`wheelSpin` forced
  back to f32 via temp cart build) FAILS budget with frame60 uModel 99.8125
  ULP; pixel draw-drop FAILS floor at 94.2413% frame0 (all 3 floors).
- Pins moved only for transpiled cart: `.libyte` 84179751/489,520 ->
  f1604f73/543,529; `.lila` 970bc90f/1,237,535 -> 6958c975/1,369,783;
  `web/lila_domjs.wasm` 9ae3d23d/1,083,917 -> f9e4739f/1,087,062; state
  BF6D1926E685904B -> CB5E158A1F381F8F (frame0), 9BAAEE87D5BAD65B ->
  82C5BD405D755F97 (frame10), DECCF8FE70EC5D87 -> CE76FCBCB39B656D (Arrow).
  Original HTML b331a246... and web/lila.wasm 2d684f2f... unchanged; goldens
  unchanged. Docs: STATE.md, WORKLOG.md, docs/TURBO_COMPARE.md,
  docs/SLICE6_JS_ABI.md, docs/BROWSER_GATE.md.

## Slice E1 follow-up: full-f64 promotion blocked by baseline-f32 Slice 1 expectations (not committed)
- Current uncommitted workspace: all game functions promoted to f64 accumulator
  chains with clock accumulator bridge. `transpiled_calls` passes strict <=8 ULP
  including `uModel` (frame0 max 1; frame60 max 2; frame150 max 8; total over-1
  components 3, uView 5/2). Real WebGL `transpiled_pixels_real` PASS 10/0:
  frames 0/60/150 each 100.0000% (196608 px identical, diff 0), lilaGlReal true.
- ROOT CAUSE blocker: `test_turbo_rush_full.sh` Slice 1 gameplay/quiz expects the
  baseline f32 RNG/control trajectory. Full f64 physics diverges from baseline
  f32 at tick 191 (baseline collision consumes 1 extra rnd call in the 2-call
  collision branch); the RNG stream shifts, default Q1 becomes `2 + 5 = ?`
  (score 147/169) instead of `6 + 5 = ?` (score 168/169), and gameplay frames
  diverge (18 failed gameplay checks: traffic/ramp/magnet/Wrecked at fixed
  frames). Baseline cart itself fails the strict ULP gate (frame60 uModel max
  34.0625 ULP / 65 over1; frame150 max 4895.609 ULP / 194 over1), so simply
  dropping to baseline does not satisfy E1 either.
- Conflict is E1 strict f64-original gate (frames 0/60/150) versus baseline-f32
  Slice 1 assertions. Needs a split step: dual f32 control shadow (baseline
  f32 decisions/RNG/score) plus f64 render state, or a spec decision to update
  Slice 1 expectations. Per instruction, step is split; no commit/push made.

## Slice E1 narrowed slice result: stop and report to Sanad (not committed)
- Narrowed pass now promotes only the backward slice from WebGL float sinks
  (uniformMatrix4fv/2fv/3fv/4fv, bufferData Float32Array) through local pure
  arithmetic and typed-array element stores. qFields=[] (object fields are
  f32 boundaries), qRawAll removed, dom_js clock bridge reverted to HEAD.
  qAllowedFns = 23 functions (matrix helpers 5-23, M/M2 builders, scene geometry
  and draw/render); gameplay update/frame stay f32. fsin 13 / fcos 7 still
  emitted, so F64_SIN/COS are needed.
- STRUCT-MATCH passes at frames 0/60/150 (call counts/order/draws match
  original; gameplay baseline behavior restored).
- Strict ULP fails: frame 0 OK max 1 ULP; frame 60 uModel max 34.000 ULP,
  88 over 1 (budget 8); frame 150 uModel max 4895.547 ULP, 225 over 1.
  uColor <=1 ULP; uView <=5 ULP. Baseline f32 had 34.063/65 and
  4895.609/194, so the residual is the f32 gameplay-state boundary, not
  matrix-chain arithmetic.
- Real WebGL pixels (`?gl=real`, lilaGlReal true): frame 0 100.0000%,
  frame 60 100.0000%, frame 150 99.9985% (3 px diff, max delta 25),
  FAIL vs 100% floor.
- Per instruction: no dual-state shadow, no Slice 1 expectation change, no
  commit/push. Blocked on Sanad decision: E1 8-ULP original-match requires
  promote game-state accumulators (which changes baseline gameplay/RNG), or
  the 8-ULP floor / Slice 1 baseline expectations need a decision.

## Slice E1 wide promotion restored + fresh verification (no commit, pins untouched)
- Restored wide promotion in scripts/js_front.mjs (no RNG/field/condition exclusions; F64_SIN/COS kept) and dom_js.zig rAF 3-part f64 clock bridge. Clean rebuild: turbo_rush_html.lila 1369424 B, libyte 543219 B sha256 8162abad..., different bytes from earlier reference artifact 9abc4ee2... (source rerun).
- Fresh transpiled_calls: frames 0/60/150 STRUCT-MATCH, floatBudget=OK; uModel max ULP 1.000/2.000/8.000, over1 0/1/1; uColor <=1; uView <=1 at frames0/60 (frame150 uView max5, 2 over1). PASS 23 FAIL 0 SKIP 0; sabotage legs drop draw, +1e-3 float, and forced f32 wheelSpin all landed+killed.
- Fresh transpiled_pixels_real ?gl=real: PASS 10 FAIL 0 SKIP 0, sabotage landed+killed. (Earlier narrow failed frame150 99.9985%; wide gate leg passes.)
- cargo test --release (compiler): 195 passed, 0 failed, 2 ignored.
- test_state_gate.sh: PASS 90/90 hashes + 9/9 snapshots. test_fp_rules.sh: PASS. render_gate.sh --strict: OPT_RENDER GATE ALL GREEN. test_browser_pages.sh: 8 legs passed incl compare/compare438 etc (see /tmp/wide_browser.log); sabotage legs pending/complete log.
- Original pinned source sha b331a246... unchanged; web/lila.wasm pin unchanged.
- Phase [8] on fresh wide build (gate runner): 24 failures (6 quizdef, 18 game), same rows as /tmp/tfull.log: Q1 text 2+5, options 4A7B6C10D, correct=[] score169->169 delta0 quiz doesn't close blue=8993 white=47329; gameplay collision lost0 red_px0; ramp orange_px10; magnet item red_px0; traffic yellow0; coin0; player red_body264; Wrecked white10608 title0 yellow0 overlay none stats 0/0m/0 hearts none lost; magnet chip hidden timer0 orange0.
- Gate compare state hashes: frame0 original 8ECCB1855B79D83B, wide cart C48861A455DD5E40; frame60 original C257EB89941181BA, wide 504048C8955443DA; frame150 original FD54B951A7E9282D, wide 500588D9974CA5F1. Old f32 baseline run hashes (earlier browser log) 63908DE5827174BA / 7116BDB53AE6FE4D / 8DE044E496CCF4EA.
- Pin list: all 24 phase-[8] rows where wide cart from pinned original SRC disagrees with stale pins; pin texts live in scripts/test_turbo_rush_full.sh [8]. Original values from gate harness equal fresh wide cart values for those rows; rows not measurable through gate phase-[8] NOT MEASURED and excluded. Pins not edited.

## Slice E1 browser-oracle check (original HTML vs f64 cart) — STOPPED ON DIVERGENCE, no pins changed
- New read-only Chromium harness: `scripts/turbo_browser_oracle.mjs` (Playwright Chromium 131, serves repo read-only over 127.0.0.1; pinned source never modified; addInitScript test clock + xorshift32 RNG mirroring the browser JS runtime; same seeds word0=0x00070100, same input masks/pulses, same timer rule ceil(ms*60/1000)). Scenarios: quizdef (866f, answer pulse 700/701), game (2600f, quiz off), magnet (1700f, left held 1460..1639). DOM + 512x384 screenshot pixel counts at the phase-[8] sample ticks.
- Artifacts: `build/orig_browser_oracle.json` (+ `.log`, screenshots in `build/orig_oracle_shots/`). Source sha256 before/after = b331a246c15f4bc316c4de04b0b63d3eb7fca8d5605aa6e6761b804be659b396 (unchanged, matches pin). Cart side read from fresh gate run `build/turbo_rush_full/` (cart sha 8162abad…).
- Result: 21 of 24 predicate rows agree (rows 1-10, 14-24), 3 DIVERGE; no pin written, gate script untouched, no commit.
  - Row 11 L1110 traffic car yellow f1600: original 218, cart 0.
  - Row 12 L1111 coin trail f1600: original 295, cart 0.
  - Row 13 L1112 player car red body f1600 (region 180..305,255..340): original 264, cart 2643.
- Root cause: original page and current f64 cart diverge in game trajectory between frame 880 and 960. Frame 880 matches (score 225, coins 0, speed 102). Original: coins 0→5 at 960 (pickups ticks 909/921/934/947/959 in center lane), score 323 at 960, 553 at 1520, 669 at 1600 (15 coins, speed 118, 0 hearts lost), 1364 at 2480, 1405 at 2599 (1 heart lost, speed 142). Cart: coin 1 / score 263 at 960, 433/1 at 1520, 457/1 at 1600 with 1 heart lost and speed 78 (collision ~1400s), 1012 at 2480, 1059/1 at 2599 with 2 hearts lost. Also quizdef close: original panel still open at 780, closes at frame 802 (timer rule), blue 9957→0, white 47533→5007; cart run is 800 frames so close frame is not measured on the cart side.
- Consequence: rows 7 (L1092) and 21 (L1141) agree only on the boolean (no heart lost at 960; not all hearts lost at 2599) but the underlying heart counts differ (original 0@1600, 1@2599; cart 1@1600, 2@2599). The stale pins (correct tile, Wrecked screen, old Q1 text) are confirmed stale against the original HTML, but the 24 pins cannot be re-recorded yet because the f64 cart still disagrees with the original on gameplay state. Next: align game-condition/RNG stream (f32 condition branches, spawn/coin/collision timing) before any pin update; rows 11-13 must agree first.

## Slice E1 final verification (2026-12-25) — original trajectory parity, 24/24 rows, gate green

- Three root causes fixed at frontend/runtime level (no game special-casing):
  1. `runtime/src/dom_js.zig` `.arr_splice` shift loop direction (ascending vs
     descending) fixed.
  2. `scripts/js_front.mjs` `qCondExpr` now evaluates promoted f64 conditions
     (tick-191 collision branch RNG call count).
  3. `scripts/js_front.mjs` nested member accesses (`a[i].field`, `obj.a.b`)
     were wrongly on `qFieldBypass`; promoted-field stores through nested member
     nodes (e.g. `ramps[i].z += speed * dt`) wrote only the plain f32 property
     and left the `__qf` side table stale, so JS callbacks/aliases read stale
     values (ramp never moved -> car3 missed the lane-change trigger at tick
     1127 -> RNG offset -> divergence at frame 1559). `qFieldBypass` is now a
     `Set` and nested member nodes whose field is promoted are un-bypassed in
     the demand scan; qFields stays at 40 (no arrays-plane overflow).
- Rebuilt cart via `scripts/build_transpiled_turbo.sh`: `.libyte`
  `0c6058ae56a9099ede7dc61f2b6dba80421d359ad0daeb3010223d6abbf9e5c1` (543,941 B),
  `.lila` `fd4d24047e45b6bc7d83cecbf9163429eea438255f18c2093d235eafbc5d0ec9`
  (1,370,875 B); `web/lila_domjs.wasm`
  `fc9fc5e735c10fbf0e5932b393c493ab66c70778d7957728241c13dfa203a1b3`
  (1,087,366 B, reproducible via `scripts/build_web_js_wasm.sh`).
- Browser oracle (`scripts/turbo_browser_oracle.mjs`, unmodified original HTML
  sha256 `b331a246c15f4bc316c4de04b0b63d3eb7fca8d5605aa6e6761b804be659b396`):
  `ORACLE rows=24 agree=24 diverge=0`,
  `ORACLE trajectory frames=2600 compared=2600 divergences=0`.
- Phase-[8] pin corrections from original browser evidence: ramp detector
  centered on the original's rendered ramp body `(237,148,26)` (original 520 px,
  cart 684 px; pin `ramp >= 50` restored, was mistakenly `ramp < 50` from a
  predicate centered on the cart's bright face); coin detector centered on the
  original native bright face `(251,206,62)` tolerance 10 around `(253,207,62)`
  (original screenshot 471 px, cart 900 px; pin `coin >= 40`).
- Full sweep: `test_turbo_rush_full.sh` PASS 48 FAIL 0, including both new
  sabotage legs (trajectory parity and oracle corruption landed and killed).
  `cargo test --release` 195 passed / 0 failed / 2 ignored;
  `test_state_gate.sh` PASS 90/90 hashes + 9/9 snapshots; `test_fp_rules.sh`
  PASS; `render_gate.sh --strict` ALL GREEN; `test_browser_pages.sh` PASS 182
  FAIL 0 SKIP 0 with 16/16 sabotage legs landed+killed, including
  `transpiled_calls` PASS 23/0 (uModel max 1/2/8 ULP at frames 0/60/150) and
  `transpiled_pixels_real` PASS 10/0 (100% real-WebGL pixels 0/60/150).
- `transpiled_cart` browser state pins moved with the final cart:
  frame0 `5EC091A48C71B084`, frame10 `BABCFE71699110CD`, ArrowRight frame10
  `216C0381F06DBEEE` (updated in `scripts/browser_pages.mjs` and
  `docs/BROWSER_GATE.md`).

## Slice E2 (2026-12-25) — in-process integer equivalence oracle (`omniopt-vdp` + EGGCORE) in `lilac`

- **Wiring**: `compiler/src/opt/equiv.rs` + `compiler/omniopt_egg` thin path
  crate (compiles existing SOUL `eggcore.rs`, `vdpterm.rs`, `latency.rs` and
  minimal job types unchanged; native `Instant = std::time::Instant`, no
  wasmtime dependency). `lilac` links `omniopt-vdp` and `omniopt-egg` as path
  deps; no shell-out. `compile_source` clones the pre-optimisation SSA module,
  calls `ssa_ctx::optimize`, then `equiv::check_and_repair(pre, &mut module)`
  before verify/codegen.
- **Oracle**: per function, original lowering vs optimised lowering; pure
  expression fragment is wrapping ring `add/sub/mul/and/or/xor`, bool
  `and/or/xor`, `eq/ne` comparisons, integer/bool constants/args. Width is
  min(max type bits, 16) for the prover. Verdicts: PROVED re-verifies the
  certificate; REFUTED replays the witness with an independent evaluator and
  requires disagreement, logging inputs; BOUNDED-EQUIVALENT writes the bound
  (16-bit exhaustive when full width >16, or sample step count); INCONCLUSIVE
  carries the prover/fragment reason. EGGCORE rewrite side saturates the
  original tree with axiom rules and extracts a Pareto-cheaper candidate; a
  candidate produces an extra `<fn>@eggcore` pair (never spliced into code).
  Auto-repair: REFUTED restores the verbatim pre function and logs
  `[auto-repair] <fn>: <reason>`.
- **HARD RULE**: `has_float` check runs before lower/fragment checks; any
  f32/f64 param/ret/type/const/op (including E1 promoted f64 chains) returns
  INCONCLUSIVE with "omniopt-vdp is integer-only: prover has no float theory;
  covered by Chromium pixel + trajectory check (scripts/turbo_browser_oracle.mjs
  and transpiled_pixels_real)". Verbatim lowering kept; never PROVED/REFUTED.
- **BuildReport**: `[equiv] <pair>: <verdict>` per pair and `[equiv] summary:
  compared=... PROVED=... BOUNDED-EQUIVALENT=... REFUTED=... INCONCLUSIVE=...
  auto-repaired=...`; existing report lines unchanged.
- **Production counts (Turbo Rush)**: compared 251, PROVED 0,
  BOUNDED-EQUIVALENT 0, REFUTED 0, INCONCLUSIVE 251 (229 float-theory,
  22 void-return / outside pure-expression fragment), auto-repaired 0.
  A pre-change `game.libyte` rebuilt from the same old `game.lila` had the
  same sha256 (`4fdb38dd...`) as the pre-E2 artifact; compiled output is
  byte-identical with the oracle active.
- **Unit leg**: `equiv::tests` 5 tests (PROVED, REFUTED replayed, BOUNDED at
  stated 16-bit width, float INCONCLUSIVE, auto-repair restore). Sabotage
  env `LILA_EQUIV_SABOTAGE=proved|refuted|bounded|float|repair` each prints
  "EQUIV SABOTAGE landed" (asserted) and fails the target test: 5/5
  landed+killed.
- **Gate sweep**: `cargo test --release` PASS (456 lib incl. 5/5 equiv unit + 5/5 sabotage, 195 bin, 2 ignored); `test_state_gate.sh` 90/90 hashes + 9/9 snapshots; `test_fp_rules.sh` PASS; `render_gate.sh --strict` ALL GREEN; `test_turbo_rush_full.sh` PASS 48 FAIL 0 (oracle rows=24/24 agree, trajectory frames=2600 compared=2600 divergences=0, trajectory parity and sabotage landed+killed); `test_browser_pages.sh` PASS 182 FAIL 0 SKIP 0 with 16/16 sabotage landed+killed incl. transpiled_calls PASS 23/0 (uModel max 1/2/8 ULP at frames 0/60/150) and transpiled_pixels_real PASS 10/0 (100.0000% frames 0/60/150). Environment note: full turbo run needs `LILA_PLAYWRIGHT_DIR`/`NODE_PATH` exported (`$HOME/browser/node_modules`) because trajectory-check mode loads Playwright at module load; first run without it gave 46/2 ('cannot load playwright'), rerun with env gave 48/0. No golden hash moved, original HTML sha b331a246... unchanged.


## Slice E3 (2026-12-25) — equivalence oracle covers real integer code

- **Passes checked and routed**: `compiler/src/opt/ssa_ctx.rs` integer
  constant/phi/branch folds (new `IntRewrite` records with folded value) are
  reconstructed pre vs post in `opt/equiv.rs`; `compiler/src/opt/ranges.rs`
  (only runs with `optimize: true`) supplies narrowed/declared field widths,
  array element widths and `synth_width` via `WidthInfo::from_ctx`; pure
  integer/bool expression roots in every function are compared pre vs post on
  real LILA-SSA (`opt/equiv_e3.rs`). The oracle call moved after
  `run_opt_passes` so range widths exist; pre-optimisation module is retained
  and the module is re-verified after repair. `opt/fsm.rs`, `opt/physics.rs`,
  `opt/soa.rs` were inspected: they operate on AST/Ctx before SSA and do not
  rewrite the SSA module, so they produce no SSA pre/post rewrite pairs (FSM
  tables/plans are consumed at codegen).
- **Width policy**: interval widths with leaves at declared/narrowed/array
  width (Turbo u16 globals/arrays) or range-synthesized width (fixture hp u8 ->
  u3); intermediates max; width >16 short-circuits to INCONCLUSIVE naming the
  width and the 16-bit limit; <=16 goes to `omniopt-vdp`; Exhaustive below the
  natural SSA width becomes BOUNDED-EQUIVALENT with stated bound;
  congruence/affine-ring are PROVED. Float whole-function rule unchanged: any
  f32/f64 function returns INCONCLUSIVE with "no float theory" and names the
  Chromium checks; integer expression pairs inside float functions are separate
  rows and never change the float row.
- **Turbo Rush counts**: `compared=1351 PROVED=359 BOUNDED-EQUIVALENT=0
  REFUTED=0 INCONCLUSIVE=992 auto-repaired=0`. 251 whole-function rows = 229
  float + 22 void/outside-fragment; 1100 integer pairs = 359 PROVED
  (`congruence-anf`, width 16) + 741 INCONCLUSIVE at width 17 (wider chains,
  e.g. `base + N`). Turbo has 0 int/phi/branch folds, so PROVED rows are
  unchanged integer expression pairs at declared u16 width, not optimiser
  rewrites; no shipped rewrite was rejected. Turbo `game.libyte` sha256
  unchanged `4fdb38ddf557de7fdd5372923088780242dee9a1a4c5bbffc9f0ca47ced98bea`.
- **Integer-heavy fixture**: added `tests/equiv/integer_oracle.lila` with
  `optimize: true`, global `hp: u8 -> u3`, int const/phi/branch folds and a
  u64 wide chain. Summary `compared=18 PROVED=8 BOUNDED-EQUIVALENT=0 REFUTED=0
  INCONCLUSIVE=10 auto-repaired=0`: PROVED 7 affine-ring + 1 congruence-anf
  (whole `folded`/eggcore, `folded#const@b0.r2/r4`, `phi_fold#phi@b3.r4`,
  `branch_fold#const@b0.r2/r4`, `branch_fold#branch@b0`); INCONCLUSIVE 3
  width-32, 2 width-64, 2 control-flow whole functions, 3 void. Cart sha256
  `fb5b39fa134a1c9b4da531644320ffc8bdad8d0680cdf2c1231545d199bd4f16`.
- **Auto-repair (test-only sabotage, no natural REFUTED in tree)**: running
  `LILA_SABOTAGE_FOLD=1 lilac build tests/equiv/integer_oracle.lila` gives
  `compared=17 PROVED=2 REFUTED=5 INCONCLUSIVE=10 auto-repaired=5`; every
  REFUTED row logs `witness=replayed`, five `[auto-repair]` rows restore
  verbatim lowering, and the repaired cart is byte-identical to the clean
  fixture cart (`fb5b39fa...`). Unit auto-repair leg also asserts module
  equality with pre and equal witness-input evaluation. This rewrite is
  synthetic/test-only.
- **Unit/sabotage**: `equiv::tests` now 8 tests (added wide-chain width reason,
  recorded const fold pair, recorded branch fold pair; existing 5 legs kept
  and auto-repair strengthened). Sabotage `LILA_EQUIV_SABOTAGE=proved|refuted|
  bounded|float|repair` all print "EQUIV SABOTAGE landed" and fail: 5/5
  landed+killed (proved 1 failed, refuted 1, bounded 1, float 1, repair 1 in
  debug; release run showed 3/2/1/1/1 due to extra tests sharing tags).
- **Gates**: `cargo test --release` 459 lib (incl. 8 equiv) + 195 bin pass,
  2 ignored; `test_state_gate.sh` 90/90 hashes + 9/9 snapshots; `test_fp_rules.sh`
  PASS; `render_gate.sh --strict` ALL GREEN; `test_browser_pages.sh` PASS
  182 FAIL 0 SKIP 0, 16/16 sabotage landed+killed, `transpiled_calls` PASS
  23/0 (max ULP 1/2/8 at frames 0/60/150; uModel 0.286/2/8, frame-0 max is
  uColor 1.0), `transpiled_pixels_real` PASS 10/0 (100% at frames 0/60/150);
  `test_turbo_rush_full.sh` PASS 48 FAIL 0 (browser oracle rows=24/24 agree,
  trajectory frames=2600 compared=2600 divergences=0, trajectory and oracle
  sabotage landed+killed, original HTML sha b331a246... unchanged, cart
  543960 B sha 4fdb38dd...).


## Slice E4 (2026-12-27) — deterministic differential fuzzer (original HTML vs cart)

- **Tool**: `scripts/turbo_diff_fuzz.mjs` runs `demo/turbo_rush/turbo_rush_source.html`
  (sha256 b331a246... unchanged) and the committed cart
  `turbo_rush/turbo_rush_html.libyte` (sha 0c6058ae...) in two headless Chromium
  processes (Playwright; `web/js_cart.html?compare=1&gl=real`, glreal wasm),
  reusing the E1 addInitScript clock/xorshift32 pattern (served HTML bytes
  never changed). Fixed checked-in runs (5 seeds / 5 input scripts):
  r1_base40 seed 148, 40 ticks, Enter start only; r2_steer seed 7, 140 ticks,
  left/right steering, Space boost, Escape pause/resume, Enter pulse during PLAY;
  r3_delay seed 999999, 100 ticks, delayed Enter at tick 5 + steering/boost/
  pause/resume; r4_quiz seed 1234, 900 ticks, 6-tick left/right taps every 30
  ticks, boost windows, pause/resume, Enter (default quiz opens at 678, fresh
  tap at 702 answers, play resumes); r5_mix seed 424242, 160 ticks, mixed
  steering + boost, pause/resume, Enter pulse. All runs assert dtMs=1000/60,
  originMs=0 (see limitations).
- **Checks per sampled tick (22)**: canonical FNV-1a-64 state hash over tick +
  11 DOM fields + heartsAlive; each DOM text field; 6 canvas region predicates
  copied from the existing oracle rows 8-13 (collisionRed>=30, rampOrange>=50,
  magnetRed>=60, trafficYellow>=150, coinTrail>=40, playerBody>=200); player
  car row-filtered bbox (rows with >=5 px, tolerance 2 px); 16x12 canvas block
  mean RGB fingerprint (max block/channel delta <= 1.0); page errors. Raw
  engine hashes (original closure FNV vs cart lila_state_hash) are different
  spaces and recorded for diagnostics only.
- **Measured** (final gate run): runs=5, ticksPerRun=40,140,100,900,160,
  totalTicks=1340, samples=35, checks=770, mismatches=0, wallTimeMs=87172
  (87.172 s). Earlier identical full runs on this shared VM measured 178.927 s
  and 207.979 s (load variance).
- **Gate** `scripts/test_turbo_diff_fuzz.sh`: PASS 6 FAIL 0. Sabotage legs
  landed and killed (screenshots + mismatch JSON saved, source pin checked):
  orig_input original-only Escape at tick 0 (state_hash tick 0, speedVal 0 vs
  34); cart_input cart-only Escape at tick 0 (state_hash tick 0, speedVal 34 vs
  0); cart_byte served cart byte 0 0x4c -> 0xb3 (disk sha 0c6058ae... -> served
  757bd8b7..., cart_boot tick 0 bad magic). `[8a2]` smoke leg added to
  `scripts/test_turbo_rush_full.sh` (`--smoke`: r1,r2,r3; 280 ticks, 17 samples,
  374 checks) using the gate-built game.libyte: PASS 49 FAIL 0 (smoke 24.492 s).
  Other gates: cargo test --release 459 lib + 195 bin PASS; state gate 90/90
  hashes + 9/9 snapshots PASS; fp rules PASS; render gate ALL GREEN;
  browser_pages PASS 182 FAIL 0 SKIP 0 (16/16 sabotage landed+killed).
- **Limitations stated plainly**: clock step-pattern/origin variation is not
  faithfully mirrorable — cart runtime `frameBegin` (`runtime/src/dom_js.zig`)
  fixes 60 Hz and passes the f64 timestamp as hi/mid/lo limbs; a shifted f64
  origin or f32-truncated timestamp in the shim changes dt in the last bits and
  flips branches (measured score 168 vs 169 and quiz question divergence at tick
  678), so all runs assert dtMs=1000/60, originMs=0. No pointer/touch canvas
  steering or DOM button clicks (cart compare host has no such input channel).
  Turbo Rush has no jump control (Space/Up/w boost used). Enter restarts only
  from OVER, not reached in budget. qGrid DOM text is not compared (cart host
  domText returns the element's own text only). DOM-overlay pixel rows 5,6,
  14-16,24 are not compared as pixels (cart compare host renders no DOM
  overlay); covered by DOM text/class checks (banner visibility not directly
  compared). Exact canvas pixel hash is not gated (clean runs show tiny GPU
  raster deltas); the 16x12 block fingerprint with tolerance 1.0 covers
  scenery/seed changes instead.

## Slice E5 (2026-12-27) — clock control + pointer/touch/DOM-click channels

- **Clock root cause (E4 divergences fixed)**: the compiled cart reads
  `let last = performance.now()` once at script start through the f32 clock
  cell H_NOW, which was fixed at 0; a non-zero origin therefore leaked a whole
  offset into the first `dt` (clamped to 0.04 s), while per-tick timestamps
  truncated to f32 changed `dt` in the last bits and flipped real branches
  (E4 measured score 168 vs 169 and quiz text difference at tick 678). Fix in
  `runtime/src/dom_js.zig` (compiled only when `DOMJS_GLREAL`, so the committed
  default `web/lila_domjs.wasm` stays byte-identical sha256 `fc9fc5e7...` and
  `web/lila_domjs_glreal.wasm` sha256 `77972cc9...` is built on demand):
  `clockSetOrigin(origin_ms: f64)` sets the initial H_NOW before `lila_init` and
  refuses (rc -1) any origin not exactly representable in f32 instead of
  rounding; `clockSetNext(now_ms: f64)` stores the host-fed exact per-tick
  timestamp and `frameBegin` splits it into the existing hi/mid/lo f32 limbs
  that the E1 promoted rAF callback reconstructs as an exact f64 sum. With no
  host clock calls the old fixed 60 Hz path from origin 0 is unchanged.
- **Clock API**: `web/js_cart.html` reads `window.__JS_CLOCK_ORIGIN__` before
  boot, calls `lila_js_clock_set_origin(f64)` before `lila_init`, and exposes
  `__JS_COMPARE__.step(mask, nowMs)` (calls `lila_js_clock_set_next(f64)` before
  `lila_frame`), `.clock()`. Exports exist only in the glreal build.
- **Input channels wired (only ones the original page listens to)**: the
  original registers Pointer Events (canvas `pointerdown`/`pointermove`
  steering, `boostBtn` `pointerdown`, window `pointerup`/`pointercancel`) and
  Element `click` handlers on menu/HUD buttons (`startBtn`, `pauseBtn`,
  `resumeBtn`, `againBtn`, `muteBtn`, swatches, mode/gear/teacher buttons). It
  registers no `touchstart`/`touchmove`/`touchend` and no `mousedown`/
  `mousemove`/`mouseup` listeners, so those names are not separate channels: a
  touch drag arrives through pointer events with `pointerType: "touch"`.
  `web/js_cart.html` adds `__JS_COMPARE__.pointer({type,target,x,y,pointerId,
  pointerType})` and `.click(id)`, backed by glreal-only exports
  `lila_js_host_pointer` / `lila_js_host_click` in `dom_js.zig` +
  `wasm_domjs.zig`; pointerdown/move dispatch to the target element's listeners,
  pointerup/cancel to the global listener list, click to the element's click
  listeners (same event objects as the runtime's own DOM event path).
- **New checked-in runs** (E4's five runs unchanged; same 22 checks, sampling
  and stop-on-first-mismatch): `r6_clock` seed 20261227, 700 ticks, clock
  `{originMs: 12345, pattern: [1000/60, 16.0, 17.0]}`, key steering/boost,
  samples [0,60,120,240,360,480,600,678,690,699]; `r7_pointer` seed 31337,
  112 ticks, mouse-pointer canvas drag (down/move/up tick 5/20/35/50 + 75/95),
  sampleEvery 14; `r8_touch` seed 8181, 112 ticks, touch-pointer drag
  (`pointerType: "touch"`, pointerIds 11/12), sampleEvery 16; `r9_click` seed
  5150, 112 ticks, DOM clicks `startBtn@0`, `pauseBtn@60`, `resumeBtn@70`,
  sampleEvery 16. Both sides receive identical harness-computed f64 timestamps
  and the same scheduled pointer/click events before the frame callback.
- **Measured final gate run**: runs=9, ticksPerRun=40,140,100,900,160,700,112,
  112,112, totalTicks=2376, samples=70, checks=1540, mismatches=0,
  wallTimeMs=559515 (559.515 s) on the shared VM under load. New-run breakdown:
  r6 109253 ms, r7 13814 ms, r8 12098 ms, r9 10693 ms (145.858 s new; the five
  E4 runs alone took 413.589 s in the same loaded run; earlier probes measured
  r6 93.513 s at 760 ticks and r7/r8/r9 75.688 s total, E4 main 65.394-87.172 s
  in lighter periods). No speedup claim; timings are noisy.
- **Gate `scripts/test_turbo_diff_fuzz.sh`**: PASS 9 FAIL 0. Existing three
  sabotage legs unchanged and still landed+killed (`orig_input`, `cart_input`,
  `cart_byte`). New legs: `cart_clock_origin` (r6_clock cart origin 12345 ->
  12349 ms only, original keeps 12345) KILLED rc=3 tick 0 `pixel.canvasBlocks`
  maxDelta=4.650 overTolerance=43/576; `cart_pointer` (r7_pointer cart-only
  sticky left pointerdown target=c x=60 y=200 pointerId=99 pointerType=touch at
  tick 1, original none) KILLED rc=3 tick 14 `pixel.playerBodyBbox` (original
  bbox x 226..322 vs cart 196..290); `cart_click` (r9_click extra cart-only
  `pauseBtn` DOM click at tick 0 after original's `startBtn`) KILLED rc=3 tick
  0 `state_hash` (speedVal original 34 cart 0, heartsAlive original 3 cart 0).
  Each asserts landed log line, rc=3, mismatch JSON (run/seed/tick/check +
  screenshots >100 B), and source pin unchanged.
- **Other gates**: cargo test --release from compiler/ 195 passed, 0 failed,
  2 ignored; test_state_gate.sh 90/90 hashes + 9/9 snapshots; test_fp_rules.sh
  PASS; render_gate.sh --strict ALL GREEN; test_turbo_rush_full.sh PASS 49
  FAIL 0 (smoke leg unchanged: runs=3 ticks=280 samples=17 checks=374
  mismatches=0 wallTimeMs=47424); test_browser_pages.sh PASS 182 FAIL 0
  SKIP 0, 16/16 sabotage legs landed+killed, 16/16 page legs per log.
- **Still not compared (plain)**: DOM-overlay pixel rows 5,6,14-16,24 and qGrid
  descendant text (same E4 reasons); touchstart/touchmove/mouse event names
  (original has no listeners); boostBtn pointer channel is wired but not used
  by a checked-in run; origin must be f32-exact (compiled cart reads initial
  performance.now via f32 builtin; runtime rejects other values loudly);
  Enter restart from OVER not reached; exact canvas pixel hash not gated.

## Slice E6 (2026-12-27) — why the differential fuzzer is slow, measured and fixed

- **Probe first (`--timing` flag in `scripts/turbo_diff_fuzz.mjs`, not a gate):**
  logs per run and per side `boot/navigation`, in-page compute inside evaluate,
  CDP round-trip wait, pixel snapshot evaluate, JS comparison and
  screenshot/JSON cost. Logs are in `build/turbo_diff_fuzz_timing/`
  (`probe.log` = before 9-run probe; `probe_sub2.log`/`probe_opt*.log` =
  micro probes). Machine: `nproc=4`; before probe loadavg started at
  `0.27 1.01 1.33` and ended at `5.31 3.56 2.30` (the two Chromium browsers
  themselves raise load).
- **What the before probe showed (223.093 s total, 9 runs, 2376 ticks, 70
  samples, 1540 checks, 0 mismatches):** cart in-page step compute was
  **156,024 ms (70% of total)** across all runs vs original in-page 3,201 ms.
  Micro timing on r1/r2 (load start 0.68-1.10) split cart `frameMs` into
  `nonGlMs` (wasm interpreter CPU) 72-74 ms/tick and GL bridge `glMs` only
  ~2-5 ms/tick; original page was ~0.5-1 ms/tick. Cart boot/navigation was
  **32,307 ms (14.5%)** (r1-r3 ~6.1 s each, later ~2 s); pixel snapshot
  evaluates 10,564 ms (4.7%, 70-350 ms per sample); CDP/step round-trip wait
  and per-tick evaluate overhead ~20 s (9%); JS-side canonical comparison
  14 ms total; screenshot/JSON 0 on passing runs. So headless SwiftShader
  drawing, `preserveDrawingBuffer`, the GL bridge and JS comparison were NOT
  the main hotspot; the cart's bytecode-interpreter frame CPU and per-run
  page boot were. r7/r8/r9 (112 ticks each) were not slower per tick than E4
  runs: in the before probe cart stepIn was 41-49 ms/tick for r7-r9 vs 65
  ms/tick on r4_quiz; earlier 75.688 s for 336 ticks was mostly boot + load
  noise, same order per tick as E4.
- **Fixes kept (each supported by the probe):**
  1. `scripts/build_web_js_wasm.sh`: `--glreal` builds `web/lila_domjs_glreal.wasm`
     with Zig `-O ReleaseFast` instead of `-O ReleaseSmall` (6,453,559 B vs
     1,090,805 B; generated gitignored artifact sha256 `04c52de1...`). Default
     `web/lila_domjs.wasm` and trace build stay `ReleaseSmall`; rebuilding the
     default to /tmp gave the same pinned sha256 `fc9fc5e7...`. ReleaseSafe
     was tested and rejected (cart boot hits a runtime `unreachable` trap).
     Controlled adjacent r2 pair: nonGl 5177.6 -> 4625.9 ms (-10.7%), wall
     7954 -> 7493 ms (-5.8%); old-tool-vs-new r2 under load 2.4-4.4:
     9054 -> 7382/7677 ms (-15/-18%).
  2. `scripts/turbo_diff_fuzz.mjs` PIX_SRC: removed the per-pixel helper that
     allocated a 3-element array per read (~1.5M arrays/snapshot); uses
     precomputed x/y pixel maps with the same floor/min mapping and scan order.
     Pixel evaluate r1 2446.6 -> 806.9 ms, r2 2866.4 -> 680.6 ms in full
     probes; sha256 of full pixel result objects on all 6 r1 samples is
     identical between old and new code (`PIXELS_IDENTICAL`).
  3. Cart page/context reuse per clock origin in `turbo_diff_fuzz.mjs`; each
     reused run still calls `reset()`, while a fresh page's boot already did
     `lila_init`, so the redundant second init is skipped. Cart boot sum
     32,307 -> 13,767 ms across the 9 runs (-57%) even under higher load.
  4. `web/js_cart.html` has optional `window.__JS_TIMING__` sub-phase counters
     used only by `--timing` (default off; behavior unchanged).
- **Tried and reverted because measurement said no:** batching ticks between
  samples (fewer evaluates) cut CDP wait but made cart `nonGlMs` and pixel
  snapshots much worse under SwiftShader/CPU contention (r2 wall 11.776 ->
  18.501 s, nonGl 6,930 -> 10,303 ms, pixelIn 375 -> 2,466 ms), so the
  per-tick single-step path is kept. `preserveDrawingBuffer` and two-browser
  layout were left unchanged (GL/readback were not the dominant cost; no
  pixel-change proof needed).
- **Before/after main 9-run wall:** before probe **223.093 s** (loadavg start
  `0.27 1.01 1.33`, end `5.31 3.56 2.30`); after full timing probe **236.570 s**
  (loadavg start `2.46 1.62 1.43`, end `7.77 4.58 2.66` — shared-VM load was
  ~9x higher at start, so this probe did not show a wall drop); final gate main
  run **102.887 s** (loadavg start `0.31 2.00 2.44`, end `0.40 2.29 2.61`,
  nproc=4) vs E5's 559.515 s loaded gate and 223.093 s low-load probe. Per-run
  gate walls: r1 3505, r2 6702, r3 6772, r4 36904, r5 7916, r6 27188, r7 4539,
  r8 4599, r9 4720 ms. Honest read: shared-VM load dominates absolute wall
  (the same code ranged 102.9-236.6 s as load changed); the fixes save about
  15-18% on a same-load r2 pair, plus measured 57% boot and ~70% pixel-phase
  reductions; the remaining dominant cost is still the cart wasm interpreter
  CPU (~30-80 ms/tick depending on load) which was not rewritten.
- **Gates for E6:** `scripts/test_turbo_diff_fuzz.sh` **PASS 9 FAIL 0** (main
  102.887 s, all 9 runs same 2376 ticks/70 samples/1540 checks/0 mismatches;
  all 9 sabotage legs landed+killed, pins unchanged); state gate 90/90 hashes +
  9/9 snapshots; `test_fp_rules.sh` PASS; `render_gate.sh --strict` ALL GREEN;
  `cargo test --release` 195 passed, 0 failed, 2 ignored; `test_turbo_rush_full.sh`
  PASS 49 FAIL 0 (loadavg start `0.31 2.18 2.57`, end `0.58 1.77 2.64`;
  smoke leg 3 runs / 280 ticks / 17 samples / 374 checks / 0 mismatches,
  12.286 s).

- **Slice E7 (2026-12-27) — native WebAssembly (AOT) cart execution in the fuzzer**:
  The compare-host glreal wasm now links the AOT-compiled Turbo Rush cart into
  the same module as the engine. `lilac aot turbo_rush/turbo_rush_html.lila`
  emits 251 Tier-0 functions / 342,985 lowered opcodes (the rest fall back to
  the same interpreter step); `runtime/src/wasm_domjs_aot.zig` imports
  `wasm_domjs.zig` and exports `lila_cart_aot_install/uninstall`;
  `runtime/src/lila_aot_wasm_entry.c` calls a native table entry and pops the
  frame once (or calls `lila_run_interpreted` for Tier-1/missing entries, which
  pops its own frame). `web/js_cart.html` installs the hook before `lila_init`
  when the export exists and reports `aot` in readState. The deterministic
  linear-arena state pointer, clock injection, pointer/touch/DOM-click hooks,
  table and host bridge are unchanged. Build: `scripts/build_web_js_wasm.sh
  --glreal` now calls `scripts/wasm_aot_build.py` (profile web_js+glreal,
  mem_mb=8 max_fns=512 max_instr=400000 max_pool=65535 domjs_glreal=1):
  patches the C runtime header to inline the hot leaf FP/convert helpers from
  `runtime/src/lila_aot_wasm_inline.h` (exact ffast/canonF32 semantics),
  splits giant straight-line C functions into <=2500-line chunk functions
  (wrapper keeps fallthrough with negative returns; cross-chunk goto becomes
  return-label routing), compiles with `zig cc -Os -fno-builtin` (freestanding
  `runtime/src/aot_wasm_shim/string.h`), and links with
  `zig build-exe src/wasm_domjs_aot.zig ... -O ReleaseFast`. Results cache by
  content hash in `build/wasm_aot_cache`. Default `web/lila_domjs.wasm`
  (`fc9fc5e7...`), trace build, original HTML (`b331a246...b396`) and cart
  (`0c6058ae...`) are unchanged; generated AOT glreal wasm is
  `3246282a...` (19,152,732 B). The build embeds the target cart's size and
  FNV-1a-64 identity; `js_cart.html` arms AOT only when the loaded `.libyte`
  matches it (committed cart: `aot:true`, state hash matches the interpreter;
  a freshly rebuilt gate cart: `aot:false`, uses the same module's interpreter
  fallback). This keeps the full-gate smoke leg that boots its own built cart
  correct without weakening AOT for the pinned differential cart.
  **Measurement (nproc=4; shared-VM load swings dominate wall time):**
  before (E6 baseline, `build/turbo_diff_fuzz_e7/before.log`, interpreter
  glreal `04c52de1...`, loadavg start `0.38 0.29 0.17`, end `6.07 2.54 1.02`):
  wall 130,171 ms; frame/nonGl sums 102,535.7 / 97,167.0 ms.
  after (all 9 runs, `build/turbo_diff_fuzz_e7/after.log`, AOT build
  `41714bfa...`, loadavg start `1.77 1.64 1.26`, end `8.81 5.40 2.85`):
  wall 212,248 ms; frame/nonGl sums 163,751.0 / 152,691.4 ms (raw 0.626x /
  0.636x; load was about 2x higher and rising, so this pair does not isolate
  the code change). Per-run frame ms/tick before -> after (nonGl in
  parentheses): r1 28.200 -> 70.780 (26.845 -> 64.290); r2 33.795 -> 97.443
  (32.276 -> 91.511); r3 33.520 -> 90.230 (31.939 -> 83.671); r4 48.179 ->
  75.880 (45.725 -> 70.923); r5 29.528 -> 67.488 (28.099 -> 62.830); r6
  43.046 -> 61.399 (40.743 -> 57.114); r7 42.999 -> 65.600 (40.504 ->
  60.668); r8 48.549 -> 39.696 (45.571 -> 37.316); r9 43.330 -> 39.214
  (40.824 -> 36.634). Frozen/stop-on-first checks unchanged: runs=9, ticks=2376,
  samples=70, checks=1540, mismatches=0.
  **Same-load pair** (old and AOT back to back, runs r1/r2/r5, 340 ticks):
  pair 1 old loadavg `4.91 4.80 2.74` -> `5.80 5.02 2.87`: wall 27.88 s,
  frame sum 19,189.6 ms, nonGl 18,043.0 ms; AOT loadavg `5.80 5.02 2.87` ->
  `6.75 5.29 3.02`: wall 23.78 s, frame 15,620.3 ms, nonGl 14,529.0 ms
  (frame 1.229x, nonGl 1.242x, wall 1.173x). Pair 2 old loadavg
  `6.75 5.29 3.02` -> `6.76 5.40 3.11`: wall 25.42 s, frame 17,280.3 ms,
  nonGl 16,294.2 ms; AOT loadavg `6.76 5.40 3.11` -> `7.27 5.61 3.24`: wall
  23.98 s, frame 15,000.1 ms, nonGl 13,919.7 ms (frame 1.152x, nonGl 1.171x,
  wall 1.060x). Honest read: under equal load the native AOT path cuts cart
  frame compute about 17-24% (wall 6-17%); the all-9 after slowdown is shared-VM
  load (loadavg 2-3x higher, +82 s wall), not the AOT code. Per-run after
  values from that loaded run are reported as measured, not adjusted.
  **Verification:** diff fuzz main runs=9 ticks=2376 samples=70 checks=1540
  mismatches=0 on the final AOT wasm (`scripts/test_turbo_diff_fuzz.sh` PASS 9
  FAIL 0, all 6 sabotage legs landed+killed, pins unchanged); pixel parity
  100.0000% at frames 0, 60, 150 (`transpiled_pixels_real`, 196,608/196,608
  pixels each, diff 0) and float budget <=8 ULP (measured max 1/2/8 ULP on
  frames 0/60/150); browser gate PASS 182 FAIL 0 SKIP 0 with 16/16 sabotage
  landed+killed; state gate 90/90 hashes + 9/9 snapshots; `test_fp_rules.sh`
  PASS; `render_gate.sh --strict` ALL GREEN; `cargo test --release` 195 passed,
  0 failed, 2 ignored (plus 459 passed in the other test binary);
  `test_turbo_rush_full.sh` PASS 49 FAIL 0 (smoke leg 3 runs / 280 ticks /
  17 samples / 374 checks / 0 mismatches on the gate-built cart, which uses
  the interpreter fallback; final diff gate on `3246282a...` PASS 9 FAIL 0).

- **Slice E8 (2026-12-27) — binary size recovery + custom-section stripping**:
  Measured the E7 AOT glreal wasm (`3246282a...`, 19,152,732 B) with a custom
  Python LEB128 section parser (`section id` + payload read; payload sum
  19,152,655 B + 77 B magic/headers) and `sha256sum`. Before -> after payload
  bytes: `code` 13,792,960 -> 13,792,960; `data` 398,626 -> 398,626; `export`
  10,070 -> 10,070; `function` 1,236 -> 1,236; `type` 851 -> 851; `element`
  406 -> 406; `table` 7 -> 7; `memory` 4 -> 4; `global` 9 -> 9; `import` 22 ->
  22; all 11 custom sections 4,948,464 -> 0 (`.debug_info` 1,718,642,
  `.debug_loc` 1,544,209, `.debug_line` 1,123,494, `.debug_ranges` 265,430,
  `.debug_str` 153,220, `.debug_pubnames` 88,536, `name` 31,184,
  `.debug_pubtypes` 20,587, `.debug_abbrev` 2,952, `target_features` 157,
  `producers` 53). Total file **19,152,732 -> 14,204,228 B** (-4,948,504 B,
  -25.8%); final sha `9a966dde...`. Where the bytes were: 4.95 MB of debug/name/
  producers/target_features metadata; **12,684,144 B of `lila_fn_*` AOT cart
  code** (318 functions; 251 table entries; 342,985 lowered ops) inside the
  13,792,960 B code section; 1,106,552 B engine/other code; 398,626 B data.
  Linker dead-function stripping found no dead table entries: all 251 AOT
  table entries are referenced by the dispatch table. A 200-tick profile
  (`build/e8/prof.wasm`, call counters in `lila_aot_call`) found 121 functions
  called = 9,989,568 B and 130 not called in that sample = 2,694,576 B; those
  130 stay live for other inputs and the pinned cart. `--gc-sections` was
  already the Zig default; an explicit `--gc-sections` rebuild is byte-identical.
  Tuning tried: `zig cc -Oz` is normalized to `-Os` by the Zig driver (verified
  `-###` passes `-Os` to cc1); giant generated C gave byte-identical object
  hashes at `-Os/-Oz/-O2/-O3`. `-g0 -fstrip` + engine `ReleaseSmall` gave
  13,777,948 B (code 13,377,137, data 387,746) but the same-page A/B tick test
  measured new/old frame time 1.0806x and 1.0418x (combined 1.062x slower, >5%
  on one round); rejected. `-g0 -fstrip` + `ReleaseFast` gave 14,205,279 B,
  changed 1,051 B of engine code, and measured 1.0340x/1.0257x slower; rejected.
  Final: keep E7 compile/link flags (`zig cc -Os -fno-builtin`; `zig build-exe
  ... --gc-sections -O ReleaseFast`) and strip all section id 0 post-link in
  `scripts/wasm_aot_build.py`; final code and data payloads are byte-identical
  to E7 (`code_equal True`, `data_equal True`), so the tick machine code is
  unchanged. Build cache key is new; default/trace wasm and cart untouched.
  **Timing (nproc=4; shared-VM load swings dominate wall time):** before E7
  `3246282a...` all 9 runs, `build/e8/before.log`: wall 167.449 s; loadavg
  start `0.04 0.85 2.53`, end `7.43 4.09 3.50`; frame/nonGl/gl sums
  128,914.9 / 120,372.9 / 8,542.0 ms; mean 54.26 / 50.66 ms/tick. After E8
  `9a966dde...` all 9 runs, `build/e8/after.log`: wall 95.605 s; loadavg start
  `1.49 2.76 3.42`, end `6.42 4.19 3.87`; sums 70,073.3 / 65,809.8 / 4,263.5
  ms; mean 29.49 / 27.70 ms/tick. Raw ratios 0.544x frame / 0.547x nonGl /
  0.571x wall (load-dominated; code bytes identical). Per-run frame/nonGl
  ms/tick before -> after: r1 59.48/55.05 -> 30.90/29.09; r2 56.54/52.19 ->
  25.79/23.99; r3 47.05/44.25 -> 26.04/24.41; r4 55.34/51.94 -> 29.66/27.95;
  r5 52.34/48.97 -> 26.64/25.05; r6 56.34/52.45 -> 30.12/28.27; r7 46.52/
  43.28 -> 33.53/31.15; r8 45.50/42.31 -> 31.81/29.87; r9 53.46/49.60 ->
  29.15/27.30. Frozen checks unchanged: runs=9, ticks=2376, samples=70,
  checks=1540, mismatches=0. **Same-load pair** (one browser, old E7 and new E8
  pages stepped alternately, 120 ticks each): round 1 old 3319.2 ms / new
  3100.5 ms (new/old time 0.9341x = 1.0705x faster), median tick 0.9849x;
  round 2 old 3486.6 / new 3399.6 (0.9750x = 1.0256x faster), median tick
  0.9365x. E8 is not slower than E7; no >5% speed drop.
  **Floor:** the 1.1-1.5 MB target cannot be met with the native AOT cart linked.
  Stripped engine-only glreal floor is ~1.5 MB (E6 stripped code 1,107,433 B +
  data ~397,618 B), leaving no budget for 12,684,144 B of AOT code. The honest
  all-AOT floor after removing custom sections is **14,204,228 B**. Dropping the
  130 functions not called in the 200-tick sample would save at most ~2.69 MB;
  keeping only the 29 per-frame-called functions (~4.33 MB) plus engine would be
  ~5.8 MB but moves cold/other-input code to the interpreter (slower boot, less
  native coverage), so it was not done. `ReleaseSmall` (13,777,948 B) fails the
  5% speed gate. No fake smaller size.
  **Gates on final `9a966dde...`:** `cargo test --release` 195 passed, 0 failed,
  2 ignored (+459 passed other binary); `test_state_gate.sh` 90/90 hashes +
  9/9 snapshots; `test_fp_rules.sh` PASS; `render_gate.sh --strict` ALL GREEN;
  `test_turbo_diff_fuzz.sh` **PASS 9 FAIL 0** (9 runs/2376 ticks/70 samples/
  1540 checks/0 mismatches, all 6 sabotage legs landed+killed, pins unchanged);
  `test_browser_pages.sh` **PASS 182 FAIL 0 SKIP 0**, 16/16 sabotage legs
  landed+killed, pixel parity **100.0000%** at frames 0/60/150 (196,608 px,
  diff 0), max float ULP **1/2/8** <=8, structural call diffs 0 (this rerun
  closes the E7 browser-gate open item); `test_turbo_rush_full.sh` **PASS 49
  FAIL 0** (smoke 3 runs/280 ticks/17 samples/374 checks/0 mismatches; browser
  oracle trajectory 2600/2600, 0 divergences; sabotage legs killed). Pins
  unchanged: source HTML `b331a246...b396`, default wasm `fc9fc5e7...`, cart
  `0c6058ae...`; no golden re-record; no gate assertions changed. Open: the
  1.1-1.5 MB target is not reachable with all AOT functions native; reported
  floor above.

## Slice E9 (2026-12-27) — frontend-agnostic VDG static translation validator (partial E9)

Added `compiler/src/opt/vdg.rs` with a canonical VDG interface, pluggable
`SourceLifter` frontends (`js_html5`, `lua54`, `csharp`, `clang`, `lila_dsl`),
three-tier comparison, JSON/text coverage reports with exact SSA node mappings,
and a `lilac vdg` CLI. Tier 1 uses EGGCORE e-classes + `equiv::judge_nodes` on
observable integer roots (store values, arr_store values, returns, branch
conditions) with conservative handling above 16 bits; Tier 2 compares structural
IEEE-754 f32/f64 and Q32.32 op trees (canon_f32 collapsed in the tree but counted
separately); Tier 3 compares ordered Store/RNG/UI-text effect tokens per
function.

Fixtures: real Star Catcher Lua 5.4 game + LILA partner (`tests/e9/`), Tier-1
u16 algebra pair, Lua UI-text pair, LILA RNG/store pair, and Lua 5.4 harness.
Built unmodified Lua 5.4.7 from lua.org source into `$HOME/.local/lua/lua`.
Built native LUA-on runner in `build/e9/runner_on` (untracked cache).

Observed: Star Catcher Lua/LILA pair 2 fns/20 blocks; Tier2 f32 **22/22
(100.00%)** isomorphic; Tier3 **22/22 (100.00%)** store order; **0 mismatches,
0 unproved**. Turbo Rush JS/HTML5: 251 fns, 8,394 blocks, 244,271 insts
(243,155 opt); module coverage Tier1 11,128 instruction roots / 707 observables
/ 13,633 unsupported fragments, Tier2 2,811 roots (f32 1,131, f64 1,680, q32 0)
/ 8,433 canon_f32, Tier3 20,299 stores / 0 detected RNG / 0 UI; source-vs-opt
pair Tier1 **707/707**, Tier2 **2,811/2,811**, Tier3 **20,299/20,299**, 0
mismatches, 0 unproved. Tier1 algebra pair 1/1 proved. LILA pipeline `.lua` vs
`.lila` 120-tick state hash both **0xD305F342AC63C873**; stock Lua 5.4 runs the
unmodified game; tick-30 rounded state matches, ticks 60/90/120 differ because
stock Lua numbers are f64 while the LILA Lua frontend lowers to f32 (boundary
crossing at `px > 88` shifts one tick).

Sabotage legs, each asserted landed before kill counts: (1) float reassociation
in `star_catcher.lila` caught Tier2 divergent=3 (f32=3), exit 3; (2) HUD text
sequence swap caught Tier3 ui_order_mismatch=1, exit 3; (3) RNG draw vs store
order swap caught Tier3 rng_order_mismatch=1, exit 3; plus deliberate Tier1
`(s+2)+3` -> `(s+2)-3` corruption REFUTED, exit 3. Gate
`scripts/test_vdg_gate.sh` **PASS=22 FAIL=0** (`build/e9/vdg_gate.log`).

Not built / not claimed: Universal GameHost `DifferentialHost`, deterministic
cross-host clock/RNG shim, auto-input coverage fuzzer, unified 4-channel
state/visual/UI/audio oracle, PCM audio comparison, automatic input
delta-minimizer, live-tick-to-VDG mapper. Direct AST/bytecode lifters are not
built (all lifters consume LILA-SSA); Q32.32 path has 0 fixture roots; Turbo
RNG tokens = 0. Details in `docs/E9_VDG.md`. No existing gate assertions, pins,
goldens, or Turbo Rush counts were changed. E9 commit: see git log.

## Slice E9b — runtime oracle (partial E9 runtime half)

Built `compiler/src/opt/diff_host.rs` with the `DifferentialHost` trait
(`reset(seed, clock)`, `step(input) -> Observed{state_hash, frame_rgb, ui_text,
pcm}`), two real drivers (`Lua54Host` stock Lua 5.4.7, `LilaRunnerHost` native
runner), unified per-channel oracle report, `lilac e9-oracle` CLI, and software
WAV comparison (bytes + max-abs/RMS). Added optional `--e9-oracle` report mode
to the existing `scripts/turbo_diff_fuzz.mjs` CDP host (default mode unchanged).

Observed clean runs:
- Star Catcher HUD stock Lua 5.4.7 vs LILA native runner, 30 ticks, seed 148,
  clock origin 12345 ms, dt 1000/60: `state` PASS 30/30, `ui_text` PASS 30/30,
  `visual`/`audio` unavailable (no framebuffer / no audio), exit 0.
- Turbo Rush original Chromium page vs LILA js_cart, runs
  r1_base40/r2_steer/r7_pointer/r8_touch/r9_click: 5 runs, 516 ticks, 37
  samples, 814 checks, 0 mismatches; `state` PASS 37 checks, `visual` PASS 296
  checks (predicates + bbox 2px + block mean maxDelta<=1.0), `ui_text` PASS
  444 checks, `audio` unavailable.
- `demo/audio_mixer.lila` 60 frames: interpreter and wasm WAV byte-identical
  sha256 `1989406712026fd48492fa855f19df647e0f13fe7c32709acc17aace08bea3d0`
  (176444 bytes, 88200 samples, diff_samples=0, max_abs=0).

Sabotage legs, landed then killed by the oracle (exit 3):
(a) float reassociation `px = (px+vx)*0.05` -> state FAIL tick 0 (ui_text also
FAIL); (b) HUD print line swap -> ui_text FAIL tick 0 while state PASS, failed
channels exactly `ui_text`; (c) frame-2/frame-12 audio burst voice swap in
`tests/e9/audio_swap.lila` -> audio FAIL with byte/sample differences.
Gate `scripts/test_e9_oracle.sh`: **PASS=19 FAIL=0**.

Not built / not claimed: auto-input discovery, coverage-guided fuzzer on
discovered channels, automatic delta-minimizer, diverging-tick-to-VDG-node
mapping. Rust trait drivers cover the Lua pair only; Turbo uses the existing
CDP host report mode. Neither game emits audio; visual/audio are unavailable on
Star Catcher, audio unavailable on Turbo. Details in `docs/E9_ORACLE.md`.

E9b gates re-run: `cargo test --release` 461/0 + 195/0/2 ignored;
`test_state_gate.sh` 90/90 + 9/9; `test_fp_rules.sh` PASS;
`render_gate.sh --strict` ALL GREEN; `test_turbo_diff_fuzz.sh` PASS 9 FAIL 0;
`test_vdg_gate.sh` PASS 22 FAIL 0; `test_e9_oracle.sh` PASS 19 FAIL 0.
Previously skipped gates: `test_turbo_rush_full.sh` PASS 49 FAIL 0;
`test_browser_pages.sh` checks PASS 182 FAIL 0 SKIP 0, sabotage 16/16
landed+killed, pixels 100.0000% at frames 0/60/150, call float budget max
ULP 8.000 at frame 150.


## Slice E9c (2026-12-28)

Built the three gaps E9b named, on top of E9b commit `591e267d`. Runtime
instrumentation in `runtime/src/dom_js.zig` + glreal-only exports in
`runtime/src/wasm_domjs.zig`; `web/js_cart.html` trace/cover wrappers;
`scripts/turbo_diff_fuzz.mjs` E9c modes; new gate
`scripts/test_e9_minimize.sh`.

- Auto-input discovery (`--e9-discover`): 34 real channels written to
  `build/e9c/gate_min/disc.json` — 10 keys (9 held, Enter edge; read via cart
  KEYD + READ key and confirmed by original page listener), 2 pointer channels
  (`pointer.canvas.steer`, `pointer.boost`), 1 touch channel (`touch.canvas`,
  PointerEvent pointerType=touch), 20 DOM clicks with live rects, restart key
  Enter (`state=OVER → PLAY`). No fixed mask superset; fuzzer reads JSON.
- Coverage fuzzer (`--e9-fuzz`): real `runtime/src/cover.zig` map slots read
  after each run. Seeds 11,22, 2 candidates/seed, 12 ticks: 6 runs, 72 ticks,
  24 samples, 660 checks, 0 mismatches, kept 5, dropped 1, 62 unique slots,
  max cover.filled 61, max cover.events 35291. Per seed: seed 11 (kept 2,
  dropped 1, filled 55/56/56, events 33600/34787/34799); seed 22 (kept 3,
  dropped 0, filled 55/60/61, events 34140/34554/35291). Same seed deterministic
  (run A/B identical selection/coverage; wall 22.110 s / 21.996 s).
- Minimizer (`--e9-minimize`) bounded 48 evals / 400 tick-steps: corruption
  `e9_key_mutate` landed (cart steering bits swapped at tick 8); shrunk seed 148
  from 24 ticks / 2 inputs to 9 ticks / 2 inputs (`enter` 0..1, `left` 8..9),
  evals 11, tickSteps 123, boundReached false. Diverging tick 8, channel
  visual, check `pixel.canvasBlocks` maxDelta 2.580. Reproducer command with
  `--e9-seed 148` reruns exit 3. VDG pair (clean vs steering→px 10.5→9.5
  corruption, JS/HTML5) mapped 4 tier-2 nodes: `jsf_184_q@b262.r4961`,
  `jsf_184_q@b265.r4976`, `jsf_184_q@b265.r4979`, `jsf_184_q@b265.r4980`;
  unproved nodes none. A keySteer-only pair yielded 0 mappings and is reported
  unproved honestly.
- New gate `scripts/test_e9_minimize.sh`: **PASS=10 FAIL=0**, including stub
  leg rejected by the same acceptance check and landed sabotage assertion
  before kill counts. Existing pins unchanged: HTML `b331a246…b396`, default
  wasm `fc9fc5e7…a1b3`, cart `0c6058ae…e5c1`.


## E9c gate sweep (run one gate at a time, logs in `build/e9c/sweep/`)

- `cargo test --release` (from `compiler/`): 461 passed / 0 failed (lib); 195 passed / 0 failed / 2 ignored (bin); `CARGO_RC=0`.
- `scripts/test_state_gate.sh`: 90 hashes match golden, 9/9 snapshots; PASS.
- `scripts/test_fp_rules.sh`: PASS (float rules IEEE default, FTZ/DAZ cleared, canonF32, fast math off).
- `scripts/render_gate.sh --strict`: OPT_RENDER GATE ALL GREEN (mosaic 26/26).
- `scripts/test_turbo_diff_fuzz.sh`: PASS 9 FAIL 0.
- `scripts/test_vdg_gate.sh`: PASS 22 FAIL 0.
- `scripts/test_e9_oracle.sh`: PASS 19 FAIL 0.
- `scripts/test_e9_minimize.sh` (new E9c gate): PASS 10 FAIL 0.
- `scripts/test_turbo_rush_full.sh`: PASS 49 FAIL 0 (browser oracle rows 24/24, trajectory 2600/2600 frames 0 divergences, sabotage kills, timing and memory).
- `scripts/test_browser_pages.sh`: checks PASS 182 FAIL 0 SKIP 0; sabotage 16/16 landed+killed; RESULT PASS; transpiled pixel identity 100.0000% at frames 0/60/150 (196608 px each, diff 0); call float budget max ULP 8.000 at frame 150 (frames 0/60: 1.000 / 2.000).

Pins unchanged: original HTML `b331a246c15f4bc316c4de04b0b63d3eb7fca8d5605aa6e6761b804be659b396`; default wasm `fc9fc5e735c10fbf0e5932b393c493ab66c70778d7957728241c13dfa203a1b3`; cart `0c6058ae56a9099ede7dc61f2b6dba80421d359ad0daeb3010223d6abbf9e5c1`. No gate assertions loosened, no golden re-recorded.

Heavy gate note: the first `test_turbo_rush_full.sh` run was interrupted by a Cloud runner restart at section 8a; its temporary `engine_config.zig` profile was restored from the gate's own backup and the gate was rerun from the start (logs: `rush_full_interrupted.log`, `rush_full.log`).

# F1 — native hardware floats, slice 1: 0xFE11 MATH_EXT + locked hardware f32/f64

- **Opcode space**: `spec/render_spec.toml` adds `MATH_EXT` at code `0xFE11`
  (form `["u8","none","none"]`, tier all; wire bytes are existing 0xFE escape
  prefix followed by sub-opcode 0x11 and a u8 `a`). Generated tables
  (`gen_opcodes.rs`, `gen_spec_registry.*`, `gen_spec_gates.rs`,
  `gen_gates.zig`, `gen_host_abi.zig`) were regenerated by `cargo build
  --release` only, never hand-edited; 0xFE00..0xFE10 and legacy 0x00..0xFD
  (e.g. OP_FMA_F32 0xE6) are untouched. Sub-ids in `a`: 0 F64_FMA, 1..7 F32
  MIN/MAX/ABS/FLOOR/CEIL/TRUNC/ROUND, 8..14 F64 MIN/MAX/ABS/FLOOR/CEIL/TRUNC/
  ROUND (`MATH_EXT_LAST=14`). Secondary switch on `a` added in `vm.zig`
  (`hMathExt`), `cbackend.rs` (vreg + memory-stack) and `llvm_backend.rs`;
  `loader.zig` decodes the u8 `a`. Source-level path: f64 `fma()` lowers to
  `OP_MATH_EXT` sub 0 (f32 fma keeps legacy OP_FMA_F32).
- **Hardware path**: `runtime/src/ffast.zig` executes the F1 f32/f64 ops on
  native CPU instructions under the FP lock; `FP_NATIVE` profile knob (default
  true, `engine_profiles.sh`/`engine_config.zig`) switches the same wrappers to
  the pure-integer oracle (Wasm on/off + before/after measurement). Added
  `softfloat.zig` oracle restored (not in git history) + `test_softfloat_ops.zig`
  oracle self-check. New bridge exports in `lila_aot_bridge.zig` (f32
  min/max/abs/floor/ceil/trunc/round; f64 fma/min/max/abs/floor/ceil/trunc/
  round) with canonical NaN; C prototypes added to `lila_aot_runtime.h`
  (missing prototype truncated f64 fma via implicit-int in C AOT — caught by
  the AOT fixture leg).
- **FP lock**: `fpenv.zig` saves/clears/restores x86-64 MXCSR (FTZ=0, DAZ=0,
  RC=RNE) and ARM64 FPCR (FZ=0, FZ16=0, RMode=RNE); RAII `fpenv.guard()` on
  `engine.frame()`, `lila_init()` (lila_c + wasm), `lila_call_fn()`. No x87,
  no fast-math, `@mulAdd` only in ffast fma leaf.
- **NaN canonicalization**: `canonF32` (0x7FC00000) and new `canonF64`
  (0x7FF8000000000000) at VM pushes, bridge exports and AOT leaves; `fabs32`
  now canonicalizes NaN payloads (test_ffast_ops expectation updated).
- **Differential proof** (`runtime/src/test_fp_native.zig`): locked hardware
  vs softfloat.zig over 100,000 patterns per op (corner lattice + subnormals +
  full bit patterns), 4,000,000 comparisons, 0 mismatches; VM MATH_EXT all 15
  sub-ops 30,000 checks, 0 mismatches; fpenv lock/restore test (inside
  0x1F80 vs host 0xFFC0, locked=1, host value restored). Oracle self-test:
  add32=201089 … unary64=1002343, mismatches=0. Anti-vacuous legs (all landed
  and failed the run, rc=1): FTZ left on -> 133,131 mismatches; NaN not
  canonicalized on f32 add -> 2,426; f32 sub run as add -> 60,125.
- **New slice gate** `scripts/test_fp_native.sh`: PASS (opcode/backends/lock/
  oracle/differential/3 sabotage legs/state gate/AOT fixture/Wasm sizes/ARM64
  cross-build). AOT fixture `demo/fp_native_probe.lila` emits `MATH_EXT 0,0,0`
  and is frame-for-frame C AOT == LLVM AOT == interpreter (`C:OK LLVM:OK`).
  `preflight_harness.sh` registers the two new suites under
  `test_fp_native.sh` (no gate assertion loosened).
- **Golden hashes**: `test_state_gate.sh` PASS 90/90 hashes, 9/9 snapshots.
- **Wasm size** (`wasm.zig`, ReleaseSmall, simd128): FP_NATIVE on 1,094,278 B
  sha256 `6a9be730…c99c6`; FP_NATIVE off (softfloat) 1,105,774 B sha256
  `425ccfcf…176a2`; on is 11,496 B smaller. Pinned `web/*.wasm` untouched.
- **Speed** (runner ReleaseSafe, `--frames 600`, 7 interleaved pairs, noisy
  VM): bench_f32 softfloat 1899 ms -> hardware 1428 ms (median pair-delta
  648 ms, 1.33x; an earlier 4-pair run read 1.52x); bench_f64 softfloat
  2235 ms -> hardware 1384 ms (median pair-delta 851 ms, 1.61x; earlier
  1.88x). Pre-slice HEAD runner medians: bench_f32 1473 ms vs 1428 ms
  (within noise), bench_f64 1228 ms vs 1384 ms (+12.7% observed; guard is
  two asm instructions per frame, rest is code-layout/VM noise).
- **Gates**: `cargo test --release` 461 passed / 0 failed (lib) + 195 passed /
  0 failed / 2 ignored (bin); `test_state_gate.sh` PASS; `test_fp_rules.sh`
  PASS; `render_gate.sh --strict` OPT_RENDER GATE ALL GREEN; `test_fp_native.sh`
  PASS.
- **NOT VERIFIED**: Wasm engine execution in node/browser (built + sized only)
  and ARM64 runtime execution of the FPCR lock (aarch64-linux cross-compile
  accepted). x86-64 is the executed proof; ARM64/Wasm parity rests on IEEE
  semantics, the shared softfloat oracle, and these compile/build legs.

## Run 2026-12-28 — F2: bit-exact transcendentals (f32 + f64)

- **Built**: `runtime/src/fmath64.zig` + `fmath64_trig.zig`,
  `fmath64_invtrig.zig`, `fmath64_explog.zig`, `fmath64_misc.zig` implement
  sin, cos, tan, asin, acos, atan2, exp, exp2, log, log2, pow, sinh, cosh,
  tanh, hypot, cbrt, fmod for f64 (f32 via exact RNE narrowing of the f64
  kernel). Kernels use only locked IEEE +,-,* , explicit `ffast.fmaRaw64`
  (the sole `@mulAdd`, in `ffast.zig`), comparisons and integer bit work;
  canonical NaN (`0x7FC00000` / `0x7FF8000000000000`), explicit edge handling,
  full-range huge-argument trig reduction. `fmath_fallback.zig` (std.math /
  @builtins) is selected by `F2_KERNELS=false` (default true) for size/speed
  baselines. Spec `[[math_ext]]` has 49 rows (F1 0..14 unchanged; F2 15..31
  f32, 32..48 f64); generated Rust/Zig files rebuilt by `cargo build
  --release`; F1 `MATH_EXT_LAST=14` pin retained and `MATH_EXT_LAST_F2=48`
  added. Arms in `vm.zig`, `opt/cbackend.rs`, `opt/llvm_backend.rs` (F2 ids
  via `f2_ids` aliases so the F1 gate's 15-name pin remains 15/15); bridge
  exports + C prototypes for all 34 leaves. Source builtins for all F2 ops
  in f32/f64 plus F1 basic `fabs,ffloor,fceil,ftrunc,fround,fmin,fmax,fma`
  (stack codegen + SSA module-builtin lowering). Legacy `lila_f64_sin/cos`
  and VM `OP_F64_SIN/COS` now route to the F2 kernels. Fixtures:
  `demo/fmathex_probe.lila` (20,000 inputs/op, all 49 MATH_EXT sub-ops,
  sum + last-result + NaN-payload globals, loop in `update()` so AOT runs
  it), `demo/fmathex_sabotage_probe.lila` (`fexp(0.503d)`), and
  `demo/bench_fmathex.lila`.
- **Accuracy** (mpmath 1.4.1, 20,000 inputs/op incl. edges, real numbers;
  `scripts/fmathex_ulp.py`): 30/34 op/width rows <= 0.5 ULP. All f32 rows
  <= 0.5 ULP (pow reported 0.500000 at 6 dp, over_0.5=0). f64 rows <= 0.5:
  sin 0.499990, cos 0.499966, tan 0.499967, exp 0.499979, exp2 0.499917,
  log 0.499987, log2 0.499995, pow 0.499990, sinh 0.499983, cosh 0.499993,
  tanh 0.499943, cbrt 0.499984, fmod 0.000000. **Target misses**: f64 asin
  0.776258 (over_0.5=526/20000), acos 1.152355 (4747), atan2 1.231905
  (3027), hypot 0.795648 (1091). Gate threshold 1.25 ULP, only these four
  allowed above 0.5, TARGET-NOTE lines printed; no kernel improvement in F2.
- **Bit identity**: `demo/fmathex_probe.lila` 1 frame, all 49 sub-ops x
  20,000 inputs: `fmathex_probe C:OK LLVM:OK`, `PASS 1 FAIL 0` (VM == C AOT
  == LLVM AOT; generated C AOT has 176 math leaf calls across lowered
  update/step functions). Wasm kernel build executed in node over the same
  inputs: 34 op/width x 20,000 = 680,000 calls,
  `wasm_mismatches=0`, `WASM_CHECK_OK`. Zig golden/canonical-NaN/edge suite
  `All 4 tests passed`. New gate `scripts/test_fmathex.sh` PASS; 4/4
  sabotage legs landed then rc=1: (a) PIO2.hi ...2D18 -> ...2D19 `MISMATCH`;
  (b) LN2_HI ...39ef -> ...39e0 f64 exp 14983.279517 / log 30.443246
  `ULP_FAIL`; (c) bridge `lila_f64_exp` -> std.math, cross-backend
  `C:FAIL`/`LLVM:FAIL` rc=1; (d) f64 atan2 NaN payload un-canonicalized
  `NaN check failed` rc=1.
- **Wasm size** (`wasm.zig` ReleaseSmall simd128): F2_KERNELS on 1,142,579 B,
  off (std.math fallback) 1,128,270 B, delta +14,309 B. `FP_NATIVE` on
  1,142,579 B vs off softfloat 1,155,574 B (delta 12,995 B).
- **Speed** (`demo/bench_fmathex.lila`: f64+f32 sin/cos/exp/log/pow loop;
  runner ReleaseSafe mem_mb=2 built from this tree; 200 frames; 7
  interleaved pairs, noisy VM): F2 on median 772.7 ms (681.9-1020.6), F2
  off/std.math median 77.1 ms (68.4-116.1), median pair-delta +697.4 ms,
  ratio 10.03x slower. Earlier 100-frame 5-pair run: 375 ms vs 58 ms (6.5x).
  Honest cost of exact software kernels vs host libm.
- **Gates**: `cargo test --release` 461 lib + 195 bin passed (2 ignored);
  `test_state_gate.sh` 90/90 hashes, 9/9 snapshots; `test_fp_rules.sh` PASS;
  `render_gate.sh --strict` ALL GREEN; `test_fp_native.sh` PASS (4,000,000
  comparisons 0 mismatches, 3/3 sabotage, AOT fixture C:OK LLVM:OK);
  `test_fmathex.sh` PASS; preflight goldens 124 files zero drift.
  `scripts/preflight_harness.sh` registers `test_fmathex` under
  `test_fmathex.sh`; no gate assertion loosened, no golden re-recorded.
- **NOT VERIFIED**: full engine Wasm execution of a `.libyte` cart in node
  (kernel Wasm surface executed and compared; engine built + sized); ARM64
  execution; four f64 kernels above the 0.5 ULP target (real values above).

## Run 2026-12-28 — F2a: fast bit-exact transcendentals + 0.5 ULP f64 inverse/hypot

- **Built**: kept the F2 IEEE-only kernel surface (no std.math/libm/@mulAdd outside
  `ffast.fmaRaw64`; no F3 double-double engine feature, no stack widening) and
  rewrote the hot paths for speed while keeping correctly rounded bits:
  - `fmath64_explog.zig`: 128-entry DD tables for `2^(j/128)` and `log(1+j/128)`;
    table reduction r = x - n*ln2/128 (DD) with degree-6 Estrin exp polynomial
    (1/n!, n=0..6) and degree-7 atanh log polynomial (4 terms, Estrin in f^2);
    `exp2`, `log2`, `pow`, and the hyperbolic normal path reuse the fast table
    exp; `scaleRound` normal path uses exponent-bit scaling. 64-entry table
    version was the first measured step, then 128-entry+Estrin.
  - `fmath64_trig.zig`: 23-term DD Taylor loops replaced by 9-coefficient
    Chebyshev minimax DD polynomials (sin error 8.1e-25, cos 1.5e-23) with
    Estrin even/odd evaluation; tan shares one sin/cos evaluation; ddDiv uses
    direct `/` + residuals instead of 6 Newton reciprocal steps; table-based
    reduction splits pi/2 into exact-product f64 chunks (`PIO2_SMALL`: 3×50-bit
    chunks for |x|<8, k<8; `PIO2_MED`: 5×33-bit chunks for |x|<2^20, k<2^20),
    successive DD subtraction; huge args keep the exact 2048-bit Payne-Hanek
    table.
  - `fmath64_invtrig.zig`: DD minimax paths: asin/acos use asin(x)=x+x^3*P(x^2)
    (N=18 Chebyshev, err 1.8e-23) and the sqrt((1-|x|)/2) identity for |x|>=0.5;
    atan2 uses DD ratio + atan(r) N=17 polynomial (err 4.9e-25) with pi/4
    reduction + exact quadrant/sign handling; tiny ratios use correctly rounded
    division. All F2 special-case branches/bits kept.
  - `fmath64_misc.zig`: hypot uses scaled squares DD, correctly rounded
    sqrtSmall plus DD residual correction, and a DD scale-round that handles
    normal/subnormal/overflow rounding correctly.
  - `fmath64.zig`: fixed ReleaseSafe f64 subnormal narrowing (`f64ToF32Bits`
    exp==0 used an invalid shift) -> signed zero; bit fixture confirmed 0
    changes after the fix.
- **Speed** (`scripts/test_fmathex_speed.sh` -> `fmathex_speed.py`, same
  `demo/bench_fmathex.lila`, runner ReleaseSafe mem_mb=2, 200 frames, 7
  interleaved pairs, F2_KERNELS on vs off/std.math): F2 on median 189.3 ms
  (176.5-224.2), off median 74.4 ms (66.6-84.2), median pair-delta +114.9 ms,
  **measured ratio 2.54x** (target <=3.0x, fail bar >4.0x) — down from F2 10.03x.
  Stage comparison in one interleaved 7-pair/100-frame run (noisy VM; medians,
  speedup vs F2 base): F2 base 893.4 ms (1.00x); + exp/log/pow table64 +
  f64ToF32 fix 482.6 ms (1.85x); + trig minimax/Horner + direct ddDiv 350.3 ms
  (2.55x); + exp/log table128+Estrin + trig Estrin 277.4 ms (3.22x);
  + trig table reduction + accuracy fixes (final) 265.2 ms (3.37x). Final
  per-op bench-input profile (ReleaseSafe native lib, best of 3, ns/op):
  f64 sin 63.9, cos 61.2, exp 62.7, log 61.2, pow 156.4; f32 sin 73.3,
  cos 70.7, exp 80.3, log 82.8, pow 178.3. f32 still shares f64 kernels with
  exact RNE narrowing (true f32 kernels not added; conversion overhead is
  ~10-20 ns/op and speed target already met).
- **Accuracy** (`scripts/fmathex_ulp.py`, mpmath 20,000 inputs/op, edges
  included): **34/34 rows <= 0.5 ULP**. Fixed f64 rows: asin 0.776258 ->
  0.499985, acos 1.152355 -> 0.499982, atan2 1.231905 -> 0.499849,
  hypot 0.795648 -> 0.499908. Unchanged rows keep F2 maxima (all <=0.5):
  f64 sin 0.499990 cos 0.499966 tan 0.499967 exp 0.499979 exp2 0.499917
  log 0.499987 log2 0.499995 pow 0.499990 sinh 0.499983 cosh 0.499993
  tanh 0.499943 cbrt 0.499984 fmod 0.000000; f32 max 0.500000 (pow displayed,
  over_0.5=0), all others <=0.499999. Gate assertion tightened to all 34 <=0.5
  (no allowed misses).
- **Bit identity** (`scripts/fmathex_bits.py`, fixture
  `runtime/test_data/f2_kernel_bits.bin` captured from F2 `fb9f18e`, 34 rows x
  20,000): 30/30 non-fixed rows changed 0 bits; only the four fixed f64 rows
  changed: asin 526/20000, acos 4747, atan2 3027, hypot 1091; every changed
  result moved by exactly 1.000 ULP vs exact (max_delta=mean_delta=1.000;
  changed-row new max 0.499952/0.499972/0.499703/0.499908). All f32 rows 0
  changes. `BITS_CHECK_OK`, `rows=34 total_changed=9391`.
- **Backend identity/Wasm**: VM == C AOT == LLVM AOT (`C:OK LLVM:OK`,
  `PASS 1 FAIL 0`); Wasm kernel in node 680,000 calls, `wasm_mismatches=0`,
  `WASM_CHECK_OK`; Zig golden/canonical-NaN/edge `All 4 tests passed`.
  `test_fmathex.sh` PASS with 5/5 sabotage legs landed+rc=1: (a) PIO2.hi 1-bit
  `MISMATCH`; (b) LN2_HI last-digit `ULP_FAIL` (f64 log 3932160.183840);
  (c) bridge exp -> std.math cross-backend FAIL; (d) atan2 NaN un-canonicalized
  `NaN check failed`; (e) NEW: disable small-band table reduction
  (`PIO2_SMALL` loop removed) -> `MISMATCH` rc=1. Gate now also checks the F2
  bit fixture (`BITS_CHECK_OK`) and tightened ULP.
- **Wasm size** (`wasm.zig` ReleaseSmall simd128): F2_KERNELS on 1,173,244 B,
  off/std.math 1,128,270 B, delta +44,974 B. FP_NATIVE on 1,173,244 B vs off
  softfloat 1,189,892 B, delta +16,648 B.
- **Gates**: `cargo test --release` 461 lib + 195 bin pass (2 ignored);
  `test_state_gate.sh` 90/90 hashes + 9/9 snapshots; `test_fp_rules.sh` PASS;
  `render_gate.sh --strict` ALL GREEN; `test_fp_native.sh` PASS (4,000,000
  comparisons 0 mismatches, 3/3 sabotage, AOT fixture C:OK LLVM:OK);
  `test_fmathex.sh` PASS; `test_fmathex_speed.sh` PASS (2.54x); preflight
  goldens 124 files zero drift. Golden hashes/snapshots unchanged; no gate text
  assertion loosened; no golden re-recorded.
- **NOT VERIFIED**: full engine Wasm execution of a `.libyte` cart in node
  (kernel Wasm surface executed and compared; engine built + sized); ARM64
  runtime execution; speed numbers are from a noisy shared VM (interleaved
  pairs, fail bar 4.0x); true f32 arithmetic kernels not added; no F3
  double-double feature and no stack widening (F4).

- **Slice F3 (2026-12-28) — double-double (dd), Step 3b**:
  core `runtime/src/ddmath.zig` (106-bit pair, full binary64 exponent range),
  15 `[[dd_math]]` sub-ops 49..63 on the existing `0xFE11 MATH_EXT` space,
  VM/C/LLVM/bridge wiring, source `dd` literals/ops/print, proof gate
  `scripts/test_ddmath.sh`, Wasm size, cost bench.
  - **Core**: locked binary64 + `ffast.fmaRaw64` only; TwoSum/quickTwoSum/
    TwoDiff/TwoProd + exact-negation forms; canonical `hi` rounded, `lo` exact
    remainder, `|lo| <= 0.5 ulp(hi)`; `canon` defines non-canonical inputs
    (NaN/inf/overlap); every NaN output is canonical quiet NaN
    `0x7FF8000000000000` with +0 companion. add/sub/mul/div/sqrt/neg/abs/cmp
    (ordering + signed-zero cases); no std.math/@mulAdd/128-bit integers.
    `fmaDD(a,b,c)` is defined as `add(mul(a,b),c)` (dd-rounded, not a
    single-rounded binary64 FMA oracle). Conversions: fromF64 exact, toF64
    nearest hi, fromI64 exact for all i64, toI64 trunc-toward-zero/NaN->0/
    saturate, fromF32 exact, toF32 RNE with lo tie-break; fromString/toString
    emit 31 significant digits honestly (chunked scaling keeps full exponent
    range; malformed -> NaN; -0 preserved; string->dd->string stable).
  - **Opcodes/backends**: `spec/render_spec.toml` gains 15 `[[dd_math]]` rows
    (DD_ADD=49 .. DD_PRINT=63); accepted 49 `[[math_ext]]` rows and
    `MATH_EXT_MAX_SUB=48` unchanged. Generated DD ids/`DD_MAX_SUB=63`. VM
    `hDD`/`popDD`/`pushDD`, C `math_ext_snip`, LLVM arms, bridge 15 `lila_dd_*`
    exports + C prototypes (`LilaDD { u64 hi, u64 lo }`). Slot order documented
    once in `vm.zig` (`hi.lo32, hi.hi32, lo.lo32, lo.hi32` = 4x32-bit cells)
    with comptime `@offsetOf` checks; slot handling centralized for F4; VM
    stack stays 32-bit cells.
  - **Source**: `dd` suffix literals -> `dd_lit`, dd locals (4 cells), `+ - *
    /`, `sqrt`, unary `-`, comparisons, mixed dd/f64/f32/i64/fixed promotion
    (dd wins; explicit `dd(x)` cast), `print(dd)` -> DD_PRINT. `demo/dd_probe.lila`
    exercises all (probe runs once in update so AOT arms execute too);
    `demo/dd_backend.lila` computes 20,000 inputs (100,000 dd lines) in update.
  - **Accuracy** (`scripts/dd_accuracy.py`, mpmath 110 digits, 20,000 inputs/op):
    **0 mismatches** for add/sub/mul/div/sqrt — every result equals the
    correctly rounded canonical dd pair. Worst relative error (dd ulps): add
    0.250000, sub 0.250000, mul 0.249964, div 0.249980, sqrt 0.249961.
    16 non-canonical input cases -> noncanonical outputs=0, nc_bad=0.
    `DD_ACCURACY_OK ops=5 inputs_per_op=20000 total_mismatches=0 noncanonical=0 nc_bad=0`.
  - **String/conversions** (`scripts/dd_string_check.py`):
    `string_cases=307 sig31_bad=0 roundtrip_bad=0 max_sig_digits=31 nan_canon=True scalar_conv_bad=0`,
    `DD_STRING_OK` (NaN/Inf/-Inf/-0 text checked).
  - **Cancellation** (`scripts/dd_cancellation.py`): x=1e16; dd_add(x,1) bits
    `(4341c37937e08000,3ff0000000000000)` = `1.000000000000000100000000000000e+16`;
    dd_sub(x+1,x) bits `(3ff0000000000000,0000000000000000)` = exactly 1.0
    (`hi=1.0, lo=0.0`, text `1.000000000000000000000000000000e+00`);
    f64 `(1e16+1)-1e16 = 0.0` fails expected 1.0. `DD_CANCELLATION_OK`.
  - **Backend identity**: VM 100,000 lines == C AOT 100,000 == LLVM AOT 100,000
    (`vm_mismatches=0 c_aot_mismatches=0 llvm_aot_mismatches=0`; C/LLVM logs
    200,000 lines each = interpreter + AOT passes); run_diff `C:OK LLVM:OK
    PASS 1 FAIL 0`; Wasm kernel surface 180,000 calls `wasm_mismatches=0`;
    `DD_BACKEND_IDENTITY_OK`.
  - **Sabotage** (`scripts/test_ddmath.sh`, each landed and failing rc=1):
    (a) drop TwoProd compensation -> accuracy `DD_ACCURACY_FAIL
    total_mismatches=3000`; (b) skip normalization final add -> canonical-form
    `DD_ACCURACY_FAIL total_mismatches=2000 noncanonical=1810`; (c) bridge
    `lila_dd_add` routed to plain f64 -> C/LLVM printed mismatches=2, backend
    identity failed. `PASS: ddmath gate`.
  - **Wasm size** (`wasm.zig` ReleaseSmall simd128): `DD_KERNELS` off (default,
    no dd linked for non-dd carts) **1,179,795 B**; on (dd-enabled)
    **1,190,496 B**; delta **+10,701 B**.
  - **Cost** (`scripts/dd_speed.py`, ReleaseSafe runner, 400,000 iters, 5
    interleaved dd/f64 pairs with alternating order, noisy shared VM):
    add dd 278.73 vs f64 123.61 ns/op (**2.25x**); mul 368.42 vs 126.28
    (**2.92x**); div 921.57 vs 163.36 (**5.64x**); sqrt 798.44 vs 108.39
    (**7.37x**). Across three gate runs ratios varied: add 2.25-2.41x, mul
    2.79-3.13x, div 5.64-7.32x, sqrt 6.05-8.27x. `DD_SPEED_OK`.
  - **Gates all green**: `test_ddmath.sh` PASS; `cargo test --release` 461 lib
    + 195 bin pass (2 ignored); `test_state_gate.sh` 90/90 + 9/9;
    `test_fp_rules.sh` PASS; `render_gate.sh --strict` OPT_RENDER GATE ALL
    GREEN (mosaic 26/26); `test_fp_native.sh` PASS; `test_fmathex.sh` PASS
    (5/5 sabotage, 34/34 <=0.5 ULP); `test_fmathex_speed.sh` PASS 2.36x;
    goldens 124 files zero drift. No gate text assertion changed, no golden or
    snapshot re-recorded.
  - **NOT VERIFIED**: ARM64 execution; full engine Wasm execution of a
    `.libyte` cart in node (shared Wasm dd kernel surface executed in node;
    engine built + sized); `fmaDD` is add(mul,c) rather than a single-rounded
    FMA oracle; fromString is dd-arithmetic-rounded (fixed-point round-trip
    stable) not proven correctly rounded vs mpmath for all arbitrary decimals;
    cost numbers are noisy shared-VM medians; no F4 64-bit cell stack widening.

## F4 64-bit cell stack widening (2026-12-28)

- **ABI v3**: VM stack cells, frame locals and `ret_val` are now `u64`
  (`Frame` 264 B: ret_pc 0, fn_idx 4, locals 8; `State` prefix offsets stack 0,
  sp 4096, frames 4104, fp 12552, pc 12556, ret_val 12560; `LilaState` size
  12568). `ret_hi` removed. Comptime size/offset asserts added in `vm.zig` and
  mirrored in `lila_aot_bridge.zig`; `lila_aot_runtime.h` declares uint64_t
  stack/locals/ret_val with the same offsets. Updated C + LLVM AOT emitters
  (single wide-cell f64/i64, dd two wide cells hi then lo, `SEL_W` width 1 for
  scalar wide / 4 for vec4fixed, memory images keep two 32-bit words) and the
  Wasm AOT path. New extended opcode `PUSH64` (0xFE12, `pool_u16`, reads two
  adjacent pool u32 words lo then hi) added through `spec/render_spec.toml`
  and `cargo build`-generated files; any extended opcode emits wire v20, so
  unit tests that pinned pre-v20 versions for wide carts now expect 20.
  `wire_min_ver` table unchanged (no bump row needed).
- **Deleted 32-bit split workarounds**: `__ret64` hidden array + `ret64` build
  report/forge channel, `#hi_<name>` locals, `hi_arena`/hidden tables
  hi arrays and `ret_arr`/`ret_slot`/`wide_baked` runtime-table fields,
  old `mk64`/two-cell push/pop splits in VM f64/i64/dd helpers, C/LLVM pair
  packing for wide stack values, and stale `ret64_slot` test context lines.
  Grep on compiler/src + runtime/src: `__ret64` 0 code refs (2 historical
  comments), `#hi_` 0, `hi_arena` 0. Memory/global/array/entity formats still
  pack f64/i64 as two 32-bit words (not a stack split) and `__ret128` stays
  only for 4-lane vec4fixed.
- **dd simplification**: dd slot order documented once in `vm.zig` (hi cell
  then lo cell on top; `DD{hi,lo}` size/offset asserts kept); `popDD/pushDD`
  now pop/push two wide cells directly, replacing four 32-bit cell pack/unpack
  (all 15 dd helpers one-line direct calls). `tables.zig` MINE trailer windows
  are 4 x u64 (32 B), TBL1 keys/values are u64 cells, runtime probe returns
  `u64` and hidden hi-arena allocation/sync code is gone. Core five files
  (`vm.zig`, `tables.zig`, `codegen.rs`, `cbackend.rs`, `llvm_backend.rs`)
  net -314 lines (700 insertions / 1,014 deletions).
- **New proof gate** `scripts/test_abi_v3.sh`: comptime size/offset asserts,
  old-workaround grep, `tests/abi_v3/probe.lila` passing i64/f64 through LILA
  fn params/returns and dd through C-AOT helper ABI, VM == C AOT == LLVM AOT
  identity and exact dd stdout (`dd 1.428571428571428571428571428571e-01`),
  plus 3 corruption legs (i64 high32 dropped, f64 bit32 flipped, dd low cell
  dropped), each asserted landed then failing run_diff rc=1. PASS 15 checks,
  3/3 legs landed+killed. `scripts/f4_speed.py` added for before/after pairs.
- **Speed before/after** (`scripts/f4_speed.py`, old F3 runner+compiler vs F4
  runner+compiler, same source per side, 300,000 iters, 5 interleaved pairs
  alternating order, noisy shared VM): i64 mix old 189.65 -> new 162.21 ns/op
  (new/old 0.855x, -14.5%; pair deltas -14.5,-15.2,-14.0,-14.0,+13.0% — one
  noisy pair); dd add 245.01 -> 224.44 (-8.4%; -8.7,-7.2,-12.2,-6.2,-8.8%);
  dd mul 318.08 -> 302.03 (-5.0%; -7.8,-12.0,+5.1,-9.5,+2.9%);
  dd div 748.52 -> 673.32 (-10.0%; -10.0,-12.7,-14.7,-1.9,-3.7%);
  dd sqrt 582.55 -> 564.43 (-3.1%; -4.9,-3.9,+3.3,-2.8,-2.2%).
- **Wasm size** (ReleaseSmall simd128): DD_KERNELS off/default **1,173,527 B**
  (sha256 d7cf1a8b0fa042baf8a42d405a48729a2c07a0c7a76d240c93beb18c99f9ae5e,
  same in web/ and runtime/), on **1,179,572 B** (+6,045 B; F3 was +10,701 B).
  vs F3 baseline off 1,179,795 B -> -6,268 B; dd-on 1,190,496 -> -10,924 B
  (former `__ret64`/`hi_arena` workaround paths deleted from source).
  FP_NATIVE on 1,173,527 B / off 1,190,259 B (+16,732 B); F2_KERNELS on
  1,173,527 / off 1,128,646 (+44,881 B). Fresh SIMD Wasm build matches tracked
  blobs byte-for-byte; `node scripts/wasm_abi_test.mjs`: 241 passed / 0 failed.
- **Gates green**: `cargo test --release` 461 lib + 195 bin pass (2 ignored);
  `test_state_gate.sh` 90/90 hashes + 9/9 snapshots; `test_fp_rules.sh` PASS;
  `render_gate.sh --strict` ALL GREEN (mosaic 26/26); `test_fp_native.sh`
  PASS 4,000,000 comparisons 0 mismatches, sabotage ftz 133131 / nan 2426 /
  swap 60125 mismatches; `test_fmathex.sh` PASS 34/34 <=0.5 ULP, 5/5 sabotage;
  `test_fmathex_speed.sh` PASS 1,173,527/1,128,646 map, interleaved median
  238.6 vs 79.7 ms = 3.00x, pair delta median +137.0 ms; `test_ddmath.sh`
  PASS accuracy 5x20,000 0 mismatch, string 307 cases, backend identity
  100,000 lines / 180,000 Wasm calls 0 mismatches, 3/3 sabotage; dd gate cost
  run add 201.46 vs 102.58 ns/op (1.96x), mul 269.73 vs 100.33 (2.69x), div
  640.28 vs 101.47 (6.31x), sqrt 542.52 vs 96.59 (5.62x); ABI v3 gate PASS.
  Goldens 124 files zero drift; no golden/snapshot re-recorded; no shell gate
  text assertion changed. Fixed one F4 C-AOT compile bug found by ddmath:
  `DD_FROM_F64`/`DD_FROM_I64` snippet local shadowed the `const int32_t a`
  opcode operand (renamed `av`); no golden moved.
- **NOT VERIFIED**: ARM64 execution (FPCR cross-build only in fp_native);
  full engine Wasm execution of a `.libyte` cart in node/browser (only shared
  Wasm kernel surfaces in node and `wasm_abi_test.mjs` 241/0 ran); dd returns
  and source-level dd params remain unsupported by the checker as before;
  speed is noisy x86_64 shared-VM medians with one adverse pair each.

## 2026-12-29 — B3 particle tilemap/collider bounce-kill (Agent B, OutArena)

- **What**: `runtime/src/particles.zig` particles now collide with the
  tilemap solid grid when both `PARTICLES` and `TILEMAP` are on. Bounce:
  blocked axis velocity negated and halved (integer). Kill: after
  `MAX_BOUNCES = 3` hits or when stuck in a corner. Collision state: one new
  `bounces: u8` in the OutArena `Particle` record; nothing in `c.mem`.
- **Decision**: the engine has no 2D body collider runtime (2D `body` physics
  is underlined game bytecode in the compiler; the 3D colliders are `phys3d`
  only), so the tilemap solid grid is the collider surface for B3. Logged as
  NOT done: 2D dynamic bodies, 3D colliders, swept moves.
- **Gate**: new `scripts/test_B3.sh` (10 checks, exit 0) and `--sabotage`
  (rewrites `COLLIDE_ENABLE` to false in a throwaway copy, proves the marker,
  fails the bounce probe, exit 1). Cart `tests/particles/bounce.lila` +
  `bounce.toml`/`bounce.lilatile` (8x6, tile 16 px, solid rows px 32..47 and
  80..95, free band 48..79).
- **Numbers**: collision on, frame 6 rows 75..78, frame 20 rows 62..65, frame
  90 rows 72..75, frame 110 none (killed). Collision off: frame 6 rows 83..86
  (inside solid), frame 20 none. State hash (ABI) frame 110 on =
  `0x33973CA9281B132A` = `PARTICLES` off; frame 20 bounce on = off
  (`0x3BD6E05517CC78B2`).
- **Wasm size** (ReleaseSmall simd128): off 1,179,195 B, on 1,183,058 B,
  delta +3,863 B.
- **NOT VERIFIED for B3**: C AOT / LLVM AOT / Wasm pixel legs of the bounce
  cart (the bounce path is pure Zig integer logic shared by all backends; the
  existing `test_particles.sh` four-runtime legs stay green).

## 2026-12-29 — B4 full GGX + IBL material law and its WGSL twin (Agent B)

- **What**: new `runtime/src/pbr_material.zig` (the reference) and
  `runtime/src/pbr_material.wgsl` (the twin): full GGX/Trowbridge-Reitz D,
  Smith height-correlated G, Schlick quintic F, energy split with kD, and a
  split-sum hemisphere IBL (irradiance along N, environment along R, both
  `mix(ground, sky, y*0.5+0.5)`). 24 f32 in, 4 words out per sample.
- **Harness**: `runtime/src/probe_pbr_twin.zig` (1,024 deterministic samples,
  writes cases.bin + zig.bin + FNV-1a pass hash), `tools/pbr_twin_wgsl.mjs`
  (Dawn on SwiftShader, ordered-int ULP distance), `scripts/test_B4.sh`.
- **Numbers**: Zig `cases=1024 words=4096 lit=1024 hash=0x2C04BFC1AA4D1558`;
  WGSL `ulp_max=2 ulp_words=110 words=4096 samples=1024
  hash=0x2A9C41CEBA676163` (93 words 1 ULP, 17 words 2 ULP). The GPU fuses
  a*b+c; the Zig reference does not, so a 2 ULP bound replaces bit equality
  (one 8-bit code is about 65,000 ULP at 1.0).
- **Sabotage (gate exits 1)**: (a) twin GGX alpha `a2*1.001` -> ulp_max=14129,
  2,925 words; (b) shipped Zig IBL irradiance `*0.999` -> ulp_max=14541, 3,070
  words. Both proven landed before acceptance; shipped file restored in a trap.
- **NOT VERIFIED**: not wired into `present.frame` or any cart; no textures, no
  prefiltered env, no ARM64/discrete-GPU leg, no timing claim.

## 2026-12-29 — B5 post-FX bloom veil + ACES tonemap WGSL twin (Agent B)

- **What**: `runtime/src/postfx.zig` (reference: veil add, saturation,
  contrast, vignette, ACES via the shipped `present.tonemap`, Bayer via the
  shipped `present.bayer4`, 8-bit byte) and `runtime/src/postfx.wgsl` (twin).
  `runtime/src/probe_postfx_twin.zig` shades a 96 x 64 frame (6,144 pixels);
  `tools/postfx_twin_wgsl.mjs` runs the twin on Dawn/SwiftShader.
- **Numbers**: Zig `pixels=6144 words=6144 lit=6144
  hash=0x9420DDE60E05DDF4`; WGSL `diff=0 pixels=6144
  hash=0x9420DDE60E05DDF4`. Pixel-identical (frame-hash parity).
- **Fix found on the way**: the first WGSL Bayer row-3 tail had two entries
  swapped (index 13/15); 264 pixels sat 1 code apart. After the fix diff = 0.
- **Sabotage (gate exits 1)**: (a) WGSL ACES 2.51 -> 2.61: diff = 6144;
  (b) shipped Zig contrast pivot 0.18 -> 0.1801: diff = 6 (hash unchanged,
  the pixel compare catches it).
- **NOT VERIFIED**: the bloom halo itself is an input, not twinned here; one
  Style preset; no texture/FB path, no ARM64/discrete-GPU leg, no timing.

## 2026-12-29 — B6 frustum culling + instancing batching (Agent B)

- **What**: `runtime/src/batch.zig` (6-plane frustum, sphere cull with radius
  margin, stable counting sort into one batch per kind) and
  `runtime/src/probe_batch.zig` (1,088-instance scene, additive 96 x 64 splat
  rasterizer, FNV frame hash, brute vs batched frames).
- **Numbers**: 1,056 one-instance draws -> 3 batch draws; 204 culled, 884
  kept; frame diff 0 bytes, both hashes `0x85AF02AABA454441`.
- **Sabotage (gate exits 1)**: (a) margin `-r -> -r*0.1`: 533 frame bytes move;
  (b) batch `counts[kind] / 2`: 4,192 frame bytes move.
- **NOT VERIFIED**: one camera/fov/aspect/distribution; no depth or alpha
  blend (parity rests on additive order-independence); no GPU leg or timing;
  no real API draw submission.

## 2026-12-29 — B7 skeletal blend + skinning parity (Agent B)

- **What**: `runtime/src/skinning.zig` (4-joint linear blend matrix with weight
  normalization, point transform, `rigid`, exact `translation`) and
  `runtime/src/probe_skinning.zig` (256 vertices x 24 bones, f64 reference,
  normalization, one-bone, degenerate and exact-integer legs).
- **Numbers**: `max_abs=1.277e-6`, `max_rel=2.324e-5`, `max_ulp=229`;
  `norm_exact=true`; one-bone 16/16 bit-identical; `int_exact=256/256`.
- **Sabotage (gate exits 1)**: (a) normalization dropped: `norm_exact=false`,
  `max_rel=6.32e-5`; (b) wrong joint index: `max_abs=5.89`, `max_rel=272`.
- **NOT VERIFIED**: no byte comparison with `render3d.skin3` (fixed point Q24.8),
  only the exact integer translation leg; no bone hierarchy, inverse bind
  matrices, pose blending or slerp; no GPU twin, no timing.


## 2026-12-29 — C8b netcode TCP/WebSocket transport + timetravel wiring (Agent-C)

- **What**: `runtime/src/netcode_frame.zig` (length+FNV-16 framed `LC8N`
  stream, wasm32-freestanding build 193 B), `runtime/src/netcode_transport_tcp.zig`
  (libc TCP listener/connection on 127.0.0.1 + loopback UDP `LC8Q`/`LC8B`
  discovery), `runtime/src/probe_netcode_tcp.zig`, `web/netcode_ws.js`,
  `scripts/netcode_ws_test.mjs`, `runtime/src/probe_net_engine.zig`.
- **Decisions**: kept `netcode.zig` untouched (lock and C8 contract); engine
  state is 2 MB so the engine probe carries inputs as framed `PKT_INPUT` and
  keeps rollback state in `timetravel.Snapshot` (ring D+1), like `runner.zig`
  net2; authority learns each connection's endpoint from the first valid JOIN
  (accept order must not matter); gate does not pin timing-dependent counts.
- **Numbers**: clean gate 29 passed / 0 failed. Two-process TCP: pinned hashes
  tick 60 `0xe11aff40878f7de0`, tick 120 `0xd7ec0284743863d` for authority and
  both clients across two runs; 2 joins, 216 inputs, 0 errors, joinb 24;
  rollbacks A 72, B 70, maxdepth 15 (range 70..73 / 70..71 observed).
  WebSocket test 10/10, browser=passed (Chromium). Engine probe: 120 frames,
  D=4, rollbacks 3, resim 12, maxdepth 4, mismatches 0, golden final
  `0xd17fa4ed7b0882f9`, tcp 120/120, errors 0.
- **Sabotage (gate exits 1)**: (a) checksum check disabled -> self-test
  `FRAME ok=16 total=17`; (b) TCP send flips one payload byte -> authority
  produces no valid result under corrupted frames.
- **NOT VERIFIED**: macOS/Windows, LAN broadcast/multicast, TLS/auth, IPv6,
  Firefox/Safari, browser Wasm core wired into a page, real game carts.

## 2026-12-29 — C7b chunk-stream wire: .lilapak/asset source, engine.frame(), nearest-first (Agent-C)

- **What**: `runtime/src/world_stream_runtime.zig` (LWCH reader, `.lilapak`
  CHNK and asset-plane adapters, static manager plus spec table, per-frame
  tick, named runtime errors -20..-25), `runtime/src/probe_world_stream_wire.zig`,
  `scripts/test_C7b_stream_wire.sh`, `docs/WORLD_STREAM_C7B.md`. Shipped
  `world_stream.zig` gains `Priority` and `Manager.priority` (default
  `.lowest_id`); `engine.zig` calls reset/frameTick under the new
  `WORLD_STREAM` knob (default 0, `scripts/engine_profiles.sh` knob
  `world_stream=1`).
- **Decisions**: priority lives in `Manager` (in existing padding, so
  `Manager` stays 3024 bytes and the C7 `manager_bytes` pin does not move); one
  `LWCH` format for both sources; failed configure installs nothing; stream
  state is outside `c.mem` and is not rolled back; host feeds camera and
  configures after `engine.init` (loader clears the planes).
- **Numbers**: clean gate 63 passed / 0 failed, two probe runs byte-identical,
  ~57 ms. Real LPAK1 (21808 B, 3 regions) passes `pak.load`. 240-frame engine
  probe: pak lowest 65 loads / 54 unloads / order `0x602a245ed91c6f44`;
  nearest 62 loads / 51 unloads / order `0x9c50d5f79175ebcc`, 62/62 independent
  nearest picks, 9 picks differ from lowest-id; `half_built=0`; 0 mismatches
  against shadow manager. State hash `0xf55a04e7aff5807d` unchanged vs
  unconfigured baseline in all 4 runs. Asset offset 0 matches pak lowest, offset
  32 matches pak nearest. Errors 12/12. Wasm off/on 1,180,816 / 1,180,816 B
  (delta 0, configure entries not exported); runner off/on 15,582,216 /
  15,584,952 B (delta 2,736). C7 gate 49/0 unchanged.
- **Sabotage (gate exits 1)**: (a) nearest branch disabled -> nearest run gets
  lowest-id order `0x602a245ed91c6f44` with 65 loads; (b) `frameTick()` removed
  from `engine.frame()` -> ticks=0, loads=0.
- **NOT VERIFIED**: no Wasm ABI export for configuring the stream, no renderer
  draw of chunk content, no rollback/rewind of stream state, no compiler/forge
  `CHNK`/`LWCH` producer, only the 8 x 8 fixture world.

## 2026-12-29 — B10 second-driver gate on Mesa lavapipe 25 (Agent-B)

- **What**: second software Vulkan driver leg for the four WGSL twins plus
  four fixes to PBR comments that wrongly claimed bit-for-bit parity. Mesa
  lavapipe 25.0.7-2~bpo12+1 installed into `build/lavapipe` by
  `scripts/install_lavapipe.sh` with no apt; ICD file `lvp25_icd.json`. Docs
  `docs/B10_SECOND_DRIVER.md`.
- **Gate**: `scripts/test_B10.sh` clean 10 checks / 0 fail (b1 diff=70 ulp_max=2
  hash 0x88BB11A8571A3334; b2 diff=0 0x53BAC6B07E3311BD; b4 diff=411
  ulp_max=84 rel_max=5.139e-6 0xC9BEEA3BBFF54A14; b5 diff=0
  0x9420DDE60E05DDF4). Bounds: b1 <=8 ULP, b2/b5 exact, b4 <=512 ULP and rel
  <=1e-4. `--sabotage` exit 1 (b4 diff=2920 ulp_max=14131 rel_max=1.147e-3).
  `test_B1.sh` 1/0, `test_B4.sh` 6/0.
- **Battery re-verified by Agent A on the merge**: `cargo test --release` 464
  lib + 195 bin pass, 2 ignored; `test_state_gate.sh` 90/90 + 9/9;
  `test_fp_rules.sh` PASS; `render_gate.sh --strict` ALL GREEN;
  `freeze_goldens.sh --check` 124 files zero drift.
- **NOT VERIFIED**: real GPU hardware. Only SwiftShader Vulkan and Mesa
  lavapipe 25 were run, and the B1/B4 numbers stay driver-specific.

## 2026-12-29 — D1b nested Lua function child symbols in lilac lsp (Agent-A)

- **What**: `compiler/src/lsp.rs` — AST-driven Lua function metadata
  (`lua_collect_metas`) gives every `FuncDef` one symbol with lexical parent:
  top-level/local/nested declarations, local closures, table and nested-table
  field functions, local-to-table-field aliases (one symbol, no duplicate),
  factories (named local child + `<anonymous>@line:col` inline return), kind
  12, declaration/keyword-to-matching-`end` ranges, token selection ranges.
  `lua_hover_value` resolves nested/local/table/module functions by symbol
  name; `lua_scope_locals` no longer overrides `local f = function` with an
  `unknown` local; completion skips anonymous placeholders. Old top-level
  symbols/ranges and all old gate assertions are unchanged.
- **Gate**: `LSP_GATE PASS=57 FAIL=0` (38 client assertions = old 30 + D1b 8);
  normal mode adds sabotage leg `nested_function_parent_link`
  (`SABOTAGE_LSP_NESTED_PARENT_LANDED` drops Lua parent links, builds, gate
  goes red); `--sabotage` proves old hover-type fault then the new nested
  parent fault, restores real source/binary, exits 107. Fixtures assert real
  front-end diagnostics for unsupported Lua subset shapes (`return add` /
  module `return module` -> `E_LUA_UNSUPPORTED_RETURN`; per-file caller ->
  `E_LUA_UNDEFINED`) without hiding them.
- **Battery**: `cargo test --release`; `test_state_gate.sh` 90/90 + 9/9;
  `test_fp_rules.sh`; `render_gate.sh --strict`; `freeze_goldens.sh --check`;
  `test_lsp.sh` clean + `--sabotage`; `test_D2a_lua_strings.sh`;
  `test_A7_interop.sh` — all green (see slice report for exact counts).
- **NOT VERIFIED**: markdown hovers, semantic tokens, real VS Code keyboard
  use; no editor UI session; Lua cross-file diagnostics remain per-file.

# F6c — direct dd ↔ Q32.32 conversions

- **Source surface**: two new builtins keep the existing raw-i64 Q32.32
  convention (no Q32.32 source type exists; F6b already logged that):
  `q32_to_dd(raw: i64) -> dd` (exact Q32.32 -> dd) and
  `q32_from_dd(x: dd) -> i64` (dd -> Q32.32, single-step truncation toward
  zero). Existing casts (`dd(i64)`, `i64(dd)`, `q32_*`) are unchanged; no old
  cart changes bits. `i64(1.5)` v54 rejection still passes.
- **Opcodes**: Lane A window next free values after F6b `0xFE23`:
  `DD_FROM_Q32 = 0xFE24` (65060) and `Q32_FROM_DD = 0xFE25` (65061), both
  `form = [none,none,none]`, `tier = all` in `spec/render_spec.toml`.
  `cargo build --release` regenerated Rust/Zig ids, registries, gates and host
  ABI; no generated file hand-edited. F5b id-74, F5c ids 75..80, F6
  0xFE20..0xFE23 pins unchanged (asserted).
- **Semantics / rounding**: Q32.32 -> dd splits raw magnitude into exact
  32-bit halves, scales lo by exact 2^-32, combines with exact twoSum; bit
  exact canonical for all raw i64 inputs (`i64::MIN` -> (-2^31,+0)), no f32 or
  i64 value intermediate. dd -> Q32.32 uses truncation toward zero (chosen
  to match F6b/F5c Q32.32 `q32_to_i64` and dd.toI64 truncation convention,
  not RNE): canon input, exact range check [-2^31, 2^31) (`-2^31` accepted ->
  i64 min, `+2^31` rejected), scale hi/lo by exact 2^32, split integer/fraction
  pieces, exact twoSum of fractional remainders, one floor/ceil adjustment
  from full hi+lo; never rounds hi alone or via f32.
- **Out-of-range policy**: conservative reject, no wrap/saturation.
  Compile-time out-of-range dd literals (and unary minus) fail with
  `q32_from_dd() out of range: dd must be in [-2147483648, 2147483648)
  (Q32.32 truncation range)`. Runtime non-literal/NaN/Inf/out-of-range dd
  returns null from `dd.toQ32`; VM and AOT bridge panic with
  `q32_from_dd: dd value out of Q32.32 range [-2147483648, 2147483648)`
  (VM runner rc=134), same shared leaf for C/LLVM.
- **Integration**: `ddmath.fromQ32/toQ32`, `f3_eval` oracle exports
  `f3_q32_to_dd/f3_dd_to_q32`, `core.zig` constants/opName, VM dispatch
  guarded by `DD_KERNELS`, bridge leaves `lila_dd_from_q32/lila_q32_from_dd`
  + header + export table, checker/codegen builtins, C old_stmt fallback
  snippets (no vreg, like DD_FMA), LLVM arms + declarations. LILA-SSA stays
  f32 by default; dd/Q32.32 remain explicit; shader boundary rounds to f32 as
  before.
- **Fixtures/gate**: `tests/dd/f6c_probe.lila` (12 corners),
  `tests/dd/f6c_oracle.lila` (20,000 cases x 3 dd lines + counter, state
  `acc`), `tests/dd/f6c_reject_{pos,neg,runtime}.lila`,
  `tests/dd/f6c_oracle.py`, `scripts/test_F6c_dd_fixed.sh`.
  Native oracle over 231,771 full-sign/range raw inputs (dense low range,
  power-of-two ±3, 32-bit-half patterns, 100k LCG) has raw_mismatches=0,
  noncanonical=0; 75,009 dd->Q32.32 fractional/boundary/reject cases have
  d2q_mismatches=0, reject_mismatches=0, lo_matters_cases=30,973 (>0).
  Compile-out-of-range literals rc=1 with clear message; runtime reject VM
  rc=134 with clear message; probe 12/12 corners 0 mismatches. Source oracle
  60,001 lines/run on VM, C interp+AOT, LLVM interp+AOT: 0 mismatches;
  run_diff `C:OK LLVM:OK PASS 1 FAIL 0`; Wasm fresh build runs the 20k cart
  with ABI hash `0x27BD8DBEC217ED0B` equal to VM. Wasm size with vs without
  F6c dispatch arms: 1,189,514 vs 1,188,627 B, delta +887 B; default
  DD_KERNELS=false engine Wasm before/after 1,180,816 -> 1,181,666 B (+850 B).
  `--sabotage` drops the lo term (`ls=0`), marker lands, native oracle reports
  mismatches=21,871 (raw_mismatches=20,034, d2q_mismatches=1,837), oracle rc=1,
  gate exits rc=1.
- **Gates**: `cargo test --release` 464 lib + 195 bin pass (2 ignored);
  `test_state_gate.sh` 90/90 hashes + 9/9 snapshots; `test_fp_rules.sh` PASS;
  `render_gate.sh --strict` ALL GREEN (8/8 tests, 26/26 mosaic);
  `freeze_goldens.sh --check` 124 files zero drift; `test_F6c_dd_fixed.sh`
  rc=0 and `--sabotage` rc=1.
- **NOT VERIFIED**: ARM64 execution; exhaustive 2^64 raw sweep (impossible;
  exact construction + 231,771 sweep instead); arbitrary non-canonical dd
  inputs for dd->Q32.32 (canon handled, not exhaustively fuzzed); separate
  AOT abort subprocess for out-of-range (VM leg executed; AOT uses same panic
  leaf); Wasm stdout (dd.print no-op, hash parity + execution only); no
  Q32.32 source type, no dd arrays/entity fields, no RNE mode added.

## 2026-12-29 — A9 fix stale test_export.sh Wasm pin; ignore .lilacache/ (Agent-A)

- **What**: `lila_engine/scripts/test_export.sh` pinned `web1/game.wasm` at
  1,081,610 B / `2d684f2f...` and failed on main. Two clean web exports into
  separate output dirs on main gave byte-identical `game.wasm`: 1,179,195 B,
  sha256 `dc634d66db3c60b236fefc604105822cef64f2a7f7ec460cf2d7c29ddcaf427e`,
  equal to tracked `web/lila.wasm`. Pin set to that measured value; the ok text
  drops the old "dead-feature pin honoured" phrase. No other check changed.
  Root `.gitignore` adds `.lilacache/` under `# local environment` (one line).
- **Decision**: update the stale pin with the measured value (Sanad approved).
  No other pin or assertion touched. Self-merge path used with a direct
  accepted-tree push to `main` because the shell has no push credential and
  `agent_accept.sh` requires a slice gate with a `--sabotage` leg (this slice
  adds no gate).
- **Gates**: `test_export.sh --checks-only` rc 0, `EXPORT GATE CHECKS: PASS=34
  FAIL=0`; `test_export.sh` full from `lila_engine/` rc 0, PASS=34 FAIL=0 and
  ALL GREEN (3 sabotage legs red: title leftover `{{TITLE}}` in
  web1/index.html, two --zip exports differ, cart_sha256 empty);
  `test_state_gate.sh` 90/90 hashes + 9/9 snapshots; `freeze_goldens.sh
  --check` 124 files, zero drift.
- **Known pre-existing issue (not touched)**: full `test_export.sh` invoked from
  the repo root as `bash lila_engine/scripts/test_export.sh` fails its three
  sabotage legs with rc=127 because line 271 runs `bash "$0"` after `cd
  "$ROOT"` (cwd becomes `lila_engine`, relative `$0` is not found). Running it
  from `lila_engine/` (or by absolute path) passes. Left unchanged per scope.
- **NOT VERIFIED**: nothing else; `.lilacache/` ignore checked with
  `git check-ignore -v` (`.gitignore:20:.lilacache/`).

## 2026-12-29 — A10 static hardware report page (Agent-A)

- **What**: `web/hardware.html` + `web/hardware.js` — a static page with no
  build step, no server and no external URL. It reports (1) `userAgent`,
  `platform`, `hardwareConcurrency`, `deviceMemory` when present, screen size,
  DPR and a device family label (Apple Silicon / Intel / ARM64 / something
  else) with guesses marked as guesses; (2) WebGPU adapter presence/null,
  fallback flag, vendor/architecture/device/description and the three top
  limits, plus WebGL2 renderer/vendor from `WEBGL2_debug_renderer_info` (plain
  RENDERER/VENDOR fallback when the extension is hidden); (3) one fixed cart
  `web/ui_kit.libyte` on `web/lila.wasm` for 120 frames with no input and no
  audio pull (same path as `scripts/wasm_diff.mjs` / runner `--state-hash-abi`),
  showing state hash, frame count, mean/median/worst ms, loaded Wasm size and
  PASS/FAIL in green/red against the pinned hash; (4) the full report JSON on
  the page and a copy-to-clipboard button. Pin: `0x864B4C62684CA0BC`
  (wasm_diff END and native runner agree). Layout is phone-readable at 390 px.
- **Gate**: new `scripts/test_hardware_page.sh` +
  `scripts/hardware_page_test.mjs`. Normal: **PASS=29 FAIL=0** (9 static/pin/
  preflight + 20 Playwright checks in headless Chromium from a local static
  server). `--sabotage`: rewrites the served pin to
  `0x864B4C62684CA0BD`, marker `SABOTAGE pin broken` lands, page renders FAIL
  in red (`rgb(239, 68, 68)`), measured hash stays `0x864B4C62684CA0BC`,
  harness PASS=6 FAIL=0, gate exits 1 (`SABOTAGE OK`). Playwright preflight
  OK (`build/playwright/node_modules/playwright`).
- **Cloud machine report** (headless Chromium 161 on Linux x86_64, no GPU):
  cores=4, deviceMemory=16 GB, screen=390x844 at DPR 2 (Playwright test
  viewport, not physical screen), kind="Intel / AMD x86-64 (guess)";
  `navigator.gpu` present but `requestAdapter()` returned null (no adapter,
  fallback flag unknown); WebGL2 available, `WEBGL2_debug_renderer_info`
  missing, plain strings renderer="WebKit WebGL", vendor="WebKit";
  cart hash `0x864B4C62684CA0BC` PASS green, mean 0.313 ms, median 0.200 ms,
  worst 6.300 ms (frame 1), Wasm 1,179,195 B, cart 4,450 B; JSON 3,222 chars;
  clipboard copy verified; no horizontal overflow at 390 px.
- **Decision**: cart `web/ui_kit.libyte` and 120 frames chosen (cart already in
  `web/`, fast on a phone, deterministic; pin matches wasm_diff + native
  runner). Gate sources optional `$HOME/.lila_browser_env` (fontconfig +
  Chromium libs) like the other browser gates.
- **NOT VERIFIED**: real Mac / iPhone / Safari hardware strings and
  `deviceMemory` behaviour; WebGPU adapter or fallback info on a real GPU;
  iOS Safari clipboard permission path (page has a fallback copy command);
  the Vercel deployment itself.

## 2026-12-30 — A11 generic live browser bridge for the rebuilt transpiled cart (Agent-A)

- **Goal (Sanad correction)**: the real transpiled Turbo Rush cart built from
  the untouched `demo/turbo_rush/turbo_rush_source.html` by
  `scripts/build_transpiled_turbo.sh` must play in a real browser through a
  generic bridge. No game ids/text/layout/colours/sounds in the host; the
  source HTML is untouched and the source pin
  `b331a246c15f4bc316c4de04b0b63d3eb7fca8d5605aa6e6761b804be659b396` is unchanged.
- **Transpiler/runtime fixes found by making the rebuilt cart render live**:
  1. `runtime/src/dom_js.zig` `truthy()` treated builtin function values
     (`window.AudioContext`, `window.webkitAudioContext`) as falsy (NaN bits), so
     the program's `const Ctor = window.AudioContext || ...; if (!Ctor) return;`
     exited before creating audio. Builtins are now truthy and `typeof` reports
     `"function"`; real oscillators/filters/gains then start on the first gesture.
  2. `scripts/js_front.mjs` emitted LILA unary minus on f64 (`f32((-1.0d))`,
     `f32((-((...))))`) for Q-promoted expressions; LILA evaluated those to NaN,
     which poisoned the projection/view matrices (index 11 = NaN) so the GL scene
     drew nothing. Fixed in `qexpr(UnaryExpression)` to keep f64 negation
     equivalent: `(0.0d - x)`. Rebuilt cart now renders the real 3D scene.
  3. `scripts/js_front.mjs` RENDER_PROPS adds `overflow-x overflow-y
     overscroll-behavior pointer-events touch-action user-select cursor` so the
     original CSS overlay/popup rules reach the runtime DOM.
- **Runtime live bridge (GLREAL build only)**: added exports
  `lila_js_live_viewport`, `lila_js_host_click_handle`,
  `lila_js_host_pointer_handle`, `lila_js_host_set_value`,
  `lila_js_dom_snapshot_build/ptr/len`, `lila_js_audio_enable/log_count/log_ptr/log_clear`
  in `runtime/src/wasm_domjs.zig`; `runtime/src/dom_js.zig` builds the live DOM
  snapshot (CSS + element/`#text` DFS tree) and a fixed-size audio event log.
- **Generic host bridge (`web/js_cart.html`, `?live=1&gl=real`)**:
  mirrors emitted DOM nodes/CSS into real HTML over the real WebGL canvas,
  resizes the backing store to `innerWidth * devicePixelRatio`, runs on real
  `requestAnimationFrame` via `lila_js_clock_set_next`, drains the runtime audio
  log to real `window.AudioContext` nodes/params, and dispatches real pointer,
  touch and key events to the program's own listeners. No game-specific code.
- **Legacy pins kept untouched**: the old fixed-step/fixed-size `turbo_rush/`
  cart (`turbo_rush_html.libyte` sha `0c6058ae…`, `.lila` `fd4d2404…`) and
  tracked `web/lila_domjs.wasm` (`fc9fc5e7…`) stay as pinned by old gates.
  Rebuilt artifacts live at `web/turbo_rush_html.lila` (1,375,363 B, sha
  `1002e743…`) and `web/turbo_rush_html.libyte` (542,435 B, sha `a7c616e7…`),
  installed through AOT from `web/lila_domjs_glreal.wasm` (6,507,356 B, sha
  `1e91ab4a…`; tracked because Vercel serves tracked files on main).
- **Gate**: new `scripts/test_a11.sh` + `scripts/a11_live_test.mjs`. Normal in
  headless Chromium (640x480, DPR 2): **PASS=20 FAIL=0** — cart identity/AOT,
  1280x960 backing store, 41 leaf DOM ids equal runtime DOM text, CSS 131 rules,
  WebGL 1.0 scene (calls, distinct pixels), WebAudio running with created
  nodes/events after click, rAF variable dt, touch left/boost, Escape pause/resume.
  `--sabotage`: served viewport clamp broken, named `FAIL: canvas backing store
  equals innerWidth * devicePixelRatio`, harness rc=1, gate `SABOTAGE OK` rc=1.
- **Vercel**: `web/vercel.json` rewrites `/` to the live bridge page with the
  rebuilt cart and tracked glreal wasm. Root `.gitignore` no longer ignores
  `lila_engine/web/lila_domjs_glreal.wasm`.

## 2026-12-30 — A11 review fixes (live page parity)
- **Defect 1 fixed (lost heading word `TURBO`)**: `runtime/src/dom_js.zig` `snapNode`
  now emits a synthetic `#text` child (unique high-bit handle) ahead of real element
  children whenever an element has non-empty own text plus child elements, so plain
  text next to children reaches the live DOM mirror. New read-only runtime export
  `lila_js_dom_text_selector` returns recursive program DOM text for a selector;
  `scripts/a11_live_test.mjs` checks live `#menu .title` text equals program heading
  text (`TURBORUSH!`, contains `TURBO` and `RUSH!`).
- **Defect 2 fixed (start-screen rhythm / rules text)**: generic `RENDER_PROPS` in
  `scripts/js_front.mjs` adds `box-sizing` and `font-style`; viewport units
  (`vw/vh/vmin/vmax`) and `clamp()` are kept for the live browser (runtime `parseLen`
  still resolves them against 512x384); unresolved `var(--x)` is preserved so inline
  `--m` drives the BOOST conic fill; `<br>` becomes a newline in the element text and
  the host mirror renders newline text nodes with `white-space:pre-line` so rules
  lines break correctly; external `<link rel="stylesheet">` URLs are carried as
  `@import` rules so the live page loads the same Google fonts. `#menu .title` at
  820x639 is now `90.2px` (matches original), `.title em` is upright, all boxes are
  `border-box`, `.controls-hint` is `500x141` (matches original); title/tag/plate/
  garage/start widths match the original within 1px, vertical positions within 8px.
- **BOOST ring answer**: the gray ring was a **missing fill**, not an empty meter.
  `substVars` replaced unresolved `var(--m)` with `''`, producing an invalid
  `conic-gradient(... calc(*3.6deg) ...)`; now the computed background is
  `conic-gradient(rgb(255, 210, 63) 148.32deg, rgba(255,255,255,0.4) 0deg)` in play
  (gate check added). No layout property remains unsupported for this screen.
- **Artifacts**: rebuilt `web/turbo_rush_html.lila` (1,376,816 B, sha `e39c35bd…`),
  `web/turbo_rush_html.libyte` (543,042 B, sha `e960592f…`), tracked
  `web/lila_domjs_glreal.wasm` (6,511,042 B, sha `c37a9e3f…`); source pin and legacy
  `turbo_rush/` + `web/lila_domjs.wasm` untouched.
- **Battery (this slice)**: `cargo test --release` 464 passed + 195 passed (2 ignored),
  0 failed; `test_state_gate.sh` 90/90 hashes and 9/9 snapshots; `test_fp_rules.sh`
  PASS; `render_gate.sh --strict` ALL GREEN; `freeze_goldens.sh --check` 124 files
  zero drift; `test_export.sh --checks-only` PASS=34 FAIL=0; `test_a11.sh`
  **PASS=24 FAIL=0**; `test_a11.sh --sabotage` **PASS=23 FAIL=1**, rc=1, named
  `canvas backing store equals innerWidth * devicePixelRatio`.

# Slice A12.1 — Turbo Rush JS construct inventory + Rust parse stage (2026-12-30)

- New programme replaces scripts/js_front.mjs for Turbo Rush with a Rust front
  end under compiler/src/front/ that lowers to verified LILA-SSA. Old pipeline,
  carts (turbo_rush/* and web/turbo_rush_html.*), source HTML pin and goldens
  are untouched. Source pin b331a246… still 175,236 B.
- scripts/js_construct_inventory.mjs: Acorn 8.18.0 inventory of the inline
  146,290 B / 3,301-line script. Committed docs/TURBO_RUSH_JS_CONSTRUCTS.md
  (274 top-level items = 78 function declarations + 196 statements; 191
  functions = 78 decl + 33 expr + 80 arrow; 32 nested, 19 closures; 60 object
  literals / 271 Property; 255 array literals; 11 regex; 16 try + 16 catch +
  1 throw; 41 for-of; 3 templates with 0 substitutions; 0 classes/switch/
  labels/for-in/this/optional-chain/nullish/getters/setters; 48 new; host
  touches document 26, window 2, localStorage 17, performance 1, Math 147;
  1 WebGL getContext('webgl'), 0 canvas 2D; 21,511 Acorn nodes over 39 types).
- Baseline (pre-slice release binary, LILAC_FORCE_GENERAL_TS=1, Node fallback
  disabled): whole script rejected at lexer line 1906:47 on first regex `\s+`.
  Per top-level item probe (274): 44 accepted (43 var decl + 1 expr stmt),
  230 rejected (78/78 functions, 152/196 statements). Named rejects: string
  values 10, object literal 27, leading-dot float/syntax 25, null/undefined 18,
  try 11, template 3, destructuring 2, unary keyword 2, throw 1, Math.random 1,
  regex lexer 4, async arrow parse 2, lowering 124 (mostly unknown globals).
  Baseline table kept in docs/TURBO_RUSH_SSA_FRONTEND.md.
- New compiler/src/front/js_parse.rs + `lilac js-parse`: real lexer/parser
  retaining every node; added regex literals with division context, object
  literals/methods/shorthand, try/catch/finally/throw, for-of + destructuring
  (declarations/loops/assignment), spread, async/await, void/typeof/delete/~,
  in/instanceof, leading-dot/exponent/separator numbers, template literals
  (no subst; `${}` is E_JS_TEMPLATE_SUBST). Unsupported constructs return loud
  named E_JS_* rejections (class, switch, labeled, for-in, optional chaining,
  nullish, accessors, rest/default params, computed keys, object spread).
  No skipping: parse report prints top items/functions/statements/skipped and
  every Acorn node-type count.
- Measured after slice: 274/274 top-level items (78/78 functions, 196/196
  statements), skipped=0, 39/39 Acorn node types exact (21,511/21,511 nodes).
  Lowering to LILA-SSA is next slice; compiler verifies module via
  lila_ssa::lower_program/verify/codegen::gen_ssa.
- Gate scripts/test_a12_1.sh: PASS=20 FAIL=0. --sabotage (LILA_A12_SABOTAGE=1
  drops last top-level statement): marker A12_SABOTAGE_LANDED, rc=1, named
  FAIL: top-level statements 195 != 196 (+ skipped 1, node mismatches).
- Full battery: cargo test --release 466 lib + 195 bin pass (2 ignored);
  test_state_gate.sh 90/90 + 9/9; test_fp_rules.sh PASS; render_gate.sh
  --strict ALL GREEN; freeze_goldens.sh --check 124 zero drift;
  test_export.sh --checks-only PASS=34 FAIL=0; test_a11.sh PASS=24 FAIL=0;
  test_front_ts.sh PASS. No golden changed, no existing gate edited.
- Live page browser check (820x639, headless Chromium): heading TURBORUSH!,
  gold boost conic fill, no page errors confirmed 13313d5 fixes; visible
  remaining deltas vs local source page: name input shows baked "COMPARE"
  instead of placeholder TURBO/TYPE NAME (from --seed-name "COMPARE" in
  scripts/build_transpiled_turbo.sh, predates 13313d5), mode-row text 13px vs
  16px (host body font leak), missing spaces around emoji text nodes, title
  ~20px wider, content ~8px lower (overlay 946 vs 936 px). Not caused by
  13313d5 (it only fixed heading text/CSS mirroring); remaining items are old
  js_front/cart-build/host-bridge gaps this new Rust pipeline replaces.

## Slice A12.2 (2026-12-30) — whole-script Turbo Rush JS lowering to verified LILA-SSA + VDG

- Added `compiler/src/front/js_parse/lower.rs` and `lilac js-lower`: whole
  extracted script lowers to ordinary LILA and goes through the production
  parser, `lila_ssa::lower_program`, `lila_ssa::verify`, `codegen::gen_ssa`.
  No `scripts/js_front.mjs`, no `dom_js`/`DOM_OP` shim, no verbatim fallback.
  Measured: 78/78 top functions, 196/196 top statements, 191 JS functions,
  2,453 JS statements, skipped 0, LILA 25,356 lines, SSA 319 fns / 8,859
  blocks / 61,385 insts, `ssa_f64_ops=0`, verify OK, gen_ssa OK.
- Added dedicated f32 trig builtins `f32_sin`/`f32_cos` for the new lowering
  (checker, SSA typing, gen_ssa -> f32 math ops); old `fsin`/`fcos` behavior
  and old pipeline SSA counts are unchanged. f32 default; no f64 emitted.
- VDG whole module `--strict --per-function` (`lila_dsl` left vs `js_html5`
  page right): 319 functions, 8,859 blocks, 61,385 insts; Tier1 PROVED
  108/108 (observables 108, unsupported 6,620); Tier2 ISOMORPHIC 2,075/2,075
  (f32=2,075 f64=0 q32=0); Tier3 order matched 2,297/2,297; mismatches=0,
  unproved=0, mappings=0; all 319 per-function rows clean.
- Added `scripts/test_a12_2.sh`: normal PASS=26 FAIL=0; `--sabotage` reverses
  `__js_mod` float operand, VDG exits 3 with tier2 divergent=1 and per-function
  `__js_mod` mismatch, gate exits 1 after catching it.
- Full battery: cargo test --release 466 lib + 195 bin pass; state gate,
  fp rules, render gate --strict, freeze_goldens --check 124 zero drift,
  test_export --checks-only 34/0, test_a11 PASS=24/0 (with browser env),
  test_a12_1 PASS=20/0 all green. `test_vdg_gate.sh` remains untouched and
  fails only its pre-existing Turbo Rush value pin (`insts` 243155/244271,
  `effects_total` 20299 from E9) because A11 changed `scripts/js_front.mjs`
  HTML/CSS lowering; current old-pipeline values are 243702/244818 and 20486,
  pair is 707/707, 2811/2811, 20486/20486, 0 mismatches. Not caused by A12.2.

## Slice E10.1 — bounded e-graph in the VDG Tier-1 path (2026-12-30)

- `compiler/src/opt/vdg.rs`: Tier-1 observable roots now enter one EGGCORE
  e-graph per observable at the exact width, saturate under hard caps, and are
  counted `egraph_proved` only on e-class equality. Any cap marks the observable
  `egraph_capped` and falls back to the existing VDP/VDP-bounded judge; capped
  unproved roots get an `EGRAPH-CAPPED` mapping reason. Added `EgDomain` guard
  rejecting f32/f64/Q24.8 before rule compilation (int/bool only), sound E10
  rules (distributivity, shift and multiply/divide identities, select and mask
  normalization), and report fields `egraph_proved`, `egraph_capped`,
  `vdp_proved`, `vdp_bounded`, `refuted`, `inconclusive`, `rules_applied` per
  proved root (JSON and text). `equiv.rs` float rule untouched.
- `tools/omniopt/soul/src/eggcore.rs`: additive `saturate_bounded(deadline,
  max_iters, max_nodes)` and `rule_applications` counter; old `saturate()` path
  behavior unchanged. Caps: 6 iterations, 512 e-nodes, 10 ms/observable,
  5000 ms/module compare.
- New fixtures `tests/e10/egraph_{a,b}.lila` (3 shape-different integer roots)
  and `tests/e10/float_{a,b}.lila`; new gate `scripts/test_e10_1.sh`.
- Measured:
  - Turbo Rush real pair (lowered cart `.lila` vs
    `demo/turbo_rush/turbo_rush_source.html`, `lila_dsl` vs `js_html5`):
    Tier1 **103/103 proved**, egraph_proved=103, egraph_capped=0, vdp_proved=0,
    vdp_bounded=0, refuted=0, inconclusive=0, mismatches=0, unproved=0; rules
    per root 0 because the 103 roots are structurally identical. The brief's
    108/108 is the older A12.2 number; A12.3 host typing changed it and
    `scripts/test_a12_2.sh` already pins 103.
  - e10 rule fixture: **3/3** egraph_proved, vdp_proved=0, capped=0,
    rules_applied 6/7/8; mismatches=0, unproved=0.
  - huge 600-term balanced expression (wrong right side): egraph_capped=1,
    egraph_proved=0, node budget 512 hit after 4 iterations, VDP fallback
    refuted, mapping reason `EGRAPH-CAPPED: node budget 512 exceeded after 4
    iterations (nodes=512); REFUTED width=32`.
  - float fixture: egraph_proved=0, tier2 divergent=4 (f32=4). Unit test
    rejects f32/f64/Q24.8 roots.
  - `scripts/test_e10_1.sh`: normal PASS=10 FAIL=0; `--sabotage` corrupts root
    `update@b0.store5`, VDG exits 3 reporting mismatches=1 refuted=1 and names
    that root REFUTED; gate exits 1.
- Battery: `cargo test --release` 469 lib + 195 bin pass (2 ignored) with an
  isolated `TMPDIR` (plain `/tmp` had foreign-user collisions on
  `/tmp/lila_v23_interop` and include temp dirs, unrelated to this slice);
  `test_state_gate.sh` 90/90 hashes + 9/9 snapshots; `test_fp_rules.sh` PASS;
  `render_gate.sh --strict` 26/26 ALL GREEN; `freeze_goldens.sh --check` 124
  files zero drift; `test_export.sh --checks-only` 34/0 with isolated TMPDIR;
  `test_vdg_gate.sh` untouched and still FAIL=1 on its known stale Turbo Rush
  value pins (E9 243155/244271 insts, 20299 effects), all other 21 checks PASS
  (including Tier1 algebra, Star Catcher, Lua runtime, all 3 sabotage legs).
- Honest limits: e-graph rules are a fixed subset (no constant folding, no
  signed div by power-of-two, no div-by-zero/INT_MIN rules); select rules are
  unit-tested at EGGCORE node level only because LILA-SSA has no select
  instruction; capped roots may still be proved by VDP fallback (counted
  vdp_proved, never egraph_proved); `rules_applied` is a per-root count, not
  per-rule-name breakdown; per-module wall deadline is per `compare()` call.
  No golden, web cart, generated file, or existing gate script was changed.

## Slice E10.2 — static VDG auto-repair loop (2026-12-30)

- `opt/vdg.rs`: added `AutoRepair`, `AutoRepairOutcome`,
  `MAX_AUTO_REPAIR_PASSES = 3`, and `auto_repair_modules(pre, post, max)`.
  Each pass lifts verbatim `pre` and candidate `post` fresh, compares Tier 1,
  reverts only the owning function of the first REFUTED root via the E2
  primitive `opt::equiv::restore_verbatim`, and re-verifies from scratch.
  Repaired roots must be in the final PROVED set; surviving refutes after pass
  3 return an error naming every root and witness. REFUTED mappings now keep
  the VDP replay witness (`input=[...] original=... optimised=...`).
  `TierReport.int_proved_nodes` tracks proved root ids. Added JSON/text
  `auto_repairs`, `auto_repairs_total` fields.
- `opt/equiv.rs`: factored the E2 restore into `restore_verbatim` and reused
  it; E2 behavior unchanged.
- `lib.rs`: `BuildReport` gains `auto_repairs` and `auto_repairs_total`;
  `print_build_report` prints the exact `[auto-healed] reverted 'name' to
  verbatim SSA after tier1 witness at root` lines and `auto_repairs_total=N`;
  browser compiler JSON adds both fields. Build loop is opt-in via
  `LILA_E10_2_BUILD_REPAIR=1` because pre/post optimized Turbo CFG produces 26
  false branch-condition refutes under whole-module VDG; default builds remain
  byte-identical and keep E2 auto-repair only.
- `main.rs`: `lilac vdg --repair` opt-in repair mode; default report-only path
  unchanged so existing gates stay intact. `LILA_E10_2_SABOTAGE=no-revert`
  makes the revert a no-op for the gate sabotage leg.
- New fixtures `tests/e10/repair_green_{a,b}.lila`, `repair_{a,b}.lila`,
  `repair_cap_{a,b}.lila`, `repair_build.lila`; new gate
  `scripts/test_e10_2.sh`.
- Measured:
  - green pair `x*(x+1)` vs `x*x+x`: Tier1 1/1 proved by e-graph,
    auto_repairs_total=0, exit 0; `lilac build` green cart exit 0,
    auto_repairs_total=0, no `[auto-healed]` line.
  - repairable pair `x*(x+1)` vs `x*(x-1)`: exit 0, exactly 1 repair
    (name update, root update@b0.store5, tier tier1, pass 1, witness
    input=[1] original=2 optimised=0), re-verified PROVED 1/1, mismatches 0,
    unproved 0; exact `[auto-healed]` line once.
  - cap fixture 4 refuted functions: exits 3 after exactly 3 `[auto-healed]`
    lines, names surviving `r4@b0.store3` with witness.
  - opt-in build leg (`LILA_E10_2_BUILD_REPAIR=1 LILA_SABOTAGE_FOLD=1` on
    repair_build.lila `x+(2+3)`): exits 0, one `[auto-healed]` line for
    update@b0.store5, `auto_repairs_total=1`; E2 summary shows no REFUTED after.
  - real Turbo Rush pair with `--repair`: exit 0, auto_repairs_total=0, Tier1
    103/103 proved, egraph_proved=103, egraph_capped=0, vdp_proved=0,
    vdp_bounded=0, refuted=0, mismatches=0, unproved=0.
  - `test_e10_2.sh`: normal PASS=11 FAIL=0; `--sabotage` (no-revert) VDG rc=3
    after 3 passes naming surviving update@b0.store5 with witness; gate exits 1.
  - unit test `e10_2_repair_cap_exactly_three_and_passes_start_at_one`: pass
    (3 functions repaired with pass 1,2,3; 4th function errors with exactly 3
    `[auto-healed]` lines and names f4@b0.ret).
- Battery: cargo test --release 470 lib + 195 bin pass (2 ignored) with
  isolated TMPDIR; state gate 90/90 hashes + 9/9 snapshots; fp rules PASS;
  render gate --strict ALL GREEN; freeze goldens 124 files zero drift; export
  checks PASS=34 FAIL=0; test_e10_1 normal PASS=10 FAIL=0 and --sabotage rc=1
  (VDG rc=3 mismatches=1 refuted=1 egraph_proved=2, root
  update@b0.store5 named REFUTED with witness); test_vdg_gate untouched
  PASS=21 FAIL=1 on its known stale Turbo Rush value pin.
- Honest limits: Tier-1 only; whole-function revert; max 3 functions per
  module run; cannot repair pre-existing verbatim bugs, Tier2 float/Q32
  divergence, or Tier3 effect order; no code synthesis; default builds do not
  run the VDG loop unless `LILA_E10_2_BUILD_REPAIR=1` (reason above).

## Slice E10.2b — stable branch-condition origin keys (2026-12-30)

### Before state on main 881b0da (reproduced)

- Turbo Rush build with the loop on (`LILA_JS_JSRT=0 LILA_E10_2_BUILD_REPAIR=1`
  on the js-lowered cart) exits 1. First pre/post compare reports **34**
  refuted Tier-1 branch conditions; the loop reverts `__jsf_0`, `__jsf_12`
  and `__jsf_173` on false alarms after passes 1..3, then fails with **26**
  surviving refuted observables (the 26 measured before). All 34 are false
  alarms: 31 from DFE call-index drift in leaf keys, 3 from dead-block
  renumbering in leaf keys; none is a real semantic difference. Exact list
  (original root -> post root; original key is the root named on the left):
  1. `__jsf_0@b0.cond` -> `__jsf_0@b0.cond`: DFE call-index drift (`call11->call10`)
  2. `__jsf_12@b23.cond` -> `__jsf_12@b23.cond`: DFE call-index drift (`call13->call12`)
  3. `__jsf_12@b27.cond` -> `__jsf_12@b27.cond`: DFE call-index drift (`call13->call12`)
  4. `__jsf_12@b33.cond` -> `__jsf_12@b33.cond`: DFE call-index drift (`call13->call12`)
  5. `__jsf_12@b47.cond` -> `__jsf_12@b47.cond`: DFE call-index drift (`call13->call12`)
  6. `__jsf_12@b51.cond` -> `__jsf_12@b51.cond`: DFE call-index drift (`call13->call12`)
  7. `__jsf_12@b57.cond` -> `__jsf_12@b57.cond`: DFE call-index drift (`call13->call12`)
  8. `__jsf_173@b0.cond` -> `__jsf_173@b0.cond`: DFE call-index drift (`call68->call46`)
  9. `__jsf_27@b40.cond` -> `__jsf_27@b40.cond`: DFE call-index drift (`call11->call10,call13->call12`)
  10. `__jsf_29@b10.cond` -> `__jsf_29@b10.cond`: DFE call-index drift (`call11->call10`)
  11. `__jsf_31@b10.cond` -> `__jsf_31@b10.cond`: DFE call-index drift (`call11->call10,call13->call12`)
  12. `__jsf_31@b40.cond` -> `__jsf_31@b40.cond`: DFE call-index drift (`call11->call10`)
  13. `__jsf_44@b1.cond` -> `__jsf_44@b1.cond`: DFE call-index drift (`call11->call10`)
  14. `__jsf_44@b17.cond` -> `__jsf_44@b17.cond`: DFE call-index drift (`call11->call10`)
  15. `__jsf_47@b18.cond` -> `__jsf_47@b18.cond`: DFE call-index drift (`call11->call10`)
  16. `__jsf_47@b25.cond` -> `__jsf_47@b25.cond`: DFE call-index drift (`call11->call10`)
  17. `__jsf_63@b13.cond` -> `__jsf_63@b10.cond`: block-id drift in leaf labels (`left=(call2:b13.r72 sge call2:b13.r75)`, `right=(call2:b10.r72 sge call2:b10.r75)`)
  18. `__jsf_63@b19.cond` -> `__jsf_63@b16.cond`: block-id drift in leaf labels (`left=(call2:b19.r85 sge call2:b19.r88)`, `right=(call2:b16.r85 sge call2:b16.r88)`)
  19. `__jsf_63@b30.cond` -> `__jsf_63@b27.cond`: block-id drift in leaf labels (`left=(call2:b30.r109 sge call2:b30.r112)`, `right=(call2:b27.r109 sge call2:b27.r112)`)
  20. `__jsf_64@b2.cond` -> `__jsf_64@b2.cond`: DFE call-index drift (`call11->call10`)
  21. `__jsf_66@b2.cond` -> `__jsf_66@b2.cond`: DFE call-index drift (`call11->call10`)
  22. `__jsf_66@b69.cond` -> `__jsf_66@b69.cond`: DFE call-index drift (`call11->call10`)
  23. `__jsf_71@b112.cond` -> `__jsf_71@b112.cond`: DFE call-index drift (`call11->call10`)
  24. `__jsf_73_c0@b145.cond` -> `__jsf_73_c0@b145.cond`: DFE call-index drift (`call11->call10`)
  25. `__jsf_73_c2@b30.cond` -> `__jsf_73_c2@b30.cond`: DFE call-index drift (`call11->call10`)
  26. `__jsf_73_c3@b30.cond` -> `__jsf_73_c3@b30.cond`: DFE call-index drift (`call11->call10`)
  27. `__jsf_73_c3@b155.cond` -> `__jsf_73_c3@b155.cond`: DFE call-index drift (`call11->call10`)
  28. `__jsf_73_c3@b528.cond` -> `__jsf_73_c3@b528.cond`: DFE call-index drift (`call11->call10`)
  29. `__jsf_73_c4@b96.cond` -> `__jsf_73_c4@b96.cond`: DFE call-index drift (`call11->call10`)
  30. `__jsf_76_c2@b113.cond` -> `__jsf_76_c2@b113.cond`: DFE call-index drift (`call11->call10`)
  31. `__jsf_86@b0.cond` -> `__jsf_86@b0.cond`: DFE call-index drift (`call11->call10`)
  32. `__jsf_97@b0.cond` -> `__jsf_97@b0.cond`: DFE call-index drift (`call11->call10,call13->call12`)
  33. `__jsf_98@b0.cond` -> `__jsf_98@b0.cond`: DFE call-index drift (`call11->call10,call13->call12`)
  34. `__jsf_99@b0.cond` -> `__jsf_99@b0.cond`: DFE call-index drift (`call11->call10,call13->call12`)
  Entries 1-8 are the false repairs in passes 1..3 (`__jsf_0`, `__jsf_12`
  six sites, `__jsf_173`); entries 9-34 are the 26 surviving refutes.

### Root cause and fix

- Call leaf keys included `fn_idx` (`call11`), which DFE compacts to `call10`
  when a dead function before the callee is removed. Call leaves now use the
  callee function name and defining register (`call:<name>:r<reg>`). All
  shared-value leaves now use the defining SSA register (`r<reg>`), not
  `:b<block>.r<reg>`; DCE/dead-block cleanup does not renumber registers.
- Branch-condition observables used `(0, obs_idx)` over block order and block
  key `b<id>.cond`. `VdgFunction.int_observables` now matches on origin strings:
  branches use `cond:<fn>:r<cond>:then=<anchor>:else=<anchor>`, where anchors
  identify the guarded continuations from store/array-store destination
  registers, successor condition registers, return registers, or unconditional
  edge follow-through, never block ids/names/order. Display root keys for
  branches are stable (`<fn>@cond:r<cond>:then=...:else=...`). Store/return
  observables keep ordinal pairing (`ord#N`, counting only stores/returns) so
  independent-frontend pairs still align; branches do not consume that ordinal.
- Anti-false-negative fixture `tests/e10/repair_branch_{a,b}.lila` (`x==3` vs
  `x==4`): report-only VDG exits 3 with Tier1 0/1 proved, 1 refuted, mapping
  `update@cond:r2:then=store:r4:else=store:r6`, witness `input=[3] original=1
  optimised=0`. Sabotage env `LILA_E10_2B_SABOTAGE=operator-only` matches by
  operator shape only; the fixture slips through as PROVED 1/1, marker prints,
  and `scripts/test_e10_2b.sh --sabotage` exits 1.
- VDP fix: the fixture exposed an existing unsound affine proof in
  `tools/omniopt/rust/crates/omniopt-vdp/src/lib.rs`; `affine_norm` evaluated
  `x==3` and `x==4` at probes 0/1 and normalized both to constant 0. `affine_norm`
  now rejects subtrees containing `Icmp`/`Select`; they go through congruence or
  exhaustive/witness checking, so genuine condition differences refute.
- `lib.rs` adds `auto_vdg_tier1_total/proved/refuted` to `BuildReport` and
  prints `auto_vdg_tier1_proved=P auto_vdg_tier1_total=T auto_vdg_refuted=R`;
  loop remains opt-in via `LILA_E10_2_BUILD_REPAIR=1` (not flipped default).
- New files: `tests/e10/repair_branch_{a,b}.lila`, `scripts/test_e10_2b.sh`.
  `scripts/test_vdg_gate.sh`, existing gate pins, goldens, web carts and
  generated files were not edited.

### After (measured on this tree)

- Turbo build loop on, DFE off (whole module, 103 observables): exit 0,
  `auto_repairs_total=0`, `auto_vdg_tier1_proved=103 auto_vdg_tier1_total=103
  auto_vdg_refuted=0`, no `[auto-healed]` line.
- Default DFE Turbo build loop on: exit 0, `auto_repairs_total=0`, 0 refuted,
  `auto_vdg_tier1_proved=100 auto_vdg_tier1_total=100` (22 unreachable functions
  removed by DFE held 3 observables), no `[auto-healed]` line.
- Real Turbo Rush pair with `--repair`: exit 0, `auto_repairs_total=0`, Tier1
  **103/103 proved**, `egraph_proved=103`, refuted=0, mismatches=0, unproved=0.
- Genuine branch fixture normal: exit 3, Tier1 0/1 proved, 1 refuted, mapping
  named with witness; sabotage: exit 0 with 1/1 PROVED and landed marker, gate
  exits 1.
- `scripts/test_e10_2b.sh`: normal **PASS=8 FAIL=0**; `--sabotage` rc=1.
- Unit test `e10_2b_branch_origin_key_stable_and_genuine_diff_refuted`: key
  equal across block renumber 0 vs 100; `x==3` vs `x==4` refuted by name.
- Default build byte-identical: `freeze_goldens.sh --check` **124 files, zero
  drift**; state gate 90/90 hashes + 9/9 snapshots.
- What comparison still cannot see: branch keys use SSA register identity and
  guarded-continuation anchors, not source AST/line ids, so two independent
  frontends must produce the same SSA register layout for branch keys to match;
  store/return pairing remains ordinal and would drift if a future pass
  reorders/removes stores or returns; the SSA optimizer currently has no
  if-conversion, select formation, block merging or loop rotation, so anchors
  are proven stable for DFE, DCE, branch folding and dead-block removal only;
  and pair `--repair` can revert a whole function to the left file, so
  cross-file genuine differences must be checked report-only.
- Battery: `cargo test --release` 471 lib + 195 bin pass (2 ignored);
  `test_state_gate.sh` 90/90 hashes + 9/9 snapshots; `test_fp_rules.sh` PASS;
  `render_gate.sh --strict` ALL GREEN; `freeze_goldens.sh --check` 124 files
  zero drift; `test_export.sh --checks-only` PASS=34 FAIL=0;
  `test_vdg_gate.sh` PASS=21 FAIL=1 (known stale Turbo Rush report pin only:
  expects insts 243155/effects 20299 vs generated 243702/20486; Tier1 pair
  707/707 proved); `test_e10_1.sh` normal PASS=10 FAIL=0 and `--sabotage` rc=1
  (VDG rc=3 refuted=1 root update@b0.store5 with witness); `test_e10_2.sh`
  normal PASS=11 FAIL=0 and `--sabotage` rc=1 (VDG rc=3 after 3 passes,
  survivor update@b0.store5 named); `test_e10_2b.sh` normal PASS=8 FAIL=0 and
  `--sabotage` rc=1 (fixture slips through PROVED 1/1, gate exits 1).

## Slice E10.2c — flips the static VDG repair loop ON by default (2026-12-30)

- `compiler/src/lib.rs`: the E10.2 build loop now runs by default. The env var
  is an opt-out: `LILA_E10_2_BUILD_REPAIR=0` (case-insensitive `false`, `no`,
  `off` also accepted) skips the whole-module VDG compare; unset or `1` runs
  it. The pair verifier (`lilac vdg --repair`) is unchanged.
- New fixture `tests/e10/repair_build_cap.lila`: four functions f1..f4 reached
  from update, each with a foldable integer expression; with test-only
  `LILA_SABOTAGE_FOLD=1` all four refute, so the default build repairs f1..f3
  and fails after the 3-pass cap naming surviving f4@b0.store5.
- New gate `scripts/test_e10_2c.sh` (normal PASS=7 FAIL=0): default Turbo build
  (no env) reports Tier1 100/100 proved, 0 refuted, auto_repairs_total=0, no
  `[auto-healed]`, and is byte-identical (sha256
  `0ae891842bbcf9d14c844d7bb82a41862c5706b09ac4b71ae488e87acc9f99a1`) to the
  opt-out build, which reports `auto_vdg_tier1_total=0`; repairable
  `repair_build.lila` repairs once (`update@b0.store5`) and re-verifies Tier1
  1/1; broken `repair_build_cap.lila` exits 1 after exactly 3 `[auto-healed]`
  lines with surviving `f4@b0.store5` and witness `input=[0] original=5
  optimised=6`; opt-out completes the broken fixture with total=0 and no
  `[auto-healed]`. `--sabotage` sets `LILA_E10_2_SABOTAGE=no-revert` on the
  default-on build: marker lands 3x, build exits 1 after 3 passes naming
  `update@b0.store5` with witness, gate exits 1.
- Build cost (same machine, shared VM, same generated Turbo cart):
  - Before flip (old binary), 9 runs: median 5.9479 s (5.4711-6.9430); after
    flip (new binary), 9 runs: median 6.2748 s (5.4725-7.4834); interleaved
    pair median delta +0.1282 s (+2.1%), mean +0.0737 s.
  - Same-binary loop ON vs OFF, 12 alternating pairs: ON median 6.0513 s, OFF
    median 5.6631 s; pair median delta +0.3133 s, mean +0.1119 s; internal
    compiler timer median 5864.6 ms ON vs 5502.1 ms OFF (+211.8 ms median,
    +80.4 ms mean). Honest trade-off: the loop adds about 0.1-0.3 s wall
    (~1-5%) on a ~5.7-6.0 s Turbo build; every build now pays one whole-module
    VDG Tier-1 compare and can fail loudly on a natural refute after 3 passes
    instead of shipping it on the E2 path. Opt-out unblocks such a build. It
    still cannot catch Tier-2 float/Q32 divergence, Tier-3 effect order,
    verbatim-lowering bugs, or independent-frontend key drift; it reverts
    whole functions only (max 3) and never synthesizes code.
- Battery on branch: `cargo test --release` 471 lib + 195 bin pass (2 ignored);
  `test_state_gate.sh` 90/90 hashes + 9/9 snapshots; `test_fp_rules.sh` PASS;
  `render_gate.sh --strict` ALL GREEN; `freeze_goldens.sh --check` 124 files
  zero drift; `test_export.sh --checks-only` PASS=34 FAIL=0;
  `test_vdg_gate.sh` unchanged PASS=21 FAIL=1 (known stale Turbo Rush pin
  only; Tier1 707/707); `test_e10_1.sh` 10/0 + sabotage rc=1; `test_e10_2.sh`
  11/0 + sabotage rc=1; `test_e10_2b.sh` 8/0 + sabotage rc=1;
  `test_e10_2c.sh` 7/0 + sabotage rc=1. No golden hashes, existing gate
  assertions, rules/opcodes, or other lanes' rows were changed.

## Slice E10.3a — opt-in exact fast Q32.32 mul/div + constant-divisor magic (2026-12-30)

- New standalone library `runtime/src/q32_fast.zig` (opt-in only; nothing in
  default build/q32.zig/VM/AOT/compiler/opcodes/wire imports it). Rounding rule
  everywhere: **round-to-nearest-even (RNE) on the magnitude**, then sign and
  saturate to i64 raw range. Widening reference lives only in
  `runtime/src/q32_fast_probe.zig` (`refMul` i128 product, `refDiv` u128
  `(abs(a)<<32)/abs(b)`, one RNE step, saturate). Divisor zero returns defined
  `0` (no trap); overflow saturates; MIN magnitude is `u64(1)<<63`.
- `mul_q32`: exact 64x64 -> 128 u128 product (one hardware low/high mul; four-
  limb `mulU64Wide` kept as helper), shift 32, RNE. No float, no `as f32`.
- `div_q32`: when `abs(a) <= 0xFFFFFFFF` numerator fits u64; clz-normalize
  divisor/numerator and do one u64 divide when the shifted numerator fits,
  else one exact u64 divide with exact remainder;`abs(a)` larger uses exact
  u128 widening divide with exact remainder. No truncating fallback.
- Constant divisor: Granlund-Montgomery magic multiply-high + shift built at
  build time for accepted `1 <= |d| <= 65535` raw (d==0 defined zero kind);
  widths 32/64/128 tried in order, width too small rejected (never inexact).
  Proof condition checked: `(2^95)*(D-1) < 2^shift`, `M = ceil(2^shift/D)`.
  Width32 accepts only |d|==1 (2 divisors), width64 none, width128 the other
  131,068. Common Q32.32 raw constants >65535 (e.g. 1.0 = 1<<32) are outside
  this slice's accepted magic range and use dynamic `div_q32`; ask Sanad
  whether to widen to full i64/common literals next.
- New gate `scripts/test_e10_3a.sh` builds probe with `zig build-exe -O
  ReleaseFast`. Clean run PASS=4 FAIL=0: fixed 599 mul + 599 div pairs
  (edges x edges + RNE ties) 0 mismatches; random 262,144 pairs each mul/div,
  seed 0xe103a5eed, 0 mismatches; exhaustive reduced domain all 65,536 16-bit
  patterns swizzled into high/low halves of both operands = 65,536 mul +
  65,536 div pairs, 0 mismatches; constant-divisor whole accepted range
  1..=65535 both signs = 131,070 divisors, 0 build/proof failures, 1,572,840
  bit checks, widening true, out-of-range rejected; hard edges include
  overflow/wraparound, negatives, zero divisor, dividend<divisor,
  divisor raw 1 and 1.0, MIN negated/-1.0 -> cases_fail=0; total checks
  mul=328,279 div=1,901,119 total_mismatches=0; default path has no
  q32_fast reference. `--sabotage` plants 32->31 shift (375 mismatches) and
  xor-1 magic (20 mismatches); both land, probe rc=1, gate rc=1.
- Speed (same shared VM, ReleaseFast, 131,072 random cases/pair, 5 interleaved
  fast/ref pairs, median ns/op; latest gate run): mul 8.86 vs ref 5.24
  (1.69x slower); div full-range 13.41 vs 14.93 (0.90x, modestly faster);
  div small-numerator 16.21 vs 15.65 (1.04x slightly slower); const_div
  divisor 3 magic 14.99 vs 6.44 (2.33x slower). Repeated runs vary ~1.5-2x
  on shared VM (ranges: mul 1.69-2.07x slower, full-div 0.79-1.00x,
  small-div 0.75-1.20x, magic 2.3-5.0x slower). Plainly: **mul is not
  faster than widening reference yet**; full div around parity-to-modestly
  faster; small div around parity; constant magic slower than compiler-
  optimized constant reference because of u256 multiply. No speedup claim
  beyond these measurements.
- Docs: `docs/Q32_FAST_E10_3A.md`. Battery on branch: `cargo test --release`
  471 lib + 195 bin pass (2 ignored); `test_state_gate.sh` 90/90 + 9/9;
  `test_fp_rules.sh` PASS; `render_gate.sh --strict` ALL GREEN 26/26;
  `freeze_goldens.sh --check` 124 files zero drift; `test_export.sh
  --checks-only` PASS=34 FAIL=0; `test_e10_1.sh` 10/0 + sabotage rc=1;
  `test_e10_2.sh` 11/0 + sabotage rc=1; `test_e10_2b.sh` 8/0 + sabotage
  rc=1; `test_e10_2c.sh` 7/0 + sabotage rc=1; `test_e10_3a.sh` 4/0 +
  sabotage rc=1; `test_vdg_gate.sh` unchanged PASS=21 FAIL=1 (known stale
  Turbo Rush pin only). No golden hashes, existing gate assertions,
  rules/opcodes, wire format, default behavior, or VDG pin changed.

## E10.3a speed follow-up — limb mul + 64x64 magic, no u256 (2026-12-30)

- Same branch `agent/E10.3a`, same COORDINATION row, new commit. No IR
  lowering, no default build/wiring, no golden hashes, no rules/opcodes, no
  wire change; `test_vdg_gate.sh` pin untouched.
- `mul_q32` hot path rewritten limb-based: split both magnitudes into lo/hi
  32-bit halves, four 64-bit partial products `p00..p11`, explicit mid carries
  into 96-bit quotient limbs, branchless RNE with guard/sticky/lsb on the
  discarded low 32 bits (`inc = guard & (sticky | (q_lo & 1))`), branchless
  `absU64`. The u128 product stays probe reference only. Sabotage modes are
  comptime specializations (`mul_q32_mode`/`const_div_q32_mode`), so no
  runtime sabotage branch in the normal hot path.
- Constant divisor widened to the union: raw `1..=65535` (old) AND Q32.32
  literals `k<<32` for `k=1..=65535` (new; includes `1<<32`, `3<<32`, largest
  accepted `65535<<32` = 281,470,681,743,360). No u256 in shipped path: raw
  magic uses four 64x64->128 partial products and keeps only high terms at
  `shift>=96`; scaled magic fits 64 bits and uses one 64x64->128 multiply
  plus shift; `±1.0` is identity/negation with MIN saturation. Proof
  `NMAX*(D-1) < 2^shift`, `M=ceil(2^shift/D)`; too-small width rejected.
  Widths over accepted set: width32=4 (raw ±1, scaled ±1.0), width64=131068
  (scaled k>=2), width128=131068 (raw D>=2).
- Sabotage: kept bad-shift (32->31, 544 mismatches) and bad-magic (magic LSB
  xor 1, 18 mismatches); added bad-carry for the new limb code. First try
  dropped mid carries c1+c2 into q_hi: 0 mismatches because saturation hid
  it; replaced by dropping the p00 high-word carry into the mid limb -> 126
  mismatches, probe rc=1, gate rc=1. All three caught.
- Exactness clean gate PASS=4 FAIL=0: fixed 810 mul + 810 div pairs 0
  mismatches; random 262,144 each seed 0xe103a5eed 0 mismatches; exhaustive
  all 65,536 swizzled 16-bit pairs 0 mismatches; constant coverage 262,140
  accepted divisors, 0 build/proof failures, 3,145,680 bit checks,
  widening_raw_ok=true, widening_scaled_ok=true, includes_1_0=true,
  includes_3_0=true, out-of-range rejected; edge cases_fail=0; total checks
  mul=328,490 div=3,474,170 total_mismatches=0; default path no q32_fast.
- Speed before -> after (same shared VM, ReleaseFast, 131072 random
  full-range cases; before 5 interleaved pairs one run, after 3 runs x 11
  interleaved triples, median ns/op; opt = probe compiler-optimized
  equivalent; before probe had no opt baseline):
  - mul: 8.86 vs ref 5.24 (1.69x slower) -> 3.07 vs ref 4.80 and opt 4.76
    (0.64x / 0.64x, faster). Repeated clean runs: fast 3.07-3.63, ref
    4.80-6.80, opt 4.76-6.23. **Mul target met on the first attempt of this
    commit.**
  - div full: before 13.41 vs ref 14.93 (0.90x) -> 13.31 vs ref 14.28
    (0.93x) and opt 12.12 (1.10x slower than opt). Repeated fast
    13.31-17.32, ref 14.28-17.96, opt 12.12-15.73.
  - div small numerator: before 16.21 vs ref 15.65 (1.04x) -> 15.58 vs ref
    18.69 (0.83x) and opt 13.29 (1.17x slower than opt). Repeated fast
    15.58-19.08, ref 16.84-18.69, opt 13.29-16.63; around parity with ref,
    slower than opt. No div speedup claim beyond these numbers.
  - const scaled 3.0 (`3<<32`): not in old range -> 1.40 vs ref 5.21 and opt
    4.04 (0.27x / 0.35x, ~3-4x faster). Repeated fast 1.40-1.83, ref
    5.21-6.88, opt 4.04-5.27.
  - const scaled 1.0 (`1<<32`): not in old range -> 0.28 vs ref 0.63 and opt
    0.28 (0.44x / 1.00x, parity with compiler identity). Repeated fast
    0.28-0.33, ref 0.63-0.79, opt 0.28-0.34.
  - const raw 3: before 14.99 vs ref 6.44 (2.33x slower) -> 5.19 vs ref 5.45
    and opt 5.45 (0.95x / 0.95x, slightly faster). Repeated fast 5.19-6.60,
    ref 5.45-6.90, opt 5.45-6.91.
  - Outliers on shared VM 2-8x; ranges printed by probe; no div speedup
    claim; compiler-optimized div remains faster than small/full div fast.
- What did not work: old generic-u128 mul (1.69-2.07x slower), old u256 const
  path (2.33-5.0x slower), dropped c1+c2 limb sabotage (not observable, 0
  mismatches), small-numerator div still slower than opt baseline. The first
  attempt of this commit met the mul target, so no second speed attempt was
  needed; previous commit was the first failed speed attempt.
- Docs updated: `docs/Q32_FAST_E10_3A.md` (before/after table, ranges, failed
  attempts, widened accepted set). Battery on branch: `cargo test --release`
  471 lib + 195 bin pass (2 ignored); `test_state_gate.sh` 90/90 + 9/9;
  `test_fp_rules.sh` PASS; `render_gate.sh --strict` ALL GREEN 26/26;
  `freeze_goldens.sh --check` 124 files zero drift; `test_export.sh
  --checks-only` PASS=34 FAIL=0; `test_e10_1.sh` 10/0 + sabotage rc=1;
  `test_e10_2.sh` 11/0 + sabotage rc=1; `test_e10_2b.sh` 8/0 + sabotage
  rc=1; `test_e10_2c.sh` 7/0 + sabotage rc=1; `test_e10_3a.sh` 4/0 + all
  three sabotage legs caught rc=1; `test_vdg_gate.sh` unchanged PASS=21
  FAIL=1 (known stale Turbo Rush report pin only).

## Slice E10.3b — range-narrowed storage for Q32.32 values (2026-12-30)

- New standalone compiler planner `compiler/src/opt/q32_storage.rs`, exposed
  as `opt::q32_storage` only; not called by `lib.rs`, codegen, AOT, VM or the
  default pipeline. `q32_fast` remains out of IR lowering and default build.
  No generated file, opcode, rule, wire format, golden hash or gate assertion
  changed; default carts and goldens are untouched.
- Planner computes inclusive raw i64 ranges for Q32.32 SSA registers and
  Q32.32 global/field storage slots, then picks the narrowest standard
  signed/unsigned integer width among 8/16/32/64 bits. Nonnegative ranges use
  unsigned when same/narrower; negative ranges use signed. Store/load
  roundtrip `pack` truncates then zero-extends or sign-extends; a value never
  fits a narrower width unless both endpoints fit.
- Soundness widened conservatively: add/sub in i128 -> full on overflow;
  mul/div matching Q32.32 RNE saturating reference, exact on point ranges and
  corner-based with one raw unit margin otherwise; divisor intersection with
  zero -> full; unknown ops, casts to Q32.32, call-like Q32.32 results ->
  full; any Call/Builtin/Native/DrawQ in a module widens every Q32.32 storage
  slot to full (no interprocedural summary); unresolved storage feedback
  fixes at 128 iterations then widens full with `converged=false`; params
  start full; storage slots default raw zero unless `plan_module_with_initial`
  supplies an explicit initial range.
- New probe `compiler/examples/e10_3b_probe.rs` (built release by gate) and
  gate `scripts/test_e10_3b.sh`. Clean gate PASS=5 FAIL=0: fixed 4 cases /
  65 checks 0 mismatches; random seed 0xe103b5eed0001: 65,536 ranges +
  65,536 interval-op cases + 256 modules x 64 slots = 16,384 planned slots =
  147,456 checks 0 mismatches; exhaustive all 65,536 signed-16 values, all
  65,536 unsigned-16 values, 32,896 signed-8 intervals, 32,896 unsigned-8
  intervals = 196,864 checks 0 mismatches; total 344,385 checks, 0 mismatches;
  default path grep finds no q32_storage/q32_fast reference.
- Size/speed effect, honest: synthetic 64-slot plan 512 B -> 64 B (448 B
  saved) is plan-level only. Planner wall-clock (512 slots / 1024 insts, 21
  release runs, shared noisy VM): clean gate median 274,450 ns (min 265,282,
  max 4,352,759); earlier clean probe medians 190,160-274,450 ns. Real shipped
  effect is **no gain**: 0 bytes `.libyte` delta, 0 runtime change, zero
  golden drift, because the pass is not wired into codegen/runtime. No
  runtime speedup claim.
- Sabotage: `bad-width` (narrow every planned width one standard step) caught
  with 202,988 mismatches rc=1; `bad-pack` (zero-extend signed narrow stores)
  caught with 88,411 mismatches rc=1. Gate `--sabotage` prints both, exits 1.
- Decisions/failures: picked standard 8/16/32/64 widths over arbitrary bits;
  conservative full widening on any call-like op and unresolved feedback.
  One first probe expectation forgot the zero initial range join
  (`[-129, 0]` not `[-129, -100]`); test expectation fixed, planner was
  correct. No approach hit three failures.
- Docs `docs/Q32_STORAGE_E10_3B.md`. Battery on `agent/E10.3b`: cargo test
  --release 474 lib + 195 bin pass (2 ignored); state 90/90 + 9/9; fp PASS;
  render ALL GREEN 26/26 (build/render_gate restored); freeze 124 zero drift;
  export checks PASS=34 FAIL=0; test_e10_3b PASS=5 FAIL=0 + sabotage rc=1;
  test_vdg_gate unchanged PASS=21 FAIL=1 (known stale Turbo Rush pin only).
  Not merged; awaiting accept.

## E10.3c — v21 default wire + lossless legacy lift

Branch `agent/E10.3c`; one atomic commit; not merged.

- Spec `[[wire_version]] latest version=21 legacy=1..20`, generated constants
  `WIRE_VERSION_LATEST/LEGACY_MIN/LEGACY_MAX` in both Rust and Zig registries
  through normal `cargo build`; generated SPEC_HASH moved to
  `99bcb084393ba0e5`.
- Compiler default is v21 for every new cart. Native v21 keeps the v20 layout,
  sets flags bit 10, and appends an always-last storage-width trailer:
  `[n u16][tf u16, width u8]*` (width bit7 signed, bits0..6 = 8/16/32/64).
  Missing slots mean full-width 64-bit fallback.
- `lib.rs` runs `opt::q32_storage::plan_module` on the verified SSA module
  before codegen and passes slot widths to the emitter. Probe samples:
  narrowable 2-slot sample widths `0x08,0x08` (unsigned 8); unproven math-fn
  sample `0xc0,0xc0` (signed 64 fallback). `demo/micro.lila` builds native v21:
  159 B, flags `0x0400`, 0 planned slots (2-byte trailer).
- Lossless v1..v20 lift `libyte::upgrade_to_v21`: 8-byte wrapper
  `LIBY u16 21 u16 0x8000` + exact original cart bytes. `loader.zig` unwraps
  and runs the original parser; widens bit-8 tamper law to `ver>=16` floor so
  v21 can carry locale + v21 trailer; allows ver 21; enforces bit10 floor.
- Round-trip/run proof (`scripts/test_e10_3c.sh`): all 348 committed old carts
  (versions 1,5,6,7,13,18,20) lift with +8 B; runner exit code, `  frame `
  draw/report lines, and exact LIR2 movie bytes match for all 348 (0 mismatch;
  345 rc0, 3 invalid fixtures identical failures).
- Honest size/speed effect: no reduction. Native v21 adds 2+3*slots bytes
  (+2 B micro, +8 B for 2-slot samples); old-cart lift +8 B. Runtime speed
  effect 0 and runtime memory 0 because loader only validates widths; VM cell
  packing stays legacy (no speedup claim). State/goldens zero drift.
- Tests: default bump changed 47 version assertions in `main.rs` and one
  header check in `lib.rs` to v21. Math-inline byte-identity test compares the
  executable prefix before the 8-byte trailer (planner metadata differs by
  inline provenance; executable bytes and state unchanged).
- Gate clean PASS=6 FAIL=0. Sabotage: `bad-width` caught rc=1 mismatches=2;
  `bad-lift` naive version bump without wrapper diverged runner rc 0->1.
  Gate exits 1 when both caught.
- Full battery: cargo test 474 lib + 195 bin pass (2 ignored); state 90/90 +
  9/9; fp PASS; render ALL GREEN 26/26; freeze 124 zero drift; vdg PASS=21
  FAIL=1 known stale Turbo Rush pin. Export --checks-only PASS=33 FAIL=1:
  the sole failure is the existing pinned default Wasm assertion at
  `scripts/test_export.sh:138` (new rebuilt `web/lila.wasm` 1,194,120 B
  `f6031f79...` vs pin 1,179,195 B `dc634d66...`, required by the loader
  change). Pin left untouched per rule; all functional export checks pass.
- Old standalone `test_e10_3b.sh` default-path grep is superseded (planner now
  wired); left untouched. No three-strike failures.

## E10.3c revision — opt-in switch, measured Wasm budget, default artifact restored

Supersedes the "v21 default" and export-failure notes above.

- Measured the 14,925 B Wasm difference with controlled rebuilds. The earlier
  commit had rebuilt and replaced tracked prebuilt binaries, which the slice
  must not do. Restored `runtime/runner`, `runtime/wasm.wasm` and
  `web/lila.wasm` to parent `30376af` bytes.
- Clean rebuilds with the same Zig/toolchain:
  - committed pinned `web/lila.wasm`: 1,179,195 B SHA `dc634d66...`
  - pristine rebuild of parent source (`30376af`): 1,193,786 B SHA `7fc2ce4d...`
    (+14,591 B; +22 funcs, +18 types, +14,280 B code, +152 B data, +119 B
    exports — pre-existing source-vs-prebuilt gap, not E10.3c code)
  - parent + legacy-lift wrapper only: 1,193,886 B (+100 B)
  - parent + allow v21 + header gates: 1,193,853 B (+67 B; allow-21 alone +0)
  - parent + wrapper + header gates: 1,193,953 B
  - parent + all E10.3c loader changes: 1,194,120 B SHA `f6031f79...`
    (+334 B total on top of pristine parent; all in Wasm code section:
    wrapper +100, header gates +67, width-trailer parser +167)
  - v21 compiler emission path is host Rust: 0 B in `lila.wasm`.
  - Earlier 14,925 B = 14,591 B pre-existing rebuild gap + 334 B E10.3c.
- v21 emission is now opt-in: `LILA_WIRE_V21=1` (true/yes/on). Off by default,
  so ordinary builds take `emitted_version` legacy path (v1..v20), do not call
  the Q32.32 planner, and do not write the v21 trailer/flag. Restored old
  version-assertion unit tests (`main.rs` unchanged from parent; lib.rs drawq
  check back to 18).
- Legacy lift stays always on in `loader.zig` source. Gate builds a temporary
  new-loader runner in `$TMP` (tracked prebuilts untouched) for switch-on
  proofs.
- Default mode verified: pinned `web/lila.wasm`/`runtime/wasm.wasm` 1,179,195 B
  `dc634d66...`, `runtime/runner` 14,792,600 B `08aa9997...`, micro default
  138 B v1 flags 0x0000, `test_export.sh --checks-only` PASS=34 FAIL=0 with pin
  untouched.
- Switch-on gate (`scripts/test_e10_3c.sh`): PASS=6 FAIL=0 covering both modes:
  spec/generated wire 21 + probe widths; native v21 micro runs; 348/348 old
  cart round-trip equal with +8 B wrapper; default pinned artifact + export;
  goldens 124 zero drift. Sabotage: bad-width rc=1 mismatches=2; bad-lift
  runner rc 0->1; gate exits 1 when both caught.
- Full battery on branch after switch: cargo test 474 lib + 195 bin pass
  (2 ignored); state 90/90 + 9/9; fp PASS; render ALL GREEN 26/26 (restored);
  freeze 124 zero drift; export PASS=34 FAIL=0; vdg PASS=21 FAIL=1 known stale
  Turbo Rush pin. No prebuilt binaries changed from parent. No three-strike.

## E10.4 — pure-f32 math kernels (opt-in)

- Branch `agent/E10.4`, claimed row in `COORDINATION.md`; commit groups: claim
  row, trig (`sin/cos/tan/atan2`), basic (`sqrt/rsqrt/floor/ceil/round`),
  exp/log/pow, then probe/gate/docs.
- New `runtime/src/math_kernels.zig`: strictly f32 arithmetic + integer bits +
  the existing `ffast.fma` leaf; no f64, std.math or libm. No default engine,
  Wasm, compiler, VM, bridge or shader file imports it. Prebuilt wasm/runner
  bytes stay unchanged.
- Accuracy against the shipped F2 reference (sqrt/rsqrt against f64 rounded;
  floor/ceil/round against ffast): fixed edge set + 200,000 seeded random
  (0xE1042026C0FFEE) + full exponent-bin sweep over declared domains:
  - sin worst 2 ULP, cos 2, tan 3, atan2 3, sqrt 0, rsqrt 2,
    exp 1, log 2, floor/ceil/round 0, pow 190.
  - 0 contract errors on fixed edges; sweep counts 522k-774k per unary kernel,
    522,244 atan2 pairs, 170,560 pow pairs.
  - Six-limb f32 pi/2 reduction gives accurate trig near zeros for
    |x|<=10000; 3-step Newton rsqrt with 2^24 subnormal scaling.
- Speed (21 alternating runs, 32,768 calls/run, ns/call median [range]):
  - sin 16.76 [15.35,49.11] vs 112.25 [104.59,238.57] = 0.149x
  - cos 16.11 [15.57,20.44] vs 108.89 [103.14,176.51] = 0.148x
  - tan 15.99 [15.26,82.25] vs 176.47 [168.85,265.92] = 0.091x
  - atan2 9.25 [8.58,12.45] vs 307.23 [282.64,524.13] = 0.030x
  - exp 12.72 [12.14,14.88] vs 92.22 [88.54,101.09] = 0.138x
  - log 7.99 [7.70,9.70] vs 94.48 [90.78,104.64] = 0.085x
  - pow 55.84 [54.56,63.79] vs 127.82 [123.19,145.14] = 0.437x
  - sqrt 1.383 [1.365,2.011] vs 0.929 [0.908,2.287] = 1.489x SLOWER
  - rsqrt 6.358 [6.203,30.211] vs 2.640 [2.598,3.586] = 2.409x SLOWER
  - floor 1.300 vs 1.084 = 1.199x SLOWER; ceil 1.303 vs 1.082 = 1.204x SLOWER;
    round 1.444 vs 1.101 = 1.312x SLOWER
  - Slower hardware kernels stay out of any default path. Faster
    transcendental kernels also stay opt-in because their last-ULP differences
    would change golden bits; zero drift wins, default benefit today is 0.
- Gate `scripts/test_e10_4.sh`: PASS=6 FAIL=0 (probe build; 12 ULP bounds;
  12 speed lines; zero drift goldens 124 + no shader/prebuilt/default math
  diff; strict-f32 + no default import + fp rules; export PASS=34). Sabotage
  changes PI2_0 in a temp copy -> probe rc=1 with 3 ULP_FAIL lines; gate rc=1.
- Full battery: cargo test 474 lib + 195 bin pass (2 ignored); state 90/90 +
  9/9; fp PASS; render ALL GREEN 26/26 (restored); freeze 124 zero drift;
  export PASS=34 FAIL=0; vdg PASS=21 FAIL=1 known stale Turbo Rush pin
  untouched. No three-strike event.

## Slice E10.4b — live-page ?fastmath=1 runtime switch (2026-12-30)

- Branch `agent/E10.4b`, claimed row in `COORDINATION.md`; one atomic commit
  includes the row, runtime/build/host changes, opt-in wasm artifacts, probes,
  gate, docs and this worklog entry. E10.4 library was fast-forwarded into
  `main` at `2a7fd11` and pushed; remote `main` confirmed the same hash.
- Runtime switch: `FASTMATH` compile-time knob (default 0). Default builds link
  no `math_kernels` code and expose no `lila_fastmath_*` exports. Opt-in builds
  default the switch off; `lila_fastmath_set(1)` before `lila_init()` routes
  only sin/cos/tan/atan2/exp/log to E10.4 kernels; every other math op stays
  current. Trace stats record 6 rows x 10 u32 per-call old/new comparisons.
- Host pages: `?fastmath=1` maps `lila_domjs_ssa.wasm` ->
  `lila_domjs_ssa_fastmath.wasm` and `lila_domjs_glreal.wasm` ->
  `lila_domjs_glreal_fastmath.wasm`; `?diag=1` shows `math path: current path`
  or `math path: E10.4 fast kernels (sin/cos/tan/atan2/exp/log) (?fastmath=1)`
  plus the loaded wasm. Both pages expose `__JS_HOST__.__JS_COMPARE__` stats
  and trace hooks. `js_cart_ssa.html` also carries the A12.5 `?diag=1`/DPR/
  context-loss hunks that were not on `main`.
- Legacy fast AOT: building with default `turbo_rush/turbo_rush_html.lila`
  produced a 540,906 B cart that did not match the page's
  `web/turbo_rush_html.libyte` (543,042 B, AOT hash `0xe774075cc3b47f86`), so
  the page ran the interpreter (`aot:false`). Added `--cart-lila` to
  `scripts/wasm_aot_build.py` and built the fast AOT with
  `--cart-lila web/turbo_rush_html.lila`; live legacy fast now has `aot:true`.
- Wasm size off/on/delta: legacy glreal 6,511,042 / 6,556,149 / +45,107 B
  (sha256 `38173c88...` on); SSA 7,878,613 / 7,957,827 / +79,214 B
  (sha256 `3658a89b...` on). Old glreal `c37a9e3f...`, old SSA `e280539b...`,
  pinned `lila.wasm` `dc634d66...` 1,179,195 B unchanged.
- Off zero drift: goldens 124 zero drift; export PASS=34 FAIL=0; no shader,
  runner, old Wasm, ffast/fmath64/fmathex/VM/AOT-bridge changes. Default state
  hashes: SSA 360 `070D4B414C436A59`, 900 `2DF575A1895B7B1D`; legacy 360
  `343C8CF38C1774B7`, 900 `B9BA31F19856C33D`. Final 900 pixel hashes: SSA
  `0x56411A2D08A17887`, legacy `0xC42D2108A73510A8`.
- On actual-cart 900-tick stats (calls / diff calls / max abs / max same-sign
  ULP / sign flips; same order SSA then legacy):
  - sin 7270 / 1591 / 1.1920929e-7 / 6710354 / 0; 10561 / 3560 /
    1.1920929e-7 / 6710354 / 0.
  - cos 5470 / 233 / 1.1920929e-7 / 239 / 4; 968 / 16 / 5.5636107e-8 /
    46 / 4.
  - tan 900 / 0 / 0 / 0 / 0; 900 / 1 / 1.1920929e-7 / 2 / 0.
  - atan2 0 calls both; exp 1800 / 0 / 0 on SSA and 0 calls legacy; log 0
    calls both. `atan2` (one ramp-landing call site) and `log` (no cart call
    site) were not exercised by the scripted input; routing still exists.
- Visual lockstep (`scripts/e10_4b_framediff.mjs`, 900 ticks every frame):
  legacy 0/900 frames changed, final pixel-identical. SSA 202/900 frames
  changed, 1,970 pixel-locations summed; first tick 340 (2 px, max delta 42);
  last tick 852; worst frame tick 521 = 735/196,608 px (0.37384 %), max
  channel delta 30/255, mean abs 0.001052/255, bbox `[137,67,412,327]`; worst
  channel delta tick 549 = 3 px, 58/255, bbox `[164,97,251,184]`; final tick
  899 pixel-identical on both routes. State hashes differ when on (SSA 900
  `DB42BDC9BBDBC1D4`, legacy 900 `CF613E01109F9D60`) even where pixels match.
- Gate `scripts/test_e10_4b.sh`: PASS=6 FAIL=0 (artifacts+exports+size;
  zero drift; fp rules; export PASS=34; SSA both-modes; legacy both-modes).
  `--sabotage` plants `SABOTAGE_E10_4B_DIAG_LANDED` in the SSA diag readout,
  lands and appears in output (`live-diag old=true fast=false`, probe rc=3),
  restores page, gate exits 1.
- Full battery: cargo test 474 lib + 195 bin pass (2 ignored, required TMPDIR
  inside workspace because shared /tmp names were owned by another chat);
  state 90/90 + 9/9; fp PASS; render ALL GREEN 26/26 (restored); freeze 124
  zero drift; export PASS=34 FAIL=0; vdg PASS=21 FAIL=1 known stale Turbo
  Rush pin; e10_4b gate PASS=6 FAIL=0; sabotage rc=1. No three-strike event.
- Deployed both pages from branch `agent/E10.4b` to Vercel `lila-web`
  (production alias `https://lila-web-one.vercel.app`). See
  `docs/MATH_KERNELS_E10_4B.md` for URLs, exact numbers and limits.
- Honest limit: live checks ran in headless Chromium/SwiftShader (software
  WebGL), not on Sanad's iPhone; no end-to-end FPS claim. The older
  `test_e10_4.sh` no-`math_kernels`-import grep was left untouched per the
  gate-freeze rule and now flags this deliberate opt-in conditional import.
