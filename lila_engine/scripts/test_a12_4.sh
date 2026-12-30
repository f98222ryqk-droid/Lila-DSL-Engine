#!/usr/bin/env bash
# scripts/test_a12_4.sh — Slice A12.4 gate: Turbo Rush cart built from the
# pinned source through the new Rust js-parse/js-lower/js-host path.
#
# Normal mode proves:
#   - source pin unchanged, build is reproducible (two builds byte-identical),
#   - the SSA cart loads and plays in real Chromium live mode
#     (web/js_cart_ssa.html?live=1&gl=real), with no console errors, a driving
#     car, working boost, ARCADE/BRAIN toggle, quiz rows and answer click,
#   - the four visual gaps hold against the original page (TYPE NAME
#     placeholder, 16px mode-row, emoji spacing, title width/vertical layout),
#   - the 900-tick scripted state movie matches the original within tolerance
#     (speed/score/obstacle/coin positions/time; tolerated divergences listed),
#   - screenshots exist in docs/shots/a12_4_*.png.
#
# --sabotage injects `.mode-row{font-size:13px!important}` into the served
# web/js_cart_ssa.html before </style>, proves the edit landed, and requires
# the live visual check to fail non-zero naming visual-mode-row-16px.
set -u
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
SABOTAGE=0
[ "${1:-}" = "--sabotage" ] && SABOTAGE=1
TMP="$(mktemp -d)"
PAGE="$ROOT/web/js_cart_ssa.html"
RESTORE=""
cleanup() {
  if [ -n "$RESTORE" ] && [ -f "$RESTORE" ]; then cp "$RESTORE" "$PAGE"; fi
  rm -rf "$TMP"
}
trap cleanup EXIT
cd "$ROOT" || exit 2

if [ -f "$HOME/.lila_browser_env" ]; then
  # shellcheck disable=SC1090
  . "$HOME/.lila_browser_env"
fi
PW_DIR="${LILA_PLAYWRIGHT_DIR:-$ROOT/build/playwright}"
if [ -f "$PW_DIR/env.sh" ]; then
  # shellcheck disable=SC1090
  . "$PW_DIR/env.sh"
  export LD_LIBRARY_PATH
fi
export LILA_PLAYWRIGHT_DIR="$PW_DIR"

PASS=0
FAIL=0
pass() { PASS=$((PASS + 1)); echo "PASS: $*"; }
fail() { FAIL=$((FAIL + 1)); echo "FAIL: $*"; }

# ---- [1] source pin --------------------------------------------------------
SRC_SHA="$(sha256sum demo/turbo_rush/turbo_rush_source.html | awk '{print $1}')"
if [ "$SRC_SHA" = "b331a246c15f4bc316c4de04b0b63d3eb7fca8d5605aa6e6761b804be659b396" ]; then
  pass "source HTML pin unchanged"
else
  fail "source HTML pin changed: $SRC_SHA"
fi

if [ "$SABOTAGE" = 1 ]; then
  echo "== [sabotage] inject 13px mode-row into served web/js_cart_ssa.html =="
  [ -s "$PAGE" ] || { echo "FAIL: missing $PAGE" >&2; exit 2; }
  RESTORE="$TMP/js_cart_ssa.html.orig"
  cp "$PAGE" "$RESTORE"
  python3 - "$PAGE" <<'PY'
import sys
p = sys.argv[1]
s = open(p).read()
mark = ".mode-row{font-size:13px!important}"
if mark not in s:
    i = s.lower().rfind("</style>")
    if i < 0:
        sys.exit("no </style> in page")
    s = s[:i] + mark + "\n" + s[i:]
    open(p, "w").write(s)
PY
  if grep -q "font-size:13px!important" "$PAGE"; then
    pass "sabotage edit landed in served page (computed mode-row 13px)"
  else
    fail "sabotage edit did not land"
  fi
  timeout 140 node scripts/turbo_ssa_live.mjs --shots "$TMP/shots" > "$TMP/sab.log" 2>&1
  SAB_RC=$?
  cat "$TMP/sab.log"
  cp "$RESTORE" "$PAGE"
  RESTORE=""
  if [ "$SAB_RC" -ne 0 ]; then pass "sabotage live run exits non-zero (rc=$SAB_RC)"; else fail "sabotage live run exited 0"; fi
  if grep -q '^LIVE FAIL visual-mode-row-16px' "$TMP/sab.log"; then
    pass "sabotage failure names visual-mode-row-16px"
  else
    fail "sabotage failure did not name visual-mode-row-16px"
  fi
  echo "GATE a12.4 sabotage: pass=$PASS fail=$FAIL"
  [ "$FAIL" -eq 0 ] && exit 0
  exit 1
fi

# ---- [2] build reproducibility: two builds byte-identical ------------------
echo "== [2] build twice, compare hashes =="
for run in 1 2; do
  timeout 280 bash scripts/build_transpiled_turbo_ssa.sh > "$TMP/build$run.log" 2>&1
  RC=$?
  if [ "$RC" -ne 0 ]; then
    tail -20 "$TMP/build$run.log"
    fail "build run $run exit $RC"
  else
    pass "build run $run exit 0"
  fi
  sha256sum web/turbo_rush_ssa_html.lila web/turbo_rush_ssa_html.libyte | awk '{print $1}' > "$TMP/hash$run.txt"
  cat "$TMP/hash$run.txt"
done
if cmp -s "$TMP/hash1.txt" "$TMP/hash2.txt"; then
  pass "two builds byte-identical (lila + libyte sha256 match)"
else
  fail "two builds differ"
fi
grep -E "wrote:.*(lila|libyte)|ssa: verified|Unresolved host|Untyped host" "$TMP/build2.log" | sed 's/^/    /'

