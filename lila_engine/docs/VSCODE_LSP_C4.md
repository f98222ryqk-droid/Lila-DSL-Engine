# C4 — headless VS Code extension tests for D1a LSP features

## Extension today (before C4)

- Location: `lila_engine/editors/vscode-lila/` — `extension.js` (plain
  CommonJS, no npm deps, no build step), `package.json`,
  `language-configuration.json`, `syntaxes/lila.tmLanguage.json`, `README.md`.
- Start: `activate()` creates a DiagnosticCollection and OutputChannel;
  `startServer()` reads config `lila.lilacPath` (default `lilac`), uses the
  first workspace folder as `cwd`, and runs
  `child_process.spawn(lilacPath, ['lsp', '--stdio'], {cwd, stdio:
  ['pipe','pipe','pipe']})`. It speaks Content-Length JSON-RPC itself, sends
  `initialize` with `processId`, `rootUri`, and client capabilities, then
  `initialized`. It forwards `didOpen`/`didChange`/`didClose`, decodes
  `publishDiagnostics`, and reopens already-open source documents on restart.
- Client features declared before C4: `initialize` capabilities only
  `textDocument.synchronization`, `documentSymbol`, `definition`;
  registered providers only `DocumentSymbolProvider` and
  `DefinitionProvider` for `[{language:'lila'},{language:'lua'}]`; command
  `lila.restartServer`. `package.json` contributes languages `.lila`/`.lua`,
  the TextMate grammar, the `lila.lilacPath` setting, and the restart command.
  The document-symbol provider mapped only top-level entries, dropped
  `children`, and mapped kind 12 to Function and everything else to Variable.
  There were no hover or completion providers.
- Tests before C4: `scripts/test_lsp.sh` statically checks the extension JSON
  and runs `node --check extension.js`; its real transcript client talks
  directly to `lilac lsp --stdio` with Python. No test loaded or ran
  `extension.js`. README said the extension was only statically checked, not
  run in a real VS Code session.

C4 updates `extension.js`: maps nested `children` recursively with the
LSP-to-VS Code SymbolKind offset (LSP 1..26 -> VS Code 0..25), adds
`HoverProvider` (plaintext server value wrapped in `MarkdownString`) and
`CompletionItemProvider` (trigger chars `.` and `:`, labels preserved in
server order, kind mapped to 0-based VS Code CompletionItemKind, `detail`
preserved), and adds hover/completion client capabilities to `initialize`.
`README.md` now lists these features and the headless test limit.

## What ran and what did not run

**Real VS Code: NOT run.** Attempted on this machine:

- Downloaded the official Linux x64 stable tarball from
  `https://update.code.visualstudio.com/latest/linux-x64/stable` (348 MB),
  extracted it under `/tmp`, and ran `bin/code --version`.
- It failed at the dynamic loader:
  `code: error while loading shared libraries: libglib-2.0.so.0: cannot open
  shared object file`.
- `ldd code` showed many missing GUI/runtime libraries:
  `libglib-2.0.so.0`, `libgobject-2.0.so.0`, `libgio-2.0.so.0`, `libnspr4.so`,
  `libnss3.so`, `libnssutil3.so`, `libsmime3.so`, `libatk-1.0.so.0`,
  `libatk-bridge-2.0.so.0`, `libcups.so.2`, `libdbus-1.so.3`,
  `libcairo.so.2`, `libgtk-3.so.0`, `libpango-1.0.so.0`, `libX11.so.6`.
- `DISPLAY` is unset; there is no `xvfb-run`, `Xvfb`, `code`, `chromium` or
  `google-chrome` on PATH; this machine has no apt/root install path.
- So no real VS Code extension host, no Electron window, and no
  `@vscode/test-electron` run happened. The download/extract was removed after
  the attempt.

**What did run:** `scripts/test_C4_vscode_lsp.sh` loads the real
`editors/vscode-lila/extension.js` in Node with a minimal mocked `vscode`
module, lets that real extension code spawn the real
`lila_engine/compiler/target/release/lilac lsp --stdio` process, and drives
the extension's registered providers. The mock supplies only `Uri`, `Position`,
`Range`, `Location`, `MarkdownString`, `Hover`, `CompletionItem`,
`DocumentSymbol`, `Diagnostic`, `SymbolKind`, `CompletionItemKind`,
`workspace` events/configuration, diagnostic collection, output channel and
provider/command registration. The harness captures the child process stdout
and stdin to verify spawn arguments, the exact `initialize` capabilities, and
that stdout has only valid Content-Length JSON-RPC frames.

## Assertions (exact)

Gate static checks (2):

1. `node --check editors/vscode-lila/extension.js` passes.
2. `extension.js` contains the nested-symbol mapping anchor used by
   `--sabotage`.

Harness assertions (25):

1. Extension activates and spawns the language server.
2. Spawn command is exactly `<lilac> lsp --stdio` with cwd = workspace folder.
3. DocumentSymbol, Definition, Hover and Completion providers are registered
   for `[{language:'lila'},{language:'lua'}]`.
4. Real extension opens `proj_a.lila` and `proj_b.lila` via `didOpen` and
   consumes empty diagnostics.
5. The `initialize` request contains hover (`contentFormat:
   ['markdown','plaintext']`) and completion (`snippetSupport:false`) client
   capabilities.
