# WORKLOG v2.61 — closing every logged limitation

Session date: 2026-12-19 (continuation of the v2.60 whole-frame
scale-up). The directive: four concrete fixes for the four honest
limitations the v2.60 WORKLOG logged. All shipped, all gated — the
suite is now 170/170 release tests + selftest PASS (160 preserved
untouched + 10 new).

## FIX 1 — meshlet, raster, tonemap now collapse through the gate

**The gap**: the three kernels stood as "incumbent honestly stands"
because their loops are not Σ/SAT/QuadRootGrid recurrences.

**The fix**: the LAST-WRITE-WINS collapse — the missing Tier-1
family. The structural contract (implemented in gfxsynth.rs): a loop
body whose every instruction reads only slots defined later in the
same iteration (or the induction var/args/consts/fields) carries NO
cross-iteration state, so the loop's output is fully determined by
its FINAL iteration — the affine cone's last grid point
(universal.rs's domain analysis: last = lo + (⌈(hi−lo)/step⌉−1)·step).
The transform pins the induction var at that point with a Const,
deletes the loop scaffolding, and hands the body to the 4-stage gate
like any other candidate. The feedback test (reads-before-def over
the flat order) is the safety: an accumulator loop like filter's
fails it and stays with its own family.

- raster·lastwrite: 105 steps → 14 ops (86.7% cut) — ACCEPTED
- tonemap·lastwrite: 113 → 8 (92.9%) — ACCEPTED
- meshlet·lastwrite: 57 → 8 (86.0%) — ACCEPTED

The matrix is now **7/7 ACCEPTED** (raymarch 95.0%, sdf 90.1%,
filter 82.1%, volumetric 76.0% unchanged). The meshlet/raster/
tonemap rewrites are the universal.rs affine-cone and dead-bit
analyses made executable, not just census lines — the directive's
"actually rewrite the emitted TileKernel IR".

## FIX 2 — the WGSL backend is naga-clean

**The gap**: helper sites emitted as `// helper` comments;
uncollapsed loops had no scaffolding; nothing validated.

**The fix** (wgsl_compute.rs rewritten):
- the four helpers lower to REAL WGSL fns — `fn dot2/pack_rgba/
  oct_decode/schlick` — whose u32 lane math is the exact
  eval_helper semantics, pinned by the `wgsl_lane_math_twin` test
  (1000 random pairs per helper, Rust twin == interpreter);
- `For` blocks emit structured `for (var sV = lo; sV < hi; sV =
  sV + step)` loops (the induction slot declared by the header —
  the interpreter's controller contract); `If` blocks emit real
  if/else;
- the whole pipeline — tile binning over `var<workgroup>`, the
  packed atomicMin visibility, the Jacobian mip, the AAA epilogue
  (aces/ggx/bayer4/sat/bloom over real bindings) — is emitted as
  valid WGSL with zero stubs. `validate_wgsl` runs naga's
  front::wgsl::parse_str + the Validator (Capabilities::empty());
  `naga_validates_all` proves all 7 kernels parse AND validate;
- the pipeline report carries the verdict ("naga: parse+validate
  PASS").

The 64-bit note, honestly documented in the header: WGSL has no u64
atomics, so the (depth << 32) | prim packing is realized in the u32
lane as (depth << 16) | (prim & 0xFFFF) — same order semantics,
half the lanes. Real naga validation caught two genuine emitter bugs
during the build: negative consts emitting as raw u64 two's-
complement literals (unrepresentable in u32 — fixed by width-
masking the literal) and an arg slot assigned without its var
declaration.

## FIX 3 — the true packed-SIMD oracle (13.46× measured)

**The gap**: the v2.60 batch plane amortized dispatch; the ratio
hovered near 1.

**The fix** (simdv.rs): the PackedEnv interpreter — every slot is a
`[u64; 8]` lane vector; `exec_packed` walks the program ONCE with
all 8 tuples evaluating in the lane-parallel arithmetic. The lane
loops are static-8 and array-shaped, so LLVM's auto-vectorizer
lowers them to SIMD register code.

- measured honestly: **6.80× debug, 13.46× release** (11.1ms scalar
  8-walks vs 826µs packed-1-walk on a 4096-iteration loop; printed
  in the test log, asserted only at the correctness floor);
- verdict parity pinned: packed_equiv ≡ batch_equiv ≡ the scalar
  battery on accept/reject/identity (the packed plane never changes
  a decision); lane-for-lane drift checks against the scalar exec;
- wired into gfxgate stage-1 as the fast path: a packed FAIL is
  FINAL (fail-closed), a packed pass re-confirms through the scalar
  battery — no acceptance ever rests on the packed plane alone;
- the honest limits: branchy kernels (Tk::If with lane-dependent
  conditions) and scalar Stores refuse the packed path (the scalar
  exec is the authority there); Field/Helper/Call sites gather per
  lane (the memory contract is pure, the indices are not).

## FIX 4 — the exact 2-D spherical-cap penumbra

**The gap**: volume.rs's 1-D projected wedge was the honest
approximation; the directive asked for the exact circle-circle
overlap.

**The fix**: `penumbra_fraction_exact` — the exact area form

  A = R²·acos(c1) + r²·acos(c2) − ½·sqrt((−d+R+r)(d+R−r)(d−R+r)(d+R+r))

in Q16.16: acos through the asin series (acos(x) = 2·asin(√((1−x)/2))
— s ≤ 1/√2 keeps the Maclaurin convergence; endpoints ±1 exact),
sqrt by the digit-pair integer method (shared from sdfsur.rs). The
form was derived and verified in Python against a 150k-sample Monte
Carlo disk sampler first (≤ 0.0022 across the grazing range) — the
same sweep in Rust passes against the 4096-sample deterministic
Halton disk reference (`exact_cap_vs_monte_carlo`). The endpoints
(disjoint/umbra/concentric) are exact; the v2.60 wedge remains as
the documented fallback with its overestimate band pinned
honestly (wedge ≥ exact, ≤ 4× + slack at grazing).

The Python-first discipline caught the classic traps before the
Rust did: the integer-division cosine flooring (c1 must scale by
2^16 before dividing) and the d=0 branch ordering.

## Verification state

- **170/170 tests green** (release profile; 160 preserved + 10 new)
- **soul selftest: PASS**
- **7/7 kernels ACCEPTED bit-exact through the 4-stage gate**
- naga parse+validate PASS on all 7 emitted compute shaders
- packed-SIMD verdict parity + the 13.46× measurement in the log
- the exact-cap form MC-pinned in Python AND Rust

## Honest limitations remaining

- the packed plane refuses branchy/store kernels (the scalar exec
  is the authority there) — widening predication into the packed
  walk is future work
- the emitted shader's control flow (the meshlet loop) is demo-scale;
  the real meshlet cull-fact hoisting feeds loop bounds at runtime
- naga validates the shader's STRUCTURE and types; the bindings'
  runtime contents (the SAT table, the mip pyramid) remain the
  host's contract
