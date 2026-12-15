#!/usr/bin/env bash
# scripts/test_casters.sh — Slice E2 gate: every caster casts.
#
# Proves on demo/phys3d_casters.lila (320x240, frame 30):
#   1. Frame pin (PPM FNV + abi state hash) and measured facts: wide-wall
#      shadow span > the old 4-unit limit; mesh shadow span matches the
#      8-unit mesh within 20%; world-label shadow pixels > 0; screen-space
#      HUD line changes zero pixels outside its glyph box.
#   2. Interpreter, AOT C, LLVM and wasm present-tail frames are byte-identical.
#   3. --casters-bench reports 9 interleaved off/on runs (median + spread).
#   4. Two anti-vacuous teeth print "SABOTAGE ... landed" FIRST, then the
#      checker rejects the corrupted frame:
#        --corrupt-caster-cap   (re-clamp the 4-unit cap: wall/mesh vanish)
#        --corrupt-mesh-radius  (force the old 1.1 mesh clamp)
#
# Usage: scripts/test_casters.sh
#        LILA_GATE_TMP=/path/you/own scripts/test_casters.sh
set -u

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT" || exit 2
ZIG="${ZIG:-$HOME/.local/zig/zig}"
OUT="${LILA_GATE_TMP:-${TMPDIR:-/tmp}/lila_casters}"
rm -rf "$OUT"
mkdir -p "$OUT" || exit 2
LILAC="${LILAC:-$ROOT/compiler/target/release/lilac}"
RUNNER="${RUNNER:-$ROOT/runtime/runner}"
CHECK="scripts/check_casters.py"
DEMO="demo/phys3d_casters.lila"
fail=0
bad() { echo "FAIL: $*"; fail=1; }
check() { python3 "$ROOT/$CHECK" "$@"; }

[ -x "$ZIG" ] || { echo "error: no zig at $ZIG" >&2; exit 2; }
[ -x "$LILAC" ] || { echo "error: no lilac at $LILAC (cargo build --release)" >&2; exit 2; }
[ -x "$RUNNER" ] || { echo "error: no runner at $RUNNER (bash scripts/build_engine.sh mem_mb=2)" >&2; exit 2; }
command -v node >/dev/null 2>&1 || { echo "error: node is required for the wasm leg" >&2; exit 2; }

echo "== 1. build caster cart, controls (no-HUD / no-world-label), AOT C and LLVM"
"$LILAC" build "$DEMO" -o "$OUT/casters.libyte" > "$OUT/cart_build.log" 2>&1 \
    || bad "lilac build failed (see $OUT/cart_build.log)"
sed '/label: #hud/d' "$DEMO" > "$OUT/nohud.lila"
sed '/label: #hi/d' "$DEMO" > "$OUT/nolabel.lila"
"$LILAC" build "$OUT/nohud.lila" -o "$OUT/nohud.libyte" > "$OUT/nohud_build.log" 2>&1 \
    || bad "no-HUD control build failed (see $OUT/nohud_build.log)"
"$LILAC" build "$OUT/nolabel.lila" -o "$OUT/nolabel.libyte" > "$OUT/nolabel_build.log" 2>&1 \
    || bad "no-world-label control build failed (see $OUT/nolabel_build.log)"
( ZIG="$ZIG" TMPDIR="$OUT" bash scripts/build_game.sh "$DEMO" -o "$OUT/cgame" --skip-proof ) \
    > "$OUT/cbuild.log" 2>&1
if [ $? -ne 0 ] || [ ! -x "$OUT/cgame/phys3d_casters" ]; then
    bad "build_game.sh (C) failed (see $OUT/cbuild.log)"
    tail -12 "$OUT/cbuild.log" | sed 's/^/   /'
fi
( ZIG="$ZIG" TMPDIR="$OUT" bash scripts/build_game.sh "$DEMO" -o "$OUT/llvmgame" --skip-proof --backend llvm ) \
    > "$OUT/llvm_build.log" 2>&1
if [ $? -ne 0 ] || [ ! -x "$OUT/llvmgame/phys3d_casters" ]; then
    bad "build_game.sh (LLVM) failed (see $OUT/llvm_build.log)"
    tail -12 "$OUT/llvm_build.log" | sed 's/^/   /'
fi
if [ "$fail" -ne 0 ]; then
    echo "FAILED: Slice E2 caster gate (build stage)"
    exit 1
fi

mkdir -p "$OUT/i" "$OUT/a" "$OUT/llvm" "$OUT/wasm" "$OUT/tooth_cap" "$OUT/tooth_mesh"

echo "== 2. interpreter: frame 30 pin + controls + bench"
( cd "$OUT/i" && "$RUNNER" "$OUT/casters.libyte" --noauto --no-audio --frames 30 \
    --ppm full.ppm --state-hash-abi > full.log 2>&1 )
