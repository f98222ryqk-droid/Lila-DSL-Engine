#!/usr/bin/env bash
# scripts/test_e10_4b.sh — Slice E10.4b gate: live-page ?fastmath=1 switch.
#
# Normal run asserts (PASS=6):
#   1. artifacts: default wasm hashes/sizes unchanged, new opt-in fast wasm
#      pinned, default wasm exposes no fastmath API, fast wasm exposes it;
#      Wasm size off/on/delta reported.
#   2. zero drift: goldens 124 zero drift; no shader, runner, old wasm or
#      default math/VM/AOT-bridge file changed vs main.
#   3. float rules: scripts/test_fp_rules.sh PASS.
#   4. default artifact / export gate: test_export.sh --checks-only PASS=34.
#   5. both-modes leg (SSA route): ?diag=1 old=current path, fast=E10.4;
#      old wasm loaded off, fast wasm on; default/fast state hashes pinned;
#      final frame pixel-identical; actual-cart stats and ULP bounds checked.
#   6. both-modes leg (legacy js_cart.html): same old/fast switch and diag;
#      state hashes pinned; all 37 sampled frames + final frame pixel-identical;
#      actual-cart stats checked.
#
# --sabotage patches the SSA diag readout in a temporary copy (marker
# SABOTAGE_E10_4B_DIAG_LANDED), runs the live diag probe, proves the marker
# landed in the output, restores the page, and exits non-zero when caught.
set -u
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
REPO="$(cd "$ROOT/.." && pwd)"
export PATH="$HOME/.cargo/bin:$HOME/.local/zig:$PATH"
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT
PASS=0; FAIL=0
ok() { echo "PASS: $*"; PASS=$((PASS+1)); }
bad() { echo "FAIL: $*"; FAIL=$((FAIL+1)); }
cd "$ROOT" || exit 2

setup_pw() {
  if [ -f "$ROOT/build/playwright/env.sh" ]; then . "$ROOT/build/playwright/env.sh"; fi
  if [ -f "$ROOT/build/playwright/fonts.conf" ]; then export FONTCONFIG_FILE="$ROOT/build/playwright/fonts.conf"; fi
  if [ -d "$ROOT/build/playwright/node_modules" ]; then export LILA_PLAYWRIGHT_DIR="$ROOT/build/playwright/node_modules"; fi
}

if [ "${1:-}" = "--sabotage" ]; then
  cp "$ROOT/web/js_cart_ssa.html" "$TMP/page.bak"
  restore_page() { cp "$TMP/page.bak" "$ROOT/web/js_cart_ssa.html"; }
  trap 'restore_page; rm -rf "$TMP"' EXIT
  python3 - "$ROOT/web/js_cart_ssa.html" <<'PY'
import sys
p = sys.argv[1]
s = open(p).read()
old = '    "math path: " + (fastmathActive ? "E10.4 fast kernels (sin/cos/tan/atan2/exp/log)" : "current path") + (fastmathRequested ? " (?fastmath=1)" : ""),'
new = '    "math path: current path // SABOTAGE_E10_4B_DIAG_LANDED",'
assert old in s, "sabotage target missing"
open(p, "w").write(s.replace(old, new, 1))
PY
  LANDED=0
  if [ $? -eq 0 ] && grep -q 'SABOTAGE_E10_4B_DIAG_LANDED' "$ROOT/web/js_cart_ssa.html"; then LANDED=1; fi
  setup_pw
  node "$ROOT/scripts/e10_4b_probe.mjs" --route ssa --diag-only --ticks 1 --out "$TMP/sab.json" >"$TMP/sab.log" 2>&1
  PRC=$?
  restore_page
  IN_OUT=0
  if grep -q 'SABOTAGE_E10_4B_DIAG_LANDED' "$TMP/sab.log" && grep -q 'live-diag old=true fast=false' "$TMP/sab.log"; then IN_OUT=1; fi
  echo "SABOTAGE REPORT: landed=$LANDED probe_rc=$PRC marker_in_output=$IN_OUT"
  grep -E 'live-diag|diag-fast|SABOTAGE_E10_4B' "$TMP/sab.log" | head -6
  if [ "$LANDED" -eq 1 ] && [ "$PRC" -ne 0 ] && [ "$IN_OUT" -eq 1 ]; then
    echo "E10.4B SABOTAGE: planted diag fault landed and was caught; gate exits non-zero"
    exit 1
  fi
  echo "E10.4B SABOTAGE: planted fault was not caught"
  exit 2
