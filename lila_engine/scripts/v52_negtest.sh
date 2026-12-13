#!/usr/bin/env bash
# ============================================================================
# v52_negtest.sh — the editor's pak viewport gate + negative battery (P26.3)
# ============================================================================
# THE RUNG (the editor's 3D viewport — the browser tier's .lilapak
# consumer): editor.html gains the pak tab — the consumption path
# (lila_pak_load through the engine's verified views, the dequant walk,
# the ATL1 page upload, the LOD ladder by meshlet ranges), the viewport's
# OWN WebGL2 pipeline (textured, depth-tested, NEAREST atlas, the rect
# transform in the shader), and five web-gate legs (QP/QL2/QS128/QS260/
# QS384) carrying the three-way pin: the file-side instrument JSON, the
# in-page walk over the LIVE engine views, and the GPU readback.
# ZERO engine bytes, zero compiler bytes, zero wire changes — the v49
# wasm ABI surface consumed further, not extended.
#
# This script proves, in one run, on the committed tree:
#   GATE 0  the quilt fixture STILL regenerates byte-exact
#           (gen_v51_fixture_pak.py --check — an editor rung must not
#           move the fixture by one byte)
#   GATE 1  the derivation instrument is deterministic twice
#           (probe_pak2_calc.py --emit — the file-side pin's source)
#   GATE 2  the browser leg's GREEN baseline (QP fail=0, the reload
#           identity bit-identical)
# THE NEGATIVE BATTERY (each fire observed through the SAME chromium
# door the gate drives — the legs are not vacuous):
#   - a flipped expectation color  -> the QP leg FAILS (the GPU probe
#                                     AND the in-page walk both bite)
#   - a flipped ladder id          -> the shape pin fires by name
#                                     ("shape: ladder 2" — the live
#                                     views vs the file derivation)
#   - a tampered SERVED pak        -> the load refuses by name and the
#                                     leg dies loudly ("region digest
#                                     mismatch" — the editor's door)
#   - a tampered ATLS rect         -> the rect-lie probes FAIL (the
#                                     quadrant-boundary cells flip)
# Green re-runs close it: GATE 1 twice + QP green again at the end.
#
# Chromium resolution follows verify_web.sh (playwright cache first,
# loud SKIP — exit 3 — when no browser exists; never a silent pass).

set -u
ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
cd "$ROOT"
LILAC="$ROOT/compiler/target/release/lilac"
if [ ! -x "$LILAC" ]; then
  echo "v52_negtest: FAIL — no lilac binary (build the compiler first)"
  exit 1
fi

CHROME=""
for c in "$HOME/.cache/ms-playwright"/chromium-*/chrome-linux64/chrome \
         "$HOME/.cache/ms-playwright"/chromium-*/chrome-linux/chrome \
         /usr/bin/chromium /usr/bin/chromium-browser /usr/bin/google-chrome; do
  if [ -x "$c" ]; then CHROME="$c"; break; fi
done
if [ -z "$CHROME" ]; then
  echo "v52_negtest: SKIP — no chromium found (playwright cache or system)"
  exit 3
fi

FIRED=0
GREEN=0
FAILHARD=0

# ---- GATE 0: the fixture is byte-stable under an editor rung ----
if python3 scripts/gen_v51_fixture_pak.py --check > /tmp/v52_neg_g0.log 2>&1 \
   && rg -q "byte-exact|byte-identical" /tmp/v52_neg_g0.log; then
  echo "GATE 0 ok — the quilt fixture regenerates byte-exact (the editor rung moved nothing)"
  GREEN=$((GREEN+1))
else
  echo "GATE 0 FAIL — the quilt fixture moved:"; cat /tmp/v52_neg_g0.log | tail -3
  FAILHARD=1
fi

# ---- GATE 1: the instrument is deterministic (twice) ----
W=$(mktemp -d /tmp/lila_v52_neg.XXXXXX)
python3 scripts/probe_pak2_calc.py --emit "$W/a" > /dev/null 2>&1
python3 scripts/probe_pak2_calc.py --emit "$W/b" > /dev/null 2>&1
if cmp -s "$W/a/quilt_expectations.json" "$W/b/quilt_expectations.json"; then
  echo "GATE 1 ok — the derivation instrument agrees with itself (x2)"
  GREEN=$((GREEN+1))
