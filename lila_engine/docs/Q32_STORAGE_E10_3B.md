# Slice E10.3b — range-narrowed storage for Q32.32 values

Status: implemented on `agent/E10.3b`, opt-in standalone analysis/planning
library. Not merged and not wired into the default pipeline. No IR lowering,
VM, AOT, codegen, rule, opcode, wire format, generated file, golden hash or
existing gate assertion changed. `q32_fast.zig` is still not imported or wired
here, stays out of IR lowering and stays out of the default build. Shipped
cart bytes and goldens are unchanged.

## What it does

`compiler/src/opt/q32_storage.rs` plans narrow integer storage for Q32.32 raw
values in a `lila_ssa::Module`:

- For every Q32.32 SSA register, it computes an inclusive raw-value range
  (`[lo, hi]` in signed i64 units) from constants, saturating add/sub, RNE
  mul/div, Phi joins, global/field loads, and conservative rules for unknown
  operations.
- For every Q32.32 global or field storage slot (`tf_types[tf] == Q32_32`), it
  joins the initial range (raw zero when omitted) with every store value and
  with values read back through loads, to a monotone fixpoint.
- It chooses the narrowest standard signed/unsigned integer width among
  **8, 16, 32 and 64 bits** that holds the whole range. Nonnegative ranges use
  unsigned storage when it is the same or narrower; negative ranges use signed
  storage. Width is chosen from the proven range, never from a single sample.
- A value fits a width when the simulated store/load round trip
  `StorageWidth::pack` returns the same raw i64: truncate to the width and
  zero-extend unsigned or sign-extend signed. A narrower width is never
  selected if an endpoint does not fit.

### Range rules and widening

- **Add/sub**: i128 interval arithmetic; any result outside i64 widens to the
  full signed i64 range (`[i64::MIN, i64::MAX]`), safe for both wrapping and
  saturating engines.
- **Mul**: Q32.32 RNE multiply `round_RNE(a*b / 2^32)`, saturating. Point
  intervals use the exact reference; general intervals use the four product
  corners with one raw unit of RNE margin and widen to full on overflow.
- **Div**: Q32.32 RNE divide `round_RNE((a<<32)/b)`, `b == 0` returns 0,
  saturating. Any divisor interval that contains zero widens to full; other
  intervals use the four quotient corners with one raw unit of RNE margin and
  widen to full on overflow.
- **Unknown ops** (`And/Or/Xor/Mod/Shl/Shr`), Q32.32 casts from other types,
  and Q32.32 call/builtin/native/drawq results widen to full.
- **Calls**: any `Call`, `Builtin`, `Native` or `DrawQ` in the module can
  modify storage indirectly, so every Q32.32 storage slot in that module is
  widened to full. There is no interprocedural store summary.
- **Feedback / unresolved cycles**: a storage slot fed by load-add-store (or
  any unresolved cyclic range) grows until the 128-iteration cap and is then
  widened to full; `Plan.converged = false` reports that.
- **Params**: Q32.32 function parameters start at full range and stay 64-bit.
- **Storage default**: storage slots start at raw zero unless the caller passes
  an explicit initial range to `plan_module_with_initial`. An explicit range
  outside zero can both narrow or widen the plan.

This is planning only: no `.libyte`, field layout, codegen, AOT or runtime
packing is emitted or changed.

## Exactness results (clean probe)

`compiler/examples/e10_3b_probe.rs` is built with
`cargo build --release --example e10_3b_probe` by
`scripts/test_e10_3b.sh`.

- **Fixed cases**: 4 modules (constants/arithmetic/stores/field store,
  diamond Phi, call clobber, storage feedback), **65 checks, 0 mismatches**.
  Includes raw 0/200/-100/-129/65535/65536/0x80000000/0x100000000/i64 extremes,
  an explicit initial range override, and a non-converged feedback module.
- **Random seeded sweeps**: seed `0xe103b5eed0001`,
  **65,536** random ranges (minimal width + endpoint round trip),
  **65,536** random interval-op cases (16 exact reference samples each across
  add/sub/mul/div), **256** random modules x **64** slots = **16,384** planned
  slots. Total **147,456 checks, 0 mismatches**.
- **Exhaustive small-width cases**: all **65,536** signed-16 raw values
  (`-32768..=32767`), all **65,536** unsigned-16 raw values (`0..=65535`), all
  **32,896** signed-8 intervals, all **32,896** unsigned-8 intervals. Width
  minimality and round-trip exactness checked; **196,864 checks, 0
  mismatches**.
