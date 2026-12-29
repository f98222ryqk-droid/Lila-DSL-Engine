# B4 — full GGX specular + IBL material law and its WGSL twin

`runtime/src/pbr_material.zig` is the reference law. `runtime/src/pbr_material.wgsl`
is the twin. `runtime/src/probe_pbr_twin.zig` drives the reference over 1,024
deterministic samples; `tools/pbr_twin_wgsl.mjs` runs the twin on the same bytes
on a real WebGPU device (Dawn on SwiftShader) and compares every word.

## The law (closed form, integer-free, no pow, no tables)

Inputs per sample (24 f32):
`N, V, L, albedo, metallic, sky, ground, roughness, light`.

- `a = roughness^2`, `a2 = a^2`.
- Half vector `H = normalize(V + L)`.
- **GGX / Trowbridge-Reitz** `D = a2 / (pi * ((N·H)^2 (a2 - 1) + 1)^2)`.
- **Smith height-correlated masking** one leg per direction:
  `G1(x) = 2 (N·x) / ((N·x) + sqrt(a2 + (1 - a2)(N·x)^2))`, `G = G1(V) G1(L)`.
- **Schlick quintic Fresnel** `F = F0 + (1 - F0)(1 - V·H)^5` (three multiplies,
  no `pow`), `F0 = 0.04 + (albedo - 0.04) * metallic`.
- Direct: `(kD * albedo / pi + D G F / (4 (N·V)(N·L))) * (N·L) * light`,
  `kD = (1 - F)(1 - metallic)`.
- **IBL (split-sum, hemisphere environment)**: the irradiance runs along `N` and
  the specular environment along `R = 2 (N·V) N - V`, both `mix(ground, sky, y*0.5+0.5)`;
  diffuse `kD * albedo * irradiance`, specular `env * (F0 + (max(1 - rough, F0) - F0)(1 - N·V)^5)`.
- Output: linear RGB. No clamp, no tone map (that tail is `present.zig`).

## Parity

`scripts/test_B4.sh` (clean run, exit 0):

- Zig reference: `cases=1024 words=4096 lit=1024 hash=0x2C04BFC1AA4D1558`.
- WGSL twin: `ulp_max=2 ulp_words=110 words=4096 samples=1024 hash=0x2A9C41CEBA676163`.
- 1,024 samples x 4 words = 4,096 words. **110 words differ by 1 or 2 ULP**
  (93 by 1 ULP, 17 by 2 ULP). The twin is not bit-identical here: the GPU fuses
  `a*b + c` into one rounding, the Zig reference rounds the multiply and the add
  separately. 2 ULP at 1.0 is 6 x 10^-7; one 8-bit code is 1/255, about 65,000
  ULP. The gate fails on any word above 2 ULP.

## Sabotage (`--sabotage`, exit 1)

- (a) twin GGX alpha nudged (`a2 = a * a * 1.001`): `ulp_max=14129`,
  2,925 words move, gate fails.
- (b) shipped Zig law IBL irradiance nudged (`irr * 0.999`): the rebuilt probe
  moves, the unchanged twin disagrees, `ulp_max=14541`, 3,070 words move.
Both faults are proven landed by a grep of the patched line before the result is
accepted; the shipped file is restored in an EXIT trap.

## NOT done / not verified

- No integration into `present.frame` yet: the law is a reference + twin pair,
  not wired into the CPU present path or the emitter.
- No texture sampling (no albedo/normal/roughness maps), no environment probe or
  prefiltered mip chain: the IBL is the closed-form hemisphere of the style block.
- Not bit-identical (2 ULP bound above). No ARM64 or discrete-GPU leg.
- Not tested in a shipping cart; no frame timing claim.
