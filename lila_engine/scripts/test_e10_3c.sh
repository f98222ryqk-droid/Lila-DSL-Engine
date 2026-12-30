#!/usr/bin/env bash
# scripts/test_e10_3c.sh — Slice E10.3c gate: opt-in v21 wire + always-on legacy lift.
#
# Switch ON  : LILA_WIRE_V21=1 makes new carts emit v21 with flags bit 10 and the
#              storage-width trailer. The gate builds a temporary runner (new
#              loader source) without touching tracked prebuilt binaries.
# Switch OFF : the default build emits legacy v1..v20 and must keep the pinned
#              prebuilt artifacts unchanged:
#                web/lila.wasm 1,179,195 B SHA-256 dc634d66...
#                runtime/runner 14,792,600 B SHA-256 08aa9997...
#              and test_export.sh --checks-only must return PASS=34 FAIL=0.
#
# Normal run asserts (PASS=6):
#   1. probe + temporary runner build; prereqs present
#   2. spec/generated wire 21 + switch-on probe widths (narrow + 64-bit fallback)
#   3. switch-on native v21 micro cart builds and runs
#   4. every committed v1..v20 cart lifts (+8 B) and runs identically
#   5. default mode: pinned artifacts unchanged + legacy micro runs + export PASS=34
#   6. freeze goldens 124 files, zero drift
#
# --sabotage plants two faults and exits non-zero when both are caught:
#   bad-width: rewrite unproven 64-bit slots to 8-bit; probe reports mismatches.
#   bad-lift : naive version-byte bump (no wrapper); runner must diverge/fail.
set -u
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
export PATH="$HOME/.cargo/bin:$HOME/.local/zig:$PATH"
ZIG="${ZIG:-$HOME/.local/zig/zig}"
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT
PASS=0; FAIL=0
ok() { echo "PASS: $*"; PASS=$((PASS+1)); }
bad() { echo "FAIL: $*"; FAIL=$((FAIL+1)); }
cd "$ROOT" || exit 2

PROBE="$ROOT/compiler/target/release/examples/e10_3c_probe"
RUNNER="$ROOT/runtime/runner"
LILAC="$ROOT/compiler/target/release/lilac"
TMPRUN="$TMP/runner-new"

cargo build --release --manifest-path "$ROOT/compiler/Cargo.toml" --example e10_3c_probe \
  >"$TMP/build.log" 2>&1
BUILD_OK=0
[ -x "$PROBE" ] && [ -x "$RUNNER" ] && [ -x "$LILAC" ] && BUILD_OK=1
RUNNER_OK=0
if [ "$BUILD_OK" -eq 1 ]; then
  ( cd "$ROOT/runtime" && "$ZIG" build-exe src/runner.zig -O ReleaseSafe -lc \
      -femit-bin="$TMPRUN" ) >"$TMP/runner_build.log" 2>&1
  [ -x "$TMPRUN" ] && RUNNER_OK=1
fi

