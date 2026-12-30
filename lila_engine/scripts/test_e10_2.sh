#!/usr/bin/env bash
# scripts/test_e10_2.sh — Slice E10.2 gate: static VDG auto-repair loop.
#
# Normal run asserts:
#   - green fixture pair (equivalent x*(x+1) vs x*x+x) is PROVED with
#     auto_repairs_total=0 and no [auto-healed] line; lilac build also exits 0
#     with auto_repairs_total=0 (repair does not fire on green code);
#   - repairable fixture pair (x*(x+1) vs x*(x-1)) is REFUTED, repaired once
#     by reverting 'update' at update@b0.store5, re-verified PROVED, exits 0,
#     and logs the exact [auto-healed] line;
#   - cap fixture (4 refuted functions) stops after exactly 3 repair passes,
#     exits non-zero, and names the surviving observable r4@b0.store3;
#   - Rust unit test proves the cap is exactly 3 and pass numbers start at 1;
#   - real Turbo Rush pair has auto_repairs_total=0 and Tier 1 exactly 103/103.
#
# --sabotage disables the verbatim revert (LILA_E10_2_SABOTAGE=no-revert),
# proves the sabotage landed, checks that the refuted observable survives
# unrepaired after 3 passes with a non-zero exit, then exits non-zero itself.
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

json_check() { # file python-expression (j, p, l, r available)
  python3 - "$1" "$2" <<'PY'
import json, sys
j = json.load(open(sys.argv[1]))
p = j.get("pair") or {}
l = j.get("left") or {}
r = j.get("right") or {}
ok = eval(sys.argv[2], {}, {"j": j, "p": p, "l": l, "r": r})
sys.exit(0 if ok else 1)
PY
}

if [ "${1:-}" = "--sabotage" ]; then
  echo "== E10.2 sabotage leg: disable the verbatim revert"
  LILA_E10_2_SABOTAGE=no-revert "$LILAC" vdg --left tests/e10/repair_a.lila \
    --right tests/e10/repair_b.lila --frontend-left lila_dsl --frontend-right lila_dsl \
    --repair --strict >"$TMP/sab.log" 2>&1
  RC=$?
  python3 - "$TMP/sab.log" "$RC" <<'PY'
import sys
log = open(sys.argv[1]).read()
rc = int(sys.argv[2])
landed = "E10.2 SABOTAGE landed: skipped verbatim revert" in log
fail3 = "E10.2 auto-repair failed after 3 passes" in log
survivor = "update@b0.store5" in log and "refuted observable(s) survive" in log
print(f"SABOTAGE VDG REPORT: rc={rc} landed={landed} fail_after_3={fail3} survivor_named={survivor}")
for ln in log.splitlines():
    if "survive:" in ln or "SABOTAGE landed" in ln:
        print("SABOTAGE LINE:", ln[:300])
ok = rc != 0 and landed and fail3 and survivor
sys.exit(0 if ok else 1)
PY
  CHECK=$?
  if [ "$CHECK" -eq 0 ]; then
    echo "E10.2 SABOTAGE: refuted root survived unrepaired as required; gate exits non-zero"
    exit 1
  fi
  echo "E10.2 SABOTAGE: refuted root was not left unrepaired"
  cat "$TMP/sab.log" | tail -8
  exit 2
fi

# ============================================================================
# 1. green fixture pair: repair path must not fire
# ============================================================================
echo "== 1. green fixture (correct code, equivalent shape)"
"$LILAC" vdg --left tests/e10/repair_green_a.lila --right tests/e10/repair_green_b.lila \
  --frontend-left lila_dsl --frontend-right lila_dsl --repair --strict \
  --json "$TMP/green.json" >"$TMP/green.log" 2>&1
RC=$?
if [ "$RC" -eq 0 ] && json_check "$TMP/green.json" \
   'j.get("auto_repairs_total")==0 and j.get("auto_repairs")==[] and p.get("auto_repairs_total")==0 and p.get("tier1",{}).get("proved")==1 and p.get("tier1",{}).get("pairs_total")==1 and p.get("tier1",{}).get("refuted")==0 and p.get("egraph_proved")==1 and p.get("mismatches")==0 and p.get("unproved")==0'; then
  ok "green pair PROVED 1/1 by e-graph, auto_repairs_total=0, exits 0"
