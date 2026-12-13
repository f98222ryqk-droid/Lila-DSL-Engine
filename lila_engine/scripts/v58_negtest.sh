#!/usr/bin/env bash
# ============================================================================
# v58_negtest.sh — the #mesh-name selector's gate + negative-test battery
# ============================================================================
# THE RUNG (the consumer-surface backlog's next named item after v57): a
# declared mesh path may carry a `#<name>` fragment — `mesh wing from
# "ship.glb#wing"` (the glTF URI-fragment convention riding the path
# string; zero new syntax tokens) — selecting ONE mesh from a multi-mesh
# file by its exact `name` member. The selection is a VIEW: the picked
# mesh decodes through the identical per-mesh path, so `ship.gltf#wing`
# bakes the byte-identical cart to the same mesh exported alone. Zero
# engine bytes, zero host bytes, zero wire changes. This script proves,
# in one run, on the committed tree:
#
#   GATE 0  the fixture regenerates byte-exact (the v46-v57 fixtures are
#           UNTOUCHED) and the committed cart rebuilds; TWO-CONTAINER
#           (.gltf == .glb carts, the selector exercised through both
#           containers) + THE EQUIVALENCE (the selector is a view:
#           `#wing` from the 3-mesh file == the mesh exported alone)
#   GATE 1  the DIFFERENTIAL — multi_sel joins the run_diff corpus:
#           600 frames, interpreter == C AOT == LLVM AOT
#   GATE 2  the GREEN build's named notes (each selection rides the report
#           row FIRST — the headline when a file carries several meshes)
#   GATE 3  the FORGE door positive — TWO MESH sections forged from the
#           ONE multi-mesh file (the v52-noted "two meshes viewable but
#           untested" class, closed on a single-file source)
#
# THE NEGATIVE BATTERY — the selector's loud contract, each fire BY NAME
# (crafted .gltf payloads through the synth door, the v48 discipline):
#   - a multi-mesh file with NO selector (the v46 law stands; the message
#     now points at the LANDED selector instead of "wait for")
#   - a selector matching no mesh (the available list, unnamed as #N)
#   - a selector matching TWO same-named meshes (glTF names are not
#     unique — never first-wins)
#   - the empty selector ("file.gltf#")
#   - a second '#' in the selector ("file.gltf#a#b")
#   - no file part before the '#' ("#wing")
#   - a selector on the OBJ door (an OBJ file is one soup — glTF-only)
#   - a wrong selector on a SINGLE-mesh file (no-match, not a pass)
#   - the forge door's no-match + OBJ-selector fires
#
# Green re-runs: the differential + the equivalence proof twice at the
# end — FIRE 0 over 0.

set -u
ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
LILAC="$ROOT/compiler/target/release/lilac"
[ -x "$LILAC" ] || LILAC="$ROOT/compiler/target/debug/lilac"
[ -x "$LILAC" ] || { echo "v58_negtest: no lilac binary — run: (cd compiler && cargo build --release)"; exit 1; }
FIX="$ROOT/demo/forge_multi"
PY=python3
TMP=$(mktemp -d /tmp/lila_v58_negtest.XXXXXX)
trap 'rm -rf "$TMP"' EXIT

FIRED=0
GREEN=0
fail() { echo "v58_negtest: FAILED: $*"; exit 1; }

