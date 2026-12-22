#!/usr/bin/env bash
# Slice 14d-2b/14d-2c gate: fixed-point CELT PCM decode and mixer playback.
# Base legs decode real Ogg Opus fixtures with the Zig probe and compare the
# PCM against soundfile (libsndfile 1.2.2) reference PCM checked in under
# tests/audio/*_ref.pcm (pinned by sha256, no self-hash comparison).
# Configs 0..15 are real libopus-encoded SILK/hybrid fixtures and must return
# E_OPUS_UNSUPPORTED_MODE with the exact config number.
# Three anti-vacuous decode legs patch a temp source copy (marker must land
# before compile) and require the sabotaged probe to produce PCM that fails
# the checker: skip the overlap-add tail, zero the pre-skip trim, skip the
# anti-collapse stage.
# Playback legs load __opus_dataN through audio_clip_load into the bounded
# MIX_CLIP_SAMPLES store (-2 E_AUDIO_CLIP_CAP, -3 named decode failure), pin
# plain and FX WAVs on Zig / C AOT / LLVM AOT, require capture sink bytes to
# equal offline WAV bytes, verify Wasm off/on size and native-decode strip,
# and assert two wiring sabotage legs (skip FX, drop last partial block).
set -u
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT" || exit 2
export HOME="${HOME:-/tmp}"
export PATH="$HOME/.cargo/bin:$PATH:$HOME/.local/zig"
export TMPDIR="${TMPDIR:-$HOME/tmp}"
mkdir -p "$TMPDIR"
ZIG="${ZIG:-$HOME/.local/zig/zig}"
PY="${PY:-python3}"
LILAC="${LILAC:-$ROOT/compiler/target/release/lilac}"
PLAY_PROBE="$ROOT/scripts/check_opus_playback_probe.py"
TMP="$(mktemp -d)"; trap 'rm -rf "$TMP"' EXIT
ZCACHE="$TMP/zigcache"
PASS=0; FAIL=0
ok(){ echo "PASS: $*"; PASS=$((PASS+1)); }
bad(){ echo "FAIL: $*"; FAIL=$((FAIL+1)); }
sha_of(){ sha256sum "$1" | cut -d' ' -f1; }
abi_hash(){ grep -oE 'state hash \(abi\): 0x[0-9A-F]+' "$1" | tail -1 | awk '{print $NF}'; }
wasm_hash(){ node "$ROOT/scripts/wasm_oriented_box.mjs" "$1" "$2" "$3" 2>&1 | grep -oE 'state=0x[0-9A-F]+' | cut -d= -f2; }

# 0. Fixture and reference PCM pins (reference PCM made by Python soundfile
#    0.14.0 / libsndfile 1.2.2; its sha256 is pinned here).
MUSIC="tests/audio/opus_music.opus"
MUSIC_SHA="34593252d36280a0676335c6fd613f60d5882ee4922a9239b3e316beca799f24"
MUSIC_REF="tests/audio/opus_music_ref.pcm"
MUSIC_REF_SHA="31f18388b6297a3f6ae95ac8ce5fefd4c9cb6692e3e2926a906af2382c999bfc"
MONO="tests/audio/opus_mono.opus"
MONO_SHA="544ebf67eb9189f38fbc649797e40999e4790a240c501dd2f22b4a770de5a189"
MONO_REF="tests/audio/opus_mono_ref.pcm"
MONO_REF_SHA="c4fd4ba9ec0b05e76d00298dfbd5b98aec0c4926ae9f622f3562af6cb180cd6e"
TRANS="tests/audio/opus_transient.opus"
TRANS_SHA="a544966e3247253383a699607c1da82fc17a698f12f472e1fe204d79e2023126"
TRANS_REF="tests/audio/opus_transient_ref.pcm"
TRANS_REF_SHA="095a453628b4b23393b35991777abef8c256a5a2774b077896e8f246e6761487"
CAP="tests/audio/opus_cap.opus"
CAP_SHA="189e71a8006d210fcad08547c0e8f181f350dfc783ee24529f4a59d7260e6ec3"

if [ "$(stat -c '%s' "$MUSIC")" = "7295" ] && [ "$(sha_of "$MUSIC")" = "$MUSIC_SHA" ] \
   && [ "$(stat -c '%s' "$MUSIC_REF")" = "76800" ] && [ "$(sha_of "$MUSIC_REF")" = "$MUSIC_REF_SHA" ]; then
  ok "music fixture 7295 B sha256 $MUSIC_SHA; soundfile ref 19200x2 sha256 $MUSIC_REF_SHA"
else
  bad "music fixture/reference pin mismatch"
