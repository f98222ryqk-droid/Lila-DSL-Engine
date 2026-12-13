#!/usr/bin/env bash
# ============================================================================
# v46_negtest.sh — the glTF door's gate + negative-test battery
# ============================================================================
# THE RUNG (P26.2, glTF-in): the second mesh door. This script proves, in one
# run, on the committed tree:
#
#   GATE 0  the committed fixture triple regenerates byte-exact
#   GATE 1  the three-door CARTRIDGE gate — the same lattice through the
#           .obj / .gltf / .glb doors bakes THREE BYTE-IDENTICAL carts
#           (integer coords: text-f64 == f32-widen, identity by construction)
#   GATE 2  the three-door FORGE gate — one `lilac forge` over the 3-entry
#           mapping emits THREE BYTE-IDENTICAL FGM1 MESH sections
#   GATE 3  the checker-fires class — a tampered comparison (a scaled
#           lattice) MUST fire the GATE 1 equality check (the gate itself
#           is proven to fire, the v44/v45 discipline)
#
# THE NEGATIVE BATTERY: 15 corrupted glTF/GLB files, each driving a minimal
# cart through `lilac build` (the synth door) — every case must FIRE with
# its NAMED diagnostic (exit 1 + needle in stderr). Two forge-side fires
# prove the FGM1 door's wiring too (the loader is shared; the loop is not).
#
# Green re-runs: GATE 1 + GATE 2 twice at the end — FIRE 0 over 0.

set -u
ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
# v48.1 hygiene: prefer the RELEASE lilac (the one verify.sh guarantees on
# a fresh env restore) and fall back to debug — the old debug-only path
# died with "cart did not build" on any tree where only the gate profile
# was built (the 19th-wipe restore hit exactly that). The negtest needles
# are stderr text, profile-independent.
LILAC="$ROOT/compiler/target/release/lilac"
[ -x "$LILAC" ] || LILAC="$ROOT/compiler/target/debug/lilac"
[ -x "$LILAC" ] || { echo "v46_negtest: no lilac binary — run: (cd compiler && cargo build --release)"; exit 1; }
FIX="$ROOT/demo/forge_mesh"
PY=python3
TMP=$(mktemp -d /tmp/lila_v46_negtest.XXXXXX)
trap 'rm -rf "$TMP"' EXIT

FIRED=0
GREEN=0
fail() { echo "v46_negtest: FAILED: $*"; exit 1; }

# minimal cart for a given mesh path
write_cart() { # write_cart <file.lila> <mesh-path>
  cat > "$1" <<EOF
game { title: "M"  width: 64  height: 64 }
mesh cube from "$2";
fn init() { }
fn update() { }
EOF
}

fire() { # fire <name> <needle> <stderr-file> — a corrupted file's named error
  local name="$1" needle="$2" errf="$3"
  if rg -qF -- "$needle" "$errf" 2>/dev/null; then
    echo "  FIRED  $name"
    FIRED=$((FIRED + 1))
  else
    echo "  MISS   $name — needle '$needle' not in output:"
    sed 's/^/         /' "$errf" | head -4
    fail "negative case did not fire by name"
  fi
}

pass() { echo "  PASS   $*"; GREEN=$((GREEN + 1)); }

echo "== GATE 0: committed fixture regenerates byte-exact =="
"$PY" "$ROOT/scripts/gen_v46_fixture_gltf.py" --check >/dev/null \
  || fail "fixture regen check"
pass "fixture regen byte-exact"

echo "== GATE 1: the three-door cartridge gate =="
for door in obj gltf glb; do
  cp "$FIX"/lattice.* "$TMP"/
  sed "s/from \"lattice.gltf\"/from \"lattice.$door\"/" \
    "$FIX/v46_mesh.lila" > "$TMP/cart_$door.lila"
  "$LILAC" build "$TMP/cart_$door.lila" >"$TMP/build_$door.log" 2>&1 \
    || fail "GATE 1: $door cart did not build"
