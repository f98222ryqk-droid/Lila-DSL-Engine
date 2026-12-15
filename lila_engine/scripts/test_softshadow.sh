#!/usr/bin/env bash
# scripts/test_softshadow.sh — Slice E1 gate: opt-in PCSS soft shadows.
#
# Proves:
#   1. demo/phys3d_softshadow.lila (320x240) pins frames 60 (hard, light
#      radius 0) and 120 (PCSS, light_radius 0.10 rad): PPM FNV + abi state.
#   2. The penumbra transition width along the stated scanline (row 176)
#      grows monotonically with blocker height (low -> mid -> high): 10%..85%
#      shadow-depth crossings; hard shadows stay <= 1.5 px wide.
#   3. The hard frame matches the existing hard shadow path: byte-identical
#      with the legacy non-PCSS render when --soft-shadows is forced but the
#      radius is 0 (fallback to the hard lightVisCRow branch).
#   4. The soft frame differs from the hard frame by more than the empty
#      (ground-only) scene control: empty hard == empty soft (0 changed).
#   5. Interpreter, AOT C, LLVM and wasm present-tail frames are byte-identical
#      (PPM cmp; wasm FNV/state from scripts/wasm_softshadow_frame.mjs).
#   6. Five anti-vacuous teeth print "SABOTAGE ... landed" FIRST, then the
#      checker rejects the run:
#        --corrupt-softshadow-penumbra  (force the penumbra estimate constant)
#        --corrupt-softshadow-blocker   (blocker search = centre texel only)
#        --corrupt-tile-cull            (disable F1 per-tile caster mask)
#        --corrupt-bbox-cull            (disable F1 screen bbox block cull)
#        --corrupt-tap-reuse            (disable F1 precomputed search taps)
#      The three F1 teeth keep the pinned pixels but zero their bench counter;
#      the checker rejects the disabled-trick bench on that zeroed counter.
#   7. --softshadow-bench reports 9 interleaved hard/soft runs (>=5) with
#      medians and min/max spread + changed pixel count; the checker parses it.
#
# Usage: scripts/test_softshadow.sh
#        LILA_GATE_TMP=/path/you/own scripts/test_softshadow.sh
set -u

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT" || exit 2
ZIG="${ZIG:-$HOME/.local/zig/zig}"
OUT="${LILA_GATE_TMP:-${TMPDIR:-/tmp}/lila_softshadow}"
rm -rf "$OUT"
mkdir -p "$OUT" || exit 2
LILAC="${LILAC:-$ROOT/compiler/target/release/lilac}"
RUNNER="${RUNNER:-$ROOT/runtime/runner}"
CHECK="scripts/check_softshadow.py"
DEMO="demo/phys3d_softshadow.lila"
fail=0
bad() { echo "FAIL: $*"; fail=1; }
check() { python3 "$ROOT/$CHECK" "$@"; }

[ -x "$ZIG" ] || { echo "error: no zig at $ZIG" >&2; exit 2; }
[ -x "$LILAC" ] || { echo "error: no lilac at $LILAC (cargo build --release)" >&2; exit 2; }
[ -x "$RUNNER" ] || { echo "error: no runner at $RUNNER (bash scripts/build_engine.sh mem_mb=2)" >&2; exit 2; }
command -v node >/dev/null 2>&1 || { echo "error: node is required for the wasm leg" >&2; exit 2; }

echo "== 1. build soft-shadow cart + AOT C and LLVM tiers + empty control"
"$LILAC" build "$DEMO" -o "$OUT/soft.libyte" > "$OUT/cart_build.log" 2>&1 \
    || bad "lilac build failed (see $OUT/cart_build.log)"
# ground-only control: same camera/timeline, boxes removed (no casters)
sed '/drawq(#world, -4.5/d;/drawq(#world, -1.5/d;/drawq(#world, 1.5/d' "$DEMO" > "$OUT/empty.lila"
"$LILAC" build "$OUT/empty.lila" -o "$OUT/empty.libyte" > "$OUT/empty_build.log" 2>&1 \
    || bad "empty control build failed (see $OUT/empty_build.log)"
( ZIG="$ZIG" TMPDIR="$OUT" bash scripts/build_game.sh "$DEMO" -o "$OUT/cgame" --skip-proof ) \
    > "$OUT/cbuild.log" 2>&1
if [ $? -ne 0 ] || [ ! -x "$OUT/cgame/phys3d_softshadow" ]; then
    bad "build_game.sh (C) failed (see $OUT/cbuild.log)"
    tail -12 "$OUT/cbuild.log" | sed 's/^/   /'
