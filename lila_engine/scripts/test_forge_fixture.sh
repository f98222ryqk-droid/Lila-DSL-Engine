#!/usr/bin/env bash
# scripts/test_forge_fixture.sh — Q7 gate: demo/forge_multirig carries its data.
#
# The demo's scene is demo/forge_multirig/multirig.glb (mesh Arm #arm, mesh
# Leg #leg) and the same scene exported as multirig.gltf. multirig.bin is the
# one buffer of that scene, carried beside it (it is byte-for-byte the buffer
# embedded in the .gltf's data: URI). This gate proves, in one run:
#
#   0. CORRUPTION FIRST: the .glb renamed away -> the forge exits non-zero and
#      names 'multirig.glb'; the .bin deleted -> the forge exits non-zero and
#      names 'multirig.bin'. Each sabotage is asserted to have landed before
#      the forge runs, so neither leg can pass vacuously.
#   1. the shipped multirig.bin (1184 B, sha256 pinned) still equals the buffer
#      the .gltf embeds — two independent derivations of the same bytes.
#   2. the demo forges from the tree's own inputs: exit 0, and pak / manifest /
#      forgepack are BYTE-IDENTICAL to the committed game.lilapak (sha256
#      pinned) — the demo is reproducible, not just "runs".
#   3. the EXTERNAL-BUFFER door: a .gltf that names 'multirig.bin' forges the
#      SAME pak hash — and does so when the tool is started from a foreign
#      working directory, which is what the v96 resolution fix is about (the
#      buffer is read beside the .gltf, never from the process CWD).
#
#   LILA_GATE_TMP=/path/you/own scripts/test_forge_fixture.sh
set -u

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT" || exit 2
LILAC="$ROOT/compiler/target/release/lilac"
OUT="${LILA_GATE_TMP:-$ROOT/build/forge_multirig}"
FIX="$ROOT/demo/forge_multirig"
mkdir -p "$OUT" || exit 2

PAK_SHA=f30ca7ee31a6ae9d90c27008a3822d1d80410b31cd679baf4a65e00edc12f301
MAN_SHA=497a868561df5221e745a9cc9b7a972be4651b584620cd89e61b1fc217adf9e5
FGP_SHA=2b0f319d56897516729436e80ce5ac5f7786a1bc78d8d0ab03448e94b6017fac
BIN_SHA=b1e61fa15895bc3d764cecec6a6f3f8f36c48e700179220a1add124293e4f5ec

fail=0
checks=0
bad() { echo "FAIL: $*"; fail=1; }
ok() { checks=$((checks + 1)); echo "  ok   $*"; }

[ -x "$LILAC" ] || { echo "error: no lilac at $LILAC (cargo build --release in compiler/)" >&2; exit 2; }

sha() { sha256sum "$1" 2>/dev/null | cut -d' ' -f1; }

# ---- 0. corruption first ------------------------------------------------
echo "== 0. corruption: a missing input must fail by name, non-zero"
rm -rf "$OUT/c_glb" && mkdir -p "$OUT/c_glb/out"
cp "$FIX/multirigpak.lila" "$FIX/assets.lilaforge" "$FIX/multirig.glb" "$OUT/c_glb/" || exit 2
mv "$OUT/c_glb/multirig.glb" "$OUT/c_glb/multirig.glb.moved"
if [ ! -e "$OUT/c_glb/multirig.glb" ] && [ -f "$OUT/c_glb/multirig.glb.moved" ]; then
    ok "sabotage landed: multirig.glb renamed away in the copy"
else
    bad "the .glb rename did NOT land — the leg would be vacuous"
fi
( cd "$OUT/c_glb" && "$LILAC" forge multirigpak.lila --assets assets.lilaforge -o out ) > "$OUT/c_glb.log" 2>&1
rc=$?
if [ "$rc" -eq 0 ]; then
    bad "a renamed .glb still forged (exit 0) — the missing input is silent"
elif ! grep -q "multirig\.glb: No such file" "$OUT/c_glb.log"; then
    bad "the .glb failure did not name multirig.glb: $(tail -1 "$OUT/c_glb.log")"
else
    ok "missing multirig.glb -> exit $rc, named: $(tail -1 "$OUT/c_glb.log")"
fi

rm -rf "$OUT/c_bin" && mkdir -p "$OUT/c_bin/out"
cp "$FIX/multirigpak.lila" "$OUT/c_bin/" || exit 2
cp "$FIX/multirig.bin" "$OUT/c_bin/gone.bin" || exit 2   # never named as the buffer
python3 - "$FIX/multirig.gltf" "$OUT/c_bin/multirig.gltf" <<'PY' || exit 2
import json, sys
d = json.load(open(sys.argv[1]))
d['buffers'][0] = {'byteLength': d['buffers'][0]['byteLength'], 'uri': 'multirig.bin'}
json.dump(d, open(sys.argv[2], 'w'))
PY
printf 'mesh Arm = multirig.gltf#arm\nmesh Leg = multirig.gltf#leg\n' > "$OUT/c_bin/assets.lilaforge"
if [ ! -e "$OUT/c_bin/multirig.bin" ]; then
    ok "sabotage landed: multirig.bin absent from the copy"
else
    bad "multirig.bin is present in the copy — the leg would be vacuous"
fi
( cd "$OUT/c_bin" && "$LILAC" forge multirigpak.lila --assets assets.lilaforge -o out ) > "$OUT/c_bin.log" 2>&1
rc=$?
if [ "$rc" -eq 0 ]; then
    bad "a missing multirig.bin still forged (exit 0) — the missing input is silent"
