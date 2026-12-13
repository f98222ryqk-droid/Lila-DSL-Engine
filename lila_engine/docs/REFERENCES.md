# LILA references

One entry per important file: what it does, what it exposes, and who calls
it. Then the opcode table and the cart directive table.

Paths are relative to the repository root (`lila_engine/`). Line numbers are
the definition sites in this tree. "Calls it" means the module imports or
invokes the entry point; it is not an exhaustive link map.

The map of the whole engine is in [ENGINE_MAP.md](ENGINE_MAP.md).

---

## 1. Compiler files (`compiler/src/`)

| File | Role | Public API | Called by |
|---|---|---|---|
| `build.rs` | Generated-code pipeline: reads `spec/render_spec.toml` and stamps six files. | build script (no public API) | Cargo, on every build |
| `lib.rs` | The pipeline library, shared by the CLI and the wasm compiler. | `compile_source` `:452`, `compile_to_libyte` `:333`, `run_opt_passes` `:366`, `print_build_report` `:640`, `drain_parse_errors` `:321`, `fnv1a64`, `BuildReport`, `DebugInfo`, `AotArtifacts`; the wasm exports `lilac_web_compile` `:715` | `main.rs`, `front/mod.rs`, `web/lilac.wasm` |
| `main.rs` | The `lilac` CLI. | `main` `:118`, verbs from `:124` | the user, tests |
| `lexer.rs` | Tokens: `#atoms`, Q24.8 decimals, hex colours. | `Lexer::new` `:49`, `Lexer::tokenize` `:101`, `Tok` | `lib.rs`, `main.rs` (`render`, `forge` verbs) |
| `include.rs` | `include "file.lila"` splicing with a line map. | `Source`, `FileSrc`, `load` `:152` | `lib.rs`, `front/mod.rs` |
| `ast.rs` | The AST. | `Program`, `EntityDecl`, `FnDecl`, `Stmt`, `Expr`, `BodyDecl`, `RenderDecl` | parser, every pass, checker, codegen |
| `parser.rs` | The grammar, including spawn init lists, render/style/world blocks, states. | `Parser::new`, `Parser::parse_program` `:198`, `Parser.errors` | `lib.rs`, `main.rs` |
| `scope.rs` | Namespaces and visibility (v53). | `expand` `:697` | `lib.rs` |
| `synth.rs` | Lowers prefabs (`from`), particles, mixins, meshes, asset refs. | `expand` `:36`, `lower_structs` `:893` | `lib.rs`, `main.rs` (forge verb) |
| `states.rs` | Lowers `state`/`wait`/`->` to a switch plus fields. | `expand` `:33` | `lib.rs` |
| `gameplay.rs` | Lowers `every`, `collide`, `body`, `level` to plain AST. | `expand` `:39` | `lib.rs` |
| `checker/mod.rs` | Types, bounds proofs, budgets, placement, draw rules. | `check` `:713`, `announce_auto_render` `:568`, `Ctx`, `VT`, `FnKind` | `lib.rs` |
| `checker/expr.rs` | Type rules for expressions; directive checks. | expression checker | `checker/mod.rs` |
| `checker/stmt.rs` | Type rules for statements. | statement checker | `checker/mod.rs` |
| `checker/layout.rs` | Field bit layout and row geometry. | layout helpers | `checker/mod.rs` |
| `checker/assets.rs` | Asset declaration checks. | asset checks | `checker/mod.rs` |
| `codegen.rs` | Stack-VM code emission; glob-re-exports `OP_*`. | `gen` `:138`, `Code`, `OpK` | `lib.rs` |
| `libyte.rs` | Cartridge writer and Huffman packer. | `emit` `:300`, `emitted_version` `:78`, `EmitResult` | `lib.rs`, `disasm.rs` |
| `huffman.rs` | Canonical Huffman build and decode. | `build` `:11`, `canonical_codes` `:91`, `reverse_bits` `:112`, `decode_stream` `:124` | `libyte.rs`, `disasm.rs` |
| `disasm.rs` | Cartridge dumper and instruction budget. | `disasm` `:75`, `budget` `:716` | `main.rs` (`disasm`), `lib.rs` (`print_build_report`) |
| `diag.rs` | Error rendering with source line and caret. | `render` `:38`, `render_with_files` `:177` | `main.rs`, `lib.rs` |
| `gen_opcodes.rs` | GENERATED: 224 `OP_*` consts, `sig()`, `opname()`. | `OP_*`, `OpK`, `sig` `:296`, `opname` `:532` | `codegen.rs` (re-export), `disasm.rs`, gates |
| `gen_spec_registry.rs` | GENERATED: render prim kinds, wire bytes, solver routing, limits. | registry types and tables | `opt/render*.rs`, `forge/*`, gates |
| `gen_spec_gates.rs` | GENERATED: differential gate bodies. | test module | `lib.rs` (`#[cfg(test)]`) |
| `mathfn.rs` | Deterministic math lowering. | `collect` `:127`, `expand` `:575` | `checker`, `codegen` |
| `collide_class.rs` | Collide-pair classification and scan fusion. | `classify` `:465`, `pos_free` `:535` | `checker`, `gameplay` |
| `dreamtrace.rs` | Branch evidence report from a `.dreammap`. | `report` | `main.rs` (`dreamtrace`) |
| `opt/mod.rs` | Optimizer report and pass wiring. | `OptReport`, `OptReport::print` | `lib.rs` |
| `opt/tier.rs` | Tier purity fixpoint (Tier-0 = AOT-eligible). | `compute_tier_purity` | `lib.rs` |
| `opt/ranges.rs` | Minimum bit-width narrowing. | `narrow` | `lib.rs` |
| `opt/soa.rs` | Access-density SoA repack plus Zig manifest. | `synthesize` | `lib.rs` |
| `opt/physics.rs` | Collision guards and masks. | `rewrite` | `lib.rs` |
| `opt/select.rs` | Branch elimination to `SEL`. | `rewrite` | `lib.rs` |
| `opt/arena.rs` | Arena synthesis, schedule and parallel-group proof. | `synthesize`, `schedule_proof`, `parallel_groups` | `lib.rs` |
| `opt/fsm.rs` | FSM bit-plane tables. | `expand` | `lib.rs` |
| `opt/audio.rs` | WAV fitting to synth programs; ADPCM path. | `parse_wav`, `fit`, `FittedSfx`, `FittedModel` | `lib.rs`, `main.rs` (`wavfit`, forge) |
| `opt/sdf.rs` | CSG tree simplification. | `rewrite` | render pipeline, `shader` verb |
| `opt/wgsl.rs` | WGSL emission with naga validation. | emit | `main.rs` (`shader`), render emit |
| `opt/render.rs` | The `render` verb: cache, emit, manifest. | `render_verb` `:1242`, `emit_all` `:1223` | `main.rs` |
| `opt/render_analyze.rs` | Reads `render`/`style`/`world` blocks into a spec. | analysis | `opt/render.rs` |
| `opt/render_emit.rs` | Generated-renderer emitter (largest pass). | emit | `opt/render.rs` |
| `opt/render_emit_v2.rs` | Second emitter generation. | emit | `opt/render.rs` |
| `opt/render_synth.rs` | Synthesis helpers for the renderer. | helpers | render emitters |
| `opt/cbackend.rs` | AOT C backend with the vreg pass. | `emit` | `lib.rs` (AOT), `main.rs` (`aot`) |
| `opt/llvm_backend.rs` | AOT LLVM IR backend. | `emit` | `lib.rs` (AOT), `main.rs` (`aot-llvm`) |
| `front/mod.rs` | Many frontends, one IR: the host-language door. | `compile_host_text` `:58`, `compile_host_file` `:65`, `load_source` `:79` | `main.rs` (`build`, `watch`, `render`, `forge`, `front`) |
| `front/ir.rs` | The shared host IR and warning renderer. | `LilaFrontIr`, `HostLang`, `render_warnings` | `front/mod.rs`, every front file |
| `front/host_lex.rs` | Host tokenizer. | host lexer | `front/host_parse.rs` |
| `front/host_parse.rs` | Host AST to IR. | `parse_host` `:465` | `front/mod.rs` |
| `front/laws.rs` | The four mapping laws (state, numbers, collections, systems). | `apply` `:22` | `front/mod.rs` |
| `front/mangle.rs` | Global field mangling on collision. | `assign` `:25` | `front/mod.rs`, laws |
| `front/math_map.rs` | `Math.*` to deterministic LUT intrinsics. | mapping table | `front/host_parse.rs` |
| `front/lower.rs` | IR to spliced `include::Source` with host line map. | `to_source` `:28`, `parse_lowered` `:43` | `front/mod.rs`, `main.rs` |
| `front/emit_lila.rs` | IR to readable LILA text. | `emit` `:19`, `emit_expr` `:220` | `front/mod.rs` (`--emit-lila`) |
| `forge/mod.rs` | FORGE driver: decisions to `forgepack` and manifest. | `run` `:618`, `sha256` `:148`, `parse_mapping` `:271` | `main.rs` (`forge`) |
| `forge/gltf.rs` | glTF/OBJ mesh import. | importer | `forge/mod.rs` |
| `forge/mesh.rs` | Weld, quantize, reorder, meshlets, LOD. | mesh passes | `forge/mod.rs` |
| `forge/texture.rs` | Palette, R8/A8, 565, gradient, SDF, normal bakes. | texture passes | `forge/mod.rs` |
| `forge/img.rs` | Zero-dependency QOI/BMP/PPM decoders. | decoders | `forge/texture.rs` |
| `forge/audio.rs` | ADPCM / raw audio decisions. | audio passes | `forge/mod.rs` |
| `forge/pak.rs` | `.lilapak` writer. | writer | `forge/mod.rs` |
| `forge/pgx.rs` | Sprite to maximal-rectangle quads. | PGX cover | `forge/mod.rs` |
| `forge/tables.rs` | Pure functions to baked tables (TBL). | promotion | `forge/mod.rs` |
| `forge/logic.rs` | Logic-class decisions. | passes | `forge/mod.rs` |
| `forge/corpus.rs` | LIR1 movie corpus mining. | corpus reader | `forge/mod.rs` |
| `forge/wgslpgo.rs` | Shader STEPS measurement. | pass | `forge/mod.rs` |
| `forge/interop.rs` | `LilaInterop.h/.cs` emitter and layout hash. | `emit`, `InteropReport` | `lib.rs` (`--emit-bridges`) |

