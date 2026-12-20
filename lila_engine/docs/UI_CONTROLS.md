# UI controls (Slice 2b)

Editor UI controls layered on the existing vbox/hbox/anchor layout pass.
Every widget is positioned by the existing layout pass and drawn through the
DOM bridge (`dom_webgl.exec` selector routing -> `dom_2d.paintQuad`) into an
OutArena framebuffer.

## Controls

| kind | name | state | behaviour |
|---|---|---|---|
| 1 | scroll container | `scroll`, `content_h`, `scrollbar`, `str_id` (`|`/newline separated lines) | clipped line list, wheel over the hovered/focused scroll, pointer drag, clamped to `0..max(content_h-h, 0)`; optional 1 px scrollbar with thumb |
| 2 | text input | `str_id`, `caret`, `anchor`, `selecting`, `submitted`, `multiline` | caret, insert/replace, backspace, delete, left/right/home/end, shift selection, Enter sets `submitted` (cleared on the next edit); single-line rejects newline (`10`), multi-line accepts it; value is polled from the runtime string and `dom_ui_text_submitted` |
| 3 | rich text label | `str_id` | inline `<color=#RRGGBB>...</color>` and `<b>...</b>`; unknown characters are rendered as plain text; label is never focusable |
| 4 | dropdown (select) | `str_id` (`A|B|C`), `selected`, `open` | closed shows the chosen item; pointer opens, clicking a list row chooses it and closes; clicking the control rect closes without a change |
| 5 | slider | `value`, `step` | 0..1, values snap to `round(v/step)*step` clamped to 0..1; pointer click/drag sets the exact fraction; `accept` adds one step and wraps past 1 to 0 |
| 6 | tab container | `str_id` (`KEY=Page|...`), `tab`, `tab_count` | segments across the control width; pointer click chooses the segment; `tab_step` and `accept` cycle pages; page text/colour comes from `KEY=Page` |

Controls live in the OutArena `.ui` section (64 KiB reserved on demand) at
control id `ctl_id` (0..15). The `control:` and `ctl_id:` spawn pseudo fields
do not store entity fields: the VM writes module arrays
`c.ui_control[at]`/`c.ui_ctl_id[at]`, and `engine.uiLayoutPass` publishes the
laid-out rect `(world_x / 256, world_y / 256, c.ui_w, c.ui_h)` to
`ui_controls.setLayout` after vbox/hbox/anchor math. So a control can be placed
with the same layout entities as any other UI node.

No UI state uses `c.mem`, hidden `__dom_*` arrays, the state hash, snapshots or
rollback. `dom_ui_*` calls pass state id 0/extra 0 and the runtime routes
selectors 66..97 to `runtime/src/ui_controls.zig`. `strings.zig` stores the
runtime string rows in the OutArena `.strings` section.

## Demo screen and layout math

`demo/ui_kit.lila` (64x48, 1:1 game pixels to the 64x48 UI framebuffer) has a
vbox at `(2,2)` gap `2` and anchor-centered slider:

| ctl_id | control | entity placement | size | rect at 64x48 | rect at 80x60 | rect at 96x72 |
|---|---|---|---|---|---|---|
| 0 | select | vbox child 1 | 28x7 | `(2,2,28,7)` | `(2,2,28,7)` | `(2,2,28,7)` |
| 1 | scroll | vbox child 2 | 28x9 | `(2,11,28,9)` | `(2,11,28,9)` | `(2,11,28,9)` |
| 2 | text | vbox child 3 | 28x7 | `(2,22,28,7)` | `(2,22,28,7)` | `(2,22,28,7)` |
| 3 | rich | vbox child 4 | 28x7 | `(2,31,28,7)` | `(2,31,28,7)` | `(2,31,28,7)` |
| 4 | tabs | vbox child 5 | 28x6 | `(2,40,28,6)` | `(2,40,28,6)` | `(2,40,28,6)` |
| 5 | slider | `anchor: center` | 20x4 | `(32,24,20,4)` | `(40,30,20,4)` | `(48,36,20,4)` |

vbox y math: `2`, `2+7+2=11`, `11+9+2=22`, `22+7+2=31`, `31+7+2=40`.
Anchor center math: `(W/2, H/2)` (integer game pixels); size is fixed 20x4.

