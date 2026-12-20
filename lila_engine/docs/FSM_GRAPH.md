# Slice 6a — FSM state graph

The `.lilafsm` text format, its compile-time `E_FSM_*` errors, the per-tick
order, the in-engine graph editor and the clip-time-driven animation output.
All sim state lives in hashed `c.mem`; the graph layout/selection lives in the
OutArena `.ui` plane and never writes `c.mem`.

## Format (`.lilafsm`, TOML subset)

Dev-time only. `lilac` parses the file, validates it against the game's
`.lilainput` action map, lowers it to ordinary LILA and never ships the text.
A game with no `fsm_file` takes the old code path byte-for-byte (0 B graph cost).

```toml
format = "lilafsm"
version = 1
name = "hero"
initial = "idle"          # must be a declared state name

[[state]]
name = "idle"             # unique, [A-Za-z_][A-Za-z0-9_]*
clip = "idle_loop"        # animation clip name (logical; no skeleton yet)
loop = true               # false clamps clip time at 4.0 instead of wrapping
speed = 1.0               # > 0, at most 2 decimal digits (Q24.8 exact)

[[transition]]
name = "start_run"        # unique transition name
from = "idle"             # declared state; from != to (no self transitions)
to = "run"                # declared state
trigger = "next"          # action name in the input map (or built-in action)
conditions = ["move_x > 0.25"]   # optional, up to 4: action op number
```

Limits: 16 states, 16 transitions, 4 conditions per transition. Conditions are
`action op number` with `op` in `< <= > >= == !=`, and the action must exist in
the input map. Unknown keys, duplicate keys/names, bad numbers/bools/names,
dangling `from`/`to`/`initial`, self transitions and limit overflows are errors,
never ignored.

### Named errors

`lilac fsm check file.lilafsm --input map.lilainput` reports
`file:line: error[E_FSM_*]: message`. The 27 codes in
`compiler/src/fsm_format.rs` are:

| Code | Meaning |
|---|---|
| `E_FSM_SYNTAX` | line is not `key = value`, a table header or a comment |
| `E_FSM_MISSING_FORMAT` | no top-level `format` |
| `E_FSM_BAD_FORMAT` | `format` is not `"lilafsm"` |
| `E_FSM_MISSING_VERSION` | no top-level `version` |
| `E_FSM_BAD_VERSION` | `version` is not `1` |
| `E_FSM_BAD_FIELD` | unknown key, or key in the wrong table |
| `E_FSM_MISSING_FIELD` | a required key is absent |
| `E_FSM_BAD_NUMBER` | number is not a finite decimal with <= 2 decimals |
| `E_FSM_BAD_BOOL` | `loop` is not `true`/`false` |
| `E_FSM_BAD_NAME` | invalid state/transition/initial name |
| `E_FSM_BAD_SPEED` | `speed <= 0` |
| `E_FSM_BAD_CLIP` | invalid clip name |
| `E_FSM_BAD_TRIGGER` | invalid trigger action name |
| `E_FSM_BAD_CONDITION` | condition does not parse as `action op number` |
| `E_FSM_DUP_STATE` | duplicate state name |
| `E_FSM_DUP_TRANSITION` | duplicate transition name |
| `E_FSM_UNKNOWN_FROM` | transition `from` is not a declared state |
| `E_FSM_UNKNOWN_TO` | transition `to` is not a declared state |
| `E_FSM_UNKNOWN_INITIAL` | `initial` is not a declared state |
| `E_FSM_SELF_TRANSITION` | transition `from == to` |
| `E_FSM_UNKNOWN_ACTION` | trigger/condition action is not in the input map |
| `E_FSM_NO_STATES` | zero `[[state]]` tables |
| `E_FSM_NO_INPUT_MAP` | an FSM directive needs an input map to validate actions |
| `E_FSM_DUP_FILE` | more than one `fsm_file` directive in a game |
| `E_FSM_STATE_LIMIT` | more than 16 states |
| `E_FSM_TRANSITION_LIMIT` | more than 16 transitions |
| `E_FSM_CONDITION_LIMIT` | more than 4 conditions on one transition |

`lilac fsm dump file.lilafsm [--input map]` prints the validated graph.

## Lowering and runtime

`lilac` lowers the graph into plain LILA (no runtime parser, no new engine op):

- hidden `arr u8[16] __fsm_trig` (action index per transition; user LILA may
  overwrite it, which is how the graph editor edits a trigger),
- `entity FsmState { state: u8 clip: fixed speed: fixed loops: u8 }`,
- `__fsm_init`: spawn one `FsmState` in `initial` with clip 0, and fill
  `__fsm_trig[t]` with the trigger action's index,
- `__fsm_update`: advance clip, wrap/clamp, evaluate transitions.

Because `__fsm_update` is ordinary LILA compiled through LILA-SSA, all FSM
fields live in hashed `c.mem`; replay reproduces state and clip exactly.

### Per-tick order

The compiler orders the generated hooks before game code:

