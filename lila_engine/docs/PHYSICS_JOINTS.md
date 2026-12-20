# Slice 7 — Physics joints, CCD and trigger volumes

Built on the existing `runtime/src/phys3d.zig` world and its SimArena
cart bridge; no second solver stack. All gameplay physics stays in locked
`f32` / Q32.32 (`@setFloatMode(.strict)`), no bare `f64`, no allocation,
deterministic Body id order.

## Joints

Five joint kinds are declared by name in `.lilascene` (`[[joint]]` tables)
and exposed to LILA as `phys_add_joint` / `phys_joint_read`:

| kind | code | declaration fields | solver proof |
|---|---|---|---|
| hinge | 0 | `axis`, `lower`, `upper`, optional `motor_speed`/`motor_force` | angular lock perpendicular to axis, angle limits, motor |
| slider | 1 | `axis`, `lower`, `upper`, optional `motor_speed`/`motor_force` | linear rail, perpendicular anchor lock, limits, motor |
| spring | 2 | `stiffness`, `damping`, `length` | spring-damper impulse along anchor separation |
| distance | 3 | `length` | rigid rod constraint pulls anchor separation to length |
| ball | 4 | `anchor_a`, `anchor_b` | point-to-point anchor coincidence, rotation free |

All joints take `a`, optional `b` (`"world"` or another physics body node),
local-space `anchor_a` / `anchor_b`, and an `axis` in body A's local space.
`b = "world"` makes `anchor_b` a world-space point. Missing/unknown fields,
unknown bodies, non-positive extents and bad limits fail at compile time with
`E_SCENE_BAD_JOINT` (triggers use `E_SCENE_BAD_TRIGGER`). Heavy parsing happens
in `lilac forge`/`scene_file`; the runtime sees only ordinary LILA.

Solver: fixed `JOINT_ITERS = 8` iterations per substep, solved in declaration
order before contact manifolds. The iteration count, joint measures, impulses,
limit flags, trigger state and body transform/velocity are mixed into the
state hash (only when at least one joint or trigger is active, so all
pre-Slice-7 physics hashes and goldens are unchanged). Snapshots append the
joint/trigger bytes only in that same case.

## CCD

Swept test for fast bodies against static colliders/static bodies and trigger
volumes:

- speed threshold: `CCD_SPEED_THRESHOLD = 50.0` world units/s.
- substep rule: `bound = 0.5 * min body extent` (`SAFETY_FRAC = 0.5`),
  `max_move = max_speed * dt`, `n_sub = ceil(max_move / bound)` capped at
  1,000,000, `sub_dt = dt / n_sub`.
- per substep, when speed >= threshold, the body centre is swept from start to
  end against expanded static AABBs / trigger AABBs with a slab test. The
  nearest static hit stops the body at `t - 0.001` and reflects/removes the
  normal velocity by restitution; a swept trigger crossing marks the trigger
  entering this step. `ccd_sweep_hits` is part of the hashed state.

## Trigger volumes

`[[trigger]]` declares `name`, `center` and `half` extents. Each step the
volume reports `enter`, `stay`, `exit`, `inside` (four f32 cells per trigger)
through `phys_trigger_read`; scene lowering writes them into the hashed global
`__phys_trigger_state`. Triggers never apply impulses or change velocities.

## Feature knob and dead-feature strip

`scripts/engine_profiles.sh` adds `physics_joints` (default `1`), written as
`engine_config.PHYSICS_JOINTS`. With `physics_joints=0` the joint solver, CCD
sweep and trigger state are comptime-stripped from the Wasm image;
`scripts/test_physics_joints.sh` reports Wasm on/off sizes and proves a cart
with no joints runs hash- and SRAM-identical on both engines.
