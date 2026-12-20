# WORKLOG v2.41 — recognized idioms + the consistency interrogation

Session date: 2026-11-24 (continuation of v2.40's specsynth work).
Goal: better synthesis, better capabilities — two upgrades squarely
in the essay's architecture:

1. **A recognized-idioms tier** — the shapes bottom-up enumeration
   cannot reach.
2. **The leave-one-out consistency probe** — closing the v2.40
   documented limitation (semantic inconsistency passing pairwise
   checks, silently memorized).

## 1. The idioms tier (`soul/src/idioms.rs`, ~230 lines)

The essay's "recognize, then verify" principle made concrete. Classic
bit-twiddling functions are exactly what a depth-≤4 enumeration over
base integer ops cannot assemble: SWAR popcount needs five masked
levels. So RECOGNIZE them instead of searching:

- SWAR popcount (w16/32/64) — `v - (v>>1 & M1)` pair-fold, nibble-fold,
  byte-sum cascade
- parity — xor-fold to one bit
- byteswap — pairwise byte exchanges, low-to-high
- bit-reverse — the pair/nibble/byte cascade then a full byteswap
- overflow-free average — `(a & b) + ((a ^ b) >> 1)`
- min / max — `sel(a < b, …)`
- absdiff — `sel(a < b, b - a, a - b)`

**Discipline kept: every formula was verified numerically in Python
(2000+ random vectors per idiom per width) BEFORE writing the Rust.**
None transcribed from a book; the numerics came first, the tree after.

Integration: `lower_to_job` builds the candidates FIRST (one per
idiom × arity — microseconds), the ORACLE verifies each against the
spec's examples, and verified idioms COMPETE with the enumeration's
best and the seed ladder by latency. Recognition shortlists; the
oracle still judges. A popcount spec stops being a 60-node example
ladder: live result — seed IS the SWAR tree, latency 15, 8/8 verified.

## 2. The leave-one-out consistency probe (`specfront::loo_probe`)

The v2.40 limitation: the boundary's pairwise check only catches
contradictions on IDENTICAL input vectors; a model can emit
semantically inconsistent examples (example 6 contradicting the
channel layout examples 1-4 imply) that pass pairwise but admit no
arithmetic — the system then honestly ships a memorizing ladder.

The probe interrogates: drop each example in turn, re-synthesize from
the rest, and check whether the held-out example is PREDICTED.

**Three wrong designs died before the right one** (all tested):

1. *First-unpredicted return* — blamed example 1 (a GOOD example) in
   the BGR565 case: dropping a good example leaves the bad one inside
   the rest, the re-synthesis stays ladder-shaped and mispredicts too.
2. *≥2-agreeing-witnesses* — too strict: on a spec with ONE true
   outlier, only the outlier's own drop heals the set; every other
   drop keeps the poison inside and stays a ladder. One witness only.
3. *Corrected-set confirmation* — vacuous: any tree fitting the rest
   trivially fits the rest + the corrected example.

**The final criterion — witness UNANIMITY**: an example is the outlier
iff EVERY compact (arithmetic-shaped) re-synthesis that evaluates its
input implies the SAME value, and that value differs from what the
example claims. On a one-outlier spec, the single healer's word is
unanimous. On a CONSISTENT spec, determined rests predict the claimed
value and break unanimity → silence. Underdetermined rests (the
false-positive source) have sibling drops whose witnesses disagree.

Plus a design decision: the probe is OPT-IN (`soul specsynth … --probe`,
adapter `--probe` passthrough). Evidence, not verdict: the search may
miss the true tree on a sparse subset, so default silence beats a
false accusation. Multi-corrupt sets (2+ bad examples) also stay
silent — no single drop heals them, no compact witnesses exist; that
is an honest documented limitation: single-outlier localization only.

## Live demos (glm-4-plus as the tiny model, adapter end-to-end)

1. `"count how many bits are set in this u32"` → model emits 6 correct
   examples → **idioms tier ships SWAR popcount, latency 15, 6/6
   verified** (previously: a ~50-node ladder).
2. The model filling the missing BGR565 example computed
   `(128,128,128) → 16646` (wrong shifts); `--probe` caught it live:
   `CONSISTENCY: example 6 CONTRADICTS the others — it claims 16646
   but the rest imply 17424` — a localized, actionable interrogation
   instead of silent memorization.
3. `--probe` on the consistent variant: `no localized contradiction
   (every holdout predicted)`.

A boundary-contract bug of MY OWN was also caught live: the adapter's
system prompt taught the model `{"kind": …}` constraints while the
schema demands `{"pred": …}` — the gate rejected it cleanly; the
prompt now says "Write pred, NOT kind".

## Test & verification state

- 4 new tests: `idioms_popcount_wins_over_ladder`,
  `idioms_avg_min_max_absdiff`, `loo_localizes_the_bgr565_outlier`,
  `loo_silent_on_consistent_specs`
- Full suite: **56/56 green** (222s)
- Regressions: pack565 latency 7, xor-fold latency 2, popcount 15 —
  all hold
- `examples_checked` display bug fixed (was 0; now the real count)

## Sandbox incidents handled

The sandbox recycled mid-session: the toolchain's `lib/` was wiped
(rustc couldn't load its driver .so — fixed with
`RUSTUP_TOOLCHAIN=stable-x86_64-unknown-linux-gnu` + restored libs)
and 13 soul source files were reverted/lost, restored from the /tmp
snapshot (5 of them were the NEWER v2.29-perf variants — restored the
better side, verified API compatibility first). A stale CLI binary
also produced a phantom false-positive probe report; rebuilt and the
semantics came out exactly right.

## Deliverables

- `soul/src/idioms.rs` — the tier (new)
- `soul/src/specfront.rs` — idioms integration + `loo_probe` (pub,
  unanimity criterion) + fixed `examples_checked`
- `soul/src/main.rs` — `--probe` flag + the interrogation print
- `scripts/casual2spec.py` + `download/casual2spec.py` — `--probe`
  passthrough, constraint prompt fix
- `download/specs/` — popcount + bgr565 (bad/c) demo specs
- `download/omniopt-v2.41-source.zip` — the full tree
