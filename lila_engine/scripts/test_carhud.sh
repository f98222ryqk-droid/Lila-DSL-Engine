#!/usr/bin/env bash
# scripts/test_carhud.sh — Slice C3 gate: a live HUD on the moving 3D car scene.
#
# Proves:
#   1. demo/phys3d_carhud.lila (320x240) pins THREE frames (60, 120, 300):
#      PPM present-tail FNV-1a and HUDPIN glyph-plane checksum/ink. Decodes
#      the dynamic "Speed NNN" and "Frame NNN" lines, matches the speed
#      integer against the chassis velocity saved to SRAM at that frame,
#      proves the 2x "Over Limit" warning is absent at low speed (60/300)
#      and present at high speed (120), and decodes the world-projected
#      "Box" label attached to the green sign box.
#   2. Screen-space proof: the HUD prefix block keeps the same anchor across
#      all three pinned frames while the world label moves across the view.
#   3. Interpreter, AOT C and LLVM produce byte-identical PPM, SRAM and HUD
#      checksums; wasm matches HUD checksum/ink and the state hash.
#   4. Two sabotage teeth: --corrupt-carhud-speed (freezes "Speed ..." to a
#      constant) and --corrupt-carhud-anchor (moves screen-space anchors one
#      pixel) print "SABOTAGE ... landed" first, then the gate rejects.
#   5. Cost leg: full-frame HUD on vs HUD off on the same 300 frames, median
#      of 5 runs with spread, on the car scene and the flat scene; prints the
#      delta over the flat scene. --carhud-bench drives it.
#
#   LILA_GATE_TMP=/path/you/own scripts/test_carhud.sh
set -u

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT" || exit 2
ZIG="${ZIG:-$HOME/.local/zig/zig}"
OUT="${LILA_GATE_TMP:-/tmp/lila_carhud}"
rm -rf "$OUT"
mkdir -p "$OUT" || exit 2
LILAC="${LILAC:-$ROOT/compiler/target/release/lilac}"
RUNNER="${RUNNER:-$ROOT/runtime/runner}"
CHECK="scripts/check_carhud_fb.py"
fail=0
bad() { echo "FAIL: $*"; fail=1; }
check_fb() { python3 "$ROOT/$CHECK" "$@"; }

[ -x "$ZIG" ] || { echo "error: no zig at $ZIG" >&2; exit 2; }
[ -x "$LILAC" ] || { bad "no lilac at $LILAC (cargo build --release)"; }
[ -x "$RUNNER" ] || { bad "no runner at $RUNNER (bash scripts/build_engine.sh mem_mb=2)"; }
command -v node >/dev/null 2>&1 || { bad "node is not installed — wasm leg cannot run"; }

DEMO="demo/phys3d_carhud.lila"
FLAT_DEMO="demo/phys3d_hud_text.lila"
CARTS="60 120 300"

echo "== 1. build carhud cart + AOT C and LLVM tiers (and flat bench cart)"
"$LILAC" build "$DEMO" -o "$OUT/carhud.libyte" > "$OUT/cart_build.log" 2>&1 \
    || bad "lilac build failed (see $OUT/cart_build.log)"
"$LILAC" build "$FLAT_DEMO" -o "$OUT/flat.libyte" > "$OUT/flat_build.log" 2>&1 \
    || bad "flat cart build failed (see $OUT/flat_build.log)"
( cd "$ROOT" && ZIG="$ZIG" TMPDIR="$OUT" bash scripts/build_game.sh "$DEMO" -o "$OUT/cgame" --skip-proof ) > "$OUT/c_build.log" 2>&1
rc=$?
if [ "$rc" -ne 0 ] || [ ! -x "$OUT/cgame/phys3d_carhud" ]; then
    bad "build_game.sh (C) failed (see $OUT/c_build.log)"
    tail -12 "$OUT/c_build.log" | sed 's/^/   /'
