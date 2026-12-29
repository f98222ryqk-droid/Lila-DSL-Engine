# D1b — Lua nested function child symbols in `lilac lsp`

D1b closes the Lua outline gap found by C4 in D1a. No golden hash, runtime
file, or old gate assertion changed.

## Exact gap found before D1b

`lua_symbols` in `lila_engine/compiler/src/lsp.rs` built Lua symbols from
`prog.funcs` entries whose `FuncDef.name` was `Some(name)`. The Lua parser
only sets `FuncDef.name` for a **top-level** `function name(...) ... end`
declaration; `local function`, nested `function`, anonymous closures, table
field functions, and factory-returned functions are stored with
`FuncDef.name == None`. `lua_symbols` therefore emitted no symbol at all for:

- `local function inc() ... end` inside `make_counter`;
- `local handler = function() ... end`;
- `function middle()` nested inside `outer`;
- `bump = function() ... end` and nested `nested = { reset = function() ... end }`;
- a function assigned to a local and then to a table field;
- the function returned by a factory (`return function(x) ... end`).

A second D1a limit made hover useless even if a child were added:
`lua_hover_value` looked up `prog.funcs.iter().find(|f| f.name.as_deref() ==
Some(ident))`, which never matches those unnamed `FuncDef`s. The old
`nest_lua_symbols` range-containment pass was also not a real parent map: two
functions with equal or overlapping ranges (or an assignment alias) were not
represented by lexical nesting.

## What D1b adds

`lua_collect_metas` (LSP-side, over the real `front::lua::parse` AST and the
real Lua token stream) creates exactly one metadata entry per `FuncDef` id:

- **Named declarations** — top-level `function f()`, nested `function f()`,
  `local function f()`: kind 12, parent = lexically enclosing function (or
  top level).
- **Local closure** — `local f = function(...) ... end`: kind 12, named `f`,
  parent = enclosing function; one symbol even when the same value is later
  assigned to a table field (`t.f = f`).
- **Direct table field function** — `{ key = function(...) ... end }`,
  nested table `{ inner = { key = function(...) ... end } }`, and
  `M.key = function(...) ... end` / `M["key"] = function(...) ... end`:
  kind 12, named `key`, parent = lexically enclosing function (or top level).
  Table field functions in a module's returned table are top-level symbols.
- **Factory / returned closure** — `local function add(...)` inside a
  factory is a named child of the factory and can be returned; an inline
  `return function(...) ... end` is a child named `<anonymous>@<1-based
  line>:<1-based column>` (e.g. `<anonymous>@41:10`) with range from the
  `function` keyword through its matching `end`. Anonymous placeholders are
  hidden from completion.
- **Two-level nesting** — `outer > middle > deep`: each child has exactly one
  parent (`middle.parent = outer`, `deep.parent = middle`); no symbol is
  nested twice.
- **Aliases do not duplicate** — a function expression is keyed by its
  `FuncDef.id`; traversal names that id once. `local handler = function...
  end; ops.handler = handler` and `{ handler = handler }` produce one
  `handler` symbol, never a second symbol for the same function. A
  top-level `x = function()...end` also does not produce an extra kind-13
  global assignment symbol next to the kind-12 function symbol.

## Parent and range rules

- **Parent:** nearest lexically enclosing function in the AST, or no parent
  when defined at top level. Traversal starts from top-level named functions
  and `prog.main`, then walks function bodies with the current function id as
  parent; each `FuncDef` is visited once.
- **Kind:** every Lua function child is kind 12 (Function). Existing top-level
  global assignment symbols remain kind 13.
- **Range start:**
  - top-level `function f`: the `function` keyword (byte-identical to D1a);
  - `local function f`: the `local` keyword;
  - nested `function f`: the `function` keyword;
  - `local f = function` / `f = function`: the binding name token `f`;
  - table field `key = function`: the field key token (`key` or `"key"`);
  - `M.key = function`: the start token of the assignment target (`M`);
  - anonymous function: the `function` keyword.
- **Range end:** the matching `end` (or `until` for a `repeat`) of that
  function, computed by the existing `lua_block_end` block stack.
- **Selection range:** the declaration/binding/field key token; for an
  anonymous function, the `function` keyword token. Selection is always inside
  the range.
- **Ordering:** `sort_symbols` sorts roots and children by
  `(start line, start column, name)`.
