# Input actions (`.lainput`, Slice 2a)

Named input actions that behave the same on native, Wasm and mobile and that
replay deterministically. The action map is a plain-text file compiled by
`lilac`; the runtime never reads or parses that text.

- Compiler parser/validator/lowerer: `compiler/src/input_format.rs`
- Demo map: `demo/sample.lilainput`; demo cart: `demo/input_actions.lila`
- Native host shim: `runtime/src/input_actions.zig` + `runtime/src/runner.zig`
  flags `--device` and `--keys`
- Web/mobile shim: `web/input_actions.js`
- Gate: `scripts/test_input_actions.sh` (with `scripts/input_actions_replay.mjs`
  and `scripts/input_shim_test.mjs`)

## 1. The `.lainput` file

The format is a strict TOML subset: human-readable, line-oriented (so every
diagnostic has a line), comments start with `#`, and repeated `[[action]]` /
`[[binding]]` tables keep file order. Unknown keys, duplicate keys, bad
numbers and bad names are errors, never ignored. Numbers use at most two
decimal digits so they round-trip exactly through LILA's Q24.8 fixed
literals.

```toml
format = "lilainput"   # optional; if present must be "lilainput"
version = 1            # required
name = "sample"        # optional

[[action]]
name = "move_x"        # identifier; unique
kind = "axis"          # "axis" or "button"
deadzone = 0.25        # axis only, [0.0, 1.0); buttons must not declare one

[[action]]
name = "jump"
kind = "button"

[[binding]]
action = "move_x"
device = "keyboard"    # "keyboard" | "gamepad" | "touch"
key = "KeyA"           # keyboard: DOM KeyboardEvent.code name
mod = "shift"          # optional: "none" (default) | "shift" | "ctrl" | "alt" | "ctrl+shift"
value = -1.0           # optional scale; default 1.0

[[binding]]
action = "move_x"
device = "gamepad"
axis = "left_x"        # gamepad: exactly one of `axis` or `button`
# button = "a"

[[binding]]
action = "jump"
device = "touch"
area = "a"
```

Rules:

- At most 16 actions (`MAX_ACTIONS`). At least one action is required.
- Button action bindings must use `value = 1.0` (or omit it); axis bindings
  may scale in `[-4.0, 4.0]`, nonzero.
- Binding priority is **file order** within each device class (see §4).
- The map is baked into the `.libyte` as ordinary LILA: a hidden
  `__InputRaw` pool, hidden action-state global arrays, and poll helpers. No
  `.lainput` text or key names are stored in the cart.

Compile-time commands:

```
lilac input check demo/sample.lilainput
lilac input dump  demo/sample.lilainput
lilac build demo/input_actions.lila -o game.libyte
```

A game opts in with one directive line (relative to the source file, like
`scene_file`):

```lila
input_map "sample.lilainput"
```

`lilac build --corrupt-input deadzone|merge` is the anti-vacuous gate knob:
it breaks the lowered map on purpose and prints a line starting
`CORRUPT input: ...` before the build output. It is not a game feature.

### Named errors

Every error renders as `file:line: error[E_INPUT_*]: message` and is
produced at compile time:

| Code | Meaning |
|---|---|
| `E_INPUT_SYNTAX` | bad table/key/value syntax, unquoted string, bad escape |
| `E_INPUT_MISSING_VERSION` | no `version = 1` |
| `E_INPUT_BAD_VERSION` | version is not integer 1 |
| `E_INPUT_BAD_FIELD` | unknown key/table, wrong format/kind, duplicate top key, >16 actions |
| `E_INPUT_MISSING_FIELD` | missing required key (action name/kind, binding action/device/target, no actions) |
| `E_INPUT_BAD_NUMBER` | bad binding value, >2 decimal digits, out of range |
| `E_INPUT_BAD_DEADZONE` | deadzone outside `[0.0, 1.0)`, non-number, or declared on a button |
| `E_INPUT_DUP_ACTION` | duplicate action name |
| `E_INPUT_UNKNOWN_ACTION` | binding names an action not declared |
| `E_INPUT_UNKNOWN_DEVICE` | device is not keyboard/gamepad/touch |
| `E_INPUT_UNKNOWN_KEY` | unknown keyboard key name |
| `E_INPUT_UNKNOWN_GAMEPAD` | unknown gamepad button or axis name |
| `E_INPUT_UNKNOWN_TOUCH` | unknown touch area name |
| `E_INPUT_BAD_BINDING` | wrong target fields for the device, button value != 1.0, value 0, bad modifier, both/neither gamepad button and axis |

## 2. Gameplay API

Gameplay reads only actions, never raw keys/gamepads/touch:

