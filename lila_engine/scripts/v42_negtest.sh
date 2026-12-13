#!/usr/bin/env bash
# v42_negtest.sh — the PGX leg's negative tests: every discriminating class
# of the PGX path corrupted in turn, each must FIRE the gate leg's probes,
# then everything restored byte-identical and the leg re-run green.
#
#   1. THE v41 STATUS QUO — the PGX branch disabled (sprites render as
#      their declared flat polys only): the span probes fire.
#   2. THE +5 CORRUPTION — the expectations shifted: probes fire at d=5.
#   3. THE sin/cos SWAP — co=sinA, sn=cosA (the original v42 bug, and a
#      trap: INVISIBLE at 45 deg where sin==cos): every rot!=45deg probe
#      with rot=0 transposes; the gate must fire.
#   4. THE ROUNDING — rustRound -> Math.round: the half-scale sprite's
#      negative-side .5 boundaries collapse both stripes; the probes at
#      57/58 fire exactly where the palette colors vanish.
#   5. THE BATCH TOKEN DROPPED — the PGX run's add bit pinned 0 (the
#      quads' own tok) instead of the declared poly's first vert: the
#      additive addcross renders convex; the additive probes fire.
set -uo pipefail
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT"

CHROME=""
for c in "$HOME/.cache/ms-playwright"/chromium-*/chrome-linux*/chrome \
         "$HOME/.cache/ms-playwright"/chromium-*/chrome-linux/chrome \
         /usr/bin/chromium /usr/bin/chromium-browser; do
  if [ -x "$c" ]; then CHROME="$c"; break; fi
done
[ -n "$CHROME" ] || { echo "NEGTEST: SKIP — no chromium"; exit 3; }

WORK=/tmp/v42negtest
rm -rf "$WORK"; mkdir -p "$WORK"
cp web/editor.html "$WORK/editor.pristine"
cp web/gate/pgx_expectations.json "$WORK/exp.pristine"

PASS=0; FAIL=0
# the ONE gate URL every corruption must fire on
URLARGS="gate=web_probe_pgx&cfg=PGX_f1&frame=1&knobs=0&forge=webpgx&minstream=300&exp=pgx_expectations&ref=PGX_f1.derived"
PROF=0

run_leg() {  # -> prints "FIRE <n>" (fired probes), "ERR" (the gate rejected the page), or empty (no verdict)
  local out=""
  for attempt in 1 2; do
    out=$(timeout 90 "$CHROME" --headless=new --no-sandbox --disable-gpu \
      --no-proxy-server --enable-unsafe-swiftshader --use-angle=swiftshader \
      --user-data-dir="$WORK/profile-$((PROF++))" --virtual-time-budget=20000 --dump-dom \
      "http://127.0.0.1:$PORT/editor.html?$URLARGS" 2>/dev/null \
      | rg -o 'GATEJSON\{[^"]*"config":"PGX_f1".*\}' | head -1 | sed 's/^GATEJSON//')
    if [ -n "$out" ] && ! echo "$out" | rg -q '"error"'; then break; fi
  done
  [ -z "$out" ] && return 1
  echo "$out" | python3 -c "
import json, sys
j = json.load(sys.stdin)
if j.get('error') or j.get('fail', 0) > 0 and 'probes' not in j:
    print('ERR: ' + str(j.get('error'))[:80]); sys.exit(0)
nfired = sum(1 for p in j['probes'] if not p['ok'])
print('FIRE', nfired)
"
}

PORT=$((33000 + RANDOM % 5000))
( cd web && python3 -m http.server "$PORT" > /dev/null 2>&1 & echo $! > "$WORK/server.pid" )
for i in $(seq 1 40); do
  if (exec 3<>"/dev/tcp/127.0.0.1/$PORT") 2>/dev/null; then exec 3>&- 3<&-; break; fi
  sleep 0.25
done

check_fired() {  # $1 = label, $2 = expected-at-least (0 = any fire), $3 = the verdict
  local label=$1 want=$2 got=$3 n=-1
  case "$got" in
    FIRE*) n=$(echo "$got" | awk '{print $2}') ;;
    ERR*) n=999 ;;   # the gate itself rejected the corrupted page — a fire
    *) n=-1 ;;
  esac
  if [ "$n" -ge "$want" ]; then
    echo "  $label: FIRED ($got) — ok"
    PASS=$((PASS+1))
  else
    echo "  $label: NOT FIRED ($got) — NEGTEST FAIL"
    FAIL=$((FAIL+1))
  fi
}

echo "== v42 negative tests: the PGX leg =="

