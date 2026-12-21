#!/usr/bin/env bash
# Slice 12b-3: three fixed 16 m sun cascades behind SUN_CASCADES.
set -u
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
ZIG="${ZIG:-$HOME/.local/zig/zig}"
LILAC="$ROOT/compiler/target/release/lilac"
TMP="$(mktemp -d)"; trap 'rm -rf "$TMP"' EXIT
PASS=0; FAIL=0
ok(){ echo "PASS: $*"; PASS=$((PASS+1)); }
bad(){ echo "FAIL: $*"; FAIL=$((FAIL+1)); }
"$LILAC" build "$ROOT/tests/lights/cascade_probes.lila" -o "$TMP/casc.libyte" >/dev/null 2>&1 || bad "build cascade fixture failed"
"$LILAC" build "$ROOT/tests/lights/cascade_probes_m9.lila" -o "$TMP/casc_m9.libyte" >/dev/null 2>&1 || bad "build boundary fixture failed"
mkdir -p "$TMP/rt"; cp -r "$ROOT/runtime/src/." "$TMP/rt/"
sed -i 's/pub const LIGHTS: bool = false;/pub const LIGHTS: bool = true;/; s/pub const SUN_SHADOW: bool = false;/pub const SUN_SHADOW: bool = true;/; s/pub const SUN_CASCADES: bool = false;/pub const SUN_CASCADES: bool = true;/' "$TMP/rt/engine_config.zig"
if ( cd "$TMP/rt" && "$ZIG" build-exe runner.zig -O ReleaseSafe -lc -femit-bin="$TMP/runner_casc" ) >"$TMP/cascbuild.log" 2>&1; then ok "built cascade runner (SUN_SHADOW on, SUN_CASCADES on)"; else bad "cascade runner build failed: $(tail -3 "$TMP/cascbuild.log")"; fi
cp -r "$TMP/rt" "$TMP/rt_single"
sed -i 's/pub const SUN_CASCADES: bool = true;/pub const SUN_CASCADES: bool = false;/' "$TMP/rt_single/engine_config.zig"
if ( cd "$TMP/rt_single" && "$ZIG" build-exe runner.zig -O ReleaseSafe -lc -femit-bin="$TMP/runner_single" ) >"$TMP/singlebuild.log" 2>&1; then ok "built single-map runner (SUN_SHADOW on, SUN_CASCADES off)"; else bad "single runner build failed"; fi
mkdir -p "$TMP/single" "$TMP/casc" "$TMP/casc9" "$TMP/single9"
( cd "$TMP/single" && "$TMP/runner_single" "$TMP/casc.libyte" --noauto --no-audio --frames 1 --ppm x.ppm ) >/dev/null 2>&1
( cd "$TMP/casc" && "$TMP/runner_casc" "$TMP/casc.libyte" --noauto --no-audio --frames 1 --ppm x.ppm --state-hash-abi ) >"$TMP/casc/run.log" 2>&1
( cd "$TMP/single9" && "$TMP/runner_single" "$TMP/casc_m9.libyte" --noauto --no-audio --frames 1 --ppm x.ppm ) >/dev/null 2>&1
( cd "$TMP/casc9" && "$TMP/runner_casc" "$TMP/casc_m9.libyte" --noauto --no-audio --frames 1 --ppm x.ppm ) >/dev/null 2>&1
python3 "$ROOT/scripts/check_cascade_probe.py" probe "$TMP/single/x.ppm" "$TMP/casc/x.ppm"
[ $? -eq 0 ] && ok "near stays shadowed (255,48,48); far (70,60) (255,56,56)->(255,48,48); lit stays (255,68,68); boundary stays (255,48,48)" || bad "cascade probes failed"
python3 "$ROOT/scripts/check_cascade_probe.py" boundary "$TMP/single/x.ppm" "$TMP/casc/x.ppm" "$TMP/casc9/x.ppm"
[ $? -eq 0 ] && ok "boundary (69,48) stays (255,48,48) when camera depth moves -10 -> -9 (cascade 0 -> 1)" || bad "boundary flicker probe failed"
SH="$(grep -oE 'state hash \(abi\): 0x[0-9A-F]+' "$TMP/casc/run.log" | tail -1 | awk '{print $NF}')"
[ -n "$SH" ] && ok "Zig cascade state hash recorded at tick 1 ($SH)" || bad "missing Zig cascade state hash"
mkdir -p "$TMP/c" "$TMP/ll"
( cd "$TMP/c" && "$LILAC" aot "$ROOT/tests/lights/cascade_probes.lila" -o . >build.log 2>&1 && cc -O2 -I. -I"$ROOT/runtime/src" -c lila_aot.c -o lila_aot.o >>build.log 2>&1 && "$ZIG" build-exe "$ROOT/runtime/src/runner.zig" lila_aot.o -O ReleaseSafe -lc -femit-bin="$TMP/c/casc" ) >"$TMP/c/link.log" 2>&1
( cd "$TMP/ll" && "$LILAC" aot-llvm "$ROOT/tests/lights/cascade_probes.lila" -o . >build.log 2>&1 && "$ZIG" cc -c -O2 lila_aot.ll -o lila_aot.o >>build.log 2>&1 && "$ZIG" build-exe "$ROOT/runtime/src/runner.zig" lila_aot.o -O ReleaseSafe -lc -femit-bin="$TMP/ll/casc" ) >"$TMP/ll/link.log" 2>&1
[ -x "$TMP/c/casc" ] || bad "C AOT cascade build failed"
[ -x "$TMP/ll/casc" ] || bad "LLVM AOT cascade build failed"
for be in c ll; do
  ( cd "$TMP/$be" && ./casc "$TMP/casc.libyte" --noauto --no-audio --frames 1 --aot --state-hash-abi ) >"$TMP/$be/run.log" 2>&1
  hh="$(grep -oE 'state hash \(abi\): 0x[0-9A-F]+' "$TMP/$be/run.log" | tail -1 | awk '{print $NF}')"
  [ "$hh" = "$SH" ] && ok "$be AOT hash matches Zig at tick 1 ($hh)" || bad "$be AOT hash $hh != $SH"
