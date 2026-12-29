#!/usr/bin/env bash
# scripts/test_f6b_i64fixed.sh — F6b direct i64(Q24.8 fixed) gate.
#
# Proves:
#   1. spec-generated Lane A opcode I64_FROM_FIXED 0xFE23, generated Rust/Zig
#      constants, checker/codegen and VM/C AOT/LLVM AOT bridge arms; F6
#      0xFE20..0xFE22 and F5b/F5c ids 64..80 stay untouched;
#   2. i64(1.5) (a Q24.8 literal) still fails to compile with the v54 message
#      "i64() needs int/u64/f64", while i64(fixed_value) compiles;
#   3. source fixtures tests/fixed/f6b_oracle.lila (14 corners + 100,000
#      deterministic cases): direct i64(fx) checked against a plain arithmetic
#      shift raw >> 8, Q32.32 q32_to_i64(raw) checked against a plain magnitude
#      shift with sign restored (truncation toward zero, the pinned F5c id-76
#      contract), and i64(int(fx)) checked equal to i64(fx) on every case;
#      VM == C interp+AOT == LLVM interp+AOT, 0 mismatches on every path;
#   4. Wasm: fresh wasm.zig build runs the same oracle cart via Node and its
#      ABI state hash equals the native VM hash; Wasm size delta with vs
#      without the new opcode dispatch arm;
#   5. --sabotage: break the Q24.8 shift on purpose (>> 8 -> >> 7), prove the
#      marker landed, build a temp runner, show the probe oracle mismatches,
#      and exit non-zero.
set -u

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT" || exit 2
ZIG="${ZIG:-$HOME/.local/zig/zig}"
LILAC="${LILAC:-$ROOT/compiler/target/release/lilac}"
OUT="${LILA_GATE_TMP:-/tmp/lila_f6b_$$}"
SABOTAGE=0
[ "${1:-}" = "--sabotage" ] && SABOTAGE=1

rm -rf "$OUT"; mkdir -p "$OUT"

if [ "$SABOTAGE" -eq 1 ]; then
    echo "== F6b SABOTAGE: break the Q24.8 shift (raw >> 8 -> raw >> 7) =="
    mkdir -p "$OUT/sab"
    cp -r runtime/src "$OUT/sab/src"
    sed -i 's/pub const DD_KERNELS: bool = false;/pub const DD_KERNELS: bool = true;/' "$OUT/sab/src/engine_config.zig"
    python3 - "$OUT/sab/src/core.zig" <<'PY'
import sys
p = sys.argv[1]
s = open(p).read()
old = "pub fn i64FromFixed(v: i32) u64 {\n    return @bitCast(@as(i64, v) >> 8);\n}"
new = "pub fn i64FromFixed(v: i32) u64 {\n    return @bitCast(@as(i64, v) >> 7); // F6B SABOTAGE: wrong shift (>> 7, not >> 8)\n}"
assert old in s, "i64FromFixed kernel not found"
open(p, "w").write(s.replace(old, new, 1))
PY
    if grep -q 'F6B SABOTAGE: wrong shift' "$OUT/sab/src/core.zig"; then
        echo "F6B SABOTAGE: marker landed in temp core.zig (i64FromFixed returns raw >> 7)"
    else
        echo "F6B SABOTAGE SETUP FAIL: marker did not land"
        exit 3
    fi
    ( cd "$OUT/sab" && "$ZIG" build-exe src/runner.zig -O ReleaseSafe -lc \
        --cache-dir "$OUT/zc_sab" -femit-bin="$OUT/runner_sab" ) >"$OUT/sab_runner.log" 2>&1 \
        || { echo "F6B SABOTAGE SETUP FAIL: runner build failed"; tail -10 "$OUT/sab_runner.log"; exit 3; }
    "$LILAC" build tests/fixed/f6b_probe.lila -o "$OUT/probe_sab.libyte" >"$OUT/sab_probe_build.log" 2>&1 \
        || { echo "F6B SABOTAGE SETUP FAIL: probe build failed"; tail -8 "$OUT/sab_probe_build.log"; exit 3; }
    "$OUT/runner_sab" "$OUT/probe_sab.libyte" --noauto --no-audio --frames 1 \
        >"$OUT/probe_sab.log" 2>&1
    SRC=$?
    python3 tests/fixed/f6b_oracle.py probe --log "$OUT/probe_sab.log" >"$OUT/sab_probe.log" 2>&1
    PRC=$?
    cat "$OUT/sab_probe.log"
    MIS="$(grep -o 'mismatches=[0-9]*' "$OUT/sab_probe.log" | tail -1 | cut -d= -f2)"
    if [ "$PRC" -ne 0 ] && [ "${MIS:-0}" -gt 0 ]; then
        echo "F6B SABOTAGE PROVEN: wrong shift breaks the probe (mismatches=$MIS, probe rc=$PRC, runner rc=$SRC); gate exits non-zero (rc=1)"
        exit 1
    fi
    echo "F6B SABOTAGE NOT CAUGHT: probe rc=$PRC mismatches=${MIS:-?}"
    exit 3