done
H_OBJ=$(sha256sum "$TMP/cart_obj.libyte" | cut -d' ' -f1)
H_GLTF=$(sha256sum "$TMP/cart_gltf.libyte" | cut -d' ' -f1)
H_GLB=$(sha256sum "$TMP/cart_glb.libyte" | cut -d' ' -f1)
[ "$H_OBJ" = "$H_GLTF" ] && [ "$H_GLTF" = "$H_GLB" ] \
  || fail "GATE 1: carts differ ($H_OBJ / $H_GLTF / $H_GLB)"
pass "three carts byte-identical ($H_OBJ)"

echo "== GATE 3: the checker-fires class (a tampered cart must fire) =="
sed 's/scale 1.0/scale 2.0/' "$FIX/v46_mesh.lila" | \
  sed 's/from "lattice.gltf"/from "lattice.obj"/' > "$TMP/cart_scaled.lila"
cp "$FIX"/lattice.* "$TMP"/
"$LILAC" build "$TMP/cart_scaled.lila" >"$TMP/scaled.log" 2>&1 \
  || fail "GATE 3 prep: scaled cart did not build"
H_SC=$(sha256sum "$TMP/cart_scaled.libyte" | cut -d' ' -f1)
if [ "$H_SC" = "$H_OBJ" ]; then
  fail "GATE 3: the scaled cart matched the gate's hash — the check is blind"
fi
pass "the equality check fires on a tampered cart ($H_SC != $H_OBJ)"

echo "== GATE 2: the three-door forge gate (FGM1 sections) =="
mkdir -p "$TMP/forge"
cp "$FIX"/lattice.* "$FIX/v46_mesh.lila" "$FIX/assets.lilaforge" "$TMP/forge/"
( cd "$TMP/forge" && "$LILAC" forge v46_mesh.lila --assets assets.lilaforge \
    > forge.log 2>&1 ) || fail "GATE 2: forge run failed"
"$PY" - "$TMP/forge/game.forgepack" <<'PYEOF' || fail "GATE 2: MESH sections differ"
import struct, sys, hashlib
b = open(sys.argv[1], 'rb').read()
assert b[:4] == b'FGP1', "bad pack magic"
n = struct.unpack_from('<I', b, 4)[0]
off, pos, meshes = 8, 8 + n * 12, []
for i in range(n):
    kind = b[off:off+4]
    idx, ln = struct.unpack_from('<II', b, off+4)
    off += 12
    blob = b[pos:pos+ln]; pos += ln
    if kind == b'MESH':
        meshes.append(hashlib.sha256(blob).hexdigest())
assert len(meshes) == 3, f"want 3 MESH sections, got {len(meshes)}"
assert len(set(meshes)) == 1, f"MESH sections differ: {meshes}"
print("  three MESH sections byte-identical:", meshes[0][:16])
PYEOF
pass "three MESH sections byte-identical"

