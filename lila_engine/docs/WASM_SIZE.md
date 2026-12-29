# WASM_SIZE — Lane A slice O1 (AOT glreal Wasm profile + dead-strip)

All byte numbers below are measured on files built or parsed in this slice
(Python Wasm section/name parser over the unstripped `linked.wasm`, and
`stat`/`sha256sum` over the stripped output). No number is estimated.

## What was measured and why there are two "before" numbers

There are two different artifacts in the tree:

| Artifact | Bytes | Cart inside | Notes |
|---|---:|---|---|
| Committed/old prebuilt `web/lila_domjs_glreal.wasm` | 14,212,595 | old `turbo_rush_html.libyte` `0c6058ae…`, 543,941 B | Built before F4/F6b compiler/ABI changes; section profile: type 855, import 22, function 1247, table 7, memory 4, global 9, export 10,331, element 406, code 13,801,019 (cart `lila_fn_*` 12,684,144 B, engine 1,108,816 B), data 398,658, no custom sections (stripped). |
| Fresh pre-O1 rebuild on current main (`aot glreal` built from source) | **6,740,292** | fresh `game.libyte` `bd35491a…`, 540,906 B | Actual before-O1 baseline for this slice. Current `lilac` cannot reproduce the old 14.2 MB artifact: the old cart is stale (see Sanad notes) and current AOT C output is much smaller after F4's 64-bit cell ABI / F6b compiler changes. |

The prebuilt 14.2 MB module is **not** a reproducible current-main build, so
the O1 ceiling is locked against the fresh pre-O1 build (6,740,292 B) and
the old 14.2 MB number is kept for reference only.

## Section profile (fresh builds, stripped final Wasm)

| Section | Pre-O1 fresh (B) | Post-O1 (B) | Delta (B) |
|---|---:|---:|---:|
| type (1) | 915 | 685 | -230 |
| import (2) | 22 | 22 | 0 |
| function (3) | 1,371 | 1,024 | -347 |
| table (4) | 7 | 7 | 0 |
| memory (5) | 4 | 4 | 0 |
| global (6) | 9 | 9 | 0 |
| export (7) | 11,782 | 5,995 | -5,787 |
| element (9) | 406 | 404 | -2 |
| code (10) | 6,316,625 | 6,079,358 | -237,267 |
| data (11) | 409,114 | 399,478 | -9,636 |
| custom sections | 0 | 0 | 0 |
| **File total** | **6,740,292** | **6,487,023** | **-253,269** |

The unstripped `linked.wasm` includes the name section; the final build
strips every custom section (`.debug_*`, `name`, `producers`,
`target_features`): 5,016,830 B removed in the post-O1 build. Function bodies
in the final code section: 1,369 funcs / 6,314,214 B pre-O1; 1,022 funcs /
6,077,429 B post-O1. Exported functions: 589 pre-O1 (plus `memory`) -> 264
post-O1 (plus `memory`).

## Per-subsystem shares and measured savings

Measured from the unstripped `linked.wasm` name/code sections. Module sizes
include compiler inlining and layout effects, so they are the **measured
attribution**, not independent additive bytes; the only locked total is the
final file delta (-253,269 B).

| Module / finding | Pre-O1 code (B, funcs) | Post-O1 code (B, funcs) | Saved (B) |
|---|---:|---:|---:|
| `lila_aot_bridge` (export glue) | 64,696 (324) | 19,640 (23) | **45,056** |
| `phys3d` | 61,558 (18) | 1,073 (1) | **60,485** |
| `turbo_boot` (only reachable through `render3d` path) | 58,905 (5) | 0 (0) | **58,905** |
| `render3d` | 27,981 (15) | 0 (0) | **27,981** |
| `vm` | 124,839 (8) | 110,486 (9) | 14,353 |
| `wasm` | 51,992 (215) | 37,708 (217) | 14,284 |
| `ddmath` | 7,319 (6) | 0 (0) | **7,319** |
| `texatlas` | 8,225 (4) | 3,551 (2) | 4,674 |
| `engine` | 34,323 (10) | 31,119 (9) | 3,204 |
| `texraster` | 525 (1) | 0 (0) | 525 |
| `turbo_rush_render` | 474 (1) | 0 (0) | 474 |
| `render` | 15,286 (7) | 15,147 (6) | 139 |
| `out_arena` | 1,796 (5) | 1,739 (4) | 57 |
| `timetravel` | 3,180 (2) | 3,176 (2) | 4 |
| `entity` | 6,390 (18) | 6,387 (18) | 3 |
| `spatial` (layout grew) | 15,048 (2) | 15,724 (2) | -676 |
| `wasm_domjs` (layout grew) | 4,880 (22) | 4,882 (23) | -2 |
| **Engine code total** | **1,214,461** | **977,676** | **-236,785** |
| AOT cart (`lila_fn_*`, unchanged) | 5,099,753 (317) | 5,099,753 (317) | 0 |

