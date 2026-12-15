#!/usr/bin/env bash
# scripts/test_turbo_rush_mosaic.sh — Slice 6 gate: turbo_rush boots through Mosaic.
#
# Proves, in one run:
#   0. NON-VACUOUS FIRST: a request for the old path must exit non-zero with
#      the named error E_LEGACY_PATH_REMOVED, and a different seed must give
#      a different state hash. A clean exit / equal hash there means the gate
#      would be vacuous, and it stops.
#   1. the 300-frame boot, run twice with the same seed: both runs exit 0 and
#      print the SAME state hash (determinism by construction, measured twice)
#   2. the boot log names the Mosaic analytic path and never the old one
#   3. three pictures were written, P6 512x384, and at least two differ
#   4. the per-frame timings at the start, the middle and the end, and the
#      total for 300 frames
#   2c. the row colour probe AFTER one frame: road, grass and car shaded
#      through the pipeline beside an f64 twin, each within 2 codes; under
#      three colour rows is a hard failure (the runner exits 3)
#   2d. the road pixels: six points (0.3/0.5/0.7 of the road half width, three
#      at frame 150 and three at frame 299) within 2 codes of 154,159,169
#   2e. CORRUPT: the road row colour shifted 8 codes must fail 2d by name
#
#   LILA_GATE_TMP=/path/you/own scripts/test_turbo_rush_mosaic.sh
set -u

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT" || exit 2
RUNNER="$ROOT/runtime/runner"
CART="$ROOT/turbo_rush/turbo_rush_sim.libyte"
OUT="${LILA_GATE_TMP:-$ROOT/build/turbo_rush_mosaic}"
rm -rf "$OUT"
mkdir -p "$OUT" || exit 2

fail=0
bad() { echo "FAIL: $*"; fail=1; }
need() { # what, file, regex
    if grep -qE "$3" "$2" 2>/dev/null; then return 0; fi
    bad "$1"
    return 1
}

[ -x "$RUNNER" ] || { echo "error: no runner at $RUNNER — build the runtime first" >&2; exit 2; }
[ -f "$CART" ] || { echo "error: no cart at $CART" >&2; exit 2; }

run_boot() { # seed, frames, ppm-dir, log
    ( cd "$ROOT" && "$RUNNER" "$CART" --boot mosaic --frames "$2" --seed "$1" \
        --state-hash --timings --ppm-dir "$3" ) > "$4" 2>&1
}

hash_of() { grep -oE 'state hash: 0x[0-9a-fA-F]+' "$1" | head -1 | cut -d' ' -f3; }

# ---- 0. corruption first ----------------------------------------------
echo "== 0. corruption: the old path and a wrong seed must be caught"

( cd "$ROOT" && "$RUNNER" "$CART" --boot legacy --frames 30 --noauto ) > "$OUT/legacy.log" 2>&1
legacy_rc=$?
if [ "$legacy_rc" -eq 0 ]; then
    bad "the old path was NOT refused — --boot legacy rendered anyway"
elif ! grep -q "E_LEGACY_PATH_REMOVED" "$OUT/legacy.log"; then
    bad "the old path failed, but without the named error E_LEGACY_PATH_REMOVED"
else
    echo "   CORRUPT legacy rc=$legacy_rc ($(grep -oE 'E_LEGACY_PATH_REMOVED[^[:cntrl:]]*' "$OUT/legacy.log" | head -1))"
fi

run_boot 7 60 "$OUT/seed7" "$OUT/seed7.log"
h7="$(hash_of "$OUT/seed7.log")"
run_boot 8 60 "$OUT/seed8" "$OUT/seed8.log"
h8="$(hash_of "$OUT/seed8.log")"
if [ -z "$h7" ] || [ -z "$h8" ]; then
    bad "the seed probe printed no state hash (h7='$h7' h8='$h8')"
elif [ "$h7" = "$h8" ]; then
    bad "seed 7 and seed 8 give the SAME hash — the seed is ignored"
else
    echo "   CORRUPT seed h7=$h7 h8=$h8 (different)"
fi

# ---- 1. the clean 300-frame boot, twice -------------------------------
echo "== 1. 300 frames through Mosaic, twice with the same seed"
run_boot 7 300 "$OUT/a" "$OUT/a.log"
rc_a=$?
run_boot 7 300 "$OUT/b" "$OUT/b.log"
rc_b=$?
[ "$rc_a" -eq 0 ] || { bad "the first 300-frame boot failed (see $OUT/a.log)"; tail -4 "$OUT/a.log" | sed 's/^/   /'; }
[ "$rc_b" -eq 0 ] || { bad "the second 300-frame boot failed (see $OUT/b.log)"; tail -4 "$OUT/b.log" | sed 's/^/   /'; }
ha="$(hash_of "$OUT/a.log")"
hb="$(hash_of "$OUT/b.log")"
if [ -z "$ha" ] || [ -z "$hb" ]; then
    bad "a clean boot printed no state hash (a='$ha' b='$hb')"
else
    echo "   state hash run1=$ha run2=$hb"
    [ "$ha" = "$hb" ] || bad "the same cart and seed gave DIFFERENT state hashes"
fi

# THE GAMEPLAY BASELINE: this is the hash slice 6 recorded for seed 7 over
# 300 frames. A visual change must not move it. It is pinned, not compared
# to itself.
BASE7="0x10C40DB5022A35A5"
if [ -n "$ha" ] && [ "$ha" != "$BASE7" ]; then
    bad "the state hash moved: run=$ha baseline=$BASE7 (the render must not touch the sim)"
elif [ -n "$ha" ]; then
    echo "   state hash matches the slice-6 baseline $BASE7"
fi

# NO DISCS: every row this boot writes is a box (the stand-in is gone)
discs="$(grep -oE 'box=[0-9]+ capsule=[0-9]+ sphere=[0-9]+ mesh=[0-9]+, 0 discs' "$OUT/a.log" | head -1)"
[ -n "$discs" ] && echo "   rows: $discs" || bad "no row/disc count in the boot log"
nrows="$(grep -oE '[0-9]+ Mosaic rows' "$OUT/a.log" | head -1 | cut -d' ' -f1)"
[ -n "$nrows" ] && [ "$nrows" -ge 20 ] || bad "too few 3D rows (found '${nrows:-none}')"
arms="$(grep -oE 'box=[0-9]+ capsule=[0-9]+ sphere=[0-9]+ mesh=[0-9]+' "$OUT/a.log" | head -1)"
[ -n "$arms" ] && echo "   arms: $arms" || bad "no arm counts in the boot log"
for a in box capsule sphere mesh; do
    n="$(echo "$arms" | grep -oE "$a=[0-9]+" | cut -d= -f2)"
    [ -n "$n" ] && [ "$n" -ge 1 ] || bad "the $a arm has no row — no arm may stay unused"
done
# ---- 2f. THE RAMP: its rows in the draw list and its own pixels --------
# The cart spawns a ramp only when `t % 300 == 0 && dist > 250`
# (turbo_rush_sim.lila:583): dist is 114.62 at frame 300 and 238.04 at 600, so
# the 300-frame window above has NO ramp at all (t5=0 alive). This leg runs to
# frame 1879, where three ramps are alive and one is 6.2 units from the eye, and
# samples the pixels the ramp's own rows painted.
echo "== 2f. the ramp: rows in the draw list, and its own pixels"
"$RUNNER" "$CART" --boot mosaic --seed 7 --frames 1880 --ramp-probe > "$OUT/ramp.log" 2>&1
rprc=$?
grep -E '^RAMP ' "$OUT/ramp.log" | sed 's/^/   /'
[ "$rprc" -eq 0 ] || bad "the ramp probe failed (exit $rprc — 1 no rows, 2 no pixels, 3 colour)"
rrows="$(grep -oE 'RAMP rows=[0-9]+' "$OUT/ramp.log" | head -1 | cut -d= -f2)"
[ -n "$rrows" ] && [ "$rrows" -ge 16 ] || bad "the draw list holds '${rrows:-none}' ramp rows (need >= 16: one ramp is 16 triangle rows)"
rw="$(grep -oE 'worst=[0-9]+' "$OUT/ramp.log" | head -1 | cut -d= -f2)"
[ -n "$rw" ] && [ "$rw" -le 2 ] || bad "the ramp's pixel is '${rw:-none}' codes off the frame's law (bar 2)"
# TEETH: the same run with the ramp rows suppressed must fail by name, and the
# lever must say it landed (a silent lever would make this pass vacuously)
"$RUNNER" "$CART" --boot mosaic --seed 7 --frames 1880 --ramp-probe --corrupt-ramp > "$OUT/ramp_corrupt.log" 2>&1
cprc=$?
if [ "$cprc" -eq 0 ]; then
    bad "the corrupt-ramp run still exited 0 — the ramp check has no teeth"
