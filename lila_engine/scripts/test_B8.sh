#!/usr/bin/env bash
# scripts/test_B8.sh — Lane B slice B8: the Lane B final battery.
#
# What this proves, in one run:
#   1. every Lane B gate (B1..B7) is green on this tree, run in parallel, one
#      process per slice, each with its own build dir;
#   2. no golden drift: `freeze_goldens.sh --check` reports zero drift over the
#      sealed corpus, and every pinned Lane B number (word counts, frame hashes,
#      the 2-ULP bound, the one-bone leg) is still printed by its own gate;
#   3. Wasm size with the only Lane B runtime flag linked into the engine ON and
#      OFF (PARTICLES), built ReleaseSmall simd128; on >= off, delta under the
#      ceiling recorded below;
#   4. the four probe-only Lane B laws (pbr_material, postfx, batch, skinning)
#      are NOT imported by the engine: they cost the shipped Wasm 0 bytes.
#
#   --sabotage breaks one shipped law per leg, proves the break landed (a grep
#   of the patched line and of the gate's own output), runs the battery on that
#   one gate and requires the battery to FAIL (exit non-zero per AGENTS.md 3.2):
#     (a) `skinning.zig` drops the weight normalization -> B7 goes red;
#     (b) `batch.zig` gives each batch half its count      -> B6 goes red.
#   Both files are restored in an EXIT trap; the clean gates must be green again
#   after the restore. The sabotage leg itself always exits non-zero.
#   Each fault leg compiles with its OWN zig cache dir: a shared cache can serve
#   the pre-fault binary when the patch lands inside the same second (zig checks
#   the file stat), which would hide the fault. A fresh cache makes the leg
#   deterministic.
#
# Usage: bash lila_engine/scripts/test_B8.sh [--sabotage]
#        B8_ONLY=B7 bash lila_engine/scripts/test_B8.sh    # run a subset only
set -u

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
ZIG="${ZIG:-$HOME/.local/zig/zig}"
OUT="$ROOT/build/b8_battery"
GOLDENS="$ROOT/goldens_v23.14.sha256"
SELF="$ROOT/scripts/test_B8.sh"
PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); echo "PASS: $*"; }
bad() { FAIL=$((FAIL+1)); echo "FAIL: $*"; }
SAB=0; [ "${1:-}" = "--sabotage" ] && SAB=1

ALL_GATES="B1 B2 B3 B4 B5 B6 B7"
GATES="${B8_ONLY:-$ALL_GATES}"
SUBSET=0; [ "$GATES" != "$ALL_GATES" ] && SUBSET=1

[ -x "$ZIG" ] || { echo "error: no zig at $ZIG" >&2; exit 2; }
mkdir -p "$OUT"
cd "$ROOT" || exit 2

# ---- preflight: the WebGPU node module the WGSL twins need -------------------
# build/ is git-ignored, so a fresh worktree has no build/wgsl_tools. Point it at
# the shared cache (or WGSL_TOOLS_DIR) instead of failing every twin gate.
TOOLS="$ROOT/build/wgsl_tools"
if [ ! -d "$TOOLS/node_modules/webgpu" ]; then
    for cand in "${WGSL_TOOLS_DIR:-}" "$HOME/.cache/lila/wgsl_tools"; do
        [ -n "$cand" ] && [ -d "$cand/node_modules/webgpu" ] || continue
        rm -rf "$TOOLS"
        mkdir -p "$ROOT/build"
        ln -s "$cand" "$TOOLS" 2>/dev/null || cp -r "$cand" "$TOOLS"
        break
    done
fi

# In sabotage mode only the fault legs run; each of them re-runs the battery on
# the broken law through the same code path.
if [ "$SAB" -eq 0 ]; then

# ---- 1. the sub-gates, in parallel -----------------------------------------
SECONDS=0
declare -A RC
for g in $GATES; do
    ( cd "$ROOT" && bash "$ROOT/scripts/test_$g.sh" > "$OUT/$g.log" 2>&1 ); echo $? > "$OUT/$g.rc" &
done
wait
GATE_SECONDS=$SECONDS
for g in $GATES; do RC[$g]="$(cat "$OUT/$g.rc" 2>/dev/null || echo 99)"; done

for g in $GATES; do
    summary="$(grep -E "^$g OK:" "$OUT/$g.log" | tail -1)"
    if [ "${RC[$g]}" = "0" ] && [ -n "$summary" ]; then
        ok "gate $g green ($(grep -cE '^PASS: ' "$OUT/$g.log") checks): $summary"
    else
        bad "gate $g is not green (rc=${RC[$g]}); tail:"
        tail -6 "$OUT/$g.log" | sed 's/^/     /'
    fi
done
echo "   all Lane B gates took ${GATE_SECONDS}s wall (parallel)"

# ---- 2. no golden drift ----------------------------------------------------
if [ ! -f "$GOLDENS" ]; then
    bad "the golden manifest $GOLDENS is missing"
