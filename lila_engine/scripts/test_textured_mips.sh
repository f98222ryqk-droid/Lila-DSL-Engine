#!/usr/bin/env bash
# scripts/test_textured_mips.sh — B2 gate: perspective UV, bilinear, mips.
#
# Proves:
#   1. B1 nearest framebuffer checksum is unchanged (0xF4223339A90502C7).
#   2. B2 demo/phys3d_mips.lila pins three framebuffers separately:
#      nearest (frames 20), bilinear (frames 40), mips (frames 60).
#   3. A tilted-floor perspective test: 20 pixels where linear UV gives a
#      visibly wrong texel must have the runner's sampled texel index equal
#      the f64 reference computed in scripts/check_textured_mips_fb.py.
#   4. Mip test: tile 8's mip chain is the exact 2x2 box average of the known
#      4x4 test tile (all levels), and a far floor pixel samples level > 0.
#   5. Interpreter, AOT C, LLVM and wasm framebuffers are byte-identical.
#   6. Two sabotage teeth (--corrupt-perspective, --corrupt-mip-level) print
#      "landed", change the frame, and the gate rejects them.
#
#   LILA_GATE_TMP=/path/you/own scripts/test_textured_mips.sh
set -u

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT" || exit 2
ZIG="${ZIG:-$HOME/.local/zig/zig}"
OUT="${LILA_GATE_TMP:-/tmp/lila_textured_mips}"
rm -rf "$OUT"
mkdir -p "$OUT" || exit 2
LILAC="${LILAC:-$ROOT/compiler/target/release/lilac}"
RUNNER="${RUNNER:-$ROOT/runtime/runner}"
CHECK="scripts/check_textured_mips_fb.py"
B1CHECK="scripts/check_textured_fb.py"
fail=0
bad() { echo "FAIL: $*"; fail=1; }

[ -x "$ZIG" ] || { echo "error: no zig at $ZIG" >&2; exit 2; }
[ -x "$LILAC" ] || { bad "no lilac at $LILAC (cargo build --release)"; }
[ -x "$RUNNER" ] || { bad "no runner at $RUNNER (bash scripts/build_engine.sh mem_mb=2)"; }
command -v node >/dev/null 2>&1 || { bad "node is not installed — wasm leg cannot run"; }

DEMO="demo/phys3d_mips.lila"

if [ "$fail" -eq 0 ]; then
    echo "== 1. B1 nearest framebuffer checksum unchanged"
    "$LILAC" build demo/phys3d_textured.lila -o "$OUT/b1.libyte" > "$OUT/b1_build.log" 2>&1 \
        || bad "B1 demo build failed"
    mkdir -p "$OUT/b1"
    ( cd "$OUT/b1" && "$RUNNER" "$OUT/b1.libyte" --noauto --no-audio --frames 60 --tex-ppm tex.ppm > run.log 2>&1 )
    rc=$?
    [ "$rc" -eq 0 ] || bad "B1 demo runner exited $rc"
    if python3 "$B1CHECK" normal "$OUT/b1/tex.ppm" "$OUT/b1/run.log" > "$OUT/b1/check.txt" 2>&1; then
        echo "   $(cat "$OUT/b1/check.txt")"
    else
        bad "B1 nearest frame changed: $(cat "$OUT/b1/check.txt")"
    fi

    echo "== 2. build B2 demo: AOT C and LLVM tiers"
    mkdir -p "$OUT/cgame" "$OUT/llvmgame"
    ( cd "$ROOT" && ZIG="$ZIG" TMPDIR="$OUT" bash scripts/build_game.sh "$DEMO" -o "$OUT/cgame" --skip-proof ) > "$OUT/c_build.log" 2>&1
    rc=$?
    if [ "$rc" -ne 0 ] || [ ! -x "$OUT/cgame/phys3d_mips" ]; then
        bad "build_game.sh (C) failed (see $OUT/c_build.log)"
        tail -12 "$OUT/c_build.log" | sed 's/^/   /'
    fi
    ( cd "$ROOT" && ZIG="$ZIG" TMPDIR="$OUT" bash scripts/build_game.sh "$DEMO" -o "$OUT/llvmgame" --skip-proof --backend llvm ) > "$OUT/llvm_build.log" 2>&1
    rc=$?
    if [ "$rc" -ne 0 ] || [ ! -x "$OUT/llvmgame/phys3d_mips" ]; then
        bad "build_game.sh (LLVM) failed (see $OUT/llvm_build.log)"
        tail -12 "$OUT/llvm_build.log" | sed 's/^/   /'
    fi
