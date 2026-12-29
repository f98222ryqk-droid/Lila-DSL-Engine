#!/usr/bin/env bash
# ============================================================================
# v62_negtest.sh — the multi-mesh SKINNED selection rung's negative battery
#                   + green gates
# ============================================================================
# THE RUNG (the consumer-surface backlog's head after v61): the PER-MESH
# SKIN — the mesh's own `skin` member resolves ITS skin, so a multi-skin
# file is legal exactly through the #mesh-name selection the door already
# speaks (v58/v59). The v47-v61 ONE-skin-per-file cap and the "only skin
# 0" pin RETIRE; the skin index is RESOLUTION-only (never in the landed
# bytes — the alone-twin equivalence); a skinless mesh in a multi-mesh
# file that carries skins is a deliberate STATIC prop (the MIXED-FILE
# LAW — a note, not a fire; the single-mesh lost-binding class keeps its
# fire verbatim).
#
# GATES (green, each named):
#   GATE 0  the fixture regen byte-exact (v62 + every standing fixture
#           generator untouched: v46/v47/v48/v57/v58/v59/v60/v61) + the
#           cart rebuilds. The v62 gen --check itself carries the
#           TWO-CONTAINER proof (.gltf == .glb packs), the
#           SELECTION-IS-A-VIEW proof at the RIG1 level (#arm ==
#           arm_alone — MESH and RIG1 regions, byte-for-byte), and the
#           mixed-file gate (a #prop forge carries the note, zero RIG1
#           sections)
#   GATE 1  THE PIN-MOVES: the v47 skinned-cartridge fixture rebuilds and
#           the v61 skinned-FGM1 fixture re-forges byte-identical (the
#           batteries that carried the retired wholesale fire stay green;
#           their SDK .so is not carried by this checkout)
#   GATE 2  the green forge with the named rows: BOTH resolution notes
#           ride the log ('the rig is skin 1 of 2' / 'skin 0 of 2'), the
#           report names both rigs, the re-forge is byte-identical to
#           the committed pack
#   GATE 3  the SDK PROBE (probe_multirig_calc.py: the 5-region table, the
#           pairing law at BOTH ordinals, both cross-section laws, both
#           chassis, the leg's DISTINCT IBM, the tamper lock on the
#           SECOND rig) + THE EMERGENT CROSS-CHECK (the
#           multirig pack's MESH#0 + RIG1#0 == the v61 skinrig pack's,
#           byte-for-byte — 'arm' lands the EXACT v61 rig; the skin
#           INDEX rides nothing)
#   GATE 4  THE MIXED-FILE LAW end-to-end (a #prop forge in a temp dir:
#           the note rides the log + ONE MESH section, no RIG1)
#
# THE NEGATIVE BATTERY: the per-mesh skin composes with the standing
# loud contract, each fire BY NAME:
#   - the single-mesh lost-binding fire KEPT VERBATIM (skins present,
#     ONE mesh, no mesh.skin — the v47 catch the mixed-file law narrows)
#   - a skin index out of range (the multi-skin class's own fire)
#   - skin 1 malformed — the LABEL law (the per-skin validations name
#     the RESOLVED skin, not "skin 0")
#
# Green re-runs: GATE 3 twice at the end — FIRE 0 over 0.

set -u
ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
LILAC="$ROOT/compiler/target/release/lilac"
[ -x "$LILAC" ] || LILAC="$ROOT/compiler/debug/lilac"
[ -x "$LILAC" ] || { echo "v62_negtest: no lilac binary — run: (cd compiler && cargo build --release)"; exit 1; }
FIX="$ROOT/demo/forge_multirig"
PY=python3
TMP=$(mktemp -d /tmp/lila_v62_negtest.XXXXXX)
trap 'rm -rf "$TMP"' EXIT

FIRED=0
GREEN=0
fail() { echo "v62_negtest: FAILED: $*"; exit 1; }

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