fi
if [ "$(sha_of "$MONO")" = "$MONO_SHA" ] && [ "$(sha_of "$MONO_REF")" = "$MONO_REF_SHA" ] \
   && [ "$(sha_of "$TRANS")" = "$TRANS_SHA" ] && [ "$(sha_of "$TRANS_REF")" = "$TRANS_REF_SHA" ]; then
  ok "mono fixture/ref and transient fixture/ref pinned (libopus encoder + soundfile decoder)"
else
  bad "mono/transient fixture/reference pin mismatch"
fi
if [ "$(stat -c '%s' "$CAP")" = "23987" ] && [ "$(sha_of "$CAP")" = "$CAP_SHA" ]; then
  ok "cap fixture opus_cap.opus pinned (23987 B, 72000 stereo frames, sha256 $CAP_SHA)"
else
  bad "cap fixture pin mismatch: bytes=$(stat -c '%s' "$CAP") sha=$(sha_of "$CAP")"
fi

# 1. Build probe once from the real source.
PROBE="$TMP/probe"
if "$ZIG" build-exe runtime/src/opus_decode_probe.zig -O ReleaseFast \
    --cache-dir "$TMP/cache_base" -femit-bin="$PROBE" >"$TMP/build.log" 2>&1; then
  ok "probe builds (fixed-point CELT decoder)"
else
  tail -30 "$TMP/build.log"
  bad "probe build failed"
fi

# 2. Reference comparison legs: stereo music, mono CELT, stereo transient.
check_decode(){
  local name="$1" fixture="$2" ref="$3" ch="$4" frames="$5" samples="$6" corr="$7" rms="$8" ma="$9"
  local pcm="$TMP/$name.pcm" log="$TMP/$name.log" chk="$TMP/$name.chk"
  "$PROBE" "$fixture" "$pcm" >"$log" 2>&1
  local rc=$?
  if [ "$rc" -ne 0 ]; then
    bad "$name probe exited $rc: $(head -2 "$log" | tr '\n' ' ')"
    return
  fi
  if ! grep -qx "channels=$ch" "$log" || ! grep -qx "frames=$frames" "$log" || ! grep -qx "samples=$samples" "$log"; then
    bad "$name decoded shape mismatch: $(tr '\n' ' ' < "$log")"
    return
  fi
  if "$PY" scripts/check_opus_decode.py "$pcm" "$ref" "$ch" "$frames" "$corr" "$rms" "$ma" >"$chk" 2>&1; then
    ok "$name PCM vs soundfile reference: $(grep '^DECODE' "$chk")"
  else
    cat "$chk" | sed 's/^/   /'
    bad "$name PCM rejected vs soundfile reference"
  fi
}
check_decode music "$MUSIC" "$MUSIC_REF" 2 19200 38400 0.99999 8.0 32
check_decode mono "$MONO" "$MONO_REF" 1 1608 1608 0.99999 8.0 32
# Transient fixture has a tighter bound: base stays within 2 LSB / 0.45 RMS,
# while skipping anti-collapse shifts it to 8 LSB / 0.90 RMS.
check_decode transient "$TRANS" "$TRANS_REF" 2 7368 14736 0.999999 0.8 4

# 3. SILK/hybrid configs 0..15: real libopus-encoded fixtures, pinned by sha,
#    checked for the real first-packet TOC config, then rejected with the
#    exact config number in the error message.
SILK_SHAS=(
407e5c4e3aedb024a940747e22a65eea97baffc255e5093d9a0f4bc40515188f
2f7e74ab6a4c59a5117984a4790997776a54ebed0cab8ce1cb48fb58142ce924
40437c8c8265839d80254dba5a2addf3e5492f67eff193d8e4943538de4cb251
0f0f502d00583e5c9550193c6d09c43e34c89953a37bef6a3b04dbe9f94e47b8
c4f05f845b28043f78165fe84c99bf9218acae3209060a246ea5ed331a5f689b
6f4f4d13e88895c53d13b496025dc274c278ae9b50880cc150a2475fed423e97
8c803e126b33979860ea0a3be57a3e95b696b15fc7e966fa2bb3437647a688ff
2909376394214f5db619ddd4784c29253231e7be3677e77d7df7c66d92a86e98
ad1049ca45539021419587fe7dc19758661259753413d4de27955723c5d97a7a
336bdd695fde29cbb5efbe105282ce73d6b04fed244c609c867857599f71ccd5
bad67a3235ffed3e984a27ebddb5a3781901dba8cb4307dd0dd5f836a622fbc6
5ad6738e0c5ad9e93527ed3e7d57b25b5b4c7b7398d9a0db00e2d241048651d0
c55710ead0bb0ed969082ec57c2461b20687640597b032a61b65df2aac04f923
2d02410381123211c115f07ffa7b0f75d926d4b3d3a6c0498d1b7f0a00f0dba3
421708222d37ab2e1f7a26daec9417bf3d8e2ff4b0c5635bb8105421ef5a5400
a7ba3e3b8369db1e5c5ad0a2c38586686e298a409886650a6115ecb8efa684dd
)
REAL_TOC_CHECK="$TMP/toc_check.py"
cat > "$REAL_TOC_CHECK" <<'PY'
import sys
path, want = sys.argv[1], int(sys.argv[2])
d = open(path, 'rb').read()
pos = 0; pkt = b''; pkts = []
while pos + 27 <= len(d):
    if d[pos:pos+4] != b'OggS':
        raise SystemExit(1)
    nseg = d[pos+26]
    segs = d[pos+27:pos+27+nseg]
    pos += 27 + nseg
    body = d[pos:pos+sum(segs)]; pos += sum(segs)
    off = 0
    for s in segs:
        pkt += body[off:off+s]; off += s
        if s < 255:
            pkts.append(pkt); pkt = b''
