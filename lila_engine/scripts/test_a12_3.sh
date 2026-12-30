#!/usr/bin/env bash
# scripts/test_a12_3.sh — Slice A12.3 gate: Turbo Rush host surface as typed
# LILA-SSA intrinsics, resolved at lowering time, with an independent AST
# inventory check and a signature-break sabotage leg.
#
# Normal mode proves:
#   - source pin unchanged; full script lowers (78/196, skipped 0, f64 ops 0,
#     verify + gen_ssa OK) with no dom_js/DOM_OP/f64/__js_host_op fallback,
#   - `lilac js-host` reports unresolved=0, untyped=0, fixed signatures with no
#     f64, and its generated table matches docs/TURBO_RUSH_HOST_SURFACE.md,
#   - every emitted host intrinsic call in the LILA text matches the host JSON
#     counts, and the AST inventory script agrees on every host touch count,
#   - unknown/mistyped host calls fail with named E_JS_HOST_* errors naming the
#     call and line.
#
# --sabotage declares host_document_create_element as taking f64 (the lowering
# env switch), proves the host report fails non-zero with E_JS_HOST_TYPE naming
# document.createElement at line 1495, and exits non-zero if it is not caught.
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

# ---- [2] lower the normal script and list the host surface -----------------
"$LILAC" js-lower "$TMP/script.js" --out "$TMP/base.lila" --json "$TMP/base.json" \
  > "$TMP/base.out" 2> "$TMP/base.err"
BASE_RC=$?
[ -s "$TMP/base.err" ] && sed 's/^/    stderr: /' "$TMP/base.err"
if [ "$BASE_RC" -eq 0 ]; then pass "js-lower whole script exit 0"; else fail "js-lower whole script exit $BASE_RC"; fi

"$LILAC" js-host "$TMP/script.js" --out "$TMP/host.md" --json "$TMP/host.json" \
  > "$TMP/host.out" 2> "$TMP/host.err"
HOST_RC=$?
[ -s "$TMP/host.err" ] && sed 's/^/    stderr: /' "$TMP/host.err"
if [ "$HOST_RC" -eq 0 ]; then pass "js-host exit 0"; else fail "js-host exit $HOST_RC"; fi

if cmp -s docs/TURBO_RUSH_HOST_SURFACE.md "$TMP/host.md"; then
  pass "docs/TURBO_RUSH_HOST_SURFACE.md matches lilac js-host output"
else
  fail "docs/TURBO_RUSH_HOST_SURFACE.md is stale (regenerate with lilac js-host ... --out)"
fi

python3 - "$TMP/base.json" "$TMP/base.lila" "$TMP/host.json" > "$TMP/lower.check" 2>&1 <<'PY'
import json, re, sys
jp, lp, hp = sys.argv[1], sys.argv[2], sys.argv[3]
try:
    d = json.load(open(jp))
    h = json.load(open(hp))
except Exception as e:
    print(f"FAIL: bad JSON: {e}"); sys.exit(0)
def chk(cond, ok, bad):
    print(("PASS: " + ok) if cond else ("FAIL: " + bad))
chk(d.get("top_functions") == 78 and d.get("top_statements") == 196,
    "top-level functions/statements 78/196", f"top={d.get('top_functions')}/{d.get('top_statements')}")
chk(d.get("js_functions") == 191, "all JS functions counted 191", f"js_functions={d.get('js_functions')}")
chk(d.get("skipped") == 0, "skipped=0", f"skipped={d.get('skipped')}")
chk(d.get("ssa_f64_ops") == 0, "SSA f64 ops 0", f"ssa_f64_ops={d.get('ssa_f64_ops')}")
chk(d.get("verify") == "ok" and d.get("gen_ssa") == "ok", "verify and gen_ssa OK", "verify/gen_ssa not ok")
text = open(lp, encoding="utf-8").read()
chk("dom_js" not in text, "no dom_js in lowered LILA", "dom_js found")
chk("DOM_OP" not in text, "no DOM_OP in lowered LILA", "DOM_OP found")
chk("js_front" not in text, "no js_front glue in lowered LILA", "js_front found")
chk("__js_host_op" not in text, "no untyped __js_host_op fallback in lowered LILA", "__js_host_op found")
chk(not re.search(r":\s*f64\b", text), "no f64 declarations in lowered LILA", "f64 declaration found")
chk(h.get("unresolved") == 0 and h.get("untyped") == 0,
    "host surface unresolved=0 untyped=0", f"unresolved={h.get('unresolved')} untyped={h.get('untyped')}")
