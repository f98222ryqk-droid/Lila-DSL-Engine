#!/usr/bin/env bash
# scripts/test_a11.sh — Slice A11 gate: generic live browser bridge for the
# rebuilt transpiled Turbo Rush cart (web/turbo_rush_html.libyte).
#
# Normal mode runs the Playwright harness against a local static server and
# exits 0 only when every live check passes.
# --sabotage rewrites the served js_cart.html viewport clamp to 512 px, proves
# the swap landed, and exits non-zero when the named check fails.
set -u
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
SABOTAGE=0
[ "${1:-}" = "--sabotage" ] && SABOTAGE=1
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT

PW_DIR="${LILA_PLAYWRIGHT_DIR:-$ROOT/build/playwright}"
if [ -f "$PW_DIR/env.sh" ]; then
  # shellcheck disable=SC1090
  . "$PW_DIR/env.sh"
  export LD_LIBRARY_PATH
fi
export LILA_PLAYWRIGHT_DIR="$PW_DIR"

echo "== [1] tracked rebuild artifacts present =="
for f in web/js_cart.html web/turbo_rush_html.libyte web/turbo_rush_html.lila web/lila_domjs_glreal.wasm; do
  if [ -s "$ROOT/$f" ]; then echo "ok   $f ($(wc -c < "$ROOT/$f") bytes)"; else echo "FAIL missing $f" >&2; exit 2; fi
done

echo "== [2] source HTML pin unchanged =="
SRC_SHA="$(sha256sum "$ROOT/demo/turbo_rush/turbo_rush_source.html" | awk '{print $1}')"
if [ "$SRC_SHA" = "b331a246c15f4bc316c4de04b0b63d3eb7fca8d5605aa6e6761b804be659b396" ]; then
  echo "ok   source HTML pin $SRC_SHA"
else
  echo "FAIL source HTML pin changed: $SRC_SHA" >&2
  exit 2
fi

if [ "$SABOTAGE" -eq 1 ]; then
  echo "== [3] sabotage: served viewport clamp broken, expect named FAIL and non-zero =="
  node "$ROOT/scripts/a11_live_test.mjs" --web "$ROOT/web" --sabotage > "$TMP/sab.log" 2>&1
  RC=$?
  tail -80 "$TMP/sab.log"
  if [ "$RC" -ne 0 ] && grep -q 'SABOTAGE OK' "$TMP/sab.log" && grep -q '^FAIL: canvas backing store equals innerWidth \* devicePixelRatio' "$TMP/sab.log"; then
    echo "SABOTAGE OK: live gate went red (rc=$RC) and named: canvas backing store equals innerWidth * devicePixelRatio"
    exit 1
  fi
  echo "FAIL: sabotage leg did not prove the red path (harness rc=$RC)"
  exit 2
fi

echo "== [3] headless Chromium from a local static server =="
node "$ROOT/scripts/a11_live_test.mjs" --web "$ROOT/web" > "$TMP/harness.log" 2>&1
RC=$?
cat "$TMP/harness.log"
HP="$(grep -c '^PASS: ' "$TMP/harness.log" || true)"
HF="$(grep -c '^FAIL: ' "$TMP/harness.log" || true)"
echo
if [ "$RC" -eq 0 ] && [ "$HF" -eq 0 ]; then
  echo "A11 LIVE GATE: PASS=$HP FAIL=0"
  exit 0
fi
echo "A11 LIVE GATE: PASS=$HP FAIL=$HF"
exit 1
