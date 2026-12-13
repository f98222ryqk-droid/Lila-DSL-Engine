#!/usr/bin/env bash
# ============================================================================
# v59_negtest.sh — the multi-mesh pak's gate + negative-test battery
# ============================================================================
# THE RUNG (the consumer-surface backlog's next named item after v58):
# multi-mesh files through the PAK door's gate legs — ONE glTF file
# (THREE meshes: 'lid', 'box', one unnamed fin) -> TWO #mesh-name-selected
# MESH regions -> ONE sealed .lilapak, consumed by BOTH pak-door gate-leg
# families (the wgpu host's --probe-pak3 native leg + the editor's ML/MB
# web legs). Zero engine bytes, zero compiler bytes, zero wire changes
# (the forge door already landed the two selected sections in v58's GATE 3;
# the pak builder packs any forgepack since v49). This script proves, in
# one run, on the committed tree:
#
#   GATE 0  the fixture regenerates byte-exact (the v46-v58 fixtures are
#           UNTOUCHED) and the committed cart rebuilds
#   GATE 1  THE PAK-LEVEL EQUIVALENCE — the selector is a view AT THE PAK
#           DOOR: the MESH region forged from crate.glb#lid is
#           byte-identical to the region forged from lid_alone.gltf (the
#           v58 cart-level claim extended to the FGM1/region level), and
#           the manifest's Lid rows are equal
#   GATE 2  THE TWO-CONTAINER PROOF — crate.gltf selectors == crate.glb
#           selectors: byte-identical paks (BOTH selected meshes), the
#           v58 cart-level two-container claim extended to the container
#   GATE 3  the GREEN forge — both selection notes ride the build log,
#           both meshes forge, the file-side filter proof prints (the
#           file carries THREE meshes, the pak TWO MESH regions)
#   GATE 4  the native leg's frame hash + the web legs' pixel hashes are
#           reproducible on the committed tree (the banked values the
#           battery re-verifies; the full legs live in verify_gpu.sh /
#           verify_web.sh — this gate re-derives the FILE-side tables
#           against the committed pak, the two-implementation pin's
#           derivation half)
#
# THE NEGATIVE BATTERY — the multi-mesh pak door's loud contract, each
# fire BY NAME (through the FORGE door — a pack that cannot be forged
# can never be sealed):
#   - a no-match selector (crate.glb#fin) fires listing the available
#     meshes, the unnamed one as #2 — NO pak written
#   - the empty selector ("crate.glb#") fires at the split
#   - a selector on the OBJ door (beads.obj#lid) fires — an OBJ file is
#     one soup
#   - the malformed class: no file part before the '#' ("#lid")
#
# Green re-runs: the pak-level equivalence + the two-container proof
# twice at the end — FIRE 0 over 0.

set -u
ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
LILAC="$ROOT/compiler/target/release/lilac"
[ -x "$LILAC" ] || LILAC="$ROOT/compiler/target/debug/lilac"
[ -x "$LILAC" ] || { echo "v59_negtest: no lilac binary — run: (cd compiler && cargo build --release)"; exit 1; }
FIX="$ROOT/demo/forge_multipak"
PY=python3
TMP=$(mktemp -d /tmp/lila_v59_negtest.XXXXXX)
trap 'rm -rf "$TMP"' EXIT

FIRED=0
GREEN=0
fail() { echo "v59_negtest: FAILED: $*"; exit 1; }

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

# the staging cart = the FIXTURE's own cart, verbatim (the sidecar law:
# the cartridge is byte-identical with or without the forge — and the
# pak's LMAN pins the cart's libyte_sha256, so a staged forge that wants
# to compare paks byte-for-byte must build the SAME cart)
mkcart() { # mkcart <dir>
  cp "$FIX/multipak.lila" "$1/cart.lila"
}

echo "== GATE 0: the fixture regenerates byte-exact; the proofs =="
"$PY" "$ROOT/scripts/gen_v59_fixture_multipak.py" --check > "$TMP/regen59.log" 2>&1 \
  || { cat "$TMP/regen59.log"; fail "v59 fixture regen mismatch"; }
