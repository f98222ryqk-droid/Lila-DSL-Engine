# D1a — LSP nested symbols, cross-file definition, hover types, completion

`lilac lsp --stdio` (JSON-RPC 2.0 over stdin/stdout) now handles four editor
features beyond the Slice 15d diagnostics and flat symbols. Everything is
deterministic: project files are discovered in a fixed order (current
document, then other same-extension documents/files in the same directory,
sorted by URI), and completion is sorted by label. There is no scoring and no
random choice.

## How the server is built today

- CLI: the `lsp` arm in `lila_engine/compiler/src/main.rs` calls
  `lilac::lsp::run_stdio()` (`compiler/src/lsp.rs`). It is one subcommand of
  the existing `lilac` binary, not a separate server binary.
- Transport/framing, diagnostics, and the request loop live in `lsp.rs`.
  Diagnostics reuse the real front ends: `.lua` calls
  `front::lua::compile_lua`, `.lila` calls the real `Lexer` + `Parser`.
- Symbol lookup lives in `lsp.rs`: `symbols_for`, `lua_symbols` (Lua
  functions + top-level assignments), and `lila_symbols`/`scan_lila_scope`
  (LILA declarations). Before D1a these returned top-level symbols only.
- Hover and completion did not exist before D1a. They live in `lsp.rs` as
  `hover_for` / `lila_hover_value` / `lua_hover_value` and
  `completion_for`, using the real LILA AST (`ast::Program`, `Stmt`, `Expr`,
  `Ty`) and the real Lua parser/inference (`front::lua::parse` + `infer`).
- `scripts/test_lsp.sh` was the existing Slice 15d gate (Python stdlib stdio
  client, VS Code JSON/`node --check` static checks, three sabotaged-binary
  legs). D1a extends it; no old assertion, timeout, lock (`flock`), or
  cleanup trap was weakened.

## Feature 1 — nested document symbols

`documentSymbol` returns LSP `DocumentSymbol` entries with `children` for:

- **Structs** (kind 23): LILA `struct Panel { w: u8  h: u8 }` lists `w` and
  `h` as Field children (kind 8), with exact field range and selectionRange.
- **Modules/namespaces** (kind 2): LILA `namespace mathx { fn twice(...) }`
  lists namespace members (`twice`, kind 12) under the namespace; nested
  namespaces/functions/globals/structs recurse.
- **Enums** (kind 10): the outline recognizes the conventional
  `enum Mode { OFF, ON }` form and lists `OFF`/`ON` as EnumMember children
  (kind 22). Note: the LILA parser itself has no `enum` keyword yet, so
  opening that form still reports the real `E_LILA_PARSE` diagnostic; the
  outline feature is ready for when the language adds it, and does not hide
  the parse error.
- **Lua**: nested functions are attached under their enclosing function
  symbol; top-level names/ranges are unchanged.

Old flat symbols keep their existing names, kinds and ranges (and omit
`children` when empty, so the old transcript assertions still match).

**Gate check (exact):** `scripts/test_lsp.sh` opens `proj_a.lila` and asserts
top-level `["score", "Panel", "mathx", "helper", "init"]`; exact ranges for
`Panel` (`4:0..4:29`, sel `4:7..4:12`), its children `w` (`4:15..4:20`, sel
`4:15..4:16`) and `h` (`4:22..4:27`, sel `4:22..4:23`), `mathx`
(`5:0..9:1`, sel `5:10..5:15`) and child `twice` (`6:2..8:3`, sel
`6:5..6:10`); plus exact enum `Mode` (`0:0..0:21`, sel `0:5..0:9`) with
`OFF` (`0:12..0:15`) and `ON` (`0:17..0:19`).

## Feature 2 — cross-file go-to-definition

`definition_for` resolves the identifier under the cursor first in the
current document, then in other same-extension files of the same project
directory. The result is a standard LSP Location `{uri, range}`; same-file
results keep the old shape and exact range. Duplicate names resolve in the
deterministic order: current file first, then lexicographically sorted URIs
— no heuristics.

