#!/usr/bin/env bash
# scripts/test_browser_pages.sh — real-browser (Playwright Chromium) gate for
# every web page and the exported web bundle.
#
# What it does:
#   1. exports demo/micro.lila with `lilac export --target web` into a temp dir
#   2. starts a local HTTP server in scripts/browser_pages.mjs (serves web/,
#      the exported bundle and repo pages; never file://)
#   3. opens each page in headless Chromium with Playwright, fails on any page
#      error / console error / HTTP >= 400, and asserts real behaviour:
#        index.html, turbo_rush.html (frozen frame 150 + live run),
#        ui_preview.html (DPR 1 + DPR 2, pointer, drag, wheel, Tab order, text,
#        clipboard), editor_app.html (gizmo pixels, pointer capture drag,
#        drag outside, Alt snap, text edit, timeline layout + controls,
#        material range, clipboard copy), editor.html (WebGL pixels, tabs,
#        find, F1 reference, source edit + hot-swap, share clipboard),
#        exported bundle, old demo/turbo_rush page, turbo_rush/lila_demo.html
#   4. anti-vacuous: for every leg a mutated copy of one served file must be
#      proven to have reached the browser (server hit + marker) and the same
#      leg must then FAIL.
#
# Requirements on this machine (not installed by this script):
#   - Node.js + Playwright with Chromium:
#       mkdir -p ~/browser && cd ~/browser
#       npm i playwright@1.49.1 && npx playwright install chromium
#     The script looks for playwright in $LILA_PLAYWRIGHT_DIR,
#     ~/browser/node_modules, $ROOT/node_modules, $ROOT/../node_modules.
#   - Built compiler: compiler/target/release/lilac
#   - Optional env file for missing system libraries / fonts (headless Linux):
#       $HOME/.lila_browser_env or $LILA_BROWSER_ENV (sourced if present)
#
# Usage: scripts/test_browser_pages.sh [--only LEG]
set -u
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT" || exit 2
OUT="${LILA_GATE_TMP:-${TMPDIR:-/tmp}/browser_pages_gate}"
rm -rf "$OUT"
mkdir -p "$OUT/shots" || exit 2

# Optional machine-specific browser environment (shared libs, fontconfig).
ENV_FILE="${LILA_BROWSER_ENV:-$HOME/.lila_browser_env}"
if [ -f "$ENV_FILE" ]; then
  # shellcheck disable=SC1090
  . "$ENV_FILE"
fi

NODE="${NODE:-$(command -v node || true)}"
if [ -z "$NODE" ]; then echo "BROWSER PAGES GATE: FAIL — node not found"; exit 2; fi

PW_DIR="${LILA_PLAYWRIGHT_DIR:-}"
if [ -z "$PW_DIR" ]; then
  for d in "$HOME/browser/node_modules" "$ROOT/node_modules" "$ROOT/../node_modules"; do
    if [ -d "$d/playwright" ]; then PW_DIR="$d"; break; fi
  done
fi
if [ -z "$PW_DIR" ] || [ ! -d "$PW_DIR/playwright" ]; then
  echo "BROWSER PAGES GATE: FAIL — playwright not found."
  echo "  Install: mkdir -p ~/browser && cd ~/browser && npm i playwright@1.49.1 && npx playwright install chromium"
  echo "  Then re-run, or set LILA_PLAYWRIGHT_DIR=<node_modules dir>."
  exit 2
fi
export NODE_PATH="$PW_DIR${NODE_PATH:+:$NODE_PATH}"

LILAC="${LILAC:-$ROOT/compiler/target/release/lilac}"
if [ ! -x "$LILAC" ]; then
  echo "BROWSER PAGES GATE: FAIL — $LILAC not built (run: cd compiler && cargo build --release)"
  exit 2
fi

echo "-- build browser-JS wasm variants on demand (trace, glreal; not committed)"
ZIG="${ZIG:-$(command -v zig || echo "$HOME/.local/zig/zig")}"
if ! "$ROOT/scripts/build_web_js_wasm.sh" --trace "$ROOT/web/lila_domjs_trace.wasm" >"$OUT/build_trace.log" 2>&1; then
  echo "BROWSER PAGES GATE: FAIL — trace wasm build failed"; tail -10 "$OUT/build_trace.log"; exit 2
fi
if ! "$ROOT/scripts/build_web_js_wasm.sh" --glreal "$ROOT/web/lila_domjs_glreal.wasm" >"$OUT/build_glreal.log" 2>&1; then
  echo "BROWSER PAGES GATE: FAIL — real-context wasm build failed"; tail -10 "$OUT/build_glreal.log"; exit 2
fi
echo "   trace: $(stat -c '%s' "$ROOT/web/lila_domjs_trace.wasm") B wasm · glreal: $(stat -c '%s' "$ROOT/web/lila_domjs_glreal.wasm") B wasm"

echo "-- export demo/micro.lila to a web bundle"
if ! "$LILAC" export demo/micro.lila --target web -o "$OUT/export_web" --title "Browser Gate Micro" >"$OUT/export.log" 2>&1; then
  echo "BROWSER PAGES GATE: FAIL — lilac export failed"; tail -10 "$OUT/export.log"; exit 2
fi
if [ ! -f "$OUT/export_web/index.html" ] || [ ! -f "$OUT/export_web/game.wasm" ] || [ ! -f "$OUT/export_web/loader.js" ]; then
  echo "BROWSER PAGES GATE: FAIL — export bundle is missing index.html/game.wasm/loader.js"; ls -la "$OUT/export_web"; exit 2
fi
echo "   bundle: $(ls "$OUT/export_web" | tr '\n' ' ')($(stat -c '%s' "$OUT/export_web/game.wasm") B wasm)"

EXTRA=()
if [ $# -gt 0 ]; then EXTRA=("$@"); fi
"$NODE" "$ROOT/scripts/browser_pages.mjs" --repo "$ROOT" --web "$ROOT/web" --export "$OUT/export_web" --shots "$OUT/shots" "${EXTRA[@]}"
RC=$?
if [ "$RC" -eq 0 ]; then
  echo "BROWSER PAGES GATE: PASS (screenshots: $OUT/shots)"
else
  echo "BROWSER PAGES GATE: FAIL (see FAIL lines above; screenshots: $OUT/shots)"
fi
exit "$RC"