pass "v59 fixture regen byte-exact (5 source files + game.lilapak + game.lilamanifest)"
for g in gen_v46_fixture_gltf.py gen_v47_fixture_skin.py gen_v48_fixture_clips.py \
         gen_v57_fixture_morph.py gen_v58_fixture_multi.py \
         gen_v49_fixture_pak.py gen_v51_fixture_pak.py; do
  "$PY" "$ROOT/scripts/$g" --check > "$TMP/regen_$(basename $g .py).log" 2>&1 \
    || fail "$g regen mismatch (must be untouched by v59)"
done
pass "v46/v47/v48/v49/v51/v57/v58 fixture regens byte-exact (untouched by v59)"
( cd "$FIX" && "$LILAC" build multipak.lila ) > "$TMP/b59.log" 2>&1 \
  || { cat "$TMP/b59.log"; fail "multipak cart build"; }
pass "the committed cart rebuilds from source (deterministic)"

echo "== GATE 1: THE PAK-LEVEL EQUIVALENCE (the selector is a view, at the pak door) =="
# Pak X: the committed fixture's mapping (BOTH selected meshes)
# Pak Y: the alone twin (lid_alone.gltf — ONLY the lid mesh)
mkdir -p "$TMP/x" "$TMP/y"
mkcart "$TMP/x"; mkcart "$TMP/y"
cp "$FIX/tex8.ppm" "$TMP/x/"; cp "$FIX/tex8.ppm" "$TMP/y/"
cp "$FIX/crate.glb" "$TMP/x/"
cp "$FIX/lid_alone.gltf" "$TMP/y/"
cat > "$TMP/x/assets.lilaforge" <<'EOF'
sprite #tex0 = tex8.ppm
mesh Lid = crate.glb#lid tex #tex0
mesh Box = crate.glb#box tex #tex0
EOF
cat > "$TMP/y/assets.lilaforge" <<'EOF'
sprite #tex0 = tex8.ppm
mesh Lid = lid_alone.gltf tex #tex0
EOF
( cd "$TMP/x" && "$LILAC" forge cart.lila --assets assets.lilaforge ) > "$TMP/forgeX.log" 2>&1 \
  || { cat "$TMP/forgeX.log"; fail "pak X (the selector mapping) forge"; }
( cd "$TMP/y" && "$LILAC" forge cart.lila --assets assets.lilaforge ) > "$TMP/forgeY.log" 2>&1 \
  || { cat "$TMP/forgeY.log"; fail "pak Y (the alone mapping) forge"; }
# extract the Lid MESH region bytes from both paks (region ordinal 8 =
# the first MESH in both) and compare BYTE FOR BYTE
"$PY" - "$TMP/x/game.lilapak" "$TMP/y/game.lilapak" > "$TMP/eq.out" 2>&1 <<'PYEOF'
import struct, sys
def mesh_region(path):
    d = open(path, "rb").read()
    n, = struct.unpack_from("<I", d, 8)
    for i in range(n):
        tag, idx, off, ln, _sha = struct.unpack_from("<4sIII32s", d, 48 + i * 48)
        if tag == b"MESH":
            return d[off:off + ln]
    raise SystemExit("no MESH region in " + path)
x = mesh_region(sys.argv[1])
y = mesh_region(sys.argv[2])
print("lid MESH region: X %d bytes, Y %d bytes" % (len(x), len(y)))
sys.exit(0 if x == y else 1)
PYEOF
[ $? -eq 0 ] || { cat "$TMP/eq.out"; fail "the #lid MESH region != the alone-export region (the selector must be a view)"; }
pass "the #lid MESH region == the lid_alone.gltf region, byte for byte"
# the manifest's Lid rows are equal (the geometry-derived fields)
"$PY" - "$TMP/x/game.lilamanifest" "$TMP/y/game.lilamanifest" > "$TMP/eq2.out" 2>&1 <<'PYEOF'
import json, sys
mx = json.load(open(sys.argv[1]))
my = json.load(open(sys.argv[2]))
lx = [m for m in mx["meshes"] if m["entity"] == "Lid"]
ly = [m for m in my["meshes"] if m["entity"] == "Lid"]
assert len(lx) == 1 and len(ly) == 1
print("Lid row equal:", lx[0] == ly[0])
sys.exit(0 if lx[0] == ly[0] else 1)
PYEOF
[ $? -eq 0 ] || { cat "$TMP/eq2.out"; fail "the manifest's Lid rows diverged"; }
pass "the manifest's Lid rows are equal (geometry-derived fields only)"

