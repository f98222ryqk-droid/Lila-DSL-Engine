# FRONTENDS — Many Frontends, One IR, One Compiler (v84)

```text
  .lila ──(lexer/parser)────────────────▶ ast::Program ─┐
                                                        ├─▶ checker::check ─▶ synth/codegen
  .ts  ──(oxc in prod, host_parse here)─▶               │
  .cs  ──(Roslyn in prod, host_parse here)── LilaFrontIr ──(lower.rs)─┘
```

A TypeScript or C# developer never writes `.lila` text. Each host-language
frontend is a small, standalone pass that parses its NATIVE syntax and
lowers it into **one shared Rust data structure, `LilaFrontIr`**
(`compiler/src/front/ir.rs`), which sits right above `checker::check`.
There is no per-language code generator, no ".lila text emitter" step in
the build path, and no drift between languages: the four mapping LAWS are
shared tables, the IR is shared, the rest of the compiler is shared.

## The CLI doors

```
lilac front  game.ts [--emit-lila [out]]   # adapter + laws + pretty-print
lilac build  game.ts                       # -> game.libyte (same pipeline as .lila)
lilac build  Game.cs                       # -> Game.libyte
lilac render game.ts -o dir                # the v2 render synthesis reads the
                                           # frontend's render_spec
lilac watch  game.ts                       # host files re-lower on every tick
lilac aot   game.cs                        # C/LLVM lowering from a host source
```

`demo/front/game.ts` and `demo/front/Game.cs` are the proof carts — the
same game as `demo/render_world.lila`, authored in each language.

## Native error diagnostics

`LilaFrontIr` carries the original host `(file, line, col)` on EVERY
node. The lowering (`front/lower.rs`) emits one statement per line and
attaches a **host line map** to the spliced `Source`, so when the
checker, the draw-safety fixpoint, or the arena spawn-budget proof
rejects something, `diag::render_with_files` points at the exact line of
the developer's `.ts`/`.cs` file:

```
$ lilac build bad2.ts
error: bad2.ts:4:3: unknown variable 'typoed'
   3 | function update() {
   4 |   hits = typoed;
   4 |   ^
```

Law rejections are batched, rustc-style, each with a guided `note`:

```
$ lilac build bad1.ts
error: error[law-2/numbers]: Math.random: Math.random is a host RNG — non-deterministic by construction
  --> bad1.ts:3:15
   note: use Lila.rand() — the engine's seeded, snapshot/rewind-safe LCG register
error[law-2/numbers]: non-deterministic host API: wall-clock time — deterministic replay is impossible
  --> bad1.ts:4:11
   note: schedule from the frame counter `t` (a global you own)
```

## The 4 Universal Mapping Laws

How any mainstream language fits LILA. Each law has a loud rejection rule
— violations never silently degrade.

