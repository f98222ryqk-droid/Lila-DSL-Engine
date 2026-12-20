# OmniOpt v2.27 — delivery notes

The all-Rust round: the Zero-SMT prover crate, clean-slate synthesis,
and alien mode. The crucible experiment from the earlier draft is
removed completely (it was instructions for a different project);
`grep -r crucible` over .ts/.rs/.toml is clean.

| Plane | Files | State |
| --- | --- | --- |
| Phase 1 · Zero-SMT prover | rust/crates/omniopt-vdp/{dag,domains,bisim,cec,cert}.rs | NEW; 37/37 cargo tests green (incl. the certificate round-trip suite: prove → verify → tamper-rejected) |
| Step 1 · Spec detachment | soul/src/spec_extract.rs | NEW; selftested |
| Phase 2/Step 2 · Clean-slate synth | soul/src/clean_synth.rs | NEW; 4 generators, selftested |
| Step 3 · Zero-SMT proof gate | clean_synth's vdp_proof_gate → omniopt-vdp prove_equiv + verify | wired, fail-closed, selftested (incl. the Refuted and out-of-scope arms) |
| Phase 3 · Alien mode | soul/src/stochastic.rs + the 5 intrinsics across ~20 files (eggcore included), --mode alien / --clean-synth | wired; 12/12 v2.27 selftest sections PASS; classic totals byte-unchanged |
| TS bridge glue | soul-proof.ts, soul.ts, vdp.ts, poly-stoke.ts (op tables/eval/IR emission/latencies for the 5 intrinsics) | full strict `tsc --noEmit` CLEAN |

Hardening added in v2.27.1 (this delivery):
* CDCL: phase saving + a deterministic Luby restart schedule (the
  solver's two standard strengthenings, both pure functions of the
  conflict count — determinism untouched).
* Fixed a real certificate bug the new round-trip tests exposed:
  `aig-structural` closures were mislabeled `cdcl-unsat`; they now carry
  honest egraph-chain certificates (the fail-closed verifier would have
  rejected the mislabeled ones — the design caught its own bug).
* poly-stoke.ts prices the intrinsics at the Rust rates (clmul 3, ovf 2,
  cttz/ctlz/ctpop 1; clmul/ovf stay scalar on the vector/SIMT planes).
* soul-proof.ts's canonical term key gained the `un` arm (the strict
  typecheck caught the omission).

Verified in this sandbox: `cargo test -p omniopt-vdp` (37/37),
`soul selftest` (PASS — 12 new v2.27 sections, oracle_checks total
3,825,780 byte-identical to v2.26), `tsc --noEmit` (zero errors).
Sandbox note: no clang/LLVM here, so end-to-end pipeline runs against a
real toolchain were not possible; the in-process selftests and the
strict typecheck are the shipped verification.

See WORKLOG-v2.27.md for the full ledger.
