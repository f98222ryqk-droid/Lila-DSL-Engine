#!/usr/bin/env bash
# scripts/test_e10_3a.sh — Slice E10.3a gate: opt-in exact fast Q32.32 paths.
#
# Normal run asserts, with measured counts only:
#   - fixed vector set: all edge pairs + RNE tie cases, 810 mul + 810 div
#     pairs, 0 mismatches;
#   - randomized sweeps: 262,144 full-range pairs each for mul and div,
#     seed 0xe103a5eed, 0 mismatches;
#   - exhaustive reduced domain: all 65,536 16-bit patterns swizzled into
#     high/low halves of both operands, 0 mismatches;
#   - constant-divisor magic coverage over the whole accepted set: raw
#     1..=65535 both signs AND Q32.32 k<<32 for k=1..=65535 both signs
#     (262,140 divisors, includes 1<<32, 3<<32, largest 65535<<32): proof
#     condition and ceil magic verified for every accepted divisor, 0
#     failures, 128-bit raw widening and 64-bit scaled widening proven;
#   - explicit hard cases: overflow/wraparound, negatives, zero divisor,
#     dividend smaller than divisor, divisor of one raw and 1.0, and MIN
#     negated / divided by -1.0;
#   - speed wall-clock numbers against the widening reference and the
#     compiler-optimized equivalent in the probe (3 runs x 11 interleaved
#     pairs, median and range printed, not hidden);
#   - default path unchanged: q32.zig/vm/bridge do not import q32_fast.
#
# --sabotage plants a one-bit-wrong shift (32 -> 31), a one-bit-wrong magic
# constant, and a dropped carry from the low partial product into the mid
# limb in the new limb mul code; all three must produce mismatches and a
# non-zero probe exit, then the gate exits non-zero.
set -u
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
ZIG="${ZIG:-$HOME/.local/zig/zig}"
[ -x "$ZIG" ] || ZIG="$(command -v zig || true)"
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT
PASS=0; FAIL=0
ok() { echo "PASS: $*"; PASS=$((PASS+1)); }
bad() { echo "FAIL: $*"; FAIL=$((FAIL+1)); }
cd "$ROOT" || exit 2
[ -x "$ZIG" ] || { echo "FAIL: no zig"; exit 2; }

BIN="$TMP/q32_fast_probe"
"$ZIG" build-exe runtime/src/q32_fast_probe.zig -O ReleaseFast -femit-bin="$BIN" \
  >"$TMP/build.log" 2>&1
if [ -x "$BIN" ]; then
  ok "built q32_fast_probe (ReleaseFast)"
else
  bad "probe build failed: $(tail -12 "$TMP/build.log")"
  echo "E10.3a GATE SUMMARY: PASS=$PASS FAIL=$FAIL"
  exit 2
fi

if [ "${1:-}" = "--sabotage" ]; then
  echo "== E10.3a sabotage legs: one-bit-wrong shift, one-bit-wrong magic and dropped limb carry"
  "$BIN" bad-shift >"$TMP/sab_shift.log" 2>&1; RC1=$?
  "$BIN" bad-magic >"$TMP/sab_magic.log" 2>&1; RC2=$?
  "$BIN" bad-carry >"$TMP/sab_carry.log" 2>&1; RC3=$?
  M1=$(grep -c 'SABOTAGE landed: bad-shift' "$TMP/sab_shift.log" || true)
  M2=$(grep -c 'SABOTAGE landed: bad-magic' "$TMP/sab_magic.log" || true)
  M3=$(grep -c 'SABOTAGE landed: bad-carry' "$TMP/sab_carry.log" || true)
  N1=$(grep -o 'total_mismatches=[0-9]*' "$TMP/sab_shift.log" | tail -1 | cut -d= -f2)
  N2=$(grep -o 'total_mismatches=[0-9]*' "$TMP/sab_magic.log" | tail -1 | cut -d= -f2)
  N3=$(grep -o 'total_mismatches=[0-9]*' "$TMP/sab_carry.log" | tail -1 | cut -d= -f2)
  echo "SABOTAGE REPORT: bad-shift rc=$RC1 landed=$M1 mismatches=${N1:-?} bad-magic rc=$RC2 landed=$M2 mismatches=${N2:-?} bad-carry rc=$RC3 landed=$M3 mismatches=${N3:-?}"
  if [ "$RC1" -ne 0 ] && [ "$M1" -ge 1 ] && [ "${N1:-0}" -gt 0 ] \
     && [ "$RC2" -ne 0 ] && [ "$M2" -ge 1 ] && [ "${N2:-0}" -gt 0 ] \
     && [ "$RC3" -ne 0 ] && [ "$M3" -ge 1 ] && [ "${N3:-0}" -gt 0 ]; then
    echo "E10.3a SABOTAGE: planted wrong shift, wrong magic and dropped limb carry were all caught; gate exits non-zero"
    exit 1
  fi
  echo "E10.3a SABOTAGE: a planted fault was not caught"
  tail -8 "$TMP/sab_shift.log"
  tail -8 "$TMP/sab_magic.log"
  tail -8 "$TMP/sab_carry.log"
  exit 2
