#!/usr/bin/env bash
# test_wasm_diff.sh — the wasm tier in the differential (Q16).
#
# Why this gate exists: run_diff.sh compares the interpreter against the AOT
# and LLVM backends on the NATIVE tier only, and test_wasm_fresh.sh proves the
# committed wasm bytes are a build of these sources. Neither one compares the
# wasm guest's STATE against the native engine, so a wasm-only divergence would
# pass both. This gate runs the same carts in web/lila.wasm (Node) and in
# runtime/runner and requires the same 64-bit state hash at every sample.
#
# The value compared is the ABI's own oracle: `lila_state_hash()` returns
# tt.stateHash(ADDR_FRAME) — the POST-frame counter. The runner's --state-hash
# chain prints tt.stateHash(frames-1) instead (the pre-increment loop index),
# so it is a DIFFERENT 4-byte argument over the same 2MB image and can never
# equal a guest readout. --state-hash-abi prints the ABI function, which is the
# same call on both tiers. Measured (2026-12-14, 300 frames):
#   micro     native(abi) 0xE85E576F5DEA1BF9  wasm 0xE85E576F5DEA1BF9
#   diff_core native(abi) 0x22A545E9BB0E8AA1  wasm 0x22A545E9BB0E8AA1
#
# What is compared: the full 64-bit state hash (frame counter + the Merkle
# chain over all 2MB of engine memory + the three diagnostic scalars) at
# frames 10, 20, ... 300, and the end hash. That covers the VM, the pools, the
# f32/f64 paths, the stream bytes and the draw list.
# What is NOT compared:
#   * the AUTOPILOT. The runner drives carts with autopilot(frame) unless
#     --noauto; this gate runs both tiers with NO INPUT (runner --noauto, the
#     guest writes nothing to ADDR_INPUT), so input-driven branching beyond
#     frame 0's initial state is not covered here — run_diff covers it on the
#     native tier, and a future slice can replay a movie on both tiers.
#   * AUDIO. audio.pull() advances the ADPCM decode state, which lives inside
#     c.mem and so inside the hash: the runner pulls every frame unless
#     --no-audio, and a browser host pulls only when it calls
#     lila_audio_fill() (which also writes samples into a c.mem scratch
#     window the runner never touches). Both tiers run with no pull here.
#   * PIXELS. This is a state gate; the picture gates are the render ones.
#
# Teeth: --teeth on the host writes one input bit on the last frame only. The
# guest must then disagree with the native hash, by name.
#
# Usage: scripts/test_wasm_diff.sh
set -uo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT"
OUT="${TMPDIR:-/tmp}/wasm_diff_gate"
rm -rf "$OUT"; mkdir -p "$OUT"

LILAC="$ROOT/compiler/target/release/lilac"
RUNNER="$ROOT/runtime/runner"
FRAMES=300
SAMPLE=10
CARTS=(demo/micro.lila demo/diff_core.lila demo/diff_pool.lila demo/diff_vec4.lila demo/diff_f64.lila demo/delay.lila demo/phys3d.lila demo/phys3d_bodies.lila demo/phys3d_spin.lila demo/phys3d_capsules.lila demo/phys3d_car.lila demo/phys3d_textured.lila demo/phys3d_mips.lila demo/phys3d_scene.lila demo/phys3d_hud.lila demo/phys3d_hud_text.lila demo/phys3d_carhud.lila demo/phys3d_softshadow.lila demo/phys3d_casters.lila demo/audio_mixer.lila demo/audio_spatial.lila)
# The recorded input movie and the carts that actually REACT to it. Measured
# (2026-12-14): a pulse in frames 0..58 compared with all-zero input, hashed at
# frame 60 where every input word is 0 in both runs, moves the state of EXACTLY
# six of the 26 demo carts: diff_garr micro demo19 demo17 delay voidrunner. The
# other twenty (and bench_cpu and the four runtime fixtures, which hold no key()
# at all) are input-blind: 6 of the 31 corpus carts read input. diff_core is in
# the list below by request, not because it branches — its key() calls are
# multiplied by zero (demo/diff_core.lila:26,52,53).
# absolute: native_abi_movie runs the runner from $OUT, and --movie is a path
MOVIE="$ROOT/scripts/movies/q17_inputs.txt"
MOVIE_FRAMES=120
MOVIE_CARTS=(demo/micro.lila demo/diff_core.lila demo/diff_garr.lila demo/demo19.lila demo/demo17.lila demo/delay.lila demo/voidrunner.lila)

PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); echo "  ok   $*"; }
bad() { FAIL=$((FAIL+1)); echo "  FAIL $*"; }

echo "== wasm tier in the differential =="

[ -x "$LILAC" ]  || { echo "  FAIL no lilac at $LILAC (cargo build --release)"; exit 1; }
[ -x "$RUNNER" ] || { echo "  FAIL no runner at $RUNNER (bash scripts/build_engine.sh mem_mb=2)"; exit 1; }
command -v node >/dev/null 2>&1 || { echo "  FAIL node is not installed — the guest cannot run"; exit 1; }

# The runner writes game.wav into its CWD every run. Run it from $OUT so this
# gate never leaves a (silent, --no-audio) WAV in the tree: test_front_ts.sh
# reads game.wav and would then see silence.
native_abi() { ( cd "$OUT" && "$RUNNER" "$1" --noauto --no-audio --frames "$2" --state-hash-abi 2>&1 \
    | grep -oE 'state hash \(abi\): 0x[0-9A-F]+' | grep -oE '0x[0-9A-F]+' ); }

native_abi_movie() { ( cd "$OUT" && "$RUNNER" "$1" --movie "$MOVIE" --no-audio --frames "$2" --state-hash-abi 2>&1 \
    | grep -oE 'state hash \(abi\): 0x[0-9A-F]+' | grep -oE '0x[0-9A-F]+' ); }

PROBED=0; SAMPLES=0
for c in "${CARTS[@]}"; do
  name=$(basename "$c" .lila)
  [ -f "$c" ] || { bad "$c LISTED BUT ABSENT (corpus rot)"; continue; }
  libyte="$OUT/$name.libyte"
  if ! "$LILAC" build "$c" -o "$libyte" > "$OUT/$name.build.log" 2>&1; then
    bad "E_WASM_DIFF $name: the cart does not build"; tail -3 "$OUT/$name.build.log"; continue
  fi
  node scripts/wasm_diff.mjs "$libyte" "$FRAMES" "$SAMPLE" > "$OUT/$name.wasm.log" 2>&1
  if [ $? -ne 0 ] || ! grep -q "^END $name " "$OUT/$name.wasm.log"; then
    bad "E_WASM_INIT $name: the guest did not run the cart"; tail -3 "$OUT/$name.wasm.log"; continue
  fi

  cart_ok=1; got=0; first_bad=""
  for ((k = SAMPLE; k <= FRAMES; k += SAMPLE)); do
    w=$(grep -oE "^CHAIN $name $k 0x[0-9A-F]+" "$OUT/$name.wasm.log" | grep -oE '0x[0-9A-F]+')
    n=$(native_abi "$libyte" "$k")
    if [ -z "$n" ]; then bad "E_WASM_DIFF $name: the native runner printed no state hash at frame $k"; cart_ok=0; break; fi
    if [ -z "$w" ]; then bad "E_WASM_DIFF $name: the guest printed no state hash at frame $k"; cart_ok=0; break; fi
    got=$((got+1))
    if [ "$n" != "$w" ]; then
      first_bad="E_WASM_DIFF $name diverges at frame $k: native $n, wasm $w"
      cart_ok=0; break
    fi
  done
  if [ "$cart_ok" -eq 1 ]; then
    endn=$(native_abi "$libyte" "$FRAMES")
    endw=$(grep -oE "^END $name frames=$FRAMES hash=0x[0-9A-F]+" "$OUT/$name.wasm.log" | grep -oE '0x[0-9A-F]+')
    if [ "$endn" = "$endw" ]; then
      ok "$name: $got/$((FRAMES / SAMPLE)) chain samples equal, end $endn both tiers"
      PROBED=$((PROBED+1)); SAMPLES=$((SAMPLES+got))
    else
      bad "E_WASM_DIFF $name end hash: native $endn, wasm $endw"
    fi
  else
    bad "$first_bad"
  fi
