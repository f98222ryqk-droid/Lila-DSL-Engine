#!/usr/bin/env bash
# scripts/test_scene.sh — B3 gate: textured 3D scene, mode 3 perf, teeth.
#
# Proves:
#   1. B1 gate pin is unchanged (0xF4223339A90502C7) and B2 gate is unchanged
#      (nearest/bilinear/mips pins checked by test_textured_mips.sh).
#   2. demo/phys3d_scene.lila pins three framebuffers separately:
#      nearest (frames 15), bilinear (frames 30), mode 3 (frames 60).
#   3. Interpreter, AOT C, LLVM and wasm are byte-identical for mode 3.
#   4. Perf leg (mode 3 only): median of 5 runs is under 1.5 ms over flat AND
#      at least 2x faster than mode 2 (frames 45) on the same scene.  This
#      leg is not loosened; a miss fails the gate and is reported.
#   5. Two sabotage teeth (--corrupt-lod-tri, --corrupt-scene-tile) print
#      "landed" first, then the gate rejects the corrupted framebuffer.
#
#   LILA_GATE_TMP=/path/you/own scripts/test_scene.sh
set -u

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT" || exit 2
ZIG="${ZIG:-$HOME/.local/zig/zig}"
OUT="${LILA_GATE_TMP:-/tmp/lila_scene}"
rm -rf "$OUT"
mkdir -p "$OUT" || exit 2
LILAC="${LILAC:-$ROOT/compiler/target/release/lilac}"
RUNNER="${RUNNER:-$ROOT/runtime/runner}"
CHECK="scripts/check_scene_fb.py"
fail=0
bad() { echo "FAIL: $*"; fail=1; }

[ -x "$ZIG" ] || { echo "error: no zig at $ZIG" >&2; exit 2; }
[ -x "$LILAC" ] || { bad "no lilac at $LILAC (cargo build --release)"; }
[ -x "$RUNNER" ] || { bad "no runner at $RUNNER (bash scripts/build_engine.sh mem_mb=2)"; }
command -v node >/dev/null 2>&1 || { bad "node is not installed — wasm leg cannot run"; }

DEMO="demo/phys3d_scene.lila"

if [ "$fail" -eq 0 ]; then
    echo "== 1. build scene cart and AOT C / LLVM tiers"
    "$LILAC" build "$DEMO" -o "$OUT/scene.libyte" > "$OUT/cart_build.log" 2>&1 \
        || bad "scene cart build failed"
    mkdir -p "$OUT/cgame" "$OUT/llvmgame"
    ( cd "$ROOT" && ZIG="$ZIG" TMPDIR="$OUT" bash scripts/build_game.sh "$DEMO" -o "$OUT/cgame" --skip-proof ) > "$OUT/c_build.log" 2>&1
    rc=$?
    if [ "$rc" -ne 0 ] || [ ! -x "$OUT/cgame/phys3d_scene" ]; then
        bad "build_game.sh (C) failed (see $OUT/c_build.log)"
        tail -12 "$OUT/c_build.log" | sed 's/^/   /'
    fi
    ( cd "$ROOT" && ZIG="$ZIG" TMPDIR="$OUT" bash scripts/build_game.sh "$DEMO" -o "$OUT/llvmgame" --skip-proof --backend llvm ) > "$OUT/llvm_build.log" 2>&1
    rc=$?
    if [ "$rc" -ne 0 ] || [ ! -x "$OUT/llvmgame/phys3d_scene" ]; then
        bad "build_game.sh (LLVM) failed (see $OUT/llvm_build.log)"
        tail -12 "$OUT/llvm_build.log" | sed 's/^/   /'
    fi
fi

