#!/usr/bin/env bash
# scripts/test_e10_1.sh — Slice E10.1 gate: bounded EGGCORE e-graph inside the
# VDG Tier-1 path, sound integer/bool rules, hard caps, float guard.
#
# Normal run asserts:
#   - real Turbo Rush pair (lowered cart .lila vs source page) proves exactly
#     103/103 Tier-1 observables (the A12.2 doc's 108/108 predates A12.3 host
#     typing and test_a12_2 pins 103), with mismatches=0 and unproved=0,
#     egraph_proved counting the proofs;
#   - the e10 rule fixture (distributivity + shift/multiply + mask
#     distribution) is proven by e-graph e-class equality with vdp_proved=0;
#   - a deliberately huge integer expression hits the hard node cap, is
#     reported egraph_capped (never egraph_proved), falls back to VDP, and the
#     VDG report names the capped+refuted root and reason;
#   - float roots are never rewritten by the e-graph: CLI float pair reports
#     egraph_proved=0 and Tier-2 divergence, and the Rust unit test rejects
#     offered f32/f64/Q24.8 roots.
#
# --sabotage corrupts one integer root in the e10 rule fixture, proves the
# corruption landed, runs the VDG, and exits non-zero while naming what the
# VDG reported (root key, REFUTED reason).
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
  echo "== E10.1 sabotage leg: corrupt one integer root in the e10 fixture"
  python3 - "$ROOT/tests/e10/egraph_a.lila" "$TMP/sab_a.lila" <<'PY'
import sys
s = open(sys.argv[1]).read()
old = "  d = x * (y + z);\n"
new = "  d = x * (y - z); // E10_SABOTAGE_ROOT_LANDED\n"
assert old in s, "E10 sabotage root anchor missing"
s2 = s.replace(old, new, 1)
assert s2 != s and "E10_SABOTAGE_ROOT_LANDED" in s2
open(sys.argv[2], "w").write(s2)
PY
  if grep -q 'E10_SABOTAGE_ROOT_LANDED' "$TMP/sab_a.lila" && ! cmp -s tests/e10/egraph_a.lila "$TMP/sab_a.lila"; then
    echo "PASS: sabotage root corruption landed in temp fixture"
  else
    echo "FAIL: sabotage root corruption did not land"
    exit 3
  fi
  "$LILAC" vdg --left "$TMP/sab_a.lila" --right tests/e10/egraph_b.lila \
    --frontend-left lila_dsl --frontend-right lila_dsl --strict \
    --json "$TMP/sab.json" >"$TMP/sab.log" 2>&1
  RC=$?
  python3 - "$TMP/sab.json" "$RC" <<'PY'
import json, sys
j = json.load(open(sys.argv[1]))
rc = int(sys.argv[2])
p = j["pair"]
maps = p.get("mappings", [])
hit = [m for m in maps if m.get("node") == "update@b0.store5" and "REFUTED" in m.get("reason", "")]
print(f"SABOTAGE VDG REPORT: rc={rc} mismatches={p.get('mismatches')} refuted={p.get('refuted')} egraph_proved={p.get('egraph_proved')} mappings={len(maps)}")
for m in hit[:1]:
    print(f"SABOTAGE VDG NAMED ROOT: {m['node']} | left={m['left']} | right={m['right']} | {m['reason']}")
ok = rc != 0 and p.get("mismatches", 0) > 0 and p.get("refuted", 0) > 0 and len(hit) > 0 and p.get("egraph_proved", 0) == 2
sys.exit(0 if ok else 1)
PY
  CHECK=$?
  if [ "$CHECK" -eq 0 ]; then
    echo "E10.1 SABOTAGE: caught as required; gate exits non-zero"
    exit 1
  fi
  echo "E10.1 SABOTAGE: VDG did not report the corrupted integer root"
  exit 2
fi

# ============================================================================
# 1. real Turbo Rush pair: lowered cart .lila vs source page
# ============================================================================
echo "== 1. real Turbo Rush pair"
LILA_JS_JSRT=0 "$LILAC" js-lower demo/turbo_rush/turbo_rush_source.html \
  --out "$TMP/turbo_cart.lila" --no-build >"$TMP/js_lower.log" 2>&1
