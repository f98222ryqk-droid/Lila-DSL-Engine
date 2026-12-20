#!/usr/bin/env bash
# Slice 12a-2: point lights on oriented box, mesh and terrain paths.
set -u
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
ZIG="${ZIG:-$HOME/.local/zig/zig}"
LILAC="$ROOT/compiler/target/release/lilac"
TMP="$(mktemp -d)"; trap 'rm -rf "$TMP"' EXIT
PASS=0; FAIL=0
ok(){ echo "PASS: $*"; PASS=$((PASS+1)); }
bad(){ echo "FAIL: $*"; FAIL=$((FAIL+1)); }
mkdir -p "$TMP/rt"; cp -r "$ROOT/runtime/src/." "$TMP/rt/"
sed -i 's/pub const LIGHTS: bool = false;/pub const LIGHTS: bool = true;/' "$TMP/rt/engine_config.zig"
if ( cd "$TMP/rt" && "$ZIG" build-exe runner.zig -O ReleaseSafe -lc -femit-bin="$TMP/runner_lit" ) >"$TMP/build.log" 2>&1; then ok "built runner with LIGHTS on"; else bad "lights runner build failed: $(tail -3 "$TMP/build.log")"; fi
"$LILAC" build "$ROOT/tests/lights/paths.lila" -o "$TMP/lights.libyte" >/dev/null 2>&1 || bad "build paths fixture failed"
sed 's/0.0, 4.0, 2.0, 1.0, 3.0/0.0, 4.0, 2.0, 1.0, 0.0/' "$ROOT/tests/lights/paths.lila" > "$TMP/zero.lila"
( cd "$ROOT/tests/lights" && "$LILAC" build "$TMP/zero.lila" -o "$TMP/zero.libyte" ) >/dev/null 2>&1 || bad "build zero-light fixture failed"
mkdir -p "$TMP/base" "$TMP/lit"
( cd "$TMP/base" && "$TMP/runner_lit" "$TMP/zero.libyte" --noauto --no-audio --frames 1 --ppm l.ppm --state-hash-abi ) >"$TMP/base/run.log" 2>&1
( cd "$TMP/lit" && "$TMP/runner_lit" "$TMP/lights.libyte" --noauto --no-audio --frames 1 --ppm l.ppm --state-hash-abi ) >"$TMP/lit/run.log" 2>&1
zh="$(grep -oE 'state hash \(abi\): 0x[0-9A-F]+' "$TMP/lit/run.log" | tail -1 | awk '{print $NF}')"
bh="$(grep -oE 'state hash \(abi\): 0x[0-9A-F]+' "$TMP/base/run.log" | tail -1 | awk '{print $NF}')"
[ -n "$zh" ] && ok "Zig lit state hash recorded ($zh)" || bad "missing Zig lit state hash"
python3 - "$TMP/base/l.ppm" "$TMP/lit/l.ppm" <<'PY'
import sys
def load(p):
    raw=open(p,'rb').read().split(b'\n',3); w,h=map(int,raw[1].split()); return w,raw[3]
w,b=load(sys.argv[1]); _,l=load(sys.argv[2])
def px(buf,x,y): i=(y*w+x)*3; return tuple(buf[i:i+3])
probes={'oriented_box':(73,41),'mesh':(55,55),'terrain':(73,54),'far':(2,88)}
base={k:px(b,*v) for k,v in probes.items()}; lit={k:px(l,*v) for k,v in probes.items()}
print("   base",base); print("   lit ",lit)
assert lit['oriented_box']==(55,241,73), "oriented box lit probe mismatch"
assert lit['mesh']==(45,91,245), "mesh lit probe mismatch"
assert lit['terrain']==(223,207,63), "terrain lit probe mismatch"
assert lit['far']==base['far'], "far probe changed"
assert base['oriented_box']!=(55,241,73) and base['mesh']!=(45,91,245) and base['terrain']!=(223,207,63), "baseline already lit"
PY
[ $? -eq 0 ] && ok "oriented box, mesh and terrain lit probes match expected Q24.8 values; far probe unchanged" || bad "lit path probes failed"
mkdir -p "$TMP/c" "$TMP/ll"
( cd "$TMP/c" && "$LILAC" aot "$ROOT/tests/lights/paths.lila" -o . >build.log 2>&1 && cc -O2 -I. -I"$ROOT/runtime/src" -c lila_aot.c -o lila_aot.o >>build.log 2>&1 && "$ZIG" build-exe "$ROOT/runtime/src/runner.zig" lila_aot.o -O ReleaseSafe -lc -femit-bin="$TMP/c/lights" ) >"$TMP/c/link.log" 2>&1
[ -x "$TMP/c/lights" ] || bad "C AOT build failed"
( cd "$TMP/ll" && "$LILAC" aot-llvm "$ROOT/tests/lights/paths.lila" -o . >build.log 2>&1 && "$ZIG" cc -c -O2 lila_aot.ll -o lila_aot.o >>build.log 2>&1 && "$ZIG" build-exe "$ROOT/runtime/src/runner.zig" lila_aot.o -O ReleaseSafe -lc -femit-bin="$TMP/ll/lights" ) >"$TMP/ll/link.log" 2>&1
[ -x "$TMP/ll/lights" ] || bad "LLVM AOT build failed"
for be in c ll; do
  ( cd "$TMP/$be" && ./lights "$TMP/lights.libyte" --noauto --no-audio --frames 1 --aot --state-hash-abi ) >"$TMP/$be/run.log" 2>&1
  hh="$(grep -oE 'state hash \(abi\): 0x[0-9A-F]+' "$TMP/$be/run.log" | tail -1 | awk '{print $NF}')"
  [ "$hh" = "$zh" ] && ok "$be AOT hash matches Zig ($hh)" || bad "$be AOT hash $hh != $zh"