| Concept | Host construct (C# / TS) | LilaFrontIr target | Loud rejection if violated |
| --- | --- | --- | --- |
| **LAW 1 State & Entities** | `struct Enemy { fixed x; u8 hp; }` / `interface Enemy { x: fixed; hp: u8; }` / `class Player { x: number; move(dx: number) {} }` | `EntityDecl` + `FieldDecl` (mangled + display names); a class gains a mapping (see *Classes* below) | reference semantics: `string`, `object`, closures/arrows, `null`, inheritance, getters/setters |
| **LAW 2 Numbers** | `fixed`/`fp`/`number`/`float` → Q24.8; `double` → f64; `byte`..`ushort` → u8..u16; `long` → i64 | `Ty::Fixed/F64/U/S/I64` | `int`/`uint` don't fit (narrow ints cap at 16 bits — guidance offers u16/s16 or i64/u64); implicit fixed→int narrowing; wall-clock / RNG / I/O APIs (`DateTime`, `Date`, `Random`, `console`, `fetch`, …) |
| **LAY 3 Collections** | `FixedArray<T, N>`, `Pool<T, N>` (`Lila.pool` / `[LilaPool]`), `RingQueue<T, N>`, `LilaStack<T, N>`, a module-level `const xs = [1, 2, 3];` | `arr`, `pool`, `queue`, `stack` | `new List<T>()`, `new Dictionary<,>`, an array literal inside a function, any `new X(...)` inside a function |
| **LAW 4 Systems & Loops** | `Update(ref Enemy e)` / `Update()` / `Draw(in Enemy e)` / `Draw()` / `Init()`; `function update(e: Enemy)` | `FnKind::{UpdateEnt, Update0, DrawEnt, Draw0, Init}` | state writes inside `Draw*` (spawn/kill/push/field/global writes); non-canonical for-loop shapes |

### Deterministic math & RNG (LAW 2's table, `front/math_map.rs`)

| Host call | LILA intrinsic | note |
| --- | --- | --- |
| `Math.Sin` / `Math.sin` | `sin` | LUT, bit-exact Q24.8 (takes `ang` — wrap with `Lila.ang(x)`) |
| `Math.Cos` | `cos` | LUT |
| `Math.Abs` | `abs` | |
| `Math.Min` / `Max` | `min` / `max` | |
| `Math.Floor` / `Ceiling` / `Round` | `floor` / `ceil` / `round` | |
| `Math.Sqrt` / `Pow` / … | BLOCKED | no Tier-0 intrinsic — guidance suggests rationalizing / LUTs |
| `Math.random` / `Random` / `DateTime` / `Date` / `console` / `fetch` / … | BLOCKED | determinism is a compile-time property |

Unknown `Math` members are rejected as *untracked host math* — never
silently dropped.

### Global field uniqueness (LAW 1's hard edge, `front/mangle.rs`)

C# and TS allow two types to both have a field named `hp`. When fields
collide across entities/pools, the adapter name-mangles to
`TypeName__field` (`Enemy__hp`, `Player__hp`) — exactly like synth.rs
already flattens dotted struct fields — while `FieldDecl` keeps the
**display** name, so diagnostics and `LilaInterop.h/.cs` never leak the
`__` mangling. Unique field names keep their spelling (zero noise).

## The render world spec (one synthesis, any language)

`LilaFrontIr` carries `render_spec: Option<RenderWorldSpec>` (the
opt_render v2 surface). Populate it from either language and
`render_analyze.rs` reads it identically to a `.lila` `world { }` block —
one structural hash, one synthesized renderer:

```ts
// TypeScript — config calls
Lila.world({ space: "iso_2_5d", camera: "fixed_angle", angle: 35, bounds: [128, 96, 24] });
Lila.entities({ terrain: ["static_grid", 2048], actors: ["dynamic_sprites", 64] });
Lila.lighting({ sun: [-4, -8, -3, "soft_penumbra"], lamps: 4 });
Lila.style({ name: "w3", light: [0.30, 0.62, 0.85], sun: [1, 2, 1], fog: [0x8090A8, 4.0, 16.0], quantize: 24 });
Lila.render({ prims: [["sphere", "orbs", 64], ["capsule", "beams", 16]], style: "w3", maxPrims: 224, tile: 32 });
```

```csharp
// C# — attributes
[LilaWorld(Space = "iso_2_5d", Camera = "fixed_angle", Angle = 35, Bounds = "128 96 24")]
[LilaLayer(Name = "terrain", Kind = "static_grid", Max = 2048)]
[LilaLighting(Sun = "-4 -8 -3 soft_penumbra", Lamps = 4)]
[LilaStyle(Name = "w3", Cel = "0.30 0.62 0.85", Sun = "1 2 1", Quantize = 24)]
[LilaRender(Prims = "sphere orbs 64; capsule beams 16;", Style = "w3", MaxPrims = 224, Tile = 32)]
```

## The runtime API surface (host side)

| LILA | TypeScript | C# |
| --- | --- | --- |
| `spawn Orb { x: 1.0 }` | `Lila.spawn(Orb, { x: 1.0 })` | `Lila.Spawn(new Orb { x = 1.0 })` |
| `kill(e)` | `Lila.kill(e)` | `Lila.Kill(e)` |
| `drawq(#orbs, …)` | `Lila.drawq("orbs", …)` | `Lila.Drawq("orbs", …)` |
| `draw_text(#hud, …)` | `Lila.text("hud", …)` | `Lila.Text("hud", …)` |
| `draw_num(v, …)` | `Lila.num(v, …)` | `Lila.Num(v, …)` |
| `key(#left)` | `Lila.key("left")` | `Lila.Key("left")` |
| `count(Orb)` / `rand()` / `anim(#bob, t)` / `ang(x)` | `Lila.count(Orb)` / `Lila.rand()` / `Lila.anim("bob", t)` / `Lila.ang(x)` | `Lila.Count(Orb)` / `Lila.Rand()` / `Lila.Anim("bob", t)` |
| `for (o: Orb) { }` | `for (const o of Lila.all(Orb)) { }` | `foreach (var o in Lila.All<Orb>()) { }` |
| `for (i: 0..4) { }` | `for (let i = 0; i < 4; i++) { }` | `for (u8 i = 0; i < 4; i++) { }` |
| `push Trail { x: 1.0 }` / `remove(t)` | `Lila.push(Trail, { x: 1.0 })` / `Lila.remove(t)` | `Lila.Push(new Trail { x = 1.0 })` / `Lila.Remove(t)` |
| `pool Trail (256) { … }` | `interface Trail { … }` + `Lila.pool(Trail, 256)` | `[LilaPool(Capacity = 256)] public struct Trail { … }` |
| `queue Q (64)` / `stack S (64)` | `Lila.queue("Q", 64)` / `Lila.stack("S", 64)` | `public static RingQueue<u8, 64> Q;` / `LilaStack<u8, 64> S;` |
| globals | `Lila.global({ t: ["u16", 0], aim: ["fixed", 48.0] })` | `public static class G { public static u16 t = 0; … }` |
| text/anim atoms | `Lila.textSource("hud", "WORLD")` / `Lila.animSource("bob", [[0,0],[32,20]])` | `[LilaText(Name="hud", Value="WORLD")]` |

`Math.*` maps through the LAW-2 table above; user helper functions map
1:1 (name kept, casing kept).

## Classes, module state and arrays (v85)

A plain TypeScript file — classes with methods, module-level `let`/`const`,
array literals, `Math.sqrt`, `console.log` — now lowers, or is rejected
with a named reason and a rewrite. The mapping:

| Host | LILA |
| --- | --- |
| `class C { f: number; m() {} }` | a class of scalar fields becomes an entity. **Method** bodies become flat helpers; there is no `this` in the cartridge |
| `const p = new C(48);` (module level) | one flat instance: each field becomes a global (`p_f`, the constructor's literal argument wins over the field default), each method becomes a helper (`p_m`), and `p.m(1)` becomes `call p_m(1.0);` |
| `Lila.spawn(C, { … })` on a class | `entity C` — rows, `update(e)`, `draw(e)`. A method of a spawned-only class becomes an **entity-parameter helper**: `m(n)` → `fn C_m(self_: C, n: fixed)`, and `e.m(1)` → `call C_m(e, 1);` |
| `new C()` inside a function | rejected (`law-3/collections`): LILA allocates nothing at run time — spawn a row or build the instance at module level |
| `const N = 4;` / `let score = 0;` | a global with the width the literal implies (whole → `u16`/`s16`, decimal → `fixed`, `true`/`false` → `bool`). LILA has no `const`: the value is writable state |
| `const xs = [1.5, 2.5];` | `arr fixed[2] xs;` plus a `<name>_n` counter, and the cells are written once from a synthesized `init()`. `xs.push(v)` stores at the counter and stops at the capacity; `xs.length` reads it |
| an array literal inside a function | a local fixed array: declared once as a global `arr T[N] <name>` and its cells are **refilled where the literal is written**, so it still reads like a local. `length`/`push` work on it too. Zero allocation — the cells are cart state, exactly like every other global (this is what keeps snapshot/rollback exact) |
| a fn with a local array literal that calls itself | builds, with a `warning[law-3/collections]`: the cells are shared cart state, so a nested call overwrites the cells the outer call still uses. The fix is in the warning: keep the literal out of the recursive path, or pass the one cell as a parameter |
| `for (const x of arr)` | `for (__iN: 0..cap) { let x = arr[__iN]; … }` — walks the cells of a fixed array (`for (const o of Lila.all(T))` still walks entities) |
| `Math.sqrt(x)` | `fixed(fsqrt(f32(x)))` — the engine's bit-exact software root |
| `Math.pow(x, 3)` | `x * x * x` (a whole-number exponent 0..8 known at compile time); anything else is rejected with the product form as the fix |
| `Math.sin(x)` / `Math.cos(x)` | `sin(ang(x))` / `cos(ang(x))` — the LUT takes an angle |
| `Math.exp` / `log` / `tan` / `asin` … | rejected: outside the deterministic LUT vocabulary, with a plain-words fix |
| `switch (x) { case 1: … break; default: … }` | if / else-if chain on the discriminant. Case labels are literal numbers; a case must end in `break` (a fallthrough is a named rejection) |
| `const { x, y } = p;` / `const { x: px, y: py } = p;` | one local per field of a flat record. Rest, nested patterns and defaults are named rejections |
| `function f(a: number, b: number = 2)` | trailing literal defaults only. A call with a missing trailing argument gets the literal. A non-literal default, or a required parameter after a defaulted one, is a named rejection |
| `function f({ x, y }: Point)` | one parameter per field of a known record; a call `f(p)` expands to `f(p.x, p.y)` |
| `--error-format json` (`front`, `build`) | one JSON object per diagnostic on its own line, keys `file`, `line`, `column`, `code`, `law`, `message`, `note`; plain text is the default |
| `Math.hypot(a, b[, c])` | `fixed(fsqrt(f32(a*a + b*b [+ c*c])))` — the engine's exact software root over a fixed sum of squares. Two or three arguments |
| `Math.atan2(y, x)` | `atan2(y, x)` — the deterministic CORDIC opcode (OP_ATAN2). Argument order is unchanged (y first). The result is an **angle**, not a radian number: 4096 units per turn, 0 = up, clockwise, with `sin(angle)`/`cos(angle)` matching the direction (x, y) under `vx = sin(rot), vy = -cos(rot)`. Plain-number math on the angle is a compile error (mismatched types `Ang`/`Fixed`), so it cannot silently change meaning. Convert with `Lila.rad(angle)` (`rad(ang)` in LILA, Q24.8 radians) before ordinary math |
| `console.log(a, b)` | dropped (a `//` comment in the emitted text); its arguments are never evaluated, so strings and template literals inside are fine |
| `===` / `!==` | `==` / `!=` (no reference types to distinguish) |
| `j++` / `j--` / `++j` | `j = j + 1` / `j = j - 1` |
| `const f = (x: number) => x * 2;` | a plain helper fn `fn f(x: fixed) { return x * 2; }`; calls become `f(...)`. An arrow that **captures** a local is rejected (`law-1/state`): pass the value in as a parameter |
| a template literal in a value position | rejected (`law-1/state`): text is a compile-time atom — `Lila.textSource("hud", "SCORE")` then `Lila.text("hud", …)` |
| `const p = { x: 1.0, y: 2 };` | a flat record: one global per scalar field (`p_x`, `p_y`); `p.x` reads and `p.x = 1` writes that global. A non-literal field value is a named rejection |

**Two hard promises hold for every file:** the adapter never panics (a
malformed token stream, an unterminated template, a BigInt literal or an
unknown character is a `front/syntax` diagnostic with a position), and a
clean `lilac front` means the emitted text compiles — the verb runs the
printed LILA through the real parser, checker and codegen before it says
`laws: 4/4 PASS`.

`scripts/test_front_ts.sh` is the acceptance gate: it runs `front` and
`build` on every `demo/front/*.ts` example and exits non-zero, naming the
file and the message, if any of them fails.

### Fuzzing the front end (Q10)

`scripts/fuzz_front_ts.py` writes a corpus from a FIXED seed (20261214, 200
files, `demo/fuzz/corpus/`), so every run is the same file list. Each file
must pass three steps in order: `front` (no crash), `front --emit-lila`
(text produced), `build` (the text compiles). A panic, a hang, or a result
that disagrees with `demo/fuzz/expected.tsv` is a finding.

The 200-file run found two real defects, both now fixed at the root:

* **an f32 value into a fixed array cell** emitted `arr[0] = a;` and died at
  the lowered-text stage (9 files). The cell is `fixed`, so the number now
  carries the cell's cast: `arr[0] = fixed(a);` (`front/retype.rs`,
  `target_ty`);
* **the fused-multiply-add zero** was synthesised as a bare `0`, which lowers
  as an INTEGER cell (`Int - F32` is a checker error). It now says
  `f32(0.0)` (1 file).

One class found with hand-cut reproducers stays an OPEN LAW, and it is
named: assigning a decimal expression into an integer global
(`let n = 0; ... n = n - 1.5;`) used to die at the lowered-text stage; it is
now `error[law-2/numbers]: global `n` is an integer (u16) but this write
produces a decimal — LILA never narrows a decimal into an integer silently`,
with the host line and a fix (`front/laws.rs`, `law2_narrowing`). Fixtures:
`demo/fuzz/cases/`.

`scripts/test_front_fuzz.sh` is the gate: the corpus count is pinned at 200,
every committed file must equal the generator, every result must match the
table, the six named fixtures must give their exact messages, and a mutated
expectation table must fail by name (the teeth).

## `--emit-lila` (the debugging tool)

```
$ lilac front demo/front/game.ts --emit-lila
```

prints EXACTLY what the compiler consumes — the lowering runs the emitted
text through the production `.lila` parser, so the pretty-printer and the
build can never disagree. The output carries the host line map (one
statement per line), and the `Orb__x`-style spellings show where the
global-uniqueness law mangled colliding fields.

## Architecture notes & honest limits (v84)

* **The adapter parser here is a hand-written deterministic-subset core**
  (`front/host_parse.rs`, ~2.5k lines incl. tests). In production the
  native parsers replace it — oxc for TypeScript, Roslyn for C# — while
  the LAWS, the IR emission, and everything downstream stay identical.
  The span discipline is the contract both must honor.
* **The lowering is a text round-trip through the real parser** (by
  design — see `front/lower.rs`). A direct in-memory `Program`
  constructor is a later optimization; the contract is that `--emit-lila`
  output stays identical to what the compiler consumes.
* **Compound assignments expand** (`e.x += 1` → `e.x = e.x + 1`) — the
  targets in the subset are idents/fields, so the double spelling is
  side-effect-free. Index targets with call-bearing indices are not in
  the subset.
* **Column precision on checker errors is best-effort** (the file:line is
  exact; the caret column is the emitted column).
* Not yet in the subset: `switch` (use if/else chains), structs nested in
  globals, sprites/music/sfx authoring from host languages (declare those
  in a small companion `.lila` or via forge), `dict` from host languages.


## Lua 5.4 subset (Slices 15a-15f: coroutines)

`.lua` sources go through their own front end, not the host-language IR:
`compiler/src/front/lua_lex.rs` (tokens with line/col), `front/lua.rs`
(recursive-descent parser, `LTy` type inference fixpoint, named
`E_LUA_UNSUPPORTED_*` errors), and `front/lua_lower.rs` (direct lowering to
`lila_ssa::Module`). `front::load_source` wraps the filename in a synthetic
LILA source for the cart metadata and stores the prebuilt module in
`Source.prebuilt_ssa`; `compile_source` verifies that module with
`lila_ssa::verify` and skips AST lower, optimizer and DFE. `lilac ssa` also
uses the prebuilt module.

Supported syntax: locals/assignment, arithmetic (`+ - * / // % ^`) and
comparisons, `if`/`elseif`/`else`, `while`, `repeat`/`until`, numeric and
generic `for`, functions (including multiple returns), closures capturing
locals, table constructors and `t[k]` / `t.k`, `#t` and `#s`, `nil`,
`and`/`or`/`not`, `print`, `type()`, `error`, `assert`, `pcall`, `xpcall`,
`setmetatable`, `getmetatable`, `rawget`, `rawset`, `coroutine.create`,
`coroutine.resume`, `coroutine.yield`, `coroutine.status`, `coroutine.wrap`,
`coroutine.isyieldable`, `coroutine.close`, and the needed `string`
(`len`, `upper`, `lower`, `sub`, `rep`, `byte`, constant `..`) and `math`
(`floor`, `ceil`, `abs`, `min`, `max`, `sqrt`, `pow`, plus `sin`/`cos` lowered
through the bridge).

**Value model (Slice 15b):** a dynamic Lua value is an SSA pair
`(tag: I32, payload: raw f32 bits)`. Tags are **0 nil (no payload), 1 number
(f32 bits), 2 boolean, 3 table handle, 4 string pool index, 5 function**.
Static `LTy::Num`/`Bool`/`Table` values keep the single-register fast path;
dynamic globals are stored as `name: f32` payload plus `name__tag: s16`, and
dynamic call arguments pass the extra tag. `nil` can live in a table entry, a
global and a call argument. Assigning `t[k] = nil` removes the entry (shifts
the remaining entries and recomputes `#t`); a missing key returns `nil`, never
an error. Indexing a nil value is the named runtime error
`E_LUA_RUNTIME_INDEX_NIL: attempt to index a nil value` (indexing a non-table
is `E_LUA_RUNTIME_INDEX_NON_TABLE`).

**Strings (Slice 15b):** every string literal is interned at compile time in
one pool baked into the cart cold-data trailer as a global array
`arr u32[N] __lua_strpool = [...]` (array id 0, so it costs zero init
instructions). The packed cells are `[count, offsets[0..count], total_bytes,
packed little-endian bytes as u32 cells]`. The six type names
`"nil","number","string","table","function","boolean"` are fixed at pool
indices 0..5; user strings follow in lowering encounter order. String
identity is the pool index, so equality and ordering compare indices; `#s`
returns the byte length; `type(x)` returns one of the interned type-name
indices, so `type(x) == "table"` works. `print` renders nil as `nil` and
prints string bytes.

**Dynamic strings are a named gap.** Concatenating two non-constant strings,
or building any string at run time (`tostring`, `tonumber`, non-constant `..`),
returns `E_LUA_UNSUPPORTED_DYNAMIC_STRING` with line:column. The same named
error stays for an error message built at run time. There is no runtime side
table and no allocator anywhere in this slice.

**Errors and pcall (Slice 15c):** `error(value)` raises an error carrying an
interned string constant (tag 4), a number (tag 1), a table handle (tag 3) or
nil (tag 0) plus the call's line and column. `error(v, 1)` and `error(v, 2)`
both work; the level is recorded only and never used to build a traceback.
`assert(cond, msg)` raises `msg` (or `"assertion failed!"`) when `cond` is
false/nil, and returns all its arguments when `cond` is true. `pcall(f, ...)`
returns `true, results...` or `false, errvalue`; `xpcall(f, handler, ...)`
calls a plain Lua handler (no captured upvalues) with the error value, and a
handler that raises itself ends the run with a named error. 15b runtime
errors (indexing nil/non-table, calling a non-function) are catchable by
`pcall` and use the same value model. **No rollback is implemented:** a caught
error leaves tables and globals in the state they had at the point of the
error, so changes committed before the failed call remain; partial table-write
rollback is not done. Multiple-return functions compile with a Void LILA
return and push results into the runtime result buffer.

**Uncaught errors:** the runner prints `E_LUA_RUNTIME_ERROR:<line>:<col>:
<value>` to stderr, where `<value>` is printed as `nil`, a number, a string or
`table`, then exits with status 1. Legacy 15b index/call error lines follow
the unified line for those runtime errors. `debug`, `debug.*` and `traceback`
stay named unsupported errors.

**Numbers (stated limit):** Lua `number` lowers to strict IEEE-754 **f32**
(`SsaTy::F32` / LILA `f32`). There is no separate 64-bit integer subtype.
`//` and `%` use floor semantics on f32; division/modulo by zero yields NaN
in this subset. Every global store and phi input is canonicalized with
`CanonF32` (constant canonical values skip the extra copy).

**Tables:** a table is a generational u32 handle over a 4096-byte SimArena
payload (`runtime/src/lua_rt.zig`): 16-byte header (`len`, `count`), 16-byte
entries (`key_kind` at 0, `key` at 4, `val` at 8, `val_tag` at 12), capacity
255 entries. String keys are compiler-interned pool indices; integer keys are
f32 values. The old `key_kind`/`key`/`val` offsets are unchanged; the new
`val_tag` grows the entry in place with no wire or opcode change. Missing keys
return nil. The array+hash behaviour, holes and nil removal are identical on
Zig, C AOT and LLVM AOT.

**Runtime bridge:** one extended opcode `LUA_OP` (`0xFE0E`,
form `u8,u8,u8`, tier bridge) in `spec/render_spec.toml`; the selector is `a`
and the string-key flag/extra immediate is `b`. `runtime/src/vm.zig`
implements selectors 0..22 from Slice 15a, selectors 23..36 from Slice 15b
(`set_tag` with string key, `get_pay`, `get_tag`, `print_value`, `raw`,
`to_num`, `truthy`, `check_table`, `type_of`, `str_cmp`, `str_len`, `val_eq`,
`len`, `pad`), and selectors 37..47 from Slice 15c (`lua_pcall`, `lua_xpcall`,
`lua_error_pos`, `lua_reset`, `lua_ret_push`, `lua_res_get_pay`,
`lua_res_get_tag`, `lua_check_table_long`, `lua_error_long`,
`lua_call_non_function_pos`, `lua_call_non_function_long`; positioned
selectors encode line/col in `b`/`c`), selectors 48..65 from Slice 15e
(`lua_mt_regs`, `lua_mt_keys`, `lua_mt_setmeta`, getmeta tag/payload,
rawget/rawset string/number tag/payload, mt get/set string/number, mt table
check), and selectors 66..78 from Slice 15f (coroutine regs/keys, create,
resume, yield, resumed-arg pay/tag, status pay/tag, isyieldable, close, wrap
call, pcall-wrap), behind the comptime `LUA` knob
(`engine_config.zig` and `engine_profiles.sh`, default **false**). No new
opcode and no wire version change; with `LUA=false` every existing entry offset
and the Wasm pin are byte-identical. The Lua runtime lives in
`runtime/src/lua_rt.zig` and is only referenced in the comptime `LUA` arm, so
a Lua-off build (including Wasm) does not link it. `lua_rt` print helpers are
no-ops on `wasm32-freestanding`. Error state and the result buffer live in
static variables in `lua_rt.zig` outside the hashed `c.mem`, so a caught error
clears its state without perturbing the state hash.

**Metatables (Slice 15e):** `setmetatable(t, mt)`, `getmetatable(t)`,
`rawget(t, k)` and `rawset(t, k, v)` are builtins. `t` must be a table;
`mt` must be a table or nil; `setmetatable` returns `t`; `getmetatable` on a
plain table returns nil. Named errors are `E_LUA_MT_BAD_TABLE`,
`E_LUA_MT_BAD_VALUE`, `E_LUA_MT_NOT_TABLE` and `E_LUA_MT_DEPTH` (chain over 8,
with line and column). A missing raw key uses `__index`: a table is searched
with recursion through its own metatable; a function is called as `f(t, k)`
and its first result is used. A missing raw key on `t[k] = v` uses
`__newindex`: a table receives the write with recursion; a function is called
as `f(t, k, v)`. Raw get/set never consult a metatable; `t[k] = nil` removal,
`#t`, `type()`, `print` and the string rules work through this path.

**Metatable storage:** links are deterministic gameplay state and live in the
hashed tail cells `16000..16383` of the existing `__ssa_regs` global array
(192 slots x 2 u32 cells, `[table_handle+1, metatable_handle]`, 0 = free).
Those cells are zero in every 15a/15b/15c fixture, no table layout moved, and
all old pinned hashes are unchanged. Sources without `setmetatable` keep the
old table get/set path. The cost is 384 reserved cells (1,536 B) at the tail
of the existing 16,384-cell array when metatables are used. Function
metamethods use a dynamic ABI (payload/tag params, two-cell result through the
result buffer) and run through `luaProtectedExec`, so `pcall` catches
metatable errors.

**Coroutines (Slice 15f):** the supported API is `coroutine.create(f)`,
`coroutine.resume(co, ...)`, `coroutine.yield(...)`, `coroutine.status(co)`,
`coroutine.wrap(f)`, `coroutine.isyieldable()` and `coroutine.close(co)`.
`resume` returns `true, ...` on a yield or normal finish and `false, <error
value>` when the body raises, using the 15c error value model; `wrap(f)` returns
a function that resumes and re-raises a body failure at the call site;
`status` returns the interned names `suspended`, `running`, `normal` or `dead`.
`yield` is allowed only as a statement (bare call, `local ... = yield(...)`, or
assignment to names) in a coroutine body, including inside loops and if
branches; a yield inside an expression is the compile-time named error
`E_LUA_UNSUPPORTED_YIELD_SITE:line:col`. A yield in a non-coroutine function
or in main is the runtime error `E_LUA_UNSUPPORTED_YIELD_SITE:line:col`; a
yield across a `pcall` boundary is `E_LUA_CORO_NESTED_YIELD:line:col`; a
coroutine resuming itself is `E_LUA_CORO_SELF_RESUME:line:col`; resuming a dead
coroutine is `E_LUA_CORO_DEAD:line:col`; an invalid handle is
`E_LUA_CORO_BAD_HANDLE:line:col`; creating a 17th simultaneously live
coroutine is `E_LUA_CORO_CAP:line:col`. These structural errors are catchable
by `pcall` (false, nil under the 15c model) and exit 1 uncaught.

**Coroutine lowering and storage:** no AST heuristic and no second interpreter.
Each coroutine body is lowered to a normal verified LILA-SSA function with a
dynamic payload/tag parameter ABI. Every `yield` statement lowers to a
`LUA_OP` selector carrying its source line, column and site id. At yield the
runtime saves the body VM frame and the body's live SSA register frame out of
`__ssa_regs` into static arrays in `lua_rt.zig`, zeros the hashed region, and
records the next instruction pc as the saved resume point for that site.
Resume restores the frame and region at the current frame base and enters the
interpreter at the saved pc; there is no allocator and no dynamic stack. Each
coroutine gets one fixed frame whose size is computed at compile time from the
body's maximum live SSA register count and patched into the create metadata; a
cap of 16 live slots exists and a 17th create is `E_LUA_CORO_CAP`. The frame
size and register count are baked into the cart; coroutine slots are never
reused or garbage-collected. Coroutine frames, saved locals, spilled
registers, resume arguments and yield buffers live in static storage outside
`c.mem`; **coroutine internals are not in the state hash**. The gate proves
this with a knob-on build that poisons the static coroutine frame at yield:
its output and 60-tick state hash equal the knob-off build. Gameplay values
read or written by Lua code still live on the hashed path (globals, tables,
`__lua_strpool`, `__ssa_regs`). Limits: no `pcall`-across-yield continuation,
no coroutine GC/slot reuse, no `coroutine.running` handle value API, no Wasm Lua execution, and a wrapper must be held in a local and
called directly (it cannot be passed through `pcall` as an unknown value; the
supported form is `pcall(g, ...)` on a statically bound wrap local).

**Other metamethods are deliberately absent:** `__call`, `__len`,
`__tostring`, `__eq`, `__lt`, `__le`, `__concat`, `__add`, `__sub`, `__mul`,
`__div`, `__mod`, `__pow`, `__unm`, `__band`, `__bor`, `__bxor`, `__bnot`,
`__shl`, `__shr` and the rest are neither called nor errors; they are plain
misses (ignored) and built-in behavior (`#`, `type`, `print`, comparisons,
arithmetic) is unchanged. There is no `__metatable` protection, no weak
tables and no `__gc`.

**Unsupported constructs return named errors with line:column:**
`E_LUA_UNSUPPORTED_GOTO`, `_METATABLE`, `_REQUIRE`, `_IO`,
`_OS`, `_VARARG`, `_BITWISE`, `_BREAK`, `_DYNAMIC_STRING`, `_METHOD`,
`_DEBUG`, `_TRACEBACK`, plus lexical/parse errors as `E_LUA_LEX` /
`E_LUA_SYNTAX`. `nil`, multiple returns, `error`, `assert`, `pcall` and
`xpcall`, metatables (`__index`/`__newindex` only), `setmetatable`,
`getmetatable`, `rawget`, `rawset` and the coroutine subset above are now
supported; methods (`:`) remain a named gap, and `io` and `os` stay named
unsupported errors. LSP scope (stdio JSON-RPC diagnostics, symbols,
go-to-definition, completion; plain VS Code extension folder) is Slice 15d
below.

**Gate:** `scripts/test_lua_frontend.sh` compiles 53 pinned `.lua` fixtures
(25 from 15a/15b/15c + 10 for metatables + 18 for coroutines), verifies every
emitted module, asserts exact unsupported codes
(`E_LUA_UNSUPPORTED_DYNAMIC_STRING` with line:column,
`E_LUA_UNSUPPORTED_YIELD_SITE:2:32` for yield in an expression,
`E_LUA_UNSUPPORTED_DEBUG`, `E_LUA_UNSUPPORTED_TRACEBACK`), the runtime
`E_LUA_RUNTIME_INDEX_NIL` error, fifteen uncaught exit/stderr checks (the five
15c values, four metatable errors and six coroutine errors), and an
`E_SSA_VERSION` rejection. Every completion fixture (28 `.lua`/`.lila` pairs,
including `coro_close`, plus 18 pinned coroutine hashes) proves the same
60-tick state hash on Zig, C AOT and LLVM AOT. It measures Wasm off/on and
the pool-bearing cart, asserts the default Wasm pin is unchanged, proves
dead-feature stripping (`lua_rt.zig` replaced by `@compileError` in a LUA-off
build still matches the pin), runs the knob-on static-coroutine-frame poison
probe against knob-off (same output and hash), and runs fifteen sabotage legs
asserted landed before build/run: the twelve 15a/15b/15c/15e legs plus resume
restarting at top, yield returning nil instead of resumed arguments, and the
coroutine cap removed so the 17th create succeeds.

## LSP and VS Code extension (Slice 15d)

`lilac lsp --stdio` is a JSON-RPC 2.0 Language Server over stdin/stdout with
`Content-Length` byte framing and `\r\n\r\n` header termination. It runs on
the existing `lilac` binary (one new subcommand, no second binary).
Capabilities advertised by `initialize`: `textDocumentSync: 1` (Full),
`documentSymbolProvider: true`, `definitionProvider: true`.

Supported methods: `initialize`, `initialized`, `shutdown`, `exit`,
`textDocument/didOpen`, `textDocument/didChange` (full text),
`textDocument/didClose`, `textDocument/documentSymbol`,
`textDocument/definition`. Documents are kept in memory by URI; a request
for an unopened `file://` URI tries to read it from disk.

**Diagnostics** are produced by the real front ends, never a second parser:

- `.lua`: `front::lua::compile_lua` (existing `lua_lex.rs`, `lua.rs`,
  `lua_lower.rs` and the LILA-SSA verifier). Every returned `E_LUA_*` (and
  `E_SSA_*` verification error) becomes one diagnostic. Positioned Lua
  errors (`E_LUA_<CODE>:line:col: message`) are converted from 1-based
  front-end coordinates to LSP 0-based positions. Errors with no source
  position use 1:1.
- `.lila`: existing LILA `lexer::Lexer` and `parser::Parser`; lex/parse
  errors become diagnostics with named codes `E_LILA_LEX` and
  `E_LILA_PARSE` (the original front-end text is kept in the message).
  The full LILA checker/optimizer is **not** run by the LSP.
- Anything else: an empty diagnostic list, no crash.

Each diagnostic has `severity: 1` (error), `source: "lila"`, the named code
and a message containing that code. `textDocument/publishDiagnostics` is
sent after `didOpen` and each `didChange`; a successful parse sends an empty
list. `didClose` clears the list.

**Symbols and definition:** `documentSymbol` lists every top-level function
and top-level global assignment/declaration with `name`, `kind` (12 function,
13 variable), full `range` and `selectionRange`. For Lua these are
`function f(...) ... end` and top-level `f = ...` statements in main; nested
functions are not listed. For Lila these are top-level `fn name` declarations
and fields or arrays declared in top-level `global { ... }` blocks.
`definition` returns the same-file declaration `range` for a call or name
reference by matching the identifier under the cursor; it returns `null`
if no declaration or identifier is found. Cross-file definition is not done.

**Protocol errors** are named and keep the server alive:

- `E_LSP_BAD_FRAME`: malformed header, missing/invalid `Content-Length`, or
  truncated frame; the error response is sent and reading continues.
- `E_LSP_BAD_JSON`: invalid UTF-8 or invalid JSON body.
- `E_LSP_BAD_REQUEST`: non-object request, wrong `jsonrpc`, missing
  method, or missing/invalid parameters for a supported method.
- `E_LSP_UNKNOWN_METHOD`: unsupported method name.

On `exit`, the process exits 0 if `shutdown` was received, otherwise 1.

**VS Code extension**: `editors/vscode-lila/` is a plain folder with no build
step and no npm dependencies: `package.json` (`lila` language id, `.lila`
and `.lua` associations, grammar and language configuration), `syntaxes/
lila.tmLanguage.json`, `language-configuration.json` (comments, brackets,
auto-closing pairs), `extension.js` (plain CommonJS using only Node built-ins
and `vscode`; spawns `lilac lsp --stdio`, frames JSON-RPC itself, turns
`publishDiagnostics` into a `DiagnosticCollection`, exposes `lila.lilacPath`
and `Lila: Restart Language Server`), and `README.md`. It does not vendor
`vscode-languageclient`. The extension is statically checked and the server
is transcript-tested; the extension itself is **not verified** in a real VS
Code session on the headless build machine.

**Not done:** completion, hover, formatting, rename, references, workspace
symbols, nested-function symbols, cross-file definition, full LILA
checker/optimizer diagnostics in the LSP, and diagnostics for languages other
than `.lua` and `.lila`.

**Gate:** `scripts/test_lsp.sh` runs a Python stdlib stdio client against the
real `lilac lsp --stdio`, validates the extension JSON files with Python and
`extension.js` with `node --check`, and builds three sabotaged binaries
(diagnostic column off by one, definition wrong range, documentSymbol empty)
with markers asserted in the tree before build; each must make the gate red.