if len(pkts) < 3 or pkts[0][:8] != b'OpusHead' or pkts[1][:8] != b'OpusTags':
    raise SystemExit(1)
if (pkts[2][0] >> 3) != want:
    raise SystemExit(1)
sys.exit(0)
PY
for c in $(seq 0 15); do
  f=$(printf "tests/audio/errors/opus_silk_c%02d.opus" "$c")
  if [ "$(sha_of "$f")" != "${SILK_SHAS[$c]}" ] || ! "$PY" "$REAL_TOC_CHECK" "$f" "$c"; then
    bad "real SILK/hybrid fixture config $c pin/TOC check failed ($f)"
    continue
  fi
  "$PROBE" "$f" "$TMP/silk_c$c.pcm" >"$TMP/silk_c$c.log" 2>&1
  rc=$?
  msg=$(head -1 "$TMP/silk_c$c.log")
  if [ "$rc" -ne 0 ] && [ "$msg" = "error[E_OPUS_UNSUPPORTED_MODE(config=$c)]" ]; then
    ok "real config $c fixture rejected: $msg"
  else
    bad "config $c wrong result rc=$rc msg='$msg'"
  fi
done

# 4. Anti-vacuous sabotage legs. Patch temp copy, assert marker landed before
#    compile, then require the sabotaged decode PCM to fail the checker.
sab_leg(){
  local name="$1" old="$2" new="$3" marker="$4" fixture="$5" ref="$6" ch="$7" frames="$8" corr="$9" rms="${10}" ma="${11}"
  local d="$TMP/sab_$name"
  mkdir -p "$d"
  cp runtime/src/opus_celt.zig runtime/src/opus_celt_tables.zig runtime/src/opus_range.zig \
     runtime/src/opus.zig runtime/src/ogg.zig runtime/src/opus_decode_probe.zig "$d/"
  if ! "$PY" - "$d/opus_celt.zig" "$old" "$new" <<'PY'
import sys
p, old, new = sys.argv[1], sys.argv[2], sys.argv[3]
s = open(p).read()
if old not in s:
    raise SystemExit("patch target not found")
open(p, "w").write(s.replace(old, new, 1))
PY
  then
    bad "SABOTAGE $name patch failed"; return
  fi
  if grep -qF "$marker" "$d/opus_celt.zig"; then
    echo "SABOTAGE $name landed"
    ok "SABOTAGE $name marker landed before compile ($marker)"
  else
    bad "SABOTAGE $name marker did not land"; return
  fi
  if ! "$ZIG" build-exe "$d/opus_decode_probe.zig" -O ReleaseFast \
      --cache-dir "$TMP/cache_$name" -femit-bin="$d/probe" >"$TMP/sab_$name.build" 2>&1; then
    tail -20 "$TMP/sab_$name.build"
    bad "SABOTAGE $name temp build failed"; return
  fi
  if ! "$d/probe" "$fixture" "$TMP/sab_$name.pcm" >"$TMP/sab_$name.run" 2>&1; then
    bad "SABOTAGE $name probe crashed instead of decoding"
    return
  fi
  if "$PY" scripts/check_opus_decode.py "$TMP/sab_$name.pcm" "$ref" "$ch" "$frames" "$corr" "$rms" "$ma" >"$TMP/sab_$name.chk" 2>&1; then
    bad "SABOTAGE $name survived: checker still passed"
  else
    echo "   $(grep '^FAIL:' "$TMP/sab_$name.chk" | head -1)"
    ok "SABOTAGE $name caught: sabotaged PCM rejected by checker"
  fi
}

