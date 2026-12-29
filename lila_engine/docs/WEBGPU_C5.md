# C5 — native browser WebGPU backend leg and WebGL2 parity

## Native rendering backend today (before C5)

- **WGSL shaders in the tree:** `lila_engine/runtime/src/display_epilogue.wgsl`,
  `modal_mesh_twin.wgsl`, `modal_mesh_terrain.wgsl`, `pbr_material.wgsl`,
  `postfx.wgsl`; generated renderers under
  `lila_engine/build/render_gate/**/generated_renderer.wgsl`; and the embedded
  WGSL shader strings in `lila_engine/hosting/examples/wgpu_host/src/main.rs`.
- **Native WebGPU renderer:** `lila_engine/hosting/examples/wgpu_host/` is a
  Rust crate (`lila_wgpu_host`) built on wgpu 30 with the `vulkan` and `wgsl`
  features. `src/main.rs` (9,122 lines) holds the real native host and its
  `--probe`, `--probe-pak`, `--probe-mosaic`, `--determinism`, etc. legs.
  `verify_gpu.sh` is its 12-leg gate. It needs a Vulkan ICD. On this machine
  `~/tools/lavapipe`, `/usr/share/vulkan/icd.d`, `/usr/local/share/vulkan/icd.d`
  and a built `target/release/lila_wgpu_host` were all absent, so
  `verify_gpu.sh` exits 3 SKIP and the native wgpu host did not run in C5.
- **Browser renderer today:** `lila_engine/web/editor.html` uses WebGL2
  (`glInit`, `renderStreamGL`) and GLSL shaders for the 14-byte stream. The
  3D pak viewport also uses its own WebGL2 context. There was no
  `navigator.gpu` WebGPU path in `web/` before C5.
- **How a cart selects WebGL vs WebGPU:** it does not. The host selects the
  backend; carts and the stream carry no backend field. The editor normally
  starts WebGL2 when available (Canvas2D is the fallback), and the native
  `lila_wgpu_host` is a separate program. C5 adds a gate-only opt-in WebGPU
  arm in `web/editor.html` (`?gate=...&c5=1&suite=1`); the normal editor
  boot still picks WebGL2. Carts affect renderer behaviour through the five
  `lila_render_knobs` bits (zbuf3d, sky_dusk, dither, vignette, gamma_blend),
  not through a WebGL/WebGPU choice. `zbuf3d` (bit 0) is stream-content and
  must be set before the frame loop; bits 1..4 are framebuffer-only.
- **Playwright Chromium here:** Playwright Chromium 161.0.8219.4
  (`chromium_headless_shell-1260`) is cached in
  `~/.cache/ms-playwright/`. The base image lacked Chromium's shared
  libraries (`libglib-2.0.so.0`, `libX11.so.6`, `libxcb.so.1`,
  `libXrender.so.1`, `libXau.so.6`, `libXdmcp.so.6`, etc.) and
  `/etc/fonts`/fonts; those were supplied unprivileged from Debian bookworm
  debs plus the existing `~/sysroot` DejaVu/fontconfig tree. With those
  libraries, the headless-shell binary launches and renders WebGL2 and
  WebGPU on software SwiftShader.

## Adapter probe (exact result)

Probe page served over local HTTP (`http://127.0.0.1:<port>/`, secure
context) and evaluated in Playwright headless shell:

```js
const a = await navigator.gpu.requestAdapter();
```

Exact JSON results:

- Default Playwright headless shell on localhost, no WebGPU flags:
  `{"secure":true,"hasGpu":true,"adapter":null}`
