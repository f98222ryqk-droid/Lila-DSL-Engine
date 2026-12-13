#!/usr/bin/env bash
# ============================================================================
# v48_negtest.sh — the clips door's gate + negative-test battery
# ============================================================================
# THE RUNG (the named follow-up after v47's skinned door — the rig landed,
# now its clips land): the cartridge doctrine EXTENDED — node rest TRS +
# the parent chain (the chassis) and per-clip shared grids + TRS tracks as
# baked global arrays, posed by the STANDING v12 vocabulary plus the f32
# software ops (authored nlerp; LILA has no slerp opcode). ZERO engine
# bytes, ZERO host bytes, ZERO wire changes. This script proves, in one
# run, on the committed tree:
#
#   GATE 0  both fixtures regenerate byte-exact (the v47 skin strip is
#           UNTOUCHED; the v48 clip rig is new) and both committed carts
#           rebuild from the committed sources
#   GATE 1  the RUNTIME CELL PROBES — the v47 skinblend probe still green
#           (the rebuilt cart gains only the three inert chassis arrays)
#           and the v48 clipwalk probe: 19 checks — the full baked table
#           (chassis, grids, tracks, IBMs from the composed rest chain,
#           constant rows) + the posed cells at frames 1/3/5/7/9/11 ==
#           the hand-derived table (span search, fixed-alpha translation
#           lerp, f32 nlerp with the mandatory normalize, the
#           parents-first chain walk, S_j = M_j*IBM_j, skinv from the bind
#           copy, the Q0.8 blend) — against the committed liblila_c.so
#   GATE 2  the DIFFERENTIAL — clip_walk joins the run_diff corpus:
#           600 frames, interpreter == C AOT == LLVM AOT
#   GATE 2b the STATIC drop-note — a static glTF carrying animations
#           builds GREEN with the named note pointing at the rig door
#
# THE NEGATIVE BATTERY: the clips door's loud contract, each fire BY NAME:
#   rig-chassis fires (the node tree, temp .gltf payloads):
#     - a joint node carrying 'matrix' (the rig lands node rest TRS)
#     - non-identity scale on the joint chain (the v12 compose is T*R)
#     - a non-identity NON-JOINT ancestor (the walk composes joints only)
#   clip fires (the same payloads + minimal carts):
#     - STEP / CUBICSPLINE interpolation (LINEAR is the claimed mode)
#     - channel path 'scale' / 'weights' (not claimed — fire by name)
#     - per-sampler input divergence (a LILA clip is ONE shared grid)
#     - non-increasing / negative keyframe times
#     - a non-unit rotation quat (checked to 1/1024, the spec's MUST)
#     - an empty clip (no channels — nothing to land)
#   door fires:
#     - a VALID skinned+clipped glTF through the FGM1 forge door (the
#       static-mesh contract, unchanged from v47 — the forgepack's host
#       importers read geometry only)
#
# Green re-runs: GATE 1 + GATE 2 twice at the end — FIRE 0 over 0.

set -u
ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
# v48.1 hygiene: release-first lilac (same fix as v46_negtest — the debug-
# only path was an env-restore trap; needles are profile-independent).
LILAC="$ROOT/compiler/target/release/lilac"
[ -x "$LILAC" ] || LILAC="$ROOT/compiler/target/debug/lilac"
[ -x "$LILAC" ] || { echo "v48_negtest: no lilac binary — run: (cd compiler && cargo build --release)"; exit 1; }
FIX="$ROOT/demo/forge_clips"
PY=python3
TMP=$(mktemp -d /tmp/lila_v48_negtest.XXXXXX)
trap 'rm -rf "$TMP"' EXIT

FIRED=0
GREEN=0
fail() { echo "v48_negtest: FAILED: $*"; exit 1; }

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

echo "== GATE 0: both fixtures regenerate byte-exact =="
"$PY" "$ROOT/scripts/gen_v47_fixture_skin.py" --check > "$TMP/regen47.log" 2>&1 \
  || fail "v47 fixture regen mismatch"
pass "v47 fixture regen byte-exact (untouched by v48)"
"$PY" "$ROOT/scripts/gen_v48_fixture_clips.py" --check > "$TMP/regen48.log" 2>&1 \
  || { cat "$TMP/regen48.log"; fail "v48 fixture regen mismatch"; }