sab_leg overlap-add-tail \
  '            const x2: i32 = mem[o + ii];' \
  '            const x2: i32 = 0; // SABOTAGE_SKIP_OVERLAP_TAIL_LANDED' \
  'SABOTAGE_SKIP_OVERLAP_TAIL_LANDED' \
  "$MUSIC" "$MUSIC_REF" 2 19200 0.99999 8.0 32
sab_leg preskip-zero \
  '                if (self.pre_skip_left > 0) {' \
  '                if (false and self.pre_skip_left > 0) { // SABOTAGE_ZERO_PRESKIP_LANDED' \
  'SABOTAGE_ZERO_PRESKIP_LANDED' \
  "$MUSIC" "$MUSIC_REF" 2 19200 0.99999 8.0 32
sab_leg anti-collapse-skip \
  '    if (anti_on) {' \
  '    if (false and anti_on) { // SABOTAGE_SKIP_ANTICOLLAPSE_LANDED' \
  'SABOTAGE_SKIP_ANTICOLLAPSE_LANDED' \
  "$TRANS" "$TRANS_REF" 2 7368 0.999999 0.8 4

# 5. Playback wiring: __opus_dataN through audio_clip_load, audio_play, four
#    buses/FX, offline render and capture sink. Plain and FX WAVs are pinned
#    across Zig, C AOT and LLVM AOT; cap and decode failures return -2 and -3.
PIN_PLAIN="8c4ab503fbde5d5f6076c4d755b8dafafa3739e1a1ffe41c22ca12cb68127b55"
PIN_FX="d0644ff0ffe2b0dc5adde8556f45b579d01a8ef668ecaad9c0b03929dd6c9797"
STATE_HASH="0x0EE8340D99DBA6FF"

for f in audio_opus_plain audio_opus_fx audio_opus_cap audio_opus_bad audio_fx; do
  if "$LILAC" build "$ROOT/tests/audio/$f.lila" -o "$TMP/$f.libyte" >"$TMP/$f.build.log" 2>&1; then
    ok "compiled tests/audio/$f.lila ($(stat -c '%s' "$TMP/$f.libyte") B)"
  else
    bad "$f build failed: $(tail -3 "$TMP/$f.build.log")"
  fi
done

mkdir -p "$TMP/rt_on" "$TMP/rt_off" "$TMP/wasm_a_off" "$TMP/wasm_a_on"
cp -r "$ROOT/runtime/src/." "$TMP/rt_on/"
sed -i 's/pub const AUDIO: bool = false;/pub const AUDIO: bool = true;/; s/pub const AUDIO_FX: bool = false;/pub const AUDIO_FX: bool = true;/; s/pub const OPUS: bool = false;/pub const OPUS: bool = true;/; s/pub const AUDIO_SINK: bool = false;/pub const AUDIO_SINK: bool = true;/' "$TMP/rt_on/engine_config.zig"
grep -q 'pub const OPUS: bool = true;' "$TMP/rt_on/engine_config.zig" && grep -q 'pub const AUDIO: bool = true;' "$TMP/rt_on/engine_config.zig" \
  && ok "temp playback-on config landed (AUDIO/AUDIO_FX/OPUS/AUDIO_SINK)" || bad "playback-on config rewrite missed"
cp -r "$ROOT/runtime/src/." "$TMP/rt_off/"
sed -i 's/pub const AUDIO: bool = false;/pub const AUDIO: bool = true;/; s/pub const AUDIO_FX: bool = false;/pub const AUDIO_FX: bool = true;/' "$TMP/rt_off/engine_config.zig"
grep -q 'pub const OPUS: bool = false;' "$TMP/rt_off/engine_config.zig" && grep -q 'pub const AUDIO_FX: bool = true;' "$TMP/rt_off/engine_config.zig" \
  && ok "temp playback-off config landed (AUDIO/AUDIO_FX on, OPUS off)" || bad "playback-off config rewrite missed"
cp -r "$TMP/rt_off/." "$TMP/wasm_a_off/"
cp -r "$ROOT/runtime/src/." "$TMP/wasm_a_on/"
sed -i 's/pub const AUDIO: bool = false;/pub const AUDIO: bool = true;/; s/pub const AUDIO_FX: bool = false;/pub const AUDIO_FX: bool = true;/; s/pub const OPUS: bool = false;/pub const OPUS: bool = true;/' "$TMP/wasm_a_on/engine_config.zig"