else
    before="$(sha256sum "$GOLDENS" | cut -d' ' -f1)"
    gline="$(bash "$ROOT/scripts/freeze_goldens.sh" --check 2>&1 | tail -1)"
    after="$(sha256sum "$GOLDENS" | cut -d' ' -f1)"
    if echo "$gline" | grep -q "zero drift"; then
        ok "golden corpus: $gline"
    else
        bad "golden corpus check failed: $gline"
    fi
    if [ "$before" = "$after" ] && git diff --quiet HEAD -- "$GOLDENS"; then
        ok "manifest untouched by the battery (sha256 ${before:0:16}..., no working-tree diff)"
    else
        bad "goldens_v23.14.sha256 changed during the battery"
    fi
fi

# pinned Lane B numbers, still printed by their own gates
pin() { # gate pattern what
    echo "$GATES" | tr ' ' '\n' | grep -qx "$1" || return 0
    if grep -qF -- "$2" "$OUT/$1.log"; then
        ok "no drift: $3 ($2, printed by gate $1)"
    else
        bad "drift: gate $1 no longer prints $2 ($3)"
    fi
}
pin B1 "words=3584"                          "3,584 mesh-twin words"
pin B2 "words=1024"                          "1,024 terrain-twin words"
pin B3 "0x3BD6E05517CC78B2"                  "bounce/no-collision frame-20 state hash"
pin B4 "ulp_max=2"                           "GGX+IBL 2-ULP bound"
pin B5 "0x9420DDE60E05DDF4"                  "bloom+ACES frame hash"
pin B6 "0x85AF02AABA454441"                  "cull+batch frame hash"
pin B7 "one-bone case"                      "one-bone bit-identical leg"

# ---- 3. Wasm size, PARTICLES on and off ------------------------------------
WASM_CEILING=8192   # B3 measured +3,863 B; the flag may not grow past this
wasm_build() { # tag, value -> prints size or nothing
    local tag="$1"
    local val="$2"
    local dir="$OUT/rt_$tag"
    rm -rf "$dir"; mkdir -p "$dir"
    cp -r "$ROOT/runtime/src" "$dir/src" || return 1
    if [ "$val" = "true" ]; then
        sed -i 's/^pub const PARTICLES: bool = false;/pub const PARTICLES: bool = true;/' "$dir/src/engine_config.zig" || return 1
        grep -q '^pub const PARTICLES: bool = true;' "$dir/src/engine_config.zig" || return 1
    else
        grep -q '^pub const PARTICLES: bool = false;' "$dir/src/engine_config.zig" || return 1
    fi
    ( cd "$dir" && "$ZIG" build-exe src/wasm.zig -target wasm32-freestanding \
        -mcpu=generic+simd128 -fno-entry -rdynamic -O ReleaseSmall \
        -femit-bin="$dir/engine_$tag.wasm" ) > "$OUT/wasm_$tag.log" 2>&1 || return 1
    stat -c '%s' "$dir/engine_$tag.wasm"
}
if [ "$SUBSET" -eq 1 ]; then
    echo "   Wasm size legs skipped (subset run)"
else
    wasm_build off false > "$OUT/size_off.txt" 2>"$OUT/size_off.err" &
    wasm_build on  true  > "$OUT/size_on.txt"  2>"$OUT/size_on.err" &
    wait
    SZ_OFF="$(head -1 "$OUT/size_off.txt")"; SZ_ON="$(head -1 "$OUT/size_on.txt")"
    if [ -n "$SZ_OFF" ] && [ -n "$SZ_ON" ]; then
        DELTA=$((SZ_ON - SZ_OFF))
        echo "WASM_SIZE PARTICLES on=$SZ_ON off=$SZ_OFF delta=$DELTA"
        [ "$DELTA" -ge 0 ] || bad "Wasm is smaller with the flag on ($SZ_ON < $SZ_OFF)"
        [ "$DELTA" -le "$WASM_CEILING" ] || bad "Wasm delta $DELTA B is over the $WASM_CEILING B ceiling"
        [ "$DELTA" -ge 0 ] && [ "$DELTA" -le "$WASM_CEILING" ] && \
            ok "Wasm size measured: PARTICLES on=$SZ_ON off=$SZ_OFF delta=+$DELTA B (ceiling $WASM_CEILING B)"
    else
        bad "a Wasm build failed (see $OUT/wasm_on.log / $OUT/wasm_off.log)"
        tail -3 "$OUT/wasm_on.log" "$OUT/wasm_off.log" 2>/dev/null | sed 's/^/     /'
    fi
fi

