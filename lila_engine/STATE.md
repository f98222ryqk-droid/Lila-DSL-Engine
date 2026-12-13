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
