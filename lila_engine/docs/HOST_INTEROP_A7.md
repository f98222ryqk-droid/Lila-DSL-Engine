# Slice A7 — mixed C# / Lua / LILA host interop and glTF/OBJ importer parity

Status: implemented and gated on branch `agent/A7`. This document records the
actual contract and the measured results; it does not claim runtime features
that are not present.

## 1. How host interop works in this tree (facts before A7)

### `compiler/src/forge/interop.rs` — pointer-overlay contract, not function calls

`forge::interop` implements `--emit-bridges`. It reads the final post-SoA
`checker::Ctx` and emits `LilaInterop.h` and `LilaInterop.cs` with:

- dense entity row layouts (a `lila_meta` lane followed by the dense fields in
  final SoA order),
- per-lane types/sizes (`fixed` and `f32` are 4-byte lanes; integers round up
  to a byte multiple),
- a deterministic FNV-1a `layout_hash` stamped in both files,
- functions `layout_hash`, `layouts`, `emit`.

This is a **memory overlay** for entity rows: the host allocates the row
buffer, LILA writes live slots into it in place, and `lila_overlay_install`
rejects a stale layout by hash. It is not a way to call a C# or Lua function
from LILA.

### `front/host_lex.rs` + `front/host_parse.rs` — C#/TypeScript front end

The host adapter parses a deterministic C#/TypeScript subset into
`LilaFrontIr`; `front/laws.rs` applies the four mapping laws, and
`front/lower.rs` emits LILA source text. Static C# methods become LILA `fn`s
(for example `public static fixed CsMix(fixed x, fixed y)` becomes
`fn CsMix(x: fixed, y: fixed)`).

Before A7:

- `front::load_source` routed `.cs`/`.ts` roots through the host adapter and
  `.lua` roots through `front::lua::compile_lua` (a prebuilt verified
  LILA-SSA module plus a synthetic carrier source).
- A C# source containing `Lila.Lua(...)`, a `Lua` identifier, or a top-level
  `include` of a `.lua` file failed with
  `error[E_CS_LUA_MIX]: ... host C# and Lua cannot be mixed in one cart`.
  Old `scripts/test_front_cs.sh` pins those exact rejections; that behavior is
  unchanged.
- A `.cs` helper was not an include target for `.lila`: `include.rs` spliced
  only LILA text. A C# helper method could call an unknown function name
  (the IR/emitter allowed it), but standalone validation rejected it unless a
  root defined that function.
- A `.lua` include in a `.lila` root was compiled as text by the LILA loader
  and failed.

### `compiler/build.rs` + `spec/render_spec.toml` — host ABI registry

`build.rs` generates the spec registries and the Zig host ABI registry
(`gen_host_abi.zig`) from `[[host_intrinsic]]` rows:

- `public = true` rows must match `LILA_API` declarations in
  `hosting/include/lila.h` (SPEC-10/SPEC-12),
- `cs = true` rows must match `DllImport` declarations in
  `hosting/unity/LilaBridge.cs` (SPEC-11),
- `HOST_ABI_HASH` is pinned by the generated gates.

`hosting/include/lila.h` declares the C ABI (`lila_init`, `lila_frame`,
`lila_state_hash`, field read/write, trace callback, etc.);
`hosting/unity/LilaBridge.cs` mirrors the C# P/Invoke surface. The C ABI is
the host-calls-LILA direction used by the native runner.

### What exists for C# and for Lua before A7

- **C#**: a compile-time deterministic-subset front end (`host_lex` /
  `host_parse` + laws + `lower`), `LilaBridge.cs` P/Invoke wrappers for the
  C ABI, C host harnesses in `hosting/examples/c_host/`, and the legacy
  `E_CS_LUA_MIX` rejection. There is no .NET runtime, Roslyn, or C# AOT
  execution in this environment.
- **Lua**: `front/lua.rs` + `front/lua_lower.rs` compile a `.lua` root to a
  verified LILA-SSA module (`prebuilt_ssa`) and a synthetic LILA carrier;
  D2a added bounded dynamic strings (LUA_OP selectors 79..88). Lua runtime
  ops require the runner built with `LUA = true`; there are no Lua-to-LILA or
  Lua-to-C# calls and no native Lua VM in the engine.

### Gaps A7 had to close

1. `.lila` roots could not include `.cs` or `.lua` files.
2. Linking a Lua SSA function into a LILA root needs the root to use the SSA
   codegen path and needs function-index/signature matching.
