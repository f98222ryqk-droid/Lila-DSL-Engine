#!/usr/bin/env bash
# scripts/test_a12_2.sh — Slice A12.2 gate: whole-script JS -> verified LILA-SSA,
# f32-default type discipline, and VDG proof against the source page.
#
# Normal mode exits 0 only when:
#   - the source HTML pin is unchanged,
#   - `lilac js-lower` lowers the whole extracted script with 78/78 top-level
#     functions, 196/196 top-level statements, 0 skipped, and builds through
#     parse_lowered -> lila_ssa::lower_program -> verify -> gen_ssa,
#   - the emitted LILA has no dom_js/DOM_OP/js_front glue and SSA f64 ops = 0,
#   - `lilac vdg --strict --per-function` against the source page proves every
#     function with 0 mismatches and 0 unproved roots, and VDG reports f64_ops 0,
#   - unsupported syntax still returns a named E_JS_* rejection.
#
# --sabotage lowers with LILA_A12_2_SABOTAGE=1 (reversed float operand order in
# __js_mod), proves the wrong lowering landed, runs the same VDG command, and
# requires VDG to catch it (exit 3, tier2 divergence, mapping + per-function
# row naming __js_mod). The sabotage leg exits non-zero when caught.
set -u
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
LILAC="${LILAC:-$ROOT/compiler/target/release/lilac}"
SABOTAGE=0
[ "${1:-}" = "--sabotage" ] && SABOTAGE=1
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT
cd "$ROOT" || exit 2

if [ ! -x "$LILAC" ]; then
  echo "error: no lilac at '$LILAC' (build: cd compiler && cargo build --release)" >&2
  exit 2
fi

PASS=0
FAIL=0
pass() { PASS=$((PASS + 1)); echo "PASS: $*"; }
fail() { FAIL=$((FAIL + 1)); echo "FAIL: $*"; }

# ---- [1] source pin --------------------------------------------------------
SRC_SHA="$(sha256sum demo/turbo_rush/turbo_rush_source.html | awk '{print $1}')"
if [ "$SRC_SHA" = "b331a246c15f4bc316c4de04b0b63d3eb7fca8d5605aa6e6761b804be659b396" ]; then
  pass "source HTML pin unchanged"
else
  fail "source HTML pin changed: $SRC_SHA"
fi

node --expose-internals scripts/js_construct_inventory.mjs \
  --extract "$TMP/script.js" >/dev/null 2>&1

# ---- [2] lower the normal module once --------------------------------------
"$LILAC" js-lower "$TMP/script.js" --out "$TMP/base.lila" --json "$TMP/base.json" \
  > "$TMP/base.out" 2> "$TMP/base.err"
BASE_RC=$?
[ -s "$TMP/base.err" ] && sed 's/^/    stderr: /' "$TMP/base.err"
if [ "$BASE_RC" -eq 0 ]; then pass "js-lower whole script exit 0"; else fail "js-lower whole script exit $BASE_RC"; fi

python3 - "$TMP/base.json" "$TMP/base.lila" > "$TMP/base.check" 2>&1 <<'PY'
import json, re, sys
jp, lp = sys.argv[1], sys.argv[2]
try:
    d = json.load(open(jp))
except Exception as e:
    print(f"FAIL: bad js-lower json: {e}"); sys.exit(0)
def chk(cond, ok, bad):
    print(("PASS: " + ok) if cond else ("FAIL: " + bad))
chk(d.get("top_functions") == 78, "top-level functions 78/78", f"top-level functions {d.get('top_functions')} != 78")
chk(d.get("top_statements") == 196, "top-level statements 196/196", f"top-level statements {d.get('top_statements')} != 196")
chk(d.get("js_functions") == 191, "all JS functions counted 191/191", f"js_functions {d.get('js_functions')} != 191")
chk(d.get("skipped") == 0, "skipped=0", f"skipped={d.get('skipped')}")
chk(d.get("ssa_f64_ops") == 0, "SSA f64 ops 0 (f32 default)", f"ssa_f64_ops={d.get('ssa_f64_ops')}")
chk(d.get("verify") == "ok", "lila_ssa::verify OK", "verify not ok")
chk(d.get("gen_ssa") == "ok", "codegen::gen_ssa OK", "gen_ssa not ok")
text = open(lp, encoding="utf-8").read()
chk("dom_js" not in text, "no dom_js in lowered LILA", "dom_js found in lowered LILA")
chk("DOM_OP" not in text, "no DOM_OP in lowered LILA", "DOM_OP found in lowered LILA")
chk("js_front" not in text, "no js_front glue in lowered LILA", "js_front found in lowered LILA")
chk(not re.search(r":\s*f64\b", text), "no f64 declarations in lowered LILA", "f64 declaration found in lowered LILA")
PY
cat "$TMP/base.check"
PASS=$((PASS + $(grep -c '^PASS: ' "$TMP/base.check" || true)))
FAIL=$((FAIL + $(grep -c '^FAIL: ' "$TMP/base.check" || true)))

