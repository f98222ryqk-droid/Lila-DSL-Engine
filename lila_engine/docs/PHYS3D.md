# The 3D collision world (A1 + A2 + A3)

`runtime/src/phys3d.zig` is a self-contained 3D collision world. A1 built the
world and its queries; A2 exposed it to `.lila` carts through nine opcodes and
the `phys_*` language builtins; A3 adds a separate dynamic-body list that the
cart moves with `phys_step`. Every byte of world state (colliders, bodies,
gravity, latches) lives in Zig module statics **outside `c.mem`**, so no state
hash, snapshot or golden changes. The engine frame still does not integrate
physics; only cart opcodes drive the world.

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

## Dynamic bodies (A3)

### Body list and fields

A3 keeps a **separate** `bodies` array of **512** entries (`phys3d.MAX_BODIES`)
beside the 4096 static colliders. It is outside `c.mem`. The runner's
`--phys-body-cap N` can shrink the active body capacity to `1..=512` for a
test; it can never grow past 512. A refused add returns id **`-1`**, is not
added, latches status `1` (`full`) and increments `overflow_events`; this is
the `error.WorldFull` rule for the body list. The same shared
`phys_status()` latch reports both collider and body refusals (`0` ok,
`1` full, `2` bad argument).

Each body has:

- **shape** — sphere, oriented box (rotor in the same `(x,y,z,w)` Q24.8
  array form as static boxes), capsule, or **AABB** (an axis-aligned box
  stored with the identity rotor; at contact time both box and AABB use the
  box shape path);
- **inverse mass** `inv_mass = 1.0 / mass` (`mass > 0`); **linear
  velocity** `vel` (zero on add); **restitution** `0..=1`; **friction**
  `>= 0`; and the **grounded** flag (false on add, recomputed each step).

Bad arguments — non-finite values, zero/negative radius or box half extent,
`mass <= 0`, restitution outside `0..=1`, negative friction, an invalid rotor
or output array — latch status `2` (`bad`), return `-1`, and add or change
nothing. `phys_reset()` clears the bodies, sets gravity to `(0,0,0)`, clears
all grounded/sabotage flags and both counters, and preserves the capacities
and the runner's corruption switches. `engine.init()` and a schema-changing
hot-swap call the same reset.

### Fixed-step integration and dt substep clamp

`phys_step(dt)` is one fixed step driven by the cart:

1. For every body in ascending id order, add gravity for the step:
   `vel += gravity * dt`; clear `grounded` and the step's ground-hit flag.
2. Compute the fastest body speed `max_speed = max_i |vel_i|` and the
   smallest body shape extent `min_r` (sphere/capsule radius; minimum box or
   AABB half extent). Let `bound = 0.5 * min_r` (`SAFETY_FRAC = 0.5`).
   Choose `n_sub = max(1, ceil((max_speed * dt) / bound))`, capped at
   1,000,000, and `sub_dt = dt / n_sub`. Thus the fastest body moves **less
   than half the smallest body shape extent per substep**. This is the
   chosen anti-tunneling rule: a deterministic substep clamp, not a
   conservative-advancement sweep. It was chosen because it reuses the same
   discrete contact detector for every shape pair, has one obvious ordering,
   and stays exact and stable at normal gameplay speeds. Conservative
   advancement would need a shape-specific time-of-impact solver for every
   pair and still needs the same contact response; the clamp is simpler to
   keep bit-exact across interpreter, AOT C, LLVM and wasm. The 1,000,000
   cap is a loud practical bound, not a claim of continuous collision
   detection at extreme speeds.
3. Repeat `n_sub` times: translate **every** body in ascending id order by
   `vel * sub_dt`, then resolve contacts in the deterministic order below.
4. After all substeps, set `grounded` per body from its ground-hit flag and
   post-step vertical velocity (see below). Return the total number of
   contacts resolved (`depth > 0`) across all substeps; `dt == 0` or no
   bodies returns 0 with status ok, and negative/non-finite `dt` latches bad
   and returns 0.

### Contact ordering

Inside each substep, contacts are visited in **`(body id, other id)` ascending
order**:

- For body `i = 0,1,...` in ascending id order: first static colliders whose
  broadphase candidate bitset is set, iterated in ascending collider id
  (`0..4095`); then other bodies `j = i+1..` in ascending `j`. A body pair is
  therefore resolved once, under its lower body id, with the higher body's
  conceptual other id `MAX_COLLIDERS + j = 4096 + j`. Because every static id
  is `< 4096 + j`, static contacts of body `i` precede that body's body-body
  contacts. A contact with `depth <= 0` is ignored and not counted.

### Contact geometry and normals

All geometry runs in strict f32 under `@setFloatMode(.strict)`. Pair tests
are: sphere-sphere, sphere-box (closest point in the box frame), sphere-
capsule (closest point on the capsule segment), capsule-capsule (closest
segment points), box-box (15-axis SAT, smallest overlap axis), and box-
capsule (a deterministic fixed **32-step ternary search** of the convex
squared distance from the capsule segment to the box, then the closest-point
normal). The contact normal always points **from B toward A**, so body A is
pushed along `+normal`; for a body against a static collider, B is the static
collider (a floor gives `+Y` on the body). Rotors orient the shape only; A3
has no angular velocity or torque impulse.

