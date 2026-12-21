#!/usr/bin/env bash
# Slice 13a: 2D lights on the sprite path, LIGHTS_2D default off.
set -u
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
ZIG="${ZIG:-$HOME/.local/zig/zig}"
LILAC="$ROOT/compiler/target/release/lilac"
TMP="$(mktemp -d)"; trap 'rm -rf "$TMP"' EXIT
PASS=0; FAIL=0
ok(){ echo "PASS: $*"; PASS=$((PASS+1)); }
bad(){ echo "FAIL: $*"; FAIL=$((FAIL+1)); }
out="$("$LILAC" build "$ROOT/tests/lights/light2d_overcap.lila" -o "$TMP/oc.libyte" 2>&1 || true)"
if echo "$out" | grep -q 'E_LIGHT_OVER_CAP'; then ok "17th 2D light trips E_LIGHT_OVER_CAP"; else bad "overcap error missing"; fi
"$LILAC" build "$ROOT/tests/lights/light2d_probes.lila" -o "$TMP/l2d.libyte" >/dev/null 2>&1 || bad "build 2D fixture failed"
mkdir -p "$TMP/rt"; cp -r "$ROOT/runtime/src/." "$TMP/rt/"
sed -i 's/pub const LIGHTS_2D: bool = false;/pub const LIGHTS_2D: bool = true;/' "$TMP/rt/engine_config.zig"
if ( cd "$TMP/rt" && "$ZIG" build-exe runner.zig -O ReleaseSafe -lc -femit-bin="$TMP/runner_on" ) >"$TMP/onbuild.log" 2>&1; then ok "built 2D runner (LIGHTS_2D on)"; else bad "on runner build failed: $(tail -3 "$TMP/onbuild.log")"; fi
cp -r "$TMP/rt" "$TMP/rt_off"
sed -i 's/pub const LIGHTS_2D: bool = true;/pub const LIGHTS_2D: bool = false;/' "$TMP/rt_off/engine_config.zig"
if ( cd "$TMP/rt_off" && "$ZIG" build-exe runner.zig -O ReleaseSafe -lc -femit-bin="$TMP/runner_off" ) >"$TMP/offbuild.log" 2>&1; then ok "built 2D runner (LIGHTS_2D off)"; else bad "off runner build failed"; fi
mkdir -p "$TMP/off" "$TMP/on"
( cd "$TMP/off" && "$TMP/runner_off" "$TMP/l2d.libyte" --noauto --no-audio --frames 1 --ppm x.ppm ) >/dev/null 2>&1
( cd "$TMP/on" && "$TMP/runner_on" "$TMP/l2d.libyte" --noauto --no-audio --frames 1 --ppm x.ppm --state-hash-abi ) >"$TMP/on/run.log" 2>&1
python3 "$ROOT/scripts/check_light2d_probe.py" probe "$TMP/off/x.ppm" "$TMP/on/x.ppm"
[ $? -eq 0 ] && ok "centre (128,128,255)->(255,255,255); outside unchanged; big sprite inside edge (141,141,255) vs outside edge unchanged" || bad "2D light probes failed"
SH="$(grep -oE 'state hash \(abi\): 0x[0-9A-F]+' "$TMP/on/run.log" | tail -1 | awk '{print $NF}')"
[ -n "$SH" ] && ok "Zig 2D state hash recorded at tick 1 ($SH)" || bad "missing Zig 2D state hash"
mkdir -p "$TMP/c" "$TMP/ll"
( cd "$TMP/c" && "$LILAC" aot "$ROOT/tests/lights/light2d_probes.lila" -o . >build.log 2>&1 && cc -O2 -I. -I"$ROOT/runtime/src" -c lila_aot.c -o lila_aot.o >>build.log 2>&1 && "$ZIG" build-exe "$ROOT/runtime/src/runner.zig" lila_aot.o -O ReleaseSafe -lc -femit-bin="$TMP/c/l2d" ) >"$TMP/c/link.log" 2>&1
( cd "$TMP/ll" && "$LILAC" aot-llvm "$ROOT/tests/lights/light2d_probes.lila" -o . >build.log 2>&1 && "$ZIG" cc -c -O2 lila_aot.ll -o lila_aot.o >>build.log 2>&1 && "$ZIG" build-exe "$ROOT/runtime/src/runner.zig" lila_aot.o -O ReleaseSafe -lc -femit-bin="$TMP/ll/l2d" ) >"$TMP/ll/link.log" 2>&1
[ -x "$TMP/c/l2d" ] || bad "C AOT 2D build failed"
[ -x "$TMP/ll/l2d" ] || bad "LLVM AOT 2D build failed"
for be in c ll; do
  ( cd "$TMP/$be" && ./l2d "$TMP/l2d.libyte" --noauto --no-audio --frames 1 --aot --state-hash-abi ) >"$TMP/$be/run.log" 2>&1
  hh="$(grep -oE 'state hash \(abi\): 0x[0-9A-F]+' "$TMP/$be/run.log" | tail -1 | awk '{print $NF}')"
  [ "$hh" = "$SH" ] && ok "$be AOT hash matches Zig at tick 1 ($hh)" || bad "$be AOT hash $hh != $SH"
done
wh="$(node "$ROOT/scripts/wasm_oriented_box.mjs" "$ROOT/runtime/wasm.wasm" "$TMP/l2d.libyte" 1 2>&1 | grep -oE 'state=0x[0-9A-F]+' | cut -d= -f2)"
[ "$wh" = "$SH" ] && ok "Wasm SIMD hash matches Zig at tick 1 ($wh)" || bad "Wasm hash $wh != $SH"
rm -rf "$TMP/sab"; cp -r "$TMP/rt/." "$TMP/sab/"
python3 "$ROOT/scripts/check_light2d_probe.py" patch "$TMP/sab/drawlist.zig" || bad "2D sabotage patch failed"
grep -qF '_ = px;' "$TMP/sab/drawlist.zig" && grep -qF '_ = py;' "$TMP/sab/drawlist.zig" && { echo "SABOTAGE 2D light term zeroed"; ok "SABOTAGE 2D light term zeroed"; } || bad "2D sabotage did not land"
if ( cd "$TMP/sab" && "$ZIG" build-exe runner.zig -O ReleaseSafe -lc -femit-bin="$TMP/runner_sab" ) >"$TMP/sab/build.log" 2>&1; then
  mkdir -p "$TMP/sabrun"; ( cd "$TMP/sabrun" && "$TMP/runner_sab" "$TMP/l2d.libyte" --noauto --no-audio --frames 1 --ppm s.ppm ) >/dev/null 2>&1
  python3 "$ROOT/scripts/check_light2d_probe.py" sabotage "$TMP/off/x.ppm" "$TMP/sabrun/s.ppm"
  [ $? -eq 0 ] && ok "sabotaged lit sprite equals unlit sprite" || bad "2D sabotage not caught"
else echo "FAIL: 2D sabotage build failed"; FAIL=$((FAIL+1)); fi
echo "lights 2d gate: PASS=$PASS FAIL=$FAIL"; [ "$FAIL" -eq 0 ] || exit 1
