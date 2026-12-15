#!/usr/bin/env bash
# scripts/test_audio_spatial.sh — Slice D2 gate: spatial audio + live-path
# isolation.
#
# Proves:
#   1. demo/audio_spatial.lila (320x240, car scene) renders 120 frames x 735
#      stereo frames = 88,200 frames (2 s, 44.1 kHz/16-bit stereo) through
#      AUDIO_PLAY_AT / AUDIO_LISTENER / AUDIO_MIX into out/mix.wav.
#   2. Measured WAV facts (check_audio_spatial.py): per-735-block DFT isolates
#      source A (bin 5, 300 Hz) and B (bin 3, 180 Hz); L/R balance flips as
#      the camera passes A (frame 32) and B (70/71); effective gain follows
#      the stated inverse curve (REF=1.0, MAX=8.0, clamp 0..256) within
#      max(3 Q8.8 units, 3%) and falls as distance grows after closest
#      approach; occluded B is quieter than the same voice with
#      --audio-no-occlusion on every frame and matches the 0.25 factor where
#      gain is measurable; pinned WAV SHA-256 matches.
#   3. Mix is byte-identical across interpreter, AOT C, LLVM and wasm.
#   4. Two sabotage teeth: --corrupt-audio-listener-right forces the listener
#      right vector to zero; --corrupt-audio-atten bypasses the attenuation
#      clamp. Each prints "SABOTAGE audio-... landed" first, then the checker
#      rejects its WAV.
#   5. Positional-vs-plain voice cost per second of audio: 9 interleaved runs
#      each (--audio-spatial-bench), median + min/max spread printed.
#
#   LILA_GATE_TMP=/path/you/own scripts/test_audio_spatial.sh
set -u

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT" || exit 2
ZIG="${ZIG:-$HOME/.local/zig/zig}"
OUT="${LILA_GATE_TMP:-/tmp/lila_audio_spatial}"
rm -rf "$OUT"
mkdir -p "$OUT" || exit 2
LILAC="${LILAC:-$ROOT/compiler/target/release/lilac}"
RUNNER="${RUNNER:-$ROOT/runtime/runner}"
CHECK="scripts/check_audio_spatial.py"
fail=0
bad() { echo "FAIL: $*"; fail=1; }
check_sp() { python3 "$ROOT/$CHECK" "$@"; }
DEMO="demo/audio_spatial.lila"
FRAMES=120
PINNED_STATE="0x7B844D212082482B"

[ -x "$ZIG" ] || { echo "error: no zig at $ZIG" >&2; exit 2; }
[ -x "$LILAC" ] || bad "no lilac at $LILAC (cargo build --release)"
[ -x "$RUNNER" ] || bad "no runner at $RUNNER (bash scripts/build_engine.sh mem_mb=2)"
command -v node >/dev/null 2>&1 || bad "node is not installed — wasm leg cannot run"

echo "== 1. build audio_spatial cart + AOT C and LLVM tiers"
"$LILAC" build "$DEMO" -o "$OUT/audio_spatial.libyte" > "$OUT/cart_build.log" 2>&1 \
    || bad "lilac build failed (see $OUT/cart_build.log)"
( cd "$ROOT" && ZIG="$ZIG" TMPDIR="$OUT" bash scripts/build_game.sh "$DEMO" -o "$OUT/cgame" --skip-proof ) > "$OUT/c_build.log" 2>&1
rc=$?
if [ "$rc" -ne 0 ] || [ ! -x "$OUT/cgame/audio_spatial" ]; then
    bad "build_game.sh (C) failed (see $OUT/c_build.log)"
    tail -12 "$OUT/c_build.log" | sed 's/^/   /'
fi
( cd "$ROOT" && ZIG="$ZIG" TMPDIR="$OUT" bash scripts/build_game.sh "$DEMO" -o "$OUT/llvmgame" --skip-proof --backend llvm ) > "$OUT/llvm_build.log" 2>&1
rc=$?
if [ "$rc" -ne 0 ] || [ ! -x "$OUT/llvmgame/audio_spatial" ]; then
    bad "build_game.sh (LLVM) failed (see $OUT/llvm_build.log)"
    tail -12 "$OUT/llvm_build.log" | sed 's/^/   /'
