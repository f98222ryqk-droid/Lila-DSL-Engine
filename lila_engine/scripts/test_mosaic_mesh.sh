#!/usr/bin/env bash
# Slice 11 gate: Mosaic triangle mesh draw path A (terrain draw path B is open).
set -u
ROOT="$(cd "$(dirname "$0")/.." && pwd)"; cd "$ROOT" || exit 2
LILAC="${LILAC:-$ROOT/compiler/target/release/lilac}"
RUNNER="${RUNNER:-$ROOT/runtime/runner}"
ZIG="${ZIG:-$HOME/.local/zig/zig}"
TMP="$(mktemp -d)"; PASS=0; FAIL=0
ok(){ PASS=$((PASS+1)); echo "PASS: $*"; }
bad(){ FAIL=$((FAIL+1)); echo "FAIL: $*"; }
cleanup(){ rm -rf "$TMP"; }
trap cleanup EXIT
mkdir -p "$TMP/cart"
"$LILAC" build tests/mosaic_mesh/mixed.lila -o "$TMP/cart/mixed.libyte" >"$TMP/cart/build.log" 2>&1 || { bad "build failed: $(tail -3 "$TMP/cart/build.log")"; exit 1; }
ok "built mixed cart (sphere + box + baked triangle mesh)"
run(){ ( cd "$TMP/cart" && "$1" "${@:2}" ) >"$TMP/cart/run.log" 2>&1; }
run "$RUNNER" "$TMP/cart/mixed.libyte" --noauto --no-audio --frames 4 --ppm mixed.ppm --state-hash-abi
line="$(grep -oE 'MESH DRAW mesh_tris=[0-9]+ mesh_pixels=[0-9]+ analytic_pixels=[0-9]+ terrain_quads=[0-9]+' "$TMP/cart/run.log" | tail -1)"
echo "   $line"
echo "$line" | grep -q 'mesh_tris=1 ' && ok "mesh triangle count drawn = 1" || bad "mesh triangle count not 1"
echo "$line" | grep -qE 'mesh_pixels=[1-9]' && ok "mesh produced pixels" || bad "mesh produced no pixels"
echo "$line" | grep -q 'terrain_quads=4096' && ok "terrain quad count drawn = 4096 (64x64 cells)" || bad "terrain quad count not 4096"
python3 - "$TMP/cart/mixed.ppm" "$TMP/cart/run.log" <<'PY'
import sys
raw=open(sys.argv[1],'rb').read(); parts=raw.split(b'\n',3); w,h=map(int,parts[1].split()); b=parts[3]
def px(x,y):
    i=(y*w+x)*3; return (b[i],b[i+1],b[i+2])
sphere=px(54,41); box=px(73,41); mesh=px(55,55); terrain=px(73,54); overlap=px(70,54); bg=px(2,2)
print(f"   probes sphere={sphere} box={box} mesh={mesh} terrain={terrain} overlap={overlap} bg={bg}")
def red(c): return c[0]>c[1]+40 and c[0]>c[2]+40
def green(c): return c[1]>c[0]+40 and c[1]>c[2]+40
def blue(c): return c[2]>c[0]+30 and c[2]>c[1]+10
def yellow(c): return c[0]>150 and c[1]>140 and c[2]<100
def gray(c): return abs(c[0]-c[1])<=4 and abs(c[1]-c[2])<=4 and c[0]>80
assert red(sphere), "sphere probe wrong"
assert green(box), "box probe wrong"
assert blue(mesh), "mesh probe wrong"
assert yellow(terrain), "terrain probe wrong"
assert gray(overlap), "overlap probe wrong: analytic ground plane must win equal depth"
assert len({sphere,box,mesh,terrain})==4 and bg not in (sphere,box,mesh,terrain), "colours not distinct"
# blank and single-colour rejection
cols=set(b[i:i+3] for i in range(0,len(b),3))
assert len(cols)>3, "blank/single-colour frame rejected"
# allocation? every primitive must own pixels
def count(pred): return sum(1 for i in range(0,len(b),3) if pred((b[i],b[i+1],b[i+2])))
for name,pred in [("sphere",red),("box",green),("mesh",blue),("terrain",yellow)]:
    n=count(pred); print(f"   {name}_pixels={n}"); assert n>0
