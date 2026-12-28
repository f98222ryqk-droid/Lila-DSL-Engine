#!/usr/bin/env bash
# scripts/test_e9_minimize.sh — Slice E9c gate.
#
# Proves, with PASS/FAIL counts and no stubbed numbers:
#   1. Auto-input discovery from the live original page + LILA cart read trace:
#      keys (held vs edge), canvas pointer steering, boost button pointer,
#      touch pointer, DOM clicks with real ids/rects, and the restart key.
#   2. Coverage-guided fuzzer over the discovered channels with real
#      runtime/src/cover.zig map slots; deterministic seeds; same seed gives
#      the same run; existing E5 fixed-run gate stays green.
#   3. Bounded delta-minimizer on an asserted-landed steering corruption:
#      shortest input list + shortest tick count, runnable repro command with
#      seed, diverging tick/channel, and lilac vdg --json node mapping (or an
#      explicit unproved statement).
#   4. A deliberate minimizer stub leg is rejected by the same acceptance
#      check, and the gate asserts the corruption landed before counting the
#      kill.
#
# Env: LILA_GATE_TMP=/path/you/own (optional)
set -u
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
LILAC="${LILAC:-$ROOT/compiler/target/release/lilac}"
source "$HOME/.lila_browser_env" 2>/dev/null || true
export PATH="$HOME/.cargo/bin:$PATH:$HOME/.local/zig:$HOME/.local/lua"
export LILA_PLAYWRIGHT_DIR="${LILA_PLAYWRIGHT_DIR:-$HOME/browser/node_modules}"
export NODE_PATH="${NODE_PATH:-$HOME/browser/node_modules}"
TMP="${LILA_GATE_TMP:-$(mktemp -d)}"
CLEAN_TMP=0
if [ -z "${LILA_GATE_TMP:-}" ]; then CLEAN_TMP=1; fi
trap '[ "$CLEAN_TMP" = 1 ] && rm -rf "$TMP"' EXIT
mkdir -p "$TMP"
PASS=0; FAIL=0
ok() { echo "PASS: $*"; PASS=$((PASS+1)); }
bad() { echo "FAIL: $*"; FAIL=$((FAIL+1)); }
cd "$ROOT" || exit 2
[ -x "$LILAC" ] || { echo "FAIL: no lilac at $LILAC"; exit 2; }
[ -f "$ROOT/web/lila_domjs_glreal.wasm" ] || { echo "FAIL: no web/lila_domjs_glreal.wasm"; exit 2; }
[ -f "$ROOT/web/js_cart.html" ] || { echo "FAIL: no web/js_cart.html"; exit 2; }

json_check() { # file python-expression (j, c, ch available)
  python3 - "$1" "$2" <<'PY'
import json, sys
j = json.load(open(sys.argv[1]))
ns = {"j": j}
ok = eval("(" + sys.argv[2] + ")", {}, ns)
sys.exit(0 if ok else 1)
PY
}

echo "== 1. auto-input discovery (page + cart read trace)"
node scripts/turbo_diff_fuzz.mjs --e9-discover "$TMP/disc.json" --out "$TMP/disc_out" \
  >"$TMP/disc.log" 2>&1; RC=$?
grep '^E9C DISCOVER' "$TMP/disc.log" | sed 's/^/   /' | head -40
if [ "$RC" -eq 0 ] && json_check "$TMP/disc.json" '
  len(j["channels"]) >= 8
  and any(c["kind"]=="key" and c["key"]=="Enter" for c in j["keys"])
  and any(c["kind"]=="pointer" and c["target"]=="c" and c["pointerType"]=="mouse" for c in j["channels"])
  and any(c["kind"]=="pointer" and c["target"]=="boostBtn" for c in j["channels"])
  and any(c["kind"]=="touch" for c in j["channels"])
  and any(c["kind"]=="click" for c in j["channels"])
  and j.get("restartKey") is not None
  and all(c.get("detectedBy") for c in j["channels"])
  and all(c.get("trigger") in ("held","edge") for c in j["keys"])
  and all(c.get("consumed",{}).get("cart") is True for c in j["keys"])
  and "trace" in j.get("method","")
'; then
  ok "discovered $(python3 -c 'import json,sys; j=json.load(open(sys.argv[1])); print(len(j["channels"]))' "$TMP/disc.json") channels: keys=$(python3 -c 'import json,sys; j=json.load(open(sys.argv[1])); print(",".join(k["key"]+":"+k["trigger"] for k in j["keys"]))' "$TMP/disc.json") pointers=$(python3 -c 'import json,sys; j=json.load(open(sys.argv[1])); print(",".join(c["id"] for c in j["channels"] if c["kind"] in ("pointer","touch")))' "$TMP/disc.json") clicks=$(python3 -c 'import json,sys; j=json.load(open(sys.argv[1])); print(len(j["clicks"]))' "$TMP/disc.json") startKey=$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["startKey"])' "$TMP/disc.json") restartKey=$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["restartKey"])' "$TMP/disc.json")"
