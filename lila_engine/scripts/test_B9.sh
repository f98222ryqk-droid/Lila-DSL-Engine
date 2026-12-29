#!/usr/bin/env bash
# Slice B9: Lane B verification hardening.
#
# What this proves, in one run:
#   1. the four Lane B WGSL twins (B1 mesh, B2 terrain, B4 PBR, B5 post-FX)
#      run in REAL headless Chromium through `navigator.gpu` (WebGPU), served
#      over local HTTP, and agree with the Zig reference bytes the probes just
#      wrote: B1 diff=0 (3,584 words, 150 hits), B2 diff=0 (1,024 words, 106
#      hits), B4 ulp_max<=2 (4,096 words, 1,024 samples), B5 diff=0 (6,144
#      pixels). This is a second WebGPU implementation beside the Dawn node
#      binding the slice gates use;
#   2. (in the slice commit) test_B1.sh --sabotage follows AGENTS.md 3.2:
#      a caught fault makes the sabotage leg exit NON-ZERO, B4's lit check is
#      exact (lit=1024), and two misleading comments are corrected.
#
#   --sabotage corrupts the PBR twin's GGX alpha only in a temp copy (a2 ->
#   a2 * 1.001), proves the corruption landed, and requires the browser leg to
#   FAIL (exit non-zero, ulp_max > 2). Per AGENTS.md 3.2 the sabotage leg
#   itself exits NON-ZERO when the fault is caught, and 0 when it is vacuous.
#
# Usage: bash lila_engine/scripts/test_B9.sh [--sabotage]
# Env:   LILA_PLAYWRIGHT_DIR (default <engine>/build/playwright)
set -u
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
ZIG="${ZIG:-$HOME/.local/zig/zig}"
OUT="$ROOT/build/b9"
PASS=0; FAIL=0
ok(){ PASS=$((PASS+1)); echo "PASS: $*"; }
bad(){ FAIL=$((FAIL+1)); echo "FAIL: $*"; }
SAB=0; [ "${1:-}" = "--sabotage" ] && SAB=1
[ -x "$ZIG" ] || { echo "error: no zig at $ZIG" >&2; exit 2; }
mkdir -p "$OUT"

# ---- Playwright preflight (loud failure, never a silent skip) ----------------
export LILA_PLAYWRIGHT_DIR="${LILA_PLAYWRIGHT_DIR:-$ROOT/build/playwright}"
bash "$ROOT/scripts/preflight_playwright.sh" > "$OUT/preflight.log" 2>&1
if [ $? -ne 0 ]; then
    echo "B9 preflight failed (see $OUT/preflight.log):"
    tail -5 "$OUT/preflight.log" | sed 's/^/   /'
    exit 2
fi
# Chromium's shared libraries installed under the preflight dir (if any).
[ -f "$LILA_PLAYWRIGHT_DIR/env.sh" ] && . "$LILA_PLAYWRIGHT_DIR/env.sh"

# ---- the Zig reference bytes for the four twins -----------------------------
probe(){ # probe <name> <src>
    ( cd "$ROOT/runtime" && "$ZIG" run -OReleaseFast "src/$2" ) > "$OUT/$1.probe.log" 2>&1
}
for pair in "b1:probe_mesh_twin.zig" "b2:probe_terrain_twin.zig" "b4:probe_pbr_twin.zig" "b5:probe_postfx_twin.zig"; do
    name="${pair%%:*}"; src="${pair##*:}"
    probe "$name" "$src" || { echo "B9: the $name Zig probe failed:"; tail -3 "$OUT/$name.probe.log" | sed 's/^/   /'; exit 2; }
done

run_browser(){ # run_browser [shader override]
    if [ -n "${1:-}" ]; then
        B9_PBR_SHADER="$1" node "$ROOT/scripts/b_twins_browser.mjs" > "$OUT/browser.log" 2>&1
    else
        node "$ROOT/scripts/b_twins_browser.mjs" > "$OUT/browser.log" 2>&1
    fi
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
    run_browser "$OUT/pbr_sab.wgsl"; rc=$?
    line="$(grep -oE 'BROWSER TWIN b4 diff=[0-9]+ ulp_max=[0-9]+ ulp_words=[0-9]+ words=[0-9]+ samples=[0-9]+' "$OUT/browser.log" | tail -1)"
    echo "   sabotage browser b4: $line exit=$rc"
    caught=0
    if [ $rc -ne 0 ] && echo "$line" | grep -qE 'ulp_max=([3-9]|[1-9][0-9]+) '; then
        caught=1
        echo "SABOTAGE caught: the GGX alpha fault breaks parity in Chromium WebGPU"
    fi
    if [ $caught -eq 1 ]; then
        echo "SABOTAGE OK: the browser leg fails on a corrupted twin (exit non-zero)"
        exit 1   # AGENTS.md 3.2: the sabotage leg itself must exit non-zero
    fi
    echo "SABOTAGE VACUOUS: the browser leg did not catch the fault"
    exit 0
fi

# ---------- clean run ---------------------------------------------------------
run_browser; rc=$?
cat "$OUT/browser.log" | sed 's/^/   /'
[ $rc -eq 0 ] && ok "browser leg exit 0 (all four twins agree)" || bad "browser leg failed (rc=$rc)"
grep -q 'BROWSER TWIN adapter=swiftshader' "$OUT/browser.log" && ok "real Chromium WebGPU adapter: SwiftShader (software Vulkan)" || bad "browser adapter is not SwiftShader"
grep -qE 'BROWSER TWIN b1 diff=0 words=3584 hits=150' "$OUT/browser.log" && ok "B1 mesh in Chromium: diff=0, 3,584 words, 150 hits" || bad "B1 mesh in Chromium differs or counts moved"
grep -qE 'BROWSER TWIN b2 diff=0 words=1024 hits=106' "$OUT/browser.log" && ok "B2 terrain in Chromium: diff=0, 1,024 words, 106 hits" || bad "B2 terrain in Chromium differs or counts moved"
grep -qE 'BROWSER TWIN b4 diff=[0-9]+ ulp_max=[0-2] ulp_words=[0-9]+ words=4096 samples=1024' "$OUT/browser.log" && ok "B4 PBR in Chromium: 1,024 samples, 4,096 words, ulp_max <= 2" || bad "B4 PBR in Chromium broke the 2-ULP bound"
grep -qE 'BROWSER TWIN b5 diff=0 pixels=6144' "$OUT/browser.log" && ok "B5 post-FX in Chromium: diff=0, 6,144 pixels" || bad "B5 post-FX in Chromium differs"
grep -q 'B9 BROWSER TWINS OK' "$OUT/browser.log" && ok "browser leg printed its own OK summary" || bad "browser leg did not print its OK summary"

echo "B9 RESULT: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ] || exit 1
echo "B9 OK: the four Lane B WGSL twins agree with the Zig references in real Chromium WebGPU"
exit 0