# ---- [3] Vercel routes -----------------------------------------------------
python3 - web/vercel.json > "$TMP/vercel.check" <<'PY'
import json, sys
try:
    d = json.load(open(sys.argv[1]))
    r = d.get("redirects", [])
    root = any(x.get("source") == "/" and "js_cart.html" in x.get("destination", "") for x in r)
    ssa = any(x.get("source") == "/js_cart_ssa" and "js_cart_ssa.html" in x.get("destination", "") and "turbo_rush_ssa_html.libyte" in x.get("destination", "") and "lila_domjs_ssa.wasm" in x.get("destination", "") for x in r)
    print("PASS: root route kept" if root else "FAIL: root route missing")
    print("PASS: /js_cart_ssa route points at SSA page/cart/wasm" if ssa else "FAIL: /js_cart_ssa route missing")
except Exception as e:
    print(f"FAIL: bad vercel.json: {e}")
PY
cat "$TMP/vercel.check"
PASS=$((PASS + $(grep -c '^PASS: ' "$TMP/vercel.check" || true)))
FAIL=$((FAIL + $(grep -c '^FAIL: ' "$TMP/vercel.check" || true)))

# ---- [4] live Chromium run: visuals, play, boost, toggle, quiz ------------
echo "== [4] live browser check (real DOM + real WebGL) =="
timeout 160 node scripts/turbo_ssa_live.mjs --shots docs/shots > "$TMP/live.log" 2>&1
LIVE_RC=$?
cat "$TMP/live.log"
if [ "$LIVE_RC" -eq 0 ] && ! grep -q '^LIVE FAIL' "$TMP/live.log"; then
  pass "live checks exit 0 (no console errors, visuals, drive, boost, toggle, quiz)"
else
  fail "live checks failed (rc=$LIVE_RC)"
fi

# ---- [5] scripted 900-tick state movie vs original ------------------------
echo "== [5] scripted 900-tick state movie (same ticks, same inputs) =="
MOVIE_OUT="$ROOT/build/turbo_ssa_movie/movie.json"
timeout 290 node scripts/turbo_ssa_movie.mjs --ticks 900 --out "$MOVIE_OUT" > "$TMP/movie.log" 2>&1
MOVIE_RC=$?
grep -E '^(MOVIE ticks|MOVIE notes-by-field|MOVIE DIVERGE|MOVIE artifact)' "$TMP/movie.log" | head -20
if [ "$MOVIE_RC" -eq 0 ]; then pass "movie exits 0"; else fail "movie exited $MOVIE_RC"; fi
if [ -s "$MOVIE_OUT" ]; then
  python3 - "$MOVIE_OUT" > "$TMP/movie.check" <<'PY'
import json, sys
d = json.load(open(sys.argv[1]))
def chk(c, ok, bad):
    print(("PASS: " + ok) if c else ("FAIL: " + bad))
div = d.get("divergences", [])
notes = d.get("notes", [])
chk(d.get("ticks") == 900 and len(d.get("samples", [])) >= 40,
    f"movie ticks=900 samples={len(d.get('samples', []))}", f"ticks/samples wrong: {d.get('ticks')}/{len(d.get('samples', []))}")
chk(len(div) == 0, "movie hard divergences=0", f"movie hard divergences={len(div)}")
chk(len(d.get("origErrors", [])) == 0 and len(d.get("cartErrors", [])) == 0,
    "movie no page/console errors", f"errors orig={d.get('origErrors')} cart={d.get('cartErrors')}")
counts = {}
for n in notes:
    counts[n["field"]] = counts.get(n["field"], 0) + 1
print(f"INFO: movie tolerated notes={len(notes)} by-field={json.dumps(counts, sort_keys=True)}")
s20 = next((s for s in d.get("samples", []) if s.get("tick") == 20), None)
ok20 = bool(s20) and s20["original"]["meta"] == s20["cart"]["meta"] and s20["original"]["playerBody"]["n"] == s20["cart"]["playerBody"]["n"] and s20["original"]["trafficYellow"] == s20["cart"]["trafficYellow"]
chk(ok20, "tick20 full canvas/player/traffic match exact", "tick20 sample mismatch")
for k in ("dom.score", "dom.speedVal", "dom.qText", "dom.quizOpen", "pix.coinTrail.visible", "pix.playerBody.rendered"):
    vals = [n for n in notes if n["field"] == k]
    if vals:
        print(f"INFO: note {k} count={len(vals)} first={json.dumps(vals[0])}")
PY
  cat "$TMP/movie.check"
  PASS=$((PASS + $(grep -c '^PASS: ' "$TMP/movie.check" || true)))
  FAIL=$((FAIL + $(grep -c '^FAIL: ' "$TMP/movie.check" || true)))
else
  fail "movie artifact missing: $MOVIE_OUT"
fi

# ---- [6] screenshots -------------------------------------------------------
echo "== [6] screenshots in docs/shots =="
SHOT_COUNT=0
for f in a12_4_orig_menu.png a12_4_live_menu.png a12_4_live_play.png a12_4_live_boost.png a12_4_live_quiz.png; do
  if [ -s "docs/shots/$f" ]; then
    SHOT_COUNT=$((SHOT_COUNT + 1))
    echo "    docs/shots/$f ($(wc -c < "docs/shots/$f") bytes)"
  else
    fail "missing screenshot docs/shots/$f"
  fi
done
[ "$SHOT_COUNT" -eq 5 ] && pass "5 screenshots present: a12_4_orig_menu.png a12_4_live_menu.png a12_4_live_play.png a12_4_live_boost.png a12_4_live_quiz.png"

echo "GATE a12.4 normal: pass=$PASS fail=$FAIL"
[ "$FAIL" -eq 0 ] && exit 0
exit 1
