# B10 — second-driver gate on Mesa lavapipe 25

The B1/B2/B4/B5 slice gates run the four Lane B WGSL twins (B1 mesh, B2
terrain, B4 PBR, B5 post-FX) on SwiftShader, the software Vulkan driver inside
Chromium, through the node `webgpu` binding (Dawn). B9 then ran the same twins
in real headless Chromium WebGPU, which is also SwiftShader.

B10 runs the same four shipped `.wgsl` files on a **second Vulkan driver**:
Mesa **lavapipe 25** (llvmpipe on LLVM 15), again through the node `webgpu`
binding. Its job is to show which numbers are properties of the twin law and
which are properties of SwiftShader's shader compiler.

The old gates are untouched: `test_B1.sh`, `test_B4.sh`, `test_B5.sh`, `test_B9.sh`
keep every pin and tolerance exactly as they were. B10 is a separate gate,
`scripts/test_B10.sh`.

## Installation and commands

The host image has no Vulkan driver of its own. `scripts/install_lavapipe.sh`
downloads Debian packages and extracts them into `lila_engine/build/lavapipe`
(no system package manager, idempotent):

- `mesa-vulkan-drivers_25.0.7-2~bpo12+1_amd64.deb` (bookworm-backports) ->
  `build/lavapipe/mesa25` (holds `libvulkan_lvp.so`)
- `bookworm` deps -> `build/lavapipe/deps`: `libllvm15` 15.0.6-4+b1, `libexpat1`,
  `libwayland-client0`, `libx11-6`, `libx11-xcb1`, `libxcb-dri3-0`,
  `libxcb-present0`, `libxcb-randr0`, `libxcb-shm0`, `libxcb-sync1`,
  `libxcb-xfixes0`, `libxcb1`, `libxshmfence1`, `libz3-4`, `libzstd1`
- writes `build/lavapipe/lvp25_icd.json` pointing at the extracted
  `libvulkan_lvp.so` (api_version 1.4.0)

The Chromium shared libraries and the `libvulkan.so.1` loader come from the
existing Playwright preflight (`scripts/preflight_playwright.sh`).

The manual run (what `test_B10.sh` does):

```sh
cd lila_engine
bash scripts/install_lavapipe.sh
D=$PWD/build/lavapipe
CR=$(node -e "const p=require('$PWD/build/playwright/node_modules/playwright');console.log(require('node:path').dirname(p.chromium.executablePath()))")
LD_LIBRARY_PATH="$D/mesa25/usr/lib/x86_64-linux-gnu:$D/deps/usr/lib/x86_64-linux-gnu:$CR:build/playwright/libs/usr/lib/x86_64-linux-gnu:build/playwright/libs/lib/x86_64-linux-gnu" \
VK_ICD_FILENAMES=$D/lvp25_icd.json \
node scripts/b_twins_lavapipe.mjs
```

Adapter reported by Dawn:

```
vendor=mesa arch=software device=llvmpipe-llvm-15-0-6-256-bits-
desc=llvmpipe: Mesa 25.0.7-2~bpo12+1 (LLVM 15.0.6) 0.0.1
```

## Measured numbers on both drivers

Same shipped shaders, same case bytes (`build/<twin>/cases.bin`), same Zig
reference bytes (`build/<twin>/zig.bin`) from `probe_mesh_twin.zig`,
`probe_terrain_twin.zig`, `probe_pbr_twin.zig`, `probe_postfx_twin.zig`.

| twin | words | SwiftShader (node, slice gate) | SwiftShader (Chromium, B9) | Mesa lavapipe 25 (B10) |
|---|---:|---|---|---|
| B1 mesh | 3,584 | `diff=0`, 150 hits (pinned) | `diff=0`, 150 hits | `diff=70`, strict words exact, `ulp_max=2`, 150 hits |
| B2 terrain | 1,024 | `diff=0`, 106 hits (pinned) | `diff=0`, 106 hits | `diff=0`, 106 hits |
| B4 PBR | 4,096 | `diff=110`, `ulp_max=2` (gate bound) | `diff=110`, `ulp_max=2` | `diff=411`, `ulp_max=84`, `rel_max=5.139e-6`, `abs_max=1.240e-5` |
| B5 post-FX | 6,144 | `diff=0` (pinned) | `diff=0` | `diff=0` |

B1 detail on lavapipe: the 70 differing words are all the `acc.x` normal word
(word 2 of each 7-word ray); hit flag, `t` bits, colour word and the other
normal/shade words are bit-identical. The 150 ray hits are identical.

