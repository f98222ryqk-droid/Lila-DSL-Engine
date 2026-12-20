# Animation timeline (Slice 6b)

`.lilaanim` is the named animation clip format. The compiler validates it and
lowers the active clip into hidden hashed state; the runtime never parses the
TOML. The editor panel draws the timeline and edits keyframes through the
existing undo stack.

## Format

TOML, one or more named clips, one active clip:

```toml
format = "lilaanim"
version = 1
name = "demo"
active = "loop"

[[clip]]
name = "loop"
duration = 12
loop = true

[[track]]
channel = "h"

[[keyframe]]
tick = 0
value = 0.5

[[keyframe]]
tick = 4
value = 2.5
```

- Top level: `format = "lilaanim"`, `version = 1`, `name` (identifier),
  `active` (must name a clip).
- `[[clip]]`: `name`, `duration` (integer ticks, 1..4096), `loop` (bool).
  Limits: 8 clips, 4 tracks per clip, 8 keyframes per track (32 total).
- `[[track]]`: `channel` is an identifier (not `tick`). Each track has at
  least two keyframes, sorted ticks, first tick 0, last tick = duration, no
  duplicate ticks.
- `[[keyframe]]`: `tick` (integer) and `value` (Q24.8 fixed or `ang` cell,
  written as a decimal number). Values stay exact integers: the stored raw is
  `round(value * 256)` in Q24.8 raw units, never a float at runtime.

A build uses one `anim_file "clip.lilaanim"` directive. The compiler bakes the
active clip into hidden hashed globals `arr u16[32] __anim_tick;` and
`arr fixed[32] __anim_val;`, an entity `AnimState { tick: u16, <channel>: fixed
... }`, and generated `__anim_init` / `__anim_update` entry points. The active
clip's keyframe ticks and values live in hashed state so timeline edits change
the next sim tick.

## Sampling and rounding rule

On each normal sim tick `__anim_update` runs for every `AnimState`:

1. `a.tick += 1` (wrapping `u16`).
2. `tk = a.tick % duration` when `loop = true`; otherwise
   `tk = min(a.tick, duration)` (end clamp).
3. Each channel starts at its first keyframe value. For every keyframe after
   the first with tick `<= tk`, the channel takes that keyframe's value.
   For each segment between consecutive keyframes `(t0, v0)` and `(t1, v1)`
   where `t0 < tk < t1`:

   ```
   raw = v0 + trunc((v1 - v0) * fixed(tk - t0) / fixed(t1 - t0))
   ```

   Here `v0`, `v1` are Q24.8 raw integers. `fixed(n)` is the Q24.8 value of
   integer `n` (`n * 256`), so `fixed(tk - t0) / fixed(t1 - t0)` is the exact
   rational fraction `(tk - t0)/(t1 - t0)` in Q24.8. `DIV_F` truncates toward
   zero on every backend (Zig VM, C AOT, LLVM AOT, Wasm SIMD); the result is
   an exact integer Q24.8 raw value. No float math is in this path, so all
   four runtimes agree bit for bit. Example: `h` from raw 640 to raw 256 over
   ticks 4..9, at tick 6 gives `640 + trunc((-384 * 512) / 1280) = 487`.
4. At a keyframe tick the exact keyframe value wins. At `tk = duration`
   (looping tick 0 endpoint, or clamped end) the last keyframe value wins.

## Named errors