### Restitution and friction (no accumulated impulse solver)

For each positive-depth contact, position is corrected first, then velocity.
With `invsum = invA + invB` (static B has `invB = 0`, `invsum = invA`):

- **Position correction:**
  `A.center += n * depth * invA / invsum` and (for two bodies)
  `B.center -= n * depth * invB / invsum`. For a body-static contact the body
  moves by `n * depth`. A capsule also translates both endpoints.
- **Relative normal velocity:** `v_rel = vA - vB`, `vn = dot(v_rel, n)`.
  Only a closing contact (`vn < 0`) gets an impulse. Effective restitution
  `e` is the body's own restitution for body-static, or `max(eA, eB)` for
  body-body. If `-vn <= REST_EPS` (`0.25`) the impact is a resting contact and
  `e` is treated as `0` (so settled bodies do not jitter). Otherwise
  `e` is applied as given.
- **Normal impulse:** `jn = -(1 + e) * vn / invsum`;
  `vA += n * jn * invA`, and for body-body `vB -= n * jn * invB`.
- **Tangential friction:** after the normal impulse, recompute `v_rel` and
  remove its normal part: `vt = v_rel - n * dot(v_rel, n)`. If
  `|vt|^2 > 1e-12`, with tangent direction `t = vt / |vt|`, the tangent
  impulse magnitude is `jt = min(|vt| / invsum, mu * jn)` and
  `vA -= t * jt * invA`, `vB += t * jt * invB`. Effective friction `mu` is
  the body's own friction for body-static, or `sqrt(frictionA * frictionB)`
  for body-body.

There is **no accumulated impulse solver, no contact cache, no warm
starting, and no rotational dynamics** in A3; that is slice A4. The order
above is applied per contact as visited and is part of the deterministic
byte contract.

### Grounded rule

A body is marked `grounded = true` after the step when it had at least one
supporting contact during the step with normal `n.y >= 1.0 - 1e-3`
(`GROUND_NY_EPS`) **and** its final vertical velocity satisfies
`|vel.y| <= 1e-3` (`GROUND_VEL_EPS`). For a body-body pair, body A gets the
hit when `n.y >= 1 - eps`, and body B gets the symmetric hit when
`n.y <= -(1 - eps)`. `phys_body_grounded(id)` returns `1` or `0`; an invalid
id returns `0` and latches bad.

### A3 opcode rows and cart surface

The wire opcode space below the fused range `0xF0..0xFF` is full, so A3 adds
**three** opcode bytes with an 8-bit selector operand rather than ten bytes.
They are defined in `spec/render_spec.toml` and regenerated by
`cargo build --release`; no generated file is hand-edited. All tiers call the
same ten `lila_phys_*` bridge leaves (shape adds, gravity, set/get velocity,
set/get position, grounded, step).

| Opcode | Code | Form | Stack (pop → push) | Language surface | Meaning |
|---|---|---|---|---|---|
| `PHYS_GRAVITY` | `0x9E` | none, none, none | 3 → 0 | `phys_gravity(x, y, z);` | set gravity vector in units/s² (3 raw f32 cells) |
| `PHYS_ADD_BODY` | `0x9F` | **u8**, none, none | 11/7/10/9 → 1 | `phys_add_body(...)` arity overload | add a body; `a` shape selector: `0` box (`cx,cy,cz,hx,hy,hz,q,qoff,mass,rest,fric`), `1` sphere (`cx,cy,cz,r,mass,rest,fric`), `2` capsule (`ax,ay,az,bx,by,bz,r,mass,rest,fric`), `3` AABB (`cx,cy,cz,hx,hy,hz,mass,rest,fric`); returns int id or `-1` |
| `PHYS_BODY` | `0x75` | **u8**, none, none | 4/3/3/1/1 → 0/0/0/1/1 | statements or builtins below | `a` sub-op selector: `0` set velocity (`phys_set_body_vel(id,vx,vy,vz);`, 4→0), `1` get position (`phys_get_body_pos(id,out,off);`, 3→0), `2` get velocity (`phys_get_body_vel(id,out,off);`, 3→0), `3` grounded (`phys_body_grounded(id)`, 1→1), `4` step (`phys_step(dt)`, 1→1) |

`phys_add_body` returns the int body id (0 after reset, in add order) or
`-1` on refusal. `phys_set_body_vel` overwrites the velocity (invalid id or
non-finite vector latches bad; nothing changes). `phys_get_body_pos` /
`phys_get_body_vel` write **three raw f32 cells** `(x,y,z)` into a global
array at `off` with array wrap; an invalid id writes `-1.0f` in all three
cells and latches bad. `phys_step(dt)` takes a raw f32 dt and returns the
contact count. `phys_body_grounded(id)` returns `0` or `1`.

### Worked dynamic-body cart example