fi
( cd "$ROOT" && ZIG="$ZIG" TMPDIR="$OUT" bash scripts/build_game.sh "$DEMO" -o "$OUT/llvmgame" --skip-proof --backend llvm ) > "$OUT/llvm_build.log" 2>&1
rc=$?
if [ "$rc" -ne 0 ] || [ ! -x "$OUT/llvmgame/phys3d_carhud" ]; then
    bad "build_game.sh (LLVM) failed (see $OUT/llvm_build.log)"
    tail -12 "$OUT/llvm_build.log" | sed 's/^/   /'
fi

if [ "$fail" -eq 0 ]; then
    GAME="$OUT/cgame/phys3d_carhud"
    CART="$OUT/cgame/game.libyte"
    LGAME="$OUT/llvmgame/phys3d_carhud"
    LCART="$OUT/llvmgame/game.libyte"

    mkdir -p "$OUT/i" "$OUT/a" "$OUT/llvm" "$OUT/wasm" "$OUT/bench" "$OUT/tspeed" "$OUT/tanchor"
    run_leg() {
        leg="$1"; game="$2"; cart="$3"; shift 3
        for f in $CARTS; do
            ( cd "$OUT/$leg" && "$game" "$cart" --noauto --no-audio --frames "$f" \
                --sram "sram$f.bin" --state-hash-abi --hud-pin --ppm "f$f.ppm" "$@" > "f$f.log" 2>&1 )
            rc=$?
            [ "$rc" -eq 0 ] || bad "$leg frame $f exited $rc"
        done
    }

    echo "== 2. interpreter / AOT C / LLVM: pinned frames 60, 120, 300"
    run_leg i "$GAME" "$CART"
    grep -q '^aot: ' "$OUT/i/f60.log" && bad "interpreter pass unexpectedly installed AOT"
    run_leg a "$GAME" "$CART" --aot
    for f in $CARTS; do
        grep -q '^aot: 6/6 fns run as native code' "$OUT/a/f$f.log" || bad "AOT C frame $f did not install 6/6 native fns"
    done
    run_leg llvm "$LGAME" "$LCART" --aot
    for f in $CARTS; do
        grep -q '^aot: 6/6 fns run as native code' "$OUT/llvm/f$f.log" || bad "LLVM frame $f did not install 6/6 native fns"
    done

    for leg in i a llvm; do
        for f in $CARTS; do
            if check_fb normal "$f" "$OUT/$leg/f$f.ppm" "$OUT/$leg/f$f.log" "$OUT/$leg/sram$f.bin" > "$OUT/$leg/check$f.txt"; then
                echo "   $leg $(cat "$OUT/$leg/check$f.txt")"
            else
                bad "$leg frame $f checker failed: $(cat "$OUT/$leg/check$f.txt")"
            fi
        done
        if check_fb pairs "$OUT/$leg/f60.ppm" "$OUT/$leg/f120.ppm" "$OUT/$leg/f300.ppm" > "$OUT/$leg/pairs.txt"; then
            while IFS= read -r line; do echo "   $leg $line"; done < "$OUT/$leg/pairs.txt"
        else
            bad "$leg pairs checker failed: $(cat "$OUT/$leg/pairs.txt")"
        fi
    done
    for f in $CARTS; do
        cmp -s "$OUT/i/f$f.ppm" "$OUT/a/f$f.ppm" && echo "   frame $f interpreter / AOT C PPM byte-identical" || bad "frame $f interpreter and AOT C PPM differ"
        cmp -s "$OUT/i/f$f.ppm" "$OUT/llvm/f$f.ppm" && echo "   frame $f interpreter / LLVM PPM byte-identical" || bad "frame $f interpreter and LLVM PPM differ"
        cmp -s "$OUT/i/sram$f.bin" "$OUT/a/sram$f.bin" && echo "   frame $f interpreter / AOT C SRAM byte-identical" || bad "frame $f interpreter and AOT C SRAM differ"
        cmp -s "$OUT/i/sram$f.bin" "$OUT/llvm/sram$f.bin" && echo "   frame $f interpreter / LLVM SRAM byte-identical" || bad "frame $f interpreter and LLVM SRAM differ"
    done

    echo "== 3. wasm identity (HUD checksum, ink, state hash)"
    for f in $CARTS; do
        node scripts/wasm_hud_frame.mjs "$CART" "$f" > "$OUT/wasm/w$f.txt" 2>&1
        rc=$?
        [ "$rc" -eq 0 ] || bad "wasm run frame $f exited $rc: $(cat "$OUT/wasm/w$f.txt")"
        if check_fb wasm "$f" "$OUT/wasm/w$f.txt" "$OUT/i/f$f.log" > "$OUT/wasm/check$f.txt"; then
            echo "   $(cat "$OUT/wasm/check$f.txt")"
        else
            bad "wasm frame $f checker failed: $(cat "$OUT/wasm/check$f.txt")"
        fi
    done

    echo "== 4. measured HUD cost (--carhud-bench, 300 frames, 5 runs each)"
    ( cd "$OUT/bench" && "$GAME" "$CART" --noauto --no-audio --frames 300 --carhud-bench > carhud_bench.log 2>&1 )
    rc=$?
    [ "$rc" -eq 0 ] || bad "carhud-bench run exited $rc"
    ( cd "$OUT/bench" && "$RUNNER" "$OUT/flat.libyte" --noauto --no-audio --frames 300 --carhud-bench > flat_bench.log 2>&1 )
    rc=$?
    [ "$rc" -eq 0 ] || bad "flat carhud-bench run exited $rc"
    if check_fb bench "$OUT/bench/carhud_bench.log" "$OUT/bench/flat_bench.log" > "$OUT/bench/check.txt"; then
        while IFS= read -r line; do echo "   $line"; done < "$OUT/bench/check.txt"
    else
        bad "carhud-bench check failed: $(cat "$OUT/bench/check.txt")"
    fi

    echo "== 5. sabotage teeth (landed first, then gate rejection)"
    ( cd "$OUT/tspeed" && "$GAME" "$CART" --noauto --no-audio --frames 120 \
        --sram sram.bin --hud-pin --ppm f120.ppm --corrupt-carhud-speed > run.log 2>&1 )
    rc=$?
    [ "$rc" -eq 0 ] || bad "corrupt-carhud-speed run exited $rc"
    if grep -q '^SABOTAGE carhud-speed landed$' "$OUT/tspeed/run.log"; then
        echo "   $(grep '^SABOTAGE carhud-speed' "$OUT/tspeed/run.log")"
        if check_fb normal 120 "$OUT/tspeed/f120.ppm" "$OUT/tspeed/run.log" "$OUT/tspeed/sram.bin" > "$OUT/tspeed/check.txt"; then
            bad "corrupt-carhud-speed tooth survived the gate"
        else
            echo "   corrupt-carhud-speed: gate rejected corrupted output as required"
        fi
    else
        bad "corrupt-carhud-speed sabotage did not land"
    fi
    ( cd "$OUT/tanchor" && "$GAME" "$CART" --noauto --no-audio --frames 60 \
        --sram sram.bin --hud-pin --ppm f60.ppm --corrupt-carhud-anchor > run.log 2>&1 )
    rc=$?
    [ "$rc" -eq 0 ] || bad "corrupt-carhud-anchor run exited $rc"
    if grep -q '^SABOTAGE carhud-anchor landed$' "$OUT/tanchor/run.log"; then
        echo "   $(grep '^SABOTAGE carhud-anchor' "$OUT/tanchor/run.log")"
        if check_fb normal 60 "$OUT/tanchor/f60.ppm" "$OUT/tanchor/run.log" "$OUT/tanchor/sram.bin" > "$OUT/tanchor/check.txt"; then
            bad "corrupt-carhud-anchor tooth survived the gate"
        else
            echo "   corrupt-carhud-anchor: gate rejected corrupted output as required"
        fi
    else
        bad "corrupt-carhud-anchor sabotage did not land"
    fi
fi

if [ "$fail" -eq 0 ]; then
    echo "PASS: C3 car HUD (3 frames pinned, speed matches physics, 2x warning conditional, screen HUD fixed while world label moves, interp/AOT C/LLVM/wasm identical, 2 teeth, cost reported)"
    exit 0
fi
echo "FAILED: C3 car HUD gate"
exit 1
