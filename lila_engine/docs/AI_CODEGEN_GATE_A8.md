# Slice A8 — AI-directed codegen uses the same verifier and gates

Status: implemented and gated on branch `agent/A8`. All numbers below are from
runs on this tree; no estimate or fabricated count is recorded.

## 1. What the AI codegen path is today (surveyed before coding)

No model, prompt, LLM client, or "forge/agent/ai" generator exists in this
repository. The in-repo doors that turn a model- or template-produced source
into LILA/SSA/carts, and the checks they run, are:

| Door | What it does | Checks it ran before A8 |
|---|---|---|
| `lilac build <source>` | `front::load_source` (`.lila` + includes, `.ts/.cs` host adapter/fallbacks, `.lua` prebuilt) then `compile_source` -> `.libyte` | Full pipeline: parse (all errors), scope, synth, states, gameplay, LILA-SSA lower + `lila_ssa::verify` + opt, checker, opt, equivalence/verify, `gen_ssa`/`gen` |
| `lilac front <ts\|cs> --emit-lila` | Host/general TS lowering to LILA text | Calls `compile_source` on the emitted LILA before a clean exit; errors say `error[front/lowered]` |
| `lilac ssa <source>` | Source -> LILA-SSA JSON/bin (the AI SSA door that used to skip the checker) | Before A8: `load_source`, `parse_lowered`, `lower_program`, `lila_ssa::verify` only. **No checker, scope, synth, states, gameplay, or opt preflight** |
| `lilac ssa --verify <file.ssa\|.json>` | Direct SSA interchange verifier | `decode_binary`/`decode_json` + `lila_ssa::verify` (type, canon-f32, phi, bounds, opcode, call/native argument checks) |
| `lilac vdg <source\|.ssa\|.json>` | VDG analysis over SSA | Before A8: for source inputs, `load_source` + `parse_lowered` + `lower_program` + `lila_ssa::verify` only; prebuilt `.ssa/.json` still verifier-only |
| `lilac export`, `aot`, `aot-llvm`, `watch`/`--dev` | Bundle, C/LLVM AOT, watch | Route through `compile_source`; no looseness found |
| `scripts/js_front.mjs` | JS -> `.lila` text helper | Existing script flow runs `lilac ssa --verify` + `lilac build` in the JS/front gates; the emitted `.lila` itself is checked by those commands |
| `lilac render` | Parses AST only; no codegen or cart output | Not a codegen door |

`Math.random()` in TS/C# is deliberately mapped to deterministic
`sim_random()` (Slice 2); it is not a nondeterminism gap in this tree. The
explicit-f64-default and non-canonical-f32 checks below are the float rules
that do apply.

## 2. Gaps found and what happened

1. **`lilac ssa <source>` accepted checker-invalid carts and diverged on error
   text.** Before A8 it exited 0 for duplicate `update`,
   `global { d: f64 = 0.0 }` (explicit f64 default), and `spawn` in `draw`.
   For a wrong-type assignment it reported
   `error: LILA-SSA lower: cannot coerce bool to q32_32` where `lilac build`
   reported `error: 4:15: global 'x': cannot assign Bool to Fixed`.
   **Closed in A8:** `main.rs` `"ssa"` source arm now calls
   `compile_source(&source, None, base_dir, None, None)` as a diagnostics
   preflight after `front::load_source`; on error it renders with
   `diag::render_with_files` + `print_error` and exits 1. Valid sources still
   emit the same unoptimized SSA as before.
2. **`lilac vdg <source>` had the same preflight bypass.** It exited 0 on the
   same duplicate/f64-default/spawn-draw probes. **Closed in A8:**
   `load_vdg_module` now runs the same `compile_source` preflight on source
   inputs and returns `diag::render_with_files` on error. Prebuilt
   `.ssa/.json` inputs stay interchange inputs covered by `lila_ssa::verify`.
   No old VDG assertion changed (`test_vdg_gate.sh` 22/22).
3. **No larger design gap remained open.** No new BACKLOG slice was needed;
   the only backlog bookkeeping is ticking A8 after merge. Direct SSA
   interchange is intentionally verifier-only (it has no source AST to run
   scope/synth/checker on); its verifier is the same `lila_ssa::verify` that
   `build` calls before codegen. A compiled cart that drifts a runtime golden
   is caught by the state-golden comparison, not by `lilac build` (build has
   no golden knowledge); the gate proves that comparison still has teeth.

## 3. Probe table (model-style vs hand-written twin)

Source probes go through `lilac build` for both model and hand files, and
through `lilac ssa <source>` and `lilac vdg <source>` for the model file.
Expected rejections were observed identically in all four places: exit code 1,
byte-identical stderr, no panic.

| Probe (`tests/a8/`) | Bad output class | Expected rejection (model = hand twin = ssa = vdg) |
|---|---|---|
| `bad_wrong_type.lila` | wrong types | `error: 4:15: global 'x': cannot assign Bool to Fixed` |
| `bad_unbalanced.lila` | unbalanced block | `error: parse error at line 6:1: expected identifier, found Eof` (+ multi-error caret excerpt) |
| `bad_host.lila` + `pick.cs` | C# host call wrong argument order | `error: 11:15: arg 'a' of Pick: expected Fixed, got Bool` |
| `bad_dup_update.lila` | duplicate function | `error: line 5: duplicate fn 'update' for the same param type` |
| `bad_f64_default.lila` | rule-forbidden explicit f64 global default | `error: global field 'd': f64 fields default to +0.0 (...)` |
| `bad_spawn_draw.lila` | draw-purity violation | `error: line 5:13: spawn is not allowed in draw fns` |