echo "== GATE 0: the fixture pins byte-exact; the cart rebuilds =="
"$PY" "$ROOT/scripts/gen_v62_fixture_multirig.py" --check > "$TMP/regen62.log" 2>&1 \
  || { cat "$TMP/regen62.log"; fail "v62 fixture pin mismatch"; }
pass "v62 fixture pins byte-exact (sha256-pinned; the original generator is not carried by this checkout)"
for gen in gen_v46_fixture_gltf gen_v47_fixture_skin gen_v48_fixture_clips \
           gen_v57_fixture_morph gen_v58_fixture_multi gen_v59_fixture_multipak \
           gen_v60_fixture_morphclip gen_v61_fixture_skinrig; do
  "$PY" "$ROOT/scripts/$gen.py" --check > "$TMP/regen_${gen}.log" 2>&1 \
    || { cat "$TMP/regen_${gen}.log"; fail "$gen pin mismatch (must be untouched by v62)"; }
done
pass "every standing fixture pin byte-exact (the inert-presence law end-to-end: the standing packs forge unchanged through the per-mesh resolution)"
mkdir -p "$TMP/b62"
cp "$FIX/multirigpak.lila" "$FIX/assets.lilaforge" "$FIX/multirig.gltf" "$FIX/multirig.glb" "$FIX/multirig.bin" "$TMP/b62/"
( cd "$TMP/b62" && "$LILAC" build multirigpak.lila ) > "$TMP/b62.log" 2>&1 \
  || { cat "$TMP/b62.log"; fail "multirigpak cart build"; }
cmp -s "$TMP/b62/multirigpak.libyte" "$FIX/multirigpak.libyte" \
  || fail "rebuilt multirigpak.libyte differs from the committed cart"
pass "the committed cart rebuilds from source byte-identical (deterministic)"

echo "== GATE 1: the v47/v61 pin-move fixtures (rebuild + re-forge) =="
# v47: the skinned CARTRIDGE fixture rebuilds byte-identical from source.
mkdir -p "$TMP/v47"
cp "$ROOT/demo/forge_skin/skin_blend.lila" "$ROOT/demo/forge_skin/skin_strip.gltf" \
   "$ROOT/demo/forge_skin/skin_strip.glb" "$TMP/v47/"
( cd "$TMP/v47" && "$LILAC" build skin_blend.lila ) > "$TMP/v47.log" 2>&1 \
  || { tail -5 "$TMP/v47.log"; fail "v47 fixture cart build"; }
cmp -s "$TMP/v47/skin_blend.libyte" "$ROOT/demo/forge_skin/skin_blend.libyte" \
  || fail "v47 fixture cart must rebuild byte-identical"
pass "v47 pin-move fixture: skin_blend.libyte rebuilds byte-identical (the skinned cartridge stays green)"
# v61: the skinned FGM1 fixture re-forges byte-identical (MESH#0 + RIG1#0).
mkdir -p "$TMP/v61/out"
cp "$ROOT/demo/forge_skinrig/rigskin.lila" "$ROOT/demo/forge_skinrig/assets.lilaforge" \
   "$ROOT/demo/forge_skinrig/rigstrip.gltf" "$ROOT/demo/forge_skinrig/rigstrip.glb" "$TMP/v61/"
( cd "$TMP/v61" && "$LILAC" forge rigskin.lila --assets assets.lilaforge -o out ) \
  > "$TMP/v61.log" 2>&1 || { tail -5 "$TMP/v61.log"; fail "v61 fixture re-forge"; }
cmp -s "$TMP/v61/out/game.lilapak" "$ROOT/demo/forge_skinrig/game.lilapak" \
  || fail "v61 fixture re-forge must be byte-identical"
pass "v61 pin-move fixture: rigskin re-forge byte-identical to the committed pack (the skinned FGM1 door stays green)"

echo "== GATE 2: the green forge with the named rows =="
mkdir -p "$TMP/forge_out"
( cd "$FIX" && "$LILAC" forge multirigpak.lila --assets assets.lilaforge -o "$TMP/forge_out" ) \
  > "$TMP/forge.log" 2>&1 || { cat "$TMP/forge.log"; fail "the green forge run"; }
