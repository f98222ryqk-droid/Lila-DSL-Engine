# Physics (feature A, 3D collision and bodies)

## What it does

`runtime/src/phys3d.zig` is a fixed-capacity 3D collision world. It is a
module static outside `c.mem`, so the state hash, snapshots and old carts do
not see it. The cart drives it with opcodes. The engine frame does not call
it by itself. Old carts emit no new opcode and behave as before.

- Static colliders: oriented box, sphere and capsule.
- Queries: sphere overlap and ray cast. Results are deterministic and sorted
  by id.
- Dynamic bodies: sphere, box (rotor), capsule and AABB. `phys_step(dt)`
  applies gravity, moves the bodies, builds contact manifolds and resolves
  them with a sequential impulse solver.
- Pair tests: sphere-sphere, sphere-box, sphere-capsule, capsule-capsule,
  box-capsule (32-step ternary search) and box-box (15-axis SAT with
  clipping). A manifold holds up to 4 points.
- The full semantics and formulas are in [PHYS3D.md](PHYS3D.md).

## Opcodes

All opcodes use stack arguments. `PHYS_ADD_BODY` (`0x9F`) and `PHYS_BODY`
(`0x75`) also carry one `u8` selector operand in the instruction. Codes are
from `spec/render_spec.toml`. Stack columns are `pop → push`.

| Opcode | Hex | Operand / stack | Language call | Result |
|---|---:|---|---|---|
| `PHYS_RESET` | `0xEA` | 0 → 0 | `phys_reset();` | clears colliders, bodies, gravity and status |
| `PHYS_ADD_BOX` | `0xEB` | 8 → 0 | `phys_add_box(cx,cy,cz,hx,hy,hz,q,qoff);` | 6 f32 values, rotor array + int offset (4 Q24.8 cells `x,y,z,w`) |
| `PHYS_ADD_SPHERE` | `0xEC` | 4 → 0 | `phys_add_sphere(cx,cy,cz,r);` | centre 3 f32, radius f32 |
| `PHYS_ADD_CAPSULE` | `0xED` | 7 → 0 | `phys_add_capsule(ax,ay,az,bx,by,bz,r);` | end a 3 f32, end b 3 f32, radius f32 |
| `PHYS_OVERLAP` | `0xEE` | 4 → 1 | `phys_overlap(cx,cy,cz,r)` | int hit count; fills the sorted hit list |
| `PHYS_HIT` | `0x9B` | 3 → 0 | `phys_hit(out,off,index);` | writes 7 raw f32 cells `[id,minx,miny,minz,maxx,maxy,maxz]` |
| `PHYS_RAY` | `0xEF` | 7 → 1 | `phys_ray(ox,oy,oz,dx,dy,dz,maxd)` | f32 distance, or `-1.0f` on a miss |
| `PHYS_RAY_HIT` | `0x9C` | 2 → 0 | `phys_ray_hit(out,off);` | writes 7 raw f32 cells `[id,px,py,pz,nx,ny,nz]` |
| `PHYS_STATUS` | `0x9D` | 0 → 1 | `phys_status()` | int: `0` ok, `1` full, `2` bad |
| `PHYS_GRAVITY` | `0x9E` | 3 → 0 | `phys_gravity(x,y,z);` | gravity vector in units/s² |
| `PHYS_ADD_BODY` | `0x9F` | u8 selector; 11/7/10/9 → 1 | `phys_add_body(...)` | returns body id, or `-1` on refusal |
| `PHYS_BODY` | `0x75` | u8 selector; see below | `set_ang_vel(...)` etc. | see below |

`PHYS_ADD_BODY` selectors (shape): `0` box (11 args: `cx,cy,cz,hx,hy,hz,q,qoff,mass,rest,fric`),
`1` sphere (7: `cx,cy,cz,r,mass,rest,fric`), `2` capsule (10:
`ax,ay,az,bx,by,bz,r,mass,rest,fric`), `3` AABB (9:
`cx,cy,cz,hx,hy,hz,mass,rest,fric`).

`PHYS_BODY` selectors:

| Selector | Stack | Language call | Meaning |
|---:|---|---|---|
| `0` | 4 → 0 | `phys_set_body_vel(id,vx,vy,vz);` | set linear velocity |
| `1` | 3 → 0 | `phys_get_body_pos(id,out,off);` | write 3 raw f32 position cells |
| `2` | 3 → 0 | `phys_get_body_vel(id,out,off);` | write 3 raw f32 velocity cells |
| `3` | 1 → 1 | `phys_body_grounded(id)` | `0` or `1` |
| `4` | 1 → 1 | `phys_step(dt)` | contact count over the step |
| `5` | 4 → 0 | `set_ang_vel(id,wx,wy,wz);` | set angular velocity |
| `6` | 3 → 0 | `get_ang_vel(id,out,off);` | write 3 raw f32 angular-velocity cells |
| `7` | 3 → 0 | `get_rot(id,out,off);` | write 4 raw f32 cells `(x,y,z,w)` |
| `8` | 7 → 0 | `apply_impulse(id,ix,iy,iz,px,py,pz);` | impulse at a world point |
| `9` | 4 → 0 | `apply_torque_impulse(id,tx,ty,tz);` | torque impulse |
| `10` | 3 → 0 | `set_solver(iters,slop,threshold);` | solver knobs; bad values clamp and set status `2` |

## Limits and clamps

Sources: `runtime/src/phys3d.zig` constants and `spec/render_spec.toml`.

- `MAX_COLLIDERS = 4096` static colliders. Add 4097 is refused, not stored,
  sets status `1` and increments `overflow_events`.