```lila
global {
  arr fixed[16] rots
  arr f32[16] pos
}

fn init() {
  quat_aa(rots, 0, 0.0, 0.0, 0.0, ang(0));   // identity rotor (x,y,z,w)
  phys_reset();
  phys_gravity(0.0f, -9.8f, 0.0f);
  phys_add_box(0.0f, -0.5f, 0.0f, 5.0f, 0.5f, 5.0f, rots, 0); // ground id 0
  let ball = phys_add_body(0.0f, 2.0f, 0.0f, 0.5f, 1.0f, 0.8f, 0.2f);
  phys_set_body_vel(ball, 3.0f, 0.0f, 0.0f);
}

fn update() {
  let contacts = phys_step(0.016666668f);  // one fixed 1/60 s step
  phys_get_body_pos(ball, pos, 0);        // 3 raw f32 cells at pos[0..2]
  let landed = phys_body_grounded(ball);  // 1 when supported and vy ~ 0
}
```

`demo/phys3d_bodies.lila` is the full pinned example (300 steps): it drops a
sphere (r=0.5) and a box (half y=0.25) onto a ground box, launches a ball at
an `+X` wall with restitution 0.8, slides an AABB with friction 0.5 to rest,
and drops a ball with restitution 0.6 to capture its first-bounce apex. It
also probes bad arguments (zero radius).

### A3 gate and pinned numbers (updated for the A4a manifold solver)

The A4a solver below replaces A3's single-point impulse path; the old A3 demo
and gate still run unchanged, with the exact resting/contact pins updated to
the new split-impulse / 0.005-slop results above.

`scripts/test_phys3d_bodies.sh` builds the static AOT C and LLVM binaries and
runs the interpreter, AOT C and LLVM tiers. On the pinned 300-step run:

- sphere rest: `x = -2.0` (`0xC0000000`), `y = 0.4950000047683716`
  (`0x3EFD70A4`), grounded = `1`;
- box rest: `x = -0.5` (`0xBF000000`), `y = 0.24500016868114471`
  (`0x3E7AE153`), grounded = `1`;
- friction slider rest: `x = -1.7577507495880127` (`0xBFE0FDFA`),
  `y = 0.24500003457069397` (`0x3E7AE14A`), grounded = `1`;
- wall bounce: first post-impact velocity x = **`-4.0`** (`0xC0800000`),
  that step's contact point count = **`5`**;
- dropped-ball first-bounce apex: `y = 1.2477781772613525` (`0x3F9FB732`),
  final grounded = `1`;
- final-step contact point count = **`40`**; init status = `0`; fourth body id = `4`;
  zero-radius bad probe status = `2`;
- interpreter vs AOT C SRAM (256 B), drawq (49 B) and logs (after the AOT
  install line) are byte-identical; LLVM SRAM/drawq are byte-identical to the
  interpreter and all three tiers run 3/3 fns native;
- `--phys-body-cap 3` refuses the fourth body with status `1` and id `-1` on
  interpreter and AOT C (same SRAM bytes);
- teeth: `--corrupt-phys-restitution` and `--corrupt-phys-sweep` each print
  `SABOTAGE phys-restitution landed` / `SABOTAGE phys-sweep landed` **before**
  the SRAM checker rejects the corrupted result.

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
| Tests | `runtime/src/test_phys3d.zig` (12 A1 tests); `runtime/src/test_phys3d_capsules.zig` (5 A4b capsule cases) |
| Probe entry | `runtime/src/probe_phys3d.zig` |
| Sabotage probe | `runtime/src/probe_phys3d_bad.zig` |
| Runner probe | `runtime/runner --phys-probe` |
| Demo cart (A2) | `demo/phys3d.lila` |
| Gate (A1/A2) | `scripts/test_phys3d.sh` + `scripts/check_phys3d_sram.py` |
| Dynamic-body demo (A3) | `demo/phys3d_bodies.lila` |
| Dynamic-body gate / checker | `scripts/test_phys3d_bodies.sh` + `scripts/check_phys3d_bodies_sram.py` |
| Car demo (A5) | `demo/phys3d_car.lila` |
| Car gate / checker | `scripts/test_phys3d_car.sh` + `scripts/check_phys3d_car_sram.py` |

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

## Not done in A1–A3 (landed in A4a below / left for A4b)

- No `capsuleCast`.
- A1/A2/A3 history predates the A4a manifold solver; the current solver is in
  the A4a section below.
- A4b added capsule–capsule multi-point manifolds (section below); the car demo is delivered in A5 below.
- No automatic frame integration: the engine frame does not call physics;
  the cart must call `phys_step(dt)`.
- No renderer, 2D solids layer or `moveAndSlide` changes.
- The substep clamp is a deterministic anti-tunneling guard at normal
  speeds, not a continuous collision detector; very high speeds hit the
  1,000,000-substep cap.



## A4a — contact manifolds, sequential impulse solver and rotation

A4a lives entirely under the existing `PHYS_BODY` (`0x75`) selector and the
existing `PHYS_GRAVITY` / `PHYS_ADD_BODY` opcodes. **No new top-level opcode
was added**, so existing cart bytes and the spec registry are unchanged.

### Pair rules and contact output (A4a)

Contacts are built in deterministic order: bodies ascending by id; for body
`i`, body–body partners `j = i+1..n-1` ascending, then static colliders
ascending by collider id. Encoded ids are the body id for A and either the
higher body id or `STATIC_ID_BASE + collider_id` (`512 + sid`) for B, so
`a.id < b.id` always and body–body pairs sort before body–static for the same
body. Each contact stores a unit normal **from A to B**, positive penetration
depth, world contact point, and a shape feature id. Manifold points are kept
in fixed construction order (cap 4); no hash-map iteration reaches any result.