counts = h.get("counts", {})
sigs = h.get("signatures", {})
chk(all("f64" not in str(v) for v in sigs.values()), "no f64 in host signatures", "f64 host signature found")
chk(sigs.get("host_document_create_element") == "(str) -> handle", "document.createElement signature fixed (str)->handle", f"got {sigs.get('host_document_create_element')}")
chk(sigs.get("host_math_sin") == "(f32) -> f32", "Math.sin signature fixed (f32)->f32", f"got {sigs.get('host_math_sin')}")
chk(sigs.get("host_performance_now") == "() -> f32", "performance.now signature fixed ()->f32", f"got {sigs.get('host_performance_now')}")
chk(sigs.get("dom_uniform1f") == "(handle, f32) -> void", "uniform1f signature fixed (handle,f32)->void", f"got {sigs.get('dom_uniform1f')}")
chk(sigs.get("host_audio_node_start") == "(handle, f32) -> void", "audio start signature fixed (handle,f32)->void", f"got {sigs.get('host_audio_node_start')}")
calls = re.findall(r"\b((?:host|dom)_[a-z0-9_]+)\s*\(", text)
lila_counts = {}
for c in calls:
    lila_counts[c] = lila_counts.get(c, 0) + 1
chk(len(calls) == h.get("total_call_sites"), "lowered LILA host call sites = host JSON total",
    f"lila={len(calls)} json={h.get('total_call_sites')}")
chk(lila_counts == counts, "lowered LILA host intrinsic counts = host JSON counts",
    "LILA intrinsic multiset differs from host JSON counts")
PY
cat "$TMP/lower.check"
PASS=$((PASS + $(grep -c '^PASS: ' "$TMP/lower.check" || true)))
FAIL=$((FAIL + $(grep -c '^FAIL: ' "$TMP/lower.check" || true)))

# ---- [3] independent AST inventory vs host table ---------------------------
node --expose-internals scripts/js_host_inventory.mjs --script "$TMP/script.js" --host-json "$TMP/host.json" \
  > "$TMP/inv.check" 2>&1
INV_RC=$?
cat "$TMP/inv.check"
PASS=$((PASS + $(grep -c '^PASS: ' "$TMP/inv.check" || true)))
FAIL=$((FAIL + $(grep -c '^FAIL: ' "$TMP/inv.check" || true)))
if [ "$INV_RC" -ne 0 ]; then
  fail "AST host inventory exit $INV_RC"
fi

# ---- [4] unknown and mistyped host calls fail loudly -----------------------
printf 'document.noSuchMethod();\n' > "$TMP/unknown.js"
UOUT="$("$LILAC" js-host "$TMP/unknown.js" 2>&1)"
URC=$?
if [ "$URC" -ne 0 ] && echo "$UOUT" | grep -q 'E_JS_HOST_UNKNOWN' \
   && echo "$UOUT" | grep -q 'document.noSuchMethod' \
   && echo "$UOUT" | grep -q 'line 1'; then
  pass "unknown host call rejected with E_JS_HOST_UNKNOWN naming call and line"
else
  fail "unknown host call did not fail with named E_JS_HOST_UNKNOWN + call + line (rc=$URC)"
fi
printf "localStorage.setItem(123, 'x');\n" > "$TMP/mistyped.js"
MOUT="$("$LILAC" js-host "$TMP/mistyped.js" 2>&1)"
MRC=$?
if [ "$MRC" -ne 0 ] && echo "$MOUT" | grep -q 'E_JS_HOST_TYPE' \
   && echo "$MOUT" | grep -q 'localStorage.setItem' \
   && echo "$MOUT" | grep -q 'line 1'; then
  pass "mistyped host argument rejected with E_JS_HOST_TYPE naming call and line"
else
  fail "mistyped host argument did not fail with named E_JS_HOST_TYPE + call + line (rc=$MRC)"
fi

# ---- [5] sabotage leg: break a host signature ------------------------------
if [ "$SABOTAGE" -eq 1 ]; then
  LILA_A12_3_SABOTAGE=1 "$LILAC" js-host "$TMP/script.js" --json "$TMP/bad.json" \
    > "$TMP/bad.out" 2> "$TMP/bad.err"
  BAD_RC=$?
  sed 's/^/    sabotage stderr: /' "$TMP/bad.err"
  if [ "$BAD_RC" -ne 0 ] \
     && grep -q 'E_JS_HOST_TYPE' "$TMP/bad.err" \
     && grep -q 'document.createElement' "$TMP/bad.err" \
     && grep -q 'line 1495' "$TMP/bad.err" \
     && grep -q 'signature (f64)' "$TMP/bad.err" \
     && [ ! -f "$TMP/bad.json" ]; then
    echo "SABOTAGE_LANDED: host_document_create_element signature broken to f64"
    pass "sabotage signature break caught: E_JS_HOST_TYPE names document.createElement line 1495"
  else
    echo "A12.3 SABOTAGE LEG: host signature break was not caught (rc=$BAD_RC)"
    fail "sabotage signature break was not caught"
  fi
fi

echo
if [ "$FAIL" -eq 0 ]; then
  echo "A12.3 GATE: PASS=$PASS FAIL=0"
  exit 0
fi
echo "A12.3 GATE: PASS=$PASS FAIL=$FAIL"
exit 1