if [ "$fail" -eq 0 ]; then
    GAME="$OUT/cgame/phys3d_scene"
    CART="$OUT/cgame/game.libyte"
    LGAME="$OUT/llvmgame/phys3d_scene"
    LCART="$OUT/llvmgame/game.libyte"

    echo "== 2. three pinned scene framebuffers (interpreter)"
    for entry in "nearest 15" "bilinear 30" "mode3 60"; do
        set -- $entry
        mode="$1"
        frames="$2"
        mkdir -p "$OUT/$mode/i"
        ( cd "$OUT/$mode/i" && "$GAME" "$CART" --noauto --no-audio --frames "$frames" --tex-ppm tex.ppm > run.log 2>&1 )
        rc=$?
        [ "$rc" -eq 0 ] || bad "$mode interpreter run exited $rc"
        grep -q '^aot: .*native code' "$OUT/$mode/i/run.log" && bad "$mode interpreter pass unexpectedly installed AOT"
        if python3 "$CHECK" normal "$mode" "$OUT/$mode/i/tex.ppm" "$OUT/$mode/i/run.log" > "$OUT/$mode/i/check.txt" 2>&1; then
            echo "   $mode/i: $(cat "$OUT/$mode/i/check.txt")"
        else
            bad "$mode/i checker failed: $(cat "$OUT/$mode/i/check.txt")"
        fi
    done

    echo "== 3. mode 3: interpreter / AOT C / LLVM / wasm byte-identical"
    mkdir -p "$OUT/mode3/a" "$OUT/mode3/llvm"
    ( cd "$OUT/mode3/a" && "$GAME" "$CART" --noauto --no-audio --frames 60 --aot --tex-ppm tex.ppm > run.log 2>&1 )
    rc=$?
    [ "$rc" -eq 0 ] || bad "mode3 AOT C run exited $rc"
    grep -q '^aot: 3/3 fns run as native code' "$OUT/mode3/a/run.log" || bad "mode3 AOT C did not install 3/3 native fns"
    if python3 "$CHECK" normal mode3 "$OUT/mode3/a/tex.ppm" "$OUT/mode3/a/run.log" > "$OUT/mode3/a/check.txt" 2>&1; then
        echo "   mode3/a: $(cat "$OUT/mode3/a/check.txt")"
    else
        bad "mode3/a checker failed: $(cat "$OUT/mode3/a/check.txt")"
    fi

    ( cd "$OUT/mode3/llvm" && "$LGAME" "$LCART" --noauto --no-audio --frames 60 --aot --tex-ppm tex.ppm > run.log 2>&1 )
    rc=$?
    [ "$rc" -eq 0 ] || bad "mode3 LLVM run exited $rc"
    grep -q '^aot: 3/3 fns run as native code' "$OUT/mode3/llvm/run.log" || bad "mode3 LLVM did not install 3/3 native fns"
    if python3 "$CHECK" normal mode3 "$OUT/mode3/llvm/tex.ppm" "$OUT/mode3/llvm/run.log" > "$OUT/mode3/llvm/check.txt" 2>&1; then
        echo "   mode3/llvm: $(cat "$OUT/mode3/llvm/check.txt")"
    else
        bad "mode3/llvm checker failed: $(cat "$OUT/mode3/llvm/check.txt")"
    fi

    cmp -s "$OUT/mode3/i/tex.ppm" "$OUT/mode3/a/tex.ppm" && echo "   mode3: interpreter / AOT C framebuffers byte-identical" || bad "mode3 interpreter and AOT C framebuffers differ"
    cmp -s "$OUT/mode3/i/tex.ppm" "$OUT/mode3/llvm/tex.ppm" && echo "   mode3: interpreter / LLVM framebuffers byte-identical" || bad "mode3 interpreter and LLVM framebuffers differ"

    wasm_log="$OUT/mode3/wasm.log"
    if node scripts/wasm_tex_frame.mjs "$CART" 60 > "$wasm_log" 2>&1; then
        want="4EA5221FC61275D5"
        wline=$(grep '^TEXWASM ' "$wasm_log" | head -1)
        wc=$(printf '%s\n' "$wline" | grep -oE 'checksum=0x[0-9A-F]+' | cut -d= -f2 | tr 'a-f' 'A-F')
        wf=$(printf '%s\n' "$wline" | grep -oE 'fnv=0x[0-9A-F]+' | cut -d= -f2 | tr 'a-f' 'A-F')
        wb=$(printf '%s\n' "$wline" | grep -oE 'bytes=[0-9]+' | cut -d= -f2)
        if [ "$wc" = "0x$want" ] && [ "$wf" = "0x$want" ] && [ "$wb" = "307200" ]; then
            echo "   mode3/wasm: $wline (matches native pin 0x$want, byte-identical RGBA framebuffer)"
        else
            bad "mode3/wasm checksum/fnv mismatch: $wline (want 0x$want)"
        fi
    else
        bad "mode3/wasm leg failed: $(tail -3 "$wasm_log")"
    fi

    echo "== 4. perf leg: mode 3 median of 5 vs flat and mode 2 (same scene)"
    bench() {
        local tag="$1" frames="$2" extra="${3:-}"
        local line
        line=$("$RUNNER" "$OUT/scene.libyte" --noauto --no-audio --frames "$frames" --tex-bench $extra 2>&1 | grep '^TEXBENCH ')
        if [ -z "$line" ]; then bad "no TEXBENCH line for $tag"; printf '0 0 0 0\n'; return; fi
        printf '   %s: %s\n' "$tag" "$line" >&2
        printf '%s\n' "$line" | python3 -c '
import re,sys
s=sys.stdin.read()
m=re.search(r"mode=(\S+) median_ns=(\d+) runs_ns=([0-9,]+)",s)
if not m:
    print("0 0 0 0"); raise SystemExit
runs=[int(x) for x in m.group(3).split(",")]
print(m.group(1),m.group(2),min(runs),max(runs))
'
    }
    read -r flat_mode flat_med flat_min flat_max <<< "$(bench 'flat (frames 60, --tex-flat)' 60 '--tex-flat')"
    read -r m3_mode m3_med m3_min m3_max <<< "$(bench 'mode 3 (frames 60)' 60 '' )"
    read -r m2_mode m2_med m2_min m2_max <<< "$(bench 'mode 2 (frames 45)' 45 '' )"
    if [ "$flat_med" = "0" ] || [ "$m3_med" = "0" ] || [ "$m2_med" = "0" ]; then
        bad "perf leg missing TEXBENCH data"
    else
        if python3 "$CHECK" perf "$flat_med" "$m3_med" "$m2_med" > "$OUT/perf_check.txt" 2>&1; then
            echo "   $(cat "$OUT/perf_check.txt")"
        else
            bad "$(cat "$OUT/perf_check.txt")"
        fi
        echo "   spreads (min..max ns): flat $flat_min..$flat_max, mode3 $m3_min..$m3_max, mode2 $m2_min..$m2_max"
    fi
