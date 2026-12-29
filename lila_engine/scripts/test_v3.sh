#!/usr/bin/env bash
# scripts/test_v3.sh — ARM64 FPCR audit against MXCSR 0x1F80 + ARM64 execution.
#
# Normal run proves:
#   1. source audit: fpenv has the audited constants/policy, traps/AHP are
#      cleared, DN is set, testOnlySetFtz uses ARM_FZ_BIT on ARM64, no other
#      module touches FPCR/MXCSR;
#   2. x86-64 binary: dirty MXCSR 0xFFC0 -> lock -> exactly 0x1F80, isLocked,
#      restore, canonical NaN, subnormals, RNE ties, parity digest;
#   3. aarch64-linux-musl binary under qemu-aarch64-static (or natively on an
#      ARM64 host): FPCR lock/restore/guard, FZ/FZ16 clear, RMode=00, DN=1,
#      subnormals preserved, RNE ties, canonical NaN via canonF32/canonF64;
#      digest32 and digest64 equal the x86-64 values;
#   4. all four sabotage legs (fz, dn, round, restore) land and make the ARM64
#      binary exit non-zero with the proof marker;
#   5. docs/ARM64_FP_AUDIT.md names QEMU limits and the unverified hardware run.
#
# --sabotage: run the fz leg as the primary execution path; it must fail the
# ARM64 binary with the marker, and the gate exits non-zero.
set -u

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT" || exit 2
ZIG="${ZIG:-$HOME/.local/zig/zig}"
[ -x "$ZIG" ] || ZIG="$(command -v zig || true)"
OUT="${LILA_GATE_TMP:-${TMPDIR:-/tmp}/lila_v3_$$}"
mkdir -p "$OUT" || exit 2

SABOTAGE=0
[ "${1:-}" = "--sabotage" ] && SABOTAGE=1

PASS=0; FAIL=0
ok()  { PASS=$((PASS + 1)); echo "PASS: $*"; }
bad() { FAIL=$((FAIL + 1)); echo "FAIL: $*"; }

[ -x "$ZIG" ] || { echo "test_v3: no zig at $ZIG" >&2; exit 2; }
echo "== 0. toolchain =="

if ! QEMU="$(bash scripts/preflight_qemu.sh 2>"$OUT/qemu.log")"; then
    echo "FAIL: QEMU preflight failed: $(tail -2 "$OUT/qemu.log")"
    echo "      ARM64 execution is NOT VERIFIED"
    exit 1
fi
echo "   zig: $("$ZIG" version) at $ZIG"
echo "   arm runner: $QEMU ($(tail -1 "$OUT/qemu.log" 2>/dev/null || true))"

run_arm() { # run_arm <env-assignment-or-empty> <outfile>
    local assign="$1" out="$2"
    if [ "$QEMU" = "native" ]; then
        if [ -n "$assign" ]; then env "$assign" "$OUT/fp_arm64" >"$out" 2>&1
        else "$OUT/fp_arm64" >"$out" 2>&1; fi
    else
        if [ -n "$assign" ]; then env "$assign" "$QEMU" "$OUT/fp_arm64" >"$out" 2>&1
        else "$QEMU" "$OUT/fp_arm64" >"$out" 2>&1; fi
    fi
}

echo "== 1. source audit (fpenv policy) =="
audit_bad=0
must() { # pattern, description
    if grep -Fq "$1" runtime/src/fpenv.zig; then :; else echo "   MISSING in fpenv.zig: $2"; audit_bad=1; fi
}
must 'pub const X86_MXCSR_LOCKED: u32 = 0x1F80;' 'x86 locked reference 0x1F80'
must 'pub const ARM_DN_BIT: u32 = 1 << 25;' 'ARM DN bit'
must 'pub const ARM_AHP_BIT: u32 = 1 << 26;' 'ARM AHP bit'
must 'pub const ARM_TRAP_MASK: u32 = 0x0000_9F00;' 'ARM trap mask'
must 'ARM_AHP_BIT | ARM_TRAP_MASK;' 'AHP and traps in ARM_CLEAR_MASK'
must 'return (old & ~ARM_CLEAR_MASK) | ARM_DN_BIT;' 'armLockedValue sets DN and clears mask'
must 'const locked = if (comptime isArm()) armLockedValue(old)' 'lock uses armLockedValue'
must 'if (comptime isArm()) return armValueLocked(v);' 'isLocked uses armValueLocked'
must 'const mask: u32 = if (comptime isArm()) ARM_FZ_BIT else MASK_BOTH;' 'testOnlySetFtz is arch-aware'
fp_outside="$(grep -rnE 'mrs[^\\n]*fpcr|msr[^\\n]*fpcr|ldmxcsr|stmxcsr' runtime/src --include='*.zig' \
    | grep -vE ':[0-9]+: *//' | grep -v '^runtime/src/fpenv\.zig:' || true)"
