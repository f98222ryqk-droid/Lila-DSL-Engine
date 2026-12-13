#!/usr/bin/env bash
# v60_negtest.sh — the weights ANIMATION channel rung's negative battery
# + green gates (the v48/v57 discipline: every fire BY NAME, every green
# path proven, a missed fire FAILS the run).
#
# THE RUNG: the morph weights ANIMATION channel (the weights-channel
# door, v57's named follow-up) — a glTF channel with target.path
# 'weights' lands as the clip's morph weight track in BOTH cartridge
# doors the morph landing serves (the rig form and the static form).
# Zero engine bytes, zero host bytes, zero wire changes.
#
# GATES (green, each named):
#   GATE 0  the fixture regen byte-exact (v60 + every standing fixture
#           generator untouched: v46/v47/v48/v57/v58/v59)
#   GATE 1  the RUNTIME CELL PROBE — the v60 morphclip probe: the baked
#           rows (mw [64,128], the grid [0,256,512], the weight track
#           [64,128 | 128,64 | 192,0], the deltas, the idx fan) + the
#           blended cells at frames 1..12 == the hand-derived table
#           (frame 1 == the mw row — the initial-state law; frames
#           9..12 the HOLD past the last key) — against the committed
#           liblila_c.so; PLUS the v57 morph probe still green
#   GATE 2  the DIFFERENTIAL — morphclip joins the run_diff corpus:
#           600 frames, interpreter == C AOT == LLVM AOT
#   GATE 2b the GREEN build with the named notes (the report row names
#           the morph landing, the clip, and the weight track)
#   GATE 3  the RIG-form green build (a crafted skinned+morph+weights
#           cart: the clip arrays land beside the tr tracks)
#   GATE 4  the TWO-CONTAINER proof (wobble.gltf == wobble.glb carts)
#   GATE 5  the drop-note classes: a static tr-only clip drops with the
#           named note; the other-mesh weights channel drops with the
#           named note (the landed mesh's clip survives)
#   GATE 6  the FGM1 forge door still fires the morph contract on a
#           VALID weights-clip file (the static-mesh contract)
#
# THE NEGATIVE BATTERY: the weights channel's loud contract, each fire
# BY NAME (crafted .gltf payloads through the synth door):
#   - a weights channel on a mesh-less node (malformed glTF)
#   - the output count lie (count != keys x targets — the spec's MUST)
#   - a non-finite weight (the Q0.8 quantizer needs finite input)
#   - two weights channels in one clip (one morph weight row)
#   - STEP on the weights sampler (the LINEAR-only law)
#   - a VEC3 weights output (the SCALAR type law)
#   - a consumer weights channel on a morph-less mesh (the lie, rig form)
#   - a divergent sampler grid THROUGH the weights sampler (the rig
#     form — the shared-grid law rides the new channel)
#
# Green re-runs: GATE 1 + GATE 2 twice at the end — FIRE 0 over 0.

set -u
ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
LILAC="$ROOT/compiler/target/release/lilac"
[ -x "$LILAC" ] || LILAC="$ROOT/compiler/target/debug/lilac"
[ -x "$LILAC" ] || { echo "v60_negtest: no lilac binary — run: (cd compiler && cargo build --release)"; exit 1; }
FIX="$ROOT/demo/forge_morphclip"
PY=python3
TMP=$(mktemp -d /tmp/lila_v60_negtest.XXXXXX)
trap 'rm -rf "$TMP"' EXIT

FIRED=0
GREEN=0
fail() { echo "v60_negtest: FAILED: $*"; exit 1; }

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

echo "== GATE 0: the fixture regenerates byte-exact; the carts rebuild =="
"$PY" "$ROOT/scripts/gen_v60_fixture_morphclip.py" --check > "$TMP/regen60.log" 2>&1 \
  || { cat "$TMP/regen60.log"; fail "v60 fixture regen mismatch"; }
pass "v60 fixture regen byte-exact (3 files)"
for gen in gen_v46_fixture_gltf gen_v47_fixture_skin gen_v48_fixture_clips \
           gen_v57_fixture_morph gen_v58_fixture_multi gen_v59_fixture_multipak; do
  "$PY" "$ROOT/scripts/$gen.py" --check > "$TMP/regen_${gen}.log" 2>&1 \
    || { cat "$TMP/regen_${gen}.log"; fail "$gen regen mismatch (must be untouched by v60)"; }