echo "== THE NEGATIVE BATTERY: 15 corrupted files, each firing by name =="
# build the corrupted fixtures + drive minimal carts through the synth door
mk_bad() { # mk_bad — python writes the corrupted fixtures into $TMP
  "$PY" - "$TMP" <<PYBAD
import sys, struct, os, json
tmp = sys.argv[1]
fix = os.environ["FIX"]
def doc(**kw):
    d = {"asset": {"version": "2.0"}, "buffers": [
            {"byteLength": 12, "uri": "data:application/octet-stream;base64,AAAAAAAAAAAAAAAA"}],
         "bufferViews": [{"buffer": 0, "byteOffset": 0, "byteLength": 12}],
         "accessors": [{"bufferView": 0, "componentType": 5126, "count": 1, "type": "VEC3"}]}
    d.update(kw)
    return json.dumps(d)
def w(name, text):
    with open(os.path.join(tmp, name), "w") as f:
        f.write(text)
w("bad_truncjson.gltf", '{"asset":{"version":"2.0"')
w("bad_noasset.gltf", "{}")
w("bad_nopos.gltf", doc(meshes=[{"primitives": [{"attributes": {"NORMAL": 0}}]}]))
w("bad_acc_oob.gltf", doc(meshes=[{"primitives": [{"attributes": {"POSITION": 99}}]}]))
w("bad_skin.gltf", doc(meshes=[{"primitives": [{"attributes": {"POSITION": 0, "JOINTS_0": 0}}]}]))
w("bad_morph.gltf", doc(meshes=[{"primitives": [{"attributes": {"POSITION": 0}, "targets": []}]}]))
w("bad_sparse.gltf", doc(meshes=[{"primitives": [{"attributes": {"POSITION": 0}}]}],
                          accessors=[{"bufferView": 0, "componentType": 5126, "count": 1,
                                      "type": "VEC3", "sparse": {"count": 0}}]))
w("bad_multimesh.gltf", doc(meshes=[{"primitives": [{"attributes": {"POSITION": 0}}]},
                                     {"primitives": [{"attributes": {"POSITION": 0}}]}]))
w("bad_mode.gltf", doc(meshes=[{"primitives": [{"mode": 1, "attributes": {"POSITION": 0}}]}]))
w("bad_uv1.gltf", doc(meshes=[{"primitives": [{"attributes": {"POSITION": 0, "TEXCOORD_1": 0}}]}]))
w("bad_extreq.gltf", '{"asset": {"version": "2.0", "extensionsRequired": ["KHR_draco_mesh_compression"]}, "meshes": []}')
w("bad_bytelen.gltf", doc(buffers=[{"byteLength": 9999, "uri": "data:application/octet-stream;base64,AAAAAAAAAAAAAAAA"}],
                          meshes=[{"primitives": [{"attributes": {"POSITION": 0}}]}]))
w("bad_missingbin.gltf", doc(buffers=[{"byteLength": 12, "uri": "nope.bin"}],
                             meshes=[{"primitives": [{"attributes": {"POSITION": 0}}]}]))
# a GLB with a flipped magic
with open(os.path.join(fix, "lattice.glb"), "rb") as f:
    glb = bytearray(f.read())
glb[0:4] = b"glTX"
with open(os.path.join(tmp, "bad_magic.glb"), "wb") as f:
    f.write(glb)
# a GLB truncated mid-BIN
with open(os.path.join(fix, "lattice.glb"), "rb") as f:
    glb = f.read()
with open(os.path.join(tmp, "bad_truncbin.glb"), "wb") as f:
    f.write(glb[:-4])
PYBAD
}
FIX="$FIX" mk_bad

run_bad() { # run_bad <fixture> <needle> <name>
  local fixture="$1" needle="$2" name="$3"
  write_cart "$TMP/badcart.lila" "$fixture"
  rm -f "$TMP/badcart.libyte"
  "$LILAC" build "$TMP/badcart.lila" >"$TMP/bad.err" 2>&1
  local rc=$?
  if [ $rc -eq 0 ]; then
    echo "  MISS   $name — the build SUCCEEDED (no fire)"
    fail "corrupted $fixture built clean"
  fi
  fire "$name" "$needle" "$TMP/bad.err"
}

run_bad bad_truncjson.gltf  "json: unterminated object"           "truncated JSON"
run_bad bad_noasset.gltf    "no 'asset' member"                 "JSON that is not glTF"
run_bad bad_nopos.gltf      "POSITION accessor missing"          "primitive without POSITION"
run_bad bad_acc_oob.gltf    "accessor index 99 out of range"     "accessor index OOB"
# v47 opened the skinned door; the attribute-only fixture now fires the
# PAIR contract (a skinned primitive carries both) — the skinned door's
# own battery lives in scripts/v47_negtest.sh
run_bad bad_skin.gltf       "JOINTS_0 without WEIGHTS_0"        "skinned mesh (the pair contract)"
# v57 opened the morph door: the empty-targets fixture now fires the DOOR
# fire ("a morph door opens for real targets") — the v46-era "morph
# targets are not claimed" fire is gone; the full morph battery lives in
# scripts/v57_negtest.sh
run_bad bad_morph.gltf      "'targets' is empty"                 "empty morph targets (the v57 door fire)"
run_bad bad_sparse.gltf     "sparse accessors are not claimed"   "sparse accessor"
run_bad bad_multimesh.gltf  "meshes in one file"                 "multi-mesh file"
run_bad bad_mode.gltf       "draw mode 1"                        "non-triangle mode"
run_bad bad_uv1.gltf        "attribute 'TEXCOORD_1'"              "second UV set"
run_bad bad_extreq.gltf     "extensionsRequired"                 "KHR extension required"
run_bad bad_bytelen.gltf    "byteLength"                         "buffer byteLength lie"
run_bad bad_missingbin.gltf "cannot read"                        "missing external .bin"
run_bad bad_magic.glb       "bad magic"                          "GLB bad magic"
run_bad bad_truncbin.glb    "glb:"                               "GLB truncated"