Demo strings: scroll `ONE|TWO|THREE|FOUR|FIVE|SIX` (6 lines x 8 px = content
height 48 -> max scroll `48-9=39`), text runtime string 1, rich
`<color=#FF8800>HI</color> <b>OK</b>`, select `ALPHA|BETA|GAMMA` (starts
BETA), tabs `A=RED|B=GREEN|C=BLUE` (starts RED), slider starts 0.25 step 0.25.

## Focus and navigation graph

Focusable controls are selected by ascending `ctl_id`; non-focusable kinds
(rich label, empty slots) are skipped. For the demo that is:
`select(0) -> scroll(1) -> text(2) -> tabs(4) -> slider(5) -> select(0)`.

`dom_ui_nav(dir)` uses a linear cycle (dir `0` next, `1` prev; `2/3/4/5`
left/right/up/down map onto the same cycle), so Tab/Shift+Tab and arrows move
through the same defined order. `dom_ui_nav_stick(x,y)` applies a 0.5 deadzone
and triggers one move on the rising edge of the dominant axis. The focused
control draws a 1 px yellow ring (`1.0, 0.85, 0.0`) immediately outside its
rect; only one ring is drawn, on `focus`.

`demo/ui_kit.lila` has no raw key polling. `demo/ui_kit.lilainput` (14 actions,
28 bindings) provides:

- `ui_focus_next` (keyboard Tab), `ui_focus_prev` (keyboard Tab + shift)
- `ui_focus_x` axis (ArrowLeft -1 / ArrowRight +1, gamepad dpad_left/right +-1,
  gamepad axis `left_x`), deadzone 0.5
- `ui_focus_y` axis (ArrowUp -1 / ArrowDown +1, gamepad dpad_up/down +-1,
  gamepad axis `left_y`), deadzone 0.5
- `ui_accept` (keyboard Enter, gamepad a), `ui_back` (Escape, gamepad b)
- `ui_type_a/b/c` (KeyA/KeyB/KeyC), `ui_backspace` (Backspace),
  `ui_delete` (KeyD, gamepad x), `ui_shift` (ShiftLeft/ShiftRight)
- `ui_tab_next` (KeyE, gamepad rb), `ui_tab_prev` (KeyQ, gamepad lb)

While the text box is focused, `ui_focus_x` moves the caret left/right and
`ui_focus_y` acts as home/end; with `ui_shift` held, left/right extend the
selection. Shift+Tab is evaluated with `ui_focus_prev` priority so the
unmodified Tab binding cannot also advance focus.

## API

LILA builtins (`runtime/src/ui_controls.zig`, selectors 66..97; compiler
scope/checker/codegen/SSA know the names and take numeric args via the existing
DOM argument path; no hidden arrays are required):

| selector | builtin | args | returns |
|---|---|---|---|
| 66 | `dom_ui_set_text` | `id, str_id, multiline` | void |
| 67 | `dom_ui_text_char` | `id, char_code` | void |
| 68 | `dom_ui_text_key` | `id, code` (1 backspace, 2 delete, 3 left, 4 right, 5 home, 6 end, 7 enter/submit) | void |
| 69 | `dom_ui_text_shift` | `id, down` | void |
| 70 | `dom_ui_text_len` | `id` | int |
| 71 | `dom_ui_text_char_at` | `id, index` | int |
| 72 | `dom_ui_text_caret` | `id` | int |
| 73 | `dom_ui_text_sel` | `id` | int selection length |
| 74 | `dom_ui_text_submitted` | `id` | int 0/1 |
| 75 | `dom_ui_set_rich` | `id, str_id` | void |
| 76 | `dom_ui_set_select` | `id, str_id, selected` | void |
| 77 | `dom_ui_set_slider` | `id, value, step` | void |
| 78 | `dom_ui_set_tabs` | `id, str_id, active` | void |
| 79 | `dom_ui_set_scroll` | `id, content_h, scrollbar` | void |
| 80 | `dom_ui_scroll_to` | `id, y` | void |
| 81 | `dom_ui_scroll_by` | `id, dy` | void |
| 82 | `dom_ui_pointer` | `x, y, down` | void |
| 83 | `dom_ui_wheel` | `delta` | void |
| 84 | `dom_ui_nav` | `dir` | void |
| 85 | `dom_ui_nav_stick` | `x, y` | void |
| 86 | `dom_ui_accept` | none | void |
| 87 | `dom_ui_tab_step` | `id, delta` | void |
| 88 | `dom_ui_focus_set` | `id` | void |
| 89 | `dom_ui_draw` | none | void (draws the 64x48 frame) |
| 90 | `dom_ui_focus` | none | int focused id (-1 if none) |
| 91 | `dom_ui_rect` | `id, comp` (0 x, 1 y, 2 w, else h) | f32 |
| 92 | `dom_ui_scroll_of` | `id` | f32 |
| 93 | `dom_ui_scroll_max` | `id` | f32 |
| 94 | `dom_ui_slider_value` | `id` | f32 |
| 95 | `dom_ui_select_index` | `id` | int |
| 96 | `dom_ui_select_open` | `id` | int 0/1 |
| 97 | `dom_ui_tab_index` | `id` | int |

