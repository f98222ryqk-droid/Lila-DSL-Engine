#!/usr/bin/env bash
# scripts/test_f6_dd.sh — F6 dd source boundary + single-rounded fmaDD gate.
#
# Proves:
#   1. spec-generated Lane A 0xFE20..0xFE22 opcodes (DD_FMA, RET_DD,
#      RET_GET_DD), generated Rust/Zig constants, backend/bridge/header arms;
#      F5b id-74 pin and F5c ids 75..80 stay untouched;
#   2. native fmaDD oracle: 20,000 deterministic full-precision triples
#      (every 10th a crafted cancellation c = -round_dd(a*b)) against mpmath
#      at 110 digits — bit-exact canonical dd, 0 mismatches;
#   3. source fixture tests/dd/f6_oracle.lila: one dd param, two dd params,
#      dd return, wrapper pass-through, dd return used in an fmaDD chain;
#      20,000 cases x 5 paths = 100,000 printed dd lines;
#   4. VM == C AOT == LLVM AOT bit-exact state hashes and dd stdout parity,
#      and every printed path equals the mpmath oracle at dd precision;
#   5. Wasm engine size with DD_KERNELS off (default) vs on (temp build);
#   6. --sabotage: replace fmaDD with double-rounded add(mul(a,b),c), prove
#      the marker landed, run the native oracle against the sabotaged kernel,
#      show mismatches, and exit non-zero.
set -u

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT" || exit 2
ZIG="${ZIG:-$HOME/.local/zig/zig}"
LILAC="${LILAC:-$ROOT/compiler/target/release/lilac}"
OUT="${LILA_GATE_TMP:-/tmp/lila_f6dd_$$}"
SABOTAGE=0
[ "${1:-}" = "--sabotage" ] && SABOTAGE=1

rm -rf "$OUT"; mkdir -p "$OUT"

if [ "$SABOTAGE" -eq 1 ]; then
    echo "== F6 SABOTAGE: double-rounded fmaDD must fail the oracle =="
    mkdir -p "$OUT/sab"
    cp -r runtime/src "$OUT/sab/src"
    python3 - "$OUT/sab/src/ddmath.zig" <<'PY'
import sys
p = sys.argv[1]
s = open(p).read()
i = s.index("pub fn fmaDD(")
j = s.index("\n}\n", i) + 3
s = s[:i] + """pub fn fmaDD(a: DD, b: DD, c: DD) DD {
    return add(mul(a, b), c); // F6 SABOTAGE: double-rounded fmaDD
}
""" + s[j:]
open(p, "w").write(s)
PY
    if grep -q 'F6 SABOTAGE: double-rounded fmaDD' "$OUT/sab/src/ddmath.zig"; then
        echo "F6 SABOTAGE: marker landed in temp ddmath.zig (add(mul(a,b),c), double-rounded product)"
    else
        echo "F6 SABOTAGE SETUP FAIL: marker did not land"
        exit 3
    fi
    ( cd "$OUT/sab" && "$ZIG" build-lib src/f3_eval.zig -dynamic -O ReleaseFast \
        -femit-bin="$OUT/libsab.so" ) >"$OUT/sab_lib.log" 2>&1 \
        || { echo "F6 SABOTAGE SETUP FAIL: zig build-lib failed"; tail -10 "$OUT/sab_lib.log"; exit 3; }
    python3 tests/dd/f6_oracle.py --mode native --lib "$OUT/libsab.so" --inputs 20000 \
        >"$OUT/sab_oracle.log" 2>&1
    SRC=$?
    cat "$OUT/sab_oracle.log"
    MIS="$(grep -o 'mismatches=[0-9]*' "$OUT/sab_oracle.log" | head -1 | cut -d= -f2)"
    if [ "$SRC" -ne 0 ] && [ "${MIS:-0}" -gt 0 ]; then
        echo "F6 SABOTAGE PROVEN: double-rounded fmaDD breaks the oracle (mismatches=$MIS, oracle rc=$SRC); gate exits non-zero (rc=1)"
        exit 1
    fi
    echo "F6 SABOTAGE NOT CAUGHT: oracle rc=$SRC mismatches=${MIS:-?}"
    exit 3
fi

fail=0
bad() { echo "FAIL: $*"; fail=1; }
ok() { echo "   $*"; }

[ -x "$LILAC" ] || { echo "FAIL: lilac missing at $LILAC"; exit 2; }

