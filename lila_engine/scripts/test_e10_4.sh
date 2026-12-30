#!/usr/bin/env bash
# scripts/test_e10_4.sh — Slice E10.4 gate: pure-f32 math kernels.
#
# Normal run asserts (PASS=6):
#   1. builds runtime/src/e10_4_probe.zig (ReleaseFast)
#   2. probe ULP bounds: 12 kernels, edge + seeded random + full exponent-bin
#      sweep, worst <= pinned bound, zero contract errors
#   3. probe speed report: 12 kernels, 21 alternating runs, medians + ranges
#   4. zero drift: goldens 124 verified zero drift; no shader/prebuilt/default
#      math file changed vs main
#   5. strict-f32 source audit (no f64/std.math/@sin/@exp in math_kernels.zig),
#      no default-path import of math_kernels, and scripts/test_fp_rules.sh
#   6. default artifact gate: test_export.sh --checks-only PASS=34 FAIL=0
#
# --sabotage plants one fault in a temporary copy of the runtime source
# (PI2_0 changes from 1.5703125 to 1.57080078125), builds the probe and exits
# non-zero when the probe catches the fault with ULP_FAIL.
set -u
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
REPO="$(cd "$ROOT/.." && pwd)"
export PATH="$HOME/.cargo/bin:$HOME/.local/zig:$PATH"
ZIG="${ZIG:-$HOME/.local/zig/zig}"
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT
PASS=0; FAIL=0
ok() { echo "PASS: $*"; PASS=$((PASS+1)); }
bad() { echo "FAIL: $*"; FAIL=$((FAIL+1)); }
cd "$ROOT" || exit 2

PROBE="$TMP/e10_4_probe"
if [ "${1:-}" = "--sabotage" ]; then
  cp -r "$ROOT/runtime/src" "$TMP/sab_src"
  python3 - "$TMP/sab_src/math_kernels.zig" <<'PY'
import sys
p=sys.argv[1]; s=open(p).read()
old='const PI2_0: f32 = 1.5703125; // 0x3FC90000'
new='const PI2_0: f32 = 1.57080078125; // SABOTAGE planted fault'
assert old in s, 'sabotage target missing'
open(p,'w').write(s.replace(old,new,1))
PY
  LANDED=0
  if [ $? -eq 0 ] && grep -q 'SABOTAGE planted fault' "$TMP/sab_src/math_kernels.zig"; then LANDED=1; fi
  mkdir -p "$TMP/sab_pkg/src"
  cp "$TMP/sab_src/math_kernels.zig" "$TMP/sab_src/e10_4_probe.zig" "$TMP/sab_src/ffast.zig" \
     "$TMP/sab_src/fmath64.zig" "$TMP/sab_src/fmath64_trig.zig" "$TMP/sab_src/fmath64_invtrig.zig" \
     "$TMP/sab_src/fmath64_explog.zig" "$TMP/sab_src/fmath64_misc.zig" "$TMP/sab_src/fmath_fallback.zig" \
     "$TMP/sab_src/softfloat.zig" "$TMP/sab_src/engine_config.zig" "$TMP/sab_src/luts_frozen.zig" \
     "$TMP/sab_pkg/src/" 2>/dev/null || cp "$TMP/sab_src/"*.zig "$TMP/sab_pkg/src/"
  ( cd "$TMP/sab_pkg" && "$ZIG" build-exe src/e10_4_probe.zig -O ReleaseFast -femit-bin="$TMP/probe_sab" ) \
      >"$TMP/sab_build.log" 2>&1
  BRC=$?
  if [ "$BRC" -eq 0 ]; then
    "$TMP/probe_sab" >"$TMP/sab_run.log" 2>&1
    RRC=$?
  else
    RRC=99
  fi
  FAILS=$(grep -c '^ULP_FAIL ' "$TMP/sab_run.log" 2>/dev/null || true)
  echo "SABOTAGE REPORT: landed=$LANDED build_rc=$BRC run_rc=$RRC ulp_fail_lines=$FAILS"
  grep '^ULP_FAIL \|^CONTRACT ' "$TMP/sab_run.log" 2>/dev/null | head -6
  if [ "$LANDED" -eq 1 ] && [ "$BRC" -eq 0 ] && [ "$RRC" -ne 0 ] && [ "$FAILS" -ge 1 ]; then
    echo "E10.4 SABOTAGE: planted PI2_0 fault was caught; gate exits non-zero"
    exit 1
  fi
  echo "E10.4 SABOTAGE: planted fault was not caught"
  tail -8 "$TMP/sab_build.log" 2>/dev/null
  exit 2