done
wh="$(node "$ROOT/scripts/wasm_oriented_box.mjs" "$ROOT/runtime/wasm.wasm" "$TMP/casc.libyte" 1 2>&1 | grep -oE 'state=0x[0-9A-F]+' | cut -d= -f2)"
[ "$wh" = "$SH" ] && ok "Wasm SIMD hash matches Zig at tick 1 ($wh)" || bad "Wasm hash $wh != $SH"
rm -rf "$TMP/sab"; cp -r "$TMP/rt/." "$TMP/sab/"
python3 "$ROOT/scripts/check_cascade_probe.py" patch "$TMP/sab/modal_mesh.zig" || bad "cascade sabotage patch failed"
grep -qF 'return 0;' "$TMP/sab/modal_mesh.zig" && grep -qF '_ = hp;' "$TMP/sab/modal_mesh.zig" && { echo "SABOTAGE every point forced to cascade 0"; ok "SABOTAGE every point forced to cascade 0"; } || bad "cascade sabotage did not land"
if ( cd "$TMP/sab" && "$ZIG" build-exe runner.zig -O ReleaseSafe -lc -femit-bin="$TMP/runner_sab" ) >"$TMP/sab/build.log" 2>&1; then
  mkdir -p "$TMP/sabrun"; ( cd "$TMP/sabrun" && "$TMP/runner_sab" "$TMP/casc.libyte" --noauto --no-audio --frames 1 --ppm s.ppm ) >/dev/null 2>&1
  python3 "$ROOT/scripts/check_cascade_probe.py" sabotage "$TMP/single/x.ppm" "$TMP/sabrun/s.ppm"
  [ $? -eq 0 ] && ok "forced cascade 0 removes far shadow (70,60 back to (255,56,56))" || bad "cascade sabotage not caught"
else echo "FAIL: cascade sabotage build failed"; FAIL=$((FAIL+1)); fi
echo "lights sun cascades gate: PASS=$PASS FAIL=$FAIL"; [ "$FAIL" -eq 0 ] || exit 1