# unsupported construct must still be a named E_JS rejection
printf 'class Probe {}\n' > "$TMP/class.js"
OUT="$("$LILAC" js-lower "$TMP/class.js" --no-build 2>&1)"
if [ $? -ne 0 ] && echo "$OUT" | grep -q 'E_JS_CLASS'; then
  pass "unsupported construct rejected loudly with E_JS_CLASS"
else
  fail "unsupported construct did not return named E_JS_CLASS rejection"
fi

if [ "$SABOTAGE" -eq 1 ]; then
  # ---- sabotage leg: reversed float operand lowering -----------------------
  LILA_A12_2_SABOTAGE=1 "$LILAC" js-lower "$TMP/script.js" --out "$TMP/bad.lila" \
    > "$TMP/bad.out" 2> "$TMP/bad.err"
  BAD_RC=$?
  [ -s "$TMP/bad.err" ] && sed 's/^/    sabotage stderr: /' "$TMP/bad.err"
  if [ "$BAD_RC" -eq 0 ] \
     && grep -q 'return f32(int(a / b)) \* b - a;' "$TMP/bad.lila" \
     && ! grep -q 'return a - f32(int(a / b)) \* b;' "$TMP/bad.lila" \
     && ! cmp -s "$TMP/base.lila" "$TMP/bad.lila"; then
    echo "SABOTAGE_LANDED: reversed float operand order in lowered __js_mod"
  else
    echo "FAIL: sabotage lowering did not land (rc=$BAD_RC)"
    exit 2
  fi
  "$LILAC" vdg --left "$TMP/bad.lila" --right demo/turbo_rush/turbo_rush_source.html \
    --frontend-left lila_dsl --frontend-right js_html5 \
    --json "$TMP/bad.json" --strict --per-function > "$TMP/bad.vdg" 2>&1
  VDG_RC=$?
  tail -4 "$TMP/bad.vdg" | sed 's/^/    /'
  python3 - "$TMP/bad.json" "$VDG_RC" > "$TMP/bad.check" 2>&1 <<'PY'
import json, sys
jp, rc = sys.argv[1], int(sys.argv[2])
try:
    d = json.load(open(jp))
except Exception as e:
    print(f"FAIL: bad vdg json: {e}"); sys.exit(0)
p = d.get("pair", {})
t2 = p.get("tier2", {})
maps = p.get("mappings", [])
rows = d.get("per_function", [])
mod_row = [r for r in rows if r.get("fn") == "__js_mod"]
ok = (
    rc == 3
    and p.get("mismatches", 0) > 0
    and t2.get("divergent", 0) > 0
    and any("__js_mod" in str(m.get("node", "")) and m.get("tier") == 2 for m in maps)
    and len(mod_row) == 1 and mod_row[0].get("mismatches", 0) > 0
)
if ok:
    print(f"SABOTAGE OK: VDG exit {rc}, tier2 divergent={t2.get('divergent')}, mismatches={p.get('mismatches')}, per-function __js_mod mismatches={mod_row[0].get('mismatches')}")
    print("SABOTAGE_OK")
else:
    print(f"FAIL: VDG did not catch the planted wrong lowering: rc={rc} mismatches={p.get('mismatches')} tier2={t2} mod_row={mod_row} maps={maps[:3]}")
PY
  cat "$TMP/bad.check"
  if grep -q '^SABOTAGE_OK' "$TMP/bad.check"; then
    echo "A12.2 SABOTAGE LEG: caught as required (gate exits non-zero)"
    exit 1
  fi
  echo "A12.2 SABOTAGE LEG: VDG did not catch the sabotage"
  exit 2
fi

# ---- [3] VDG whole-module and per-function proof ---------------------------
"$LILAC" vdg --left "$TMP/base.lila" --right demo/turbo_rush/turbo_rush_source.html \
  --frontend-left lila_dsl --frontend-right js_html5 \
  --json "$TMP/vdg.json" --strict --per-function > "$TMP/vdg.out" 2> "$TMP/vdg.err"