fi

if [ "$fail" -eq 0 ]; then
    GAME="$OUT/cgame/audio_spatial"
    CART="$OUT/cgame/game.libyte"
    LGAME="$OUT/llvmgame/audio_spatial"
    LCART="$OUT/llvmgame/game.libyte"

    mkdir -p "$OUT/i" "$OUT/a" "$OUT/llvm" "$OUT/noocc" "$OUT/wasm" "$OUT/bench" "$OUT/tright" "$OUT/tatten"
    run_leg() {
        leg="$1"; game="$2"; cart="$3"; shift 3
        ( cd "$OUT/$leg" && "$game" "$cart" --noauto --no-audio --frames "$FRAMES" \
            --mix-wav --state-hash-abi "$@" > run.log 2>&1 )
        rc=$?
        [ "$rc" -eq 0 ] || bad "$leg run exited $rc (see $OUT/$leg/run.log)"
    }

    echo "== 2. interpreter / AOT C / LLVM: 120 frames -> out/mix.wav"
    run_leg i "$GAME" "$CART"
    grep -q '^aot: ' "$OUT/i/run.log" && bad "interpreter pass unexpectedly installed AOT"
    run_leg a "$GAME" "$CART" --aot
    grep -qE '^aot: [0-9]+/[0-9]+ fns run as native code' "$OUT/a/run.log" || bad "AOT C did not install native fns"
    run_leg llvm "$LGAME" "$LCART" --aot
    grep -qE '^aot: [0-9]+/[0-9]+ fns run as native code' "$OUT/llvm/run.log" || bad "LLVM did not install native fns"
    grep -q '^wrote out/mix.wav (88200 frames, 352844 bytes)' "$OUT/i/run.log" || bad "interpreter did not write 88200-frame stereo WAV"

    echo "== 3. same voice unoccluded reference (--audio-no-occlusion)"
    ( cd "$OUT/noocc" && "$GAME" "$CART" --noauto --no-audio --frames "$FRAMES" \
        --mix-wav --audio-no-occlusion --state-hash-abi > run.log 2>&1 )
    rc=$?
    [ "$rc" -eq 0 ] || bad "no-occlusion run exited $rc (see $OUT/noocc/run.log)"

    echo "== 4. measured WAV facts"
    if check_sp facts "$OUT/i/out/mix.wav" "$OUT/noocc/out/mix.wav" > "$OUT/i/facts.txt"; then
        echo "   $(cat "$OUT/i/facts.txt")"
    else
        echo "   $(cat "$OUT/i/facts.txt")"
        bad "WAV facts checker failed"
    fi

    echo "== 5. byte identity: interp / AOT C / LLVM / wasm"
    for leg in a llvm; do
        if cmp -s "$OUT/i/out/mix.wav" "$OUT/$leg/out/mix.wav"; then
            echo "   $leg mix.wav == interp ($(sha256sum "$OUT/$leg/out/mix.wav" | cut -d' ' -f1))"
        else
            bad "$leg mix.wav differs from interpreter"
        fi
    done
    si=$(grep -oE 'state hash \(abi\): 0x[0-9A-F]+' "$OUT/i/run.log" | grep -oE '0x[0-9A-F]+')
    sa=$(grep -oE 'state hash \(abi\): 0x[0-9A-F]+' "$OUT/a/run.log" | grep -oE '0x[0-9A-F]+')
    sl=$(grep -oE 'state hash \(abi\): 0x[0-9A-F]+' "$OUT/llvm/run.log" | grep -oE '0x[0-9A-F]+')
    if [ -n "$si" ] && [ "$si" = "$sa" ] && [ "$si" = "$sl" ]; then
        echo "   state hash $si equal across interp/AOT C/LLVM"
    else
        bad "state hash differs across interp/AOT C/LLVM ($si/$sa/$sl)"
    fi
    if [ "$si" != "$PINNED_STATE" ]; then
        bad "state hash $si != pinned $PINNED_STATE"
    fi

    node scripts/wasm_audio_mix.mjs "$OUT/audio_spatial.libyte" "$FRAMES" "$OUT/wasm/mix.wav" > "$OUT/wasm/run.log" 2>&1
    rc=$?
    if [ "$rc" -ne 0 ]; then
        bad "wasm mix run exited $rc (see $OUT/wasm/run.log)"
    else
        cat "$OUT/wasm/run.log" | sed 's/^/   /'
        if cmp -s "$OUT/i/out/mix.wav" "$OUT/wasm/mix.wav"; then
            echo "   wasm mix.wav byte-identical to interp"
        else
            bad "wasm mix.wav differs from interpreter"
        fi
    fi

    echo "== 6. sabotage teeth (landed first, then checker rejects)"
    ( cd "$OUT/tright" && "$GAME" "$CART" --noauto --no-audio --frames "$FRAMES" \
        --mix-wav --corrupt-audio-listener-right > run.log 2>&1 )
    rc=$?
    [ "$rc" -eq 0 ] || bad "corrupt-audio-listener-right run exited $rc"
    if grep -q '^SABOTAGE audio-listener-right landed$' "$OUT/tright/run.log"; then
        echo "   $(grep '^SABOTAGE audio-listener-right' "$OUT/tright/run.log")"
        if check_sp facts "$OUT/tright/out/mix.wav" "$OUT/noocc/out/mix.wav" > "$OUT/tright/check.txt" 2>&1; then
            bad "corrupt-audio-listener-right tooth survived the checker"
        else
            echo "   corrupt-audio-listener-right rejected: $(grep '^FAIL:' "$OUT/tright/check.txt" | grep -v 'SHA-256' | head -1)"
        fi
    else
        bad "corrupt-audio-listener-right sabotage did not land"
    fi

    ( cd "$OUT/tatten" && "$GAME" "$CART" --noauto --no-audio --frames "$FRAMES" \
        --mix-wav --corrupt-audio-atten > run.log 2>&1 )
    rc=$?
    [ "$rc" -eq 0 ] || bad "corrupt-audio-atten run exited $rc"
    if grep -q '^SABOTAGE audio-atten landed$' "$OUT/tatten/run.log"; then
        echo "   $(grep '^SABOTAGE audio-atten' "$OUT/tatten/run.log")"
        if check_sp facts "$OUT/tatten/out/mix.wav" "$OUT/noocc/out/mix.wav" > "$OUT/tatten/check.txt" 2>&1; then
            bad "corrupt-audio-atten tooth survived the checker"
        else
            echo "   corrupt-audio-atten rejected: $(grep '^FAIL:' "$OUT/tatten/check.txt" | grep -v 'SHA-256' | head -1)"
        fi
    else
        bad "corrupt-audio-atten sabotage did not land"
    fi

    echo "== 7. positional vs plain voice cost per second of audio (9 runs each)"
    ( cd "$OUT/bench" && "$GAME" "$CART" --noauto --no-audio --frames 1 --audio-spatial-bench > bench.log 2>&1 )
    rc=$?
    [ "$rc" -eq 0 ] || bad "audio-spatial-bench run exited $rc"
    if check_sp bench "$OUT/bench/bench.log" > "$OUT/bench/check.txt"; then
        echo "   $(grep '^AUDIOSPATIALTIMING' "$OUT/bench/check.txt")"
    else
        cat "$OUT/bench/check.txt" | sed 's/^/   /'
        bad "spatial audio bench check failed"
    fi
fi

if [ "$fail" -eq 0 ]; then
    echo "PASS: D2 spatial audio (88200-frame stereo WAV pinned; balance flips, stated attenuation curve, occlusion quieter, interp/AOT C/LLVM/wasm byte-identical; 2 teeth; positional-vs-plain cost measured)"
    exit 0
fi
echo "FAILED: D2 spatial audio gate"
exit 1