if [ -z "$fp_outside" ]; then ok "FPCR/MXCSR touched only in fpenv.zig"; else bad "FP instructions outside fpenv.zig: $(echo "$fp_outside" | head -2)"; fi
[ "$audit_bad" -eq 0 ] && ok "fpenv policy constants and functions present" || bad "fpenv policy audit"
bash scripts/test_fp_rules.sh >"$OUT/fp_rules.log" 2>&1 \
    && ok "test_fp_rules.sh: $(tail -1 "$OUT/fp_rules.log")" \
    || { bad "test_fp_rules.sh failed"; tail -5 "$OUT/fp_rules.log"; }
if grep -q 'NOT VERIFIED' docs/ARM64_FP_AUDIT.md && grep -q 'QEMU 7.2.0' docs/ARM64_FP_AUDIT.md; then
    ok "docs/ARM64_FP_AUDIT.md names QEMU limits and the unverified hardware run"
else
    bad "docs/ARM64_FP_AUDIT.md is missing the named QEMU/hardware limits"
fi

echo "== 2. build x86-64 and aarch64-linux-musl binaries =="
( "$ZIG" build-exe runtime/src/fp_arm64_audit.zig -O ReleaseSafe -lc -femit-bin="$OUT/fp_x86" ) >"$OUT/x86_build.log" 2>&1 \
    || { bad "x86-64 test binary build failed"; tail -8 "$OUT/x86_build.log"; exit 1; }
( "$ZIG" build-exe runtime/src/fp_arm64_audit.zig -target aarch64-linux-musl -O ReleaseSafe -lc -femit-bin="$OUT/fp_arm64" ) >"$OUT/arm_build.log" 2>&1 \
    || { bad "aarch64 test binary build failed"; tail -8 "$OUT/arm_build.log"; exit 1; }
ok "built fp_x86 ($(stat -c %s "$OUT/fp_x86") B) and fp_arm64 ($(stat -c %s "$OUT/fp_arm64") B)"

echo "== 3. x86-64 MXCSR reference run =="
"$OUT/fp_x86" >"$OUT/x86_run.log" 2>&1
x86_rc=$?
grep -q 'FP_ARM64 PASS checks=.* failures=0' "$OUT/x86_run.log" && [ "$x86_rc" -eq 0 ] \
    && ok "x86-64: PASS ($(grep -o 'checks=[0-9]*' "$OUT/x86_run.log" | tail -1))" \
    || { bad "x86-64 reference run failed (rc=$x86_rc)"; tail -10 "$OUT/x86_run.log"; }
grep -q 'register=MXCSR .*locked=0x00001f80 isLocked=true' "$OUT/x86_run.log" \
    && ok "x86-64: dirty MXCSR 0xffc0 -> lock -> 0x1f80, isLocked=true" \
    || bad "x86-64 MXCSR lock line did not show locked=0x00001f80"
x86_d32="$(grep -o 'digest32=0x[0-9a-f]*' "$OUT/x86_run.log" | tail -1 | cut -d= -f2)"
x86_d64="$(grep -o 'digest64=0x[0-9a-f]*' "$OUT/x86_run.log" | tail -1 | cut -d= -f2)"
grep -q 'canonical_nan .*canon32=0x7fc00000 canon64=0x7ff8000000000000' "$OUT/x86_run.log" \
    && ok "x86-64 canonical NaN: f32 0x7fc00000, f64 0x7ff8000000000000" \
    || bad "x86-64 canonical NaN line"

if [ "$SABOTAGE" -eq 1 ]; then
    echo "== SABOTAGE: fz leg as primary path =="
    run_arm "FP_ARM64_SABOTAGE=fz" "$OUT/sab_fz.log"
    rc=$?
    if [ "$rc" -eq 0 ]; then
        echo "SABOTAGE fz did NOT fail the ARM64 binary"
        exit 1
    fi
    if ! grep -q 'FP_ARM64 SABOTAGE fz landed' "$OUT/sab_fz.log"; then
        echo "SABOTAGE fz did not land (no proof marker)"
        exit 1
    fi
    echo "   $(grep 'SABOTAGE fz landed' "$OUT/sab_fz.log" | head -1)"
    echo "SABOTAGE fz landed (FPCR.FZ set after lock) and the ARM64 binary went RED (rc=$rc)"
    exit 1
fi

echo "== 4. ARM64 execution ($QEMU): FPCR lock, subnormals, RNE, canonical NaN =="
run_arm "" "$OUT/arm_run.log"
arm_rc=$?
if [ "$arm_rc" -eq 0 ] && grep -q 'FP_ARM64 PASS checks=.* failures=0' "$OUT/arm_run.log"; then
    ok "ARM64: PASS ($(grep -o 'checks=[0-9]*' "$OUT/arm_run.log" | tail -1))"
