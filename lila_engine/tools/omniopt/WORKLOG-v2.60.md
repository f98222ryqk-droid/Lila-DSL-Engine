# WORKLOG v2.60 — the whole-frame scale-up: universal primitives, perceptual budgets, the AAA stack, and the compute-only backend

Session date: 2026-12-19 (continuation of the v2.50 graphics-synth plane).
The directive: five more changes — whole-frame scaling beyond 60-op
slices, a method-agnostic IR with meshlet/SDF/volumetric passes,
perceptual error budgets, the AAA visual stack, and a compute-only
WGSL backend. All built on the v2.50 engine (99 tests preserved
untouched; the suite is now 160/160 + selftest PASS).

## 1. Whole-Frame Scaling (beyond 15–60-op slices)

- **`soul/src/cones.rs`** — cut-point DAG decomposition: the kernel
  flattens to its instruction list, slots consumed by ≥3 downstream
  instructions become CUT-POINTS (the natural stage boundaries), and
  the partition walks 30-op cones that OVERLAP at the cut-point
  producers (the overlap is the stitching contract). The BOUNDARY
  PEEPHOLE then runs the cross-stage identities the per-cone views
  cannot see — the factored merge `x·y + x·z → x·(y+z)` (implemented
  as a real instruction rewrite with fresh-slot allocation and
  consumer rewiring, verified by evaluating the rewritten program),
  plus the oracle-proved scale-carry and seam-branch identities.
- **`soul/src/tile_kernel.rs` (IR extension)** — the PureField token:
  `Instr::Field{field, base, idx, scale}` — read-only texture/G-buffer/
  meshlet fetches as PURE nodes (the same (field, base, idx, scale)
  ⇒ same value contract), plus `Instr::Helper` (the closed helper set
  Dot2/PackRgba/OctDecode/Schlick) with exact interpreter semantics
  in `eval_helper`. TkEnv gained the field planes (fail-closed on
  OOB — the strictness discipline).
- **`soul/src/purefield.rs`** — the fetch passes over the tokens:
  FETCH-MERGE (duplicate (field, base, idx, scale) fetches — the
  second's consumers rewritten to the kept dst), the LICM analysis
  (a fetch whose index chain is loop-invariant and free of the
  induction var hoists), and the SLIDING-WINDOW classifier (a fetch
  at the induction var feeding a sum fold — the SAT collapse shape)
  with `build_prefix`/`prefix_query` — the O(1) Σ window queries,
  all numerically pinned against bruteforce.
- **`soul/src/ifconv.rs`** — multi-level predicated if-conversion:
  the diamond contract (both arms flat, writing the SAME dst set)
  converts to true PREDICATION — the then-arm keeps its dsts, the
  else-arm's writes are RENAMED to fresh slots, one `sel(cond, then,
  els')` per shared dst. Nested diamonds convert bottom-up (the
  recursion descends into If arms). Disjoint-write arms are REFUSED.
  Pure helper inlining: Dot2 → the mul, PackRgba → the or/shift
  chain, Schlick → the exact Q16.16 Horner form (w64 only — the w32
  wrap loses the high bits, an honest refusal), OctDecode kept
  opaque (no exact base-op spelling).
- **`soul/src/simdv.rs`** — the 8-tuple batch ORACLEFLAT (the
  gfxgate stage-1 verifier's batching plane — one program-shape
  validation per 8 envs) and the 64-bit BEHAVIORAL E-CLASS
  FINGERPRINT: the splitmix-folded output hash over the 16-tuple
  corner battery; the FingerprintIndex merges same-fingerprint nodes
  AT CREATION (after an oracle double-check — a hash collision bumps
  the honest `collisions` counter instead of merging; fail-closed
  preserved: no false ACCEPTS, only a rare wasted candidate).

## 2. The Universal Method-Agnostic Primitives

- **`soul/src/universal.rs`** — the four classes, all STRUCTURAL over
  the IR:
  - DOMAIN: affine induction — the loop's tile cone [min, max] and
    iteration count; the finite-difference contract (`acc = acc ⊕ Δ`
    with Δ loop-invariant — the incremental `val += Δ` stepping,
    pinned numerically for the wrap cases);
  - COMBINATOR: the min-z monoid (sel/icmp feedback shape — the
    front-to-back hoist + `z_min > best_z` early exit), the
    alpha-blend fold (the transmittance `< 1/256` cutoff), the plain
    sum;
  - QUANTIZE: backward dead-bit propagation — from the RGBA8/RGB565
    store formats, the required-bit trace prunes slots whose whole
    contribution is below ½ LSB;
  - PUREFIELD: the fetch-token census.
- **`soul/src/meshlet.rs`** — the i16 dequant FOLD (P·diag(s) with
  the offset in the translation column — projecting RAW i16 ≡
  dequantize-then-project within the fixed-point rounding band),
  the octahedral 2-D dot surrogate (dot3(decode(a), decode(b)) as the
  2-D pair function — the fold arithmetic, never unpacking to 3-D),
  and the cull HOIST (the AABB + normal-cone extracted once from the
  64-vertex stream, above the loop).
- **`soul/src/sdfsur.rs`** — the piecewise quadratic surrogate: the
  least-squares fit in EXACT integer arithmetic (the 3×3 normal
  equations by Cramer with i128 determinants — the third Cramer
  numerator was derived and verified in Python before the Rust),
  the analytic entry root, the LIPSCHITZ GUARD (residual ≤ 1 —
  thin-edge V shapes are refused: no tunneling), and the reverse-mode
  AD normal (the fit's own derivative chain — pinned against central
  differences). isqrt by the digit-pair binary method (no i128
  overflow at the high end).
