#!/usr/bin/env bash
# v45_negtest.sh — the atlas-TEXEL-ALPHA legs' negative tests: every
# discriminating class of the v45 rung corrupted in turn, each must FIRE
# the standing legs (T_f1 / Add_f1 / AddGD_f1) or the derived comparison,
# then everything restored byte-identical and the legs re-run green.
#
#   1. THE SAMPLED TEXEL ALPHA PINNED 255 (both textured FSes) — the
#      atlas page's alpha byte dropped AT THE SAMPLE: the mid-alpha
#      coverage classes go tint-derived (hull 139 -> 254, stripe 95 ->
#      254) AND the GHOST/VOID texels render — the whole texel-alpha
#      class must burn (probes + over-band — the v43 lesson).
#   2. THE a==0 BRANCH RENDERS (the legacy FS pair) — putPx's hard no-op
#      for zero-coverage texels given `oc = sc` instead: the GHOST
#      blocks appear (the v44 needle, now through the atlas page).
#   3. THE CONVEX +128 SLOT DROPPED (the legacy FS pair) — the convex
#      blend loses the rounding slot: every mid-alpha texel blend (and
#      every a=254 under-fill) shifts by 1 at half the pixels.
#   4. THE ADDITIVE TRUNC SITE ROUNDED (the legacy FS pair) — the
#      additive arm's (sc*a)>>8 given the +128 always: the PAYLOAD
#      additive coverage (hull 139 / stripe 95 — never gated before
#      this rung) plus the standing additive legs all shift (Add_f1).
#   5. THE GAMMA TEX ADDITIVE dth DROPPED — the textured gamma FS's
#      additive arm loses the LINEAR-index dither (the tex FS's plain-a
#      form discriminates it from the tri FS's uint(a) — the v44
#      lesson): under AddGD_f1 the additive GHOST/VOID class
#      (L2S[lutIdx(S2L[d]+dth)] — the DST-dithers-through-the-LUT
#      round-trip, the strongest class this rung carries) must fire.
#   6. THE DERIVED REPLICA'S ALPHATEX SPANS CORRUPTED — the
#      instrument-side texel-alpha chain: the emitted derived
#      reference's three #alphatex spans shifted +5: the browser
#      (correct) must mismatch the wrong replica — the over-band fires.
#   7. THE +5 CORRUPTION — the expectations' 21 at_/atp_ texel-alpha
#      probes shifted: every one fires at d=5.
#   8. RESTORATION — everything cmp-identical, the legs re-run green.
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
[ -f web/gate/T_f1.derived.raw ] && [ -f web/gate/AddGD_f1.derived.raw ] \
  && [ -f web/gate/tex_expectations.json ] && [ -f web/gate/webtex.forgepack ] \
  && [ -f web/gate/add_expectations.json ] \
  || { echo "NEGTEST: SKIP — run scripts/verify_web.sh first (the gate's outputs feed every check)"; exit 3; }

WORK=/tmp/v45negtest
rm -rf "$WORK"; mkdir -p "$WORK"
cp web/editor.html "$WORK/editor.pristine"
cp web/gate/tex_expectations.json "$WORK/exp.pristine"
cp web/gate/T_f1.derived.raw "$WORK/T_f1.derived.pristine"

PASS=0; FAIL=0
PROF=0

# the leg runner: T_f1 (knobs 0, the convex classes), Add_f1 (knobs 0,
# the additive trunc classes), AddGD_f1 (knobs 20, the gamma+dither
# additive GHOST LUT-dither class)
run_leg() {  # $1 = cfg, $2 = knobs, $3 = gate, $4 = forge, $5 = exp -> FIRE/ERR/empty
  local cfg=$1 knobs=$2 gate=$3 forge=$4 exp=$5 out=""
  for attempt in 1 2; do
    out=$(timeout 90 "$CHROME" --headless=new --no-sandbox --disable-gpu \
      --no-proxy-server --enable-unsafe-swiftshader --use-angle=swiftshader \
      --user-data-dir="$WORK/profile-$((PROF++))" --virtual-time-budget=20000 --dump-dom \
      "http://127.0.0.1:$PORT/editor.html?gate=$gate&cfg=$cfg&frame=1&knobs=$knobs&forge=$forge&minstream=300&exp=$exp&ref=$cfg.derived" \
      2>/dev/null | rg -o "GATEJSON\{[^\"]*\"config\":\"$cfg\".*\}" | head -1 | sed 's/^GATEJSON//')
    if [ -n "$out" ] && ! echo "$out" | rg -q '"error"'; then break; fi
  done
  [ -z "$out" ] && { echo "NO-VERDICT"; return; }
  echo "$out" | python3 -c "
import json, sys
j = json.load(sys.stdin)
if j.get('error'):
    print('ERR: ' + str(j.get('error'))[:80]); sys.exit(0)
nfired = sum(1 for p in j['probes'] if not p['ok'])
over = j['diff']['over']
print('FIRE', nfired, 'over', over)
"
}

