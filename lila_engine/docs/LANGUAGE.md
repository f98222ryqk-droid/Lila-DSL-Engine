# The LILA Language — Reference (v7)

LILA (**L**ightweight **I**nteger **L**anguage for **A**rcade) is a strict,
compile-time-compiled DSL for deterministic 2D arcade games. A game is one
`.lila` file; the compiler (`lilac`) turns it into one `.libyte` binary that
runs identically on the native (Zig) and WebAssembly runtimes.

## Philosophy

- **Integers only.** All spatial math is Q24.8 fixed-point (`i32`, 8
  fractional bits). `1.5` compiles to the integer `384`. This buys
  bit-perfect cross-platform determinism and branch-free wrapping.
- **Names are compile-time.** Resources are `#atoms` — interned, indexed,
  and gone after compilation. The only strings in a game are `text {}`
  labels.
- **Data layout is the compiler's job.** You declare fields with widths
  (`hp: u4`); the compiler computes bit offsets, dense/cold placement, and
  emits the integration code.

## Source layout

Declarations may appear in any order (fns must be defined before referenced
by `scene`/`table` blocks at check time — order in the file is otherwise
free):

```lila
game { title: "MY GAME"  width: 512  height: 512  wrap: true
       world_w: 4096  world_h: 512          // v7: scrolling world (optional)
       capacity { entities: 2048 } }
key     { #left, #right, #up, #fire }
sound   { #shoot, #boom }
text    { #score_label: "SCORE", #over: "GAME OVER" }
scene   { #play: start_play, #over: start_over }
sprite  #ship (12) { poly [ 0,-12, 8,10, 0,5, -8,10 ] fill: 0x66CCFF grad: 0x3366AA }
music   #track { bpm: 150
                 square: [ C4 . E4 . G4 . E4 . ]
                 tri:    [ C2 . . . G1 . . . ]
                 noise:  [ . . x . . . x . ] }
sfx     #shoot { wave: square  freq: 880  sweep: -1200  decay: 10  vol: 10 }
anim    #bob   { keys: [ (0,0), (32,80), (64,0) ] }
global  { score: u16 = 0  lives: u = 3  px: fixed = 256 }
entity  Bullet { x: fixed  y: fixed  vx: fixed  vy: fixed  ttl: u8 = 60
                 cold kind: u2 = 0 }
table   behaviors { 0: drift, 1: sine, 300: chase }
fn init() { spawn Player; goto(#play); }
```

### `table` — behavior dispatch (v55: u16 keys)

`table NAME { key: fn, ... }` declares a dispatch table. Keys are u16
integers, `0..65535` (a key outside the range fires at parse time);
up to 65535 entries (distinct keys — a duplicate key fires by name: one
key, one entry, one dispatch). Keys `0..255` ride the legacy wire
section; anything above — or a table with more than 255 entries —
forces the cart's wire version to v15 and rides the wide dispatch
trailer (see SPEC.md). The dispatch site: `call NAME[key_expr](e);`
with an int-typed key expression — the runtime masks it to its low 16
bits (an int key outside 0..65535 wraps modulo 2^16). MISS LAWS: an
unmapped key in `0..255` calls fn 0 (the legacy zero-fill law, frozen);
an unmapped wide key skips the dispatch entirely (the miss is counted —
`lila_table_misses` reads the diagnostic). Hosts can read, rebind, and
grow the mapping at runtime (`lila_table_count/get/set` — a fresh load
resets to the cart's baked table).

### `capacity` (v6): declare what the game needs

`game.capacity.entities` is the number of live-entity slots per type the
game is built for (default 512, range 16..65535). It is written into a v2
`.libyte` header and checked at load: an engine build whose profile has
fewer slots rejects the file with a typed error instead of silently
clamping spawns. Build the engine to match with
`scripts/build_engine.sh big` (2048 slots) / `huge` (4096) or custom
`max_ent=...` overrides — see the repo README, *Engine profiles*.

### `world_w` / `world_h` (v7): scrolling worlds

The screen (`width`/`height`) is the VIEWPORT; the world is the simulation
bounds. Declare a world larger than the screen and drive the viewport with
`camera(x, y)` — positions, wrap masks, spawns, everything stays in world
coordinates; the renderer subtracts the camera and the starfield parallaxes
against it. Defaults: world == screen (a fixed-camera game — byte-compatible
with v1/v6 files). Limits: 16..32768 per axis; power-of-two per axis when
`wrap: true`.

## Types

| Type | Meaning | Storage |
|---|---|---|
| `fixed` | Q24.8 fixed-point (i32, `>> 8`) | 32 bits |
| `uN` / `sN` (N = 1..16) | bit-packed integer | N bits |
| `u` / `s` | width inferred from initializer (min 4 bits) | inferred |
| `bool` | flag | 1 bit |
| `ang` | angle: u16, 4096 units = 360° | 16 bits |
| `f32` / `f64` | software-IEEE float, opt-in (see the F32 section) | 32 / 64 bits |
| `i64` / `u64` | 64-bit integer scalars (v54; see the I64/U64 section) | 64 bits |

Rules: `fixed ⊕ fixed → fixed`; `int ⊕ int → int`; **int widens to fixed**
implicitly in mixed arithmetic, comparisons, and assignments (like C's
`int → double`). `bool` only combines via `&& || !` and comparisons. `ang`
converts with `ang(x)`; `sin`/`cos` take `ang` and return `fixed`. The
WIDE types (`f32`, `f64`, `i64`, `u64`) are STRICT: each mixes with
nothing implicitly — cast explicitly (`f32()`, `f64()`, `i64()`, `u64()`,
`int()`, `fixed()`); see their sections for the exact lattices.

Literals: `42`, `0x3AF` (u32 ints); `1.5`, `-0.25` (fixed, max 2 decimals);
`true` / `false`. Hex colors are `0xRRGGBB` in sprite fills (alpha is baked
opaque) and `0xRRGGBBAA` in draw calls.

## #Atoms

`#name` is a compile-time resource symbol. Each domain keeps its own index
table; compiled code references positions, never strings:

| Domain | Declared in | Used by |
|---|---|---|
| key | `key {}` | `key(#x)` |
| sound | `sound {}` | `sfx(#x)` |
| text | `text {}` | `draw_text(#x, …)` |
| scene | `scene {}` | `goto(#x)` |
| sprite | `sprite #x …` | `draw(#x, …)` |
| music | `music #x …` | `music(#x)` |
| anim | `anim #x …` | `anim(#x, t)` |

Using an atom in the wrong domain, or an undeclared one, is a compile error.

### Text locale variants (v56 — the loc-ready text table)

`text {}` entries may carry a `@N` locale tag: an override of the SAME
text handle for locale N (1..=63; locale 0 is the un-suffixed default —
and the fallback):

```lila
text {
  #greeting: "Hello",        // locale 0 — the default AND the fallback
  #greeting@1: "Bonjour",    // locale 1
  #greeting@2: "Hola",       // locale 2
}
```

The laws:

- **One handle, many strings.** `draw_text(#greeting, x, y, rgba)` is
  unchanged — the active LOCALE selects which string draws. The atom
  still compiles to its text-table position; variants never shift a
  handle.
- **The fallback law.** Every handle resolves at every locale: a locale
  that does not override a handle draws its locale-0 string. A variant
  without its locale-0 declaration is a compile error.
- **Locale selection is the host's** (`lila_loc_set` — see the hosting
  docs). Locale is presentation, not simulation: switching writes no
  engine state, moves no state hash, and never rolls back — only the
  string a subsequent `draw_text` emits changes.
- **Dup atoms and 63+-byte strings are compile errors** (one handle, one
  row; the 64-byte text row carries 1 length byte + 62 characters).
- A game declaring locale ids past its build's `MAX_LOCALES` (16/32/64
  by profile) loads loudly (`ERR_LIMIT_LOCALES`) — the entities/types
  law, never a silent clip.

## Entities & globals

```lila
entity Enemy {
    x: fixed = 0          // dense row, 32 bits
    y: fixed = 0
    hp: u = 3             // inferred u4 (fits 0..3, min 4 bits)
    behavior: u8 = 0
    rot: ang = 0
    cold seed: u8 = 0     // seldom-read: cold side storage
}
```

- Field names resolve against the entity's own field list (two entities
  may both have `hp`); the names that must be globally unique are the
  ENTITY/FN/GLOBAL/ARRAY/POOL/DICT/STRUCT names — and since v53 those
  scope per namespace (see "Namespaces & visibility" below).
- Entities with `x`/`y` **and** `vx`/`vy` fixed fields get compiler-emitted
  auto-integration: `pos = (pos + vel) & wrap_mask` once per frame (the mask
  is `(dim<<8)-1` when `game.wrap`, else unmasked). You never write the
  movement loop yourself.
- Globals work the same way but live in the flat buffer at a
  compile-time-known offset — hosts can live-patch them at runtime.
- Handles are `u32`: bits 0–19 slot index, bits 20–31 generation. Stale
  references fail their generation check and read as zeros — no crashes,
  no null checks.

## Functions

```lila
fn init() { ... }            // runs once at startup
fn update() { ... }          // runs every frame (global logic)
fn update(e: Enemy) { ... }  // runs once per live Enemy (declaration order)
fn draw() { ... }            // runs every frame AFTER entities (HUD)
fn draw(e: Enemy) { ... }    // per live entity, render pass
fn helper(x: fixed, y: fixed) { ... }   // call via `call helper(x, y);`
```

- `update`/`draw` may **overload by entity type** — one `update` per entity.
- Draw fns may only contain `draw*`, `sfx`, `music`, `stop_music`
  statements (checker-enforced).
- Scene fns (referenced in `scene {}`) are 0-arg helpers fired by `goto`.
- Table fns take exactly one entity param; dispatched via
  `call behaviors[e.behavior](e);` (v55: keys are u16 — see the `table`
  section above for the key law and the miss laws).
- `return;` exits early. Locals rebind via `let` (Python-style).

## Statements

```
let n = 1 + wave;                    // local
target = expr;  target += e;  -=  *= // assignment (fields, globals, locals)
if cond { } else if cond { } else { }
while cond { }
for (b: Bullet) { ... }              // iterate live entities (slot order)
spawn Enemy { x: 256, y: 32 };       // fields evaluated in written order
kill e;                              // frees the slot (gen++)
sfx(#shoot);   music(#track);   stop_music();
music_vol(8);                        // v7: master music volume 0..16 (16 = full)
shake(5);                             // screen shake, amplitude 0..255 px (literal)
camera(px + 110, py);                // v7: aim the viewport center at a world point
save(0, best);                       // v7: write SRAM slot 0..63 (raw 32-bit)
goto(#play);                         // switch scene + run its fn
draw(#ship, e.x, e.y, e.rot, 1.0, 0xFFFFFFFF);
draw_text(#score_label, 8, 8, 0x88CCFFFF);
draw_num(score, 64, 8, 0xFFFFFFFF);
call boom(ex, ey);                   // helper (0-2 args)
call behaviors[e.behavior](e);       // table dispatch
return;
```

Screen convention: rotation `0` faces **up**; `vx = sin(rot)`,
`vy = -cos(rot)`. Draw x/y/scale take fixed-point values; rot takes `ang`.

**Camera semantics (v7):** `camera(x, y)` sets the viewport CENTER in world
coords; the engine clamps it so the viewport never leaves the world (a
world == screen game pins it to offset 0 — identical to no camera at all).
`cam_x` / `cam_y` read back the viewport TOP-LEFT (world coords, fixed) —
use them for spawn-relative-to-view math (`spawn Cell { x: cam_x + 700 }`).
They are engine registers: declaring a variable of those names is an error.

## Engine services

Services the runtime provides without game code:

- **Starfield** — 60 hashed stars in 3 parallax layers (twinkling,
  additive, scrolling) rendered behind all game draws. No setup; it is
  always on.
- **Screen shake** — `shake(n)` bumps a decaying amplitude register
  (~25% decay per frame, overlapping shakes take the max). Only the world
  layer offsets — HUD text and the starfield stay fixed.
- **Camera (v7)** — `camera(x, y)` clamps the viewport inside the world;
  world-space draws are translated at emit time so every host (WebGL2,
  WebGL1, GPU hosts) renders scrolling worlds unchanged. The
  starfield layers scroll against the camera at depths 1/8, 1/4, 1/2.
- **SRAM (v7)** — 64 raw 32-bit save slots that survive re-init and
  restarts (battery-backed semantics); hosts persist them to localStorage
  (web) or files (native `--sram`).

## Expressions

```
key(#left)            // -> bool (input bitmask test)
sin(a)  cos(a)        // ang -> fixed (LUT)
atan2(dy, dx)         // v7: -> ang, screen convention (0 = up, clockwise) — CORDIC
rad(a)                // v90: ang -> fixed radians (Q24.8) — the atan2 companion;
                      //      an ang never mixes with a plain number by accident
dist(x1, y1, x2, y2)  // v7: -> fixed px, i64 internals (cannot overflow)
saved(ix)  savedf(ix) // v7: SRAM slot as int / as fixed (raw 32-bit bits)
ang(x)  fixed(x)  int(x)   // casts
rand(N)               // -> int in 0..N-1 (deterministic LCG); host fronts:
                      //    C# Lila.Rand() has no argument and lowers to rand(65536),
                      //    and Lila.Rand(N) lowers to rand(N) — LILA rand always takes N
anim(#bob, t)         // -> fixed (Hermite curve at frame t, wraps)
count(Enemy)          // -> int (live entity count)
cam_x  cam_y          // v7: viewport top-left (fixed, world coords)
```

