# Export — one-command runnable bundles (Slice 16)

`lilac export` turns a compiled cart into a finished, runnable bundle for one
target. It uses checked-in templates and checked-in release engine artifacts
and performs no network access at export time. No crate was added.

## CLI

```
lilac export <cart> [--target web|linux] -o <dir> [--zip] [--title "..."]
```

- `--target` defaults to `web`. Supported targets are `web` and `linux`.
- `-o` (or `--out`) is the bundle directory. It is created if needed.
- `--zip` also writes a deterministic sibling archive `<dir>.zip`.
- `--title` sets the page/document title. It defaults to the cart file stem.
- `SOURCE_DATE_EPOCH` (optional) is written to the manifest and controls the
  fixed ZIP timestamp. The default is `0`.

## Targets and bundle contents

Every bundle is written with the files below; every text file is rendered from
`templates/export/<target>/` with `{{NAME}}` substitution.

### `web`

| File | Source | Purpose |
| --- | --- | --- |
| `index.html` | `templates/export/web/index.html` | Standalone page: canvas, keyboard, pointer, touch. |
| `game.wasm` | `web/lila.wasm` | Pinned release Wasm engine (feature knobs honoured). |
| `loader.js` | `templates/export/web/loader.js` | Standalone loader; embeds the compiled cart as base64, fetches `game.wasm`, instantiates it, runs the 60 Hz loop and draws the 14-byte vertex stream. |
| `manifest.json` | `templates/export/web/manifest.json` | Deterministic build metadata. |
| `README.txt` | `templates/export/web/README.txt` | Plain usage text. |

The export page is a clean standalone page, not the demo page: it has no HUD
and no demo comments. It serves `game.wasm` over HTTP; opening `index.html`
through `file://` may be blocked by the browser's fetch rule.

### `linux`

| File | Source | Purpose |
| --- | --- | --- |
| `run.sh` | `templates/export/linux/run.sh` | Resolves its own directory and runs the bundled runner on the bundled cart; extra arguments are passed through. Executable (`0755`). |
| `lila-runner` | `runtime/runner` | Checked-in native Linux x86-64 runner. Executable (`0755`). |
| `game.libyte` | `lilac build` output | Compiled cart written by the export. |
| `manifest.json` | `templates/export/linux/manifest.json` | Deterministic build metadata. |
| `README.txt` | `templates/export/linux/README.txt` | Plain usage text. |

Example headless use: `./run.sh --noauto --no-audio --frames 60 --state-hash-abi`.

## Templates and placeholders

Templates live under `templates/export/<target>/`. Substitution is implemented
in `compiler/src/export.rs` with no template engine dependency. A placeholder
is `{{NAME}}` where `NAME` is `A-Z`, `0-9`, `_`. Substitution is single-pass:
values are not re-scanned.

Available placeholders:

| Placeholder | Value |
| --- | --- |
| `{{TITLE}}` | HTML-escaped title (default: cart stem). |
| `{{CART_NAME}}` | Cart file stem. |
| `{{CART_SHA256}}` | SHA-256 of the source cart bytes (lowercase hex). |
| `{{ENGINE_VERSION}}` | Compiler package version (`1.0.0` on this head). |
| `{{GIT_COMMIT}}` | `git rev-parse HEAD`, or `unknown` when unavailable. |
| `{{BUILD_ID}}` | First 16 hex chars of SHA-256 over target, cart name, title, source-cart sha256, compiled-cart sha256, engine version, git commit and `SOURCE_DATE_EPOCH`. |
| `{{SOURCE_DATE_EPOCH}}` | Non-negative integer epoch used (default `0`). |
| `{{WASM_FILE}}` | `game.wasm` (web). |
| `{{LOADER_FILE}}` | `loader.js` (web). |
| `{{BINARY_FILE}}` | `lila-runner` (linux). |
| `{{CART_FILE}}` | `game.libyte` (linux). |
| `{{CART_B64}}` | Base64 of the compiled cart bytes (web loader). |

## Named errors

All export errors exit non-zero and start with a named error code:

| Code | Cause | Names |
| --- | --- | --- |
| `E_EXPORT_UNSUPPORTED_TARGET` | Target is not `web` or `linux`. | The requested target. |
| `E_EXPORT_NO_CART` | Cart path is missing or not a file. | The cart path. |
| `E_EXPORT_TEMPLATE` | Missing target template file, unknown placeholder, malformed placeholder, or an unsubstituted placeholder left in rendered output. | Template path, plus the placeholder where applicable. |
| `E_EXPORT_IO` | Read/write failure or invalid `SOURCE_DATE_EPOCH`. | The file or setting and the OS error. |

Windows, macOS, Android and iOS targets are not implemented. An unknown target
name returns `E_EXPORT_UNSUPPORTED_TARGET` and names the target.

## Manifest and reproducibility

