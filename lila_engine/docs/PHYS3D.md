# The 3D collision world (A1 + A2)

`runtime/src/phys3d.zig` is a self-contained 3D collision world. A1 built the
world and its queries; A2 exposes it to `.lila` carts through nine opcodes and
the `phys_*` language builtins. Every byte of world state lives in Zig module
statics **outside `c.mem`**, so no state hash, snapshot or golden changes.
The engine frame still does not integrate physics; only cart opcodes drive
the world.

## The world

- Fixed capacity: **4096 colliders** (`phys3d.MAX_COLLIDERS`). The runner's
  `--phys-cap N` can shrink the active capacity to `1..=4096` for a test;
  it can never grow past 4096.
- Three collider kinds (`phys3d.Kind`):
  - **oriented box** — centre (3 x f32), half extents (3 x f32), a rotor32
    for the rotation (`rotor.Rotor`, `(w, x, y, z)`), its inverse rotor, and
    the 3x3 rotation matrix plus transpose cached when the box is added;
  - **sphere** — centre, radius;
  - **capsule** — two end points `a` and `b`, radius.
- Every collider stores its world-space AABB beside it. The box AABB is the
  support extent `|R| * half` around the centre; the capsule AABB is the
  two end points expanded by the radius.
- **Reset and add are the only writers**: `reset()`, `addBox(...)`,
  `addSphere(...)`, `addCapsule(...)`. Reads go through `count()`,
  `countKind()`, `get(id)` (a copy) and the queries.
- IDs are assigned in add order (0, 1, 2, ...). `reset()` returns the world
  to empty.

### Exact cart-visible semantics

- **Empty at cart start.** `engine.init()` resets the world before the cart's
  `init` functions run; a schema-changing hot-swap full re-init does the
  same. The reset opcode, `phys_reset();`, clears all colliders, the overlap
  list, the last ray hit, `last_status`, and the overflow/bad counters.
- **IDs.** Add ops issue ids in add order from 0 after a reset. The id is the
  collider's permanent identity until the next reset.
- **Overlap list.** `phys_overlap(cx, cy, cz, r)` returns the number of hits
  and stores the hit list sorted by ascending collider id. `phys_hit` index
  `0` is the lowest id in that sorted list.
- **Ray distance and miss.** `phys_ray(ox, oy, oz, dx, dy, dz, maxd)`
  normalizes the direction and returns the world distance `t` of the nearest
  hit with `0 <= t <= maxd`. A miss returns exactly **`-1.0f`**
  (`0xBF800000`, Q24.8 `-256`) — a value no real hit can take because every
  real `t` is `>= 0`.
- **Ray starting inside a solid.** Returns distance `0.0f`, hit point =
  origin, and a unit normal opposite the ray direction (`-unit(dir)`), the
  A1 convention. For a surface hit, the normal is the unit outward normal of
  the hit surface.
- **Capacity refusal.** An add past the active capacity (4096 by default) is
  refused: it is **not** added, the id/count does not change, status becomes
  `1` (`full`), and the overflow counter increments. There is no silent drop.
- **Bad arguments.** Non-finite values, a box half extent `<= 0`, a sphere or
  capsule radius `<= 0`, an overlap radius `< 0`, a zero/non-finite ray
  direction, a negative/non-finite max distance, an invalid rotor array, or a
  bad output array are refused: status becomes `2` (`bad`), nothing is added
  or changed, a bad query returns `0` / `-1.0f`, and the last ray hit is
  cleared.
- **Status.** `phys_status()` reads the last operation status: `0` = ok,
  `1` = full (capacity refusal), `2` = bad argument. The read does not clear
  the latch. A successful add or query (including a ray miss) sets status to
  `0`; read it immediately after the call you are checking.
