#!/usr/bin/env bash
# Slice B10: second-driver gate on Mesa lavapipe 25.
#
# The B1/B2/B4/B5 slice gates (and B9) run the four Lane B WGSL twins on
# SwiftShader, the software Vulkan driver inside Chromium. Their pinned 0-diff
# / 2-ULP results are a property of THAT compiler. This gate runs the same four
# shipped .wgsl twins on a SECOND Vulkan driver, Mesa lavapipe 25 (llvmpipe
# with LLVM 15), through the node `webgpu` binding, and measures them against
# the same Zig reference bytes:
#
#   b1 mesh    words=3584, hits=150       strict words (hit, t, colour) exact; f32 words <= 8 ULP
#   b2 terrain words=1024, hits=106       all words exact
#   b4 PBR     words=4096, samples=1024   every f32 word <= 512 ULP and relative error <= 1e-4
#   b5 post-fx pixels=6144                all pixels exact
#
# Measured on lavapipe 25.0.7 (Mesa llvmpipe, LLVM 15.0.6):
#   b1 diff=70 strict_diff=0 ulp_max=2      b2 diff=0
#   b4 diff=411 ulp_max=84 rel_max=5.1e-6   b5 diff=0
# The bounds above leave margin around the measured numbers. They are NOT a
# loosening of any old gate: test_B1/B4/B5 keep their SwiftShader pins exactly.
# See docs/B10_SECOND_DRIVER.md for the reasoning and the working numbers.
#
# The clean leg runs the runner twice and requires identical output hashes
# (run-to-run repeatability).
#
#   --sabotage corrupts the PBR twin's GGX alpha in a temp copy (a2 -> a2 *
#   1.001), proves the corruption landed, and requires the lavapipe run to
#   FAIL (exit non-zero, b4 ok=false) while the other three twins still pass.
#   Per AGENTS.md 3.2 the sabotage leg itself exits NON-ZERO when the fault is
#   caught, and 0 when the run was vacuous.
#
# Usage: bash lila_engine/scripts/test_B10.sh [--sabotage]
# Env:   LILA_LAVAPIPE_DIR (default <engine>/build/lavapipe; installed on demand
#        by scripts/install_lavapipe.sh)
#        WGSL_TOOLS_DIR (optional; default ~/.cache/lila/wgsl_tools/node_modules)
set -u
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
ZIG="${ZIG:-$HOME/.local/zig/zig}"
OUT="$ROOT/build/b10"
LAV="${LILA_LAVAPIPE_DIR:-$ROOT/build/lavapipe}"
ICD="$LAV/lvp25_icd.json"
PASS=0; FAIL=0
ok(){ PASS=$((PASS+1)); echo "PASS: $*"; }
bad(){ FAIL=$((FAIL+1)); echo "FAIL: $*"; }
SAB=0; [ "${1:-}" = "--sabotage" ] && SAB=1
[ -x "$ZIG" ] || { echo "error: no zig at $ZIG" >&2; exit 2; }
mkdir -p "$OUT"

# ---- Playwright preflight (its Chromium shared libs + libvulkan loader) -----
export LILA_PLAYWRIGHT_DIR="${LILA_PLAYWRIGHT_DIR:-$ROOT/build/playwright}"
bash "$ROOT/scripts/preflight_playwright.sh" > "$OUT/preflight.log" 2>&1
if [ $? -ne 0 ]; then
    echo "B10 preflight failed (see $OUT/preflight.log):"
    tail -5 "$OUT/preflight.log" | sed 's/^/   /'
    exit 2
fi
[ -f "$LILA_PLAYWRIGHT_DIR/env.sh" ] && . "$LILA_PLAYWRIGHT_DIR/env.sh"

# ---- lavapipe preflight (loud failure, installs once into build/lavapipe) ---
if [ ! -s "$ICD" ] || [ ! -f "$LAV/mesa25/usr/lib/x86_64-linux-gnu/libvulkan_lvp.so" ]; then
    if [ -z "${LILA_LAVAPIPE_DIR:-}" ]; then
        bash "$ROOT/scripts/install_lavapipe.sh" > "$OUT/install_lavapipe.log" 2>&1
    fi
    if [ ! -s "$ICD" ] || [ ! -f "$LAV/mesa25/usr/lib/x86_64-linux-gnu/libvulkan_lvp.so" ]; then
        echo "B10 lavapipe preflight failed (see $OUT/install_lavapipe.log):"
        tail -5 "$OUT/install_lavapipe.log" 2>/dev/null | sed 's/^/   /'
        exit 2
    fi
fi
CHROME_DIR="$(node -e "const p=require(process.argv[1]+'/node_modules/playwright');console.log(require('node:path').dirname(p.chromium.executablePath()))" "$LILA_PLAYWRIGHT_DIR" 2>/dev/null)"
[ -n "$CHROME_DIR" ] && [ -f "$CHROME_DIR/libvulkan.so.1" ] || { echo "B10 preflight: no Chromium libvulkan.so.1 (set LILA_PLAYWRIGHT_DIR)" >&2; exit 2; }

# ---- the Zig reference bytes for the four twins -----------------------------
probe(){ # probe <name> <src>
    ( cd "$ROOT/runtime" && "$ZIG" run -OReleaseFast "src/$2" ) > "$OUT/$1.probe.log" 2>&1
}
for pair in "b1:probe_mesh_twin.zig" "b2:probe_terrain_twin.zig" "b4:probe_pbr_twin.zig" "b5:probe_postfx_twin.zig"; do
    name="${pair%%:*}"; src="${pair##*:}"
    probe "$name" "$src" || { echo "B10: the $name Zig probe failed:"; tail -3 "$OUT/$name.probe.log" | sed 's/^/   /'; exit 2; }
done