| Builtin | Result | Meaning |
|---|---|---|
| `action_value(#name)` | `fixed` | merged, deadzoned Q24.8 value (`0.0` neutral; buttons are `0.0` or `1.0`) |
| `action_pressed(#name)` | `bool` | value is nonzero this frame |
| `action_just_pressed(#name)` | `bool` | nonzero this frame, zero last frame |
| `action_just_released(#name)` | `bool` | zero this frame, nonzero last frame |

The action name must be declared in the baked map, and the cart must contain
`input_map`; otherwise the checker errors. Edge flags are per frame: the
generated poll runs before the game's own `update()`, and `init()` before the
game's `init()`. The hidden state (`__in_val`, `__in_down`, `__in_prev`,
`__in_jp`, `__in_jr`) lives in the normal flat memory image, so it is in the
state hash, snapshots, rollback and replay like every other gameplay value.

## 3. Deadzone law

For an axis action with deadzone `d` (Q24.8 fixed):

```
if (v <= d && v >= -d) v = 0.0; else v = v;
```

That is `abs(v) <= d` becomes `0.0`, and any value strictly outside is kept
unchanged. The comparison is exact fixed math, with no interpolation and no
per-device differences. A deadzone of `0.0` only snaps exact zero. The
deadzone is applied **once**, after the raw merge (§4). Button actions have
no deadzone.

## 4. Up to 4 controllers and the merge rule

Raw device state has four controller rows (controllers 0..3). A missing or
disconnected controller is the all-zero row: neutral values, never an error.

**Merge rule (first nonzero contribution wins).** Contributions are checked
in this order:

1. keyboard bindings, in file order;
2. gamepad controllers 0, 1, 2, 3 in order; within one controller, gamepad
   bindings in file order;
3. touch bindings, in file order.

Each binding computes its contribution: keyboard/touch button = its `value`
when the bit is held; gamepad button = `value` when the button bit is set;
gamepad axis = `axis_raw * value` when the axis raw is nonzero. The first
binding with a nonzero contribution produces the merged raw value; later
bindings are ignored. The deadzone then applies once to that raw value.

With two controllers connected, controller 0 with `left_x = 1.0` and
controller 1 with `left_x = 0.5` merges to `1.0`; controller 0 neutral and
controller 1 at `0.5` merges to `0.5`. The same bindings apply to every
controller row; there is no per-controller selector in the map.

## 5. Device tables and raw layout

The keyboard key table (DOM `KeyboardEvent.code` names, bit index):

- `0..25`: `KeyA`..`KeyZ`
- `26..35`: `Digit1`..`Digit9`, `Digit0`
- `36..39`: `ArrowLeft`, `ArrowRight`, `ArrowUp`, `ArrowDown`
- `40..44`: `Space`, `Enter`, `Escape`, `Tab`, `Backspace`
- `45..50`: `ShiftLeft`, `ShiftRight`, `ControlLeft`, `ControlRight`,
  `AltLeft`, `AltRight`

Key bits `0..31` go in `keys_lo`, bits `32..50` in `keys_hi`. Modifier
`shift` checks ShiftLeft or ShiftRight, `ctrl` checks ControlLeft or
ControlRight, `alt` checks AltLeft or AltRight; `none` adds no check.

Gamepad buttons (16-bit mask, standard mapping indices):

`a`(0), `b`(1), `x`(2), `y`(3), `lb`(4), `rb`(5), `lt`(6), `rt`(7),
`back`(8), `start`(9), `l3`(10), `r3`(11), `dpad_up`(12), `dpad_down`(13),
`dpad_left`(14), `dpad_right`(15).

Gamepad axes (fixed Q24.8): `left_x`(ax0), `left_y`(ax1), `right_x`(ax2),
`right_y`(ax3).

Touch areas (8-bit mask): `left`(0), `right`(1), `up`(2), `down`(3),
`a`(4), `b`(5), `start`(6), `select`(7).

### Raw 23-word device frame

Hosts and device-stream files use one frame of 23 32-bit words:

```
keys_lo, keys_hi, touch,
p0_btn, p0_ax0, p0_ax1, p0_ax2, p0_ax3,
p1_btn, ..., p3_btn, p3_ax0, p3_ax1, p3_ax2, p3_ax3
```

Axis words are Q24.8 raw fixed bits (`1.0 = 256`, `0.25 = 64`, `-1.0 = -256`).
The web shim converts a Gamepad API axis in `[-1, 1]` with clamp, then
round-half-away-from-zero (`sign * floor(abs(v) * 256 + 0.5)`).

### Hidden baked pool

The lowered map pushes four rows of `__InputRaw` (capacity 4), 12 cells per
row, in this field order:

`magic_hi = 0x494E`, `magic_lo = 0x5054`, `btn`, `ax0`, `ax1`, `ax2`, `ax3`,
`klo0`, `klo1`, `khi0`, `khi1`, `touch`.

