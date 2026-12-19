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

# the wavefront compaction: a broken @ctz clear step and a broken mask stride
# must each be caught by the coverage law (every pixel written exactly once)
SRC=runtime/src/display_epilogue.zig
cp "$SRC" "$OUT/epi_src.bak"
restore_all() { cp "$OUT/reg.bak" "$REG"; cp "$OUT/epi_src.bak" "$SRC"; }
trap restore_all EXIT
for mode in ctz stride; do
    cp "$OUT/epi_src.bak" "$SRC"
    case "$mode" in
        ctz)    sed -i 's/mm &= mm - 1;/mm = 0;/' "$SRC" ;;
        stride) sed -i 's/const x = base + b;/const x = base + (b \& 15);/' "$SRC" ;;
    esac
    ( cd runtime && timeout 180 "$ZIG" test -OReleaseFast src/test_epilogue.zig --test-filter compacted ) > "$OUT/corrupt_$mode.log" 2>&1
    rc=$?
    cp "$OUT/epi_src.bak" "$SRC"
    line="$(grep -oE 'EPI compact [^[:cntrl:]]*' "$OUT/corrupt_$mode.log" | head -1)"
    if [ "$rc" -eq 0 ]; then
        bad "a corrupted compaction ($mode) was NOT detected — the leg would be vacuous"
    else
        echo "   compact corruption ($mode) -> exit $rc ($line)"
    fi
done

# the /255 colour-scaling regression: restoring the old clamp-before-divide
# formula in pixelCtx must make the focused regression test fail loudly.
cp "$OUT/epi_src.bak" "$SRC"
python3 - "$SRC" > "$OUT/sab_255.log" 2>&1 <<'PYEOF'
import hashlib, pathlib, sys
p = pathlib.Path(sys.argv[1])
s = p.read_text()
base = s.encode()
for i in range(3):
    old = "clamp01((gr[%d] * 255.0 + d) / 255.0)" % i
    new = "clamp01(gr[%d] * 255.0 + d) / 255.0" % i
    assert s.count(old) == 1, "fixed formula not unique/found: %s" % old
    s = s.replace(old, new, 1)
assert s.encode() != base, "255 sabotage did not change bytes"
p.write_text(s)
print("SABOTAGE /255 bug restored in pixelCtx sha=%s -> %s" % (
    hashlib.sha256(base).hexdigest()[:16], hashlib.sha256(s.encode()).hexdigest()[:16]))
PYEOF
if [ $? -eq 0 ]; then
    ( cd runtime && timeout 180 "$ZIG" test -OReleaseFast src/test_epilogue.zig --test-filter "regression: dither clamp" ) > "$OUT/corrupt_255.log" 2>&1
    rc=$?
    cp "$OUT/epi_src.bak" "$SRC"
    line="$(grep -oE 'EPI regression [^[:cntrl:]]*' "$OUT/corrupt_255.log" | head -1)"
    if [ "$rc" -eq 0 ]; then
        bad "/255 regression was NOT detected — the check is vacuous"
    else
        echo "   CORRUPT /255 regression -> exit $rc ($(cat "$OUT/sab_255.log"))"
    fi
else
    cp "$OUT/epi_src.bak" "$SRC"
    bad "/255 sabotage did not land"
fi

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
regp="$(grep -oE 'EPI regression flat_out=\([0-9]+,[0-9]+,[0-9]+\) default_out=\([0-9]+,[0-9]+,[0-9]+\)' "$OUT/epi.log" | head -1)"
[ -n "$regp" ] && echo "   $regp" || bad "no /255 regression line"
echo "$regp" | grep -q 'flat_out=(156,200,229) default_out=(148,200,229)' \
    || bad "/255 colour-scaling regression values moved (want flat (156,200,229), default (148,200,229))"
