#!/usr/bin/env bash
# scripts/test_gltf_import.sh — Slice 10 glTF 2.0 reader + .lilamesh gate.
set -u
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT" || exit 2
ZIG="${ZIG:-$HOME/.local/zig/zig}"
OUT="${LILA_GATE_TMP:-/tmp/lila_gltf_import}"
LILAC="${LILAC:-$ROOT/compiler/target/release/lilac}"
FIX="$ROOT/tests/gltf"
CFG="$ROOT/runtime/src/engine_config.zig"
PROFILES="$ROOT/scripts/engine_profiles.sh"
PASS=0; FAIL=0
ok() { PASS=$((PASS + 1)); echo "  ok   $*"; }
bad() { FAIL=$((FAIL + 1)); echo "  FAIL $*"; }
hash_of() { grep -oE 'state hash \(abi\): 0x[0-9A-Fa-f]+' "$1" | tail -1 | grep -oE '0x[0-9A-Fa-f]+'; }

[ -x "$LILAC" ] || { echo "error: no lilac" >&2; exit 2; }
[ -x "$ZIG" ] || { echo "error: no zig" >&2; exit 2; }
command -v node >/dev/null 2>&1 || { echo "error: node required" >&2; exit 2; }
mkdir -p "$OUT" || exit 2
rm -rf "$OUT"/*

echo "== 1. CLI round-trip on hand-made two-node glTF fixture"
"$LILAC" gltf "$FIX/two_node.gltf" -o "$OUT/two_node.lilamesh" --dump > "$OUT/dump.txt" 2>&1
if [ $? -eq 0 ] && grep -q '^nodes=2$' "$OUT/dump.txt" && grep -q '^meshes=1$' "$OUT/dump.txt" && grep -q '^triangles=1$' "$OUT/dump.txt" && grep -q '^materials=1$' "$OUT/dump.txt" && grep -q '^images=1$' "$OUT/dump.txt" && grep -q 'world_t=(1.0000,5.0000,0.0000)' "$OUT/dump.txt"; then
    ok "dump: nodes=2 meshes=1 triangles=1 materials=1 images=1; child world transform (1,5,0)"
else bad "fixture dump/CLI failed: $(cat "$OUT/dump.txt")"; fi
python3 - "$OUT/two_node.lilamesh" <<'PY'
import struct, sys
b = open(sys.argv[1], 'rb').read()
assert b[:4] == b'LMSH'
ver, nn, nm, np, nt, nmat, nim, nb, nc = struct.unpack_from('<9I', b, 4)
assert (ver, nn, nm, np, nt, nmat, nim, nb, nc) == (1, 2, 1, 1, 1, 1, 1, 0, 0), (ver, nn, nm, np, nt, nmat, nim, nb, nc)
p = 40
for idx in range(nn):
    parent, mesh, nl = struct.unpack_from('<iiI', b, p); p += 12
    name = b[p:p+nl].decode(); p += nl
    world = struct.unpack_from('<16f', b, p); p += 64
    if idx == 0:
        assert (parent, mesh, name) == (-1, -1, 'Root')
        assert abs(world[12]-1.0) < 1e-6 and abs(world[13]-2.0) < 1e-6
    else:
        assert (parent, mesh, name) == (0, 0, 'Tri')
        assert abs(world[12]-1.0) < 1e-6 and abs(world[13]-5.0) < 1e-6 and abs(world[14]) < 1e-6
print("baked node transforms root=(1,2,0) child=(1,5,0) OK")
PY
if [ $? -eq 0 ]; then ok "binary .lilamesh node table carries baked transforms"; else bad ".lilamesh node table check failed"; fi
"$LILAC" gltf "$FIX/two_node.gltf" -o "$OUT/two_node_b.lilamesh" > /dev/null 2>&1
if cmp -s "$OUT/two_node.lilamesh" "$OUT/two_node_b.lilamesh"; then ok "same input twice gives byte-identical .lilamesh ($(wc -c < "$OUT/two_node.lilamesh") B)"; else bad "same input twice differs"; fi
# .glb form of the same fixture
python3 - "$FIX/two_node.gltf" "$OUT/two_node.glb" "$OUT/two_node.bin" <<'PY'
import base64, json, struct, sys
src, glb_path, bin_path = sys.argv[1], sys.argv[2], sys.argv[3]
d = json.load(open(src))
uri = d['buffers'][0].pop('uri')
raw = base64.b64decode(uri.split(',', 1)[1])
open(bin_path, 'wb').write(raw)
j = json.dumps(d, separators=(',', ':')).encode()
j += b' ' * ((4 - len(j) % 4) % 4)
binpad = raw + b'\x00' * ((4 - len(raw) % 4) % 4)
total = 12 + 8 + len(j) + 8 + len(binpad)
glb = b'glTF' + struct.pack('<II', 2, total) + struct.pack('<II', len(j), 0x4E4F534A) + j + struct.pack('<II', len(binpad), 0x004E4942) + binpad
open(glb_path, 'wb').write(glb)
PY
"$LILAC" gltf "$OUT/two_node.glb" -o "$OUT/two_node_glb.lilamesh" --dump > "$OUT/glb_dump.txt" 2>&1
if [ $? -eq 0 ] && grep -q '^nodes=2$' "$OUT/glb_dump.txt" && grep -q '^triangles=1$' "$OUT/glb_dump.txt" && grep -q 'world_t=(1.0000,5.0000,0.0000)' "$OUT/glb_dump.txt"; then
    ok ".glb binary chunk reads same fixture: nodes=2 triangles=1 child=(1,5,0)"
else bad ".glb read failed: $(cat "$OUT/glb_dump.txt" | tail -3)"; fi

echo "== 2. named E_GLTF_* error fixtures"
python3 - "$FIX/two_node.gltf" "$OUT/errs" <<'PY'
import copy, json, os, struct, sys
src, d = sys.argv[1], sys.argv[2]
os.makedirs(d, exist_ok=True)
base = json.load(open(src))
def save(code, name, obj):
    open(os.path.join(d, name), 'w').write(json.dumps(obj, indent=2))
# bad glb magic
open(os.path.join(d, 'E_GLTF_BAD_MAGIC.glb'), 'wb').write(b'NOPE' + struct.pack('<II', 2, 12))
# bad glb version
open(os.path.join(d, 'E_GLTF_BAD_VERSION.glb'), 'wb').write(b'glTF' + struct.pack('<II', 1, 12))
# missing JSON chunk
open(os.path.join(d, 'E_GLTF_MISSING_CHUNK.glb'), 'wb').write(b'glTF' + struct.pack('<II', 2, 12))
o = copy.deepcopy(base); o['buffers'][0]['byteLength'] = 999; save('E_GLTF_TRUNCATED_BUFFER', 'E_GLTF_TRUNCATED_BUFFER.gltf', o)
o = copy.deepcopy(base); o['bufferViews'][0]['byteOffset'] = 44; save('E_GLTF_BAD_BUFFER_VIEW', 'E_GLTF_BAD_BUFFER_VIEW.gltf', o)
o = copy.deepcopy(base); o['accessors'][0]['count'] = 100; save('E_GLTF_BAD_ACCESSOR', 'E_GLTF_BAD_ACCESSOR.gltf', o)
o = copy.deepcopy(base); o['accessors'][0]['componentType'] = 9999; save('E_GLTF_UNKNOWN_COMPONENT_TYPE', 'E_GLTF_UNKNOWN_COMPONENT_TYPE.gltf', o)
o = copy.deepcopy(base); o['meshes'][0]['primitives'][0]['mode'] = 1; save('E_GLTF_UNSUPPORTED_MODE', 'E_GLTF_UNSUPPORTED_MODE.gltf', o)
o = copy.deepcopy(base); o['asset']['version'] = '1.0'; save('E_GLTF_BAD_VERSION', 'E_GLTF_BAD_VERSION.gltf', o)
PY
CODES_OK=0; LIST=""
for f in "$OUT/errs"/*; do
    code="$(basename "$f")"; code="${code%%.*}"
    if "$LILAC" gltf "$f" -o "$OUT/e.lilamesh" > "$OUT/e.out" 2>&1; then bad "error fixture $code was accepted"; else
        if grep -q "error\[$code\]" "$OUT/e.out"; then
            CODES_OK=$((CODES_OK + 1)); LIST="$LIST $code"
            if ! grep -qE '[0-9]' "$OUT/e.out"; then bad "$code diagnostic lacks index/offset: $(cat "$OUT/e.out")"; fi
        else bad "$code gave wrong diagnostic: $(head -1 "$OUT/e.out")"; fi
    fi
done
if [ "$CODES_OK" -ge 8 ]; then ok "$CODES_OK E_GLTF_* error fixtures rejected with named codes:$LIST"; else bad "only $CODES_OK E_GLTF_* fixtures passed"; fi

echo "== 3. anti-vacuous: corrupt bufferView offset, assert E_GLTF_BAD_BUFFER_VIEW"
python3 - "$FIX/two_node.gltf" "$OUT/sab.gltf" <<'PY'
import json, sys
d = json.load(open(sys.argv[1])); d['bufferViews'][0]['byteOffset'] = 44
open(sys.argv[2], 'w').write(json.dumps(d, indent=2))
PY
if [ -s "$OUT/two_node.lilamesh" ]; then ok "clean fixture parsed first, before corruption"; else bad "clean fixture missing before sabotage"; fi
echo "   SABOTAGE gltf-buffer-view-offset landed bufferView=0 offset=44"
if "$LILAC" gltf "$OUT/sab.gltf" -o "$OUT/sab.lilamesh" > "$OUT/sab.out" 2>&1; then
    bad "corrupted bufferView offset was accepted"
else
    if grep -q 'error\[E_GLTF_BAD_BUFFER_VIEW\]' "$OUT/sab.out" && grep -q 'bufferView 0 offset 44' "$OUT/sab.out"; then
        ok "corrupted bufferView offset fails on right code: $(head -1 "$OUT/sab.out")"
    else bad "corrupted bufferView offset wrong failure: $(cat "$OUT/sab.out")"; fi
fi

echo "== 4. runtime load/transform/hash + Zig/Wasm parity + sizes"
cp "$CFG" "$OUT/engine_config.bak"; cp "$PROFILES" "$OUT/engine_profiles.bak"
restore_cfg() { cp "$OUT/engine_config.bak" "$CFG"; cp "$OUT/engine_profiles.bak" "$PROFILES"; }
trap restore_cfg EXIT
sed -i 's/pub const GLTF_MESH: bool = false;/pub const GLTF_MESH: bool = true;/' "$CFG"
sed -i 's/P_gltf_mesh=0/P_gltf_mesh=1/g' "$PROFILES"
( cd "$ROOT/runtime" && "$ZIG" build-exe src/runner.zig -O ReleaseSafe -lc -femit-bin="$OUT/runner_gltf" ) > "$OUT/runner.build.log" 2>&1
[ -x "$OUT/runner_gltf" ] && ok "GLTF_MESH-on runner builds" || bad "runner build failed: $(tail -4 "$OUT/runner.build.log")"
cp "$FIX/two_node.lila" "$OUT/two_node_runtime.lila"
if "$LILAC" build "$OUT/two_node_runtime.lila" -o "$OUT/two_node_runtime.libyte" > "$OUT/cart.build.log" 2>&1; then
    ok "gltf_file cart builds from baked .lilamesh"
else bad "gltf_file cart build failed: $(tail -4 "$OUT/cart.build.log")"; fi
if [ -x "$OUT/runner_gltf" ] && [ -s "$OUT/two_node_runtime.libyte" ]; then
    ( cd "$OUT" && "$OUT/runner_gltf" two_node_runtime.libyte --noauto --no-audio --frames 4 --sram z1.sram --state-hash-abi > z1.log 2>&1 )
    H1=$(hash_of "$OUT/z1.log")
    python3 - "$OUT/z1.sram" <<'PY'
import struct, sys
b = open(sys.argv[1], 'rb').read(); v = [struct.unpack_from('<f', b, i*4)[0] for i in range(8)]
assert v[0:4] == [2.0, 1.0, 1.0, 1.0], v[0:4]
assert abs(v[4]-1.0) < 1e-5 and abs(v[5]-5.0) < 1e-5 and abs(v[6]) < 1e-5 and v[7] == 1.0, v[4:8]
print(f"runtime load counts=(2,1,1,1) transformed_vertex=({v[4]:.1f},{v[5]:.1f},{v[6]:.1f}) node={int(v[7])}")
PY
    if [ $? -eq 0 ]; then ok "runtime loads .lilamesh, transforms vertex through baked child node: (1,5,0)"; else bad "runtime transform check failed"; fi
    ( cd "$OUT" && "$OUT/runner_gltf" two_node_runtime.libyte --noauto --no-audio --frames 4 --sram z2.sram --state-hash-abi > z2.log 2>&1 )
    H2=$(hash_of "$OUT/z2.log")
    if [ -n "$H1" ] && [ "$H1" = "$H2" ] && cmp -s "$OUT/z1.sram" "$OUT/z2.sram"; then ok "same runtime run twice: hash $H1, identical SRAM"; else bad "runtime repeat mismatch: $H1 vs $H2"; fi
else bad "skipping runtime run"; fi
( cd "$ROOT/runtime" && "$ZIG" build-exe src/wasm.zig -target wasm32-freestanding -mcpu=generic+simd128 -fno-entry -rdynamic -O ReleaseSmall -femit-bin="$OUT/lila_on.wasm" ) > "$OUT/wasm_on.build.log" 2>&1
if [ -s "$OUT/lila_on.wasm" ] && [ -s "$OUT/two_node_runtime.libyte" ]; then
    LILA_WASM="$OUT/lila_on.wasm" node scripts/phys_joints_wasm.mjs "$OUT/two_node_runtime.libyte" 4 "$OUT/w.sram" > "$OUT/w.log" 2>&1
    HW=$(grep -oE 'hash=0x[0-9A-Fa-f]+' "$OUT/w.log" | sed 's/hash=//')
    H1=$(hash_of "$OUT/z1.log")
    if [ -n "$HW" ] && [ "$HW" = "$H1" ] && cmp -s "$OUT/z1.sram" "$OUT/w.sram"; then ok "Zig and Wasm agree on mesh load state hash $H1 and SRAM"; else bad "Zig/Wasm mismatch: Zig=$H1 Wasm=$HW"; fi
else bad "Wasm on build/cart missing"; fi
restore_cfg; trap - EXIT
sed -i 's/pub const MESH_DRAW: bool = true;/pub const MESH_DRAW: bool = false;/; s/pub const GLTF_MESH: bool = true;/pub const GLTF_MESH: bool = false;/' runtime/src/engine_config.zig
( cd "$ROOT/runtime" && "$ZIG" build-exe src/wasm.zig -target wasm32-freestanding -mcpu=generic+simd128 -fno-entry -rdynamic -O ReleaseSmall -femit-bin="$OUT/lila_off.wasm" ) > "$OUT/wasm_off.build.log" 2>&1
if [ -s "$OUT/lila_on.wasm" ] && [ -s "$OUT/lila_off.wasm" ]; then
    SZ_ON=$(wc -c < "$OUT/lila_on.wasm"); SZ_OFF=$(wc -c < "$OUT/lila_off.wasm")
    if [ "$SZ_OFF" -lt "$SZ_ON" ]; then ok "Wasm GLTF_MESH on=$SZ_ON B off=$SZ_OFF B delta=$((SZ_ON-SZ_OFF)) B"; else bad "Wasm off ($SZ_OFF) not smaller than on ($SZ_ON)"; fi
    echo "   wasm on : $SZ_ON B sha256=$(sha256sum "$OUT/lila_on.wasm" | cut -d' ' -f1)"
    echo "   wasm off: $SZ_OFF B sha256=$(sha256sum "$OUT/lila_off.wasm" | cut -d' ' -f1)"
else bad "Wasm on/off missing"; fi
sed -i 's/pub const MESH_DRAW: bool = false;/pub const MESH_DRAW: bool = true;/; s/pub const GLTF_MESH: bool = false;/pub const GLTF_MESH: bool = true;/' runtime/src/engine_config.zig
if "$LILAC" build tests/anim/anim_game.lila -o "$OUT/no_gltf.libyte" > "$OUT/nog.build.log" 2>&1; then
    LILA_WASM="$OUT/lila_on.wasm" node scripts/phys_joints_wasm.mjs "$OUT/no_gltf.libyte" 20 "$OUT/ng_on.sram" > "$OUT/ng_on.log" 2>&1
    LILA_WASM="$OUT/lila_off.wasm" node scripts/phys_joints_wasm.mjs "$OUT/no_gltf.libyte" 20 "$OUT/ng_off.sram" > "$OUT/ng_off.log" 2>&1
    H_ON=$(grep -oE 'hash=0x[0-9A-Fa-f]+' "$OUT/ng_on.log" | sed 's/hash=//'); H_OFF=$(grep -oE 'hash=0x[0-9A-Fa-f]+' "$OUT/ng_off.log" | sed 's/hash=//')
    if [ -n "$H_ON" ] && [ "$H_ON" = "$H_OFF" ] && cmp -s "$OUT/ng_on.sram" "$OUT/ng_off.sram"; then ok "no-gltf cart hash=$H_ON identical with GLTF_MESH on/off"; else bad "no-gltf cart differs on/off: $H_ON vs $H_OFF"; fi
else bad "no-gltf cart build failed"; fi

echo "== 5. timing: 5 runs runner_gltf, median with spread"
if [ -x "$OUT/runner_gltf" ] && [ -s "$OUT/two_node_runtime.libyte" ]; then
    python3 - "$OUT/runner_gltf" "$OUT/two_node_runtime.libyte" "$OUT" <<'PY'
import subprocess, sys, time, statistics
exe, cart, cwd = sys.argv[1], sys.argv[2], sys.argv[3]
ts = []
for i in range(5):
    t0 = time.perf_counter()
    subprocess.run([exe, cart, "--noauto", "--no-audio", "--frames", "400", "--sram", f"tm{i}.bin", "--state-hash-abi"], cwd=cwd, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, check=True)
    ts.append((time.perf_counter() - t0) * 1000.0)
print("   ms:", " ".join(f"{x:.2f}" for x in ts))
print(f"   median={statistics.median(ts):.2f} ms spread={max(ts)-min(ts):.2f} ms (min={min(ts):.2f} max={max(ts):.2f})")
PY
    [ $? -eq 0 ] && ok "timing recorded (5 runs, median + spread)" || bad "timing failed"
else bad "skipping timing"; fi

echo "== 6. docs"
if grep -q 'E_GLTF_BAD_BUFFER_VIEW' docs/GLTF.md && grep -q 'E_GLTF_UNKNOWN_COMPONENT_TYPE' docs/GLTF.md && grep -q 'E_GLTF_UNSUPPORTED_MODE' docs/GLTF.md && grep -q 'uint8' docs/GLTF.md && grep -q 'Slice 11' docs/GLTF.md && grep -q 'images' docs/GLTF.md; then ok "docs/GLTF.md covers features, unsupported list, quantisation, error table and numbers"; else bad "docs/GLTF.md missing sections"; fi
echo "RESULT: $PASS pass, $FAIL fail"
[ "$FAIL" -eq 0 ]
