#!/usr/bin/env bash
# Slice 14c-2 gate: integer/fixed-point Vorbis PCM decode (OGG knob, native-only).
# Checks: fixture pins, forge ogg --decode WAV facts + pinned sha256, reference
# decoder tolerance (soundfile/libsndfile when present; named SKIP otherwise),
# cross-runtime Zig/C AOT/LLVM AOT hashes, OGG-off native binary carries no
# decoder error strings, and three asserted anti-vacuous sabotage legs.
set -u
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
ZIG="${ZIG:-$HOME/.local/zig/zig}"
LILAC="$ROOT/compiler/target/release/lilac"
GOOD="$ROOT/tests/audio/birdsong.ogg"
STEREO="$ROOT/tests/audio/stereo_couple.ogg"
CART="$ROOT/tests/audio/ogg_decode.lila"
TMP="$(mktemp -d)"; trap 'rm -rf "$TMP"' EXIT
PASS=0; FAIL=0; SKIP=0
ok(){ echo "PASS: $*"; PASS=$((PASS+1)); }
bad(){ echo "FAIL: $*"; FAIL=$((FAIL+1)); }
skip(){ echo "SKIP: $*"; SKIP=$((SKIP+1)); }
sha_of(){ sha256sum "$1" | cut -d' ' -f1; }
PY3="${PY3:-python3}"

GOOD_SHA="9af0ae39f3886cec113a9723d96825c3bcb814eaef5e67dbea4faf79dc1b8513"
STEREO_SHA_IN="25593a4e222720bee1475335d4c83d52358a903f94c0b0e66e144f9a900f51aa"
DECODE_SHA="2002c5435b147211ec6712cc198832eef3a1cde6b55f61b44cb21a1350ae5794"
STEREO_DECODE_SHA="d21b09381c5b7555f17c6d49d22d7710c560dab9a4acfe9f9e5ca7fcdf3898c9"

# 0. Fixtures: birdsong (mono) and the small stereo coupling fixture.
GB=$(stat -c '%s' "$GOOD")
[ "$GB" = "27589" ] && [ "$(sha_of "$GOOD")" = "$GOOD_SHA" ] \
  && ok "birdsong.ogg pinned: $GB B sha256 $GOOD_SHA" \
  || bad "birdsong.ogg pin mismatch: bytes=$GB sha=$(sha_of "$GOOD")"
SB=$(stat -c '%s' "$STEREO")
[ "$SB" = "5011" ] && [ "$SB" -lt 20480 ] && [ "$(sha_of "$STEREO")" = "$STEREO_SHA_IN" ] \
  && ok "stereo_couple.ogg pinned: $SB B (<20 KB) sha256 $STEREO_SHA_IN (CC0 music.wav first 4800 stereo frames, soundfile/libvorbis Vorbis encode)" \
  || bad "stereo_couple.ogg pin mismatch: bytes=$SB sha=$(sha_of "$STEREO")"

# 1. forge ogg --decode: birdsong and stereo WAVs + facts.
"$LILAC" forge ogg --decode "$GOOD" -o "$TMP/birdsong.wav" >"$TMP/dec_good.log" 2>&1
rc=$?
[ "$rc" -eq 0 ] && ok "forge ogg --decode birdsong.ogg succeeds" \
  || bad "forge ogg --decode birdsong.ogg failed rc=$rc: $(tail -2 "$TMP/dec_good.log")"
if [ -f "$TMP/birdsong.wav" ]; then
  H=$(sha_of "$TMP/birdsong.wav")
  [ "$H" = "$DECODE_SHA" ] && ok "birdsong decoded WAV sha256 pinned ($H, 288044 B)" \
    || bad "birdsong decoded WAV sha moved: $H want $DECODE_SHA"
  FACTS=$("$PY3" - "$TMP/birdsong.wav" <<'PY'
import sys, wave
w = wave.open(sys.argv[1], 'rb')
print(f"frames={w.getnframes()} channels={w.getnchannels()} rate={w.getframerate()} bits={w.getsampwidth()*8}")
PY
)
  [ "$FACTS" = "frames=144000 channels=1 rate=48000 bits=16" ] \
    && ok "birdsong WAV facts: $FACTS" \
    || bad "birdsong WAV facts: $FACTS"
fi
"$LILAC" forge ogg --decode "$STEREO" -o "$TMP/stereo.wav" >"$TMP/dec_stereo.log" 2>&1
rc=$?
[ "$rc" -eq 0 ] && ok "forge ogg --decode stereo_couple.ogg succeeds" \
  || bad "forge ogg --decode stereo_couple.ogg failed rc=$rc: $(tail -2 "$TMP/dec_stereo.log")"