- **Top-level global assignments:** unchanged D1a behavior, except skipped
  when the assigned value is a function expression already represented by a
  kind-12 symbol.

## Definition, hover, completion

- **Definition:** uses `flatten_symbols`, so every named child is visible from
  anywhere in the same file; project scanning finds module functions in other
  `.lua` files of the same directory.
- **Hover:** `lua_hover_value` now finds the function metadata by inferred
  symbol name (top-level, local, nested, table field, module function) and
  builds the signature from the real `front::lua::infer` types, e.g.
  `function inc() -> number(f32)` and
  `function add(x: number(f32)) -> number(f32)`. It works from a call,
  a reference, or the declaration token. `lua_scope_locals` no longer emits
  an `unknown` local kind for `local f = function`, so the function symbol
  supplies completion kind 12.
- **Completion:** flattened project symbols include all named children;
  `<anonymous>@...` placeholders are skipped; deterministic alphabetical
  list. Project lookup is name-based (not Lua export filtering).

## Gate cases — exact (`lila_engine/scripts/test_lsp.sh`)

Normal mode: `LSP_GATE PASS=57 FAIL=0`, exit 0; client transcript has 38
`ok:` assertions (old 30 + 8 D1b); all old assertions and timeout/lock/trap
logic remain. New fixtures:

1. **Nested fixture** `lua_nested/nested.lua` (closure, local-to-field alias,
   table + nested-table functions, two-level nesting, factory with named
   local and inline returned closure). Expected real front-end diagnostic:
   `E_LUA_UNSUPPORTED_RETURN` at line 37 char 9 (`return add`) — the Lua
   subset lowering rejects returning a function; the AST parse/inference
   still succeeds and the LSP features work. `documentSymbol` asserts:
   roots `["make_counter","outer","make_adder","factory_return"]`;
   `make_counter` range `1:0..23:3`, sel `1:9..1:21`, children:
   - `inc` kind 12, `3:2..6:5`, sel `3:17..3:20`
   - `handler` kind 12, `7:8..9:5`, sel `7:8..7:15`
   - `bump` kind 12, `11:4..13:7`, sel `11:4..11:8`
   - `reset` kind 12, `15:6..18:9`, sel `15:6..15:11`
   `outer` `24:0..32:3`, sel `24:9..24:14` -> child `middle` kind 12,
   `25:2..30:5`, sel `25:11..25:17` -> child `deep` kind 12,
   `26:4..28:7`, sel `26:19..26:23`; `make_adder` `33:0..38:3`, sel
   `33:9..33:19` -> child `add` kind 12, `34:2..36:5`, sel
   `34:17..34:20`; `factory_return` `39:0..43:3`, sel `39:9..39:23` ->
   child `<anonymous>@41:10` kind 12, `40:9..42:5`, sel `40:9..40:17`.
   Flattened names are all unique (12 symbols; no `handler` duplicate).
   Definition + hover from anywhere in the file: `inc` call (`12:14`) ->
   `3:2..6:5`, `function inc() -> number(f32)`; `handler` alias reference
   (`21:17`) -> `7:8..9:5`, `function handler() -> number(f32)`; table
   `bump` (`11:5`) -> `11:4..13:7`, `function bump() -> number(f32)`;
   nested-table `reset` (`15:7`) -> `15:6..18:9`,
   `function reset() -> number(f32)`; two-level `deep` call (`29:12`) ->
   `26:4..28:7`, `function deep() -> number(f32)`; factory `add` reference
   (`37:10`) -> `34:2..36:5`, `function add(x: number(f32)) ->
   number(f32)`. Completion at `44:0` is exactly the 11 named functions
   (`add`, `bump`, `deep`, `factory_return`, `handler`, `inc`, `make_adder`,
   `make_counter`, `middle`, `outer`, `reset`), all kind 12, no
   `<anonymous>` entry.
