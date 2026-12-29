# B7 — skeletal blend and vertex skinning

`runtime/src/skinning.zig` is the shipped f32 law. `runtime/src/probe_skinning.zig`
builds the scene and evaluates the f64 reference; `scripts/test_B7.sh` is the gate.

## The law

A vertex carries up to four (joint, weight) pairs (`Skin`).

`blendMatrix(joints, skin)` = weighted sum of the four joint matrices; when the
weight sum is not 1 it divides by the sum, so the blend is always affine. A
weight sum <= 0 returns the zero matrix (documented degenerate case: the vertex
collapses to the origin).

`skinPoint(m, x, y, z)` = m * (x, y, z, 1). `skinVertex` = blend, then transform.
`rigid(axis, angle, t)` builds a rotation + translation; `translation(i32)` builds
an exactly representable integer translation.

## Gate (`scripts/test_B7.sh`, clean exit 0)

| leg | scene | result |
|---|---|---|
| f32 law vs f64 reference | 256 vertices, 24 bones, 4 weighted joints | `max_abs=1.277e-6`, `max_rel=2.324e-5`, `max_ulp=229` |
| normalization | weights scaled to sum 3.0 | same blend, `norm_exact=true` |
| one bone | weight 1 on one joint | 16/16 matrix entries bit-identical |
| degenerate | no weights | zero matrix, origin (`zero_ok=true`) |
| exact integer leg | 64 integer vertices, integer translation | 256/256 components exact |

Bounds in the gate: `max_abs <= 1e-5`, `max_rel <= 1e-4` (per component, with a
1e-6 floor so near-zero components do not divide by nothing), `max_ulp <= 512`.

## Sabotage (`--sabotage`, exit 1)

- (a) blend stops normalizing (`wsum != 1` -> `false`): `norm_exact=false`,
  `max_rel=6.32e-5` from the reference.
- (b) every weight uses the first joint (`joints[skin.joints[0]]`):
  `max_abs=5.89`, `max_rel=272`.
Both faults are proven landed by grep before acceptance; the shipped file is
restored in an EXIT trap.

## NOT done / not verified

- No VM call into `render3d.skin3`: the fixed-point rigid path is covered by the
  exact integer leg (translation only), not by a byte comparison against skin3.
  The one-bone identity shows rigid skinning is the single-joint case of this
  blend; a byte match with skin3's Q24.8 rounding is still to be done.
- No inverse bind matrices, no bone hierarchy or pose blending (the caller
  supplies the joint matrices), no quaternion/slerp path.
- No GPU twin and no timing; the blend is CPU f32 only.
- One synthetic distribution of weights and joints; near-degenerate weight sums
  (sum ~ 1e-7) are not exercised beyond the zero case.
