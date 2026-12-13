#!/usr/bin/env bash
# ============================================================================
# v57_negtest.sh — the morph door's gate + negative-test battery
# ============================================================================
# THE RUNG (the long-named consumer-surface follow-up since v46/v47/v48 —
# the LAST 26.4 item closed in v56, so the queue moved to the backlog's
# head): morph targets land through the CARTRIDGE door — the glTF importer
# accepts `targets` (POSITION deltas) + `weights`, and the landing is
# baked global arrays (per-target deltas + the ONE mw row) consumed by the
# standing fixed-blend idiom. Zero engine bytes, zero host bytes, zero
# wire changes. This script proves, in one run, on the committed tree:
#
#   GATE 0  the fixture regenerates byte-exact (the v47/v48 fixtures are
#           UNTOUCHED) and the committed cart rebuilds; the .gltf and .glb
#           containers build BYTE-IDENTICAL carts (the v46 two-container
#           proof, on a fixture whose data URI uses the legal ',' — the
#           find of the rung: the v46/v47/v48 .gltf fixture SIBLINGS carry
#           a ':' separator the loader has always rejected; they are
#           documentation artifacts, the container proofs ride the GLB)
#   GATE 1  the RUNTIME CELL PROBE — the v57 morph probe: the baked rows
#           (mw [64,128], the delta arrays at Q24.8, the idx fan) + the
#           blended cells at frames 1/3/5/9/10 == the hand-derived table
#           (frame 1 IS the mw-driven blend; frame 10 wraps the 9-phase
#           cycle) — against the committed liblila_c.so; PLUS the v47
#           skinblend probe still green (the standing fixtures untouched)
#   GATE 2  the DIFFERENTIAL — morph_blend joins the run_diff corpus:
#           600 frames, interpreter == C AOT == LLVM AOT
#   GATE 2b the GREEN build with the named note (the report names the
#           morph landing, the delta arrays, and the weights source)
#
# THE NEGATIVE BATTERY: the morph door's loud contract, each fire BY NAME
# (crafted .gltf payloads through the synth door, the v48 discipline):
#   - empty targets / targets not an array / a target that is not an object
#   - a target without POSITION (normal-only)
#   - target TANGENT (mirrors the base attribute's fire)
#   - target unknown attribute (COLOR_0)
#   - delta count != base POSITION count (the parallel-accessor law)
#   - a non-finite delta (the Q24.8 quantizer needs finite input)
#   - primitive 'weights' without 'targets' (malformed glTF)
#   - mesh 'weights' without any 'targets' (malformed glTF)
#   - primitive/mesh weights count != targets count (the spec's own rule)
#   - a non-finite weight ("is not a number")
#   - cross-primitive target-count drift ("ONE target list")
#   - cross-primitive weight-row drift ("ONE weight row per file")
#   - a primitive without targets in a morph file ("morphs EVERY primitive")
#   - a VALID morph glTF through the FGM1 forge door (the static-mesh
#     contract — the host importers read geometry only)
#
# Green re-runs: GATE 1 + GATE 2 twice at the end — FIRE 0 over 0.

set -u
ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
LILAC="$ROOT/compiler/target/release/lilac"
[ -x "$LILAC" ] || LILAC="$ROOT/compiler/target/debug/lilac"
[ -x "$LILAC" ] || { echo "v57_negtest: no lilac binary — run: (cd compiler && cargo build --release)"; exit 1; }
FIX="$ROOT/demo/forge_morph"
PY=python3
TMP=$(mktemp -d /tmp/lila_v57_negtest.XXXXXX)
trap 'rm -rf "$TMP"' EXIT

FIRED=0
GREEN=0
fail() { echo "v57_negtest: FAILED: $*"; exit 1; }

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
"$PY" "$ROOT/scripts/gen_v57_fixture_morph.py" --check > "$TMP/regen57.log" 2>&1 \
  || { cat "$TMP/regen57.log"; fail "v57 fixture regen mismatch"; }
pass "v57 fixture regen byte-exact (3 files)"
"$PY" "$ROOT/scripts/gen_v47_fixture_skin.py" --check > "$TMP/regen47.log" 2>&1 \
  || fail "v47 fixture regen mismatch (must be untouched by v57)"
pass "v47 fixture regen byte-exact (untouched by v57)"
"$PY" "$ROOT/scripts/gen_v48_fixture_clips.py" --check > "$TMP/regen48.log" 2>&1 \
  || fail "v48 fixture regen mismatch (must be untouched by v57)"