else
  bad "discovery failed or missing real channels (rc=$RC): $(tail -5 "$TMP/disc.log" | tr '\n' ' ' | cut -c1-500)"
fi

echo "== 2. coverage-guided fuzzer (discovered channels + real cover map)"
run_fuzz() { # outdir
  node scripts/turbo_diff_fuzz.mjs --e9-fuzz "$TMP/disc.json" --out "$1" \
    --e9-seeds 11,22 --e9-max-candidates 2 --e9-ticks 12 >"$1.log" 2>&1
}
run_fuzz "$TMP/fuzz_a"; RCA=$?
run_fuzz "$TMP/fuzz_b"; RCB=$?
grep '^E9C FUZZ' "$TMP/fuzz_a.log" "$TMP/fuzz_b.log" | sed 's/^/   /'
if [ "$RCA" -eq 0 ] && [ "$RCB" -eq 0 ] && json_check "$TMP/fuzz_a/e9_fuzz.json" '
  j["seeds"]==[11,22] and j["totals"]["runs"]==6 and j["totals"]["mismatches"]==0
  and j["totals"]["uniqueCoverageSlots"] > 0 and j["totals"]["maxCoverageFilled"] > 0
  and j["totals"]["checks"] > 0 and j["totals"]["samples"] > 0 and j["totals"]["ticks"] == 72
  and all(r["coverage"]["supported"] is True for r in j["runs"])
  and j["totals"]["kept"] >= 2
' && json_check "$TMP/fuzz_b/e9_fuzz.json" 'j["totals"]["runs"]==6 and j["totals"]["mismatches"]==0'; then
  ok "coverage fuzzer ran 2 seeds x (1 base + 2 candidates), 6 runs, 72 ticks, real cover slots, 0 mismatches"
else
  bad "coverage fuzzer failed assertions (rcA=$RCA rcB=$RCB): $(tail -6 "$TMP/fuzz_a.log" | tr '\n' ' ' | cut -c1-500)"
fi
if python3 - "$TMP/fuzz_a/e9_fuzz.json" "$TMP/fuzz_b/e9_fuzz.json" <<'PY'
import json, sys
def sig(p):
    j = json.load(open(p))
    runs = [(r["id"], r["seed"], r["kept"], r["newSlots"], r["coverage"], r["channelsUsed"], r["inputs"]) for r in j["runs"]]
    t = {k: v for k, v in j["totals"].items() if k not in ("wallMs", "wallSec")}
    return runs, t
a = sig(sys.argv[1]); b = sig(sys.argv[2])
sys.exit(0 if a == b else 1)
PY
then
  ok "deterministic: same seeds give identical run selection, coverage counters and totals (wall time excluded)"
else
  bad "same seeds produced different fuzz runs/coverage"
fi
python3 - "$TMP/fuzz_a/e9_fuzz.json" "$TMP/fuzz_b/e9_fuzz.json" <<'PY'
import json, sys
for p in sys.argv[1:]:
    j = json.load(open(p)); t = j["totals"]
    print(f"   {p.split('/')[-2]}: seeds={j['seeds']} runs={t['runs']} ticks={t['ticks']} samples={t['samples']} checks={t['checks']} mismatches={t['mismatches']} kept={t['kept']} dropped={t['dropped']} uniqueSlots={t['uniqueCoverageSlots']} maxFilled={t['maxCoverageFilled']} maxEvents={t['maxCoverageEvents']} maxDistinct={t['maxDistinctSites']} wallSec={t['wallSec']}")
PY

echo "== 3. VDG pair for the deliberate steering corruption"
python3 - "$ROOT/demo/turbo_rush/turbo_rush_source.html" "$TMP/turbo_mut.html" <<'PY'
import sys
s = open(sys.argv[1]).read()
old = "    px = clamp(px + steer * 10.5 * (air ? .6 : 1) * dt, -5.3, 5.3);"
new = "    px = clamp(px + steer * 9.5 * (air ? .6 : 1) * dt, -5.3, 5.3);"
assert old in s, "steering->px mutation site not found"
open(sys.argv[2], "w").write(s.replace(old, new, 1))
PY
MUT_OK=$?
if [ "$MUT_OK" -eq 0 ] && ! cmp -s "$ROOT/demo/turbo_rush/turbo_rush_source.html" "$TMP/turbo_mut.html" \
   && grep -q 'steer \* 9.5 \* (air ? .6 : 1)' "$TMP/turbo_mut.html" \
   && grep -q 'steer \* 10.5 \* (air ? .6 : 1)' "$ROOT/demo/turbo_rush/turbo_rush_source.html"; then
  echo "SABOTAGE landed: VDG copy steering->px scale changed 10.5 -> 9.5 (same input->steer->px subgraph that feeds the visual observable): clean sha256=$(sha256sum "$ROOT/demo/turbo_rush/turbo_rush_source.html" | cut -c1-16) mut sha256=$(sha256sum "$TMP/turbo_mut.html" | cut -c1-16)"
  VDG_COPY_OK=1
