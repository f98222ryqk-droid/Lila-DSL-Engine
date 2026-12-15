#!/usr/bin/env bash
# scripts/test_phys3d_capsule_roll.sh — S2 capsule rolling friction gate.
set -u
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT" || exit 2
OUT="${LILA_GATE_TMP:-/tmp/lila_phys3d_capsule_roll}"
rm -rf "$OUT"; mkdir -p "$OUT" || exit 2
LILAC="${LILAC:-$ROOT/compiler/target/release/lilac}"
RUNNER="${RUNNER:-$ROOT/runtime/runner}"
fail=0
bad() { echo "FAIL: $*"; fail=1; }
[ -x "$LILAC" ] || { bad "no lilac at $LILAC"; exit 1; }
[ -x "$RUNNER" ] || { bad "no runner at $RUNNER"; exit 1; }

"$LILAC" build demo/phys3d_capsule_roll.lila -o "$OUT/roll.libyte" > "$OUT/build.log" 2>&1 \
    || { bad "lilac build failed"; tail -10 "$OUT/build.log"; exit 1; }

( cd "$OUT" && "$RUNNER" roll.libyte --noauto --no-audio --frames 180 --sram normal.bin > normal.log 2>&1 )
rc=$?
[ "$rc" -eq 0 ] || bad "normal run exited $rc"
if python3 scripts/check_phys3d_capsule_roll.py "$OUT/normal.bin" normal > "$OUT/normal.txt"; then
    echo "   $(cat "$OUT/normal.txt")"
else
    bad "normal checker failed: $(cat "$OUT/normal.txt")"
fi

( cd "$OUT" && "$RUNNER" roll.libyte --noauto --no-audio --frames 180 --sram sab.bin --corrupt-phys-capsule-roll > sab.log 2>&1 )
rc=$?
[ "$rc" -eq 0 ] || bad "sabotage run exited $rc"
if grep -q '^SABOTAGE phys-capsule-roll landed$' "$OUT/sab.log"; then
    echo "   teeth: SABOTAGE phys-capsule-roll landed"
    if python3 scripts/check_phys3d_capsule_roll.py "$OUT/sab.bin" sabotage > "$OUT/sab.txt"; then
        echo "   $(cat "$OUT/sab.txt")"
    else
        bad "sabotage checker failed: $(cat "$OUT/sab.txt")"
    fi
else
    bad "sabotage did not print landed: $(grep 'SABOTAGE' "$OUT/sab.log" | head -1)"
fi

if [ "$fail" -ne 0 ]; then echo "FAIL: phys3d_capsule_roll"; exit 1; fi
echo "PASS: phys3d_capsule_roll (damping 8.0/s, stop frame measured, sabotage landed and rejected)"
