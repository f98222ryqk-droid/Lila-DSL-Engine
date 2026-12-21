# Lights (Slice 12a-1: point lights on analytic sphere and box)

## Row and caps

LILA form: `drawq(#slot, light, kind, x, y, z, falloff, intensity, rgba);`
- `kind` must be 0 (point). Any other value gives `E_LIGHT_BAD_KIND`; spot lights are not implemented yet.
- Caps: 16 point lights. A 17th point light gives `E_LIGHT_OVER_CAP`.
- `falloff` must be greater than zero. Zero or negative gives `E_LIGHT_BAD_FALLOFF`.
- `x, y, z`, `falloff`, `intensity` are Q24.8 fixed. Q24.8 has 24 integer bits and 8 fraction bits; 1.0 is stored as 256.
- `rgba` is the colour at 8-bit channel precision. The sentinel colour is Q24.8 with raw channel = channel << 8, so the high 8 bits are the quantised value.
- Row: drawq row64 kind 8, flags `0x82`. `p0=falloff`, `p1=intensity`, `p2=kind`, `p3=0`; `cx/cy/cz` are the light position; `r=0`. Light rows live in the drawq plane outside hashed `c.mem`.

## Point law

For hit point P, normal n, unit direction L from P to the light at distance d, falloff exponent e, and intensity I:

`contribution = (I / max(1, d^e)) * max(0, dot(n, L))`

Direction, distance, dot product and the `d^e` input are computed in f32, then converted to Q24.8 integers (Q24.8 = raw/256). The denominator is rounded to Q24.8, attenuation is `inten_q * 256 / max(256, denom_q)`, the normal term is Q24.8, and the light sum is an integer sum over the point lights. The final colour add is integer `base * light_q24_8 / 256`, clamped to 255. Ambient stays as it was.

## Knob and paths

`LIGHTS` in `runtime/src/engine_config.zig` (profile `P_lights`), default off. With it off the light code is compiled out.

The light sum applies to analytic sphere and analytic box rows, the oriented box row, the baked triangle mesh path and the terrain path. The oriented box test uses the oriented box form with zero rotation; mesh normals come from the baked f32 normals and terrain normals from the analytic per-cell normal, converted to Q24.8 with the same rounding in `lightSum`.

## Numbers

- Fixture `tests/lights/box_sphere.lila`: 128x96, sphere at (-2,1.5,4), box at (2,1.5,4), point light at (-2,4,2) falloff 1.0, intensity 2.0, colour white.
- Unlit probes: sphere (54,41) `(255,48,48)`, box (73,41) `(43,187,57)`, far (2,88) `(16,18,24)`, background (2,2) `(16,18,24)`.
- Lit probes: sphere `(255,53,53)`, box `(47,205,62)`; far probe and background unchanged.
- `tests/lights/overcap.lila`, `bad_kind.lila`, `bad_falloff.lila` trip `E_LIGHT_OVER_CAP`, `E_LIGHT_BAD_KIND`, `E_LIGHT_BAD_FALLOFF`.
- Wasm size: `LIGHTS` off 1,079,339 B (sha256 `bf4d3e0c53425e1b04ee0453d3638d52135e9709df0cae457c16015eb44c4be8`); `LIGHTS` on 1,079,339 B. The light sum lives in the native CPU raycast `modal_mesh.zig`; the Wasm module has no pixel renderer, so the knob does not change Wasm size.
- Mixed-scene frame time (`tests/lights/box_sphere.lila`, 128x96, 1 frame, 7 runs wall time): `LIGHTS` off median 39.54 ms, spread 30.46 ms (min 37.22, max 67.68); `LIGHTS` on median 40.60 ms, spread 8.30 ms (min 34.78, max 43.08). No speedup claim.
- Paths fixture `tests/lights/paths.lila`: oriented box probe (73,41) `(43,187,57)` -> `(55,241,73)`, mesh probe (55,55) `(40,80,214)` -> `(45,91,245)`, terrain probe (73,54) `(185,172,53)` -> `(223,207,63)`; far probe (2,88) unchanged.
- Per-path Wasm size (`LIGHTS` off / on): oriented box 1,079,339 B / 1,079,339 B; mesh 1,079,339 B / 1,079,339 B; terrain 1,079,339 B / 1,079,339 B. All three light sums live in the native CPU raycast `modal_mesh.zig`; the Wasm module has no pixel renderer, so these sizes equal the existing Web module size.
- Mixed-scene frame time with lights on (`tests/lights/paths.lila`, 128x96, 1 frame, 7 runs wall time): median 44.87 ms, spread 10.59 ms (min 42.67, max 53.26). No speedup claim.
- Gate: `scripts/test_lights.sh` and `scripts/test_lights_paths.sh`.

