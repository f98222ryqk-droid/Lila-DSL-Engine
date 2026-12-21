#!/usr/bin/env bash
# Slice 14a: 48 kHz Q1.15 mixer, four buses, 16 voices, offline WAV render.
set -u
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
ZIG="${ZIG:-$HOME/.local/zig/zig}"
LILAC="$ROOT/compiler/target/release/lilac"
PROBE="$ROOT/scripts/check_audio_probe.py"
TMP="$(mktemp -d)"; trap 'rm -rf "$TMP"' EXIT
PASS=0; FAIL=0
ok(){ echo "PASS: $*"; PASS=$((PASS+1)); }
bad(){ echo "FAIL: $*"; FAIL=$((FAIL+1)); }

# 1. Forge WAV bake: deterministic .lilawav matches committed fixtures.
if "$LILAC" forge wav "$ROOT/tests/audio/music.wav" -o "$TMP/music.lilawav" >"$TMP/bake.log" 2>&1 \
   && cmp -s "$TMP/music.lilawav" "$ROOT/tests/audio/music.lilawav"; then
  ok "forge wav music.wav -> music.lilawav matches committed ($(stat -c '%s' "$TMP/music.lilawav") B)"
else bad "forge wav music mismatch: $(cat "$TMP/bake.log")"; fi
if "$LILAC" forge wav "$ROOT/tests/audio/sfx.wav" -o "$TMP/sfx.lilawav" >"$TMP/bake2.log" 2>&1 \
   && cmp -s "$TMP/sfx.lilawav" "$ROOT/tests/audio/sfx.lilawav"; then
  ok "forge wav sfx.wav -> sfx.lilawav matches committed ($(stat -c '%s' "$TMP/sfx.lilawav") B, 8-bit mono converted to Q1.15)"
else bad "forge wav sfx mismatch: $(cat "$TMP/bake2.log")"; fi

# Named error fixtures.
for pair in bad_riff:E_WAV_BAD_RIFF bad_format:E_WAV_BAD_FORMAT compressed:E_WAV_COMPRESSED bad_bits:E_WAV_BAD_BITS bad_channels:E_WAV_BAD_CHANNELS bad_rate:E_WAV_BAD_RATE bad_data:E_WAV_BAD_DATA; do
  f="${pair%%:*}"; code="${pair##*:}"
  out="$("$LILAC" forge wav "$ROOT/tests/audio/errors/$f.wav" -o "$TMP/e.lilawav" 2>&1 || true)"
  rc=$?
  "$LILAC" forge wav "$ROOT/tests/audio/errors/$f.wav" -o "$TMP/e.lilawav" >/dev/null 2>&1; rc=$?
  if [ "$rc" -ne 0 ] && echo "$out" | grep -q "$code"; then
    ok "forge wav rejects $f with $code"
  else bad "forge wav $f: rc=$rc output=$out"; fi
done
out="$("$LILAC" forge wav "$ROOT/tests/audio/errors/does_not_exist.wav" -o "$TMP/e.lilawav" 2>&1 || true)"
"$LILAC" forge wav "$ROOT/tests/audio/errors/does_not_exist.wav" -o "$TMP/e.lilawav" >/dev/null 2>&1; rc=$?
if [ "$rc" -ne 0 ] && echo "$out" | grep -q 'E_WAV_BAD_FILE'; then
  ok "forge wav missing input trips E_WAV_BAD_FILE"
else bad "missing input: rc=$rc output=$out"; fi

# 2. Compile demo (one looping music voice on bus 1, one one-shot sfx on bus 2).
if "$LILAC" build "$ROOT/tests/audio/audio.lila" -o "$TMP/audio.libyte" >"$TMP/build.log" 2>&1; then
  ok "compiled tests/audio/audio.lila ($(stat -c '%s' "$TMP/audio.libyte") B)"
else bad "demo build failed: $(tail -3 "$TMP/build.log")"; fi

# Temp runners: knob on and knob off from the same source tree.
mkdir -p "$TMP/rt"; cp -r "$ROOT/runtime/src/." "$TMP/rt/"
sed -i 's/pub const AUDIO: bool = false;/pub const AUDIO: bool = true;/' "$TMP/rt/engine_config.zig"
if ( cd "$TMP/rt" && "$ZIG" build-exe runner.zig -O ReleaseSafe -lc -femit-bin="$TMP/runner_on" ) >"$TMP/onbuild.log" 2>&1; then
  ok "built runner (AUDIO on)"
else bad "AUDIO on runner build failed: $(tail -3 "$TMP/onbuild.log")"; fi
cp -r "$TMP/rt" "$TMP/rt_off"
sed -i 's/pub const AUDIO: bool = true;/pub const AUDIO: bool = false;/' "$TMP/rt_off/engine_config.zig"
if ( cd "$TMP/rt_off" && "$ZIG" build-exe runner.zig -O ReleaseSafe -lc -femit-bin="$TMP/runner_off" ) >"$TMP/offbuild.log" 2>&1; then
  ok "built runner (AUDIO off)"