if [ "${1:-}" = "--sabotage" ]; then
  if [ "$BUILD_OK" -ne 1 ] || [ "$RUNNER_OK" -ne 1 ]; then
    bad "missing probe/lilac/runner: $(tail -8 "$TMP/build.log") $(tail -8 "$TMP/runner_build.log" 2>/dev/null)"
    echo "E10.3c GATE SUMMARY: PASS=$PASS FAIL=$FAIL"
    exit 2
  fi
  echo "== E10.3c sabotage legs: wrong width on unproven slot, naive version bump"
  LILA_WIRE_V21=1 "$PROBE" bad-width >"$TMP/sab_width.log" 2>&1; RC1=$?
  M1=$(grep -c 'SABOTAGE landed: bad-width' "$TMP/sab_width.log" || true)
  N1=$(grep -o 'mismatches=[0-9]*' "$TMP/sab_width.log" | tail -1 | cut -d= -f2)
  ORIG="$ROOT/build/render_gate/cart_a.libyte"
  BADLIFT="$TMP/bad_lift.libyte"
  "$PROBE" bad-lift "$ORIG" "$BADLIFT" >"$TMP/sab_lift.log" 2>&1; RC2=$?
  mkdir -p "$TMP/r1" "$TMP/r2"
  ( cd "$TMP/r1" && timeout 10 "$TMPRUN" "$ORIG" --frames 2 --record "$TMP/o.lir" >"$TMP/o.log" 2>&1 ); RCO=$?
  ( cd "$TMP/r2" && timeout 10 "$TMPRUN" "$BADLIFT" --frames 2 --record "$TMP/b.lir" >"$TMP/b.log" 2>&1 ); RCB=$?
  DIFF=0
  if [ "$RCO" -ne "$RCB" ]; then DIFF=1; fi
  if [ -f "$TMP/o.lir" ] && [ -f "$TMP/b.lir" ] && ! cmp -s "$TMP/o.lir" "$TMP/b.lir"; then DIFF=1; fi
  OF=$(grep '^  frame ' "$TMP/o.log" || true)
  BF=$(grep '^  frame ' "$TMP/b.log" || true)
  if [ "$OF" != "$BF" ]; then DIFF=1; fi
  echo "SABOTAGE REPORT: bad-width rc=$RC1 landed=$M1 mismatches=${N1:-?} bad-lift rc=$RC2 runner_orig=$RCO runner_bad=$RCB diverged=$DIFF"
  if [ "$RC1" -ne 0 ] && [ "$M1" -ge 1 ] && [ "${N1:-0}" -gt 0 ] \
     && [ "$RC2" -eq 0 ] && [ "$DIFF" -eq 1 ]; then
    echo "E10.3c SABOTAGE: both planted faults were caught; gate exits non-zero"
    exit 1
  fi
  echo "E10.3c SABOTAGE: a planted fault was not caught"
  tail -6 "$TMP/sab_width.log"
  tail -6 "$TMP/sab_lift.log"
  exit 2
fi

if [ "$BUILD_OK" -eq 1 ] && [ "$RUNNER_OK" -eq 1 ]; then
  ok "built e10_3c_probe and temporary new-loader runner (release); lilac present"
else
  bad "missing probe/lilac/runner: $(tail -8 "$TMP/build.log") $(tail -8 "$TMP/runner_build.log" 2>/dev/null)"
  echo "E10.3c GATE SUMMARY: PASS=$PASS FAIL=$FAIL"
  exit 2
fi

# ---- switch ON: spec/generated + probe ----
LILA_WIRE_V21=1 "$PROBE" >"$TMP/probe.log" 2>&1; RC=$?
cat "$TMP/probe.log"
if grep -q '^\[\[wire_version\]\]' "$ROOT/spec/render_spec.toml" \
   && grep -q 'WIRE_VERSION_LATEST: u16 = 21;' "$ROOT/compiler/src/gen_spec_registry.rs" \
   && grep -q 'WIRE_VERSION_LATEST: u16 = 21;' "$ROOT/runtime/src/gen_spec_registry.zig" \
   && [ "$RC" -eq 0 ] \
   && grep -q '^SPEC wire=21 legacy=1\.\.20 spec_hash=[0-9a-f]\{16\}$' "$TMP/probe.log" \
   && grep -Eq '^NARROW bytes=[0-9]+ version=21 flags=0x[0-9a-f]{4} slots=2 widths=0x[0-9a-f]{2},0x[0-9a-f]{2}$' "$TMP/probe.log" \
   && grep -Eq '^FALLBACK bytes=[0-9]+ version=21 flags=0x[0-9a-f]{4} slots=2 widths=0xc0,0xc0 fallback=2$' "$TMP/probe.log" \
   && grep -q '^E10.3C_OK$' "$TMP/probe.log"; then
  ok "switch on: spec + generated wire 21; probe v21 narrow widths <64 with 64-bit fallback"
else
  bad "switch-on spec/probe failed (rc=$RC): $(tail -6 "$TMP/probe.log")"
fi

# ---- switch ON: native v21 micro cart ----
LILA_WIRE_V21=1 "$LILAC" build "$ROOT/demo/micro.lila" -o "$TMP/micro_v21.libyte" >"$TMP/micro_v21.log" 2>&1; RCB=$?
mkdir -p "$TMP/mrun21"
( cd "$TMP/mrun21" && timeout 10 "$TMPRUN" "$TMP/micro_v21.libyte" --frames 2 --record "$TMP/micro_v21.lir" >"$TMP/mrun21.log" 2>&1 ); RCR=$?
if [ "$RCB" -eq 0 ] && [ "$RCR" -eq 0 ] \
   && python3 - "$TMP/micro_v21.libyte" <<'PY'