elif ! grep -q "CORRUPT ramp rows suppressed" "$OUT/ramp_corrupt.log"; then
    bad "the corrupt ramp did not fail by name: the sabotage never landed"
elif ! grep -q "E_RAMP_ABSENT" "$OUT/ramp_corrupt.log"; then
    bad "the corrupt ramp failed, but without the named error E_RAMP_ABSENT"
else
    echo "   CORRUPT ramp rc=$cprc ($(grep -oE 'E_RAMP_ABSENT[^[:cntrl:]]*' "$OUT/ramp_corrupt.log" | head -1))"
fi

# ---- 2g. THE COIN: a disc, its rows, its pixels, the row budget ----
# Q14: the coin is a thin disc, 16 triangles (an 8-gon lens with its face on
# local y), one row per triangle -> 16 rows per coin. The cart cannot carry the
# disc itself: its draw call is part of the state image, so any cart edit moves
# the pinned seed-7 hash (measured: 0x402F778178BA3CE1 adding a mesh, and
# 0x6BF35AE146349E5C changing one number). The row builder makes the disc from
# the instance's own AABB instead, and the pin stays 0x10C40DB5022A35A5.
echo "== 2g. the coin: the disc, its rows, its pixels, the row budget"
# (a) the busiest frame over the measured window: 44 coins at frame 1573
"$RUNNER" "$CART" --boot mosaic --seed 7 --frames 2401 --coin-max > "$OUT/coin_max.log" 2>&1
grep -E '^COINMAX ' "$OUT/coin_max.log" | sed 's/^/   /'
cmax="$(grep -oE '^COINMAX inst=[0-9]+' "$OUT/coin_max.log" | cut -d= -f2)"
[ -n "$cmax" ] && [ "$cmax" -ge 40 ] || bad "the busiest frame holds '${cmax:-no}' coins (need >= 40; it was 44 at frame 1573)"
# (b) that frame: rows per coin, the pixel law, the row budget
"$RUNNER" "$CART" --boot mosaic --seed 7 --frames 1574 --coin-probe > "$OUT/coin.log" 2>&1
corc=$?
grep -E '^COINSHAPE |^COIN ' "$OUT/coin.log" | sed 's/^/   /'
[ "$corc" -eq 0 ] || bad "the coin probe failed (exit $corc — 1 no rows, 2 no pixels, 3 colour, 4 shape)"
cc="$(grep -oE '^COINSHAPE items=[0-9]+' "$OUT/coin.log" | cut -d= -f2)"
crows="$(grep -oE '^COINSHAPE items=[0-9]+ rows=[0-9]+' "$OUT/coin.log" | sed 's/.*rows=//')"
cper="$(grep -oE 'per=[0-9]+' "$OUT/coin.log" | head -1 | cut -d= -f2)"
ctot="$(grep -oE 'total=[0-9]+' "$OUT/coin.log" | head -1 | cut -d= -f2)"
[ -n "$cper" ] && [ "$cper" -eq 16 ] || bad "each coin draws '${cper:-no}' rows, not 16 (a 16-triangle disc, one row each)"
[ -n "$cc" ] && [ -n "$crows" ] && [ "$crows" -eq $(( cc * 16 )) ] || bad "the draw list holds ${crows:-?} coin rows for ${cc:-?} coins, not coins x 16"
[ -n "$ctot" ] && [ "$ctot" -le 4096 ] || bad "the frame's ${ctot:-?} rows pass MAX_ROWS 4096"
echo "   BUDGET max_coins=$cmax rows_per_coin=$cper coin_rows=$(( cmax * cper )) rest=$(( ctot - crows )) total_at_${cc}_coins=$ctot of 4096"
cw="$(grep -oE 'worst=[0-9]+' "$OUT/coin.log" | head -1 | cut -d= -f2)"
[ -n "$cw" ] && [ "$cw" -le 2 ] || bad "the coin's pixel is '${cw:-none}' codes off the frame's law (bar 2)"
# COUNT: the live coins, as numbers, at every 300th frame
"$RUNNER" "$CART" --boot mosaic --seed 7 --frames 1201 --census > "$OUT/coin_census.log" 2>&1
grep -E '^CENSUS ' "$OUT/coin_census.log" | sed 's/^/   /'
clive="$(grep -E '^CENSUS f=1200 ' "$OUT/coin_census.log" | grep -oE 't6=[0-9]+' | cut -d= -f2)"
[ -n "$clive" ] && [ "$clive" -ge 40 ] || bad "frame 1200 holds '${clive:-no}' live coins (need >= 40)"
# TEETH A (shape): the same frame with the coin forced back to its OLD bound
"$RUNNER" "$CART" --boot mosaic --seed 7 --frames 1574 --coin-probe --coin-box > "$OUT/coin_box.log" 2>&1
kbrc=$?
if [ "$kbrc" -eq 0 ]; then
    bad "the coin-box run still exited 0 — the shape check has no teeth"
elif ! grep -q "CORRUPT coin box arm" "$OUT/coin_box.log"; then
    bad "the coin-box lever did not say it landed (CORRUPT coin box arm)"
elif ! grep -q "E_COIN_SHAPE" "$OUT/coin_box.log"; then
    bad "the box arm failed, but without the named error E_COIN_SHAPE"
else
    echo "   CORRUPT coin box rc=$kbrc ($(grep -oE 'E_COIN_SHAPE[^[:cntrl:]]*' "$OUT/coin_box.log" | head -1))"
fi
# TEETH B (rows): every coin instance dropped before its rows exist
"$RUNNER" "$CART" --boot mosaic --seed 7 --frames 1202 --coin-probe --corrupt-coin > "$OUT/coin_corrupt.log" 2>&1
kprc=$?
if [ "$kprc" -eq 0 ]; then
    bad "the corrupt-coin run still exited 0 — the coin check has no teeth"
elif ! grep -q "CORRUPT coin rows suppressed" "$OUT/coin_corrupt.log"; then
    bad "the corrupt coin did not say the sabotage landed (CORRUPT coin rows suppressed)"
elif ! grep -q "E_COIN_ABSENT" "$OUT/coin_corrupt.log"; then
    bad "the corrupt coin failed, but without the named error E_COIN_ABSENT"
else
    echo "   CORRUPT coin rc=$kprc ($(grep -oE 'E_COIN_ABSENT[^[:cntrl:]]*' "$OUT/coin_corrupt.log" | head -1))"
fi