fi
( ZIG="$ZIG" TMPDIR="$OUT" bash scripts/build_game.sh "$DEMO" -o "$OUT/llvmgame" --skip-proof --backend llvm ) \
    > "$OUT/llvm_build.log" 2>&1
if [ $? -ne 0 ] || [ ! -x "$OUT/llvmgame/phys3d_softshadow" ]; then
    bad "build_game.sh (LLVM) failed (see $OUT/llvm_build.log)"
    tail -12 "$OUT/llvm_build.log" | sed 's/^/   /'
fi

if [ "$fail" -ne 0 ]; then
    echo "FAILED: Slice E1 soft-shadow gate (build stage)"
    exit 1
fi

mkdir -p "$OUT/i" "$OUT/a" "$OUT/llvm" "$OUT/wasm" "$OUT/tooth_pen" "$OUT/tooth_blk" "$OUT/tooth_tile" "$OUT/tooth_bbox" "$OUT/tooth_tap" "$OUT/bench"

echo "== 2. interpreter: hard (60) / soft (120) pinned frames + bench"
( cd "$OUT/i" && "$RUNNER" "$OUT/soft.libyte" --noauto --no-audio --frames 60 \
    --ppm hard.ppm --state-hash-abi > hard.log 2>&1 )
[ $? -eq 0 ] || bad "interpreter hard frame 60 exited non-zero"
( cd "$OUT/i" && "$RUNNER" "$OUT/soft.libyte" --noauto --no-audio --frames 120 \
    --ppm soft.ppm --softshadow-bench --state-hash-abi > soft.log 2>&1 )
[ $? -eq 0 ] || bad "interpreter soft frame 120 exited non-zero"
( cd "$OUT/i" && "$RUNNER" "$OUT/soft.libyte" --noauto --no-audio --frames 60 \
    --soft-shadows --ppm hardflag.ppm > hardflag.log 2>&1 )
[ $? -eq 0 ] || bad "hard fallback frame exited non-zero"
if cmp -s "$OUT/i/hard.ppm" "$OUT/i/hardflag.ppm"; then
    echo "   hard frame matches the existing non-PCSS hard shadow path (forced flag, radius 0) byte-identical"
else
    bad "hard-light frame differs from the existing non-PCSS hard shadow path"
fi
check pin 60 "$OUT/i/hard.ppm" "$OUT/i/hard.log" || fail=1
check pin 120 "$OUT/i/soft.ppm" "$OUT/i/soft.log" || fail=1
check bench "$OUT/i/soft.log" || fail=1

echo "== 3. empty-scene noise floor + penumbra width / changed-pixel facts"
( cd "$OUT/i" && "$RUNNER" "$OUT/empty.libyte" --noauto --no-audio --frames 60 \
    --ppm empty_hard.ppm > empty_hard.log 2>&1 )
[ $? -eq 0 ] || bad "empty control hard frame exited non-zero"
( cd "$OUT/i" && "$RUNNER" "$OUT/empty.libyte" --noauto --no-audio --frames 120 \
    --ppm empty_soft.ppm > empty_soft.log 2>&1 )
[ $? -eq 0 ] || bad "empty control soft frame exited non-zero"
check facts "$OUT/i/hard.ppm" "$OUT/i/soft.ppm" \
    "$OUT/i/empty_hard.ppm" "$OUT/i/empty_soft.ppm" || fail=1

echo "== 4. AOT C / LLVM: hard and soft frames byte-identical"
run_aot() {
    leg="$1"; game="$2"; cart="$3"
    for f in 60 120; do
        ( cd "$OUT/$leg" && "$game" "$cart" --aot --noauto --no-audio --frames "$f" \
            --ppm "f$f.ppm" > "f$f.log" 2>&1 )
        rc=$?
        [ "$rc" -eq 0 ] || bad "$leg frame $f exited $rc"
        grep -q '^aot: 3/3 fns run as native code' "$OUT/$leg/f$f.log" \
            || bad "$leg frame $f did not install 3/3 native fns"
    done
}
run_aot a "$OUT/cgame/phys3d_softshadow" "$OUT/cgame/game.libyte"
run_aot llvm "$OUT/llvmgame/phys3d_softshadow" "$OUT/llvmgame/game.libyte"
for leg in a llvm; do
    cmp -s "$OUT/i/hard.ppm" "$OUT/$leg/f60.ppm" \
        && echo "   frame 60 interpreter / $leg PPM byte-identical" \
        || bad "frame 60 interpreter and $leg differ"
    cmp -s "$OUT/i/soft.ppm" "$OUT/$leg/f120.ppm" \
        && echo "   frame 120 interpreter / $leg PPM byte-identical" \
        || bad "frame 120 interpreter and $leg differ"