fire() { # fire <name> <needle> <stderr-file> — a lie's named error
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

echo "== GATE 0: the fixture regenerates byte-exact; the proofs =="
"$PY" "$ROOT/scripts/gen_v58_fixture_multi.py" --check > "$TMP/regen58.log" 2>&1 \
  || { cat "$TMP/regen58.log"; fail "v58 fixture regen mismatch"; }
pass "v58 fixture regen byte-exact (4 files)"
for g in gen_v46_fixture_gltf.py gen_v47_fixture_skin.py gen_v48_fixture_clips.py gen_v57_fixture_morph.py; do
  "$PY" "$ROOT/scripts/$g" --check > "$TMP/regen_$(basename $g .py).log" 2>&1 \
    || fail "$g regen mismatch (must be untouched by v58)"
done
pass "v46/v47/v48/v57 fixture regens byte-exact (untouched by v58)"
( cd "$FIX" && "$LILAC" build multi_sel.lila ) > "$TMP/b58.log" 2>&1 \
  || { cat "$TMP/b58.log"; fail "multi_sel cart build"; }
pass "the committed cart rebuilds from source (deterministic)"
# the two-container proof: the .gltf variant builds BYTE-IDENTICAL
sed 's/ship\.glb/ship.gltf/g' "$FIX/multi_sel.lila" > "$FIX/_gltf_variant.lila"
( cd "$FIX" && "$LILAC" build _gltf_variant.lila -o "$TMP/gltf_variant.libyte" ) \
  > "$TMP/bg.log" 2>&1 || { cat "$TMP/bg.log"; rm -f "$FIX/_gltf_variant.lila"; fail "gltf-variant build"; }
rm -f "$FIX/_gltf_variant.lila"
cmp -s "$FIX/multi_sel.libyte" "$TMP/gltf_variant.libyte" \
  || fail ".gltf and .glb containers must build byte-identical carts (the selector through both doors)"
pass ".gltf == .glb byte-identical carts (the selector exercised both containers)"
# THE EQUIVALENCE: the selector is a view — #wing == the mesh exported alone
cat > "$FIX/_w.lila" <<'EOF'
game { title: "M"  width: 64  height: 64 }
mesh w from "ship.glb#wing" scale 256.0;
fn init() { }
fn update() { }
EOF
cat > "$FIX/_a.lila" <<'EOF'
game { title: "M"  width: 64  height: 64 }
mesh w from "wing_alone.gltf" scale 256.0;
fn init() { }
fn update() { }
EOF
cat > "$FIX/_w2.lila" <<'EOF'
game { title: "M"  width: 64  height: 64 }
mesh w from "ship.gltf#wing" scale 256.0;
fn init() { }
fn update() { }
EOF
( cd "$FIX" && "$LILAC" build _w.lila -o "$TMP/_w.libyte" ) > /dev/null 2>&1 || fail "equivalence: #wing build"
( cd "$FIX" && "$LILAC" build _a.lila -o "$TMP/_a.libyte" ) > /dev/null 2>&1 || fail "equivalence: alone build"
( cd "$FIX" && "$LILAC" build _w2.lila -o "$TMP/_w2.libyte" ) > /dev/null 2>&1 || fail "equivalence: .gltf#wing build"
rm -f "$FIX/_w.lila" "$FIX/_a.lila" "$FIX/_w2.lila"
cmp -s "$TMP/_w.libyte" "$TMP/_a.libyte" \
  || fail "the selector must be a view: #wing-from-multi != wing-alone"
cmp -s "$TMP/_w.libyte" "$TMP/_w2.libyte" \
  || fail "the container matrix must close: .glb#wing != .gltf#wing"
pass "the selector is a VIEW: #wing-from-multi == wing-alone == .gltf#wing"

echo "== GATE 1: the differential (600 frames x3 tiers) =="
( cd "$ROOT" && bash scripts/run_diff.sh demo/forge_multi/multi_sel.lila 600 ) \
  > "$TMP/diff.log" 2>&1 \
  || { tail -5 "$TMP/diff.log"; fail "run_diff on the multi_sel cart"; }
pass "multi_sel: interpreter == C AOT == LLVM AOT (600 frames)"

echo "== GATE 2: the GREEN build with the named notes =="
grep -qF "'wing' selected by #mesh-name (1 of 3 meshes in this file)" "$TMP/b58.log" \
  && grep -qF "'hull' selected by #mesh-name (2 of 3 meshes in this file)" "$TMP/b58.log" \
  && grep -qF "'wing' <- ship.glb#wing" "$TMP/b58.log"
[ $? -eq 0 ] || { echo "  MISS   the selection notes:"; sed 's/^/         /' "$TMP/b58.log" | head -6; fail "selection note missing"; }
pass "the report rows name the selections and keep the declared path"

echo "== GATE 3: the FORGE door — two MESH sections from ONE file =="
mkdir -p "$TMP/forge58"
cp "$FIX/ship.glb" "$TMP/forge58/"
cat > "$TMP/forge58/assets.lilaforge" <<'EOF'
mesh Wing = ship.glb#wing
mesh Hull = ship.glb#hull
EOF
cat > "$TMP/forge58/forged.lila" <<'EOF'
game { title: "F"  width: 64  height: 64 }
fn init() { }
fn update() { }
EOF
( cd "$TMP/forge58" && "$LILAC" forge forged.lila --assets assets.lilaforge \
    > forge.log 2>&1 ) || { cat "$TMP/forge58/forge.log"; fail "forge door positive"; }
grep -qF "mesh Wing: 4 verts" "$TMP/forge58/forge.log" \
  && grep -qF "mesh Hull: 4 verts" "$TMP/forge58/forge.log" \
  || { cat "$TMP/forge58/forge.log"; fail "forge door: both selected meshes must forge"; }
grep -qF "'wing' selected by #mesh-name (1 of 3 meshes in this file)" "$TMP/forge58/forge.log" \
  && grep -qF "'hull' selected by #mesh-name (2 of 3 meshes in this file)" "$TMP/forge58/forge.log" \
  || fail "forge door: the selection notes must ride the build log"
pass "the forge door lands BOTH selected meshes from the one file"

echo "== THE NEGATIVE BATTERY (the synth door, fires BY NAME) =="
# the base doc: THREE meshes sharing one valid primitive block — 'A',
# 'B', and one UNNAMED (the #N display class)
mk_multi() { # mk_multi <variant> — writes $TMP/<variant>.gltf
  "$PY" - "$TMP" "$1" << 'PYEOF'
import base64, json, struct, sys

tmp, variant = sys.argv[1], sys.argv[2]
verts = [(0, 0, 0), (1, 0, 0), (0, 1, 0)]
blob = b"".join(struct.pack("<3f", *v) for v in verts)
blob += b"".join(struct.pack("<3f", 0, 0, 1) for _ in verts)
blob += struct.pack("<3H", 0, 1, 2)
doc = {
    "asset": {"version": "2.0", "generator": "v58_negtest"},
    "buffers": [{"byteLength": len(blob),
                 "uri": "data:application/octet-stream;base64,"
                        + base64.b64encode(blob).decode()}],
    "bufferViews": [
        {"buffer": 0, "byteOffset": 0, "byteLength": 36},
        {"buffer": 0, "byteOffset": 36, "byteLength": 36},
        {"buffer": 0, "byteOffset": 72, "byteLength": 6},
    ],
    "accessors": [
        {"bufferView": 0, "componentType": 5126, "count": 3, "type": "VEC3"},
        {"bufferView": 1, "componentType": 5126, "count": 3, "type": "VEC3"},
        {"bufferView": 2, "componentType": 5123, "count": 3, "type": "SCALAR"},
    ],
}
prim = {"mode": 4, "attributes": {"POSITION": 0, "NORMAL": 1}, "indices": 2}
if variant == "single":
    doc["meshes"] = [{"name": "Quad", "primitives": [prim]}]
elif variant == "dup":
    doc["meshes"] = [{"name": "Twin", "primitives": [dict(prim)]},
                     {"name": "Twin", "primitives": [dict(prim)]}]
else:  # the 3-mesh base: 'A', 'B', unnamed
    doc["meshes"] = [{"name": "A", "primitives": [dict(prim)]},
                     {"name": "B", "primitives": [dict(prim)]},
                     {"primitives": [dict(prim)]}]
open(tmp + "/" + variant + ".gltf", "w").write(
    json.dumps(doc, separators=(",", ":"), sort_keys=True))
PYEOF
}

write_cart() { # write_cart <file.lila> <mesh-path>
  cat > "$1" <<EOF
game { title: "M"  width: 64  height: 64 }
mesh rig from "$2";
fn init() { }
fn update() { }
EOF
}

for v in multi no_sel single dup; do
  mk_multi "$v"
done

# a tiny valid OBJ for the glTF-only fire
printf 'v 0 0 0\nv 1 0 0\nv 0 1 0\nf 1 2 3\n' > "$TMP/t.obj"

write_cart "$TMP/no_sel.lila"    "$TMP/multi.gltf"
write_cart "$TMP/nomatch.lila"   "$TMP/multi.gltf#C"
write_cart "$TMP/dup.lila"       "$TMP/dup.gltf#Twin"
write_cart "$TMP/empty_sel.lila" "$TMP/multi.gltf#"
write_cart "$TMP/double_sel.lila" "$TMP/multi.gltf#a#b"
write_cart "$TMP/nofile.lila"    "#wing"
write_cart "$TMP/obj_sel.lila"   "$TMP/t.obj#wing"
write_cart "$TMP/single_bad.lila" "$TMP/single.gltf#Nope"
for c in no_sel nomatch dup empty_sel double_sel nofile obj_sel single_bad; do
  ( cd "$TMP" && "$LILAC" build "$c.lila" ) > "$TMP/$c.err" 2>&1
done

fire "multi-mesh, no selector (the v46 law stands)" "meshes in one file ('A', 'B', #2)" "$TMP/no_sel.err"
fire "the fire points at the LANDED selector" "select one with the '#mesh-name' selector" "$TMP/no_sel.err"
fire "no match (unnamed lists as #N)" "'#C' matches no mesh in this file (available: 'A', 'B', #2)" "$TMP/nomatch.err"
fire "duplicate names (never first-wins)" "'#Twin' matches 2 meshes (indices 0, 1)" "$TMP/dup.err"
fire "the empty selector" "the '#mesh-name' selector is empty" "$TMP/empty_sel.err"
fire "one selector per path" "one '#mesh-name' selector per path" "$TMP/double_sel.err"
fire "no file part before the '#'" "needs a file path before the '#'" "$TMP/nofile.err"
fire "a selector on the OBJ door" "the '#mesh-name' selector is glTF-only" "$TMP/obj_sel.err"
fire "a wrong selector on a single-mesh file" "'#Nope' matches no mesh in this file (available: 'Quad')" "$TMP/single_bad.err"

echo "== THE FORGE DOOR FIRES =="
cat > "$TMP/assets.lilaforge" <<'EOF'
mesh W = multi.gltf#nope
EOF
cat > "$TMP/fg.lila" <<'EOF'
game { title: "F"  width: 64  height: 64 }
fn init() { }
fn update() { }
EOF
( cd "$TMP" && "$LILAC" forge fg.lila --assets assets.lilaforge ) > "$TMP/forgebad.err" 2>&1
fire "forge door no-match" "'#nope' matches no mesh in this file" "$TMP/forgebad.err"
cat > "$TMP/forgeobj.lilaforge" <<'EOF'
mesh W = t.obj#wing
EOF
( cd "$TMP" && "$LILAC" forge fg.lila --assets forgeobj.lilaforge ) > "$TMP/forgeobj.err" 2>&1
fire "forge door OBJ selector" "the '#mesh-name' selector is glTF-only" "$TMP/forgeobj.err"

echo "== GREEN re-runs x2 (FIRE 0 over 0) =="
for round in 1 2; do
  ( cd "$ROOT" && bash scripts/run_diff.sh demo/forge_multi/multi_sel.lila 600 ) \
    > "$TMP/diff$round.log" 2>&1 || fail "diff round $round"
  pass "differential round $round"
  cat > "$FIX/_w.lila" <<'EOF'
game { title: "M"  width: 64  height: 64 }
mesh w from "ship.glb#wing" scale 256.0;
fn init() { }
fn update() { }
EOF
  ( cd "$FIX" && "$LILAC" build _w.lila -o "$TMP/_wr$round.libyte" ) > /dev/null 2>&1 \
    || { rm -f "$FIX/_w.lila"; fail "equivalence round $round build"; }
  rm -f "$FIX/_w.lila"
  cmp -s "$TMP/_wr$round.libyte" "$TMP/_a.libyte" || fail "equivalence round $round"
  pass "the selector-is-a-view equivalence round $round"
done

echo ""
echo "v58_negtest: FIRE $FIRED, gates $GREEN — ALL GREEN"
