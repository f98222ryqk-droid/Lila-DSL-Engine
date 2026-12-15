#!/usr/bin/env bash
# scripts/test_textured.sh — B1 gate: textured 3D meshes.
#
# Proves:
#   1. demo/phys3d_textured.lila at 60 frames pins the B1 framebuffer
#      checksum, and the default checker / tile / car / plain-mesh probes
#      match the checker script.
#   2. a non-textured mesh in the same scene has identical pixels in the
#      textured frame and in a --tex-flat (untextured) render of that scene.
#   3. interpreter, AOT C and LLVM produce byte-identical framebuffers.
#   4. two sabotage teeth (--corrupt-uv, --corrupt-atlas-sample) print
#      "landed", change the checksum, and the gate rejects them.
#
#   LILA_GATE_TMP=/path/you/own scripts/test_textured.sh
set -u

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT" || exit 2
ZIG="${ZIG:-$HOME/.local/zig/zig}"
OUT="${LILA_GATE_TMP:-/tmp/lila_textured}"
mkdir -p "$OUT" || exit 2
LILAC="${LILAC:-$ROOT/compiler/target/release/lilac}"
CHECK="scripts/check_textured_fb.py"

fail=0
bad() { echo "FAIL: $*"; fail=1; }
check_fb() { python3 "$ROOT/$CHECK" "$@"; }

[ -x "$ZIG" ] || { echo "error: no zig at $ZIG" >&2; exit 2; }
[ -x "$LILAC" ] || { bad "no lilac at $LILAC (cargo build --release)"; }

DEMO="demo/phys3d_textured.lila"
FRAMES=60
rm -rf "$OUT/cgame" "$OUT/llvmgame"
mkdir -p "$OUT/i" "$OUT/a" "$OUT/llvm" "$OUT/flat" "$OUT/cn" "$OUT/cs" || exit 2

echo "== 1. build demo: AOT C and LLVM tiers"
( cd "$ROOT" && ZIG="$ZIG" TMPDIR="$OUT" bash scripts/build_game.sh "$DEMO" -o "$OUT/cgame" --skip-proof ) > "$OUT/c_build.log" 2>&1
rc=$?
if [ "$rc" -ne 0 ] || [ ! -x "$OUT/cgame/phys3d_textured" ]; then
    bad "build_game.sh (C) failed (see $OUT/c_build.log)"
    tail -12 "$OUT/c_build.log" | sed 's/^/   /'
fi
( cd "$ROOT" && ZIG="$ZIG" TMPDIR="$OUT" bash scripts/build_game.sh "$DEMO" -o "$OUT/llvmgame" --skip-proof --backend llvm ) > "$OUT/llvm_build.log" 2>&1
rc=$?
if [ "$rc" -ne 0 ] || [ ! -x "$OUT/llvmgame/phys3d_textured" ]; then
    bad "build_game.sh (LLVM) failed (see $OUT/llvm_build.log)"
    tail -12 "$OUT/llvm_build.log" | sed 's/^/   /'
fi