if ( cd "$TMP/rt_on" && "$ZIG" build-obj runner.zig -O ReleaseSafe -lc --cache-dir "$ZCACHE" -femit-bin="$TMP/runner_on.o" \
     && "$ZIG" build-exe "$TMP/runner_on.o" -O ReleaseSafe -lc --cache-dir "$ZCACHE" -femit-bin="$TMP/runner_on" ) >"$TMP/on_build.log" 2>&1; then
  ok "built OPUS-on native runner object + executable"
else bad "OPUS-on runner build failed: $(tail -4 "$TMP/on_build.log")"; fi
if ( cd "$TMP/rt_off" && "$ZIG" build-obj runner.zig -O ReleaseSafe -lc --cache-dir "$ZCACHE" -femit-bin="$TMP/runner_off.o" \
     && "$ZIG" build-exe "$TMP/runner_off.o" -O ReleaseSafe -lc --cache-dir "$ZCACHE" -femit-bin="$TMP/runner_off" ) >"$TMP/off_build.log" 2>&1; then
  ok "built OPUS-off native runner object + executable"
  if strings "$TMP/runner_off.o" | grep -qE 'E_OPUS_|lila_opus_probe'; then
    bad "OPUS-off runner object still carries Opus strings/export (dead-feature strip failed)"
  elif nm -a "$TMP/runner_off.o" 2>/dev/null | grep -qE 'opus_celt|opus_rt|lila_opus_probe'; then
    bad "OPUS-off runner object still carries Opus decode symbols"
  else
    ok "dead-feature strip: OPUS-off native object has no E_OPUS_* strings, no lila_opus_probe and no opus_celt/opus_rt symbols"
  fi
else bad "OPUS-off runner build failed: $(tail -4 "$TMP/off_build.log")"; fi