order="$(grep -oE 'EPI order cut=[0-9]+ worst=[0-9]+' "$OUT/epi.log" | head -1)"
[ -n "$order" ] && echo "   $order" || bad "no old-order comparison"
cmp_line="$(grep -oE 'EPI compact frames n=10 patterns=[0-9]+ diffs=[0-9]+ cover_bad=[0-9]+ px=[0-9]+' "$OUT/epi.log" | head -1)"
[ -n "$cmp_line" ] && echo "   $cmp_line" || bad "no compacted 0-diff line"
echo "$cmp_line" | grep -q "diffs=0 " || bad "the compacted epilogue does not match the single pass"
echo "$cmp_line" | grep -q "cover_bad=0" || bad "the compaction did not write every pixel exactly once"
echo "$cmp_line" | grep -q "patterns=40" || bad "the compaction was not tried with all evidence patterns"
timing="$(grep -oE 'EPI timing multi_ms=[0-9.]+ single_ms=[0-9.]+ compact_ms=[0-9.]+ px=[0-9]+ rounds=5 stat=median' "$OUT/epi.log" | head -1)"
[ -n "$timing" ] && echo "   $timing" || bad "no timing line"
# the timings are MEDIANS of five runs. The bar is the slice-5 multi-pass
# figure, 39.892 ms, and it is NOT weakened.
mms="$(echo "$timing" | grep -oE 'multi_ms=[0-9.]+' | cut -d= -f2)"
sms="$(echo "$timing" | grep -oE 'single_ms=[0-9.]+' | cut -d= -f2)"
cms="$(echo "$timing" | grep -oE 'compact_ms=[0-9.]+' | cut -d= -f2)"
[ -n "$mms" ] && [ -n "$sms" ] && [ -n "$cms" ] || bad "the timing line is incomplete"
if [ -n "$cms" ]; then
    awk -v c="$cms" 'BEGIN { exit (c + 0 < 39.892) ? 0 : 1 }' \
        || bad "the compacted single pass ($cms ms) did not beat the 39.892 ms multi-pass baseline"
    awk -v c="$cms" -v s="$sms" 'BEGIN { exit (c + 0 < s + 0) ? 0 : 1 }' \
        || bad "the compacted single pass ($cms ms) is not faster than the uncompacted single pass ($sms ms)"
fi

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

# RG10 probe over the FIXED epilogue path: Zig 8-lane SIMD (pixel8) vs WGSL.
rm -f build/epilogue_vectors/zig_rg10.bin build/epilogue_vectors/wgsl_rg10.bin
( cd runtime && "$ZIG" run -OReleaseFast src/probe_epilogue_rg10.zig ) > "$OUT/rg10_zig.log" 2>&1
rrc=$?
[ "$rrc" -eq 0 ] || bad "the epilogue RG10 SIMD probe failed (see $OUT/rg10_zig.log)"
rg10_zig_line="$(grep -oE 'EPI_RG10 zig [^[:cntrl:]]*' "$OUT/rg10_zig.log" | head -1)"
[ -n "$rg10_zig_line" ] && echo "   $rg10_zig_line" || bad "no Zig epilogue RG10 line"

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
rg="$(grep -oE 'WGSL RG10 diff=[0-9]+ n=[0-9]+ first=0x[0-9A-F]+ worst=[0-9]+' "$OUT/wgsl.log" | head -1)"
if [ -z "$rg" ]; then
    bad "no Zig SIMD vs WGSL RG10 comparison (see $OUT/wgsl.log)"
else
    echo "   $rg"
    echo "$rg" | grep -q "diff=0 " || bad "the fixed epilogue RG10 path differs between Zig SIMD and WGSL"
fi
if [ -s build/epilogue_vectors/zig_rg10.bin ] && [ -s build/epilogue_vectors/wgsl_rg10.bin ] \
   && cmp -s build/epilogue_vectors/zig_rg10.bin build/epilogue_vectors/wgsl_rg10.bin; then
    echo "   RG10 files byte-identical ($(stat -c%s build/epilogue_vectors/zig_rg10.bin) B)"
else
    bad "epilogue RG10 files missing or different"
fi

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