done
pass "every standing fixture regen byte-exact (v46-v59 untouched by v60)"
( cd "$FIX" && "$LILAC" build morphclip.lila ) > "$TMP/b60.log" 2>&1 \
  || { cat "$TMP/b60.log"; fail "morphclip cart build"; }
pass "the committed cart rebuilds from source (deterministic)"

echo "== GATE 4: the two-container proof =="
sed 's/wobble\.glb/wobble.gltf/' "$FIX/morphclip.lila" > "$FIX/_gltf_variant.lila"
( cd "$FIX" && "$LILAC" build _gltf_variant.lila -o "$TMP/gltf_variant.libyte" ) \
  > "$TMP/bg.log" 2>&1 || { cat "$TMP/bg.log"; rm -f "$FIX/_gltf_variant.lila"; fail "gltf-variant build"; }
rm -f "$FIX/_gltf_variant.lila"
cmp -s "$FIX/morphclip.libyte" "$TMP/gltf_variant.libyte" \
  || fail ".gltf and .glb containers must build byte-identical carts"
pass ".gltf == .glb byte-identical carts (the weights channel through both containers)"

echo "== GATE 1: the runtime cell probes (hand-derived blended cells) =="
cc -O2 -o "$TMP/morphclip_probe" "$ROOT/scripts/morphclip_probe.c" -ldl \
  || fail "v60 probe compile"
( cd "$ROOT" && "$TMP/morphclip_probe" . demo/forge_morphclip/morphclip.libyte ) \
  > "$TMP/probe60.log" 2>&1 || { cat "$TMP/probe60.log"; fail "v60 cell probe"; }
pass "v60 morphclip probe ALL GREEN ($(grep -c 'ok:' "$TMP/probe60.log") checks)"
cc -O2 -o "$TMP/morph_probe" "$ROOT/scripts/morph_probe.c" -ldl \
  || fail "v57 probe compile"
( cd "$ROOT" && "$TMP/morph_probe" . demo/forge_morph/morph_blend.libyte ) \
  > "$TMP/probe57.log" 2>&1 || { cat "$TMP/probe57.log"; fail "v57 cell probe"; }
pass "v57 morph probe still ALL GREEN ($(grep -c 'ok:' "$TMP/probe57.log") checks — the standing fixture untouched)"

echo "== GATE 2: the differential (interp == C AOT == LLVM AOT) =="
bash "$ROOT/scripts/run_diff.sh" --all > "$TMP/diff.log" 2>&1 \
  || { tail -5 "$TMP/diff.log"; fail "run_diff"; }
grep -q "morphclip.*C:OK LLVM:OK" "$TMP/diff.log" \
  || fail "morphclip leg missing from run_diff"
grep -q "^PASS 30  FAIL 0" "$TMP/diff.log" \
  || { tail -3 "$TMP/diff.log"; fail "run_diff must be 30/30"; }
pass "run_diff 30/30 (morphclip: the corpus's 30th leg, 600 frames)"

echo "== GATE 2b: the green build's named notes =="
grep -qF "MORPH v57: 6 verts / 4 tris / 2 targets" "$TMP/b60.log" \
  || fail "the morph row missing"
grep -qF "CLIPS(v60): c0 3 keys 'bloom' (mw track 2c/key)" "$TMP/b60.log" \
  || fail "the clip tag missing from the row"
grep -qF "clip 0 'bloom' landed — 3 keys (0.000..2.000 s), the morph weight track (2 targets)" "$TMP/b60.log" \
  || fail "the landed note missing from the row"
pass "the report row names the landing, the clip, and the weight track"

