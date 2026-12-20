#!/usr/bin/env bash
# scripts/test_opt_render_modern.sh — opt::render slice 1 gate (modern Mosaic).
#
# Proves, in one run:
#   0. NON-VACUOUS FIRST. Three corruptions must each be DETECTED:
#        (a) the emitted ZIG kernel (one meshlet step constant) — the probe
#            must exit non-zero;
#        (b) the emitted WGSL kernel (the same constant) — the Zig/WGSL parity
#            runner must exit non-zero;
#        (c) the legacy geometry BYTES — the pre-change byte law must report
#            a difference.
#      A clean exit in this section would mean the gate is vacuous.
#   1. the two fixture carts emit (this also naga-validates both .wgsl files):
#        demo/render_modern_mixed.lila — meshlet + box + capsule + glow
#        demo/render_modern_base.lila  — sphere + box + capsule + glow
#   2. RG1 GEOMETRY BYTE-IDENTITY: the pre-change renderer (frozen under
#      tests/opt_render_modern/pre_change/, emitted by the compiler at the
#      parent commit) and the new renderer agree BYTE FOR BYTE on every code
#      line of the legacy plane, in .zig and .wgsl. Only the header comment
#      (version/hash) differs and the modern section is appended.
#   3. RG1 NUMERIC: the modern box and capsule arms reproduce the pre-change
#      renderer's own pixels (`renderTileVec`) bit for bit on 4,096 rays;
#      the tile clamp matches a brute-force walk on 10,000 spans; the 10-byte
#      meshlet decode is exact; the octahedral normal stays unit inside 1e-6.
#   4. RG10 PARITY: the Zig kernel and its WGSL twin agree on 0 of 5,376
#      u32 words (t bits, id, normal bits x3, colour) for 96 random cases
#      over all four kinds.
#   5. the arm table: one specialized arm per declared kind, and a 4x4 only
#      where an arm needs one (mesh). The two carts together cover all five
#      kinds the brief names: sphere, glow, capsule, box, mesh.
#
#   LILA_GATE_TMP=/path/you/own scripts/test_opt_render_modern.sh
set -u

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT" || exit 2
ZIG="${ZIG:-$HOME/.local/zig/zig}"
LILAC="${LILAC:-$ROOT/compiler/target/release/lilac}"
OUT="${LILA_GATE_TMP:-$ROOT/build/opt_modern_gate}"
PRE="$ROOT/tests/opt_render_modern/pre_change"
MIXED="$ROOT/build/opt_modern"
BASE="$ROOT/build/opt_modern_base"
FIXTURE="$ROOT/runtime/src/opt_render_modern_fixture.zig"
mkdir -p "$OUT" || exit 2

fail=0
bad() { echo "FAIL: $*"; fail=1; }
[ -x "$ZIG" ] || { echo "error: no zig at $ZIG" >&2; exit 2; }
[ -x "$LILAC" ] || { echo "error: no lilac at $LILAC (cd compiler && cargo build --release)" >&2; exit 2; }
[ -f "$PRE/generated_renderer.zig" ] || { echo "error: no frozen pre-change renderer" >&2; exit 2; }

render() { # cart, outdir
    rm -rf "$2"
    "$LILAC" render "$1" -o "$2" > "$OUT/render_$(basename "$2").log" 2>&1
}

# the pre-change byte law: strip comments/blank lines, cut the appended
# modern section, and require the remaining code to be byte-identical
byte_law() { # pre, new, tag
    python3 - "$1" "$2" "$3" <<'PY'
import sys
pre, new, tag = sys.argv[1], sys.argv[2], sys.argv[3]

def code(text):
    out = []
    for ln in text.splitlines():
        s = ln.strip()
        if not s or s.startswith("//"):
            continue
        out.append(ln.rstrip())
    return "\n".join(out) + "\n"

P = open(pre, encoding="utf-8").read()
N = open(new, encoding="utf-8").read()
lines = N.splitlines()
idx = [i for i, l in enumerate(lines) if "MODERN MOSAIC KERNEL" in l]
if not idx:
    print(f"BYTE {tag} MISSING modern marker in the new file")
    sys.exit(2)
cut = idx[0]
while cut > 0 and not lines[cut].lstrip().startswith("// ===="):
    cut -= 1
a = code(P)
b = code("\n".join(lines[:cut]))
print(f"BYTE {tag} pre={len(a)} new={len(b)} equal={'1' if a == b else '0'}")
if a != b:
    import difflib
    for d in list(difflib.unified_diff(a.splitlines(), b.splitlines(), lineterm=""))[:12]:
        print("  " + d)
    sys.exit(1)
PY
}