| Pair | Rule | Points |
|---|---|---|
| sphere–sphere | centre difference normal; midpoint of overlap | 1 |
| sphere–box | closest point in the box frame (clamped local); inside sphere uses nearest face; one point on box surface | 1 |
| sphere–capsule | closest point on capsule segment to sphere centre | 1 |
| box–box | 15-axis SAT: 3 face axes of A, 3 face axes of B, and 9 edge cross axes; reference face is the minimum-overlap face axis (tie tolerance `1e-4` keeps the earlier A-face-first choice so nearly aligned boxes keep a stable feature). Incident face is the face axis most anti-parallel to the reference normal. The incident quad is clipped against the four reference side planes (Sutherland–Hodgman); depth = `dot(ref_face_center - p, ref_normal)`; >4 points keep the deepest 4. Cross-axis hits produce one support midpoint. | up to 4 |
| box–capsule | deterministic fixed **32-step ternary search** of segment-to-box squared distance, plus both capsule-end projections and segment/box-plane crossings (edge contacts); candidates must agree with the main box normal (`dot >= 0.95`); up to 4 deepest | up to 4 |
| capsule–capsule | closest segment pair normal plus endpoint projections onto the other axis (`dot >= 0.95`), duplicates merged, up to 4 deepest | up to 4 |

### Solver order, iterations and constants

Each `phys_step(dt)` applies gravity once, computes the substep clamp (same
`0.5 * smallest extent` anti-tunneling rule as A3), then for each substep:
translate/rotate by velocity, build manifolds, prepare tangents/inverse
masses/rest targets, warm-start, run **10 velocity iterations** (default),
save the impulse cache, run **3 split-impulse position iterations**, integrate
pseudo velocities into position/orientation, and finally update `grounded`.
Fixed counts only, no time-based early exit.

Contact constants: `SOLVER_ITERS_DEFAULT = 10` (valid 1..64),
`SOLVER_SLOP_DEFAULT = 0.005`, `REST_EPS_DEFAULT = 0.25`, `POS_ITERS = 3`,
`POS_BETA = 1.0`. Body–static uses the body's `e`/`mu`; body–body uses
`e = max(eA,eB)` and `mu = sqrt(muA*muB)`.

Per contact point, each velocity iteration solves in fixed order:
normal (accumulated non-negative impulse, target `-e*vn0` when initial closing
`vn0 > restitution_threshold`, else 0), then tangent `t1`, then tangent `t2`
(accumulated scalar impulses clamped to `|jt| <= mu * jn`). Tangent basis is a
fixed world-axis cross product chosen from the least-aligned component of the
normal. Restitution uses the pre-warm-start closing velocity and the threshold
stored by `set_solver`.

### Rotational dynamics and inertia

Each body stores `rotor` as `[w,x,y,z]`, angular velocity, body-space
inverse inertia diagonal, and world inverse inertia `R * diag(invI) * R^T`
(row-major `m3`/`mt3`). A contact impulse `J` on B at arm `rB` changes linear
velocity by `J * inv_mass` and angular velocity by `invI_world * (rB × J)`
(and the opposite on A). `apply_impulse(id, ix,iy,iz, px,py,pz)` uses
`r = p - centre`; `apply_torque_impulse` adds `invI_world * T` directly.
Orientation integrates a world angular velocity `w` by exact axis-angle
`q_delta = fromAxisAngle(w/|w|, |w|*dt)` composed on the left, then
renormalizes; capsule endpoints follow the rotated local +Y axis.

Inertia formulas (half extents `h`, radius `r`, capsule half-length `h`):

- solid sphere: `I = 2/5 * m * r^2` (all axes);
- box (and AABB): `Ix = m/3*(hy^2 + hz^2)`, `Iy = m/3*(hx^2 + hz^2)`,
  `Iz = m/3*(hx^2 + hy^2)`;
- capsule (local Y axis, cylinder + two half-spheres combined): cylinder
  volume `Vc = pi*r^2*(2h)`, sphere volume `Vs = 4/3*pi*r^3`,
  `mc = m*Vc/(Vc+Vs)`, `ms = m*Vs/(Vc+Vs)`;
  `Iy = 1/2*mc*r^2 + 2/5*ms*r^2`, and
  `Ix = Iz = mc*(r^2/4 + h^2/3) + 2/5*ms*r^2 + ms*h^2`.

### Warm-start cache and positional correction

Accumulated impulses are stored in a linear cache keyed by
`(a_id, b_id, feature)`, never by hash-map index; lookup is a deterministic
linear scan. The key is the same encoded pair ids plus the manifold point's
shape feature (box–box: reference face feature × 4 + point slot; other pairs:
0). On the next step cached normal/tangent impulses are applied before the 10
iterations; the solver then continues from those accumulated values.
`phys_reset()` clears both previous/next cache counts, manifolds, solver
knobs to defaults and sabotage landed flags. `--corrupt-phys-warmstart` drops
cached impulses instead of applying them and sets its landed flag;
`--corrupt-phys-manifold` truncates multi-point manifolds to one point, sets
its landed flag, and is used as a gate sabotage tooth.