fi

fail=0
ok() { echo "  ok   $1"; }
bad() { echo "  FAIL $1"; fail=$((fail + 1)); }

echo "== 1. spec/generated/compiler/runtime pins"
grep -q 'name  = "I64_FROM_FIXED"' spec/render_spec.toml \
    && grep -q 'code  = 0xFE23' spec/render_spec.toml \
    && ok "spec: I64_FROM_FIXED declared in Lane A window at 0xFE23" \
    || bad "spec missing I64_FROM_FIXED 0xFE23"
grep -q 'pub const OP_I64_FROM_FIXED: u16 = 0xFE23;' compiler/src/gen_opcodes.rs \
    && grep -q 'OP_I64_FROM_FIXED => "I64_FROM_FIXED"' compiler/src/gen_opcodes.rs \
    && ok "generated Rust: OP_I64_FROM_FIXED = 0xFE23" \
    || bad "generated Rust opcode missing (run cargo build)"
grep -q 'name = "I64_FROM_FIXED", .code = 65059' runtime/src/gen_spec_registry.zig \
    && ok "generated Zig spec registry: I64_FROM_FIXED = 65059" \
    || bad "generated Zig spec registry entry missing"
grep -q 'pub const OP_I64_FROM_FIXED: u16 = 0xFE23;' runtime/src/core.zig \
    && grep -q 'OP_I64_FROM_FIXED => "I64_FROM_FIXED"' runtime/src/core.zig \
    && grep -q 'pub fn i64FromFixed(v: i32) u64' runtime/src/core.zig \
    && ok "runtime core.zig: const, opName, i64FromFixed kernel" \
    || bad "runtime core.zig pins missing"
grep -q 'c.OP_I64_FROM_FIXED =>' runtime/src/vm.zig \
    && grep -q 'export fn lila_i64_from_fixed(v: i32) u64' runtime/src/lila_aot_bridge.zig \
    && grep -q 'uint64_t lila_i64_from_fixed(int32_t v);' runtime/src/lila_aot_runtime.h \
    && ok "VM dispatch + AOT bridge export + runtime header prototype" \
    || bad "VM/bridge/header arm missing"
grep -q 'VT::Fixed if !matches!(args\[0\], Expr::FixLit(_)) => Ok(VT::I64)' compiler/src/checker/expr.rs \
    && grep -q 'i64() needs int/u64/f64/dd, got {:?}' compiler/src/checker/expr.rs \
    && ok "checker: fixed value accepted, fixed literal i64(1.5) still rejected" \
    || bad "checker i64 arm missing"
grep -q 'VT::Fixed => self.instrs.push(Instr::new(OP_I64_FROM_FIXED))' compiler/src/codegen.rs \
    && ok "codegen: VT::Fixed -> OP_I64_FROM_FIXED" \
    || bad "codegen i64 fixed arm missing"
grep -q 'OP_I64_FROM_FIXED => i64_snip' compiler/src/opt/cbackend.rs \
    && grep -q 'OP_I64_FROM_FIXED => (1, 1)' compiler/src/opt/cbackend.rs \
    && grep -q 'lila_i64_from_fixed((int32_t)({}))' compiler/src/opt/cbackend.rs \
    && grep -q 'OP_I64_FROM_FIXED => format!("{{ {d} uint64_t r=lila_i64_from_fixed' compiler/src/opt/cbackend.rs \
    && ok "C AOT backend: old_stmt, vreg scan, vreg emit, snippet" \
    || bad "C AOT backend arm missing"