# ---- 2h. THE TRAFFIC CAR: its rows and its own pixels ------------------
# The "car" clause in leg 2c is NOT a pixel check: probeRow re-runs the shading
# law with a fixed normal (0,0,1) and a fixed view, then compares it with an f64
# twin — it never reads the frame and never looks at a row's geometry. The row
# it grabs is the first kind-5 row, and at frame 0 that is a TREE TRUNK, rgba
# 0x8A5A33: ROWPROBE prints expected=195,168,126 actual=195,168,127 worst=1,
# a one-code rounding difference between the f32 path and the f64 twin. Traffic
# bodies are the cart's seven-colour palette (0xFF8A3D, 0x4DA8FF, 0xB78BFF,
# 0x57D9A3, 0xF96BA8, 0xE8ECF2, 0xFFD23F) and none of them is 0x8A5A33, so that
# clause never measured a car. This leg takes the pixels the traffic rows
# actually won, at frame 205: 17 bodies, 336 rows, the nearest painted body
# 29.5 units from the eye.
echo "== 2h. the traffic car: its rows, and its own pixels"
"$RUNNER" "$CART" --boot mosaic --seed 7 --frames 206 --car-probe > "$OUT/car.log" 2>&1
carc=$?
grep -E '^CARSHAPE |^CAR ' "$OUT/car.log" | sed 's/^/   /'
[ "$carc" -eq 0 ] || bad "the car probe failed (exit $carc — 1 no rows, 2 no pixels, 3 colour)"
citems="$(grep -oE '^CARSHAPE items=[0-9]+' "$OUT/car.log" | cut -d= -f2)"
ccrows="$(grep -oE '^CARSHAPE items=[0-9]+ rows=[0-9]+' "$OUT/car.log" | sed 's/.*rows=//')"
[ -n "$citems" ] && [ "$citems" -ge 1 ] || bad "the frame holds '${citems:-no}' traffic bodies (need >= 1)"
[ -n "$ccrows" ] && [ "$ccrows" -ge 12 ] || bad "the draw list holds '${ccrows:-no}' traffic rows (need >= 12: one body is 12 triangles)"
ccw="$(grep -oE '^CAR rows=[0-9]+ pixels=[0-9]+ .*worst=[0-9]+' "$OUT/car.log" | grep -oE 'worst=[0-9]+' | cut -d= -f2)"
[ -n "$ccw" ] && [ "$ccw" -le 2 ] || bad "the car's pixel is '${ccw:-none}' codes off the frame's law (bar 2)"
# TEETH: every traffic body dropped before its rows exist
"$RUNNER" "$CART" --boot mosaic --seed 7 --frames 206 --car-probe --corrupt-car > "$OUT/car_corrupt.log" 2>&1
krc=$?
if [ "$krc" -eq 0 ]; then
    bad "the corrupt-car run still exited 0 — the car check has no teeth"
elif ! grep -q "CORRUPT car rows suppressed" "$OUT/car_corrupt.log"; then
    bad "the corrupt car did not say the sabotage landed (CORRUPT car rows suppressed)"
elif ! grep -q "E_CAR_ABSENT" "$OUT/car_corrupt.log"; then
    bad "the corrupt car failed, but without the named error E_CAR_ABSENT"
else
    echo "   CORRUPT car rc=$krc ($(grep -oE 'E_CAR_ABSENT[^[:cntrl:]]*' "$OUT/car_corrupt.log" | head -1))"
fi

# ---- 2i. THE SUN'S SHADOW (Q18 — off by default) ------------------------
# One sun (SUN = 0.41,-0.5,0.74), one 256x256 depth map over an ortho frustum
# fitted to the frame's own casters, 4-tap PCF, applied to the sun's direct term
# (0.34 + 0.66*ndl*vis). The map is a render-time buffer OUTSIDE c.mem, so the
# state hash must not move. Default OFF: with it on, every lit pixel's law moves
# (the accepted road/grass/coin/ramp/car/dash laws hold only with it off).
echo "== 2i. the sun's shadow: one point darker, one point still, the hash still"
SO="$OUT/sh"
rm -rf "$SO"; mkdir -p "$SO"
( cd "$ROOT" && "$RUNNER" "$CART" --boot mosaic --frames 300 --seed 7 --shadows --state-hash --ppm-dir "$SO/on" ) > "$SO/on.log" 2>&1
( cd "$ROOT" && "$RUNNER" "$CART" --boot mosaic --frames 300 --seed 7 --state-hash --ppm-dir "$SO/off" ) > "$SO/off.log" 2>&1
( cd "$ROOT" && "$RUNNER" "$CART" --boot mosaic --frames 300 --seed 7 --corrupt-shadow --state-hash --ppm-dir "$SO/bad" ) > "$SO/bad.log" 2>&1
hon="$(hash_of "$SO/on.log")"; hoff="$(hash_of "$SO/off.log")"
grep -E '^SHADOW f=299' "$SO/on.log" | sed 's/^/   /'
if [ "$hon" != "$hoff" ]; then
    bad "E_SHADOW_HASH --shadows moved the state hash ($hoff off, $hon on) — the map must live outside c.mem"
elif [ "$hon" != "0x10C40DB5022A35A5" ]; then
    bad "E_SHADOW_HASH the hash is $hon, not the accepted 0x10C40DB5022A35A5"
else
    echo "   hash unchanged with the shadow on: $hon"
fi
# the two points, named by the row that paints them
"$RUNNER" "$CART" --boot mosaic --frames 300 --seed 7 --shadows --probe-pixel 208@237 > "$SO/p_sh.log" 2>&1
"$RUNNER" "$CART" --boot mosaic --frames 300 --seed 7 --shadows --probe-pixel 100@200 > "$SO/p_lit.log" 2>&1
"$RUNNER" "$CART" --boot mosaic --frames 300 --seed 7 --shadows --probe-pixel 53@190 > "$SO/p_lit2.log" 2>&1
p_sh="$(grep 'PIXEL f=299' "$SO/p_sh.log")"
p_lit="$(grep 'PIXEL f=299' "$SO/p_lit.log")"
p_lit2="$(grep 'PIXEL f=299' "$SO/p_lit2.log")"
echo "   $p_sh"
echo "   $p_lit"
echo "   $p_lit2"
case "$p_sh" in *"vis=0.00"*) : ;; *) bad "E_SHADOW pit the probe found no shadow at (208,237): $p_sh";; esac
case "$p_lit" in *"vis=1.00"*) : ;; *) bad "E_SHADOW the control point (100,200) is not lit: $p_lit";; esac
case "$p_lit2" in *"vis=1.00"*) : ;; *) bad "E_SHADOW the control point (53,190) is not lit: $p_lit2";; esac
# the sabotage must have landed before the pixels are judged
if ! grep -q 'corrupt=true' "$SO/bad.log"; then
    bad "E_SHADOW the corrupt-shadow run did not report corrupt=true (the sabotage did not land)"
fi
PX=$(python3 - "$SO/on/turbo_f0299.ppm" "$SO/off/turbo_f0299.ppm" "$SO/bad/turbo_f0299.ppm" <<'PYEOF'
import sys
def load(p):
    d = open(p, 'rb').read()
    parts = d.split(b'\n', 3)
    w, h = map(int, parts[1].split())
    return w, h, parts[3]
w, h, on = load(sys.argv[1]); _, _, off = load(sys.argv[2]); _, _, bad = load(sys.argv[3])
def px(buf, x, y):
    o = (y * w + x) * 3
    return (buf[o], buf[o + 1], buf[o + 2])
sh = (208, 237); lit = [(100, 200), (53, 190)]
a = px(on, *sh); b = px(off, *sh); c = px(bad, *sh)
drop = min(b[i] - a[i] for i in range(3))
msgs = []
if drop < 10:
    msgs.append(f"E_SHADOW the shadowed point {sh} is only {drop} codes darker (on {a}, off {b})")
if c != b:
    msgs.append(f"E_SHADOW the corrupt arm moved the shadowed point (corrupt {c}, off {b}) — the teeth failed")
for pt in lit:
    la = px(on, *pt); lb = px(off, *pt); lc = px(bad, *pt)
    if la != lb or la != lc:
        msgs.append(f"E_SHADOW the lit point {pt} moved: on {la}, off {lb}, corrupt {lc}")
print("|".join(msgs) if msgs else f"OK {a} vs {b} = {drop} codes")
PYEOF
)
case "$PX" in
    OK*) echo "   pixels: shadowed 509,219 darker by ${PX#OK }";;
    *) IFS='|' read -ra MSGS <<< "$PX"; for m in "${MSGS[@]}"; do [ -n "$m" ] && bad "$m"; done;;
esac

# ---- 2b. the shading law ----------------------------------------------
echo "== 2b. the shading law"
"$RUNNER" "$CART" --boot mosaic --shade-probe > "$OUT/probe.log" 2>&1
prc=$?
[ "$prc" -eq 0 ] || bad "the shade probe did not run (exit $prc)"
grep -E '^SHADE ' "$OUT/probe.log" | sed 's/^/   /'
law="$(grep -oE 'SHADE law .*worst=[0-9]+' "$OUT/probe.log" | grep -oE 'worst=[0-9]+' | cut -d= -f2)"
spec="$(grep -oE 'SHADE spec .*worst=[0-9]+' "$OUT/probe.log" | grep -oE 'worst=[0-9]+' | cut -d= -f2)"
dark="$(grep -oE 'SHADE shadow .*darker=[0-9]+' "$OUT/probe.log" | grep -oE 'darker=[0-9]+' | cut -d= -f2)"
[ -n "$law" ] && [ "$law" -le 1 ] || bad "the flat-surface law is off by more than 1 code (worst=${law:-none})"
[ -n "$spec" ] && [ "$spec" -le 1 ] || bad "the GGX law is off by more than 1 code (worst=${spec:-none})"
[ -n "$dark" ] && [ "$dark" -ge 20 ] || bad "the ground blob does not darken the contact point (darker=${dark:-none})"
echo "   law=${law:-?} spec=${spec:-?} shadow_darker=${dark:-?}"

