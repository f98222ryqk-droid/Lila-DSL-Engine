# Lighting and soft shadows (features E and F)

## What it does

`runtime/src/softshadow.zig` adds opt-in percentage-closer soft shadows (PCSS)
to the Mosaic display tail (`runtime/src/present.zig`). It is fixed-point
integer math and module state outside `c.mem`. Old carts set no opcode and
keep the legacy `Style.light_ang = 0.075` closed-form shadow path and all 90
state hashes / 9 snapshots unchanged.

Feature E has two parts:

- E1: opt-in PCSS. A 256 × 256 light-space depth map, a 16-tap blocker
  search and a 16-tap filtered compare with a penumbra that grows with the
  distance to the blocker.
- E2: every caster casts. The default 4-world-unit caster cap can be raised
  to 32 world units. Boxes, meshes (true vertex AABB) and world-space label
  glyphs cast shadows. Screen-space HUD labels never cast.

Feature F changes no opcode and no pixels. It cuts the PCSS cost with three
exact optimisations:

1. 16 × 16-tile caster mask over the 256 × 256 map. Unmarked tiles return
   light immediately because the blocker search there would find no blocker.
2. Screen bounding box of the caster shadow volume, skipping whole 32 × 32
   pixel blocks outside it in `present.frameBinned` and checking per pixel in
   `lookup`.
3. Precomputed 4 × 16 blocker-search tap offsets per light radius and
   compile-time rotated pattern tables.

The full math, pins and measurements are in [MOSAIC.md](MOSAIC.md) slices
E1, E2 and F1.

## Opcodes

All three opcodes are stack-form with no wire operand. Stack columns are
`pop → push`. They were taken from the fused-pair range, so `FUSE0` is now
`0xFF` and `FUSE_PAIRS` has one entry (`RAND_MAX+I2F`).

| Opcode | Hex | Stack | Language call | Meaning |
|---|---:|---|---|---|
| `LIGHT_RADIUS` | `0xFC` | 1 → 0 | `light_radius(rad);` | light radius in Q24.8 radians; default/0 = hard shadow |
| `SHADOW_PCSS` | `0xFD` | 1 → 0 | `shadow_pcss(on);` | opt-in PCSS flag (0/1); runner `--soft-shadows` is the other opt-in |
| `SHADOW_CASTERS` | `0xFE` | 1 → 0 | `shadow_casters(on);` | opt-in all-caster path (0/1); runner `--all-casters` is the other opt-in |

Feature F adds no opcode.

## Limits and constants

Sources: `runtime/src/softshadow.zig` (`N`, `SCALE`, `BLOCKER_TAPS`,
`FILTER_TAPS`, `MAX_SEARCH_Q`, `MAX_FILTER_Q`, `OLD_CASTER_CAP_Q16`,
`ALL_CASTER_CAP_Q16`, `BIAS_Q`), `present.zig` and the tile/bbox code in the
same module.

- Map: fixed 256 × 256. Default window: 16 world units (16 texels per world
  unit). On the `shadow_casters` path the map fits the admitted caster
  bounding box, with a minimum scale of 1 texel per world unit.
- Taps: 16 blocker-search taps plus 16 filtered-compare taps. The default
  16+16 path is unchanged. No 8+8 mode exists.
- Search radius: `clamp(alpha_rad * 32, 1, 12)` texels
  (`MAX_SEARCH_Q = 12 * 65536`).
- Penumbra radius: `clamp(((pd - bd) * alpha_q16) >> 12, 0, 20)` texels
  (`MAX_FILTER_Q = 20 * 65536`).
- Receiver depth bias: `BIAS_Q = 5243` Q16.16 (0.08 world). Blockers use
  strict `map_depth < pd`; the blocker depth is the floor of the sum over
  count. Block blur uses `lit_count / 16` equal weights.
- Caster cap: `4` world units by default (`OLD_CASTER_CAP_Q16`), `32` world
  units on the opt-in path (`ALL_CASTER_CAP_Q16`). Rows past 32 are treated
  as receivers/planes and skipped. Glow rows never cast.
- Receiver rows are marked by drawq token `0xFFFF` and skipped. World label
  glyphs cast only when `label_screen` is off.
- F1 tile mask: 16 × 16 tiles of 16 × 16 texels, dilated 3 × 3 to cover the
  12-texel search reach.
- F1 screen bbox: occupied map texel box expanded by 20 texels, depth at or
  past the nearest caster depth minus 0.25, 3-pixel margin. Blocks are
  32 × 32 pixels.
- Runner flags in `runner.zig` copy these settings into `present.Style`:
  `--soft-shadows`, `--all-casters`, `--softshadow-bench`,
  `--casters-bench`.

## Demos and gates

| Slice | Demo cart | Gate script |
|---|---|---|
| E1 opt-in PCSS | `demo/phys3d_softshadow.lila` | `scripts/test_softshadow.sh` (+ `check_softshadow.py`, `wasm_softshadow_frame.mjs`) |
| E2 all casters | `demo/phys3d_casters.lila` | `scripts/test_casters.sh` (+ `check_casters.py`, `wasm_casters_frame.mjs`) |
| F1 exact cost cut | same two carts | same two gates |

`test_softshadow.sh` pins frames 60 and 120, checks penumbra widths, hard-path
identity, empty-scene floor, interp/AOT C/LLVM/wasm identity and five
sabotage teeth: `--corrupt-softshadow-penumbra`, `--corrupt-softshadow-blocker`,
`--corrupt-tile-cull`, `--corrupt-bbox-cull`, `--corrupt-tap-reuse`.
`test_casters.sh` pins frame 30, checks the wall, mesh, world-label and HUD
facts, tier identity and two teeth: `--corrupt-caster-cap`,
`--corrupt-mesh-radius`. Bench lines print the optimization counters
(`tile_skips`, `bbox_skips`, `tap_reuse`); the checkers require them.