Direct SSA interchange probes (generated from valid bases, mutation asserted
landed before use; all rejected by `lilac ssa --verify` with exit 1):

| Probe | Bad output class | Pinned rejection line |
|---|---|---|
| `bad_type.json` | wrong result/operand type | `E_SSA_TYPE: in fn update b0 inst2 int_bin lhs operand %0 has type q32_32, want i32` |
| `bad_f32.json` | non-canonical f32 NaN (`0x7FC00001`) | `E_SSA_CANON_F32: in fn update b0 inst0 f32 literal 0x7FC00001 is not the canonF32 image (want 0x7FC00000)` |
| `bad_host.json` | host-ish call argument order swapped | `E_SSA_TYPE: in fn update b0 inst2 call to 'Pick' arg 0 (%1) has type bool, want q32_32` |
| `bad_phi.json` | unbalanced/incomplete phi | `E_SSA_UNINIT: in fn f b3 inst0 Phi is missing an incoming value for predecessor b2 (uninitialized read)` |
| `bad_opcode.ssa` | out-of-range binary instruction opcode tag `250` (offset 59, old tag 8) | `E_SSA_FORMAT: unknown instruction opcode tag 250` |

Good probes (all build with rc 0; model path and hand twin match):

| Probe | Equality checked | Value |
|---|---|---|
| `good_model.lila` vs `good_hand.lila` (60 frames) | VM state hash + SSA JSON | `0x43B48BB106E4D88E` |
| `good_host.lila` (C# include) vs `hand_good_host.lila` (60 frames) | VM state hash + SSA JSON | `0xB8E0051CD64B288C` |
| `demo/ssa/cart.ts` vs hand `demo/ssa/cart.lila` (60 frames) | byte-identical `.libyte`, VM state hash, SSA JSON, `lilac front --emit-lila` rc 0 | `0x3493138DA22FA49C` |
| SSA bases `good.json`, `good_f32.json`, `good_host.json`, `good.ssa` | verifier clean before mutation | rc 0 |

Golden-drift probe: hand `demo/micro.lila` matches
`runtime/state_golden.txt` at frame 0 (`cb74b139259a31d6`);
`tests/a8/bad_golden_model.lila` (same cart with `score + 2`) builds and runs
but hashes to `9bb2f5639167d3e3` at frame 0, so the golden comparison rejects
it. `freeze_goldens.sh --check` still reports 124 files, zero drift, and the
state/snapshot goldens and manifest checksums are unchanged by the probes.

## 4. Gate and sabotage

`scripts/test_A8_codegen_verifier.sh` passes **42/0** on this tree. It compares
each bad model source against its hand twin through `lilac build`, then checks
`lilac ssa` and `lilac vdg` reject with byte-identical diagnostics; checks good
source/host/TS twins for equal SSA JSON and VM state hashes; runs the SSA
verifier probes; and checks the golden-drift comparison plus zero-drift
manifest.

`--sabotage` wraps `lilac ssa` so it fakes verified success for
`bad_wrong_type.lila` (marker
`SABOTAGE_A8_AI_SKIP_CHECKER_LANDED` written to a temp file). The unwrapped
gate fails with `FAIL: bad_wrong_type: ssa AI path differs from build
(build_rc=1 ssa_rc=0)`, confirms the marker landed, and exits **107**.

## 5. Honest benefit and what is not verified

Benefit: a model or template that shells out to `lilac ssa <source>` or
`lilac vdg <source>` can no longer get an `ok`/exit 0 on duplicate functions,
explicit f64 defaults, draw-purity violations, or wrong-type/host-arity bad
code; both doors now return the exact `lilac build` diagnostic, and the new
gate guards that parity with fixed probes and a working sabotage leg.

Not verified:
- Real model outputs were not available here; probes are hand-authored
  model-style files, not captured model generations.
- The Chat-side generator (if it exists) is outside this repository and was
  not inspected.
- Direct SSA interchange has no source AST, so source-level rules (scope,
  synth, gameplay, checker) cannot run on it; it is covered only by the shared
  SSA verifier.
- Golden-drift detection is a test-level hash comparison, not a `lilac build`
  rejection; no claim is made that `build` knows the corpus goldens.
- No timing or performance claim is made for the added preflight calls.

## 6. Verification commands run on the final tree

- `cargo test --release`: 461 passed (lib) + 195 passed, 2 ignored (bin); rc 0
- `scripts/test_state_gate.sh`: 90/90 frame hashes + 9/9 snapshots; rc 0
- `scripts/test_fp_rules.sh`: PASS; rc 0
- `scripts/render_gate.sh --strict`: 26/26, `OPT_RENDER GATE: ALL GREEN`; rc 0
- `scripts/freeze_goldens.sh --check`: 124 files verified, zero drift; rc 0
- `scripts/test_A8_codegen_verifier.sh`: 42/0; rc 0
- `scripts/test_A8_codegen_verifier.sh --sabotage`: marker landed, exit 107
- Focused regression runs: `scripts/test_lila_ssa_abi.sh` 30/0;
  `scripts/test_vdg_gate.sh` 22/0