echo "== 1. spec opcodes + generated constants + backend arms + legacy pins"
grep -q '^name  = "DD_FMA"' spec/render_spec.toml && grep -q '^code  = 0xFE20' spec/render_spec.toml \
    && ok "spec: DD_FMA in Lane A 0xFE20" || bad "spec DD_FMA/0xFE20 missing"
grep -q '^name  = "RET_DD"' spec/render_spec.toml && grep -q '^code  = 0xFE21' spec/render_spec.toml \
    && ok "spec: RET_DD in Lane A 0xFE21" || bad "spec RET_DD/0xFE21 missing"
grep -q '^name  = "RET_GET_DD"' spec/render_spec.toml && grep -q '^code  = 0xFE22' spec/render_spec.toml \
    && ok "spec: RET_GET_DD in Lane A 0xFE22" || bad "spec RET_GET_DD/0xFE22 missing"
for f in compiler/src/gen_opcodes.rs runtime/src/gen_spec_registry.zig; do
    grep -q 'OP_DD_FMA.*0xFE20\|DD_FMA.*0xFE20' "$f" || bad "$f missing DD_FMA 0xFE20"
    grep -q 'OP_RET_DD.*0xFE21\|RET_DD.*0xFE21' "$f" || bad "$f missing RET_DD 0xFE21"
    grep -q 'OP_RET_GET_DD.*0xFE22\|RET_GET_DD.*0xFE22' "$f" || bad "$f missing RET_GET_DD 0xFE22"
done
grep -q 'pub const OP_DD_FMA: u16 = 0xFE20;' runtime/src/core.zig \
    && grep -q 'OP_RET_DD => "RET_DD"' runtime/src/core.zig \
    && grep -q 'OP_RET_GET_DD => "RET_GET_DD"' runtime/src/core.zig \
    && ok "runtime core constants + opName for DD_FMA/RET_DD/RET_GET_DD" \
    || bad "runtime core opcode constants/opName missing"
grep -q 'pub const Q32_MAX_SUB: i32 = 74;' compiler/src/gen_opcodes.rs \
    && grep -q 'pub const Q32_MAX_SUB: i32 = 74;' runtime/src/gen_spec_registry.zig \
    && grep -q 'pub const CONV_Q32_FROM_I64: i32 = 75;' compiler/src/gen_opcodes.rs \
    && grep -q 'pub const CONV_MAX_SUB: i32 = 80;' compiler/src/gen_opcodes.rs \
    && grep -q 'pub const CONV_Q32_FROM_I64: i32 = 75;' runtime/src/gen_spec_registry.zig \
    && grep -q 'pub const CONV_MAX_SUB: i32 = 80;' runtime/src/gen_spec_registry.zig \
    && ok "legacy pins intact: F5b id-74 (Q32_MAX_SUB=74), F5c ids 75..80 (CONV_MAX_SUB=80)" \
    || bad "legacy F5b/F5c sub-opcode pins moved"
grep -q 'c.OP_DD_FMA' runtime/src/vm.zig && grep -q 'c.OP_RET_DD' runtime/src/vm.zig \
    && grep -q 'c.OP_RET_GET_DD' runtime/src/vm.zig \
    && grep -q 'ret_dd_lo' runtime/src/vm.zig \
    && ok "vm.zig dispatch arms + state-tail dd return low register" \
    || bad "vm.zig F6 arms missing"
grep -q 'lila_dd_fma' runtime/src/lila_aot_bridge.zig && grep -q 'lila_ret_dd_lo_set' runtime/src/lila_aot_bridge.zig \
    && grep -q 'lila_ret_dd_lo_get' runtime/src/lila_aot_bridge.zig \
    && grep -q 'lila_dd_fma' runtime/src/lila_aot_runtime.h \
    && grep -q 'lila_ret_dd_lo_set' runtime/src/lila_aot_runtime.h \
    && grep -q 'lila_ret_dd_lo_get' runtime/src/lila_aot_runtime.h \
    && ok "bridge exports + C prototypes for lila_dd_fma / lila_ret_dd_lo_{set,get}" \
    || bad "bridge/header F6 leaves missing"
grep -q 'OP_DD_FMA' compiler/src/opt/cbackend.rs && grep -q 'lila_dd_fma' compiler/src/opt/cbackend.rs \
    && grep -q 'OP_RET_DD' compiler/src/opt/cbackend.rs && grep -q 'OP_RET_GET_DD' compiler/src/opt/cbackend.rs \
    && grep -q 'OP_DD_FMA' compiler/src/opt/llvm_backend.rs && grep -q 'lila_dd_fma' compiler/src/opt/llvm_backend.rs \
    && grep -q 'OP_RET_DD' compiler/src/opt/llvm_backend.rs && grep -q 'OP_RET_GET_DD' compiler/src/opt/llvm_backend.rs \
    && ok "C AOT and LLVM AOT arms for DD_FMA / RET_DD / RET_GET_DD" \
    || bad "AOT backend F6 arms missing"
