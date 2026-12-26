# LILA engine map

The top-level map of the engine in this tree. Use it to find where a part
lives and how the parts call each other. Every path, function name, line
number and command below was read from the code and run at least once
(the commands are in §11; what does not work is in §14).

Where to look next:

- One entry per file: [REFERENCES.md](REFERENCES.md).
- Gameplay directives (`spawn` keys) in detail: [ENGINE_NOTES.md](ENGINE_NOTES.md).
  That file is not repeated here.
- Language reference: [LANGUAGE.md](LANGUAGE.md). Wire spec: [SPEC.md](SPEC.md).
- Render performance run (turbo_rush Mosaic, R1–R10): [RENDER_PERF.md](RENDER_PERF.md).
- Feature run 2026-12-15 report: [RUN_2026-12-15.md](RUN_2026-12-15.md).
- New feature area docs: [PHYSICS.md](PHYSICS.md), [TEXTURES.md](TEXTURES.md),
  [TEXT.md](TEXT.md), [AUDIO.md](AUDIO.md), [LIGHTING.md](LIGHTING.md).
- Scene format (`.lilascene`, versioned TOML tree compiled by `lilac`):
  [SCENE_FORMAT.md](SCENE_FORMAT.md).
- Named input actions (`.lainput`, compile-time baked map, shims, replay):
  [INPUT_ACTIONS.md](INPUT_ACTIONS.md).
- Editor UI controls (scroll, text, rich label, select, slider, tabs, focus
  ring; OutArena `.ui`, dom_2d/dom_webgl): [UI_CONTROLS.md](UI_CONTROLS.md).
- Web UI host input (DOM pointer/wheel/key/touch/resize -> Wasm `lila_ui_*`
  and Slice 2a actions, static preview page): [WEB_UI_HOST.md](WEB_UI_HOST.md).
  The physics and texture detail also lives in [PHYS3D.md](PHYS3D.md) and
  [TEXTURE.md](TEXTURE.md).

Paths are relative to the repository root, `lila_engine/`.

---

## 1. Folder layout

