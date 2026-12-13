#!/usr/bin/env bash
# v43_negtest.sh — the dusk/vignette-composition legs' negative tests:
# every discriminating class of the v43 rung corrupted in turn, each must
# FIRE the T_C_f1 leg (or the CPU anchor), then everything restored
# byte-identical and the leg re-run green.
#
#   1. THE VIGNETTE DROPPED — the editor's post pass pinned to a plain
#      copy (uPostVig = 0): the composite goes out UN-vignetted while
#      the derived replica carries the post multiply — the leg must fire.
#   2. THE POST-SITE ROUNDING — the shader's outer floor (the engine's
#      (v*f)>>8 TRUNCATION) given a +0.5 (round-half-up) at the
#      conversion site: every off-center pixel with a fractional product
#      shifts by 1 — the tol-0 probes must fire (the v42 quantization-
#      site doctrine, now on the post pass).
#   3. THE DUSK IGNORED — the sky quad pinned to u_mode 0 (the checker)
#      under knobs=14: the whole base is the wrong world; the leg must
#      fire hard (probes + over-band).
#   4. THE COMPOSITION ORDER — the INSTRUMENT corrupted: the vig applied
#      to the BASE pre-blend (inside scene_bg) and the final post pass
#      dropped — the WRONG ORDER class. The CPU anchor (the replica vs
#      the runner's --vignette dump) must fire: the engine's post pass
#      multiplies the FINAL composite, and the anchor discriminates the
#      order, not just the values.
#   5. THE +5 CORRUPTION — the expectations shifted: probes fire at d=5.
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
[ -f web/gate/T_C_f1.derived.raw ] && [ -f web/gate/tex_expectations.json ] \
  && [ -f web/gate/Tcpu_C_f1.raw ] && [ -f /tmp/webgate/game.forgepack ] \
  || { echo "NEGTEST: SKIP — run scripts/verify_web.sh first (the gate's outputs feed every check)"; exit 3; }

WORK=/tmp/v43negtest
rm -rf "$WORK"; mkdir -p "$WORK"
cp web/editor.html "$WORK/editor.pristine"
cp web/gate/tex_expectations.json "$WORK/exp.pristine"
cp scripts/probe_web_tex_calc.py "$WORK/instr.pristine"

PASS=0; FAIL=0
# the ONE gate URL every browser corruption must fire on
URLARGS="gate=web_probe_tex&cfg=T_C_f1&frame=1&knobs=14&forge=webtex&minstream=300&exp=tex_expectations&ref=T_C_f1.derived"
PROF=0

run_leg() {  # -> "FIRE <n>" (fired probes), "ERR" (the gate rejected the page), or empty (no verdict)
  local out=""
  for attempt in 1 2; do
    out=$(timeout 90 "$CHROME" --headless=new --no-sandbox --disable-gpu \
      --no-proxy-server --enable-unsafe-swiftshader --use-angle=swiftshader \
      --user-data-dir="$WORK/profile-$((PROF++))" --virtual-time-budget=20000 --dump-dom \
      "http://127.0.0.1:$PORT/editor.html?$URLARGS" 2>/dev/null \
      | rg -o 'GATEJSON\{[^"]*"config":"T_C_f1".*\}' | head -1 | sed 's/^GATEJSON//')
    if [ -n "$out" ] && ! echo "$out" | rg -q '"error"'; then break; fi
  done
  [ -z "$out" ] && return 1
  echo "$out" | python3 -c "
import json, sys
j = json.load(sys.stdin)
if j.get('error') or j.get('fail', 0) > 0 and 'probes' not in j:
    print('ERR: ' + str(j.get('error'))[:80]); sys.exit(0)
nfired = sum(1 for p in j['probes'] if not p['ok'])
over = j['diff']['over']
print('FIRE', nfired, 'over', over)
"
}

PORT=$((33000 + RANDOM % 5000))
( cd web && python3 -m http.server "$PORT" > /dev/null 2>&1 & echo $! > "$WORK/server.pid" )
for i in $(seq 1 40); do
  if (exec 3<>"/dev/tcp/127.0.0.1/$PORT") 2>/dev/null; then exec 3>&- 3<&-; break; fi
  sleep 0.25
