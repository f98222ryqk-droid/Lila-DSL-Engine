#!/usr/bin/env bash
# scripts/test_hardware_page.sh — Slice A10 gate: static hardware report page.
#
# Loads web/hardware.html as-is from a local static server in headless Chromium
# (Playwright) and checks:
#   * device, graphics and cart report sections all fill in;
#   * the cart run reports the pinned 120-frame state hash for web/ui_kit.libyte
#     on web/lila.wasm (pin equals wasm_diff and native runner --state-hash-abi);
#   * the pinned hash logic goes green on the correct hash and red on a wrong
#     hash;
#   * the JSON report is shown on the page and the copy button copies it.
#
# --sabotage rewrites the served hardware.js pin to a wrong hash, proves the
# swap landed ("SABOTAGE pin broken ..."), proves the page renders FAIL in red,
# and exits non-zero (1 when proven, 2 when the red path was not proven).
#
# Usage: scripts/test_hardware_page.sh [--sabotage]
set -u

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT" || exit 2
MODE="${1:-}"
SABOTAGE=0
case "$MODE" in
  "") ;;
  --sabotage) SABOTAGE=1 ;;
  *) echo "usage: scripts/test_hardware_page.sh [--sabotage]" >&2; exit 2 ;;
esac

PASS=0
FAIL=0
ok()  { PASS=$((PASS + 1)); echo "PASS: $*"; }
bad() { FAIL=$((FAIL + 1)); echo "FAIL: $*"; }

# Optional machine-specific browser environment (shared libs, fontconfig).
ENV_FILE="${LILA_BROWSER_ENV:-$HOME/.lila_browser_env}"
if [ -f "$ENV_FILE" ]; then
  # shellcheck disable=SC1090
  . "$ENV_FILE"
  export LD_LIBRARY_PATH
  if [ -n "${FONTCONFIG_FILE:-}" ]; then export FONTCONFIG_FILE; fi
fi

TMP="$(mktemp -d)" || exit 2
trap 'rm -rf "$TMP"' EXIT

for f in web/hardware.html web/hardware.js web/lila.wasm web/ui_kit.libyte \
         scripts/hardware_page_test.mjs scripts/wasm_diff.mjs scripts/preflight_playwright.sh; do
  [ -s "$ROOT/$f" ] || { echo "test_hardware_page: missing $f" >&2; exit 2; }
done
[ -x "$ROOT/runtime/runner" ] || { echo "test_hardware_page: missing runtime/runner" >&2; exit 2; }
command -v node >/dev/null 2>&1 || { echo "test_hardware_page: node is required" >&2; exit 2; }

echo "== [1] static page checks =="
ok "files exist: web/hardware.html, web/hardware.js, web/lila.wasm, web/ui_kit.libyte"
if grep -q 'src="\./hardware\.js"' web/hardware.html \
    && grep -q 'name="viewport"' web/hardware.html \
    && grep -q 'WASM_FILE = "\./lila\.wasm"' web/hardware.js \
    && grep -q 'CART_FILE = "\./ui_kit\.libyte"' web/hardware.js; then
  ok "hardware.html loads ./hardware.js and fetches ./lila.wasm + ./ui_kit.libyte (relative paths, web/ served as-is)"
else
  bad "hardware.html or hardware.js does not use the expected relative static asset paths"
fi
if grep -nE 'https?://|//cdn|unpkg\.com|cdnjs|jsdelivr' web/hardware.html web/hardware.js > "$TMP/external.txt"; then
  bad "external URL found in page assets: $(head -1 "$TMP/external.txt")"
else
  ok "no external URL or CDN in web/hardware.html or web/hardware.js"
fi
if node --check web/hardware.js > "$TMP/check_js.log" 2>&1 \
    && node --check scripts/hardware_page_test.mjs > "$TMP/check_mjs.log" 2>&1; then
  ok "web/hardware.js and scripts/hardware_page_test.mjs parse in Node"
else
  bad "JavaScript syntax error in hardware.js or hardware_page_test.mjs"
  cat "$TMP/check_js.log" "$TMP/check_mjs.log"
fi
if grep -q 'button id="copy-report"' web/hardware.html && grep -q 'id="report-json"' web/hardware.html; then
  ok "copy button and visible JSON report elements exist in hardware.html"
else
  bad "copy button or report JSON element missing from hardware.html"
fi

