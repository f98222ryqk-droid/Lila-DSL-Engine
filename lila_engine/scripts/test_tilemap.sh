#!/usr/bin/env bash
# Slice 13b: auto-tile TileMap bake + runtime + collision, TILEMAP default off.
set -u
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
ZIG="${ZIG:-$HOME/.local/zig/zig}"
LILAC="$ROOT/compiler/target/release/lilac"
TMP="$(mktemp -d)"; trap 'rm -rf "$TMP"' EXIT
PASS=0; FAIL=0
ok(){ echo "PASS: $*"; PASS=$((PASS+1)); }
bad(){ echo "FAIL: $*"; FAIL=$((FAIL+1)); }

# 1. Named bake errors: each small failing fixture must trip its code.
for pair in bad_dim:E_TILE_BAD_DIM bad_char:E_TILE_BAD_CHAR bad_tileset:E_TILE_BAD_TILESET size_mismatch:E_TILE_SIZE_MISMATCH; do
  n="${pair%%:*}"; code="${pair##*:}"
  out="$("$LILAC" forge tilemap "$ROOT/tests/tilemap/errors/$n.toml" -o "$TMP/$n.lilatile" 2>&1 || true)"
  if echo "$out" | grep -q "$code"; then ok "error fixture $n trips $code"; else bad "error fixture $n missing $code: $out"; fi
done

# 2. Bake matches the committed baked grid byte-for-byte.
if "$LILAC" forge tilemap "$ROOT/tests/tilemap/tilemap.toml" -o "$TMP/tilemap.lilatile" >"$TMP/bake.log" 2>&1 \
   && cmp -s "$TMP/tilemap.lilatile" "$ROOT/tests/tilemap/tilemap.lilatile"; then
  ok "forge tilemap bake equals committed tests/tilemap/tilemap.lilatile ($(stat -c '%s' "$TMP/tilemap.lilatile") B)"
else bad "forge tilemap bake differs from committed .lilatile"; fi

# 3. Compile demo cart.
if "$LILAC" build "$ROOT/tests/tilemap/tilemap.lila" -o "$TMP/tm.libyte" >"$TMP/build.log" 2>&1; then
  ok "compiled demo cart ($(stat -c '%s' "$TMP/tm.libyte") B)"
else bad "demo cart build failed: $(tail -3 "$TMP/build.log")"; fi

# 4. Temp runners: knob on and knob off, from the same source tree.
mkdir -p "$TMP/rt"; cp -r "$ROOT/runtime/src/." "$TMP/rt/"
sed -i 's/pub const TILEMAP: bool = false;/pub const TILEMAP: bool = true;/' "$TMP/rt/engine_config.zig"
if ( cd "$TMP/rt" && "$ZIG" build-exe runner.zig -O ReleaseSafe -lc -femit-bin="$TMP/runner_on" ) >"$TMP/onbuild.log" 2>&1; then
  ok "built runner (TILEMAP on)"
else bad "on runner build failed: $(tail -3 "$TMP/onbuild.log")"; fi
cp -r "$TMP/rt" "$TMP/rt_off"
sed -i 's/pub const TILEMAP: bool = true;/pub const TILEMAP: bool = false;/' "$TMP/rt_off/engine_config.zig"
if ( cd "$TMP/rt_off" && "$ZIG" build-exe runner.zig -O ReleaseSafe -lc -femit-bin="$TMP/runner_off" ) >"$TMP/offbuild.log" 2>&1; then
  ok "built runner (TILEMAP off)"
else bad "off runner build failed"; fi

mkdir -p "$TMP/on" "$TMP/off"
( cd "$TMP/on" && "$TMP/runner_on" "$TMP/tm.libyte" --noauto --no-audio --frames 1 --ppm x.ppm --state-hash-abi ) >"$TMP/on/run.log" 2>&1
( cd "$TMP/off" && "$TMP/runner_off" "$TMP/tm.libyte" --noauto --no-audio --frames 1 --ppm x.ppm --state-hash-abi ) >"$TMP/off/run.log" 2>&1

python3 "$ROOT/scripts/check_tilemap_probe.py" probe "$TMP/on/x.ppm"
[ $? -eq 0 ] && ok "probes: corner mask sprite id changes; mask 0 stable on two cells; solid blocks, free does not" || bad "tilemap pixel probes failed"
python3 "$ROOT/scripts/check_tilemap_probe.py" off "$TMP/off/x.ppm"
[ $? -eq 0 ] && ok "knob off: no tile sprites; solid and free queries both 0" || bad "knob off pixels/queries wrong"

SH="$(grep -oE 'state hash \(abi\): 0x[0-9A-F]+' "$TMP/on/run.log" | tail -1 | awk '{print $NF}')"
[ -n "$SH" ] && ok "Zig state hash at tick 1 ($SH)" || bad "missing Zig state hash"
OFFSH="$(grep -oE 'state hash \(abi\): 0x[0-9A-F]+' "$TMP/off/run.log" | tail -1 | awk '{print $NF}')"
[ "$OFFSH" != "$SH" ] && ok "knob off hash ($OFFSH) differs from on (query reaches hashed state)" || bad "knob off hash equals on hash"

