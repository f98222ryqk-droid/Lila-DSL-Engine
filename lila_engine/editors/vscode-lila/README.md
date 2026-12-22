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
- Document symbols: top-level functions and top-level globals.
- Go to definition: same-file function and global declarations.
- Command **Lila: Restart Language Server** and the `lila.lilacPath` setting.

## What does not work (yet)

- No completion, hover, formatting, rename, references or workspace symbols.
- Definition is same-file only; cross-file returns nothing.
- Nested Lua functions are not listed as document symbols.
- `.lila` diagnostics come from the LILA lexer/parser only; the full LILA
  checker/optimizer is not run by the LSP.
- The server is tested with a transcript gate; this extension itself has only
  been statically checked (`node --check`) on the headless build machine, not
  run inside a real VS Code session.
