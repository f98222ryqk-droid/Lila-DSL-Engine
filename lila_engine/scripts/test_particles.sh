#!/usr/bin/env bash
# Slice 13c: 2D visual-only particle system, PARTICLES default off.
set -u
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
ZIG="${ZIG:-$HOME/.local/zig/zig}"
LILAC="$ROOT/compiler/target/release/lilac"
TMP="$(mktemp -d)"; trap 'rm -rf "$TMP"' EXIT
PASS=0; FAIL=0
ok(){ echo "PASS: $*"; PASS=$((PASS+1)); }
bad(){ echo "FAIL: $*"; FAIL=$((FAIL+1)); }

# 1. Named parse errors.
out="$("$LILAC" build "$ROOT/tests/particles/emitter_bad_max.lila" -o "$TMP/bad.libyte" 2>&1 || true)"
echo "$out" | grep -q 'E_PARTICLE_BAD_MAX' && ok "max 513 trips E_PARTICLE_BAD_MAX" || bad "E_PARTICLE_BAD_MAX missing: $out"
out="$("$LILAC" build "$ROOT/tests/particles/emitter_overcap.lila" -o "$TMP/oc.libyte" 2>&1 || true)"
echo "$out" | grep -q 'E_PARTICLE_OVER_CAP' && ok "9th emitter trips E_PARTICLE_OVER_CAP" || bad "E_PARTICLE_OVER_CAP missing: $out"

# 2. Compile demo cart.
if "$LILAC" build "$ROOT/tests/particles/particles.lila" -o "$TMP/particles.libyte" >"$TMP/build.log" 2>&1; then
  ok "compiled demo cart ($(stat -c '%s' "$TMP/particles.libyte") B)"
else bad "demo cart build failed: $(tail -3 "$TMP/build.log")"; fi

# 3. Temp runners: knob on and knob off from the same source tree.
mkdir -p "$TMP/rt"; cp -r "$ROOT/runtime/src/." "$TMP/rt/"
sed -i 's/pub const PARTICLES: bool = false;/pub const PARTICLES: bool = true;/' "$TMP/rt/engine_config.zig"
if ( cd "$TMP/rt" && "$ZIG" build-exe runner.zig -O ReleaseSafe -lc -femit-bin="$TMP/runner_on" ) >"$TMP/onbuild.log" 2>&1; then
  ok "built runner (PARTICLES on)"
else bad "on runner build failed: $(tail -3 "$TMP/onbuild.log")"; fi
cp -r "$TMP/rt" "$TMP/rt_off"
sed -i 's/pub const PARTICLES: bool = true;/pub const PARTICLES: bool = false;/' "$TMP/rt_off/engine_config.zig"
if ( cd "$TMP/rt_off" && "$ZIG" build-exe runner.zig -O ReleaseSafe -lc -femit-bin="$TMP/runner_off" ) >"$TMP/offbuild.log" 2>&1; then
  ok "built runner (PARTICLES off)"
else bad "off runner build failed: $(tail -3 "$TMP/offbuild.log")"; fi

mkdir -p "$TMP/on" "$TMP/off"
( cd "$TMP/on" && "$TMP/runner_on" "$TMP/particles.libyte" --noauto --no-audio --frames 1 --ppm x.ppm --state-hash-abi ) >"$TMP/on/run.log" 2>&1
( cd "$TMP/off" && "$TMP/runner_off" "$TMP/particles.libyte" --noauto --no-audio --frames 1 --ppm x.ppm --state-hash-abi ) >"$TMP/off/run.log" 2>&1

python3 "$ROOT/scripts/check_particles_probe.py" probe "$TMP/off/x.ppm" "$TMP/on/x.ppm"
[ $? -eq 0 ] && ok "pixels: probe inside cone changed on vs off; far pixel identical" || bad "particle pixel probes failed"

SH="$(grep -oE 'state hash \(abi\): 0x[0-9A-F]+' "$TMP/on/run.log" | tail -1 | awk '{print $NF}')"
OFFSH="$(grep -oE 'state hash \(abi\): 0x[0-9A-F]+' "$TMP/off/run.log" | tail -1 | awk '{print $NF}')"
[ -n "$SH" ] && ok "Zig knob-on state hash at tick 1 ($SH)" || bad "missing Zig knob-on state hash"
[ "$SH" = "$OFFSH" ] && ok "knob-on hash equals knob-off hash at tick 1 ($SH)" || bad "knob-on hash $SH != knob-off $OFFSH (particles leaked into hash)"

# 4. C AOT and LLVM AOT: hash + pixels on the temp knob-on runtime.
mkdir -p "$TMP/c" "$TMP/ll"
( cd "$TMP/c" && "$LILAC" aot "$ROOT/tests/particles/particles.lila" -o . >build.log 2>&1 \
  && cc -O2 -I. -I"$ROOT/runtime/src" -c lila_aot.c -o lila_aot.o >>build.log 2>&1 \
  && "$ZIG" build-exe "$TMP/rt/runner.zig" lila_aot.o -O ReleaseSafe -lc -femit-bin="$TMP/c/p" ) >"$TMP/c/link.log" 2>&1