Operator precedence (low → high): `||` < `&&` < comparisons <
`& | ^` < `<< >>` < `+ -` < `* / %` < unary `- !` < `.` field access.
Integer overflow wraps (two's complement) — the wrap-around world relies on
it.

## Sprites

```lila
sprite #ship (12) {                  // (12) = hit radius in px
    poly [ 0,-12, 8,10, 0,5, -8,10 ] // closed polygon, pixel coords,
                                     // origin = sprite center
        fill: 0x66CCFF               // flat RGB
        grad: 0x3366AA               // per-vertex color lerp
        add: true                    // additive blend token
        pat: noise;                  // noise dither token (or flat)
}
```

The compiler fans the polygon into triangles and quantizes each vertex to
14 bytes. Sprites render with infinite mathematical crispness at any scale —
they are geometry, not bitmaps.

## Audio

**Music** — a tracker: up to 4 voices × 16 steps. Notes `C1`..`B8`, `-`
hold, `.` silence, `x` noise hit; optional `vol: 0..15` per voice.
**SFX** — one-line synth programs: `wave` (square/tri/noise/saw), `freq`
(Hz), `sweep` (Hz/s), `decay` (in 1/60 s), `vol`. The mixer runs pure
integer adds through a 256-byte IMA-ADPCM ring (4:1 vs 16-bit PCM).

## Anim curves

```lila
anim #bob { keys: [ (0,0), (32,80), (64,0) ] }
```

Keyframes are `(frame, fixed-value)`. The compiler simplifies the polyline
(RDP) and bakes cubic Hermite control points; runtime evaluates in O(#segs)
integer math and wraps at the last key time.

## v11/v12 — Arrays, 3D math, indexed meshes

### Arrays (v11)

```lila
global { arr fixed[1800] terr  arr u8[64] vb }   // game-wide arrays
entity Orb { arr fixed[8] trail }                 // per-instance arrays
```

Fixed-capacity, zero-alloc i32-cell aggregates. Literal indices are
bounds-**proven** at compile time; dynamic indices wrap (power-of-two caps
mask in one AND, others modulo) — never a trap. `alen(name)` returns the
compile-time capacity. Cells are raw values: `fixed`/`u8`/… type the
element for checking; storage is one flat plane.

### 3D camera + projection (v11)

```lila
cam3(x, y, z, yaw, pitch);              // position the 3D camera (page-0 regs)
let s = proj3(x, y, z);                 // -> scale (focal / view depth)
draw(#sprite, projx(), projy(), 0, s * 0.1, rgba);   // billboard through cam3
if (projok()) { ... }                   // last proj3 was in front
```

Convention: +X right, +Y forward, +Z up; yaw 0 looks along +Y; positive
pitch looks up; fov 90. All Q24.8 integer math + the shared ang LUT —
bit-exact on every runtime, snapshot/rewind-safe (registers live in page 0).

### mat4 / quat builtins over arrays (v12)

A **mat4** is 16 consecutive cells of a global array, column-major
(`m[c*4 + r]`, translation in cells 12..14). A **quat** is 4 consecutive
cells `(x, y, z, w)`, right-handed: positive angle rotates counter-clockwise
viewed from the +axis. Each statement is ONE native opcode — the game
orchestrates the rig, the engine crunches the math:

```lila
quat_aa(lq, 0, 0.0, 1.0, 0.0, ang(int(sin(t) * 60)));  // axis-angle quat (axis normalized here)
qmul(qd, 0, qa, 0, qb, 0);                             // d = a*b (Hamilton, alias-safe)
m4qt(wm, 0, lq, 0, tx, ty, tz);                        // M = T(t) * R(q) in one op
m4mul(wm, 16, wm, 0, lm, 0);                           // D = A*B (world = parent * local)
skinv(rv, v * 3, wm, bone * 16, bx, by, bz);           // verts = M * (x, y, z, 1)
```

Rules: all arrays are GLOBAL (rig storage is shared); offsets are int
expressions (literal offsets are bounds-proven: `+4` for quats, `+16` for
mats); products accumulate in i64 and truncate `>> 8` once. Gameplay-side
only — rejected in draw fns.

### Indexed mesh pass (v12)

```lila
draw3di(verts, nv, idx, ni, x, y, z, yaw, rgba);   // draw-pass only
```

### Mesh import (v23.2; v46 adds the second door; v47 the skinned form)

```lila
mesh ball from "sphere.obj"  scale 1.0;   // Wavefront OBJ — the v23.2 door
mesh lat  from "lattice.gltf" scale 1.0;  // glTF 2.0 — the v46 door
mesh rig  from "model.glb";               // ...or the GLB binary container
mesh arm  from "skinned_arm.glb";         // a SKINNED glTF — the v47 rig door
```

The mesh file is parsed and quantized to Q24.8 at COMPILE time and
lowers to a global `arr fixed[tris*18] <name>` whose cells ride the v6
BAKED cold-data trailer (zero instructions; the loader copies them
into the GARR plane before init() runs — the GARR budget is the only
cap). Same file + same compiler = bit-identical cartridge bytes; the
same geometry through EITHER door bakes identical cells (v46's
two-door proof — integer/dyadic coordinates are exact at both parse
widths). The scale factor is Q24.8 (`scale 1.0` = 256; negative
allowed). Dispatch is by extension (`.obj` text, `.gltf` JSON,
`.glb` binary) with a content sniff for unknown ones; a position-only
file of either format synthesizes flat per-triangle normals. The
glTF door imports STATIC meshes (POSITION/NORMAL/TEXCOORD_0, u8/u16/
u32 indices, both containers, external or data-URI buffers — and, since
v57, morph `targets` + `weights`, the morph form below) and rejects —
by name, at build time — sparse accessors, KHR extensionsRequired,
integer-typed attributes, strided indices, non-triangle draw modes, and
multi-mesh files WITHOUT a selector (1 path = 1 mesh).

**The `#mesh-name` selector (v58).** A declared path may carry a
`#<name>` fragment — the glTF URI-fragment convention riding the path
string, zero new syntax — to select ONE mesh from a multi-mesh file by
its exact `name` member:

```lila
mesh wing from "ship.glb#wing" scale 256.0;  // 1 file, 2 entities
mesh hull from "ship.glb#hull" scale 256.0;  // (the same file again)
```

The selection is a VIEW, not a transform: the picked mesh decodes
through the identical per-mesh path, so `ship.glb#wing` builds the
byte-identical cartridge to the same mesh exported alone (the committed
demo/forge_multi fixture's equivalence proof — `#wing`-from-multi ==
wing-alone, through both containers). Each landed selection rides the
build report as its headline note (`'wing' selected by #mesh-name (1 of
3 meshes in this file)`). The loud contract: a no-selector multi-mesh
file still fires (the v46 law, the message now pointing at the selector);
a selector matching NO mesh fires listing the available ones (unnamed
meshes as `#N` — they need a name at export); a selector matching TWO
same-named meshes fires (glTF names are not unique — never first-wins);
an empty selector (`"f.gltf#"`), a second `#`, or a missing file part
are malformed-path fires; and a selector on the OBJ door fires (an OBJ
file is one soup — named-mesh selection is a glTF concept). The forge
mapping door speaks the same law: `mesh Wing = ship.glb#wing`.

**The skinned form (v47).** A glTF carrying a skin (JOINTS_0/
WEIGHTS_0 + inverseBindMatrices; the mesh's own `skin` member resolves
which — a multi-skin file is legal through the `#mesh-name` selector,
each selection rigging its own; ≤ 256 joints per skin)
takes the RIG landing instead of the soup: FOUR baked global arrays
in the exact shape the v12 rig vocabulary speaks —

| array | cells | contents |
|---|---|---|
| `<name>` | 3 per unique vertex | the bind-pose verts, Q24.8 file units |
| `<name>_idx` | 3 per tri | corner vertex ids, `arr u32` RAW int cells |
| `<name>_jw` | 8 per vertex | joint ids (`id*256` — `int()` recovers the id), then weights (Q0.8-of-256, Σ == 256 exactly) |
| `<name>_ibm` | 16 per joint | the inverse bind matrices, Q24.8, glTF column-major = the m4 cell order (no transpose) |

`scale` is not claimed on a skinned import (the IBM and your pose
matrices are in the file's units — re-export at the authored scale;
a silent unit change would explode the rig). THE AUTHORING RECIPE
(demo/forge_skin/skin_blend.lila is the committed reference):

```lila
// 1. freeze the landed bind pose ONCE (pose from the copy — a pose
//    read from the mutated verts would accumulate every frame):
fn init() {
  let i = 0;
  while (i < nv * 3) { bind[i] = arm[i]; i += 1; }
}
// 2. per frame: build the joint pose matrices (the v12 ops), then
//    blend every vertex across its active influences:
//      j   = int(arm_jw[v*8 + slot])            (the joint row)
//      wt  = arm_jw[v*8 + 4 + slot]             (Q0.8 weight)
//      m4mul(sk, 0, wm, j*16, arm_ibm, j*16);   S_j = M_j * IBM_j
//      skinv(s0, 0, sk, 0, bind[v*3], ...);      one influence
//      acc += wt * s0[k];                       fixed mul256 + adds
//    write acc back into arm[v*3..] — the Σ==256 weight row makes
//    the blend EXACT (no renormalize term, no scale error)
// 3. the draw door splits by consumer (v64's honest correction — the
//    old note overclaimed): draw3di emits STREAM BYTES ONLY (no mesh
//    record — the v32 feed captures draw3dit calls exclusively), so a
//    draw3di cart renders on the CPU raster (the stream stays the
//    renderer of record) and NO GPU host feed carries it. A cart that
//    wants the GPU's content-tracked re-upload (the v34 class) authors
//    a uv array and draws draw3dit — hosting/examples/wgpu_host/
//    gpu_probe_clip.lila is the committed reference (the clip-driven
//    twin: a glb-imported rig posed by its clip through draw3dit).
```

**The clips form (v48; v60 adds the weights channel).** A glTF carrying
`animations` lands its clips — the same cartridge doctrine, zero engine
bytes — on BOTH doors the morph landing serves: a skinned file's clips
land with the rig (seven arrays plus the per-clip tracks), and a STATIC
morph file's clips land with the indexed form (v60: the weights channel
is that door's clip consumer; its translation/rotation channels drop
with a note naming the rig as their consumer):

| array | cells | contents |
|---|---|---|
| `<name>_par` | 1 per joint | the parent joint's SLOT as a fixed-integer cell (`slot*256`; `int()` recovers it); the root row is `-256` (`int()` = -1). **Slots are parents-first** (the importer's stable depth sort), so the authored chain walk is one plain forward loop |
| `<name>_rtr` | 3 per joint | the node rest translation, Q24.8 file units — the constant track an unanimated row lands as |
| `<name>_rqt` | 4 per joint | the node rest rotation, Q24.8, glTF xyzw = the LILA quat order cell-for-cell |
| `<name>_c<i>_t` | nk | the clip's SHARED keyframe grid, Q24.8 SECONDS (`t*256`), strictly increasing |
| `<name>_c<i>_tr` | nk × joints × 3 | the translation track, keyframe-major (row `(k*nj + j)*3`); an unanimated joint's row is its REST value repeated — a constant track |
| `<name>_c<i>_rq` | nk × joints × 4 | the rotation track, same layout/ordering |
| `<name>_c<i>_mw` | nk × targets | **v60, only when the clip carries a weights channel** — the morph weight track, Q0.8-of-256 (`round(w*256)`, unclamped — the static `mw` row's law), keyframe-major (`[k][t]` = cell `k*nt+t`) |

`nk` and the joint count ride the build report row. The loud contract:
LINEAR interpolation only (STEP/CUBICSPLINE fire by name — bake them to
linear keys at export), ONE shared keyframe grid per clip (every sampler
must reference a byte-identical input accessor — the weights sampler
rides the same law), strictly increasing
non-negative finite times, unit quats (checked to 1/1024), one channel
per node+path, and translation/rotation/weights paths (`scale` still
fires — the v12 compose is T*R). THE WEIGHTS CHANNEL (v60): it targets
the MESH NODE — the node instantiating the landed mesh (a mesh-less
target fires: glTF requires it; a consumer channel on a morph-less mesh
fires; two weights channels in one clip fire — one morph weight row; a
channel on ANOTHER mesh's node drops with a note — the selection landed
one mesh; the output is SCALAR with count == keys × targets, the spec's
own MUST). TRS nodes only (`matrix`
joints fire), identity scale on
the rig chain, and identity rest transforms on non-joint ancestors
(include the ancestor in the skin or export it identity). Channels
targeting nodes outside the rig DROP with a report note; a clip left
with nothing drops entirely (the materials doctrine — a camera-only
clip must not block the rig). A STATIC glTF with animations but NO
morph targets drops them with the note naming both doors (neither
consumer is present); a skinned file through the FGM1 forge door
LANDS its rig there as a RIG1 section beside the bind-pose MESH
section (v61 — the clips themselves note-drop, naming this door as
their consumer).

**The clips recipe** (demo/forge_clips/clip_walk.lila is the committed
reference — a 2-joint chain, one clip played, the laws all exercised):

```lila
// the clock: t in Q24.8 seconds; the span search stops at nk-2 so
// rows k and k+1 always exist; PAST THE LAST KEY THE POSE HOLDS:
let k = 0;
while (k < NK - 2 && t >= clip_c0_t[k + 1]) { k += 1; }
let al = 1.0;
if (t < clip_c0_t[NK - 1]) {
  al = (t - clip_c0_t[k]) / (clip_c0_t[k + 1] - clip_c0_t[k]); // fixed div
}
// LAW: translations interp in PURE FIXED algebra:
tx = clip_c0_tr[tb] + (clip_c0_tr[tb2] - clip_c0_tr[tb]) * al;
// LAW: rotations interp as NLERP through the f32 ops — LILA has no
// slerp opcode; the named divergence vs glTF's LINEAR-on-rotation is
// bounded by the keyframe angle. THE NORMALIZE IS MANDATORY before
// m4qt (which assumes a unit quat): an un-normalized lerp of two unit
// quats shrinks the pose by up to 1-cos(θ/4):
a  = f32(al);                    // Q24.8 -> f32, exact
nx = x0 * (1.0f - a) + x1 * a;   // (the lerp, in a helper fn — the
...                              //  nlerp chain costs ~14 of the 32
d  = nx*nx + ny*ny + nz*nz + nw*nw;
inv = 1.0f / fsqrt(d);
wq[0] = fixed(nx * inv);         // back to Q24.8 (ties-to-even)
// LAW: the chain walk is ONE plain loop — the slots are parents-first,
// so M_par is already posed when M_j composes:
m4qt(lm, 0, wq, 0, tx, ty, tz);        // L_j = T*R in one op
p  = int(clip_par[j]);
M_j = (p >= 0) ? M_p * L_j : L_j;     // m4mul / a 16-cell copy
// then S_j = M_j * IBM_j, skinv from the bind copy, the Σ==256
// blend, draw3di — the v47 recipe unchanged.
```

**The clip-driven GPU consumer (v64).** The rig form's clips have a
committed GPU reference: hosting/examples/wgpu_host/gpu_probe_clip.lila
(+ gpu_probe_clip.glb, gen_v64_fixture_gpuclip.py) plays the "swing" clip
per this recipe and draws through **draw3dit** (the skinned landing carries
no uv array — the cart authors its own), so the wgpu host's v34
content-tracked re-upload class carries the clip-driven pose end to end
(`--probe-clip`, verify_gpu.sh leg 11: the landed-track integrity, the
exact-frame pose pins through the walk and the 180-degree spin, the
re-upload discriminator incl. the HOLD going quiet, the parent chain, the
hold/red-line hash identities). draw3di carts (clip_walk, morphclip) stay
stream-only — see the v47 recipe's draw-door note.

**The weights-channel recipe (v60)** — the same span search and alpha,
then the TRANSLATION law applied to the weight-track cells (weights
are scalars — no quat geometry), then the v57 blend idiom
(demo/forge_morphclip/morphclip.lila is the committed reference — a
static morph file whose clip drives the blend, every law exercised):

```lila
// the SAME span search + alpha as the clips recipe (the track is
// keyframe-major: cell k*nt + t; nt = the target count):
w[0] = clip_c0_mw[k*nt]     + (clip_c0_mw[(k+1)*nt]     - clip_c0_mw[k*nt]) * al;
w[1] = clip_c0_mw[k*nt + 1] + (clip_c0_mw[(k+1)*nt + 1] - clip_c0_mw[k*nt + 1]) * al;
// then the v57 blend from the bind copy, VERBATIM:
//   pos = bind[v*3+k] + Σ_i (w[i] * m_i[v*3+k])
// The landed mw row stays the INITIAL state (the v57 law); a
// disciplined export authors the clip's first key == the rest
// weights, so frame 1 blends identically either way. PAST THE LAST
// KEY THE WEIGHTS HOLD (the same al = 1 law).
```

**The morph form (v57).** A glTF carrying `targets` (POSITION deltas) +
`weights` lands the CARTRIDGE too — the third instance of the v47/v48
doctrine. A SKINNED morph file extends the rig; a STATIC morph file
lands the INDEXED form instead of the soup (the blend needs per-vertex
addressing):

| array | cells | contents |
|---|---|---|
| `<name>` | 3 per vertex | the base verts, at the mesh's scale (static) or Q24.8 file units (rig) |
| `<name>_idx` | 3 per tri | corner vertex ids, `arr u32` RAW int cells |
| `<name>_m<i>` | 3 per vertex, per target | target i's POSITION deltas, the SAME scale as the verts |
| `<name>_mw` | 1 per target | the initial weights, Q0.8-of-256 (`round(w*256)`, unclamped — glTF does not bound morph weights) |

The laws (each a named fire): POSITION is the one claimed target
attribute (a normal-only target has no consumer here; target TANGENT
fires; target NORMAL deltas validate then DROP with a note — the
flat-shaded consumer recomputes normals from the blended positions);
deltas are parallel accessors (count == the primitive's POSITION
count); one target list and ONE weight row per file (cross-primitive
drift fires); a mesh morphing SOME primitives fires (the rig hole
law's twin); `weights` resolve primitive-over-mesh, absent = zeros.
The GARR budget counts the morph cells. THE AUTHORING RECIPE
(demo/forge_morph/morph_blend.lila is the committed reference):

```lila
// 1. freeze the landed base pose ONCE (the v34/v47 bind-copy doctrine):
fn init() {
  let i = 0;
  while (i < 18) { bind[i] = mq[i]; i += 1; }
}
// 2. per frame: the weights are YOUR inputs (frame 1 = the landed mw
//    row exactly), then one fixed mul per target per component —
//    the v47 Q0.8 idiom verbatim, (w_cell * delta_cell) >> 8 renorms:
//      mq[v*3] = bind[v*3] + w[0] * mq_m0[v*3] + w[1] * mq_m1[v*3];
// 3. draw3di(mq, nv, mq_idx, ni, ...) — no new opcodes anywhere.
```

The weights ANIMATION channel (target.path 'weights') LANDED in v60 —
the clip carries the morph weight track (the block above); the v57-era
fire that named the static landing is dead.

The `#mesh-name` selector LANDED in v58 (the multi-mesh form above);
the morph `weights` animation channel landed in v60 (the clips form
above); still named: index selectors
(`#0` — names are the only address) and multi-mesh files through the
PAK door's gate legs (the forge door itself lands them).

The GPU vertex/index-buffer vocabulary: `verts` holds 3 fixed cells per
UNIQUE vertex (animated in place by `skinv`), `idx` holds vertex indices,
3 per triangle. The engine transforms/views/projects/backface-culls/
near-clips/depth-sorts/rasterizes exactly like `draw3d` — triangles address
shared vertices, so an articulated model animates without touching its
topology. Budgets: nv <= 768, ni <= 768 (256 tris), literal counts proven
against the array capacities; out-of-range runtime indices drop the tri.

v32.1 element-type contract (checker-enforced): `verts` MUST be a
`fixed` array and `idx` MUST be an int-cell array (`arr u8/u16/u32/s…`).
A `fixed` index array is a compile error, not a warning: the engine reads
index cells as raw i32, and a fixed store of `2` lands as `512` — every
index points past nv and every triangle drops SILENTLY (the vacuous-cart
lesson that shipped the v32 demo broken). Narrow cells are legal but
masked (`arr u8`: 300 stores as 44); a literal nv beyond the width's
addressable range is a compile error too.

### Textured mesh pass (v32)

```lila
draw3dit(verts, uvs, nv, idx, ni, x, y, z, yaw, tex, rgba);  // draw-pass only
```

draw3di's whole pipeline plus a per-vertex UV plane and a texture id:
`uvs` holds 2 int cells per unique vertex (each 0..65535 sprite-local
normalized — the v29 atlas convention, exactly what the GPU host maps
through the texture's ATLS rect), `tex` is the sprite-domain atlas rect
(strict bound: a tex outside the cart's sprites drops the draw, the same
no-trap contract as an out-of-range index). The three buffers must be
three different arrays; `uvs` needs nv x 2 cells. Every emitted stream
vert carries its vertex's UV (the near-plane clip interpolates UVs with
the same t as the positions); wireframe bands (alpha 0) carry u=v=0.
The CPU raster keeps painting flat/depth-shaded tris — the stream stays
the determinism oracle; the UVs and the texture id ride the v32 mesh
draw-list record (the GPU host feed) and the atlas rect resolves through
the texmap plane exactly like sprite atlas draws. Any cart using
draw3dit is wire v13 — pre-v32 runtimes reject it loudly.

The GPU host consumes the feed since v33: mesh geometry uploads through
`lila_array_count/cells/ptr` (nv/ni derived capacity-based, exactly like
the expansion oracle — the record's lossless-encoding domain), the 48B
instances render as ONE DEPTH-TESTED INSTANCED DRAW PER BATCH (the vertex
shader runs the exact Q24.8 oracle algebra in f32, sampling the atlas
through the texture's ATLS rect), and wireframe (alpha 0) or
rectless-texture draws fall back to `lila_drawlist_mesh_expand` as
pre-transformed triangles — the honest mixed-batch contract (an instanced
draw cannot skip single instances). See `hosting/examples/wgpu_host`
(gate legs 5-6).

### Animated mesh geometry (v34)

The record contract is same-frame-live: the arrays are game-writable, and
the v12 rig vocabulary (`quat_aa`/`qmul`/`m4qt`/`m4mul`/`skinv`) re-poses
`verts` every frame in update() — the game orchestrates the rig, the
engine crunches the math, and draw3dit submits the posed mesh. The CPU
raster reads the stream bytes at emit time and is always current; the
v33 GPU host cached uploaded geometry per cart, which was only honest for
STATIC arrays — a skinv rig would have rendered frozen at its first pose
on the GPU. Since v34 the host CONTENT-TRACKS the geometry: at feed time
it rebuilds the vertex rows from the live arrays and compares against the
last-uploaded snapshot — equal rows reuse the range (static geometry,
zero extra GPU traffic), changed rows re-upload over the same range
(capacities are compile-time, so a mesh's nv/ni never move). The compare
is memcmp-exact over the bytes that would upload: no engine ABI, no
dirty bits, no hash-collision class. A cart re-init clears the cache
(array ids are cart-local), and a host re-installs its atlas after every
load (the texture plane is cart-local too — the boot flow). The
staleness gate is `gpu_probe_skin.lila` (gate leg 6): a 2-bone rig walks
a hand-derivable +16 world units/frame and the probe asserts the MOVED
texels and the VACATED region — both directions fail on a frozen cache,
which is the one bug a determinism run can never catch (both passes
would freeze identically). The one contract to respect: ONE pose per
frame per mesh — mutate `verts` in update(), draw it zero or more times
(with different model transforms for crowds — same batch, one instanced
draw); mutating between draws within a frame is not captured by any
record. `demo/mesh_skin.lila` is the worked example (a 2-bone articulated
rig, the crowd batch, the wire oracle batch).

### Sun and one shadow cascade (v35)

The engine's v16 sun (a FIXED world direction, Q24.8 — the same vector
the `light3d` fidelity knob's flat Lambert uses) is now a first-class
render input end-to-end. The knob gained a host-chair surface:
`lila_set_light3d(1)` / `lila_light3d()` in the C ABI (the runner's
`--light3d` for embedders; render-only STREAM policy, never hashed
state — set it after every cart load like the atlas install, the
persisting-global belt-and-suspenders). With the knob on, BOTH shading
chairs agree on the sun: the engine's oracle expansion rows go flat
Lambert (the v16 `faceLight` integer path — `draw3dit`'s stream carries
the UV vocabulary in every emit mode since the v35 fix), and the wgpu
host's textured mesh pass takes the sun+shadow pipelines.

The cascade itself is host render policy (the v33 doctrine: the record
carries the draw, the host renders it): a 1024x1024 depth-only light
pass renders the texturable instanced feed along the sun's view (ortho
+-512 world units centered at the origin — the scene-scale box; geometry
outside gets no shadow, the one-cascade trade-off), and the lit mesh
fragment shader projects its TRUE world position into light space
(perspective-correct — the v33 w=1 affine interpolation is only exact
for constant-depth faces, the module doc's own caveat, now honored) and
hard-compares against the map (constant bias 3/1024 — the per-texel
depth slope of a wall vs this sun; slope-scaled bias is the documented
candidate). Per-channel response is the engine's own AMB/SUN constants
(the two-implementation pin, like the drawlist shade spec): lit faces go
the v16 sunset gold, shadowed faces drop to the dusk ambient. The map is
CONTENT-TRACKED like the v34 geometry: the shadow signature is the draw
ranges + each record's MODEL transform — the baked camera is excluded
(the light rig is world-fixed), so a camera-only frame never re-renders
the map and a moving model always does. `shadow_draws`/`shadow_updates`
join `--stats` as the discriminators (0-forever = the vacuous shadow,
1-on-static = over-firing). NOT claimed: PCF, slope-scaled bias,
multiple cascades, sprites casting or receiving, oracle-fallback rows
shadowing (they stay flat-Lambert, unshadowed — the documented boundary),
fog3d on the GPU, and the ndl clamp itself (no camera-visible surface in
the gate fixture faces away from the sun — the not-claimed list carries
it honestly). The gate is `gpu_probe_shadow.lila` (leg 7): the oracle
control quad is the KNOB's non-vacuity proof (it renders the engine's
integer flat Lambert through the ABI; a dead knob depthShades and the
probe fails), the wall's lit/shadowed texels are hand-derived
(`scripts/probe_shadow_calc.py` — the light rig, the shadow projection,
the GPU lit path AND the engine's integer faceLight, all replicated),
and the shadow WALKS at f6 in both directions (the newly-shadowed band
AND the vacated band — a frozen map fails each way) while the
content-tracker says clean (the arrays never moved — the two trackers
disagree by design and the probe asserts both).

### Z-buffer profile knob (v12)

The 3D rasterizer has two variants: the v11 **painter's sort** (default,
zero extra memory) and a per-pixel **Z-buffer** (correct triangle-triangle
occlusion for interpenetrating geometry, +512KB depth buffer). Engine
config, not game state:

- `scripts/build_engine.sh zbuffer3d=1` — bake the z-buffer as the build's
  default profile (like max_ent);
- `runner game.libyte --zbuffer` / `--no-zbuffer` — per-run override.

In z mode each 3D tri ships a 12-bit view depth in the vertex token
(bit 3 = flag, bits 4..15 = depth); the rasterizer depth-tests per pixel,
additive tris test but never write (glows don't occlude), and 2D content
keeps painter's semantics. Each mode is fully deterministic.

### Frame locals limit (v12)

A fn may use 32 local slots (params + `let` bindings). Needing more is a
BUILD ERROR ("needs N local slots") — the old silent behavior (writes past
the frame dropped, reads returned 0) hung loops instead of failing loudly.

## v16 — the cinematic fidelity knobs

Five QUALITY knobs (the Unity "quality settings" model: engine-level, not
game state — they never touch the save-state hash) plus one real pipeline
fix. Default is OFF for every one of them, which makes a default build
byte-identical to v15; the golden regression proves it by replaying the
v15 movie. v66 rescoped the surface: rendering is GPU-only (Mosaic hosts;
minimum target = integrated graphics), so the runner carries only the
STREAM-content flags; the four fb-only knobs are host-ABI state GPU hosts
apply through their own shader arms (`lila_render_knobs`). Turn the
stream stack on with one flag:

```
runner showcase.libyte --zbuffer --preset cinematic
```

- **`--light3d`** — per-FACE directional lighting for 3D tris: each tri's
  geometric normal (cross of its model-space edges, rotated by the model
  yaw) is dotted against the world sun and answered with a per-CHANNEL
  response (a dim neutral ambient + a warm strong lobe — lit faces go
  sunset gold, away faces drop to deep dusk, ~2x spread). One cross + one
  dot per tri; per-pixel cost unchanged. Stream-content knob: GPU hosts
  render it for free.
- **`--fog3d`** — per-VERTEX distance fog: the inverse-square-onto-a-floor
  weight blends each vertex's color toward a warm horizon haze chosen to
  EXACTLY match the sky service's horizon stop, so the far ground melts
  into the sunset. Gouraud interpolation carries the ramp inside big tris.
  Replaces the multiplicative depthShade darkening when on.
- **`--sky`** — engine skybox: the checkerboard clear is replaced by a
  baked 9-stop dusk ramp (deep indigo -> violet -> rose -> amber -> gold;
  the horizon gold sits at the pitch -160 camera's horizon line, y=192).
  The starfield twinkles over it. Framebuffer-only — never in the state
  hash, so replay/rollback are identical either way. v66: host-ABI knob
  (GPU hosts' dusk-ramp arm; no runner flag anymore).
- **`--dither`** — 4x4 Bayer ORDERED DITHER, applied AT THE QUANTIZATION
  SITES (the sky ramp, the Gouraud fog/light interpolation, and every
  alpha/additive blend), not as a post-process noise pass: the Bayer
  offset joins the pre-rounding numerator, so slow gradients that would
  band in 3-5px strata dissolve into fine texture instead. Flat fills
  stay crisp. v66: host-ABI knob (GPU hosts' shader arm).
- **`--vignette`** — a subtle radial post pass (to ~65% at the corners):
  the cheapest cinematic framing there is. Framebuffer-only. v66:
  host-ABI knob (GPU hosts' post arm).
- **near-plane CLIPPING (always on)** — tris that straddle the near plane
  are now Sutherland-Hodgman clipped in view space (up to a 4-vert fan)
  instead of whole-dropped: geometry sweeping past the camera stays
  visible instead of popping out of existence. Games that keep geometry
  out of the near band (all v1..v15 content) emit identical streams.

Presets: `--preset cinematic` = light + fog on (v66: the stream knobs —
the fb-only knobs moved to the host ABI); `--preset retro` = everything
off (the v14/v15 look). Build profiles can bake the knobs
(`scripts/build_engine.sh cinematic`), and GPU hosts read them through
`lila_render_knobs`.

The `demo/showcase.lila` scene exercises the full stack: an orbit camera
at dusk, a sun built from 13 stacked additive discs (a radial falloff in
linear light), a pale moon, a 10-pyramid necropolis receding into the
haze, a checkered temple court, a planar-projected shadow driven by the
v12 quat/mat4/skinv rig math, and firefly billboards.

## Determinism

Given the same input script, the native runner and the wasm host produce
identical frame streams and audio samples: LCG rand seeded in the flat
buffer, Q24.8 math, LUT trig, integer audio. The 60 Hz fixed-step web loop
is display-rate independent (accumulator-based, max 3 steps/frame).

## Toolchain

```
lilac build  <in.lila> [-o out.libyte]   # compile
lilac disasm <in.libyte>                 # dump + validate the binary
lilac watch  <in.lila> [-o out.libyte]   # rebuild on save (hot reload)
```

Runtime CLIs: `runner <game.libyte> [--frames N] [--watch] [--sram FILE]`
(native — `--sram` persists save slots to a file), `wasm.zig` → `lila.wasm`
+ `web/index.html` (browser — SRAM persists to localStorage).

## v17 — the expression-language pass

The "make it feel like a real language" round. The engine's numbers, memory
map, and determinism contract are untouched; what changed is everything you
can now WRITE. Games that use none of it compile to byte-identical v1/v2/v3
binaries; games that use the new opcodes carry a **v4** header (runtimes
built before v17 reject v4 loudly with the version error, never by
misdecoding the stream).

### Function return values + calls in expressions

```lila
fn dist_to_player(x: fixed, y: fixed) { return dist(x, y, px, py); }
fn threat(d: fixed) { return d < 80.0 ? 2 : (d < 160.0 ? 1 : 0); }

fn update(e: Enemy) {
  let d = dist_to_player(e.x, e.y);        // call IN an expression
  if (threat(d) == 2) { e.state = 3; }     // ...in a condition
  e.vx = lerp(e.vx, 2.0, 0.15) * min(3.0, d);   // ...inside arithmetic
}
```

Rules:
- The return TYPE is inferred by unifying every `return expr;` (int widens
  to fixed, like every other mixed context). `return;` in a valued fn and
  falling off the end both mean `return 0;`.
- Inference is a FIXPOINT: forward and mutually-recursive helpers resolve;
  a true cycle (`fn a() { return b(); } fn b() { return a(); }`) is a
  build error, not a guess.
- Auto-run fns (`init`/`update`/`draw`/table fns) cannot return values —
  the value would be silently discarded.
- Builtins keep precedence in expressions: a user fn named `sin` is only
  reachable via `call sin(...)` statements.
- Helpers may take **3 params** (was 2).
- The calling convention is two opcodes: `RET_V` parks the value in a
  threadlocal return register (one per interpreter — including each v10
  parallel worker — so it never touches the flat memory image or the
  snapshot hash chain), `RET_GET` fetches it. Statement-form calls
  (`call helper(x);`) simply skip the fetch.

### Control flow

```lila
for (i: 0..16) { if (i == 7) { hit = i; break; } }   // numeric for (half-open)
for (i: 0..n) { if (i % 2 == 0) { continue; } odd += 1; }
let m = clamp(v, lo, hi);                            // min/max/abs/clamp/lerp
let c = hp > 6 ? 0x44FF44FF : (hp > 2 ? 0xFFAA22FF : 0xFF4444FF);  // ternary

switch (e.state) {          // lowered to an equality chain, no fallthrough
  0: { wander(e); }
  1: { chase(e); }
  2 | 3: { flee(e); }       // multi-label arms
  default: { idle(e); }
}
```

- `break`/`continue` work in every loop shape (`while`, `for (v: Type)`,
  `for (i: a..b)`); the checker proves they are inside a loop.
- Breaking out of an entity `for` pops the loop's iterator (new
  `ITER_POP` opcode) — iterator slots never leak.
- The numeric `for` evaluates its bounds ONCE; the loop variable binds
  like a `let` (Python for-loop semantics: it rebinds an existing name and
  stays in scope after the loop).
- `switch` scrutinee: int, fixed or ang. Int labels widen against a fixed
  scrutinee exactly like `==`; the scrutinee is evaluated exactly once.
- The ternary is LAZY (only the taken arm evaluates) and types like the
  two arms of a comparison.

### Two-dimensional arrays

```lila
global { arr u8[8][8] walls   arr u8[8][8] heat }
entity Orb { arr fixed[4][4] marks }

walls[2][3] = 1;                       // literal indices: bounds-proven per axis
heat[i][j] = clamp(h, 0, 200);         // dynamic indices wrap per axis
```

Row-major; `grid[i][j]` compiles to cell `i*W + j`. The wire format and
the runtime plane layout are UNCHANGED (capacity is the total cell count) —
2-D arrays are pure compiler sugar, so they ride the v3 arrays schema.

### Input edge detection

```lila
if (key_pressed(#fire)) { spawn Bullet { ... }; }   // true ONLY on the press frame
if (key_released(#jump)) { jumps += 1; }
```

No more manual `was_down` globals. The engine maintains press/release edge
registers (page 0, snapshot-safe) — but ONLY for games that actually use
`key_pressed`/`key_released` (the loader detects the opcode), so legacy
games' memory image and recorded movies stay bit-identical. First frame
after init counts every held key as pressed (prev starts at 0).

### Nearest-entity query

```lila
let d = dist_nearest(px, py, Enemy);   // engine-side scan, i64 math
if (d < 120.0) { heat_lvl = 2; }      // 0x7FFFFFFF ("infinitely far") if none live
```

One opcode scans the type's live slots and returns the minimum distance.
The entity type needs dense fixed `x`/`y` fields (the same fields the
auto-integrator uses — the checker enforces this with a pointed message).

### Look-at matrices

```lila
m4look(m, 0, ex, ey, ez, tx, ty, tz);  // M aims local +Y from eye at target, +Z up
```

One opcode instead of a hand-rolled atan2/sin/cos chain — turrets, rig
cameras, planar shadows. Degenerate cases (eye == target, straight up/down)
are exact and deterministic.

### Multi-file games (includes)

```lila
include "demo17_lib.lila"     // alone on its line, path relative to THIS file
```

The include is spliced at build time (comment/string-aware, cycle-checked,
depth-capped at 16, 128 files max). Diagnostics map through the line map
and render the REAL file and line:

```
error: demo17_lib.lila:12:9: unknown variable 'grid' (did you mean...)
   11 | fn helper() {
   12 |   grid[0][0] = 1;
   12 |         ^
```

`lilac watch` hashes EVERY included file, so editing a library rebuilds.
Asset paths (`sfx ... from:`) stay relative to the MAIN file.

### Namespaces & visibility (v53 — the scope layer)

The include is a textual splice into ONE flat namespace — two libraries
that each define `fn tick()` collide the moment both are included. At
library scale that friction compounds; v53 gives every declaration a
SCOPE:

```lila
// lib_weapons.lila — a self-contained library
namespace weapons {
  entity Bullet { x: fixed  y: fixed  private hp: u8 = 1 }
  global { shots: u16 = 0  private ammo: u8 = 64 }

  private fn regen() every 240 { ammo = 64; }   // engine-invoked, nobody else

  fn fire(x: fixed, y: fixed) { spawn Bullet { x: x, y: y }; }
}

// host.lila — the game shell at the root namespace
include "lib_weapons.lila"
fn init() { call weapons::fire(10.0, 20.0); }
fn update(b: weapons::Bullet) { ... }
```

**Members.** A namespace block holds the library-scale declaration kinds:
`entity`, `fn`, `global`, `struct`, `mixin`, `pool`, `dict`, `queue`,
`stack`, and nested `namespace` blocks (the path form `fx::ui::count` is
just a nested namespace). Blocks are OPEN — split a library across as
many `namespace weapons { ... }` blocks as you like.

**The lookup law (one rule, inner-to-outer).** A BARE name resolves in
the current namespace first, then each enclosing namespace, then the
root (an inner declaration shadows an outer one). A QUALIFIED name
(`a::b::x`) resolves against the enclosing scopes first, then as written:
inside `fx`, `ui::count` finds `fx::ui::count` before ever looking for a
root `ui`. Locals (params, `let`, loop vars) shadow everything, exactly
as they always have.

**Visibility.** `private` marks a declaration visible only within its
declaring namespace (nested namespaces included — they are *inside* it).
A bare reference can never violate privacy: you can only bare-reference
what encloses you. A qualified one can, and fires by name. `private`
works on fns, globals (per-field, or block-level on the `global { }`
keyword), entity fields, pool fields, arrays, pools, dicts, structs,
mixins, entities themselves — and at the ROOT it fires instead of
silently protecting nothing.

**The root-only law.** Host entry points — `init`/`start`/`update`/
`draw`, scene fns, table members — live at the root namespace (the
engine calls them by name; a namespaced one would silently never run).
Host-level blocks (`game`/`key`/`sound`/`text`/`sprite`/`music`/`sfx`/
`anim`/`scene`/`table`/`collide`/`level`/`signal`/`fsm`/`sdf`/`mesh`) are
root-only too. Engine-invoked LIBRARY hooks — every-timers, collide
handlers, signal handlers, level legends — MAY live in namespaces and are
referenced by qualified name.

**Compile-away (the guarantee).** The scope layer runs between the parser
and every synthesis pass: it resolves, qualifies and strips, and the
rest of the pipeline sees a namespace-free Program. The wire carries
INDICES, never names — a namespaced cart and the same declarations
spelled flat at the root (same order) compile to **byte-identical**
.libyte files, `private` markers included. `demo/ns_libraries/` is that
proof, committed: `host.lila` (three files, two namespaces) ==
`flat.lila`, byte for byte (`scripts/gen_v53_fixture_ns.py --check`).

**New loud fires** (the scope layer names the offender): duplicate
entity/struct/mixin names in one scope (two root entities named `A` used
to compile SILENTLY — the second won every spawn resolution and the first
became unreachable), unknown qualified names with path diagnostics,
kind mismatches (`'a::g' is a global, not an entity`), and namespace
members named after engine registers (`cam_x`).

**Editor note.** `#atoms` are already per-domain unique (the domain IS
their namespace) — they are not namespaced, and a `namespace` block
containing atom-keyed blocks fires by block name.

### Draw-fn discipline is now transitive

Draw fns may call helpers — but only helpers the compiler PROVED
presentation-only (no spawn/kill/save/goto/fsm/rig math, transitively).
The v16 hole (a draw fn calling a helper that spawns) is closed.

### Presentation helpers (v23.14)

The discipline runs both ways now: a helper the compiler PROVED is only
ever called from draw fns (two-set call-graph reachability: reachable
from `draw()`/`draw(e:)`, never from update/init/scene/table, and
presentation-only per the transitive rule above) may itself CONTAIN
draw statements — `draw`, `draw_text`, `draw_num`, `draw_numz`,
`draw3d`, `draw3di`:

```lila
fn draw_char(code: u8, x: fixed, y: fixed) {
  if (code == 0) { draw_text(#LA, x, y, 0xFF8FD8FF); }
  if (code == 1) { draw_text(#LB, x, y, 0xFF8FD8FF); }
  // ...
}
fn draw() { call draw_char(21, 96.0, 74.0); }
```

This is how shared HUDs, glyph fonts and overlays are built without
widening what `update()` may do. A helper called from BOTH a draw fn
and an update fn is rejected at its draw statements — verts emitted
mid-update are stream-reset away before the draw pass, so the compiler
makes that silent draw loss a loud error (since v23.14 the same gate
applies to `draw`/`draw_text`/`draw_num` directly in update fns; they
were previously ungated).

### The v4 file format

Everything above that lowers to existing opcodes (ternary, switch, numeric
for, break/continue, 2-D arrays, includes) keeps the v1/v2/v3 format.
Using any of: valued-fn expression calls, `key_pressed`/`key_released`,
`dist_nearest`, or `m4look` emits **v4** — identical layout to v3, plus
the six appended opcodes `0x60 RET_V` .. `0x65 M4_LOOK`. Pre-v17 runtimes
reject v4 by version, loudly.

## v20 — the C#/C++ parity pass

The "close every gap, keep every guarantee" round. C++/C# game features
rethought the LILA way: everything stays deterministic (wyhash chain),
snapshot-safe (flat-image memcpy), fixed-60Hz, and compiles to cartridges
legacy runtimes reject loudly — never misdecode. Games that use none of it
compile byte-identical to v19 (the golden regression proves it).

### POOLS — List&lt;T&gt; / std::vector (the DSL-Prison fix)

```lila
pool Trail (512) { x: fixed  y: fixed  life: u8 = 26  kind: u2 = 0 }

push Trail { x: ex, y: ey, life: 40 };   // append (defaults fill unlisted)
for (t: Trail) { t.life -= 1;  if (t.life == 0) { remove(t); } }
let n = plen(Trail);                      // live rows
if (pfull(Trail)) { ... }                 // count == cap
```

Dynamic append-only SoA side tables INSIDE the flat image: handles are u32
(`gen<<20 | idx`) exactly like entities (stale reads = 0, stale removes =
no-ops), rows grow to the declared capacity (checked at load —
`ERR_LIMIT_POOLS`), and `remove` is a gen-checked swap-remove (the row
swapped in is documented-skipped for the rest of the frame's iteration).
Because the plane is part of `c.mem`, snapshots, rewind and the hash chain
carry pools for free — the whole "dynamic data vs save-anywhere" conflict
does not exist here.

### F32 — deterministic software float (the Math-Problem fix)

```lila
let g = 9.81f;                        // IEEE binary32 literal (suffix f)
let acc = (0.0f - xf) * 0.05f - vf * 0.02f;   // a true damped spring
vf += acc;  xf += vf;
let r = fsqrt(2.0f);                 // EXACT correctly-rounded sqrt
let a = fabs(vf);                     // |x| (sign-bit clear)

xf = f32(int_v);  xi = int(xf);      // casts: int/fixed <-> f32
let px = fixed(xf);                   // at the presentation boundary
```

Q24.8 stays the default number system. `f32` is the opt-in escape hatch for
standard physics equations: **software-emulated IEEE 754 binary32** in the VM
(correctly rounded, round-to-nearest-even, subnormals exact, canonical NaN)
— bit-exact on every platform, no libm, no FPU, no FTZ/DAZ flags. Strict
typing: f32 mixes with NOTHING implicitly (cast explicitly with `f32()`,
`fixed()`, `int()`); `%` is not defined (IEEE fmod semantics differ — use
`a - b * int(a / b)`). `int()` truncates toward zero, saturating; NaN casts
to 0. Fields, globals, pool cells and array elements can be `f32`.

### I64/U64 — 64-bit integer scalars (v54 — P26.4 rung 2)

```lila
global { score: i64  mask: u64  arr i64[16] hist }
pool Shard (8) { t: fixed = 0  k: i64  n: u64 }
entity Probe { counter: i64  mask: u64 }

fn fibish(n: u8) { return i64(n) * i64(n) * 9223372036854775807i64 / 1000000007i64; }

fn update(p: Probe) {
  score = score * 3i64 + 1i64;               // wrap-defined (2^63 wraps)
  score = score / 0i64;                       // -> 0 (the soft-land law)
  mask = mask >> 1u64;                        // logical shift; i64 >> is arithmetic
  p.counter = fibish(3) + i64(ticks);         // returns ride the ret64 channel
  p.counter += (score > 0i64 ? 10i64 : -20i64); // the wide ternary (same type both arms)
}
```

64-bit integers for the things Q24.8 cannot hold: 2^63-range counters,
bitmask accumulators, LCG/hash arithmetic, unix-time-style stamps. Strict
typing, same law as f64: **i64/u64 mix with NOTHING implicitly** — not
`int` (`i64 + int` is a cast error), not each other (`i64 + u64` never
mixes; the signedness is part of the type), not fixed, not f64. The cast
lattice is explicit and total: `i64()` takes int/u64/f64 (the i64<->u64
retag is bit-exact; from f64: truncate toward zero, NaN -> 0, saturate);
`u64()` takes int/i64/f64 (saturate [0, MAX]); `f64()` takes the wide ints
(round-to-nearest-even — `f64(9007199254740993i64)` is 2^53); `int()`
takes them (the LOW-cell wrap). `i64()`/`u64()` reject `fixed` and `bool`;
`fixed()` rejects them (cast to `int` or `f64` first).

Literals: decimal with suffix (`42i64`, `18446744073709551615u64`) or hex
with suffix — and hex is the ONLY way to spell MIN bit-exactly:
`0x8000000000000000i64`. Overflow fires at lex time, both directions.
Locals are typed by their initializer (`let a = 1000000i64`; an int local
cannot be rebound i64 in place — "cannot rebind local").

Semantics (identical in the interpreter and both AOT backends — the ops
are single-source functions in the engine): wrapping `+ - *` and `neg`;
truncating `/` and `%` with the 32-bit law extended — `y == 0 -> 0`,
`i64::MIN / -1 -> i64::MIN`, `i64::MIN % -1 -> 0`; shifts mask the count
`& 63` (`1i64 << 70i64` is `1 << 6`), `>>` arithmetic on i64, logical on
u64; `& | ^` sign-agnostic; the compare families are SIGNED for i64 and
UNSIGNED for u64 (raw bit order) — `-1i64 < 0i64` but
`18446744073709551615u64 > 1u64`, the same bits both ways. i64/u64 can be:
globals, entity fields, pool fields (psort keys pick up the signedness),
array elements, fn params, fn returns, locals. Explicit field defaults
fire — wide fields default to 0 (the one-cell law; assign in `init()`).

Wire: any cart carrying a wide literal, wide opcode (the 0xC6..0xE4
family), or wide schema tag (8/9) is a **v14** .libyte — pre-v14 runtimes
reject it loudly instead of mis-executing it. Aggregates (`sum`/`min`/
`max`) do not take wide fields (fire "needs a numeric field" — cast or
accumulate in f64), and dict values stay one cell.

### STATES — coroutines (Unity StartCoroutine / C# async-await)

```lila
fn update(e: Enemy) {
  state spawn { spawn Drone { x: 32.0 };  wait(30); }
  state hunt  { if (dist_nearest(e.x, e.y, Player) < 48.0) { -> attack; } }
  state attack{ e.fuse -= 1;  if (e.fuse == 0) { -> spawn; } }
}
```

`state` blocks are per-frame re-entering behavior segments (a state IS the
update's current segment). `wait(n)` suspends exactly n frames and resumes
after the statement; `-> name` transitions (any nesting depth). Lowered
pre-check into a `switch` over two synthesized fields (`st: u8`,
`wt: u16`): **ZERO new opcodes** — a state-machine update compiles to a v1
cartridge. Limits: 15 states × 16 phases per entity; `wait` must be a
direct child of a state block; one state system per entity (not with `fsm:`).

### MIXINS — C++ composition / Unity components

```lila
mixin movable { x: fixed  y: fixed  vx: fixed  vy: fixed }
entity Drone { use movable, hp: u8 = 3 }     // compose; overlaps are errors
```

Pure compile-time splice (mixins may compose mixins, cycles rejected).
Auto-integration still fires (x/vx magic names survive the splice).

### WHERE — LINQ filters

```lila
for (e: Enemy) where (e.hp < 3 && e.y < 100.0) { ... }
for (i: 0..n) where (i % 2 == 0) { ... }
```

### AGGREGATES — LINQ Sum/Min/Max

```lila
let total = sum(Enemy, gold);     // one engine-side scan opcode
let weakest = fmin(Enemy, hp);
let strongest = fmax(Enemy, hp);
```

Empty sets: sum 0, min 0x7FFFFFFF, max -2147483648 (the dist_nearest
sentinel convention). i64 accumulation — no overflow paths.

### SIGNALS — C# events/delegates

```lila
signal #rock_died { bump_score, flash_ring }   // handler fns, fire order
emit #rock_died;                               // fires both, in order
```

Handlers are 0-param helpers (globals carry the payload — the atom
philosophy). Compiled to a sequence of plain CALL_FN opcodes: the runtime
has NO signal machinery at all. `emit` is gameplay-side only.

### REFLECTION — System.Reflection, LILA way

```lila
game { reflection: true }
```

Ships a names trailer (entity/field/fn/pool names). Hosts resolve ids to
labels through the ABI-4 `lila_name(kind, a, b, out, cap)`. Gameplay never
reads it; the trailer rides after every section legacy loaders consume, so
old runtimes simply never reach it.

### Memory tiers — the Scale fix

```lila
game { capacity { entities: 256  mem: 16 } }   // MB, 0 = default 2MB
```

The flat-image tier the game is built for; the loader validates against the
engine build (`ERR_LIMIT_MEM`). Bigger tiers grow the pool plane (the image
tail). `scripts/build_engine.sh mem_mb=16` builds the matching profile.

### The v5 file format

Pools, any opcode past v17's `0x65`, or a declared memory tier → **v5**
header (+ `u32 mem_mb` after the v2 block; pool schema trailer on flags bit
4). Pre-v20 runtimes reject v5 loudly. Mixins, where-clauses, states,
signals and aggregates compile to EXISTING opcodes (v1-era where possible).

## v21 — the engine-fundamentals round

Round two of the C#/C++ parity pass, same doctrine: everything below is
either PURE BYTECODE (compiled to a v1-era instruction mix) or an
APPENDED OPCODE (0x7F..0x89) riding the existing v5 file contract.
Games that use none of it compile byte-identical to v20 — the golden
regression proves it. Snapshots, the wyhash chain, rewind and rollback
carry every new structure for free (it all lives in `c.mem`).

### MATHF — the System.MathF / Unity Mathf parity set

```lila
let a = floor(2.75);                  // 2.0     (Q24.8 grid op: mask)
let b = ceil(2.25);                   // 3.0     (bias + mask)
let c = round(2.5);                   // 3.0     (bias + mask, ties up)
let s = sign(v);                      // -1 / 0 / +1 in the arg's class
let t = smoothstep(0.0, 10.0, x);     // 3t^2-2t^3 hermite ease
let m = move_to(cur, target, 2.0);    // MoveTowards — step by max_delta
let r = repeat(-1.0, 4.0);            // 3.0 (true modulo, negative-safe)
let p = pingpong(5.0, 4.0);          // 3.0 (triangle fold)
let d = delta_ang(a, b);              // signed smallest rotation (-2048..2047)
let l = lerp_ang(a, b, 0.5);         // wrap-aware angular lerp
let v = damp(cur, target, 12.0);      // frame-rate-independent approach;
                                      // rate is a LITERAL per-second — the
                                      // compiler bakes 1-e^(-rate/60)
```

All lower to existing opcodes (branch diamonds over temps; opt::select
may fuse). Each argument evaluates exactly once.

### DICTS — C# Dictionary / C++ unordered_map

```lila
dict Kills (64)                        // power-of-two slots
mput(Kills, enemy_id, 7);              // insert/overwrite (key 0xFFFFFFFF reserved)
let k = mget(Kills, enemy_id);        // 0 if absent (cell convention)
mdel(Kills, enemy_id);                // backward-shift delete, no tombstones
let n = mlen(Kills);                  // live entry count
```

Engine-side open addressing (splitmix32 + linear probe) over a flat-image
plane: deterministic, snapshot-safe, no runtime allocation. Full tables
drop the insert (documented — size for the load).

### PSORT — stable sort of pool rows

```lila
psort(Trail, score);                  // ascending by field
psort(Trail, score, 1);               // descending
```

One opcode: a stable LSD radix sort of the pool's live rows (equal keys
keep push order). Rows permute in place — gens move WITH rows, so stale
handles soft-land; iteration order after the sort IS key order.

### RAY — grid raycast (Physics2D.Raycast, the LILA way)

```lila
let d = ray(grid, 8, 8, x, y, ang(1024), 200.0);  // Q24.8, 0x7FFFFFFF = miss
if (d < 200.0) { spawn Spark { x: rayx() * 32.0, y: rayy() * 32.0 }; }
```

Fixed-point Amanatides-Woo DDA over a global array as a gw x gh tile
grid (nonzero = solid). Distances are in the engine's own velocity
units: a projectile moving `vx = sin(a), vy = -cos(a)` reaches the hit
after exactly `d` frames — the ray and the movement SHARE the ang LUT,
so they can never disagree. The hit cell is stashed for rayx()/rayy().

### ASTAR — grid pathfinding (NavMesh, the LILA way)

```lila
let n = astar(grid, 8, 8, path, 1, 1, 7, 1);   // waypoint count, -1 = blocked
let i = 0;
while (i < n) { move_toward(path[i * 2], path[i * 2 + 1]); i += 1; }
```

Deterministic 8-way octile A* (binary heap, (f, node) tie-break —
bit-identical on every runtime). Writes (x, y) int cell pairs into the
path array start-adjacent first; the last waypoint IS the target.

### ENGINE SERVICES

```lila
let f = frame();                       // Time.frameCount — page-0 counter
draw_numz(score, 6, 8.0, 8.0, rgba);  // zero-padded scoreboard integer
```

### GAMEPLAY SYNTHESIS (compile-time, zero runtime machinery)

```lila
fn tick_ambient() every 32 { ... }    // InvokeRepeating — a frame()%32
                                      // guard compiled into update()

collide Bullet vs Rock (12) { hit }   // OnCollisionEnter2D — the pair scan
                                      // + circle test compiles into update()

entity Ball { x: fixed y: fixed vx: fixed vy: fixed
  body { gravity: 0.15 bounce: 0.5 drag: 0.02 } }   // Rigidbody2D-lite:
  // semi-implicit Euler + wall reflection, synthesized into update()

level #arena { grid [ "..X..", ".O..." ] legend { X: place, O: orb } }
                                      // Tilemap-lite — each legended cell
                                      // calls fn(c, r) at init
```

`optimize: true` games get the collide loops rewritten by opt::physics
(Chebyshev guards + Galois bitmasks) automatically. There is no physics
engine, no tile engine and no scheduler in the runtime — the gameplay
fundamentals ARE the game's own bytecode.

### The v21 file format

No new version: the new opcodes (0x7F PSORT .. 0x89 DRAW_NUMZ) and dict
declarations ride the v5 header; the dict schema is a trailer on flags
bit 6 (one u16 slot count per dict, bases derived after the pools).
Names-trailer kind 5 = dict names. Pre-v20 runtimes still reject v5
loudly — never by misdecode.

## v22 — the deterministic-collections round

Round three of the C#/C++ parity pass. Everything below is either PURE
SUGAR (a queue/stack decl is a hidden global array — zero schema, zero
init code), PURE BYTECODE (contact edges compile to the game's own pair
scan + one synthesized `touch` counter field), or an APPENDED OPCODE
(0x8A..0x9A) riding the v5 contract. Games that use none of it compile
byte-identical to v21 — the golden regression proves it. Every new
structure lives in `c.mem` (or page-0 stash cells written ONLY by games
that contain the opcodes — the v17 edge-register doctrine), so
snapshots, the wyhash chain, rewind and rollback carry them for free.

### NOISE — Mathf.PerlinNoise, the LILA way

```lila
let n = noise1(t);                    // 1-D lattice value noise, Q24.8 [0,1)
let c = noise2(x, y);                 // 2-D lattice value noise
```

A splitmix32-style hash lattice with Perlin's quintic fade
`u^3(6u^2-15u+10)` interpolated in chained Q24.8 multiplies (every
intermediate is a legal fixed-point value — no overflow, C2-continuous
joins). Zero tables, pure integer math, floor-correct for negative
coordinates. Layer calls for octaves; the hash constants differ per axis
so the (x,y) transpose never aliases.

### MNEXT — foreach over a Dictionary

```lila
let k = mnext(Tab, 0);                // next live key in SLOT order (-1 = done)
while (k != -1) {
  let v = mnextv();                   // that entry's value
  let cur = mnextc();                 // the cursor to feed back
  k = mnext(Tab, cur);
}
```

Deterministic slot-scan iteration: allocation-free, order-stable on every
runtime. The value + next-cursor stash rides two page-0 cells (0x1C/0x20
— free since v17). Deleting while iterating is the caller's
responsibility (backward-shift moves entries behind the cursor — the C#
enumerator throws; LILA documents it).

### QUEUES + STACKS — Queue<T> / Stack<T> / std::queue / std::stack

```lila
queue Events (4);                     // sugar: a hidden `arr u32[cap+2]`
stack Undo (8);

qpush(Events, 11);                    // FIFO append (full: drops — soft-land)
let oldest = qpop(Events);            // 0 when empty (cell convention)
let n = qlen(Events);

spush(Undo, 7);                       // LIFO append
let top = speek(Undo);                 // Stack<T>.Peek — read without popping
let last = spop(Undo);
let depth = slen(Undo);
```

The substrate is the transparent-memory doctrine: cell 0 = head counter,
cell 1 = tail counter, data = cells `2 + i % dcap` in a modulo ring.
Zero-init means empty (no init code, no schema — a queue decl lowers to
a plain `arr u32[cap+2]` in the parser). Counters are raw u32 and
`len = tail -% head` stays correct across the 2^32 wrap (2.2 years of
one push per frame at 60Hz — the frame-counter contract). ANY global
array is a legal queue/stack substrate, so `arr fixed[66] q` gives a
typed ring if the game wants one (one discipline per array, documented).

### ARRAY OPS — Fill / Copy / Shuffle / IndexOf / Count

```lila
afill(buf, 0);                        // Array.Fill / memset — whole capacity
acopy(dst, src, 4);                   // Array.Copy / memcpy — first n cells
ashuffle(deck, 52);                   // Random.Shuffle / std::shuffle
let i = afind(buf, 9);                // Array.IndexOf — first index or -1
let n = acount(buf, 9);               // count-if over the array
```

`ashuffle` is Fisher-Yates driven by the hashed LCG chain (ADDR_RAND
lives in `c.mem`: seeding = writing it, snapshot/rewind carry the
shuffle state with everything else). n is clamped to the array capacity.

### CONTACT EDGES — OnCollisionEnter2D / OnCollisionExit2D

```lila
collide Bullet vs Rock (12) enter { hit_begin }   // fires ONCE per contact
collide Bullet vs Rock (12) exit  { hit_end }     // fires ONCE per break
collide Bullet vs Rock (12) { hit_stay }          // v21: every touching frame

fn hit_begin(b: Bullet, r: Rock) { ... }  // 2 params: a + the first partner
fn hit_end(b: Bullet) { ... }             // 1 param: the departed partner is
                                          // unreachable by design (no
                                          // dangling refs, ever)
```

Enter/exit decls sharing an (A, B, radius) group MERGE into one pair
scan with a synthesized `touch_<B>_<radius>: u16` counter field on A —
the live partner count, refreshed every frame. Enter fires on the 0 -> n
edge (with the first touching partner), exit on the n -> 0 edge. The
plain stay form keeps v21's exact scan (byte-compat). The touch field
is image state — hashed, snapshot/rewind-safe for free. Still zero
collision machinery in the runtime.

### RAW u32 ARRAYS

```lila
arr u32[16] raw;                      // legal ONLY as array element type
raw[3] = 4242;                        // full 32-bit cells (the queue
                                      // substrate; SoA fields stay 1..16)
```

### The v22 file format

No new version: the new opcodes (0x8A NOISE1 .. 0x9A ACOUNT) ride the v5
header (any op > 0x7E forces it — emitted_version's existing rule).
Queues/stacks are plain arrays (the v3 array schema carries them);
contact edges are plain bytecode + a synthesized field. Pre-v20 runtimes
still reject v5 loudly — never by misdecode.

## v36 — the WebGL2 web tier (the editor's real renderer)

The browser editor (`web/editor.html`) renders the SAME 14-byte vertex
stream the CPU raster consumes, through WebGL2 — the full token
vocabulary, not the old flat-color Canvas2D approximation (which stays
as the no-WebGL2 fallback):

- **The clear pass** — the v14 checker or the v16 dusk ramp, with the
  ordered Bayer dither at the quantization site (`BAYER_SKY` on the Q8.8
  row colors — the exact integer algebra in GLSL).
- **The triangle pass** — stream order (the painter semantics), runs
  split per (additive, zflag) token key; Gouraud per-vertex color;
  additive saturating blend (glows test depth but never write it — the
  CPU rule); pattern-2 noise darkening (the `(x*7+y*13)&7` lattice);
  gradient tris carry the v16 `BAYER_G` dither at the quantization site,
  flat tris stay crisp (the flat fast path, honored).
- **The z mode** — `zbuf3d` runs depth-test LESS on the 12-bit token
  depth (z/4096 is exact in Depth24: the comparison is bit-exact), the
  far quad of the gate fixture depth-rejects against the near one while
  painter mode paints it — the knob discriminator, one cart, both
  truths.
- **The post pass** — the v16 vignette, the exact integer algebra
  (round the texel back to the integer channel, the f32 product of two
  small integers is exact, floor).

### The framebuffer-knob ABI (v36)

`lila_render_knobs()` / `lila_set_render_knob(bit, on)` — on BOTH the
wasm ABI and the C ABI (the tier-parity doctrine): the five
framebuffer-side fidelity knobs as one bitmask —
`bit0 zbuf3d, bit1 sky_dusk, bit2 dither, bit3 vignette, bit4
gamma_blend`. Four are hash-invariant (fb-only, never `c.mem` — pinned
by the wasm suite's 60-frame chain test under all knob states and
mid-run flips); `zbuf3d` additionally arms `tok3d`, so a 3D-drawing
cart's stream bytes — which live inside the hashed image — change under
it (test_v12's pin): the same policy class as `light3d`. Knobs persist
across cart loads and hot-swaps (set once at boot, exactly like the
runner's CLI flags). `light3d`/`fog3d` are deliberately NOT in the mask:
they are stream-content knobs whose result the stream already carries —
a stream renderer needs no knowledge of them.

### The web gate (`scripts/verify_web.sh`, verify.sh leg 8)

The editor's REAL boot path through headless chromium + software
WebGL2 (SwiftShader): four knob configurations of one fixture cart
(`demo/web_probe.lila` — every render class at hand-derivable
coordinates), each asserted three ways — the derived probe table
(`scripts/probe_web_calc.py`, the derivation instrument: the starfield
hash, the `cosA(0)=255` sprite transform, the depthShade curve, the
modulate/putPx blend stack, all validated against the native runner's
PNGs), the full-frame classified diff against the native CPU reference
(exact / ±1 / ±2 / boundary classes, ZERO pixels beyond the band), and
the cross-tier state hash: the wasm module in the browser and the
native `.so` — built from the same tree in the same gate run — hash
identically at every probed frame. Determinism: a fresh chromium
process reproduces the pixel readback hash and the state hash exactly.
Negative-tested: a dead vignette fails 13 probes + 239k pixels; a dead
z-test fails the discriminator probe; a corrupted expectation fails
its probe (which caught the gate's own signed-max bug — the instrument
discipline working on itself).

## v37 — the atlas + instance-feed surface (textured sprites in the browser)

The browser editor plays the HOST role for atlas content — the wgpu
host's v29/v27 boot flow, replicated in the browser:

- **The wasm ABI slice (tier parity, additive)** — the C tier's
  render-feed exports, mirrored in `wasm.zig`: `lila_texture_install`/
  `rect`/`count`/`clear` (the v29 mapping plane), `lila_sprite_count`/
  `vert_count`/`verts` (the Path-B manifest), and `lila_drawlist_count`/
  `instances`/`dropped_frame`/`expand` + `lila_drawlist_scratch` (the
  v27 instance feed; the scratch is the engine's own buffer — the wasm
  tier has no host malloc). Thin twins only: zero new engine behavior.
  The plane stays UNHASHED (test_v29texmap's red line, restated on the
  wasm surface: installs are hash-blind mid-timeline, every cart load
  clears the plane).

- **The editor's atlas boot** — fetch the forgepack (FGP1), parse the
  ATL1 page + ATLS rows in JS, upload the page as a NEAREST texture,
  and install the rects through the ENGINE's plane
  (`lila_texture_install`). The textured sprite draws render from the
  INSTANCE FEED: `lila_drawlist_expand` produces the bit-exact stream
  slice per draw (the oracle's own bytes), the uv is rewritten from the
  sprite's local bbox through the rect (the host's `build_gpu` form,
  quantized to u16 exactly like the host's copy), the texture REPLACES
  the flat fill, and the instance modulate multiplies the texel per
  channel (`fs_tex` semantics — `min(tb*mc>>8, 255)`). The textured
  instances paint AFTER the stream pass — the documented composition
  choice (the stream keeps the true order; the same class the wgpu
  host accepts).

- **THE TIER-GEOMETRY TRUTH the gate mapped** — the engine's stream
  quad spans `minx..maxx` with edge offsets riding `cosA(0)=255` (the
  Q15 LUT's `32767>>7`, NOT 256): an N-texel sprite renders N-1-ish
  pixels wide, and the per-vertex uv spans N texels over that span —
  the oracle's uv is STRETCHED relative to the wgpu host's, whose
  analytic `cos(0)*256 = 256` renders the same sprite one pixel wider
  with 1:1 texel mapping. The two GPU tiers sample DIFFERENT texels
  mid-quad. That is §9.1's content-equality doctrine mapped precisely:
  the browser editor renders the ENGINE'S OWN bytes, so its reference
  is the ORACLE semantics — a full-frame f64 replica of the exact pixel
  chain (checker + starfield + flat fills + textured composites),
  emitted by `scripts/probe_web_tex_calc.py` and anchored empirically
  on both sides: bit-exact against the CPU raster outside the textured
  spans (261,680 pixels, 0 beyond 1 LSB) and bit-exact against the wgpu
  host's raster on the tier-safe corner (the top-left 3x3 texels of
  each quad, where the two uv mappings still agree). The fixture's
  polys are deliberately ASYMMETRIC (`[-3..4]`, `[-7..8]`): a symmetric
  poly's screen span is always odd, which puts a pixel center at the
  uv midpoint t=0.5 exactly — an f32 interpolation tie where the GPU's
  floor can differ from the f64 model by one texel row; an even span
  makes the tie class structurally unreachable.

- **The tex gate leg (verify_web.sh, configs T_f1/T_f4)** — the editor's
  REAL boot path with the forgepack: the derived probes (18/20 per
  frame, every texel class incl. the non-white modulate and the white
  diagonal), the full-frame diff against the DERIVED replica (ZERO
  pixels beyond the 2-LSB band), the cross-tier state hash (the
  install flow is hash-blind — wasm == the same-tree .so), and
  determinism in a fresh chromium process. The wgpu host's `--dump-ppm`
  joins as the dev-side anchor + the GPU-tier determinism proof for the
  cart (`--determinism` on lavapipe). NEGATIVE-TESTED: a pack with no
  ATLS rows fails the boot loudly ("atlas vacuous: no rects
  installed"); every rect shifted +8 fails 12/18 probes (the corrupted
  rect class); the frame-race self-check (J.frame must equal the
  requested frame) catches the virtual-time truncation class.

## v38 — gamma_blend native on the GL tier (the ping-pong dst-read blend)

The named v36 follow-up, landed: the browser tier renders the engine's
v15 linear-light blend exactly. The knob surface is unchanged (bit 4 of
`lila_render_knobs`/`lila_set_render_knob`, fb-only, hash-invariant);
what changed is the GL path: under the gamma knob the editor's tri pass
switches from GL's fixed-function blending (which cannot express
`L2S[S2L[dst] + ...]` — the mix happens in LINEAR light, not in sRGB
codes) to an explicit dst-read blend in exact u32 algebra.

- **The shader contract (GL_FS_TRI_G)** — every value the engine blends
  on is a u8/u16, so GLSL ES 3.0's integer ops replicate putPx
  bit-exactly: the S2L-converted vertex colors ride the vertices
  (gradient tris interpolate in LINEAR light — the engine's own v15
  semantics; alpha stays coverage), the fragment encodes the per-pixel
  source code through the L2S texture (`L2S[clampChan16(colx + BAYER_G)]`
  — flat tris skip the G dither and ride the `L2S[S2L[c]]==c` round trip
  back to the exact vertex code, the test_raster pin asserted in JS at
  LUT build), darkens pattern-2 noise through `darkenLin`, then blends:
  `L2S[lutIdx(S2L[dst] + (S2L[src]*a>>8) + dth)]` additive,
  `L2S[lutIdx((S2L[src]*a + S2L[dst]*(256-a) + 128 >> 8) + dth)]` alpha
  (the dither joins the LINEAR index INSIDE the lutIdx clamp — the
  engine's exact parenthesization), `a==255` the opaque fast path,
  `a==0` the passthrough. The LUTs are the comptime pair rebuilt in JS
  (f64, half-up rounding == zig `@round` on non-negatives) and uploaded
  as R16UI/R8UI integer textures.

- **THE CARRY IS THE DESIGN'S LOAD-BEARING PIECE** — the first draft
  ping-ponged per RUN and the gate caught two diseases at once: (1) a
  run's triangles only cover their OWN pixels, so the write target's
  untouched pixels went two runs stale — the starfield vanished the
  moment a later run wrote over it; (2) within one draw, a blended tri
  reads the PRE-DRAW texture snapshot — the HUD never saw the 3D quads
  that shared its run. The engine's putPx is per-pixel sequential, so
  the order-sensitive surface is the TRI: an opaque tri (every vertex
  a==255, non-additive) draws IN-PLACE (no dst read, no blit, u_src
  parked on the unattached texture — sampling the draw target is UB
  even if no branch fetches); a blended tri reads the head, so
  consecutive blended tris BATCH only while their bboxes are pairwise
  disjoint (no shared pixel = no intra-batch dependency), and every
  batch is preceded by the fullscreen carry blit current->other
  (`glBlitFramebuffer`, NEAREST, RGBA8 — an exact copy). The depth
  renderbuffer is SHARED across both targets so the z runs accumulate
  across swaps. GL blending stays DISABLED — the shader IS the blend.

- **The exactness classes** — flat blended pixels are BIT-EXACT (the
  u32 algebra on exact u8 dst reads + the round-trip-encoded source);
  the gamma gate configs demand tol 0 on every flat-blend probe, and
  the full-frame diff runs 262,080/262,080 pixels EXACT (worst=0) on
  the knob-alone config, the 4-frame motion config, AND the full
  dusk+dither+vignette+gamma composition — the gamma tier is MORE
  exact than the legacy path (which carries the /255-vs-/256 blend
  band and the un-replicated per-blend dither; both closed here: the
  shader replicates the BAYER_SKY join exactly, so the dithered gamma
  band stays 2 instead of the legacy 3). The gradient class remains
  the f32-vs-Q16.16 interpolation band (tol 1) — the same class the
  legacy path documents, mostly absorbed by the L2S encode (~257
  linear units per output LSB).

- **The gamma gate leg (verify_web.sh, configs E_f1/E_f4/F_f1)** —
  same fixture, the knob through the ABI: the derived probes
  (`probe_web_calc.py` grew the gamma mode — the S2L/L2S pair in f64,
  `put_px_gamma`, `darkenLin`, the linear-space gradient interpolation,
  all validated against the native runner's `--gamma` PNGs first: 43
  probes, 0 fails, every one at d=0), the full-frame diff vs the
  native reference (ZERO beyond band), the cross-tier hash (gamma is
  fb-only — k=16/k=30 hash identically to k=0, restated live),
  determinism on E_f1 in a fresh chromium process. NEGATIVE-TESTED:
  rendering with the knob OFF against the gamma expectations fires 7
  probes (d up to 67) + 11,295 beyond-band pixels (the two blends are
  different worlds — the gate discriminates); a +5-corrupted
  expectation fires its probe (the per-channel absolute compare).

- **NOT claimed**: gamma over the TEXTURED sprite pass (the
  host-composition class — the engine has no opinion about host-owned
  pixels; the pass keeps the legacy fixed-function blend under the
  knob, documented in the editor's honest-limits header), the Canvas2D
  fallback (cannot dst-read per pixel — stays legacy entirely), and
  the wgpu host (no gamma at all — its probe gate pins the default
  knobs; a GPU-tier gamma host path is unstarted).

## v39 — the putPx per-blend dither on the LEGACY GL path (ONE walk, two blend formulas)

The last named blend band, closed: the knob-off path no longer leans on
GL's fixed-function blending. The v38 gamma arm proved a shader can
replicate the engine's putPx exactly; v39 adopts THE SAME per-tri
ping-pong dst-read walk for the legacy (8-bit sRGB) arm — the walk is
ONE code path now, and the knob selects only WHICH exact putPx the
fragment computes plus the color space riding the buffer.

- **The legacy arm's algebra (GL_FS_TRI_L)** — the engine's default
  putPx, branch for branch, in u32 integer ops: the convex blend
  `(src*a + dst*(256-a) + 128 + dth) >> 8` with the BAYER_SKY dither
  joining at the engine's +128 slot (PRE-shift, the v16 contract); the
  additive path `min(dst + ((src*a) + dth + 128) >> 8, 255)` — round +
  Bayer — under the dither knob, and TRUNC `min(dst + ((src*a) >> 8),
  255)` without it (two genuinely different machines, never the same
  shader branch); `a==255` the opaque fast path; `a==0` the passthrough.
  Every numerator fits u32 by construction (src*a + dst*na <= 65280,
  128+dth in [8,248]) so no signed shift is ever taken — GLSL ES leaves
  arithmetic-shift-on-signed implementation-defined and bit-exactness
  does not lean on it. Gradient tris ALWAYS quantize at the accumulator
  (clampChan round, BAYER_G joins under the knob) — the v36 FS skipped
  the no-dither round, a sub-LSB band rider closed here; pattern-2 noise
  keeps the sRGB darken `((c*0x70)>>8)` on this arm (the gamma arm
  darkens in linear light — both exact for their space).

- **The walk is the v38 walk, verbatim** — opaque tris (every vertex
  a==255, non-additive) draw IN-PLACE with u_src parked on the
  unattached texture; blended tris batch only while pairwise
  bbox-disjoint; every batch is preceded by the fullscreen carry blit
  (the frame's history HANDED to a pass that writes elsewhere); the one
  depth renderbuffer shared across the ping-pong pair so z accumulates.
  The v36 run-level fixed-function draw loop, the plain scene FBO, and
  the dead `uniform float u_dither` in the tri VS (a link-time type
  conflict with the FS's int — caught live by the gate; compile-only
  probes pass link errors, the session's lesson) are all gone. The
  Canvas2D fallback and the textured-sprite pass are untouched.

- **The instrument tells the engine's truth for every config now** —
  `probe_web_calc.py` grew the missing v16 branch (the legacy additive
  round + Bayer form, never modeled before because no GL path
  replicated it), `base_bg` models the star-blend dither for the legacy
  configs too (dither = the knob, not knob-and-gamma), and every
  blend/additive probe demands tol 0 — the v36-era dither bump (tol 2)
  is retired. Validated against the native runner's PNGs FIRST: all 7
  configs, every tol-0 probe at d=0 (C_f1's newly-dithered model
  included); the gradient class stays tol 1 (d<=1 observed).

- **The gate results** — the band is 2 everywhere now (the v36
  stacked-blend 3 exemption retired; the band is the pure anomaly
  ceiling, expected empty): A_f1/A_f4/B_f1 exact 262028 + d1 52 (the
  gradient interiors) + 64 boundary px, d2 = 0, over = 0; C_f1 exact
  262078 + d1 2 (the BAYER_G dither absorbs most of the f32 residual);
  E_f1/E_f4/F_f1 hold the v38 bank at 262080/262080 EXACT; the T legs
  pass unchanged (their d1 class is the v37 tier-geometry find); the
  cross-tier hashes all match; determinism reproduced in fresh chromium
  processes on A_f1 (the walk, not just the gamma arm), E_f1, T_f1.
  NEGATIVE-TESTED: the blend reverted to the v36 fixed-function
  equivalent (f32 a/255 mix + round, no dither, no trunc) fires 5 probes
  + 32 band pixels on A_f1 and 8 probes + 23 band pixels on C_f1 (the
  exact classes v39 closed, reappearing on demand); a +5-corrupted
  expectation fires its probe at d=5; the restored shader is green.
  One cold-start flake class re-observed and reclassified (unchanged):
  a SwiftShader ReadPixels stall once ate the virtual-time budget on
  F_f1 — the gate's own retry doctrine and a full re-run carried it.

- **NOT claimed**: the per-blend dither on the TEXTURED sprite pass
  (still fixed-function — the host-composition class; it could adopt
  the same walk, the named follow-up), the Canvas2D fallback (no
  per-pixel dst read), the wgpu host (no dither-replication claim),
  additive textured sprites, and the gradient f32-vs-Q16.16
  interpolation class (tol 1 by nature — it is an interpolation class,
  not a blend class; 52 px at d1 on a 65x64 gradient quad is its
  measured size). Zero engine bytes changed: the native runner's
  output IS the contract this tier replicates.

## v40 — the textured pass joins the walk (the LAST blend band; the additive textured arm + the overlap proof)

The named v39 follow-up, landed: the TEXTURED sprite pass leaves GL's
fixed-function blending too. The modulated texel rides the SAME legacy
putPx algebra the flat tris walk (v39's GL_FS_TRI_L form) through the
same ping-pong carry discipline — the browser pipeline has no
fixed-function blend left anywhere.

- **The textured putPx (GL_FS_TEX)** — the texture REPLACES the flat
  fill as before (chan_mul modulate, the v37 semantics), but the store
  is now the engine's own branch-for-branch u32 algebra on the
  modulated texel as the SOURCE byte and the modulated alpha
  (chan_mul(texel.a, mod.a) — 254 for opaque texels, so the a==255 fast
  path can never fire and the convex dst-leak at 2/256 is the engine's
  own semantics, modeled exactly): convex `(c*a + d*na + 128 + dth)>>8`
  (no clamp — the numerator tops at 65273), additive round+Bayer under
  the dither knob vs TRUNC `min(d + ((c*a)>>8), 255)` without it, a==0
  the passthrough. The BAYER index uses the CPU's y-down row (py =
  H-1-p.y), the same table at the same +128 slot as the tri shaders.
  GL blending stays DISABLED on the pass; the walk's ping-pong head is
  the draw target and the post pass reads it.

- **The batching extends the v38/v39 doctrine** — every textured
  instance samples dst (the 254-alpha leak), so a batch writes ONLY via
  the carry: the fullscreen NEAREST blit hands the frame's history to
  the other side, and instances batch per additive bit while pairwise
  bbox-disjoint. An OVERLAPPING instance forces a batch boundary, so
  instance N+1 reads instance N's OUTPUT — the composition order class
  the pairwise-disjoint T fixture could never exercise. Composition
  stays after-the-stream (the documented v37 choice): fills first in
  stream order, then textured instances in draw order — the instrument
  models the TRUE composition for the overlap case (per-draw
  interleaving is only order-equivalent for disjoint instances, the
  equivalence the v37 header documented).

- **The T legs go fully exact** — the v37 blend band (the browser's
  f32 a/255 source-over vs the replica — 513 px at d1) is CLOSED:
  T_f1/T_f4 now render 262,144/262,144 pixels EXACT against the
  derived replica (worst=0, d1=0 — the tier-geometry find left no
  residue in this fixture; the asymmetric-poly discipline holds). Every
  in-mask probe demands tol 0; the under-fill (the stream's flat quad
  under each texture) is modeled.

- **The Add_f1 leg (demo/web_probe_add.lila — the new fixture)** — the
  T fixture's token bit is 0 on EVERY draw, so the additive textured
  arm and the overlap rule had no standing coverage. The additive cart
  discriminates: mid-alpha additive over the checker (a=127, tint
  0x80808080 — the trunc form separates from round), the modulate +
  a=254 saturation class (min 255 over the checker), additive over a
  BRIGHT flat dst (the stacked additive class), and the OVERLAPPING
  quadd pair. Result: 262,144/262,144 EXACT, all 450 texel-center
  probes at d=0 (a full texel grid per instance, self-selected by the
  uv inversion against the oracle span). No wgpu anchor for this leg
  (the tier-geometry class makes mid-quad host comparisons invalid and
  the additive f32-vs-trunc band is wider than the discrimination it
  would buy; the derived replica + the CPU flat anchor carry it).

- **NEGATIVE-TESTED three ways**: the additive branch flipped trunc ->
  round fires 256 probes (d=1 each, the badge's discriminating texels
  — the exact closed form reappearing on demand); the convex branch
  reverted to the v37 /255 f32 mix fires 10 probes + 286 band px on
  T_f1 (the dst-leak class: got [253,0,0] want [253,1,1]); a
  +5-corrupted expectation fires its probe at d=5. The restored shader
  is green end-to-end.

- **NOT claimed**: the GAMMA knob over the textured pass (the pass
  keeps the legacy 8-bit blend under the gamma knob — the engine has
  no gamma opinion about host-owned texels; the named follow-up wants
  a forge+gamma gate config), the Canvas2D fallback (no per-pixel dst
  read), the wgpu host (its own f32 composition — the host-composition
  class), and the dither knob over textured instances (implemented —
  the same u_dither uniform feeds BAYER — but the standing fixtures
  run knobs=0; the knob-on textured class is unproven). Zero engine
  bytes changed: the .zig/.rs are untouched, the native runner's
  output IS the contract this tier replicates.

## v43 — dusk/vignette over the instance composite (the post-pass composition classes get standing legs over textured AND PGX pixels)

The named v42 queue rung, landed: the two POST-side knob states — the
dusk sky (sky_dusk) and the vignette — get standing gate legs over
the TEXTURED and PGX instance composites. Until v43 these classes had
coverage only on the flat cart (the C/F legs, knobs=14/30); the
instance carts ran knobs 0/4/16/20 — dusk and vignette had never met
an instance span in a gated leg. The rung's character is PROOF, not
repair: zero browser bytes changed, zero engine bytes changed; the
browser's post shader (the v16 algebra replicated since v36) and dusk
clear were already correct, and the four new legs (T_C_f1/T_F_f1 at
knobs 14/30 over the atlas-textured cart, PGX_C_f1/PGX_F_f1 over the
PGX cart) came green on the FIRST full gate run — 262,144/262,144
pixels bit-exact on the textured legs, 262,055 + the 89-px boundary
class on the PGX legs, every tol-0 probe green, cross-tier hashes
matching at k=14/30, both full-composition legs reproduced in fresh
chromium processes.

The doctrine the rung pins, in the engine's own vocabulary: the
vignette is a FRAMEBUFFER-ONLY post pass — `f = 256 - ((r2*90)>>17)`
with dx/dy measured from the frame center on the CPU row, `out =
(v*f)>>8` per RGB channel — applied ONCE to the FINAL composite,
after every clear, star, under-fill and instance; it never joins the
blend chain, never touches alpha, and never dithers (dither lives at
the QUANTIZATION sites — the sky ramp, the Gouraud accumulators, the
per-blend putPx — not at the post multiply). The dusk sky is a CLEAR
class: the baked comptime Q8.8 row ramp (SKY_STOPS sRGB lerp, 512
rows) replaces the checker, the BAYER_SKY offset thresholds the
sub-LSB fraction at the ramp's quantization site under the knob, and
the starfield composites ADDITIVELY over it (the clear is not a put;
stars are stream-drawn after it). Under gamma the post multiply is
unchanged — it multiplies the final sRGB bytes; the composition
order clear -> stream -> instances -> post is the engine's rasterize()
order, and the browser's pass structure mirrors it exactly.

The instruments (probe_web_tex_calc.py / probe_web_pgx_calc.py) grew
the model: post_vig multiplies the replica's final composite byte;
the dusk base swaps the checker for sky_q88 + BAYER_SKY; the probe
tables grow the dusk classes (sky_row / star_over_sky at the flat
cart's C/F positions) and the knob-aware labels (the half-scale
sprite's bg-side columns become half_bg_* under the sky knob). The
dump-before-derive doctrine held per knob state: the runner's --sky
--dither --vignette [--gamma] frames anchor the flat worlds FIRST
(261,680 / 259,147 pixels, worst 0, all four anchors green on the
first try), and the derived replicas carry the vig over the span
interiors — the whole frame diffs against the browser's readback.

NEGATIVE-TESTED 6 ways (v43_negtest.sh): the vignette dropped (the
post pass pinned to a plain copy) fires 18 probes + 248,407
over-band pixels; the post-site rounding (+0.5 at the shader's outer
floor — the engine's (v*f)>>8 TRUNCATION) fires 13 tol-0 probes (the
v42 quantization-site doctrine, now proven on the post pass); the
dusk ignored (the sky quad pinned to the checker under knobs=14)
leaves most span interiors within tol but burns the frame — 261,631
over-band pixels; the composition ORDER corrupted in the instrument
(the vig applied to the BASE pre-blend, the final post dropped)
fires the CPU anchor at 49 pixels / worst 33 — the anchor
discriminates the ORDER, not just the values; a +5 corruption fires
all 18 probes at d=5; the restored tree re-runs green. Two
negtest-engineering lessons banked: (a) the pipefail trap — under
`set -o pipefail`, `failing-python | rg -q match` returns PYTHON's rc
even when rg matched, silently swallowing the fire (capture the
output, then rg it); (b) a corruption can leave sparse probes cold
while the full-frame diff burns — the fire criterion must accept
EITHER the probe count OR any over-band pixel.

Zero engine bytes changed: the .zig/.rs are untouched. NOT claimed:
the palette-alpha PGX class (PPM assets carry no alpha; QOI is the
door), Canvas2D, the wgpu host's own composition (it pins default
knobs — dusk/vig never run on that tier).

## v45 — the atlas-TEXEL-ALPHA class (the texel's own alpha byte through the whole browser atlas chain, on both blend arms)

The named v44 queue rung, landed: the sibling of the payload-alpha
rung through the other door. Every atlas texel in every earlier gated
cart shipped from a PPM (the img.rs decoder pins a=255), so the
textured pass's coverage was ALWAYS tint-derived — chan_mul(255,
tint_a); no texel with 0 < a < 255 had ever met a gated leg. The
language-side change is again a GROWN CART, not new syntax: the SECOND
QOI asset in the tree (alphatex.qoi, 16x16 RGBA, 141 unique colors —
scripts/gen_v45_fixture_qoi.py), mapped to #alphatex (convex) on the T
cart and #addalpha (add:true — the additive arm) on the Add cart. The
141-unique noise field forces the ATLAS decide — pgx::try_cover bails
at MAX_COLORS=16, A8 demotes on the white round-trip residual,
Palette(8) ships lossless with the alpha byte riding the RGBA32 bank,
and the forge's atlas page is built from the DECODED ORIGINAL pixels
(the pack-level round-trip proof: 72 mid-alpha + 32 zero-alpha texels
byte-exact through QOI decode -> palette pack -> decode_with -> page
blit).

Five classes ride both arms under every knob state: the mid-alpha
texels (hull a=140 -> cov 139, stripe a=96 -> 95 — PAYLOAD coverage,
not tint-derived; the additive arm's hull 139 / stripe 95 in the
truncating blend had never been seen), the GHOST [R,G,B,0] texels (the
convex putPx no-op; under gamma+dither the ADDITIVE arm is NOT a
no-op — L2S[lutIdx(S2L[d]+dth)], the DST dithers through the LUT
round-trip, proven on AddGD through the atlas page), the VOID
[0,0,0,0] texels (the no-op with sc=0), and the opaque OPQ control
(a=255 -> the 254 class). THREE new draws per cart, append-only: the
standalone at (400,96) white tint, the STACK at (404,100) (tint
0x80808080 convex / 0x80C0FF80 additive — the mid-over-mid deep
dst-read chains), and the PURE instance at (204,64) — the 15/16 uv
stretch parks the standalone's stripe/void rows inside the stack span,
so the third instance carries every class's single-blend leg. The
STACK forced the T instrument's honest two-phase composition
restructure (ALL fills in stream order, then ALL textured instances in
draw order — the Add doctrine; every old label byte-stable through
it, proven by the pre-edit emit diff).

The gate now CAPTURES both packs' forge reports with explicit decide
asserts ('141 uniques -> palette8') and 21+20 named-probe presence
asserts; the wgpu tier-safe anchor grew an admission rule of its own
math — spans whose 3x3 corner texels modulate to anything but the
a=254 leak class are excluded (the STACK's a=127 corners would leak
|dst-clear|/2, far beyond band 2). The same knob matrix re-derives:
every T leg 262,144/262,144 px BIT-EXACT (39/41 tol-0 probes), every
Add leg 262,144 BIT-EXACT (1238 tol-0 probes — 20 named classes plus
the every-texel grid over the three new spans), the CPU flat anchor
bit-exact under every knob state, WEB PASS 32/32 + determinism x7 on
the first full gate run. The model hand-verified channel-by-channel
at nine positions before the browser ran (the hand-verify itself
caught the white-tint modulation class: chan_mul(c,255) = c-1 rides
every texel). NEGATIVE-TESTED 9 ways (v45_negtest.sh): the sampled
texel alpha pinned 255 fires 16 probes + 213 over-band; the a==0
branch rendering fires 6 + 72; the convex +128 slot dropped fires 33;
the additive trunc site rounded fires 798 on Add_f1 (the payload
coverage burning wholesale); the textured gamma additive dth dropped
fires 330 on AddGD_f1 (the GHOST LUT-dither class); the derived
replica's alphatex spans corrupted fire 554 over-band; the +5
expectations fire all 21 at d=5; both legs re-run green on the
restored tree.

Zero browser bytes changed (editor.html untouched — the FS already
modulated tb255.a; the chain is data-driven end to end), zero engine
bytes changed. NOT claimed: Canvas2D, the wgpu host's own composition
(it pins default knobs, and its tier-safe anchor now honestly excludes
the mid-alpha corners by the band's own math), and the mid-alpha
sprite with FEW colors deciding ATLAS over PGX (try_cover covers it;
the 141-unique field is what forces the atlas door — the decide is
byte-driven by construction).

## v44 — the palette-alpha PGX class (QOI is the door; the PGX1 payload's alpha byte through the whole quads chain)

The named v43 queue rung, landed: the three alpha classes the v42
fixture generator explicitly did NOT claim — mid-alpha palette
entries, [R,G,B,0] (rects ship, putPx no-ops them), and [0,0,0,0]
(the no-quad: try_cover ships ZERO rects) — now have standing gate
legs on BOTH blend arms (convex via #alpha, additive via #addalpha
add:true — the batch-token doctrine gives the quads the declared
poly's additive bit), under every knob state. The language-side
change is a GROWN CART, not new syntax: the first QOI asset in the
tree (alpha.qoi, 16x16 RGBA — the img.rs decoder has shipped since
the format table; `sprite #alpha = forge_pgx/alpha.qoi` in the
.lilaforge manifest resolves through the same magic-sniffing import),
two new sprite declarations (same 16x16 poly shape as #ship), and
four new draw() calls. The forge decides PGX twice ("5 flat colors
-> 10 rect quads", 138B beating the 4bpp palette's 152B — the gate
now pins the decide with an explicit forge-report assert); the
greedy cover was hand-traced rect-by-rect BEFORE the forge ran, and
the VOID corner's zero-rects rule came out exactly as traced.

In the engine's own vocabulary, the classes the 25 new tol-0 probes
carry per config: the mid-alpha coverage is chan_mul(pal_a, tint_a)
— hull a=140 -> 139 at tint FF, 70 at tint 0x80 (the mid-over-mid
STACK: hull a=70 over hull a=139 over the double-modulated
under-fills, the deep dst-read blend chain through the batch
boundary), stripe a=96 -> 95; the additive payload arm truncates
(sc*a)>>8 at values v42 never produced (its additive coverage was
always tint-derived from a=255 palettes); the GHOST [R,G,B,0] ships
rects that putPx no-ops on the convex arm (the a==0 hard pass-through)
but NOT on the additive gamma arm under dither — L2S[lutIdx(S2L[d]+
dth)], the DST dithers through the LUT round-trip, the strongest
class in the rung (the PGXGD_f1 leg, knobs=20); the VOID corner has
NO rects in the payload, so nothing ever covers it — the under-fill
stands, and the half-open edge probes pin the colored blocks' rect
boundaries one step off each edge.

The rung's character is PROOF, again: zero browser bytes changed,
zero engine bytes changed — the PGX1 parser read the alpha byte all
along, buildPgxRun modulated it all along, the tri FS's putPx arms
were already exact — but "general by construction" is not "proven
against a payload that carries the byte". The six PGX legs re-derive
over the grown cart (117 probes each, 262,055 px bit-exact + the
89-px rotated-ship boundary class), the CPU flat anchor (258,489 px
outside the now-12 spans) is bit-exact under every knob state, and
the model was hand-verified channel-by-channel at seven positions
before the browser ran. NEGATIVE-TESTED 9 ways (v44_negtest.sh):
the parser alpha pinned 255 fires 22 probes + 570 over-band; the
a==0 branch rendering fires 4 + 257; the convex +128 slot dropped
fires 95; the additive trunc site rounded fires 14 + 125; the tri
gamma additive dth dropped fires 12 + 168 on PGXGD_f1; the derived
alpha spans corrupted fire 736 over-band; the +5 expectations fire
all 25 at d=5; both legs re-run green on the restored tree.

NOT claimed: the atlas-TEXEL mid-alpha class (a QOI fixture through
the ATLAS decide on the T cart — no texel with 0 < a < 255 has met
a gated leg either), Canvas2D, the wgpu host's own composition (it
pins default knobs), and the mid-alpha sprite that decides ATLAS
instead of PGX (byte-driven; alpha-carrying art with many colors
belongs to the palette path by construction).

## v42 — PGX sprites in the browser (the texture-as-geometry path; the flat-tri quantization the rung forced)

The named v41 follow-up, landed: the BROWSER EDITOR renders PGX
sprites — the forgepack's texture-as-geometry class (FORGE covers flat
art with <=16 colors as <=384 rects; the host rasterizes them as an
indexed-quad mesh, zero texel reads). Until v42 the browser had no
such path: a PGX sprite rendered as its declared flat polys only (the
under-fill, forever — PGX sprites never install an atlas rect, so the
v37 textured pass skipped them by construction).

The editor now parses PGXS (u16 count + {sprite, tex} rows) + PGX1
sections (w, h, palette, 9-byte rects) at boot, maps every rect onto
the declared poly's local bbox with the wgpu host's exact formula —
round-half-away-from-zero on the SUM `bx0 + x/iw*bw` (Rust's
`.round()`, not JS `Math.round`: at the half-scale sprite's
negative-side .5 boundaries the two disagree by a pixel, and the
fixtures' 1-px stripes collapse under the wrong one) — transforms the
quads with the expansion oracle's own Q24.8 algebra (the comptime
SIN_LUT — `int(sin(i*(360/4096)*pi/180)*32767)`, trunc toward zero;
`sinA = LUT[ang&0xFFF]>>7`, `cosA = LUT[(ang+1024)&0xFFF]>>7`; mul256
= the i64 product >>8; the (bx+%rx)>>8 floor to the stream's i16
geometry — replicated BigInt-exact in JS, and V8's Math.sin agrees
with glibc bit-exactly on all 4096 entries), and walks the quads
through the FLAT putPx tri arms in the SAME post-stream instance walk
as the atlas runs. One run list, two kinds; a batch shares the add
bit, the pairwise disjointness AND the kind; the flush picks the
program and VAO per run. The batch add bit is the sprite's first
DECLARED vert token (drawlist's batch token — an `add:true` PGX
sprite renders its quads additively though the replacement verts
carry tok 0, the wgpu host's `b.token` semantics); coverage is the
modulated alpha (chan_mul(255,255) = 254 — the opaque fast path can
never fire); under gamma the modulated bytes ride S2L like any flat
tri vert.

The gate: PGX_f1/PGXG_f1/PGXGD_f1/PGXD_f1 (knobs 0/16/20/4) + PGX
determinism — 26 legs total, all green; every PGX leg 262,055+ pixels
exact (d1=0, over=0), 92 tol-0 probes per state, cross-tier hashes ok.
The fixture carries BOTH instance kinds overlapping in draw order (the
cross-kind composition), a half-scale bbox (the rounding
discrimination), a rotated+scaled instance (the transform classes),
and an additive PGX pair (the batch-token arm). No wgpu anchor — the
Add_f1 doctrine (the wgpu host REPLACES the rows and transforms in
f32, the tier-geometry class); the derived replica +
the CPU flat anchor under all four knob states carry the leg.

THE SHADER FIX THE RUNG FORCED: flat tris now QUANTIZE in the legacy
tri FS (`floor(srcf + 0.5)` in the v_grad==0 branch). The interpolator
sums three IDENTICAL vert colors through F32 barycentric weights whose
sum can carry an epsilon on some geometries (SwiftShader's 45-deg
small tris exposed it), and the FS's raw `uvec3(clamp(srcf))`
truncates — dropping the exact byte by 1 (a 275-px diagonal band at
exactly 1 LSB). The fix is the engine's own "flat tris always
quantize" doctrine; a no-op for exact colors (every legacy leg re-ran
byte-identical), the restoration for drifted ones.

The boundary-class fix the rung exposed: the PGX instrument emits
CENTER-TRANSLATED boundary segments (-(0.5,0.5)) so the gate's
integer-point exemption covers exactly the pixels whose CENTERS lie
on an edge — the v36 integer convention happened to work for +1-slope
fan diagonals but is one off for -1-slope edges (the rotated quads'
first run caught 27 over-band pixels there).

NEGATIVE-TESTED 6 ways: the status quo (the PGX branch disabled)
fires the gate's PGX-vacuous assertion; a +5 corruption fires 92
probes at d=5; the sinA/cosA swap (invisible at 45deg — sin==cos
there) fires 46; Math.round fires EXACTLY the 2 half-scale stripe
probes; the batch token pinned 0 fires the 6 additive probes; the
restored tree re-runs green. Zero engine bytes changed: the .zig/.rs
are untouched, the native runner's output IS the contract this tier
replicates. NOT claimed: the palette-alpha PGX class (PPM assets
carry no alpha; an alpha-carrying source — QOI — is the door), the
Canvas2D fallback, the wgpu host's own composition.

## v41 — the knob states over the textured composite (gamma native on the textured pass; the dither knob proven on both arms)

The named v40 follow-up, landed — and its queue sibling retired in the
same stroke: the GAMMA knob gets its own textured arm, and the DITHER
knob's textured coverage goes from "implemented but unproven" to a
standing gate leg on BOTH blend arms. The full {legacy, gamma} x
{convex, additive} x {dither, no-dither} matrix of the textured
composite now has a green leg in every cell.

- **The gamma textured arm (GL_FS_TEX_G)** — the SAME source byte (the
  modulated texel: chan_mul stays in sRGB byte space, the engine's
  fs_tex semantics; the modulated alpha is COVERAGE and never
  converted — raster.zig's own rule) through the engine's gamma putPx
  branches: convex mixes in LINEAR light through the LUT pair
  `L2S[lutIdx(((S2L[c]*a + S2L[d]*na + 128)>>8) + dth)]`, additive
  accumulates linear with the TRUNCATING `>>8`
  (`L2S[lutIdx(S2L[d] + (S2L[c]*a>>8) + dth)]` — no round/trunc split
  under gamma; the v16 split is the legacy arm's form), the dither
  joins the LINEAR index INSIDE the lutIdx clamp, the a==255 fast
  path stays dead for 255-alpha texels (chan_mul(255,255)=254) and
  a==0 passes through. The LUTs are the flat tri arm's own textures
  (units 2/3); the walk, batching, and carry discipline are UNCHANGED
  — only the blend algebra differs from GL_FS_TEX, exactly the
  triL/triG split of v38/v39 lifted onto the textured pass.

- **The gate matrix** — six new legs, every one 262,144/262,144 pixels
  BIT-EXACT against the derived replica (worst=0, d1=0): TG_f1/TG_f4
  (knobs=16, the gamma convex arm on both motion frames), TGD_f1
  (knobs=20, the linear-index dither), TD_f1 (knobs=4, the legacy
  +128-slot dither — the implemented-but-unproven v40 branch), and
  AddG_f1/AddGD_f1/AddD_f1 on the additive cart (the additive arm's
  gamma, gamma+dither, and legacy+dither states — 450 texel-center
  probes each, all tol 0). Determinism extended to the gamma texture
  walk (TG_f1 in a fresh chromium process: pixelHash + state hash).
  The gate is 18 config legs + 4 determinism runs, all green.

- **Dump-before-derive, per knob state** — the CPU anchor ran under
  EVERY knob state before the browser did: the native runner's
  --gamma / --gamma --dither / --dither frames vs the replica outside
  the textured spans, both carts, both frames — 8 anchors, all worst 0
  (the flat world under the knobs is bit-exact against the engine
  itself). The knob'd legs are single-reference (the derived replica
  covers the in-mask region too — the wgpu host pins default knobs, so
  there is no GPU anchor for them; the CPU flat anchor + the replica
  carry the legs, the same doctrine as Add_f1).

- **The instruments thread the knobs all the way through** — both tex
  instruments (probe_web_tex_calc.py, probe_web_add_calc.py) now take
  a knobs argument on every emit/validate path; the gamma machinery
  already lived in probe_web_calc.py's put_px (the v38 flat work), so
  the threading is the work, not the model. En route: starfield()
  proved to be rebuilt PER PIXEL inside base_bg (262k 32-hash list
  builds per frame) — memoized as the pure function it is, proven
  BYTE-IDENTICAL against the un-memoized emit (all six derived raws +
  the expectations JSON compared equal) and 18x faster (the 6-config
  emit: 3m29s -> 11.5s).

- **NEGATIVE-TESTED three ways** — (1) the v40 STATUS QUO: the
  texture pass pinned to the legacy arm under the gamma knob fires
  9/18 TG_f1 probes + 54 over-band pixels at worst=4 (the dark-tint
  texels' linear-light signature: got [253,1,1] want [253,5,5] — the
  new leg discriminates exactly the state this rung closed); (2) the
  dither knob ignored in the texture pass (u_dither pinned 0) fires
  TD_f1 (2 probes at d=1 — the +128-slot class) and TGD_f1 (10 probes,
  worst=5 — the linear-index class); (3) a +5-corrupted expectation
  fires its probe at exactly d=5. The restored tree is green
  end-to-end.

- **The LINK probe, as a tracked tool this time** — mk_shader_probe.py
  was lost in the post-v39 salvage hygiene sweep while the worklog
  still called it "the tracked tool" (a claim, not evidence — the
  standing lesson applied to our own records). Recreated and committed:
  it extracts EVERY shader pair the editor links (evaluating the
  template literals with node, exactly as the browser sees them) and
  probes compile+LINK under SwiftShader — all 6 pairs green, the new
  GL_VS_TEX + GL_FS_TEX_G included.

- **NOT claimed**: the Canvas2D fallback (no per-pixel dst read), the
  wgpu host's own f32 composition (the host-composition class), the
  dusk sky / vignette composition over textured pixels (the knobs ride
  the blend arms here; the post-pass composition classes stay the flat
  fixture's coverage). Zero engine bytes changed: the .zig/.rs are
  untouched, the native runner's output IS the contract this tier
  replicates.


## Scene tree: the `parent:` clause (v92 6.3/6.4)

A spawn block can name a parent:

```lila
let dad = spawn Node { x: 64.0, y: 32.0 };
let kid = spawn Node { x: 8.0, y: 0.0, parent: dad };
```

CURRENT RULE: the parent must be a handle of the **same declared entity
type** as the child. The reason: a handle is `(gen << 20) | slot` and carries
NO type. The runtime writes `ParentIdx.pack(type, slot)` into `parent_ids`,
and it can only get `type` from the child. A same-schema type with a different
name is rejected for now.

A spawn with no `parent:` writes `ParentIdx.ROOT` (0). A parent handle that
is not live at spawn time keeps the child as a root and prints a `DIAG:` line.
