#!/usr/bin/env bash
# Slice 14d-2b gate: fixed-point CELT PCM decode.
# Base legs decode real Ogg Opus fixtures with the Zig probe and compare the
# PCM against soundfile (libsndfile 1.2.2) reference PCM checked in under
# tests/audio/*_ref.pcm (pinned by sha256, no self-hash comparison).
# Configs 0..15 are real libopus-encoded SILK/hybrid fixtures and must return
# E_OPUS_UNSUPPORTED_MODE with the exact config number.
# Three anti-vacuous legs patch a temp source copy (marker must land before
# compile) and require the sabotaged probe to produce PCM that fails the checker:
#   - skip the overlap-add tail
#   - zero the pre-skip trim
#   - skip the anti-collapse stage
set -u
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT" || exit 2
export HOME="${HOME:-/tmp}"
export PATH="$HOME/.cargo/bin:$PATH:$HOME/.local/zig"
export TMPDIR="${TMPDIR:-$HOME/tmp}"
mkdir -p "$TMPDIR"
ZIG="${ZIG:-$HOME/.local/zig/zig}"
PY="${PY:-python3}"
TMP="$(mktemp -d)"; trap 'rm -rf "$TMP"' EXIT
PASS=0; FAIL=0
ok(){ echo "PASS: $*"; PASS=$((PASS+1)); }
bad(){ echo "FAIL: $*"; FAIL=$((FAIL+1)); }
sha_of(){ sha256sum "$1" | cut -d' ' -f1; }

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

echo "opus_decode gate: PASS=$PASS FAIL=$FAIL"
[ "$FAIL" -eq 0 ] || exit 1
exit 0