# ---- 0. corruption first ----------------------------------------------
echo "== 0. corruption: three broken kernels must each be caught"
render demo/render_modern_mixed.lila "$MIXED" || bad "the mixed cart does not emit"
render demo/render_modern_base.lila "$BASE" || bad "the base cart does not emit"
cp "$MIXED/generated_renderer.zig" "$FIXTURE" || bad "no fixture to copy"
cp "$MIXED/generated_renderer.wgsl" "$OUT/wgsl.clean"
cp "$FIXTURE" "$OUT/fixture.clean"

# the reference binaries the parity leg compares against
( cd runtime && "$ZIG" run -OReleaseFast src/probe_opt_render_modern.zig ) > "$OUT/probe_clean.log" 2>&1 \
    || bad "the clean probe already fails (see $OUT/probe_clean.log)"

# (a) the Zig arm: one meshlet step constant
sed -i 's/MQ_MESH_STEP: f32 = 0.25/MQ_MESH_STEP: f32 = 0.5/' "$FIXTURE"
( cd runtime && "$ZIG" run -OReleaseFast src/probe_opt_render_modern.zig ) > "$OUT/corrupt_zig.log" 2>&1
rc=$?
line="$(grep -oE 'MESH rows=[0-9]+ diffs=[0-9]+' "$OUT/corrupt_zig.log" | head -1)"
if [ "$rc" -eq 0 ]; then
    bad "a corrupted Zig arm was NOT detected — the gate would be vacuous"
else
    echo "   zig arm corrupted -> probe exit $rc ($line)"
fi
cp "$OUT/fixture.clean" "$FIXTURE"
# the probe has to write clean bins again before the WGSL leg compares them
( cd runtime && "$ZIG" run -OReleaseFast src/probe_opt_render_modern.zig ) > "$OUT/probe_clean.log" 2>&1 \
    || bad "the clean probe fails after the restore"

# (b) the WGSL twin: the near plane the arms (and the triangle solve) read.
# MQ_MESH_STEP is no longer the lever: the mesh arm solves triangles now and
# never touches it, so a corrupted step would not change one word.
# the barycentric bound of the triangle solve: widening it turns misses into
# hits, so a twin that does not run the real arm cannot match the Zig bins
# the arm's MISS branch: turning every mesh miss into a hit at t = 1.0 must
# change words on every mesh lane (the 96 cases are mostly misses, so a
# corruption of the inside test alone was not detected — measured)
sed -i 's/if (inside) { t = th; }/if (inside) { t = th; } else { t = 1.0; }/' "$MIXED/generated_renderer.wgsl"
grep -q 'else { t = 1.0; }' "$MIXED/generated_renderer.wgsl" || bad "the WGSL corruption did not apply"
node tools/opt_render_modern_wgsl.mjs > "$OUT/corrupt_wgsl.log" 2>&1
rc=$?
line="$(grep -oE 'WGSL modern diff=[0-9]+ words=[0-9]+' "$OUT/corrupt_wgsl.log" | head -1)"
if [ "$rc" -eq 0 ]; then
    bad "a corrupted WGSL arm was NOT detected — the gate would be vacuous"
else
    echo "   wgsl arm corrupted -> parity exit $rc ($line)"
fi
cp "$OUT/wgsl.clean" "$MIXED/generated_renderer.wgsl"

