# WORKLOG v2.50 — the graphics-synthesis plane (universal lifting · three tiers · the zero-trust gate)

Session date: 2026-12-19 (continuation of the v2.41 idioms/probe work).
The directive: four changes, building the graphics-kernel synthesis
plane end to end on the real engine — normalize any graphics code to a
pure Tile-Kernel IR, discover optimizations through three escalating
tiers, and gate every rewrite behind a four-stage zero-trust verifier.

## 0. The rebuild context (this session's ground work)

The v2.41 archive ships `soul/` alone; the sibling VDP crate
(`rust/crates/omniopt-vdp/`) referenced by path was NOT in the zip.
Before any graphics work: Rust 1.100.1 installed to
`/home/z/.local/{rustup,cargo}`, and the vdp crate RECONSTRUCTED to
exactly the API `clean_synth.rs` consumes (Aegraph / DagNode / BinKind
/ IccPred / prove_equiv / verify / ProofOutcome), with the tiered
strategy the WORKLOGs describe: congruence closure → affine-ring
normalization (sound at ANY width: x·2 ≡ x+x closes with the
affine-ring certificate, exactly the selftest's pinned expectation) →
exhaustive tiny-bitvector (w ≤ 16, fail-closed). Random agreement is
NEVER `Proved` — it returns `Witnessed`, the contract the gate
enforces. The 56 v2.41 tests went green on the reconstruction BEFORE
any new code was written (56/56 + selftest PASS — the discipline held).

## 1. The Universal Graphics Lifting Frontend (Feature 1)

Five new modules, 14 tests:

- **`tile_kernel.rs`** — THE Tile-Kernel IR: a closed instruction set
  (Op/Const/Arg/Load/Store/Call) over width-masked slots, structured
  loops (`For`) and branches (`If`), plus the closed graphics
  primitives (`Prim::QuadRootGrid`, `Prim::SatLookup`) whose semantics
  are pinned by the module's own interpreter — the reference oracle
  the whole pipeline judges against. The interpreter's arithmetic is
  the engine oracle's exact semantics (the test pins interpreter ≡
  node-oracle bit-for-bit).