VDG_RC=$?
[ -s "$TMP/vdg.err" ] && sed 's/^/    stderr: /' "$TMP/vdg.err"
if [ "$VDG_RC" -eq 0 ]; then pass "lilac vdg --strict --per-function exit 0"; else fail "lilac vdg exit $VDG_RC"; fi
sed -n '/^VDG COMPARE /,/^  mismatches=/p' "$TMP/vdg.out" | sed 's/^/    /'

python3 - "$TMP/vdg.json" "$VDG_RC" > "$TMP/vdg.check" 2>&1 <<'PY'
import json, sys
jp, rc = sys.argv[1], int(sys.argv[2])
d = json.load(open(jp))
left, right, pair = d["left"], d["right"], d["pair"]
rows = d.get("per_function", [])
def chk(cond, ok, bad):
    print(("PASS: " + ok) if cond else ("FAIL: " + bad))
chk(rc == 0, "VDG strict exit 0", f"VDG exit {rc}")
chk(left["functions"] == 319 and right["functions"] == 319, "VDG functions compared 319/319", "VDG function counts differ from 319")
chk(left["tier1"]["int_roots"] == 108 and left["tier1"]["int_observables"] == 108,
    "tier1 instruction roots 108, integer observables 108",
    f"tier1 roots={left['tier1']['int_roots']} observables={left['tier1']['int_observables']}")
chk(pair["tier1"]["pairs_total"] == 108 and pair["tier1"]["proved"] == 108 and pair["tier1"]["bounded"] == 0
    and pair["tier1"]["refuted"] == 0 and pair["tier1"]["inconclusive"] == 0,
    "tier1 PROVED=108 BOUNDED=0 REFUTED=0 INCONCLUSIVE=0",
    f"tier1 pair={pair['tier1']}")
chk(pair["tier1"]["unmatched_left"] == 0 and pair["tier1"]["unmatched_right"] == 0,
    "tier1 unmatched=0", "tier1 unmatched roots present")
chk(left["tier2"]["fp_roots"] == 2075 and left["tier2"]["f32_ops"] == 2075 and left["tier2"]["f64_ops"] == 0
    and left["tier2"]["q32_ops"] == 0,
    "tier2 roots=2075 f32=2075 f64=0 q32=0",
    f"tier2 module={left['tier2']}")
chk(pair["tier2"]["pairs_total"] == 2075 and pair["tier2"]["isomorphic"] == 2075
    and pair["tier2"]["divergent"] == 0 and pair["tier2"]["unmatched_left"] == 0
    and pair["tier2"]["unmatched_right"] == 0,
    "tier2 ISOMORPHIC=2075 divergent=0 unmatched=0",
    f"tier2 pair={pair['tier2']}")
chk(pair["tier3"]["pairs_total"] == 2297 and pair["tier3"]["order_matched"] == 2297
    and pair["tier3"]["functions_divergent"] == 0
    and pair["tier3"]["store_order_mismatch"] == 0 and pair["tier3"]["rng_order_mismatch"] == 0
    and pair["tier3"]["ui_order_mismatch"] == 0,
    "tier3 matched=2297/2297 divergent functions=0",
    f"tier3 pair={pair['tier3']}")
chk(pair["mismatches"] == 0 and pair["unproved"] == 0 and len(pair["mappings"]) == 0,
    "whole-module mismatches=0 unproved=0 mappings=0",
    f"whole pair mismatches={pair['mismatches']} unproved={pair['unproved']} mappings={len(pair['mappings'])}")
chk(len(rows) == 319 and pair.get("functions_compared") == 319
    and pair.get("functions_left_only") == 0 and pair.get("functions_right_only") == 0,
    "per-function rows 319/319, no one-sided functions",
    f"per-function rows={len(rows)} compared={pair.get('functions_compared')}")
bad = [r["fn"] for r in rows if r["mismatches"] != 0 or r["unproved"] != 0 or not r["left"] or not r["right"]]
chk(not bad, "every per-function row has mismatches=0 unproved=0",
    f"per-function failing rows: {bad[:10]}")
PY
cat "$TMP/vdg.check"
PASS=$((PASS + $(grep -c '^PASS: ' "$TMP/vdg.check" || true)))
FAIL=$((FAIL + $(grep -c '^FAIL: ' "$TMP/vdg.check" || true)))

echo
if [ "$FAIL" -eq 0 ]; then
  echo "A12.2 GATE: PASS=$PASS FAIL=0"
  exit 0
fi
echo "A12.2 GATE: PASS=$PASS FAIL=$FAIL"
exit 1