| Folder | What it holds |
|---|---|
| `compiler/` | The Rust compiler `lilac`. Lexer, parser, checker, optimizer, codegen, `.libyte` writer, host frontends (TypeScript / C#), FORGE asset pipeline, AOT backends, the CLI. Vendored crates are in `compiler/vendor/`. |
| `runtime/` | The Zig engine. `runtime/src/` holds the VM, the memory map, the cart loader, the renderers, audio and the host ABIs. `runtime/runner` is the native host binary (tracked in git). |
| `spec/` | `render_spec.toml`, the feature manifest. The single source for opcode numbers and forms, render prims, limits and host ABI pins. |
| `scripts/` | Build scripts, the gate scripts, probes and fixtures. |
| `demo/` | Sample carts (`.lila`), host-language examples in `demo/front/`, FORGE fixtures in `demo/forge_*`. |
| `docs/` | Language, spec, render and notes documents, plus this map and the references. |
| `web/` | Browser editor (`editor.html`), `index.html`, the engine wasm `lila.wasm`, the compiler wasm `lilac.wasm`. Real-browser gate: `scripts/test_browser_pages.sh` + `scripts/browser_pages.mjs`, documented in `docs/BROWSER_GATE.md` (Playwright Chromium; covers `web/`, the exported web bundle, `demo/turbo_rush/turbo_rush_source.html` and `turbo_rush/lila_demo.html`). |
| `hosting/` | The C header `include/lila.h`, a C host example, Unity and Unreal bridges, lockstep netcode reference. |
| `build/` | Output of the render gate: `build/render_gate/<variant>/generated_renderer.zig`, `.wgsl`, `render_manifest.json`, plus a cache. |
| `turbo_rush/` | A TypeScript sample game and its transpiler bundle. Not part of the engine build. |

Top-level files: `README.md` (long change log), `CHANGES.md`, `STATE.md`,
`WORKLOG.md`, `ZIP_CONTENTS.md`.

Sizes, for scale: `compiler/src` ~75k lines of Rust, `runtime/src` ~57k
lines of Zig.

---

## 2. From a source file to a compiled cart

Two doors, one pipeline.

```
game.lila ----------> lexer -> parser -> synthesis -> checker -> opt -> codegen -> huffman -> .libyte
game.ts / game.cs --> front/*.rs  -> the SAME pipeline from the parser down
```

The shared entry point is `compiler/src/lib.rs:452` `compile_source`. It
takes an `include::Source` (root text, included files, line map) and returns
the cart bytes plus a `BuildReport`.

### The LILA door

| # | Stage | File | Entry |
|---|---|---|---|
| 1 | Tokens | `compiler/src/lexer.rs` | `Lexer::new` `:49`, `tokenize` `:101` |
| 2 | Includes | `compiler/src/include.rs` | `load` `:152` (comment- and string-aware, cycle checked) |
| 3 | Syntax | `compiler/src/parser.rs` | `parse_program` `:198`; bodies in `parse_stmt_inner` `:2588` |
| 4 | Every parse error | `compiler/src/lib.rs` | `drain_parse_errors` `:321` |
| 5 | Namespaces and visibility | `compiler/src/scope.rs` | `expand` `:697` |
| 6 | Prefabs, particles, mixins, structs | `compiler/src/synth.rs` | `expand` `:36` |
| 7 | `state` coroutines | `compiler/src/states.rs` | `expand` `:33` |
| 8 | `every`, `collide`, `body`, `level` | `compiler/src/gameplay.rs` | `expand` `:39` |
| 9 | WAV fitting for `sfx ... from:` | `compiler/src/opt/audio.rs` | `parse_wav` `:87`, `fit` `:263` |
| 10 | Auto render block | `compiler/src/checker/mod.rs` | `announce_auto_render` `:568` |
| 11 | Types, bounds, budgets, layout | `compiler/src/checker/mod.rs` | `check` `:713` |
| 12 | Optimizer | `compiler/src/lib.rs` | `run_opt_passes` `:366` |
| 13 | Bytecode | `compiler/src/codegen.rs` | `gen` `:138` |
| 14 | Cartridge writer | `compiler/src/libyte.rs` | `emit` `:300`, wire version `emitted_version` `:78` |
| 15 | Build report | `compiler/src/lib.rs` | `print_build_report` `:640` |

The order in the table is the order in `compile_source`
(`compiler/src/lib.rs:452`..`:530`). Slice E2 adds an in-process equivalence
check (`opt/equiv.rs`): original vs optimised SSA lowering, integer-only
`omniopt-vdp` + EGGCORE rewrite side, verdicts and auto-repair lines in
`BuildReport`. Slice E3 moves the check after `run_opt_passes` so
`WidthInfo::from_ctx` can use `opt/ranges.rs` narrowed widths, records integer
const/phi/branch rewrites in `opt/ssa_ctx.rs`, and adds integer expression-pair
extraction in `opt/equiv_e3.rs` (`fsm`/`physics`/`soa` are AST/Ctx passes and
outside the SSA pair scope). Documented in `docs/OMNIOPT.md`.

Two points are worth knowing:

- Stages 5 through 8 are *sugar*. They rewrite the AST before the checker.
  After stage 8, nothing downstream knows a prefab, a coroutine or a
  `collide` block ever existed.
- Stage 12 runs only after the checker produced a `Ctx`. The optimizer is a
  speed change only; it does not change the frames a game computes
  (`README.md` makes the same claim, and `scripts/test_state_gate.sh` checks
  it for the three golden carts).

### The host-language door (TypeScript, C#)

| Step | File | Entry |
|---|---|---|
| Front door | `compiler/src/front/mod.rs` | `load_source` `:79` |
| Text in, IR out | `compiler/src/front/mod.rs` | `compile_host_text` `:58`, `compile_host_file` `:65` |
| Host tokens | `compiler/src/front/host_lex.rs` | host tokenizer |
| Host AST to IR | `compiler/src/front/host_parse.rs` | `parse_host` `:465` |
| The four mapping laws | `compiler/src/front/laws.rs` | `apply` `:22` |
| Name mangling | `compiler/src/front/mangle.rs` | `assign` `:25` |
| IR to LILA source | `compiler/src/front/lower.rs` | `to_source` `:28`, `parse_lowered` `:43` |
| IR to readable LILA | `compiler/src/front/emit_lila.rs` | `emit` `:19` |
| `Math.*` mapping | `compiler/src/front/math_map.rs` | mapping table |

The four laws (`compiler/src/front/laws.rs:1`) are: state (no reference
types), numbers (no silent narrowing of fixed-point into an integer),
collections (no heap shapes), systems (no state writes inside `Draw*`
functions). The first and third fire at parse time. `laws::apply` adds the
whole-program checks and then runs the mangle pass.

A lowered host program re-enters the same pipeline at the parser, so the
checker, optimizer and codegen are shared. `HostLang::from_path` accepts
`.ts` and `.cs` (`compiler/src/front/mod.rs:67`, test at `:98`).

There are 9 TypeScript examples in `demo/front/`. All 9 build
(`scripts/test_front_ts.sh`: "all 9 TypeScript examples build").

### Statements

`ast::Stmt` is the statement set (`compiler/src/ast.rs:509`). Each variant is
checked in `compiler/src/checker/stmt.rs` and emitted in
`compiler/src/codegen.rs`.

| Group | Variants |
|---|---|
| Bindings | `Let`, `Assign` |
| Control | `If`, `While`, `For` (entity loop), `ForNum` (counting loop), `Break`, `Continue`, `Switch` |
| Entities | `Spawn`, `Kill`, `CallTable`, `CallStmt`, `Return` |
| Audio | `Sfx`, `Music`, `StopMusic`, `MusicVol` |
| Screen | `Shake`, `Camera`, `Goto`, `Save` |
| Draw | `Draw`, `DrawText`, `DrawNum`, `Draw3d`, `Draw3DI`, `Draw3DIT`, `DrawQ` |
| 3D math | `Cam3`, `QuatAA`, `QMul`, `M4QT`, `M4Mul`, `SkinV`, `M4Look` |
| Loops over data | `ForMask`, `SpatScan`, `SpatScanMerged`, `FsmStep` |

`spawn` init lists are parsed at `compiler/src/parser.rs:2713`. Three source
keys expand into two cells each at parse time:
`size` -> `size_w`+`size_h` (`:2722`), `area` -> `area_w`+`area_h`
(`:2727`), `ray` -> `ray0`..`ray4` (`:2732`).

### The opcode table and where it is generated from

The opcode table is generated. The source of truth is
`spec/render_spec.toml`, one `[[opcode]]` block per opcode with `name`,
`code`, `form`, `tier` and optional flags.

The generator is `compiler/build.rs`, a Cargo build script. It reads the
spec and writes six tracked files (see the header of `compiler/build.rs:1`;
rule R1 is "generated files land at tracked source paths"):

- `compiler/src/gen_opcodes.rs` — 252 `OP_*` constants, `sig()` `:296`,
  `opname()` `:532`.
- `compiler/src/gen_spec_registry.rs` — render prim kinds, wire bytes,
  solver routing, limits.
- `compiler/src/gen_spec_gates.rs` — Rust differential gates.
- `runtime/src/gen_spec_registry.zig` — Zig registry with cross-pins.
- `runtime/src/gen_gates.zig` — Zig gate harness.
- `runtime/src/gen_host_abi.zig` — host ABI registry and export pins.

To change or add an opcode: edit the spec, run `cargo build` in
`compiler/`, then write the hand-written arms — the codegen emit, the
`runtime/src/vm.zig` dispatch arm and, when the tier needs it, the AOT arm
in `compiler/src/opt/cbackend.rs`. The generated gates name a missing arm.

The wire opcode bytes run `0x00`..`0xFE` and all 255 bytes are assigned; the
fused-pair cache starts at `FUSE0 = 0xFF` (§4). `0x75` is `PHYS_BODY`
(u8 selector); `0x9B`..`0x9D` are `PHYS_HIT`, `PHYS_RAY_HIT`, `PHYS_STATUS`;
`0x9E`/`0x9F` are `PHYS_GRAVITY`/`PHYS_ADD_BODY`; `0xEA`..`0xEF` are
`PHYS_RESET`, `PHYS_ADD_BOX`, `PHYS_ADD_SPHERE`, `PHYS_ADD_CAPSULE`,
`PHYS_OVERLAP`, `PHYS_RAY`. Slice C1 added `STR_SET`/`STR_APPEND`/
`STR_CLEAR`/`STR_INT` at `0xF0`..`0xF3` (stack form, tier all). Slice D1
took `0xF4`..`0xF9` for `AUDIO_RESET`/`AUDIO_LOAD`/`AUDIO_PLAY`/
`AUDIO_STOP`/`AUDIO_GAIN`/`AUDIO_MIX`. Slice D2 took `0xFA`/`0xFB` for
`AUDIO_PLAY_AT`/`AUDIO_LISTENER`. Slice E1 took `0xFC`/`0xFD` for
`LIGHT_RADIUS`/`SHADOW_PCSS`; Slice E2 took `0xFE` for `SHADOW_CASTERS`.
`FUSE0` moved to `0xFF` and `FUSE_PAIRS` has one entry left
(`RAND_MAX+I2F`). S2 checked the table for a 2-byte escape prefix: all 255
wire bytes `0x00`..`0xFE` are assigned and `0xFF` is reserved for `FUSE0`,
so there is no free byte. `OP_EXT` was not added; a free opcode byte must be
freed before a 2-byte prefix can land.
B1 texture ops reuse existing never-emitted bytes: `MESH_TILE` `0x00` and
`TEX_SET` `0x7E`. Feature F added no opcode. Per-area detail:
[PHYSICS.md](PHYSICS.md), [TEXTURES.md](TEXTURES.md), [TEXT.md](TEXT.md),
[AUDIO.md](AUDIO.md), [LIGHTING.md](LIGHTING.md).

---

## 3. The cartridge and the loader

The cart is `LIBY` plus little-endian sections. The writer is
`compiler/src/libyte.rs:300` `emit`. The reader is `runtime/src/loader.zig:69`
`load`, which wraps `loadInner` `:114`.

### Header

`magic "LIBY"`, `u16` wire version, `u16` flags, `u16` width, `u16` height,
`u8` entity type count, `u16` fn count, `u8` table count, `u8` scene count,
then version-dependent words: capacity and world size (v2+), memory tier
(v5+).

The loader accepts versions 1..16 and 18 (`loader.zig:209`). Version 17 is
refused on sight (`loader.zig:215`): it was a retired drawq arity and would
desync the stack. Flags have tamper floors: bit 7 (wide dispatch trailer)
needs v15+, bit 8 (locale trailer) is v16 only, bit 9 (drawq slot table)
needs v17+ and v18 requires it (`loader.zig:227`..`:246`). A cart that lies
about its flags fails with `ERR_BAD_HEADER`.

### Sections, in file order

| Section | Writer | Loader target |
|---|---|---|
| Atom names (skipped by the runtime) | `libyte.rs:388` | discarded |
| Domain lists (sound, key, text, scene, sprite, music, anim) | `:395` | discarded; operands carry positions |
| Texts, optionally entropy coded | `:406` | `ADDR_TEXTS + i*TEXT_STRIDE` |
| Locale trailer (flags bit 8) | `:449` | `c.loc_texts` (outside `c.mem`) |
| Entity schema + integration pairs | `:482` | `ENT_SCHEMA_BASE`, `INTEG_BASE` |
| Typed-field registry | `:518` | `TF_BASE + i*16` |
| Sprites | `:570` | `ADDR_SPRITES + i*SPRITE_STRIDE` |
| Music | `:584` | `ADDR_MUSIC + i*MUSIC_STRIDE` |
| SFX programs | `:597` | `ADDR_SFX + i*8`, fitted data at `ADDR_SFX_FIT` |
| Anims | `:646` | `ADDR_ANIM + i*ANIM_STRIDE` |
| Fn table | `:660` | `ADDR_FNS + i*16` |
| Dispatch tables | `:680` | `ADDR_TABLES + i*512` |
| Wide dispatch trailer (flags bit 7) | `:695` | `c.tbl_wide_*` (outside `c.mem`) |
| Constant pool | `:730` | `ADDR_POOL + i*4` |
| Huffman table | `:734` | a 256-entry local LUT |
| Code bitstream | `:748` | `ADDR_CODE + i*20`, extras at `ADDR_EXTRA` |
| FSM tables (v3+) | `:805` | `ADDR_FSM + i*FSM_STRIDE` |
| Parallel groups | `:821` | `c.par_groups` |
| Array schema (flags bit 3) | `:836` | `c.arr_*` |
| Pool schema (flags bit 4) | `:858` | `c.pool_*` |
| Dict schema (flags bit 6) | `:924` | `c.dict_*` |
| Names trailer (flags bit 5) | `:900` | `c.names_buf` (outside `c.mem`) |
| Baked cold data (v6+) | `:936` | straight into the cold rows |
| Asset trailer (v11+) | `:952` | `asset` plane (outside `c.mem`) |
| Drawq slot table (flags bit 9, v18) | `:964` | `drawq_plane.configure` |

### Loader behaviour

- Every read is bounds checked. `Br` (`loader.zig:20`) has a sticky
  `truncated` flag; a short file returns `ERR_TRUNCATED` on the next check.
- The load is transactional. On failure every section count is zeroed and
  the pre-decoded cache is disarmed (`loader.zig:69`..`:112`), so a host
  that ignores the error runs an empty game, never a half-parsed one.
- On success it publishes the layout table (`layout.installLegacy`,
  `loader.zig:1634`), arms the decoded instruction cache with
  `core.decodeCode` (`loader.zig:108`) and rejects trailing bytes
  (`ERR_BAD_HEADER`, `loader.zig:1628`).
- Error codes are `ERR_*` in `runtime/src/core.zig:1134`..`:1172`. They run
  from `ERR_MAGIC -1` to `ERR_LIMIT_DRAWQ -28`, then the snapshot codes
  `ERR_SNAP_*` at `-30`..`-33`.

### Hot swap

`engine.hotSwap` (`runtime/src/engine.zig:636`) reloads a cart into a running
engine. It backs up page 0 (`[0, ADDR_META)`), the entity region
(`[ADDR_META, ADDR_CODE)`) and the data tail (`[ADDR_GARR, MEM_SIZE)`: arrays
plus pools), snapshots the loader's schema counters, then loads. A failed
load restores everything and returns false. On success it compares
`computeSchemaSig` (`engine.zig:537`): same schema restores the live bytes,
a new schema runs every `FN_INIT`.

---

## 4. The VM

`runtime/src/vm.zig`. One interpreter. No threads inside it; parallel groups
each get their own threadlocal state.

### State and limits

`State` is an `extern struct`, threadlocal on native builds and a plain
static on wasm. Its first fields are the C ABI prefix shared with compiled
code: `stack[512]`, `sp`, `frames[32]`, `fp`, `pc`, `ret_val`.

- `STACK_SIZE` 512 (`vm.zig:24`), `MAX_FRAMES` 32, `MAX_LOCALS` 32,
  `MAX_ITERS` 8.
- `pop` returns 0 on underflow (`vm.zig`); it never traps.
- **The value stack is a NAMED limit (v97).** `push` writes up to
  `c.stack_cap` cells — 512 (`STACK_SIZE`) by default; the runner's
  `--stack-cap N` can only SHRINK it. A push past that latches
  `c.stack_overflow` (0 = clean, else the `sp` at the first refusal) instead
  of dropping the value in silence; `engine.frame()` stops before physics,
  rays and draw, and the runner prints `stack: OVERFLOW latched (value stack
  full at 512 of 512 cells) … every value pushed after that is gone` and
  exits **6**.
  Why it fills: a statement `spawn` leaves its handle cell on the value stack
  (the per-statement `OP_DROP` is parked — the state hash covers the decoded
  CODE region, so one inserted instruction moves the golden), so ONE CALL can
  leave at most 512 cells. A loop of N spawn statements reaches the cap.
  Measured: 501 loop spawns + an 11-cell probe spawn = peak 512 with the
  authored arguments; 502 refuses by name. `demo/loop_spawn_args.lila` is the
  probe, `scripts/test_loop_spawn_args.sh` the gate. Making 511/512/513 spawns
  work needs the parked hash change (narrow the hash off CODE), not a wider
  stack — a wider stack only moves the same corruption further away.

Public entry points: `resetVm` `:174`, `call_fn` `:246`, `run` `:251`,
`runValue` `:279`, `runEntity` `:316`, `stepFast` `:363`, `step` `:450`,
`dispatch` `:714`, `dispatchAt` `:2421`, `evalAnim` `:2449`.

### Fetch, decode, dispatch

1. `step` (`vm.zig:450`) checks `pc` against `instr_count`. Past the end is
   an implicit `RET`.
2. The debug hook runs when a breakpoint is armed (`lila_debug`).
3. If the loader armed the cache (`c.code_dec_n == c.instr_count`), `stepFast`
   runs. Otherwise the legacy byte fetch reads `c.iOp/iA/iB/iC`.
4. `stepFast` (`vm.zig:363`) loads one `DecodedInstr` (20 bytes,
   `core.zig:917`) and runs the hot ops inline. Everything else falls through
   to `dispatch`.
5. `dispatch` (`vm.zig:714`) is the handler table: one large `switch` with
   one arm per opcode. There is no table of function pointers. The hot bodies
   are shared `inline fn` handlers called by both paths, so the fast and the
   legacy path cannot drift.

### The decode cache and fused pairs

`decodeCode` (`core.zig`) copies every slot verbatim, then runs a
peephole over 1 measured opcode pair (`FUSE_PAIRS` has one entry,
`FUSE0 = 0xFF`, lookup `fuseIndex`; see `core.zig`). The first op
of a pair becomes `FUSE0 + k`; the second slot keeps its verbatim decode, so
a jump into the middle of a pair still lands on valid code. Fused ops exist
only in the cache. The wire bytes, the disassembler and the AOT backends
never see them.

### Opcode families

All arms are in `dispatch` unless noted.

| Family | Examples (with the arm line) |
|---|---|
| Stack, arithmetic, logic | `PUSH`, `LD_LOCAL`, `ADD_F`, `MUL_I`, `SIN`, `RAND_MAX` (`:721`..`:804`) |
| Control | `JMP` `:802`, `JZ` `:803`, `JNZ` `:804`, `CALL_FN` `:2283`, `RET` `:2278`, `RET_V` `:2326`, `RET_GET` `:2336` |
| Entities | `SPAWN` `:845`, `KILL` `:963`, `FOR_MASK_BGN` `:1863`, `DIST_NEAR` `:2357`, `AGG` `:1173` |
| Arrays | `LD_GARR`/`ST_GARR` `:1967`, `LD_EARR`/`ST_EARR` `:1969`/`:1998`, `AFILL`..`ACOUNT` `:1322` |
| Pools | `PL_PUSH` `:1350`, `PL_REM` `:1450`, `PL_LD` `:1504`, `PL_FOR_BGN` `:1663`, `PSORT` `:1206` |
| Dicts | `M_PUT` `:1212`, `M_GET` `:1219`, `M_NEXT` `:1286` |
| Numbers | f32 `:975`, f64 `:1004`, i64/u64 `:1025`, vec4 `:1061`..`:1127` |
| Draw | `DRAW` `:2200`, `DRAW_TEXT` `:2215`, `DRAW3D` `:2063`, `DRAWQ` `:2079` |
| Audio | `SFX` `:1698`, `MUSIC` `:1699`, `STOP_MUSIC` `:1700` |
| Query and physics | `SPATSCAN` `:1724`, `SWEPT` `:1804`, `RAY` `:1233`, `ASTAR` `:1252`, `DIST` `:1787` |
| 3D collision world and bodies | `PHYS_RESET` 0xEA .. `PHYS_RAY` 0xEF, `PHYS_HIT` 0x9B, `PHYS_RAY_HIT` 0x9C, `PHYS_STATUS` 0x9D, `PHYS_GRAVITY` 0x9E, `PHYS_ADD_BODY` 0x9F, `PHYS_BODY` 0x75 (`runtime/src/vm.zig`, module `runtime/src/phys3d.zig`; [PHYSICS.md](PHYSICS.md)) |
| Textured meshes | `MESH_TILE` 0x00, `TEX_SET` 0x7E (`runtime/src/vm.zig` → `lila_mesh_tile` / `lila_tex_set`; module `runtime/src/texatlas.zig` + `texraster.zig`; [TEXTURES.md](TEXTURES.md)) |
| Runtime text | `STR_SET` 0xF0 .. `STR_INT` 0xF3 (`runtime/src/strings.zig`; [TEXT.md](TEXT.md)) |
| Integer and spatial audio | `AUDIO_RESET` 0xF4 .. `AUDIO_MIX` 0xF9, `AUDIO_PLAY_AT` 0xFA, `AUDIO_LISTENER` 0xFB (`runtime/src/audio.zig`; [AUDIO.md](AUDIO.md)) |
| Opt-in lighting | `LIGHT_RADIUS` 0xFC, `SHADOW_PCSS` 0xFD, `SHADOW_CASTERS` 0xFE (`runtime/src/softshadow.zig`, `present.zig`; [LIGHTING.md](LIGHTING.md)) |
| 3D math | `CAM3` `:2037`, `PROJ3` `:2050`, `Q_MUL` `:2109`, `M4_MUL` `:2130`, `SKIN3` `:2140` |
| Misc | `FSM_NEXT` `:1903`, `SEL` `:1929`, `SAVE` `:1716`, `KEY_EDGE` `:2347`, `NOISE1` `:1276` |

Two more files hold opcode bodies: `vm21.zig` (pool sort, dicts, grid ray, A\*)
and `vm22.zig` (noise, dict iteration, queues and stacks, array ops). Both are
imported and called from `vm.zig` (`:15`, `:16`).

---

## 5. One frame, in order

`engine.frame()` — `runtime/src/engine.zig:86`. The order is fixed:

1. **Input edges.** Only when the cart uses `key_pressed`/`key_released`
   (`c.uses_edges`): write press, release and previous-input words.
2. **`render.streamReset()`** — clear the vertex stream and the sprite list.
3. **`drawq_plane.beginFrame()`** — reset the analytic ring counters.
4. **Starfield** — `render.emitStarfield()` when the cart enables it. This is
   the engine background layer, behind all game draws.
5. **`update()` functions** — every `FN_UPDATE0`, in fn order.
6. **Per-entity updates** — for each type, for each live slot, run that
   type's `FN_UPDATEENT`. Compile-proven disjoint groups may run on workers
   (`runGroupParallel`); the result is bit-identical either way.
7. **`buildSolids()`** `:752` — rebuild the flat solids list.
8. **`raycastPass()`** `:895` — march each pending ray against the solids.
9. **Position pass** — for each type with an integration pair,
   `pos = pos + vel` (masked when the world wraps). An entity with
   `move_and_slide` runs `moveAndSlide` `:803` instead, which owns both axes.
10. **`areaPass()`** `:1052` — area enter and leave callbacks (one inside bit per box).
11. **`sceneWorldPass()`** `:1015` — world position from the parent chain,
    into `scene_world`.
12. **`uiLayoutPass()`** `:1182` — vbox/hbox placement, anchors, bar pixels,
    label glyphs.
13. **Draw functions** — every `FN_DRAW0`, then every `FN_DRAWENT`.
14. **Mosaic build** — `lila_mosaic.soaBound()` picks `buildFromSoa` +
    `frameFromSoa`; otherwise the drawq rows go through `buildFromDrawq` +
    `frameFromDrawq`. Overflow latches `c.drawq_overflow_slot` and a bridge
    code.
15. **Shake decay**, then **frame counter increment**.

`engine.init` (`:52`) zeroes memory except SRAM, loads the cart, stamps the
cart hash, resets VM, stream, present tile cache and audio, runs every
`FN_INIT`, then starts the worker pool.

---

## 6. Memory

### One flat image

`runtime/src/core.zig` derives the whole map from
`runtime/src/engine_config.zig` at comptime. `mem` is one array of
`MEM_SIZE` bytes (`core.zig:19`). A comptime block (`core.zig:108`) fails the
build if the dense or cold planes lose 64-byte alignment.

Bases, in address order (default profile):

| Base | Purpose |
|---|---|
| `ADDR_INPUT` `0x0000` | u32 key bitmask, written by the host |
| `ADDR_FRAME` `0x0004` | u32 frame counter |
| `ADDR_RAND` `0x0008` | u32 LCG state |
| `ADDR_SCENE` `0x000C` | current scene id + 1 |
| `ADDR_INPUT_PREV` `0x0010`, `_PRESS` `0x0014`, `_REL` `0x0018` | input edge registers |
| `ADDR_MN_VAL` `0x001C`, `ADDR_MN_CUR` `0x0020` | dict iterator stash |
| `ADDR_SHAKE` `0x0050` | screen-shake amplitude |
| `ADDR_CAM_X/Y` `0x0054` / `0x0058` | 2D camera centre |
| `ADDR_CAM3_*` `0x005C`..`0x006C`, `ADDR_PROJ_*` `0x0070`..`0x0078`, `ADDR_RAY_CELL` `0x007C` | 3D camera, projection stash, ray cell |
| `ADDR_GLOBALS` `0x0080` | 128-byte bit-packed globals block |
| `ADDR_META` `0x0100` | per type: u16 generations + existence bitmap |
| `ADDR_DENSE` | hot field rows, 64 bytes per (type, slot) |
| `ADDR_COLD` | cold field rows, 16 bytes per (type, slot) |
| `ADDR_COLDGEN` | generation per cold row |
| parent plane | u16 parent cell per (type, slot), in the pad before code |
| `ADDR_CODE` | instructions, 20 bytes each |
| `ADDR_EXTRA` | u16 operand words (`MAX_INSTR * 2` bytes) |
| `TF_BASE` | typed-field registry, 512 × 16 bytes |
| `ENT_SCHEMA_BASE`, `INTEG_BASE` | entity schema rows, integration pairs |
| `ADDR_FNS` | fn records, 16 bytes each |
| `ADDR_TABLES` | 8 dispatch tables × 256 keys × 2 bytes |
| `ADDR_SCENES` | 32 scene words |
| `ADDR_POOL` | constant pool, 4 bytes per entry |
| `ADDR_SPRITES` | sprite vertex records (128 verts × 14 bytes each) |
| `ADDR_MUSIC`, `ADDR_SFX`, `ADDR_ANIM` | tracker, sfx and animation tables |
| `ADDR_TEXTS` | text strings, 64 bytes each |
| `ADDR_STREAM` | vertex stream: u32 count + 14-byte vertices |
| `ADDR_AUDIO` | audio state, `AUDIO_BYTES` `0x8000` |
| `ADDR_SRAM` | 256 bytes of battery-backed save RAM |
| `ADDR_FSM`, `ADDR_SFX_FIT` | FSM bit planes, fitted sfx programs |
| `ADDR_GARR`, `ADDR_EARR` | global arrays (128 KB), entity arrays (256 KB) |
| `ADDR_POOLPLANE` | dynamic pool plane, to `MEM_SIZE` |

### The layout table

`runtime/src/layout.zig` gives that map a runtime shape. It is metadata; it
moves no bytes.

- `Region` `:24` — base and length with `end()` and `overlaps()`.
- `LayoutTable` `:76` — the named regions plus `fits()` and `schemaSig()`.
- `legacyDefault()` `:101` — the current profile's map, base for base. A
  comptime pin at `:284` fails the build if `core.zig`'s map moves.
- `current` `:167` — the live table, published by the loader.
- `addr(id)` `:194`, `len(id)` `:208`, `installLegacy` `:223`.

The regions, with the values `scripts/dump_regions.sh` prints for the
committed `runtime/src/engine_config.zig` (2 MB, 16 types, 512 slots per
type, `MAX_INSTR` 8192 — the code region is 8192 × 20 bytes):

| Region | Base | Bytes |
|---|---|---|
| globals | 128 | 128 |
| entities | 256 | 704256 |
| parent_ids | 704512 | 16384 |
| code | 720896 | 163840 |
| extra | 884736 | 16384 |
| stream | 1114112 | 84004 |
| audio_triggers | 1572864 | 32768 |
| arrays | 1613824 | 393216 |
| pools | 2007040 | 90112 |

Every base is 64-byte aligned, and so is every per-type SoA column start:
`LayoutTable.aligned()` proves it, and a comptime block fails the build if
the legacy map ever loses it. A dynamic (from-cart) table must pass the same
check before it is installed; nothing in `legacyDefault()` is realigned to
get there.

Run it yourself:

```sh
ZIG=$HOME/.local/zig/zig scripts/dump_regions.sh
```

### SimArena and OutArena

These are carves, not just views. `runtime/src/out_arena.zig` owns the real
storage for every OutArena section: one `mmap` per section on native, and a
chain of 64 KiB slabs in linear memory on wasm. Nothing in the OutArena is
inside `c.mem`, so no golden hash or snapshot covers it.

- `SimArena` (`layout.zig`) — the hashed simulation boundary
  `c.mem[0..layout.simUsed())`: globals, entities, arrays, pools, audio
  triggers. Only that prefix is hashed by `stateHash` / `stateHashLegacy`
  and captured by snapshots.
- `OutArena` (`layout.zig`) — transient output spans: code, extra, stream,
  spatial_grid, transients, drawq, atlas and strings (eight sections in
  `Section`). `budget()` sums all of them. `layout.addr(section)` returns 0
  for every out-of-image section; `layout.len(section)` reports the live
  reserved bytes from `out_arena.reservedBytes()`. The `.strings` section
  (Slice C1, `runtime/src/strings.zig`) holds 64 strings × 49 bytes = 3,136
  bytes (`0xC40`): each row is `[len u8][48 ASCII bytes]`, row id `s` at
  offset `s * 49`; `out_arena.SECTION_COUNT` is 8 and `engine.init` resets
  the section to zero without touching hashed state. The `.atlas` section
  holds the B1/B2/B3 texture atlas: 512 × 512 RGBA8 (1,048,576 bytes at
  level 0) plus 7 mip levels, 1,398,080 bytes total
  ([TEXTURES.md](TEXTURES.md)).
- The SimArena v93 bump/transient scratch (`runtime/src/sim_arena.zig`) is
  an offset carve over the OutArena `.transients` section (`carve()`,
  `bytes()`, `resetTransients()`), never over `c.mem`. The `spatial_grid`
  section is likewise outside `c.mem`.
- `scripts/test_sim_carve.sh` proves the boundary: layout pins, write
  invariance for code/extra/stream/spatial_grid/transients, the 90+9 state
  gate, and five sabotage legs that fold each section back into the hash and
  require the gate to fail.

### What lives outside the sim memory

These never enter `c.mem`, so they are never hashed, snapshotted or rolled
back:

- `engine.scene_world` (`engine.zig:728`) — world x/y per (type, slot).
- `engine.ui_px` (`:1158`) and `engine.ui_text_px` (`:1079`) — UI pixels.
- The analytic draw plane (`runtime/src/drawq_plane.zig`).
- The sprite and mesh draw lists (`runtime/src/drawlist.zig`).
- The present tail's style bins and temporal tile cache (`runtime/src/present.zig`).
- The standalone spatial grid (`runtime/src/spatial_grid.zig`).
- The 3D collision world (`runtime/src/phys3d.zig`; see [PHYS3D.md](PHYS3D.md) and [PHYSICS.md](PHYSICS.md)).
- The D1/D2 audio mixer and spatial state (`runtime/src/audio.zig`; see [AUDIO.md](AUDIO.md)).
- The PCSS shadow map and cart lighting flags (`runtime/src/softshadow.zig`; see [LIGHTING.md](LIGHTING.md)).
- The texture atlas, mip chain and texture capture list (`runtime/src/texatlas.zig`, `runtime/src/texraster.zig`; see [TEXTURES.md](TEXTURES.md)).
- Wide dispatch tables, locale texts and reflection names (`core.zig`).
- The runtime string buffer (`runtime/src/strings.zig`, OutArena section
  `.strings`, 3,136 bytes; Slice C1).
- The asset plane, the texture map, the pak plane
  (`asset.zig`, `texmap.zig`, `pak.zig`).
- Host overlays (`overlay.zig`), host accelerators (`hostopt.zig`), baked
  tables (`tables.zig`).

---

## 7. The renderer (Mosaic)

The engine does not rasterize the screen. It produces draw data, and hosts
render it. The one CPU path left is the PPM writer, for pictures and gates.

### The vertex stream

`runtime/src/render.zig`.

- `streamReset` `:17` clears the count word and calls `drawlist.reset`.
- `appendVert` `:26` appends one 14-byte vertex: `i16 x`, `i16 y`, `u16 u`,
  `u16 v`, `u32 rgba`, `u16 token`. Past `MAX_VERTS` (6000) it drops and
  counts.
- `drawSprite` `:110` applies rotation and scale in Q24.8, subtracts the
  camera, adds shake, appends vertices and records one draw-list instance.
- `drawText` `:349`, `drawNum` `:373`, `drawNumZ` `:400` use a comptime
  vector font.
- `emitStarfield` `:195` draws the background layer.

### The sprite draw list

`runtime/src/drawlist.zig`.

- `Instance` `:74` is the 20-byte GPU record: `bx, by` (Q24.8 screen, camera
  and shake baked), `scale`, `rgba`, `sprite`, `rot`. A comptime pin checks
  the size.
- `append` `:158`, `count` `:233`, `batchPtr` `:246`, `expandInstance` `:300`
  (expands one record back to 14-byte vertices for hosts).
- `appendMesh` `:434` and `expandMeshInstance` `:721` do the same for meshes.
- `ensureBatches` `:186` is a counting sort by sprite, first appearance
  order.

### The drawq plane

`runtime/src/drawq_plane.zig`. One ring buffer per render slot.

- `Row` `:75` is 24 bytes (`cx, cy, cz, r, rgba, token`); `RowFull` `:120`
  adds the folded constants.
- `MAX_SLOTS` 16, `MAX_RING_ROWS` 2048.
- `configure` `:233` runs at load from the cart's slot table.
  `beginFrame` `:266` resets the counters. `append` `:287` writes one row
  from `OP_DRAWQ`. `totalRows` `:350`, `overflowed` `:359`,
  `overflowSlot` `:365` report the frame.
- All state is Zig statics. Nothing here is in `c.mem`.

### The analytic pass

`runtime/src/mosaic.zig` holds the closed-form math: `Kind` `:237`,
`HotRow` `:257`, `ColdRow` `:272`, `PrimSpec` `:328`, `Camera` `:509`,
`Prep` `:521`, `Hit` `:1255`.

`runtime/src/lila_mosaic.zig` is the host-facing bridge: `build` `:181`,
`buildFromDrawq` `:248`, `buildFromSoa` `:371`, `frameFromSoa` `:453`,
`frameFromDrawq` `:478`, `frame` `:512`, `tiles` `:540`, `renderTile` `:619`,
`trace` `:670`, `normal` `:690`.

### The present tail

`runtime/src/present.zig` turns hits into final pixels: tone map, Bayer
dither, style bins, ambient occlusion, shadows, glow, sky, and the temporal
tile cache. Entry points: `defaults` `:244` (the style), `frame` `:1103`,
`buildStyleBinsAlloc` `:1802`, `frameBinned` `:1906`, `frameFused` `:3969`,
`clearTileHashes` `:3708`.

`present.frame*` has two call sites, both in `runner.zig`: the PPM path.
`engine.zig` imports `present` only to call `clearTileHashes` on load and
hot swap.

### The PPM writer

`runtime/src/runner.zig:1177`, flag parsed at `:308`, enabled by
`--ppm FILE`. For the last frame it renders every tile through
`lila_mosaic.renderTile`, fills the frame with `present.frameBinned`, overlays
the sprite draw list and the label glyph plane, converts RGBA to RGB and
writes `P6\n<w> <h>\n255\n` plus the bytes.

### B1/B2/B3 textured meshes (atlas, mips, mode 3 + software rasterizer)

`runtime/src/texatlas.zig` owns one RGBA8 512 x 512 atlas (16 tiles of
128 x 128, 1 MiB at level 0) plus fixed mip levels 1..7 (64..1 per side) in
the OutArena section `.atlas` (`layout.Section.atlas`, outside `c.mem`; total
1,398,080 bytes). Tile 0 is the default 4 x 4 two-grey checker; `tex_set`
nearest-scales raw RGBA u32 cells from a global array and rebuilds that
tile's 2 x 2 box-average mip chain `(a+b+c+d+2)>>2`, `mesh_tile` binds a
vertex buffer to a tile (`repeat` off by default). B2 adds an optional
fourth `mesh_tile` argument (filter `0` nearest / `1` bilinear / `2`
trilinear / `3` per-triangle mip level + one bilinear fetch) packed into
the existing `MESH_TILE` opcode's repeat stack slot:
`(repeat&1) | ((filter&3)<<1) | 8`; legacy 3-argument bytecode stays
byte-identical and linear-UV nearest.

`render3d.draw3d` / `draw3diImpl` read a bound array as a 5-cell row
`[x,y,z,u,v]` (Q24.8 UVs, 20-byte stride); unbound arrays stay 3-cell
stride 12. `runtime/src/texraster.zig` captures draw calls when a runner
texture flag is active and rasterizes them in deterministic fixed-point
integer math: depth test first, then flat colour or the texture sample at
the same pixel. B2 bindings interpolate perspective-correct UVs via i128
`u/w`, `v/w`, `1/w` with the existing per-vertex depth `w`; filter 1 is a
Q16 bilinear sample of level 0; filter 2 chooses a mip level `[0,7]` from
screen-space UV derivatives of neighbouring pixel centres and blends two
bilinear level samples (`+128>>8`); filter 3 computes one mip level per
triangle at setup from affine screen-space UV gradients (`lodQ8 >> 8`,
clamp 0..7) and does one bilinear fetch per pixel (prepared level view,
u32 channel blend, no derivative/second level/blend). B3 precomputes the
exact perspective D/U/V coefficients once per triangle and steps them per
scanline/pixel (same integer quotients, B2 pins unchanged), with the exact
x86_64 128/64 `divq` fast path and a layout-only fast isqrt initial guess.
`--tex-ppm`, `--tex-flat`, `--tex-bench` (modes nearest/bilinear/mips/mode3/
flat), `--tex-sample-map`, `--tex-mip-map`, `--tex-dump-atlas`,
`--tex-profile`, `--corrupt-uv`, `--corrupt-atlas-sample`,
`--corrupt-perspective`, `--corrupt-mip-level`, `--corrupt-lod-tri` and
`--corrupt-scene-tile` live in `runner.zig`. `engine.init` calls
`texatlas.reset` / `texraster.reset`; `engine.frame` calls
`texraster.beginFrame` (cheap clear of the capture list when off).
`demo/phys3d_scene.lila` + `scripts/test_scene.sh` /
`check_scene_fb.py` pin nearest/bilinear/mode 3, enforce mode-3 byte
identity across interp/AOT C/LLVM/wasm, the <1.5 ms over flat + >=2x vs
mode-2 perf leg, and the two mode-3 teeth. See `docs/TEXTURE.md` for layout,
mip offsets, opcodes, rounding, level rules, cost breakdown, optimisations,
worked call, gates and perf numbers.

### UI pixels and text

`engine.uiLayoutPass` (`engine.zig:1182`) clears `ui_px` and `ui_text_px`,
then for each UI entity:

- vbox/hbox: stack children at gap offsets. The child's own x/y is ignored.
- anchor: one of nine screen anchors, plus a margin.
- bar: fill `w * bar` pixels and append sprite quads to the draw list.
- label: draw 5×7 glyphs from the built-in font into `ui_text_px`. A
  character the font lacks draws a swatch. Full printable ASCII 0x20..0x7E
  is covered (Slice C2): 95 glyphs × 7 rows = 665 bytes (`glyph5x7`,
  `engine.zig`; the 41 legacy A-Z/0-9/space/`. - : %` shapes are
  byte-identical, 54 new glyphs = 378 bytes of new rows). Static
  `label: #atom` stores `atom_handle + 1` (positive) and keeps the baked
  `ADDR_TEXTS` glyph path bit-identical.
- `label_str: id` (Slice C1; spawn pseudo-field compiled to
  `UI_LABEL_STR_TF = 0x3FE8`) stores `-(id + 1)` in `c.ui_label`. In
  `drawLabelGlyphs`, negative labels read the OutArena `.strings` row:
  `strings.visibleLen(id)` bytes via `strings.byteAt(id, k)`. The dynamic
  branch is checked before the untouched static branch.
- `label_kern: true/false` (Slice C2; pseudo-tf `UI_LABEL_KERN_TF =
  0x3FE7`, `ui_label_flags` bit 0): applies the small `KERN_PAIRS` table
  (15 pairs, e.g. `A V` -1 px at scale 1) between glyph advances. Default
  off keeps the legacy 6 px advance and existing label output identical.
- `label_scale: 2` or `2.0` (Slice C2; pseudo-tf `UI_LABEL_SCALE_TF =
  0x3FE6`, `ui_label_scale` Q24.8 with 256 = 1.0, 0/absent = 1.0, cap
  16x): integer scales are pixel-exact blocks and advances; fractional
  edges, advances and kerning use floor (`@divFloor(v * scale_q, 256)`).
- `label_screen: true/false` (Slice C2; pseudo-tf `UI_LABEL_SCREEN_TF =
  0x3FE5`, `ui_label_flags` bit 1): labels with the flag draw at raw screen
  pixels (no cam3 projection, no depth test). Labels without it project
  their anchor (pz = 0) through the existing `c.proj3` cam3 path whenever
  any cam3 register is nonzero; carts with cam3 all zero (including C1)
  keep the exact legacy path. No new opcode/generated artifact was needed;
  Slice C2 kept the C1 `.strings` buffer layout untouched.
- Slice D1 (`demo/audio_mixer.lila`, `scripts/test_audio.sh` /
  `scripts/check_audio_mix.py` / `scripts/wasm_audio_mix.mjs`) adds the
  deterministic integer audio mixer in `runtime/src/audio.zig` outside
  `c.mem`: engine-owned 65,536-byte signed-8-bit mono sample store
  (8 x 8192), 32 voices (1,024 bytes; `MixerState` 1,096 bytes),
  44,100-frame stereo capture (176,400 bytes), Q32.32 linear resampling
  to 44100 Hz, Q8.8 gain, linear pan, 64-sample attack/release ramp,
  exact loop wrap, one-shot free and 16-bit saturation. Opcodes
  `AUDIO_RESET` 0xF4, `AUDIO_LOAD` 0xF5, `AUDIO_PLAY` 0xF6, `AUDIO_STOP`
  0xF7, `AUDIO_GAIN` 0xF8, `AUDIO_MIX` 0xF9 through `spec/render_spec.toml`
  with shared `lila_audio_*` leaves in interp/AOT C/LLVM/wasm; runner
  `--mix-wav` writes `out/mix.wav` (44100 Hz 16-bit stereo), `--audio-bench`
  times 5 one-second renders, and `--corrupt-audio-gain` / `--corrupt-audio-loop`
  are the two teeth. Demo pins WAV SHA-256
  `1989406712026fd48492fa855f19df647e0f13fe7c32709acc17aace08bea3d0`,
  state hash `0xB8A9F9FD16B9D481`, and measures pure mix ~1.20 ms/s.
- Slice D2 (`demo/audio_spatial.lila`, `scripts/test_audio_spatial.sh` /
  `scripts/check_audio_spatial.py`) adds spatial playback on the D1 mixer:
  `AUDIO_LISTENER` 0xFB sets position + forward/right vectors (default 0,
  +Z, +X keeps D1 identical); `AUDIO_PLAY_AT` 0xFA places a voice at Q24.8
  world position with optional phys3d ray occlusion. Per active voice per
  `d1Mix` block: inverse distance gain (reference 1.0, max 8.0, clamp
  0..256), pan from normalized voice direction dot listener right added to
  base pan and clamped [-256,256], occlusion hit factor 0.25 via
  `phys.rayCast` (physics module untouched). Integer/fixed point; shared
  `lila_audio_*` leaves across interp/AOT C/LLVM/wasm. D2 capture is 88,200
  stereo frames; runner `--play-audio` streams 512-frame blocks to ALSA via
  dynamic `libasound.so.2` with WAV fallback, kept out of gates. Pins: WAV
  SHA-256 `24f9ab94d72da77d65d45f1e04db4de62ddc8a6b441aaaf9237a43b8f054c7dc`
  (unoccluded `7d1df043dde87d83507c5f19ca39e324f74817a74459d67d6a9d905c6852ab61`),
  state `0x7B844D212082482B`; balance flips at frames 32 and 70/71, curve
  error 0, occluded quieter 119/119; positional vs plain cost +25.3 us/s
  (~+2.8%, medians 925.9 vs 900.6 us/s over 9 runs).
- Slice E1 (`demo/phys3d_softshadow.lila`, `scripts/test_softshadow.sh` /
  `scripts/check_softshadow.py` / `scripts/wasm_softshadow_frame.mjs`) adds
  opt-in PCSS soft shadows in `runtime/src/softshadow.zig` (fixed-point
  shadow map + 16-tap blocker search + varying-radius 16-tap filtered
  compare) and the Mosaic display tail (`present.Style.pcss`,
  `light_radius_q`; unchanged default `pcss=false`, `light_ang=0.075`).
  `LIGHT_RADIUS` 0xFC sets the light radius in Q24.8 radians (0 = hard
  shadow via the existing closed-form `light_ang==0` limit); `SHADOW_PCSS`
  0xFD opts in (runner `--soft-shadows` is the other opt-in). All opcodes
  go through `spec/render_spec.toml` with shared `lila_light_radius` /
  `lila_shadow_pcss` bridge leaves in interp/AOT C/LLVM/wasm;
  `lila_present_frame` exports the wasm present tail. Pins: frame 60 PPM
  FNV `0x63C61823219785D0` / state `0xFA7E7C2885BE1431`; frame 120 FNV
  `0x5152D4428408E7B3` / state `0xB565DFFAF1F36B29`. Measured: row 176
  penumbra transition widths hard 0.77/0.75/0.75 px vs soft 2.34 < 5.39 <
  7.71 px (low/mid/high); soft-vs-hard changed 1,136 px (472 > 2 LSB, 664
  at 1 LSB bin tail), empty-scene floor 0; cost hard median 11,467,826 ns
  (spread 8,013,835..14,112,657) vs soft 14,898,877 ns (11,980,136..
  18,378,620), +3,431,051 ns (+29.9%) over 9 runs at 320x240. Two teeth:
  `--corrupt-softshadow-penumbra` (constant 4-texel penumbra) and
  `--corrupt-softshadow-blocker` (centre-only blocker search).
- Slice E2 (`demo/phys3d_casters.lila`, `scripts/test_casters.sh` /
  `scripts/check_casters.py` / `scripts/wasm_casters_frame.mjs`) closes the
  three caster holes behind `shadow_casters(1)` / `--all-casters`: wide
  casters use a 32-world-unit cap (default still 4) and a bbox-fitted
  256x256 map; mesh casters use the mesh's own vertex AABB via
  `drawlist.meshBound` + `softshadow.meshBoundQ24` (old 1.1 clamp at
  `turbo_boot.zig:438` is tooth-only); world labels capture glyph blocks in
  `engine.drawLabelGlyphs` only when `!label_screen`, so screen-space HUD
  text casts zero pixels. `drawq` token `0xFFFF` marks receiver rows.
  `SHADOW_CASTERS` 0xFE through spec; `FUSE0` -> 0xFF and `FUSE_PAIRS` 2 -> 1
  (dropped `I2F+PUSH_POOL`). Pin frame 30 PPM FNV `0x2DB1E38320ACDDA6` /
  state `0x75F53783A37913A3`. Measured: wall span 79 px (> old 4-unit
  53.3 px), mesh span 111 px (expected 106.7 +/-20%), world-label shadow
  98 px, HUD 0 shadow px; cost off median 8,716,655 ns vs on 12,875,047 ns
  (+4,158,392 ns, +47.7%) over 5 invocations x 9 interleaved runs. Teeth:
  `--corrupt-caster-cap`, `--corrupt-mesh-radius`.
- Slice F1 keeps output exact and cuts the PCSS cost: (1) 16x16-tile
  caster mask over the 256x256 map (dilated 3x3 for the 12-texel search
  reach; unmarked tiles return 1.0 without taps), (2) screen bbox of the
  caster shadow volume (expanded texel bbox + start depth -> 4 base corners
  + light-axis vanishing point, 3-px margin) skipping whole 32x32 blocks
  outside in `frameBinned`, (3) exact precomputed 4x16 blocker-search tap
  offsets (recomputed only on alpha change) and comptime `ROT_PATTERN`.
  Literal per-tile blocker-depth reuse was dropped (filter compares receiver
  `pd`; `bd` is already per-pixel); no 8+8 mode, no opcode/wire change.
  Pins unchanged (E1 60/120 PPM FNV `0x63C61823219785D0` /
  `0x5152D4428408E7B3`; E2 frame 30 PPM FNV `0x2DB1E38320ACDDA6`, state
  `0x75F53783A37913A3`). Pinned CPU0 5x9-run medians: soft demo soft
  9,927,505 -> 9,024,014 (tile) -> 8,462,274 (bbox) -> 8,254,825 ns
  (reuse; hard 8,320,484, delta -65,659 ns vs +2,239,191 baseline);
  casters on 12,762,027 -> 11,231,946 ns (delta +2,574,781 ns vs
  +4,117,943 baseline). New teeth `--corrupt-tile-cull`,
  `--corrupt-bbox-cull`, `--corrupt-tap-reuse` print `SABOTAGE ... landed`,
  keep pins, and fail the bench counter check.
- Slice C3 (`demo/phys3d_carhud.lila`, `scripts/test_carhud.sh` /
  `scripts/check_carhud_fb.py`) puts the label system on the moving A5
  car scene: three `label_screen: true` HUD lines (`Speed NNN` from body
  velocity, live `Frame NNN`, conditional 2x `Over Limit` above 20 km/h)
  stay fixed while one world-projected `Box` label moves with the scene;
  pins frames 60/120/300 and proves interp/AOT C/LLVM/wasm identity plus
  two teeth (`--corrupt-carhud-speed`, `--corrupt-carhud-anchor`). Cost
  leg `--carhud-bench` compares `--hud-off` vs HUD on (5 runs, median +
  spread) on the car and flat scenes. Native-only hooks in `engine.zig` /
  `runner.zig` (`--hud-off`, the two C3 corrupt flags); no opcode, string
  layout or scene-solver change. Measured HUD delta on the car scene is
  at parity with the flat scene (~30-31 ms / 300 frames, dominated by
  the glyph plane clear/work, not the 3D scene).
- Runtime string ops (`STR_SET` 0xF0, `STR_APPEND` 0xF1, `STR_CLEAR`
  0xF2, `STR_INT` 0xF3) are cart statements `str_set(id, #text);` /
  `str_set(id, arr, off, len);` (same for `str_append`), `str_clear(id);`,
  `str_int(id, value, slot, width);`. Source selector `src >= 0` is a text
  atom handle (cart literal in `ADDR_TEXTS`); `src < 0` encodes global
  array id `-(arr_id + 1)` (extra data; each u32 cell contributes its low
  byte). `off`/`len` clamp, negative `len` means to end. `STR_INT` writes
  signed decimal with `width` as minimum total field width including the
  sign, zero-padding after the sign (`-12`, width 4 => `-012`); a slot
  past the current length space-fills the gap; invalid ids soft-no-op.
  Fixed-point float formatting was omitted (it would need a new softfloat
  decimal routine and was not zero extra cost). AOT C and LLVM lower the
  four ops to `lila_str_set/append/clear/int` (declared in
  `lila_aot_runtime.h`); wasm exports `lila_hud_checksum` /
  `lila_hud_ink` over `ui_text_px`.

---

## 8. The gameplay layer

All of the 2D gameplay layer below lives in `runtime/src/engine.zig` and runs
inside `frame()`. A separate **3D collision world** exists beside the 2D
solids layer: `runtime/src/phys3d.zig` (4096 static colliders of three kinds,
a 4-unit XZ grid, exact overlap and ray queries, plus an A3 list of 512
dynamic bodies). It is module state outside `c.mem`, and a cart can drive it
directly through the A2+A3 `PHYS_*` opcodes and `phys_*` builtins: reset the
world (colliders and bodies), add oriented boxes/spheres/capsules, run
sphere-overlap and ray queries, read hit ids/AABBs/points/normals, add
dynamic spheres/boxes/capsules/AABBs, set gravity and body velocities, read
body position/velocity/grounded, and step fixed dt with gravity, the
half-smallest-extent substep clamp, move-and-slide contacts sorted by
`(body id, other id)`, and per-contact restitution/friction impulses. The
world is empty at cart start and `phys_reset()` clears colliders, bodies,
gravity and flags. The interpreter, AOT C, LLVM and wasm tiers all call the
same `lila_phys_*` bridge leaves, so the bits match across tiers. The engine
frame itself still does not call the world; the cart calls `phys_step(dt)`.
A4a adds contact manifolds (4 points for sphere/box/capsule pairs; 15-axis
SAT + reference/incident clipping for box-box), 10 velocity + 3 split-impulse
position iterations with 0.005 slop, rotational inertia/angular velocity,
a warm-start cache keyed by `(a id,b id,feature)`, and new `PHYS_BODY`
selectors 5..10 (`set_ang_vel`, `get_ang_vel`, `get_rot`,
`apply_impulse`, `apply_torque_impulse`, `set_solver`) with no new top-level
opcode. A4b replaces the capsule-capsule single-point fallback with a
multi-point manifold: closest segment pair normal plus endpoint projections
onto the other axis (dot-agreement 0.95, duplicate merge, cap 4 deepest),
canonical fallback normals for crossing/parallel/zero-length cases with no
NaN, zero normal or `-0.0`; box-capsule also adds end and slab-plane edge
crossing contacts so horizontal/overhanging capsules rest and tip correctly.
Solver, iteration counts, slop and restitution threshold are unchanged. The
capsule demo/gate pins crossed/flat/tipping rest states and 5 final contact
points with two capsule sabotage teeth; no new opcode or hash re-record.
A5 adds the car cart (`demo/phys3d_car.lila`): chassis box, four sphere
wheels, four downward suspension rays with spring/damper impulses
(`K=80000`, `C=4500`, clamp `14000`), horizontal mount impulses, rear-wheel
torque drive, front-wheel yaw steering with chassis assist, scripted
ramp/step/box/wall world, pinned positions/knockdown/speed, and
suspension/throttle sabotage flags. No new opcode or hash re-record.
See [PHYS3D.md](PHYS3D.md).

- **Solids** — `buildSolids` `:824`. Scans every live entity with a solid
  cell and stores `{x, y, w, h, rise}` in pixels. The list is flat, holds at
  most 1024 entries (`MaxSolids` `:806`) and is rebuilt every frame. There is
  no spatial grid for it.
  **The cap is a hard limit and it is loud** (v97): the scan counts every
  solid it finds, and when the count is larger than the cap the frame sets
  `c.solids_overflow` and RETURNS at `engine.zig:167` — before the solids are
  used by rays or movers and before anything is drawn. The runner then prints
  `solids list: OVERFLOW latched (N solids requested, cap 1024)` and exits
  **5**; a host reads `solids_overflow` (0 = clean) and fails the run. A
  solid that does not fit is never silently dropped: entry 1025 is refused,
  entry 1024 is kept (the boundary is inclusive).
  The storage is module statics OUTSIDE `c.mem` (`solids` 1024×20 B +
  `solids_type` + `solids_slot` = 28 KB), so the cap is not part of the
  state hash and no golden moves when it changes. It was 256 before v97 and
  a 300-plate cart silently lost its 257th..300th solids (`exit 0`, no
  message). `demo/solids_cap.lila` is the probe: its ray reaches the LAST
  list entry (`hit=299`). `--max-solids N` on the runner shrinks the cap for
  one run (a gate lever, prints a `DIAG:` line).
- **move_and_slide** — `moveAndSlide` `:803`. Runs instead of the generic
  integrator when the entity sets `move_and_slide`. It adds gravity to `vy`,
  then moves one pixel per substep on x and then on y, and stops flush
  against a face. A climbable slope lifts the mover to the surface. It then
  snaps to a slope within 2 px and writes `grounded`.
- **Slopes** — `surfaceY` `:782`. A solid with `rise > 0` slopes up to the
  right: `surface(x) = y - rise*dx/w`, left edge at `y`. A mover climbs it
  when `rise*100 <= slope_limit*w`; otherwise the slope acts as a wall.
- **Gravity** — the per-entity `ui_gravity` cell, applied inside
  `moveAndSlide` before the move. Landing zeroes `vy`.
- **Raycasts** — `raycastPass` `:895`. For each entity with a pending ray,
  sample one pixel per step along `(dx, dy)` up to `dist` and report the
  first solid whose box contains the sample. Writes packed `type*512+slot`
  and the distance.
- **Areas** — `areaPass` now at `:1052`. A prepass lists every area box
  (entity with `area_w > 0` and `area_h > 0`) in slot order; then each box is
  tested against every other positioned entity's AABB. On a crossing it sets
  THAT BOX's inside bit, counts enter/leave and calls `on_enter`/`on_leave`
  with the handle.

  **The inside latch is one bit per box** (v97 Q9): `signal.in_area` is a
  `u32` bitmask per candidate entity, and box *k* owns bit *k*. Before Q9 one
  shared bit per candidate stood in for all boxes, so two boxes stole each
  other's crossings: with two overlapping boxes and a mover that enters both
  and leaves, box 0 read `enter=1 leave=6` and box 1 `enter=5 leave=0` (want
  1/1 each), and two disjoint boxes read 27/24 and 24/27 (want 1/1). No
  hashed byte moved: `signal.zig` and the new latch live outside `c.mem`
  (their own header has always said so), and the state gate stayed 90/90 +
  9/9.

  **The cap is 32 area boxes** (`engine.MAX_AREAS`, the width of the
  bitmask) and it is NAMED, not silent: above it the frame stops after the
  prepass and the runner prints `areas: OVERFLOW latched (N area boxes
  requested, cap 32) … a cart may declare at most 32 area box(es)` and exits
  **7**. `--area-cap N` is the runner's lever; it can only shrink the cap, so
  a gate can prove the refusal on a cart that otherwise passes. Why a cap at
  all: one bit per box keeps the latch in module memory (no hashed byte), a
  per-pair byte array would be 32 KB and a scene-graph area model is a bigger
  change than the cart format needs.
- **Scene tree** — `sceneWorldPass` `:1015`. Sums the local positions of up
  to 16 live ancestors, adds the entity's own position, writes
  `scene_world`. The parent cell format is `layout.ParentIdx` (`:173`):
  `0` is root, else `((type << 9) | slot) + 1`.

### One sun, one shadow map — in the plane that paints turbo_rush (Q18)

Measured first, before any code:

- **The sun.** `SUN = (0.41, -0.5, 0.74)` at `runtime/src/turbo_boot.zig:224`, one
  directional light for the whole plane; the shading law is
  `0.34 + 0.66*ndl`, then ACES and the transfer (`shadeHit`). The generated
  modern kernel has its own baked sun (`SUN_X/Y/Z = 0.408/0.816/0.408`).
- **What could cast: nothing.** No depth pass, no light-space frustum, no
  occlusion term; every pixel was the sun's term times the albedo. What could
  receive: every LIT arm — sphere (kind 0), box (2), capsule (3), mesh/tri (5).
  Glyphs (kind 6) are HUD, drawn as their own colour with no shading, so they can
  neither cast nor receive.
- **What a shadow pass needs.** A light-space projection, a depth map, a
  comparison with a bias, and a sampling kernel. The engine has none of these,
  but it does have the rows: each world row carries a camera-relative centre and
  an ellipsoid bound, which is enough for a cheap, real pass.

**What shipped.** One directional sun, one **256x256** depth map over an
orthographic frustum **fitted per frame** to the light-space extent of that
frame's casters (square aspect, `texels = 255 / span`), each caster written as
the disc a sphere projects to under an ortho sun, then **4-tap PCF** against
`bias 0.08` in `shadeHit`'s direct term:
`lit = 0.34 + 0.66 * ndl * vis`. The map is a module static **outside `c.mem`**.

- Casters (measured, seed 7): **625 / 601 / 660** on frames 0 / 150 / 299,
  writing **727 / 457 / 700** texels. A row casts when its bound radius is
  **≤ 4.0** — the road, grass and other wide planes are receivers only (they
  would otherwise shadow the whole scene under themselves: the first attempt
  with them as casters moved 107,895 of 196,608 pixels; without them, 17,619).
  The ramp (kind 4) and HUD glyphs (kind 6) never cast.
- Receivers: every lit arm (0/2/3/5), including the road and grass. Mesh rows
  (kind 5) cast with a **clamped radius of 1.1** — a mesh row's `p0` is a
  meshlet id, not a half extent, so its real AABB is not available in the row.
- **Default OFF** (`--shadows` turns it on). With it on, EVERY lit pixel's law
  moves: the accepted laws of road `154,159,169`, grass `159,210,158`, coin
  `225,217,149`, ramp `226,208,96`, the car bodies and the dash hold only with
  the flag off. That is the whole reason for the flag.

**Proof** (turbo_rush, seed 7, 300 frames, frame 299, `--probe-pixel x@y` names
the row and the world hit):

```
shadowed (509,219) row=2 kind=2 rgba=0x4A4F5CFF t=20.29 w=(14.24,14.00,-3.56) ndl=0.753 vis=0.00
lit      (100,200) row=2 kind=2 rgba=0x4A4F5CFF t=23.93 w=(-12.43,20.13,-3.56) ndl=0.753 vis=1.00
lit      (53,190) row=446 kind=2 rgba=0x5BC95AFF t=34.18 w=(-21.23,26.54,-3.63) ndl=0.753 vis=1.00
```

`(509,219)` is the road in a caster's shadow: `90,94,104` with the flag against
`154,159,169` without it (**64 codes darker**). `(100,200)` on the road and
`(53,190)` on a grass tile are lit and do not move — identical bytes in the
shadow-on, shadow-off and corrupt arms.

**Cost** (300 frames, `--timings`): **0.377 ms/frame without, 0.446 ms/frame
with** — +0.069 ms/frame (+18%; 113.163 ms vs 133.711 ms for the 300 frames).

**Teeth.** `--corrupt-shadow` forces `vis = 1.0` (the map behaves as if it were
clear) and prints `SHADOW ... corrupt=true` first; the shadowed point then reads
`154,159,169` in all three arms and the gate fails by name (`E_SHADOW`).
`--corrupt-shadow` also keeps `SHADOW` printable when the picture is not
requested.

**No hashed byte moved.** Seed 7 / 300 frames is
`0x10C40DB5022A35A5` with the flag **off and on** — the map is a render-time
buffer, never `c.mem`.

**What is still NOT covered**
- **The generated modern kernel and its WGSL twin have no shadow term.** The
  kernel's host surface is exactly three bindings
  (`compiler/src/opt/render_modern.rs:731-733`: `cases` storage read, `outs`
  storage read_write, `params` uniform). A depth map needs a fourth binding plus
  a uniform slot and a host-harness change in
  `tools/opt_render_modern_wgsl.mjs` — that is an ABI change to that plane, and
  this slice must not change the ABI. So `RG10` stays **0 of 4608** differing
  pixels because the kernel is untouched, and the shadow lives only in the plane
  that paints turbo_rush today.
- Soft shadows (the 4 taps give 5 discrete levels, not a penumbra), GI, and
  shadows from glyphs.
- Casters spanning more than 4 units (a long wall, a big ramp) and mesh AABBs
  (the 1.1 clamp above).
- The shadow map is not a pass over the real geometry: it is the union of each
  caster's spherical disc, so a long box casts a round shadow.

### A recorded input movie, replayed on both tiers (Q17)

Q16 left input out of the wasm differential (both tiers ran with no input). A
recorded movie closes that: `scripts/movies/q17_inputs.txt` is 120 hex masks,
one per frame, `#` comments, tracked and readable — bit0 right, bit1 left, bit2
up, bit3 fire, generated by the rule in its header.

**Native.** `runtime/runner --movie <path>` reads that file and writes each mask
to `ADDR_INPUT` verbatim: no autopilot, and no seed mixing (so a guest that reads
the same file writes the same word).

**Guest.** `scripts/wasm_diff.mjs --movie <path>` writes the same mask each frame
through `lila_input_set()` — the export that is `c.wr32` plus the dirty-page mark.
A raw `DataView` store at the same address was measured too: on page 0 it gives
the identical hash (`0xE5B8FF9BD51B5831`), because the frame counter in that page
is written every frame anyway; `lila_input_set` is still the right call, since a
page the engine has not otherwise touched would leave the Merkle chain blind.

**Measured, not assumed** (the point of the brief): after 120 movie frames the
2MB engine images are **identical, 0 differing bytes** (native `--snapshot @120`,
guest `--dump-mem`), and the state hash agrees:

```
micro      0xE5B8FF9BD51B5831   diff_core  0x9871A2DA910918A5
diff_garr  0x1BE7992C1DADE53D   demo19     0xD9E5E1F353BDBC1B
demo17     0x9559EC0FCFAB00C8   delay      0x883B50F71672EA64
voidrunner 0x4826FCC041346032
```

with 12 chain samples each (frames 10, 20, … 120): **84 of 84 equal**.

**Which carts read input — 6 of the 31.** The first two measurements were wrong
and are kept here because they show the trap. Comparing "movie" with "no input"
flags 26 of 26 carts, and comparing a 60-frame pulse with zeros at frame 60 flags
26 as well: in both cases `ADDR_INPUT` itself is inside the hashed image, and at
the sample frame the last written mask still differs. The honest test zeros the
input in BOTH runs at the sample point: a pulse in frames 0..58 (frame 59 and on
= 0) against all-zero input, both hashed at frame 60, where every input word is 0.
That moves the state of exactly **diff_garr, micro, demo19, demo17, delay and
voidrunner**; the other twenty demo carts, `bench_cpu` and the four runtime
fixtures (no `key()` at all) are input-blind. `diff_core` holds three `key()`
calls but multiplies them out (`demo/diff_core.lila:26,52,53`), so it is
input-blind too — it stays in the movie leg by request.

**Teeth.** The gate copies the movie, hands the guest `--teeth-movie 60` (flip
bit0 of frame 60) and the native tier the real file. The guest prints
`SABOTAGE movie frame 60 0x00000001 -> 0x00000000` first; the end hashes then
disagree (native `0xE5B8FF9BD51B5831`, guest `0x4D39A50C045E261D`) and the gate
names `E_WASM_DIFF_MOVIE`. The comparison is the full 64-bit hash, sample by
sample; nothing is loosened.

**What the differential still does not cover**
- The runner's AUTOPILOT (`autopilot(frame)`) and seed mixing. Both tiers replay
  a file or nothing; the autopilot path itself is covered only by the native
  `run_diff` arms.
- AUDIO decoding: with `--no-audio` on one side and no pull on the other, the
  audio plane stays at its initial zeros; the ADPCM advance and the WAV bytes are
  outside the differential.
- PIXELS: this is a state gate; the picture gates are the render ones.
- The 25 `run_diff` carts that are input-blind and not in the movie arm, plus
  `bench_cpu` and the four fixtures: covered by the no-input arm only for the six
  cheap ones (micro, diff_core, diff_pool, diff_vec4, diff_f64, delay) and not at
  all on the wasm tier for the rest.

### The wasm tier is in the differential now (Q16)

`run_diff.sh --all` compares the interpreter against the AOT and LLVM backends on
the NATIVE tier. `test_wasm_fresh.sh` proves the committed wasm bytes are a build
of these sources. Neither compares the wasm guest's STATE with the native engine,
so a wasm-only divergence passed both. It does not any more: `scripts/test_wasm_diff.sh` (and
`scripts/wasm_diff.mjs`, its host half) runs six carts in `web/lila.wasm` (Node) and in `runtime/runner` and requires the
same state hash at every sample.

**No ABI change was needed.** The guest already exports `lila_state_hash() -> u64`
(v23.13, "the determinism oracle" — `tt.stateHash(c.rd32(ADDR_FRAME))`). What was
missing was not an export but an honest pair of hosts. Measured, in order:

1. **A state hash out of the guest.** Load the cart into `lila_blob_ptr()`,
   `lila_init`, call `lila_frame()` N times, read `lila_state_hash()`. First
   attempt: micro native `0x0E5907D3C23EB780` vs wasm `0xE85E576F5DEA1BF9` — not
   equal. The 2MB images were diffed byte by byte (native `--snapshot @1`, guest
   `lila_mem_ptr()`): **5 differing bytes** at 0x0, 0x80, 0x180720, 0x180724,
   0x180728.
2. **0x0 and 0x80 are input.** `ADDR_INPUT` = 0x0 and `ADDR_GLOBALS` = 0x80: the
   runner drives every cart with `autopilot(frame)` unless `--noauto` (input 7 =
   three keys for micro), and the guest had no input. Fix: both tiers run with NO
   input — the runner's existing `--noauto`, and the guest writes nothing.
3. **0x180720..0x180728 are AUDIO.** Those three words are `A_DEC_LEN`,
   `A_DEC_POS`, `A_HALF` (`audio.zig`) — the ADPCM decode state, which lives
   inside `c.mem` and therefore inside the hash. The runner pulls one frame of
   sound (`audio.pull`, 735 samples) every frame; the guest pulled none. A browser
   host cannot be made to match that pull: `lila_audio_fill` writes the decoded
   samples into an engine-space window of `c.mem`, and the native runner writes
   them to its own host buffer instead. Fix: a new runner flag `--no-audio` (skip
   the pull, write silence to the WAV; default OFF, so no existing gate or hash
   moves). With `--noauto --no-audio` the 2MB images are **identical, 0 differing
   bytes**, at frame 1.
4. **Identical memory, different hash — the frame argument.** With the images
   equal the hashes still disagreed: `0x7F467C9764EE66A5` vs `0x73AC0B03417707CF`.
   `tt.stateHash(frame)` hashes the frame number FIRST, and the two callers pass
   different ones: the runner's `--state-hash` chain passes the loop index
   (`frames-1`), while the ABI export passes `ADDR_FRAME`, which `engine.frame()`
   has already incremented (N). Same image, one 4-byte argument apart. `Wyhash`
   itself was checked for target portability on its own (same source, native
   `-O ReleaseFast` vs wasm32 `-O ReleaseSmall`: both `0x095908F6D61C6859`), so the
   oracle is sound — the callers disagreed. Fix: a new runner flag
   `--state-hash-abi` that prints exactly what the ABI returns,
   `tt.stateHash(c.rd32(ADDR_FRAME))`, so both tiers evaluate the same function on
   the same state.

**The numbers** (300 frames, no input, no audio pull, seed-independent):

```
micro      native(abi) 0xE85E576F5DEA1BF9  wasm 0xE85E576F5DEA1BF9
diff_core  native(abi) 0x22A545E9BB0E8AA1  wasm 0x22A545E9BB0E8AA1
diff_pool  native(abi) 0x4DB233B9CA9BBA4A  wasm 0x4DB233B9CA9BBA4A
diff_vec4  native(abi) 0xEA3176C1FD675617  wasm 0xEA3176C1FD675617
diff_f64   native(abi) 0x934CC41538EA706F  wasm 0x934CC41538EA706F
delay      native(abi) 0x2D620FF424B1A8D0  wasm 0x2D620FF424B1A8D0
```

and 30 chain samples each (frames 10, 20, … 300): **180 of 180 equal**. The
comparison is the full 64-bit hash — frame counter, the Merkle chain over all
2MB of engine memory, and the three diagnostic scalars — so it covers the VM, the
pools, the f32/f64 paths, the stream bytes and the draw list.

**Teeth.** `node scripts/wasm_diff.mjs <cart> 300 10 --teeth` writes one input
bit on the last frame only. The guest prints that the sabotage landed and the
hash moves: native `0xE85E576F5DEA1BF9` vs sabotaged wasm `0xA46AFB80DFEA79BB`,
which the gate names as `E_WASM_DIFF`.

**What the differential still does not cover**
- The AUTOPILOT. The runner's scripted input (`autopilot(frame)`: thrust, left
  and right pulses, fire bursts) is not replayed in the guest. Both tiers run
  with input 0 here, so input-dependent branching is covered only by the native
  `run_diff` arms. A future slice can replay a recorded movie on both tiers.