# ---- 1. the v41 status quo: no PGX path at all ----
python3 - "$WORK" << 'PYEOF'
import sys
w = sys.argv[1]
b = open(f"{w}/editor.pristine").read()
needle = "        const pgx = atlas.pgx && atlas.pgx.get(spr);\n        if (pgx) {"
assert needle in b, "the PGX branch needle not found"
b = b.replace(needle, "        const pgx = atlas.pgx && atlas.pgx.get(spr);\n        if (false && pgx) {   // NEGTEST 1: the v41 status quo")
open("web/editor.html", "w").write(b)
print("  editor.html: PGX branch disabled")
PYEOF
F=$(run_leg); check_fired "status-quo (no PGX path)" 0 "$F"
cp "$WORK/editor.pristine" web/editor.html

# ---- 2. the +5 corruption on the expectations ----
python3 - << 'PYEOF'
import json
j = json.load(open("web/gate/pgx_expectations.json"))
for cfg in ("PGX_f1",):
    for p in j[cfg]:
        p["rgba"] = [(c + 5) % 256 for c in p["rgba"]]
json.dump(j, open("web/gate/pgx_expectations.json", "w"), indent=1)
print("  expectations: +5 corrupted")
PYEOF
F=$(run_leg); check_fired "+5-corrupted expectations" 60 "$F"
cp "$WORK/exp.pristine" web/gate/pgx_expectations.json

# ---- 3. the sin/cos swap (the original bug — invisible at 45deg) ----
python3 - "$WORK" << 'PYEOF'
import sys
w = sys.argv[1]
b = open(f"{w}/editor.pristine").read()
needle = "  const co = BigInt(cosA(rot)), sn = BigInt(sinA(rot)), sc8 = BigInt(scl);"
assert needle in b, "the transform needle not found"
b = b.replace(needle, "  const co = BigInt(sinA(rot)), sn = BigInt(cosA(rot)), sc8 = BigInt(scl);   // NEGTEST 3: the swap")
open("web/editor.html", "w").write(b)
print("  editor.html: sinA/cosA swapped")
PYEOF
F=$(run_leg); check_fired "sinA/cosA swap" 10 "$F"
cp "$WORK/editor.pristine" web/editor.html

# ---- 4. the rounding: Math.round instead of rustRound ----
python3 - "$WORK" << 'PYEOF'
import sys
w = sys.argv[1]
b = open(f"{w}/editor.pristine").read()
needle = "const rustRound = (v) => v < 0 ? Math.ceil(v - 0.5) : Math.floor(v + 0.5);"
assert needle in b, "the rustRound needle not found"
b = b.replace(needle, "const rustRound = (v) => Math.round(v);   // NEGTEST 4: half-toward-infinity")
open("web/editor.html", "w").write(b)
print("  editor.html: rustRound -> Math.round")
PYEOF
F=$(run_leg); check_fired "Math.round rounding" 2 "$F"
cp "$WORK/editor.pristine" web/editor.html

# ---- 5. the batch token dropped (add pinned 0) ----
python3 - "$WORK" << 'PYEOF'
import sys
w = sys.argv[1]
b = open(f"{w}/editor.pristine").read()
needle = 'texRuns.push({ first, count: (tv - first * 9) / 9, add: sv.tok0 & 1, pgx: true });'
assert needle in b, "the batch-token needle not found"
b = b.replace(needle, 'texRuns.push({ first, count: (tv - first * 9) / 9, add: 0, pgx: true });   // NEGTEST 5: the token dropped')
open("web/editor.html", "w").write(b)
print("  editor.html: the batch token pinned 0")
PYEOF
F=$(run_leg); check_fired "batch-token dropped" 3 "$F"
cp "$WORK/editor.pristine" web/editor.html

# ---- restoration proof + the green re-run ----
cmp -s "$WORK/editor.pristine" web/editor.html && echo "  editor.html restored byte-identical" || { echo "  editor.html RESTORATION FAILED"; FAIL=$((FAIL+1)); }
cmp -s "$WORK/exp.pristine" web/gate/pgx_expectations.json && echo "  expectations restored byte-identical" || { echo "  expectations RESTORATION FAILED"; FAIL=$((FAIL+1)); }
F=$(run_leg)
if [ "$F" = "FIRE 0" ]; then echo "  restored: the leg GREEN (0 probes fired) — ok"; PASS=$((PASS+1));
else echo "  restored: the leg still firing ($F) — NEGTEST FAIL"; FAIL=$((FAIL+1)); fi

kill "$(cat "$WORK/server.pid")" 2>/dev/null
pkill -f "http.server $PORT" 2>/dev/null
echo "== negtests: $PASS pass, $FAIL fail =="
[ "$FAIL" = "0" ] && echo "NEGTEST VERDICT: PASS" || { echo "NEGTEST VERDICT: FAIL"; exit 1; }