Subsystems requested in the brief that are **absent (0 B)** in the fresh
pre-O1 build as well as post-O1, so they are worth 0 saved bytes here:
Vorbis, Opus/celt, NavMesh, particles, Lua, skeletal animation, glTF mesh.
They are already not pulled by the web_js/glreal profile. No unused
MATH_EXT/F2 kernel was found to strip: the `fmath64_*` kernels remain linked
because the cart/runtime need f64 trig/abs (the cart's C objects import
`lila_f64_cos`, `lila_f64_sin`, `lila_f64_abs`); the `F2_KERNELS` and
`DD_KERNELS` switches were left intact.

## What changed

1. **AOT C backend blocker fix (`compiler/src/opt/cbackend.rs`)** — needed
   to build the fresh AOT Wasm at all on current main. The `MATH_EXT` /
   `f64_snip` / `i64_snip` C statement snippets declared a local `a` (and
   `b`) in the same brace block as the opcode's `const int32_t a = <subop>;`
   declaration, which clang rejects (`redefinition of 'a' with a different
   type`). Locals were renamed to `x`/`y`; generated C semantics are
   unchanged. This file was added to the O1 lock row before editing.
2. **Fresh cart identity (`scripts/wasm_aot_build.py`)** — the AOT script
   embeds identity metadata for the `.libyte` that `lilac aot` just
   generated instead of requiring the committed cart; it prints a note when
   the committed `turbo_rush_html.libyte` differs. Cache keys now hash all
   `runtime/src/*.zig|*.c|*.h` as well as the existing inputs, so runtime
   dead-strip changes invalidate the cache. Added `--cart-out` (and a cached
   `game.libyte`) so the gate can run the exact embedded cart. The AOT glreal
   profile appends `AOT_WASM_MIN_BRIDGE=true`, `PHYS3D=false`,
   `RENDER3D=false` to the generated `engine_config.zig` (restored on exit);
   `scripts/engine_profiles.sh` and the default `engine_config.zig` are
   untouched.
3. **Bridge glue dead-strip / dedupe (`runtime/src/lila_aot_bridge.zig`)** —
   the 336 `export fn` declarations became `pub fn ... callconv(.c)` plus
   one explicit export table. Normal builds export all 336 names through the
   table (unchanged surface); when `AOT_WASM_MIN_BRIDGE` is true, only the 14
   symbols the cart C objects actually import stay exported
   (`lila_aot_table_len`, `lila_call_fn`, `lila_f64_abs`, `lila_f64_cos`,
   `lila_f64_sin`, `lila_global_read`, `lila_global_write`,
   `lila_interpreter_step`, `lila_ld_garr`, `lila_ld_garr64`,
   `lila_pool_ptr`, `lila_run_interpreted`, `lila_st_garr`,
   `lila_st_garr64`; 11 are in this file, 3 live in the AOT/global glue).
   The profile flag is read with `@hasDecl` fallback so normal builds need no
   new config constant. Profile inspection found no duplicate function
   bodies to merge: the real saving is removing the 325 unreachable export
   roots and their exclusive helpers (45,056 B in the bridge module plus
   follow-on dead code), i.e. the bridge glue is now one explicit table with
   the minimal set for the linked cart.
4. **3D physics dead-strip (`PHYS3D`, default true)** — the VM's physics
   opcodes call `lila_phys_*` bridge helpers. Each physics bridge helper now
   starts with `if (comptime !PHYS3D) unreachable;`; `engine.zig`'s
   `phys3d.reset()` calls are comptime-gated with the same fallback-true
   check. In the AOT glreal profile (`PHYS3D=false`) `--gc-sections` drops
   `phys3d` down to one 1,073 B function still needed for timetravel
   hash/snapshot state; normal builds and the standard web_js/DD legs keep
   `PHYS3D=true`.
5. **3D draw dead-strip (`RENDER3D`, default true)** — all 17 public
   `render3d.zig` entry points are comptime-gated (`RENDER3D=false` in the
   AOT glreal profile); this drops `render3d` and `turbo_boot` (and
   `texatlas`/`texraster` pieces only reachable through it). Normal builds
   keep `RENDER3D=true`; the Turbo Rush browser-JS cart never executes the
   3D opcode family, and parity below confirms identical state chains.

Normal builds still carry all subsystems and all bridge exports; the strips
apply only to the single-cart AOT glreal Wasm build.

## Gate and parity proof (`scripts/test_O1_wasm_size.sh`)

Normal run: `O1_WASM_SIZE_GATE aot_bytes=6487023 ceiling=6487023
pre_o1=6740292 old_committed=14212595 PASS=11 FAIL=0`,
`O1_WASM_SIZE_GATE_OK`. Measured results:

- AOT glreal Wasm: **6,487,023 B**, sha256 `fa381c484ef0820c…`, <= locked
  ceiling **6,487,023 B**; saves **253,269 B** vs fresh pre-O1
  (6,740,292 B) and 7,725,572 B vs the old 14,212,595 B artifact.