fi

# ---- 1. artifacts, exports, Wasm size off/on/delta ----
ART_OK=1
check_sha() {
  local f="$1" want="$2" got
  got=$(sha256sum "$f" | awk '{print $1}')
  if [ "$got" != "$want" ]; then echo "  hash mismatch $f: $got != $want"; ART_OK=0; fi
}
check_sha web/lila_domjs_glreal.wasm c37a9e3f12ee11327a4b1c7c3b38c1ebe1b8e211fc980f7f4fb432bfe2c4aa79
check_sha web/lila_domjs_ssa.wasm e280539b765eae08234411a4146902683fecf94112c2301de52d33274e9e99df
check_sha web/lila.wasm dc634d66db3c60b236fefc604105822cef64f2a7f7ec460cf2d7c29ddcaf427e
check_sha web/lila_domjs_glreal_fastmath.wasm a197c8f648acdbbf0e798918ccad757161785f93d6853fb92c160db5a91de94c
check_sha web/lila_domjs_ssa_fastmath.wasm 7e8321b00d1d3a028714c69645b950384fe0610173d01b01da9c31be3aa5f8cb
SZ_GL_OFF=$(stat -c%s web/lila_domjs_glreal.wasm); SZ_GL_ON=$(stat -c%s web/lila_domjs_glreal_fastmath.wasm)
SZ_SSA_OFF=$(stat -c%s web/lila_domjs_ssa.wasm); SZ_SSA_ON=$(stat -c%s web/lila_domjs_ssa_fastmath.wasm)
SZ_PIN=$(stat -c%s web/lila.wasm)
[ "$SZ_PIN" -eq 1179195 ] || { echo "  pinned lila.wasm size $SZ_PIN != 1179195"; ART_OK=0; }
node - "$ROOT" <<'JS' || ART_OK=0
const fs = require('fs'), path = require('path');
const root = process.argv[2];
function exps(file) {
  const m = new WebAssembly.Module(fs.readFileSync(path.join(root, file)));
  return new Set(WebAssembly.Module.exports(m).map((e) => e.name));
}
const checks = [
  ['web/lila_domjs_glreal.wasm', false],
  ['web/lila_domjs_ssa.wasm', false],
  ['web/lila_domjs_glreal_fastmath.wasm', true],
  ['web/lila_domjs_ssa_fastmath.wasm', true],
];
for (const [file, hasFast] of checks) {
  const e = exps(file);
  const got = e.has('lila_fastmath_set') && e.has('lila_fastmath_get') && e.has('lila_fastmath_trace_set') && e.has('lila_fastmath_stats_ptr') && e.has('lila_fastmath_stats_n');
  if (got !== hasFast) { console.log(`  export mismatch ${file}: fastmath_api=${got} expected=${hasFast}`); process.exit(1); }
  if (!e.has(hasFast ? 'lila_fastmath_stats_reset' : 'lila_init')) { console.log(`  missing expected export in ${file}`); process.exit(1); }
}
JS
if [ "$ART_OK" -eq 1 ]; then
  echo "  wasm size off/on/delta: legacy glreal $SZ_GL_OFF / $SZ_GL_ON / +$((SZ_GL_ON - SZ_GL_OFF)) B; SSA $SZ_SSA_OFF / $SZ_SSA_ON / +$((SZ_SSA_ON - SZ_SSA_OFF)) B; pinned lila.wasm $SZ_PIN B unchanged"
  ok "artifacts: default and fast wasm hashes pinned; default has no fastmath exports; fast has 6-export API; Wasm size off/on/delta reported"
else
  bad "artifact/hash/export check failed"
fi