if [ -s "$TMP/turbo_cart.lila" ]; then
  ok "generated Turbo Rush cart .lila for the real pair"
else
  bad "Turbo Rush cart .lila generation failed: $(tail -3 "$TMP/js_lower.log")"
fi
if LILA_JS_JSRT=0 "$LILAC" vdg --left "$TMP/turbo_cart.lila" \
     --right demo/turbo_rush/turbo_rush_source.html \
     --frontend-left lila_dsl --frontend-right js_html5 --strict \
     --json "$TMP/turbo.json" >"$TMP/turbo.log" 2>&1; then
  ok "Turbo Rush VDG pair exits 0 under --strict"
else
  bad "Turbo Rush VDG pair failed --strict: $(tail -4 "$TMP/turbo.log")"
fi
if json_check "$TMP/turbo.json" \
   'l.get("frontend")=="lila_dsl" and r.get("frontend")=="js_html5" and p.get("tier1",{}).get("pairs_total")==103 and p.get("tier1",{}).get("proved")==103 and p.get("tier1",{}).get("egraph_proved")==103 and p.get("tier1",{}).get("egraph_capped")==0 and p.get("tier1",{}).get("vdp_proved")==0 and p.get("tier1",{}).get("vdp_bounded")==0 and p.get("egraph_proved")==103 and p.get("egraph_capped")==0 and p.get("vdp_proved")==0 and p.get("vdp_bounded")==0 and p.get("refuted")==0 and p.get("inconclusive")==0 and p.get("mismatches")==0 and p.get("unproved")==0 and len(p.get("tier1",{}).get("rules_per_proved_root",[]))==103'; then
  ok "Turbo Rush Tier1 proved=103/103, egraph_proved=103, vdp_proved=0, mismatches=0, unproved=0, per-root rules present"
else
  bad "Turbo Rush VDG report values wrong: $(python3 -c 'import json;print(json.load(open("'$TMP'/turbo.json"))["pair"]["tier1"])' 2>/dev/null)"
fi
if grep -q 'EGRAPH RULES APPLIED PER PROVED ROOT' "$TMP/turbo.log" && grep -q 'TIER 1 egraph/vdp:' "$TMP/turbo.log"; then
  ok "Turbo Rush text report carries egraph/vdp split and per-root rules"
else
  bad "Turbo Rush text report missing new egraph fields"
fi

# ============================================================================
# 2. e-graph-only rule fixture (distributivity, shift/multiply, mask)
# ============================================================================
echo "== 2. e-graph rule fixture"
if "$LILAC" vdg --left tests/e10/egraph_a.lila --right tests/e10/egraph_b.lila \
     --frontend-left lila_dsl --frontend-right lila_dsl --strict \
     --json "$TMP/eg.json" >"$TMP/eg.log" 2>&1; then
  ok "e10 rule fixture exits 0 under --strict"
else
  bad "e10 rule fixture failed --strict: $(tail -4 "$TMP/eg.log")"
fi
if json_check "$TMP/eg.json" \
   'p.get("tier1",{}).get("pairs_total")==3 and p.get("tier1",{}).get("proved")==3 and p.get("tier1",{}).get("egraph_proved")==3 and p.get("tier1",{}).get("vdp_proved")==0 and p.get("tier1",{}).get("egraph_capped")==0 and p.get("mismatches")==0 and p.get("unproved")==0 and sum(x.get("rules_applied",0) for x in p.get("tier1",{}).get("rules_per_proved_root",[]))>0 and all(x.get("rules_applied",0)>0 for x in p.get("tier1",{}).get("rules_per_proved_root",[]))'; then
  ok "e10 rule fixture proved 3/3 by e-class equality (vdp_proved=0), rules applied per root counted"
else
  bad "e10 rule fixture values wrong: $(cat "$TMP/eg.log" | tail -6)"
fi

