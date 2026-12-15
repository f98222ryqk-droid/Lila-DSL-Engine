#!/usr/bin/env bash
# scripts/test_phys3d_car.sh — A5 gate: the driveable car in a box world.
#
# Proves:
#   1. demo/phys3d_car.lila on interpreter and AOT C: exact pinned bytes for
#      the five chassis positions (f60/120/180/240/300), knocked-over box
#      count, frame-120 speed, min/max chassis y, all six boxes moved, and no
#      body inside the wall box; SRAM/drawq/logs byte-identical.
#   2. determinism: running the same cart twice gives identical SRAM.
#   3. LLVM AOT tier installs 6/6 native fns and matches interpreter bytes.
#   4. two sabotage teeth: --corrupt-phys-suspension and --corrupt-phys-throttle
#      each print SABOTAGE ... landed FIRST, then the checker rejects the SRAM.
#
#   LILA_GATE_TMP=/path/you/own scripts/test_phys3d_car.sh
set -u

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT" || exit 2
ZIG="${ZIG:-$HOME/.local/zig/zig}"
OUT="${LILA_GATE_TMP:-/tmp/lila_phys3d_car}"
mkdir -p "$OUT" || exit 2
LILAC="${LILAC:-$ROOT/compiler/target/release/lilac}"

fail=0
bad() { echo "FAIL: $*"; fail=1; }
check_sram() { python3 "$ROOT/scripts/check_phys3d_car_sram.py" "$1" "$2"; }

[ -x "$ZIG" ] || { echo "error: no zig at $ZIG" >&2; exit 2; }
[ -x "$LILAC" ] || { bad "no lilac at $LILAC (cargo build --release)"; }

DEMO="demo/phys3d_car.lila"
FRAMES=300
rm -rf "$OUT/cargame" "$OUT/carllvm"
mkdir -p "$OUT/i" "$OUT/i2" "$OUT/a" "$OUT/llvmrun" "$OUT/cn" "$OUT/ct" || exit 2

# ---- build + interpreter/AOT C -------------------------------------------------
echo "== 1. cart leg: $DEMO on interpreter and AOT C"
( cd "$ROOT" && ZIG="$ZIG" TMPDIR="$OUT" bash scripts/build_game.sh "$DEMO" -o "$OUT/cargame" --skip-proof ) > "$OUT/game_build.log" 2>&1
rc=$?
if [ "$rc" -ne 0 ] || [ ! -x "$OUT/cargame/phys3d_car" ]; then
    bad "build_game.sh (C) failed for $DEMO (see $OUT/game_build.log)"
    tail -12 "$OUT/game_build.log" | sed 's/^/   /'