2. **Cross-file module** `lua_mod/module.lua`:
   `local function helper_one`, `local module = { mod_inc = function,
   nested = { mod_double = function } }`, `return module`; caller
   `lua_mod/caller.lua` calls `mod_inc` and `mod_double`. Expected real
   front-end diagnostics: module `E_LUA_UNSUPPORTED_RETURN` at `13:7`
   (top-level Lua return not supported by lowering); caller
   `E_LUA_UNDEFINED` at `1:19` (Lua compilation is per-file, not
   import-aware). `documentSymbol` on module: `helper_one` kind 12
   `0:0..2:3`, sel `0:15..0:25`; `mod_inc` kind 12 `4:2..6:5`, sel
   `4:2..4:9`; `mod_double` kind 12 `8:4..10:7`, sel `8:4..8:14`; no
   children. From caller: definition on `mod_inc` (`1:13`) -> module
   `4:2..6:5`; hover -> `function mod_inc(x: number(f32)) ->
   number(f32)` (`1:12..1:19`); definition on `mod_double` (`2:14`) ->
   module `8:4..10:7`; hover -> `function mod_double(x: number(f32)) ->
   number(f32)` (`2:12..2:22`). Completion at caller `5:0` is exactly
   `helper_one`, `mod_double`, `mod_inc`, `use_module` (all kind 12).

3. **New sabotage leg** `nested_function_parent_link` in normal mode:
   patch marker `SABOTAGE_LSP_NESTED_PARENT_LANDED` replaces
   `kids.entry(pid).or_default().push(m.id);` with `roots.push(m.id);`,
   dropping every Lua function parent link. It lands in `lsp.rs`, builds,
   and makes the client gate fail on the nested documentSymbol assertions.
   Standalone `--sabotage` mode still proves the old `hover_wrong_type`
   patch first, then proves this nested-parent patch, restores the real
   source and binary, and exits 107 with `SABOTAGE PROVEN`.

## Not covered

- Markdown hovers: hover stays plaintext `{kind:"plaintext"}`; no markdown
  formatting or documentation links.
- Semantic tokens, rename, references, workspace symbols, formatting.
- Real VS Code keyboard use / extension UI tests: only the existing static
  extension checks plus raw stdio LSP requests are run; no editor session.
- Lua export filtering, runtime module execution, or cross-file diagnostics:
  the Lua lowering is per-file and rejects returning functions/tables and
  nested table calls (those are real front-end diagnostics, not hidden).
- Anonymous functions have no editor-visible name; they are placed in the
  outline with `<anonymous>@line:col` and hidden from completion, and cannot
  be the target of a name-based definition/hover lookup.

## WORKLOG entry (pending — `WORKLOG.md` is locked by C7b)

`lila_engine/WORKLOG.md` and `BACKLOG.md` are locked by the active C7b
(Agent-C) row, so this slice did not edit them. Paste this block at the end of
`WORKLOG.md` and tick D1b in `BACKLOG.md` when the lock clears:

```markdown
## 2026-12-29 — D1b nested Lua function child symbols in lilac lsp (Agent-A)

- **What**: `compiler/src/lsp.rs` — AST-driven Lua function metadata
  (`lua_collect_metas`) gives every `FuncDef` one symbol with lexical parent:
  top-level/local/nested declarations, local closures, table and nested-table
  field functions, local-to-table-field aliases (one symbol, no duplicate),
  factories (named local child + `<anonymous>@line:col` inline return), kind
  12, declaration/keyword-to-matching-`end` ranges, token selection ranges.
  `lua_hover_value` resolves nested/local/table/module functions by symbol
  name; `lua_scope_locals` no longer overrides `local f = function` with an
  `unknown` local; completion skips anonymous placeholders. Old top-level
  symbols/ranges and all old gate assertions are unchanged.
- **Gate**: `LSP_GATE PASS=57 FAIL=0` (38 client assertions = old 30 + D1b 8);
  normal mode adds sabotage leg `nested_function_parent_link`
  (`SABOTAGE_LSP_NESTED_PARENT_LANDED` drops Lua parent links, builds, gate
  goes red); `--sabotage` proves old hover-type fault then the new nested
  parent fault, restores real source/binary, exits 107. Fixtures assert real
  front-end diagnostics for unsupported Lua subset shapes (`return add` /
  module `return module` -> `E_LUA_UNSUPPORTED_RETURN`; per-file caller ->
  `E_LUA_UNDEFINED`) without hiding them.
- **Battery**: `cargo test --release`; `test_state_gate.sh` 90/90 + 9/9;
  `test_fp_rules.sh`; `render_gate.sh --strict`; `freeze_goldens.sh --check`;
  `test_lsp.sh` clean + `--sabotage`; `test_D2a_lua_strings.sh`;
  `test_A7_interop.sh` — all green (see slice report for exact counts).
- **NOT VERIFIED**: markdown hovers, semantic tokens, real VS Code keyboard
  use; no editor UI session; Lua cross-file diagnostics remain per-file.
```
