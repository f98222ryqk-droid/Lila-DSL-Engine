#!/usr/bin/env bash
# scripts/test_phys3d_capsules.sh — A4b gate: capsule–capsule manifolds.
#
# Proves:
#   0. runtime/src/test_phys3d_capsules.zig capsule manifold tests: parallel strips,
#      perpendicular single point, cross-in-middle fallback, contained in
#      radius band, and capsule resting parallel to the ground (no NaN, unit
#      normal, no negative zero, deterministic bits).
#   1. demo/phys3d_capsules.lila on interpreter and AOT C: exact pinned bytes
#      for crossed capsules at rest, flat capsule on a capsule (rest height +
#      grounded + contact count), capsule tipped off a platform edge, rest
#      without jitter, SRAM/drawq/logs byte-identical.
#   2. determinism: running the same cart twice gives identical SRAM.
#   3. LLVM AOT tier installs 3/3 native fns and matches interpreter bytes.
#   4. two sabotage teeth: --corrupt-phys-capsule-normal and
#      --corrupt-phys-capsule-order each print SABOTAGE ... landed FIRST,
#      then the checker rejects the SRAM.
#
#   LILA_GATE_TMP=/path/you/own scripts/test_phys3d_capsules.sh
set -u

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT" || exit 2
ZIG="${ZIG:-$HOME/.local/zig/zig}"
OUT="${LILA_GATE_TMP:-/tmp/lila_phys3d_capsules}"
mkdir -p "$OUT" || exit 2
LILAC="${LILAC:-$ROOT/compiler/target/release/lilac}"

fail=0
bad() { echo "FAIL: $*"; fail=1; }
check_sram() { python3 "$ROOT/scripts/check_phys3d_capsules_sram.py" "$1" "$2"; }

[ -x "$ZIG" ] || { echo "error: no zig at $ZIG" >&2; exit 2; }
[ -x "$LILAC" ] || { bad "no lilac at $LILAC (cargo build --release)"; }

DEMO="demo/phys3d_capsules.lila"
FRAMES=360
rm -rf "$OUT/physgame" "$OUT/physllvm"
mkdir -p "$OUT/i" "$OUT/i2" "$OUT/a" "$OUT/llvmrun" "$OUT/cn" "$OUT/co" || exit 2

# ---- build + interpreter/AOT C -------------------------------------------------
echo "== 1. cart leg: $DEMO on interpreter and AOT C"
( cd "$ROOT" && ZIG="$ZIG" TMPDIR="$OUT" bash scripts/build_game.sh "$DEMO" -o "$OUT/physgame" --skip-proof ) > "$OUT/game_build.log" 2>&1
rc=$?
if [ "$rc" -ne 0 ] || [ ! -x "$OUT/physgame/phys3d_capsules" ]; then
    bad "build_game.sh (C) failed for $DEMO (see $OUT/game_build.log)"
    tail -12 "$OUT/game_build.log" | sed 's/^/   /'
