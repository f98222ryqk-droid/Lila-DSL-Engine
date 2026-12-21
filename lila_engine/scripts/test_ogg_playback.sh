#!/usr/bin/env bash
# Slice 14c-3 gate: runtime Ogg playback through the 48 kHz mixer ABI,
# per-bus FX on decoded Ogg, live output sink (null / file capture / ALSA),
# named cap/no-device errors, cross-runtime state hash, Wasm sizes and three
# asserted anti-vacuous sabotage legs.
set -u
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
ZIG="${ZIG:-$HOME/.local/zig/zig}"
LILAC="$ROOT/compiler/target/release/lilac"
PROBE="$ROOT/scripts/check_ogg_playback_probe.py"
TMP="$(mktemp -d)"; trap 'rm -rf "$TMP"' EXIT
PASS=0; FAIL=0
ok(){ echo "PASS: $*"; PASS=$((PASS+1)); }
bad(){ echo "FAIL: $*"; FAIL=$((FAIL+1)); }
sha_of(){ sha256sum "$1" | cut -d' ' -f1; }
abi_hash(){ grep -oE 'state hash \(abi\): 0x[0-9A-F]+' "$1" | tail -1 | awk '{print $NF}'; }
wasm_hash(){ node "$ROOT/scripts/wasm_oriented_box.mjs" "$1" "$2" "$3" 2>&1 | grep -oE 'state=0x[0-9A-F]+' | cut -d= -f2; }

PIN="c0879b7f2cd22430e6a31b94f1c9dc543cca1fd2a5ddc243a95d5755f302e4b1"
STATE_HASH="0x0EE8340D99DBA6FF"
STEREO_IN_SHA="25593a4e222720bee1475335d4c83d52358a903f94c0b0e66e144f9a900f51aa"

# 0. Knob defaults and fixture pin.
grep -q 'pub const AUDIO_SINK: bool = false;' "$ROOT/runtime/src/engine_config.zig" \
  && grep -q 'pub const OGG: bool = false;' "$ROOT/runtime/src/engine_config.zig" \
  && ok "AUDIO_SINK and OGG default off in engine_config.zig" \
  || bad "AUDIO_SINK/OGG default not off in engine_config.zig"
grep -q 'audio_sink' "$ROOT/scripts/engine_profiles.sh" && grep -q 'P_audio_sink=0' "$ROOT/scripts/engine_profiles.sh" \
  && ok "audio_sink knob exists and defaults off in engine_profiles.sh" \
  || bad "engine_profiles.sh missing audio_sink knob default off"
[ "$(stat -c '%s' "$ROOT/tests/audio/stereo_couple.ogg")" = "5011" ] \
  && [ "$(sha_of "$ROOT/tests/audio/stereo_couple.ogg")" = "$STEREO_IN_SHA" ] \
  && ok "fixture stereo_couple.ogg pinned (5011 B, $STEREO_IN_SHA)" \
  || bad "fixture stereo_couple.ogg pin mismatch"

# 1. Compile fixtures.
for f in audio_ogg_fx audio_ogg_cap audio_fx; do
  if "$LILAC" build "$ROOT/tests/audio/$f.lila" -o "$TMP/$f.libyte" >"$TMP/$f.build.log" 2>&1; then
    ok "compiled tests/audio/$f.lila ($(stat -c '%s' "$TMP/$f.libyte") B)"
  else
    bad "$f build failed: $(tail -3 "$TMP/$f.build.log")"
  fi
done

# 2. Runtime trees: playback on (AUDIO/AUDIO_FX/OGG/AUDIO_SINK on), playback off
#    (AUDIO+AUDIO_FX on, OGG off) and Wasm playback off/on.
mkdir -p "$TMP/rt_on" "$TMP/rt_off" "$TMP/wasm_off" "$TMP/wasm_on"
cp -r "$ROOT/runtime/src/." "$TMP/rt_on/"
sed -i 's/pub const AUDIO: bool = false;/pub const AUDIO: bool = true;/; s/pub const AUDIO_FX: bool = false;/pub const AUDIO_FX: bool = true;/; s/pub const OGG: bool = false;/pub const OGG: bool = true;/; s/pub const AUDIO_SINK: bool = false;/pub const AUDIO_SINK: bool = true;/' "$TMP/rt_on/engine_config.zig"
grep -q 'pub const OGG: bool = true;' "$TMP/rt_on/engine_config.zig" && grep -q 'pub const AUDIO_SINK: bool = true;' "$TMP/rt_on/engine_config.zig" \
  && ok "temp playback-on config landed (AUDIO/AUDIO_FX/OGG/AUDIO_SINK)" || bad "playback-on config rewrite missed"
