#!/usr/bin/env bash
# scripts/test_fp_rules.sh — Phase 2 float-rule audit.
#
# Zig 0.16 rejects `-ffp-contract=off` and `-fno-fast-math` on the CLI, so the
# rules are enforced at the source level plus the language default:
#   * Zig is IEEE by default; fast math is opt-in per scope with
#     `@setFloatMode(.optimized)` — forbidden here.
#   * Implicit contraction is not performed by Zig arithmetic; FMA only
#     happens when the source writes `@mulAdd` — forbidden until the explicit
#     OP_FMA_F32 lowering lands.
#   * FTZ/DAZ live in MXCSR; nothing may write it (`ldmxcsr`), and no
#     `_MM_SET_FLUSH_ZERO_MODE`-style build define may turn them on.
#
#   scripts/test_fp_rules.sh
set -u
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT" || exit 2

bad=0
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
check_zero "no implicit FMA (@mulAdd) before OP_FMA_F32" '@mulAdd' runtime/src
check_zero "no MXCSR writes (FTZ/DAZ stay off)" 'ldmxcsr|stmxcsr' runtime/src
check_zero "no fast-math build define" 'FAST_MATH|FLUSH_ZERO|DENORMALS_ZERO' runtime/src compiler/src

# the canonicalization helper must exist and be documented
if grep -q 'pub fn canonF32' runtime/src/core.zig; then
    echo "ok   canonF32 present (IEEE store rules)"
else
    echo "FAIL: canonF32 missing from runtime/src/core.zig"
    bad=1
fi

if [ "$bad" -ne 0 ]; then
    echo "FAIL: float rules"
    exit 1
fi
echo "PASS: float rules (IEEE default, no contraction, no FTZ/DAZ, canonF32)"