pass "v48 fixture regen byte-exact (untouched by v57)"
( cd "$FIX" && "$LILAC" build morph_blend.lila ) > "$TMP/b57.log" 2>&1 \
  || { cat "$TMP/b57.log"; fail "morph_blend cart build"; }
pass "the committed cart rebuilds from source (deterministic)"
# the two-container proof: the .gltf variant builds BYTE-IDENTICAL
sed 's/banner\.glb/banner.gltf/' "$FIX/morph_blend.lila" > "$FIX/_gltf_variant.lila"
( cd "$FIX" && "$LILAC" build _gltf_variant.lila -o "$TMP/gltf_variant.libyte" ) \
  > "$TMP/bg.log" 2>&1 || { cat "$TMP/bg.log"; rm -f "$FIX/_gltf_variant.lila"; fail "gltf-variant build"; }
rm -f "$FIX/_gltf_variant.lila"
cmp -s "$FIX/morph_blend.libyte" "$TMP/gltf_variant.libyte" \
  || fail ".gltf and .glb containers must build byte-identical carts"
pass ".gltf == .glb byte-identical carts (the legal data URI, exercised)"

echo "== GATE 1: the runtime cell probes (hand-derived posed cells) =="
cc -O2 -o "$TMP/morph_probe" "$ROOT/scripts/morph_probe.c" -ldl \
  || fail "v57 probe compile"
( cd "$ROOT" && "$TMP/morph_probe" . demo/forge_morph/morph_blend.libyte ) \
  > "$TMP/probe57.log" 2>&1 || { cat "$TMP/probe57.log"; fail "v57 cell probe"; }
pass "v57 morph probe ALL GREEN ($(grep -c 'ok:' "$TMP/probe57.log") checks)"
cc -O2 -o "$TMP/skinblend_probe" "$ROOT/scripts/skinblend_probe.c" -ldl \
  || fail "v47 probe compile"
( cd "$ROOT" && "$TMP/skinblend_probe" . demo/forge_skin/skin_blend.libyte ) \
  > "$TMP/probe47.log" 2>&1 || { cat "$TMP/probe47.log"; fail "v47 cell probe"; }
pass "v47 skinblend probe ALL GREEN (standing fixtures untouched)"

echo "== GATE 2: the differential (600 frames x3 tiers) =="
( cd "$ROOT" && bash scripts/run_diff.sh demo/forge_morph/morph_blend.lila 600 ) \
  > "$TMP/diff.log" 2>&1 \
  || { tail -5 "$TMP/diff.log"; fail "run_diff on the morph cart"; }
pass "morph_blend: interpreter == C AOT == LLVM AOT (600 frames)"

echo "== GATE 2b: the GREEN build with the named note =="
grep -qF "MORPH v57: 6 verts / 4 tris / 2 targets" "$TMP/b57.log" \
  && grep -qF "the morph landing — 2 target(s)" "$TMP/b57.log" \
  && grep -qF "initial weights from mesh weights" "$TMP/b57.log" \
  && grep -qF "mq_m0, mq_m1 3c/v Q-scale deltas, mq_mw 1c/t Q0.8-of-256" "$TMP/b57.log"
[ $? -eq 0 ] || { echo "  MISS   the morph landing note:"; sed 's/^/         /' "$TMP/b57.log" | head -6; fail "landing note missing"; }
pass "the report names the landing, the deltas, and the weights source"