grep -q '"dd" => Ok(Ty::DD)' compiler/src/parser.rs && grep -q 'Ty::DD => VT::DD' compiler/src/checker/mod.rs \
    && grep -q '"fmaDD" =>' compiler/src/checker/expr.rs && grep -q '"fmaDD" =>' compiler/src/codegen.rs \
    && ok "source surface: dd param type, dd return inference, fmaDD checker/codegen" \
    || bad "source surface F6 wiring missing"

echo "== 2. native fmaDD oracle: 20,000 mpmath 110-digit cases"
( cd runtime && "$ZIG" build-lib src/f3_eval.zig -dynamic -O ReleaseFast \
    -femit-bin="$OUT/libf3eval.so" ) >"$OUT/libf3eval.log" 2>&1 \
    || { bad "f3_eval native build failed"; tail -8 "$OUT/libf3eval.log"; }
if [ -s "$OUT/libf3eval.so" ]; then
    python3 tests/dd/f6_oracle.py --mode native --lib "$OUT/libf3eval.so" --inputs 20000 \
        >"$OUT/native_oracle.log" 2>&1
    NRC=$?
    sed 's/^/   /' "$OUT/native_oracle.log"
    if [ "$NRC" -eq 0 ] && grep -q 'F6_FMA_ORACLE_OK' "$OUT/native_oracle.log" \
        && grep -q 'inputs=20000 mismatches=0 noncanonical=0' "$OUT/native_oracle.log"; then
        ok "native fmaDD: 20,000 cases bit-exact vs mpmath 110 digits (0 mismatches, 0 noncanonical)"
    else
        bad "native fmaDD oracle failed (rc=$NRC)"
    fi
else
    bad "missing libf3eval.so"
fi

echo "== 3. temp dd-enabled runtime + source fixtures (probe + 20k oracle)"
mkdir -p "$OUT/rt_dd"
cp -r runtime/src "$OUT/rt_dd/src"
sed -i 's/pub const DD_KERNELS: bool = false;/pub const DD_KERNELS: bool = true;/' "$OUT/rt_dd/src/engine_config.zig"
if grep -q 'pub const DD_KERNELS: bool = true;' "$OUT/rt_dd/src/engine_config.zig"; then
    ok "temp runtime copy: DD_KERNELS=true landed"
else
    bad "could not flip DD_KERNELS on in temp runtime copy"
fi
( cd "$OUT/rt_dd" && "$ZIG" build-exe src/runner.zig -O ReleaseSafe -lc \
    --cache-dir "$OUT/zc_dd" -femit-bin="$OUT/runner_dd" ) >"$OUT/runner_dd.log" 2>&1 \
    || { bad "cannot build dd-enabled VM runner"; tail -10 "$OUT/runner_dd.log"; }

if [ -x "$OUT/runner_dd" ]; then
    "$LILAC" build tests/dd/f6_probe.lila -o "$OUT/f6_probe.libyte" >"$OUT/probe_build.log" 2>&1 \
        || { bad "f6_probe.lila build failed"; tail -8 "$OUT/probe_build.log"; }
    "$LILAC" build tests/dd/f6_oracle.lila -o "$OUT/f6_oracle.libyte" >"$OUT/oracle_build.log" 2>&1 \
        || { bad "f6_oracle.lila build failed"; tail -8 "$OUT/oracle_build.log"; }
    if [ -s "$OUT/f6_probe.libyte" ] && [ -s "$OUT/f6_oracle.libyte" ]; then
        "$OUT/runner_dd" "$OUT/f6_probe.libyte" --frames 1 >"$OUT/probe_vm.log" 2>&1
        PRC=$?
        PDD="$(grep -c '^dd ' "$OUT/probe_vm.log")"
        if [ "$PRC" -eq 0 ] && [ "$PDD" -eq 5 ] && ! grep -q '^dd NaN' "$OUT/probe_vm.log"; then
            ok "probe source fixture: 5 dd results, one/two/wrap/fma/chain paths run on VM"
        else
            bad "f6_probe VM run failed (rc=$PRC dd_lines=$PDD)"
            tail -6 "$OUT/probe_vm.log"
        fi
        "$OUT/runner_dd" "$OUT/f6_oracle.libyte" --frames 1 >"$OUT/vm_oracle.log" 2>&1
        VRC=$?
        VDD="$(grep -c '^dd ' "$OUT/vm_oracle.log")"
        if [ "$VRC" -eq 0 ] && [ "$VDD" -eq 100000 ]; then
            ok "oracle fixture VM: 20,000 cases x 5 dd paths = 100,000 printed dd lines"
        else
            bad "oracle fixture VM run failed (rc=$VRC dd_lines=$VDD)"
            tail -6 "$OUT/vm_oracle.log"
        fi
    fi