cp -r "$ROOT/runtime/src/." "$TMP/rt_off/"
sed -i 's/pub const AUDIO: bool = false;/pub const AUDIO: bool = true;/; s/pub const AUDIO_FX: bool = false;/pub const AUDIO_FX: bool = true;/' "$TMP/rt_off/engine_config.zig"
grep -q 'pub const OGG: bool = false;' "$TMP/rt_off/engine_config.zig" && grep -q 'pub const AUDIO: bool = true;' "$TMP/rt_off/engine_config.zig" \
  && ok "temp playback-off config landed (AUDIO/AUDIO_FX on, OGG off)" || bad "playback-off config rewrite missed"
cp -r "$TMP/rt_off/." "$TMP/wasm_off/"
cp -r "$ROOT/runtime/src/." "$TMP/wasm_on/"
sed -i 's/pub const AUDIO: bool = false;/pub const AUDIO: bool = true;/; s/pub const AUDIO_FX: bool = false;/pub const AUDIO_FX: bool = true;/; s/pub const OGG: bool = false;/pub const OGG: bool = true;/' "$TMP/wasm_on/engine_config.zig"

if ( cd "$TMP/rt_on" && "$ZIG" build-obj runner.zig -O ReleaseSafe -lc -femit-bin="$TMP/runner_on.o" \
     && "$ZIG" build-exe "$TMP/runner_on.o" -O ReleaseSafe -lc -femit-bin="$TMP/runner_on" ) >"$TMP/on_build.log" 2>&1; then
  ok "built playback-on runner"
else bad "playback-on runner build failed: $(tail -4 "$TMP/on_build.log")"; fi
if ( cd "$TMP/rt_off" && "$ZIG" build-obj runner.zig -O ReleaseSafe -lc -femit-bin="$TMP/runner_off.o" \
     && "$ZIG" build-exe "$TMP/runner_off.o" -O ReleaseSafe -lc -femit-bin="$TMP/runner_off" ) >"$TMP/off_build.log" 2>&1; then
  ok "built playback-off runner"
  if strings "$TMP/runner_off.o" | grep -q 'E_VORBIS_'; then
    bad "playback-off runner still links Ogg decode path (E_VORBIS_* decoder error strings present)"
  else
    ok "dead-feature strip: playback-off runner object links no decode path (no E_VORBIS_* decoder strings)"
  fi
else bad "playback-off runner build failed: $(tail -4 "$TMP/off_build.log")"; fi

# 3. Ogg+FX fixture: pinned WAV, sink capture exact bytes, cap named error.
mkdir -p "$TMP/run"
if [ -x "$TMP/runner_on" ] && [ -f "$TMP/audio_ogg_fx.libyte" ]; then
  ( cd "$TMP/run" && "$TMP/runner_on" "$TMP/audio_ogg_fx.libyte" --noauto --no-audio --frames 60 \
      --audio-render zig.wav --audio-sink capture:zig_sink.wav --sram fx.sram --state-hash-abi ) >"$TMP/run/fx.log" 2>&1
  rc=$?
  [ "$rc" -eq 0 ] && ok "Ogg+FX playback run exited 0" || bad "Ogg+FX playback run exited $rc: $(tail -3 "$TMP/run/fx.log")"
  if [ -f "$TMP/run/zig.wav" ] && python3 "$PROBE" signal "$TMP/run/zig.wav" >"$TMP/run/fx_info.txt"; then
    ok "Ogg+FX render carries signal: $(cat "$TMP/run/fx_info.txt")"
  else bad "Ogg+FX render missing/silent: $(cat "$TMP/run/fx_info.txt" 2>/dev/null)"; fi
  if [ -f "$TMP/run/zig.wav" ] && python3 "$PROBE" sha "$TMP/run/zig.wav" "$PIN" >"$TMP/run/pin.txt"; then
    ok "Ogg+FX pinned WAV sha256: $(cat "$TMP/run/pin.txt")"
  else bad "Ogg+FX pinned WAV sha mismatch: $(cat "$TMP/run/pin.txt" 2>/dev/null) want $PIN"; fi
  if [ -f "$TMP/run/zig.wav" ] && [ -f "$TMP/run/zig_sink.wav" ] && python3 "$PROBE" same "$TMP/run/zig.wav" "$TMP/run/zig_sink.wav" >"$TMP/run/sink_same.txt"; then
    ok "capture sink bytes equal offline --audio-render WAV sha256: $(cat "$TMP/run/sink_same.txt")"
  else bad "capture sink WAV differs from offline render"; fi
  python3 "$PROBE" sram_i32 "$TMP/run/fx.sram" 0 0 >/dev/null 2>&1 \
    && ok "audio_clip_load(clip, __ogg_data0) returned 0 in fixture" \
    || bad "audio_clip_load Ogg return code was not 0"
