#!/usr/bin/env bash
# scripts/test_mosaic_rotors_meshlets.sh — Mosaic slice 2 gate.
#
# Proves, in one run:
#   0. NON-VACUOUS FIRST: one flipped octahedral normal byte and one flipped
#      rotor sign must each be DETECTED — the probe exits non-zero. A clean
#      exit here means the gate is vacuous, and it stops.
#   1. the rotor oracle: 2,000 random rotations, rotor vs an independent f64
#      Rodrigues matrix, inside 1e-6; the matrix expansion inside 1e-6
#   2. norm drift over 10,000 compositions (reported, bound 1e-6)
#   3. the octahedral normal: worst angular error over 100,000 normals, the
#      spec bound 0.4 deg read from the generated registry; unit after
#      renormalisation inside 1e-6. The measured number is printed either
#      way; the bound is NEVER loosened.
#   4. the 10-byte meshlet row: @sizeOf == 10, the layout fields, a >=1,000
#      meshlet stream whose round trip keeps every id and every bound, and
#      zero overlaps between neighbours
#   5. end to end: a draw that uses a rotor and octahedral normals through
#      the engine's own mesh path (runtime/src/draw_rotor_octa.zig)
#
#   LILA_GATE_TMP=/path/you/own scripts/test_mosaic_rotors_meshlets.sh
set -u

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT" || exit 2
ZIG="${ZIG:-$HOME/.local/zig/zig}"
OUT="${LILA_GATE_TMP:-/tmp/lila_mosaic_rotors}"
mkdir -p "$OUT" || exit 2

fail=0
bad() { echo "FAIL: $*"; fail=1; }

[ -x "$ZIG" ] || { echo "error: no zig at $ZIG" >&2; exit 2; }

# ---- 0. corruption first ----------------------------------------------
echo "== 0. corruption: a flipped normal byte and a flipped rotor sign must be caught"
for mode in normal rotor; do
    ( cd runtime && "$ZIG" run "src/mosaic_corrupt_$mode.zig" ) > "$OUT/corrupt_$mode.log" 2>&1
    rc=$?
    line="$(grep -oE 'CORRUPT [a-z]+ .*' "$OUT/corrupt_$mode.log" | head -1)"
    [ -n "$line" ] || { bad "corruption probe ($mode) printed nothing"; continue; }
    if [ "$rc" -eq 0 ]; then
        bad "corruption ($mode) was NOT detected — the gate would be vacuous"
    else
        echo "   $line (exit $rc)"
    fi
done

# ---- 1 + 2. rotor oracle + drift --------------------------------------
echo "== 1-2. rotor vs matrix oracle, and norm drift over 10,000 compositions"
( cd runtime && "$ZIG" test src/test_rotor.zig ) > "$OUT/rotor.log" 2>&1
rc=$?
grep -oE "ROTOR (oracle|m3) [^[:cntrl:]]*" "$OUT/rotor.log" | sed 's/^/   /'
drift="$(grep -oE 'ROTOR drift [^[:cntrl:]]*' "$OUT/rotor.log" | head -1)"
[ -n "$drift" ] || bad "no drift line"
[ -n "$drift" ] && echo "   $drift"
if [ "$rc" -ne 0 ]; then
    bad "rotor suite failed (see $OUT/rotor.log)"
    tail -5 "$OUT/rotor.log" | sed 's/^/   /'
fi
echo "$drift" | awk '{
    ok = 1
    for (i = 1; i <= NF; i++) if ($i ~ /^max_norm_err=/) {
        split($i, a, "="); if (a[2] + 0 > 1e-6) ok = 0
    }
    exit ok ? 0 : 1
}' || bad "rotor norm drift above 1e-6"

# ---- 3 + 4. octahedral normals + the 10-byte meshlet -------------------
echo "== 3-4. octahedral normal (100,000 samples) and the 10-byte meshlet stream"
( cd runtime && "$ZIG" test src/test_mosaic_octa_meshlet.zig ) > "$OUT/octa.log" 2>&1
rc=$?
octa="$(grep -oE 'OCTA worst_deg=[^[:cntrl:]]*' "$OUT/octa.log" | head -1)"
[ -n "$octa" ] || bad "no octahedral measurement line"
[ -n "$octa" ] && echo "   $octa"
grep -oE "MESH [a-z_]+=[^[:cntrl:]]*" "$OUT/octa.log" | sed 's/^/   /'

# the REQUIRED bound comes from the spec, never from this script
MAX_DEG="$(awk -F'[= ]+' '/octahedral_max_microdeg/ {print $0}' runtime/src/gen_spec_registry.zig | grep -oE '= [0-9]+' | grep -oE '[0-9]+')"
[ -n "$MAX_DEG" ] || MAX_DEG=400000
LIMIT="$(awk -v u="$MAX_DEG" 'BEGIN { printf "%.6f", u / 1000000.0 }')"
echo "   spec bound: $LIMIT deg (runtime/src/gen_spec_registry.zig)"
echo "$octa" | awk -v lim="$LIMIT" '{
    ok = 1
    for (i = 1; i <= NF; i++) {
        if ($i ~ /^worst_deg=/) { split($i, a, "="); if (a[2] + 0 > lim + 0) ok = 0 }
        if ($i ~ /^max_unit_err=/) { split($i, b, "="); if (b[2] + 0 > 1e-6) ok = 0 }
    }
    exit ok ? 0 : 1
}' || bad "octahedral worst error above the 0.4 deg spec bound (do not loosen it)"
[ "$rc" -eq 0 ] || bad "octa/meshlet suite failed (see $OUT/octa.log)"

grep -q "MESH row_bytes=10" "$OUT/octa.log" || bad "the meshlet row is not 10 bytes"
grep -q "overlaps=0" "$OUT/octa.log" || bad "meshlets overlap"
grep -q "id_ok=1" "$OUT/octa.log" || bad "the meshlet id round trip failed"
grep -q "bounds_ok=1" "$OUT/octa.log" || bad "the meshlet bounds round trip failed"

# ---- 5. a draw with a rotor and octahedral normals --------------------
echo "== 5. a draw that uses a rotor and octahedral normals, end to end"
( cd runtime && "$ZIG" run src/draw_rotor_octa.zig ) > "$OUT/draw.log" 2>&1
rc=$?
line="$(grep -oE 'ROTOR_OCTA [^[:cntrl:]]*' "$OUT/draw.log" | head -1)"
[ -n "$line" ] || bad "the rotor/octa draw probe printed nothing"
[ -n "$line" ] && echo "   $line"
[ "$rc" -eq 0 ] || bad "the rotor/octa draw probe failed (exit $rc)"
echo "$line" | grep -q "ok=1" || bad "the rotor/octa draw probe did not report ok=1"

echo
if [ "$fail" -eq 0 ]; then
    echo "PASS: mosaic rotors + meshlets (corruption caught, rotor oracle, drift, octa, 10 B meshlet, draw)"
else
    echo "FAIL: mosaic rotors/meshlets gate"
fi
exit "$fail"