done

echo "== 5. wasm present-tail identity"
for f in 60 120; do
    node scripts/wasm_softshadow_frame.mjs "$OUT/soft.libyte" "$f" > "$OUT/wasm/w$f.txt" 2>&1
    rc=$?
    [ "$rc" -eq 0 ] || bad "wasm frame $f exited $rc: $(cat "$OUT/wasm/w$f.txt")"
    if [ "$f" = 60 ]; then
        ppm="$OUT/i/hard.ppm"; log="$OUT/i/hard.log"
    else
        ppm="$OUT/i/soft.ppm"; log="$OUT/i/soft.log"
    fi
    check wasm "$ppm" "$OUT/wasm/w$f.txt" "$log" || fail=1
done

echo "== 6. sabotage teeth (SABOTAGE ... landed first, then checker rejection)"
tooth() {
    name="$1"; flag="$2"; dir="$OUT/$3"
    ( cd "$dir" && "$RUNNER" "$OUT/soft.libyte" --noauto --no-audio --frames 120 \
        --ppm corrupted.ppm "$flag" > run.log 2>&1 )
    rc=$?
    [ "$rc" -eq 0 ] || bad "$name tooth run exited $rc"
    if grep -q "^SABOTAGE softshadow-$name landed$" "$dir/run.log"; then
        echo "   $(grep "^SABOTAGE softshadow-$name" "$dir/run.log")"
        if check pin 120 "$dir/corrupted.ppm" "$dir/run.log" > "$dir/check.txt" 2>&1; then
            bad "$name tooth survived the gate pin"
        else
            echo "   $name: checker rejected corrupted frame: $(cat "$dir/check.txt")"
            # also show that the measured-facts leg fails where applicable
            if check facts "$OUT/i/hard.ppm" "$dir/corrupted.ppm" \
                "$OUT/i/empty_hard.ppm" "$OUT/i/empty_soft.ppm" > "$dir/facts.txt" 2>&1; then
                echo "   $name: (frame pin caught it; width/changed facts unchanged)"
            else
                echo "   $name: facts leg also failed: $(cat "$dir/facts.txt")"
            fi
        fi
    else
        bad "$name sabotage did not land (no SABOTAGE softshadow-$name landed)"
    fi
}
tooth penumbra --corrupt-softshadow-penumbra tooth_pen
tooth blocker --corrupt-softshadow-blocker tooth_blk

echo "== 7. F1 exact-optimisation sabotage teeth (SABOTAGE ... landed first, pixels still pinned, bench counter check rejects)"
tooth_opt() {
    name="$1"; label="$2"; flag="$3"; dir="$OUT/$4"
    ( cd "$dir" && "$RUNNER" "$OUT/soft.libyte" --noauto --no-audio --frames 120 \
        --ppm corrupted.ppm --softshadow-bench --state-hash-abi "$flag" > run.log 2>&1 )
    rc=$?
    [ "$rc" -eq 0 ] || bad "$name tooth run exited $rc"
    if grep -q "^SABOTAGE $label landed$" "$dir/run.log"; then
        echo "   $(grep "^SABOTAGE $label" "$dir/run.log")"
        if check pin 120 "$dir/corrupted.ppm" "$dir/run.log" > "$dir/pin.txt" 2>&1; then
            echo "   $label: disabled trick still renders the exact pinned frame (optimisation is output-neutral)"
        else
            bad "$label tooth changed the pinned pixels: $(cat "$dir/pin.txt")"
        fi
        if check bench "$dir/run.log" > "$dir/check.txt" 2>&1; then
            bad "$name tooth survived the bench cull-counter check"
        else
            echo "   $label: checker rejected disabled-trick bench: $(cat "$dir/check.txt")"
        fi
    else
        bad "$label sabotage did not land (no SABOTAGE $label landed)"
    fi
}
tooth_opt tile-cull tile-cull --corrupt-tile-cull tooth_tile
tooth_opt bbox-cull bbox-cull --corrupt-bbox-cull tooth_bbox
tooth_opt tap-reuse tap-reuse --corrupt-tap-reuse tooth_tap

if [ "$fail" -eq 0 ]; then
    echo "PASS: Slice E1 soft shadows (2 frames pinned, penumbra widths monotonic, hard path match, empty floor beaten, interp/AOT C/LLVM/wasm identical, 2 corruption + 3 F1 optimisation teeth landed, bench reported)"
    exit 0
fi
echo "FAILED: Slice E1 soft-shadow gate"
exit 1