6. Nested `documentSymbol` for `proj_a.lila`: top-level names
   `score, Panel, mathx, helper, init`; `Panel` is Struct (VS Code kind 22),
   range `4:0..4:29`, selection `4:7..4:12`, children `w` and `h` are Field
   (kind 7) with exact ranges `4:15..4:20` / `4:22..4:27` and selections
   `4:15..4:16` / `4:22..4:23`; `mathx` is Module (kind 1), range
   `5:0..9:1`, selection `5:10..5:15`, child `twice` is Function (kind 11),
   range `6:2..8:3`, selection `6:5..6:10`; `helper`/`init` have no children.
7. Cross-file `definition` at `proj_a.lila` `16:12` (`remote_fn`) returns a
   Location with `uri = file://<workspace>/proj_b.lila` and range
   `0:0..2:1`.
8. `hover` on `helper` call (`15:12`) is `fn helper(x: fixed) -> fixed`,
   range `15:10..15:16`.
9. `hover` on `local_delta` (`16:24`) is `local_delta: fixed`, range
   `16:20..16:31`.
10. `hover` on struct field `w` (`4:15`) is `w: u8`, range `4:15..4:16`.
11. `hover` on `remote_fn` (`16:12`) is `fn remote_fn(v: fixed) -> fixed`,
    range `16:10..16:19`.
12. `completion` on `proj_a.lila` at `16:4` returns exact sorted labels
    `Panel, h, helper, init, local_delta, mathx, remote_fn, score, twice, w`
    with mapped kinds and `local_delta` detail `fixed`; labels are strictly
    sorted.
13. Lua `documentSymbol` on `lua_hover/hover.lua`: `triple` Function kind 11,
    range `0:0..3:3`, selection `0:9..0:15`, no children.
14. Lua `hover` on `triple` is `function triple(v: number(f32)) ->
    number(f32)`, range `0:9..0:15`.
15. Lua `hover` on `result` is `result: number(f32)`, range `2:9..2:15`.
16. Lua `completion` on `hover.lua` at `2:2` returns exact sorted
    `result` (Variable, detail `number(f32)`), `triple` (Function), `v`
    (Variable, detail `number(f32)`).
17. Lua cross-file `definition` from `lua_def/use.lua` `1:12` (`lua_add`)
    returns `lua_def/lib.lua` range `0:0..2:3`. Note: `use.lua` still gets
    the real current-file Lua diagnostic `E_LUA_UNDEFINED`; LSP project
    discovery is used for definition, not diagnostics.
18. Negative nested symbols: `empty/blank.lila` returns `[]` symbols.
19. Negative completion: `empty/blank.lila` at `0:0` returns `[]` items.
20. Negative hover: unknown name `missing_name` in `neg/unknown.lila`
    returns `null` (empty).
21. Negative definition: same unknown name returns `null` (empty).
22. Bad request through the same server: send malformed JSON frame and an
    unknown-method request on the spawned child stdin; server answers with
    `E_LSP_BAD_JSON` and `E_LSP_UNKNOWN_METHOD`, stays alive, no panic on
    stderr, and still answers a valid `hover` for `helper`.
23. Bad request stdout audit: every byte on stdout parses as a valid
    Content-Length JSON-RPC 2.0 frame; both error frames are present; no extra
    non-protocol output.
24. `deactivate()` stops the server process.
25. Final stdout audit after shutdown: every byte still parses as valid
    JSON-RPC frames.

Gate totals: **28 pass, 0 fail** (2 static + 25 harness + 1 harness summary
check). `--sabotage` patches `extension.js` to drop nested DocumentSymbol
children, confirms marker `SABOTAGE_C4_NESTED_CHILDREN_LANDED`, runs the same
harness, requires `FAIL: documentSymbol nested: ...`, restores
`extension.js`, and exits **107**.

## Honest coverage and limits

Covered end to end through the real extension client code and real server:
startup/spawn and cwd, initialize capabilities, provider registration,
didOpen/diagnostics intake, nested symbol conversion, cross-file definition,
hover string/range conversion, completion order/kind/detail conversion, Lua
hover/completion/documentSymbol/definition, negative empty/unknown cases,
same-server bad-request survival and stdout framing discipline, clean server
shutdown.

Not covered / limits:

- This is **not** a real VS Code extension host. The `vscode` API is mocked;
  real VS Code object validation, extension activation events, TextMate
  highlighting, UI rendering, hover/completion popup behavior, selection and
  editor position conversion from real mouse/keyboard, cancellation tokens,
  restart-command UI, error-message UI, and extension packaging/install are
  not tested here.
- `lila.lilacPath` is supplied via the mock config; PATH lookup of bare
  `lilac` is not exercised (we pass the absolute built binary).
- `didChange`/`didClose` and the restart command are not re-driven in C4; the
  existing `test_lsp.sh` covers server-side diagnostics changes.
- Lua nested child symbols: D1a docs mention nested Lua functions, but a probe
  of the current server (`lua_symbols` using `front::lua::parse` `prog.funcs`)
  emitted only top-level `outer` for a nested `function inner`/`local
  function inner`, so C4 does not claim or assert nested Lua children. This
  slice did not change `lsp.rs`; it is reported for Sanad.
- Real VS Code would additionally verify real extension-host API compatibility,
  real URI/fspath handling, real document/selection objects passed to
  providers, UI display of hover/completion, activation/deactivation lifecycle
  behavior, and packaging. A headless real-VS Code run needs a machine with
  the Electron GUI libraries plus Xvfb (or a supported VS Code remote/CLI
  setup) and `@vscode/test-electron`.
