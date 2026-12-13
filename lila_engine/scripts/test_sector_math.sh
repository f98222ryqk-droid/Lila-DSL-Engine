#!/usr/bin/env bash
# scripts/test_sector_math.sh — v93 slice 7 gate.
#
#   1. the math suite: sector wrap over 1,000,000 turns, sector sin/cos error,
#      Q32.32 limits + saturation + the divide-by-zero code, Kahan vs plain
#      error, rotor round trips, the sub-step defaults. Every number printed.
#   2. substep(1) == no sub-step: the same cart, the same recorded state
#      chain (a byte compare of the two movies).
#   3. substep(4) runs, is deterministic across two runs, and moves state
#      (the proof that it actually runs 4 steps, not 1).
#   4. both goldens pass 90/90 + 9/9 with the default (1 step).
#   5. map_print prints the sector count, the sub-step default and Kahan.
#
#   LILA_GATE_TMP=/path/you/own scripts/test_sector_math.sh
set -u

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT" || exit 2
ZIG="${ZIG:-$HOME/.local/zig/zig}"
LILAC="${LILAC:-$ROOT/compiler/target/release/lilac}"
RUNNER="${RUNNER:-$ROOT/runtime/runner}"
OUT="${LILA_GATE_TMP:-/tmp/lila_sector_math}"; mkdir -p "$OUT"; export OUT

fail=0
bad() { echo "FAIL: $*"; fail=1; }

echo "== 1. sector / q32 / kahan / rotor / substep"
( cd runtime && "$ZIG" test src/test_sector_math.zig ) >"$OUT/suite.log" 2>&1 \
    || { bad "sector math suite"; tail -8 "$OUT/suite.log"; }
grep -oE '(sector|q32|kahan|rotor|substep): .*' "$OUT/suite.log" | sed 's/^/   /'
grep -q 'All 6 tests passed' "$OUT/suite.log" || bad "suite did not report 6 passing tests"
grep -q 'sector: 1,000,000 turns -> sector 1024' "$OUT/suite.log" || bad "the 1,000,000-turn wrap is not exact"

echo "== 2. substep(1) is the default: byte-identical state chain"
"$LILAC" build demo/diff_core.lila -o "$OUT/cart.libyte" >/dev/null 2>&1 || bad "build cart"
"$RUNNER" "$OUT/cart.libyte" --frames 120 --record "$OUT/plain.lir" >/dev/null 2>&1 || bad "runner (no flag)"
"$RUNNER" "$OUT/cart.libyte" --frames 120 --record "$OUT/sub1.lir" --substeps 1 >/dev/null 2>&1 || bad "runner (--substeps 1)"
if cmp -s "$OUT/plain.lir" "$OUT/sub1.lir"; then
    echo "   120-frame state chain identical: no flag == --substeps 1 ($(wc -c <"$OUT/plain.lir") B)"
else
    bad "--substeps 1 changed the state chain"
fi
"$RUNNER" "$OUT/cart.libyte" --frames 120 --record "$OUT/sub4a.lir" --substeps 4 >/dev/null 2>&1 || bad "runner (--substeps 4)"
"$RUNNER" "$OUT/cart.libyte" --frames 120 --record "$OUT/sub4b.lir" --substeps 4 >/dev/null 2>&1 || bad "runner (--substeps 4, second run)"
if cmp -s "$OUT/sub4a.lir" "$OUT/sub4b.lir"; then
    echo "   substep(4): two runs identical (stable, deterministic)"
else
    bad "substep(4) is not deterministic"
fi
if cmp -s "$OUT/plain.lir" "$OUT/sub4a.lir"; then
    bad "substep(4) produced the same chain as 1 step — it did not run 4 updates"
else
    echo "   substep(4) runs and moves state (chain differs from 1 step, as it must)"
fi

echo "== 3. goldens at the default"
LILA_GATE_TMP="$OUT/sg" bash scripts/test_state_gate.sh >"$OUT/sg.log" 2>&1 \
    || { bad "state gate"; tail -5 "$OUT/sg.log"; }
grep -E '^PASS: (90|\d+ hash|9 snapshot)' "$OUT/sg.log" | sed 's/^/   /' | head -2

echo "== 4. map_print"
( cd runtime && "$ZIG" run src/map_print.zig ) >"$OUT/map.log" 2>&1 || bad "map_print"
grep -q 'sector: 4096 sectors per turn' "$OUT/map.log" || bad "map_print: no sector line"
grep -q 'substep: default 1' "$OUT/map.log" || bad "map_print: no substep line"
grep -q 'kahan: on' "$OUT/map.log" || bad "map_print: no kahan line"
grep -E '(sector|substep|kahan):' "$OUT/map.log" | sed 's/^/   /'

echo ""
if [ "$fail" -ne 0 ]; then
    echo "FAIL: sector-math gate"
    exit 1
fi
echo "PASS: sector-math — sector/q32/kahan/rotor numbers printed, substep(1) byte-identical, substep(4) stable, goldens 90/90 + 9/9"
