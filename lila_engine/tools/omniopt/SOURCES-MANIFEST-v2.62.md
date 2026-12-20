# SOURCES MANIFEST v2.62 (the full OG stack, 3DGS, the efficiency plane)

## The v2.62 changes (191/191 tests = 170 preserved + 21 new)

- `soul/src/gfxcache.rs` (NEW) — the content-addressed gfx-cache.bin
  (FxHash key over canonical cone IR + target + tol + rules hash),
  the FlatArena (zero-malloc reuse), cost10 pre-rejection
  (loop-expanded), the FAST_TUPLES one-batch probe, elimEquivalents
  behavioral dedup, the deterministic index-stable 2-thread dispatch
- `soul/src/gfxsynth.rs` — the cache probe before the pass chain
  (a hit skips the passes, the WGSL emission + naga, and the gate
  — 76% of the pipeline work), the funnel ledger, --cache/--no-cache/
  --threads/--proof/--rebuild-control/--cascade, and the
  `analyze` subcommand (the Poly-STOKE routing + spill advisor);
  the splat3d matrix-power Tier-1 (gated on constant-α)
- `soul/src/cones.rs` — the WPO trace-region hyperblock fusion
  (single-pred/single-succ seams, one forward slot), the depth-2
  helper summary terms, the per-width shared EgraphPool with
  per-slice poison isolation
- `soul/src/gfxkernels.rs` — splat3d (the 3DGS EWA conic composite:
  incremental affine conic stepping q += dq_dx + the T < 1/255
  early cutoff), raster_collapsed, and the LILA pair exported as
  .ll (renderTileVecCore + shadeHit — both lift through ir_parse)
- `soul/src/resynth.rs` — Faulhaber deg 1..4 with wide guards, the
  Newton-lifted odd inverses inv3/inv15, the Cayley–Hamilton 2×2
  affine matrix-power O(log m) (R^m AND Σ R^j), the companion-matrix
  2-term recurrence, the rotated-loop phi canonicalization
- `soul/src/soulcascade.rs` (NEW) — the 6-tier trust ladder
  (axiom→affine→divrem→enumerate→stratified-CEGIS→plateau-STOKE),
  the 3-pass reification cascade, the gfx-learned-rules.json synergy
  mining, the --proof export (BFS chain + interval cert + the
  64-tuple witness)
- `soul/src/gfxgate.rs` — the stratified tile fuzzing (stage 1 is
  now the 128-tuple battery: quadrants, horizon, negative coords,
  extreme depths)
- `soul/src/main.rs` — the analyze sub-face routing

## The honest measurements

