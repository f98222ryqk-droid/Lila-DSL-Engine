# B5 — post-FX bloom veil + ACES tonemap WGSL twin

`runtime/src/postfx.zig` is the reference post-FX law. `runtime/src/postfx.wgsl`
is the twin. `runtime/src/probe_postfx_twin.zig` shades a 96 x 64 frame (6,144
pixels) through the reference; `tools/postfx_twin_wgsl.mjs` runs the twin on the
same bytes on a real WebGPU device (Dawn on SwiftShader) and compares every RGBA
pixel word.

## The law (same order as the tail of `present.frame`)

Per pixel: HDR rgb + bloom veil rgb in, RGBA bytes out.

1. Bloom veil add: `c += veil`.
2. Saturation (if != 1): `lum = 0.2126 r + 0.7152 g + 0.0722 b`;
   `c = lum + (c - lum) * saturation`.
3. Contrast (if != 1): `c = (c - 0.18) * contrast + 0.18`.
4. Vignette (if > 0): `nx = 2 (x + 0.5) / w - 1`, same for y;
   `d2 = 0.5 (nx^2 + ny^2)`; `c *= 1 - vignette * d2`.
5. Byte: `v = c * exposure`; Narkowicz ACES `v = min(max(v(2.51 v + 0.03) /
   (v(2.43 v + 0.59) + 0.14), 0), 1)` via the shipped `present.tonemap`;
   `q = v * 255`; `q += bayer4(x, y)` from the shipped `present.bayer4`;
   clamp to [0, 255]; `floor(q + 0.5)`; alpha 255.

The Bayer table is written out once in the WGSL file with the same
`(m + 0.5) / 16 - 0.5` values `present.zig` builds at comptime.

## Parity (`scripts/test_B5.sh`, clean run exit 0)

- Zig reference: `pixels=6144 words=6144 lit=6144 hash=0x9420DDE60E05DDF4`.
- WGSL twin: `diff=0 pixels=6144 hash=0x9420DDE60E05DDF4`.
- 6,144 of 6,144 pixels identical (frame hash parity). The 8-bit quantize
  absorbs the 1 ULP f32 differences of the GPU (the honeycomb fma contraction
  measured in B4).

## Sabotage (`--sabotage`, exit 1)

- (a) twin ACES numerator `2.51 -> 2.61`: all 6,144 pixels differ.
- (b) shipped Zig contrast pivot `0.18 -> 0.1801`: 6 pixels flip (the frame
  hash stays the same, the pixel compare catches it).
Both faults are proven landed by grep before acceptance; the shipped file is
restored in an EXIT trap.

## NOT done / not verified

- The bloom veil itself is an input here (computed by `present.zig`'s halo
  kernels), this slice twins the post pass that consumes it.
- No texture or frame-buffer path: pixels come from a deterministic case grid.
- Single Style preset (exposure 1.22, saturation 1.24, contrast 1.10, vignette
  0.34, tonemap and dither on); no toggled-off leg in this gate.
- No ARM64 or discrete-GPU leg, no timing claim.