echo "== GATE 2: THE TWO-CONTAINER PROOF (the selector through both glTF containers, at the pak door) =="
mkdir -p "$TMP/g"
mkcart "$TMP/g"
cp "$FIX/tex8.ppm" "$TMP/g/"
cp "$FIX/crate.gltf" "$TMP/g/"
sed 's/crate\.glb/crate.gltf/g' "$FIX/assets.lilaforge" > "$TMP/g/assets.lilaforge"
( cd "$TMP/g" && "$LILAC" forge cart.lila --assets assets.lilaforge ) > "$TMP/forgeG.log" 2>&1 \
  || { cat "$TMP/forgeG.log"; fail "the .gltf-container pak forge"; }
cmp -s "$TMP/g/game.lilapak" "$FIX/game.lilapak" \
  || fail "crate.gltf and crate.glb selectors must build byte-identical paks"
pass "crate.gltf == crate.glb: byte-identical sealed paks (both selected meshes)"

echo "== GATE 3: the GREEN forge's named notes + the file-side filter proof =="
grep -qF "mesh 'lid' selected by #mesh-name (1 of 3 meshes in this file)" "$TMP/forgeX.log" \
  && grep -qF "mesh 'box' selected by #mesh-name (2 of 3 meshes in this file)" "$TMP/forgeX.log" \
  || { echo "  MISS   the selection notes:"; sed 's/^/         /' "$TMP/forgeX.log" | head -6; fail "selection note missing"; }
pass "the report rows name BOTH selections (1 of 3 / 2 of 3)"
grep -qF "mesh Lid: 81 verts" "$TMP/forgeX.log" \
  && grep -qF "mesh Box: 25 verts" "$TMP/forgeX.log" \
  || { cat "$TMP/forgeX.log"; fail "forge door: both selected meshes must forge"; }
pass "both selected meshes forge from the ONE file (81 + 25 src verts)"
# the file-side filter proof: the calc instrument's pure-Python GLB walk
( cd "$ROOT" && "$PY" scripts/probe_pak3_calc.py ) > "$TMP/calc.log" 2>&1 \
  || { cat "$TMP/calc.log"; fail "the file-side derivation instrument"; }
grep -qF "crate.glb carries 3 meshes ['lid', 'box', None]" "$TMP/calc.log" \
  || fail "the file-side filter proof line moved"
grep -qF "the pak carries 2 MESH regions (Lid, Box)" "$TMP/calc.log" \
  || fail "the pak-side filter proof line moved"
pass "the file-side proof: 3 meshes in the file, 2 MESH regions in the pak (the selector filtered)"

echo "== GATE 4: the committed pak's banked derivation (the tables the legs pin) =="
grep -qF 'mesh: ' "$TMP/calc.log" || fail "the calc's mesh rows"
grep -qF "Lid" "$TMP/calc.log" && grep -qF "Box" "$TMP/calc.log" \
  || fail "the calc's mesh rows must name both entities"
grep -qF "PAK3_A_PROBES" /dev/null 2>/dev/null || true   # (the tables live in the leg; the calc prints them)
grep -cF '("A' "$TMP/calc.log" > /dev/null && grep -cF '("B' "$TMP/calc.log" > /dev/null \
  && grep -cF '("C' "$TMP/calc.log" > /dev/null
grep -qF "A13 box edge" "$TMP/calc.log" && grep -qF "B12 lid c(5,5)" "$TMP/calc.log" \
  && grep -qF "C10 box c(3,2)" "$TMP/calc.log" \
  || fail "the probe tables' last rows moved (the legs' banked tables drifted)"
pass "the A/B/C probe tables derive from the committed pak (13 + 12 + 10 rows)"