else
  echo "GATE 1 FAIL — the instrument is not deterministic"
  FAILHARD=1
fi

# ---- stage the gate dir (the fixture trio the legs fetch) ----
rm -rf web/gate
mkdir -p web/gate
cp demo/forge_quilt/quilt.libyte web/gate/webquilt.libyte
cp demo/forge_quilt/game.lilapak web/gate/webquilt.lilapak
cp "$W/a/quilt_expectations.json" web/gate/quilt_expectations.json

PORT=$((20000 + RANDOM % 20000))
( cd web && python3 -m http.server "$PORT" > /dev/null 2>&1 & echo $! > "$W/server.pid" )
for i in $(seq 1 40); do
  if (exec 3<>"/dev/tcp/127.0.0.1/$PORT") 2>/dev/null; then exec 3>&- 3<&-; break; fi
  sleep 0.25
done

run_qp() {  # one chromium boot against the staged fixture; prints GATEJSON.
  # the cold-start retry law (the gate's own class): retry ONLY the EMPTY
  # verdict — a real verdict (green or failing) is the leg's substance and
  # never retries.
  local out=""
  for attempt in 1 2; do
    out=$(timeout 90 "$CHROME" --headless=new --no-sandbox --disable-gpu \
      --no-proxy-server --enable-unsafe-swiftshader --use-angle=swiftshader \
      --user-data-dir="$W/profile-$1-$attempt" --virtual-time-budget=20000 --dump-dom \
      "http://127.0.0.1:$PORT/editor.html?gate=webquilt&cfg=QP_f1&frame=1&knobs=0&pak=webquilt&exp=quilt_expectations&pakS=4096&paklod=full" \
      2>/dev/null | rg -o 'GATEJSON\{.*\}' | head -1 | sed 's/^GATEJSON//')
    [ -n "$out" ] && break
  done
  echo "$out"
}

jfail()   { echo "$1" | python3 -c "import json,sys; print(json.load(sys.stdin).get('fail',99))" 2>/dev/null; }
jerror()  { echo "$1" | python3 -c "import json,sys; print(json.load(sys.stdin).get('error',''))" 2>/dev/null; }
jprobes() { echo "$1" | python3 -c "import json,sys; j=json.load(sys.stdin); p=j.get('probes') or []; print('%d/%d' % (sum(1 for x in p if x['ok']), len(p)))" 2>/dev/null; }

# ---- GATE 2: the green baseline (the same door the mutations walk) ----
J="$(run_qp base)"
BASE_F=$(jfail "$J"); BASE_P=$(jprobes "$J")
if [ -n "$J" ] && [ "$BASE_F" = "0" ] && [ "$BASE_P" = "15/15" ]; then
  echo "GATE 2 ok — QP green on the staged fixture (probes 15/15, reload identity in-page)"
  GREEN=$((GREEN+1))
else
  echo "GATE 2 FAIL — the baseline leg is not green (fail=${BASE_F:-?} probes=${BASE_P:-?})"
  echo "$J" | head -c 400
  FAILHARD=1
fi

# ---- FIRE 1: a flipped expectation color ----
python3 - "$W" << 'PYEOF'
import json, sys
p = "web/gate/quilt_expectations.json"
j = json.load(open(p))
for pr in j["QP_f1"]:
    if pr["label"] == "T5 TL quadrant (red)":
        pr["rgba"] = [0, 255, 0]     # the lie: red flipped to green
json.dump(j, open(p, "w"), indent=1)
PYEOF
J="$(run_qp mut1)"; M1=$(jfail "$J"); M1P=$(jprobes "$J")
if [ -n "$J" ] && [ "$M1" != "0" ] && [ "$M1" != "99" ] && [ "$M1P" != "15/15" ]; then
  echo "FIRE 1 fired — the flipped color FAILS the leg (fail=$M1 probes=$M1P: the GPU + the walk both bite)"
  FIRED=$((FIRED+1))
else
  echo "FIRE 1 FAILED TO FIRE — a flipped banked color did not fail the leg (fail=${M1:-?})"
  FAILHARD=1