## Spot light data (Slice 12a-3a)

Spot rows use the `DRAWQ_SPOT` opcode (0xFE0C) with a 2-byte escape. The row fits the fixed width: `cx,cy,cz` hold position, `qx,qy,qz` hold the unit aim (normalised at build time in fixed point with integer square root), `r` holds range, `rgba` holds colour Q24.8, `p0` inner cosine Q24.8, `p1` outer cosine Q24.8, `p2` falloff Q24.8, `p3` intensity Q24.8, and flags are 0x83. Source form: `drawq(#slot, light, 1, x, y, z, ax, ay, az, range, inner, outer, falloff, intensity, rgba)`. Spot rows have a separate cap of 8 (`E_LIGHT_OVER_CAP`), independent of the 16 point cap. `E_LIGHT_BAD_CONE` fires when inner is not greater than outer, the aim vector is zero, or a cone cosine is outside [-1,1].

## Spot shading (Slice 12a-3b)

One fixed-point cone function is used once inside `lightSum` in `runtime/src/modal_mesh.zig`: `cone = smoothstep(cos_outer, cos_inner, cos_theta)` in Q12 (12 fraction bits). `cos_theta = dot(normal_q12, aim_q12) >> 12`, where the surface normal and stored unit aim are converted to Q12; inner and outer cosines are Q24.8 and scale to Q12 by 16. If `cos_theta <= cos_outer` the cone is 0; at or above `cos_inner` it is 4096. Between them `t = (cos_theta - cos_outer) * 4096 / (cos_inner - cos_outer)`, `s = t*t*(3*4096 - 2*t) / 4096^2`, clamped to [0, 4096]. A value below zero after rounding is clamped to zero. The spot term is the point term multiplied by the cone: `att_q = intensity_q8*256/max(256,denom_q8)`, `base_q = att_q*ndl_q8/256`, then `base_q*cone_q12/4096`, clamped at zero, added inside the same `lightSum` loop. All five paths use that loop.

- Spot probes `tests/lights/spot_probes.lila` (128x96, aim `(0,0,-1)`, inner 0.8, outer 0.5, intensity 8, falloff 2): inside `(49,41)` base `(43,187,57)` -> `(74,255,98)`; mid `(64,41)` base `(43,187,57)` -> `(54,238,72)` (+11 red, between 0 and inside +31); outside `(74,41)` stays exactly `(43,187,57)`.
- Sabotage drops the cone term (`cone_q = 0`); it compiles, and inside `(49,41)` equals outside `(74,41)` at `(43,187,57)`.
- Four runtimes agree on the unlit spot data hash `0x9E52F9B87E247414`.
- Frame time (`tests/lights/spot_probes.lila`, 128x96, 1 frame, 7 runs wall time): `LIGHTS` off median 21.38 ms, spread 0.81 ms; `LIGHTS` on median 21.00 ms, spread 1.06 ms. No speedup claim.
- Direct spot probes on `tests/lights/spot_paths.lila`: sphere `(54,41)` `(255,48,48)` -> `(255,50,50)`; unrotated box `(73,41)` `(43,187,57)` -> `(47,207,63)`; mesh `(55,55)` `(40,80,214)` -> `(41,82,220)`; terrain `(73,54)` `(185,172,53)` -> `(195,181,55)`.
- Wasm size `LIGHTS` off / on: 1,079,339 B / 1,079,339 B (sha256 `bf4d3e0c…4be8`).
## Sun light (Slice 12b-1)

Sun row uses `DRAWQ_SUN` (0xFE0D, two-byte escape) with flags 0x84. Source form: `drawq(#slot, light, 2, ax, ay, az, intensity, rgba)`. Stored fields: `qx,qy,qz` hold the unit aim normalised at build time with fixed-point integer square root, `p0` holds intensity Q24.8, and `rgba` holds colour Q24.8. Cap is 1 sun; a second sun trips `E_LIGHT_OVER_CAP`. Zero aim trips `E_LIGHT_BAD_CONE`.

Law, one `sunTerm` function inside the same `lightSum`: `intensity * max(0, dot(normal, -aim))`, with no distance term. In fixed point, normal and aim convert to Q12, `d = -(nx*ax + ny*ay + nz*az) >> 12`, `ndl_q12 = clamp(d, 0, 4096)`, and the term is `intensity_q8 * ndl_q12 / 4096` truncated toward zero, clamped at zero. The same `lightSum` loop serves all five paths.

