#!/usr/bin/env bash
# ============================================================================
# v47_negtest.sh — the skinned door's gate + negative-test battery
# ============================================================================
# THE RUNG (P26.2's named follow-up — joints/weights gain a runtime
# consumer, and the consumer is the CARTRIDGE): this script proves, in one
# run, on the committed tree:
#
#   GATE 0  the committed fixture regenerates byte-exact
#           (gen_v47_fixture_skin.py --check: the .gltf, the .glb, the cart)
#   GATE 1  the RUNTIME CELL PROBE — the posed rig cells are HAND-DERIVABLE
#           through the whole chain (decode -> Q0.8-of-256 landing ->
#           fixed-integer joint cells -> IBM cell-for-cell -> the v12
#           pose ops -> the DSL blend): rigid j0 moves +64 cells/frame,
#           the 128/128 blend pair +32, the j1 control stays — at frames
#           1, 2, 5, against the committed liblila_c.so (zero engine
#           bytes, zero host bytes — scripts/skinblend_probe.c)
#   GATE 2  the DIFFERENTIAL — skin_blend joins the run_diff corpus:
#           600 frames, interpreter == C AOT == LLVM AOT (the rig ops are
#           native on every tier)
#
# THE NEGATIVE BATTERY: the skinned door's loud contract, each fire BY NAME:
#   synth-door lies (temp .gltf payloads driving minimal carts):
#     - inverseBindMatrices absent (glTF marks it optional; LILA needs it)
#     - more than 4 influences (JOINTS_1)
#     - unnormalized weights (sums to 0.5 — the spec's MUST, checked)
#     - a joint id beyond the skin's list
#     - JOINTS_0/WEIGHTS_0 without a mesh 'skin'
#     - a skin index out of range (THE v62 PIN MOVE: "two skins in one
#       file" retired with the per-mesh skin resolution; the range
#       check — the multi-skin class's own fire — keeps biting)
#     - WEIGHTS_0 at u8 width (f32 is the claimed width)
#   rig-contract fires (the committed fixture):
#     - `scale` on a skinned import (a unit change would explode the rig)
#
#   v61 PIN MOVE (the door-opening law): "a VALID skin reaching the FGM1
#   forge door" no longer fires — the door OPENS. The v47 needle retired
#   with the fire; the battery now carries the positive LANDING gate
#   (the pack builds green, MESH#0 + RIG1#0 ride it, the report row names
#   the rig). FIRE 8 since v61 (was 9).
#
# Green re-runs: GATE 1 + GATE 2 twice at the end — FIRE 0 over 0.

set -u
ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
# v48.1 hygiene: release-first lilac (same fix as v46_negtest — the debug-
# only path was an env-restore trap; needles are profile-independent).
LILAC="$ROOT/compiler/target/release/lilac"
[ -x "$LILAC" ] || LILAC="$ROOT/compiler/target/debug/lilac"
[ -x "$LILAC" ] || { echo "v47_negtest: no lilac binary — run: (cd compiler && cargo build --release)"; exit 1; }
FIX="$ROOT/demo/forge_skin"
PY=python3
TMP=$(mktemp -d /tmp/lila_v47_negtest.XXXXXX)
trap 'rm -rf "$TMP"' EXIT

FIRED=0
GREEN=0
fail() { echo "v47_negtest: FAILED: $*"; exit 1; }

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

# minimal cart for a given mesh path
write_cart() { # write_cart <file.lila> <mesh-path> [extra-scale]
  cat > "$1" <<EOF
game { title: "M"  width: 64  height: 64 }
mesh rig from "$2" ${3:-};
fn init() { }
fn update() { }
EOF
}

echo "== GATE 0: the committed fixture regenerates byte-exact =="
"$PY" "$ROOT/scripts/gen_v47_fixture_skin.py" --check > "$TMP/regen.log" 2>&1 \
  || fail "fixture regen mismatch (run gen_v47_fixture_skin.py to refresh)"
pass "fixture regen byte-exact (3 files)"

# build the cart fresh from the committed source (self-contained on any
# checkout; same source + same lilac = the deterministic cart bytes)
( cd "$FIX" && "$LILAC" build skin_blend.lila ) > "$TMP/build.log" 2>&1 \
  || { cat "$TMP/build.log"; fail "fixture cart build"; }
pass "skin_blend.libyte built (deterministic, from the committed source)"

echo "== GATE 1: the runtime cell probe (hand-derived posed cells) =="
cc -O2 -o "$TMP/skinblend_probe" "$ROOT/scripts/skinblend_probe.c" -ldl \
  || fail "probe compile"