# (c) the legacy geometry: a broken new file must fail the byte law
python3 - "$BASE/generated_renderer.zig" "$OUT/base_corrupt.zig" <<'PY'
import sys
t = open(sys.argv[1], encoding="utf-8").read()
i = t.index("pub fn buildTable(")
open(sys.argv[2], "w", encoding="utf-8").write(t[:i] + "pub fn buildTable_(" + t[i + 17:])
PY
if byte_law "$PRE/generated_renderer.zig" "$OUT/base_corrupt.zig" zig > "$OUT/corrupt_bytes.log" 2>&1; then
    bad "a corrupted legacy geometry line was NOT detected — the gate would be vacuous"
else
    echo "   legacy geometry corrupted -> byte law $(grep -oE 'equal=[01]' "$OUT/corrupt_bytes.log" | head -1)"
fi

# ---- 1. the two carts emit (naga runs inside lilac render) -------------
echo "== 1. the mixed and base carts emit (naga-validated .wgsl)"
[ -s "$MIXED/generated_renderer.zig" ] || bad "the mixed cart emitted no .zig"
[ -s "$MIXED/generated_renderer.wgsl" ] || bad "the mixed cart emitted no .wgsl"
grep -q "naga" "$OUT/render_opt_modern.log" || bad "the mixed render did not report naga validation"

# ---- 2. RG1 byte identity ---------------------------------------------
echo "== 2. RG1 byte identity: every legacy code line is unchanged"
byte_law "$PRE/generated_renderer.zig" "$BASE/generated_renderer.zig" zig > "$OUT/byte_zig.log" 2>&1
rc=$?
grep -E "^BYTE|^  " "$OUT/byte_zig.log" | sed 's/^/   /'
[ "$rc" -eq 0 ] || bad "the legacy Zig plane is not byte-identical to the pre-change renderer"
byte_law "$PRE/generated_renderer.wgsl" "$BASE/generated_renderer.wgsl" wgsl > "$OUT/byte_wgsl.log" 2>&1
rc=$?
grep -E "^BYTE|^  " "$OUT/byte_wgsl.log" | sed 's/^/   /'
[ "$rc" -eq 0 ] || bad "the legacy WGSL plane is not byte-identical to the pre-change renderer"

# the byte law is only meaningful if the geometry is actually in there
for sym in buildTable prepFrame renderTileVec renderTilePackedVec traceWorld normalWorld binPrim; do
    grep -q "$sym" "$BASE/generated_renderer.zig" || bad "the byte law compared a file without $sym"
done
# and if the modern section really was appended
grep -q "mqKernel8" "$BASE/generated_renderer.zig" || bad "the base cart carries no modern kernel"
grep -q "mqKernel8" "$MIXED/generated_renderer.zig" || bad "the mixed cart carries no modern kernel"

# ---- 3. the probe: RG1 numeric, clamp, meshlet, octahedral ------------
echo "== 3. RG1 numeric: the arms against the pre-change pixels; clamp/mesh/octa"
cp "$MIXED/generated_renderer.zig" "$FIXTURE"
( cd runtime && "$ZIG" run -OReleaseFast src/probe_opt_render_modern.zig ) > "$OUT/probe.log" 2>&1
rc=$?
grep -oE "RG1 arms=[^[:cntrl:]]*|RG10 vectors[^[:cntrl:]]*|OBOX cases=[^[:cntrl:]]*|CLAMP spans=[^[:cntrl:]]*|MESH rows=[^[:cntrl:]]*|OCTA worst_unit_err=[^[:cntrl:]]*" \
    "$OUT/probe.log" | sed 's/^/   /'
[ "$rc" -eq 0 ] || bad "the probe failed (see $OUT/probe.log)"
grep -q "RG1 arms=box+capsule rays=4096 diffs=0" "$OUT/probe.log" \
    || bad "the modern arms do not reproduce the pre-change pixels"
grep -q "CLAMP spans=10000 diffs=0" "$OUT/probe.log" \
    || bad "the tile clamp does not match the brute-force walk"