- `tests/lights/sun_probes.lila` (128x96, aim `(1,0,0)`, intensity 0.25): lit face `(50,41)` base `(255,48,48)` -> `(255,57,57)`; away face `(56,41)` stays `(255,48,48)`; grazing box face `(73,41)` stays `(43,187,57)` because its Q12 dot is exactly 0 and `max(0, dot)` clamps it to zero.
- Sabotage replaces the sun term with 0; it compiles and lit face `(50,41)` equals unlit `(255,48,48)`.
- Four runtimes agree on the sun state hash `0x65756900D7155555`.
- Frame time (`tests/lights/sun_probes.lila`, 128x96, 1 frame, 7 runs wall time, alone): `LIGHTS` off median 36.55 ms, spread 6.04 ms (min 35.73, max 41.76); `LIGHTS` on median 41.13 ms, spread 22.86 ms (min 35.03, max 57.89). The median move is smaller than the spread; no speedup claim.

## Sun shadow map (Slice 12b-2)

One fixed 256x256 depth map for the single sun. Buffer: `shadow_depth: [256*256]u16`, 131072 bytes, static global in `runtime/src/modal_mesh.zig`, outside `c.mem` and outside the hashed 2 MB image. No SimArena allocation, so no golden gameplay hash changes.

- Orthographic box constants in one place (`modal_mesh.zig`): center `(0, 1.5, 4)` and half extent `8.0` on each light-space axis. The box comes from the demo lights fixtures (spheres and boxes around `z=4`, boxes at `x=-3..3`, terrain near `z=1.5..4.7`).
- Raster pass writes the same geometry rows the light sum sees: unrotated box, sphere, oriented box, mesh and terrain. Depth is integer Q8.8 (256 units per world unit) in `u16`; depth bias is 32 units (0.125 world units).
- Compare law in `inSunShadow`: a point is shadowed when its depth is greater than stored depth plus bias. Stored depth closer to the sun wins the depth test. When shadowed, `sunTerm` returns 0; when lit, the existing sun law is unchanged.
- Knob `SUN_SHADOW` defaults to false. With it off, every 12b-1 number reproduces exactly.
- Fixture `tests/lights/shadow_probes.lila`: shadowed point `(69,41)` `(255,68,68)` -> `(255,48,48)`; lit point `(50,41)` stays `(255,68,68)`; unlit point `(77,41)` stays `(255,48,48)`. Sabotage makes `inSunShadow` always return false; it compiles and shadowed `(69,41)` equals lit `(50,41)`.
- Four runtimes agree on state hash `0x95BF0E3CE4839713` at tick 1.

Still missing: cascades, soft shadows (PCF is a 1-texel nearest compare), and shadows from spot or point lights.

Point and spot shadows: not implemented.
Cascaded shadow maps: not implemented yet.
Sun shadows: one 256x256 hard shadow map; no cascades.


## Sun cascades (Slice 12b-3)

Three cascades, no more. Each cascade is its own static 256x256 `u16` Q8.8 depth map in `cascade_depth: [3][256*256]u16` in `runtime/src/modal_mesh.zig`: 3 x 131,072 = **393,216 bytes**, outside `c.mem` and outside the hashed 2 MB image. The 12b-2 single map (`shadow_depth`, 131,072 bytes) still exists for `SUN_SHADOW` on with `SUN_CASCADES` off.

- Split rule: uniform fixed 16 m per cascade. Cascade 0 covers camera view depth [0, 16), cascade 1 [16, 32), cascade 2 [32, 48]. Split constants are integer Q8.8 values (`16*256`, `32*256`, `48*256`); the compare is integer, with no f32 split math in the hashed path.
- Selection: `cascadeFor` computes camera view depth `(hp.z - cam.z) * 256` as an integer. Ties: an exact split value goes to the farther cascade because the compare uses `<`: depth 16.0 m selects cascade 1, depth 32.0 m selects cascade 2. This is stable.
- Boxes: all three are light-space ortho boxes centered `(0, 1.5, 0)`. Half extents match the splits: cascade 0 half 16.0, cascade 1 half 32.0, cascade 2 half 48.0. Per-cascade bias stays **32 Q8.8 units (0.125 world units)** for all three; the compare direction is unchanged: shadowed when `dep > stored + 32`.
- `sunTerm` returns 0 when the selected cascade says shadowed; otherwise the existing unshadowed sun law is unchanged. With `SUN_SHADOW` on and `SUN_CASCADES` off, every 12b-2 number reproduces exactly. `SUN_CASCADES` defaults to false.
- Native-only statement: the shadow path lives only in the native CPU raycast in `modal_mesh.zig`. Wasm does not include it, so knob on/off does not move the Wasm size (delta 0 bytes).
- Far-occluder proof (`tests/lights/cascade_probes.lila`, camera z=-10): near point `(69,37)` stays shadowed `(255,48,48)`; far point `(70,60)` at world z=22 (view depth 32, cascade 2 by tie rule) goes from unshadowed `(255,56,56)` in the 12b-2 single map to shadowed `(255,48,48)` with cascades; lit point `(50,37)` stays `(255,68,68)`; boundary point `(69,48)` stays `(255,48,48)` when the camera moves from z=-10 to z=-9 (depth 16 -> 17, cascade 0 -> 1). Forcing every point into cascade 0 removes the far shadow: `(70,60)` returns to `(255,56,56)`.
- Far-occluder probe coverage: unrotated box and sphere have far-occluder probes in the fixture. Oriented box, mesh and terrain do not have separate far-occluder probes in this gate; their cascade raster path is the same triangle pass and is covered by the single-map gate and the existing path gates.
- Four runtimes agree on state hash `0x48727346C5704A57` at tick 1.

