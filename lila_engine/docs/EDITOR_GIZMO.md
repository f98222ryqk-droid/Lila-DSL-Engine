# Editor transform gizmo and undo (Slice 3d)

Slice 3d adds a translation gizmo, viewport picking/drag, Alt snap, and a
bounded undo/redo command stack to the Slice 3c editor (`demo/editor_kit.lila`,
`web/editor_host.js`, `runtime/src/ui_controls.zig`, `runtime/src/wasm.zig`).

All gizmo geometry, drag state, picking data, and undo steps live in the
OutArena `.ui` state (`ui_controls.State`), never in `c.mem`. They are
presentation-only and outside the hashed game state.

## Gizmo geometry

For the selected scene node at world origin `O = (x, y, z)` (Q24.8 raw cells),
the editor draws three axes along world X, Y and Z:

| constant | value |
|---|---|
| `GIZMO_LEN` | `8.0` scene units (origin to handle centre) |
| handle box half extent | `0.7` scene units |
| axis line half thickness | `0.12` scene units |
| handle colours | X red `#FFFF0000`, Y green `#FF00FF00`, Z blue `#FF0000FF` |

For axis `a` with unit vector `e_a`:

- axis line box: centre `O + 4.0 * e_a`, half extents `(4.0, 0.12, 0.12)`
  permuted onto the axis;
- handle box: centre `H_a = O + 8.0 * e_a`, half extents `(0.7, 0.7, 0.7)`;
- both use the Slice 3b oriented box row `drawq(#boxes, box, x, y, z,
  hx, hy, hz, rx, ry, rz, col)` through the same Mosaic draw path as scene
  boxes (rotation `0, 0, 0` for the world-aligned gizmo). The editor box cap is
  16; three scene nodes plus six gizmo rows use 9 rows.

## View-projection matrix

The viewport uses the Mosaic analytic pinhole camera and its existing
`cam3` registers (`lila_mosaic.frameFromDrawq` camera law):

- camera position `C = (Cx, Cy, Cz)`, read as Q24.8 registers `/ 256`;
- camera looks along world `+Z` (demo `cam3` yaw = pitch = 0; the analytic
  pinhole uses position only);
- viewport `w = 128`, `h = 96` game pixels;
- horizontal half-tan `ut = 1.0` (fov 90 degrees), vertical half-tan
  `vt = h / w = 0.75`, square pixels;
- pixel step `du = 2 * ut / w`, `dv = 2 * vt / h`.

View matrix (world -> camera):

```text
V = [ 1  0  0  -Cx
      0  1  0  -Cy
      0  0  1  -Cz
      0  0  0   1 ]
```

Projection matrix (camera -> clip, `w_clip = z_cam`; the A/B row only remaps
depth for clipping and is not used by picking):

```text
P = [ 1/ut   0     0    0
      0     1/vt   0    0
      0      0     A    B
      0      0     1    0 ]
```

View-projection:

```text
VP = P * V = [ 1/ut   0     0   -Cx/ut
                0    1/vt   0   -Cy/vt
                0     0     A   B - A*Cz
                0     0     1      -Cz ]
```

For a world point `p`, clip `(xc, yc, zc, wc) = VP * (p, 1)`; with
`wc = p.z - Cz > 0`, normalised device coordinates are `xc/wc, yc/wc`. A
pixel-centre screen position `(px + 0.5, py + 0.5)` maps to:

```text
u = -ut + du * (px + 0.5)
v =  vt - dv * (py + 0.5)
```

and world point `p` projects to pixel-centre coordinates:

```text
px_screen = ((p.x - Cx) / (p.z - Cz) + ut) / du - 0.5
py_screen = (vt - (p.y - Cy) / (p.z - Cz)) / dv - 0.5
```

## Inverse and camera ray

`VP^-1` unprojects clip coordinates back to world space. For picking only the
direction is needed. Invert the `P`/`V` factors:

```text
V^-1 = [ 1 0 0 Cx
         0 1 0 Cy
         0 0 1 Cz
         0 0 0 1 ]

P^-1 maps (x_ndc, y_ndc, ..., w_clip) to camera space with x_cam = x_ndc * ut
* z_cam and y_cam = y_ndc * vt * z_cam.
```

For pixel `(px, py)`, the inverse gives the ray origin and direction used by
`screenRay` in `runtime/src/ui_controls.zig`:

```text
ndc_x = 2 * (px + 0.5) / w - 1
ndc_y = 1 - 2 * (py + 0.5) / h

u = ndc_x * ut = -ut + du * (px + 0.5)
v = ndc_y * vt =  vt - dv * (py + 0.5)

ray origin    R0 = C = (Cx, Cy, Cz)
ray direction Rd = (u, v, 1)                  (world space, z_cam parameter)
wire point    R(t) = C + t * (u, v, 1),  t > 0
```

This is identical to the Mosaic tile ray `(u, v, 1)` from `mosaic.zig`, so
picking uses the same camera and viewport transform as the rendered frame.

## Screen-to-world handle picking and tolerance

On viewport pointer down, host code maps the CSS pointer position to game
pixels and calls `lila_ui_gizmo_pointer_down(px, py)`. The runtime tests each
handle:

1. Compute handle centre `H_a = O + 8.0 * e_a` from the selected node origin.
2. Project `H_a` with the forward formula above; skip if `H_a.z - Cz <= 0`.
3. Compute squared pixel distance `d2 = (sx - px)^2 + (sy - py)^2`.
4. A handle is a hit when `d2 <= GIZMO_TOL_PX^2`, with
   `GIZMO_TOL_PX = 9.0` game pixels (at the 512-pixel-wide CSS viewport this is
   36 CSS pixels; the 9-pixel radius covers the ~2.2-pixel projected handle
   box plus a comfortable grab margin).
5. The nearest hit wins; ties go to the lower axis index. No hit returns `-1`
   and starts no drag. A pointer far from every handle therefore misses and
   creates no undo step.

## Drag and snap

Pointer down on a hit handle stores the before position (raw Q24.8 cells for
all three axes), the picked axis, and the ray/plane intersection parameter.
The drag plane always contains the selected axis line and passes through the
node origin:

- X or Y axis: plane `z = O.z` (normal world Z), which the camera ray always
  crosses because `dir.z = 1`;
- Z axis: plane `x = O.x` or `y = O.y`, whichever ray direction component has
  the larger magnitude at pointer down.

On pointer move, the runtime intersects the current pointer ray with that
stored plane, takes the axis coordinate `hit[axis]`, and computes:

```text
delta       = hit[axis] - start_param
candidate   = before[axis] + delta
raw         = round(candidate * 256)
snapped_raw = floor((raw + 32) / 64) * 64      (when snap is held)
after       = before with only after[axis] = (snapped_raw if snap else raw)
```

Because `after` copies the other two axes from the raw before values, a drag
along X changes only X. `Alt` held makes `snap_toggle` pressed
(`action_pressed(#snap_toggle)`), which sets the runtime snap flag; snapping
an absolute position to 64 Q24.8 cells gives exact `0.25` scene-unit
multiples. The app applies `after` to the selected node each frame, marks the
editor dirty, and the Mosaic viewport redraws during the drag.

Pointer up marks the drag released; the app applies the final position and
calls `dom_ui_gizmo_finish()`, which pushes exactly one undo command for the
completed drag (`before` and `after` raw positions, source = drag).

## Undo/redo command stack

`ui_controls.State` holds a fixed `undo[64]` array of `UndoStep` records, plus
`undo_count` and `undo_cursor` (number of applied commands). The stack lives
in OutArena `.ui`, outside `c.mem`.

Each step stores:

- `field`: `0` name, `1` position, `2` rotation (ang cells), `3` scale,
  `4` colour (RGB cells), `-1` empty;
- `node`: scene node index;
- `before[3]` / `after[3]`: raw Q24.8 fixed cells or raw integer cells;
- `before_name[48]` / `after_name[48]` with lengths for NAME edits;
- `source`: `0` inspector edit, `1` gizmo drag;
- `frame`: coalescing timestamp.

Inspector edits from Slice 3c call `dom_ui_undo_begin/before/after/commit` and
are coalesced with the previous inspector step on the same node and field
within two frames, so typing one field value is one undo step. Gizmo drags
never coalesce. Both flow through the same `undoPush` and `undoPop` code.

- `dom_ui_undo_pop()` applies `before` of the step below the cursor
  (`Ctrl+Z`); `dom_ui_redo_pop()` applies `after` of the step at the cursor
  (`Ctrl+Shift+Z`). A new edit or drag truncates any redo tail.
