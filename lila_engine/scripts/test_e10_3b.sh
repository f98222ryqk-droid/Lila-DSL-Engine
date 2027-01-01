#!/usr/bin/env bash
# scripts/test_e10_3b.sh — Slice E10.3b gate: range-narrowed Q32.32 storage planning.
#
# Normal run asserts, with measured counts only:
#   - fixed planner cases: constants, arithmetic, global/field stores, Phi join,
#     call clobber widening, storage feedback widening, explicit initial range;
#   - randomized sweeps: 65,536 random ranges, 65,536 random interval-op cases,
#     256 random modules x 64 slots = 16,384 planned slots, seeded;
#   - exhaustive small-width cases: all 65,536 signed-16 values, all 65,536
#     unsigned-16 values, all 32,896 signed-8 intervals and all 32,896
#     unsigned-8 intervals; width minimality and round-trip exactness checked;
#   - synthetic size plan (64 slots) and planner wall-clock time are printed;
#     the shipped compiler/runtime does not call the pass, so shipped size and
#     runtime speed effect is zero (checked by the default-path grep below);
#   - default path unchanged: no q32_storage/q32_fast reference in lib.rs,
#     codegen.rs, ssa_ctx.rs, q32.zig, vm.zig or lila_aot_bridge.zig.
#
# --sabotage plants two planner faults: under-narrowing every width by one
# standard step (`bad-width`) and zero-extending signed narrow stores
# (`bad-pack`). Both must land with mismatches and a non-zero probe exit, then
# the gate exits non-zero.
set -u
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
export PATH="$HOME/.cargo/bin:$HOME/.local/zig:$PATH"
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT
PASS=0; FAIL=0
ok() { echo "PASS: $*"; PASS=$((PASS+1)); }
bad() { echo "FAIL: $*"; FAIL=$((FAIL+1)); }
cd "$ROOT" || exit 2

BIN="$ROOT/compiler/target/release/examples/e10_3b_probe"
cargo build --release --manifest-path "$ROOT/compiler/Cargo.toml" --example e10_3b_probe \
  >"$TMP/build.log" 2>&1
if [ -x "$BIN" ]; then
  ok "built e10_3b_probe (release)"
else
  bad "probe build failed: $(tail -12 "$TMP/build.log")"
  echo "E10.3b GATE SUMMARY: PASS=$PASS FAIL=$FAIL"
  exit 2
fi

if [ "${1:-}" = "--sabotage" ]; then
  echo "== E10.3b sabotage legs: under-narrow width one step, zero-extend signed narrow pack"
  "$BIN" bad-width >"$TMP/sab_width.log" 2>&1; RC1=$?
  "$BIN" bad-pack >"$TMP/sab_pack.log" 2>&1; RC2=$?
  M1=$(grep -c 'SABOTAGE landed: bad-width' "$TMP/sab_width.log" || true)
  M2=$(grep -c 'SABOTAGE landed: bad-pack' "$TMP/sab_pack.log" || true)
  N1=$(grep -o 'mismatches=[0-9]*' "$TMP/sab_width.log" | tail -1 | cut -d= -f2)
  N2=$(grep -o 'mismatches=[0-9]*' "$TMP/sab_pack.log" | tail -1 | cut -d= -f2)
  echo "SABOTAGE REPORT: bad-width rc=$RC1 landed=$M1 mismatches=${N1:-?} bad-pack rc=$RC2 landed=$M2 mismatches=${N2:-?}"
  if [ "$RC1" -ne 0 ] && [ "$M1" -ge 1 ] && [ "${N1:-0}" -gt 0 ] \
     && [ "$RC2" -ne 0 ] && [ "$M2" -ge 1 ] && [ "${N2:-0}" -gt 0 ]; then
    echo "E10.3b SABOTAGE: planted wrong width and wrong pack were both caught; gate exits non-zero"
    exit 1
  fi
  echo "E10.3b SABOTAGE: a planted fault was not caught"
  tail -8 "$TMP/sab_width.log"
  tail -8 "$TMP/sab_pack.log"
  exit 2
fi

if grep -R -n -E 'q32_storage|q32_fast' \
   compiler/src/lib.rs compiler/src/codegen.rs compiler/src/opt/ssa_ctx.rs \
   runtime/src/q32.zig runtime/src/vm.zig runtime/src/lila_aot_bridge.zig \
   >"$TMP/import.log" 2>/dev/null; then
  bad "default path references q32_storage/q32_fast: $(head -3 "$TMP/import.log")"
else
  ok "default compiler/runtime path has no q32_storage or q32_fast reference (standalone planner only)"
fi

"$BIN" >"$TMP/probe.log" 2>&1; RC=$?
cat "$TMP/probe.log"
if [ "$RC" -eq 0 ] \
   && grep -q '^FIXED cases=4 checks=65 mismatches=0$' "$TMP/probe.log" \
   && grep -q '^RANDOM seed=0xe103b5eed0001 range_count=65536 ops_count=65536 plan_modules=256 plan_slots=16384 checks=147456 mismatches=0$' "$TMP/probe.log" \
   && grep -q '^EXHAUSTIVE values_s16=65536 values_u16=65536 intervals_s8=32896 intervals_u8=32896 checks=196864 mismatches=0$' "$TMP/probe.log" \
   && grep -q '^SIZE slots=64 before_bytes=512 after_bytes=64 saved_bytes=448$' "$TMP/probe.log" \
   && grep -Eq '^SPEED profile=release runs=21 slots=512 insts=1024 median_ns=[0-9]+ min_ns=[0-9]+ max_ns=[0-9]+$' "$TMP/probe.log" \
   && grep -q '^E10.3B_OK$' "$TMP/probe.log"; then
  ok "exact fixed/random/exhaustive checks all 0 mismatches (counts above)"
  ok "size plan line is the measured 512B -> 64B plan (448B saved on the synthetic 64-slot module)"
  ok "planner speed line is measured wall-clock (21 runs, median + range)"
else
  bad "probe checks failed (rc=$RC): $(tail -8 "$TMP/probe.log")"
fi

echo "E10.3b GATE SUMMARY: PASS=$PASS FAIL=$FAIL"
[ "$FAIL" -eq 0 ]