**Positional correction choice: split impulse**, not Baumgarte, with slop
`0.005`: separate pseudo linear/angular velocities are solved for 3 iterations
with bias `POS_BETA * max(depth - slop, 0) / sub_dt` (`POS_BETA = 1.0`),
then integrated into position/orientation; the real velocity is untouched.
No friction is solved in the position pass.

### `set_solver` and new `PHYS_BODY` selector rows

`set_solver(iterations, slop, restitution_threshold);` writes the live solver
knobs. Valid ranges are iterations `1..64`, slop `0..0.5` (f32),
restitution threshold `0..1` (f32); any bad field clamps that field to its
default (`10`, `0.005`, `0.25`), latches status `bad` (`phys_status() == 2`)
and the call returns status bad; a valid call sets status ok (`0`). Invalid
id/vector calls on the other selectors latch `bad` and change nothing.
`get_rot` returns four raw f32 cells in `(x, y, z, w)` order (matching the
`quat_aa` / `phys_add_body` box rotor cells); missing ids write `-1.0f` in
all cells.

| Opcode | Code | Selector | Stack (pop → push) | Language surface | Meaning |
|---|---|---|---|---|---|
| `PHYS_BODY` | `0x75` | `5` | 4 → 0 | `set_ang_vel(id,wx,wy,wz);` / `phys_set_body_ang_vel` | overwrite angular velocity (3 raw f32) |
| `PHYS_BODY` | `0x75` | `6` | 3 → 0 | `get_ang_vel(id,out,off);` / `phys_get_body_ang_vel` | write 3 raw f32 angular-velocity cells |
| `PHYS_BODY` | `0x75` | `7` | 3 → 0 | `get_rot(id,out,off);` / `phys_get_rot` | write 4 raw f32 rotor cells `(x,y,z,w)` |
| `PHYS_BODY` | `0x75` | `8` | 7 → 0 | `apply_impulse(id,ix,iy,iz,px,py,pz);` | apply world impulse at world point |
| `PHYS_BODY` | `0x75` | `9` | 4 → 0 | `apply_torque_impulse(id,tx,ty,tz);` | apply world torque impulse |
| `PHYS_BODY` | `0x75` | `10` | 3 → 0 | `set_solver(iters,slop,threshold);` / `phys_set_solver` | set solver knobs; bad clamps defaults + status bad |

Existing selectors `0..4` keep their exact stack layouts; `phys_step(dt)` keeps
its signature and now returns the total positive-depth contact point count
resolved across the step (sum over substeps).

### Worked A4a cart call

```lila
global {
  arr f32[16] rot
  arr f32[16] vel
  arr f32[16] ang
  arr fixed[16] rots
}

fn init() {
  quat_aa(rots, 0, 0.0, 0.0, 1.0, ang(256));   // 22.5 deg around Z
  phys_reset();
  phys_gravity(0.0f, -9.8f, 0.0f);
  set_solver(0, 0.005f, 0.25f);                // bad -> status 2, clamps defaults
  set_solver(10, 0.005f, 0.25f);               // status 0
  phys_add_box(0.0f, -0.5f, 0.0f, 5.0f, 0.5f, 5.0f, rots, 0);
  let b = phys_add_body(0.0f, 2.0f, 0.0f, 0.5f, 0.25f, 0.5f, rots, 0, 1.0f, 0.0f, 0.6f);
  set_ang_vel(b, 0.0f, 0.0f, 0.0f);
  apply_impulse(b, 0.5f, 0.0f, 0.0f, 0.0f, 2.0f, 0.0f);       // torque about centre
  apply_torque_impulse(b, 0.0f, 0.0f, 0.25f);
  get_ang_vel(b, ang, 0);                       // 3 raw f32 cells
  get_rot(b, rot, 0);                           // 4 raw f32 cells (x,y,z,w)
}

fn update() {
  let contacts = phys_step(0.016666668f);       // total contact point count
  phys_get_body_vel(b, vel, 0);
}
```

`demo/phys3d_spin.lila` is the pinned A4a demo (300 steps): a box dropped at
45° tips and settles flat (final rotor, up axis and rest position pinned);
two equal spheres collide head-on and both reverse exactly (`vx = -3.0` and
`+3.0`); a sphere rolls down a 22.5° tilted box, gains spin (`wz = 11.355...`)
and travels `2.9859...`; three boxes stay stacked with top height
`1.234937...`; init probes exercise `apply_impulse`,
`apply_torque_impulse`, `set_ang_vel`, `get_ang_vel`, `get_rot` and
`set_solver` bad/valid status. `scripts/test_phys3d_spin.sh` +
`scripts/check_phys3d_spin_sram.py` assert exact SRAM bytes for all of
those values, determinism (same cart twice -> identical SRAM), interpreter vs
AOT C vs LLVM byte identity (3/3 native fns), and teeth
`--corrupt-phys-manifold` / `--corrupt-phys-warmstart` each print
`SABOTAGE phys-manifold landed` / `SABOTAGE phys-warmstart landed` before the
checker rejects the corrupted SRAM.

Pinned A4a bytes (raw f32 slots): tip `(0x3E8FD5D6, 0x3E7AE148, 0x36806CE7)`,
tip up `(0xAFCED9B4, 0x3F800000, 0xB075A6A7)`, head-on `vx` slots
`0xC0400000`/`0x40400000` at frame 54, roll position
`(0x4044177E, 0x4009DF87, 0x40900000)`, spin z `0x4135AE36`, distance
`0x403F19A2`, stack height `0x3F9E126B`, final contact point count `112`.

