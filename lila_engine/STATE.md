# STATE — overnight job

Last updated: 2026-12-13 ~04:20 CST (Phase 1 milestone 1a green)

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
| 1. Runtime LayoutTable | **partial, green**: `runtime/src/layout.zig` exists with `legacyDefault()` pinned by comptime to the current map, `schemaSig()`, `fits()`. Not yet used by `lila_init`/loader. Gate: `scripts/test_layout.sh` → PASS, 5 tests. |
| 2. SimArena + dirty pages | **deferred** — cannot prove hash/snapshot byte-identity without the engine suites. |
| 3. OutArena | **deferred** — same reason; STREAM is a hash input. |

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
- `scripts/test_layout.sh`: PASS, 5 tests (new; standalone because the
  engine suites are absent).

## Next
1. Restore or reconstruct the engine suites (`test_map` first) — without them
   no Phase 1 layout change can be accepted.
2. Wire `LayoutTable` into `loader.load` + `engine.init` as read-only metadata.
3. Only then: SimArena carve + dirty pages, OutArena, wasm grow.