Rows 0..3 are controllers 0..3; row 0 also carries the keyboard/touch
chunks (`klo0/klo1` = low/high 16 bits of `keys_lo`, `khi0/khi1` =
low/high 16 bits of `keys_hi`). Axes are `fixed` cells (32-bit Q24.8 bits);
mask fields are `u16`. Hosts find the pool by scanning `lila_pool_count()` /
pool field count 12 / the magic pair and write it through the existing
`lila_pool_cell_write` export (Wasm) or `core.wr32` (native). Both mark
dirty pages, so the raw input and resulting action state are part of the
Merkle state hash. The native helper lives in `runtime/src/input_actions.zig`;
the Wasm module never imports it.

## 6. Host shims and what was tested

- **Native (`runtime/runner`)** — headless, no interactive window or live
  hardware keyboard/gamepad polling. It provides a keyboard shim driven by a
  text event script (`--keys file`: lines `<frame> <KeyName> down|up`) and a
  raw device stream (`--device file`: one 23-word frame per line, tokens hex
  `0x...` or signed decimal) for scripted gamepad/touch state. Both write the
  hidden raw pool; missing rows are neutral. This path is exercised by
  `scripts/test_input_actions.sh` (keyboard edges/modifiers, deadzone,
  controller merges, replay).
- **Web/Wasm (`web/input_actions.js` on `web/lila.wasm`)** — `createWebInput()`
  wires `keydown`/`keyup` (DOM `e.code`) and `blur`, polls the Gamepad API
  for up to four controllers (`poll()`), attaches pointer events to touch
  areas (`touchArea(el, area)`), and writes the raw frame through
  `lila_pool_cell_write` (`writeTo(ex, poolId)`). The pure mapping
  (keyboard bits, synthetic Gamepad objects with 0/1/2/4 controllers, touch
  bits) and the Wasm pool write are tested in Node by
  `scripts/input_shim_test.mjs`. The committed, unchanged `web/lila.wasm`
  runs the recorded v4 movie and matches the native state-hash chain in
  `scripts/input_actions_replay.mjs`.
- **Mobile/touch** — no real mobile browser/device is available in this
  environment. The touch-area bit mapping is tested in Node; the DOM pointer
  event listeners themselves were not run in a real browser or on a device.
- **Browser keyboard/Gamepad API hardware** — likewise not run in a real
  browser here; the shim's event/poll mapping and the Wasm pool integration
  are covered by Node tests, not by physical hardware.

## 7. Replay and movie format

No-map carts keep the existing LIR2 v3 movie format (12 bytes/frame) and
existing hashes/bytes. A cart with an `input_map` records LIR2 **v4**:
`magic "LIR2" | u32 version=4 | u32 frames`, then 104 bytes/frame:

```
u32 input_word | u64 stateHash(frame) | 23 * u32 raw device words
```

The raw words are recorded even when no `--device` stream is used (all
zeros). `runtime/runner --record` writes v4 for map carts; `--replay` reads
v3 and v4, writes each frame's raw words into the hidden pool before
`engine.frame()`, and checks the same hash chain. (`--replay` pulls audio as
before, so record a native replay movie with audio on.)

For the Wasm tier there is no audio pull in the guest: `--no-audio` on the
native side gives the matching hash definition (`--hashes-out` prints the
ABI `stateHash(ADDR_FRAME)` chain). `scripts/input_actions_replay.mjs` reads
the v4 movie's raw words, replays them through the unchanged `web/lila.wasm`
using `lila_input_set` + `lila_pool_cell_write` + `lila_frame`, and checks
the per-frame chain. The gate names both tested targets: native
`runtime/runner` and Wasm `web/lila.wasm` (under Node).

## 8. Feature-off guarantees and limits

- A cart with no `input_map` takes the old compile path unchanged: the tiny
  no-input demo is still 108 B, sha256 `d15544cb...`, matching `main` head
  `73916d3` (same pin as Slice 1). Existing golden state hashes are unchanged.
- `web/lila.wasm` and `runtime/wasm.wasm` are untouched: 983,715 B, sha256
  `cd8f103023376393a5c6d200415181d695d6799cfd2262cea61815f280a60d35`.
  The runtime Wasm code does not import the native input helper.
- The hidden names (`__InputRaw`, `__in_val`, `__in_down`, `__in_prev`,
  `__in_jp`, `__in_jr`, `__input_map_*`, `__input_action_*`) are reserved;
  do not declare them in game source.
- One input map per build (a second `input_map` directive is a compile
  error). Action names are compile-time atoms; the runtime has no map parser.
- Values are Q24.8 fixed with at most 2 decimal digits in the map; gamepad
  raw precision is 1/256 before binding scale.
