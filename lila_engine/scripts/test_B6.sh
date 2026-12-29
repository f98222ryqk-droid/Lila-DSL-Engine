#!/usr/bin/env bash
# Slice B6: frustum culling and instancing batching; pixel-hash parity and draw
# count.
#
# What this proves, in one run:
#   1. the SHIPPED `runtime/src/batch.zig` culls a 1,088-instance scene against a
#      6-plane frustum (1,056 in front of the near plane) and groups the
#      survivors by kind with a stable counting sort: 3 draw calls, not 1,056;
#   2. the picture does not change: the culled + batched frame and the unculled
#      one-draw-per-instance frame are IDENTICAL, byte for byte (diff_bytes = 0)
#      and hash for hash (pixel-hash parity);
#   3. the cull is not vacuous (it drops 204 instances) and the batch is not
#      empty (884 survive).
#
#   --sabotage patches the shipped law twice and requires BOTH faults to be
#   CAUGHT (gate exits NON-ZERO per AGENTS.md 3.2):
#     (a) the sphere test loses most of its radius margin (`dist < -r` ->
#         `dist < -r * 0.1`): instances that straddle a frustum plane vanish
#         from the picture;
#     (b) every batch carries only half its instances (`counts[kind] / 2`):
#         pixels inside the missing half of each batch disappear.
#   Each fault is proven to have landed by a grep of the patched line before its
#   result is accepted; the shipped file is restored in an EXIT trap.
#
# Usage: bash lila_engine/scripts/test_B6.sh [--sabotage]
set -u
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
ZIG="${ZIG:-$HOME/.local/zig/zig}"
OUT="$ROOT/build/batch_probe"
PASS=0; FAIL=0
ok(){ PASS=$((PASS+1)); echo "PASS: $*"; }
bad(){ FAIL=$((FAIL+1)); echo "FAIL: $*"; }
SAB=0; [ "${1:-}" = "--sabotage" ] && SAB=1
[ -x "$ZIG" ] || { echo "error: no zig at $ZIG" >&2; exit 2; }
mkdir -p "$OUT"
LAW="$ROOT/runtime/src/batch.zig"

probe(){ ( cd "$ROOT/runtime" && "$ZIG" run -OReleaseFast src/probe_batch.zig ) 2>&1 | grep -oE 'BATCH culled=[0-9]+ kept=[0-9]+ instances=[0-9]+ draws_brute=[0-9]+ draws_batched=[0-9]+ hash_brute=0x[0-9A-F]+ hash_batched=0x[0-9A-F]+ diff_bytes=[0-9]+' | tail -1; }

field(){ echo "$1" | grep -oE "$2=[^ ]+" | cut -d= -f2; }

if [ "$SAB" -eq 1 ]; then
  cp "$LAW" "$OUT/law.bak"
  restore(){ cp "$OUT/law.bak" "$LAW"; }
  trap restore EXIT

  # ---------- fault (a): cull loses the radius margin ----------------------
  sed -i 's/if (dist < -r) return false;/if (dist < -r * 0.1) return false;/' "$LAW"
  if grep -q 'dist < -r \* 0.1' "$LAW"; then echo "SABOTAGE (a) cull radius margin -r -> -r*0.1 landed"; else echo "SABOTAGE (a) NOT APPLIED"; exit 2; fi
  ra="$(probe)"; restore
  echo "   sabotage(a): $ra"
  da="$(field "$ra" diff_bytes)"
  ca=0
  if [ -n "$da" ] && [ "$da" -gt 0 ]; then ca=1; echo "SABOTAGE (a) caught: $da frame bytes change when the cull eats straddlers"; fi

  # ---------- fault (b): batching drops one instance per batch -------------
  sed -i 's/\.count = counts\[kind\] }/.count = counts[kind] \/ 2 }/' "$LAW"
  if grep -q 'counts\[kind\] / 2' "$LAW"; then echo "SABOTAGE (b) batch count halved landed"; else echo "SABOTAGE (b) NOT APPLIED"; exit 2; fi
  rb="$(probe)"; restore
  echo "   sabotage(b): $rb"
  db="$(field "$rb" diff_bytes)"
  cb=0
  if [ -n "$db" ] && [ "$db" -gt 0 ]; then cb=1; echo "SABOTAGE (b) caught: $db frame bytes change when each batch carries half its instances"; fi

  if [ $ca -eq 1 ] && [ $cb -eq 1 ]; then
    echo "SABOTAGE OK: both faults landed and move the picture (gate exits non-zero)"
    exit 1
  fi
  echo "SABOTAGE VACUOUS: caught (a)=$ca (b)=$cb"
  exit 0
fi

# ---------- clean run ------------------------------------------------------
L="$(probe)"
[ -n "$L" ] || { bad "probe produced no BATCH line"; exit 1; }
echo "   probe: $L"

INST="$(field "$L" instances)"
CULLED="$(field "$L" culled)"
KEPT="$(field "$L" kept)"
DB="$(field "$L" draws_brute)"
DC="$(field "$L" draws_batched)"
HB="$(field "$L" hash_brute)"
HC="$(field "$L" hash_batched)"
DIFF="$(field "$L" diff_bytes)"

[ "$INST" = "1088" ] && ok "scene: 1,088 instances in 3 kinds" || bad "unexpected instance count: $INST"
[ "$((CULLED + KEPT))" = "1088" ] && ok "cull accounting closes: $CULLED culled + $KEPT kept = 1,088" || bad "cull accounting: $CULLED + $KEPT != 1088"
[ "$CULLED" -gt 0 ] && ok "the cull is not vacuous: $CULLED instances dropped" || bad "cull dropped nothing"
[ "$KEPT" -gt 0 ] && ok "the batch is not empty: $KEPT instances survive" || bad "nothing survived the cull"
[ "$DB" -gt 1000 ] && ok "reference draw count: $DB one-instance draws (no cull, no batching)" || bad "reference draw count too low: $DB"
[ "$DC" -le 3 ] && [ "$DC" -ge 1 ] && ok "batched draw count: $DC draw calls (one per kind) vs $DB" || bad "batched draw count: $DC"
[ "$DIFF" = "0" ] && ok "pixel parity: the batched frame and the reference frame differ in 0 bytes" || bad "frames differ in $DIFF bytes"
[ -n "$HB" ] && [ "$HB" = "$HC" ] && ok "pixel-hash parity: both frames hash to $HB" || bad "frame hashes differ: $HB vs $HC"

echo "B6 RESULT: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ] || exit 1
echo "B6 OK: $DB draws -> $DC, $CULLED instances culled, frame unchanged (hash $HB)"
exit 0