---

## 2. Runtime files (`runtime/src/`)

| File | Role | Public API | Called by |
|---|---|---|---|
| `core.zig` | Comptime memory map, fixed-point math, trig LUTs, decode cache, fusion table. | `mem`, `MEM_SIZE`, `ADDR_*`, `MAX_*`, `rd32`/`wr32`, `fnKind`/`fnLen`, `DecodedInstr` `:917`, `FUSE0` `:976`, `FUSE_PAIRS` `:986`, `fuseIndex` `:1016`, `decodeCode` `:1030` | every runtime module |
| `engine_config.zig` | Build-profile constants (generated by the build script). | `MEM_MB`, `MAX_TYPES`, `MAX_ENT`, `MAX_VERTS`, `MAX_INSTR`, ... | `core.zig`, `layout.zig` |
| `engine.zig` | Frame orchestration and gameplay passes. | `init` `:52`, `frame` `:86`, `hotSwap` `:636`, `scene_world` `:728`, `buildSolids` `:752`, `moveAndSlide` `:803`, `raycastPass` `:895`, `areaPass` `:951`, `sceneWorldPass` `:1015`, `uiLayoutPass` `:1182`, `ui_px`, `ui_text_px`, `dumpScene`/`dumpSlide`/`dumpRay`/`dumpArea`/`dumpUi` | `runner.zig`, `wasm.zig`, `lila_c.zig` |
| `loader.zig` | `.libyte` reader; transactional load; arms the decode cache. | `load` `:69`, `loadInner` `:114` | `engine.init`, `engine.hotSwap`, tests |
| `vm.zig` | The interpreter. | `State` `:65`, `resetVm` `:174`, `run` `:251`, `runEntity` `:316`, `runValue` `:279`, `call_fn` `:246`, `dispatch` `:714`, `dispatchAt` `:2421`, `evalAnim` `:2449`, `stepFast` `:363`, `step` `:450` | `engine.zig`, AOT bridge |
| `vm21.zig` | v21 opcode bodies: pools, psort. | pool ops, `psort` | `vm.zig` |
| `vm22.zig` | v22 opcode bodies: queues, stacks, array ops, noise, dict iterate. | array/queue/stack ops | `vm.zig` |
| `entity.zig` | Handles (20-bit slot + 12-bit generation), spawn/kill, field access. | `spawn` `:58`, `kill` `:106`, `nextLive` `:138`, `fieldLoad` `:216`, `fieldStore` `:355`, `resolveTf` `:269`, `applyDefaults` `:493` | `engine.zig`, `vm.zig`, `spatial.zig` |
| `layout.zig` | Runtime shape of the map: regions, `SimArena`, `OutArena`, parent cells. | `Region` `:24`, `LayoutTable` `:76`, `legacyDefault` `:101`, `current` `:167`, `ParentIdx` `:173`, `addr` `:194`, `len` `:208`, `installLegacy` `:223`, `SimArena` `:231`, `OutArena` `:269`; comptime pin `:284` | `loader.zig`, `engine.zig`, `vm.zig` |
| `render.zig` | 2D vertex stream and sprite draws. | `streamReset` `:17`, `appendVert` `:26`, `drawSprite` `:110`, `drawText` `:349`, `drawNum` `:373`, `drawNumZ` `:400`, `emitStarfield` `:195`, `StreamBatch` `:67` | `vm.zig`, `engine.zig`, `render3d.zig` |
| `render3d.zig` | 3D model/view/project/cull/clip/emit path. | `draw3d` `:785`, `draw3di` `:1079`, `draw3dit` `:1098`, `quatAA` `:76`, `m4Mul` `:216`, `skin3` `:242` | `vm.zig` |
| `drawlist.zig` | GPU sprite and mesh instances with batches. | `Instance` `:74`, `append` `:158`, `count` `:233`, `batchPtr` `:246`, `appendMesh` `:434`, `expandInstance` `:300` | `render.zig`, `engine.zig`, `hostopt.zig`, `runner.zig` |
| `drawq_plane.zig` | Per-slot ring rows for the analytic plane. | `Row` `:75`, `RowFull` `:120`, `configure` `:233`, `beginFrame` `:266`, `append` `:287`, `slotRows` `:341`, `overflowSlot` `:365` | `vm.zig` (DRAWQ), `engine.zig`, `lila_mosaic.zig` |
| `mosaic.zig` | Closed-form primitives, rows, tiling and the analytic solve. | `Kind` `:237`, `HotRow` `:257`, `ColdRow` `:272`, `PrimSpec` `:328`, `Camera` `:509`, `Prep` `:521`, `Hit` `:1255` | `lila_mosaic.zig`, `present.zig`, tests |
| `lila_mosaic.zig` | Host-facing Mosaic bridge and ABI. | `build` `:181`, `buildFromDrawq` `:248`, `buildFromSoa` `:371`, `frameFromSoa` `:453`, `frameFromDrawq` `:478`, `frame` `:512`, `renderTile` `:619`, `trace` `:670`, `normal` `:690` | `engine.zig`, `runner.zig`, `lila_c.zig` |
| `present.zig` | The present tail: tone map, dither, shadows, glow, sky, bins, temporal cache. | `defaults` `:244`, `frame` `:1103`, `frameBinned` `:1906`, `frameFused` `:3969`, `clearTileHashes` `:3708`, `buildStyleBinsAlloc` `:1802` | `runner.zig`, `lila_c.zig`, hosts |
| `spatial.zig` | Deterministic spatial scan used by `SPATSCAN`. | `runScan` `:209`, `runScanMerged` `:561`, `makeGeo` `:944`, `SpatStats` `:95` | `vm.zig` |
| `spatial_grid.zig` | Standalone fixed-cell grid, counting-sort rebuild. | `Grid` `:28`, `CELL` `:21` | tests, future engine use |
| `audio.zig` | Integer mixer, IMA-ADPCM ring, tracker and FM playback. | `reset` `:84`, `startMusic` `:108`, `stopMusic` `:126`, `triggerSfx` `:209`, `pull` `:536` | `engine.zig`, `runner.zig`, `wasm.zig` |
| `timetravel.zig` | State hash, snapshot, restore primitives. | `stateHash` `:130`, `stateHashLegacy` `:193`, `serialize` `:210`, `readScalars`/`writeScalars` `:48`/`:56` | `runner.zig`, `timetravel` gates |
| `movie_codec.zig` | LIR1/LIR2 movie encode and decode. | movie encode/decode | `runner.zig` |
| `dream.zig` | Self-play search and `.dreammap` output. | dream runner | `runner.zig` |
| `tables.zig` | Baked-table (TBL) install and lookup. | install/stats | `vm.zig`, `runner.zig`, `lila_c.zig` |
| `overlay.zig` | ABI 5 zero-copy host pointer overlays. | install/flush/tick | `engine.zig`, `lila_c.zig` |
| `hostopt.zig` | Host read-side accelerators (batches, sprite verts). | batch/manifest helpers | `runner.zig`, `lila_c.zig` |
| `pak.zig` | `.lilapak` plane and mesh consumer. | pak load/lookup | `loader.zig`, `lila_c.zig` |
| `asset.zig` | Asset plane outside `c.mem`. | `word`, plane access | `vm.zig` (`AREAD`), `loader.zig` |
| `texmap.zig` | Sprite to texture-rect plane. | texmap lookups | `loader.zig`, hosts |
| `cover.zig` | PGX coverage rectangles. | cover helpers | `vm.zig` draw path, tests |
| `ffast.zig` | The float surface: hardware IEEE plus exact conversions. | `add`, `sub`, `mul`, `div`, `sqrt`, `F64` | `vm.zig` |
| `luts_frozen.zig` | Frozen lookup tables (sRGB, glow, etc.). | tables | `present.zig`, `render.zig` |
| `signal.zig` | Area signal counters. | `in_area`, `enter_count`, `leave_count`, `area_last` | `engine.zig` (`areaPass`) |
| `lila_debug.zig` | Breakpoints, stepping, trace hooks. | `check_breakpoint_hit`, `dbgStepOne`, hooks | `vm.zig`, `runner.zig` |
| `lila_aot_bridge.zig` | AOT fn-table install, cart-hash guard. | `imageChanged`, invoke table | `engine.zig`, `vm.zig` |
| `lila_c.zig` | The C host ABI (Unity, Unreal, plain C). | `lila_init`, `lila_frame`, `lila_state_hash`, `lila_snapshot_*`, `lila_overlay_*` | `hosting/` |
| `wasm.zig` | The wasm32-freestanding ABI. | `export fn lila_init` `:59`, `lila_frame` `:80`, `lila_version` `:84`, `lila_stream_ptr`, `lila_addr_*` | `web/` |
| `runner.zig` | Native host: flags, movie, SRAM, snapshots, `--ppm`. | `main` `:209`, flag loop `:259`, `--ppm` block `:1180` | the user, gates |
| `gen_spec_registry.zig` | GENERATED: Zig registry with cross-pins. | registry types | `mosaic.zig` pins, gates |
| `gen_gates.zig` | GENERATED: Zig gate harness. | gate bodies | gate suite |
| `gen_host_abi.zig` | GENERATED: host ABI registry and export pins. | ABI tables | `lila_c.zig`, gates |
| `test_state.zig` | State hash and float canonicalisation suite. | tests | `zig test runtime/src/test_state.zig` |
| `test_layout.zig` | Layout table suite. | tests | `scripts/test_layout.sh` |
| `test_spatial_grid.zig` | Grid suite. | tests | `scripts/test_spatial_grid.sh` |
| `test_ffast_ops.zig` | Branchless float suite. | tests | `cargo`/`zig test` locally |
| `render_gen_*_fixture.zig` | Fixtures for the generated-renderer gate (7 variants). | fixtures | `scripts/render_gate.sh` |
| `dump_regions.zig` | Region dump helper. | `main` | `scripts/dump_regions.sh` |
| `runtime/dump_regions.zig` | Same helper at the top level. | `main` | manual use |