if [ "$fail" -eq 0 ]; then
    GAME="$OUT/cgame/phys3d_textured"
    CART="$OUT/cgame/game.libyte"
    LGAME="$OUT/llvmgame/phys3d_textured"
    LCART="$OUT/llvmgame/game.libyte"

    echo "== 2. interpreter / AOT C / LLVM byte identity + pinned checksum"
    ( cd "$OUT/i" && "$GAME" "$CART" --noauto --no-audio --frames "$FRAMES" --tex-ppm tex.ppm > run.log 2>&1 )
    rc=$?
    [ "$rc" -eq 0 ] || bad "interpreter run exited $rc"
    grep -q '^aot: .*native code' "$OUT/i/run.log" && bad "interpreter pass unexpectedly installed AOT"

    ( cd "$OUT/a" && "$GAME" "$CART" --noauto --no-audio --frames "$FRAMES" --aot --tex-ppm tex.ppm > run.log 2>&1 )
    rc=$?
    [ "$rc" -eq 0 ] || bad "AOT C run exited $rc"
    grep -q '^aot: 6/6 fns run as native code' "$OUT/a/run.log" || bad "AOT C did not install 6/6 native fns"

    ( cd "$OUT/llvm" && "$LGAME" "$LCART" --noauto --no-audio --frames "$FRAMES" --aot --tex-ppm tex.ppm > run.log 2>&1 )
    rc=$?
    [ "$rc" -eq 0 ] || bad "LLVM AOT run exited $rc"
    grep -q '^aot: 6/6 fns run as native code' "$OUT/llvm/run.log" || bad "LLVM did not install 6/6 native fns"

    for leg in i a llvm; do
        if check_fb normal "$OUT/$leg/tex.ppm" "$OUT/$leg/run.log" > "$OUT/$leg/check.txt"; then
            echo "   $leg: $(cat "$OUT/$leg/check.txt")"
        else
            bad "$leg checker failed: $(cat "$OUT/$leg/check.txt")"
        fi
    done
    cmp -s "$OUT/i/tex.ppm" "$OUT/a/tex.ppm" && echo "   interpreter / AOT C framebuffers byte-identical ($(wc -c < "$OUT/i/tex.ppm") B)" || bad "interpreter and AOT C framebuffers differ"
    cmp -s "$OUT/i/tex.ppm" "$OUT/llvm/tex.ppm" && echo "   interpreter / LLVM framebuffers byte-identical" || bad "interpreter and LLVM framebuffers differ"

    echo "== 3. non-textured mesh equivalence in --tex-flat render"
    ( cd "$OUT/flat" && "$GAME" "$CART" --noauto --no-audio --frames "$FRAMES" --tex-ppm tex.ppm --tex-flat > run.log 2>&1 )
    rc=$?
    [ "$rc" -eq 0 ] || bad "flat run exited $rc"
    if check_fb flat "$OUT/i/tex.ppm" "$OUT/flat/tex.ppm" "$OUT/flat/run.log" > "$OUT/flat/check.txt"; then
        echo "   $(cat "$OUT/flat/check.txt")"
    else
        bad "flat equivalence check failed: $(cat "$OUT/flat/check.txt")"
    fi

    echo "== 4. sabotage teeth (landed first, then rejected by the gate)"
    ( cd "$OUT/cn" && "$GAME" "$CART" --noauto --no-audio --frames "$FRAMES" --tex-ppm tex.ppm --corrupt-uv > run.log 2>&1 )
    rc=$?
    [ "$rc" -eq 0 ] || bad "corrupt-uv run exited $rc"
    if grep -q '^SABOTAGE corrupt-uv landed$' "$OUT/cn/run.log"; then
        echo "   corrupt-uv: $(grep '^SABOTAGE corrupt-uv' "$OUT/cn/run.log")"
        if check_fb normal "$OUT/cn/tex.ppm" "$OUT/cn/run.log" > "$OUT/cn/check.txt"; then
            bad "corrupt-uv tooth survived the gate"
        else
            echo "   corrupt-uv: gate rejected corrupted framebuffer as required"
        fi
    else
        bad "corrupt-uv sabotage did not land"
    fi

    ( cd "$OUT/cs" && "$GAME" "$CART" --noauto --no-audio --frames "$FRAMES" --tex-ppm tex.ppm --corrupt-atlas-sample > run.log 2>&1 )
    rc=$?
    [ "$rc" -eq 0 ] || bad "corrupt-atlas-sample run exited $rc"
    if grep -q '^SABOTAGE corrupt-atlas-sample landed$' "$OUT/cs/run.log"; then
        echo "   corrupt-atlas-sample: $(grep '^SABOTAGE corrupt-atlas-sample' "$OUT/cs/run.log")"
        if check_fb normal "$OUT/cs/tex.ppm" "$OUT/cs/run.log" > "$OUT/cs/check.txt"; then
            bad "corrupt-atlas-sample tooth survived the gate"
        else
            echo "   corrupt-atlas-sample: gate rejected corrupted framebuffer as required"
        fi
    else
        bad "corrupt-atlas-sample sabotage did not land"
    fi
fi

if [ "$fail" -eq 0 ]; then
    echo "PASS: B1 textured meshes (pinned checksum, checker probes, plain-mesh equivalence, interp/AOT C/LLVM byte-identical, 2 teeth)"
    exit 0
fi
echo "FAILED: B1 textured mesh gate"
exit 1
