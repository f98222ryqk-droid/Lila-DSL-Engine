#!/usr/bin/env bash
# ============================================================================
# v61_negtest.sh — the skinned-FGM1 rung's negative battery + green gates
# ============================================================================
# THE RUNG (the consumer-surface backlog's head after v60): the FGM1 forge
# door OPENS to skins — a skinned glTF lands TWO sections in one forgepack
# (MESH#i, the standing bind-pose FGM1 contract, byte-identical + RIG1#i,
# the rig: parents-first slots, column-major IBMs, rest TRS, the
# per-vertex influence rows in packed order at 12 B/v), both sealed into
# the .lilapak where the runtime skips non-MESH regions (ZERO ENGINE
# BYTES — the raw region API serves the rig's bytes). Plus THE RUNG'S
# FIND: the v48 IBM permutation bug (a non-involution parents-first
# reorder landed each joint's IBM in the WRONG slot — the 2-swap
# involutions the historical tests used hid the direction; the fixture's
# deliberate 3-cycle caught it; both doors consume the one fixed array).
#
# GATES (green, each named):
#   GATE 0  the fixture regen byte-exact (v61 + every standing fixture
#           generator untouched: v46/v47/v48/v57/v58/v59/v60 — the v46
#           regen IS the inert-key law's end-to-end proof: the three-door
#           byte-identity re-forges static MESH sections byte-identical
#           through the extended weld key) + the cart rebuilds
#   GATE 1  the SDK PROBE (rig_probe.c against the committed
#           liblila_c.so: the region table, the cross-section law, the
#           chassis, the row<->vert pairing, the tamper refusal -8 BY
#           NAME) + the pure-Python THREE-WAY WALK (probe_rig_calc.py:
#           the source .glb re-derived vs the pak's own bytes, 84 checks)
#   GATE 2  the GREEN forge with the named rows (the report names the
#           rig; a skinned file's CLIPS drop with the note naming the
#           cartridge door — the materials doctrine)
#   GATE 3  THE WELD LAW end-to-end (a crafted seam file: two verts
#           sharing pos/normal/uv with DIFFERING influences stay split —
#           3 welded verts; the same-influence twin welds — 2)
#   GATE 4  the v47 pin-move re-run (the battery that carried the
#           retired fire now carries the landing gate: FIRE 8 / gates 9)
#
# THE NEGATIVE BATTERY: the OPENED door composes with every standing
# loud contract (the importer's skin fires ride the door; morphs still
# fire wholesale), each fire BY NAME:
#   - a skin + morph targets file (the v57 static contract, VERBATIM)
#   - unnormalized weights through the forge door
#   - a joint id beyond the skin's list through the forge door
#   - a skin index out of range through the forge door (THE v62 PIN-MOVE:
#     v61's "two skins in one file" wholesale fire retired with the
#     per-mesh skin resolution — the multi-skin class's own fire, the
#     range check, keeps biting; the landing pin lives in v62's battery)
#
# Green re-runs: GATE 1 twice at the end — FIRE 0 over 0.

set -u
ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
LILAC="$ROOT/compiler/target/release/lilac"
[ -x "$LILAC" ] || LILAC="$ROOT/compiler/debug/lilac"
[ -x "$LILAC" ] || { echo "v61_negtest: no lilac binary — run: (cd compiler && cargo build --release)"; exit 1; }
FIX="$ROOT/demo/forge_skinrig"
PY=python3
TMP=$(mktemp -d /tmp/lila_v61_negtest.XXXXXX)
trap 'rm -rf "$TMP"' EXIT

FIRED=0
GREEN=0
fail() { echo "v61_negtest: FAILED: $*"; exit 1; }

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

echo "== GATE 0: the fixture regenerates byte-exact; the cart rebuilds =="
"$PY" "$ROOT/scripts/gen_v61_fixture_skinrig.py" --check > "$TMP/regen61.log" 2>&1 \
  || { cat "$TMP/regen61.log"; fail "v61 fixture regen mismatch"; }
pass "v61 fixture regen byte-exact (incl. the TWO-CONTAINER proof: .gltf == .glb packs)"
for gen in gen_v46_fixture_gltf gen_v47_fixture_skin gen_v48_fixture_clips \
           gen_v57_fixture_morph gen_v58_fixture_multi gen_v59_fixture_multipak \
           gen_v60_fixture_morphclip; do
  "$PY" "$ROOT/scripts/$gen.py" --check > "$TMP/regen_${gen}.log" 2>&1 \
    || { cat "$TMP/regen_${gen}.log"; fail "$gen regen mismatch (must be untouched by v61)"; }