---

## 3. Scripts (`scripts/`)

| Script | What it does |
|---|---|
| `build_engine.sh` | Writes `runtime/src/engine_config.zig` from a profile, builds `web/lila.wasm` and `runtime/runner`, restores the committed config. Profiles: `default`, `big`, `huge`, `cinematic`, or `key=value` knobs. `--test` runs the engine suites, `--list` lists profiles, `--map` prints the map, `--so` builds a bench library. |
| `engine_profiles.sh` | Profile table and config generator, sourced by both build scripts. |
| `build_game.sh` | Whole-game AOT: cart to `lilac aot`, then `cc -O2`, then one native binary; ships only if its own differential passes. |
| `run_diff.sh` | AOT versus interpreter differential over the cart corpus. |
| `render_gate.sh` | Regenerates the render fixtures and runs `runtime/src/test_render_gen.zig`. |
| `verify.sh` | The full matrix (compiler tests, 38 suites, AOT, goldens, C ABI, bench link, wgpu, web). Needs files this checkout does not carry. |
| `verify_web.sh` | Web editor and wasm gate. |
| `test_anim.sh` | Anim curve and two-track gate. |
| `test_auto_render.sh` | Auto-render notice, wire v18 and render artifacts. |
| `test_fp_rules.sh` | Float rule source audit. |
| `test_front_ts.sh` | TypeScript frontend acceptance. |
| `test_layout.sh` | Layout table suite. |
| `test_move_slide.sh` | Platformer and area gate. |
| `test_scene_draw.sh` | World-position draw gate. |
| `test_scene_tree.sh` | Parent/child and chain gate. |
| `test_spatial_grid.sh` | Spatial grid suite. |
| `test_state_gate.sh` | 90 hashes plus 9 snapshot hashes against the goldens. `--bless` rewrites them. |
| `test_ui_layout.sh` | vbox/hbox, anchors and bars. |
| `v*_negtest.sh` | Negative tests for one version's rules. |
| `wasm_compiler_test.mjs` | Browser compiler byte-identity against the CLI. |
| `editor_flow_test.mjs` | Headless editor flow. |
| `baseline_artifacts.sh` | Records the movie corpus as a byte-identity baseline. |
| `ab_fusion.sh` | Fused versus unfused decode timing. |
| `mkhtml.py` | Bundles wasm plus a cart into one HTML page. |
| `sync_game_sample.py` | Mirrors `demo/voidrunner.lila` into the editor samples. |
| `freeze_goldens.sh` | Writes the golden files. |