# the corruption leg: break the GGX denominator and the shadow term
"$RUNNER" "$CART" --boot mosaic --shade-probe --corrupt-shading > "$OUT/probe_corrupt.log" 2>&1
cdark="$(grep -oE 'SHADE shadow .*darker=[0-9]+' "$OUT/probe_corrupt.log" | grep -oE 'darker=[0-9]+' | cut -d= -f2)"
cworst="$(grep -oE 'SHADE probe worst=[0-9]+' "$OUT/probe_corrupt.log" | cut -d= -f2)"
if [ -z "$cworst" ]; then
    bad "the corrupt shading probe printed no worst"
elif [ "$cworst" -le 1 ]; then
    bad "breaking the GGX denominator and the shadow term changed NOTHING (worst=$cworst)"
elif [ "${cdark:-1}" -ne 0 ]; then
    bad "the shadow term was broken but the contact point still darkened (darker=$cdark)"
else
    echo "   CORRUPT shading: shadow darker=$cdark, probe worst=$cworst (caught by name)"
fi

# ---- 2c. the row colour probe, AFTER one frame -------------------------
# The probe shades three REAL rows (road, grass, car) through the frame's own
# law beside an f64 twin of that law. It runs after frame 0 has drawn, because
# before the first frame the captured mesh list is empty and the probe would
# measure nothing. Fewer than three colour rows is exit 3, and this step
# fails on it — a probe that found nothing must never look like agreement.
echo "== 2c. the row colour probe (road, grass, car — after one frame)"
"$RUNNER" "$CART" --boot mosaic --seed 7 --row-probe-after > "$OUT/rowprobe.log" 2>&1
rprc=$?
grep -E '^ROWPROBE' "$OUT/rowprobe.log" | sed 's/^/   /'
nprobe="$(grep -cE '^ROWPROBE row=' "$OUT/rowprobe.log" || true)"
pworst="$(grep -oE '^ROWPROBE rows=[0-9]+ worst=[0-9]+' "$OUT/rowprobe.log" | grep -oE 'worst=[0-9]+' | cut -d= -f2 | tail -1)"
if [ "${nprobe:-0}" -lt 3 ]; then
    bad "the row probe found fewer than three colour rows (found ${nprobe:-0}, exit $rprc)"
elif [ "$rprc" -ne 0 ]; then
    bad "the row probe exited $rprc; it must exit 0 only when it measured three rows"
elif [ -z "${pworst:-}" ] || [ "$pworst" -gt 2 ]; then
    bad "the row probe is off by more than 2 codes (worst=${pworst:-none})"
else
    echo "   ROWPROBE rows=$nprobe worst=$pworst (tolerance 2)"
fi

# ---- 2d. the road pixels: six points, within 2 codes of 154,159,169 ----
# Each point sits at 0.3, 0.5 or 0.7 of a road row's HALF WIDTH — three points
# at frame 150 and three at frame 299. The two outer-edge points used before
# hit a ramp or a field tile that sits in front of the road; that is correct
# behaviour, so the sample moved inward instead of the check getting weaker.
# Every failure of this check is named "road pixel check".
road_pixel_check() { # log ; prints named FAIL lines, returns the count
    local lg="$1" line got r g b dr dg db dm n150 n299 nbad=0
    n150="$(grep -cE '^ROADPX f=150 ' "$lg" || true)"
    n299="$(grep -cE '^ROADPX f=299 ' "$lg" || true)"
    if [ "${n150:-0}" -ne 3 ]; then
        echo "FAIL: road pixel check needs three points at frame 150 (found ${n150:-0})"
        nbad=$((nbad + 1))
    fi
    if [ "${n299:-0}" -ne 3 ]; then
        echo "FAIL: road pixel check needs three points at frame 299 (found ${n299:-0})"
        nbad=$((nbad + 1))
    fi
    while IFS= read -r line; do
        [ -n "$line" ] || continue
        got="$(echo "$line" | grep -oE 'got=[0-9]+,[0-9]+,[0-9]+' | cut -d= -f2)"
        if [ -z "$got" ]; then
            echo "FAIL: road pixel check line has no colour — $line"
            nbad=$((nbad + 1))
            continue
        fi
        echo "   $line"
        r="${got%%,*}"
        g="${got#*,}"
        g="${g%%,*}"
        b="${got##*,}"
        dr=$(( r > 154 ? r - 154 : 154 - r ))
        dg=$(( g > 159 ? g - 159 : 159 - g ))
        db=$(( b > 169 ? b - 169 : 169 - b ))
        dm="$dr"
        [ "$dg" -gt "$dm" ] && dm="$dg"
        [ "$db" -gt "$dm" ] && dm="$db"
        if [ "$dm" -gt 2 ]; then
            echo "FAIL: road pixel check off by $dm codes (want 154,159,169) — $line"
            nbad=$((nbad + 1))
        fi
    done < <(grep -E '^ROADPX ' "$lg")
    return "$nbad"
}

echo "== 2d. the road pixels: six points, 0.3/0.5/0.7 of the half width"
( cd "$ROOT" && "$RUNNER" "$CART" --boot mosaic --seed 7 --frames 300 --dbg-rows \
    --ppm-dir "$OUT/road" ) > "$OUT/road.log" 2>&1
road_out="$(road_pixel_check "$OUT/road.log")"
road_rc=$?
[ -n "$road_out" ] && echo "$road_out"
if [ "$road_rc" -ne 0 ]; then
    fail=1
else
    echo "   ROAD six points within 2 codes of 154,159,169"
fi

# ---- 2e. CORRUPT: the road colour moved 8 codes, caught by name --------
echo "== 2e. CORRUPT: the road row colour shifted 8 codes"
( cd "$ROOT" && "$RUNNER" "$CART" --boot mosaic --seed 7 --frames 300 --dbg-rows \
    --corrupt-road-colour --ppm-dir "$OUT/road_corrupt" ) > "$OUT/road_corrupt.log" 2>&1
corrupt_out="$(road_pixel_check "$OUT/road_corrupt.log")"
corrupt_rc=$?
if [ "$corrupt_rc" -eq 0 ]; then
    bad "shifting the road colour by 8 codes did NOT fail the check — 2d is vacuous"
elif ! echo "$corrupt_out" | grep -q 'FAIL: road pixel check'; then
    bad "the road corruption was caught, but not by name (no 'FAIL: road pixel check')"
else
    echo "   CORRUPT road colour +8: $(echo "$corrupt_out" | grep 'off by' | head -1)"
fi

# ---- 2f. THE HUD: real glyph rows through the modern plane ------------
# v95: the modern plane now has a TEXT arm. The HUD is the frame number and
# the speed, top left, one row per inked glyph, solved by the kernel. This leg
# names the place (6,6 and 6,26), the colours (white and the game's amber) and
# the frame (150); the corruption leg blanks the glyph bits so the SAME check
# must fail by name while the rows still reach the plane.
echo "== 2f. the HUD (frame number + speed, top left, through the glyph arm)"
cat > "$OUT/hudpx.py" <<'PY'
import sys

def read(p):
    d = open(p, 'rb').read()
    q = d.split(b'\n', 3)
    w, h = map(int, q[1].split())
    return w, h, q[3]

def at(px, w, x, y):
    o = (y * w + x) * 3
    return (px[o], px[o + 1], px[o + 2])

WHITE = (255, 255, 255)
AMBER = (255, 210, 63)