done
pass "every standing fixture regen byte-exact (v46's three-door byte-identity re-proves the INERT-KEY LAW: static MESH sections forge unchanged through the extended weld key)"
( cd "$FIX" && "$LILAC" build rigskin.lila ) > "$TMP/b61.log" 2>&1 \
  || { cat "$TMP/b61.log"; fail "rigskin cart build"; }
pass "the committed cart rebuilds from source (deterministic)"

echo "== GATE 1: the SDK probe + the pure-Python three-way walk =="
cc -O2 -o "$TMP/rig_probe" "$ROOT/scripts/rig_probe.c" -ldl \
  || fail "rig probe compile"
( cd "$ROOT" && "$TMP/rig_probe" . demo/forge_skinrig/game.lilapak ) \
  > "$TMP/probe.log" 2>&1 || { cat "$TMP/probe.log"; fail "rig SDK probe"; }
pass "the SDK probe ALL GREEN ($(grep -c 'ok:' "$TMP/probe.log") checks — the raw region API serves the rig, the tamper refuses -8 BY NAME)"
"$PY" "$ROOT/scripts/probe_rig_calc.py" > "$TMP/walk.log" 2>&1 \
  || { cat "$TMP/walk.log"; fail "the Python three-way walk"; }
grep -q "probe_rig_calc: 84 checks, 0 failures" "$TMP/walk.log" \
  || { cat "$TMP/walk.log"; fail "the walk must carry its 84 checks"; }
pass "the Python three-way walk ALL GREEN (84 checks — the source .glb re-derived vs the pak's own bytes)"

echo "== GATE 2: the green forge with the named rows =="
mkdir -p "$TMP/forge_out"
( cd "$FIX" && "$LILAC" forge rigskin.lila --assets assets.lilaforge -o "$TMP/forge_out" ) \
  > "$TMP/forge.log" 2>&1 || { cat "$TMP/forge.log"; fail "the green forge run"; }
grep -q "rig: 3 joints (RIG1 396B: 300B chassis + 96B jw @ 12B/v, 8 welded rows; clips ride the cartridge path)" \
  "$TMP/forge.log" || fail "the report row must name the rig exactly"
pass "the report row names the rig (3 joints, the chassis/jw split, the clips law)"
cmp -s "$TMP/forge_out/game.lilapak" "$FIX/game.lilapak" \
  || fail "the re-forge must be byte-identical to the committed pack"
pass "the re-forge is byte-identical (deterministic, zero drift)"
# the CLIP DROP NOTE: a crafted skinned+clip file through the forge door
mkdir -p "$TMP/clipnote"
"$PY" - "$TMP/clipnote/rigclip.gltf" <<'PYEOF'
import base64, json, struct, sys
# 3 verts, 2 joints (both roots, identity remap), one clip on node 0
payload = b"".join(struct.pack("<3f", *v) for v in [(0,0,0),(2,0,0),(0,2,0)])
payload += bytes([0,0,0,0, 0,0,0,0, 0,1,0,0])                      # JOINTS_0
payload += b"".join(struct.pack("<4f", *w) for w in
                    [(1,0,0,0),(1,0,0,0),(0.5,0.5,0,0)])            # WEIGHTS_0