---

## 4. Opcodes

224 opcodes, `0x00`..`0xE5`. Generated into `compiler/src/gen_opcodes.rs` from
`spec/render_spec.toml`. `a`, `b`, `c` are the instruction's three operands.
Ops are listed in numeric order.

| `0x00` | `NOP` | do nothing (alignment padding) |
| `0x01` | `PUSH_S8` | push a signed 8-bit immediate |
| `0x02` | `PUSH_POOL` | push the 32-bit word at pool cell `a` |
| `0x03` | `LD_LOCAL` | push local slot `a` of the current frame |
| `0x04` | `ST_LOCAL` | pop into local slot `a` |
| `0x05` | `LD_GLBL` | push the typed global whose field id is `a` |
| `0x06` | `ST_GLBL` | pop into the typed global whose field id is `a` |
| `0x07` | `LD_ENT` | push field `a` of the entity in handle `b` |
| `0x08` | `ST_ENT` | pop into field `a` of the entity in handle `b` |
| `0x09` | `ADD_F` | pop two, push fixed-point sum |
| `0x0A` | `SUB_F` | pop two, push fixed-point difference |
| `0x0B` | `MUL_F` | pop two, push fixed-point product |
| `0x0C` | `DIV_F` | pop two, push fixed-point quotient |
| `0x0D` | `ADD_I` | pop two, push integer sum |
| `0x0E` | `SUB_I` | pop two, push integer difference |
| `0x0F` | `MUL_I` | pop two, push integer product |
| `0x10` | `DIV_I` | pop two, push integer quotient |
| `0x11` | `MOD_I` | pop two, push integer remainder |
| `0x12` | `AND_I` | pop two, push bitwise AND |
| `0x13` | `OR_I` | pop two, push bitwise OR |
| `0x14` | `XOR_I` | pop two, push bitwise XOR |
| `0x15` | `SHL` | pop two, push left shift |
| `0x16` | `SHR` | pop two, push arithmetic right shift |
| `0x17` | `AND_B` | pop two booleans, push AND |
| `0x18` | `OR_B` | pop two booleans, push OR |
| `0x19` | `NOT_B` | pop one boolean, push its inverse |
| `0x1A` | `NEG` | pop one value, push its negation |
| `0x1B` | `EQ_F` | pop two, push fixed-point equality |
| `0x1C` | `NE_F` | pop two, push fixed-point inequality |
| `0x1D` | `LT_F` | pop two, push fixed-point less-than |
| `0x1E` | `GT_F` | pop two, push fixed-point greater-than |
| `0x1F` | `LE_F` | pop two, push fixed-point less-or-equal |
| `0x20` | `GE_F` | pop two, push fixed-point greater-or-equal |
| `0x21` | `EQ_I` | pop two, push integer equality |
| `0x22` | `NE_I` | pop two, push integer inequality |
| `0x23` | `LT_I` | pop two, push integer less-than |
| `0x24` | `GT_I` | pop two, push integer greater-than |
| `0x25` | `LE_I` | pop two, push integer less-or-equal |
| `0x26` | `GE_I` | pop two, push integer greater-or-equal |
| `0x27` | `SIN` | pop an angle, push its sine (LUT, Q24.8) |
| `0x28` | `COS` | pop an angle, push its cosine (LUT, Q24.8) |
| `0x29` | `RAND_MAX` | pop a bound, push a deterministic random value below it |
| `0x2A` | `ANIM` | pop a time, push the value of animation curve `a` |
| `0x2B` | `KEY` | push 1 when key atom `a` is held |
| `0x2C` | `JMP` | jump by signed 16-bit offset `a` |
| `0x2D` | `JZ` | pop a value; jump when it is zero |
| `0x2E` | `JNZ` | pop a value; jump when it is not zero |
| `0x2F` | `FOR_BGN` | begin an entity-type loop (type `a`, iterator `b`, end offset `c`) |
| `0x30` | `FOR_ADV` | advance the innermost entity loop; jump back by `a` |
| `0x31` | `SPAWN` | pop the init values and spawn entity type `a` (init count `b`) |
| `0x32` | `KILL` | kill the entity in the handle on the stack |
| `0x33` | `SFX` | play sound atom `a` |
| `0x34` | `MUSIC` | start music track `a` |
| `0x35` | `STOP_MUSIC` | stop the current music |
| `0x36` | `GOTO` | switch to scene `a` and call its function |
| `0x37` | `DRAW` | pop sprite, position, rotation, scale, colour and append a draw |
| `0x38` | `DRAW_TEXT` | pop position and colour, draw text atom `a` |
| `0x39` | `DRAW_NUM` | pop a number, position and colour, draw it |
| `0x3A` | `CALL_TBL` | pop a key, call the function mapped in table `a` (entity param slot `b`) |
| `0x3B` | `COUNT` | push the live entity count of type `a` |
| `0x3C` | `RET` | return from the current function |
| `0x3D` | `CALL_FN` | call function `a` with `b` arguments popped from the stack |
| `0x3E` | `I2F` | pop an integer, push it as Q24.8 |
| `0x3F` | `F2I` | pop a Q24.8 value, push the integer part |
| `0x40` | `SHAKE` | set screen-shake amplitude to `a` pixels |
| `0x41` | `CAMERA` | pop x and y and set the 2D camera centre |
| `0x42` | `MUSIC_VOL` | set music volume to `a` |
| `0x43` | `SAVE` | write the save word to SRAM |
| `0x44` | `SAVED` | push the save word from SRAM |
| `0x45` | `DIST` | pop two points, push the integer distance |
| `0x46` | `ATAN2` | pop dy and dx, push the angle in ang units |
| `0x47` | `CAM_X` | push the 2D camera x |
| `0x48` | `CAM_Y` | push the 2D camera y |
| `0x49` | `SWEPT` | exact swept (Minkowski) hit test for a moving box against a static box |
| `0x4A` | `COLLIDE_MASK` | build a 32-lane Chebyshev collision mask for a window of entity type `a` |
| `0x4B` | `FOR_MASK_BGN` | begin a loop over the collision mask (mask `a`, type `b`, end `c`) |
| `0x4C` | `FOR_MASK_ADV` | advance the mask loop; jump back by `a` |
| `0x4D` | `FSM_NEXT` | pop a state-table input, push the next state |
| `0x4E` | `SEL` | branchless select: push the then-value or the else-value, by the popped condition |
| `0x4F` | `LD_GARR` | pop an index, push global array cell (array `a`) |
| `0x50` | `ST_GARR` | pop index and value, store into global array `a` |
| `0x51` | `LD_EARR` | pop an index, push entity-array cell (array `a`, entity `b`) |
| `0x52` | `ST_EARR` | pop index and value, store into entity array (array `a`, entity `b`) |
| `0x53` | `DUP` | duplicate the top of the stack |
| `0x54` | `CAM3` | pop position and angles, set the 3D camera |
| `0x55` | `PROJ3` | pop a 3D point, project it to screen coordinates |
| `0x56` | `PROJ_X` | push the last projection's screen x |
| `0x57` | `PROJ_Y` | push the last projection's screen y |
| `0x58` | `PROJ_OK` | push 1 when the last projection was in front of the camera |
| `0x59` | `DRAW3D` | draw the mesh in global array `a` at the popped position, yaw and colour |
| `0x5A` | `QUAT_AA` | pop axis and angle, push a quaternion |
| `0x5B` | `Q_MUL` | pop two quaternions, push the product |
| `0x5C` | `M4_QT` | pop a quaternion and position, push a 4x4 matrix |
| `0x5D` | `M4_MUL` | pop two 4x4 matrices, push the product |
| `0x5E` | `SKIN3` | pop a skin matrix and a vertex, push the skinned vertex |
| `0x5F` | `DRAW3DI` | draw indexed 3D mesh (vertex buffer `a`, index buffer `b`) |
| `0x60` | `RET_V` | return a value: pop it into the return register |
| `0x61` | `RET_GET` | push the last returned value |
| `0x62` | `ITER_POP` | pop the innermost entity iterator |
| `0x63` | `KEY_EDGE` | push 1 when key `a` changed this frame (press `b`) |
| `0x64` | `DIST_NEAR` | pop a point, push the distance to the nearest entity of type `a` |
| `0x65` | `M4_LOOK` | pop eye, target and up, push a look-at matrix |
| `0x66` | `F32_ADD` | pop two f32, push the sum |
| `0x67` | `F32_SUB` | pop two f32, push the difference |
| `0x68` | `F32_MUL` | pop two f32, push the product |
| `0x69` | `F32_DIV` | pop two f32, push the quotient |
| `0x6A` | `F32_SQRT` | pop one f32, push its square root |
| `0x6B` | `F32_EQ` | pop two f32, push equality |
| `0x6C` | `F32_NE` | pop two f32, push inequality |
| `0x6D` | `F32_LT` | pop two f32, push less-than |
| `0x6E` | `F32_GT` | pop two f32, push greater-than |
| `0x6F` | `F32_LE` | pop two f32, push less-or-equal |
| `0x70` | `F32_GE` | pop two f32, push greater-or-equal |
| `0x71` | `I2F32` | pop an integer, push it as f32 |
| `0x72` | `F322I` | pop an f32, push it as an integer |
| `0x73` | `FIX2F32` | pop Q24.8, push f32 |
| `0x74` | `F322FIX` | pop f32, push Q24.8 |
| `0x76` | `PL_PUSH` | append a pool row (pool `a`, field count `b`, first field `c`) |
| `0x77` | `PL_REM` | remove the pool row in handle `a` (pool `b`) |
| `0x78` | `PL_LEN` | push the row count of pool `a` |
| `0x79` | `PL_LD` | pop a row index, push field `b` of pool `a` |
| `0x7A` | `PL_ST` | pop index and value, store field `b` of pool `a` |
| `0x7B` | `PL_FOR_BGN` | begin a pool loop (pool `a`, iterator `b`, end offset `c`) |
| `0x7C` | `PL_FOR_ADV` | advance the pool loop; jump back by `a` |
| `0x7D` | `AGG` | scan entity type `a` and push sum/min/max of a field (`b` picks the mode) |
| `0x7E` | `SIGNAL` | reserved slot; a Rust constant only, never emitted (signals compile to CALL_FN) |
| `0x7F` | `PSORT` | sort pool `a` by field `b` (direction `c`) |
| `0x80` | `M_PUT` | pop key and value, insert into dict `a` |
| `0x81` | `M_GET` | pop a key, push the value from dict `a` |
| `0x82` | `M_DEL` | pop a key, remove it from dict `a` |
| `0x83` | `M_LEN` | push the entry count of dict `a` |
| `0x84` | `RAY` | march a tile grid stored in array `a` (grid size, origin, angle and max distance popped) |
| `0x85` | `RAY_X` | push the ray hit cell x |
| `0x86` | `RAY_Y` | push the ray hit cell y |
| `0x87` | `ASTAR` | pop grid size, start and goal, run A* over grid array `a`, write the path into array `b` |
| `0x88` | `FRAME` | push the frame counter |
| `0x89` | `DRAW_NUMZ` | pop a number and position, draw it with `a` digits |
| `0x8A` | `NOISE1` | pop t, push 1-D value noise |
| `0x8B` | `NOISE2` | pop y and x, push 2-D value noise |
| `0x8C` | `M_NEXT` | pop a cursor, push the next dict `a` key (-1 at end) |
| `0x8D` | `M_NEXT_V` | push the value of the last M_NEXT key |
| `0x8E` | `M_NEXT_C` | push the cursor of the last M_NEXT key |
| `0x8F` | `QPUSH` | pop a value, push it on queue `a` |
| `0x90` | `QPOP` | push the front value of queue `a` |
| `0x91` | `QLEN` | push the length of queue `a` |
| `0x92` | `SPUSH` | pop a value, push it on stack `a` |
| `0x93` | `SPOP` | push the top value of stack `a` |
| `0x94` | `SLEN` | push the length of stack `a` |
| `0x95` | `SPEEK` | push the top value of stack `a` without removing it |
| `0x96` | `AFILL` | pop a value, fill array `a` with it |
| `0x97` | `ACOPY` | pop n, copy n cells from array `b` into array `a` |
| `0x98` | `ASHUF` | pop n, shuffle the first n cells of array `a` |
| `0x99` | `AFIND` | pop a value, push its first index in array `a` (-1 when absent) |
| `0x9A` | `ACOUNT` | pop a value, push how many cells of array `a` equal it |
| `0xA0` | `F64_ADD` | pop two f64, push the sum |
| `0xA1` | `F64_SUB` | pop two f64, push the difference |
| `0xA2` | `F64_MUL` | pop two f64, push the product |
| `0xA3` | `F64_DIV` | pop two f64, push the quotient |
| `0xA4` | `F64_SQRT` | pop one f64, push its square root |
| `0xA5` | `F64_EQ` | pop two f64, push equality |
| `0xA6` | `F64_NE` | pop two f64, push inequality |
| `0xA7` | `F64_LT` | pop two f64, push less-than |
| `0xA8` | `F64_GT` | pop two f64, push greater-than |
| `0xA9` | `F64_LE` | pop two f64, push less-or-equal |
| `0xAA` | `F64_GE` | pop two f64, push greater-or-equal |
| `0xAB` | `I2F64` | pop an integer, push it as f64 |
| `0xAC` | `F642I` | pop an f64, push it as an integer |
| `0xAD` | `FIX2F64` | pop Q24.8, push f64 |
| `0xAE` | `F642FIX` | pop f64, push Q24.8 |
| `0xAF` | `F322F64` | pop f32, push f64 |
| `0xB0` | `F642F32` | pop f64, push f32 |
| `0xB1` | `VEC4F_ADD` | pop two vec4, push the lane-wise sum |
| `0xB2` | `VEC4F_SUB` | pop two vec4, push the lane-wise difference |
| `0xB3` | `VEC4F_MUL` | pop two vec4, push the lane-wise product |
| `0xB4` | `VEC4F_DOT` | pop two vec4, push the dot product |
| `0xB5` | `VEC4U_ADD` | pop two packed vec4u8, push the saturating lane-wise sum |
| `0xB6` | `VEC4U_PACK` | pop four lanes, push one packed vec4u8 |
| `0xB7` | `VEC4U_UNPACK` | pop one packed vec4u8, push four lanes |
| `0xB8` | `TRY` | install a catch pad at absolute instruction `a` |
| `0xB9` | `TRY_END` | pop the innermost catch pad |
| `0xBA` | `THROW` | pop an error value and unwind to the nearest catch pad |
| `0xBB` | `DROP` | drop one stack cell |
| `0xBC` | `PL_LD64` | pop a row index, push field `b` of pool `a` as 64 bits |
| `0xBD` | `PL_ST64` | pop index and 64-bit value, store field `b` of pool `a` |
| `0xBE` | `SEL_W` | pop condition and two N-cell values, push the selected value (N = `a`) |
| `0xBF` | `VEC4F_DIV` | pop two vec4, push the lane-wise quotient |
| `0xC0` | `PL_LD4` | pop a row index, push four lanes of field `b` of pool `a` |
| `0xC1` | `PL_ST4` | pop index and four lanes, store field `b` of pool `a` |
| `0xC2` | `SPATSCAN` | run the spatial enter/exit edge scan; operands and 8 extra words ride in the stream |
| `0xC3` | `AREAD` | pop an index, push a 32-bit word from the asset plane |
| `0xC4` | `SPATSCAN_MERGED` | run one merged spatial enter/exit scan for several collide pairs (stream operands) |
| `0xC5` | `DRAW3DIT` | draw a textured indexed 3D mesh (vbuf `a`, ibuf `b`, uvbuf `c`) |
| `0xC6` | `I64_ADD` | pop two i64, push the sum |
| `0xC7` | `I64_SUB` | pop two i64, push the difference |
| `0xC8` | `I64_MUL` | pop two i64, push the product |
| `0xC9` | `I64_DIV_S` | pop two i64, push the signed quotient |
| `0xCA` | `I64_DIV_U` | pop two i64, push the unsigned quotient |
| `0xCB` | `I64_MOD_S` | pop two i64, push the signed remainder |
| `0xCC` | `I64_MOD_U` | pop two i64, push the unsigned remainder |
| `0xCD` | `I64_NEG` | pop one i64, push its negation |
| `0xCE` | `I64_SHL` | pop two i64, push the left shift |
| `0xCF` | `I64_SHR_S` | pop two i64, push the arithmetic right shift |
| `0xD0` | `I64_SHR_U` | pop two i64, push the logical right shift |
| `0xD1` | `I64_AND` | pop two i64, push bitwise AND |
| `0xD2` | `I64_OR` | pop two i64, push bitwise OR |
| `0xD3` | `I64_XOR` | pop two i64, push bitwise XOR |
| `0xD4` | `I64_EQ` | pop two i64, push equality |
| `0xD5` | `I64_NE` | pop two i64, push inequality |
| `0xD6` | `I64_LT_S` | pop two i64, push signed less-than |
| `0xD7` | `I64_LT_U` | pop two i64, push unsigned less-than |
| `0xD8` | `I64_GT_S` | pop two i64, push signed greater-than |
| `0xD9` | `I64_GT_U` | pop two i64, push unsigned greater-than |
| `0xDA` | `I64_LE_S` | pop two i64, push signed less-or-equal |
| `0xDB` | `I64_LE_U` | pop two i64, push unsigned less-or-equal |
| `0xDC` | `I64_GE_S` | pop two i64, push signed greater-or-equal |
| `0xDD` | `I64_GE_U` | pop two i64, push unsigned greater-or-equal |
| `0xDE` | `I2I64` | pop an integer, push it as i64 |
| `0xDF` | `I642I` | pop an i64, push it as an integer |
| `0xE0` | `U2I64` | pop an unsigned value, push it as i64 |
| `0xE1` | `F642I64` | pop an f64, push it as i64 |
| `0xE2` | `I642F64` | pop an i64, push it as f64 |
| `0xE3` | `U642F64` | pop a u64, push it as f64 |
| `0xE4` | `F642U64` | pop an f64, push it as u64 |
| `0xE5` | `DRAWQ` | pop x, y, z, r, token, colour and append one analytic draw row for slot `a` |