3. On the SSA codegen path, `Q32_32` (`fixed`) `IntBin` used raw integer
   opcodes and `Cmp` used `f32` compares, although `ConstVal::Q32_32` lands in
   the VM's Q24.8 fixed cell. `fixed` helpers called from SSA code produced
   wrong values (caught by the mixed program: expected `123`, got `24603`).
4. The importer CLI had no decoded-geometry dump for a bit-level glTF/OBJ
   parity gate; the two forge doors existed but needed a shared generator and
   gate coverage.

## 2. What A7 adds

- `include.rs`:
  - `include "host.cs"` in a `.lila` root reads the C# file, runs the host
    adapter/laws/`lower::to_source`, drops the emitted `game { ... }` header,
    and splices the emitted LILA functions at that point. Calls back to root
    LILA functions resolve after the splice.
  - `include "helper.lua"` in a `.lila` root compiles the Lua source through
    `front::lua::compile_lua`, records the module in `Source.lua_imports`, and
    emits hidden SSA state globals plus one LILA stub declaration per
    non-lifecycle Lua function. Top-level Lua code in `init`/`update` is
    rejected with `E_A7_LUA_LINK` rather than silently dropped.
- `front/lua_link.rs`:
  - before SSA verification, replaces each root stub with the Lua function body
    from the verified Lua module, keeping the root's function index so LILA
    calls resolve;
  - checks the root stub signature against the Lua function signature;
  - permits only scalar `f32`/`bool` helpers: constants, `f32`/int/cmp/bool/cast/
    phi ops, calls between imported Lua helpers, and Lua `print` builtins.
    Globals, tables, strings, closures, entity ops, native ops, and other
    builtins are rejected loudly with `E_A7_LUA_LINK`.
  - hidden `arr u32[16384] __ssa_regs` + `__ssa_fp: u16` in the mixed root
    force the verified SSA codegen path for the whole cart.
- `codegen.rs` (`gen_ssa`): `Q32_32` `IntBin` now emits the fixed opcodes
  (`OP_ADD_F`/`SUB_F`/`MUL_F`/`DIV_F`) and `Q32_32` `Cmp` emits
  `OP_EQ_F`/`NE_F`/`LT_F`/`GT_F`/`LE_F`/`GE_F`. Other types keep their old
  opcodes; existing state goldens remain unchanged.
- CLI `lilac mesh <in.gltf|in.glb|in.obj> [--fgm1 out.fgm1]`:
  - prints deterministic decoded geometry: vertex count, triangle count,
    positions and normals as f32 bit patterns, indices, per-corner `n_idx`
    and `uv_idx`;
  - optionally forges with the shared FORGE mesh pipeline (`forge_mesh` +
    `emit`) and writes the FGM1 bytes plus counts.
- `scripts/gen_A7_fixtures.py`: exports one shared scene set as glTF and OBJ.
- `scripts/test_A7_interop.sh`: the A7 gate (details in section 5).

## 3. Exact calling convention on each side

### A. LILA calls C# helper (supported; compile-time translation)

Source (`tests/a7/host_part.cs`):

```csharp
public static class Mix
{
    public static fixed CsMix(fixed x, fixed y)
    {
        return x * 2.0 + y;
    }
}
```

Root LILA (`tests/a7/interop.lila`) includes it:

```lila
include "host_part.cs"
```

The C# adapter lowers `CsMix` to:

```lila
fn CsMix(x: fixed, y: fixed) {
  return x * 2.0 + y;
}
```

LILA calls `CsMix(2.0, 3.0)`. Arguments are positional/left-to-right; `fixed`
is Q24.8 runtime fixed with SSA `Q32_32` typing; the `fixed` return value is
usable directly in LILA `fixed` expressions and can be converted with
`f32(...)`. No .NET object is allocated and no `.NET` method is invoked at
run time: the call is a normal LILA function call after lowering.

### B. C#-authored code calls back into LILA (supported at compile time; order rule)

```csharp
public static fixed CsViaLila(fixed x)
{
    return LilaCallback(x) + 1.0;
}
```

The root defines `fn LilaCallback(x: fixed) { return x * 3.0; }` **before** the
`include "host_part.cs"` line. The emitted C# function is spliced after the
callback definition, so the SSA lowerer resolves `LilaCallback(x)` by name
and emits a normal LILA call with one `fixed` argument and `fixed` result.
Define callbacks before any C# helper that calls them; forward calls to a
later-defined LILA function are not accepted by the SSA lowerer.