ok="ok"
PY
[ $? -eq 0 ] && ok "mixed-scene colour probes at 4 points distinct (sphere/box/mesh/terrain), overlap=analytic ground; blank and single-colour frames rejected" || bad "colour probes failed"
# four-runtime state hash parity: Zig VM, C AOT, LLVM AOT, Wasm JSON
zh="$(grep -oE 'state hash \(abi\): 0x[0-9A-F]+' "$TMP/cart/run.log" | tail -1 | awk '{print $NF}')"
# AOT carts build via lilac aot/llvm; run native runner with --aot
aot_ok=1
for be in c llvm; do
  mkdir -p "$TMP/$be"
  if [ "$be" = c ]; then
    ( cd "$TMP/$be" && "$LILAC" aot "$ROOT/tests/mosaic_mesh/mixed.lila" -o . >build.log 2>&1 && cc -O2 -I. -I"$ROOT/runtime/src" -c lila_aot.c -o lila_aot.o >>build.log 2>&1 && "$ZIG" build-exe "$ROOT/runtime/src/runner.zig" lila_aot.o -O ReleaseSafe -lc -femit-bin="$TMP/$be/mixed" ) >"$TMP/$be/link.log" 2>&1 || aot_ok=0
  else
    ( cd "$TMP/$be" && "$LILAC" aot-llvm "$ROOT/tests/mosaic_mesh/mixed.lila" -o . >build.log 2>&1 && "$ZIG" cc -c -O2 lila_aot.ll -o lila_aot.o >>build.log 2>&1 && "$ZIG" build-exe "$ROOT/runtime/src/runner.zig" lila_aot.o -O ReleaseSafe -lc -femit-bin="$TMP/$be/mixed" ) >"$TMP/$be/link.log" 2>&1 || aot_ok=0
  fi
done
for be in c llvm; do
  if [ -x "$TMP/$be/mixed" ] && ( cd "$TMP/$be" && ./mixed game.libyte --noauto --no-audio --frames 4 --aot --ppm run.ppm --state-hash-abi ) >"$TMP/$be/run.log" 2>&1; then
    hh="$(grep -oE 'state hash \(abi\): 0x[0-9A-F]+' "$TMP/$be/run.log" | tail -1 | awk '{print $NF}')"
    [ "$hh" = "$zh" ] && ok "$be AOT state hash matches Zig VM ($hh)" || bad "$be AOT hash $hh != $zh"
    if cmp -s "$TMP/cart/mixed.ppm" "$TMP/$be/run.ppm"; then ok "$be AOT pixels match Zig VM byte for byte (overlap tie-break same)"; else bad "$be AOT pixels differ from Zig VM"; fi
  else bad "$be AOT build/run failed"; fi
done
wh="$(node scripts/wasm_oriented_box.mjs "$ROOT/runtime/wasm.wasm" "$TMP/cart/mixed.libyte" 4 2>&1 | grep -oE 'state=0x[0-9A-F]+' | cut -d= -f2)"
[ "$wh" = "$zh" ] && ok "Wasm SIMD state hash matches Zig VM ($wh)" || bad "Wasm hash $wh != $zh"
# anti-vacuous: disable mesh opcode handling in temp source, assert landed, probe must fail
mkdir -p "$TMP/sab_src"; cp -r runtime/src/. "$TMP/sab_src/"
python3 - "$TMP/sab_src/modal_mesh.zig" <<'PY'
import sys
p=sys.argv[1]; s=open(p).read()
old="} else if (r.flags == 0x80) {"
new="} else if (false and r.flags == 0x80) {"
assert s.count(old)==1, s.count(old)
open(p,'w').write(s.replace(old,new,1))
PY
if grep -qF 'false and r.flags == 0x80' "$TMP/sab_src/modal_mesh.zig"; then ok "SABOTAGE landed: mesh opcode row handling disabled in temp modal_mesh.zig"; else bad "SABOTAGE did not land"; fi
if ( cd "$TMP/sab_src" && "$ZIG" build-exe runner.zig -O ReleaseSafe -lc -femit-bin="$TMP/sab_runner" ) >"$TMP/sab_build.log" 2>&1; then
  ( cd "$TMP/cart" && "$TMP/sab_runner" "$TMP/cart/mixed.libyte" --noauto --no-audio --frames 2 --ppm sab.ppm ) >"$TMP/sab_run.log" 2>&1
  if python3 - "$TMP/cart/sab.ppm" <<'PY'
import sys
raw=open(sys.argv[1],'rb').read().split(b'\n',3); w,h=map(int,raw[1].split()); b=raw[3]
i=(55*w+55)*3; r,g,bl=b[i],b[i+1],b[i+2]
print(f"   sabotaged mesh probe rgb=({r},{g},{bl})")
assert bl>r+30, "mesh still visible"
PY
  then bad "sabotaged mesh opcode was NOT caught"; else ok "sabotaged mesh opcode fails mixed-scene probe (blue mesh absent)"; fi
else bad "sabotaged temp runner failed: $(tail -3 "$TMP/sab_build.log")"; fi
echo "mosaic_mesh gate: PASS=$PASS FAIL=$FAIL"; [ "$FAIL" -eq 0 ] || exit 1