fi
if [ -x "$TMP/runner_on" ] && [ -f "$TMP/audio_ogg_cap.libyte" ]; then
  mkdir -p "$TMP/run/cap"
  ( cd "$TMP/run/cap" && "$TMP/runner_on" "$TMP/audio_ogg_cap.libyte" --noauto --no-audio --frames 1 --sram cap.sram ) >"$TMP/run/cap.log" 2>&1
  rc=$?
  if [ "$rc" -eq 0 ] && grep -qF 'E_AUDIO_CLIP_CAP' "$TMP/run/cap.log" \
     && python3 "$PROBE" sram_i32 "$TMP/run/cap/cap.sram" 0 -2 >/dev/null 2>&1; then
    ok "oversized Ogg (144000 mono frames) fails named E_AUDIO_CLIP_CAP (rc -2)"
  else bad "oversized Ogg did not fail named E_AUDIO_CLIP_CAP (rc=$rc, log: $(tail -2 "$TMP/run/cap.log"))"; fi
fi

# 4. Sink modes: null keeps hashes/WAV equal; missing ALSA device gives named
#    error and the game keeps running; state hash unchanged.
if [ -x "$TMP/runner_on" ] && [ -f "$TMP/audio_fx.libyte" ]; then
  for mode in off null; do
    mkdir -p "$TMP/run/$mode"
    if [ "$mode" = "null" ]; then
      ( cd "$TMP/run/$mode" && "$TMP/runner_on" "$TMP/audio_fx.libyte" --noauto --no-audio --frames 5 \
          --state-hash-abi --audio-render out.wav --audio-sink null ) >"$TMP/run/$mode/run.log" 2>&1
    else
      ( cd "$TMP/run/$mode" && "$TMP/runner_on" "$TMP/audio_fx.libyte" --noauto --no-audio --frames 5 \
          --state-hash-abi --audio-render out.wav ) >"$TMP/run/$mode/run.log" 2>&1
    fi
    rc=$?
    [ "$rc" -eq 0 ] || bad "sink=$mode run exited $rc"
    [ "$(abi_hash "$TMP/run/$mode/run.log")" = "$STATE_HASH" ] \
      && ok "state hash with sink=$mode stays $STATE_HASH" \
      || bad "state hash with sink=$mode moved: $(abi_hash "$TMP/run/$mode/run.log")"
  done
  if python3 "$PROBE" same "$TMP/run/off/out.wav" "$TMP/run/null/out.wav" >/dev/null 2>&1; then
    ok "null sink leaves --audio-render WAV byte-identical"
  else bad "null sink changed --audio-render WAV"; fi
  mkdir -p "$TMP/run/alsa"
  ( cd "$TMP/run/alsa" && "$TMP/runner_on" "$TMP/audio_fx.libyte" --noauto --no-audio --frames 5 \
      --state-hash-abi --audio-sink alsa:lila_missing_device ) >"$TMP/run/alsa/run.log" 2>&1
  rc=$?
  if [ "$rc" -eq 0 ] && grep -qF 'E_AUDIO_NO_DEVICE' "$TMP/run/alsa/run.log" \
     && [ "$(abi_hash "$TMP/run/alsa/run.log")" = "$STATE_HASH" ]; then
    ok "missing ALSA device reports named E_AUDIO_NO_DEVICE and game continues (state hash $STATE_HASH)"
  else bad "missing ALSA device path failed: rc=$rc log=$(tail -2 "$TMP/run/alsa/run.log")"; fi
fi

