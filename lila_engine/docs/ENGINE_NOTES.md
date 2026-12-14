# LILA engine notes — gameplay directives

Spawn directives added in the recent gameplay run. All go inside a
`spawn Name { ... }` init list. Each has its own layout cell, so no
directive can overwrite another.

## Movement and solids

**`size: w, h`** — width and height in pixels. Movers use it as the
collision box; bars and labels use it as the UI box.
```lila
spawn Wall { x: 30.0, y: 0.0, vx: 0.0, vy: 0.0, size: 4, 30, solid: true };
```
**`solid: true`** — marks the entity as a static blocker. It joins the
solids list used by movers and rays.
```lila
spawn Wall { x: 0.0, y: 60.0, vx: 0.0, vy: 0.0, size: 60, 4, solid: true };
```
**`move_and_slide: true`** — makes a mover use collision instead of plain
position integration. It moves 1 px at a time on each axis and stops flush.
```lila
spawn Player { x: 10.0, y: 10.0, vx: 2.0, vy: 0.0, size: 8, 8, move_and_slide: true };
```
**`slope: rise`** — gives a solid a sloped top. The left edge sits at the
solid's y; the right edge is `rise` pixels higher. A 45° slope has
`rise` equal to the solid width.
```lila
spawn Wall { x: 10.0, y: 60.0, vx: 0.0, vy: 0.0, size: 40, 40, slope: 40, solid: true };
```
**`slope_limit: percent`** — the steepest slope a mover can climb, in
percent. The default is 100 (45°). A steeper slope stops the mover at its
face.
```lila
spawn Wall { x: 200.0, y: 120.0, vx: 0.0, vy: 0.0, size: 40, 40, slope: 80, slope_limit: 100, solid: true };
```
**`gravity: g`** — adds `g` pixels per frame to `vy` before the slide
move. On floor contact `vy` becomes 0 and `grounded` becomes 1.
```lila
spawn Player { x: 110.0, y: 0.0, vx: 0.0, vy: 0.0, size: 8, 8, gravity: 2.0, move_and_slide: true };
```
**`ray: ox, oy, dx, dy, dist`** — one ray from `(ox, oy)` in direction
`(dx, dy)`, at most `dist` pixels. The parser expands the five values into
the `ray0`..`ray4` cells. The engine marches 1 px per step against solids.
```lila
spawn Ray { x: 0.0, y: 0.0, vx: 0.0, vy: 0.0, ray: 0, 10, 1, 0, 100 };
```

## Area signals

**`area: w, h`** — an axis-aligned area box. Each frame the engine tests
other positioned entities against it. Standing still inside calls neither
callback again.
```lila
spawn Zone { x: 120.0, y: 100.0, vx: 0.0, vy: 0.0, area: 40, 20, on_enter: on_enter, on_leave: on_leave };
```
**`on_enter: fn` / `on_leave: fn`** — named functions that run once per
crossing and receive the entity handle.
```lila
fn on_enter(p: Player) { enter_seen += 1; }
```

## UI layout

**`vbox: gap`** — a vertical container. Children stack downward, each
offset by the previous child's height plus `gap`.
```lila
spawn Tag { x: 40.0, y: 80.0, vx: 0.0, vy: 0.0, scale: 1.0, vbox: 6 };
```
**`hbox: gap`** — the same stack, but left to right.
```lila
spawn Tag { x: 10.0, y: 10.0, vx: 0.0, vy: 0.0, scale: 1.0, hbox: 10 };
```
**`anchor: name`** — plants the entity at one of nine screen anchors:
`top_left`, `top_center`, `top_right`, `mid_left`, `center`, `mid_right`,
`bottom_left`, `bottom_center`, `bottom_right`. Numbers 0..8 also work.
```lila
spawn Tag { x: 0.0, y: 0.0, vx: 0.0, vy: 0.0, scale: 2.0, anchor: bottom_right, margin: 8 };
```
**`margin: px`** — inward offset from the anchor edge.

**`bar: 0..1`** — a progress bar. It needs `size: w, h`; the filled width
is `w * bar`. The PPM writer emits it as flat sprite rectangles.
```lila
spawn Hud { x: 24.0, y: 200.0, vx: 0.0, vy: 0.0, scale: 1.0, size: 80, 10, bar: 0.5 };
```
**`label: #text`** — draws a text atom with the built-in 5×7 font.
```lila
spawn Tag { x: 0.0, y: 0.0, vx: 0.0, vy: 0.0, scale: 1.0, size: 16, 6, label: #HUD };
```

## Scene tree
**`parent: handle`** — attaches a child to the entity returned by an
earlier `spawn` expression. World positions add every ancestor offset.
```lila
let root = spawn Mov { x: 40.0, y: 60.0, vx: 0.0, vy: 0.0, scale: 1.0 };
spawn Mov { x: 0.0, y: 0.0, vx: 1.0, vy: 0.0, scale: 1.0, parent: root };
```

## Known limits

- The solids list is flat and holds at most **1024** solids (256 before
  v97). The engine rebuilds it every frame. There is no spatial grid. One
  solid too many is a NAMED refusal (`solids list: OVERFLOW latched (N
  solids requested, cap 1024)`, exit 5), never a silent drop — see
  `docs/ENGINE_MAP.md` section 8.
- **The interpreter's value stack holds 512 cells and one call may leave at
  most 512.** A statement `spawn` leaves its handle cell on the stack, so a
  loop of N spawns fills it. Over the cap the frame stops and the run exits 6
  with `stack: OVERFLOW latched (value stack full at 512 of 512 cells)` — it
  never runs on dropped values. Measured boundary: 501 spawns plus an 11-cell
  probe spawn fits (peak 512); 502 refuses.
- A cart may declare at most **32 area boxes** (`area: w, h` entities). Each
  box keeps its own inside edge, so overlapping and disjoint boxes all count
  their own enter/leave. Above 32 the run refuses by name (`areas: OVERFLOW
  latched (N area boxes requested, cap 32)`, exit 7) — never a dead box.
- The label font covers A–Z, 0–9, space, `.`, `-`, `:`, `%`. Lowercase and
  other symbols draw the fallback swatch.
- PPM sprites are flat colour. They are axis-aligned rectangles; rotation
  and texture sampling are ignored.
- Area callbacks are fire-and-forget; a return value is not read. The
  handle has no type field, so a callback cannot tell which entity type
  crossed. The cart must do its own shape or type checks.