( cd "$ROOT" && "$TMP/skinblend_probe" . demo/forge_skin/skin_blend.libyte ) \
  > "$TMP/probe.log" 2>&1 || { cat "$TMP/probe.log"; fail "cell probe"; }
pass "runtime cell probe ALL GREEN ($(grep -c 'ok:' "$TMP/probe.log") checks)"

echo "== GATE 2: the differential (600 frames x3 tiers) =="
( cd "$ROOT" && bash scripts/run_diff.sh demo/forge_skin/skin_blend.lila 600 ) \
  > "$TMP/diff.log" 2>&1 \
  || { tail -5 "$TMP/diff.log"; fail "run_diff on the rig cart"; }
pass "skin_blend: interpreter == C AOT == LLVM AOT (600 frames)"

echo "== SYNTH-DOOR LIES (each fires by name) =="
build_bad() { # build_bad <name> <gltf-file> <needle>
  write_cart "$TMP/cart_$1.lila" "$TMP/$1.gltf"
  ( cd "$TMP" && "$LILAC" build "cart_$1.lila" ) > "$TMP/$1.err" 2>&1
  fire "$2" "$3" "$TMP/$1.err"
}

# the lie builder: a small self-contained skinned .gltf with knobs
mk_gltf() { # mk_gltf <variant> — writes $TMP/<variant>.gltf
  "$PY" - "$TMP" "$1" << 'PYEOF'
import base64, json, struct, sys

tmp, variant = sys.argv[1], sys.argv[2]
verts = [(0,0,0),(1,0,0),(0,1,0)]
tris = [(0,1,2)]
joints = [(0,0,0,0),(0,0,0,0),(0,1,0,0)]
weights = [(1,0,0,0),(1,0,0,0),(0.5,0.5,0,0)]
if variant == "unnormalized":
    weights[1] = (0.25,0.25,0,0)
if variant == "joob":
    joints[2] = (0,2,0,0)
blob = b"".join(struct.pack("<3f", *v) for v in verts)
blob += b"".join(struct.pack("<3H", *t) for t in tris)
blob += b"".join(bytes(r) for r in joints)
blob += b"".join(struct.pack("<4f", *w) for w in weights)
blob += b"".join(struct.pack("<16f", *(
    1,0,0,0, 0,1,0,0, 0,0,1,0, 0,0,0,1)) for _ in range(2))
offs = [0, 36, 42, 54, 102]
lens = [36, 6, 12, 48, 128]
def view(i):
    return {"buffer":0, "byteOffset":offs[i], "byteLength":lens[i]}
accessors = [
    {"bufferView":0, "componentType":5126, "count":3, "type":"VEC3"},
    {"bufferView":1, "componentType":5123, "count":3, "type":"SCALAR"},
    {"bufferView":2, "componentType":5121, "count":3, "type":"VEC4"},
    {"bufferView":3, "componentType":5126, "count":3, "type":"VEC4"},
    {"bufferView":4, "componentType":5126, "count":2, "type":"MAT4"},
]
attrs = {"POSITION":0, "JOINTS_0":2, "WEIGHTS_0":3}
if variant == "joints1":
    attrs["JOINTS_1"] = 2
if variant == "wu8":
    accessors[3]["componentType"] = 5121
skin = {"joints":[0,1], "skeleton":0, "inverseBindMatrices":4}
if variant == "noibm":
    skin = {"joints":[0,1], "skeleton":0}
skins = [skin]
if variant == "twoskins":
    skins.append({"joints":[0], "inverseBindMatrices":4})
mesh = {"primitives":[{"mode":4, "attributes":attrs, "indices":1}]}
if variant != "noskin":
    mesh["skin"] = 0
if variant == "twoskins":
    # v62 pin move: the wholesale two-skins fire retired (per-mesh
    # skins); this row drives the RANGE check — skin 2 over 2 skins
    mesh["skin"] = 2
doc = {
    "asset": {"version":"2.0"},
    "nodes": [{}, {}],
    "skins": skins,
    "buffers": [{"byteLength":len(blob),
                 "uri":"data:application/octet-stream;base64,"
                 + base64.b64encode(blob).decode()}],
    "bufferViews": [view(i) for i in range(len(offs))],
    "accessors": accessors,
    "meshes": [mesh],
}
open(f"{tmp}/{variant}.gltf", "w").write(json.dumps(doc) + "\n")
PYEOF
}