- AUDIO decoding. With `--no-audio` on one side and no pull on the other, the
  audio plane stays at its initial zeros on both sides. The decoder's per-frame
  advance (`A_DEC_LEN/A_DEC_POS/A_HALF`) and the WAV bytes are outside the
  differential.
- PIXELS. This is a state gate; the picture gates are the render ones.
- The rest of the `run_diff` corpus (25 further carts and the runtime fixtures)
  is still native-only; six carts are cheap enough for this gate (9 s at 300
  frames × 30 samples).

### The traffic car: the check was missing, the picture was right (Q15)

The open defect was "no pixel check for a traffic car", with an earlier attempt
that sampled a 10x23 box and read the sky. Measured here, in order.

1. **The old "car" clause is not a pixel check at all.** `probeRow`
   (`runtime/src/turbo_boot.zig`) takes a colour and a roughness, re-runs
   `shadeHit` with a FIXED normal (0,0,1) and a FIXED view (0,0,-1) at t=40, and
   compares the result with an f64 twin of the same law. It never reads the
   frame buffer and never uses a row's geometry.
2. **And the row it grabs is not a car.** Leg 2c takes the first `kind == 5` row
   and labels it "car". At frame 0 that row is a TREE TRUNK,
   `ROWPROBE row=car rgba=0x8A5A33FF expected=195,168,126 actual=195,168,127
   worst=1`. Traffic bodies are the cart's seven-colour palette
   (`0xFF8A3D`, `0x4DA8FF`, `0xB78BFF`, `0x57D9A3`, `0xF96BA8`, `0xE8ECF2`,
   `0xFFD23F`) plus a dark chassis — `0x8A5A33` is the trunk colour, so leg 2c
   never measured a car in either sense.