def check(p, f):
    w, h, px = read(p)
    bad = 0
    a = at(px, w, 6, 6)
    print(f"HUDPX f={f} at=6,6 got={a[0]},{a[1]},{a[2]} want=255,255,255")
    if a != WHITE:
        print(f"FAIL: HUD pixel check frame {f}: the F's first cell at (6,6) is {a}, not white")
        bad += 1
    k = at(px, w, 6, 26)
    print(f"HUDPX f={f} at=6,26 got={k[0]},{k[1]},{k[2]} want=255,210,63")
    if k != AMBER:
        print(f"FAIL: HUD pixel check frame {f}: the K at (6,26) is {k}, not amber 255,210,63")
        bad += 1
    nw = na = 0
    for y in range(0, 50):
        for x in range(0, 200):
            c = at(px, w, x, y)
            if c == WHITE:
                nw += 1
            elif c == AMBER:
                na += 1
    print(f"HUDPX f={f} white={nw} amber={na}")
    if nw < 100:
        print(f"FAIL: HUD pixel check frame {f}: only {nw} white glyph pixels (want >= 100)")
        bad += 1
    if na < 50:
        print(f"FAIL: HUD pixel check frame {f}: only {na} amber glyph pixels (want >= 50)")
        bad += 1
    return bad

n = 0
for arg in sys.argv[1:]:
    f, p = arg.split('=')
    n += check(p, f)
sys.exit(0 if n == 0 else 1)
PY
HUD="$OUT/hud"
( cd "$ROOT" && "$RUNNER" "$CART" --boot mosaic --seed 7 --frames 300 --dbg-rows --ppm-dir "$HUD" ) > "$OUT/hud.log" 2>&1
hud_rc=$?
[ "$hud_rc" -eq 0 ] || bad "the HUD run exited $hud_rc"
hudg="$(grep -E '^HUDG f=150 ' "$OUT/hud.log" | head -1)"
[ -n "$hudg" ] && echo "   $hudg" || bad "no HUDG line at frame 150"
grep -qE '^HUDG f=150 rows=14 glyphs=14 spdK=[0-9]+ corrupt=false' "$OUT/hud.log" \
    || bad "frame 150 did not submit 14 glyph rows (got: ${hudg:-none})"
hspd="$(echo "$hudg" | grep -oE 'spdK=[0-9]+' | cut -d= -f2)"
[ -n "$hspd" ] && [ "$hspd" -ge 1 ] || bad "the HUD printed no speed at frame 150 (spdK=${hspd:-none})"
hud_out="$(python3 "$OUT/hudpx.py" f0="$HUD/turbo_f0000.ppm" f150="$HUD/turbo_f0150.ppm" f299="$HUD/turbo_f0299.ppm" 2>&1)"
hud_px_rc=$?
echo "$hud_out" | grep -v '^FAIL' | sed 's/^/   /'
if [ "$hud_px_rc" -ne 0 ]; then
    echo "$hud_out" | grep '^FAIL' | sed 's/^/   /'
    fail=1
else
    echo "   HUD glyph pixels: white at (6,6), amber at (6,26), frames 0/150/299"
fi

# ---- 2g. CORRUPT: the glyph bits are blanked ------------------------
# The rows still reach the plane (HUDG prints rows>=1) and the lever is
# visible (corrupt=true); only the INK is gone. A check that passed here
# would be vacuous, so this leg fails by name if it does.
echo "== 2g. CORRUPT: the glyph bits are blanked (the arm must draw nothing)"
HUDC="$OUT/hud_corrupt"
( cd "$ROOT" && "$RUNNER" "$CART" --boot mosaic --seed 7 --frames 300 --dbg-rows --corrupt-glyph --ppm-dir "$HUDC" ) > "$OUT/hud_corrupt.log" 2>&1
clog="$(grep -E '^HUDG f=150 ' "$OUT/hud_corrupt.log" | head -1)"
echo "$clog" | grep -q 'corrupt=true' \
    || bad "the --corrupt-glyph lever did not land (no corrupt=true in '$clog')"
crows="$(echo "$clog" | grep -oE 'rows=[0-9]+' | cut -d= -f2)"
[ -n "$crows" ] && [ "$crows" -ge 1 ] \
    || bad "the corrupt run submitted no glyph rows — the rows must still reach the plane"
cout="$(python3 "$OUT/hudpx.py" f150="$HUDC/turbo_f0150.ppm" 2>&1)"
crc=$?
if [ "$crc" -eq 0 ]; then
    bad "blanking the glyph bits did NOT fail the HUD pixel check — 2f is vacuous"
elif ! echo "$cout" | grep -q 'FAIL: HUD pixel check'; then
    bad "the HUD corruption was caught, but not by name (no 'FAIL: HUD pixel check')"
else
    echo "   CORRUPT glyph bits (rows=$crows still submitted): $(echo "$cout" | grep 'FAIL: HUD pixel check' | head -1)"
fi

timings="$(grep -oE 'turbo timing f=[0-9]+ ms=[0-9.]+' "$OUT/a.log")"
[ -n "$timings" ] || bad "no per-frame timing lines"
echo "$timings" | sed 's/^/   /'
nt="$(echo "$timings" | grep -c 'turbo timing')"
[ "$nt" -ge 3 ] || bad "fewer than three per-frame timing lines (start, middle, end)"
total="$(grep -oE 'turbo total frames=[0-9]+ ms=[0-9.]+ ms_per_frame=[0-9.]+' "$OUT/a.log" | head -1)"
[ -n "$total" ] && echo "   $total" || bad "no total timing line"
echo "$total" | grep -q "frames=300" || bad "the run did not complete 300 frames"

# ---- 2. the boot log names Mosaic, never the old path -----------------
echo "== 2. the boot log"
boot="$(grep -oE 'boot: Mosaic modern plane[^[:cntrl:]]*' "$OUT/a.log" | head -1)"
if [ -z "$boot" ]; then
    bad "the boot log does not name the modern Mosaic plane"
else
    echo "   BOOT $boot"
fi
old_hits="$(grep -inE 'canvas|sprite overlay|pass.?through pipeline' "$OUT/a.log" | head -3)"
[ -z "$old_hits" ] || { bad "the boot log names the old renderer"; echo "$old_hits" | sed 's/^/   /'; }
# 'pass-through' may appear ONLY in the Mosaic boot line itself
pt_total="$(grep -ci 'pass-through' "$OUT/a.log" || true)"
pt_boot="$(grep -ci 'pass-through' "$OUT/b.log" || true)"
pt_in_line="$(grep -i 'boot: Mosaic modern plane' "$OUT/a.log" | grep -ci 'pass-through' || true)"
if [ "$pt_total" -ne "$pt_in_line" ]; then
    bad "'pass-through' appears outside the Mosaic boot line ($pt_total total, $pt_in_line in the line)"
else
    echo "   pass-through mentions: $pt_total (all in the Mosaic boot line)"
fi

# ---- 3. the three pictures -------------------------------------------
echo "== 3. the pictures"
nppm="$(ls -1 "$OUT/a"/turbo_f*.ppm 2>/dev/null | wc -l)"
[ "$nppm" -ge 3 ] || bad "fewer than three PPM files (found $nppm)"
first="$(ls -1 "$OUT/a"/turbo_f*.ppm 2>/dev/null | head -1)"
if [ -n "$first" ]; then
    hdr="$(head -c 20 "$first" | tr '\n' ' ')"
    echo "$hdr" | grep -q "^P6 " || bad "the pictures are not P6 PPM"
    echo "$hdr" | grep -q "512 384" || bad "the pictures are not 512x384 ($hdr)"
    nbytes="$(stat -c %s "$first" 2>/dev/null || echo 0)"
    echo "   PICTURES n=$nppm first_bytes=$nbytes differ=0"
fi
if [ "$nppm" -ge 2 ]; then
    differs=0
    set -- "$OUT"/a/turbo_f*.ppm
    firstf="$1"
    shift
    for f in "$@"; do
        if ! cmp -s "$firstf" "$f"; then differs=1; fi
    done
    [ "$differs" -eq 1 ] || bad "every picture is identical — the run draws nothing that changes"
    [ -n "$first" ] && echo "   PICTURES n=$nppm differ=$differs"
fi

# ---- 4. the frame really reads as a 3D world ---------------------------
echo "== 4. build/turbo/preview.png and the frame check"
cat > "$OUT/ppm2png.py" <<'PY'
import sys, zlib, struct
def read_ppm(p):
    d = open(p, 'rb').read()
    parts = d.split(b'\n', 3)
    w, h = map(int, parts[1].split())
    return w, h, parts[3]