if [ -f "$TMP/stereo.wav" ]; then
  H=$(sha_of "$TMP/stereo.wav")
  [ "$H" = "$STEREO_DECODE_SHA" ] && ok "stereo decoded WAV sha256 pinned ($H, 19244 B)" \
    || bad "stereo decoded WAV sha moved: $H want $STEREO_DECODE_SHA"
  FACTS=$("$PY3" - "$TMP/stereo.wav" <<'PY'
import sys, wave
w = wave.open(sys.argv[1], 'rb')
print(f"frames={w.getnframes()} channels={w.getnchannels()} rate={w.getframerate()} bits={w.getsampwidth()*8}")
PY
)
  [ "$FACTS" = "frames=4800 channels=2 rate=48000 bits=16" ] \
    && ok "stereo WAV facts: $FACTS" \
    || bad "stereo WAV facts: $FACTS"
fi

# 2. Reference comparison (soundfile 0.14.0 / libsndfile 1.2.2 / numpy 2.5.5
#    in the user venv when available). Pinned shas remain the always-on check;
#    the tool check re-measures tolerance and prints a named SKIP if absent.
REF_PY=""
for cand in "$HOME/venv/bin/python3" python3; do
  if command -v "$cand" >/dev/null 2>&1 && "$cand" -c 'import soundfile, numpy' >/dev/null 2>&1; then
    REF_PY="$cand"; break
  fi
done
if [ -n "$REF_PY" ] && [ -f "$TMP/birdsong.wav" ] && [ -f "$TMP/stereo.wav" ]; then
  "$REF_PY" - "$ROOT/tests/audio/birdsong.ogg" "$TMP/birdsong.wav" "$ROOT/tests/audio/stereo_couple.ogg" "$TMP/stereo.wav" <<'PY'
import sys, numpy as np, soundfile as sf
print(f"REF tool: soundfile {sf.__version__}, libsndfile {sf.__libsndfile_version__}, numpy {np.__version__}")
ok = True
for name, ogg, wav in [("birdsong", sys.argv[1], sys.argv[2]), ("stereo_couple", sys.argv[3], sys.argv[4])]:
    ref, sr = sf.read(ogg, dtype='int16', always_2d=False)
    our, osr = sf.read(wav, dtype='int16', always_2d=False)
    r = ref.astype(np.float64).reshape(-1); o = our.astype(np.float64).reshape(-1)
    if r.shape != o.shape or sr != osr:
        print(f"REF {name}: shape/sr mismatch ref={r.shape}@{sr} our={o.shape}@{osr}"); ok = False; continue
    d = np.abs(r - o)
    mx = float(d.max())
    rms = float(np.sqrt(np.mean((r - o) ** 2)))
    corr = float(np.corrcoef(r, o)[0, 1])
    # 16-bit full scale = 32768. Tolerance: max < 2% FS (655.36), RMS < 0.5% FS (163.84).
    good = mx < 655.36 and rms < 163.84 and corr >= 0.9999
    print(f"REF {name}: frames={len(o)} max_abs={mx:.6g} rms={rms:.6g} corr={corr:.12f} tolerance={'PASS' if good else 'FAIL'} (max<655.36 rms<163.84 corr>=0.9999)")
    ok = ok and good
sys.exit(0 if ok else 1)
PY
  rc=$?
  [ "$rc" -eq 0 ] && ok "reference decoder comparison within tolerance on both fixtures" \
    || bad "reference decoder comparison failed tolerance (rc=$rc)"
else
  skip "reference comparison — soundfile/numpy not present (pinned sha checks above still ran)"
fi

# 3. Native runtime trees: OGG off (default) and OGG on.
mkdir -p "$TMP/rt_off" "$TMP/rt_on"
cp -r "$ROOT/runtime/src/." "$TMP/rt_off/"
cp -r "$TMP/rt_off/." "$TMP/rt_on/"
sed -i 's/pub const OGG: bool = false;/pub const OGG: bool = true;/' "$TMP/rt_on/engine_config.zig"
grep -q 'pub const OGG: bool = true;' "$TMP/rt_on/engine_config.zig" \
  && ok "temp OGG-on engine_config.zig rewritten" \
  || bad "temp OGG-on config rewrite did not land"

if ( cd "$TMP/rt_off" && "$ZIG" build-obj runner.zig -O ReleaseSafe -lc -femit-bin="$TMP/runner_off.o" ) >"$TMP/runner_off.log" 2>&1; then
  if strings "$TMP/runner_off.o" | grep -q 'E_VORBIS_UNSUPPORTED_FLOOR0'; then
    bad "OGG off runner object still contains decoder error strings"
  else
    ok "OGG off native runner object links no decoder code (no E_VORBIS_* strings)"
  fi
