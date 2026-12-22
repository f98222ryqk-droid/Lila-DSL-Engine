#!/usr/bin/env bash
# scripts/test_audio.sh — Slice D1 gate: deterministic integer audio mixer.
#
# Proves:
#   1. demo/audio_mixer.lila renders 60 frames x 735 samples = 44,100 stereo
#      frames (one second, 44.1 kHz 16-bit stereo) through AUDIO_RESET/LOAD/
#      PLAY/GAIN/STOP/MIX into out/mix.wav.
#   2. Measured facts on the WAV (check_audio_mix.py): non-silent RMS above a
#      stated floor, hard-left and hard-right burst channel residuals above a
#      stated floor, the looped voice stays audible at the loop wrap and is
#      exactly periodic (210 frames) across it, the 64-sample start ramp
#      removes the first-sample step, and the pinned SHA-256 matches.
#   3. The mix is byte-identical across interpreter, AOT C, LLVM and wasm
#      (wasm needs no audio device; it reads the deterministic capture buffer).
#   4. Two sabotage teeth: --corrupt-audio-gain (forces gain to zero) and
#      --corrupt-audio-loop (breaks the loop wrap by one sample) print
#      "SABOTAGE audio-... landed" first, then the checker rejects the WAV.
#   5. Metrics: pure mixer cost per second of audio (5 runs, --audio-bench)
#      and per 60-frame demo run (5 timed runs, --timings), median + spread,
#      plus exact byte sizes of the .audio sample store, voice state and
#      capture buffer.
#
#   LILA_GATE_TMP=/path/you/own scripts/test_audio.sh
set -u

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT" || exit 2
ZIG="${ZIG:-$HOME/.local/zig/zig}"
OUT="${LILA_GATE_TMP:-/tmp/lila_audio}"
rm -rf "$OUT"
mkdir -p "$OUT" || exit 2
LILAC="${LILAC:-$ROOT/compiler/target/release/lilac}"
RUNNER="${RUNNER:-$ROOT/runtime/runner}"
CHECK="scripts/check_audio_mix.py"
fail=0
bad() { echo "FAIL: $*"; fail=1; }
check_mix() { python3 "$ROOT/$CHECK" "$@"; }
DEMO="demo/audio_mixer.lila"
FRAMES=60

[ -x "$ZIG" ] || { echo "error: no zig at $ZIG" >&2; exit 2; }
[ -x "$LILAC" ] || bad "no lilac at $LILAC (cargo build --release)"
[ -x "$RUNNER" ] || bad "no runner at $RUNNER (bash scripts/build_engine.sh mem_mb=2)"
command -v node >/dev/null 2>&1 || bad "node is not installed — wasm leg cannot run"

echo "== 1. build audio_mixer cart + AOT C and LLVM tiers"
"$LILAC" build "$DEMO" -o "$OUT/audio_mixer.libyte" > "$OUT/cart_build.log" 2>&1 \
    || bad "lilac build failed (see $OUT/cart_build.log)"
( cd "$ROOT" && ZIG="$ZIG" TMPDIR="$OUT" bash scripts/build_game.sh "$DEMO" -o "$OUT/cgame" --skip-proof ) > "$OUT/c_build.log" 2>&1
rc=$?
if [ "$rc" -ne 0 ] || [ ! -x "$OUT/cgame/audio_mixer" ]; then
    bad "build_game.sh (C) failed (see $OUT/c_build.log)"
    tail -12 "$OUT/c_build.log" | sed 's/^/   /'
fi
( cd "$ROOT" && ZIG="$ZIG" TMPDIR="$OUT" bash scripts/build_game.sh "$DEMO" -o "$OUT/llvmgame" --skip-proof --backend llvm ) > "$OUT/llvm_build.log" 2>&1
rc=$?
if [ "$rc" -ne 0 ] || [ ! -x "$OUT/llvmgame/audio_mixer" ]; then
    bad "build_game.sh (LLVM) failed (see $OUT/llvm_build.log)"
    tail -12 "$OUT/llvm_build.log" | sed 's/^/   /'
fi

