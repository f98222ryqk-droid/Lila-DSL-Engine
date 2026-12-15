#!/usr/bin/env bash
# scripts/test_hud_text.sh — Slice C2 gate: full ASCII font, kerning, scale,
# screen-space labels.
#
# Proves:
#   1. demo/phys3d_hud_text.lila (320x240) pins TWO frames (10 and 40): PPM
#      FNV and HUDPIN glyph-plane checksum/ink. Decodes:
#        - screen-space HUD "Hud Lock" (unchanged across 30 frames of camera
#          motion),
#        - world-projected mixed-case "Mixed AV" with kern on (A-V -1 px) and
#          kern off reference (moves with the camera),
#        - scaled "Scale 2x" and "Scale 3x" screen-space labels.
#   2. Full 95-glyph printable ASCII font coverage (0x20..0x7E).
#   3. Interpreter, AOT C and LLVM produce byte-identical PPM and HUDPIN;
#      wasm matches glyph checksum/ink and state hash.
#   4. Two sabotage teeth: --corrupt-hud-glyph (corrupts glyph 'M' in the
#      table) and --corrupt-hud-scale (corrupts scale rounding) print
#      "SABOTAGE ... landed" first, then the gate rejects the frame.
#   5. --hud-text-bench times 5 runs each at scale 1/2/3 and screen-space and
#      prints medians + min/max spread; the gate parses it.
#
#   LILA_GATE_TMP=/path/you/own scripts/test_hud_text.sh
set -u

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT" || exit 2
ZIG="${ZIG:-$HOME/.local/zig/zig}"
OUT="${LILA_GATE_TMP:-/tmp/lila_hud_text}"
rm -rf "$OUT"
mkdir -p "$OUT" || exit 2
LILAC="${LILAC:-$ROOT/compiler/target/release/lilac}"
RUNNER="${RUNNER:-$ROOT/runtime/runner}"
CHECK="scripts/check_hud_text_fb.py"
fail=0
bad() { echo "FAIL: $*"; fail=1; }
check_fb() { python3 "$ROOT/$CHECK" "$@"; }

[ -x "$ZIG" ] || { echo "error: no zig at $ZIG" >&2; exit 2; }
[ -x "$LILAC" ] || { bad "no lilac at $LILAC (cargo build --release)"; }
[ -x "$RUNNER" ] || { bad "no runner at $RUNNER (bash scripts/build_engine.sh mem_mb=2)"; }
command -v node >/dev/null 2>&1 || { bad "node is not installed — wasm leg cannot run"; }

DEMO="demo/phys3d_hud_text.lila"

echo "== 1. build HUD text cart + AOT C and LLVM tiers"
"$LILAC" build "$DEMO" -o "$OUT/hudtext.libyte" > "$OUT/cart_build.log" 2>&1 \
    || bad "lilac build failed (see $OUT/cart_build.log)"
( cd "$ROOT" && ZIG="$ZIG" TMPDIR="$OUT" bash scripts/build_game.sh "$DEMO" -o "$OUT/cgame" --skip-proof ) > "$OUT/c_build.log" 2>&1
rc=$?
if [ "$rc" -ne 0 ] || [ ! -x "$OUT/cgame/phys3d_hud_text" ]; then
    bad "build_game.sh (C) failed (see $OUT/c_build.log)"
    tail -12 "$OUT/c_build.log" | sed 's/^/   /'
fi
( cd "$ROOT" && ZIG="$ZIG" TMPDIR="$OUT" bash scripts/build_game.sh "$DEMO" -o "$OUT/llvmgame" --skip-proof --backend llvm ) > "$OUT/llvm_build.log" 2>&1
rc=$?
if [ "$rc" -ne 0 ] || [ ! -x "$OUT/llvmgame/phys3d_hud_text" ]; then
    bad "build_game.sh (LLVM) failed (see $OUT/llvm_build.log)"
    tail -12 "$OUT/llvm_build.log" | sed 's/^/   /'
fi