echo "== FORGE-side fires (the FGM1 door's own wiring) =="
mkdir -p "$TMP/forgebad"
cp "$FIX"/lattice.* "$TMP/forgebad/"
cat > "$TMP/forgebad/assets.lilaforge" <<'EOF'
mesh Nope = nonexistent.obj
EOF
cp "$FIX/v46_mesh.lila" "$TMP/forgebad/"
( cd "$TMP/forgebad" && "$LILAC" forge v46_mesh.lila --assets assets.lilaforge \
    > forge.err 2>&1 )
fire "forge: missing OBJ" "No such file or directory" "$TMP/forgebad/forge.err"

cat > "$TMP/forgebad/assets.lilaforge" <<'EOF'
mesh Garbage = garbage.obj
EOF
printf 'not an obj at all\n' > "$TMP/forgebad/garbage.obj"
( cd "$TMP/forgebad" && "$LILAC" forge v46_mesh.lila --assets assets.lilaforge \
    > forge2.err 2>&1 )
fire "forge: garbage OBJ" "obj: no faces" "$TMP/forgebad/forge2.err"

cat > "$TMP/forgebad/assets.lilaforge" <<'EOF'
mesh BadG = skin_strip.glb
EOF
# v47 -> v61 -> v63: the VALID skinned file now LANDS through the FGM1
# door (v61 opened it: MESH#i + RIG1#i at one ordinal; the v61 pin-move
# moved v47's needle but missed THIS twin — v63 moved it, the same
# discipline). The row is now the positive landing gate: the forge
# builds GREEN and the rig lands by name.
cp "$ROOT/demo/forge_skin/skin_strip.glb" "$TMP/forgebad/"
( cd "$TMP/forgebad" && "$LILAC" forge v46_mesh.lila --assets assets.lilaforge \
    > forge3.err 2>&1 )
rg -qF -- "the rig landed" "$TMP/forgebad/forge3.err" \
  || fail "valid skin through the FGM1 door must LAND (the v61 door-opening; the retired static fire's moved pin)"
rg -qF -- "the FGM1 forge door imports STATIC meshes" "$TMP/forgebad/forge3.err" \
  && fail "the retired static-mesh fire must NOT fire on a landing skin"
pass "valid skin through the FGM1 door LANDS (the v61 door-opening — the moved pin)"
GREEN=$((GREEN + 1))

echo "== GREEN re-runs x2 (FIRE 0 over 0) =="
for round in 1 2; do
  for door in obj gltf glb; do
    "$LILAC" build "$TMP/cart_$door.lila" >/dev/null 2>&1 \
      || fail "green re-run $round: $door cart failed"
  done
  H1=$(sha256sum "$TMP/cart_obj.libyte" | cut -d' ' -f1)
  H2=$(sha256sum "$TMP/cart_gltf.libyte" | cut -d' ' -f1)
  H3=$(sha256sum "$TMP/cart_glb.libyte" | cut -d' ' -f1)
  [ "$H1" = "$H2" ] && [ "$H2" = "$H3" ] \
    || fail "green re-run $round: carts diverged"
  ( cd "$TMP/forge" && "$LILAC" forge v46_mesh.lila --assets assets.lilaforge \
      >/dev/null 2>&1 ) || fail "green re-run $round: forge failed"
  pass "round $round: all gates green, hashes stable"
done

echo
echo "v46_negtest: FIRED $FIRED negative cases, $GREEN gates passed — ALL GREEN"
