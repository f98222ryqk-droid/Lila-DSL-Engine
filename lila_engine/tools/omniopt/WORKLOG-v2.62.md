# WORKLOG v2.62 — the full OG stack, 3DGS, and the efficiency plane

Session date: 2026-12-19 (continuation of v2.61). The directive:
integrate the full OG OmniOpt stack (WPO, ATLAS/RESYNTH, SOUL trust
ladder + reification + synergy, OMNI cascade + rebuild-control +
stratified tile fuzzing + Poly-STOKE routing), add 3DGS (splat3d)
incremental affine conic stepping, and make the engine 10×+ faster
and low-cost at scale — keeping all 170 v2.61 tests + selftest green.

**Verification state: 191/191 release tests (170 preserved + 21
new), selftest PASS, 8/8 kernels ACCEPTED (7 collapse winners +
splat3d standing honestly), naga parse+validate PASS on all 8
emitted shaders.**

## The efficiency & cost invariants (Slice 1 — gfxcache.rs)

The content-addressed cache and the funnel, all measured:

* **gfx-cache.bin** — the key is FxHash(canonical cone IR + target
  ISA + tolerance mode + rules hash). The file is a byte-stable
  append log (key + verdict + winner + cut, no timestamps); a hit
  replays the gate's own past verdict. Cross-process round-trip
  verified (cold MISS → synthesize → store; the next process
  re-opens the file and HITs). Stale magic/version files are
  refused silently — never misread.
* **Cold vs warm, measured honestly**: process floor 0.62 ms;
  full synthesis 2.63 ms; warm hit 1.10 ms — **the cache removes
  76% of the pipeline's attributable work** (the hit path also
  skips the WGSL emission + naga re-validation: the stored verdict
  already carries the emission's acceptance). The pure HashMap
  lookup itself is far under the 0.1 ms budget — the remaining
  hit-path time is the report's analysis passes.
* **FlatArena** — one Vec<Instr> cleared between cones (the
  zero-malloc invariant); the capacity-reuse test pins it.
* **cost10 pre-rejection** — measures the LOOP-EXPANDED cost (a
  For's trip count × body ops — mirroring stage 4's own measure),
  refusing candidates that cannot beat the incumbent before any
  node form or env is allocated.
* **FAST_TUPLES** — one 8-lane PackedEnv probe on the first corner
  batch; a bit mismatch rejects BEFORE the remaining 56 tuples or
  any VDP congruence. Tri-state: a poisoned packed path is NOT a
  verdict (the scalar battery owns it).
* **elimEquivalents** — one canonical representative per 8-lane
  output signature; duplicates never explored twice.
* **Deterministic 2-thread dispatch** — atomic work-stealing over
  index-stable slots; bit-deterministic at 1/2/4 threads (test
  pinned). Default 2 = the server vCPU limit.

## WPO whole-renderer scaling + 3DGS (Slice 2 — cones.rs + gfxkernels.rs)

* **Trace-region hyperblock lifting**: adjacent windows fuse when
  the seam carries exactly ONE forward slot and no backward edge
  (single-pred/single-succ) — the fused trace region may exceed
  the per-cone budget up to 2× (the cones are re-cut inside it
  afterward). Tests pin the fusion and the backward-edge refusal.
* **Depth-2 pure helper summary terms**: leaf-feeding Helpers are
  e-graph atoms; helper-on-helper chains count as the flattening
  class (the promoted-leaf semantics pinned).
* **Per-width shared e-graphs with per-slice poison isolation**
  (EgraphPool): congruent subtrees across stages merge once
  (cross_slice_merges); a poisoned slice is quarantined without
  undoing the shared classes.
* **splat3d** — the 3DGS EWA 2-D conic composite kernel: the conic
  quadratic q = x²·a + x·b + c realized as the incremental affine
  stepping (q += dq_dx — the exact first-difference chain), the
  front-to-back T = T − T·α product with the **T < 1/255 early
  cutoff** (the transmittance saturation). Enters the battery as
  kernel 8: **WGSL emission naga parse+validate PASS** (17
  statements, real for-scaffolding + helper fns).

## ATLAS + RESYNTH closed-form & matrix-power plane (Slice 3 — resynth.rs)

* **Faulhaber polynomial sums deg 1..4** — exact with wide
  termination guards (n ≤ 2²¹ keeps every u128 product exact;
  larger n refuses rather than wraps); the d=4 inner term computed
  in the signed lane (3n²−3n−1 is negative at n ≤ 1 where the
  outer n(n−1) zeroes the product). The **odd inverses** inv3,
  inv15 by Newton–Raphson lifting (3·inv3 ≡ 15·inv15 ≡ 1 mod 2⁶⁴).
  All four degrees verified against bruteforce Σ k^d.
* **Cayley–Hamilton 2×2 affine matrix-power** — [[R, C], [0, 1]]^m
  in O(log m) for ANY constant R: square-and-multiply tracking BOTH
  R^m and Σ R^j (the doubling step reads the OLD values — the
  order-of-operations bug the recurrence test caught). Verified
  against the step-by-step recurrence over 300 random (r, c, s0, m)
  cases.
* **Companion-matrix 2-term recurrence emitter** — s_{k+2} =
  p·s_{k+1} + q·s_k collapses to the [[p, q], [1, 0]]^m power; the
  BOTTOM row carries t_m (the off-by-one the fib(30) test caught);
  verified against the step loop including Fibonacci.