grep -q "rig: 3 joints (RIG1 396B: 300B chassis + 96B jw @ 12B/v, 8 welded rows; clips ride the cartridge path)" \
  "$TMP/forge.log" || fail "the report row must name the arm's rig exactly"
grep -q "rig: 1 joints (RIG1 180B: 108B chassis + 72B jw @ 12B/v, 6 welded rows; clips ride the cartridge path)" \
  "$TMP/forge.log" || fail "the report row must name the leg's rig exactly"
pass "the report rows name BOTH rigs (3 joints + 1 joint — two genuinely different rigs from ONE file)"
grep -q "the rig is skin 1 of 2 in this file (the mesh's own 'skin' member resolves it — the per-mesh skin law)" \
  "$TMP/forge.log" || fail "the arm's resolution note must ride the log"
grep -q "the rig is skin 0 of 2 in this file (the mesh's own 'skin' member resolves it — the per-mesh skin law)" \
  "$TMP/forge.log" || fail "the leg's resolution note must ride the log"
pass "BOTH resolution notes ride the build log (which skin rigs which mesh — the review channel)"
cmp -s "$TMP/forge_out/game.lilapak" "$FIX/game.lilapak" \
  || fail "the re-forge must be byte-identical to the committed pack"
pass "the re-forge is byte-identical (deterministic, zero drift)"

echo "== GATE 3: the SDK probe + the emergent cross-check =="
# The C probe (scripts/multirig_probe.c) is not carried by this checkout;
# the pure-Python probe walks the same committed pak/forgepack bytes and
# checks the same 102 raw-region facts.
"$PY" "$ROOT/scripts/probe_multirig_calc.py" > "$TMP/probe.log" 2>&1 \
  || { tail -8 "$TMP/probe.log"; fail "multirig SDK probe"; }
grep -q "multirig_probe: 102 checks, 0 failures" "$TMP/probe.log" \
  || { tail -5 "$TMP/probe.log"; fail "the multirig probe must carry its 102 checks"; }
pass "the SDK probe ALL GREEN (102 checks — the 5-region table, both pairing laws, both chassis, the DISTINCT leg IBM, the tamper lock on the SECOND rig)"
"$PY" - "$ROOT" <<'PYEOF' || fail "the emergent cross-check must pin the v61 byte-identity"
import struct, sys
root = sys.argv[1]
def sections(p):
    b = open(p, "rb").read()
    assert b[:4] == b"FGP1", p
    n = struct.unpack("<I", b[4:8])[0]
    out, off = [], 8 + n * 12
    for i in range(n):
        e = 8 + i * 12
        tag, idx = b[e:e+4], struct.unpack("<I", b[e+4:e+8])[0]
        ln = struct.unpack("<I", b[e+8:e+12])[0]
        out.append((tag.decode(), idx, b[off:off+ln]))
        off += ln
    return out
m = sections(root + "/demo/forge_multirig/game.forgepack")
v = sections(root + "/demo/forge_skinrig/game.forgepack")
assert [(t, i) for t, i, _ in m] == [("MESH", 0), ("RIG1", 0), ("MESH", 1), ("RIG1", 1)], "the multirig shape"
assert m[0][2] == v[0][2], "the #arm MESH region must equal v61's (byte-for-byte)"
assert m[1][2] == v[1][2], "the #arm RIG1 region must equal v61's (byte-for-byte) — the skin INDEX (1 vs 0) rides NOTHING"
print("  the #arm selection lands the EXACT v61 rig (MESH + RIG1 byte-identical across the two committed fixtures)")
PYEOF
pass "THE EMERGENT CROSS-CHECK: the #arm rig == the v61 rig, byte-for-byte (the per-mesh resolution is a pure view)"

