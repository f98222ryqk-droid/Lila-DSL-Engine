#!/usr/bin/env bash
# Slice 12a-3a: spot light data and parsing only.
set -u
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
ZIG="${ZIG:-$HOME/.local/zig/zig}"
LILAC="$ROOT/compiler/target/release/lilac"
TMP="$(mktemp -d)"; trap 'rm -rf "$TMP"' EXIT
PASS=0; FAIL=0
ok(){ echo "PASS: $*"; PASS=$((PASS+1)); }
bad(){ echo "FAIL: $*"; FAIL=$((FAIL+1)); }
for f in bad_cone_inner:E_LIGHT_BAD_CONE bad_cone_zero_aim:E_LIGHT_BAD_CONE spot_overcap:E_LIGHT_OVER_CAP; do
  name="${f%%:*}"; code="${f##*:}"
  out="$("$LILAC" build "$ROOT/tests/lights/$name.lila" -o "$TMP/$name.libyte" 2>&1 || true)"
  echo "$out" | grep -q "$code" && ok "$name trips $code" || bad "$name did not trip $code ($out)"
done
"$LILAC" build "$ROOT/tests/lights/spot_ok.lila" -o "$TMP/spot.libyte" >"$TMP/build.log" 2>&1 || bad "spot_ok build failed: $(tail -2 "$TMP/build.log")"
grep -qi "error" "$TMP/build.log" && bad "spot_ok build reported an error" || ok "spot_ok parses with no error"
grep -v 'drawq(#tri, light' "$ROOT/tests/lights/spot_ok.lila" > "$TMP/nospot.lila"
"$LILAC" build "$TMP/nospot.lila" -o "$TMP/nospot.libyte" >/dev/null 2>&1 || bad "build no-spot fixture failed"
sed 's/2.0, 1.0, 0xFFFFFFFF/2.0, 0.0, 0xFFFFFFFF/' "$ROOT/tests/lights/spot_ok.lila" > "$TMP/zerospot.lila"
"$LILAC" build "$TMP/zerospot.lila" -o "$TMP/zerospot.libyte" >/dev/null 2>&1 || bad "build zero-intensity spot fixture failed"
mkdir -p "$TMP/r"
( cd "$TMP/r" && "$ROOT/runtime/runner" "$TMP/spot.libyte" --noauto --no-audio --frames 1 --ppm s.ppm --state-hash-abi ) >"$TMP/spot.log" 2>&1
grep -q 'error' "$TMP/spot.log" && bad "spot_ok run reported an error" || ok "spot_ok runs with no error"
( cd "$TMP/r" && "$ROOT/runtime/runner" "$TMP/nospot.libyte" --noauto --no-audio --frames 1 --ppm n.ppm --state-hash-abi ) >"$TMP/nospot.log" 2>&1
( cd "$TMP/r" && "$ROOT/runtime/runner" "$TMP/zerospot.libyte" --noauto --no-audio --frames 1 --ppm z.ppm --state-hash-abi ) >"$TMP/zerospot.log" 2>&1
zh2="$(grep -oE 'state hash \(abi\): 0x[0-9A-F]+' "$TMP/zerospot.log" | tail -1 | awk '{print $NF}')"
SH="$(grep -oE 'state hash \(abi\): 0x[0-9A-F]+' "$TMP/spot.log" | tail -1 | awk '{print $NF}')"
[ -n "$SH" ] && [ "$SH" = "$zh2" ] && ok "state hash unchanged with spot rows and LIGHTS off vs zero-intensity spot ($SH)" || bad "state hash moved with zero-intensity spot ($zh2 -> $SH)"
cmp -s "$TMP/r/s.ppm" "$TMP/r/n.ppm" && ok "spot row renders exactly as no-spot with LIGHTS off" || bad "spot row changed pixels with LIGHTS off"
mkdir -p "$TMP/c" "$TMP/ll"
( cd "$TMP/c" && "$LILAC" aot "$ROOT/tests/lights/spot_ok.lila" -o . >build.log 2>&1 && cc -O2 -I. -I"$ROOT/runtime/src" -c lila_aot.c -o lila_aot.o >>build.log 2>&1 && "$ZIG" build-exe "$ROOT/runtime/src/runner.zig" lila_aot.o -O ReleaseSafe -lc -femit-bin="$TMP/c/spot" ) >"$TMP/c/link.log" 2>&1
( cd "$TMP/ll" && "$LILAC" aot-llvm "$ROOT/tests/lights/spot_ok.lila" -o . >build.log 2>&1 && "$ZIG" cc -c -O2 lila_aot.ll -o lila_aot.o >>build.log 2>&1 && "$ZIG" build-exe "$ROOT/runtime/src/runner.zig" lila_aot.o -O ReleaseSafe -lc -femit-bin="$TMP/ll/spot" ) >"$TMP/ll/link.log" 2>&1
[ -x "$TMP/c/spot" ] || bad "C AOT spot build failed"
[ -x "$TMP/ll/spot" ] || bad "LLVM AOT spot build failed"
for be in c ll; do
  ( cd "$TMP/$be" && ./spot "$TMP/spot.libyte" --noauto --no-audio --frames 1 --aot --state-hash-abi ) >"$TMP/$be/run.log" 2>&1
  hh="$(grep -oE 'state hash \(abi\): 0x[0-9A-F]+' "$TMP/$be/run.log" | tail -1 | awk '{print $NF}')"
  [ "$hh" = "$SH" ] && ok "$be AOT hash matches Zig ($hh)" || bad "$be AOT hash $hh != $SH"
