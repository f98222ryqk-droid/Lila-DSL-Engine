# Slice 4 — live inspector + time-travel debugger

The editor can pause the running game, step one simulation frame at a time,
scrub the last 64 frames read-only, edit the selected node while paused, and
overlay collider/hitbox wire boxes. The runtime lives in
`runtime/src/timeline.zig`; the host controls live in `web/editor_host.js`
and `web/editor_app.html`.

## Controls

- **Pause / Resume**: `lila_timetravel_pause` / `lila_timetravel_resume`
  (the panel button toggles). Pausing stops the simulation without advancing
  the frame counter.
- **Step**: `lila_timetravel_step` runs exactly one real `engine.frame()`
  from the live state and records that frame in the ring.
- **Scrub**: `lila_timetravel_scrub(frame)` restores the hashed state at a
  retained frame. The viewport is read-only while the viewed frame is older
  than the live frame; input/edit events are blocked in `ui_host.js` and
  `editor_host.js`. Scrubbing forward to the live frame returns to live.
- **Inspector edits**: position, rotation, scale and colour edits use the
  Slice 3d undo/redo stack. A real edit while paused starts a new branch:
  history before the edit is dropped, so retained slots never disagree with
  live bytes. Undo/redo after resume works through the same stack.
- **Overlay**: `lila_timetravel_overlay(on)` (`-1` toggles). Off by default.
  It appends oriented wire boxes (12 thin `drawq(#boxes, box, ...)` edges for
  the collider and a smaller set for the hitbox) for each `SceneNode` using
  the Slice 3b oriented box row. Overlay geometry exists only in the analytic
  draw plane (`drawq_plane`), outside `c.mem`.
- **Status**: the panel status text shows `S`/`D` (saved/dirty), `P`
  (paused), or `V` (viewing a scrubbed frame), then `F<frame>` and
  `D<depth>/64`. The HTML time-travel bar also shows the live frame, viewed
  frame, and ring depth.

Wasm exports: `lila_timetravel_{enable,enabled,disable,pause,resume,
toggle_pause,step,scrub,paused,read_only,live_frame,view_frame,depth,
window_first,overlay,overlay_on,ring_bytes,pool_bytes,pool_used}`.
LILA selectors 144–153 (`dom_ui_tt_*`) expose the same state to the app.

## Ring layout and memory cost

The ring stores byte-level deltas of the hashed SimArena, not 64 full
snapshots. All storage is static and outside `c.mem`:

| Part | Size |
|---|---:|
| 64 slots × 8 B (`frame u32`, `pool_off u16`, `pool_len u16`) | 512 B |
| delta pool | 8,192 B |
| sparse working shadow A (`addr u32, len u16, bytes`) | 5,120 B |
| sparse working shadow B | 5,120 B |
| **total `@sizeOf(Storage)`** | **18,944 B** |

18,944 B is 0.90% of the 2 MiB (`2,097,152 B`) image, under the 1% budget
(20,971 B). A compile-time check in `timeline.zig` rejects storage above
20 KiB. No `c.mem` pages are copied per frame.

A slot for frame `F` holds the delta from `F-1` to `F`:

```
addr u32 | len u16 | (old u8, new u8) * len
```

Only changed bytes are recorded. The editor scene changes only the frame
counter per frame, so its delta is 8 B (6 B header + 2 B pair): a full
64-frame ring uses 512 B of the 8,192 B pool. The two sparse shadows hold
only nonzero runs of the hashed state, used to compute diffs without a
second 1.3 MB copy.

The ring is fixed at 64 slots. When a 65th state arrives, `makeRoom` drops the
oldest slot and compacts the pool. At live frame 63 the ring holds frames
0..63 (depth 64, first 0); capturing live frame 64 drops frame 0 (depth 64,
first 1).

Exactness fallback: if the current nonzero state exceeds a 5,120 B sparse
shadow, or a single delta exceeds the 8,192 B pool even after dropping all
old slots, the ring rebases to the live state (`rebaseToCurrent`): history is
dropped, the live frame becomes the base slot, and remaining retained frames
stay exact. A paused state edit also rebases for the same reason.

## Determinism guarantees

- **Paused tick**: `engine.pausedTick()` resets the draw stream, runs only
  top-level `FN_UPDATE0` (the editor shell), then the draw phase. It skips
  entity updates, integration, area/raycast/solid passes, shake, audio, and
  does not touch `ADDR_FRAME`. Paused presentation ticks do not move hashed
  state unless the editor itself edits a node field.
- **Step**: restores live bytes if scrubbed, otherwise verifies the paused
  live state has not changed, then runs one normal `engine.frame()` and
  captures the new frame. Exactly one increment of the frame counter.
- **Scrub read-only**: `engine.drawOnlyTick()` runs only the draw phase; no
  update, input polling, or edits run. `dom_ui_tt_read_only()` blocks UI
  pointer/key input and host viewport pointer events.
- **Frame tracking**: `c.ADDR_FRAME` is part of hashed state and is restored
  to the viewed value during a scrub, so `timeline.zig` tracks the live
  frame separately (`live_f`). Scrub targets are validated against
  `[windowFirst, live_f]`; returning to `live_f` clears read-only mode.
- **Exact snapshots**: capture writes every byte in `[0..layout.simUsed())`
  that differs from the previous sparse shadow; restore writes both old/new
  values through `c.markRange`, so `lila_state_hash()` sees every restored
  byte. Scrubbing back and forward reproduces the same state hash as the
  original run.
- **Overlay isolation**: wire boxes are `drawq` rows in `drawq_plane`, which
  is not part of `c.mem` and never hashed or snapshotted. Toggling the
  overlay changes 0 bytes of hashed state.

## Gate proof (`scripts/test_time_travel.sh`)

The Node leg (`scripts/time_travel_test.mjs`) proves with real numbers:

(a) 100 frames straight vs 100 frames with pause/step in the middle: both
finish at frame 100 with the same state hash.
(b) Scrub from 100 to 40 equals a straight-to-40 reference hash and is
read-only; scrubbing back to 100 equals the no-scrub hash.
(c) Ring depth reaches 64 at frame 63, drops frame 0 when frame 64 arrives,
stays at depth 64 with window first 7 at frame 70; scrubbing before the
window is rejected.
(d) A paused inspector edit changes the transform hash at live frame 5,
reaches live on resume at frame 6, and Ctrl+Z after resume restores the
original transform hash with undo cursor 0.
(e) Toggling the overlay draws wire boxes (pixels change) while the state
hash is identical and 0 bytes differ across the 1,351,884 B hashed span.

The shell gate also runs a `--sabotage` leg: it corrupts one hashed byte
after every scrub restore, asserts the first line is
`SABOTAGE time-travel landed`, and requires proof (b) to fail and the Node
process to exit non-zero.