- Flags in the C5 gate:
  `--enable-unsafe-webgpu --use-angle=swiftshader --enable-features=Vulkan --enable-unsafe-swiftshader`
  (plus Playwright's `--no-sandbox`):
  `{"secure":true,"hasGpu":true,"adapter":{"hasInfo":true,"vendor":"google","architecture":"swiftshader","device":"","description":"","features":["depth32float-stencil8","rg11b10ufloat-renderable","bgra8unorm-storage","texture-compression-bc","core-features-and-limits"]},"device":true}`
- Also probed with `--use-vulkan=swiftshader --disable-vulkan-surface --enable-webgpu-developer-features`:
  `{"secure":true,"hasGpu":true,"adapter":{"hasInfo":true,"vendor":"google","architecture":"swiftshader","device":"0xc0de","description":"SwiftShader Device (Subzero)","features":["depth32float-stencil8","rg11b10ufloat-renderable","bgra8unorm-storage","texture-compression-bc","core-features-and-limits"]},"device":true}`
- The full Chromium binary (`chromium-1260/chrome-linux64/chrome`) did not
  launch during the probe (headless shell is the working Playwright target
  here).

**Result:** a real `navigator.gpu` adapter and `GPUDevice` are available in
headless Chromium with these flags. It is the SwiftShader **software** Vulkan
adapter (CPU), not hardware GPU acceleration.

## What C5 added

- `lila_engine/web/editor.html`: a second real GPU arm next to
  `renderStreamGL()`:
  - `GPU_WGSL_SKY`, `GPU_WGSL_TRI_L`, `GPU_WGSL_TRI_G`, `GPU_WGSL_POST` WGSL
    implementations of the stream contract: checker/dusk sky, 12-bit z depth,
    Gouraud/gradient interpolation, pattern-2 noise, legacy 8-bit and gamma
    LUT-pair `putPx`/blend/additive algebra, dither, and vignette post.
  - `gpuInit()` requests `navigator.gpu.requestAdapter()`, creates the
    `GPUDevice`, validation error scopes, pipelines, ping-pong `rgba8unorm`
    targets, shared `depth24plus`, `rgba32float` sky texture, and `r16uint` /
    `r8uint` gamma LUT textures.
  - `renderStreamGPU()` parses the same 14-byte stream as `renderStreamGL()`,
    walks the same opaque/batch-disjoint ping-pong discipline, and copies the
    final texture to a readback buffer.
  - `runC5Gate()` / `runC5Suite()` (`?gate=web_probe&c5=1&suite=1`): boots a
    fresh engine per config, runs the real WebGL2 renderer and the WebGPU
    renderer on the same state, reads both 512x512 frames, and compares.
- `lila_engine/scripts/c5_webgpu_parity.mjs`: local HTTP server + Playwright
  launcher + `GATEJSON` collector.
- `lila_engine/scripts/test_C5_webgpu.sh`: builds fresh `lila.wasm` and
  `demo/web_probe.lila` cart from the tree, bootstraps Playwright/Chromium and
  its unprivileged shared libs, runs the suite, and checks exact pins.

## Parity numbers and tolerance

Fixture: `demo/web_probe.lila` (414 stream verts), 512x512. One fresh engine
per config; 7 config/frame legs in one browser page:

| Config | Frame | Knobs | WebGL2 pixel hash | WebGPU pixel hash | State hash | maxDiff | pixels > tol |
|---|---|---|---|---|---|---|---|
| A_f1 | 1 | 0 | `b23ded943cf165d7` | `61fd14c23545d256` | `698aedff78f4af0a` | 1 | 0 |
| B_f1 | 1 | 1 (zbuf3d) | `cd54e60f5f93e2ee` | `b0fbe21e1252dc7b` | `698aedff78f4af0a` | 1 | 0 |
| C_f1 | 1 | 14 (dusk+dither+vig) | `2c65970ab6a8a63e` | `2c65970ab6a8a63e` | `698aedff78f4af0a` | 0 | 0 |
| E_f1 | 1 | 16 (gamma) | `8006df079bb3d641` | `8006df079bb3d641` | `698aedff78f4af0a` | 0 | 0 |
| F_f1 | 1 | 30 (dusk+dither+vig+gamma) | `d1e1f614b57a0097` | `d1e1f614b57a0097` | `698aedff78f4af0a` | 0 | 0 |
| A_f4 | 4 | 0 | `c7170c8802cdb717` | `a4daab818ed14b16` | `ca29596d57d13757` | 1 | 0 |
| E_f4 | 4 | 16 (gamma) | `3be4063c65657195` | `3be4063c65657195` | `ca29596d57d13757` | 0 | 0 |

Hashes are FNV-1a 64 over RGB bytes in CPU row order (y-down, both arms
mapped to the same row order). `state` is `lila_state_hash()` after the
frame.

**Pixel tolerance: 1 LSB per RGB channel.** The three A/B legs have 11
pixels in the gradient quad `[384..448] x [96..160]` (first/worst at
`[406,125]`) where f32 interpolation rounds one step differently between the
GLSL and WGSL backends on SwiftShader; max delta is 1 and zero pixels exceed
tolerance 1. All integer-algebra legs (C, E, F) are bit-identical (maxDiff 0,
equal hashes). The gate fails on any pixel above tolerance 1, any mismatch of
the pinned exact WebGL2/WebGPU hashes, any state-hash mismatch, or a missing
adapter.

Gate output: **10 passed, 0 failed** (7 configs + overall verdict + adapter +
config set). Sabotage: `--sabotage` moves one WebGPU stream vertex 64 px;
the patch is verified in `web/editor.html` (`C5 SABOTAGE: one vertex moved`),
the parity gate fails (exit 1) with changed WebGPU hashes/pixels, and the
file is restored by an EXIT trap.

## Honest coverage and what still needs work

- **Covered on the browser WebGPU path:** flat stream pass only — checker and
  dusk sky, sky/gradient dither, 12-bit depth, additive and convex legacy
  blending, gamma linear-light LUT blending, pattern-2 noise, vignette post,
  ping-pong carry, all five knob bits, two fixture frames (1 and 4), state
  hash parity, exact per-frame hashes and tolerance-bounded pixel parity.
  WebGPU validation error scopes are active; page errors and console errors
  are collected by the harness.
- **Not covered by this browser WebGPU leg:** textured atlas/PGX instance
  feed (the separate pass 2.5 in the WebGL renderer), the 3D `.lilapak`
  editor viewport, Canvas2D fallback, and editor UI selection of the backend
  (C5 is gate-only; normal editor still boots WebGL2). The native
  `hosting/examples/wgpu_host` 12-leg gate (including texture/PGX/mosaic/pak)
  did not run here because no Vulkan ICD/lavapipe was present.
- **Real hardware still needed:** the adapter that ran is SwiftShader
  (software Vulkan on CPU). A hardware Vulkan/DX12/Metal GPU run is still
  needed to validate real-driver interpolation, shader compilation, timing,
  and to produce hardware-specific hash pins. The pinned hashes in
  `test_C5_webgpu.sh` are the SwiftShader results on this machine.