else
  echo "SABOTAGE did not land: VDG steering->px copy was not created/changed"
  VDG_COPY_OK=0
fi
node --expose-internals scripts/js_front.mjs demo/turbo_rush/turbo_rush_source.html -o "$TMP/turbo_clean.lila" --seed-name E9 >"$TMP/jf_clean.log" 2>&1; JF1=$?
node --expose-internals scripts/js_front.mjs "$TMP/turbo_mut.html" -o "$TMP/turbo_mut.lila" --seed-name E9 >"$TMP/jf_mut.log" 2>&1; JF2=$?
"$LILAC" ssa "$TMP/turbo_clean.lila" --format json --out "$TMP/turbo_clean.ssa.json" >"$TMP/ssa_clean.log" 2>&1; SS1=$?
"$LILAC" ssa "$TMP/turbo_mut.lila" --format json --out "$TMP/turbo_mut.ssa.json" >"$TMP/ssa_mut.log" 2>&1; SS2=$?
if [ "$JF1" -eq 0 ] && [ "$JF2" -eq 0 ] && [ "$SS1" -eq 0 ] && [ "$SS2" -eq 0 ]; then
  ok "clean + corrupted Turbo SSA JSON built for VDG mapping"
else
  bad "clean/corrupted Turbo SSA build failed (jf=$JF1/$JF2 ssa=$SS1/$SS2): $(tail -2 "$TMP/ssa_mut.log" | tr '\n' ' ')"
fi

echo "== 4. delta-minimizer on asserted-landed runtime steering corruption"
cat >"$TMP/sab_repro.json" <<'JSON'
{
  "id": "e9c_sab_steer",
  "seed": 148,
  "ticks": 24,
  "sampleEvery": 4,
  "clock": { "dtMs": 16.666666666666668, "originMs": 0 },
  "inputs": [
    { "from": 0, "to": 1, "keys": ["enter"] },
    { "from": 8, "to": 18, "keys": ["left"] }
  ]
}
JSON
TURBO_DIFF_FUZZ_SABOTAGE=e9_key_mutate node scripts/turbo_diff_fuzz.mjs \
  --e9-repro "$TMP/sab_repro.json" --out "$TMP/min_sab" --e9-minimize \
  --e9-vdg-left "$TMP/turbo_clean.ssa.json" --e9-vdg-right "$TMP/turbo_mut.ssa.json" \
  --e9-vdg-frontend-left js_html5 --e9-vdg-frontend-right js_html5 \
  >"$TMP/min_sab.log" 2>&1; RCM=$?
grep -E 'SABOTAGE landed|E9C (MINIMIZE|VDG)' "$TMP/min_sab.log" | sed 's/^/   /' | cut -c1-360
SAB_LANDED=0
if grep -q 'SABOTAGE landed: e9_key_mutate' "$TMP/min_sab.log"; then SAB_LANDED=1; fi
if [ "$SAB_LANDED" = 1 ] && [ "$RCM" -eq 3 ]; then
  ok "runtime corruption asserted landed before kill counts; exit 3 mismatch"
else
  bad "runtime corruption did not land or no mismatch (landed=$SAB_LANDED rc=$RCM)"
fi

accept_min() { # file expected_tick_less_than
  python3 - "$1" "$2" <<'PY'
import json, sys
j = json.load(open(sys.argv[1]))
lim = int(sys.argv[2])
m = j.get("minimal") or {}; o = j.get("original") or {}
ok = (
  j.get("stub") is False and j.get("status") not in ("stub", "error")
  and j.get("bounded", {}).get("evaluations", 0) >= 1
  and j.get("bounded", {}).get("tickSteps", 0) >= 1
  and j.get("bounded", {}).get("maxEvaluations", 0) > 0
  and m.get("ticks", 999999) < lim
  and (m.get("units", 999) < o.get("units", 0) or m.get("ticks", 999999) < o.get("ticks", 0))
  and isinstance(j.get("reproCommand"), str) and "--e9-repro" in j["reproCommand"] and "--e9-seed" in j["reproCommand"]
  and m.get("divergingTick") is not None and m.get("channel") in ("state", "visual", "ui_text")
  and "seed" in m
  and (j.get("vdg", {}).get("status") != "not_configured")
)
sys.exit(0 if ok else 1)
PY
}
if accept_min "$TMP/min_sab/e9c_minimizer.json" 24; then
  ok "minimal reproducer accepted: $(python3 -c 'import json,sys; j=json.load(open(sys.argv[1])); print("seed=%s ticks %s->%s units %s->%s evals=%s tickSteps=%s channel=%s tick=%s stub=%s" % (j["minimal"]["seed"], j["original"]["ticks"], j["minimal"]["ticks"], j["original"]["units"], j["minimal"]["units"], j["bounded"]["evaluations"], j["bounded"]["tickSteps"], j["minimal"]["channel"], j["minimal"]["divergingTick"], j["stub"]))' "$TMP/min_sab/e9c_minimizer.json")"