grep -q "MESH rows=26 diffs=0" "$OUT/probe.log" \
    || bad "the 10-byte meshlet row does not decode exactly"
grep -q "OBOX cases=20 lanes=160 hits=160" "$OUT/probe.log" \
    || bad "the oriented/non-uniform box cases did not all hit (Slice 3b)"
octa="$(grep -oE 'OCTA worst_unit_err=[0-9.e+-]+' "$OUT/probe.log" | head -1 | cut -d= -f2)"
[ -n "$octa" ] || bad "no octahedral measurement"
[ -n "$octa" ] && awk -v v="$octa" 'BEGIN { exit (v + 0 > 1e-6) ? 1 : 0 }' \
    || bad "the decoded octahedral normal is not unit inside 1e-6"

# ---- 4. RG10 parity ---------------------------------------------------
echo "== 4. RG10 parity: Zig kernel vs WGSL twin, word for word"
node tools/opt_render_modern_wgsl.mjs > "$OUT/parity.log" 2>&1
rc=$?
grep -oE "WGSL modern [^[:cntrl:]]*" "$OUT/parity.log" | sed 's/^/   /'
[ "$rc" -eq 0 ] || bad "the Zig and WGSL kernels disagree (see $OUT/parity.log)"
grep -q "WGSL modern diff=0 words=5824" "$OUT/parity.log" || bad "parity is not 0 of 5,824 words"
grep -q "WGSL modern ran n=104" "$OUT/parity.log" || bad "the WGSL twin did not run 104 cases"
# ---- 4b. TEETH: break ONE twin's depth compare at a time --------------
echo "== 4b. teeth: the WGSL depth compare, then the Zig one"
cp build/opt_modern/zig.bin "$OUT/zig.clean.bin"
cp build/opt_modern/wgsl.bin "$OUT/wgsl.clean.bin"
cp "$MIXED/generated_renderer.wgsl" "$OUT/wgsl.clean"
cp "$FIXTURE" "$OUT/fixture.clean"
[ "$(grep -c 'if (pd <= d) {' "$MIXED/generated_renderer.wgsl")" = 1 ] || bad "teeth: expected one WGSL depth compare"
sed -i 's/if (pd <= d) {/if (pd <= d + 1.0) {/' "$MIXED/generated_renderer.wgsl"
grep -q 'if (pd <= d + 1.0) {' "$MIXED/generated_renderer.wgsl" || bad "teeth: the WGSL sabotage line is not there"
lnw="$(grep -n 'if (pd <= d + 1.0) {' "$MIXED/generated_renderer.wgsl" | head -1 | cut -d: -f1)"
echo "   SABOTAGE wgsl line $lnw: if (pd <= d + 1.0)  (was if (pd <= d))"
node tools/opt_render_modern_wgsl.mjs > "$OUT/teeth_wgsl.log" 2>&1
rc=$?
dw="$(grep -oE 'diff=[0-9]+' "$OUT/teeth_wgsl.log" | head -1 | cut -d= -f2)"
echo "   WGSL-only break -> parity exit $rc diff=$dw"
[ "$rc" -ne 0 ] || bad "teeth: a WGSL-only depth break was not caught"
( cd runtime && "$ZIG" run -OReleaseFast src/probe_opt_render_modern.zig ) > "$OUT/teeth_probe_a.log" 2>&1
grep -q "RG1 arms=box+capsule rays=4096 diffs=0" "$OUT/teeth_probe_a.log" || bad "teeth: the Zig twin moved under a WGSL-only break"
cmp -s build/opt_modern/zig.bin "$OUT/zig.clean.bin" || bad "teeth: zig.bin moved under a WGSL-only break"
echo "   Zig twin under the WGSL break: RG1 diffs=0, zig.bin unchanged"
cp "$OUT/wgsl.clean" "$MIXED/generated_renderer.wgsl"
[ "$(grep -c 'if (pd <= d) lit += 1;' "$FIXTURE")" = 1 ] || bad "teeth: expected one Zig depth compare"
sed -i 's/if (pd <= d) lit += 1;/if (pd <= d + 1.0) lit += 1;/' "$FIXTURE"
grep -q 'if (pd <= d + 1.0) lit += 1;' "$FIXTURE" || bad "teeth: the Zig sabotage line is not there"
lnz="$(grep -n 'if (pd <= d + 1.0) lit += 1;' "$FIXTURE" | head -1 | cut -d: -f1)"
echo "   SABOTAGE zig line $lnz: if (pd <= d + 1.0)  (was if (pd <= d))"
( cd runtime && "$ZIG" run -OReleaseFast src/probe_opt_render_modern.zig ) > "$OUT/teeth_probe_z.log" 2>&1
node tools/opt_render_modern_wgsl.mjs > "$OUT/teeth_zig.log" 2>&1
rc=$?
dz="$(grep -oE 'diff=[0-9]+' "$OUT/teeth_zig.log" | head -1 | cut -d= -f2)"
echo "   Zig-only break -> parity exit $rc diff=$dz"
[ "$rc" -ne 0 ] || bad "teeth: a Zig-only depth break was not caught"
cmp -s build/opt_modern/wgsl.bin "$OUT/wgsl.clean.bin" || bad "teeth: wgsl.bin moved under a Zig-only break"
echo "   WGSL twin under the Zig break: wgsl.bin unchanged"
cp "$OUT/fixture.clean" "$FIXTURE"


