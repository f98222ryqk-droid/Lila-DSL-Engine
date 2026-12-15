#!/usr/bin/env bash
# scripts/test_phys3d_bodies.sh — A3 gate: dynamic bodies in the 3D world.
#
# Proves, in one run:
#   1. demo/phys3d_bodies.lila on interpreter and AOT C: pinned rest heights,
#      exact rest positions, grounded flags, contact counts, wall bounce vx,
#      first-bounce apex, status/id probes; SRAM, drawq and logs byte-identical.
#   2. the LLVM AOT tier: builds the same cart, runs 3/3 native fns and matches
#      the interpreter SRAM/drawq bytes exactly.
#   3. body capacity: --phys-body-cap 3 refuses the 4th body with status 1 and
#      id -1 on both interpreter and AOT C (byte-identical).
#   4. two sabotage teeth: --corrupt-phys-restitution and --corrupt-phys-sweep
#      must each print SABOTAGE ... landed FIRST, then the checker must reject
#      the corrupted SRAM.
#
#   LILA_GATE_TMP=/path/you/own scripts/test_phys3d_bodies.sh
set -u

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT" || exit 2
ZIG="${ZIG:-$HOME/.local/zig/zig}"
OUT="${LILA_GATE_TMP:-/tmp/lila_phys3d_bodies}"
mkdir -p "$OUT" || exit 2
LILAC="${LILAC:-$ROOT/compiler/target/release/lilac}"

fail=0
bad() { echo "FAIL: $*"; fail=1; }
check_sram() { python3 "$ROOT/scripts/check_phys3d_bodies_sram.py" "$1" "$2"; }

[ -x "$ZIG" ] || { echo "error: no zig at $ZIG" >&2; exit 2; }
[ -x "$LILAC" ] || { bad "no lilac at $LILAC (cargo build --release)"; }

DEMO="demo/phys3d_bodies.lila"
FRAMES=300
CAP_FRAMES=3
mkdir -p "$OUT/i" "$OUT/a" "$OUT/llvmrun" "$OUT/capi" "$OUT/capa" "$OUT/cn" "$OUT/co" || exit 2
rm -rf "$OUT/physgame" "$OUT/physllvm"
mkdir -p "$OUT/i" "$OUT/a" "$OUT/llvmrun" "$OUT/capi" "$OUT/capa" "$OUT/cn" "$OUT/co"

# ---- build + interpreter/AOT C -------------------------------------------------
echo "== 1. cart leg: demo/phys3d_bodies.lila on interpreter and AOT C"
( cd "$ROOT" && ZIG="$ZIG" TMPDIR="$OUT" bash scripts/build_game.sh "$DEMO" -o "$OUT/physgame" --skip-proof ) > "$OUT/game_build.log" 2>&1
rc=$?
if [ "$rc" -ne 0 ] || [ ! -x "$OUT/physgame/phys3d_bodies" ]; then
    bad "build_game.sh (C) failed for $DEMO (see $OUT/game_build.log)"
    tail -12 "$OUT/game_build.log" | sed 's/^/   /'