run_lava(){ # run_lava <out.log> [shader override]
    LD_LIBRARY_PATH="$LAV/mesa25/usr/lib/x86_64-linux-gnu:$LAV/deps/usr/lib/x86_64-linux-gnu:$CHROME_DIR:${LD_LIBRARY_PATH:-}" \
    VK_ICD_FILENAMES="$ICD" \
    B10_B4_SHADER="${2:-}" \
    node "$ROOT/scripts/b_twins_lavapipe.mjs" > "$1" 2>&1
}

if [ "$SAB" -eq 1 ]; then
    cp "$ROOT/runtime/src/pbr_material.wgsl" "$OUT/pbr_sab.wgsl"
    sed -i 's/let a2 = a \* a;/let a2 = a * a * 1.001;/' "$OUT/pbr_sab.wgsl"
    if grep -q 'a \* a \* 1.001' "$OUT/pbr_sab.wgsl"; then
        echo "SABOTAGE landed in the temp shader copy: GGX a2 * 1.001"
    else
        echo "SABOTAGE NOT APPLIED: the temp PBR shader was not patched"
        exit 2
    fi
    run_lava "$OUT/lava_sab.log" "$OUT/pbr_sab.wgsl"; rc=$?
    sed 's/^/   /' "$OUT/lava_sab.log"
    b4line="$(grep -oE 'LAVA TWIN b4 .*' "$OUT/lava_sab.log" | tail -1)"
    caught=0
    if [ $rc -ne 0 ] && echo "$b4line" | grep -q 'ok=false' \
       && grep -qE 'LAVA TWIN b1 .* ok=true' "$OUT/lava_sab.log" \
       && grep -qE 'LAVA TWIN b2 .* ok=true' "$OUT/lava_sab.log" \
       && grep -qE 'LAVA TWIN b5 .* ok=true' "$OUT/lava_sab.log"; then
        caught=1
        echo "SABOTAGE caught: the GGX alpha fault breaks B4 parity on lavapipe, other twins pass"
    fi
    if [ $caught -eq 1 ]; then
        echo "SABOTAGE OK: the lavapipe leg exits non-zero on the corrupted PBR twin"
        exit 1   # AGENTS.md 3.2: the sabotage leg itself must exit non-zero
    fi
    echo "SABOTAGE VACUOUS: the lavapipe leg did not catch the fault"
    exit 0
fi

# ---------- clean run ---------------------------------------------------------
run_lava "$OUT/lava1.log"; rc1=$?
run_lava "$OUT/lava2.log"; rc2=$?
sed 's/^/   /' "$OUT/lava1.log"
[ $rc1 -eq 0 ] && ok "lavapipe leg run 1 exit 0 (all four twins inside bounds)" || bad "lavapipe leg run 1 failed (rc=$rc1)"
[ $rc2 -eq 0 ] && ok "lavapipe leg run 2 exit 0" || bad "lavapipe leg run 2 failed (rc=$rc2)"
grep -qE 'LAVA ADAPTER vendor=mesa arch=software device=llvmpipe' "$OUT/lava1.log" && ok "second Vulkan driver: Mesa llvmpipe (lavapipe 25)" || bad "adapter is not Mesa lavapipe"
grep -q 'Mesa 25\.' "$OUT/lava1.log" && ok "lavapipe is Mesa 25" || bad "lavapipe is not Mesa 25"

grep -qE 'LAVA TWIN b1 diff=[0-9]+ strict_diff=0 ulp_max=[0-8] hits=150 words=3584 hash=0x[0-9A-F]+ ok=true' "$OUT/lava1.log" && ok "B1 mesh on lavapipe: strict words exact, f32 ulp_max <= 8, 150 hits" || bad "B1 mesh on lavapipe broke its bound"
grep -qE 'LAVA TWIN b2 diff=0 hits=106 words=1024 hash=0x[0-9A-F]+ ok=true' "$OUT/lava1.log" && ok "B2 terrain on lavapipe: diff=0, 106 hits" || bad "B2 terrain on lavapipe differs"
grep -qE 'LAVA TWIN b4 diff=[0-9]+ ulp_max=[0-9]+ rel_max=[0-9.e+-]+ abs_max=[0-9.e+-]+ samples=1024 words=4096 hash=0x[0-9A-F]+ ok=true' "$OUT/lava1.log" && ok "B4 PBR on lavapipe: 1,024 samples, 4,096 words, inside ULP and relative bounds" || bad "B4 PBR on lavapipe broke its bounds"
grep -qE 'LAVA TWIN b5 diff=0 pixels=6144 hash=0x[0-9A-F]+ ok=true' "$OUT/lava1.log" && ok "B5 post-FX on lavapipe: diff=0, 6,144 pixels" || bad "B5 post-FX on lavapipe differs"
grep -q 'B10 LAVAPIPE TWINS OK' "$OUT/lava1.log" && ok "lavapipe runner printed its own OK summary" || bad "lavapipe runner did not print its OK summary"

# run-to-run repeatability: identical per-twin lines and hashes
if grep 'LAVA TWIN' "$OUT/lava1.log" > "$OUT/r1.lines" && grep 'LAVA TWIN' "$OUT/lava2.log" > "$OUT/r2.lines" \
   && [ -s "$OUT/r1.lines" ] && diff -q "$OUT/r1.lines" "$OUT/r2.lines" > /dev/null; then
    ok "run-to-run repeatability: run 1 and run 2 identical (same diffs, ULPs, hashes)"
else
    bad "run-to-run repeatability: run 1 and run 2 differ"
fi

echo "B10 RESULT: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ] || exit 1
echo "B10 OK: the four Lane B WGSL twins agree with the Zig references on Mesa lavapipe 25 (second Vulkan driver)"
exit 0
