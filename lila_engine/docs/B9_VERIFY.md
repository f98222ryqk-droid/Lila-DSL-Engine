# B9 — Lane B verification hardening

This slice re-checks Lane B (B1..B8) from outside its own gates and fixes what
the re-check found. It adds one new gate, `scripts/test_B9.sh`.

## Independent re-run (real Chromium WebGPU)

The slice gates run the four WGSL twins through the node `webgpu` module
(Dawn on SwiftShader). B9 runs the same shipped `.wgsl` files in real headless
Chromium (Playwright 1.49.1, Chromium 131) through the page's own
`navigator.gpu`, served over local HTTP (secure context), on the exact case
bytes the Zig probes write.

- Adapter: `vendor=google arch=swiftshader desc="SwiftShader Device (Subzero)"`.
- Launch flags: `--no-sandbox --enable-unsafe-webgpu --use-angle=swiftshader
  --enable-features=Vulkan --enable-unsafe-swiftshader --use-vulkan=swiftshader
  --disable-vulkan-surface --enable-webgpu-developer-features`.
- Harness: `scripts/b_twins_browser.mjs` (local HTTP server, own compute
  pipeline per twin, validation error scope checked, output compared with the
  Zig reference bytes the probes just wrote).

| twin | words | result in Chromium |
|---|---:|---|
| B1 mesh | 3,584 | `diff=0`, 150 of 512 rays hit |
| B2 terrain | 1,024 | `diff=0`, 106 of 512 rays hit |
| B4 PBR | 4,096 | 1,024 samples, `diff=110`, `ulp_max=2` (GPU fuses a*b+c) |
| B5 post-FX | 6,144 | `diff=0` |

These are the same numbers the slice gates print through the node binding, so
the twins hold on a second WebGPU implementation, not only on the one the
gates use.

## Static audit of the B1..B8 gates and runners

- `tools/{modal_mesh,terrain_twin,pbr_twin,postfx_twin}_wgsl.mjs` each compile
  the shipped `.wgsl`, run the compute entry on the probe's `cases.bin`, and
  compare every output word with the probe's `zig.bin`. The Zig probes call the
  shipped Zig law (`modal_mesh.zig`, `pbr_material.zig`, `postfx.zig`); the
  `(b)` sabotage leg of B1/B2/B4/B5 patches that shipped law and requires the
  unchanged twin to disagree, which proves the reference is the shipped law.
- B3, B6 and B7 are Zig-only laws with no WGSL twin. Their probes compute the
  reference separately from the shipped law (B3: collision off vs on, state
  hash; B6: brute-force frame vs culled/batched frame; B7: f64 evaluation of
  the blend definition vs the f32 law).
- B8 re-runs B1..B7, checks golden drift, wasm size with `PARTICLES` on/off
  and that the probe-only laws are not imported by any engine file.

## Defects found and fixed

1. **`test_B1.sh --sabotage` exited 0 when both faults were caught.** AGENTS.md
   3.2 says the sabotage leg must exit non-zero, and B2..B8 do; B1 was left on
   the old convention. Fixed: the leg now exits 1 when both faults are caught
   and 0 when one is missed, and both patched files are restored in an EXIT
   trap. Measured: `bash scripts/test_B1.sh --sabotage` exits 1 with
   `SABOTAGE RESULT: 3 passed, 0 failed`; clean run still exits 0.
2. **`test_B4.sh` accepted any lit count from 900 to 1024.** The probe prints
   `lit=1024`; the gate now requires exactly `lit=1024`.
3. **`tools/pbr_twin_wgsl.mjs` header said "Exits 0 only when diff == 0".**
   The code allows `ULP_MAX = 2` (110 words differ by 1..2 ULP). The header
   now states the real bound.
4. **`probe_skinning.zig` header said the sum-3.0 weights blend
   bit-identically.** The measured check is `approxEqAbs(..., 1e-5)`, so
   `norm_exact=true` means within 1e-5, not bit-identical. The header now says
   what the code measures.

## B9 gate

`bash lila_engine/scripts/test_B9.sh` runs the Playwright preflight (loud
failure if Playwright/Chromium/libs are missing), the four Zig probes, then
`scripts/b_twins_browser.mjs`, and checks the measured table above, the
SwiftShader adapter and the harness summary line.

- Clean run: **7 passed, 0 failed**, exit 0.
- `--sabotage`: corrupts the GGX alpha only in a temp copy (`a2 -> a2 * 1.001`),
  proves the patch landed, and requires the browser leg to fail. Measured:
  `b4 diff=2925 ulp_max=14129`, browser leg exit 1; the sabotage leg exits 1
  (AGENTS.md 3.2).

After the fixes: `test_B1.sh` clean 1/0, `test_B4.sh` clean 6/0,
`test_B7.sh` clean 8/0; the B8 battery stays green.

## What is not verified

- The Chromium adapter is SwiftShader (software Vulkan on CPU). A hardware GPU
  run is still not verified, and the pinned numbers are for this software stack.
- Only Chromium was run; Firefox and Safari WebGPU are not verified.
- B3, B6 and B7 have no WGSL twin, so they have no browser leg; their parity
  arguments rest on the Zig probes above.
- B7's f64 reference lives in the same probe source as the f32 comparison; it
  is a separate formula over separate arithmetic, not a second implementation
  written by someone else.