# 5. Cross-runtime state hash + Ogg+FX pinned WAV: C AOT, LLVM AOT.
for spec in "c:aot" "ll:aot-llvm"; do
  be=${spec%%:*}; sub=${spec##*:}
  mkdir -p "$TMP/$be"
  if ( cd "$TMP/$be" \
       && "$LILAC" "$sub" "$ROOT/tests/audio/audio_fx.lila" -o . >build_fx.log 2>&1 \
       && if [ "$be" = "c" ]; then cc -O2 -I. -I"$ROOT/runtime/src" -c lila_aot.c -o lila_aot.o >>build_fx.log 2>&1; else "$ZIG" cc -c -O2 lila_aot.ll -o lila_aot.o >>build_fx.log 2>&1; fi \
       && "$ZIG" build-exe "$TMP/runner_on.o" lila_aot.o -O ReleaseSafe -lc -femit-bin="$TMP/$be/p_fx" ) >"$TMP/$be/link_fx.log" 2>&1; then
    ( cd "$TMP/$be" && ./p_fx "$TMP/audio_fx.libyte" --noauto --no-audio --frames 5 --aot --state-hash-abi --audio-render fx_out.wav --audio-sink capture:fx_sink.wav ) >"$TMP/$be/run_fx.log" 2>&1
    rc=$?
    [ "$rc" -eq 0 ] && [ "$(abi_hash "$TMP/$be/run_fx.log")" = "$STATE_HASH" ] \
      && ok "$be AOT audio_fx: state hash $STATE_HASH with sink on" \
      || bad "$be AOT audio_fx state hash/run failed: rc=$rc hash=$(abi_hash "$TMP/$be/run_fx.log")"
    python3 "$PROBE" same "$TMP/$be/fx_out.wav" "$TMP/$be/fx_sink.wav" >/dev/null 2>&1 \
      && ok "$be AOT sink capture equals its offline WAV" || bad "$be AOT sink capture differs"
  else bad "$be AOT audio_fx build failed: $(tail -3 "$TMP/$be/build_fx.log" "$TMP/$be/link_fx.log")"; fi

  mkdir -p "$TMP/$be/ogg"
  if ( cd "$TMP/$be/ogg" \
       && "$LILAC" "$sub" "$ROOT/tests/audio/audio_ogg_fx.lila" -o . >build.log 2>&1 \
       && if [ "$be" = "c" ]; then cc -O2 -I. -I"$ROOT/runtime/src" -c lila_aot.c -o lila_aot.o >>build.log 2>&1; else "$ZIG" cc -c -O2 lila_aot.ll -o lila_aot.o >>build.log 2>&1; fi \
       && "$ZIG" build-exe "$TMP/runner_on.o" lila_aot.o -O ReleaseSafe -lc -femit-bin="$TMP/$be/ogg/p" ) >"$TMP/$be/ogg/link.log" 2>&1; then
    ( cd "$TMP/$be/ogg" && ./p "$TMP/audio_ogg_fx.libyte" --noauto --no-audio --frames 60 --aot --audio-render out.wav --audio-sink capture:sink.wav ) >"$TMP/$be/ogg/run.log" 2>&1
    rc=$?
    if [ "$rc" -eq 0 ] && python3 "$PROBE" sha "$TMP/$be/ogg/out.wav" "$PIN" >/dev/null 2>&1; then
      ok "$be AOT Ogg+FX WAV pinned sha256 matches Zig ($PIN)"
    else bad "$be AOT Ogg+FX WAV mismatch/failed rc=$rc"; fi
    python3 "$PROBE" same "$TMP/$be/ogg/out.wav" "$TMP/$be/ogg/sink.wav" >/dev/null 2>&1 \
      && ok "$be AOT Ogg+FX sink capture equals offline WAV" || bad "$be AOT Ogg+FX sink capture differs"
  else bad "$be AOT Ogg+FX build failed: $(tail -3 "$TMP/$be/ogg/build.log" "$TMP/$be/ogg/link.log")"; fi
done

# 6. Wasm: state hash on playback off/on + sizes.
for name in off on; do
  if ( cd "$TMP/wasm_$name" && "$ZIG" build-exe wasm.zig -target wasm32-freestanding -mcpu=generic+simd128 -fno-entry -rdynamic -O ReleaseSmall -femit-bin="$TMP/w_$name.wasm" ) >"$TMP/wasm_$name.log" 2>&1; then
    ok "built Wasm SIMD playback-$name engine ($(stat -c '%s' "$TMP/w_$name.wasm") B)"
  else bad "Wasm playback-$name build failed: $(tail -3 "$TMP/wasm_$name.log")"; fi
done
for name in off on; do
  if [ -f "$TMP/w_$name.wasm" ] && [ -f "$TMP/audio_fx.libyte" ]; then
    WH="$(wasm_hash "$TMP/w_$name.wasm" "$TMP/audio_fx.libyte" 5)"
    [ "$WH" = "$STATE_HASH" ] && ok "Wasm SIMD playback-$name state hash $WH" || bad "Wasm playback-$name hash $WH != $STATE_HASH"
  fi
done
if [ -f "$TMP/w_off.wasm" ] && [ -f "$TMP/w_on.wasm" ]; then
  SZ_OFF=$(stat -c '%s' "$TMP/w_off.wasm"); SZ_ON=$(stat -c '%s' "$TMP/w_on.wasm")
  echo "WASM_SIZE OGG_PLAYBACK off=$SZ_OFF on=$SZ_ON delta=$((SZ_ON - SZ_OFF))"
  [ "$SZ_ON" -ge "$SZ_OFF" ] && ok "Wasm OGG playback on/off size measured: on=$SZ_ON off=$SZ_OFF" || bad "Wasm playback-on smaller than off"
fi

# 7. Three asserted anti-vacuous sabotage legs. Each marker must be present in
#    the patched source before compile/run, and each sabotaged output must
#    fail the pinned/sink assertion.
sab_base="$TMP/rt_on"
SAB_OUT=""
sab_patch_build(){ # name patch_cmd src marker
  local name=$1 patch_cmd=$2 src=$3 marker=$4
  local d="$TMP/sab_$name"
  rm -rf "$d"; cp -r "$sab_base" "$d"
  if ! python3 "$PROBE" "$patch_cmd" "$d/$src" >"$TMP/sab_$name.patch.log" 2>&1; then
    bad "SABOTAGE $name patch failed: $(cat "$TMP/sab_$name.patch.log")"; return 1
  fi
  if ! grep -qF "$marker" "$d/$src"; then
    bad "SABOTAGE $name marker did not land before build"; return 1
  fi
  ok "SABOTAGE $name landed in $src before compile/run ($marker)"
  if ! ( cd "$d" && "$ZIG" build-exe runner.zig -O ReleaseSafe -lc -femit-bin="$d/runner_sab" ) >"$TMP/sab_$name.build.log" 2>&1; then
    bad "SABOTAGE $name build failed: $(tail -3 "$TMP/sab_$name.build.log")"; return 1
  fi
  mkdir -p "$d/run"
  SAB_DIR="$d"
  return 0
}

sabotage_build_run(){ # name patch_cmd src marker
  local name=$1 patch_cmd=$2 src=$3 marker=$4
  sab_patch_build "$name" "$patch_cmd" "$src" "$marker" || return 1
  ( cd "$SAB_DIR/run" && "$SAB_DIR/runner_sab" "$TMP/audio_ogg_fx.libyte" --noauto --no-audio --frames 60 --audio-render sab.wav ) >"$TMP/sab_$name.run.log" 2>&1
  local rc=$?
  [ "$rc" -eq 0 ] || { bad "SABOTAGE $name run exited $rc"; return 1; }
  if python3 "$PROBE" sha "$SAB_DIR/run/sab.wav" "$PIN" >/dev/null 2>&1; then
    bad "SABOTAGE $name survived: output still matches pinned sha"; return 1
  fi
  SAB_OUT="$SAB_DIR/run/sab.wav"
  return 0
}

if [ -f "$TMP/audio_ogg_fx.libyte" ]; then
  if sabotage_build_run busgain patch_bus audio.zig SABOTAGE_BUS_GAIN_LANDED; then
    ok "SABOTAGE skip-bus-gain caught: $(sha_of "$SAB_OUT") != pinned $PIN"
  fi
  if sabotage_build_run fxstage patch_fx audio.zig SABOTAGE_FX_STAGE_LANDED; then
    ok "SABOTAGE skip-FX-stage caught: $(sha_of "$SAB_OUT") != pinned $PIN"
  fi
  if sab_patch_build sinkswap patch_sink audio_sink.zig SABOTAGE_SINK_SWAP_LANDED; then
    ( cd "$SAB_DIR/run" && "$SAB_DIR/runner_sab" "$TMP/audio_ogg_fx.libyte" --noauto --no-audio --frames 60 --audio-render off.wav --audio-sink capture:sink.wav ) >"$TMP/sab_sinkswap.run.log" 2>&1
    rc=$?
    if [ "$rc" -eq 0 ] && python3 "$PROBE" sha "$SAB_DIR/run/off.wav" "$PIN" >/dev/null 2>&1; then
      ok "SABOTAGE sinkswap offline render still pinned $PIN"
      if python3 "$PROBE" same "$SAB_DIR/run/off.wav" "$SAB_DIR/run/sink.wav" >/dev/null 2>&1; then
        bad "SABOTAGE sinkswap survived: captured sink still equals offline WAV"
      else
        ok "SABOTAGE sinkswap caught: $(sha_of "$SAB_DIR/run/sink.wav") != offline $PIN"
      fi
    else bad "SABOTAGE sinkswap run/baseline failed rc=$rc: $(tail -2 "$TMP/sab_sinkswap.run.log")"; fi
  fi
fi

echo "ogg playback gate: PASS=$PASS FAIL=$FAIL"
[ "$FAIL" -eq 0 ] || exit 1
exit 0
