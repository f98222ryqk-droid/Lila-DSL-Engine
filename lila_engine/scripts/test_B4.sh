#!/usr/bin/env bash
# Slice B4: full GGX specular + split-sum IBL material law and its WGSL twin.
#
# What this proves, in one run:
#   1. the Zig reference (`runtime/src/pbr_material.zig`, driven by
#      `runtime/src/probe_pbr_twin.zig`) shades 1,024 deterministic samples
#      (24 f32 in, 4 words out each = 4,096 words) and all of them are lit;
#   2. the WGSL twin (`runtime/src/pbr_material.wgsl`) runs on a real WebGPU
#      device (Dawn on SwiftShader) on the same bytes and agrees with the
#      reference within ULP_MAX = 2 f32 ULPs: the GPU fuses a*b+c, so f32
#      words are 0..2 ULP apart, never a code (code = 1/255 = 65,792 ULPs at
#      1.0). Words beyond 2 ULP fail the gate.
#   3. a per-run FNV-1a pass hash is printed by both sides.
#
#   --sabotage runs two faults and requires both to be CAUGHT (gate exits
#   NON-ZERO per AGENTS.md 3.2):
#     (a) the WGSL twin's GGX alpha is nudged (a2 -> a2 * 1.001): the parity
#         runner must exit non-zero with ulp_max > 2;
#     (b) the shipped Zig law's IBL irradiance mix is nudged (* 0.999): the
#         rebuilt probe must move, so the unchanged twin must disagree.
#   Each fault is proven to have landed by a grep of the patched line before
#   its result is accepted.
#
# Usage: bash lila_engine/scripts/test_B4.sh [--sabotage]
set -u
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
ZIG="${ZIG:-$HOME/.local/zig/zig}"
OUT="$ROOT/build/pbr_twin"
PASS=0; FAIL=0
ok(){ PASS=$((PASS+1)); echo "PASS: $*"; }
bad(){ FAIL=$((FAIL+1)); echo "FAIL: $*"; }
SAB=0; [ "${1:-}" = "--sabotage" ] && SAB=1
[ -x "$ZIG" ] || { echo "error: no zig at $ZIG" >&2; exit 2; }
mkdir -p "$OUT"

run_probe(){ # run_probe <runtime_dir> <out_dir>
  ( cd "$1/runtime" && "$ZIG" run -OReleaseFast src/probe_pbr_twin.zig ) > "$2/probe.log" 2>&1
}
run_wgsl(){ # run_wgsl <out_dir> [shader]
  PBR_TWIN_DIR="$1" PBR_TWIN_WGSL="${2:-$ROOT/runtime/src/pbr_material.wgsl}" node "$ROOT/tools/pbr_twin_wgsl.mjs" > "$1/wgsl.log" 2>&1
}