Bare calls use LILA `call dom_ui_*(...)`; the demo calls `dom_ui_draw()` in
`draw()`. Renderer details: `dom_2d.paintQuad` is a pure OutArena rasterizer
(solid rect/disc/round-rect with the same inverse-affine coverage law as the
existing canvas presenter); `dom_webgl.argCount/returnsInt/returnsFloat/exec`
route selectors 66+ to `ui_controls`, and 26..64 still go to `dom_2d`.
Runner `--probe` calls `ui_controls.dump()` after the existing UI dump; `--ppm`
falls back to `ui_controls.framePpm` when the UI plane is active (no hidden
`__dom_state` array needed). `--corrupt-ui-clamp` sets
`ui_controls.sabotage_clamp`, prints `SABOTAGE ui-clamp landed` and lets scroll
overshoot for the anti-vacuous leg.

## Gate: `scripts/test_ui_controls.sh`

Builds `demo/ui_kit.lila` and three generated test carts (`scroll_api`,
`text_api`, `ctl_api`, plus `rich_api`) in a temp dir. Legs:

1. files/docs/input map (14 actions, 28 bindings) and no raw key polling in
   the demo.
2. layout math at 64x48, 80x60, 96x72 with the expected rects printed above.
3. scroll clamping at 0, mid 19.5, max 39 and no overshoot for `scroll_to`,
   `scroll_by`, wheel and pointer drag; `--corrupt-ui-clamp` notice asserted
   first and the normal clamp check fails (`scroll=-10`).
4. text input: API type/backspace/delete/caret/selection/replace/submit and
   single-line newline rejection vs multi-line acceptance; action-driven demo
   checkpoints (`ABC` -> `AB` -> `A` -> selection `AA` -> final `AB`,
   `submitted=1`).
5. dropdown open/close/GAMMA choice by pointer; slider exact
   `0.000000/0.250000/0.500000/0.750000/1.000000` and Enter step increment;
   tabs pointer page (`BLUE`/`GREEN`), key actions `KeyE`/`KeyQ` and gamepad
   `rb`/`lb`.
6. focus order through named actions: Tab `0->1->2->4->5->0`, Shift+Tab wrap,
   arrows, gamepad d-pad and left stick; probe `ring == focus` on every step.
7. PPM: demo frame 64x48 non-blank (`nonbg > 500`) with colour-cluster floor
   **>= 12** (measured 17 at 32-level RGB buckets); focus ring is exactly 74
   yellow pixels on the focused rect and 0 elsewhere (checked with select and
   with text focused); rich cart proves `<b>` doubles H glyph coverage
   (measured 30 vs 17 white pixels) and `<color=#FF8800>` paints orange only
   (32 orange, 0 white).
8. UI state isolation: normal vs `--corrupt-ui-clamp` runs of `scroll_api`
   differ in scroll (`0` vs `-10`) but have the identical `simroot full` hash.
9. existing gates: `test_state_gate.sh` prints 90/90 hashes + 9/9 snapshots;
   `render_gate.sh --strict` prints `OPT_RENDER GATE: ALL GREEN`.

## Limitations / not proven

- Slice 2b itself did not wire a real browser; Slice 3a adds the web host
  bridge (`web/ui_host.js`), additive `lila_ui_*` Wasm exports and
  `web/ui_preview.html`, covered by Node synthetic DOM events in
  `scripts/test_web_host_input.sh` and documented in
  [WEB_UI_HOST.md](WEB_UI_HOST.md). A real browser still has to prove
  pointer capture, multi-touch hardware, wheel/keyboard layout and canvas
  presentation behaviour.