fi

# Default-path untouched check: no import/call of q32_fast in shipping files.
if grep -R -n 'q32_fast' runtime/src/q32.zig runtime/src/vm.zig runtime/src/lila_aot_bridge.zig compiler/src >"$TMP/import.log" 2>/dev/null; then
  bad "default path references q32_fast: $(head -3 "$TMP/import.log")"
else
  ok "default q32/vm/bridge/compiler path has no q32_fast reference (opt-in library only)"
fi

"$BIN" >"$TMP/probe.log" 2>&1; RC=$?
cat "$TMP/probe.log"
if [ "$RC" -eq 0 ] \
   && grep -q 'ROUNDING round-to-nearest-even (RNE) on magnitude' "$TMP/probe.log" \
   && grep -q '^FIXED vectors_mul=810 vectors_div=810 mismatches=0$' "$TMP/probe.log" \
   && grep -q '^RANDOM seed=0xe103a5eed count_mul=262144 count_div=262144 mismatches=0$' "$TMP/probe.log" \
   && grep -q '^EXHAUSTIVE domain_pairs=65536 count_mul=65536 count_div=65536 mismatches=0$' "$TMP/probe.log" \
   && grep -q '^CONST_DIV accepted_range=raw:1..=65535,unscaled_shift32:1..=65535 accepted_divisors=262140 width32=4 width64=131068 width128=131068 build_fail=0 proof_fail=0 bit_checks=3145680 widening_raw_ok=true widening_scaled_ok=true rejected_outside_range=true includes_1_0=true includes_3_0=true largest_accepted=281470681743360$' "$TMP/probe.log" \
   && grep -q '^EDGE cases_fail=0 total_mul_checks=328490 total_div_checks=3474170 total_mismatches=0$' "$TMP/probe.log" \
   && grep -q '^SPEED release=ReleaseFast runs=3 pairs_per_run=11 samples=33 iters=131072 same_machine=yes$' "$TMP/probe.log" \
   && grep -q '^SPEED mul runs=3 ' "$TMP/probe.log" \
   && grep -q '^SPEED div_full runs=3 ' "$TMP/probe.log" \
   && grep -q '^SPEED div_small runs=3 ' "$TMP/probe.log" \
   && grep -q '^SPEED const_scaled3 runs=3 ' "$TMP/probe.log" \
   && grep -q '^SPEED const_scaled1 runs=3 ' "$TMP/probe.log" \
   && grep -q '^SPEED const_raw3 runs=3 ' "$TMP/probe.log" \
   && grep -q '^E10.3A_OK$' "$TMP/probe.log"; then
  ok "exact fixed/random/exhaustive/constant-divisor/edge checks all 0 mismatches (counts above)"
  ok "speed lines present (measured wall-clock, same machine, 3 runs x 11 interleaved pairs, median + range)"
else
  bad "probe checks failed (rc=$RC): $(tail -8 "$TMP/probe.log")"
fi

echo "E10.3a GATE SUMMARY: PASS=$PASS FAIL=$FAIL"
[ "$FAIL" -eq 0 ]
