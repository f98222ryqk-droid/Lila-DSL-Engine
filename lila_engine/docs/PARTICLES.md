# Slice 13c — 2D particle system

Visual-only 2D particles for the Mosaic present path. The `PARTICLES` build
knob (`runtime/src/engine_config.zig`, `scripts/engine_profiles.sh`) is
**off by default**.

## Source form

```lila
drawq(#slot, emitter, x, y, dir, spread, speed, rate, life,
      size0, size1, col0, col1, grav, max);
```

`emitter` is a source keyword on the existing `drawq` statement, not a spec
`drawq_kind` and not a new opcode. The parser lowers it to the existing
`OP_PHYS_BODY` opcode with selector **28**; the bridge call is
`lila_emitter_setup(...)`, wired through the VM, C AOT, LLVM AOT and Wasm SIMD
runtime. No draw row is appended to the analytic plane, and no new WGSL is
generated. The sprite path carries the particles (`render.drawSprite` with
sprite id 0), so no new draw opcode is needed.

The `#slot` atom is still parsed by the statement grammar; it does not
register an analytic slot (an explicit `::render` block can declare it or any
slot).

### Emitter record fields

| field | type | meaning |
|---|---|---|
| `x`, `y` | Q24.8 | emitter position in pixels |
| `dir` | Q24.8 | direction in radians (0 = +X, 1024 ang = +Y/down) |
| `spread` | Q24.8 | cone half-angle in radians; 0 = straight line |
| `speed` | Q24.8 | pixels per fixed tick |
| `rate` | Q24.8 | particles per fixed tick (fractional accumulation) |
| `life` | Q24.8 | lifetime in fixed ticks (`> 0`) |
| `size0`, `size1` | Q24.8 | start/end sprite scale |
| `col0`, `col1` | u32 | start/end `0xRRGGBBAA` colour (interpolated per channel) |
| `grav` | Q24.8 | gravity added to `vy` each tick (px/tick^2) |
| `max` | int | per-emitter live particle cap (`1..512`) |

## Caps

- **Live particle state cap: 512** (`MAX_PARTICLES`), shared across all
  emitters.
- **Emitter cap: 8** (`MAX_EMITTERS`) syntactic emitter statements; more
  trips `E_PARTICLE_OVER_CAP` at parse time.
- Parser errors: `E_PARTICLE_BAD_ARGS` (arg count != 13),
  `E_PARTICLE_BAD_MAX` (literal max outside 1..512),
  `E_PARTICLE_BAD_LIFE` (literal life <= 0), `E_PARTICLE_OVER_CAP` (>8
  emitters). Runtime clamps `max` to 1..512 and `life` to at least 1 tick.
- Spawn attempts past the per-emitter cap or the global 512 cap are dropped
  (the accumulator resets to 0 when full).

## Storage and hash isolation

Emitter records and live particles live in the OutArena `.particles` section
(`runtime/src/out_arena.zig`, `runtime/src/layout.zig`), OUTSIDE `c.mem`,
outside snapshots, and outside the state hash. `PARTICLES` compiles the
engine hooks out when off. With the knob on or off the same cart produces the
same `--state-hash-abi` value at the same tick.

## Tick and rounding rules

- Emitters register during the draw phase each frame. After the game draw
  functions and before the analytic pass, `particles.stepAndDraw()` runs
  **once per fixed tick**. Paused/scrubbed ticks call `drawOnly()`, which
  draws live particles without stepping.
- Step order: (1) advance every live particle (`vy += grav`, `x += vx`,
  `y += vy`, `age += 256` in Q24.8), retire if `age >= life`; (2) accumulate
  `rate` per registered emitter and spawn while `acc >= 256`, one particle
  per 1.0 rate unit; (3) draw every live particle in slot order.
- Spawn PRNG is a per-emitter xorshift32 stored in the emitter record seeded
  from `0x9E3779B9 ^ ((slot+1) * 0x85EBCA6B)`; it is never global engine RNG
  state and never enters the hash.
- Angle conversion is integer-only:
  `brads = trunc(dir_q8 * 166886 / 65536)` (Q24.8 radians to 4096-per-turn
  angle units). Velocity uses the frozen `sinA`/`cosA` LUT:
  `vx = trunc(sin(brads+offset) * speed / 256)` and
  `vy = trunc(cos(brads+offset) * speed / 256)`.
- Cone offset: one 16-bit PRNG draw `r = (draw >> 16) - 32768`, then
  `offset_brads = trunc(r * spread_brads / 32768)`.
- Size and colour interpolation use truncating integer division:
  `v = a + trunc((b - a) * age / life)`; colour channels are clamped to
  0..255. Position wraps modulo 2^24 in Q24.8.