pass "v48 fixture regen byte-exact (3 files)"
( cd "$ROOT/demo/forge_skin" && "$LILAC" build skin_blend.lila ) > "$TMP/b47.log" 2>&1 \
  || { cat "$TMP/b47.log"; fail "skin_blend cart build"; }
( cd "$FIX" && "$LILAC" build clip_walk.lila ) > "$TMP/b48.log" 2>&1 \
  || { cat "$TMP/b48.log"; fail "clip_walk cart build"; }
pass "both committed carts rebuild from source (deterministic)"

echo "== GATE 1: the runtime cell probes (hand-derived posed cells) =="
cc -O2 -o "$TMP/skinblend_probe" "$ROOT/scripts/skinblend_probe.c" -ldl \
  || fail "v47 probe compile"
( cd "$ROOT" && "$TMP/skinblend_probe" . demo/forge_skin/skin_blend.libyte ) \
  > "$TMP/probe47.log" 2>&1 || { cat "$TMP/probe47.log"; fail "v47 cell probe"; }
pass "v47 skinblend probe ALL GREEN ($(grep -c 'ok:' "$TMP/probe47.log") checks)"
cc -O2 -o "$TMP/clipwalk_probe" "$ROOT/scripts/clipwalk_probe.c" -lm -ldl \
  || fail "v48 probe compile"
( cd "$ROOT" && "$TMP/clipwalk_probe" . demo/forge_clips/clip_walk.libyte ) \
  > "$TMP/probe48.log" 2>&1 || { cat "$TMP/probe48.log"; fail "v48 cell probe"; }
pass "v48 clipwalk probe ALL GREEN ($(grep -c 'ok:' "$TMP/probe48.log") checks)"

echo "== GATE 2: the differential (600 frames x3 tiers) =="
( cd "$ROOT" && bash scripts/run_diff.sh demo/forge_clips/clip_walk.lila 600 ) \
  > "$TMP/diff.log" 2>&1 \
  || { tail -5 "$TMP/diff.log"; fail "run_diff on the clip cart"; }
pass "clip_walk: interpreter == C AOT == LLVM AOT (600 frames)"

