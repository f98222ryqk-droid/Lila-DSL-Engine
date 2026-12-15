# The 3D collision world (A1)

`runtime/src/phys3d.zig` is a self-contained 3D collision world for the
upcoming swept movement, rigid bodies and cart opcodes. This slice is
additive: every byte of world state lives in Zig module statics **outside
`c.mem`**, and nothing in `engine.frame()` calls the module yet. The state
goldens, snapshots and every legacy cart cannot see it.

## The world

- Fixed capacity: **4096 colliders** (`phys3d.MAX_COLLIDERS`).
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
- **Origin inside a box or sphere**: `t = 0`, `point = origin`, and the
  normal points toward the ray (`-unit(dir)`).
- **Tangent hit**: discriminant 0 is a hit (`disc < 0` is the miss test).
- **Parallel slab, misses, `maxDist`**: handled as explicit cases; see the
  named tests in `runtime/src/test_phys3d.zig`.

`capsuleCast` is **not** in this slice. No placeholder is provided.

## Loud overflow

The world has a hard cap of 4096 colliders. The call that would add number
4097 is refused loudly:

- it returns `error.WorldFull`;
- it sets `last_status = .full` (the readable status: `.ok` or `.full`);
- it increments `overflow_events`;
- the collider is **not** added and the id/count does not change.

There is no silent drop. The `overlapSphere` output buffer has the same
loud rule through `error.OutTooSmall`. `reset()` clears the status and the
overflow count.

## Files and gate

| Item | Where |
|---|---|
| Module | `runtime/src/phys3d.zig` |
| Tests | `runtime/src/test_phys3d.zig` (12 tests) |
| Probe entry | `runtime/src/probe_phys3d.zig` |
| Sabotage probe | `runtime/src/probe_phys3d_bad.zig` |
| Runner probe | `runtime/runner --phys-probe` |
| Gate | `scripts/test_phys3d.sh` |

The suite checks every query against a separately written plain f64
reference over 20 seeded random worlds — **2,500 cases** (1,000 overlap
spheres + 1,500 rays) across boxes (including rotated boxes), spheres and
capsules. It also covers the named hard cases, determinism (identical id
order and identical f32 bits), stored AABBs, and the 4096+1 overflow.

The probe builds one fixed 6-collider world and prints its counts, the
overlap ids, one ray per kind, the miss/short-maxDist lines and a FNV-1a
checksum line (`PHYS checksum=0xC728233DBA8D54FC`). The gate builds the
probe, runs it and the runner flag, and asserts the pinned lines. The
sabotage probe runs first: it computes three wrong queries (an AABB-only
rotated-box ray, highest-id tie-break, and ignoring `maxDist`) beside the
real ones; each must change the result and be caught before the gate runs.

## Not done in this slice

- No `capsuleCast`.
- No frame integration, no VM opcodes, no cart format changes (slice A2).
- No renderer or 2D solids-layer changes.