else
  bad "minimizer output missing shrink/bound/reproducer fields: $(python3 -c 'import json,sys; print(json.dumps(json.load(open(sys.argv[1])))[:400])' "$TMP/min_sab/e9c_minimizer.json" 2>/dev/null)"
fi
if json_check "$TMP/min_sab/e9c_minimizer.json" 'j["vdg"]["status"] == "mapped" and len(j["vdg"].get("nodes", [])) > 0 and all(n.get("node") and n.get("status") == "diverged" and n.get("reason") for n in j["vdg"]["nodes"])'; then
  ok "VDG mapping reported ($(python3 -c 'import json,sys; j=json.load(open(sys.argv[1]))["vdg"]; print("status=%s nodes=%d unproved=%s" % (j["status"], len(j.get("nodes",[])), ",".join(j.get("unprovedNodes",[])) or "none"))' "$TMP/min_sab/e9c_minimizer.json"))"
else
  bad "VDG mapping absent/unproved not named: $(python3 -c 'import json,sys; print(json.load(open(sys.argv[1])).get("vdg"))' "$TMP/min_sab/e9c_minimizer.json" 2>/dev/null | cut -c1-300)"
fi
REPRO_CMD="$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["reproCommand"])' "$TMP/min_sab/e9c_minimizer.json" 2>/dev/null)"
if [ -n "$REPRO_CMD" ]; then
  TURBO_DIFF_FUZZ_SABOTAGE=e9_key_mutate bash -c "$REPRO_CMD" >"$TMP/repro_rerun.log" 2>&1; RCR=$?
  if [ "$RCR" -eq 3 ] && grep -q 'DIFF FUZZ MISMATCH' "$TMP/repro_rerun.log"; then
    ok "printed minimal reproducer command reruns and fails: $REPRO_CMD (rc=3)"
  else
    bad "printed reproducer command did not rerun-fail (rc=$RCR): $REPRO_CMD"
  fi
else
  bad "no reproducer command in minimizer report"
fi

echo "== 5. minimizer stub must be rejected by the same acceptance check"
TURBO_DIFF_FUZZ_MINIMIZER_STUB=1 TURBO_DIFF_FUZZ_SABOTAGE=e9_key_mutate node scripts/turbo_diff_fuzz.mjs \
  --e9-repro "$TMP/sab_repro.json" --out "$TMP/min_stub" --e9-minimize \
  --e9-vdg-left "$TMP/turbo_clean.ssa.json" --e9-vdg-right "$TMP/turbo_mut.ssa.json" \
  >"$TMP/min_stub.log" 2>&1; RCS=$?
STUB_LINE="$(grep 'E9C MINIMIZE' "$TMP/min_stub.log" | head -1)"
echo "   stub log: $STUB_LINE"
if [ "$RCS" -eq 3 ] && json_check "$TMP/min_stub/e9c_minimizer.json" 'j["stub"] is True and j["status"]=="stub" and j["bounded"]["evaluations"]==0' \
   && ! accept_min "$TMP/min_stub/e9c_minimizer.json" 24; then
  ok "deliberate minimizer stub produced stub=true/evals=0 and was rejected by accept_min (gate would FAIL on a stub)"
else
  bad "minimizer stub leg was not rejected correctly (rc=$RCS)"
fi

echo "== 6. pins unchanged"
SRC_PIN="b331a246c15f4bc316c4de04b0b63d3eb7fca8d5605aa6e6761b804be659b396"
SRC_SHA="$(sha256sum demo/turbo_rush/turbo_rush_source.html | awk '{print $1}')"
if [ "$SRC_SHA" = "$SRC_PIN" ]; then ok "original HTML pin unchanged ($SRC_PIN)"; else bad "original HTML pin changed: $SRC_SHA"; fi

echo "============================================================"
echo "E9C MINIMIZE GATE: PASS=$PASS FAIL=$FAIL"
if [ "$FAIL" -ne 0 ]; then exit 1; fi
exit 0
