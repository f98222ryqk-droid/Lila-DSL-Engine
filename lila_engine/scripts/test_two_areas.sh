#!/usr/bin/env bash
# test_two_areas.sh — Q9: one area per cart was a LATENT limit, not a law.
#
# The engine already walked every area box each frame; what it did not do was
# keep an inside edge per box. `signal.zig` had one shared `in_area` bit per
# candidate entity, so two boxes fought over it: the second box never saw its
# own crossing, and once a mover was inside only one of them the pair produced
# a false enter/leave EVERY frame. Measured before the fix:
#   two overlapping boxes, mover inside both then out: 1/6 and 5/0 (want 1/1)
#   two disjoint boxes, mover crosses both once:       27/24 and 24/27 (want 1/1)
# The latch is now one BIT PER BOX (u32 bitmask, dense index in slot order),
# with a named cap (32) and a named refusal above it (exit 7).
#
# The gate proves: the curtain (a shrunk cap refuses by name, its DIAG line
# asserted FIRST), both cart cases exact, one box unchanged, the over-cap cart
# refused by name, and the teeth (a sabotaged temp build that restores the
# shared bit must make the two-box check fail by name).
#
# Usage: scripts/test_two_areas.sh
set -uo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT"
LILAC="$ROOT/compiler/target/release/lilac"
RUNNER="$ROOT/runtime/runner"
OUT="${TMPDIR:-/tmp}/two_areas_gate"
rm -rf "$OUT"; mkdir -p "$OUT"
ZIG="${ZIG:-}"
if [ -z "$ZIG" ]; then
  if command -v zig >/dev/null 2>&1; then ZIG="$(command -v zig)"
  elif [ -x "$HOME/.local/zig/zig" ]; then ZIG="$HOME/.local/zig/zig"
  else echo "two-areas gate: FAIL — no zig"; exit 1; fi
fi

PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); echo "  ok   $*"; }
bad() { FAIL=$((FAIL+1)); echo "  FAIL $*"; }

echo "== two-areas gate =="

for c in two_areas two_areas_apart many_areas move_slide; do
  "$LILAC" build "demo/$c.lila" -o "$OUT/$c.libyte" > "$OUT/$c.build.log" 2>&1 \
    || { echo "  FAIL cannot build demo/$c.lila"; tail -3 "$OUT/$c.build.log"; exit 1; }
done
ok "carts built (two_areas, two_areas_apart, many_areas, move_slide)"

run() { # run <cart> [extra args...] -> writes $OUT/run.log, echoes the exit code
  local cart="$1"; shift
  ( cd "$OUT" && "$RUNNER" "$cart.libyte" --frames 60 --probe --noauto "$@" ) \
    > "$OUT/run.log" 2>&1
  echo $?
}

# ---- 0. TEETH, LANDED FIRST: the cap lever must refuse a cart that passes ----
EXIT="$(run two_areas --area-cap 1)"
if grep -qF "DIAG: area cap overridden to 1 (--area-cap; engine MAX_AREAS 32)" "$OUT/run.log"; then
  ok "sabotage landed: $(grep -F 'DIAG: area cap' "$OUT/run.log")"
else
  bad "sabotage did not land: no --area-cap DIAG line"
fi
if [ "$EXIT" = "7" ] && grep -qF "areas: OVERFLOW latched (2 area boxes requested, cap 1)" "$OUT/run.log"; then
  ok "cap 1 -> exit 7: $(grep -F 'areas:' "$OUT/run.log")"
else
  bad "cap 1 did not refuse by name (exit $EXIT): $(grep -F 'areas:' "$OUT/run.log" || echo none)"
fi
if grep -q "^area:" "$OUT/run.log"; then
  bad "a refused run still printed area lines"
else
  ok "no area line on the refused run (the frame stopped before the boxes)"
fi

