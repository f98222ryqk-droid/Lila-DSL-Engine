#!/usr/bin/env bash
# scripts/test_mosaic_culling.sh — Mosaic slice 3 gate: cheap and honest culling.
#
# Proves, in one run:
#   0. NON-VACUOUS FIRST: each of the five legs has a deliberate corruption
#      that must be DETECTED (the probe exits 3). A clean exit there means
#      the gate would be vacuous, and it stops.
#   1. rsqrt: one estimate + a fixed number of fma steps; worst relative
#      error over 300,000 inputs spread over 1e-6..1e6, cheap and refined
#   2. tangent width bound: worst error in ULPs against an f64 reference
#      (the 0.5 LSB rule), plus the grazing and frustum-corner cases
#   3. row/column clamp vs visiting every tile: same tile list on 10,000
#      random ranges over and beyond the grid; tiles visited printed for both
#   4. clipless homogeneous edges: a line with one end behind the camera
#      draws NOTHING; 1,000 random normal lines match the clip-first path
#   5. dirty tiles: a static frame gives the same picture on and off, and the
#      dirty path visits fewer tiles (both counts printed)
#
#   LILA_GATE_TMP=/path/you/own scripts/test_mosaic_culling.sh
set -u

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT" || exit 2
ZIG="${ZIG:-$HOME/.local/zig/zig}"
OUT="${LILA_GATE_TMP:-/tmp/lila_mosaic_culling}"
mkdir -p "$OUT" || exit 2

fail=0
bad() { echo "FAIL: $*"; fail=1; }

[ -x "$ZIG" ] || { echo "error: no zig at $ZIG" >&2; exit 2; }

# ---- 0. corruption first ----------------------------------------------
echo "== 0. corruption: every leg's sabotage must be caught"
corrupt() { # name, file, marker
    local name="$1" file="$2" marker="$3"
    ( cd runtime && "$ZIG" run "src/$file" ) > "$OUT/corrupt_$name.log" 2>&1
    local rc=$?
    local line
    line="$(grep -oE "$marker" "$OUT/corrupt_$name.log" | head -1)"
    [ -n "$line" ] || { bad "corruption ($name) printed nothing"; return; }
    if [ "$rc" -eq 0 ]; then
        bad "corruption ($name) was NOT detected — the leg would be vacuous"
    else
        echo "   $line (exit $rc)"
    fi
}
corrupt rsqrt probe_rsqrt_bad.zig 'CORRUPT rsqrt [^[:cntrl:]]*'
corrupt tangent probe_culling_bad.zig 'CORRUPT tangent [^[:cntrl:]]*'
corrupt clamp probe_culling_bad.zig 'CORRUPT clamp [^[:cntrl:]]*'
corrupt dirty probe_culling_bad.zig 'CORRUPT dirty [^[:cntrl:]]*'
corrupt line probe_line_bad.zig 'CORRUPT line [^[:cntrl:]]*'

# ---- 1. rsqrt ---------------------------------------------------------
echo "== 1. rsqrt: estimate + fixed fma steps"
( cd runtime && "$ZIG" test src/test_rsqrt.zig ) > "$OUT/rsqrt.log" 2>&1
rc=$?
cheap="$(grep -oE 'RSQRT cheap [^[:cntrl:]]*' "$OUT/rsqrt.log" | head -1)"
refined="$(grep -oE 'RSQRT refined [^[:cntrl:]]*' "$OUT/rsqrt.log" | head -1)"
[ -n "$cheap" ] && echo "   $cheap" || bad "no cheap rsqrt line"
[ -n "$refined" ] && echo "   $refined" || bad "no refined rsqrt line"
[ "$rc" -eq 0 ] || bad "rsqrt suite failed (see $OUT/rsqrt.log)"

# ---- 2-5. culling + edges --------------------------------------------
echo "== 2. tangent width bound (0.5 LSB rule)"
( cd runtime && "$ZIG" test src/test_culling.zig ) > "$OUT/culling.log" 2>&1
rc=$?
[ "$rc" -eq 0 ] || bad "culling suite failed (see $OUT/culling.log)"
width="$(grep -oE 'WIDTH max_ulp=[0-9.]+' "$OUT/culling.log" | head -1)"
[ -n "$width" ] && echo "   $width cases=300000 bound=0.5" || bad "no width line"
edge="$(grep -oE 'WIDTH grazing=[^[:cntrl:]]*' "$OUT/culling.log" | head -1)"
[ -n "$edge" ] && echo "   $edge"
v="$(echo "$width" | cut -d= -f2)"
[ -n "$v" ] && awk -v v="$v" 'BEGIN { exit (v + 0 > 0.5) ? 1 : 0 }' \
    || bad "tangent width error above 0.5 LSB"

echo "== 3. row/column clamp vs walking every tile"
clamp="$(grep -oE 'CLAMP [^[:cntrl:]]*' "$OUT/culling.log" | head -1)"
[ -n "$clamp" ] && echo "   $clamp" || bad "no clamp line"
echo "$clamp" | grep -q "diffs=0" || bad "the clamped range and the walk disagree"

echo "== 4. clipless homogeneous edges"
( cd runtime && "$ZIG" test src/test_line_edge.zig ) > "$OUT/line.log" 2>&1
rc=$?
[ "$rc" -eq 0 ] || bad "line suite failed (see $OUT/line.log)"
behind="$(grep -oE 'LINE behind [^[:cntrl:]]*' "$OUT/line.log" | head -1)"
[ -n "$behind" ] && echo "   $behind" || bad "no behind-camera line"
echo "$behind" | grep -q "drawn=0" || bad "a line that crosses the camera plane drew pixels"
normal="$(grep -oE 'LINE normal [^[:cntrl:]]*' "$OUT/line.log" | head -1)"
[ -n "$normal" ] && echo "   $normal" || bad "no normal-line comparison"
echo "$normal" | grep -q "diffs=0" || bad "the clipless path and the clip-first path differ on normal lines"

echo "== 5. dirty tiles"
dirty="$(grep -oE 'DIRTY [^[:cntrl:]]*' "$OUT/culling.log" | head -1)"
[ -n "$dirty" ] && echo "   $dirty" || bad "no dirty-tile line"
echo "$dirty" | grep -q "static_match=1" || bad "the dirty path changed a static picture"
all="$(echo "$dirty" | grep -oE 'tiles_all=[0-9]+' | cut -d= -f2)"
pit="$(echo "$dirty" | grep -oE 'tiles_dirty=[0-9]+' | cut -d= -f2)"
if [ -n "$all" ] && [ -n "$pit" ]; then
    [ "$pit" -lt "$all" ] || bad "the dirty path visited no fewer tiles ($pit vs $all)"
else
    bad "no dirty tile counts"
fi

echo
if [ "$fail" -eq 0 ]; then
    echo "PASS: mosaic culling (corruption caught, rsqrt, tangent width, clamp, edges, dirty tiles)"
else
    echo "FAIL: mosaic culling gate"
fi
exit "$fail"
