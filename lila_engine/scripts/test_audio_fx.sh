#!/usr/bin/env bash
# Slice 14b: per-bus DSP effects on the 48 kHz Q1.15 mixer (AUDIO_FX knob).
set -u
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
ZIG="${ZIG:-$HOME/.local/zig/zig}"
LILAC="$ROOT/compiler/target/release/lilac"
PROBE="$ROOT/scripts/check_audio_fx_probe.py"
TMP="$(mktemp -d)"; trap 'rm -rf "$TMP"' EXIT
PASS=0; FAIL=0
ok(){ echo "PASS: $*"; PASS=$((PASS+1)); }
bad(){ echo "FAIL: $*"; FAIL=$((FAIL+1)); }
sha_of(){ python3 "$PROBE" info "$1" | grep -oE 'sha=[0-9a-f]+' | cut -d= -f2; }
abi_hash(){ grep -oE 'state hash \(abi\): 0x[0-9A-F]+' "$1" | tail -1 | awk '{print $NF}'; }
wasm_hash(){ node "$ROOT/scripts/wasm_oriented_box.mjs" "$1" "$2" "$3" 2>&1 | grep -oE 'state=0x[0-9A-F]+' | cut -d= -f2; }

# 0. Default knob state in source/config scripts.
grep -q 'pub const AUDIO_FX: bool = false;' "$ROOT/runtime/src/engine_config.zig" \
  && ok "AUDIO_FX defaults off in engine_config.zig" \
  || bad "AUDIO_FX default is not false in engine_config.zig"
grep -q 'P_audio_fx=0' "$ROOT/scripts/engine_profiles.sh" && grep -q 'audio_fx' "$ROOT/scripts/engine_profiles.sh" \
  && ok "AUDIO_FX knob exists and defaults off in engine_profiles.sh" \
  || bad "engine_profiles.sh missing AUDIO_FX default off"

# 1. Compile the untouched 14a demo and the 14b fixtures.
for f in audio audio_fx audio_fx_lp audio_fx_delay audio_fx_clip audio_fx_errors; do
  if "$LILAC" build "$ROOT/tests/audio/$f.lila" -o "$TMP/$f.libyte" >"$TMP/$f.build.log" 2>&1; then
    ok "compiled tests/audio/$f.lila ($(stat -c '%s' "$TMP/$f.libyte") B)"
  else
    bad "$f build failed: $(tail -3 "$TMP/$f.build.log")"
  fi
done

