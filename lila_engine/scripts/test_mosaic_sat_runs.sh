#!/usr/bin/env bash
# scripts/test_mosaic_sat_runs.sh — Mosaic slice 4 gate: SAT + 8-lane shading.
#
# Proves, in one run:
#   0. NON-VACUOUS FIRST: a corner read with the wrong sign, a table built
#      with a skipped column, a V8 lane reading its neighbour, and an rsqrt
#      step removed must each be DETECTED (the probe exits 3). A clean exit
#      there means the gate would be vacuous, and it stops.
#   1. SAT: a power-of-two and a non-power-of-two table, their memory cost,
#      100,000 random rectangles against the f64 brute force, the edge laws
#      (zero area, full texture, clamped), and the 512x512 build/query cost
#   2. V8 shading: 300,000+ pixels bit-identical to the scalar law, the
#      shaded-colour error in output LSBs against the f64 reference for both
#      paths, and a partial run at the edge
#   3. rsqrt: the measured error of the cheap and refined variants against
#      the bounds declared in the [[fast_math]] spec rows
#
#   LILA_GATE_TMP=/path/you/own scripts/test_mosaic_sat_runs.sh
set -u

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT" || exit 2
ZIG="${ZIG:-$HOME/.local/zig/zig}"
OUT="${LILA_GATE_TMP:-/tmp/lila_mosaic_sat}"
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
corrupt sat_sign probe_sat_bad.zig 'CORRUPT sat sign [^[:cntrl:]]*'
corrupt sat_column probe_sat_bad.zig 'CORRUPT sat column [^[:cntrl:]]*'
corrupt v8_lane probe_v8_bad.zig 'CORRUPT v8 [^[:cntrl:]]*'
corrupt rsqrt probe_rsqrt_bad.zig 'CORRUPT rsqrt [^[:cntrl:]]*'

# ---- 1. SAT ------------------------------------------------------------
echo "== 1. summed-area table"
# ReleaseFast: the build/query timings below are a cost claim, so they must
# not be a debug-build number
( cd runtime && "$ZIG" test -OReleaseFast src/test_sat.zig -lc ) > "$OUT/sat.log" 2>&1
rc=$?
[ "$rc" -eq 0 ] || { bad "SAT suite failed (see $OUT/sat.log)"; tail -4 "$OUT/sat.log" | sed 's/^/   /'; }
grep -oE "SAT size=[0-9x]+ bytes=[0-9]+ pow2=[01]" "$OUT/sat.log" | sed 's/^/   /'
grep -oE "SAT worst_abs=[^[:cntrl:]]*" "$OUT/sat.log" | head -1 | sed 's/^/   /'
grep -oE "SAT edges [^[:cntrl:]]*" "$OUT/sat.log" | head -1 | sed 's/^/   /'
grep -oE "SAT build512_ms=[0-9.]+" "$OUT/sat.log" | head -1 | sed 's/^/   /'
grep -oE "SAT query512_sat_ms=[^[:cntrl:]]*" "$OUT/sat.log" | head -1 | sed 's/^/   /'
grep -q "SAT worst_abs=" "$OUT/sat.log" || bad "no SAT query line"
grep -q "SAT edges zero=1 full=1 clamped=1" "$OUT/sat.log" || bad "the SAT edge laws failed"
grep -q "SAT build512_ms=" "$OUT/sat.log" || bad "no SAT build timing"

# ---- 2. the eight-lane shading ---------------------------------------
echo "== 2. shadeRunV8 vs the scalar law"
( cd runtime && "$ZIG" test src/test_shade_v8.zig ) > "$OUT/v8.log" 2>&1
rc=$?
[ "$rc" -eq 0 ] || { bad "V8 suite failed (see $OUT/v8.log)"; tail -4 "$OUT/v8.log" | sed 's/^/   /'; }
match="$(grep -oE 'V8 match diffs=[0-9]+ px=[0-9]+' "$OUT/v8.log" | head -1)"
[ -n "$match" ] && echo "   $match" || bad "no V8 match line"
echo "$match" | grep -q "diffs=0" || bad "the V8 path differs from the scalar path"
lsb="$(grep -oE 'V8 lsb [^[:cntrl:]]*' "$OUT/v8.log" | head -1)"
[ -n "$lsb" ] && echo "   $lsb" || bad "no V8 LSB line"
v8_lsb="$(echo "$lsb" | grep -oE 'v8=[0-9.]+' | cut -d= -f2)"
sc_lsb="$(echo "$lsb" | grep -oE 'scalar=[0-9.]+' | cut -d= -f2)"
[ -n "$v8_lsb" ] && awk -v v="$v8_lsb" 'BEGIN { exit (v + 0 > 0.5) ? 1 : 0 }' || bad "V8 shading above 0.5 LSB"
[ -n "$sc_lsb" ] && awk -v v="$sc_lsb" 'BEGIN { exit (v + 0 > 0.5) ? 1 : 0 }' || bad "scalar shading above 0.5 LSB"
partial="$(grep -oE 'V8 partial [^[:cntrl:]]*' "$OUT/v8.log" | head -1)"
[ -n "$partial" ] && echo "   $partial" || bad "no partial-run line"
echo "$partial" | grep -q "ok=1" || bad "the partial run differs from the scalar path"

# ---- 3. rsqrt against its own [[fast_math]] rows ----------------------
echo "== 3. rsqrt against the spec bounds"
( cd runtime && "$ZIG" test src/test_rsqrt.zig ) > "$OUT/rsqrt.log" 2>&1
rc=$?
[ "$rc" -eq 0 ] || bad "rsqrt suite failed (see $OUT/rsqrt.log)"
grep -oE "RSQRT (cheap|refined) [^[:cntrl:]]*" "$OUT/rsqrt.log" | sed 's/^/   /'
for variant in rsqrt_cheap rsqrt_refined; do
    tag="cheap"
    [ "$variant" = "rsqrt_refined" ] && tag="refined"
    ppb="$(grep -A1 "fast_math $variant" runtime/src/gen_spec_registry.zig | grep -oE 'max_rel_err_ppb = [0-9]+' | grep -oE '[0-9]+' | head -1)"
    [ -n "$ppb" ] || { bad "no [[fast_math]] row for $variant — the bound would be a default, not the spec's"; continue; }
    got="$(grep -oE "RSQRT $tag worst_rel=[0-9.e+-]+" "$OUT/rsqrt.log" | head -1 | cut -d= -f2)"
    [ -n "$got" ] || { bad "no $tag rsqrt measurement"; continue; }
    awk -v g="$got" -v b="$ppb" 'BEGIN { exit (g * 1e9 > b + 0) ? 1 : 0 }' \
        || bad "rsqrt $tag $got exceeds the spec row bound $ppb ppb"
    echo "   $variant: measured $got, spec bound $ppb ppb"
done

echo
if [ "$fail" -eq 0 ]; then
    echo "PASS: mosaic SAT + V8 shading (corruption caught, SAT, V8, rsqrt bounds)"
else
    echo "FAIL: mosaic SAT/runs gate"
fi
exit "$fail"