1. input init (`__input_map_init`)
2. FSM init (`__fsm_init`)
3. input update (`__input_map_update`): raw device -> actions -> `__in_jp`
4. FSM update (`__fsm_update`)
5. game `update()` (reads `FsmState.state`/`clip`/`speed`/`loops`)
6. `draw()` (present frame)

Inside `__fsm_update`, for each `FsmState`:

1. `clip += speed`
2. if `clip >= 4.0`: `clip -= 4.0` when `loops == 1`, else clamp `clip = 4.0`
3. evaluate transitions in file order; the first transition with
   `fired == 0 && state == from` whose trigger action was just pressed
   (`__in_jp[__fsm_trig[t]] != 0`) and whose conditions all hold
   (`action_value(#a) op value`) changes `state = to`, resets `clip = 0.0`,
   copies the target state's `speed` and `loops`, and sets `fired = 1`.

`lilac fsm check` validates triggers/conditions against the input map after all
files are parsed, so `fsm_file` may appear before or after `input_map`. The
`.lilafsm` path is added to `Source.files` for dependency tracking.

## Graph editor

`demo/editor_fsm.lilafsm` gives the editor three states (`idle`/`run`/`jump`)
and two transitions (idle -> run `fsm_next`, run -> idle `fsm_prev`). The demo
adds the `K_GRAPH` control (cell `ctl_id 12`, layout rect `x=12,y=2,w=10,h=38`
in the editor's logical layout; layout coordinates map to the 64x48 panel by
`W/game_w`, `H/game_h`).

- One box per state at its stored position; an arrow per transition; the
  current state (`dom_ui_fsm_set_current(f.state)` from `draw()`) is yellow
  `(1.0,0.85,0.10)`, the selected state cyan `(0.30,0.85,1.0)` with a white
  border, idle states blue `(0.22,0.32,0.52)`.
- Click a state box selects it (`selKind=1`); click an arrow selects the
  transition (`selKind=2`; overlapping arrows pick the lowest transition index).
- Selecting a transition loads its trigger name into inspector field 0.
  Editing the name marks the graph dirty (`dom_ui_fsm_dirty` = 1) and updates
  `__fsm_trig[t]` in LILA; the next tick after the new trigger action fires
  takes the edited transition.
- Pan with middle-button drag on the panel or named actions `graph_pan_left`
  (`KeyA`/D-pad left) and `graph_pan_right` (`KeyD`/D-pad right). Pan and node
  positions are OutArena `.ui` data (`dom_ui_fsm_*` selectors 154..164, Wasm
  exports `lila_ui_fsm_*`), never in `c.mem`.
- Selectors: `dom_ui_fsm_set_counts`, `set_node`, `set_edge`, `set_current`,
  `sel_kind`, `sel_index`, `dirty`, `set_dirty`, `clear_dirty`, `pan`,
  `sel_changed`; Wasm host exports also include `lila_ui_fsm_set_node` so the
  gate can move node positions directly.
- Input map: 14 actions / 29 bindings; new editor actions `fsm_next` (KeyF/x),
  `fsm_prev` (KeyR/b), `graph_pan_left` (KeyA/D-pad left) and
  `graph_pan_right` (KeyD/D-pad right).

## Animation output

There is no skeleton yet. `demo/editor_kit.lila` and the parity fixture draw one
oriented box through the existing `drawq(#boxes, box, ...)` row whose height
and y offset follow `FsmState.clip` (and colour follows `FsmState.state`).
`tests/fsm/fsm_game.lila` saves `state` and raw `clip` into SRAM so every
runtime can be compared.

## Four-runtime parity result

`tests/fsm/fsm_game.*` uses actions `go` (KeyE), `jump` (KeyG), `back` (KeyQ)
and axis `move_x` (KeyA/KeyD); transitions idle -> run (`go` and `move_x > 0.25`),
run -> jump (`jump`), jump -> idle (`back` and `move_x <= 0.0`). A 24-frame
raw-device stream (recorded to LIR2 v4) is replayed:

| Runtime | Frame N=8 state / clip raw | Hash (ABI) |
|---|---|---|
| Zig VM (`--replay` 24/24 MATCH; `--state-hash-abi`) | `2 1024` (jump, clip 4.0 clamped) | `0xBE26C923B5FDBB38` |
| C AOT (`--aot`) | `2 1024` | `0xBE26C923B5FDBB38` |
| LLVM AOT (`--aot`) | `2 1024` | `0xBE26C923B5FDBB38` |
| Wasm SIMD (`scripts/fsm_replay.mjs`) | `2 1024` | `0xBE26C923B5FDBB38` |

At N=12 the state is idle (`0`) and clip raw is `256` (clip 1.0, idle speed 1);
the oriented box changes 28 pixels between frame 5 (jump clip 0.0) and frame 6
(jump clip 4.0), proving clip time drives the visible output. The graph gate
(`scripts/test_fsm_graph.sh`) reports 22 distinct `E_FSM_*` codes (need 14+),
11/11 Node graph checks with the current-state highlight moving from box 0
(yellow `255,217,26`) to box 1, the trigger edit changing the next-tick
transition, and 0/2,097,152 changed hashed `c.mem` bytes when node positions
and pan change.