fi

# ---- 1. build probe ----
( cd "$ROOT/runtime" && "$ZIG" build-exe src/e10_4_probe.zig -O ReleaseFast -femit-bin="$PROBE" ) \
    >"$TMP/build.log" 2>&1
if [ -x "$PROBE" ]; then
  ok "built ReleaseFast probe (runtime/src/e10_4_probe.zig)"
else
  bad "probe build failed: $(tail -8 "$TMP/build.log")"
  echo "E10.4 GATE SUMMARY: PASS=$PASS FAIL=$FAIL"
  exit 2
fi

# ---- 2. probe accuracy + bounds ----
"$PROBE" >"$TMP/probe.log" 2>&1
PRC=$?
if [ "$PRC" -eq 0 ] && grep -q '^E10_4_OK$' "$TMP/probe.log" \
   && ! grep -q '^ULP_FAIL ' "$TMP/probe.log"; then
  python3 - "$TMP/probe.log" >"$TMP/ulp_check.log" 2>&1 <<'PY'
import re,sys
log=open(sys.argv[1]).read()
expected={'sin':2,'cos':2,'tan':3,'atan2':3,'sqrt':0,'rsqrt':2,'exp':1,'log':2,'floor':0,'ceil':0,'round':0,'pow':190}
rows={}
for line in log.splitlines():
    m=re.match(r'^ULP (\w+) worst=(\d+) edge=(\d+) random=(\d+) sweep=(\d+) counts=\[(\d+),(\d+),(\d+)\] .* contract_errors=(\d+) bound=(\d+)$', line)
    if not m: continue
    name=m.group(1); worst,edge,rnd,sweep,cnt_e,cnt_r,cnt_s,contract,bound=map(int,m.groups()[1:])
    rows[name]=(worst,edge,rnd,sweep,cnt_e,cnt_r,cnt_s,contract,bound,line)
assert set(rows)==set(expected), f'rows {sorted(rows)} != {sorted(expected)}'
for name,bound in expected.items():
    worst,edge,rnd,sweep,cnt_e,cnt_r,cnt_s,contract,printed,line=rows[name]
    assert printed==bound, f'{name} bound printed {printed} != {bound}'
    assert worst<=bound, f'{name} worst {worst} > bound {bound}'
    assert contract==0, f'{name} contract errors {contract}'
    assert cnt_r==200000 and cnt_e>=30 and cnt_s>0, f'{name} counts {cnt_e},{cnt_r},{cnt_s}'
    print(line)
print(f'ULP_CHECK_OK kernels={len(rows)}')
PY
  P=$?
  sed 's/^/  /' "$TMP/ulp_check.log"
  if [ "$P" -eq 0 ] && grep -q '^ULP_CHECK_OK kernels=12$' "$TMP/ulp_check.log"; then
    ok "ULP bounds: 12 kernels within pinned bounds; edge + 200k random + exponent-bin sweep; 0 contract errors"
  else
    bad "ULP bound check failed: $P"
  fi
else
  echo "$(grep '^ULP \|^ULP_FAIL \|^CONTRACT ' "$TMP/probe.log" | tail -16)"
  bad "probe failed rc=$PRC"
fi

# ---- 3. speed report ----
SPEED_N=$(grep -c '^SPEED ' "$TMP/probe.log" || true)
SPEED_OK=1
for n in sin cos tan atan2 sqrt rsqrt exp log floor ceil round pow; do
  grep -q "^SPEED $n runs=21 calls_per_run=32768 new_med_ns=[0-9.]* new_range_ns=\[[0-9.]*,[0-9.]*\] old_med_ns=[0-9.]* old_range_ns=\[[0-9.]*,[0-9.]*\] ratio=[0-9.]*x slower=\(yes\|no\) .*" "$TMP/probe.log" || SPEED_OK=0