# ----------------------------------------------------------------------------
# the crafted-payload builder — ONE python, two families:
#   static: the 3-vert morph quad + a weights channel (the canonical shape)
#   rig:    the skinned quad + morph + [weights, translation] channels
# Accessor indices:
#   static: 0 pos, 1 idx, 2 d0, 3 d1, 4 times, 5 wout, 6 trout
#   rig:    0 pos, 1 idx, 2 joints, 3 weights, 4 ibm, 5 d0, 6 d1,
#           7 times, 8 wout, 9 trout, 10 times2
# ----------------------------------------------------------------------------
mk_gltf() { # mk_gltf <variant> — writes $TMP/<variant>.gltf
  "$PY" - "$TMP" "$1" << 'PYEOF'
import base64, json, struct, sys

tmp, variant = sys.argv[1], sys.argv[2]
rig = variant in ("riggood", "nomorph_rig", "grid2_rig")
verts = [(0,0,0),(1,0,0),(0,1,0)]
tris = [(0,1,2)]
joints = [(0,0,0,0),(0,0,0,0),(0,1,0,0)]
weights = [(1,0,0,0),(1,0,0,0),(0.5,0.5,0,0)]
d0 = [(2,0,0)] * 3
d1 = [(0,2,0)] * 3
times = [0.0, 1.0]
wout = [0.5, 0.25, 0.75, 0.0]          # 2 keys x 2 targets
if variant == "nonfinite":
    wout = [float("nan"), 0.25, 0.75, 0.0]
trout = [(0.0,0.0,0.0), (2.0,0.0,0.0)]  # the translation track
times2 = [0.0, 2.0]                      # the divergent grid

blob = b"".join(struct.pack("<3f", *v) for v in verts)
blob += b"".join(struct.pack("<3H", *t) for t in tris)
if rig:
    blob += b"".join(bytes(r) for r in joints)
    blob += b"".join(struct.pack("<4f", *w) for w in weights)
    blob += b"".join(struct.pack("<16f", *(
        1,0,0,0, 0,1,0,0, 0,0,1,0, 0,0,0,1)) for _ in range(2))
blob += b"".join(struct.pack("<3f", *d) for d in d0)
blob += b"".join(struct.pack("<3f", *d) for d in d1)
blob += b"".join(struct.pack("<f", t) for t in times)
blob += b"".join(struct.pack("<f", w) for w in wout)
blob += b"".join(struct.pack("<3f", *t) for t in trout)
if rig:
    blob += b"".join(struct.pack("<f", t) for t in times2)

# static views: [pos 36 | idx 6 | d0 36 | d1 36 | times 8 | wout 16 | trout 24]
# rig views:    [pos 36 | idx 6 | jnt 12 | wgt 48 | ibm 128 | d0 36 | d1 36 |
#                times 8 | wout 16 | trout 24 | times2 8]
offs, lens, accs = [], [], []
def add(off, ln, acc):
    offs.append(off); lens.append(ln); accs.append(acc)
add(0, 36, {"bufferView":0, "componentType":5126, "count":3, "type":"VEC3"})     # pos
add(36, 6,  {"bufferView":1, "componentType":5123, "count":3, "type":"SCALAR"})  # idx
base = 42
if rig:
    add(base,    12,  {"bufferView":2, "componentType":5121, "count":3, "type":"VEC4"})   # joints
    add(base+12, 48, {"bufferView":3, "componentType":5126, "count":3, "type":"VEC4"})    # weights
    add(base+60, 128, {"bufferView":4, "componentType":5126, "count":2, "type":"MAT4"})   # ibm
    base += 188
add(base,    36, {"bufferView":len(accs), "componentType":5126, "count":3, "type":"VEC3"})   # d0
add(base+36, 36, {"bufferView":len(accs), "componentType":5126, "count":3, "type":"VEC3"})   # d1
base += 72
add(base,    8,  {"bufferView":len(accs), "componentType":5126, "count":2, "type":"SCALAR"}) # times
WIDX = len(accs)
add(base+8,  16, {"bufferView":len(accs), "componentType":5126, "count":4, "type":"SCALAR"}) # wout
TRIDX = len(accs)
add(base+24, 24, {"bufferView":len(accs), "componentType":5126, "count":2, "type":"VEC3"})  # trout
TIDX = len(accs) - 3
if rig:
    T2IDX = len(accs)
    add(base+48, 8, {"bufferView":len(accs), "componentType":5126, "count":2, "type":"SCALAR"})  # times2
else:
    T2IDX = -1

# the payload LIES patch the accessors (count/type)
if variant == "countlie":
    accs[WIDX]["count"] = 3   # 3 != 2 keys x 2 targets
if variant == "vecout":
    accs[WIDX].update({"count": 2, "type": "VEC3"})

# nodes: the mesh node + variants; the rig family's joints
if rig:
    nodes = [{"mesh": 0, "name": "Skin"}, {"name": "j0"}, {"name": "j1"}]
elif variant == "meshless":
    nodes = [{"mesh": 0, "name": "Q"}, {"name": "stray"}]
elif variant == "othermesh":
    nodes = [{"mesh": 0, "name": "Q"}, {"mesh": 1, "name": "Other"}]
else:
    nodes = [{"mesh": 0, "name": "Q"}]

# the channels
wt_node = 1 if variant in ("meshless", "othermesh") else 0
ch_w = {"sampler": 0, "target": {"node": wt_node, "path": "weights"}}
ch_w0 = {"sampler": 0, "target": {"node": 0, "path": "weights"}}
ch_tr = {"sampler": 1, "target": {"node": 1 if rig else 0, "path": "translation"}}
if variant == "dup":
    channels = [ch_w0, dict(ch_w0)]
elif variant == "tronly":
    channels = [{"sampler": 0, "target": ch_tr["target"]}]
elif variant == "othermesh":
    channels = [ch_w0, ch_w]
elif rig:
    channels = [ch_w0, ch_tr]
else:
    channels = [ch_w]

# the samplers
interp = "STEP" if variant == "step" else "LINEAR"
if variant == "tronly":
    samplers = [{"input": TIDX, "output": TRIDX, "interpolation": interp}]
elif rig:
    s0_in = T2IDX if variant == "grid2_rig" else TIDX
    samplers = [{"input": s0_in, "output": WIDX}, {"input": TIDX, "output": TRIDX}]
else:
    samplers = [{"input": TIDX, "output": WIDX, "interpolation": interp}]

# the mesh: morph targets normally; the nomorph_rig lie drops them
mesh = {"name": "Q", "skin": 0} if rig else {"name": "Q"}
if variant != "nomorph_rig":
    mesh["weights"] = [0.5, 0.25]
attrs = {"POSITION": 0, "JOINTS_0": 2, "WEIGHTS_0": 3} if rig else {"POSITION": 0}
prim = {"mode": 4, "attributes": attrs, "indices": 1}
if variant != "nomorph_rig":
    d0_idx = 5 if rig else 2
    prim["targets"] = [{"POSITION": d0_idx}, {"POSITION": d0_idx + 1}]
mesh["primitives"] = [prim]
meshes = [mesh]
if variant == "othermesh":
    meshes.append({"name": "Other", "primitives": [
        {"mode": 4, "attributes": {"POSITION": 0}, "indices": 1}]})

doc = {
    "asset": {"version": "2.0"},
    "scene": 0,
    "scenes": [{"nodes": [0]}],
    "nodes": nodes,
    "animations": [{"name": "wob", "channels": channels, "samplers": samplers}],
    "buffers": [{"byteLength": len(blob),
                 "uri": "data:application/octet-stream;base64,"
                 + base64.b64encode(blob).decode()}],
    "bufferViews": [
        {"buffer": 0, "byteOffset": offs[i], "byteLength": lens[i]}
        for i in range(len(offs))
    ],
    "accessors": accs,
    "meshes": meshes,
}
if rig:
    doc["skins"] = [{"joints": [1, 2], "skeleton": 1, "inverseBindMatrices": 4}]

open(f"{tmp}/{variant}.gltf", "w").write(json.dumps(doc) + "\n")
PYEOF
}