check_fired() {  # $1 = label, $2 = expected-at-least probes (0 = any), $3 = the verdict
  local label=$1 want=$2 got=$3 n=-1 over=0
  case "$got" in
    FIRE*) n=$(echo "$got" | awk '{print $2}'); over=$(echo "$got" | awk '{print $4}') ;;
    ERR*) n=999 ;;   # the gate itself rejected the corrupted page — a fire
    *) n=-1 ;;
  esac
  # the v43 doctrine: a fire is EITHER the probe count OR any over-band
  # pixel (the leg's fail counter includes over>0)
  if [ "$n" -ge "$want" ] || [ "$over" -gt 0 ]; then
    echo "  $label: FIRED ($got) — ok"
    PASS=$((PASS+1))
  else
    echo "  $label: NOT FIRED ($got) — NEGTEST FAIL"
    FAIL=$((FAIL+1))
  fi
}

PORT=$((33000 + RANDOM % 5000))
( cd web && python3 -m http.server "$PORT" > /dev/null 2>&1 & echo $! > "$WORK/server.pid" )
for i in $(seq 1 40); do
  if (exec 3<>"/dev/tcp/127.0.0.1/$PORT") 2>/dev/null; then exec 3>&- 3<&-; break; fi
  sleep 0.25
done

echo "== v45 negative tests: the atlas-TEXEL-ALPHA legs =="

# ---- 1. the sampled texel alpha pinned 255 (both textured FSes) ----
python3 - "$WORK" << 'PYEOF'
import sys
w = sys.argv[1]
b = open(f"{w}/editor.pristine").read()
needle = "  vec4 tb255 = floor(texelFetch(u_atlas, t, 0) * 255.0 + 0.5);  // texel bytes"
assert b.count(needle) == 2, "the texelFetch needle not found (or not 2x)"
b = b.replace(needle, needle + "\n  tb255.a = 255.0;   // NEGTEST 1: the sampled texel alpha dropped")
open("web/editor.html", "w").write(b)
print("  editor.html: the atlas texel alpha pinned 255 at the sample (both FSes)")
PYEOF
F=$(run_leg T_f1 0 web_probe_tex webtex tex_expectations); check_fired "sampled texel alpha pinned 255" 10 "$F"
cp "$WORK/editor.pristine" web/editor.html

# ---- 2. the a==0 branch renders (the legacy FS pair) ----
python3 - "$WORK" << 'PYEOF'
import sys
w = sys.argv[1]
b = open(f"{w}/editor.pristine").read()
# the 3-line context (convex -> else -> a==0) ships 2x — the legacy tri
# FS and the legacy textured-pass FS share it; both are corrupted (the
# T leg walks only the tex FS; the tri corruption is inert for it)
needle = """    oc = (sc * a + db * na + rd) >> 8;   // convex + 128 + dth, no clamp needed
  } else {
    oc = db;                      // a==0: putPx does nothing
  }"""
assert b.count(needle) == 2, "the legacy a==0 needle not found (or not 2x)"
b = b.replace(needle, """    oc = (sc * a + db * na + rd) >> 8;   // convex + 128 + dth, no clamp needed
  } else {
    oc = sc;                      // NEGTEST 2: a==0 renders the src
  }""")
open("web/editor.html", "w").write(b)
print("  editor.html: the legacy a==0 no-op given oc = sc (both FS sites)")
PYEOF
F=$(run_leg T_f1 0 web_probe_tex webtex tex_expectations); check_fired "a==0 renders (the GHOST class)" 3 "$F"
cp "$WORK/editor.pristine" web/editor.html

# ---- 3. the convex +128 slot dropped (the legacy FS pair) ----
python3 - "$WORK" << 'PYEOF'
import sys
w = sys.argv[1]
b = open(f"{w}/editor.pristine").read()
needle = "    oc = (sc * a + db * na + rd) >> 8;   // convex + 128 + dth, no clamp needed"
assert b.count(needle) == 2, "the convex-blend needle not found (or not 2x)"
b = b.replace(needle, "    oc = (sc * a + db * na) >> 8;   // NEGTEST 3: the +128 slot dropped")
open("web/editor.html", "w").write(b)
print("  editor.html: the convex blend loses the +128 slot (both FS sites)")
PYEOF
F=$(run_leg T_f1 0 web_probe_tex webtex tex_expectations); check_fired "convex +128 dropped" 10 "$F"
cp "$WORK/editor.pristine" web/editor.html

# ---- 4. the additive trunc site rounded (+128 always) — Add_f1 ----
python3 - "$WORK" << 'PYEOF'
import sys
w = sys.argv[1]
b = open(f"{w}/editor.pristine").read()
# 2x again: the legacy tri FS and the textured-pass FS share the trunc line
needle = "      oc = min(db + ((sc * a) >> 8), uvec3(255u));         // trunc — the engine's exact form"
assert b.count(needle) == 2, "the additive-trunc needle not found (or not 2x)"
b = b.replace(needle, "      oc = min(db + (((sc * a) + rd) >> 8), uvec3(255u));         // NEGTEST 4: the trunc site rounded")
open("web/editor.html", "w").write(b)
print("  editor.html: the additive trunc site given the +128 (both FS sites)")
PYEOF
F=$(run_leg Add_f1 0 web_probe_add webadd add_expectations); check_fired "additive trunc site rounded (payload coverage)" 5 "$F"
cp "$WORK/editor.pristine" web/editor.html