# 2. Three engine configs from the same source tree, built one at a time:
#    off (AUDIO=false), audio_no_fx (AUDIO=true AUDIO_FX=false),
#    fx (AUDIO=true AUDIO_FX=true).
mkdir -p "$TMP/rt_off" "$TMP/rt_audio" "$TMP/rt_fx"
cp -r "$ROOT/runtime/src/." "$TMP/rt_off/"
cp -r "$TMP/rt_off/." "$TMP/rt_audio/"
sed -i 's/pub const AUDIO: bool = false;/pub const AUDIO: bool = true;/' "$TMP/rt_audio/engine_config.zig"
cp -r "$TMP/rt_audio/." "$TMP/rt_fx/"
sed -i 's/pub const AUDIO_FX: bool = false;/pub const AUDIO_FX: bool = true;/' "$TMP/rt_fx/engine_config.zig"
for spec in "off:rt_off" "audio:rt_audio" "fx:rt_fx"; do
  name=${spec%%:*}; dir=${spec##*:}
  if ( cd "$TMP/$dir" && "$ZIG" build-exe runner.zig -O ReleaseSafe -lc -femit-bin="$TMP/runner_$name" ) >"$TMP/build_$name.log" 2>&1; then
    ok "built runner ($name)"
  else
    bad "runner ($name) build failed: $(tail -3 "$TMP/build_$name.log")"
  fi
done

mkdir -p "$TMP/run"
RUN_DIR="$TMP/run"
# 3. Offline renders with the FX-on runner (all effects) and the FX-off runner.
( cd "$RUN_DIR" && "$TMP/runner_fx" "$TMP/audio_fx.libyte" --noauto --no-audio --frames 5 --state-hash-abi --audio-render fx.wav ) >"$TMP/fx.run.log" 2>&1
if python3 "$PROBE" signal "$RUN_DIR/fx.wav" >"$TMP/fx.info"; then
  ok "all-effects demo has real signal: $(cat "$TMP/fx.info")"
else bad "all-effects demo signal check failed: $(cat "$TMP/fx.info" 2>/dev/null)"; fi
if python3 "$PROBE" sha "$RUN_DIR/fx.wav" f75d84572ab04e112ec52aeb0b1ac565c1ac7b851c74840e37b2e86363138647 >/dev/null; then
  ok "all-effects demo pinned sha256 f75d84572ab04e112ec52aeb0b1ac565c1ac7b851c74840e37b2e86363138647"
else bad "all-effects demo sha256 moved"; fi
SH="$(abi_hash "$TMP/fx.run.log")"
[ -n "$SH" ] && ok "Zig FX-on state hash at tick 5 ($SH)" || bad "missing Zig FX-on state hash"

# 14a demo with AUDIO_FX off (knob off) must equal 14a's exact WAV sha256.
( cd "$RUN_DIR" && "$TMP/runner_audio" "$TMP/audio.libyte" --noauto --no-audio --frames 5 --state-hash-abi --audio-render base_audio.wav ) >"$TMP/base_audio.run.log" 2>&1
if python3 "$PROBE" sha "$RUN_DIR/base_audio.wav" cd5f39ecb5dac4a8f799037fbe63b54d4149bd634eb0729b80c73e1127a05cae >/dev/null; then
  ok "AUDIO_FX off mix is byte-identical to 14a demo (sha256 cd5f39ecb5dac4a8f799037fbe63b54d4149bd634eb0729b80c73e1127a05cae)"
else bad "AUDIO_FX off 14a demo sha256 differs (got $(sha_of "$RUN_DIR/base_audio.wav"))"; fi
# With AUDIO_FX on but zero effects, the same demo must also stay byte-identical.
( cd "$RUN_DIR" && "$TMP/runner_fx" "$TMP/audio.libyte" --noauto --no-audio --frames 5 --audio-render base_fx.wav ) >"$TMP/base_fx.run.log" 2>&1
if python3 "$PROBE" same "$RUN_DIR/base_audio.wav" "$RUN_DIR/base_fx.wav" >/dev/null; then
  ok "AUDIO_FX on with no effects added is byte-identical to 14a demo"
else bad "AUDIO_FX on with no effects differs from 14a demo"; fi

# Isolated effect fixtures.
( cd "$RUN_DIR" && "$TMP/runner_fx" "$TMP/audio_fx_lp.libyte" --noauto --no-audio --frames 5 --audio-render lp.wav ) >"$TMP/lp.run.log" 2>&1
( cd "$RUN_DIR" && "$TMP/runner_fx" "$TMP/audio_fx_delay.libyte" --noauto --no-audio --frames 15 --audio-render delay.wav ) >"$TMP/delay.run.log" 2>&1
( cd "$RUN_DIR" && "$TMP/runner_fx" "$TMP/audio_fx_clip.libyte" --noauto --no-audio --frames 5 --audio-render clip.wav ) >"$TMP/clip.run.log" 2>&1
for spec in "lp:low-pass:11961" "delay:delay:12160" "clip:soft-clip:28671"; do
  k=${spec%%:*}; rest=${spec#*:}; label=${rest%%:*}; want=${rest##*:}
  line="$(python3 "$PROBE" info "$RUN_DIR/$k.wav" 2>/dev/null)"
  got="$(echo "$line" | grep -oE 'peak=[0-9]+' | cut -d= -f2)"
  if [ "$got" = "$want" ]; then ok "$label fixture peak $got as predicted"; else bad "$label fixture peak $got != predicted $want ($line)"; fi
done
if python3 "$PROBE" tail "$RUN_DIR/delay.wav" 2400 >"$TMP/tail.txt"; then
  ok "delay fixture has an echo tail after the source ends: $(cat "$TMP/tail.txt")"
else bad "delay fixture missing echo tail"; fi
if python3 "$PROBE" softclip_peak "$RUN_DIR/clip.wav" >/dev/null; then
  ok "soft-clip fixture hits the stated law: hot 40960 -> 28671"
else bad "soft-clip fixture peak law failed"; fi

# FX API error codes: -1 bad bus, -2 bad kind, -3 bad param, -4 delay cap, -5 no slot.
( cd "$RUN_DIR" && "$TMP/runner_fx" "$TMP/audio_fx_errors.libyte" --noauto --no-audio --frames 1 --sram errors.sram ) >"$TMP/errors.run.log" 2>&1
if python3 "$PROBE" errors "$RUN_DIR/errors.sram" >"$TMP/errors.txt"; then
  ok "named FX error codes: $(cat "$TMP/errors.txt")"
else bad "FX error codes check failed: $(cat "$TMP/errors.txt" 2>/dev/null)"; fi

# 4. Gameplay state hash on/off and across Zig, C AOT, LLVM AOT, Wasm.
( cd "$RUN_DIR" && "$TMP/runner_audio" "$TMP/audio_fx.libyte" --noauto --no-audio --frames 5 --state-hash-abi --audio-render off_fx.wav ) >"$TMP/off_fx.run.log" 2>&1
( cd "$RUN_DIR" && "$TMP/runner_off" "$TMP/audio_fx.libyte" --noauto --no-audio --frames 5 --state-hash-abi --audio-render off_audio.wav ) >"$TMP/off_audio.run.log" 2>&1
SH_AUDIO="$(abi_hash "$TMP/off_fx.run.log")"; SH_OFF="$(abi_hash "$TMP/off_audio.run.log")"
[ "$SH_AUDIO" = "$SH" ] && ok "state hash equal: effects on == effects off ($SH)" || bad "state hash effects on/off differs: $SH vs $SH_AUDIO"
[ "$SH_OFF" = "$SH" ] && ok "state hash equal: AUDIO on == AUDIO off ($SH)" || bad "state hash AUDIO on/off differs: $SH vs $SH_OFF"

# C AOT and LLVM AOT for the effect demo.
mkdir -p "$TMP/c" "$TMP/ll"
( cd "$TMP/c" && "$LILAC" aot "$ROOT/tests/audio/audio_fx.lila" -o . >build.log 2>&1 \
  && cc -O2 -I. -I"$ROOT/runtime/src" -c lila_aot.c -o lila_aot.o >>build.log 2>&1 \
  && "$ZIG" build-exe "$TMP/rt_fx/runner.zig" lila_aot.o -O ReleaseSafe -lc -femit-bin="$TMP/c/p" ) >"$TMP/c/link.log" 2>&1
( cd "$TMP/ll" && "$LILAC" aot-llvm "$ROOT/tests/audio/audio_fx.lila" -o . >build.log 2>&1 \
  && "$ZIG" cc -c -O2 lila_aot.ll -o lila_aot.o >>build.log 2>&1 \
  && "$ZIG" build-exe "$TMP/rt_fx/runner.zig" lila_aot.o -O ReleaseSafe -lc -femit-bin="$TMP/ll/p" ) >"$TMP/ll/link.log" 2>&1
for be in c ll; do
  if [ -x "$TMP/$be/p" ]; then
    ( cd "$TMP/$be" && ./p "$TMP/audio_fx.libyte" --noauto --no-audio --frames 5 --aot --state-hash-abi --audio-render out.wav ) >"$TMP/$be/run.log" 2>&1
    hh="$(abi_hash "$TMP/$be/run.log")"
    [ "$hh" = "$SH" ] && ok "$be AOT state hash matches Zig ($hh)" || bad "$be AOT hash $hh != $SH"
    if python3 "$PROBE" same "$RUN_DIR/fx.wav" "$TMP/$be/out.wav" >"$TMP/$be/sha.txt"; then
      ok "$be AOT effect WAV is byte-identical to Zig (sha256 $(cat "$TMP/$be/sha.txt"))"
    else bad "$be AOT effect WAV differs from Zig: $(cat "$TMP/$be/sha.txt" 2>/dev/null)"; fi
  else
    bad "$be AOT effect build failed: $(tail -3 "$TMP/$be/build.log" "$TMP/$be/link.log")"
  fi
done

# 5. Wasm: state hash leg + three size points (off / audio on no FX / FX on).
for spec in "off:rt_off" "audio:rt_audio" "fx:rt_fx"; do
  name=${spec%%:*}; dir=${spec##*:}
  if ( cd "$TMP/$dir" && "$ZIG" build-exe wasm.zig -target wasm32-freestanding -mcpu=generic+simd128 -fno-entry -rdynamic -O ReleaseSmall -femit-bin="$TMP/w_$name.wasm" ) >"$TMP/wasm_$name.log" 2>&1; then
    ok "built Wasm SIMD engine ($name, $(stat -c '%s' "$TMP/w_$name.wasm") B)"
  else
    bad "Wasm $name build failed: $(tail -3 "$TMP/wasm_$name.log")"
  fi
done
for w in off audio fx; do
  if [ -f "$TMP/w_$w.wasm" ]; then
    WH="$(wasm_hash "$TMP/w_$w.wasm" "$TMP/audio_fx.libyte" 5)"
    [ "$WH" = "$SH" ] && ok "Wasm SIMD ($w) state hash matches Zig ($WH)" || bad "Wasm ($w) hash $WH != $SH"
  fi
done
if [ -f "$TMP/w_off.wasm" ] && [ -f "$TMP/w_audio.wasm" ] && [ -f "$TMP/w_fx.wasm" ]; then
  SZ_OFF=$(stat -c '%s' "$TMP/w_off.wasm"); SZ_AUDIO=$(stat -c '%s' "$TMP/w_audio.wasm"); SZ_FX=$(stat -c '%s' "$TMP/w_fx.wasm")
  echo "WASM_SIZE audio_off=$SZ_OFF audio_on_no_fx=$SZ_AUDIO audio_on_all_fx=$SZ_FX delta_audio=$((SZ_AUDIO - SZ_OFF)) delta_fx=$((SZ_FX - SZ_AUDIO))"
  [ "$SZ_AUDIO" -ge "$SZ_OFF" ] && ok "Wasm strip: AUDIO on/no FX ($SZ_AUDIO B) does not shrink below AUDIO off ($SZ_OFF B)" || bad "Wasm AUDIO on/no FX smaller than AUDIO off"
  [ "$SZ_FX" -gt "$SZ_AUDIO" ] && ok "Wasm strip: all-FX build ($SZ_FX B) is larger than no-FX build ($SZ_AUDIO B, delta +$((SZ_FX - SZ_AUDIO)) B)" || bad "Wasm all-FX build not larger than no-FX ($SZ_AUDIO -> $SZ_FX)"
else
  bad "missing Wasm size build"
fi
echo "NOTE: Wasm leg is state-hash only; wasm32-freestanding cannot write a WAV file, so Wasm effect output audio is not compared sample-for-sample."

# 6. Anti-vacuous legs. Each patches a copy of the FX-on engine, asserts
#    the marker landed before build, compiles, runs, and fails the FX check.
for spec in \
  "lp:audio_fx_lp:5:patch_lp:SABOTAGE_AUDIO_FX_LP_ZERO_LANDED:lp_zero:signal" \
  "delay:audio_fx_delay:15:patch_delay:SABOTAGE_AUDIO_FX_DELAY_FB_ZERO_LANDED:delay_zero:tail" \
  "clip:audio_fx_clip:5:patch_clip:SABOTAGE_AUDIO_FX_SOFTCLIP_BYPASS_LANDED:clip_bypass:softclip_peak"; do
  k=${spec%%:*}; rest=${spec#*:}; cart=${rest%%:*}; rest=${rest#*:}; frames=${rest%%:*}; rest=${rest#*:}
  patchcmd=${rest%%:*}; rest=${rest#*:}; marker=${rest%%:*}; rest=${rest#*:}
  checkcmd=${rest%%:*}; failcmd=${rest##*:}
  rm -rf "$TMP/rt_sab_$k"; cp -r "$TMP/rt_fx/." "$TMP/rt_sab_$k/"
  if python3 "$PROBE" "$patchcmd" "$TMP/rt_sab_$k/audio.zig" >/dev/null 2>&1; then
    if grep -qF "$marker" "$TMP/rt_sab_$k/audio.zig"; then
      echo "SABOTAGE audio fx $k landed"
      ok "SABOTAGE audio fx $k landed (marker present before build/run)"
    else bad "audio fx $k sabotage marker missing before run"; fi
  else bad "audio fx $k sabotage patch failed"; fi
  if ( cd "$TMP/rt_sab_$k" && "$ZIG" build-exe runner.zig -O ReleaseSafe -lc -femit-bin="$TMP/runner_sab_$k" ) >"$TMP/sab_${k}_build.log" 2>&1; then
    ok "sabotaged audio fx $k runner compiles"
    ( cd "$RUN_DIR" && "$TMP/runner_sab_$k" "$TMP/$cart.libyte" --noauto --no-audio --frames "$frames" --audio-render "sab_$k.wav" ) >"$TMP/sab_$k.run.log" 2>&1
    case "$checkcmd" in
      lp_zero) ck="python3 $PROBE lp_zero $RUN_DIR/lp.wav $RUN_DIR/sab_$k.wav" ;;
      delay_zero) ck="python3 $PROBE delay_zero $RUN_DIR/delay.wav $RUN_DIR/sab_$k.wav 2400" ;;
      clip_bypass) ck="python3 $PROBE clip_bypass $RUN_DIR/clip.wav $RUN_DIR/sab_$k.wav" ;;
    esac
    if $ck >"$TMP/sab_$k.check.txt" 2>&1; then
      ok "sabotage $k changes the output as predicted: $(cat "$TMP/sab_$k.check.txt")"
    else bad "sabotage $k check failed: $(cat "$TMP/sab_$k.check.txt" 2>/dev/null)"; fi
    case "$failcmd" in
      signal) fk="python3 $PROBE signal $RUN_DIR/sab_$k.wav" ;;
      tail) fk="python3 $PROBE tail $RUN_DIR/sab_$k.wav 2400" ;;
      softclip_peak) fk="python3 $PROBE softclip_peak $RUN_DIR/sab_$k.wav" ;;
    esac
    if $fk >/dev/null 2>&1; then
      bad "sabotaged $k render still passed the baseline expectation"
    else
      ok "baseline expectation fails on sabotaged $k render (anti-vacuous)"
    fi
  else
    bad "sabotaged audio fx $k runner build failed: $(tail -3 "$TMP/sab_${k}_build.log")"
  fi
done

echo "audio_fx gate: PASS=$PASS FAIL=$FAIL"
[ "$FAIL" -eq 0 ] || exit 1
exit 0