fi

if [ "$fail" -eq 0 ]; then
    echo "== 5. sabotage teeth (landed first, then rejected by the gate)"
    for tooth in corrupt-lod-tri corrupt-scene-tile; do
        dir="$OUT/$tooth"
        mkdir -p "$dir"
        ( cd "$dir" && "$RUNNER" "$OUT/scene.libyte" --noauto --no-audio --frames 60 --tex-ppm tex.ppm --"$tooth" > run.log 2>&1 )
        rc=$?
        [ "$rc" -eq 0 ] || bad "$tooth run exited $rc"
        if grep -q "^SABOTAGE $tooth landed$" "$dir/run.log"; then
            echo "   $tooth: $(grep "^SABOTAGE $tooth" "$dir/run.log")"
            if python3 "$CHECK" normal mode3 "$dir/tex.ppm" "$dir/run.log" > "$dir/check.txt" 2>&1; then
                bad "$tooth tooth survived the gate"
            else
                echo "   $tooth: gate rejected corrupted framebuffer as required"
            fi
        else
            bad "$tooth sabotage did not land"
        fi
    done
fi

if [ "$fail" -eq 0 ]; then
    echo "PASS: B3 textured scene (3 pins, mode3 interp/AOT C/LLVM/wasm identical, perf 1.5ms/2x, 2 teeth)"
    exit 0
fi
echo "FAILED: B3 textured scene gate"
exit 1
