#!/usr/bin/env bash
# scripts/test_sim_arena_dynamic.sh — v93 slice 3 gate.
#
#   1. a carve returns a valid span; two carves never overlap
#   2. a full arena returns ERR_SIM_ARENA_FULL (no crash, no overrun)
#   3. the 4 KiB dirty root equals a full recompute on a real cart
#      (the comparison against the streaming legacy hash is PRINTED, not
#       claimed — see WORKLOG: a tree fold cannot equal a stream hash)
#   4. a history lookup inside the window works; outside it errors
#   5. a snapshot taken under a different schema_sig is refused
#   6. the state goldens did not move (90/90 + 9/9)
#   7. map_print reports the carve cursor, the page count, the ring size
#
#   LILA_GATE_TMP=/path/you/own scripts/test_sim_arena_dynamic.sh
set -u

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT" || exit 2
ZIG="${ZIG:-$HOME/.local/zig/zig}"
OUT="${LILA_GATE_TMP:-/tmp/lila_sim_dynamic}"; mkdir -p "$OUT"; export OUT
LILAC="${LILAC:-$ROOT/compiler/target/release/lilac}"

fail=0
bad() { echo "FAIL: $*"; fail=1; }

# ---- 1..5. the standalone suite ---------------------------------------
echo "== suite (carve, overlap, full, root, history, swap)"
( cd runtime && "$ZIG" test src/test_sim_dynamic.zig -lc ) >"$OUT/suite.log" 2>&1 \
    || { bad "suite"; tail -6 "$OUT/suite.log"; }
own="$(grep -c 'test_sim_dynamic\.test\..*\.\.\.OK$' "$OUT/suite.log" 2>/dev/null || echo 0)"
[ "$own" -ge 6 ] || bad "own tests $own, want 6"
echo "   own tests: $own (plus the suites engine.zig pulls in)"

# ---- 3. the measured root on a REAL cart ------------------------------
echo "== 4 KiB root on a real cart"
"$LILAC" build demo/diff_core.lila -o "$OUT/d.libyte" >"$OUT/cart.log" 2>&1 \
    || { bad "cart build"; tail -3 "$OUT/cart.log"; }
( cd "$OUT" && "$ROOT/runtime/runner" d.libyte --frames 30 --probe ) >"$OUT/run.log" 2>&1 \
    || { bad "cart run"; tail -5 "$OUT/run.log"; }
line="$(grep -m1 '^simroot: ' "$OUT/run.log")"
echo "   $line"
[ -n "$line" ] || bad "no simroot probe line"
echo "$line" | grep -q 'tree_eq_full=true' || bad "the dirty root differs from a full recompute"
windows="$(echo "$line" | sed -n 's/.*windows=\([0-9]*\).*/\1/p')"
tree="$(echo "$line" | sed -n 's/.*tree=\([0-9A-F]*\).*/\1/p')"
legacy="$(echo "$line" | sed -n 's/.*legacy=\([0-9A-F]*\).*/\1/p')"
if echo "$line" | grep -q 'legacy_eq=true'; then
    echo "   legacy parity: EQUAL ($tree)"
else
    echo "   legacy parity: DIFFERENT by construction — tree=$tree legacy=$legacy"
    echo "   (a tree fold cannot reproduce a streaming Wyhash; logged in WORKLOG)"
fi

# ---- 6. the goldens did not move --------------------------------------
echo "== state goldens"
bash scripts/test_state_gate.sh >"$OUT/state.log" 2>&1 || bad "state gate"
grep -q 'PASS: 90 hashes' "$OUT/state.log" || bad "state hashes"
grep -q 'PASS: 9 snapshot hashes' "$OUT/state.log" || bad "snapshot hashes"
echo "   $(grep -m1 'PASS: 90 hashes' "$OUT/state.log")"
echo "   $(grep -m1 'PASS: 9 snapshot hashes' "$OUT/state.log")"

# ---- 7. map_print reports all three -----------------------------------
echo "== map_print"
( cd runtime && "$ZIG" run src/map_print.zig ) >"$OUT/map.log" 2>&1 || bad "map_print"
grep -q 'cursor=' "$OUT/map.log" || bad "map_print: no carve cursor"
grep -q '4 KiB windows=' "$OUT/map.log" || bad "map_print: no page count"
grep -q 'history ring=' "$OUT/map.log" || bad "map_print: no ring size"
grep -E 'cursor=|4 KiB windows=|history ring=' "$OUT/map.log" | sed 's/^/   /'

# ---- raw constant guard ----------------------------------------------
echo "== raw constant guard"
hits="$(cd runtime && grep -rnE '\bADDR_(CODE|EXTRA|STREAM|GARR|EARR|META|DENSE|COLD|COLDGEN)\b' src --include='*.zig' \
    | grep -vE '^src/(layout|core|test_layout|test_sim_dynamic|lila_mosaic)\.zig:' || true)"
if [ -n "$hits" ]; then
    bad "a raw region constant is used outside layout.zig:"
    echo "$hits" | sed 's/^/  /'
else
    echo "   every region access goes through layout.zig"
fi

echo ""
if [ "$fail" -ne 0 ]; then
    echo "FAIL: sim-arena-dynamic gate"
    exit 1
fi
echo "PASS: sim-arena-dynamic — $own own tests, $windows windows, tree==full, goldens 90/90 + 9/9, map_print + guard green"
