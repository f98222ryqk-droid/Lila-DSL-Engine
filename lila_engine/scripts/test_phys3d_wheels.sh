#!/usr/bin/env bash
# scripts/test_phys3d_wheels.sh — S2 wheel spin/steer visual link gate.
set -u
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT" || exit 2
OUT="${LILA_GATE_TMP:-/tmp/lila_phys3d_wheels}"
rm -rf "$OUT"; mkdir -p "$OUT" || exit 2
LILAC="${LILAC:-$ROOT/compiler/target/release/lilac}"
RUNNER="${RUNNER:-$ROOT/runtime/runner}"
fail=0
bad() { echo "FAIL: $*"; fail=1; }
[ -x "$LILAC" ] || { bad "no lilac at $LILAC"; exit 1; }
[ -x "$RUNNER" ] || { bad "no runner at $RUNNER"; exit 1; }

"$LILAC" build demo/phys3d.lila -o "$OUT/wheels.libyte" > "$OUT/build.log" 2>&1 \
    || { bad "lilac build failed"; tail -12 "$OUT/build.log"; exit 1; }

run_leg() { # frames, sram, log
    ( cd "$OUT" && "$RUNNER" wheels.libyte --noauto --no-audio --frames "$1" --sram "$2" > "$3" 2>&1 )
}
run_leg 10 f10.bin f10.log || bad "frame10 run failed"
run_leg 40 f40.bin f40.log || bad "frame40 run failed"

if python3 scripts/check_phys3d_wheels.py "$OUT/f10.bin" frame10 > "$OUT/f10.txt"; then
    echo "   $(cat "$OUT/f10.txt")"
else
    bad "frame10 checker failed: $(cat "$OUT/f10.txt")"
fi
if python3 scripts/check_phys3d_wheels.py "$OUT/f40.bin" frame40 > "$OUT/f40.txt"; then
    echo "   $(cat "$OUT/f40.txt")"
else
    bad "frame40 checker failed: $(cat "$OUT/f40.txt")"
fi

# Teeth: break the wheel spin link in a temporary copy of the cart source.
sed 's/spin\[i\] = spin\[i\] + (fwd \/ 0.35f) \* dt;/spin[i] = 0.0f;/' \
    demo/phys3d.lila > "$OUT/broken.lila"
if cmp -s demo/phys3d.lila "$OUT/broken.lila"; then
    bad "sabotage patch did not land (pattern not found)"
else
    echo "   SABOTAGE wheel-link landed"
    "$LILAC" build "$OUT/broken.lila" -o "$OUT/broken.libyte" > "$OUT/broken_build.log" 2>&1 \
        || { bad "broken cart build failed"; tail -8 "$OUT/broken_build.log"; }
    ( cd "$OUT" && "$RUNNER" broken.libyte --noauto --no-audio --frames 10 --sram broken.bin > broken.log 2>&1 ) \
        || bad "broken run failed"
    if python3 scripts/check_phys3d_wheels.py "$OUT/broken.bin" sabotage > "$OUT/broken.txt"; then
        echo "   $(cat "$OUT/broken.txt")"
    else
        bad "broken-link checker failed: $(cat "$OUT/broken.txt")"
    fi
fi

if [ "$fail" -ne 0 ]; then echo "FAIL: phys3d_wheels"; exit 1; fi
echo "PASS: phys3d_wheels (spin dist/r + front steer 0.35->0, sabotage landed and rejected)"
