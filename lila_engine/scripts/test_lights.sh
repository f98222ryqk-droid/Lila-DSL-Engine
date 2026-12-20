#!/usr/bin/env bash
# Slice 12a-1: point lights on analytic sphere and box only.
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
for f in overcap:E_LIGHT_OVER_CAP bad_kind:E_LIGHT_BAD_KIND bad_falloff:E_LIGHT_BAD_FALLOFF; do
  name="${f%%:*}"; code="${f##*:}"
  out="$("$LILAC" build "$ROOT/tests/lights/$name.lila" -o "$TMP/$name.libyte" 2>&1 || true)"
  echo "$out" | grep -q "$code" && ok "$name trips $code" || bad "$name did not trip $code"
done
"$LILAC" build "$ROOT/tests/lights/box_sphere.lila" -o "$TMP/lights.libyte" >/dev/null 2>&1 || bad "build lights fixture failed"
sed 's/2.0, 0xFFFFFFFF/0.0, 0xFFFFFFFF/' "$ROOT/tests/lights/box_sphere.lila" > "$TMP/nolight.lila"
"$LILAC" build "$TMP/nolight.lila" -o "$TMP/nolight.libyte" >/dev/null 2>&1 || bad "build zero-light fixture failed"
mkdir -p "$TMP/base" "$TMP/baseoff" "$TMP/lit"
( cd "$TMP/base" && "$TMP/runner_lit" "$TMP/nolight.libyte" --noauto --no-audio --frames 1 --ppm l.ppm --state-hash-abi ) >"$TMP/base/run.log" 2>&1
( cd "$TMP/baseoff" && "$ROOT/runtime/runner" "$TMP/lights.libyte" --noauto --no-audio --frames 1 --ppm l.ppm --state-hash-abi ) >"$TMP/baseoff/run.log" 2>&1
( cd "$TMP/lit" && "$TMP/runner_lit" "$TMP/lights.libyte" --noauto --no-audio --frames 1 --ppm l.ppm --state-hash-abi ) >"$TMP/lit/run.log" 2>&1
zh="$(grep -oE 'state hash \(abi\): 0x[0-9A-F]+' "$TMP/lit/run.log" | tail -1 | awk '{print $NF}')"
bh="$(grep -oE 'state hash \(abi\): 0x[0-9A-F]+' "$TMP/base/run.log" | tail -1 | awk '{print $NF}')"
[ -n "$zh" ] && [ "$zh" = "$bh" ] && ok "zero-light and lit carts have the same state hash ($zh)" || bad "state hash moved ($bh -> $zh)"
python3 - "$TMP/base/l.ppm" "$TMP/lit/l.ppm" <<'PY'
import sys
def load(p):
    raw=open(p,'rb').read().split(b'\n',3); w,h=map(int,raw[1].split()); return w,raw[3]