grep -q 'OP_I64_FROM_FIXED => {' compiler/src/opt/llvm_backend.rs \
    && grep -q 'declare i64 @lila_i64_from_fixed(i32)' compiler/src/opt/llvm_backend.rs \
    && ok "LLVM AOT backend: lowering + runtime declaration" \
    || bad "LLVM AOT backend arm missing"
# Legacy ids untouched: F5b 64..74, F5c 75..80, F6 0xFE20..0xFE22.
grep -q 'pub const Q32_MAX_SUB: i32 = 74;' compiler/src/gen_opcodes.rs \
    && grep -q 'pub const CONV_Q32_FROM_I64: i32 = 75;' compiler/src/gen_opcodes.rs \
    && grep -q 'pub const CONV_MAX_SUB: i32 = 80;' compiler/src/gen_opcodes.rs \
    && grep -q 'pub const OP_DD_FMA: u16 = 0xFE20;' compiler/src/gen_opcodes.rs \
    && grep -q 'pub const OP_RET_DD: u16 = 0xFE21;' compiler/src/gen_opcodes.rs \
    && grep -q 'pub const OP_RET_GET_DD: u16 = 0xFE22;' compiler/src/gen_opcodes.rs \
    && ok "ids 64..80 and F6 0xFE20..0xFE22 unchanged" \
    || bad "legacy id pin changed"

echo "== 2. temp dd-enabled runtime copy + fresh native runner + fixtures"
mkdir -p "$OUT/rt_f6b"
cp -r runtime/src "$OUT/rt_f6b/src"
sed -i 's/pub const DD_KERNELS: bool = false;/pub const DD_KERNELS: bool = true;/' "$OUT/rt_f6b/src/engine_config.zig"
if grep -q 'pub const DD_KERNELS: bool = true;' "$OUT/rt_f6b/src/engine_config.zig"; then
    ok "temp runtime copy: DD_KERNELS=true landed (dd print path)"
else
    bad "could not flip DD_KERNELS in temp runtime copy"
fi
( cd "$OUT/rt_f6b" && "$ZIG" build-exe src/runner.zig -O ReleaseSafe -lc \
    --cache-dir "$OUT/zc_f6b" -femit-bin="$OUT/runner_f6b" ) >"$OUT/runner_f6b.log" 2>&1 \
    || { bad "cannot build fresh VM runner"; tail -10 "$OUT/runner_f6b.log"; }
"$LILAC" build tests/fixed/f6b_probe.lila -o "$OUT/f6b_probe.libyte" >"$OUT/probe_build.log" 2>&1 \
    || { bad "f6b_probe.lila build failed"; tail -8 "$OUT/probe_build.log"; }
if [ -s "$OUT/f6b_probe.libyte" ]; then
    ok "built tests/fixed/f6b_probe.lila"
fi
"$LILAC" build tests/fixed/f6b_oracle.lila -o "$OUT/f6b_oracle.libyte" >"$OUT/oracle_build.log" 2>&1 \
    || { bad "f6b_oracle.lila build failed"; tail -8 "$OUT/oracle_build.log"; }
if [ -s "$OUT/f6b_oracle.libyte" ]; then
    ok "built tests/fixed/f6b_oracle.lila (100,000-case loop)"
fi

echo "== 3. negative: i64(1.5) still fails to compile"
"$LILAC" build tests/fixed/f6b_reject.lila -o "$OUT/f6b_reject.libyte" >"$OUT/reject.log" 2>&1
RRC=$?
if [ "$RRC" -ne 0 ] && grep -q 'i64() needs int/u64/f64' "$OUT/reject.log" \
    && [ ! -e "$OUT/f6b_reject.libyte" ]; then
    ok "i64(1.5) rejected (rc=$RRC, message 'i64() needs int/u64/f64', no cart produced)"
else
    bad "i64(1.5) rejection broken (rc=$RRC)"
    tail -5 "$OUT/reject.log"
fi

