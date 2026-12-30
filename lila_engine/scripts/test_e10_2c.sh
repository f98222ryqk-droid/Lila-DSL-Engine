#!/usr/bin/env bash
# scripts/test_e10_2c.sh — Slice E10.2c gate: static VDG repair loop ON by default.
#
# Normal run asserts, with measured numbers only:
#   - default Turbo build (LILA_E10_2_BUILD_REPAIR unset) runs the E10.2 loop:
#     it reports auto_vdg_tier1_proved=100 auto_vdg_tier1_total=100
#     auto_vdg_refuted=0, auto_repairs_total=0, no [auto-healed]; its cart is
#     byte-identical to the opt-out build (LILA_E10_2_BUILD_REPAIR=0);
#   - opt-out build (LILA_E10_2_BUILD_REPAIR=0) disables the loop:
#     auto_vdg_tier1_total=0, auto_vdg_tier1_proved=0, no [auto-healed];
#   - repairable build fixture (LILA_SABOTAGE_FOLD=1, no env var):
#     repairs 1 function, logs the exact [auto-healed] line once, re-verifies
#     PROVED 1/1 (auto_vdg_tier1_proved=1 total=1 refuted=0);
#   - broken build fixture (4 refuted functions, LILA_SABOTAGE_FOLD=1, no env):
#     repairs 3, fails after the cap, names surviving f4@b0.store5 with witness;
#   - opt-out unblocks the broken fixture: rc=0, auto_vdg_tier1_total=0,
#     no E10.2 [auto-healed] line.
#
# --sabotage disables the verbatim revert (LILA_E10_2_SABOTAGE=no-revert) on
# the default-on build path, asserts the marker/error/survivor landed, then
# exits non-zero to prove the gate catches a build that cannot repair.
set -u
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
LILAC="${LILAC:-$ROOT/compiler/target/release/lilac}"
export PATH="$HOME/.cargo/bin:$PATH:$HOME/.local/zig:$HOME/.local/lua"
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT
PASS=0; FAIL=0
ok() { echo "PASS: $*"; PASS=$((PASS+1)); }
bad() { echo "FAIL: $*"; FAIL=$((FAIL+1)); }

[ -x "$LILAC" ] || { echo "FAIL: no lilac at $LILAC"; exit 2; }
cd "$ROOT" || exit 2

if [ "${1:-}" = "--sabotage" ]; then
  echo "== E10.2c sabotage leg: default-on build with verbatim revert disabled"
  env -u LILA_E10_2_BUILD_REPAIR LILA_SABOTAGE_FOLD=1 LILA_E10_2_SABOTAGE=no-revert \
    "$LILAC" build tests/e10/repair_build.lila -o "$TMP/sab.libyte" \
    >"$TMP/sab.log" 2>&1
  RC=$?
  python3 - "$TMP/sab.log" "$RC" <<'PY'
import sys
log = open(sys.argv[1], encoding="utf-8", errors="replace").read()
rc = int(sys.argv[2])
landed = "E10.2 SABOTAGE landed: skipped verbatim revert" in log
fail3 = "E10.2 auto-repair failed after 3 passes" in log
survivor = "update@b0.store5" in log and "refuted observable(s) survive" in log and "witness input=" in log
print(f"SABOTAGE BUILD REPORT: rc={rc} landed={landed} fail_after_3={fail3} survivor_named={survivor}")
for ln in log.splitlines():
    if "SABOTAGE landed" in ln or "survive:" in ln:
        print("SABOTAGE LINE:", ln[:300])
ok = rc != 0 and landed and fail3 and survivor
sys.exit(0 if ok else 1)
PY
  CHECK=$?
  if [ "$CHECK" -eq 0 ]; then
    echo "E10.2c SABOTAGE: default-on build failed loudly after disabling revert; gate exits non-zero"
    exit 1
  fi
  echo "E10.2c SABOTAGE: disabled-revert default build did not fail as required"
  tail -10 "$TMP/sab.log"
  exit 2
fi

# ============================================================================
# 1. default Turbo build: loop runs with no env var, 0 repairs, byte-identical
# ============================================================================
echo "== 1. default Turbo build (loop on, no env var)"
LILA_JS_JSRT=0 "$LILAC" js-lower demo/turbo_rush/turbo_rush_source.html \
  --out "$TMP/turbo_cart.lila" --no-build >"$TMP/js_lower.log" 2>&1
if [ -s "$TMP/turbo_cart.lila" ]; then
  ok "generated Turbo Rush cart .lila"
else
  bad "Turbo Rush cart .lila generation failed: $(tail -3 "$TMP/js_lower.log")"
fi
env -u LILA_E10_2_BUILD_REPAIR LILA_JS_JSRT=0 "$LILAC" build \
  "$TMP/turbo_cart.lila" -o "$TMP/turbo_default.libyte" >"$TMP/turbo_default.log" 2>&1
RC=$?
if [ "$RC" -eq 0 ] \
   && grep -q 'auto_repairs_total=0' "$TMP/turbo_default.log" \
   && grep -q 'auto_vdg_tier1_proved=100 auto_vdg_tier1_total=100 auto_vdg_refuted=0' "$TMP/turbo_default.log" \
   && ! grep -q '\[auto-healed\]' "$TMP/turbo_default.log"; then
  ok "default Turbo build runs the loop: Tier1 100/100 proved, 0 refuted, 0 repairs, no [auto-healed]"