B4 detail on lavapipe: of 4,096 f32 words, 411 differ. ULP histogram:
<= 2 ULP: 274, 3..8: 103, 9..32: 25, 33..128: 9. Worst absolute error
1.240e-5, worst relative error 5.139e-6.

Output hashes (FNV-1a over the output u32 words), identical across repeated
runs on lavapipe:

| twin | lavapipe hash |
|---|---|
| B1 mesh | `0x88BB11A8571A3334` |
| B2 terrain | `0x53BAC6B07E3311BD` |
| B4 PBR | `0xC9BEEA3BBFF54A14` |
| B5 post-FX | `0x9420DDE60E05DDF4` (same as the SwiftShader B5 hash) |

## Why the "bit for bit" claims were wrong, and the fix

`runtime/src/pbr_material.wgsl` and `runtime/src/pbr_material.zig` claimed the
WGSL twin reproduces the Zig bits exactly. Measured: SwiftShader is within
1..2 ULP (110 of 4,096 words differ), and lavapipe differs by up to 84 ULP /
5.1e-6 relative. Exact bit equality is a property of the driver's shader
compiler (its fusion and rounding choices), not of the twin law. Both headers
now state the measured bounds and point here.

## Driver-independent tolerances for the new gate

Chosen from the measured lavapipe numbers, with margin, and implemented in
`scripts/b_twins_lavapipe.mjs` and `scripts/test_B10.sh`:

| twin | tolerance in B10 | measured lavapipe | margin |
|---|---|---|---|
| B1 mesh | hit flag, `t`, colour exact; hits == 150; f32 words <= 8 ULP | 0 strict diffs, 2 ULP | 4x on ULP |
| B2 terrain | all words exact; hits == 106 | diff 0 | exact |
| B4 PBR | every f32 word <= 512 ULP **and** relative error <= 1e-4 | 84 ULP, 5.139e-6 | 6x ULP, 19x relative |
| B5 post-FX | all pixels exact | diff 0 | exact |

Reasoning:

- B1's semantic outputs (hit, `t`, colour) are exact on both drivers; only the
  normal sum's `x` word moves by 2 ULP, so the gate keeps the semantic words
  exact and bounds the f32 words at 4x the measured worst case.
- B2 and B5 are integer/packed outputs (hit plus `t`, packed pixels) and are
  exact on both drivers; the gate requires exactness there too.
- B4 is a chain of f32 divisions, square roots and dot products; drivers differ
  in FMA fusion and reciprocal/sqrt rounding, so a ULP bound alone is a poor
  measure across magnitudes. The gate requires both a worst-case ULP bound
  (512, 6x measured 84) and a relative error bound (1e-4, about 19x measured
  5.1e-6). Relative error is the quantity a renderer cares about; the ULP bound
  stops a tiny-magnitude word from hiding a large ULP jump.

These bounds are for the B10 gate only. They do not change any old gate
assertion, and no pinned constant was edited.

## Sabotage leg

`bash lila_engine/scripts/test_B10.sh --sabotage` copies `pbr_material.wgsl`
to `build/b10/pbr_sab.wgsl`, patches the GGX alpha (`a2 -> a2 * 1.001`), proves
the patch landed with a grep, and runs the lavapipe leg with that copy. Per
AGENTS.md 3.2 the sabotage leg exits NON-ZERO when the fault is caught.

Measured: `b4 diff=2920 ulp_max=14131 rel_max=1.147e-3 abs_max=3.174e-3
ok=false`, the other three twins stay `ok=true`, runner exit 1, sabotage leg
exit 1.

## Run-to-run repeatability

`test_B10.sh` runs the lavapipe leg twice and requires the four per-twin lines
(diff, ULP, hashes) to be identical. Two runs matched bit for bit; the hashes
above are the same on both runs and across repeated invocations on the same
machine.

## Chromium could not use lavapipe

The second driver was tried in headless Chromium's WebGPU first. Chromium's
ANGLE picks lavapipe for compositing and then fails
(`samplerYcbcrConversion is not supported`, Skia loop); forcing ANGLE onto
SwiftShader left Dawn with no adapter in the page. So the second-driver leg
runs through the node `webgpu` (Dawn) binding only, the same binding the slice
gates use, with `VK_ICD_FILENAMES` pointing at lavapipe.

## What is not verified

- No real hardware GPU on this machine: no Apple, NVIDIA, AMD or Intel GPU run.
  lavapipe is a second software driver (Mesa llvmpipe on LLVM 15), not hardware.
- One lavapipe build only: Mesa 25.0.7-2~bpo12+1 with LLVM 15.0.6.
- B3, B6 and B7 are Zig-only laws with no WGSL twin, so they have no
  second-driver leg.
- No timing or performance measurement.
- Windows/macOS drivers not tested.