echo "== 4. VM probe + old path + 100k oracle (raw >> 8 and Q32.32 shift)"
if [ -x "$OUT/runner_f6b" ] && [ -s "$OUT/f6b_probe.libyte" ]; then
    "$OUT/runner_f6b" "$OUT/f6b_probe.libyte" --noauto --no-audio --frames 1 \
        >"$OUT/probe_vm.log" 2>&1
    PRC=$?
    python3 tests/fixed/f6b_oracle.py probe --log "$OUT/probe_vm.log" \
        >"$OUT/probe_check.log" 2>&1
    CRC=$?
    sed 's/^/   /' "$OUT/probe_check.log"
    if [ "$PRC" -eq 0 ] && [ "$CRC" -eq 0 ] && grep -q 'F6B_PROBE_OK' "$OUT/probe_check.log"; then
        ok "VM probe: 14 corners match plain shift + q32_to_i64, old i64(int(fx)) equal on all corners"
    else
        bad "VM probe failed (runner rc=$PRC, oracle rc=$CRC)"
    fi
fi

if [ -x "$OUT/runner_f6b" ] && [ -s "$OUT/f6b_oracle.libyte" ]; then
    "$OUT/runner_f6b" "$OUT/f6b_oracle.libyte" --noauto --no-audio --frames 1 \
        >"$OUT/vm_oracle.log" 2>&1
    VRC=$?
    if [ "$VRC" -eq 0 ]; then
        ok "VM ran f6b_oracle.lila (rc=0, $(grep -c '^dd ' "$OUT/vm_oracle.log") dd lines)"
    else
        bad "VM oracle run failed (rc=$VRC)"
    fi
fi

echo "== 5. differential: C AOT + LLVM AOT via run_diff + oracle paths"
TMPDIR="$OUT/diff" LILA_RUNTIME_SRC="$OUT/rt_f6b/src" ZIG="$ZIG" \
    bash scripts/run_diff.sh tests/fixed/f6b_oracle.lila 1 >"$OUT/aot.log" 2>&1
DRC=$?
if [ "$DRC" -eq 0 ] && grep -q 'C:OK LLVM:OK' "$OUT/aot.log" \
    && grep -q 'PASS 1  FAIL 0' "$OUT/aot.log"; then
    ok "run_diff C AOT + LLVM AOT: state hashes bit-identical on every frame (C:OK LLVM:OK PASS 1 FAIL 0)"
else
    bad "run_diff failed (rc=$DRC)"
    tail -15 "$OUT/aot.log"
fi
python3 tests/fixed/f6b_oracle.py paths --vm "$OUT/vm_oracle.log" \
    --c-log "$OUT/diff/aotdiff/f6b_oracle.c/run.log" \
    --ll-log "$OUT/diff/aotdiff/f6b_oracle.ll/run.log" \
    --inputs 100000 >"$OUT/paths_oracle.log" 2>&1
ORC=$?
sed 's/^/   /' "$OUT/paths_oracle.log"
if [ "$ORC" -eq 0 ] && grep -q 'F6B_ORACLE_OK' "$OUT/paths_oracle.log" \
    && grep -q 'vm: lines=100014 want=100014 mismatches=0' "$OUT/paths_oracle.log" \
    && grep -q 'c_interp: lines=100014 want=100014 mismatches=0' "$OUT/paths_oracle.log" \
    && grep -q 'c_aot: lines=100014 want=100014 mismatches=0' "$OUT/paths_oracle.log" \
    && grep -q 'llvm_interp: lines=100014 want=100014 mismatches=0' "$OUT/paths_oracle.log" \
    && grep -q 'llvm_aot: lines=100014 want=100014 mismatches=0' "$OUT/paths_oracle.log" \
    && grep -q 'mismatches=0$' "$OUT/paths_oracle.log"; then
    ok "oracle: 100,000 raw Q24.8 + 100,000 raw Q32.32 (+14 corners) x (VM, C interp+AOT, LLVM interp+AOT): 0 mismatches; old i64(int) count 0"
else
    bad "oracle/differential paths failed (rc=$ORC)"
fi