# ---- 5. the gamma TEX additive dth dropped (the GHOST LUT-dither class) ----
python3 - "$WORK" << 'PYEOF'
import sys
w = sys.argv[1]
b = open(f"{w}/editor.pristine").read()
# the TEXTURED gamma FS's additive arm uses the plain `a` form (the tri
# gamma FS casts uint(a) — the v44 discrimination): 3 channels, 1 site
needle = "((sl.r * a) >> 8)) + dth)"
assert b.count(needle) == 1, f"the tex-gamma additive dth needle: {b.count(needle)} occurrences (want 1)"
b = b.replace(needle, "((sl.r * a) >> 8)) + 0)")
open("web/editor.html", "w").write(b)
print("  editor.html: the textured gamma additive arm loses the linear-index dth")
PYEOF
F=$(run_leg AddGD_f1 20 web_probe_add webadd add_expectations); check_fired "gamma tex additive dth dropped (the GHOST LUT-dither)" 4 "$F"
cp "$WORK/editor.pristine" web/editor.html

# ---- 6. the derived replica's alphatex spans corrupted (the instrument-side chain) ----
python3 - <<'PYEOF'
# the three #alphatex spans on the T cart (15px oracle spans, the cosA=255
# algebra): [392,407)x[88,103), [396,411)x[92,107), [196,211)x[56,71) —
# every RGB byte inside +5
b = bytearray(open("web/gate/T_f1.derived.raw", "rb").read())
for (x0, y0, x1, y1) in ((392, 88, 407, 103), (396, 92, 411, 107),
                         (196, 56, 211, 71)):
    for y in range(y0, y1):
        for x in range(x0, x1):
            o = (y * 512 + x) * 4
            for k in range(3):
                b[o + k] = (b[o + k] + 5) & 0xFF
open("web/gate/T_f1.derived.raw", "wb").write(bytes(b))
print("  T_f1.derived.raw: the three alphatex spans +5 (the replica's texel-alpha chain wrong)")
PYEOF
F=$(run_leg T_f1 0 web_probe_tex webtex tex_expectations); check_fired "derived alphatex spans corrupted" 1 "$F"
cp "$WORK/T_f1.derived.pristine" web/gate/T_f1.derived.raw

# ---- 7. the +5 corruption on the texel-alpha expectations ----
python3 - <<'PYEOF'
import json
j = json.load(open("web/gate/tex_expectations.json"))
n = 0
for p in j["T_f1"]:
    if p["label"].startswith(("at_", "atp_")):
        p["rgba"] = [(c + 5) % 256 for c in p["rgba"]]
        n += 1
assert n == 21, f"shifted {n} probes (want 21)"
json.dump(j, open("web/gate/tex_expectations.json", "w"), indent=1)
print(f"  expectations: {n} texel-alpha probes +5 corrupted")
PYEOF
F=$(run_leg T_f1 0 web_probe_tex webtex tex_expectations); check_fired "+5-corrupted texel-alpha expectations" 15 "$F"
cp "$WORK/exp.pristine" web/gate/tex_expectations.json

# ---- 8. restoration proof + the green re-runs ----
cmp -s "$WORK/editor.pristine" web/editor.html && echo "  editor.html restored byte-identical" || { echo "  editor.html RESTORATION FAILED"; FAIL=$((FAIL+1)); }
cmp -s "$WORK/exp.pristine" web/gate/tex_expectations.json && echo "  expectations restored byte-identical" || { echo "  expectations RESTORATION FAILED"; FAIL=$((FAIL+1)); }
cmp -s "$WORK/T_f1.derived.pristine" web/gate/T_f1.derived.raw && echo "  derived raw restored byte-identical" || { echo "  derived raw RESTORATION FAILED"; FAIL=$((FAIL+1)); }
F=$(run_leg T_f1 0 web_probe_tex webtex tex_expectations)
case "$F" in
  "FIRE 0 over 0") echo "  green re-run: $F — ok"; PASS=$((PASS+1)) ;;
  *) echo "  green re-run: NOT GREEN ($F) — NEGTEST FAIL"; FAIL=$((FAIL+1)) ;;
esac
F=$(run_leg AddGD_f1 20 web_probe_add webadd add_expectations)
case "$F" in
  "FIRE 0 over 0") echo "  green re-run (additive gamma+dither): $F — ok"; PASS=$((PASS+1)) ;;
  *) echo "  green re-run (additive gamma+dither): NOT GREEN ($F) — NEGTEST FAIL"; FAIL=$((FAIL+1)) ;;
esac

kill "$(cat "$WORK/server.pid")" 2>/dev/null
pkill -f "http.server $PORT" 2>/dev/null

echo "== v45 negtests: $PASS pass, $FAIL fail =="
[ "$FAIL" = "0" ] && echo "NEGTEST VERDICT: PASS" || { echo "NEGTEST VERDICT: FAIL"; exit 1; }