# ---- 2. zero drift ----
DRIFT=0
bash "$ROOT/scripts/freeze_goldens.sh" --check >"$TMP/freeze.log" 2>&1
grep -q 'goldens: 124 files verified, zero drift' "$TMP/freeze.log" || { DRIFT=1; cat "$TMP/freeze.log"; }
CHANGED=$(git -C "$REPO" diff --name-only main -- \
  '*.wgsl' '*.glsl' '*.vert' '*.frag' \
  lila_engine/web/lila_domjs_glreal.wasm \
  lila_engine/web/lila_domjs_ssa.wasm \
  lila_engine/web/lila_domjs.wasm \
  lila_engine/web/lila.wasm \
  lila_engine/runtime/runner \
  lila_engine/runtime/src/ffast.zig \
  lila_engine/runtime/src/fmath64.zig \
  lila_engine/runtime/src/fmath64_trig.zig \
  lila_engine/runtime/src/fmath64_invtrig.zig \
  lila_engine/runtime/src/fmath64_explog.zig \
  lila_engine/runtime/src/fmath64_misc.zig \
  lila_engine/runtime/src/fmathex_eval.zig \
  lila_engine/runtime/src/vm.zig \
  lila_engine/runtime/src/lila_aot_bridge.zig || true)
[ -z "$CHANGED" ] || { DRIFT=1; echo "DRIFT FILES: $CHANGED"; }
if [ "$DRIFT" -eq 0 ]; then
  ok "zero drift: goldens 124 verified zero drift; no shader, runner, old wasm, or default math/VM/AOT-bridge file changed vs main"
else
  bad "zero drift check failed"
fi

# ---- 3. float rules ----
bash "$ROOT/scripts/test_fp_rules.sh" >"$TMP/fp.log" 2>&1
FRC=$?
if [ "$FRC" -eq 0 ] && grep -q '^PASS: float rules' "$TMP/fp.log"; then
  ok "test_fp_rules PASS"
else
  bad "test_fp_rules failed rc=$FRC"
fi

# ---- 4. default artifact / export gate ----
LILA_EXPORT_OUT="$TMP/export_gate" bash "$ROOT/scripts/test_export.sh" --checks-only >"$TMP/export.log" 2>&1
if grep -q '^EXPORT GATE CHECKS: PASS=34 FAIL=0$' "$TMP/export.log" \
   && grep -q 'web game.wasm is the pinned default engine Wasm (1,179,195 B)' "$TMP/export.log"; then
  grep -E 'pinned default engine Wasm|EXPORT GATE CHECKS' "$TMP/export.log" | sed 's/^/  /'
  ok "default export gate PASS=34 FAIL=0; pinned 1,179,195 B artifact untouched"
else
  bad "export gate failed: $(grep -E 'FAIL|EXPORT GATE CHECKS' "$TMP/export.log" | tail -4)"
fi

# ---- 5/6. both-modes live probe (SSA + legacy) ----
setup_pw
node "$ROOT/scripts/e10_4b_probe.mjs" --ticks 360 --route all --out "$TMP/probe.json" >"$TMP/probe.log" 2>&1
PRC=$?
if [ "$PRC" -ne 0 ] || [ ! -s "$TMP/probe.json" ]; then
  bad "both-modes probe failed rc=$PRC: $(tail -8 "$TMP/probe.log")"
else
  python3 - "$TMP/probe.json" >"$TMP/probe_check.log" 2>&1 <<'PY'
import json,sys
d=json.load(open(sys.argv[1]))
assert d['ticks']==360

