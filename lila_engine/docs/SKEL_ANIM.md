# Skeletal animation blending and 2-bone IK (Slice 9)

`.lilaskel` is a small compile-time skeleton format. `lilac` validates it and bakes the bone list plus all clips from the active `.lilaanim` file into hidden global arrays. No new mesh format and no glTF work are in this slice.

## `.lilaskel` format (TOML subset)

```toml
format = "lilaskel"
version = 1
name = "arm"

[[bone]]
name = "b0"
parent = -1
x = 0.0
y = 0.0
z = 0.0
```

- Top level: `format = "lilaskel"`, `version = 1`, optional `name`.
- `[[bone]]`: `name`, `parent`, `x`, `y`, `z`. Parent `-1` is the root; every other parent must be an earlier bone index. Bone cap is **8**. The skeleton needs at least **3** bones for 2-bone IK.
- Clip tracks from `.lilaanim` map to bones by channel name `<bone>x`, `<bone>y` or `<bone>z`; an unmatched channel is `E_SKEL_BAD_CHANNEL`.
- Clip values are stored as Q24.8 raw integers (`round(value * 256)`).

## Lowering and hashed state

`skel_file "arm.lilaskel"` needs one `anim_file`. The compiler emits:

- `arr f32[N] __skel_data` (baked bones and clips),
- `arr f32[32] __skel_state` (8 bones x 4 slots: x, y, z, filled),
- `__skel_init` which fills the data and calls `skel_load(__skel_data, __skel_state)`.

The pose in `__skel_state` is hashed state in `c.mem`. Blended values are exact Q24.8 integer raw results; IK writes locked f32 coordinates into the same hashed pose.

## Builtins

- `skel_step(mode, clip_a, clip_b, weight)` -> int (0 ok, -1 bad). `weight` and the blend-space parameter are Q24.8 fixed (`0.0`..`1.0` = raw `0..256`, clamped).
  - `mode 0`: crossfade, `raw = trunc((a * (256 - w) + b * w) / 256)` per bone/axis.
  - `mode 1`: 1D blend space with parameter `w`; `0` gives clip A and `1` gives clip B exactly.
  - `mode 2`: additive layer; adds `trunc(clip_a * w / 256)` onto the current pose. Weight `0` changes nothing.
- `ik_two_bone(root, mid, end, tx, ty, tz, weight)` -> int. Analytic law-of-cosines 2-bone solve in locked f32, XY plane with fixed pole +Y, lengths from rest positions, target clamped to `|L1-L2|..L1+L2`, one iteration. `_ = tz` (planar law). `weight` blends the old and IK result; weight `0` returns before writing anything.
- IK writes hashed state when `weight > 0`. To use IK as visual-only, pass weight `0` in hashed state (the pose stays unchanged); this slice does not provide an OutArena IK path.

## Named errors

`lilac skel check file.lilaskel` reports `file:line: error[E_SKEL_*]: message`.

| Code | Meaning |
|---|---|
| `E_SKEL_SYNTAX` | line is not `key = value`, a table header or a comment |
| `E_SKEL_MISSING_FORMAT` | no top-level `format` |
| `E_SKEL_BAD_FORMAT` | `format` is not `"lilaskel"` |
| `E_SKEL_MISSING_VERSION` | no top-level `version` |
| `E_SKEL_BAD_VERSION` | `version` is not `1` |
| `E_SKEL_BAD_FIELD` | unknown key or table |
| `E_SKEL_MISSING_FIELD` | required bone key is absent (`name`, `x`, `y`, `z`) |
| `E_SKEL_BAD_NUMBER` | number or integer does not parse / is out of range |
| `E_SKEL_BAD_NAME` | invalid skeleton or bone name |
| `E_SKEL_DUP_BONE` | duplicate bone name |
| `E_SKEL_NO_BONES` | no `[[bone]]` entries |
| `E_SKEL_BONE_LIMIT` | more than 8 bones |
| `E_SKEL_MISSING_PARENT` | bone has no `parent` |
| `E_SKEL_BAD_PARENT` | parent index is invalid or `-1` on a non-root bone |
| `E_SKEL_PARENT_ORDER` | parent is after the child or forms a cycle |
| `E_SKEL_BAD_JOINT_COUNT` | fewer than 3 bones |
| `E_SKEL_DUP_FILE` | more than one `skel_file` directive |
| `E_SKEL_NO_ANIM` | `skel_file` without an `anim_file` |
| `E_SKEL_BAD_CHANNEL` | `.lilaanim` track channel does not map to `<bone>x/y/z` |

## Gate numbers

`scripts/test_skel_blend.sh` proves:

- crossfade at weight 0.5 gives exact midpoint pose `b0=(0.5,1.0)`, `b1=(1.0,2.0)`;
- blend-space parameter 0 and 1 reproduce clip A and clip B exactly;
- additive layer with weight 0 changes 0 bits of the pose;
- IK in range reaches target `(1.5,0.5)` within `1e-4`, and IK target `(5.0,0.0)` clamps to end `(2.0,0.0)`;
- repeat run gives the same state hash; Zig VM, C AOT, LLVM AOT and Wasm agree on the pose hash at tick 4;
- anti-vacuous sabotage (`--corrupt-skel-blend`) prints `SABOTAGE skel-blend landed` before the clean pose check fails.