- When a 65th step is pushed, the oldest step is shifted off the front and
  `undo_count` stays 64. The oldest step is dropped.
- Undo/redo only change node cells through the app; the raw before values are
  written back exactly, so transform cells return byte-identical values.

### Transform-cell hash

`lila_ui_transform_hash()` is a read-only Wasm export used by the gate. It
computes FNV-1a (64-bit) over every live SceneNode (entity type 0 in
scene-lowered carts) 64-byte dense row in index order (Slice 6a narrowed it
from every entity type so FsmState clip ticks do not move it). Transform fields (`x,y,z,rx,ry,rz,sx,sy,sz`) live in those
dense rows, so an undo that restores the scene transforms byte-for-byte gives
the exact hash seen before the drag.

## Named actions (`demo/editor_kit.lilainput`)

| action | keyboard | gamepad |
|---|---|---|
| `gizmo_drag` | `KeyG` | `a` |
| `undo` | `KeyZ` + `ctrl` | `back` |
| `redo` | `KeyZ` + `ctrl+shift` | `y` |
| `snap_toggle` | `AltLeft`, `AltRight` | `lt` |

`editor_kit.lila` uses only named action calls (`action_pressed`,
`action_just_pressed`); it contains no raw key or mouse codes. Viewport
pointer events are handled by `web/editor_host.js` and forwarded to the Wasm
gizmo exports; the `.lilainput` format has no mouse device. The compiler's
input map now accepts the combined modifier string `"ctrl+shift"` for redo.

## Host/Wasm exports used by the editor host

- `lila_ui_gizmo_pointer_down(x, y) -> axis (-1 miss, 0 X, 1 Y, 2 Z)`
- `lila_ui_gizmo_pointer_move(x, y) -> changed`
- `lila_ui_gizmo_pointer_up() -> released`
- `lila_ui_gizmo_axis()`, `lila_ui_gizmo_active()`
- `lila_ui_gizmo_origin_x/y/z()` (selected node origin synced by the app)
- `lila_ui_undo_steps()`, `lila_ui_undo_cursor()`
- `lila_ui_transform_hash()`

The Node gate `scripts/test_editor_gizmo.sh` drives these through synthetic DOM
events and proves: only-X drag, exact 0.25 Alt snap, byte-identical transform
hash after undo, redo re-apply, 64-step bound with the oldest step dropped, and
a far-pointer pick miss.

Real-browser leg `editor_app` in `scripts/test_browser_pages.sh` (Playwright
Chromium, see `docs/BROWSER_GATE.md`) now proves in a real browser: pointer
capture on `pointerdown` (released on `pointerup`), real mouse drags on the X,
Y and Z axis handles, a drag that keeps tracking after the pointer leaves the
canvas, real Alt-held snap to an exact 0.25 multiple (`44.25`), undo/redo,
inspector text focus and typing, timeline layout and controls, material range
keys and clipboard export. The grid is 128x96 with 1 gp = 1 canvas pixel at
DPR 1.

Gizmo colours (Slice 18): the in-scene gizmo boxes (`0xFFFF0000`/
`0xFF00FF00`/`0xFF0000FF`) and wire boxes are still drawn by the cart, but the
default Mosaic night-sky depth fog mixes them toward the sky. There is no
per-primitive fog switch and no colour headroom above 1.0 that survives the
fog, and changing `present.defaults()` would move golden hashes. So
`web/editor_host.js` `paintViewport()` now draws a screen-space overlay after
`lila_present_frame`: for a selected node (`lila_ui_tree_index(0) >= 0`) it
projects origin + 8 on each axis with the same camera law and stamps 3-px
lines and 5x5 handle squares (with a dark ring) in pure RGB `[255,0,0]`,
`[0,255,0]`, `[0,0,255]` into the RGBA copy before `putImageData`. The wasm
and the cart are untouched. Measured in Chromium: axis tips/mid-lines read
exact `[255,0,0]`, `[0,255,0]`, `[0,0,255]` and vanish on Escape (scene
colours return, ~[108..151, 132..152, 155..176]). The Node `captureMosaic`
checks still see the in-scene gizmo pixels; the real-browser gate asserts the
pure RGB axis colours and the `editor_app` sabotage (fog-grey colour table
served in `editor_host.js`) must make that exact assertion fail.