3. **The 126 vs 127 is rounding, not error.** `expected` comes from the f64 twin
   (`expectByte`) and `actual` from the f32 path (`shadeHit` + tone map); one
   code of difference on the red channel of a brown albedo is the f32/f64 gap,
   and the same row's other two channels agree exactly.
4. **The cars are drawn correctly.** The new `--car-probe` records the pixels the
   traffic rows actually won (the Q12 recorder, aimed by `TOK_TRAFFIC` with any
   colour) and re-derives the frame's law for each. Frame 205, seed 7:

```
CARSHAPE items=17 rows=336 per=19 want=0 total=821 of 4096
CAR rows=336 pixels=64 row=220 scr=(53,190) d=29.5 got=183,154,114 want=183,154,114 worst=0 tol=2
```

   17 body instances, 336 triangle rows, and the nearest painted body 29.5 units
   from the eye matches the law within **0 codes**. Frames 165, 185, 245, 265,
   400, 500, 600 and 800 were measured the same way: all worst 0. At frame 1200
   the rows are behind the camera (`E_CAR_NO_PIXELS`), which is why the leg uses
   frame 205.

5. **Teeth.** `--corrupt-car` drops every instance the `is_car` shape test
   accepts, before any arm sees it: 5 `CORRUPT car rows suppressed` lines at
   frame 205, exit 1, `E_CAR_ABSENT: 0 draw-list rows with token 3 at frame 205
   (any colour)`. Leg 2h asserts the landing, the named error and the count.