w,b=load(sys.argv[1]); _,l=load(sys.argv[2])
def px(buf,x,y): i=(y*w+x)*3; return tuple(buf[i:i+3])
probes={'sphere':(54,41),'box':(73,41),'far':(2,88),'bg':(2,2)}
base={k:px(b,*v) for k,v in probes.items()}; lit={k:px(l,*v) for k,v in probes.items()}
print("   base",base); print("   lit ",lit)
assert lit['sphere']==(255,53,53), "sphere lit probe does not match expected Q24.8 law"
assert lit['box']==(47,205,62), "box lit probe does not match expected Q24.8 law"
assert base['sphere']!=(255,53,53) and base['box']!=(47,205,62), "baseline already lit"
assert lit['far']==base['far'], "far probe changed"
assert lit['bg']==base['bg'], "background changed"
assert not all(px(l,x,y)==base['bg'] for x in range(0,w,7) for y in range(0,96,7)), "blank frame accepted"
PY
[ $? -eq 0 ] && ok "box and sphere lit probes match expected Q24.8 law; far probe and bg unchanged; blank rejected" || bad "lit probe check failed"
mkdir -p "$TMP/c" "$TMP/ll"
( cd "$TMP/c" && "$LILAC" aot "$ROOT/tests/lights/box_sphere.lila" -o . >build.log 2>&1 && cc -O2 -I. -I"$ROOT/runtime/src" -c lila_aot.c -o lila_aot.o >>build.log 2>&1 && "$ZIG" build-exe "$ROOT/runtime/src/runner.zig" lila_aot.o -O ReleaseSafe -lc -femit-bin="$TMP/c/lights" ) >"$TMP/c/link.log" 2>&1
[ -x "$TMP/c/lights" ] || bad "C AOT build failed"
( cd "$TMP/ll" && "$LILAC" aot-llvm "$ROOT/tests/lights/box_sphere.lila" -o . >build.log 2>&1 && "$ZIG" cc -c -O2 lila_aot.ll -o lila_aot.o >>build.log 2>&1 && "$ZIG" build-exe "$ROOT/runtime/src/runner.zig" lila_aot.o -O ReleaseSafe -lc -femit-bin="$TMP/ll/lights" ) >"$TMP/ll/link.log" 2>&1
[ -x "$TMP/ll/lights" ] || bad "LLVM AOT build failed"
for be in c ll; do
  ( cd "$TMP/$be" && ./lights "$TMP/lights.libyte" --noauto --no-audio --frames 1 --aot --state-hash-abi ) >"$TMP/$be/run.log" 2>&1
  hh="$(grep -oE 'state hash \(abi\): 0x[0-9A-F]+' "$TMP/$be/run.log" | tail -1 | awk '{print $NF}')"
  [ "$hh" = "$zh" ] && ok "$be AOT hash matches Zig ($hh)" || bad "$be AOT hash $hh != $zh"
done
wh="$(node "$ROOT/scripts/wasm_oriented_box.mjs" "$ROOT/runtime/wasm.wasm" "$TMP/lights.libyte" 1 2>&1 | grep -oE 'state=0x[0-9A-F]+' | cut -d= -f2)"
[ "$wh" = "$zh" ] && ok "Wasm SIMD hash matches Zig ($wh)" || bad "Wasm hash $wh != $zh"
mkdir -p "$TMP/sab"; cp -r "$TMP/rt/." "$TMP/sab/"
python3 - "$TMP/sab/modal_mesh.zig" <<'PY'
import sys
p=sys.argv[1]; s=open(p).read(); old="lit_q = lightSum(hp, best.n);"; assert s.count(old)==1
open(p,'w').write(s.replace(old,"lit_q = lightSum(hp, best.n) * 0; // SABOTAGE lights",1))
PY
if grep -qF 'SABOTAGE lights' "$TMP/sab/modal_mesh.zig"; then echo "SABOTAGE lights landed"; ok "SABOTAGE lights landed"; else bad "SABOTAGE lights did not land"; fi
if ( cd "$TMP/sab" && "$ZIG" build-exe runner.zig -O ReleaseSafe -lc -femit-bin="$TMP/runner_sab" ) >"$TMP/sab/build.log" 2>&1; then
  mkdir -p "$TMP/sabrun"; ( cd "$TMP/sabrun" && "$TMP/runner_sab" "$TMP/lights.libyte" --noauto --no-audio --frames 1 --ppm l.ppm ) >/dev/null 2>&1
  python3 - "$TMP/sabrun/l.ppm" <<'PY'
import sys
raw=open(sys.argv[1],'rb').read().split(b'\n',3); w,h=map(int,raw[1].split()); b=raw[3]
i=(41*w+54)*3
assert tuple(b[i:i+3])!=(255,53,53), "sabotaged light sum still lit"
PY
  [ $? -eq 0 ] && ok "sabotaged light sum fails lit probe" || bad "sabotage not caught"
else echo "FAIL: sabotage build failed"; FAIL=$((FAIL+1)); fi
echo "lights gate: PASS=$PASS FAIL=$FAIL"; [ "$FAIL" -eq 0 ] || exit 1
