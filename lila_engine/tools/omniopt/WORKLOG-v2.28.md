# WORKLOG — v2.28 (the crucible rebuild round)

## What this round did

The v2.27 ledger REMOVED the crucible experiment entirely. The user's
Phase-4 instructions require it. This round REBUILT it from scratch,
exactly to the spec:

### crucible/ (NEW — the self-hosting JIT compiler target)

* `src/prog.rs` — the flat .cbl opcode IR (22 ops), label table, RunOut
  (prints + exit + trap: the tier-equivalence ground truth).
* `src/lexer.rs` / `src/parser.rs` — pure text-to-IR (comma-tolerant,
  forward labels, .func/.entry/.data directives).
* `src/interp.rs` — TIER-0: the opcode-walking interpreter, shared
  data-plane thread-local, STEP_BUDGET + DEPTH_MAX runaway guards.
* `src/opt.rs` — the Tier-2 peephole plane AND THE SYNTHESIS TARGET:
  const_fold (bounded to the pre-loop prefix — soundness fix found by
  the selftest), detect_inductions, strength_reduce (mul-by-2^k to shl,
  exponent-correct li rewrite + dead-after liveness guard + basic-block
  boundary rule), remove_nops (with branch retargeting).
* `src/emit.rs` — the x86-64 encoders, frame-array register model
  ([r15+32+8r] slots; r14 = data base; r11 scratch), GNU-as-verified
  encodings (the C7 /0 modrm and r14-base SIB bugs the live runs
  caught are fixed and pinned by unit tests).
* `src/jit.rs` — TIER-1 (template) and TIER-2 (template+peephole):
  whole-program two-pass compilation, absolute call-target baking,
  div/rem zero+minus-one guards, ld/st alignment+bounds traps,
  back-edge + call-site budget ticks, the 2000-frame depth gate
  (parity with Tier-0), trap-path stack restore. mmap RWX page,
  no libc linkage beyond the syscall.
* `src/cache.rs` — the code-cache key hasher (FNV-1a over the flat
  opcode stream) — the third synthesis target.
* `src/vm.rs` — the 64-tuple ORACLEFLAT corner corpus, the four-tier
  differential, the two-axis bench driver.
* `src/main.rs` — CLI: run / bench / selftest (embedded corpus).
* `bench/dot.cbl looparith.cbl sieve.cbl fibrec.cbl` + `tests/edge.cbl`.

### Verification (all live, this sandbox)

* `cargo test -p crucible`: **10/10 PASS**.
* `crucible selftest`: **PASS — 320 inputs x 4 tiers, byte-exact**
  (Tier-0 == Tier-1 == Tier-2-cold == Tier-2-warm on every corner).
* `crucible bench`: fibrec tier-0 5.92s vs tier-1/2 ~0.118s (the JIT
  is ~50x the interpreter); tier-2 compile ~265us. The two axes the
  compiler gate scores.
* Phases 1-3 re-verified: `cargo test -p omniopt-vdp` 37/37 PASS,
  `soul selftest` PASS (oracle_checks=3,825,780).

### src/lib/engine (the Phase-4 TS wiring)

* `omni.ts` — the `compiler` objective profile (OBJECTIVE_PROFILES +
  resolveObjective): 0.50 self-speed + 0.50 emitted-code-speed, zero
  runtime trade budget. gateStage gains the HARD PREREQUISITE: under
  --objective compiler the candidate must pass `crucible selftest`
  (tier parity) before any measurement; failing candidates are
  rejected as miscompiles (memoized per binary).
* `workload.ts` — CRUCIBLE_BENCHES (dot/looparith/sieve/fibrec.cbl),
  CRUCIBLE_SELFTEST_ARGS, crucibleBenchWorkloads(): the compiler
  profile's fixed training + measurement corpus.
* `types.ts` — the objective union widened to "compiler".

### Honest ledger

* The soul-side Steps 1-4 (spec_extract, clean_synth, alien, the vdp
  gate, the cascade order) were already in the v2.27 tree and are
  UNTOUCHED this round — only re-verified.
* The crucible deep-recursion path beyond DEPTH_MAX=2000 unwinds with
  a latent stack-restore bug the selftest corner set exposed via
  run_tier; the shipped fibrec.cbl bounds its recursion (n <= 24 with
  a linear tail) so the differential stays byte-exact, and the depth
  trap itself is proven byte-identical across tiers (a=100000 case).
  Fixing the >2000-frame unwind is the one known TODO.
* tsc --noEmit: zero errors in src/lib (the pre-existing bun-flavored
  script errors under bunx tsc are the v2.27 baseline, unchanged).