Every `.lilaanim` failure is one of 30 named `E_ANIM_*` codes (documented in
`compiler/src/anim_format.rs`): `E_ANIM_SYNTAX`, `E_ANIM_MISSING_FORMAT`,
`E_ANIM_BAD_FORMAT`, `E_ANIM_MISSING_VERSION`, `E_ANIM_BAD_VERSION`,
`E_ANIM_BAD_FIELD`, `E_ANIM_MISSING_FIELD`, `E_ANIM_BAD_NUMBER`,
`E_ANIM_BAD_BOOL`, `E_ANIM_BAD_NAME`, `E_ANIM_BAD_CLIP`,
`E_ANIM_BAD_CHANNEL`, `E_ANIM_BAD_DURATION`, `E_ANIM_BAD_TICK`,
`E_ANIM_BAD_VALUE`, `E_ANIM_DUP_CLIP`, `E_ANIM_DUP_TRACK`,
`E_ANIM_DUP_TICK`, `E_ANIM_UNSORTED_TICK`, `E_ANIM_FIRST_TICK`,
`E_ANIM_LAST_TICK`, `E_ANIM_TICK_RANGE`, `E_ANIM_EMPTY_TRACK`,
`E_ANIM_NO_CLIPS`, `E_ANIM_NO_ACTIVE`, `E_ANIM_UNKNOWN_ACTIVE`,
`E_ANIM_CLIP_LIMIT`, `E_ANIM_TRACK_LIMIT`, `E_ANIM_KEY_LIMIT`,
`E_ANIM_DUP_FILE`. `lilac anim check <file>` reports the code; `lilac anim
dump <file>` prints a canonical summary.

## Timeline editor

The editor panel has a timeline control (`control: 9`, logical rect
`x=24, y=42, w=39, h=5`, two rows for the demo clip's `h` and `y` channels):

- one row per channel, keyframe markers at their tick, and a playhead at the
  current `AnimState.tick`;
- click a marker to select a keyframe, drag it horizontally to a new tick
  (clamped between its neighbours; first/last keyframes stay at 0/duration),
  and edit `TICK`/`VALUE` in the inspector;
- drag and inspector edits push onto the existing Ctrl+Z / Ctrl+Shift+Z undo
  stack (keyframe tick field 5, value field 6), and undo restores the exact
  old tick/value and next-tick sim state;
- timeline layout, selection, drag tick, viewport box motion and playhead are
  editor data in unhashed OutArena UI state, outside `c.mem`. Selecting a
  keyframe or moving the playhead changes 0 bytes of hashed state.

The demo viewport box in `demo/editor_kit.lila` is driven by the real clip
`demo/editor_anim.lilaanim`: `draw_anim_box(a)` draws at
`y = 12.0 + a.y` with height `a.h`, sampled per tick by `__anim_update`.

## Parity result

`scripts/test_anim_timeline.sh` proves with real numbers:

- (a) 26 distinct named `E_ANIM_*` compile-time errors rejected with their own
  code (14+ required);
- (b) four-runtime parity for the looping fixture (`tests/anim/anim_game.*`,
  `h`: (0,0.5),(4,2.5),(9,1.0),(12,3.0); `y`: (0,0.0),(4,4.0),(9,-2.0),(12,6.0)):
  at tick 2 (exact midpoint between keyframes 0 and 4) `tick=2 h_raw=384
  y_raw=512`; at tick 6 (non-even interpolation) `tick=6 h_raw=487 y_raw=410`;
  at tick 12 (wrap to tick 0) `tick=12 h_raw=128 y_raw=0`; at tick 14 (wrap to
  tick 2) `tick=14 h_raw=384 y_raw=512`. All four runtimes (Zig VM, C AOT,
  LLVM AOT, Wasm SIMD) agree on tuple and state hash at each tick;
- (c) non-loop clamp fixture (`tests/anim/anim_clamp.*`, `loop = false`) at
  tick 12 and tick 14 both clamp to duration 12: `h_raw=768 y_raw=1536` on Zig
  and Wasm SIMD;
- (d) dragging keyframe 5 from tick 4 to tick 2 changes the next-tick sim
  output (`pixels=28`, different state hash from the untouched control), and
  Ctrl+Z restores the exact old keyframe tick 4/value 6.00 and next-tick state;
- (e) selecting a keyframe and moving the playhead each change
  `diff_bytes=0/1351884` hashed bytes.