if [ "$fail" -eq 0 ]; then
    GAME="$OUT/cgame/phys3d_hud_text"
    CART="$OUT/cgame/game.libyte"
    LGAME="$OUT/llvmgame/phys3d_hud_text"
    LCART="$OUT/llvmgame/game.libyte"

    mkdir -p "$OUT/i" "$OUT/a" "$OUT/llvm" "$OUT/wasm" "$OUT/bench" "$OUT/tglyph" "$OUT/tscale"
    run_leg() {
        leg="$1"; game="$2"; cart="$3"; shift 3
        for f in 10 40; do
            ( cd "$OUT/$leg" && "$game" "$cart" --noauto --no-audio --frames "$f" \
                --state-hash-abi --hud-pin --ppm "f$f.ppm" "$@" > "f$f.log" 2>&1 )
            rc=$?
            [ "$rc" -eq 0 ] || bad "$leg frame $f exited $rc"
        done
    }

    echo "== 2. interpreter / AOT C / LLVM: pinned frames 10 and 40"
    run_leg i "$GAME" "$CART"
    grep -q '^aot: ' "$OUT/i/f10.log" && bad "interpreter pass unexpectedly installed AOT"
    run_leg a "$GAME" "$CART" --aot
    grep -q '^aot: 3/3 fns run as native code' "$OUT/a/f10.log" || bad "AOT C did not install 3/3 native fns"
    grep -q '^aot: 3/3 fns run as native code' "$OUT/a/f40.log" || bad "AOT C frame 40 did not install 3/3 native fns"
    run_leg llvm "$LGAME" "$LCART" --aot
    grep -q '^aot: 3/3 fns run as native code' "$OUT/llvm/f10.log" || bad "LLVM did not install 3/3 native fns"
    grep -q '^aot: 3/3 fns run as native code' "$OUT/llvm/f40.log" || bad "LLVM frame 40 did not install 3/3 native fns"

    for leg in i a llvm; do
        for f in 10 40; do
            if check_fb normal "$f" "$OUT/$leg/f$f.ppm" "$OUT/$leg/f$f.log" > "$OUT/$leg/check$f.txt"; then
                echo "   $leg frame $f: $(cat "$OUT/$leg/check$f.txt")"
            else
                bad "$leg frame $f checker failed: $(cat "$OUT/$leg/check$f.txt")"
            fi
        done
        if check_fb pairs "$OUT/$leg/f10.ppm" "$OUT/$leg/f40.ppm" > "$OUT/$leg/pairs.txt"; then
            echo "   $leg pairs: $(tr '\n' '; ' < "$OUT/$leg/pairs.txt")"
        else
            bad "$leg pairs checker failed: $(cat "$OUT/$leg/pairs.txt")"
        fi
    done
    for f in 10 40; do
        cmp -s "$OUT/i/f$f.ppm" "$OUT/a/f$f.ppm" && echo "   frame $f interpreter / AOT C PPM byte-identical" || bad "frame $f interpreter and AOT C differ"
        cmp -s "$OUT/i/f$f.ppm" "$OUT/llvm/f$f.ppm" && echo "   frame $f interpreter / LLVM PPM byte-identical" || bad "frame $f interpreter and LLVM differ"
    done

    echo "== 3. wasm identity (glyph checksum, ink, state hash)"
    for f in 10 40; do
        node scripts/wasm_hud_frame.mjs "$CART" "$f" > "$OUT/wasm/w$f.txt" 2>&1
        rc=$?
        [ "$rc" -eq 0 ] || bad "wasm run frame $f exited $rc: $(cat "$OUT/wasm/w$f.txt")"
        if check_fb wasm "$f" "$OUT/wasm/w$f.txt" "$OUT/i/f$f.log" > "$OUT/wasm/check$f.txt"; then
            echo "   $(cat "$OUT/wasm/check$f.txt")"
        else
            bad "wasm frame $f checker failed: $(cat "$OUT/wasm/check$f.txt")"
        fi
    done

    echo "== 4. measured label draw cost (--hud-text-bench, 5 runs each)"
    ( cd "$OUT/bench" && "$GAME" "$CART" --noauto --no-audio --frames 10 --hud-text-bench > bench.log 2>&1 )
    rc=$?
    [ "$rc" -eq 0 ] || bad "hud-text-bench run exited $rc"
    if check_fb bench "$OUT/bench/bench.log" > "$OUT/bench/check.txt"; then
        cat "$OUT/bench/check.txt" | sed 's/^/   /'
    else
        bad "hud-text-bench check failed: $(cat "$OUT/bench/check.txt")"
    fi

    echo "== 5. sabotage teeth (landed first, then gate rejection)"
    ( cd "$OUT/tglyph" && "$GAME" "$CART" --noauto --no-audio --frames 10 --hud-pin --ppm f10.ppm --corrupt-hud-glyph > run.log 2>&1 )
    rc=$?
    [ "$rc" -eq 0 ] || bad "corrupt-hud-glyph run exited $rc"
    if grep -q '^SABOTAGE hud-glyph landed$' "$OUT/tglyph/run.log"; then
        echo "   corrupt-hud-glyph: $(grep '^SABOTAGE hud-glyph' "$OUT/tglyph/run.log")"
        if check_fb normal 10 "$OUT/tglyph/f10.ppm" "$OUT/tglyph/run.log" > "$OUT/tglyph/check.txt"; then
            bad "corrupt-hud-glyph tooth survived the gate"
        else
            echo "   corrupt-hud-glyph: gate rejected corrupted output as required"
        fi
    else
        bad "corrupt-hud-glyph sabotage did not land"
    fi
    ( cd "$OUT/tscale" && "$GAME" "$CART" --noauto --no-audio --frames 10 --hud-pin --ppm f10.ppm --corrupt-hud-scale > run.log 2>&1 )
    rc=$?
    [ "$rc" -eq 0 ] || bad "corrupt-hud-scale run exited $rc"
    if grep -q '^SABOTAGE hud-scale landed$' "$OUT/tscale/run.log"; then
        echo "   corrupt-hud-scale: $(grep '^SABOTAGE hud-scale' "$OUT/tscale/run.log")"
        if check_fb normal 10 "$OUT/tscale/f10.ppm" "$OUT/tscale/run.log" > "$OUT/tscale/check.txt"; then
            bad "corrupt-hud-scale tooth survived the gate"
        else
            echo "   corrupt-hud-scale: gate rejected corrupted output as required"
        fi
    else
        bad "corrupt-hud-scale sabotage did not land"
    fi
fi

if [ "$fail" -eq 0 ]; then
    echo "PASS: C2 full font / kerning / scale / screen-space (2 frames pinned, interp/AOT C/LLVM/wasm identical, 2 teeth, bench reported)"
    exit 0
fi
echo "FAILED: C2 HUD text gate"
exit 1