**Gate check (exact):** on `proj_a.lila` line 16 character 12 (`remote_fn`
call), `textDocument/definition` returns
`{"uri": "file:///workspace/proj_b.lila", "range": 0:0..2:1}` (the
`fn remote_fn` declaration). The old same-file definition checks remain.

## Feature 3 — hover types and signatures

`hoverProvider: true`. `textDocument/hover` returns plaintext markup and the
identifier range:

- Function name or call: `fn helper(x: fixed) -> fixed` (return type
  inferred from `return` expressions; `void` when none).
- Variable: `local_delta: fixed` for `let local_delta = 2.5;` (locals,
  parameters and globals, with simple deterministic expression inference
  over the real AST: literals, identifiers, calls, binary/unary/ternary,
  fields through struct/entity/pool field types).
- Struct/entity/pool field: `w: u8`.
- Cross-file function: hover falls back to the project's other files for a
  matching function signature.
- Lua: function signature from the real Lua `Types` inference
  (`function triple(v: number(f32)) -> number(f32)`) and local/global types
  (`result: number(f32)`).

**Gate check (exact):** on `proj_a.lila`: hover `helper` call -> `fn helper(x:
fixed) -> fixed`; hover `local_delta` use -> `local_delta: fixed`; hover
field `w` -> `w: u8`; hover `remote_fn` call -> `fn remote_fn(v: fixed) ->
fixed`. On `lua_hover/hover.lua`: hover `triple` -> `function triple(v:
number(f32)) -> number(f32)`; hover `result` -> `result: number(f32)`.

## Feature 4 — completion

`completionProvider` is advertised with `resolveProvider: false` and
trigger characters `.` and `:`. `textDocument/completion` returns an array
of `{label, kind, detail?}` sorted by label:

- current function scope: parameters and `let` locals declared before the
  cursor (kind 6, detail = inferred type);
- current document outline symbols (functions, globals, structs,
  namespaces, fields, enum members, Lua functions/assignments);
- symbols from the other project files, first file in URI order winning on
  a duplicate label.

**Gate check (exact):** on `proj_a.lila` at `init` line 16 character 4, the
full list is:
`Panel`(23), `h`(8), `helper`(12), `init`(12), `local_delta`(6,
`fixed`), `mathx`(2), `remote_fn`(12), `score`(13), `twice`(12), `w`(8).
On `lua_hover/hover.lua` line 2 character 2:
`result`(6, `number(f32)`), `triple`(12), `v`(6, `number(f32)`).

## Gate and sabotage

`scripts/test_lsp.sh`:
- **Normal:** `LSP_GATE PASS=46 FAIL=0`, exit 0. Real client transcript has
  30 `ok:` assertions (old 20 + D1a 10); old checks all remain.
- **Sabotage legs in normal mode:** the old three legs still land and go red
  (`col_off_by_one`, `definition_wrong_range`, `document_symbol_empty`) plus
  the D1a leg `hover_wrong_type` (patch marker
  `SABOTAGE_LSP_HOVER_TYPE_LANDED`, gate goes red at the hover assertion
  with `local_delta: u8` instead of `local_delta: fixed`).
- **`--sabotage` mode:** runs the same hover-type sabotage as a standalone
  proof: patch is asserted in `compiler/src/lsp.rs`, sabotaged binary is
  built, the client transcript must fail, the real source and real binary
  are restored, and the gate exits **107** (non-zero, not 2/126/127) with
  `SABOTAGE PROVEN` in the output.

## Honest benefit and what is not verified

- Benefit: the LSP now exposes nested outline structure, cross-file
  definitions, type/signature hover, and deterministic scope+project
  completion through the existing single `lilac` binary and existing stdio
  protocol. No runtime, opcode, Wasm, golden hash, or build output changed.
- Not verified: real editor sessions (VS Code/Neovim/Emacs); C4 headless
  VS Code tests are Lane C's. No hover/completion ranking, rename,
  references, formatting, or workspace symbols. LILA enum outline is ahead
  of the parser (the parse diagnostic is still emitted). Hover inference is
  a deterministic LSP-side subset of the checker's types (no full checker
  pass); Lua local inference is simple literal-based. No performance claim.
