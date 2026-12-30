# Slice E9 — Frontend-Agnostic VDG Static Translation Validator

Status: **partial E9 shipped** (static VDG validator, two source frontends, three
targeted sabotage legs plus one Tier-1 corruption leg). The Universal
GameHost differential driver, auto-input fuzzer, 4-channel state/visual/UI/audio
oracle, automatic input delta-minimizer, and tick-to-VDG mapper are **not built**
(see "What is not built" below).

## Architecture

`compiler/src/opt/vdg.rs` defines one canonical Value-Dependence Graph (VDG)
interface shared by every frontend:

- `Frontend` — `js_html5`, `lua54`, `csharp`, `clang`, `lila_dsl`, `unknown`.
- `SourceLifter` trait — pluggable lifter `lift(label, &Module) -> VdgModule`.
  Concrete lifters: `JsHtml5Lifter`, `Lua54Lifter`, `CSharpLifter`,
  `ClangLifter`, `LilaDslLifter`.
- All current lifters lift the frontend's verified LILA-SSA module. Direct JS
  AST, Lua 5.4 bytecode, C# IL/AST, or C/LLVM-IR lifters are not built; the
  plug-in boundary is in place, but every shipped frontend reaches the VDG
  through LILA-SSA.
- CLI: `lilac vdg --left <file> [--right <file>] [--frontend-left F]
  [--frontend-right F] [--json FILE] [--strict]`.
  Accepted inputs: `.lua`, `.lila`, `.html/.js` (through the JS frontend),
  `.ts`, `.cs`, or a prebuilt `.ssa.json`/`.ssa`/LSSA module.
  `--strict` exits 3 when `mismatches > 0` or `unproved > 0`.

## Three tiers

### Tier 1 — exact algebraic proof (integer arithmetic/bitwise/bool/index math)

- Every integer root instruction (`int_bin`, `cmp`, `bool_bin`) is lifted into a
  symbolic `SExpr` tree and counted in module coverage (`instruction_roots`).
- Pair comparison uses the **semantically observable integer roots**: values
  stored by `global_store`, `field_store`, `arena_store`, native `arr_store`,
  function return values, and branch conditions (`int_observables`). This avoids
  false register-number pairings after an extra `canon_f32` or a different
  expression shape, while still proving whole stored/returned expressions.
- Shared leaves (parameters, loads, call/builtin/native results, phis) are
  canonicalized by sorted leaf key so both sides use identical `Arg` indices.
- Proof engines: EGGCORE e-class saturation (`compiler/omniopt_egg`) plus the
  existing `omniopt-vdp` verifier through `equiv::judge_nodes`.
  - Above 16 bits, width-masked EGGCORE equality from the old E9 path was not
    counted as a proof; **E10.1** replaces that with a per-observable EGGCORE
    graph created at the exact width (see the E10.1 section below).
  - `PROVED`: E10.1 e-class equality after bounded saturation, or a VDP
    certificate when e-graph saturation does not prove and does not cap.
  - Widths > 16: VDP still reports `BOUNDED-EQUIVALENT` when only the 16-bit
    exhaustive/witness certificate applies; these are counted as bounded, never
    as unbounded proofs.
  - `REFUTED`: VDP witness replayed by the existing oracle; counted mismatch.
  - `INCONCLUSIVE` / unmatched / capped-but-unproved roots: reported as unproved
    with node mappings and reasons.
- Module coverage currently counts 11,128 integer instruction roots in Turbo
  Rush, but only 707 integer observables (store values, returns, branch
  conditions) are used for the pair proof. The remaining 13,633
  `int_unsupported` count is non-liftable integer fragments (f32-fed `cmp` roots,
  casts, and expressions over unmodelled producers/phis); it is a fragment
  boundary, not a claim that every one is a phi.

### Tier 2 — strict IEEE-754 f32/f64 and Q32.32 + Kahan isomorphism

- Lifted roots: `f32_bin`, `f32_fma`, Q32.32 `int_bin`, float-producing
  builtins (`f64_add/sub/mul/div`, `fsin`, `fcos`, `fabs`, `fsqrt`, casts, and
  other float builtins), keyed by **(function, block, fp-root ordinal)** so a
  `canon_f32` insertion or register renumbering does not shift the pairing.
- Signature tree preserves operand order, operator kind, width (`f32.*`,
  `f64.*`, `q32.*`, `cast(from->to)`), FMA arity, and recursively nested
  operation shape. Any reassociation, operand swap, width change, or
  divide/multiply rewrite changes the signature.