done

# ---- teeth: one input bit on the last frame must break the comparison ----
teeth_cart="$OUT/micro.libyte"
if [ -f "$teeth_cart" ]; then
  node scripts/wasm_diff.mjs "$teeth_cart" "$FRAMES" "$SAMPLE" --teeth > "$OUT/teeth.log" 2>&1
  if ! grep -q "^SABOTAGE input=0x1 at frame $((FRAMES - 1))" "$OUT/teeth.log"; then
    bad "the sabotage did not land (no SABOTAGE line from the guest)"
  else
    n=$(native_abi "$teeth_cart" "$FRAMES")
    w=$(grep -oE "^END micro frames=$FRAMES hash=0x[0-9A-F]+" "$OUT/teeth.log" | grep -oE '0x[0-9A-F]+')
    if [ "$n" = "$w" ]; then
      bad "the sabotaged guest still equals the native hash ($n) — the comparison has no teeth"
    else
      echo "   CORRUPT E_WASM_DIFF micro (sabotage landed: input bit 0 at frame $((FRAMES - 1))): native $n, wasm $w"
      PASS=$((PASS+1))
    fi
  fi
else
  bad "no micro cart to sabotage"
fi

# ---- the movie: the same recorded input on both tiers -------------------
if [ ! -f "$MOVIE" ]; then
  bad "E_WASM_DIFF_MOVIE the movie $MOVIE is missing"