done

check_fired() {  # $1 = label, $2 = expected-at-least probes (0 = any), $3 = the verdict
  local label=$1 want=$2 got=$3 n=-1 over=0
  case "$got" in
    FIRE*) n=$(echo "$got" | awk '{print $2}'); over=$(echo "$got" | awk '{print $4}') ;;
    ERR*) n=999 ;;   # the gate itself rejected the corrupted page — a fire
    *) n=-1 ;;
  esac
  # a fire is EITHER the probe count reaching the expectation OR any
  # over-band pixel (the leg's fail counter includes over>0 — the full-
  # frame diff catches what the sparse probes miss, e.g. a swapped base
  # world leaves most span interiors within tol while the frame burns)
  if [ "$n" -ge "$want" ] || [ "$over" -gt 0 ]; then
    echo "  $label: FIRED ($got) — ok"
    PASS=$((PASS+1))
  else
    echo "  $label: NOT FIRED ($got) — NEGTEST FAIL"
    FAIL=$((FAIL+1))
  fi
}

echo "== v43 negative tests: the dusk/vignette composition legs =="

# ---- 1. the vignette dropped (the post pass pinned to a plain copy) ----
python3 - "$WORK" << 'PYEOF'
import sys
w = sys.argv[1]
b = open(f"{w}/editor.pristine").read()
needle = "  gl.uniform1i(glProgs.uPostVig, vig ? 1 : 0);"
assert needle in b, "the post-pass needle not found"
b = b.replace(needle, "  gl.uniform1i(glProgs.uPostVig, 0);   // NEGTEST 1: the vignette dropped")
open("web/editor.html", "w").write(b)
print("  editor.html: uPostVig pinned 0")
PYEOF
F=$(run_leg); check_fired "vignette dropped" 10 "$F"
cp "$WORK/editor.pristine" web/editor.html

# ---- 2. the post-site rounding (the truncation site given a +0.5) ----
python3 - "$WORK" << 'PYEOF'
import sys
w = sys.argv[1]
b = open(f"{w}/editor.pristine").read()
needle = "    c.rgb = floor(floor(c.rgb * 255.0 + 0.5) * float(f) / 256.0) / 255.0;"
assert needle in b, "the post-shader needle not found"
b = b.replace(needle, "    c.rgb = floor(floor(c.rgb * 255.0 + 0.5) * float(f) / 256.0 + 0.5) / 255.0;   // NEGTEST 2: rounded at the site")
open("web/editor.html", "w").write(b)
print("  editor.html: the post product rounded, not truncated")
PYEOF
F=$(run_leg); check_fired "post-site rounding" 4 "$F"
cp "$WORK/editor.pristine" web/editor.html

# ---- 3. the dusk ignored (the sky quad pinned to the checker) ----
python3 - "$WORK" << 'PYEOF'
import sys
w = sys.argv[1]
b = open(f"{w}/editor.pristine").read()
needle = "  gl.uniform1i(glProgs.uSkyMode, dusk ? 1 : 0);"
assert needle in b, "the sky-mode needle not found"
b = b.replace(needle, "  gl.uniform1i(glProgs.uSkyMode, 0);   // NEGTEST 3: the dusk ignored")
open("web/editor.html", "w").write(b)
print("  editor.html: uSkyMode pinned 0")
PYEOF
F=$(run_leg); check_fired "dusk ignored (checker under knobs=14)" 10 "$F"
cp "$WORK/editor.pristine" web/editor.html

kill "$(cat "$WORK/server.pid")" 2>/dev/null
pkill -f "http.server $PORT" 2>/dev/null

# ---- 4. the composition ORDER (the instrument's vig on the BASE pre-blend) ----
python3 - "$WORK" << 'PYEOF'
import sys
w = sys.argv[1]
b = open(f"{w}/instr.pristine").read()
needle = """def scene_bg(knobs, frame, sx, sy):
    # the starfield's drift reads ADDR_FRAME at RENDER time = frame-1 (the
    # counter increments after the draw pass); the checker is f-free
    return base_bg(knobs, frame - 1, sx, sy)"""