- No wall-clock time, no floating point, no hashed RNG state. Two runs of the
  same cart give bit-identical pixels.

## Probes

`tests/particles/particles.lila`: 128x96 demo; emitter at `(32,48)`, direction
0, spread 0, speed 2.0, rate 4.0, life 20.0, size 1.0->0.5, white, gravity 0,
max 64; sprite id 0 `#spark` is a 4x4 pixel white quad.

- **State hash equality:** knob on and knob off at tick 1 must be identical.
- **Changed pixel:** `(32,48)` inside the emitter cone differs between knob
  off and knob on; far pixel `(110,16)` stays identical.
- **Anti-vacuous:** `scripts/check_particles_probe.py patch` rewrites the
  unique `PARTICLE_SPAWN_ENABLE` line to
  `SABOTAGE_PARTICLES_SPAWN_ZERO_LANDED` (spawn count 0) in a temporary
  runtime copy; the gate greps the landed marker before building, compiles
  the sabotaged runner first, then asserts the probe pixel equals the knob-off
  pixel (the gate fails on the changed pixel).
- **Four runtimes:** state hash equal across Zig, C AOT, LLVM AOT and Wasm
  SIMD; PPM pixels checked on Zig, C AOT and LLVM AOT. The Wasm leg is
  state-hash only; this harness does not render Wasm PPM pixels.

Gate: `scripts/test_particles.sh`.

## NOT done

- No 3D particles or 3D emitters.
- No soft particles, attractors, collision with tiles/bodies, or trails.
- No sprite choice per emitter: emitters draw sprite id 0.
- No alpha-blended PPM overlay path beyond the existing flat sprite overlay;
  particle draw inherits the engine sprite path.
- No emitter interpolation/snapshot state: particles are presentation only and
  reset on cart load; they are not part of rewind/rollback state.
- No frame-time claim; timing numbers are reported separately per gate run.

## B3 — tilemap/collider bounce-kill (OutArena)

When `TILEMAP` and `PARTICLES` are both on, a live particle collides with the
tilemap solid grid (`tilemap.solidAt`, the only 2D collider surface the engine
has; the 2D `body` physics is synthesized game bytecode and the 3D colliders
are `phys3d` only). All collision state lives in the OutArena particle record:
no extra bytes in `c.mem`, no hash change.

- Order per fixed tick, unchanged otherwise: `vy += grav`, then the candidate
  point `(nx, ny)` is tested with `tilemap.solidAt`.
- Hit on the X axis (`solidAt(nx, p.y) == 1`): `vx = -trunc(vx / 2)`, the X
  move is cancelled. Same on Y: `vy = -trunc(vy / 2)`, the Y move is cancelled.
- `bounces += 1` per hit. The particle is **killed** (`active = 0`, live
  counters decremented) when `bounces >= 3` (`MAX_BOUNCES`) or when it cannot
  be freed (corner stuck: both axes blocked and the point is still solid).
- Integer only, no floats, no RNG draw, so the particle path is bit-identical
  on every runtime and stays out of snapshots and the state hash.
- `COLLIDE_ENABLE` in `runtime/src/particles.zig` is the gate's sabotage
  marker: the gate rewrites it to `false` in a throwaway copy.

Probe cart `tests/particles/bounce.lila` + `bounce.toml`/`bounce.lilatile`:
grid 8x6, tile 16 px, solid rows at cell rows 2 (px 32..47) and 5 (px 80..95),
free band 48..79 px. One emitter on frame 0 at `(32, 76)`, dir 0 (down), speed
2.0, grav 0, life 200, max 4.

| frame | collision on | collision off (sabotage) |
|---|---|---|
| 6 | rows 75..78 (bounce 1 at y = 78) | rows 83..86 (passes into the solid row) |
| 20 | rows 62..65 (climbing at 1 px/tick) | none in 48..79 |
| 90 | rows 72..75 (after bounce 2, 0.5 px/tick) | none |
| 110 | none (killed on the third hit) | none |

State hash (ABI) at frame 110 with collision on and with `PARTICLES` off is
identical, `0x33973CA9281B132A`; bounce-on and bounce-off paths are equal at
frame 20 (`0x3BD6E05517CC78B2`).

Wasm SIMD size (`wasm.zig`, ReleaseSmall): `PARTICLES`+`TILEMAP` off
1,179,195 B, on 1,183,058 B, delta +3,863 B.

Gate: `scripts/test_B3.sh` (clean exit 0, `--sabotage` exit 1).

NOT done for B3: no 2D dynamic body collision (there is no 2D body runtime
module), no 3D collider collision, no swept/clamped move (one point test per
tick, particles may step over a thin wall), no per-emitter collision toggle.