import struct,sys
b=open(sys.argv[1],'rb').read()
assert b[:4]==b'LIBY'
v,f=struct.unpack('<HH',b[4:8])
assert v==21, v
assert f & 1024, f
print(f"switch-on micro native v{v} bytes={len(b)} flags=0x{f:04x}")
PY
then
  ok "switch on: new micro cart is native v21 (flags bit 10) and runs on new-loader runner"
else
  bad "switch-on micro v21 build/run failed (build=$RCB run=$RCR)"
fi

# ---- switch ON: legacy lift round-trip over every committed v1..v20 cart ----
python3 - "$ROOT" "$TMP" "$TMPRUN" <<'PY' >"$TMP/roundtrip.log" 2>&1
import os,glob,struct,subprocess,sys
root,tmp,runner=sys.argv[1],sys.argv[2],sys.argv[3]
probe=os.path.join(root,'compiler/target/release/examples/e10_3c_probe')
carts=[]
for p in sorted(glob.glob(root+'/**/*.libyte',recursive=True)):
    try:
        b=open(p,'rb').read(8)
        if len(b)>=8 and b[:4]==b'LIBY':
            v=struct.unpack('<H',b[4:6])[0]
            if 1<=v<=20: carts.append((p,v))
    except Exception: pass
versions=sorted(set(v for _,v in carts))
total=len(carts); runner_ok=0; equal=0; mismatches=0
env=dict(os.environ); env['LILA_WIRE_V21']='1'
for idx,(p,v) in enumerate(carts):
    up=os.path.join(tmp,f'u{idx}.libyte')
    r=subprocess.run([probe,'upgrade',p,up],capture_output=True,text=True,env=env)
    if r.returncode!=0 or 'UPGRADED' not in r.stdout or os.path.getsize(up)!=os.path.getsize(p)+8:
        mismatches+=1
        if mismatches<=3: print('MISMATCH upgrade',p)
        continue
    recs=[]
    for tag,cart in [('o',p),('u',up)]:
        rec=os.path.join(tmp,f'{idx}_{tag}.lir')
        cwd=os.path.join(tmp,f'w{idx}_{tag}'); os.makedirs(cwd,exist_ok=True)
        try:
            rr=subprocess.run([runner,cart,'--frames','2','--record',rec],cwd=cwd,capture_output=True,text=True,timeout=10)
            lines=[ln for ln in (rr.stdout+rr.stderr).splitlines() if ln.startswith('  frame ')]
            movie=open(rec,'rb').read() if os.path.exists(rec) else None
            recs.append((rr.returncode,lines,movie))
        except subprocess.TimeoutExpired:
            recs.append(('timeout',[],None))
    if recs[0]==recs[1]:
        equal+=1
        if recs[0][0]==0: runner_ok+=1
    else:
        mismatches+=1
        if mismatches<=3: print('MISMATCH run',p,recs[0][0],recs[1][0])
print(f"ROUNDTRIP carts={total} versions={','.join(map(str,versions))} runner_ok={runner_ok} all_equal={equal} mismatches={mismatches} wrapper_bytes=+8")
PY
cat "$TMP/roundtrip.log"
if grep -Eq '^ROUNDTRIP carts=[0-9]+ versions=.* runner_ok=[0-9]+ all_equal=[0-9]+ mismatches=0 wrapper_bytes=\+8$' "$TMP/roundtrip.log" \
   && grep -q 'versions=.*\b1\b' "$TMP/roundtrip.log" \
   && grep -q 'versions=.*\b20\b' "$TMP/roundtrip.log"; then
  ok "legacy lift (always on): every committed v1..v20 cart lifts losslessly (+8 B) with identical draws/state/report lines"
else
  bad "legacy roundtrip proof failed: $(tail -4 "$TMP/roundtrip.log")"
fi