else
    GAME="$OUT/physgame/phys3d_bodies"
    CART="$OUT/physgame/game.libyte"
    ( cd "$OUT/i" && "$GAME" "$CART" --noauto --no-audio --frames "$FRAMES" --sram sram.bin --dump-drawq drawq.bin > run.log 2>&1 )
    rc=$?
    [ "$rc" -eq 0 ] || bad "interpreter demo run exited $rc"
    grep -q '^aot: .*native code' "$OUT/i/run.log" && bad "interpreter pass unexpectedly installed AOT"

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
    if [ "$rc" -ne 0 ] || [ ! -x "$OUT/physllvm/phys3d_bodies" ]; then
        bad "build_game.sh (LLVM) failed for $DEMO (see $OUT/llvm_build.log)"
        tail -12 "$OUT/llvm_build.log" | sed 's/^/   /'
    else
        ( cd "$OUT/llvmrun" && "$OUT/physllvm/phys3d_bodies" "$OUT/physllvm/game.libyte" --noauto --no-audio --frames "$FRAMES" --sram sram.bin --dump-drawq drawq.bin --aot > run.log 2>&1 )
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

    # ---- capacity refusal ------------------------------------------------------
    echo "== 3. body capacity: --phys-body-cap 3 refuses the 4th body"
    ( cd "$OUT/capi" && "$GAME" "$CART" --noauto --no-audio --frames "$CAP_FRAMES" --phys-body-cap 3 --sram sram.bin > run.log 2>&1 )
    rc=$?
    [ "$rc" -eq 0 ] || bad "interpreter body-cap run exited $rc"
    ( cd "$OUT/capa" && "$GAME" "$CART" --noauto --no-audio --frames "$CAP_FRAMES" --phys-body-cap 3 --sram sram.bin --aot > run.log 2>&1 )
    rc=$?
    [ "$rc" -eq 0 ] || bad "AOT body-cap run exited $rc"
    grep -q '^DIAG: phys body capacity = 3 (--phys-body-cap)$' "$OUT/capi/run.log" || bad "body-cap interpreter did not report capacity 3"
    grep -q '^DIAG: phys body capacity = 3 (--phys-body-cap)$' "$OUT/capa/run.log" || bad "body-cap AOT did not report capacity 3"
    if check_sram "$OUT/capi/sram.bin" cap3 > "$OUT/capi/check.txt"; then
        echo "   capacity (interp): $(cat "$OUT/capi/check.txt")"
    else
        bad "body-cap interpreter SRAM check failed: $(cat "$OUT/capi/check.txt")"
    fi
    if check_sram "$OUT/capa/sram.bin" cap3 > "$OUT/capa/check.txt"; then
        echo "   capacity (AOT):    $(cat "$OUT/capa/check.txt")"
    else
        bad "body-cap AOT SRAM check failed: $(cat "$OUT/capa/check.txt")"
    fi
    cmp -s "$OUT/capi/sram.bin" "$OUT/capa/sram.bin" || bad "body-cap interpreter and AOT SRAM outputs differ"

    # ---- teeth: each corruption must land first, then fail the checker --------
    echo "== 4. sabotage teeth (landed first, then rejected)"
    ( cd "$OUT/cn" && "$GAME" "$CART" --noauto --no-audio --frames "$FRAMES" --sram sram.bin --corrupt-phys-restitution > run.log 2>&1 )
    rc=$?
    [ "$rc" -eq 0 ] || bad "corrupt-restitution run exited $rc"
    rl="$(grep -E '^SABOTAGE phys-restitution ' "$OUT/cn/run.log" | head -1)"
    if [ "$rl" = "SABOTAGE phys-restitution landed" ]; then
        echo "   teeth: $rl"
        if check_sram "$OUT/cn/sram.bin" normal > "$OUT/cn/check.txt"; then
            bad "corrupt-restitution sabotage landed but the gate accepted the SRAM"
        else
            echo "   teeth: corrupt-restitution rejected by the checker ($(head -1 "$OUT/cn/check.txt"))"
        fi
    else
        bad "corrupt-restitution sabotage did not land (got '$rl')"
    fi

    ( cd "$OUT/co" && "$GAME" "$CART" --noauto --no-audio --frames "$FRAMES" --sram sram.bin --corrupt-phys-sweep > run.log 2>&1 )
    rc=$?
    [ "$rc" -eq 0 ] || bad "corrupt-sweep run exited $rc"
    sl="$(grep -E '^SABOTAGE phys-sweep ' "$OUT/co/run.log" | head -1)"
    if [ "$sl" = "SABOTAGE phys-sweep landed" ]; then
        echo "   teeth: $sl"
        if check_sram "$OUT/co/sram.bin" normal > "$OUT/co/check.txt"; then
            bad "corrupt-sweep sabotage landed but the gate accepted the SRAM"
        else
            echo "   teeth: corrupt-sweep rejected by the checker ($(head -1 "$OUT/co/check.txt"))"
        fi
    else
        bad "corrupt-sweep sabotage did not land (got '$sl')"
    fi
fi

echo
if [ "$fail" -eq 0 ]; then
    echo "PASS: phys3d_bodies (pinned rest/contact/grounded/apex, interp+AOT C+LLVM bit-identical, capacity refusal, 2 sabotage teeth)"
else
    echo "FAIL: phys3d_bodies gate"
fi
exit "$fail"