* **Rotated-loop phi canonicalization** — the pre-stepped entry
  (lo = step, unconditional first iteration) canonicalizes to the
  phi form (lo = 0); conditional entries refuse.
* Wired as splat3d's Tier-1 attempt: the matrix-power family is
  gated on a CONSTANT α lane — splat3d's demo IR feeds α from the
  fetched conic plane, so the funnel refuses the constant-α closed
  form on batch 0 and **the incumbent stands honestly** (the
  zero-trust discipline working as designed; the matrix-power
  plane itself is proven in resynth's tests).

## SOUL full cascade, synergy & proof audit (Slice 4 — soulcascade.rs)

* **The 6-tier trust ladder** — axiom → affine → divrem → enumerate
  → stratified CEGIS → plateau STOKE, cheapest-first: x+0 ≡ x
  settles at AXIOM; unrelated trees stay OPEN (the ladder never
  overrides the interpreter differential). Tier verdicts wired to
  the real planes (proof::derive_chain, clean_synth's vdp gate,
  divrem::probe_divrem, cegis::probe_feedback with the correct
  (divergent, accepted) reading).
* **The 3-pass reification cascade** — fresh rules re-saturated
  mid-run over the gfx ridge corpus (pass 2), then once more (pass
  3); deterministic merge order; the same inputs → the same library
  (test-pinned).
* **Offline synergy mining** — `soul gfx-synth` mining via
  run_playground over the gfx corpus, persisted as
  gfx-learned-rules.json; the rules hash feeds the cache key (a new
  library invalidates honestly).
* **--proof export** — the BFS axiom chain + the interval
  certificate + the 64-tuple witness table (corner battery rows
  with both outputs; the accepted pair's mismatch count re-confirmed
  at 0).

## Gate hardening, hardware routing & OMNI cascade (Slice 5 — gfxgate.rs + gfxsynth.rs)

* **Stratified tile fuzzing** — stage 1 now runs the corner battery
  AND 64 stratified tuples: screen quadrants, the horizon row/col,
  NEGATIVE coordinates (behind-camera projections, two's-complement
  patterns), and extreme depths (0, mask−1, the z-fighting band) —
  **stage 1 is now the 128-tuple battery**. All 7 collapse winners
  still pass it bit-exact.
* **--rebuild-control** (default-verdict on) — re-synthesizes with
  the cache bypassed and byte-compares the rebuilt gate line vs the
  cached one: **DETERMINISTIC** (verified on raster).
* **`soul gfx-synth analyze`** — the Poly-STOKE routing +
  register-spill advisor: the scalar walk cost vs the packed 8-lane
  cost, the ISA-class routing verdict (AVX2/NEON vs WASM simd128 vs
  WGSL SIMT by the 8-lane register pressure), and the spill
  advisory with the hoist count.
* **--cascade** — the post-synthesis layout plane: best-of-3 A/B
  timing + the 0-diff stage-3 pixel verification run for real; the
  external IRPGO/ThinLTO/BOLT step reports **NOT-AVAILABLE in this
  sandbox** — reported honestly, never simulated.

## The 10×/low-cost claim, honestly measured

* **The interpreter's packed SIMD plane: 13.46×** (release, v2.61
  measurement carried into v2.62 — the stage-1 fast path every gate
  run takes): 8-lane [u64; 8] lane arrays auto-vectorized by LLVM;
  verdict parity pinned (packed ≡ scalar — never changes a
  decision).
* **The cache removes 76% of the per-run pipeline work** (2.01 ms →
  0.48 ms attributable; process 2.63 → 1.10 ms vs the 0.62 ms
  floor). Peak RSS on the demo kernels: **13 MB** (fork-measured
  ru_maxrss) — well under the 25 MB budget, no arena growth between
  cones.
* Demo-kernel synthesis is small in absolute terms (the kernels are
  demo-scale); the invariants (cache, funnel, dedup, arena, bounded
  threads) are the scale-plane provisions for 500-line shaders:
  the arena is size-independent reuse, the cache key is the cone's
  canonical IR (not the kernel's size), and the funnel's early
  exits bound wasted gate work per candidate.

## The kernel matrix (v2.62)

| kernel | verdict | cut |
| --- | --- | --- |
| raymarch | ACCEPTED | 95.0% |
| raster | ACCEPTED | 86.7% |
| filter | ACCEPTED | 82.1% |
| tonemap | ACCEPTED | 92.9% |
| sdf | ACCEPTED | 90.1% |
| meshlet | ACCEPTED | 86.0% |
| volumetric | ACCEPTED | 76.0% |
| splat3d | incumbent stands (honestly: α is plane-fed — the constant-α matrix-power family is refused by the funnel) | — |

Plus the LILA pair exported as .ll texts — renderTileVecCore and
shadeHit — both lifting through the real ir_parse frontend and in
the ll battery.

## Honest limitations remaining

- the LILA pair lifts and runs but has no dedicated Tier-1 family
  yet (both are Σ-affine accumulate loops — the sliding-window SAT
  family's next targets)
- the packed plane still refuses branchy/store kernels (the scalar
  exec is the authority); predication inside the packed walk is
  future work
- --cascade's external toolchain steps (IRPGO/ThinLTO/BOLT) are
  absent in this sandbox — never simulated
- gfx-learned-rules.json currently persists the mining output's
  ids/hash; the rule bodies re-derive from the deterministic corpus
  (the full body serialization is the follow-up)
