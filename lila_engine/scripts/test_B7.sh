#!/usr/bin/env bash
# Slice B7: skeletal blend and skinning parity.
#
# What this proves, in one run:
#   1. the SHIPPED `runtime/src/skinning.zig` (f32) matches an f64 evaluation of
#      the same linear-blend definition over 256 vertices x 24 bones x 4 weighted
#      joints: worst absolute deviation <= 1e-5, worst per-component relative
#      deviation <= 1e-4 (with a 1e-6 floor), worst ulp distance <= 512;
#   2. the weights are normalized: the same weights scaled to sum 3.0 blend to
#      the same matrix (within 1e-5);
#   3. rigid skinning is the one-bone case: a weight-1 joint blends to that exact
#      matrix, 16 of 16 entries bit-identical;
#   4. the degenerate case is defined: no weights give the zero matrix and the
#      origin;
#   5. integer translation on integer vertices is exact (256 of 256 components),
#      the case the fixed-point `render3d.skin3` covers.
#
#   --sabotage patches the shipped law twice and requires BOTH faults to be
#   CAUGHT (gate exits NON-ZERO per AGENTS.md 3.2):
#     (a) the blend stops normalizing the weight sum (`wsum != 1` -> `false`):
#         the deviation from the reference blows up and norm_exact goes false;
#     (b) every weight uses the first joint (`joints[skin.joints[0]]`): the
#         deviation blows up.
#   Each fault is proven to have landed by a grep of the patched line before its
#   result is accepted; the shipped file is restored in an EXIT trap.
#
# Usage: bash lila_engine/scripts/test_B7.sh [--sabotage]
set -u
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
ZIG="${ZIG:-$HOME/.local/zig/zig}"
OUT="$ROOT/build/skin_probe"
PASS=0; FAIL=0
ok(){ PASS=$((PASS+1)); echo "PASS: $*"; }
bad(){ FAIL=$((FAIL+1)); echo "FAIL: $*"; }
SAB=0; [ "${1:-}" = "--sabotage" ] && SAB=1
[ -x "$ZIG" ] || { echo "error: no zig at $ZIG" >&2; exit 2; }
mkdir -p "$OUT"
LAW="$ROOT/runtime/src/skinning.zig"

probe(){ ( cd "$ROOT/runtime" && "$ZIG" run -OReleaseFast src/probe_skinning.zig ) 2>&1 | grep -oE 'SKIN verts=[0-9]+ bones=[0-9]+ max_abs=[^ ]+ max_rel=[^ ]+ max_ulp=[0-9]+ norm_exact=[a-z]+ one_bone=[0-9]+/16 zero_ok=[a-z]+ int_exact=[0-9]+/[0-9]+' | tail -1; }
field(){ echo "$1" | grep -oE "$2=[^ ]+" | cut -d= -f2; }
gt(){ awk -v a="$1" -v b="$2" 'BEGIN{exit !(a+0 > b+0)}'; }

if [ "$SAB" -eq 1 ]; then
  cp "$LAW" "$OUT/law.bak"
  restore(){ cp "$OUT/law.bak" "$LAW"; }
  trap restore EXIT

  # ---------- fault (a): the blend stops normalizing -----------------------
  sed -i 's/if (wsum != 1) {/if (false) {/' "$LAW"
  if grep -q 'if (false) {' "$LAW"; then echo "SABOTAGE (a) blend normalization dropped landed"; else echo "SABOTAGE (a) NOT APPLIED"; exit 2; fi
  ra="$(probe)"; restore
  echo "   sabotage(a): $ra"
  aa="$(field "$ra" max_abs)"; na="$(field "$ra" norm_exact)"
  ca=0
  if [ -n "$aa" ] && { gt "$aa" 1e-5 || [ "$na" = "false" ]; }; then
    ca=1; echo "SABOTAGE (a) caught: max_abs=$aa norm_exact=$na"
  fi

  # ---------- fault (b): every weight uses the first joint -----------------
  sed -i 's/const j = joints\[skin.joints\[k\]\];/const j = joints[skin.joints[0]];/' "$LAW"
  if grep -q 'joints\[skin.joints\[0\]\]' "$LAW"; then echo "SABOTAGE (b) wrong joint index landed"; else echo "SABOTAGE (b) NOT APPLIED"; exit 2; fi
  rb="$(probe)"; restore
  echo "   sabotage(b): $rb"
  ab="$(field "$rb" max_abs)"
  cb=0
  if [ -n "$ab" ] && gt "$ab" 1e-5; then cb=1; echo "SABOTAGE (b) caught: max_abs=$ab"; fi

  if [ $ca -eq 1 ] && [ $cb -eq 1 ]; then
    echo "SABOTAGE OK: both faults landed and break the parity check (gate exits non-zero)"
    exit 1
  fi
  echo "SABOTAGE VACUOUS: caught (a)=$ca (b)=$cb"
  exit 0
fi

# ---------- clean run ------------------------------------------------------
L="$(probe)"
[ -n "$L" ] || { bad "probe produced no SKIN line"; exit 1; }
echo "   probe: $L"

VERTS="$(field "$L" verts)"; BONES="$(field "$L" bones)"
MA="$(field "$L" max_abs)"; MR="$(field "$L" max_rel)"; MU="$(field "$L" max_ulp)"
NE="$(field "$L" norm_exact)"; OB="$(field "$L" one_bone)"
ZO="$(field "$L" zero_ok)"; IE="$(field "$L" int_exact)"

[ "$VERTS" = "256" ] && [ "$BONES" = "24" ] && ok "scene: 256 vertices, 24 bones, 4 weighted joints per vertex" || bad "unexpected scene: $VERTS verts, $BONES bones"
gt "$MA" 1e-5 && bad "max_abs $MA exceeds 1e-5" || ok "f32 law vs f64 reference: max_abs=$MA (bound 1e-5)"
gt "$MR" 1e-4 && bad "max_rel $MR exceeds 1e-4" || ok "worst per-component relative deviation: max_rel=$MR (bound 1e-4)"
gt "$MU" 512 && bad "max_ulp $MU exceeds 512" || ok "worst ulp distance: max_ulp=$MU (bound 512)"
[ "$NE" = "true" ] && ok "weights normalized: scaling the weights to sum 3.0 gives the same blend" || bad "normalization failed (norm_exact=$NE)"
[ "$OB" = "16/16" ] && ok "rigid is the one-bone case: weight-1 joint blends to that exact matrix (16/16)" || bad "one-bone blend is not bit-identical: $OB"
[ "$ZO" = "true" ] && ok "degenerate case defined: no weights -> zero matrix and the origin" || bad "zero-weight case is not the zero matrix"
[ "$IE" = "256/256" ] && ok "integer translation on integer vertices is exact: $IE components" || bad "integer leg not exact: $IE"

echo "B7 RESULT: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ] || exit 1
echo "B7 OK: blend + skin match the f64 reference (max_abs=$MA, max_ulp=$MU), one-bone exact, 256/256 integer components"
exit 0
