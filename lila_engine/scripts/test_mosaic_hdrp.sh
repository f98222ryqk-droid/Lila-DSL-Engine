#!/usr/bin/env bash
# scripts/test_mosaic_hdrp.sh — Mosaic slice 5 gate: the single-pass display epilogue.
#
# Proves, in one run:
#   0. NON-VACUOUS FIRST: a tonemap coefficient flipped, the dither amplitude
#      zeroed, the exposure sign flipped and the grade moved before the
#      tonemap must each be DETECTED (the probe exits 3), and the narrowed
#      fast-math exclusion must still fail when a fake define is written into
#      a generated registry file (then be removed and pass again).
#   1. ten real frames: the multi-pass bytes equal the single-pass bytes
#   2. the same pass in WGSL, executed on Dawn + SwiftShader, byte-compared
#      with Zig on 300,000+ linear RGB inputs (negatives, 0, exact 1, >1..100)
#   3. the bounds: tonemap ends, monotone + range + finite over 1,000,000
#      samples, dither zero mean / <= 1 LSB, transfer exact at 0 and 1 + tie
#   4. the timings for one 1920x1080 frame, multi-pass and single pass
#
#   LILA_GATE_TMP=/path/you/own scripts/test_mosaic_hdrp.sh
set -u

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT" || exit 2
ZIG="${ZIG:-$HOME/.local/zig/zig}"
OUT="${LILA_GATE_TMP:-$ROOT/build/hdrp}"
mkdir -p "$OUT" || exit 2

fail=0
bad() { echo "FAIL: $*"; fail=1; }

[ -x "$ZIG" ] || { echo "error: no zig at $ZIG" >&2; exit 2; }

# ---- 0. corruption first ----------------------------------------------
echo "== 0. corruption: every leg's sabotage must be caught"
( cd runtime && "$ZIG" run src/probe_epilogue_bad.zig ) > "$OUT/corrupt_epi.log" 2>&1
rc=$?
for tag in tonemap dither exposure grade; do
    line="$(grep -oE "CORRUPT epi $tag [^[:cntrl:]]*" "$OUT/corrupt_epi.log" | head -1)"
    if [ -z "$line" ]; then
        bad "corruption ($tag) printed nothing"
    elif [ "$rc" -eq 0 ]; then
        bad "corruption ($tag) was NOT detected — the leg would be vacuous"
    else
        echo "   $line (exit $rc)"
    fi
done

# the narrowed fast-math exclusion: a fake define in a GENERATED registry
# must still fail the float-rule audit, and removing it must pass again
REG=runtime/src/gen_spec_registry.zig
cp "$REG" "$OUT/reg.bak"
restore_reg() { cp "$OUT/reg.bak" "$REG"; }
trap restore_reg EXIT
printf '\npub const FAST_MATH_FLAG: u32 = 1; // a fake define for this probe\n' >> "$REG"
./scripts/test_fp_rules.sh > "$OUT/fp_bad.log" 2>&1
fm_bad=$?
restore_reg
./scripts/test_fp_rules.sh > "$OUT/fp_ok.log" 2>&1
fm_ok=$?
if [ "$fm_bad" -eq 0 ]; then
    bad "the fast-math audit did NOT see a fake define inside a generated registry"
elif [ "$fm_ok" -ne 0 ]; then
    bad "the float-rule audit fails after the fake define was removed"
else
    echo "   CORRUPT fastmath rc=$fm_bad (caught), restored rc=$fm_ok"
fi

# ---- 1. ten real frames + the bounds + the timings --------------------
echo "== 1. ten real frames, bounds, timings"
( cd runtime && "$ZIG" test -OReleaseFast src/test_epilogue.zig ) > "$OUT/epi.log" 2>&1
rc=$?
[ "$rc" -eq 0 ] || { bad "epilogue suite failed (see $OUT/epi.log)"; tail -5 "$OUT/epi.log" | sed 's/^/   /'; }
frames="$(grep -oE 'EPI frames n=[0-9]+ diffs=[0-9]+ px=[0-9]+' "$OUT/epi.log" | head -1)"
[ -n "$frames" ] && echo "   $frames" || bad "no ten-frame comparison"
echo "$frames" | grep -q "diffs=0" || bad "single-pass and multi-pass bytes differ on the real frames"
order="$(grep -oE 'EPI order cut=[0-9]+ worst=[0-9]+' "$OUT/epi.log" | head -1)"
[ -n "$order" ] && echo "   $order" || bad "no old-order comparison"
timing="$(grep -oE 'EPI timing multi_ms=[0-9.]+ single_ms=[0-9.]+ px=[0-9]+' "$OUT/epi.log" | head -1)"
[ -n "$timing" ] && echo "   $timing" || bad "no timing line"