else
  bad "green pair failed (rc=$RC): $(tail -5 "$TMP/green.log")"
fi
if ! grep -q '\[auto-healed\]' "$TMP/green.log" && grep -q 'auto_repairs_total=0' "$TMP/green.log"; then
  ok "green pair log has no [auto-healed] line and reports auto_repairs_total=0"
else
  bad "green pair log unexpectedly shows a repair"
fi
"$LILAC" build tests/e10/repair_green_a.lila -o "$TMP/green.libyte" >"$TMP/green_build.log" 2>&1
RC=$?
if [ "$RC" -eq 0 ] && grep -q 'auto_repairs_total=0' "$TMP/green_build.log" && ! grep -q '\[auto-healed\]' "$TMP/green_build.log"; then
  ok "green fixture build exits 0 with auto_repairs_total=0 and no auto-heal line"
else
  bad "green fixture build failed (rc=$RC): $(tail -4 "$TMP/green_build.log")"
fi

# ============================================================================
# 2. repairable fixture pair: exactly one revert + re-verify
# ============================================================================
echo "== 2. repairable fixture (integer optimization wrong shape)"
"$LILAC" vdg --left tests/e10/repair_a.lila --right tests/e10/repair_b.lila \
  --frontend-left lila_dsl --frontend-right lila_dsl --repair --strict \
  --json "$TMP/repair.json" >"$TMP/repair.log" 2>&1
RC=$?
if [ "$RC" -eq 0 ] && json_check "$TMP/repair.json" \
   'j.get("auto_repairs_total")==1 and len(j.get("auto_repairs",[]))==1 and j["auto_repairs"][0].get("name")=="update" and j["auto_repairs"][0].get("root")=="update@b0.store5" and j["auto_repairs"][0].get("tier")=="tier1" and j["auto_repairs"][0].get("pass")==1 and "REFUTED" in j["auto_repairs"][0].get("reason","") and "witness input=" in j["auto_repairs"][0].get("reason","") and p.get("auto_repairs_total")==1 and p.get("tier1",{}).get("proved")==1 and p.get("tier1",{}).get("pairs_total")==1 and p.get("tier1",{}).get("refuted")==0 and p.get("egraph_proved")==1 and p.get("refuted")==0 and p.get("mismatches")==0 and p.get("unproved")==0'; then
  ok "repairable pair auto-repaired once (name=update root=update@b0.store5 pass=1) and re-verified PROVED"
else
  bad "repairable pair repair failed (rc=$RC): $(tail -6 "$TMP/repair.log")"
fi
LINE="[auto-healed] reverted 'update' to verbatim SSA after tier1 witness at update@b0.store5"
NLINE=$(grep -Fxc "$LINE" "$TMP/repair.log" || true)
if [ "$NLINE" -eq 1 ]; then
  ok "exact [auto-healed] line appears once in the log"
else
  bad "expected exactly one exact [auto-healed] line, got $NLINE: $(grep -F '[auto-healed]' "$TMP/repair.log" || true)"
fi
# Build-path repair: sabotage-folded integer chain x+(2+3) -> x+6 is refuted,
# the build auto-heals update to verbatim SSA and records it in BuildReport.
LILA_E10_2_BUILD_REPAIR=1 LILA_SABOTAGE_FOLD=1 "$LILAC" build tests/e10/repair_build.lila \
  -o "$TMP/repair_build.libyte" >"$TMP/repair_build.log" 2>&1
RC=$?
NBLINE=$(grep -Fxc "$LINE" "$TMP/repair_build.log" || true)
if [ "$RC" -eq 0 ] && [ "$NBLINE" -eq 1 ] && grep -q 'auto_repairs_total=1' "$TMP/repair_build.log"; then
  ok "build auto-healed refuted integer fold once into BuildReport, exits 0"
else
  bad "build auto-repair failed (rc=$RC lines=$NBLINE): $(tail -6 "$TMP/repair_build.log")"
fi