# ---- switch OFF (default): pinned artifacts unchanged + legacy micro + export PASS=34 ----
def_ok=1
wasm_size=$(stat -c%s "$ROOT/web/lila.wasm"); wasm_sha=$(sha256sum "$ROOT/web/lila.wasm" | cut -d' ' -f1)
rtwasm_size=$(stat -c%s "$ROOT/runtime/wasm.wasm"); rtwasm_sha=$(sha256sum "$ROOT/runtime/wasm.wasm" | cut -d' ' -f1)
run_size=$(stat -c%s "$ROOT/runtime/runner"); run_sha=$(sha256sum "$ROOT/runtime/runner" | cut -d' ' -f1)
if [ "$wasm_size" = "1179195" ] && [ "$wasm_sha" = "dc634d66db3c60b236fefc604105822cef64f2a7f7ec460cf2d7c29ddcaf427e" ] \
   && [ "$rtwasm_size" = "1179195" ] && [ "$rtwasm_sha" = "dc634d66db3c60b236fefc604105822cef64f2a7f7ec460cf2d7c29ddcaf427e" ] \
   && [ "$run_size" = "14792600" ] && [ "$run_sha" = "08aa9997d49a647dbef32cf0addf48dafc89018b3ab0c7e5b7501c8a0f44e9c2" ]; then
  echo "DEFAULT ARTIFACT pinned web/lila.wasm=${wasm_size}B ${wasm_sha} runner=${run_size}B ${run_sha}"
else
  def_ok=0; echo "DEFAULT ARTIFACT MISMATCH wasm=${wasm_size}B/${wasm_sha} run=${run_size}B/${run_sha}"
fi
env -u LILA_WIRE_V21 "$LILAC" build "$ROOT/demo/micro.lila" -o "$TMP/micro_default.libyte" >"$TMP/micro_default.log" 2>&1; RCB=$?
mkdir -p "$TMP/mrund"
( cd "$TMP/mrund" && timeout 10 "$RUNNER" "$TMP/micro_default.libyte" --frames 2 --record "$TMP/micro_default.lir" >"$TMP/mrund.log" 2>&1 ); RCR=$?
if [ "$RCB" -eq 0 ] && [ "$RCR" -eq 0 ] \
   && python3 - "$TMP/micro_default.libyte" <<'PY'
import struct,sys
b=open(sys.argv[1],'rb').read()
assert b[:4]==b'LIBY'
v,f=struct.unpack('<HH',b[4:8])
assert v < 21, v
assert f & 1024 == 0, f
print(f"default micro v{v} bytes={len(b)} flags=0x{f:04x}")
PY
then
  echo "DEFAULT MODE micro stays legacy v1..v20 and runs on pinned runner"
else
  def_ok=0; echo "DEFAULT MODE micro build/run failed (build=$RCB run=$RCR)"
fi
env -u LILA_WIRE_V21 LILA_EXPORT_OUT="$TMP/export_gate" bash "$ROOT/scripts/test_export.sh" --checks-only >"$TMP/export.log" 2>&1
if grep -q '^EXPORT GATE CHECKS: PASS=34 FAIL=0$' "$TMP/export.log"; then
  grep -E 'web game\.wasm is the pinned|EXPORT GATE CHECKS' "$TMP/export.log" | sed 's/^/  /'
else
  def_ok=0; echo "EXPORT FAILED: $(grep -E 'FAIL|EXPORT GATE CHECKS' "$TMP/export.log" | tail -4)"
fi
if [ "$def_ok" -eq 1 ]; then
  ok "switch off (default): pinned artifacts unchanged, legacy micro runs, test_export PASS=34 FAIL=0 (pin untouched)"
else
  bad "default-mode checks failed"
fi

# ---- goldens ----
if bash "$ROOT/scripts/freeze_goldens.sh" --check >"$TMP/freeze.log" 2>&1 \
   && grep -q 'goldens: 124 files verified, zero drift' "$TMP/freeze.log"; then
  ok "goldens: 124 files verified, zero drift"
else
  bad "golden drift: $(tail -3 "$TMP/freeze.log")"
fi

echo "E10.3c GATE SUMMARY: PASS=$PASS FAIL=$FAIL"
[ "$FAIL" -eq 0 ]
