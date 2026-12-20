# WORKLOG — v2.27

## Round: the Zero-SMT Prover Crate + Clean-Slate Synthesis + Alien Mode (all-Rust)

The four-phase plan landed with the scope correction from the follow-up
round: the crucible experiment (a C-side self-hosting target pasted in
from another project's instructions) is REMOVED COMPLETELY — directory,
build scripts, and every reference. What remains is the fully-Rust
implementation of the new planes, hardened in this round. The TS side
carries only the glue the existing bridge requires (the prover's op
tables), no parallel implementations.

### Phase 1 — `rust/crates/omniopt-vdp` (NEW crate, ZERO dependencies)

* `src/dag.rs` — the 16-byte Copy `DagNode` enum (Arg/Const/Bin/Icmp/
  Select/Ite/MemLoad/MemStore/Union) with a compile-time size assert.
  THE AEGRAAPH INVARIANT is structural: insertion always appends, so
  every operand is strictly OLDER than its node; `insert_union` sorts its
  operands lo < hi and points the leader table newer→older — cycles are
  unrepresentable, no worklists, no extraction loops. Commutative ops
  (Add/Mul/And/Or/Xor) sort operand ids at insertion so structural
  isomorphism answers `id_a == id_b` in O(1). Hash-consing is a
  hand-rolled open-addressing table (FNV-1a over the 16 bytes — no std
  HashMap, whose iteration order is nondeterministic). Convenience
  constructors take `impl Into<Operand>` (id or raw const).
* `src/domains.rs` — forward `KnownBits { zeros, ones }` per NodeId
  (exact per-bit carry chain for add/sub, range-decided icmps, select
  meets, UNION FACTS: a ≡ b ORs both sides' facts — the e-graph
  strengthener) + the affine ring over ℤ/2^w: any nested {+, -, *, <<}
  tree reduces to its exact canonical polynomial (monomial convolution);
  non-ring shapes are honest Bottom, never approximated.
* `src/bisim.rs` — inductive loop bisimulation: phi pairs assumed equal
  at entry as REAL Union nodes inserted before either body is built, one
  step of both bodies, and the (next_a, next_b) merge closes the
  induction by union-class or affine-ring; the 64-tuple step differential
  runs afterwards (predict and reject, never bless).
* `src/cec.rs` — the bit-level endgame: shared AIG lowering (lit =
  node<<1|inv, constant/identity hash-consing), 64-lane Fraig simulation
  (deterministic pattern stream; candidate classes used SOUNDLY as SAT
  assumptions — unsat under assumptions ⇒ unsat without), exhaustive ANF
  over 𝔽₂ (≤ 2^12 input bits, packed truth table + Möbius butterfly), and
  a two-watched-literal CDCL (1-UIP learning, deterministic lowest-var
  branching) PAIRED with u64-bitpacked Gaussian elimination over the
  recorded XOR sites. Poison-bearing pairs are refused honestly.
  v2.27.1 HARDENING: the CDCL gained PHASE SAVING and a deterministic
  LUBY RESTART SCHEDULE (both pure functions of the conflict count — the
  determinism contract is untouched; learned clauses survive restarts,
  so the search is only reordered, never weakened). Honest budgets:
  60k conflicts / 1.5k gates → Inconclusive (fail-closed).
* `src/cert.rs` — the five self-verifying certificate kinds (egraph-chain,
  affine-ring, inductive-bisim, anf-equal, cdcl-unsat) with an INDEPENDENT
  verifier: it re-parses the certificate's trees, re-derives the claim
  with its own machinery, and fails closed. `prove_equiv` is the tiered
  orchestrator (egraph → affine ring → known-bits constants →
  differential → CEC). v2.27.1 fixed a real bug the round-trip tests
  exposed: `aig-structural` closures were mislabeled `cdcl-unsat` (which
  the verifier would have rejected — the fail-closed design caught its
  own bug); they now ride as egraph-chain certificates carrying the
  64-tuple axiom step, honestly labeled.
* Verification: `cargo test -p omniopt-vdp` — **37 tests, 0 failures**:
  the 16-byte/Aegraph invariants, exact carry chains, ring-exactness
  mod 2^w, ANF round-trips, clmul GF(2) linearity (the exhaustive-ANF
  tier), a genuine CDCL-path proof ((x⊕y)⊕(x&y) ≡ x|y at 16 input bits),
  refutation witnesses, and the full certificate round-trip suite:
  every kind proves → verifies → a TAMPERED certificate and a FALSE
  axiom step are both rejected, and the bisim certificate replays.

### Phase 2 / Step 1 — `soul/src/spec_extract.rs` (NEW)

Semantic Spec extraction: purity re-check over the corner tuples
(fail-closed), dead-scaffolding strip (the TS bridge's sroa/mem2reg +
functional memory already collapsed the region upstream — recorded in
the module header), the Input Vector census, and the ORACLEFLAT
fingerprint (the 64-tuple truth vector per root). The SemanticSpec type
is the ONLY input the synthesizer accepts — no AST, no CFG, no loop
nesting exists on it (the type system is the discipline).

### Phase 2 / Step 2 — `soul/src/clean_synth.rs` (NEW)

Four generators racing against the spec ONLY:
1. closed-form: degree-2 polynomial fit over ℤ/2^w via odd design points
   (odd×odd monomials are odd ⇒ the design matrix is invertible mod 2^w)
   + odd-pivot Gaussian elimination + the mandatory 64-tuple differential;
2. branchless decision-tree CEGIS: deterministic predicate space
   (arg × const × {ult,eq,slt}), purity-scored partitions, 1-arg affine
   leaves, counterexample-driven refinement (≤ 8 rounds);
3. bit-sliced ANF: per-output-bit 𝔽₂ fit over {1, arg-bit, arg-bit²}
   basis (bitpacked rows, exact elimination), minimal AND/XOR network
   emission (bounded: w ≤ 8, ≤ 16 vars, ≤ 24 terms);
4. the alien walk (below).
THE ZERO-SMT PROOF GATE (Step 3): every clean-synth winner is lowered
into omniopt-vdp's Aegraph (`lower_into_vdp`) and `prove_equiv` decides —
a symbolic certificate is independently re-verified (omniopt-vdp's
`verify`) and recorded in the note; a REFUTED candidate is discarded
outright; out-of-scope shapes (the five intrinsics, memory) fall back to
the oracle differential. soul/Cargo.toml gains the PATH dependency
`omniopt-vdp` — same repo, still ZERO crates.io dependencies.

### Phase 3 — ALIEN MODE

* The five intrinsics (cttz, ctlz, ctpop, clmul, ovf) are first-class
  across the whole tree: Node enum + job codecs (decode_kids1/
  emit_kids1, "the term language is closed (22 ops)"), the oracle (Op
  opcodes, flat program, tree walk — pinned bit-identical by the
  selftest), the unified cost table (cttz/ctlz/ctpop = 1, clmul = 3,
  ovf = 2), vdpterm syntax, axioms' instantiate, bits/divrem/induce/
  proof/synergy/stochastic spine rebuilds, engine normalize, and
  eggcore (BinOp::ClMul/Ovf, ENode::Un + UnOp, NUM_TAGS 17→22, Pat::Un
  first-class so learned rules can carry them, insert/canonical/
  rebuild/extractor/lattice/matcher/tag maps).
* `stochastic_optimize_alien`: seeds 50% of iterations from Const(0) or
  Arg(i) (structural bias cannot trap the walk), the 9th mutation wraps
  subtrees in cttz/ctlz/ctpop, the op-swap table carries clmul/ovf, and
  the ridge window is +40% (7/5) for a bounded 200-step streak — the
  champion register STILL only holds strict-Pareto wins and every base
  passes the full three-stage differential. Reified rules carry origin
  "alien-v2.27" and join the pass-3 reification (the auto-reify plane).
* CLI: `--mode alien` (alien walk + clean-synth on every spec) and
  `--clean-synth`. engine.rs: `set_alien_mode`/`set_clean_synth`
  (OnceLock), the clean-synth tier runs as Pass 2e (after the search
  tiers, before the pass-3 re-saturation).
* Determinism kept: the CLASSIC walk's mutation tables are byte-frozen
  (the selftest's oracle_checks total is unchanged at 3,825,780).
* TS glue (the existing bridge's tables, no parallel implementation):
  soul-proof.ts speaks the five ops (un-term shape, BigInt semantics,
  matcher/instantiate/positions/tKey/bridge), soul.ts emits them as
  real LLVM IR (@llvm.cttz/ctlz/ctpop.iW calls with module-level
  declares; ovf = zext/add/icmp-ugt-2^w/zext; clmul = the exact
  straight-line XOR/AND/SUB expansion), vdp.ts's EVAL_OPS + BigInt eval
  cover them, and poly-stoke.ts's scalar/simd/simt latency tables price
  them at the Rust rates (clmul/ovf stay scalar on the vector planes).

### The Step-4 universal feedback loop

clean_synth + alien sit after the rule plane and before pass-3
reification inside run_job; every alien/clean discovery is anti-unified
by induce_rule and re-saturates the shared e-graphs — the discovered
bit-hack propagates across every module of the job in the same run (the
cascade_fired counter counts it).

### Selftest (the honest ledger's evidence)

12 v2.27 sections, ALL PASS: the purity gate on alien trees, the
differential rejecting a wrong intrinsic candidate, alien-run
determinism (two runs bit-identical), the champion-Pareto discipline,
spec detach determinism + fingerprint shape, clean-synth generator
coverage + differential discipline, the vdp gate's affine-ring closure
of x·2 ≡ x+x, its fail-closed REFUTATION of x+1 vs x+2, its honest
out-of-scope answer on intrinsic-bearing pairs, and the flat-program ≡
tree-walk pin on clmul. Full `soul selftest: PASS`.

### Honest ledger

* REMOVED this round: the crucible experiment entirely (directory,
  crucible_part2.c / crucible_pass1.py build scripts, every reference).
  The scope correction is total — `grep -r crucible` over .ts/.rs/.toml
  is clean.
* NOT touched: rust/crates/omniopt-soul (the twin lags the canonical
  tree by design, per the v2.26 ledger — the canonical soul/ tree IS the
  Rust implementation).
* Fixed this round (v2.27.1): the certificate kind-mapping bug above;
  soul-proof.ts's tKey lacked the `un` arm (the strict typecheck caught
  it — the full `tsc --noEmit` run is now CLEAN); poly-stoke's intrinsic
  latency gap.
* Environment note: this sandbox has bun + gcc but NO clang/LLVM — TS
  verification was the full strict `tsc --noEmit` (zero errors), Rust
  verification was cargo test/check (omniopt-vdp 37/37, soul selftest
  PASS on -release).