def write_png(path, w, h, rgb):
    raw = b''.join(b'\x00' + rgb[y*w*3:(y+1)*w*3] for y in range(h))
    def chunk(t, data):
        c = struct.pack('>I', len(data)) + t + data
        return c + struct.pack('>I', zlib.crc32(t + data) & 0xffffffff)
    png = b'\x89PNG\r\n\x1a\n'
    png += chunk(b'IHDR', struct.pack('>IIBBBBB', w, h, 8, 2, 0, 0, 0))
    png += chunk(b'IDAT', zlib.compress(raw, 6))
    png += chunk(b'IEND', b'')
    open(path, 'wb').write(png)
def reads(p):
    w, h, rgb = read_ppm(p)
    # the HUD (a 2-px border, a speed bar, coin boxes) is drawn LAST in screen
    # space and is not part of the 3D world. The border touches the first and
    # last two pixels of EVERY row, so measuring from x=0 made this check read
    # a blank frame as a world ('frac=0.990', reproduced on the pre-change
    # runner). Measure the inner area only: the world check keeps its teeth
    # and the HUD stops deciding it.
    # The coin boxes (top) and the speed bar (bottom) are HUD too, and the
    # screen-space tail-light glow is drawn whether a row was hit or not, so
    # the measurement is the SCENE BAND: 30 px in from the top and the bottom.
    # A no-hits frame then counts only its glow rows (14 of 324 = 0.043); a
    # real frame counts the world (229 of 324 = 0.707).
    x0, x1 = 3, w - 3
    y0, y1 = 30, h - 30
    nonconst = 0
    for y in range(y0, y1):
        row = rgb[y*w*3:(y+1)*w*3]
        seg = row[x0*3:x1*3]
        if any(seg[i:i+3] != seg[0:3] for i in range(0, len(seg), 3)):
            nonconst += 1
    return w, h, nonconst, y1 - y0
cmd = sys.argv[1]
if cmd == 'png':
    w, h, rgb = read_ppm(sys.argv[2])
    write_png(sys.argv[3], w, h, rgb)
    print(f"PNG {w}x{h}")
else:
    w, h, nc, nd = reads(sys.argv[2])
    print(f"READS {w}x{h} rows_nonconst={nc} of={nd} frac={nc/nd:.3f}")
PY
mkdir -p "$ROOT/build/turbo"
# THE PREVIEW is the LAST frame, not the first: frame 0 is the low camera behind
# the car (road + car + HUD), while frame 299 also carries two trees, a sphere
# and the far road, so it is the frame that shows the most at once. It still
# has no traffic car and no ramp (see STATE.md 3c-2).
python3 "$OUT/ppm2png.py" png "$OUT/a/turbo_f0299.ppm" "$ROOT/build/turbo/preview.png" > "$OUT/png.log" 2>&1
png_rc=$?
grep -oE 'PNG [0-9]+x[0-9]+' "$OUT/png.log" | sed 's/^/   /'
[ "$png_rc" -eq 0 ] || bad "build/turbo/preview.png was not written"
for ff in 0000 0150 0299; do
    [ -s "$OUT/a/turbo_f$ff.ppm" ] || bad "frame $ff was not written"
    python3 "$OUT/ppm2png.py" png "$OUT/a/turbo_f$ff.ppm" "$ROOT/build/turbo/f$ff.png" > /dev/null 2>&1
    [ -s "$ROOT/build/turbo/f$ff.png" ] || bad "build/turbo/f$ff.png was not written"
done
echo "   FRAMES build/turbo/f0000.png f0150.png f0299.png"
[ -s "$ROOT/build/turbo/preview.png" ] || bad "build/turbo/preview.png is empty"
reads="$(python3 "$OUT/ppm2png.py" reads "$OUT/a/turbo_f0000.ppm" 2>/dev/null)"
[ -n "$reads" ] && echo "   real frame: $reads" || bad "no frame read line"
frac="$(echo "$reads" | grep -oE 'frac=[0-9.]+' | cut -d= -f2)"
awk -v f="${frac:-0}" 'BEGIN { exit (f + 0 > 0.6) ? 0 : 1 }' || bad "the frame does not read as a 3D world (only $frac of rows vary)"

# NON-VACUOUS: the same check must FAIL on a frame with no hits
run_boot_corrupt() {
    ( cd "$ROOT" && "$RUNNER" "$CART" --boot mosaic --frames 3 --seed 7 --corrupt-no-hits \
        --ppm-dir "$1" ) > "$2" 2>&1
}
run_boot_corrupt "$OUT/corrupt" "$OUT/corrupt.log"
crc=$?
cfrac="$(python3 "$OUT/ppm2png.py" reads "$OUT/corrupt/turbo_f0000.ppm" 2>/dev/null | grep -oE 'frac=[0-9.]+' | cut -d= -f2)"
if [ "$crc" -ne 0 ]; then
    bad "the corrupt run failed for the wrong reason (exit $crc)"
elif [ -z "$cfrac" ]; then
    bad "the corrupt run wrote no frame"
elif awk -v f="$cfrac" 'BEGIN { exit (f + 0 > 0.05) ? 1 : 0 }'; then
    echo "   CORRUPT no-hits frame is blank (frac=$cfrac) — the check has teeth"
else
    bad "the no-hits corruption still reads as a world (frac=$cfrac) — the frame check is vacuous"
fi

# ---- 2j. R1b: the per-row screen box cull ------------------------------
# The paint loop now skips a row whose projected bound cannot cover an 8-pixel
# lane group. The identity arm is the SAME renderer with --no-cull (every row
# kept); the pictures must be equal byte for byte, in both shadow states. The
# teeth halve every box, so rows that can paint a pixel are skipped and the
# pictures MUST move — a comparison that cannot see a lost row proves nothing.
echo "== 2j. R1b: the row cull is pixel-identical, and its teeth are live"
cat > "$OUT/ppmdiff.py" <<'PY'
import sys
a = open(sys.argv[1], 'rb').read()
b = open(sys.argv[2], 'rb').read()
if len(a) != len(b):
    print("DIFF px=length bytes=%d" % abs(len(a) - len(b)))
    sys.exit(0)
n = 0
for i in range(0, len(a), 3):
    if a[i:i+3] != b[i:i+3]:
        n += 1
by = sum(1 for i in range(len(a)) if a[i] != b[i])
print("DIFF px=%d bytes=%d of=%d" % (n, by, len(a)))
PY
cull_run() { # dir, log, flags...
    local d="$1" lg="$2"
    shift 2
    mkdir -p "$d"
    ( cd "$ROOT" && "$RUNNER" "$CART" --boot mosaic --frames 300 --seed 7 --ppm-dir "$d" "$@" ) > "$lg" 2>&1
}
for cfg in off on; do
    flags=""
    [ "$cfg" = "on" ] && flags="--shadows"
    # shellcheck disable=SC2086
    cull_run "$OUT/cull_${cfg}_on" "$OUT/cull_${cfg}_on.log" $flags
    rc_on=$?
    # shellcheck disable=SC2086
    cull_run "$OUT/cull_${cfg}_off" "$OUT/cull_${cfg}_off.log" $flags --no-cull
    rc_off=$?
    [ "$rc_on" -eq 0 ] || bad "the culled $cfg run failed (exit $rc_on)"
    [ "$rc_off" -eq 0 ] || bad "the --no-cull $cfg run failed (exit $rc_off)"
    moved=0
    for ff in 0000 0150 0299; do
        line="$(python3 "$OUT/ppmdiff.py" "$OUT/cull_${cfg}_on/turbo_f$ff.ppm" "$OUT/cull_${cfg}_off/turbo_f$ff.ppm" 2>/dev/null)"
        n="$(echo "$line" | grep -oE 'px=[0-9]+' | cut -d= -f2)"
        if [ "${n:-length}" != "0" ]; then
            bad "E_CULL_PIXELS shadows=$cfg frame $ff: the cull moved ${n:-?} pixels against --no-cull ($line)"
            moved=$((moved + 1))
        fi
    done
    [ "$moved" -eq 0 ] && echo "   IDENTITY shadows=$cfg: 3 of 3 frames, 0 differing pixels against --no-cull"