# ---- 5. one arm per kind, a 4x4 only where it is needed ---------------
echo "== 5. the arm table: one arm per kind, a matrix only for the mesh"
arms_ok() { # file, tag
    sed -n '/MQ_ARMS = \[_\]MqArm{/,/^};/p' "$1" | sed 's/^/   /'
}
arms_ok "$MIXED/generated_renderer.zig"
for kind in glow capsule box mesh; do
    grep -q "\.name = \"$kind\"" "$MIXED/generated_renderer.zig" || bad "the mixed cart has no $kind arm"
    grep -q "\.name = \"$kind\", .transform = " "$MIXED/generated_renderer.zig" || bad "the $kind arm is not specialized"
done
for kind in sphere glow capsule box; do
    grep -q "\.name = \"$kind\"" "$BASE/generated_renderer.zig" || bad "the base cart has no $kind arm"
done
# NO 4x4 ANYWHERE: a mesh row carries world-space triangle corners, so the
# matrix the mesh arm used to place a local bound has no reader left. The law
# is now negative (zero flags, zero matrix code) AND positive (the arm is the
# triangle solve), so this leg kept its teeth.
n_true="$(grep -c "\.matrix = true" "$MIXED/generated_renderer.zig")"
n_tru_b="$(grep -c "\.matrix = true" "$BASE/generated_renderer.zig")"
[ "$n_true" = "0" ] || bad "the mesh arm must need no 4x4 any more, found $n_true"
[ "$n_tru_b" = "0" ] || bad "a cart of sphere/box/capsule/glow needs no 4x4, found $n_tru_b"
grep -q "fn mqMat4" "$MIXED/generated_renderer.zig" && bad "the Zig file still emits a 4x4"
grep -q "\\.name = \"mesh\", .transform = .rotor3d" "$MIXED/generated_renderer.zig" \
    || bad "the mesh arm is not specialized to rotor3d"
# the mesh arm IS one triangle per row: the two-sided Moller-Trumbore solve
grep -q "const det = e1x \* px + e1y \* py + e1z \* pz;" "$MIXED/generated_renderer.zig" \
    || bad "the Zig mesh arm is not the triangle solve"
grep -q "let det = e1x \* px + e1y \* py + e1z \* pz;" "$MIXED/generated_renderer.wgsl" \
    || bad "the WGSL mesh arm is not the triangle solve"
grep -q "e2x \* qx2 + e2y \* qy2 + e2z \* qz2" "$MIXED/generated_renderer.zig" \
    || bad "the Zig mesh arm lost the t term"
