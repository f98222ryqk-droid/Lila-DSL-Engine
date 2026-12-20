
# SOURCES MANIFEST v2.50 (the graphics-synthesis plane — this session)

## The v2.50 additions

- `soul/src/tile_kernel.rs` (NEW, ~640 lines) — the Tile-Kernel IR: the
  universal graphics normalization (Instr/For/If + the interpreter
  that is the reference oracle + the closed graphics primitives
  QuadRootGrid/SatLookup)
- `soul/src/ir_parse.rs` (NEW, ~700 lines) — the .ll frontend: the hot
  pixel-loop lifter (induction phi + backedge), the define-params arg
  contract, strict refusal of unsupported shapes with a line number
- `soul/src/slicer.rs` (NEW, ~300 lines) — the 15–60-op pure slicer
  with clean-boundary cutting and the A/B/C stage tagging
- `soul/src/tile_lifter.rs` (NEW, ~430 lines) — the 8-lane tile lift
  (x+k lane offsets over a shared x; uniform sharing; the hoist report)
- `soul/src/shader_bridge.rs` (NEW, ~300 lines) — host-uniform mining
  (const/let/uniform/WGSL bindings, clamp ranges, pow2 flags, frame)
- `soul/src/resynth.rs` (NEW, ~530 lines) — Tier 1: the recurrence
  classifier + the arithmetic-series closed form + the SAT integral
  image + the QuadRootGrid collapse
- `soul/src/crosslane.rs` (NEW, ~680 lines) — Tier 2: the delta-axiom
  emitter, the SWAR pack/split algebra, find_magic (exhaustive
  domain-verified), the tagged strength-reduction library
- `soul/src/target.rs` (NEW, ~420 lines) — Tier 3's target cost models
  (wasm-simd128 / avx2-neon / wgsl: bitselect pricing, the vfmadd
  fusion, the divergence penalty) + the plateau-crossing move operators
- `soul/src/gfxgate.rs` (NEW, ~530 lines) — the 4-stage zero-trust
  gate: graphics corner tuples (the directive's full list), VDP static
  equivalence, the multi-frame deterministic render diff, the
  median-of-3 A/B cost gate
- `soul/src/gfxkernels.rs` (NEW, ~440 lines) — the four diverse test
  kernels (raymarch / raster / filter / tonemap) in TileKernel AND
  .ll form
- `soul/src/gfxsynth.rs` (NEW, ~460 lines) — the pipeline driver +
  the `soul gfx-synth` CLI (--in/--host/--target/--tolerance/--report)
- `soul/src/latency.rs` — +node_latency_named (the op-name table the
  target models key off; one source of truth with node_latency)
- `soul/src/stochastic.rs` — the plateau-crossing fallback mutation
  (the original 8-arm roulette order untouched — v2.41
  bit-determinism preserved, selftest re-pinned)
- `soul/src/main.rs` — the `gfx-synth` subcommand wiring
- `rust/crates/omniopt-vdp/` (RECONSTRUCTED, ~660 lines) — the VDP
  proof crate the v2.41 archive omitted: hash-consed Aegraph +
  congruence closure + affine-ring normalization + exhaustive
  tiny-bitvector, fail-closed (Witnessed is never Proved)
- `WORKLOG-v2.50.md` — this session's record
- `download/gfx-synth-demo.txt` — the captured CLI demo runs

## Verification (v2.50)

99/99 tests green (release profile; v2.41 baseline: 56/56 preserved
untouched) · `soul selftest` PASS (the plateau-walk determinism pin
included) · live gate results: raymarch 161 steps → 8 ops (95.0% cut,
ACCEPTED), filter 28 → 5 (82.1%, ACCEPTED), the .ll end-to-end 64 → 5
(92.2%, ACCEPTED) — and the gate REFUSED two buggy inputs during
development (a hand-written .ll with a wrong accumulator, a collapsed
candidate reporting the wrong out slot), both documented in the
WORKLOG.

## Rebuild

engine: `cd soul && cargo build --release` (the vdp path dependency
is now IN the tree) · tests: `cargo test --release` ·
CLI: `./target/release/soul gfx-synth --in raymarch --target wgsl`