- **`soul/src/volume.rs`** — the Beer–Lambert closed form
  (k·(e^{−σa} − e^{−σb})/σ with the Q16.16 range-split exp: the
  Taylor-on-reduced-argument table, accuracy pinned against f64
  across ±2.4), the loop-convergence proof, and the analytic
  penumbra (the solid-angle sphere blocker: the 1-D wedge closed
  form vs the 4096-sample loop — the endpoints full-shadow/lit
  exact).

## 3. Perceptual Error Budgets — `soul/src/perceptual.rs`

The interval interpreter: every slot an interval, ops propagate
through the corner-hull + midpoint probes with the WRAP widening
(add/sub/mul crossing 2^w → the full range — never an underestimate),
input domains from the shader-bridge facts (the "proven domains").
The class split: Color8 slots carry the ½-LSB budget (the
candidate's interval must intersect and not exceed the incumbent's
span); Depth and Mask slots keep ZERO tolerance (bound equality —
the silhouette never moves). Wired into gfxsynth: the `--tolerance 1`
run emits the interval certificate line.

## 4. The AAA Stack — `soul/src/aaastack.rs`

All in Q16.16 fixed point, all pinned: the 4-level dual-Kawase
pyramid (the tent downsample conserving constants, each level
halving), the bloom merge (additive over levels, clamped at the 4.0
HDR ceiling), the auto-exposure from the deepest mip (the 0.5 key —
black clamps to 16×, blinding to 1/16×), the sky-dome IBL (the
3-stop zenith/horizon/ground selection along reflect(−V, N), the
1-byte roughness sharpness, the Schlick Fresnel via the Helper's
exact semantics), the 4-tap contact shadow (the interleaved depth
comparison — open stays 1, occluded darkens), and the deterministic
Halton(2,3) 8-point subpixel cycle (frame % 8 — the radical-inverse
values exact) feeding the TAA blend (the jittered-α exponential
convergence with the hull invariant).

## 5. The Compute-Only WGSL Backend — `soul/src/wgsl_compute.rs`

The emitter: `@compute @workgroup_size(8, 8)` with `var<workgroup>`
tile binning and the subgroupAll early-out, the 64-bit atomicMin
`(depth << 32) | prim_id` visibility, the exact analytical Jacobian
mip (log2 of the projection derivative — no 2×2 helper pixels), the
IR program as the register epilogue (ONE statement per arithmetic
instruction — the parity test), and the fused tail (SAT shadows +
GGX + bloom + ACES + Bayer dither) committing exactly ONE
textureStore. PureField tokens emit as the read-only plane fetches
with per-plane bindings; unknown ops refuse the emission.

## The pipeline wiring — `gfxsynth.rs` extended

The run now walks: host mining → slices → tile lift → the v2.60 pass
chain (universal report → cone partition + peephole → purefield
merge/hoist/SAT → ifconv + inlining → the fingerprint index) → the
tier-1 collapses (Σ series, QuadRootGrid for raymarch AND sdf, the
filter SAT, and the NEW sliding-window prefix collapse for the
volumetric family) → the 4-stage gate (with field-plane-aware envs)
→ the report (universal/cones/fields/ifconv/fingerprint/perceptual/
wgsl lines). The gate's envs attach the demo field planes AND the
precomputed prefix table (plane 2 — the SAT runtime contract).

**Live CLI results** (bit-exact, full 4-stage gate):
- raymarch: 161 steps → 8 ops (95.0% cut) — ACCEPTED
- filter: 28 → 5 (82.1%) — ACCEPTED
- sdf: 81 → 8 (90.1%) — ACCEPTED
- volumetric: 25 → 6 (76.0%) — ACCEPTED (the sliding-window prefix
  collapse: two O(1) SAT fetches replacing the 8-step march)
- raster / tonemap / meshlet: no collapse class applies — the
  incumbent honestly stands (their wins are per-slice Tier-2/3
  rewrites, reported in the pass lines)

## Verification state

- **160/160 tests green** (release profile) — v2.50's 99 preserved
  untouched + 61 new
- **soul selftest: PASS** (the v2.17 plateau-walk determinism pin
  included)
- every closed form / fit / table / identity numerically verified
  BEFORE the Rust was trusted (the Cramer dc derived in Python; the
  ½-LSB criteria pinned; the kawase/exp/halton/exposure bands
  measured)
- the zero-trust gate caught its own builders twice more during this
  session: the over-eager Σ classifier (a non-feedback add arm
  misclassified as an accumulator — fixed by requiring the dst ∈ kids
  feedback shape) and the SSA order bug in the prefix closed form
  (consts after uses — caught at stage-1 tuple 1)

## Honest limitations

- meshlet/raster/tonemap ship no whole-loop collapse — their loops
  are not recurrence-shaped; their wins are the per-slice tier-2/3
  planes (reported, gated per-slice when candidates exist)
- the batch ORACLE's speedup at demo scale is the dispatch
  amortization only (the measured ratio hovers near 1 — the win is
  at scale; the test bounds the overhead honestly)
- the WGSL emitter's helper calls emit as commented summary sites
  (the inlined DAG form lands in saturation, not in the emitted
  text); loops emit their body instructions in order — the loop
  scaffolding is the emitter's bookkeeping
- the penumbra closed form is the 1-D projected wedge (the exact
  2-D spherical-cap form is future work — the 4096-sample loop
  agreement band is the honest bound shipped)