mk_gltf noibm;        build_bad noibm    "no inverseBindMatrices" "no 'inverseBindMatrices'"
mk_gltf joints1;       build_bad joints1  "more than 4 influences" "more than 4 influences per vertex is not claimed"
mk_gltf unnormalized;  build_bad unnormalized "unnormalized weights" "sums to 0.5"
mk_gltf joob;         build_bad joob     "joint id out of range" "slot 1 = 2 out of range (2 joints"
mk_gltf noskin;       build_bad noskin    "skins without mesh skin" "skins present but mesh 'mesh' declares no 'skin'"
mk_gltf twoskins;     build_bad twoskins  "skin index out of range" "index 2 out of range (2 skins)"
mk_gltf wu8;          build_bad wu8       "u8 weights" "f32 (5126) width only"

echo "== RIG-CONTRACT FIRES (the committed fixture) =="
# `scale` on a skinned import (absolute path: the mesh resolves relative
# to the SOURCE file, so a temp-dir cart needs the full fixture path)
write_cart "$TMP/scaled.lila" "$FIX/skin_strip.glb" "scale 2.0"
( cd "$FIX" && "$LILAC" build "$TMP/scaled.lila" ) > "$TMP/scaled.err" 2>&1
fire "scale on a rig" "scale\` is not claimed on skinned imports" "$TMP/scaled.err"

# v61 PIN MOVE (the door-opening law): a VALID skin through the FGM1 forge
# door no longer fires — it LANDS (MESH#0 + RIG1#0 in one forgepack, the
# rig arrays exact). The v47 needle "the FGM1 forge door imports STATIC
# meshes" retired with the door; this gate now pins the positive landing:
# the pack builds green, the report row names the rig, and BOTH sections
# ride the pack (the v61 skinrig fixture + v61_negtest carry the full
# battery; this gate proves it on the v47 fixture's own file).
mkdir -p "$TMP/forgegood"
cp "$FIX"/skin_strip.glb "$TMP/forgegood/"
cat > "$TMP/forgegood/assets.lilaforge" <<'EOF'
mesh Rig = skin_strip.glb
EOF
cat > "$TMP/forgegood/forged.lila" <<'EOF'
game { title: "F"  width: 64  height: 64 }
fn init() { }
fn update() { }
EOF
( cd "$TMP/forgegood" && "$LILAC" forge forged.lila --assets assets.lilaforge \
    > forge.err 2>&1 )
if [ $? -ne 0 ]; then
  fail "valid skin through the FGM1 door must LAND (v61), log: $(tail -3 "$TMP/forgegood/forge.err")"
else
  grep -q "rig: 2 joints (RIG1" "$TMP/forgegood/forge.err" \
    || fail "the report row must name the rig (v61)"
  python3 - "$TMP/forgegood/game.forgepack" <<'PYEOF' || fail "the pack must carry MESH#0 + RIG1#0 (v61)"
import struct, sys
b = open(sys.argv[1], "rb").read()
n = struct.unpack("<I", b[4:8])[0]
off = 8 + n * 12
secs = []
for i in range(n):
    e = 8 + i * 12
    tag = b[e:e+4].decode(); idx = struct.unpack("<I", b[e+4:e+8])[0]
    ln = struct.unpack("<I", b[e+8:e+12])[0]
    secs.append((tag, idx, b[off:off+ln])); off += ln
assert [(t, i) for t, i, _ in secs] == [("MESH", 0), ("RIG1", 0)], secs
rig = secs[1][2]
assert rig[0:4] == b"RIG1"
nj, nv = struct.unpack("<II", rig[4:12])
assert nj == 2 and nv == 6, (nj, nv)   # skin_strip: 6 verts, 2 joints
PYEOF
  pass "valid skin through the FGM1 door LANDS (v61: MESH#0 + RIG1#0, the pin moved)"
fi

echo "== GREEN re-runs x2 (FIRE 0 over 0) =="
for round in 1 2; do
  ( cd "$ROOT" && "$TMP/skinblend_probe" . demo/forge_skin/skin_blend.libyte ) \
    > "$TMP/probe$round.log" 2>&1 || fail "probe round $round"
  pass "cell probe round $round"
  ( cd "$ROOT" && bash scripts/run_diff.sh demo/forge_skin/skin_blend.lila 600 ) \
    > "$TMP/diff$round.log" 2>&1 || fail "diff round $round"
  pass "differential round $round"
done

echo ""
echo "v47_negtest: FIRE $FIRED, gates $GREEN — ALL GREEN"