This is still a compile-time cross-language call. It is **not** a real
reverse P/Invoke / .NET callback into LILA at runtime.

### C. Host runner calls LILA lifecycle (supported)

The native runner (VM and C AOT) calls the cart's `init`, `update` and `draw`
entries each frame. In the mixed program the runner calls `update`, which
calls the C#-derived and Lua-derived functions. The C ABI in `lila.h`
(`lila_init`, `lila_frame`, `lila_state_hash`, field read/write) is the
host-side equivalent; `LilaBridge.cs` mirrors it for Unity, but no .NET
runtime is available here to execute that bridge.

### D. LILA calls Lua helper (supported for pure scalar helpers)

Source (`tests/a7/lua_part.lua`):

```lua
function lua_mix(a, b)
  local r = (a * b) + 3
  print(r)
  return r
end
```

Root LILA includes it:

```lila
include "lua_part.lua"
```

A generated stub `fn lua_mix(a: f32, b: f32) { return 0.0f; }` is emitted
by the loader, then replaced by the verified Lua SSA function body. LILA calls
`lua_mix(f32(...), 6.0f)`. Arguments are positional left-to-right `f32`
values; the result is an `f32` value used by LILA (in the fixture, stored in
the `f32` global `acc`). Lua `print(r)` lowers to `lua_print_value` +
`lua_print_nl` and requires a runner built with `LUA = true`; the gate builds
one in its temp runtime copy. Supported types are scalar `f32`/`bool` (and
void helpers); `int`/`i32`/`u32` params/returns are rejected with
`E_A7_LUA_TYPE`. Only pure scalar ops, calls between imported Lua helpers,
and `print` builtins are linked.

### E. Directions not supported yet

- **Lua calling LILA or C# functions**: not supported. A Lua helper is a
  pure scalar function body linked into the LILA module; it cannot reference
  LILA globals, entities, host functions, Lua tables/strings/closures, or
  call back into LILA/C#. Top-level Lua code is rejected.
- **Live C#/.NET callbacks from LILA**: not supported. C# is lowered at build
  time; there is no live reverse P/Invoke, .NET GC/object bridge, or C#
  callback registration.
- **C#-root carts mixing Lua**: still rejected with `E_CS_LUA_MIX`; the mixed
  path is a LILA root that includes `.cs` and `.lua`.
- **Lua VM / stock Lua runtime**: not embedded; Lua is compiled by the Lua
  front end into LILA-SSA, not executed by a Lua interpreter.

## 4. Programs used

`tests/a7/interop.lila`:

```lila
game { title: "A7 INTEROP" width: 96 height: 64 wrap: false }
global { acc: f32 = 0.0 }
include "lua_part.lua"
fn LilaCallback(x: fixed) {
  return x * 3.0;
}
include "host_part.cs"
fn init() {
}
fn update() {
  acc = lua_mix(f32(CsMix(2.0, 3.0) + CsViaLila(4.0)), 6.0f);
  acc = acc + 1.0f;
}
```

`tests/a7/host_part.cs`: `CsMix(x, y) = x * 2 + y`, and
`CsViaLila(x) = LilaCallback(x) + 1`.

`tests/a7/lua_part.lua`: `lua_mix(a, b) = a * b + 3`, `print(r)`, return `r`.

Exact result on frame 1: `CsMix(2, 3) = 7`; `CsViaLila(4) = 12 + 1 = 13`;
sum = 20; `f32(20)` = `20.0`; `lua_mix(20, 6) = 123`; Lua prints `123`;
`acc = 124`. VM and C AOT both print `123` and both state hashes are
`0x8D55B667949FA8ED` (pinned in the gate). C AOT reports
`aot: 6/6 fns run as native code`.

## 5. Importer parity: glTF vs OBJ

`scripts/gen_A7_fixtures.py <dir>` writes each scene as both `.gltf` (f32
little-endian data URI) and `.obj` (one-based indices, explicit normals where
present). `lilac mesh` dumps raw decoded geometry bit patterns; `--fgm1`
forges through the shared `forge::mesh` pipeline. The gate compares dumps and
FGM1 bytes byte-for-byte, then builds a `mesh m from ...; draw3d(...)` LILA
cart for each door, asserts the two `.libyte` carts are byte-identical, runs
both VM and C AOT, and pins the state hash.

Edge cases and expected results:

| Fixture | Edge case | Expected decoded result | Gate result |
| --- | --- | --- | --- |
| `explicit` | Explicit per-vertex normals on a quad (normals vary per vertex) | 4 verts, 2 tris; positions/normals/indices bit-identical through both doors; FGM1 148 B identical | VM/AOT state hash `0x3527DB29DF7F0E9A` both doors; carts byte-identical |
| `missing_normals` | No `NORMAL` in glTF, no `vn` in OBJ; two non-coplanar faces share an edge | 4 verts, 2 tris; both apply the same flat-normal rule (`last triangle wins`); normals are non-zero and bit-identical; FGM1 148 B identical | VM/AOT state hash `0xC320FCC013E932EC` both doors; carts byte-identical |
| `quad` | OBJ one 4-corner face (non-triangulated) vs glTF two fan triangles | OBJ fan-triangulates to `0 1 2`, `0 2 3`; 4 verts, 2 tris; geometry/FGM1 bit-identical | VM/AOT state hash `0x3527DB29DF7F0E9A` both doors; carts byte-identical |
| `dups` | Duplicated vertices: 6 raw vertices = two copies of one triangle | Both decode 6 raw verts, 2 tris; FGM1 136 B identical; shared weld collapses to `packed_verts=3` (`src_verts=6`) | VM/AOT state hash `0x97A6559A950499B1` both doors; carts byte-identical |
| `oob.obj` | OBJ face index 99 with 3 positions | Exit 1, clean error `error: obj line 5: position index 99 OOB`, no panic | Passed through `lilac mesh` and cart declaration |
| `oob.gltf` | glTF u16 index 8 with 3 positions | Exit 1, clean error `... gltf: mesh 'mesh' primitive 0: index 8 out of range (3 vertices in this primitive)`, no panic | Passed through `lilac mesh` and cart declaration |

The existing committed `demo/forge_mesh` fixture and all old glTF gates were
left untouched.

## 6. Honest benefit

- Mixed host-authoring is compiled into ordinary LILA/SSA code at build time:
  no extra runtime interpreter layer and no extra dynamic dispatch for the
  supported scalar helpers. The fixture demonstrates one deterministic cart
  that combines C# lowering, a LILA callback, a Lua helper and Lua `print`,
  with identical output and state hash on the VM and C AOT paths.
- The importer gate turns the existing shared flat-normal and FGM1 forge rules
  into a reproducible glTF-vs-OBJ proof at raw-bit, forged-bytes, cartridge
  bytes and state-hash levels, and covers the edge cases that commonly drift
  between exporters (missing normals, quads, duplicate vertices, OOB indices).
- This slice makes no speedup claim; no timing was measured.

## 7. Not verified

- **Real .NET runtime versions / Unity**: `dotnet`, `mono`, and `csc` are not
  installed here. `LilaBridge.cs` was not compiled or executed against a .NET
  runtime; the interop test exercises the lowered C# source, not CLR code.
- **C# AOT**: no C# AOT path exists or was run.
- **ARM64**: only the local x86_64 Linux VM and C AOT builds were run; ARM64
  fixed-point/FP behavior was not exercised by this gate.
- **Wasm host calls**: Wasm was not built or run for A7; no Wasm host-call
  path was verified.
- **Live Lua VM / native Lua library**: stock Lua headers/runtime are not
  linked; only the project's Lua-to-LILA-SSA front end and `LUA = true`
  runner path are tested. Lua `print` output requires that patched runner.
- **General mixed interop**: C# + Lua in a `.cs` root, Lua calling
  LILA/C#, Lua tables/strings/globals linked into a LILA root, and live
  callbacks into C#/LILA are not supported yet.

## 8. Gate and battery

A7 gate: `bash lila_engine/scripts/test_A7_interop.sh` — **PASS=67 FAIL=0**.
`--sabotage` swaps the temp copy's `CsMix(2.0, 3.0)` call to
`CsMix(3.0, 2.0)`, asserts marker
`SABOTAGE_A7_HOST_CALL_ARG_ORDER_LANDED` landed before build, shows output
change `123` -> `129` (state hash changes), and exits **107**.

Battery on the final tree (recorded in `WORKLOG.md`): `cargo test --release`,
`test_state_gate.sh` (90/90, 9/9), `test_fp_rules.sh`,
`render_gate.sh --strict` (26/26), `freeze_goldens.sh --check` (124 files zero
drift), plus the A7 gate and sabotage.
