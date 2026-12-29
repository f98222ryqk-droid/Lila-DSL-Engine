#!/usr/bin/env bash
# Slice B5: post-FX bloom veil + ACES tonemap WGSL twin, frame-hash parity.
#
# What this proves, in one run:
#   1. the Zig reference (`runtime/src/postfx.zig`, driven by
#      `runtime/src/probe_postfx_twin.zig`) shades a 96 x 64 frame (6,144
#      pixels): bloom veil add, saturation, contrast, vignette, the Narkowicz
#      ACES fit from `present.tonemap`, the 4x4 Bayer dither from
#      `present.bayer4`, then the 8-bit quantize;
#   2. the WGSL twin (`runtime/src/postfx.wgsl`) runs on a real WebGPU device
#      (Dawn on SwiftShader) on the same bytes and every RGBA pixel word is
#      IDENTICAL: diff = 0, and both sides print the same 64-bit frame hash;
#   3. the frame is not vacuous: all 6,144 pixels are lit.
#
#   --sabotage runs two faults and requires both to be CAUGHT (gate exits
#   NON-ZERO per AGENTS.md 3.2):
#     (a) the WGSL twin's ACES numerator coefficient 2.51 -> 2.61;
#     (b) the shipped Zig law's contrast pivot 0.18 -> 0.1801.
#   Each fault is proven to have landed by a grep of the patched line before
#   its result is accepted; the shipped file is restored in an EXIT trap.
#
# Usage: bash lila_engine/scripts/test_B5.sh [--sabotage]
set -u
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
ZIG="${ZIG:-$HOME/.local/zig/zig}"
OUT="$ROOT/build/postfx_twin"
PASS=0; FAIL=0
ok(){ PASS=$((PASS+1)); echo "PASS: $*"; }
bad(){ FAIL=$((FAIL+1)); echo "FAIL: $*"; }
SAB=0; [ "${1:-}" = "--sabotage" ] && SAB=1
[ -x "$ZIG" ] || { echo "error: no zig at $ZIG" >&2; exit 2; }
mkdir -p "$OUT"

run_probe(){
  ( cd "$ROOT/runtime" && "$ZIG" run -OReleaseFast src/probe_postfx_twin.zig ) > "$OUT/probe.log" 2>&1
}
run_wgsl(){
  POSTFX_TWIN_DIR="$OUT" POSTFX_TWIN_WGSL="${1:-$ROOT/runtime/src/postfx.wgsl}" node "$ROOT/tools/postfx_twin_wgsl.mjs" > "$OUT/wgsl.log" 2>&1
}
plines(){ grep -oE 'POSTFX TWIN pixels=[0-9]+ words=[0-9]+ lit=[0-9]+ hash=0x[0-9A-F]+' "$OUT/probe.log" | tail -1; }
wlines(){ grep -oE 'POSTFX TWIN diff=[0-9]+ pixels=[0-9]+ hash=0x[0-9A-F]+' "$OUT/wgsl.log" | tail -1; }

if [ "$SAB" -eq 1 ]; then
  # ---------- fault (a): WGSL ACES coefficient ---------------------------
  cp "$ROOT/runtime/src/postfx.wgsl" "$OUT/twin_sab.wgsl"
  sed -i 's/2.51 \* y/2.61 * y/' "$OUT/twin_sab.wgsl"
  if grep -q '2.61 \* y' "$OUT/twin_sab.wgsl"; then echo "SABOTAGE (a) wgsl ACES 2.51 -> 2.61 landed"; else echo "SABOTAGE (a) NOT APPLIED"; exit 2; fi
  run_probe
  run_wgsl "$OUT/twin_sab.wgsl"; rca=$?
  la="$(wlines)"
  echo "   sabotage(a) twin: $la exit=$rca"
  ca=0
  if [ $rca -ne 0 ] && echo "$la" | grep -qE 'diff=[1-9][0-9]* '; then ca=1; echo "SABOTAGE (a) caught: the ACES fault breaks the frame"; fi

  # ---------- fault (b): shipped Zig contrast pivot ----------------------
  LAWHO="$ROOT/runtime/src/postfx.zig"
  cp "$LAWHO" "$OUT/law.bak"
  restore_law(){ cp "$OUT/law.bak" "$LAWHO"; }
  trap restore_law EXIT
  sed -i 's/const pivot: f32 = 0.18;/const pivot: f32 = 0.1801;/' "$LAWHO"
  if grep -q '0.1801' "$LAWHO"; then echo "SABOTAGE (b) shipped zig contrast pivot 0.18 -> 0.1801 landed"; else echo "SABOTAGE (b) NOT APPLIED"; exit 2; fi
  run_probe; rpb=$?
  restore_law
  [ $rpb -eq 0 ] || { echo "SABOTAGE (b) probe failed: $(tail -3 "$OUT/probe.log")"; exit 2; }
  run_wgsl; rcb=$?
  lb="$(wlines)"
  echo "   sabotage(b) shipped zig: $lb exit=$rcb"
  cb=0
  if [ $rcb -ne 0 ] && echo "$lb" | grep -qE 'diff=[1-9][0-9]* '; then cb=1; echo "SABOTAGE (b) caught: a change in the shipped Zig law moves the frame"; fi

  if [ $ca -eq 1 ] && [ $cb -eq 1 ]; then
    echo "SABOTAGE OK: both faults landed and fail the frame-hash parity (gate exits non-zero)"
    exit 1
  fi
  echo "SABOTAGE VACUOUS: caught (a)=$ca (b)=$cb"
  exit 0
fi

# ---------- clean run ------------------------------------------------------
run_probe || { bad "Zig probe failed: $(tail -3 "$OUT/probe.log")"; exit 1; }
PL="$(plines)"
echo "   zig : $PL"
echo "$PL" | grep -q 'pixels=6144 words=6144' && ok "Zig reference: 96 x 64 frame, 6,144 pixel words" || bad "unexpected Zig counts: $PL"
echo "$PL" | grep -qE 'lit=6144' && ok "all 6,144 pixels are lit (the frame is not vacuous)" || bad "too few lit pixels: $PL"

run_wgsl; rc=$?
WL="$(wlines)"
echo "   wgsl: $WL"
[ $rc -eq 0 ] && ok "WGSL twin matches the Zig frame pixel for pixel (diff = 0)" || bad "WGSL frame differs: $(tail -2 "$OUT/wgsl.log")"
ZH="$(echo "$PL" | grep -oE 'hash=0x[0-9A-F]+' | cut -d= -f2)"
WH="$(echo "$WL" | grep -oE 'hash=0x[0-9A-F]+' | cut -d= -f2)"
[ -n "$ZH" ] && [ "$ZH" = "$WH" ] && ok "frame-hash parity: both sides print $ZH" || bad "frame hash differs: zig $ZH wgsl $WH"

echo "B5 RESULT: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ] || exit 1
echo "B5 OK: post-FX bloom + ACES tonemap twin is pixel-identical (frame hash $ZH)"
exit 0