assert needle in b, "the scene_bg needle not found"
b = b.replace(needle, """def scene_bg(knobs, frame, sx, sy):
    # NEGTEST 4: the vig applied to the BASE pre-blend (the WRONG order)
    px = base_bg(knobs, frame - 1, sx, sy)
    if knobs & 8:
        f = vig_factor(sx, sy)
        px = tuple((c * f) >> 8 for c in px)
    return px""")
needle2 = """    if not (knobs & 8):
        return rgb
    f = vig_factor(x, y)
    return tuple((c * f) >> 8 for c in rgb)"""
assert needle2 in b, "the post_vig needle not found"
b = b.replace(needle2, """    return rgb   # NEGTEST 4: the final post pass dropped""")
open("scripts/probe_web_tex_calc.py", "w").write(b)
print("  probe_web_tex_calc.py: vig pre-blend on the base, post pass dropped")
PYEOF
OUTV=$(WEBTEX_PACK=/tmp/webgate/game.forgepack python3 scripts/probe_web_tex_calc.py --validate-cpu web/gate/Tcpu_C_f1.raw 1 14 2>&1 || true)
if echo "$OUTV" | rg -q "CPU-ANCHOR FAIL"; then
  echo "  composition order: FIRED ($(echo "$OUTV" | rg -o 'CPU-ANCHOR FAIL.*') ) — ok"; PASS=$((PASS+1))
else
  echo "  composition order: NOT FIRED ($OUTV) — NEGTEST FAIL"; FAIL=$((FAIL+1))
fi
cp "$WORK/instr.pristine" scripts/probe_web_tex_calc.py

# ---- 5. the +5 corruption on the expectations ----
PORT=$((33000 + RANDOM % 5000))
( cd web && python3 -m http.server "$PORT" > /dev/null 2>&1 & echo $! > "$WORK/server.pid" )
for i in $(seq 1 40); do
  if (exec 3<>"/dev/tcp/127.0.0.1/$PORT") 2>/dev/null; then exec 3>&- 3<&-; break; fi
  sleep 0.25
done
python3 - << 'PYEOF'
import json
j = json.load(open("web/gate/tex_expectations.json"))
for p in j["T_C_f1"]:
    p["rgba"] = [(c + 5) % 256 for c in p["rgba"]]
json.dump(j, open("web/gate/tex_expectations.json", "w"), indent=1)
print("  expectations: T_C_f1 +5 corrupted")
PYEOF
F=$(run_leg); check_fired "+5-corrupted expectations" 18 "$F"
cp "$WORK/exp.pristine" web/gate/tex_expectations.json

# ---- restoration proof + the green re-run ----
cmp -s "$WORK/editor.pristine" web/editor.html && echo "  editor.html restored byte-identical" || { echo "  editor.html RESTORATION FAILED"; FAIL=$((FAIL+1)); }
cmp -s "$WORK/exp.pristine" web/gate/tex_expectations.json && echo "  expectations restored byte-identical" || { echo "  expectations RESTORATION FAILED"; FAIL=$((FAIL+1)); }
cmp -s "$WORK/instr.pristine" scripts/probe_web_tex_calc.py && echo "  probe_web_tex_calc.py restored byte-identical" || { echo "  instrument RESTORATION FAILED"; FAIL=$((FAIL+1)); }
F=$(run_leg)
if [ "$F" = "FIRE 0 over 0" ]; then echo "  restored: the leg GREEN (0 probes fired, 0 over-band) — ok"; PASS=$((PASS+1));
else echo "  restored: the leg still firing ($F) — NEGTEST FAIL"; FAIL=$((FAIL+1)); fi

kill "$(cat "$WORK/server.pid")" 2>/dev/null
pkill -f "http.server $PORT" 2>/dev/null
echo "== negtests: $PASS pass, $FAIL fail =="
[ "$FAIL" = "0" ] && echo "NEGTEST VERDICT: PASS" || { echo "NEGTEST VERDICT: FAIL"; exit 1; }