payload += b"".join(struct.pack("<16f", *([1,0,0,0,0,1,0,0,0,0,1,0,0,0,0,1])) for _ in range(2))  # IBM x2
payload += struct.pack("<f", 0.0) + struct.pack("<3f", 0.0, 0.0, 0.0)  # key + tr out
doc = {
  "asset": {"version": "2.0"},
  "scene": 0, "scenes": [{"nodes": [0, 1]}],
  "nodes": [{"name": "j0"}, {"name": "j1", "mesh": 0}],
  "skins": [{"joints": [0, 1], "skeleton": 0, "inverseBindMatrices": 3}],
  "animations": [{"name": "nod", "channels": [{"sampler": 0, "target": {"node": 0, "path": "translation"}}],
                  "samplers": [{"input": 4, "output": 5}]}],
  "buffers": [{"byteLength": len(payload),
               "uri": "data:application/octet-stream;base64," + base64.b64encode(payload).decode()}],
  "bufferViews": [{"buffer": 0, "byteOffset": 0, "byteLength": 36},
                  {"buffer": 0, "byteOffset": 36, "byteLength": 12},
                  {"buffer": 0, "byteOffset": 48, "byteLength": 48},
                  {"buffer": 0, "byteOffset": 96, "byteLength": 128},
                  {"buffer": 0, "byteOffset": 224, "byteLength": 4},
                  {"buffer": 0, "byteOffset": 228, "byteLength": 12}],
  "accessors": [{"bufferView": 0, "componentType": 5126, "count": 3, "type": "VEC3"},
                {"bufferView": 1, "componentType": 5121, "count": 3, "type": "VEC4"},
                {"bufferView": 2, "componentType": 5126, "count": 3, "type": "VEC4"},
                {"bufferView": 3, "componentType": 5126, "count": 2, "type": "MAT4"},
                {"bufferView": 4, "componentType": 5126, "count": 1, "type": "SCALAR"},
                {"bufferView": 5, "componentType": 5126, "count": 1, "type": "VEC3"}],
  "meshes": [{"skin": 0, "primitives": [{"mode": 4,
              "attributes": {"POSITION": 0, "JOINTS_0": 1, "WEIGHTS_0": 2}}]}],
}
open(sys.argv[1], "w").write(json.dumps(doc, separators=(",", ":")) + "\n")
PYEOF
cat > "$TMP/clipnote/assets.lilaforge" <<'EOF'
mesh Rig = rigclip.gltf
EOF
cat > "$TMP/clipnote/cart.lila" <<'EOF'
game { title: "C"  width: 64  height: 64 }
fn init() { }
fn update() { }
EOF
( cd "$TMP/clipnote" && "$LILAC" forge cart.lila --assets assets.lilaforge ) \
  > "$TMP/clipnote/forge.log" 2>&1
if [ $? -ne 0 ]; then
  fail "the skinned+clip file must forge green (the rig lands, the clip notes)"
fi
rg -qF "clip 'nod' drops at the FGM1 forge door — the rig lands, the clip consumer is the cartridge path" \
  "$TMP/clipnote/forge.log" \
  || fail "the clip drop note must ride the build log BY NAME"
rg -qF "rig: 2 joints (RIG1" "$TMP/clipnote/forge.log" \
  || fail "the rig row must still ride the report"
pass "the clip drop note names the clip and the cartridge door (the materials doctrine)"

echo "== GATE 3: THE WELD LAW end-to-end (the seam file vs its twin) =="
mkdir -p "$TMP/weld"
"$PY" - "$TMP/weld" <<'PYEOF'
import base64, json, struct, sys
# THREE verts: v0 and v1 share pos/normal/uv but carry DIFFERING joints
# (the seam); v2 is the third corner. built twice: once with the seam
# (v1 -> joint 1), once with the same influence everywhere (the twin).
def build(path, seam):
    payload = b"".join(struct.pack("<3f", *v) for v in [(0,0,0),(0,0,0),(2,2,0)])
    j = bytes([0,0,0,0, (1 if seam else 0),0,0,0, 0,0,0,0])
    payload += j
    payload += b"".join(struct.pack("<4f", *w) for w in
                        [(1,0,0,0),(1,0,0,0),(1,0,0,0)])
    payload += b"".join(struct.pack("<16f", *([1,0,0,0,0,1,0,0,0,0,1,0,0,0,0,1])) for _ in range(2))
    doc = {
      "asset": {"version": "2.0"},
      "scene": 0, "scenes": [{"nodes": [0, 1]}],
      "nodes": [{"name": "j0"}, {"name": "j1", "mesh": 0}],
      "skins": [{"joints": [0, 1], "skeleton": 0, "inverseBindMatrices": 3}],
      "buffers": [{"byteLength": len(payload),
                   "uri": "data:application/octet-stream;base64," + base64.b64encode(payload).decode()}],
      "bufferViews": [{"buffer": 0, "byteOffset": 0, "byteLength": 36},
                      {"buffer": 0, "byteOffset": 36, "byteLength": 12},
                      {"buffer": 0, "byteOffset": 48, "byteLength": 48},
                      {"buffer": 0, "byteOffset": 96, "byteLength": 128}],
      "accessors": [{"bufferView": 0, "componentType": 5126, "count": 3, "type": "VEC3"},
                    {"bufferView": 1, "componentType": 5121, "count": 3, "type": "VEC4"},
                    {"bufferView": 2, "componentType": 5126, "count": 3, "type": "VEC4"},
                    {"bufferView": 3, "componentType": 5126, "count": 2, "type": "MAT4"}],
      "meshes": [{"skin": 0, "primitives": [{"mode": 4,
                  "attributes": {"POSITION": 0, "JOINTS_0": 1, "WEIGHTS_0": 2}}]}],
    }
    open(path, "w").write(json.dumps(doc, separators=(",", ":")) + "\n")
