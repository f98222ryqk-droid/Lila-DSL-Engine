# B6 — frustum culling and instancing batching

`runtime/src/batch.zig` is the shipped law. `runtime/src/probe_batch.zig` builds
the scene and rasterizes it; `scripts/test_B6.sh` is the gate.

## The law

`frustum(tx, ty, near, far, out)` builds 6 normalized planes of a symmetric
frustum looking down +Z from the origin (inside is `dot(n, p) + d >= 0`).

`sphereInFrustum(planes, x, y, z, r)` keeps a sphere when
`dot(n, c) + d >= -r` for every plane, so a sphere that straddles a plane (or a
screen edge) is kept.

`cullAndBatch(insts, planes, order, batches)`:
1. counts the kept instances per kind (`MAX_KINDS = 8`) and counts the culled;
2. one batch per non-empty kind, in kind order (stable counting sort);
3. fills `order` with kept instance indices, input order inside each kind.

The caller draws one batch per kind. The picture is order-independent because
the splat is additive (commutative), so grouping by kind cannot change a pixel.

## Gate (`scripts/test_B6.sh`, clean exit 0)

Scene: 1,088 instances in 3 kinds (1,024 random, 32 that straddle the right
frustum plane, 16 behind the near plane, 16 past the far plane). 96 x 64 frame,
one additive circle splat per instance, FNV-1a pixel hash.

| | draws | pixels |
|---|---|---|
| brute: no cull, one draw per instance | 1,056 | `0x85AF02AABA454441` |
| culled + batched via `cullAndBatch` | 3 | `0x85AF02AABA454441` |

- 204 instances culled, 884 kept, 204 + 884 = 1,088.
- Frame diff: **0 bytes** (pixel-hash parity).
- Draw count: **1,056 -> 3** (one draw per kind).

## Sabotage (`--sabotage`, exit 1)

- (a) sphere margin `-r -> -r * 0.1`: 249 culled instead of 204, frame moves 533
  bytes.
- (b) each batch carries `counts[kind] / 2`: frame moves 4,192 bytes.
Both faults are proven landed by grep before acceptance; the shipped file is
restored in an EXIT trap.

## NOT done / not verified

- One camera, one fov (60 deg), one aspect (3:2), one instance distribution;
  no measured frame time and no GPU leg (the gate is the reference rasterizer).
- The cull does not use the mosaic tile/row cull in `culling.zig`; it is a plain
  instance-level sphere test over the same 6 planes.
- No depth test: the parity argument relies on additive blending. With a
  depth-tested or alpha-blended path the batch order would matter and grouping
  by kind would need a sort or a per-pixel winner rule.
- No indirect draw buffer or real API draw call is emitted; the draw count is
  the batch count the caller would submit.