( cd "$TMP/ll" && "$LILAC" aot-llvm "$ROOT/tests/particles/particles.lila" -o . >build.log 2>&1 \
  && "$ZIG" cc -c -O2 lila_aot.ll -o lila_aot.o >>build.log 2>&1 \
  && "$ZIG" build-exe "$TMP/rt/runner.zig" lila_aot.o -O ReleaseSafe -lc -femit-bin="$TMP/ll/p" ) >"$TMP/ll/link.log" 2>&1
[ -x "$TMP/c/p" ] || bad "C AOT particles build failed: $(tail -2 "$TMP/c/link.log")"
[ -x "$TMP/ll/p" ] || bad "LLVM AOT particles build failed: $(tail -2 "$TMP/ll/link.log")"
for be in c ll; do
  ( cd "$TMP/$be" && ./p "$TMP/particles.libyte" --noauto --no-audio --frames 1 --aot --state-hash-abi --ppm x.ppm ) >"$TMP/$be/run.log" 2>&1
  hh="$(grep -oE 'state hash \(abi\): 0x[0-9A-F]+' "$TMP/$be/run.log" | tail -1 | awk '{print $NF}')"
  [ "$hh" = "$SH" ] && ok "$be AOT hash matches Zig at tick 1 ($hh)" || bad "$be AOT hash $hh != $SH"
  python3 "$ROOT/scripts/check_particles_probe.py" probe "$TMP/off/x.ppm" "$TMP/$be/x.ppm" >/dev/null
  [ $? -eq 0 ] && ok "$be AOT PPM probe pixels match the same named pixels" || bad "$be AOT PPM probe pixels failed"
done

# 5. Wasm SIMD: temp build with knob on, state hash at tick 1.
if ( cd "$TMP/rt" && "$ZIG" build-exe wasm.zig -target wasm32-freestanding -mcpu=generic+simd128 -fno-entry -rdynamic -O ReleaseSmall -femit-bin="$TMP/p_on.wasm" ) >"$TMP/wasm.log" 2>&1; then
  ok "built Wasm SIMD engine (PARTICLES on, $(stat -c '%s' "$TMP/p_on.wasm") B)"
else bad "Wasm on build failed: $(tail -3 "$TMP/wasm.log")"; fi
wh="$(node "$ROOT/scripts/wasm_oriented_box.mjs" "$TMP/p_on.wasm" "$TMP/particles.libyte" 1 2>&1 | grep -oE 'state=0x[0-9A-F]+' | cut -d= -f2)"
[ "$wh" = "$SH" ] && ok "Wasm SIMD hash matches Zig at tick 1 ($wh)" || bad "Wasm hash $wh != $SH"
echo "NOTE: Wasm leg is state-hash only; this harness does not render Wasm PPM pixels."

# 6. Anti-vacuous: force spawn count 0, prove marker landed before run,
#    compile sabotaged runner first, then catch changed probe pixel.
rm -rf "$TMP/sab"; cp -r "$TMP/rt/." "$TMP/sab/"
python3 "$ROOT/scripts/check_particles_probe.py" patch "$TMP/sab/particles.zig" || bad "particle sabotage patch failed"
if grep -qF 'SABOTAGE_PARTICLES_SPAWN_ZERO_LANDED' "$TMP/sab/particles.zig"; then
  echo "SABOTAGE particles spawn zero landed"; ok "SABOTAGE particles spawn zero landed"
else bad "particle sabotage marker missing before run"; fi
if ( cd "$TMP/sab" && "$ZIG" build-exe runner.zig -O ReleaseSafe -lc -femit-bin="$TMP/runner_sab" ) >"$TMP/sab/build.log" 2>&1; then
  ok "sabotaged particle runner compiles"
  mkdir -p "$TMP/sabrun"
  ( cd "$TMP/sabrun" && "$TMP/runner_sab" "$TMP/particles.libyte" --noauto --no-audio --frames 1 --ppm x.ppm ) >"$TMP/sabrun/run.log" 2>&1
  python3 "$ROOT/scripts/check_particles_probe.py" sabotage "$TMP/off/x.ppm" "$TMP/on/x.ppm" "$TMP/sabrun/x.ppm"
  [ $? -eq 0 ] && ok "sabotage caught: spawn-zero probe pixel equals knob-off pixel" || bad "sabotage changed pixel was not caught"
else
  bad "sabotaged particle runner build failed: $(tail -3 "$TMP/sab/build.log")"
fi

echo "particles gate: PASS=$PASS FAIL=$FAIL"; [ "$FAIL" -eq 0 ] || exit 1