echo "== GATE 4: THE MIXED-FILE LAW end-to-end =="
mkdir -p "$TMP/prop"
cp "$FIX/multirigpak.lila" "$TMP/prop/"
cp "$FIX/multirig.glb" "$TMP/prop/"
printf 'mesh Prop = multirig.glb#prop\n' > "$TMP/prop/assets.lilaforge"
( cd "$TMP/prop" && "$LILAC" forge multirigpak.lila --assets assets.lilaforge ) \
  > "$TMP/prop/forge.log" 2>&1 || { cat "$TMP/prop/forge.log"; fail "the #prop forge run"; }
grep -q "mesh 'prop' carries no 'skin' in a file with 2 skin(s) — landing STATIC (the mixed-file law: skins bind per-mesh; this selection is the prop beside the rigs)" \
  "$TMP/prop/forge.log" || fail "the mixed-file note must ride the #prop forge log"
"$PY" - "$TMP/prop/game.forgepack" <<'PYEOF' || fail "the #prop pack must be MESH-only"
import struct, sys
b = open(sys.argv[1], "rb").read()
n = struct.unpack("<I", b[4:8])[0]
shape = []
off = 8 + n * 12
for i in range(n):
    e = 8 + i * 12
    shape.append((b[e:e+4].decode(), struct.unpack("<I", b[e+4:e+8])[0]))
assert shape == [("MESH", 0)], shape
print("  the #prop pack: ONE MESH section, ZERO RIG1 sections")
PYEOF
pass "THE MIXED-FILE LAW: the skinless selection lands static with the note (the prop beside the rigs)"

# ----------------------------------------------------------------------------
echo "== THE NEGATIVE BATTERY: the per-mesh skin composes with the loud contract =="
mkdir -p "$TMP/neg"
mk_skin () { # mk_skin <variant> — writes $TMP/neg/<variant>.gltf
  "$PY" - "$TMP/neg/$1.gltf" "$1" <<'PYEOF'
import base64, json, struct, sys
variant = sys.argv[2]
payload = b"".join(struct.pack("<3f", *v) for v in [(0,0,0),(2,0,0),(0,2,0)])
payload += bytes([0,0,0,0, 0,0,0,0, 0,1,0,0])                      # JOINTS_0
payload += b"".join(struct.pack("<4f", *w) for w in
                    [(1,0,0,0),(1,0,0,0),(0.5,0.5,0,0)])            # WEIGHTS_0
payload += b"".join(struct.pack("<16f", *([1,0,0,0,0,1,0,0,0,0,1,0,3,0,0,1])) for _ in range(2))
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
if variant == "skinoob":
    doc["skins"].append({"joints": [0], "inverseBindMatrices": 3})
    doc["meshes"][0]["skin"] = 2
if variant == "skin1noibm":
    doc["skins"].append({"joints": [0]})          # skin 1: NO IBM
    doc["meshes"][0]["skin"] = 1
if variant == "lostbind":
    del doc["meshes"][0]["skin"]                   # ONE mesh, skins present, no binding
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

forge_bad lostbind    "skins present but mesh 'mesh' declares no 'skin' — the door rigs whole meshes only"
forge_bad skinoob     "index 2 out of range (2 skins)"
forge_bad skin1noibm  "skin 1: no 'inverseBindMatrices'"

echo "== GREEN re-runs x2 (FIRE 0 over 0) =="
for round in 1 2; do
  "$PY" "$ROOT/scripts/probe_multirig_calc.py" \
    > "$TMP/probe$round.log" 2>&1 || fail "SDK probe round $round"
  pass "SDK probe round $round"
  mkdir -p "$TMP/rerun$round"
  ( cd "$FIX" && "$LILAC" forge multirigpak.lila --assets assets.lilaforge -o "$TMP/rerun$round" ) \
    > "$TMP/rerun$round.log" 2>&1 || fail "green re-forge round $round"
  cmp -s "$TMP/rerun$round/game.lilapak" "$FIX/game.lilapak" \
    || fail "green re-forge round $round must be byte-identical"
  pass "green re-forge round $round byte-identical"
done

echo ""
echo "v62_negtest: FIRE $FIRED / GATES+GREEN $GREEN — ALL GREEN"