- Structure: 0 custom-section bytes; `env.lila_gl_bridge` import present;
  `lila_js_glreal_set`, `lila_init`, `lila_frame`, `lila_state_hash`,
  `lila_f64_cos`, `lila_call_fn`, `lila_run_interpreted` present; 265 total
  exports (was 590); `lila_phys_step`, `lila_phys_reset`, `lila_mesh_tile`
  absent.
- **AOT vs standard web_js Wasm parity** (fresh Turbo Rush cart, full
  every-frame hash chain compared):
  - idle, 60 frames: both `0x0F7B4384B35A5CC7` (frame 30
    `0x225A0A63666D5A8C`, matching the earlier fresh-cart measurement);
  - deterministic 60-frame input movie, 60 frames: both
    `0x78DF36593C433925`;
  - every frame's hash file compared byte-for-byte (`cmp`), identical.
- **F6b oracle** (100,014 cases) on a fresh `DD_KERNELS=true` `wasm.zig`
  build: ABI state hash `0x0955DE10843CDB84`, equal to the pinned native VM
  hash. `DD_KERNELS` legs both build/run: standard off build 1,182,641 B;
  wasm.zig on build 1,187,781 B (delta +5,140 B).
- **V1 `.libyte` e2e** (existing `test_wasm_libyte_e2e.sh`, unchanged): 12
  fresh demo carts x native / Node / Chromium, 30 frames, `V1_GATE
  carts=12 mismatches=0 PASS=4 FAIL=0`.
- **Earlier-slice state hashes**: `test_state_gate.sh`:
  `PASS: 90 hashes match the golden`, `PASS: 9 snapshot hashes match the
  golden`.
- `--sabotage`: an over-ceiling wasm (6,487,024 B) and a wrong ceiling
  (6,487,022 B) are both rejected by the same `check_ceiling` predicate;
  prints `O1 SABOTAGE landed` / `O1 SABOTAGE PROVEN` and exits rc=1.

The V1 Chromium leg needs the Playwright shared-library environment; the gate
sources `$HOME/.lila_browser_env` before running V1 (and `preflight_playwright.sh`
installs Playwright/Chromium/libs into the worktree's `build/playwright` when
they are absent). `LILA_GATE_TMP` can redirect the gate's temp directory.

Full battery also run before accept: `cargo test --release` (461 lib + 195
bin, 2 ignored), `test_state_gate.sh`, `test_fp_rules.sh`, `render_gate.sh
--strict`, `freeze_goldens.sh --check`, plus this gate and `--sabotage`.

## Honest benefit and what was not verified

- The measured file saving is 253,269 B (3.76% of the 6,740,292 B fresh
  pre-O1 build; 1.78% of the old 14.2 MB artifact). The 5,099,753 B AOT cart
  code (317 `lila_fn_*` functions) is unchanged; this slice only strips
  engine/bridge subsystems not reachable from the one linked cart.
- **Not verified**: ARM64 execution; real GPU/WebGL pixel parity (the AOT
  module was tested in Node against the standard Wasm build, not in a real
  browser WebGL context); any timing/speed claim (no benchmark was run, and
  none is made); snapshots taken from the AOT glreal module itself (state
  gate snapshots are native; V1 Chromium runs the standard Wasm build).
- The AOT glreal profile's `PHYS3D=false` / `RENDER3D=false` rely on the
  linked Turbo Rush cart not executing those opcode families; they stay
  enabled (`true`) in every normal profile/build. Any future AOT cart that
  uses physics or 3D draw must not use those overrides (or must add its
  imported bridge symbols to `AOT_WASM_BRIDGE_KEEP`).

## Sanad notes / follow-ups

- **Stale committed Turbo Rush cart**: `turbo_rush/turbo_rush_html.libyte`
  (`0c6058ae…`, 543,941 B, pre-F4) can no longer be rebuilt by current
  `lilac`; fresh output is 540,906 B, sha256 `bd35491af40e56d2…`
  (`build_transpiled_turbo.sh --check` reports MISMATCH). The old cart
  crashes current runtime (`old_rc=134`), while the fresh cart runs (frame-30
  idle hash `0x225A0A63666D5A8C`). Old gates `test_turbo_diff_fuzz.sh` and
  `browser_pages.mjs` pin the old cart sha; per the zero-drift rule they were
  not edited. The AOT build now embeds the fresh cart identity. Sanad should
  refresh the committed cart and those pins (or confirm the stale carts are
  expected to be retired).
- **AOT C snippet bug on current main**: `cbackend.rs` emitted a duplicate
  `a` declaration for MATH_EXT/f64/i64 snippets; fresh AOT glreal could not
  compile until fixed. The fix is minimal local-variable renaming and was
  added to the O1 lock row (`6776db1`) before editing.
- The old `web/lila_domjs_glreal.wasm` prebuilt (14.2 MB, gitignored) is
  stale; no tracked `.wasm` or golden was changed by this slice.