## A4b — full capsule–capsule manifold and capsule demos

A4b remains entirely inside `runtime/src/phys3d.zig` and the existing
`PHYS_BODY` / `PHYS_ADD_BODY` / `PHYS_ADD_CAPSULE` opcodes. **No new top-level
opcode, selector, spec byte or state hash changed.** The solver, iteration
counts (10 velocity, 3 position), slop (`0.005`), `POS_BETA` and restitution
threshold (`0.25`) are unchanged from A4a.

### Capsule–capsule manifold algorithm

For capsules A and B (core segments `a.a-a.b` and `b.a-b.b`, radii `rA`, `rB`,
`R = rA + rB`):

1. `closestSegments` finds the closest axis pair `(pA, pB)`. If
   `|pB - pA| > R`, there is no manifold.
2. The main normal is `n = normalize(pB - pA)` (A→B). The main contact is
   `pA + n * (rA - depth/2)` with `depth = R - |pB - pA|`, feature `0`.
3. Each endpoint of A is projected onto B's segment; if its distance to B's
   axis is `<= R`, its local normal agrees with `n` (`dot >= 0.95`) and its
   depth is positive, it adds a contact at
   `e + ne * (rA - depth/2)`, features `1`, `2`. Each endpoint of B is
   projected onto A's segment the same way, features `3`, `4`.
4. Candidates within `1e-4` of an earlier candidate merge (the earlier point
   and its feature stay). If more than 4 remain, the shallowest points are
   dropped one at a time (strict `<` keeps the earlier point on ties),
   preserving deterministic order. No hash-map iteration is used.
5. Both box–capsule and capsule–capsule generate all contact points in a
   fixed order. Capsule–capsule order is main (feature 0), A ends (1,2), B
   ends (3,4). Box–capsule order is exact capsule ends (1,2), segment/box
   slab-plane crossings (3..8), then the ternary closest point (0); exact
   end/edge points are added first so dedupe keeps them over the slightly
   offset ternary point. Box–capsule adds each plane crossing so an
   overhanging capsule gets the box-edge contact under its span, not only an
   end contact.

All normals are unit A→B. Every normal and contact coordinate passes through
`canonF32`: a zero component is written as `+0.0`, never `-0.0`. Non-finite
or near-zero candidate normals are rejected; the fallback normal is always
unit and finite.

### Degenerate capsule cases and fallback rules

| Case | Rule |
|---|---|
| Parallel overlapping capsules | closest-segment separation gives the normal; endpoint projections of both segments give the overlap strip ends (typically 2 points: the two ends of the overlap). Both endpoints of a longer capsule beyond the other segment fail the `dot >= 0.95` guard and drop. |
| One axis exactly perpendicular | interior closest pair gives one point at the crossing; endpoints outside `R` do not project. |
| Segments cross in the middle (distance 0) | `pB - pA` has no direction. If `cross(dirA, dirB)` is non-zero, use its canonical unit sign (first non-zero component positive) as the normal; if the axes are parallel or coincident, use the canonical unit perpendicular to the first non-zero axis (least-aligned world reference axis). If both segments are zero-length, fall back to `(0,1,0)`. Depth is `R`; one main point at the crossing; endpoint projections whose normals disagree are dropped. |
| Capsule resting with axis parallel to ground | box–capsule adds both capsule-end projections and box-plane edge crossings; a horizontal capsule gets two support contacts (ends, or end + box edge) instead of one end-only point. A horizontal capsule on a horizontal capsule uses the parallel overlap strip. |
| Capsule fully inside the other's radius band / deep overlap | `depth = R - dist` stays positive; each endpoint whose projection distance is `<= R` and whose local normal is within the `0.95` dot guard adds a contact (coincident axes reuse the fallback perpendicular normal). No NaN, no zero normal, no `-0.0`; cap 4 keeping deepest. |
| Zero-length segment (sphere-like capsule) | treated as a point segment; `segDir` returns zero and the fallback normal chain runs; `closestOnSegment` returns the endpoint. |

The five degenerate cases are covered by `zig test runtime/src/test_phys3d_capsules.zig`
in the A4b gate: parallel strips (`count=2`), perpendicular (`count=1`),
cross-in-middle fallback (`count=1`), contained in the radius band (`count=2`)
and box–capsule resting parallel to the ground (`count=2`). Each test asserts
finite values, a unit normal, positive depths, no negative zero, exact point
order/count and bit-identical repeat calls.

### A4b demo, gate and pins

`demo/phys3d_capsules.lila` (360 steps) uses static capsule colliders as the
supporting capsules lying on the ground (a dynamic cylinder on another
cylinder has zero rolling resistance, so a crossed/parallel pair would roll
forever on any solver residual). Dynamic capsules settle on them:

- body 0 (crossed upper capsule along Z over the static X capsule at
  `(-5, 0.25, -5)`): rests at `(-5.0, 0.7450000047683716, -5.0)` with rotor
  `(x,y,z,w) = (0.7071067690849304, 0, 0, 0.7071068286895752)` bits
  `(0x3F3504F3, 0, 0, 0x3F3504F4)`, grounded `1`, velocity `0`.