else bad "AUDIO off runner build failed: $(tail -3 "$TMP/offbuild.log")"; fi

mkdir -p "$TMP/on" "$TMP/off"
( cd "$TMP/on" && "$TMP/runner_on" "$TMP/audio.libyte" --noauto --no-audio --frames 5 --state-hash-abi --audio-render out.wav ) >"$TMP/on/run.log" 2>&1
( cd "$TMP/off" && "$TMP/runner_off" "$TMP/audio.libyte" --noauto --no-audio --frames 5 --state-hash-abi --audio-render out.wav ) >"$TMP/off/run.log" 2>&1

# 3. Offline render: real signal, stated peak window [10000, 30000], stereo 48k.
if python3 "$PROBE" expect "$TMP/on/out.wav" 10000 30000 >"$TMP/on/peak.txt"; then
  ok "Zig render has real signal: $(cat "$TMP/on/peak.txt")"
else bad "Zig render signal/peak window failed: $(cat "$TMP/on/peak.txt" 2>/dev/null)"; fi
python3 "$PROBE" info "$TMP/on/out.wav" | sed 's/^/  audio: /'
if python3 "$PROBE" silent "$TMP/off/out.wav" >/dev/null; then
  ok "knob-off render is silent (peak 0)"
else bad "knob-off render is not silent"; fi

SH="$(grep -oE 'state hash \(abi\): 0x[0-9A-F]+' "$TMP/on/run.log" | tail -1 | awk '{print $NF}')"
OFFSH="$(grep -oE 'state hash \(abi\): 0x[0-9A-F]+' "$TMP/off/run.log" | tail -1 | awk '{print $NF}')"
[ -n "$SH" ] && ok "Zig knob-on state hash at tick 5 ($SH)" || bad "missing Zig knob-on state hash"
[ -n "$OFFSH" ] && [ "$SH" = "$OFFSH" ] && ok "state hash unchanged: knob on == knob off at tick 5 ($SH)" || bad "state hash moved: on=$SH off=$OFFSH"

# 4. Bus proof: mute music bus (gain 1.0 -> 0.0); predicted peak = sfx-only 10240.
sed 's/let b1 = audio_bus(1, 1.0);/let b1 = audio_bus(1, 0.0);/' "$ROOT/tests/audio/audio.lila" > "$TMP/mute.lila"
grep -q 'audio_bus(1, 0.0)' "$TMP/mute.lila" || bad "mute source rewrite did not land"
if "$LILAC" build "$TMP/mute.lila" -o "$TMP/mute.libyte" >"$TMP/mutebuild.log" 2>&1; then
  mkdir -p "$TMP/mute"
  ( cd "$TMP/mute" && "$TMP/runner_on" "$TMP/mute.libyte" --noauto --no-audio --frames 5 --audio-render out.wav ) >"$TMP/mute/run.log" 2>&1
  if python3 "$PROBE" mute "$TMP/on/out.wav" "$TMP/mute/out.wav" 10240 >"$TMP/mute/check.txt"; then
    ok "bus mute peak drops as predicted by Q8.8 gain rule: $(cat "$TMP/mute/check.txt")"
  else bad "bus mute check failed: $(cat "$TMP/mute/check.txt" 2>/dev/null)"; fi
else bad "muted demo build failed: $(tail -2 "$TMP/mutebuild.log")"; fi

# 5. C AOT and LLVM AOT: byte-identical WAV sha256 + equal state hash.
mkdir -p "$TMP/c" "$TMP/ll"
( cd "$TMP/c" && "$LILAC" aot "$ROOT/tests/audio/audio.lila" -o . >build.log 2>&1 \
  && cc -O2 -I. -I"$ROOT/runtime/src" -c lila_aot.c -o lila_aot.o >>build.log 2>&1 \
  && "$ZIG" build-exe "$TMP/rt/runner.zig" lila_aot.o -O ReleaseSafe -lc -femit-bin="$TMP/c/p" ) >"$TMP/c/link.log" 2>&1
( cd "$TMP/ll" && "$LILAC" aot-llvm "$ROOT/tests/audio/audio.lila" -o . >build.log 2>&1 \
  && "$ZIG" cc -c -O2 lila_aot.ll -o lila_aot.o >>build.log 2>&1 \
  && "$ZIG" build-exe "$TMP/rt/runner.zig" lila_aot.o -O ReleaseSafe -lc -femit-bin="$TMP/ll/p" ) >"$TMP/ll/link.log" 2>&1