- `MAX_BODIES = 512` dynamic bodies. A refused add returns `-1`, sets status
  `1` and increments `overflow_events`.
- Broadphase: 4-unit XZ grid, 128 × 128 cells over `[-256, 256)`, expanded by
  `BROAD_EPS = 1e-3`. A collider outside the grid or wider than 4 × 4 cells
  goes to the always-tested `large_ids` list.
- Abort-free step clamp: `n_sub = ceil(max_speed * dt / (0.5 * min_r))`,
  capped at `1,000,000` substeps. This is a deterministic guard, not a
  continuous collision detector.
- Solver: 10 velocity iterations by default (allowed `1..64`), 3 position
  iterations (`POS_ITERS = 3`), slop `0.005` (allowed `0..0.5`), restitution
  threshold `0.25` (allowed `0..1`), `POS_BETA = 1.0`.
- Manifold: at most 4 points. Capsule endpoint contacts need `dot >= 0.95`
  (`CAPSULE_ENDPOINT_DOT_MIN`). Duplicate candidates within `1e-4` merge.
- Body fields: `mass > 0`, restitution `0..1`, friction `>= 0`. Bad arguments
  set status `2` and change nothing.
- `phys_ray` returns exactly `-1.0f` on a miss. A ray that starts inside a
  solid returns distance `0`.
- Runner test levers: `--phys-cap N` (1..4096) and `--phys-body-cap N`
  (1..512). They can only shrink the fixed arrays.

## Demos and gates

| Feature | Demo cart | Gate script |
|---|---|---|
| A1/A2 world and queries | `demo/phys3d.lila` | `scripts/test_phys3d.sh` (+ `check_phys3d_sram.py`) |
| A3 dynamic bodies | `demo/phys3d_bodies.lila` | `scripts/test_phys3d_bodies.sh` (+ `check_phys3d_bodies_sram.py`) |
| A4a manifolds, rotation, solver | `demo/phys3d_spin.lila` | `scripts/test_phys3d_spin.sh` (+ `check_phys3d_spin_sram.py`) |
| A4b capsule manifolds | `demo/phys3d_capsules.lila` | `scripts/test_phys3d_capsules.sh` (+ `check_phys3d_capsules_sram.py`) |
| A5 driveable car | `demo/phys3d_car.lila` | `scripts/test_phys3d_car.sh` (+ `check_phys3d_car_sram.py`) |
| A4b capsule rolling damping (S2) | `demo/phys3d_capsule_roll.lila` | `scripts/test_phys3d_capsule_roll.sh` (+ `check_phys3d_capsule_roll.py`) |
| S2 wheel visual link | `demo/phys3d.lila` | `scripts/test_phys3d_wheels.sh` (+ `check_phys3d_wheels.py`) |

The gates check interpreter, AOT C and LLVM bytes, sabotage teeth and pinned
values. A1 has 12 Zig tests and 2,500 f64 reference cases; A4b has 5 capsule
cases.

## Capsule rolling damping (S2)

A dynamic capsule body that touches another capsule loses angular velocity
once per substep, after the velocity solve. The documented coefficient is
`CAPSULE_ROLL_DAMPING = 8.0` (1/s):

    w *= 1 / (1 + 8.0 * sub_dt)

Only bodies in a capsule-capsule manifold are damped. The damping is an
angular-velocity term in the existing solver, so frictionless capsule
contacts no longer roll forever. The runner sabotage flag
`--corrupt-phys-capsule-roll` skips the term and prints
`SABOTAGE phys-capsule-roll landed`; `phys_reset()` clears the latch.

Measured by `scripts/test_phys3d_capsule_roll.sh`: `w0 = 4.000 rad/s`,
`|w| = 0.00003` at frame 180, stop frame `36` (band 20..40). Sabotage leg:
no damping, `|w| = 4.00609` at frame 180, `stop = 0`; the checker rejects
it. Gate covers interpreter/AOT C/LLVM byte-identical carts and the
`test_physics.zig` unit pins.

## Wheel visual link (S2)

`demo/phys3d.lila` adds a dynamic chassis and four wheel bodies after the
static world (static query slots 0..23 are unchanged). Its `carstep()`
computes suspension ray contact and chassis forward speed, then advances
each wheel spin with `spin[i] += (fwd / 0.35) * dt` while the ray touches.
The front wheels take the scripted steering angle (`0.35` rad for frames
1..20, then `0`). `draw()` draws the four wheel markers with the spin phase
and the front steering angle, so the visuals follow the same state.

The car physics behaviour is unchanged: `demo/phys3d_car.lila` and
`phys3d_carhud.lila` are untouched. Measured by
`scripts/test_phys3d_wheels.sh`: frame 10 `dist = 0.0338 m`, `fwd = 0.5931
m/s`, `contacts = 4`, `steer = 0.350 rad`, all wheel spins `0.0967 rad`
(`= dist / 0.35`); frame 40 `dist = 1.0364 m`, `fwd = 3.2679 m/s`,
`steer = 0.0`, spins `2.9612 rad`. Sabotage leg zeroes the spin update,
lands `SABOTAGE wheel-link landed`, and the checker rejects spins 0 at
distance 0.0338 m.

## Known gaps

- `capsuleCast` is not implemented.
- The S2 wheel visuals are still marker rows in `demo/phys3d.lila`; A5's
  car cart keeps its existing rendering.
- The car has no joints. A5 uses spring/damper rays and paired impulses to
  hold the sphere wheels under their mounts.
- The engine frame does not step physics automatically. The cart calls
  `phys_step(dt)`.