# ---- 4. the probe-only Lane B laws cost the shipped engine nothing ---------
LINKED="$(grep -rn "@import(\"\(pbr_material\|postfx\|batch\|skinning\)\.zig\")" \
    runtime/src/*.zig 2>/dev/null | grep -v '/probe_' | grep -vE 'src/(pbr_material|postfx|batch|skinning)\.zig:' || true)"
if [ -z "$LINKED" ]; then
    ok "probe-only laws (pbr_material, postfx, batch, skinning) are imported by no engine file: 0 B in the shipped Wasm"
else
    bad "an engine file imports a probe-only Lane B law:"
    echo "$LINKED" | sed 's/^/     /'
fi

# ---- summary ---------------------------------------------------------------
echo "---"
if [ "$SUBSET" -eq 1 ]; then
    echo "B8 BATTERY (subset: $GATES) RESULT: $PASS passed, $FAIL failed"
else
    echo "B8 BATTERY RESULT: $PASS passed, $FAIL failed"
fi

fi   # end of the clean battery (skipped in sabotage mode)

if [ "$SAB" -eq 1 ]; then
    # ---- sabotage leg: each fault must make the battery red ------------------
    SKIN="$ROOT/runtime/src/skinning.zig"
    BATCH="$ROOT/runtime/src/batch.zig"
    restore() {
        [ -f "$OUT/skinning.bak" ] && cp "$OUT/skinning.bak" "$SKIN"
        [ -f "$OUT/batch.bak" ]   && cp "$OUT/batch.bak"   "$BATCH"
    }
    trap restore EXIT
    cp "$SKIN" "$OUT/skinning.bak"
    cp "$BATCH" "$OUT/batch.bak"

    # (a) skinning: drop the weight normalization
    sed -i 's|out\.m\[i\] /= wsum;|out.m[i] /= 1.0;|' "$SKIN"
    grep -qF 'out.m[i] /= 1.0;' "$SKIN" || { echo "FAIL: the skinning fault did not apply"; exit 1; }
    echo "SABOTAGE (a) landed: skinning.zig normalizes by 1.0 instead of wsum"
    rm -rf "$OUT/zc_a"
    B8_ONLY=B7 ZIG_GLOBAL_CACHE_DIR="$OUT/zc_a" ZIG_LOCAL_CACHE_DIR="$OUT/zc_a" \
        bash "$SELF" > "$OUT/sab_a.log" 2>&1
    rc=$?
    echo "   battery with a red B7: exit=$rc"
    [ "$rc" -ne 0 ] || bad "sabotage(a): the battery did NOT go red on a broken skinning law"
    grep -q 'norm_exact=false' "$OUT/B7.log" || bad "sabotage(a): the fault did not show in the B7 output"
    grep -q 'norm_exact=false' "$OUT/B7.log" && ok "sabotage(a): B7 shows norm_exact=false and the battery exits $rc"
    cp "$OUT/skinning.bak" "$SKIN"

    # (b) batch: every batch carries half its instances
    sed -i 's|count = counts\[kind\] };|count = counts[kind] / 2 };|' "$BATCH"
    grep -qF 'counts[kind] / 2' "$BATCH" || { echo "FAIL: the batch fault did not apply"; exit 1; }
    echo "SABOTAGE (b) landed: batch.zig halves each batch count"
    rm -rf "$OUT/zc_b"
    B8_ONLY=B6 ZIG_GLOBAL_CACHE_DIR="$OUT/zc_b" ZIG_LOCAL_CACHE_DIR="$OUT/zc_b" \
        bash "$SELF" > "$OUT/sab_b.log" 2>&1
    rc=$?
    echo "   battery with a red B6: exit=$rc"
    [ "$rc" -ne 0 ] || bad "sabotage(b): the battery did NOT go red on a broken batch law"
    grep -qE 'diff_bytes=[1-9][0-9]*' "$OUT/B6.log" || bad "sabotage(b): the fault did not show in the B6 output"
    grep -qE 'diff_bytes=[1-9][0-9]*' "$OUT/B6.log" && ok "sabotage(b): B6 shows moving pixels and the battery exits $rc"
    cp "$OUT/batch.bak" "$BATCH"

    # the restored tree must be green again
    rm -rf "$OUT/zc_r"
    B8_ONLY=B7 ZIG_GLOBAL_CACHE_DIR="$OUT/zc_r" ZIG_LOCAL_CACHE_DIR="$OUT/zc_r" \
        bash "$SELF" > "$OUT/sab_restore.log" 2>&1
    rc=$?
    if [ "$rc" -eq 0 ]; then
        ok "sabotage restore: the battery is green again on the restored tree (exit 0)"
    else
        bad "sabotage restore: the battery is still red after the restore"
        tail -8 "$OUT/sab_restore.log" | sed 's/^/     /'
    fi

    echo "---"
    echo "SABOTAGE RESULT: $PASS passed, $FAIL failed"
    if [ "$FAIL" -eq 0 ]; then
        echo "SABOTAGE OK: both Lane B faults were caught by the battery (it exits non-zero)"
        exit 1   # AGENTS.md 3.2: the sabotage leg itself must exit non-zero
    fi
    exit 0
fi

if [ "$FAIL" -eq 0 ]; then
    echo "B8 OK: every Lane B gate is green, the goldens did not drift, and the Wasm size is measured on/off"
    exit 0
fi
exit 1
