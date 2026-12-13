#!/usr/bin/env bash
# scripts/test_gen_handles.sh — v93 slice 4 gate.
#
#   1. a fresh handle is valid
#   2. a freed handle is refused
#   3. a reused slot gets a NEW generation
#   4. the OLD handle is refused while the new one works (no ABA)
#   5. the u64 bitset visits exactly the live set, ascending, and agrees
#      with the pre-slice-4 two-dword iterator from all 513 start points
#   6. a full 64-bit word boundary works (slots 63 and 64)
#   plus: the goldens did not move, map_print reports live/free/max gen
#
#   LILA_GATE_TMP=/path/you/own scripts/test_gen_handles.sh
set -u

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT" || exit 2
ZIG="${ZIG:-$HOME/.local/zig/zig}"
OUT="${LILA_GATE_TMP:-/tmp/lila_gen_handles}"; mkdir -p "$OUT"; export OUT

fail=0
bad() { echo "FAIL: $*"; fail=1; }

echo "== handle suite"
( cd runtime && "$ZIG" test src/test_gen_handles.zig -lc ) >"$OUT/suite.log" 2>&1 \
    || { bad "suite"; tail -6 "$OUT/suite.log"; }
own="$(grep -c 'test_gen_handles\.test\.' "$OUT/suite.log" 2>/dev/null || echo 0)"
[ "$own" -ge 6 ] || bad "own tests $own, want 6"
grep -q 'failed' "$OUT/suite.log" && bad "suite reported a failure"
grep '^gen_handles: ' "$OUT/suite.log" | sed 's/^/   /'
echo "   own tests: $own"

echo "== state goldens"
bash scripts/test_state_gate.sh >"$OUT/state.log" 2>&1 || bad "state gate"
grep -q 'PASS: 90 hashes' "$OUT/state.log" || bad "state hashes"
grep -q 'PASS: 9 snapshot hashes' "$OUT/state.log" || bad "snapshot hashes"
echo "   $(grep -m1 'PASS: 90 hashes' "$OUT/state.log")"
echo "   $(grep -m1 'PASS: 9 snapshot hashes' "$OUT/state.log")"

echo "== map_print"
( cd runtime && "$ZIG" run src/map_print.zig ) >"$OUT/map.log" 2>&1 || bad "map_print"
grep -q 'live=' "$OUT/map.log" || bad "map_print: no live count"
grep -q 'free_list=' "$OUT/map.log" || bad "map_print: no free count"
grep -q 'max_live_gen=' "$OUT/map.log" || bad "map_print: no highest generation"
grep 'live=' "$OUT/map.log" | sed 's/^/   /'

echo "== raw constant guard"
hits="$(cd runtime && grep -rnE '\bADDR_(CODE|EXTRA|STREAM|GARR|EARR|META|DENSE|COLD|COLDGEN)\b' src --include='*.zig' \
    | grep -vE '^src/(layout|core|test_layout|test_sim_dynamic|test_gen_handles|lila_mosaic)\.zig:' || true)"
if [ -n "$hits" ]; then
    bad "a raw region constant is used outside layout.zig:"
    echo "$hits" | sed 's/^/  /'
else
    echo "   every region access goes through layout.zig"
fi

echo ""
if [ "$fail" -ne 0 ]; then
    echo "FAIL: gen-handles gate"
    exit 1
fi
echo "PASS: gen-handles — $own own tests, goldens 90/90 + 9/9, map_print + guard green"