echo "== GATE 2b: the STATIC drop-note (a green build with the named note) =="
# the clips-door lie builder, in python (the v47 discipline: self-contained
# payloads + minimal carts)
mk_gltf() { # mk_gltf <variant> — writes $TMP/<variant>.gltf
  "$PY" - "$TMP" "$1" << 'PYEOF'
import base64, json, struct, sys

tmp, variant = sys.argv[1], sys.argv[2]
verts = [(0,0,0),(1,0,0),(0,1,0)]
tris = [(0,1,2)]
joints = [(0,0,0,0),(0,0,0,0),(0,1,0,0)]
weights = [(1,0,0,0),(1,0,0,0),(0.5,0.5,0,0)]
blob = b"".join(struct.pack("<3f", *v) for v in verts)
blob += b"".join(struct.pack("<3H", *t) for t in tris)
blob += b"".join(bytes(r) for r in joints)
blob += b"".join(struct.pack("<4f", *w) for w in weights)
blob += b"".join(struct.pack("<16f", *(
    1,0,0,0, 0,1,0,0, 0,0,1,0, 0,0,0,1)) for _ in range(2))
offs = [0, 36, 42, 54, 102]
lens = [36, 6, 12, 48, 128]
# the clip data: grid [0,1] s, rotation (ident -> 180deg), translation rest
times = [0.0, 1.0]
if variant == "neg_time":
    times = [-0.5, 1.0]
if variant == "flat_times":
    times = [0.0, 0.0]
rot = [(0.0,0.0,0.0,1.0), (0.0,1.0,0.0,0.0)]
if variant == "nonunit":
    rot = [(0.9,0.0,0.0,0.1), (0.9,0.0,0.0,0.1)]
tr = [(-2.0,0.0,0.0), (-2.0,0.0,0.0)]
clip_base = len(blob)
blob += b"".join(struct.pack("<f", t) for t in times)       # acc 5
blob += b"".join(struct.pack("<4f", *r) for r in rot)        # acc 6
blob += b"".join(struct.pack("<3f", *t) for t in tr)         # acc 7
times2_base = len(blob)
if variant == "grid2":
    blob += b"".join(struct.pack("<f", t) for t in [0.0, 2.0])  # acc 8 (divergent)
offs += [clip_base, clip_base + 8, clip_base + 24]
lens += [8, 32, 24]
if variant == "grid2":
    offs += [times2_base]
    lens += [8]

nodes = [{}, {}]
if variant == "matrix":
    nodes[0] = {"matrix": [1,0,0,0, 0,1,0,0, 0,0,1,0, 0,0,0,1]}
if variant == "node_scale":
    nodes[0] = {"scale": [2,1,1]}
if variant == "ancestor":
    nodes = [{"children": []}, {}, {"translation": [1,0,0], "children": [0]}]

attrs = {"POSITION":0, "JOINTS_0":2, "WEIGHTS_0":3}
accessors = [
    {"bufferView":0, "componentType":5126, "count":3, "type":"VEC3"},
    {"bufferView":1, "componentType":5123, "count":3, "type":"SCALAR"},
    {"bufferView":2, "componentType":5121, "count":3, "type":"VEC4"},
    {"bufferView":3, "componentType":5126, "count":3, "type":"VEC4"},
    {"bufferView":4, "componentType":5126, "count":2, "type":"MAT4"},
    {"bufferView":5, "componentType":5126, "count":2, "type":"SCALAR"},
    {"bufferView":6, "componentType":5126, "count":2, "type":"VEC4"},
    {"bufferView":7, "componentType":5126, "count":2, "type":"VEC3"},
]
if variant == "grid2":
    accessors.append({"bufferView":8, "componentType":5126, "count":2, "type":"SCALAR"})

interp = {"step": "STEP", "cubicspline": "CUBICSPLINE"}.get(variant, "LINEAR")
s0_in = 8 if variant == "grid2" else 5
samplers = [
    {"input":5, "output":6, "interpolation":interp},
    {"input":s0_in, "output":7},
]
path0 = {"path_scale": "scale", "path_weights": "weights"}.get(variant, "rotation")
channels = [
    {"sampler":0, "target":{"node":0, "path":path0}},
    {"sampler":1, "target":{"node":0, "path":"translation"}},
]
if variant == "emptyclip":
    channels = []
doc = {
    "asset": {"version":"2.0"},
    "nodes": nodes,
    "skins": [{"joints":[0,1], "skeleton":0, "inverseBindMatrices":4}],
    "animations": [
        {"name":"c", "channels": channels, "samplers": samplers}
    ],
    "buffers": [{"byteLength":len(blob),
                 "uri":"data:application/octet-stream;base64,"
                 + base64.b64encode(blob).decode()}],
    "bufferViews": [
        {"buffer":0, "byteOffset":offs[i], "byteLength":lens[i]}
        for i in range(len(offs))
    ],
    "accessors": accessors,
    "meshes": [{"skin":0, "primitives":[
        {"mode":4, "attributes":attrs, "indices":1}]}],
}
if variant == "staticanims":
    # drop the rig: a STATIC glTF that still carries animations
    del doc["skins"]
    del doc["meshes"][0]["skin"]
    doc["meshes"][0]["primitives"][0]["attributes"] = {"POSITION":0}
open(f"{tmp}/{variant}.gltf", "w").write(json.dumps(doc) + "\n")
PYEOF
}

build_bad() { # build_bad <name> <needle> — a lie's named error
  write_cart "$TMP/cart_$1.lila" "$TMP/$1.gltf"
  ( cd "$TMP" && "$LILAC" build "cart_$1.lila" ) > "$TMP/$1.err" 2>&1
  fire "$2" "$3" "$TMP/$1.err"
}

echo "== RIG-CHASSIS FIRES (the node tree) =="
mk_gltf matrix;     build_bad matrix     "matrix joint node" "carries 'matrix' — the rig lands node rest TRS"
mk_gltf node_scale; build_bad node_scale "scaled joint node" "scale is not claimed on the rig chain"
mk_gltf ancestor;  build_bad ancestor   "non-identity ancestor" "carries a non-identity rest transform"