fi

if [ "$fail" -eq 0 ]; then
    GAME="$OUT/cgame/phys3d_mips"
    CART="$OUT/cgame/game.libyte"
    LGAME="$OUT/llvmgame/phys3d_mips"
    LCART="$OUT/llvmgame/game.libyte"

    echo "== 3. three pinned framebuffers, interp/AOT C/LLVM byte identity"
    for entry in "nearest 20" "bilinear 40" "mips 60"; do
        set -- $entry
        mode="$1"
        frames="$2"
        mkdir -p "$OUT/$mode/i" "$OUT/$mode/a" "$OUT/$mode/llvm"
        extra=""
        if [ "$mode" = "nearest" ]; then extra="--tex-sample-map smap.bin"; fi
        if [ "$mode" = "mips" ]; then extra="--tex-mip-map mipmap.bin --tex-dump-atlas atlas.bin"; fi

        ( cd "$OUT/$mode/i" && "$GAME" "$CART" --noauto --no-audio --frames "$frames" --tex-ppm tex.ppm $extra > run.log 2>&1 )
        rc=$?
        [ "$rc" -eq 0 ] || bad "$mode interpreter run exited $rc"
        grep -q '^aot: .*native code' "$OUT/$mode/i/run.log" && bad "$mode interpreter pass unexpectedly installed AOT"

        ( cd "$OUT/$mode/a" && "$GAME" "$CART" --noauto --no-audio --frames "$frames" --aot --tex-ppm tex.ppm > run.log 2>&1 )
        rc=$?
        [ "$rc" -eq 0 ] || bad "$mode AOT C run exited $rc"
        grep -q '^aot: 3/3 fns run as native code' "$OUT/$mode/a/run.log" || bad "$mode AOT C did not install 3/3 native fns"

        ( cd "$OUT/$mode/llvm" && "$LGAME" "$LCART" --noauto --no-audio --frames "$frames" --aot --tex-ppm tex.ppm > run.log 2>&1 )
        rc=$?
        [ "$rc" -eq 0 ] || bad "$mode LLVM run exited $rc"
        grep -q '^aot: 3/3 fns run as native code' "$OUT/$mode/llvm/run.log" || bad "$mode LLVM did not install 3/3 native fns"

        for leg in i a llvm; do
            if python3 "$CHECK" normal "$mode" "$OUT/$mode/$leg/tex.ppm" "$OUT/$mode/$leg/run.log" > "$OUT/$mode/$leg/check.txt" 2>&1; then
                echo "   $mode/$leg: $(cat "$OUT/$mode/$leg/check.txt")"
            else
                bad "$mode/$leg checker failed: $(cat "$OUT/$mode/$leg/check.txt")"
            fi
        done
        cmp -s "$OUT/$mode/i/tex.ppm" "$OUT/$mode/a/tex.ppm" && echo "   $mode: interpreter / AOT C framebuffers byte-identical" || bad "$mode interpreter and AOT C framebuffers differ"
        cmp -s "$OUT/$mode/i/tex.ppm" "$OUT/$mode/llvm/tex.ppm" && echo "   $mode: interpreter / LLVM framebuffers byte-identical" || bad "$mode interpreter and LLVM framebuffers differ"

        if [ "$mode" = "nearest" ]; then
            if python3 "$CHECK" perspective "$OUT/$mode/i/tex.ppm" "$OUT/$mode/i/run.log" "$OUT/$mode/i/smap.bin" > "$OUT/$mode/persp.txt" 2>&1; then
                echo "   $(cat "$OUT/$mode/persp.txt")"
            else
                bad "perspective check failed: $(cat "$OUT/$mode/persp.txt")"
            fi
        fi
        if [ "$mode" = "mips" ]; then
            if python3 "$CHECK" mips "$OUT/$mode/i/tex.ppm" "$OUT/$mode/i/run.log" "$OUT/$mode/i/atlas.bin" "$OUT/$mode/i/mipmap.bin" > "$OUT/$mode/mip.txt" 2>&1; then
                while IFS= read -r line; do echo "   $line"; done < "$OUT/$mode/mip.txt"
            else
                bad "mip check failed: $(cat "$OUT/$mode/mip.txt")"
            fi
        fi

        # wasm tier: render the same cart/frame in web/lila.wasm and compare
        # the RGBA framebuffer checksum + Node-computed FNV with the native pin.
        wasm_log="$OUT/$mode/wasm.log"
        if node scripts/wasm_tex_frame.mjs "$CART" "$frames" > "$wasm_log" 2>&1; then
            want=$(printf '%016X' 0x0)
            case "$mode" in
                nearest) want="4D95010B06D39825" ;;
                bilinear) want="F073635D867B985D" ;;
                mips) want="7AE7FA6E519C9DD5" ;;
            esac
            wline=$(grep '^TEXWASM ' "$wasm_log" | head -1)
            wc=$(printf '%s\n' "$wline" | grep -oE 'checksum=0x[0-9A-F]+' | cut -d= -f2 | tr 'a-f' 'A-F')
            wf=$(printf '%s\n' "$wline" | grep -oE 'fnv=0x[0-9A-F]+' | cut -d= -f2 | tr 'a-f' 'A-F')
            wb=$(printf '%s\n' "$wline" | grep -oE 'bytes=[0-9]+' | cut -d= -f2)
            if [ "$wc" = "0x$want" ] && [ "$wf" = "0x$want" ] && [ "$wb" = "307200" ]; then
                echo "   $mode/wasm: $wline (matches native pin 0x$want, byte-identical RGBA framebuffer)"
            else
                bad "$mode/wasm checksum/fnv mismatch: $wline (want 0x$want)"
            fi
        else
            bad "$mode/wasm leg failed: $(tail -3 "$wasm_log")"
        fi
    done

    echo "== 4. sabotage teeth (landed first, then rejected by the gate)"
    mkdir -p "$OUT/corrupt_perspective"
    ( cd "$OUT/corrupt_perspective" && "$GAME" "$CART" --noauto --no-audio --frames 20 --tex-ppm tex.ppm --tex-sample-map smap.bin --corrupt-perspective > run.log 2>&1 )
    rc=$?
    [ "$rc" -eq 0 ] || bad "corrupt-perspective run exited $rc"
    if grep -q '^SABOTAGE corrupt-perspective landed$' "$OUT/corrupt_perspective/run.log"; then
        echo "   corrupt-perspective: $(grep '^SABOTAGE corrupt-perspective' "$OUT/corrupt_perspective/run.log")"
        if python3 "$CHECK" normal nearest "$OUT/corrupt_perspective/tex.ppm" "$OUT/corrupt_perspective/run.log" > "$OUT/corrupt_perspective/check.txt" 2>&1; then
            bad "corrupt-perspective tooth survived the gate"
        else
            echo "   corrupt-perspective: gate rejected corrupted framebuffer as required"
        fi
    else
        bad "corrupt-perspective sabotage did not land"
    fi

    mkdir -p "$OUT/corrupt_mip"
    ( cd "$OUT/corrupt_mip" && "$GAME" "$CART" --noauto --no-audio --frames 60 --tex-ppm tex.ppm --tex-mip-map mipmap.bin --corrupt-mip-level > run.log 2>&1 )
    rc=$?
    [ "$rc" -eq 0 ] || bad "corrupt-mip-level run exited $rc"
    if grep -q '^SABOTAGE corrupt-mip-level landed$' "$OUT/corrupt_mip/run.log"; then
        echo "   corrupt-mip-level: $(grep '^SABOTAGE corrupt-mip-level' "$OUT/corrupt_mip/run.log")"
        if python3 "$CHECK" normal mips "$OUT/corrupt_mip/tex.ppm" "$OUT/corrupt_mip/run.log" > "$OUT/corrupt_mip/check.txt" 2>&1; then
            bad "corrupt-mip-level tooth survived the gate"
        else
            echo "   corrupt-mip-level: gate rejected corrupted framebuffer as required"
        fi
    else
        bad "corrupt-mip-level sabotage did not land"
    fi
fi

if [ "$fail" -eq 0 ]; then
    echo "PASS: B2 textured mips (B1 pin unchanged, 3 pins, perspective 20/20 f64, mip box-average + far level>0, interp/AOT C/LLVM/wasm identical, 2 teeth)"
    exit 0
fi
echo "FAILED: B2 textured mip gate"
exit 1
