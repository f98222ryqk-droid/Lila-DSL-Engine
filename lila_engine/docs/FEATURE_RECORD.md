# Lila Engine — Complete Feature Record

*As of 2026-12-29 · Freebuff*

This document lists every feature that was added to **Lila-DSL-Engine** from the first day of the work record through the native float programme (F1 to F5a). It is written for one reader: Sanad Issa. It pulls together four sources:

1. Every file in `lila_engine/docs/` (46 documents, about 1.13 MB of text).
2. `STATE.md` (507 KB of dated run entries), `WORKLOG.md` (173 KB) and `CHANGELOG.md` (46 KB).
3. The gates in `lila_engine/scripts/` (161 shell scripts, 271 files in total).
4. The work plans and run reports kept in this thread, plus the measurements reported by the coding chat.

The document has a plain rule: **no number is invented.** Each number here was printed by a gate, a benchmark or a commit report. Where something was not verified, the text says so.

The repository holds 184 Zig source files in `runtime/src/`, 38 Rust files in `compiler/src/`, 273 opcodes, 49 `math_ext` rows and 15 `dd_math` rows in `spec/render_spec.toml`, and 124 demo `.lila` programs in `demo/`. The current `main` head at the time of writing is `94d5c2d` ("Reconcile F5a Job 2: revert native f32 DF kernels, record negative result").

---

## 1. The engine at a glance

Lila-DSL-Engine is two things in one source tree:

- **LILA**, a small deterministic language of declarations and functions, compiled to bytecode carts (`.libyte`).
- **Mosaic**, the runtime that executes a cart: a bytecode VM, a software/GPU renderer, physics, audio, UI, text, assets and a host ABI.

The pipeline is simple to state:

```
LILA source (.lila)   declarations + fns
        |
        v
compiler/ (Rust)      front end -> LILA-SSA -> lowering -> .libyte bytecode
        |
        v
runtime/  (Zig)       VM + Mosaic graphics + physics + audio + UI, native + Wasm
```

Three front ends feed the compiler beyond `.lila` itself: a TypeScript/JavaScript transpiler, a Lua 5.4 subset, and a C# subset. Every front end lands in the same LILA-SSA form, so the same optimizer, verifier and back ends apply to all of them.

The runtime has four back ends of the same program:

- the Zig bytecode VM (`runtime/src/vm.zig`),
- C ahead-of-time code (`compiler/src/cbackend.rs`),
- LLVM ahead-of-time code (`compiler/src/llvm_backend.rs`),
- a native Wasm AOT build and a Wasm VM surface.

The central promise of the engine is **bit-exact determinism across all of them**. State hashes, snapshots, rendered pixels and audio samples must match on the VM, the C AOT build, the LLVM AOT build and the Wasm build. The golden set that pins this has 124 files, 90 state hashes and 9 snapshots. Every slice in the record had to leave those goldens unchanged.

---

## 2. How to read the rest of this record

Part I covers the language, the front ends, the SSA form and the optimizer.
Part II covers the runtime, the ABI, the numeric programme and memory.
Part III covers Mosaic, the renderer, lighting, textures, text and the browser gate.
Part IV covers the gameplay systems: physics, scenes, input, UI, animation, audio, assets and netcode.
Part V covers the tools and the proof machinery, including the Turbo Rush parity pipeline and the full gate inventory.
Part VI is the evidence base: the outline of every doc file, the full CHANGELOG, the full WORKLOG, the dated run index of STATE.md and the commit list.

If you want one line per feature, read the numbered feature items in Parts I to V. If you want the raw record with every hash and gate count, read the appendices.

---

# Part I — Language, front ends, SSA and optimizer

## 1.1 The LILA language (v1 to v23 and later rounds)

`docs/LANGUAGE.md` is 118 KB and is the reference. The language is built in declared versions, each pinned by tests:

- **Core (v1 to v10)**: declarations, `#Atoms`, entities and globals, functions, statements, engine services, expressions, sprites, audio calls and animation curves. Types include `f32`, `i32`, `fixed` (Q24.8), `ang`, `bool`, tables and arrays.
- **v11/v12**: arrays, 3D math (`vec3`, `mat4`, quaternion use), indexed meshes. The 3D math library is a source-visible layer over the scalar types.
- **v16**: the cinematic fidelity knobs: the named quality switches that select shading paths.
- **v17**: the expression-language pass: a fuller set of operators and pure functions usable in render manifests and styles.
- **v20**: the C#/C++ parity pass: the language surface needed so the C# front end can lower to the same SSA with the same semantics, including how classes and module state map.
- **v21**: the engine-fundamentals round.
- **v22**: the deterministic-collections round: fixed-capacity collections with no allocator and no hidden state.
- **v36 to v45**: the WebGL2 web tier, the atlas and instance-feed surface, the gamma blend, the per-blend dither on the legacy GL path, the textured pass joining the single pixel walk, the dusk/vignette post pass, the atlas texel-alpha class, the palette-alpha PGX class, PGX sprites as geometry, and the knob states over the textured composite. These are recorded in `LANGUAGE.md` with their blend equations and proofs.
- **v92 6.3/6.4**: the `parent:` clause of the scene tree.
- **`dd` values** (2026-12-28, F3): double-double literals (`dd` suffix), `+ - * /`, `sqrt`, unary minus, comparisons, mixed promotion where `dd` wins over `f64`, `f32`, `i64` and `fixed`, a `dd(x)` cast, and `print(dd)` that prints 31 significant digits.

Determinism is part of the language, not an add-on: the source has no hidden clock, no hidden randomness, no allocator and no unordered iteration. Every feature added later keeps that rule.

## 1.2 Front ends

**TypeScript / JavaScript transpiler** (`docs/FRONTENDS.md`, 51 KB). It lowers real JS/TS code to LILA-SSA. Its rules are written as the four Universal Mapping Laws. It supports classes, module state and arrays (v85), a native error diagnostic format with file, line and column, `--emit-lila` as a debugging view of what it produced, and a render-world spec so one source can produce a WebGL call stream from any input language. Two real transpiled games were built on it, and the Turbo Rush transpiler path is described in Part V.

**Lua 5.4 subset** (Slices 15a to 15f). It has its own value model: dynamic Lua values are SSA pairs `(tag: I32, payload: raw f32 bits)` with tags for nil, number, boolean, table handle, string pool index and function. It supports interned string literals in a compile-time pool, tables with array and hash parts, named runtime errors (`E_LUA_RUNTIME_INDEX_NIL`, `E_LUA_RUNTIME_INDEX_NON_TABLE`, `E_LUA_UNSUPPORTED_DYNAMIC_STRING`), errors and `pcall`, metatables with `__index` and `__newindex`, and coroutines. Known gaps are named in the docs: dynamic string building, `io` and `os`, and some standard library corners.

**C# front end** (Slice 15g). It lowers a C# subset to the same SSA and shares the same verifier and back ends. Parameters of untyped TypeScript now default to `number` (Slice 15g, commit `0ed99ca`); that change is still open for review.

**LSP server and VS Code extension** (Slice 15d): a plain-folder extension plus an LSP server. Known gaps are listed in the docs: nested symbols, cross-file definition, completion, hover and rename are not built yet.

**CLI**: `lilac` builds, checks, proves, exports and reports. `lilac export` (Slice 16) builds a one-command bundle for a target, with a manifest, templates and named errors. `docs/EXPORT.md` lists bundle sizes and what is not verified.

## 1.3 LILA-SSA and the verifier

Lila-SSA is the compiler's middle form. Its rules were set as hard constraints:

- Typed registers only. No untyped values in the IR.
- Strict IEEE-754 `f32` by default. `f64` appears only in transform and matrix accumulators, and is rounded back to `f32` at the WebGL boundary.
- `OP_FMA_F32` as the only fused operation. No implicit contraction.
- Fixed-point `Q32.32` and `Q24.8` used where the engine needs them.
- Generational `u32` handles for arena references, so a stale handle is detected instead of silently aliasing.
- A static verifier, `lila_ssa::verify`, with named error codes in the `E_SSA_*` family. No heuristic AST hacks: if the verifier rejects a program, the program is wrong or the front end emitted bad SSA.

The proof rule for every SSA change is three tiers: bit-exact differential comparison between the old and new lowering, a visual invariant for rendered output, and the golden state set. Slices are done one at a time, and no feature work continues while a gate fails.

## 1.4 The optimizer: OmniOpt, VDP and EGGCORE

**OmniOpt** (`docs/OMNIOPT.md`, 15 KB, plus `OPT_RENDER.md`, 76 KB) is the unified AST and SSA whole-program optimizer. Versions 2.62.1 to 2.62.5 were landed in this record:

- v2.62.1: the Σ-index family fires on `renderTileVecCore`.
- v2.62.2: perceptual lane, SIMD `.ll` frontend, engine-derived fixtures, `--soul-opt`.
- v2.62.3: `ggxSpec` unlocked, poison parity, the memory pass.
- v2.62.4: the memory and bandwidth pass.
- v2.62.5: zero-malloc hot loops and interned ops.

**VDP and EGGCORE** (Slices E2, E3, E9, E9b, E9c) are the equivalence checker. `omniopt-vdp` is now inside `lilac` (in-process). Slices:

- **E2**: in-process integer equivalence oracle (`omniopt-vdp` + EGGCORE) wired into `lilac`.
- **E3**: the oracle covers real integer code, with range widths and SSA rewrite pair records.
- **E9**: a frontend-agnostic VDG static translation validator. It does not trust the front end; it checks the lowered form against the source semantics. Three tiers, a coverage report, fixtures and sabotage legs.
- **E9b**: the runtime oracle `DifferentialHost`, three sabotage legs, and an audio WAV oracle.
- **E9c**: automatic input discovery, a coverage-guided fuzzer, a delta-minimizer, and mapping each found failure back to a VDG gap.

The scope is stated honestly in the docs: the checker proves **integer** equivalence. Float and graphics equivalence comes from the browser oracle and the pixel gates, not from VDP.

## 1.5 The four laws of synthesis

`docs/OPT_RENDER.md` starts with four laws that every synthesis feature obeys: synthesis may add information it can prove; it may not remove a value the source computed; it may not change rounding; and it may not depend on the host the cart runs on. Every OPT_RENDER stage below is checked against them.

---

# Part II — Runtime, ABI, numbers, memory

## 2.1 The cartridge and the loader

A cart is `.libyte`: a cold-data trailer plus bytecode plus tables, arrays and optional pools (for example the Lua string pool at array id 0). The loader checks version and section bounds. Wire versions moved during the record; an extended opcode makes a cart wire v20. The loader and VM are described in `docs/ENGINE_MAP.md` sections 3 and 4.

## 2.2 The opcodes

`spec/render_spec.toml` is the single source of truth for opcodes on every back end. Generated files come from `cargo build`; nobody hand-edits them, and generated WGSL must pass naga. Current count: 273 opcodes, 49 `math_ext` rows and 15 `dd_math` rows.

The one structural rule that shaped later work: opcode `0xFE` is a reserved two-byte escape prefix. Legacy opcodes `0x00` to `0xFD` stay untouched, so old carts keep their hashes.

Two extended spaces now sit under `0xFE`:

- **`MATH_EXT` at `0xFE11`**, sub-opcode in register `a`.
  - ids 0 to 14 (F1): f64 FMA, then f32 min/max/abs/floor/ceil/trunc/round, then the same seven for f64. `OP_FMA_F32` stays `0xE6`.
  - ids 15 to 48 (F2): 17 transcendentals (`sin`, `cos`, `tan`, `asin`, `acos`, `atan2`, `exp`, `exp2`, `log`, `log2`, `pow`, `hypot`, `fmod`, `cbrt`, `sinh`, `cosh`, `tanh`) in both f32 and f64, 34 rows in all.
- **`PUSH64` at `0xFE12`** (F4): push a 64-bit constant from the constant pool, stored as two adjacent pool `u32` words, low then high.
- **`dd_math` ids 49 to 63** (F3): 15 double-double operations from `DD_ADD` to `DD_PRINT`.

## 2.3 The native float programme (F1 to F5a)

This is the most recent body of work and has its own plan file, `plans/fp-native/plan.md`. The goal in Sanad's words was to use hardware f32 and f64, keep bit-identical results on x86-64, ARM64 and Wasm, replace libm transcendentals with bit-exact kernels, add double-double, widen the stack to 64 bits, and then do the same to the other operations.

**The shared rules of the programme**

- The FP control register is locked: FTZ = 0, DAZ = 0, round-to-nearest-even. On x86 that is MXCSR `0x1F80`; the host value is restored on return. The lock runs at `engine.frame()`, `lila_init()` and `lila_call_fn()`.
- No x87 80-bit maths, no `-ffast-math`, no implicit FMA contraction except `OP_FMA_F32` and `OP_FMA_F64`.
- Canonical NaN at every storage, hash and bitcast boundary: f32 `0x7FC00000`, f64 `0x7FF8000000000000`.
- Every slice ships one verified commit, fast-forwarded to `main`, with a WORKLOG entry and the full gate battery, plus its own gate with anti-vacuous sabotage legs. A sabotage leg is a deliberate corruption that is first proven to have landed, and then must make the gate fail.
- Golden hashes must not move.

**F1 — hardware floats and the `MATH_EXT` door** (commit `2c33814`, 2026-12-28)

`MATH_EXT` enters at `0xFE11`. The hardware path lives in `ffast.zig`, behind a `FP_NATIVE` switch. `softfloat.zig` was restored to duty as the oracle, so the hardware path is compared against the old software result on every run. `fpenv.zig` holds the MXCSR/FPCR lock. `canonF32` and `canonF64` sit at all boundaries. Measured: 4,000,000 comparisons with 0 mismatches. Three sabotage legs landed and failed: FTZ left on (133,131 mismatches), NaN not canonical (2,426), subtraction replaced by addition (60,125). Speed: `bench_f32` 1.33x, `bench_f64` 1.61x. Wasm 1,094,278 B on versus 1,105,774 B off.

**F2 — bit-exact transcendentals** (commit `fb9f18e`)

17 transcendentals in f32 and f64 as `MATH_EXT` ids 15 to 48, in `runtime/src/fmath64.zig` plus four files for trig, inverse trig, exp/log and misc. Kernels use only locked add, sub, mul and explicit FMA plus integer bit work: no `std.math`, no C libm. `fmath_fallback.zig` sits behind `F2_KERNELS` so the old path can be restored. New source builtins for the math functions, plus `demo/fmathex_probe.lila`, `demo/fmathex_sabotage_probe.lila`, `demo/bench_fmathex.lila` and `scripts/test_fmathex.sh` with four landed sabotage legs. The oracle is mpmath 1.4.1 at high precision. Result: VM == C AOT == LLVM AOT, 680,000 Wasm evaluations, 0 mismatches, goldens unchanged, Wasm +14,309 B. The first speed result was bad: 10.03x slower than `std.math`.

**F2a — speed and the four misses** (commit `513583e`)

The kernels were sped up with better range reduction and evaluation order, and the four rows that missed 0.5 ULP were fixed: f64 `asin` 0.499985, `acos` 0.499982, `atan2` 0.499849, `hypot` 0.499908. Final accuracy: all 34 rows at 0.5 ULP or better. Only those four rows changed bits (9,391 inputs, each exactly 1 ULP toward the exact value); the other 30 rows changed 0 bits. Speed became 189.3 ms against 74.4 ms for `std.math`, 2.54x (gate target at most 3x, fail bar above 4x). New gate `scripts/test_fmathex_speed.sh`. Wasm +44,974 B. Goldens 124 files with zero drift.

**F3 — double-double** (commit `7717449`)

`runtime/src/ddmath.zig` is a double-double core built only from locked f64 and `ffast.fmaRaw64`: no `std.math`, no `@mulAdd`, no 128-bit integer. It uses error-free transformations (TwoSum, TwoProd), canonical form, and implements add, sub, mul, div, sqrt, neg, abs, compare, conversions and 31-digit string input/output. 15 `dd_math` rows 49 to 63. Wired through the VM, C, LLVM and the bridge exports. Slot order is documented once in `vm.zig` with compile-time offset checks. Source support: `dd` literals, arithmetic, `sqrt`, unary minus, comparisons, mixed promotion with dd winning, `dd(x)` cast and `print(dd)`. `DD_KERNELS` defaults to false, so carts without dd link no dd code.

Proof: 20,000 inputs per operation for add, sub, mul, div and sqrt against mpmath at 110 digits, **0 mismatches**; every result matched the correctly rounded canonical pair. Worst relative error in dd ulps: add 0.250000, sub 0.250000, mul 0.249964, div 0.249980, sqrt 0.249961. 16 non-canonical inputs produced 0 non-canonical outputs. The cancellation proof is the one Sanad asked for: with x = 1e16, `dd_add(x, 1)` gives `(4341c37937e08000, 3ff0000000000000)`, printed as 1.000000000000000100000000000000e+16, and `dd_sub(x+1, x)` gives exactly 1.0 where plain f64 gives 0.0. Strings: 307 cases at 31 significant digits, round-trip stable. Backends: VM, C AOT and LLVM AOT agreed on 100,000 lines; the Wasm kernel surface ran 180,000 calls with 0 mismatches. Three sabotage legs landed and failed: dropped TwoProd compensation (3,000 mismatches), skipped normalization (1,810 non-canonical), `dd_add` routed to plain f64 (2 mismatches). Cost against plain f64: add 2.25x, mul 2.92x, div 5.64x, sqrt 7.37x. Wasm +10,701 B. Goldens: zero drift.

**F4 — the 64-bit cell stack (ABI v3)** (commit `ecde168`)

The stack cell, frame locals and `ret_val` became `u64`. `ret_hi` was removed. `Frame` is 264 bytes; `LilaState` is 12,568 bytes with fixed offsets for stack, `sp`, frames, `fp`, `pc` and `ret_val`. Compile-time size and offset asserts live in `vm.zig` and `lila_aot_bridge.zig`, and `lila_aot_runtime.h` declares the matching `uint64_t` fields. f64 and i64 now fit one wide cell, and a double-double pair fits two wide cells (high then low). `SEL_W` is 1 for scalar wide and 4 for vec4fixed. Memory, global, array and entity formats still use two 32-bit words. `PUSH64` was added at `0xFE12`. Any extended opcode now emits wire v20.

What was deleted, which is the point of the slice: the `__ret64` hidden array and its build-report channel, the `#hi_<name>` locals, `hi_arena` and hidden high tables, the `ret_arr`, `ret_slot` and `wide_baked` fields, and the old two-cell split code for f64, i64 and dd in the VM, C AOT and LLVM AOT. `__ret128` remains only for 4-lane vec4fixed. Double-double helpers now pop and push two wide cells directly, and the MINE trailer table is 4 x u64.

Gates: all green; a new `test_abi_v3.sh` passed 15 checks with VM, C AOT and LLVM AOT state hashes identical and four identical dd output lines, plus three corruption legs that landed and failed (i64 high half dropped, f64 bit 32 flipped, dd low cell dropped). Fresh Wasm SIMD build matched the tracked `web/lila.wasm` and `runtime/wasm.wasm` byte for byte (sha256 `d7cf1a8b...`), and `node scripts/wasm_abi_test.mjs` passed 241 checks. Wasm went down: dd off 1,173,527 B (6,268 B less than F3), dd on 1,179,572 B. Speed improved a little: i64 mix down 14.5%, dd add down 8.4%, dd div down 10.0%, dd mul down 5.0%, dd sqrt down 3.1%, with the adverse pairs listed honestly in the report. Zero golden drift.

**F5a — the honest negative result** (commit `aee3bcd`, reverted in `94d5c2d`)

Job 1 re-ran the five gates that had missed the final F4 tree. All five passed with no fix needed.

Job 2 tried native f32 kernels: 48-bit double-float arithmetic done inside f32. Accuracy was perfect: all 17 f32 rows at 0.5 ULP or better on 20,000 inputs, 0 changed bits. Speed did not improve. f32 sin cost 1.14x of the f64 route, cos 1.26x, exp 1.02x, log 1.06x, pow 1.38x. The gate's on/off ratio rose from 2.08x to 3.48x, above the 3x target, and Wasm grew by 50,802 B more. The premise was wrong: a 48-bit value computed in f32 needs more f32 operations than one hardware f64 evaluate and narrow. The kernels were reverted with a normal revert commit, and the full negative result was written into `WORKLOG.md` so it is not rebuilt blind.

**F5b and F5c, not started**

F5b will cover native fixed-point paths (Q32.32 and legacy Q24.8) and 64-bit integer multiply, divide and remainder. F5c will cover conversions (i64 to f64 to f32 with round-to-nearest-even) and the memory, global, array and entity two-word formats, if a golden-safe path exists.

**What the float programme did not verify**: ARM64 runtime execution of the FPCR lock (cross-build only), full engine Wasm execution of a `.libyte` cart in node or a browser (kernel surfaces and `wasm_abi_test.mjs` ran), `fmaDD` as a single-rounded binary64 FMA (it is defined as `add(mul(a,b),c)`), `fromString` correct rounding for arbitrary decimals, and dd values as function parameters or returns at source level.

## 2.4 Memory: the arenas

- **SimArena** holds simulation state in the hashed 2 MB image. Anything that changes gameplay goes here. Slices A and D of the structural run carved it completely.
- **OutArena** holds state that must stay out of the hash: UI layout and controls, transient data, streams and the spatial grid.
- **A structural rule from 2026-12-16**: code, extra data, streams, the spatial grid and transients must not live in the hashed 2 MB image. `0xFE` is reserved as the two-byte escape prefix.
- **Handles**: generational `u32` handles detect stale references.
- **Test harness**: Slice C of the structural run added the test and asset harness; Slice B added the `0xFE` escape.

## 2.5 Determinism, rollback, time travel and dev reload

- **Rollback** to step 60 is pinned by hash `0xFE2CEDB0389895A5`.
- **Time travel** (`docs/TIME_TRAVEL.md`, 6.5 KB): rewind and replay with the same hash. A dedicated gate pins 17 checks, one of the Wasm-pin scripts.
- **Dev reload** (`docs/DEV_RELOAD.md`, 7.2 KB): `lilac build --dev` for a fast rebuild, live material and parameter preview, and a live WGSL path. Release isolation is proven: release builds cannot enter the dev path. `soul` cannot enter this path yet, and the docs say why.
- **Q19b "the kernel's shadow"** and the v62/v66 test harness notes are recorded in `docs/ENGINE_MAP.md`.
---

# Part III — Mosaic: the renderer

## 3.1 The analytic core

`docs/MOSAIC.md` (100 KB) and `docs/MOSAIC_ARCHITECTURE.md` (37 KB) are the full references. Mosaic is a GPU-only analytic renderer: shapes are described by functions, not by triangles, and the pixel shader solves each shape directly. The record has four runs of Mosaic work.

**The first Mosaic run (slices 1 to 6, closed).** Rotors, octahedral normals, meshlets, culling, SAT, V8 shading, the single-pass epilogue. Each slice has a ledger row of what is proven and what is not proven.

**The modernization run (2026-12-14).**
- **Six slices shipped** and listed in `MOSAIC.md`.
- **Slice 3b**: oriented, non-uniform boxes. The inside-set law was found the hard way and is written up with its proof.
- **Exact bounding**: binning uses an exact tangent-cone bound. The 8-lane pixel batcher (`renderTileVec`) processes eight pixels per step.
- **Mesh arm draws triangles** (added 2026-12-14): baked triangle mesh and baked heightmap terrain. Both have a WGSL twin. `docs/MOSAIC_MESH.md` lists caps and what is not built.
- **Memory ledger**: the whole layer at the 2K cap stays inside its budget.
- **Gate**: `runtime/src/test_mosaic_analytic.zig`, 25 tests, all green, every build. `render_gate.sh --strict` reports mosaic 26/26.
- **v71 and v72**: a comparison-driven improvement round, then "make it better; bold choices allowed" with three moves, each measured.

**The FMA render overhaul (chat closed 2026-12-13)** and the **PCSS soft shadows** work:
- Slice E1: opt-in PCSS soft shadows.
- Slice E2: every caster casts.
- Slice F1: an exact PCSS cost cut with the same output bits.

**Slice 3b details**: oriented, non-uniform boxes, the VRAM-safe draw, a pixel-exact width on side walls, and debug-box occlusion. Draw path B, the mesh arm, stayed untouched by later rules.

## 3.2 OPT_RENDER: the style and synthesis layer

`docs/OPT_RENDER.md` (76 KB) records the whole synthesis line from the first sketch to v93. Its progression:

- The four laws, then what the first sketch got wrong and the fix.
- Stage 0, the wire. Stage 1, the Style IR: `style #name { ... }` blocks. Stage 2, the Render Manifest: `render #name { ... }`. Stage 2 math synthesis, written only over what is proven. Stage 3, emission. Stage 4, the sub-50 ms loop with a content-addressed cache.
- Staged-B (v78 + v79): the VM-opcode wire.
- v80/v81: table-driven synthesis and the feature manifest.
- v83: OPT_RENDER v2, the game-specialized renderer synthesis.
- v85: PRESENT, the deterministic display tail.
- v86: "AAA on a shoe string" in `present.zig`, which found and fixed the contact-AO bug, plus the material turn, the custom equation and row shrinking.
- v87/v88: the temporal and fusion turn: five features plus the fused style tail.
- v90: the efficiency turn, byte-identical: the per-frame walk-row bake in `present.zig` (OcclRow 44 B, LightRow 60 B), the veil box pre-reject, and the other three answers. Measured: corridor brute 91.1 to 69.7 ms (1.31x), dense2048 brute 6904 to 3027 ms (2.28x), and about 74% of the tail shown to live in per-pixel caster and light walks.
- v90 AUTO RENDER: the declaration is inferred.
- v93: the register-budget and codegen round recorded in the same doc.

## 3.3 Lighting

`docs/LIGHTS.md` (15 KB) and `docs/LIGHTING.md` (5 KB):

- **Point lights**: row and caps, the point law, the knob and both paths (analytic and computed).
- **Spot lights**: the spot data layout and the spot shading law (Slice 12a-3a/3b).
- **Sun light** (Slice 12b-1), the sun shadow map (12b-2), and sun cascades (12b-3).
- **2D lights** (Slice 13a).
- **PCSS soft shadows** as an opt-in feature, with all casters casting after Slice E2.
- **Limit and clamp tables** for each light family, and dedicated probes: `check_shadow_probe.py`, `check_softshadow.py`, `check_spot_probe.py`, `check_sun_probe.py`, `check_light2d_probe.py`, `check_cascade_probe.py`.

## 3.4 Textures and tilemaps

- **Textures** (`docs/TEXTURE.md`, 26 KB; `docs/TEXTURES.md`): the texture model, filtering, the mip chain including the mip-7 texture, and the baked formats.
- **Atlas path**: the web atlas fast path for the browser tier.
- **PGX**: flat sprites become rect geometry (Forge resource class PGX); the PGX1 payload carries alpha through the quads chain (v42, v44).
- **Tilemaps** (`docs/TILEMAP.md`, 6.4 KB): the tile map format, the probe and its gate.
- **Texture probes**: `check_textured_fb.py`, `check_textured_mips_fb.py`, `check_tilemap_probe.py`.

## 3.5 Text and HUD

`docs/TEXT.md` (4.5 KB): bitmap glyph text, glyph bucketing, the atlas fast path, HUD text and the car HUD. Probes: `check_hud_fb.py`, `check_hud_text_fb.py`, `check_carhud_fb.py`.

## 3.6 The Turbo Rush optimization run (Part 2, slices 1 to 31)

This run in (2026-12-17) pushed the Turbo Rush cart frame time down with output-identical changes only. Every slice has a ledger row in `docs/PERF_RUN_2026-12-17.md` and `docs/RENDER_PERF.md`. The full slice list, in order:

1. Scanline-parallel Turbo Rush render.
2. Box near-plane clip cull.
3. Kernel fast path, shade and bloom, fixed setup.
4. Shade vectors, persistent pool, single-thread cuts.
5. Texture, soft shadow and sky fast path (with slice 5 cleanup in 6).
6. Empty-group fast path.
7. Web atlas fast path.
8. Wasm scalar tone on non-SIMD.
9. Wasm scalar box fast path and hot inline.
10. Wasm scalar shade and fused tone.
11. Glyph bucketing plus scalar shadow and tone.
12. Box winner rows, shadow offsets, sun cache.
13. Scalar shadow slow loop and box shadow scan.
14. Blob entry layout and packed links.
15. Blob shadow union box skip.
16. Near fog bypass.
17. Remove the box cone test on Wasm.
18. Box trace early exit and axis order.
19. Drop the bid array, skip the row cull test.
20. Signed slab branch in the Wasm box trace.
21. Lane shading and soft shadow cuts.
22. Sky tone cache, fused tone byte, box tail.
23. Tone cache, dead-row check, box-fast flag.
24. Interval tone cache, shadow and setup cleanup, box lane update.
25. Box slab and Wasm min/max cuts.
26. Shadow row cache, near rows, setup cuts.
27. Mip-7 texture, blob fast path, shading flags.
28. Soft-shadow early-out, group counters, blob node advance.
29. Projected box hull in row buckets.
30. Box top-face fast trace.
31. Box top-side fast trace.

The final proof numbers and rejected experiments are in `PERF_RUN_2026-12-17.md`. The rule held throughout: every slice was output-identical, checked by hash and by pixels.

## 3.7 The render hash and pixel gates

- **Golden pixels**: Turbo frame 150 is `4A529B660BDE761B`; the original page frame 0 is `8ECCB1855B79D83B`, frame 60 `C257EB89941181BA`, frame 150 `FD54B951A7E9282D`; RG10 0-diff is `0xC94341DB`.
- **Mosaic gate**: 25 unit tests plus `render_gate.sh --strict` (ALL GREEN, mosaic 26/26).
- **The three blended tiers**: the WebGL2 web tier, the atlas and instance feed, the gamma blend, the dither, the textured pass joining one pixel walk, dusk/vignette, texel alpha, palette alpha and PGX geometry. Each is a LANGUAGE.md version with its proof.
- **Scene snapshot set**: 9 snapshots.
- **Perf report**: `docs/PERF_RUN_2026-12-17.md` and `docs/RENDER_PERF.md` record the final numbers: 37.4 ms sits in the reference frame, where the time goes, the rules held to, and the floor.

---

# Part IV — Gameplay systems

## 4.1 3D physics and joints

`docs/PHYS3D.md` (50 KB) is the reference. It was built in steps A1 to A5:

- **A1**: the world, broadphase, and exact f32 queries with no allocation and no hashed memory.
- **A2**: cart opcodes for physics queries.
- **A3**: dynamic bodies and loud overflow (the engine fails loudly instead of silently clamping).
- **A4a**: contact manifolds, a sequential impulse solver and rotation.
- **A4b**: the full capsule to capsule manifold and capsule demos.
- **A5**: the driveable car in a box world.

**Physics S2** added rolling damping for capsules and the wheel visual link. **`docs/PHYSICS.md`** lists the opcode set, limit and clamp tables, demos and known gaps. **`docs/PHYSICS_JOINTS.md`** adds joints, CCD (continuous collision), trigger volumes, and a feature switch that dead-strips unused physics from the Wasm build. There are 12 dedicated probes under `scripts/check_phys3d_*` and `scripts/check_phys_joints_*`, plus a Wasm leg `phys_joints_wasm.mjs`.

## 4.2 Scene format and scene tree

`docs/SCENE_FORMAT.md` (10 KB): `.lilascene` is a TOML subset, schema version 1, with named errors, two ways to compile, a save path, and a native edit list for round-trip. Slice 7 added physics declarations. Slice 3c added the native edit list, round trip and TOML export. The scene tree has a `parent:` clause (v92 6.3/6.4). `ENGINE_NOTES.md` records the movement and solids rules, area signals, UI layout and the scene tree.

## 4.3 Named input actions

`docs/INPUT_ACTIONS.md` (12.7 KB), Slice 2a: the `.lainput` file format, the gameplay API, the deadzone law, up to four controllers with a merge rule, the device tables and raw layout, host shims and what was tested, the replay and movie format, and the feature-off guarantees. Its gate is one of the Wasm-pin scripts (`test_input_actions`, 51 checks).

## 4.4 UI controls, web UI host, editor shell and gizmo

- **Slice 2b, UI controls** (`docs/UI_CONTROLS.md`, 14 KB): a scroll container with clipped content, wheel and drag, clamp and scrollbar; a text input with caret, insert, backspace, delete, left/right/home/end, shift selection, Enter submit, single and multi line, and a polled value; a rich text label (`<color=#RRGGBB>` and `<b>`); a dropdown; a 0..1 step slider; a tab container; and a focus graph with a visible ring. Selectors 66 to 97 and `dom_ui_*` builtins. UI state lives in the OutArena `.ui` section so it never enters hashed memory. Gate `test_ui_controls.sh`: 55 pass, 0 fail, with a sabotage tooth.
- **Slice 3a, web UI host** (`docs/WEB_UI_HOST.md`, 12.5 KB): `web/ui_host.js` maps pointer down/move/up/cancel, wheel, keydown/keyup, touch start/move/end/cancel, focus/blur and resize into the UI controls and the action pool. It defines the coordinate chain CSS to DPR to backing store to the 64x48 framebuffer, a neutral state outside input, clamped captured drags, single-owner pointer and touch capture, and editing keys that stay out of the action pool. Added additive Wasm exports `lila_ui_*` and a static preview page. Gate: 42 pass, 0 fail, with a coordinate sabotage leg.
- **Slice 3c, editor shell as a LILA app**: `demo/editor_kit.lila`, a clickable node tree, an inspector field list, one text value box, live edits, a dirty flag, Ctrl+S TOML export from the OutArena export buffer, a viewport byte-identical to a standalone scene cart, and a static `web/editor_app.html`. State isolation is proven by hash.
- **Slice 18, editor gizmo** (`docs/EDITOR_GIZMO.md`, 11 KB): gizmo geometry, the view-projection matrix, its inverse and the camera ray, screen-to-world handle picking with tolerance, drag and snap, an undo/redo command stack, named actions, and true RGB axis colours drawn as a screen-space overlay.

## 4.5 Animation, skeleton, FSM graph and particles

- **`docs/ANIM_TIMELINE.md`** (6 KB): the timeline format, sampling and rounding rules, named errors, the timeline editor, and the parity result across four runtimes.
- **`docs/SKEL_ANIM.md`** (4 KB): the `.lilaskel` format, lowering to hashed state, builtins, named errors, gate numbers.
- **`docs/FSM_GRAPH.md`** (8.6 KB): the `.lilafsm` graph format, lowering, the graph editor, animation output, and four-runtime parity.
- **`docs/PARTICLES.md`** (5.7 KB): the source form, caps, storage and hash isolation, tick and rounding rules, probes and what is not done (no physics collision for particles).
- Probes and gates: `anim_replay.mjs`, `anim_timeline_test.mjs`, `check_particles_probe.py`, `fsm_graph_test.mjs`, `fsm_replay.mjs`.

## 4.6 Audio

`docs/AUDIO.md` is 62 KB and is one of the largest docs in the repo. It records slices 14a to 14d-2c:

- **14a**: the mixer, opcodes, limits and clamps, demo and probes, the bake format `.lilawav` with `lilac forge wav`, the mixer law, state placement and caps, offline render mode (a gate can listen with no sound card), and measured numbers.
- **14b**: audio effects. `FX` selectors and the effect laws and mix order (reverb, compressor, EQ and others as documented), plus state placement, caps, dead-feature stripping, fixtures, gate numbers and what was not done.
- **14c-1 to 14c-3**: the Ogg container reader, the Vorbis header parse, an integer/fixed-point Vorbis PCM decoder (native only), and Ogg playback through the mixer ABI and output sink.
- **14d-1 to 14d-2c**: the Ogg Opus container and header parse, the Opus entropy core (range decoder and CELT tables), CELT decode to PCM in fixed point, and Opus playback through the mixer with WAV pins, timings and Wasm size.
- **Spatial audio** checks: `check_audio_spatial.py`, `check_audio_mix.py`, `check_audio_fx_probe.py`, and five Opus/Vorbis probes.
- **Audio WAV oracle pin** from E9b: WAV 176,444 bytes, 88,200 samples, sha256 `1989406712...`.
- **State hash** for audio is pinned at `0x0EE8340D99DBA6FF` at tick 5.

The known gaps are named in the docs (for example the audio system has no automation beyond what the slices added, and the Opus decoder covers CELT only).

## 4.7 Assets: glTF, Forge and pak

- **`docs/GLTF.md`** (5.6 KB): supported glTF features, unsupported features with reasons, the `.lilamesh` format with its quantisation, named errors, and runtime numbers.
- **`docs/FORGE.md`** (40 KB) is the asset pipeline. It inherits three laws and adds the whole-game superpower, usage mining. There are resource classes for TBL (pure functions become VM-baked tables), PGX (flat sprites become rect geometry), HRM (sustained tones become partial tables) and STEPS (a shader march loop becomes a measured constant). It also has platform cards, a manifest as the token interpretation layer, host consumption, the netcode dividend, corpus PGO measured by determinism (v18 reads, 19 writes), and a command reference. Measured results on the v18 kit and v19 kit are in the doc, along with what v19 and v20 owe.
- **Asset pack probes**: `pakprobe.c`, `probe_pak_calc.py` and the numbered pak probes.
- **`lilac forge`** bakes assets; `lilac export` does not yet invoke soul or forge asset packing (a named gap).

## 4.8 Hosts, the ABI and networking

- **`docs/LILA_HAL.md`** (11 KB): the hardware abstraction layer. ABI conventions, the full call surface, its relationship to `liblila_dom`, and a minimal host loop.
- **`docs/SLICE6_JS_ABI.md`** (20 KB): the browser host side: what the JavaScript side calls and what the Wasm side exports.
- **`liblila_dom`** (Sanad part 3): the WebGL to Mosaic shim with a GLSL subset, the Canvas2D, WebAudio and Input shims, and the epilogue `/255` fix with WebAudio PCM to WAV in Slice 2. Slice 5 cleaned up the HAL and added a second transpiled game.
- **`docs/ENGINE_MAP.md`** (120 KB) is the map: folder layout, source to cart, the cartridge and loader, the VM, one frame in order, memory, the renderer, the gameplay layer, hosts and ABI, gates, build and CLI, where to start for a change, a dependency diagram, and rough edges.

---

# Part V — Tools and proof

## 5.1 The Turbo Rush parity pipeline (Slices 19 to 23, E1 to E9c)

This is the chain of work that proves a real game transpiled to a Lila cart behaves like the original page in a real browser.

- **Slice 17**: the real-browser Playwright gate, plus fixes for bugs the browser found.
- **Slice 19**: the Turbo Rush compare page and measured parity. `web/turbo_rush.html`, `web/turbo_compare.html`, `web/turbo_compare_map.json`, `web/js_cart.html`. The original page is kept intact (`demo/turbo_rush/turbo_rush_source.html`, 175,236 B, sha256 `b331a246...`; cart pin `0c6058ae...`). Rolling checkpoints: Turbo seed 7 `0xDB342CDA8A7A521B`, seed 8 `0xFB0F6724AA8A5746`, Star Catcher 120-tick `0xD305F342AC63C873`.
- **Slice 20**: the real transpiled Turbo Rush cart and a general browser-JS host.
- **Slice 21**: the transpiled cart on the compare page with a shared input and seed map, and measured parity.
- **Slice 22**: the per-frame WebGL call-stream proof: `CALLS-MATCH` or `CALLS-DIFF` per frame.
- **Slice 23 / Slice D**: a real WebGL context, canvas pixel parity, and a two-part call verdict.
- **E1**: match the original Turbo Rush trajectory with a f64 cart and browser-oracle pins: strict 8 ULP including the model matrix, real pixels 100%, 24 of 24 rows.
- **E4**: a deterministic differential fuzzer proving the original page and the cart agree across varied inputs.
- **E5**: clock control and pointer, touch and DOM-click channels added to the fuzzer.
- **E6**: measure and cut the fuzzer wall time without weakening checks.
- **E7**: execute the transpiled cart as a linked native AOT WebAssembly module. The glreal Wasm grows to 19,152,732 B at this point; frame timing matches the original across 9 runs; gates allow at most 8 float ULP, 100% of pixels at frames 0, 60 and 150, and 9 of 9 sabotage catches.
- **E8**: strip custom and debug sections from the AOT module, bringing it down to 14,204,228 B. Sanad accepted 14.2 MB on 2026-12-27 as the cost of full native AOT.
- **E9e and E9 gate sweep**: VDG validator with 34 input channels, 707 observables, 22 of 0 at the gate, 660 fuzz checks with 0 mismatches, and a 10 of 0 minimize gate.

## 5.2 Gates

`scripts/` has 161 shell scripts. The core battery, run for every slice:

| Gate | What it proves |
|---|---|
| `cargo test --release` | compiler unit and binary tests; at F4: 461 lib and 195 bin passed, 2 ignored |
| `scripts/test_state_gate.sh` | 90 of 90 hashes and 9 of 9 snapshots |
| `scripts/test_fp_rules.sh` | FP rules and strict f32 rules |
| `scripts/render_gate.sh --strict` | ALL GREEN, mosaic 26 of 26 |
| `scripts/freeze_goldens.sh --check` | 124 golden files, zero drift |
| `scripts/test_fp_native.sh` | 4,000,000 comparisons, 0 mismatches, 3 sabotage legs |
| `scripts/test_fmathex.sh` | 34 of 34 rows at 0.5 ULP or better, VM == C AOT == LLVM AOT, Wasm checks, sabotage legs |
| `scripts/test_fmathex_speed.sh` | kernel speed target at most 3x, fail bar above 4x, with sabotage leg |
| `scripts/test_ddmath.sh` | dd accuracy, cancellation, strings, backend identity, 3 sabotage legs |
| `scripts/test_abi_v3.sh` | 15 ABI checks, 3 corruption legs |
| `scripts/wasm_abi_test.mjs` | node test of the Wasm ABI: 241 passed, 0 failed at F4 |
| `scripts/preflight_harness.sh` | registers the test suites; 124 files at F2a |

Further dedicated gates cover: audio (6 scripts), physics (12), lights (6), textures and text (6), input actions (51 checks), scene format (22), editor gizmo (19), editor shell (26), time travel (17), dev reload (20), UI controls (55), web UI host (42), Lua front end (167), export, and the browser gate (`BROWSER_GATE.md`, 32 KB).

The rules on gates, set by Sanad: no gate's text assertion may be edited without his call; a browser leg that never runs must be named as not verified; each slice reports Wasm size with the feature on and off; and every new gate needs at least one anti-vacuous leg that is proven to have landed before it is allowed to fail.

## 5.3 Reports, plans and artifacts from the runs

- Plans kept in this thread: `plans/fp-native/plan.md`, `plans/godot-parity/plan.md`, `plans/omniopt-integration.md`, `plans/overnight-2026-12-19/plan.md`, `plans/lila-ssa-run.md` and earlier closed plans.
- Artifacts written for Sanad: the Godot-parity roadmap, the Lila SSA run report, the performance run report of 17 December 2026, the Turbo Rush web page report, the major reforms run report, the render run final report, the maths and memory report, and the v11.0 spec document.
- Other docs of record: `docs/RUN_2026-12-15.md` (3D physics, textures, text and HUD, audio, lighting, lighting cost, v1.0 release, web demo), `docs/RUN_2026-12-19_MORNING.md` (commits, gates, open items, calls pending), `docs/PERF_RUN_2026-12-17.md`, `docs/E9_VDG.md`, `docs/E9_ORACLE.md`.

## 5.4 Known gaps and open items at the date of this record

- ARM64 execution of the FPCR lock is not run; only the cross-build exists.
- A full engine Wasm run of a `.libyte` cart in node or a browser has not been done; kernel surfaces and `wasm_abi_test.mjs` ran.
- Numeric caveats: `fmaDD` is not a single-rounded binary64 FMA, and `fromString` correct rounding is not proven for arbitrary decimals.
- dd values cannot yet be source-level function parameters or returns; they cross the C AOT bridge through helper functions.
- `docs/FRONTENDS.md` named gaps: Lua dynamic strings, `io`, `os`; C# and Lua cannot mix; the VS Code extension is unverified; the LSP lacks nested symbols, cross-file definition, completion, hover and rename.
- `lilac export` does not invoke soul or forge asset packing.
- Mosaic mesh and terrain WGSL twins exist, but the CSS/SDF mesh and terrain paths have no WGSL twin.
- `scripts/test_casters.sh` has a stale ABI pin and `scripts/v62_negtest.sh` cannot run; CI needs `npm i webgpu` under `build/wgsl_tools`; `test_lsp.sh` timed out once.
- The E7 AOT table is specific to the committed cart.
- The speed gate sits close to its target: F5a measured 3.48x on/off, and the F4 re-run measured 2.08x on 434.2 ms versus 209.1 ms, on a noisy shared VM.

## 5.5 The design rules that produced this record

1. **One idea per slice, one verified commit each.** After three failures on the same cause: reset, log the exact root cause, split smaller. Never fake or estimate a number.
2. **Zero drift.** Existing golden hashes must not move; if a fix would move one, leave it out and report it.
3. **Anti-vacuous proof.** Every gate must have a deliberate corruption that is first proven to have landed, and then must fail.
4. **Feature-off costs nothing.** A game that does not use a subsystem must not link it; every slice reports Wasm size with the feature on and off.
5. **Honest reporting.** Failed ideas are kept in the work log with their numbers. F5a is the clearest example: accurate, slower, bigger, reverted, recorded.

---

# Part VI — Evidence base

## Appendix A — Outline of every file in `docs/`

Each entry lists the level-2 headings of that document in order. Together they are the feature index of the engine.

### `docs/ANIM_TIMELINE.md`
- Format
- Sampling and rounding rule
- Named errors
- Timeline editor
- Parity result

### `docs/AUDIO.md`
- What it does
- Opcodes
- Limits and clamps
- Demos and gates
- Known gap
- Bake format: `.lilawav` and `lilac forge wav`
- Mixer law (`runtime/src/audio.zig`)
- State placement and caps
- Offline render mode (gate listens without a sound card)
- Demo and probes
- Not done in Slice 14a
- Measured 14a numbers (reference run)
- API and selectors
- Effect laws and mix order
- State placement, caps and stripping
- Fixtures and gate
- Measured 14b numbers
- Not done in Slice 14b
- Slice 14c-1 — Ogg container reader + Vorbis header parse
- Slice 14c-2 — integer/fixed-point Vorbis PCM decode (native-only)
- Slice 14c-3 — Ogg playback through the mixer ABI + output sink
- Slice 14d-1 — Ogg Opus container and header parse only
- Slice 14d-2a — Opus entropy core
- Slice 14d-2b — CELT decode to PCM (fixed-point)
- Slice 14d-2c — Opus mixer playback, WAV pins, timings, Wasm size

### `docs/BROWSER_GATE.md`
- What the gate does
- Pages and legs
- What ran on the cloud machine
- How to run
- Browser-found bugs fixed in this slice
- Gizmo colours (fixed in Slice 18)
- Turbo Rush compare leg (Part 2 Slice B: default right = transpiled cart)
- Transpiled calls leg (Part 2 Slice C, WebGL call-stream diff)
- Transpiled pixels real leg (Part 2 Slice D, real WebGL context)
- Transpiled compare leg (Part 2 Slice B, shared map)
- Transpiled cart leg (Part 2 Slice A)
- Slice E1 update (2026-12-25): strict 8 ULP all fields, real pixels 100%
- Slice E4: deterministic differential fuzzer (original vs cart)
- Slice E5: clock control + pointer/touch/DOM-click channels
- Slice E6: why `turbo_diff_fuzz.mjs` was slow

### `docs/DEV_RELOAD.md`
- Dev fast reload (`lilac build --dev`)
- Live material and parameter preview
- Live WGSL path
- Release isolation
- Why soul cannot enter this path yet

### `docs/E9_ORACLE.md`
- What is built
- Not built (named gaps)
- Gates run for E9b
- 1. Auto-input discovery (`--e9-discover`)
- 2. Coverage-guided fuzzer (`--e9-fuzz <discovered.json>`)
- 3. Delta-minimizer and VDG mapping (`--e9-minimize`)
- E9c gate sweep (run one gate at a time, logs in `build/e9c/sweep/`)

### `docs/E9_VDG.md`
- Architecture
- Three tiers
- Coverage report
- Fixtures and observed results
- Sabotage legs (all asserted landed before kill counts)
- What is not built (not claimed as covered)

### `docs/EDITOR_GIZMO.md`
- Gizmo geometry
- View-projection matrix
- Inverse and camera ray
- Screen-to-world handle picking and tolerance
- Drag and snap
- Undo/redo command stack
- Named actions (`demo/editor_kit.lilainput`)
- Host/Wasm exports used by the editor host

### `docs/ENGINE_MAP.md`
- 1. Folder layout
- 2. From a source file to a compiled cart
- 3. The cartridge and the loader
- 4. The VM
- 5. One frame, in order
- 6. Memory
- 7. The renderer (Mosaic)
- 8. The gameplay layer
- 9. Hosts and the ABI
- 10. Gates
- 11. Build and the CLI
- 12. Start here if you want to change X
- 13. Dependency diagram
- 14. Rough edges
- Q19b — the kernel's shadow (landed)
- v1.0 S2 — rolling damping, wheel visuals, runtime suites (2026-12-15)
- Slice 3d — editor transform gizmo and undo
- Slice 3c — editor shell as a LILA app

### `docs/ENGINE_NOTES.md`
- Movement and solids
- Area signals
- UI layout
- Scene tree
- Known limits

### `docs/EXPORT.md`
- CLI
- Targets and bundle contents
- Templates and placeholders
- Named errors
- Manifest and reproducibility
- Release build path and engine artifacts
- Gate
- Bundle sizes on this head
- NOT VERIFIED

### `docs/FORGE.md`
- The three laws (inherited, not invented)
- The whole-game superpower: usage mining
- Resource classes
- The platform cards
- The manifest = token interpretation layer
- Host consumption
- The netcode dividend (hosting/net/lilanet.c)
- Corpus PGO — measured by determinism (v18 reads, 19 writes)
- Command reference
- Measured on the v18 kit (demo17 + forged assets)
- What v19 owes
- 1. TBL — pure fns become VM-baked tables (code)
- 2. PGX — flat sprites become rect geometry (textures)
- 3. HRM — sustained tones become partial tables (audio)
- 4. STEPS — the shader's march loop becomes a measured constant (shader)
- The loop (the whole pipeline, copy-pasteable)
- Measured on the v19 kit (demo19 "ORBIT CELLS")
- What v20 owes (honesty, as always)

### `docs/FRONTENDS.md`
- The CLI doors
- Native error diagnostics
- The 4 Universal Mapping Laws
- The render world spec (one synthesis, any language)
- The runtime API surface (host side)
- Classes, module state and arrays (v85)
- `--emit-lila` (the debugging tool)
- Architecture notes & honest limits (v84)
- C# front end (Slice 15g)
- Lua 5.4 subset (Slices 15a-15f: coroutines)
- LSP and VS Code extension (Slice 15d)

### `docs/FSM_GRAPH.md`
- Format (`.lilafsm`, TOML subset)
- Lowering and runtime
- Graph editor
- Animation output
- Four-runtime parity result

### `docs/GLTF.md`
- Supported features
- Unsupported features and reasons
- `.lilamesh` format and quantisation
- Named errors
- Runtime and numbers

### `docs/INPUT_ACTIONS.md`
- 1. The `.lainput` file
- 2. Gameplay API
- 3. Deadzone law
- 4. Up to 4 controllers and the merge rule
- 5. Device tables and raw layout
- 6. Host shims and what was tested
- 7. Replay and movie format
- 8. Feature-off guarantees and limits

### `docs/LANGUAGE.md`
- Philosophy
- Source layout
- Types
- #Atoms
- Entities & globals
- Functions
- Statements
- Engine services
- Expressions
- Sprites
- Audio
- Anim curves
- v11/v12 — Arrays, 3D math, indexed meshes
- v16 — the cinematic fidelity knobs
- Determinism
- Toolchain
- v17 — the expression-language pass
- v20 — the C#/C++ parity pass
- v21 — the engine-fundamentals round
- v22 — the deterministic-collections round
- v36 — the WebGL2 web tier (the editor's real renderer)
- v37 — the atlas + instance-feed surface (textured sprites in the browser)
- v38 — gamma_blend native on the GL tier (the ping-pong dst-read blend)
- v39 — the putPx per-blend dither on the LEGACY GL path (ONE walk, two blend formulas)
- v40 — the textured pass joins the walk (the LAST blend band; the additive textured arm + the overlap proof)
- v43 — dusk/vignette over the instance composite (the post-pass composition classes get standing legs over textured AND PGX pixels)
- v45 — the atlas-TEXEL-ALPHA class (the texel's own alpha byte through the whole browser atlas chain, on both blend arms)
- v44 — the palette-alpha PGX class (QOI is the door; the PGX1 payload's alpha byte through the whole quads chain)
- v42 — PGX sprites in the browser (the texture-as-geometry path; the flat-tri quantization the rung forced)
- v41 — the knob states over the textured composite (gamma native on the textured pass; the dither knob proven on both arms)
- Scene tree: the `parent:` clause (v92 6.3/6.4)

### `docs/LIGHTING.md`
- What it does
- Opcodes
- Limits and constants
- Demos and gates

### `docs/LIGHTS.md`
- Row and caps
- Point law
- Knob and paths
- Numbers
- Spot light data (Slice 12a-3a)
- Spot shading (Slice 12a-3b)
- Sun light (Slice 12b-1)
- Sun shadow map (Slice 12b-2)
- Sun cascades (Slice 12b-3)
- 2D lights (Slice 13a)

### `docs/LILA_HAL.md`
- ABI conventions
- Call surface
- Relationship to liblila_dom
- Minimal host loop

### `docs/MOSAIC.md`
- Six slices, as shipped
- Slice 3b — oriented, non-uniform box
- Opcodes
- Spec tables
- Proven / not proven
- The math that makes it cheap
- The inside-set law (found the hard way)
- Binning: the exact tangent-cone bound
- The 8-lane pixel batcher
- Measured (bench_mosaic_analytic, ReleaseFast, this sandbox, single thread)
- Memory ledger (the whole layer, at the 2K cap)
- Gates (test_mosaic_analytic.zig — 25 tests, all green)
- v71 — the comparison-driven improvement round
- v72 — "make it better; bold choices allowed": three moves, each measured
- MOSAIC vs the field (bench_mosaic_vs, v72 — same scenes, same sandbox)
- What it does not claim (honest, as always)
- Status
- The modernization run (2026-12-14)
- The mesh arm draws triangles (2026-12-14)
- Slice E1 — opt-in PCSS soft shadows (2026-12-15)
- Slice E2 — every caster casts (2026-12-15)
- Slice F1 — exact PCSS cost cut (2026-12-15)
- Slice S3 — turbo_rush full feature cart (2026-12-15)
- Part 2 slice 1 — scanline-parallel turbo_rush render (2026-12-17)
- Part 2 slice 2 — box near-plane clip cull (2026-12-17)
- Part 2 slice 3 — kernel fast path, shade/bloom, fixed setup (2026-12-17)
- Part 2 slice 4 — shade vectors, persistent pool, single-thread cuts (2026-12-17)
- Part 2 slice 5 — texture, soft shadow, sky fast path (2026-12-17)
- Part 2 slice 6 — empty-group skip, slice 5 cleanup (2026-12-17)
- Part 2 slice 7 — web atlas fast path (2026-12-17)
- Part 2 slice 8 — wasm scalar tone on non-SIMD (2026-12-17)
- Part 2 slice 9 — wasm scalar box fast path + hot inline (2026-12-17)
- Part 2 slice 10 — wasm scalar shade + fused tone (2026-12-17)
- Part 2 slice 11 — glyph bucketing + scalar shadow/tone (2026-12-17)
- Part 2 slice 12 — box winner rows + shadow offsets + sun cache (2026-12-17)
- Part 2 slice 13 — scalar shadow slow loop + box shadow scan (2026-12-17)
- Part 2 slice 14 — blob entry layout + packed links (2026-12-17)
- Part 2 slice 15 — blob shadow union box skip (2026-12-17)
- Part 2 slice 16 — near fog bypass (2026-12-17)
- Part 2 slice 17 — remove box cone test on wasm (2026-12-17)
- Part 2 slice 18 — box trace early exit and axis order (2026-12-17)
- Part 2 slice 19 — drop bid array, skip row cull test (2026-12-17)
- Part 2 slice 20 — sign-branch slab test in wasm box trace (2026-12-17)
- Part 2 slice 21 — lane shading and soft shadow cuts (2026-12-17)
- Part 2 slice 22 — sky tone cache, fused tone byte, box tail (2026-12-17)
- Part 2 slice 23 — tone cache, dead-row check, box-fast flag (2026-12-17)
- Part 2 slice 24 — interval tone reuse, shadow/setup cleanup, box lane update (2026-12-17)
- Part 2 slice 25 — box slab and wasm min/max cuts (2026-12-17)
- Part 2 slice 26 — shadow row cache, near rows, setup cuts (2026-12-17)
- Part 2 slice 27 — mip-7 texture, blob fast path, shading flags (2026-12-17)
- Part 2 slice 28 — soft-shadow early-out, group counters, blob node advance (2026-12-17)
- Part 2 slice 29 — projected box hull row buckets (2026-12-17)
- Part 2 slice 30 — box top-face fast trace (2026-12-17)
- Part 2 slice 31 — box top-side fast trace (2026-12-17)
- Run report — 2026-12-17

### `docs/MOSAIC_ARCHITECTURE.md`
- 1. Position in the engine
- 2. The method (one idea per family, by design)
- 3. Data model
- 4. Frame pipeline
- 5. The math core
- 6. The 8-lane pixel batcher (`renderTileVec`)
- 7. Determinism contract
- 8. Memory ledger (the whole layer)
- 9. Public API
- 10. Gates (`test_mosaic_analytic.zig`, 25 tests, every build)
- 11. Measured state (fresh re-run, this sandbox, single thread)
- 12. What it does not claim
- 13. Reproduction

### `docs/MOSAIC_MESH.md`
- Draw path A: baked triangle mesh
- Draw path B: baked heightmap terrain
- WGSL parity
- Caps and numbers
- Not built / not verified

### `docs/NAVMESH.md`
(no level-2 headings)

### `docs/OMNIOPT-v2624-NOTES.md`
(no level-2 headings)

### `docs/OMNIOPT-v2625-NOTES.md`
(no level-2 headings)

### `docs/OMNIOPT.md`
- What it is
- Where it lives
- How to run
- Results on our kernels (v2.62)
- What is and is not wired into the render path
- v2.62.3 — the memory pass (measured)
- Slice E2 — in-process equivalence oracle in `lilac` (2026-12-25)
- Slice E3 — oracle coverage for real integer code (2026-12-25)

### `docs/OPT_RENDER.md`
- 0. The four laws (what synthesis may and may not do)
- 1. What the original sketch got wrong (and the fix)
- 2. Stage 0 — the wire (what exists, what is added)
- 3. The Style IR — `style #name { ... }`
- 4. The Render Manifest — `render #name { ... }`
- 5. Stage 2 — math synthesis (wave 1, exactly what is proven)
- 6. Stage 3 — emission
- 7. Stage 4 — the sub-50 ms loop (content-addressed cache)
- 8. Staged-B (SHIPPED, v78 + v79): the VM-opcode wire
- 9. Roadmap (waves, in corpus-demand order)
- 10. The gate (`runtime/src/test_render_gen.zig`)
- 11. STATUS (v79 — the wave-3 nodes shipped, measured on this sandbox)
- 13. v80/v81 — the Table-Driven Synthesis (the Feature Manifest)
- 14. v83 — OPT_RENDER v2: the Game-Specialized Renderer Synthesis
- 15. v85 — PRESENT: the deterministic display tail
- 17. v86 — the "AAA on a shoe-string" pass (present.zig + the contact-AO bug)
- 18. v86 wave 4 — THE MATERIAL TURN + the custom equation + the row shrinking (opt::render proper)
- 19. v88 — THE TEMPORAL & FUSION TURN (five features + the fused style tail)
- 20. v90 — THE EFFICIENCY TURN (rendering compute + memory, byte-identical)
- AUTO RENDER (v90) — the declaration is inferred

### `docs/PARTICLES.md`
- Source form
- Caps
- Storage and hash isolation
- Tick and rounding rules
- Probes
- NOT done

### `docs/PERF_RUN_2026-12-17.md`
- Slice table
- Rejected experiments per slice
- Final output-identical proof numbers
- Final gate results on `da1d739`
- Remaining largest block

### `docs/PHYS3D.md`
- The world
- Broadphase
- Exact queries (f32, no allocation, no hashed memory)
- Cart opcodes (A2)
- Dynamic bodies (A3)
- Loud overflow
- Files and gate
- Not done in A1–A3 (landed in A4a below / left for A4b)
- A4a — contact manifolds, sequential impulse solver and rotation
- A4b — full capsule–capsule manifold and capsule demos
- A5 — the driveable car in a box world

### `docs/PHYSICS.md`
- What it does
- Opcodes
- Limits and clamps
- Demos and gates
- Capsule rolling damping (S2)
- Wheel visual link (S2)
- Known gaps

### `docs/PHYSICS_JOINTS.md`
- Joints
- CCD
- Trigger volumes
- Feature knob and dead-feature strip

### `docs/REFERENCES.md`
- 1. Compiler files (`compiler/src/`)
- 2. Runtime files (`runtime/src/`)
- 3. Scripts (`scripts/`)
- 4. Opcodes
- 5. Cart directives

### `docs/RENDER_PERF.md`
- 1. The result
- 2. The slices
- 3. Where the 37.4 ms sits (R9 measurement)
- 4. The rules we held to
- 5. The floor
- 6. What was left out of scope
- 7. Reading the log
- 8. Slice S3 — full-feature turbo_rush cart cost (2026-12-15)

### `docs/RUN_2026-12-15.md`
- Feature A — 3D physics
- Feature B — textures
- Feature C — text and HUD
- Feature D — audio
- Feature E — lighting
- Feature F — lighting cost
- Standard gates at the end of the run
- Known gaps
- v1.0 S1 — SimArena carve (2026-12-15)
- v1.0 S3 — turbo_rush full feature cart (2026-12-15)
- v1.0.0 release (2026-12-15)
- v1.0.0 web Turbo Rush demo (2026-12-16)

### `docs/RUN_2026-12-19_MORNING.md`
- Commits
- Gates at the end
- Open items
- What this means
- Pending Sanad's calls

### `docs/SCENE_FORMAT.md`
- Why TOML
- Schema — version 1
- Named errors
- Two ways to compile a scene
- Save path
- Slice 1 scope
- Slice 3c — native edit list and round trip
- Physics declarations (Slice 7)

### `docs/SKEL_ANIM.md`
- `.lilaskel` format (TOML subset)
- Lowering and hashed state
- Builtins
- Named errors
- Gate numbers

### `docs/SLICE6_JS_ABI.md`
- LILA intrinsic
- JS value encoding
- Operations
- Real WebGL context (Slice D, `DOMJS_GLREAL`)
- WebGL call-stream trace (Slice C, `DOMJS_TRACE`)
- Builtins (CALL_BUILTIN / CONSTRUCT / GLOBAL_GET)
- Font / DOM overlay rendering
- Slice E1 (2026-12-25): f64 promotion for transform/accumulator chains

### `docs/SPEC.md`
- Lexical
- Top-level declarations (in order)
- Statements
- Expressions
- Semantics / determinism
- .libyte binary format (little-endian)
- Opcodes (u8 symbol space; typed ops)
- Runtime memory map (flat, profile-sized — default 2MB; wasm + native identical)
- Wasm ABI (wasm32-freestanding, exports)
- Demo game (wrap-shooter) acceptance criteria

### `docs/TEXT.md`
- What it does
- Opcodes
- Spawn pseudo-fields (not opcodes)
- Limits and clamps
- Demos and gates

### `docs/TEXTURE.md`
- Atlas layout
- Mesh vertex rows and cart surface
- Sampling rules
- Demo and pins
- Runner flags and gate
- Performance (B2 baseline profile + B3 optimisation)
- Worked call

### `docs/TEXTURES.md`
- What it does
- Opcodes
- Limits and rules
- Demos and gates
- Performance notes

### `docs/TILEMAP.md`
- Format (`.lilatile`)
- Mask rule
- Runtime
- Probes (`tests/tilemap/tilemap.lila`)
- Error codes
- Not done

### `docs/TIME_TRAVEL.md`
- Controls
- Ring layout and memory cost
- Determinism guarantees
- Gate proof (`scripts/test_time_travel.sh`)

### `docs/TURBO_COMPARE.md`
- Open it
- What the page does
- Measured parity (real headless Chromium, seed 7)
- Verdict: DIFF — exact parity is NOT achieved
- Browser gate leg and sabotage
- Part 2 — Slice A: the real transpiled cart + general browser-JS host
- Part 2 — Slice B: the real transpiled cart on the compare page, shared input/seed map, measured parity
- Part 2 — Slice C: per-frame WebGL call-stream proof
- Part 2 — Slice D: real WebGL context on the transpiled side (canvas pixel parity)

### `docs/UI_CONTROLS.md`
- Controls
- Demo screen and layout math
- Focus and navigation graph
- API
- Gate: `scripts/test_ui_controls.sh`
- Limitations / not proven
- Slice 3d — gizmo, picking, drag and undo state
- Slice 3c — editor shell controls

### `docs/WEB_UI_HOST.md`
- Files
- Event mapping
- Coordinates
- Key rule
- Gate: `scripts/test_web_host_input.sh`
- Limitations / what a real browser must still prove
- Slice 3d — viewport pointer bridge (`web/editor_host.js`)
- Slice 3c — editor shell host (`web/editor_app.html`)

---

## Appendix B — `CHANGELOG.md` in full
# Changelog

All notable changes to LILA Engine are recorded here.

## [Unreleased] - 2026-12-20 (Godot-parity Slice 3a: web UI host input)

### Added

- Browser host bridge `web/ui_host.js` wiring pointer down/move/up/cancel,
  wheel, keydown/keyup, touch start/move/end/cancel, window focus/blur and
  resize into the Slice 2b UI controls and the Slice 2a raw action pool.
  CSS -> DPR -> backing-store -> 64x48 framebuffer coordinate mapping,
  neutral outside input, clamped captured drags, single-owner pointer/touch
  capture (second finger cannot steal it), wheel only over scroll controls.
- Key rule: editing keys in a focused text control go directly to the text
  layer and are kept out of the raw action pool; Shift stays raw for
  Shift+Tab and drives text selection; held/repeat keydowns are ignored so a
  held key fires once; blur clears held/raw state and capture.
- Additive Wasm exports `lila_ui_*` in `runtime/src/ui_controls.zig` +
  `runtime/src/wasm.zig` (pointer/wheel/hit/focus/text/state getters and a
  64x48 RGBA frame staging export). Committed demo cart
  `web/ui_kit.libyte` (4,450 B) and static preview page
  `web/ui_preview.html` (no build step at open time).
- Gate `scripts/test_web_host_input.sh` (**PASS 42 FAIL 0**) with Node
  synthetic DOM events (no real browser): click at 3 window sizes x 2 DPRs,
  wheel in/out, drag capture leave/release/second finger, typing/held key,
  action layer outside text, touch, resize, 64x48 RGBA frame; anti-vacuous
  broken coordinate scale (`--sabotage` prints notice first and click
  misses); existing state/fp/input/scene/ui-controls gates all pass. Docs:
  `docs/WEB_UI_HOST.md`.
- Rebuilt `web/lila.wasm` + `runtime/wasm.wasm` at 1,000,060 B sha256
  `6278cd99...`; only the narrow Wasm size/sha pins in
  `test_input_actions.sh` and `test_scene_format.sh` changed among existing
  assertions.

## [Unreleased] - 2026-12-20 (Godot-parity Slice 2b: UI controls)

### Added

- Editor UI controls built on the existing vbox/hbox/anchor layout pass:
  scroll container (clipped content, wheel + drag, clamped, scrollbar), text
  input (caret, insert/backspace/delete, left/right/home/end, shift selection,
  Enter submit, single/multi line, polled value), rich text label
  (`<color=#RRGGBB>` + `<b>`), dropdown/select, 0..1 step slider, tab
  container, and a focus graph with a visible ring. Demo screen
  `demo/ui_kit.lila` + `demo/ui_kit.lilainput` (14 actions, 28 bindings);
  every layout/animation value and the 64x48 framebuffer live in the new
  OutArena `.ui` section, so UI state never enters hashed sim memory.
- Runtime `runtime/src/ui_controls.zig` (selectors 66..97, `dom_ui_*`
  builtins), pure `dom_2d.paintQuad`, `dom_webgl` selector routing,
  `strings.insertChar/deleteAt`, spawn pseudo fields `control:`/`ctl_id:`,
  `engine.uiLayoutPass` rect publication, runner `--probe` UI rows, `--ppm`
  UI frame fallback and `--corrupt-ui-clamp` sabotage tooth.
- Gate `scripts/test_ui_controls.sh` (**PASS 55 FAIL 0**) covering layout math
  at 64x48/80x60/96x72, scroll clamp 0/mid/39 + no overshoot, text editing and
  final strings, dropdown/slider/tab choices, action-driven focus order
  Tab/Shift+Tab/arrows/gamepad d-pad/stick, PPM colour-cluster floor (17
  clusters >= 12, 74 yellow ring px only on focused control), rich bold/colour
  pixels, UI-vs-sim hash isolation, state goldens 90/90 + 9/9, render gate
  ALL GREEN, and anti-vacuous scroll sabotage. Docs: `docs/UI_CONTROLS.md`.
- Existing gate pins updated narrowly: `test_input_actions.sh` and
  `test_scene_format.sh` pin the rebuilt Wasm (998,201 B, sha256
  `38e08d53...`) and use Wasm source checks instead of an old-commit file
  diff.

## [Unreleased] - 2026-12-20 (Godot-parity Slice 2a: named input actions)

### Added

- Human-readable `.lainput` action map (strict TOML subset, `version = 1`):
  named `axis`/`button` actions with axis deadzones and keyboard (with
  `none|shift|ctrl|alt` modifiers), gamepad button/axis and touch-area
  bindings. Schema and tables in `docs/INPUT_ACTIONS.md`; demo
  `demo/sample.lilainput` + `demo/input_actions.lila`.
- Compile-time parser/validator in `compiler/src/input_format.rs` with 14
  named `E_INPUT_*` errors carrying `file:line`; `lilac input check|dump`,
  `input_map "file.lainput"` directive, and bake into ordinary LILA (hidden
  raw-device pool + action state arrays). Runtime never parses map text.
- Gameplay action builtins `action_value(#a)` (fixed),
  `action_pressed/just_pressed/just_released(#a)` (bool); exact Q24.8
  deadzone law (`abs(v) <= d -> 0`), first-nonzero merge over keyboard file
  order, gamepad controllers 0..3, then touch; up to 4 controllers, missing =
  neutral.
- Native runner shims `--keys` (scripted keyboard events) and `--device`
  (23-word raw device stream) via `runtime/src/input_actions.zig`; web/mobile
  shim `web/input_actions.js` (DOM key events, Gamepad API polling, touch
  pointer areas, `lila_pool_cell_write`). LIR2 v4 movie format (104 B/frame)
  records raw device words; v3 and no-map carts unchanged.
- Gate `scripts/test_input_actions.sh` (PASS 51 FAIL 0), helpers
  `scripts/input_actions_replay.mjs` (Wasm replay of v4 movie on unchanged
  `web/lila.wasm`) and `scripts/input_shim_test.mjs` (Node shim mapping + Wasm
  pool write); anti-vacuous `--corrupt-input deadzone|merge`.
- Feature-off bytes unchanged: tiny no-input `.libyte` 108 B sha256
  `d15544cb...`; `web/lila.wasm`/`runtime/wasm.wasm` 983,715 B sha256
  `cd8f1030...`. Untested here: real browser keyboard/Gamepad API events and
  real mobile touch hardware (shim logic + Wasm integration covered in Node).

## [Unreleased] - 2026-12-20 (Godot-parity Slice 1: `.lilascene` scene format)

### Added

- Human-readable `.lilascene` scene format (TOML, `version = 1`) with a tree
  model, named error codes with `file:line`, canonical save path, and bake
  into ordinary `.libyte`; schema in `docs/SCENE_FORMAT.md`, example
  `demo/sample.lilascene` (3 parented nodes, 2D/2D/3D, visual + gameplay
  fields).
- `lilac scene check|dump|save <file> [-o out] [--corrupt-scene]`,
  `lilac build <file.lilascene>`, `lilac build --scene <file.lilascene>`, and
  the compile-time `.lila` directive `scene_file "file.lilascene"`. Runtime
  never parses scene text; existing `.lila` syntax and render/FORGE manifests
  are unchanged.
- `demo/scene_game.lila` (scene-built) and `demo/scene_hand.lila` (hand-built
  twin) demonstrate bit-exact parity: same 882-byte `.libyte`, final state
  hash `0x5c9be5630b553b47`, and byte-identical 36,878-byte PPM.
- `scripts/test_scene_format.sh`: **PASS 22 FAIL 0**, covering canonical
  round-trip, baked state/render parity, all 14 named `E_SCENE_*` errors,
  `--corrupt-scene` anti-vacuous sabotage, and unchanged no-scene baseline
  (tiny `.libyte` 108 B; runtime wasm 983,715 B; head pin `990e444`).

### Gates

- `cargo test --release`: 406 lib + 195 bin pass, 0 failed, 2 ignored;
  `test_state_gate.sh`: 90/90 + 9/9; `test_fp_rules.sh` PASS;
  `render_gate.sh --strict`: ALL GREEN (124 goldens, zero drift);
  `test_scene_format.sh`: PASS 22 FAIL 0. `runtime/` and `web/lila.wasm`
  unchanged from `990e444`.

---

## [Unreleased] - 2026-12-20 (Slice 6: horizon occlusion, FMA cleanup, hygiene)

### Added

- Road-gate horizon occlusion in front of the Mosaic kernel
  (`runtime/src/turbo_boot.zig`, `runtime/src/runner.zig`): per-row conservative
  ray-distance lower bound (`row_min_t`) and a row-group skip when the row's
  bound is strictly farther than every lane's current nearest hit. Seed 7,
  300 frames: **5,011,547 row-group calls rejected** (16,705.2/frame; non-mesh
  1,827,433, mesh triangle rows 3,184,114; 40,092,376 lane tests). 5-run frame
  time (min/median/max): shadow-off total **8.0070 -> 7.9592 ms** (spread
  1.5540 -> 1.1457), kernel **2.6745 -> 2.4815 ms** (spread 0.4440 -> 0.2419),
  shadow-on total **9.3591 -> 7.7982 ms**. 0 differing pixels in 6 of 6 frames
  (0/150/299 x seeds 7 and 8) against the HEAD runner; no golden re-recorded.
  `--corrupt-occlusion` disables the pass; new `[8b]` anti-vacuous leg in
  `scripts/test_turbo_rush_full.sh` (Turbo PASS 44 FAIL 0).
- Root `LICENSE` (MIT, Copyright (c) 2026 Sanad Issa) and root `.gitattributes`
  (`lila_engine/compiler/vendor/** linguist-vendored`).

### Changed

- FMA render cleanup: `localFastRsqrt1` in `turbo_boot.zig` now reuses lane 0
  of the generated `gen.mqFastRsqrtFma` (one definition, not two); comments in
  `turbo_boot.zig` and `compiler/src/opt/render_modern.rs` clarify the historical
  name and mul/add Newton steps (not fused FMA). Emitted Zig/WGSL, `OP_FMA_F32`,
  auto-FMA contraction and all hashes unchanged. A real-fused-FMA cleanup was
  dropped because WGSL has no bit-stable fma and it would change output.
- Rebuilt tracked default `runtime/runner`, `runtime/wasm.wasm` and
  `web/lila.wasm` from the updated runtime.

### Gates

- `cargo test --release`: 401 lib + 195 bin pass, 0 failed, 2 ignored;
  `test_state_gate.sh`: 90/90 + 9/9; `test_fp_rules.sh` PASS;
  `render_gate.sh --strict`: ALL GREEN (124 goldens, zero drift);
  `test_lila_ssa_abi.sh` PASS 30/0; `test_shim_sim.sh` PASS 19/0;
  `test_ts_completeness.sh` 76/76 + fuzz 500/500; `test_shim_webgl.sh` PASS
  26/0; `test_shim_2d_audio.sh` PASS 35/0; `test_ssa_ctx_opt.sh` PASS 35/0
  (internal Turbo PASS 44/0); `test_ts_realworld.sh` PASS (realworld 60/60,
  fuzz 500/500, turbo 1/1, sabotage 1/1, named-error 2/2, timing median
  738.1 ms);
  `test_second_transpiled_game.sh` PASS 46/0; `test_turbo_rush_full.sh` PASS
  44/0 (seed 7 `0xDB342CDA8A7A521B`, seed 8 `0xFB0F6724AA8A5746`, rollback
  step60 `0xFE2CEDB0389895A5`, step61 `0x4CCEB308ED97C6AE`, RG10 0-diff);
  `test_wasm_diff.sh` ALL GREEN (31 checks, 21 carts, 630 samples, movie);
  `test_omniopt_gfx.sh` PASS 17/0.

---

## [Unreleased] - 2026-12-19 (OmniOpt v2.62 integration)

### Added

- `tools/omniopt/` holds Sanad's OmniOpt/SOUL v2.62 source as a separate
  crate/tool: `soul/` (binary `soul`), its `rust/crates/omniopt-vdp/` path
  dependency, upstream manifests/WORKLOGs and the exact LILA `.ll` pair
  fixtures (`kernels/renderTileVecCore.ll`, `kernels/shadeHit.ll`). It stays
  outside the engine cargo workspace, so `compiler` totals stay 401 + 195.
- `scripts/test_omniopt_gfx.sh`: runs soul's 191-test release suite and
  selftest, `gfx-synth` on the LILA pair and Mosaic corpus kernels (`meshlet`,
  `raster`) for `wgsl` and `wasm-simd`, checks the real Mosaic WGSL rejection
  by the `.ll`-only frontend, asserts unchanged-pipeline invariants (no path
  references, state 90/90 + 9/9, render gate ALL GREEN), and has two
  anti-vacuous sabotage legs (corrupted kernel input, tampered emit verdict).
  Result: **PASS 17 FAIL 0**.
- `docs/OMNIOPT.md` documents what the tool is, how to run it, where it
  lives, the per-kernel results and what is not wired.

### Changed

- `.gitignore` ignores the `lila_engine/tools/omniopt-scratch/` build scratch
  and the tool's `target/` outputs.
- No engine render-path code, spec or generated renderer changed. No kernel
  is wired: soul's gate leaves the LILA pair incumbent standing (no Tier-1
  collapse candidate) and soul's frontend accepts only `.ll`/built-in kernel
  ids, rejecting direct WGSL input; accepted Mosaic corpus kernels are
  reconstructed demo kernels, not our generated Mosaic WGSL.

---

## [Unreleased] - 2026-12-19 (Slice 5)

### Added

- `liblila_hal`: 15 entry points in `runtime/src/lila_hal.zig` with matching
  C (`hosting/include/lila.h`, `runtime/src/lila_c.zig`) and WASM
  (`runtime/src/wasm.zig`) exports, declared in `spec/render_spec.toml`
  (`group = "hal"`, `public = true`, regenerated ABI files via `cargo build`):
  `init`, `version`, `submit_meshlets`, `submit_analytic`,
  `submit_hud_glyphs`, `submit_2d_quads`, `present_rgba`,
  `play_spatial_voice`, `pull_audio`, `read_input`, `step_tick`,
  `state_hash`, `snapshot_size`, `snapshot_save`, `snapshot_load`.
  `docs/LILA_HAL.md` documents every call, record layout, guarantees and a
  minimal host loop. Integer-only rasterizer/audio, 256-command presentation
  queue, 16 spatial voices, rollback snapshots.
- `liblila_dom` (`runtime/src/dom_2d.zig`) stays layered on shared pure
  helpers from `lila_hal.zig` (`glyphRows`, `inputDown`, `inputPressed`,
  blend/fixed-pixel conventions); DOM selectors and ABI unchanged.
- `liblila_sim` bridge for JS carts (`runtime/src/dom_js.zig` +
  `runtime/src/astar_core.zig`, also used by `vm21.astar`): lazy global
  `liblila_sim` with `gridCircle`, `gridBox` and `astar` backed by
  `spatial_grid.Grid` and deterministic 8-way A*; lazy global resolution
  keeps the startup heap layout and golden Turbo state hashes identical.
- Second transpiled game `demo/front/ts_kestrel_run.ts`: 445-line top-down
  lane shooter KESTREL RUN using `Map`, `Set`, closures, pooled particles,
  Canvas2D drawing, WebAudio oscillator/gain graph, `liblila_dom_input` and
  `liblila_sim.gridCircle`/`gridBox`/`astar`. General `scripts/js_front.mjs`
  DOM shim lowering emits raw `dom_canvas_*`/`dom_audio_*`/`dom_input_*`
  intrinsics and hidden arrays only when the shim is used; non-shim carts
  keep byte-identical output.
- Gate `scripts/test_second_transpiled_game.sh`: 300 frames, 4-tier
  bit-exact hashes, 4 KiB Merkle root, rollback parity on WASM + native C,
  HAL presentation/audio parity, >=4 colour clusters with no blank/white
  frames, deterministic 4-tier WAV, anti-vacuous sabotage legs, and
  median-of-5 timing with spread. Result: **PASS 46 FAIL 0**.

### Changed

- `scripts/test_ssa_ctx_opt.sh` `dom_2d.zig` size pin updated 49300 -> 49316
  bytes after layering on `liblila_hal`; 2D/audio state, audio and 360-PPM
  hashes remain byte-identical.
- `scripts/wasm_dom_aux.mjs` honors `LILA_WASM` for alternate engine builds.
- Rebuilt tracked default `runtime/runner`, `runtime/wasm.wasm` and
  `web/lila.wasm` from the updated runtime.

---

## [Unreleased] - 2026-12-19 (Slice 4)

### Added

- General JS/TS lowering for real-world code: optional chaining `?.`,
  nullish coalescing `??`, array/object nested destructuring with defaults
  and rest, call/new spread and array spread, `sort(comparator)` total-order
  enforcement, and `try`/`catch`/`finally` + `throw` via op48/op49 exception
  cells with targeted reachability guards. `Number()` hex/exponent,
  `parseFloat` exponents, `parseInt` radix validation, `Number.toString(radix)`,
  and lazy `Math.imul`/`clz32`/`fround`/`trunc`. Unsupported constructs raise
  named `E_TS_*` errors in `ts_general.rs`.
- New gate `scripts/test_ts_realworld.sh` with 60 realistic programs under
  `demo/ts_realworld/`, four-tier equality (Zig VM, WASM, C AOT, LLVM AOT),
  differential fuzz 500, Turbo Rush pinned hashes, anti-vacuous wrong-lowering
  sabotage, named-error checks, and median-of-5 timing with spread.
- `docs/SLICE6_JS_ABI.md` documents op48/op49, lazy Math builtins,
  conversions, and sort total-order/stability. Rebuilt tracked
  `runtime/runner` and `runtime/wasm.wasm` = `web/lila.wasm`.

### Changed

- `scripts/test_ts_completeness.sh` default/minimum `FUZZ_N` is 500 (was 250)
  and supports `TS_COMPLETENESS_ONLY_FUZZ=1` early exit. Turbo Rush `.lila`,
  `.libyte`, and state hashes stay byte-identical (targeted guards and
  legacy f32-exact literal band).
- `scripts/test_ssa_ctx_opt.sh` anti-vacuous DFE-off WebGL probe builds via
  the legacy path without `LILAC_FORCE_GENERAL_TS=1`; strict forced-general
  now rejects its object literal with `E_TS_OBJECT_LITERAL`. Assertion
  (1280 B before vs 715 B after) is unchanged. `front/mod.rs` keeps legacy
  `E_GLSL_*` diagnostics instead of replacing them with `E_TS_*`.

---

## [Unreleased] - 2026-12-17

### Fixed

- AST-mirror constant folding no longer folds loop conditions from pre-loop
  values of variables assigned in the loop body (`Stmt::While` invalidates
  body-assigned names before folding the condition), fixing the Turbo Rush
  `while (more != 0.0f) { ... more = 0.0f; }` miscompile that turned the loop
  unconditional. The Turbo `.libyte` is byte-identical to the all-off
  baseline (489,539 B).
- Display epilogue `/255` colour scaling bug: `pixelCtx`, `runMulti` and
  `pixel8` in the hand-written `runtime/src/display_epilogue.zig` / `.wgsl`
  evaluated `clamp01(gr*255+d) / 255`, so clamp01 ran in 0..255 code space,
  returned at most 1.0, and the final `/255` collapsed every colour to near
  zero (regression pin before: flat `(16,16,16)`, default `(16,16,16)`).
  Corrected grouping is `clamp01((gr*255+d) / 255)` (vector and WGSL match);
  after: flat `(156,200,229)`, default `(148,200,229)`. `spec/render_spec.toml`
  only declares epilogue order/default, so no generated file or opcode was
  edited. The WGSL twin now uses residual-refined `div_rn`/`sqrt_rn` because
  WGSL `/` is only guaranteed to 2.5 ULP and `sqrt` to 2 ULP (the restored
  full-range values exposed 2 last-ULP byte crossings); byte parity is now
  0 diff over 900000 bytes and 0 diff over 300000 RG10 words (`first=0xC0000000`),
  with the new `probe_epilogue_rg10.zig` exercising `pixel8`. Added regression
  test and `/255` sabotage leg. No state golden changed (90/90 + 9/9).
- WebAudio shim PCM now reaches engine audio output: the 44100 Hz integer
  mixer's 735-sample frames recorded in `dom_2d.zig` aux PCM are pulled by
  `audio.pull` (host statics outside `c.mem`, reset on init and timetravel
  restore) without changing the legacy audio hash or state. Runner output is
  a real mono 16-bit `game.wav`; `test_shim_2d_audio.sh` verifies header,
  sample count, RMS/peak and 4-tier byte identity (360 frames -> 529244 B,
  264600 samples, RMS 0.367040, peak 0.687500, FNV `1278BE90ADBCB27B` ==
  `audio_hash`) and asserts a `+1 LSB` `pullPcm` sabotage fails.

### Added

- Whole-program optimizer `compiler/src/opt/ssa_ctx.rs` over verified LILA-SSA
  (plus AST mirror): dead-function elimination + unused WebGL/Canvas2D/Audio/
  DOM shim method removal, cross-basic-block constant folding, strict IEEE
  f32 FMA contraction (bit-equality proven; conservative dynamic rules), DCE,
  and shim/Mosaic-kind inventories. Probe `.libyte`: WebGL 1280 -> 715 B,
  Canvas2D 1112 -> 550 B, Audio 1022 -> 595 B; Turbo Rush 225 fns with 910
  folds / 935 dead insts; 77 TS conformance files with 274 folds / 7 FMA;
  `lilac ssa --opt` reports per-pass counts.
- Automatic Mosaic kernel specialization by emitted primitive kinds
  (`lilac render --modern-only`, `LILA_NO_MOSAIC_SPEC=1` disables): Turbo
  kernel Zig 108,853 -> 39,061 B (-64.12%), WGSL 30,266 -> 19,445 B
  (naga-valid), single-kind kernels SDF 18,965 B / mesh 19,474 B / glyph
  17,778 B; `regenerate_turbo_render.sh` and shipped
  `runtime/src/turbo_rush_render.zig` regenerated; 2D-quad-only `dom_2d.zig`
  49,870 -> 49,300 B. Output bit-identical across old/new renderers
  (Turbo RGB/state, 2D/audio 360 frames state/audio/PPMs; ReleaseFast
  2D/audio 0.1773 ms/frame, median 63.82 ms / 360f, spread 10.75). Automatic
  pruning also removes the unused `MqMeshlet` helper from 8 meshless
  `render_gate` fixtures (-28 lines each).
- New gate `scripts/test_ssa_ctx_opt.sh` with exact-size, fold/FMA, speedup
  (median of 5 with spread; ReleaseFast transpiled bench 1431.18 ms after vs
  1970.18 ms before = 1.3766x / 37.66%), anti-vacuous disabled-pass copies
  and corrupted-folded-constant sabotage legs, plus standing four-runtime
  300-frame seeds 7/8 + rollback and TS conformance gates.
- Rebuilt tracked `runtime/runner` (12,742,960 B) and `runtime/wasm.wasm` /
  `web/lila.wasm` (974,015 B, sha256 `6857880a...e46e`).

- WASM `simd128`: enabled `-mcpu=generic+simd128` in `scripts/build_engine.sh`,
  `scripts/test_wasm_fresh.sh` (approved edit) and the other wasm build/probe
  scripts; rebuilt tracked `runtime/wasm.wasm` and `web/lila.wasm` (974447 B,
  sha256 `6c562424...124f2e`). `test_wasm_diff.sh` ALL GREEN (630 samples
  zero diffs + movie arm), `test_turbo_rush_full.sh` PASS 40 FAIL 0 with
  unchanged seed 7/8 hashes, Merkle roots, rollback and RG10 0-diff. Web frame
  time (60 frames, 512x384, median of 5 idle runs with spread): before
  **14.4240 ms/frame** (13.4980..17.8781, spread 4.3801), after
  **13.9949 ms/frame** (12.5941..15.7967, spread 3.2026), rows/fnv/state
  identical (`rows=863 fnv=A50D85A135CDE603 state=F6165DBF096B0082`).

- LILA-SSA Slice 1 full Turbo Rush hardening: new gate
  `scripts/test_turbo_rush_full.sh` (PASS 40 FAIL 0) runs the exact unmodified
  175236-byte `turbo_rush_source.html` (sha256 `b331a246...b396`) through
  JS frontend -> verified LILA-SSA -> lilac -> 4-tier 300-frame chains (seeds
  7 and 8 identical across Zig VM/WASM/C AOT/LLVM AOT), 4 KiB Merkle roots,
  rollback parity, frame-150 regions, visual sanity, RG10 0-diff, sabotage
  legs, Slice 1 subsystem checks (start menu, 6 swatches/paints, default and
  custom CSV quiz state machine, CSV/TSV parser, traffic car/truck, coins,
  ramps, magnet pickup timer, Wrecked summary), timing median of 5 with spread
  (runner 1207.56 ms, WASM node 3733.65 ms) and memory KB (`mem_kb=8192.0`,
  `heap_kb=785.3`). General additions: CSS flex/grid/scroll layout,
  `:nth-child` selectors, `clamp()/min()/max()` folding, regex engine,
  `JSON.parse/stringify`, recursive dynamic DOM query/class collection,
  UTF-8/code-point pixel wrapping, computed-property cache, and deterministic
  `--js-events` / `--js-dom-dump` / `--js-dom-dump-samples` debug hooks in
  `runner.zig`/`dom_js.zig`. Legacy `scripts/test_turbo_rush_mosaic.sh` stays
  green.
- LILA-SSA Slice 6: general browser-JS pipeline and `liblila_dom`
  DOM/WebGL/JS runtime — `scripts/js_front.mjs` (Acorn parser, general
  HTML/JS -> `.lila`, no game-specific names/heuristics), `runtime/src/dom_js.zig`
  (DOM/CSS/Canvas2D/WebAudio/WebGL/events/rAF helper behind DOM_OP selector 65,
  documented in `docs/SLICE6_JS_ABI.md`), `runtime/src/dom_gl.zig` (software
  WebGL/GLSL node renderer), compiler checker/scope/retype/codegen/LILA-SSA
  and GLSL subset extensions, general `engine.init` dom resets, 1 MiB blob
  staging in WASM/C hosts, and the incremental-Merkle dirty-page fix for pages
  that become active after a dynamic heap growth. Runner `--hashes-out`,
  `--js-ppm`, `--js-ppm-frame`, `--js-ppm-samples`; `wasm_diff.mjs`
  `LILA_WASM`/`--hashes-out`/full dump; `lila_aot_diff.c` aligned ABI hashes
  and movie input; RG10 probe/WGSL evaluator support for the game FS
  varyings/uniforms. Gate `scripts/test_turbo_rush_mosaic.sh` PASS 31 FAIL 0
  on the exact unmodified 175236-byte `turbo_rush_source.html` (sha256
  `b331a246c15f4bc316c4de04b0b63d3eb7fca8d5605aa6e6761b804be659b396`):
  300-frame seeds 7 and 8 all 300 chain lines identical across Zig VM, WASM,
  C AOT, LLVM AOT (seed 7 final `0xFED85A2040BD17E9`, seed 8
  `0x77528E726D34AF20`), AOT two-pass interp == AOT, 4 KiB Merkle roots
  `0xB41727FC628492B1`/`0xEB2F3C5B558995AF` tree==full over 1930 windows,
  rollback step60 `0xE524C3BBC8900FC9` / step61 `0x14132AEF408B3270` on
  WASM and native C ABI, 21/21 frame-150 512x384 pixel-region checks (actual
  source sky `#9ED9F5`; spec `#72B6E8` count 0 documented), 11 sampled frames
  0 blank/white with 72..82 clusters, game FS RG10 0-diff first
  `0xC94341DB`, WGSL literal and source-colour/sha sabotage legs landed,
  timing median of 5 runner 1183.77 ms / WASM node 3506.94 ms with spread.
  Legacy S3 gate preserved as `scripts/test_turbo_rush_mosaic_s3.sh`
  (HUD font decoder reads shared `font5x7.zig`); `test_lila_ssa_abi.sh`
  E_SSA_STACK negative case uses register 70000 under the raised 65536 bound.
- LILA-SSA Slice 5 (Sanad part 3): `liblila_dom` deterministic Canvas 2D,
  WebAudio and Input shims — new `runtime/shims/liblila_dom_2d_audio.ts`
  (`liblila_dom_canvas`/`liblila_dom_audio`/`liblila_dom_input`) and
  `runtime/src/dom_2d.zig`: Canvas2D fillRect/strokeRect/fillText/arc/
  roundRect/linear+radial gradients/colors+alpha/save-restore transforms with
  2D quads -> meshlet.Row10 OutArena stream -> display_epilogue present to
  64x48 `__dom_state` FB; shared `font5x7.zig` 95-glyph font (engine glyph5x7
  delegates); WebAudio gain/oscillator/buffer-source/destination graph with
  integer synthesis (core.SIN_LUT Q15, wrapping u32 phases, 735 samples/tick,
  start/stop timing, FNV-1a 64 audio hash) on the audio v2 synth contract;
  deterministic input beginFrame key/pressed/touch phase + requestAnimationFrame
  /nowMs; hidden `__dom_aux[11264]` array; DOM_OP selectors 26..64 (no new
  opcode/ABI) wired through frontend/checker/scope/retype/codegen/LILA-SSA;
  runner `domaux:` probe; env movie/aux dump in `lila_aot_diff.c`;
  `scripts/wasm_dom_aux.mjs`; gate cart `ts_dom_2d_audio_shim.ts`; new gate
  `scripts/test_shim_2d_audio.sh` (PASS 28 FAIL 0; 360-frame 4-tier hash
  `BE3F076B310B0511`, Merkle root `7EFB079B9BB5832C` windows 458, audio hash
  `1278BE90ADBCB27B` across tiers, rollback `CC31AC41425E5158`/step61
  `F54BC9394A842D0C`, visual 360/360 clusters 21..22 glyph_bad=0, RG10
  0-diff `D7857CE8`, sabotage text/audio/input landed and failed checks,
  timing median runner 97.90 ms / node 225.98 ms). Preexisting
  `display_epilogue.pixel` `/255` bug recorded in WORKLOG.md for Slice 7
  audit (not fixed in Slice 5).
- LILA-SSA Slice 4 (Sanad part 3): `liblila_dom` deterministic WebGL ->
  Mosaic shim + GLSL subset compiler — `compiler/src/opt/glsl.rs` compiles a
  GLSL subset to f32 Mosaic nodes and naga-validated WGSL with named
  `E_GLSL_*` errors (`lilac glsl`); new `DOM_OP` bridge opcode 0xFE07 in
  `spec/render_spec.toml`; frontend/SSA wiring for `dom_*` calls and hidden
  `__dom_state`/`__dom_prog` arrays; `runtime/src/dom_webgl.zig` implements
  buffers/shaders/programs/attribs/uniforms/drawElements/drawArrays,
  viewport/clear, depth+cull, 10-byte meshlets in OutArena, Unit Rotor vertex
  path, SAT soft shadows, bloom+ACES epilogue, 64x48 frames; runner PPM
  capture; typed `liblila_dom_webgl.ts` shim and `ts_dom_webgl_shim.ts` cart;
  WGSL vs Zig `@Vector(8,f32)` RG10 parity gate `scripts/test_shim_webgl.sh`
  (PASS 26 FAIL 0; 360-frame 3-tier hash `F1855753891FFF79`, Merkle root
  `1CB0E584CE4D41C5` over 458 windows, rollback `4EA44BFFA084D7B2`, visual
  360 frames with >=16 clusters, 0 blank/white, RG10 0-diff and sabotage legs).
- LILA-SSA Slice 3 (Sanad part 3): general TS/JS lowering —
  `compiler/src/front/ts_general.rs` mechanically lowers classes/inheritance/
  virtual dispatch, closures with upvalues, `Float32Array`/`Uint16Array`/
  `Uint8Array` (bounds-checked), `switch` fallthrough/default, `for-of`,
  `for-in`, `do-while`, labeled break/continue, early returns and arrays/
  pools into bounded LILA and verified LILA-SSA; unsupported constructs fail
  loudly. `codegen::gen_ssa` now consumes the verified `Module` directly
  (local-slot register allocation, phi copy optimization, flat CFG dispatch,
  helper pruning); legacy carts keep byte-identical old codegen. 76
  conformance TS cases + 250 deterministic differential fuzz programs + a
  360-frame 3-tier cart (`hash 34DDCD4E950CF633`, Merkle root
  `DF1E240444FD9EA5`, 458 windows, rollback `EDD07D2805616F70`), 5/5
  sabotage legs and timing median of 5 with spread in new gate
  `scripts/test_ts_completeness.sh` (PASS).
- LILA-SSA Slice 2 (Sanad part 3): `liblila_sim` deterministic bridge —
  `runtime/shims/liblila_sim.ts`, `runtime/src/sim_shim.zig`, and six
  generated extended opcodes (0xFE01..0xFE06, tier "bridge") for SplitMix64
  RNG, fixed 60 Hz clock, zero-libm FMA math, SpatialGrid queries, A*,
  3D rigid-body/car physics and move_and_slide. Host `Math.random`,
  `Date.now`, `performance.now`, `Math.sin/cos/atan2/exp/pow` route to the
  bridge; physics snapshot trailer extends LSA1 images only when active.
  LILA-SSA lowering covers arrays, special spawn fields, spatial/A* and
  phys statements/builtins via `Native` instructions. Gate
  `scripts/test_shim_sim.sh` PASS 19 FAIL 0: 360-frame Zig VM / C AOT /
  LLVM AOT / WASM end hash `0x49DD8909759AC503`, Merkle root
  `FB1060E22F2F0682` (458 windows), WASM+native rollback parity
  `0x8889FA159887C0E4` (physics trailer 1,344 B), sabotage legs landed,
  timing median of 5 with spread.
- LILA-SSA Slice 1 (Sanad part 3): `compiler/src/lila_ssa.rs` — canonical
  versioned binary (`LSSA` v1) + JSON (`"format":"LILA-SSA"`) typed SSA
  interchange IR (typed registers, `f32`/`q32_32`, `f32_fma` ->
  OP_FMA_F32, `canon_f32` store discipline, generational `u32` handles),
  mechanical `.lila`/`.ts` lowering, and `lila_ssa::verify()` static
  verifier with named `E_SSA_*` diagnostics (dominance, types, Phi
  completeness, canonF32 stores, bounded arena/stack/handles). New CLI
  verb `lilac ssa` (`--format bin|json`, `--out`, `--verify`).
- Slice 1 SimArena ABI: bounded generational `u32` handle table in
  `runtime/src/sim_arena.zig` (16-bit index / 16-bit generation, 4096
  slots, 64 KiB max allocation, zeroing free, fixed-size O(1)
  snapshot/restore) with 10,000-cycle + rollback parity tests in
  `runtime/src/test_sim_dynamic.zig`.
- Gate `scripts/test_lila_ssa_abi.sh`: identical `.lila`/`.ts` SSA +
  `.libyte` + AOT C/header/LLVM hashes, 16 named `E_SSA_*` rejections,
  10,000-cycle handle alloc/free + rollback parity, 360-frame 3-tier
  (Zig VM / C+LLVM AOT / WASM) state-hash + 4 KiB Merkle root parity,
  WASM cart rollback parity and anti-vacuous sabotage legs (PASS 30
  FAIL 0).

### Changed

- Performance (part 2 wrap-up): final run report added at
  `docs/PERF_RUN_2026-12-17.md` with every slice measurement, rejected
  experiments, output proof and final gate results. Final wasm 12.994 ms
  (113.644 -> 12.994, cut 100.650 ms, 8.75x); final native single
  21.4659 ms and multi 7.0189 ms. Final code head `da1d739`; all gates
  green including wasm_fresh.
- Performance (part 2 slice 31): wasm box-fast rows with the eye outside
  the vertical Z face (above or below, clearance > 0.6), inside one side
  slab and outside the other use a top/side fast trace: one division for
  the vertical face entry, a second division only for the side entry when
  needed, same strict math and FAR/limit checks, and full-trace fallback
  in a 0.001 boundary band. Covers the 4 remaining box-fast rows (all
  non-top box-fast calls). Final built wasm measured 13.096 -> 12.994 ms
  in separate processes over 41 pairs (pair-delta -0.080, 29/41 faster).
  Deferring the side-direction check was worse and rejected. Native path
  unchanged; recheck noisy/neutral. FNV and rows unchanged; state hashes,
  all gates and PPM proofs green.
- Performance (part 2 slice 30): wasm box-fast rows whose eye is above
  one face with the eye inside the other two slabs use a one-division
  top-face trace (same strict top-entry math, FAR/limit checks, and
  full-trace fallback in a 0.001 boundary band). Covers about 74% of
  box-fast row calls. Final built wasm measured 13.299 -> 13.047 ms in
  separate processes over 41 pairs (pair-delta -0.257, 29/41 faster).
  Hull padding, span caching, far-plane hull clipping and dead cone
  removal were neutral or worse and rejected. Native path unchanged;
  recheck neutral. FNV and rows unchanged; state hashes, all gates and
  PPM proofs green.
- Performance (part 2 slice 29): wasm box rows build the convex hull of
  their projected clipped box points; group bucket construction narrows
  each box row's x span per pixel row from the hull before adding it to
  bucket lists, so groups the projected box cannot reach never test the
  row. Final built wasm measured 14.348 -> 13.781 ms in separate
  processes over 41 pairs (pair-delta -0.572, 37/41 faster). Per-row
  lane-range trim and a per-group hull test were rejected. Native quiet
  recheck was neutral on single and multi. FNV and rows unchanged; state
  hashes, all gates and PPM proofs green.
- Performance (part 2 slice 28): early return 1.0 in `shadowVisS3` when
  all eight soft-shadow taps lie beyond one side of the map, group-local
  hit/texture/sabotage counters flushed once per 8-pixel group, and a
  single-advance ground blob node walk without duplicate next stores.
  Final built wasm measured 14.455 -> 14.216 ms in separate processes
  over 41 pairs (pair-delta -0.246, 36/41 faster). Native quiet recheck
  was neutral on single and faster on multi (pair-delta -0.241, 9/13).
  FNV and rows unchanged; state hashes, all gates and PPM proofs green.
- Performance (part 2 slice 27): fast mip-7 (1x1) texture shortcut in
  the bilinear repeat sampler, const sun direction table, `shadeHit`
  shadow flag argument, zero-global blob grid fast path, and tighter
  conservative blob ellipse/footprint margin (1.0001, still safe
  against f32 rounding). Final built wasm measured 14.443 -> 14.269 ms
  in separate processes over 41 pairs (pair-delta -0.228, 30/41
  faster); native quiet recheck also faster (single pair-delta -0.335,
  multi -0.785, 11/13 each). Per-channel and two-entry tone cache
  variants stayed neutral and were dropped. FNV and rows unchanged;
  state hashes, all gates and PPM proofs green.
- Performance (part 2 slice 26): per-frame shadow row cache shared by
  the shadow map, parallel prep and native shadow pool job; removed
  duplicate row-radius/light-space work and the redundant shadow
  kernel sqrt; hoisted build-loop clamps and terms; cached setup basis
  and bloom casts; wasm-only near-to-far row order (distance-squared
  shell sort) with exact row-id tie checks in both winner loops. Final
  built wasm measured 15.287 -> 14.782 ms in separate processes over 41
  pairs (pair-delta -0.678, 41/41 faster). FNV and rows unchanged;
  state hashes, all gates and PPM proofs green.
- Performance (part 2 slice 25): wasm box slab trace now assigns the
  first axis bounds directly, exits early when `lo` reaches the current
  lane winner, and uses ordered compare branches instead of strict
  `@max`/`@min`; wasm shade/tone clamps use `wmax`/`wmin` ordered
  compares while native keeps `@max`/`@min`. Final built wasm measured
  24.281 -> 15.653 ms in separate processes over 41 pairs (pair-delta
  -8.380, 41/41 faster); 21 pairs 23.500 -> 15.342 ms (pair-delta
  -8.164, 21/21 faster). FNV and rows unchanged; state hashes, all gates
  and PPM proofs green.
- Performance (part 2 slice 24): interval tone reuse on wasm with
  precomputed exact tone byte bounds (replaces the slice 23 exact-bit
  table), precomputed soft shadow diagonal and removed redundant ready
  check, fixed sun direction and comptime albedo table, and simplified
  the wasm box lane winner update. Final built wasm measured
  24.385 -> 24.063 ms in separate processes over 41 pairs (pair-delta
  -0.294, 29/41 faster) and 24.262 -> 23.881 ms in a second 41-pair run
  (pair-delta -0.384, 32/41 faster); in-process pair-delta -0.489
  (62/101). Same FNV and rows; state hashes pass; all gates and proofs
  green.
- Performance (part 2 slice 23): 256-entry exact-bit tone cache on
  wasm, removal of the always-false dead-row check in the group loop,
  and a precomputed box-fast row flag. Final built wasm measured
  26.245 -> 24.520 ms in separate processes over 41 pairs (pair-delta
  -1.780, 41/41 faster; 21 pairs -2.009, 20/21). Same FNV and rows;
  state hashes pass; all gates and proofs green.
- Performance (part 2 slice 22): scanline sky tone cache on wasm,
  fused scalar tone byte, and a shorter box trace scalar tail. Final
  built wasm measured 26.660 -> 25.664 ms in separate processes over
  41 pairs (pair-delta -0.982, 37/41 faster; 21 pairs -0.885, 19/21).
  Same FNV and rows; state hashes pass; all gates and proofs green.
- Performance (part 2 slice 21): lane shading and soft shadow cuts.
  Lazy albedo, unique tap-coordinate conversions in the wasm soft shadow
  query, unrolled fast texture blend, and exact power-of-two visibility
  scaling. Final built wasm measured 27.635 -> 27.102 ms in separate
  processes over 41 pairs (pair-delta -0.402, 27/41; 21-pair run -0.934,
  14/21); same FNV and rows; state hashes pass; all gates and proofs
  green.
- Performance (part 2 slice 20): sign-branch slab test in the wasm box
  trace. Final built wasm measured 31.670 -> 25.834 ms in-process
  (pair-delta -6.025, 200/201) and 32.917 -> 26.092 ms in separate
  processes over 41 pairs (pair-delta -6.095, 40/41; 21-pair run -5.765,
  21/21); same FNV and rows; state hashes pass; all gates and proofs
  green.
- Performance (part 2 slice 19): drop the `bid` lane array (use the hit
  distance as the sentinel) and skip the redundant row-cull bounds test
  on wasm. Final built wasm measured 34.911 -> 34.137 ms in-process
  (pair-delta -0.695, 132/201) and 33.299 -> 32.901 ms in separate
  processes over 41 pairs (pair-delta -0.081, 22/41; 21-pair run -1.135,
  15/21); same FNV and rows; all gates and proofs green.
- Performance (part 2 slice 18): reorder the wasm box slab trace axes to
  x, z, y and return early between axes when the interval is empty or out
  of range. Web wasm `lila_turbo_frame` measured 38.147 -> 34.023 ms
  in-process (pair-delta -3.845, 193/201) and 36.744 -> 32.473 ms in
  separate processes (pair-delta -3.730, 20/21, same FNV and rows);
  native code path unchanged, single/multi totals within noisy spread;
  all gates and proofs green.
- Performance (part 2 slice 17): remove the per-lane cone test pass from
  the wasm box fast lane loop; every lane runs the slab trace directly.
  Web wasm `lila_turbo_frame` measured 41.300 -> 40.449 ms in-process
  (pair-delta -0.664, 144/201) and 37.673 -> 37.232 ms in separate
  processes (pair-delta -0.511, 13/21, same FNV and rows); native code
  path unchanged, single/multi totals within noisy spread; all gates and
  proofs green.
- Performance (part 2 slice 16): skip the fog divide, clamp and lerp for
  wasm hits with `bt <= 130`, where the fog factor is exactly zero. Web
  wasm `lila_turbo_frame` measured 44.728 -> 42.887 ms in-process
  (pair-delta -0.688, 120/201) and 36.768 -> 35.941 ms in separate
  processes (pair-delta -0.782, 16/21, same FNV and rows); native code
  unchanged, single/multi total within noisy spread; all gates and proofs
  green.
- Performance (part 2 slice 15): skip the blob shadow union-box bounds
  test when the frame has no global blob bodies; the cell grid bounds
  check alone is exact. Web wasm `lila_turbo_frame` measured 40.618 ->
  38.567 ms (pair-delta -1.588, 154/201 in-process pairs, same FNV and
  rows); separate-process p10 38.161 -> 37.694 ms; native single/multi
  total stayed within spread; all gates and proofs green.
- Performance (part 2 slice 14): pack blob shadow cell entries into one
  `BlobBody` struct array and pack the body row plus next link into one
  `u32`, so each node step reads one entry block and one link word. Web
  wasm `lila_turbo_frame` measured 41.282 -> 39.130 ms (pair-delta -1.329,
  153/201 in-process pairs, same FNV and rows); native single total
  -0.225 ms, multi total -0.168 ms; all gates and proofs green.
- Performance (part 2 slice 13): reuse the computed wasm shadow tap
  coordinates in the slow border loop and unroll its eight taps; remove
  the wasm `any_box` pre-scan before the box kernel shadow query. Web wasm
  `lila_turbo_frame` measured 37.640 -> 37.409 ms (pair-delta -1.160,
  14/21 process pairs, same FNV and rows); all gates and proofs green.
- Performance (part 2 slice 12): remove the wasm box winner `bc`/`bk`
  stores and read the row in the shade loop, precompute glyph screen rects,
  compute shadow fast tap offsets from `rt`/`rtd`, precompute the sun
  direction cache, and hoist the S3/shadow flags. Web wasm
  `lila_turbo_frame` dropped from 39.978 to 39.029 ms (-0.95 ms, 22/25
  pairs, same FNV and rows); native paired once: single total -0.455 ms,
  multi total -0.617 ms; all gates and proofs green.
- Performance (part 2 slice 11): bucket glyph rows by their exact cell
  rect, add the `n_always == 0` row pick, scalarise wasm shadow taps,
  simplify the scalar box trace test, and drop redundant tone clamps.
  Web wasm `lila_turbo_frame` dropped from 43.303 to 40.754 ms (-2.55 ms,
  22/25 pairs, same FNV and rows); all gates and proofs green.
- Performance (part 2 slice 10): scalarise the wasm kernel shadow
  precompute and fuse fog, ACES and transfer writes into the main lane
  loop and empty-sky bloom loop. Web wasm `lila_turbo_frame` dropped from
  42.259 to 40.979 ms (-1.28 ms, 12/13 pairs, same FNV and rows); native
  inline gain not confirmed on the noisy machine; all gates and proofs
  green.
- Performance (part 2 slice 9): add a wasm-only scalar identity-box fast
  path with dead-lane cone culling, and inline the hot sun/alb/ACES/transfer
  helpers. Web wasm `lila_turbo_frame` dropped from 46.085 to 41.583 ms
  (-4.50 ms, 7/7 pairs, same FNV and rows); native single shade improved
  modestly (-0.24 ms pair delta, 6/9 runs); all gates and proofs green.
- Performance (part 2 slice 8): add a wasm-only scalar ACES tone and
  transfer path (native keeps the vector path). Web wasm `lila_turbo_frame`
  dropped from 51.422 to 47.942 ms (-3.48 ms, 5/5 pairs, same FNV and rows);
  native single-thread unchanged within spread; all gates and sabotage PPM
  proofs green.
- Performance (part 2 slice 7): make the texture atlas one contiguous
  block on wasm and always use the raw-pointer fast RGB sampler. Web wasm
  `lila_turbo_frame` dropped from 113.644 to 49.174 ms (-64.47 ms, 5/5
  pairs, same FNV and rows); native timing unchanged, all gates green.
- Performance (part 2 slice 6): empty-bucket groups skip ray setup, array
  init and the kernel, and shade sky plus bloom directly with a one-vector
  tone map when no bloom reaches the group; guarded the batched kernel
  shadow query with any_box. Quiet paired medians 8.1368 -> 6.5085 ms
  multi (-1.63 ms) and 24.8167 -> 20.9649 ms single (-3.85 ms); slice 5's
  vector texture blend loser was dropped in 7c4573f. All state, pixel and
  sabotage pins unchanged.
- Performance (part 2 slice 5): exact texture raw-word vector blend, fast
  RGB leaf and exponent-only LOD; vector precomputed soft-shadow and batch
  kernel-shadow queries; packed blob cell stamp with per-entry arrays;
  sky-only group fast path; shadow worker overlap with fixed setup. Final
  paired medians 8.5045 -> 7.8420 ms multi (move 0.66 ms, below slice 4's
  0.836 ms quiet spread, so marginal) and 25.3931 -> 25.4038 ms single;
  all state, pixel and sabotage pins unchanged.
- Performance (part 2 slice 4): 4-lane vector ACES/transfer and fog,
  shadow soft-tap skip at zero visibility, shift-only texture repeat
  sampling, linked-list blob grid with ellipse/cell reject, cached identity
  box row normals, and a persistent futex worker pool for render and
  parallel shadow-map bands. Paired same-load median 14.44 -> 10.89 ms/frame
  (-24.6%); single-thread 29.80 -> 27.88 ms (-6.4%); all state, pixel, audio
  and sabotage pins unchanged.
- Performance (part 2 slice 3): identity-rotor box kernel fast path,
  inlined soft-shadow taps, vectorized lane setup/tone map, fast texture
  repeat sampling/LOD, tighter blob grid and cached group buckets. Paired
  same-load median 13.92 -> 10.79 ms/frame (-22.5%); single-thread 39.40 ->
  27.97 ms (-29.0%); all state, pixel, audio and sabotage pins unchanged.
- Performance (part 2 slice 2): turbo_rush box rows now use exact
  near-plane-clipped box screen bounds instead of falling into the
  always-test list. Box kernel calls drop 7.3x and the 5-run median falls
  from 20.22 to 12.37 ms/frame; state, pixel and audio pins are unchanged.
- Performance (part 2 slice 1): `turbo_rush_s3` renders independent
  scanlines in parallel on native (atomic work queue, capped at available
  CPUs, `--threads 1`/`LILA_NO_THREADS` opt-out; wasm stays sequential).
  Output is bit-identical. Measured 5-run median 59.26 -> 19.91 ms/frame
  (2.98x) with all state, pixel and audio pins unchanged.
- SimArena carve complete: the v93 bump/transient scratch moved from the
  pool tail of `c.mem` to OutArena `.transients`; `code`, `extra`, `stream`,
  `spatial_grid` and `transients` are permanently outside the hashed 2 MB
  image. Carve gate covers all five with sabotage legs. Goldens re-blessed
  with zero hash change; `freeze_goldens.sh --check` verifies the manifest.
- Two-byte opcode escape: wire `0xFE` is `OP_EXT` followed by an 8-bit
  sub-opcode (`0xFE00..0xFEFF`, 256 slots); `SHADOW_CASTERS` moved to
  `0xFE00` via the spec, `0xFF` stays `FUSE0`, hot single-byte ops are
  unchanged. Extended carts are wire v20; old carts stay byte-identical.
- Test & asset harness enforced: `scripts/preflight_harness.sh` checks all
  36 test suites, render gate files, run_diff fixture sources,
  `demo/forge_multirig/multirig.bin` (1184 B pinned sha256) and the golden
  manifest; it runs at the start of `build_engine.sh`, `render_gate.sh`
  and `run_diff.sh`, so missing files fail loudly. `ZIP_CONTENTS.md` now
  documents the required harness and `git archive` export.

## [1.0.0] - 2026-12-15

### Added

- SimArena carve: `CODE`, `EXTRA` and `STREAM` moved to `OutArena`; only
  `SimArena[0..sim_used]` is hashed (`e718134`).
- Capsule rolling damping and wheel spin/steer visuals (`a60dc00`).
- `turbo_rush_s3` cart with textures, soft PCSS shadows, deterministic 3D
  audio and a live glyph HUD (`b7cb038`).
- Runtime test suites restored and extended (`a60dc00`, `b7cb038`).
- Release packaging: MIT licence, `.gitattributes`, this changelog and
  version 1.0.0.

### Known limits

- No `OP_EXT`: all 255 opcode bytes are used (`0x00`..`0xFE`; `0xFF` is
  `FUSE0`).
- Live ALSA playback is untested; this environment has no sound card.
- The car has no joints.

---

## Appendix C — `WORKLOG.md` in full
# F5a Job 2 negative result — native f32 DF kernels built, measured, reverted

- **What was built**: `runtime/src/fmath32_{df,trig,invtrig,explog,misc}.zig`
  (48-bit f32 double-float kernels for all 17 f32 transcendentals, with no
  binary64 value/op; explicit `ffast.fmaRaw32`; f32 add/sub/mul/div/sqrt/
  comparisons already direct locked ffast f32 hardware ops). `fmath64.zig` f32
  entry points routed to these kernels behind `F2_KERNELS`; fallback
  `fb.*F32` when off. Reverted in full because it bought nothing and cost size
  and speed: the 48-bit DF pair does more work than one hardware f64 evaluate
  plus exact RNE narrowing, while f32 accuracy was already 34/34 <=0.5 ULP.
- **Accuracy (mpmath, 20,000 inputs/op, edges included)**: 34/34 rows <=0.5
  ULP. f32 worst ULP: sin 0.499989, cos 0.499979, tan 0.499999, asin 0.499991,
  acos 0.499952, atan2 0.499976, exp 0.499983, exp2 0.499999, log 0.499961,
  log2 0.499971, pow 0.500000 displayed (`over_0.5=0`), sinh 0.499988,
  cosh 0.499995, tanh 0.499979, hypot 0.499901, cbrt 0.499992, fmod 0.000000.
  All 17 f32 rows changed 0 bits vs the f64 route (bit fixture `rows=34
  total_changed=9391`; only F4's fixed f64 rows asin 526, acos 4747, atan2
  3027, hypot 1091). Accuracy was already perfect before Job 2.
- **Per-op f32 vs f64 speed (ReleaseSafe, 200 frames, 5 interleaved pairs,
  shared noisy VM; medians and all five f32-f64 pair deltas in ms)**:
  sin f64 78.88 / f32 89.90 ms = 1.14x [-4.70 +30.12 -3.40 +64.75 +12.23];
  cos 68.60 / 86.61 = 1.26x [+1.14 +7.81 +21.00 +25.97 +15.92];
  exp 80.53 / 81.83 = 1.02x [+9.72 +13.83 -20.00 +10.20 +5.30];
  log 65.33 / 68.96 = 1.06x [+3.63 -19.01 -0.32 +5.91 +6.62];
  pow 76.00 / 104.89 = 1.38x [+14.50 +19.16 +10.14 +34.96 +37.59].
  No f32 op got a speed gain; every median was equal or slower than f64.
- **Gate ratio before/after**: `test_fmathex_speed.sh` on the F4/Job 1 tree
  was 2.08x (on 434.2 ms / off 209.1 ms, noisy); with Job 2 it was 3.48x
  (on 327.6 ms / off 94.2 ms, pair-delta +241.6 ms), above the 3.0x target
  F2a bought, under the 4.0x fail bar. The new f32-vs-f64 sabotage leg also
  landed and failed at 8.97x (`F32F64_SPEED_FAIL op=exp`), but the shipped
  ratios themselves show no gain.
- **Wasm cost**: F2_KERNELS on grew 1,173,527 B -> 1,224,329 B (+50,802 B);
  on/off delta 44,881 B -> 95,683 B; FP_NATIVE on 1,224,329 B / off 1,244,789 B
  (delta 20,460 B). Fresh Wasm twins grew to 1,224,329 B.
- **Decision**: revert Job 2 only, keep Job 1 gate re-runs and everything from
  `ecde168`. The revert commit restores the tree to `ecde168` except this
  record. No gate assertion was loosened, no golden hash moved.

# Slice 12a reset under the 3-strike rule

Gate: `scripts/test_lights_shadow.sh` (lights half).
Failing assertion: `FAIL: sabotage runner build failed`, after `PASS: SABOTAGE lights landed`.
Expected: the sabotaged temporary runner builds and then fails the lit probe check.
Real: the Zig build of the sabotaged runner failed, so the anti-vacuous leg could not run.

Root cause: the sabotage patch replaced `lit_q = lightSum(hp, best.n);` with `lit_q = 0; // SABOTAGE lights` inside a block that still declared `const hp = ...;`. In Zig an unused local constant is a compile error, so the temporary runner did not compile. The light law and the lit probe values were correct (sphere `(255,53,53)`, box `(47,205,62)`, mesh `(52,105,255)`, terrain `(210,195,60)`); the sabotage patch was wrong because it left `hp` unused.

Slice 12a is reset. The next attempt will be split into smaller slices.

# Slice 14c-2 — Vorbis PCM decode (native-only, fixed-point)

- Implemented `runtime/src/vorbis.zig` (streaming decoder, one packet at a
  time, overlap-add tail state, no whole-PCM buffer) and the checked-in
  fixed-point tables in `runtime/src/vorbis_twiddle.zig` (`COS_Q22[8192]`
  Q22, `FLOOR_DB_Q24[256]` Q24, `WINDOW_*_Q20` half-windows Q20). All decode
  arithmetic is integer: spectral/residue Q20, floor Q24, floor apply
  `(res*floor + 2^23) >> 24`, IMDCT Q20*Q22 accumulated i64 then
  `(acc + 2^26) >> 27` -> Q15, window/overlap `(a*w1 + b*w2 + 2^19) >> 20`
  -> Q15, clamp i16. 44.1 kHz returns `E_VORBIS_BAD_RATE`; unsupported
  features return named errors (`E_VORBIS_UNSUPPORTED_FLOOR0`,
  `E_VORBIS_UNSUPPORTED_CODEBOOK`, `E_VORBIS_UNSUPPORTED_FEATURE`, ...).
- `lilac forge ogg --decode <in.ogg> -o <out.wav>`: `runtime/src/vorbis_c.zig`
  is built by `compiler/build.rs` into a PIC static Zig library (`-O
  ReleaseFast -fPIC`) linked into `lilac`. Writes 16-bit PCM WAV at stream
  rate; birdsong -> 144,000 frames / 288,044 B / sha256 `2002c543...`; stereo
  fixture -> 4,800 frames / 19,244 B / sha256 `d21b0938...`.
- Added `ogg_file "file.ogg"` bake (`__ogg_dataN` GARR cells: cell 0 length
  then packed little-endian 4-byte words), Lila builtin `ogg_decode_load`
  using existing `OP_PHYS_BODY` selector 35 (VM + C AOT + LLVM AOT), native
  bridge `runtime/src/vorbis_rt.zig`, and `runner --ogg-decode-out`. No new
  opcode in `spec/render_spec.toml`; mixer/effects/`c.mem` untouched.
- Decoder is native-only behind `OGG and !isWasm()` inside the existing
  bridge comptime block; Wasm OGG off/on stay byte-identical at 14c-1 pins
  (`1,081,598 B / 32a23fd8...` and `1,082,237 B / b3169db6...`). Native OGG
  off links no decoder strings (gate checks absent `E_VORBIS_UNSUPPORTED_FLOOR0`).
- Fixture `tests/audio/stereo_couple.ogg`: 5,011 B sha256 `25593a4e...`,
  first 4,800 stereo frames of CC0 `tests/audio/music.wav`, soundfile/libvorbis
  Vorbis encode. Reference comparison soundfile 0.14.0 / libsndfile 1.2.2 /
  numpy 2.5.5: birdsong max abs 1, RMS 0.499229, corr 0.999999893411;
  stereo max abs 2, RMS 0.539869, corr 0.999999998328.
- `scripts/test_vorbis_decode.sh`: PASS=25 FAIL=0 SKIP=0, including cross-
  runtime Zig/C/LLVM hashes and 3 asserted sabotage legs (floor peak 0;
  overlap tail and stereo coupling skipped both change the WAV sha), all
  markers landed before compile.
- Root cause note: a separate new `comptime {}` block in `lila_aot_bridge.zig`
  changed the Wasm binary layout even when its branch was false; folding the
  native export selection into the existing 14c-1 comptime block restored
  both Wasm pins byte-for-byte.

# Slice 14c-3 — Ogg playback through the mixer ABI + output sink

- `audio_clip_load` accepts baked `__ogg_dataN` blobs (cell 0 length + `OggS`
  magic) as well as `.lilawav`. Native Ogg load streams packets directly into
  the bounded mixer sample store via `vorbis.decodeOggToSamples()` (no whole
  PCM intermediate, no new opcode/wire version; existing `OP_PHYS_BODY`
  selector 32). Cap: `MIX_CLIP_SAMPLES = 131,072` i16 samples shared across
  8 clips (65,536 stereo frames / 131,072 mono frames); overflow returns -2
  and prints `E_AUDIO_CLIP_CAP`; decode failure returns -3 + `E_VORBIS_*`.
- `compiler/src/codegen.rs`: `audio_play` uses the 14a mixer selector 30 when
  the cart bakes `__wav_dataN` or `__ogg_dataN`; Ogg-only carts previously
  fell into the legacy D1 player (returned -1).
- Ogg goes through the same Q8.8 bus gains, low-pass, delay and soft clip.
  Fixture `tests/audio/audio_ogg_fx.lila` (stereo_couple.ogg on three FX
  buses) renders 15,360 stereo frames / 61,484 B, peak 25,331, sha256
  `c0879b7f2cd22430e6a31b94f1c9dc543cca1fd2a5ddc243a95d5755f302e4b1` on
  Zig = C AOT = LLVM AOT.
- `runtime/src/audio_sink.zig` + runner `--audio-sink null|capture:<wav>|alsa`
  (and `alsa:<device>`): consumes the exact 256-frame mixer block also fed to
  `--audio-render`. Capture sink writes byte-identical 48 kHz stereo WAV
  (same sha `c0879b7f...`). ALSA is dynamically loaded, 48 kHz S16_LE stereo,
  256-frame blocks, behind `AUDIO_SINK` profile knob (default off); missing
  lib/device prints `E_AUDIO_NO_DEVICE` and keeps the game running. Sink does
  not touch `c.mem`; state hash stays `0x0EE8340D99DBA6FF` with sink off, null,
  missing ALSA, and across Zig/C AOT/LLVM AOT/Wasm.
- Device sink leg is a named **not-verified** leg on this headless cloud CPU:
  no `/dev/snd`, no `libasound.so.2`; no listening test or real ALSA playback
  was possible. No-device error path and capture proof passed.
- Wasm with AUDIO+AUDIO_FX: OGG playback off 1,085,212 B, on 1,085,947 B
  (+735 B detection only; decoder is native-only). Existing default 14c-2
  Wasm pins unchanged. Playback-off native runner object links no `E_VORBIS_*`
  decoder strings (dead-feature strip).
- Timings 128x96, 60 frames, `audio_ogg_fx.lila`, 5 runs each: sink off median
  2.200 ms (min 2.133, max 4.047, spread 1.914); sink on (`--audio-sink null`)
  median 2.146 ms (min 2.109, max 2.185, spread 0.076). Delta -0.054 ms <
  last spread: no speedup claim.
- Gate `scripts/test_ogg_playback.sh`: PASS=41 FAIL=0, three asserted sabotage
  legs landed before compile/run and were caught: skip bus gain sha
  `9e7fd28a...`, skip FX stage sha `b990c7a4...`, byte-swapped sink capture
  sha `6703aeaa...` != offline `c0879b7f...`. Folded into `test_audio.sh`.
- Fixed root causes during bring-up (no strike reset needed): (1) Zig inferred
  `u9` for `@min(..., 256)` in the sink block count, so `n * 4` panicked with
  integer overflow; typed `n: usize`. (2) The sink capture writer was switched
  to streaming mode after that fix. (3) Wasm build pulled `std.debug.print`
  through `Io.Threaded`; guarded the WAV cap print behind `!isWasm()`. (4) The
  dead-strip check initially matched the shared WAV cap string
  `E_AUDIO_CLIP_CAP`; narrowed it to `E_VORBIS_*` decoder strings.
- Final gate run (one at a time): `cargo test --release` 446 + 195 passed,
  0 failed, 2 ignored; `test_state_gate.sh` 90/90 hashes + 9/9 snapshots;
  `test_fp_rules.sh` PASS; `render_gate.sh --strict` ALL GREEN;
  `test_audio.sh` all green (D1 PASS, audio14 PASS=30, audio_fx PASS=48,
  Vorbis PASS=25, Ogg playback PASS=41, 0 FAIL); `test_ogg_parse.sh` PASS=58
  FAIL=0; Wasm-pin scripts: `test_input_actions.sh` 51/0,
  `test_scene_format.sh` 22/0, `test_editor_gizmo.sh` 19/0,
  `test_editor_shell.sh` 26/0, `test_time_travel.sh` 17/0,
  `test_dev_reload.sh` 20/0, all with engine Wasm `1,081,598 B` /
  `32a23fd8...` unchanged; no 3-strike reset needed.

# Slice 14d-1 — Ogg Opus container and header parse only

- Implemented `runtime/src/opus.zig` on top of the existing `ogg.zig` page
  reader/CRC (no second Ogg reader): OpusHead (version 0..15, channels,
  pre-skip, input rate, output gain, mapping family 0/1/255 with stream and
  mapping bounds), OpusTags (vendor length/string, comment count and lengths),
  and an audio-packet TOC scan (config 0..31, stereo flag, frame-count codes
  0..3, 48 kHz frame sizes 120/240/480/960/1920/2880, summed duration, packet
  length vs frame-count checks, <=120 ms per packet). Granules compare with
  the sum per audio page; the last page may trim at most the last packet's
  duration. Named errors: `E_OPUS_BAD_MAGIC`, `E_OPUS_BAD_VERSION`,
  `E_OPUS_BAD_CHANNELS`, `E_OPUS_BAD_MAPPING`, `E_OPUS_BAD_TAGS`,
  `E_OPUS_TRUNCATED`, `E_OPUS_BAD_PACKET`, `E_OPUS_BAD_GRANULE`; Ogg faults
  keep `E_OGG_*` names (`E_OGG_BAD_CRC` for the CRC fixture).
- Shared parser is exposed to the compiler through `runtime/src/opus_c.zig`,
  built into static `libopus_parse.a` by `compiler/build.rs`; `lilac forge
  opus --info <file>` prints channels, input sample rate, pre-skip, packets,
  total_frames_48k, toc_config, mapping_family, first_granule, last_granule.
  `opus_file "x.opus"` now bakes raw bytes to `__opus_dataN` (cell 0 length,
  packed little-endian words; max 4), validated at build time. No new opcode
  or wire-version change.
- Fixture `tests/audio/opus_music.opus`: 7,295 B sha256
  `34593252d36280a0676335c6fd613f60d5882ee4922a9239b3e316beca799f24`,
  built locally with the existing venv soundfile 0.14.0 / libsndfile 1.2.2
  (OGG subtype OPUS) from CC0 `tests/audio/music.wav` repeated 4x (19,200
  stereo frames, 48 kHz). Facts: version=1 channels=2 pre_skip=312 rate=48000
  gain=0 mapping_family=0 vendor_len=11 comments=0 pages=4 packets=21
  total_frames_48k=19680 toc_config=31 first_granule=12480 last_granule=19512.
  Nine derived error fixtures in `tests/audio/errors/opus_*.opus` cover all
  six named Opus errors, bad packet, bad granule and bad page CRC.
- `OPUS` knob default false in `engine_config.zig` and `engine_profiles.sh`
  (`opus` override); Wasm export `lila_opus_probe` only under comptime OPUS
  inside the existing bridge comptime block. Wasm SIMD off 1,081,598 B /
  `32a23fd8...` (unchanged default pin), on 1,084,722 B /
  `de12293031c6fb086d69ee6edcbe43f28ffa7c4d23d3f8cca7e40a268433d41c`
  (+3,124 B); off has no `lila_opus_probe` export and no `E_OPUS_*` strings.
  State hash stays `0x0EE8340D99DBA6FF` at tick 5 on Zig, C AOT, LLVM AOT,
  Wasm off/on; mixer/FX/c.mem untouched; no timings taken.
- Gate `scripts/test_opus_parse.sh`: PASS=74 FAIL=0 after fixing one test
  harness bug (the bake SRAM check compared SRAM slot numbers directly with
  array cell indices; slots 0..4 now map to cells 0,1,2,4,1824; the baked
  cells were correct). Three asserted sabotage legs landed before compile
  and were caught: skip TOC code-1 even-length check, force pre-skip to 0,
  and skip CRC in `ogg.zig` on `opus_bad_crc.opus` (accepted rc=0).
  Folded into `scripts/test_audio.sh`.
- Not implemented in this slice: Opus PCM decode, mixer playback, listening;
  Wasm OPUS on carries parse/probe only.
- Final gate sweep (one at a time): `cargo test --release` 449 lib + 195 bin
  passed, 0 failed, 2 ignored; `test_state_gate.sh` 90/90 hashes + 9/9
  snapshots; `test_fp_rules.sh` PASS; `render_gate.sh --strict` ALL GREEN;
  `test_audio.sh` all green (D1 PASS, audio14 30/0, audio_fx 48/0, Vorbis
  25/0, Ogg playback 41/0, Opus parse 74/0); standalone `test_ogg_playback.sh`
  41/0; standalone `test_ogg_parse.sh` 58/0; six Wasm-pin scripts:
  `test_input_actions.sh` 51/0, `test_scene_format.sh` 22/0,
  `test_editor_gizmo.sh` 19/0, `test_editor_shell.sh` 26/0,
  `test_time_travel.sh` 17/0, `test_dev_reload.sh` 20/0, all with engine Wasm
  `1,081,598 B` / `32a23fd8...` unchanged. Existing state/render goldens
  unchanged. No 3-strike reset; only one test-harness bug (SRAM slot vs cell
  index) fixed on the first Opus gate run.

# Slice 14d-2a — Opus entropy core (range decoder + CELT tables)

- Implemented `runtime/src/opus_range.zig`: integer-only RFC 6716 / libopus
  compatible range decoder (`init`, `decode`, `decodeBin`, `update`,
  `bitLogp`, `icdf`, `uint`, raw backward `bits`, Laplace and `tellFrac`).
  The `icdf` loop now follows `do { t = s; s = table[++ret]*ext; } while
  (d < s); val = d - s; rng = t - s;` exactly.
- Added checked-in fixed-point CELT tables in
  `runtime/src/opus_celt_tables.zig`: eBands, logN400, eMeans Q4, predictor and
  beta coefficients, eProbModel, band allocation, cache tables, TF/spread/
  bit-interleave tables, window120 Q15, cosine Q15, exp2 Q30, PVQ U table and
  the two small tables `log2FracTable` and `exp2Table8`. No floating point is
  used in the decode path. Tables were converted once offline from libopus
  constants and are fixed data.
- `runtime/src/opus_celt_core_test.zig` reads the real fixture
  `tests/audio/opus_music.opus` (7,295 B, sha256 `34593252...`), extracts its
  first audio packet (packet 2, 469 B, TOC `0xfc`), pins the first 24 payload
  bytes, and checks the range decoder bit for bit against the libopus trace:
  `tell=1`, 12 `bitLogp(1)` results `111111001011`, `icdf(spreadIcdf,5)=2`,
  final `tell=14`; table invariants are also asserted.
- Gate `scripts/test_opus_celt_core.sh` (folded into `scripts/test_audio.sh`):
  **PASS=6 FAIL=0**. Two anti-vacuous legs patch a temp source copy, assert
  the marker is present before compile, and require the sabotaged test to
  fail: (1) `icdf-short` changes `if (d >= s)` to `if (true)` with marker
  `SABOTAGE_ICDF_SHORT_LANDED`; (2) `bitlog-invert` negates `d < s` with
  marker `SABOTAGE_BITLOG_INVERT_LANDED`. Both landed before compile and both
  were caught by a test mismatch.
- Not implemented in this commit: CELT PCM decode (`opus_celt.zig`),
  SILK/hybrid `E_OPUS_UNSUPPORTED_MODE`, reference PCM comparison, and
  `scripts/test_opus_decode.sh`. Mixer wiring, timings and Wasm size remain
  for 14d-2b. No engine source or binary changed; existing golden hashes and
  Wasm pins are unchanged.

# Slice 14d-2b — CELT decode to PCM (fixed-point)

- Implemented `runtime/src/opus_celt.zig`: mapping family 0, mono/stereo,
  CELT configs 16..31 (20 ms config 31 and 10 ms config 30 in the fixture,
  long/short blocks, transient TF, allocation, band energy/shape, PVQ,
  stereo merge, anti-collapse, denormalise, inverse MDCT via checked-in
  `cosMdctQ15`, window/overlap-add, postfilter comb, de-emphasis, pre-skip
  and stop trim, de-interleave). Its `Decoder.decodePacket()` streams one
  packet at a time into the caller's bounded `[]i16` slice; it holds only
  per-channel overlap state and frame scratch, never whole-stream PCM.
  Configs 0..15 return `error.UnsupportedMode`; `errorMessage` formats
  `E_OPUS_UNSUPPORTED_MODE(config=N)` and the decoder keeps `last_config`.
- Fixed-point path only (integer helpers, no float in the decode path).
  `runtime/src/opus_range.zig` `uint()` widened the temporary `nbits` from
  `u5` to `u6` so valid 32-bit `ft` values (`EC_ILOG=32`) do not trap;
  existing range-core tests are unchanged and still pass.
- Bring-up root causes fixed without a reset (all verified against the
  Python fixed-point prototype and then PCM): direct MDCT block layout
  (`mem[o+60+NB-1-p]`, mirror block loop, `-((S+16384)>>15)`); anti-collapse
  threshold shift `-(depth<<7)`; allocation `trim_offset` uses signed `>>6`
  (not unsigned divide); `bitexact_log2tan` uses `FRAC_MUL16` and `ilog`
  (not `ilog2`); `bitexact_cos` returns `1+x2b` not `1+v`.
- New `runtime/src/opus_decode_probe.zig` reads an Ogg Opus file with
  `ogg.Reader` + `opus.parse`, decodes packets into a 131,072-i16 bounded
  store, writes raw s16le PCM and prints `channels/ frames/ samples`.
  Reference PCM was produced by Python soundfile 0.14.0 / libsndfile 1.2.2
  decoding `tests/audio/opus_music.opus` (19,200 stereo frames, 48 kHz,
  21 packets) and checked in as `tests/audio/opus_music_ref.pcm` (sha256
  `31f18388b6297a3f6ae95ac8ce5fefd4c9cb6692e3e2926a906af2382c999bfc`).
- Reference numbers vs soundfile: music 19200 stereo frames, max abs diff
  **5**, RMS diff **1.374583**, correlation **0.999999989449**, first PCM
  `[-107,-107,506,506]` vs ref `[-108,-108,504,504]`. Container difference
  stated plainly: soundfile/libopus already applies the same 312-sample
  pre-skip and 19512 granule end trim to 19200 frames; output gain is 0; no
  pre-skip/gain tuning was added. Residual is fixed-point rounding.
- Additional real fixtures (libopus v1.4 encoder + soundfile decoder, refs
  pinned by sha256): mono CELT 20 ms `tests/audio/opus_mono.opus` / ref
  `opus_mono_ref.pcm` -> 1608 mono frames, max abs **3**, RMS **1.303697**,
  corr **0.999999984583**; low-bitrate transient stereo CELT
  `opus_transient.opus` / ref `opus_transient_ref.pcm` -> 7368 frames, max
  abs **2**, RMS **0.444229**, corr **0.999999899807** (tighter bounds catch
  the anti-collapse sabotage).
- SILK/hybrid fixture set: 16 real libopus-encoded Ogg Opus fixtures
  `tests/audio/errors/opus_silk_c00.opus` .. `opus_silk_c15.opus` covering
  configs 0..15 (SILK NB/MB/WB 10/20/40/60 ms and Hybrid SWB/FB 10/20 ms;
  each pinned by sha256 and checked for its real first-packet TOC config).
  Each returns exactly `error[E_OPUS_UNSUPPORTED_MODE(config=N)]`.
- Gate `scripts/test_opus_decode.sh` (folded into `scripts/test_audio.sh`):
  **PASS=28 FAIL=0**. Uses pure-stdlib `scripts/check_opus_decode.py`.
  Three sabotage legs copy the decoder to a temp dir, assert markers land
  before compile, require the sabotaged probe to run, then require the
  checker to reject its PCM: skip overlap-add tail (`x2=0`, corr 0.9889),
  zero pre-skip trim (corr 0.6293), skip anti-collapse (transient RMS
  0.9036 > 0.8 / max abs 8 > 4). Not implemented here (14d-2c): mixer
  wiring, `__opus_dataN` buses/FX, `--audio-render`/capture, three-runtime
  WAV pins, timings, Wasm size on/off.
- Final gate sweep, one at a time: `cargo test --release` 449 lib + 195 bin
  pass, 0 failed, 2 ignored; `test_state_gate.sh` 90/90 hashes + 9/9
  snapshots; `test_fp_rules.sh` PASS; `render_gate.sh --strict` ALL GREEN
  (tracked `build/render_gate` temp edits restored); `test_audio.sh` rc=0
  (D1, audio14 30/0, audio_fx 48/0, Vorbis 25/0, Ogg playback 41/0, Opus
  parse 74/0, Opus celt core 6/0, Opus decode 28/0); standalone
  `test_ogg_parse.sh` 58/0, `test_ogg_playback.sh` 41/0, `test_opus_parse.sh`
  74/0, `test_opus_celt_core.sh` 6/0; six Wasm-pin scripts
  `test_input_actions` 51/0, `test_scene_format` 22/0, `test_editor_gizmo`
  19/0, `test_editor_shell` 26/0, `test_time_travel` 17/0, `test_dev_reload`
  20/0 with existing Wasm pins unchanged. Existing golden hashes are
  unchanged; state hash stays `0x0EE8340D99DBA6FF` at tick 5. No existing
  gate assertion was loosened; only `opus_range.zig` `uint()` widened a
  temporary `nbits` type from `u5` to `u6` for valid 32-bit `ft`.

# Slice 14d-2c — Opus mixer playback, WAV pins, timings, Wasm size (Slice 14 end)

- Added `runtime/src/opus_rt.zig`: native-only Ogg Opus clip decode into the
  bounded 131,072-i16 `MIX_CLIP_SAMPLES` store, streaming one packet at a
  time with `opus_celt.Decoder`; no whole-stream PCM buffer. `audio.zig`
  detects baked `__opus_dataN` blobs (OggS + `OpusHead`), returns -2 with
  `E_AUDIO_CLIP_CAP` on overflow and -3 with the named `E_OPUS_*` error on
  decode failure. `compiler/src/codegen.rs` includes `__opus_dataN` in the
  `audio_play` mixer route. Wasm keeps only the detection branch and returns
  -3; decode stays native-only like Vorbis.
- New fixtures `tests/audio/audio_opus_plain.lila`, `audio_opus_fx.lila`,
  `audio_opus_cap.lila`, `audio_opus_bad.lila`, and `opus_cap.opus`
  (23,987 B, sha256 `189e71a8...`, 144,000 samples > cap).
- Pinned 128x96 60-frame WAVs (15,360 stereo frames, 61,484 B): plain sha256
  `8c4ab503fbde5d5f6076c4d755b8dafafa3739e1a1ffe41c22ca12cb68127b55`
  (peak 14,447, nonzero 30,652); FX sha256
  `d0644ff0ffe2b0dc5adde8556f45b579d01a8ef668ecaad9c0b03929dd6c9797`
  (peak 25,263, nonzero 30,702). Zig = C AOT = LLVM AOT for both WAVs and
  both capture sinks; capture bytes equal offline `--audio-render` bytes.
- `scripts/test_opus_decode.sh` now **PASS=76 FAIL=0** (`scripts/check_opus_playback_probe.py`
  holds WAV/SRAM probes and wiring patches). Existing three decode sabotage
  legs pass. New asserted wiring legs: skip FX on Opus (`2aed40cf...` != pin)
  and drop last partial block (`7347dafb...` != pin). Cap fixture returns -2
  `E_AUDIO_CLIP_CAP`; SILK config 0 returns -3
  `E_OPUS_UNSUPPORTED_MODE(config=0)`.
- Wasm AUDIO+AUDIO_FX sizes: OPUS off 1,085,212 B, on 1,088,690 B, delta
  +3,478 B. Wasm on exports parse probe only and has no CELT decoder error
  strings/decode export; default Wasm pins unchanged (OPUS off 1,081,598 B
  `32a23fd8...`, parser-only on 1,084,722 B `de122930...`). Dead-feature
  strip checked on native OPUS-off runner object: no `E_OPUS_*` strings, no
  `lila_opus_probe`, no `opus_celt`/`opus_rt` symbols (`strings` + `nm -a`).
- Timings `audio_opus_fx.lila`, 128x96, 60 frames, 7 alternating runs,
  `turbo total` ms: OPUS off median **1.943** (1.912..2.124, spread 0.212,
  samples `[1.932,2.124,1.943,1.916,1.960,1.912,2.016]`); OPUS on median
  **2.063** (2.022..3.441, spread 1.419, samples
  `[2.204,3.441,2.210,2.063,2.025,2.022,2.055]`). Delta +0.120 ms is below
  the on spread; no speedup claim.
- State hash stays `0x0EE8340D99DBA6FF` at tick 5 on Zig, C AOT, LLVM AOT,
  Wasm with OPUS off/on. No sound card here: listening not possible.
- Final 14d-2c gate sweep, one at a time: compiler `cargo test --release`
  449 lib + 195 bin pass (2 ignored); `test_state_gate.sh` 90/90 + 9/9;
  `test_fp_rules.sh` PASS; `render_gate.sh --strict` ALL GREEN (tracked
  `build/render_gate` restored); full `test_audio.sh` rc=0 (D1, audio14
  30/0, audio_fx 48/0, Vorbis 25/0, Ogg playback 41/0, Opus parse 74/0,
  Opus celt core 6/0, Opus decode 76/0); standalone `test_ogg_parse.sh` 58/0,
  `test_ogg_playback.sh` 41/0, `test_opus_parse.sh` 74/0,
  `test_opus_celt_core.sh` 6/0, `test_opus_decode.sh` 76/0; six Wasm-pin
  scripts `test_input_actions` 51/0, `test_scene_format` 22/0,
  `test_editor_gizmo` 19/0, `test_editor_shell` 26/0, `test_time_travel` 17/0,
  `test_dev_reload` 20/0 with default Wasm pins unchanged.


# Slice 15a — Lua 5.4 subset front end, core

- **Front end**: `compiler/src/front/lua_lex.rs` (line/col tokens),
  `front/lua.rs` (recursive-descent parser, `LTy` inference fixpoint, named
  `E_LUA_UNSUPPORTED_*` errors), `front/lua_lower.rs` (direct lowering to
  `lila_ssa::Module` with typed registers, strict f32 values, loop phis,
  keep-alives for the linear live-interval allocator, closures as
  `closure_N` functions with captured args, table handlers over SimArena
  handles). `.lua` enters through `front::load_source`; the synthetic LILA
  source carries metadata and the prebuilt module sits in
  `Source.prebuilt_ssa`. `compile_source` and `lilac ssa` both verify the
  prebuilt module with `lila_ssa::verify` and skip AST lower/optimizer/DFE.
  Removed the temporary `LUA_DUMP_SSA` debug hook.
- **Number type and limits**: Lua `number` = strict IEEE-754 **f32**. No
  64-bit integer subtype. `//` and `%` use floor on f32 (division/modulo by
  zero returns NaN); global stores and phi inputs are canonicalized with
  `CanonF32`. Constant canonical values skip the extra copy, which also makes
  equivalent `.lua`/`.lila` init code lengths and therefore the FNS start
  table/hash match. `nil`, dynamic string building (`tostring`/`tonumber`/
  non-constant `..`), methods, multiple returns, varargs and bitwise ops are
  named unsupported errors. Named unsupported set includes `GOTO`,
  `COROUTINE`, `METATABLE`, `PCALL`, `ERROR`, `REQUIRE`, `IO`, `OS`, `NIL`,
  `VARARG`, `BITWISE`, `BREAK`, `DYNAMIC_STRING`, `METHOD`,
  `MULTI_RETURN`, with line:column (`E_LUA_UNSUPPORTED_GOTO:1:1`,
  `E_LUA_UNSUPPORTED_PCALL:1:6` checked).
- **Opcode/runtime**: `LUA_OP` (`0xFE0E`, form `u8,u8,u8`, tier bridge) added
  to `spec/render_spec.toml`; regenerated registry/gates/host ABI files via
  `cargo build` (no hand edits). `runtime/src/lua_rt.zig` implements table
  store (4096 B SimArena payload, 16 B header, 12 B entries, cap 340,
  compiler-interned string key ids), floor/math helpers and print bridge;
  `runtime/src/vm.zig` dispatches selectors 0..22 behind comptime `LUA`.
  `LUA` knob defaults **false** in `engine_config.zig` and
  `engine_profiles.sh`. `lua_rt` prints are no-ops on `wasm32-freestanding`
  so the Wasm LUA-on build compiles.
- **Fixtures/outputs pinned** in `tests/lua/`:
  `arith_loop` (35,3,-4,3,-3), `closure_capture` (15,50,30),
  `control_flow` (2,15,6), `functions_recursion` (720,55),
  `generic_for` (26,8), `logic_bool` (10 booleans), `math_string`
  (7,8,4,1024,9,3,8,-3,5,AB,cd,bcd,xyxyxy,65,abc), `numeric_for` (30,30,81),
  `table_array_hash` (100,15,4,15), plus `samehash.lua`/`samehash.lila`.
  Every emitted module prints `verified` through `lilac ssa`.
- **Same-hash proof**: `samehash.lua` and `samehash.lila` give
  **`0x60E229ADD1DADA5D`** at 60 ticks on Zig, C AOT and LLVM AOT (same hash
  with `--noauto --no-audio`, and `0x72CD002A4A205695` without those flags).
  Root cause of the earlier mismatch was the FNS table start offset in c.mem
  (Lua init had extra `CanonF32` copies; same `update` instructions). Skipping
  canon for constant canonical values equalized init code lengths, TLVs and
  FNS metadata.
- **Gate `scripts/test_lua_frontend.sh`**: **PASS=47 FAIL=0**; 10 fixtures
  pinned, all modules verified, exact unsupported codes, `E_SSA_VERSION`
  rejection, same-hash on three runtimes, Wasm off/on, dead-strip proof, and
  three sabotage legs asserted before build: floorMod +1 -> arith_loop
  `[45,3,-4,4,-2]`; string-key table get -> 0 -> table_array_hash
  `[100,0,4,15]`; call arg[1] zeroed -> closure_capture `[5,0,0]`.
- **Wasm size/strip**: LUA off **1,081,598 B**, sha256
  `32a23fd8f19301f43baf953bdb5c6f7e8578787360953fd2dea2c15132087dda`
  (default pin unchanged); LUA on **1,087,195 B**, sha256
  `904bffef2cf1fc911a1dcda98e7fb34e80fc9b8a268e7516235a1b56273f5165`
  (+5,597 B). Dead-strip proof: a LUA-off Wasm build succeeds with
  `lua_rt.zig` replaced by `comptime { @compileError(...) }`, and stays
  byte-identical to the pin, so a game with no Lua does not link the Lua
  runtime.
- **Not verified**: no C#/LSP work in this slice (planned after Lua); no
  real browser/Wasm execution of a Lua cart (Wasm leg is size/strip only);
  no dynamic strings/nil/metatables/coroutines/io/os by design; Lua numeric
  narrowing to f32 is a stated limit (first integer > 2^24 loses precision);
  no compiler fuzz corpus for `.lua` yet.
- **For 15b**: the remaining Lua surface would need runtime string objects
  (dynamic `tostring`/`tonumber`/concatenation), `nil` representation,
  error handling/`pcall`, coroutines, metatables/`__index`, `io`/`os`
  policies, and the LSP stdio JSON-RPC server + VS Code plain folder. The
  existing `LUA` opcode selector space (0..22 used) and `lua_rt` table layout
  can be extended; `nil`/strings need a typed value tag or side table.

- **Final Slice 15a gate sweep (one at a time)**: compiler `cargo test
  --release` 449 lib + 195 bin pass (2 ignored); `test_state_gate.sh` 90/90
  hashes + 9/9 snapshots; `test_fp_rules.sh` PASS; `render_gate.sh --strict`
  ALL GREEN; `test_lua_frontend.sh` PASS=47 FAIL=0; full `test_audio.sh`
  rc=0 (D1, audio14 30/0, audio_fx 48/0, Vorbis 25/0, Ogg playback 41/0,
  opus parse 74/0, celt core 6/0, opus decode 76/0); six Wasm-pin scripts
  `test_input_actions` 51/0, `test_scene_format` 22/0, `test_editor_gizmo`
  19/0, `test_editor_shell` 26/0, `test_time_travel` 17/0, `test_dev_reload`
  20/0 with the default Wasm pin unchanged. Existing golden hashes unchanged;
  state hash stays `0x0EE8340D99DBA6FF` at tick 5.

# Slice 15b — Lua value model: nil tag + interned strings

- **Value model**: `nil` is tag 0 with no payload on the tagged value word
  (tags 0 nil, 1 number, 2 boolean, 3 table handle, 4 string pool index,
  5 function). Dynamic values are SSA pairs `(tag: I32, payload: raw f32
  bits)`; static `Num`/`Bool`/`Table` keep the single-register fast path.
  Dynamic globals are encoded as `name: f32` + `name__tag: s16` in the
  synthetic source; dynamic call arguments pass an extra tag. `t[k] = nil`
  removes the entry and recomputes `#t`; missing keys return nil; indexing nil
  reports `E_LUA_RUNTIME_INDEX_NIL: attempt to index a nil value` (non-table
  `E_LUA_RUNTIME_INDEX_NON_TABLE`).
- **Interned strings**: one compile-time pool baked into the cart cold-data
  trailer as `arr u32[N] __lua_strpool = [...]` (array id 0, zero init
  instructions), cells `[count, offsets[0..count], total_bytes, packed LE
  bytes]`. Fixed type names `nil,number,string,table,function,boolean` occupy
  indices 0..5; user strings follow in lowering encounter order. Identity is
  the pool index (equality and ordering compare indices); `#s` byte length;
  `type()` returns interned names; `print` renders nil and strings. Dynamic
  string building returns `E_LUA_UNSUPPORTED_DYNAMIC_STRING` with line:column
  and is documented in `docs/FRONTENDS.md` as a named gap; no side table and
  no allocator.
- **Tables/bridge**: entries are 16 bytes with `key_kind@0, key@4, val@8`
  unchanged and new `val_tag@12`; header 16 bytes, capacity 255. `LUA_OP`
  selectors 23..36 added: set_tag, get_pay, get_tag, print_value, raw, to_num,
  truthy, check_table, type, str_cmp, str_len, val_eq, len, pad. No new
  opcode/wire version change; Lua off Wasm stays byte-identical to 15a.
- **Fixtures**: added `tests/lua/{nil_global,nil_remove,missing_key,
  string_eq_order,string_len,type_all,print_nil_string,string_index_eq,
  dynamic_string,nil_index_error}.lua`; each of the 8 pinned fixtures has a
  matching `.lila` program (same globals, baked `__lua_strpool`, tuned init
  lengths via `lua_pad`/`call lua_pad(N)` and exact constant pool order).
  Pinned outputs verified on the native Lua-on runner; matching `.lila`/`.lua`
  60-tick state hashes match on Zig, C AOT and LLVM AOT for all 9 pairs
  (`samehash 0x60E229ADD1DADA5D`, `nil_global 0x9080ECE9DE78D5A9`,
  `nil_remove 0x0A2B681AE2A3F076`, `missing_key 0xEE14EBC5AF93414A`,
  `string_eq_order 0xEA8D331522013804`, `string_len 0x234AA42195CA871F`,
  `type_all 0x4EBB3B193333BB66`, `print_nil_string 0xBD92ED2014F92483`,
  `string_index_eq 0x5FDA47D50A83B9EB`).
- **Gate `scripts/test_lua_frontend.sh`**: **PASS=167 FAIL=0**. AOT objects
  now generated for all 9 fixture pairs and linked against one prebuilt
  `runner.o` (fast links). Six sabotage legs assert their marker landed before
  build and change a pinned output: floorMod `[45,3,-4,4,-2]`, string-key
  table get `[100,0,4,15]`, call arg `[5,0,0]`, nil-remove stores nil entry
  `[3,nil,30]`, missing-key returns tag-number zero `[0,number,0,number]`,
  string compare first index byte `[true,true,false,false,2]`.
- **Wasm/strip**: LUA off **1,081,598 B / sha256
  `32a23fd8f19301f43baf953bdb5c6f7e8578787360953fd2dea2c15132087dda`** (pin
  unchanged); LUA on (with string-pool runtime) **1,090,722 B / sha256
  `c13d9be7ae4e7bfe85baae246353adbb118d5962131d10445547c8da99bd33b7`**
  (+9,124 B); pool present keeps the same Wasm artifact (pool is cart
  cold-data); pool-bearing `string_index_eq.libyte` **2,759 B / sha256
  `1fccf93dc9c44a4e5df799c811808cf7b5a9d3946e06c38cbbb587c731b65eb1`**.
  Dead-strip: LUA off builds with `lua_rt.zig` (including all new pool code)
  replaced by `@compileError` and matches the pin byte-for-byte.
- **Timing (no speedup claim)**: 128x96 `tests/particles/particles.lila`,
  60 frames, native ReleaseSafe, 9 alternating runs pinned to CPU 0: Lua off
  median **38.212 ms** (36.845..44.640, spread 7.795); Lua on median
  **38.557 ms** (36.573..42.934, spread 6.361); same state hash
  `0xE80D33E6A7BE5120`. Delta is inside overlapping spreads; no speedup claim.
- **Final Slice 15b gate sweep (one at a time)**: `cargo test --release` 449
  lib + 195 bin pass (2 ignored); `test_state_gate.sh` 90/90 hashes + 9/9
  snapshots; `test_fp_rules.sh` PASS; `render_gate.sh --strict` ALL GREEN;
  full `test_audio.sh` rc=0 (D1; audio14 30/0, audio_fx 48/0, Ogg playback
  41/0, opus parse 74/0, celt core 6/0, opus decode 76/0); six Wasm-pin
  scripts run sequentially, `test_dev_reload.sh` alone:
  `test_input_actions` 51/0, `test_scene_format` 22/0, `test_editor_gizmo`
  19/0, `test_editor_shell` 26/0, `test_time_travel` 17/0,
  `test_dev_reload` 20/0, with default Wasm pin unchanged (1,081,598 B /
  `32a23fd8...`). Golden state hash stays `0x0EE8340D99DBA6FF` at tick 5.
- **Not verified/not started**: LSP/VS Code extension/editor scope not started
  (confirmed for later); pcall/errors, metatables/`__index`, coroutines not
  started; `io`/`os` remain named unsupported errors; dynamic strings remain a
  named gap; Wasm is size/strip proof only (no Wasm Lua cart execution).

# Slice 15c — Lua errors and `pcall`

- **Errors**: Slice 15b's value model is unchanged. `error(value)` raises the
  value (interned string tag 4, number tag 1, table handle tag 3, nil tag 0)
  with the call's line/column; `error(v, 1)` and `error(v, 2)` both work and the
  level is recorded only (never used to build a traceback). `assert(cond, msg)`
  raises the message when `cond` is false/nil, and when true returns all its
  arguments. Runtime-built messages (runtime `..`, `tostring`, `tonumber`) still
  return `E_LUA_UNSUPPORTED_DYNAMIC_STRING` with line:column. `debug`/`debug.*`
  and `traceback` stay named unsupported errors
  (`E_LUA_UNSUPPORTED_DEBUG`, `E_LUA_UNSUPPORTED_TRACEBACK`).
- **pcall/xpcall**: `pcall(f, ...)` returns `true, results...` or
  `false, errvalue`; 15b runtime errors (indexing nil/non-table, calling a
  non-function) are catchable and carry the same value model. `xpcall(f,
  handler, ...)` calls a plain Lua handler (no captured upvalues) with the
  error value; a handler that raises itself ends the run with a named error.
  Multiple returns use compiler `Plan.ret_count`/`ret_types` and the runtime
  result buffer (`lua_reset`, `lua_ret_push`, `lua_res_get_pay/tag`); callers
  and pcall read result slots. Error state and result buffer live in static
  vars in `lua_rt.zig` outside hashed `c.mem`, so a caught error clears state
  and halted flag and leaves the rest of the tick's state hash unchanged.
- **Catch/rollback semantics**: **no rollback implemented**. A caught error
  leaves Lua tables and globals in the state they had at the point of the
  error: changes committed before the failed call remain (for example a table
  write before the throw stays). Partial table-write rollback is not done;
  this is stated plainly in STATE.md, WORKLOG.md and docs/FRONTENDS.md.
- **Uncaught errors**: runner prints fixed stderr line
  `E_LUA_RUNTIME_ERROR:<line>:<col>: <value>` where `<value>` is `nil`, a
  number, a string or `table`, then exits 1. Legacy 15b index/call lines
  follow the unified line for those runtime errors.
- **Bridge**: `LUA_OP` selectors 37..47 added (`lua_pcall`, `lua_xpcall`,
  `lua_error_pos`, `lua_reset`, `lua_ret_push`, `lua_res_get_pay`,
  `lua_res_get_tag`, `lua_check_table_long`, `lua_error_long`,
  `lua_call_non_function_pos`, `lua_call_non_function_long`); positioned
  checks/errors encode line/col in `b`/`c`. No new opcode, no wire version
  change, existing 15b hashes unchanged.
- **Fixtures**: 8 new completion `.lua` files (`error_string`,
  `error_number`, `error_table`, `assert_both`, `pcall_multi`,
  `pcall_runtime`, `pcall_nested`, `xpcall_handler`) each with matching `.lila`,
  plus 5 uncaught fixtures (`uncaught_error`, `uncaught_number`,
  `uncaught_table`, `uncaught_nil`, `uncaught_handler`). 60-tick hashes equal on
  Zig, C AOT and LLVM AOT: error_string `0x580B5D5EF465B75B`, error_number
  `0xA86526961C9EE2E7`, error_table `0xDBE32C261237B820`, assert_both
  `0x99E2EB58E108EA11`, pcall_multi `0xA64E1D3E4EE23751`, pcall_runtime
  `0x44585ACDEDAEA73F`, pcall_nested `0xC2E8261456D1FA42`, xpcall_handler
  `0xCBCE6FF6BEE02458`.
- **Gate `scripts/test_lua_frontend.sh`**: **PASS=292 FAIL=0**; 25 completion
  fixtures pinned and SSA verified; 5 uncaught exit/stderr checks pinned
  (`E_LUA_RUNTIME_ERROR:2:3: kaboom`, `:1:1: 42`, `:2:1: table`, `:2:1: nil`,
  `:5:3: handler-raised`); exact debug/traceback/dynamic-error unsupported
  checks; 17 `.lua`/`.lila` pairs hashed on Zig/C AOT/LLVM AOT. Nine sabotage
  legs asserted landed before build and each fails a pinned output: existing
  six plus pcall true after failed call (`error_string` ->
  `[true,string,boom]`), error value drops to nil (`error_string` ->
  `[false,nil,nil]`), uncaught error exits 0 (pinned rc!=0 fails, got rc=0).
  Parallel Zig compiles throttled to 4 at once to avoid OOM kills.
- **Wasm/strip**: LUA off **1,081,598 B**, sha256
  `32a23fd8f19301f43baf953bdb5c6f7e8578787360953fd2dea2c15132087dda` (pin
  unchanged); LUA on **1,094,580 B**, sha256
  `259a43590feccd95fb439b0dbe101dcca87f5d09233f09308c35d19a31b7cb8d`
  (+12,982 B vs off; **+3,858 B vs 15b's 1,090,722 B**). Pool-bearing cart
  `string_index_eq.libyte` still 2,759 B; Wasm unchanged with pool present.
  Dead-strip: LUA off builds with `lua_rt.zig` replaced by `@compileError` and
  matches the pin byte-for-byte.
- **Timing (no speedup claim)**: 128x96 `tests/particles/particles.lila`,
  60 frames, native ReleaseSafe, 9 alternating runs pinned to CPU 0: Lua off
  median **50.044 ms** (37.785..70.952, spread 33.167); Lua on median
  **39.739 ms** (38.477..69.492, spread 31.015); same state hash
  `0xE80D33E6A7BE5120`. Spreads overlap; no speedup claim.
- **Final Slice 15c gate sweep (one at a time)**: `cargo test --release` 449
  lib + 195 bin pass (2 ignored); `test_state_gate.sh` 90/90 hashes + 9/9
  snapshots; `test_fp_rules.sh` PASS; `render_gate.sh --strict` ALL GREEN;
  full `test_audio.sh` rc=0 (D1; audio14 30/0, audio_fx 48/0, Vorbis 25/0,
  Ogg playback 41/0, opus parse 74/0, celt core 6/0, opus decode 76/0); six
  Wasm-pin scripts run sequentially, `test_dev_reload.sh` alone:
  `test_input_actions` 51/0, `test_scene_format` 22/0, `test_editor_gizmo`
  19/0, `test_editor_shell` 26/0, `test_time_travel` 17/0, `test_dev_reload`
  20/0, default Wasm pin unchanged (1,081,598 B / `32a23fd8...`). Golden state
  hash stays `0x0EE8340D99DBA6FF` at tick 5.
- **Not verified/not started**: no LSP/VS Code extension/editor work; no
  metatables/`__index`, coroutines, `io`, `os`; dynamic strings remain a named
  gap; no traceback construction (levels recorded only); no partial table-write
  rollback; Wasm is size/strip proof only (no Wasm Lua cart execution); no
  compiler fuzz corpus for `.lua`.

# Slice 15d — LSP server and VS Code extension (plain folder)

- **LSP server**: added `compiler/src/lsp.rs` and the `lilac lsp --stdio`
  subcommand on the existing binary (`main.rs`, `lib.rs`). JSON-RPC 2.0 over
  stdin/stdout with byte-length `Content-Length` framing and `\r\n\r\n`
  header end. Supported methods: `initialize` (advertises
  `textDocumentSync: 1` Full, `documentSymbolProvider: true`,
  `definitionProvider: true`), `initialized`, `shutdown`, `exit`,
  `textDocument/didOpen`, `textDocument/didChange` (full text),
  `textDocument/didClose`, `textDocument/documentSymbol`,
  `textDocument/definition`.
- **Diagnostics (real front ends)**: `.lua` calls
  `front::lua::compile_lua` (existing `lua_lex.rs`, `lua.rs`,
  `lua_lower.rs` and LILA-SSA verifier); `.lila` calls the existing LILA
  `lexer::Lexer` and `parser::Parser`. No second parser, no duplicated error
  strings. Each `E_LUA_*` / `E_SSA_*` error is one diagnostic; LILA lex/parse
  errors get named codes `E_LILA_LEX` / `E_LILA_PARSE` with original text
  kept in the message. Severity 1, source `lila`, message contains the code,
  LSP 0-based line/column (1:1 fallback when a front-end error has no
  position). `publishDiagnostics` after open and each change; empty list on
  clean parse; unknown extension gets an empty list and does not crash.
- **Symbols / definition**: `documentSymbol` lists top-level functions and
  top-level globals (`function f` / `f =` in Lua main; `fn f` and
  `global { ... }` fields/arrays in Lila) with full range and selection
  range. `definition` matches the identifier under the cursor against those
  same-file declarations and returns the declaration range; returns null if
  not found. Nested Lua functions are not listed; cross-file definition is
  not done.
- **Protocol errors**: `E_LSP_BAD_FRAME`, `E_LSP_BAD_JSON`,
  `E_LSP_BAD_REQUEST`, `E_LSP_UNKNOWN_METHOD` with short plain messages.
  Bad frames/bad JSON answer with an error and keep reading. `exit` returns
  0 after `shutdown`, otherwise 1.
- **VS Code extension**: new plain folder `editors/vscode-lila/` with
  `package.json` (`lila` language id, `.lila`/`.lua` associations, TextMate
  grammar, configuration), `syntaxes/lila.tmLanguage.json`,
  `language-configuration.json` (comments, brackets, auto-close),
  `extension.js` (plain CommonJS, only Node built-ins + `vscode`, spawns
  `lilac lsp --stdio`, frames requests itself, maps
  `publishDiagnostics` to `DiagnosticCollection`, `lila.lilacPath` setting,
  `Lila: Restart Language Server` command), and `README.md`. No npm
  dependencies, bundler, compile step or vendored `vscode-languageclient`.
- **Gate `scripts/test_lsp.sh`**: **PASS=33 FAIL=0**. Python stdlib stdio
  client, 20 assertions against the real binary: initialize capabilities;
  bad frame (`E_LSP_BAD_FRAME`), bad JSON (`E_LSP_BAD_JSON`), unknown method
  (`E_LSP_UNKNOWN_METHOD`), bad request (`E_LSP_BAD_REQUEST`) with server
  staying alive; good `.lua` open -> empty diagnostics; known `E_LUA_LEX` at
  exact line/column; `didChange` fix -> empty; break again -> non-empty;
  exact documentSymbol names/ranges; definition on call and global
  reference; good `.lila` open/symbols/definition; unknown extension empty
  diagnostics; shutdown -> null; exit after shutdown status 0; exit without
  shutdown status 1. Static JSON checks and `node --check extension.js`
  (Node v24.22.1 on PATH). Three sabotage legs, each with marker asserted
  in `compiler/src/lsp.rs` before build and tree restored afterwards:
  diagnostic column off by one (red: column 7 vs expected 6), definition
  forced wrong range line 99 (red: range mismatch), documentSymbol forced
  empty (red: `[]` vs expected names).
- **No runtime/opcode/spec/wire change**: default Wasm pin stays
  byte-identical **1,081,598 B** sha256
  `32a23fd8f19301f43baf953bdb5c6f7e8578787360953fd2dea2c15132087dda`
  (`web/lila.wasm` and `runtime/wasm.wasm` both match); state/golden hashes
  unchanged.
- **Final Slice 15d gate sweep (one at a time)**: `cargo test --release`
  449 lib + 195 bin pass (0 failed, 2 ignored); `test_state_gate.sh` 90/90
  hashes + 9/9 snapshots; `test_fp_rules.sh` PASS; `render_gate.sh --strict`
  ALL GREEN (restored `build/render_gate`); full `test_audio.sh` rc=0 (D1;
  audio14 30/0, audio_fx 48/0, Vorbis 25/0, Ogg playback 41/0, opus parse
  74/0, celt core 6/0, opus decode 76/0); feature gates
  `test_input_actions` 51/0, `test_scene_format` 22/0, `test_editor_gizmo`
  19/0, `test_editor_shell` 26/0, `test_time_travel` 17/0, `test_dev_reload`
  20/0; own `scripts/test_lsp.sh` PASS=33 FAIL=0; default Wasm pin unchanged
  at 1,081,598 B / `32a23fd8...` in `web/lila.wasm` and `runtime/wasm.wasm`;
  golden state hash stays `0x0EE8340D99DBA6FF` at tick 5.
- **Not verified**: headless machine, so the extension itself is **NOT
  VERIFIED** in a real VS Code session; only the server, transcript gate and
  static checks are verified. `.lila` diagnostics do not run the full LILA
  checker/optimizer; completion, hover, formatting, rename, references,
  workspace symbols, nested-function symbols and cross-file definition are
  not done.

# Slice 15e — Lua metatables, `__index` and `__newindex`

- **Builtins**: `setmetatable(t, mt)`, `getmetatable(t)`, `rawget(t, k)`,
  `rawset(t, k, v)` in `front/lua.rs`, `front/lua_lower.rs`, `lila_ssa.rs` and
  `codegen.rs`. Named errors: `E_LUA_MT_BAD_TABLE` (first arg not a table),
  `E_LUA_MT_BAD_VALUE` (mt arg / field value wrong type or unmarked function),
  `E_LUA_MT_NOT_TABLE` (mt-aware index on non-table), `E_LUA_MT_DEPTH`
  (metatable chain over 8, with line and column). Uncaught lines are
  `E_LUA_MT_*:line:col: message` after the unified runtime line.
- **Lookup/write rules**: `__index` table (recursive) or function `f(t,k)`;
  `__newindex` table (recursive) or function `f(t,k,v)`; raw get/set bypass;
  `setmetatable` returns `t`; `getmetatable` returns nil on a plain table;
  `t[k]=nil`, `#t`, `type()`, `print` unchanged. `__call`, `__len`,
  `__tostring`, `__eq`, `__lt`, `__add` and arithmetic metamethods are not
  added and behave as plain misses (documented in `docs/FRONTENDS.md`).
- **Storage**: metatable links use the hashed tail of existing `__ssa_regs`
  cells `16000..16383` (192 slots x 2 cells, `[table_handle+1,
  metatable_handle]`, 0 free). These cells are zero in all existing fixtures;
  no table layout moved. Only `uses_mt` sources (a `setmetatable` in source)
  take the new path; old table get/set code and all 17 pinned 15a/15b/15c
  hashes are unchanged. Cost: 384 cells (1,536 B) reserved at the tail of the
  existing 16,384-cell array when metatables are present.
- **Function metamethods**: marked in `meta_fn_ids`; their SSA/VM ABI expands
  each dynamic value into payload/tag params and returns two cells through
  the result buffer; closure payload carries bit `0x40000000`. Calls use
  `luaProtectedExec`, so pcall catches metatable errors and resets the result
  buffer before each call.
- **Selectors**: `LUA_OP` selectors 48..65 only (regs, keys, setmeta,
  getmeta tag/pay, rawget str/num tag/pay, rawset str/num, mt get str/num
  pay/tag, mt set str/num, mt check table). No new opcode, no wire change.
- **Determinism fix**: `keep_live` iterated HashMap values, giving
  non-repeatable `.lua` cart bytes for loops with multiple live values and
  failing the AOT cart-hash guard. Live registers are now sorted by register
  before `emit_keep`; repeated builds are byte-identical.
- **Fixtures**: 10 new `.lua` + matching `.lila` (`mt_index_table`,
  `mt_index_func`, `mt_chain`, `mt_newindex_table`, `mt_newindex_func`,
  `mt_raw_bypass`, `mt_setmeta_return`, `mt_getmeta_plain`, `mt_nil_remove`,
  `mt_depth_over`) and 4 uncaught probes. 60-tick hashes, equal `.lua`/`.lila`
  and Zig/C AOT/LLVM AOT: `0x122DF3DE5FE78651`, `0xF5DE5013007A851B`,
  `0xAC71FA3A5529A79A`, `0x44A0DD4F96D774E2`, `0xFAF985AC603CCB8A`,
  `0x1AFADBACC617150A`, `0x1857C244919BEF2A`, `0x2BF25A09FF341618`,
  `0xC0CB19B03F9B3F52`, `0xAD221D7FFA29F7C5`.
- **Old hashes before = after** (17, all unchanged): samehash
  `0x60E229ADD1DADA5D`, nil_global `0x9080ECE9DE78D5A9`, nil_remove
  `0x0A2B681AE2A3F076`, missing_key `0xEE14EBC5AF93414A`, string_eq_order
  `0xEA8D331522013804`, string_len `0x234AA42195CA871F`, type_all
  `0x4EBB3B193333BB66`, print_nil_string `0xBD92ED2014F92483`, string_index_eq
  `0x5FDA47D50A83B9EB`, error_string `0x580B5D5EF465B75B`, error_number
  `0xA86526961C9EE2E7`, error_table `0xDBE32C261237B820`, assert_both
  `0x99E2EB58E108EA11`, pcall_multi `0xA64E1D3E4EE23751`, pcall_runtime
  `0x44585ACDEDAEA73F`, pcall_nested `0xC2E8261456D1FA42`, xpcall_handler
  `0xCBCE6FF6BEE02458`.
- **Gate**: `scripts/test_lua_frontend.sh` extended with fixtures, AOT pairs,
  uncaught cases and 3 new sabotage legs, each marker asserted landed before
  build and each gate-red: `__index` never consulted (mt_index_table output
  `[nil,nil,0,nil]`), `__newindex` writes original table (fixture output
  changes), depth cap removed (mt_depth_over output `[1,true,nil]`). Wasm:
  LUA off **1,081,598 B** sha256 `32a23fd8...` (pin unchanged); on **1,101,751
  B** sha256 `324ffe76...` (+20,153 B); dead-strip off build byte-identical to
  pin. Pool cart unchanged.
- **Gate sweep (all green)**: own `scripts/test_lua_frontend.sh` PASS=442
  FAIL=0 (all 12 sabotage legs landed before build and went red; Wasm LUA off
  1,081,598 B / on 1,101,751 B, delta +20,153 B, dead-strip byte-identical);
  `cargo test --release` from `compiler/` 449 + 195 passed, 0 failed, 2
  ignored; `scripts/test_state_gate.sh` 90/90 hashes and 9/9 snapshots;
  `scripts/test_fp_rules.sh` PASS; `scripts/render_gate.sh --strict` ALL
  GREEN; full `scripts/test_audio.sh` rc=0 (D1, audio14 30/0, audio_fx 48/0,
  Vorbis 25/0, Ogg playback 41/0, opus parse 74/0, celt core 6/0, opus
  decode 76/0). Feature gates: `test_input_actions` 51/0,
  `test_scene_format` 22/0, `test_editor_gizmo` 19/0, `test_editor_shell`
  26/0, `test_time_travel` 17/0, `test_dev_reload` 20/0, `test_lsp` 33/0
  (the dev-reload gate flaked once under audio-gate CPU load and passed 20/0
  when rerun alone). `build/render_gate` restored; only intended source,
  docs, script and test files committed.

# Slice 15f — Lua coroutines

- **API**: `coroutine.create`, `resume`, `yield`, `status`, `wrap`,
  `isyieldable`, `close` in `front/lua.rs` / `lua_lower.rs` / `lila_ssa.rs` /
  `codegen.rs` / `runtime/src/lua_rt.zig` / `vm.zig`. Selectors `LUA_OP`
  66..78 only; no new opcode, no wire change. `resume` returns `true, ...` or
  `false, <15c error value>`; `status` returns `suspended`, `running`,
  `normal`, `dead`; `wrap` re-raises a body failure at the call site; `yield`
  passes arguments to the resume caller and returns resumed arguments.
- **Named errors** (line:column, catchable by pcall, exit 1 uncaught):
  `E_LUA_CORO_CAP` (17th live create), `E_LUA_CORO_BAD_HANDLE`,
  `E_LUA_CORO_DEAD`, `E_LUA_CORO_NESTED_YIELD` (yield across pcall),
  `E_LUA_CORO_SELF_RESUME`, `E_LUA_UNSUPPORTED_YIELD_SITE` (yield in an
  expression at compile time; yield outside a coroutine body at run time).
- **Mechanical lowering**: coroutine bodies are normal verified LILA-SSA
  functions with a payload/tag parameter ABI. Yield statements lower to a
  selector carrying line, column and site id. Runtime yield saves the VM frame
  plus the body's fixed SSA register region outside `c.mem` into static arrays
  in `lua_rt.zig`, zeros the hashed region, and saves the next instruction pc
  as the resume point. Resume restores the frame/region at the current frame
  base and enters the interpreter at the saved pc. No AST heuristic, no second
  interpreter, no allocator, no dynamic stack. Frame size is computed at
  compile time from the body's maximum live register count and patched into
  create metadata; 16 live slots; no reuse or coroutine GC.
- **Storage/hash**: coroutine internals are static and outside `c.mem`, and
  are **not in the state hash**. Proof: a knob-on probe runner poisons the
  static coroutine spill/locals at yield; `coro_suspended_state` gives the same
  output and 60-tick hash (`0xC55D6D091C5BBD2D`) as knob-off. Gameplay
  globals/tables stay hashed.
- **Fixtures**: 18 positive `.lua` fixtures + `coro_close.lila` partner and 6
  uncaught probes. 60-tick pins equal Zig = C AOT = LLVM AOT (and `.lua` ==
  `.lila` for `coro_close`): `coro_plain` `0xB1AA708AB06F087E`,
  `coro_yield_values` `0xF6E21959013D2F67`, `coro_multi_yield`
  `0x3A4233883BC7353B`, `coro_loop` `0xFE8B2A910B669DFC`, `coro_nested`
  `0x50F0958DFC6BC528`, `coro_parameters` `0xBA5675A78E8D385F`,
  `coro_wrap_happy` `0x5D4CCE86E0BBCA20`, `coro_wrap_error`
  `0xCC81BA140B600EF6`, `coro_status_all` `0xFE18A2E34146A73A`, `coro_close`
  `0xE7D2186CEDF36F3D`, `coro_dead_error` `0xF851A678999D26B4`,
  `coro_cap_error` `0xD9E3B1A40F1784A2`, `coro_bad_handle`
  `0x1A68F5914F441D91`, `coro_yield_outside` `0xE5283AF96851FB60`,
  `coro_nested_pcall_yield` `0xBD2C32A6F343608F`, `coro_self_resume`
  `0x0DB5BFCCC1BFBF7E`, `coro_isyieldable` `0x6CD0887FD58E84E2`,
  `coro_suspended_state` `0xC55D6D091C5BBD2D`.
- **Compiler follow-up**: `pcall`/`xpcall` function-literal targets now run
  `expr_ty` so captured locals are computed; coroutine bodies returning one
  dynamic/string/nil value use the multi-result buffer so the tag survives.
  All old pinned hashes untouched.
- **Gate**: `scripts/test_lua_frontend.sh` PASS=592 FAIL=0 (53 pinned outputs,
  28 `.lua`/`.lila` pairs, 18 coroutine pins, 15 uncaught checks, compile-time
  yield-expression assertion, knob probe, 15 sabotage legs; new legs asserted
  landed before build and red: resume restart at top `[true,1,true,1,...]`,
  yield nil `[nil,nil,...]`, cap removed `[true,1,suspended]`). Wasm LUA off
  **1,081,598 B** sha256 `32a23fd8f19301f43baf953bdb5c6f7e8578787360953fd2dea2c15132087dda`
  (pin unchanged; dead-strip off build byte-identical), on **1,112,080 B**
  sha256 `56ec821f33008cabeace0c6aae34bb6ba58efb3aeb33b03efd7ccc5cc7207a2e`,
  delta **+30,482 B**.
- **Timings (median of 5 runs with spread, no speedup claimed)**: `lilac build
  coro_loop.lua` median 1.865 ms (samples 1.808, 1.846, 1.865, 2.320, 2.497;
  min 1.808 max 2.497 spread 0.689 ms); runner 60-tick `coro_loop` median
  35.193 ms (samples 35.071, 35.166, 35.193, 35.448, 35.566; min 35.071 max
  35.566 spread 0.495 ms).
- **Gate sweep**: own Lua gate PASS=592 FAIL=0; `cargo test --release` from
  `compiler/` 449 + 195 passed, 2 ignored; `test_state_gate.sh` 90/90 hashes
  + 9/9 snapshots; `test_fp_rules.sh` PASS; `render_gate.sh --strict` ALL
  GREEN; feature gates `test_input_actions` 51/0, `test_scene_format` 22/0,
  `test_editor_gizmo` 19/0, `test_editor_shell` 26/0, `test_time_travel`
  17/0, `test_lsp` 33/0, and `test_dev_reload` run alone 20/0. Full
  `test_audio.sh` rc=0 (D1, audio14 30/0, audio_fx 48/0, Vorbis 25/0, Ogg
  playback 41/0, Opus parse 74/0, Opus celt core 6/0, Opus decode 76/0).
- **Still missing**: no coroutine execution in Wasm; no `pcall`-across-yield
  continuation; no coroutine GC or slot reuse; no `coroutine.running`; yield
  is statement-only and wrapper handles are statically bound locals.

# Slice 15g — C# front end

- **Survey at 4809acc**: `lilac front/build demo/front/Game.cs` PASS (5
  entities, 17 fields, 3 globals, 8 fns, 1022 B). PASS: struct fields/spawn/
  pools/foreach/for/static class/attributes/compound assignment/basic Math and
  law rejections. FAIL: struct methods, flat plain-class instances,
  RingQueue/LilaStack, module/local arrays, switch, `Lila.Rand()`,
  `Math.Sin/Cos` non-ang, Sqrt/Pow/Hypot, `[LilaAnim]`, named malformed syntax
  diagnostics, C#+Lua mixing. Full table and concrete errors in
  `docs/FRONTENDS.md`.
- **Fixes** (`compiler/src/front/host_parse.rs` only for C#; shared IR, LAWS,
  mangle, text round-trip unchanged): struct/class methods lower to helpers,
  flat class fields globals; static queues/stacks/arrays lower to LILA queue/
  stack/arr; switch to if/else; `Lila.Rand()` -> `rand(65536)`; C# Math
  Sin/Cos wrap non-ang, Sqrt/Hypot use `fsqrt(f32(...))`, Pow expands whole
  exponent; `[LilaAnim]`; named `E_CS_SYNTAX`, `E_CS_LUA_MIX`,
  `E_CS_UNSUPPORTED` with file:line:column; no panic on malformed input.
- **Fixtures/gate**: `tests/front_cs/` has 12 accepted `.cs` carts + `Game.cs`
  and `.lila` equivalents, 6 rejections, and C#/TS byte-identical `cs_byte`
  (166 B, sha256 `f621fb7b...`). `scripts/test_front_cs.sh` PASS **48 checks**:
  front/emit/build on 13 carts, 60-tick pins equal Zig/C AOT/LLVM AOT/.lila,
  named rejections with positions, 8 malformed probes no panic, 3 sabotage legs
  landed/red (fixed->f32, Rand->host clock, mangle off). Pins in
  `docs/FRONTENDS.md`. Wasm **0 B delta** (1,081,598 B, sha256 `32a23fd8...`,
  dead-strip proof: compile-time adapter, no host_parse/HostLang/LilaFrontIr in
  `runtime/src`). Timings median of 7 runs, no speedup claim: front 1.749 ms
  (1.405..2.985, spread 1.580), build 1.789 ms (1.528..2.274, spread 0.747),
  native 60 ticks 38.912 ms (36.148..51.102, spread 14.954).
- **Preexisting TS gate repairs** (`compiler/src/front/host_parse.rs`,
  `front/mod.rs`, `main.rs`): untyped TS params default to `number`;
  `law-2/numbers` is not masked by general-TS fallback; browser-JS
  `requestAnimationFrame` carts route to `scripts/js_front.mjs` after both Rust
  adapters fail (KESTREL RUN). Named TS rejections stay loud; `test_front_ts.sh`
  PASS and `test_front_fuzz.sh` ALL GREEN (9 checks).
- **Gate sweep**: cargo test --release (449 lib + 195 bin, 2 ignored);
  test_state_gate.sh 90/90 + 9/9 snapshots; test_fp_rules.sh PASS;
  render_gate.sh --strict ALL GREEN; full test_audio.sh rc=0 (D1, audio14 30/0,
  audio_fx 48/0, Vorbis 25/0, Ogg playback 41/0, Opus parse 74/0, celt 6/0,
  Opus decode 76/0); six Wasm-pin scripts test_input_actions 51/0,
  test_scene_format 22/0, test_editor_gizmo 19/0, test_editor_shell 26/0,
  test_time_travel 17/0, test_dev_reload alone 20/0. Golden hashes unchanged;
  generated tracked files restored.
- **Still missing**: C#+Lua mixing (`E_CS_LUA_MIX`); plain classes are flat
  instances, not reference objects; `List`/`Dictionary` and `new X` inside
  functions rejected; switch labels literal + `break`; strict `i64` rules;
  `Math.Pow` only whole compile-time exponent 0..8; `Atan2`/`Tan`/`Exp`/`Log`
  rejected; dict/sprites/music/sfx authoring outside host subset; checker
  columns best-effort.

# Slice 16 — `lilac export` one-command bundles

- **CLI**: `lilac export <cart> [--target web|linux] -o <dir> [--zip]
  [--title "..."]`; default target `web`; `--zip` writes sibling `<dir>.zip`;
  help/usage updated. Only `web` and `linux`; other names return named
  `E_EXPORT_UNSUPPORTED_TARGET` with the target. Missing cart ->
  `E_EXPORT_NO_CART`; missing template/unknown/malformed/leftover placeholder
  -> `E_EXPORT_TEMPLATE` (file and placeholder named); IO/bad epoch ->
  `E_EXPORT_IO`. No downloads and no new crates.
- **Templates**: `templates/export/web/{index.html,loader.js,manifest.json,
  README.txt}`, `templates/export/linux/{run.sh,manifest.json,README.txt}`;
  own single-pass `{{NAME}}` substitution. Web page is standalone canvas +
  keyboard/pointer/touch, no HUD/demo comments; `loader.js` embeds compiled
  cart base64 and draws the 14-byte vertex stream; bundle has 5 files. Linux
  bundle has `run.sh` (`0755`), `lila-runner` (`0755`), `game.libyte`,
  `manifest.json`, `README.txt`.
- **Manifest/reproducibility**: fixed key order `target, cart_name,
  cart_sha256, engine_version, git_commit, build_id, source_date_epoch`; no
  absolute paths/wall-clock time; `source_date_epoch` default 0. Hand-written
  stored ZIP: sorted names, UTF-8 flag, fixed attrs/method, DOS UTC mtime
  from `SOURCE_DATE_EPOCH` (clamped to 1980-01-01 for 0/early). Two clean
  exports and two `--zip` runs byte-identical; `SOURCE_DATE_EPOCH=1700000000`
  gives zip mtime 2023-11-14 22:13:20.
- **Release path**: `front::load_source` + release `compile_source` (same door
  as `lilac build`, not `--dev`), checked-in release `web/lila.wasm` and
  `runtime/runner`. Web `game.wasm` is the pinned default **1,081,598 B**
  sha256 `32a23fd8f19301f43baf953bdb5c6f7e8578787360953fd2dea2c15132087dda`
  (dead-feature strip/knobs preserved, 0 B delta). Truthful scope recorded in
  `docs/EXPORT.md`: soul cannot enter this path (`docs/DEV_RELOAD.md`), full
  forge packing needs mapping/corpus and adds files outside these bundles, and
  the content-addressed render cache belongs to `lilac render`; no new
  optimizer/cache stage added.
- **Pins/sizes (`demo/micro.lila`, 60 ticks, `--title "Micro Test"`)**: ABI
  state hash `0x4FA28A2197DC3F38` equal on Node-instantiated web bundle Wasm +
  embedded cart, linux exported `run.sh` (rc=0), native runner. Sizes: web
  **1,090,055 B** (index 604, wasm 1,081,598, loader 6,977, manifest 280,
  README 596; web zip 1,090,559 B); linux **13,698,699 B** (run.sh 141,
  runner 13,697,648, game.libyte 138, manifest 282, README 490; linux zip
  13,699,203 B).
- **Gate `scripts/test_export.sh`**: `--checks-only` PASS=34 FAIL=0 (files,
  no `{{`, manifest, dir/zip reproducibility, epoch mtime, Node Wasm hash,
  linux run.sh hash, named errors); full gate ALL GREEN with 3 asserted
  sabotage legs landing then going red: skip `{{TITLE}}` substitution
  (leftover in `index.html`), wall-clock zip mtime (`two --zip exports
  differ`), drop `cart_sha256` (`web manifest: cart_sha256 ...`). `cargo test
  --release`: 451 lib + 195 bin pass, 2 ignored; `test_state_gate.sh` 90/90 +
  9/9; `test_fp_rules.sh` PASS; `render_gate.sh --strict` ALL GREEN;
  `test_front_cs.sh` 48 checks; `test_dev_reload.sh` alone PASS 20 FAIL 0.
- **Still missing / not verified**: no browser playback; no Windows/macOS/
  Android/iOS targets or real OS install; no signing/installer/icon/metadata
  packaging; no soul/forge asset pack in export; ZIP only checked via Python
  `zipfile`.

## Slice 17 (2026-12-23) — real-browser Playwright gate and browser-found page fixes

- Added `scripts/test_browser_pages.sh` + `scripts/browser_pages.mjs` and
  `docs/BROWSER_GATE.md`: Playwright Chromium loads `web/index.html`,
  `web/turbo_rush.html` (frozen frame 150 and live), `web/ui_preview.html`,
  `web/editor_app.html`, `web/editor.html`, an exported `demo/micro.lila` web
  bundle, `demo/turbo_rush/turbo_rush_source.html` and
  `turbo_rush/lila_demo.html` over local HTTP. Any page error, `console.error`
  or HTTP >= 400 fails. Each of the 9 legs has a sabotage twin: a mutated
  served file must be proven to have landed (pattern, server hit, marker) and
  must make the leg fail.
- Result: normal checks PASS 99 FAIL 0 SKIP 0; sabotage 9/9 landed + killed;
  `BROWSER PAGES GATE: PASS`.
- Environment choices (logged as conservative): Playwright 1.49.1 + Chromium
  131 installed in `$HOME/browser`; Chromium shared libraries and fonts
  extracted without root into `$HOME/sysroot`; `$HOME/.lila_browser_env`
  exports `LD_LIBRARY_PATH`/`FONTCONFIG_FILE`. Fontconfig was required to stop
  the renderer crashing on `<select>`; this is an environment fix only.
- Browser-found bugs fixed in page/demo files (no engine change): DOM form
  controls keep their keys and canvas pointerdown refocuses the canvas
  (`web/ui_host.js`); short key taps latch until one poll write
  (`web/ui_host.js`); panel frame scaled to the panel backing
  (`web/editor_host.js`); F1 reference and Escape-close reachable from text
  fields (`web/editor.html`); find-as-you-type keeps focus in the find box
  (`web/editor.html`); tree-step `S` ignored while `editor_save` is pressed
  (`demo/editor_kit.lila`, rebuilt `web/editor_kit.libyte`); `lila_demo.html`
  iframe and lazy wasm paths fixed (were 404).
- Known visual gap logged, not changed: gizmo axes are pickable and the
  selection overlay draws (~220 px) but the default Mosaic fog washes the
  axis colours to blue-grey; changing `present.defaults()` would move golden
  hashes. Documented in `docs/EDITOR_GIZMO.md` / `docs/BROWSER_GATE.md`.
- Gates before commit: `cargo test --release` 451 lib + 195 bin (2 ignored),
  state 90/90 + 9/9, `test_fp_rules.sh` PASS, `render_gate.sh --strict` ALL
  GREEN, `test_ui_controls.sh` 55/0, `test_editor_shell.sh` 26/0,
  `test_editor_gizmo.sh` 19/0, `input_shim_test.mjs` 14/14. No golden hash or
  existing gate assertion changed.
- NOT VERIFIED: sound output (no sound card), hardware GPU/real display
  scaling (SwiftShader), key auto-repeat, IME, screen readers, real mobile
  browsers, gamepad/touch hardware, Google Fonts rendering of the old Turbo
  Rush page (external requests answered locally with empty bodies).

## Slice 18 (2026-12-23) — true RGB gizmo axes (screen-space overlay)

- Problem: the in-scene gizmo (0xFFFF0000/0xFF00FF00/0xFF0000FF) was washed
  by the default Mosaic night-sky depth fog to blue-grey tips (~[109,131,155],
  [108,132,155], [106,127,152]).
- Decision (conservative, no hash movement): add a screen-space overlay in
  `web/editor_host.js` `paintViewport()` after `lila_present_frame`. The
  overlay draws only when `lila_ui_tree_index(0) >= 0`, uses
  `lila_ui_gizmo_origin_x/y/z()` and the documented camera law, and stamps
  3-px axis lines and 5x5 handle squares with a dark ring in pure RGB
  [255,0,0]/[0,255,0]/[0,0,255] into the RGBA copy. Rejected alternatives:
  per-primitive fog switch (none exists in the Mosaic style), colour headroom
  (cannot exceed 1.0 and survive the fog), moving the camera or changing
  `present.defaults()` (would move golden hashes). `web/lila.wasm`, the cart
  and `present.zig` are unchanged.
- Measured in Chromium: X tip (83,16) [255,0,0], X mid (76,16) [255,0,0];
  Y tip (70,3) [0,255,0], Y mid (70,9) [0,255,0]; Z tip (69,21) [0,0,255],
  Z mid (69,18) [0,0,255]. After Escape the pixels return to scene blue-grey
  ([130,141,166] ... [147,150,174]).
- Gate: `scripts/browser_pages.mjs` editor_app now asserts pure near-R/G/B
  tips and mid-lines (main channel >= 200, others <= 60) and pairwise L1
  distance >= 300. The editor_app sabotage now mutates
  `GIZMO_OVERLAY_RGB` in served `web/editor_host.js` to fog-grey
  [109,131,155] and the gate requires that exact new assertion to fail
  (landed 4 hits + marker). No existing assertion changed or weakened.
- Docs updated: `docs/EDITOR_GIZMO.md`, `docs/BROWSER_GATE.md` (no longer a
  known gap), `STATE.md`, `WORKLOG.md`.
- Sweep: cargo test 451 lib + 195 bin (2 ignored); state 90/90 + 9/9; fp
  PASS; render --strict ALL GREEN; test_editor_gizmo 19/0; test_ui_controls
  55/0; test_editor_shell 26/0; test_browser_pages PASS 101 FAIL 0 SKIP 0,
  sabotage 9/9 landed+killed. No golden hash changed. NOT VERIFIED unchanged
  (sound card, hardware GPU, auto-repeat/IME/screen readers/mobile devices,
  gamepad/touch, Google Fonts rendering).

## Slice 19 (2026-12-24) — Turbo Rush compare page + measured parity

- Built `web/turbo_compare.html`: original WebGL game (left, pinned
  `demo/turbo_rush/turbo_rush_source.html` loaded in memory with a test shim:
  seeded `Math.random`, virtual clock/steppable rAF, isolated storage with the
  quiz off, no audio, preserveDrawingBuffer; closure state exposed by an
  appended hook; file on disk unchanged) vs Lila cart (right,
  `web/turbo_rush.html?compare=1`, cart `turbo_rush_s3.libyte`). Shared seed,
  Start/Restart, Play/Pause, Step, Go to frame (stop), live keys sent to both.
  Live readouts: frame, both state hashes, both HUD sets, identical pixel %,
  diff count, max channel delta, mean abs delta, 512x384 heat map. Verdict
  `MATCH (exact)` only for 100% identical pixels + max delta 0 + equal
  compared state values (frame, score, speed, coins); else `DIFF` with exact
  numbers.
- Added `scripts/serve_turbo_compare.sh` (serves `lila_engine/` on 127.0.0.1,
  prints URL, no build step).
- `web/turbo_rush.html`: opt-in `?compare=1` manual step mode
  (`window.__LILA_COMPARE__` reset/step/read, no rAF loop, chrome hidden);
  normal mode, pinned frame-150 hash and every golden hash unchanged.
- Seed decision (conservative): seed N seeds the original's `Math.random` and
  enters Lila via the runner/web seed mix (XOR into first 8 input words). The
  seed-7 mix sets the cart pause bit (bit 4), which left the cart paused with
  explicit input (first pick measured all-zero HUD); the compare harness masks
  bit 4 (Pause is the shared transport) and forces fire/start on frame 0. The
  cart/wasm are unchanged. Frame 0 is the start tick for both; the original
  moves on frame 0, the Lila cart spawns and returns (start-tick difference
  logged, not fixed because the s3 cart hash is pinned).
- Measured parity in Chromium (seed 7, 512x384 = 196,608 px/frame; gate
  recomputes the pixel diff independently): verdict DIFF on every step; exact
  parity NOT achieved. Identical pixels 0.0000% (0 px) on frame 0, 60, 150,
  after Restart, after real ArrowRight (frames 20..60) and frame 61 (Step);
  diff 196,608 px; max channel delta 218; mean abs delta 51.554 / 52.447 /
  52.002 / 51.554 / 53.979 / 53.169. Hashes orig/Lila: f0
  `8ECCB1855B79D83B`/`8E8B0E2426FE4793`, f60 `C257EB89941181BA`/
  `E5EE21800F67999D`, f150 `FD54B951A7E9282D`/`0833112A03C59407`, ArrowRight
  f60 `47EA97351029C70A`/`2F0A777949C496A9`, Step61
  `1DB6943395C98DBB`/`E683EAA9280B3618`. HUD f60 original score 11 / speed 81
  km/h / hearts 3 / coins 0 vs Lila score 57 / speed 82 / dist 20 / combo x2 /
  coins 3; f150 original 32 / 88 / 3 / 0 vs Lila 78 / 87 / 56 / x2 / 3.
  Restart reproduces both frame-0 hashes and pixels; real ArrowRight changes
  both hashes and moves the original car.
- What is left: exact state and pixel parity. The right side is the pinned S3
  cart (scoring, coin spawns, start tick and renderer pinned by
  `test_turbo_rush_mosaic_s3.sh` `0x0B6BC0DFAF30037E` + PPM/WAV pins and the
  state gate); changing it would move golden hashes. Pixel differences are
  WebGL vs Mosaic/Canvas2D rendering, and the Lila HUD is in-canvas while the
  original HUD is DOM. The measurable speed output is close (81 vs 82 km/h at
  frame 60, 88 vs 87 at frame 150); score, coins and HUD fields differ.
- Gate: `scripts/browser_pages.mjs` new leg `turbo_compare` (28 checks) with
  a fake-MATCH sabotage (`const ok = true; /* SABOTAGE: fake MATCH */` in
  served `web/turbo_compare.html`, `expectFail` on `verdict is DIFF and
  matches the measured numbers`). Full browser gate PASS 129 FAIL 0 SKIP 0,
  sabotage 10/10 landed+killed. Docs: `docs/TURBO_COMPARE.md`,
  `docs/BROWSER_GATE.md`, `STATE.md`, `README.md`.
- NOT VERIFIED: hardware GPU/display scaling (SwiftShader, DPR 1), sound
  (audio off in the harness), real mobile/touch input, key auto-repeat.

## Slice 20 (2026-12-24, Part 2 Slice A) — real transpiled cart + general browser-JS host

- **Goal**: commit the REAL transpiled Turbo Rush cart (from the unmodified
  HTML, via js_front -> LILA-SSA verify -> lilac build) with provenance, plus
  a general browser host that runs DOM_OP/js_front carts in Chromium.
- **Provenance**: `scripts/build_transpiled_turbo.sh` (source pin 175,236 B
  sha256 b331a246..., `js_front.mjs --seed-name "Gate Driver"`, `lilac ssa
  --verify` 225 fns / 4,693 blocks / 219,619 insts, `lilac build`). Output:
  `turbo_rush/turbo_rush_html.lila` 1,237,566 B (sha256 56446b53...),
  `turbo_rush/turbo_rush_html.libyte` 489,539 B (sha256 3546ad5e...).
  `--check` rebuild byte-identical (two runs).
- **Constraint solved**: the default `web/lila.wasm` profile is 2 MB / 128 fns
  / 8192 instrs and is pinned by the gates (1,081,610 B, sha256 2d684f2f...);
  the cart has 225 fns and 334,369 instr code. Chosen approach: a NEW general
  wasm entry `runtime/src/wasm_domjs.zig` (comptime-imports the standard
  `wasm.zig` ABI; adds only four getters over the browser-JS runtime frame:
  `lila_js_frame_ptr/w/h/active`) built with the larger general profile
  (mem_mb=8 max_fns=512 max_instr=400000 max_pool=65535) into
  `web/lila_domjs.wasm` by `scripts/build_web_js_wasm.sh` (engine_config
  restored on exit; rebuild byte-identical 1,082,263 B, sha256 2781a32d...).
  No existing runtime source changed; default wasm untouched.
- **General host**: `web/js_cart.html` (no game names/glue). `?cart=`, `?wasm=`
  (default lila_domjs.wasm), input word bits = DOM runtime key bits (0
  ArrowLeft, 1 ArrowRight, 2 ArrowUp, 3 ArrowDown, 4 Space, 5 w, 6 a, 7 b,
  8 Enter, 9 Escape), 512x384 canvas from the JS frame, RGB->RGBA putImageData,
  live 60 Hz rAF + real keys, `?compare=1` manual step API `__JS_COMPARE__`
  (reset/step/read), `?frames=N`.
- **Measured in Chromium (headless, SwiftShader, DPR 1)**: boot ok, jsActive=1,
  512x384, no errors. f0 hash 2BB15F1FDFCE3AC9 (menu; 196,608 non-black px,
  6,517 colours); Enter@f1 -> f10 hash 7E8027A99DE041DF (race; sky 37,629, road
  53,797, red car 830, HUD yellow 2,316, 2,364 colours); ArrowRight frames
  4..10 -> f10 hash B8057B976E7571EB; reset+replay = 7E8027A99DE041DF; live
  rAF loop advances and real Enter+ArrowRight change the hash. A browser-JS
  frame is ~0.36 s in software wasm here (so the leg measures f0 -> f10).
- **Gate**: new `transpiled_cart` leg (10 checks) in `scripts/browser_pages.mjs`
  incl. pinned cart/.lila/wasm hashes; sabotage = empty frame copy in served
  `web/js_cart.html` (landed 2x + marker, killed leg on the frame-0 menu scene
  assertion). No existing assertion changed.
- **Sweep**: cargo test --release 451 lib + 195 bin (2 ignored); state gate
  90/90 + 9/9; test_fp_rules PASS; render_gate --strict ALL GREEN; browser
  gate PASS 139 FAIL 0 SKIP 0, sabotage 11/11 landed+killed.
- **Still left**: compare page right side still S3; next slice points it at
  the transpiled cart (default) with the same seed/input; then measure and
  close state/render gaps. NOT VERIFIED: hardware GPU/DPR scaling, sound
  (host has no audio), touch/mobile, key auto-repeat, IME.

## Slice 21 (2026-12-24, Part 2 Slice B) — transpiled cart on the compare page, shared input/seed map, measured parity

- **Goal**: put the REAL transpiled cart on the compare page's right side by
  default, map the same logical input/seed to both sides through one shared
  table, measure real-browser parity, fix mechanical gaps, keep S3 reachable.
- **Compare page** (`web/turbo_compare.html`): default right iframe =
  `js_cart.html?compare=1&cart=../turbo_rush/turbo_rush_html.libyte` (Slice A
  host + `web/lila_domjs.wasm`); `?right=s3` keeps `turbo_rush.html?compare=1`
  / `turbo_rush_s3.libyte` reachable (pins untouched, manual step mode still
  works). Same page, no fork. Readouts: transpiled HUD from its DOM via
  general `domText`/`domClassCount`; S3 via SRAM HUD as before. Verdict now
  compares frame, score, speed, coins and hearts (when reported) and still
  requires 100% pixels + max delta 0 for `MATCH (exact)`.
- **Shared map** `web/turbo_compare_map.json`: logical actions start/restart
  (orig Enter, transpiled bit 8, S3 bit 3), left (ArrowLeft, 0, 0), right
  (ArrowRight, 1, 1), space (orig " ", 4, 2), pause (p, 9, 4), step
  (transport); browser key codes -> action; RNG constants. Page fetches it;
  the Playwright legs read the same file; no per-side bits in page/gate.
- **Seed parity (mechanical)**: both sides run the same xorshift32 RNG
  (`dom_js.zig`). Transpiled runtime seeds `0x9E3779B9 ^ frame0InputWord` at
  tick 1 (init state `0x1234567`). The page puts seed N's runner mix
  (`N * 0x9E3779B97F4A7C15`, masked `0xFFFFFC00`) into free input bits 10..31
  of the frame-0 word; the original shim (same xorshift32, init `0x1234567`)
  gets `__ORIG_RESET_RNG__(word0)` before `startGame()`. Seed 7 -> word0
  `0x7B096500`, RNG `0xE53E1CB9`; original hashes reproduce Slice 19 values.
  S3 keeps mulberry32 + XOR-mix. No seed mismatch remains.
- **Mechanical fixes**: `dom_js.zig` `domTextById` + `domClassCount` (tree walk
  from id roots; fixes dynamic `#hearts` count 0 -> 3); `wasm_domjs.zig`
  exports `lila_js_dom_text` / `lila_js_dom_class_count`; `js_cart.html`
  exposes `domText`/`domClassCount`; rebuilt `web/lila_domjs.wasm`
  1,083,262 B sha256 `ca752771...` (default `web/lila.wasm` rebuild still
  `2d684f2f...`). Cart rebuilt with `--seed-name "COMPARE"` (matches the
  harness name input): `turbo_rush_html.libyte` 489,520 B sha256
  `84179751...`, `.lila` 1,237,535 B sha256 `970bc90f...`; source HTML
  unchanged (175,236 B `b331a246...`). `goTo(n)` intermediate ticks skip
  pixel diff/render; transpiled frame ~0.27-0.30 s here.
- **Measured parity (headless Chromium, seed 7, 512x384)**: HUD values and
  frame numbers EQUAL on both sides at frame 0 (0/34/3/0), 60 (11/81/3/0),
  150 (32/88/3/0), Restart frame 0, frame 60 + real ArrowRight from 20
  (11/81/3/0), frame 61 after Step (11/81/3/0). Pixels still DIFF: identical
  21.2357% / 21.2794% / 21.2748% / 21.2357% / 21.2250% / 21.2102%; diff
  154,857 / 154,771 / 154,780 / 154,857 / 154,878 / 154,907 px; max delta 229;
  mean abs delta 19.212 / 19.531 / 19.703 / 19.212 / 19.055 / 18.995.
  Original hashes `8ECCB1855B79D83B`, `C257EB89941181BA`, `FD54B951A7E9282D`,
  `8ECCB1855B79D83B`, `47EA97351029C70A`, `1DB6943395C98DBB`; transpiled
  hashes `386B3CFEED2F32F7`, `B43BB41C2DB979B9`, `B1071EA06661572B`,
  `386B3CFEED2F32F7`, `47F3C38F8870EB97`, `8D59CD98139B34AC`. Restart
  reproduces frame-0 hashes + pixels; real ArrowRight reaches both (orig px
  5.3). `?right=s3` frame 0: 0.0000% identical, orig hash `8ECCB1855B79D83B`,
  S3 hash `8E8B0E2426FE4793`.
- **Why pixels still differ**: original WebGL shaders (SwiftShader/ANGLE) vs
  the browser-JS runtime's software raster path (anti-aliasing, gradients/
  bloom/shadows, blending, rounding); original HUD is DOM outside the canvas,
  transpiled runtime draws its DOM HUD inside the 512x384 canvas; glyph
  rasterization differs. State hashes are different state spaces by
  definition. Exact pixel parity NOT reached; no golden hash moved; no
  existing gate assertion edited/weakened.
- **Gates**: `turbo_compare` updated (default transpiled; PASS 30 FAIL 0;
  sabotage fake MATCH landed 2x + killed). New `transpiled_compare` (shared
  map pins, frame 0/12 HUD equality, DIFF numbers, real ArrowRight through map
  key, transpiled canvas change, Step 12->13; PASS 8 FAIL 0; sabotage changes
  map right transpiled bit 1 -> 14, landed 1x + killed the mapped-ArrowRight
  canvas assertion).
- **Sweep before commit**: cargo test --release 451 lib + 195 bin pass (2 ignored); state gate
  90/90 hashes + 9/9 snapshots; fp PASS; render ALL GREEN; browser full PASS 149 FAIL 0 SKIP 0, sabotage 12/12 landed+killed.
- **Still left**: exact pixel parity (renderer/shader path parity; HUD out of
  canvas) is future work. NOT VERIFIED: hardware GPU/DPR scaling, sound,
  touch/mobile, key auto-repeat, IME.

## Slice 22 (2026-12-24, Part 2 Slice C) — per-frame WebGL call-stream proof (CALLS-MATCH/DIFF)

- **Goal**: prove per frame whether the original game and the transpiled cart
  issue the same WebGL calls (before any renderer work), with honest
  `CALLS-MATCH`/`CALLS-DIFF`, fixed mechanical divergences, and records
  complete enough for Slice D (real GL context on the transpiled side).
- **Original-side tracer (page-level only, HTML untouched)**:
  `web/turbo_compare.html` `origShim` wraps
  `HTMLCanvasElement.prototype.getContext` and returns a Proxy around the real
  WebGL context in transpiled mode. One canonical JSON line per method call:
  method name; handles as creation-order serials; uniform/attrib locations as
  `u:<name>`/`a:<name>`; f32 scalars as 8-hex bit patterns; matrices/uniform
  arrays as lowercase hex of little-endian f32 bytes; buffer data as length +
  FNV-1a-32; shader source as UTF-8 length + FNV-1a-32 + full text on first
  sight (seen-hash set); `drawElements`/`drawArrays` with mode/count/offset
  (and type/first); unknown methods recorded explicitly (`unknown:true`).
  Frame digest = FNV-1a-32 over the record lines (+ `\n`). Exposes
  `window.__GLTRACE__` (`count`, `digest`, `text`, `records`, `nextFrame`).
- **Transpiled-side tracer (runtime, `DOMJS_TRACE` off by default)**:
  `engine_profiles.sh` knob `domjs_trace` + `engine_config.zig`
  `DOMJS_TRACE`; trace hooks in `runtime/src/dom_gl.zig` called from
  `dom_js.biGL`; records in OutArena `.gltrace` (comptime-only section when
  the knob is on; `out_arena.resetUsed` added), outside `c.mem` and the state
  hash. `wasm_domjs.zig` getters `lila_js_gltrace_enabled/frame_reset/count/
  digest/ptr/len`; `web/js_cart.html` `glTrace()` / `glTraceNext()` and
  `readState()` fields. `scripts/build_web_js_wasm.sh --trace` builds
  `web/lila_domjs_trace.wasm` (1,098,310 B sha256 `96b104f0...`); knob-off
  `web/lila_domjs.wasm` 1,083,917 B sha256 `9ae3d23d...` (no trace code;
  default `web/lila.wasm` unchanged `2d684f2f...`). Compare page right side
  loads the trace wasm; metrics gain `calls`, `callStream(side)` dumps the
  whole frame JSON; new "GL CALL STREAM" panel.
- **Diff / gate**: new `transpiled_calls` leg uses frames 0/60/150 with the
  shared map seed/input; pins trace wasm; independently recomputes FNV
  digests, identical prefix and first divergence from the dumped streams;
  asserts counts and method sequence equal, only float payload records differ,
  record shape complete, HUD equal, pinned table. Measured:
  frame 0: 947/947 calls, 75 identical records, first diff #75 both
  `bufferData` (bytes 1680 fnv `9b00bc75` vs `bd5cb24d`), digests
  `a88828e3`/`6087dd67`, `CALLS-DIFF`; frame 60: 760/760, 2 identical,
  #2 both `uniformMatrix4fv` `u:uProj`, `fa88536d`/`e65d1433`, `CALLS-DIFF`;
  frame 150: 749/749, 2 identical, #2 both `uniformMatrix4fv` `u:uProj`,
  `84240701`/`d4a1e4a0`, `CALLS-DIFF`. Structural diffs 0; payload diffs
  199/204/214 (`uniformMatrix4fv` 175/198/208, `uniform3fv` 6, `bufferData`
  18 on frame 0 only; index buffers equal).
- **Mechanical fixes**:
  1. `dom_gl.getUniformLocation` now validates the uniform against the
     linked program's shader uniform hashes (base name for arrays) and returns
     -1 when absent, like real WebGL. Proven by frame-0 records #36/#38/#39/#48
     (original `ret:null` for `uPlayerPos`, `uTShad[0]`, `uPShad` on program 1
     and `uLight` on program 2; transpiled previously returned locations).
     After the fix all four match. Transpiled state hashes moved (loc numbers
     live in game state): frames 0/60/150 `213F8BFBC26B3D21` /
     `16B3BF7FC3BE2843` / `A4610793CF9CFABE`; standalone cart pins
     `BF6D1926E685904B` / `9BAAEE87D5BAD65B` / `DECCF8FE70EC5D87`. HUD and
     all pixel numbers unchanged (identical 21.2357%/21.2794%/21.2748%, diff
     154,857/154,771/154,780 px, max 229, mean abs 19.212/19.531/19.703).
  2. Original tracer now hashes shader source / info logs and frame digests as
     UTF-8 bytes (`TextEncoder`), not UTF-16 code units (em dash in the VS made
     record #2 read len 667/fnv `96ebdd7a` vs len 669/fnv `d5fd9ccc` for
     identical text). Record #2 now matches.
- **Remaining (honest)**: float value precision. Original computes in JS
  doubles then WebGL rounds to f32; the transpiled runtime computes in f32
  (`ffast` sin/cos, f32 matrices). Matrices mostly 1–5 ULP (44 near-zero
  cancellation fields per frame), `uColor` 1 ULP, 18/21 float vertex buffers
  differ in bits. Full `CALLS-MATCH` needs f64 arithmetic in the browser-JS
  runtime (numeric-model change), not a call-level fix; no diff papered over.
- **Sabotage twin**: served `web/js_cart.html` corrupts one transpiled record
  value (`"kind":35633` -> `"kind":35632`); landed 1x + marker and killed the
  leg on `transpiled calls frame 0: first divergence is the measured #75
  (both) bufferData` (first divergence moves to #0 both `createShader`).
  Base stream is already `CALLS-DIFF` on float values, so the sabotage shifts
  the first divergence to the expected injected index #0 (recorded honestly).
- **Docs**: `docs/TURBO_COMPARE.md` Part 2 Slice C (table, fixed, remaining),
  `docs/SLICE6_JS_ABI.md` (DOMJS_TRACE knob, getters, record shape, digest),
  `docs/BROWSER_GATE.md` (`transpiled_calls` leg + updated pins), `STATE.md`,
  `WORKLOG.md`.
- **Sweep before commit**: `cargo test --release` pass; `test_state_gate.sh`
  90/90 hashes + 9/9 snapshots; `test_fp_rules.sh` PASS; `render_gate.sh
  --strict` ALL GREEN; `test_browser_pages.sh` PASS 178 FAIL 0 SKIP 0,
  sabotage 13/13 landed+killed. Original HTML unchanged (175,236 B sha256
  `b331a246c15f4bc316c4de04b0b63d3eb7fca8d5605aa6e6761b804be659b396`).

## Slice 23 (2026-12-25, Part 2 Slice D) — real WebGL context, canvas pixel parity, two-part call verdict

- **Decisions (Sanad, logged, not re-asked)**: keep the f32 runtime numeric model;
  Slice C fixes and pin updates stand; route the cart's WebGL to a real context behind
  the same call boundary; do not commit `web/lila_domjs_trace.wasm` (build on demand,
  gitignore; committed default `web/lila_domjs.wasm` stays byte-identical); change the
  `transpiled_calls` verdict to STRUCT-MATCH + float budget with structural and float
  sabotages.
- **Real-context boundary**: `DOMJS_GLREAL` knob (`scripts/engine_profiles.sh`
  `domjs_glreal`, `runtime/src/engine_config.zig`), `--glreal` flag in
  `scripts/build_web_js_wasm.sh` -> on-demand `web/lila_domjs_glreal.wasm` (imports
  `env.lila_gl_bridge`, export `lila_js_glreal_set`). `dom_js.biGL` keeps the software
  raster as default; in real mode it forwards 33 ops through one bridge import to
  `web/js_cart.html`, which creates `canvas.getContext('webgl2') || getContext('webgl')`
  with the original attributes (alpha, antialias, preserveDrawingBuffer true,
  high-performance) and issues every call there. Strings/bytes cross by reading wasm
  memory at call time; shader source is the cart's GLSL text; compile/link status,
  info logs, attrib locations and uniform-location null/non-null come from the real
  driver; uniform locations get one bridge handle per (program, name) (the software
  table shares a slot per name across programs, which makes WebGL ignore uniforms of
  other programs); buffer handles/serials come from the software path. `?gl=real`
  skips the 2D frame copy, so the canvas holds pure GL output (in-canvas DOM overlay
  off). `?gl=soft` and existing pins stay byte-identical. `web/turbo_compare.html`
  gains `?gl=real` (right side `js_cart.html?gl=real...&wasm=lila_domjs_glreal.wasm`).
  Gate builds trace + real wasm on demand in `test_browser_pages.sh`; both artifacts
  gitignored.
- **Canvas pixel parity (seed 7, frames 0/60/150, canvas-only, overlay off)**: frame 0
  and frame 60 = 100.0000% identical (196,608 px, diff 0, max delta 0, mean abs 0);
  frame 150 = 99.9985% identical (196,605 px, 3 diff, max delta 25, mean abs 0.0002).
  Pinned floors 100 / 100 / 99.9984%. The 3 pixels are at (254,159), (255,159), (256,160)
  (horizon centre). Root cause of the 3 pixels: accepted f32 drift in
  `uModel` matrices amplified by a long translation lever (rotation differs ~0.0026 rad,
  translation ~0.15 units for one waving model). HUD numbers equal on all frames. The
  software state hash pins did not move (`213F8BFB...` / `16B3BF7F...` / `A4610793...`);
  real-mode JS state hashes are `602558EB...` / `6EE111D9...` / `06150E47...` because the
  real uniform-location handles live in the cart JS heap (rendering-only change).
- **Two-part verdict**: `transpiled_calls` now asserts (a) STRUCT-MATCH (counts, call
  order, method at each index, non-float args, shader source bytes, draw granularity, no
  unknown methods): passes on all frames; (b) float budget at field magnitude scale: all
  non-`uModel` fields <= 8 ULP (measured max 1.000 / 1.000 / 5.000 ULP, over-1 0/0/2) and
  `uModel` matrices <= pinned measured bounds 1 / 35 / 4900 ULP (measured 1.000 /
  34.063 / 4895.545 ULP, over-1 0/95/225); raw element ULP is reported too (large where
  an element is near zero or lever-amplified). `bufferData` float payload is fnv-only, 18
  payload diffs frame 0 / 0 / 0. A strict 8 ULP bound on ALL fields fails on frames 60
  and 150 because of `uModel`; reported, not hidden (needs Sanad decision: f64 model or
  keep `uModel` as tracked class).
- **Sabotages**: structural = served `js_cart.html` drops the last `drawElements` record
  from transpiled trace text (landed 1x, failed STRUCT-MATCH); float = served
  `js_cart.html` adds 1e-3 to the first `uniformMatrix4fv` element in transpiled trace
  text (landed 1x, failed float budget); pixels = served `js_cart.html` bridge defers the
  last draw of each frame and drops it at the next clear (landed 1x, frame 0 identical
  94.2413%, failed frame 0 floor assertion; all 3 floor assertions fail). Sabotage loop
  now supports extra jobs per leg (14 legs, 15 jobs).
- **Docs**: `docs/TURBO_COMPARE.md`, `docs/SLICE6_JS_ABI.md`, `docs/BROWSER_GATE.md`,
  `STATE.md`, `WORKLOG.md`. Original HTML and `web/lila.wasm` unchanged.
- **Sweep before commit**: `cargo test --release` pass; `test_state_gate.sh` 90/90
  hashes + 9/9 snapshots; `test_fp_rules.sh` PASS; `render_gate.sh --strict` ALL GREEN;
  full `test_browser_pages.sh` PASS 182 FAIL 0 SKIP 0, sabotage 15/15 landed+killed.

## Slice E1 final (2026-12-25) — strict 8 ULP incl uModel, real pixels 100%

- Mechanical promotion in `scripts/js_front.mjs`: backward demand from all WebGL
  float sinks through pure arithmetic/sqrt/select/min/max/fabs to source
  bindings and object fields; no name heuristics. Promoted bindings `arr f64
  __qg`, fields `arr f64 __qf<idx>` + u16 sidecar, `qt_*` f64 temporaries, f32
  cast at every sink. 207 `__qg` slots across top-level and 37 functions
  (e.g. `update` locals dt/target/rel/homeX/blocked/bored/nl/zMid/...,
  `render` locals, `mul/trans/ts/scale/rotX/rotZ/persp/lookAt` temporaries,
  top-level `wheelSpin`, `speed`, `px`, `playerY`, `driveT`, `time`, ...);
  41 promoted object fields (`x z y vy t speed ...`).
- Measured without F64_SIN/COS: frame60 7.46875 ULP pass, frame150 `uModel`
  32.75 ULP fail -> added `F64_SIN`/`F64_COS` to `spec/render_spec.toml`,
  shared `ffast.f64_sin/cos`, bridge exports and C/LLVM AOT arms; all tiers
  bit-exact. Frame150 traffic differed by one lane-change frame from an f32
  clock quantization (4e-8 s); fixed by `dom_js.frameBegin` double-clock
  accumulation split into 3 f32 cells and rAF f64 reconstruction.
- Resulting strict `transpiled_calls` (all float fields <=8 ULP incl `uModel`):
  frame0 max 1.000 (`uColor`), uModel 0.286/over1 0, total over1 0; frame60
  max 2.000 (`uModel`), uModel 2/over1 1, total over1 1; frame150 max 8.000
  (`uModel`), uModel 8/over1 1, uView 5/over1 2, total over1 3; all other
  fields 0. `transpiled_pixels_real` `?gl=real` (`lilaGlReal:true`) 100.0000%
  at 0/60/150 (diff 0, max delta 0, mean 0), floors 100/100/100%.
- Sabotages asserted landed before judged: drop last draw FAILS STRUCT-MATCH;
  +1e-3 first matrix element FAILS float budget; `f32chain` (`wheelSpin` forced
  back to f32 via temp cart build) FAILS budget with frame60 uModel 99.8125
  ULP; pixel draw-drop FAILS floor at 94.2413% frame0 (all 3 floors).
- Pins moved only for transpiled cart: `.libyte` 84179751/489,520 ->
  f1604f73/543,529; `.lila` 970bc90f/1,237,535 -> 6958c975/1,369,783;
  `web/lila_domjs.wasm` 9ae3d23d/1,083,917 -> f9e4739f/1,087,062; state
  BF6D1926E685904B -> CB5E158A1F381F8F (frame0), 9BAAEE87D5BAD65B ->
  82C5BD405D755F97 (frame10), DECCF8FE70EC5D87 -> CE76FCBCB39B656D (Arrow).
  Original HTML b331a246... and web/lila.wasm 2d684f2f... unchanged; goldens
  unchanged. Docs: STATE.md, WORKLOG.md, docs/TURBO_COMPARE.md,
  docs/SLICE6_JS_ABI.md, docs/BROWSER_GATE.md.

## Slice E1 follow-up: full-f64 promotion blocked by baseline-f32 Slice 1 expectations (not committed)
- Current uncommitted workspace: all game functions promoted to f64 accumulator
  chains with clock accumulator bridge. `transpiled_calls` passes strict <=8 ULP
  including `uModel` (frame0 max 1; frame60 max 2; frame150 max 8; total over-1
  components 3, uView 5/2). Real WebGL `transpiled_pixels_real` PASS 10/0:
  frames 0/60/150 each 100.0000% (196608 px identical, diff 0), lilaGlReal true.
- ROOT CAUSE blocker: `test_turbo_rush_full.sh` Slice 1 gameplay/quiz expects the
  baseline f32 RNG/control trajectory. Full f64 physics diverges from baseline
  f32 at tick 191 (baseline collision consumes 1 extra rnd call in the 2-call
  collision branch); the RNG stream shifts, default Q1 becomes `2 + 5 = ?`
  (score 147/169) instead of `6 + 5 = ?` (score 168/169), and gameplay frames
  diverge (18 failed gameplay checks: traffic/ramp/magnet/Wrecked at fixed
  frames). Baseline cart itself fails the strict ULP gate (frame60 uModel max
  34.0625 ULP / 65 over1; frame150 max 4895.609 ULP / 194 over1), so simply
  dropping to baseline does not satisfy E1 either.
- Conflict is E1 strict f64-original gate (frames 0/60/150) versus baseline-f32
  Slice 1 assertions. Needs a split step: dual f32 control shadow (baseline
  f32 decisions/RNG/score) plus f64 render state, or a spec decision to update
  Slice 1 expectations. Per instruction, step is split; no commit/push made.

## Slice E1 narrowed slice result: stop and report to Sanad (not committed)
- Narrowed pass now promotes only the backward slice from WebGL float sinks
  (uniformMatrix4fv/2fv/3fv/4fv, bufferData Float32Array) through local pure
  arithmetic and typed-array element stores. qFields=[] (object fields are
  f32 boundaries), qRawAll removed, dom_js clock bridge reverted to HEAD.
  qAllowedFns = 23 functions (matrix helpers 5-23, M/M2 builders, scene geometry
  and draw/render); gameplay update/frame stay f32. fsin 13 / fcos 7 still
  emitted, so F64_SIN/COS are needed.
- STRUCT-MATCH passes at frames 0/60/150 (call counts/order/draws match
  original; gameplay baseline behavior restored).
- Strict ULP fails: frame 0 OK max 1 ULP; frame 60 uModel max 34.000 ULP,
  88 over 1 (budget 8); frame 150 uModel max 4895.547 ULP, 225 over 1.
  uColor <=1 ULP; uView <=5 ULP. Baseline f32 had 34.063/65 and
  4895.609/194, so the residual is the f32 gameplay-state boundary, not
  matrix-chain arithmetic.
- Real WebGL pixels (`?gl=real`, lilaGlReal true): frame 0 100.0000%,
  frame 60 100.0000%, frame 150 99.9985% (3 px diff, max delta 25),
  FAIL vs 100% floor.
- Per instruction: no dual-state shadow, no Slice 1 expectation change, no
  commit/push. Blocked on Sanad decision: E1 8-ULP original-match requires
  promote game-state accumulators (which changes baseline gameplay/RNG), or
  the 8-ULP floor / Slice 1 baseline expectations need a decision.

## Slice E1 wide promotion restored + fresh verification (no commit, pins untouched)
- Restored wide promotion in scripts/js_front.mjs (no RNG/field/condition exclusions; F64_SIN/COS kept) and dom_js.zig rAF 3-part f64 clock bridge. Clean rebuild: turbo_rush_html.lila 1369424 B, libyte 543219 B sha256 8162abad..., different bytes from earlier reference artifact 9abc4ee2... (source rerun).
- Fresh transpiled_calls: frames 0/60/150 STRUCT-MATCH, floatBudget=OK; uModel max ULP 1.000/2.000/8.000, over1 0/1/1; uColor <=1; uView <=1 at frames0/60 (frame150 uView max5, 2 over1). PASS 23 FAIL 0 SKIP 0; sabotage legs drop draw, +1e-3 float, and forced f32 wheelSpin all landed+killed.
- Fresh transpiled_pixels_real ?gl=real: PASS 10 FAIL 0 SKIP 0, sabotage landed+killed. (Earlier narrow failed frame150 99.9985%; wide gate leg passes.)
- cargo test --release (compiler): 195 passed, 0 failed, 2 ignored.
- test_state_gate.sh: PASS 90/90 hashes + 9/9 snapshots. test_fp_rules.sh: PASS. render_gate.sh --strict: OPT_RENDER GATE ALL GREEN. test_browser_pages.sh: 8 legs passed incl compare/compare438 etc (see /tmp/wide_browser.log); sabotage legs pending/complete log.
- Original pinned source sha b331a246... unchanged; web/lila.wasm pin unchanged.
- Phase [8] on fresh wide build (gate runner): 24 failures (6 quizdef, 18 game), same rows as /tmp/tfull.log: Q1 text 2+5, options 4A7B6C10D, correct=[] score169->169 delta0 quiz doesn't close blue=8993 white=47329; gameplay collision lost0 red_px0; ramp orange_px10; magnet item red_px0; traffic yellow0; coin0; player red_body264; Wrecked white10608 title0 yellow0 overlay none stats 0/0m/0 hearts none lost; magnet chip hidden timer0 orange0.
- Gate compare state hashes: frame0 original 8ECCB1855B79D83B, wide cart C48861A455DD5E40; frame60 original C257EB89941181BA, wide 504048C8955443DA; frame150 original FD54B951A7E9282D, wide 500588D9974CA5F1. Old f32 baseline run hashes (earlier browser log) 63908DE5827174BA / 7116BDB53AE6FE4D / 8DE044E496CCF4EA.
- Pin list: all 24 phase-[8] rows where wide cart from pinned original SRC disagrees with stale pins; pin texts live in scripts/test_turbo_rush_full.sh [8]. Original values from gate harness equal fresh wide cart values for those rows; rows not measurable through gate phase-[8] NOT MEASURED and excluded. Pins not edited.

## Slice E1 browser-oracle check (original HTML vs f64 cart) — STOPPED ON DIVERGENCE, no pins changed
- New read-only Chromium harness: `scripts/turbo_browser_oracle.mjs` (Playwright Chromium 131, serves repo read-only over 127.0.0.1; pinned source never modified; addInitScript test clock + xorshift32 RNG mirroring the browser JS runtime; same seeds word0=0x00070100, same input masks/pulses, same timer rule ceil(ms*60/1000)). Scenarios: quizdef (866f, answer pulse 700/701), game (2600f, quiz off), magnet (1700f, left held 1460..1639). DOM + 512x384 screenshot pixel counts at the phase-[8] sample ticks.
- Artifacts: `build/orig_browser_oracle.json` (+ `.log`, screenshots in `build/orig_oracle_shots/`). Source sha256 before/after = b331a246c15f4bc316c4de04b0b63d3eb7fca8d5605aa6e6761b804be659b396 (unchanged, matches pin). Cart side read from fresh gate run `build/turbo_rush_full/` (cart sha 8162abad…).
- Result: 21 of 24 predicate rows agree (rows 1-10, 14-24), 3 DIVERGE; no pin written, gate script untouched, no commit.
  - Row 11 L1110 traffic car yellow f1600: original 218, cart 0.
  - Row 12 L1111 coin trail f1600: original 295, cart 0.
  - Row 13 L1112 player car red body f1600 (region 180..305,255..340): original 264, cart 2643.
- Root cause: original page and current f64 cart diverge in game trajectory between frame 880 and 960. Frame 880 matches (score 225, coins 0, speed 102). Original: coins 0→5 at 960 (pickups ticks 909/921/934/947/959 in center lane), score 323 at 960, 553 at 1520, 669 at 1600 (15 coins, speed 118, 0 hearts lost), 1364 at 2480, 1405 at 2599 (1 heart lost, speed 142). Cart: coin 1 / score 263 at 960, 433/1 at 1520, 457/1 at 1600 with 1 heart lost and speed 78 (collision ~1400s), 1012 at 2480, 1059/1 at 2599 with 2 hearts lost. Also quizdef close: original panel still open at 780, closes at frame 802 (timer rule), blue 9957→0, white 47533→5007; cart run is 800 frames so close frame is not measured on the cart side.
- Consequence: rows 7 (L1092) and 21 (L1141) agree only on the boolean (no heart lost at 960; not all hearts lost at 2599) but the underlying heart counts differ (original 0@1600, 1@2599; cart 1@1600, 2@2599). The stale pins (correct tile, Wrecked screen, old Q1 text) are confirmed stale against the original HTML, but the 24 pins cannot be re-recorded yet because the f64 cart still disagrees with the original on gameplay state. Next: align game-condition/RNG stream (f32 condition branches, spawn/coin/collision timing) before any pin update; rows 11-13 must agree first.

## Slice E1 final verification (2026-12-25) — original trajectory parity, 24/24 rows, gate green

- Three root causes fixed at frontend/runtime level (no game special-casing):
  1. `runtime/src/dom_js.zig` `.arr_splice` shift loop direction (ascending vs
     descending) fixed.
  2. `scripts/js_front.mjs` `qCondExpr` now evaluates promoted f64 conditions
     (tick-191 collision branch RNG call count).
  3. `scripts/js_front.mjs` nested member accesses (`a[i].field`, `obj.a.b`)
     were wrongly on `qFieldBypass`; promoted-field stores through nested member
     nodes (e.g. `ramps[i].z += speed * dt`) wrote only the plain f32 property
     and left the `__qf` side table stale, so JS callbacks/aliases read stale
     values (ramp never moved -> car3 missed the lane-change trigger at tick
     1127 -> RNG offset -> divergence at frame 1559). `qFieldBypass` is now a
     `Set` and nested member nodes whose field is promoted are un-bypassed in
     the demand scan; qFields stays at 40 (no arrays-plane overflow).
- Rebuilt cart via `scripts/build_transpiled_turbo.sh`: `.libyte`
  `0c6058ae56a9099ede7dc61f2b6dba80421d359ad0daeb3010223d6abbf9e5c1` (543,941 B),
  `.lila` `fd4d24047e45b6bc7d83cecbf9163429eea438255f18c2093d235eafbc5d0ec9`
  (1,370,875 B); `web/lila_domjs.wasm`
  `fc9fc5e735c10fbf0e5932b393c493ab66c70778d7957728241c13dfa203a1b3`
  (1,087,366 B, reproducible via `scripts/build_web_js_wasm.sh`).
- Browser oracle (`scripts/turbo_browser_oracle.mjs`, unmodified original HTML
  sha256 `b331a246c15f4bc316c4de04b0b63d3eb7fca8d5605aa6e6761b804be659b396`):
  `ORACLE rows=24 agree=24 diverge=0`,
  `ORACLE trajectory frames=2600 compared=2600 divergences=0`.
- Phase-[8] pin corrections from original browser evidence: ramp detector
  centered on the original's rendered ramp body `(237,148,26)` (original 520 px,
  cart 684 px; pin `ramp >= 50` restored, was mistakenly `ramp < 50` from a
  predicate centered on the cart's bright face); coin detector centered on the
  original native bright face `(251,206,62)` tolerance 10 around `(253,207,62)`
  (original screenshot 471 px, cart 900 px; pin `coin >= 40`).
- Full sweep: `test_turbo_rush_full.sh` PASS 48 FAIL 0, including both new
  sabotage legs (trajectory parity and oracle corruption landed and killed).
  `cargo test --release` 195 passed / 0 failed / 2 ignored;
  `test_state_gate.sh` PASS 90/90 hashes + 9/9 snapshots; `test_fp_rules.sh`
  PASS; `render_gate.sh --strict` ALL GREEN; `test_browser_pages.sh` PASS 182
  FAIL 0 SKIP 0 with 16/16 sabotage legs landed+killed, including
  `transpiled_calls` PASS 23/0 (uModel max 1/2/8 ULP at frames 0/60/150) and
  `transpiled_pixels_real` PASS 10/0 (100% real-WebGL pixels 0/60/150).
- `transpiled_cart` browser state pins moved with the final cart:
  frame0 `5EC091A48C71B084`, frame10 `BABCFE71699110CD`, ArrowRight frame10
  `216C0381F06DBEEE` (updated in `scripts/browser_pages.mjs` and
  `docs/BROWSER_GATE.md`).

## Slice E2 (2026-12-25) — in-process integer equivalence oracle (`omniopt-vdp` + EGGCORE) in `lilac`

- **Wiring**: `compiler/src/opt/equiv.rs` + `compiler/omniopt_egg` thin path
  crate (compiles existing SOUL `eggcore.rs`, `vdpterm.rs`, `latency.rs` and
  minimal job types unchanged; native `Instant = std::time::Instant`, no
  wasmtime dependency). `lilac` links `omniopt-vdp` and `omniopt-egg` as path
  deps; no shell-out. `compile_source` clones the pre-optimisation SSA module,
  calls `ssa_ctx::optimize`, then `equiv::check_and_repair(pre, &mut module)`
  before verify/codegen.
- **Oracle**: per function, original lowering vs optimised lowering; pure
  expression fragment is wrapping ring `add/sub/mul/and/or/xor`, bool
  `and/or/xor`, `eq/ne` comparisons, integer/bool constants/args. Width is
  min(max type bits, 16) for the prover. Verdicts: PROVED re-verifies the
  certificate; REFUTED replays the witness with an independent evaluator and
  requires disagreement, logging inputs; BOUNDED-EQUIVALENT writes the bound
  (16-bit exhaustive when full width >16, or sample step count); INCONCLUSIVE
  carries the prover/fragment reason. EGGCORE rewrite side saturates the
  original tree with axiom rules and extracts a Pareto-cheaper candidate; a
  candidate produces an extra `<fn>@eggcore` pair (never spliced into code).
  Auto-repair: REFUTED restores the verbatim pre function and logs
  `[auto-repair] <fn>: <reason>`.
- **HARD RULE**: `has_float` check runs before lower/fragment checks; any
  f32/f64 param/ret/type/const/op (including E1 promoted f64 chains) returns
  INCONCLUSIVE with "omniopt-vdp is integer-only: prover has no float theory;
  covered by Chromium pixel + trajectory check (scripts/turbo_browser_oracle.mjs
  and transpiled_pixels_real)". Verbatim lowering kept; never PROVED/REFUTED.
- **BuildReport**: `[equiv] <pair>: <verdict>` per pair and `[equiv] summary:
  compared=... PROVED=... BOUNDED-EQUIVALENT=... REFUTED=... INCONCLUSIVE=...
  auto-repaired=...`; existing report lines unchanged.
- **Production counts (Turbo Rush)**: compared 251, PROVED 0,
  BOUNDED-EQUIVALENT 0, REFUTED 0, INCONCLUSIVE 251 (229 float-theory,
  22 void-return / outside pure-expression fragment), auto-repaired 0.
  A pre-change `game.libyte` rebuilt from the same old `game.lila` had the
  same sha256 (`4fdb38dd...`) as the pre-E2 artifact; compiled output is
  byte-identical with the oracle active.
- **Unit leg**: `equiv::tests` 5 tests (PROVED, REFUTED replayed, BOUNDED at
  stated 16-bit width, float INCONCLUSIVE, auto-repair restore). Sabotage
  env `LILA_EQUIV_SABOTAGE=proved|refuted|bounded|float|repair` each prints
  "EQUIV SABOTAGE landed" (asserted) and fails the target test: 5/5
  landed+killed.
- **Gate sweep**: `cargo test --release` PASS (456 lib incl. 5/5 equiv unit + 5/5 sabotage, 195 bin, 2 ignored); `test_state_gate.sh` 90/90 hashes + 9/9 snapshots; `test_fp_rules.sh` PASS; `render_gate.sh --strict` ALL GREEN; `test_turbo_rush_full.sh` PASS 48 FAIL 0 (oracle rows=24/24 agree, trajectory frames=2600 compared=2600 divergences=0, trajectory parity and sabotage landed+killed); `test_browser_pages.sh` PASS 182 FAIL 0 SKIP 0 with 16/16 sabotage landed+killed incl. transpiled_calls PASS 23/0 (uModel max 1/2/8 ULP at frames 0/60/150) and transpiled_pixels_real PASS 10/0 (100.0000% frames 0/60/150). Environment note: full turbo run needs `LILA_PLAYWRIGHT_DIR`/`NODE_PATH` exported (`$HOME/browser/node_modules`) because trajectory-check mode loads Playwright at module load; first run without it gave 46/2 ('cannot load playwright'), rerun with env gave 48/0. No golden hash moved, original HTML sha b331a246... unchanged.


## Slice E3 (2026-12-25) — equivalence oracle covers real integer code

- **Passes checked and routed**: `compiler/src/opt/ssa_ctx.rs` integer
  constant/phi/branch folds (new `IntRewrite` records with folded value) are
  reconstructed pre vs post in `opt/equiv.rs`; `compiler/src/opt/ranges.rs`
  (only runs with `optimize: true`) supplies narrowed/declared field widths,
  array element widths and `synth_width` via `WidthInfo::from_ctx`; pure
  integer/bool expression roots in every function are compared pre vs post on
  real LILA-SSA (`opt/equiv_e3.rs`). The oracle call moved after
  `run_opt_passes` so range widths exist; pre-optimisation module is retained
  and the module is re-verified after repair. `opt/fsm.rs`, `opt/physics.rs`,
  `opt/soa.rs` were inspected: they operate on AST/Ctx before SSA and do not
  rewrite the SSA module, so they produce no SSA pre/post rewrite pairs (FSM
  tables/plans are consumed at codegen).
- **Width policy**: interval widths with leaves at declared/narrowed/array
  width (Turbo u16 globals/arrays) or range-synthesized width (fixture hp u8 ->
  u3); intermediates max; width >16 short-circuits to INCONCLUSIVE naming the
  width and the 16-bit limit; <=16 goes to `omniopt-vdp`; Exhaustive below the
  natural SSA width becomes BOUNDED-EQUIVALENT with stated bound;
  congruence/affine-ring are PROVED. Float whole-function rule unchanged: any
  f32/f64 function returns INCONCLUSIVE with "no float theory" and names the
  Chromium checks; integer expression pairs inside float functions are separate
  rows and never change the float row.
- **Turbo Rush counts**: `compared=1351 PROVED=359 BOUNDED-EQUIVALENT=0
  REFUTED=0 INCONCLUSIVE=992 auto-repaired=0`. 251 whole-function rows = 229
  float + 22 void/outside-fragment; 1100 integer pairs = 359 PROVED
  (`congruence-anf`, width 16) + 741 INCONCLUSIVE at width 17 (wider chains,
  e.g. `base + N`). Turbo has 0 int/phi/branch folds, so PROVED rows are
  unchanged integer expression pairs at declared u16 width, not optimiser
  rewrites; no shipped rewrite was rejected. Turbo `game.libyte` sha256
  unchanged `4fdb38ddf557de7fdd5372923088780242dee9a1a4c5bbffc9f0ca47ced98bea`.
- **Integer-heavy fixture**: added `tests/equiv/integer_oracle.lila` with
  `optimize: true`, global `hp: u8 -> u3`, int const/phi/branch folds and a
  u64 wide chain. Summary `compared=18 PROVED=8 BOUNDED-EQUIVALENT=0 REFUTED=0
  INCONCLUSIVE=10 auto-repaired=0`: PROVED 7 affine-ring + 1 congruence-anf
  (whole `folded`/eggcore, `folded#const@b0.r2/r4`, `phi_fold#phi@b3.r4`,
  `branch_fold#const@b0.r2/r4`, `branch_fold#branch@b0`); INCONCLUSIVE 3
  width-32, 2 width-64, 2 control-flow whole functions, 3 void. Cart sha256
  `fb5b39fa134a1c9b4da531644320ffc8bdad8d0680cdf2c1231545d199bd4f16`.
- **Auto-repair (test-only sabotage, no natural REFUTED in tree)**: running
  `LILA_SABOTAGE_FOLD=1 lilac build tests/equiv/integer_oracle.lila` gives
  `compared=17 PROVED=2 REFUTED=5 INCONCLUSIVE=10 auto-repaired=5`; every
  REFUTED row logs `witness=replayed`, five `[auto-repair]` rows restore
  verbatim lowering, and the repaired cart is byte-identical to the clean
  fixture cart (`fb5b39fa...`). Unit auto-repair leg also asserts module
  equality with pre and equal witness-input evaluation. This rewrite is
  synthetic/test-only.
- **Unit/sabotage**: `equiv::tests` now 8 tests (added wide-chain width reason,
  recorded const fold pair, recorded branch fold pair; existing 5 legs kept
  and auto-repair strengthened). Sabotage `LILA_EQUIV_SABOTAGE=proved|refuted|
  bounded|float|repair` all print "EQUIV SABOTAGE landed" and fail: 5/5
  landed+killed (proved 1 failed, refuted 1, bounded 1, float 1, repair 1 in
  debug; release run showed 3/2/1/1/1 due to extra tests sharing tags).
- **Gates**: `cargo test --release` 459 lib (incl. 8 equiv) + 195 bin pass,
  2 ignored; `test_state_gate.sh` 90/90 hashes + 9/9 snapshots; `test_fp_rules.sh`
  PASS; `render_gate.sh --strict` ALL GREEN; `test_browser_pages.sh` PASS
  182 FAIL 0 SKIP 0, 16/16 sabotage landed+killed, `transpiled_calls` PASS
  23/0 (max ULP 1/2/8 at frames 0/60/150; uModel 0.286/2/8, frame-0 max is
  uColor 1.0), `transpiled_pixels_real` PASS 10/0 (100% at frames 0/60/150);
  `test_turbo_rush_full.sh` PASS 48 FAIL 0 (browser oracle rows=24/24 agree,
  trajectory frames=2600 compared=2600 divergences=0, trajectory and oracle
  sabotage landed+killed, original HTML sha b331a246... unchanged, cart
  543960 B sha 4fdb38dd...).


## Slice E4 (2026-12-27) — deterministic differential fuzzer (original HTML vs cart)

- **Tool**: `scripts/turbo_diff_fuzz.mjs` runs `demo/turbo_rush/turbo_rush_source.html`
  (sha256 b331a246... unchanged) and the committed cart
  `turbo_rush/turbo_rush_html.libyte` (sha 0c6058ae...) in two headless Chromium
  processes (Playwright; `web/js_cart.html?compare=1&gl=real`, glreal wasm),
  reusing the E1 addInitScript clock/xorshift32 pattern (served HTML bytes
  never changed). Fixed checked-in runs (5 seeds / 5 input scripts):
  r1_base40 seed 148, 40 ticks, Enter start only; r2_steer seed 7, 140 ticks,
  left/right steering, Space boost, Escape pause/resume, Enter pulse during PLAY;
  r3_delay seed 999999, 100 ticks, delayed Enter at tick 5 + steering/boost/
  pause/resume; r4_quiz seed 1234, 900 ticks, 6-tick left/right taps every 30
  ticks, boost windows, pause/resume, Enter (default quiz opens at 678, fresh
  tap at 702 answers, play resumes); r5_mix seed 424242, 160 ticks, mixed
  steering + boost, pause/resume, Enter pulse. All runs assert dtMs=1000/60,
  originMs=0 (see limitations).
- **Checks per sampled tick (22)**: canonical FNV-1a-64 state hash over tick +
  11 DOM fields + heartsAlive; each DOM text field; 6 canvas region predicates
  copied from the existing oracle rows 8-13 (collisionRed>=30, rampOrange>=50,
  magnetRed>=60, trafficYellow>=150, coinTrail>=40, playerBody>=200); player
  car row-filtered bbox (rows with >=5 px, tolerance 2 px); 16x12 canvas block
  mean RGB fingerprint (max block/channel delta <= 1.0); page errors. Raw
  engine hashes (original closure FNV vs cart lila_state_hash) are different
  spaces and recorded for diagnostics only.
- **Measured** (final gate run): runs=5, ticksPerRun=40,140,100,900,160,
  totalTicks=1340, samples=35, checks=770, mismatches=0, wallTimeMs=87172
  (87.172 s). Earlier identical full runs on this shared VM measured 178.927 s
  and 207.979 s (load variance).
- **Gate** `scripts/test_turbo_diff_fuzz.sh`: PASS 6 FAIL 0. Sabotage legs
  landed and killed (screenshots + mismatch JSON saved, source pin checked):
  orig_input original-only Escape at tick 0 (state_hash tick 0, speedVal 0 vs
  34); cart_input cart-only Escape at tick 0 (state_hash tick 0, speedVal 34 vs
  0); cart_byte served cart byte 0 0x4c -> 0xb3 (disk sha 0c6058ae... -> served
  757bd8b7..., cart_boot tick 0 bad magic). `[8a2]` smoke leg added to
  `scripts/test_turbo_rush_full.sh` (`--smoke`: r1,r2,r3; 280 ticks, 17 samples,
  374 checks) using the gate-built game.libyte: PASS 49 FAIL 0 (smoke 24.492 s).
  Other gates: cargo test --release 459 lib + 195 bin PASS; state gate 90/90
  hashes + 9/9 snapshots PASS; fp rules PASS; render gate ALL GREEN;
  browser_pages PASS 182 FAIL 0 SKIP 0 (16/16 sabotage landed+killed).
- **Limitations stated plainly**: clock step-pattern/origin variation is not
  faithfully mirrorable — cart runtime `frameBegin` (`runtime/src/dom_js.zig`)
  fixes 60 Hz and passes the f64 timestamp as hi/mid/lo limbs; a shifted f64
  origin or f32-truncated timestamp in the shim changes dt in the last bits and
  flips branches (measured score 168 vs 169 and quiz question divergence at tick
  678), so all runs assert dtMs=1000/60, originMs=0. No pointer/touch canvas
  steering or DOM button clicks (cart compare host has no such input channel).
  Turbo Rush has no jump control (Space/Up/w boost used). Enter restarts only
  from OVER, not reached in budget. qGrid DOM text is not compared (cart host
  domText returns the element's own text only). DOM-overlay pixel rows 5,6,
  14-16,24 are not compared as pixels (cart compare host renders no DOM
  overlay); covered by DOM text/class checks (banner visibility not directly
  compared). Exact canvas pixel hash is not gated (clean runs show tiny GPU
  raster deltas); the 16x12 block fingerprint with tolerance 1.0 covers
  scenery/seed changes instead.

## Slice E5 (2026-12-27) — clock control + pointer/touch/DOM-click channels

- **Clock root cause (E4 divergences fixed)**: the compiled cart reads
  `let last = performance.now()` once at script start through the f32 clock
  cell H_NOW, which was fixed at 0; a non-zero origin therefore leaked a whole
  offset into the first `dt` (clamped to 0.04 s), while per-tick timestamps
  truncated to f32 changed `dt` in the last bits and flipped real branches
  (E4 measured score 168 vs 169 and quiz text difference at tick 678). Fix in
  `runtime/src/dom_js.zig` (compiled only when `DOMJS_GLREAL`, so the committed
  default `web/lila_domjs.wasm` stays byte-identical sha256 `fc9fc5e7...` and
  `web/lila_domjs_glreal.wasm` sha256 `77972cc9...` is built on demand):
  `clockSetOrigin(origin_ms: f64)` sets the initial H_NOW before `lila_init` and
  refuses (rc -1) any origin not exactly representable in f32 instead of
  rounding; `clockSetNext(now_ms: f64)` stores the host-fed exact per-tick
  timestamp and `frameBegin` splits it into the existing hi/mid/lo f32 limbs
  that the E1 promoted rAF callback reconstructs as an exact f64 sum. With no
  host clock calls the old fixed 60 Hz path from origin 0 is unchanged.
- **Clock API**: `web/js_cart.html` reads `window.__JS_CLOCK_ORIGIN__` before
  boot, calls `lila_js_clock_set_origin(f64)` before `lila_init`, and exposes
  `__JS_COMPARE__.step(mask, nowMs)` (calls `lila_js_clock_set_next(f64)` before
  `lila_frame`), `.clock()`. Exports exist only in the glreal build.
- **Input channels wired (only ones the original page listens to)**: the
  original registers Pointer Events (canvas `pointerdown`/`pointermove`
  steering, `boostBtn` `pointerdown`, window `pointerup`/`pointercancel`) and
  Element `click` handlers on menu/HUD buttons (`startBtn`, `pauseBtn`,
  `resumeBtn`, `againBtn`, `muteBtn`, swatches, mode/gear/teacher buttons). It
  registers no `touchstart`/`touchmove`/`touchend` and no `mousedown`/
  `mousemove`/`mouseup` listeners, so those names are not separate channels: a
  touch drag arrives through pointer events with `pointerType: "touch"`.
  `web/js_cart.html` adds `__JS_COMPARE__.pointer({type,target,x,y,pointerId,
  pointerType})` and `.click(id)`, backed by glreal-only exports
  `lila_js_host_pointer` / `lila_js_host_click` in `dom_js.zig` +
  `wasm_domjs.zig`; pointerdown/move dispatch to the target element's listeners,
  pointerup/cancel to the global listener list, click to the element's click
  listeners (same event objects as the runtime's own DOM event path).
- **New checked-in runs** (E4's five runs unchanged; same 22 checks, sampling
  and stop-on-first-mismatch): `r6_clock` seed 20261227, 700 ticks, clock
  `{originMs: 12345, pattern: [1000/60, 16.0, 17.0]}`, key steering/boost,
  samples [0,60,120,240,360,480,600,678,690,699]; `r7_pointer` seed 31337,
  112 ticks, mouse-pointer canvas drag (down/move/up tick 5/20/35/50 + 75/95),
  sampleEvery 14; `r8_touch` seed 8181, 112 ticks, touch-pointer drag
  (`pointerType: "touch"`, pointerIds 11/12), sampleEvery 16; `r9_click` seed
  5150, 112 ticks, DOM clicks `startBtn@0`, `pauseBtn@60`, `resumeBtn@70`,
  sampleEvery 16. Both sides receive identical harness-computed f64 timestamps
  and the same scheduled pointer/click events before the frame callback.
- **Measured final gate run**: runs=9, ticksPerRun=40,140,100,900,160,700,112,
  112,112, totalTicks=2376, samples=70, checks=1540, mismatches=0,
  wallTimeMs=559515 (559.515 s) on the shared VM under load. New-run breakdown:
  r6 109253 ms, r7 13814 ms, r8 12098 ms, r9 10693 ms (145.858 s new; the five
  E4 runs alone took 413.589 s in the same loaded run; earlier probes measured
  r6 93.513 s at 760 ticks and r7/r8/r9 75.688 s total, E4 main 65.394-87.172 s
  in lighter periods). No speedup claim; timings are noisy.
- **Gate `scripts/test_turbo_diff_fuzz.sh`**: PASS 9 FAIL 0. Existing three
  sabotage legs unchanged and still landed+killed (`orig_input`, `cart_input`,
  `cart_byte`). New legs: `cart_clock_origin` (r6_clock cart origin 12345 ->
  12349 ms only, original keeps 12345) KILLED rc=3 tick 0 `pixel.canvasBlocks`
  maxDelta=4.650 overTolerance=43/576; `cart_pointer` (r7_pointer cart-only
  sticky left pointerdown target=c x=60 y=200 pointerId=99 pointerType=touch at
  tick 1, original none) KILLED rc=3 tick 14 `pixel.playerBodyBbox` (original
  bbox x 226..322 vs cart 196..290); `cart_click` (r9_click extra cart-only
  `pauseBtn` DOM click at tick 0 after original's `startBtn`) KILLED rc=3 tick
  0 `state_hash` (speedVal original 34 cart 0, heartsAlive original 3 cart 0).
  Each asserts landed log line, rc=3, mismatch JSON (run/seed/tick/check +
  screenshots >100 B), and source pin unchanged.
- **Other gates**: cargo test --release from compiler/ 195 passed, 0 failed,
  2 ignored; test_state_gate.sh 90/90 hashes + 9/9 snapshots; test_fp_rules.sh
  PASS; render_gate.sh --strict ALL GREEN; test_turbo_rush_full.sh PASS 49
  FAIL 0 (smoke leg unchanged: runs=3 ticks=280 samples=17 checks=374
  mismatches=0 wallTimeMs=47424); test_browser_pages.sh PASS 182 FAIL 0
  SKIP 0, 16/16 sabotage legs landed+killed, 16/16 page legs per log.
- **Still not compared (plain)**: DOM-overlay pixel rows 5,6,14-16,24 and qGrid
  descendant text (same E4 reasons); touchstart/touchmove/mouse event names
  (original has no listeners); boostBtn pointer channel is wired but not used
  by a checked-in run; origin must be f32-exact (compiled cart reads initial
  performance.now via f32 builtin; runtime rejects other values loudly);
  Enter restart from OVER not reached; exact canvas pixel hash not gated.

## Slice E6 (2026-12-27) — why the differential fuzzer is slow, measured and fixed

- **Probe first (`--timing` flag in `scripts/turbo_diff_fuzz.mjs`, not a gate):**
  logs per run and per side `boot/navigation`, in-page compute inside evaluate,
  CDP round-trip wait, pixel snapshot evaluate, JS comparison and
  screenshot/JSON cost. Logs are in `build/turbo_diff_fuzz_timing/`
  (`probe.log` = before 9-run probe; `probe_sub2.log`/`probe_opt*.log` =
  micro probes). Machine: `nproc=4`; before probe loadavg started at
  `0.27 1.01 1.33` and ended at `5.31 3.56 2.30` (the two Chromium browsers
  themselves raise load).
- **What the before probe showed (223.093 s total, 9 runs, 2376 ticks, 70
  samples, 1540 checks, 0 mismatches):** cart in-page step compute was
  **156,024 ms (70% of total)** across all runs vs original in-page 3,201 ms.
  Micro timing on r1/r2 (load start 0.68-1.10) split cart `frameMs` into
  `nonGlMs` (wasm interpreter CPU) 72-74 ms/tick and GL bridge `glMs` only
  ~2-5 ms/tick; original page was ~0.5-1 ms/tick. Cart boot/navigation was
  **32,307 ms (14.5%)** (r1-r3 ~6.1 s each, later ~2 s); pixel snapshot
  evaluates 10,564 ms (4.7%, 70-350 ms per sample); CDP/step round-trip wait
  and per-tick evaluate overhead ~20 s (9%); JS-side canonical comparison
  14 ms total; screenshot/JSON 0 on passing runs. So headless SwiftShader
  drawing, `preserveDrawingBuffer`, the GL bridge and JS comparison were NOT
  the main hotspot; the cart's bytecode-interpreter frame CPU and per-run
  page boot were. r7/r8/r9 (112 ticks each) were not slower per tick than E4
  runs: in the before probe cart stepIn was 41-49 ms/tick for r7-r9 vs 65
  ms/tick on r4_quiz; earlier 75.688 s for 336 ticks was mostly boot + load
  noise, same order per tick as E4.
- **Fixes kept (each supported by the probe):**
  1. `scripts/build_web_js_wasm.sh`: `--glreal` builds `web/lila_domjs_glreal.wasm`
     with Zig `-O ReleaseFast` instead of `-O ReleaseSmall` (6,453,559 B vs
     1,090,805 B; generated gitignored artifact sha256 `04c52de1...`). Default
     `web/lila_domjs.wasm` and trace build stay `ReleaseSmall`; rebuilding the
     default to /tmp gave the same pinned sha256 `fc9fc5e7...`. ReleaseSafe
     was tested and rejected (cart boot hits a runtime `unreachable` trap).
     Controlled adjacent r2 pair: nonGl 5177.6 -> 4625.9 ms (-10.7%), wall
     7954 -> 7493 ms (-5.8%); old-tool-vs-new r2 under load 2.4-4.4:
     9054 -> 7382/7677 ms (-15/-18%).
  2. `scripts/turbo_diff_fuzz.mjs` PIX_SRC: removed the per-pixel helper that
     allocated a 3-element array per read (~1.5M arrays/snapshot); uses
     precomputed x/y pixel maps with the same floor/min mapping and scan order.
     Pixel evaluate r1 2446.6 -> 806.9 ms, r2 2866.4 -> 680.6 ms in full
     probes; sha256 of full pixel result objects on all 6 r1 samples is
     identical between old and new code (`PIXELS_IDENTICAL`).
  3. Cart page/context reuse per clock origin in `turbo_diff_fuzz.mjs`; each
     reused run still calls `reset()`, while a fresh page's boot already did
     `lila_init`, so the redundant second init is skipped. Cart boot sum
     32,307 -> 13,767 ms across the 9 runs (-57%) even under higher load.
  4. `web/js_cart.html` has optional `window.__JS_TIMING__` sub-phase counters
     used only by `--timing` (default off; behavior unchanged).
- **Tried and reverted because measurement said no:** batching ticks between
  samples (fewer evaluates) cut CDP wait but made cart `nonGlMs` and pixel
  snapshots much worse under SwiftShader/CPU contention (r2 wall 11.776 ->
  18.501 s, nonGl 6,930 -> 10,303 ms, pixelIn 375 -> 2,466 ms), so the
  per-tick single-step path is kept. `preserveDrawingBuffer` and two-browser
  layout were left unchanged (GL/readback were not the dominant cost; no
  pixel-change proof needed).
- **Before/after main 9-run wall:** before probe **223.093 s** (loadavg start
  `0.27 1.01 1.33`, end `5.31 3.56 2.30`); after full timing probe **236.570 s**
  (loadavg start `2.46 1.62 1.43`, end `7.77 4.58 2.66` — shared-VM load was
  ~9x higher at start, so this probe did not show a wall drop); final gate main
  run **102.887 s** (loadavg start `0.31 2.00 2.44`, end `0.40 2.29 2.61`,
  nproc=4) vs E5's 559.515 s loaded gate and 223.093 s low-load probe. Per-run
  gate walls: r1 3505, r2 6702, r3 6772, r4 36904, r5 7916, r6 27188, r7 4539,
  r8 4599, r9 4720 ms. Honest read: shared-VM load dominates absolute wall
  (the same code ranged 102.9-236.6 s as load changed); the fixes save about
  15-18% on a same-load r2 pair, plus measured 57% boot and ~70% pixel-phase
  reductions; the remaining dominant cost is still the cart wasm interpreter
  CPU (~30-80 ms/tick depending on load) which was not rewritten.
- **Gates for E6:** `scripts/test_turbo_diff_fuzz.sh` **PASS 9 FAIL 0** (main
  102.887 s, all 9 runs same 2376 ticks/70 samples/1540 checks/0 mismatches;
  all 9 sabotage legs landed+killed, pins unchanged); state gate 90/90 hashes +
  9/9 snapshots; `test_fp_rules.sh` PASS; `render_gate.sh --strict` ALL GREEN;
  `cargo test --release` 195 passed, 0 failed, 2 ignored; `test_turbo_rush_full.sh`
  PASS 49 FAIL 0 (loadavg start `0.31 2.18 2.57`, end `0.58 1.77 2.64`;
  smoke leg 3 runs / 280 ticks / 17 samples / 374 checks / 0 mismatches,
  12.286 s).

- **Slice E7 (2026-12-27) — native WebAssembly (AOT) cart execution in the fuzzer**:
  The compare-host glreal wasm now links the AOT-compiled Turbo Rush cart into
  the same module as the engine. `lilac aot turbo_rush/turbo_rush_html.lila`
  emits 251 Tier-0 functions / 342,985 lowered opcodes (the rest fall back to
  the same interpreter step); `runtime/src/wasm_domjs_aot.zig` imports
  `wasm_domjs.zig` and exports `lila_cart_aot_install/uninstall`;
  `runtime/src/lila_aot_wasm_entry.c` calls a native table entry and pops the
  frame once (or calls `lila_run_interpreted` for Tier-1/missing entries, which
  pops its own frame). `web/js_cart.html` installs the hook before `lila_init`
  when the export exists and reports `aot` in readState. The deterministic
  linear-arena state pointer, clock injection, pointer/touch/DOM-click hooks,
  table and host bridge are unchanged. Build: `scripts/build_web_js_wasm.sh
  --glreal` now calls `scripts/wasm_aot_build.py` (profile web_js+glreal,
  mem_mb=8 max_fns=512 max_instr=400000 max_pool=65535 domjs_glreal=1):
  patches the C runtime header to inline the hot leaf FP/convert helpers from
  `runtime/src/lila_aot_wasm_inline.h` (exact ffast/canonF32 semantics),
  splits giant straight-line C functions into <=2500-line chunk functions
  (wrapper keeps fallthrough with negative returns; cross-chunk goto becomes
  return-label routing), compiles with `zig cc -Os -fno-builtin` (freestanding
  `runtime/src/aot_wasm_shim/string.h`), and links with
  `zig build-exe src/wasm_domjs_aot.zig ... -O ReleaseFast`. Results cache by
  content hash in `build/wasm_aot_cache`. Default `web/lila_domjs.wasm`
  (`fc9fc5e7...`), trace build, original HTML (`b331a246...b396`) and cart
  (`0c6058ae...`) are unchanged; generated AOT glreal wasm is
  `3246282a...` (19,152,732 B). The build embeds the target cart's size and
  FNV-1a-64 identity; `js_cart.html` arms AOT only when the loaded `.libyte`
  matches it (committed cart: `aot:true`, state hash matches the interpreter;
  a freshly rebuilt gate cart: `aot:false`, uses the same module's interpreter
  fallback). This keeps the full-gate smoke leg that boots its own built cart
  correct without weakening AOT for the pinned differential cart.
  **Measurement (nproc=4; shared-VM load swings dominate wall time):**
  before (E6 baseline, `build/turbo_diff_fuzz_e7/before.log`, interpreter
  glreal `04c52de1...`, loadavg start `0.38 0.29 0.17`, end `6.07 2.54 1.02`):
  wall 130,171 ms; frame/nonGl sums 102,535.7 / 97,167.0 ms.
  after (all 9 runs, `build/turbo_diff_fuzz_e7/after.log`, AOT build
  `41714bfa...`, loadavg start `1.77 1.64 1.26`, end `8.81 5.40 2.85`):
  wall 212,248 ms; frame/nonGl sums 163,751.0 / 152,691.4 ms (raw 0.626x /
  0.636x; load was about 2x higher and rising, so this pair does not isolate
  the code change). Per-run frame ms/tick before -> after (nonGl in
  parentheses): r1 28.200 -> 70.780 (26.845 -> 64.290); r2 33.795 -> 97.443
  (32.276 -> 91.511); r3 33.520 -> 90.230 (31.939 -> 83.671); r4 48.179 ->
  75.880 (45.725 -> 70.923); r5 29.528 -> 67.488 (28.099 -> 62.830); r6
  43.046 -> 61.399 (40.743 -> 57.114); r7 42.999 -> 65.600 (40.504 ->
  60.668); r8 48.549 -> 39.696 (45.571 -> 37.316); r9 43.330 -> 39.214
  (40.824 -> 36.634). Frozen/stop-on-first checks unchanged: runs=9, ticks=2376,
  samples=70, checks=1540, mismatches=0.
  **Same-load pair** (old and AOT back to back, runs r1/r2/r5, 340 ticks):
  pair 1 old loadavg `4.91 4.80 2.74` -> `5.80 5.02 2.87`: wall 27.88 s,
  frame sum 19,189.6 ms, nonGl 18,043.0 ms; AOT loadavg `5.80 5.02 2.87` ->
  `6.75 5.29 3.02`: wall 23.78 s, frame 15,620.3 ms, nonGl 14,529.0 ms
  (frame 1.229x, nonGl 1.242x, wall 1.173x). Pair 2 old loadavg
  `6.75 5.29 3.02` -> `6.76 5.40 3.11`: wall 25.42 s, frame 17,280.3 ms,
  nonGl 16,294.2 ms; AOT loadavg `6.76 5.40 3.11` -> `7.27 5.61 3.24`: wall
  23.98 s, frame 15,000.1 ms, nonGl 13,919.7 ms (frame 1.152x, nonGl 1.171x,
  wall 1.060x). Honest read: under equal load the native AOT path cuts cart
  frame compute about 17-24% (wall 6-17%); the all-9 after slowdown is shared-VM
  load (loadavg 2-3x higher, +82 s wall), not the AOT code. Per-run after
  values from that loaded run are reported as measured, not adjusted.
  **Verification:** diff fuzz main runs=9 ticks=2376 samples=70 checks=1540
  mismatches=0 on the final AOT wasm (`scripts/test_turbo_diff_fuzz.sh` PASS 9
  FAIL 0, all 6 sabotage legs landed+killed, pins unchanged); pixel parity
  100.0000% at frames 0, 60, 150 (`transpiled_pixels_real`, 196,608/196,608
  pixels each, diff 0) and float budget <=8 ULP (measured max 1/2/8 ULP on
  frames 0/60/150); browser gate PASS 182 FAIL 0 SKIP 0 with 16/16 sabotage
  landed+killed; state gate 90/90 hashes + 9/9 snapshots; `test_fp_rules.sh`
  PASS; `render_gate.sh --strict` ALL GREEN; `cargo test --release` 195 passed,
  0 failed, 2 ignored (plus 459 passed in the other test binary);
  `test_turbo_rush_full.sh` PASS 49 FAIL 0 (smoke leg 3 runs / 280 ticks /
  17 samples / 374 checks / 0 mismatches on the gate-built cart, which uses
  the interpreter fallback; final diff gate on `3246282a...` PASS 9 FAIL 0).

- **Slice E8 (2026-12-27) — binary size recovery + custom-section stripping**:
  Measured the E7 AOT glreal wasm (`3246282a...`, 19,152,732 B) with a custom
  Python LEB128 section parser (`section id` + payload read; payload sum
  19,152,655 B + 77 B magic/headers) and `sha256sum`. Before -> after payload
  bytes: `code` 13,792,960 -> 13,792,960; `data` 398,626 -> 398,626; `export`
  10,070 -> 10,070; `function` 1,236 -> 1,236; `type` 851 -> 851; `element`
  406 -> 406; `table` 7 -> 7; `memory` 4 -> 4; `global` 9 -> 9; `import` 22 ->
  22; all 11 custom sections 4,948,464 -> 0 (`.debug_info` 1,718,642,
  `.debug_loc` 1,544,209, `.debug_line` 1,123,494, `.debug_ranges` 265,430,
  `.debug_str` 153,220, `.debug_pubnames` 88,536, `name` 31,184,
  `.debug_pubtypes` 20,587, `.debug_abbrev` 2,952, `target_features` 157,
  `producers` 53). Total file **19,152,732 -> 14,204,228 B** (-4,948,504 B,
  -25.8%); final sha `9a966dde...`. Where the bytes were: 4.95 MB of debug/name/
  producers/target_features metadata; **12,684,144 B of `lila_fn_*` AOT cart
  code** (318 functions; 251 table entries; 342,985 lowered ops) inside the
  13,792,960 B code section; 1,106,552 B engine/other code; 398,626 B data.
  Linker dead-function stripping found no dead table entries: all 251 AOT
  table entries are referenced by the dispatch table. A 200-tick profile
  (`build/e8/prof.wasm`, call counters in `lila_aot_call`) found 121 functions
  called = 9,989,568 B and 130 not called in that sample = 2,694,576 B; those
  130 stay live for other inputs and the pinned cart. `--gc-sections` was
  already the Zig default; an explicit `--gc-sections` rebuild is byte-identical.
  Tuning tried: `zig cc -Oz` is normalized to `-Os` by the Zig driver (verified
  `-###` passes `-Os` to cc1); giant generated C gave byte-identical object
  hashes at `-Os/-Oz/-O2/-O3`. `-g0 -fstrip` + engine `ReleaseSmall` gave
  13,777,948 B (code 13,377,137, data 387,746) but the same-page A/B tick test
  measured new/old frame time 1.0806x and 1.0418x (combined 1.062x slower, >5%
  on one round); rejected. `-g0 -fstrip` + `ReleaseFast` gave 14,205,279 B,
  changed 1,051 B of engine code, and measured 1.0340x/1.0257x slower; rejected.
  Final: keep E7 compile/link flags (`zig cc -Os -fno-builtin`; `zig build-exe
  ... --gc-sections -O ReleaseFast`) and strip all section id 0 post-link in
  `scripts/wasm_aot_build.py`; final code and data payloads are byte-identical
  to E7 (`code_equal True`, `data_equal True`), so the tick machine code is
  unchanged. Build cache key is new; default/trace wasm and cart untouched.
  **Timing (nproc=4; shared-VM load swings dominate wall time):** before E7
  `3246282a...` all 9 runs, `build/e8/before.log`: wall 167.449 s; loadavg
  start `0.04 0.85 2.53`, end `7.43 4.09 3.50`; frame/nonGl/gl sums
  128,914.9 / 120,372.9 / 8,542.0 ms; mean 54.26 / 50.66 ms/tick. After E8
  `9a966dde...` all 9 runs, `build/e8/after.log`: wall 95.605 s; loadavg start
  `1.49 2.76 3.42`, end `6.42 4.19 3.87`; sums 70,073.3 / 65,809.8 / 4,263.5
  ms; mean 29.49 / 27.70 ms/tick. Raw ratios 0.544x frame / 0.547x nonGl /
  0.571x wall (load-dominated; code bytes identical). Per-run frame/nonGl
  ms/tick before -> after: r1 59.48/55.05 -> 30.90/29.09; r2 56.54/52.19 ->
  25.79/23.99; r3 47.05/44.25 -> 26.04/24.41; r4 55.34/51.94 -> 29.66/27.95;
  r5 52.34/48.97 -> 26.64/25.05; r6 56.34/52.45 -> 30.12/28.27; r7 46.52/
  43.28 -> 33.53/31.15; r8 45.50/42.31 -> 31.81/29.87; r9 53.46/49.60 ->
  29.15/27.30. Frozen checks unchanged: runs=9, ticks=2376, samples=70,
  checks=1540, mismatches=0. **Same-load pair** (one browser, old E7 and new E8
  pages stepped alternately, 120 ticks each): round 1 old 3319.2 ms / new
  3100.5 ms (new/old time 0.9341x = 1.0705x faster), median tick 0.9849x;
  round 2 old 3486.6 / new 3399.6 (0.9750x = 1.0256x faster), median tick
  0.9365x. E8 is not slower than E7; no >5% speed drop.
  **Floor:** the 1.1-1.5 MB target cannot be met with the native AOT cart linked.
  Stripped engine-only glreal floor is ~1.5 MB (E6 stripped code 1,107,433 B +
  data ~397,618 B), leaving no budget for 12,684,144 B of AOT code. The honest
  all-AOT floor after removing custom sections is **14,204,228 B**. Dropping the
  130 functions not called in the 200-tick sample would save at most ~2.69 MB;
  keeping only the 29 per-frame-called functions (~4.33 MB) plus engine would be
  ~5.8 MB but moves cold/other-input code to the interpreter (slower boot, less
  native coverage), so it was not done. `ReleaseSmall` (13,777,948 B) fails the
  5% speed gate. No fake smaller size.
  **Gates on final `9a966dde...`:** `cargo test --release` 195 passed, 0 failed,
  2 ignored (+459 passed other binary); `test_state_gate.sh` 90/90 hashes +
  9/9 snapshots; `test_fp_rules.sh` PASS; `render_gate.sh --strict` ALL GREEN;
  `test_turbo_diff_fuzz.sh` **PASS 9 FAIL 0** (9 runs/2376 ticks/70 samples/
  1540 checks/0 mismatches, all 6 sabotage legs landed+killed, pins unchanged);
  `test_browser_pages.sh` **PASS 182 FAIL 0 SKIP 0**, 16/16 sabotage legs
  landed+killed, pixel parity **100.0000%** at frames 0/60/150 (196,608 px,
  diff 0), max float ULP **1/2/8** <=8, structural call diffs 0 (this rerun
  closes the E7 browser-gate open item); `test_turbo_rush_full.sh` **PASS 49
  FAIL 0** (smoke 3 runs/280 ticks/17 samples/374 checks/0 mismatches; browser
  oracle trajectory 2600/2600, 0 divergences; sabotage legs killed). Pins
  unchanged: source HTML `b331a246...b396`, default wasm `fc9fc5e7...`, cart
  `0c6058ae...`; no golden re-record; no gate assertions changed. Open: the
  1.1-1.5 MB target is not reachable with all AOT functions native; reported
  floor above.

## Slice E9 (2026-12-27) — frontend-agnostic VDG static translation validator (partial E9)

Added `compiler/src/opt/vdg.rs` with a canonical VDG interface, pluggable
`SourceLifter` frontends (`js_html5`, `lua54`, `csharp`, `clang`, `lila_dsl`),
three-tier comparison, JSON/text coverage reports with exact SSA node mappings,
and a `lilac vdg` CLI. Tier 1 uses EGGCORE e-classes + `equiv::judge_nodes` on
observable integer roots (store values, arr_store values, returns, branch
conditions) with conservative handling above 16 bits; Tier 2 compares structural
IEEE-754 f32/f64 and Q32.32 op trees (canon_f32 collapsed in the tree but counted
separately); Tier 3 compares ordered Store/RNG/UI-text effect tokens per
function.

Fixtures: real Star Catcher Lua 5.4 game + LILA partner (`tests/e9/`), Tier-1
u16 algebra pair, Lua UI-text pair, LILA RNG/store pair, and Lua 5.4 harness.
Built unmodified Lua 5.4.7 from lua.org source into `$HOME/.local/lua/lua`.
Built native LUA-on runner in `build/e9/runner_on` (untracked cache).

Observed: Star Catcher Lua/LILA pair 2 fns/20 blocks; Tier2 f32 **22/22
(100.00%)** isomorphic; Tier3 **22/22 (100.00%)** store order; **0 mismatches,
0 unproved**. Turbo Rush JS/HTML5: 251 fns, 8,394 blocks, 244,271 insts
(243,155 opt); module coverage Tier1 11,128 instruction roots / 707 observables
/ 13,633 unsupported fragments, Tier2 2,811 roots (f32 1,131, f64 1,680, q32 0)
/ 8,433 canon_f32, Tier3 20,299 stores / 0 detected RNG / 0 UI; source-vs-opt
pair Tier1 **707/707**, Tier2 **2,811/2,811**, Tier3 **20,299/20,299**, 0
mismatches, 0 unproved. Tier1 algebra pair 1/1 proved. LILA pipeline `.lua` vs
`.lila` 120-tick state hash both **0xD305F342AC63C873**; stock Lua 5.4 runs the
unmodified game; tick-30 rounded state matches, ticks 60/90/120 differ because
stock Lua numbers are f64 while the LILA Lua frontend lowers to f32 (boundary
crossing at `px > 88` shifts one tick).

Sabotage legs, each asserted landed before kill counts: (1) float reassociation
in `star_catcher.lila` caught Tier2 divergent=3 (f32=3), exit 3; (2) HUD text
sequence swap caught Tier3 ui_order_mismatch=1, exit 3; (3) RNG draw vs store
order swap caught Tier3 rng_order_mismatch=1, exit 3; plus deliberate Tier1
`(s+2)+3` -> `(s+2)-3` corruption REFUTED, exit 3. Gate
`scripts/test_vdg_gate.sh` **PASS=22 FAIL=0** (`build/e9/vdg_gate.log`).

Not built / not claimed: Universal GameHost `DifferentialHost`, deterministic
cross-host clock/RNG shim, auto-input coverage fuzzer, unified 4-channel
state/visual/UI/audio oracle, PCM audio comparison, automatic input
delta-minimizer, live-tick-to-VDG mapper. Direct AST/bytecode lifters are not
built (all lifters consume LILA-SSA); Q32.32 path has 0 fixture roots; Turbo
RNG tokens = 0. Details in `docs/E9_VDG.md`. No existing gate assertions, pins,
goldens, or Turbo Rush counts were changed. E9 commit: see git log.

## Slice E9b — runtime oracle (partial E9 runtime half)

Built `compiler/src/opt/diff_host.rs` with the `DifferentialHost` trait
(`reset(seed, clock)`, `step(input) -> Observed{state_hash, frame_rgb, ui_text,
pcm}`), two real drivers (`Lua54Host` stock Lua 5.4.7, `LilaRunnerHost` native
runner), unified per-channel oracle report, `lilac e9-oracle` CLI, and software
WAV comparison (bytes + max-abs/RMS). Added optional `--e9-oracle` report mode
to the existing `scripts/turbo_diff_fuzz.mjs` CDP host (default mode unchanged).

Observed clean runs:
- Star Catcher HUD stock Lua 5.4.7 vs LILA native runner, 30 ticks, seed 148,
  clock origin 12345 ms, dt 1000/60: `state` PASS 30/30, `ui_text` PASS 30/30,
  `visual`/`audio` unavailable (no framebuffer / no audio), exit 0.
- Turbo Rush original Chromium page vs LILA js_cart, runs
  r1_base40/r2_steer/r7_pointer/r8_touch/r9_click: 5 runs, 516 ticks, 37
  samples, 814 checks, 0 mismatches; `state` PASS 37 checks, `visual` PASS 296
  checks (predicates + bbox 2px + block mean maxDelta<=1.0), `ui_text` PASS
  444 checks, `audio` unavailable.
- `demo/audio_mixer.lila` 60 frames: interpreter and wasm WAV byte-identical
  sha256 `1989406712026fd48492fa855f19df647e0f13fe7c32709acc17aace08bea3d0`
  (176444 bytes, 88200 samples, diff_samples=0, max_abs=0).

Sabotage legs, landed then killed by the oracle (exit 3):
(a) float reassociation `px = (px+vx)*0.05` -> state FAIL tick 0 (ui_text also
FAIL); (b) HUD print line swap -> ui_text FAIL tick 0 while state PASS, failed
channels exactly `ui_text`; (c) frame-2/frame-12 audio burst voice swap in
`tests/e9/audio_swap.lila` -> audio FAIL with byte/sample differences.
Gate `scripts/test_e9_oracle.sh`: **PASS=19 FAIL=0**.

Not built / not claimed: auto-input discovery, coverage-guided fuzzer on
discovered channels, automatic delta-minimizer, diverging-tick-to-VDG-node
mapping. Rust trait drivers cover the Lua pair only; Turbo uses the existing
CDP host report mode. Neither game emits audio; visual/audio are unavailable on
Star Catcher, audio unavailable on Turbo. Details in `docs/E9_ORACLE.md`.

E9b gates re-run: `cargo test --release` 461/0 + 195/0/2 ignored;
`test_state_gate.sh` 90/90 + 9/9; `test_fp_rules.sh` PASS;
`render_gate.sh --strict` ALL GREEN; `test_turbo_diff_fuzz.sh` PASS 9 FAIL 0;
`test_vdg_gate.sh` PASS 22 FAIL 0; `test_e9_oracle.sh` PASS 19 FAIL 0.
Previously skipped gates: `test_turbo_rush_full.sh` PASS 49 FAIL 0;
`test_browser_pages.sh` checks PASS 182 FAIL 0 SKIP 0, sabotage 16/16
landed+killed, pixels 100.0000% at frames 0/60/150, call float budget max
ULP 8.000 at frame 150.


## Slice E9c (2026-12-28)

Built the three gaps E9b named, on top of E9b commit `591e267d`. Runtime
instrumentation in `runtime/src/dom_js.zig` + glreal-only exports in
`runtime/src/wasm_domjs.zig`; `web/js_cart.html` trace/cover wrappers;
`scripts/turbo_diff_fuzz.mjs` E9c modes; new gate
`scripts/test_e9_minimize.sh`.

- Auto-input discovery (`--e9-discover`): 34 real channels written to
  `build/e9c/gate_min/disc.json` — 10 keys (9 held, Enter edge; read via cart
  KEYD + READ key and confirmed by original page listener), 2 pointer channels
  (`pointer.canvas.steer`, `pointer.boost`), 1 touch channel (`touch.canvas`,
  PointerEvent pointerType=touch), 20 DOM clicks with live rects, restart key
  Enter (`state=OVER → PLAY`). No fixed mask superset; fuzzer reads JSON.
- Coverage fuzzer (`--e9-fuzz`): real `runtime/src/cover.zig` map slots read
  after each run. Seeds 11,22, 2 candidates/seed, 12 ticks: 6 runs, 72 ticks,
  24 samples, 660 checks, 0 mismatches, kept 5, dropped 1, 62 unique slots,
  max cover.filled 61, max cover.events 35291. Per seed: seed 11 (kept 2,
  dropped 1, filled 55/56/56, events 33600/34787/34799); seed 22 (kept 3,
  dropped 0, filled 55/60/61, events 34140/34554/35291). Same seed deterministic
  (run A/B identical selection/coverage; wall 22.110 s / 21.996 s).
- Minimizer (`--e9-minimize`) bounded 48 evals / 400 tick-steps: corruption
  `e9_key_mutate` landed (cart steering bits swapped at tick 8); shrunk seed 148
  from 24 ticks / 2 inputs to 9 ticks / 2 inputs (`enter` 0..1, `left` 8..9),
  evals 11, tickSteps 123, boundReached false. Diverging tick 8, channel
  visual, check `pixel.canvasBlocks` maxDelta 2.580. Reproducer command with
  `--e9-seed 148` reruns exit 3. VDG pair (clean vs steering→px 10.5→9.5
  corruption, JS/HTML5) mapped 4 tier-2 nodes: `jsf_184_q@b262.r4961`,
  `jsf_184_q@b265.r4976`, `jsf_184_q@b265.r4979`, `jsf_184_q@b265.r4980`;
  unproved nodes none. A keySteer-only pair yielded 0 mappings and is reported
  unproved honestly.
- New gate `scripts/test_e9_minimize.sh`: **PASS=10 FAIL=0**, including stub
  leg rejected by the same acceptance check and landed sabotage assertion
  before kill counts. Existing pins unchanged: HTML `b331a246…b396`, default
  wasm `fc9fc5e7…a1b3`, cart `0c6058ae…e5c1`.


## E9c gate sweep (run one gate at a time, logs in `build/e9c/sweep/`)

- `cargo test --release` (from `compiler/`): 461 passed / 0 failed (lib); 195 passed / 0 failed / 2 ignored (bin); `CARGO_RC=0`.
- `scripts/test_state_gate.sh`: 90 hashes match golden, 9/9 snapshots; PASS.
- `scripts/test_fp_rules.sh`: PASS (float rules IEEE default, FTZ/DAZ cleared, canonF32, fast math off).
- `scripts/render_gate.sh --strict`: OPT_RENDER GATE ALL GREEN (mosaic 26/26).
- `scripts/test_turbo_diff_fuzz.sh`: PASS 9 FAIL 0.
- `scripts/test_vdg_gate.sh`: PASS 22 FAIL 0.
- `scripts/test_e9_oracle.sh`: PASS 19 FAIL 0.
- `scripts/test_e9_minimize.sh` (new E9c gate): PASS 10 FAIL 0.
- `scripts/test_turbo_rush_full.sh`: PASS 49 FAIL 0 (browser oracle rows 24/24, trajectory 2600/2600 frames 0 divergences, sabotage kills, timing and memory).
- `scripts/test_browser_pages.sh`: checks PASS 182 FAIL 0 SKIP 0; sabotage 16/16 landed+killed; RESULT PASS; transpiled pixel identity 100.0000% at frames 0/60/150 (196608 px each, diff 0); call float budget max ULP 8.000 at frame 150 (frames 0/60: 1.000 / 2.000).

Pins unchanged: original HTML `b331a246c15f4bc316c4de04b0b63d3eb7fca8d5605aa6e6761b804be659b396`; default wasm `fc9fc5e735c10fbf0e5932b393c493ab66c70778d7957728241c13dfa203a1b3`; cart `0c6058ae56a9099ede7dc61f2b6dba80421d359ad0daeb3010223d6abbf9e5c1`. No gate assertions loosened, no golden re-recorded.

Heavy gate note: the first `test_turbo_rush_full.sh` run was interrupted by a Cloud runner restart at section 8a; its temporary `engine_config.zig` profile was restored from the gate's own backup and the gate was rerun from the start (logs: `rush_full_interrupted.log`, `rush_full.log`).

# F1 — native hardware floats, slice 1: 0xFE11 MATH_EXT + locked hardware f32/f64

- **Opcode space**: `spec/render_spec.toml` adds `MATH_EXT` at code `0xFE11`
  (form `["u8","none","none"]`, tier all; wire bytes are existing 0xFE escape
  prefix followed by sub-opcode 0x11 and a u8 `a`). Generated tables
  (`gen_opcodes.rs`, `gen_spec_registry.*`, `gen_spec_gates.rs`,
  `gen_gates.zig`, `gen_host_abi.zig`) were regenerated by `cargo build
  --release` only, never hand-edited; 0xFE00..0xFE10 and legacy 0x00..0xFD
  (e.g. OP_FMA_F32 0xE6) are untouched. Sub-ids in `a`: 0 F64_FMA, 1..7 F32
  MIN/MAX/ABS/FLOOR/CEIL/TRUNC/ROUND, 8..14 F64 MIN/MAX/ABS/FLOOR/CEIL/TRUNC/
  ROUND (`MATH_EXT_LAST=14`). Secondary switch on `a` added in `vm.zig`
  (`hMathExt`), `cbackend.rs` (vreg + memory-stack) and `llvm_backend.rs`;
  `loader.zig` decodes the u8 `a`. Source-level path: f64 `fma()` lowers to
  `OP_MATH_EXT` sub 0 (f32 fma keeps legacy OP_FMA_F32).
- **Hardware path**: `runtime/src/ffast.zig` executes the F1 f32/f64 ops on
  native CPU instructions under the FP lock; `FP_NATIVE` profile knob (default
  true, `engine_profiles.sh`/`engine_config.zig`) switches the same wrappers to
  the pure-integer oracle (Wasm on/off + before/after measurement). Added
  `softfloat.zig` oracle restored (not in git history) + `test_softfloat_ops.zig`
  oracle self-check. New bridge exports in `lila_aot_bridge.zig` (f32
  min/max/abs/floor/ceil/trunc/round; f64 fma/min/max/abs/floor/ceil/trunc/
  round) with canonical NaN; C prototypes added to `lila_aot_runtime.h`
  (missing prototype truncated f64 fma via implicit-int in C AOT — caught by
  the AOT fixture leg).
- **FP lock**: `fpenv.zig` saves/clears/restores x86-64 MXCSR (FTZ=0, DAZ=0,
  RC=RNE) and ARM64 FPCR (FZ=0, FZ16=0, RMode=RNE); RAII `fpenv.guard()` on
  `engine.frame()`, `lila_init()` (lila_c + wasm), `lila_call_fn()`. No x87,
  no fast-math, `@mulAdd` only in ffast fma leaf.
- **NaN canonicalization**: `canonF32` (0x7FC00000) and new `canonF64`
  (0x7FF8000000000000) at VM pushes, bridge exports and AOT leaves; `fabs32`
  now canonicalizes NaN payloads (test_ffast_ops expectation updated).
- **Differential proof** (`runtime/src/test_fp_native.zig`): locked hardware
  vs softfloat.zig over 100,000 patterns per op (corner lattice + subnormals +
  full bit patterns), 4,000,000 comparisons, 0 mismatches; VM MATH_EXT all 15
  sub-ops 30,000 checks, 0 mismatches; fpenv lock/restore test (inside
  0x1F80 vs host 0xFFC0, locked=1, host value restored). Oracle self-test:
  add32=201089 … unary64=1002343, mismatches=0. Anti-vacuous legs (all landed
  and failed the run, rc=1): FTZ left on -> 133,131 mismatches; NaN not
  canonicalized on f32 add -> 2,426; f32 sub run as add -> 60,125.
- **New slice gate** `scripts/test_fp_native.sh`: PASS (opcode/backends/lock/
  oracle/differential/3 sabotage legs/state gate/AOT fixture/Wasm sizes/ARM64
  cross-build). AOT fixture `demo/fp_native_probe.lila` emits `MATH_EXT 0,0,0`
  and is frame-for-frame C AOT == LLVM AOT == interpreter (`C:OK LLVM:OK`).
  `preflight_harness.sh` registers the two new suites under
  `test_fp_native.sh` (no gate assertion loosened).
- **Golden hashes**: `test_state_gate.sh` PASS 90/90 hashes, 9/9 snapshots.
- **Wasm size** (`wasm.zig`, ReleaseSmall, simd128): FP_NATIVE on 1,094,278 B
  sha256 `6a9be730…c99c6`; FP_NATIVE off (softfloat) 1,105,774 B sha256
  `425ccfcf…176a2`; on is 11,496 B smaller. Pinned `web/*.wasm` untouched.
- **Speed** (runner ReleaseSafe, `--frames 600`, 7 interleaved pairs, noisy
  VM): bench_f32 softfloat 1899 ms -> hardware 1428 ms (median pair-delta
  648 ms, 1.33x; an earlier 4-pair run read 1.52x); bench_f64 softfloat
  2235 ms -> hardware 1384 ms (median pair-delta 851 ms, 1.61x; earlier
  1.88x). Pre-slice HEAD runner medians: bench_f32 1473 ms vs 1428 ms
  (within noise), bench_f64 1228 ms vs 1384 ms (+12.7% observed; guard is
  two asm instructions per frame, rest is code-layout/VM noise).
- **Gates**: `cargo test --release` 461 passed / 0 failed (lib) + 195 passed /
  0 failed / 2 ignored (bin); `test_state_gate.sh` PASS; `test_fp_rules.sh`
  PASS; `render_gate.sh --strict` OPT_RENDER GATE ALL GREEN; `test_fp_native.sh`
  PASS.
- **NOT VERIFIED**: Wasm engine execution in node/browser (built + sized only)
  and ARM64 runtime execution of the FPCR lock (aarch64-linux cross-compile
  accepted). x86-64 is the executed proof; ARM64/Wasm parity rests on IEEE
  semantics, the shared softfloat oracle, and these compile/build legs.

## Run 2026-12-28 — F2: bit-exact transcendentals (f32 + f64)

- **Built**: `runtime/src/fmath64.zig` + `fmath64_trig.zig`,
  `fmath64_invtrig.zig`, `fmath64_explog.zig`, `fmath64_misc.zig` implement
  sin, cos, tan, asin, acos, atan2, exp, exp2, log, log2, pow, sinh, cosh,
  tanh, hypot, cbrt, fmod for f64 (f32 via exact RNE narrowing of the f64
  kernel). Kernels use only locked IEEE +,-,* , explicit `ffast.fmaRaw64`
  (the sole `@mulAdd`, in `ffast.zig`), comparisons and integer bit work;
  canonical NaN (`0x7FC00000` / `0x7FF8000000000000`), explicit edge handling,
  full-range huge-argument trig reduction. `fmath_fallback.zig` (std.math /
  @builtins) is selected by `F2_KERNELS=false` (default true) for size/speed
  baselines. Spec `[[math_ext]]` has 49 rows (F1 0..14 unchanged; F2 15..31
  f32, 32..48 f64); generated Rust/Zig files rebuilt by `cargo build
  --release`; F1 `MATH_EXT_LAST=14` pin retained and `MATH_EXT_LAST_F2=48`
  added. Arms in `vm.zig`, `opt/cbackend.rs`, `opt/llvm_backend.rs` (F2 ids
  via `f2_ids` aliases so the F1 gate's 15-name pin remains 15/15); bridge
  exports + C prototypes for all 34 leaves. Source builtins for all F2 ops
  in f32/f64 plus F1 basic `fabs,ffloor,fceil,ftrunc,fround,fmin,fmax,fma`
  (stack codegen + SSA module-builtin lowering). Legacy `lila_f64_sin/cos`
  and VM `OP_F64_SIN/COS` now route to the F2 kernels. Fixtures:
  `demo/fmathex_probe.lila` (20,000 inputs/op, all 49 MATH_EXT sub-ops,
  sum + last-result + NaN-payload globals, loop in `update()` so AOT runs
  it), `demo/fmathex_sabotage_probe.lila` (`fexp(0.503d)`), and
  `demo/bench_fmathex.lila`.
- **Accuracy** (mpmath 1.4.1, 20,000 inputs/op incl. edges, real numbers;
  `scripts/fmathex_ulp.py`): 30/34 op/width rows <= 0.5 ULP. All f32 rows
  <= 0.5 ULP (pow reported 0.500000 at 6 dp, over_0.5=0). f64 rows <= 0.5:
  sin 0.499990, cos 0.499966, tan 0.499967, exp 0.499979, exp2 0.499917,
  log 0.499987, log2 0.499995, pow 0.499990, sinh 0.499983, cosh 0.499993,
  tanh 0.499943, cbrt 0.499984, fmod 0.000000. **Target misses**: f64 asin
  0.776258 (over_0.5=526/20000), acos 1.152355 (4747), atan2 1.231905
  (3027), hypot 0.795648 (1091). Gate threshold 1.25 ULP, only these four
  allowed above 0.5, TARGET-NOTE lines printed; no kernel improvement in F2.
- **Bit identity**: `demo/fmathex_probe.lila` 1 frame, all 49 sub-ops x
  20,000 inputs: `fmathex_probe C:OK LLVM:OK`, `PASS 1 FAIL 0` (VM == C AOT
  == LLVM AOT; generated C AOT has 176 math leaf calls across lowered
  update/step functions). Wasm kernel build executed in node over the same
  inputs: 34 op/width x 20,000 = 680,000 calls,
  `wasm_mismatches=0`, `WASM_CHECK_OK`. Zig golden/canonical-NaN/edge suite
  `All 4 tests passed`. New gate `scripts/test_fmathex.sh` PASS; 4/4
  sabotage legs landed then rc=1: (a) PIO2.hi ...2D18 -> ...2D19 `MISMATCH`;
  (b) LN2_HI ...39ef -> ...39e0 f64 exp 14983.279517 / log 30.443246
  `ULP_FAIL`; (c) bridge `lila_f64_exp` -> std.math, cross-backend
  `C:FAIL`/`LLVM:FAIL` rc=1; (d) f64 atan2 NaN payload un-canonicalized
  `NaN check failed` rc=1.
- **Wasm size** (`wasm.zig` ReleaseSmall simd128): F2_KERNELS on 1,142,579 B,
  off (std.math fallback) 1,128,270 B, delta +14,309 B. `FP_NATIVE` on
  1,142,579 B vs off softfloat 1,155,574 B (delta 12,995 B).
- **Speed** (`demo/bench_fmathex.lila`: f64+f32 sin/cos/exp/log/pow loop;
  runner ReleaseSafe mem_mb=2 built from this tree; 200 frames; 7
  interleaved pairs, noisy VM): F2 on median 772.7 ms (681.9-1020.6), F2
  off/std.math median 77.1 ms (68.4-116.1), median pair-delta +697.4 ms,
  ratio 10.03x slower. Earlier 100-frame 5-pair run: 375 ms vs 58 ms (6.5x).
  Honest cost of exact software kernels vs host libm.
- **Gates**: `cargo test --release` 461 lib + 195 bin passed (2 ignored);
  `test_state_gate.sh` 90/90 hashes, 9/9 snapshots; `test_fp_rules.sh` PASS;
  `render_gate.sh --strict` ALL GREEN; `test_fp_native.sh` PASS (4,000,000
  comparisons 0 mismatches, 3/3 sabotage, AOT fixture C:OK LLVM:OK);
  `test_fmathex.sh` PASS; preflight goldens 124 files zero drift.
  `scripts/preflight_harness.sh` registers `test_fmathex` under
  `test_fmathex.sh`; no gate assertion loosened, no golden re-recorded.
- **NOT VERIFIED**: full engine Wasm execution of a `.libyte` cart in node
  (kernel Wasm surface executed and compared; engine built + sized); ARM64
  execution; four f64 kernels above the 0.5 ULP target (real values above).

## Run 2026-12-28 — F2a: fast bit-exact transcendentals + 0.5 ULP f64 inverse/hypot

- **Built**: kept the F2 IEEE-only kernel surface (no std.math/libm/@mulAdd outside
  `ffast.fmaRaw64`; no F3 double-double engine feature, no stack widening) and
  rewrote the hot paths for speed while keeping correctly rounded bits:
  - `fmath64_explog.zig`: 128-entry DD tables for `2^(j/128)` and `log(1+j/128)`;
    table reduction r = x - n*ln2/128 (DD) with degree-6 Estrin exp polynomial
    (1/n!, n=0..6) and degree-7 atanh log polynomial (4 terms, Estrin in f^2);
    `exp2`, `log2`, `pow`, and the hyperbolic normal path reuse the fast table
    exp; `scaleRound` normal path uses exponent-bit scaling. 64-entry table
    version was the first measured step, then 128-entry+Estrin.
  - `fmath64_trig.zig`: 23-term DD Taylor loops replaced by 9-coefficient
    Chebyshev minimax DD polynomials (sin error 8.1e-25, cos 1.5e-23) with
    Estrin even/odd evaluation; tan shares one sin/cos evaluation; ddDiv uses
    direct `/` + residuals instead of 6 Newton reciprocal steps; table-based
    reduction splits pi/2 into exact-product f64 chunks (`PIO2_SMALL`: 3×50-bit
    chunks for |x|<8, k<8; `PIO2_MED`: 5×33-bit chunks for |x|<2^20, k<2^20),
    successive DD subtraction; huge args keep the exact 2048-bit Payne-Hanek
    table.
  - `fmath64_invtrig.zig`: DD minimax paths: asin/acos use asin(x)=x+x^3*P(x^2)
    (N=18 Chebyshev, err 1.8e-23) and the sqrt((1-|x|)/2) identity for |x|>=0.5;
    atan2 uses DD ratio + atan(r) N=17 polynomial (err 4.9e-25) with pi/4
    reduction + exact quadrant/sign handling; tiny ratios use correctly rounded
    division. All F2 special-case branches/bits kept.
  - `fmath64_misc.zig`: hypot uses scaled squares DD, correctly rounded
    sqrtSmall plus DD residual correction, and a DD scale-round that handles
    normal/subnormal/overflow rounding correctly.
  - `fmath64.zig`: fixed ReleaseSafe f64 subnormal narrowing (`f64ToF32Bits`
    exp==0 used an invalid shift) -> signed zero; bit fixture confirmed 0
    changes after the fix.
- **Speed** (`scripts/test_fmathex_speed.sh` -> `fmathex_speed.py`, same
  `demo/bench_fmathex.lila`, runner ReleaseSafe mem_mb=2, 200 frames, 7
  interleaved pairs, F2_KERNELS on vs off/std.math): F2 on median 189.3 ms
  (176.5-224.2), off median 74.4 ms (66.6-84.2), median pair-delta +114.9 ms,
  **measured ratio 2.54x** (target <=3.0x, fail bar >4.0x) — down from F2 10.03x.
  Stage comparison in one interleaved 7-pair/100-frame run (noisy VM; medians,
  speedup vs F2 base): F2 base 893.4 ms (1.00x); + exp/log/pow table64 +
  f64ToF32 fix 482.6 ms (1.85x); + trig minimax/Horner + direct ddDiv 350.3 ms
  (2.55x); + exp/log table128+Estrin + trig Estrin 277.4 ms (3.22x);
  + trig table reduction + accuracy fixes (final) 265.2 ms (3.37x). Final
  per-op bench-input profile (ReleaseSafe native lib, best of 3, ns/op):
  f64 sin 63.9, cos 61.2, exp 62.7, log 61.2, pow 156.4; f32 sin 73.3,
  cos 70.7, exp 80.3, log 82.8, pow 178.3. f32 still shares f64 kernels with
  exact RNE narrowing (true f32 kernels not added; conversion overhead is
  ~10-20 ns/op and speed target already met).
- **Accuracy** (`scripts/fmathex_ulp.py`, mpmath 20,000 inputs/op, edges
  included): **34/34 rows <= 0.5 ULP**. Fixed f64 rows: asin 0.776258 ->
  0.499985, acos 1.152355 -> 0.499982, atan2 1.231905 -> 0.499849,
  hypot 0.795648 -> 0.499908. Unchanged rows keep F2 maxima (all <=0.5):
  f64 sin 0.499990 cos 0.499966 tan 0.499967 exp 0.499979 exp2 0.499917
  log 0.499987 log2 0.499995 pow 0.499990 sinh 0.499983 cosh 0.499993
  tanh 0.499943 cbrt 0.499984 fmod 0.000000; f32 max 0.500000 (pow displayed,
  over_0.5=0), all others <=0.499999. Gate assertion tightened to all 34 <=0.5
  (no allowed misses).
- **Bit identity** (`scripts/fmathex_bits.py`, fixture
  `runtime/test_data/f2_kernel_bits.bin` captured from F2 `fb9f18e`, 34 rows x
  20,000): 30/30 non-fixed rows changed 0 bits; only the four fixed f64 rows
  changed: asin 526/20000, acos 4747, atan2 3027, hypot 1091; every changed
  result moved by exactly 1.000 ULP vs exact (max_delta=mean_delta=1.000;
  changed-row new max 0.499952/0.499972/0.499703/0.499908). All f32 rows 0
  changes. `BITS_CHECK_OK`, `rows=34 total_changed=9391`.
- **Backend identity/Wasm**: VM == C AOT == LLVM AOT (`C:OK LLVM:OK`,
  `PASS 1 FAIL 0`); Wasm kernel in node 680,000 calls, `wasm_mismatches=0`,
  `WASM_CHECK_OK`; Zig golden/canonical-NaN/edge `All 4 tests passed`.
  `test_fmathex.sh` PASS with 5/5 sabotage legs landed+rc=1: (a) PIO2.hi 1-bit
  `MISMATCH`; (b) LN2_HI last-digit `ULP_FAIL` (f64 log 3932160.183840);
  (c) bridge exp -> std.math cross-backend FAIL; (d) atan2 NaN un-canonicalized
  `NaN check failed`; (e) NEW: disable small-band table reduction
  (`PIO2_SMALL` loop removed) -> `MISMATCH` rc=1. Gate now also checks the F2
  bit fixture (`BITS_CHECK_OK`) and tightened ULP.
- **Wasm size** (`wasm.zig` ReleaseSmall simd128): F2_KERNELS on 1,173,244 B,
  off/std.math 1,128,270 B, delta +44,974 B. FP_NATIVE on 1,173,244 B vs off
  softfloat 1,189,892 B, delta +16,648 B.
- **Gates**: `cargo test --release` 461 lib + 195 bin pass (2 ignored);
  `test_state_gate.sh` 90/90 hashes + 9/9 snapshots; `test_fp_rules.sh` PASS;
  `render_gate.sh --strict` ALL GREEN; `test_fp_native.sh` PASS (4,000,000
  comparisons 0 mismatches, 3/3 sabotage, AOT fixture C:OK LLVM:OK);
  `test_fmathex.sh` PASS; `test_fmathex_speed.sh` PASS (2.54x); preflight
  goldens 124 files zero drift. Golden hashes/snapshots unchanged; no gate text
  assertion loosened; no golden re-recorded.
- **NOT VERIFIED**: full engine Wasm execution of a `.libyte` cart in node
  (kernel Wasm surface executed and compared; engine built + sized); ARM64
  runtime execution; speed numbers are from a noisy shared VM (interleaved
  pairs, fail bar 4.0x); true f32 arithmetic kernels not added; no F3
  double-double feature and no stack widening (F4).

- **Slice F3 (2026-12-28) — double-double (dd), Step 3b**:
  core `runtime/src/ddmath.zig` (106-bit pair, full binary64 exponent range),
  15 `[[dd_math]]` sub-ops 49..63 on the existing `0xFE11 MATH_EXT` space,
  VM/C/LLVM/bridge wiring, source `dd` literals/ops/print, proof gate
  `scripts/test_ddmath.sh`, Wasm size, cost bench.
  - **Core**: locked binary64 + `ffast.fmaRaw64` only; TwoSum/quickTwoSum/
    TwoDiff/TwoProd + exact-negation forms; canonical `hi` rounded, `lo` exact
    remainder, `|lo| <= 0.5 ulp(hi)`; `canon` defines non-canonical inputs
    (NaN/inf/overlap); every NaN output is canonical quiet NaN
    `0x7FF8000000000000` with +0 companion. add/sub/mul/div/sqrt/neg/abs/cmp
    (ordering + signed-zero cases); no std.math/@mulAdd/128-bit integers.
    `fmaDD(a,b,c)` is defined as `add(mul(a,b),c)` (dd-rounded, not a
    single-rounded binary64 FMA oracle). Conversions: fromF64 exact, toF64
    nearest hi, fromI64 exact for all i64, toI64 trunc-toward-zero/NaN->0/
    saturate, fromF32 exact, toF32 RNE with lo tie-break; fromString/toString
    emit 31 significant digits honestly (chunked scaling keeps full exponent
    range; malformed -> NaN; -0 preserved; string->dd->string stable).
  - **Opcodes/backends**: `spec/render_spec.toml` gains 15 `[[dd_math]]` rows
    (DD_ADD=49 .. DD_PRINT=63); accepted 49 `[[math_ext]]` rows and
    `MATH_EXT_MAX_SUB=48` unchanged. Generated DD ids/`DD_MAX_SUB=63`. VM
    `hDD`/`popDD`/`pushDD`, C `math_ext_snip`, LLVM arms, bridge 15 `lila_dd_*`
    exports + C prototypes (`LilaDD { u64 hi, u64 lo }`). Slot order documented
    once in `vm.zig` (`hi.lo32, hi.hi32, lo.lo32, lo.hi32` = 4x32-bit cells)
    with comptime `@offsetOf` checks; slot handling centralized for F4; VM
    stack stays 32-bit cells.
  - **Source**: `dd` suffix literals -> `dd_lit`, dd locals (4 cells), `+ - *
    /`, `sqrt`, unary `-`, comparisons, mixed dd/f64/f32/i64/fixed promotion
    (dd wins; explicit `dd(x)` cast), `print(dd)` -> DD_PRINT. `demo/dd_probe.lila`
    exercises all (probe runs once in update so AOT arms execute too);
    `demo/dd_backend.lila` computes 20,000 inputs (100,000 dd lines) in update.
  - **Accuracy** (`scripts/dd_accuracy.py`, mpmath 110 digits, 20,000 inputs/op):
    **0 mismatches** for add/sub/mul/div/sqrt — every result equals the
    correctly rounded canonical dd pair. Worst relative error (dd ulps): add
    0.250000, sub 0.250000, mul 0.249964, div 0.249980, sqrt 0.249961.
    16 non-canonical input cases -> noncanonical outputs=0, nc_bad=0.
    `DD_ACCURACY_OK ops=5 inputs_per_op=20000 total_mismatches=0 noncanonical=0 nc_bad=0`.
  - **String/conversions** (`scripts/dd_string_check.py`):
    `string_cases=307 sig31_bad=0 roundtrip_bad=0 max_sig_digits=31 nan_canon=True scalar_conv_bad=0`,
    `DD_STRING_OK` (NaN/Inf/-Inf/-0 text checked).
  - **Cancellation** (`scripts/dd_cancellation.py`): x=1e16; dd_add(x,1) bits
    `(4341c37937e08000,3ff0000000000000)` = `1.000000000000000100000000000000e+16`;
    dd_sub(x+1,x) bits `(3ff0000000000000,0000000000000000)` = exactly 1.0
    (`hi=1.0, lo=0.0`, text `1.000000000000000000000000000000e+00`);
    f64 `(1e16+1)-1e16 = 0.0` fails expected 1.0. `DD_CANCELLATION_OK`.
  - **Backend identity**: VM 100,000 lines == C AOT 100,000 == LLVM AOT 100,000
    (`vm_mismatches=0 c_aot_mismatches=0 llvm_aot_mismatches=0`; C/LLVM logs
    200,000 lines each = interpreter + AOT passes); run_diff `C:OK LLVM:OK
    PASS 1 FAIL 0`; Wasm kernel surface 180,000 calls `wasm_mismatches=0`;
    `DD_BACKEND_IDENTITY_OK`.
  - **Sabotage** (`scripts/test_ddmath.sh`, each landed and failing rc=1):
    (a) drop TwoProd compensation -> accuracy `DD_ACCURACY_FAIL
    total_mismatches=3000`; (b) skip normalization final add -> canonical-form
    `DD_ACCURACY_FAIL total_mismatches=2000 noncanonical=1810`; (c) bridge
    `lila_dd_add` routed to plain f64 -> C/LLVM printed mismatches=2, backend
    identity failed. `PASS: ddmath gate`.
  - **Wasm size** (`wasm.zig` ReleaseSmall simd128): `DD_KERNELS` off (default,
    no dd linked for non-dd carts) **1,179,795 B**; on (dd-enabled)
    **1,190,496 B**; delta **+10,701 B**.
  - **Cost** (`scripts/dd_speed.py`, ReleaseSafe runner, 400,000 iters, 5
    interleaved dd/f64 pairs with alternating order, noisy shared VM):
    add dd 278.73 vs f64 123.61 ns/op (**2.25x**); mul 368.42 vs 126.28
    (**2.92x**); div 921.57 vs 163.36 (**5.64x**); sqrt 798.44 vs 108.39
    (**7.37x**). Across three gate runs ratios varied: add 2.25-2.41x, mul
    2.79-3.13x, div 5.64-7.32x, sqrt 6.05-8.27x. `DD_SPEED_OK`.
  - **Gates all green**: `test_ddmath.sh` PASS; `cargo test --release` 461 lib
    + 195 bin pass (2 ignored); `test_state_gate.sh` 90/90 + 9/9;
    `test_fp_rules.sh` PASS; `render_gate.sh --strict` OPT_RENDER GATE ALL
    GREEN (mosaic 26/26); `test_fp_native.sh` PASS; `test_fmathex.sh` PASS
    (5/5 sabotage, 34/34 <=0.5 ULP); `test_fmathex_speed.sh` PASS 2.36x;
    goldens 124 files zero drift. No gate text assertion changed, no golden or
    snapshot re-recorded.
  - **NOT VERIFIED**: ARM64 execution; full engine Wasm execution of a
    `.libyte` cart in node (shared Wasm dd kernel surface executed in node;
    engine built + sized); `fmaDD` is add(mul,c) rather than a single-rounded
    FMA oracle; fromString is dd-arithmetic-rounded (fixed-point round-trip
    stable) not proven correctly rounded vs mpmath for all arbitrary decimals;
    cost numbers are noisy shared-VM medians; no F4 64-bit cell stack widening.

## F4 64-bit cell stack widening (2026-12-28)

- **ABI v3**: VM stack cells, frame locals and `ret_val` are now `u64`
  (`Frame` 264 B: ret_pc 0, fn_idx 4, locals 8; `State` prefix offsets stack 0,
  sp 4096, frames 4104, fp 12552, pc 12556, ret_val 12560; `LilaState` size
  12568). `ret_hi` removed. Comptime size/offset asserts added in `vm.zig` and
  mirrored in `lila_aot_bridge.zig`; `lila_aot_runtime.h` declares uint64_t
  stack/locals/ret_val with the same offsets. Updated C + LLVM AOT emitters
  (single wide-cell f64/i64, dd two wide cells hi then lo, `SEL_W` width 1 for
  scalar wide / 4 for vec4fixed, memory images keep two 32-bit words) and the
  Wasm AOT path. New extended opcode `PUSH64` (0xFE12, `pool_u16`, reads two
  adjacent pool u32 words lo then hi) added through `spec/render_spec.toml`
  and `cargo build`-generated files; any extended opcode emits wire v20, so
  unit tests that pinned pre-v20 versions for wide carts now expect 20.
  `wire_min_ver` table unchanged (no bump row needed).
- **Deleted 32-bit split workarounds**: `__ret64` hidden array + `ret64` build
  report/forge channel, `#hi_<name>` locals, `hi_arena`/hidden tables
  hi arrays and `ret_arr`/`ret_slot`/`wide_baked` runtime-table fields,
  old `mk64`/two-cell push/pop splits in VM f64/i64/dd helpers, C/LLVM pair
  packing for wide stack values, and stale `ret64_slot` test context lines.
  Grep on compiler/src + runtime/src: `__ret64` 0 code refs (2 historical
  comments), `#hi_` 0, `hi_arena` 0. Memory/global/array/entity formats still
  pack f64/i64 as two 32-bit words (not a stack split) and `__ret128` stays
  only for 4-lane vec4fixed.
- **dd simplification**: dd slot order documented once in `vm.zig` (hi cell
  then lo cell on top; `DD{hi,lo}` size/offset asserts kept); `popDD/pushDD`
  now pop/push two wide cells directly, replacing four 32-bit cell pack/unpack
  (all 15 dd helpers one-line direct calls). `tables.zig` MINE trailer windows
  are 4 x u64 (32 B), TBL1 keys/values are u64 cells, runtime probe returns
  `u64` and hidden hi-arena allocation/sync code is gone. Core five files
  (`vm.zig`, `tables.zig`, `codegen.rs`, `cbackend.rs`, `llvm_backend.rs`)
  net -314 lines (700 insertions / 1,014 deletions).
- **New proof gate** `scripts/test_abi_v3.sh`: comptime size/offset asserts,
  old-workaround grep, `tests/abi_v3/probe.lila` passing i64/f64 through LILA
  fn params/returns and dd through C-AOT helper ABI, VM == C AOT == LLVM AOT
  identity and exact dd stdout (`dd 1.428571428571428571428571428571e-01`),
  plus 3 corruption legs (i64 high32 dropped, f64 bit32 flipped, dd low cell
  dropped), each asserted landed then failing run_diff rc=1. PASS 15 checks,
  3/3 legs landed+killed. `scripts/f4_speed.py` added for before/after pairs.
- **Speed before/after** (`scripts/f4_speed.py`, old F3 runner+compiler vs F4
  runner+compiler, same source per side, 300,000 iters, 5 interleaved pairs
  alternating order, noisy shared VM): i64 mix old 189.65 -> new 162.21 ns/op
  (new/old 0.855x, -14.5%; pair deltas -14.5,-15.2,-14.0,-14.0,+13.0% — one
  noisy pair); dd add 245.01 -> 224.44 (-8.4%; -8.7,-7.2,-12.2,-6.2,-8.8%);
  dd mul 318.08 -> 302.03 (-5.0%; -7.8,-12.0,+5.1,-9.5,+2.9%);
  dd div 748.52 -> 673.32 (-10.0%; -10.0,-12.7,-14.7,-1.9,-3.7%);
  dd sqrt 582.55 -> 564.43 (-3.1%; -4.9,-3.9,+3.3,-2.8,-2.2%).
- **Wasm size** (ReleaseSmall simd128): DD_KERNELS off/default **1,173,527 B**
  (sha256 d7cf1a8b0fa042baf8a42d405a48729a2c07a0c7a76d240c93beb18c99f9ae5e,
  same in web/ and runtime/), on **1,179,572 B** (+6,045 B; F3 was +10,701 B).
  vs F3 baseline off 1,179,795 B -> -6,268 B; dd-on 1,190,496 -> -10,924 B
  (former `__ret64`/`hi_arena` workaround paths deleted from source).
  FP_NATIVE on 1,173,527 B / off 1,190,259 B (+16,732 B); F2_KERNELS on
  1,173,527 / off 1,128,646 (+44,881 B). Fresh SIMD Wasm build matches tracked
  blobs byte-for-byte; `node scripts/wasm_abi_test.mjs`: 241 passed / 0 failed.
- **Gates green**: `cargo test --release` 461 lib + 195 bin pass (2 ignored);
  `test_state_gate.sh` 90/90 hashes + 9/9 snapshots; `test_fp_rules.sh` PASS;
  `render_gate.sh --strict` ALL GREEN (mosaic 26/26); `test_fp_native.sh`
  PASS 4,000,000 comparisons 0 mismatches, sabotage ftz 133131 / nan 2426 /
  swap 60125 mismatches; `test_fmathex.sh` PASS 34/34 <=0.5 ULP, 5/5 sabotage;
  `test_fmathex_speed.sh` PASS 1,173,527/1,128,646 map, interleaved median
  238.6 vs 79.7 ms = 3.00x, pair delta median +137.0 ms; `test_ddmath.sh`
  PASS accuracy 5x20,000 0 mismatch, string 307 cases, backend identity
  100,000 lines / 180,000 Wasm calls 0 mismatches, 3/3 sabotage; dd gate cost
  run add 201.46 vs 102.58 ns/op (1.96x), mul 269.73 vs 100.33 (2.69x), div
  640.28 vs 101.47 (6.31x), sqrt 542.52 vs 96.59 (5.62x); ABI v3 gate PASS.
  Goldens 124 files zero drift; no golden/snapshot re-recorded; no shell gate
  text assertion changed. Fixed one F4 C-AOT compile bug found by ddmath:
  `DD_FROM_F64`/`DD_FROM_I64` snippet local shadowed the `const int32_t a`
  opcode operand (renamed `av`); no golden moved.
- **NOT VERIFIED**: ARM64 execution (FPCR cross-build only in fp_native);
  full engine Wasm execution of a `.libyte` cart in node/browser (only shared
  Wasm kernel surfaces in node and `wasm_abi_test.mjs` 241/0 ran); dd returns
  and source-level dd params remain unsupported by the checker as before;
  speed is noisy x86_64 shared-VM medians with one adverse pair each.

---

## Appendix D — Dated run index from `STATE.md`
- Run 2026-12-28 — F2a: fast bit-exact transcendentals + 0.5 ULP f64 inverse/hypot
- Run 2026-12-28 — F2: bit-exact transcendentals (0xFE11 MATH_EXT ids 15..48 + f32/f64 kernels)
- Run 2026-12-28 — F1: native hardware floats (0xFE11 MATH_EXT + locked hardware f32/f64)
- Run 2026-12-25 (c) — Slice E3: equivalence oracle covers real integer code (range widths + SSA rewrite pairs)
- Run 2026-12-25 (b) — Slice E2: in-process integer equivalence oracle (`omniopt-vdp` + EGGCORE) in `lilac`
- Run 2026-12-25 (a) — Slice 23 (Part 2 Slice D): real WebGL context, canvas pixel parity, two-part call verdict
- Run 2026-12-24 (d) — Slice 22 (Part 2 Slice C): per-frame WebGL call-stream proof (CALLS-MATCH/DIFF)
- Run 2026-12-24 (c) — Slice 21 (Part 2 Slice B): transpiled cart on the compare page + measured parity
- Run 2026-12-24 (b) — Slice 20: real transpiled Turbo Rush cart + general browser-JS host
- Run 2026-12-24 — Slice 19: Turbo Rush compare page + measured parity
- Run 2026-12-23 (b) — Slice 18: true RGB gizmo axes via screen-space overlay
- Run 2026-12-23 — Slice 17: real-browser Playwright gate + page fixes
- Run 2026-12-20 (d) — OmniOpt v2.62.5: zero-malloc hot loops, interned ops
- Run 2026-12-20 (c) — OmniOpt v2.62.4: the insane memory/bandwidth pass
- Run 2026-12-20 (b) — OmniOpt v2.62.3: ggxSpec unlocked, poison parity, the memory pass
- Run 2026-12-20 — OmniOpt v2.62.2: perceptual lane, SIMD .ll frontend, engine-derived fixtures, --soul-opt
- Run 2026-12-20 — OmniOpt v2.62.1: the Σ-index family fires on renderTileVecCore
- Run 2026-12-22 — Slice 16: `lilac export` one-command bundles
- Run 2026-12-22 — Slice 15g: C# front end
- Run 2026-12-22 — Slice 15f: Lua coroutines
- Run 2026-12-22 — Slice 15e: Lua metatables, `__index` and `__newindex`
- Run 2026-12-22 — Slice 15d: LSP server and VS Code extension
- Run 2026-12-22 — Slice 15c: Lua errors and `pcall`
- Run 2026-12-22 — Slice 15b: Lua value model for `nil` and interned strings (+ LSP scope confirmed)
- Run 2026-12-20 — Godot-parity Slice 3c: editor shell as a LILA app
- Run 2026-12-20 — Godot-parity Slice 3b: oriented, non-uniform box
- Run 2026-12-20 — Godot-parity Slice 3a: web UI host input
- Run 2026-12-20 — Godot-parity Slice 2b: UI controls
- Run 2026-12-20 — Godot-parity Slice 2a: named input actions (`.lainput`)
- Run 2026-12-20 — Godot-parity Slice 1: `.lilascene` scene format
- Run 2026-12-20 — Slice 6: road-gate horizon occlusion, FMA cleanup, hygiene
- Run 2026-12-19 — OmniOpt v2.62 integration
- Run 2026-12-19 — Slice 5: clean liblila_hal + second transpiled game
- Run 2026-12-19 — Slice 4: real-world TS/JS transpiler coverage
- Run 2026-12-19 — Slice 3: united AST+LILA-SSA whole-program optimizer, Mosaic kernel specialization, TS/JS parity
- Run 2026-12-19 — Slice 2: epilogue `/255` fix, WebAudio shim PCM -> WAV, WASM `simd128`
- Run 2026-12-18 — Sanad part 3, slice 5 (liblila_dom: Canvas2D + WebAudio + Input shims)
- Run 2026-12-18 — Sanad part 3, slice 4 (liblila_dom: WebGL -> Mosaic shim + GLSL subset)
- Run 2026-12-18 — Sanad part 3, slice 1 (LILA-SSA + verifier + SimArena handles)
- Run 2026-12-17 — Sanad part 2, wrap-up (final report)
- Run 2026-12-17 — Sanad part 2, slice 31 (box top-side fast trace)
- Run 2026-12-17 — Sanad part 2, slice 30 (box top-face fast trace)
- Run 2026-12-17 — Sanad part 2, slice 29 (projected box hull in row buckets)
- Run 2026-12-17 — Sanad part 2, slice 28 (soft-shadow early-out, group counters, blob node advance)
- Run 2026-12-17 — Sanad part 2, slice 27 (mip-7 texture, blob fast path, shading flags)
- Run 2026-12-17 — Sanad part 2, slice 26 (shadow row cache, near rows, setup cuts)
- Run 2026-12-17 — Sanad part 2, slice 25 (box slab and wasm min/max cuts)
- Run 2026-12-17 — Sanad part 2, slice 24 (interval tone cache, shadow/setup cleanup, box lane update)
- Run 2026-12-17 — Sanad part 2, slice 23 (tone cache, dead-row check, box-fast flag)
- Run 2026-12-17 — Sanad part 2, slice 22 (sky tone cache, fused tone byte, box tail)
- Run 2026-12-17 — Sanad part 2, slice 21 (lane shading and soft shadow cuts)
- Run 2026-12-17 — Sanad part 2, slice 20 (signed slab branch in wasm box trace)
- Run 2026-12-17 — Sanad part 2, slice 19 (drop bid array, skip row cull test)
- Run 2026-12-17 — Sanad part 2, slice 18 (box trace early exit and axis order)
- Run 2026-12-17 — Sanad part 2, slice 17 (remove box cone test on wasm)
- Run 2026-12-17 — Sanad part 2, slice 16 (near fog bypass)
- Run 2026-12-17 — Sanad part 2, slice 15 (blob shadow union box skip)
- Run 2026-12-17 — Sanad part 2, slice 14 (blob entry layout + packed links)
- Run 2026-12-17 — Sanad part 2, slice 13 (scalar shadow slow loop + box shadow scan)
- Run 2026-12-17 — Sanad part 2, slice 12 (box winner rows + shadow offsets + sun cache)
- Run 2026-12-17 — Sanad part 2, slice 11 (glyph bucketing + scalar shadow/tone)
- Run 2026-12-17 — Sanad part 2, slice 10 (wasm scalar shade + fused tone)
- Run 2026-12-17 — Sanad part 2, slice 9 (wasm scalar box fast path + hot inline)
- Run 2026-12-17 — Sanad part 2, slice 8 (wasm scalar tone on non-SIMD)
- Run 2026-12-17 — Sanad part 2, slice 7 (wasm atlas fast path)
- Run 2026-12-17 — Sanad part 2, slice 6 (empty-group fast path) + slice 5 cleanup
- Run 2026-12-17 — Sanad part 2, slice 4 (shade vectors, pool, single-thread) + slice 5
- Run 2026-12-17 — Sanad part 2, slice 3 (kernel + shade + fixed setup)
- Run 2026-12-17 — Sanad part 2, slice 2 (box near-plane cull)
- Run 2026-12-17 — Sanad part 2, slice 1 (scanline-parallel turbo_rush render)
- Run 2026-12-17 — Sanad part 1 slice C (test & asset harness)
- Run 2026-12-17 — Sanad part 1 slice B (0xFE two-byte opcode escape)
- Run 2026-12-17 — Sanad part 1 slice A (SimArena/OutArena carve complete)
- Run 2026-12-15 — what exists now (v1.0.0, after S3 `b7cb038`)
- Where the engine is now
- Phases done (oldest first)
- Exact test counts
- Bugs found and fixed
- Deferred / still broken (plain words)
- Pictures to look at
- Where the tree stands
- Toolchain
- Phase 1 status
- Exact gate numbers (latest)
- Next
- v93 slice 1 (2026-12-13)
- v93 slice 2 (2026-12-13) — STOPPED, no code change
- v93 slice 2a/2b/2c (2026-12-13)
- v93 slice 3 (2026-12-13)
- v93 slice 4 (2026-12-13)
- v93 slice 5 (2026-12-13)
- v93 slice 6 (2026-12-13)
- v93 slice 7 (2026-12-13)
- v93 slice 8 (2026-12-13)
- v93 slice 9 — benchmark ledger (2026-12-13)
- Cage run final
- The Mosaic run, CLOSED — ledger for slices 1..6
- The Mosaic MODERNIZATION run — SLICE 1 (2026-12-14)
- The Mosaic MODERNIZATION run — SLICE 2 (2026-12-14)
- The Mosaic MODERNIZATION run — SLICE 3a (2026-12-14)
- SLICE 3b (2026-12-14) — real shading, still through the modern plane
- SLICE 3c-1 (2026-12-14) — the road check is six pixels, and they are grey
- SLICE 3c-2 (2026-12-14) — the three opened frames, and the preview
- AOT SLICE (2026-12-14) — `aot_all.zig` runs, and the whole corpus is bit-identical
- MESH-TRIANGLE SLICE (2026-12-14) — the `mesh` arm draws triangles, not the bound
- INCLUDE IN `debug-json` (2026-12-14) — tool bug, fixed
- SILENCE IN `wavfit` (2026-12-14) — tool bug, fixed
- SLICE (2026-12-14) — the spawn handle free (the "DROP after spawn" wall)
- SLICE (2026-12-14) — the flood demo reaches the drawq stage and draws
- SLICE (2026-12-14) — Q5: HUD text in the modern plane
- SLICE (2026-12-14) — Q7: the demo carries its buffer, and the buffer is
- read beside the `.gltf`
- SLICE (2026-12-14) — Q8: the flat solids list says its cap out loud
- SLICE (2026-12-14) — Q8b: the tracked `runtime/runner` matches its code
- SLICE (2026-12-14) — Q8c: a spawn after a long loop, and the value stack's law
- SLICE (2026-12-14) — Q8d: the tracked wasm twins, and the parked DROP's price
- SLICE (2026-12-14) — Q9: one area per cart was a latent limit
- SLICE (2026-12-14) — Q10: fuzz the TypeScript front end
- SLICE (2026-12-14) — Q11: opt::render's cost, and the cache that was rejected
- R1 — the render bench, and the row cull (2026-12-14)
- R2 — the lane loop's invariants (2026-12-14)
- R3 — the box width (2026-12-15) — DELIBERATE PIXEL CHANGE
- R6 — the quadric audit (2026-12-15)
- R4 — the per-group row buckets (2026-12-15)
- R5 — the identity-rotor fast path and the shade stage (2026-12-15)
- R7 — the ground blob's grid, and the shade remainder measured (2026-12-15)
- R8 — the exact box screen box (2026-12-15)
- R9 — the rest of the frame, measured (2026-12-15)
- R10 — the last slice: stable-form probe + RENDER_PERF.md (2026-12-15)
- A1 — 3D collision world (2026-12-15)
- A2 — cart opcodes for the 3D collision world (2026-12-15)
- A3 — dynamic bodies (2026-12-15)
- A4a — manifolds, rotation and sequential impulse solver (2026-12-15)
- A4b — full capsule–capsule manifold and capsule demos (2026-12-15)
- A5 — driveable car in a box world (2026-12-15)
- B1 — textured 3D meshes (2026-12-15)
- B2 — perspective-correct textured meshes + bilinear + mips (2026-12-15)
- B3 — mip profiling, mode 3, textured scene (2026-12-15)
- C1 — runtime string buffer / dynamic labels (2026-12-15)
- C2 — full ASCII font, kerning, label scale, screen-space labels (2026-12-15)
- E1 — opt-in PCSS soft shadows (2026-12-15)
- E2 — every caster casts (2026-12-15)
- C3 — live HUD on the moving 3D car scene (2026-12-15)
- D1 — deterministic integer audio mixer (2026-12-15)
- D2 — spatial audio and live playback (2026-12-15)
- F1 — exact PCSS cost cut (2026-12-15)
- Slice 2 — liblila_sim deterministic simulation, physics & math bridge (2026-12-18)
- Slice 3 — general TS/JS lowering to verified LILA-SSA (2026-12-18)
- Slice 6 — general browser-JS front end and DOM/WebGL runtime (2026-12-19)
- Slice 1 — full Turbo Rush end-to-end hardening (2026-12-19)
- Slice 14c-2 — integer Vorbis PCM decode (native-only)
- Slice 14c-3 — Ogg playback through the mixer ABI + output sink
- Slice 14d-1 — Ogg Opus container and header parse only
- Slice 14d-2b — CELT decode to PCM (fixed-point)
- Slice 14d-2c — Opus mixer playback, WAV pins, timings, Wasm size (Slice 14 end)
- Slice 15a — Lua 5.4 subset front end, core
- E9c gate sweep (run one gate at a time, logs in `build/e9c/sweep/`)
- F3 double-double (2026-12-28)
- F4 64-bit cells / ABI v3 (2026-12-28)

---

## Appendix E — Commit list on `main`
```text
94d5c2d 2026-12-29 Reconcile F5a Job 2: revert native f32 DF kernels, record negative result
aee3bcd 2026-12-29 F5a: native f32 DF kernels for all 17 transcendentals; f32 rows 0 bit changes
ecde168 2026-12-29 F4: widen VM stack cells to u64 (ABI v3), delete 32-bit split workarounds
7717449 2026-12-28 F3: double-double core, dd opcodes/backends, source surface and proof gate
513583e 2026-12-28 F2a: faster bit-exact kernels, f64 asin/acos/atan2/hypot <=0.5 ULP, speed gate
fb9f18e 2026-12-28 F2: add bit-exact f32/f64 transcendentals via 0xFE11 MATH_EXT
2c33814 2026-12-28 F1: add 0xFE11 MATH_EXT and locked hardware f32/f64
88a987d 2026-12-28 E9c: auto-input discovery, coverage-guided fuzzer, delta-minimizer + VDG mapping
591e267 2026-12-28 Slice E9b: DifferentialHost runtime oracle, 3 sabotage legs, audio WAV oracle
992727a 2026-12-27 Slice E9: add frontend-agnostic VDG static translation validator
7a597fa 2026-12-27 Slice E8: strip custom/debug sections from the AOT glreal wasm
ef8c93c 2026-12-27 Slice E7: execute the transpiled cart as linked native AOT WebAssembly
ddc3691 2026-12-27 Slice E6: measure and cut differential fuzzer wall time without weakening checks
70bc80c 2026-12-27 Slice E5: add clock control and pointer/touch/DOM-click channels to the differential fuzzer
bf94a92 2026-12-27 Slice E4: deterministic differential fuzzer proving original Turbo Rush and cart parity across varied inputs
fc54a93 2026-12-26 Slice E3: prove integer equivalence pairs with range widths and SSA rewrite records
a0f1944 2026-12-25 Slice E2: wire in-process integer equivalence oracle (omniopt-vdp + EGGCORE) into lilac
fa4f859 2026-12-25 E1: match original Turbo Rush trajectory with f64 cart and browser-oracle pins
605656c 2026-12-25 Slice D: real WebGL mode for the transpiled cart and a failing call verdict
20b56e3 2026-12-25 Slice 22 (Part 2 Slice C): per-frame WebGL call-stream trace + compare-gate leg
ca014e5 2026-12-24 Slice 21: transpiled cart on compare page + shared input/seed map + measured parity
```
