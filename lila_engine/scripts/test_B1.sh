#!/usr/bin/env bash
# scripts/test_B1.sh — Lane B slice B1: WGSL twin for the Mosaic mesh draw path.
#
# What this proves, in one run:
#   1. the Zig reference (`runtime/src/probe_mesh_twin.zig`, which calls the
#      SHIPPED law in `runtime/src/modal_mesh.zig`) emits its case file;
#   2. the WGSL twin (`runtime/src/modal_mesh_twin.wgsl`) runs on a real WebGPU
#      device and agrees with it on EVERY word: 512 rays x 7 u32 = 3,584 words,
#      hit flag, t bits, normal bits x3, shade bits, colour. diff must be 0;
#   3. the case set is not vacuous: 150 of 512 rays hit the octahedron.
#
#   --sabotage runs two one-line faults and requires both to be CAUGHT. Per
#   AGENTS.md 3.2 the sabotage leg itself exits NON-ZERO when both are caught
#   and 0 when a fault was missed (a vacuously passing leg proves nothing):
#     (a) the WGSL twin's shading constant (0.65 -> 0.66): the parity runner
#         must exit non-zero with diff > 0;
#     (b) the shipped Zig path's shading constant (0.35 -> 0.36): the Zig
#         reference must move, so the unchanged twin must disagree. This proves
#         the reference really is `modal_mesh.zig` and not a copy.
#   Each fault is proven to have landed (a grep of the patched line) before its
#   result is accepted, and the files are restored in an EXIT trap either way.
#
# Usage: bash lila_engine/scripts/test_B1.sh [--sabotage]
set -u

ROOT="$(cd "$(dirname "$0")/.." && pwd)"; cd "$ROOT" || exit 2
ZIG="${ZIG:-$HOME/.local/zig/zig}"
WGSL="$ROOT/runtime/src/modal_mesh_twin.wgsl"
ZIGPATH="$ROOT/runtime/src/modal_mesh.zig"
OUT="$ROOT/build/mesh_twin"
PASS=0; FAIL=0
ok() { PASS=$((PASS + 1)); echo "PASS: $*"; }
bad() { FAIL=$((FAIL + 1)); echo "FAIL: $*"; }

[ -x "$ZIG" ] || { echo "error: no zig at $ZIG" >&2; exit 2; }
mkdir -p "$OUT"

run_probe() { # writes $OUT/{cases,zig,verts,nrms,idx,row}.bin
    ( cd "$ROOT/runtime" && "$ZIG" run -OReleaseFast src/probe_mesh_twin.zig ) > "$OUT/probe.log" 2>&1
}

run_wgsl() { # prints MESH TWIN diff=... ; exits 0 only on a clean match
    node "$ROOT/tools/modal_mesh_wgsl.mjs" > "$OUT/wgsl.log" 2>&1
}

clean_run() { # tag
    run_probe || { bad "$1: the probe failed (see $OUT/probe.log)"; return 1; }
    run_wgsl
    local rc=$?
    local line; line="$(grep -oE 'MESH TWIN diff=[0-9]+ words=[0-9]+ hits=[0-9]+' "$OUT/wgsl.log" | tail -1)"
    echo "   $1: $line"
    [ $rc -eq 0 ] || { bad "$1: the WGSL twin does not match the Zig reference"; return 1; }
    echo "$line" | grep -q 'diff=0 ' || { bad "$1: diff is not zero"; return 1; }
    echo "$line" | grep -qE 'words=3584 ' || { bad "$1: word count is not 3,584"; return 1; }
    echo "$line" | grep -qE 'hits=[1-9][0-9]*' || { bad "$1: no ray hits, the case set is vacuous"; return 1; }
    ok "$1: 512 rays agree word for word (diff=0, 3,584 words, hits > 0)"
    return 0
}


if [ "${1:-}" = "--sabotage" ]; then
    restore_files() {
        [ -f "$OUT/twin.bak" ] && cp "$OUT/twin.bak" "$WGSL"
        [ -f "$OUT/zigpath.bak" ] && cp "$OUT/zigpath.bak" "$ZIGPATH"
    }
    trap restore_files EXIT

    # ---- (a) the WGSL twin's shading constant -----------------------------
    cp "$WGSL" "$OUT/twin.bak"
    sed -i 's/return 0.35 + 0.65 \* max/return 0.35 + 0.66 * max/' "$WGSL"
    grep -q '0.35 + 0.66 \* max' "$WGSL" || { echo "FAIL: the WGSL corruption did not apply"; exit 1; }
    run_probe || { bad "sabotage(a): the probe failed"; exit 1; }
    run_wgsl; rc=$?
    line="$(grep -oE 'MESH TWIN diff=[0-9]+ words=[0-9]+ hits=[0-9]+' "$OUT/wgsl.log" | tail -1)"
    echo "   sabotage(a) wgsl shade: $line exit=$rc"
    [ $rc -ne 0 ] || bad "sabotage(a): a corrupted WGSL twin was NOT caught"
    echo "$line" | grep -qE 'diff=[1-9][0-9]*' || bad "sabotage(a): diff did not move"
    [ $FAIL -eq 0 ] && ok "sabotage(a): the WGSL shading fault is caught by the parity runner"
    cp "$OUT/twin.bak" "$WGSL"

    # ---- (b) the shipped Zig shading constant ----------------------------
    cp "$ZIGPATH" "$OUT/zigpath.bak"
    sed -i 's/return 0.35 + 0.65 \* @max/return 0.36 + 0.65 * @max/' "$ZIGPATH"
    grep -q 'return 0.36 + 0.65 \* @max' "$ZIGPATH" || { echo "FAIL: the Zig corruption did not apply"; exit 1; }
    run_probe || { bad "sabotage(b): the probe failed"; exit 1; }
    run_wgsl; rc=$?
    line="$(grep -oE 'MESH TWIN diff=[0-9]+ words=[0-9]+ hits=[0-9]+' "$OUT/wgsl.log" | tail -1)"
    echo "   sabotage(b) zig shade: $line exit=$rc"
    [ $rc -ne 0 ] || bad "sabotage(b): a change in the shipped Zig path was NOT caught"
    echo "$line" | grep -qE 'diff=[1-9][0-9]*' || bad "sabotage(b): diff did not move"
    [ $FAIL -eq 0 ] && ok "sabotage(b): the reference really is modal_mesh.zig"
    cp "$OUT/zigpath.bak" "$ZIGPATH"

    # a restored tree must be clean again (the corruption legs reset state)
    clean_run restore || exit 1
    echo "---"
    echo "SABOTAGE RESULT: $PASS passed, $FAIL failed"
    if [ $FAIL -eq 0 ]; then
        echo "SABOTAGE OK: both faults were caught and the clean run is green"
        exit 1   # AGENTS.md 3.2: the sabotage leg itself must exit non-zero
    fi
    echo "SABOTAGE VACUOUS: a fault was not caught; a gate that cannot fail proves nothing"
    exit 0
fi

# ---- normal behaviour ----------------------------------------------------
echo "== B1: the mesh draw-path WGSL twin"
clean_run clean || true
echo "---"
echo "B1 RESULT: $PASS passed, $FAIL failed"
[ $FAIL -eq 0 ] && echo "B1 OK: the twin is bit-identical to the Zig reference" && exit 0
exit 1