done
wh="$(node "$ROOT/scripts/wasm_oriented_box.mjs" "$ROOT/runtime/wasm.wasm" "$TMP/lights.libyte" 1 2>&1 | grep -oE 'state=0x[0-9A-F]+' | cut -d= -f2)"
[ "$wh" = "$zh" ] && ok "Wasm SIMD hash matches Zig ($wh)" || bad "Wasm hash $wh != $zh"
# one anti-vacuous leg per path: disable lit_ok for that path, patch must compile
for spec in box:"(55,241,73)":73:41 mesh:"(45,91,245)":55:55 terrain:"(223,207,63)":73:54; do
  path="${spec%%:*}"; rest="${spec#*:}"; want="${rest%%:*}"; rest="${rest#*:}"; px="${rest%%:*}"; py="${rest##*:}"
  rm -rf "$TMP/sab"; mkdir -p "$TMP/sab"; cp -r "$TMP/rt/." "$TMP/sab/"
  python3 - "$TMP/sab/modal_mesh.zig" "$path" <<'PY'
import sys
p,path=sys.argv[1],sys.argv[2]; s=open(p).read()
pat={'box':'.shade = 0.9, .n = nn, .lit_ok = true','mesh':'.shade = shadeMesh(n), .n = n, .lit_ok = true','terrain':'.shade = sh, .n = nn, .lit_ok = true'}[path]
assert s.count(pat)==1, s.count(pat)
new=pat.replace('.lit_ok = true','.lit_ok = false')
open(p,'w').write(s.replace(pat,new,1))
PY
  if grep -qF 'lit_ok = false' "$TMP/sab/modal_mesh.zig"; then echo "SABOTAGE lights $path landed"; ok "SABOTAGE lights $path landed"; else bad "SABOTAGE lights $path did not land"; fi
  if ( cd "$TMP/sab" && "$ZIG" build-exe runner.zig -O ReleaseSafe -lc -femit-bin="$TMP/runner_sab" ) >"$TMP/sab/build.log" 2>&1; then
    mkdir -p "$TMP/sabrun"; ( cd "$TMP/sabrun" && "$TMP/runner_sab" "$TMP/lights.libyte" --noauto --no-audio --frames 1 --ppm l.ppm ) >/dev/null 2>&1
    python3 - "$TMP/sabrun/l.ppm" "$px" "$py" "$want" <<'PY'
import sys
raw=open(sys.argv[1],'rb').read().split(b'\n',3); w,h=map(int,raw[1].split()); b=raw[3]
x,y=int(sys.argv[2]),int(sys.argv[3]); want=tuple(int(v) for v in sys.argv[4].strip('()').split(','))
i=(y*w+x)*3
assert tuple(b[i:i+3])!=want, "sabotaged path still lit"
PY
    [ $? -eq 0 ] && ok "sabotaged $path light fails its probe" || bad "sabotage $path not caught"
  else echo "FAIL: sabotage build failed ($path)"; FAIL=$((FAIL+1)); fi
done
echo "lights paths gate: PASS=$PASS FAIL=$FAIL"; [ "$FAIL" -eq 0 ] || exit 1