echo "== THE NEGATIVE BATTERY (the synth door, fires BY NAME) =="
mk_gltf() { # mk_gltf <variant> — writes $TMP/<variant>.gltf
  "$PY" - "$TMP" "$1" << 'PYEOF'
import base64, json, struct, sys

tmp, variant = sys.argv[1], sys.argv[2]
# base: 3 verts on the unit triangle + flat normals + one delta buffer
verts = [(0, 0, 0), (1, 0, 0), (0, 1, 0)]
delta = [(2, 0, 0), (2, 0, 0), (2, 0, 0)]
blob = b"".join(struct.pack("<3f", *v) for v in verts)
blob += b"".join(struct.pack("<3f", 0, 0, 1) for _ in verts)
if variant == "nan_delta":
    import math
    nan_deltas = [(2.0, 0.0, 0.0), (2.0, math.nan, 0.0), (2.0, 0.0, 0.0)]
    blob += b"".join(struct.pack("<3f", *d) for d in nan_deltas)
else:
    blob += b"".join(struct.pack("<3f", *d) for d in delta)
offs = [0, 36, 72]
lens = [36, 36, 36]
dacc_count = 3
if variant == "count_lie":
    dacc_count = 2

prim_targets = None
mesh_weights = None
prim_weights = None
if variant == "empty_targets":
    prim_targets = []
elif variant == "targets_not_arr":
    prim_targets = "OBJECT"
elif variant == "target_not_obj":
    prim_targets = [5]
elif variant == "no_pos_target":
    prim_targets = [{"NORMAL": 1}]
elif variant == "tangent_target":
    prim_targets = [{"TANGENT": 2}]
elif variant == "unknown_attr":
    prim_targets = [{"COLOR_0": 2}]
elif variant == "count_lie":
    prim_targets = [{"POSITION": 2}]
elif variant == "nan_delta":
    prim_targets = [{"POSITION": 2}]
elif variant == "prim_weights_no_targets":
    prim_weights = [0.5]
elif variant == "mesh_weights_no_targets":
    mesh_weights = [0.5]
elif variant == "prim_weight_count":
    prim_targets = [{"POSITION": 2}, {"POSITION": 2}]
    prim_weights = [0.5]
elif variant == "mesh_weight_count":
    prim_targets = [{"POSITION": 2}, {"POSITION": 2}]
    mesh_weights = [0.5]
elif variant == "nan_weight":
    prim_targets = [{"POSITION": 2}, {"POSITION": 2}]
    mesh_weights = [0.5, 0.5]
elif variant == "prim_weights_ok":
    prim_targets = [{"POSITION": 2}, {"POSITION": 2}]
    prim_weights = [0.5, 0.5]

doc = {
    "asset": {"version": "2.0", "generator": "v57_negtest"},
    "buffers": [{"byteLength": len(blob),
                 "uri": "data:application/octet-stream;base64,"
                        + base64.b64encode(blob).decode()}],
    "bufferViews": [
        {"buffer": 0, "byteOffset": offs[0], "byteLength": lens[0]},
        {"buffer": 0, "byteOffset": offs[1], "byteLength": lens[1]},
        {"buffer": 0, "byteOffset": offs[2], "byteLength": lens[2]},
    ],
    "accessors": [
        {"bufferView": 0, "componentType": 5126, "count": 3, "type": "VEC3"},
        {"bufferView": 1, "componentType": 5126, "count": 3, "type": "VEC3"},
        {"bufferView": 2, "componentType": 5126, "count": dacc_count, "type": "VEC3"},
    ],
}
prim = {"mode": 4, "attributes": {"POSITION": 0, "NORMAL": 1}}
if prim_weights is not None:
    prim["weights"] = prim_weights
if prim_targets is not None:
    prim["targets"] = prim_targets
mesh = {"name": "M", "primitives": [prim]}
if mesh_weights is not None:
    mesh["weights"] = mesh_weights
doc["meshes"] = [mesh]
out = json.dumps(doc, separators=(",", ":"), sort_keys=True)
if variant == "targets_not_arr":
    out = out.replace('"targets":[]', '"targets":{}')
if variant == "target_not_obj":
    out = out.replace('"targets":[5]', '"targets":[5]')
if variant == "nan_weight":
    out = out.replace('"weights":[0.5,0.5]', '"weights":[null,0.5]')
open(tmp + "/" + variant + ".gltf", "w").write(out)
PYEOF
}

