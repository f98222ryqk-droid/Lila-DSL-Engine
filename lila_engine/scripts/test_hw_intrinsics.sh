#!/usr/bin/env bash
# scripts/test_hw_intrinsics.sh — v93 slice 5 gate.
#
#   1. the float control register: FTZ and DAZ off, and the bits read back
#   2. canonF32: -0.0, a NaN payload and a normal value
#   3. fast math error against the exact path, printed per function
#   4. the bit helpers against plain arithmetic
#   5. the SIMD and scalar popcount agree (path printed)
#   6. SplitMix64 and WyRand repeat their sequence for a fixed seed
#   plus: the goldens did not move, map_print reports float mode + SIMD path
#
#   LILA_GATE_TMP=/path/you/own scripts/test_hw_intrinsics.sh
set -u

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT" || exit 2
ZIG="${ZIG:-$HOME/.local/zig/zig}"
OUT="${LILA_GATE_TMP:-/tmp/lila_hw_intrinsics}"; mkdir -p "$OUT"; export OUT

fail=0
bad() { echo "FAIL: $*"; fail=1; }

echo "== intrinsics suite"
( cd runtime && "$ZIG" test src/test_hw_intrinsics.zig -lc ) >"$OUT/suite.log" 2>&1 \
    || { bad "suite"; tail -8 "$OUT/suite.log"; }
own="$(grep -c 'test_hw_intrinsics\.test\.' "$OUT/suite.log" 2>/dev/null || echo 0)"
[ "$own" -ge 6 ] || bad "own tests $own, want 6"
grep -q 'failed' "$OUT/suite.log" && bad "suite reported a failure"
grep -E '^(fpenv|canonF32|fmath|bits|rng): ' "$OUT/suite.log" | sed 's/^/   /'
echo "   own tests: $own"

echo "== state goldens"
bash scripts/test_state_gate.sh >"$OUT/state.log" 2>&1 || bad "state gate"
grep -q 'PASS: 90 hashes' "$OUT/state.log" || bad "state hashes"
grep -q 'PASS: 9 snapshot hashes' "$OUT/state.log" || bad "snapshot hashes"
echo "   $(grep -m1 'PASS: 90 hashes' "$OUT/state.log")"
echo "   $(grep -m1 'PASS: 9 snapshot hashes' "$OUT/state.log")"

echo "== map_print"
( cd runtime && "$ZIG" run src/map_print.zig ) >"$OUT/map.log" 2>&1 || bad "map_print"
grep -q 'float mode:' "$OUT/map.log" || bad "map_print: no float mode"
grep -q 'simd path:' "$OUT/map.log" || bad "map_print: no simd path"
grep -E 'float mode:|simd path:' "$OUT/map.log" | sed 's/^/   /'

echo "== raw constant guard"
hits="$(cd runtime && grep -rnE '\bADDR_(CODE|EXTRA|STREAM|GARR|EARR|META|DENSE|COLD|COLDGEN)\b' src --include='*.zig' \
    | grep -vE '^src/(layout|core|test_layout|test_sim_dynamic|test_gen_handles|test_hw_intrinsics|lila_mosaic)\.zig:' || true)"
if [ -n "$hits" ]; then
    bad "a raw region constant is used outside layout.zig:"
    echo "$hits" | sed 's/^/  /'
else
    echo "   every region access goes through layout.zig"
fi

echo ""
if [ "$fail" -ne 0 ]; then
    echo "FAIL: hw-intrinsics gate"
    exit 1
fi
echo "PASS: hw-intrinsics — $own own tests, goldens 90/90 + 9/9, map_print + guard green"
