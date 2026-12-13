#!/usr/bin/env bash
# scripts/test_fp_rules.sh — float-rule audit (v93 slice 5 rules).
#
# Zig 0.16 rejects `-ffp-contract=off` and `-fno-fast-math` on the CLI, so the
# rules are enforced at the source level plus the language default:
#   * Zig is IEEE by default; fast math is opt-in per scope with
#     `@setFloatMode(.optimized)` — forbidden here.
#   * Implicit contraction is not performed by Zig arithmetic; FMA only
#     happens when the source writes `@mulAdd` — forbidden until the explicit
#     OP_FMA_F32 lowering lands.
#   * FTZ/DAZ live in MXCSR. Since slice 5 exactly ONE module may touch that
#     register: `runtime/src/fpenv.zig`, and only to CLEAR the two bits
#     (`& ~MASK_BOTH`). Nothing else may write it, and no
#     `_MM_SET_FLUSH_ZERO_MODE`-style build define may turn them on.
#   * The fast-math path is a module switch that must default to OFF.
#
#   scripts/test_fp_rules.sh
set -u
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT" || exit 2

bad=0
check_zero_except() { # what, pattern, dirs..., exclude-regex
    local what="$1" pat="$2" excl="$3"
    shift 3
    local hits
    hits="$(grep -rnE "$pat" "$@" 2>/dev/null | grep -vE "$excl" || true)"
    if [ -n "$hits" ]; then
        echo "FAIL: $what"
        echo "$hits" | head -3 | sed 's/^/  /'
        bad=1
    fi
}

check_zero() { # name, perl-regex, paths...
    local name="$1" pat="$2"; shift 2
    local hits
    # comments explain the rules; only CODE lines count
    hits="$(grep -rnE "$pat" "$@" 2>/dev/null \
        | grep -vE ':[0-9]+: *//' \
        | grep -v '^scripts/test_fp_rules.sh' || true)"
    if [ -n "$hits" ]; then
        echo "FAIL: $name"
        echo "$hits" | head -5 | sed 's/^/  /'
        bad=1
    else
        echo "ok   $name (0 hits)"
    fi
}

check_zero "no fast-math scope" '@setFloatMode\(\s*\.optimized' runtime/src
# v93 slice 6: @mulAdd is allowed in EXACTLY one place — ffast.fma, the leaf
# behind OP_FMA_F32. Everywhere else is still an implicit contraction.
muladd_outside="$(grep -rn '@mulAdd' runtime/src --include='*.zig' \
    | grep -vE ':[0-9]+: *//' \
    | grep -v '^runtime/src/ffast\.zig:' || true)"
if [ -n "$muladd_outside" ]; then
    echo "FAIL: @mulAdd outside ffast.zig (implicit FMA)"
    echo "$muladd_outside" | head -5 | sed 's/^/  /'
    bad=1
else
    echo "ok   @mulAdd only in ffast.fma ($(grep -c '@mulAdd' runtime/src/ffast.zig) site)"
fi
if grep -q 'pub fn fma(' runtime/src/ffast.zig; then
    echo "ok   the one fused leaf exists (ffast.fma)"
else
    echo "FAIL: ffast.fma missing — OP_FMA_F32 has no leaf"
    bad=1
fi
# the [[fast_math]] spec registry adds a constant named FAST_MATH; it is a
# table of error BOUNDS, not a compiler flag. The exclusion is NARROW: only
# the constant's own declaration/use lines are skipped. Any real define
# (a -ffast-math style flag, FLUSH_ZERO, DENORMALS_ZERO) in those same files
# still fails, and scripts/test_mosaic_hdrp.sh proves that with a probe that
# writes a fake define into a generated registry and expects this to fail.
check_zero_except "no fast-math build define" 'FAST_MATH|FLUSH_ZERO|DENORMALS_ZERO' \
    'FAST_MATH(:|\.iter)' \
    runtime/src compiler/src

# MXCSR: allowed in fpenv.zig only, and only in the read/write helpers.
mxcsr_outside="$(grep -rnE 'ldmxcsr|stmxcsr' runtime/src --include='*.zig' \
    | grep -vE ':[0-9]+: *//' \
    | grep -v '^runtime/src/fpenv\.zig:' || true)"
if [ -n "$mxcsr_outside" ]; then
    echo "FAIL: MXCSR touched outside fpenv.zig"
    echo "$mxcsr_outside" | head -5 | sed 's/^/  /'
    bad=1
else
    echo "ok   MXCSR only in fpenv.zig ($(grep -cE 'ldmxcsr|stmxcsr' runtime/src/fpenv.zig) instructions)"
fi

# fpenv must clear both bits and never set them.
if grep -q 'old & ~MASK_BOTH' runtime/src/fpenv.zig; then
    echo "ok   fpenv clears FTZ|DAZ (old & ~MASK_BOTH)"
else
    echo "FAIL: fpenv does not clear FTZ|DAZ"
    bad=1
fi
if grep -qE 'write\([^)]*\|' runtime/src/fpenv.zig; then
    echo "FAIL: fpenv sets a float-control bit"
    bad=1
else
    echo "ok   fpenv never sets FTZ|DAZ"
fi

# the canonicalization helper must exist and be documented
if grep -q 'pub fn canonF32' runtime/src/core.zig; then
    echo "ok   canonF32 present (IEEE store rules)"
else
    echo "FAIL: canonF32 missing from runtime/src/core.zig"
    bad=1
fi

# fast math is a switch and it must be OFF by default
if grep -qE '^pub var fast_enabled: bool = false;' runtime/src/fmath.zig; then
    echo "ok   fast math defaults to the exact path"
else
    echo "FAIL: fmath.fast_enabled is not false by default"
    bad=1
fi

if [ "$bad" -ne 0 ]; then
    echo "FAIL: float rules"
    exit 1
fi
echo "PASS: float rules (IEEE default, no contraction, FTZ/DAZ cleared and locked in fpenv, canonF32, fast math off)"