elif ! grep -q "buffers\[0\].uri 'multirig\.bin'" "$OUT/c_bin.log"; then
    bad "the .bin failure did not name multirig.bin: $(tail -1 "$OUT/c_bin.log")"
else
    ok "missing multirig.bin -> exit $rc, named: $(tail -1 "$OUT/c_bin.log")"
fi

# ---- 1. the shipped buffer is the scene's own bytes ---------------------
echo "== 1. demo/forge_multirig/multirig.bin (1184 B)"
if [ ! -f "$FIX/multirig.bin" ]; then
    bad "demo/forge_multirig/multirig.bin is missing from the tree"
else
    got="$(sha "$FIX/multirig.bin")"
    [ "$got" = "$BIN_SHA" ] && ok "multirig.bin sha256 $got" \
        || bad "multirig.bin sha256 $got, pinned $BIN_SHA"
    sz=$(stat -c %s "$FIX/multirig.bin")
    [ "$sz" = 1184 ] && ok "multirig.bin is 1184 B" || bad "multirig.bin is $sz B, expected 1184"
    if command -v python3 >/dev/null 2>&1; then
        got2="$(python3 - "$FIX/multirig.gltf" <<'PY'
import base64, hashlib, json, sys
d = json.load(open(sys.argv[1]))
raw = base64.b64decode(d['buffers'][0]['uri'].split(',', 1)[1])
assert len(raw) == d['buffers'][0]['byteLength']
print(hashlib.sha256(raw).hexdigest())
PY
)"
        [ "$got2" = "$got" ] && ok "the .gltf's embedded buffer decodes to the same bytes ($got2)" \
            || bad "the .gltf embeds $got2, the shipped .bin is $got"
    else
        echo "  skip second derivation: no python3 (the pinned sha256 above still holds)"
    fi
fi

# ---- 2. the demo forges from the tree, byte-identical -------------------
echo "== 2. the demo's forge (GLB door, embedded buffer)"
rm -rf "$OUT/good" && mkdir -p "$OUT/good/out"
( cd "$FIX" && "$LILAC" forge multirigpak.lila --assets assets.lilaforge -o "$OUT/good/out" ) > "$OUT/good.log" 2>&1
rc=$?
[ "$rc" -eq 0 ] && ok "forge exit 0" || bad "forge exit $rc: $(tail -1 "$OUT/good.log")"
for f in game.lilapak:$PAK_SHA game.lilamanifest:$MAN_SHA game.forgepack:$FGP_SHA; do
    n="${f%%:*}"; want="${f##*:}"
    if [ ! -f "$OUT/good/out/$n" ]; then bad "forge wrote no $n"; continue; fi
    got="$(sha "$OUT/good/out/$n")"
    [ "$got" = "$want" ] && ok "$n $got (pinned)" || bad "$n sha256 $got, pinned $want"
    cmp -s "$OUT/good/out/$n" "$FIX/$n" && ok "$n is byte-identical to the committed file" \
        || bad "$n differs from the committed $FIX/$n"
done

# ---- 3. the external-buffer door (what the fix is about) ----------------
echo "== 3. the .gltf naming multirig.bin forges the same pak"
rm -rf "$OUT/ext" && mkdir -p "$OUT/ext/out"
cp "$FIX/multirig.bin" "$OUT/ext/multirig.bin" || exit 2
cp "$FIX/multirigpak.lila" "$OUT/ext/" || exit 2
python3 - "$FIX/multirig.gltf" "$OUT/ext/multirig.gltf" <<'PY' || exit 2
import json, sys
d = json.load(open(sys.argv[1]))
d['buffers'][0] = {'byteLength': d['buffers'][0]['byteLength'], 'uri': 'multirig.bin'}
json.dump(d, open(sys.argv[2], 'w'))
PY
printf 'mesh Arm = multirig.gltf#arm\nmesh Leg = multirig.gltf#leg\n' > "$OUT/ext/assets.lilaforge"
if grep -q '"uri": "multirig.bin"' "$OUT/ext/multirig.gltf" && ! grep -q 'data:application/octet-stream' "$OUT/ext/multirig.gltf"; then
    ok "the .gltf names an external multirig.bin (no data: URI left)"
else
    bad "the .gltf rewrite did not land — the leg would be vacuous"
fi
# run it from a FOREIGN working directory: pre-v96 the resolver used the bare
# declared name, so 'multirig.bin' was looked up in this CWD (and not found).
( cd "$OUT" && "$LILAC" forge "$OUT/ext/multirigpak.lila" --assets "$OUT/ext/assets.lilaforge" -o "$OUT/ext/out" ) > "$OUT/ext.log" 2>&1
rc=$?
[ "$rc" -eq 0 ] && ok "forge from a foreign CWD: exit 0" \
    || bad "forge from a foreign CWD: exit $rc: $(tail -1 "$OUT/ext.log")"
if [ -f "$OUT/ext/out/game.lilapak" ]; then
    got="$(sha "$OUT/ext/out/game.lilapak")"
    [ "$got" = "$PAK_SHA" ] && ok "external-buffer pak $got == the committed pak" \
        || bad "external-buffer pak $got, pinned $PAK_SHA"
else
    bad "the external-buffer forge wrote no game.lilapak"
fi

echo
if [ "$fail" -ne 0 ]; then
    echo "forge fixture gate: FAIL"; exit 1
fi
echo "forge fixture gate: ALL GREEN ($checks checks)"; exit 0