if [ "$fail" -eq 0 ]; then
    GAME="$OUT/cgame/audio_mixer"
    CART="$OUT/cgame/game.libyte"
    LGAME="$OUT/llvmgame/audio_mixer"
    LCART="$OUT/llvmgame/game.libyte"

    mkdir -p "$OUT/i" "$OUT/a" "$OUT/llvm" "$OUT/wasm" "$OUT/bench" "$OUT/tgain" "$OUT/tloop"
    run_leg() {
        leg="$1"; game="$2"; cart="$3"; shift 3
        ( cd "$OUT/$leg" && "$game" "$cart" --noauto --no-audio --frames "$FRAMES" \
            --mix-wav --state-hash-abi "$@" > run.log 2>&1 )
        rc=$?
        [ "$rc" -eq 0 ] || bad "$leg run exited $rc (see $OUT/$leg/run.log)"
    }

    echo "== 2. interpreter / AOT C / LLVM: 60 frames -> out/mix.wav"
    run_leg i "$GAME" "$CART"
    grep -q '^aot: ' "$OUT/i/run.log" && bad "interpreter pass unexpectedly installed AOT"
    run_leg a "$GAME" "$CART" --aot
    grep -q '^aot: 3/3 fns run as native code' "$OUT/a/run.log" || bad "AOT C did not install 3/3 native fns"
    run_leg llvm "$LGAME" "$LCART" --aot
    grep -q '^aot: 3/3 fns run as native code' "$OUT/llvm/run.log" || bad "LLVM did not install 3/3 native fns"
    grep -q '^wrote out/mix.wav (44100 frames, 176444 bytes)' "$OUT/i/run.log" || bad "interpreter did not write 44100-frame stereo WAV"

    echo "== 3. measured WAV facts (interpreter)"
    if check_mix facts "$OUT/i/out/mix.wav" > "$OUT/i/facts.txt"; then
        echo "   $(cat "$OUT/i/facts.txt")"
    else
        echo "   $(cat "$OUT/i/facts.txt")"
        bad "WAV facts checker failed"
    fi

    echo "== 4. byte identity: interp / AOT C / LLVM compared with interp"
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
    [ -n "$si" ] && [ "$si" = "$sa" ] && [ "$si" = "$sl" ] || bad "state hash differs across interp/AOT C/LLVM ($si/$sa/$sl)"

    echo "== 5. wasm: same mix bytes (no audio device needed)"
    node scripts/wasm_audio_mix.mjs "$OUT/audio_mixer.libyte" "$FRAMES" "$OUT/wasm/mix.wav" > "$OUT/wasm/run.log" 2>&1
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
    ( cd "$OUT/tgain" && "$GAME" "$CART" --noauto --no-audio --frames "$FRAMES" \
        --mix-wav --corrupt-audio-gain > run.log 2>&1 )
    rc=$?
    [ "$rc" -eq 0 ] || bad "corrupt-audio-gain run exited $rc"
    if grep -q '^SABOTAGE audio-gain landed$' "$OUT/tgain/run.log"; then
        echo "   $(grep '^SABOTAGE audio-gain' "$OUT/tgain/run.log")"
        if check_mix facts "$OUT/tgain/out/mix.wav" > "$OUT/tgain/check.txt" 2>&1; then
            bad "corrupt-audio-gain tooth survived the checker"
        else
            echo "   corrupt-audio-gain rejected: $(grep '^FAIL:' "$OUT/tgain/check.txt" | head -1)"
        fi
    else
        bad "corrupt-audio-gain sabotage did not land"
    fi

    ( cd "$OUT/tloop" && "$GAME" "$CART" --noauto --no-audio --frames "$FRAMES" \
        --mix-wav --corrupt-audio-loop > run.log 2>&1 )
    rc=$?
    [ "$rc" -eq 0 ] || bad "corrupt-audio-loop run exited $rc"
    if grep -q '^SABOTAGE audio-loop landed$' "$OUT/tloop/run.log"; then
        echo "   $(grep '^SABOTAGE audio-loop' "$OUT/tloop/run.log")"
        if check_mix facts "$OUT/tloop/out/mix.wav" > "$OUT/tloop/check.txt" 2>&1; then
            bad "corrupt-audio-loop tooth survived the checker"
        else
            echo "   corrupt-audio-loop rejected: $(grep '^FAIL:' "$OUT/tloop/check.txt" | head -1)"
        fi
    else
        bad "corrupt-audio-loop sabotage did not land"
    fi

    echo "== 7. measured cost + exact sizes"
    ( cd "$OUT/bench" && "$GAME" "$CART" --noauto --no-audio --frames 1 --audio-bench > bench.log 2>&1 )
    rc=$?
    [ "$rc" -eq 0 ] || bad "audio-bench run exited $rc (see $OUT/bench/bench.log)"
    TIMELOGS=""
    for r in 1 2 3 4 5; do
        ( cd "$OUT/bench" && "$GAME" "$CART" --noauto --no-audio --frames "$FRAMES" --mix-wav --timings > "time$r.log" 2>&1 )
        rc=$?
        [ "$rc" -eq 0 ] || bad "timed demo run $r exited $rc"
        TIMELOGS="$TIMELOGS $OUT/bench/time$r.log"
    done
    if check_mix bench "$OUT/bench/bench.log" $TIMELOGS > "$OUT/bench/check.txt"; then
        echo "   $(grep '^AUDIOTIMING' "$OUT/bench/check.txt")"
    else
        cat "$OUT/bench/check.txt" | sed 's/^/   /'
        bad "audio timing/size check failed"
    fi
fi

if [ "$fail" -eq 0 ]; then
    echo "PASS: D1 audio mixer (44100-frame stereo WAV pinned; RMS/pan/loop/ramp facts; interp/AOT C/LLVM/wasm byte-identical; 2 teeth; cost + sizes measured)"
    # Keep every D1 assertion above intact; the combined audio gate also
    # runs the 48 kHz mixer/bus/offline-render gate (14a) and then the per-bus
    # DSP effects gate (14b).
    "$ROOT/scripts/test_audio14.sh" || exit $?
    "$ROOT/scripts/test_audio_fx.sh" || exit $?
    "$ROOT/scripts/test_vorbis_decode.sh" || exit $?
    "$ROOT/scripts/test_ogg_playback.sh" || exit $?
    "$ROOT/scripts/test_opus_parse.sh" || exit $?
    "$ROOT/scripts/test_opus_celt_core.sh" || exit $?
    "$ROOT/scripts/test_opus_decode.sh"
    exit $?
fi
echo "FAILED: D1 audio mixer gate"
exit 1