echo "== 6. Wasm: fresh build runs oracle cart, ABI hash == VM, size delta"
( cd "$OUT/rt_f6b" && "$ZIG" build-exe src/wasm.zig -target wasm32-freestanding -mcpu=generic+simd128 \
    -fno-entry -rdynamic -O ReleaseSmall -femit-bin="$OUT/wasm_f6b.wasm" ) >"$OUT/wasm_f6b.log" 2>&1 \
    || { bad "Wasm engine build (F6b) failed"; tail -6 "$OUT/wasm_f6b.log"; }
mkdir -p "$OUT/rt_nof6b"
cp -r "$OUT/rt_f6b/src" "$OUT/rt_nof6b/src"
python3 - "$OUT/rt_nof6b/src/vm.zig" <<'PY'
import sys
p = sys.argv[1]
s = open(p).read()
old = "        // F6b: direct i64(Q24.8 fixed): sign-extend raw cell, arithmetic >> 8.\n        c.OP_I64_FROM_FIXED => { const xv = pop(); push64(c.i64FromFixed(xv)); },\n"
assert old in s, "F6b VM dispatch arm not found"
open(p, "w").write(s.replace(old, "", 1))
PY
if grep -q 'OP_I64_FROM_FIXED' "$OUT/rt_nof6b/src/vm.zig"; then
    bad "nof6b Wasm copy still has the F6b VM dispatch arm"
else
    ok "nof6b Wasm copy: F6b dispatch arm removed (dead kernel dropped)"
fi
( cd "$OUT/rt_nof6b" && "$ZIG" build-exe src/wasm.zig -target wasm32-freestanding -mcpu=generic+simd128 \
    -fno-entry -rdynamic -O ReleaseSmall -femit-bin="$OUT/wasm_nof6b.wasm" ) >"$OUT/wasm_nof6b.log" 2>&1 \
    || { bad "Wasm engine build (no F6b) failed"; tail -6 "$OUT/wasm_nof6b.log"; }
if [ -s "$OUT/wasm_f6b.wasm" ] && [ -s "$OUT/wasm_nof6b.wasm" ]; then
    WON="$(stat -c %s "$OUT/wasm_f6b.wasm")"
    WOFF="$(stat -c %s "$OUT/wasm_nof6b.wasm")"
    echo "   wasm.zig: with F6b dispatch arm = $WON B, without = $WOFF B, delta = $((WON - WOFF)) B"
    ok "Wasm size measured (delta $((WON - WOFF)) B)"
fi
if [ -s "$OUT/wasm_f6b.wasm" ] && [ -s "$OUT/f6b_oracle.libyte" ] && [ -x "$OUT/runner_f6b" ]; then
    "$OUT/runner_f6b" "$OUT/f6b_oracle.libyte" --noauto --no-audio --frames 1 --state-hash-abi \
        >"$OUT/vm_hash.log" 2>&1
    VM_HASH="$(grep -o 'state hash (abi): 0x[0-9A-Fa-f]*' "$OUT/vm_hash.log" | tail -1 | awk '{print $4}')"
    LILA_WASM="$OUT/wasm_f6b.wasm" node scripts/wasm_diff.mjs "$OUT/f6b_oracle.libyte" 1 1 \
        >"$OUT/wasm_run.log" 2>&1
    NRC=$?
    WASM_HASH="$(grep '^END ' "$OUT/wasm_run.log" | tail -1 | grep -o 'hash=0x[0-9A-Fa-f]*' | cut -d= -f2)"
    echo "   VM state hash = ${VM_HASH:-?}; Wasm state hash = ${WASM_HASH:-?}"
    if [ "$NRC" -eq 0 ] && [ -n "$VM_HASH" ] && [ -n "$WASM_HASH" ] \
        && [ "$(echo "$VM_HASH" | tr 'A-F' 'a-f')" = "$(echo "$WASM_HASH" | tr 'A-F' 'a-f')" ]; then
        ok "Wasm executed the 100k-conversion oracle cart; ABI state hash equals native VM"
    else
        bad "Wasm hash parity failed (node rc=$NRC)"
        tail -8 "$OUT/wasm_run.log"
    fi
fi

if [ "$fail" -eq 0 ]; then
    echo "F6B_I64FIXED_GATE_OK"
    exit 0
fi
echo "F6B_I64FIXED_GATE_FAIL ($fail failed)"
exit 1