done
wh="$(node "$ROOT/scripts/wasm_oriented_box.mjs" "$ROOT/runtime/wasm.wasm" "$TMP/spot.libyte" 1 2>&1 | grep -oE 'state=0x[0-9A-F]+' | cut -d= -f2)"
[ "$wh" = "$SH" ] && ok "Wasm SIMD hash matches Zig ($wh)" || bad "Wasm hash $wh != $SH"
mkdir -p "$TMP/rt" "$TMP/lbase" "$TMP/llit"
cp -r "$ROOT/runtime/src/." "$TMP/rt/"
sed -i 's/pub const LIGHTS: bool = false;/pub const LIGHTS: bool = true;/' "$TMP/rt/engine_config.zig"
if ( cd "$TMP/rt" && "$ZIG" build-exe runner.zig -O ReleaseSafe -lc -femit-bin="$TMP/runner_lit" ) >"$TMP/litbuild.log" 2>&1; then ok "built runner with LIGHTS on"; else bad "lights runner build failed: $(tail -3 "$TMP/litbuild.log")"; fi
"$LILAC" build "$ROOT/tests/lights/spot_probes.lila" -o "$TMP/spotprobes.libyte" >/dev/null 2>&1 || bad "build spot probes fixture failed"
sed 's/2.0, 8.0, 0xFFFFFFFF/2.0, 0.0, 0xFFFFFFFF/' "$ROOT/tests/lights/spot_probes.lila" > "$TMP/spotzero.lila"
"$LILAC" build "$TMP/spotzero.lila" -o "$TMP/spotzero.libyte" >/dev/null 2>&1 || bad "build zero spot probes fixture failed"
( cd "$TMP/lbase" && "$TMP/runner_lit" "$TMP/spotzero.libyte" --noauto --no-audio --frames 1 --ppm b.ppm ) >/dev/null 2>&1
( cd "$TMP/llit" && "$TMP/runner_lit" "$TMP/spotprobes.libyte" --noauto --no-audio --frames 1 --ppm l.ppm ) >/dev/null 2>&1
python3 "$ROOT/scripts/check_spot_probe.py" probe "$TMP/lbase/b.ppm" "$TMP/llit/l.ppm"
[ $? -eq 0 ] && ok "inside rises to (74,255,98), mid rises +11 red, outside stays (43,187,57)" || bad "spot cone probes failed"
rm -rf "$TMP/sab"; cp -r "$TMP/rt/." "$TMP/sab/"
python3 "$ROOT/scripts/check_spot_probe.py" patch "$TMP/sab/modal_mesh.zig" || bad "spot sabotage patch failed"
grep -qF 'const cone_q: i64 = 0;' "$TMP/sab/modal_mesh.zig" && { echo "SABOTAGE spot cone dropped"; ok "SABOTAGE spot cone dropped"; } || bad "spot sabotage did not land"
if ( cd "$TMP/sab" && "$ZIG" build-exe runner.zig -O ReleaseSafe -lc -femit-bin="$TMP/runner_sab" ) >"$TMP/sab/build.log" 2>&1; then
  mkdir -p "$TMP/sabrun"; ( cd "$TMP/sabrun" && "$TMP/runner_sab" "$TMP/spotprobes.libyte" --noauto --no-audio --frames 1 --ppm s.ppm ) >/dev/null 2>&1
  python3 "$ROOT/scripts/check_spot_probe.py" sabotage "$TMP/sabrun/s.ppm"
  [ $? -eq 0 ] && ok "sabotaged cone leaves inside probe equal to outside probe" || bad "sabotage not caught"
else echo "FAIL: spot sabotage build failed"; FAIL=$((FAIL+1)); fi
( cd "$ROOT/tests/lights" && "$LILAC" build spot_paths.lila -o "$TMP/spotpaths.libyte" ) >/dev/null 2>&1 || bad "build spot_paths fixture failed"
sed 's/2.0, 6.0, 0xFFFFFFFF/2.0, 0.0, 0xFFFFFFFF/' "$ROOT/tests/lights/spot_paths.lila" > "$ROOT/tests/lights/_sz.lila"
( cd "$ROOT/tests/lights" && "$LILAC" build _sz.lila -o "$TMP/spotpathsz.libyte" ) >/dev/null 2>&1 || bad "build zero spot_paths fixture failed"
rm -f "$ROOT/tests/lights/_sz.lila"
mkdir -p "$TMP/pb" "$TMP/pl"
( cd "$TMP/pb" && "$TMP/runner_lit" "$TMP/spotpathsz.libyte" --noauto --no-audio --frames 1 --ppm x.ppm ) >/dev/null 2>&1
( cd "$TMP/pl" && "$TMP/runner_lit" "$TMP/spotpaths.libyte" --noauto --no-audio --frames 1 --ppm x.ppm ) >/dev/null 2>&1
python3 "$ROOT/scripts/check_spot_probe.py" paths "$TMP/pb/x.ppm" "$TMP/pl/x.ppm"
[ $? -eq 0 ] && ok "direct spot probes rise on sphere, box, mesh and terrain" || bad "direct spot path probes failed"
echo "lights spot gate: PASS=$PASS FAIL=$FAIL"; [ "$FAIL" -eq 0 ] || exit 1