- `canon_f32` is a store-boundary canonicalization, not an arithmetic op; it is
  collapsed in the signature but counted separately in module coverage
  (`canon_f32`). A missing/unmatched root is reported as unproved; a signature
  difference on a matched root is a Tier-2 divergence.
- Kahan/Q32 ordering is preserved structurally through the recursive tree and
  instruction order. No Q32.32 fixture exists in this slice; the Q32 code path
  is implemented and counted (`q32_ops`, `cq:` constants) but has 0 observed
  roots in the shipped fixtures. It is not claimed as exercised.

### Tier 3 — effect, RNG, and UI-text causal order

Tokens are collected in program order per function:

- **Store**: `global_store` -> `global:<tf>`, `field_store` -> `field:<tf>`,
  `arena_store` -> `arena:<off>`, native `arr_store` -> `arr:<refs>`,
  `lua_table_set_*` -> `lua_table_set:<builtin>`.
- **RNG**: builtins `sim_seed`, `sim_random`, `sim_rng_u32`, `rand`, names
  containing `rng`; native ops whose name contains `rng`/`rand`; native
  `dom_js` with selector constant 40 (`Math.random` in `runtime/src/dom_js.zig`).
- **UI text**: `print`, `lua_print_*`, and `*ui_set_text*` builtins. The token
  target includes the argument signatures, so repeated/swapped HUD text with
  different string-pool payloads is detected. Absolute string bytes live in the
  cart data pool, not in LILA-SSA; only SSA-visible argument/constant signatures
  are compared.

Per function, the two effect sequences are compared token-for-token. The matched
prefix counts toward `order_matched`; the first differing token is a divergent
function and is classified as store, RNG, or UI mismatch with its exact
`function@b<block>.i<inst>` node mapping.

## Coverage report

Human text and `--json` report per module: frontend, label, functions, blocks,
insts, Tier-1 instruction roots / observables / nodes / leaves / unsupported,
Tier-2 roots by width and `canon_f32` count, Tier-3 store/RNG/UI totals.
Pair report has all denominators and numerators, percentages only where the
denominator is non-zero (`N/A (0/0)` otherwise), mismatch/unproved totals, and
node mappings (`function@b<block>.r<reg>`, `function@b<block>.store<i>`,
`function@b<block>.cond`, `function@b<block>.ret`, `function@b<block>.i<inst>`).
Source line numbers are not stored in LILA-SSA modules, so mappings are
VDG/SSA node keys, not source-file line:column keys.

## Fixtures and observed results

### Lua 5.4 <-> LILA DSL real game `tests/e9/star_catcher.lua` / `.lila`

- Game: 8 f32 globals (px, py, vx, vy, star_x, star_y, score, lives), 120-step
  autonomous bouncer with star catching and score/star_y update.
- Lua 5.4 SSA: 2 fns, 20 blocks, 115 insts; 0 Tier-1 roots, 6 unsupported
  (f32 comparisons), 22 f32 roots, 9 `canon_f32`, 22 stores.
- LILA SSA: 2 fns, 20 blocks, 128 insts; 0 Tier-1 roots, 6 unsupported,
  22 f32 roots, 22 `canon_f32`, 22 stores.
- Pair: Tier 1 N/A (0/0); Tier 2 **22/22 (100.00%)** f32 op-isomorphic;
  Tier 3 **22/22 (100.00%)** store order; **mismatches 0, unproved 0**.
- LILA pipeline (runner with LUA on): `.lua` cart and `.lila` cart both run 120
  ticks; state hash **0xD305F342AC63C873** on both.
- Stock Lua 5.4.7 (built unmodified from lua.org source into
  `$HOME/.local/lua/lua`) runs the unmodified game for 120 updates via
  `tests/e9/run_lua54.lua` and prints 5 sampled states.
- Cross-runtime numeric note: the LILA Lua frontend lowers Lua numbers to f32,
  stock Lua 5.4 uses f64. Sampled rounded state matches at tick 30
  (px=52000, py=53300, vx=24000, vy=-18000, star_x=87000, star_y=40000,
  score=0 in both). At ticks 60/90/120 the f64 host crosses the `px > 88`
  boundary one tick earlier than the f32 lowering, so later samples differ
  (`tick60 vx`: stock -24000 vs LILA +24000; `tick90 px`: 52000 vs 53200;
  `tick120 px`: 16000 vs 17200). This is an honest numeric-width semantics
  difference, not claimed as exact cross-runtime state parity. `.lua` vs
  `.lila` through LILA are exactly equal at the state-hash level.