# the cross-primitive variants need a bespoke doc (two primitives)
mk_two_prim() { # mk_two_prim <variant>
  "$PY" - "$TMP" "$1" << 'PYEOF'
import base64, json, struct, sys
tmp, variant = sys.argv[1], sys.argv[2]
verts = [(0, 0, 0), (1, 0, 0), (0, 1, 0)]
blob = b"".join(struct.pack("<3f", *v) for v in verts)
blob += b"".join(struct.pack("<3f", 0, 0, 1) for _ in verts)
blob += b"".join(struct.pack("<3f", 2, 0, 0) for _ in verts)
doc = {
    "asset": {"version": "2.0", "generator": "v57_negtest"},
    "buffers": [{"byteLength": len(blob),
                 "uri": "data:application/octet-stream;base64,"
                        + base64.b64encode(blob).decode()}],
    "bufferViews": [
        {"buffer": 0, "byteOffset": 0, "byteLength": 36},
        {"buffer": 0, "byteOffset": 36, "byteLength": 36},
        {"buffer": 0, "byteOffset": 72, "byteLength": 36},
    ],
    "accessors": [
        {"bufferView": 0, "componentType": 5126, "count": 3, "type": "VEC3"},
        {"bufferView": 1, "componentType": 5126, "count": 3, "type": "VEC3"},
        {"bufferView": 2, "componentType": 5126, "count": 3, "type": "VEC3"},
    ],
}
p0 = {"mode": 4, "attributes": {"POSITION": 0, "NORMAL": 1}}
p1 = {"mode": 4, "attributes": {"POSITION": 0, "NORMAL": 1}}
if variant == "target_drift":
    p0["targets"] = [{"POSITION": 2}]
    p1["targets"] = [{"POSITION": 2}, {"POSITION": 2}]
elif variant == "weight_drift":
    p0["targets"] = [{"POSITION": 2}, {"POSITION": 2}]
    p0["weights"] = [0.5, 0.5]
    p1["targets"] = [{"POSITION": 2}, {"POSITION": 2}]
    p1["weights"] = [1.0, 0.0]
elif variant == "prim_hole":
    p0["targets"] = [{"POSITION": 2}]
doc["meshes"] = [{"name": "M", "primitives": [p0, p1]}]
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

for v in empty_targets targets_not_arr target_not_obj no_pos_target \
         tangent_target unknown_attr count_lie nan_delta \
         prim_weights_no_targets mesh_weights_no_targets \
         prim_weight_count mesh_weight_count nan_weight; do
  mk_gltf "$v"
  write_cart "$TMP/$v.lila" "$TMP/$v.gltf"
  ( cd "$TMP" && "$LILAC" build "$v.lila" ) > "$TMP/$v.err" 2>&1
done
for v in target_drift weight_drift prim_hole; do
  mk_two_prim "$v"
  write_cart "$TMP/$v.lila" "$TMP/$v.gltf"
  ( cd "$TMP" && "$LILAC" build "$v.lila" ) > "$TMP/$v.err" 2>&1
done

fire "empty targets" "'targets' is empty" "$TMP/empty_targets.err"
fire "targets not an array" "'targets' is not an array" "$TMP/targets_not_arr.err"
fire "target not an object" "targets[0] is not an object" "$TMP/target_not_obj.err"
fire "target without POSITION" "targets[0] carries no POSITION" "$TMP/no_pos_target.err"
fire "target TANGENT" "targets[0] TANGENT is not claimed" "$TMP/tangent_target.err"
fire "target unknown attribute" "targets[0] attribute 'COLOR_0' is not claimed" "$TMP/unknown_attr.err"
fire "delta count lie" "!= base POSITION count 3" "$TMP/count_lie.err"
fire "non-finite delta" "non-finite delta" "$TMP/nan_delta.err"
fire "primitive weights without targets" "primitive 'weights' without 'targets'" "$TMP/prim_weights_no_targets.err"
fire "mesh weights without targets" "mesh 'weights' without any 'targets'" "$TMP/mesh_weights_no_targets.err"
fire "primitive weights count lie" "1 primitive weights != 2 morph targets" "$TMP/prim_weight_count.err"
fire "mesh weights count lie" "mesh weights count 1 != 2 morph targets" "$TMP/mesh_weight_count.err"
fire "non-finite weight" "weights[0] is not a number" "$TMP/nan_weight.err"
fire "cross-primitive target drift" "ONE target list" "$TMP/target_drift.err"
fire "cross-primitive weight drift" "ONE weight row per file" "$TMP/weight_drift.err"
fire "primitive hole in a morph file" "morphs EVERY primitive" "$TMP/prim_hole.err"

echo "== FGM1 DOOR FIRE (a valid morph glTF stays STATIC) =="
mkdir -p "$TMP/forgebad"
cp "$FIX/banner.glb" "$TMP/forgebad/"
cat > "$TMP/forgebad/assets.lilaforge" <<'EOF'
mesh Banner = banner.glb
EOF
cat > "$TMP/forgebad/forged.lila" <<'EOF'
game { title: "F"  width: 64  height: 64 }
fn init() { }
fn update() { }
EOF
( cd "$TMP/forgebad" && "$LILAC" forge forged.lila --assets assets.lilaforge \
    > forge.err 2>&1 )
fire "valid morph through the FGM1 door" "the FGM1 forge door imports STATIC meshes" "$TMP/forgebad/forge.err"

echo "== GREEN re-runs x2 (FIRE 0 over 0) =="
for round in 1 2; do
  ( cd "$ROOT" && "$TMP/morph_probe" . demo/forge_morph/morph_blend.libyte ) \
    > "$TMP/probe$round.log" 2>&1 || fail "probe round $round"
  pass "morph cell probe round $round"
  ( cd "$ROOT" && bash scripts/run_diff.sh demo/forge_morph/morph_blend.lila 600 ) \
    > "$TMP/diff$round.log" 2>&1 || fail "diff round $round"
  pass "differential round $round"
done

echo ""
echo "v57_negtest: FIRE $FIRED, gates $GREEN — ALL GREEN"
