# OmniOpt / SOUL (`omniopt-v2.62` + v2.62.1/v2.62.2 extensions)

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
cargo test --release          # 211 passed, 0 failed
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
| `renderTileVecCore` (`.ll`) | `wgsl` | `stage1 PASS(128 tuples) · stage2 PASS · stage3 PASS (3 frames, 0 diff) · stage4 PASS (90.8% cut) ⇒ ACCEPTED` — the Σ-index family: `acc += (i·k + j)` → `i·Σk + j·n` (Faulhaber degree-1, runtime coefficients), 65 steps → 6 ops | 7 statements, naga parse+validate PASS |
| `renderTileVecCore` (`.ll`) | `wasm-simd` | `ACCEPTED` (90.8% cut, same closed form) | 7 statements, naga parse+validate PASS |
| `shadeHit` (`.ll`) | `wgsl` | refused (floor-sum does not commute; under `--tolerance 1` with mined domains: `PERCEPTUAL floor-sum certified drift 4 LSB — NOT emitted`, the honest report line) | 9 statements, naga parse+validate PASS |
| `shadeHitBaked` (`.ll`, the baked-const variant) | both | **ACCEPTED** (floor-sum EXACT fold, 83.6% cut, 67 steps → 11 ops) | naga parse+validate PASS |
| `skinvBlend` (`.ll`, skin3's 4-bone blend + Q24.8 tail) | both | **ACCEPTED** (composed coefficient w·m·Σk + the exit-block tail, 72.2% cut, 36 steps → 10 ops) | naga parse+validate PASS |
| `presentTail` (`.ll`, finalByte's ACES+Bayer core) | both | **ACCEPTED** (k-invariant sum: LICM hoist + N·c, 88.8% cut, 161 steps → 18 ops) | naga parse+validate PASS |
| `ggxSpec` (`.ll`, the rational GGX) | both | **ACCEPTED** (v2.62.3: the computed-coefficient hoist Kahn-sorted + poison-parity semantics, 87.6% cut, 113 steps → 14 ops) | naga parse+validate PASS |
| `meshlet` (Mosaic corpus, host `display_epilogue.wgsl`) | `wgsl` | `stage1 PASS(128 tuples) · stage2 PASS · stage3 PASS (3 frames, 0 diff bytes) · stage4 PASS (86.0% cut) ⇒ ACCEPTED` | 6 statements, naga parse+validate PASS |
| `meshlet` | `wasm-simd` | `ACCEPTED` (86.0% cut) | 6 statements, naga parse+validate PASS |
| `raster` (Mosaic corpus, host `display_epilogue.wgsl`) | `wgsl` | `ACCEPTED` (86.7% cut) | 12 statements, naga parse+validate PASS |
| `raster` | `wasm-simd` | `ACCEPTED` (86.7% cut) | 12 statements, naga parse+validate PASS |

Soul's `.ll` frontend lifts both LILA pair kernels. v2.62.1 added the
Σ-index Tier-1 family (resynth.rs `collapse_index_sum`): an
`acc += f(k)` body whose term is exactly `a·k + b` with runtime
coefficients collapses to `a·Σk + b·n` — exact modular arithmetic
(the wrapping ring), which is why `renderTileVecCore` is now
ACCEPTED on both targets (90.8% cut). `shadeHit` is honestly refused:
its term is `⌊(n·k + l)/4⌋` and floor does not commute with sum —
Σ⌊f(k)/c⌋ has no straight-line closed form for runtime coefficients;
the family refuses rather than guessing, and the gate keeps the
incumbent. The Mosaic corpus kernels (`meshlet`, `raster`) are accepted,
but they are soul's reconstructed Tile-Kernel kernels, not a compiler kernel
taken from our generated WGSL.

## What is and is not wired into the render path

**The default render path is untouched; the OPT-IN bridge exists.**
`runtime/src`, `spec/render_spec.toml`, `hosting/include/lila.h`
contain no `omniopt`/`soul` references. In `compiler/src` the ONLY
surface is the isolated `opt/render_soul.rs` module + the `--soul-opt`
flag plumbing in `render.rs`/`main.rs` — all behind the flag (default
off; default builds are byte-identical, sha-pinned in the gate).
`lilac render --soul-opt` appends the SOUL-OPT LEDGER (the gate
verdicts + winners, the proven closed forms as documentation) to
generated_renderer.zig/.wgsl BEFORE the naga validation —
fail-closed. Wiring an ACCEPTED form into the ENGINE's own emitted
code still waits on the merge doctrine (Buffy's merge): the hook
ships the proof, not the splice.

Why the wiring rule blocks a merge:

1. Soul has no WGSL input frontend: `--in runtime/src/display_epilogue.wgsl`
   is rejected with `.ll rejected (line 0): no define found in input`. It only
   accepts `.ll` or built-in kernel ids; WGSL is accepted only as `--host`
   mining text.
2. On the LILA pair (`.ll`), `renderTileVecCore` is ACCEPTED on both targets
   (Σ-index closed form, verified by the 128-tuple + 3-frame gate), while
   `shadeHit` is honestly refused (floor-sum does not commute) and keeps its
   incumbent. The closed form is still not wired into the engine's own
   emitted kernel; the Mosaic-WGSL-frontend blocker (1) remains.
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


## v2.62.3 — the memory pass (measured)

| surface | before | after | proof |
|---|---|---|---|
| field_env plane builds | 32 (stage1) / 128 (stratified) per run — 3 Vecs + the SAT prefix math each | 1 per (name.len, width) key, clones thereafter | thread-local cache; suite green |
| packed_equiv plane builds | 8 (per batch chunk) | 1 per call | hoist; suite green |
| GfxCache disk | TRUNCATED each put (only the LAST verdict persisted — a correctness bug) | append; multi-record accumulation | cold-process double-HIT |
| GfxCache memory | unbounded map growth | bounded LRU 1024 (insertion-order deque) | cache_accumulates_and_binds test |
| engine `.render_cache` | one hash dir per render/style edit, never pruned | keep newest 8 (`LILA_RENDER_CACHE_MAX`; 0 = unbounded) | 12 distinct edits → 8 dirs |
| maxrss | — | 5.3 MB single kernel / 3.2 MB 8-kernel battery | /proc VmHWM sampler |

The render3d clip scratch (~1.4 MB bss) was audited and LEFT AS-IS:
it is indexed by tri over the full MAX3D_TRIS range — a shrink is
not provable without a max-concurrent-straddler bound (byte-identity
law). Poison parity is the v2.62.3 gate-semantics note: both sides
undefined on the same tuple = the shared trap (agreement);
one-sided = mismatch (fail-closed) — stage3 already had this; stage1
and the packed plane now match it.

## Slice E2 — in-process equivalence oracle in `lilac` (2026-12-25)

`omniopt-vdp` and EGGCORE are now linked into `lilac` as an in-process
equivalence oracle over LILA-SSA (`compiler/src/opt/equiv.rs`), never a
shell-out:

- Path deps in `compiler/Cargo.toml`: `omniopt-vdp` (existing
  `tools/omniopt/rust/crates/omniopt-vdp`) and `omniopt-egg`
  (`compiler/omniopt_egg/`, a thin crate compiling the existing
  `tools/omniopt/soul/src/{eggcore,vdpterm,latency}.rs` + minimal job types
  unchanged; `wasmtime::Instant` aliases `std::time::Instant` on native so no
  wasmtime dependency is added).
- `compile_source` keeps the pre-optimisation SSA module, runs
  `ssa_ctx::optimize`, then `equiv::check_and_repair(pre, post)`.
- One verdict per compared pair (`<fn>` original vs optimised; plus
  `<fn>@eggcore` when EGGCORE extracts a cheaper rewrite candidate via
  `extract_candidates` + `pareto_improves`): **PROVED** (certificate
  re-verified), **REFUTED** (witness replayed by an independent evaluator and
  must disagree; inputs logged), **BOUNDED-EQUIVALENT** (bound written in the
  verdict: exhaustive width w when full width >16, or sample step count), and
  **INCONCLUSIVE** (prover/fragment reason).
- **HARD RULE**: `omniopt-vdp` is integer-only (widths <= 16) and has no
  IEEE-754 theory. Any function/pair with f32/f64 (including E1 promoted f64
  transform/matrix chains) returns INCONCLUSIVE with the reason naming "no
  float theory" and the covering Chromium checks (`scripts/turbo_browser_oracle.mjs`
  and `transpiled_pixels_real`). Verbatim lowering is kept.
- **Auto-repair**: a REFUTED shipped pair restores the verbatim pre-optimisation
  function into the module and logs `[auto-repair] <function>: <reason>` in
  `BuildReport`. REFUTED never ships.
- `BuildReport` keeps its existing format and adds one `[equiv] <pair>: <verdict>`
  line per pair plus `[equiv] summary: compared=... PROVED=... BOUNDED-EQUIVALENT=...
  REFUTED=... INCONCLUSIVE=... auto-repaired=...`.
- Production Turbo Rush counts: 251 compared, PROVED 0, BOUNDED-EQUIVALENT 0,
  REFUTED 0, INCONCLUSIVE 251 (229 float-theory, 22 void-return / outside the
  pure-expression fragment), auto-repaired 0. That is the honest result: the
  game's value-returning functions all carry float chains, so the integer
  prover must refuse them and the Chromium oracle checks cover them.
- Unit leg (`cargo test --release --lib equiv::tests`): 5 tests — PROVED small
  integer identity, REFUTED with replayed witness, BOUNDED-EQUIVALENT at a
  stated 16-bit width, float INCONCLUSIVE naming no-float-theory + Chromium
  checks, and auto-repair restoring verbatim. Each has a deliberate sabotaging
  env corruption (`LILA_EQUIV_SABOTAGE=proved|refuted|bounded|float|repair`)
  that asserts "EQUIV SABOTAGE landed" and fails its test; all 5 landed+killed.


## Slice E3 — oracle coverage for real integer code (2026-12-25)

- **Range widths**: `opt/ranges.rs` results now feed
  `equiv::WidthInfo::from_ctx` (per-field narrowed widths, array element
  widths, `synth_width`); the oracle runs after `run_opt_passes` so `Ctx` has
  the narrowed widths. Declared/narrowed leaves are used in an interval width
  pass; width >16 is INCONCLUSIVE naming the width and the 16-bit limit;
  <=16 goes to `omniopt-vdp`. Exhaustive certificates below the natural SSA
  width become BOUNDED-EQUIVALENT with the bound stated; congruence and
  affine-ring are PROVED.
- **SSA rewrite pairs**: `ssa_ctx` records `IntRewrite` for integer
  constant/phi/branch folds (function, block, dst, kind, branch value, folded
  text). The oracle reconstructs the pre expression from the pre-module and
  compares it with the post constant/branch (`<fn>#const@b..`, `#phi@b..`,
  `#branch@b..`). Pure integer/bool expression roots are also compared pre vs
  post for every function (`<fn>#int@b..`, max 6 roots/fn), including integer
  code inside float functions; the whole-function float row still comes first
  and stays INCONCLUSIVE with "no float theory", verbatim lowering kept.
  `fsm`/`physics`/`soa` are AST/Ctx passes before SSA and do not rewrite the
  SSA module, so they are outside the SSA pair scope.
- **Turbo Rush**: compared=1351, PROVED=359 (width 16 `congruence-anf`),
  BOUNDED-EQUIVALENT=0, REFUTED=0, INCONCLUSIVE=992 (229 float "no float
  theory", 22 void/outside fragment, 741 width 17 >16); auto-repaired 0.
  Turbo has no integer const/phi/branch folds; the 359 are unchanged integer
  expression pairs at declared u16 width. Cart bytes unchanged (`4fdb38dd...`).
- **Integer fixture**: `tests/equiv/integer_oracle.lila`: compared=18,
  PROVED=8, BOUNDED-EQUIVALENT=0, REFUTED=0, INCONCLUSIVE=10 (widths 32/64,
  control-flow, void). Cart sha256 `fb5b39fa...`.
- **Auto-repair**: no natural REFUTED rewrite exists; test-only
  `LILA_SABOTAGE_FOLD=1` on the fixture produces 5 REFUTED replayed witnesses
  and 5 auto-repairs, cart byte-identical to the clean fixture. Synthetic,
  test-only, kept out of production.
- **Tests**: `equiv::tests` 8 tests (PROVED, REFUTED replayed, BOUNDED stated
  width, float INCONCLUSIVE, auto-repair, wide width reason, recorded const
  fold pair, recorded branch fold pair); 5 sabotage env corruptions landed and
  killed. Gates: `cargo test --release` 459 lib/195 bin PASS; state gate 90/90
  + 9/9; fp rules PASS; render gate ALL GREEN; browser pages PASS 182/0 (16/16
  sabotage, transpiled_calls 23/0 max ULP 1/2/8, pixels 100% 0/60/150); turbo
  full PASS 48/0 (oracle 24/24, trajectory 2600/2600 0 divergences, cart sha
  4fdb38dd..., HTML sha b331a246... unchanged).
