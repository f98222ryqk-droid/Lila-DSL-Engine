#!/usr/bin/env bash
# v44_negtest.sh — the palette-alpha PGX legs' negative tests: every
# discriminating class of the v44 rung corrupted in turn, each must FIRE
# the standing legs (PGX_f1 / PGXGD_f1) or the derived comparison, then
# everything restored byte-identical and the leg re-run green.
#
#   1. THE PARSER DROPS THE PAYLOAD ALPHA — the editor's PGX1 palette
#      read pins the alpha byte to 255: the mid-alpha quads go opaque
#      AND the GHOST quads become VISIBLE. The whole alpha class must
#      burn (probes + over-band — the v43 lesson: accept either).
#   2. THE a==0 BRANCH RENDERS (legacy tri FS) — putPx's hard no-op for
#      zero-coverage verts given `oc = sc` instead: the GHOST blocks
#      appear (the convex ghosts; the additive ghosts ride the additive
#      arm and stay dark — negtest 5 owns that arm).
#   3. THE CONVEX +128 SLOT DROPPED — the legacy tri FS's convex blend
#      loses the rounding slot: every mid-alpha blend (and every
#      a=254 under-fill in the flat world) shifts by 1 at half
#      the pixels — the frame must burn hard.
#   4. THE ADDITIVE TRUNC SITE ROUNDED — the legacy additive arm's
#      (sc*a)>>8 given the +128 always: the additive payload coverage
#      (hull 139 / stripe 95 — the v44 classes) plus the standing
#      additive legs all shift.
#   5. THE GAMMA ADDITIVE dth DROPPED — the gamma tri FS's additive
#      arm loses the LINEAR-index dither: under PGXGD_f1 the additive
#      GHOST class (L2S[lutIdx(S2L[d]+dth)] — the NOT-a-no-op class,
#      the strongest thing this rung carries) plus every additive
#      dither blend must fire.
#   6. THE DERIVED REPLICA'S ALPHA SPANS CORRUPTED — the instrument-
#      side alpha chain: the emitted derived reference's alpha-span
#      bytes shifted (+5): the browser (correct) must mismatch the
#      wrong replica — the over-band fires.
#   7. THE +5 CORRUPTION — the expectations' palette-alpha probes
#      shifted: the 25 alpha probes fire at d=5.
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
[ -f web/gate/PGX_f1.derived.raw ] && [ -f web/gate/PGXGD_f1.derived.raw ] \
  && [ -f web/gate/pgx_expectations.json ] && [ -f web/gate/webpgx.forgepack ] \
  || { echo "NEGTEST: SKIP — run scripts/verify_web.sh first (the gate's outputs feed every check)"; exit 3; }

WORK=/tmp/v44negtest
rm -rf "$WORK"; mkdir -p "$WORK"
cp web/editor.html "$WORK/editor.pristine"
cp web/gate/pgx_expectations.json "$WORK/exp.pristine"
cp web/gate/PGX_f1.derived.raw "$WORK/PGX_f1.derived.pristine"

PASS=0; FAIL=0
PROF=0