So: the car was drawn and shaded correctly; the check was wrong twice over (no
pixel read, and a tree trunk under the label "car").

### The coin is a disc, and the row builder makes it (Q14)

Q13 ended with the coin drawn as its 12-triangle plate and the note that a disc
"needs a new asset plus a row-budget decision". Both were measured here.

**The cart cannot carry the disc.** Its own draw call is part of the state
image, so every cart edit moves the pinned seed-7 hash. Measured, 300 frames,
seed 7:

| cart edit | state hash |
|---|---|
| none (HEAD `c2c7873`) | `0x10C40DB5022A35A5` |
| one number (`draw3d(box_110_28_110, 36, ...)` -> `48`) | `0x6BF35AE146349E5C` |
| a `mesh disc_110_28_110` declaration + the draw call | `0x402F778178BA3CE1` |

A 10-vertex / 16-triangle disc OBJ (`disc_110_28_110.obj`, radius 0.55,
thickness 0.28, face on local y) loads and draws through the normal mesh path —
that was measured before this decision — but it cannot be used without moving
the pin. So the row builder makes the disc itself: `writeDiscRows`
(`runtime/src/turbo_boot.zig`) builds an 8-gon lens from the instance's own
AABB (radius = x half extent, half thickness = y half extent) in the coin's own
frame, and `pushTriRow` writes one 64-byte triangle row per face. The cart is
untouched; `web/lila.wasm` and the seed-7 hash are unchanged.

**The triangle count comes from the row budget, not from a guess.**