- body 1 (flat upper capsule along X dropped onto the parallel static capsule
  at `(0, 0.25, 0)`): rests at
  `(2.2786451836509514e-08, 0.7449973821640015, 0.0)` bits
  `(0x32C3BBF0, 0x3F3EB826, 0)`, rotor
  `(0, 0, -0.7071049213409424, 0.7071086764335632)` bits
  `(0, 0, 0xBF3504D4, 0x3F350513)`, grounded `1`; its rest height is
  `0.7449973821640015`.
- body 2 (capsule overhanging the platform edge `x = 4.6`, centre `4.75`):
  tips off the edge and lands at
  `(5.958345413208008, 0.24499739706516266, 3.0)` bits
  `(0x40BEAAC4, 0x3E7AE099, 0x40400000)`, rotor
  `(-9.428064551286752e-09, 1.141104899460288e-08,
  -0.7071049213409424, -0.707108736038208)` bits
  `(0xB221F911, 0x32440A53, 0xBF3504D4, 0xBF350514)`, grounded `1`.
- final `phys_step` contact point count is **5** (1 crossed + 2 flat + 2 ground
  for the tipped capsule); final velocities are `0` / `+3.7e-9` (flat vx) /
  `+3.0e-9` (tip vz); the frame-300 rest snapshot matches the final positions
  within `1e-4`, proving no jitter between frames 300 and 360.

`scripts/test_phys3d_capsules.sh` + `scripts/check_phys3d_capsules_sram.py`
run the 5-case Zig suite, build interpreter/AOT C and LLVM (3/3 native fns),
assert exact pinned bytes, determinism (same cart twice -> identical SRAM),
byte-identical SRAM/drawq/logs across tiers, and the two sabotage teeth
`--corrupt-phys-capsule-normal` / `--corrupt-phys-capsule-order`. Each tooth
prints `SABOTAGE phys-capsule-normal landed` or
`SABOTAGE phys-capsule-order landed` first, then the checker rejects the
mutated SRAM (normal flips the contact normal; order reverses manifold points
when count > 1). Both flags are reset by `phys_reset()` alongside the other
sabotage flags.

Existing A3/A4a demos contain no capsules, so no existing pin moved in A4b.
No hash was re-recorded; the state gate remains 90/90 and 9/9.

## A5 — the driveable car in a box world

A5 builds a car entirely in `demo/phys3d_car.lila` from the existing
`PHYS_BODY` / `PHYS_ADD_BODY` / `PHYS_RAY` / `PHYS_ADD_BOX` opcodes. **No new
top-level opcode or `PHYS_BODY` selector was added**; spec bytes, cart hashes
and existing pins are unchanged. The runner gains two sabotage flags
(`--corrupt-phys-suspension`, `--corrupt-phys-throttle`) for the gate teeth.

### Car design and suspension maths

- **Chassis:** body 0, a rotor box with half extents `(0.9, 0.25, 1.8)` (about
  `1.8 x 0.5 x 3.6`), mass `1200`, restitution `0`, friction `0.6`. Forward
  is local `+Z`, up is `+Y`, left is `+X` in the right-handed frame. Starts at
  `(0, 0.70, -15.0)`.
- **Wheels:** bodies 1..4, **spheres** radius `0.35`, mass `25`, restitution
  `0`, friction `1.4` (FL at local `(+1.30, -0.15, +1.25)`, FR
  `(-1.30, -0.15, +1.25)`, RL `(+1.30, -0.15, -1.25)`, RR
  `(-1.30, -0.15, -1.25)`). Wheels are spheres on purpose: A4b logged that a
  dynamic cylinder on a cylinder has no rolling resistance; a sphere needs no
  rolling resistance and rolls on the ground contact path directly.
- **Suspension:** one downward `phys_ray(mount, (0,-1,0), maxd=0.6)` per wheel
  every frame. The mount is the local offset rotated by the chassis rotor;
  the ray sees static colliders only, so it returns the distance `d` from the
  mount to the ground/ramp/step surface.
  - rest length `L0 = 0.55`; `compression = max(L0 - d, 0)` (ray miss -> zero
    force);
  - spring constant `K = 80000 N/m`; damper constant `C = 4500 Ns/m`;
    force clamp `0 <= F <= 14000 N`;
  - damper uses the vertical relative velocity along the wheel axis:
    `F = clamp(K*compression + C*(wheel_vy - mount_vy), 0, 14000)`;
  - impulse `J = F * (1/60)` applied **upward on the chassis at the mount**
    and **downward on the wheel at its centre** with `apply_impulse` on both
    bodies. Vertical contact of the wheels is resolved by the normal solver
    against the ground/ramp/step boxes.
- **Horizontal mount alignment:** the engine has no joint constraint, so a
  pure vertical spring leaves sphere wheels free sideways. A pairwise
  `apply_impulse` keeps each wheel under its mount and transfers traction:
  `Jx = 25 * (mount_vx + 12*(mount_x - wheel_x) - wheel_vx) * 0.5` (same for
  Z), applied to the wheel and opposite on the chassis at the mount. This is
  a normal `apply_impulse` pair, not a new opcode; without it torque on a free
  wheel cannot push the chassis.