# TWO gate URLs: the legacy corruptions fire on PGX_f1 (knobs 0); the
# gamma+dither classes (negtest 5) need PGXGD_f1 (knobs 20)
run_leg() {  # $1 = cfg, $2 = knobs -> "FIRE <n> over <m>" / "ERR" / empty
  local cfg=$1 knobs=$2 out=""
  for attempt in 1 2; do
    out=$(timeout 90 "$CHROME" --headless=new --no-sandbox --disable-gpu \
      --no-proxy-server --enable-unsafe-swiftshader --use-angle=swiftshader \
      --user-data-dir="$WORK/profile-$((PROF++))" --virtual-time-budget=20000 --dump-dom \
      "http://127.0.0.1:$PORT/editor.html?gate=web_probe_pgx&cfg=$cfg&frame=1&knobs=$knobs&forge=webpgx&minstream=300&exp=pgx_expectations&ref=$cfg.derived" \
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

echo "== v44 negative tests: the palette-alpha PGX legs =="

# ---- 1. the parser drops the payload alpha (the PGX1 palette read) ----
python3 - "$WORK" << 'PYEOF'
import sys
w = sys.argv[1]
b = open(f"{w}/editor.pristine").read()
needle = "        pal.push([bytes[o2], bytes[o2 + 1], bytes[o2 + 2], bytes[o2 + 3]]);"
assert b.count(needle) == 1, "the PGX1 palette-read needle not found (or not unique)"
b = b.replace(needle, "        pal.push([bytes[o2], bytes[o2 + 1], bytes[o2 + 2], 255]);   // NEGTEST 1: the payload alpha dropped")
open("web/editor.html", "w").write(b)
print("  editor.html: the PGX1 palette alpha pinned 255")
PYEOF
F=$(run_leg PGX_f1 0); check_fired "parser drops the payload alpha" 10 "$F"
cp "$WORK/editor.pristine" web/editor.html

# ---- 2. the a==0 branch renders (the legacy tri FS's no-op removed) ----
python3 - "$WORK" << 'PYEOF'
import sys
w = sys.argv[1]
b = open(f"{w}/editor.pristine").read()
# the 3-line context (convex -> else -> a==0) ships 2x — the tri FS and
# the textured-pass FS share it; both are corrupted (the PGX leg walks
# only the tri FS; the tex FS corruption is inert for this leg)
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
F=$(run_leg PGX_f1 0); check_fired "a==0 renders (the GHOST class)" 3 "$F"
cp "$WORK/editor.pristine" web/editor.html

# ---- 3. the convex +128 slot dropped ----
python3 - "$WORK" << 'PYEOF'
import sys
w = sys.argv[1]
b = open(f"{w}/editor.pristine").read()
# the SAME convex line ships in the tri FS AND the textured-pass FS —
# both are corrupted (the PGX leg walks only the tri FS; a fire either
# way proves the gate catches a dropped rounding slot)
needle = "    oc = (sc * a + db * na + rd) >> 8;   // convex + 128 + dth, no clamp needed"
assert b.count(needle) == 2, "the convex-blend needle not found (or not 2x)"
b = b.replace(needle, "    oc = (sc * a + db * na) >> 8;   // NEGTEST 3: the +128 slot dropped")
open("web/editor.html", "w").write(b)
print("  editor.html: the convex blend loses the +128 slot (both FS sites)")
PYEOF
F=$(run_leg PGX_f1 0); check_fired "convex +128 dropped" 10 "$F"
cp "$WORK/editor.pristine" web/editor.html

# ---- 4. the additive trunc site rounded (+128 always) ----
python3 - "$WORK" << 'PYEOF'
import sys
w = sys.argv[1]
b = open(f"{w}/editor.pristine").read()
# 2x again: the tri FS and the textured-pass FS share the trunc line
needle = "      oc = min(db + ((sc * a) >> 8), uvec3(255u));         // trunc — the engine's exact form"
assert b.count(needle) == 2, "the additive-trunc needle not found (or not 2x)"
b = b.replace(needle, "      oc = min(db + (((sc * a) + rd) >> 8), uvec3(255u));         // NEGTEST 4: the trunc site rounded")
open("web/editor.html", "w").write(b)
print("  editor.html: the additive trunc site given the +128 (both FS sites)")
PYEOF
F=$(run_leg PGX_f1 0); check_fired "additive trunc site rounded" 5 "$F"
cp "$WORK/editor.pristine" web/editor.html

# ---- 5. the gamma additive dth dropped (the LUT-dither GHOST class) ----
python3 - "$WORK" << 'PYEOF'
import sys
w = sys.argv[1]
b = open(f"{w}/editor.pristine").read()
# the TRI gamma FS's additive arm casts `uint(a)` (the textured-pass FS
# uses the plain `a` form) — the cast makes the needle tri-only, 3x
needle = "uint(a)) >> 8)) + dth)"
assert b.count(needle) == 3, f"the tri-gamma additive dth needle: {b.count(needle)} occurrences (want 3)"
b = b.replace(needle, "uint(a)) >> 8)) + 0)")
open("web/editor.html", "w").write(b)
print("  editor.html: the tri gamma additive arm loses the linear-index dth")
PYEOF
F=$(run_leg PGXGD_f1 20); check_fired "gamma additive dth dropped (the GHOST LUT-dither)" 4 "$F"
cp "$WORK/editor.pristine" web/editor.html

# ---- 6. the derived replica's alpha spans corrupted (the instrument-side chain) ----
python3 - <<'PYEOF'
import struct
# the 4 alpha spans (draws 8..11): [392,408)x[88,104), [396,412)x[92,108),
# [392,408)x[372,388), [396,412)x[376,392) — every RGB byte inside +5
b = bytearray(open("web/gate/PGX_f1.derived.raw", "rb").read())
for (x0, y0, x1, y1) in ((392, 88, 408, 104), (396, 92, 412, 108),
                          (392, 372, 408, 388), (396, 376, 412, 392)):
    for y in range(y0, y1):
        for x in range(x0, x1):
            o = (y * 512 + x) * 4
            for k in range(3):
                b[o + k] = (b[o + k] + 5) & 0xFF
open("web/gate/PGX_f1.derived.raw", "wb").write(bytes(b))
print("  PGX_f1.derived.raw: the alpha spans +5 (the replica's alpha chain wrong)")
PYEOF
F=$(run_leg PGX_f1 0); check_fired "derived alpha spans corrupted" 1 "$F"
cp "$WORK/PGX_f1.derived.pristine" web/gate/PGX_f1.derived.raw

# ---- 7. the +5 corruption on the palette-alpha expectations ----
python3 - <<'PYEOF'
import json
j = json.load(open("web/gate/pgx_expectations.json"))
n = 0
for p in j["PGX_f1"]:
    if p["label"].startswith(("alpha", "adda")):
        p["rgba"] = [(c + 5) % 256 for c in p["rgba"]]
        n += 1
assert n == 25, f"shifted {n} probes (want 25)"
json.dump(j, open("web/gate/pgx_expectations.json", "w"), indent=1)
print(f"  expectations: {n} palette-alpha probes +5 corrupted")
PYEOF
F=$(run_leg PGX_f1 0); check_fired "+5-corrupted alpha expectations" 20 "$F"
cp "$WORK/exp.pristine" web/gate/pgx_expectations.json

# ---- 8. restoration proof + the green re-run ----
cmp -s "$WORK/editor.pristine" web/editor.html && echo "  editor.html restored byte-identical" || { echo "  editor.html RESTORATION FAILED"; FAIL=$((FAIL+1)); }
cmp -s "$WORK/exp.pristine" web/gate/pgx_expectations.json && echo "  expectations restored byte-identical" || { echo "  expectations RESTORATION FAILED"; FAIL=$((FAIL+1)); }
cmp -s "$WORK/PGX_f1.derived.pristine" web/gate/PGX_f1.derived.raw && echo "  derived raw restored byte-identical" || { echo "  derived raw RESTORATION FAILED"; FAIL=$((FAIL+1)); }
F=$(run_leg PGX_f1 0)
case "$F" in
  "FIRE 0 over 0") echo "  green re-run: $F — ok"; PASS=$((PASS+1)) ;;
  *) echo "  green re-run: NOT GREEN ($F) — NEGTEST FAIL"; FAIL=$((FAIL+1)) ;;
esac
F=$(run_leg PGXGD_f1 20)
case "$F" in
  "FIRE 0 over 0") echo "  green re-run (gamma+dither): $F — ok"; PASS=$((PASS+1)) ;;
  *) echo "  green re-run (gamma+dither): NOT GREEN ($F) — NEGTEST FAIL"; FAIL=$((FAIL+1)) ;;
esac

kill "$(cat "$WORK/server.pid")" 2>/dev/null
pkill -f "http.server $PORT" 2>/dev/null

echo "== v44 negtests: $PASS pass, $FAIL fail =="
[ "$FAIL" = "0" ] && echo "NEGTEST VERDICT: PASS" || { echo "NEGTEST VERDICT: FAIL"; exit 1; }