def check_route(rid, old_wasm, fast_wasm, old_hash, fast_hash, calls, bitdiffs, ssa):
    r=d['routes'][rid]
    o=r['compare']['old']; f=r['compare']['fast']
    assert o['wasmUrl']==old_wasm, (rid,'old wasm',o['wasmUrl'])
    assert f['wasmUrl']==fast_wasm, (rid,'fast wasm',f['wasmUrl'])
    assert o['active'] is False and f['active'] is True, (rid,'active flags',o['active'],f['active'])
    assert o['stateHash']==old_hash, (rid,'old state hash',o['stateHash'],old_hash)
    assert f['stateHash']==fast_hash, (rid,'fast state hash',f['stateHash'],fast_hash)
    assert o['pixelHash']==f['pixelHash'], (rid,'pixel hash differs',o['pixelHash'],f['pixelHash'])
    assert r['diff']['diffPixels']==0 and r['diff']['maxChannelDelta']==0, (rid,'final pixel diff',r['diff'])
    assert o['errors']==[] and f['errors']==[], (rid,'page errors',o['errors'],f['errors'])
    assert r['live']['ok']=={'old':True,'fast':True}, (rid,'live diag ok',r['live']['ok'])
    assert 'math path: current path' in r['live']['old']['diag']
    assert 'math path: E10.4 fast kernels (sin/cos/tan/atan2/exp/log) (?fastmath=1)' in r['live']['fast']['diag']
    assert ('wasm: '+old_wasm) in r['live']['old']['diag']
    assert ('wasm: '+fast_wasm) in r['live']['fast']['diag']
    fh=r['frameHashDiff']
    assert fh['samples']==37, (rid,'frame hash samples',fh)
    if rid=='ssa':
        assert fh['changed']==1 and fh['firstChangedTick']==340, ('ssa frame hashes',fh)
    else:
        assert fh['changed']==0, ('legacy frame hashes',fh)
    s=f['stats']
    assert s is not None, (rid,'no stats')
    for k,(c,bd,absbits) in calls.items():
        v=s[k]
        assert v['calls']==c, (rid,k,'calls',v['calls'],c)
        assert v['bitDiffCalls']==bd, (rid,k,'bitDiffCalls',v['bitDiffCalls'],bd)
        if absbits:
            assert v['maxAbsBits']==absbits, (rid,k,'maxAbsBits',v['maxAbsBits'],absbits)
        else:
            assert v['numericDiffCalls']==0 and v['signFlipCalls']==0, (rid,k,'expected zero diff',v)
    if rid=='ssa':
        assert s['cos']['signFlipCalls']==4 and s['cos']['maxSameSignUlp']==46, ('ssa cos',s['cos'])
        assert s['sin']['maxUlpAtABits']==1078530011, ('ssa sin root',s['sin'])
    else:
        assert s['cos']['signFlipCalls']==4 and s['cos']['maxSameSignUlp']==46, ('legacy cos',s['cos'])
        assert s['tan']['maxSameSignUlp']==0, ('legacy tan 360',s['tan'])
    print(f"{rid}: old={o['stateHash']} fast={f['stateHash']} final-pixels=identical frame-hash-diff={fh['changed']}/{fh['samples']}")
    print(f"  calls: " + ", ".join(f"{k}={s[k]['calls']}(diff={s[k]['bitDiffCalls']})" for k in ['sin','cos','tan','atan2','exp','log']))

A=872415232  # f32 2^-23 = 1.1920929e-7
check_route('ssa', 'lila_domjs_ssa.wasm', 'lila_domjs_ssa_fastmath.wasm',
            '070D4B414C436A59', 'BBDC0A7E8A9A9327', {
  'sin': (2950, 485, A), 'cos': (2230, 18, 862909580), 'tan': (360, 0, 0),
  'atan2': (0, 0, 0), 'exp': (720, 0, 0), 'log': (0, 0, 0)}, None, True)
check_route('legacy', 'lila_domjs_glreal.wasm', 'lila_domjs_glreal_fastmath.wasm',
            '343C8CF38C1774B7', 'E83DF22F5B0323FA', {
  'sin': (3297, 1002, A), 'cos': (428, 16, 862909580), 'tan': (360, 0, 0),
  'atan2': (0, 0, 0), 'exp': (0, 0, 0), 'log': (0, 0, 0)}, None, False)
print('PROBE_CHECK_OK')
PY
  PC=$?
  sed 's/^/  /' "$TMP/probe_check.log"
  if [ "$PC" -eq 0 ] && grep -q '^PROBE_CHECK_OK$' "$TMP/probe_check.log" \
     && grep -q '^ssa: ' "$TMP/probe_check.log" && grep -q '^legacy: ' "$TMP/probe_check.log"; then
    ok "both-modes SSA: old/fast wasm+diag, pinned state hashes, final pixels identical, stats and ULP bounds verified"
    ok "both-modes legacy: old/fast wasm+diag, pinned state hashes, 37/37 sampled + final frames pixel-identical, stats verified"
  else
    bad "both-modes probe JSON assertions failed (rc=$PC): $(tail -6 "$TMP/probe_check.log")"
  fi
fi

echo "E10.4B GATE SUMMARY: PASS=$PASS FAIL=$FAIL"
[ "$FAIL" -eq 0 ]