done
if [ "$SPEED_N" -eq 12 ] && [ "$SPEED_OK" -eq 1 ]; then
  grep '^SPEED ' "$TMP/probe.log" | awk '{print "  "$1" "$2" "$5" "$6" "$7" "$8" "$9" "$10}'
  SLOW=$(grep '^SPEED ' "$TMP/probe.log" | awk '$0 ~ /slower=yes/ {printf "%s ", $2}')
  echo "SLOWER_KERNELS: ${SLOW:-none}"
  ok "speed measured for 12 kernels (21 interleaved runs, medians + ranges); slower=[${SLOW:-none}]"
else
  bad "speed lines missing or malformed (count=$SPEED_N)"
fi

# ---- 4. zero drift ----
DRIFT=0
bash "$ROOT/scripts/freeze_goldens.sh" --check >"$TMP/freeze.log" 2>&1
grep -q 'goldens: 124 files verified, zero drift' "$TMP/freeze.log" || DRIFT=1
CHANGED=$(git -C "$REPO" diff --name-only main -- \
  '*.wgsl' '*.glsl' '*.vert' '*.frag' '*.wasm' \
  lila_engine/runtime/runner \
  lila_engine/runtime/src/ffast.zig \
  lila_engine/runtime/src/fmath64.zig \
  lila_engine/runtime/src/fmath64_trig.zig \
  lila_engine/runtime/src/fmath64_invtrig.zig \
  lila_engine/runtime/src/fmath64_explog.zig \
  lila_engine/runtime/src/fmath64_misc.zig \
  lila_engine/runtime/src/fmathex_eval.zig \
  lila_engine/runtime/src/vm.zig \
  lila_engine/runtime/src/lila_aot_bridge.zig \
  ':!lila_engine/web/lila_domjs_glreal_fastmath.wasm' \
  ':!lila_engine/web/lila_domjs_ssa_fastmath.wasm' || true)
[ -z "$CHANGED" ] || { DRIFT=1; echo "DRIFT FILES: $CHANGED"; }
if [ "$DRIFT" -eq 0 ]; then
  ok "zero drift: goldens 124 zero drift; no shader, prebuilt, or default math file changed vs main"
else
  bad "zero drift check failed"
fi

# ---- 5. strict f32 + default-path isolation + float rules ----
SRC_OK=1
if grep -nE 'f64|std\.math|@sin\(|@cos\(|@tan\(|@exp\(|@log\(' runtime/src/math_kernels.zig | grep -vE '^[0-9]+:[[:space:]]*//' >"$TMP/strict.log"; then
  SRC_OK=0; cat "$TMP/strict.log"
fi
IMPORTS=$(grep -rn '@import("math_kernels.zig")' runtime/src --include='*.zig' | grep -vE 'runtime/src/(math_kernels|e10_4_probe)\.zig:' | grep -vF 'runtime/src/dom_js.zig:8:const math_kernels = if (engine_config.FASTMATH) @import("math_kernels.zig") else struct {};' || true)
[ -z "$IMPORTS" ] || { SRC_OK=0; echo "$IMPORTS"; }
bash "$ROOT/scripts/test_fp_rules.sh" >"$TMP/fp.log" 2>&1
FRC=$?
if [ "$SRC_OK" -eq 1 ] && [ "$FRC" -eq 0 ] && grep -q '^PASS: float rules' "$TMP/fp.log"; then
  ok "strict f32 audit (no f64/std.math/trig libm), no default-path import, test_fp_rules PASS"
else
  bad "strict-f32/default-path/float-rules check failed (src=$SRC_OK fp_rc=$FRC)"
fi

# ---- 6. default artifact / export gate ----
LILA_EXPORT_OUT="$TMP/export_gate" bash "$ROOT/scripts/test_export.sh" --checks-only >"$TMP/export.log" 2>&1
if grep -q '^EXPORT GATE CHECKS: PASS=34 FAIL=0$' "$TMP/export.log" \
   && grep -q 'web game.wasm is the pinned default engine Wasm (1,179,195 B)' "$TMP/export.log"; then
  grep -E 'pinned default engine Wasm|EXPORT GATE CHECKS' "$TMP/export.log" | sed 's/^/  /'
  ok "default export gate PASS=34 FAIL=0; pinned 1,179,195 B artifact untouched"
else
  bad "export gate failed: $(grep -E 'FAIL|EXPORT GATE CHECKS' "$TMP/export.log" | tail -4)"
fi

echo "E10.4 GATE SUMMARY: PASS=$PASS FAIL=$FAIL"
[ "$FAIL" -eq 0 ]
