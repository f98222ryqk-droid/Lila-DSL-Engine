#!/usr/bin/env bash
# scripts/test_e10_2b.sh — Slice E10.2b gate: stable branch-condition keys.
#
# Normal run asserts, with measured numbers only:
#   - Turbo Rush build with the E10.2 loop on (`LILA_E10_2_BUILD_REPAIR=1`)
#     exits 0 with auto_repairs_total=0, auto_vdg_refuted=0, no [auto-healed]
#     line, and proved == total (default DFE removes unreachable functions and
#     reports 100/100 matched); with DFE off the whole module reports Tier1
#     exactly 103/103 proved and 0 refuted;
#   - the real Turbo Rush pair with --repair still reports Tier1 103/103
#     proved, egraph_proved=103 and auto_repairs_total=0;
#   - the genuine branch fixture (same shape, x==3 vs x==4) is REFUTED and
#     named by its origin root (`update@cond:r2:...`), exit 3, no auto-heal;
#   - default build stays byte-identical: freeze_goldens --check 124 files,
#     zero drift;
#   - Rust unit test proves the branch origin key is independent of block ids
#     and a genuine branch operand difference still REFUTES.
#
# --sabotage makes the verifier match keys by operator shape only
# (`LILA_E10_2B_SABOTAGE=operator-only`). The genuine fixture must slip
# through as PROVED; the gate then exits non-zero to prove the fixture is a
# real anti-false-negative check.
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
  echo "== E10.2b sabotage leg: match branch keys by operator only"
  LILA_E10_2B_SABOTAGE=operator-only "$LILAC" vdg \
    --left tests/e10/repair_branch_a.lila --right tests/e10/repair_branch_b.lila \
    --frontend-left lila_dsl --frontend-right lila_dsl --strict \
    --json "$TMP/sab.json" >"$TMP/sab.log" 2>&1
  RC=$?
  python3 - "$TMP/sab.json" "$TMP/sab.log" "$RC" <<'PY'
import json, sys
j = json.load(open(sys.argv[1]))
log = open(sys.argv[2]).read()
rc = int(sys.argv[3])
p = j.get("pair") or {}
t1 = p.get("tier1", {})
landed = "E10.2b SABOTAGE landed: operator-only key matched" in log
slipped = (rc == 0 and t1.get("pairs_total") == 1 and t1.get("proved") == 1
           and t1.get("refuted") == 0 and p.get("refuted") == 0
           and p.get("mismatches") == 0)
print(f"SABOTAGE REPORT: rc={rc} landed={landed} slipped_as_proved={slipped} "
      f"tier1={t1.get('proved')}/{t1.get('pairs_total')} refuted={t1.get('refuted')}")
for ln in log.splitlines():
    if "SABOTAGE landed" in ln or "REFUTED" in ln:
        print("SABOTAGE LINE:", ln[:300])
ok = rc == 0 and landed and slipped
sys.exit(0 if ok else 1)
PY
  CHECK=$?
  if [ "$CHECK" -eq 0 ]; then
    echo "E10.2b SABOTAGE: genuine branch fixture slipped through as PROVED; gate exits non-zero"
    exit 1
  fi
  echo "E10.2b SABOTAGE: genuine branch fixture was still refuted"
  tail -8 "$TMP/sab.log"
  exit 2
fi

# ============================================================================
# 1. generate the real Turbo Rush cart
# ============================================================================
echo "== 1. generate the real Turbo Rush cart"
LILA_JS_JSRT=0 "$LILAC" js-lower demo/turbo_rush/turbo_rush_source.html \
  --out "$TMP/turbo_cart.lila" --no-build >"$TMP/js_lower.log" 2>&1
if [ -s "$TMP/turbo_cart.lila" ]; then
  ok "generated Turbo Rush cart .lila"
else
  bad "Turbo Rush cart .lila generation failed: $(tail -3 "$TMP/js_lower.log")"
fi

# 2. whole-module Turbo build with loop on, DFE off so all 103 source observables
# remain in the compared module pair.
echo "== 2. Turbo Rush build with loop on (whole module, 103 observables)"
LILA_JS_JSRT=0 LILA_NO_SSA_DFE=1 LILA_E10_2_BUILD_REPAIR=1 "$LILAC" build \
  "$TMP/turbo_cart.lila" -o "$TMP/turbo_nodfe.libyte" >"$TMP/turbo_nodfe.log" 2>&1
RC=$?
if [ "$RC" -eq 0 ] \
   && grep -q 'auto_repairs_total=0' "$TMP/turbo_nodfe.log" \
   && grep -q 'auto_vdg_tier1_proved=103 auto_vdg_tier1_total=103 auto_vdg_refuted=0' "$TMP/turbo_nodfe.log" \
   && ! grep -q '\[auto-healed\]' "$TMP/turbo_nodfe.log"; then
  ok "Turbo build loop on (DFE off): 0 false refutes, auto_repairs_total=0, Tier1 103/103 proved"
else
  bad "Turbo build loop failed (rc=$RC): $(grep -E 'auto_repairs|auto_vdg|auto-healed|error' "$TMP/turbo_nodfe.log" | tail -5)"
fi

# 3. default DFE Turbo build with loop on: still 0 refutes, no repairs.
echo "== 3. Turbo Rush build with loop on (default DFE)"
LILA_JS_JSRT=0 LILA_E10_2_BUILD_REPAIR=1 "$LILAC" build \
  "$TMP/turbo_cart.lila" -o "$TMP/turbo_dfe.libyte" >"$TMP/turbo_dfe.log" 2>&1