else
  bad "default Turbo build wrong (rc=$RC): $(grep -E 'auto_repairs|auto_vdg|auto-healed|error' "$TMP/turbo_default.log" | tail -5)"
fi

echo "== 2. opt-out Turbo build (LILA_E10_2_BUILD_REPAIR=0) is byte-identical"
LILA_E10_2_BUILD_REPAIR=0 LILA_JS_JSRT=0 "$LILAC" build \
  "$TMP/turbo_cart.lila" -o "$TMP/turbo_optout.libyte" >"$TMP/turbo_optout.log" 2>&1
RC=$?
if [ "$RC" -eq 0 ] \
   && grep -q 'auto_repairs_total=0' "$TMP/turbo_optout.log" \
   && grep -q 'auto_vdg_tier1_proved=0 auto_vdg_tier1_total=0 auto_vdg_refuted=0' "$TMP/turbo_optout.log" \
   && ! grep -q '\[auto-healed\]' "$TMP/turbo_optout.log"; then
  ok "opt-out build disables the loop: auto_vdg_tier1_total=0, 0 repairs, no [auto-healed]"
else
  bad "opt-out build wrong (rc=$RC): $(grep -E 'auto_repairs|auto_vdg|auto-healed|error' "$TMP/turbo_optout.log" | tail -5)"
fi
if [ -s "$TMP/turbo_default.libyte" ] && cmp -s "$TMP/turbo_default.libyte" "$TMP/turbo_optout.libyte"; then
  HASH="$(sha256sum "$TMP/turbo_default.libyte" | awk '{print $1}')"
  ok "default-on and opt-out Turbo carts are byte-identical (sha256=$HASH)"
else
  bad "default-on and opt-out Turbo carts differ"
fi

# ============================================================================
# 3. repairable build fixture: default-on repairs once and re-verifies
# ============================================================================
echo "== 3. repairable build fixture (no env var)"
env -u LILA_E10_2_BUILD_REPAIR LILA_SABOTAGE_FOLD=1 "$LILAC" build \
  tests/e10/repair_build.lila -o "$TMP/repair_build.libyte" >"$TMP/repair_build.log" 2>&1
RC=$?
LINE="[auto-healed] reverted 'update' to verbatim SSA after tier1 witness at update@b0.store5"
NLINE=$(grep -Fxc "$LINE" "$TMP/repair_build.log" || true)
if [ "$RC" -eq 0 ] && [ "$NLINE" -eq 1 ] \
   && grep -q 'auto_repairs_total=1' "$TMP/repair_build.log" \
   && grep -q 'auto_vdg_tier1_proved=1 auto_vdg_tier1_total=1 auto_vdg_refuted=0' "$TMP/repair_build.log"; then
  ok "default-on build repaired update once, re-verified Tier1 1/1 PROVED, auto_repairs_total=1"
else
  bad "repairable default-on build failed (rc=$RC lines=$NLINE): $(tail -8 "$TMP/repair_build.log")"
fi

# ============================================================================
# 4. broken build fixture: fails after the 3-pass cap, survivor named
# ============================================================================
echo "== 4. broken build fixture (4 refuted functions, no env var)"
env -u LILA_E10_2_BUILD_REPAIR LILA_SABOTAGE_FOLD=1 "$LILAC" build \
  tests/e10/repair_build_cap.lila -o "$TMP/repair_build_cap.libyte" >"$TMP/repair_build_cap.log" 2>&1
RC=$?
NH=$(grep -Fc '[auto-healed]' "$TMP/repair_build_cap.log" || true)
if [ "$RC" -ne 0 ] && [ "$NH" -eq 3 ] \
   && grep -q 'E10.2 auto-repair failed after 3 passes' "$TMP/repair_build_cap.log" \
   && grep -q 'f4@b0.store5' "$TMP/repair_build_cap.log" \
   && grep -q 'witness input=\[0\] original=5 optimised=6' "$TMP/repair_build_cap.log"; then
  ok "broken build exits $RC after exactly 3 [auto-healed] lines, names surviving f4@b0.store5 with witness"
else
  bad "broken build wrong (rc=$RC auto-healed=$NH): $(tail -6 "$TMP/repair_build_cap.log")"
fi

# ============================================================================
# 5. opt-out unblocks the broken fixture (loop skipped)
# ============================================================================
echo "== 5. opt-out unblocks broken fixture"
LILA_E10_2_BUILD_REPAIR=0 LILA_SABOTAGE_FOLD=1 "$LILAC" build \
  tests/e10/repair_build_cap.lila -o "$TMP/repair_build_cap_off.libyte" >"$TMP/repair_build_cap_off.log" 2>&1
RC=$?
if [ "$RC" -eq 0 ] \
   && grep -q 'auto_repairs_total=0' "$TMP/repair_build_cap_off.log" \
   && grep -q 'auto_vdg_tier1_proved=0 auto_vdg_tier1_total=0 auto_vdg_refuted=0' "$TMP/repair_build_cap_off.log" \
   && ! grep -q '\[auto-healed\]' "$TMP/repair_build_cap_off.log"; then
  ok "LILA_E10_2_BUILD_REPAIR=0 skips the E10.2 loop and lets the broken build complete"
else
  bad "opt-out did not unblock broken fixture (rc=$RC): $(grep -E 'auto_repairs|auto_vdg|auto-healed|error' "$TMP/repair_build_cap_off.log" | tail -5)"
fi

echo "E10.2c GATE SUMMARY: PASS=$PASS FAIL=$FAIL"
[ "$FAIL" -eq 0 ]
