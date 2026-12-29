# Morning Summary — 2026-12-13

**Project version: 1.0.0** — released 2026-12-15.

## Run 2026-12-29 — F5a: native f32 arithmetic/transcendental kernels (F2b) + F4 gate re-runs

- **Job 1 (re-run five F4 gates on HEAD `ecde168`, before Job 2 edits)**:
  `test_fp_rules.sh` PASS; `render_gate.sh --strict` ALL GREEN (mosaic 26/26);
  `test_fp_native.sh` PASS (4,000,000 comparisons 0 mismatches, 3/3 sabotage
  ftz/nan/swap, goldens 90/90 + 9/9, AOT C:OK LLVM:OK; FP_NATIVE on 1,173,527 B
  / off 1,190,259 B delta 16,732); `test_fmathex.sh` PASS (34/34 <=0.5 ULP,
  5/5 sabotage legs, 30/30 non-fixed rows 0 bit changes, VM==C AOT==LLVM AOT,
  Wasm kernel 680,000 checks 0 mismatches, F2 on 1,173,527 B / off 1,128,646 B);
  `test_fmathex_speed.sh` PASS (on 434.2 ms / off 209.1 ms, ratio 2.08x, noisy).
  No Job 1 failure; no fix needed.
- **Job 2 (native f32 kernels)**: added `runtime/src/fmath32_df.zig`
  (double-float f32 base, ~48 bits; twoSum/quickTwoSum/twoProd via explicit
  `ff.fmaRaw32`, add/sub/mul/div/divF/sqr/sqrt/roundI32/scalePow2/
  dfScalePow2/scaleRound; all arithmetic locked f32 ops), `fmath32_trig.zig`
  (sin/cos/tan: 4-chunk pi/2 reduction + 2048-bit Payne-Hanek for huge args),
  `fmath32_invtrig.zig` (asin/acos/atan2: DF minimax polys, normalized-ratio
  atan2 with exact tiny-ratio handling), `fmath32_explog.zig`
  (exp/exp2/log/log2/pow/sinh/cosh/tanh: 16-entry exp and 32-entry log DF
  tables + degree-7/atanh polys), `fmath32_misc.zig` (hypot scaled DF sqrt,
  cbrt DF Newton, fmod exact integer remainder). `ffast.zig` added
  `fmaRaw32` (FP_NATIVE-honouring; the only new `@mulAdd` site, in ffast).
  `fmath64.zig` f32 entry points now call the native f32 kernels behind
  `F2_KERNELS` (fallback `fb.*F32` when off); no binary64 value/op in any f32
  kernel. f32 add/sub/mul/div/sqrt/eq/lt/le remain direct `ffast` locked f32
  hardware ops (VM `OP_F32_*` and AOT bridge `lila_f32_*`); FP lock unchanged
  (FTZ=0, DAZ=0, RNE; no x87, no `-ffast-math`, no implicit FMA).
- **Accuracy (mpmath 20,000 inputs/op, edges included; f32 rows, real worst
  ULP from `test_fmathex.sh`)**: sin 0.499989, cos 0.499979, tan 0.499999,
  asin 0.499991, acos 0.499952, atan2 0.499976, exp 0.499983, exp2 0.499999,
  log 0.499961, log2 0.499971, pow 0.500000 (displayed; over_0.5=0),
  sinh 0.499988, cosh 0.499995, tanh 0.499979, hypot 0.499901, cbrt 0.499992,
  fmod 0.000000. **34/34 rows <=0.5 ULP**; all f64 rows unchanged from F4
  (0.499849..0.499995, fmod 0).
- **Bit changes vs f64 route** (`fmathex_bits.py --enforce`, fixture 34 rows x
  20,000): **all 17 f32 rows 0 changed bits**; only the four fixed f64 rows from
  F4 changed (asin 526, acos 4747, atan2 3027, hypot 1091; total 9391), exactly
  as before. No golden hash moved; no gate text assertion loosened.
- **Speed** (`test_fmathex_speed.sh`, ReleaseSafe, shared noisy VM): existing
  on/off bench on median 327.6 ms (298.0-409.0), off 94.2 ms (75.9-117.8),
  pair-delta +241.6 ms, **ratio 3.48x** (target <=3.0x noted, fail bar 4.0x
  passes). New per-op f32-vs-f64, 5 interleaved pairs each, all deltas printed:
  sin f64 78.88 / f32 89.90 ms ratio 1.14x deltas [-4.70 +30.12 -3.40 +64.75
  +12.23]; cos 68.60 / 86.61 ratio 1.26x [+1.14 +7.81 +21.00 +25.97 +15.92];
  exp 80.53 / 81.83 ratio 1.02x [+9.72 +13.83 -20.00 +10.20 +5.30];
  log 65.33 / 68.96 ratio 1.06x [+3.63 -19.01 -0.32 +5.91 +6.62];
  pow 76.00 / 104.89 ratio 1.38x [+14.50 +19.16 +10.14 +34.96 +37.59].
  Speed sabotage leg: 2k volatile loop in f32 `expF32` landed -> rc=1
  `F32F64_SPEED_FAIL op=exp ratio=8.97x` (all 5 deltas +471.94..+668.60).
- **Wasm size** (`wasm.zig` ReleaseSmall simd128): F2_KERNELS on 1,224,329 B,
  off/std.math 1,128,646 B, delta +95,683 B; FP_NATIVE on 1,224,329 B / off
  softfloat 1,244,789 B, delta 20,460 B. Fresh Wasm SIMD build refreshed
  tracked twins `web/lila.wasm` and `runtime/wasm.wasm` = 1,224,329 B sha256
  `a905ad6dfcf7701f84393e25c28d70a87fa7cc5837d5ee8d32f809f81cd3033b`;
  `node scripts/wasm_abi_test.mjs` 241 passed / 0 failed.
- **Gates (current tree)**: `cargo test --release` 461 lib + 195 bin pass
  (2 ignored); `test_state_gate.sh` 90/90 hashes + 9/9 snapshots; `test_fp_rules.sh`
  PASS; `render_gate.sh --strict` ALL GREEN (mosaic 26/26); `test_fp_native.sh`
  PASS; `test_fmathex.sh` PASS (6/6 sabotage legs landed+rc=1: existing a-e plus
  new f32 `PIO2_CHUNKS` top chunk +1 bit -> `MISMATCH f32`; 34/34 ULP; bit
  fixture; VM==C AOT==LLVM AOT; Wasm kernel 680,000 checks 0 mismatches;
  goldens 124 verified); `test_fmathex_speed.sh` PASS (on/off + f32-vs-f64
  per-op pairs + speed sabotage landed+killed rc=1); `test_ddmath.sh` PASS
  (3/3 sabotage); `test_abi_v3.sh` PASS 3/3 corruption legs (15 checks).
  Golden hashes/snapshots unchanged (zero drift).
- **NOT VERIFIED**: ARM64 runtime execution; full engine Wasm execution of a
  `.libyte` cart in node/browser (kernel Wasm surface and `wasm_abi_test.mjs`
  run; fresh engine wasm built and sized); speed numbers are noisy shared-VM
  medians (interleaved pairs shown); no browser end-to-end run in this slice.

## Run 2026-12-28 — F2a: fast bit-exact transcendentals + 0.5 ULP f64 inverse/hypot

- **Built**: kept the F2 IEEE-only kernel surface (no std.math/libm/@mulAdd outside
  `ffast.fmaRaw64`; no F3 double-double engine feature, no stack widening) and
  rewrote the hot paths for speed while keeping correctly rounded bits:
  - `fmath64_explog.zig`: 128-entry DD tables for `2^(j/128)` and `log(1+j/128)`;
    table reduction r = x - n*ln2/128 (DD) with degree-6 Estrin exp polynomial
    (1/n!, n=0..6) and degree-7 atanh log polynomial (4 terms, Estrin in f^2);
    `exp2`, `log2`, `pow`, and the hyperbolic normal path reuse the fast table
    exp; `scaleRound` normal path uses exponent-bit scaling. 64-entry table
    version was the first measured step, then 128-entry+Estrin.
  - `fmath64_trig.zig`: 23-term DD Taylor loops replaced by 9-coefficient
    Chebyshev minimax DD polynomials (sin error 8.1e-25, cos 1.5e-23) with
    Estrin even/odd evaluation; tan shares one sin/cos evaluation; ddDiv uses
    direct `/` + residuals instead of 6 Newton reciprocal steps; table-based
    reduction splits pi/2 into exact-product f64 chunks (`PIO2_SMALL`: 3×50-bit
    chunks for |x|<8, k<8; `PIO2_MED`: 5×33-bit chunks for |x|<2^20, k<2^20),
    successive DD subtraction; huge args keep the exact 2048-bit Payne-Hanek
    table.
  - `fmath64_invtrig.zig`: DD minimax paths: asin/acos use asin(x)=x+x^3*P(x^2)
    (N=18 Chebyshev, err 1.8e-23) and the sqrt((1-|x|)/2) identity for |x|>=0.5;
    atan2 uses DD ratio + atan(r) N=17 polynomial (err 4.9e-25) with pi/4
    reduction + exact quadrant/sign handling; tiny ratios use correctly rounded
    division. All F2 special-case branches/bits kept.
  - `fmath64_misc.zig`: hypot uses scaled squares DD, correctly rounded
    sqrtSmall plus DD residual correction, and a DD scale-round that handles
    normal/subnormal/overflow rounding correctly.
  - `fmath64.zig`: fixed ReleaseSafe f64 subnormal narrowing (`f64ToF32Bits`
    exp==0 used an invalid shift) -> signed zero; bit fixture confirmed 0
    changes after the fix.
- **Speed** (`scripts/test_fmathex_speed.sh` -> `fmathex_speed.py`, same
  `demo/bench_fmathex.lila`, runner ReleaseSafe mem_mb=2, 200 frames, 7
  interleaved pairs, F2_KERNELS on vs off/std.math): F2 on median 189.3 ms
  (176.5-224.2), off median 74.4 ms (66.6-84.2), median pair-delta +114.9 ms,
  **measured ratio 2.54x** (target <=3.0x, fail bar >4.0x) — down from F2 10.03x.
  Stage comparison in one interleaved 7-pair/100-frame run (noisy VM; medians,
  speedup vs F2 base): F2 base 893.4 ms (1.00x); + exp/log/pow table64 +
  f64ToF32 fix 482.6 ms (1.85x); + trig minimax/Horner + direct ddDiv 350.3 ms
  (2.55x); + exp/log table128+Estrin + trig Estrin 277.4 ms (3.22x);
  + trig table reduction + accuracy fixes (final) 265.2 ms (3.37x). Final
  per-op bench-input profile (ReleaseSafe native lib, best of 3, ns/op):
  f64 sin 63.9, cos 61.2, exp 62.7, log 61.2, pow 156.4; f32 sin 73.3,
  cos 70.7, exp 80.3, log 82.8, pow 178.3. f32 still shares f64 kernels with
  exact RNE narrowing (true f32 kernels not added; conversion overhead is
  ~10-20 ns/op and speed target already met).
- **Accuracy** (`scripts/fmathex_ulp.py`, mpmath 20,000 inputs/op, edges
  included): **34/34 rows <= 0.5 ULP**. Fixed f64 rows: asin 0.776258 ->
  0.499985, acos 1.152355 -> 0.499982, atan2 1.231905 -> 0.499849,
  hypot 0.795648 -> 0.499908. Unchanged rows keep F2 maxima (all <=0.5):
  f64 sin 0.499990 cos 0.499966 tan 0.499967 exp 0.499979 exp2 0.499917
  log 0.499987 log2 0.499995 pow 0.499990 sinh 0.499983 cosh 0.499993
  tanh 0.499943 cbrt 0.499984 fmod 0.000000; f32 max 0.500000 (pow displayed,
  over_0.5=0), all others <=0.499999. Gate assertion tightened to all 34 <=0.5
  (no allowed misses).
- **Bit identity** (`scripts/fmathex_bits.py`, fixture
  `runtime/test_data/f2_kernel_bits.bin` captured from F2 `fb9f18e`, 34 rows x
  20,000): 30/30 non-fixed rows changed 0 bits; only the four fixed f64 rows
  changed: asin 526/20000, acos 4747, atan2 3027, hypot 1091; every changed
  result moved by exactly 1.000 ULP vs exact (max_delta=mean_delta=1.000;
  changed-row new max 0.499952/0.499972/0.499703/0.499908). All f32 rows 0
  changes. `BITS_CHECK_OK`, `rows=34 total_changed=9391`.
- **Backend identity/Wasm**: VM == C AOT == LLVM AOT (`C:OK LLVM:OK`,
  `PASS 1 FAIL 0`); Wasm kernel in node 680,000 calls, `wasm_mismatches=0`,
  `WASM_CHECK_OK`; Zig golden/canonical-NaN/edge `All 4 tests passed`.
  `test_fmathex.sh` PASS with 5/5 sabotage legs landed+rc=1: (a) PIO2.hi 1-bit
  `MISMATCH`; (b) LN2_HI last-digit `ULP_FAIL` (f64 log 3932160.183840);
  (c) bridge exp -> std.math cross-backend FAIL; (d) atan2 NaN un-canonicalized
  `NaN check failed`; (e) NEW: disable small-band table reduction
  (`PIO2_SMALL` loop removed) -> `MISMATCH` rc=1. Gate now also checks the F2
  bit fixture (`BITS_CHECK_OK`) and tightened ULP.
- **Wasm size** (`wasm.zig` ReleaseSmall simd128): F2_KERNELS on 1,173,244 B,
  off/std.math 1,128,270 B, delta +44,974 B. FP_NATIVE on 1,173,244 B vs off
  softfloat 1,189,892 B, delta +16,648 B.
- **Gates**: `cargo test --release` 461 lib + 195 bin pass (2 ignored);
  `test_state_gate.sh` 90/90 hashes + 9/9 snapshots; `test_fp_rules.sh` PASS;
  `render_gate.sh --strict` ALL GREEN; `test_fp_native.sh` PASS (4,000,000
  comparisons 0 mismatches, 3/3 sabotage, AOT fixture C:OK LLVM:OK);
  `test_fmathex.sh` PASS; `test_fmathex_speed.sh` PASS (2.54x); preflight
  goldens 124 files zero drift. Golden hashes/snapshots unchanged; no gate text
  assertion loosened; no golden re-recorded.
- **NOT VERIFIED**: full engine Wasm execution of a `.libyte` cart in node
  (kernel Wasm surface executed and compared; engine built + sized); ARM64
  runtime execution; speed numbers are from a noisy shared VM (interleaved
  pairs, fail bar 4.0x); true f32 arithmetic kernels not added; no F3
  double-double feature and no stack widening (F4).

## Run 2026-12-28 — F2: bit-exact transcendentals (0xFE11 MATH_EXT ids 15..48 + f32/f64 kernels)

- **Built**: `runtime/src/fmath64.zig` dispatcher + `fmath64_{trig,invtrig,explog,misc}.zig` kernels for both f32 and f64 (sin, cos, tan, asin, acos, atan2, exp, exp2, log, log2, pow, sinh, cosh, tanh, hypot, cbrt, fmod), using only locked IEEE +,-,*, explicit `ffast.fmaRaw64` (the only `@mulAdd`, in `ffast.zig`), comparisons and integer bit work; canonical NaNs; explicit edge handling; huge f64 trig args reduced over the full range. f32 routes through f64 kernels with exact RNE bit narrowing. `fmath_fallback.zig` (`std.math`/@builtins) selected by new `F2_KERNELS=false` profile knob (default true) for Wasm on/off + speed baseline. Spec `[[math_ext]]` rows extended to 49 (F1 0..14 unchanged, F2 15..31 f32 and 32..48 f64 in the order above); generated Rust/Zig constants and registry/gates regenerated by `cargo build --release` (F1 `MATH_EXT_LAST=14` pin kept, `MATH_EXT_LAST_F2=48`). Arms in `vm.zig`, `opt/cbackend.rs`, `opt/llvm_backend.rs` (F2 names via `f2_ids` aliases so the F1 gate's 15-name pin stays 15/15); bridge exports + C prototypes for all 34 leaves. Source builtins `fsin,fcos,ftan,fasin,facos,fatan2,fexp,fexp2,flog,flog2,fpow,fsinh,fcosh,ftanh,fhypot,fcbrt,ffmod` plus F1 basic `fabs,ffloor,fceil,ftrunc,fround,fmin,fmax,fma` in both stack codegen and SSA module-builtin lowering. Legacy `lila_f64_sin/cos` and VM `OP_F64_SIN/COS` now route to the F2 kernels. New fixtures `demo/fmathex_probe.lila` (20,000 inputs/op, all 49 MATH_EXT sub-ops, per-op sum + last-result + NaN-payload arrays; loop runs in `update()` so AOT executes it), `demo/fmathex_sabotage_probe.lila` (single `fexp(0.503d)`), and `demo/bench_fmathex.lila`.
- **Accuracy (mpmath 1.4.1, 20,000 inputs/op incl. edges, real numbers)**: 30/34 op/width pairs <= 0.5 ULP. All f32 ops <= 0.5 ULP (pow max 0.500000, displayed 6 dp; over_0.5=0). f64: sin 0.499990, cos 0.499966, tan 0.499967, exp 0.499979, exp2 0.499917, log 0.499987, log2 0.499995, pow 0.499990, sinh 0.499983, cosh 0.499993, tanh 0.499943, cbrt 0.499984, fmod 0.000000. **Target misses (honest)**: f64 asin 0.776258 (526/20000 >0.5), acos 1.152355 (4747/20000), atan2 1.231905 (3027/20000), hypot 0.795648 (1091/20000). Gate threshold is 1.25 ULP with only these four allowed above 0.5 and prints TARGET-NOTE; kernels were not further improved in F2.
- **Identity**: `demo/fmathex_probe.lila` (all 49 sub-ops, 20,000 inputs/op, 1 frame) `C:OK LLVM:OK`, `PASS 1 FAIL 0` (VM == C AOT == LLVM AOT); generated C AOT contains 176 math leaf calls across the lowered `update`/`step*` fns. Wasm kernel build executed in node over the same 20,000 inputs/op set: 34 op/width rows x 20,000 = 680,000 evaluations, `wasm_mismatches=0`, `WASM_CHECK_OK`. Zig golden/canonical-NaN/edge suite `All 4 tests passed`. New gate `scripts/test_fmathex.sh` PASS, 4/4 anti-vacuous legs landed+killed (rc=1): (a) PIO2.hi ...2D18->...2D19 `MISMATCH`; (b) LN2_HI ...39ef->...39e0 f64 exp max 14983.279517 / log 30.443246 `ULP_FAIL`; (c) bridge `lila_f64_exp` -> std.math `C:FAIL`/`LLVM:FAIL` cross-backend rc=1; (d) f64 atan2 NaN payload -> `0x7FF8000000000001` `NaN check failed` rc=1.
- **Wasm size** (`wasm.zig` ReleaseSmall simd128): F2_KERNELS on 1,142,579 B, off (std.math fallback) 1,128,270 B, delta +14,309 B. (`FP_NATIVE` on 1,142,579 B vs off softfloat 1,155,574 B; delta 12,995 B.)
- **Speed** (`demo/bench_fmathex.lila`, runner ReleaseSafe mem_mb=2 built from this tree, 200 frames, 7 interleaved pairs, noisy VM): F2 on median 772.7 ms (range 681.9-1020.6) vs F2 off/std.math 77.1 ms (68.4-116.1); median pair-delta +697.4 ms, ratio 10.03x slower; earlier 100-frame 5-pair read 375 ms vs 58 ms (6.5x). Expected cost of bit-exact software kernels vs host libm.
- **Gates**: `cargo test --release` 461 lib + 195 bin passed (2 ignored); `test_state_gate.sh` 90/90 hashes + 9/9 snapshots; `test_fp_rules.sh` PASS; `render_gate.sh --strict` ALL GREEN; `test_fp_native.sh` PASS; `test_fmathex.sh` PASS; preflight goldens 124 files zero drift. **NOT VERIFIED**: full engine Wasm execution of a `.libyte` cart in node; ARM64 execution; four f64 ops above the 0.5 ULP target (real numbers above).

## Run 2026-12-28 — F1: native hardware floats (0xFE11 MATH_EXT + locked hardware f32/f64)

- **Built**: `MATH_EXT` at 0xFE11 (spec-generated, form u8/none/none, sub-id in `a`: 0 F64_FMA, 1..7 f32 min/max/abs/floor/ceil/trunc/round, 8..14 f64 family); secondary switch in vm.zig/cbackend.rs/llvm_backend.rs; loader decodes `a`. f64 `fma()` source path lowers to OP_MATH_EXT sub 0. ffast routes the F1 ops to locked hardware; `FP_NATIVE` knob (default true) switches to pure-integer `softfloat.zig` oracle (restored, plus `test_softfloat_ops.zig` self-check). Bridge exports + C prototypes for all new leaves; RAII `fpenv.guard()` on engine.frame(), lila_init() (native + wasm), lila_call_fn() with x86 MXCSR + ARM64 FPCR save/clear/restore (FTZ=0, DAZ=0, RNE). canonF32/canonF64 NaN canonicalization at boundaries; fabs32 now canonicalizes NaN.
- **Numbers**: differential 100,000 patterns/op, 4,000,000 comparisons, 0 mismatches; VM MATH_EXT 15 sub-ops x 2000 = 30,000 checks, 0 mismatches; oracle self-test mismatches=0; sabotage legs landed+killed: ftz 133,131 / nan 2,426 / swap 60,125 mismatches (rc=1). Golden hashes 90/90 + snapshots 9/9 unchanged.
- **Wasm**: `wasm.zig` ReleaseSmall on 1,094,278 B (`6a9be730…c99c6`) vs off 1,105,774 B (`425ccfcf…176a2`), on 11,496 B smaller; pinned `web/*.wasm` untouched.
- **Speed** (600 frames, 7 interleaved pairs, noisy): bench_f32 1899 -> 1428 ms (1.33x; earlier pair run 1.52x); bench_f64 2235 -> 1384 ms (1.61x; earlier 1.88x). Pre-slice HEAD medians bench_f32 1473 / bench_f64 1228 ms: f32 within noise, f64 +12.7% observed (noise/code layout suspected; guard is 2 asm ops/frame).
- **Gates**: cargo test --release 461 lib + 195 bin PASS; test_state_gate.sh 90/90 + 9/9 PASS; test_fp_rules.sh PASS; render_gate.sh --strict ALL GREEN; new `scripts/test_fp_native.sh` PASS (incl. AOT fixture C:OK LLVM:OK, ARM64 cross-build, Wasm on/off sizes). **NOT VERIFIED**: Wasm execution in node/browser; ARM64 runtime execution of FPCR lock. New suites registered in `preflight_harness.sh` under `test_fp_native.sh`; no gate text assertion loosened, no golden re-recorded.

## Run 2026-12-25 (c) — Slice E3: equivalence oracle covers real integer code (range widths + SSA rewrite pairs)

- **Passes routed**: `opt/ssa_ctx` integer `const`/`phi`/`branch` folds now
  record `IntRewrite { function, block, dst, kind, branch_val, folded }` in
  `Report.int_rewrites`; the oracle reconstructs the pre expression from the
  pre-module and compares it with the post constant/branch value under the
  E3 width policy (labels `<fn>#const@b..`, `<fn>#phi@b..`, `<fn>#branch@b..`).
  `opt/ranges.rs` (bit-width synthesis) feeds declared/narrowed field widths,
  array element widths and `synth_width` into `WidthInfo`; expression-level
  integer/bool roots (add/sub/mul/and/or/xor, bool ops, eq/ne, integer casts,
  global/constant-index array loads, params/constants) are extracted from real
  LILA-SSA in every function (including integer expressions inside float
  functions) and compared pre vs post (`<fn>#int@b..`, max 6 roots/fn). The
  oracle now runs after `run_opt_passes` so range widths are available; float
  whole-function rows still run first and stay INCONCLUSIVE with "no float
  theory". `opt/fsm.rs`, `opt/physics.rs`, `opt/soa.rs` are AST/Ctx passes that
  run before SSA and do not produce SSA rewrite pairs; they remain outside the
  SSA oracle scope.
- **Width policy**: interval bit-width over integer operations with leaves at
  declared/narrowed width (u16 global/array in Turbo; range-synthesized width
  for optimized fixture), constants exact, maximum over intermediates; width
  >16 is INCONCLUSIVE with the width and "exceeds exhaustive prover limit 16"
  in the reason (no guessed width); <=16 goes through `omniopt-vdp`. Exhaustive
  certificates narrower than the natural SSA width are BOUNDED-EQUIVALENT with
  the bound stated; congruence/affine-ring certificates are PROVED.
- **Turbo Rush production counts**: `compared=1351 PROVED=359
  BOUNDED-EQUIVALENT=0 REFUTED=0 INCONCLUSIVE=992 auto-repaired=0`.
  Breakdown: 251 whole-function rows = 229 float ("no float theory") + 22
  void/outside-fragment; 1100 integer expression/rewrite pairs = 359 PROVED
  (`congruence-anf`, width 16) + 741 INCONCLUSIVE at width 17 (wider chains
  such as `base + N`, no guessed answer). Turbo Rush has zero integer
  const/phi/branch folds, so the 359 PROVED rows are unchanged integer
  expression pairs proved at declared u16 width; no rewrite the tree ships was
  refuted. `game.libyte` is byte-identical to the pinned artifact
  (`4fdb38ddf557de7fdd5372923088780242dee9a1a4c5bbffc9f0ca47ced98bea`).
- **Integer-heavy test program**: new `tests/equiv/integer_oracle.lila`
  (`optimize: true`, `global.hp: u8 -> u3`). Build summary: `compared=18
  PROVED=8 BOUNDED-EQUIVALENT=0 REFUTED=0 INCONCLUSIVE=10 auto-repaired=0`
  (7 affine-ring + 1 congruence-anf: whole `folded` + eggcore, `folded` const
  fold r2/r4, `phi_fold` phi fold, `branch_fold` const r2/r4 + branch fold;
  3 width-32 and 2 width-64 INCONCLUSIVE, 2 control-flow, 3 void).
- **Auto-repair fired for real (test-only sabotage)**: no natural REFUTED
  rewrite exists in the tree. With the existing test switch
  `LILA_SABOTAGE_FOLD=1` on `tests/equiv/integer_oracle.lila`, the build
  reports 5 REFUTED rows with `witness=replayed` (`folded` + three recorded
  folds + `phi_fold`) and 5 `[auto-repair] ... verbatim lowering kept` rows;
  summary `compared=17 PROVED=2 REFUTED=5 INCONCLUSIVE=10 auto-repaired=5`.
  The repaired cart is byte-identical to the clean fixture cart
  (`fb5b39fa134a1c9b4da531644320ffc8bdad8d0680cdf2c1231545d199bd4f16`), so
  the built program behaves the same. This is a synthetic/test-only rewrite
  kept out of production code.
- **Unit leg** (`equiv::tests`, 8 tests): PROVED integer identity, REFUTED with
  independently replayed witness, BOUNDED-EQUIVALENT at stated 16-bit width,
  float INCONCLUSIVE naming "no float theory" + Chromium checks, auto-repair
  restoring verbatim + module equality + witness-input eval equality, wide
  chain INCONCLUSIVE naming width 32/16-limit, recorded const-fold rewrite
  pair routed (PROVED), recorded branch-fold rewrite pair routed (PROVED).
  Five sabotage env corruptions each asserted "EQUIV SABOTAGE landed" and
  failed their test (5/5 landed+killed, 3/8 tests failed for `proved`, etc.).
- **Gate sweep**: `cargo test --release` PASS (459 lib incl. 8 equiv tests, 195 bin, 2 ignored); 5/5 `LILA_EQUIV_SABOTAGE` tags landed+killed; `test_state_gate.sh` PASS 90/90 hashes + 9/9 snapshots; `test_fp_rules.sh` PASS; `render_gate.sh --strict` ALL GREEN; `test_turbo_rush_full.sh` PASS 48 FAIL 0 (browser oracle rows=24/24 agree, trajectory frames=2600 compared=2600 divergences=0, trajectory and oracle sabotage landed+killed; original HTML sha b331a246... unchanged; `game.libyte` 543960 B sha 4fdb38dd...); `test_browser_pages.sh` PASS 182 FAIL 0 SKIP 0, 16/16 sabotage legs landed+killed, `transpiled_calls` PASS 23/0 (max ULP 1/2/8 at frames 0/60/150; uModel 0.286/2/8, frame-0 max is uColor 1.0), `transpiled_pixels_real` PASS 10/0 (100% at frames 0/60/150).

## Run 2026-12-25 (b) — Slice E2: in-process integer equivalence oracle (`omniopt-vdp` + EGGCORE) in `lilac`

- **Wired**: new `compiler/src/opt/equiv.rs` linked into `lilac` via path deps
  `omniopt-vdp` (`tools/omniopt/rust/crates/omniopt-vdp`) and thin
  `compiler/omniopt_egg` (existing SOUL `eggcore.rs`/`vdpterm.rs`/`latency.rs`
  compiled unchanged, no wasmtime crate; `std::time::Instant` on native).
  `compile_source` keeps the pre-optimisation SSA module, runs
  `ssa_ctx::optimize`, then compares original vs optimised lowering per
  function (plus `<fn>@eggcore` pairs from `extract_candidates` +
  `pareto_improves`). Never shells out.
- **Verdicts**: `PROVED` (re-verified certificate), `REFUTED` (witness replayed
  by an independent evaluator, must disagree, inputs logged),
  `BOUNDED-EQUIVALENT` (explicit bound: exhaustive width w or sample step
  count), `INCONCLUSIVE` (reason). Hard rule enforced first: any f32/f64
  function/pair (including E1 promoted transform/matrix chains) is
  INCONCLUSIVE with reason "no float theory" and names Chromium checks
  (`scripts/turbo_browser_oracle.mjs`, `transpiled_pixels_real`), keeping
  verbatim lowering. REFUTED restores the verbatim function and logs
  `[auto-repair] <function>: <reason>`; never ships.
- **BuildReport**: existing format kept; one `[equiv] <pair>: <verdict>` line
  per pair and `[equiv] summary: compared=... PROVED=... BOUNDED-EQUIVALENT=...
  REFUTED=... INCONCLUSIVE=... auto-repaired=...`.
- **Turbo Rush production counts**: 251 compared — PROVED 0,
  BOUNDED-EQUIVALENT 0, REFUTED 0, INCONCLUSIVE 251 (229 float-theory,
  22 void-return/outside pure-expression fragment), auto-repaired 0. Honest
  limitation: every value-returning game function carries a float chain.
- **Unit leg** (`equiv::tests`, 5 tests): PROVED integer identity, REFUTED
  replayed witness, BOUNDED-EQUIVALENT stated width, float INCONCLUSIVE, and
  auto-repair restore. Five sabotage env corruptions each asserted
  "EQUIV SABOTAGE landed" and failed their test (5/5 landed+killed).
- **Gates**: `cargo test --release` PASS (456 lib incl. 5/5 equiv unit + 5/5 sabotage, 195 bin, 2 ignored); `test_state_gate.sh` 90/90 hashes + 9/9 snapshots; `test_fp_rules.sh` PASS; `render_gate.sh --strict` ALL GREEN; `test_turbo_rush_full.sh` PASS 48 FAIL 0 (oracle rows=24/24 agree, trajectory frames=2600 compared=2600 divergences=0, trajectory parity and sabotage landed+killed); `test_browser_pages.sh` PASS 182 FAIL 0 SKIP 0, sabotage 16/16 landed+killed; transpiled_calls PASS 23/0 (uModel max 1/2/8 ULP at frames 0/60/150), transpiled_pixels_real PASS 10/0 (100.0000% frames 0/60/150). Environment note: full turbo gate ran with `LILA_PLAYWRIGHT_DIR`/`NODE_PATH` exported (`$HOME/browser/node_modules`) so the trajectory-check mode loads Playwright; without it that mode fails with 'cannot load playwright' (46/2), rerun with env = 48/0. No golden hash changed; original HTML sha b331a246... unchanged.

## Run 2026-12-25 (a) — Slice 23 (Part 2 Slice D): real WebGL context, canvas pixel parity, two-part call verdict

- **Goal**: route the transpiled cart's WebGL calls to a REAL WebGL context so both
  sides rasterize with the same SwiftShader/ANGLE rasteriser, and make the call verdict
  able to fail (STRUCT-MATCH + float budget). Decisions taken by Sanad: keep f32 runtime
  semantics; Slice C fixes and pins stand; real mode is host-side only behind `?gl=real`;
  `web/lila_domjs_trace.wasm` is no longer committed (built on demand with `--trace`,
  gitignored); committed `web/lila_domjs.wasm` (trace off) stays as is (`9ae3d23d...`,
  1,083,917 B).
- **Real-context mode (default stays software)**: new build knob `DOMJS_GLREAL`
  (`engine_profiles.sh` `domjs_glreal`, `engine_config.zig` default false) and
  `scripts/build_web_js_wasm.sh --glreal` -> on-demand `web/lila_domjs_glreal.wasm`
  (1,085,756 B, imports `env.lila_gl_bridge`, export `lila_js_glreal_set`). In `dom_js.biGL`
  each WebGL call forwards through one bridge op (33 ops) to `web/js_cart.html`, which
  issues it on a real `canvas.getContext('webgl2')` (fallback `webgl`) with the original
  attributes (`alpha: true, antialias: true, preserveDrawingBuffer: true,
  powerPreference: 'high-performance'`). Shader text comes from the cart's GLSL string
  (`gl_srcbuf`), bytes/strings are read from wasm memory at call time; handles come
  from the software path, uniform locations use the real driver's null/non-null with
  one bridge handle per (program, name) (fixes a real collision: software shares one
  slot per uniform name across programs, which makes WebGL ignore uniforms of other
  programs), attrib locations/compile/link status/logs come from the real driver.
  `js_cart.html?gl=real` skips the 2D frame copy, so the in-canvas DOM overlay is off
  and the canvas holds pure GL output; default `?gl=soft` path and all other pins are
  byte-identical. `web/turbo_compare.html?gl=real` loads the real wasm; the gate builds
  both trace and real wasm on demand in `test_browser_pages.sh`.
- **Measured canvas pixels (seed 7, frames 0/60/150, canvas-only, overlay off, same
  SwiftShader rasteriser, flappy floor pinned to measured values)**:
  | Frame | identical pixels | diff px | max delta | mean abs | floor |
  |---|---|---|---|---|---|
  | 0 | 100.0000% (196,608) | 0 | 0 | 0.0000 | 100% |
  | 60 | 100.0000% (196,608) | 0 | 0 | 0.0000 | 100% |
  | 150 | 99.9985% (196,605) | 3 | 25 | 0.0002 | 99.9984% |
  HUD DOM numbers equal on every frame (0/34/3/0, 11/81/3/0, 32/88/3/0). Frames 0 and 60
  are byte-exact canvas parity. Frame 150 has 3 pixels (max delta 25) at the horizon centre
  (254,159), (255,159), (256,160), caused by accepted f32 simulation drift: `uModel` matrices amplify a small f32 rotation drift through a
  long translation lever (e.g. rotation differs ~0.0026 rad, translation ~0.15 world
  units on one waving model); the rest of the scene matches. Software-raster state pins
  are unchanged (`213F8BFBC26B3D21` / `16B3BF7FC3BE2843` / `A4610793CF9CFABE`, standalone
  `BF6D1926E685904B` / `9BAAEE87D5BAD65B` / `DECCF8FE70EC5D87`). In real mode the JS
  state hash is `602558EB42CDFB95` / `6EE111D97B179D57` / `06150E472CBADCD6` because the
  bridge's real-driver uniform-location handles are stored in the cart's JS heap (same
  reason Slice C's location fix moved the software hash); rendering-only change, the
  pinned software state hashes did not move.
- **Two-part call verdict in `transpiled_calls`** (frames 0/60/150):
  (a) `STRUCT-MATCH` asserted: call counts equal (947/947, 760/760, 749/749), same method
  at every index, same order, every non-float argument, shader source bytes, draw
  granularity, no unknown methods — passes on all 3 frames. (b) float budget: every
  non-`uModel` float field differs by at most 8 ULP at field magnitude scale (measured
  max 1.000 / 1.000 / 5.000 ULP; over-1 fields 0/0/2), zero structural diffs; `uModel`
  matrices are tracked with pinned measured bounds 1 / 35 / 4900 ULP because a small
  rotation drift on a long translation lever exceeds 8 ULP (measured 1.000 / 34.063 /
  4895.545 ULP; over-1 0/95/225; raw element ULP can be much larger at near-zero and
  lever-amplified elements). bufferData fnv payload diffs 18/0/0 (float data is hashed,
  no element fields in the record). Note: a strict 8 ULP budget on ALL fields would
  fail on frames 60/150 because of `uModel`; this is reported for Sanad to decide
  (f64 numeric model or keep `uModel` as tracked class).
- **Gate**: new leg `transpiled_pixels_real` (frames 0/60/150; asserts right canvas is
  real WebGL, HUD equal, identical fraction at or above pinned floor; logs `MEASURED
  transpiled pixels real frame N`). Sabotage twins: structural = served `js_cart.html`
  drops the last `drawElements` record from the transpiled trace text (landed 1x, killed
  on `STRUCT-MATCH`); float = served `js_cart.html` adds 1e-3 to one matrix element in
  the transpiled trace text (landed 1x, killed on `float budget`); pixels = served
  `js_cart.html` bridge defers the last draw of each frame and drops it at the next
  clear (landed 1x, frame 0 identical falls to 94.2413%, killed on frame 0 floor
  assertion; 3 floor assertions fail). Sabotage framework now supports extra jobs per
  leg; full sweep has 14 legs, 182 checks and 15 sabotage jobs (all landed and killed).
- **Gates**: all listed below re-run after changes (results in final report): `cargo test
  --release`, `test_state_gate.sh` 90/90 + 9/9, `test_fp_rules.sh`,
  `render_gate.sh --strict`, full `test_browser_pages.sh` (all legs + sabotages).
  Original `demo/turbo_rush/turbo_rush_source.html` unchanged (175,236 B sha256
  `b331a246...`); `web/lila.wasm` unchanged (`2d684f2f...`).

## Run 2026-12-24 (d) — Slice 22 (Part 2 Slice C): per-frame WebGL call-stream proof (CALLS-MATCH/DIFF)

- **Goal**: prove whether the two sides make the same WebGL calls before any
  renderer work. Built a per-frame call-stream tracer on both sides, a diff in
  the compare page, a gate leg, and one mechanical fix; no pixel/renderer
  change, original HTML byte-identical (175,236 B sha256 `b331a246...`).
- **Original-side tracer (page-level only)**: `origShim` in
  `web/turbo_compare.html` wraps `HTMLCanvasElement.prototype.getContext` and
  proxies the real `webgl` context in transpiled mode; logs every method call
  in canonical JSON records (handles as creation-order serials, uniform/
  attrib locations as `u:<name>`/`a:<name>`, f32 scalars as 8-hex bits,
  arrays as LE-f32-byte hex, buffer data as bytes+FNV-1a-32, shader source as
  UTF-8 bytes+FNV with full text on first sight, unknown methods explicit).
  Exposes `window.__GLTRACE__`; frame digest = FNV-1a-32 over record lines.
- **Transpiled-side tracer (runtime, knob off by default)**: new build knob
  `DOMJS_TRACE` (`engine_profiles.sh` `domjs_trace`, `engine_config.zig`
  default false); hooks in `runtime/src/dom_gl.zig` called from `dom_js.biGL`;
  records go to a comptime-only OutArena section `.gltrace` (outside `c.mem`
  and state hash); `out_arena.zig` gained `resetUsed`. `wasm_domjs.zig` exports
  `lila_js_gltrace_enabled/frame_reset/count/digest/ptr/len`; `js_cart.html`
  exposes `glTrace()`/`glTraceNext()` and `readState()` fields `glTrace`,
  `glCalls`, `glDigest`. `scripts/build_web_js_wasm.sh --trace ...` builds
  `web/lila_domjs_trace.wasm` (1,098,310 B sha256 `96b104f0...`); knob-off
  `web/lila_domjs.wasm` rebuilt 1,083,917 B sha256 `9ae3d23d...` (no trace
  code; gained the new getters + uniform-location fix; default `web/lila.wasm`
  unchanged `2d684f2f...`). Compare page right side loads the trace wasm.
- **Call-diff result (seed 7, shared map, frames 0/60/150; CPU+GPU+software
  wasm, headless Chromium)** — `CALLS-MATCH` requires equal counts and every
  record equal:
  | Frame | original calls | transpiled calls | identical records | first divergence | digests (orig / transpiled) | verdict |
  |---|---|---|---|---|---|---|
  | 0 | 947 | 947 | 75 | #75 both `bufferData` target 34962 usage 35044 bytes 1680 fnv `9b00bc75` vs `bd5cb24d` | `a88828e3` / `6087dd67` | `CALLS-DIFF` |
  | 60 | 760 | 760 | 2 | #2 both `uniformMatrix4fv` `u:uProj` bytes `e3fa9a3f...` vs `e2fa9a3f...` | `fa88536d` / `e65d1433` | `CALLS-DIFF` |
  | 150 | 749 | 749 | 2 | #2 both `uniformMatrix4fv` `u:uProj` bytes `0427973f...` vs `0327973f...` | `84240701` / `d4a1e4a0` | `CALLS-DIFF` |
  Call counts, every WebGL method name at the same index, every non-float
  argument, `clear`, shader source bytes (frame 0), draw granularity and the
  handle/location canon are EQUAL on all three frames (structural diffs 0).
  Remaining diffs are float payload values only: `uniformMatrix4fv`
  175/198/208 records, `uniform3fv` (`u:uColor`) 6 records (max 1 ULP),
  `bufferData` 18 of 21 float vertex buffers (frame 0 only; index buffers and
  3 float buffers equal). Root cause: original computes JS `double` then
  WebGL rounds to f32; transpiled runtime computes in f32 (`ffast` sin/cos,
  f32 matrices); matrices mostly 1–5 ULP, 44 near-zero fields per frame are
  cancellation residue (~1e-18 vs ~1e-8). Not a layout/order/missing-call
  diff; full `CALLS-MATCH` needs an f64 numeric model in the browser-JS
  runtime and is left as the exact remaining list (not papered over).
- **Divergences fixed (mechanical, with record evidence)**:
  1. `getUniformLocation` (`runtime/src/dom_gl.zig`) returned a slot for any
     name on any program; frame 0 records #36/#38/#39/#48 showed original
     `ret:null` vs transpiled `ret:"u:<name>"` for `uPlayerPos`, `uTShad[0]`,
     `uPShad` on program 1 and `uLight` on program 2 (uniforms not declared by
     that program's shaders). Now returns -1 unless the linked program's
     shader uniform hashes (`vs.unif_hash`/`fs.unif_hash`, base name for
     `name[0]`) contain it; the four records now match. Side effect:
     transpiled JS heap state moved (game stores location numbers):
     transpiled state hashes frames 0/60/150 `213F8BFBC26B3D21` /
     `16B3BF7FC3BE2843` / `A4610793CF9CFABE` (standalone cart pins
     `BF6D1926E685904B` / `9BAAEE87D5BAD65B` / `DECCF8FE70EC5D87`); HUD and
     ALL pixel numbers unchanged from Slice B (21.2357% / 21.2794% /
     21.2748% identical, diff 154,857 / 154,771 / 154,780 px, max 229, mean
     abs 19.212 / 19.531 / 19.703).
  2. Original-side tracer hashed shader source/info logs with UTF-16
     `.length`/code units while the runtime stores UTF-8 bytes; the VS has an
     em dash, so frame 0 record #2 read `len:667 fnv:96ebdd7a` vs `len:669
     fnv:d5fd9ccc` for identical text. Tracer now hashes UTF-8 bytes
     (`TextEncoder`), and the frame digest hashes UTF-8 line bytes; record #2
     matches and the first divergence moved to #75.
- **Gate**: new `transpiled_calls` leg (frames 0/60/150; pins trace wasm;
  independent FNV/digest/prefix/first-divergence recompute; counts + method
  sequence equal; only float-payload diffs; record-shape checks; HUD equal;
  pinned table; `MEASURED calls frame N` lines). Sabotage twin: served
  `web/js_cart.html` corrupts one transpiled record value (`"kind":35633` ->
  `"kind":35632`); asserts landed (1x + marker) and the leg fails on
  `transpiled calls frame 0: first divergence is the measured #75 (both)
  bufferData` (first divergence moves to #0 both `createShader`). Base stream
  is already `CALLS-DIFF` on float values, so the sabotage changes the first
  divergence index rather than flipping MATCH->DIFF; documented honestly.
- **Sweep before commit**: `cargo test --release` 451 lib + 195 bin pass
  (2 ignored); `test_state_gate.sh` 90/90 hashes + 9/9 snapshots;
  `test_fp_rules.sh` PASS; `render_gate.sh --strict` ALL GREEN
  (`build/render_gate` restored); `test_browser_pages.sh` PASS 178 FAIL 0
  SKIP 0, sabotage 13/13 landed+killed. No golden hash moved, no existing gate
  assertion weakened, no renderer/pixel change, original HTML untouched.
- **What remains**: float value precision (f64 vs f32) in uniforms and
  vertex buffers — the only cause of `CALLS-DIFF`; full `CALLS-MATCH` needs
  the browser-JS runtime to compute in f64 (or an agreed canonical rounding
  policy), which is a numeric-model change, not a call-level fix. Tracer
  records are complete enough for Slice D (plug a real WebGL context): every
  call, argument, matrix/uniform byte, buffer byte hash and draw call is
  captured, and the original side is wrapped at getContext.

## Run 2026-12-24 (c) — Slice 21 (Part 2 Slice B): transpiled cart on the compare page + measured parity

- **Built**: `web/turbo_compare.html` default right side now runs the REAL
  transpiled cart: `web/js_cart.html?compare=1&cart=../turbo_rush/turbo_rush_html.libyte`
  on `web/lila_domjs.wasm`. `?right=s3` selects the old hand-written S3
  baseline (`turbo_rush.html?compare=1` / `turbo_rush_s3.libyte`, pins
  untouched); manual step mode still works. One shared mapping table
  `web/turbo_compare_map.json` maps logical actions (start, restart, left,
  right, space, pause, step) to original DOM keys, transpiled input bits and
  S3 bits; the page and the Playwright gate both read this file (no per-side
  bits elsewhere). Seed mapping is mechanical with the SAME xorshift32 RNG on
  both sides: transpiled `dom_js.zig` seeds `0x9E3779B9 ^ frame0InputWord`;
  seed N's runner mix (`N * 0x9E3779B97F4A7C15` truncated, masked `0xFFFFFC00`)
  goes into free input bits 10..31 of the frame-0 word (bits 0..9 stay key
  bits); the original `Math.random` shim is the same xorshift32 (init
  `0x1234567`) reset via `__ORIG_RESET_RNG__(word0)` before `startGame()`
  (clean workaround: no RNG mismatch). S3 keeps the Slice 19 convention.
- **Mechanical gaps fixed**: `runtime/src/dom_js.zig` adds `domTextById` and
  `domClassCount` (walks from every id-registered DOM root, so dynamic
  `#hearts` children count — hearts read 0 before, 3 after);
  `runtime/src/wasm_domjs.zig` exports `lila_js_dom_text` /
  `lila_js_dom_class_count`; `web/js_cart.html` exposes general `domText` /
  `domClassCount`. Rebuilt `web/lila_domjs.wasm` = 1,083,262 B sha256
  `ca7527712ca5d3787b5a03a35a6d13fe8187dbb073dd1c9daf8f883cbc15805d`
  (default `web/lila.wasm` rebuild byte-identical `2d684f2f...`). Cart rebuilt
  with `--seed-name "COMPARE"` (same name the harness writes into the
  original's name input): `turbo_rush_html.libyte` 489,520 B sha256
  `84179751...`, `turbo_rush_html.lila` 1,237,535 B sha256 `970bc90f...`.
  Original HTML unchanged (175,236 B sha256 `b331a246...`). Intermediate
  `goTo(n)` ticks skip pixel diff/render (only the target frame pays); one
  transpiled frame costs ~0.27-0.30 s in headless Chromium here.
- **Measured parity (headless Chromium, SwiftShader, DPR 1, seed 7,
  512x384 = 196,608 px)** — every point from `MEASURED` lines of the
  `turbo_compare` leg:
  | Step | identical | diff px | max delta | mean abs | original hash | transpiled hash | HUD (score/speed/hearts/coins both sides) |
  |---|---|---|---|---|---|---|---|
  | frame 0 (start) | 21.2357% (41,751) | 154,857 | 229 | 19.212 | `8ECCB1855B79D83B` | `386B3CFEED2F32F7` | 0 / 34 / 3 / 0 equal |
  | frame 60 | 21.2794% (41,837) | 154,771 | 229 | 19.531 | `C257EB89941181BA` | `B43BB41C2DB979B9` | 11 / 81 / 3 / 0 equal |
  | frame 150 | 21.2748% (41,828) | 154,780 | 229 | 19.703 | `FD54B951A7E9282D` | `B1071EA06661572B` | 32 / 88 / 3 / 0 equal |
  | frame 0 after Restart | 21.2357% (41,751) | 154,857 | 229 | 19.212 | `8ECCB1855B79D83B` | `386B3CFEED2F32F7` | 0 / 34 / 3 / 0 equal |
  | frame 60 after real ArrowRight (20->60) | 21.2250% (41,730) | 154,878 | 229 | 19.055 | `47EA97351029C70A` | `47F3C38F8870EB97` | 11 / 81 / 3 / 0 equal |
  | frame 61 after Step | 21.2102% (41,701) | 154,907 | 229 | 18.995 | `1DB6943395C98DBB` | `8D59CD98139B34AC` | 11 / 81 / 3 / 0 equal |
  Restart reproduces both frame-0 hashes and pixel numbers exactly; real
  ArrowRight reaches both sides (original `px` 5.3, both hashes change);
  `?right=s3` frame 0: identical 0.0000%, original hash `8ECCB1855B79D83B`,
  HUD 0/34/3/0, S3 hash `8E8B0E2426FE4793` hud 0/0.
- **What still differs (honest)**: pixels ~21.2% identical, max delta 229,
  mean abs ~19.0-19.7. Original WebGL shaders (SwiftShader/ANGLE) vs the
  browser-JS runtime's software raster path (anti-aliasing, gradients/bloom/
  shadows, blending, rounding); original HUD is DOM outside the canvas while
  the transpiled runtime composites its DOM HUD into the 512x384 canvas; glyph
  rasterization differs. State hashes use different state spaces (original
  harness FNV over closure fields vs `lila_state_hash` over memory), so they
  differ by definition. Verdict stays `DIFF`; exact pixel parity is NOT
  achieved and needs renderer/shader parity work. No golden hash moved, no
  existing gate assertion edited/weakened.
- **Gate**: `turbo_compare` updated (default transpiled + `?right=s3` check):
  PASS 30 FAIL 0; sabotage fake MATCH landed 2x+killed on the verdict
  assertion. New `transpiled_compare` leg (shared map pins, frame 0/12 HUD
  equality, frame 12 DIFF numbers, real ArrowRight via map key, transpiled
  canvas change, Step 12->13): PASS 8 FAIL 0; sabotage changes the map's
  right transpiled bit 1 -> 14, landed 1x+marker and killed the mapped-
  ArrowRight canvas assertion. Full gate run: see sweep below.
- **Sweep before commit**: `cargo test --release` 451 lib + 195 bin pass (2 ignored);
  `test_state_gate.sh` 90/90 hashes + 9/9 snapshots; `test_fp_rules.sh` PASS;
  `render_gate.sh --strict` ALL GREEN (`build/render_gate` restored);
  `test_browser_pages.sh` PASS 149 FAIL 0 SKIP 0, sabotage 12/12 landed+killed. Source HTML on disk unchanged; no
  golden hash moved.
- **Still NOT VERIFIED on this machine**: hardware GPU / display scaling
  (SwiftShader, DPR 1), sound (no audio in the browser-JS host), touch/mobile,
  key auto-repeat, IME/screen readers.

## Run 2026-12-24 (b) — Slice 20: real transpiled Turbo Rush cart + general browser-JS host

- **Built (Part 2, Slice A)**: the REAL transpiled Turbo Rush cart, from the
  unmodified pinned HTML, through the real pipeline. `scripts/build_transpiled_turbo.sh`
  asserts the source pin (175,236 B, sha256 `b331a246...`), runs
  `node --expose-internals scripts/js_front.mjs <html> -o ... --seed-name
  "Gate Driver"` (191 functions, 1,690 strings, 10,409 ro words, 3 shaders),
  `lilac ssa --verify` (225 fns, 4,693 blocks, 219,619 insts verified) and
  `lilac build`. Committed: `turbo_rush/turbo_rush_html.lila` (1,237,566 B,
  sha256 `56446b5304eb9125...`) and `turbo_rush/turbo_rush_html.libyte`
  (489,539 B, sha256 `3546ad5e448c8e1c...`). `--check` rebuild is
  byte-identical (ran twice).
- **General browser-JS host path (no game code)**: new general wasm entry
  `runtime/src/wasm_domjs.zig` = full standard LILA wasm ABI plus four getters
  over the browser-JS runtime frame (`lila_js_frame_ptr` RGB 512x384,
  `lila_js_frame_w`, `lila_js_frame_h`, `lila_js_active`).
  `scripts/build_web_js_wasm.sh` builds `web/lila_domjs.wasm` (1,082,263 B,
  sha256 `2781a32d9e60bafd...`, general profile mem_mb=8 max_fns=512
  max_instr=400000 max_pool=65535, config restored; rebuild byte-identical).
  The cart (225 fns, 334,369 instr) cannot fit the default `web/lila.wasm`
  profile (128 fns / 8192 instr), which is pinned by the gates; that file and
  `runtime/wasm.wasm` are untouched (1,081,610 B, sha256 `2d684f2f...`). New
  general page `web/js_cart.html`: loads `?cart=`, feeds the input word, draws
  the JS frame on a 512x384 canvas; live 60 Hz rAF + real keys; `?compare=1`
  manual step API `__JS_COMPARE__` (`reset`/`step(mask)`/`read`); `?frames=N`.
- **Measured in Chromium (headless, SwiftShader, DPR 1)**: boots with
  `jsActive=1`, 512x384, no page/console errors. Frame 0 = menu scene, hash
  `2BB15F1FDFCE3AC9` (196,608 non-black px, 6,517 colours). Enter bit (1<<8)
  at frame 1 -> frame 10 = race scene, hash `7E8027A99DE041DF` (sky 37,629 px,
  road 53,797 px, red car 830 px, HUD yellow 2,316 px, 2,364 colours).
  ArrowRight bit (1<<1) frames 4..10 -> frame 10 hash `B8057B976E7571EB`
  (input reaches the transpiled cart). Reset + replay reproduces frame 10.
  Live rAF loop advances and real Enter + ArrowRight change the hash. A
  browser-JS frame costs ~0.36 s in software wasm here.
- **Gate extension** (`scripts/browser_pages.mjs`): new leg `transpiled_cart`
  (10 checks: committed hashes pinned, boot, frame-0 menu pixels, frame-10
  race pixels, state hashes, ArrowRight input, reset+replay, live rAF + real
  keys). Sabotage twin serves `web/js_cart.html` with an empty frame copy
  (`Uint8Array(..., ptr, 0)`); asserts landed (served 2x + marker) and the
  exact assertion `transpiled cart: frame 0 canvas is the real menu scene`
  fails. Full gate run after this slice: see the sweep line below.
- **What is left (not in this slice)**: the compare page right side still
  runs `web/turbo_rush.html?compare=1` / `turbo_rush_s3.libyte`. Next slice
  (B): point the compare page's default at the transpiled cart
  (`web/js_cart.html?compare=1&cart=../turbo_rush/turbo_rush_html.libyte`),
  same logical input both sides, keep S3 as a selector; then measure
  (C) and fix seed/start/state/render gaps (D).
- **Sweep before commit**: `cargo test --release` 451 lib + 195 bin pass
  (2 ignored); `test_state_gate.sh` 90/90 hashes + 9/9 snapshots;
  `test_fp_rules.sh` PASS; `render_gate.sh --strict` ALL GREEN;
  `test_browser_pages.sh` PASS 139 FAIL 0 SKIP 0, sabotage 11/11
  landed+killed. No golden hash changed; no existing gate assertion edited.
  Source HTML on disk unchanged. Docs: `docs/TURBO_COMPARE.md` (Part 2 Slice A),
  `docs/BROWSER_GATE.md`.
- **Still NOT VERIFIED on this machine**: hardware GPU / real display
  scaling (SwiftShader, DPR 1), sound (the browser-JS host has no audio
  output), real mobile/touch, key auto-repeat, IME/screen readers.

## Run 2026-12-24 — Slice 19: Turbo Rush compare page + measured parity

- **Built**: `web/turbo_compare.html` runs the original WebGL Turbo Rush
  (left, pinned `demo/turbo_rush/turbo_rush_source.html` fetched and loaded in
  memory with a seeded/steppable shim; file on disk untouched) and the Lila
  cart on `lila.wasm` (right, `web/turbo_rush.html?compare=1`, cart
  `turbo_rush_s3.libyte`) side by side. Shared controls: seed, Start/Restart,
  Play/Pause, Step, Go to frame (stop), live keys applied to both. Readouts
  per step: frame, both state hashes, both HUD value sets, identical pixel %,
  diff pixel count, max channel delta, mean abs delta, 512x384 diff heat map.
  Verdict `MATCH (exact)` only when 100% pixels are equal, max delta 0 and the
  compared state values (frame, score, speed, coins) are equal; otherwise
  `DIFF` with the exact numbers. `scripts/serve_turbo_compare.sh` serves
  `lila_engine/` over local HTTP and prints the URL (no build step).
- **Compare-mode host**: `web/turbo_rush.html` gained an opt-in `?compare=1`
  manual step API (`window.__LILA_COMPARE__`: reset/step/read, no rAF loop);
  normal mode, `?auto=1&frame=150` hash `4A529B660BDE761B` and every golden
  hash are unchanged. No cart, wasm, compiler or runtime file changed.
- **Seed/input choice (logged)**: seed N seeds the original's `Math.random`
  and enters Lila via the runner input-word mix (XOR into first 8 masks).
  The mix for seed 7 has the cart pause bit (bit 4) set, so driving explicit
  input left the cart PAUSED (first measurement showed all-zero HUD); the
  compare harness masks bit 4 (Pause is the shared transport) and forces
  fire/start on frame 0. Frame 0 is the start tick for both; the original
  moves on frame 0 and the Lila cart consumes frame 0 to spawn (start tick
  difference documented, cart unchanged).
- **Measured parity in Chromium (seed 7, 512x384 = 196,608 px/frame; gate
  recomputes the diff independently)**: verdict **DIFF** on every step, exact
  parity NOT achieved. Identical pixels 0.0000% (0 px) on frames 0, 60, 150,
  after Restart, after real `ArrowRight` from frame 20 to 60, and frame 61
  after Step; diff 196,608 px; max channel delta 218; mean abs delta 51.554 /
  52.447 / 52.002 / 53.979 / 53.169. State hashes (orig / Lila): frame 0
  `8ECCB1855B79D83B` / `8E8B0E2426FE4793`; frame 60 `C257EB89941181BA` /
  `E5EE21800F67999D`; frame 150 `FD54B951A7E9282D` / `0833112A03C59407`;
  ArrowRight frame 60 `47EA97351029C70A` / `2F0A777949C496A9`; Step 61
  `1DB6943395C98DBB` / `E683EAA9280B3618`. HUD: original score 11 / speed 81
  km/h / hearts 3 / coins 0 at frame 60 and 32 / 88 / 3 / 0 at 150 vs Lila
  score 57 / speed 82 / dist 20 / combo x2 / coins 3 at 60 and 78 / 87 /
  dist 56 / x2 / 3 at 150. Restart reproduces both frame-0 hashes and pixel
  numbers; real ArrowRight changes both hashes and moves the original car.
- **What is left (not fixed)**: exact state/pixel parity. The right side is
  the pinned S3 Lila cart (scoring, coin spawns, start tick, renderer pinned
  by `test_turbo_rush_mosaic_s3.sh` `0x0B6BC0DFAF30037E` + PPM/WAV and the
  state gate); changing it would move golden hashes. Pixel differences are
  WebGL vs Mosaic/Canvas2D rendering (plus the Lila HUD being drawn in-canvas
  while the original HUD is DOM). Docs: `docs/TURBO_COMPARE.md`,
  `docs/BROWSER_GATE.md`, `README.md`.
- **Sweep before commit**: `cargo test --release` 451 lib + 195 bin pass
  (2 ignored); `test_state_gate.sh` 90/90 hashes + 9/9 snapshots;
  `test_fp_rules.sh` PASS; `render_gate.sh --strict` ALL GREEN;
  `test_browser_pages.sh` PASS 129 FAIL 0 SKIP 0 with sabotage 10/10
  landed+killed. No golden hash changed; no existing gate assertion changed
  or weakened.
- **Still NOT VERIFIED on this machine**: hardware GPU / real display
  scaling (SwiftShader, DPR 1), sound output (audio off in the harness), real
  mobile/touch input, key auto-repeat, IME/screen readers.
- **Gate extension** (`scripts/browser_pages.mjs`): new leg `turbo_compare`
  (28 checks) at frames 0, 60, 150, Restart, real `ArrowRight`, Step 61 and
  Play/Pause lockstep; asserts both 512x384 canvases, real hashes/HUD,
  independent pixel diff equals the page numbers, verdict `DIFF` with the
  measured numbers, heat map ink. Sabotage serves `web/turbo_compare.html`
  with the verdict forced to a fake `MATCH (exact)`; gate asserts landed
  (hit + marker) and the exact assertion `verdict is DIFF and matches the
  measured numbers` fails. Full gate: PASS **129** FAIL **0** SKIP **0**,
  sabotage **10/10** landed+killed.

## Run 2026-12-23 (b) — Slice 18: true RGB gizmo axes via screen-space overlay

- **Problem**: the cart draws the editor gizmo inside the Mosaic scene, and
  the default night-sky depth fog mixed the X/Y/Z axes toward the sky
  (tips read `~[109,131,155]`, `[108,132,155]`, `[106,127,152]`).
- **Choice**: draw the gizmo again after the scene pass, in canvas pixels, in
  `web/editor_host.js` `paintViewport()` (docs: `docs/EDITOR_GIZMO.md`,
  `docs/BROWSER_GATE.md`). `present.defaults()`, `web/lila.wasm`, the demo
  cart and the golden hashes are unchanged. Why this option: there is no
  per-primitive fog switch in the Mosaic style, and no colour above 1.0
  survives the fog mix; moving the camera or `present.defaults()` would move
  golden hashes. The overlay runs only when `lila_ui_tree_index(0) >= 0`,
  reads `lila_ui_gizmo_origin_x/y/z()` (the same origin as the wasm picker),
  projects origin + 8 on each axis with the documented camera law
  (`cam3(28,12,-40)`, ut=1, vt=h/w) and stamps 3-px axis lines and 5x5 handle
  squares with a dark ring in pure RGB `[255,0,0]`, `[0,255,0]`,
  `[0,0,255]` into the RGBA copy before `putImageData`. The fogged in-scene
  gizmo pixels are still drawn underneath, so the Node `captureMosaic`
  gizmo-pixel checks keep their meaning.
- **Measured in Chromium (128x96 viewport backing pixels)**: X tip `(83,16)`
  `[255,0,0]`, X mid `(76,16)` `[255,0,0]`; Y tip `(70,3)` `[0,255,0]`,
  Y mid `(70,9)` `[0,255,0]`; Z tip `(69,21)` `[0,0,255]`, Z mid `(69,18)`
  `[0,0,255]`. After Escape the same pixels return to the blue-grey scene
  (`[130,141,166]`, `[137,144,169]`, `[108,132,155]`, `[126,140,164]`,
  `[151,152,176]`, `[147,150,174]`).
- **Gate extension** (`scripts/browser_pages.mjs`): `editor_app` now asserts
  that the selected X/Y/Z tips and mid-lines have their main channel >= 200
  and the other two <= 60, and that each pair of axis colours differs by
  >= 300 in L1. The `editor_app` sabotage serves `web/editor_host.js` with
  `GIZMO_OVERLAY_RGB` replaced by three fog-grey `[109,131,155]` triplets;
  the gate asserts the mutated file was served (4 hits + marker) and that the
  exact new colour assertion fails (`[...tip [109,131,155]...]`). No existing
  gate assertion was weakened or changed.
- **Sweep before commit**: `cargo test --release` 451 lib + 195 bin pass
  (2 ignored); `test_state_gate.sh` 90/90 hashes + 9/9 snapshots;
  `test_fp_rules.sh` PASS; `render_gate.sh --strict` ALL GREEN;
  `test_editor_gizmo.sh` PASS 19 FAIL 0; `test_ui_controls.sh` PASS 55
  FAIL 0; `test_editor_shell.sh` PASS 26 FAIL 0; `test_browser_pages.sh`
  PASS **101** FAIL **0** SKIP **0** (editor_app 29 now) with sabotage
  **9/9** landed+killed. No golden hash changed.
- **Still NOT VERIFIED on this machine**: sound output (no sound card),
  hardware GPU and real display scaling (SwiftShader only), key auto-repeat,
  IME, screen readers, real mobile browsers, gamepad/touch hardware, Google
  Fonts rendering of the old Turbo Rush page (external requests answered
  locally with empty bodies).


## Run 2026-12-23 — Slice 17: real-browser Playwright gate + page fixes

- **Playwright Chromium ran here**: Playwright 1.49.1 + Chromium 131 headless
  shell in `$HOME/browser` (browsers under `$HOME/.cache/ms-playwright`). No
  sudo: Chromium shared libs + DejaVu/Liberation fonts are extracted into
  `$HOME/sysroot`, and `$HOME/.lila_browser_env` exports `LD_LIBRARY_PATH` and
  `FONTCONFIG_FILE` (sourced by the gate). Without a fontconfig the renderer
  crashed on any `<select>`; that is an environment gap, not a repo bug.
  Chromium ran WebAssembly and WebGL2 through ANGLE/SwiftShader (software),
  Canvas2D, and `navigator.clipboard` write/read on localhost with
  `clipboard-read`/`clipboard-write` granted.
- **New repeatable gate**: `scripts/test_browser_pages.sh` +
  `scripts/browser_pages.mjs`; docs in `docs/BROWSER_GATE.md`. It exports
  `demo/micro.lila` (`lilac export --target web`, 5 files, 1,081,610 B wasm),
  serves `/web/`, `/export/`, `/repo/` over local HTTP, opens each page in a
  fresh Chromium context, fails on any page error / `console.error` / HTTP
  >= 400, and asserts real behaviour with real pointer, wheel, keyboard and
  clipboard input plus canvas samples (2D `getImageData`; pure-JS PNG decode
  for WebGL and full-page screenshots). External URLs (Google Fonts in the old
  Turbo Rush page) get an empty local response, so the gate is offline-safe.
- **Gate result (real run on this machine)**: normal legs PASS **99** FAIL **0**
  SKIP **0** across 9 legs — `index` 5, `turbo_rush_frozen` 7,
  `turbo_rush_live` 3, `ui_preview` 18, `editor_app` 27, `editor` 19,
  `export_bundle` 5, `turbo_rush_source` 7, `lila_demo` 8. Anti-vacuous
  sabotage: **9/9** mutated files asserted to have landed in the served bytes
  (file pattern + server hit + marker) and each killed its leg.
  `BROWSER PAGES GATE: PASS`.
- **What the browser proved (highlights)**: `index.html` frame loop + 512x512
  scene; `turbo_rush.html?auto=1&frame=150` ready, frame 150, framesRun 151,
  seed 7, `stateHash 0x4A529B660BDE761B` (matches native pin), 512x384 scene
  with 994 colours, HUD 150, same hash on second load; live rAF loop start
  with a real `KeyX`; `ui_preview.html` backing = round(CSS x DPR) at DPR 1/2
  (642x482 -> 1284x964), select toggle, tabs/slider click, wheel + drag on
  scroll, short Tab taps focus order and Shift+Tab back, text typing, Tab
  leaves text, clipboard round-trip, resize to 520 px refits backing and click
  mapping; `editor_app.html` panel frame scaled 64x48 -> 422x317 (~130k of
  133k non-black pixels outside the old 64x48 corner), Escape removes the
  ~220-pixel selection overlay, real pointer capture down/move/up, X drag
  32->40, drag keeps tracking outside the canvas, undo/redo, real Alt-held
  snap to 44.25 (raw % 64 == 0), Y drag -> 33.5, Z drag -> 6, inspector value
  box text focus + typed `41,32,0` -> `[41.0, 32.0, 0.0]`, W/S/Escape, timeline
  Step/Overlay, one-row non-overlapping timeline layout, native range inputs
  own their arrow keys (material swatch rgb(204,140,64) -> rgb(207,140,64)),
  Copy == textarea TOML; `editor.html` WebGL `#screenGL` 534x448 non-blank
  (239k non-black px, 66 colours), 5 tabs, find focus/count/Enter/Escape, F1
  reference from src and filter + Escape/F1 close, source edit + Ctrl+Enter
  hot-swap, WebGL still renders, share copies `#s=` link; exported bundle
  title, log `LILA micro build ... abi 7`, 512x512 animated frame; old
  `turbo_rush_source.html` menu + START (after a driver name) hides the menu
  and the race animates; `lila_demo.html` iframe loads the WebGL game, Lila
  tab boots to `running frame N`.
- **Bugs fixed (all in page/demo files, no engine code change)**:
  1. `web/ui_host.js`: a focused DOM form control (`INPUT`/`TEXTAREA`/`SELECT`/
     `BUTTON`) keeps its keys; pointerdown on the canvas focuses it again.
  2. `web/ui_host.js`: key taps shorter than one frame are latched until one
     `pollInput()` write, then the pending release lands.
  3. `web/editor_host.js`: `paintPanel()` scales the 64x48 UI frame to the
     panel backing (scratch canvas, `imageSmoothingEnabled=false`; Node mock
     keeps `putImageData`).
  4. `web/editor.html`: F1 reference and Escape-close work before the
     text-field early return (from src, find box and reference filter).
  5. `web/editor.html`: find-as-you-type kept focus in the find box; before,
     it stole focus into `src`, so Enter inserted a newline / could corrupt
     the source.
  6. `demo/editor_kit.lila` + rebuilt `web/editor_kit.libyte` (12,452 B):
     tree-step `S` is ignored while `editor_save` is pressed, so Ctrl+S no
     longer moves the tree selection.
  7. `turbo_rush/lila_demo.html`: iframe -> `../demo/turbo_rush/turbo_rush_source.html`,
     lazy boot -> `../web/lila.wasm` and `../web/lilac.wasm` (the old relative
     paths 404'd and raised page errors).
- **Known visual gap (documented, not changed)**: the gizmo axis/wire overlay
  renders (about 220 px changed when deselected) and is pickable/draggable on
  X, Y and Z, but the default Mosaic night-sky depth fog washes the axis
  colours to near-blue-grey (`~[109,131,155]`, `[108,132,155]`,
  `[106,127,152]`) instead of red/green/blue. Changing `present.defaults()`
  would move golden hashes, so `docs/EDITOR_GIZMO.md` and
  `docs/BROWSER_GATE.md` record it as a known visual limitation.
- **Other gates before commit**: `cargo test --release` 451 lib + 195 bin pass
  (2 ignored); `test_state_gate.sh` 90/90 hashes + 9/9 snapshots; `test_fp_rules.sh`
  PASS; `render_gate.sh --strict` ALL GREEN; `test_ui_controls.sh` PASS 55
  FAIL 0; `test_editor_shell.sh` PASS 26 FAIL 0; `test_editor_gizmo.sh` PASS
  19 FAIL 0; `input_shim_test.mjs` 14/14. No golden hash or existing gate
  assertion changed.
- **NOT VERIFIED on this machine**: sound output (no sound card; audio objects
  are created and the loop runs); hardware GPU rendering and real display
  scaling (SwiftShader only); key auto-repeat, IME text entry, screen readers,
  real mobile browsers; real gamepad and touch hardware; Google Fonts
  rendering of the old Turbo Rush page (external requests answered locally
  with empty bodies); the 3-strike rule was not needed.


## Run 2026-12-20 (d) — OmniOpt v2.62.5: zero-malloc hot loops, interned ops

- **The interpreter hot loops are ZERO-MALLOC** (the v2.62.4 pass
  killed per-tuple/per-batch churn; this one kills the PER-INSTRUCTION
  allocations):
  - the scalar `exec`: Op/Call/Helper operands gather into a reusable
    env buffer (the old path `collect()`ed a fresh Vec<u64> per
    executed instruction — thousands of heap round-trips per gate
    battery);
  - the packed `exec_packed`: helpers/prims gather into reusable
    lane+scalar buffers (the old path built a Vec<[u64;8]> plus a
    Vec<u64> PER LANE — up to 9 round-trips per instruction);
- **`Instr::op` is `Arc<str>`** — the op name is interned: a clone is
  a refcount bump, not a String allocation (the hoist/Kahn/collapse
  sites push hundreds per kernel; ~44 construction sites converted,
  all verdicts byte-identical);
- **the canonical cache key builds in a reused thread-local buffer**
  (the byte stream — and therefore every cache key — is UNCHANGED;
  only the fresh ~1.5 KB String per probe is gone; the flow probes
  twice per run);
- **the stratified battery joins the corner cache** (Arc share per
  (width, frame, count) class — stage1_stratified rebuilt the
  64-tuple fuzz set per call);
- the `--proof` witness loop (soulcascade) and the analyze routes
  (scalar + packed) run on the SHARED demo planes with pooled envs
  (the witness loop used to clone 3 planes × 2 envs PER TUPLE — 128
  plane copies per proof).
- **Verification**: soul suite 211/211, selftest PASS,
  test_omniopt_gfx.sh PASS 18 FAIL 0, state gate 90/90 + 9/9,
  render_gate --strict ALL GREEN, all kernel verdicts unchanged
  (ggxSpec/renderTileVecCore/shadeHitBaked/skinvBlend/presentTail
  ACCEPTED; shadeHit incumbent stands — the floor-commute law).

## Run 2026-12-20 (c) — OmniOpt v2.62.4: the insane memory/bandwidth pass

- **The arena/env plane (soul)** — measured cuts, all gates green after:
  - `TkEnv.fields`/`PackedEnv.fields` are now `Arc<[u64]>` SHARES:
    every env of a (name.len, width) class references the same plane
    bytes — the per-env plane memcpy (384 copies ≈ 1.2 MB per gate
    battery) is gone; the plane cache builds once per class.
  - env POOLING: stage1 + stratified + render_frames + packed_equiv
    allocate TWO envs per battery and `reset()` per tuple/frame/batch
    (the old code allocated 128 envs per stage-1 call);
    packed_equiv's per-batch plane clone is dead too.
  - the CORNER-TUPLE battery is the thread-local Arc share (one
    build per (width, frame) class — stage1 built it up to 4×/run);
    `demo_planes_shared` gives the elim/signature routes the same.
  - render_frames builds the per-frame scene ONCE (not twice) and
    pools both envs across frames.
- **GfxCache v63 (bandwidth)** — the compact record: 24 B head +
  winner text (the v2.62 record was ~208 B — the two strings were
  100% derivable; the line re-renders from flags/numerics —
  stage-2 kind table included). 8.7× smaller records, measured 71 B
  on disk per ggxSpec verdict (vs 212 B). ONE file read per process
  (the 2.4b probe + funnel opens re-used to cost 2 full reads);
  dedupe-on-open compaction rewrites legacy GFX6/duplicate logs
  ONCE (a clean GFX7 file is never rewritten); `put` never
  re-appends a known key.
- **The clip-scratch refusal RESOLVED** (v2.62.3 left it "not
  provable"): investigating the guard found the REAL issue — the
  indexed path clamped `ni` to the index array's CAP, not to
  MAX3D_TRIS·3, so a cap > 768 tris walked past the tri-scratch
  tables (a latent out-of-bounds WRITE). The clamp now mirrors the
  vertex side's own bound; state gate 90/90 + 9/9 and render_gate
  --strict ALL GREEN prove byte-identity (the 1.4 MB scratch itself
  stays — the arrays are the price of the no-alloc draw path).
- **Verification**: soul suite **211/211** (209 + 2 new cache tests),
  selftest PASS, test_omniopt_gfx.sh **PASS 18 FAIL 0** (211 pin),
  state 90/90+9/9, render_gate --strict ALL GREEN.
## Run 2026-12-20 (b) — OmniOpt v2.62.3: ggxSpec unlocked, poison parity, the memory pass

- **ggxSpec ACCEPTED (no refusal)** — both targets, **87.6% cut, 113
  steps → 14 ops**. Per-tuple tracing found the REAL blockers (not the
  gate): three closed-form bugs — the b=None branch borrowed the
  idx_sum slot as its zero-const (out = a·Σk + 28), the coefficient
  hoist dropped the Const terminators (dd computed from undefined
  slots → spurious poison), and a DFS pop-order reverse is NOT a
  topological order on diamonds (d computed before its const) —
  replaced by Kahn's sort. Plus POISON-PARITY semantics: both sides
  undefined on the same tuple = the shared trap, agreement;
  one-sided = mismatch (fail-closed) — applied at packed_equiv AND
  stage1 (stage3 already had it). 4 new tests (parity semantics,
  packed mirror, ggxSpec sweep, bounded cache).
- **The memory pass (soul)** — measured maxrss 5.3 MB (single kernel)
  / 3.2 MB (8-kernel × 2-target battery):
  - field_env rebuilt the 3 demo planes PER TUPLE (32 calls stage1,
    128 stratified) → thread-local plane cache keyed (name.len,
    width): one build, clones thereafter;
  - packed_equiv rebuilt the planes PER BATCH → hoisted out of the
    chunk loop;
  - GfxCache::put had a DISK bug: fs::write TRUNCATED the file each
    put (the cache never accumulated — only the last verdict
    survived) → OpenOptions append; PROVEN: a cold process now hits
    BOTH keys written by earlier runs;
  - the in-memory map grew unboundedly → bounded LRU (1024 entries,
    insertion-order deque eviction) + test.
- **The memory pass (engine)** — `.render_cache` grew a new hash dir
  per render/style edit, never pruned → bounded prune (keep newest 8;
  LILA_RENDER_CACHE_MAX env; 0 = unbounded) — PROVEN: 12 distinct
  capacity edits → 8 dirs kept. Static-scratch audit (honest): the
  render3d clip scratch (~1.4 MB bss) is indexed by tri over the full
  MAX3D_TRIS range — shrinking it is NOT safely provable without a
  max-concurrent-straddler bound; left untouched (byte-identity law).
  Gates after the memory pass: state 90/90 + 9/9 PASS,
  render_gate --strict ALL GREEN, test_omniopt_gfx.sh **PASS 18
  FAIL 0** (209/209 suite pin).

## Run 2026-12-20 — OmniOpt v2.62.2: perceptual lane, SIMD .ll frontend, engine-derived fixtures, --soul-opt

- **Change 1 — the perceptual floor-sum family** (`perceptual.rs`):
  `acc += ⌊(a·k + b)/c⌋` folds to `⌊(a·Σk + b·N)/c⌋` with the drift
  certified by interval arithmetic. BAKED-coefficient .ll
  (`shadeHitBaked.ll`) is EXACT on every input → ACCEPTED in the
  strict lane (83.6% cut). Runtime coefficients with mined u8
  domains: certified drift 4 LSB at N=6/c=4 — NOT emitted (the
  4-stage corner battery is domain-blind; the honest report line
  `PERCEPTUAL floor-sum certified drift … — NOT emitted`), never
  shipped past the gate. Strict mode untouched (shadeHit incumbent
  stands, as before).
- **Change 2 — the SIMD .ll frontend** (`ir_parse.rs`):
  extractelement/insertelement/shufflevector lift as lane-slot
  forwarding chains; `@llvm.fma.f32` lifts as ONE fused Op node (eval
  + packed + WGSL emitters agree — the i64-widened product never
  wraps); multi-exit loops lift (the early-exit branch is the
  runtime's business; the arithmetic plane carries the icmp value).
  Accepted end-to-end: `fmaLoop` (85.7%), `shuf` (96.6%),
  `vecLaneKernel` (90.8%).
- **Change 3 — the engine-derived fixtures** (`tools/omniopt/kernels/`):
  `skinvBlend.ll` (skin3's 4-bone blend + the Q24.8 >>8 tail) — the
  composed-coefficient fold w·m·Σk with the EXIT-BLOCK TAIL lift
  (ir_parse now carries the ret value's def chain as a post-loop
  tail) → ACCEPTED both targets (75.0% cut).
  `presentTail.ll` (finalByte's ACES rational + Bayer core) — the
  new k-INVARIANT-SUM family (LICM hoist + N·c) → ACCEPTED both
  targets (88.8% cut). `ggxSpec.ll` — honest refusal: the computed
  udiv divisor fails the zero-trust battery (the gate's own verdict,
  recorded in the report). splat3d keeps the built-in corpus demo.
- **Change 4 — the `--soul-opt` hook** (`compiler/src/opt/render_soul.rs`,
  ~140 lines, the WHOLE surface): `lilac render --soul-opt` (or
  LILA_SOUL_OPT=1) runs `soul gfx-synth` on the exported kernel pair
  and APPENDS the SOUL-OPT LEDGER (verdicts + winners) to
  generated_renderer.zig/.wgsl — before the naga validation
  (fail-closed). DEFAULT BUILDS: proven byte-identical
  (sha256 56812d9a… before == after, no flag → no run → no bytes).
  The wiring invariant now pins the opt-in doctrine: runtime/src,
  spec, hosting stay clean; compiler/src soul references confined to
  render_soul.rs + the verb plumbing.
- **Gates**: soul suite **205/205** (191 v2.62 + 14 new);
  `test_omniopt_gfx.sh` **PASS 18 FAIL 0** (soul build + suite +
  selftest, both-target runs over the LILA pair + new fixtures, the
  direct-WGSL rejection, the clean default path, the confined
  compiler surface, state gate 90/90 + 9/9, render_gate --strict ALL
  GREEN, both sabotage legs).
- **Not done**: the separate memory-side optimization pass (the
  compute side IS the family cuts; no heap/allocation changes were
  made this run); a real 3DGS .ll fixture needs phi-web lifting
  (the multiplicative T-recurrence) — future slice.

## Run 2026-12-20 — OmniOpt v2.62.1: the Σ-index family fires on renderTileVecCore

- **The change**: `tools/omniopt/soul/src/resynth.rs` gained the
  Σ-index Tier-1 family (`classify_index_sum` +
  `collapse_index_sum`): an `acc += f(k)` loop body whose term is
  exactly `a·k + b` with RUNTIME (argument) coefficients collapses
  to `a·Σk + b·n` where `Σk = n·lo + n(n−1)/2` — exact modular
  arithmetic (the wrapping ring), Faulhaber degree-1 with runtime
  coefficients. Wired first in `gfxsynth.rs` Tier 1; the closed form
  writes the ORIGINAL kernel's out slot (the gate's stage-1/3
  slot-by-slot comparison contract). 3 new unit tests (the exact
  `.ll` texts, the floor refusal, bruteforce algebra at w32);
  suite 191 → 194.
- **Results**: `renderTileVecCore.ll` now ACCEPTED on BOTH targets —
  stage1 PASS(128 tuples incl. the stratified strata), stage2 PASS,
  stage3 PASS (3 frames, 0 diff bytes), stage4 PASS (90.8% cut;
  65 steps → 6 ops). `shadeHit.ll` honestly refused — the family
  prints `tier1 refuse: Σ⌊f(k)/4⌋ does not fold — floor and sum do
  not commute` — the incumbent stands (no guessed rewrite reaches
  the gate).
- **Docs/gates**: `docs/OMNIOPT.md` results table + blocker section
  updated; `scripts/test_omniopt_gfx.sh` now expects renderTileVecCore
  ACCEPTED on both targets and pins the suite count at 194.
  Whole gate: **PASS 17 FAIL 0** (soul build + 194/194 + selftest,
  both-target runs, direct-WGSL frontend rejection, no render-path
  wiring, state gate 90/90 + 9/9, render_gate --strict ALL GREEN,
  both sabotage legs).
- **Still not wired into the render path** (unchanged doctrine): the
  two remaining blockers from OMNIOPT.md §"Why the wiring rule blocks
  a merge" — soul has no WGSL input frontend, and the accepted kernel
  is the `.ll` export pair, not the engine's generated Mosaic WGSL.
  What DID change: the exported pair's renderer core now has a
  proven-equivalent closed form, so condition (a) of the wiring law
  is satisfied for THAT kernel; the Mosaic-WGSL-frontend blocker is
  the next precondition.

## Run 2026-12-22 — Slice 16: `lilac export` one-command bundles

- **CLI**: `lilac export <cart> [--target web|linux] -o <dir> [--zip] [--title "..."]`
  (`--target` default `web`; `-o`/`--out`; `--zip` writes sibling `<dir>.zip`).
  Usage/help updated. Targets `web` and `linux` only; `windows` returns
  `E_EXPORT_UNSUPPORTED_TARGET` naming the target. No downloads, no new crates.
- **Templates**: checked-in `templates/export/web/{index.html,loader.js,manifest.json,README.txt}`
  and `templates/export/linux/{run.sh,manifest.json,README.txt}`. Own
  single-pass `{{NAME}}` substitution (`TITLE`, `CART_NAME`, `CART_SHA256`,
  `ENGINE_VERSION`, `GIT_COMMIT`, `BUILD_ID`, `SOURCE_DATE_EPOCH`,
  `WASM_FILE`, `LOADER_FILE`, `BINARY_FILE`, `CART_FILE`, `CART_B64`).
  Missing template, unknown/malformed placeholder, or leftover `{{` in output
  -> `E_EXPORT_TEMPLATE` with file (and placeholder where applicable); missing
  cart -> `E_EXPORT_NO_CART`; IO/bad epoch -> `E_EXPORT_IO`. The web page is
  clean standalone (canvas, keyboard/pointer/touch), loader `/ 14-byte stream`,
  no demo HUD/comments; the compiled cart is embedded base64 in `loader.js`.
- **Bundles**: web `index.html`, `game.wasm`, `loader.js`, `manifest.json`,
  `README.txt`; linux `run.sh`, `lila-runner`, `game.libyte`, `manifest.json`,
  `README.txt` (`run.sh`/binary `0755`). `manifest.json` fixed key order:
  `target`, `cart_name`, `cart_sha256`, `engine_version`, `git_commit`,
  `build_id`, `source_date_epoch`; source-cart SHA-256 from cart bytes; no
  absolute paths and no wall-clock time. `build_id` = first 16 hex of SHA-256
  over target/cart/title/source sha/compiled-cart sha/engine/git/epoch.
- **Reproducibility**: two clean exports byte-identical; hand-written ZIP
  (method 0 stored, sorted names, UTF-8 flag, fixed attrs, DOS UTC mtime from
  `SOURCE_DATE_EPOCH`, default `0` clamped to DOS 1980-01-01) byte-identical
  across two `--zip` runs separated by 2.2 s. `SOURCE_DATE_EPOCH=1700000000`
  recorded and gives zip mtime 2023-11-14 22:13:20.
- **Release path / dead strip**: export compiles through `front::load_source`
  + release `compile_source` (same as `lilac build`; not dev watcher) and
  copies checked-in release artifacts `web/lila.wasm` and `runtime/runner`.
  Web bundle `game.wasm` is the pinned default **1,081,598 B**, sha256
  `32a23fd8f19301f43baf953bdb5c6f7e8578787360953fd2dea2c15132087dda` —
  dead-feature knobs preserved. Scope truth: `soul` cannot enter this path
  (`docs/DEV_RELOAD.md`: no WGSL frontend/no collapse candidate); full `forge`
  asset packing needs mapping/corpus and adds files outside these bundles;
  the content-addressed render cache belongs to `lilac render`. No new
  optimizer/cache stage was added; recorded in `docs/EXPORT.md`.
- **Hashes / bundles (demo/micro.lila, 60 ticks, `--title "Micro Test"`)**:
  pinned ABI state hash `0x4FA28A2197DC3F38`, equal from Node-instantiated
  web bundle Wasm + embedded cart, exported linux `run.sh` (rc=0), and native
  runner. Bundle sizes: web **1,090,055 B** (`index.html` 604, `game.wasm`
  1,081,598, `loader.js` 6,977, `manifest.json` 280, `README.txt` 596; web
  `--zip` 1,090,559 B); linux **13,698,699 B** (`run.sh` 141, `lila-runner`
  13,697,648, `game.libyte` 138, `manifest.json` 282, `README.txt` 490;
  linux `--zip` 13,699,203 B).
- **Gate `scripts/test_export.sh`**: PASS=34 FAIL=0 normal checks; three
  sabotage legs each asserted landed, rebuilt and went red: skip `{{TITLE}}`
  substitution (leftover `{{TITLE}}` in `index.html`), wall-clock ZIP mtime
  (`two --zip exports differ`), drop `cart_sha256` from manifest (`web
  manifest: cart_sha256 ...`). Named-error checks cover unknown target,
  missing cart, unknown placeholder, missing template file. `--checks-only`
  mode callable. No gate text assertions were edited elsewhere.
- **Gate sweep**: `cargo test --release` from `compiler/` **451 lib** + **195
  bin** passed, 2 ignored (2 new export unit tests); `test_state_gate.sh`
  90/90 hashes + 9/9 snapshots; `test_fp_rules.sh` PASS; `render_gate.sh
  --strict` ALL GREEN; `test_front_cs.sh` PASS 48 checks; `test_dev_reload.sh`
  run alone PASS 20 FAIL 0; own export gate ALL GREEN. Golden hashes unchanged;
  tracked generated files restored before commit.
- **NOT VERIFIED** (`docs/EXPORT.md`): no real browser playback (Node
  instantiate only); no Windows/macOS/Android/iOS targets or real OS install;
  no signing/installer/icon/metadata packaging; no soul/forge asset pack in
  bundles; ZIP read back with Python `zipfile` only.

## Run 2026-12-22 — Slice 15g: C# front end

- **Survey at 4809acc** (before fixes): `lilac front/build demo/front/Game.cs`
  PASS (5 entities, 17 fields, 3 globals, 8 fns; 1022 B). PASS for struct
  fields/spawn/pools/foreach/for/static class/attributes/compound assignment/
  basic Math and law rejections. FAIL for struct methods, flat plain-class
  instances, RingQueue/LilaStack, module/local arrays, switch, `Lila.Rand()`,
  `Math.Sin/Cos` non-ang, Sqrt/Pow/Hypot, `[LilaAnim]`, named malformed syntax
  diagnostics, and C#+Lua mixing. Full table in `docs/FRONTENDS.md`.
- **Fixes**: extended the existing `host_parse.rs` adapter in place; shared IR,
  LAWS, mangle and text round-trip unchanged. C# struct/class methods become
  helpers, flat class fields globals; queue/stack/array declarations lower to
  LILA forms; switch to if/else; `Lila.Rand()` -> `rand(65536)`; C# Math
  wrappers; `[LilaAnim]`; named `E_CS_SYNTAX`, `E_CS_LUA_MIX`,
  `E_CS_UNSUPPORTED` with file:line:column; no panic on malformed input.
- **Fixtures/gate**: 12 accepted `.cs` fixtures + `Game.cs` + `.lila`
  equivalents, 6 rejection fixtures, 1 C#/TS byte-identical pair `cs_byte`
  (166 B, sha256 `f621fb7b...`). `scripts/test_front_cs.sh` PASS **48 checks**:
  13 carts front/emit/build, pins equal Zig/C AOT/LLVM AOT/.lila, 3 sabotage
  legs landed/red (fixed->f32, Rand->host clock, mangle off unique-name
  assertion). Pins in `docs/FRONTENDS.md`. Wasm **0 B delta** (1,081,598 B,
  sha256 `32a23fd8...`; dead-strip proof: compile-time adapter, no
  host_parse/HostLang/LilaFrontIr in `runtime/src`). Timings median of 7 runs,
  no speedup claim: front 1.749 ms (1.405..2.985, spread 1.580); build 1.789 ms
  (1.528..2.274, spread 0.747); runner 60 ticks 38.912 ms (36.148..51.102,
  spread 14.954).
- **Preexisting TS gate repairs** (needed for unchanged `test_front_ts.sh` and
  `test_front_fuzz.sh` green): untyped TS params default to `number`;
  `law-2/numbers` is not masked by the general-TS fallback; browser-JS
  `requestAnimationFrame` carts route to `scripts/js_front.mjs` after both
  Rust adapters fail (KESTREL RUN). Named TS rejections stay loud; TS gate PASS
  (13 examples, 6 rejects, 3 general accepts, warning/include/wavfit) and fuzz
  gate ALL GREEN (9 checks).
- **Full gate sweep**: `cargo test --release` from `compiler/` 449 lib + 195
  bin passed, 2 ignored; `test_state_gate.sh` 90/90 hashes + 9/9 snapshots;
  `test_fp_rules.sh` PASS; `render_gate.sh --strict` ALL GREEN; full
  `test_audio.sh` rc=0 (D1, audio14 30/0, audio_fx 48/0, Vorbis 25/0, Ogg
  playback 41/0, Opus parse 74/0, celt 6/0, Opus decode 76/0); six Wasm-pin
  scripts `test_input_actions` 51/0, `test_scene_format` 22/0,
  `test_editor_gizmo` 19/0, `test_editor_shell` 26/0, `test_time_travel` 17/0,
  `test_dev_reload` alone 20/0. Existing golden hashes unchanged; tracked
  generated files restored.
- **Remaining gaps**: C#+Lua mixing impossible (`E_CS_LUA_MIX`); plain classes
  are flat instances, not reference objects; `List`/`Dictionary` and `new X`
  inside functions rejected; switch labels literal and `break` required; strict
  `i64` rules; `Math.Pow` only a whole compile-time exponent 0..8;
  `Atan2`/`Tan`/`Exp`/`Log` rejected; dict/sprites/music/sfx authoring outside
  the host subset; checker columns best-effort.

## Run 2026-12-22 — Slice 15f: Lua coroutines

- **API**: `coroutine.create(f)`, `coroutine.resume(co, ...)`,
  `coroutine.yield(...)`, `coroutine.status(co)`, `coroutine.wrap(f)`,
  `coroutine.isyieldable()` and `coroutine.close(co)` lower through existing
  `LUA_OP` selectors 66..78 (no new opcode, no wire change). `resume` returns
  `true, ...` on yield/finish and `false, error` on a body raise (15c value
  model); `status` returns the interned fixed names `suspended`, `running`,
  `normal`, `dead`; `wrap` returns a callable that resumes and re-raises a
  body failure at the call site; `yield` passes its arguments to the resume
  caller and returns the next resume arguments.
- **Named errors**: `E_LUA_CORO_CAP` (17th simultaneous live create),
  `E_LUA_CORO_BAD_HANDLE`, `E_LUA_CORO_DEAD`, `E_LUA_CORO_NESTED_YIELD`
  (yield across a pcall boundary), `E_LUA_CORO_SELF_RESUME`, and
  `E_LUA_UNSUPPORTED_YIELD_SITE` (yield inside an expression at compile time;
  yield outside a coroutine body at run time), all with line:column. Each is
  catchable by `pcall` and exits 1 with the named line uncaught.
- **Mechanical lowering/storage**: a coroutine body is a normal verified
  LILA-SSA function with a payload/tag parameter ABI. Each yield statement
  lowers to a selector carrying line, column and site id. Yield saves the VM
  frame + fixed SSA register region outside `c.mem` into static arrays in
  `lua_rt.zig`, zeros the hashed region, and saves the next instruction pc as
  the resume point; resume restores at the new base and enters the
  interpreter at that pc. No AST heuristics, no second interpreter, no
  allocator, no dynamic stack. Frame size is computed at compile time from
  the body's maximum live register count and baked into create metadata;
  16 live slots, no reuse/GC.
- **Hash/storage proof**: coroutine internals are **not in the state hash**.
  The gate's knob-on runner poisons the static coroutine frame at yield;
  output and 60-tick hash equal knob-off (`0xC55D6D091C5BBD2D` for
  `coro_suspended_state`). Gameplay globals/tables stay hashed.
- **Fixtures**: 18 new positive `.lua` fixtures + `coro_close.lila` partner
  and 6 uncaught probes. 60-tick pins equal Zig = C AOT = LLVM AOT (and
  `.lua` == `.lila` for `coro_close`): `coro_plain 0xB1AA708AB06F087E`,
  `coro_yield_values 0xF6E21959013D2F67`, `coro_multi_yield
  0x3A4233883BC7353B`, `coro_loop 0xFE8B2A910B669DFC`, `coro_nested
  0x50F0958DFC6BC528`, `coro_parameters 0xBA5675A78E8D385F`, `coro_wrap_happy
  0x5D4CCE86E0BBCA20`, `coro_wrap_error 0xCC81BA140B600EF6`, `coro_status_all
  0xFE18A2E34146A73A`, `coro_close 0xE7D2186CEDF36F3D`, `coro_dead_error
  0xF851A678999D26B4`, `coro_cap_error 0xD9E3B1A40F1784A2`, `coro_bad_handle
  0x1A68F5914F441D91`, `coro_yield_outside 0xE5283AF96851FB60`,
  `coro_nested_pcall_yield 0xBD2C32A6F343608F`, `coro_self_resume
  0x0DB5BFCCC1BFBF7E`, `coro_isyieldable 0x6CD0887FD58E84E2`,
  `coro_suspended_state 0xC55D6D091C5BBD2D`.
- **Compiler follow-up**: function literals passed directly to `pcall`/`xpcall`
  now run `expr_ty` so their captured locals are computed (needed for pcall
  closures that hold coroutine handles); coroutine bodies returning one
  dynamic/string/nil value use the multi-result buffer so the tag survives.
  Every old pinned hash is unchanged.
- **Gate**: `scripts/test_lua_frontend.sh` now has 53 pinned outputs, 28
  `.lua`/`.lila` hash pairs, 18 literal coroutine pins, 15 uncaught checks, a
  compile-time yield-expression assertion, the static-frame knob probe and
  15 sabotage legs (3 new asserted landed before build and red: resume restart
  at top `[true,1,true,1,...]`, yield nil `[nil,nil,...]`, cap removed
  `[true,1,suspended]`). Pass **592 FAIL=0**. Wasm LUA off **1,081,598 B**
  sha `32a23fd8...` (pin unchanged), on **1,112,080 B** sha `56ec821f...`
  (+30,482 B); dead-strip off build byte-identical to pin.
- **Timings (median of 5 runs with spread, no speedup claimed)**: `lilac build
  coro_loop.lua` 1.865 ms (samples 1.808..2.497, spread 0.689 ms); runner
  60-tick `coro_loop` 35.193 ms (samples 35.071..35.566, spread 0.495 ms).
- **Gate sweep**: own Lua gate PASS=592 FAIL=0; `cargo test --release`
  from `compiler/` 449 + 195 passed, 2 ignored; `test_state_gate.sh` 90/90
  hashes + 9/9 snapshots; `test_fp_rules.sh` PASS; `render_gate.sh --strict`
  ALL GREEN; feature gates `test_input_actions` 51/0, `test_scene_format`
  22/0, `test_editor_gizmo` 19/0, `test_editor_shell` 26/0,
  `test_time_travel` 17/0, `test_lsp` 33/0; `test_dev_reload` run alone
  20/0. Full `test_audio.sh` rc=0 (D1, audio14 30/0, audio_fx 48/0, Vorbis 25/0,
  Ogg playback 41/0, Opus parse 74/0, Opus celt core 6/0, Opus decode 76/0).
- **Still missing**: no coroutine execution in Wasm, no `pcall`-across-yield
  continuation, no coroutine GC or slot reuse, no `coroutine.running`; yield
  must be a statement and wrapper handles are statically bound locals.

## Run 2026-12-22 — Slice 15e: Lua metatables, `__index` and `__newindex`

- **Builtins**: `setmetatable(t, mt)`, `getmetatable(t)`, `rawget(t, k)` and
  `rawset(t, k, v)` lower through the existing `LUA_OP` bridge. `t` must be a
  table (else `E_LUA_MT_BAD_TABLE`); `mt` must be a table or nil and
  `__index`/`__newindex` values must be a table/function (else
  `E_LUA_MT_BAD_VALUE`); indexing a non-table on the mt-aware path is
  `E_LUA_MT_NOT_TABLE`. `setmetatable` returns `t`; `getmetatable` returns nil
  on a plain table; raw access never consults a metatable.
- **Rules**: missing raw key consults `__index`: a table is searched (with
  recursion through its own metatable), a function is called as `f(t, k)`.
  `t[k] = v` on a missing raw key consults `__newindex`: a table receives the
  write (with recursion), a function is called as `f(t, k, v)`. Chain depth is
  capped at 8; over the cap is `E_LUA_MT_DEPTH` with line and column, probed
  both caught and uncaught. `t[k] = nil`, `#t`, `type()`, `print` and existing
  string rules work through this path.
- **Storage rule**: links live in the hashed tail of the existing
  `__ssa_regs` array, cells `16000..16383` (192 slots x 2 cells:
  `[table_handle+1, metatable_handle]`, 0 = free). Those cells are zero in
  every 15a/15b/15c fixture; no table layout moved and every old 60-tick hash
  is unchanged. Only sources containing `setmetatable` (`uses_mt`) take the
  new path; old table get/set code is untouched. Metamethod functions get a
  dynamic ABI (expanded tag/payload params, two-cell return through the result
  buffer); closures are marked in the payload high bit and invoked through
  `luaProtectedExec`, so pcall catches metatable errors.
- **Not added**: `__call`, `__len`, `__tostring`, `__eq`, `__lt`, `__add` and
  the arithmetic metamethods are ignored (plain miss; built-in `#`, `type`,
  `print`, comparison and arithmetic behavior is unchanged). Selectors
  48..65 extend `LUA_OP`; no new opcode and no wire change.
- **Fixtures / hashes**: 10 new paired fixtures (`mt_index_table`,
  `mt_index_func`, `mt_chain`, `mt_newindex_table`, `mt_newindex_func`,
  `mt_raw_bypass`, `mt_setmeta_return`, `mt_getmeta_plain`, `mt_nil_remove`,
  `mt_depth_over`) plus 4 uncaught error probes. New 60-tick hashes (Zig = C
  AOT = LLVM AOT; `.lua` == `.lila`): `0x122DF3DE5FE78651`,
  `0xF5DE5013007A851B`, `0xAC71FA3A5529A79A`, `0x44A0DD4F96D774E2`,
  `0xFAF985AC603CCB8A`, `0x1AFADBACC617150A`, `0x1857C244919BEF2A`,
  `0x2BF25A09FF341618`, `0xC0CB19B03F9B3F52`, `0xAD221D7FFA29F7C5`.
- **Determinism fix**: `keep_live` in `lua_lower.rs` iterated a HashMap's
  values, so `.lua` cart bytes varied between compiler processes for loops
  with multiple live values; this broke AOT cart-hash pairing. It now sorts
  live registers before emitting keeps; `.lua` cart bytes are repeatable.
  Helper param cap in the host checker rose 3 -> 7 so mirror `.lila` programs
  can declare the 6-param dynamic ABI.
- **Gate**: `scripts/test_lua_frontend.sh` now has 35 pinned outputs, 27 hash
  pairs, 9 uncaught cases and 12 sabotage legs (3 new: `__index` never
  consulted, `__newindex` writes the original table, depth cap removed).
  Wasm LUA off **1,081,598 B** sha256 `32a23fd8...` (default pin unchanged),
  on **1,101,751 B** sha256 `324ffe76...` (+20,153 B); dead-strip proof keeps
  the off pin byte-identical.
- **Gate sweep (all green)**: own gate PASS=442 FAIL=0; `cargo test
  --release` 449 + 195 passed (2 ignored); state 90/90 + 9/9; fp PASS; render
  strict ALL GREEN; full audio rc=0 (D1, 30/0, 48/0, 25/0, 41/0, 74/0, 6/0,
  76/0); feature gates 51/0, 22/0, 19/0, 26/0, 17/0, 20/0 and LSP 33/0.
- **Still missing**: only `__index`/`__newindex` exist; no other metamethods,
  no protected `__metatable`, no weak tables, no coroutine/io/os, and no real
  Wasm Lua execution.

## Run 2026-12-22 — Slice 15d: LSP server and VS Code extension

- **LSP server**: `lilac lsp --stdio` is a new subcommand on the existing
  `lilac` binary (no second binary). It speaks JSON-RPC 2.0 over stdin/stdout
  with `Content-Length` framing using the byte length and `\r\n\r\n` header
  end. Methods: `initialize` (`textDocumentSync` = 1 Full,
  `documentSymbolProvider`, `definitionProvider`), `initialized`,
  `shutdown`, `exit`, `textDocument/didOpen`, `didChange` (full text),
  `didClose`, `textDocument/documentSymbol`, `textDocument/definition`.
- **Diagnostics from real front ends**: `.lua` calls
  `front::lua::compile_lua` (the existing Lua lexer, parser, inference,
  lowering and LILA-SSA verifier); `.lila` calls the existing LILA
  `lexer::Lexer` and `parser::Parser`; no second parser and no duplicated
  error strings. Every `E_LUA_*` (and `E_SSA_*` from verification) becomes
  one diagnostic; LILA lex/parse errors use named codes `E_LILA_LEX` /
  `E_LILA_PARSE`. Diagnostics have severity error, source `lila`, message
  containing the named code, and LSP 0-based line/column (1-based 1:1 when
  a front-end error carries no position). `textDocument/publishDiagnostics`
  is sent after open and each change; parses publish an empty list. Any
  other extension publishes an empty list and does not crash.
- **Symbols/definition**: `documentSymbol` returns every top-level function
  and top-level global declaration/assignment (Lua `function f` and `f =`
  in main; Lila `fn f` and `global { name: ... }` / `arr` names) with name,
  kind, full range and selection range. `definition` returns the same-file
  declaration range for a call or name reference (Lua and Lila); it returns
  null when no matching declaration or token is found. Cross-file is not
  done. Nested Lua functions are not listed.
- **Protocol errors**: named short messages `E_LSP_BAD_FRAME`,
  `E_LSP_BAD_JSON`, `E_LSP_BAD_REQUEST`, `E_LSP_UNKNOWN_METHOD`. A bad frame
  or bad JSON produces an error response and the server keeps reading. On
  `exit`, status is 0 after `shutdown`, else 1.
- **VS Code extension**: plain folder `editors/vscode-lila/` with
  `package.json` (`lila` language id, `.lila`/`.lua` associations, TextMate
  grammar, `language-configuration.json`), `syntaxes/lila.tmLanguage.json`,
  `extension.js` (plain CommonJS using only Node built-ins and `vscode`,
  spawns `lilac lsp --stdio`, frames requests itself, maps
  `publishDiagnostics` to a `DiagnosticCollection`, `lila.lilacPath` setting
  and `Lila: Restart Language Server` command), and `README.md`. No npm
  dependencies, bundler, compile step or vendored language client.
- **Gate `scripts/test_lsp.sh`**: **PASS=33 FAIL=0**. Python stdlib stdio
  client runs 20 assertions against the real binary: initialize
  capabilities, bad frame/bad JSON/unknown method/bad request named errors
  with the server staying alive, good `.lua` empty diagnostics, known
  `E_LUA_LEX` at exact line/column, `didChange` fix to empty, break back to
  non-empty, exact documentSymbol names/ranges, definition on call and global
  reference, `.lila` parse/symbols/definition, unknown extension empty
  diagnostics, shutdown/exit status 0, exit without shutdown status 1.
  Static checks validate `package.json`, grammar and
  language-configuration as JSON and pass `node --check extension.js` (Node
  v24.22.1 on PATH). Three sabotaged-binary legs each have a marker asserted
  in `compiler/src/lsp.rs` before build, then the tree is restored and the
  gate must go red: diagnostic column +1 (red on `E_LUA_LEX` column 7 vs 6),
  definition range forced to line 99 (red on range mismatch), documentSymbol
  forced empty (red on `[]` vs names).
- **No runtime/opcode/spec/wire change**: default Wasm pin stays
  byte-identical **1,081,598 B** sha256
  `32a23fd8f19301f43baf953bdb5c6f7e8578787360953fd2dea2c15132087dda`
  (`web/lila.wasm` and `runtime/wasm.wasm` both match). State/golden hashes
  are unchanged.
- **Final Slice 15d gate sweep (one at a time)**: compiler `cargo test
  --release` **449 lib + 195 bin pass, 0 failed, 2 ignored**;
  `test_state_gate.sh` **90/90 hashes + 9/9 snapshots**; `test_fp_rules.sh`
  **PASS**; `render_gate.sh --strict` **ALL GREEN** (then restored
  `build/render_gate`); full `test_audio.sh` **rc=0** (D1; audio14 30/0,
  audio_fx 48/0, Vorbis 25/0, Ogg playback 41/0, opus parse 74/0, celt core
  6/0, opus decode 76/0); feature gates `test_input_actions` 51/0,
  `test_scene_format` 22/0, `test_editor_gizmo` 19/0, `test_editor_shell`
  26/0, `test_time_travel` 17/0, `test_dev_reload` 20/0; own
  `scripts/test_lsp.sh` **PASS=33 FAIL=0**; default Wasm pin unchanged at
  **1,081,598 B** / `32a23fd8...` in both `web/lila.wasm` and
  `runtime/wasm.wasm`. Golden state hash stays `0x0EE8340D99DBA6FF` at tick 5.
- **Not verified**: this machine is headless, so the VS Code extension is
  **NOT VERIFIED** in a real VS Code session; only the server, transcript
  gate and static checks were verified. `.lila` diagnostics do not run the
  full LILA checker/optimizer; no completion, hover, formatting, rename,
  references, workspace symbols, nested-function symbols or cross-file
  definition; no LSP server fuzz corpus.

## Run 2026-12-22 — Slice 15c: Lua errors and `pcall`

- **Errors and values**: Slice 15b's value model is unchanged. `error(value)`
  raises the value (interned string tag 4, number tag 1, table handle tag 3, or
  nil tag 0) with the call's line/column; `error(v, 1)` and `error(v, 2)` both
  work and the level is recorded only, never used to build a traceback.
  `assert(cond, msg)` raises the message when `cond` is false or nil, and when
  true returns all its arguments. Runtime-built messages (runtime `..`,
  `tostring`, `tonumber`, etc.) still return
  `E_LUA_UNSUPPORTED_DYNAMIC_STRING` with line:column. `debug`/`debug.*` and
  `traceback` stay named unsupported errors
  (`E_LUA_UNSUPPORTED_DEBUG`, `E_LUA_UNSUPPORTED_TRACEBACK`).
- **pcall/xpcall**: `pcall(f, ...)` returns `true, results...` on success or
  `false, errvalue` on a raised error, including 15b runtime errors (indexing
  nil/non-table, calling a non-function). `xpcall(f, handler, ...)` requires a
  plain Lua handler function with no captured upvalues; a handler that raises
  ends the run with a named error. `pcall`/`xpcall` results use the runtime
  result buffer and caught errors clear the pending error state, so a caught
  error does not stop the cart and does not change the rest of the tick's
  state hash.
- **No rollback implemented**: a caught error leaves Lua tables and globals in
  the state they had at the point of the error, i.e. changes committed before
  the failed call remain in place. Partial table-write rollback is **not**
  done. This is the stated semantics for Slice 15c.
- **Uncaught errors**: the runner prints a fixed stderr line
  `E_LUA_RUNTIME_ERROR:<line>:<col>: <value>` where `<value>` is `nil`, a
  number, a string or `table`, then exits with status 1. Existing 15b legacy
  index/call error lines are still printed after the unified line for those
  runtime errors. Gate pins exact lines for string, number, table, nil and a
  handler that raises.
- **Bridge**: `LUA_OP` selectors 37..47 added (`lua_pcall`, `lua_xpcall`,
  `lua_error_pos`, `lua_reset`, `lua_ret_push`, `lua_res_get_pay`,
  `lua_res_get_tag`, `lua_check_table_long`, `lua_error_long`,
  `lua_call_non_function_pos`, `lua_call_non_function_long`; positioned
  selectors encode line/col in `b`/`c`). No new opcode and no wire version
  change; multi-return functions compile with a Void LILA return and push
  results into the runtime result buffer.
- **Fixtures**: 8 new completion `.lua` fixtures (`error_string`,
  `error_number`, `error_table`, `assert_both`, `pcall_multi`,
  `pcall_runtime`, `pcall_nested`, `xpcall_handler`), each with a matching
  `.lila` program; 5 new uncaught fixtures (`uncaught_error`,
  `uncaught_number`, `uncaught_table`, `uncaught_nil`, `uncaught_handler`)
  checked by exit status, stderr text and line:column (not hash). New 60-tick
  state hashes, identical on Zig, C AOT and LLVM AOT (.lua == .lila):
  error_string `0x580B5D5EF465B75B`, error_number `0xA86526961C9EE2E7`,
  error_table `0xDBE32C261237B820`, assert_both `0x99E2EB58E108EA11`,
  pcall_multi `0xA64E1D3E4EE23751`, pcall_runtime `0x44585ACDEDAEA73F`,
  pcall_nested `0xC2E8261456D1FA42`, xpcall_handler `0xCBCE6FF6BEE02458`.
  All 15b hashes remain unchanged.
- **Gate `scripts/test_lua_frontend.sh`**: **PASS=292 FAIL=0**; 25 completion
  fixtures pinned and SSA verified; exact unsupported checks for debug,
  traceback and dynamic error messages; 5 uncaught exit/stderr checks;
  17 completion `.lua`/`.lila` pairs hashed on Zig, C AOT and LLVM AOT;
  9 sabotage legs asserted landed before build and each fails a pinned output:
  existing six plus pcall-true after failed call (`error_string`
  `[true,string,boom]`), error value drops to nil (`error_string`
  `[false,nil,nil]`), and uncaught error exits 0 (pinned rc!=0 fails, rc=0).
  Parallel Zig compiles are throttled to 4 at once to avoid OOM kills.
- **Wasm size/strip**: LUA off **1,081,598 B**, sha256
  `32a23fd8f19301f43baf953bdb5c6f7e8578787360953fd2dea2c15132087dda` (pin
  unchanged); LUA on **1,094,580 B**, sha256
  `259a43590feccd95fb439b0dbe101dcca87f5d09233f09308c35d19a31b7cb8d`
  (delta **+12,982 B** vs off; **+3,858 B** vs 15b's 1,090,722 B). Pool-bearing
  cart unchanged (`string_index_eq.libyte` 2,759 B); Wasm module unchanged
  with pool present. Dead-strip proof: a LUA-off Wasm build succeeds with
  `lua_rt.zig` replaced by `@compileError` and is byte-identical to the pin.
- **Timing (no speedup claim)**: `tests/particles/particles.lila` 128x96,
  60 frames, native ReleaseSafe runner, 9 alternating runs pinned to CPU 0:
  Lua off median **50.044 ms** (min 37.785, max 70.952, spread 33.167 ms);
  Lua on median **39.739 ms** (min 38.477, max 69.492, spread 31.015 ms);
  both state hash `0xE80D33E6A7BE5120`. Spreads overlap; no speedup claim.
- **Final Slice 15c gate sweep (one at a time)**: compiler `cargo test
  --release` **449 lib + 195 bin pass, 0 failed, 2 ignored**;
  `test_state_gate.sh` **90/90 hashes + 9/9 snapshots**; `test_fp_rules.sh`
  **PASS**; `render_gate.sh --strict` **ALL GREEN**; full `test_audio.sh`
  **rc=0** (D1; audio14 30/0, audio_fx 48/0, Vorbis 25/0, Ogg playback 41/0,
  opus parse 74/0, celt core 6/0, opus decode 76/0); six Wasm-pin scripts
  `test_input_actions` 51/0, `test_scene_format` 22/0, `test_editor_gizmo`
  19/0, `test_editor_shell` 26/0, `test_time_travel` 17/0, `test_dev_reload`
  20/0 alone, with default Wasm pin unchanged (1,081,598 B /
  `32a23fd8...`). Golden state hash stays `0x0EE8340D99DBA6FF` at tick 5.
- **Not verified / not started**: LSP/VS Code extension/editor work has not
  started; metatables/`__index`, coroutines, `io` and `os` were not started;
  dynamic strings remain a named gap; tracebacks are not built (levels only);
  partial table-write rollback is not implemented; Wasm leg is size/strip
  only (no browser/Wasm execution of a Lua cart); no compiler fuzz corpus for
  `.lua`.

## Run 2026-12-22 — Slice 15b: Lua value model for `nil` and interned strings (+ LSP scope confirmed)

- **Value model**: dynamic Lua values are SSA pairs `(tag: I32, payload: raw f32
  bits)` with tags 0 nil (no payload), 1 number, 2 boolean, 3 table handle,
  4 string pool index, 5 function. Static `LTy::Num`/`Bool`/`Table` keep the
  single-register fast path. Globals can hold nil as `name: f32` +
  `name__tag: s16`; dynamic call arguments pass the extra tag. `nil` can live
  in a table entry, global and call argument; `t[k] = nil` removes the entry
  and recomputes `#t`; a missing key returns nil; indexing nil returns the
  named runtime error `E_LUA_RUNTIME_INDEX_NIL: attempt to index a nil value`
  (non-table `E_LUA_RUNTIME_INDEX_NON_TABLE`).
- **Strings**: every literal goes into one compile-time pool baked in the cart
  cold-data trailer as `arr u32[N] __lua_strpool = [...]` (array id 0, zero
  init instructions); cells are `[count, offsets..., total_bytes, packed LE
  bytes]`. Fixed type names occupy indices 0..5; user strings follow in
  lowering order. Identity is the pool index, so equality and ordering compare
  indices; `#s` is byte length; `type()` returns the interned names and
  `type(x) == "table"` works; `print` renders nil as `nil` and prints strings.
  Dynamic string building (runtime `..`, `tostring`, `tonumber`) returns
  `E_LUA_UNSUPPORTED_DYNAMIC_STRING` with line:column and is a named gap; no
  side table and no allocator anywhere in this slice.
- **Tables/bridge**: 16-byte entries `[key_kind@0, key@4, val@8, val_tag@12]`
  over 16-byte header, capacity 255; old offsets unchanged, array+hash and
  holes identical on Zig, C AOT and LLVM AOT. `LUA_OP` selectors 23..36 added
  with no new opcode and no wire version change; Lua off Wasm pin unchanged.
- **Fixtures**: 10 new `.lua` files in `tests/lua/` (8 pinned output fixtures:
  `nil_global`, `nil_remove`, `missing_key`, `string_eq_order`, `string_len`,
  `type_all`, `print_nil_string`, `string_index_eq`; plus `dynamic_string` and
  `nil_index_error`); each pinned fixture has a matching `.lila` program.
  60-tick state hashes on Zig, C AOT and LLVM AOT all match (.lua == .lila and
  cross-runtime): samehash `0x60E229ADD1DADA5D`, nil_global
  `0x9080ECE9DE78D5A9`, nil_remove `0x0A2B681AE2A3F076`, missing_key
  `0xEE14EBC5AF93414A`, string_eq_order `0xEA8D331522013804`, string_len
  `0x234AA42195CA871F`, type_all `0x4EBB3B193333BB66`, print_nil_string
  `0xBD92ED2014F92483`, string_index_eq `0x5FDA47D50A83B9EB`.
- **Gate `scripts/test_lua_frontend.sh`**: **PASS=167 FAIL=0**; 17 pinned
  fixtures, SSA verified, exact errors (`E_LUA_UNSUPPORTED_DYNAMIC_STRING:3:8`
  and `E_LUA_RUNTIME_INDEX_NIL`), 6 sabotage legs asserted landed before build
  and each fails a pinned output (floorMod `[45,3,-4,4,-2]`, table string-key
  get `[100,0,4,15]`, call arg `[5,0,0]`, nil-remove `[3,nil,30]`,
  missing-key `[0,number,0,number]`, str-first-byte
  `[true,true,false,false,2]`).
- **Wasm size/strip**: LUA off **1,081,598 B**, sha256
  `32a23fd8f19301f43baf953bdb5c6f7e8578787360953fd2dea2c15132087dda` (pin
  unchanged); LUA on (includes string-pool runtime) **1,090,722 B**, sha256
  `c13d9be7ae4e7bfe85baae246353adbb118d5962131d10445547c8da99bd33b7`
  (+9,124 B); with pool present the Wasm module stays the same artifact
  (`1,090,722 B`, same sha256) because the pool lives in the cart, and the
  pool-bearing cart `string_index_eq.libyte` is **2,759 B**, sha256
  `1fccf93dc9c44a4e5df799c811808cf7b5a9d3946e06c38cbbb587c731b65eb1`.
  Dead-strip proof: a LUA-off Wasm build succeeds with `lua_rt.zig` (which
  contains all new pool runtime code) replaced by `@compileError` and stays
  byte-identical to the pin.
- **Timing (no speedup claim)**: `tests/particles/particles.lila` 128x96,
  60 frames, native ReleaseSafe runner, 9 alternating runs pinned to CPU 0:
  Lua off median **38.212 ms** (min 36.845, max 44.640, spread 7.795 ms);
  Lua on median **38.557 ms** (min 36.573, max 42.934, spread 6.361 ms);
  both state hash `0xE80D33E6A7BE5120`. Spreads overlap; no speedup claim.
- **Final Slice 15b gate sweep (one at a time)**: compiler `cargo test
  --release` **449 lib + 195 bin pass, 0 failed, 2 ignored**;
  `test_state_gate.sh` **90/90 hashes + 9/9 snapshots**; `test_fp_rules.sh`
  **PASS**; `render_gate.sh --strict` **ALL GREEN**; full `test_audio.sh`
  **rc=0** (D1; audio14 30/0, audio_fx 48/0, Ogg playback 41/0, opus parse
  74/0, celt core 6/0, opus decode 76/0); six Wasm-pin scripts
  `test_input_actions` 51/0, `test_scene_format` 22/0, `test_editor_gizmo`
  19/0, `test_editor_shell` 26/0, `test_time_travel` 17/0,
  `test_dev_reload` 20/0 alone with the default Wasm pin unchanged
  (1,081,598 B / `32a23fd8...`). Golden state hash stays
  `0x0EE8340D99DBA6FF` at tick 5; existing golden hashes unchanged.
- **Not verified / not started**: LSP stdio JSON-RPC server, VS Code plain
  folder extension and editor work are confirmed for a later slice and were
  not started in 15b. `pcall`/errors, metatables/`__index` and coroutines are
  the next priorities in that order; `io` and `os` stay named unsupported
  errors. Dynamic strings remain a named gap. Wasm leg is size/strip only; no
  browser/Wasm execution of a Lua cart was done. Existing golden state hash
  stays `0x0EE8340D99DBA6FF` at tick 5.

## Run 2026-12-20 — Godot-parity Slice 3c: editor shell as a LILA app

- **Editor app**: `demo/editor_kit.lila` + `demo/editor_kit.lilainput` +
  `demo/editor_scene.lilascene` (3 nodes: Root -> Child -> Torch, rotated and
  non-uniformly scaled) + `demo/editor_edit.txt`. Layout: Mosaic viewport
  (128x96, camera `cam3(28,12,-40,0,0)`), clickable node tree
  (`STree` kind 7), inspector field list (`NAME|POSITION|ROTATION|SCALE|COLOUR`)
  and one text value box. Live edits change spawned `SceneNode` fields, redraw
  the viewport and set the dirty flag; Ctrl+S exports TOML from an OutArena
  export buffer.
- **State isolation**: selection, active field, dirty flag, save sequence and
  export buffer live in `ui_controls.State` (OutArena `.ui`, outside `c.mem`).
  Node JS test compares hashes at equal frame count: tree/field/focus clicks
  leave the state hash unchanged; editing a node transform changes it.
  Loaded transform cells stay Q24.8 `fixed` / `ang`.
- **Rendering**: editor viewport equals a standalone scene cart with the same
  camera byte-for-byte (oriented `DRAWQ_OBOX` boxes, no axis-aligned fallback);
  editing position redraws the viewport. Rotation export converts `ang` cells
  back to degrees (`fixed(ang) * 45 / 512`), so 20 deg initial -> 20.039...
  due to cell quantization.
- **Web host/page**: `web/editor_host.js` wraps `web/ui_host.js`, paints the
  64x48 panel and `lila_present_frame` viewport, and bridges `onSave` to the
  readonly TOML textarea + copy button in static `web/editor_app.html`.
  Committed cart `web/editor_kit.libyte` = 5,618 B. Node synthetic-DOM tests
  (`scripts/editor_app_test.mjs`, 20/20) drive clicks, typing, named actions
  and Ctrl+S; no real browser was available here.
- **Native path**: `lilac scene edit <scene> --edits <script> -o <out>` in
  `compiler/src/scene_format.rs` + `main.rs`, with unit test; gate proves 5
  edits, parent-link rename, `scene check`, canonical edit->save identity and
  rebuild, plus unknown-node `E_SCENE_BAD_FIELD`.
- **Keyboard**: W selects up, S down, Escape clears, Ctrl+S saves; all via
  named actions in `editor_kit.lilainput` (6 actions/12 bindings,
  `lilac input check` pass); no raw key calls in `editor_kit.lila`.
- **Gate `scripts/test_editor_shell.sh`**: **PASS 26 FAIL 0**; anti-vacuous
  `--sabotage` prints `SABOTAGE editor-shell landed` as first line, corrupts
  exported position to `[0.0, 0.0, 0.0]` and exits 1 (19/20 checks).
- **Wasm size/strip**: engine `web/lila.wasm` + `runtime/wasm.wasm` =
  **1,007,870 B**, sha256 `a0a5350e8720ba5373ff5b7a2fff1059a7a63849defd450658e3a551fc773de3`
  with the editor page/app included or excluded (page 4,577 B and host
  3,993 B are static assets; editor app is separate 5,618 B `.libyte`; tiny
  no-editor cart stays 108 B, no-editor scene cart 933 B, neither carries
  editor strings). Only existing assertions changed: narrow Wasm size/sha
  pins in `test_input_actions.sh` / `test_scene_format.sh` (old 1,002,440 B /
  `f3556548...` -> new above). State goldens unchanged.
- **Gates**: `cargo test --release` **412 lib + 195 bin pass, 0 failed, 2
  ignored**; `test_state_gate.sh` 90/90 + 9/9; `test_fp_rules.sh` PASS;
  `render_gate.sh --strict` ALL GREEN; `test_scene_format.sh` 22/0;
  `test_input_actions.sh` 51/0; `test_ui_controls.sh` 55/0;
  `test_web_host_input.sh` 42/0; `test_oriented_box.sh` 31/0;
  `test_editor_shell.sh` 26/0; `test_wasm_fresh.sh` run on the commit.
- **Not run / open**: real browser pointer/clipboard/Ctrl+S and hardware
  touch/physical keyboard still need a person; no timing benchmark.

## Run 2026-12-20 — Godot-parity Slice 3b: oriented, non-uniform box

- **Opcode/spec**: `DRAWQ_OBOX` (`0xFE08`, wire v20, 10 stack pops, tier all)
  in `spec/render_spec.toml`; regenerated gen files via `cargo build --release`
  (never hand-edited); generated WGSL passes naga. Legacy 6-arg `drawq`
  unchanged. New argument form: `drawq(#slot, box, x,y,z,hx,hy,hz,rx,ry,rz,rgba)`
  (fixed Q24.8 x/y/z/half extents, `ang` cells rx/ry/rz, colour).
- **Convention** (in `docs/MOSAIC.md`): fixed-axis Euler XYZ in engine rotor
  sense, `R = Rz(rz) * Ry(ry) * Rx(rx)`; right-handed; quaternion from
  `rotor.fromAxisAngle` + `rotor.compose(qz, rotor.compose(qy, qx))`. Row64
  carries qx..qw and reciprocal half extents p0..p2; Mosaic and modern WGSL box
  arm consume them. No new entity fields; scene passes `SceneNode.rx/ry/rz`
  ang cells and `sx*4, sy*4, sz*4`; circle keeps old uniform path.
- **Fixtures**: `tests/oriented_box/obox_{30,45,60,scale,mixed}.lila` (angles
  30/45/60 about Z; half extents 2,1,0.5; non-cube 3,1.5,1 rotated X/Y/Z).
  `demo/scene_hand.lila` and `compiler/src/scene_format.rs` use the oriented
  form for box/mesh nodes.
- **Gate `scripts/test_oriented_box.sh`**: **PASS 31 FAIL 0** — PPM floors
  (`distinct>=200`, box cluster R+G+B>300 `>=250` px) and CPU ray/box
  silhouette `diff<=128` for all five (measured 86..90, scene 52); exact
  axis-aligned old 6-arg == new oriented PPM/hit byte-identical
  (`0x151845737A8840A5`); 0/255 colour boundary old==new (`min=0 max=221`);
  scene node PPM differs from old slot by 6144 px and hit rows match hand
  oriented (`0x6FEE3F242E4539C9`); RG10 oriented boxes `OBOX cases=20
  lanes=160 hits=160`, Zig vs WGSL `diff=0 words=5824`; per-fixture parity on
  Zig VM, C AOT, LLVM AOT, Wasm SIMD (all hits equal per fixture; LIR2 and ABI
  state equal across native/C/LLVM/Wasm); sabotage flips mosaic.zig r0y sign,
  asserts landed first, hit hash moves and 372 px differ.
- **Parity hit hashes**: obox_30 `0x8784B8682B496525`, obox_45
  `0x5C323FD8E847AD65`, obox_60 `0xEDF9250848B576A5`, obox_scale
  `0x524FD2E4BB3D3A65`, obox_mixed `0xDB86907BDAC918CA`; all four runtimes
  match each fixture, C/LLVM PPM+LIR2 byte-identical to Zig VM, Wasm ABI state
  equals native `--state-hash-abi`.
- **State/goldens**: existing goldens unchanged — `test_state_gate.sh` 90/90
  hashes + 9/9 snapshots; render_gate 124 goldens zero drift. Scene cart state
  hash moved `5c9be5630b553b47` -> `d3cbd61e42039985` because the larger drawq
  opcode leaves different dead stack bytes in hashed c.mem pages; SceneNode
  transform cells (Q24.8 fixed / ang) are unchanged and the derived quaternion
  is draw-only. Axis old/new carts show the same stack-residue hash change
  with identical PPM/hit output.
- **Wasm**: rebuilt `web/lila.wasm` + `runtime/wasm.wasm` **1,002,440 B**
  sha256 `f3556548...`; narrow size/sha pins updated in `test_input_actions.sh`
  / `test_scene_format.sh`; `tools/opt_render_modern_wgsl.mjs` accepts
  `chrome-linux64` playwright cache. Existing assertion changes disclosed:
  Wasm size/sha pins, `render_gate.sh` gen_spec_gates count 17 -> 18 (new
  generated oriented arity test), no other assertion changed.
- **Gates**: `cargo test --release` **411 lib + 195 bin pass, 0 failed, 2
  ignored**; `test_state_gate.sh` 90/90 + 9/9; `test_fp_rules.sh` PASS;
  `render_gate.sh --strict` ALL GREEN; `test_scene_format.sh` 22/0;
  `test_input_actions.sh` 51/0; `test_web_host_input.sh` 42/0;
  `test_opt_render_modern.sh` PASS; `test_oriented_box.sh` 31/0.
- **Not run / open**: real GPU WGSL parity (SwiftShader only); no timing
  benchmark for this slice.

## Run 2026-12-20 — Godot-parity Slice 3a: web UI host input

- **Host bridge**: new `web/ui_host.js` (`createUiHost`, `mapClientToUi`,
  `fitCanvas`) wires DOM pointer down/move/up/cancel, wheel, keydown/keyup,
  touch start/move/end/cancel, window focus/blur and resize into the Slice 2b
  `dom_ui_*` control layer and the Slice 2a raw input pool. CSS client coords
  -> DPR device pixels -> fitted backing store -> 64x48 UI framebuffer;
  `fitCanvas` sets backing = CSS size x DPR; outside input is neutral
  `(-1,-1)`, captured drags clamp to the canvas edge; wheel only forwards
  when over a scroll control.
- **Pointer/touch capture**: one active owner (pointer id or touch
  identifier) from a control hit until its pointerup/touchend/cancel;
  drags forward clamped moves after leaving the canvas; second finger/pointer
  down/move/up cannot steal or release it; `setPointerCapture` used when
  available.
- **Key rule**: when a text control is focused, printable ASCII,
  Backspace, Delete, Enter, ArrowLeft/Right, Home/End go directly to
  `lila_ui_text_char/key` and are not written to the raw pool (so
  `ui_type_*`, `ui_tab_next` on KeyE etc. do not also fire); Shift stays raw
  for Shift+Tab and drives text selection; repeat/held keydowns are ignored
  so a held key fires once; blur clears held/raw keys and capture.
- **Wasm exports**: additive `lila_ui_*` functions in `runtime/src/ui_controls.zig`
  + `runtime/src/wasm.zig` (pointer/wheel/hit/focus/focus-kind/text
  char/key/shift, state getters, `lila_ui_present_rgba` 64x48 RGBA8 staging
  buffer). `web/ui_kit.libyte` (4,450 B) is the committed demo cart.
- **Static page**: `web/ui_preview.html` shows `ui_kit` controls with on-page
  help, loads `lila.wasm`, `ui_kit.libyte`, `ui_host.js`, `input_actions.js`
  from a plain static server with no open-time build; draws the 64x48 RGBA
  frame scaled to the DPR-fitted canvas. Existing `web/index.html`,
  `web/turbo_rush.html`, `web/editor.html` untouched.
- **Gate `scripts/test_web_host_input.sh`**: **PASS 42 FAIL 0** — static
  files/cart freshness/existing pages, Wasm size/sha pins, Node synthetic DOM
  checks (25: non-blank RGBA frame, click lands on select/tabs/slider at 3
  window sizes x DPR 1/2, wheel over scroll moves / elsewhere inert, drag
  keeps owner after leaving canvas, second finger cannot steal, pointer up
  releases and next click lands, typing edits text without firing game
  actions, held key fires once, Enter/Backspace text layer, blur clears,
  action KeyE/Tab still work outside text, touch start/move/end drives
  slider with second touch ignored, resize at DPR 1.5 keeps hit boxes),
  anti-vacuous `--sabotage` (`SABOTAGE ui-scale landed` first, click misses,
  exit 1), existing gates: state 90/90 + 9/9, fp rules PASS, input actions
  51/0, scene format 22/0, ui controls 55/0 (includes `render_gate.sh
  --strict` ALL GREEN). Docs: `docs/WEB_UI_HOST.md`; `docs/UI_CONTROLS.md`
  and `docs/ENGINE_MAP.md` updated.
- **Wasm**: rebuilt `web/lila.wasm` + `runtime/wasm.wasm` **1,000,060 B**
  sha256 `6278cd99...`; narrow pins updated in `test_input_actions.sh` /
  `test_scene_format.sh` (only existing assertions changed); cargo test
  --release **410 lib + 195 bin pass, 0 failed, 2 ignored**.
- **Not run / open**: real browser pointer capture, multi-touch hardware,
  wheel/keyboard layout/IME and canvas presentation; editor shell wiring is
  Slice 3b; no timing benchmark for this slice. Focus remains the linear
  `ctl_id` cycle.

## Run 2026-12-20 — Godot-parity Slice 2b: UI controls

- **Controls** (`runtime/src/ui_controls.zig`, selectors 66..97, names
  `dom_ui_*`): scroll container (clipped lines, wheel + drag, clamp
  0..max(content_h-h), scrollbar), text input (caret, insert, backspace,
  delete, left/right/home/end, shift selection, Enter submit, single/multi
  line, polled value + `text_submitted`), rich text label
  (`<color=#RRGGBB>` and `<b>`), dropdown (open/close/item choice), slider
  (0..1 exact step snap + pointer drag), tab container (pointer click,
  keyboard/gamepad step), focus graph (ascending `ctl_id`, skips rich label).
- **Layout**: existing vbox/hbox/anchor pass publishes rects to controls via
  `control:`/`ctl_id:` spawn pseudo fields (VM module arrays
  `c.ui_control`/`c.ui_ctl_id`, `engine.uiLayoutPass` second loop). Demo
  `demo/ui_kit.lila` at 64x48 plus layout math checked at 64x48, 80x60 and
  96x72 (vbox `(2,2)` gap 2: y 2/11/22/31/40; anchor-center slider
  `(W/2,H/2,20,4)`).
- **Presentation state**: ALL UI state including the 64x48 f32 framebuffer
  lives in the new OutArena `.ui` section (64 KiB reserved on demand) and
  runtime strings in `.strings`; no `c.mem`, no hidden `__dom_*` arrays, no
  hash/snapshot impact. `dom_2d.paintQuad` is the pure OutArena rasterizer;
  `dom_webgl.exec/argCount/returnsInt/returnsFloat` route selectors 66+ to
  `ui_controls`; `strings.zig` gains `insertChar`/`deleteAt`.
- **Navigation**: `demo/ui_kit.lilainput` (14 actions, 28 bindings) wires
  `ui_focus_next` (Tab), `ui_focus_prev` (Tab+shift), `ui_focus_x/y` axis
  (arrows, gamepad d-pad and left stick, deadzone 0.5), `ui_accept`,
  `ui_type_a/b/c`, `ui_backspace`, `ui_delete`, `ui_shift`, `ui_tab_next/prev`;
  demo never polls raw keys. Focus order
  `select(0)->scroll(1)->text(2)->tabs(4)->slider(5)->select(0)`; only the
  focused control draws the yellow 1 px ring.
- **Runner**: `--probe` dumps UI control rows; `--ppm` falls back to
  `ui_controls.framePpm` when no hidden DOM state exists; `--corrupt-ui-clamp`
  sets `ui_controls.sabotage_clamp`, prints `SABOTAGE ui-clamp landed` and
  bypasses scroll clamping for the anti-vacuous gate leg.
- **Gate `scripts/test_ui_controls.sh`**: **PASS 55 FAIL 0** — files/map,
  layout at 3 sizes, scroll clamp 0/mid/39 + wheel/drag no overshoot, sabotage
  landed then clamp check failed (`scroll=-10`), text API + demo-action
  checkpoints, dropdown/slider/tabs, focus Tab/Shift+Tab/arrows/d-pad/stick,
  PPM 64x48 non-blank 1,162 non-bg pixels / **17 clusters** (floor 12), ring
  exactly 74 yellow px on focused control only, rich `<b>` 30 vs 17 white px
  and orange 32, UI scroll change (-10 vs 0) leaves `simroot full` hash equal
  (`FBF46B8C83BD63B`), `test_state_gate.sh` 90/90 + 9/9, `render_gate.sh
  --strict` ALL GREEN.
- **Wasm**: rebuilt `web/lila.wasm` + `runtime/wasm.wasm` **998,201 B**
  sha256 `38e08d53...`; updated existing narrow Wasm pins in
  `test_input_actions.sh` / `test_scene_format.sh` (byte size + sha, source
  grep instead of old-commit whole-file diff). Input replay on the new Wasm
  still matches 12/12 (`final=0x2558C851F7B87940`). Docs:
  `docs/UI_CONTROLS.md`.
- **Not run / open**: real browser pointer/touch/wheel routing and Wasm UI
  host wiring; no timing benchmark for this slice. Existing state and render
  goldens were not re-recorded.

## Run 2026-12-20 — Godot-parity Slice 2a: named input actions (`.lainput`)

- **Format**: strict TOML subset (`format = "lilainput"` optional,
  `version = 1` required, optional `name`), repeated `[[action]]` tables
  (`name`, `kind = "axis"|"button"`, optional axis `deadzone` in [0,1) with
  max 2 decimal digits) and `[[binding]]` tables (`action`, `device =
  "keyboard"|"gamepad"|"touch"`, target `key`+optional `mod`/`button`/`axis`/
  `area`, optional `value` in [-4,4]). Schema/docs: `docs/INPUT_ACTIONS.md`,
  demo `demo/sample.lilainput` (4 actions, 22 bindings) and
  `demo/input_actions.lila` (saves all action values + edge masks to SRAM).
- **Compiler**: new `compiler/src/input_format.rs` (parser, validator, 14
  named `E_INPUT_*` errors with `file:line`, canonical dump, LILA lowerer,
  sabotage modes, 4 unit tests). `include.rs` accepts `input_map
  "file.lainput"`; `lib.rs` hoists generated `__input_map_init/
  __input_map_update` (FnKind::Init/Update0) before game fns; `main.rs` adds
  `lilac input check|dump` and `lilac build --corrupt-input deadzone|merge`.
  Bake emits hidden `__InputRaw` pool (4 rows x 12 cells, magic `IN\x00\x50\x54`
  split as u16 pair), hidden `__in_val/down/prev/jp/jr` arrays, and plain LILA
  poll helpers. Runtime never parses map text; checked cart contains no
  `.lainput` text/key names. Gameplay builtins: `action_value(#a)` fixed,
  `action_pressed/just_pressed/just_released(#a)` bool.
- **Rules**: deadzone `abs(v) <= d -> 0` in exact Q24.8, applied once after
  merge; merge order keyboard file order, then gamepad controllers 0..3
  (bindings in file order), then touch file order; first binding with a
  nonzero contribution wins. Missing controllers are neutral zero. 4 raw
  controller rows, 23-word raw frame (`keys_lo, keys_hi, touch, pads 0..3`).
- **Shims**: native `runtime/runner` (`--keys` scripted keyboard events,
  `--device` 23-word raw stream; helper `runtime/src/input_actions.zig`) and
  web/mobile `web/input_actions.js` (key events, Gamepad API poll, touch
  pointer areas, `lila_pool_cell_write`). Replay: LIR2 v4 (104 B/frame =
  input + hash + 23 raw words) for map carts; v3 unchanged for no-map carts.
  Native `--replay` passes 12/12; unchanged `web/lila.wasm` under Node
  (`scripts/input_actions_replay.mjs`) matches the no-audio native ABI chain
  12/12 (final `0x2558C851F7B87940`). Web shim mapping + Wasm pool write tested
  in Node (`input_shim_test.mjs`, 20/20); real browser/hardware key, Gamepad
  API and mobile touch events were NOT run (no browser/device here).
- **Anti-vacuous**: `--corrupt-input deadzone` prints `CORRUPT input: action
  'move_x' deadzone 0.25 -> 0.0 (sabotage landed)` first and turns edge raw 64
  from 0 to 64; `--corrupt-input merge` prints its notice first and turns the
  two-controller merge from 256 to 128. Gate asserts clean and sabotaged
  values differ.
- **Feature-off**: tiny no-input cart still 108 B sha256 `d15544cb...`
  matching `main` head `73916d3`; `web/lila.wasm` + `runtime/wasm.wasm` still
  983,715 B sha256 `cd8f1030...`; existing state goldens unchanged.
- **Gate `scripts/test_input_actions.sh`**: **PASS 51 FAIL 0** — sample parse +
  canonical dump, all 14 named errors with `file:line`, bake check, deadzone
  boundaries 0/64/65/256/-64/-65, button edges/modifiers/native keyboard
  shim, touch bits, controllers none/one/two/four (incl. neutral c0), Node web
  shim test, LIR2 v4 record/replay native + Wasm, anti-vacuous deadzone/merge,
  tiny + Wasm feature-off pins.
- **Standing gates**: `cargo test --release` **410 lib + 195 bin pass, 0
  failed, 2 ignored** (+4 input_format tests); `test_state_gate.sh` 90/90
  hashes + 9/9 snapshots; `test_fp_rules.sh` PASS; `test_scene_format.sh`
  PASS 22 FAIL 0 (updated stale runtime-dir pin to wasm-bytes + no scene code
  in runtime/src, because Slice 2a legitimately grows native runner);
  `render_gate.sh --strict` ALL GREEN. `build/render_gate` restored; `game.wav`
  restored. No timing benchmark run for this slice.
- **Open for Sanad**: verify web keyboard/Gamepad API events and real mobile
  touch in a real browser/device; Slice 1 editor still must draw rotation and
  sy/sz (open work, not a decision).

The morning report for the 2026-12-18 22:08 CT to 2026-12-19 overnight run, with all five commits, end-of-run gates, open items, and pending Sanad's calls, is in [docs/RUN_2026-12-19_MORNING.md](docs/RUN_2026-12-19_MORNING.md).

## Run 2026-12-20 — Godot-parity Slice 1: `.lilascene` scene format

- **Format**: TOML (`version = 1`) chosen over JSON for line-oriented
  `file:line` diagnostics, `#` comments, and repeated `[[node]]` tables that
  preserve file/spawn order. Schema and example: `docs/SCENE_FORMAT.md`,
  `demo/sample.lilascene` (3 nodes: Root -> Child -> Torch, 2D/2D/3D, shape +
  mesh visual, material/color, collider/tag/script). Root required fields:
  `format` optional, `version = 1` required; node `name`, `type` ("2D"/"3D"),
  `parent` optional earlier node, required `position/rotation/scale` arrays of
  3; optional `shape` xor `mesh`, `material`, `color`, `collider`, `tag`,
  `script`.
- **Compiler**: new `compiler/src/scene_format.rs` (strict zero-dependency
  parser, tree model, validator, Q32.32 transforms, canonical save, dump,
  LILA lowering, `--corrupt-scene` sabotage, 5 unit tests); `include.rs`
  accepts the `scene_file "file.lilascene"` directive; `main.rs` adds
  `lilac scene check|dump|save`, `lilac build <file.lilascene>` and
  `lilac build --scene <file.lilascene>`. Existing `.lila` syntax and
  `.lilamanifest`/render-manifest formats are untouched. Runtime never parses
  scene text; bake emits only ordinary LILA (`SceneNode` entity, `scene_spawn`
  in file order with `parent: nN`, `scene_draw_node` via `drawq`).
- **Determinism parity**: `demo/scene_game.lila` (uses `scene_file`) and
  hand-built twin `demo/scene_hand.lila` both compile to the **same 882-byte
  `.libyte`**; 8-frame runner runs have identical LIR2 hash chains and final
  state hash **`0x5c9be5630b553b47`**, byte-identical 36,878-byte PPM (212
  distinct byte values, 35,556 nonzero); parent worlds Root `(8192,8192)`,
  Child `(11264,8192)`, Torch `(11264,5632)`. Standalone `build` and
  `build --scene` bake the same cart.
- **Named errors**: all **14/14** `E_SCENE_*` codes fire with `file:line` on
  broken copies (syntax, missing/bad version, unknown type, duplicate node,
  unknown parent, cycle, parent order, bad number, missing field, bad field,
  bad color, bad visual, bad gameplay).
- **Gate `scripts/test_scene_format.sh`**: **PASS 22 FAIL 0** — round-trip
  save is byte-identical (sample 828 B is canonical, tree dump matches),
  baked parity, 14 errors, anti-vacuous `--corrupt-scene` (CORRUPT line lands
  first; saved text/tree and `.libyte` comparisons fail), and no-scene
  baseline: tiny `.libyte` **108 B** sha256 `d15544cb...` unchanged from
  `990e444`; runtime wasm **983,715 B** sha256 `cd8f1030...` unchanged and
  `git diff 990e444 -- runtime web/lila.wasm` empty.
- **Gate sweep (2026-12-20, final tree)**: `cargo test --release` **406 lib +
  195 bin pass, 0 failed, 2 ignored** (5 new scene tests);
  `test_state_gate.sh` **90/90 hashes + 9/9 snapshots** (no re-record);
  `test_fp_rules.sh` **PASS**; `render_gate.sh --strict` **ALL GREEN** (124
  goldens, zero drift); `test_scene_format.sh` **PASS 22 FAIL 0**.
- **Recorded edge fix**: the first `cargo test --release` caught the exact
  lower Q32.32 bound `-2^31` being rejected; range check now accepts
  `-2^31` and rejects `>= 2^31`.

## Run 2026-12-20 — Slice 6: road-gate horizon occlusion, FMA cleanup, hygiene

- **Part 1 — horizon occlusion in front of the Mosaic kernel** (`runtime/src/turbo_boot.zig`, `runtime/src/runner.zig`): per-row conservative ray-distance lower bound `row_min_t`; `renderGroup` skips a row-group only when that bound is strictly farther than every lane's current nearest hit (`mt > max(bt[0..7])`), preserving the strict-`<`/earlier-row tie law. Disabled by `--corrupt-occlusion` (prints `CORRUPT occlusion: horizon depth occlusion disabled (every row_min_t = 0)`). Rejected **5,011,547 row-group calls over 300 frames** (16,705.2/frame: non-mesh 1,827,433, mesh triangle rows 3,184,114; 40,092,376 lane tests).
  - Timing (seed 7, 300 frames, `--bench-render`, ReleaseSafe default profile, 5 runs, min/median/max/spread): shadow off total **8.0070 -> 7.9592 ms** (7.8381..9.3921 spread 1.5540 -> 7.6868..8.8325 spread 1.1457; median delta -0.0478 ms, inside spread); kernel **2.6745 -> 2.4815 ms** (-0.1930 ms, spread 0.4440 -> 0.2419); shadow on total **9.3591 -> 7.7982 ms** (8.4395..10.3941 -> 7.4573..8.4312).
  - Pixels: **0 different in 6 of 6 frames** (0/150/299 x seeds 7 and 8) between the HEAD runner and the new runner; gate [8b] base vs disabled-occlusion frames byte-identical; no golden re-recorded.
  - Gate: new `[8b]` leg in `scripts/test_turbo_rush_full.sh` with anti-vacuous `--corrupt-occlusion`; Turbo standalone **PASS 44 FAIL 0** (was 40).
- **Part 2 — FMA render cleanup**: `localFastRsqrt1` now reuses lane 0 of the generated `gen.mqFastRsqrtFma(@splat(x))` instead of a second hand-written scalar copy; comments in `turbo_boot.zig` and `compiler/src/opt/render_modern.rs` record the historical name and that the two Newton steps are mul/add, not fused FMA. Emitted Zig/WGSL unchanged; `OP_FMA_F32` and auto-FMA untouched; every hash unmoved. Dropped: replacing mul/add with a real fused FMA (WGSL has no bit-stable fma and it would change output).
- **Part 3 — hygiene**: root `LICENSE` (MIT, Copyright (c) 2026 Sanad Issa), root `.gitattributes` (`lila_engine/compiler/vendor/** linguist-vendored`). No other file changed for this part.
- **Gate sweep** (final tree, 2026-12-20): `cargo test --release` **401 lib + 195 bin pass, 0 failed, 2 ignored**; `test_state_gate.sh` **90/90 hashes + 9/9 snapshots** (no re-record); `test_fp_rules.sh` **PASS** (9 `@mulAdd` sites, only `ffast.fma`); `render_gate.sh --strict` **ALL GREEN** (124 goldens, zero drift, naga-valid WGSL); `test_lila_ssa_abi.sh` **PASS 30 FAIL 0**; `test_shim_sim.sh` **PASS 19 FAIL 0**; `test_ts_completeness.sh` **76/76 + fuzz 500/500 PASS**; `test_shim_webgl.sh` **PASS 26 FAIL 0**; `test_shim_2d_audio.sh` **PASS 35 FAIL 0**; `test_ssa_ctx_opt.sh` **PASS 35 FAIL 0** (internal Turbo **PASS 44 FAIL 0**); `test_ts_realworld.sh` **PASS** (realworld 60/60, fuzz 500/500, turbo 1/1, sabotage 1/1, named-error 2/2, timing median 738.1 ms, spread 5.9%); `test_second_transpiled_game.sh` **PASS 46 FAIL 0**; `test_turbo_rush_full.sh` **PASS 44 FAIL 0** (seed 7 `0xDB342CDA8A7A521B`, seed 8 `0xFB0F6724AA8A5746`, rollback step60 `0xFE2CEDB0389895A5`, step61 `0x4CCEB308ED97C6AE`, RG10 0-diff over 8 samples, first `0xC94341DB`); `test_wasm_diff.sh` **ALL GREEN** (31 checks, 21 carts, 630 samples, movie); `test_omniopt_gfx.sh` **PASS 17 FAIL 0**. Rebuilt tracked default `runtime/runner`, `runtime/wasm.wasm`, `web/lila.wasm`; restored generated `build/render_gate` fixtures and default `runtime/src/engine_config.zig`.

## Run 2026-12-19 — OmniOpt v2.62 integration

- **Unpacked and verified first**: extracted `omniopt-v2.62-source.zip`
  (619,714 B, 101 files; already tracked at repo root) into the gitignored
  `tools/omniopt-scratch/`. Read `SOURCES-MANIFEST-v2.62.md` and
  `WORKLOG-v2.62.md` first. Scratch checks: `cargo build --release` OK
  (34.10 s), `cargo test --release` **191 passed, 0 failed, 0 ignored**,
  `soul selftest` **PASS**.
- **Placed tool**: `lila_engine/tools/omniopt/` contains the `soul` crate,
  `rust/crates/omniopt-vdp/` path dependency, all upstream manifests/WORKLOGs
  and exact `.ll` fixtures for the LILA pair (`kernels/renderTileVecCore.ll`,
  `kernels/shadeHit.ll`). Separate from `compiler/`, so engine totals remain
  401 + 195. `.gitignore` ignores the tool `target/` and scratch directory.
- **`soul gfx-synth` on our kernels** (all `--no-cache`, both targets):
  - LILA pair `renderTileVecCore`/`shadeHit` (`.ll`) on `wgsl` and
    `wasm-simd`: soul lifts both and runs its gate, but reports
    `gate: no collapse candidate — the incumbent stands` and
    `winner: none accepted`; emitted WGSL naga-valid (7 statements for
    `renderTileVecCore`, 9 for `shadeHit`, all
    `naga: parse+validate PASS`). No owned Tier-1 family applies yet.
  - Mosaic corpus `meshlet` on both targets (host context
    `runtime/src/display_epilogue.wgsl`): `stage1 PASS(128 tuples) ·
    stage2 PASS (deferred:no-node-form) · stage3 PASS (3 frames, 0 diff
    bytes) · stage4 PASS (86.0% cut) ⇒ ACCEPTED`, WGSL 6 statements
    naga PASS. `raster`: same stages, 86.7% cut ACCEPTED, WGSL 12
    statements naga PASS.
  - Real Mosaic WGSL direct input (`runtime/src/display_epilogue.wgsl`) is
    rejected: `.ll rejected (line 0): no define found in input`. Soul has no
    WGSL frontend; it only accepts `.ll` or built-in ids, with WGSL usable
    only as `--host` mining text.
- **Wiring decision**: no kernel is in the render path. Condition (a) fails:
  the LILA pair has no accepted rewrite, direct WGSL cannot be lifted, and
  accepted `meshlet`/`raster` are reconstructed corpus kernels, not our
  generated Mosaic WGSL. Shipped as analysis/tool integration only; the
  render path has no `omniopt`/`soul` references. `docs/OMNIOPT.md` records
  usage and blocked status.
- **Gate `scripts/test_omniopt_gfx.sh`**: **PASS 17 FAIL 0**. Includes soul
  build/tests/selftest, all 8 gfx-synth runs (4 LILA, 4 Mosaic), direct WGSL
  rejection, no-wiring grep, state gate 90/90 + 9/9, render gate ALL GREEN,
  and sabotage legs: corrupted `renderTileVecCore.ll` `add -> bogus` landed
  sha `ed737b272fb5d439 -> 02abe74243f6da99` and soul rejected with
  `.ll rejected (line 7): unsupported instruction`; tampered emit verdict
  `ACCEPTED -> REJECTED` landed sha `eeacda18e4e086ad -> 651faf6ee39b8a7d`
  and the acceptance checker rejected it.
- **Standing gates (2026-12-19/20)**: `cargo test --release` 401 lib +
  195 bin pass, 0 fail, 2 ignored; `test_state_gate.sh` 90/90 + 9/9;
  `test_fp_rules.sh` PASS; `render_gate.sh --strict` ALL GREEN;
  `test_lila_ssa_abi.sh` PASS 30 FAIL 0; `test_shim_sim.sh` PASS 19 FAIL 0;
  `test_ts_completeness.sh` 76/76 + fuzz 500/500 PASS; `test_shim_webgl.sh`
  PASS 26 FAIL 0; `test_shim_2d_audio.sh` PASS 35 FAIL 0;
  `test_wasm_diff.sh` ALL GREEN (31 checks, 21 carts, 630 samples, movie);
  `test_second_transpiled_game.sh` PASS 46 FAIL 0;
  `test_omniopt_gfx.sh` PASS 17 FAIL 0; `test_ssa_ctx_opt.sh` PASS 35
  FAIL 0 with `test_turbo_rush_full.sh` PASS 40 FAIL 0 inside (seed 7
  `0xDB342CDA8A7A521B`, seed 8 `0xFB0F6724AA8A5746`, rollback step60
  `0xFE2CEDB0389895A5`, step61 `0x4CCEB308ED97C6AE`, RG10 game FS 0-diff
  over 8 samples); `test_ts_realworld.sh` PASS (realworld 60/60, fuzz
  500/500, turbo 1/1 gate=ok hashes unchanged in 1429.8 s, sabotage 1/1,
  named-error 2/2, timing median 661.1 ms).

## Run 2026-12-19 — Slice 5: clean liblila_hal + second transpiled game

- **Part A — `liblila_hal`**: `runtime/src/lila_hal.zig` exports **15**
  calls (`init`, `version`, `submit_meshlets`, `submit_analytic`,
  `submit_hud_glyphs`, `submit_2d_quads`, `present_rgba`,
  `play_spatial_voice`, `pull_audio`, `read_input`, `step_tick`,
  `state_hash`, `snapshot_size`, `snapshot_save`, `snapshot_load`) with
  C/WASM wrappers (`runtime/src/lila_c.zig`, `runtime/src/wasm.zig`),
  declarations in `hosting/include/lila.h`, 15 `[[host_intrinsic]]`
  `group = "hal"` rows in `spec/render_spec.toml` (generated ABI files
  regenerated by `cargo build`, no hand edits), and normative
  `docs/LILA_HAL.md` (each call, arguments, record layouts, guarantees,
  minimal host loop). Integer-only 64x48 RGBA rasterizer (meshlets 28 B,
  analytic box/circle, HUD glyphs 20 B, quads 20 B), 256-command
  presentation queue, 16 spatial voices / 44.1 kHz PCM pull, LSA1
  snapshots and shared state hash. `liblila_dom` (`runtime/src/dom_2d.zig`)
  stays layered on shared `lila_hal` helpers (`glyphRows`, `inputDown`,
  `inputPressed`, blend/fixed-pixel conventions); DOM selectors and ABI are
  unchanged. Its source size pin in `test_ssa_ctx_opt.sh` moved
  49300 -> 49316 B (legitimate layering), while 2D state/audio/360-PPM
  hashes stayed byte-identical.
- **`liblila_sim` JS bridge**: new `runtime/src/astar_core.zig` holds the
  deterministic 8-way A* solver shared by `vm21.astar` and the JS bridge.
  `runtime/src/dom_js.zig` adds the global `liblila_sim` with
  `gridCircle(positions,cx,cz,r)`,
  `gridBox(positions,minx,minz,maxx,maxz)` and `astar(grid,w,h,sx,sy,tx,ty)`
  backed by `spatial_grid.Grid` and `astar_core.solve` (threadlocal aligned
  buffers). The global is resolved **lazily** in `globalExtra` and cached in
  the heap, so carts that never use it keep the exact startup heap layout
  and golden Turbo state hashes (`0xDB342CDA8A7A521B` / `0xFB0F6724AA8A5746`).
- **Part B — KESTREL RUN**: `demo/front/ts_kestrel_run.ts` (445 lines,
  sha256 `c86b897bea76a364`) is a top-down lane shooter using `Map`, `Set`,
  closures, pooled particles/bullets/enemies, Canvas2D gradient/rects/arcs/
  roundRect/text, WebAudio oscillator/gain graph, `liblila_dom_input`, and
  `liblila_sim.gridCircle`/`gridBox`/`astar`. General `scripts/js_front.mjs`
  DOM shim lowering emits raw `dom_canvas_*`/`dom_audio_*`/`dom_input_*`
  intrinsics and hidden arrays only when the shim is used; non-shim output
  (including Turbo) stays byte-identical. Transpile: 11 functions, 142 static
  strings, 263 ro words, LILA 89,836 B; `.libyte` 33,435 B / 25,452 instrs,
  sha256 `b6fa03f48a52217f`.
- **Part C — gate `scripts/test_second_transpiled_game.sh`**: **PASS 46
  FAIL 0**. Baseline 300f end hash `0x4E0E3B187CB7B778`, audio hash
  `4959E1A406694920`, `js: error=0 frames_presented=300`; 4-tier Merkle
  root `0xA6026F0D9EAC74A0` windows=906 (tree == full), WASM/C-AOT/LLVM-AOT
  equal to Zig VM, chain parity 10/10 sampled frames, 11 auxiliary fields
  equal; SSA verifier + anti-vacuous wrong-op sabotage rejected with
  `E_SSA_UNKNOWN_BUILTIN`. HAL rollback WASM and native C both
  `save0_step60=0x578C2D522C2D0AD9`, `step61=0xEA62CE59C6554087`, snapshot
  4,194,348 B, HAL version 1, presentation `pixel_hash=597867C950BC7935`
  (12288 B) and `audio_hash=D8EFDB7F59AB7F46` (735 samples, peak 32766)
  identical across C/WASM; snapshot byte-flip sabotage caught. Visual:
  300 frames, clusters min 24 / max 45 / avg 35.4, blank=0 white=0,
  animated_changes=299. WAV: 441,044 B, 220,500 samples, RMS 0.344085,
  peak 0.590698, FNV `4959E1A406694920`, Zig = WASM = C AOT = LLVM AOT.
  Source-mutation sabotage landed (`fireCool 9 -> 41`) and moved end hash
  `0x4E0E3B187CB7B778 -> 0x39B62CDB48B25DA6` / audio
  `4959E1A406694920 -> E2F714DFFC0F7B99`; visual and WAV sabotage legs
  landed and were rejected. Timing median of 5: runner 579.89 ms
  (529.68..657.24, spread 127.57), node 813.22 ms (784.97..869.06, spread
  84.09).
- **Root cause fixed**: the first runtime draft allocated `liblila_sim` in
  `wr_globals_init`; that shifted the JS heap layout and changed Turbo
  seed 7/8 hashes (`0xDD9222C50D9DCDD4` / `0xFE65900A073181AE`) and rollback
  (`0x622930B5EEF541FE` / `0xC7544AC27378BEA5`). Moving `liblila_sim` to
  lazy global resolution restored the golden seed 7 `0xDB342CDA8A7A521B`,
  seed 8 `0xFB0F6724AA8A5746`; Turbo `.libyte` remains 489,539 B and
  byte-identical.
- **Standing gates (final source)**: `cargo test --release` 401 lib + 195
  bin pass, 0 fail, 2 ignored; `test_state_gate.sh` 90/90 hashes + 9/9
  snapshots; `test_fp_rules.sh` PASS; `render_gate.sh --strict` ALL GREEN
  (124 goldens zero drift); `test_lila_ssa_abi.sh` PASS 30 FAIL 0 (Merkle
  `0x11C7C759866E5EED` windows=458, rollback 60
  `0x623204DADDCC27F3`, step61 `0x69BE6FD7337B7DF6`); `test_shim_sim.sh`
  PASS 19 FAIL 0 (Merkle `0xFB1060E22F2F0682`, end hash
  `0x49DD8909759AC503`, rollback `0x8889FA159887C0E4` /
  `0x71F49C068FCD8472`, timing 64.35 ms / 135.07 ms);
  `test_ts_completeness.sh` PASS (76/76, fuzz 500/500, long
  `D86E7741E7923FBB`, Merkle `BB9DBA3ADAD9842E`, rollback
  `31F28BAAD5E95471` / `0CAB47B430DBE8CD`, sabotage 5/5, timing 96.0 ms);
  `test_shim_webgl.sh` PASS 26 FAIL 0 (state `0x5DB326E74B8FB33B`,
  Merkle `0xB0F912B80E69A2B2`, RG10 `0xCA070120` 0-diff);
  `test_shim_2d_audio.sh` PASS 35 FAIL 0 (state `0xBE3F076B310B0511`, WAV
  529,244 B FNV `1278BE90ADBCB27B`, rollback `0xCC31AC41425E5158` /
  `0xF54BC9394A842D0C`, RG10 `0xD7857CE8` 0-diff); `test_wasm_diff.sh`
  ALL GREEN (31 checks, 21 carts, 630 samples, movie arm);
  `test_ssa_ctx_opt.sh` PASS 35 FAIL 0 (ReleaseFast bench after
  1492.64 ms vs before 1759.39 ms = 1.1787x / 17.87%, spread
  130.07/89.68 ms; 2D/audio 76.76 ms / 0.2132 ms per frame; TS subgate
  76/76 + 500 fuzz + timing 96.0 ms; internal Turbo subgate PASS 40 FAIL 0);
  `test_second_transpiled_game.sh` PASS 46 FAIL 0; `test_turbo_rush_full.sh`
  PASS 40 FAIL 0 (run as the standing Turbo subgate inside
  `test_ssa_ctx_opt.sh` and `test_ts_realworld.sh`; golden seed7
  `0xDB342CDA8A7A521B`, seed8 `0xFB0F6724AA8A5746`, rollback
  `0xFE2CEDB0389895A5` / `0x4CCEB308ED97C6AE`); `test_ts_realworld.sh`
  PASS: realworld 60/60 FAIL 0 in 12.7 s, fuzz 500/500 in 141.0 s, Turbo
  1386.6 s `gate=ok hashes=unchanged`, sabotage 1/1, named-error 2/2,
  timing median 684.3 ms (657.5..805.2, spread 147.7 ms / 21.6%).

## Run 2026-12-19 — Slice 4: real-world TS/JS transpiler coverage

- **Audit first, no duplicate paths**: proved and pinned what already worked
  (core string methods `slice/split/trim/indexOf/includes/toUpperCase/
  toLowerCase`, template literals, `Map`, `Set`, `JSON.parse`/`stringify`,
  array `map/filter/forEach/reduce/find/some/every/sort`, CSV/TSV parse/build
  patterns, `Math.hypot`/`Math.sign`, basic `Number`/`String`/`parseInt`/
  `parseFloat`, existing array/object destructuring and default params) and
  added only missing general lowering to LILA-SSA.
- **Strings and conversions** (`runtime/src/dom_js.zig`): `Number()` accepts
  `0x`/`0X` hex and decimal exponents, `parseFloat` accepts exponents,
  `parseInt` validates radix 2..36 and `0x` with radix 16, and
  `Number.prototype.toString(radix)` converts integer/fraction digits for
  radix 2..36 (legacy output unchanged).
- **Syntax lowering** (`scripts/js_front.mjs`): optional chaining `?.` and
  nullish coalescing `??` via `ChainExpression` lowering, array/object nested
  destructuring with defaults and rest (`RestElement` array slices, object
  rest via `objectCopy`), call/new spread arguments and array spread,
  `sort(comparator)` total-order validation, and `try`/`catch`/`finally` +
  `throw` lowered to runtime op48/op49 exception cells with targeted
  reachability guards (functions without reachable exceptions keep the exact
  old code). Unknown unsupported forms raise named `E_TS_*` errors in
  `compiler/src/front/ts_general.rs` and propagate through `front/mod.rs`
  (`REST_PARAM`, `DESTRUCTURING_PARAM`, `DEFAULT_PARAM`, `IMPLEMENTS`,
  `STATIC_MEMBER`, `ACCESSOR`, `DESTRUCTURING_DECL`, `NESTED_CLASS`, `THROW`,
  `TRY`, `SYNTAX`, `MATH`, ...).
- **Math and bits**: `>>> 0` and large integer literal lowering are exact;
  added lazy `Math.imul`, `Math.clz32`, `Math.fround`, `Math.trunc` (lazy
  lookup preserves existing startup heap layouts and state hashes).
- **Gate `scripts/test_ts_realworld.sh`**: **PASS** (GATE_RC=0): `realworld` 60/60 FAIL 0 in 13.3 s (Zig VM, WASM, C AOT, LLVM AOT bit-equal); `fuzz` 500/500 FAIL 0 in 107.4 s across all 4 runtimes; `turbo` PASS 1/1 (gate=ok, hashes=unchanged, `test_turbo_rush_full.sh` 1668.0 s; pinned seed7 `0xDB342CDA8A7A521B`, seed8 `0xFB0F6724AA8A5746`, rollback `0xFE2CEDB0389895A5` / `0x4CCEB308ED97C6AE`); `sabotage` PASS 1/1 (`'>>>':18` -> `'>>>':17` landed, wrong lowering built and failed the expectation check); `named-error` PASS 2/2 (`E_TS_TRY`, `E_TS_OBJECT_LITERAL`); `timing` median 573.8 ms, min 540.9 ms, max 611.5 ms, spread 70.6 ms (12.3%), 5 runs of 10 programs; setup bridge 37631 ms.
- **Standing gates (2026-12-19)**: `cargo test --release` 596 pass
  (401 lib + 195 bin), 0 fail, 2 ignored; `test_state_gate.sh` 90/90 hashes +
  9/9 snapshots; `test_fp_rules.sh` PASS; `render_gate.sh --strict` ALL
  GREEN (124 goldens zero drift); `test_lila_ssa_abi.sh` PASS 30 FAIL 0
  (Merkle `0x11C7C759866E5EED` windows=458; rollback 60
  `0x623204DADDCC27F3`, step61 `0x69BE6FD7337B7DF6`); `test_shim_sim.sh`
  PASS 19 FAIL 0 (Merkle `0xFB1060E22F2F0682`; end hash
  `0x49DD8909759AC503`; rollback `0x8889FA159887C0E4` /
  `0x71F49C068FCD8472`); `test_ts_completeness.sh` PASS (76/76, fuzz
  500/500, long 4/4 Merkle `BB9DBA3ADAD9842E`, rollback
  `31F28BAAD5E95471` / `0CAB47B430DBE8CD`, sabotage 5/5, timing 43.7 ms);
  `test_shim_webgl.sh` PASS 26 FAIL 0 (after preserving legacy `E_GLSL_*`
  fallback: 360f state `0x5DB326E74B8FB33B`, Merkle
  `0xB0F912B80E69A2B2`, RG10 0-diff `0xCA070120`, timing 249.81 ms /
  466.84 ms); `test_shim_2d_audio.sh` PASS 35 FAIL 0 (WAV 529244 B FNV
  `1278BE90ADBCB27B`, rollback `0xCC31AC41425E5158` /
  `0xF54BC9394A842D0C`, RG10 0-diff `0xD7857CE8`, timing 97.68 ms /
  178.90 ms); `test_wasm_diff.sh` ALL GREEN (31 checks, 21 carts, 630
  samples + movie); `test_turbo_rush_full.sh` PASS inside the new gate
  (1668.0 s, unchanged hashes); `test_ssa_ctx_opt.sh` PASS 35 FAIL 0
  (after building its legacy DFE-off WebGL probe without the general-TS
  force flag; ReleaseFast bench median 1382.36 ms vs 1716.80 ms = 1.2419x /
  24.19%, spread 247.70/119.39 ms; 2D/audio 62.71 ms / 0.1742 ms per frame;
  its TS subgate 76/76 + 500 fuzz; its Turbo subgate PASS 40 FAIL 0).
- **Compatibility note**: f32-exact integer literals in `(2^24, 2^31)` keep
  the legacy two-op lowering so Turbo Rush `.libyte` and state hashes remain
  byte-identical; `40_bitpack_header.js` uses `1 << 28` to cover bit 28.

---

## Run 2026-12-19 — Slice 3: united AST+LILA-SSA whole-program optimizer, Mosaic kernel specialization, TS/JS parity

- **Part 1 — dead function + shim method elimination**: new
  `compiler/src/opt/ssa_ctx.rs` runs over verified LILA-SSA after
  `lower_program` + verifier (legacy unlowerable `.lila` falls back with no
  optimization, preserving legacy goldens). Dead-function elimination +
  unused WebGL/Canvas2D/Audio/DOM shim method/op removal (inventories,
  forward-call remap fixed). Exact probe `.libyte` sizes (ON vs all flags
  off): WebGL **1280 -> 715 B**, Canvas2D **1112 -> 550 B**, Audio
  **1022 -> 595 B**; dead shim methods removed **48 / 61 / 58** and
  shim ops **43 / 44 / 36**; SSA dead fns **6 -> 2** on all three; native ops
  **125 -> 79 / 111 -> 63 / 107 -> 69**; all dead families absent.
  Flags `LILA_NO_SSA_DFE/FOLD/FMA/DCE`, `LILA_NO_MOSAIC_SPEC`.
- **Part 2 — cross-basic-block folding + strict f32 FMA contraction**:
  folded SSA constants flow across blocks in verified SSA, with AST mirror
  kept consistent (fixed `Stmt::While` condition fold from pre-loop values of
  body-assigned names; Turbo `.libyte` 489,539 B is byte-identical to all-off).
  Strict `OP_FMA_F32` only where IEEE f32 bit equality is proven (conservative
  rules). `lilac ssa --opt` reports **Turbo Rush: 225 fns, folds 910 (f32
  910), fma 0/0, dead insts DCE 935, post-verify 218,684 insts / 571 phis**;
  **TS conformance 77 files: folds 274, fma 7, skipped 0, errors 0**;
  `fma_probe` clean 720 B (folds 5, fused 2, skipped 1, FMA_F32 x1) hash
  `0x0D7F70132B4C8E22`; NO_FOLD 739 B/folds 0/FMA x2; NO_FMA 721 B/FMA x0;
  NO_DCE 752 B; all-off 743 B; corrupted folded constant moves hash to
  `0x47894B0C3E8A18ED`.
- **Part 3 — automatic Mosaic kernel specialization**: `lilac render
  --modern-only` emits only primitive kinds used by the cart; Turbo kernel
  Zig **108,853 -> 39,061 B**, WGSL **30,266 -> 19,445 B** (naga-valid,
  legacy SDF plane dropped); single-kind SDF 18,965 B / mesh 19,474 B /
  glyph 17,778 B; `regenerate_turbo_render.sh` + shipped
  `runtime/src/turbo_rush_render.zig` regenerated (39,061 B / 920 lines,
  `--check` PASS); automatic pruning also drops unused `MqMeshlet` from 8
  meshless `render_gate` fixtures (-28 lines each, `render_gate --strict`
  ALL GREEN). Anti-vacuous disabled copy grows back 39,061 -> 108,867 B
  (equal to full copy). 2D-quad-only `dom_2d.zig` **49,870 -> 49,300 B**
  (meshlet/out_arena refs gone); 360f 2D/audio cart: state
  `0x54F8A401CCA0CF5B`, audio `9893C9F6E415216C`, 360-PPM sha256
  `f852d2eb...49ab`, 0 hash / 0 pixel diffs vs old; ReleaseFast median-of-5
  360f **63.82 ms** (61.44..72.19, spread 10.75) = **0.1773 ms/frame**.
  Turbo full-vs-modern-only: seed7 `RGB fnv=0x4669CEDA2956F149` /
  `state=0x4A529B660BDE761B`; seed8 `fnv=0x1F1678EDA8D5FBB8` /
  `state=0x61A265642D7B4FBF` (0 pixel diff).
- **Transpiled TS speedup**: `demo/ssa_ctx/opt_bench.ts` .libyte 1200 B after
  vs 1275 B before (folds 12, fma 5, dce 19; NO_FOLD 1261, NO_FMA 1201,
  NO_DCE 1301). Gate ReleaseFast median-of-5: after **1431.18 ms**
  (1369.06..1897.82, spread 528.77) vs before **1970.18 ms**
  (1905.35..2172.46, spread 267.12) = **1.3766x / 37.66%** median speedup.
- **Gate `scripts/test_ssa_ctx_opt.sh`**: **PASS 35 FAIL 0** (full default run,
  rc 0, 1344 s); includes exact
  sizes, fold/FMA, speedup, anti-vacuous copies and sabotage, standing TS
  conformance, 4-runtime 300f seeds 7/8 + rollback. Turbo full subgate:
  seed7 last `0xDB342CDA8A7A521B`, seed8 `0xFB0F6724AA8A5746` (4 tiers
  identical, mismatches=0), Merkle `0x3BAA1B1A68CB2D13` /
  `0x362BA3141C236A83` windows=1930, rollback
  `0xFE2CEDB0389895A5` / `0x4CCEB308ED97C6AE`, frame150 pixels fails=0,
  frame150 `fails=0`, visual 11 frames, RG10 `0xC94341DB` 0-diff plus
  sabotage, Slice 1 subsystem probes 138 checks fails=0, timing runner median
  **1157.06 ms** (1148.33..1230.53, spread 82.20; 5 frames) and WASM node
  median **3503.93 ms** (3319.35..3656.25, spread 336.89), memory
  `mem_kb=8192.0 heap_kb=785.3`.
- **Standing gates (2026-12-19)**: `cargo test --release` 596 pass (401 lib
  + 195 bin), 0 fail, 2 ignored; `test_state_gate.sh` 90/90 + 9/9;
  `test_fp_rules.sh` PASS; `render_gate.sh --strict` ALL GREEN;
  `test_lila_ssa_abi.sh` PASS 30 FAIL 0; `test_shim_sim.sh` PASS 19 FAIL 0;
  `test_ts_completeness.sh` PASS (76/76, fuzz 250/250, long 1, sabotage
  5/5; 4-tier long_diff hash `D86E7741E7923FBB`, Merkle
  `BB9DBA3ADAD9842E`, rollback 60=`31F28BAAD5E95471` / 61=`0CAB47B430DBE8CD`,
  timing median 38.4 ms); `test_shim_webgl.sh` PASS 26 FAIL 0;
  `test_shim_2d_audio.sh` PASS 35 FAIL 0; `test_wasm_diff.sh` ALL GREEN
  (31 checks, 21 carts, 630 samples + movie); `test_turbo_rush_full.sh`
  **PASS 40 FAIL 0**. Rebuilt tracked `runtime/runner` (12,742,960 B)
  and `runtime/wasm.wasm` = `web/lila.wasm` (974,015 B, sha256
  `6857880a...e46e`). No new opcodes/ABI; generated WGSL naga-valid; optional
  `test_opt_render_modern.sh` WGSL parity tool could not run in this VM
  (missing `build/wgsl_tools/node_modules/webgpu` + no SwiftShader Vulkan).

## Run 2026-12-19 — Slice 2: epilogue `/255` fix, WebAudio shim PCM -> WAV, WASM `simd128`

- **A — display epilogue colour scaling**: fixed clamp/divide grouping in the
  hand-written runtime epilogue (`runtime/src/display_epilogue.zig` and
  `runtime/src/display_epilogue.wgsl`; `spec/render_spec.toml` only declares
  epilogue order/default, no generated file or opcode changed). Buggy
  `clamp01(gr*255+d) / 255` clamped code-space values to 1 then divided by
  255; correct `clamp01((gr*255+d) / 255)` (vector `clamp8((r*255+d)/255)`,
  WGSL same). Regression pin: before `flat_out=(16,16,16)
  default_out=(16,16,16)`, after `flat_out=(156,200,229)
  default_out=(148,200,229)`. WGSL residual-refined `div_rn`/`sqrt_rn`
  (WGSL `/` 2.5 ULP, `sqrt` 2 ULP) gives `WGSL bytes diff=0 n=900000 worst=0`
  and `WGSL RG10 diff=0 n=300000 first=0xC0000000 worst=0`; RG10 files
  byte-identical 1,200,000 B sha `542b776f...`. New
  `runtime/src/probe_epilogue_rg10.zig` exercises `epi.pixel8`. New saved
  reference `zig.bin` sha `93e1a474...` (in.bin unchanged `8cca8bc...`);
  `EPI order cut=14575 worst=35`. `test_mosaic_hdrp.sh` PASS (clean timing
  median of 5: multi 49.070 ms, single 69.146 ms, compact 13.319 ms;
  `/255` sabotage leg fails exit 1). No state golden changed: state gate still
  90/90 hashes + 9/9 snapshots.
- **B — WebAudio shim PCM -> engine audio/WAV**: `dom_2d.zig` module-local
  host sink (`host_sid`, `host_active`, `pcm_ready`, `pcm_pos`, untouched
  `c.mem`), `reset`/`resetHostAudio` wired into `engine.init` and
  `timetravel` restore; `audio.pull` prepends the DOM branch so the runner
  without `--no-audio` writes `game.wav` with exact i16 from the 735-sample
  44100 Hz integer mixer while legacy audio hash/state is unchanged
  (audio-enabled state hash `0xBE3F076B310B0511` == `--no-audio`).
  `test_shim_2d_audio.sh` PASS 35 FAIL 0: 360 frames / 264600 samples,
  WAV 529244 B, 44-byte RIFF mono 44100 Hz 16-bit, RMS 0.367040, peak
  0.687500 (peak_abs 22528), nonzero 264576, FNV
  `1278BE90ADBCB27B` == `audio_hash`; Zig/WASM/C/LLVM WAVs byte-identical.
  Sabotage (temp copy `pullPcm +1 LSB`) source sha
  `b1a81224a62fb886 -> c7f24e977d986565`, 60f WAV FNV
  `B2D5E691FC1D8C1F -> 21D7D2CF2CB6673F` and check fails.
- **C — WASM `simd128`**: `-mcpu=generic+simd128` added to
  `build_engine.sh`, `test_wasm_fresh.sh` and the other wasm build/probe
  scripts; rebuilt `runtime/wasm.wasm` and `web/lila.wasm` (974447 B, sha256
  `6c562424e3f60f792bc7e08cc80f8e3c1b960c13c6bfc9a42c8d9fb181124f2e`) and
  `runtime/runner` (12,753,752 B). `test_wasm_diff.sh` ALL GREEN (31 checks,
  21 carts, 630 samples 0 diffs; movie arm 7 carts / 84 samples + 2 MB image
  identical). `test_turbo_rush_full.sh` PASS 40 FAIL 0; hashes unchanged:
  seed7 last `0xDB342CDA8A7A521B`, seed8 last `0xFB0F6724AA8A5746`, Merkle
  `0x3BAA1B1A68CB2D13`/`0x362BA3141C236A83`, rollback
  `0xFE2CEDB0389895A5`/`0x4CCEB308ED97C6AE`, frame150 21/21 + visual 11
  frames, RG10 `0xC94341DB` 0-diff, Slice 1 subsystems 138 checks, timing
  runner 1157.78 ms (1149.02..1275.62, spread 126.60), WASM node 3507.26 ms
  (3247.46..4111.69, spread 864.23), mem_kb=8192.0 heap_kb=785.3.
- **Web frame time (60 frames, 512x384, median of 5 separate idle runs)**:
  all rows=863 fnv=A50D85A135CDE603 state=F6165DBF096B0082 identical before
  and after. Before: samples 17.8781, 16.5056, 13.4980, 13.5734, 14.4240;
  median **14.4240 ms/frame**, min 13.4980, max 17.8781, spread 4.3801.
  After: samples 15.7967, 14.1762, 13.9949, 13.5919, 12.5941; median
  **13.9949 ms/frame**, min 12.5941, max 15.7967, spread 3.2026 (median
  -0.4291 ms / -2.98% in this sample; spread -1.1775 ms).
- **Standing gates (2026-12-19)**: `cargo test --release` 594 passed / 0
  failed (399 lib + 195 bin, 2 ignored); `test_state_gate.sh` 90/90 + 9/9;
  `test_fp_rules.sh`, `render_gate.sh --strict`, `test_lila_ssa_abi.sh`
  PASS 30 FAIL 0, `test_shim_sim.sh` PASS 19 FAIL 0,
  `test_ts_completeness.sh` PASS (76/76 conformance, 250/250 fuzz, 5/5
  sabotage), `test_shim_webgl.sh` PASS 26 FAIL 0, `test_shim_2d_audio.sh`
  PASS 35 FAIL 0, `test_mosaic_hdrp.sh` PASS, `test_turbo_rush_full.sh`
  PASS 40 FAIL 0; `test_wasm_fresh.sh` rerun post-commit. No new opcodes or
  ABI; no generated WGSL/`spec` change; render gate naga remains green.

## Run 2026-12-18 — Sanad part 3, slice 5 (liblila_dom: Canvas2D + WebAudio + Input shims)

- **Shims + cart**: new `runtime/shims/liblila_dom_2d_audio.ts` typed surface
  exporting `liblila_dom_canvas`, `liblila_dom_audio`, `liblila_dom_input`;
  new gate cart `demo/front/ts_dom_2d_audio_shim.ts` (64x48: fillText "LILA"
  using the engine 95-glyph font, linear/radial gradient fillRect/arc/roundRect,
  save/restore + translate/rotate/scale square, strokeRect, stroke/alpha colors;
  WebAudio gain/oscillator/buffer-source/destination graph with delayed start
  and scheduled stop; keyboard left/right/fire + touch start/move/end input via
  beginFrame/requestAnimationFrame/nowMs).
- **Frontend/bridge**: reused existing `DOM_OP` 0xFE07 (no new opcode/ABI; no
  spec/ABI table change), extended selectors 26..64 in `host_parse.rs`
  (`convert_dom_aux_call`, compile-time string bytes into `__dom_prog`),
  `checker/expr.rs` `dom_call_sig`, `scope.rs`, `front/retype.rs`,
  `codegen.rs` `gen_dom_call` (return kinds void/int/f32, aux state id,
  `__dom_state`/`__dom_prog`/buffer-array extra encodings), `lila_ssa.rs`
  `dom_sig`/verifier/lowering (return kinds, hidden `__dom_aux`). New hidden
  `__dom_aux[11264]` Fixed array injected only when Slice 5 calls are used
  (size fits the default 128 KiB global-array plane together with
  `__dom_state[16384]`, `__dom_prog[4096]` and the cart's buffer array;
  Slice 4 carts keep byte-identical layout).
- **Runtime** `runtime/src/dom_2d.zig` + shared `runtime/src/font5x7.zig`
  (font table extracted from `engine.zig`; engine `glyph5x7` delegates, glyph
  bytes unchanged): Canvas2D state/matrix stack/gradients/quad table in aux
  (header magic 209/152/1.0; 256 quads x 32 cells; 8 gradients x 32 cells),
  shapes emitted as 2D quads -> `meshlet.Row10` rows in OutArena `.stream` ->
  affine inverse rasterizer with solid/linear/radial/disc/roundRect masks and
  alpha blend -> presented through `display_epilogue` components
  (`tonemap`/`gradeCtx`/`transfer`/`quantize`, still avoiding the preexisting
  `epilogue.pixel` `/255` bug recorded below for Slice 7 audit) into the
  64x48 `__dom_state` FB cells so runner `--ppm`/`--ppm-dir` works.
  Text is drawn as 2x2 ink-pixel quads from the 95-glyph 5x7 table (12 px
  advance). WebAudio graph (16 nodes x 40 cells, destination 0) + integer
  mixer (integer waveforms / `core.SIN_LUT` Q15, wrapping u32 phases, gain
  Q8, sample-exact start/stop, 735 samples per 60Hz tick at 44.1 kHz, topo
  propagation, FNV-1a 64 over every i16 sample, last frame PCM in aux
  `PCM[735]`, aux magic 311) mapped onto the audio v2 synthesis contract
  (`opt::audio::synth_reference` / `audio.zig` LUT+phase semantics). Input
  beginFrame polls `c.ADDR_INPUT` into aux (key masks/edges, touch phase
  1 start/2 move/3 end, previous state), fixed tick + nowMs.
  `dom_webgl.zig` dispatches selectors >=26 and exposes f32/int return kinds;
  `vm.zig` pushes DOM f32/int return bits; runner `--probe` prints `domaux:`
  (audio hash, canvas counters, input counters); `scripts/lila_aot_diff.c`
  supports env `LILA_DIFF_MOVIE` and `LILA_DIFF_DOM_AUDIO`; new
  `scripts/wasm_dom_aux.mjs` prints the same aux fields from WASM.
- **New gate `scripts/test_shim_2d_audio.sh`**: PASS 28 FAIL 0. Cart 1329 B
  sha256 9ccbd212fb431d09. SSA verified (version 1, 2 fns, 26 blocks, 339
  insts); mutated `dom_canvas_fill_rect` -> `dom_canvas_disable` rejected
  `E_SSA_UNKNOWN_BUILTIN`. Sabotage legs landed and broke their gate checks:
  text `"LILA"->"XILA"` glyph check `bad_cells=56`; audio buffer sample
  `0.25->0.75` moved 60f audio hash `B2D5E691FC1D8C1F -> B34D42C991BFFC1F`;
  input movie frame 200 touch x `32->20` moved end hash
  `0xBE3F076B310B0511 -> 0x4139842349ACB30A`. 360f end hash
  `0xBE3F076B310B0511` across Zig VM, WASM, C AOT, LLVM AOT; chain 12/12
  (every 30); 4 KiB Merkle `7EFB079B9BB5832C` tree==full windows 458; audio
  hash `1278BE90ADBCB27B` equal across all 4 tiers with 11/11 input/canvas
  fields equal (audio_samples 264600, peak 0.6875); WASM input-teeth end hash
  `0x055A52A2496D7616`. Rollback WASM + native C ABI save0->60->load->60
  `0xCC31AC41425E5158`, step61 `0xF54BC9394A842D0C` differs, snapshot byte
  sabotage detected on both. Visual 360/360 PPM 64x48 blank=0 white=0
  clusters 21..22 (avg 21.2) pixel 26..229 distinct_frames=216 glyph_bad=0.
  RG10 canvas-gradient WGSL vs Zig `@Vector(8,f32)` 0-diff first `0xD7857CE8`;
  WGSL literal 0.125->0.25 breaks parity. Timing 5 runs: runner median
  97.90 ms (90.70..125.00, spread 34.31), node median 225.98 ms
  (209.19..251.57, spread 42.38).
- **Standing gates green**: cargo test --release 594 passed / 0 failed (399
  lib + 195 bin, 2 ignored); state gate 90/90 + 9/9 snapshots golden; fp rules
  PASS; render_gate --strict ALL GREEN; test_lila_ssa_abi PASS 30 FAIL 0;
  test_front_ts PASS; test_shim_sim PASS 19 FAIL 0; test_ts_completeness PASS
  76/76 + 250/250 + long 360f + sabotage 5/5 + timing median 40.1 ms;
  test_shim_webgl PASS 26 FAIL 0. `game.wav` restored; temp files removed.
- **Preexisting bug recorded for Slice 7 audit**: `display_epilogue.pixelCtx`
  `/255` scaling bug recorded in WORKLOG.md; intentionally not fixed in Slice 5.

## Run 2026-12-18 — Sanad part 3, slice 4 (liblila_dom: WebGL -> Mosaic shim + GLSL subset)

- **GLSL subset compiler** `compiler/src/opt/glsl.rs`: vertex/fragment subset
  (attribute, varying, uniform mat4/vec3/vec4/float, vec3/vec4 constructors,
  swizzles, arithmetic, dot/normalize/max/min/clamp/mix/abs/sqrt/sin/cos,
  simple local declarations) compiled through the shared node registry into
  a f32 Mosaic node packet and naga-validated WGSL; unsupported control flow
  or functions fail with named `E_GLSL_UNSUPPORTED`, type errors with
  `E_GLSL_TYPE`. CLI: `lilac glsl <file> [--stage vertex|fragment] [--wgsl OUT]
  [--nodes OUT]`; 2 new unit tests.
- **Bridge opcode** `DOM_OP` (`0xFE07`, u8,u8,u8, selector/state-array/extra)
  added in `spec/render_spec.toml`; generated files regenerated by `cargo
  build` (never hand-edited). Front `host_parse.rs` converts the TS shim calls
  and compiles shader source at parse time; hidden `__dom_state[16384]` and
  `__dom_prog[4096]` arrays injected as Fixed. Checker `dom_call_sig`, scope,
  retype, codegen `gen_dom_call` (array typecode bits), LILA-SSA `dom_sig`
  verifier/refs len 2 lowering, plus `Expr::Atom` I32 lowering for `Lila.key`.
- **Runtime** `runtime/src/dom_webgl.zig`: full WebGL methods (buffers,
  shaders, programs, attribs, uniforms, matrix/vec3/vec4/float/int setters,
  viewport/clearColor/clear, DEPTH_TEST/CULL_FACE enable/disable, drawElements,
  drawArrays, present), 64x48 FB + depth + HDR state, 10-byte `meshlet.Row10`
  geometry in OutArena `.stream`, Unit Rotor vertex transform (`ff.sin32/cos32`),
  SAT 32x32 soft shadows, node evaluator with stamp memo, bloom + ACES grade
  epilogue using `display_epilogue` components (avoids preexisting
  `epilogue.pixel` `/255` bug). Runner `--ppm` / `--ppm-dir` writes DOM
  64x48 P6 frames (`dom_fNNNN.ppm`).
- **Shim + cart**: `runtime/shims/liblila_dom_webgl.ts` typed surface;
  `demo/front/ts_dom_webgl_shim.ts` 64x48 animated cube scene (interleaved
  Fixed vertex buffer, u16 indices, GLSL vertex+fragment, uMVP/uColor/uTime,
  depth+cull, drawElements, present, `Lila.key("left")` input).
- **RG10 parity**: `scripts/wgsl_frag_rg10.mjs` strict-fround WGSL fragment
  evaluator; `runtime/src/dom_rg10_probe.zig` reads the `--nodes` packet and
  evaluates 8 lanes in `@Vector(8, f32)`; both compute 8 RG10 words
  (`r10|g10<<10|b10<<20|a2<<30`) byte-identical (`first=0xCA070120`).
- **Gate** `scripts/test_shim_webgl.sh`: PASS 26 FAIL 0 — SSA bin+json verify
  + mutated `dom_draw_elements` -> `E_SSA_UNKNOWN_BUILTIN`; build 5787 B cart;
  corrupted shader source -> `E_GLSL_UNSUPPORTED`; changed vertex byte moves
  60f hash `0x4EA44BFFA084D7B2 -> 0x86237E4540D2C287`; 3-tier 360f Zig VM =
  WASM = C AOT = LLVM AOT end `0xF1855753891FFF79`, chain 12/12, 4 KiB Merkle
  tree==full `1CB0E584CE4D41C5` over 458 windows; input teeth `0xD08EDF8972049BE4`;
  WASM+native rollback `0x4EA44BFFA084D7B2` / step61 `0xCE34A3E0EF9C498E` with
  snapshot sabotage legs; visual 360/360 PPMs 64x48, blank=0 white=0,
  clusters min 16 / max 22 / avg 20.0, 360 distinct frames; WGSL RG10 0-diff
  and literal sabotage breaks parity; timing runner median 222.75 ms
  (216.34..231.19), node median 383.48 ms (354.28..461.89), 5 runs each.
- **Standing gates**: cargo test --release 594 passed / 0 failed (399 lib +
  195 bin, 2 ignored); state gate 90/90 + 9/9 snapshots match golden; fp rules
  PASS; render_gate --strict ALL GREEN; test_lila_ssa_abi PASS 30 FAIL 0;
  test_front_ts PASS; test_shim_sim PASS 19 FAIL 0; test_ts_completeness PASS
  (76/76, 250/250, long 360f, sabotage 5/5). `game.wav` restored; temp files
  removed. Slice 5 not started.
- **Note for Sanad**: `display_epilogue.pixel` has a preexisting `/255`
  scaling bug; Slice 4 present path uses the components directly. No
  `turbo-rush.ts` exists yet (Slice 6).

## Run 2026-12-18 — Sanad part 3, slice 1 (LILA-SSA + verifier + SimArena handles)

- **`compiler/src/lila_ssa.rs`**: canonical LILA-SSA IR. Typed SSA registers
  (`void`, `f32`, `q32_32`, `i32`, `u32`, `u64`, `bool`, generational
  `handle`), `f32_bin` + `f32_fma` (OP_FMA_F32) and `canon_f32` store
  discipline, versioned binary (`LSSA` v1) and canonical JSON
  (`"format":"LILA-SSA"`) interchange with lossless round-trip, mechanical
  `.lila`/`.ts` lowering from `ast::Program` (`lower_program`), and
  `lila_ssa::verify()` static verifier with named `E_SSA_*` diagnostics
  (version, format, block/unreachable, dup reg, undef, dominance, type,
  uninit/Phi completeness, canon_f32, handle type/bounds, bounds, arena,
  stack, phi order, unknown builtin). `lilac ssa <input> [--format bin|json]
  [--out FILE]` and `lilac ssa --verify <file>`.
- **Proof pair** `demo/ssa/cart.ts` + `demo/ssa/cart.lila`: both lower to the
  same SSA binary `9e2cb545...` / JSON `1ebb5069...` / `.libyte`
  `bc2a8027...` / AOT `lila_aot.c` `3bfbbb2c...` / `lila_aot.ll`
  `8c147553...`.
- **`runtime/src/sim_arena.zig`**: bounded generational `u32` handle table
  (`(gen<<16)|idx`, 4096 slots, 64 KiB max alloc, lowest-free-slot
  deterministic first-fit, zeroing free + gen bump, fixed-size snapshot
  incl. 1 MiB handle payload region, O(1) restore). `test_sim_dynamic.zig`
  adds 10,000 alloc/free cycles (live=0, gen advances to 10000), stale /
  bounds / table-full rejections, save->step 60->load->step 60 parity
  (digest `d83102cbd1774633`, 61 steps differs).
- **Gate** `scripts/test_lila_ssa_abi.sh`: PASS 30 FAIL 0. 14/14 `lila_ssa`
  unit tests; 16/16 `E_SSA_*` negative modules rejected; 27/27
  `zig test src/test_sim_dynamic.zig`; 3-tier parity over 360 frames
  (Zig VM = WASM end hash `8C1EF94A7989FD14`, 36/36 samples; 4 KiB Merkle
  root tree==full `11C7C759866E5EED`, 458 windows; C+LLVM AOT `C:OK
  LLVM:OK`); WASM cart rollback 60-step parity `623204DADDCC27F3`
  (61-step `69BE6FD7337B7DF6`); sabotage legs all landed and failed as
  required.
- **Standing gates**: cargo test --release 592 passed / 0 failed (397 lib
  incl. 14 new + 195 bin, 2 ignored); state gate 90/90 hashes + 9/9
  snapshot hashes match golden (no re-record); fp rules PASS; render_gate
  --strict ALL GREEN.
- **Note for Sanad**: the repo still has no `turbo-rush.ts` (only
  `demo/turbo_rush_scene.lila`, `web/turbo_rush.html`, `demo/front/*.ts`);
  matters for Slice 6.

## Run 2026-12-17 — Sanad part 2, wrap-up (final report)

- Final run report: `docs/PERF_RUN_2026-12-17.md`.
- Final code head `da1d739` (slice 31). Final wasm 12.994 ms process p10
  (p10-p90 12.720-14.146), down from 113.644 ms (cut 100.650 ms, 8.75x).
  Final native measured on slice 31 runner: single 21.4659 ms
  (p10-p90 20.9810-23.9838), multi 7.0189 ms (p10-p90 6.6908-7.3754).
- Final gate set on `da1d739`: cargo 383 + 195 pass (2 ignored), state
  90/90 + 9/9, fp rules PASS, out_arena PASS, render_gate --strict ALL
  GREEN, S3 mosaic PASS, regenerate check PASS, wasm_diff ALL GREEN
  (31 checks, 21 carts, 630 samples + movie), wasm_fresh ALL GREEN
  (7 checks). FNV `0AF8F6D5832CCADD`, rows 863.

## Run 2026-12-17 — Sanad part 2, slice 31 (box top-side fast trace)

- **Kept: one-division top/side fast path for remaining wasm box-fast rows.**
  In per-frame box row setup, wasm box-fast rows that are not topfast now
  check for an eye outside the vertical Z face (above or below, clearance
  > 0.6) with one of X/Y inside its slab and the other outside. It stores
  transformed face parameters for the vertical face and the outside side
  face plus the inside axis. The wasm lane loop calls
  `localBoxTraceTopSide`: it computes the vertical face entry with one
  division using the same strict ops and FAR/limit checks; if the point is
  inside the other two slabs by 0.001 it returns that entry. If it is
  before the side face, it computes the side entry with a second division
  and checks the vertical and inside slabs; outside by 0.001 returns 0;
  the boundary band falls back to `localBoxTraceScalar`. Covers the 4
  remaining box-fast rows (player car row 851, row 318, two side rails):
  124,065 calls over 15 wasm frames (8,271 a frame), all non-top box-fast
  calls. FNV `0AF8F6D5832CCADD`, rows 863.
- **Wasm result (final built wasm, 512x384 frame 59, same cart).**
  Separate-process p10, 41 pairs: old 13.096 ms (p10-p90 12.890-14.097)
  -> new 12.994 ms (12.720-14.146), move -0.102 ms, pair-delta -0.080,
  **29/41 faster** (d quartiles -3.595, -0.246, -0.080, +0.075,
  +3.107 ms). Wasm sha256
  `3c3027f0a1f3a68c323d82052810ad226190320a60b5fad243f1ba0342620cb8`.
- **Trials and rejected work.** Deferring the side-direction check to the
  side branch (`topside2a`) measured pair-delta +0.191 against topside1
  (7/21 faster), rejected. No shade-path cut was kept in this slice.
- **Native paired recheck (slice 30 runner -> slice 31 runner, 13 pairs,
  60 frames, start load 0.44 rising to 1.20).** Native lane path is
  unchanged (top-side code is comptime wasm only). Single total 21.4324
  (p10-p90 19.6809-23.2141) -> 21.4659 (20.9810-23.9838), move +0.0335,
  pair-delta +1.1447, 3/13 (shadow +0.0200 5/13, kernel +0.2319 2/13,
  shade +0.5037 4/13), noisy inside the spread. Multi total 6.8206
  (6.4519-7.6485) -> 7.0189 (6.6908-7.3754), move +0.1983, pair-delta
  +0.2110, 5/13 (shadow +0.0100 6/13, kernel +0.0891 4/13, shade +0.0504
  5/13), noisy inside the spread; neutral.
- **Proof and gates.** cargo 383 + 195 pass (2 ignored), state 90/90 +
  9/9, fp rules PASS, out_arena PASS, render_gate --strict ALL GREEN,
  S3 mosaic PASS, regenerate check PASS, wasm_diff ALL GREEN (31
  checks, 21 carts, 630 samples + movie), wasm_fresh after commit. PPM
  frames 0, 30, 59 byte-identical to slice 30; corrupt frame-59 byte
  diffs unchanged: shading 67039, blob 42374, shadow 186030, ident
  153443, bucket 7257, bloom 0. Mesh arm source, pins and gate text
  untouched.
- **Next.** Wasm median is about 12.99 ms per frame in separate
  processes (p10 about 12.72 ms), down from 13.10 ms. All 7 box-fast rows
  in Turbo Rush now use a one-division primary-face trace. Next test
  remaining box/shade cuts or the bucket build, and recheck native when
  load is quiet.

## Run 2026-12-17 — Sanad part 2, slice 30 (box top-face fast trace)

- **Kept: vertical top-face fast path for wall-aligned box rows (wasm).**
  In the per-frame box row setup, each box-fast row looks for an axis
  where the eye is above the box top face with more than 0.6 world units
  of clearance (above the 0.5 near plane) and inside both other slabs.
  For such a row it stores that axis and the eye's normalized local
  coordinates (`ox/oy/oz`). The wasm box lane loop then calls
  `localBoxTraceTopFast`: it computes the top entry with the same strict
  multiply and reciprocal operations as the vertical slab block, applies
  the same FAR and limit checks, and checks the hit point was inside the
  other two slabs at the top entry. Inside by 0.001 returns that entry;
  outside by 0.001 returns 0; the thin boundary band falls back to the
  full `localBoxTraceScalar`. The top-entry value and the two slab
  checks are exact, and the fallback keeps boundary rounding identical.
  FNV `0AF8F6D5832CCADD`, rows 863.
- **Wasm result (final built wasm, 512x384 frame 59, same cart).**
  Separate-process p10, 41 pairs: old 13.299 ms (p10-p90 13.006-14.828)
  -> new 13.047 ms (12.755-15.791), move -0.252 ms, pair-delta -0.257,
  **29/41 faster** (d quartiles -3.971, -0.579, -0.257, +0.015,
  +3.012 ms). Wasm sha256
  `0eea0eb559ae6bcc5e5b7536c506d82ffa58a99c390c00cdf26b5faa359dd859`.
  Instrumented count over 15 wasm frames: 3 eligible rows a frame,
  358,050 fast calls, 2,864,400 fast lanes, 7,770 boundary fallbacks
  (0.27% of fast lanes); eligible rows cover about 74% of box-fast row
  calls (23,870 of 32,141 a frame).
- **Trials and rejected work.** First top-face attempt assumed world Y is
  up, while Turbo Rush uses world Z up; it matched 0 rows. The corrected
  any-axis version (top2) gave pair-delta -0.094 (14/21); absolute-value
  membership checks and moving the axis branch outside the lane loop
  (top3) reached -0.187 (29/41), then the native-comptime guard version
  measured -0.257. Rejected neutral or worse: hull padding 4->2 px
  +0.015 (10/21) and 4->1 px +0.017 (10/21); caching hull spans from the
  count pass in `bucket_rows` scratch -0.037 (13/21, move +0.157);
  far-plane hull clipping +0.082 (7/21; few horizon rows and more hull
  points); removing the dead wasm cone rsqrt block +0.003 (10/21).
  Lane boundary count (hull span) kept 3,782,160 of 3,856,920 lanes
  (98.06%), so a per-lane hull mask was not built.
- **Native paired recheck (slice 29 runner -> slice 30 runner, 13 pairs,
  60 frames, start load 0.44 rising to 1.24).** Native lane path is
  unchanged (top-face code is comptime wasm only). Single total 23.8124
  (p10-p90 21.8652-25.7816) -> 22.6748 (21.4640-24.8720), move -1.1376,
  pair-delta -0.7557, 9/13 (shade -0.3663 8/13, kernel -0.0688 9/13,
  shadow -0.0102 9/13), noisy inside the spread. Multi total 7.4485
  (7.2155-7.9135) -> 7.5649 (6.6696-8.6294), move +0.1164, pair-delta
  -0.0081, 7/13 (shade +0.0441 6/13, kernel -0.0415 8/13), neutral.
- **Proof and gates.** cargo 383 + 195 pass (2 ignored), state 90/90 +
  9/9, fp rules PASS, out_arena PASS, render_gate --strict ALL GREEN,
  S3 mosaic PASS, regenerate check PASS, wasm_diff ALL GREEN (31
  checks, 21 carts, 630 samples + movie), wasm_fresh after commit. PPM
  frames 0, 30, 59 byte-identical to slice 29; corrupt frame-59 byte
  diffs unchanged: shading 67039, blob 42374, shadow 186030, ident
  153443, bucket 7257, bloom 0. Mesh arm source, pins and gate text
  untouched.
- **Next.** Wasm median is about 13.05 ms per frame in separate
  processes (p10 about 12.76 ms), down from 13.30 ms. The three large
  road slabs now use the top-face trace; thin side rails and other box
  rows remain. Next test structural cuts for the remaining box rows or
  the bucket build, and recheck native when load is quiet.

## Run 2026-12-17 — Sanad part 2, slice 29 (projected box hull in row buckets)

- **Kept: projected box hull row buckets (wasm).**
  `buildRowScreen` already projects every clipped box corner and edge
  crossing to get the exact u/v screen box. For box-fast rows on wasm it
  now also collects those projected points, maps them to pixel
  coordinates, builds the 2D convex hull (monotone chain, at most 16
  vertices, pool of 128 hulls per frame with a row -> pool index) and
  stores the hull vertices. `buildGroupBuckets` then walks each live box
  row's pixel rows and uses the hull's horizontal span on that row (y
  slab padded 4 px) to narrow the x group range before adding the row to
  the bucket lists. Groups the projected box cannot reach no longer get
  that row in their bucket, so `renderGroup` never tests it there. The
  hull contains every projected box point and the 4 px padding is far
  above f32 rounding, so every group whose pixels can hit the box stays
  in the bucket. FNV `0AF8F6D5832CCADD`, rows 863.
- **Wasm result (final built wasm, 512x384 frame 59, same cart).**
  Separate-process p10, 41 pairs: old 14.348 ms (p10-p90 14.143-14.677)
  -> new 13.781 ms (13.632-14.531), move -0.567 ms, pair-delta -0.572,
  **37/41 faster** (d quartiles -1.389, -0.726, -0.572, -0.424,
  +3.027 ms). Wasm sha256
  `6fa61eef2919acf4dea32cda5d21428304c6830596a929c24e61e4a81de8ddbe`.
- **Rejected and en route.** `lr1` per-row integer lane-range trim in
  the wasm box-fast lane loop: FNV same, but process 21 pairs old 14.408
  -> new 14.587, move +0.179, pair-delta +0.243, 3/21 faster. Native
  instrumented count showed why: lane trim kept 23,384,903 of
  23,565,016 lanes (about 0.76% saved); box-fast calls are dominated by
  full-width slabs. A per-group convex hull halfplane test (`hull1`)
  skipped 41.6% of box-fast (row, group) calls over 15 wasm frames
  (343,215 of 825,330), but 4.76 edge checks per call cost more than the
  skipped traces: process 21 pairs old 14.300 -> new 14.439, move +0.139,
  pair-delta +0.065, 8/21 faster. Moving the hull to per-row bucket
  spans removed the per-group test and gave the kept win.
- **Native paired recheck (slice 28 runner -> slice 29 runner, 13 pairs,
  60 frames, start load 0.35 rising to 1.38).** Single total 21.2194 ms
  (p10-p90 19.0905-25.2297) -> 21.5328 (18.5563-24.5195), move +0.3134,
  pair-delta -0.3966, 8/13 (shade -0.1441 8/13, kernel -0.1473 9/13,
  shadow -0.0102 9/13), neutral inside the spread. Multi total 7.5240
  (6.4350-8.0173) -> 7.4118 (6.4256-8.2944), move -0.1122, pair-delta
  -0.0882, 7/13 (shade +0.0733 6/13, kernel +0.0394 6/13), neutral.
- **Proof and gates.** cargo 383 + 195 pass (2 ignored), state 90/90 +
  9/9, fp rules PASS, out_arena PASS, render_gate --strict ALL GREEN,
  S3 mosaic PASS, regenerate check PASS, wasm_diff ALL GREEN (31
  checks, 21 carts, 630 samples + movie), wasm_fresh after commit. PPM
  frames 0, 30, 59 byte-identical to slice 28; corrupt frame-59 byte
  diffs unchanged: shading 67039, blob 42374, shadow 186030, ident
  153443, bucket 7257, bloom 0. Mesh arm source, pins and gate text
  untouched.
- **Next.** Wasm median is about 13.8 ms per frame in separate processes
  (p10 about 13.6 ms), down from 14.35 ms. Box lane trace is still the
  largest block; bucket lists now carry only groups the projected box
  can reach. Next test further structural cuts in box lane tracing or
  the remaining row/group work, and recheck native when load is quiet.

## Run 2026-12-17 — Sanad part 2, slice 28 (soft-shadow early-out, group counters, blob node advance)

- **Kept: three exact cuts in soft shadow, group counters and the blob
  walk.**
  (1) In `shadowVisS3`, when the whole 8-tap footprint lies beyond one
  side of the soft-shadow map (`upx < 0` or `umx >= 256` or `upy < 0`
  or `umy >= 256`), every tap would clamp-out and count as lit, so the
  query returns exactly 1.0 before the depth dot, diagonal offsets, tap
  conversions and loads. Far pixels outside the fitted shadow map do no
  tap work.
  (2) `renderGroup` accumulates hit count, texture samples, texture tile
  mask and the two S3 sabotage landing flags in group locals, then adds
  them to `ctx` once per 8-pixel group instead of a read-modify-write on
  every hit. The totals and flags are unchanged.
  (3) The ground blob fast walk advances `node0` once, before the tests,
  and drops the `next` temporary plus the duplicate `node0 = next` on
  each reject. Body order, products and output bits are unchanged.
  FNV `0AF8F6D5832CCADD`, rows 863.
- **Wasm result (final built wasm, 512x384 frame 59, same cart).**
  Separate-process p10, 41 pairs: old 14.455 ms (p10-p90 14.326-14.881)
  -> new 14.216 ms (14.059-14.455), move -0.239 ms, pair-delta -0.246,
  **36/41 faster** (d quartiles -1.620, -0.492, -0.246, -0.106,
  +5.817 ms). Intermediate 21-pair checks against slice 27: soft-shadow
  early-out -0.209 (18/21); adding group counters against that -0.155
  (15/21); blob node advance against that -0.156 (15/21). Wasm sha256
  `7ee9cbc5f383ef8adb277230f1cbece84df62fe7dba66fafcc46825691ccf19f`.
- **Native paired recheck (slice 27 runner -> slice 28 runner, 13 pairs,
  60 frames, load 0.36-0.41 at start, rising to 1.18 after).** Single
  total 21.1800 ms (p10-p90 19.1580-22.8647) -> 20.4199 (19.6040-23.5269),
  move -0.7601, pair-delta +0.0920, 6/13 (shade -0.1230, 10/13; kernel
  +0.0856, 5/13; shadow -0.0090, 8/13), neutral inside the overlap.
  Multi total 7.0934 (6.4522-7.7459) -> 6.9044 (6.3548-7.3778), move
  -0.1890, pair-delta -0.2411, 9/13 (shade -0.2292, 11/13; kernel
  +0.0159, 5/13; shadow +0.0060, 6/13). An earlier loaded run (0.75-1.10)
  was +0.3609 single and +0.1623 multi, 6/13 each.
- **Rejected box-lane and soft-shadow trials.** Branchless slab sign
  select: process 21 +0.450 (0/21); branchless plus dropping near/far
  early checks +0.331 (4/21); axis orders yzx +0.456 (4/21), yxz +0.728
  (3/21), zyx vs soft-shadow cut -0.064 (12/21, neutral); first-axis
  entry-before-exit split +0.177 (7/21); deferred box normal stores
  -0.003 (11/21); take-winner hoist neutral (+0.167 vs ss1, -0.035 vs
  combined); kernel post-shadow u/v early check neutral (-0.058, 11/21);
  soft-shadow boundary 5-axis index reuse +0.043 (7/21) and lazy load
  +0.186 (6/21); u-axis early check before v dot neutral (+0.036);
  minimum-depth front early return neutral (-0.011); hoisting hit
  distance/normal and `bv` neutral (+0.046 vs combined); group flag
  hoists neutral (-0.045); `sunDir` literal returns neutral (-0.083).
  Blob trials: cached `blob_fast` global +0.109 (8/21); abs hoist in the
  small combo neutral.
- **Proof and gates.** cargo 383 + 195 pass (2 ignored), state 90/90 +
  9/9, fp rules PASS, out_arena PASS, render_gate --strict ALL GREEN,
  S3 mosaic PASS, regenerate check PASS, wasm_diff ALL GREEN (31
  checks, 21 carts, 630 samples + movie), wasm_fresh after commit. PPM
  frames 0, 30, 59 byte-identical to slice 27; corrupt frame-59 byte
  diffs unchanged: shading 67039, blob 42374, shadow 186030, ident
  153443, bucket 7257, bloom 0. Mesh arm source, pins and gate text
  untouched.
- **Next.** Web wasm medians are about 14.2 ms per frame in separate
  processes (p10 about 14.1 ms), down from 14.3 ms. Soft shadow far-out
  and blob node overhead are cut; box lane trace is still the largest
  block. Next test structural reductions in box row tracing or lane
  distribution, and recheck native single/multi when load is quiet.

## Run 2026-12-17 — Sanad part 2, slice 27 (mip-7 texture, blob fast path, shading flags)

- **Kept: mip-7 texture shortcut, shadow-flag argument, zero-global
  blob fast path and tighter conservative blob margin.**
  (1) `sampleBilinearRepeatImpl` has a fast-path shortcut for level 7
  (the 1x1 mip): all four texels are the same word, so it returns that
  word's RGB directly without coordinate math, four loads or the
  three-channel integer blend. The integer blend of one repeated word
  gives the same bytes, so output is unchanged.
  (2) `sun_dir_cache` is a `const` table, and `shadeHit` takes the
  `sh_on` flag from the group-local `sh_apply = shadows` instead of
  reading the mutable global on every hit.
  (3) The ground blob has a dedicated fast path for `blob_ok` with
  `blob_nglob == 0` (no global bodies): it skips the union-box/global
  bookkeeping and walks the cell list in the same body order.
  (4) The conservative ellipse precheck margin is tightened from 1.001
  to 1.0001 in the blob shade loops and the blob grid footprint test.
  The remaining margin is still far above f32 rounding, so rejected
  candidates are still outside the exact ellipse and grid entries stay
  a superset; output is identical.
  FNV `0AF8F6D5832CCADD`, rows 863.
- **Wasm result (final built wasm, 512x384 frame 59, same cart).**
  Separate-process p10, 41 pairs: old 14.443 ms (p10-p90 14.101-15.224)
  -> new 14.269 ms (13.889-15.127), move -0.173 ms, pair-delta -0.228,
  **30/41 faster** (d quartiles -3.084, -0.507, -0.228, +0.007,
  +2.587 ms). Earlier combined check (no blob fast path/margin) 41 pairs
  old 14.526 (14.229-15.332) -> 14.314 (14.084-15.084), move -0.212,
  pair-delta -0.127, 29/41; previous cB run 41 pairs 14.809 -> 14.606,
  pair-delta -0.214, 30/41.
- **Native paired recheck (slice 26 runner -> slice 27 runner, 13 pairs,
  60 frames, quiet load 0.38).** Single total 20.0521 ms (p10-p90
  19.5477-21.6141) -> 19.5953 (19.2718-20.4796), move -0.4568,
  pair-delta -0.3353, **11/13 faster** (kernel -0.1589, 11/13; shade
  -0.2020, 10/13; shadow -0.0076, 9/13). Multi total 7.9414 (7.2607-
  8.4289) -> 7.1402 (6.6277-7.6383), move -0.8012, pair-delta -0.7853,
  **11/13 faster** (shade -0.2227, 10/13; kernel -0.1124, 9/13; shadow
  -0.0352, 8/13). An earlier run at load 0.85-1.08 was neutral in
  spread (single +0.9250, 6/13; multi -0.2421, 7/13).
- **Tone-cache experiments (all kept identical FNV).** Per-channel
  interval cache: process 21 pairs move -0.065, pair-delta +0.053, 9/21
  (in-process 0.000); combined fast path plus per-channel miss (first
  had an alpha-byte bug, fixed): process +0.028, pair-delta +0.072, 8/21;
  group-local cache state hoist: in-process +0.103, 9/21; two-entry RGB
  cache: process +0.033, pair-delta +0.056, 10/21 (in-process +0.058,
  4/21). All neutral; forcing cache miss still costs +0.910 in-process.
- **Other rejected experiments.** Forward-depth sort key +0.273
  in-process; general winner corrupt/cur hoist +1.671; dead wasm cone
  guard -0.032; corrupt flag parameter +0.120; trace check reorder
  process -0.006; limit-mode trace split vs cB +0.097 (12/41); packed
  blob node struct +0.048; row bounding-sphere tmin skip -0.022 (13/21);
  compact shadow caster list +0.103; row k0/k1/k2 hoist -0.117 (13/21);
  btv wasm store removal -0.034; box-surface sort key -0.096 (14/21,
  in-process +0.130); late mip-7 check process -0.217 (16/21) vs early
  mip-7; all rejected or folded into the final candidate.
- **Proof and gates.** cargo 383 + 195 pass (2 ignored), state 90/90 +
  9/9, fp rules PASS, out_arena PASS, render_gate --strict ALL GREEN,
  S3 mosaic PASS, regenerate check PASS, wasm_diff ALL GREEN (31
  checks, 21 carts, 630 samples + movie), wasm_fresh after commit.
  PPM frames 0, 30, 59 byte-identical to slice 26; corrupt frame-59
  byte diffs unchanged: shading 67039, blob 42374, shadow 186030, ident
  153443, bucket 7257, bloom 0. Wasm sha256
  `993c74ef1b92d6ff03e0c4f7d93f0080999dc264170ff91647549f66212214c7`.
  Mesh arm source, pins and gate text untouched.
- **Next.** Web wasm medians are about 14.3 ms per frame in separate
  processes (p10 about 13.9 ms), down from 14.8 ms. True component costs
  with the tone cache disabled for profiling: shadeHit 2.68 ms (ground
  blob 1.14), soft shadow 1.49 ms, box post-shadow query 0.27 ms,
  texture sample about zero at this balance. Box lane trace is still
  the largest block; test exact box-lane and soft-shadow cuts, and
  recheck native single/multi when load is quiet.

## Run 2026-12-17 — Sanad part 2, slice 26 (shadow row cache, near rows, setup cuts)

- **Kept: shadow row cache and build-loop cuts, wasm near-to-far row
  order, and exact setup/shading hoists.**
  (1) `fillShadowCache` stores each row's radius, light-space u/v/depth
  and inside-90 flag once per frame; `buildShadowMap`,
  `prepareShadowsPar` and native `shadowPoolJob` read that cache instead
  of recomputing row radius and light-space coordinates. The double
  `rowRadius` in receiver checks is gone, the redundant
  `@sqrt(@max(rr - d2, 0))` is removed, kernel shadow `kwu`/`kwv` are
  table-driven, clamp bounds and `fy`/`fy2`, `dv`/`dv2`, row index are
  hoisted, and the shadow build loops use cached values. Setup `wmax`/
  `wmin`, `rsqrtFast`, precomputed `row_bnx`/`row_bny`/`row_bnz` and
  hoisted bloom `xf`/`yf` casts complete the setup cuts.
  (2) On wasm, `buildRowOrder` shell-sorts active rows by row-center
  camera distance squared (near rows first). Bucket build and the
  `always_rows` fallback walk `row_order`; group merge compares
  `row_rank`. The wasm box-fast and general winner loops add an exact
  row-id tie check (`t == limit and ri < bri[lane]`, `t == bt and ri <
  bri[lane]`) so equal-depth hits keep the original lowest row id.
  Native row order stays identity; the tie check is inert there.
  FNV `0AF8F6D5832CCADD`, rows 863.
- **Wasm result (final built wasm, 512x384 frame 59, same cart).**
  Separate-process p10, 41 pairs: old 15.287 ms (p10-p90 14.949-15.824)
  -> new 14.782 ms (14.273-15.076), move -0.505 ms, pair-delta -0.678,
  **41/41 faster** (d quartiles -4.337, -0.789, -0.678, -0.435,
  -0.118 ms). Intermediate checks: per-frame shadow cache + setup cuts
  21 pairs old 15.472 (15.156-15.916) -> 15.144 (14.946-15.807),
  pair-delta -0.327, 16/21; build-loop hoists c9 vs c1 in-process 31
  pairs pair-delta -0.793, 29/31; near-row sort e14 vs c9 process 21
  pairs old 15.049 (14.878-15.229) -> 14.593 (14.453-15.421), move
  -0.456, pair-delta -0.371, 14/21 (in-process +0.027).
- **Native paired recheck (slice 25 runner -> slice 26 runner, 13 pairs,
  60 frames, load average 0.44/0.62/0.58).** Single total 22.9776 ms
  (p10-p90 20.9212-25.1092) -> 22.6343 (21.1679-25.1100), move -0.3433,
  pair-delta -0.1908, 7/13; multi total 7.5173 (6.7070-8.7330) ->
  7.7536 (7.1116-8.5065), move +0.2363, pair-delta +0.2042, 5/13.
  Both are neutral inside the paired spread.
- **Rejected experiments.** Cone-alive skip +0.967 in-process (0/31);
  lane screen-box filter +0.230 (3/31); slab away reject -0.081 noisy
  and y-axis-first + away +0.693; linear texture blend rewrite +0.031;
  unroll boxfast 8 lanes +0.653 (3/31); precompute row origin terms
  +0.011; incremental scalar checks process +0.204 (4/21); row bounding
  sphere `tmin` skip process +0.143 (8/21); ternary slab min/max process
  +0.193 (6/21); miss sentinel single compare process +0.210 (4/21);
  hoist box shadow query globals/locals process +0.141 (5/21); two-u64
  box shadow taps process -0.074 (12/21) neutral; coverage bitmask for
  empty box-shadow taps process +0.068 (8/21); branchless shadow sum
  had a u1 wrap FNV mismatch, and the fixed `u32` cast matched FNV but
  measured +0.009 (10/21) neutral. Surface-distance sort key vs center
  sort process -0.301 (17/21) less gain; `any_box` lane-skip +0.016
  (10/21); comptime-out bench flags +0.001 (10/21); active-only row
  sort +0.101 (8/21); shifted texture address math +0.008; group-level
  s3 flag hoist +0.016. Profiling only: forcing tone cache miss costs
  +0.910 in-process with identical FNV, so the interval cache is worth
  about 0.9 ms at this balance.
- **Proof and gates.** cargo 383 + 195 pass (2 ignored), state 90/90 +
  9/9, fp rules PASS, out_arena PASS, render_gate --strict ALL GREEN,
  S3 mosaic PASS, regenerate check PASS, wasm_diff ALL GREEN (31
  checks, 21 carts, 630 samples + movie), wasm_fresh after commit.
  PPM frames 0, 30, 59 byte-identical to slice 25; corrupt frame-59
  byte diffs: shading 67039, blob 42374, shadow 186030, ident 153443,
  bucket 7257, bloom 0 (frames 0/30: shading 2612/3835, blob 74/1689,
  shadow 175557/174261, ident 216918/218258, bucket 7425/7419, bloom
  362/366). Wasm sha256
  `419b5eedd89d22d2c8a011fb8c991241df5e49110387f6716b12b2a78b648450`.
  Mesh arm source, pins and gate text untouched.
- **Next.** Web wasm medians are now about 14.8 ms per frame in separate
  processes (p10 about 14.3 ms), down from 15.6 ms. Keep testing exact
  box-lane trace/shading cuts at this balance, try a wider or per-channel
  tone cache (its hit path still saves about 0.9 ms), and recheck
  native single/multi when load is quiet.

## Run 2026-12-17 — Sanad part 2, slice 25 (box slab and wasm min/max cuts)

- **Kept: exact box slab cuts plus wasm ordered-compare min/max.**
  (1) In `localBoxTraceScalar` (wasm box lane trace), the first axis now
  assigns `lo`/`hi` directly from the two slab roots instead of clamping
  `-inf`/`+inf` with `@max`/`@min`, and its `lo <= hi` test is dropped
  (monotone rounded bounds keep the first axis ordered).
  (2) The scalar trace takes the lane's current best distance `bt[lane]`
  and exits after any axis when `lo >= limit`; any final hit would then be
  at or beyond the current winner, so the strict `<` winner law is
  unchanged.
  (3) On wasm, strict `@max`/`@min` in the box slab updates are replaced
  by ordered compare branches (`if (ta > lo) lo = ta` and the matching
  `hi` update); the operators are finite here, and the native vector trace
  is untouched.
  (4) `wmax`/`wmin` helpers use the same ordered compare on wasm and
  `@max`/`@min` on native. They replace the hot shade and tone clamps:
  `ndl`, `ndv`, `ndh`, specular rim, ground-texture LOD, soft-shadow
  visibility min, fog clamp and the `toneByte` upper clamp. Native code
  keeps its hardware `@max`/`@min` path.
  FNV `0AF8F6D5832CCADD`, rows 863.
- **Wasm result (final built wasm, 512x384 frame 59, same cart).**
  Separate-process p10, 41 pairs: old 24.281 ms (p10-p90 23.178-27.778)
  -> new 15.653 ms (15.232-17.202), move -8.628 ms, pair-delta -8.380,
  **41/41 faster**. Separate-process p10, 21 pairs on the final binary:
  old 23.500 ms (23.272-24.242) -> new 15.342 ms (15.214-15.837), move
  -8.158 ms, pair-delta -8.164, 21/21 faster. In-process 101 pairs:
  old 31.679 ms (p10-p90 24.249-46.870) -> new 18.990 ms
  (15.848-30.316), pair-delta -10.983, 95/101 faster.
  Intermediate checks on the same cart: box-first-axis direct assignment
  plus winner limit alone moved 23.441 -> 20.936 ms (pair-delta -2.580,
  21/21 faster); adding compare branches in all three slab axes moved
  23.442 -> 16.956 ms (pair-delta -6.409, 21/21 faster); adding the
  shade/tone clamps moved 23.512 -> 15.348 ms (pair-delta -8.042,
  21/21 faster).
- **Native paired recheck (slice 24 runner -> slice 25 runner, 13 pairs,
  60 frames).** Single total 20.6061 ms (p10-p90 19.6605-22.9991) ->
  20.7599 (19.8033-21.6558), move +0.1538, pair-delta +0.2965, 6/13 —
  neutral in load noise. Multi total 7.2515 (6.8900-8.5024) -> 7.2341
  (6.8372-7.8204), move -0.0174, pair-delta -0.2717, **8/13 faster**
  (shade pair-delta -0.1735, 9/13). Native keeps `@max`/`@min`; the
  native vector box trace is untouched.
- **Rejected experiments.** `boxpre` (hoist origin and edge terms into
  12 live locals) +1.206 in-process; `boxpre_o` (hoist origin only)
  -0.863 in-process (88/101) but process 21 pairs +0.156 (10/21), reject;
  `boxcull` (screen cull on wasm) +0.006 (20/41); `boxorder` (boxfast
  before glyph check) +0.014 (19/41); `boxstore` (defer normal stores)
  +0.117 (18/41); `boxlate` (drop early checks after x/z) +2.075 (12/101);
  `wasmcone` (remove dead cone setup) neutral/worse (+0.410 in-process).
  `shadowlocal` (direct `sh_rt` taps instead of offset arrays) +0.227
  (14/41). Blob: `blobaxis` (drop axis reject) +0.259; `blobdirect`
  (drop both rejects) +0.718; `blobsh` (skip multiply when sh=1) +1.687;
  `blobunion` -0.308 in-process (71/101) but process +0.378 (2/21),
  reject; `blobhead16` 512 KiB nonzero init bloated the module by 524 KiB
  (+0.236); `blobhead16z` (zero-based u16 head) +0.067 (43/101) neutral.
  Texture: `texrow` -0.277 (26/41) then +0.845 (5/101); `texlod2`
  (branchless LOD clamp) -0.100 in-process but process +0.078 (9/21);
  `texbytes` (byte loads) +0.229 (21/101); `texlevel` (drop level clamp)
  +0.323 (29/101). No blob, texture or shadow-query cut held in the
  process check.
- **Proof and gates.** cargo 383 + 195 pass (2 ignored), state 90/90 +
  9/9, fp rules PASS, out_arena PASS, build_engine, render_gate --strict
  ALL GREEN, S3 mosaic PASS, regenerate check PASS, wasm_diff ALL GREEN
  (31 checks, 21 carts, 630 samples + movie), wasm_fresh ALL GREEN after
  commit. PPM frames 0, 30, 59 byte-identical to slice 24; corrupt byte
  diffs shading 67039, blob 42374, shadow 186030, ident 153443, bucket
  7257, bloom 0. Wasm sha256
  `b518de58fc2b441a306d9c418d6c370205e1e0aa6879ce598265fde92d228b1e`.
  Mesh arm source, pins and gate text untouched.
- **Next.** Web wasm medians are now about 15.6 ms per frame in separate
  processes (p10 about 15.2 ms), down from about 24.3 ms. The box lane
  trace is still the largest block; next test exact setup and shading
  cuts, more box scalar structure that keeps the same operations, and
  recheck the soft shadow query and texture/blob paths after this new
  balance. Recheck native when load is quiet.

## Run 2026-12-17 — Sanad part 2, slice 24 (interval tone cache, shadow/setup cleanup, box lane update)

- **Kept: four exact cuts that hold in the process check.**
  (1) Interval tone reuse on wasm replaces the slice 23 exact-bit table.
  Once per process `initToneBounds` finds the exact f32 bit boundary of
  each tone byte for inputs in `[0, 1000)` by binary search on `toneByte`
  (monotone), into `tone_lo`/`tone_hi`. The last output pixel keeps its
  three input bit intervals and packed RGBA bytes. A pixel whose three
  fogged/bloomed inputs lie in those intervals reuses the packed bytes
  with one aligned u32 store; a miss runs `toneByte` and updates the
  intervals. Out-of-range, negative or NaN inputs fall back to direct
  `toneByte` and clear the interval. Exact by construction; no per-frame
  reset.
  (2) Soft shadow diagonal: `shadowUpdateOffsets` stores
  `sh_diag = 0.7071 * (sh_rt * 0.62)` once per frame, so the wasm
  `shadowVisS3` no longer repeats two multiplies per hit; the redundant
  `sh_ready` test inside `shadowVisS3` is removed (its only caller is
  guarded by `shadow_on = shadows and sh_ready`).
  (3) Setup cleanup: `sunDir` returns the already-fixed cache directly
  (the ready flag was always true; dead init branch removed); `alb_tab`
  is a comptime table, removing the per-channel readiness branch and
  lazy init from `albTab`.
  (4) Wasm box lane update: remove the `any_hit` local and the separate
  `continue`; one condition `t0 > 0.0 and take_winner and t0 < bt[lane]`
  updates the winner. FNV `0AF8F6D5832CCADD`, rows 863.
- **Wasm result (final built wasm, 512x384 frame 59, same cart).**
  Separate-process p10, 41 pairs run A: old 24.385 ms (p10-p90
  23.971-25.052) -> new 24.063 (23.613-25.815), move -0.321 ms,
  pair-delta -0.294, **29/41 faster**. Run B, 41 pairs: old 24.262
  (23.976-25.061) -> new 23.881 (23.532-24.632), move -0.381 ms,
  pair-delta -0.384, **32/41 faster**. In-process 101 pairs: old 25.170
  (24.320-38.204) -> new 25.198 (23.755-32.847), pair-delta -0.489,
  62/101 faster.
- **Profile shares (temporary builds, output changed, not shipped,
  process 21-pair p10 deltas from base).** Skip box rows -17.1 ms;
  box trace+winner loop alone (box hits discarded) -9.8 ms above the
  no-box frame; skip `shadeHit` -2.5 ms; skip texture sampling -1.8 ms;
  skip soft shadow query -1.64 ms; skip blob block -1.58 ms; skip all
  frame setup after first call -0.34 ms; skip bloom -0.12 ms neutral.
- **Rejected experiments.** Texture sample cache texcache +3.05
  in-process; blob cell cache blobcell +0.234 (39/101); row-relative
  box origin rowrel +0.620; blobcell+rowrel weak; box screen lane range
  boxlane +0.111 (47/101); boxnz unsafe/weak; per-channel tone cache
  tonec3 +0.035; comptime runner flags wasmclean -0.44 in-process but
  combined with boxlane+zyx +1.80, reject; tone cache sizes 512 process
  +0.112 (18/41), 1024 -0.416 in-process, 2048 -0.419 in-process;
  per-channel interval cache toneint +0.884 in-process; per-channel
  partial miss tonecombo2 neutral (50/101); per-group local interval
  tclocal +0.617; box unroll 2 +1.19, 4 +1.82; cone lane test boxcone
  +2.29; axis orders zyx process +1.85 (1/21), xyz +2.04, yzx +3.39;
  box slab origin reject boxreject +1.29; branchless slabs boxbl +0.224;
  sphere depth skip boxsphere +0.351; blob grid coarsening N=256/128/64/32
  neutral/worse; blob bitmap blobbit +1.82; block bitmaps blk8/4/16
  +1.85/+0.72/+0.40; blob head compact blobhead -0.038 neutral (51/101);
  outlined blob fn blobfn +0.89; texture i32 coords tex32 process +0.393
  (8/21); difference-blend texture neutral (53/101); soft shadow border
  outline ssbound weak (-0.20 in-process) and combo3 worse than combo2;
  boxu1 alone process -0.059 (12/21) neutral, kept only inside combo.
- **Native paired once (slice 23 runner -> slice 24 runner, 13 pairs,
  60 frames).** Single total 22.6876 (21.2576-24.5971) -> 21.5244
  (20.5017-23.3574), move -1.1632, pair-delta -1.4612, **8/13 faster**
  (kernel 5.6326 -> 5.1071, -0.5255, pair-delta -0.4809, 10/13; shade
  10.3100 -> 10.0684, -0.2416, pair-delta -0.5375, 7/13; shadow
  neutral). Multi total 8.1657 -> 8.5463 (+0.3806, pair-delta +0.4357,
  5/13) under load noise; recheck native when quiet.
- **Proof and gates.** cargo 383 + 195 pass (2 ignored), state 90/90 +
  9/9, fp rules PASS, out_arena PASS, build_engine, render_gate --strict
  ALL GREEN, S3 mosaic PASS, regenerate check PASS, wasm_diff ALL GREEN
  (31 checks, 21 carts, 630 samples + movie), wasm_fresh ALL GREEN after
  commit. PPM frames 0, 30, 59 byte-identical to slice 23; corrupt byte
  diffs shading 67039, blob 42374, shadow 186030, ident 153443, bucket
  7257, bloom 0. Mesh arm source, pins and gate text untouched.
- **Next.** Web wasm is now about 24.0 ms per frame in process medians
  (p10 about 23.6 ms). Box trace plus winner loop is about 9.8 ms, the
  largest single block; shading remainder ~2.5 ms, texture ~1.8 ms,
  soft shadow ~1.64 ms, blob ~1.58 ms. Next test exact box trace/bucket
  reduction that keeps trace order, or a cheaper exact texture/blob
  contribution path; recheck native multi when load is quiet.

## Run 2026-12-17 — Sanad part 2, slice 23 (tone cache, dead-row check, box-fast flag)

- **Kept: three exact cuts that hold strongly in the process check.**
  (1) Direct-mapped tone cache on wasm: a 256-entry `ToneEnt` table in
  linear memory keys on the exact bit patterns of the fogged/bloomed RGB
  floats and stores the packed RGBA bytes (`out == 0` is the sentinel;
  a valid entry has alpha `0xFF`). On a hit it writes one aligned u32
  store; on a miss it runs `toneByte` and saves the entry. `toneByte` is
  a pure function of the input floats, so an exact-bit hit returns the
  same bytes; the table needs no per-frame reset. Hash index:
  `(rb ^ (rb >> 8) ^ (gb << 3) ^ (gb >> 13) ^ (bb << 7) ^ (bb >> 17)) & 255`.
  (2) Remove the `row_dead[ri]` check in `renderGroup`: every path of
  `buildGroupBuckets` already skips `row_dead` rows when filling both
  `always_rows` and `bucket_rows`, so the check was always false.
  (3) Precompute `row_boxfast[ri]` once per row in the frame setup loop
  from `kind == 2`, the ident-rotor flag and zero rotation; the group
  loop then tests one bool instead of repeating those checks for every
  row-group visit. FNV `0AF8F6D5832CCADD`, rows 863.
- **Wasm result (final built wasm, 512x384 frame 59, same cart).**
  Separate-process p10, 21 pairs: old 26.240 ms (p10-p90 25.175-26.956)
  -> new 24.293 ms (24.070-24.658), move -1.947 ms, pair-delta -2.009,
  **20/21 faster**. Separate-process p10, 41 pairs: old 26.245
  (25.274-27.632) -> new 24.520 (24.017-25.144), move -1.726 ms,
  pair-delta -1.780, **41/41 faster**. In-process 101 pairs: old 27.375
  (26.563-35.816) -> new 25.555 (24.719-35.880), move -1.819 ms,
  pair-delta -1.817, 82/101 faster.
- **Rejected experiments.** One-entry previous-pixel tone cache:
  in-process -1.137 pair-delta (76/101), smaller than the direct-mapped
  cache. Direct-mapped 64 entries: -0.661 (82/101); simple-hash 256:
  -1.532 (75/101); 1024 entries: -1.547 (68/101); the kept 256-entry
  full hash was strongest. Shared tone helper for the empty-sky bloom
  path plus packed sky stores: compared with the kept set in-process
  +0.597 pair-delta (34/101 faster), reject. Soft shadow query: no new
  exact cut held; the earlier diagonal reuse was already rejected.
- **Native paired once (slice 22 runner -> slice 23 runner, 13 pairs,
  60 frames).** Single total 24.2876 (23.5185-27.2187) -> 23.6984
  (22.2180-24.9369), move -0.5892, pair-delta -0.8979, **10/13 faster**
  (kernel 5.7227 -> 5.4775, pair-delta -0.4325, 10/13; shade 11.0935 ->
  10.9428, pair-delta -0.3749, 10/13). Multi total 9.5631 -> 10.1003
  (+0.5372, pair-delta +0.8437, 4/13) under load noise; shadow rose
  +0.227 with no shadow source change, so recheck native when quiet.
- **Proof and gates.** cargo 578 pass 2 ignored, state 90/90 + 9/9, fp
  rules PASS, out_arena PASS, build_engine, render_gate --strict ALL
  GREEN, S3 mosaic PASS, regenerate check PASS, wasm_diff ALL GREEN
  (31 checks, 21 carts, 630 samples + movie), wasm_fresh ALL GREEN after
  commit. PPM frame 59 byte-identical to slice 22; corrupt diffs shading
  67039, blob 42374, shadow 186030, ident 153443, bucket 7257, bloom 0.
  Mesh arm source, pins and gate text untouched.
- **Next.** Web wasm is now about 24.5 ms per frame in process medians.
  The box row path is still the largest part; next test more box scalar
  and setup cuts, soft shadow query cuts and ground blob/texture work.
  Recheck native when load is quiet.

## Run 2026-12-17 — Sanad part 2, slice 22 (sky tone cache, fused tone byte, box tail)

- **Kept: three exact cuts whose final wasm holds in the process check.**
  (1) Sky tone cache on wasm: `renderScanline` computes `scan_sky` (three
  ACES+transfer bytes from `skyk`) once per row. A sky lane with zero
  bloom, a bloom-free empty-sky group, and a whole-sky group reuse those
  bytes instead of running the tone map again per pixel or per group.
  (2) Fused scalar `toneByte`: ACES + transfer in one inline function.
  It drops the second clamp (the ACES result is already in [0, 1]) and
  the `max(x, 0)` guard, because shading, fog and bloom inputs are
  nonnegative by construction. All other float ops and their order are
  the same. The native vector tone path is unchanged. (3) Box tail:
  after the y-axis early check has `lo <= hi`, `hi > NEAR` and
  `lo <= FAR`, `localBoxTraceScalar` returns `lo` if `lo > NEAR`, else
  `hi` if `hi <= FAR`, else `NEG_INF`. This removes the duplicate final
  check and select. FNV `0AF8F6D5832CCADD`, rows 863.
- **Wasm result (final built wasm, 512x384 frame 59, same cart).**
  Separate-process p10, 21 pairs: old 27.036 ms (p10-p90 26.421-27.748)
  -> new 26.013 ms (25.237-26.828), move -1.024 ms, pair-delta -0.885,
  **19/21 faster**. Separate-process p10, 41 pairs: old 26.660
  (26.300-27.498) -> new 25.664 (24.999-26.457), move -0.997 ms,
  pair-delta -0.982, **37/41 faster (90%)**. In-process 101 pairs: old
  26.983 (26.589-28.770) -> new 25.310 (24.970-26.872), move -1.674 ms,
  pair-delta -1.604, 92/101 faster.
- **Profile shares (temporary builds, output changed, not shipped).**
  Skipping the box row path cut 19.3 ms; skipping tone cut 8.0 ms;
  skipping the soft shadow map and query cut 3.56 ms; skipping texture
  cut 2.09 ms; skipping the ground blob cut 1.52 ms (in-process 41-pair
  medians under load).
- **Rejected experiments.** Blob specialization for `blob_nglob == 0`:
  in-process +0.426 pair-delta, reject. Blob body data from
  `blob_bodies[bi]` instead of `blob_ent[node]`: in-process -0.309
  (60/101) but process 21 pairs +0.037 pair-delta (10/21), reject. Union
  check always: +0.955, reject. Row precompute of tile/ground/shiny and
  wasm cone skip: +0.386, reject. Texture i32 coordinates `tex32`:
  +0.045 (48/101), neutral. `texassume` no null/min: -0.014 (52/101),
  neutral. `shadowdiag` reuse `sh_offx[4]` for diagonal: +0.194, reject.
  `unrollbox` inline unroll 8 box lanes: +3.470 (7/101), reject.
  Axis orders on the scalar trace: xyz +0.945, yxz +1.641, yzx +2.015,
  zxy -0.018 neutral, zyx +1.353; xzy stays. `skytone2` alone process
  21 pairs +0.076 (10/21) neutral; the combined sky + fused tone + tail
  cut holds strongly.
- **Native paired once (slice 21 runner -> slice 22 runner, 13 pairs,
  60 frames).** Single total 23.6380 (21.0885-27.5879) -> 23.6292
  (21.4282-27.4387), move -0.0088, pair-delta -0.0585, 8/13, neutral.
  Multi total 8.6401 -> 9.6217 (+0.9816, pair-delta +0.3157, 5/13 slower)
  under high load; the native main tone path is unchanged, so this is
  load noise. Recheck native when quiet.
- **Proof and gates.** cargo 578 pass 2 ignored, state 90/90 + 9/9, fp
  rules PASS, out_arena PASS, build_engine, render_gate --strict ALL
  GREEN, S3 mosaic PASS, regenerate check PASS, wasm_diff ALL GREEN
  (31 checks, 21 carts, 630 samples + movie), wasm_fresh ALL GREEN after
  commit. PPM frame 59 byte-identical to slice 21; corrupt diffs shading
  67039, blob 42374, shadow 186030, ident 153443, bucket 7257, bloom 0.
  Mesh arm source, pins and gate text untouched.
- **Next.** Web wasm is now about 25.7 ms per frame in separate-process
  medians. The box row path is still the largest part (~19 ms together
  with its hits and shading); tone is the next measured share (~8 ms),
  then soft shadow (~3.6 ms), texture (~2.1 ms) and blob (~1.5 ms). Next
  look for tone reuse on hit lanes, box trace scalar/setup work beyond
  the tail cut, and shadow query cuts. Recheck native when load is quiet.

## Run 2026-12-17 — Sanad part 2, slice 21 (lane shading and soft shadow cuts)

- **Kept: four exact cuts in the lane shading loop and soft shadow
  query.** (1) Lazy albedo: compute the row-colour albedo only after the
  texture path, so textured hit pixels skip three `albTab` lookups and
  their table loads. (2) Soft shadow interior path on wasm: convert the
  unique x/y tap coordinates once (5 x and 5 y instead of 8 x and 8 y)
  and reuse the row offsets for the eight depth loads. (3) Texture fast
  blend for `sampleBilinearRepeatFastRGB`: unroll the three colour
  channels and drop the redundant `@min(val, 255)` (val is at most 255
  by construction); the generic and mesh sampling paths keep their old
  blend. (4) Shadow visibility returns and the wasm box shadow query use
  `* 0.25` and `* 0.125` instead of `/ 4.0` and `/ 8.0` for the 0..8 lit
  counts, which is exact power-of-two scaling. FNV
  `0AF8F6D5832CCADD`, rows 863; state 90/90 + 9/9 pass, so output is
  bit-identical.
- **Wasm result (final built wasm, 512x384 frame 59, same cart).**
  Separate-process p10, 21 pairs: old 29.565 ms (p10-p90
  27.007-32.774) -> new 27.661 ms (26.665-30.247), move -1.904 ms,
  pair-delta -0.934, **14/21 faster**. Separate-process p10, 41 pairs:
  old 27.635 (27.006-29.043) -> new 27.102 (26.584-28.400), move -0.533,
  pair-delta -0.402, **27/41 faster**. In-process 101 pairs (very noisy
  load): old 36.411 (27.649-46.520) -> new 35.160 (26.948-46.309), move
  -1.251, pair-delta -0.222, 51/101.
- **Rejected experiments.** Precompute row slab bounds/offsets `preab`:
  in-process -2.037 (75/101) but process p10 41 pairs +0.222 pair-delta
  (15/41 faster), reject. Mark rows beyond FAR dead `fardead`: +0.644
  (32/101). Per-call lane range from the row screen box `lanebounds`:
  in-process -0.568, process 21 pairs +0.819 (5/21), reject. Precompute
  lane ranges in row setup `rowcols`: process +0.207 (7/21). Scalar ray
  setup for wasm `scalar_rays`: +2.123 (18/101). Compact the box winner
  loop `comp`: +0.170 (43/101). Guard wasm cone rsqrt `nocone`: +0.239.
  Drop `lo > FAR` `nofar`: +1.337. Precomputed inverse directions
  `invdir`: same frame-59 FNV but process +0.545 pair-delta (5/21).
  `fastconst` removing sunDir/albTab ready branches: -0.114 (55/101),
  neutral. `texunroll` +0.327 (44/101); `texuv` -0.225 (51/101).
- **Native paired once (slice 20 runner -> slice 21 runner, 13 pairs,
  60 frames).** Single total 21.7594 (20.9550-24.4487) -> 21.7138
  (20.8335-24.1758), move -0.0456, pair-delta +0.3547, 6/13; multi
  total 7.8108 (6.9225-9.5346) -> 7.7777 (7.0926-8.0549), move -0.0331,
  pair-delta -0.2421, 7/13. Native is neutral within load noise.
- **Proof and gates.** cargo 578 pass 2 ignored, state 90/90 + 9/9, fp
  rules PASS, out_arena PASS, build_engine (wasm + runner), render_gate
  --strict ALL GREEN, S3 mosaic PASS, regenerate check PASS, wasm_diff
  ALL GREEN (31 checks, 21 carts, 630 samples + movie), wasm_fresh ALL
  GREEN after commit. PPM frame 59 byte-identical to slice 20; corrupt
  diffs shading 67039, blob 42374, shadow 186030, ident 153443, bucket
  7257, bloom 0. Mesh arm source, pins and gate text untouched.
- **Next.** Web wasm is about 27.1 ms per frame in Node (process median).
  The box trace is still the largest part and the lane shading loop is
  now lower. Next test the remaining ground blob shading and texture
  coordinate work, and box trace setup; recheck native when load is quiet.

## Run 2026-12-17 — Sanad part 2, slice 20 (signed slab branch in wasm box trace)

- **Kept: sign-branch slab test in `localBoxTraceScalar` on wasm.** Each
  axis now branches on the sign of the projected direction (`dd > 0`,
  `dd < 0`, else zero case inside-slab check). Positive `dd` updates
  `lo = max(lo, ta); hi = min(hi, tb)`; negative `dd` updates
  `lo = max(lo, tb); hi = min(hi, ta)`. This removes the separate zero
  test and the min/max swaps per axis. Axis order stays x, z, y with
  early exit between axes. Same strict f32 operations and return value.
  FNV `0AF8F6D5832CCADD`, rows 863; state hashes 90/90 + 9/9 pass, so
  output is bit-identical across the gate's 300-frame, three-cart set.
- **Wasm result (final built wasm, 512x384 frame 59, same cart).**
  In-process alternating 201 pairs: old **31.670 ms** (p10-p90
  31.024-34.871) -> new **25.834 ms** (25.185-28.081), move **-5.836 ms**,
  pair-delta median **-6.025**, **200/201 pairs faster**. Separate-process
  p10, 21 pairs: old 32.657 (30.730-34.237) -> new 27.627
  (25.481-28.259), move -5.029, pair-delta -5.765, **21/21 faster**.
  Separate-process p10, 41 pairs: old 32.917 (31.289-35.327) -> new 26.092
  (25.578-28.874), move -6.826, pair-delta -6.095, **40/41 faster**.
- **Rejected experiments.** Compile out the unused wasm cone rsqrt setup
  (`nocone`): +0.239 median pair-delta (35/101). Drop the `lo > FAR`
  early check (`nofar`): +1.337 (28/101). `signed_nofar` was similar to
  `signed` in-process (-5.652, 98/101) but `nofar` alone regressed, so
  it was not kept. Lane shading cuts: guard the glyph branch with
  `frame_has_text` +0.653 (22/101); hoist the `dbg` write flag -0.074
  (52/101), neutral. Lane bloom wrap was not kept (compile issue, no
  measurement). Trace axis-skip and row_tmin were already rejected in
  slice 19.
- **Native paired once (slice 19 runner -> slice 20 runner, 13 pairs,
  60 frames).** The wasm scalar trace is not the native path; the runner
  was rebuilt and load was higher during this run. Single total 22.4173
  (p10-p90 20.5924-24.0558) -> 22.1568 (19.1190-23.3174), move -0.2605,
  pair-delta -0.2342, 8/13; kernel 5.3527 -> 5.2160 (-0.1367, pair-delta
  -0.1038, 7/13); shade 10.2796 -> 10.2633 (-0.0163, pair-delta -0.0777,
  7/13). Multi total 6.4943 (6.3476-6.8027) -> 6.5018 (6.3951-6.9110),
  move +0.0075, pair-delta +0.0554, 5/13; kernel 1.4182 -> 1.4457
  (+0.0275, pair-delta +0.0177, 5/13); shade 2.9401 -> 2.9285 (-0.0116,
  pair-delta +0.0059, 5/13). Native is neutral within noise.
- **Proof and gates.** cargo 578 pass 2 ignored, state 90/90 + 9/9, fp
  rules PASS, out_arena PASS, build_engine (wasm + runner), render_gate
  --strict ALL GREEN, S3 mosaic PASS, regenerate check PASS, wasm_diff
  ALL GREEN (31 checks, 21 carts, 630 samples + movie), wasm_fresh ALL
  GREEN after commit. PPM frame 59 byte-identical to slice 19; corrupt
  diffs shading 67039, blob 42374, shadow 186030, ident 153443, bucket
  7257, bloom 0. Mesh arm, pins and gate text untouched.
- **Next.** Web wasm is about 26 ms per frame in Node (process median).
  The box trace is still the largest part; the lane shading loop (soft
  shadow query, texture sample, ground blob) is now a larger share.
  Next cut the soft shadow query or the lane shading loop, and recheck
  native when load is quiet.

## Run 2026-12-17 — Sanad part 2, slice 19 (drop bid array, skip row cull test)

- **Kept: remove the `bid` lane array and the row-cull bounds test on wasm.**
  Hit state now uses `bt[lane] < 1e29` as the sentinel (the distance starts
  at 1e30 and every hit is <= FAR), so the per-hit token store, the array
  clear and all `bid` reads are gone. The token local in the box branches
  is removed with it. On wasm the per-row `row_cull` screen-box test is
  skipped; the bucket already holds a superset of row/group pairs and the
  slab trace or kernel rejects misses, so output is unchanged. Native
  keeps the row-cull test and its bench counter. Output FNV
  `0AF8F6D5832CCADD`, rows 863, identical old and new.
- **Other trace and setup variants rejected.** Trace check simplifications:
  drop `lo > FAR` early check -0.512 median pair-delta (52/81); use
  `lo > hi` -0.170 (66/81); drop first early check +0.871 (31/81); drop
  final duplicate +0.169 (39/81); combined +0.543 (27/81). Precompute
  row offsets `ox/oy/oz` +0.076 (36/81); precompute offsets plus slab
  ends -0.005 (41/81); invert the zero-direction branch +0.082 (28/81);
  8-lane inline unroll +2.656 (15/101). `box_pending` sentinel via `bv`
  changed output FNV (stale `bv` when a box hit overwrote a general hit).
  Slab axis-skip mask for rows whose slab contains the camera-to-FAR
  segment: -0.176 (64/101), small. Per-row AABB distance lower bound
  (`row_tmin`) skipping lanes with `row_tmin >= bt[lane]`: alone
  in-process -1.210 (92/101), process p10 21 pairs -0.427 (14/21); when
  combined with the kept cut, in-process -0.033 (107/201), process
  -0.135 (12/21), so it was left out. Removing wasm bench/corrupt runtime
  branches (`cleanwasm`) was neutral (-0.004).
- **Wasm result (final built wasm, in-process alternating two-module
  pairs, 201 pairs, 512x384 frame 59, same cart).** Old wasm total
  **34.911 ms** (p10-p90 32.440-42.989) -> new **34.137 ms**
  (31.979-44.276), move **-0.774 ms**, pair-delta median **-0.695**,
  **132/201 pairs faster**. Separate-process p10: 21 pairs old 33.494
  (32.288-35.911) -> new 32.986 (31.523-36.452), move -0.508, pair-delta
  -1.135, 15/21 faster; 41 pairs old 33.299 (32.361-34.482) -> new 32.901
  (32.208-34.429), move -0.398, pair-delta -0.081, 22/41 faster. Load was
  noisy; both process runs moved the median down.
- **Native paired once (slice 18 runner -> slice 19 runner, 13
  alternating pairs, 60 frames).** Only the `bid` removal changes native
  source; the row-cull skip is wasm-only. Single-thread total 20.5106
  (p10-p90 19.5083-21.9925) -> 20.0859 (19.4627-22.2314), move -0.4247,
  pair-delta -0.4799, 9/13; shade 9.5228 -> 9.3597 (-0.1631, pair-delta
  -0.1469, 8/13); kernel 4.9513 -> 4.7753 (-0.1760, pair-delta -0.1538,
  9/13). Multi-thread total 7.3621 (6.9095-7.6765) -> 7.2458
  (6.8948-7.5965), move -0.1163, pair-delta -0.0937, 8/13; kernel 1.5237
  -> 1.5275 (+0.0038, pair-delta +0.0128, 6/13); shade 3.1677 -> 3.1474
  (-0.0203, pair-delta -0.1249, 9/13).
- **Proof and gates.** State 90/90 + 9/9, fp rules PASS, cargo 578 pass
  2 ignored, out_arena PASS, build_engine (wasm + runner), render_gate
  --strict ALL GREEN, S3 mosaic PASS, regenerate check PASS, wasm_diff
  ALL GREEN (31 checks, 21 carts, 630 samples + movie), wasm_fresh ALL
  GREEN after commit. PPM frame 59 byte-identical to slice 18; frame-59
  corrupt diffs shading 67039, blob 42374, shadow 186030, ident 153443,
  bucket 7257, bloom 0. Mesh arm, pins and gate text untouched.
- **Next.** Web wasm is about 32.9 ms per frame in Node (process median).
  The box trace loop is still the largest part. Next look for cuts in the
  remaining slab work or the lane shading loop, and recheck native when
  load allows.

## Run 2026-12-17 — Sanad part 2, slice 18 (box trace early exit and axis order)

- **Quick profile of the box arm, 512x384 frame 59, in-process 81 paired
  pairs (load noisy).** Full frame 34.3 ms. Skip the box fast branch
  (`nobox`) 7.35 ms, so the box arm is about 27.0 ms. Skip the hit shading
  body for box hits (`boxsky`, keep trace and shadow query) saves 5.6 ms,
  so trace, winner update and box shadow query are about 22 ms. Skip the
  box shadow query and soft shadow saves about 1.0 ms; skip soft only
  about 1.7 ms (both in the same run, so box shadow is roughly 1-2 ms).
  Skip the row-cull box check saves about 0.8 ms in-process (earlier
  process p10 4/11, rejected). Skip the lazy cone rsqrt on wasm: +0.2 ms.
  Skip glyph rows: no change (S3 has `frame_has_text == false`). The
  largest part is the box slab trace.
- **Kept: axis order x, z, y and early exit between axes in
  `localBoxTraceScalar`.** After each axis, return a miss when the slab
  interval is empty, fully before near or fully beyond far. Same strict
  float operations per axis; min/max order does not change the final
  result bits. Cuts the last axis divide on most misses. Output FNV
  `0AF8F6D5832CCADD`, rows 863, identical old and new.
- **Other trace and range variants rejected.** Original order with early
  exits (`xyz`): -1.021 (78/81). `zxy`: -2.239 (77/81), smaller than kept
  xzy. `yzx`: +0.135 (35/81). `zyx`: +1.067 (3/81). Trace only lanes in
  the row screen box (`lanerange`, output identical): +0.728 (9/201).
- **Wasm result (in-process alternating two-module pairs, 201 pairs,
  512x384 frame 59, same cart).** Old wasm total **38.147 ms** (p10-p90
  34.655-43.017) -> new **34.023 ms** (31.130-38.329), move **-4.125 ms**,
  pair-delta median **-3.845**, **193/201 pairs faster**. Separate-process
  p10 21 pairs: old **36.744 ms** (34.078-38.251) -> new **32.473 ms**
  (31.144-34.324), move **-4.271**, pair-delta **-3.730**, **20/21
  faster**.
- **Native paired once (slice 17 runner -> slice 18 runner, 13
  alternating pairs, 60 frames).** The cut is wasm-only; native uses the
  vector trace and its code path is unchanged. Single-thread total
  20.7330 (p10-p90 19.0305-20.8778) -> 20.3978 (18.8275-20.9451), move
  -0.3352, pair-delta -0.3784, 9/13; kernel 5.0345 -> 4.9249 (-0.1096,
  pair-delta -0.1104, 10/13); shade 9.5086 -> 9.3854 (-0.1232, pair-delta
  -0.2018, 8/13). Multi-thread total 6.0622 (5.5124-7.1147) -> 6.1824
  (5.5420-7.1358), move +0.1202, pair-delta +0.0735, 6/13; kernel 1.3568
  -> 1.3473 (-0.0095, pair-delta +0.0008, 6/13); shade 2.7219 -> 2.7362
  (+0.0143, pair-delta +0.0062, 6/13). Load was noisy.
- **Proof and gates.** State 90/90 + 9/9, fp rules PASS, cargo 578 pass
  2 ignored, out_arena PASS, build_engine (wasm + runner), render_gate
  --strict ALL GREEN, S3 mosaic PASS, regenerate check PASS, wasm_diff
  ALL GREEN (31 checks, 21 carts, 630 samples + movie), wasm_fresh ALL
  GREEN after commit. PPM frame 59 byte-identical to slice 17; frame-59
  corrupt diffs shading 67039, blob 42374, shadow 186030, ident 153443,
  bucket 7257, bloom 0. Mesh arm, pins and gate text untouched.
- **Next.** Web wasm is about 32.5 ms per frame in Node (process p10).
  The box trace is still the largest part. Next look for more cuts in
  the box trace loop or row/group setup, and recheck native when load
  allows.

## Run 2026-12-17 — Sanad part 2, slice 17 (remove box cone test on wasm)

- **Kept: remove the per-lane cone test pass from the wasm box fast lane
  loop.** Every lane now runs `localBoxTraceScalar` directly. The slab
  test rejects misses and returns 0, so the result is unchanged. The
  row cone precompute stays in place for the native vector path. This
  removes the whole branch, multiply chain and skip check from the box
  lane loop.
- **Rejected on measurement:** also skip the per-frame row cone setup
  and lazy rsqrt for wasm (`nocone2`): in-process +0.469 (87/201);
  process p10 11 pairs +0.527 (3/11).
- **Wasm result (in-process alternating two-module pairs, 201 pairs,
  512x384 frame 59, same cart).** Old wasm total **41.300 ms** (p10-p90
  35.589-55.501) -> new **40.449 ms** (34.942-51.429), move **-0.851 ms**,
  pair-delta median **-0.664**, **144/201 pairs faster**. Separate-process
  p10 21 pairs: old **37.673 ms** (36.297-41.334) -> new **37.232 ms**
  (35.488-40.746), move **-0.441**, pair-delta **-0.511**, **13/21
  faster**. Output FNV `0AF8F6D5832CCADD`, rows 863, identical old and new.
- **Native paired once (slice 16 runner -> slice 17 runner, 13
  alternating pairs, 60 frames).** The source cut is wasm-only, so the
  native code path is the same; load was noisy. Single-thread total
  19.8958 (p10-p90 18.8209-22.4435) -> 19.5089 (18.6436-21.3524), move
  -0.3869, pair-delta -0.1126, 8/13; shade 9.1695 -> 9.0152 (-0.1543,
  pair-delta -0.0532, 9/13); kernel 4.8141 -> 4.7255 (-0.0886, pair-delta
  -0.0375, 8/13). Multi-thread total 5.9182 (5.3990-6.8038) -> 5.8790
  (5.4288-6.9033), move -0.0392, pair-delta +0.2073, 5/13; kernel 1.3225
  -> 1.3071 (-0.0154, pair-delta +0.0207, 4/13); shade 2.6619 -> 2.6371
  (-0.0248, pair-delta +0.0964, 5/13).
- **Proof and gates.** State 90/90 + 9/9, fp rules PASS, cargo 578 pass
  2 ignored, out_arena PASS, build_engine (wasm + runner), render_gate
  --strict ALL GREEN, S3 mosaic PASS, regenerate check PASS, wasm_diff
  ALL GREEN (31 checks, 21 carts, 630 samples + movie), wasm_fresh ALL
  GREEN after commit. PPM frame 59 byte-identical to slice 16; frame-59
  corrupt diffs shading 67039, blob 42374, shadow 186030, ident 153443,
  bucket 7257, bloom 0. Mesh arm, pins and gate text untouched.
- **Next.** Web wasm is about 37.2 ms per frame in Node (process p10).
  The box arm and lane loop are still the main cost. Next look for
  structural cuts in the box winner trace or the remaining shade lane
  work, and recheck native when load allows.

## Run 2026-12-17 — Sanad part 2, slice 16 (near fog bypass)

- **Kept: one structural cut in the wasm shade lane loop.** Hits with
  `bt <= 130` have fog factor exactly 0, so the fog divide, clamp and
  lerp are skipped and the shaded colour is added directly. Mid and far
  hits keep the exact original fog expression. Output is unchanged.
- **Rejected on measurement (in-process, then process check where shown).**
  Remove the group row-cull check when the bucket is active: in-process
  -0.311 (105/201), process p10 +0.447 (4/11); split the box lane loop on
  `cearly`: +1.685 (80/201); precompute box slab offsets per row: +1.128
  (74/201); texture fast sampler with no atlas-null check: in-process
  -1.042 (123/201), process p10 -0.195 (8/15), median +0.008; blob
  grid-only fast path: +0.022 (100/201); far fog branch with clamp
  removal: in-process -0.834 (120/201), process p10 -0.498 (7/11), median
  +0.115; packed RGBA store: in-process -0.296 (124/201), process p10
  +0.135 (5/11).
- **Wasm result (in-process alternating two-module pairs, 201 pairs,
  512x384 frame 59, same cart).** Old wasm total **44.728 ms** (p10-p90
  37.528-56.377) -> new **42.887 ms** (36.756-56.223), move **-1.841 ms**,
  pair-delta median **-0.688**, **120/201 pairs faster**. Separate-process
  p10 21 pairs: old **36.768 ms** (35.735-43.418) -> new **35.941 ms**
  (35.444-37.604), move **-0.827**, pair-delta **-0.782**, **16/21
  faster**. Output FNV `0AF8F6D5832CCADD`, rows 863, identical old and new.
- **Native paired once (slice 15 runner -> slice 16 runner, 13
  alternating pairs, 60 frames).** The cut is wasm-only, so native code
  is unchanged; load was noisy. Single-thread total 21.7588
  (p10-p90 19.7558-23.7999) -> 22.2968 (20.4625-23.5251), move +0.538,
  pair-delta +0.094, 6/13; shade 9.9233 -> 10.2116 (+0.288, pair-delta
  +0.238, 6/13); kernel 5.2426 -> 5.3688 (+0.126, pair-delta -0.040,
  8/13). Multi-thread total 6.9164 (5.5668-7.6974) -> 6.7860
  (5.5470-7.6395), move -0.130, pair-delta -0.179, 8/13; kernel 1.5207
  -> 1.4937 (-0.027, pair-delta -0.055, 8/13); shade 3.0573 -> 3.0554
  (-0.002, pair-delta -0.083, 8/13).
- **Proof and gates.** State 90/90 + 9/9, fp rules PASS, cargo 578 pass
  2 ignored, out_arena PASS, build_engine (wasm + runner), render_gate
  --strict ALL GREEN, S3 mosaic PASS, regenerate check PASS, wasm_diff
  ALL GREEN (31 checks, 21 carts, 630 samples + movie), wasm_fresh ALL
  GREEN after commit. PPM frame 59 byte-identical to slice 15; frame-59
  corrupt diffs shading 67039, blob 42374, shadow 186030, ident 153443,
  bucket 7257, bloom 0. Mesh arm, pins and gate text untouched.
- **Next.** Web wasm is about 35.9-42.9 ms per frame in Node. The box arm
  and lane loop are still the main cost; next look for structural cuts in
  the box winner trace or the remaining shade lane work, and recheck
  native when load allows.

## Run 2026-12-17 — Sanad part 2, slice 15 (blob shadow union box skip)

- **Kept: one structural cut in the blob shadow stage.** When the frame has
  no global blob bodies (`blob_nglob == 0`), the per-ground-pixel union
  box bounds test is skipped; every body is in the cell grid, so the grid
  bounds check alone is exact. Output and body order are unchanged.
- **Rejected on measurement.** Box row minimum distance per lane: +0.707
  pair-delta (60/201); row-level minimum distance: +2.473 (40/201); box
  trace early exit after each axis: +1.745 (33/201); bloom loop inversion
  into a per-point lane pass: in-process -0.871 (150/201), separate-process
  p10 -0.149 (8/15), but combined with the blob union cut +0.889 (25/201);
  tighter bloom lane range: +3.765 (47/201); local counter aggregation:
  +0.494 (69/201); removing the `sunDir` branch: +0.036 (97/201); i32
  texture sampler: +0.647 (58/201); bloom sky fast tone: +0.048 (90/201);
  packed RGBA store -0.296 (124/201) and fog near/far branches -0.374 to
  -0.457 were below noise and not kept.
- **Wasm result (in-process alternating two-module pairs, 201 pairs,
  512x384 frame 59, same cart).** Old wasm total **40.618 ms** (p10-p90
  38.559-57.907) -> new **38.567 ms** (37.232-54.167), move **-2.051 ms**,
  pair-delta median **-1.588**, **154/201 pairs faster**. Separate-process
  p10 15 pairs: old 38.161 ms (37.243-38.973) -> new 37.694 ms
  (36.817-38.507), move -0.467, pair-delta -0.336, 8/15 faster. Output FNV
  `0AF8F6D5832CCADD`, rows 863, identical old and new.
- **Native paired once (slice 14 runner -> slice 15 runner, 13
  alternating pairs, 60 frames).** Single-thread total 23.3915
  (p10-p90 22.4308-25.6613) -> 23.5617 (21.7079-25.8952), move +0.170,
  pair-delta -0.008, 7/13; shade 10.8922 -> 10.7658 (-0.126, pair-delta
  -0.246, 7/13); kernel 5.6574 -> 5.6826 (+0.025, pair-delta -0.025,
  8/13). Multi-thread total 8.0632 (7.4996-8.9433) -> 8.1330
  (7.4275-8.5606), move +0.070, pair-delta +0.172, 6/13; kernel 1.7820
  -> 1.7252 (-0.057, 10/13); shade 3.5545 -> 3.4449 (-0.110, 5/13).
  Machine load stayed noisy.
- **Proof and gates.** State 90/90 + 9/9, fp rules PASS, cargo 578 pass
  2 ignored, out_arena PASS, build_engine (wasm + runner), render_gate
  --strict ALL GREEN, S3 mosaic PASS, regenerate check PASS, wasm_diff
  ALL GREEN (31 checks, 21 carts, 630 samples + movie), wasm_fresh ALL
  GREEN after commit. PPM frame 59 byte-identical to slice 14; frame-59
  corrupt diffs shading 67039, blob 42374, shadow 186030, ident 153443,
  bucket 7257, bloom 0. Mesh arm, pins and gate text untouched.
- **Next.** Web wasm is about 37-38 ms per frame in Node. The box arm and
  lane loop are still the main cost; next look for structural cuts in the
  box winner trace or the remaining shade lane work, and recheck native
  when load allows.

## Run 2026-12-17 — Sanad part 2, slice 14 (blob entry layout + packed links)

- **Kept: one structural cut in the largest measured sub-stage.** The blob
  shadow cell list now stores each node's eight body fields in one
  `BlobBody` struct (`blob_ent`) instead of eight parallel arrays, and
  packs the body row and next-node link into one `u32` (`blink_pack`).
  One node step loads one 32-byte entry and one link word instead of
  eight field arrays plus two link arrays. Output and body order are
  unchanged.
- **Rejected on measurement.** Removing the box `bid` array with a `bri`
  sentinel: +0.706 pair-delta (4/51); replacing `box_pending` with a
  `bv = -1` sentinel: +0.716 (14/51); texture 64-bit paired texel loads:
  +0.312 (11/51), separate-process p10 +3.183 (2/7); box lane range from
  `row_bx0/bx1`: +1.354 (11/51); fusing the box shadow query into the
  shade loop: separate-process p10 +0.666 (2/11), despite a noisy
  in-process run at -0.784 (129/201).
- **Profile of the current wasm build (skip-variant separate-process p10,
  7 pairs).** Box arm is still about 31 ms of the 37 ms frame; the lane
  loop body is about 14 ms, shadows about 3.6 ms, mesh about 0.8 ms.
  Inside the box arm, blob shadows cost about 2.1 ms (no_blob -2.102,
  7/7), texture sampling about 1.2 ms (no_tex -1.179, 6/7), and fog about
  1.0 ms (no_fog -0.965, 7/7); box shadow query (+0.298), soft shadow
  (-0.145) and GGX (+0.184) are inside the noise on this machine.
- **Wasm result (in-process alternating two-module pairs, 201 pairs,
  512x384 frame 59, same cart).** Old wasm total **41.282 ms** (p10-p90
  37.335-53.365) -> new **39.130 ms** (36.092-52.472), move **-2.152 ms**,
  pair-delta median **-1.329**, **153/201 pairs faster**. Separate-process
  runs were noisy and mixed: p10 15 pairs old 36.978 (35.638-40.357) ->
  new 38.366 (35.418-38.932), move +1.388, pair-delta -0.210, 9/15;
  median 7 pairs old 38.047 (36.138-38.840) -> new 36.709
  (35.839-40.616), move -1.338, pair-delta +0.452, 3/7. Output FNV
  `0AF8F6D5832CCADD`, rows 863, identical old and new.
- **Native paired once (slice 13 runner -> slice 14 runner, 13
  alternating pairs, 60 frames).** Single-thread total 22.0846
  (p10-p90 19.7727-24.4229) -> 21.8592 (19.6754-24.5468), move -0.225,
  pair-delta -0.330, 8/13; kernel 5.6082 -> 5.2874 (-0.321, pair-delta
  -0.433, 11/13); shade 10.0059 -> 10.0211 (+0.015, 7/13). Multi-thread
  total 7.6044 (7.0327-8.1680) -> 7.4360 (6.7816-8.1460), move -0.168,
  pair-delta -0.062, 8/13; kernel 1.6157 -> 1.5660 (-0.050, 8/13).
- **Proof and gates.** State 90/90 + 9/9, fp rules PASS, cargo 578 pass
  2 ignored, out_arena PASS, build_engine (wasm + runner), render_gate
  --strict ALL GREEN, S3 mosaic PASS, regenerate check PASS, wasm_diff
  ALL GREEN (31 checks, 21 carts, 630 samples + movie), wasm_fresh ALL
  GREEN after commit. PPM frame 59 byte-identical to slice 13; frame-59
  corrupt diffs shading 67039, blob 42374, shadow 186030, ident 153443,
  bucket 7257, bloom 0. Mesh arm, pins and gate text untouched.
- **Next.** Web wasm is about 39 ms per frame in Node. The box arm and
  lane loop are still the main cost; next look for a structural cut in
  the shade lane loop or the remaining box arm work, and recheck native
  if load allows.

## Run 2026-12-17 — Sanad part 2, slice 13 (scalar shadow slow loop + box shadow scan)

- **Kept: two wasm cuts.** (1) In `shadowVisS3`, the wasm tap coordinates
  (`xs`/`ys`) are computed once before the map-bounds branch; the slow
  border branch reuses them instead of reloading `sh_offx`/`sh_offy`, and
  its eight taps are unrolled with `inline for`. (2) The wasm box kernel
  shadow query no longer runs the `any_box` pre-scan over all eight lanes;
  it always scans the eight lanes once and applies the query only to
  `box_pending` lanes.
- **Wasm result (separate alternating Node processes, 21 pairs, 15 calls
  per process median, 512x384 frame 59, same cart).** Old wasm total
  **37.640 ms** (p10-p90 36.595-46.894) -> new **37.409 ms** (p10-p90
  36.542-40.598), move **-0.231 ms**, pair-delta median **-1.160**,
  **14/21 pairs faster**. An earlier 21-pair run gave 39.864 (36.986-
  45.408) -> 38.793 (36.798-45.557), move -1.070, pair-delta -1.471,
  12/21 faster. In-process two-module runs were unstable on this noisy
  machine, so the separate-process method is the reported one. Output FNV
  `0AF8F6D5832CCADD`, rows 863, identical old and new.
- **Rejected on measurement.** Row-level slab precompute
  (`localBoxTraceScalarPre`): +0.305 pair-delta (10/51); moving the
  normal load into the winner: +0.109 (17/51); fusing the box shadow
  query into the shade loop: +0.073 (22/51), with `hp` reuse +0.589
  (10/51); texture level-0 specialisation: neutral 0.000 (12/25); direct
  `rt` axis offsets: +1.736 (7/51); removing box `bn` stores: +0.517
  (5/25); slab-array precompute: +1.568 (5/25).
- **Proof and gates.** State 90/90 + 9/9, fp rules PASS, cargo 578 pass
  2 ignored, out_arena PASS, build_engine (wasm + runner), render_gate
  --strict ALL GREEN, S3 mosaic PASS, regenerate check PASS, wasm_diff
  ALL GREEN (31 checks, 21 carts, 630 samples + movie), wasm_fresh ALL
  GREEN after commit. PPM frame 59 and six corrupt proof PPMs are
  byte-identical to slice 12; frame-59 corrupt diffs shading 67039, blob
  42374, shadow 186030, ident 153443, bucket 7257, bloom 0 (bloom caught
  at earlier frames). Mesh arm, pins and gate text untouched.
- **Next.** Web wasm is about 37-38 ms per frame in Node. The box arm and
  the shade lane loop are still the main cost; next look for one
  structural cut in the box winner lane loop and the texture sample path,
  and recheck native if load allows.

## Run 2026-12-17 — Sanad part 2, slice 12 (box winner rows + shadow offsets + sun cache)

- **Kept: six wasm-effect cuts.** (1) The wasm scalar box branch no longer
  stores `bc`/`bk`; the shade loop reads `rows[bri[l2]].rgba` and `.kind`
  through one row pointer. (2) Glyph rows precompute their screen rects
  (`row_bx0/bx1/by0/by1`) in `buildRowScreen`, and the row cull reuses them
  instead of loading `cx/cy/cz` and multiplying. (3) `shadowVisS3` wasm
  fast taps compute the eight offsets from `rt`/`rtd` instead of loading
  `sh_offx`/`sh_offy` arrays. (4) `sun_dir_cache` starts with the exact
  f32 sun direction and `sun_dir_ready = true`, so the lazy-init branch
  folds away. (5) `s3_frame` and `shadows and sh_ready` are hoisted to
  locals before the lane loop.
- **Wasm result (25 alternating paired calls, 512x384 frame 59, Node,
  same cart).** Old wasm total **39.978 ms** (p10-p90 39.550-48.601) ->
  new **39.029 ms** (p10-p90 38.235-47.751), move **-0.949 ms (-2.4%)**,
  pair-delta median -1.289, **22/25 pairs faster**. An earlier 25-pair run
  in a quieter window gave 38.575 -> 37.093 ms (-1.482, 23/25); an earlier
  combined run gave 40.946 -> 37.649 ms (-3.297, 20/25). Output FNV
  `0AF8F6D5832CCADD`, rows 863, identical old and new.
- **Rejected on measurement (wasm).** Row-box-fast bool array: +1.845
  (1/25); removing the `sh_ready` guard inside `shadowVisS3`: +0.433
  dmed (8/25); merging the sky/glyph branches produced an identical
  binary (compiler already did it).
- **Native paired measurement once (slice 9 runner -> slice 12 runner,
  13 alternating pairs, 60 frames, 4 CPUs).** Single-thread total
  21.7871 (p10-p90 20.0177-23.1919) -> 21.3319 (19.2158-23.1981), move
  -0.455, pair-delta -0.281, 9/13; kernel 5.4654 -> 5.0760 (-0.389,
  11/13); shade 9.9463 -> 10.0259 (+0.080, 6/13). Multi-thread total
  6.8472 (6.1310-7.2485) -> 6.2302 (5.8891-7.3336), move -0.617,
  pair-delta -0.452, 9/13; kernel 1.5610 -> 1.3338 (-0.227, 11/13);
  shade 3.0072 -> 2.7934 (-0.214, 9/13). Machine timing stayed bursty.
- **Proof and gates.** State 90/90 + 9/9, fp rules PASS, cargo 578 pass
  2 ignored, out_arena PASS, build_engine (wasm + runner), render_gate
  --strict ALL GREEN, S3 mosaic PASS, regenerate check PASS, wasm_diff
  ALL GREEN (31 checks, 21 carts, 630 samples + movie), wasm_fresh ALL
  GREEN after commit. PPM frame 59 and six corrupt proof PPMs are
  byte-identical to slice 11; frame-59 corrupt diffs shading 67039, blob
  42374, shadow 186030, ident 153443, bucket 7257, bloom 0 (bloom caught
  at frames 0/30). Mesh arm, pins and gate text untouched.
- **Next.** Web wasm is about 39 ms per frame in Node. The lane loop and
  box winner trace are still the largest stages; next look at box shadow
  query and texture sample arithmetic, and the remaining scalar shadow
  slow path.

## Run 2026-12-17 — Sanad part 2, slice 11 (glyph bucketing + scalar shadow/tone)

- **Kept: glyph rows in the group buckets.** Glyph rows (kind 6) used to be
  always-tested in every group (15 HUD rows x 24,576 groups). They now get
  their exact cell rect as a screen box and go into the same row buckets;
  the exact glyph cell test still runs, and row order is unchanged. Also
  added the `n_always == 0` fast row pick, scalar wasm shadow taps in
  `shadowVisS3` (unrolled fast path, scalar slow path, offset arrays),
  simplified `localBoxTraceScalar` final test and zero-axis early return,
  and removed redundant `@floor` in `transferByte` and `@max(...,0)` in
  `aces` (both inputs are non-negative).
- **Wasm result (25 alternating paired calls, 512x384 frame 59, Node,
  same cart).** Old wasm total **43.303 ms** (p10-p90 39.759-58.119) ->
  new **40.754 ms** (p10-p90 37.357-55.697), move **-2.549 ms (-5.9%)**,
  pair-delta median -2.861, **22/25 pairs faster**. An earlier 25-pair run
  gave 44.628 -> 40.891 ms (-3.738, 24/25). Output FNV
  `0AF8F6D5832CCADD`, rows 863, identical old and new.
- **Rejected on measurement (wasm).** Per-lane row bbox cull: +2.70 (0/13);
  removing `any_hit`: +0.42 to +1.44 (1-3/13); removing `row_dead` check:
  +0.42 (0/13); branchless slab: +1.32 (0/13); slow shadow unroll: +0.62
  (4/13); lane field hoist: +0.71 (0/13 quiet rerun); texture blend
  unroll: +0.09 (3/13); skipping `row_cull` when `n_always == 0`: +1.44
  (4/25); local group counters: neutral +0.02 (11/25). Several hoists
  produced identical binaries (compiler already did them).
- **Proof and gates.** State 90/90 + 9/9, fp rules PASS, cargo 578 pass
  2 ignored, out_arena PASS, build_engine (wasm + runner), render_gate
  --strict ALL GREEN, S3 mosaic PASS, regenerate check PASS, wasm_diff
  ALL GREEN (31 checks, 21 carts, 630 samples + movie), wasm_fresh ALL
  GREEN after commit. PPM frame 59 and six corrupt proof PPMs are
  byte-identical to slice 10; diffs at frames 0/30/59 shading
  2612/3835/67039, blob 74/1689/42374, shadow 175557/174261/186030, ident
  216918/218258/153443, bucket 7425/7419/7257, bloom 362/366/0. Mesh arm,
  pins and gate text untouched. Native timing not measured this slice.
- **Next.** Web wasm is about 40.8 ms per frame in Node. Box trace/winner
  still holds most of it; next look at scalar box trace arithmetic and
  the remaining shade texture/shadow loops. Recheck native when load is
  stable.

## Run 2026-12-17 — Sanad part 2, slice 10 (wasm scalar shade + fused tone)

- **Kept: three wasm-only exact changes.** (1) Scalarise the kernel shadow
  query precompute (position, map coordinates, projection) in the fast
  box branch instead of building 8-lane vectors; same strict order. (2)
  Fuse the fog + ACES + transfer write into the main lane loop on wasm
  when `bench_skip_shade == -1`, so the second tone pass and its arrays
  are skipped. (3) Fuse the same write into the empty-sky-group bloom
  loop, removing its second tone pass.
- **Wasm result (13 alternating paired calls, 512x384 frame 59, Node,
  same cart).** Old wasm total **42.259 ms** (p10-p90 41.189-48.419) ->
  new **40.979 ms** (p10-p90 39.762-46.724), move **-1.280 ms (-3.0%)**,
  pair-delta median -1.437, 12/13 pairs faster. Output FNV
  `0AF8F6D5832CCADD`, rows 863, identical old and new.
- **Rejected on measurement (wasm).** Row sky-colour cache: pair delta
  -0.09 (4/7); deferred box winner stores: +0.24 (3/7); early slab
  exits: +0.50 (0/7); scalar ray setup: +0.64 (2/7); undefined local
  init made no code change. All dropped.
- **Native inline rerun (quiet load window, still bursty).** 9
  alternating single-thread runs slice 8 -> slice 9 runner: total
  20.8591 (spread 4.442) -> 21.8413 (spread 5.554), pair delta +0.321,
  3/9 faster; shade 9.4832 -> 9.9782 (pair delta +0.129, 3/9); kernel
  5.1433 -> 5.6056 (pair delta +0.166, 0/9). An identical-binary control
  run showed a -0.691 ms total pair-delta bias (4/7), larger than these
  differences, so the inline helper gain on native is **not confirmed**.
  Slice 10 native code path is unchanged (wasm-only `comptime` branches).
- **Proof and gates.** State 90/90 + 9/9, fp rules PASS, cargo 578 pass
  2 ignored, out_arena PASS, build_engine (wasm + runner), render_gate
  --strict ALL GREEN, S3 mosaic PASS, regenerate check PASS, wasm_diff
  ALL GREEN (31 checks, 21 carts, 630 samples + movie), wasm_fresh ALL
  GREEN after commit. PPM frame 59 and six corrupt proof PPMs are
  byte-identical to slice 9; diffs at frames 0/30/59 shading
  2612/3835/67039, blob 74/1689/42374, shadow 175557/174261/186030, ident
  216918/218258/153443, bucket 7425/7419/7257, bloom 362/366/0. Mesh arm,
  pins and gate text untouched.
- **Next.** Web wasm is about 41.0 ms per frame in Node. Box trace/winner
  still holds most of it; next look at scalar box trace arithmetic/cull
  work and shade texture/shadow loops on wasm. Native single is about
  20.9 ms on the quieter baseline runs; recheck the inline change when
  the machine load is stable.

## Run 2026-12-17 — Sanad part 2, slice 9 (wasm scalar box fast path + hot inline)

- **Wasm profile on the 47.9 ms frame (temporary build ablations).** Base
  total 46.3 ms. Skipping the fast box arm dropped it to 8.7 ms (box arm
  37.5 ms, including the hit shade it triggers); skipping the nonempty
  shade block dropped it to 31.9 ms (shade ~14.5 ms). The box trace and
  winner path was the largest wasm stage on wasm itself.
- **Kept: wasm-only scalar box fast path.** Added `localBoxTraceScalar`
  (same strict slab operations and order) and a wasm-only per-lane loop
  in the identity-rotor fast box branch. It skips dead lanes with the
  cone test, uses scalar ray arrays, and keeps the same winner updates.
  Also marked hot small helpers `inline`: `sunDir`, `albTab`, `aces`,
  `transferByte`.
- **Wasm result (paired A/B, 512x384 frame 59, Node, same cart, 7
  alternating pairs).** Old wasm total **46.085 ms** (median; p10-p90
  45.462-46.398) -> new **41.583 ms** (p10-p90 40.839-41.963), move
  **-4.503 ms (-9.8%)**, pair-delta median -4.435, all 7 pairs faster.
  Output FNV `0AF8F6D5832CCADD`, rows=863, identical. The wasm binary grew
  to 771899 bytes.
- **Rejected on measurement.** Wasm scalar shadow taps: +0.55 ms pair
  delta (0/7 faster), reverted. Unchecked shadow-depth pointers saved
  nothing native in one run and regressed in a 9-pair run (+0.80 ms pair
  delta, 3/9 faster), reverted. Raw row pointers in the group loop
  regressed native (+1.26 ms pair delta, 2/7 faster), reverted.
- **Native result (9 alternating single-thread runs, 60 frames, seed 7,
  `--bench-render`, noisy machine).** Total 22.4125 ms (spread 6.764) ->
  22.1709 ms (spread 5.799), pair delta -0.240, 6/9 faster; shade
  10.4464 (spread 2.815) -> 10.0825 (spread 2.563), pair delta -0.243,
  6/9 faster; kernel 5.4534 (spread 1.301) -> 5.5720 (spread 1.580),
  pair delta +0.162, 3/9 faster (noise). The forced inline helpers gave
  the small native shade gain; calls unchanged.
- **Proof and gates.** State 90/90 + 9/9, fp rules PASS, cargo 578 pass
  2 ignored, out_arena PASS, build_engine (wasm + runner), render_gate
  --strict ALL GREEN, S3 mosaic PASS, regenerate check PASS, wasm_diff
  ALL GREEN (31 checks, 21 carts, 630 samples + movie), wasm_fresh ALL
  GREEN after commit. PPM frame 59 and all six corrupt proof PPMs are
  byte-identical to slice 8; diffs at frames 0/30/59 unchanged: shading
  2612/3835/67039, blob 74/1689/42374, shadow 175557/174261/186030, ident
  216918/218258/153443, bucket 7425/7419/7257, bloom 362/366/0. Mesh
  arm, pins and gate text untouched.
- **Next.** Web wasm is about 41.6 ms per frame in Node. The box arm is
  still the largest stage; next try more exact scalar work in the box
  kernel/winner and the shade bloom/tone path on wasm. Native single is
  around 22 ms on the noisy machine (shade ~10.1, kernel ~5.6).

## Run 2026-12-17 — Sanad part 2, slice 8 (wasm scalar tone on non-SIMD)

- **Target rejects.** The wasm SIMD build flag gave the largest steady-state
  wasm win (about 10 ms, 5/5 pairs), but `scripts/test_wasm_fresh.sh`
  hardcodes the non-SIMD ReleaseSmall command; gate text edits are forbidden,
  so the flag and build-script change were dropped. Native box winner
  simplification moved wasm -0.44 ms (5/5) but native single shade +0.24 ms
  and was reverted. Scalar box trace, full scalar box path, and wasm scalar
  ray setup showed no repeatable win and were dropped.
- **Found the remaining wasm shade cost.** The wasm target has no SIMD, so
  the `Vec4f` ACES tone and transfer helpers in the lane pass, bloom helper,
  and sky paths were scalarized with spill overhead. Added a wasm-only
  scalar tone/transfer path (`comptime` `is_wasm` branch) with the same ACES
  formula and transfer function. Native keeps the vector path unchanged.
- **Wasm result (5 alternating paired calls, `lila_turbo_frame` 512x384,
  frame 59, Node, same cart).** Old wasm total **51.422 ms** (spread 0.109)
  -> new **47.942 ms** (spread 0.102), move **-3.480 ms (-6.8%)**,
  pair-delta median -3.483, all 5 pairs faster. Output FNV
  `0AF8F6D5832CCADD`, rows=863, identical old and new.
- **Native result (5 alternating runs, 60 frames, seed 7, `--threads 1`,
  `--bench-render`).** Total 19.5182 ms (spread 2.684) -> 19.5450 ms
  (spread 2.594), move +0.027; shade 9.0133 (spread 1.289) -> 8.9901
  (spread 1.197), move -0.023; kernel 4.8132 (spread 0.643) -> 4.8199
  (spread 0.629), move +0.007. Counts unchanged (kernel calls 776760,
  shade calls 1474560). No native change within noise.
- **Proof and gates.** State 90/90 + 9/9, fp rules PASS, cargo 578 pass
  2 ignored, out_arena PASS, build_engine (wasm + runner), render_gate
  --strict ALL GREEN, S3 mosaic PASS (sabotage shadow/HUD/audio caught),
  regenerate check PASS, wasm_diff ALL GREEN (31 checks, 21 carts, 630
  samples + movie), wasm_fresh ALL GREEN after commit. PPM frame 59
  identical; six corrupt PPM diffs at frames 0/30/59: shading
  2612/3835/67039, blob 74/1689/42374, shadow 175557/174261/186030,
  ident 216918/218258/153443, bucket 7425/7419/7257, bloom 362/366/0.
  Mesh arm, pins and gate text untouched.
- **Next.** Web wasm is about 47.9 ms per frame in Node. The box kernel
  and winner/shade work still dominate wasm; the next target is reducing
  exact box trace and shade work on wasm without changing output. Native
  single stays around 19.5 ms (shade 9.0, kernel 4.8).

## Run 2026-12-17 — Sanad part 2, slice 7 (wasm atlas fast path)

- **Native shade and ray setup targets rejected on measurement.** A
  per-row sky table, a bucket prefilter and an unrolled texture blend gave
  no repeatable native win (row table single 21.43 -> 21.36 ms, multi
  shade +0.28 ms; prefilter and blend unroll regressed), so all three were
  dropped. Native ray setup was not changed.
- **Found the real web single-thread shade cost.** On wasm every OutArena
  section was a chain of 64 KiB slabs, so the atlas was not contiguous.
  `texatlas.ensure()` kept `atlas_ptr` null on wasm and every texture
  sample fell back to the generic path, walking the slab chain for every
  texel byte. Fixed by allocating `.atlas` as one contiguous block on
  wasm (like `.stream`) and always publishing `atlas_ptr`; the fast RGB
  sampler now uses raw texel loads on the web path. Exact same pixels.
- **Wasm result (5 alternating paired calls, `lila_turbo_frame` 512x384
  after 60 frames, Node, same cart).** Old wasm total **113.644 ms**
  (spread 0.330) -> new **49.174 ms** (spread 0.246), move **-64.470 ms
  (-56.7%)**, pair-delta median -64.489, all 5 pairs faster. A second
  session: 112.541 -> 48.724 ms, move -63.817, 5/5 faster. Output FNV
  `0AF8F6D5832CCADD`, rows=863, identical in old and new wasm.
- **Native result.** Native code path does not change: single total
  20.622 -> 20.667 ms (move +0.045, noise), pair-delta +0.045; multi
  total 6.0078 -> 5.7681 ms (pair-delta -0.020, mixed), shade 2.6793 ->
  2.6019 (pair-delta -0.042). No native regression.
- **Proof and gates.** State 90/90 + 9/9, fp rules PASS, cargo 578 pass
  2 ignored, build_engine (wasm + runner), render_gate --strict ALL GREEN,
  S3 mosaic PASS, regenerate check PASS, and `test_out_arena.sh` PASS
  (slabs test still green; wasm atlas for atlas). PPM frame 59 identical.
  Corrupt PPM diffs frames 0/30/59 unchanged: shading 1920/2138/25322,
  blob 74/729/15276, shadow 58519/58087/62010, ident 72467/72937/51178,
  bucket 2475/2473/2419, bloom 122/123/0. Mesh arm, pins and gate text
  untouched.
- **Next.** Web path still spends about 49 ms per frame in Node wasm.
  Look at the remaining wasm shade and kernel paths: shadow map loops,
  tone/transfer, and the box/shadow kernel. Native single remains around
  20.7 ms; its shade is 9.5 ms and kernel 5.1 ms.

## Run 2026-12-17 — Sanad part 2, slice 6 (empty-group fast path) + slice 5 cleanup

- **Slice 5 cleanup.** Quiet paired A/B of the slice 5 steps dropped the
  16-bit vector texture blend (`7c4573f`): multi shade 3.562 -> 3.654 ms
  (+0.254 pair median), single shade +0.072 ms (neutral). Kept the exact
  scalar raw-word blend with the fast RGB leaf. The soft-shadow precompute
  step measured a single-thread win (total 26.163 -> 25.398, pair delta
  -1.429) and the sky fast path measured shade -0.585 single, so both stay.
  The slice 5 quiet rerun against slice 4 was still noisy; no clear total
  win was claimed for slice 5.
- **Slice 6 target.** Fixed setup and group setup: about 3.45 ms single
  and 1.27 ms aggregate; most of that cost was ray construction and array
  setup even for groups whose row bucket is empty.
- **Slice 6 change.** `renderEmptySkyGroup`: a group with an empty row
  bucket and no always-tested rows cannot hit any row. Skip ray setup,
  array init and the kernel completely; shade bloom plus sky directly,
  and when no bloom point can reach the group, tone-map RGB once and store
  it for all lanes. Added an `any_box` guard before the batched kernel
  shadow query. Removed the slice 5 vector texture blend loser (`7c4573f`).
- **Slice 6 result (quiet paired A/B, 5 alternating runs, 60 frames, seed
  7, `--no-audio --bench-render`).** Multi total baseline `ef508df`:
  **8.1368 ms** (spread 0.3523) -> new **6.5085 ms** (spread 2.6320),
  move **-1.6283 ms**, pair-delta median -1.5495, all 5 pairs faster.
  Kernel 1.9704 -> 1.4154, shade 3.2549 -> 2.8404, shadow 0.3793 ->
  0.3347. Single-thread total 24.8167 ms (spread 2.7356) -> **20.9649 ms**
  (spread 2.3977), move **-3.8518 ms (-15.5%)**, pair-delta median -4.0350,
  all 5 pairs faster; kernel 6.8760 -> 5.1739, shade 10.0868 -> 9.6218,
  shadow 0.3029 -> 0.3043. An 8-pair confirmation gave multi 8.5794 ->
  7.9535 (pair delta -0.8342, 7/8 faster) and single 23.8498 -> 22.1897
  (-3.372, 7/8 faster).
- **Proof.** State hashes seed 7 `0xE7F857E50E12E8EC`, seed 8
  `0xF714938A9222249C`; PPM frame 59 identical seed 7/8. Corrupt PPM
  diffs frames 0/30/59 unchanged: shading 1920/2138/25322, blob grid
  74/729/15276, shadow 58519/58087/62010, ident rotor 72467/72937/51178,
  bucket 2475/2473/2419, bloom tiles 122/123/0. All gates green:
  build_engine (wasm + runner), cargo 383+195 = 578 pass (2 ignored),
  state 90/90 + 9/9, fp PASS, render_gate --strict ALL GREEN, S3 gate
  PASS, regenerate check PASS. Mesh arm untouched; no pins or gate text
  changed.
- **Next.** Empty-group skip cut lane groups from 1,474,560 to 776,760
  over the run. Remaining single-thread cost is shade 9.62 ms and kernel
  5.17 ms; target shade's remaining tone/texture/soft-shadow work and the
  non-empty group ray setup next.

## Run 2026-12-17 — Sanad part 2, slice 4 (shade vectors, pool, single-thread) + slice 5

- **Slice 5 target.** After slice 4 `95317fe`: direct/GGX branch-light path,
  sequential shadow build for wasm/single, fixed bucket/shadow setup overlap.
- **Slice 5 change.** Kept bit-identical micro-cuts in both hot paths:
  per-row cone/normal precompute and lazy `cone_inv_r`; scalar rsqrt helper;
  `shadowVisS3` precomputed per-frame tap offsets, vector interior and vector
  border index path; texture raw-word blend with 16-bit vector lanes,
  RGB-only repeat sample, fast unchecked RGB leaf and exponent-only ground
  LOD; per-entry blob SoA plus packed generation/head cell stamp; kernel
  box hit mask and batch kernel shadow query; sky-only group fast path
  (one RGB tone-map per group, including a conservative bloom-reach test);
  literal group array init; overlap of shadow workers with bloom/blob/row
  screen/bucket setup; hoisted shadow loop values.
- **Rejected on measurement.** Direct/GGX branch-light as a new path:
  skip-6 measurement is inside noise and the earlier full vector form slowed
  single-thread shade (10.47 -> 11.34 ms); the existing rough>0 branch stays.
  Sequential shadow build rewrite: the loop hoists are bit-identical but the
  single-thread shadow stage moved only 0.3151 -> 0.3193 ms (within spread),
  so no combine-pass rewrite was kept. Extra overlap: shadow stage span now
  includes overlapped bucket setup (0.2335 -> 0.3609 ms multi) and total wall
  did not show a separate win.
- **Slice 5 measurement.** Final paired alternating-order runs (60 frames,
  seed 7, `--no-audio --bench-render`; 12 multi pairs, 8 single pairs):
  multi total base median **8.5045 ms** (spread 2.5072) -> new **7.8420 ms**
  (spread 2.0006), median move -0.6625 ms, paired-delta median -0.0557 ms;
  kernel 2.0041 -> 1.9387, shade 3.3766 -> 3.1400. Single total 25.3931
  (spread 3.9324) -> 25.4038 (spread 6.5620), paired-delta median -0.0807;
  shade 10.4259 -> 10.3204, kernel 7.1223 -> 7.0238. Direct same-session A/B
  of the sky-fast-path step gave single total 26.047 -> 24.503 ms and shade
  10.430 -> 9.843 ms (median pair delta -1.482 / -0.534 ms). The final
  total move does **not** beat slice 4's quiet spread 0.8360 ms; report this
  as marginal, not an accepted win.
- **Proof.** State hashes seed 7 `0xE7F857E50E12E8EC`, seed 8
  `0xF714938A9222249C` (no-audio, parallel = single); PPM frame 59 identical
  for seeds 7 and 8. Corrupt PPM diffs vs base on frames 0/30/59:
  shading 1920/2138/25322, blob grid 74/729/15276, shadow
  58519/58087/62010, ident rotor 72467/72937/51178, bucket 2475/2473/2419,
  bloom tiles 122/123/0. All gates green: build_engine (wasm + runner),
  cargo test 383+195 = 578 pass (2 ignored), state 90/90 + 9/9, fp PASS,
  render_gate --strict ALL GREEN, S3 gate PASS, regenerate check PASS.
  Mesh arm untouched; no pins or gate text changed.

- **Target.** Slice 3 `dfadfff`: total 10.79 ms paired (shade 4.55 ms),
  single-thread 27.97 ms. Attack shade with 4-lane vector tone/fog and
  texture/shadow inner cuts, add a persistent worker pool for fixed setup
  where it measures as a win, and push the single-thread/wasm path.
- **Change.** 4-lane vector ACES/transfer and fog in the shade post loop;
  `shadowVisS3` hoisted axis reads and skips soft taps when the kernel
  visibility is already zero; texture repeat sampling uses shift-only
  coordinate math, shared `blendRepeat4` and an inline ready check. Blob
  grid switches from prefix-sum arrays to generation-stamped per-cell
  linked lists (`BLOB_CELL=1.0`, `BLOB_N=512`, `BLOB_MAXENT=60000`,
  `BLOB_EMPTY`) with exact body order, layout-of-arrays body data and a
  conservative ellipse/cell reject before the exact divides. Identity-rotor
  box normals are decoded once per row into `row_box_nrm` instead of every
  kernel call. A persistent futex worker pool replaces per-frame thread
  spawns: render jobs reuse the pool, and native multi-thread frames build
  both shadow maps in bands through one pool barrier (wasm/threads=1 keep
  the sequential path). Rejected after measurement: shadow offsets
  precompute (slower single), shared-floor shadowVis rewrite (slower
  both), 4-lane vector direct/GGX shading (slower single-thread shade
  10.47 -> 11.34 ms), lazy cone `inv_r` + RGB-only texture blend (no
  verified win).
- **Result (paired A/B, 5 alternating-order runs each, 60 frames, seed 7,
  `--no-audio --bench-render`).** Baseline `dfadfff`: total median
  **14.4358 ms** (11.4749..16.2359, spread 4.7610), kernel 2.9571, shade
  5.2382, shadow 0.3431. New: total median **10.8853 ms**
  (9.5764..12.6110, spread 3.0346), kernel 2.5607, shade 3.9941, shadow
  0.3479. Delta **-3.5505 ms (-24.6%)**, larger than slice 3's 2.0354 ms
  spread. A quieter adjacent paired session gave 9.8368 (spread 0.3037) ->
  7.8941 (spread 0.8360), -1.9427 ms, with shadow 0.3196 -> 0.1981 ms.
  Single-thread (`--threads 1`, 5 paired runs): baseline 29.7982 ms
  (28.3151..33.8317, spread 5.5166) -> new 27.8785 ms
  (26.3752..29.7887, spread 3.4135), **-1.9197 ms (-6.4%)**; kernel
  7.6871 -> 7.4973, shade 13.5196 -> 11.4146 (-15.6%). Parallel and
  single-thread runs produce identical state hashes on seeds 7 and 8.
- **Proof.** S3 gate PASS: seed7 `0x0B6BC0DFAF30037E` twice, seed8
  `0x8C7659DD0472C8BE`, preview and audio pins unchanged; four S3 sabotage
  legs landed and caught. Final PPM diff vs base on frames 0/30/59, all
  CORRUPT lines present: shading 1920/2138/25322 px, blob grid
  74/729/15276, shadow 58519/58087/62010, ident rotor 72467/72937/51178,
  bucket 2475/2473/2419, bloom tiles 122/123/0.
- **Gates.** `build_engine.sh` rebuilt `runtime/runner`, `runtime/wasm.wasm`,
  `web/lila.wasm` (wasm compiles the pool path out); `cargo test --release`
  383+195 = 578 passed, 0 failed, 2 ignored; `test_state_gate.sh` 90/90 +
  9/9; `test_fp_rules.sh` PASS; `render_gate.sh --strict` ALL GREEN;
  `test_turbo_rush_mosaic.sh` PASS; `regenerate_turbo_render.sh --check`
  PASS (2659 lines). Mesh arm untouched; no pins or gates re-recorded.
- **Next:** shade is now 3.99 ms wall (11.41 ms single); target remaining
  shade direct/GGX on a branch-light path that does not pessimize single
  thread, sequential shadow build for wasm/single (0.37 ms), and fixed
  bucket/shadow setup overlap.

## Run 2026-12-17 — Sanad part 2, slice 3 (kernel + shade + fixed setup)

- **Target.** After slice 2, kernel 3.61 ms wall and shade 6.51 ms wall
  (paired same-load baseline); single-thread total 39.40 ms. Fixed setup
  (shadow build 0.34 ms, buckets 0.19 ms, blob grid 0.15 ms) runs outside
  the render workers.
- **Change.** Kernel box rows with an identity rotor use a local vector
  slab solve with scalar origin, fast rsqrt/cone-alive guard and deferred
  local kernel shadow visibility (no generated box call); `shadowVisS3` is
  inlined and unrolled with a no-bounds interior path; column rays are
  precomputed and 8-lane normalized; lane pixel setup skips non-text
  frames; ACES/transfer use vector4; texture LOD uses a bit-exponent fast
  path and `sampleBilinearRepeat` has a 32-bit repeat fast path with
  unaligned byte-swapped texel loads. Blob grid is frame-fitted with a
  256x256 2-unit grid, union-bbox reject, conservative pre-divide reject,
  compact `BlobBody`; group rects are cached for the bucket pass; kernel
  shadow map clear uses `@memset`. Group setup runs inside the parallel
  render workers. A parallel shadow-map build split into bands was measured
  and dropped: thread spawn cost made shadow 0.74 ms vs 0.35 ms sequential.
- **Result (paired A/B, 5 alternating runs each, 60 frames, seed 7,
  `--no-audio --bench-render`).** Baseline `2b218ad`: total median
  **13.9214 ms** (13.6375..18.0682, spread 4.4307), kernel 3.6061, shade
  6.5109. New: total median **10.7858 ms** (9.7351..11.7705, spread
  2.0354), kernel 2.2836, shade 4.5524. Delta **-3.1356 ms (-22.5%)**,
  larger than slice 2's 2.6333 ms spread. Unpaired final 5-run sample under
  heavier load: median 11.9355 ms (10.2795..12.4444, spread 2.1649) vs
  slice 2's 12.3659 ms; paired A/B is the load-controlled comparison.
  Single-thread (`--threads 1`, 3 paired runs): baseline 39.4034 ms
  (37.7295..39.8140, spread 2.0845) -> new 27.9680 ms
  (27.2176..29.1815, spread 1.9639), **-11.4354 ms (-29.0%, 1.41x)**;
  kernel 11.4082 -> 7.4245, shade 19.3637 -> 12.4479.
- **Proof.** S3 gate PASS: seed7 `0x0B6BC0DFAF30037E` twice, seed8
  `0x8C7659DD0472C8BE`, preview and audio pins unchanged; four S3 sabotage
  legs printed `landed` and failed their check. Final PPM diff on frames
  0/30/59 vs base, all CORRUPT lines present: `--corrupt-shading`
  1920/2138/25322 px, `--corrupt-blob-grid` 412/917/15339,
  `--corrupt-shadow` 58519/58087/62010, `--corrupt-ident-rotor`
  72467/72937/51178, `--corrupt-bucket` 2475/2473/2419,
  `--corrupt-bloom-tiles` 122/123/0.
- **Gates.** `build_engine.sh` rebuilt `runtime/runner`, `runtime/wasm.wasm`,
  `web/lila.wasm`; `cargo test --release` 383+195 = 578 passed, 0 failed,
  2 ignored; state gate 90/90 + 9/9; fp rules PASS; `render_gate.sh
  --strict` ALL GREEN; S3 gate PASS; `regenerate_turbo_render.sh --check`
  PASS (2659 lines). No generator/WGSL/pin edits.
- **Next target.** Shade is now largest (4.55 ms wall) and kernel 2.28 ms.
  Fixed costs total ~0.65 ms/frame; parallelizing them needs a persistent
  worker pool (per-frame spawn costs more than the 0.34 ms shadow build
  saves). Then vectorized 4-lane tone/shade and texture/shadow inner cuts.

## Run 2026-12-17 — Sanad part 2, slice 2 (box near-plane cull)

- **Target.** After slice 1, 15 box rows failed the near-plane sphere guard
  and went into `always_rows`, so every group called them: 376k box kernel
  calls/frame and 10.06 ms kernel stage. Nine of those 15 boxes were wholly
  behind the eye; six crossed the near plane.
- **Change.** `buildRowScreen` now clips every positive-extent box to the
  kernel's valid depth plane (`cf >= 0.5 * NEAR * min ray dot fwd`) in
  camera space, projects the clipped box corners and edge crossings, and
  marks a box with no front vertex dead. Boxes with all corners in front keep
  the same exact bounds; partially-front boxes get exact clipped bounds. The
  existing `--corrupt-exact-box`, `--corrupt-cull`, `--corrupt-bucket`, and
  `--corrupt-ident-rotor` levers still move pixels.
- **Result (same 5-run command).** Total median **12.3659 ms/frame**
  (12.3124..14.9457; spread 2.63 ms), down **7.86 ms (−38.9%, 1.64×)** from
  this turn's 20.2233 ms baseline (spread 1.69 ms). Kernel median 3.0645 ms,
  shade median 5.6120 ms; box kernel calls fell from 22,558,120 to 3,080,560
  over 60 frames.
- **Proof.** S3 gate PASS with the same seed7/seed8 state hashes, frame-150
  PPM sha256, audio sha256, and four sabotage legs landed/caught. Manual
  cull check on frames 0/30/59: base vs `--no-cull` = 0 differing pixels in
  all three; `--corrupt-cull` moves 79,231/79,208/68,738 px,
  `--corrupt-bucket` 2,475/2,473/2,419, `--corrupt-exact-box`
  77,537/78,456/64,946, `--corrupt-ident-rotor` 72,467/72,937/51,178.
- **Gates.** `cargo test --release`: 578 passed, 0 failed; state gate
  90/90 + 9/9; fp rules PASS; render gate ALL GREEN; S3 gate PASS;
  `regenerate_turbo_render.sh --check` PASS.
- **Next target.** Shade stage is now largest (5.61 ms wall): ground blob
  loop and tone map. Group setup is ~1.3 ms; fixed build/shadow costs total
  under 0.5 ms.

## Run 2026-12-17 — Sanad part 2, slice 1 (scanline-parallel turbo_rush render)

- **Target.** `turbo_rush_s3` frame cost was 59.2584 ms/frame median
  (5 unpinned runs, 57.9924..61.4298, spread 3.44 ms; 60 rendered
  frames, seed 7, `--bench-render --no-audio`).
  Skipping box rows (`--bench-skip-arm 2`) cut the frame to 21.74 ms, so
  the 374,616 box kernel calls/frame were the main cost.
- **Change.** Extracted the 8-pixel lane-group body into `renderGroup` /
  `renderScanline`; native frames now sort independent scanlines across
  worker threads with an atomic cursor (main thread works too), capped at 8
  CPUs and honouring `--threads 1` / `LILA_NO_THREADS`. Per-worker counters
  merge deterministically; `texatlas.ensure()` runs before workers start;
  wasm stays single-thread sequential. All gates re-run green.
- **Result (same command, 5 runs).** Total median **19.9082 ms/frame**
  (18.1043..22.3322; spread 4.23 ms), down **39.35 ms (−66.4%, 2.98×)**;
  kernel median 9.7236 ms, shade median 6.4058 ms. S3 gate PASS with every
  pinned hash and all four sabotage legs landed/caught (seed7 state
  `0x0B6BC0DFAF30037E` twice; f150 PPM sha `ade6e304…8e016`; audio sha
  `c602059c…1c1d9`).
- **Gates.** `cargo test --release`: 383+195 = 578 passed, 0 failed, 2
  ignored. `test_state_gate.sh`: 90/90 + 9/9. `test_fp_rules.sh`: PASS.
  `render_gate.sh --strict`: ALL GREEN (26/26). `test_turbo_rush_mosaic.sh`:
  PASS. `regenerate_turbo_render.sh --check`: PASS.
- **Next target.** Kernel is still the largest stage (9.72 ms); single-thread
  box arm math and setup (~32.5 ms CPU) remain, and shade/bloom (~17.9 ms
  CPU) can be vectorised or split further. Parallelising build/setup/shadow
  or tiling work by rows are candidate next slices.

## Run 2026-12-17 — Sanad part 1 slice C (test & asset harness)

- **C — real cause found.** The harness was not missing from git:
  `git ls-files` tracks all 36 `runtime/src/test_*.zig` (including
  `test_render_gen.zig`), `demo/forge_multirig/multirig.bin` (1184 B, sha256
  `b1e61fa1…e4f5ec`), 11 `*_fixture*` runtime files and the four run_diff
  fixture sources. A clean `git archive HEAD lila_engine` contains all of
  them; `.gitattributes` has no `export-ignore` and `.gitignore` excludes
  none of them. The failures came from the old hand-filtered source zip
  (its `ZIP_CONTENTS.md` explicitly listed the fixture/golden farm as
  excluded), not from a tree/path or ignore bug. `ZIP_CONTENTS.md` now
  states that the harness must ship and gives the `git archive` command;
  no tracked harness file needed restoring.
- **Hard rule.** Added `scripts/preflight_harness.sh`: requires every one
  of the 36 named suites, render-gate files (`test_render_gen.zig`,
  `test_present.zig`, `test_render_v2.zig`, `test_mosaic_analytic.zig`),
  run_diff fixture sources, `multirig.bin` size+sha, no orphan
  `test_*.zig`, and `freeze_goldens.sh --check` zero drift. It is called
  at the start of `scripts/build_engine.sh`, `scripts/render_gate.sh` and
  `scripts/run_diff.sh`, so a missing/corrupt harness file exits non-zero
  before any work (never a silent skip).
- **Harness gate.** New `scripts/test_harness_gate.sh` passes: preflight
  green; clean archive export has 36 suites + required files and passes
  preflight; `scripts/test_forge_fixture.sh` green on `multirig.bin`;
  three sabotage legs in temp exports print `SABOTAGE ... landed` and make
  preflight fail while naming the file (`missing-test_render_gen`,
  `missing-multirig-bin`, `corrupt-multirig-bin`); all three gate hooks
  present.
- **Gates.** `cargo test --release`: 383+195 = 578 passed, 0 failed, 2
  ignored. `test_state_gate.sh`: 90/90 + 9/9. `test_fp_rules.sh`: PASS.
  `render_gate.sh --strict`: ALL GREEN (26/26; path-comment fixtures
  restored). `build_engine.sh --test`: all 33 suite entries (32 `test_*.zig` + `hostopt`) passed, exit 0.
  `test_harness_gate.sh`: PASS. `freeze_goldens.sh --check`: 124 files,
  zero drift. Historical scripts `render_demo_e2e.sh` and `v63_negtest.sh`
  still name retired suites (`test_render_demo.zig`, `test_rig.zig`) and
  `profile_map_math.py` cites `test_map.zig`; not active gates and not
  restored without Sanad's call.

## Run 2026-12-17 — Sanad part 1 slice B (0xFE two-byte opcode escape)

- **B — opcode space expanded.** The wire byte `0xFE` is now the two-byte
  escape prefix: `OP_EXT` (`0xFE`) followed by one raw u8 sub-opcode. Logical
  extended opcodes are `OP_EXT_BASE | sub` (`0xFE00..0xFEFF`, 256 slots).
  `0xFF` stays `FUSE0`; single-byte ops `0x00..0xFD` (the hot 128
  `0x00..0x7F` included) are unchanged on the wire and in dispatch.
  `SHADOW_CASTERS` moved to `0xFE00` through `spec/render_spec.toml` + a
  rebuild; generated files were not hand-edited.
- **Wire/runtime changes.** `libyte.rs` emits symbol `0xFE` + sub byte for
  extended ops and stamps extended carts v20; `disasm.rs` decodes the
  prefix; `loader.zig` accepts v20, requires v20 for the escape, validates
  the sub-opcode, stores decoded `op` as u16, and allows a v20 cart without
  the drawq trailer (v18/v19 still require bit 9). `core.zig`/`vm.zig` use
  `u16` opcodes (`DecodedInstr` stays 20 B: `op u16, pad u16`), and the AOT
  mirror (`lila_aot_bridge.zig` / `lila_aot_runtime.h`) matches. Cached
  `turbo_rush_s3.libyte` and its `web/` copy rebuilt as v20; wasm/runner
  rebuilt.
- **Compatibility.** All 111 non-caster demos/carts compile byte-identically
  to pre-B with the old compiler; `demo/micro.lila` pinned sha256
  `fe924fb5…3d45f`. Old carts not using 0xFE remain wire-identical; the two
  caster carts (`phys3d_casters`, `turbo_rush_s3`) moved to v20.
- **Gates.** `cargo test --release` 383+195 = 578 passed, 0 failed, 2
  ignored. `scripts/test_state_gate.sh` 90/90 + 9/9 (goldens unchanged).
  `scripts/test_fp_rules.sh` PASS. `scripts/render_gate.sh --strict` ALL
  GREEN (26/26, regenerated path-comment fixtures restored).
  `scripts/test_turbo_rush_mosaic.sh` PASS (four teeth landed).
  `scripts/test_ext_opcode.sh` PASS (generated pins, old cart byte-identity,
  v20 casters disasm/runtime PPM pin `0x2DB1E38320ACDDA6`, committed cart
  matches fresh build, sabotage `ext-prefix-single-byte` landed and failed
  the check).
- **Pre-existing mismatch noted.** `scripts/test_casters.sh`'s abi state pin
  `0x75F53783A37913A3` fails (got `0x4030EAC043C6F570`) already with the
  pre-B archived runner + pre-B casters cart; all pixel/AOT/wasm/facts
  checks pass. Left untouched pending Sanad's call on the stale pin.

## Run 2026-12-17 — Sanad part 1 slice A (SimArena/OutArena carve complete)

- **A — 2 MB hash-narrowing move finished.** `runtime/src/sim_arena.zig` no
  longer carves its v93 bump/transient scratch from the unused pool tail of
  `c.mem`. `carve()` now reserves and zeroes spans in OutArena
  `.transients` (`spanBytes()` exposes the slice), and `resetTransients()`
  zeroes those OutArena offsets. All five sections named for the carve —
  `code`, `extra`, `stream`, `spatial_grid`, `transients` — are OutArena
  only (`layout.addr == 0`, never hashed/snapshotted). `test_sim_carve.zig`
  and `test_sim_dynamic.zig` were updated to the new storage and the carve
  gate now exercises all five sections with a sabotage leg each
  (`SABOTAGE CODE|EXTRA|STREAM|SPATIAL_GRID|TRANSIENTS ... landed` and the
  state gate fails). `docs/ENGINE_MAP.md` and `layout.zig` comments now
  describe carves, not views.
- **Goldens.** `scripts/test_state_gate.sh --bless` re-recorded 90 state +
  9 snapshot hashes with zero byte change (the motion never fed hashed
  bytes; values stay seed 7/300f `0xAAF953EBBD308F23`, seed 8/60f
  `0x38CC5CA6D155B6DC`). `scripts/freeze_goldens.sh --check` verifies 124
  files with zero drift against `goldens_v23.14.sha256`.
- **Gates.** `cargo test --release`: 383 lib + 195 bin = 578 passed, 0
  failed, 2 ignored. `scripts/test_state_gate.sh`: 90/90 + 9/9.
  `scripts/test_fp_rules.sh`: PASS. `scripts/render_gate.sh --strict`:
  ALL GREEN. `scripts/test_sim_carve.sh`: PASS (46-test carve suite + 5
  sabotage legs). `scripts/test_sim_arena_dynamic.sh`: PASS (6 own tests,
  458 windows, goldens 90/90 + 9/9).

## Run 2026-12-15 — what exists now (v1.0.0, after S3 `b7cb038`)

Six opt-in feature areas now sit beside the original engine. Old carts emit
no new opcode and keep the same output, state hashes and snapshots.

- **3D physics (feature A).** `runtime/src/phys3d.zig`: 4096 static colliders,
  512 dynamic bodies, exact queries and a sequential impulse solver, 15-axis
  SAT box-box manifolds, capsule manifolds, and the A5 driveable car. Ops
  `PHYS_RESET` 0xEA..`PHYS_RAY` 0xEF, `PHYS_HIT` 0x9B..`PHYS_ADD_BODY` 0x9F
  and `PHYS_BODY` 0x75 (selectors 0..10). Demos `demo/phys3d*.lila`; gates
  `test_phys3d.sh`, `test_phys3d_bodies.sh`, `test_phys3d_spin.sh`,
  `test_phys3d_capsules.sh`, `test_phys3d_car.sh`. See [docs/PHYSICS.md](docs/PHYSICS.md).
- **Textured meshes (feature B).** `runtime/src/texatlas.zig` and
  `texraster.zig`: 512 × 512 RGBA8 atlas (16 tiles of 128 × 128, 8 mip
  levels, 1,398,080 bytes in OutArena `.atlas`), 5-cell mesh rows
  `[x,y,z,u,v]`, perspective UVs and filters 0 nearest, 1 bilinear,
  2 trilinear, 3 per-triangle LOD. Ops `MESH_TILE` 0x00, `TEX_SET` 0x7E.
  Demo `demo/phys3d_scene.lila`; gates `test_textured.sh`,
  `test_textured_mips.sh`, `test_scene.sh`. See [docs/TEXTURES.md](docs/TEXTURES.md).
- **Dynamic text and HUD (feature C).** `runtime/src/strings.zig`: 64 strings
  × 49 bytes (max 48 bytes each) in OutArena `.strings`; ops `STR_SET` 0xF0,
  `STR_APPEND` 0xF1, `STR_CLEAR` 0xF2, `STR_INT` 0xF3; `label_str` and the
  95-glyph 5×7 ASCII font, `label_kern` 0x3FE7, `label_scale` 0x3FE6 (cap
  16×), `label_screen` 0x3FE5, `UI_LABEL_STR_TF` 0x3FE8. Demos
  `demo/phys3d_hud.lila`, `phys3d_hud_text.lila`, `phys3d_carhud.lila`; gates
  `test_hud.sh`, `test_hud_text.sh`, `test_carhud.sh`. See [docs/TEXT.md](docs/TEXT.md).
- **Audio (feature D).** `runtime/src/audio.zig`: 8 samples × 8,192 bytes,
  32 voices, Q32.32 phase, Q8.8 gain, linear pan, 64-sample ramp, 44.1 kHz
  stereo capture; ops `AUDIO_RESET` 0xF4..`AUDIO_MIX` 0xF9, plus spatial
  `AUDIO_PLAY_AT` 0xFA and `AUDIO_LISTENER` 0xFB with physics-ray occlusion.
  Demos `demo/audio_mixer.lila`, `audio_spatial.lila`; gates `test_audio.sh`,
  `test_audio_spatial.sh`. See [docs/AUDIO.md](docs/AUDIO.md).
- **Lighting (features E and F).** `runtime/src/softshadow.zig`: opt-in PCSS
  soft shadows (`LIGHT_RADIUS` 0xFC, `SHADOW_PCSS` 0xFD) and all-caster
  shadows (`SHADOW_CASTERS` 0xFE) for wide boxes, meshes and world labels.
  F1 cuts the cost with exact tile marks, screen bbox culling and tap reuse;
  soft shadows now cost the same as hard shadows and pixels stay exact.
  Demos `demo/phys3d_softshadow.lila`, `phys3d_casters.lila`; gates
  `test_softshadow.sh`, `test_casters.sh`. See [docs/LIGHTING.md](docs/LIGHTING.md).
- **Run report and docs.** [docs/RUN_2026-12-15.md](docs/RUN_2026-12-15.md) lists
  every commit, demo, gate, measured number and known gap for features A to F.
- **v1.0 S1 — SimArena carve (2026-12-15).** `CODE`, `EXTRA` and `STREAM`
  now live permanently in `OutArena` (sections with `base = 0` in `c.mem`);
  `SimArena[0..sim_used]` is the only hashed simulation span in native and
  WASM. The map was compacted: `parent_ids` `0xAC000`, `TF_BASE` `0xB0000`,
  audio `0xE0000`, garr `0xEA000`, earr `0x10A000`, pools `0x14A000`,
  limit `0x200000`; the loader publishes the live pool/dict plane top as
  `sim_used`. The S1 re-bless recorded 90 new state hashes + 9 snapshots
  and wrote `goldens_v23.14.sha256` (123 files verified, zero drift).
  Seed 7/300f `0xAAF953EBBD308F23`; seed 8/60f `0x38CC5CA6D155B6DC`
  (seed 8/300f `0xCE43C07261F3EAB0`). Gates: carve layout + write
  invariance + sabotage CODE/EXTRA/STREAM all green; run_diff 46/0;
  wasm_diff ALL GREEN 630 samples; cargo test --release 578 passed.
- **v1.0 S2 — engine gaps (2026-12-15).** Opcode table has no free byte
  (all `0x00`..`0xFE` assigned; `0xFF` is `FUSE0`), so `OP_EXT` was left out
  as instructed; a free byte is needed before a 2-byte prefix can land.
  Capsule-capsule rolling damping added with `CAPSULE_ROLL_DAMPING = 8.0` /s
  (`w *= 1/(1+8*sub_dt)` after the velocity solve): measured `w0=4.000` ->
  `|w|=0.00003` at frame 180, stop frame 36; sabotage `|w|=4.00609`,
  stop 0, rejected. `demo/phys3d.lila` links wheel visuals to ray contact
  and chassis velocity: frame 10 `spin=0.0967 rad` (all 4 = `dist/0.35`),
  `steer=0.350 rad`; frame 40 `spin=2.9612 rad`, `steer=0`; sabotage
  rejected. Runtime unit suites restored: `build_engine.sh --test` runs 33
  suites / 261 tests and exits 0, with new exact-value suites for physics,
  layout carve, textures, strings, audio and shadows. No state hash or
  golden re-record; car physics unchanged.
- **v1.0 S3 — turbo_rush full feature cart (2026-12-15).** New opt-in cart
  `turbo_rush/turbo_rush_s3.lila` + `.libyte` (old `turbo_rush_sim` untouched):
  textured asphalt/lane/car/truck/ramp/grass/metal/traffic tiles (all 8 S3
  tiles used), soft 8-tap PCSS shadows on the moving player/traffic/ramps,
  deterministic 3D audio (engine hum, boost whoosh, coin chimes, passing
  traffic with occlusion), and live screen-space glyph HUD (speed, score,
  combo, distance from real cart state). Seed 7/300f state hash
  `0x0B6BC0DFAF30037E`; seed 8/300f `0x8C7659DD0472C8BE`. Preview
  `build/turbo/preview.png` 512x384 sha256
  `1fc45f1d096b4636599546be219d7fff35a37c4bc574ab0650bf1dcd5476a06a`;
  frame-150 PPM sha256 `ade6e30475afd77f8c3e4b4bb94a55991a88446bc38819c486aae1ba61d8e016`.
  Gate `scripts/test_turbo_rush_mosaic.sh` PASS (determinism, preview/PPM
  pin, HUD vs SRAM at f150/f299, audio WAV pin, texture/shadow pixel diffs,
  four S3 sabotage legs). Cost (5 batches x 9 interleaved runs, 60 rendered
  frames): off median 52.523 ms/frame (batch medians 51.356..53.944, all-run
  47.094..60.581), on 60.995 ms/frame (59.931..62.582, all-run
  55.679..67.858), added **+8.472 ms/frame** for textures+shadows+audio+HUD.
  No new opcode, no golden or old-gate assertion edited.
- **v1.0.0 release hygiene (2026-12-15).** MIT licence (Sanad Issa),
  `CHANGELOG.md`, `.gitattributes`, and version 1.0.0 in the compiler
  manifest, README and this file. No engine, spec, opcode, cart, state or
  snapshot change. S1 `e718134`, S2 `a60dc00`, S3 `b7cb038`, S4 release
  commit.
- **v1.0.0 web Turbo Rush demo (2026-12-16).** `web/turbo_rush.html` +
  `web/turbo_rush_s3.libyte` boots `web/lila.wasm` through two additive wasm
  exports, `lila_turbo_capture` and `lila_turbo_frame` (handwritten
  `runtime/src/wasm.zig`; no new opcode, no spec, cart or state change). The
  renderer is the same `turbo_boot.zig` path the native runner uses;
  `dbgPrint`/`dbgExit` compile-time wrappers keep diagnostics native-only so
  the freestanding wasm build compiles. Frame 150 seed 7 matches native byte
  for byte (PPM sha256 `ade6e304...`, state hash `0x4A529B660BDE761B` with
  `--no-audio`, 851 rows both). Browser screenshot `build/turbo/web_preview.png`
  512x384 23,141 B sha256
  `1a3358407bd49147d9619b8788fff953435efb5c9349fe4e4ef20a250f7db367`, 0
  pixels differ from native PPM. Gate `scripts/test_web_turbo.sh` PASS:
  assets, native pixel+hash parity, car red pixels, live HUD ink, geometry
  sanity, determinism and `SABOTAGE old-1/h2 landed` caught.
- **Goldens.** State gate 90/90 hashes, 9/9 snapshots, frozen after S1.
  Build note: the state goldens use a `mem_mb=2` runner config; a plain
  default build (`MEM_MB=8`) fails them. `build_engine.sh --test` now runs
  and exits 0; this VM has no ALSA device.

## Where the engine is now

At 21:50 the tree was a VM with a fixed memory layout and a state-hash gate.
Since then it gained, in order: a JavaScript/TypeScript frontend (classes,
arrays, switch, Math, interfaces lower to LILA carts); a parented scene tree
with world transforms; declarative UI (vbox/hbox, nine anchors, margins, bars,
5x7 text); a real picture output through the PPM tail (sprites, bars, glyphs,
correct RGB); and platformer collision (move_and_slide, solid walls, 45-degree
and steep slopes, ceilings, raycasts, per-frame gravity, area enter/leave
callbacks). Every piece is covered by a gate script and the two hash goldens.

## Phases done (oldest first)

| Phase | Commit |
|---|---|
| JS/TS frontend: switch, records, defaults, Math | `30b54a4` |
| Scene tree: parent links, world transform, loader fix | `8eebc19` |
| Declarative UI: vbox/hbox, anchors, margins, bars | `deff94e` |
| Picture output: sprite quads, bars, 5x7 labels | `bdb3d1c` |
| Platformer: move_and_slide, flush stops, grounded | `486a54f` |
| Slopes, ceiling stop, solid raycast | `42594a6` |
| Gravity fall, area enter/leave signals | `28dd59c` |
| Dedicated cells, gameplay demo, notes, full sweep | `d6dbe22` |

## Exact test counts

- Gate scripts: **11** (`test_anim`, `test_auto_render`, `test_fp_rules`,
  `test_front_ts`, `test_layout`, `test_move_slide`, `test_scene_draw`,
  `test_scene_tree`, `test_spatial_grid`, `test_state_gate`,
  `test_ui_layout`). All 11 pass.
- State golden: **90/90** hashes (3 carts x 300 frames, sampled every 10).
- Snapshot golden: **9/9** sha256 (3 carts x frames 0/100/200).
- TypeScript frontend: **9** examples build, **1** atan2 wiring, **10**
  rejections stay loud, **1** warning checked. All pass.
- Rust: **383** lib tests + **195** bin tests = **578 passed, 0 failed,
  2 ignored**. The 2 ignored bin tests need the `pyr.gltf`/`pyr.bin` Forge
  fixture pair that the zip does not carry. `multi_skin_selection_
  cartridges_both_rigs` is **no longer ignored** (v96): its `multirig.bin`
  is now carried by the demo and the buffer is read beside the `.gltf`.

## Bugs found and fixed

- PPM wrote red and blue swapped. Fixed the RGB channel order (`095e8f1`).
- PPM ignored the sprite list, so bars did not appear. Rasterized sprite
  quads; bars became quads (`fc35670`).
- Anim RDP epsilon unit bug flattened every curve. Fixed and gated (`ce673cf`).
- Loader lost sync after the first parented spawn. Parent marker pseudo-tf
  fixed it (`8eebc19`).
- Parented sprites drew at local coordinates. World transform added
  (`579933c`).
- Gravity movers landed on the flat top of a slope, not its surface. Y-axis
  landing now uses `surfaceY` (`d6dbe22`).
- Gravity and area reused bar/slope/anchor/margin cells. Dedicated cells
  `0x3FE9..0x3FED` added; aliasing cart gates it (`d6dbe22`).

## Deferred / still broken (plain words)

- **DROP after spawn: FIXED (2026-12-14), and it was never a DROP bug.**
  `popFrame` gave the frame back but not the callee's value-stack window, so
  a statement spawn's handle cell crossed every call boundary. The depth hit
  the 512-cell cap and `push` dropped live values; the C tier's vreg
  epilogue trimmed the same cells, so the tiers disagreed on the entity rows.
  Fixed in `vm.zig` (`sp_base` + the `popFrame` restore). The per-statement
  `OP_DROP` stays out: the state hash covers the decoded CODE region, so one
  inserted instruction moves the golden (measured, see the last slice).
- **A statement spawn still leaves its handle cell on the value stack** (the
  `OP_DROP` in the bullet above stays parked). One CALL may therefore leave at
  most 512 cells; a loop of N spawns fills it. Since v97 that is a NAMED
  limit, not silent corruption: the frame stops and the run exits **6** with
  `stack: OVERFLOW latched (value stack full at 512 of 512 cells)`. Measured:
  501 loop spawns + an 11-cell probe spawn = peak 512 with the authored
  arguments; 502 refuses. 511/512/513 cannot print correct arguments until the
  hash stops covering CODE (the parked `2d` move) — a wider stack only moves
  the same corruption further away.
- **Runtime engine test suites** (old `test_map` and friends) are absent from
  the zip. v1.0 S2 restored `build_engine.sh --test` over the existing suites
  plus new exact-value suites; it runs 33 suites / 261 tests, exit 0. The
  retired historical names were removed from the list.
- **SimArena and OutArena moves** were deferred until v1.0 S1; the carve is
  now done (see the top section).
- **One area per cart.** Overlapping areas share one inside latch; the handle
  has no type field, so a callback cannot tell entity types apart.
- **Label text, font, kerning and scale (Slice C1+C2).** Dynamic strings
  via `label_str` (C1); full printable ASCII 0x20..0x7E font (95 glyphs ×
  7 bytes = 665 B; existing 41 shapes unchanged); opt-in kerning
  (`label_kern`), Q24.8 `label_scale`, and `label_screen` (C2). Bytes
  outside 0x20..0x7E still draw the fallback swatch.
- **PPM sprites are flat colour**, axis-aligned, and ignore rotation.
- **Solids list is flat, max 1024** (256 before v97), rebuilt every frame;
  no spatial grid. Over the cap is a named refusal (exit 5), not a drop.
- **Default `engine_config.zig` is MEM_MB=8**, but the goldens were recorded
  with a 2 MB runner. The state gate now builds `mem_mb=2` when no runner
  exists; a plain default build will fail the goldens.
- **`scripts/build_engine.sh` ends with a missing `src/map_print.zig` step.**
  The runner and wasm still build; only the map print fails.
- **`render_demo_flood`: FIXED (2026-12-14).** The cart declared a 64-row
  orbs ring for a 100-orb scene, so 36 rows were refused at the drawq write,
  the plane latched, and the engine skipped the whole analytic leg — the demo
  drew nothing and its `drawq`/`anim` calls never ran. The ring is now 192
  (109 rows a frame, all drawn); the latch law has its own cart
  (`demo/render_demo_overflow.lila`). See the last slice.

## Pictures to look at

- `demo/out/gameplay.png` — hero on the 45-degree slope, with area markers,
  progress bar and the "FRAME 35" label; 320x200.
- `demo/out/night_scene5.png` — night scene with sprites, a half-filled bar
  and the "LEVEL 50%" label; 320x240.

# STATE — overnight job

Last updated: 2026-12-13 ~05:35 CST (audio_triggers flipped to a runtime base; ffast branchless ops green)

## Where the tree stands
- Baseline commit: `checkpoint: baseline (step 0)`.
- Compiler: 366 lib tests / 195 bin tests green at baseline.
- Runtime: engine suites are **absent from this zip** (0 `test_*.zig`), so the
  runtime compiles (wasm + native runner) but its tests cannot run.

## Toolchain
- Zig 0.16.0 at `~/.local/zig/zig` (downloaded this session; reinstall after a
  restore — see WORKLOG).
- cargo at `$HOME/.cargo/bin`.

## Phase 1 status
| item | state |
|---|---|
| 0. State gate (my own) | **green**: `scripts/test_state_gate.sh` + `runtime/src/test_state.zig`; 3 carts × 300 frames, 90 sampled hashes in `runtime/state_golden.txt`. Tamper test failed as expected at frame 0; revert → green. |
| 1. Runtime LayoutTable | **green (read-only)**: `layout.zig` (`legacyDefault`, `schemaSig`, `current`, `installLegacy`), wired in `loader.load`. Comptime pin proves base parity. `scripts/test_layout.sh` → 7 tests. |
| 2. SimArena | **views only; carve DEFERRED** (comptime `ADDR_*` constants are read directly by 7+ modules — multi-day refactor). Both goldens green. Dirty pages: deferred with the carve. |
| 3. OutArena | **views only (green)**: `code`/`extra`/`stream` spans; STREAM not moved (hash input). **Deferred**. |

## Exact gate numbers (latest)
- `cargo test --release --lib`: 366 passed, 0 failed, 1 ignored.
- `cargo test --release --bin lilac`: 195 passed, 0 failed, 2 ignored.
- `scripts/build_engine.sh`: wasm + runner compile OK, then missing
  `src/map_print.zig`.
- `scripts/build_engine.sh --test`: cannot run (all suites missing).
- `scripts/run_diff.sh --all`: cannot run (`aot_all.zig` missing).
- `scripts/render_gate.sh`: steps 0–3 pass, step 4 missing
  `src/test_render_gen.zig`.
- `scripts/test_front_ts.sh`: PASS (8 / 1 atan2 / 6 rejects / 1 warning).
- `scripts/test_auto_render.sh`: PASS (19 checks).
- `scripts/test_layout.sh`: PASS, 7 tests.
- `scripts/test_state_gate.sh`: PASS, 90/90 hashes (~0.2 s).
- `zig test runtime/src/test_state.zig`: PASS, 2 tests.
- Wasm + runner compile: OK (`build_engine.sh`, then missing `map_print.zig`
  remains the only failure).
- Snapshot gate: 9/9 hashes (3 carts × frames 0/100/200).
- `zig test src/test_state.zig`: 3 tests (canonF32 added).
- `scripts/test_fp_rules.sh`: 5 checks + canonF32 presence, PASS.
- `zig test src/test_ffast_ops.zig`: PASS, 7 tests (branchless f32 surface).
- First runtime-base region: **audio_triggers** (base+len from
  `layout.current` at boot); both goldens green; timing 29.5 -> 27.6 ms
  median (0% cost, within noise).

## Next
1. Restore or reconstruct the engine suites (`test_map` first) — without them
   no Phase 1 layout change can be accepted.
2. Wire `LayoutTable` into `loader.load` + `engine.init` as read-only metadata.
3. Only then: SimArena carve + dirty pages, OutArena, wasm grow.

## v93 slice 1 (2026-12-13)
- LayoutTable is no longer metadata: **all** entities/arrays accesses go
  through `addr()`/`len()` (23 sites); the layout gate fails on a raw
  region constant. 2 MB `default` config regenerated; plain `zig build-exe`
  matches the goldens. `map_print.zig` restored (build script rc=0).
  `ERR_LIMIT_POOLS` = -29.
- Gates: 90/90 state, 9/9 snapshot, 11/11 gate scripts, 566 cargo tests.

## v93 slice 2 (2026-12-13) — STOPPED, no code change
- The OutArena move conflicts with the golden rule in this tree: the state
  hash is a Merkle chain over all 8192 pages of the 2 MB image and the
  snapshot is `c.mem[0..]`, so CODE/EXTRA/STREAM are inside both. Proven by
  a byte-flip hash test and by inspecting a real frame-100 snapshot.
- Tree unchanged (gates 566 / 90 / 9 / 11 / rc=0). Split proposed in
  WORKLOG (2a table + routing, 2b mmap/slabs, 2c >25k verts overflow,
  2d the move + re-bless, which needs the owner's decision).

## v93 slice 2a/2b/2c (2026-12-13)
- OutArena = five sections in `layout.zig`; every CODE/EXTRA/STREAM access
  goes through `addr()`/`len()` (34 sites, guarded by grep). Reserve:
  native `mmap`, wasm 64 KiB slab chain, 8 MiB cap, `ERR_LIMIT_OUT_ARENA`.
  Vertices past the 6000 window ride the OutArena STREAM section; measured
  **38,760 verts in one frame**, 0 drops. New gate `test_out_arena.sh`.
- Goldens untouched: 90/90 + 9/9. 2d (real move + hash narrowing) NOT done —
  needs the owner's re-bless approval.

## v93 slice 3 (2026-12-13)
- SimArena bump carve (`sim_arena.zig`, 90,112 B free, clear full error),
  4 KiB dirty-page root (`sim_root.zig`, 298 windows, tree==full), 64-entry
  SimHistory ring (outside → error), runtime layout swap with a fingerprint
  that only changes the sig off the legacy map.
- Item 2's "root == stateHashLegacy" is impossible (streaming vs tree):
  measured `tree=93A72339531F866B legacy=3D7E9F3EACF3E1A7`. Not faked.
- Goldens untouched: 90/90 + 9/9. 2d waits for the owner.

## v93 slice 4 (2026-12-13)
- Handles: 20-bit index + 12-bit generation (unchanged on the wire), ONE
  `validate()` with StaleHandle/DeadEntity/BadHandle, ONE LIFO free list
  reused by spawn before the bitmap scan, reset per load.
- `nextLive` is a single u64 load + one ctz per word; order stays ascending
  and matches the legacy iterator on all 513 start points.
- Goldens untouched: 90/90 + 9/9. New gate `test_gen_handles.sh` (6 tests).
  2d stays parked.

## v93 slice 5 (2026-12-13)
- Float environment lock in `fpenv.zig`: FTZ/DAZ cleared on every native
  entry, old MXCSR saved and restored; wasm needs nothing (no such state)
  and says so. Measured `MXCSR=0x1F80`, FTZ 0, DAZ 0 after `lock()`.
- `canonF32` at **7 f32 producer sites** in `vm.zig` (`-0.0` → `+0.0`, any NaN
  → `0x7FC00000`). **0 of 3 carts affected** — goldens bit-identical.
- `fmath.zig`: no-libm fast path for sin/cos/atan2/exp/log/sqrt, exact path
  is the default (`fast_enabled = false`). Max error sin 3.8e-6, cos 4.0e-6,
  atan2 4.9e-6, exp 3.2e-6 (rel), log 9.5e-7 (rel), sqrt 0 ULP; limit 1e-5.
- `bits.zig`: rotate/mask/popcount/clz/ctz/bswap + vector popcount behind a
  target-feature check; live path `x86 sse2 (16B vector)`; scalar and vector
  agree on 4096 B. `entity.count`/`nextLive` use the helpers.
- `rng.zig`: SplitMix64 + WyRand, fixed seed, new work only (no cart reaches
  them; `ADDR_RAND` unchanged).
- New gate `test_hw_intrinsics.sh` (6 own tests + goldens + map_print +
  guard). `test_fp_rules.sh` re-scoped to "MXCSR only in fpenv.zig".
- Goldens untouched: 90/90 + 9/9. 2d stays parked.

## v93 slice 6 (2026-12-13)
- `OP_FMA_F32 = 0xE6` in the spec (regenerated table) and `core.zig`;
  pops z,y,x -> `fl(x*y+z)` with one rounding step.
- One leaf `ffast.fma`; interpreter arm, bridge export `lila_f32_fma`,
  C and LLVM AOT arms and the wasm build all reach it. wasm (run in node)
  and native give identical bits on all 8 gate vectors.
- Auto-FMA pass `compiler/src/opt/fma.rs`, OFF by default
  (`--auto-fma` / `LILA_AUTO_FMA=1`). Fuses only sites whose three inputs
  are compile-time constants and whose fused/two-step bits are equal.
  Measured fused=1 skipped=1 (unit + `demo/fma_probe.lila`); the three
  golden carts stay byte-identical and pass 90/90 + 9/9 with the flag on.
- New gate `test_fma_diff.sh`; `test_fp_rules.sh` allows `@mulAdd` only in
  `ffast.fma`; `map_print` prints the opcode and the pass flag.
- Goldens untouched: 90/90 + 9/9. 2d stays parked.

## v93 slice 7 (2026-12-13)
- `sector.zig`: SectorF32 (4096 sectors per turn, integer wrap). 1,000,000
  turns land on the exact start; sin/cos error 3.667e-6 (limit 1e-5).
- `q32.zig`: Q32.32, MAX 2147483647 / MIN -2147483648, saturating
  add/sub/mul/neg, `div` returns `error.DivideByZero` and `divOr` code -38.
  Wide intermediate is i128 (stated, not hidden).
- `ksum.zig`: Kahan; 1e6-term error 4.693e-12 vs plain 9.699e-8.
- `rotor.zig`: Rotor2 / Rotor3 with one `normalise`; 100k+100k rotation
  round trip 2D 2.481e-4, 3D 3.177e-3 (limit 1e-2), norm 1.0000000.
- `substep.zig` + `engine.frame`: `substep(N)` runs the update phase N
  times, default 1, max 16. No opcode/ABI change; host knob
  (`--substeps N`). substep(1) chain byte-identical; substep(4) stable and
  different from 1 step.
- New gate `test_sector_math.sh`; `map_print` prints sector/substep/kahan.
- Goldens untouched: 90/90 + 9/9. 2d stays parked.

## v93 slice 8 (2026-12-13)
- `tailcall.zig` + `vm.callTail`: a last-position call reuses the frame.
  Depth flat at 1 over 1,000,000 tail calls; value equals the plain call.
- Two handler tables (`.base` / `.tail`), chosen at load via
  `--handler-table`; byte-identical state chains on the three golden carts.
- `alpha.zig`: fixed-step draw-position blend; default off (byte-identical
  to today), 120 Hz = 0.5, 240 Hz = 0.25; picture digests stable over two
  runs and different from off.
- `audio_queue.zig`: one-way 64-slot ring; full queue drops the oldest
  (80 pushes -> dropped 16); old immediate path untouched by default.
- New gate `test_vm_interp_audio.sh`; map_print prints the table, alpha
  rate and queue depth. Goldens 90/90 + 9/9. 2d stays parked.

---

## v93 slice 9 — benchmark ledger (2026-12-13)

Every number below was produced by a run of the named gate at this commit
(or, where the gate column says "ad-hoc probe", by a one-off program run at
this commit and then deleted — no gate prints that number).

| # | Item | Measured number | Limit / target | Result | Printed by |
|---|---|---|---|---|---|
| 1 | Layout: 64-byte alignment | every region base and every per-type column 64-byte aligned (12/12 tests) | 64 B, no overlap | PASS | `test_layout.sh` |
| 2 | Layout: region flips (live table) | `addr`/`len` follow the LIVE table, not a constant (test 10/12) | table switch must move the base | PASS | `test_layout.sh` |
| 3 | OutArena: verts in one frame | 38,760 verts (window 6,000, overflow 458,640 B) | no drop | PASS | `test_out_arena.sh` |
| 4 | OutArena: cap | cap 8,388,608 B (8 MiB); wasm module 340,176 B | 8 MiB reserved cap | PASS | `test_out_arena.sh` |
| 5 | SimArena: free bytes | free=90,112 B (limit 2,097,152 B), carves=0 | must not exhaust | PASS | `test_sim_arena_dynamic.sh` |
| 6 | SimArena: dirty-page windows | 298 windows (4 KiB each), dirty now 512 | tree == full | PASS | `test_sim_arena_dynamic.sh` |
| 7 | SimArena: history ring | 64 records | 64 | PASS | `test_sim_arena_dynamic.sh` |
| 8 | Handles: stale refusal | reuse gen 0 → 1, old handle refused, new accepted | stale must fail | PASS | `test_gen_handles.sh` (own suite) |
| 9 | Handles: ctz iteration order | live=133, visited=133, ascending; all 513 start points agree; word boundary 63\|129 exact | exact set, ascending | PASS | `test_gen_handles.sh` (own suite) |
| 10 | FP: MXCSR | `0x1F80` (FTZ off, DAZ off) | `0x1F80` | PASS | `test_hw_intrinsics.sh` (map_print) |
| 11 | FP: fmath error, engine range \|x\| ≤ 2π | sin 1.220e-7, cos 1.224e-7 (was 3.639e-6 / 3.714e-6) | 1e-6 | PASS | `zig test src/fmath.zig` |
| 12 | FP: fmath error, \|x\| ≤ 200 | sin 1.717e-7, cos 1.538e-7 (was sin 8.848e-6, **cos 1.202e-5**) | 1e-6 | **PASS** (the ledger miss is closed) | `zig test src/fmath.zig` |
| 12b | FP: fmath error, \|x\| ≤ 10,000 (2π Cody-Waite split) | sin 2.503e-7, cos 2.448e-7 | 1e-6 | PASS | `zig test src/fmath.zig` |
| 13 | FP: canonF32 call sites | 22 call sites in 5 files (grep) | — | measured (the brief said 7; the source has 22) | grep, no gate |
| 14 | FMA: four backends | 4 backends equal (opcode 0xE6); 3 of 8 vectors differ two-step vs fused | equal bits | PASS | `test_fma_diff.sh` |
| 15 | FMA: pass counts | fused=1, skipped=1 | skip non-constant sites | PASS | `test_fma_diff.sh` |
| 16 | Sector: wrap | 1,000,000 turns → sector 1024 (exact start) | no drift | PASS | `test_sector_math.sh` |
| 17 | Sector: sin/cos error | 3.667e-6 | 1e-5 | PASS | `test_sector_math.sh` |
| 18 | Q32.32: saturation | MAX=2147483647, MIN=-2147483648; MAX*2 saturates, -MIN saturates | saturate | PASS | `test_sector_math.sh` |
| 19 | Q32.32: divide by zero | code −38, no trap | error code | PASS | `test_sector_math.sh` |
| 20 | Kahan | plain 9.699e-8, Kahan 4.693e-12 (20,666× better, n=1e6) | closer than plain | PASS | `test_sector_math.sh` |
| 21 | Rotors | 2D 2.481e-4, 3D 3.177e-3, norm 1.0000000 | 1e-2 | PASS | `test_sector_math.sh` |
| 22 | Sub-steps | substep(1) chain byte-identical to no flag (1,452 B) | byte-identical | PASS | `test_sector_math.sh` |
| 23 | Tail calls | 1,000,000 calls, fp stays 1, peak depth 1 | flat | PASS | `test_vm_interp_audio.sh` |
| 24 | Dual handler tables | same 1,452 B state chain on 3 carts | identical | PASS | `test_vm_interp_audio.sh` |
| 25 | Alpha | 120 Hz Q8 128, 240 Hz Q8 64, off writes no bytes | deterministic | PASS | `test_vm_interp_audio.sh` |
| 26 | Audio v2 | 80 pushes → depth 64, dropped 16 | drop oldest | PASS | `test_vm_interp_audio.sh` |
| 27 | Rust tests | 571 passed, 0 failed | 0 failed | PASS | `cargo test --release` |
| 28 | Goldens | 90/90 state, 9/9 snapshot | exact | PASS | `test_state_gate.sh` |
| 29 | render3d suite | 6/6 tests | 6/6 | PASS | `zig test src/render3d.zig` |
| 30 | Engine build | `build_engine.sh` exit 0, wasm 340,176 B | exit 0 | PASS | `build_engine.sh` |

Row 12 is now closed by the render-overhaul slice 1 change: `fastSin` /
`fastCos` in `fmath.zig` reduce with a 3-part 2π Cody-Waite split and a
quadrant step, so the |x| ≤ 200 miss (cos 1.202e-5) measures 1.538e-7 and
the |x| ≤ 10,000 case measures 2.448e-7, both under the new 1e-6 limit.
The old 1e-5 `ABS_LIMIT` stays for the other transcendentals. Row 13:
`canonF32` is called at 22 sites in 5 files; the figure 7 in the brief
matches nothing in the source, so it is recorded as measured, not as "7".

## Cage run final

- Slice 9 commit (`v93 slice 9`): printed in the reply for this turn.
- Final tree hash (`git rev-parse HEAD^{tree}`): printed in the reply for
  this turn. Both hashes are deliberately not written here: a commit and a
  tree cannot contain their own hash — writing either would change it.
- Every gate at this commit: `cargo test --release` 571 passed / 0 failed;
  state gate 90/90 + 9/9; `test_fp_rules` PASS; `test_layout` PASS (12/12,
  77 sources); `test_out_arena` PASS; `test_sim_arena_dynamic` PASS;
  `test_gen_handles` PASS; `test_hw_intrinsics` PASS; `test_fma_diff` PASS;
  `test_sector_math` PASS; `test_vm_interp_audio` PASS;
  `build_engine.sh` rc=0; `render3d.zig` 6/6.

### Limits accepted on purpose (this cage does not do these)
1. **`2d` stays parked.** The hash-narrowing move of CODE/EXTRA/STREAM out
   of `c.mem` is not done. The OutArena overflow already lives outside
   `c.mem`; CODE and EXTRA are still in the hashed image.
2. **Tail calls only fire when the next opcode is exactly `RET`.** A call
   in last position that is followed by any other instruction takes the
   normal push path, and the `.tail` table is a host choice, not cart data.
3. **The alpha blend only moves the last two frames' vertices.** A draw
   that appears or disappears between frames is not faded; only the 14-byte
   vertex positions of vertices present in both frames are blended.
4. **Audio v2 is a host switch, not cart data.** A cart cannot ask for it;
   `--audio-v2` turns it on and the default is the old immediate path.
5. **Sub-steps are a host knob, not cart-header data.** `--substeps N`
   (default 1, max 16); no cart byte changes.
6. **The Auto-FMA pass only touches constant sites.** A mul-add with a
   non-constant operand is skipped (1 fused, 1 skipped in the gate), so the
   fusion is not a general rewrite rule.

### Mosaic slice 2 — ledger row (rotors, octahedral normals, meshlets)
- **Octahedral normal, 2 bytes.** Worst angular error measured over 100,000
  random unit normals: **0.628702 deg**; over the worst-case cube-face grid
  (edges + both diagonals + corners + poles, 18,482 normals):
  **0.632357 deg**. The layout's own covering-radius limit is
  `2*sqrt(3/N)` with `N = 256^2` directions = **0.775306 deg**; the gate
  bound is **1.05x = 0.814072 deg** and is computed from `bytes` on every
  run, so it tightens itself if the map improves. Decoded normals are unit
  inside 1.192e-7. Encoder: the standard octahedral map plus a 3x3
  cell-refinement search at pack time (the naive cell lost a full pitch at
  the fold diagonals: 0.9355 deg before the fix).
- **Rotors.** Oracle vs an independent f64 Rodrigues matrix, 2,000 random
  rotations: 4.311e-7 max absolute (2.1e-5 deg). Norm drift over 10,000
  compositions: 1.192e-7. Opcodes ROTOR_MUL 0xE7, ROTOR_PT 0xE8,
  ROTOR_NRM 0xE9; AOT C and LLVM arms both bit-identical to the
  interpreter over 60 frames (FMA_F32 0xE6 included).
- **10-byte meshlet.** `id u16 | vert_first u16 | vert_count u8 |
  tri_count u8 | center i8[3] (Q2) | radius u8 (Q2, rounded up)`;
  1,000-meshlet stream: ids and bounds round-trip, overlaps 0.
- **Skip ledger (loud, not hidden).** `render_gate.sh` prints and counts
  three skipped suites, all absent at 4c5d4a5:
  `runtime/src/test_present.zig`, `runtime/src/test_render_v2.zig`,
  `runtime/src/test_mosaic_analytic.zig`. Default mode exits 0 with the
  skips printed; `--strict` exits 1. `runtime/src/aot_all.zig` is absent
  too, so `run_diff.sh` cannot run; the rotor/FMA AOT bit-identity proof
  is taken by the slice-2 gate through the C and LLVM arms directly.
- **Unproven on purpose:** the three skipped suites above, and
  `run_diff.sh`'s whole-corpus differential (needs `aot_all.zig`). The
  four-opcode AOT bit-identity is proven; the rest of the corpus is not
  re-run through that harness in this tree.

### Mosaic slice 3 — ledger row (culling)
- rsqrt: cheap 2-step fma **4.716514e-6** worst relative (300,000 inputs,
  1e-6..1e6); refined 3-step **1.536196e-7**. No spec bound is claimed for
  rsqrt; both numbers print on every run.
- tangent width bound: **0.499667 ULP** worst vs the f64 reference
  (0.5 LSB rule); grazing 4096.0 (clamped, finite), corner 2.560051.
- clamp vs walk: 10,000 random ranges, **diffs=0**; tiles visited walk
  **37,039,396** vs clamp **2,641,997**.
- clipless edges: behind-camera line draws **0** (clip-first draws 56 of
  the front stub — the clipless rule is conservative by design); 1,000
  normal lines **diffs=0**. This tree has no CPU line rasteriser; the leg
  compares the new module with its clip-first reference.
- dirty tiles: static picture match **1**, tiles visited **2,488 / 4,096**.
- Suites `test_present.zig`, `test_render_v2.zig`, `test_mosaic_analytic.zig`
  were NEWLY WRITTEN in slice 3 (they never existed in this repo);
  `render_gate.sh` passes in default and `--strict` mode with no skips.
  `aot_all.zig` still does not exist and is only needed by `run_diff.sh`.

### Mosaic slice 4 — ledger row (SAT + V8 shading)
- SAT: 64x64 (16,900 B) and 63x41 (10,752 B) tables; 100,000 rectangles vs
  f64: worst abs **1.303554e-4**, worst rel **1.126506e-4** (|ref| >= 1).
  Edges exact where stated. 512x512 (ReleaseFast): build **0.667 ms**, 262,144 queries
  **0.191 ms** vs brute **653.021 ms**.
- V8 shading: **diffs=0** over 307,200 px vs the scalar law; error vs the
  f64 reference **0.000035 LSB** for BOTH paths (bound 0.5); partial runs
  match the scalar path.
- rsqrt bounds are spec rows: `rsqrt_cheap` 5000 ppb (measured 4.716514e-6),
  `rsqrt_refined` 200 ppb (measured 1.536196e-7); the gate fails above a
  row's own bound.

### Mosaic slice 5 — ledger row (single-pass epilogue)
- Order: exposure -> the tree's ACES tonemap -> grade -> Bayer dither ->
  gamma-2.0 transfer + `floor(v*255+0.5)` quantize. Opt-in via
  `[[epilogue]] hdrp_single_pass` (default_on = false); goldens unmoved.
- Ten real frames (P6 PPM fixtures, tree-rendered, distinct): single vs
  multi **diffs=0** over 112,896 px. Old grade-before-tonemap order:
  **1,119 px**, worst **16** codes.
- Timings 1920x1080 ReleaseFast: multi **39.892 ms**, single **45.714 ms**
  (the fused walk is slower; no speedup is claimed).
- WGSL twin on Dawn+SwiftShader: **diff=0, worst=0** over 900,000 channel
  bytes from 300,000 inputs (negatives, 0, 1, >1..100). Non-vacuous:
  2.51->2.53 gave diff=240.
- Bounds: tonemap(0)=0 exactly; reaches exactly 1 at its white point
  (x~7.2427), tonemap(1)=**0.8037974** — the brief's literal "tonemap(1)==1"
  cannot hold without replacing the tree's curve; mono/range/finite hold
  over 1e6 samples; dither mean 0, amplitude 0.46875 LSB; transfer exact at
  0 and 1, ties go UP.
- Fast-math exclusion narrowed to the `FAST_MATH` constant lines; a fake
  define in a generated registry now fails the audit (gate-proven).

---

## The Mosaic run, CLOSED — ledger for slices 1..6

One row per slice: the commit, the number that proves it, the gate that checks it.

| slice | commit | the number that proves it | gate |
|---|---|---|---|
| 1. rotors, octahedral normals, meshlets | `29c2644` | octa error 0.628702 deg random / 0.632357 deg grid (limit 0.775306); rotor oracle 4.311e-7, drift 1.192e-7; AOT C and LLVM bit-identical for 60 frames | `test_mosaic_rotors_meshlets.sh` |
| 2. octa encoder fix, loud skips, AOT proof | `de76e89` | `render_gate.sh --strict` exits 0 with no skipped suite; the three previously skipped suites exist and pass | `render_gate.sh --strict` |
| 3. cheap and honest culling | `4f45855` | tile visits 37,039,396 -> 2,641,997 with diffs=0; tangent width 0.499667 ULP; dirty tiles 2,488 / 4,096; rsqrt 4.716514e-6 / 1.536196e-7 | `test_mosaic_culling.sh` |
| 4. SAT textures, eight-lane shading | `737c63c` | SAT worst abs 1.303554e-4, rel 1.126506e-4; 512x512 build 0.667 ms, 262,144 queries 0.191 ms vs brute 653.021 ms; V8 diffs=0 over 307,200 px | `test_mosaic_sat_runs.sh` |
| 5. single-pass display epilogue | `6939fda` | ten real frames diffs=0 over 112,896 px; WGSL diff=0 over 900,000 channel bytes; multi 39.892 ms vs single 45.714 ms at 1920x1080 | `test_mosaic_hdrp.sh` |
| 6. turbo_rush boots through Mosaic | `e3b3440` | two runs, same cart and seed, print the same state hash; the old path exits non-zero with `E_LEGACY_PATH_REMOVED`; three 512x384 PPM frames written | `test_turbo_rush_mosaic.sh` |

### What is proven

- The Mosaic analytic pass solves every primitive in closed form and is
  deterministic: the same input gives the same bytes, and the gates compare
  whole frames, not samples.
- Rotors, octahedral normals and meshlets agree with an independent oracle,
  and the AOT and interpreter tiers agree bit for bit on the new opcodes.
- Culling is cheap and exact: the clamped tile walk returns the same tile
  list as the full walk on 10,000 ranges while visiting 14x fewer cells.
- The summed-area table answers a rectangle in four reads, and 262,144 such
  reads cost 0.191 ms where the brute force needs 653 ms.
- Eight-lane shading is bit-identical to the scalar path, and the single-pass
  display epilogue is byte-identical to the five-pass version.
- The WGSL twin of the epilogue produces the same 900,000 channel bytes as
  Zig on the software renderer named in the gate.
- turbo_rush runs 300 frames through the Mosaic boot with a deterministic
  state hash, and the old render path is refused by name.

### What is NOT proven (and why)

- The whole-repository AOT check cannot run: `runtime/src/aot_all.zig` is not
  in this tree (only `run_diff.sh` needs it). The AOT proof we have covers
  the opcodes in `test_mosaic_rotors_meshlets.sh`, not the whole repo.
- WGSL agreement is measured on SOFTWARE rendering only (Dawn + SwiftShader).
  A different GPU may round differently, so byte identity on real hardware is
  not claimed.
- The single pass is SLOWER than the five passes: 45.714 ms vs 39.892 ms at
  1920x1080. No speedup is claimed; the fused path stays opt-in.
- The display order differs from the old tail (grade after the tonemap, not
  before), so the two do NOT give the same picture: 1,119 pixels differ on a
  real frame, worst channel 16 codes.
- The turbo_rush Mosaic picture is an ANALYTIC STAND-IN: each sprite becomes
  a flat disc or glow with its own colour. Textures and mesh triangles are
  not represented, so it is not the original art.
- `tonemap(1)` is 0.8037974, not 1. The tree's curve reaches exactly 1 at its
  white point (x ~ 7.2427); pinning `tonemap(1)==1` would replace the curve.

### Repeat every gate, in order

```bash
# from the repository root (the folder that holds lila_engine/)
export PATH="$HOME/.cargo/bin:$PATH"
cd lila_engine
mkdir -p build/tmp
(cd compiler && TMPDIR=$(cd ../build/tmp && pwd) cargo test --release)
./scripts/test_state_gate.sh
./scripts/test_fp_rules.sh
./scripts/render_gate.sh
./scripts/render_gate.sh --strict
./scripts/test_auto_render.sh
./scripts/test_ts_drawq_arena.sh
./scripts/test_front_ts.sh
./scripts/test_opt_render_modern.sh
./scripts/test_mosaic_rotors_meshlets.sh
./scripts/test_mosaic_culling.sh
./scripts/test_mosaic_sat_runs.sh
./scripts/test_mosaic_hdrp.sh
./scripts/test_turbo_rush_mosaic.sh
```

---

## The Mosaic MODERNIZATION run — SLICE 1 (2026-12-14)

`opt::render` now emits a SECOND plane beside the legacy one: the modern
Mosaic kernel. It reads the 64-byte OutArena `drawq` rows directly and
carries one specialized arm per declared kind — `sphere`, `glow`, `capsule`,
`box`, `mesh` (10-byte quantized meshlets). The transform is folded per arm
by the body's own symmetry: `translate` for sphere and glow (no rotation
term exists at all), `yaw` for the axisymmetric capsule (a z-only quat 2x2,
no trig call), `rotor3d` for box and mesh. A 4x4 matrix exists only where an
arm needs one (mesh + rotor3d); the sphere/glow/capsule/box arms carry
`matrix = false`. Normals are octahedral `snorm16x2`, decoded once per row.
Row/column `[x0,x1] x [y0,y1]` tile clamping and a tangent-cone cull on
`fast_rsqrt_fma` (one bit estimate + two Newton steps) are in both kernels.

The same kernel is emitted twice: Zig `@Vector(8, f32)` and a scalar WGSL
twin, six u32 per lane (t bits, id, normal bits x3, colour word), so the two
can be compared word for word.

| slice | commit | the number that proves it | gate |
|---|---|---|---|
| 1. modern kernels: 64 B rows, per-kind arms, rotor/yaw/translate, octa normals, tile clamp, cone cull | `2d17ee4` | RG1 byte identity: 55,693 Zig and 7,128 WGSL code bytes equal to the pre-change renderer; RG1 pixels: 4,096 rays diffs=0; RG10: 0 of 4,608 words; clamp: 10,000 spans diffs=0; meshlet: 24 rows diffs=0; octa unit error 2.58e-7 | `test_opt_render_modern.sh` |

### What is proven

- The modernization is ADDITIVE: every code line of the legacy geometry
  plane is byte-identical to the renderer the previous commit emitted
  (frozen under `tests/opt_render_modern/pre_change/`), in Zig and WGSL.
  Only the header comment (version, manifest hash) differs, and the modern
  section is appended.
- The box and capsule arms reproduce the PRE-CHANGE renderer's own pixels
  bit for bit: 4,096 rays, t bits and the miss both equal, diffs=0.
- The Zig kernel and its WGSL twin agree on 0 of 4,608 u32 words over 96
  random cases covering all four kinds of the mixed cart.
- The tile clamp returns the same tile count as a brute-force walk on
  10,000 ranges over and beyond the grid (8,635 tiles), diffs=0.
- The 10-byte meshlet row decodes exactly (id, vertex slice, counts, center,
  radius), 24 rows, diffs=0; the decoded normal stays unit (2.58e-7).
- The gate is not vacuous: a changed meshlet step constant in the emitted
  Zig (48 diffs, exit 3), the same constant in the emitted WGSL (14 diffs,
  exit 1) and a renamed legacy function all make it fail by name.

### What is NOT proven (and why)

- The mesh arm reports the meshlet BOUND (its bounding sphere), not a
  triangle-exact hit. Triangles stay in the draw3d mesh path.
- The modern plane is emitted and gated, but no draw loop calls it yet: no
  frame is drawn through it, so no pixels were seen and NO speedup is
  claimed. That is the next slice.
- The numeric pixel law covers the box and capsule arms only (they have a
  legacy pixel path to compare with). Sphere, glow and mesh are covered by
  the byte law plus the Zig/WGSL parity, not by pixels.
- The 4x4 exists in the Zig plane for the mesh arm (`mqMat4`/`mqMat4Point`);
  the WGSL twin folds the same transform into a `mat3x3` plus the row
  centre, because WGSL matrix layout is column-major and the emitted twin
  keeps the transform small.
- WGSL agreement is measured on SOFTWARE rendering only (Dawn +
  SwiftShader). Real hardware may round differently.

---

## The Mosaic MODERNIZATION run — SLICE 2 (2026-12-14)

The single-pass display epilogue is now WAVEFRONT COMPACTED. It builds one u32
heavy mask per 32-pixel tile row (a pixel is heavy when it has a solid hit, a
glow, or a 4-neighbour silhouette edge; pure sky is light) and walks only the
set bits with `@ctz`, so a light pixel never enters the full per-pixel path.
The walk returns how many pixels it wrote, so covering every pixel exactly
once is a law.

| slice | commit | the number that proves it | gate |
|---|---|---|---|
| 2. wavefront compacted single-pass epilogue | `430f20e` | 0 diffs on ten real frames x 4 evidence patterns (40 pairs, 4,515,840 px per side), coverage exact; compact median 28.633 ms vs the 39.892 ms multi-pass bar (and 130.621 ms single) in the gate run, 11.350 ms in a quiet run | `test_mosaic_hdrp.sh` |

### What is proven

- The compacted epilogue is byte-identical to the uncompacted single pass on
  the same ten real frames for FOUR evidence patterns (all light, all heavy, a
  checkerboard, and a silhouette plane derived from the frame): 0 diffs.
- The walk writes every pixel exactly once (`cover_bad=0`); a broken `@ctz`
  clear step and a broken mask stride each make the gate exit non-zero.
- Timing, 1920x1080 ReleaseFast, MEDIAN of five alternated rounds with one
  clock: compact **28.633 ms**, single **130.621 ms**, multi **140.497 ms**
  (gate run, busy VM). A quiet run measured 11.350 / 55.018 / 44.528 ms. The
  compacted pass beats the slice-5 multi-pass figure 39.892 ms in both runs;
  that figure was NOT weakened.
- The WGSL twin is unchanged and still 0 of 900,000 bytes.
- Every other gate stays green: 577 Rust tests, 90/90 + 9/9 state, float
  rules, `render_gate.sh --strict`, and slice 1's modern-kernel gate.

### What is NOT proven (and why)

- The compaction does NOT skip lighting, AO, GGX or fog: this epilogue has
  none of those. It is a DISPLAY transform (exposure, tonemap, grade, dither,
  transfer) and every step is needed for every pixel, so a light pixel cannot
  skip any of it without changing a byte. What the light path skips is the
  full kernel's per-pixel style branches and call; the measured win comes from
  running the same five steps eight lanes in flight (`@Vector(8, f32)`, strict
  float, elementwise so the bytes are unchanged).
- The evidence plane for the ten frames is synthetic (four patterns) or
  derived from the frame colours; no live scene has been wired to supply
  hit/glow evidence yet. That wiring is the honest next step.
- Timings are on this VM only, and the VM is shared: the two runs above differ
  by 2.5x. No GPU number is claimed.

---

## The Mosaic MODERNIZATION run — SLICE 3a (2026-12-14)

The flat-disc stand-in is GONE. `turbo_rush` now renders its own 3D world
through the modern plane: the mesh draw list captures every plain `draw3d`
call (road slabs, ramps, cars, coins, trees) with its model position, yaw and
colour; `turbo_boot.zig` turns each instance into one 64-byte Mosaic `box` row
(the AABB of that mesh's own vertex array, rotated by its yaw) and the emitted
modern kernel solves them eight rays at a time. Slice 1's kernel finally has
a real caller, a real frame and real pixels.

| slice | commit | the number that proves it | gate |
|---|---|---|---|
| 3a. turbo_rush in 3D through the modern plane | `87625b5` | 300 frames seed 7 -> state hash `0x10C40DB5022A35A5`, the same value slice 6 recorded; 151 boxes and **0 discs** per frame; 76% of the preview's rows vary (a real world); the no-hits corruption is blank (frac 0.000) | `test_turbo_rush_mosaic.sh` |

### What is proven

- The 3D world comes from the game's own draws: 151 rows at frame 0, growing
  to 167 by frame 299 as traffic enters the view, ~110,000 hit pixels a frame.
- Gameplay is untouched: the 300-frame seed-7 hash equals the recorded
  baseline, and the capture state lives in Zig statics outside `c.mem`.
- No disc prim exists on the draw path; the boot line says so, and the gate
  counts the rows (`N boxes, 0 discs`).
- The old path is still refused by name (`E_LEGACY_PATH_REMOVED`, exit 2).
- The frame check has teeth: `--corrupt-no-hits` makes the caller report no
  hit, the frame becomes pure sky, and the gate fails that case by name.
- Timings (300 frames, seed 7): f0 **1.003 ms**, f150 **0.711 ms**, f299
  **2.711 ms**; total **395.791 ms** = **1.319 ms/frame**.

### What is NOT proven (and why)

- Shading is FLAT (lambert on the sun, fog, ACES). There are no ground
  shadows, no GGX, no Schlick rim and no bloom yet — that is 3b.
- Each mesh is its AABB, not its triangles. A car is a stack of boxes and a
  coin reads as a small cube. The meshlet arm (triangles) is not wired.
- The preview (frame 0) shows the road with its dashed centre line, the grass
  slabs and the player car. Traffic, coins and ramps are not readable in that
  one frame; they are further down the road or behind the camera.
- No HUD was drawn (the HUD is sprite work; the modern plane had no text).
  **CLOSED 2026-12-14 (v95):** the modern plane has a GLYPH arm now and
  turbo_rush draws a real HUD through it — see the last slice.
- The `sphere`/`capsule`/`mesh` arms exist in the generated renderer but no
  row uses them yet.

---

## SLICE 3b (2026-12-14) — real shading, still through the modern plane

The scene is shaded now, all analytic and all inside the caller: one soft
ground blob per body (sized from its footprint, darker at the contact point, no
shadow map), GGX specular with a Schlick rim on the car bodies and the coins
(using the kernel's decoded octahedral normal and `mqFastRsqrtFma`), a bright
core plus a soft falloff for the tail-light bloom (added after lighting, before
the tone map), then ACES and the gamma-2.0 transfer.

NO ARM IS UNUSED. Frame 0: box=110, capsule=13, sphere=24, mesh=4 (167 rows
at frame 299: box=118, capsule=19, sphere=24, mesh=6).
- `box` — the ground slabs, the road pieces and the square bodies
- `capsule` — the wheels (a thin disc becomes a rounded pill)
- `sphere` — the coins and the small tail-light cubes (the glow cores)
- `mesh` — the car body, with its own 10-byte meshlet. The arm solves the
  meshlet BOUND, so the body's silhouette still comes from its box rows.

| the number that proves it | value |
|---|---|
| seed 7, 300 frames, state hash (twice) | `0x10C40DB5022A35A5` — unchanged |
| the flat-surface law (expected, actual) | `190,208,213` = `190,208,213`, worst 0 codes |
| the GGX panel law (expected, actual) | `191,209,214` vs `192,209,214`, worst 1 code |
| the ground blob (contact vs far) | `123` vs `190`, darker 67 codes |
| broken GGX denominator + broken shadow | shadow darker 0, probe worst 40 — caught |
| timings, 300 frames seed 7 | f0 2.080, f150 0.721, f299 0.405 ms; total 403.260 ms = 1.344 ms/frame |

### Frames I opened (build/turbo/f0000.png, f0150.png, f0299.png)

- **0**: sky, green ground, the grey road with its dashed centre line to the
  horizon, and the red player car from behind: salmon body (ACES lifts and
  desaturates it), a blue windscreen blob, dark grey capsule wheels, and small
  cream bloom cores at the tail lights.
- **150** and **299**: the camera is high above the car. The car reads as a
  flat salmon plane with grey capsule wheels around it, green ground, a green
  box (a tree) and a pale dome (a far coin). **The grey road is not visible in
  these two frames** — an open defect (see below).
- The tail lights now bloom only from the small red cubes; the earlier build
  put bloom dots on the body itself (fixed).

### Still unproven / open

- The road disappears at the two later frames. The grass and the road slabs
  are coplanar; the road is lifted 3 cm and still loses once the camera rises.
  Not understood yet.
- The mesh arm solves the meshlet BOUND, not triangles; coins are spheres.
- No HUD, no shadow from the sun (the blob only), no GI.

---

## SLICE 3c-1 (2026-12-14) — the road check is six pixels, and they are grey

The road is proven by its PIXELS now, not only by its row id. Six points on the
road band — three at frame 150 and three at frame 299 — sit at 0.3, 0.5 and 0.7
of the row's half width and read `154,159,169`: the road row's own shaded
colour, 0 codes from the f64 twin of the same law. The outer-edge points used
before read a ramp and a field tile that stand in front of the road. That is
correct behaviour, so the SAMPLE moved inward and the 2-code tolerance stayed.

| slice | commit | the number that proves it | gate |
|---|---|---|---|
| 3c-1. the six-point road pixel check + the after-frame row probe | this commit | six road points all `154,159,169` (d=0); row probe 3 rows, worst 1 code; road colour +8 codes → the gate fails by name; seed 7 hash `0x10C40DB5022A35A5` unchanged | `test_turbo_rush_mosaic.sh` |

### What is proven

- `--row-probe-after` runs ONE frame, then shades three real rows through the
  frame's own law beside an f64 twin: road `0x4A4F5C` → 154,159,169 (0 codes),
  grass `0x4FB84E` → 159,210,158 (0), car `0x8A5A33` → 195,168,127 (1 code, u8
  rounding). Under three colour rows the runner prints `E_ROW_PROBE_SHORT` and
  exits 3; the gate fails on it.
- The six road pixels — f150 `(246,185) (259,185) (272,185)`, f299 `(246,184)
  (259,184) (272,184)` — all read 154,159,169, and the winning row at each is
  the sampled road row itself. This reads the FRAME BUFFER.
- The corruption leg moves every road row colour 8 codes: the points then read
  161,165,175 (7 codes out) and the gate fails with `FAIL: road pixel check`.

### Two pre-existing gate defects fixed in the same sweep

- turbo_rush's frame check measured the HUD: the 2-px border touches every row,
  so a no-hits frame read frac 0.990 and the "vacuous" leg failed on HEAD too
  (the pre-change runner gives the same 0.990). It now measures the scene band
  (3 px in from each side, 30 rows in from the top and bottom): real frame
  0.645, no-hits 0.043, thresholds unchanged (0.6 / 0.05).
- `render_gate.sh` piped lilac into `grep -q` under `set -o pipefail`: grep exits
  at the match, lilac's next write gets EPIPE, lilac panics, and a WARM cache
  reported `CACHE FAILED`. Output is now captured, then grepped; the asserted
  patterns are unchanged.

### The seven gates (seed 7 state hash `0x10C40DB5022A35A5`)

`cargo test --release` 382+195 = **577 passed, 0 failed** (3 ignored) ·
`test_state_gate.sh` **90/90** hashes + **9/9** snapshots, no re-record ·
`test_fp_rules.sh` PASS · `render_gate.sh --strict` ALL GREEN ·
`test_opt_render_modern.sh` PASS (RG10 0/4608) · `test_mosaic_hdrp.sh` PASS
(300,000 WGSL vectors, bytes diff 0) · `test_turbo_rush_mosaic.sh` PASS.

### Not proven

- The row probe shades with a straight-down view, so GGX and the rim are 0 on
  purpose: it is a colour probe. `shadeProbe` still covers the GGX panel and the
  ground blob.
- The road points are the FIRST road row whose three points all land in the
  frame, not every road row.

---

## SLICE 3c-2 (2026-12-14) — the three opened frames, and the preview

The render run is closed. The three frames come from the final build
(`runtime/runner`, seed 7, 300 frames, `--ppm-dir build/turbo/frames`) and were
opened one by one. The seed 7 state hash did not move: `0x10C40DB5022A35A5`.

| slice | commit | the number that proves it | gate |
|---|---|---|---|
| 3c-2. the three frames, the preview, the ledger | this commit | 151 / 152 / 167 Mosaic rows at frames 0/150/299 (0 discs); hash `0x10C40DB5022A35A5`; frames written by the same build that passes the seven gates | `test_turbo_rush_mosaic.sh` |

### What each frame really shows

- **f0000** — low camera behind the car. The grey road runs from the bottom
  edge to the horizon with TWO dashed white stripe lines converging. Grass is a
  thin green strip at each side near the horizon. The player car fills the lower
  centre: a salmon trapezoid body, two dark grey capsule wheels, a blue-grey
  rear window, and two cream bloom cores at the tail lights. HUD: 2-px dark
  border, speed bar bottom left (orange-to-green fill, dark track left over),
  seven yellow coin boxes top right.
- **f0150** — the camera is high above the car. The road is a wide grey band
  with a dashed stripe line running to the right; grass at both horizon edges.
  The car reads as a salmon plane with grey capsule wheels and small white
  specks. One green box (a tree) sits right of centre. One pale sphere on a tan
  base sits at the left. Same HUD.
- **f0299** — same high camera, further along. The road runs to the horizon with
  a dashed centre line and a second dashed line at the left. Grass edges, two
  green trees (the nearer one larger, each with a dark ground blob), the salmon
  car plane with its wheels, one pale sphere on a tan base at the right edge,
  and one small white glow on the far road. Same HUD.

### What is NOT in the frames (findings, not hidden)

- **No traffic car reads in any of the three frames.** The row counters say the
  mesh arm (the car body) carries 4 rows at frame 0, 6 at frame 150 and 6 at
  frame 299, and the sphere arm 24/22/24 rows; only the PLAYER's body and one or
  two pale spheres are readable in the picture. I do not know from the frames
  where the other bodies are, and I do not claim they are drawn.
- **No ramp reads in any of the three frames.**
- **Coins do not read as coins.** The cart's coins are yellow; the only round
  world object is the pale blue-white sphere on a tan base. It is a sphere in
  the row list, not a coin with a rim.
- The HUD carries no text (it is flat screen-space geometry).

### The preview

`build/turbo/preview.png` is now frame 299 (was frame 0), and
`test_turbo_rush_mosaic.sh` writes it from `turbo_f0299.ppm` so the gate can
not put the old frame back. It is the frame with the most in it: road with two
stripe lines, the car with its wheels, two trees, a sphere and the full HUD. It
still leaves out traffic and ramps, because no frame of this seed-7 run shows
them. These frames live under `build/` and stay out of git (the repo rule for
build output); the gate re-renders them.

### The seven gates, re-run after the frames and the preview

| gate | result |
|---|---|
| `cargo test --release` | 382 passed / 0 failed / 1 ignored (lib) + 195 / 0 / 2 (bin) = **577 passed, 0 failed** |
| `scripts/test_state_gate.sh` | **90/90** hashes, **9/9** snapshots, no re-record |
| `scripts/test_fp_rules.sh` | PASS |
| `scripts/render_gate.sh --strict` | ALL GREEN, no skip |
| `scripts/test_opt_render_modern.sh` | PASS (RG10 0/4608, corruption caught) |
| `scripts/test_mosaic_hdrp.sh` | PASS (10 frames, 300,000 WGSL vectors, bytes diff 0) |
| `scripts/test_turbo_rush_mosaic.sh` | PASS (row probe 3 rows worst 1; six points d=0; road +8 caught by name; preview = frame 299) |

Seed 7 state hash `0x10C40DB5022A35A5`, unchanged across every gate.

---

## AOT SLICE (2026-12-14) — `aot_all.zig` runs, and the whole corpus is bit-identical

`scripts/run_diff.sh` is unblocked. The combined engine+bridge library builds
from source every run, and the corpus now passes on BOTH backends (C and LLVM)
for 600 frames a cart, twice in a row.

| slice | commit | the number that proves it | gate |
|---|---|---|---|
| the whole-repo AOT differential runs for real | this commit | **31 carts x 2 backends, 600 frames each: PASS 31, FAIL 0**, twice in a row (`RUN1/2_RC=0`); seed 7 hash `0x10C40DB5022A35A5` unchanged; the corruption proof fails by name | `scripts/run_diff.sh --all` |

### What was broken, in the order it was found

1. **`runtime/src/aot_all.zig` was not in this tree.** The exact first error was
   `aot_all.zig:1:1: error: unable to load 'aot_all.zig': FileNotFound` from
   `zig build-lib`, which `run_diff.sh` reports as `BRIDGE BUILD FAILED` before
   any cart runs. The 8-line file exists in this repo's history (commit
   `1ec29bc`, under `lila-engine-v23.6/`) and was restored verbatim.
2. **The script's scratch paths were hardcoded under `/tmp`.** On this VM `/tmp`
   is shared with other sessions: `/tmp/aotdiff`, `/tmp/liblila_c.so`,
   `/tmp/liblila_aot_bridge.so` and `/tmp/bridge_exports.txt` belong to another
   session and gave `Permission denied` on every write. All of them are now
   rooted at `${TMPDIR:-/tmp}`.
3. **THE REAL BUG — the AOT f32 leaves skipped the engine's canon fold.** Every
   `vm.zig` f32 handler is `push(@bitCast(c.canonF32(@bitCast(ff.<op>(...)))))`,
   and `core.canonF32` folds `-0.0` to `+0.0` and every NaN payload to
   `0x7FC00000`. The bridge's `lila_f32_{add,sub,mul,div,sqrt,fma}` and
   `lila_{i2f32,fix2f32}` returned the raw `ffast` result, so the AOT tier could
   store a bit the interpreter never stores. The first wrong result:
   `demo/test_fassoc_fixture.lila` **frame 6**,
   `interp=07abf1d32614015a aot=636c9b5329098281`; the byte diff was exactly two
   bytes — `0xCC` (`negz = -1.0f * 0.0f`: `+0` vs `-0`) and `0xF8` (`cmp`
   `0x07D9` vs `0x07F9`, the `1.0f / negz < 0.0f` bit flipping by 32).
4. **Corpus rot: `runtime/src/test_v23_fixture.lila` was absent.** The corpus
   lists it and the script's loud-miss rule failed it by name
   (`LISTED BUT NO SOURCE`). The source is in the same history commit and was
   restored; the `.libyte` is rebuilt from source every run.

### What `run_diff.sh` does now

Per cart: `lilac aot` -> `gcc -O2` -> link `lila_aot_diff.c` against the fresh
`liblila_all.so` (C), and `lilac aot-llvm` -> `zig cc` -> the same harness
(LLVM). Each harness runs one pure-interpreter pass and one AOT-installed pass
and requires the same `lila_state_hash` on every one of 600 frames. The corpus
is 26 named carts + `bench_cpu` + 4 runtime fixtures = 31.

### The corruption proof

With `lila_f32_mul` put back to the pre-fix leaf (no `canonF32`), the same
command fails by name:
`test_fassoc_fixture ... [C]/[LLVM] RUN FAILED: FAIL: frame 6 hash mismatch
interp=07abf1d32614015a aot=636c9b5329098281`, `9 MISMATCHED FRAMES`,
`failed: test_fassoc_fixture`. Restored, the cart passes again.

### The seven gates (seed 7 `0x10C40DB5022A35A5`)

`cargo test --release` 382 + 195 = **577 passed, 0 failed** (3 ignored) ·
`test_state_gate.sh` **90/90** hashes + **9/9** snapshots, no re-record ·
`test_fp_rules.sh` PASS · `render_gate.sh --strict` ALL GREEN ·
`test_opt_render_modern.sh` PASS (RG10 0/4608) · `test_mosaic_hdrp.sh` PASS
(compact 10.955 ms against the 39.892 ms bar) · `test_turbo_rush_mosaic.sh`
PASS.

### Not proven / honest notes

- The fixture's own prose says `negz` must be `0x80000000` and `cmp` must be
  2041. Under the engine's canon law the answer is `negz = 0x00000000` and
  `cmp = 2009` (both measured at frame 6, both tiers). The differential proves
  the two tiers agree; it does not adjudicate the fixture's comments, which are
  stale relative to `canonF32`. Changing the law is a separate decision.
- The HDRP gate's timing bar is load-sensitive: beside two other gates the
  compact pass measured 42.924 ms (bar 39.892) and the gate failed; alone it
  measured 10.955 ms and passed. Nothing in this slice touches that pass.
- `run_diff.sh` is not one of the seven gates; it is the gate this slice
  unblocked, and it was run twice end to end.

---

## MESH-TRIANGLE SLICE (2026-12-14) — the `mesh` arm draws triangles, not the bound

| slice | commit | the number that proves it | gate |
|---|---|---|---|
| the mesh arm is one triangle per row | this commit | rows 151/152/167 -> **726/704/765** (mesh arm 4/6/6 -> 25/24/26 instances); 10,872 / 10,944 / 12,024 triangles in the meshes; seed 7 still `0x10C40DB5022A35A5`; RG10 parity **0 of 4,608** words with the triangle arm | `test_opt_render_modern.sh`, `test_turbo_rush_mosaic.sh` |

### What changed

A mesh row is now ONE TRIANGLE of the meshlet, in world space: `cx,cy,cz` =
v0, `p0..p2` = e1 = v1 - v0, `qx,qy,qz` = e2 = v2 - v0, `p3` = the octa16x2
FACE normal, and `r` = max(|e1|,|e2|) — the bound around v0, used ONLY by the
cone reject. It is never drawn; that was the bug. The arm is the two-sided
Möller–Trumbore solve, the same ops in the Zig kernel and in the WGSL twin
(`det != 0`, `u >= 0`, `v >= 0`, `u+v <= 1`, `NEAR < t <= FAR`).

`turbo_boot.zig` walks the mesh's own vertex list (the cart draws unindexed:
three vertices per triangle), transforms each triangle to world space with the
instance's yaw and translate, takes the face normal facing the eye, and
writes one row per triangle. The 4x4 is gone: a world-space triangle row has
nothing to place, so `plan_modern` sets no matrix arm and the emitters carry
no `mqMat4`.

`--corrupt-mesh-bound` is the revert lever: it draws the meshlet's bound row
again (one row per instance, the pre-slice arm) and keeps the same per-instance
token on that row. `--mesh-probe` measures one dash; `--dbg-mesh1` prints the
triangle and row counts.

### The pixel check I did NOT ship, and why

The road dash was to carry it: the dash is the cart's 24-triangle plate, the
coin's own shape. Measured on the final build, frame 150 and 299, one dash
(the nearest on-screen one, per-instance tag): the centre pixel reads the sky
or the road, `c=213,225,229` and `c=215,225,229` against the dash's own
`want=222,222,220` (d=9 both, because the horizon fog is white), and the runs
across that pixel are `w=153 h=174` and `w=123 h=6`. The dash is 0.16 x 0.43 x
0.03 world units lying flat, so at the camera's height it is almost edge-on;
its top face is a few pixels and its far copies are fog-blended into the sky.
In the bound arm the same probe reads `w=281 h=173` (frame 150). No leg built
from that measurement fails on one arm and passes on the other, so there is NO
dash pixel check in the gate. The arm is proven by RG10 parity (0/4,608 words
with the triangle solve), by the row and triangle counts above, and by the
unchanged state hash.

The traffic-body check is also left out: its sample area lands between cars
(w=10 h=23 at frame 150, sky at 299). That is my sample, not the car.

### Frame time, 300 frames, measured twice (the gate's two runs)

| arm | run 1 | run 2 |
|---|---|---|
| bound (pre-slice) | 131.303 ms (0.438 ms/f) | 125.341 ms (0.418 ms/f) |
| triangles (this) | 131.644 ms (0.439 ms/f) | 134.898 ms (0.450 ms/f) |

The frame loop's own clock (`turbo timing`) measures the SIM frame, not the
render; the totals above include the three rendered frames, so the render cost
is inside them.

### The seven gates

`cargo test --release` 382 + 195 = **577 passed, 0 failed** (3 ignored) ·
`test_state_gate.sh` **90/90** + **9/9**, no re-record · `test_fp_rules.sh`
PASS · `render_gate.sh --strict` ALL GREEN · `test_opt_render_modern.sh` PASS
(RG1 bytes, RG1 pixels, RG10 0/4608, all three corruptions caught; the 4x4 leg
now asserts NO arm needs one and the arm is the triangle solve; the WGSL
corruption lever now breaks the arm's miss branch) · `test_mosaic_hdrp.sh`
PASS (compact 10.976 ms vs the 39.892 ms bar) · `test_turbo_rush_mosaic.sh`
PASS (hash unchanged, six road pixels 0 codes).

### Open (content, not render)

CORRECTED (Q12): the ramps DO reach the draw list — 48 rows at frame 1801 —
and they paint pixels. What was broken is the NORMAL: every triangle row
shaded with a face normal about 90 deg off (the ramp measured 210,202,188
where its own law says 226,208,96). `writeTriRows` now writes the kernel's
octa form and the ramp pixel matches the law within 0 codes. The 300-frame
gate still has no ramp, because the cart spawns the first one at frame 900.

CORRECTED (Q13): the coin DOES draw, and it did before this slice. A 2401-frame
census (seed 7) counts t6 = 0/23/45/82/93/79/82/74/7 at frames 0..2400, and the
draw list holds 888 coin rows at frame 1201. The 300-frame window has none
because a coin spawns at y=400 and the cart's own gate (`c.y > 180`) holds it
back for ~500 frames. What WAS broken: the row builder's three arm keys (dash,
ramp, car) never named the coin's colour, so it fell through to the box arm and
the frame drew its BOUNDING BOX — one axis-aligned row, no spinning plate.
`TOK_COIN` now sends it down the triangle path; its own pixel matches the
frame's law within 0 codes (`--coin-probe`), and leg 2g pins it. Open: the coin
is still an 8-corner plate, not a disc (no cylinder asset with its axis on y,
and a disc's 64 rows/coin would press on MAX_ROWS = 4096).

CLOSED (Q14): the coin IS a disc now — 16 triangles (an 8-gon lens with its
face on local y), 16 rows per coin. The cart cannot carry the mesh: its draw
call is part of the state image, so a cart edit moves the pinned hash (measured
0x6BF35AE146349E5C for one changed number, 0x402F778178BA3CE1 for a new mesh
declaration). The row builder generates the disc from the instance's own AABB
instead, and the seed-7 hash stays 0x10C40DB5022A35A5. Budget measured at the
busiest frame (44 coins, f=1573): 704 coin rows, 1747 of MAX_ROWS 4096 (43%).

CLOSED (Q15): the traffic car has a real pixel check now (leg 2h). The old "car"
clause was not one: `probeRow` re-ran the shading law with a fixed normal and
compared it with its f64 twin (ROWPROBE expected 195,168,126 actual 195,168,127
— one code of f32/f64 rounding), and the row it took was a tree trunk
(0x8A5A33), not a car. The cars themselves are drawn correctly: 336 traffic
rows at frame 205, nearest painted body 29.5 units away, pixel 0 codes off the
frame's law (bar 2). `--corrupt-car` is the teeth.

The coin is an 8-corner box mesh (24 triangles, x=±0.160, y=±0.426, z=±0.031)
and this seed never draws it: `fn draw(c: Coin)` returns at `c.y > 180`, and
300 frames of the gated cart contain no row with the coin colour `0xFFC93C`.
The ramps (`0xFF9F1C`, the wedge) never reach the list either. A round coin
needs round geometry — a mesh change in the cart, not an arm change.

---

## INCLUDE IN `debug-json` (2026-12-14) — tool bug, fixed

| slice | commit | the number that proves it | gate |
|---|---|---|---|
| `lilac debug-json` splices `include` | this commit | split cart and flat cart give **byte-identical JSON**, `fns` order `spawn_at tick_bells update draw`; moving the directive to the end makes the same check fail by name | `test_front_ts.sh` (+2 checks) |

The error, exactly: `parse error at line 21:1: expected a top-level declaration (found Ident("include"))` on `demo/demo17.lila`.

The cause: the verb read the file with `read_source` and handed the raw
text to the compiler. `include` is a textual splice done by `include::load`
BEFORE lexing (`compiler/src/include.rs`), so the parser met the directive
line itself and rejected it. Every other source-loading verb already went
through the front door (`front::load_source`); this one did not.

The fix: `debug-json` now calls `front::load_source` and `compile_source`
with the cart's own directory as `base_dir`, and renders errors through
`diag::render_with_files` — the same path `build` uses, so diagnostics name
the real file and line.

The proof: `demo/test_include_order_split.lila` (one `include`) and
`demo/test_include_order_flat.lila` (the same statements written out at the
directive's place) must give the same JSON. `scripts/test_front_ts.sh` runs
both, compares byte for byte, and then corrupts a copy by moving the
directive to the end of the cart — the included functions then run after
`update`/`draw`, the JSON differs, and the step prints
`FAIL: include order — … does not match the flat cart`. The gate reports
2 include-order checks, 9 TypeScript examples, 9 rejections, 1 warning.

### Open

`lilac wavfit` errors on a silent `game.wav`. Not touched in this slice.

---

## SILENCE IN `wavfit` (2026-12-14) — tool bug, fixed

| slice | commit | the number that proves it | gate |
|---|---|---|---|
| `lilac wavfit` answers for a silent WAV | this commit | `game.wav` prints **peak 0, rms 0**, exit **0** (measured 0.000000 / 0.000000); a copy with one loud sample fails the same check by name | `test_front_ts.sh` (+2 checks) |

The error, exactly: `error: game.wav: wav is (near) silent`, exit 1.

The cause, checked: **not** a divide by zero, **not** a NaN, **not** an empty
peak search. `opt::audio::fit` has an explicit guard, `if peak < 1e-5 { return
Err(...) }` — a deliberate refusal. It exists for a good reason on the build
path (a silent sfx asset in a cart is a content bug the build report must
show), but the CLI reused `fit` for a verb that must inspect any valid WAV.

The fix: `opt::audio::levels()` measures peak (max |sample|) and RMS over the
mono PCM. `opt::audio::fit_any()` returns `FitOutcome::Silent(levels)` when the
peak is under the same bar, and `Fitted` otherwise. `wavfit` prints

```
game.wav: silent — peak 0 rms 0 (measured 0.000000 / 0.000000)
  no synthesis program: a silent file has nothing to fit
```

and exits 0. Nothing is invented: 0 is the measurement. `fit` keeps its guard,
so `build` behaves exactly as before.

The proof: `scripts/test_front_ts.sh` runs `wavfit game.wav` and requires exit
0, `peak 0`, `rms 0` and the word "silent". The corruption leg writes a copy
with one loud sample in the data chunk; the check then fails by name —
`FAIL: wavfit silent — exit 1 on …: error: … usable audio shorter than 6 ms`.
A silent check that cannot fail is not a check.

Gate: 9 examples, 9 rejections, 1 warning, 2 include-order checks, **2
wavfit-silence checks**.

### Open

None for these two verbs. The docs claim in `docs/ENGINE_MAP.md` ("Needs a
non-silent WAV", known gaps 10 and 11) is corrected in the same commit.

---

## SLICE (2026-12-14) — the spawn handle free (the "DROP after spawn" wall)

The wall is closed, and it was never a DROP bug. A statement `spawn` leaves
its handle cell on the value stack (the 6.2f push-only contract). The value
stack is TLS, not part of the hashed image, so nothing noticed until the depth
reached its 512-cell cap and `push` began DROPPING live values. `popFrame`
gave the callee's frame back but never the callee's stack window, so the leak
crossed every call boundary and grew without bound.

| slice | commit | the number that proves it | gate |
|---|---|---|---|
| the callee's stack window is freed at `popFrame` | this commit | `demo/spawn_free.lila`, 600 frames: interpreter = C = LLVM at `931f3028536551cf` (frame 0); runner stack `peak 3 last 0` (was `peak 511 last 509`); the reverted free fails by name at `frame 0 hash mismatch interp=f4a349b8fe8a133b aot=931f3028536551cf` | `scripts/test_spawn_stack.sh` |

### The divergence, measured (before the fix)

- Smallest cart: `init` spawns one `Dot`; `update` (one call per live entity
  per frame) spawns one more. Nothing else.
- `run_diff.sh demo/spawn_free.lila 600`: **frame 0** is the first frame that
  differs — `interp=f4a349b8fe8a133b aot=931f3028536551cf` (C tier). The LLVM
  tier agreed with the interpreter, so two tiers leaked and one did not.
- Live state at frame 0, dumped by a C probe against the same bridge:
  - interpreter: `live=509`, slots 509 / 510 / 511 `Dot.x = 0x00000000`
  - C AOT: `live=512`, slots 509 / 510 / 511 `Dot.x = 0x00000100` (1.0 in 8.8)
  - The differing field is `Dot.x` (tf[0], dense row offset 0, 32-bit 8.8
    fixed) on the three slots the interpreter never got to spawn, plus those
    slots' existence bits.
- The runner's own line: `stack: peak 511 last 509` (after: `peak 3 last 0`),
  and `score=508` vs `score=22528` at frame 299.

### The real cause

`vm.popFrame` restored `pc` but not `sp`. The C tier hid it: its vreg
epilogue writes `st->sp = sp0 + <model net>` at fn exit, so C trimmed the
cells the interpreter kept. **The compiled C tier was right and the
interpreter was wrong.** Fix: `callFn` records `sp_base[fp] = sp`, `popFrame`
restores `st().sp` from it (vm-internal array, not in the C ABI prefix, never
hashed, never snapshotted). This is a **missing free**, not a lifetime or
arena-slot bug: no entity slot was freed or reused wrongly — the entity rows
differed only because the spawn statement never ran.

### Why the per-statement DROP still does not ship

Emitting `OP_DROP` after `Stmt::Spawn` makes the statement stack-neutral and
is the compiler-side fix. It cannot land yet: the state hash covers the
decoded CODE region, so one inserted instruction moves `diff_core`'s whole
instruction tail. Measured with the DROP in: state gate first difference
`diff_core` frame 0 (golden `1c4f4bc187d14793`); snapshot diff **121 bytes,
all inside `.code`** (base `0xB0000`), starting at instruction 109 — the
inserted DROP. Entity rows and globals were byte-identical. Re-recording is
not allowed, so the fix is the runtime free. Narrowing the hash away from
CODE is the parked `2d` move and needs the owner.

### Not proven

- A single call that spawns more times than the stack has room for still
  grows within that call; the free is at the call boundary.
- The wasm tier is not in the differential (no browser harness for this cart).

### Gates after the fix

`cargo test --release` **382 + 195 = 577 passed, 0 failed** (3 ignored) ·
`test_state_gate.sh` **90/90** hashes + **9/9** snapshots, no re-record ·
`test_fp_rules.sh` PASS · `test_front_ts.sh` PASS · `render_gate.sh --strict`
ALL GREEN · `test_opt_render_modern.sh` PASS (RG10 0/4608) ·
`test_mosaic_hdrp.sh` PASS (WGSL 900,000 bytes, diff 0) ·
`test_turbo_rush_mosaic.sh` PASS (seed 7 `0x10C40DB5022A35A5` twice) ·
`run_diff.sh --all` **PASS 31, FAIL 0** · `test_spawn_stack.sh` PASS (2 legs).

---

## SLICE (2026-12-14) — the flood demo reaches the drawq stage and draws

`render_demo_flood` drew nothing. It was not a render bug and not a missing
drawq call: the cart declared a 64-row orbs ring and submitted 100 orbs.
The 65th append was refused at the DRAWQ WRITE, the plane latched, and
`engine.frame` skipped the whole analytic leg (its own `overflowed()` guard),
so zero rows were staged and the run exited 4 before any frame was written.

| slice | commit | the number that proves it | gate |
|---|---|---|---|
| the flood demo's ring fits its own scene (192, not 64) | this commit | `render_demo_flood.lila`, 30 frames: **109 rows** at the drawq write (100 orbs + 4 beams + 4 walls + 1 spark), `overflow slot -1`, 96x64 frame with **2503 distinct colours**, exit 0; 900 frames stay at 109 rows. Corruption (ring back to 64): 109 submitted / 73 accepted / **36 refused**, exit 4, latch at slot 0, no dump | `scripts/test_auto_render.sh` (leg 4 + 4b) |

### Per-stage numbers (measured, 1 frame, before the fix)

| stage | rows in | rows out | where the rest died |
|---|---|---|---|
| drawq write (capture) | 109 | 73 | **36 orbs refused by the 64-row ring** |
| analytic staging (`buildFromDrawq`) | 73 | **0** | the engine skips the leg when the plane overflowed |
| cull / tile clamp / tangent cone | 0 | 0 | those stages belong to the modern Mosaic kernel, which this cart's drawq feed does not call — 0 rows reached them |
| frame written | 0 | 0 px | the runner exits 4 before the dump and the PPM |

Per slot: orbs `100/64/36`, beams `4/4/0`, walls `4/4/0`, sparks `1/1/0`
(submitted/accepted/refused). After the fix the same cart is 109/109/0, and
the frame is 96x64 at 2503 distinct colours. The overflow cart
(`render_demo_overflow.lila`, 2 orbs against a 1-row ring) is `2/1/1`, exit 4.

### Root cause, one sentence

The demo's declared ring was smaller than its own scene, so the drawq write
refused 36 of its rows and the latch made the engine discard the other 73.

### What changed

- `demo/render_demo_flood.lila`: `prim sphere orbs (192)`, `max_prims: 320`
  (the sum of the rings must not exceed the plane budget). It is now the
  POSITIVE stress case (109 rows a frame, all drawn).
- `demo/render_demo_overflow.lila` (new): 2 orbs against a 1-row ring — the
  overflow law keeps a cart that cannot accidentally be sized to fit.
- `scripts/render_demo_e2e.sh` leg 1/4 now runs that cart (same assertion:
  exit 4 + the named latch).
- `runtime/src/drawq_plane.zig`: per-slot `attempts` / `refusals` counters
  (vm-internal statics, never hashed, wiped per frame). The plane's own law:
  `attempts == counts + refusals`.
- `runtime/src/runner.zig`: a refused frame now prints the DRAWQ WRITE stage's
  own numbers — `drawq plane: rows submitted N, accepted N, rejected N — per
  slot submitted/accepted/rejected: …` — instead of only the latch line.
- `scripts/test_auto_render.sh` leg 4 + 4b: the flood cart must run clean with
  a nonzero row count and a non-empty frame; the same cart with a 64-row ring
  must fail by name at slot 0 with 109/73/36 and write no dump. The leg checks
  that its own `sed` changed the file (no vacuous corruption).

### Not proven / found on the way

- The tile clamp and tangent-cone stages are the modern Mosaic kernel's; this
  cart's rows take the analytic feed (`buildFromDrawq`/`frameFromDrawq`), so
  no row reaches them in either state. 0 is measured, not assumed.
- `scripts/render_demo_e2e.sh` stops at leg 3/4 in this checkout because
  `runtime/src/test_render_demo.zig` is absent from the tree (pre-existing;
  leg 1, the one this slice changed, passes).
- The frame was opened: horizon, ground, four capsule beams, the glow spark
  and the orb specks. The orbs are small at that distance; the demo's framing
  is unchanged by this slice.

### Gates after the fix

`cargo test --release` **382 + 195 = 577 passed, 0 failed** (3 ignored) ·
`test_state_gate.sh` **90/90** hashes + **9/9** snapshots · `test_fp_rules.sh`
PASS · `test_front_ts.sh` PASS · `render_gate.sh --strict` ALL GREEN ·
`test_opt_render_modern.sh` PASS (RG10 0/4608) · `test_mosaic_hdrp.sh` PASS ·
`test_turbo_rush_mosaic.sh` PASS (seed 7 `0x10C40DB5022A35A5` twice) ·
`run_diff.sh --all` **PASS 31, FAIL 0** · `test_auto_render.sh` **30 checks**
PASS · `test_spawn_stack.sh` PASS · `test_ts_drawq_arena.sh` PASS.

---

## SLICE (2026-12-14) — Q5: HUD text in the modern plane

The modern plane had no text path, so a HUD was impossible. It has one now:
a GLYPH arm (kind 6) that tests a lane's own pixel against a 5x7 glyph cell,
in the Zig kernel and its WGSL twin.

| slice | commit | the number that proves it | gate |
|---|---|---|---|
| the HUD draws through the plane's glyph arm | this commit | turbo_rush seed 7, frame 150: **14 glyph rows** submitted, `spdK=119`; PPM 512x384 with the F's first cell at **(6,6) = (255,255,255)** and the K at **(6,26) = (255,210,63)**; 528 white + 324 amber glyph pixels top-left; seed 7 still **`0x10C40DB5022A35A5`**; RG10 parity **0 of 4,608** words with **19 glyph cases, 15 hitting** | `test_turbo_rush_mosaic.sh` (2f + 2g), `test_opt_render_modern.sh` |

### The font (one table, no second one)

`runtime/src/engine.zig`'s **`glyph5x7`** — the 5x7 bitmap table (A–Z, 0–9,
`.` `-` `:` `%` space; each row 5 bits, bit 4 = leftmost). It is the table the
UI labels draw into `ui_text_px` and the PPM writer overlays. v95 made it
`pub`; `turbo_boot` reads THAT table and the kernel only tests the bits.

### The row (spec, not a hand-kept list)

`spec/render_spec.toml` gained ONE `[[primitive]]` (`glyph`, wire 10,
`analytic = false`, `bin_strategy = screen_rect`) and ONE `[[drawq_kind]]`
(`glyph`, id 6). `cargo build` regenerated the registries (SPEC_HASH
`0x2bf1df7670834672`). A text row is a 64-byte row: `cx,cy` = the cell's
top-left in SCREEN pixels, `cz` = pixels per font pixel, `rgba` = the colour,
`p0` = bits 0..31, `p1`'s low 3 bits = bits 32..34. `mqTextLane` returns
`MQ_TEXT_T` (0.25 — in front of MQ_NEAR, so the HUD wins the winner law) or
the one miss sentinel. The caller composites a glyph hit as its EXACT colour
(no shading, no fog, no tone map) — a HUD is not a lit surface.

The parser's `prim` vocabulary now comes from the generated
`PrimKind::from_name` / `PrimKind::ALL` instead of a hand-kept `match` (the
manifest's own doctrine), so a new primitive is one spec block.

### Measured numbers (seed 7, 512x384)

| frame | glyph rows | spdK (km/h) | white px top-left | amber px top-left |
|---|---|---|---|---|
| 0 | 10 (`FRAME 0`, title: speed 0) | 0 | 420 | 260 |
| 150 | 14 (`FRAME 150`, `KPH 119`) | 119 | 528 | 324 |
| 299 | 13 (`FRAME 299`, `KPH 92`) | 92 | 520 | 300 |

The speed is the sim's own `spdK` global (Q24.8, printed /256), read by
declaration order and printed by the boot (`HUDG … spdK=`), so a drifted
ordinal is visible. Timings: f0 0.728 ms, f150 0.418 ms, f299 0.405 ms;
300 frames 120.017 ms = **0.400 ms/frame**.

### Proof (and its corruption legs)

- `test_turbo_rush_mosaic.sh` 2f: the HUD run exits 0, frame 150 submits
  **rows=14 glyphs=14**, and the PPM carries white at (6,6) and amber at
  (6,26) at frames 0, 150 AND 299, with ≥100 white and ≥50 amber pixels.
- 2g CORRUPT: `--corrupt-glyph` blanks every glyph's bits while the rows STILL
  reach the plane (`rows=16`, `corrupt=true`). The same pixel check then
  fails **by name** (`FAIL: HUD pixel check … not white`) and 0 white pixels
  remain — so 2f cannot pass without real ink.
- `test_opt_render_modern.sh`: the glyph arm exists in both kernels, the WGSL
  dispatches kind 6, and RG10 is **diff=0 of 4,608 words** over 96 cases of
  which **19 are glyph rows and 15 hit** (an all-miss set would agree
  trivially). Corrupting the WGSL arm still reports 31 words of difference.

### NOT proven / limits

- One row per glyph, one colour per row: no kerning, no per-pixel alpha.
- The glyph cell is screen space: it does not occlude in 3D — it is an overlay
  by construction (and drawn last).
- The HUD's speed comes from one global by DECLARATION ORDER (spdK is the
  10th in `turbo_rush_sim.lila`'s `global {}` block). A cart that reorders its
  globals moves it; the boot's `HUDG spdK=` line makes that visible.
- No state hash, snapshot or golden was re-recorded: 90/90 + 9/9 unchanged,
  and seed 7 stays `0x10C40DB5022A35A5`.

### Gates after the fix

`cargo test --release` **382 + 195 = 577 passed, 0 failed** · state gate
**90/90** hashes + **9/9** snapshots · `test_fp_rules.sh` PASS ·
`test_front_ts.sh` PASS · `render_gate.sh --strict` **ALL GREEN** ·
`test_opt_render_modern.sh` PASS (RG10 0/4608, 19 glyph cases / 15 hits) ·
`test_mosaic_hdrp.sh` PASS · `test_turbo_rush_mosaic.sh` PASS (2f/2g green) ·
`test_auto_render.sh` 30 checks PASS · `run_diff.sh --all` **PASS 31, FAIL 0**
· `test_spawn_stack.sh` PASS · `test_ts_drawq_arena.sh` PASS.

## SLICE (2026-12-14) — Q7: the demo carries its buffer, and the buffer is
## read beside the `.gltf`

### Measured first (before any edit)

- The demo's own forge, from the tree: **exit 0**, and `game.lilapak`
  `f30ca7ee31a6ae9d…`, `game.lilamanifest` `497a868561df5221…`,
  `game.forgepack` `2b0f319d56897516…` — **byte-identical** to the committed
  files. The demo was never broken: its scene is `multirig.glb` (buffer in the
  GLB BIN chunk) and `multirig.gltf` embeds the same buffer as a `data:` URI,
  so **none of the demo's own files name `multirig.bin`**.
- The one real reference was `synth::tests::multi_skin_selection_cartridges
  _both_rigs`, marked `#[ignore]` "needs …multirig.bin, which the zip does not
  carry". Run with `--ignored` it **failed** (test binary exit 101):
  `panicked at src/synth.rs:2294: called Result::unwrap() on an Err value:
  "line 1: mesh 'leg': multirig.gltf: gltf: buffers[0].uri 'multirig.bin':
  cannot read 'multirig.bin': No such file or directory (os error 2)"`.
  The test **writes its own** `multirig.bin` next to its own `multirig.gltf`,
  so the ignore reason was stale and the failure was not a missing fixture.

### Root cause, one sentence

`lower_meshes` read the mesh bytes through `base_dir.join(file_path)` but then
shadowed `p` with `Path::new(&file_path)`, and the glTF buffer resolver takes
`p.parent()` — so for a bare declared name (`multirig.gltf#Leg`) the buffer
directory was `""`: an external buffer URI was read from the **process working
directory**, and the same scene loaded or failed depending on where the tool
was started.

### What changed

- `compiler/src/synth.rs`: keep the RESOLVED path
  (`let resolved = base_dir.join(&file_path); let p = resolved.as_path();`);
  the read error now prints the resolved path. The `#[ignore]` on that test is
  removed — it passes.
- `demo/forge_multirig/multirig.bin` **shipped**: 1184 B, sha256
  `b1e61fa15895bc3d764cecec6a6f3f8f36c48e700179220a1add124293e4f5ec`. It is
  decoded from the demo's own `multirig.gltf` buffer data URI (its
  `byteLength` is 1184, asserted), never invented; two extractions agree byte
  for byte. A `.gltf` that names it forges the SAME pak hash as the GLB —
  `f30ca7ee…` — so it is exactly this scene's buffer.
- `scripts/test_forge_fixture.sh` (new gate, **17 checks**): corruption first,
  positive forge, pinned output hashes, external-buffer leg from a foreign CWD.

### The missing-input behaviour (measured, already honest)

- `multirig.glb` renamed away (asserted gone) → **exit 1**, `forge error:
  multirig.glb: No such file or directory (os error 2)`.
- `multirig.bin` deleted (asserted gone) → **exit 1**, `forge error:
  multirig.gltf: gltf: buffers[0].uri 'multirig.bin': cannot read
  'multirig.bin': No such file or directory (os error 2)`.
- No empty frame and no silent skip, so no new error path was needed; the new
  gate pins both messages and their non-zero exits.

### NOT proven / limits

- `scripts/v62_negtest.sh` **cannot run in this checkout**: it needs
  `scripts/gen_v62_fixture_multirig.py` and `scripts/multirig_probe.c`, which
  the zip does not carry. Its probe legs were therefore not run; the new gate
  covers the same demo through the CLI instead.
- The demo's cart draws nothing (`multirigpak.lila` is an idle sidecar: the
  runner reports no analytic plane and writes no PPM), so the "named frame
  with named pixels" leg does not exist for it. The proof is the byte-identical
  forge output, not a picture.
- The buffer URIs are still not percent-decoded (named rejection, unchanged).
- The tracked `runtime/runner` in HEAD was older than the sources when that
  slice was written: with that binary `test_turbo_rush_mosaic.sh` failed its
  HUD legs (`no HUDG line`, `no corrupt=true`). It is refreshed as of
  `584f79b` (sha256 `6fddc3d9…`) and `scripts/test_runner_fresh.sh` now tests
  the COMMITTED bytes, so the trap cannot come back silently.

### Gates after the fix

`cargo test --release` **383 + 195 = 578 passed, 0 failed, 2 ignored** (0 lib
ignored) · state gate **90/90** hashes + **9/9** snapshots (seed 7
`0x10C40DB5022A35A5`, no re-record) · `test_fp_rules.sh` PASS ·
`render_gate.sh --strict` **ALL GREEN** · `test_opt_render_modern.sh` PASS
(RG10 0/4608, 19 glyph cases / 15 hits) · `test_mosaic_hdrp.sh` PASS ·
`test_turbo_rush_mosaic.sh` PASS (2f/2g green) · `test_auto_render.sh` 30
checks PASS · `test_forge_fixture.sh` **17 checks ALL GREEN**.

## SLICE (2026-12-14) — Q8: the flat solids list says its cap out loud

### The cap, exactly where it was

`runtime/src/engine.zig`: `const MaxSolids = 256` with three static planes —
`solids: [256][5]i32` (x, y, w, h, rise in pixels, 5120 B), `solids_type`
(1024 B) and `solids_slot` (1024 B). `buildSolids()` walked every live entity
and, at the 257th solid, the guard `n_solids < MaxSolids` simply stopped
writing. Nothing else happened.

### Measured before (no edit, seed-less probe carts)

- 256 plates (255 dummies + 1 target as the LAST entry): `ray: slot=0
  hit=255 dist=100`, **exit 0**.
- 300 plates: `ray: slot=0 hit=-1 dist=-1`, **exit 0**, **no message**.
  The ray can only see the 300th plate, so the miss is the drop: entries
  257..300 were **silently discarded** — not wrapped, not refused, no crash.

### The fix: raise the cap AND refuse loudly above it

`MaxSolids` is now **1024** (two full 512-slot types). The storage is module
statics OUTSIDE `c.mem` (28 KB when full), so it is not part of the state
hash and no golden moves. Above the cap the law is now loud, exactly like the
drawq ring: `buildSolids()` counts every solid it sees, `c.solids_overflow`
carries the count requested, `frame()` returns at `engine.zig:167` (before
rays, movers and the draw), and the runner prints one line and exits **5**:

`solids list: OVERFLOW latched (1025 solids requested, cap 1024) — the flat
solids list is full; a solid beyond the cap would be dropped from collision
and rays`

The runner's `--max-solids N` shrinks the cap for one run (prints
`DIAG: solids cap overridden to N`) so the gate can prove the refusal fires
on a cart that otherwise passes.

### Measured after

| cart | solids | exit | line |
|---|---|---|---|
| `demo/solids_cap.lila` | 300 | 0 | `ray: slot=0 hit=299 dist=100` |
| same, `--max-solids 300` | 300 | 0 | `hit=299` (cap inclusive) |
| same, `--max-solids 1` | 300 | **5** | `OVERFLOW latched (300 solids requested, cap 1)` |
| generated two-type cart | 1024 | 0 | 0 spawns denied, no latch |
| generated three-type cart | 1025 | **5** | `OVERFLOW latched (1025 solids requested, cap 1024)` |
| generated one-type cart | 256 | 0 | `hit=255` (unchanged) |

`docs/ENGINE_MAP.md` section 8 now carries the law, the place, the size, the
28 KB of storage, the exit code and the inclusive boundary;
`docs/ENGINE_NOTES.md` and the limits list above match it.

### Proof

`scripts/test_solids_cap.sh` — **12 checks, ALL GREEN**: the corruption leg
first (`--max-solids 1` must exit 5 and name `300 solids requested, cap 1`,
with the override's own DIAG line asserted before the run), the 300-solid
payoff (the ray reaches the LAST entry, `hit=299`), the at-cap cart (1024,
exit 0, 0 spawns denied), one over (1025, exit 5, named) and the inclusive
boundary (`--max-solids 300` on the same cart, exit 0, `hit=299`).

### Found on the way (NOT fixed, not diagnosed)

A `spawn` written AFTER a 512-iteration `for` loop staged stale arguments:
the probe's ray printed `o=(503,504) d=(511,1) max=1` instead of the authored
`o=(0,0) d=(1,0) max=120` (exit 0, 0 spawns denied). The same cart shape with
299 iterations, or with the probe spawned FIRST, printed the authored values.
Recorded here only; it is a frontend/staging question for its own slice.

### Gates after the fix

`cargo test --release` **383 + 195 = 578 passed, 0 failed, 2 ignored** · state
gate **90/90** hashes + **9/9** snapshots (seed 7 `0x10C40DB5022A35A5`, no
re-record) · `test_fp_rules.sh` PASS · `render_gate.sh --strict` ALL GREEN ·
`test_opt_render_modern.sh` PASS · `test_mosaic_hdrp.sh` PASS ·
`test_turbo_rush_mosaic.sh` PASS · `test_auto_render.sh` 30 checks PASS ·
`test_forge_fixture.sh` 17 checks PASS · `test_solids_cap.sh` **12 checks
ALL GREEN**.

## SLICE (2026-12-14) — Q8b: the tracked `runtime/runner` matches its code

### Measured first (clean tree of HEAD, no build)

`git archive 1ffdd6a` into a fresh directory (the clone of this repo fails
with an access-rights error, so the archive is the clean checkout), the
prebuilt compiler copied in because `compiler/target/` is not tracked, and
`test_turbo_rush_mosaic.sh` run with the COMMITTED binary
(`877f1234…`, 8047360 B): **exit 1** —

- `FAIL: no HUDG line at frame 150`
- `FAIL: frame 150 did not submit 14 glyph rows (got: none)`
- `FAIL: the HUD printed no speed at frame 150 (spdK=none)`
- `FAIL: the --corrupt-glyph lever did not land (no corrupt=true in '')`
- `FAIL: the corrupt run submitted no glyph rows — the rows must still reach the plane`

The binary simply predates the glyph arm. The sources were never wrong.

### The refresh (`584f79b`, binary only)

`bash scripts/build_engine.sh mem_mb=2` from the same sources: the tracked
runner becomes **8081936 B, sha256 `6fddc3d9…`**. Two builds in the same
directory are **byte-identical** (`cmp` clean). A build of the same sources in
ANOTHER directory differs in **1303595 bytes**: the binary embeds its build
path (`/workspace/…/lila_engine` vs `/tmp/clean_new/lila_engine`, 32 bytes of
size difference), so byte equality across directories is not expected and not
claimed. Behaviour is identical: the clean archive of `584f79b` passes the
HUD gate with the committed bytes (`HUDG f=150 rows=14 glyphs=14 spdK=119
corrupt=false`) and a fresh build in that same directory prints the same two
lines (`… corrupt=false` / `… corrupt=true`).

### The anti-rot check (`scripts/test_runner_fresh.sh`, 5 checks)

It extracts the runner **as committed** (`git show HEAD:lila_engine/runtime/runner`,
so the working tree cannot mask the problem), runs it on the HUD gate's own
cart at `--frames 300 --dbg-rows`, and demands
`HUDG f=150 rows=14 glyphs=14 spdK=<n> corrupt=false` plus, with
`--corrupt-glyph`, `HUDG f=150 rows=<n> glyphs=<n> spdK=<n> corrupt=true`.
Teeth: the identical checks run against the pre-refresh blob (`584f79b^`,
sha256 `877f1234…`) and MUST fail; the two blobs are asserted different first,
so the teeth leg cannot pass vacuously. Measured: the old blob is refused by
name (`no clean HUDG line at frame 150`), the committed blob prints both lines.

**What it cannot catch:** drift that leaves the glyph arm intact (a later fix
missing from the binary still prints both lines — only a rebuild-and-compare
would see that, and this check deliberately does not rebuild), and it says
nothing about the other tracked binaries (`web/lila.wasm`,
`runtime/wasm.wasm`).

### Gates after the refresh

`cargo test --release` **383 + 195 = 578 passed, 0 failed, 2 ignored** · state
gate **90/90** hashes + **9/9** snapshots (seed 7 `0x10C40DB5022A35A5`, no
re-record) · `test_fp_rules.sh` PASS · `render_gate.sh --strict` ALL GREEN ·
`test_opt_render_modern.sh` PASS · `test_mosaic_hdrp.sh` PASS ·
`test_turbo_rush_mosaic.sh` PASS (with the refreshed binary) ·
`test_auto_render.sh` 30 checks PASS · `test_forge_fixture.sh` 17 checks PASS ·
`test_solids_cap.sh` 12 checks PASS · `test_runner_fresh.sh` **5 checks ALL
GREEN**.

## SLICE (2026-12-14) — Q8c: a spawn after a long loop, and the value stack's law

### The smallest cart (`demo/loop_spawn_args.lila`)

`for (i: 0..512) { spawn Wall {...} }` then one `spawn Probe` whose five ray
cells are the distinct sentinels `11, 22, 1, 0, 120`. `--probe` prints every
argument the tray reads (`o=`, `d=`, `max=`), so a shift is visible in one
line.

### Measured before (exit 0 every time, nothing denied)

`stack: peak` was **N + 11** for N loop spawns (100 → 111, 300 → 311, 500 →
511): one cell per iteration.

| N | ray line printed | exit |
|---|---|---|
| 300 | `o=(11,22) d=(1,0) max=120` (authored) | 0 |
| 500 | `o=(11,22) d=(1,0) max=120` | 0 |
| 501 | `o=(11,22) d=(1,0) max=120` (peak 512) | 0 |
| 502 | **no ray line at all** — the `max` cell was dropped, so `dist` read 0 | 0 |
| 503 | `o=(1,1) d=(11,22) max=1` | 0 |
| 504 | `o=(503,1) d=(1,11) max=22` | 0 |
| 505 | `o=(503,504) d=(1,1) max=11` | 0 |
| 510 / 511 / 512 / 513 | `d=(509,1)` / `d=(510,1)` / `d=(511,1)` / `d=(-1,1)` | 0 |

So it starts at **502 iterations** (501 is the last correct one) and never
stops: the window shifts by one for every extra spawn.

### Root cause

`vm.zig` `push` refused NEW values once `sp` reached `STACK_SIZE` (512) and
dropped them in silence. The stack fills because a statement `spawn` leaves its
result — the entity handle — on the value stack: the per-statement `OP_DROP` is
parked, because the state hash covers the decoded CODE region (measured before:
121 bytes inside `.code`, `diff_core` frame 0). So one CALL leaves one cell per
spawn statement, and a loop leaves one per iteration.

This is the same class as Q3: Q3 restored the caller's window at the CALL
boundary (`sp_base` + `popFrame`); the residual — "a single call that spawns
more times than the stack has room for still grows within that call" — is what
this cart reaches.

### Which tier was wrong

Both. `scripts/run_diff.sh demo/loop_spawn_args.lila 5` on the 512-iteration
cart: **PASS 1, FAIL 0** — the interpreter, C and LLVM tiers produce the SAME
(the garbage `ui_ray` cells are hashed), so the defect is upstream of the
tiers, in the shared value-stack write.

### The fix (loud law, no wider buffer)

- `core.zig`: `stack_cap` (512 = `STACK_SIZE`; the runner's `--stack-cap N`
  can only SHRINK it) and `stack_overflow` (0 = clean, else the `sp` at the
  first refusal). Module state — never hashed, never snapshotted.
- `vm.zig` `push`: a refused push latches `stack_overflow` instead of dropping
  the value in silence.
- `engine.zig`: `frame()` returns right after the update sweep when the latch
  is set — before physics, rays and draw (no partial frame).
- `runner.zig`: `--stack-cap N` (prints a `DIAG:` line) and the refusal:
  `stack: OVERFLOW latched (value stack full at 512 of 512 cells) — a statement
  spawn leaves its handle cell on the stack, so one call may leave at most 512
  cells; every value pushed after that is gone` → **exit 6**.

| cart | before | after |
|---|---|---|
| 300 iterations | exact line, exit 0 | exact line, exit 0 (peak 311) |
| 501 iterations | exact line, exit 0 | exact line, exit 0 (peak 512) |
| 502 / 511 / 512 / 513 | garbage values or no ray line, exit 0 | **exit 6**, named, no ray line |
| 501 + `--stack-cap 4` | n/a | **exit 6**, `full at 4 of 512 cells` |

**511/512/513 cannot print correct arguments** with this fix: the cells to hold
them do not exist because the handles took them. Correcting that needs the
parked hash move (narrow the hash off CODE) so the `OP_DROP` can be emitted — a
wider stack would only move the same corruption further away.

### Proof

`scripts/test_loop_spawn_args.sh` — **21 checks, ALL GREEN**: the lever first
(`--stack-cap 4` must exit 6 and name the cap, its DIAG line asserted before
the run), 300 and 501 exact (`ray: slot=0 hit=-1 dist=-1 o=(11,22) d=(1,0)
max=120`), 502/511/512/513 exit 6 with the named line and NO ray line, and the
demo cart at 512 refusing the same way.

### Interaction found (fixed in the same slice)

`test_solids_cap.sh`'s at-cap and over-cap carts spawned 1024/1025 solids in one
`init` call, which the new stack law refuses (exit 6). Those carts now spread
their spawns over frames (32 per call, 40 frames) — the solids gate is green
again with the same numbers (1024 → exit 0, 1025 → exit 5).

### Gates after the fix

`cargo test --release` **383 + 195 = 578 passed, 0 failed, 2 ignored** · state
gate **90/90** + **9/9** (seed 7 `0x10C40DB5022A35A5`, no re-record) ·
`test_fp_rules.sh` PASS · `render_gate.sh --strict` ALL GREEN ·
`test_opt_render_modern.sh` PASS · `test_mosaic_hdrp.sh` PASS ·
`test_turbo_rush_mosaic.sh` PASS · `test_auto_render.sh` 30 checks PASS ·
`test_forge_fixture.sh` 17 checks PASS · `test_solids_cap.sh` 12 checks PASS ·
`test_runner_fresh.sh` PASS · `test_loop_spawn_args.sh` **21 checks ALL
GREEN** · `run_diff.sh --all` **PASS 31, FAIL 0**.

## SLICE (2026-12-14) — Q8d: the tracked wasm twins, and the parked DROP's price

### Measured before (the trap, and why nothing saw it)

Both tracked blobs were `735a5c99…` (345,229 B). The only consumer that runs
here is `node scripts/wasm_abi_test.mjs` (the same file `v49_negtest.sh` GATE 2
runs): on the committed pair it printed **`wasm ABI 6 pool + pack addressing:
241 passed / 0 failed`**, exit 0. So the pair was stale and green at the same
time — there was no freshness gate for either file.

### Rebuilt (no source change)

`bash scripts/build_engine.sh mem_mb=2` (ReleaseSmall, default profile) writes
`runtime/wasm.wasm` and copies it to `web/lila.wasm`. Both are now
**`4075fd25…`, 354,847 B** (+9,618 B).

- Two builds in `runtime/` → byte-identical.
- A build written elsewhere (`-femit-bin=/tmp/wtest.wasm`, same sources) →
  byte-identical too: the wasm module does not embed its build path. (The
  native runner does — that is why its gate checks behaviour, not bytes.)

Commit `251e243` is the two blobs and one ledger line, nothing else.

### Proof after the commit

Clean `git archive 251e243` → `web/lila.wasm` and `runtime/wasm.wasm` both
`4075fd25…`; `node scripts/wasm_abi_test.mjs` in that archive (with the
gitignored `lilac` copied in) → **241 passed / 0 failed**. A tree that has
never seen my working copy loads the committed bytes and passes.

### The gate

`scripts/test_wasm_fresh.sh` — **7 checks ALL GREEN**: the fresh build's sha;
the twins are one build; `web/lila.wasm` matches a build of these sources;
`runtime/wasm.wasm` matches; teeth (the pre-refresh blob `735a5c99…`, read from
`7fd5f80`, differs from the fresh build); teeth (`the committed wasm is older
than these sources` refuses the old blob by name); functional (the committed
bytes pass the ABI test, 241/0 — labelled, because the old blob passed it too).
It reads the committed bytes with `git show`, never the working tree.

### The parked root fix (the DROP): its exact price, for Sanad

**What moves.** One `OP_DROP` after each statement `spawn`, i.e. the decoded
CODE region only. Measured in the Q3 slice on `diff_core`: the frame-0
snapshot differs by **121 bytes, all inside `.code`** (base 0xB0000) from
instruction 109; entity rows and globals are byte-identical.

**Which goldens.** `runtime/state_golden.txt` holds 3 carts × 30 samples =
**90 hashes**; `runtime/snapshot_golden.txt` holds 3 carts × 3 frames =
**9 snapshots**. Statement spawns in those carts: `diff_core` 2,
`test_states_fixture` 1, `micro` **0** — `micro`'s code bytes cannot change, so
its chain cannot move. The re-record is therefore **60 of 90 hashes and 6 of 9
snapshots** (derived from the cart sources; `diff_core`'s move is the measured
121 bytes). The gate keeps its shape: same 90/90 + 9/9 counts, same seed-7
watch, new numbers.

**What it buys.** A call may spawn as many times as the entity cap allows and
the value stack does not grow: 511/512/513 spawns then carry exact arguments,
and the silent-drop class closes for good. The 512-cell latch stays as a
backstop for deep expression nesting.

## SLICE (2026-12-14) — Q9: one area per cart was a latent limit

### What the law really was

An area is an entity property (`area: w, h` → `ui_area_w/h`, plus
`ui_on_enter/leave`), and `areaPass` already walked EVERY area box each
frame. What it did not have was an inside edge per box: `signal.in_area` was
ONE bit per candidate entity (`u8`), shared by every box.

Measured with `--probe` (`area:` lines, 60 frames):

| cart | box 0 | box 1 | exit |
|---|---|---|---|
| `demo/two_areas.lila` (overlapping, mover enters both then leaves) | `enter=1 leave=6` | `enter=5 leave=0` | 0 |
| `demo/two_areas_apart.lila` (disjoint, one crossing each) | `enter=27 leave=24` | `enter=24 leave=27` | 0 |
| `demo/move_slide.lila` (one box) | `enter=1 leave=1 last=0` | — | 0 |

So the answer to "what happens with a second area today" is: **nothing
refuses or crashes** — the boxes share the bit, the second box loses its
crossings, and once a mover is inside only one box the pair emits a false
enter/leave EVERY frame. Silent, exit 0, no message.

### The decision: allow several, with a named cap of 32

Cheap, and it moves no hashed byte: `signal.zig` has always lived outside
`c.mem` for exactly this reason. The latch is a `u32` bitmask per candidate
and box *k* (dense index, slot order) owns bit *k*, so 32 boxes are the
natural width; a per-pair byte array would be 32 KB. A scene-graph area
model would be a much bigger change than the cart format needs.

- `signal.in_area`: `[N]u8` → `[N]u32`.
- `engine`: a prepass builds the dense box list; `MAX_AREAS = 32`;
  `--area-cap N` can only shrink it; `c.area_overflow` latches the count;
  `frame()` stops right after `areaPass()` (no partial frame).
- `runner`: `areas: OVERFLOW latched (N area boxes requested, cap 32) — the
  inside latch is one bit per box, so a box above the cap would never fire
  enter/leave; a cart may declare at most 32 area box(es)` → **exit 7**.

Measured after: `two_areas` **1/1 and 1/1**, `two_areas_apart` **1/1 and
1/1**, `move_slide` unchanged (`slot=0 enter=1 leave=1 last=0`), all exit 0.
`demo/many_areas.lila` (33 boxes) → exit 7, `(33 area boxes requested, cap
32)`. `--area-cap 1` on `two_areas` → exit 7, `(2 area boxes requested, cap
1)`, and no `area:` line.

### Proof

`scripts/test_two_areas.sh` — **10 checks ALL GREEN**: the lever first (its
`DIAG:` line asserted, then exit 7 by name, then "no area line on the refused
run"); both cart cases exact; one box unchanged to the character; 33 boxes
refused by name; teeth last (a temp build with the old shared bit reads
`1/6` and `5/0`, so check 1 would fail by name).

Nothing hashed moved: state gate 90/90 + 9/9, seed 7 `0x10C40DB5022A35A5`.

## SLICE (2026-12-14) — Q10: fuzz the TypeScript front end

### What the fuzzer is

`scripts/fuzz_front_ts.py` writes `demo/fuzz/corpus/` from a fixed seed
(**20261214, 200 files**), so every run is the same file list. Each file runs
three steps in order: `lilac front` (no crash), `lilac front --emit-lila`
(text produced), `lilac build` (the text compiles). A panic, a hang, or a
result that disagrees with `demo/fuzz/expected.tsv` is a finding. No network,
no package; the only tools are python3 and the built compiler.

The generated shapes: module globals, array literals with `push` / `.length` /
cell writes, flat records with destructuring, a `new`-instance class with
methods, a pooled-entity class with `Lila.spawn`/`kill`/`drawq`, `if`/`else`,
`for`, `while`, `switch` with breaks, `Math.*` calls, `console.log` (dropped),
non-capturing arrows, trailing literal defaults, and a helper fn. 200 files
draw from those shapes in a fixed order.

### Measured

**Before the fixes** (200 files): **190 clean, 10 front-fail, 0 panics,
0 hangs** (a scan of all 200 outputs for `panicked` found none).

The 10 failures were two defects:

| # files | error |
|---|---|
| 9 | `29:5: array element: cannot assign F32 to Fixed` — an f32 value written into a fixed array cell |
| 1 | `line 22:3: bad operand types for Sub: Int and F32` — the fused-multiply-add zero was a bare `0` |

A third class came from hand-cut reproducers, not the corpus: an int global
written with a decimal (`let n = 0; … n = n - 1.5;`) emitted untyped text and
died as `6:3: global 'n': cannot assign Fixed to Int`.

### Fixed at the root (all 10, plus the named law)

- `front/retype.rs` `target_ty`: an array-cell target is `fixed` (the front end
  only emits fixed arrays), so `arr[0] = a` now emits `arr[0] = fixed(a);`
  (9 files).
- `front/retype.rs` fma path: the synthesised zero is `f32(0.0)`, not `0`
  (1 file) — a bare zero lowers as an INTEGER cell, and `Int - F32` is a
  checker error.
- `front/laws.rs` `law2_narrowing`: an `Assign` to an int global whose value
  is provably a decimal (a decimal literal, a decimal global, or a call that
  returns one) is now `error[law-2/numbers]: global 'n' is an integer (u16)
  but this write produces a decimal — LILA never narrows a decimal into an
  integer silently`, with the host line and a fix. That is the documented
  LAW 2 rule, extended from literals to expressions.

**After the fixes: 200 / 200 clean, 0 findings.** The corpus is unchanged
(same seed, same generators, same bytes); only the recorded results moved.

### Proof

`scripts/test_front_fuzz.sh` — **9 checks ALL GREEN**: the corpus equals the
generator and holds 200 files with 200 rows; each of the six named fixtures
must give its exact message (`int_decimal_write` → the law-2 line at
`:8`; `array_cell_float` → emits `arr[0] = fixed(a);` and builds; `fma_zero`
→ emits `f32(0.0) - x` and builds; three corrupt fixtures → `front/syntax`
with a position, never a panic); and the teeth: a copy of the table with one
`clean` row flipped to `front-fail` must make the check fail by name
(`FAIL f001_math.ts did not behave`).

The 9 hand-written TS examples still build byte-identically (`demo/front/`
`.libyte` files unchanged), and `test_front_ts.sh` is PASS.

## SLICE (2026-12-14) — Q11: opt::render's cost, and the cache that was rejected

### The measurement (first, as asked)

`opt::render` here is the analytic plane's per-frame build + frame inside
`engine.frame()` (`lila_mosaic.buildFromDrawq` + `frameFromDrawq`, or the T4
`frameFromSoa`). It is now instrumented behind `--profile`: total ns, a build
split, and an input-hash probe (does the drawq row bytes repeat?), all module
state and never hashed.

Turbo (`turbo_rush_sim.libyte --boot mosaic --seed 7 --frames 300 --profile
--timings`), three named frames:

| frame | whole frame | `opt::render` |
|---|---|---|
| 0 | 0.667 ms | 0.0002 ms |
| 150 | 0.409 ms | 0.0001 ms |
| 299 | 0.506 ms | 0.0002 ms |

Totals: 300 frames in 163.242 ms (**0.544 ms/frame**), scheduled 56.95 ms
(0.190 ms/frame), `opt::render` **0.04 ms total = 0.0001 ms/frame** (0.1% of
scheduled), build 0.00 ms, input hash 0.04 ms, **input identical to the
previous frame in 299/300 frames**.

Flood (`rf_flood.libyte --frames 120 --profile --timings`):

| frame | whole frame | `opt::render` |
|---|---|---|
| 0 (cold) | 0.101 ms | 0.0280 ms |
| 60 | 0.050 ms | 0.0118 ms |
| 119 | 0.052 ms | 0.0122 ms |

Totals: 120 frames in 6.313 ms (**0.053 ms/frame**), scheduled 2.62 ms
(0.022 ms/frame), `opt::render` 1.50 ms = **0.012 ms/frame** (57% of
scheduled, ~23% of the whole frame), build **0.002 ms/frame**, input hash
0.35 ms = 0.0029 ms/frame, **input identical in 93/120 frames**.

### The decision: NO cache, measured and rejected

1. On the heavy demo only the BUILD is a candidate, and it is 0.002 ms/frame
   of the 0.012. The frame part (0.010 ms/frame) writes the rows the host
   reads and cannot be skipped safely.
2. The exact-input key (every drawq row's bytes) costs **0.0029 ms/frame** to
   hash — more than the build it would skip. The cache would make the demo
   slower, not faster.
3. On turbo `opt::render` is 0.0001 ms/frame (299/300 frames have identical
   input), so there is nothing to win even with a free key.

Nothing computed changed, so no hash was re-recorded: state gate 90/90 + 9/9,
seed 7 `0x10C40DB5022A35A5`. The instrumentation is the only code change; it
adds one `nowNs` pair per profiled frame and three `std.debug` lines.

The command in the table plus `--profile --timings` reproduces every number:
the profile prints `opt::render: … ms`, `opt::render build: … ms`, and
`input hash: … ms, same-as-previous N/M frames`.

Q16: the wasm tier is in the differential. The guest already exports
`lila_state_hash()` (no ABI change); the two hosts simply disagreed three times:
input (runner autopilot vs none), audio (runner's per-frame `audio.pull` advances
A_DEC_LEN/A_DEC_POS/A_HALF inside c.mem), and the frame argument
(`--state-hash` passes frames-1, the ABI passes ADDR_FRAME). Two new runner flags,
`--no-audio` and `--state-hash-abi` (both default OFF), make the pair comparable.
`scripts/test_wasm_diff.sh`: six carts, 30 chain samples each, 180 of 180 equal,
9 s. Not covered: the autopilot input script, audio decode state, pixels.

Q17: a recorded input movie (`scripts/movies/q17_inputs.txt`, 120 hex masks) is
replayed by `runner --movie` and by `scripts/wasm_diff.mjs --movie` (through
`lila_input_set`). Measured: after 120 frames the 2MB images are identical
(0 differing bytes) and seven carts give the same 64-bit hash on both tiers at
84 of 84 chain samples. 6 of the 31 corpus carts actually read input (diff_garr,
micro, demo19, demo17, delay, voidrunner); the trap is that `ADDR_INPUT` lives in
the hashed image, so a naive "movie vs no input" test flags all 31. Teeth flips
one mask bit for the guest only: `E_WASM_DIFF_MOVIE`. Still out: the autopilot
path, the audio plane, pixels.

Q18: the sun casts a shadow now — one directional sun, a 256x256 depth map over
a per-frame ortho frustum fitted to the casters, 4-tap PCF, in `shadeHit`'s
direct term (0.34 + 0.66*ndl*vis). Default OFF (`--shadows`): with it on every
lit law moves. Measured on turbo_rush seed 7/300f: the road at (509,219) goes
154,159,169 -> 90,94,104 (64 codes darker), the lit points (100,200) and
(53,190) do not move, the state hash is 0x10C40DB5022A35A5 with the flag on and
off, and the cost is 0.377 -> 0.446 ms/frame. NOT in the generated modern kernel
or its WGSL twin: the twin's host surface is 3 bindings and a depth map needs a
4th — an ABI change, out of scope here.

## R1 — the render bench, and the row cull (2026-12-14)

`runner --bench-render` composes every frame and times six stages with the
monotonic clock; `scripts/render_bench.sh` prints min/median/max over runs.
First table (turbo_rush, seed 7, 300 frames, ms/frame, shadow off): rows 0.044,
rows_mesh 0.023, rows_hud 0.003, shadow 0.000, **kernel 1330.44**, shade 17.75,
**total 1355.92** — the kernel is 98% of the frame.

The win: `buildRowScreen` decides each row once a frame and the paint loop skips
the rows that cannot paint — a degenerate triangle (`r = 0`, `det` can never be
non-zero), a bound entirely behind the eye, and a row whose exact screen box
misses the 8-pixel group. Kernel calls a frame **18,034,148 → 2,347,499**
(−87%), **total 1355.92 → 320.74 ms/frame** (4.23x), kernel 1330.44 → 291.14
(4.57x). Shadow on: 1384.68 → 291.28.

Pixels: 0 differing in 6 of 6 frames (0/150/299, shadows off and on) against
`d933e81`'s pictures; seed 7 `0x10C40DB5022A35A5` both ways; seed 8 / 60 frames
`0x6A9E38C601B558F0`; RG10 0 of 5,824; 90/90 + 9/9; 18 gates green. The gate's
leg 2j compares the cull against `--no-cull` (0 pixels) and `--corrupt-cull`
(must move). Found on the way: `mqArmBox`'s slab test is `|local * k| <= 1`, so
the row builder's `1/h^2` makes the solved box `h^2` wide — pre-existing,
documented, not changed.

## R2 — the lane loop's invariants (2026-12-14)

Re-baselined `shade` at 3 runs first: 19.39 (18.99–19.76), so R1's 20.80 was the
high tail and not a regression. Then took every lane-invariant value out of the
vector path in the emitter — the sphere's `C`, the capsule/box local origin, the
mesh's `qvec` and `e2 . qvec`, the cone's `inv_d`/`cos_t`/`inside` (new scalar
`mqFastRsqrt1`), the normal's rotor rotation, the frustum words (decoded once in
`setShadow`), the lane store (`inline for`) and the eight rays (`mqKernel8SoA`,
with `mqKernel8` kept as the transposing wrapper).

Kernel **275.22 → 213.76 ms/frame** (−22.3%), total **303.21 → 239.01** (−21.2%);
shadow on 302.76 → 272.82 (the PCF taps did not move). Calls a frame unchanged at 2,347,499. Pixels: 0
differing in 6 of 6 frames, seed 7 both ways, seed 8 / 60 frames, RG10 0 of
5,824, 90/90 + 9/9, 18 gates.

Measured, and it contradicts the brief: the mesh arm is 34,090 calls (1.5%) and
5.4 ms (2.5%); the box arm is 2,310,899 calls and ~210 ms. The mesh solve was
left alone because it is not worth 2.7 ms — and because `test_opt_render_modern`
pins its text as the triangle solve, which a scalar `qvec` would rewrite. I put
the arm back byte for byte rather than change the gate.

## R3 — the box width (2026-12-15) — DELIBERATE PIXEL CHANGE

Root cause: `turbo_boot.zig:963-965` wrote a box row's `p` as `1/h^2` (the
sphere's quadratic law) while `mqArmBox`'s slab test is `|local * k| <= 1` and
needs `k = 1/h`. The builder was wrong; the arm and the generated table builder
(`k0 = 1/p.a`) agree with each other. Fixed to `1/h`, plus four probe readers
switched to `1/p` so their numbers did not move.

46,617–72,785 pixels a frame move, all of them on a box's footprint (0 differing
pixels have no box winner). Every hash holds: seed 7 `0x10C40DB5022A35A5` both
ways, seed 8 `0x6A9E38C601B558F0`, 90/90 + 9/9, RG10 0 of 5,824, 18 gates.
Kernel calls a frame 2,347,499 → 656,778; total 239.01 → 117.58 ms (shadow on
272.82 → 116.73).

**The render reference is now `build/r3_ref_ppm/` (seed 7, frames 0/150/299,
shadows off and on). `build/r2_ppm4/` from `9b61aa6` is SUPERSEDED.**

## R6 — the quadric audit (2026-12-15)

Audited every arm: sphere and capsule are closed form through the stable
`solveQuadVec` (`q = -(h + copysign(sqrt(disc), h))`, roots `q/A` and `C/q`,
`disc` tested before any divide, `A == 0` and `q == 0` their own cases), the
capsule's cylinder piece already solves in the projection (x,y only), the box is
a slab test with no root, the mesh is Moller-Trumbore, the glyph and the glow are
projections, and "cone" is the tangent-cone reject, not an intersection. So the
four items Sanad named were already in place; no maths changed. The only
unstable form left is the dead `mqSphereT` (zero callers) — flagged, not wired.

What landed: the reciprocal convention is now written at every reader — a sphere
row stores `1/r^2` (quadratic law), a box row stores `1/h` (linear slab law).
0 differing pixels against `build/r3_ref_ppm/`, all hashes unmoved, 18 gates.

## R4 — the per-group row buckets (2026-12-15)

The kernel's 92 ms was not all arms: the paint loop walked all 736 rows for each
of the 24,576 groups (18.1M screen-box tests a frame) and that walk cost ~38.5 ms
— more than the mesh arm. By arm: box 49.1 ms, mesh 5.6 ms, sphere/capsule/glyph
~0.2 ms, walk ~38.5 ms. The frame now builds one row list a group
(`buildGroupBuckets`), rounded outward as a superset, and the group walks only
that list; the exact screen-box test still runs, and rows are appended in row
order so the tie-break is unchanged. Kernel 94.58 -> 59.34 ms, total 120.79 ->
85.27 (medians, 5 runs); the win is ~35 ms against a measured 9.99 ms noise
floor. `--corrupt-bucket` is the new teeth (814 pixels), 0 pixels against
`build/r3_ref_ppm`, all hashes unmoved, 18 gates green.

## R5 — the identity-rotor fast path and the shade stage (2026-12-15)

Every box row turbo_rush writes carries the identity rotor, so the row builder
now sets bit 1 of `flags` and the box arm skips the nine-entry matrix entirely on
that bit (a bit test, never a float compare). The general path stays for a
rotated box. The renderer counts both paths: `ident_rotor=186053291 general=0`
over 300 frames, so every one of the 620,178 box calls a frame takes the fast
path; leg 2l asserts it and `--corrupt-ident-rotor` (257,314 pixels) proves the
general path still matters. The shade stage lost four exact pieces: the unit sun
hoisted out of `shadeHit`, `/255.0` tabulated, bloom reduced to a per-tile list
(the scan is now 0.03 ms), and the ground blob pruned by a rect test. Shade split
by the new `--bench-skip-shade`: shadeHit 6.53 ms (4.06 of it the ground blob),
tone map 2.29, fog 0.25, bloom 0.03, loop remainder 3.81. Kernel 59.34 -> 52.34,
shade 17.21 -> 14.20, total 85.27 -> 75.07 (medians, 5 runs). The floor is
9.99 ms, so this is a ~7-8 ms slice at the edge of it, not a clear win.

## R7 — the ground blob's grid, and the shade remainder measured (2026-12-15)

The blob walk tested all 67.5 bodies for every ground pixel; `buildBlobGrid` now
writes each body's blob footprint into 4-unit XZ cells once a frame (128x128 over
+-256, outward rounded, bodies spanning over 4 cells or outside the grid in a
4-entry global list), the cell and global lists merge in body order so the
`sh *=` product sees the same order, and pixels outside the grid fall back to the
full walk. Candidates a ground pixel: 67.5 -> 14.80 (4.6x fewer); `--corrupt-blob-grid`
moves 1,406 pixels and leg 2n asserts both the ratio and the teeth. The 3.81 ms
shade remainder was measured to be the lane loop and its store alone: 4.19 ms for
196,608 lanes (21.3 ns each), with the albedo now 0.04 ms, so it is left alone.
Timing: kernel 55.36, shade 13.33, total 77.73 off / 76.98 on against R5's 52.34
/ 14.20 / 75.07 and 78.23. The total moved +2.66 ms, inside R5's 3.14 ms spread:
not a win by the new rule, and the log says so. 18 gates green, 0 pixels vs
build/r3_ref_ppm, all hashes unmoved.

## R8 — the exact box screen box (2026-12-15)

The box arm's per-call split was measured first: 39.1 ms of kernel call (63 ns a
call) and 3.9 ms of winner loop, so the call was the cost, not the loop. The cut
is at the cull: a BOX row's screen box now comes from its eight corners (centre +
m^T(s*h), exact under the projective map while in front of the eye) instead of
its circumsphere. A 400x60 road slab has a 202-unit sphere that covered the whole
frame; its exact footprint does not. Box calls a frame 620,178 -> 147,964 (26.7
-> 7.5 kernel calls a group), kernel 55.36 -> 18.01, total 77.73 -> 37.40 (5-run
medians) — a −40.3 ms win, 38x the previous slice's spread. `--corrupt-exact-box`
(half extents) moves 198,393 pixels; leg 2o asserts teeth and
kernels_per_group < 12. Floor if every box call were free: ~28 ms total (group
setup 5.25, mesh 2.5, shade 11.7, runner ~7.8). 0 pixels vs build/r3_ref_ppm, all
hashes unmoved, 18 gates green.

## R9 — the rest of the frame, measured (2026-12-15)

Instrumented the parts of renderFrame outside the timed stages: the "7.8 ms of
runner work" was never the runner. It is group setup 4.4 ms (8 sqrts + 24 divides
+ lane array inits, 175 ns a group) and loop control 3.4 ms (bucket merge, row
loop). Per-frame builds total 0.26 ms (buckets 0.19, blobGrid 0.04, rowScreen
0.013, bloomTiles 0.001), rows 0.06 ms, the bench's own pairs < 0.01 ms. Nothing
here is worth a 4 ms cut: the only item above the bar is the box arm at 10.7 ms,
already at its floor, and the group setup's ray maths cannot change bits. No
16-lane build was run (it spans emitter, fixtures, bucket geometry and the group
loop); the decomposition predicts 0-2 ms at best with a real risk of losing. No
cut landed; the timing totals moved only inside R8's spread.

## R10 — the last slice: stable-form probe + RENDER_PERF.md (2026-12-15)

`--probe-quad` runs both quadratic root forms on the frame's real rows and rays
(sphere and capsule, frames 0/150/299, shadows off and on) and counts roots that
differ: sphere 2046/14484, 1012/6144, 1169/6534 (max 1-2 ulp), capsule
26077/133542, 6723/37040, 7818/40304 (max 3 ulp), last-bit differences dominate;
identical with shadows on. The current form is proven better on this data; the
dead `mqSphereT` has the wrong sign convention ((h±s)/A against A t²+2h t+C) so
wiring it up would miss hits. Leg 2p holds the counts, teeth `--probe-quad-same`
collapses differ to 0 and the leg rejects it. `docs/RENDER_PERF.md` holds the run.


## A1 — 3D collision world (2026-12-15)

- Added `runtime/src/phys3d.zig` (module statics outside `c.mem`, not called
  by the frame yet): 4096 colliders of three kinds (oriented box with rotor32
  and cached matrices, sphere, capsule), each with its AABB stored beside it.
- Uniform 4-unit XZ grid (128x128 over [-256, 256)) with a large-collider
  fallback; candidates gathered and visited in ascending id order. Exact f32
  queries: `overlapSphere` (sorted ids, loud OutTooSmall) and `rayCast`
  (stable Kahan quadratic for spheres/capsules, slab test in the box frame,
  inside t=0 normal toward the ray, parallel slab, tangent, lowest-id tie,
  maxDist bound). `capsuleCast` is not in this slice.
- Overflow is loud: collider 4097 returns `error.WorldFull`, latches
  `last_status=.full`, increments `overflow_events`, and is not added.
- Tests `runtime/src/test_phys3d.zig` (12 tests): named hard cases, overflow,
  determinism, AABBs, and 2,500 random queries against a separate f64
  reference (1,000 overlaps + 1,500 rays; box/sphere/capsule hits all
  non-zero, 0 ambiguous). Runner probe `--phys-probe` and standalone probe
  print pinned counts and checksum `0xC728233DBA8D54FC`.
- Gate `scripts/test_phys3d.sh`: PASS (sabotage probe landed 3/3 and exited 3;
  checker rejected a wrong log; 12 tests; 2,500 f64 cases; runner output
  byte-identical to the built probe). Docs: `docs/PHYS3D.md`, linked from
  `docs/ENGINE_MAP.md` (section 8 states the 3D world beside the 2D solids
  layer).
- Proof: cargo 383+195 = 578 passed, 0 failed, 2 ignored; state 90/90 + 9/9;
  fp PASS; render_gate --strict ALL GREEN; hdrp PASS (0 of 900,000 bytes);
  opt_modern PASS (RG10 0/5,824); run_diff PASS 31 FAIL 0; 18-gate set green
  with hdrp before opt_modern. No renderer, cart, VM or 2D gameplay changes.

## A2 — cart opcodes for the 3D collision world (2026-12-15)

- `spec/render_spec.toml` now defines nine PHYS opcodes (regenerated compiler
  and runtime tables): `PHYS_RESET` 0xEA, `PHYS_ADD_BOX` 0xEB,
  `PHYS_ADD_SPHERE` 0xEC, `PHYS_ADD_CAPSULE` 0xED, `PHYS_OVERLAP` 0xEE,
  `PHYS_HIT` 0x9B, `PHYS_RAY` 0xEF, `PHYS_RAY_HIT` 0x9C, `PHYS_STATUS` 0x9D.
  All use stack arguments (0–8 cells, no packed arrays); compiler surfaces
  are `phys_reset`/`phys_add_*`/`phys_hit`/`phys_ray_hit` statements and
  `phys_overlap`/`phys_ray`/`phys_status` builtins. Interpreter, AOT C, LLVM
  and wasm all call the same `lila_phys_*` bridge leaves.
- Exact cart semantics in `docs/PHYS3D.md`: empty at start/reset; ids in add
  order from 0; overlap sorted by id; normalized ray direction with miss
  exactly -1.0f; unit outward normal (inside t=0, normal -unit(dir)); rotor32
  argument is four Q24.8 cells (x,y,z,w) from a global array, produced with
  `quat_aa`; reads write seven f32 cells (`id+AABB` or `id+point+normal`);
  capacity 4096 refuses with status 1 (`full`), bad arguments latch status 2
  (`bad`), nothing silently dropped. `engine.init` and schema-changing
  hot-swap reset the world. Test hooks: `--phys-cap N`,
  `--corrupt-phys-normal`, `--corrupt-phys-order`.
- Demo `demo/phys3d.lila` builds ground box, 45-degree wall box, sphere and
  capsule in init; each frame runs one overlap + one ray and draws a marker
  from the hit. Gate `scripts/test_phys3d.sh` cart leg asserts interpreter vs
  AOT C byte-identical SRAM (256 B), drawq (49 B) and logs, pinned hit id 1,
  distance 2.648362398147583 (0x40297EC5 / Q24.8 678), normal
  (-0.7032331824302673, -0.0, -0.7109591960906982), overlap count 4 with
  ground AABB, miss -1.0f, `--phys-cap 3` status 1/count 3, bad-arg status 2,
  and normal/order corruption teeth report landed before rejection.
- Proof: phys3d gate PASS; run_diff --all PASS 32 FAIL 0 (31 existing +
  `demo/phys3d.lila`, C:OK LLVM:OK); wasm diff ALL GREEN (phys3d 30/30 end
  0x20BCEA1D3B99470E, 17 checks, 7 carts, 210 samples); cargo 383+195=578
  passed, 0 failed, 2 ignored; state 90/90 + 9/9; fp PASS; render_gate
  --strict ALL GREEN; hdrp PASS (0 of 900,000 bytes); opt_modern PASS
  (RG10 0/5,824); 18-gate set rc=0 with hdrp before opt_modern. No renderer,
  2D solids, `moveAndSlide`, hash or legacy golden changes.

## A3 — dynamic bodies (2026-12-15)

- `runtime/src/phys3d.zig` now has a separate 512-body dynamic list outside
  `c.mem` (`MAX_BODIES`; runner `--phys-body-cap N` shrinks it for tests).
  Bodies are sphere, oriented box (rotor), capsule or AABB; fields are shape,
  inverse mass, linear velocity, restitution, friction and grounded.
  Overflow returns `-1`, is not added, latches status `1` (`full`) and bumps
  `overflow_events`; bad arguments latch status `2` and change nothing.
  `phys_reset()` clears bodies, gravity and grounded/sabotage flags too.
- Fixed step: gravity `vel += g*dt` by id, then a deterministic substep clamp
  at `0.5 * smallest body shape extent` per substep (the documented
  anti-tunneling choice; not conservative advancement), move all bodies in
  id order, and resolve contacts in `(body id, other id)` ascending order:
  static colliders by ascending collider id, then other bodies by ascending
  `j` with conceptual other id `4096+j`. Contact geometry covers all shape
  pairs; normals always point B→A. Per contact: inverse-mass position
  correction, normal impulse `jn = -(1+e)*vn/(invA+invB)` (body-static uses
  the body's own e/mu; body-body uses `max(eA,eB)` and `sqrt(muA*muB)`),
  resting cutoff `-vn <= 0.25`, then Coulomb tangential friction
  `min(|vt|/invsum, mu*jn)`. No accumulated impulse solver, contact cache,
  rotation or torque (A4). Grounded = supporting normal `n.y >= 1-1e-3` and
  `|vy| <= 1e-3` after the step.
- Cart surface through `spec/render_spec.toml` + regenerated tables: A3 uses
  three wire bytes because the space below the fused `0xF0..0xFF` range is
  full: `PHYS_GRAVITY` 0x9E (3→0), `PHYS_ADD_BODY` 0x9F with u8 shape
  selector 0 box/1 sphere/2 capsule/3 AABB (11/7/10/9→1), `PHYS_BODY` 0x75
  with u8 selector 0 set_vel/1 get_pos/2 get_vel/3 grounded/4 step
  (4/3/3/1/1→0/0/0/1/1). Language forms: `phys_gravity(x,y,z);`,
  `phys_add_body(...)` arity overload returning id, `phys_set_body_vel(...)`,
  `phys_get_body_pos/vel(id,out,off)` writing 3 raw f32 cells,
  `phys_body_grounded(id)` (0/1), `phys_step(dt)` returning contact count.
  Interpreter, AOT C, LLVM and wasm all call the same `lila_phys_*` leaves.
- Demo `demo/phys3d_bodies.lila` (300 fixed 1/60 s steps): sphere and box
  settle on the ground, ball bounces off the +X wall (e=0.8), AABB slides to
  rest (mu=0.5), ball drop records first-bounce apex (e=0.6); raw SRAM pins
  and bad-arg probe. New gate `scripts/test_phys3d_bodies.sh` +
  `scripts/check_phys3d_bodies_sram.py`.
- Pinned numbers: sphere `x=-2.0` (0xC0000000), `y=0.5` (0x3F000000),
  grounded 1; box `x=-0.5` (0xBF000000), `y=0.25` (0x3E800000), grounded 1;
  slider `x=-1.7577500343322754` (0xBFE0FDF4), `y=0.25` (0x3E800000),
  grounded 1; wall bounce `vx=-4.0` (0xC0800000) with 2 contacts; bounce apex
  `y=1.2527782917022705` (0x3FA05B0A); final contacts 5; init status 0;
  fourth body id 4; bad-arg status 2; `--phys-body-cap 3` status 1, id -1.
  Sabotage teeth `--corrupt-phys-restitution` and `--corrupt-phys-sweep`
  print `SABOTAGE ... landed` first and are then rejected by the checker.
- Proof: `test_phys3d_bodies.sh` PASS (interpreter, AOT C and LLVM SRAM/drawq
  byte-identical; LLVM 3/3 native; capacity refusal; 2 teeth);
  `test_phys3d.sh` PASS (12 tests, 2,500 cases, A2 cart leg green);
  `run_diff.sh --all` PASS 33 FAIL 0 (32 existing + `demo/phys3d_bodies.lila`,
  C:OK LLVM:OK); `test_wasm_diff.sh` ALL GREEN 18 checks, 8 carts, 240
  no-input samples (phys3d_bodies 30/30 end 0x70A3B3BFE2573F72); cargo 383 +
  195 = 578 passed, 0 failed, 2 ignored; state 90/90 + 9/9; fp PASS;
  `render_gate.sh --strict` ALL GREEN. Updated `docs/PHYS3D.md`,
  `docs/ENGINE_MAP.md`, `WORKLOG.md` and rebuilt `runtime/runner`,
  `web/lila.wasm`, `runtime/wasm.wasm`.
- Not done: no accumulated impulse solver/contact cache/warm starting,
  rotational dynamics or torque (A4); no `capsuleCast`; engine frame does not
  auto-step physics; no renderer, 2D solids, `moveAndSlide`, hash or legacy
  golden changes.

## A4a — manifolds, rotation and sequential impulse solver (2026-12-15)

- `runtime/src/phys3d.zig`: dynamic bodies now have angular velocity, body/world
  inverse inertia (solid sphere `2/5 m r^2`, box from extents, capsule as
  cylinder + two half-spheres), rotor integration by exact world axis-angle,
  and `apply_impulse` / torque about the centre of mass. Contact generation
  produces deterministic manifolds: sphere-sphere, sphere-box, sphere-capsule,
  box-capsule (32-step ternary search), box-box (15-axis SAT with A-face-first
  tie tolerance `1e-4`, incident/reference face clipping Sutherland-Hodgman up
  to 4 points, cross-axis support fallback), capsule-capsule single-point
  fallback for A4b. Normals are unit A→B; pairs ordered by `(a_id,b_id)` with
  a body id < other body id < `STATIC_ID_BASE+sid`; contact points fixed order.
- Solver: 10 velocity iterations (normal then two Coulomb tangents,
  `|jt| <= mu*jn`, accumulated non-negative normal), 3 split-impulse position
  iterations with slop `0.005`, `POS_BETA = 1.0`; restitution threshold 0.25;
  warm-start linear cache keyed by `(a_id,b_id,feature)` (not hash index),
  cleared by `phys_reset()`. `phys_step(dt)` keeps signature and returns total
  contact point count across substeps. Solver knob `set_solver(iter,slop,thresh)`
  valid ranges 1..64 / 0..0.5 / 0..1, bad fields clamp defaults and latch
  status 2. New `PHYS_BODY` selectors 5..10, aliases `phys_*`/bare; no new
  top-level opcode, spec/wire registries unchanged.
- New cart surface: `set_ang_vel`, `get_ang_vel`, `get_rot` (4 cells
  `(x,y,z,w)`), `apply_impulse`, `apply_torque_impulse`, `set_solver`; all
  added through parser/checker/codegen/C/LLVM/VM/bridge leaves. `save` now
  accepts f32 values for raw pins without changing existing cart bytes.
- Demo `demo/phys3d_spin.lila` + gate `scripts/test_phys3d_spin.sh` +
  `scripts/check_phys3d_spin_sram.py`: tipping box final up axis nearly +Y and
  rest pos `(0.2809283137321472, 0.24500000476837158, 3.827375167020364e-06)`;
  head-on spheres reverse exactly `vx = -3.0 / +3.0` at frame 54; rolling
  sphere at frame 90 spin `wz = 11.355031967163086`, travel distance
  `2.9859395027160645`; stack top height `1.234937071800232`; final contact
  point count 112; API probes impulse vx 0.5, torque wz 5.0, set/get ang vel
  2.0, get_rot identity; bad solver status 2, valid 0. Interpreter/AOT C/LLVM
  SRAM+drawq byte-identical, determinism, 2 sabotage teeth land then reject.
- A3 demo/gate pins updated for the new solver: sphere rest y `0x3EFD70A4`,
  box rest y `0x3E7AE153`, slider x `0xBFE0FDFA`/y `0x3E7AE14A`, wall contact
  count 5, apex y `0x3F9FB732`, final contact count 40. A4b (capsule-capsule
  full manifold + car demo) remains not done.

## A4b — full capsule–capsule manifold and capsule demos (2026-12-15)

- `runtime/src/phys3d.zig`: replaced the single-point capsule–capsule
  fallback. The manifold finds the closest segment pair, uses its separation
  as the A→B unit normal, and adds up to four endpoint projections onto the
  other axis. Candidates with local normal `dot < 0.95` are dropped; duplicates
  within `1e-4` merge; more than four keeps the deepest four in fixed order.
  Fallback normal rules cover crossing-in-middle (canonical unit cross of the
  axes, positive first non-zero component), parallel/coincident axes
  (canonical perpendicular to the first non-zero axis), and zero-length
  segments (`+Y`). Normals and contact positions canonicalize zero to `+0.0`
  (no `-0.0`), no NaN, never a zero normal.
- Box–capsule gained capsule-end projections and segment/box-plane crossing
  candidates (fixed features `0..8`, up to 4) so a capsule resting with its
  axis parallel to the ground gets two support contacts and a capsule
  overhanging a box edge gets the edge contact under its span. It uses the
  same 0.95 normal-agreement and duplicate/cap rules.
- Solver, iteration counts (10 velocity, 3 split-impulse position), slop
  `0.005`, `POS_BETA = 1.0` and restitution threshold `0.25` are unchanged.
  New sabotage flags `--corrupt-phys-capsule-normal` and
  `--corrupt-phys-capsule-order` (flip normal / reverse points when count > 1)
  print `SABOTAGE phys-capsule-normal landed` /
  `SABOTAGE phys-capsule-order landed`; reset clears them. No new top-level
  opcode or selector, no state hash re-record.
- `zig test runtime/src/test_phys3d_capsules.zig`: 5 capsule manifold tests — parallel
  strips (2 points), exact perpendicular (1), cross-in-middle fallback (1),
  contained in radius band (2), box–capsule resting parallel to ground (2);
  each checks finite values, unit normal, positive depth, no negative zero,
  exact counts/features and bit-identical repeat calls.
- Demo `demo/phys3d_capsules.lila` + gate `scripts/test_phys3d_capsules.sh` +
  `scripts/check_phys3d_capsules_sram.py`: static capsule colliders lie on
  the ground (dynamic cylinder-on-cylinder has zero rolling resistance); the
  dynamic upper capsules settle without jitter. Crossed capsule rests at
  `(-5.0, 0.7450000047683716, -5.0)`, rotor bits
  `(0x3F3504F3, 0, 0, 0x3F3504F4)`, grounded 1; flat capsule rests at
  `(2.2786451836509514e-08, 0.7449973821640015, 0.0)`, rotor bits
  `(0, 0, 0xBF3504D4, 0x3F350513)`, grounded 1 (rest height
  `0.7449973821640015`); platform-edge capsule lands at
  `(5.958345413208008, 0.24499739706516266, 3.0)`, rotor bits
  `(0xB221F911, 0x32440A53, 0xBF3504D4, 0xBF350514)`, grounded 1. Final contact
  count 5; velocities 0 / `+3.7e-9` (flat vx) / `+3.0e-9` (tip vz); frame-300
  snapshot matches final within `1e-4`.
  Interpreter/AOT C/LLVM SRAM/drawq/logs byte-identical, determinism, and
  both capsule teeth land then are rejected by the checker.
- Existing A3/A4a demos contain no capsules, so no existing pin moved.
  A5 (car demo) remains not done.

## A5 — driveable car in a box world (2026-12-15)

- `demo/phys3d_car.lila`: chassis body 0 rotor box half `(0.9,0.25,1.8)`
  mass 1200; wheels bodies 1..4 **spheres** radius 0.35 mass 25 friction 1.4
  (FL/FR/RL/RR); six loose boxes bodies 5..10. Static ground box, 10-degree
  ramp box, 0.8-unit step box meeting the ramp top, and wall box
  `x[-8,8], y[0,3], z[3.9,4.5]`. One downward `phys_ray` per wheel from the
  chassis mount, max length 0.6; `K=80000 N/m`, damper `C=4500 Ns/m`,
  `L0=0.55`, force clamp `0..14000 N`, impulse `F*dt` applied with
  `apply_impulse` up on chassis at mount and down on wheel at centre. A
  horizontal `apply_impulse` mount-alignment pair (KP 12, gain 0.5) keeps the
  free sphere wheels under their mounts and transfers traction. Drive:
  `apply_torque_impulse +18 Nms` about `+X` on rear wheels frames 1..120.
  Steering: `set_ang_vel` yaw 4 rad/s on front wheels frames 121..170, plus
  chassis yaw assist torque `600*(1-wy)` and horizontal grip impulse because
  sphere yaw spin gives no lateral ground force; straight 171..240; brake
  241..300 sets wheel angular velocities to 0 with yaw damping. No new
  opcode or selector.
- Runner/physics sabotage flags: `--corrupt-phys-suspension` scales the
  `phys_ray` distance to `0.25*t` and sets `sabotage_suspension_landed`;
  `--corrupt-phys-throttle` drops `apply_torque_impulse` and sets
  `sabotage_throttle_landed`; reset clears both landed flags; runner prints
  `SABOTAGE phys-suspension landed|missed` and
  `SABOTAGE phys-throttle landed|missed`.
- Pins (`scripts/check_phys3d_car_sram.py`): chassis f60 `(-0.00038984519778750837,
  0.6689789295196533, -12.572413444519043)` bits `(0xB9CC6423,0x3F2B4234,0xC149289B)`;
  f120 `(-0.03924143314361572, 1.4591060876846313, -6.299816131591797)` bits
  `(0xBD20BBA0,0x3FBAC3FD,0xC0C99818)`; f180 `(1.2913347482681274,
  0.6825664043426514, -1.4124987125396729)` bits `(0x3FA54A75,0x3F2EBCAC,0xBFB4CCC2)`;
  f240 `(2.9875807762145996, 0.6632406115531921, 0.633898913860321)` bits
  `(0x403F3486,0x3F29CA23,0x3F224733)`; f300 `(3.857125997543335,
  0.6632499694824219, 1.6699327230453491)` bits `(0x4076DB27,0x3F29CAC0,0x3FD5C05B)`;
  knocked-over 6, moved 6, speed120 `7.65222692489624` (`0x40F4DF0B`), min y
  `0.6566494107246399` (`0x3F281A2D`), max y `1.5363632440567017`
  (`0x3FC4A78D`), final contacts 27, final chassis velocity
  `(0.3484269082546234, 9.238719940185547e-07, 0.4113241136074066)`.
  All six boxes moved; no body ends inside the wall; chassis y never below
  ground. Gate `scripts/test_phys3d_car.sh` passes pinned bytes, determinism,
  interpreter/AOT C/LLVM byte identity (6/6 fns), and both teeth
  (`--corrupt-phys-suspension` fails f60 x with `0x3b4a7e96`;
  `--corrupt-phys-throttle` fails f60 x with `0x00000000`).
- Docs: `docs/PHYS3D.md` A5 car section (chassis, wheels, suspension maths,
  constants, input script, pins); `docs/ENGINE_MAP.md` physics + gate table;
  `WORKLOG.md` A5 entry. No hash re-record; existing A1–A4b outputs/pins stay.- Proof run: cargo test 383 lib + 195 bin passed (2 ignored); state gate
  90/90 + 9/9; fp PASS; render gate `--strict` ALL GREEN; phys3d,
  phys3d_bodies, phys3d_spin, phys3d_capsules and phys3d_car gates PASS;
  `run_diff.sh --all` PASS 36 FAIL 0; `test_wasm_diff.sh` ALL GREEN (21
  checks, 11 carts, 330 samples; `phys3d_car` 30/30 end
  `0xBDE36B8276090C5B`). Dual-pass harness keeps the `sram_dirty` scalar;
  cart touches SRAM at init via `save(20, frame)` (final slot 20 = 300,
  pins unchanged). Freshness gates rerun after commit.


## B1 — textured 3D meshes (2026-12-15)

- `runtime/src/texatlas.zig`: 512x512 RGBA8 atlas (1 MiB) in OutArena section
  `.atlas`, 16 tiles of 128x128; tile 0 (all tiles initially) is a 4x4
  two-grey checker (208/64); `tex_set` nearest-scales raw RGBA u32 cells from
  a global array; `mesh_tile` binds a mesh vertex buffer to a tile with
  repeat off by default. Module state is outside `c.mem`.
- Mesh rows: bound material arrays use additive 5-cell rows `[x,y,z,u,v]`
  (UV Q24.8 fixed, stride 20); unbound arrays keep 3-cell stride 12 and
  byte-identical output. `render3d.draw3d`/`draw3diImpl` walk the bound
  stride; `runtime/src/texraster.zig` captures draws and rasterizes with
  depth test first and nearest atlas sampling after it (integer Q24.8
  barycentric interpolation, clamp/wrap, no filtering/mips). Wasm shares the
  same runtime; legacy 48-byte `MeshInstance` ABI is untouched.
- Opcodes (spec regen + C/LLVM/interpreter/wasm): `TEX_SET` 0x7E (reclaimed
  reserved SIGNAL) and `MESH_TILE` 0x00 (reclaimed never-emitted NOP), both
  stack-form tier all with bridge leaves `lila_tex_set`, `lila_mesh_tile`.
  Statements: `tex_set(tile, src, off, w, h);` and
  `mesh_tile(verts, tile, repeat);`.
- Demo `demo/phys3d_textured.lila` (A5 car physics 60 frames): ground quad
  default checker tile 0, two 6-face boxes with tiles 1..6 from `tex_set`,
  textured A5 car chassis tile 7, plain untextured green quad. Gate
  `scripts/test_textured.sh` + `scripts/check_textured_fb.py` pins
  checksum `0xF4223339A90502C7` (320x240, 15 draws, 40 tris, 32,015 tex
  samples), checker/tile/car probes, plain-mesh pixel equality under
  `--tex-flat` (checksum `0xAD8CCC1153BF1A31`), interpreter/AOT C/LLVM
  byte-identical, with `--corrupt-uv` and `--corrupt-atlas-sample` printing
  landed then rejected. Added to `verify.sh`, `run_diff.sh`,
  `test_wasm_diff.sh`; docs `docs/TEXTURE.md` + ENGINE_MAP render section.
- Perf (`--tex-bench`, median of 5 render passes): textured 1,246,451 ns vs
  flat 796,760 ns (+449,691 ns, ~56%, no optimization yet).
- No state golden re-record; existing gates unchanged.


## B2 — perspective-correct textured meshes + bilinear + mips (2026-12-15)

- `runtime/src/texatlas.zig`: atlas expanded to 1,398,080 bytes with fixed
  mip level bases `[0, 1048576, 1310720, 1376256, 1392640, 1396736, 1397760,
  1398016]`, dims `128,64,32,16,8,4,2,1`, tile stride `tile*dim*dim*4` (L0
  stays `t*65536`). `TEX_SET` fills a tile and rebuilds levels 1..7 as exact
  `(a+b+c+d+2)>>2` 2x2 box averages; default checker tiles also get mips.
  Added bilinear Q16 sampling (two separable `(sum+32768)>>16` stages) and
  trilinear `(cL*(256-frac)+cL1*frac+128)>>8`; level rule `lodQ8` uses
  neighbouring-pixel UV derivatives in Q8 (clamped deltas), `rho_q8 =
  isqrt(s2*16384)`, integer log2 with 8 fractional bits, clamp `[0,1792]`.
- `runtime/src/texraster.zig`: B1 3-argument `mesh_tile` keeps exact linear
  UV nearest path; optional 4th `mesh_tile` argument packs flags
  `(repeat&1)|((filter&3)<<1)|8` into the existing `MESH_TILE` slot (no new
  opcode byte), enabling i128 perspective `u/w,v/w,1/w` division with
  existing per-vertex depth `w`. Modes 0/1/2 sample nearest / bilinear L0 /
  trilinear L+L+1. Added stats (`last_mip_max_level`,
  `last_mip_gt0_pixels`), sample/mip-map recording, and sabotage switches
  `--corrupt-perspective` (uses linear UV, lands) and `--corrupt-mip-level`
  (forces lod 0 when lod>0, lands).
- Compiler (`ast/parser/scope/checker/codegen/opt/tier/arena`): optional 4th
  `mesh_tile` arg; 3-arg calls compile byte-identically. Demo
  `demo/phys3d_mips.lila` (320x240, shallow floor checker tile 0, 45-degree
  wall, known 4x4 tile 8 via `tex_set`; frames 1..20 nearest, 21..40
  bilinear, 41..60 mips). Runner adds `--tex-mip-map`, `--tex-sample-map`,
  `--tex-dump-atlas`, `TEXMIP` line, `TEXBENCH mode=nearest|bilinear|mips`;
  wasm adds additive `lila_tex_capture/render/checksum/fb_ptr/fb_len`.
- Pins: B1 nearest `0xF4223339A90502C7` unchanged; B2 nearest frames 20
  `0x4D95010B06D39825`, bilinear frames 40 `0xF073635D867B985D`, mips
  frames 60 `0x7AE7FA6E519C9DD5` (320x240, 2 draws, 4 tris, 15,500 samples;
  mips max level 7, gt0 14,660; far probe (160,35) level 6, near
  (160,122) level 0). New gate `scripts/test_textured_mips.sh` +
  `scripts/check_textured_mips_fb.py` + `scripts/wasm_tex_frame.mjs`: B1 pin,
  3 B2 pins, 20/20 tilted-floor probes equal f64 reference texel index,
  tile 8 exact box-average chain + far level>0, interp/AOT C/LLVM/wasm
  byte-identical, `--corrupt-perspective` and `--corrupt-mip-level` land
  then rejected. Added to `verify.sh`, `run_diff.sh`, `test_wasm_diff.sh`;
  docs `docs/TEXTURE.md`, ENGINE_MAP, STATE, WORKLOG.
- Perf (`--tex-bench`, median of 5): B2 flat 626,521 ns; nearest 1,284,740
  (+658,219 ns), bilinear 1,611,070 (+984,549 ns), mips 4,425,452
  (+3,798,931 ns) — bilinear ~2.19x and mips ~8.4x B1's +0.45 ms premium;
  mips is heavy (~2.7x nearest), reported honestly, no optimization.
- No state golden re-record; existing gates unchanged. Proof run: cargo test
  383 lib + 195 bin passed (2 ignored); state gate 90/90 + 9/9; fp rules PASS;
  `render_gate.sh --strict` ALL GREEN; phys3d, phys3d_bodies, phys3d_spin,
  phys3d_capsules and phys3d_car gates PASS; B1 `test_textured.sh` PASS; B2
  `test_textured_mips.sh` PASS; `run_diff.sh --all` PASS 38 FAIL 0;
  `test_wasm_diff.sh` ALL GREEN (23 checks, 13 carts, 390 no-input samples +
  movie arm); one commit; fast-forward push to `main`; freshness gates rerun
  after commit.

## B3 — mip profiling, mode 3, textured scene (2026-12-15)

- `--tex-profile` replay profiler measured B2 mips at 15,500 samples: primary
  UV 684,586 ns, derivatives 1,298,605, level 1,284,219, fetch hot 449,789,
  cache miss 3,699, fetch real 453,488, math 409,820, full 863,308, sum
  4,130,718 ns/frame (derivative + level dominate; atlas fits L2 on B2 demo;
  a wider 5-tile 51,403-sample scene measured 1,072,862 ns cache miss).
- Kept optimisations (deltas above spread): exact x86_64 128/64 `divq` fast
  path for perspective division; fast exact isqrt initial guess; triangle
  coefficient precompute + scanline/pixel i128 stepping for exact
  perspective D/U/V; mode-3 prepared level view + u32 channel blend +
  single-pointer texel reads + bitmask wrap. Dropped paired-division
  wrapper + per-triangle mode-3 counter localization (delta <= spread).
- Filter mode 3: one mip level per rectangle/triangle chosen once at setup
  from triangle screen-space UV gradients via `lodQ8 >> 8`, clamped 0..7;
  one bilinear fetch at that level per pixel, no per-pixel derivative, no
  second level, no blend. Mode 2 stays trilinear; modes 0/1 pixels remain
  unchanged (B1 pin unchanged).
- `demo/phys3d_scene.lila`: 320x240, 9 draws, 120 tris, 32,628 tex samples;
  checker ground, two wall tiles, four rotated boxes, A5 car chassis, one
  untextured teal panel, camera inside looking down the scene. Pins:
  nearest (frames 15) `0xD301317AA0053E97`, bilinear (frames 30)
  `0x024D2F5B35827F8A`, mode 3 (frames 60) `0x4EA5221FC61275D5`; mode 2 at
  frames 45 `0xD4C7186D7D3F9EF2`.
- Scene perf median of 5 with thread CPU clock (32,628 samples, 5 one-frame
  samples): flat 1,002,080 ns (spread 999,381..1,006,530); nearest
  1,659,531; bilinear 2,223,942; mode 2 4,874,392; mode 3 2,173,861 (spread
  2,164,361..2,185,141). Mode 3 is 1,171,781 ns over flat (<1.5 ms) and
  2.24x faster than mode 2. Final gate run: flat 1,169,680; mode 3 2,034,310
  (+864,630 ns); mode 2 4,570,392 (2.25x). One earlier test_scene run failed
  the over-flat leg (1,594,560 ns) because single-frame monotonic wall
  samples were preempted on the shared VM; root cause fixed by timing with
  CLOCK_THREAD_CPUTIME_ID (thresholds unchanged).
- Gate `scripts/test_scene.sh` + `scripts/check_scene_fb.py`: 3 pins,
  interpreter/AOT C/LLVM/wasm byte-identical for mode 3, unloosened perf leg,
  teeth `--corrupt-lod-tri` and `--corrupt-scene-tile` land then reject.
  B1 gate PASS; B2 gate PASS; B3 gate PASS; state gate 90/90 + 9/9; render
  gate `--strict` green; full AOT/wasm diffs include scene cart. Docs
  TEXTURE.md, ENGINE_MAP, STATE, WORKLOG; no golden moved.

## C1 — runtime string buffer / dynamic labels (2026-12-15)

- `runtime/src/strings.zig` owns the runtime string buffer in the OutArena
  section `.strings` (outside `c.mem`, never hashed/snapshotted): 64 strings
  × 48 ASCII bytes + 1 length byte = 64 × 49 = 3,136 bytes (`0xC40`), row
  `[len u8][48 bytes]`. `layout.Section` gained `.strings` and
  `out_arena.SECTION_COUNT` is 8; `engine.init` resets/zeros the section.
- Opcodes through `spec/render_spec.toml` (regenerated all six artifacts;
  generated WGSL remains naga-clean): `STR_SET` 0xF0, `STR_APPEND` 0xF1,
  `STR_CLEAR` 0xF2, `STR_INT` 0xF3 (stack form, tier all, no inline
  operands). To make room, the private fused pair range moved `FUSE0`
  0xF0 -> 0xF4 and `FUSE_PAIRS` shrank 16 -> 12 (last four pairs dropped;
  all wire bytes below 0xF0 unchanged). Source selector shared by
  SET/APPEND: `src >= 0` is a text atom handle in `ADDR_TEXTS`; `src < 0`
  encodes global array id `-(id+1)` with each u32 cell's low byte as one
  ASCII byte (extra data). `STR_INT` writes signed decimal at a slot with
  selectable minimum field width including sign (`-12`, width 4 => `-012`),
  slot past end space-fills, INT_MIN-safe via i64, invalid ids no-op.
  Float formatting with N decimals was dropped: it needs a new softfloat
  decimal routine and did not meet the "zero extra cost" condition.
- Compiler AST/parser/checker/codegen/scope/synth/arena/tier walkers plus
  C backend and LLVM backend lower the new statements and emit
  `lila_str_set/append/clear/int` leaves (bridge + header). Loader default
  handles no-operand opcodes; VM dispatch added; AOT C/LLVM/wasm/interp
  tiers all run them. Static `label:` entities keep the positive
  `ADDR_TEXTS` path untouched; spawn `label_str: id` compiles to pseudo-tf
  `UI_LABEL_STR_TF = 0x3FE8`, VM stores `-(id+1)` in `c.ui_label`, and
  `drawLabelGlyphs` has a negative branch reading `strings.visibleLen` /
  `byteAt` before the unchanged static branch.
- Demo `demo/phys3d_hud.lila` (320x240): three labels at y 10/26/42 —
  static baked `FRAME 000 LIVE`, live `FRAME NNN LIVE` rebuilt each
  `update()` via clear + set literal prefix + `str_int(frame, slot 6,
  width 3)` + append suffix, and `DATA` loaded once in `init()` from a
  global u32 array (extra-data source). Analytic glow row keeps the PPM
  present tail active; no full-screen sprite covers the fallback swatch.
- Gate `scripts/test_hud.sh` + `scripts/check_hud_fb.py` +
  `scripts/wasm_hud_frame.mjs`: pins two frames (PPM FNV / HUDPIN
  checksum+ink): frame 10 `0x181CEE44C12D7877` / `0x91EB8E20EF5AE923`
  (ink 456), frame 35 `0x4D19903907F34E15` / `0x12497F666419F29B`
  (ink 458); decodes exact labels and proves static/DATA bands frozen while
  live band changes; interp/AOT C/LLVM PPM byte-identical at both frames
  (3/3 native fns); wasm glyph checksum/ink/state equal native; teeth
  `--corrupt-str-len` and `--corrupt-str-int` print `SABOTAGE ... landed`
  then the checker rejects. Bench (`--hud-bench`, median of 5 runs × 2000
  iterations): final gate run static 345.48 ns/call (totals
  665,000..837,881 ns), dynamic 341.37 ns/call (totals
  678,680..703,330 ns), delta -4.11 ns/call within the ~1% run-to-run
  noise (an earlier identical gate run measured 330.82 vs 333.94,
  +3.13 ns/call).
  Demo added to `scripts/run_diff.sh --all`, `scripts/test_wasm_diff.sh`
  and `scripts/verify.sh`. State gate 90/90 hashes + 9/9 snapshots
  unchanged (no re-record); existing B1/B2/B3 gates unchanged. Missing
  `runtime/src/test_*.zig` and goldens manifest blockers still prevent
  `build_engine.sh --test` and `freeze_goldens.sh --check`.

## C2 — full ASCII font, kerning, label scale, screen-space labels (2026-12-15)

- `engine.glyph5x7` now covers printable ASCII 0x20..0x7E: 95 glyphs × 7
  rows = 665 B (41 existing A-Z/0-9/space/`. - : %` shapes byte-identical;
  54 new lowercase/punctuation glyphs = 378 B of new rows). Unknown bytes
  still return null and draw the fallback swatch. No second font.
- Kerning: `KERN_PAIRS` is a 15-pair table (`A V`, `A W`, `A Y`, `L T`,
  `L V`, `L W`, `L Y`, `P A`, `F A`, `T o/a/e`, `Y o`, `W a/o`, all -1 px
  at scale 1). Explicit spawn flag `label_kern: true` -> pseudo-tf
  `UI_LABEL_KERN_TF = 0x3FE7` -> `ui_label_flags` bit 0. Default off keeps
  the old 6 px advance and the C1 pins bit-identical.
- Scale: spawn `label_scale` (integer or fixed, e.g. `2` or `2.0`) ->
  pseudo-tf `UI_LABEL_SCALE_TF = 0x3FE6` -> `ui_label_scale` in Q24.8
  (256 = 1.0; 0/absent defaults to 1.0; capped at 16x). Integer scales are
  pixel-exact blocks and advances; non-integer glyph edges, advance and
  kerning use floor (`@divFloor(v * scale_q, 256)`). Old carts default to
  scale 1. No depth test is involved; labels write the `ui_text_px` overlay.
- Screen-space: spawn flag `label_screen: true` -> pseudo-tf
  `UI_LABEL_SCREEN_TF = 0x3FE5` -> `ui_label_flags` bit 1. Labels without
  the flag project their anchor (pz = 0) through the existing `c.proj3`
  cam3 path when any cam3 register is nonzero; `label_screen` bypasses
  projection and uses raw screen pixels. Carts with cam3 all zero (C1
  included) stay on the exact legacy screen-pixel path. No new opcode was
  needed, so `spec/render_spec.toml` and generated artifacts are untouched.
- Demo `demo/phys3d_hud_text.lila` (320x240): screen-space `Hud Lock` at
  (10,8); world-projected mixed-case `Mixed AV` with `label_kern: true` at
  (-40,200) and the same text with kern off at (-40,100); screen-space
  `Scale 2x` (integer `label_scale: 2`) and `Scale 3x` (fixed `3.0`) at
  (10,26)/(10,50); `update()` moves cam3 from camx 1..40 so the HUD stays
  fixed across 30+ frames while world labels move.
- Gate `scripts/test_hud_text.sh` + `scripts/check_hud_text_fb.py`:
  pins two frames (10 and 40): frame 10 PPM FNV `0x6A5E7E1D7C2E5A18`,
  HUDPIN `0xCD240ACC18C41753` ink 1388; frame 40 PPM FNV
  `0xE6FF7C0555FB0ADD`, HUDPIN `0x05AADBC4E4F27353` ink 1388. Checks
  95/95 unique ASCII glyph shapes, decodes all five labels, proves the
  screen-space HUD mask is identical across 30 frames while both world
  label masks move, and checks interp/AOT C/LLVM PPM identity (3/3 native
  fns), wasm glyph checksum/ink/state identity, and two teeth:
  `--corrupt-hud-glyph` and `--corrupt-hud-scale` print `SABOTAGE ...
  landed` first then the checker rejects.
- Bench `--hud-text-bench`, final gate run, median of 5 runs × 2000 calls
  (all 8-glyph labels): scale 1 world/kern 220.88 ns/call (median total
  441,760 ns; spread 436,620..449,270 ns => 218.31..224.64 ns/call);
  scale 2 736.17 ns/call (1,472,341 ns; 1,456,110..1,481,911 ns =>
  728.06..740.96); scale 3 1085.91 ns/call (2,171,821 ns;
  2,130,901..2,201,481 ns => 1065.45..1100.74); screen-space scale 1
  169.71 ns/call (339,420 ns; 335,280..341,791 ns => 167.64..170.90).
  C1 `test_hud.sh` still passes unchanged (C1 bench 340.96/368.84 ns/call
  on the scale-1 fast path). Demo added to run_diff --all,
  test_wasm_diff and verify.
- Final gates: cargo test 383 lib + 195 bin pass (2 ignored); state gate
  90/90 + 9/9; fp rules PASS; render_gate --strict ALL GREEN; test_hud
  PASS unchanged; test_hud_text PASS; run_diff --all PASS 41 FAIL 0;
  test_wasm_diff ALL GREEN (26 checks, 16 carts, 480 chain samples + movie).
  Known checkout gaps unchanged: `build_engine.sh --test` needs missing
  `runtime/src/test_*.zig`; `freeze_goldens.sh --check` reports no
  manifest.

## E1 — opt-in PCSS soft shadows (2026-12-15)

- New fixed-point module `runtime/src/softshadow.zig` (all map/lookup maths
  Q16.16 i64/i32; module state outside `c.mem`). Fixed 256x256 light-space
  shadow map, 16 texels/world (16-world side, window centred on the admitted
  caster bbox), sphere-bound casters with `r <= 4` (glow never casts; nearest
  depth `center.axis - radius/2` wins, ties keep lower id; receiver id
  skipped). No default-path change: old carts emit no opcode and keep the
  legacy `Style.light_ang=0.075` closed-form path bit-for-bit.
- Opt-in via `spec/render_spec.toml`: `LIGHT_RADIUS` 0xFC (Q24.8 radians raw;
  default 0 = hard shadow via the existing closed-form `light_ang==0`
  limit) and `SHADOW_PCSS` 0xFD (0/1; runner `--soft-shadows` is the other
  opt-in). Wire space was nearly full: `FUSE0` moved 0xFC -> 0xFE and
  `FUSE_PAIRS` cut 4 -> 2 (dropped `I2F+PUSH_S8` and `PUSH_POOL+ADD_F`);
  generated files rebuilt by `cargo build`. Shared `lila_light_radius` /
  `lila_shadow_pcss` leaves in interp/AOT C/LLVM/wasm; runner applies the
  cart config to `present.Style.pcss` / `light_radius_q`.
- PCSS lookup exact counts/kernel/rounding: receiver depth
  `pd = dot(p,axis) Q16.16 - 5243` (0.08 world bias). Blocker search: 16
  taps (centre + 15 fixed-seed Vogel-disc points, Q8.8, seed 0x5EED1234,
  per-pixel quarter-turn rotation from an integer hash) inside
  `search_tex = clamp(alpha_rad*32,1,12)` texels; offset
  `roundQ16(off_q8 * search_q >> 8)` nearest texel; blocker iff
  `map_depth < pd`; outside/empty/same id is lit; blocker depth is the
  arithmetic floor `floor(sum/count)`; no blocker => vis 1. Penumbra
  `pen_tex = clamp(((pd-bd)*alpha_q16)>>12, 0, 20 texels)` (grows with
  blocker distance). Filtered compare: 16 taps (same pattern) inside
  `pen_tex`, `roundQ16(off_q8 * pen_q >> 8)` nearest texel, lit if
  outside/empty/same id or `pd <= depth`; visibility = `lit_count/16`.
  `toQ16` truncates toward zero after x*65536 (NaN -> 0); `roundQ16` is
  nearest half-away-from-zero; map coords floor `>>16`.
- Demo `demo/phys3d_softshadow.lila` (320x240): ground plane + three boxes
  at heights 0.9 / 1.9 / 2.9 above ground (z staggered 10.86 / 10.16 / 9.45
  so all three ground shadows cross row 176 at x~100/161/213); frames 1..60
  hard (`shadow_pcss(0); light_radius(0.0)`), 61..120 soft
  (`shadow_pcss(1); light_radius(0.10)`).
- Gate `scripts/test_softshadow.sh` + `scripts/check_softshadow.py` +
  `scripts/wasm_softshadow_frame.mjs`: frame 60 PPM FNV
  `0x63C61823219785D0` state `0xFA7E7C2885BE1431`; frame 120 PPM FNV
  `0x5152D4428408E7B3` state `0xB565DFFAF1F36B29`. Measured facts: row 176
  left transition width (10%..85% depth) hard low/mid/high
  0.77/0.75/0.75 px; soft 2.34 < 5.39 < 7.71 px (monotonic); hard frame
  byte-identical to forced `--soft-shadows` radius-0 fallback; soft-vs-hard
  changed 1,136/76,800 pixels (472 > 2 LSB shadow, 664 at 1 LSB bin tail)
  vs empty-scene control floor 0 (empty hard == empty soft);
  interp/AOT C/LLVM PPMs byte-identical and wasm FNV/state equal native.
  Teeth: `--corrupt-softshadow-penumbra` (constant 4-texel radius) and
  `--corrupt-softshadow-blocker` (1-tap centre search) print `SABOTAGE
  softshadow-penumbra|blocker landed` then checker rejects (pin and facts).
- Measured cost (`--softshadow-bench`, 9 interleaved runs, final gate):
  hard median 11,467,826 ns (spread 8,013,835..14,112,657 ns), soft median
  14,898,877 ns (11,980,136..18,378,620 ns), delta +3,431,051 ns (+29.9%)
  per frame at 320x240 (times `present.frameBinned` with PCSS map prep
  included and the same bins for both; bin build is outside). Cost is real
  and opt-in only; cheaper version not shipped: skip lookup on tiles with
  no caster marks, cull lookup to the map bbox, or drop to 8+8 taps.
- Integration: demo added to `run_diff.sh --all`, `test_wasm_diff.sh`,
  `verify.sh`. Final gates: cargo test --release PASS; state gate 90/90 +
  9/9 unchanged; fp rules PASS; `render_gate.sh --strict` ALL GREEN (26/26
  mosaic analytic, no test assertions edited; build/render_gate path
  comments restored); test_hud/test_hud_text/test_carhud/test_audio/
  test_audio_spatial PASS unchanged; test_softshadow PASS; run_diff --all
  PASS 45 FAIL 0; test_wasm_diff ALL GREEN (30 checks, 20 carts, 600 chain
  samples + movie). Known checkout gaps unchanged: `build_engine.sh --test`
  needs missing `runtime/src/test_*.zig`; `freeze_goldens.sh --check` no
  manifest; no ALSA on VM. `build/render_gate` path comments restored before commit.

## E2 — every caster casts (2026-12-15)

- Opt-in all-caster path (`shadow_casters(1)` / runner `--all-casters`); old
  carts emit no new opcode and stay byte-identical (90/90 hashes + 9/9
  snapshots unchanged). Exact old holes: `runtime/src/softshadow.zig:260`
  `if (!(r > 0.0) or r > 4.0) return false;`; `runtime/src/turbo_boot.zig:438`
  `return 1.1;` (mesh/tri row clamp); `turbo_boot.zig:473,542,566`
  `if (rad > 4.0) continue;` (wide casters skipped); `turbo_boot.zig:537,563`
  skip `kind == 6` HUD glyphs; E1 had no world-label caster hook at all.
- New `SHADOW_CASTERS` 0xFE through `spec/render_spec.toml`; wire was full:
  `FUSE0` moved 0xFE -> 0xFF and `FUSE_PAIRS` cut 2 -> 1 (dropped
  `I2F+PUSH_POOL`; kept `RAND_MAX+I2F` at 0xFF). Generated files rebuilt by
  `cargo build`; shared `lila_shadow_casters` leaf in interp/AOT C/LLVM/wasm.
  Opt-in cap is 32 world units; past 32 is treated as a receiver/plane and
  skipped. Default cap stays 4.
- Opt-in map fit: E1 keeps the exact 16-texel/world 16-world side; the
  all-caster path fits the 256x256 map to the admitted caster bbox (one
  world padding, minimum 1 texel/world) so a wide wall + mesh + text fit.
  `drawq` token `0xFFFF` marks a receiver row (`OcclRow.receiver`, the reused
  pad byte); `pcssPrepare` skips receivers and queues world-label extras.
- Mesh casters: `drawlist.meshBound` reads the mesh's own Q24.8 vertices and
  computes the true AABB (`softshadow.meshBoundQ24` / `meshRadiusQ24`);
  `draw3di` captures under the opt-in even when all triangles are
  backface-culled. `lila_mosaic.buildFromDrawq` stages the mesh as its true
  box (Y-up conversion: draw3d Z-up local z -> mosaic Y height, local y ->
  depth). `--corrupt-mesh-radius` forces the old 1.1 clamp.
- World text: `engine.drawLabelGlyphs` captures inked glyph blocks only when
  `!screen_space and cam3Active()`; `label_screen` bit 1 (screen-space HUD)
  never enters the extras list. Opt-in carts use a Y-up `projLabelYUp` for
  the label screen anchor (old carts keep `proj3`); glyph block centers map
  to world points at the label's forward depth and cast as small sphere
  bounds. Screen HUD casts zero pixels.
- Demo `demo/phys3d_casters.lila` (320x240): wall cube half extent 5 at
  x=-8 (10-unit shadow), indexed mesh slab half extents 4/1.5/0.75 at x=0
  via `draw3di`, world label `HI` at x=8 over its own lower patch, screen
  HUD `HUD` at (8,8), three `0xFFFF` receiver patches. Frame 30 pin PPM FNV
  `0x2DB1E38320ACDDA6`, state `0x75F53783A37913A3`. Measured: wall shadow
  span 79 px row 170 (> old 4-unit limit 53.3 px), mesh span 111 px row 176
  (expected 8 units = 106.7 px, tolerance 20%), world-label shadow 98 px,
  HUD removal changed 50 px all inside its glyph box (0 shadow pixels).
  Teeth: `--corrupt-caster-cap` (clamps >4 back out: wall span 23 px, pin
  fails) and `--corrupt-mesh-radius` (1.1 clamp: mesh span 79 px, pin fails).
- Cost (`--casters-bench`, 5 invocations x 9 interleaved off/on runs, 320x240;
  median of the 5 run-medians): off median 8,716,655 ns (run medians
  8,671,063..9,256,225; all-run spread 8,598,144..12,244,197), on median
  12,875,047 ns (run medians 12,804,667..13,684,236; all-run spread
  12,698,366..21,073,111), delta +4,158,392 ns (+47.7%) per frame. Opt-in
  only; the default path never enters the fitted map or extras queue.
- Integration: demo added to `run_diff.sh --all`, `test_wasm_diff.sh`,
  `verify.sh`; wasm `lila_present_frame` now overlays the label glyph plane
  like the runner PPM writer. Final gates: cargo test --release PASS; state
  gate 90/90 + 9/9; fp rules PASS; `render_gate.sh --strict` ALL GREEN
  (26/26, no assertion edits); hud/hud_text/carhud/audio/audio_spatial PASS;
  test_softshadow PASS; test_casters PASS; run_diff --all PASS 46 FAIL 0;
  test_wasm_diff ALL GREEN (31 checks, 21 carts, 630 chain samples + movie).

## C3 — live HUD on the moving 3D car scene (2026-12-15)

- `demo/phys3d_carhud.lila` (320x240) reuses the A5 car drive scene
  (`demo/phys3d_car.lila`): chassis, four wheels, box world and fixed
  follow camera. Three screen-space (`label_screen: true`) HUD labels sit
  at (8,6), (8,20) and (8,40): line 1 is mixed-case `Speed` + live km/h
  integer from chassis body velocity each frame via `str_clear` /
  `str_set` / `str_int` / `str_append`; line 2 is a live `Frame NNN`
  counter; line 3 is the 2x-scaled warning `Over Limit` drawn only while
  `speed_kmh > 20` (spawned/killed `Warn` entity). One world-space `Box`
  label at the green sign box (projected via `cam3`) moves with the
  camera parallax so screen-space and world-space behavior are visibly
  different. No opcode, spec artifact, string layout, physics solver or
  mesh arm changed; the analytic drawq scene uses the demo's cam3 mapping.
- Runtime C3 hooks only (`runtime/src/engine.zig`, `runtime/src/runner.zig`):
  `hud_off` skips `uiLayoutPass` (`--hud-off`), `sabotage_carhud_speed`
  freezes dynamic string id 0 to `Speed 000` (`--corrupt-carhud-speed`),
  `sabotage_carhud_anchor` shifts every screen-space label +1 px
  (`--corrupt-carhud-anchor`) with `SABOTAGE carhud-speed|carhud-anchor
  landed` first; `--carhud-bench` interleaves 5 HUD-on / 5 HUD-off runs
  of `--frames` frames, re-inits between runs and prints median/min/max
  (thread CPU clock). Native runner rebuilt; wasm output is unchanged
  (new native-only hooks optimize away in wasm; normal path identical).
- Gate `scripts/test_carhud.sh` + `scripts/check_carhud_fb.py` pins
  frames 60/120/300 (60 low 17 km/h, 120 high 27 km/h, 300 low 1 km/h):
  - frame 60: PPM FNV `0x8C06FAD37FD4DC3D`, HUDPIN `0xA72A7CB68600FB9F`
    (ink 273), state `0x9B37AB4B9C3CF509`; decodes `Speed 017`,
    `Frame 060`, warning absent, world `Box`@(160,137).
  - frame 120: PPM FNV `0x2CC08FDF61B0AEB4`, HUDPIN `0x9BCA46D481ED1607`
    (ink 679), state `0x87835F922F187C06`; decodes `Speed 027`,
    `Frame 120`, warning present `Over Limit` 2x box (8,40)-(125,53),
    world `Box`@(160,150).
  - frame 300: PPM FNV `0xFB823165BEFE1AAD`, HUDPIN `0x708F21A7BD5888A3`
    (ink 280), state `0x8E948B2850FAA0B0`; decodes `Speed 001`,
    `Frame 300`, warning absent, world `Box`@(99,161).
  Speed integers match chassis velocity saved to SRAM at that frame;
  the HUD prefix pixel mask is identical across all three frames while
  the world label moves (160,137) -> (160,150) -> (99,161) (65.6 px).
  Interp/AOT C/LLVM PPM+SRAM are byte-identical (6/6 native fns), and
  wasm HUD checksum/ink/state match native at all three frames. Teeth
  `--corrupt-carhud-speed` and `--corrupt-carhud-anchor` print
  `SABOTAGE ... landed` then the checker rejects.
- Cost leg (`--carhud-bench`, 300 frames, median of 5 runs with spread;
  final gate run): car scene HUD on 48,134,554 ns (47,490,444..63,505,073),
  HUD off 17,943,709 ns (17,843,918..20,427,741), delta 30,190,845 ns
  (100,636 ns/frame); flat scene (`demo/phys3d_hud_text.lila`) on
  32,506,207 ns (30,458,305..59,824,421), off 1,517,740 ns
  (1,475,451..4,413,052), delta 30,988,467 ns (103,295 ns/frame). HUD
  delta over flat scene = -797,622 ns (-2,659 ns/frame), i.e. parity
  within run-to-run spread: cost is the glyph plane clear/work, not the
  3D scene. Demo added to `scripts/run_diff.sh --all`,
  `scripts/test_wasm_diff.sh` and `scripts/verify.sh` (modeled on C2).
- Final gates: cargo test 383 lib + 195 bin pass (2 ignored); state gate
  90/90 + 9/9 unchanged (no re-record); fp rules PASS; `render_gate.sh
  --strict` ALL GREEN (build/render_gate path comments restored before
  commit); `test_hud.sh` PASS unchanged; `test_hud_text.sh` PASS
  unchanged; `test_carhud.sh` PASS; `run_diff.sh --all` PASS 42 FAIL 0;
  `test_wasm_diff.sh` ALL GREEN (27 checks, 17 carts, 510 no-input chain
  samples + movie arm). Known checkout gaps unchanged:
  `build_engine.sh --test` needs missing `runtime/src/test_*.zig`;
  `freeze_goldens.sh --check` reports no manifest.

## D1 — deterministic integer audio mixer (2026-12-15)

- New mixer in `runtime/src/audio.zig` (legacy tracker/ADPCM path untouched)
  with state outside `c.mem`: 8 samples x 8192 B = 65,536-byte signed 8-bit
  mono PCM store, 32 voices (32 B each, 1,024 B; `MixerState` 1,096 B),
  44,100-frame stereo capture (176,400 B), Q32.32 phase step
  `(rate << 32) / 44100`, linear interpolation with arithmetic shift,
  Q8.8 gain (256 unity), linear pan [-256,256], 64-sample linear attack and
  release ramp (sample 0 silent), exact loop wrap, one-shot self-free and
  singular saturation to signed 16-bit. Master gain Q8.8 on the voice sum.
- Spec opcodes through `spec/render_spec.toml` (generated artifacts rebuilt
  by `cargo build`): `AUDIO_RESET` 0xF4, `AUDIO_LOAD` 0xF5, `AUDIO_PLAY`
  0xF6, `AUDIO_STOP` 0xF7, `AUDIO_GAIN` 0xF8, `AUDIO_MIX` 0xF9 (stack form,
  tier all). Free bytes taken from the old fused range after C1: `FUSE0`
  moved 0xF4 -> 0xFA and `FUSE_PAIRS` reduced 12 -> 6 (remaining pairs
  0..5 kept). Compiler AST/parser/checker/codegen/opt plus AOT C/LLVM arms,
  `lila_audio_*` bridge leaves and VM dispatch added. Runner flags
  `--mix-wav` (writes `out/mix.wav`), `--audio-bench` (5 x one-second
  renders), `--corrupt-audio-gain` (force contributions to zero) and
  `--corrupt-audio-loop` (skip one sample at each wrap). Wasm exports read
  the deterministic capture buffer without an audio device.
- Demo `demo/audio_mixer.lila`: 60 frames x 735 stereo frames = 44,100
  frames (one second). Sample 0 = 22050 Hz square burst hard left (-256)
  at frames 2/22/42; sample 1 = 11025 Hz triangle burst hard right (+256)
  at frames 12/32/52; sample 2 = 44100 Hz triangle loop (1470 frames,
  period 210) centered and looping from init, stopped at frame 58 with
  the 64-sample release ramp; voice and master `audio_gain` exercised.
- Gate `scripts/test_audio.sh` + `scripts/check_audio_mix.py` +
  `scripts/wasm_audio_mix.mjs`: WAV SHA-256
  `1989406712026fd48492fa855f19df647e0f13fe7c32709acc17aace08bea3d0`,
  44,100 frames / 176,444 bytes; state hash ABI `0xB8A9F9FD16B9D481`.
  Measured facts: RMS L 14426.58 / R 8996.71 (floor 2000), left pan
  residual 23517.51 / right 8932.67 (floor 2000), loop wrap RMS 8348.72
  (floor 2000) with 0 period-210 mismatches across WAV frame 7350, ramp
  first frame 0,0 with step 204,204 and steady loop RMS 7759.24.
  Interp/AOT C/LLVM/wasm WAVs byte-identical; both teeth print `SABOTAGE
  audio-gain|audio-loop landed` then the checker rejects.
- Measured cost (final gate, median of 5 with spread): pure mix one second
  of audio 1,203,901 ns (1,180,640..1,211,111 ns); 60-frame demo run
  `--timings` total 2.749 ms (2.718..2.782 ms). Exact sizes (Zig report):
  sample `.audio` store 65,536 B, voice array 1,024 B, `MixerState` 1,096 B,
  capture buffers 176,400 B.
- New Zig unit tests `runtime/src/test_audio_mixer.zig` (8 tests: exact
  interpolation values, 22050/11025 phase steps, loop wrap/periodicity,
  attack/release ramp, saturation, linear pan/master gain, one-shot free)
  pass directly with `zig test runtime/src/test_audio_mixer.zig -lc` and
  are listed in `scripts/build_engine.sh --test`.
- Integration: demo added to `run_diff.sh --all`, `test_wasm_diff.sh`,
  `verify.sh`; docs STATE/WORKLOG/ENGINE_MAP updated. Final gates:
  cargo test --release 383 lib + 195 bin pass (2 ignored); state gate 90/90
  + 9/9 unchanged; fp rules PASS; render_gate --strict ALL GREEN (build/
  render_gate path comments restored); test_hud/test_hud_text/test_carhud
  PASS unchanged; test_audio PASS; run_diff --all PASS 43 FAIL 0;
  test_wasm_diff ALL GREEN (28 checks, 18 carts, 540 chain samples + movie).
  Known checkout gaps unchanged: `build_engine.sh --test` needs missing
  `runtime/src/test_*.zig`; `freeze_goldens.sh --check` reports no manifest.

## D2 — spatial audio and live playback (2026-12-15)

- Additive on D1: listener state (position Q24.8 raw; forward/right vectors
  Q8.8 raw, 256 = 1.0) through new `AUDIO_LISTENER` opcode 0xFB; default
  listener is pos 0, forward +Z `(0,0,256)`, right +X `(256,0,0)` and leaves
  every non-positional D1 voice byte-identical. Explicit opcode chosen over
  reusing `cam3` because cam3 has no right vector and its axes are camera
  axes, not an explicit listener pose. Positional play uses `AUDIO_PLAY_AT`
  opcode 0xFA (stack form, 8 args, returns voice id; x/y/z Q24.8 raw,
  occlude flag). Wire space was full, so `FUSE0` moved 0xFA -> 0xFC and
  `FUSE_PAIRS` shrank 6 -> 4 (last two pairs dropped; bytes below 0xFA
  unchanged). Shared `lila_audio_play_at` / `lila_audio_listener` leaves in
  interp/AOT C/LLVM/wasm; no mesh/physics solver/text/texture changes.
- Per positional voice, once per `d1Mix` call (mix block = one engine frame /
  `AUDIO_MIX` call, not per sample): inverse distance gain with reference
  1.0 world (`REF_RAW=256`) and max 8.0 world (`MAX_RAW=2048`): `dist<=REF`
  -> 256, `dist>=MAX` -> 0, else `trunc(256*(2048-dist)*256 /
  (dist*(2048-256)))` clamped 0..256. Exact Q8 values: d 0/128/256 -> 256,
  512 -> 109, 1024 -> 36, 2048/4096 -> 0. Pan: integer floor sqrt for
  distance, per-axis Q8.8 normalized direction, dot with listener right
  Q16.16 scaled to Q8.8 clamped [-256,256], total `clamp(base_pan+dot,
  -256,256)`. Occlusion: when requested, listener->voice `phys.rayCast(...)`
  with maxDist = exact distance; a hit multiplies gain by `OCCLUDED_Q8=64`
  (0.25). All integer/fixed point, identical across interp/AOT C/LLVM/wasm.
- D2 capture is 88,200 stereo frames (352,800 B) with D1 structures/sizes
  unchanged; legacy `d1_out_l/r` mirror the first 44,100 frames so D1 pins
  stay identical. Runner `--play-audio` opens the default output through a
  dynamic `libasound.so.2` (`snd_pcm_open/set_params/writei/prepare/drain/
  close`), streams 512-frame blocks at 60 Hz pacing while the cart runs,
  and falls back to `out/mix.wav` with a printed reason when unavailable;
  kept out of deterministic gates. `--audio-no-occlusion` gives the same
  voice unoccluded reference; `--corrupt-audio-listener-right` (right vector
  zero) and `--corrupt-audio-atten` (clamp bypass) are the teeth;
  `--audio-spatial-bench` times 9 interleaved 5-second runs each, reported
  per second.
- Demo `demo/audio_spatial.lila` (320x240, car scene from
  `phys3d_carhud.lila`): source A at (-1.5, 0.5, 0.5) period 147 (300 Hz)
  unoccluded, source B at (1.5, 0.5, 2.0) period 245 (180 Hz) occluded by a
  wall collider at z=1.25; camera/listener sweeps x -4.0 -> +0.78 over 120
  frames (listener x raw -1024 + 20*frame); 120 x 735 = 88,200 frames.
- Gate `scripts/test_audio_spatial.sh` + `scripts/check_audio_spatial.py`:
  WAV SHA-256 normal
  `24f9ab94d72da77d65d45f1e04db4de62ddc8a6b441aaaf9237a43b8f054c7dc`,
  no-occlusion
  `7d1df043dde87d83507c5f19ca39e324f74817a74459d67d6a9d905c6852ab61`,
  88,200 frames / 352,844 bytes; state hash ABI `0x7B844D212082482B`.
  Facts: A balance flips at frame 32 (0.918 -> -0.947), B flips at 70/71
  (0.348 -> -0.415); curve max error A 0.00 / B 0.00 Q8.8 (tolerance
  max(3 Q8.8, 3%), 0 bad); occluded/unoccluded ratio 0.2388..0.2500 on 54
  measurable frames, normal quieter on 119/119; interp/AOT C/LLVM (6/6
  native fns) and wasm WAVs byte-identical; both teeth print `SABOTAGE
  audio-listener-right|audio-atten landed` then the checker rejects.
- Measured cost (final gate, median of 9 runs with spread, per second of
  audio): plain voice 900,592 ns (894,840..954,568); positional voice
  925,892 ns (906,426..965,770); delta +25,300 ns (+2.8%). Capture 352,800 B.
- New Zig unit tests `runtime/src/test_audio_spatial.zig` (6 exact tests:
  attenuation values, pan exact/clamp, occlusion factor, listener default/
  setter, positional-at-listener == plain, block integration) pass directly
  with `zig test` and are listed in `build_engine.sh --test`; D1 tests 8/8
  still pass. Live playback fallback observed on this VM (`libasound.so.2
  not found; falling back to out/mix.wav`); real-device audio not tested.
- Final gates: cargo test --release 383 lib + 195 bin pass (2 ignored);
  state gate 90/90 + 9/9 unchanged; fp rules PASS; render_gate --strict ALL
  GREEN (build/render_gate restored); test_hud/test_hud_text/test_carhud
  PASS unchanged; test_audio PASS unchanged (D1 SHA still
  `19894067...a3d0`);   test_audio_spatial PASS; run_diff --all PASS 44 FAIL
  0; test_wasm_diff ALL GREEN (29 checks, 19 carts, 570 chain samples +
  movie). Known checkout gaps unchanged: `build_engine.sh --test` needs
  missing `runtime/src/test_*.zig`; `freeze_goldens.sh --check` reports no
  manifest.

## F1 — exact PCSS cost cut (2026-12-15)

- No new opcode, no wire change, no tap-count change (default 16+16),
  no golden re-record. `runtime/src/softshadow.zig` + `present.zig` add:
  (1) 16x16-tile caster mask over the 256x256 map (16x16-texel tiles,
  3x3 dilated so max 12-texel blocker search cannot cross an empty tile;
  lookup returns 1.0), (2) screen bbox of the caster shadow volume
  (occupied texel bbox +20 texels, depth >= min caster depth -0.25, prism
  base corners + light-axis vanishing point, 3-px margin), skipping whole
  32x32 blocks outside it in `frameBinned` and checking per pixel in
  `lookup`, (3) exact reuse of frame-constant blocker-search tap offsets
  (precomputed 4x16 table on alpha change; compile-time `ROT_PATTERN`).
  Literal trick 3 per-tile blocker-depth reuse was dropped: filter compare
  uses receiver `pd`, and `bd` is computed once per pixel; sharing across
  neighbours is not bit-exact. No 8+8 mode added.
- Counters in bench lines: `tile_skips`, `bbox_skips`, `tap_reuse`. New
  sabotage flags `--corrupt-tile-cull`, `--corrupt-bbox-cull`,
  `--corrupt-tap-reuse` each print `SABOTAGE ... landed`, keep the exact
  pinned frame, and fail the bench checker on the zeroed counter. Existing
  E1/E2 teeth still land.
- Pins unchanged: E1 frame 60 PPM FNV `0x63C61823219785D0`, frame 120
  `0x5152D4428408E7B3`; E2 frame 30 PPM FNV `0x2DB1E38320ACDDA6`, state
  `0x75F53783A37913A3`; interp/AOT C/LLVM/wasm byte-identical; state gate
  90/90 + 9/9 unchanged.
- Cost (pinned CPU0, 5 invocations x 9 interleaved runs, 320x240; median
  of 5 run-medians, range, all-run spread): soft demo baseline hard
  7,688,314 ns (7,609,584..7,925,424; all-run 7,543,544..10,637,155), soft
  9,927,505 ns (9,594,855..10,080,865; all-run 9,534,305..14,626,548),
  delta +2,239,191 ns (+29.1%). Trick 1 soft median 9,024,014 ns
  (-903,491 ns); trick 2 8,462,274 ns (-561,740 ns; bbox_skips=284,480/9
  runs); trick 3 final soft 8,254,825 ns (8,070,275..11,254,925; all-run
  7,915,993..14,162,657; tap_reuse=58,530/9), hard 8,320,484 ns, delta
  -65,659 ns (-0.8%). Casters baseline off 8,644,084 ns (8,611,285..8,833,915;
  all-run 8,565,635..9,135,515), on 12,762,027 ns (12,717,896..13,146,277;
  all-run 12,625,407..13,444,417), delta +4,117,943 ns (+47.6%). Final on
  11,231,946 ns (11,176,866..12,833,947; all-run 10,972,275..18,244,909),
  off 8,657,165 ns (8,617,424..10,638,636; all-run 8,532,815..13,650,907),
  delta +2,574,781 ns (+29.7%); on median -1,530,081 ns (-12.0%) vs
  baseline and below previous E2 published all-run lower bound 12,698,366 ns.
- Gates: cargo test --release PASS; state gate 90/90 + 9/9; fp rules PASS;
  render_gate --strict ALL GREEN (26/26, no assertion edits);
  test_softshadow PASS (3 new F1 teeth); test_casters PASS; hud/hud_text/
  carhud/audio/audio_spatial PASS; run_diff --all PASS 46 FAIL 0;
  test_wasm_diff ALL GREEN (31 checks, 21 carts, 630 chain samples + movie).
  Known checkout gaps unchanged: missing `runtime/src/test_*.zig`,
  `freeze_goldens.sh --check` no manifest, no ALSA on VM.

## Slice 2 — liblila_sim deterministic simulation, physics & math bridge (2026-12-18)

- Added `runtime/shims/liblila_sim.ts` + `runtime/src/sim_shim.zig` + six
  extended SIM_* opcodes (0xFE01..0xFE06, tier "bridge", generated via
  `spec/render_spec.toml`) exposing SplitMix64 RNG, fixed 60 Hz clock,
  zero-libm FMA math, SpatialGrid queries, deterministic A*, 3D rigid-body
  physics and move_and_slide. Frontend intercepts `Math.random`, `Date.now`,
  `performance.now`, `Math.sin/cos/atan2/exp/pow` into the bridge. Physics
  state is covered by an optional snapshot trailer after 44+MEM_SIZE.
- LILA-SSA lowerer supports arrays, spawn special fields, spatial/A* and
  phys statements/builtins (`Native` instructions); Slice 1 proof module
  and 14 lila_ssa unit tests unchanged.
- Gate `scripts/test_shim_sim.sh` PASS 19 FAIL 0: 360-frame 3-tier parity
  end hash `0x49DD8909759AC503` (Zig VM = WASM = C AOT = LLVM AOT), 36/36
  chain samples, 4 KiB Merkle root tree==full `FB1060E22F2F0682`
  (458 windows), rollback parity `0x8889FA159887C0E4` on WASM + native C
  ABI (snapshot 2,098,540 bytes, 1,344-byte physics trailer; step 61
  differs), sabotage legs land on SSA/input/snapshot, timing median of 5
  with spread (runner 85.33 ms; WASM 141.46 ms).
- Standing gates: cargo test --release 592 passed / 0 failed; state gate
  90/90 + 9/9; fp rules PASS; render_gate --strict ALL GREEN;
  test_lila_ssa_abi PASS 30 FAIL 0; test_front_ts PASS.

## Slice 3 — general TS/JS lowering to verified LILA-SSA (2026-12-18)

- Added `compiler/src/front/ts_general.rs`: mechanical general-TS front end
  (parser + AST + lowerer weaving hidden `__mem`/`__ssa_regs`/`__heap`/
  `__ssa_fp` globals) covering classes/inheritance (fields, constructors,
  `extends`, `super`, overrides, virtual dispatch), closures/upvalues
  (counters, nested functions, mutating captures), `Float32Array`/
  `Uint16Array`/`Uint8Array` with bounds-checked loads/stores and wrap
  semantics, `switch` fallthrough/default, `for-of`, `for-in`, `do-while`,
  labeled `break`/`continue`, early loop returns, and arrays/pools with
  push/pop/grow. Unsupported constructs fail loudly with named errors; the
  legacy `Lila.*` paths are untouched.
- Added an `ObjArr` element type plus a local type-refinement pass for empty
  array literals (`[]` + `push`/`for-of`/`pop`/index), fixed method names
  such as `get` and function-type parameters (`(x: number) => number`).
- `compiler/src/codegen.rs`: `gen_ssa` consumes the verified LILA-SSA
  `Module` directly (verified before lowering); adds local-slot register
  allocation for non-overlapping live intervals (params in locals, spills
  through `__ssa_regs` based on `__ssa_fp`, base saved/restored in slot 31),
  phi-edge copy elision/scratch fallback, flat CFG block dispatch, and
  reachable-helper pruning. `compiler/src/lib.rs` routes the hidden marker
  pair through `lila_ssa::lower_program` -> `verify` -> `gen_ssa`; legacy
  carts keep the byte-identical old path. `lila_ssa.rs` collects local `let`
  types before return-type inference.
- Routing: `front::load_source` validates legacy-emitted LILA and falls back
  to general lowering when it does not check (legacy errors stay loud for
  unsupported syntax); `LILAC_FORCE_GENERAL_TS=1` forces general lowering for
  conformance/fuzz; `lilac front`, `lilac ssa`, `lilac build`, `aot` and
  `aot-llvm` all consume the general path.
- Tests: 76 `demo/ts_completeness/case_*.ts` conformance programs (classes
  14, closures 14, typed arrays 13, control flow 24, arrays/expressions 11)
  plus `demo/ts_completeness/long_diff.ts` (360-frame differential cart);
  `scripts/test_front_ts.sh` updated so closure/new-in-function/switch
  fallthrough are accepted while the remaining rejects stay loud.
- New gate `scripts/test_ts_completeness.sh`: PASS conformance 76/76,
  deterministic fuzz 250/250 on all tiers (Zig VM + C AOT + LLVM AOT + WASM,
  lower + SSA verify + matching expected score + matching state hashes +
  zero crashes + VM stack last=0), 360-frame long cart end hash
  `34DDCD4E950CF633` (4/4 tiers equal), 4 KiB Merkle root
  `DF1E240444FD9EA5` over 458 windows (tree==full), WASM save@0 ->
  step60 -> load -> step60 parity `EDD07D2805616F70` (61-step
  `5D1C6E1436F08CA0` differs), sabotage 5/5 (input mutation landed and
  caught by expectation check; SSA op mutation landed and rejected with
  `E_SSA_FORMAT` for classes, closures, typed arrays, control flow and
  arrays/pools), timing median of 5 runs: 32.6 ms (min 30.8, max 36.3,
  spread 5.5 ms / 16.9%) over 16-case lower+verify+codegen workload.
- Standing gates: cargo test --release 397 lib + 195 bin passed (2 ignored)
  0 failed (592 passed); state gate 90/90 hashes + 9/9 snapshots match
  golden; fp rules PASS; render_gate --strict ALL GREEN; test_lila_ssa_abi
  PASS 30 FAIL 0; test_front_ts PASS (6 rejections loud, 3 general-TS
  accepts); test_shim_sim PASS 19 FAIL 0. Render cache and `game.wav`
  restored; temp files removed.


## Slice 6 — general browser-JS front end and DOM/WebGL runtime (2026-12-19)

- Added the general browser-JS pipeline: `scripts/js_front.mjs` (Acorn parser,
  general HTML/JS -> normal `.lila`, no game-specific names/heuristics),
  `runtime/src/dom_js.zig` (DOM/CSS/Canvas2D/WebAudio/WebGL/events/rAF helper
  through DOM_OP selector 65, contract in `docs/SLICE6_JS_ABI.md`),
  `runtime/src/dom_gl.zig` (software WebGL/GLSL node renderer), and compiler
  checker/scope/retype/codegen/LILA-SSA/GLSL wiring. `dom_js.resetSession()`
  and `dom_gl.reset()` run in `engine.init`; WASM/C blob staging is 1 MiB;
  `runner.zig` has `--hashes-out`, `--js-ppm`, `--js-ppm-frame`,
  `--js-ppm-samples`; `wasm_diff.mjs` honors `LILA_WASM`, writes
  `--hashes-out`, dumps the full memory; `lila_aot_diff.c` aligns post-frame
  ABI hashes and movie input; RG10 probe/WGSL evaluator support the game FS
  varyings/uniforms.
- Fixed an incremental-Merkle bug exposed by dynamic heap growth:
  `timetravel.zig`'s fallback cleared `page_dirty` for every page (including
  inactive pages above the current heap), so pages activated later could keep
  a stale `page_hash` from a previous engine init. The fallback now clears only
  the pages it hashed; inactive pages stay dirty until activation. This
  removed the sparse pass-1/pass-2 AOT hash mismatches while memory was
  already identical.
- Gate `scripts/test_turbo_rush_mosaic.sh` PASS 31 FAIL 0 (legacy S3 gate kept
  as `scripts/test_turbo_rush_mosaic_s3.sh`), on the exact unmodified source
  `demo/turbo_rush/turbo_rush_source.html` (175236 B, sha256
  `b331a246c15f4bc316c4de04b0b63d3eb7fca8d5605aa6e6761b804be659b396`):
  - `js_front` -> `game.lila` 1,236,553 B -> LILA-SSA verified (225 fns, 4693
    blocks, 219473 insts, 220050 regs, 596 phis) -> `lilac build` `game.libyte`
    489172 B, 334125 instr code; VS/FS/FSG -> naga-validated WGSL (1123 / 642
    / 4374 B).
  - 300 frames, seeds 7 and 8, all 300 chain hashes identical across Zig VM,
    WASM, C AOT and LLVM AOT (0 mismatches): seed 7 first
    `BE7500DECEE5DCD8` final `0xFED85A2040BD17E9`; seed 8 first
    `B27C49C877C9BA41` final `0x77528E726D34AF20`; both AOT harnesses report
    `FINAL abi interp == aot`; runner `js error=0 frames_presented=300`.
  - 4 KiB SimArena Merkle roots `tree == full`: seed 7 `0xB41727FC628492B1`,
    seed 8 `0xEB2F3C5B558995AF`, 1930 windows each.
  - Rollback save0 -> 60 -> load -> 60 == 60 and step61 differs on both WASM
    and native C ABI: step60 `0xE524C3BBC8900FC9`, step61
    `0x14132AEF408B3270`, snapshot 8,388,652 B.
  - Frame 150 512x384: 21/21 pixel-region checks pass (sky clear actual
    `#9ED9F5` 17898, CSS vignette `#86BBDC` 18650, sun 1359; asphalt `#494E5A`
    from source `#4A4F5C` 26254, dashes 244; grass left/right 7503/7428,
    dark/light 23594/23208; brown trunk 90, leaves 4001/2970; red car 3120,
    cabin 906, spoiler 172, wheels 68/152, tail-lights 307/296, soft shadow
    274; hearts 3x276; SCORE white 320/yellow 1071; speed 850; BOOST yellow
    1501/navy 744). Spec note printed by the gate: `#72B6E8` count 0 — the
    source clears `.62,.85,.96` and uses CSS sky `#9FDDF7`/vignette `#86BBDC`,
    so the check uses the source-derived colours honestly, not a fake match.
  - Visual sanity: 11 sampled 512x384 frames (0,30,...,299), blank=0,
    white=0, clusters 72..82 (avg 78.2), distinct=11.
  - RG10 game FS: Zig `@Vector(8,f32)` vs naga WGSL 0-diff, first
    `0xC94341DB`; WGSL literal 0.52->0.26 sha `8a9415d11b20cd7e` ->
    `1e1b039b372ca5b0` breaks parity.
  - Sabotage legs landed: tampered source copy sha `b331...` ->
    `95f75b47...` rejected; road colour `#4A4F5C` -> `#FA4F5C` copy builds and
    runs 151 frames then pixel check fails (`FAIL: asphalt road count=0`),
    original sha stays pinned.
  - Timing median of 5 (frames=5, idle): runner 1183.77 ms (min 1145.91, max
    1291.50, spread 145.59); WASM via node 3506.94 ms (min 3411.27, max
    3658.19, spread 246.92; includes node startup). Samples logged in gate.

- Standing gates: cargo test --release 594 passed / 0 failed (399 lib + 195
  bin, 2 ignored); state gate 90/90 hashes + 9/9 snapshots golden; fp rules
  PASS; render_gate --strict ALL GREEN; test_lila_ssa_abi PASS 30 FAIL 0
  (the E_SSA_STACK negative case now uses register 70000 because JS-lowered
  functions raised MAX_REGS_PER_FN to 65536; the verifier assertion is
  unchanged); test_front_ts PASS; test_shim_sim PASS 19 FAIL 0;
  test_ts_completeness PASS conformance 76/76 + fuzz 250/250 + long 360f
  `34DDCD4E950CF633` (4/4 tiers, Merkle `DF1E240444FD9EA5`) + sabotage 5/5
  (timing median 34.0 ms); test_shim_webgl PASS 26 FAIL 0;
  test_shim_2d_audio PASS 28 FAIL 0; legacy S3 gate
  `scripts/test_turbo_rush_mosaic_s3.sh` PASS (its HUD font lookup now reads
  the shared `runtime/src/font5x7.zig` moved in Slice 5; HUD, texture, shadow,
  audio checks and four sabotage legs still enforced). `game.wav` and
  `build/render_gate` restored; temporary gate build output removed.

## Slice 1 — full Turbo Rush end-to-end hardening (2026-12-19)

- New gate `scripts/test_turbo_rush_full.sh`: **PASS 40 FAIL 0** on the exact
  unmodified `demo/turbo_rush/turbo_rush_source.html` (175236 B, sha256
  `b331a246c15f4bc316c4de04b0b63d3eb7fca8d5605aa6e6761b804be659b396`).
  Zero heuristic AST hacks; JS frontend -> LILA-SSA verified before lowering
  -> `lilac build`; source-copy sha sabotage, road-colour byte sabotage and
  WGSL literal sabotage all land and fail their pixel/parity checks.
- Build facts: `game.lila` 1,237,566 B -> LILA-SSA verified (225 fns, 4693
  blocks, 219,619 insts, 220,196 regs, 596 phis) -> `game.libyte` 489,539 B
  (334,369 instr code); VS/FS/FSG naga WGSL 1123/642/4374 B (FS nodes 1136
  B); runner 14,021,912 B, wasm 997,265 B, liblila_all.so 9,381,632 B.
- Four-tier bit-exact determinism (300 frames, seeds 7 and 8, wyhash state +
  chain): seed 7 first `5DB580102FB58B3E` final `0xDB342CDA8A7A521B`; seed 8
  first `2A2D644B438296F7` final `0xFB0F6724AA8A5746`; 0 mismatches across Zig
  VM, WASM, C AOT, LLVM AOT; both AOT harnesses two-pass `interp == aot`;
  runner `js error=0 frames_presented=300`. 4 KiB SimArena Merkle root
  `tree == full` over windows=1930: seed 7 `0x3BAA1B1A68CB2D13`, seed 8
  `0x362BA3141C236A83`.
- Rollback save0 -> step 60 -> load -> step 60 parity on WASM and native C
  ABI: step60 `0xFE2CEDB0389895A5`, reload equal, step61
  `0x4CCEB308ED97C6AE` differs; snapshot 8,388,652 B.
- Frame 150 512x384: 21/21 pixel-region checks pass (sky `#9ED9F5` 17898,
  vignette 18656, sun 1359; asphalt 26254, dashes 244; grass left/right
  7503/7428, dark/light 23594/23208; brown trunk 90, leaves 4001/2970; red
  car 3120, cabin 906, spoiler 172, wheels 68/152, tail-lights 307/296, soft
  shadow 274; 3 hearts 276 each; SCORE white 320/yellow 1071; speed 850;
  BOOST yellow 1501/navy 744). Spec note printed honestly: `#72B6E8` count 0;
  source clear `.62,.85,.96` and CSS sky `#9FDDF7`/vignette `#86BBDC` used.
- Visual sanity 11 sampled frames: blank=0, white=0, clusters 72..82 (avg
  78.2), distinct=11. RG10 game FS Zig `@Vector(8,f32)` vs naga WGSL 0-diff,
  first word `0xC94341DB`.
- Slice 1 subsystem evidence from compiled frames/state (138 checker
  assertions in 6 modes + 2 clean probe-run checks):
  - Start menu (18): title yellow 5120, ribbon green 6476, navy/white UI
    14089/51630, scene sky 10092; six swatch fills 936 px each; START
    ENGINE yellow 22236; scroll #menu 330 shows swatches/START; name plate
    `Gate Driver`, start button DOM, 6 swatches DOM.
  - CSV/TSV parser (8): CSV `2 questions loaded — good luck, drivers!
    (1 line skipped) Line 4: need question + answers + correct column`;
    TSV loads 2 with no skip; setChip `Custom set: 2 questions loaded`;
    storage `tr_questions` JSON arrays for both banks.
  - Six paint swatches (12): DOM `sel=[i]` + storage `tr_color=i` for
    0..5; car renders (ROI x180..305 y255..340, colour-vector classifier)
    counts red `[3120,906,0,0,0,0]`, blue `[182,3844,0,0,0,0]`, yellow
    `[182,906,2938,0,0,0]`, green `[182,906,0,2937,0,0]`, purple
    `[182,906,0,0,2938,0]`, orange `[182,906,0,0,0,2938]`.
  - Default quiz state machine (27): banner `QUESTION INCOMING!` red 28232 /
    white 4626 / blue 0; Q1 `6 + 5 = ?` options `11 A 8 B 14 C 12 D`; 4
    fresh tiles, white 47348, tiles r/b/y/g 9326/8969/12599/9725, navy
    13242; HUD score 168 -> 218 (+50), 3 hearts; correct tile index 0
    `q-tile lock correct`; panel closes (blue 0, white 5048).
  - Custom CSV quiz (25): `What is 2+2?` options `3 A 4 B 5 C 6 D`, correct
    tile index 1 B, +50 (168 -> 218), closes, custom bank persisted.
  - Gameplay + Wrecked (48): seed 7 straight 2600f quiz-off HUD 3 hearts;
    coins chain 40 px, pickup coins=1; collision red pop 285 px, heart lost
    1; f1520 ramp orange 163, magnet item red 186, chip hidden; f1600
    yellow traffic 426 px, coin trail 144, red body 2894; seed 8 f600 box
    truck white cargo 895 px + blue cab 169 px; Wrecked white 132563, red
    title 3075, yellow 5022, overlay flex, `WRECKED!`, final score 1040,
    distance 1242 m, coins 1, quiz 0/0, all hearts lost. Magnet run seed 7
    (steer left 1460..1639): chip hidden f1520, visible f1560 timer 10,
    orange chip 490 px vs 0 before, timer counts 10/9/8, one collision heart
    lost=1, HUD intact score 467 coins 1. Soft shadows visible in frame150
    and Wrecked.
- Timing median of 5 runs (5 frames, idle) with spread: runner 1207.56 ms
  (min 1163.09, max 1360.26, spread 197.17); WASM via node 3733.65 ms (min
  3432.95, max 4289.32, spread 856.36; includes node startup).
- Memory (memory KB recorded for this slice): `mem_kb=8192.0`
  (`mem_bytes=8,388,608`), `snapshot_kb=8192.0` (`snapshot_bytes=8,388,652`),
  JS `heap_kb=785.3` (`heap_bytes=804,140`).
- General frontend/runtime features added to support the unmodified page (no
  game-specific names or AST patterns): CSS block/flex/grid layout with
  `grid-template-columns`, `align-self/align-content`, `margin:auto`,
  flex-grow/basis, absolute/fixed positioning and scroll containers;
  `:nth-child/:first-child/:last-child` selector support and specificity;
  `clamp()/min()/max()` px folding in `js_front.mjs`; general regex engine
  (`RegExp` parse/search), `JSON.parse/stringify`, recursive `querySelectorAll`
  / class collection over dynamic DOM nodes, classList toggling, per-frame
  computed-property cache, UTF-8/code-point text wrapping by pixel width
  (fixes heart glyphs and wrapped quiz text), plus deterministic debug hooks:
  `runner.zig` `--js-events` (fixed-tick click/setvalue/scroll with escaped
  payloads), `--js-dom-dump`, `--js-dom-dump-samples`; `dom_js.zig` DFS
  `debugFind`/`debugDump` including dynamic nodes and localStorage.
- Standing sweep: cargo test --release 594 passed / 0 failed (399 lib + 195
  bin, 2 ignored); state gate 90/90 hashes + 9/9 snapshots golden; fp rules
  PASS; render_gate --strict ALL GREEN; test_lila_ssa_abi PASS 30 FAIL 0;
  test_shim_sim PASS 19 FAIL 0; test_ts_completeness PASS conformance 76/76 +
  fuzz 250/250 + long 360f + sabotage 5/5; test_shim_webgl PASS 26 FAIL 0;
  test_shim_2d_audio PASS 28 FAIL 0; `scripts/test_turbo_rush_mosaic.sh`
  PASS 31 FAIL 0 (legacy gate kept working). Temporary engine profile
  restored; `game.wav`, `build/render_gate` and gate outputs cleaned.

## Slice 14c-2 — integer Vorbis PCM decode (native-only)

- `runtime/src/vorbis.zig` + `vorbis_twiddle.zig`: streaming fixed-point
  Vorbis decoder (floor 1, residues 0/1/2, lookup 0/1/2 codebooks, mono/stereo
  coupling, block sizes 256..2048, 48 kHz; 44.1 kHz -> `E_VORBIS_BAD_RATE`).
- `lilac forge ogg --decode <in.ogg> -o <out.wav>` pinned WAVs: birdsong
  144,000 frames sha256 `2002c543...`; stereo_couple 4,800 frames sha256
  `d21b0938...`. Cross-runtime Zig interpreter = C AOT = LLVM AOT =
  `2002c543...` via baked `ogg_file` + `ogg_decode_load` (`runner
  --ogg-decode-out`). Reference soundfile 0.14.0/libsndfile 1.2.2 max abs
  1/2, RMS 0.499/0.540, corr >= 0.99999989.
- Decoder native-only; Wasm off/on pins unchanged (`1,081,598 B / 32a23fd8...`,
  `1,082,237 B / b3169db6...`). Gate `scripts/test_vorbis_decode.sh` PASS=25
  FAIL=0 SKIP=0; added to `scripts/test_audio.sh`. State hash at tick 5 stays
  `0x0EE8340D99DBA6FF` on all four runtimes. Details in `docs/AUDIO.md`.

## Slice 14c-3 — Ogg playback through the mixer ABI + output sink

- `audio_clip_load` accepts baked `__ogg_dataN` (native-only behind `OGG`),
  streaming decode directly into the bounded mixer store (cap
  `MIX_CLIP_SAMPLES = 131,072` i16 samples shared; overflow returns -2
  `E_AUDIO_CLIP_CAP`). No new opcode/wire version; `audio_play` now selects
  the 14a mixer for `__ogg_dataN` carts too. Ogg decoded voices pass through
  the same bus gains/LP/delay/soft clip.
- Fixture `tests/audio/audio_ogg_fx.lila`: 15,360 stereo frames, 61,484 B,
  peak 25,331, sha256 `c0879b7f2cd22430e6a31b94f1c9dc543cca1fd2a5ddc243a95d5755f302e4b1`
  (Zig = C AOT = LLVM AOT).
- Runner `--audio-sink null|capture:<wav>|alsa` in `runtime/src/audio_sink.zig`:
  consumes the same 256-frame integer block as `--audio-render`; capture bytes
  equal offline WAV sha exactly; ALSA 48 kHz S16_LE stereo behind `AUDIO_SINK`
  knob (default off), missing device prints `E_AUDIO_NO_DEVICE` and keeps the
  game running. State hash stays `0x0EE8340D99DBA6FF` with sink off/null/
  missing-ALSA and across all four runtimes. Hardware listening/playback is
  NOT VERIFIED (headless CPU, no sound card/libasound).
- Wasm AUDIO+AUDIO_FX sizes: OGG off 1,085,212 B, on 1,085,947 B (+735 B,
  native-only decoder); default 14c-2 pins unchanged; playback-off native
  object links no `E_VORBIS_*` decode strings. Timings 128x96 60 frames:
  sink off median 2.200 ms (spread 1.914), sink on median 2.146 ms (spread
  0.076); delta smaller than spread, no speedup claim. Gate
  `scripts/test_ogg_playback.sh` PASS=41 FAIL=0 with three asserted sabotage
  legs; folded into `test_audio.sh`. Details in `docs/AUDIO.md`. Final
  gates: compiler `cargo test --release` 446 + 195 pass (2 ignored), state
  90/90 + 9/9, fp PASS, render strict ALL GREEN, audio chain all green (D1,
  30/0, 48/0, 25/0, 41/0), ogg parse 58/0, six Wasm-pin scripts 51/0, 22/0,
  19/0, 26/0, 17/0, 20/0 with engine Wasm `1,081,598 B / 32a23fd8...`
  unchanged.

## Slice 14d-1 — Ogg Opus container and header parse only

- `runtime/src/opus.zig` reuses the existing `ogg.zig` page/CRC reader (no
  second container reader) for OpusHead + OpusTags and a TOC scan of every
  audio packet (config/stereo/frame-count code, frame sizes, total frames,
  packet length vs demanded frame count, page granule vs summed duration).
  Named errors: `E_OPUS_BAD_MAGIC`, `E_OPUS_BAD_VERSION`,
  `E_OPUS_BAD_CHANNELS`, `E_OPUS_BAD_MAPPING`, `E_OPUS_BAD_TAGS`,
  `E_OPUS_TRUNCATED`, `E_OPUS_BAD_PACKET`, `E_OPUS_BAD_GRANULE`; Ogg faults
  keep `E_OGG_*` (`E_OGG_BAD_CRC`). No PCM decode/playback in this slice.
- `lilac forge opus --info <file>` prints channels, input sample rate,
  pre-skip, packets, total_frames_48k, toc_config, mapping_family,
  first_granule, last_granule. `opus_file` bakes to `__opus_dataN` (max 4,
  cell 0 length + packed LE words, validated at build); no new opcode/wire
  version. Compiler wrapper is `compiler/src/opus_format.rs` over static
  `libopus_parse.a` from `runtime/src/opus_c.zig`.
- Fixture `tests/audio/opus_music.opus`: 7,295 B sha256
  `34593252d36280a0676335c6fd613f60d5882ee4922a9239b3e316beca799f24`
  (CC0 music.wav x4, venv soundfile/libsndfile OGG OPUS); facts channels=2,
  input_sample_rate=48000, pre_skip=312, packets=21, total_frames_48k=19680,
  toc_config=31, mapping_family=0, first_granule=12480, last_granule=19512.
  Nine derived error fixtures cover every named Opus error plus bad packet,
  granule and page CRC.
- `OPUS` knob default off in `engine_config.zig` / `engine_profiles.sh`.
  Wasm SIMD off 1,081,598 B / `32a23fd8...` (default pin unchanged), on
  1,084,722 B / `de122930...` (+3,124 B); off exports no `lila_opus_probe`
  and contains no `E_OPUS_*` strings. State hash stays
  `0x0EE8340D99DBA6FF` at tick 5 on Zig, C AOT, LLVM AOT, Wasm off/on; no
  timings (run path unchanged). Gate `scripts/test_opus_parse.sh` PASS=74
  FAIL=0 with three asserted sabotage legs (TOC length check, zero pre-skip,
  CRC skip), folded into `test_audio.sh`. Details in `docs/AUDIO.md`. Final
  gates: compiler `cargo test --release` 449 + 195 pass (2 ignored), state
  90/90 + 9/9, fp PASS, render strict ALL GREEN, audio chain all green (D1,
  30/0, 48/0, 25/0, 41/0, 74/0), standalone ogg playback 41/0, ogg parse
  58/0, six Wasm-pin scripts 51/0, 22/0, 19/0, 26/0, 17/0, 20/0 with engine
  Wasm `1,081,598 B / 32a23fd8...` unchanged.

## Slice 14d-2b — CELT decode to PCM (fixed-point)

- `runtime/src/opus_celt.zig` decodes CELT configs 16..31 (mapping family 0,
  mono/stereo, long/short blocks, allocation, band energy/shape, PVQ stereo,
  TF, anti-collapse, denormalise, fixed `cosMdctQ15` inverse MDCT, window +
  overlap-add, postfilter, de-emphasis, pre-skip/stop trim, de-interleave)
  one packet at a time into the caller's bounded i16 store; no float in the
  decode path and no whole-stream PCM buffer. Configs 0..15 return
  `error.UnsupportedMode` -> `E_OPUS_UNSUPPORTED_MODE(config=N)` and real
  libopus-encoded fixtures `tests/audio/errors/opus_silk_c00..c15.opus`
  cover all 16 configs.
- `runtime/src/opus_decode_probe.zig` decodes Ogg Opus to raw PCM through a
  131,072-i16 bounded store. Reference PCM from Python soundfile 0.14.0 /
  libsndfile 1.2.2 is checked in at `tests/audio/opus_music_ref.pcm`
  (sha256 `31f18388...`). Numbers vs soundfile: stereo `opus_music.opus`
  19200 frames, max abs **5**, RMS **1.374583**, corr **0.999999989449**,
  first `[-107,-107,506,506]` vs `[-108,-108,504,504]` (same 312 pre-skip and
  19512 granule trim; gain 0; no tuning). Mono `opus_mono.opus` 1608 frames,
  max abs **3**, RMS **1.303697**, corr **0.999999984583**. Transient
  `opus_transient.opus` 7368 frames, max abs **2**, RMS **0.444229**, corr
  **0.999999899807**.
- Gate `scripts/test_opus_decode.sh`: **PASS=28 FAIL=0**, folded into
  `scripts/test_audio.sh`; pure-stdlib `scripts/check_opus_decode.py`.
  Three sabotage legs asserted before compile and caught: skip overlap-add
  tail (corr 0.9889), zero pre-skip trim (corr 0.6293), skip anti-collapse
  (transient RMS 0.9036 > 0.8 / max abs 8 > 4). 14d-2c remains: mixer/bus/FX
  wiring, capture WAV, three-runtime pins, timings, Wasm size on/off.
- Final gates: `cargo test --release` 449 lib + 195 bin pass (2 ignored),
  state 90/90 + 9/9, fp PASS, render strict ALL GREEN, full `test_audio.sh`
  rc=0 including the new Opus decode 28/0 gate; standalone ogg parse 58/0,
  ogg playback 41/0, opus parse 74/0, opus celt core 6/0, six Wasm-pin
  scripts 51/0, 22/0, 19/0, 26/0, 17/0, 20/0. State hash stays
  `0x0EE8340D99DBA6FF` at tick 5; existing golden hashes unchanged.

## Slice 14d-2c — Opus mixer playback, WAV pins, timings, Wasm size (Slice 14 end)

- `runtime/src/opus_rt.zig` is the native-only Ogg Opus clip loader: parses
  with `opus.zig`, decodes packets one at a time with the fixed-point CELT
  decoder straight into the caller-owned bounded `MIX_CLIP_SAMPLES` (131,072
  i16) store; no whole-stream PCM buffer. `audio.zig` detects a baked
  `__opus_dataN` blob by OggS + first-packet `OpusHead`, prints
  `E_AUDIO_CLIP_CAP` and returns -2 on overflow, and returns -3 with the named
  `E_OPUS_*` error on decode failure (real SILK config 0 prints
  `E_OPUS_UNSUPPORTED_MODE(config=0)`). `compiler/src/codegen.rs` routes
  `audio_play` to the 14a mixer for `__opus_dataN` programs. Wasm keeps only
  the detection branch (returns -3); the decode path is native-only, like
  Vorbis.
- Fixtures: `audio_opus_plain.lila`, `audio_opus_fx.lila` (buses 1/2/3 with
  low-pass, delay and soft clip), `audio_opus_cap.lila` (baked
  `opus_cap.opus`, 23,987 B, sha256 `189e71a8...`, 72,000 stereo frames =
  144,000 samples > cap), `audio_opus_bad.lila` (real SILK config 0).
- Pinned WAVs at 128x96, 60 frames = 15,360 stereo frames (61,484 B):
  - plain: peak 14,447, nonzero 30,652, sha256
    `8c4ab503fbde5d5f6076c4d755b8dafafa3739e1a1ffe41c22ca12cb68127b55`.
  - FX: peak 25,263, nonzero 30,702, sha256
    `d0644ff0ffe2b0dc5adde8556f45b579d01a8ef668ecaad9c0b03929dd6c9797`.
  - Zig = C AOT = LLVM AOT for both WAVs and both `capture:` sinks; capture
    bytes equal the offline `--audio-render` WAV bytes. No runtime differs.
- Gate `scripts/test_opus_decode.sh`: **PASS=76 FAIL=0**, folded into
  `scripts/test_audio.sh`. Existing three decode legs still pass. New wiring
  sabotage legs assert markers before compile/run and fail the pin: skip FX
  (`2aed40cf...`) and drop last partial block (`7347dafb...`).
- Wasm with AUDIO/AUDIO_FX: OPUS off **1,085,212 B**, on **1,088,690 B**,
  delta **+3,478 B**. On Wasm exports only `lila_opus_probe` (parser) and has
  no CELT decoder error strings or decode export; off has no `E_OPUS_*`
  strings/export. Default pins unchanged: OPUS off 1,081,598 B /
  `32a23fd8...`; on parser-only 1,084,722 B / `de122930...`. Native OPUS-off
  runner object has no `E_OPUS_*` strings, no `lila_opus_probe`, and no
  `opus_celt`/`opus_rt` symbols (`strings` + `nm -a`).
- Timings `audio_opus_fx.lila`, 128x96, 60 frames, 7 runs each alternating,
  `turbo total` ms: OPUS off median **1.943 ms** (min 1.912, max 2.124,
  spread 0.212; samples `[1.932,2.124,1.943,1.916,1.960,1.912,2.016]`);
  OPUS on median **2.063 ms** (min 2.022, max 3.441, spread 1.419; samples
  `[2.204,3.441,2.210,2.063,2.025,2.022,2.055]`). Delta +0.120 ms is below
  the on spread; no speedup claim.
- State hash stays `0x0EE8340D99DBA6FF` at tick 5 on Zig, C AOT, LLVM AOT
  and Wasm with OPUS off/on. No sound card here: no listening test was
  possible. Slice 14 covers 14a mixer/output, 14b FX, 14c Ogg Vorbis
  playback/sink, 14d Opus parse, entropy core, CELT PCM decode and mixer
  wiring; it does not cover SILK/hybrid decode (configs 0..15 rejected),
  Opus Wasm decode, or hardware ALSA playback.
- Final 14d-2c sweep, one gate at a time: compiler `cargo test --release`
  449 lib + 195 bin pass (2 ignored); state 90/90 + 9/9; fp PASS; render
  strict ALL GREEN; full `test_audio.sh` rc=0 (D1, audio14 30/0, audio_fx
  48/0, Vorbis 25/0, Ogg playback 41/0, Opus parse 74/0, Opus celt core
  6/0, Opus decode 76/0); standalone ogg parse 58/0, ogg playback 41/0,
  opus parse 74/0, opus celt core 6/0, opus decode 76/0; six Wasm-pin
  scripts 51/0, 22/0, 19/0, 26/0, 17/0, 20/0 with default Wasm pins
  unchanged. Existing golden hashes unchanged.


## Slice 15a — Lua 5.4 subset front end, core

- **Front end**: lexical tokens with line/col, recursive-descent parser, type
  inference fixpoint and direct lowering to verified LILA-SSA in
  `compiler/src/front/lua_lex.rs`, `lua.rs`, `lua_lower.rs`. `.lua` loads via
  `Source.prebuilt_ssa`; `compile_source` and `lilac ssa` verify and skip the
  AST lower/optimizer/DFE path. Supported: locals/assignment, arithmetic and
  comparisons, `if`/`elseif`/`else`, `while`, `repeat`, numeric and generic
  `for` over tables, functions/closures, tables as arrays+hashes, `and`/`or`/
  `not`, `print`, needed `string`/`math`. Named unsupported errors with
  line:column include `GOTO`, `COROUTINE`, `METATABLE`, `PCALL`, `ERROR`,
  `REQUIRE`, `IO`, `OS`, `NIL`, `VARARG`, `BITWISE`, `BREAK`,
  `DYNAMIC_STRING`, `METHOD`, `MULTI_RETURN`.
- **Numbers**: one type, strict IEEE-754 **f32**; `//`/`%` floor semantics on
  f32; no separate 64-bit integer. Documented as a stated limit in
  `docs/FRONTENDS.md`.
- **Tables/runtime**: generational u32 handles over 4096 B SimArena payloads
  (340 entries, 12 B each; string keys compiler-interned ids).
  `LUA_OP` (`0xFE0E`, `u8,u8,u8`, tier bridge) added through
  `spec/render_spec.toml` + generated files; `lua_rt.zig` implements the
  bridge and `vm.zig` dispatches behind `LUA` (default **false**).
- **Gate `scripts/test_lua_frontend.sh`**: **PASS=47 FAIL=0** — 10 `.lua`
  fixtures pinned, every emitted module verified, exact unsupported codes,
  `E_SSA_VERSION` rejection, same 60-tick hash
  **`0x60E229ADD1DADA5D`** for `.lua` == `.lila` on Zig/C AOT/LLVM AOT,
  three asserted sabotage legs failing pinned outputs, Wasm off pin
  unchanged/dead-strip proven.
- **Wasm**: LUA off **1,081,598 B** sha256 `32a23fd8...` (default pin
  unchanged); on **1,087,195 B** sha256 `904bffef...` (+5,597 B).
- **Not verified / next**: no real Wasm Lua execution, no C#/LSP yet, no Lua
  fuzz corpus; 15b needs dynamic strings/nil/errors/coroutines/metatables and
  the LSP server + VS Code folder.

- **Final Slice 15a gate sweep (one at a time)**: compiler `cargo test
  --release` 449 lib + 195 bin pass (2 ignored); `test_state_gate.sh` 90/90
  hashes + 9/9 snapshots; `test_fp_rules.sh` PASS; `render_gate.sh --strict`
  ALL GREEN; `test_lua_frontend.sh` PASS=47 FAIL=0; full `test_audio.sh`
  rc=0 (D1, audio14 30/0, audio_fx 48/0, Vorbis 25/0, Ogg playback 41/0,
  opus parse 74/0, celt core 6/0, opus decode 76/0); six Wasm-pin scripts
  `test_input_actions` 51/0, `test_scene_format` 22/0, `test_editor_gizmo`
  19/0, `test_editor_shell` 26/0, `test_time_travel` 17/0, `test_dev_reload`
  20/0 with the default Wasm pin unchanged. Existing golden hashes unchanged;
  state hash stays `0x0EE8340D99DBA6FF` at tick 5.

- **Slice E1 (2026-12-25) — f64 promotion for WebGL transform/accumulator chains**:
  browser-JS lowering (`scripts/js_front.mjs`) now mechanically promotes only
  float arithmetic/sqrt/trig chains that feed the WebGL float sinks
  (`uniformMatrix*`, `uniform1/2/3/4f*`, `bufferData` float payloads) to f64
  (`arr f64 __qg` bindings, hidden `arr f64` `__qf<idx>` object fields with u16
  sidecar, `qt_*` f64 temporaries) and rounds to f32 at the sinks; runtime and
  LILA-SSA remain f32 by default. `F64_SIN`/`F64_COS` (`0xFE0F`/`0xFE10`) are
  in `spec/render_spec.toml` and implemented once in `ffast.f64_sin/cos`
  (runtime bridge exports + C/LLVM AOT arms), all four tiers share them;
  measured need: without f64 trig frame150 `uModel` reaches 32.75 ULP (>8),
  with it every field is <=8 ULP. Clock bridge: `dom_js.frameBegin` accumulates
  the JS double millisecond clock and splits it into 3 f32 cells passed to the
  rAF callback; `js_front` structurally reconstructs the f64 sum, removing the
  frame150 `.9` s lane-change off-by-one. LILA-SSA maps LILA f64 (tag8, f64
  constants/casts/arith/fsin/fcos) so `lilac ssa --verify` passes.
- **E1 strict gate**: `transpiled_calls` enforces <=8 ULP on EVERY float field
  including `uModel` (per-field max/over-1 reported). Measured: frame0 max 1.000
  `uColor` (`uModel` 0.286 / over1 0), over1 total 0; frame60 max 2.000
  `uModel` (`uModel` 2.000 / over1 1, `uColor` 1/0, `uProj` 1/0, `uView` 0.750/0),
  over1 total 1; frame150 max 8.000 `uModel` (`uModel` 8.000 / over1 1,
  `uColor` 1/0, `uProj` 1/0, `uView` 5.000 / over1 2), over1 total 3; all other
  float fields 0.000/0. `transpiled_pixels_real` `?gl=real` (`lilaGlReal:true`)
  floors 100/100/100%: measured 100.0000% (196608 px, diff 0, max delta 0) at
  frames 0/60/150. Sabotages: drop last `drawElements` fails STRUCT-MATCH;
  +1e-3 first matrix element fails float budget; forced f32 chain
  (`JS_FRONT_SABOTAGE_F32_CHAIN=wheelSpin`, temp cart through real pipeline)
  fails budget with frame60 `uModel` 99.8125 ULP; pixel draw-drop falls to
  94.2413% at frame0 and fails all floors.
- **E1 cart pins** (only transpiled cart's own pins moved): `.libyte`
  489,520 B `84179751...` -> 543,529 B `f1604f73...`; `.lila` 1,237,535 B
  `970bc90f...` -> 1,369,783 B `6958c975...`; `web/lila_domjs.wasm` 1,083,917 B
  `9ae3d23d...` -> 1,087,062 B `f9e4739f...`; state frame0
  `BF6D1926E685904B` -> `CB5E158A1F381F8F`, frame10
  `9BAAEE87D5BAD65B` -> `82C5BD405D755F97`, ArrowRight frame10
  `DECCF8FE70EC5D87` -> `CE76FCBCB39B656D`. Original
  `demo/turbo_rush/turbo_rush_source.html` (`b331a246...`) and `web/lila.wasm`
  (`2d684f2f...`) byte-identical; no golden hash moved. Docs:
  `docs/BROWSER_GATE.md`, `docs/SLICE6_JS_ABI.md`, `docs/TURBO_COMPARE.md`.

- **E1 final (2026-12-25)**: fps trajectory parity with the unmodified original
  HTML is 0 divergences over frames 0..2599 and all 24 browser-oracle rows
  agree. Fixes: `dom_js.zig` `.arr_splice` shift loop; `js_front.mjs` `qCondExpr`
  f64 condition evaluation (tick-191 collision RNG) and nested-member
  `qFieldBypass` un-bypass for promoted fields (stale ramp `z`, tick 1127).
  Final cart `.libyte` `0c6058ae...` (543,941 B), `.lila` `fd4d2404...`
  (1,370,875 B), wasm `fc9fc5e7...` (1,087,366 B); browser state pins
  frame0 `5EC091A48C71B084`, frame10 `BABCFE71699110CD`, ArrowRight
  `216C0381F06DBEEE`. Oracle row predicates corrected to original rendered
  colors (ramp `(237,148,26)` 520/684 px, coin `(251,206,62)` 471/900 px).
  Full gate PASS 48 FAIL 0; sweep: cargo 195/0, state 90/9, fp PASS,
  render strict ALL GREEN, browser_pages PASS 182 FAIL 0 SKIP 0, sabotage
  16/16 landed+killed, `transpiled_calls` 23/0 (uModel 1/2/8 ULP),
  `transpiled_pixels_real` 10/0 (100% pixels 0/60/150).
- **Slice E4 (2026-12-27) — deterministic differential fuzzer**:
  `scripts/turbo_diff_fuzz.mjs` + `scripts/test_turbo_diff_fuzz.sh` (PASS 6
  FAIL 0). 5 fixed runs (seeds 148, 7, 999999, 1234, 424242; input scripts
  steer/boost/pause/resume/quiz/Enter) totalTicks=1340, samples=35, checks=770
  (canonical state hash + 11 DOM fields + heartsAlive + 6 oracle canvas
  predicates rows 8-13 + car bbox + 16x12 block fingerprint + page errors),
  mismatches=0, measured wall 87.172 s in the final gate run (86-208 s range on
  the shared VM). Sabotage landed+killed: original-only Escape tick 0,
  cart-only Escape tick 0, served cart byte 0 0x4c->0xb3 (cart_boot tick 0).
  Smoke leg `[8a2]` in `test_turbo_rush_full.sh` (3 runs, 280 ticks, 17 samples,
  374 checks) PASS; full gate PASS 49 FAIL 0; browser_pages PASS 182 FAIL 0
  SKIP 0 (16/16 sabotage); cargo 459/195, state 90/9, fp PASS, render ALL GREEN.
  Limitations: cart clock is fixed 60 Hz f64 timestamp
  (origin/dt variation not faithful); pointer/touch/clicks and qGrid/DOM-overlay
  pixels not compared; canvas rows 8-13 + block fingerprint; original HTML sha
  b331a246... unchanged.
- **Slice E5 (2026-12-27) — clock control + pointer/touch/DOM-click channels**:
  glreal-only clock/event API in `runtime/src/dom_js.zig` (`clockSetOrigin` f64
  origin set before `lila_init`, rejects non-f32-exact origin; `clockSetNext`
  exact f64 per-tick timestamp split into hi/mid/lo; `hostPointer` for canvas
  pointerdown/move, boostBtn pointerdown, window pointerup/cancel; `hostClick`
  for element-id click) exported in `wasm_domjs.zig` only under `DOMJS_GLREAL`
  (default committed `web/lila_domjs.wasm` sha `fc9fc5e7...` byte-identical;
  generated glreal wasm sha `77972cc9...`). `web/js_cart.html` adds
  `window.__JS_CLOCK_ORIGIN__`, `__JS_COMPARE__.step(mask, nowMs)`,
  `.pointer(ev)`, `.click(id)`, `.clock()`. Root cause fixed: cart's initial
  `performance.now()` was an f32 cell fixed at 0, so nonzero origin shifted
  first dt, and f32-truncated per-tick ts flipped branches (E4 168 vs 169,
  quiz at 678); now both sides get identical harness-computed f64 timestamps
  and origin is set before script init. Runs: E4 five unchanged + r6_clock
  (seed 20261227, 700 ticks, origin 12345 ms, dt pattern 1000/60,16,17 ms),
  r7_pointer (31337, 112, mouse-pointer canvas drag), r8_touch (8181, 112,
  touch pointerType drag), r9_click (5150, 112, DOM clicks startBtn/pauseBtn/
  resumeBtn). Final gate: runs=9, ticks=2376, samples=70, checks=1540,
  mismatches=0, wall 559.515 s under shared-VM load (new runs 145.858 s; E4
  five runs alone 413.589 s there; lighter probes 65-87 s E4, 93.5 s r6 at 760
  ticks, 75.7 s r7-9). `test_turbo_diff_fuzz.sh` PASS 9 FAIL 0: existing 3
  legs unchanged; new cart_clock_origin (12345->12349, tick 0
  pixel.canvasBlocks maxDelta 4.650), cart_pointer (sticky left pointerdown
  tick 1, tick 14 pixel.playerBodyBbox x 226..322 vs 196..290), cart_click
  (extra pauseBtn tick 0, state_hash speedVal 34 vs 0, hearts 3 vs 0) all
  landed+killed rc=3 with JSON/screenshots. Still not compared: touchstart/
  touchmove/mousedown/mousemove/mouseup names (original has no listeners),
  boostBtn pointer in a checked-in run, DOM-overlay pixels 5,6,14-16,24, qGrid
  text, Enter restart from OVER; origin must be f32-exact (rejected loudly).
  Other gates after E5: cargo test --release 195 passed/0 failed/2 ignored;
  state gate 90/90 hashes + 9/9 snapshots; fp rules PASS; render strict ALL
  GREEN; turbo_rush_full PASS 49 FAIL 0 (smoke 3 runs/280 ticks/17 samples/
  374 checks/0 mismatches, 47.424 s); browser_pages PASS 182 FAIL 0 SKIP 0
    (16/16 sabotage legs); diff fuzz gate PASS 9 FAIL 0.
- **Slice E6 (2026-12-27) — fuzzer timing probe and hotspot fixes**: `--timing`
  probe (logs in `build/turbo_diff_fuzz_timing/`, nproc=4) found before 223.093 s
  full run: cart in-page step compute 156.0 s (70%; wasm interpreter nonGl
  72-74 ms/tick vs GL bridge ~2-5 ms, original ~0.5-1 ms/tick), cart boot 32.3
  s (14.5%), pixel snapshots 10.6 s (4.7%), CDP wait ~20 s (9%), JS compare
  14 ms; r7-r9 not slower per tick than E4. Fixes: glreal wasm builds with
  `-O ReleaseFast` (default/trace stay ReleaseSmall, default wasm sha
  `fc9fc5e7...` unchanged; glreal generated sha `04c52de1...`, 6.45 MB);
  PIX_SRC uses precomputed pixel maps (pixel phase -67/-76%, old/new pixel
  sha256 identical on r1); cart page/context reused per origin and redundant
  fresh-boot reset skipped (boot sum 32.3->13.8 s, -57%). Tick batching tried
  and reverted (made nonGl/pixel worse). Main 9-run wall: before 223.093 s
  (loadavg start 0.27 1.01 1.33, end 5.31 3.56 2.30); after timing probe
  236.570 s (load start 2.46 1.62 1.43, end 7.77 4.58 2.66; load masked gain);
  final gate main 102.887 s (load start 0.31 2.00 2.44, end 0.40 2.29 2.61),
  runs=9 ticks=2376 samples=70 checks=1540 mismatches=0. Same-load r2 pair
  old 9054 ms -> new 7382/7677 ms (-15/-18%). Gate: diff fuzz PASS 9 FAIL 0
  (9 sabotage legs landed+killed); state 90/90 + 9/9; fp PASS; render ALL
  GREEN; cargo 195 passed/0 failed/2 ignored; turbo_rush_full PASS 49 FAIL 0
  (smoke 3 runs/280 ticks/17 samples/374 checks/0 mismatches, 12.286 s).

- **Slice E7 (2026-12-27) — native WebAssembly (AOT) cart execution in the fuzzer**:
  glreal wasm now links the `lilac aot` Turbo Rush cart (251 Tier-0 fns,
  342,985 lowered ops) into the engine module (`runtime/src/wasm_domjs_aot.zig`,
  `runtime/src/lila_aot_wasm_entry.c`); `web/js_cart.html` installs
  `lila_cart_aot_install` before `lila_init`; build via
  `scripts/build_web_js_wasm.sh --glreal` -> `scripts/wasm_aot_build.py`
  (inline leaf FP/convert helpers `runtime/src/lila_aot_wasm_inline.h`,
  2500-line straight-line function chunks, zig cc -Os + ReleaseFast link,
  content-hash cache). Pins unchanged: source `b331a246...b396`, default wasm
  `fc9fc5e7...`, cart `0c6058ae...`; generated AOT glreal wasm `3246282a...`
  (19,152,732 B). Measurement (nproc=4): before E6 baseline wall 130.171 s
  (loadavg start `0.38 0.29 0.17`, end `6.07 2.54 1.02`), frame/nonGl sums
  102,535.7/97,167.0 ms; all-9 after wall 212.248 s (load start
  `1.77 1.64 1.26`, end `8.81 5.40 2.85`), 163,751.0/152,691.4 ms (raw
  0.626x/0.636x; load-dominated). Same-load pair r1/r2/r5 (340 ticks): pair 1
  nonGl 18,043.0 -> 14,529.0 ms (1.242x), frame 19,189.6 -> 15,620.3 ms
  (1.229x), wall 27.88 -> 23.78 s, load `4.91..5.80` -> `5.80..6.75`; pair 2
  nonGl 16,294.2 -> 13,919.7 ms (1.171x), frame 17,280.3 -> 15,000.1 ms
  (1.152x), wall 25.42 -> 23.98 s, load `6.75..6.76` -> `6.76..7.27`; honest
  speedup 17-24% cart compute under equal load, raw all-9 swing is load.
  Checks unchanged (9 runs, 2376 ticks, 70 samples, 1540 checks, 0 mismatches
  on final AOT wasm); diff gate PASS 9 FAIL 0 (6 legs); browser gate PASS 182
  FAIL 0 SKIP 0 (16/16 sabotage; pixel parity 100.0000% frames 0/60/150, max
  1/2/8 ULP <=8); state 90/90 + 9/9; fp PASS; render ALL GREEN; cargo 195
  passed/0 failed/2 ignored (+459 other bin); `test_turbo_rush_full.sh` PASS 49
  FAIL 0 (smoke 3 runs/280 ticks/17 samples/374 checks/0 mismatches; built-cart
  smoke uses interpreter fallback via the embedded cart identity guard).

- **Slice E8 (2026-12-27) — binary size recovery + custom-section stripping**:
  E7 AOT glreal wasm `3246282a...` (19,152,732 B) measured by a custom Python
  LEB128 section parser + `sha256sum`: code 13,792,960 B (12,684,144 B
  `lila_fn_*` AOT cart code in 318 funcs / 251 table entries / 342,985 lowered
  ops; 1,106,552 B engine/other), data 398,626, export 10,070, function 1,236,
  type 851, element 406, table 7, memory 4, global 9, import 22, and 11 custom
  sections totalling 4,948,464 B payloads (`.debug_info` 1,718,642, `.debug_loc`
  1,544,209, `.debug_line` 1,123,494, `.debug_ranges` 265,430, `.debug_str`
  153,220, `.debug_pubnames` 88,536, `name` 31,184, `.debug_pubtypes` 20,587,
  `.debug_abbrev` 2,952, `target_features` 157, `producers` 53). Final E8 wasm
  `9a966dde...` = **14,204,228 B** (-4,948,504 B, -25.8%): all custom sections
  stripped post-link in `scripts/wasm_aot_build.py`; code/data payloads
  byte-identical to E7 (`code_equal`/`data_equal` true). All 251 AOT table
  entries are referenced, so linker GC cannot drop them; 200-tick profile:
  121 called (9,989,568 B), 130 not called in sample (2,694,576 B), kept live.
  `zig cc -Oz` maps to `-Os`; giant C objects identical at Os/Oz/O2/O3.
  `-g0 -fstrip` + ReleaseSmall = 13,777,948 B but 1.042x/1.081x slower in
  same-page A/B tick test (combined 1.062x, >5% on one round) -> rejected;
  `-g0 -fstrip` + ReleaseFast = 14,205,279 B, 1,051 B engine code changed,
  1.034x/1.026x slower -> rejected. Final keeps E7 flags (`zig cc -Os
  -fno-builtin`, `build-exe --gc-sections -O ReleaseFast`) + post-link strip.
  Timing (nproc=4, `build/e8/before.log` -> `after.log`): before load
  `0.04 0.85 2.53` -> `7.43 4.09 3.50`, wall 167.449 s, frame/nonGl sums
  128,914.9/120,372.9 ms, mean 54.26/50.66 ms/tick; after load `1.49 2.76
  3.42` -> `6.42 4.19 3.87`, wall 95.605 s, sums 70,073.3/65,809.8 ms, mean
  29.49/27.70 ms/tick (raw 0.544x/0.547x; shared-load swing, code identical).
  Per-run frame/nonGl ms/tick before -> after: r1 59.48/55.05 -> 30.90/29.09;
  r2 56.54/52.19 -> 25.79/23.99; r3 47.05/44.25 -> 26.04/24.41; r4 55.34/
  51.94 -> 29.66/27.95; r5 52.34/48.97 -> 26.64/25.05; r6 56.34/52.45 ->
  30.12/28.27; r7 46.52/43.28 -> 33.53/31.15; r8 45.50/42.31 -> 31.81/29.87;
  r9 53.46/49.60 -> 29.15/27.30. Same-page A/B pair: round 1 old 3319.2 / new
  3100.5 ms (0.9341x time = 1.0705x faster), median 0.9849x; round 2 old
  3486.6 / new 3399.6 (0.9750x = 1.0256x faster), median 0.9365x; not slower.
  Floor: stripped engine-only glreal ~1.5 MB (code 1,107,433 + data ~397,618)
  + 12,684,144 B AOT code means 1.1-1.5 MB is impossible with native AOT;
  all-AOT stripped floor is 14,204,228 B (hot-29-only would be ~5.8 MB but
  moves cold code to interpreter; not done). Gates on final build: cargo 195
  passed/0 failed/2 ignored (+459 other); state 90/90 + 9/9; fp PASS; render
  ALL GREEN; diff **PASS 9 FAIL 0** (9 runs/2376 ticks/70 samples/1540 checks/
  0 mismatches; 6 sabotage legs landed+killed); browser **PASS 182 FAIL 0 SKIP
  0** (16/16 sabotage landed+killed; pixel 100.0000% frames 0/60/150, max
  float ULP 1/2/8 <=8; E7 browser open item closed); rush full **PASS 49 FAIL
  0** (smoke 3 runs/280 ticks/17 samples/374 checks/0 mismatches; oracle
  trajectory 2600/2600 0 divergences). Pins unchanged: source HTML
  `b331a246...b396`, default wasm `fc9fc5e7...`, cart `0c6058ae...`; no golden
  re-record; no gate assertions changed. Open: target 1.1-1.5 MB not met; floor
  stated above.

- **Slice E9 (2026-12-27) — partial E9 static VDG validator**: added
  `compiler/src/opt/vdg.rs` (`SourceLifter` plug-ins for js_html5/lua54/csharp/
  clang/lila_dsl over verified LILA-SSA, Tier1 EGGCORE+VDP observable integer
  roots, Tier2 strict IEEE-754 f32/f64 + Q32.32 op-tree isomorphism, Tier3
  Store/RNG/UI-text causal order), `lilac vdg --left/--right/--json/--strict`,
  fixtures under `tests/e9/`, and `scripts/test_vdg_gate.sh`. Results: Star
  Catcher Lua 5.4 <-> LILA pair Tier2 22/22 (100.00%), Tier3 22/22 (100.00%),
  0 mismatches/0 unproved; Turbo Rush JS/HTML5 251 fns/244,271 insts coverage
  (Tier1 11,128 instruction roots + 707 observables, Tier2 2,811 roots f32
  1,131/f64 1,680/q32 0, Tier3 20,299 stores, 0 detected RNG/UI), source-vs-opt
  pair Tier1 707/707, Tier2 2,811/2,811, Tier3 20,299/20,299, 0 mismatches/0
  unproved; Tier1 algebra pair 1/1 proved. Real game runs on stock unmodified
  Lua 5.4.7 (built in `$HOME/.local/lua/lua`) and through LILA; `.lua` vs
  `.lila` 120-tick state hash `0xD305F342AC63C873` both; cross-runtime f32 vs
  f64 boundary divergence at ticks 60/90/120 documented. Sabotage legs all
  landed then killed: float reassociation (Tier2 divergent=3), UI text order
  (Tier3 ui_order_mismatch=1), RNG/store order (Tier3 rng_order_mismatch=1),
  plus Tier1 corruption REFUTED; gate PASS=22 FAIL=0. Not built: Universal
  GameHost DifferentialDriver + deterministic clock/RNG shim, auto-input
  coverage fuzzer, unified 4-channel oracle, PCM audio comparison, automatic
  input delta-minimizer/tick-to-VDG mapping, direct AST/bytecode lifters, Q32
  fixture exercise. Pins/goldens/existing assertions untouched. Design:
  `docs/E9_VDG.md`.

- **Slice E9b (2026-12-27) — partial E9 runtime oracle**: added
  `compiler/src/opt/diff_host.rs` (`DifferentialHost` trait with
  reset/step(Observed{state_hash,frame_rgb,ui_text,pcm}), `Lua54Host` stock Lua
  5.4.7 driver, `LilaRunnerHost` native driver, unified per-channel report),
  `lilac e9-oracle` CLI, `tests/e9/star_catcher_hud.lua`, `tests/e9/e9_hud_harness.lua`,
  sabotage fixtures `star_catcher_hud_float.lua`, `star_catcher_hud_ui_swap.lua`,
  `audio_swap.lila`, `--e9-oracle` report mode in `scripts/turbo_diff_fuzz.mjs`,
  and `scripts/test_e9_oracle.sh` PASS=19 FAIL=0. Observed: Star Catcher Lua vs
  LILA state 30/30 + UI 30/30 PASS (visual/audio unavailable); Turbo state
  37 checks, visual 296 checks, UI 444 checks PASS in 5 runs/516 ticks/814
  checks, 0 mismatches, audio unavailable; audio fixture interpreter vs wasm
  WAV byte-identical 176444 bytes/88200 samples sha256 `19894067...e3d0`,
  diff_samples=0 max_abs=0. Three sabotage legs landed then killed: float
  reassociation -> state FAIL tick 0; HUD line order -> UI FAIL tick 0 with
  state PASS; audio voice order -> audio FAIL. Not built: auto-input discovery,
  coverage-guided fuzzer, delta-minimizer, tick-to-VDG-node mapping; Rust trait
  drivers cover Lua only (Turbo reuses existing CDP host). Pins/goldens/existing
  assertions untouched. Design: `docs/E9_ORACLE.md`.
  E9b also ran the two gates E9 skipped: `test_turbo_rush_full.sh` PASS 49
  FAIL 0; `test_browser_pages.sh` PASS 182/0/0, sabotage 16/16, pixels
  100.0000% at f0/f60/f150, max ULP 8.000. Existing gates all green:
  cargo 461/0 + 195/0/2 ignored, state 90/90 + 9/9, fp PASS, render ALL GREEN,
  turbo_diff_fuzz PASS 9 FAIL 0, vdg PASS 22/0, e9_oracle PASS 19/0.


- **Slice E9c (2026-12-28) — discovery + coverage fuzzer + minimizer/VDG**:
  added runtime input-read trace in `runtime/src/dom_js.zig` and glreal-only
  trace/cover wasm exports in `runtime/src/wasm_domjs.zig`; trace/cover API in
  `web/js_cart.html`; E9c modes `--e9-discover`, `--e9-fuzz`, `--e9-minimize`,
  `--e9-repro`, sabotage `e9_key_mutate` and stub switch in
  `scripts/turbo_diff_fuzz.mjs`; new gate `scripts/test_e9_minimize.sh`
  PASS=10 FAIL=0. Discovery: 34 channels (10 keys: 9 held + Enter edge; pointer
  canvas steer + boostBtn; touch canvas; 20 clicks with real rects; restart
  Enter). Fuzzer (seeds 11,22, 2 candidates, 12 ticks): 6 runs, 72 ticks, 24
  samples, 660 checks, 0 mismatches, kept 5, dropped 1, 62 unique cover slots,
  max cover.filled 61 / events 35291, deterministic run A/B; real
  `runtime/src/cover.zig` map signal. Minimizer: bounded 48 evals / 400
  tick-steps; landed `e9_key_mutate` corruption shrunk seed 148 input sequence
  from 24 ticks to 9 ticks (`enter` 0..1, `left` 8..9), evals 11, tickSteps 123;
  diverging tick 8, visual `pixel.canvasBlocks` maxDelta 2.580; reproducer
  command with seed reruns exit 3; VDG mapped 4 tier-2 nodes
  (`jsf_184_q@b262.r4961`, `jsf_184_q@b265.r4976`, `jsf_184_q@b265.r4979`,
  `jsf_184_q@b265.r4980`), no unproved nodes; stub leg (`stub=true`, evals 0)
  rejected. Pins untouched. Design: `docs/E9_ORACLE.md` E9c section.


## E9c gate sweep (run one gate at a time, logs in `build/e9c/sweep/`)

- `cargo test --release` (from `compiler/`): 461 passed / 0 failed (lib); 195 passed / 0 failed / 2 ignored (bin); `CARGO_RC=0`.
- `scripts/test_state_gate.sh`: 90 hashes match golden, 9/9 snapshots; PASS.
- `scripts/test_fp_rules.sh`: PASS (float rules IEEE default, FTZ/DAZ cleared, canonF32, fast math off).
- `scripts/render_gate.sh --strict`: OPT_RENDER GATE ALL GREEN (mosaic 26/26).
- `scripts/test_turbo_diff_fuzz.sh`: PASS 9 FAIL 0.
- `scripts/test_vdg_gate.sh`: PASS 22 FAIL 0.
- `scripts/test_e9_oracle.sh`: PASS 19 FAIL 0.
- `scripts/test_e9_minimize.sh` (new E9c gate): PASS 10 FAIL 0.
- `scripts/test_turbo_rush_full.sh`: PASS 49 FAIL 0 (browser oracle rows 24/24, trajectory 2600/2600 frames 0 divergences, sabotage kills, timing and memory).
- `scripts/test_browser_pages.sh`: checks PASS 182 FAIL 0 SKIP 0; sabotage 16/16 landed+killed; RESULT PASS; transpiled pixel identity 100.0000% at frames 0/60/150 (196608 px each, diff 0); call float budget max ULP 8.000 at frame 150 (frames 0/60: 1.000 / 2.000).

Pins unchanged: original HTML `b331a246c15f4bc316c4de04b0b63d3eb7fca8d5605aa6e6761b804be659b396`; default wasm `fc9fc5e735c10fbf0e5932b393c493ab66c70778d7957728241c13dfa203a1b3`; cart `0c6058ae56a9099ede7dc61f2b6dba80421d359ad0daeb3010223d6abbf9e5c1`. No gate assertions loosened, no golden re-recorded.

Heavy gate note: the first `test_turbo_rush_full.sh` run was interrupted by a Cloud runner restart at section 8a; its temporary `engine_config.zig` profile was restored from the gate's own backup and the gate was rerun from the start (logs: `rush_full_interrupted.log`, `rush_full.log`).

## F3 double-double (2026-12-28)

- Added `runtime/src/ddmath.zig` (double-double 106-bit pair from locked f64 +
  `ffast.fmaRaw64`, canonical form, EFTs, add/sub/mul/div/sqrt/neg/abs/cmp,
  conversions, 31-digit string parse/format) and `[[dd_math]]` rows 49..63 on
  the existing `0xFE11 MATH_EXT` space (49 accepted `[[math_ext]]` rows and
  `MATH_EXT_MAX_SUB=48` unchanged). VM/C/LLVM/bridge arms + C prototypes added;
  dd slot order documented once in `vm.zig` with comptime offset checks.
  `DD_KERNELS` defaults false in `engine_config.zig` (non-dd carts link no dd).
- Source surface: `dd` literals, `+ - * /`, `sqrt`, comparisons, mixed
  dd/f64/f32/i64/fixed promotion, `dd(x)` cast, `print(dd)`; demos
  `demo/dd_probe.lila` and `demo/dd_backend.lila`.
- Proof gate `scripts/test_ddmath.sh` PASS: accuracy 20,000 inputs/op x 5 ops
  0 mismatches vs mpmath (worst 0.250000 dd ulps); cancellation dd exact 1.0
  vs f64 0.0; string 307 cases all 31 digits and fixed-point round-trip;
  backend identity VM == C AOT == LLVM AOT == Wasm kernel surface 0 mismatches
  (100,000 lines, 180,000 Wasm calls); 3/3 sabotage legs landed+failing rc=1.
- Wasm `wasm.zig` ReleaseSmall simd128 size: DD_KERNELS off (default)
  1,179,795 B, on 1,190,496 B, delta +10,701 B. Interleaved cost (400k iters,
  5 pairs, noisy VM): add 278.73 vs 123.61 ns/op (2.25x), mul 368.42 vs 126.28
  (2.92x), div 921.57 vs 163.36 (5.64x), sqrt 798.44 vs 108.39 (7.37x).
- Existing gates green: cargo test --release 461+195, state 90/90 + 9/9,
  fp_rules, render --strict ALL GREEN, fp_native, fmathex (5/5 sabotage,
  34/34 <=0.5 ULP), fmathex_speed 2.36x, goldens 124 zero drift. Gate text
  assertions and goldens/snapshots untouched. NOT VERIFIED: ARM64 execution;
  full engine Wasm execution of a .libyte cart in node; fmaDD single-rounded
  oracle; arbitrary-decimal fromString correct rounding vs mpmath; F4 not done.

## F4 64-bit cells / ABI v3 (2026-12-28)

- VM stack, locals and `ret_val` are u64 (`LilaState` 12568 B, ABI v3 with
  comptime offset asserts in `vm.zig` + `lila_aot_bridge.zig`, header mirror).
  `PUSH64` 0xFE12 added through spec; C/LLVM/Wasm AOT updated; f64/i64 one
  wide cell, dd two wide cells (hi then lo); memory images keep 32-bit word
  packing. `__ret64`, `#hi_*`, `hi_arena` and old two-cell split helpers
  deleted (0 code refs).
- New `scripts/test_abi_v3.sh` PASS 15 checks, 3/3 corruption legs landed+killed
  (i64/f64/dd cross VM == C AOT == LLVM AOT); probe at tests/abi_v3/probe.lila.
- Wasm sizes: DD off 1,173,527 B / on 1,179,572 B (+6,045 B; F3 +10,701 B);
  vs F3 baseline -6,268 B off / -10,924 B on; FP_NATIVE on/off 1,173,527 /
  1,190,259; F2 on/off 1,173,527 / 1,128,646. Fresh Wasm sha
  d7cf1a8b...c99f9ae5e matches web/ + runtime/; node wasm ABI 241/0.
- Speed old->new (interleaved pairs): i64 mix 189.65->162.21 ns/op (-14.5%),
  dd add 245.01->224.44 (-8.4%), mul 318.08->302.03 (-5.0%), div
  748.52->673.32 (-10.0%), sqrt 582.55->564.43 (-3.1%).
- Gates green: cargo 461+195; state 90/90 + 9/9; fp_rules; render --strict ALL
  GREEN; fp_native (4M comparisons 0 mismatch, 3/3 sabotage); fmathex (34/34
  <=0.5 ULP, 5/5 sabotage); fmathex_speed 3.00x; ddmath (accuracy/string/
  backend/3 sabotage); ABI v3; goldens 124 zero drift; no gate text assertion
  or golden/snapshot changed. NOT VERIFIED: ARM64 execution; full engine Wasm
  cart run in node/browser; dd source-level params/returns still unsupported.