# 5.1 Zig playback: both fixtures, capture == offline WAV, clip load rc 0.
for pair in "plain:audio_opus_plain:$PIN_PLAIN" "fx:audio_opus_fx:$PIN_FX"; do
  name=${pair%%:*}; rest=${pair#*:}; cart=${rest%%:*}; pin=${rest##*:}
  mkdir -p "$TMP/run/$name"
  if [ -x "$TMP/runner_on" ] && [ -f "$TMP/$cart.libyte" ]; then
    ( cd "$TMP/run/$name" && "$TMP/runner_on" "$TMP/$cart.libyte" --noauto --no-audio --frames 60 \
        --audio-render out.wav --audio-sink capture:sink.wav --sram s.sram ) >"$TMP/run/$name/run.log" 2>&1
    rc=$?
    [ "$rc" -eq 0 ] && ok "Opus $name playback run exited 0" || bad "Opus $name playback exited $rc: $(tail -3 "$TMP/run/$name/run.log")"
    if [ -f "$TMP/run/$name/out.wav" ] && "$PY" "$PLAY_PROBE" signal "$TMP/run/$name/out.wav" >"$TMP/run/$name/info.txt"; then
      ok "Opus $name render carries signal: $(cat "$TMP/run/$name/info.txt")"
    else bad "Opus $name render missing/silent"; fi
    if [ -f "$TMP/run/$name/out.wav" ] && "$PY" "$PLAY_PROBE" sha "$TMP/run/$name/out.wav" "$pin" >/dev/null 2>&1; then
      ok "Opus $name WAV pinned sha256 matches Zig: $pin"
    else bad "Opus $name WAV sha mismatch (want $pin)"; fi
    if [ -f "$TMP/run/$name/out.wav" ] && [ -f "$TMP/run/$name/sink.wav" ] \
       && "$PY" "$PLAY_PROBE" same "$TMP/run/$name/out.wav" "$TMP/run/$name/sink.wav" >/dev/null 2>&1; then
      ok "Opus $name capture sink bytes equal offline --audio-render WAV"
    else bad "Opus $name capture sink differs from offline WAV"; fi
    "$PY" "$PLAY_PROBE" sram_i32 "$TMP/run/$name/s.sram" 0 0 >/dev/null 2>&1 \
      && ok "audio_clip_load(clip, __opus_data0) returned 0 ($name)" \
      || bad "audio_clip_load Opus return code was not 0 ($name)"
  fi
done

if [ -x "$TMP/runner_on" ] && [ -f "$TMP/audio_opus_cap.libyte" ]; then
  mkdir -p "$TMP/run/cap"
  ( cd "$TMP/run/cap" && "$TMP/runner_on" "$TMP/audio_opus_cap.libyte" --noauto --no-audio --frames 1 --sram cap.sram ) >"$TMP/run/cap.log" 2>&1
  rc=$?
  if [ "$rc" -eq 0 ] && grep -qF 'E_AUDIO_CLIP_CAP' "$TMP/run/cap.log" \
     && "$PY" "$PLAY_PROBE" sram_i32 "$TMP/run/cap/cap.sram" 0 -2 >/dev/null 2>&1; then
    ok "oversized Opus clip (144000 samples) fails named E_AUDIO_CLIP_CAP (rc -2)"
  else bad "oversized Opus clip did not fail named E_AUDIO_CLIP_CAP (rc=$rc, log: $(grep -E 'E_AUDIO|E_OPUS' "$TMP/run/cap.log" | head -1))"; fi
fi
if [ -x "$TMP/runner_on" ] && [ -f "$TMP/audio_opus_bad.libyte" ]; then
  mkdir -p "$TMP/run/bad"
  ( cd "$TMP/run/bad" && "$TMP/runner_on" "$TMP/audio_opus_bad.libyte" --noauto --no-audio --frames 1 --sram bad.sram ) >"$TMP/run/bad.log" 2>&1
  rc=$?
  if [ "$rc" -eq 0 ] && grep -qF 'E_OPUS_UNSUPPORTED_MODE(config=0)' "$TMP/run/bad.log" \
     && "$PY" "$PLAY_PROBE" sram_i32 "$TMP/run/bad/bad.sram" 0 -3 >/dev/null 2>&1; then
    ok "Opus decode failure (real SILK config 0) returns -3 with E_OPUS_UNSUPPORTED_MODE(config=0)"
  else bad "Opus decode failure path wrong (rc=$rc, log: $(grep -E 'E_OPUS' "$TMP/run/bad.log" | head -1))"; fi
fi

# 5.2 State hash on the fixed audio_fx cart at tick 5 stays unchanged with
#     OPUS off/on on Zig, C AOT, LLVM AOT and Wasm.
for name in on off; do
  if [ -x "$TMP/runner_$name" ] && [ -f "$TMP/audio_fx.libyte" ]; then
    mkdir -p "$TMP/run/hash_$name"
    ( cd "$TMP/run/hash_$name" && "$TMP/runner_$name" "$TMP/audio_fx.libyte" --noauto --no-audio --frames 5 --state-hash-abi ) >"$TMP/hash_$name.log" 2>&1
    h="$(abi_hash "$TMP/hash_$name.log")"
    [ "$h" = "$STATE_HASH" ] && ok "Zig OPUS $name state hash unchanged at tick 5 ($h)" \
      || bad "Zig OPUS $name state hash moved: got '$h' want $STATE_HASH"
  else bad "missing runner_$name or audio_fx cart for state hash"; fi
done

# 5.3 Cross-runtime Opus clip WAV pins and state hash: C AOT, LLVM AOT.
for spec in "c:aot" "ll:aot-llvm"; do
  be=${spec%%:*}; sub=${spec##*:}
  for pair in "plain:audio_opus_plain:$PIN_PLAIN" "fx:audio_opus_fx:$PIN_FX"; do
    name=${pair%%:*}; rest=${pair#*:}; cart=${rest%%:*}; pin=${rest##*:}
    mkdir -p "$TMP/$be/$name"
    if ( cd "$TMP/$be/$name" \
         && "$LILAC" "$sub" "$ROOT/tests/audio/$cart.lila" -o . >build.log 2>&1 \
         && if [ "$be" = "c" ]; then cc -O2 -I. -I"$ROOT/runtime/src" -c lila_aot.c -o lila_aot.o >>build.log 2>&1; else "$ZIG" cc -c -O2 lila_aot.ll -o lila_aot.o >>build.log 2>&1; fi \
         && "$ZIG" build-exe "$TMP/runner_on.o" lila_aot.o -O ReleaseSafe -lc --cache-dir "$ZCACHE" -femit-bin="$TMP/$be/$name/p" ) >"$TMP/$be/$name/link.log" 2>&1; then
      ( cd "$TMP/$be/$name" && ./p "$TMP/$cart.libyte" --noauto --no-audio --frames 60 --aot \
          --audio-render out.wav --audio-sink capture:sink.wav ) >"$TMP/$be/$name/run.log" 2>&1
      rc=$?
      if [ "$rc" -eq 0 ] && "$PY" "$PLAY_PROBE" sha "$TMP/$be/$name/out.wav" "$pin" >/dev/null 2>&1; then
        ok "$be AOT Opus $name WAV pinned sha256 matches Zig ($pin)"
      else bad "$be AOT Opus $name WAV mismatch/failed rc=$rc"; fi
      "$PY" "$PLAY_PROBE" same "$TMP/$be/$name/out.wav" "$TMP/$be/$name/sink.wav" >/dev/null 2>&1 \
        && ok "$be AOT Opus $name sink capture equals offline WAV" \
        || bad "$be AOT Opus $name sink capture differs"
    else bad "$be AOT Opus $name build failed: $(tail -3 "$TMP/$be/$name/build.log" "$TMP/$be/$name/link.log")"; fi
  done
  mkdir -p "$TMP/$be/hash"
  if ( cd "$TMP/$be/hash" \
       && "$LILAC" "$sub" "$ROOT/tests/audio/audio_fx.lila" -o . >build.log 2>&1 \
       && if [ "$be" = "c" ]; then cc -O2 -I. -I"$ROOT/runtime/src" -c lila_aot.c -o lila_aot.o >>build.log 2>&1; else "$ZIG" cc -c -O2 lila_aot.ll -o lila_aot.o >>build.log 2>&1; fi \
       && "$ZIG" build-exe "$TMP/runner_on.o" lila_aot.o -O ReleaseSafe -lc --cache-dir "$ZCACHE" -femit-bin="$TMP/$be/hash/p" ) >"$TMP/$be/hash/link.log" 2>&1; then
    ( cd "$TMP/$be/hash" && ./p "$TMP/audio_fx.libyte" --noauto --no-audio --frames 5 --aot --state-hash-abi ) >"$TMP/$be/hash/run.log" 2>&1
    h="$(abi_hash "$TMP/$be/hash/run.log")"
    [ "$h" = "$STATE_HASH" ] && ok "$be AOT (OPUS on) state hash unchanged at tick 5 ($h)" \
      || bad "$be AOT state hash moved: got '$h' want $STATE_HASH"
  else bad "$be AOT audio_fx build failed: $(tail -3 "$TMP/$be/hash/build.log" "$TMP/$be/hash/link.log")"; fi
done

# 5.4 Wasm with AUDIO/AUDIO_FX: OPUS off/on size, native-decode strip, hash.
for name in off on; do
  if ( cd "$TMP/wasm_a_$name" && "$ZIG" build-exe wasm.zig -target wasm32-freestanding -mcpu=generic+simd128 -fno-entry -rdynamic -O ReleaseSmall --cache-dir "$ZCACHE" -femit-bin="$TMP/wasm_a_$name.wasm" ) >"$TMP/wasm_a_$name.log" 2>&1; then
    ok "built Wasm SIMD audio engine (OPUS $name, $(stat -c '%s' "$TMP/wasm_a_$name.wasm") B)"
  else bad "Wasm audio OPUS $name build failed: $(tail -3 "$TMP/wasm_a_$name.log")"; fi
done
if [ -f "$TMP/wasm_a_off.wasm" ] && [ -f "$TMP/wasm_a_on.wasm" ]; then
  SZ_OFF=$(stat -c '%s' "$TMP/wasm_a_off.wasm"); SZ_ON=$(stat -c '%s' "$TMP/wasm_a_on.wasm")
  echo "WASM_SIZE OPUS_AUDIO off=$SZ_OFF on=$SZ_ON delta=$((SZ_ON - SZ_OFF))"
  [ "$SZ_ON" -gt "$SZ_OFF" ] && ok "Wasm OPUS audio on/off size measured: on=$SZ_ON off=$SZ_OFF delta=$((SZ_ON - SZ_OFF))" || bad "Wasm OPUS audio on did not grow"
  if ! grep -a -q 'E_OPUS_' "$TMP/wasm_a_off.wasm"; then
    ok "Wasm OPUS audio off contains no E_OPUS_* strings (dead-feature strip)"
  else bad "Wasm OPUS audio off contains E_OPUS_* strings"; fi
  if ! grep -a -qE 'E_OPUS_UNSUPPORTED_MODE|E_OPUS_OUTPUT_TOO_SMALL|E_OPUS_DECODE' "$TMP/wasm_a_on.wasm"; then
    ok "Wasm OPUS audio on carries no CELT decoder error strings (decode path native-only)"
  else bad "Wasm OPUS audio on carries CELT decoder error strings"; fi
  node --input-type=module -e '
import fs from "node:fs";
const [p, want] = [process.argv[1], process.argv[2]];
const {instance} = await WebAssembly.instantiate(fs.readFileSync(p), {});
const keys = Object.keys(instance.exports);
const hasProbe = keys.includes("lila_opus_probe");
const hasDecode = keys.some(k => k.includes("opus_decode"));
if (want === "off") {
  if (hasProbe || hasDecode) { console.error("unexpected Opus export in off Wasm"); process.exit(1); }
} else {
  if (!hasProbe || instance.exports.lila_opus_probe() !== 1 || hasDecode) { console.error("bad on Wasm Opus export surface"); process.exit(1); }
}
' "$TMP/wasm_a_off.wasm" off >"$TMP/wasm_exports_off.txt" 2>&1 \
    && ok "Wasm OPUS audio off exports no lila_opus_probe and no Opus decode export" \
    || bad "Wasm OPUS audio off export strip failed: $(cat "$TMP/wasm_exports_off.txt")"
  node --input-type=module -e '
import fs from "node:fs";
const [p, want] = [process.argv[1], process.argv[2]];
const {instance} = await WebAssembly.instantiate(fs.readFileSync(p), {});
const keys = Object.keys(instance.exports);
const hasProbe = keys.includes("lila_opus_probe");
const hasDecode = keys.some(k => k.includes("opus_decode"));
if (want === "off") {
  if (hasProbe || hasDecode) { console.error("unexpected Opus export in off Wasm"); process.exit(1); }
} else {
  if (!hasProbe || instance.exports.lila_opus_probe() !== 1 || hasDecode) { console.error("bad on Wasm Opus export surface"); process.exit(1); }
}
' "$TMP/wasm_a_on.wasm" on >"$TMP/wasm_exports_on.txt" 2>&1 \
    && ok "Wasm OPUS audio on exports parse probe only (returns 1), no Opus decode export (native-only)" \
    || bad "Wasm OPUS audio on export/probe failed: $(cat "$TMP/wasm_exports_on.txt")"
  for name in off on; do
    if [ -f "$TMP/audio_fx.libyte" ]; then
      h="$(wasm_hash "$TMP/wasm_a_$name.wasm" "$TMP/audio_fx.libyte" 5)"
      [ "$h" = "$STATE_HASH" ] && ok "Wasm SIMD OPUS $name state hash unchanged at tick 5 ($h)" \
        || bad "Wasm OPUS $name state hash moved: got '$h' want $STATE_HASH"
    fi
  done
else bad "missing Wasm audio OPUS off/on artifacts"; fi

# 5.5 Two asserted wiring sabotage legs: each marker must land before compile,
#     the sabotaged runner must run, and the output must leave the pinned hash.
sab_wire(){
  local name="$1" cmd="$2" src="$3" marker="$4"
  local d="$TMP/sab_w_$name"
  rm -rf "$d"; cp -r "$TMP/rt_on" "$d"
  if ! "$PY" "$PLAY_PROBE" "$cmd" "$d/$src" >"$TMP/sab_w_$name.patch.log" 2>&1; then
    bad "SABOTAGE $name patch failed: $(cat "$TMP/sab_w_$name.patch.log")"; return 1
  fi
  if ! grep -qF "$marker" "$d/$src"; then
    bad "SABOTAGE $name marker did not land before compile/run"; return 1
  fi
  ok "SABOTAGE $name marker landed before compile/run ($marker)"
  if ! ( cd "$d" && "$ZIG" build-exe runner.zig -O ReleaseSafe -lc --cache-dir "$ZCACHE" -femit-bin="$d/runner_sab" ) >"$TMP/sab_w_$name.build.log" 2>&1; then
    bad "SABOTAGE $name build failed: $(tail -3 "$TMP/sab_w_$name.build.log")"; return 1
  fi
  mkdir -p "$d/run"
  ( cd "$d/run" && "$d/runner_sab" "$TMP/audio_opus_fx.libyte" --noauto --no-audio --frames 60 --audio-render sab.wav ) >"$TMP/sab_w_$name.run.log" 2>&1
  local rc=$?
  [ "$rc" -eq 0 ] || { bad "SABOTAGE $name run exited $rc"; return 1; }
  if "$PY" "$PLAY_PROBE" sha "$d/run/sab.wav" "$PIN_FX" >/dev/null 2>&1; then
    bad "SABOTAGE $name survived: output still matches pinned FX sha"; return 1
  fi
  ok "SABOTAGE $name caught: $(sha_of "$d/run/sab.wav") != pinned FX $PIN_FX"
  return 0
}
if [ -f "$TMP/audio_opus_fx.libyte" ]; then
  sab_wire skip-fx patch_opus_fx audio.zig SABOTAGE_SKIP_OPUS_FX_LANDED
  sab_wire drop-tail patch_opus_tail opus_rt.zig SABOTAGE_DROP_LAST_PARTIAL_BLOCK_LANDED
else bad "missing audio_opus_fx cart for wiring sabotage legs"; fi

echo "opus_decode gate: PASS=$PASS FAIL=$FAIL"
[ "$FAIL" -eq 0 ] || exit 1
exit 0