# ============================================================================
# 3. hard caps on a deliberately huge integer expression
# ============================================================================
echo "== 3. hard caps on huge expression"
python3 - "$TMP/huge_a.lila" "$TMP/huge_b.lila" <<'PY'
import sys
def bal(n):
    if n == 1:
        return "x + 1"
    a = bal(n // 2)
    b = bal(n - n // 2)
    return "(" + a + " + " + b + ")"
n = 600
open(sys.argv[1], "w").write('game { title: "E10_HUGE_A" width: 96 height: 64 wrap: false }\nglobal { x: u16 = 1; d: u16 = 0 }\nfn update() {\n  d = ' + bal(n) + ';\n}\n')
# Semantically 600*x+600 vs 600*x+599: VDP must refute after the e-graph caps.
open(sys.argv[2], "w").write('game { title: "E10_HUGE_B" width: 96 height: 64 wrap: false }\nglobal { x: u16 = 1; d: u16 = 0 }\nfn update() {\n  d = x * 600 + 599;\n}\n')
PY
timeout 30 "$LILAC" vdg --left "$TMP/huge_a.lila" --right "$TMP/huge_b.lila" \
  --frontend-left lila_dsl --frontend-right lila_dsl \
  --json "$TMP/huge.json" >"$TMP/huge.log" 2>&1
RC=$?
if [ "$RC" -ne 124 ] && json_check "$TMP/huge.json" \
   'p.get("tier1",{}).get("egraph_capped",0)>=1 and p.get("tier1",{}).get("egraph_proved",0)==0 and p.get("egraph_capped")>=1 and p.get("egraph_proved")==0 and p.get("vdp_proved",0)+p.get("vdp_bounded",0)+p.get("refuted",0)>=1 and any("EGRAPH-CAPPED" in m.get("reason","") and "node budget" in m.get("reason","") for m in p.get("mappings",[]))'; then
  ok "huge expression hit node cap: egraph_capped>=1, egraph_proved=0, VDP fallback judged it, capped reason named"
else
  bad "huge expression cap check failed (rc=$RC): $(grep -E 'TIER 1|T1 ' "$TMP/huge.log" | head -3)"
fi
if grep -q 'egraph_capped=' "$TMP/huge.log" && grep -q 'EGRAPH-CAPPED: node budget' "$TMP/huge.log"; then
  ok "huge expression text report names the capped root and budget"
else
  bad "huge expression text report missing capped reason"
fi

# ============================================================================
# 4. float guard (CLI pair + Rust unit test)
# ============================================================================
echo "== 4. float guard"
"$LILAC" vdg --left tests/e10/float_a.lila --right tests/e10/float_b.lila \
  --frontend-left lila_dsl --frontend-right lila_dsl --strict \
  --json "$TMP/float.json" >"$TMP/float.log" 2>&1
RC=$?
if [ "$RC" -ne 0 ] && json_check "$TMP/float.json" \
   'p.get("egraph_proved")==0 and p.get("tier1",{}).get("egraph_proved")==0 and p.get("tier1",{}).get("egraph_capped")==0 and p.get("tier1",{}).get("pairs_total")==0 and p.get("tier2",{}).get("divergent",0)>0 and p.get("tier2",{}).get("f32_divergent",0)>0 and p.get("mismatches",0)>0'; then
  ok "float pair not algebraically rewritten: egraph_proved=0, Tier2 reports f32 divergence"
else
  bad "float pair guard failed (rc=$RC): $(grep -E 'TIER 1|TIER 2' "$TMP/float.log" | head -3)"
fi
if (cd compiler && cargo test --release --lib \
      opt::vdg::tests::egraph_rejects_float_and_q24_8_roots -- --exact \
      >"$TMP/float_unit.log" 2>&1) && grep -q 'test result: ok. 1 passed' "$TMP/float_unit.log"; then
  ok "Rust unit test rejects f32/f64/Q24.8 roots offered to the e-graph"
else
  bad "float unit test failed: $(tail -5 "$TMP/float_unit.log" 2>/dev/null)"
fi

echo "E10.1 GATE SUMMARY: PASS=$PASS FAIL=$FAIL"
[ "$FAIL" -eq 0 ]
