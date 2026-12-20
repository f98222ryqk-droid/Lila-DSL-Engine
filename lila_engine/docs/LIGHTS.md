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
- Wasm size: `LIGHTS` off 1,076,914 B (sha256 `b7438724…00e283b`); `LIGHTS` on 1,076,914 B. The light sum lives in the native CPU raycast `modal_mesh.zig`; the Wasm module has no pixel renderer, so the knob does not change Wasm size.
- Mixed-scene frame time (`tests/lights/box_sphere.lila`, 128x96, 1 frame, 7 runs wall time): `LIGHTS` off median 39.54 ms, spread 30.46 ms (min 37.22, max 67.68); `LIGHTS` on median 40.60 ms, spread 8.30 ms (min 34.78, max 43.08). No speedup claim.
- Paths fixture `tests/lights/paths.lila`: oriented box probe (73,41) `(43,187,57)` -> `(55,241,73)`, mesh probe (55,55) `(40,80,214)` -> `(45,91,245)`, terrain probe (73,54) `(185,172,53)` -> `(223,207,63)`; far probe (2,88) unchanged.
- Per-path Wasm size (`LIGHTS` off / on): oriented box 1,076,914 B / 1,076,914 B; mesh 1,076,914 B / 1,076,914 B; terrain 1,076,914 B / 1,076,914 B. All three light sums live in the native CPU raycast `modal_mesh.zig`; the Wasm module has no pixel renderer, so these sizes equal the existing Web module size.
- Mixed-scene frame time with lights on (`tests/lights/paths.lila`, 128x96, 1 frame, 7 runs wall time): median 44.87 ms, spread 10.59 ms (min 42.67, max 53.26). No speedup claim.
- Gate: `scripts/test_lights.sh` and `scripts/test_lights_paths.sh`.

Spot lights: not implemented yet.
Point and spot shadows: not implemented.
Cascaded shadow maps: not implemented yet.