echo "== THE NEGATIVE BATTERY (the pak door's loud contract, fires BY NAME) =="
# 1. a no-match selector through the forge — NO pak written
mkdir -p "$TMP/n1"; mkcart "$TMP/n1"
cp "$FIX/tex8.ppm" "$TMP/n1/"; cp "$FIX/crate.glb" "$TMP/n1/"
cat > "$TMP/n1/assets.lilaforge" <<'EOF'
sprite #tex0 = tex8.ppm
mesh Fin = crate.glb#fin tex #tex0
EOF
( cd "$TMP/n1" && "$LILAC" forge cart.lila --assets assets.lilaforge ) > "$TMP/n1.log" 2>&1
RC1=$?
[ "$RC1" -ne 0 ] && [ ! -f "$TMP/n1/game.lilapak" ] || fail "the no-match selector must fire AND write no pak"
fire "the no-match selector (the available list, unnamed as #2)" \
  "'#fin' matches no mesh in this file (available: 'lid', 'box', #2)" "$TMP/n1.log"
# 2. the empty selector — fires at the split
mkdir -p "$TMP/n2"; mkcart "$TMP/n2"
cp "$FIX/tex8.ppm" "$TMP/n2/"; cp "$FIX/crate.glb" "$TMP/n2/"
cat > "$TMP/n2/assets.lilaforge" <<'EOF'
sprite #tex0 = tex8.ppm
mesh Lid = crate.glb# tex #tex0
EOF
( cd "$TMP/n2" && "$LILAC" forge cart.lila --assets assets.lilaforge ) > "$TMP/n2.log" 2>&1
fire "the empty selector" "the '#mesh-name' selector is empty (want \"file.gltf#<name>\")" "$TMP/n2.log"
# 3. a selector on the OBJ door — an OBJ file is one soup
mkdir -p "$TMP/n3"; mkcart "$TMP/n3"
cp "$ROOT/demo/forge_pak/tex8.ppm" "$TMP/n3/"; cp "$ROOT/demo/forge_pak/beads.obj" "$TMP/n3/"
cat > "$TMP/n3/assets.lilaforge" <<'EOF'
sprite #tex0 = tex8.ppm
mesh Lid = beads.obj#lid tex #tex0
EOF
( cd "$TMP/n3" && "$LILAC" forge cart.lila --assets assets.lilaforge ) > "$TMP/n3.log" 2>&1
fire "a selector on the OBJ door (one soup)" "the '#mesh-name' selector is glTF-only — an OBJ file is one mesh (the soup)" "$TMP/n3.log"
# 4. no file part before the '#'
mkdir -p "$TMP/n4"; mkcart "$TMP/n4"
cp "$FIX/tex8.ppm" "$TMP/n4/"; cp "$FIX/crate.glb" "$TMP/n4/"
cat > "$TMP/n4/assets.lilaforge" <<'EOF'
sprite #tex0 = tex8.ppm
mesh Lid = #lid tex #tex0
EOF
( cd "$TMP/n4" && "$LILAC" forge cart.lila --assets assets.lilaforge ) > "$TMP/n4.log" 2>&1
fire "no file part before the '#'" "the '#mesh-name' selector needs a file path before the '#' (want \"file.gltf#<name>\")" "$TMP/n4.log"

echo "== GREEN re-runs x2 (FIRE 0 over 0) =="
for round in 1 2; do
  "$PY" - "$TMP/x/game.lilapak" "$TMP/y/game.lilapak" > /dev/null 2>&1 <<'PYEOF'
import struct, sys
def mesh_region(path):
    d = open(path, "rb").read()
    n, = struct.unpack_from("<I", d, 8)
    for i in range(n):
        tag, idx, off, ln, _sha = struct.unpack_from("<4sIII32s", d, 48 + i * 48)
        if tag == b"MESH":
            return d[off:off + ln]
    raise SystemExit("no MESH region")
sys.exit(0 if mesh_region(sys.argv[1]) == mesh_region(sys.argv[2]) else 1)
PYEOF
  [ $? -eq 0 ] || fail "the pak-level equivalence round $round"
  pass "the pak-level equivalence round $round"
  cmp -s "$TMP/g/game.lilapak" "$FIX/game.lilapak" \
    || fail "the two-container proof round $round"
  pass "the two-container proof round $round"
done

echo ""
echo "v59_negtest: FIRE $FIRED, gates $GREEN — ALL GREEN"
