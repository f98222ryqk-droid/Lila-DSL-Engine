#!/usr/bin/env bash
# scripts/test_hud.sh — Slice C1 gate: runtime string buffer / dynamic labels.
#
# Proves:
#   1. demo/phys3d_hud.lila (320x240) pins TWO frames (10 and 35): the PPM
#      present-tail framebuffer FNV and the HUDPIN glyph-plane checksum, and
#      decodes the three 5x7 labels ("FRAME 000 LIVE" static, "FRAME NNN
#      LIVE" live from OutArena .strings, "DATA" from a global u32 array).
#   2. The static and extra-data labels are frozen across frames while the
#      live numeric label changes (a wrong buffer is a wrong picture).
#   3. Interpreter, AOT C and LLVM produce byte-identical framebuffers and
#      identical HUDPIN checksums; wasm matches both glyph checksum/ink and
#      the state hash.
#   4. Two sabotage teeth: --corrupt-str-len (length byte) and
#      --corrupt-str-int (integer-to-decimal routine) print
#      "SABOTAGE ... landed" FIRST, then the gate rejects the bad frame.
#   5. --hud-bench times 5 runs of the real drawLabelGlyphs on a static vs a
#      dynamic label and prints medians and min/max spread; the gate parses it.
#
#   LILA_GATE_TMP=/path/you/own scripts/test_hud.sh
set -u

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT" || exit 2
ZIG="${ZIG:-$HOME/.local/zig/zig}"
OUT="${LILA_GATE_TMP:-/tmp/lila_hud}"
rm -rf "$OUT"
mkdir -p "$OUT" || exit 2
LILAC="${LILAC:-$ROOT/compiler/target/release/lilac}"
RUNNER="${RUNNER:-$ROOT/runtime/runner}"
CHECK="scripts/check_hud_fb.py"
fail=0
bad() { echo "FAIL: $*"; fail=1; }
check_fb() { python3 "$ROOT/$CHECK" "$@"; }

[ -x "$ZIG" ] || { echo "error: no zig at $ZIG" >&2; exit 2; }
[ -x "$LILAC" ] || { bad "no lilac at $LILAC (cargo build --release)"; }
[ -x "$RUNNER" ] || { bad "no runner at $RUNNER (bash scripts/build_engine.sh mem_mb=2)"; }
command -v node >/dev/null 2>&1 || { bad "node is not installed — wasm leg cannot run"; }

DEMO="demo/phys3d_hud.lila"

echo "== 1. build HUD cart + AOT C and LLVM tiers"
"$LILAC" build "$DEMO" -o "$OUT/hud.libyte" > "$OUT/cart_build.log" 2>&1 \
    || bad "lilac build failed (see $OUT/cart_build.log)"
( cd "$ROOT" && ZIG="$ZIG" TMPDIR="$OUT" bash scripts/build_game.sh "$DEMO" -o "$OUT/cgame" --skip-proof ) > "$OUT/c_build.log" 2>&1
rc=$?
if [ "$rc" -ne 0 ] || [ ! -x "$OUT/cgame/phys3d_hud" ]; then
    bad "build_game.sh (C) failed (see $OUT/c_build.log)"
    tail -12 "$OUT/c_build.log" | sed 's/^/   /'
fi
( cd "$ROOT" && ZIG="$ZIG" TMPDIR="$OUT" bash scripts/build_game.sh "$DEMO" -o "$OUT/llvmgame" --skip-proof --backend llvm ) > "$OUT/llvm_build.log" 2>&1
rc=$?
if [ "$rc" -ne 0 ] || [ ! -x "$OUT/llvmgame/phys3d_hud" ]; then
    bad "build_game.sh (LLVM) failed (see $OUT/llvm_build.log)"
    tail -12 "$OUT/llvm_build.log" | sed 's/^/   /'
fi

