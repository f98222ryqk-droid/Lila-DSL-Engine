# Lila / Lua (lilac) — VS Code extension

Plain-folder VS Code extension. No npm install, no bundler, no build step.

## Run it

1. Build the compiler so `lilac` is on your `PATH` (or set `lila.lilacPath`):
   `cargo build --release --manifest-path compiler/Cargo.toml`
2. Open this folder (`editors/vscode-lila/`) in VS Code.
3. Press `F5`. VS Code opens an Extension Development Host.
4. Open a `.lila` or `.lua` file in the new window.

The extension spawns `lilac lsp --stdio` (path from setting `lila.lilacPath`,
default `lilac`) and speaks JSON-RPC 2.0 with `Content-Length` framing itself,
using only Node built-ins and the `vscode` module.

## What works

- Syntax highlighting for Lila and the Lua subset (TextMate grammar).
- Comments, brackets and auto-closing pairs.
- Diagnostics on open and change: Lua front-end lexer/parser/lowering/verifier
  errors (`E_LUA_*`, `E_SSA_*`) and LILA lexer/parser errors
  (`E_LILA_LEX`, `E_LILA_PARSE`), shown with the `lila` source.
- Document symbols: top-level symbols and nested children (struct fields,
  namespace members, nested Lua functions) with VS Code symbol kinds.
- Go to definition: same-file declarations and cross-file declarations in
  the same project directory.
- Hover: function signatures and inferred local/field types for Lila and Lua.
- Completion: sorted scope locals and project symbols, with details.
- Command **Lila: Restart Language Server** and the `lila.lilacPath` setting.

## What does not work (yet)

- No formatting, rename, references or workspace symbols.
- `.lila` diagnostics come from the LILA lexer/parser only; the full LILA
  checker/optimizer is not run by the LSP.
- The `enum` outline is ready in the server, but the LILA parser has no
  `enum` keyword yet and still reports `E_LILA_PARSE`.

## Tests

`lila_engine/scripts/test_C4_vscode_lsp.sh` runs the real `extension.js`
client code with a minimal mocked `vscode` API in Node against the real
`lilac lsp --stdio` server. It covers nested symbols, cross-file definition,
hover, completion, Lua cases, negative cases and server survival after bad
requests. It does **not** run real VS Code: this machine has no display/Xvfb
and the VS Code Electron binary cannot load its GUI shared libraries.
