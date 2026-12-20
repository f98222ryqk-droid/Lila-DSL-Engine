# OmniOpt / SOUL (`omniopt-v2.62`)

## What it is

`soul` is the Rust optimizer/synthesizer from Sanad's `omniopt-v2.62-source.zip`.
It lifts a hot pixel kernel (Tile-Kernel IR, built-in kernel id, or `.ll` via
`ir_parse`) and rewrites it with proven-equivalent closed forms (recurrences,
SAT, QuadRootGrid, SWAR, FMA, matrix power, WFC/lattice unions). Its pipeline
ends in its own zero-trust gate: 128-tuple corner/stratified fuzzing, VDP
static equivalence, a deterministic render diff, and an A/B cost cut. v2.62
adds `gfxcache.rs` (content-addressed cache), `cones.rs` (hyperblock fusion),
`gfxkernels.rs` (including the LILA pair `renderTileVecCore` and `shadeHit` as
`.ll`), `gfxsynth.rs analyze`, and naga 31.0.1 for WGSL validation.

## Where it lives

- Tool crate: `tools/omniopt/soul/` (binary `soul`; separate from the engine's
  `compiler/` crate, so the engine's own `cargo test --release` 401 + 195
  totals are unchanged).
- Path dependency: `tools/omniopt/rust/crates/omniopt-vdp/`.
- Upstream manifests/worklogs: `tools/omniopt/SOURCES-MANIFEST-v2.62.md`,
  `WORKLOG-v2.62.md` (and older v2.x records).
- LILA pair `.ll` fixtures: `tools/omniopt/kernels/renderTileVecCore.ll` and
  `shadeHit.ll` (the exact texts exported by `gfxkernels.rs`).
- Gate: `scripts/test_omniopt_gfx.sh`.
- Root archive `omniopt-v2.62-source.zip` stays at repo root (already tracked).

## How to run

```bash
cd lila_engine/tools/omniopt/soul
cargo build --release
cargo test --release          # 191 passed, 0 failed
./target/release/soul selftest

# LILA pair (.ll)
./target/release/soul gfx-synth --in ../kernels/renderTileVecCore.ll --target wgsl --no-cache
./target/release/soul gfx-synth --in ../kernels/renderTileVecCore.ll --target wasm-simd --no-cache
./target/release/soul gfx-synth --in ../kernels/shadeHit.ll --target wgsl --no-cache
./target/release/soul gfx-synth --in ../kernels/shadeHit.ll --target wasm-simd --no-cache

# Mosaic corpus kernels (host mining from the real Mosaic WGSL)
./target/release/soul gfx-synth --in meshlet --host ../../../runtime/src/display_epilogue.wgsl --target wgsl --no-cache
./target/release/soul gfx-synth --in meshlet --host ../../../runtime/src/display_epilogue.wgsl --target wasm-simd --no-cache
./target/release/soul gfx-synth --in raster --host ../../../runtime/src/display_epilogue.wgsl --target wgsl --no-cache
./target/release/soul gfx-synth --in raster --host ../../../runtime/src/display_epilogue.wgsl --target wasm-simd --no-cache

# Whole gate
bash scripts/test_omniopt_gfx.sh
```

Always use `--no-cache` (or `--cache <path>`) so `gfx-cache.bin` is not written
into the repository root.

## Results on our kernels (v2.62)

| Kernel | Target | soul gate | WGSL |
| --- | --- | --- | --- |
| `renderTileVecCore` (`.ll`) | `wgsl` | `no collapse candidate — the incumbent stands` | 7 statements, naga parse+validate PASS |
| `renderTileVecCore` (`.ll`) | `wasm-simd` | `no collapse candidate — the incumbent stands` | 7 statements, naga parse+validate PASS |
| `shadeHit` (`.ll`) | `wgsl` | `no collapse candidate — the incumbent stands` | 9 statements, naga parse+validate PASS |
| `shadeHit` (`.ll`) | `wasm-simd` | `no collapse candidate — the incumbent stands` | 9 statements, naga parse+validate PASS |
| `meshlet` (Mosaic corpus, host `display_epilogue.wgsl`) | `wgsl` | `stage1 PASS(128 tuples) · stage2 PASS · stage3 PASS (3 frames, 0 diff bytes) · stage4 PASS (86.0% cut) ⇒ ACCEPTED` | 6 statements, naga parse+validate PASS |
| `meshlet` | `wasm-simd` | `ACCEPTED` (86.0% cut) | 6 statements, naga parse+validate PASS |
| `raster` (Mosaic corpus, host `display_epilogue.wgsl`) | `wgsl` | `ACCEPTED` (86.7% cut) | 12 statements, naga parse+validate PASS |
| `raster` | `wasm-simd` | `ACCEPTED` (86.7% cut) | 12 statements, naga parse+validate PASS |

Soul's `.ll` frontend lifts both LILA pair kernels, but neither has a dedicated
Tier-1 collapse family yet (as noted in `WORKLOG-v2.62.md`), so the gate keeps
the incumbent. The Mosaic corpus kernels (`meshlet`, `raster`) are accepted,
but they are soul's reconstructed Tile-Kernel kernels, not a compiler kernel
taken from our generated WGSL.

## What is and is not wired into the render path

**Nothing is wired into the render path.** The render path
(`runtime/src`, `compiler/src`, `spec/render_spec.toml`,
`hosting/include/lila.h`) contains no `omniopt`/`soul` references.

Why the wiring rule blocks a merge:

1. Soul has no WGSL input frontend: `--in runtime/src/display_epilogue.wgsl`
   is rejected with `.ll rejected (line 0): no define found in input`. It only
   accepts `.ll` or built-in kernel ids; WGSL is accepted only as `--host`
   mining text.
2. On the LILA pair (`.ll`), soul's own gate reports no collapse candidate
   (incumbent stands), so condition (a) "soul reports proven equivalence" is
   not met for a rewrite.
3. The accepted Mosaic corpus kernels (`meshlet`, `raster`) are reconstructed
   demonstration kernels, not a replacement for our generated Mosaic WGSL; no
   equivalence to our running kernel exists to prove.

Because no kernel passed condition (a), the remaining render-path gates
(Turbo golden hashes, state gate, render gate, RG10) are not exposed to a
replacement. The tool ships as an analysis/tool integration instead. The gate
`scripts/test_omniopt_gfx.sh` asserts soul's own tests/selftest, both-target
runs, the `.ll`-only frontend rejection, no wiring references, `state` 90/90
+ 9/9, `render_gate.sh --strict` ALL GREEN, and two anti-vacuous sabotage legs
(corrupted kernel input and tampered emit log).