- Busiest frame in the measured window: **44 coins, frame 1573** (`--coin-max`
  over 2401 frames; frame 1201's 37 is not the max).
- Rows per coin: one per triangle. The disc is 16 triangles, so **16 rows per
  coin** — 44 x 16 = **704** coin rows.
- That frame holds **1747 of `MAX_ROWS` = 4096** rows in total (43%), so the
  rest of the scene is 1043 rows. A 32-triangle disc would be 44 x 32 = 1408
  coin rows (total 2451, 60%): it fits, but 16 triangles already read as round
  at a coin's on-screen size (~11-20 px), and it costs half the rows. A 12-tri
  disc would be a hexagon (13% radius error).
- `MAX_ROWS` is not raised.

**Proof, in gate leg 2g:**

```
COINMAX inst=44 at f=1573
COINSHAPE coins=44 rows=704 per=16 want=16 total=1747 of 4096
COIN rows=704 pixels=64 row=1420 scr=(250,166) d=49.9 got=225,217,149 want=225,217,149 worst=0 tol=2
BUDGET max_coins=44 rows_per_coin=16 coin_rows=704 rest=1043 total_at_44_coins=1747 of 4096
CORRUPT coin box rc=4 (E_COIN_SHAPE: 44 coin rows for 44 coins = 1 rows each, not 16 ...)
CORRUPT coin rc=1 (E_COIN_ABSENT: 0 draw-list rows of the colour 0xFFC93CFF at frame 1201)
```

The pixel is the one the coin's own row won, checked against the frame's own
law (2-code bar, measured 0). The shape check is rows-per-coin: 16 for the disc,
24 for the old 12-triangle plate, 1 for the axis-aligned bound — the count names
the shape. `--coin-box` keeps the colour and forces the old bound arm, so the
check fails by name, and `--corrupt-coin` drops every coin instance and the
`E_COIN_ABSENT` path fires.

**What was tried and rejected, with the numbers.** A single-pixel roundness test
at the old box's corner was measured and does not work here: at frame 1573 the
corner point (world (3.31, -1.77, 1.41), screen (470, 251)) reads the road
colour **154,159,169** (red minus blue -15) with the disc AND with the box arm,
because the box arm is an axis-aligned bound whose screen corner does not land
on that world corner. An 8-ray silhouette sweep also failed to separate them
(disc radii 16,11,18,15,18,12,20,14 vs box 14,11,11,11,14,13,13,12: the coin
spins, so the disc's own silhouette is an ellipse). The row count is exact where
those two were not.

### The coin: it does draw, but the frame drew its bounding box (Q13)

Two facts were open: the coin's mesh is an 8-corner box, and seed 7 never draws
the coin. The second is **false**. Measured on
`turbo_rush/turbo_rush_sim.libyte --seed 7`, a 2401-frame run with `--census`
(live entity counts at every 300th frame; the coin is entity 6 in the cart's
declaration order):

```
CENSUS f=0    t6=0    CENSUS f=300  t6=23   CENSUS f=600  t6=45
CENSUS f=900  t6=82   CENSUS f=1200 t6=93   CENSUS f=1500 t6=79
CENSUS f=1800 t6=82   CENSUS f=2100 t6=74   CENSUS f=2400 t6=7
```

1. **Why the 300-frame window showed nothing.** The cart spawns coins from
   frame 0 (`turbo_rush_sim.lila:571`, `:576`, `:589`) at `y = 400 + i * 6`.
   Its own draw gate is `if (c.y > 180) { return; }` (`:680`), so a coin is
   drawn only after it has driven ~500 frames toward the eye. The first coin
   rows appear around frame 500; the draw list holds **696** coin rows at frame
   899 and **888** at frame 1201 (37 coins x 24 rows). So the coin was never
   missing: the window was too short, exactly as for the ramps.
2. **The real defect: the coin was drawn as its bounding box.** The arm
   selector in `buildRows` (`runtime/src/turbo_boot.zig`) named three keys —
   the dash's white (`0xF6F6EF`, `maxe < 0.45`), the ramp's orange
   (`0xFF9F1C`, `maxe < 5.0`) and a car by shape (`is_car`) — and the coin
   (`0xFFC93C`) is in none of them. It fell through to `kind = 2`, one
   axis-aligned box row per coin, so the 12 triangles of
   `box_110_28_110` and the cart's own yaw spin (`ang((t + c.ph) * 41)`,
   `:683`) were never on screen. Measured before the fix at frame 1201:
   `MESH1 ... v_arr=23 v=72 tri=24 arm=2 rows=1 rgba=0xFFC93CFF`.
3. **The fix.** A fourth key: `TOK_COIN` (token 5) for
   `rgba == 0xFFC93CFF and 0.4 < maxe < 1.0` (the size window keeps the
   `0xFFC93CFF` sparks of `draw(pt: Particle)`, `:748`, whose `maxe` is ~0.1,
   out). The coin now takes the triangle path: 24 rows per coin (12 faces, and
   the row writer's doubling — see the known limit below). Frame 1201 holds
   **888** coin rows. The ramp's own numbers did not move
   (`RAMP rows=48 pixels=64 ... worst=0`), and the seed-7 state hash is still
   `0x10C40DB5022A35A5` (the change is in the row builder, not the sim).
4. **Proof, from the row that painted the pixel** (`--coin-probe`, the Q12
   recorder aimed at the coin's colour and its own token):
   `COIN rows=888 pixels=64 row=802 scr=(223,217) d=10.0 got=229,223,185
   want=229,223,185 worst=0 tol=2`. The probe re-derives the frame's law for
   that pixel (ray vs the row's triangle plane, the triangle's own normal, the
   same `shadeHit`, fog, bloom, tone map and transfer) and allows 2 codes.
5. **Teeth.** `--corrupt-coin` drops every coin instance before the rows are
   built: the run prints **37** `CORRUPT coin rows suppressed` lines and exits
   **1** with `E_COIN_ABSENT: 0 draw-list rows of the colour 0xFFC93CFF at
   frame 1201`. Both are asserted in `scripts/test_turbo_rush_mosaic.sh` leg
   **2g** (rows >= 24, worst <= 2, live coins >= 40 at frame 1200, and the
   named failure).

**Still open: the coin is a plate, not a disc.** The cart format does support
cylinder meshes (`cyl_34_84_84`, `cyl_36_90_96`) and a `mesh ... scale N` word,
but those cylinders run along local **x**, while a coin's face must look at the
camera (local **y**), and `draw3d` carries no per-call scale. A disc therefore
needs a new asset (a thin cylinder with its axis on y) plus a row-budget
decision: a 32-triangle disc costs 64 rows per coin against `MAX_ROWS = 4096`,
and up to ~90 coins are alive. Not done here; the coin keeps its 8-corner box.

### The ramps: three causes, one of them a real engine bug (Q12)

The open defect said ramp geometry (colour `0xFF9F1C`) never reaches the draw
list. Measured, in this order, on `turbo_rush/turbo_rush_sim.libyte --seed 7`:

1. **The 300-frame gate has no ramp to draw.** `Ramp` is spawned at exactly one
   place, `turbo_rush/turbo_rush_sim.lila:583`:
   `if (t % 300 == 0 && dist > 250)`. The sim's own `dist` is **114.62 at frame
   300** and **238.04 at frame 600**, so the first ramp is spawned at frame 900.
   Alive ramps per frame, measured: **0** at frames 0, 300 and 600; **1** at
   901; **2** at 1201; **3** at 1801. `draw(r: Ramp)` cannot run before 900.
2. **They do reach the list.** At frame 1801 the draw list holds **48 ramp rows**
   (3 ramps x 16 triangle rows, kind 5, rgba `0xFF9F1C`), and those rows paint
   **64 pixels**. So "never reaches the list" was a measurement of a window that
   had no ramp in it.
3. **The colour was wrong: a real engine bug.** Before the fix, the nearest ramp
   pixel measured **(210,202,188)** — grey — where the frame's own law for the
   ramp's albedo is **(226,208,96)**, **92 codes** apart. The cause:
   `writeTriRows` (`runtime/src/turbo_boot.zig`) packed the face normal with
   `octa_normal.zig`'s codec, which is **two unsigned 0..255 cells**, and shifted
   those bytes into the high halves of the kernel's **snorm16x2** pair.
   `turbo_rush_render.zig`'s `mqOctaDecode` then read 127 as 0.992 and 100 as
   0.781, `|u|+|v| > 1` took the fold branch, and the face normal decoded to
   **(0.272,0.010,-0.962)** instead of the triangle's own **(0,-0.265,0.964)** —
   about 90 deg off, so the ramp shaded with the wrong side of the light.

The fix is in the writer, not the kernel: `writeTriRows` now packs the standard
octa map at 1/32767 (u = x/l1, v = y/l1, fold for z < 0), the exact inverse of
`mqOctaDecode`. Same pixel after the fix: `p3=0xE4730000`, decoded normal
**(0,-0.265,0.964)**, pixel **(226,208,96)** = the law, **worst 0 codes**.

The gate now carries the leg (`test_turbo_rush_mosaic.sh` 2f): a 1880-frame run
prints `RAMP rows=48 pixels=64 ... worst=0 tol=2`, and a `--corrupt-ramp` run
(same seed and frames) must exit 1 with `E_RAMP_ABSENT` and print
`CORRUPT ramp rows suppressed`, so the sabotage is proven to have landed.

### `opt::render`'s per-frame cost, and the cache that was REJECTED (Q11)

The per-frame `opt::render` stage is the analytic plane's build + frame inside
`engine.frame()` (`lila_mosaic.buildFromDrawq` + `frameFromDrawq`, or the T4
`frameFromSoa`). It is instrumented behind `--profile` (`opt::render: … ms`,
plus a build split and an input-hash probe); the counters are module state and
never hashed.

Measured on this sandbox (2026-12-14, medians of one run each):

| cart / command | frame | `opt::render` | share | input repeats |
|---|---|---|---|---|
| `turbo_rush_sim.libyte --boot mosaic --seed 7 --frames 300` | 0.544 ms | **0.0001 ms/frame** (0.04 ms total) | 0.02% | 299/300 frames |
| `rf_flood.libyte --frames 120` | 0.053 ms | **0.012 ms/frame** (1.50 ms total) | ~23% | 93/120 frames |

Turbo frames 0 / 150 / 299: 0.0002 / 0.0001 / 0.0002 ms of `opt::render` in a
0.667 / 0.409 / 0.506 ms frame. Flood frames 0 / 60 / 119: 0.0280 (cold) /
0.0118 / 0.0122 ms of `opt::render` in a 0.101 / 0.050 / 0.052 ms frame.

**No incremental cache was added, and that is the result.** Reasons, all
measured: (1) on the heavy demo only the BUILD can be skipped and it is
**0.002 ms/frame** of the 0.012; the frame part (0.010 ms/frame) writes the
rows the host reads and cannot be skipped safely; (2) hashing the exact input
(every drawq row's bytes) costs **0.0029 ms/frame** — more than the build it
would skip, so the cache would be slower than the work it removes; (3) on
turbo `opt::render` is 0.0001 ms/frame, so nothing is left to win. The
existing temporal tile cache in the display tail (`present.zig`, T1) already
handles repeated output; this stage is not the bottleneck.

The measurement is repeatable with the command in the table plus `--profile
--timings`: the profile prints `opt::render: … ms`, `opt::render build: …
ms`, and `input hash: … ms, same-as-previous N/M frames`.

Separate from the flat solids list: the host-side spatial scan used by
`OP_SPATSCAN` (`runtime/src/spatial.zig:209` `runScan`, `:561`
`runScanMerged`) and the standalone grid (`runtime/src/spatial_grid.zig:28`).

---

## 9. Hosts and the ABI

| Host | File | What it is |
|---|---|---|
| Native runner | `runtime/src/runner.zig` | The gate host. Flags, movie record/replay, snapshots, SRAM, `--ppm`, `--probe`, `--dream`, `--aot`. |
| wasm | `runtime/src/wasm.zig` | The same engine as a `wasm32-freestanding` module. Exports `lila_init` `:59`, `lila_frame` `:80`, `lila_version` `:84`, pointer and address getters. |
| C ABI | `runtime/src/lila_c.zig` | `liblila_c`: `lila_init` `:220`, `lila_frame` `:252`, `lila_state_hash` `:282`, snapshots, overlays, stream and draw-list access. |
| Unity / Unreal / plain C | `hosting/` | `include/lila.h` is the contract. `hosting/examples/c_host/` is the reference host with `verify.sh`. |

The runner includes `lila_c.zig` in a comptime block (`runner.zig:52`) so an
AOT object's leaf symbols resolve inside the game binary.

---

## 10. Gates

Run them from the repository root. Prerequisites:

- `L` = `compiler/target/release/lilac` — build once with
  `cd compiler && cargo build --release`.
- `R` = `runtime/runner` — committed, or build with
  `ZIG=$HOME/.local/zig/zig scripts/build_engine.sh`.
- `Z` = Zig 0.16 (`ZIG=/path/to/zig` if it is not on `PATH`).
- `P` = `python3`.

| Gate | Command | What it proves | Needs |
|---|---|---|---|
| Anim | `scripts/test_anim.sh` | One curve returns its keyed values (0, 52, 80) and two tracks on one entity stay independent. | L R P |
| Auto render | `scripts/test_auto_render.sh` | A cart with `drawq` and no `render` block builds as wire v18, the notice and the glow warning print once each, and `lilac render` writes the three artifacts. | L |
| Float rules | `scripts/test_fp_rules.sh` | Source audit: no `@setFloatMode`, no `@mulAdd`, no MXCSR write, no fast-math define, `canonF32` present. | grep |
| TS frontend | `scripts/test_front_ts.sh`, `scripts/test_front_fuzz.sh` | All 9 `demo/front/*.ts` build, the `atan2` wiring holds, 10 rejections stay loud, 1 warning is checked. The fuzz gate pins a 200-file corpus (seed 20261214) to its recorded result, checks the six named fixtures (`demo/fuzz/cases/`), and fails by name on a flipped expectation. | L P |
| Layout | `scripts/test_layout.sh` | `zig test runtime/src/test_layout.zig` — the layout table suite. | Z |
| Platformer | `scripts/test_move_slide.sh` | Walls, corner, no tunnelling, 45° slope walk, steep stop, ceiling, three rays, gravity frames, thin floor, area enter/leave, and no directive cell aliasing. | L R P |
| Scene draw | `scripts/test_scene_draw.sh` | Sprite, text and number draws all use the child's world position (frame 33, x = 22656). | L R P |
| Scene tree | `scripts/test_scene_tree.sh` | child world = parent world + local, for 2 children, 3 parented spawns in a row, and a 3-level chain. | L R P |
| Spatial grid | `scripts/test_spatial_grid.sh` | Grid determinism, border cases, 1000 brute-force cases, a 50k rebuild. | Z |
| 3D physics (A1/A2) | `scripts/test_phys3d.sh` | The 3D collision world: 12 Zig tests (hard cases, overflow, determinism, AABBs, 2,500 f64 random cases), the fixed-world probe checksum, the `--phys-probe` flag, and the A2 cart leg (interpreter vs AOT C bit-identical SRAM/drawq, exact hit ids/distances/normals/AABBs, ray miss, capacity refusal, bad-arg status, corruption teeth). | Z R P |
| 3D bodies (A3) | `scripts/test_phys3d_bodies.sh` | Dynamic bodies: pinned rest heights/positions, grounded flags, final/wall contact counts, wall bounce vx, first-bounce apex; interpreter, AOT C and LLVM byte-identical SRAM/drawq; `--phys-body-cap 3` refusal; restitution/sweep corruption teeth land before rejection. | Z R P |
| 3D spin/manifolds (A4a) | `scripts/test_phys3d_spin.sh` | Contact manifolds + rotational sequential impulse solver: pinned tipping box rotor/up axis/rest position, head-on reversal, rolling sphere spin/travel, three-box stack height, solver/API pins; determinism; interpreter/AOT C/LLVM byte-identical SRAM/drawq; `--corrupt-phys-manifold` and `--corrupt-phys-warmstart` teeth land before rejection. | Z R P |
| 3D capsule manifolds (A4b) | `scripts/test_phys3d_capsules.sh` | Capsule–capsule multi-point manifold + 5 degenerate-case Zig tests: pinned crossed/flat/tipping capsule rest positions, rotors, rest height, grounded flags and 5 contact points; no-jitter frame-300 snapshot; determinism; interpreter/AOT C/LLVM byte-identical SRAM/drawq; `--corrupt-phys-capsule-normal` and `--corrupt-phys-capsule-order` teeth land before rejection. | Z R P |
| 3D car (A5) | `scripts/test_phys3d_car.sh` | Driveable car in a box world: chassis + four sphere wheels, ray suspension, rear torque drive, front yaw steering, scripted ramp/step/turn/brake; pinned five chassis positions, knocked-over 6, speed120 7.652, min/max chassis y, six boxes moved, no body in wall; determinism; interpreter/AOT C/LLVM byte-identical SRAM/drawq; suspension and throttle teeth land before rejection. | Z R P |
| Capsule rolling damping (S2) | `scripts/test_phys3d_capsule_roll.sh` | `CAPSULE_ROLL_DAMPING = 8.0` /s applied to capsule-capsule contact bodies: w0=4.000 rad/s -> |w|=0.00003 at frame 180, stop frame 36; interpreter/AOT C/LLVM byte-identical; `--corrupt-phys-capsule-roll` lands, `|w|=4.00609`, stop=0 and is rejected. New unit suite `test_physics.zig`. | Z R P |
| Wheel visual link (S2) | `scripts/test_phys3d_wheels.sh` | `demo/phys3d.lila` `carstep()` links wheel spin to ray contact + chassis forward speed (`spin += (fwd/0.35)*dt`) and front steering angle; frame 10 spin 0.0967 rad (all 4 = dist/0.35), steer 0.350 rad; frame 40 spin 2.9612 rad, steer 0; sabotage zeroes spin, lands and is rejected; interpreter/AOT C/LLVM byte-identical. | Z R P |
| Runtime unit suites (S2) | `scripts/build_engine.sh --test` | Restored suite list: 33 suites, 261 tests, exit 0; covers physics (`test_physics`, `test_phys3d*`), layout carve (`test_layout_carve`, `test_out_arena`, `test_sim_dynamic`), textures (`test_textures`), strings (`test_strings`), audio (`test_audio`, `test_audio_mixer`, `test_audio_spatial`) and shadows (`test_shadows`). Wasm inline tests stay out (retired fixture); `test_wasm_diff.sh` covers the wasm tier. | Z |
| State | `scripts/test_state_gate.sh` | 90 sampled state hashes (3 carts × 300 frames) and 9 snapshot hashes match the goldens. `--bless` rewrites them. | L R P |
| UI layout | `scripts/test_ui_layout.sh` | vbox/hbox stacking, named anchors, bar fill pixels, the PPM shows sprites, bars and children, a bad anchor is rejected. | L R P |

Build-level gates, and where they stop in this tree:

- `scripts/render_gate.sh` — spec to generated renderer. Stops at step 4:
  `runtime/src/test_render_gen.zig` is absent.
- `scripts/run_diff.sh` — AOT vs interpreter bit-identity. Stops because
  `aot_all.zig` is absent.
- `scripts/verify.sh` — the full matrix. Expects 38 engine suites
  (`scripts/verify.sh:66`); this tree carries 4. It cannot pass here.
- `scripts/build_game.sh <cart>` — whole-game AOT. Needs `L`, `Z`, `cc`.
- `scripts/render_demo_e2e.sh`, `scripts/run_showcase.sh` — demo-level.

---

## 11. Build and the CLI

### Toolchains

Rust (stable) and Zig 0.16. `cc` for the AOT game build. `python3` for the
gates.

```sh
cd compiler && cargo build --release                  # -> compiler/target/release/lilac
ZIG=$HOME/.local/zig/zig scripts/build_engine.sh      # -> web/lila.wasm + runtime/runner
```

`scripts/build_engine.sh` writes `runtime/src/engine_config.zig` from a
profile, builds, then restores the committed file. Profiles: `default`
(2 MB), `big` (8 MB), `huge` (24 MB), `cinematic`; `key=value` overrides any
knob in `scripts/engine_profiles.sh:15`. The script ends non-zero at its map
step (see rough edges).

### Compiler doors

Every line below was run.

| Command | What it does |
|---|---|
| `lilac build game.lila` | Compile to `game.libyte`. Also accepts `.ts` and `.cs`. |
| `lilac build game.lila -o out.libyte` | Choose the output path. |
| `lilac build game.lila --emit-bridges dir` | Also write `LilaInterop.h` and `LilaInterop.cs`. |
| `lilac build game.lila --embed-asset blob.bin` | Embed bytes in the asset trailer. |
| `lilac build game.lila --emit-zig-opt m.zig` | Write the SoA manifest. |
| `lilac front game.ts --emit-lila out.lila` | Validate the host subset and write the lowered LILA. |
| `lilac render game.lila -o outdir` | Synthesize `generated_renderer.zig`, `.wgsl`, `render_manifest.json`. |
| `lilac disasm game.libyte` | Print the cartridge. |
| `lilac debug-json game.lila` | Print the editor debug-info JSON. Fails on carts with `include` (see rough edges). |
| `lilac watch game.lila` | Rebuild on change. |
| `lilac aot game.lila -o outdir` | Emit `lila_aot.h`, `lila_aot.c`, `game.libyte`. |
| `lilac aot-llvm game.lila -o outdir` | Emit `lila_aot.ll` and `game.libyte`. |
| `lilac shader game.lila -o outdir` | Emit and naga-validate the WGSL tracer. `demo/demo19.lila` has the one `sdf` block. |
| `lilac wavfit sound.wav` | Fit one WAV and print the program. A silent WAV prints peak 0 and rms 0 and exits 0. |
| `lilac forge game.lila --assets a.lilaforge --corpus dir --card desktop -o out` | Whole-game asset optimizer. |
| `lilac dreamtrace game.libyte map.dreammap` | Report branch evidence from self-play. |

`lilac` with no verb prints the usage line (`compiler/src/main.rs:118`
`main`, dispatch from `:124`).

### Runner doors

`runtime/runner <cart> [flags]`. Flags, from `runtime/src/runner.zig:259`:

```sh
runtime/runner game.libyte --frames 3                  # run 3 frames
runtime/runner game.libyte --frames 3 --ppm shot.ppm   # write the last frame as P6
runtime/runner game.libyte --frames 1 --probe          # print the gate probe lines
runtime/runner --phys-probe                           # A1: the fixed 3D collision world probe
runtime/runner game.libyte --record movie.lir          # record inputs and the hash chain
runtime/runner game.libyte --replay movie.lir          # replay and verify
runtime/runner game.libyte --snapshot s.bin@100 --load s.bin
runtime/runner game.libyte --sram save.bin
```

Other flags: `--rewind N`, `--patch file@N`, `--dump-drawq file`,
`--replay-z file`, `--tables file`, `--mine file`, `--mine-out file`,
`--dream spec`, `--profile`, `--threads N`, `--zbuffer/--no-zbuffer`,
`--light3d/--no-light3d`, `--fog3d/--no-fog3d`,
`--preset cinematic|retro`, `--aot`, `--decode-unfused`, `--noauto`.

### Render a picture

The picture comes from the analytic plane, so the cart must use `drawq`.
`demo/auto_render.lila` does.

```sh
cd lila_engine
./compiler/target/release/lilac build demo/auto_render.lila -o /tmp/ar.libyte
cd /tmp && /path/to/lila_engine/runtime/runner ar.libyte --frames 3 --ppm shot.ppm
# prints: presented 96x64 frame -> shot.ppm (18445B, the v85 tail)
```

The runner also writes `game.wav` in the working directory on every run.

### Run a gate

```sh
cd lila_engine
ZIG=$HOME/.local/zig/zig scripts/test_move_slide.sh
```

---

## 12. Start here if you want to change X

| Task | Files to touch |
|---|---|
| Add or change an opcode | `spec/render_spec.toml`, then `cargo build` in `compiler/` (regenerates `compiler/src/gen_opcodes.rs`), then the emit arm in `compiler/src/codegen.rs` and the dispatch arm in `runtime/src/vm.zig`. Add the AOT arm in `compiler/src/opt/cbackend.rs` when the tier needs it. |
| Change a language statement | `compiler/src/lexer.rs`, `compiler/src/parser.rs`, `compiler/src/ast.rs` (`Stmt` `:509`), `compiler/src/checker/stmt.rs`, `compiler/src/codegen.rs`. |
| Add a `spawn` directive | `compiler/src/parser.rs:2713` (the init list), `compiler/src/codegen.rs:646` (the directive-to-cell table), the cell in `runtime/src/core.zig`, and the pass that reads it in `runtime/src/engine.zig`. |
| Change the frame order or a gameplay pass | `runtime/src/engine.zig:86` `frame()`, plus `moveAndSlide` `:803`, `areaPass` `:1052`, `sceneWorldPass` `:1015`, `uiLayoutPass` `:1182`. |
| Change the renderer | `runtime/src/render.zig` (stream), `runtime/src/drawlist.zig` (instances), `runtime/src/drawq_plane.zig` (rows), `runtime/src/mosaic.zig` (prim math), `runtime/src/lila_mosaic.zig` (bridge), `runtime/src/present.zig` (pixels). |
| Change memory layout | `runtime/src/engine_config.zig` (knobs), `runtime/src/core.zig` (bases), then `runtime/src/layout.zig` `legacyDefault` — its comptime pin catches drift. Run `scripts/test_state_gate.sh`; a moved hashed byte fails it. |
| Change the cartridge format | `compiler/src/libyte.rs` and `runtime/src/loader.zig` together, then `lilac disasm` a demo and run `scripts/test_state_gate.sh`. |

---

## 13. Dependency diagram

Calls flow downward. A file calls the files below it.

```mermaid
graph TD
    LILA[game.lila] --> LEX[compiler/src/lexer.rs]
    TS[game.ts / game.cs] --> FRONT[compiler/src/front/mod.rs]
    FRONT --> HOSTPARSE[front/host_parse.rs]
    HOSTPARSE --> LAWS[front/laws.rs]
    LAWS --> MANGLE[front/mangle.rs]
    LAWS --> LOWER[front/lower.rs]
    LOWER --> INC[compiler/src/include.rs]
    LEX --> PARSE[compiler/src/parser.rs]
    INC --> PARSE
    PARSE --> SYNTH[synth.rs / states.rs / gameplay.rs / scope.rs]
    SYNTH --> CHECK[compiler/src/checker/mod.rs]
    CHECK --> OPT[compiler/src/opt/*]
    OPT --> CG[compiler/src/codegen.rs]
    CG --> LIBYTE[compiler/src/libyte.rs]
    LIBYTE --> HUFF[compiler/src/huffman.rs]
    LIBYTE --> CART[(game.libyte)]
    CART --> LOADER[runtime/src/loader.zig]
    LOADER --> CORE[runtime/src/core.zig]
    LOADER --> LAYOUT[runtime/src/layout.zig]
    ENGINE[runtime/src/engine.zig] --> VM[runtime/src/vm.zig]
    VM --> ENTITY[runtime/src/entity.zig]
    VM --> CORE
    VM --> VM21[vm21.zig / vm22.zig]
    ENGINE --> RENDER[runtime/src/render.zig]
    ENGINE --> DRAWQ[runtime/src/drawq_plane.zig]
    DRAWQ --> LMOSAIC[runtime/src/lila_mosaic.zig]
    RENDER --> DRAWQ
    LMOSAIC --> MOSAIC[runtime/src/mosaic.zig]
    RUNNER[runtime/src/runner.zig] --> ENGINE
    RUNNER --> LMOSAIC
    RUNNER --> PRESENT[runtime/src/present.zig]
    LMOSAIC --> PRESENT
    PRESENT --> PPM[runner.zig --ppm P6 writer]
    WASM[runtime/src/wasm.zig] --> ENGINE
    ABI[runtime/src/lila_c.zig] --> ENGINE
    ABI --> LMOSAIC
```

The same path as text, source file to pixels:

```
game.lila
  -> lexer.rs -> parser.rs -> ast.rs
  -> scope.rs, synth.rs, states.rs, gameplay.rs      (sugar, pre-check)
  -> checker/mod.rs
  -> opt/*.rs
  -> codegen.rs
  -> libyte.rs + huffman.rs
  -> game.libyte
  -> loader.zig
  -> core.zig            (the flat memory image)
  -> engine.zig frame()
       -> vm.zig dispatch -> entity.zig field load/store
       -> render.zig -> drawlist.zig         (14 B stream, 20 B instances)
       -> drawq_plane.zig                    (24 B analytic rows)
       -> lila_mosaic.zig -> mosaic.zig      (closed-form hits)
       -> present.zig                        (tone map, shadows, glow)
  -> runner.zig --ppm                        (P6 file)
     or a GPU host reading the stream / mosaic ABI
```

---

## 14. Rough edges

Recorded, not fixed. Each line names the file and the reason.

1. FIXED (v93 slice 1). `runtime/src/map_print.zig` exists again and prints
   the map from `layout.zig`; `scripts/build_engine.sh` exits 0. The build
   still rewrites the tracked `runtime/runner` and `web/lila.wasm`, so a
   build dirties git — unchanged, and intended.
2. FIXED (v93 slice 1). `runtime/src/engine_config.zig` is regenerated from
   the real `default` profile (2 MB, `MAX_INSTR` 8192). A plain
   `zig build-exe src/runner.zig` now matches both goldens with no override,
   and `scripts/test_state_gate.sh` keeps its mem_mb=2 fallback.
3. FIXED (v93 slice 1). The stale "nothing consumes this table" comment in
   `runtime/src/layout.zig` now says what is true: every entity/arrays/
   globals/audio/pools access goes through `addr()`/`len()`.
4. Only four runtime suites exist (`test_state.zig`, `test_layout.zig`,
   `test_spatial_grid.zig`, `test_ffast_ops.zig`). `scripts/verify.sh:66`
   expects 38, `scripts/render_gate.sh` needs `src/test_render_gen.zig` and
   `scripts/run_diff.sh` needs `aot_all.zig`; both files are absent, so those
   gates stop.
5. FIXED (v93 slice 1). `ERR_LIMIT_POOLS` is now `-29`; `ERR_LIMIT_LOCALES`
   keeps `-25`. A host can tell the two apart.
6. `compiler/src/gen_opcodes.rs:164` defines `OP_SIGNAL = 0x7E`, but
   `spec/render_spec.toml:836` marks it reserved and never emitted, there is
   no `OP_SIGNAL` in `runtime/src/core.zig`, and no `vm.zig` arm handles it.
   The constant exists with no handler.
7. `runtime/src/engine.zig` writes three meanings into one field:
   `drawq_overflow_slot` is `-1` for a clean frame, `>= 0` for a real
   overflow slot and `-3` for a bridge error.
8. `runtime/src/runner.zig` writes `game.wav` into the working directory on
   every run, gates included, and has no flag to turn it off (seen: a
   `--frames 2 --ppm` run wrote `game.wav`).
9. `runtime/runner --ppm` on a cart with no analytic plane prints one line
   and writes no file, but exits 0 (seen with `demo/move_slide.lila`). A
   script that checks only the exit code believes it produced a picture.
10. FIXED (f57373a): `lilac debug-json` went through `front::load_source`,
    so a cart with `include` now gives the same JSON as the flat cart.
11. FIXED (this commit): `lilac wavfit game.wav` reported "wav is (near)
    silent" and exited 1. It now measures the file (peak 0, rms 0) and exits
    0. The only WAV in the tree is still that silent `game.wav`, so no
    non-silent sample ships for the verb.
12. `runtime/src/vm.zig:200` drops a value when the stack is full, and the
    `else => {}` arm of `dispatch` (`:2412`) makes an unknown opcode a silent
    no-op. Both hide bugs instead of reporting them.
13. `README.md` gives line counts that no longer match the tree (for example
    `render.zig 290` vs 419, `mosaic.zig 2630` vs 2859).
14. `docs/ENGINE_NOTES.md` documents the source spelling of `size`, `area`
    and `ray` but not that the parser splits each into two or five cells
    (`compiler/src/parser.rs:2722`, `:2727`, `:2732`), nor that an area
    callback cannot tell entity types apart (one shared latch).

15. FIXED (Q12): a triangle row's face normal was packed with the 8-bit
    cell codec and read back as snorm16, so every mesh row shaded with a
    normal about 90 deg off (the ramp rendered grey, 210,202,188, where its
    law says 226,208,96). `writeTriRows` now writes the kernel's own map.
16. The cart spawns its first ramp at frame 900 (`t % 300 == 0 && dist > 250`,
    `turbo_rush_sim.lila:583`), so every 300-frame run has no ramp. The ramp
    leg above is the only check that covers it.
17. CLOSED (Q14): the coin is a DISC — 16 triangles (an 8-gon lens, face on
    local y), generated by the row builder from the instance's own AABB because
    a cart-side mesh moves the pinned hash (measured). 16 rows per coin; the
    busiest frame (44 coins, f=1573) holds 1747 of 4096 rows. See the Q14
    section for the budget and the two pixel tests that were rejected.
18. CLOSED (Q14): `meshProbe` only sees rows with `token >= TOK_INST` (the
    dash), so the ramp (`TOK_RAMP`) and the coin (`TOK_COIN`) are measured by
    the generalised `rampProbe` under their own colours and tokens. Both have a
    leg now (2f, 2g). A future object added with a small token still needs its
    own leg or it will be invisible to both probes.
19. CLOSED (Q15): the "car" clause of leg 2c never measured a car — it re-ran
    the shading law with a fixed normal and compared it with its f64 twin, and
    the row it took (first kind 5) was a tree trunk, `0x8A5A33`. Traffic bodies
    are the seven-colour palette and are now measured by their own rows and
    pixels in leg 2h (336 rows, worst 0 at frame 205), with `--corrupt-car` as
    the teeth.

## Q19b — the kernel's shadow (landed)

Status: landed. The kernel computes a per-lane shadow visibility that both twins
agree on, the two teeth arms fire, and the 18 gates are green.
The RECIPE and the ORDERING are fixed: the disc is built inside case 0's own
iteration and case 0 is re-run with the map on, so all 96 base cases see the
same map the harness sees. Measured after that fix:

    WGSL modern diff=0 words=5824 worst=0        (RG10 green, 104 x 56)
    SHADOW cases=8 hit=8 both=8 vis0_lanes=16
    MAP texels=19 hit=(1.0033697e0,-1.15358405e-1,3e0) depth=2.4e0

The working probe and gate edits, with the ordering fix, are saved in
`build/q19b/probe_q19b.zig` and `build/q19b/gate_q19b.sh`.

What was measured, in this order:

    BOX cx=5e-1 cy=-2.5e-1 cz=4e0 r=1.767767e0
    BOXL lane=5 t=8.673641e0 dir=(1.1568034e-1,-1.3299882e-2,3.458755e-1)
    BOXL lane=0,1,2,3,4,6,7 t=-3e38          (the miss sentinel)
    MAP texels=19 hit=(1.0033697e0,-1.15358405e-1,3e0) u=3.6013477e1 v=3.1538567e1 depth=2.4e0
    SHADOWCASE ci=96..103 vis0=2 vis1=3      (3 lanes read a partial PCF value)
    SHADOW cases=8 hit=8 both=8 vis0_lanes=16

Reading: the template box row sits at (0.5, -0.25, 4.0) with r 1.7678, and only
lane 5 of case 0 hits it (t = 8.673641). A caster disc on that hit (19 texels)
puts 2 lanes in shadow and 3 in light in all eight cases; the other 3 lanes read
0.25/0.5/0.75 because the 4-tap PCF averages. The map is real and the shadow
fires — Q19a's "no case hits a shadow" is now false, deliberately.

The ten-word disagreement is explained and gone: the map was built after the
96-case loop, so cases 0-95 ran with the map off while the harness ran all 104
with it on. The first diff was case=0 lane=5 word=6 zig=1.0 wgsl=0.000000 —
exactly a base-case lane inside the disc. Moving the disc build into case 0's
iteration and re-running case 0 takes RG10 to 0 of 5,824.

### The four bindings of the modern plane

| binding | kind | what it is |
|---|---|---|
| 0 | storage, read | `cases` — 64 u32 a case: row 0..19, camera 16..19, dirs 20..44, lane pixels 44..60 |
| 1 | storage, read write | `outs` — 56 u32 a case: 7 words x 8 lanes |
| 2 | uniform | `params` — `vec4<u32>`, `.x` is the case count |
| 3 | storage, read | `shmap` — 4096 depth words then 16 frustum words |

### The 7th lane word and the params layout

A lane is `t | token | nx | ny | nz | colour | vis`. `vis` is the 4-tap PCF
result of the same law as the CPU plane's `shadeHit`: the map stores a depth on
the light axis, `pd = p.axis - bias` (bias 0.08) and a tap is lit when
`pd <= d`; `vis = taps/4` (0.0, 0.25, 0.5, 0.75 or 1.0). The 16 frustum words
are `min_u, min_v, scale, on` then `axis(3), u(3), v(3), bias, texel, pad`.
The Zig twin reads the same bytes through `gen.setShadow`; the harness binds
`build/opt_modern/shadow.bin` as binding 3, so both sides read one map.

### Teeth

Two arms, each asserting its own sabotage line first: break the WGSL compare
(`if (pd <= d) {` at line 586 of the generated WGSL) and the parity reads
`diff=50` while `zig.bin` stays byte-identical; break the Zig compare
(`if (pd <= d) lit += 1;` at line 2247 of the fixture) and the parity reads
`diff=50` while `wgsl.bin` stays byte-identical. A `<=` to `<` break is NOT a
usable tooth here: it only differs on an exact tie, which this corpus never
produces (measured: `diff=0`). The tooth adds 1.0 to the compare instead.

### Not covered

The kernel does not paint turbo_rush yet — `shadeHit` still does, so the kernel
cost is **not measurable** and the CPU figure stays 0.446 ms/frame from Q18.
Switching turbo_rush to read `vis` from the kernel is the next gap, not done
here. Also not covered: soft shadows (4 taps give five levels, no penumbra), GI,
glyph shadows, the kernel's frustum fitting per frame, and any caster wider than
the map's single disc. Q19a's state — map bound, `on = 0`, RG10 0/5,376 — is what the tree
holds today.

### Q20: the shadow now samples the surface

The light term used to shade `view*dist` — camera-relative — while the shadow map
is built in world space from the rows' own centres. So the shadow lookup landed
8.42 units away from the surface of the pixel being painted, at frame 299 of
turbo_rush. Q18's shadow numbers were about that wrong point: `(509,219)` is a
lit road pixel, and its "64 codes darker" was the offset finding another caster,
not a shadow on that road. `shadeHit` now samples `cam + view*dist`, the same
point the kernel's `cam + dir*t` gives, and the probe prints that world point.
The pinned pixel is `(208,237)` at frame 299: 114,122,137 with the flag on
against 141,149,165 with it off, 27 codes.

### Q20b: which path paints turbo_rush, and why there are two maps

The shadow that paints turbo_rush now comes from the kernel. turbo_rush uploads
its own 64x64 map each frame (`buildKernelShadow`) and reads the kernel's 7th
lane word for the row that wins the depth test; `shadeHit` uses that word. The
CPU's 256x256 map is still there for `--probe-pixel` and the scan, because those
must answer without the kernel.

There are two maps because the kernel's is 64x64 in its own layout and the CPU's
is 256x256 fitted over every caster. They do not agree exactly, and that is
measured, not assumed: at 1.016 units a texel a 0.5-unit planter is thinner than
a texel, so the kernel's 4-tap PCF averages it with lit taps. Frame 299, seed 7:
`(208,237)` is 12 codes darker through the kernel and 27 through the CPU, and
12,077 pixels differ from the flag-off frame against the CPU's 14,312.

A 64x64 map fitted over every caster was tried and rejected: the casters span
202 units, so a texel was 3.22 units, only 19 of 4,096 texels held a caster, and
`(208,237)` came back lit. The committed fit is a 64-unit box around the camera.
A 256x256 kernel map at the same box (0.25 units a texel) is the next step; it
needs the kernel's hard-coded 64 removed from both emitters and the fixtures
regrown.

### Q21b: the kernel's map is 256x256

`MQ_SHADOW_N` is 256 and the map is 65,536 depth words plus 16 frustum words
over the 64-unit box around the camera. A texel is **0.251 units**, 1,008 of
65,536 texels hold a caster at frame 299, `(208,237)` is **27 codes** darker —
the same number the CPU's map gives — and 9,789 pixels differ from the flag-off
frame. That is fewer than the 64 map's 12,077: a finer texel stops the 4-tap PCF
spilling a shadow past its own edge, so shadows are narrower and still full
strength at the centre.

The shader carries its own copy of the width in two places — `let sb = 256u *
256u;` for the frustum base and the PCF's `256`/`256u` — because a WGSL format
string cannot read `MQ_SHADOW_N`. Both sit next to a `Q21a` comment, and RG10 0
of 5,824 fails if either drifts, which it did once: with the width changed and
`sb` not, the shader read its frustum words out of the middle of the depth map
and returned lit every time, while the Zig twin was right.

### R1 — a render bench, and the row cull it paid for

**The tool.** `runner --bench-render` composes EVERY frame (a picture run draws
three) and times six stages with `eng.nowNs()` — one `clock_gettime(MONOTONIC)`
pair each, the same clock `--timings` uses. `scripts/render_bench.sh` runs it
`RUNS` times (default 3) and prints min / median / max of each stage's ms/frame.
The stages, and what each one owns:

| stage | owns | does not own |
|---|---|---|
| `rows` | `buildRows()`: the instance pass, the triangle packing, the HUD rows | the per-row screen boxes (they are in `total`) |
| `rows_mesh` | of which: `writeTriRows`/`writeDiscRows` | — |
| `rows_hud` | `buildHudRows()` | — |
| `shadow` | `buildShadowMap` + `buildKernelShadow` (only with `--shadows`) | the PCF taps, which are inside `kernel` |
| `kernel` | one 8-pixel lane group's row loop: `gen.mqKernel8` a row, the winner pick, the cull test | the lane pass |
| `shade` | that group's lane pass: bloom, `shadeHit`, fog, tone map, transfer | — |
| `total` | one pair around `renderFrame` | — |

Bloom and the tone map cannot be clocked apart from `shadeHit` without a pair a
LANE (12.3M a frame), so they stay inside `shade`; the tool says so instead of
inventing a split. Every stage number includes its own clock pair, and the
measured cost of one pair is printed (`clock_pair_ns`, 116–166 ns here), so a
reader can subtract it. The bench writes no PPM and no hashed byte: the state
hash is `0x10C40DB5022A35A5` with every frame composed.

**The table** (turbo_rush, seed 7, 300 frames, ms/frame; before = one run at
`d933e81`, after = median of 3 runs):

| stage | before, shadow off | after, shadow off | before, shadow on | after, shadow on |
|---|---|---|---|---|
| rows | 0.0443 | 0.0395 | 0.0371 | 0.0367 |
| rows_mesh | 0.0226 | 0.0212 | 0.0221 | 0.0193 |
| rows_hud | 0.0026 | 0.0034 | 0.0025 | 0.0027 |
| shadow | 0.0000 | 0.0000 | 0.2015 | 0.1980 |
| kernel | **1330.44** | **291.14** | **1359.05** | **265.59** |
| shade | 17.75 | 20.80 | 17.68 | 17.87 |
| total | **1355.92** | **320.74** | **1384.68** | **291.28** |

The kernel is 98% of the frame, so it is the only stage worth attacking. The
`shade` stage did not improve (17.75 → 20.80 ms/frame, min 20.29 over 3 runs):
the cull does not touch it, and the before figure is a single run.

**The change.** The paint loop called `gen.mqKernel8` for every row in every
8-pixel lane group, and the kernel has no cull of its own — 18,034,148 full
eight-lane solves a frame. `buildRowScreen` now decides each row's visibility
once a frame, and the row loop skips the rows that cannot paint:

1. a triangle row with `r = max(|e1|,|e2|) = 0` has all three vertices
   coincident, so `det = e1 . (dir x e2) = 0` and `mqArmMesh`'s `det != 0` test
   can never pass (300 rows a frame);
2. a bound whose deepest point `fz + rb` is behind the eye cannot be hit: every
   lane ray is `(fwd + right*u + up*v)` normalized, so `dot(dir, fwd) = 1/len >
   0` and a hit at `t > 0` has positive depth (374 rows a frame);
3. the row's screen box, computed exactly in the renderer's own ray coordinates:
   for a point `centre + w` with `|w| <= rb`, `u = (rx + wr)/(fz + wf)`, so the
   interval is the min/max over all four combinations of `rx ± rb` over
   `fz ± rb` (not the two corners — that inverts the interval for any row whose
   centre sits off to one side).

The bound is read from the numbers the arm solves with, not from the stored `r`:
a sphere's is `1/sqrt(p0)`, a capsule's `max(|p0|,|p1|) + r`, a triangle's `r`
(`max(|e1|,|e2|)` around `v0`), and a box's is
`sqrt((1/p0)^2 + (1/p1)^2 + (1/p2)^2)` — because `mqArmBox`'s slab test is
`|local * k| <= 1`, so a box's half extent is `1/k`, not `1/sqrt(k)`. The row
builder writes `1/h^2`, so the box the kernel really solves is `h^2` wide: row
55 at frame 150 is a 400x60x1 road slab written as `p = (2.5e-5, 1.12e-3, 4.0)`
and solved as 40,000 x 894 x 0.25. That mismatch is pre-existing and NOT
changed here (fixing it would move the picture); the cull follows the solve.

**Operation count.** Kernel calls a frame: **18,034,148 → 2,347,499** (−87%;
733.8 → 95.6 a lane group). Rows a frame: 736 at frame 0, of which 300 are
degenerate and 374 are behind the eye. The new per-frame cost is one pass over
the rows (736 x ~20 flops and 4 divisions) plus 68 KB of module statics outside
`c.mem`; no byte of a row moved.

**Proof.** PPM frames 0/150/299, shadows off and on: **0 differing pixels** in
6 of 6 frames against the pictures `d933e81` writes. Seed 7 / 300 frames is
`0x10C40DB5022A35A5` with the flag off and on; seed 8 / 60 frames is
`0x6A9E38C601B558F0`. RG10 is 0 of 5,824. The gate's leg 2j is the standing
proof: the same renderer with `--no-cull` (every row kept) must match byte for
byte in both shadow states, and `--corrupt-cull` (every box halved) must move
pixels, or the identity arm is vacuous. Measured: 0 differing pixels in 3 of 3
frames in both shadow states, and 6,621 pixels moved by the teeth.

**Not measured.** The cost of the cull on a scene with different row mixes; the
WASM tier (the bench is native only); the PPM write. The three rules are proven
on turbo_rush's own rows, not on a corpus.

### R2 — the lane loop's invariants, and where the kernel's time really is

`runner --bench-mesh-time` puts one clock pair around every mesh-arm call and
`--bench-skip-mesh` drops the mesh rows from the paint loop. Both are levers:
the picture is wrong with them on. Measured on turbo_rush (seed 7, 300 frames):

| arm | calls a frame | share of the kernel |
|---|---|---|
| box | 2,310,899 | ~210 of 213.8 ms |
| mesh | 34,090 | 5.4 ms (2.5%) |
| sphere | 1,281 | 0.1 ms |
| capsule | 868 | 0.1 ms |
| text | 361 | 0.03 ms |

A mesh call is 180.4 ns with a 121.9 ns clock pair inside it, so ~58 ns of work
for eight lanes. The mesh arm is NOT the heavy one: the box arm is 98% of the
calls. Making the triangle solve cheaper would be worth 2.7 ms of a 239 ms
frame.

What the slice did instead is take every lane-invariant value out of the vector
path, in the emitter: `C` in the sphere arm, the local origin in the capsule and
box arms, `inv_d`/`cos_t`/`inside` in
the cone (`mqFastRsqrt1` is the scalar twin of `mqFastRsqrtFma`, same estimate
and same two Newton steps), the normal's rotor rotation, the thirteen frustum
words (decoded once in `setShadow` into `sh_pre`), the lane store (`inline for`,
so the lanes stay in registers) and the eight rays (`mqKernel8SoA` takes the
vectors the paint loop builds once a group; `mqKernel8` stays as the
transposing wrapper so the probe, the fixtures and RG10 do not move).

The mesh arm's own solve is untouched: a scalar `qvec` hoist there rewrote the
three lines `test_opt_render_modern.sh` greps as proof the arm is the triangle
solve, so it went back byte for byte rather than have its assertion edited.

Kernel 275.22 → 213.76 ms/frame, total 303.21 → 239.01 with zero pixels moved.
Binary `nm` shows `mqKernel8SoA` as its own symbol, so this is not an inlining
coincidence.

### R3 — the box width bug: the row builder wrote the sphere's law

A box row's `p0..p2` are the reciprocals of its HALF extents, and the box arm's
slab test is `|local * k| <= 1` (`boxTraceVec`), so `k = 1/h`. The generated
table builder says the same: `k0 = 1.0 / p.a` for a box, and `prepFrame` reads
`hx = 1.0 / k0` back. The hand-written row builder in `turbo_boot.zig` wrote
`1.0 / (hx * hx)` — the SPHERE's quadratic law, which is right for a sphere
(the sphere arm solves `k*|l|^2 - 1 = 0`) and squares a box: with `k = 1/h^2`
the slab test bounds `|local| <= h^2`, so a 400x60x1 road slab was solved
40,000 x 894 x 0.25 and painted the whole screen.

`turbo_boot.zig:963-965` now writes `1.0 / hx` (and y, z). The four readers
that had encoded the squared convention — `rowRadius`, the row colour probe and
the ROADEXT/ROADPX probe — take `1/p` for a box, which is the same number they
computed before, so their rows, widths and screen points did not move. The R1
cull's box bound now equals the row's own `r`.

This is a deliberate, visible change: 46,617 to 72,785 pixels move a frame, all
of them on a box's footprint (every one has a box as the winner on one side;
measured with `--dbg-rows --dump-rowids`, 0 pixels have no box winner). Hashes
did not move. Kernel calls a frame fell 2,347,499 → 656,778 and the frame
239.01 → 117.58 ms, because the cull can now reject a box that does not cover
the group — it could not while every box was 40,000 wide.

## v1.0 S2 — rolling damping, wheel visuals, runtime suites (2026-12-15)

- Opcode escape: checked `spec/render_spec.toml` (256 `[[opcode]]` blocks,
  255 unique bytes `0x00`..`0xFE`; `0xFE = SHADOW_CASTERS`, `0xFF = FUSE0`).
  No free byte exists, so `OP_EXT` is left out and the spec/compiler/runtime
  opcode tables are unchanged. Old carts and goldens keep identical output.
- Physics: `CAPSULE_ROLL_DAMPING = 8.0` /s angular damping in
  `phys3d.applyCapsuleRollingDamping`, called after the velocity solve for
  capsule-capsule manifolds; `--corrupt-phys-capsule-roll` sabotage and
  `phys_reset()` latch clear. Gate `test_phys3d_capsule_roll.sh` measures
  `w0=4.000` -> `|w|=0.00003` at frame 180, stop frame 36; sabotage
  `|w|=4.00609`, stop 0, rejected. Existing `test_phys3d_capsules.sh` pins
  updated for the damped rest values; no state hash re-record.
- Vehicle visuals: `demo/phys3d.lila` adds a chassis + four wheel bodies and
  `carstep()` (ray suspension contact, forward speed, rear torque, front
  steering) plus four wheel marker rows in `draw()`. Gate
  `test_phys3d_wheels.sh` pins frame 10 `spin=0.0967 rad` (all wheels equal
  `dist/0.35`, `dist=0.0338 m`, `fwd=0.5931 m/s`, `contacts=4`,
  `steer=0.350 rad`) and frame 40 `spin=2.9612 rad`, `dist=1.0364 m`,
  `fwd=3.2679 m/s`, `steer=0`; sabotage zeroes spin, lands and is rejected.
  `test_phys3d.sh` AOT function count updated 3/3 -> 4/4; car carts untouched.
- Unit suites: `scripts/build_engine.sh --test` restored to the existing
  suites (the historical `test_map`..`lila_opt` files no longer exist with
  their subjects) and now runs 33 suites / 261 tests, exit 0. New real
  exact-value suites: `test_physics.zig`, `test_layout_carve.zig`,
  `test_textures.zig`, `test_strings.zig`, `test_audio.zig`,
  `test_shadows.zig`.

## Slice 3d — editor transform gizmo and undo

`runtime/src/ui_controls.zig` adds the gizmo geometry constants, pinhole ray
picking/projection (`cam3` register camera, fov 90, 9.0 px handle tolerance),
ray/plane drag state, and the 64-step undo/redo command stack (selectors
122-143; all in OutArena `.ui`, outside `c.mem`). `runtime/src/wasm.zig` adds
the host exports `lila_ui_gizmo_pointer_down/move/up`, `lila_ui_gizmo_axis`,
`lila_ui_gizmo_active`, `lila_ui_gizmo_origin_x/y/z`, `lila_ui_undo_steps`,
`lila_ui_undo_cursor`, and `lila_ui_transform_hash` (read-only FNV-1a over live
dense entity rows). `demo/editor_kit.lila` draws the selected-node gizmo via
oriented `drawq(#boxes, ...)` rows, applies drags, records inspector edits and
drag completions on one stack, and routes redo before undo so Ctrl+Shift+Z
does not also fire the Ctrl+Z binding. `web/editor_host.js` forwards viewport
pointer events to the Wasm gizmo exports; `demo/editor_kit.lilainput` adds
`gizmo_drag`, `undo`, `redo`, `snap_toggle` (compiler `input_format.rs` now
accepts `mod = "ctrl+shift"`). Math and API are in `docs/EDITOR_GIZMO.md`;
the gate is `scripts/test_editor_gizmo.sh` + `scripts/editor_gizmo_test.mjs`.

## Slice 3c — editor shell as a LILA app

- `demo/editor_kit.lila` is the editor app; `demo/editor_scene.lilascene` is
  the 3-node fixture, `demo/editor_kit.lilainput` holds six named actions and
  `demo/editor_edit.txt` is the native edit list. `web/editor_kit.libyte`
  (5,618 B) is the committed build.
- `runtime/src/ui_controls.zig` adds `K_TREE` (kind 7), selectors 98..121
  (`dom_ui_tree_index/step/set/changed`, editor dirty/save/export, string and
  fixed/int helpers) and editor state in OutArena `.ui` (no `c.mem`).
  `runtime/src/strings.zig` adds the append/copy helpers. `runtime/src/wasm.zig`
  exports `lila_ui_tree_index`, `lila_ui_editor_dirty`,
  `lila_ui_editor_save_seq`, `lila_ui_editor_export_len` and
  `lila_ui_editor_export_ptr`.
- `compiler/src/{scope.rs,checker/expr.rs,lila_ssa.rs,codegen.rs}` registers
  those `dom_ui_*` selectors. `compiler/src/scene_format.rs` adds
  `apply_edit_script`; `compiler/src/main.rs` adds `lilac scene edit`.
- `web/editor_host.js` + `web/editor_app.html` host the app: panel canvas via
  `ui_host.js`, Mosaic viewport via `lila_present_frame`, TOML textarea and
  clipboard copy. Node synthetic-DOM tests live in `scripts/editor_app_test.mjs`;
  the gate is `scripts/test_editor_shell.sh`.