- packed SIMD (the interpreter's core, from v2.61 carried forward):
  13.46× release — the stage-1 fast path every gate run takes
- the cache: cold 2.63 ms vs warm 1.10 ms (process floor 0.62) —
  76% of the attributable pipeline work removed on a hit; the pure
  lookup is a HashMap get (< 0.1 ms)
- peak RSS: 13 MB on the demo kernels (fork-measured)
- rebuild-control: DETERMINISTIC (the cached and rebuilt gate lines
  byte-match)
- --cascade's IRPGO/ThinLTO/BOLT: NOT-AVAILABLE in this sandbox —
  reported honestly, never simulated

## Verification (v2.62)

191/191 tests green (release) · selftest PASS · 7/7 collapse
winners ACCEPTED through the hardened 128-tuple stage 1 · splat3d
stands honestly (α is plane-fed; the constant-α matrix-power family
is refused by the funnel — the zero-trust discipline) · naga
parse+validate PASS on all 8 emitted shaders · the LILA pair lifts
through the real frontend.

## Rebuild

`cd soul && cargo build --release && cargo test --release` ·
`./target/release/soul selftest` ·
`./target/release/soul gfx-synth --in raster --target wasm-simd`

---

 (closing every logged limitation)

## The v2.61 changes

- `soul/src/gfxsynth.rs` — the LAST-WRITE-WINS Tier-1 collapse (the
  affine-cone endpoint closure for no-feedback loops): raster
  86.7% / tonemap 92.9% / meshlet 86.0% ACCEPTED — the matrix is
  7/7; the naga verdict wired into the report
- `soul/src/wgsl_compute.rs` — REWRITTEN naga-clean: the four
  helpers as real WGSL fns (lane-math twins pinned to eval_helper),
  structured for/if scaffolding, the full stack over real bindings;
  `validate_wgsl` = naga parse + Validator; 7/7 pass
- `soul/src/simdv.rs` — the PackedEnv true packed-SIMD interpreter
  ([u64; 8] lanes, one walk): 6.80x debug / 13.46x release MEASURED;
  verdict parity pinned; wired as gfxgate stage-1's fast path
  (a packed FAIL is final, a pass re-confirms scalar)
- `soul/src/volume.rs` — `penumbra_fraction_exact`: the exact 2-D
  circle-circle spherical-cap overlap in Q16.16 (the asin-series
  acos with exact endpoints, the shared integer isqrt) — verified
  against a 4096-sample deterministic Halton disk MC; the wedge
  stays as the documented fallback
- `soul/src/gfxgate.rs` — the packed fast path in stage1
- `soul/src/sdfsur.rs` — the digit-pair isqrt exposed pub for the
  shared fixed-point sqrt
- `soul/Cargo.toml` — naga 31.0.1 (wgsl-in) — the FIRST external
  dependency (its dep tree compiled separately; the OMNIJSON
  boundary untouched)
- all 160 v2.60 tests preserved untouched + 10 new = 170/170
  release green + selftest PASS

## Verification (v2.61)

170/170 tests green (release) · selftest PASS · 7/7 kernels
ACCEPTED bit-exact · naga parse+validate PASS on all 7 emitted
shaders · packed-SIMD verdict parity · exact-cap MC-pinned.

## Rebuild

`cd soul && cargo build --release && cargo test --release` ·
`./target/release/soul gfx-synth --in raster --target wasm-simd`

---

 (the whole-frame scale-up — this session)

## The v2.60 additions (12 new modules, ~4,900 lines + IR extension)

- `soul/src/tile_kernel.rs` — extended: the PureField token
  (Instr::Field — pure read-only fetches) + Instr::Helper (the closed
  Dot2/PackRgba/OctDecode/Schlick set with exact eval_helper
  semantics) + the field planes in TkEnv
- `soul/src/universal.rs` (NEW) — the 4 universal primitives: DOMAIN
  (affine induction + tile cones + finite-difference Δ), COMBINATOR
  (min-z monoid / alpha-blend / sum + early-exit hints), QUANTIZE
  (backward dead-bit propagation), PUREFIELD census
- `soul/src/cones.rs` (NEW) — cut-point DAG decomposition (30-op
  overlapping cones at fanout ≥3 nodes) + the boundary peephole
  (factored merge + scale-carry + seam collapse)
- `soul/src/purefield.rs` (NEW) — fetch merging (CSE), invariant
  index hoisting (LICM), sliding-window detection + the prefix/SAT
  O(1) queries
- `soul/src/ifconv.rs` (NEW) — multi-level predicated if-conversion
  (renamed else-writes, bottom-up) + pure helper inlining (the
  summary DAGs, honest refusals)
- `soul/src/simdv.rs` (NEW) — the 8-tuple batch ORACLEFLAT + the
  64-bit behavioral e-class fingerprint index (immediate merges,
  collision accounting)
- `soul/src/sdfsur.rs` (NEW) — piecewise quadratic SDF surrogates
  (exact integer least squares) + analytic roots + the Lipschitz
  tunnel guard + reverse-mode AD normals
- `soul/src/meshlet.rs` (NEW) — i16 dequant folded into the
  projection matrix, the octahedral 2-D dot surrogate, the
  normal-cone/AABB cull hoist
- `soul/src/volume.rs` (NEW) — the Beer–Lambert closed form (Q16.16
  exp table) + the analytic penumbra solid-angle form
- `soul/src/perceptual.rs` (NEW) — the interval interpreter over
  proven domains + the ½-LSB color / zero depth-mask class split
  (the perceptual certificate)
- `soul/src/aaastack.rs` (NEW) — the 4-mip dual-Kawase bloom + the
  auto-exposure, the sky-dome IBL + Schlick, the 4-tap contact
  shadows, the deterministic Halton(2,3) TAA — all Q16.16
- `soul/src/wgsl_compute.rs` (NEW) — the @compute
  @workgroup_size(8,8) emitter: var<workgroup> tile binning,
  subgroupAll early-outs, the 64-bit atomicMin visibility, the
  analytical Jacobian mips, the single-pass register epilogue with
  ONE textureStore
- `soul/src/gfxgate.rs` — the field-plane-aware envs (the gate runs
  the same planes both sides see, incl. the precomputed SAT table)
- `soul/src/gfxsynth.rs` — the v2.60 pass chain in the pipeline + the
  sliding-window prefix collapse + the sdf QuadRootGrid route + the
  extended report
- `soul/src/gfxkernels.rs` — the catalog grew to 7: + sdf, meshlet,
  volumetric (the method-agnostic trio)
- `soul/src/resynth.rs` — the Σ classifier's feedback-shape fix (a
  non-feedback add arm is not an accumulator)
- `soul/src/gfx.rs`..`.rs` — all 99 v2.50 tests preserved untouched

## Verification (v2.60)

160/160 tests green (release profile) · `soul selftest` PASS · live
gate: raymarch 95.0% / filter 82.1% / sdf 90.1% / volumetric 76.0% cut
— all four ACCEPTED bit-exact through the 4-stage gate; raster /
tonemap / meshlet honestly stand (no recurrence class applies).

## Rebuild

`cd soul && cargo build --release` · `cargo test --release` ·
`./target/release/soul gfx-synth --in sdf --target wgsl`

---

 (the graphics-synthesis plane — this session)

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