done
cull_run "$OUT/cull_bad" "$OUT/cull_bad.log" --corrupt-cull
rc_bad=$?
if ! grep -q "CORRUPT cull" "$OUT/cull_bad.log"; then
    bad "the corrupt cull run did not assert its own sabotage line"
fi
bad_px=0
for ff in 0000 0150 0299; do
    line="$(python3 "$OUT/ppmdiff.py" "$OUT/cull_bad/turbo_f$ff.ppm" "$OUT/cull_off_off/turbo_f$ff.ppm" 2>/dev/null)"
    n="$(echo "$line" | grep -oE 'px=[0-9]+' | cut -d= -f2)"
    bad_px=$((bad_px + ${n:-0}))
done
if [ "$rc_bad" -ne 0 ]; then
    bad "the corrupt cull run failed for the wrong reason (exit $rc_bad)"
elif [ "$bad_px" -eq 0 ]; then
    bad "E_CULL_TEETH: halving every row box moved 0 pixels — the identity arm above is vacuous"
else
    echo "   CORRUPT halved boxes move $bad_px pixels over 3 frames — a wrongly skipped row is visible to this check"
fi

# ---- 2k. R4: the per-group row buckets ---------------------------------
# The group loop no longer walks all 736 rows: the frame builds, once, the list
# of rows each group can reach, and the group walks only that list. The bucket
# is a SUPERSET (the exact screen-box test still runs on every entry), so the
# picture cannot move — and the teeth prove the bucket is load-bearing: with
# --corrupt-bucket every rect loses one group on each side, the boxes stay
# exact, and rows that CAN paint are missing from the bucket. The pictures must
# move, or the identity arm above proves nothing about this cut.
echo "== 2k. R4: the group buckets are pixel-identical, and their teeth are live"
cull_run "$OUT/bucket_bad" "$OUT/bucket_bad.log" --corrupt-bucket
rc_bkt=$?
if ! grep -q "CORRUPT bucket" "$OUT/bucket_bad.log"; then
    bad "the corrupt bucket run did not assert its own sabotage line"
fi
bkt_px=0
for ff in 0000 0150 0299; do
    line="$(python3 "$OUT/ppmdiff.py" "$OUT/bucket_bad/turbo_f$ff.ppm" "$OUT/cull_off_off/turbo_f$ff.ppm" 2>/dev/null)"
    n="$(echo "$line" | grep -oE 'px=[0-9]+' | cut -d= -f2)"
    bkt_px=$((bkt_px + ${n:-0}))
done
if [ "$rc_bkt" -ne 0 ]; then
    bad "the corrupt bucket run failed for the wrong reason (exit $rc_bkt)"
elif [ "$bkt_px" -eq 0 ]; then
    bad "E_BUCKET_TEETH: shrinking every group rect moved 0 pixels — the bucket is not load-bearing"
else
    echo "   CORRUPT bucket rects move $bkt_px pixels over 3 frames — a row missing from a bucket is visible to this check"
fi

# ---- 2l. R5: the box arm's identity-rotor fast path ---------------------
# Every box row turbo_rush writes carries the identity rotor, so the arm can
# skip the nine-entry matrix. The count comes from the renderer itself, on real
# frame data: the fast path must carry every box call, and NOT ONE may fall
# back to the general path (if it did, the fast path would be idle and the win
# would be a story).
echo "== 2l. R5: every box call takes the identity-rotor path"
( cd "$ROOT" && "$RUNNER" "$CART" --boot mosaic --frames 60 --seed 7 --bench-render ) > "$OUT/boxpaths.log" 2>&1
bp_rc=$?
bp_line="$(grep -o 'box paths ident_rotor=[0-9]* general=[0-9]*' "$OUT/boxpaths.log" | head -1)"
bp_ident="$(echo "$bp_line" | grep -oE 'ident_rotor=[0-9]+' | cut -d= -f2)"
bp_gen="$(echo "$bp_line" | grep -oE 'general=[0-9]+' | cut -d= -f2)"
if [ "$bp_rc" -ne 0 ]; then
    bad "the box-path run failed (exit $bp_rc)"
elif [ -z "$bp_line" ]; then
    bad "E_BOX_PATHS: the run printed no box-path count"
elif [ "${bp_gen:-x}" != "0" ]; then
    bad "E_BOX_PATHS: ${bp_gen:-?} box calls fell back to the general rotor path on real frame data"
elif [ "${bp_ident:-0}" -lt 1000 ]; then
    bad "E_BOX_PATHS: only ${bp_ident:-0} identity-rotor box calls — the fast path proves nothing"
else
    echo "   BOX PATHS: $bp_ident box calls on the identity path, $bp_gen on the general path"
fi

# ---- 2m. R5: both cuts are load-bearing -------------------------------
# The rotor teeth write a REAL 0.5 rad rotor into every box row and clear the
# identity bit: the general path must run and the picture must move (if the
# general path had been deleted, the boxes would draw unrotated and this would
# see nothing). The bloom teeth drop half the bloom points from the tile lists:
# their glow must vanish. Each run must first ASSERT its own sabotage line.
echo "== 2m. R5: the rotor general path and the bloom tiles are both live"
for t in rotor bloom; do
    if [ "$t" = "rotor" ]; then fl=--corrupt-ident-rotor; pat="CORRUPT ident rotor"; else fl=--corrupt-bloom-tiles; pat="CORRUPT bloom tiles"; fi
    cull_run "$OUT/r5_${t}_bad" "$OUT/r5_${t}_bad.log" $fl
    rc_t=$?
    if ! grep -q "$pat" "$OUT/r5_${t}_bad.log"; then
        bad "the $t teeth run did not assert its own sabotage line"
    fi
    t_px=0
    for ff in 0000 0150 0299; do
        line="$(python3 "$OUT/ppmdiff.py" "$OUT/r5_${t}_bad/turbo_f$ff.ppm" "$OUT/cull_off_off/turbo_f$ff.ppm" 2>/dev/null)"
        n="$(echo "$line" | grep -oE 'px=[0-9]+' | cut -d= -f2)"
        t_px=$((t_px + ${n:-0}))
    done
    if [ "$rc_t" -ne 0 ]; then
        bad "the $t teeth run failed for the wrong reason (exit $rc_t)"
    elif [ "$t_px" -eq 0 ]; then
        bad "E_R5_TEETH: the $t corruption moved 0 pixels — that cut proves nothing"
    else
        echo "   CORRUPT $t moves $t_px pixels over 3 frames — that cut is load-bearing"
    fi
done

# ---- 2n. R7: the ground blob's grid -------------------------------------
# The blob walk tested every body for every ground pixel. The renderer now
# counts the candidates it really tests, and the count must be a small fraction
# of the body count — a grid that pruned nothing would be a story, not a cut.
# The teeth shrink every footprint by one cell each side and must move pixels.
echo "== 2n. R7: the blob grid prunes, and its teeth are live"
( cd "$ROOT" && "$RUNNER" "$CART" --boot mosaic --frames 60 --seed 7 --bench-render ) > "$OUT/blobgrid.log" 2>&1
bg_rc=$?
bg_line="$(grep -o 'bodies=[0-9.]* ground_px=[0-9]* candidates=[0-9]* per_px=[0-9.]*' "$OUT/blobgrid.log" | head -1)"
bg_bodies="$(echo "$bg_line" | grep -oE 'bodies=[0-9.]+' | cut -d= -f2)"
bg_per="$(echo "$bg_line" | grep -oE 'per_px=[0-9.]+' | cut -d= -f2)"
if [ "$bg_rc" -ne 0 ]; then
    bad "the blob-grid count run failed (exit $bg_rc)"
elif [ -z "$bg_line" ]; then
    bad "E_BLOB_GRID: the run printed no candidate count"
else
    bg_pruned="$(python3 -c "b=$bg_bodies; p=$bg_per; print(1 if (p > 0 and p < b * 0.5) else 0)" 2>/dev/null)"
    if [ "${bg_pruned:-0}" != "1" ]; then
        bad "E_BLOB_GRID: per-pixel candidates $bg_per against $bg_bodies bodies — the grid prunes less than half"
    else
        echo "   BLOB GRID: $bg_per candidates a ground pixel against $bg_bodies bodies before the grid"
    fi