write_cart() { # write_cart <name> <gltf-file> [selector] [noscale]
  local sel="${3:-}"
  local sc="${4:-}"
  local path="$2"
  [ -n "$sel" ] && path="$2#$sel"
  local scale_txt=" scale 256.0;"
  [ -n "$sc" ] && scale_txt=";"
  cat > "$TMP/cart_$1.lila" << EOF
game { title: "v60"  width: 64  height: 64 }
mesh mq from "$path"$scale_txt
fn init() { }
fn update() { }
fn draw() { }
EOF
}

build_bad() { # build_bad <name> <needle1> <needle2>
  mk_gltf "$1"
  write_cart "$1" "$1.gltf"
  ( cd "$TMP" && "$LILAC" build "cart_$1.lila" ) > "$TMP/$1.err" 2>&1
  fire "$2" "$3" "$TMP/$1.err"
}

echo "== THE NEGATIVE BATTERY (each fire BY NAME) =="
build_bad meshless    "weights channel on a mesh-less node" "the target node 1 carries no 'mesh'"
build_bad countlie    "weights output count lie"            "weights output count 3 != keys 2 x targets 2"
build_bad nonfinite   "non-finite weight cell"              "weights keyframe 0 carries a non-finite cell"
build_bad dup         "two weights channels"                "two weights channels — one morph weight row per clip"
build_bad step        "STEP on the weights sampler"         "interpolation 'STEP' — LINEAR is the claimed mode"
build_bad vecout      "VEC weights output"                  "wanted 1 components"
build_bad nomorph_rig "consumer channel on a morph-less mesh (rig form)" "the landed mesh carries no morph targets"
build_bad grid2_rig   "divergent grid through the weights sampler" "a LILA clip is ONE shared keyframe grid"