if [ "$fail" -eq 0 ]; then
    GAME="$OUT/cgame/phys3d_hud"
    CART="$OUT/cgame/game.libyte"
    LGAME="$OUT/llvmgame/phys3d_hud"
    LCART="$OUT/llvmgame/game.libyte"

    mkdir -p "$OUT/i" "$OUT/a" "$OUT/llvm" "$OUT/wasm" "$OUT/bench" "$OUT/tlen" "$OUT/tint"
    run_leg() {
        leg="$1"; game="$2"; cart="$3"; shift 3
        for f in 10 35; do
            ( cd "$OUT/$leg" && "$game" "$cart" --noauto --no-audio --frames "$f" \
                --state-hash-abi --hud-pin --ppm "f$f.ppm" "$@" > "f$f.log" 2>&1 )
            rc=$?
            [ "$rc" -eq 0 ] || bad "$leg frame $f exited $rc"
        done
    }

    echo "== 2. interpreter / AOT C / LLVM: pinned frames 10 and 35"
    run_leg i "$GAME" "$CART"
    grep -q '^aot: ' "$OUT/i/f10.log" && bad "interpreter pass unexpectedly installed AOT"
    run_leg a "$GAME" "$CART" --aot
    grep -q '^aot: 3/3 fns run as native code' "$OUT/a/f10.log" || bad "AOT C did not install 3/3 native fns"
    grep -q '^aot: 3/3 fns run as native code' "$OUT/a/f35.log" || bad "AOT C frame 35 did not install 3/3 native fns"
    run_leg llvm "$LGAME" "$LCART" --aot
    grep -q '^aot: 3/3 fns run as native code' "$OUT/llvm/f10.log" || bad "LLVM did not install 3/3 native fns"
    grep -q '^aot: 3/3 fns run as native code' "$OUT/llvm/f35.log" || bad "LLVM frame 35 did not install 3/3 native fns"

    for leg in i a llvm; do
        for f in 10 35; do
            if check_fb normal "$f" "$OUT/$leg/f$f.ppm" "$OUT/$leg/f$f.log" > "$OUT/$leg/check$f.txt"; then
                echo "   $leg frame $f: $(cat "$OUT/$leg/check$f.txt")"
            else
                bad "$leg frame $f checker failed: $(cat "$OUT/$leg/check$f.txt")"
            fi
        done
        if check_fb pairs "$OUT/$leg/f10.ppm" "$OUT/$leg/f35.ppm" > "$OUT/$leg/pairs.txt"; then
            echo "   $leg pairs: $(tr '\n' '; ' < "$OUT/$leg/pairs.txt")"
        else
            bad "$leg pairs checker failed: $(cat "$OUT/$leg/pairs.txt")"
        fi
    done
    for f in 10 35; do
        cmp -s "$OUT/i/f$f.ppm" "$OUT/a/f$f.ppm" && echo "   frame $f interpreter / AOT C PPM byte-identical" || bad "frame $f interpreter and AOT C differ"
        cmp -s "$OUT/i/f$f.ppm" "$OUT/llvm/f$f.ppm" && echo "   frame $f interpreter / LLVM PPM byte-identical" || bad "frame $f interpreter and LLVM differ"
    done

    echo "== 3. wasm identity (glyph checksum, ink, state hash)"
    for f in 10 35; do
        node scripts/wasm_hud_frame.mjs "$CART" "$f" > "$OUT/wasm/w$f.txt" 2>&1
        rc=$?
        [ "$rc" -eq 0 ] || bad "wasm run frame $f exited $rc: $(cat "$OUT/wasm/w$f.txt")"
        if check_fb wasm "$f" "$OUT/wasm/w$f.txt" "$OUT/i/f$f.log" > "$OUT/wasm/check$f.txt"; then
            echo "   $(cat "$OUT/wasm/check$f.txt")"
        else
            bad "wasm frame $f checker failed: $(cat "$OUT/wasm/check$f.txt")"
        fi
    done

    echo "== 4. measured label draw cost (--hud-bench, 5 runs each)"
    ( cd "$OUT/bench" && "$GAME" "$CART" --noauto --no-audio --frames 10 --hud-bench > bench.log 2>&1 )
    rc=$?
    [ "$rc" -eq 0 ] || bad "hud-bench run exited $rc"
    if check_fb bench "$OUT/bench/bench.log" > "$OUT/bench/check.txt"; then
        cat "$OUT/bench/check.txt"
    else
        bad "hud-bench check failed: $(cat "$OUT/bench/check.txt")"
    fi

    echo "== 5. sabotage teeth (landed first, then gate rejection)"
    ( cd "$OUT/tlen" && "$GAME" "$CART" --noauto --no-audio --frames 10 --hud-pin --ppm f10.ppm --corrupt-str-len > run.log 2>&1 )
    rc=$?
    [ "$rc" -eq 0 ] || bad "corrupt-str-len run exited $rc"
    if grep -q '^SABOTAGE str-len landed$' "$OUT/tlen/run.log"; then
        echo "   corrupt-str-len: $(grep '^SABOTAGE str-len' "$OUT/tlen/run.log")"
        if check_fb normal 10 "$OUT/tlen/f10.ppm" "$OUT/tlen/run.log" > "$OUT/tlen/check.txt"; then
            bad "corrupt-str-len tooth survived the gate"
        else
            echo "   corrupt-str-len: gate rejected corrupted output as required"
        fi
    else
        bad "corrupt-str-len sabotage did not land"
    fi
    ( cd "$OUT/tint" && "$GAME" "$CART" --noauto --no-audio --frames 10 --hud-pin --ppm f10.ppm --corrupt-str-int > run.log 2>&1 )
    rc=$?
    [ "$rc" -eq 0 ] || bad "corrupt-str-int run exited $rc"
    if grep -q '^SABOTAGE str-int landed$' "$OUT/tint/run.log"; then
        echo "   corrupt-str-int: $(grep '^SABOTAGE str-int' "$OUT/tint/run.log")"
        if check_fb normal 10 "$OUT/tint/f10.ppm" "$OUT/tint/run.log" > "$OUT/tint/check.txt"; then
            bad "corrupt-str-int tooth survived the gate"
        else
            echo "   corrupt-str-int: gate rejected corrupted output as required"
        fi
    else
        bad "corrupt-str-int sabotage did not land"
    fi
fi

if [ "$fail" -eq 0 ]; then
    echo "PASS: C1 runtime string buffer / dynamic labels (2 frames pinned, interp/AOT C/LLVM/wasm identical, 2 teeth, bench reported)"
    exit 0
fi
echo "FAILED: C1 dynamic HUD gate"
exit 1