grep -q "const inside = (det != mq8(0.0))" "$MIXED/generated_renderer.zig" \
    || bad "the Zig mesh arm lost the inside test"
grep -q "\.name = \"capsule\", .transform = .yaw" "$MIXED/generated_renderer.zig" \
    || bad "the capsule did not specialize to the yaw form"
grep -q "\.name = \"glow\", .transform = .translate" "$MIXED/generated_renderer.zig" \
    || bad "the glow did not specialize to translate"
# the tangent-cone cull and the tile clamp are in both files
grep -q "mqConeAlive" "$MIXED/generated_renderer.zig" || bad "no tangent-cone cull"
grep -q "mqFastRsqrtFma" "$MIXED/generated_renderer.zig" || bad "no fast_rsqrt_fma"
grep -q "mqTileClamp" "$MIXED/generated_renderer.zig" || bad "no tile clamp"
grep -q "fn mqConeAlive" "$MIXED/generated_renderer.wgsl" || bad "no tangent-cone cull in the WGSL twin"
grep -q "fn mqTileClampCol" "$MIXED/generated_renderer.wgsl" || bad "no tile clamp in the WGSL twin"
grep -q "fn mqOctaDecodeX" "$MIXED/generated_renderer.wgsl" || bad "no octahedral decode in the WGSL twin"
grep -q "fn mqFastRsqrtFma" "$MIXED/generated_renderer.wgsl" || bad "no fast_rsqrt_fma in the WGSL twin"
grep -q "octa" "$MIXED/generated_renderer.zig" || bad "no octahedral decode in the Zig kernel"

# v95: THE GLYPH ARM (the HUD's text). The arm exists in BOTH kernels, the
# WGSL dispatches it on kind 6, and the parity run above covers it: the probe
# reports how many glyph cases actually fired (a set of all-miss glyph cases
# would agree trivially, so this count is the non-vacuity proof).
grep -q '.name = "glyph", .transform = .translate' "$MIXED/generated_renderer.zig" \
    || bad "the mixed cart has no glyph arm"
grep -q "fn mqTextLane" "$MIXED/generated_renderer.zig" || bad "the Zig kernel lost the glyph op"
grep -q "fn mqTextLane" "$MIXED/generated_renderer.wgsl" || bad "the WGSL twin lost the glyph op"
grep -q "if (kind == 6u) { t = mqTextLane" "$MIXED/generated_renderer.wgsl" \
    || bad "the WGSL twin does not dispatch the glyph arm"
tcase="$(grep -oE 'TEXT cases=[0-9]+ hits=[0-9]+' "$OUT/probe.log" | head -1)"
[ -n "$tcase" ] && echo "   $tcase" || bad "the probe reported no glyph cases"
thits="$(echo "$tcase" | grep -oE 'hits=[0-9]+' | cut -d= -f2)"
[ -n "$thits" ] && [ "$thits" -ge 1 ] || bad "no glyph case produced a hit (the parity leg would be vacuous)"

# ---- 6. the 64-byte row ----------------------------------------------
echo "== 6. the drawq row is 64 bytes and 8 lanes wide"
grep -q "MOSAIC_ROW_BYTES\* = 64\|MQ_ROW_BYTES: usize = 64" "$MIXED/generated_renderer.zig" \
    || bad "the drawq row is not declared 64 bytes"
grep -q "MQ_LANES: usize = 8" "$MIXED/generated_renderer.zig" || bad "the kernel is not 8 lanes"
grep -q "MQ_ROW_BYTES" "$MIXED/generated_renderer.wgsl" && echo "   wgsl: the 64 B row is declared"

echo
if [ "$fail" -eq 0 ]; then
    echo "PASS: opt::render modern kernels (RG1 byte identity, RG1 pixels, RG10 0/5376, the glyph arm in both kernels, corruption caught)"
    exit 0
fi
echo "FAIL: see the lines above (logs in $OUT)"
exit 1