- **Drive:** frames 1..120, `apply_torque_impulse` of `+18 Nms` about `+X` on
  both rear wheels (bodies 3, 4) every frame. Rolling without slip has
  `omega_x = v / r`, so `+X` torque drives `+Z`.
- **Steering:** frames 121..170, `set_ang_vel` on the front wheels (bodies
  1, 2) with yaw `wy = 4 rad/s` (rolling `wx`, `wz` preserved). A sphere's
  bottom contact lies on its vertical spin axis, so pure yaw spin produces no
  ground force; the cart therefore also applies a chassis yaw assist torque
  impulse `600*(1 - wy) Nms` about `+Y` and a horizontal grip impulse
  `1200 * 0.5 * (speed*forward - v_horizontal)` at the chassis centre. These
  make the orientation change turn the trajectory (documented deviation
  required by the sphere-wheel choice). Frames 171..240 set front-wheel yaw
  to `0` and damp chassis yaw with `-600*wy`; frames 241..300 set all four
  wheel angular velocities to `0` each frame and keep the yaw damper.
- **Input script:** fixed 1/60 s steps, no wall clock and no real-time input:
  frames 1..120 throttle; 121..170 left turn; 171..240 straight; 241..300
  brake.

### World and demo pins

`demo/phys3d_car.lila` (300 steps) creates static colliders: ground box
top `y=0` (`[-40,40]` in X/Z), ramp box rotated `-10 deg` about X (top rises
from `~0` at `z=-10.67` to `~0.763` at `z=-6.33`), a `0.8`-unit high step box
top `y=0.8` (`z in [-6.4,-5.2]`) meeting the ramp, and a wall box
`x[-8,8], y[0,3], z[3.9,4.5]`. Six loose boxes (`0.5 x 0.6 x 0.5`, mass 4,
restitution 0.1, friction 0.7) sit in two columns at `x = +/-0.45`, `z =
-12.7, -12.1, -11.5`; the car hits all six before the ramp and knocks all six
over (`rotor |w| < cos(7.5 deg)` means >15 degrees from identity).

Pinned SRAM bytes (`scripts/check_phys3d_car_sram.py`):

| Item | Value | Raw bits |
|---|---|---|
| chassis frame 60 | `(-0.00038984519778750837, 0.6689789295196533, -12.572413444519043)` | `(0xB9CC6423, 0x3F2B4234, 0xC149289B)` |
| chassis frame 120 | `(-0.03924143314361572, 1.4591060876846313, -6.299816131591797)` | `(0xBD20BBA0, 0x3FBAC3FD, 0xC0C99818)` |
| chassis frame 180 | `(1.2913347482681274, 0.6825664043426514, -1.4124987125396729)` | `(0x3FA54A75, 0x3F2EBCAC, 0xBFB4CCC2)` |
| chassis frame 240 | `(2.9875807762145996, 0.6632406115531921, 0.633898913860321)` | `(0x403F3486, 0x3F29CA23, 0x3F224733)` |
| chassis frame 300 | `(3.857125997543335, 0.6632499694824219, 1.6699327230453491)` | `(0x4076DB27, 0x3F29CAC0, 0x3FD5C05B)` |
| knocked-over boxes | `6` | slot 15 = `0x00000006` |
| chassis speed frame 120 | `7.65222692489624` m/s | slot 16 = `0x40F4DF0B` |
| min chassis y | `0.6566494107246399` | slot 17 = `0x3F281A2D` |
| max chassis y | `1.5363632440567017` | slot 18 = `0x3FC4A78D` |
| moved boxes | `6` | slot 19 = `0x00000006` |
| final frame | `300` | slot 20 = `0x0000012C` |

Final positions of all 11 bodies are saved in slots 21..53, box rotor `w` in
slots 54..59, final contact count is `27` in slot 60, and final chassis
velocity is `(0.3484269082546234, 9.238719940185547e-07, 0.4113241136074066)`
in slots 61..63. The checker asserts the chassis `y` never goes below the
ground surface at any sampled frame (`min_y >= 0.0`, and every saved frame
position has `y > 0`), asserts every one of the six loose boxes moved (and
names the box if one did not), and asserts no body's conservative AABB ends
inside the wall box.

`scripts/test_phys3d_car.sh` builds interpreter/AOT C and LLVM (6/6 native
fns), asserts exact pins, determinism (same cart twice -> identical SRAM),
byte-identical SRAM/drawq/logs across tiers, and the two teeth:
`--corrupt-phys-suspension` scales the `phys_ray` distance to `0.25*t` and
sets its landed flag; `--corrupt-phys-throttle` drops `apply_torque_impulse`
and sets its landed flag. Each prints `SABOTAGE phys-suspension landed` /
`SABOTAGE phys-throttle landed` before the checker rejects the SRAM
(`f60 chassis x` differs in both cases). Exactly one new gate is added to
`verify.sh`; the car cart joins `run_diff.sh` and `test_wasm_diff.sh`.

The cart also writes slot 20 at init (`save(20, frame)`, frame 0; later
overwritten with 300 at frame 300) so the battery-dirty scalar is set from
frame 0 on both passes of the dual-pass AOT diff harness; final pins are
unchanged.

