#!/usr/bin/env bash
# Slice 12b-1: sun light data, law, cap and probes.
set -u
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
ZIG="${ZIG:-$HOME/.local/zig/zig}"
LILAC="$ROOT/compiler/target/release/lilac"
TMP="$(mktemp -d)"; trap 'rm -rf "$TMP"' EXIT
PASS=0; FAIL=0
ok(){ echo "PASS: $*"; PASS=$((PASS+1)); }
bad(){ echo "FAIL: $*"; FAIL=$((FAIL+1)); }
out="$("$LILAC" build "$ROOT/tests/lights/sun_overcap.lila" -o "$TMP/oc.libyte" 2>&1 || true)"
echo "$out" | grep -q "E_LIGHT_OVER_CAP" && ok "second sun trips E_LIGHT_OVER_CAP" || bad "second sun did not trip E_LIGHT_OVER_CAP"
"$LILAC" build "$ROOT/tests/lights/sun_probes.lila" -o "$TMP/sun.libyte" >/dev/null 2>&1 || bad "build sun fixture failed"
sed 's/0.25, 0xFFFFFFFF/0.0, 0xFFFFFFFF/' "$ROOT/tests/lights/sun_probes.lila" > "$TMP/sunz.lila"
"$LILAC" build "$TMP/sunz.lila" -o "$TMP/sunz.libyte" >/dev/null 2>&1 || bad "build zero sun fixture failed"
mkdir -p "$TMP/rt"; cp -r "$ROOT/runtime/src/." "$TMP/rt/"
sed -i 's/pub const LIGHTS: bool = false;/pub const LIGHTS: bool = true;/' "$TMP/rt/engine_config.zig"
if ( cd "$TMP/rt" && "$ZIG" build-exe runner.zig -O ReleaseSafe -lc -femit-bin="$TMP/runner_lit" ) >"$TMP/litbuild.log" 2>&1; then ok "built runner with LIGHTS on"; else bad "lights runner build failed: $(tail -3 "$TMP/litbuild.log")"; fi
mkdir -p "$TMP/b" "$TMP/l"
( cd "$TMP/b" && "$TMP/runner_lit" "$TMP/sunz.libyte" --noauto --no-audio --frames 1 --ppm x.ppm --state-hash-abi ) >"$TMP/b/run.log" 2>&1
( cd "$TMP/l" && "$TMP/runner_lit" "$TMP/sun.libyte" --noauto --no-audio --frames 1 --ppm x.ppm --state-hash-abi ) >"$TMP/l/run.log" 2>&1
python3 "$ROOT/scripts/check_sun_probe.py" probe "$TMP/b/x.ppm" "$TMP/l/x.ppm"
[ $? -eq 0 ] && ok "lit face rises to (255,57,57); away stays (255,48,48); grazing clamps to zero (43,187,57)" || bad "sun probes failed"
SH="$(grep -oE 'state hash \(abi\): 0x[0-9A-F]+' "$TMP/l/run.log" | tail -1 | awk '{print $NF}')"
[ -n "$SH" ] && ok "Zig sun state hash recorded ($SH)" || bad "missing Zig sun state hash"
mkdir -p "$TMP/c" "$TMP/ll"
( cd "$TMP/c" && "$LILAC" aot "$ROOT/tests/lights/sun_probes.lila" -o . >build.log 2>&1 && cc -O2 -I. -I"$ROOT/runtime/src" -c lila_aot.c -o lila_aot.o >>build.log 2>&1 && "$ZIG" build-exe "$ROOT/runtime/src/runner.zig" lila_aot.o -O ReleaseSafe -lc -femit-bin="$TMP/c/sun" ) >"$TMP/c/link.log" 2>&1
( cd "$TMP/ll" && "$LILAC" aot-llvm "$ROOT/tests/lights/sun_probes.lila" -o . >build.log 2>&1 && "$ZIG" cc -c -O2 lila_aot.ll -o lila_aot.o >>build.log 2>&1 && "$ZIG" build-exe "$ROOT/runtime/src/runner.zig" lila_aot.o -O ReleaseSafe -lc -femit-bin="$TMP/ll/sun" ) >"$TMP/ll/link.log" 2>&1
[ -x "$TMP/c/sun" ] || bad "C AOT sun build failed"
[ -x "$TMP/ll/sun" ] || bad "LLVM AOT sun build failed"
for be in c ll; do
  ( cd "$TMP/$be" && ./sun "$TMP/sun.libyte" --noauto --no-audio --frames 1 --aot --state-hash-abi ) >"$TMP/$be/run.log" 2>&1
  hh="$(grep -oE 'state hash \(abi\): 0x[0-9A-F]+' "$TMP/$be/run.log" | tail -1 | awk '{print $NF}')"
  [ "$hh" = "$SH" ] && ok "$be AOT hash matches Zig ($hh)" || bad "$be AOT hash $hh != $SH"
done
wh="$(node "$ROOT/scripts/wasm_oriented_box.mjs" "$ROOT/runtime/wasm.wasm" "$TMP/sun.libyte" 1 2>&1 | grep -oE 'state=0x[0-9A-F]+' | cut -d= -f2)"
[ "$wh" = "$SH" ] && ok "Wasm SIMD hash matches Zig ($wh)" || bad "Wasm hash $wh != $SH"
rm -rf "$TMP/sab"; cp -r "$TMP/rt/." "$TMP/sab/"
python3 "$ROOT/scripts/check_sun_probe.py" patch "$TMP/sab/modal_mesh.zig" || bad "sun sabotage patch failed"
grep -qF 'if (has_sun) sum += 0;' "$TMP/sab/modal_mesh.zig" && { echo "SABOTAGE sun term zeroed"; ok "SABOTAGE sun term zeroed"; } || bad "sun sabotage did not land"
if ( cd "$TMP/sab" && "$ZIG" build-exe runner.zig -O ReleaseSafe -lc -femit-bin="$TMP/runner_sab" ) >"$TMP/sab/build.log" 2>&1; then
  mkdir -p "$TMP/sabrun"; ( cd "$TMP/sabrun" && "$TMP/runner_sab" "$TMP/sun.libyte" --noauto --no-audio --frames 1 --ppm z.ppm ) >/dev/null 2>&1
  python3 "$ROOT/scripts/check_sun_probe.py" sabotage "$TMP/b/x.ppm" "$TMP/sabrun/z.ppm"
  [ $? -eq 0 ] && ok "sabotaged sun leaves lit face equal to unlit face" || bad "sun sabotage not caught"
else echo "FAIL: sun sabotage build failed"; FAIL=$((FAIL+1)); fi
echo "lights sun gate: PASS=$PASS FAIL=$FAIL"; [ "$FAIL" -eq 0 ] || exit 1
