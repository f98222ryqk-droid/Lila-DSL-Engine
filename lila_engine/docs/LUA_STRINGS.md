# Lua strings in the bounded OutArena pool (Slice D2a)

## Where Lua strings lived before D2a

- Every string was a **compile-time literal** baked into the cart's global
  `__lua_strpool` (array id 0): a count, an offset table, then the literal
  bytes. Lua locals that held strings (`local s = "abc"`) stayed compile-time
  `Val::Str` values in the lowering, with no runtime payload.
- `..` was **constant-folded** when both sides were known strings. If either
  side was a runtime value, lowering rejected it with
  `E_LUA_UNSUPPORTED_DYNAMIC_STRING:<line>:<col>`; the old
  `tests/lua/dynamic_string.lua` and `dynerr.lua` fixtures pin that error at
  `3:8`.
- `string.len`, `string.byte`, `string.upper`, `string.lower`, `string.rep`,
  `string.reverse` and `string.sub` were evaluated only by `eval_const_str` on
  literal arguments. A dynamic argument was a compile error. `string.format`
  and `string.char` were not in the subset (the type checker did not know
  them). `tostring` was not a string-producing builtin.
- Long bracket strings `[[...]]` were lexed as literals, so they went straight
  into the baked literal pool and never had a runtime representation.
- Table keys used literal string pool indices only; there was no runtime
  string value to hash or compare as a key.

So before D2a a Lua program could not build a string at run time at all: no
loop accumulator, no number-to-string conversion, no dynamic `rep`, no
formatted key.

## What D2a adds

- Runtime strings are values of Lua type `LTy::Str`, carried in the existing
  SSA F32 register path as a payload handle with tag `TAG_STR`. This lets a
  string flow through locals, `if`/loop phis (a compile-time `Val::Str` that a
  loop mutates is promoted to a runtime register before the loop header),
  function arguments, returns, table values and `pcall` results.
- **Static string literals stay in `__lua_strpool`.** Only strings built at
  run time allocate in the OutArena, so existing literal-heavy carts keep their
  old bytes and hashes.