b="$(grep -oE 'EPI bounds tm0=[^[:cntrl:]]*' "$OUT/epi.log" | head -1)"
[ -n "$b" ] && echo "   $b" || bad "no tonemap bound line"
echo "$b" | grep -q "tm0=0 " || bad "tonemap(0) is not exactly 0"
echo "$b" | grep -q "mono=1 range=1 finite=1" || bad "tonemap monotonicity / range / finiteness failed"
echo "$b" | grep -q "tm1_clamp=1" || bad "the tonemap does not reach exactly 1 at its white point"

db="$(grep -oE 'EPI bounds dither [^[:cntrl:]]*' "$OUT/epi.log" | head -1)"
[ -n "$db" ] && echo "   $db" || bad "no dither bound line"
mean="$(echo "$db" | grep -oE 'mean=[-0-9.]+' | cut -d= -f2)"
amp="$(echo "$db" | grep -oE 'amp=[-0-9.]+' | cut -d= -f2)"
if [ -n "$mean" ]; then
    awk -v m="$mean" 'BEGIN { exit (m < 0 ? -m : m) > 1e-6 ? 1 : 0 }' || bad "the dither is not zero mean"
else
    bad "no dither mean"
fi
if [ -n "$amp" ]; then
    awk -v a="$amp" 'BEGIN { exit (a > 1.0) ? 1 : 0 }' || bad "the dither amplitude is above 1 LSB"
else
    bad "no dither amplitude"
fi

tb="$(grep -oE 'EPI bounds transfer [^[:cntrl:]]*' "$OUT/epi.log" | head -1)"
[ -n "$tb" ] && echo "   $tb" || bad "no transfer bound line"
echo "$tb" | grep -q "t0=0 " || bad "the transfer is not exact at 0"
echo "$tb" | grep -q "t1=1 " || bad "the transfer is not exact at 1"
echo "$tb" | grep -q "tie=1" || bad "the quantize tie rule is not the stated one"

# ---- 2. the WGSL twin, executed --------------------------------------
echo "== 2. the same pass in WGSL (Dawn + SwiftShader)"
# the toolchain: the npm Dawn build, then the Chromium that carries
# SwiftShader. Both are loud failures, never silent skips.
if [ ! -d "$ROOT/build/wgsl_tools/node_modules/webgpu" ]; then
    mkdir -p "$ROOT/build/wgsl_tools"
    if [ -d /tmp/wgputest/node_modules/webgpu ]; then
        cp -r /tmp/wgputest/node_modules "$ROOT/build/wgsl_tools/" || bad "cannot install the webgpu package"
    else
        ( cd "$ROOT/build/wgsl_tools" && npm init -y >/dev/null 2>&1 && npm i webgpu >/dev/null 2>&1 ) \
            || bad "npm i webgpu failed — the WGSL leg has no runtime"
    fi
fi
( cd runtime && "$ZIG" run -OReleaseFast src/probe_epi_vectors.zig ) > "$OUT/vectors.log" 2>&1
vrc=$?
[ "$vrc" -eq 0 ] || bad "the epilogue vector emitter failed (see $OUT/vectors.log)"
grep -oE "VECTORS [^[:cntrl:]]*" "$OUT/vectors.log" | head -1 | sed 's/^/   /'

node tools/epilogue_wgsl.mjs > "$OUT/wgsl.log" 2>&1
wrc=$?
grep -oE "WGSL ran [^[:cntrl:]]*" "$OUT/wgsl.log" | head -1 | sed 's/^/   /'
wg="$(grep -oE 'WGSL bytes diff=[0-9]+ n=[0-9]+ worst=[-0-9.]+' "$OUT/wgsl.log" | head -1)"
if [ -z "$wg" ]; then
    bad "no Zig/WGSL byte comparison (see $OUT/wgsl.log)"
    tail -4 "$OUT/wgsl.log" | sed 's/^/   /'
else
    echo "   $wg"
    echo "$wg" | grep -q "diff=0 " || bad "the WGSL path does not match the Zig bytes"
fi
[ "$wrc" -eq 0 ] || bad "the WGSL runner failed (exit $wrc)"

# ---- 3. the narrowed float-rule audit, clean -------------------------
echo "== 3. float rules after the narrowed exclusion"
grep -oE "PASS: float rules[^[:cntrl:]]*" "$OUT/fp_ok.log" | head -1 | sed 's/^/   /'
[ "$fm_ok" -eq 0 ] || bad "the float-rule audit is not green"

echo
if [ "$fail" -eq 0 ]; then
    echo "PASS: mosaic HDRP epilogue (corruption caught, 10 frames, WGSL bytes, bounds, timings)"
else
    echo "FAIL: mosaic HDRP epilogue gate"
fi
exit "$fail"