[ -x "$TMP/c/p" ] || bad "C AOT audio build failed: $(tail -2 "$TMP/c/link.log")"
[ -x "$TMP/ll/p" ] || bad "LLVM AOT audio build failed: $(tail -2 "$TMP/ll/link.log")"
for be in c ll; do
  ( cd "$TMP/$be" && ./p "$TMP/audio.libyte" --noauto --no-audio --frames 5 --aot --state-hash-abi --audio-render out.wav ) >"$TMP/$be/run.log" 2>&1
  hh="$(grep -oE 'state hash \(abi\): 0x[0-9A-F]+' "$TMP/$be/run.log" | tail -1 | awk '{print $NF}')"
  [ "$hh" = "$SH" ] && ok "$be AOT state hash matches Zig at tick 5 ($hh)" || bad "$be AOT hash $hh != $SH"
  if python3 "$PROBE" same "$TMP/on/out.wav" "$TMP/$be/out.wav" >"$TMP/$be/sha.txt"; then
    ok "$be AOT rendered WAV is byte-identical to Zig (sha256 $(cat "$TMP/$be/sha.txt"))"
  else bad "$be AOT WAV differs from Zig: $(cat "$TMP/$be/sha.txt" 2>/dev/null)"; fi
done

# 6. Wasm SIMD: state hash only (Wasm has no host file writer in this engine).
if ( cd "$TMP/rt" && "$ZIG" build-exe wasm.zig -target wasm32-freestanding -mcpu=generic+simd128 -fno-entry -rdynamic -O ReleaseSmall -femit-bin="$TMP/a_on.wasm" ) >"$TMP/wasm_on.log" 2>&1; then
  ok "built Wasm SIMD engine (AUDIO on, $(stat -c '%s' "$TMP/a_on.wasm") B)"
else bad "Wasm AUDIO on build failed: $(tail -3 "$TMP/wasm_on.log")"; fi
if ( cd "$TMP/rt_off" && "$ZIG" build-exe wasm.zig -target wasm32-freestanding -mcpu=generic+simd128 -fno-entry -rdynamic -O ReleaseSmall -femit-bin="$TMP/a_off.wasm" ) >"$TMP/wasm_off.log" 2>&1; then
  ok "built Wasm SIMD engine (AUDIO off, $(stat -c '%s' "$TMP/a_off.wasm") B)"
else bad "Wasm AUDIO off build failed: $(tail -3 "$TMP/wasm_off.log")"; fi
WH="$(node "$ROOT/scripts/wasm_oriented_box.mjs" "$TMP/a_on.wasm" "$TMP/audio.libyte" 5 2>&1 | grep -oE 'state=0x[0-9A-F]+' | cut -d= -f2)"
[ "$WH" = "$SH" ] && ok "Wasm SIMD state hash matches Zig at tick 5 ($WH)" || bad "Wasm hash $WH != $SH"
echo "NOTE: Wasm leg is state-hash only; the wasm32-freestanding engine cannot write a rendered WAV to host disk."
if [ -f "$TMP/a_on.wasm" ] && [ -f "$TMP/a_off.wasm" ]; then
  SZ_ON=$(stat -c '%s' "$TMP/a_on.wasm"); SZ_OFF=$(stat -c '%s' "$TMP/a_off.wasm")
  echo "WASM_SIZE AUDIO on=$SZ_ON off=$SZ_OFF delta=$((SZ_ON - SZ_OFF))"
  [ "$SZ_ON" -ge "$SZ_OFF" ] && ok "Wasm size on/off measured: on=$SZ_ON off=$SZ_OFF delta=$((SZ_ON - SZ_OFF))" || bad "Wasm on smaller than off"
fi

# 7. Anti-vacuous: force mix output to zero, prove marker landed before run,
#    compile the sabotaged build first, then prove the gate fails on silence.
rm -rf "$TMP/sab"; cp -r "$TMP/rt/." "$TMP/sab/"
if python3 "$PROBE" patch "$TMP/sab/audio.zig"; then
  if grep -qF 'SABOTAGE_AUDIO_MIX_ZERO_LANDED' "$TMP/sab/audio.zig"; then
    echo "SABOTAGE audio mix zero landed"
    ok "SABOTAGE audio mix zero landed (marker present before build/run)"
  else bad "audio sabotage marker missing before run"; fi
else bad "audio sabotage patch failed"; fi
if ( cd "$TMP/sab" && "$ZIG" build-exe runner.zig -O ReleaseSafe -lc -femit-bin="$TMP/runner_sab" ) >"$TMP/sab_build.log" 2>&1; then
  ok "sabotaged audio runner compiles"
  mkdir -p "$TMP/sabrun"
  ( cd "$TMP/sabrun" && "$TMP/runner_sab" "$TMP/audio.libyte" --noauto --no-audio --frames 5 --audio-render out.wav ) >"$TMP/sabrun/run.log" 2>&1
  if python3 "$PROBE" silent "$TMP/sabrun/out.wav" >/dev/null; then
    ok "sabotaged mix renders silence (peak 0)"
  else bad "sabotaged mix was not silent"; fi
  if python3 "$PROBE" expect "$TMP/sabrun/out.wav" 10000 30000 >/dev/null 2>&1; then
    bad "silent sabotaged mix passed the audio gate"
  else
    ok "gate fails on silent sabotaged mix (anti-vacuous)"
  fi
else bad "sabotaged audio runner build failed: $(tail -3 "$TMP/sab_build.log")"; fi

echo "audio14 gate: PASS=$PASS FAIL=$FAIL"
[ "$FAIL" -eq 0 ] || exit 1
exit 0