build(sys.argv[1] + "/seam.gltf", True)
build(sys.argv[1] + "/twin.gltf", False)
PYEOF
for v in seam twin; do
  cat > "$TMP/weld/assets_$v.lilaforge" <<EOF
mesh Rig = $v.gltf
EOF
  cat > "$TMP/weld/cart_$v.lila" <<'EOF'
game { title: "W"  width: 64  height: 64 }
fn init() { }
fn update() { }
EOF
  ( cd "$TMP/weld" && "$LILAC" forge cart_$v.lila --assets assets_$v.lilaforge ) \
    > "$TMP/weld/forge_$v.log" 2>&1 \
    || { cat "$TMP/weld/forge_$v.log"; fail "the $v file must forge green"; }
done
# re-forge each into its own dir (one output dir per variant)
mkdir -p "$TMP/weld/out_seam" "$TMP/weld/out_twin"
( cd "$TMP/weld" && "$LILAC" forge cart_seam.lila --assets assets_seam.lilaforge -o out_seam ) \
  > "$TMP/weld/forge_seam2.log" 2>&1 || fail "seam re-forge"
( cd "$TMP/weld" && "$LILAC" forge cart_twin.lila --assets assets_twin.lilaforge -o out_twin ) \
  > "$TMP/weld/forge_twin2.log" 2>&1 || fail "twin re-forge"
"$PY" - "$TMP/weld/out_seam/game.forgepack" "$TMP/weld/out_twin/game.forgepack" <<'PYEOF' || fail "the weld law must pin the split vs the weld"
import struct, sys
def mesh_nv(path):
    b = open(path, "rb").read()
    n = struct.unpack("<I", b[4:8])[0]
    off = 8 + n * 12
    for i in range(n):
        e = 8 + i * 12
        tag, ln = b[e:e+4], struct.unpack("<I", b[e+8:e+12])[0]
        if tag == b"MESH":
            assert b[off:off+4] == b"FGM1"
            return struct.unpack("<I", b[off+4:off+8])[0]
        off += ln
    raise AssertionError("no MESH section")
seam_nv = mesh_nv(sys.argv[1])
twin_nv = mesh_nv(sys.argv[2])
assert seam_nv == 3, ("the differing influence must NOT weld", seam_nv)
assert twin_nv == 2, ("the same-influence pair must weld (the pre-v61 class)", twin_nv)
PYEOF
pass "THE WELD LAW: the seam pair stays split (3 welded) while the same-influence twin welds (2)"

echo "== GATE 4: the v47 pin-move re-run =="
bash "$ROOT/scripts/v47_negtest.sh" > "$TMP/v47.log" 2>&1 \
  || { tail -5 "$TMP/v47.log"; fail "v47_negtest must stay green on the moved pin"; }
grep -q "v47_negtest: FIRE 8, gates 9 — ALL GREEN" "$TMP/v47.log" \
  || { tail -3 "$TMP/v47.log"; fail "v47_negtest must report FIRE 8 / gates 9"; }
pass "v47_negtest ALL GREEN on the moved pin (FIRE 8 / gates 9 — the retired fire is now the landing gate)"