Still missing: soft shadows (PCF is a 1-texel nearest compare), shadows from spot or point lights, and cascade stabilization under camera rotation (boxes are fixed in world space; there is no texel snapping or rotation-stable cascade fit).

Sun cascades: three 256x256 hard maps, fixed 16 m splits, default off.

## 2D lights (Slice 13a)

2D lights only; no tile map, no particles, no normal maps. There are no surface normals in 2D. Law: light colour times scalar falloff times sprite colour.

- Encoding: a stated 2D flag on the existing `DRAWQ_LIGHT` row. `lkind` = 3. Source form: `drawq(#slot, light, 3, x, y, radius, intensity, rgba);`. `x, y, radius, intensity` are Q24.8 fixed; `rgba` is colour `0xRRGGBBAA` (8-bit channels, same as 3D lights). The bridge (`lila_drawq_light`) records the light in `drawlist.zig` static storage (`lights2d[16]`, 16 x 20 = 320 bytes, outside `c.mem` and hashed state). No new opcode.
- Cap: 16 2D lights per frame. A 17th gives `E_LIGHT_OVER_CAP` ("more than 16 2D lights"). Zero radius gives `E_LIGHT_BAD_FALLOFF`.
- Integer law, Q12 fixed point in `drawlist.applyLight2D`: for pixel `(px,py)`, `dx = (px<<8)+128 - lx`, `dy = (py<<8)+128 - ly`, `r2 = dx*dx + dy*dy` (Q16.16). Outside or on the radius (`r2 >= radius*radius`) the light contributes 0, so the pixel is byte-identical to today. Inside: `denom = max(256, (r2 + 128) >> 8)` (round-to-nearest Q8.8 distance squared), `att_q12 = trunc(intensity_q24_8 * 4096 / denom)`. This is the 3D point-law form with exponent 2, in Q12. Per light, `term_ch = (light_channel * att_q12) >> 12` (truncated), summed over lights in record order. Final channel: `sprite_ch + ((sprite_ch * min(sum_term, 255)) >> 8)`, clamped to 255. Alpha is unchanged. Rounding order: distance square, denominator round, multiply/divide truncate, term shift truncate, sum, apply shift truncate, clamp.
- Per-pixel, not per-sprite: the Mosaic 2D present overlay in `runtime/src/runner.zig` applies `drawlist.applyLight2D(x, y, colr)` at each covered pixel. `drawlist.zig` records the lights, `render.zig` emits the sprite stream. Outside every light radius the sprite bytes are unchanged. Lights are presentation only; no golden gameplay hash changes.
- Knob `LIGHTS_2D` defaults to false. With it off, every current pixel and number reproduces exactly.
- Probes `tests/lights/light2d_probes.lila` (128x96, sprite colour `(128,128,255)`): centred sprite `(32,24)` goes `(128,128,255)` -> `(255,255,255)`; same sprite outside radius `(100,24)` stays `(128,128,255)`; big sprite spanning the radius edge has inside-edge `(32,76)` `(128,128,255)` -> `(141,141,255)` and outside-edge `(32,82)` stays `(128,128,255)`, proving a soft edge inside one sprite. Sabotage zeroes `applyLight2D` (compiles; deletes orphaned bindings) so lit `(32,24)` and `(32,76)` equal unlit `(128,128,255)`. Assert landed before run.
- Four runtimes agree on state hash `0xFD45DEB2429DB956` at tick 1.
- Wasm: this 2D light path is native-presenter only. Wasm does not run the sprite overlay or `applyLight2D`, so the knob does not change Wasm; no Wasm pixel claim is made.

Still missing: tile maps, particles, normal maps, 2D shadows, and Wasm rendering of 2D light pixels.

2D lights: DRAWQ_LIGHT flag lkind=3, cap 16, Q12 falloff, default off.