else
    bad "ARM64 execution failed (rc=$arm_rc)"; tail -12 "$OUT/arm_run.log"
fi
lock_old="$(grep -o 'FP_ARM64 lock old=0x[0-9a-f]*' "$OUT/arm_run.log" | tail -1 | grep -oE '0x[0-9a-f]+')"
lock_val="$(grep -o 'locked=0x[0-9a-f]*' "$OUT/arm_run.log" | tail -1 | cut -d= -f2)"
restore_val="$(grep -o 'FP_ARM64 restore value=0x[0-9a-f]*' "$OUT/arm_run.log" | tail -1 | grep -oE '0x[0-9a-f]+')"
grep -q 'FP_ARM64 lock .*isLocked=true' "$OUT/arm_run.log" && [ -n "$lock_val" ] \
    && ok "ARM64: FPCR locked=$lock_val, isLocked=true" \
    || bad "ARM64 FPCR lock line"
# DN bit 25 must be set in the locked FPCR value.
dn_hex=$(( (0x${lock_val#0x} & 0x02000000) != 0 && 1 || 0 ))
[ "$dn_hex" -eq 1 ] && ok "ARM64 locked FPCR has DN (bit 25) set: $lock_val" || bad "ARM64 locked FPCR lacks DN: $lock_val"
grep -q 'FP_ARM64 lock old=0x05480000 locked=0x02000000 isLocked=true' "$OUT/arm_run.log" \
    && ok "ARM64: dirty FPCR 0x05480000 -> locked 0x02000000 (FZ/FZ16/RMode/AHP clear, DN set)" \
    || bad "ARM64 dirty->locked FPCR values were not 0x05480000->0x02000000"
[ -n "$lock_old" ] && [ "$restore_val" = "$lock_old" ] \
    && ok "ARM64 restore wrote pre-lock value $restore_val" \
    || bad "ARM64 restore value '$restore_val' != pre-lock '$lock_old'"
grep -q 'subnormal f32=0x00000002 f64=0x0000000000000002' "$OUT/arm_run.log" \
    && ok "ARM64 subnormals preserved (FZ/FZ16 clear): f32 0x00000002, f64 0x2" \
    || bad "ARM64 subnormal result"
grep -q 'rounding tie_even=0x3f800000 tie_odd=0x3f800002' "$OUT/arm_run.log" \
    && ok "ARM64 RNE ties: 0x3f800000 / 0x3f800002" \
    || bad "ARM64 RNE tie result"
grep -q 'canonical_nan .*canon32=0x7fc00000 canon64=0x7ff8000000000000' "$OUT/arm_run.log" \
    && ok "ARM64 canonical NaN via canonF32/canonF64: 0x7fc00000 / 0x7ff8000000000000" \
    || bad "ARM64 canonical NaN line"
arm_d32="$(grep -o 'digest32=0x[0-9a-f]*' "$OUT/arm_run.log" | tail -1 | cut -d= -f2)"
arm_d64="$(grep -o 'digest64=0x[0-9a-f]*' "$OUT/arm_run.log" | tail -1 | cut -d= -f2)"
if [ -n "$x86_d32" ] && [ "$arm_d32" = "$x86_d32" ] && [ "$arm_d64" = "$x86_d64" ]; then
    ok "ARM64 parity digest equals x86-64: digest32=$arm_d32 digest64=$arm_d64"
else
    bad "digest mismatch: x86 $x86_d32/$x86_d64 vs ARM64 $arm_d32/$arm_d64"
fi
echo "   $(grep 'traps writable=' "$OUT/arm_run.log" | tail -1) (QEMU limit, named in docs)"
echo "   raw NaN lines: $(grep -c 'FP_ARM64 nan ' "$OUT/arm_run.log") cases, all folded by canonF32"

echo "== 5. sabotage legs on ARM64 (each must land and kill the run) =="
for m in fz dn round restore; do
    run_arm "FP_ARM64_SABOTAGE=$m" "$OUT/sab_$m.log"
    rc=$?
    if [ "$rc" -eq 0 ]; then
        bad "sabotage $m exited 0 (corruption survived)"
    elif ! grep -q "FP_ARM64 SABOTAGE $m landed" "$OUT/sab_$m.log"; then
        bad "sabotage $m did not land (no proof marker, rc=$rc)"
    else
        ok "sabotage $m: $(grep "SABOTAGE $m landed" "$OUT/sab_$m.log" | tail -1 | sed 's/.*SABOTAGE/SABOTAGE/') ; killed rc=$rc ($(grep -c 'FP_ARM64 FAIL' "$OUT/sab_$m.log") failing checks)"
    fi
done

echo "   NOT VERIFIED: ARM64 hardware execution (QEMU DN/trap bits differ; CI workflow added, not run here)"
echo
echo "V3_GATE PASS=$PASS FAIL=$FAIL"
[ "$FAIL" -eq 0 ]