### Turbo Rush JS/HTML5 (`demo/turbo_rush/turbo_rush_source.html`, pin unchanged)

- JS/HTML5 -> LILA -> LILA-SSA: 251 fns, 8,394 blocks, 244,271 insts
  (243,155 after opt).
- Module coverage: Tier-1 11,128 instruction roots, 707 observables,
  13,633 unsupported fragments; Tier-2 2,811 roots (f32 1,131, f64 1,680,
  q32 0), 8,433 `canon_f32`; Tier-3 20,299 store tokens, **0 detected RNG
  tokens and 0 UI tokens**. Turbo RNG ordering is therefore not proven by this
  slice; `Math.random` did not surface as a detectable native `dom_js` selector
  40 / RNG builtin in the lifted SSA. The Lua RNG fixture below covers Tier-3
  RNG ordering.
- Source-vs-opt VDG pair: Tier 1 **707/707** proved, Tier 2 **2,811/2,811**
  op-isomorphic, Tier 3 **20,299/20,299** ordered; **mismatches 0, unproved 0**.

### Tier-1 algebra pair (`tests/e9/algebra_a.lila` / `algebra_b.lila`)

- u16 source globals, one store value each: `(s + 2) + 3` vs `5 + s`.
- Pair: Tier 1 **1/1 (100.00%)** proved, 0 refuted; Tier 3 1/1 store order.

### Runtime fixture files

- `tests/e9/star_catcher.lua`: real game; unmodified stock Lua 5.4.7 harness
  `tests/e9/run_lua54.lua`.