RC=$?
PROVED=$(grep -o 'auto_vdg_tier1_proved=[0-9]*' "$TMP/turbo_dfe.log" | tail -1 | cut -d= -f2)
TOTAL=$(grep -o 'auto_vdg_tier1_total=[0-9]*' "$TMP/turbo_dfe.log" | tail -1 | cut -d= -f2)
if [ "$RC" -eq 0 ] \
   && grep -q 'auto_repairs_total=0' "$TMP/turbo_dfe.log" \
   && grep -q 'auto_vdg_refuted=0' "$TMP/turbo_dfe.log" \
   && [ -n "$PROVED" ] && [ "$PROVED" = "$TOTAL" ] \
   && ! grep -q '\[auto-healed\]' "$TMP/turbo_dfe.log"; then
  ok "Turbo build loop on (default DFE): 0 refutes, auto_repairs_total=0, Tier1 ${PROVED}/${TOTAL} proved"
else
  bad "Turbo default-DFE build loop failed (rc=$RC proved=$PROVED total=$TOTAL): $(tail -5 "$TMP/turbo_dfe.log")"
fi

# 4. real Turbo Rush pair with --repair: Tier1 still exactly 103/103.
echo "== 4. real Turbo Rush pair with --repair"
LILA_JS_JSRT=0 "$LILAC" vdg --left "$TMP/turbo_cart.lila" \
  --right demo/turbo_rush/turbo_rush_source.html \
  --frontend-left lila_dsl --frontend-right js_html5 --repair --strict \
  --json "$TMP/turbo.json" >"$TMP/turbo.log" 2>&1
RC=$?
if [ "$RC" -eq 0 ] && json_check "$TMP/turbo.json" \
   'j.get("auto_repairs_total")==0 and j.get("auto_repairs")==[] and p.get("auto_repairs_total")==0 and p.get("tier1",{}).get("pairs_total")==103 and p.get("tier1",{}).get("proved")==103 and p.get("tier1",{}).get("egraph_proved")==103 and p.get("tier1",{}).get("refuted")==0 and p.get("egraph_proved")==103 and p.get("refuted")==0 and p.get("mismatches")==0 and p.get("unproved")==0'; then
  ok "Turbo Rush pair with --repair: auto_repairs_total=0, Tier1 103/103 proved, egraph_proved=103"
else
  bad "Turbo Rush pair failed (rc=$RC): $(tail -5 "$TMP/turbo.log")"
fi

# 5. genuine branch fixture: same shape, different operand must REFUTE.
echo "== 5. genuine branch condition fixture (x==3 vs x==4)"
"$LILAC" vdg --left tests/e10/repair_branch_a.lila \
  --right tests/e10/repair_branch_b.lila \
  --frontend-left lila_dsl --frontend-right lila_dsl --strict \
  --json "$TMP/branch.json" >"$TMP/branch.log" 2>&1
RC=$?
ROOTNAME="update@cond:r2:then=store:r4:else=store:r6"
if [ "$RC" -eq 3 ] && grep -q "$ROOTNAME" "$TMP/branch.log" \
   && grep -q 'REFUTED width=32 witness input=\[3\] original=1 optimised=0' "$TMP/branch.log" \
   && ! grep -q '\[auto-healed\]' "$TMP/branch.log"; then
  ok "genuine branch fixture REFUTED with witness and named root $ROOTNAME, exits 3"
else
  bad "genuine branch fixture was not REFUTED/named (rc=$RC): $(tail -6 "$TMP/branch.log")"
fi
if json_check "$TMP/branch.json" \
   'p.get("tier1",{}).get("pairs_total")==1 and p.get("tier1",{}).get("proved")==0 and p.get("tier1",{}).get("refuted")==1 and p.get("mismatches")==1 and p.get("unproved")==0 and any(m.get("node")=="update@cond:r2:then=store:r4:else=store:r6" and "REFUTED" in m.get("reason","") and "witness input=" in m.get("reason","") for m in p.get("mappings",[]))'; then
  ok "branch fixture JSON: Tier1 0/1 proved, 1 refuted, mapping names origin root and witness"
else
  bad "branch fixture JSON wrong: $(cat "$TMP/branch.json" | tail -20)"
fi

# 6. default build stays byte-identical with the loop off.
echo "== 6. default build byte-identical (goldens)"
if bash scripts/freeze_goldens.sh --check >"$TMP/freeze.log" 2>&1 \
   && grep -q 'goldens: 124 files verified, zero drift' "$TMP/freeze.log"; then
  ok "default build goldens: 124 files verified, zero drift"
else
  bad "golden drift: $(tail -3 "$TMP/freeze.log")"
fi

# 7. Rust unit test: key stable across block ids and genuine diff refuted.
echo "== 7. Rust unit test (branch key stability + genuine refute)"
if (cd compiler && cargo test --release --lib \
      opt::vdg::tests::e10_2b_branch_origin_key_stable_and_genuine_diff_refuted -- --exact \
      >"$TMP/unit.log" 2>&1) && grep -q 'test result: ok. 1 passed' "$TMP/unit.log"; then
  ok "unit test: origin key stable across block renumber, genuine x==3 vs x==4 REFUTED"
else
  bad "unit test failed: $(tail -8 "$TMP/unit.log" 2>/dev/null)"
fi

echo "E10.2b GATE SUMMARY: PASS=$PASS FAIL=$FAIL"
[ "$FAIL" -eq 0 ]