Reserved and private ranges: `0x75`, `0x7E`, `0x9B`..`0x9F` and `0xE6`..`0xEF`
are unused. `0xF0`..`0xFF` hold the interpreter's private fused pairs
(`core.zig` `FUSE0`); they never appear in a cartridge.

---

## 5. Cart directives

Top-level declarations and `spawn` init keys that carry engine meaning. The
long form with notes is [ENGINE_NOTES.md](ENGINE_NOTES.md).

### `game { ... }` keys

| Directive | Meaning | Example |
|---|---|---|
| `title:` | Cart title, the only string outside `text`. | `game { title: "ORBIT" }` |
| `width:` / `height:` | Screen size in pixels. | `game { width: 320 height: 240 }` |
| `wrap:` | Wrap positions at the world edge. | `game { wrap: true }` |
| `world_w:` / `world_h:` | World size when it differs from the screen. | `game { world_w: 1024 }` |
| `optimize:` | Run the optimizer passes. | `game { optimize: true }` |
| `capacity { mem: }` | Cartridge-declared memory tier in MB. | `game { capacity { mem: 16 } }` |
| `reflection:` | Emit the names trailer for hosts. | `game { reflection: true }` |

### Declarations

| Directive | Meaning | Example |
|---|---|---|
| `sound { }` | Declare sound atoms. | `sound { #shoot }` |
| `key { }` | Declare input atoms (bits of the input word). | `key { #left #right }` |
| `text { }` | Declare text atoms. The only strings allowed. | `text { #hud: "SCORE" }` |
| `scene { }` | Map scene atoms to functions. | `scene { #play: start_play }` |
| `sprite #n (r) { }` | Vector sprite with hit radius. | `sprite #dot (2) { poly [ -1,-1, 1,-1, 1,1 ] fill: 0xFFFFFF }` |
| `music #n { }` | Tracker track. | `music #theme { bpm: 150 square: [C4 - E4] }` |
| `sfx #n { }` | Sound effect, optionally fitted from a WAV. | `sfx #hit { wave: noise freq: 880 decay: 12 }` |
| `anim #n { }` | Keyed curve, evaluated in O(1). | `anim #bob { keys: [ (0,0), (32,80), (64,0) ] }` |
| `entity Name { }` | Entity type with bit-packed fields. | `entity Enemy { x: fixed y: fixed hp: u = 3 }` |
| `entity Name from Base { }` | Prefab variant, lowered by `synth.rs`. | `entity Boss from Enemy { hp: u = 40 }` |
| `particles #n (cap) { }` | Particle declaration, lowered to entities. | `particles #dust (64) { life: 24 }` |
| `mixin name { }` | Field group, spliced with `use`. | `mixin movable { vx: fixed vy: fixed }` |
| `use name` | Splice a mixin into an entity. | `entity P { use movable x: fixed }` |
| `global { }` | Typed globals block. | `global { score: u16 = 0 }` |
| `pool Name (n) { }` | Dynamic append-only side table. | `pool Trail (512) { x: fixed life: u8 = 30 }` |
| `dict Name (cap)` | u32-to-u32 table with a slot count. | `dict Seen (256)` |
| `queue Q (n)` / `stack S (n)` | Ring queue or stack over a hidden array. | `queue Jobs (32)` |
| `arr ty[n] name` | Fixed-capacity array (global, entity or 2-D). | `arr u8[8][8] walls` |
| `table name { }` | Keyed function dispatch table. | `table ai { 0: drift, 1: chase }` |
| `fn f() every N { }` | Timer function; lowered to a frame guard. | `fn tick() every 32 { }` |
| `state name { }` | Coroutine state machine block. | `state hunt { wait(30); -> attack; }` |
| `signal #n { fns }` | Named signal; compiles to call chains. | `signal #death { on_death }` |
| `collide A vs B (r) { h }` | Pair scan with a distance handler. | `collide Bullet vs Rock (14) { hit }` |
| `collide A vs B (r) enter { } exit { }` | Crossing callbacks. | `collide P vs Coin (8) enter { pick } exit { drop }` |
| `level #n { grid ... legend { } }` | Tilemap lowered to init calls. | `level #arena { grid [ "..XX" ] legend { X: place } }` |
| `fsm: #n` | Bind a state machine to an entity. | `entity E { fsm: #ai x: fixed }` |
| `body { }` | Rigidbody-lite block: `gravity`, `bounce`, `drag`. | `entity B { body { gravity: 0.25 bounce: 0.5 } }` |
| `include "f.lila"` | Splice another file at build time. | `include "lib.lila"` |
| `world { }` | World declaration for the render analyzer: `space` (`plane_2d`, `iso_2_5d`, `heightmap`, `voxel_grid`, `free_3D`), `camera`, `bounds w h d`. | `world { space: plane_2d }` |
| `render #n { }` | Analytic render declaration. | `render #orbs { }` |
| `style #n { }` | Render style declaration. | `style #dusk { }` |
| `sdf #n { }` | Signed-distance shape tree for shader or analytic use. | `sdf #blob { }` |
| `mesh #n from "f.obj"` | Import a mesh into a global array. | `mesh #pyr from "pyr.obj"` |

