# WORKLOG — overnight job (started 2026-12-13, ~03:50 CST)

Owner: Buffy (autonomous). Sanad is asleep until ~07:30 CST.

Rules for this job: one job at a time, no questions, conservative choice when a
fact is unknown, every milestone gated, local commits only, never push.

## Step 0 — baseline (no code change)

### Toolchain
- The zip ships **no Zig**. Downloaded Zig **0.16.0** (the scripts' expected
  version) to `~/.local/zig/zig` from ziglang.org. `zig version` → `0.16.0`.
- `~/.local` is outside the checkout: a restored checkpoint may lose it.
  Reinstall command:
  `curl -sSL https://ziglang.org/download/0.16.0/zig-x86_64-linux-0.16.0.tar.xz | tar -xJ -C /tmp && mv /tmp/zig-x86_64-linux-0.16.0 ~/.local/zig`
- Rust: `cargo` from `$HOME/.cargo/bin` (release build already present).

### Gate baseline (exact numbers)

| gate | result | numbers |
|---|---|---|
| `cargo test --release --lib` | **PASS** | 366 passed, 0 failed, 1 ignored |
| `cargo test --release --bin lilac` | **PASS** | 195 passed, 0 failed, 2 ignored |
| `bash scripts/build_engine.sh --test` | **FAIL (cannot run: suites absent)** | 39 suite headers, **0** `runtime/src/test_*.zig` files exist; every `zig test` says `file_hash FileNotFound`; the `wasm` suite also embeds `test_v23_fixture.libyte`, missing → `src/wasm.zig:1241 error: unable to open 'test_v23_fixture.libyte'` |
| `bash scripts/run_diff.sh --all` | **FAIL (cannot run: source absent)** | `runtime/src/aot_all.zig` is missing → `BRIDGE BUILD FAILED` before any cart |
| `bash scripts/test_front_ts.sh` | **PASS** | 8 examples, 1 atan2 wiring, 6 rejections, 1 warning |
| `bash scripts/test_auto_render.sh` | **PASS** | 19 checks |
| `bash scripts/render_gate.sh` | **FAIL at step 4/5** | steps 0–3 pass (spec regeneration byte-identical, zero-bytes proof, kind-combo smoke); `src/test_render_gen.zig` missing → `FileNotFound` |

Closest real gate used in its place for runtime changes:
`bash scripts/build_engine.sh` — the **wasm (ReleaseSmall) and native runner
(ReleaseSafe) compiles succeed**; the script then fails only at
`zig run src/map_print.zig` (file missing). I treat "both compiles succeed" as
the runtime compile gate and record the missing `map_print.zig` step.

Known ignored tests (pre-existing, from the compiler rounds):
- lib: 1 ignored (`synth::tests::multi_skin_selection_cartridges_both_rigs`,
  fixture `demo/forge_multirig/multirig.bin` absent — out of scope per rule 6).
- bin: 2 ignored (`mesh_import_two_doors_bake_identical_bytes`,
  `mesh_name_selector_lands_identical_bytes` — `pyr.bin` absent).

### What the zip does and does not contain
- Present: 38 runtime sources, 65 demo `.lila` carts, the full compiler.
- Absent: **every** `runtime/src/test_*.zig`, `runtime/src/aot_all.zig`,
  `runtime/src/map_print.zig`, `test_v23_fixture.libyte`, `pyr.bin`,
  `multirig.bin`.
- Consequence: the engine test gate, the AOT differential gate and the render
  gate's actual test step **cannot run in this checkout**. Any runtime change
  can only be proven to *compile* (wasm + runner) and by new standalone
  `zig test` files I add myself.

### Conservative choice (rule 1)
Because the hash/snapshot equality rule for Phase 1 cannot be proven without
the engine suites, I do **not** rewrite the memory map blind. Phase 1 proceeds
as the additive, comptime-pinned `LayoutTable` step (see below); the invasive
SimArena/OutArena split is deferred until a verification harness exists.

## Phase 1 — Typed linear arenas (in progress)

### Milestone 1a — `runtime/src/layout.zig` (LayoutTable, additive) — GREEN
- New module: `LayoutTable` with the exact regions of the current map,
  `legacyDefault()` built from `core.zig`'s comptime constants, `schemaSig()`
  (FNV-1a 64 over the capacities, the ABI-5 check the hotSwap guard will use)
  and `fits()`.
- A `comptime` block pins every field to the current constant; if the map
  moves, the build fails. **No engine code consumes it yet** — the loader and
  `lila_init` wiring is the next step, and it must land with the missing
  suites restored.
- New standalone suite `runtime/src/test_layout.zig` and its gate
  `scripts/test_layout.sh`.
- Gate results:
  - `bash scripts/test_layout.sh` → **PASS, 5 tests** (map parity, no
    overlap/fit, sig determinism, sig capacity-sensitivity, sig pinned to
    `0x334E_ABCE_E1CD_99C2`).
  - `bash scripts/build_engine.sh` → wasm (ReleaseSmall) + native runner
    (ReleaseSafe) **compile**; then the known missing-`map_print.zig` step
    fails (unchanged from baseline).
  - Compiler counts unchanged (no compiler edit): 366 / 195.

### Deferred (with reasons)
1. **Runtime LayoutTable in `lila_init` / loader** — needs the loader's
   capacity fields and a byte-identity proof that only the engine suites can
   give. Next step after the suites are restored.
2. **Bump-carve SimArena + 4 KB dirty pages** — the hashed region order is
   NOT the declaration order (CODE sits between cold planes and GARR), so
   carving it needs the test matrix to prove `stateHash` and snapshot bytes
   are unchanged. Cannot be proven here.
3. **OutArena (CODE/EXTRA/STREAM/overlays/trace rings/TBL1)** — same reason;
   moving STREAM alone changes hash inputs (`wasm.zig:447` says the 3D stream
   is hashed).
4. **wasm `@wasmMemoryGrow` sizing** — untestable without a runner harness.
5. **hotSwap schema_sig guard** — `engine.hotSwap` already saves/restores
   `schema_sig`; an ABI-5 check needs the loader's sig definition and a test.