- **Read layouts (seven f32 cells).** All reads write raw f32 cells to a
  global array starting at the supplied offset, with array wrap:
  - `phys_hit(out, off, index)` → `[id, minx, miny, minz, maxx, maxy, maxz]`
    (the collider's stored world AABB). An out-of-range index writes
    `id = -1.0` and zeros, and sets status `bad`.
  - `phys_ray_hit(out, off)` → `[id, px, py, pz, nx, ny, nz]`. After a miss,
    a bad ray, or reset, it writes `id = -1.0` and zeros (status stays `ok`
    for a plain miss).

## Broadphase

A uniform **4-unit XZ grid** with **128 x 128 cells over [-256, 256)** — the
same idea and cell size as the render blob grid. The grid is rebuilt lazily
on the first query after a reset or an add (`grid_dirty`).

A collider whose AABB crosses the grid edge or spans more than **4 x 4
cells** goes into the always-tested `large_ids` list instead of cell lists.
A query walks the grid cells its own AABB covers plus `large_ids`, marks the
candidate ids in a 64-word bitset, and iterates the set bits **in ascending
id order**. The broadphase is a conservative superset: the exact test runs
on every candidate, so the acceleration never loses or invents a hit. The
query AABB is expanded by `1e-3` so a boundary touch is not lost to f32
rounding.

`overlapSphere`, the ray queries and the future capsule queries all gather
their candidates through this one `gatherAabb` path.

## Exact queries (f32, no allocation, no hashed memory)

All arithmetic runs in f32 under `@setFloatMode(.strict)` (Zig's default
IEEE mode; no fast math, no `@mulAdd`). Results are deterministic: candidates
are visited in ascending id order, hits are returned in ascending id order,
and an equal-`t` ray tie keeps the **lowest id**.

### `overlapSphere(center, radius, out)`

Returns every collider that touches the closed sphere, sorted by collider
id. `out` must hold `MAX_COLLIDERS` entries; if it is too small the call
returns `error.OutTooSmall` instead of dropping a hit.

- sphere: squared centre distance `<= (radius + r)^2`;
- capsule: squared distance from the query centre to the segment `a-b`
  `<= (radius + r)^2`;
- box: the query centre is moved into the box frame, clamped to the half
  extents, and the squared distance to that closest point must be
  `<= radius^2`.

### `rayCast(origin, dir, maxDist)`

Returns the nearest hit as `RayHit{ t, id, point, normal }` or `null`. `t` is
the multiplier of `dir` (pass a unit `dir` to make `t` a world distance);
`maxDist` bounds `t`. A hit with `t > maxDist` is a miss. A zero direction
returns `null`.

- **Oriented box**: exact slab test in the box's own frame (`local =
  R^T (world - center)`). A ray exactly parallel to a slab (`d == 0`) is
  inside that slab or misses; it never divides by zero. The entry axis picks
  the face normal (`R * (±e_axis)`), with the lower axis index winning an
  edge tie.
- **Sphere and capsule**: closed-form quadratic with the stable Kahan
  pairing proved by the R10 probe:

  ```
  q = -(h + copysign(sqrt(disc), h))
  roots: q/A and C/q
  ```

  For a capsule, the cylinder side is solved in the plane perpendicular to
  the segment and clipped to the axial slab `[0, 1]`, and the two end caps
  use the same stable quadratic. The first valid entry among the pieces is
  the hit (side before caps on a seam tie), and the normal follows the
  winning piece.
- **Origin inside a box, sphere or capsule**: `t = 0`, `point = origin`, and
  the normal points toward the ray (`-unit(dir)`).
- **Tangent hit**: discriminant 0 is a hit (`disc < 0` is the miss test).
- **Parallel slab, misses, `maxDist`**: handled as explicit cases; see the
  named tests in `runtime/src/test_phys3d.zig`.

`capsuleCast` is **not** in this slice. No placeholder is provided.

## Cart opcodes (A2)

All nine opcodes are defined in `spec/render_spec.toml` and regenerated into
the compiler and runtime; no generated file is hand-edited. They use the
**stack-argument form**, not a packed argument array: the VM is a value-stack
machine, the widest existing ops already push 6–8 cells (`SWEPT`, `ROTOR_PT`,
`M4_LOOK`), and the widest opcode here pushes 8 cells — far below the
512-cell stack limit. A packed array would add a second binary layout for the
same data with no safety gain.

| Opcode | Code | Language surface | Stack (pop → push) | Arguments / result |
|---|---|---|---|---|
| `PHYS_RESET` | `0xEA` | `phys_reset();` | 0 → 0 | clear world, ids, status, last hit |
| `PHYS_ADD_BOX` | `0xEB` | `phys_add_box(cx, cy, cz, hx, hy, hz, q, qoff);` | 8 → 0 | centre 3 f32, half extents 3 f32, rotor array + int offset |
| `PHYS_ADD_SPHERE` | `0xEC` | `phys_add_sphere(cx, cy, cz, r);` | 4 → 0 | centre 3 f32, radius f32 |
| `PHYS_ADD_CAPSULE` | `0xED` | `phys_add_capsule(ax, ay, az, bx, by, bz, r);` | 7 → 0 | end a 3 f32, end b 3 f32, radius f32 |
| `PHYS_OVERLAP` | `0xEE` | `phys_overlap(cx, cy, cz, r)` | 4 → 1 | returns int hit count; fills sorted hit list |
| `PHYS_HIT` | `0x9B` | `phys_hit(out, off, index);` | 3 → 0 | reads hit `index` → 7 f32 cells (`id + AABB`) |
| `PHYS_RAY` | `0xEF` | `phys_ray(ox, oy, oz, dx, dy, dz, maxd)` | 7 → 1 | returns f32 distance or `-1.0f` |
| `PHYS_RAY_HIT` | `0x9C` | `phys_ray_hit(out, off);` | 2 → 0 | writes last ray hit → 7 f32 cells (`id + point + normal`) |
| `PHYS_STATUS` | `0x9D` | `phys_status()` | 0 → 1 | returns int: `0` ok, `1` full, `2` bad |

### Value conventions

- **Scalars are strict f32.** Every geometry scalar argument must be
  `VT::F32`: use an `f`-suffixed literal (`1.0f`) or `f32(x)`. The VM passes
  raw IEEE binary32 bit patterns on the stack; the bridge leaf bitcasts them
  back to f32.
- **Rotors.** The rotation argument is a **rotor32 in the same encoding the
  ROTOR opcodes already use**: four consecutive **Q24.8 cells in a global
  array**, in `quat_aa` order **(x, y, z, w)**, addressed by `(array, int
  offset)`. A cart produces one with the existing `quat_aa` builtin:
  `arr fixed[8] rots; quat_aa(rots, 0, 0.0, 0.0, 0.0, ang(0));` (identity)
  and `quat_aa(rots, 4, 0.0, 1.0, 0.0, ang(512));` (45° about +Y; `ang` is
  1/4096 turn, axis args are Q24.8 vectors). `rotor_mul` can compose rotors
  into another four-cell slot. The bridge reads the four cells, divides by
  256 to f32, reorders `(x,y,z,w)` to `rotor.Rotor` `(w,x,y,z)`, and
  `addBox` normalizes it (all-zero cells become the identity).
- **Output arrays.** `phys_hit` and `phys_ray_hit` write raw f32 cells into a
  global array at the supplied offset with array wrap. Declare the output
  `arr f32[16]` for normal use (or a `fixed` array when the gate wants to
  capture the raw bits).

### Worked cart example

```lila
global {
  arr fixed[8] rots
  arr f32[16] rayhit
  arr f32[16] hit
}

fn init() {
  quat_aa(rots, 0, 0.0, 0.0, 0.0, ang(0));       // identity rotor (x,y,z,w)
  quat_aa(rots, 4, 0.0, 1.0, 0.0, ang(512));     // 45 degrees about +Y
  phys_reset();                                   // empty world
  phys_add_box(0.0f, 1.0f, 3.0f, 1.0f, 1.0f, 0.25f, rots, 4);  // wall, id 0
  phys_add_sphere(1.5f, 1.0f, 2.0f, 0.75f);                    // sphere, id 1
  if (phys_status() != 0) { /* refused: capacity full or bad arg */ }

  let n = phys_overlap(-0.5f, 1.0f, 2.0f, 2.0f);
  if (n > 0) {
    phys_hit(hit, 0, 0);                          // id, min xyz, max xyz
  }

  let d = phys_ray(0.0f, 1.0f, 0.0f, 0.0f, 0.0f, 1.0f, 20.0f);
  if (d >= 0.0f) {
    phys_ray_hit(rayhit, 0);                      // id, point, normal
  } else {
    // d == -1.0f exactly: a miss, not a real distance
  }
}
```

## Loud overflow

The world has a hard cap of 4096 colliders (or a smaller `--phys-cap` for a
test). The call that would add beyond the cap is refused loudly:

- it returns `error.WorldFull` (the cart sees `phys_status()`); `1` = full;
- it sets `last_status = .full` and increments `overflow_events`;
- the collider is **not** added and the id/count does not change.

Bad arguments latch `.bad` (status `2`) and increment `bad_events`; nothing
is added or changed. There is no silent drop. The `overlapSphere` output
buffer has the same loud rule through `error.OutTooSmall`. `reset()` clears
the status and both counters.

## Files and gate

| Item | Where |
|---|---|
| Module | `runtime/src/phys3d.zig` |
| Tests | `runtime/src/test_phys3d.zig` (12 A1 tests) |
| Probe entry | `runtime/src/probe_phys3d.zig` |
| Sabotage probe | `runtime/src/probe_phys3d_bad.zig` |
| Runner probe | `runtime/runner --phys-probe` |
| Demo cart | `demo/phys3d.lila` |
| Gate | `scripts/test_phys3d.sh` + `scripts/check_phys3d_sram.py` |

The Zig suite checks every query against a separately written plain f64
reference over 20 seeded random worlds — **2,500 cases** (1,000 overlap
spheres + 1,500 rays) across boxes (including rotated boxes), spheres and
capsules. It also covers the named hard cases, determinism (identical id
order and identical f32 bits), stored AABBs, and the 4096+1 overflow.

The A1 probe builds one fixed 6-collider world and prints its counts, the
overlap ids, one ray per kind, the miss/short-maxDist lines and a FNV-1a
checksum line (`PHYS checksum=0xC728233DBA8D54FC`). The sabotage probe runs
first: three wrong queries (AABB-only rotated-box ray, highest-id tie-break,
ignoring `maxDist`) must each change the result and be caught.

The A2 cart leg builds `demo/phys3d.lila` with the static AOT C backend and
runs the same binary as interpreter (no `--aot`) and AOT (`--aot`). The demo
builds a ground box (id 0), a 45°-rotated wall box (id 1), a sphere (id 2)
and a capsule (id 3); each update does one sphere overlap and one forward
ray, then draws a `drawq` marker at the hit point with colour from the hit
id. On the pinned run the gate asserts:

- ray hit id **1** (wall), distance bits **`0x40297EC5` = 2.648362398147583**
  (Q24.8 **678** = 2.6484375), normal
  `(-0.7032331824302673, -0.0, -0.7109591960906982)`;
- overlap count **4** with sorted ids **0, 1, 2, 3**; hit 0 is the ground
  AABB `(-4, -1, -4)..(4, 0, 4)`;
- ray miss sentinel **`-1.0f`** (`-256` Q24.8) and hit-id sentinel
  `-1.0f` (`0xBF800000`);
- on `--phys-cap 3` the 4th add is refused: status **1**, overlap count
  **3**;
- interpreter and AOT SRAM dumps (256 B), drawq dumps (49 B), and runner logs
  after the host AOT-install line are **byte-identical**;
- teeth: `--corrupt-phys-normal` and `--corrupt-phys-order` each print
  `SABOTAGE ... landed` before the gate's SRAM checker rejects the result.

## Not done in this slice

- No `capsuleCast`.
- No swept movement, bodies, or frame-integrated physics (slice A3).
- No renderer, 2D solids layer or `moveAndSlide` changes.
