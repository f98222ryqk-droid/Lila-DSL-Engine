#!/usr/bin/env bash
# scripts/test_B2.sh — Lane B slice B2: WGSL twin for the terrain path.
#
# What this proves, in one run:
#   1. the Zig reference (`runtime/src/probe_terrain_twin.zig`, which calls the
#      SHIPPED `modal_mesh.hitTerrain`) emits its case files for a 32 x 32
#      heightmap and 512 rays;
#   2. the WGSL twin (`runtime/src/modal_mesh_terrain.wgsl`) runs on a real
#      WebGPU device and agrees on EVERY word: 512 rays x 2 u32 (hit, t bits)
#      = 1,024 words. diff must be 0;
#   3. the case set is not vacuous: 106 of 512 rays hit the heightmap.
#
#   --sabotage runs two one-line faults and requires both to be CAUGHT:
#     (a) the WGSL twin's cell size on the z axis (cell -> cell + 0.001): the
#         parity runner must exit non-zero with diff > 0;
#     (b) the shipped Zig path's cell size on the z axis (same bump): the Zig
#         reference must move, so the unchanged twin must disagree. This proves
#         the reference really is `modal_mesh.hitTerrain` and not a copy.
#   Each fault is proven to have landed by a grep of the patched line before its
#   result is accepted, and the file is restored from a backup afterwards.
#
# Usage: bash lila_engine/scripts/test_B2.sh [--sabotage]
set -u

ROOT="$(cd "$(dirname "$0")/.." && pwd)"; cd "$ROOT" || exit 2
ZIG="${ZIG:-$HOME/.local/zig/zig}"
WGSL="$ROOT/runtime/src/modal_mesh_terrain.wgsl"
ZIGPATH="$ROOT/runtime/src/modal_mesh.zig"
OUT="$ROOT/build/terrain_twin"
PASS=0; FAIL=0
ok() { PASS=$((PASS + 1)); echo "PASS: $*"; }
bad() { FAIL=$((FAIL + 1)); echo "FAIL: $*"; }

[ -x "$ZIG" ] || { echo "error: no zig at $ZIG" >&2; exit 2; }
mkdir -p "$OUT"

run_probe() {
    ( cd "$ROOT/runtime" && "$ZIG" run -OReleaseFast src/probe_terrain_twin.zig ) > "$OUT/probe.log" 2>&1
}

run_wgsl() {
    node "$ROOT/tools/terrain_twin_wgsl.mjs" > "$OUT/wgsl.log" 2>&1
}

clean_run() { # tag
    run_probe || { bad "$1: the probe failed (see $OUT/probe.log)"; return 1; }
    run_wgsl
    local rc=$?
    local line; line="$(grep -oE 'TERRAIN TWIN diff=[0-9]+ words=[0-9]+ hits=[0-9]+' "$OUT/wgsl.log" | tail -1)"
    echo "   $1: $line"
    [ $rc -eq 0 ] || { bad "$1: the WGSL twin does not match the Zig reference"; return 1; }
    echo "$line" | grep -q 'diff=0 ' || { bad "$1: diff is not zero"; return 1; }
    echo "$line" | grep -qE 'words=1024 ' || { bad "$1: word count is not 1,024"; return 1; }
    echo "$line" | grep -qE 'hits=[1-9][0-9]*' || { bad "$1: no ray hits, the case set is vacuous"; return 1; }
    ok "$1: 512 rays agree word for word (diff=0, 1,024 words, hits > 0)"
    return 0
}

if [ "${1:-}" = "--sabotage" ]; then
    # ---- (a) the WGSL twin's cell step on z ---------------------------------
    cp "$WGSL" "$OUT/twin.bak"
    sed -i 's/let za = z0 + f32(rr) \* cell;/let za = z0 + f32(rr) * (cell + 0.001);/' "$WGSL"
    grep -q 'f32(rr) \* (cell + 0.001)' "$WGSL" || { echo "FAIL: the WGSL corruption did not apply"; exit 1; }
    run_probe || { bad "sabotage(a): the probe failed"; exit 1; }
    run_wgsl; rc=$?
    line="$(grep -oE 'TERRAIN TWIN diff=[0-9]+ words=[0-9]+ hits=[0-9]+' "$OUT/wgsl.log" | tail -1)"
    echo "   sabotage(a) wgsl cell: $line exit=$rc"
    [ $rc -ne 0 ] || bad "sabotage(a): a corrupted WGSL twin was NOT caught"
    echo "$line" | grep -qE 'diff=[1-9][0-9]*' || bad "sabotage(a): diff did not move"
    [ $FAIL -eq 0 ] && ok "sabotage(a): the WGSL cell fault is caught by the parity runner"
    cp "$OUT/twin.bak" "$WGSL"

    # ---- (b) the shipped Zig cell step on z --------------------------------
    cp "$ZIGPATH" "$OUT/zigpath.bak"
    sed -i 's/const za = z0 + @as(f32, @floatFromInt(rr)) \* g.cell;/const za = z0 + @as(f32, @floatFromInt(rr)) * (g.cell + 0.001);/' "$ZIGPATH"
    grep -q 'g.cell + 0.001' "$ZIGPATH" || { echo "FAIL: the Zig corruption did not apply"; exit 1; }
    run_probe || { bad "sabotage(b): the probe failed"; exit 1; }
    run_wgsl; rc=$?
    line="$(grep -oE 'TERRAIN TWIN diff=[0-9]+ words=[0-9]+ hits=[0-9]+' "$OUT/wgsl.log" | tail -1)"
    echo "   sabotage(b) zig cell: $line exit=$rc"
    [ $rc -ne 0 ] || bad "sabotage(b): a change in the shipped Zig path was NOT caught"
    echo "$line" | grep -qE 'diff=[1-9][0-9]*' || bad "sabotage(b): diff did not move"
    [ $FAIL -eq 0 ] && ok "sabotage(b): the reference really is modal_mesh.hitTerrain"
    cp "$OUT/zigpath.bak" "$ZIGPATH"

    clean_run restore || exit 1
    echo "---"
    echo "SABOTAGE RESULT: $PASS passed, $FAIL failed"
    [ $FAIL -eq 0 ] && echo "SABOTAGE OK: both faults were caught and the clean run is green" && exit 0
    exit 1
fi

echo "== B2: the terrain path's WGSL twin"
clean_run clean || true
echo "---"
echo "B2 RESULT: $PASS passed, $FAIL failed"
[ $FAIL -eq 0 ] && echo "B2 OK: the twin is bit-identical to the Zig reference" && exit 0
exit 1