[ $? -eq 0 ] || bad "interpreter frame 30 exited non-zero"
( cd "$OUT/i" && "$RUNNER" "$OUT/nohud.libyte" --noauto --no-audio --frames 30 \
    --ppm nohud.ppm > nohud.log 2>&1 )
[ $? -eq 0 ] || bad "no-HUD control exited non-zero"
( cd "$OUT/i" && "$RUNNER" "$OUT/nolabel.libyte" --noauto --no-audio --frames 30 \
    --ppm nolabel.ppm > nolabel.log 2>&1 )
[ $? -eq 0 ] || bad "no-world-label control exited non-zero"
check pin "$OUT/i/full.ppm" "$OUT/i/full.log" || fail=1
check facts "$OUT/i/full.ppm" "$OUT/i/nohud.ppm" "$OUT/i/nolabel.ppm" || fail=1
( cd "$OUT/i" && "$RUNNER" "$OUT/casters.libyte" --noauto --no-audio --frames 30 \
    --ppm bench.ppm --casters-bench > bench.log 2>&1 )
[ $? -eq 0 ] || bad "casters bench exited non-zero"
check bench "$OUT/i/bench.log" || fail=1

echo "== 3. AOT C / LLVM: frame 30 byte-identical"
run_aot() {
    leg="$1"; game="$2"; cart="$3"
    ( cd "$OUT/$leg" && "$game" "$cart" --aot --noauto --no-audio --frames 30 \
        --ppm f30.ppm > f30.log 2>&1 )
    rc=$?
    [ "$rc" -eq 0 ] || bad "$leg frame 30 exited $rc"
    grep -q '^aot: 3/3 fns run as native code' "$OUT/$leg/f30.log" \
        || bad "$leg frame 30 did not install 3/3 native fns"
    cmp -s "$OUT/i/full.ppm" "$OUT/$leg/f30.ppm" \
        && echo "   frame 30 interpreter / $leg PPM byte-identical" \
        || bad "frame 30 interpreter and $leg differ"
}
run_aot a "$OUT/cgame/phys3d_casters" "$OUT/cgame/game.libyte"
run_aot llvm "$OUT/llvmgame/phys3d_casters" "$OUT/llvmgame/game.libyte"

echo "== 4. wasm present-tail identity"
node scripts/wasm_casters_frame.mjs "$OUT/casters.libyte" 30 > "$OUT/wasm/w30.txt" 2>&1
rc=$?
[ "$rc" -eq 0 ] || bad "wasm frame 30 exited $rc: $(cat "$OUT/wasm/w30.txt")"
check wasm "$OUT/i/full.ppm" "$OUT/wasm/w30.txt" "$OUT/i/full.log" || fail=1

echo "== 5. sabotage teeth (SABOTAGE ... landed first, then checker rejection)"
tooth() {
    name="$1"; flag="$2"; label="$3"; dir="$OUT/$4"
    ( cd "$dir" && "$RUNNER" "$OUT/casters.libyte" --noauto --no-audio --frames 30 \
        --ppm corrupted.ppm "$flag" > run.log 2>&1 )
    rc=$?
    [ "$rc" -eq 0 ] || bad "$name tooth run exited $rc"
    if grep -q "^SABOTAGE $label landed$" "$dir/run.log"; then
        echo "   $(grep "^SABOTAGE $label" "$dir/run.log")"
        if check pin "$dir/corrupted.ppm" "$dir/run.log" > "$dir/pin.txt" 2>&1; then
            bad "$name tooth survived the frame pin"
        else
            echo "   $name: frame pin rejected corrupted frame: $(cat "$dir/pin.txt")"
        fi
        if check facts "$dir/corrupted.ppm" "$OUT/i/nohud.ppm" "$OUT/i/nolabel.ppm" > "$dir/facts.txt" 2>&1; then
            bad "$name tooth survived the measured facts"
        else
            echo "   $name: facts leg rejected corrupted frame: $(cat "$dir/facts.txt")"
        fi
    else
        bad "$name sabotage did not land (no SABOTAGE $label landed)"
    fi
}
tooth caster-cap --corrupt-caster-cap caster-cap tooth_cap
tooth mesh-radius --corrupt-mesh-radius mesh-radius tooth_mesh

if [ "$fail" -eq 0 ]; then
    echo "PASS: Slice E2 every caster casts (frame 30 pinned; wall span > old 4-unit limit, mesh span matches size, world-label shadow > 0, HUD shadow 0; interp/AOT C/LLVM/wasm identical; 2 teeth landed; bench reported)"
    exit 0
fi
echo "FAILED: Slice E2 caster gate"
exit 1