- **Dynamic pool**: the OutArena `.strings` section, byte offset **3136**
  (immediately after Slice C1's 3136-byte label/text rows), fixed cap
  **960 bytes** (3136 + 960 = 4096, the page `strings.reset` already reserves
  on native and inside the first 64 KiB slab on Wasm). There is no new
  section and no change to `out_arena.zig`/`strings.zig`.
- **Slot layout**: `[len u32 little-endian][bytes...]`, padded up to a 4-byte
  boundary. A **dynamic handle** is `0x80000000 | pool_byte_offset`; bit 31
  separates it from a literal pool index. Because the 4-byte header is inside
  the 960-byte cap, the largest single dynamic string is **956 bytes**.
- **Bump-only, no free list.** Each successful allocation advances
  `str_pool_used`; bytes are never reused or freed. `resetVm()` (called by
  `engine.init`) sets `str_pool_used = 0`, so every run starts with the full
  960 bytes and the same allocation order. Pool contents are not part of the
  engine state hash; determinism is checked by exact printed bytes and the
  unchanged state hash for the cart.
- **Content comparison**: dynamic and static strings compare equal by bytes
  (`strEqual`/`strCmp`/`strIndexCmp`), not by handle. Ordering is
  byte-lexicographic; `valEq` and table-key matching use the same rule.
- **Stdlib selectors** `LUA_OP` 79..88 call runtime helpers in
  `runtime/src/lua_rt.zig`: concat, upper, lower, reverse, rep, sub, byte,
  char, format, tostring. `lua_rt.zig` also makes `#`, equality/order, table
  keys, `print`, `valEq` and `keyMatch` understand dynamic handles.

## Cap behaviour

When the next padded slot would exceed 960 bytes, allocation fails cleanly:

1. It does **not** write a partial slot, does **not** advance the used cursor
   and does **not** truncate or wrap. Previously allocated strings stay valid.
2. A `pcall` around the operation catches it and returns `false`; the fixture
   then proves an existing 956-byte string still reads back with length 956
   and byte 97, and a later small allocation still starts at the old cursor.
3. Uncaught, the engine prints the stable stderr line and exits with status
   **1** (no crash, no silent truncation):

```
E_LUA_RUNTIME_ERROR:4:24: nil
E_LUA_STRING_POOL_FULL:4:24: dynamic string pool is full (960 bytes)
```

The error code is `14` (`E_LUA_STRING_POOL_FULL`), with the source line and
column of the string-building call. Other new error codes: `15` wrong string
argument type, `16` `string.char` value outside 0..255, `17` unsupported
`string.format` specifier. `string.byte` keeps the old subset rule that an
out-of-range index returns `0.0`.

## Covered edge cases and exact expectations

Run by `scripts/test_D2a_lua_strings.sh`; every normal fixture runs on the VM,
on the C AOT path and a second VM time. Exact output, exact error lines and
state hashes must match (see gate table below).

| Case | Fixture lines / expression | Expected result |
|---|---|---|
| Empty string concat | `"" .. ""`, `"[" .. de .. "]!"`, `de = string.rep("", 5)` | lengths `0`, `0`; output `[]!`; `de` allocates one 4-byte length-0 slot, then concat produces a dynamic zero-length string |
| Number to string | `"n=" .. 42`, `tostring(42)`, `tostring(3.5)`, `string.format("%s:%d:%%", "v", 7)`, `string.format("%s=%s", "flag", true)` | `n=42`, `42`, `3.5`, `v:7:%`, `flag=true` |
| `string.rep` zero | `string.rep("ab", 0)` (literal) and `string.rep("ab", z0)` with dynamic `z0=0` | one empty line and length `0` for each: no payload bytes, one 4-byte length-0 slot per dynamic call |
| `string.rep` large / dynamic | `string.rep("xy", 5)`, `string.rep("z", n)` (`n=3`), `string.rep("ab", n)` (`n=20`) | `xyxyxyxyxy`, `zzz`, 40 chars `ab` repeated 20 times, length `40`; `string.rep("x", 5000)` hits the pool-full error |
| `string.sub` negative and out-of-range | `("abcdef", 2, 4)`, `(-3, -1)`, `(-99, 2)`, `(5, 99)`, `(4, 2)`, `(0, 0)` | `bcd`, `def`, `ab`, `ef`, empty, empty |
| `string.byte` / `string.char` round trip | `byte("A")`, `char(65)`, `char(byte("Z") - 1)`, `char(65, 0, 66)`, `byte(char(66))` | `65`, `A`, `Y`, a 3-byte string, `66`; embedded zero stays in the middle |
| `#` with embedded zeros | literal `"a\0b"`, dynamic `zc` (`"a\0b"`), `#t.key` | `3`, `3`, `4` (length counts bytes, not a C-string terminator) |
| Dynamic table keys | `k1 = string.format("k1")`, `k2 = string.rep("k", 1) .. "1"` (different handles, same bytes); `t[k1]=10`, `t[k2]=10`, `t["k1"]` | assignment/read agree by content: `10`; `t[k2]=15` is then read by `t[k1]` as `15`; `t["n" .. 7]` is read by `t["n7"]` as `dynval` |
| Pool full inside `pcall` | `d2a_cap_boundary.lua`: `string.rep("a", 956)` fills header+payload exactly (960), then `pcall` around `string.rep("b", 1)` fails | `956`, `false`, `#full` still `956`, `byte(full, 1)` still `97`; cursor unchanged so the failed call consumed 0 bytes |
| Pool full uncaught | `d2a_pool_full.lua`: `"ok" .. string.rep("p", 3)` fills 12 bytes and prints `okppp`, then `string.rep("x", 5000)` | stdout `okppp`; exit `1`; exact two stderr lines `E_LUA_RUNTIME_ERROR:4:24: nil` and `E_LUA_STRING_POOL_FULL:4:24: dynamic string pool is full (960 bytes)` |
| Pool full recovery via `pcall` | `d2a_pool_pcall.lua`: `pcall` around 5000-byte concat, then `string.rep("a", 10)` and `"c" .. string.rep("c", 4)` | `true`, `aaaaaaaaaa`, `ccccc`; failed attempt did not consume space |

Exact pinned fixture outputs (and the VM/C AOT state hashes the gate pins):

- `d2a_strings.lua` -> 45 printed lines, state hash `0x50047B5EE3898D29`.
- `d2a_cap_boundary.lua` -> `956`, `false`, `956`, `97`, state hash
  `0x6702CB332B8D03D6`.
- `d2a_pool_pcall.lua` -> `true`, `aaaaaaaaaa`, `ccccc`, state hash
  `0x3D5CEBCEF4A878AA`.
- `d2a_pool_full.lua` -> stdout `okppp`, exit 1, exact error lines above.

The `d2a_strings.lua` output covers all rows above in this order: empty
concat (`0`, `0`, `[]!`), numbers/tostring/format (`n=42`, `42`, `3.5`,
`v:7:%`, `flag=true`), literal rep zero (empty line, `0`), dynamic rep zero
(empty line, `0`), rep static/dynamic (`xyxyxyxyxy`, `zzz`, `40`, the 40-char
line), sub (`bcd`, `def`, `ab`, `ef`, two empty lines), byte/char/embedded-zero
(`65`, `A`, `Y`, `3`, `65`, `0`, `66`, `3`, `0`), `#` and table values (`3`,
`10`, `10`, `15`), dynamic keys (`dynval`, `pre9`, `4`), and stdlib transforms
(`4`, `ABC1`, `abc1`, `1cbA`, `123`, `[Abc1]`).

## Deliberate limits and honest benefit

- **Benefit**: Lua code can now build and use runtime strings — concatenation,
  number formatting, `rep`, `format`, `upper`/`lower`/`reverse`/`sub`,
  `char`/`byte`, `tostring`, `#`, equality/order, table values and dynamic
  table keys — entirely inside a fixed 960-byte OutArena pool with no
  unbounded heap, a clean stable error at the cap, and byte-identical output
  plus identical state hashes on the VM and the C AOT path. Static literals
  keep their old pool and old pins; no golden hash or old gate assertion
  changed.
- **Format subset**: `string.format` supports `%s`, `%d`, `%i`, `%f`, `%%` and
  up to 3 value arguments (lowering pads missing arguments with `nil`). Width,
  precision, flags, `%x`/`%q` etc. are rejected with error code 17.
- **`string.char` subset**: up to 4 dynamic arguments (literal-only calls
  still fold); values must be integers 0..255.
- **`string.byte` out-of-range** still returns `0.0` as before.
- **`tostring`** supports numbers, strings, booleans and nil; tables/functions
  are not formatted.
- **Old table-loaded concat gap kept on purpose**: a value loaded from a table
  is still `Val::Dyn`; concatenating it keeps the old compile error
  `E_LUA_UNSUPPORTED_DYNAMIC_STRING` so `dynamic_string.lua` and `dynerr.lua`
  retain their exact pinned `3:8` assertion. Such a value can still be
  printed, length-checked, compared, stored, passed and used as a table key.
- **Not verified**: ARM64 (only x86-64 host VM/C AOT were run), Wasm printed
  output (the gate does not build or run a Wasm cart), and GC or any future
  collector interaction — the pool is bump-only with a per-init reset and no
  freeing, so a future collector would need its own policy for outliving
  slots. Also not verified: `string.format` width/flags, non-scalar
  `tostring`, and dynamic strings in coroutines across yields beyond the
  fixtures exercised here.

## Gate

`lila_engine/scripts/test_D2a_lua_strings.sh`:

- Normal run: **PASS=43 FAIL=0** (`gate` builds a LUA=true runtime copy, links
  a native runner and four C AOT runners, checks exact pinned outputs for
  `d2a_strings`, `d2a_cap_boundary`, `d2a_pool_pcall`, the uncaught
  `d2a_pool_full` exit/output/error lines, VM == C AOT output and state hash,
  repeat VM determinism, and old `dynamic_string.lua`/`dynerr.lua`/
  `math_string.lua` pinned checks).
- Sabotage leg:
  `bash lila_engine/scripts/test_D2a_lua_strings.sh --sabotage` patches a
  temp copy of `lua_rt.zig` so an overflowing allocation resets the cursor to
  slot 0 (reuses an existing slot), confirms the marker
  `SABOTAGE_D2A_POOL_REUSE_LANDED` landed before building, shows the pinned
  boundary output `956/false/956/97` changes to `956/true/0/0`, and exits
  **107** with `SABOTAGE PROVEN`. This proves the cap check is what the gate
  pins, not a vacuous assertion.