else
  echo "  -- input movie $MOVIE ($(grep -cE '^0x' "$MOVIE") masks)"
  # one subdir per cart: the guest prints the .libyte basename (MOVIE/CHAIN/END),
  # so the file must be called <cart name>.libyte for the greps below.
  MDIR="$OUT/m"; mkdir -p "$MDIR"
  MOK=0; MSAMPLES=0
  for c in "${MOVIE_CARTS[@]}"; do
    name=$(basename "$c" .lila)
    [ -f "$c" ] || { bad "$c LISTED BUT ABSENT (corpus rot)"; continue; }
    libyte="$MDIR/$name.libyte"
    if ! "$LILAC" build "$c" -o "$libyte" > "$OUT/mv_$name.build.log" 2>&1; then
      bad "E_WASM_DIFF_MOVIE $name: the cart does not build"; continue
    fi
    node scripts/wasm_diff.mjs "$libyte" "$MOVIE_FRAMES" "$SAMPLE" --movie "$MOVIE" > "$OUT/mv_$name.wasm.log" 2>&1
    if [ $? -ne 0 ] || ! grep -q "^MOVIE $name masks=" "$OUT/mv_$name.wasm.log"; then
      bad "E_WASM_DIFF_MOVIE $name: the guest did not read the movie"; continue
    fi
    mine_ok=1; mgot=0
    for ((k = SAMPLE; k <= MOVIE_FRAMES; k += SAMPLE)); do
      w=$(grep -oE "^CHAIN $name $k 0x[0-9A-F]+" "$OUT/mv_$name.wasm.log" | grep -oE '0x[0-9A-F]+')
      n=$(native_abi_movie "$libyte" "$k")
      if [ -z "$n" ] || [ -z "$w" ]; then
        bad "E_WASM_DIFF_MOVIE $name: no hash at movie frame $k (native '${n}', guest '${w}')"; mine_ok=0; break
      fi
      mgot=$((mgot+1))
      if [ "$n" != "$w" ]; then
        bad "E_WASM_DIFF_MOVIE $name diverges at movie frame $k: native $n, wasm $w"; mine_ok=0; break
      fi
    done
    if [ "$mine_ok" -eq 1 ]; then
      mn=$(native_abi_movie "$libyte" "$MOVIE_FRAMES")
      mw=$(grep -oE "^END $name frames=$MOVIE_FRAMES hash=0x[0-9A-F]+" "$OUT/mv_$name.wasm.log" | grep -oE '0x[0-9A-F]+')
      if [ "$mn" = "$mw" ]; then
        ok "movie $name: $mgot/$((MOVIE_FRAMES / SAMPLE)) samples equal, end $mn both tiers"
        MOK=$((MOK+1)); MSAMPLES=$((MSAMPLES+mgot))
      else
        bad "E_WASM_DIFF_MOVIE $name end hash: native $mn, wasm $mw"
      fi
    fi
  done

  # the 2MB image itself, after the movie — not just the hash
  if [ -f "$MDIR/micro.libyte" ]; then
    node scripts/wasm_diff.mjs "$MDIR/micro.libyte" "$MOVIE_FRAMES" "$MOVIE_FRAMES" --movie "$MOVIE" --dump-mem "$OUT/mv_guest.bin" > /dev/null 2>&1
    ( cd "$OUT" && "$RUNNER" "$MDIR/micro.libyte" --movie "$MOVIE" --no-audio --frames $((MOVIE_FRAMES + 1)) --snapshot "$OUT/mv_nat@$MOVIE_FRAMES" > /dev/null 2>&1 )
    if [ -s "$OUT/mv_guest.bin" ] && [ -s "$OUT/mv_nat" ]; then
      DIFFN=$(python3 - "$OUT/mv_nat" "$OUT/mv_guest.bin" <<'PYEOF'
import sys
a = open(sys.argv[1], 'rb').read()[44:44 + 2097152]
b = open(sys.argv[2], 'rb').read()[:2097152]
print(sum(1 for i in range(min(len(a), len(b))) if a[i] != b[i]) + abs(len(a) - len(b)))
PYEOF
)
      if [ "$DIFFN" = "0" ]; then
        ok "movie micro: the 2MB engine images are identical ($DIFFN differing bytes)"
      else
        bad "E_WASM_DIFF_MOVIE micro: $DIFFN differing bytes between the 2MB images after the movie"
      fi
    else
      bad "E_WASM_DIFF_MOVIE micro: could not read the images for the byte diff"
    fi
  fi

  # teeth: one mask bit flipped in a TEMP COPY, for the guest only
  TEETH_MOVIE="$OUT/movie_teeth.txt"
  cp "$MOVIE" "$TEETH_MOVIE"
  node scripts/wasm_diff.mjs "$MDIR/micro.libyte" "$MOVIE_FRAMES" "$SAMPLE" --movie "$TEETH_MOVIE" --teeth-movie 60 > "$OUT/mv_teeth.log" 2>&1
  if ! grep -q "^SABOTAGE movie frame 60 0x" "$OUT/mv_teeth.log"; then
    bad "E_WASM_DIFF_MOVIE the movie sabotage did not land (no SABOTAGE line)"
  else
    tn=$(native_abi_movie "$MDIR/micro.libyte" "$MOVIE_FRAMES")
    tw=$(grep -oE "^END micro frames=$MOVIE_FRAMES hash=0x[0-9A-F]+" "$OUT/mv_teeth.log" | grep -oE '0x[0-9A-F]+')
    if [ "$tn" = "$tw" ]; then
      bad "E_WASM_DIFF_MOVIE the sabotaged movie still equals the native hash ($tn) — no teeth"
    else
      echo "   CORRUPT E_WASM_DIFF_MOVIE micro (sabotage landed: $(grep -oE '^SABOTAGE movie frame 60 .*' "$OUT/mv_teeth.log" | head -1)): native $tn, wasm $tw"
      PASS=$((PASS+1))
    fi
  fi
  if [ "$MOK" -gt 0 ]; then
    echo "  -- movie coverage: $MOK carts, $MSAMPLES chain samples"
  fi
fi

echo
if [ "$FAIL" -eq 0 ]; then
  echo "wasm differential gate: ALL GREEN ($PASS checks, $PROBED carts, $SAMPLES no-input chain samples, + the movie arm)"
  exit 0
fi
echo "wasm differential gate: FAIL ($PASS ok, $FAIL failed)"
exit 1