echo "== GATE 3: the RIG-form green build (the crafted skinned+morph+weights cart) =="
mk_gltf riggood
write_cart riggood "riggood.gltf" "" noscale
( cd "$TMP" && "$LILAC" build cart_riggood.lila ) > "$TMP/riggood.log" 2>&1 \
  || { cat "$TMP/riggood.log"; fail "rig-form green build"; }
grep -qF "RIG v48: 3 verts / 1 tris / 2 joints" "$TMP/riggood.log" \
  || { cat "$TMP/riggood.log"; fail "the rig row missing"; }
grep -qF "CLIPS: c0 2 keys 'wob' +mw 2c/key" "$TMP/riggood.log" \
  || { cat "$TMP/riggood.log"; fail "the rig-form clip tag missing"; }
grep -qF "+ the morph weight track (2 targets)" "$TMP/riggood.log" \
  || { cat "$TMP/riggood.log"; fail "the landed note's weight-track tail missing"; }
pass "the rig form lands the weight track beside the tr track (one shared grid)"

echo "== GATE 5: the drop-note classes (green builds, the notes named) =="
mk_gltf tronly
write_cart tronly "tronly.gltf"
( cd "$TMP" && "$LILAC" build cart_tronly.lila ) > "$TMP/tronly.log" 2>&1 \
  || { cat "$TMP/tronly.log"; fail "tr-only static build"; }
grep -qF "clip 0 'wob' dropped — every channel has no consumer on the static morph door" "$TMP/tronly.log" \
  || { cat "$TMP/tronly.log"; fail "the static tr-only drop note missing"; }
pass "a static tr-only clip drops with the named note"
mk_gltf othermesh
write_cart othermesh "othermesh.gltf" "Q"
( cd "$TMP" && "$LILAC" build cart_othermesh.lila ) > "$TMP/othermesh.log" 2>&1 \
  || { cat "$TMP/othermesh.log"; fail "other-mesh build"; }
grep -qF "1 weights channel(s) on the file's other mesh(es) dropped (the selection landed one mesh)" "$TMP/othermesh.log" \
  || { cat "$TMP/othermesh.log"; fail "the other-mesh drop note missing"; }
grep -qF "clip 0 'wob' landed — 2 keys (0.000..1.000 s), the morph weight track (2 targets)" "$TMP/othermesh.log" \
  || { cat "$TMP/othermesh.log"; fail "the landed clip note missing"; }
pass "the other-mesh weights channel drops with the named note; the landed mesh's clip survives"

echo "== GATE 6: the FGM1 forge door still fires the morph contract =="
mkdir -p "$TMP/forgebad"
cp "$FIX/wobble.glb" "$TMP/forgebad/"
cat > "$TMP/forgebad/assets.lilaforge" <<'EOF'
mesh MQ = wobble.glb
EOF
cat > "$TMP/forgebad/forged.lila" <<'EOF'
game { title: "F"  width: 64  height: 64 }
fn init() { }
fn update() { }
EOF
( cd "$TMP/forgebad" && "$LILAC" forge forged.lila --assets assets.lilaforge ) > "$TMP/forge.log" 2>&1
fire "the FGM1 door keeps the static-mesh contract (a VALID weights-clip morph file)" \
  "the file carries morph targets" "$TMP/forge.log"

echo "== GREEN RE-RUNS x2 (GATE 1 + GATE 2) =="
for i in 1 2; do
  ( cd "$ROOT" && "$TMP/morphclip_probe" . demo/forge_morphclip/morphclip.libyte ) \
    > "$TMP/probe60_r$i.log" 2>&1 || { cat "$TMP/probe60_r$i.log"; fail "probe re-run $i"; }
  bash "$ROOT/scripts/run_diff.sh" --all > "$TMP/diff_r$i.log" 2>&1 \
    || { tail -5 "$TMP/diff_r$i.log"; fail "run_diff re-run $i"; }
  pass "re-run $i: the probe + the differential still green"
done

echo ""
echo "v60_negtest: FIRED $FIRED / GATES+GREEN $GREEN / MISS 0"
[ "$FIRED" -ge 9 ] || fail "expected at least 9 fires, saw $FIRED"
echo "v60_negtest: ALL GREEN"