echo "== [2] pinned hash matches the repo deterministic path =="
PIN="$(sed -nE 's/^const EXPECTED_HASH = "(0x[0-9A-F]{16})";.*/\1/p' web/hardware.js | head -1)"
FRAMES="$(sed -nE 's/^const FRAMES = ([0-9]+);.*/\1/p' web/hardware.js | head -1)"
[ -n "$PIN" ] || { echo "test_hardware_page: no EXPECTED_HASH pin in web/hardware.js" >&2; exit 2; }
[ -n "$FRAMES" ] || { echo "test_hardware_page: no FRAMES constant in web/hardware.js" >&2; exit 2; }
if [ "$FRAMES" = "120" ]; then
  ok "FRAMES pin is 120"
else
  bad "FRAMES is $FRAMES, expected 120"
fi
WASM_HASH="$(LILA_WASM="$ROOT/web/lila.wasm" node "$ROOT/scripts/wasm_diff.mjs" "$ROOT/web/ui_kit.libyte" "$FRAMES" "$FRAMES" 2>&1 \
  | grep -E '^END ' | tail -1 | grep -oE 'hash=0x[0-9A-Fa-f]+' | sed 's/hash=//' | tr 'a-f' 'A-F')"
NATIVE_HASH="$( ( cd "$TMP" && "$ROOT/runtime/runner" "$ROOT/web/ui_kit.libyte" --noauto --no-audio --frames "$FRAMES" --state-hash-abi ) 2>&1 \
  | grep -oE 'state hash \(abi\): 0x[0-9A-Fa-f]+' | tail -1 | grep -oE '0x[0-9A-Fa-f]+' | tr 'a-f' 'A-F')"
if [ -n "$WASM_HASH" ] && [ "$PIN" = "$WASM_HASH" ]; then
  ok "page pin $PIN matches web/lila.wasm + web/ui_kit.libyte at $FRAMES frames (wasm_diff END)"
else
  bad "page pin '$PIN' != wasm_diff hash '$WASM_HASH'"
fi
if [ -n "$NATIVE_HASH" ] && [ "$PIN" = "$NATIVE_HASH" ]; then
  ok "page pin $PIN matches native runner --state-hash-abi"
else
  bad "page pin '$PIN' != native runner hash '$NATIVE_HASH'"
fi

echo "== [3] Playwright preflight =="
if bash "$ROOT/scripts/preflight_playwright.sh" > "$TMP/preflight.log" 2>&1; then
  ok "$(tail -1 "$TMP/preflight.log")"
else
  bad "Playwright preflight failed"
  tail -5 "$TMP/preflight.log"
  exit 2
fi
PW_DIR="${LILA_PLAYWRIGHT_DIR:-$ROOT/build/playwright}"
if [ -f "$PW_DIR/env.sh" ]; then
  # shellcheck disable=SC1090
  . "$PW_DIR/env.sh"
  export LD_LIBRARY_PATH
fi
export LILA_PLAYWRIGHT_DIR="$PW_DIR"

if [ "$SABOTAGE" -eq 1 ]; then
  echo "== [4] sabotage: break the page pin and prove the red path =="
  node "$ROOT/scripts/hardware_page_test.mjs" --web "$ROOT/web" --sabotage > "$TMP/sab.log" 2>&1
  RC=$?
  cat "$TMP/sab.log"
  if [ "$RC" -ne 0 ] && grep -q 'SABOTAGE pin broken' "$TMP/sab.log" && grep -q 'SABOTAGE OK' "$TMP/sab.log"; then
    echo "SABOTAGE OK: broken pin landed in the served page and the page rendered FAIL in red (harness rc=$RC)"
    exit 1
  fi
  echo "FAIL: sabotage leg did not prove the red path (harness rc=$RC)"
  exit 2
fi

echo "== [4] headless Chromium from a local static server =="
node "$ROOT/scripts/hardware_page_test.mjs" --web "$ROOT/web" > "$TMP/harness.log" 2>&1
RC=$?
cat "$TMP/harness.log"
HP="$(grep -c '^PASS: ' "$TMP/harness.log" || true)"
HF="$(grep -c '^FAIL: ' "$TMP/harness.log" || true)"
PASS=$((PASS + HP))
FAIL=$((FAIL + HF))
echo
if [ "$RC" -eq 0 ] && [ "$HF" -eq 0 ] && [ "$FAIL" -eq 0 ]; then
  echo "HARDWARE PAGE GATE: PASS=$PASS FAIL=0"
  exit 0
fi
echo "HARDWARE PAGE GATE: PASS=$PASS FAIL=$FAIL"
exit 1
