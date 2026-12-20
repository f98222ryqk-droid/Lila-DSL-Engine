# `.lilascene` — the LILA scene format (Slice 1)

`lilascene` is the human-readable scene tree format. The compiler (`lilac`)
parses and validates it at **compile time** and bakes the fixed tree into an
ordinary `.libyte` cartridge. The runtime never reads or parses scene text.

## Why TOML

TOML was chosen over JSON because a scene is edited by hand in a text editor:

- Every field is on its own line with a `key = value` shape, so an error can
  name the exact line and a diff is easy to read.
- `#` comments let a designer annotate nodes and values without adding schema
  fields.
- Repeated `[[node]]` tables keep **file order**, which is also spawn order,
  without wrapping every node in a nested object.
- Strings are clearly quoted, numbers and arrays have no extra punctuation
  noise, and no dependency is needed: `compiler/src/scene_format.rs` contains
  a strict reader for this small subset.

The reader accepts top-level scalar keys, repeated `[[node]]` tables, quoted
strings, decimal numbers and arrays of numbers. Unknown keys, duplicate keys
and unknown tables are named errors, never ignored.

## Schema — version 1

```toml
format = "lilascene"   # optional; if present must be "lilascene"
version = 1            # required, the only version this compiler reads
name = "sample"        # optional scene/game title (default "scene")
width = 128            # optional game width 16..=1024 (default 128)
height = 96            # optional game height 16..=1024 (default 128)

[[node]]
name = "Root"          # required, non-empty, unique
parent = "Root"        # optional; must name an earlier node (root omits it)
type = "2D"            # required: "2D" or "3D"
position = [32.0, 32.0, 0.0]   # required transform, 3 numbers
rotation = [0.0, 0.0, 0.0]     # required transform, degrees, 3 numbers
scale = [2.0, 2.0, 1.0]        # required transform, 3 numbers

# optional visual block (needs shape or mesh; shape and mesh are exclusive)
shape = "box"          # "box" or "circle"
mesh = "torch_mesh"    # mesh reference (string), not with shape
material = "flat"      # "unlit", "flat", "toon" or "glow"
color = "#66CCFF"      # 6 hex digits, #RRGGBB

# optional gameplay block
collider = "box"       # "none", "box", "circle" or "capsule"
tag = "player"         # identifier
script = "wander"      # identifier (script hook name)
```

A full example is [demo/sample.lilascene](../demo/sample.lilascene).

### Rules

- **File order is fixed.** Nodes are saved, dumped and spawned in file order.
- **Parents come first.** A parent must appear before its child so spawn order
  equals file order. Unknown parents, cycles and forward parent references are
  named errors (`E_SCENE_UNKNOWN_PARENT`, `E_SCENE_CYCLE`,
  `E_SCENE_PARENT_ORDER`).
- **Transforms are Q32.32.** Decimal text is parsed into the locked Q32.32
  value (`raw = round(value * 2^32)`, the same rule as `runtime/src/q32.zig`).
  The model and saved text are exact and host-independent. Baking quantizes
  each value once, round-to-nearest, into the runtime's Q24.8 `fixed` cells
  (the existing entity transform representation). Rotation values are degrees;
  the bake converts them to the engine's `ang` grid (4096 units = 360 degrees)
  on the draw path.
- **Colors** are `#RRGGBB` (opaque; draw alpha is supplied by the runtime).

## Named errors

Every bad input reports `file:line: error[E_SCENE_*]: message`.

| Code | Meaning |
|---|---|
| `E_SCENE_SYNTAX` | malformed line, quote, table or directive |
| `E_SCENE_MISSING_VERSION` | no `version = 1` |
| `E_SCENE_BAD_VERSION` | version is not the integer 1 |
| `E_SCENE_UNKNOWN_TYPE` | node type is not `"2D"` or `"3D"` |
| `E_SCENE_DUP_NODE` | two nodes have the same name |
| `E_SCENE_UNKNOWN_PARENT` | `parent` names no node in the file |
| `E_SCENE_CYCLE` | parent chain loops |
| `E_SCENE_PARENT_ORDER` | parent appears after its child |
| `E_SCENE_BAD_NUMBER` | non-number, wrong array length, non-finite or out of range |
| `E_SCENE_MISSING_FIELD` | node/scene is missing a required field |
| `E_SCENE_BAD_FIELD` | unknown key, duplicate key or bad top-level value |
| `E_SCENE_BAD_COLOR` | color is not `#RRGGBB` |
| `E_SCENE_BAD_VISUAL` | bad shape/material, or shape/mesh conflict |
| `E_SCENE_BAD_GAMEPLAY` | bad collider, tag or script identifier |

## Two ways to compile a scene

```sh
# 1. Standalone: build the scene itself as a small game cart.
lilac build demo/sample.lilascene -o sample.libyte
lilac build --scene demo/sample.lilascene -o sample.libyte   # same door

# 2. Inside a game: the .lila names its scene file on its own line.
#    (see demo/scene_game.lila)
scene_file "sample.lilascene"
```

`scene_file "path"` resolves relative to the including `.lila` file, then the
current directory. The compiler splices the lowered LILA (render manifest,
`SceneNode` entity, `scene_spawn()` and `scene_draw_node(e)`) at that line;
the game calls `call scene_spawn();` from `init()` and `call scene_draw_node(n);`
from `draw()`. Existing `.lila` files that do not use the directive are
untouched.