### `spawn Name { ... }` init keys

| Directive | Meaning | Example |
|---|---|---|
| `x:` / `y:` | Local position, Q24.8 fixed. | `spawn P { x: 10.0 y: 20.0 }` |
| `vx:` / `vy:` | Velocity, Q24.8 per frame. | `spawn P { vx: 2.0 vy: 0.0 }` |
| `scale:` | Draw scale. | `spawn P { scale: 2.0 }` |
| `size: w, h` | Collision box and UI box, in pixels. Parsed into `size_w`/`size_h`. | `spawn W { size: 4, 30 }` |
| `solid: true` | Join the solids list. | `spawn W { size: 60, 4 solid: true }` |
| `move_and_slide: true` | Use collision movement instead of plain integration. | `spawn P { move_and_slide: true }` |
| `slope: rise` | Sloped top: right edge is `rise` px higher. | `spawn W { size: 40, 40 slope: 40 solid: true }` |
| `slope_limit: percent` | Steepest climbable slope, percent (default 100). | `spawn W { slope: 80 slope_limit: 100 }` |
| `gravity: g` | Add `g` px per frame to `vy` before the slide. | `spawn P { gravity: 2.0 move_and_slide: true }` |
| `ray: ox, oy, dx, dy, dist` | One 1-px-march ray. Parsed into `ray0`..`ray4`. | `spawn R { ray: 0, 10, 1, 0, 100 }` |
| `area: w, h` | Area box. Parsed into `area_w`/`area_h`. | `spawn Z { area: 40, 20 }` |
| `on_enter: fn` | Function called on each entry. | `spawn Z { area: 40, 20 on_enter: enter }` |
| `on_leave: fn` | Function called on each exit. | `spawn Z { area: 40, 20 on_leave: leave }` |
| `vbox: gap` | Vertical container, children stacked. | `spawn C { vbox: 6 }` |
| `hbox: gap` | Horizontal container, children stacked. | `spawn C { hbox: 10 }` |
| `anchor: name` | One of nine screen anchors, by name or 0..8. | `spawn T { anchor: bottom_right margin: 8 }` |
| `margin: px` | Inward offset from the anchor edge. | `spawn T { anchor: center margin: 4 }` |
| `bar: 0..1` | Progress bar fill, needs `size`. | `spawn H { size: 80, 10 bar: 0.5 }` |
| `label: #text` | Draw a text atom with the 5×7 font. | `spawn T { label: #HUD }` |
| `parent: handle` | Attach to the parent's world transform. | `spawn C { parent: root }` |

The engine-side spellings (`size_w`, `area_w`, `ray0`) are what the parser
produces and what `codegen.rs:646` maps to cells. Source code uses the short
forms above.