- The native runner has no scripted pointer/wheel flag, so pointer and wheel
  legs call `dom_ui_pointer`/`dom_ui_wheel` from generated test carts; real
  browser mouse/touch routing through `dom_2d`/`dom_webgl` was not run here.
- The UI framebuffer is 64x48 RGB f32 (1:1 at 64x48 game pixels; other game
  sizes scale control rects/text positions through the existing framebuffer
  scale factor). The editor's full-window layout is not built in this slice.
- `--ppm` UI output is native-runner only. The Wasm module was rebuilt for
  Slice 3a and pinned at 1,002,440 B sha256 `f3556548...` (rebuilt in Slice 3b); the existing input
  replay test still matches on it.
- The focus graph is the defined linear `ctl_id` cycle; it is not a free-form
  2D spatial graph. Callbacks are polled getters (`text_submitted` and the
  other getters above), not function pointers.
- Existing gate pins changed for this slice: `test_input_actions.sh` and
  `test_scene_format.sh` pin the new Wasm size/sha
  (`1,007,870 B`, `sha256 a0a5350e...`) from the Slice 3c rebuild and again at
  `1,013,637 B`, `sha256 8d4542d8...` in Slice 3d (slice 3a was `1,000,060 B`,
  `sha256 6278cd99...`; Slice 3b was `1,002,440 B`, `sha256 f3556548...`; Slice 2b was
  `998,201 B`, `sha256 38e08d53...`). No other existing assertion changed.

## Slice 3d — gizmo, picking, drag and undo state

All Slice 3d state lives in the same OutArena `.ui` `ui_controls.State`, so it
is presentation-only and outside `c.mem`: gizmo geometry constants (`GIZMO_LEN
= 8.0`, handle half extent `0.7`, tolerance `9.0` px), selected-node origin,
drag before/after raw cells, picking plane/ray data, and a fixed 64-entry
`UndoStep` stack with `undo_count`/`undo_cursor` (plus one pending builder
step). `State` is compile-time checked against the 64 KiB `.ui` section.
No existing UI control selector changed; selectors 122-143 are additive
gizmo/undo getters and builders. See `docs/EDITOR_GIZMO.md`.

## Slice 3c — editor shell controls

The editor shell (`demo/editor_kit.lila`, hosted by `web/editor_app.html` +
`web/editor_host.js`) adds one UI control kind and a small export surface:

- **Kind 7 `tree`** (`K_TREE`): clickable hierarchical list. Its string row is
  `"Root| Child|  Torch"` (`|`/newline separated, leading spaces indent).
  Pointer down selects the row under the pointer; `tree_index(id)` reads the
  selected row (`-1` = none), `tree_step(id, delta)` moves/clamps it,
  `tree_changed(id)` latches a one-shot change flag, and `set_tree(id, str_id,
  selected)` updates the row list without clearing selection when possible.
- **Dynamic text width**: `K_TEXT` draws the visible characters that fit in
  its control width, and the caret is clamped to the string length.
- **New `dom_ui_*` selectors 98..121**: tree index/step/set/changed, editor
  dirty flag, parse fixed/int components, string copy/append/int/fixed/char/
  hex/eq, export begin/str/int/fixed/nl/hex2, save done/seq/len, and
  `lila_ui_tree_index` / `lila_ui_editor_dirty` / `lila_ui_editor_save_seq` /
  `lila_ui_editor_export_len` / `lila_ui_editor_export_ptr` Wasm exports.
- **Presentation-only editor state**: active tree row, active inspector field,
  dirty flag, save sequence and the 4096-byte TOML export buffer live in the
  OutArena `ui_controls.State` (outside `c.mem`, never hashed or snapshotted).
  Scene edits change the spawned `SceneNode` fields in the normal gameplay
  entity plane; the loaded scene transform cells stay Q24.8 `fixed` / `ang`.
- **Named actions only**: `demo/editor_kit.lilainput` binds `W`/`S`/`Escape`/
  `Ctrl+S` and `Q`/`E` to six actions; the LILA app reads them through
  `action_just_pressed` and never uses raw key codes.