### What the bake emits (no runtime change)

The lowered LILA uses only existing language and runtime features:

- one `SceneNode` entity type, with the node's full transform, type, visual
  and gameplay fields as ordinary entity fields (`x/y/z`, `rx/ry/rz`,
  `sx/sy/sz`, `ntype`, `shape`, `cr/cg/cb`, `material`, `collider`, `tag`,
  `script`, `mesh`);
- one `spawn SceneNode { ... }` per node, in file order, with `parent: nN`
  for children;
- a `render #scene` manifest with two analytic slots (`nodes` glow,
  `boxes` box); `scene_draw_node` submits one `drawq` row per visual node
  (mesh references draw through the box slot in this slice) with the node's
  color and scale;
- tag, script and mesh names become compact numeric ids assigned in first-use
  order, so no text reaches the cartridge.

Because every input becomes the same LILA source, the hand-built twin
`demo/scene_hand.lila` and the scene-built cart `demo/scene_game.lila` produce
the same state hash and the same rendered pixels (checked by
`scripts/test_scene_format.sh`).

## Save path

The save path lives in the compiler and does not need the runtime:

```sh
lilac scene check demo/sample.lilascene       # parse + validate
lilac scene dump  demo/sample.lilascene       # exact tree text (gate compares)
lilac scene save  demo/sample.lilascene -o out.lilascene
```

`save` writes canonical TOML: fixed field order, canonical Q32.32 decimals,
`#RRGGBB` uppercase, optional blocks omitted when absent. Load -> save ->
load -> save is byte-identical.

## Slice 1 scope

- Both `2D` and `3D` node types are stored and baked; the shared draw helper
  currently submits both through the analytic `drawq` plane. Mesh references
  ride as numeric ids and draw through the box slot; a mesh asset pipeline is
  a later slice.
- Rotation is stored on all three axes (`rx`, `ry`, `rz` as angle cells).
  Slice 3b draws box and mesh nodes through the oriented `drawq` box form:
  half extents are `sx * 4`, `sy * 4`, `sz * 4`, and the node's `rx`, `ry`,
  `rz` angle cells set the rotation (fixed-axis X then Y then Z, positive
  right-handed; see `docs/MOSAIC.md`). The circle node keeps the uniform
  `sx` radius.
- Gameplay fields are baked as compact ids/enums and are readable by game
  code through the `SceneNode` fields; a script-hook dispatcher is not added
  in this slice.
- `--corrupt-scene` is the gate's sabotage switch: it mutates the parsed tree
  (`first node position x += 1.0`) and prints a `CORRUPT scene:` line so the
  gate can assert the sabotage landed before requiring the comparison to fail.

## Slice 3c — native edit list and round trip

`lilac scene edit <file.lilascene> --edits <script.txt> -o <out.lilascene>`
loads, validates, applies a small line-oriented edit list, re-validates and
writes canonical TOML. One edit per line, `#` comments allowed:

```
Root.position = 40.0, 28.0, 0.0
Root.rotation = 0.0, 0.0, 45.0
Root.scale = 2.5, 1.5, 1.0
Root.color = "#FF8800"
Root.name = "Player"
Child.position = [4.0, 2.0, 0.0]
```

Fields are `name` (quoted string), `position` / `rotation` / `scale` (three
decimals, optional brackets) and `color` (`#RRGGBB` or quoted). Renaming a
node updates children's `parent` links; names are resolved live, so a rename
that later lines still refer to should be last. Errors use existing named codes
(`E_SCENE_BAD_FIELD`, `E_SCENE_BAD_NUMBER`, `E_SCENE_BAD_COLOR`, `E_SCENE_DUP_NODE`).
`demo/editor_edit.txt` applies the same fields as the web inspector, and
`scripts/test_editor_shell.sh` proves `edit -> check -> save` is canonical and
re-loads. The web page exports TOML in memory through the LILA export buffer;
the native CLI is the filesystem round-trip proof.

## Physics declarations (Slice 7)

Nodes may declare a physics body with `body = "dynamic" | "static"`,
`half = [hx, hy, hz]`, optional `mass`, `restitution` (0..1) and `friction`.
Dynamic bodies need positive mass; static bodies use mass 0 and act as solid
CCD/collision targets.

Top-level `[[joint]]` and `[[trigger]]` tables are validated at compile time:

```toml
[[joint]]
name = "door_hinge"
type = "hinge"          # hinge | slider | spring | distance | ball
a = "HingeDoor"
b = "world"             # "world" or another physics body node
anchor_a = [0, 0, 0]    # local to body a
anchor_b = [0, 1, 0]    # local to body b, or world when b = "world"
axis = [0, 1, 0]        # local to body a (hinge/slider)
lower = -0.4
upper = 0.4
motor_speed = 2.0
motor_force = 100.0     # spring adds stiffness, damping, length; distance adds length

[[trigger]]
name = "gate_volume"
center = [18, 1, 0]
half = [0.5, 0.5, 0.5]
```

Bad joint/trigger declarations fail with `E_SCENE_BAD_JOINT` /
`E_SCENE_BAD_TRIGGER`. Canonical `lilac scene save` round-trips these tables,
and scenes with no physics fields format and lower exactly as before.