- **Total probe exactness checks**: 344,385, 0 mismatches. Clean probe prints
  `E10.3B_OK` and exits 0.

## Size and speed effect (measured, honest)

- **Synthetic plan**: a 64-slot module storing raw values 0..199 in unsigned
  8-bit slots plans **512 bytes before -> 64 bytes after, 448 bytes saved**
  (8x smaller storage on that synthetic module). This is a plan-level result,
  not a shipped cart measurement.
- **Planner wall-clock**: 512 slots / 1,024 instructions, 21 runs in the
  release probe on this shared VM. Clean gate run: median **274,450 ns**
  (0.274 ms), min 265,282 ns, max 4,352,759 ns; earlier clean probe runs gave
  medians 190,160-274,450 ns (min ~180,000 ns). The VM is noisy and outliers
  are much larger than the median. This is compile-time cost only.
- **Real shipped effect: no gain.** The pass is not called by `lib.rs`,
  codegen, AOT, VM or the default build, so the shipped `.libyte` size delta is
  **0 bytes**, golden hashes have **zero drift**, and engine runtime speed is
  **unchanged** (no runtime code was emitted or changed). No runtime speedup
  or shipped size saving is claimed. Wiring it into real Q32.32 field storage
  needs a later slice with schema/codegen/runtime packing and its own gates.

## Gate and sabotage

`scripts/test_e10_3b.sh` clean run: **PASS=5 FAIL=0**. It builds the release
probe, checks the default path has no `q32_storage` or `q32_fast` reference,
runs the probe, and asserts the exact count lines, the size line and the
measured speed line format.

`--sabotage` plants two planner faults and requires both to land, produce
mismatches, and make the probe exit non-zero:

- `bad-width`: picks one standard width narrower than the proven range
  (16->8, 32->16, 64->32; 8 stays 8). **202,988 mismatches, rc=1, landed.**
- `bad-pack`: zero-extends signed narrow stores instead of sign-extending.
  **88,411 mismatches, rc=1, landed.**

The sabotage gate then exits non-zero (1). Clean gate exits 0.

## Battery on `agent/E10.3b`

- `cargo test --release` (from `compiler/`): 474 lib passed, 195 bin passed,
  2 ignored, 0 failed. A private `TMPDIR` was used because stale `/tmp` test
  folders belong to another worktree and returned permission denied.
- `test_state_gate.sh`: 90/90 hashes, 9/9 snapshots.
- `test_fp_rules.sh`: PASS.
- `render_gate.sh --strict`: ALL GREEN 26/26 (generated tracked render files
  restored afterward).
- `freeze_goldens.sh --check`: 124 files verified, zero drift.
- `test_export.sh --checks-only`: PASS=34 FAIL=0.
- `test_e10_3b.sh`: PASS=5 FAIL=0; `--sabotage` both legs caught, rc=1.
- `test_vdg_gate.sh`: PASS=21 FAIL=1, only the known stale Turbo Rush report
  pin (`FAIL: Turbo Rush VDG report values wrong`), untouched.

## What was tried / decisions

- Chose standard integer widths 8/16/32/64 bits with signed/unsigned selection
  instead of arbitrary bit counts; this matches real integer storage widths
  and keeps minimality simple to state and test.
- Chose conservative widening for any call-like instruction and for storage
  feedback that cannot settle. Both make the analysis sound without an
  interprocedural summary and are tested by fixed cases.
- No approach hit three failures. One first probe expectation forgot that a
  storage slot joins its zero initial range (`[-129, 0]`, not `[-129, -100]`);
  the planner was correct and the test expectation was fixed before commit.
- Stopped at planning library + probe + gate like E10.3a; did not wire the
  pass into default codegen or change any golden/schema bytes.

## Not covered

- No actual codegen, `.libyte` field layout, AOT or runtime pack/unpack
  emission; no end-to-end cart uses this planner yet.
- No interprocedural analysis; any call-like op widens all Q32.32 slots.
- No bit-packed field layout emission; widths are the four standard integer
  widths, not arbitrary bit counts.
- No non-zero default storage unless the caller supplies the initial range.
- No ARM64/Wasm execution (planner is compiler-side Rust only), no full
  64-bit exhaustive domain (only the stated reduced exhaustive small-width
  cases plus random seeded sweeps).