fi
cull_run "$OUT/r7_blob_bad" "$OUT/r7_blob_bad.log" --corrupt-blob-grid
rc_bg=$?
if ! grep -q "CORRUPT blob grid" "$OUT/r7_blob_bad.log"; then
    bad "the blob-grid teeth run did not assert its own sabotage line"
fi
bg_px=0
for ff in 0000 0150 0299; do
    line="$(python3 "$OUT/ppmdiff.py" "$OUT/r7_blob_bad/turbo_f$ff.ppm" "$OUT/cull_off_off/turbo_f$ff.ppm" 2>/dev/null)"
    n="$(echo "$line" | grep -oE 'px=[0-9]+' | cut -d= -f2)"
    bg_px=$((bg_px + ${n:-0}))
done
if [ "$rc_bg" -ne 0 ]; then
    bad "the blob-grid teeth run failed for the wrong reason (exit $rc_bg)"
elif [ "$bg_px" -eq 0 ]; then
    bad "E_BLOB_TEETH: shrinking every blob footprint moved 0 pixels — the grid proves nothing"
else
    echo "   CORRUPT blob grid moves $bg_px pixels over 3 frames — the grid is load-bearing"
fi

# ---- 2o. R8: the exact box screen box ---------------------------------
# A box row's screen box is now the box's own eight corners, not its
# circumsphere (a 400 x 60 road slab has a 202-unit sphere, so it was tested in
# every group). The kernel calls per group must fall well below the 26.7 the
# sphere bound gave, and the teeth (half extents, boxes exact) must move pixels.
echo "== 2o. R8: the exact box screen box prunes, and its teeth are live"
( cd "$ROOT" && "$RUNNER" "$CART" --boot mosaic --frames 300 --seed 7 --bench-render ) > "$OUT/exactbox.log" 2>&1
eb_rc=$?
eb_kpg="$(grep -o 'kernels_per_group=[0-9.]*' "$OUT/exactbox.log" | head -1 | cut -d= -f2)"
if [ "$eb_rc" -ne 0 ]; then
    bad "the exact-box count run failed (exit $eb_rc)"
elif [ -z "$eb_kpg" ]; then
    bad "E_EXACT_BOX: the run printed no kernels_per_group"
else
    eb_ok="$(python3 -c "print(1 if float('$eb_kpg') < 12.0 else 0)" 2>/dev/null)"
    if [ "${eb_ok:-0}" != "1" ]; then
        bad "E_EXACT_BOX: $eb_kpg kernel calls a group — the corner box prunes too little"
    else
        echo "   EXACT BOX: $eb_kpg kernel calls a group (the sphere bound gave 26.7)"
    fi
fi
cull_run "$OUT/r8_box_bad" "$OUT/r8_box_bad.log" --corrupt-exact-box
rc_eb=$?
if ! grep -q "CORRUPT exact box" "$OUT/r8_box_bad.log"; then
    bad "the exact-box teeth run did not assert its own sabotage line"
fi
eb_px=0
for ff in 0000 0150 0299; do
    line="$(python3 "$OUT/ppmdiff.py" "$OUT/r8_box_bad/turbo_f$ff.ppm" "$OUT/cull_off_off/turbo_f$ff.ppm" 2>/dev/null)"
    n="$(echo "$line" | grep -oE 'px=[0-9]+' | cut -d= -f2)"
    eb_px=$((eb_px + ${n:-0}))
done
if [ "$rc_eb" -ne 0 ]; then
    bad "the exact-box teeth run failed for the wrong reason (exit $rc_eb)"
elif [ "$eb_px" -eq 0 ]; then
    bad "E_EXACT_BOX_TEETH: halving every box screen box moved 0 pixels — the cut proves nothing"
else
    echo "   CORRUPT exact box moves $eb_px pixels over 3 frames — the cut is load-bearing"
fi


# 2p (R10): the stable-quadratic probe. Both root forms on the frame's real
# rows and rays. The data DOES separate them (differ > 0), so this is a gate:
# the expected counts are recorded, and a sabotage that forces the two forms
# equal collapses differ to zero — the same check must reject that output.
echo "== 2p. R10: the stable root form separates from the naive one on real rows"
mkdir -p "$OUT/quad"
qout="$OUT/quad/off.log"
qon="$OUT/quad/on.log"
( cd "$ROOT" && "$RUNNER" "$CART" --boot mosaic --frames 300 --seed 7 --probe-quad --ppm-dir "$OUT/quad" ) > "$qout" 2>&1
qrc=$?
( cd "$ROOT" && "$RUNNER" "$CART" --boot mosaic --frames 300 --seed 7 --probe-quad --shadows --ppm-dir "$OUT/quad" ) > "$qon" 2>&1
if [ "$qrc" -ne 0 ]; then
    bad "the quad probe run failed (exit $qrc)"
else
    python3 - "$qout" "$qon" <<'PYEOF'
import re, sys
# (frame, arm) -> (differ, maxulp) recorded from the probe on seed 7, frames 0/150/299
EXP = {("0","sphere"):(2046,1),("150","sphere"):(1012,2),("299","sphere"):(1169,2),
       ("0","capsule"):(26077,3),("150","capsule"):(6723,3),("299","capsule"):(7818,3)}
def load(p):
    d={}
    for line in open(p):
        if not line.startswith("QUAD "): continue
        f=re.search(r"f=(\d+)",line).group(1)
        arm="sphere" if "sphere_rows=" in line else "capsule"
        kv=dict(re.findall(r"(\w+)=(\d+)",line))
        d[(f,arm)]=(int(kv["differ"]),int(kv["maxulp"]),int(kv["pairs"]),int(kv["roots"]),int(kv["lastbit"]))
    return d
bad=0
for p,label in ((sys.argv[1],"off"),(sys.argv[2],"on")):
    d=load(p)
    if len(d)!=6: print("bad: %s has %d QUAD lines (want 6)"%(label,len(d))); bad=1; continue
    for k,(want_d,want_u) in EXP.items():
        got=d.get(k)
        if got is None: print("bad: %s missing %s"%(label,k)); bad=1; continue
        differ,maxulp,pairs,roots,lastbit=got
        if differ!=want_d or maxulp!=want_u or roots!=2*pairs or lastbit>differ or maxulp<1:
            print("bad: %s %s differ=%d maxulp=%d (want differ=%d maxulp=%d)"%(label,k,differ,maxulp,want_d,want_u)); bad=1
print("QUADCHECK %s"%("FAIL" if bad else "PASS"))
sys.exit(1 if bad else 0)
PYEOF
    if [ $? -ne 0 ]; then
        bad "E_QUAD: the quad probe counts moved from the recorded stable-vs-naive table"
    else
        echo "   QUAD: stable vs naive differ on real rows: sphere 2046/14484 f0, 1012/6144 f150, 1169/6534 f299 (max 1-2 ulp); capsule 26077/133542, 6723/37040, 7818/40304 (max 3 ulp); identical shadows on"
    fi
fi
# teeth: forcing the two forms equal must make the check fail
qt="$OUT/quad/same.log"
( cd "$ROOT" && "$RUNNER" "$CART" --boot mosaic --frames 300 --seed 7 --probe-quad-same --ppm-dir "$OUT/quad" ) > "$qt" 2>&1
if grep -q '^QUAD ' "$qt"; then
    nd="$(grep -c 'differ=0 ' "$qt")"
    if [ "$nd" -ne 6 ]; then
        bad "E_QUAD_TEETH: the forced-equal probe did not collapse differ to 0 on 6 lines (got $nd)"
    else
        echo "   CORRUPT quad-same: differ collapses to 0 on all 6 lines — the leg's recorded counts reject it (teeth live)"
    fi
else
    bad "E_QUAD_TEETH: the forced-equal probe printed no QUAD lines"
fi

echo
if [ "$fail" -eq 0 ]; then
echo "PASS: turbo_rush renders in 3D through the modern plane (baseline hash, no discs, real frame, HUD glyphs at a named place and colour, corruption caught)"
else
    echo "FAIL: turbo_rush Mosaic boot gate"
fi
exit "$fail"