# 5. C AOT and LLVM AOT: hash + pixels on the temp knob-on runtime.
mkdir -p "$TMP/c" "$TMP/ll"
( cd "$TMP/c" && "$LILAC" aot "$ROOT/tests/tilemap/tilemap.lila" -o . >build.log 2>&1 \
  && cc -O2 -I. -I"$ROOT/runtime/src" -c lila_aot.c -o lila_aot.o >>build.log 2>&1 \
  && "$ZIG" build-exe "$TMP/rt/runner.zig" lila_aot.o -O ReleaseSafe -lc -femit-bin="$TMP/c/tm" ) >"$TMP/c/link.log" 2>&1
( cd "$TMP/ll" && "$LILAC" aot-llvm "$ROOT/tests/tilemap/tilemap.lila" -o . >build.log 2>&1 \
  && "$ZIG" cc -c -O2 lila_aot.ll -o lila_aot.o >>build.log 2>&1 \
  && "$ZIG" build-exe "$TMP/rt/runner.zig" lila_aot.o -O ReleaseSafe -lc -femit-bin="$TMP/ll/tm" ) >"$TMP/ll/link.log" 2>&1
[ -x "$TMP/c/tm" ] || bad "C AOT tilemap build failed: $(tail -2 "$TMP/c/link.log")"
[ -x "$TMP/ll/tm" ] || bad "LLVM AOT tilemap build failed: $(tail -2 "$TMP/ll/link.log")"
for be in c ll; do
  ( cd "$TMP/$be" && ./tm "$TMP/tm.libyte" --noauto --no-audio --frames 1 --aot --state-hash-abi --ppm x.ppm ) >"$TMP/$be/run.log" 2>&1
  hh="$(grep -oE 'state hash \(abi\): 0x[0-9A-F]+' "$TMP/$be/run.log" | tail -1 | awk '{print $NF}')"
  [ "$hh" = "$SH" ] && ok "$be AOT hash matches Zig at tick 1 ($hh)" || bad "$be AOT hash $hh != $SH"
  python3 "$ROOT/scripts/check_tilemap_probe.py" probe "$TMP/$be/x.ppm" >/dev/null
  [ $? -eq 0 ] && ok "$be AOT PPM probe pixels match the same named pixels" || bad "$be AOT PPM probe pixels failed"
done

# 6. Wasm SIMD: temp build with knob on, state hash at tick 1.
if ( cd "$TMP/rt" && "$ZIG" build-exe wasm.zig -target wasm32-freestanding -mcpu=generic+simd128 -fno-entry -rdynamic -O ReleaseSmall -femit-bin="$TMP/tm_on.wasm" ) >"$TMP/wasm.log" 2>&1; then
  ok "built Wasm SIMD engine (TILEMAP on, $(stat -c '%s' "$TMP/tm_on.wasm") B)"
else bad "Wasm on build failed: $(tail -3 "$TMP/wasm.log")"; fi
wh="$(node "$ROOT/scripts/wasm_oriented_box.mjs" "$TMP/tm_on.wasm" "$TMP/tm.libyte" 1 2>&1 | grep -oE 'state=0x[0-9A-F]+' | cut -d= -f2)"
[ "$wh" = "$SH" ] && ok "Wasm SIMD hash matches Zig at tick 1 ($wh)" || bad "Wasm hash $wh != $SH"
echo "NOTE: Wasm leg is state-hash only; this harness does not render Wasm PPM pixels."

# 7. Anti-vacuous: force neighbour mask 0 at bake, prove marker landed before run,
#    compile the sabotaged cart (must compile), then catch changed sprite-id pixels.
"$LILAC" forge tilemap "$ROOT/tests/tilemap/tilemap.toml" -o "$TMP/sab.lilatile" --sabotage-mask-zero >"$TMP/sab_bake.log" 2>&1
if grep -qF 'SABOTAGE tilemap mask zero landed' "$TMP/sab_bake.log"; then
  echo "SABOTAGE tilemap mask zero landed"; ok "SABOTAGE tilemap mask zero landed"
else bad "tilemap sabotage marker missing before run"; fi
if cmp -s "$TMP/sab.lilatile" "$ROOT/tests/tilemap/tilemap.lilatile"; then bad "sabotaged .lilatile equals normal"; else ok "sabotaged .lilatile differs from normal"; fi
mkdir -p "$TMP/sabdir"
cp "$ROOT/tests/tilemap/tilemap.lila" "$TMP/sabdir/tilemap.lila"
cp "$TMP/sab.lilatile" "$TMP/sabdir/tilemap.lilatile"
if "$LILAC" build "$TMP/sabdir/tilemap.lila" -o "$TMP/sab.libyte" >"$TMP/sab_build.log" 2>&1; then
  ok "sabotaged tilemap cart compiles"
else bad "sabotaged tilemap cart failed to compile: $(tail -3 "$TMP/sab_build.log")"; fi
mkdir -p "$TMP/sabrun"
( cd "$TMP/sabrun" && "$TMP/runner_on" "$TMP/sab.libyte" --noauto --no-audio --frames 1 --ppm x.ppm ) >"$TMP/sabrun/run.log" 2>&1
python3 "$ROOT/scripts/check_tilemap_probe.py" sabotage "$TMP/on/x.ppm" "$TMP/sabrun/x.ppm"
[ $? -eq 0 ] && ok "sabotage caught: changed sprite id at corner changes probe pixel" || bad "sabotage changed sprite-id pixel was not caught"

echo "tilemap gate: PASS=$PASS FAIL=$FAIL"; [ "$FAIL" -eq 0 ] || exit 1