`manifest.json` uses this fixed key order:

```
target, cart_name, cart_sha256, engine_version, git_commit, build_id, source_date_epoch
```

It contains no absolute paths and no wall-clock time. `source_date_epoch` is
the only time value and is `0` unless `SOURCE_DATE_EPOCH` is set.

The same cart, target, title and `SOURCE_DATE_EPOCH` produce byte-identical
files across clean exports. The hand-written ZIP writer stores files
uncompressed (method 0), sorts entries by name bytes, uses the UTF-8 flag
`0x0800`, fixed Unix mode attributes (`0644`, or `0755` for executables),
version 20, and a DOS UTC timestamp derived from `SOURCE_DATE_EPOCH`. DOS time
starts at 1980-01-01, so epochs before 1980 (including the default `0`) clamp
to 1980-01-01 00:00:00. No wall clock is read when building the ZIP on a
non-sabotaged build.

## Release build path and engine artifacts

`lilac export` loads the cart through `front::load_source` and compiles it
through the release compiler's `compile_source` path (the same door as
`lilac build`: parse, scope, synthesis, state/gameplay lowering, checker, SSA
verify, optimizer passes, codegen and dead-function elimination). It does not
use the dev watcher (`lilac build --dev`).

Engine artifacts are the checked-in release artifacts built by
`scripts/build_engine.sh` and the existing Zig runner build, not debug builds:
`web/lila.wasm` and `runtime/runner`. The web bundle ships the pinned default
Wasm unchanged: **1,081,598 B**, sha256
`32a23fd8f19301f43baf953bdb5c6f7e8578787360953fd2dea2c15132087dda`, so the
existing dead-feature stripping and build-knob pins are honoured. Export adds
no engine features and does not download a toolchain or artifact.

Scope note on the roadmap wording: `soul` (the separate OmniOpt tool) cannot
enter this path today — `docs/DEV_RELOAD.md` records that it has no WGSL input
front end and reports no collapse candidate for the LILA pair. Full `forge`
asset packing (`game.forgepack` / `game.lilapak`) needs an asset mapping and
corpus and adds files outside these bundles' fixed contents, so export does
not run it. The content-addressed render cache is part of `lilac render`; a
cart without a render block does not trigger it. No new optimizer/cache stage
was added for export.

## Gate

`scripts/test_export.sh` is callable alone (release compiler built first):

```
cd compiler && cargo build --release
cd .. && ./scripts/test_export.sh
```

It exports `demo/micro.lila` for `web` and `linux`, checks every expected file
exists and is non-empty, checks no `{{` remains in any rendered output, checks
the manifest keys/order/cart SHA-256/epoch and absence of absolute paths,
compares two clean directory exports and two `--zip` runs (separated by a
wall-clock delay) byte-for-byte, checks `SOURCE_DATE_EPOCH` propagation and ZIP
mtimes, instantiates the web bundle's `game.wasm` with the embedded cart in
Node (`scripts/wasm_diff.mjs` style), runs the linux bundle's `run.sh`
headlessly, and asserts web 60-tick hash = native runner 60-tick hash = pinned
`0x4FA28A2197DC3F38`. It also checks the named errors (`windows` target,
missing cart, unknown placeholder, missing template file), then runs three
sabotage legs with asserted markers: skip `{{TITLE}}` substitution (leftover
`{{TITLE}}` in `index.html`), wall-clock ZIP mtime (two zips differ), and drop
`cart_sha256` from the manifest. Each sabotaged compiler is rebuilt and the
gate must fail for the expected reason.

## Bundle sizes on this head

Measured by the gate for `demo/micro.lila` (`--title "Micro Test"`):

- `web`: **1,090,055 B** (`index.html` 604 B, `game.wasm` 1,081,598 B,
  `loader.js` 6,977 B, `manifest.json` 280 B, `README.txt` 596 B). Web
  `--zip`: 1,090,559 B.
- `linux`: **13,698,699 B** (`run.sh` 141 B, `lila-runner` 13,697,648 B,
  `game.libyte` 138 B, `manifest.json` 282 B, `README.txt` 490 B). Linux
  `--zip`: 13,699,203 B.
- Wasm size did not move in this slice; the feature-knob pins remain the
  existing ones (default/off pin above; other knob pins are recorded in
  `STATE.md`).

## NOT VERIFIED

- No browser playback: the gate instantiates `game.wasm` in Node and checks a
  state hash. It does not open `index.html`, render frames, or test input in a
  real browser.
- No real OS install or launch on Windows, macOS, Android or iOS; those
  targets are not built at all.
- No code signing (web or native), no installer, no icon or OS metadata
  packaging.
- No soul optimization or merged forge asset pack in exported bundles.
- The ZIP is read back with Python's `zipfile` in the gate; extraction with
  other archive tools is not part of the gate.