else
    GAME="$OUT/cargame/phys3d_car"
    CART="$OUT/cargame/game.libyte"

    ( cd "$OUT/i" && "$GAME" "$CART" --noauto --no-audio --frames "$FRAMES" --sram sram.bin --dump-drawq drawq.bin > run.log 2>&1 )
    rc=$?
    [ "$rc" -eq 0 ] || bad "interpreter car run exited $rc"
    grep -q '^aot: .*native code' "$OUT/i/run.log" && bad "interpreter pass unexpectedly installed AOT"

    ( cd "$OUT/i2" && "$GAME" "$CART" --noauto --no-audio --frames "$FRAMES" --sram sram.bin --dump-drawq drawq.bin > run.log 2>&1 )
    rc=$?
    [ "$rc" -eq 0 ] || bad "second interpreter car run exited $rc"
    if cmp -s "$OUT/i/sram.bin" "$OUT/i2/sram.bin"; then
        echo "   determinism: same cart run twice gives identical SRAM (256 B)"
    else
        bad "determinism: same cart run twice produced different SRAM"
    fi

    ( cd "$OUT/a" && "$GAME" "$CART" --noauto --no-audio --frames "$FRAMES" --sram sram.bin --dump-drawq drawq.bin --aot > run.log 2>&1 )
    rc=$?
    [ "$rc" -eq 0 ] || bad "AOT C car run exited $rc"
    grep -q '^aot: 6/6 fns run as native code' "$OUT/a/run.log" || bad "AOT C tier did not install 6/6 native fns"

    if check_sram "$OUT/i/sram.bin" normal > "$OUT/i/check.txt"; then
        echo "   interpreter: $(cat "$OUT/i/check.txt")"
    else
        bad "interpreter SRAM check failed: $(cat "$OUT/i/check.txt")"
    fi
    if check_sram "$OUT/a/sram.bin" normal > "$OUT/a/check.txt"; then
        echo "   AOT C:       $(cat "$OUT/a/check.txt")"
    else
        bad "AOT C SRAM check failed: $(cat "$OUT/a/check.txt")"
    fi
    if cmp -s "$OUT/i/sram.bin" "$OUT/a/sram.bin"; then
        echo "   SRAM outputs byte-identical (256 B)"
    else
        bad "interpreter and AOT C SRAM outputs differ"
    fi
    if cmp -s "$OUT/i/drawq.bin" "$OUT/a/drawq.bin"; then
        echo "   drawq outputs byte-identical ($(wc -c < "$OUT/i/drawq.bin") B)"
    else
        bad "interpreter and AOT C drawq outputs differ"
    fi
    grep -v '^aot: ' "$OUT/i/run.log" > "$OUT/i/run.out"
    grep -v '^aot: ' "$OUT/a/run.log" > "$OUT/a/run.out"
    if cmp -s "$OUT/i/run.out" "$OUT/a/run.out"; then
        echo "   runner logs byte-identical after the host AOT-install line"
    else
        bad "interpreter and AOT C runner logs differ"
    fi

    # ---- LLVM AOT tier ---------------------------------------------------------
    echo "== 2. LLVM AOT tier"
    ( cd "$ROOT" && ZIG="$ZIG" TMPDIR="$OUT" bash scripts/build_game.sh "$DEMO" -o "$OUT/carllvm" --skip-proof --backend llvm ) > "$OUT/llvm_build.log" 2>&1
    rc=$?
    if [ "$rc" -ne 0 ] || [ ! -x "$OUT/carllvm/phys3d_car" ]; then
        bad "build_game.sh (LLVM) failed for $DEMO (see $OUT/llvm_build.log)"
        tail -12 "$OUT/llvm_build.log" | sed 's/^/   /'
    else
        ( cd "$OUT/llvmrun" && "$OUT/carllvm/phys3d_car" "$OUT/carllvm/game.libyte" --noauto --no-audio --frames "$FRAMES" --sram sram.bin --dump-drawq drawq.bin --aot > run.log 2>&1 )
        rc=$?
        [ "$rc" -eq 0 ] || bad "LLVM AOT car run exited $rc"
        grep -q '^aot: 6/6 fns run as native code' "$OUT/llvmrun/run.log" || bad "LLVM tier did not install 6/6 native fns"
        if check_sram "$OUT/llvmrun/sram.bin" normal > "$OUT/llvmrun/check.txt"; then
            echo "   LLVM AOT:    $(cat "$OUT/llvmrun/check.txt")"
        else
            bad "LLVM SRAM check failed: $(cat "$OUT/llvmrun/check.txt")"
        fi
        cmp -s "$OUT/i/sram.bin" "$OUT/llvmrun/sram.bin" || bad "interpreter and LLVM SRAM outputs differ"
        cmp -s "$OUT/i/drawq.bin" "$OUT/llvmrun/drawq.bin" || bad "interpreter and LLVM drawq outputs differ"
        [ "$fail" -eq 0 ] && echo "   LLVM SRAM/drawq byte-identical to interpreter"
    fi

    # ---- teeth: each corruption must land first, then fail the checker --------
    echo "== 3. sabotage teeth (landed first, then rejected)"
    ( cd "$OUT/cn" && "$GAME" "$CART" --noauto --no-audio --frames "$FRAMES" --sram sram.bin --corrupt-phys-suspension > run.log 2>&1 )
    rc=$?
    [ "$rc" -eq 0 ] || bad "corrupt-suspension run exited $rc"
    sl="$(grep -E '^SABOTAGE phys-suspension ' "$OUT/cn/run.log" | head -1)"
    if [ "$sl" = "SABOTAGE phys-suspension landed" ]; then
        echo "   teeth: $sl"
        if check_sram "$OUT/cn/sram.bin" normal > "$OUT/cn/check.txt"; then
            bad "corrupt-suspension sabotage landed but the gate accepted the SRAM"
        else
            echo "   teeth: corrupt-suspension rejected by the checker ($(head -1 "$OUT/cn/check.txt"))"
        fi
    else
        bad "corrupt-suspension sabotage did not land (got '$sl')"
    fi

    ( cd "$OUT/ct" && "$GAME" "$CART" --noauto --no-audio --frames "$FRAMES" --sram sram.bin --corrupt-phys-throttle > run.log 2>&1 )
    rc=$?
    [ "$rc" -eq 0 ] || bad "corrupt-throttle run exited $rc"
    tl="$(grep -E '^SABOTAGE phys-throttle ' "$OUT/ct/run.log" | head -1)"
    if [ "$tl" = "SABOTAGE phys-throttle landed" ]; then
        echo "   teeth: $tl"
        if check_sram "$OUT/ct/sram.bin" normal > "$OUT/ct/check.txt"; then
            bad "corrupt-throttle sabotage landed but the gate accepted the SRAM"
        else
            echo "   teeth: corrupt-throttle rejected by the checker ($(head -1 "$OUT/ct/check.txt"))"
        fi
    else
        bad "corrupt-throttle sabotage did not land (got '$tl')"
    fi
fi

echo
if [ "$fail" -eq 0 ]; then
    echo "PASS: phys3d_car (pinned car ramp/step/turn/brake, boxes moved/knocked, wall clear, determinism, interp+AOT C+LLVM bit-identical, 2 sabotage teeth)"
else
    echo "FAIL: phys3d_car gate"
fi
exit "$fail"