else bad "OGG off runner build failed: $(tail -3 "$TMP/runner_off.log")"; fi
if ( cd "$TMP/rt_on" && "$ZIG" build-obj runner.zig -O ReleaseSafe -lc -femit-bin="$TMP/runner_on.o" \
     && "$ZIG" build-exe "$TMP/runner_on.o" -O ReleaseSafe -lc -femit-bin="$TMP/runner_on" ) >"$TMP/runner_on.log" 2>&1; then
  ok "built native OGG on runner"
else bad "OGG on runner build failed: $(tail -3 "$TMP/runner_on.log")"; fi

# 4. Cross-runtime decode of the Lila baked-ogg cart: Zig interp, C AOT, LLVM AOT.
if [ -x "$TMP/runner_on" ]; then
  if "$LILAC" build "$CART" -o "$TMP/decode.libyte" >"$TMP/cart.log" 2>&1; then
    ok "compiled ogg_decode.lila (baked birdsong.ogg via ogg_file)"
    mkdir -p "$TMP/run_zig"
    ( cd "$TMP/run_zig" && "$TMP/runner_on" "$TMP/decode.libyte" --frames 0 --ogg-decode-out "$TMP/zig.wav" >run.log 2>&1 )
    rc=$?
    if [ "$rc" -eq 0 ] && [ -f "$TMP/zig.wav" ]; then
      H=$(sha_of "$TMP/zig.wav")
      [ "$H" = "$DECODE_SHA" ] && ok "Zig interpreter decode WAV sha256 $H" \
        || bad "Zig interpreter decode WAV sha differs: $H want $DECODE_SHA"
    else bad "Zig interpreter decode run failed rc=$rc: $(tail -3 "$TMP/run_zig/run.log" 2>/dev/null)"; fi
  else bad "ogg_decode.lila build failed: $(tail -3 "$TMP/cart.log")"; fi
  for spec in "c:aot" "ll:aot-llvm"; do
    be=${spec%%:*}; sub=${spec##*:}
    mkdir -p "$TMP/$be"
    if ( cd "$TMP/$be" \
         && "$LILAC" "$sub" "$CART" -o . >build.log 2>&1 \
         && if [ "$be" = "c" ]; then cc -O2 -I. -I"$ROOT/runtime/src" -c lila_aot.c -o lila_aot.o >>build.log 2>&1; else "$ZIG" cc -c -O2 lila_aot.ll -o lila_aot.o >>build.log 2>&1; fi \
         && "$ZIG" build-exe "$TMP/runner_on.o" lila_aot.o -O ReleaseSafe -lc -femit-bin="$TMP/$be/p" ) >"$TMP/$be/link.log" 2>&1; then
      ( cd "$TMP/$be" && ./p "$TMP/decode.libyte" --frames 0 --aot --ogg-decode-out "$TMP/$be/out.wav" >run.log 2>&1 )
      rc=$?
      if [ "$rc" -eq 0 ] && [ -f "$TMP/$be/out.wav" ]; then
        H=$(sha_of "$TMP/$be/out.wav")
        [ "$H" = "$DECODE_SHA" ] && ok "$be AOT decode WAV sha256 $H (matches Zig)" \
          || bad "$be AOT decode WAV sha differs: $H want $DECODE_SHA"
      else bad "$be AOT decode run failed rc=$rc: $(tail -3 "$TMP/$be/run.log" 2>/dev/null)"; fi
    else bad "$be AOT build failed: $(tail -4 "$TMP/$be/build.log" "$TMP/$be/link.log")"; fi
  done
fi

# 5. Anti-vacuous sabotage legs. Each sabotage must land (marker present),
#    compile, and change the output against the pinned baseline.
mkdir -p "$TMP/sab_base"
cp -r "$ROOT/runtime/src/." "$TMP/sab_base/"
cat >"$TMP/sab_base/sab_tool.zig" <<'ZIG'
const std = @import("std");
const v = @import("vorbis.zig");
pub fn main(init: std.process.Init) !void {
    const io = init.io;
    const arena = init.arena.allocator();
    const args = try init.minimal.args.toSlice(arena);
    if (args.len < 3) return error.Usage;
    var dir = try std.Io.Dir.cwd().openDir(io, ".", .{});
    defer dir.close(io);
    const buf = try arena.alloc(u8, 2_000_000);
    const bytes = dir.readFile(io, args[1], buf) catch return error.ReadFailed;
    const st = try v.decodeOggToWav(std.heap.page_allocator, bytes, args[2]);
    std.debug.print("frames={d} channels={d} rate={d}\n", .{ st.frames, st.channels, st.sample_rate });
}
ZIG

sabotage_apply(){ # name old new
  local name=$1 old=$2 new=$3
  rm -rf "$TMP/sab_$name"
  cp -r "$TMP/sab_base" "$TMP/sab_$name"
  python3 - "$TMP/sab_$name/vorbis.zig" "$name" "$old" "$new" <<'PY'
import sys
p, name, old, new = sys.argv[1:5]
s = open(p).read()
n = s.count(old)
if n != 1:
    print(f"sabotage {name}: expected 1 match, got {n}", file=sys.stderr)
    sys.exit(2)
open(p, 'w').write(s.replace(old, new, 1))
PY
  local applied=$?
  if [ "$applied" -eq 0 ] && grep -q "SABOTAGE_${name^^}_LANDED" "$TMP/sab_$name/vorbis.zig"; then
    ok "SABOTAGE $name marker landed before compile"
  else bad "SABOTAGE $name marker did not land"; return 1; fi
  if ( cd "$TMP/sab_$name" && "$ZIG" build-exe sab_tool.zig -O ReleaseFast -femit-bin="$TMP/sab_$name/tool" ) >"$TMP/sab_$name/build.log" 2>&1; then
    ok "SABOTAGE $name compiles"
  else bad "SABOTAGE $name build failed: $(tail -3 "$TMP/sab_$name/build.log")"; return 1; fi
  return 0
}

sabotage_run(){ # name fixture
  local name=$1 fixture=$2
  ( cd "$TMP/sab_$name" && ./tool "$fixture" "$TMP/sab_$name/out.wav" >run.log 2>&1 )
  local rc=$?
  if [ "$rc" -ne 0 ] || [ ! -f "$TMP/sab_$name/out.wav" ]; then
    bad "SABOTAGE $name decode failed rc=$rc: $(tail -3 "$TMP/sab_$name/run.log" 2>/dev/null)"; return 1
  fi
  return 0
}

# 5a. Floor 1 curve product forced to zero -> silent output, gate fails.
if sabotage_apply "floor" "const prod = self.res[ch][i] * @as(i64, curve[i]);" "const prod = self.res[ch][i] * @as(i64, curve[i]) * 0; // SABOTAGE_FLOOR_LANDED" \
   && sabotage_run "floor" "$GOOD"; then
  H=$(sha_of "$TMP/sab_floor/out.wav")
  PEAK=$("$PY3" - "$TMP/sab_floor/out.wav" <<'PY'
import sys, wave, array
w = wave.open(sys.argv[1], 'rb'); a = array.array('h'); a.frombytes(w.readframes(w.getnframes()))
print(max((abs(x) for x in a), default=0))
PY
)
  if [ "$H" != "$DECODE_SHA" ] && [ "$PEAK" = "0" ]; then
    ok "floor1-zero sabotage caught: peak=$PEAK (silent), WAV sha=$H != baseline"
  else bad "floor1-zero sabotage not caught: peak=$PEAK sha=$H baseline=$DECODE_SHA"; fi
fi

# 5b. Overlap-add tail zeroed -> boundary samples jump, WAV hash changes.
if sabotage_apply "overlap" "self.prev_win[ch][j] = self.y[ch][right_start + j];" "self.prev_win[ch][j] = 0; // SABOTAGE_OVERLAP_LANDED" \
   && sabotage_run "overlap" "$GOOD"; then
  H=$(sha_of "$TMP/sab_overlap/out.wav")
  if [ "$H" != "$DECODE_SHA" ]; then
    ok "overlap-tail-zero sabotage caught: WAV sha=$H != baseline"
  else bad "overlap-tail-zero sabotage survived (sha unchanged $H)"; fi
fi

# 5c. Inverse coupling skipped on the stereo fixture -> output changes.
if sabotage_apply "coupling" "var rev_cs: usize = mapping.coupling_count;" "var rev_cs: usize = mapping.coupling_count * 0; // SABOTAGE_COUPLING_LANDED" \
   && sabotage_run "coupling" "$STEREO"; then
  H=$(sha_of "$TMP/sab_coupling/out.wav")
  if [ "$H" != "$STEREO_DECODE_SHA" ]; then
    ok "inverse-coupling-skip sabotage caught on stereo_couple: WAV sha=$H != baseline"
  else bad "inverse-coupling-skip sabotage survived on stereo_couple (sha unchanged $H)"; fi
fi

echo "RESULT: PASS=$PASS FAIL=$FAIL SKIP=$SKIP"
[ "$FAIL" -eq 0 ]