else
    GAME="$OUT/physgame/phys3d_capsules"
    CART="$OUT/physgame/game.libyte"

    ( cd "$OUT/i" && "$GAME" "$CART" --noauto --no-audio --frames "$FRAMES" --sram sram.bin --dump-drawq drawq.bin > run.log 2>&1 )
    rc=$?
    [ "$rc" -eq 0 ] || bad "interpreter demo run exited $rc"
    grep -q '^aot: .*native code' "$OUT/i/run.log" && bad "interpreter pass unexpectedly installed AOT"

    ( cd "$OUT/i2" && "$GAME" "$CART" --noauto --no-audio --frames "$FRAMES" --sram sram.bin --dump-drawq drawq.bin > run.log 2>&1 )
    rc=$?
    [ "$rc" -eq 0 ] || bad "second interpreter demo run exited $rc"
    if cmp -s "$OUT/i/sram.bin" "$OUT/i2/sram.bin"; then
        echo "   determinism: same cart run twice gives identical SRAM (256 B)"
    else
        bad "determinism: same cart run twice produced different SRAM"
    fi

    ( cd "$OUT/a" && "$GAME" "$CART" --noauto --no-audio --frames "$FRAMES" --sram sram.bin --dump-drawq drawq.bin --aot > run.log 2>&1 )
    rc=$?
    [ "$rc" -eq 0 ] || bad "AOT C demo run exited $rc"
    grep -q '^aot: 3/3 fns run as native code' "$OUT/a/run.log" || bad "AOT C tier did not install 3/3 native fns"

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
    ( cd "$ROOT" && ZIG="$ZIG" TMPDIR="$OUT" bash scripts/build_game.sh "$DEMO" -o "$OUT/physllvm" --skip-proof --backend llvm ) > "$OUT/llvm_build.log" 2>&1
    rc=$?
    if [ "$rc" -ne 0 ] || [ ! -x "$OUT/physllvm/phys3d_capsules" ]; then
        bad "build_game.sh (LLVM) failed for $DEMO (see $OUT/llvm_build.log)"
        tail -12 "$OUT/llvm_build.log" | sed 's/^/   /'
    else
        ( cd "$OUT/llvmrun" && "$OUT/physllvm/phys3d_capsules" "$OUT/physllvm/game.libyte" --noauto --no-audio --frames "$FRAMES" --sram sram.bin --dump-drawq drawq.bin --aot > run.log 2>&1 )
        rc=$?
        [ "$rc" -eq 0 ] || bad "LLVM AOT demo run exited $rc"
        grep -q '^aot: 3/3 fns run as native code' "$OUT/llvmrun/run.log" || bad "LLVM tier did not install 3/3 native fns"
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
    ( cd "$OUT/cn" && "$GAME" "$CART" --noauto --no-audio --frames "$FRAMES" --sram sram.bin --corrupt-phys-capsule-normal > run.log 2>&1 )
    rc=$?
    [ "$rc" -eq 0 ] || bad "corrupt-capsule-normal run exited $rc"
    ml="$(grep -E '^SABOTAGE phys-capsule-normal ' "$OUT/cn/run.log" | head -1)"
    if [ "$ml" = "SABOTAGE phys-capsule-normal landed" ]; then
        echo "   teeth: $ml"
        if check_sram "$OUT/cn/sram.bin" normal > "$OUT/cn/check.txt"; then
            bad "corrupt-capsule-normal sabotage landed but the gate accepted the SRAM"
        else
            echo "   teeth: corrupt-capsule-normal rejected by the checker ($(head -1 "$OUT/cn/check.txt"))"
        fi
    else
        bad "corrupt-capsule-normal sabotage did not land (got '$ml')"
    fi

    ( cd "$OUT/co" && "$GAME" "$CART" --noauto --no-audio --frames "$FRAMES" --sram sram.bin --corrupt-phys-capsule-order > run.log 2>&1 )
    rc=$?
    [ "$rc" -eq 0 ] || bad "corrupt-capsule-order run exited $rc"
    wl="$(grep -E '^SABOTAGE phys-capsule-order ' "$OUT/co/run.log" | head -1)"
    if [ "$wl" = "SABOTAGE phys-capsule-order landed" ]; then
        echo "   teeth: $wl"
        if check_sram "$OUT/co/sram.bin" normal > "$OUT/co/check.txt"; then
            bad "corrupt-capsule-order sabotage landed but the gate accepted the SRAM"
        else
            echo "   teeth: corrupt-capsule-order rejected by the checker ($(head -1 "$OUT/co/check.txt"))"
        fi
    else
        bad "corrupt-capsule-order sabotage did not land (got '$wl')"
    fi
fi

echo
if [ "$fail" -eq 0 ]; then
    echo "PASS: phys3d_capsules (pinned crossed/flat/tip rest, determinism, interp+AOT C+LLVM bit-identical, capsule suite, 2 sabotage teeth)"
else
    echo "FAIL: phys3d_capsules gate"
fi
exit "$fail"