- **`ir_parse.rs`** — the `.ll` frontend: a zero-dependency streaming
  parser for the textual LLVM IR subset graphics compilers emit. It
  identifies the hot pixel loop STRUCTURALLY (induction phi + backedge
  br), lifts the body 1:1, and REFUSES anything outside the canonical
  forms with a precise line (extern calls, no loop, malformed phi
  arms). The define's parameter list becomes the kernel's ARG
  CONTRACT (arg i ↔ slot i — the gate's seeding contract), and the
  exit block's `ret %v` names the register live-out when the loop
  stores nothing.
- **`slicer.rs`** — the 15-to-60-op pure slicer: flattens the loop
  body, cuts at CLEAN boundaries (a dst with no downstream consumer
  outside the window), records each slice's ins/outs/frees, and tags
  stages by op histogram (Visibility/Intersection, Surface
  Lighting/Shadow, Tone-Map/Color Pack — the directive's A/B/C
  taxonomy). The audit invariant: Σ slice ops == flattened ops —
  nothing lost, nothing duplicated.
- **`tile_lifter.rs`** — the 8-lane lift: duplicates the scalar DAG
  across (x+0..x+7) with uniforms shared — the lane offset is an ADD
  over the shared x, so the finite-difference axioms are visible
  INSIDE one DAG. Lane-invariant subterms are counted once (the CSE
  the e-graph then performs); the tile's cost10 is honestly compared
  against 8× scalar (sharing is a discovered win, not an assumption).
- **`shader_bridge.rs`** — host-uniform mining: const/let/uniform/WGSL
  bindings, clamp ranges, explicit interval directives; power-of-two
  detection; (W, H) → the frame contract. Facts are (name, value |
  [lo,hi], pow2) triples — the "known value intervals" injected
  downstream.

## 2. The Three-Tier Discovery Engine (Feature 2)

- **Tier 1 — `resynth.rs` (4 tests)**: induction-variable
  classification (Scanline / RayMarch / Σ-accumulator successor and
  accumulator forms distinguished structurally), the arithmetic-series
  closed form Σ = n·a + d·n(n−1)/2 (numerically verified against
  bruteforce × 2000 before the Rust was trusted), the SAT integral
  image (build + box query, pinned against bruteforce over 1×1/2×2/3×3
  boxes), and the QuadRootGrid primitive replacing N march steps with
  one closed-form intersection (the parabola-direction-aware entry
  root — the bug my first version had, caught by the test).
- **Tier 2 — `crosslane.rs` (6 tests)**: the delta-axiom emitter —
  f(x+k) ≡ f(x) + k·slope for structurally-affine f, each rule
  numerically proven over 200 random + 16 corner points before
  emission (x·x correctly yields NOTHING); the SWAR algebra — the
  even/odd 16-bit split add (lane-exact, verified × 2000) and the
  lane-isolation composition law; the reciprocal-multiply family with
  EXHAUSTIVE domain search (find_magic(255, 0xFFFF) → verified for
  every x ≤ 65535); the sign-guarded squared comparison with its
  honest domain tag (x,τ ∈ [0, 2^16) — the wrap break pinned by the
  test). The split: cost-cutting identities feed the learned-rule
  library; the delta discoveries are the REPORT (their value is the
  tile-level CSE, realized by the e-graph's shared-subterm walk, not
  as standalone rules).
- **Tier 3 — `target.rs` (5 tests) + `stochastic.rs`**: the
  target-parameterized cost model — wasm-simd128 (sel=1 the bitselect
  win; div ×2 the no-hardware-div penalty), avx2-neon (the vfmadd
  fusion: add(mul(a,b),c) prices as one 2-unit op, child mul
  discounted), wgsl (select=1, the divergence penalty +2/level on
  nested icmp chains). The acceptance band: strictly better target
  cost AND generic latency within +2. The plateau-crossing mutation
  operators (re-association, branch→mask collapse, poly-shift) joined
  the stochastic roulette as the FALLBACK when the drawn arm finds
  nothing — the original 8-arm draw order is untouched (v2.41's
  bit-determinism preserved: the selftest's plateau walk still
  crosses its ridge, selftest PASS).

## 3. The Zero-Trust Gate (Feature 3) — `gfxgate.rs` (6 tests)

Four stages, all must pass, a fail ships NOTHING:
1. **ORACLEFLAT graphics corners** — the directive's exact tuple list
   made concrete: (0,0)/(W−1,H−1), t=0/t<0/±∞/NaN/−0.0 bit patterns,
   0x00-black/0xFF-white/alpha 0/1/255, grazing disc ≈ 0, filled to
   64+ with the deterministic SplitMix64 battery. Only the kernel's
   ARG-CONTRACT slots are seeded (internal state is the kernel's own).
2. **VDP static equivalence** — both trees lowered into the vdp plane;
   Proved required, Witnessed accepted only under --tolerance 1-lsb,
   loop-carried accumulators honestly REFUSED the pure-tree form
   (stages 1+3's interpreter differential owns the loop collapses).
3. **Full-frame render diff** — 3 deterministic frames (camera sweep,
   empty scene) through both programs; 0 differing bytes required.
4. **A/B cost gate** — median-of-3 measured steps; > 1.5% cut.

**The gate caught two real bugs live during development** — the
zero-trust thesis demonstrated on its own builders: (a) a hand-written
`.ll` whose accumulator referenced the induction var instead of itself
(the closed form correctly REFUSED it), and (b) a collapsed candidate
reporting the WRONG out slot (value-equal but contract-broken — caught
at tuple 1 of stage 1). Both were fixed in the inputs, not the gate.

## 4. The gfx-synth CLI + the four kernels (Feature 4)

- **`gfxsynth.rs`** — the pipeline driver: parse → host-mine → slice →
  tile-lift → tier1 → tier2 → tier3 ranking → 4-stage gate → the
  human report. CLI: `soul gfx-synth --in <kernel.ll|id|-> [--host
  <host.ts>] [--target wasm-simd|avx2|wgsl] [--tolerance 0|1]
  [--report <path>]`.
- **`gfxkernels.rs` (5 tests)** — the four diverse kernels the
  directive names, each in TileKernel AND textual .ll form (lifted by
  the real frontend): RAYMARCH (sphere tracing, the QuadRootGrid
  collapse target), RASTER (barycentric edge functions + the scanline
  address), FILTER (the 9-tap box sum, the SAT/series target), TONEMAP
  (exposure curve with /255 + unorm8 clamp — the magic-multiply
  target, exhaustively verified in-domain).

**Live CLI results** (bit-exact tolerance, full gate):
- raymarch: 161 steps → 8 ops (95.0% cut) — ACCEPTED
- filter: 28 steps → 5 ops (82.1% cut) — ACCEPTED
- the .ll end-to-end (filter_ll via the real parser): 64 steps → 5
  ops (92.2% cut) — ACCEPTED
- raster/tonemap: no recurrence collapse class fires — the incumbent
  stands (honest: these kernels are already flat; their wins are the
  Tier-2 slice rewrites, reported in the tier2 library line)

## Test & verification state

- **99/99 tests green** (v2.41: 56 → +43 new), release profile, 214s
- **soul selftest: PASS** (the v2.41 invariants all hold — the
  plateau-walk determinism pin included)
- every closed form / magic number / SAT identity numerically
  verified BEFORE the Rust was written or by dedicated tests (the
  WORKLOG discipline)
- the two live gate catches documented above

## Deliverables

- `soul/src/tile_kernel.rs`, `ir_parse.rs`, `slicer.rs`,
  `tile_lifter.rs`, `shader_bridge.rs` — Feature 1 (the frontend)
- `soul/src/resynth.rs` — Tier 1 (loop & recurrence collapse)
- `soul/src/crosslane.rs` — Tier 2 (cross-pixel & algebraic)
- `soul/src/target.rs` + the `stochastic.rs` mutation arm — Tier 3
- `soul/src/gfxgate.rs` — the 4-stage zero-trust gate
- `soul/src/gfxsynth.rs` + `main.rs` wiring — the pipeline + CLI
- `soul/src/gfxkernels.rs` — the four diverse kernels + .ll battery
- `rust/crates/omniopt-vdp/` — the RECONSTRUCTED vdp crate (the
  archive omitted it; the engine's proof gate now runs on a
  reconstructed, fail-closed implementation)
- `download/omniopt-v2.50-source.zip` — the full refreshed tree
- `download/gfx-synth-demo.txt` — the four CLI runs' captured output

## Honest limitations (documented, not hidden)

- raster/tonemap ship no whole-loop collapse — their loops are not
  recurrence-shaped; their wins are Tier-2-level (reported, gated per
  slice when candidates exist)
- Stage 4 measures deterministic interpreter steps, not wall time —
  the real harness's median-of-3 frame timing plugs into the same
  verdict shape
- the .ll frontend accepts the canonical pixel-loop family (one
  self-backedge, induction phi, straight-line body); multi-block
  branch webs refuse with a line, per the strictness discipline
- the vdp reconstruction is behaviorally pinned by the 56 v2.41
  tests + selftest, not line-identical to the original crate (which
  was never in the archive)