- `tests/e9/star_catcher.lila`: LILA DSL partner (globals sorted
  alphabetically to match the Lua frontend's sorted global table).
- `tests/e9/algebra_a.lila`, `algebra_b.lila`: Tier-1 proof pair.
- `tests/e9/ui_base.lua`, `ui_swap.lua`: UI-text order fixture and pre-made
  mutated copy (gate also generates its own mutation from `ui_base.lua`).
- `tests/e9/rng_base.lila`, `rng_swap.lila`: RNG/store order fixture and
  pre-made mutated copy (gate also generates its own mutation).

## Sabotage legs (all asserted landed before kill counts)

`scripts/test_vdg_gate.sh` mutates a temporary copy of the base fixture,
asserts the anchor replace and marker landed (and the file differs from the
base), then runs `lilac vdg ... --strict` and checks both the non-zero exit code
and the JSON counters:

1. **Float/fixed-point op order** (Tier 2): `star_catcher.lila` reassociation
   `(score / 8) * 8 * 6` -> `score / 8 * 48`; caught with `tier2.divergent=3`
   (`f32_divergent=3`), exit 3, plus 1 unmatched root.
2. **UI text output** (Tier 3): `ui_base.lua` HUD print sequence
   `SCORE, LIVES, SCORE` -> `SCORE, SCORE, LIVES`; caught with
   `ui_order_mismatch=1`, exit 3.
3. **Audio/RNG ordering** (Tier 3): `rng_base.lila` update order
   `s = s + 1; r = sim_rng_u32();` -> `r = sim_rng_u32(); s = s + 1;`; caught
   with `rng_order_mismatch=1`, exit 3.
4. **Deliberate Tier-1 corruption** (negative control): `(s + 2) + 3` ->
   `(s + 2) - 3`; VDP **REFUTED** the changed store value, exit 3.

## E10.1 — bounded e-graph inside the Tier-1 VDG path

- `compiler/src/opt/vdg.rs` now inserts both observable roots into one
  EGGCORE e-graph (`compiler/omniopt_egg`) per observable and runs bounded
  equality saturation before calling the existing VDP judge.
  An observable is counted `egraph_proved` only when both roots land in the
  same e-class after saturation; nothing is proved by a guess. E-graph
  saturation alone never returns `REFUTED`; the VDP fallback still does.
- Added `EGraph::saturate_bounded(deadline, max_iters, max_nodes)` in
  `tools/omniopt/soul/src/eggcore.rs` (additive; the old `saturate` path is
  unchanged) and `rule_applications` counters. Hard caps used by the VDG:
  `max_iters=6`, `max_nodes=512` e-nodes, `observable_ms=10` per observable,
  `module_ms=5000` per `compare()` module comparison. On any trip the root is
  counted `egraph_capped`, falls back to VDP/VDP-bounded, and a capped root
  that stays unproved carries an `EGRAPH-CAPPED: ...` mapping reason. It is
  never counted as `egraph_proved`.
- Sound integer/boolean rules: EGGCORE's built-in commutativity,
  associativity, identity, annihilation, idempotence, cancellation,
  absorption, shift strength-reduction, sub-constant-negation, select abs and
  lattice rules, plus E10 rules generated at the exact width: forward
  distributivity for `*` over `+`/`-` and `&`/`|` over `|`/`&`, shift
  identities (`x<<0`, `x>>0`, `x<<1 == x+x`), multiply/divide identities
  (`x/1`, `x%1`, power-of-two `x*2^k == x<<k`, `udiv x 2^k == lshr x k`,
  `urem x 2^k == x & (2^k-1)`), select normalization (`sel(c,a,a)==a`,
  constant condition, `eq x x`/`ne x x`), and full-mask/select-mask movement.
  No associative or distributive rule is offered to f32, f64 or saturating
  Q24.8: `IntRoot` carries an `EgDomain` and `egraph_prove_pair` rejects any
  domain other than `int`/`bool` before rule compile; the float/Q24.8 test
  asserts rejection and that the expression text is unchanged. `equiv.rs`'s
  float-never-algebraically-rewritten rule is untouched.
- Report shape stays compatible: existing Tier-1 keys are kept. New fields in
  the JSON (`pair.tier1`, top-level `pair`, and per-function `tier1`) and the
  text report are `egraph_proved`, `egraph_capped`, `vdp_proved`, `vdp_bounded`,
  `refuted`, `inconclusive`, and `rules_per_proved_root` (text:
  `EGRAPH RULES APPLIED PER PROVED ROOT`). `rules_applied` counts successful
  e-graph union applications (built-in + E10 rules) for that observable.
- Measured on this tree (commit base `7a7048a`):
  - Turbo Rush real pair (cart lowered with the default A12.2/A12.3 front end
    vs `demo/turbo_rush/turbo_rush_source.html`, `lila_dsl` vs `js_html5`):
    Tier 1 **103/103 proved**, `egraph_proved=103`, `egraph_capped=0`,
    `vdp_proved=0`, `vdp_bounded=0`, `refuted=0`, `inconclusive=0`,
    `mismatches=0`, `unproved=0`. The brief's 108/108 is the older A12.2
    figure; A12.3 changed host typing and `scripts/test_a12_2.sh` pins 103.
    The 103 roots are structurally identical, so per-root `rules_applied=0`.
  - `tests/e10/egraph_a.lila` vs `egraph_b.lila` (distributivity, shift/mul,
    mask distribution): **3/3** proved by e-class equality, `egraph_proved=3`,
    `vdp_proved=0`, `rules_applied` 6/7/8 on the three roots.
  - Huge 600-term balanced expression: `egraph_capped=1`, `egraph_proved=0`,
    node budget 512 hit after 4 iterations; VDP fallback refuted the wrong
    right side and the mapping reason reads `EGRAPH-CAPPED: node budget 512
    exceeded after 4 iterations (nodes=512); REFUTED width=32`.
  - Float fixture: Tier-1 `egraph_proved=0`, Tier-2 `divergent=4`
    (`f32_divergent=4`); Rust unit test rejects f32/f64/Q24.8 roots.
  - `scripts/test_e10_1.sh`: normal PASS=10 FAIL=0; `--sabotage` corrupts the
    `update@b0.store5` root, VDG exits 3 reporting `mismatches=1 refuted=1`
    and names that root `REFUTED`, gate exits 1.
- Honest limits: the E10 rule set is a fixed sound subset, not all bitvector /
  integer identities; the e-graph does no constant folding (VDP still proves
  `(s+2)+3 == 5+s`), no signed divide-by-power-of-two rewrite and no division
  by zero / `INT_MIN / -1` rewrites. LILA-SSA has no select instruction, so
  select rules are exercised at the EGGCORE node level only, not through a SSA
  root. A capped e-graph result can still be proved by the VDP fallback and is
  then counted `vdp_proved` (never `egraph_proved`). `rules_applied` is a count
  per root, not a per-rule-name breakdown. The per-module deadline is per
  `compare()` call; `compare_per_function` makes one call per function.

## E10.2 — static VDG auto-repair loop (revert implicated functions to verbatim SSA)

- `lilac vdg --left <file> --right <file> --repair` now repairs a refuted
  right module instead of only exiting on it. The repair engine is
  `opt::vdg::auto_repair_modules`: `pre` is the verbatim unoptimized module
  (the left/reference lowering or E2's pre-optimization module) and `post` is
  the candidate lowering. Each pass lifts both modules fresh, compares Tier 1,
  takes the first Tier-1 REFUTED observable in deterministic order, and reverts
  only the function that owns that root to the verbatim `pre` function using
  `opt::equiv::restore_verbatim` (the existing E2 restore path; no second
  lowering path). No code is synthesized and no float rule is touched.
- Hard cap: `MAX_AUTO_REPAIR_PASSES = 3`; pass numbers start at 1. A repaired
  root must appear in the final comparison's PROVED set (`int_proved_nodes`).
  If any refuted observable survives after pass 3, the run fails with each
  surviving root and its reason, including the VDP replay witness
  (`input=[...] original=... optimised=...`). The cap and pass numbering are
  covered by Rust unit test
  `opt::vdg::tests::e10_2_repair_cap_exactly_three_and_passes_start_at_one`.
- Repair log line (exact shape, one per repair, build order):
  `[auto-healed] reverted 'name' to verbatim SSA after tier1 witness at root`.
  `BuildReport` carries `auto_repairs` (`{name, root, tier, reason, pass}`) and
  `auto_repairs_total`; `print_build_report` prints the lines and
  `auto_repairs_total=N`. The VDG `--json` report has the same
  `auto_repairs` / `auto_repairs_total` fields at top level and inside `pair`
  (default empty/0 for report-only runs). The browser compiler JSON also
  carries both fields.
- `lilac vdg --repair` is opt-in so existing report-only gates keep their
  behaviour. The ordinary build path runs the same loop only when
  `LILA_E10_2_BUILD_REPAIR=1` is set; default builds are byte-for-byte
  unchanged. Reason for opt-in: the pre-optimization vs post-optimization CFG
  can rewrite branch/block structure, so a whole-module VDG compare of those
  two forms is not safe to run on every build (Turbo Rush pre/post showed 26
  false branch-condition refutes); the pair verifier and the E10.2 fixtures
  compare stable CFGs. Those key drifts are fixed in E10.2b below; the loop
  stays opt-in in that slice (E10.2c below flips it on by default).
  `LILA_E10_2_SABOTAGE=no-revert` skips the verbatim replace and prints a
  landed marker for the gate sabotage leg.
- Fixtures: `tests/e10/repair_green_{a,b}.lila` (equivalent `x*(x+1)` vs
  `x*x+x`), `tests/e10/repair_{a,b}.lila` (`x*(x+1)` vs wrong `x*(x-1)`),
  `tests/e10/repair_cap_{a,b}.lila` (four refuted functions), and
  `tests/e10/repair_build.lila` (`x + (2 + 3)` for the opt-in build leg).
- Measured on this tree (base `2a9ae0c`):
  - Green pair: `lilac vdg --repair --strict` exits 0, Tier1 1/1 PROVED by
    e-graph, `auto_repairs_total=0`, no `[auto-healed]` line; `lilac build`
    of the green fixture exits 0 with `auto_repairs_total=0`.
  - Repairable pair: exits 0, exactly one repair
    `update@b0.store5` (`name=update`, `tier=tier1`, `pass=1`, witness
    `input=[1] original=2 optimised=0`); final Tier1 1/1 PROVED, refuted=0,
    mismatches=0, unproved=0; log has the exact line once.
  - Cap fixture: four refuted functions (`r1`..`r4`); passes 1..3 revert
    `r1`, `r2`, `r3`, then exits 3 naming surviving `r4@b0.store3` with
    witness (`input=[0] original=1 optimised=65535`).
  - Opt-in build leg (`LILA_E10_2_BUILD_REPAIR=1 LILA_SABOTAGE_FOLD=1 lilac
    build tests/e10/repair_build.lila`): exits 0, one exact `[auto-healed]`
    line for `update@b0.store5`, `auto_repairs_total=1` in BuildReport.
  - Real Turbo Rush pair with `--repair`: exits 0, `auto_repairs_total=0`,
    Tier1 **103/103 proved**, `egraph_proved=103`, `egraph_capped=0`,
    `vdp_proved=0`, `vdp_bounded=0`, refuted=0, mismatches=0, unproved=0.
  - `scripts/test_e10_2.sh`: normal **PASS=11 FAIL=0**; `--sabotage` disables
    the revert (`LILA_E10_2_SABOTAGE=no-revert`), prints the landed marker,
    VDG exits 3 after 3 passes with `update@b0.store5` surviving and its
    witness named, and the gate exits 1.
- Honest limits: the loop fixes only Tier-1 integer/bool observable refutes
  where the unoptimized verbatim function is available on the left/pre side; it
  does not synthesize code, does not repair Tier 2 float/Q32 divergence or
  Tier 3 effect order, and cannot fix a bug that exists in the verbatim
  lowering itself. One pass reverts the whole owning function (not individual
  instructions), so at most three distinct functions can be repaired per
  module run; a fourth refuted function fails loudly. A repaired root that is
  not PROVED after the revert fails the build. The default build path keeps
  E2's existing auto-repair only; the E10.2 VDG build loop is opt-in as noted
  above.

## E10.2b — stable branch-condition origin keys

- The E10.2 whole-module pre/post comparison had two key drifts, not real
  semantic differences. (1) DFE compacts function indices and call leaf keys
  used `call<fn_idx>`, so the same call changed from `call11` to `call10` after
  dead-function removal. (2) dead-block removal renumbers block ids and call /
  native / builtin / phi leaf keys included `:b<block>.r<reg>`, so the same
  call in `__jsf_63` changed from `b13` to `b10`. Branch observable pairing also
  used a global observable ordinal `(0, obs_idx)` over block traversal order.
  All 34 first-compare refutes on Turbo Rush were false alarms from those
  drifts (31 DFE call-index drift, 3 dead-block renumber drift); the loop then
  falsely reverted `__jsf_0`, `__jsf_12`, and `__jsf_173` and left the 26
  surviving refutes that blocked making the loop default.
- Fix: shared-value leaf keys now use the defining SSA register (`r<reg>`,
  unique per function and stable through DFE, DCE and block cleanup) and calls
  use the callee function name (`call:<name>:r<reg>`), never a call index or
  block id. Branch-condition observables are keyed by their origin identity:
  the condition defining register plus the origin anchors of the two
  continuations the branch guards (`cond:<fn>:r<cond>:then=<anchor>:else=<anchor>`).
  Anchors use store/array-store destination registers, successor condition
  registers, return registers, or follow unconditional edges; they never use
  block ids, block names, or block order. The displayed branch root key is
  stable too (`<fn>@cond:r<cond>:then=...:else=...`). Store/return observables
  keep the previous ordinal pairing so independent-frontend pairs with
  different register allocations still align; branch conditions do not consume
  that ordinal, so adding/removing a branch cannot shift store/return pairs.
- Anti-false-negative proof: `tests/e10/repair_branch_{a,b}.lila` have the same
  shape but branch on `x == 3` vs `x == 4`. Normal VDG exits 3, Tier1 0/1
  proved, 1 refuted, and names
  `update@cond:r2:then=store:r4:else=store:r6` with witness
  `input=[3] original=1 optimised=0`. The `--sabotage` leg sets
  `LILA_E10_2B_SABOTAGE=operator-only`: the genuine fixture then reports
  PROVED 1/1 (operator-only shape match) and `test_e10_2b.sh --sabotage` exits
  non-zero, proving the fixture catches a key/compare that ignores the operand
  difference.
- A pre-existing VDP unsoundness was exposed by that fixture and fixed in
  `tools/omniopt/rust/crates/omniopt-vdp/src/lib.rs`: `affine_norm` sampled
  `x == 3` and `x == 4` at 0/1 and saw a sparse 0/1 function as affine constant
  0, so both sides normalized equal and returned a false `Proved`. Predicate
  (`Icmp`) and `Select` nodes are now rejected from the affine route; they use
  congruence or exhaustive/witness evaluation, so genuine branch differences
  refute.
- Measured on this tree (base `881b0da`):
  - Turbo Rush whole-module build with `LILA_E10_2_BUILD_REPAIR=1` and DFE off
    (so all 103 source observables are in shared functions): exit 0,
    `auto_repairs_total=0`, 0 refuted, Tier1 **103/103 proved**, no
    `[auto-healed]` line.
  - Default DFE Turbo build with the loop on: exit 0, `auto_repairs_total=0`,
    0 refuted, Tier1 **100/100 proved** (DFE removes 22 unreachable functions
    that held the other 3 observables); no `[auto-healed]` line.
  - Real Turbo Rush pair with `--repair`: exit 0, `auto_repairs_total=0`,
    Tier1 **103/103 proved**, `egraph_proved=103`, refuted=0, unproved=0.
  - Genuine branch fixture: normal exit 3 with 1 refuted and the named root +
    witness; `--sabotage` exit 0 with 1/1 PROVED and landed marker, gate exits 1.
  - `scripts/test_e10_2b.sh`: normal **PASS=8 FAIL=0**; `--sabotage` exits 1.
  - `scripts/test_vdg_gate.sh`: unchanged, **PASS=21 FAIL=1** on its known
    stale Turbo Rush report pin (expects insts 243155/effects 20299 vs
    generated 243702/20486; Tier1 pair still 707/707 proved).
  - The E10.2 loop stays opt-in (`LILA_E10_2_BUILD_REPAIR=1`) in E10.2b;
    default builds stay byte-identical (goldens 124 files, zero drift).
    E10.2c below flips the loop ON by default and keeps `=0` as the opt-out.
- What the comparison still cannot see: branch origin keys use SSA register
  identity and guarded-continuation anchors, not source line/AST ids, so two
  independent frontends must produce the same SSA register layout for branch
  keys to match; store/return pairing is still ordinal and would drift if a
  future pass removed or reordered stores/returns; the SSA optimizer currently
  has no if-conversion, select formation, block merging or loop rotation, so
  anchors are proven stable for DFE, DCE, constant branch folding and
  dead-block removal only; and pair `--repair` can revert a whole function to
  the left file, so cross-file genuine semantic differences must be checked
  with report-only VDG (as the E10.2b fixture gate does).

## E10.2c — static VDG repair loop ON by default, opt-out documented

- The default build path now always runs the E10.2 static VDG Tier-1 repair
  loop; no env var is needed. Keep `LILA_E10_2_BUILD_REPAIR=0` as the opt-out
  (`false`, `no`, `off` are also accepted, case-insensitive) so a bad build can
  still be unblocked; `=1` remains accepted as an explicit enable. The pair
  command `lilac vdg --repair` is unchanged.
- Verification path: `scripts/test_e10_2c.sh` (normal **PASS=7 FAIL=0**;
  `--sabotage` exits 1). `tests/e10/repair_build_cap.lila` is a four-function
  broken build fixture (constant fold sabotage in f1..f4, reached from update).
- Measured on this tree (base `c71752d`):
  - Default Turbo build (env unset): exit 0, `auto_repairs_total=0`,
    `auto_vdg_tier1_proved=100 auto_vdg_tier1_total=100 auto_vdg_refuted=0`,
    no `[auto-healed]`; cart sha256
    `0ae891842bbcf9d14c844d7bb82a41862c5706b09ac4b71ae488e87acc9f99a1`.
  - Opt-out Turbo build (`LILA_E10_2_BUILD_REPAIR=0`): exit 0,
    `auto_vdg_tier1_proved=0 auto_vdg_tier1_total=0 auto_vdg_refuted=0`, no
    `[auto-healed]`; byte-identical to the default-on cart (same sha256).
  - Repairable build fixture (`LILA_SABOTAGE_FOLD=1`, env unset): exit 0,
    exactly one `[auto-healed] reverted 'update' to verbatim SSA after tier1
    witness at update@b0.store5`, `auto_repairs_total=1`, final Tier1 1/1
    PROVED and 0 refuted (re-verified after repair).
  - Broken four-function build fixture (`LILA_SABOTAGE_FOLD=1`, env unset):
    exit 1 after exactly 3 `[auto-healed]` lines (f1, f2, f3), error
    `E10.2 auto-repair failed after 3 passes`, surviving `f4@b0.store5` named
    with witness `input=[0] original=5 optimised=6`.
  - Opt-out on the broken fixture (`LILA_E10_2_BUILD_REPAIR=0`): exit 0,
    `auto_repairs_total=0`, `auto_vdg_tier1_total=0`, no `[auto-healed]` (the
    loop is skipped; E2 auto-repair still runs as before).
  - `--sabotage` disables the revert (`LILA_E10_2_SABOTAGE=no-revert`) on the
    default-on build path: marker prints 3 times, exit 1 after 3 passes,
    survivor `update@b0.store5` with witness named; gate exits 1.
- Build cost (same machine, shared VM, same generated Turbo cart, more than one
  run): before flip 9 runs median **5.9479 s** (range 5.4711-6.9430); after
  flip 9 runs median **6.2748 s** (range 5.4725-7.4834); interleaved pair
  median delta **+0.1282 s** (+2.1%), mean +0.0737 s. Same-binary loop ON vs
  OFF, 12 alternating pairs: ON median **6.0513 s**, OFF median **5.6631 s**;
  pair median delta **+0.3133 s**, mean +0.1119 s; the compiler's internal
  timer gives median 5864.6 ms ON vs 5502.1 ms OFF (**+211.8 ms** median,
  +80.4 ms mean). So the always-on loop has a small real cost (about 0.1-0.3 s
  wall on a ~5.7-6.0 s Turbo build, ~1-5%), inside shared-VM wall noise but
  visible in the internal timer. Honest trade-off: every build now pays one
  whole-module VDG Tier-1 compare and can now fail a build on a natural
  refute that survives 3 passes (before this could ship on the E2 path); the
  opt-out is the escape hatch. It cannot catch Tier-2 float/Q32 divergence,
  Tier-3 effect order, bugs already present in the verbatim lowering, or key
  drift between independent frontends; it does not synthesize code and reverts
  whole functions only (max 3 per run), and a repaired root that is not PROVED
  after revert still fails.
- Battery: `cargo test --release` 471 lib + 195 bin pass (2 ignored);
  `test_state_gate.sh` 90/90 hashes + 9/9 snapshots; `test_fp_rules.sh` PASS;
  `render_gate.sh --strict` ALL GREEN; `freeze_goldens.sh --check` 124 files
  zero drift; `test_export.sh --checks-only` PASS=34 FAIL=0;
  `test_vdg_gate.sh` unchanged PASS=21 FAIL=1 (known stale Turbo Rush report
  pin only; Tier1 707/707); `test_e10_1.sh` 10/0 + sabotage rc=1;
  `test_e10_2.sh` 11/0 + sabotage rc=1; `test_e10_2b.sh` 8/0 + sabotage rc=1;
  `test_e10_2c.sh` 7/0 + sabotage rc=1. No golden hashes, rules/opcodes, or
  existing gate script assertions were changed.

## What is not built (not claimed as covered)

- **Universal GameHost DifferentialDriver**: no `DifferentialHost` trait, no
  side-by-side original-vs-LILA host launcher for headless Chromium / Lua 5.4 /
  .NET / C or Godot binaries, no deterministic virtual clock/RNG shim injected
  at frame boundaries across both hosts.
- **Auto-input discovery / coverage-guided AFL-style fuzzer**: not built. The
  existing E4/E5 `scripts/turbo_diff_fuzz.mjs` remains the Turbo Rush state/UI/
  pixel fuzzer; it is not wired to the VDG and is not generalized to other
  frontends.
- **4-channel universal oracle**: no unified state/visual/UI-text/audio oracle.
  - State hash equality for the Lua fixture is checked `.lua` vs `.lila` through
    the LILA runner, not against stock Lua state.
  - Visual framebuffer parity remains the existing E5/E7/E8 browser gates, not
    a VDG/oracle integration.
  - UI/text channel is Tier-3 static effect ordering, not a diff of rendered UI
    strings from two live hosts.
  - Audio/PCM channel is **not built**: no mixed PCM ring-buffer capture or
    waveform hash comparison; no sound card is used or required.
- **Automatic input delta-minimizer** and mapping a diverging live tick directly
  to an unproved VDG subgraph: not built. Mappings currently come from the
  static VDG pair report only.
- **Direct AST/bytecode lifters**: JS AST, Lua bytecode, C# IL/AST, C/LLVM IR
  lifters are not built; all lifters consume LILA-SSA.
- **Q32.32/Kahan exercised fixture**: code path is implemented and reported but
  has 0 observed roots in shipped fixtures; not claimed proven on real Q32 data.
- **RNG detection in Turbo Rush**: 0 detected RNG tokens in the Turbo module;
  RNG ordering is proven only on the synthetic `.lila` RNG fixture.
- **Source line mapping**: VDG mappings are SSA node keys; source line maps are
  not present in `Module`.