# ----------------------------------------------------------------------------
echo "== THE NEGATIVE BATTERY: the opened door composes with the loud contract =="
mkdir -p "$TMP/neg"
mk_skin () { # mk_skin <variant> — writes $TMP/neg/<variant>.gltf
  "$PY" - "$TMP/neg/$1.gltf" "$1" <<'PYEOF'
import base64, json, struct, sys
variant = sys.argv[2]
payload = b"".join(struct.pack("<3f", *v) for v in [(0,0,0),(2,0,0),(0,2,0)])
if variant == "joob":
    payload += bytes([0,0,0,0, 0,0,0,0, 2,0,0,0])          # joint id 2 (OOB, 2 joints)
else:
    payload += bytes([0,0,0,0, 0,0,0,0, 0,1,0,0])
if variant == "unnormalized":
    payload += b"".join(struct.pack("<4f", *w) for w in
                        [(1,0,0,0),(1,0,0,0),(0.25,0.25,0,0)])   # sums to 0.5
else:
    payload += b"".join(struct.pack("<4f", *w) for w in
                        [(1,0,0,0),(1,0,0,0),(0.5,0.5,0,0)])
payload += b"".join(struct.pack("<16f", *([1,0,0,0,0,1,0,0,0,0,1,0,0,0,0,1])) for _ in range(2))
dlt_off = None
if variant == "morph":
    payload += b"".join(struct.pack("<3f", *v) for v in [(2,0,0),(2,0,0),(2,0,0)])
    dlt_off = len(payload) - 36
doc = {
  "asset": {"version": "2.0"},
  "scene": 0, "scenes": [{"nodes": [0, 1]}],
  "nodes": [{"name": "j0"}, {"name": "j1", "mesh": 0}],
  "skins": [{"joints": [0, 1], "skeleton": 0, "inverseBindMatrices": 3}],
  "buffers": [{"byteLength": len(payload),
               "uri": "data:application/octet-stream;base64," + base64.b64encode(payload).decode()}],
  "bufferViews": [{"buffer": 0, "byteOffset": 0, "byteLength": 36},
                  {"buffer": 0, "byteOffset": 36, "byteLength": 12},
                  {"buffer": 0, "byteOffset": 48, "byteLength": 48},
                  {"buffer": 0, "byteOffset": 96, "byteLength": 128}],
  "accessors": [{"bufferView": 0, "componentType": 5126, "count": 3, "type": "VEC3"},
                {"bufferView": 1, "componentType": 5121, "count": 3, "type": "VEC4"},
                {"bufferView": 2, "componentType": 5126, "count": 3, "type": "VEC4"},
                {"bufferView": 3, "componentType": 5126, "count": 2, "type": "MAT4"}],
  "meshes": [{"skin": 0, "primitives": [{"mode": 4,
              "attributes": {"POSITION": 0, "JOINTS_0": 1, "WEIGHTS_0": 2}}]}],
}
if variant == "morph":
    doc["bufferViews"].append({"buffer": 0, "byteOffset": dlt_off, "byteLength": 36})
    doc["accessors"].append({"bufferView": 4, "componentType": 5126, "count": 3, "type": "VEC3"})
    doc["meshes"][0]["weights"] = [0.5]
    doc["meshes"][0]["primitives"][0]["targets"] = [{"POSITION": 4}]
if variant == "twoskins":
    doc["skins"].append({"joints": [0], "inverseBindMatrices": 3})
    # v62 pin-move: the wholesale "2 skins in one file" fire retired
    # (the per-mesh skin law); this row now drives the RANGE check —
    # mesh.skin=2 over 2 skins
    doc["meshes"][0]["skin"] = 2
open(sys.argv[1], "w").write(json.dumps(doc, separators=(",", ":")) + "\n")
PYEOF
}

forge_bad () { # forge_bad <name> <needle> — forges $TMP/neg/<name>.gltf, expects the named fire
  local name="$1" needle="$2"
  mk_skin "$name"
  cat > "$TMP/neg/assets.lilaforge" <<EOF
mesh Rig = $name.gltf
EOF
  cat > "$TMP/neg/cart.lila" <<'EOF'
game { title: "N"  width: 64  height: 64 }
fn init() { }
fn update() { }
EOF
  ( cd "$TMP/neg" && "$LILAC" forge cart.lila --assets assets.lilaforge ) \
    > "$TMP/neg/forge.err" 2>&1
  fire "$name through the forge door" "$needle" "$TMP/neg/forge.err"
}

forge_bad morph         "the file carries morph targets — the FGM1 forge door imports STATIC meshes for the host importers; the morph door is the cartridge path"
forge_bad unnormalized  "sums to 0.5"
forge_bad joob          "JOINTS_0[2] slot 0 = 2 out of range (2 joints"
forge_bad twoskins      "index 2 out of range (2 skins)"

echo "== GREEN re-runs x2 (FIRE 0 over 0) =="
for round in 1 2; do
  ( cd "$ROOT" && "$TMP/rig_probe" . demo/forge_skinrig/game.lilapak ) \
    > "$TMP/probe$round.log" 2>&1 || fail "SDK probe round $round"
  pass "SDK probe round $round"
  "$PY" "$ROOT/scripts/probe_rig_calc.py" > "$TMP/walk$round.log" 2>&1 \
    || fail "walk round $round"
  pass "three-way walk round $round"
done

echo ""
echo "v61_negtest: FIRE $FIRED / GATES+GREEN $GREEN — ALL GREEN"