# ============================================================================
# 3. cap fixture: 4 refuted functions must fail after exactly 3 passes
# ============================================================================
echo "== 3. repair cap after 3 passes"
"$LILAC" vdg --left tests/e10/repair_cap_a.lila --right tests/e10/repair_cap_b.lila \
  --frontend-left lila_dsl --frontend-right lila_dsl --repair --strict \
  --json "$TMP/cap.json" >"$TMP/cap.log" 2>&1
RC=$?
NH=$(grep -Fc '[auto-healed]' "$TMP/cap.log" || true)
if [ "$RC" -ne 0 ] && [ "$NH" -eq 3 ] && grep -q 'E10.2 auto-repair failed after 3 passes' "$TMP/cap.log" \
   && grep -q 'r4@b0.store3' "$TMP/cap.log" && grep -q 'witness input=' "$TMP/cap.log"; then
  ok "cap fixture exits $RC after exactly 3 passes and names surviving r4@b0.store3 with witness"
else
  bad "cap fixture wrong (rc=$RC auto-healed=$NH): $(tail -5 "$TMP/cap.log")"
fi

# ============================================================================
# 4. Rust unit test: cap exactly 3, pass numbering starts at 1
# ============================================================================
echo "== 4. Rust unit test (cap and pass numbering)"
if (cd compiler && cargo test --release --lib \
      opt::vdg::tests::e10_2_repair_cap_exactly_three_and_passes_start_at_one -- --exact \
      >"$TMP/unit.log" 2>&1) && grep -q 'test result: ok. 1 passed' "$TMP/unit.log"; then
  ok "unit test enforces repair cap exactly 3 and pass numbering 1,2,3"
else
  bad "unit test failed: $(tail -8 "$TMP/unit.log" 2>/dev/null)"
fi

# ============================================================================
# 5. real Turbo Rush pair: nothing to repair today, Tier1 still 103/103
# ============================================================================
echo "== 5. real Turbo Rush pair"
LILA_JS_JSRT=0 "$LILAC" js-lower demo/turbo_rush/turbo_rush_source.html \
  --out "$TMP/turbo_cart.lila" --no-build >"$TMP/js_lower.log" 2>&1
if [ -s "$TMP/turbo_cart.lila" ]; then
  ok "generated Turbo Rush cart .lila for the real pair"
else
  bad "Turbo Rush cart .lila generation failed: $(tail -3 "$TMP/js_lower.log")"
fi
LILA_JS_JSRT=0 "$LILAC" vdg --left "$TMP/turbo_cart.lila" \
  --right demo/turbo_rush/turbo_rush_source.html \
  --frontend-left lila_dsl --frontend-right js_html5 --repair --strict \
  --json "$TMP/turbo.json" >"$TMP/turbo.log" 2>&1
RC=$?
if [ "$RC" -eq 0 ] && json_check "$TMP/turbo.json" \
   'l.get("frontend")=="lila_dsl" and r.get("frontend")=="js_html5" and j.get("auto_repairs_total")==0 and j.get("auto_repairs")==[] and p.get("auto_repairs_total")==0 and p.get("tier1",{}).get("pairs_total")==103 and p.get("tier1",{}).get("proved")==103 and p.get("tier1",{}).get("egraph_proved")==103 and p.get("tier1",{}).get("egraph_capped")==0 and p.get("tier1",{}).get("vdp_proved")==0 and p.get("tier1",{}).get("vdp_bounded")==0 and p.get("egraph_proved")==103 and p.get("refuted")==0 and p.get("inconclusive")==0 and p.get("mismatches")==0 and p.get("unproved")==0'; then
  ok "Turbo Rush pair auto_repairs_total=0, Tier1 proved=103/103, egraph_proved=103, mismatches=0"
else
  bad "Turbo Rush pair failed (rc=$RC): $(tail -5 "$TMP/turbo.log")"
fi
if ! grep -q '\[auto-healed\]' "$TMP/turbo.log"; then
  ok "Turbo Rush pair log has no [auto-healed] line"
else
  bad "Turbo Rush pair unexpectedly auto-healed"
fi

echo "E10.2 GATE SUMMARY: PASS=$PASS FAIL=$FAIL"
[ "$FAIL" -eq 0 ]