# ---- 1. two OVERLAPPING boxes: each keeps its own crossing ----
check_pair() { # check_pair <cart> <want> <label>
  local cart="$1" want="$2" label="$3" exit
  exit="$(run "$cart")"
  local got
  got="$(grep '^area:' "$OUT/run.log" | sed 's/ last=.*//' | tr '\n' '|')"
  local n
  n="$(grep -c '^area:' "$OUT/run.log" || true)"
  if [ "$exit" = "0" ] && [ "$n" = "2" ] && [ "$got" = "$want" ]; then
    ok "$label (exit 0, two lines: ${want//|/ then })"
  else
    bad "$label — want '$want', got '$got' (exit $exit, $n lines)"
  fi
}

check_pair two_areas \
  "area: slot=0 enter=1 leave=1|area: slot=1 enter=1 leave=1|" \
  "two overlapping boxes: both read 1/1 (one crossing each)"

# ---- 2. the control: two DISJOINT boxes (this case always worked) ----
check_pair two_areas_apart \
  "area: slot=0 enter=1 leave=1|area: slot=1 enter=1 leave=1|" \
  "two disjoint boxes: both read 1/1 (no spurious crossing)"

# ---- 3. one box is unchanged to the character ----
EXIT="$(run move_slide)"
if [ "$EXIT" = "0" ] && grep -qxF "area: slot=0 enter=1 leave=1 last=0" "$OUT/run.log"; then
  ok "one box (move_slide): area: slot=0 enter=1 leave=1 last=0"
else
  bad "one box changed: $(grep '^area:' "$OUT/run.log" || echo none) (exit $EXIT)"
fi

# ---- 4. one box over the cap: named refusal, not a silent dead box ----
EXIT="$(run many_areas)"
if [ "$EXIT" = "7" ] && grep -qF "areas: OVERFLOW latched (33 area boxes requested, cap 32)" "$OUT/run.log"; then
  ok "33 boxes -> exit 7: $(grep -F 'areas:' "$OUT/run.log")"
else
  bad "33 boxes did not refuse by name (exit $EXIT): $(grep -F 'areas:' "$OUT/run.log" || echo none)"
fi

# ---- 5. TEETH, LAST: the shared-bit law must FAIL check 1 by name ----
# A temp copy of the runtime with the old law (`bit` = one shared bit, not one
# per box) must bring back 1/6 and 5/0. The gate must then refuse the pair.
mkdir -p "$OUT/sabotage"
cp -r "$ROOT/runtime/src" "$OUT/sabotage/src"
SAB="$OUT/sabotage/src/engine.zig"
sed -i 's/const bit: u32 = @as(u32, 1) << @intCast(k);/const bit: u32 = 1; \/\/ SABOTAGE: the old shared bit/' "$SAB"
if grep -qF "SABOTAGE: the old shared bit" "$SAB"; then
  ok "sabotage landed: one shared inside bit (the pre-Q9 law)"
else
  bad "sabotage did not land: the bit line changed"
fi
( cd "$OUT/sabotage" && "$ZIG" build-exe src/runner.zig -O ReleaseSafe -lc ) > "$OUT/sabotage/build.log" 2>&1
if [ -x "$OUT/sabotage/runner" ]; then
  ( cd "$OUT" && "$OUT/sabotage/runner" two_areas.libyte --frames 60 --probe --noauto ) \
    > "$OUT/sabotage/run.log" 2>&1
  SABGOT="$(grep '^area:' "$OUT/sabotage/run.log" | sed 's/ last=.*//' | tr '\n' '|')"
  if [ "$SABGOT" = "area: slot=0 enter=1 leave=1|area: slot=1 enter=1 leave=1|" ]; then
    bad "the sabotaged build still reads 1/1 — the check has no teeth"
  else
    ok "teeth: the shared-bit build reads '$SABGOT' — check 1 would FAIL by name"
  fi
else
  bad "sabotage build failed"; tail -5 "$OUT/sabotage/build.log"
fi

echo
if [ "$FAIL" -eq 0 ]; then
  echo "two-areas gate: ALL GREEN ($PASS checks)"; exit 0
fi
echo "two-areas gate: FAIL ($PASS ok, $FAIL failed)"; exit 1