fi

echo "== 4. differential: VM == C AOT == LLVM AOT + source paths vs oracle"
if [ -s "$OUT/f6_oracle.libyte" ] && [ -x "$OUT/runner_dd" ]; then
    TMPDIR="$OUT/diff" LILA_RUNTIME_SRC="$OUT/rt_dd/src" ZIG="$ZIG" \
        bash scripts/run_diff.sh tests/dd/f6_oracle.lila 1 >"$OUT/aot.log" 2>&1
    DRC=$?
    if [ "$DRC" -eq 0 ] && grep -q 'C:OK LLVM:OK' "$OUT/aot.log" \
        && grep -q 'PASS 1  FAIL 0' "$OUT/aot.log"; then
        ok "run_diff C AOT + LLVM AOT: state hashes bit-identical on every frame (C:OK LLVM:OK PASS 1 FAIL 0)"
    else
        bad "run_diff failed (rc=$DRC)"
        tail -15 "$OUT/aot.log"
    fi
    python3 tests/dd/f6_oracle.py --mode paths --lib "$OUT/libf3eval.so" \
        --vm-out "$OUT/vm_oracle.log" \
        --c-log "$OUT/diff/aotdiff/f6_oracle.c/run.log" \
        --ll-log "$OUT/diff/aotdiff/f6_oracle.ll/run.log" \
        --inputs 20000 >"$OUT/paths_oracle.log" 2>&1
    PRC=$?
    sed 's/^/   /' "$OUT/paths_oracle.log"
    if [ "$PRC" -eq 0 ] && grep -q 'F6_PATHS_ORACLE_OK' "$OUT/paths_oracle.log" \
        && grep -q 'vm_mismatches=0 c_aot_mismatches=0 llvm_aot_mismatches=0' "$OUT/paths_oracle.log"; then
        ok "source paths: 100,000 dd lines x (VM, C interp+AOT, LLVM interp+AOT) match mpmath oracle (one/two/wrap/fma/chain = 0 mismatches)"
    else
        bad "source path oracle/differential failed (rc=$PRC)"
    fi
else
    bad "missing f6_oracle cart or dd runner for differential"
fi

echo "== 5. Wasm engine size: DD_KERNELS off (default) vs on (temp build)"
( cd runtime && "$ZIG" build-exe src/wasm.zig -target wasm32-freestanding -mcpu=generic+simd128 \
    -fno-entry -rdynamic -O ReleaseSmall -femit-bin="$OUT/wasm_off.wasm" ) >"$OUT/wasm_off.log" 2>&1 \
    || { bad "Wasm engine build (DD off) failed"; tail -6 "$OUT/wasm_off.log"; }
( cd "$OUT/rt_dd" && "$ZIG" build-exe src/wasm.zig -target wasm32-freestanding -mcpu=generic+simd128 \
    -fno-entry -rdynamic -O ReleaseSmall -femit-bin="$OUT/wasm_on.wasm" ) >"$OUT/wasm_on.log" 2>&1 \
    || { bad "Wasm engine build (DD on) failed"; tail -6 "$OUT/wasm_on.log"; }
if [ -s "$OUT/wasm_off.wasm" ] && [ -s "$OUT/wasm_on.wasm" ]; then
    OFF_SZ="$(stat -c %s "$OUT/wasm_off.wasm")"
    ON_SZ="$(stat -c %s "$OUT/wasm_on.wasm")"
    echo "   wasm.zig: DD_KERNELS off (default) = $OFF_SZ B, on (dd-enabled) = $ON_SZ B, delta = $((ON_SZ - OFF_SZ)) B"
    [ "$ON_SZ" -gt "$OFF_SZ" ] && ok "dd off/on Wasm sizes differ (non-dd build links less)" \
        || bad "DD_KERNELS on/off Wasm size delta not positive"
else
    bad "missing Wasm engine output (dd off/on)"
fi

if [ "$fail" -eq 0 ]; then
    echo "F6_DD_GATE_OK"
    exit 0
fi
echo "F6_DD_GATE_FAIL"
exit 1