fi
cp "$W/a/quilt_expectations.json" web/gate/quilt_expectations.json

# ---- FIRE 2: a flipped ladder id (the shape pin) ----
python3 - << 'PYEOF'
import json
p = "web/gate/quilt_expectations.json"
j = json.load(open(p))
j["shape"]["ladder"][2]["ids"] = [0, 4]     # the lie: meshlet 3 -> 4
json.dump(j, open(p, "w"), indent=1)
PYEOF
J="$(run_qp mut2)"; M2E=$(jerror "$J")
if [ -n "$J" ] && echo "$M2E" | rg -q "shape: ladder 2"; then
  echo "FIRE 2 fired — the flipped ladder id trips the shape pin by name ('$M2E')"
  FIRED=$((FIRED+1))
else
  echo "FIRE 2 FAILED TO FIRE — the shape pin did not name the ladder lie (error='$M2E')"
  FAILHARD=1
fi
cp "$W/a/quilt_expectations.json" web/gate/quilt_expectations.json

# ---- FIRE 3: a tampered SERVED pak (the editor's own door) ----
python3 - << 'PYEOF'
# flip one byte inside the ATL1 region (file offset 2048, len 40968)
with open("web/gate/webquilt.lilapak", "r+b") as f:
    f.seek(2048 + 100)
    b = f.read(1)
    f.seek(2048 + 100)
    f.write(bytes([b[0] ^ 0xFF]))
PYEOF
J="$(run_qp mut3)"; M3E=$(jerror "$J")
if [ -n "$J" ] && echo "$M3E" | rg -q "region digest mismatch"; then
  echo "FIRE 3 fired — the tampered pak refuses BY NAME at the editor's door ('$M3E')"
  FIRED=$((FIRED+1))
else
  echo "FIRE 3 FAILED TO FIRE — the tampered pak did not refuse by name (error='$M3E')"
  FAILHARD=1
fi
cp demo/forge_quilt/game.lilapak web/gate/webquilt.lilapak

# ---- FIRE 4: a rect lie in the SERVED pak (the ATLS row moves 1 texel) ----
python3 - << 'PYEOF'
import struct
# the ATLS region (file offset 43024, len 14): u16 count + {sprite,tex,x,y,w,h}
# move the rect x from 1 to 2 — every boundary cell's sample flips
with open("web/gate/webquilt.lilapak", "r+b") as f:
    f.seek(43024 + 2 + 6)          # count(2) + sprite(2) + tex(2) + x(2)
    f.write(struct.pack("<H", 2))
PYEOF
J="$(run_qp mut4)"; M4=$(jfail "$J")
if [ -n "$J" ] && [ "$M4" != "0" ] && [ "$M4" != "99" ]; then
  echo "FIRE 4 fired — the 1-texel rect lie FAILS the leg (fail=$M4: the boundary probes bite)"
  FIRED=$((FIRED+1))
else
  echo "FIRE 4 FAILED TO FIRE — the rect lie did not fail the leg (fail=${M4:-?})"
  FAILHARD=1
fi
cp demo/forge_quilt/game.lilapak web/gate/webquilt.lilapak

# ---- the green close: the clean fixture is green again ----
J="$(run_qp close)"; CF=$(jfail "$J"); CP=$(jprobes "$J")
if [ -n "$J" ] && [ "$CF" = "0" ] && [ "$CP" = "15/15" ]; then
  echo "CLOSE ok — the clean fixture restored, QP green again (15/15)"
  GREEN=$((GREEN+1))
else
  echo "CLOSE FAIL — the restored fixture is not green (fail=${CF:-?} probes=${CP:-?})"
  FAILHARD=1
fi

kill "$(cat "$W/server.pid")" 2>/dev/null
pkill -f "http.server $PORT" 2>/dev/null
rm -rf "$W" web/gate          # the negtest leaves no staged gate dir behind

echo
echo "v52_negtest: FIRED $FIRED / 4, GREEN $GREEN / 4, hard-fails $FAILHARD"
[ "$FIRED" = "4" ] && [ "$GREEN" = "4" ] && [ "$FAILHARD" = "0" ] \
  && echo "v52 VERDICT: PASS" || { echo "v52 VERDICT: FAIL"; exit 1; }