echo "== CLIP-CONTRACT FIRES (channels, grids, keys) =="
mk_gltf step;        build_bad step        "STEP interpolation" "interpolation 'STEP' — LINEAR is the claimed mode"
mk_gltf cubicspline; build_bad cubicspline "CUBICSPLINE interpolation" "interpolation 'CUBICSPLINE' — LINEAR is the claimed mode"
mk_gltf path_scale;   build_bad path_scale   "channel path scale" "scale channels are not claimed"
mk_gltf path_weights; build_bad path_weights "channel path weights" "the target node 0 carries no 'mesh' (a weights channel animates the mesh node's morph weights"
mk_gltf grid2;        build_bad grid2        "divergent sampler inputs" "a LILA clip is ONE shared keyframe grid"
mk_gltf flat_times;  build_bad flat_times  "non-increasing times" "input times must be strictly increasing"
mk_gltf neg_time;    build_bad neg_time    "negative keyframe time" "negative — the grid runs from 0"
mk_gltf nonunit;     build_bad nonunit     "non-unit quat" "is not a unit quat"
mk_gltf emptyclip;   build_bad emptyclip   "empty clip" "carries no channels — nothing to land"

echo "== STATIC-DOOR NOTE (green build, the note named) =="
mk_gltf staticanims
write_cart "$TMP/cart_static.lila" "$TMP/staticanims.gltf"
( cd "$TMP" && "$LILAC" build cart_static.lila ) > "$TMP/static.log" 2>&1
if rg -qF -- "1 animation clip(s) dropped — clips ride the skinned rig door or the static morph door; this file carries neither" "$TMP/static.log"; then
  echo "  NOTED  the static drop-note rides the report"
  GREEN=$((GREEN + 1))
else
  echo "  MISS   the static drop-note:"; sed 's/^/         /' "$TMP/static.log" | head -4
  fail "static drop-note missing"
fi

echo "== FGM1 DOOR FIRE (a valid skinned+clipped glTF stays STATIC) =="
mkdir -p "$TMP/forgebad"
cp "$FIX"/clip_walk.glb "$TMP/forgebad/"
cat > "$TMP/forgebad/assets.lilaforge" <<'EOF'
mesh Rig = clip_walk.glb
EOF
cat > "$TMP/forgebad/forged.lila" <<'EOF'
game { title: "F"  width: 64  height: 64 }
fn init() { }
fn update() { }
EOF
( cd "$TMP/forgebad" && "$LILAC" forge forged.lila --assets assets.lilaforge \
    > forge.err 2>&1 )
# v47 -> v61 -> v63: the VALID skin+clips file now LANDS through the
# FGM1 door (v61 opened it) and the CLIPS drop with the note naming the
# cartridge door as the clip consumer (the v61 law). The retired static
# fire's needle moved here too (the v61 pin-move's missed twin — the
# same discipline as v46's move).
rg -qF -- "the rig landed" "$TMP/forgebad/forge.err" \
  || fail "valid skin+clips through the FGM1 door must LAND (the v61 door-opening)"
rg -qF -- "the clip consumer is the cartridge path" "$TMP/forgebad/forge.err" \
  || fail "the skinned file's clips must drop with the note naming the cartridge door (the v61 law)"
rg -qF -- "the FGM1 forge door imports STATIC meshes" "$TMP/forgebad/forge.err" \
  && fail "the retired static-mesh fire must NOT fire on a landing skin"
pass "valid skin+clips through the FGM1 door LANDS + the clip drop-note names the cartridge door (the moved pin)"
GREEN=$((GREEN + 1))

echo "== GREEN re-runs x2 (FIRE 0 over 0) =="
for round in 1 2; do
  ( cd "$ROOT" && "$TMP/clipwalk_probe" . demo/forge_clips/clip_walk.libyte ) \
    > "$TMP/probe$round.log" 2>&1 || fail "probe round $round"
  pass "clipwalk cell probe round $round"
  ( cd "$ROOT" && bash scripts/run_diff.sh demo/forge_clips/clip_walk.lila 600 ) \
    > "$TMP/diff$round.log" 2>&1 || fail "diff round $round"
  pass "differential round $round"
done

echo ""
echo "v48_negtest: FIRE $FIRED, gates $GREEN — ALL GREEN"