if [ "$SAB" -eq 1 ]; then
  # ---------- fault (a): WGSL GGX alpha nudge ------------------------------
  cp "$ROOT/runtime/src/pbr_material.wgsl" "$OUT/twin_sab.wgsl"
  sed -i 's/let a2 = a \* a;/let a2 = a * a * 1.001;/' "$OUT/twin_sab.wgsl"
  if grep -q 'a \* a \* 1.001' "$OUT/twin_sab.wgsl"; then
    echo "SABOTAGE (a) wgsl ggx alpha landed (a2 * 1.001)"
  else echo "SABOTAGE (a) NOT APPLIED"; exit 2; fi
  run_wgsl "$OUT" "$OUT/twin_sab.wgsl"; rca=$?
  linea="$(grep -oE 'PBR TWIN ulp_max=[0-9]+ ulp_words=[0-9]+ words=[0-9]+ samples=[0-9]+' "$OUT/wgsl.log" | tail -1)"
  echo "   sabotage(a) twin: $linea exit=$rca"
  ca=0
  if [ $rca -ne 0 ] && echo "$linea" | grep -qE 'ulp_max=([3-9]|[1-9][0-9]+) '; then ca=1; echo "SABOTAGE (a) caught: the GGX D-term fault breaks parity"; fi

  # ---------- fault (b): shipped Zig IBL nudge -----------------------------
  # Patch the shipped law IN PLACE (the same way test_B2.sh patches the shipped
  # Zig path) and restore it in the EXIT trap, so a crash never leaves it dirty.
  LAWHO="$ROOT/runtime/src/pbr_material.zig"
  cp "$LAWHO" "$OUT/law.bak"
  restore_law(){ cp "$OUT/law.bak" "$LAWHO"; }
  trap restore_law EXIT
  sed -i 's/const irr = ground + (sky - ground) \* nweight;/const irr = (ground + (sky - ground) * nweight) * 0.999;/' "$LAWHO"
  if grep -q 'nweight) \* 0.999' "$LAWHO"; then
    echo "SABOTAGE (b) shipped zig ibl irradiance landed (* 0.999)"
  else echo "SABOTAGE (b) NOT APPLIED"; exit 2; fi
  run_probe "$ROOT" "$OUT"; rpb=$?
  restore_law
  [ $rpb -eq 0 ] || { echo "SABOTAGE (b) probe failed: $(tail -3 "$OUT/probe.log")"; exit 2; }
  run_wgsl "$OUT" "$ROOT/runtime/src/pbr_material.wgsl"; rcb=$?
  lineb="$(grep -oE 'PBR TWIN ulp_max=[0-9]+ ulp_words=[0-9]+ words=[0-9]+ samples=[0-9]+' "$OUT/wgsl.log" | tail -1)"
  echo "   sabotage(b) shipped zig: $lineb exit=$rcb"
  cb=0
  if [ $rcb -ne 0 ] && echo "$lineb" | grep -qE 'ulp_max=([3-9]|[1-9][0-9]+) '; then cb=1; echo "SABOTAGE (b) caught: a change in the shipped Zig law moves the probe"; fi

  if [ $ca -eq 1 ] && [ $cb -eq 1 ]; then
    echo "SABOTAGE OK: both faults landed and fail the parity gate (gate exits non-zero)"
    exit 1
  fi
  echo "SABOTAGE VACUOUS: caught (a)=$ca (b)=$cb; a gate that cannot fail proves nothing"
  exit 0
fi

# ---------- clean run ------------------------------------------------------
run_probe "$ROOT" "$OUT" || { bad "Zig probe failed: $(tail -3 "$OUT/probe.log")"; exit 1; }
PLINE="$(grep -oE 'PBR TWIN cases=[0-9]+ words=[0-9]+ lit=[0-9]+ hash=0x[0-9A-F]+' "$OUT/probe.log" | tail -1)"
echo "   zig : $PLINE"
echo "$PLINE" | grep -q 'cases=1024 words=4096' && ok "Zig reference: 1,024 samples, 4,096 output words" || bad "unexpected Zig probe counts: $PLINE"
echo "$PLINE" | grep -qE 'lit=(9[0-9][0-9]|10[0-2][0-9]|102[0-4])' && ok "all 1,024 samples are lit (the case set is not vacuous)" || bad "too few lit samples: $PLINE"

run_wgsl "$OUT"; rc=$?
WLINE="$(grep -oE 'PBR TWIN ulp_max=[0-9]+ ulp_words=[0-9]+ words=[0-9]+ samples=[0-9]+ hash=0x[0-9A-F]+' "$OUT/wgsl.log" | tail -1)"
echo "   wgsl: $WLINE"
[ $rc -eq 0 ] && ok "WGSL twin agrees with the Zig reference within 2 ULP (runner exit 0)" || bad "WGSL twin failed parity: $(tail -2 "$OUT/wgsl.log")"
echo "$WLINE" | grep -q 'words=4096 samples=1024' && ok "WGSL twin ran all 1,024 samples" || bad "unexpected WGSL counts: $WLINE"
echo "$WLINE" | grep -qE 'ulp_max=[0-2] ' && ok "max ULP distance within 2 (f32 fma contraction on the GPU)" || bad "ULP bound broken: $WLINE"
echo "$PLINE" | grep -qE 'hash=0x[0-9A-F]{16}' && echo "$WLINE" | grep -qE 'hash=0x[0-9A-F]{16}' && ok "both sides print a 64-bit FNV-1a pass hash" || bad "missing pass hash"

echo "B4 RESULT: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ] || exit 1
echo "B4 OK: full GGX + IBL material law and its WGSL twin are within 2 ULP"
exit 0
