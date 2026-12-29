#!/usr/bin/env bash
# scripts/test_F6c_dd_fixed.sh — F6c direct dd <-> Q32.32 gate.
#
# Proves:
#   1. spec-generated Lane A opcodes DD_FROM_Q32 0xFE24 and Q32_FROM_DD
#      0xFE25, generated Rust/Zig constants, checker/codegen and VM/C AOT/
#      LLVM AOT bridge arms; F6 0xFE20..0xFE23 and F5b/F5c ids 64..80 stay
#      untouched;
#   2. Q32.32 -> dd is exact bit-for-bit over a full sign/range sweep
#      (native oracle: dense low range, power-of-two offsets, 32-bit half
#      patterns, 100k full-range LCG inputs; exact Fraction expected bits);
#      dd -> Q32.32 is single-step truncation toward zero from hi+lo over
#      raw/quarter-LSB cases, boundaries, and NaN/Inf rejects; the oracle
#      requires lo-matters cases > 0 (proving the low term is not ignored);
#   3. compile-time rejection of out-of-range dd literals (>= 2^31 and
#      < -2^31) with a clear diagnostic, and runtime rejection of a
#      non-literal out-of-range dd with the clear runtime message;
#   4. source fixtures tests/dd/f6c_probe.lila (12 corners) and
#      tests/dd/f6c_oracle.lila (20,000 cases x 3 lines): VM == C interp+AOT
#      == LLVM interp+AOT exact printed dd strings and state hashes; probe
#      corners match the exact oracle;
#   5. Wasm: fresh build runs the 20k-conversion oracle cart via Node and its
#      ABI state hash equals the native VM; Wasm size with vs without the
#      F6c dispatch arms;
#   6. --sabotage: drop the lo term in dd -> Q32.32 (ls = 0), prove the
#      marker landed, build a temp native f3_eval library, show the oracle
#      mismatch count, and exit non-zero.
set -u

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT" || exit 2
ZIG="${ZIG:-$HOME/.local/zig/zig}"
LILAC="${LILAC:-$ROOT/compiler/target/release/lilac}"
OUT="${LILA_GATE_TMP:-/tmp/lila_f6c_$$}"
SABOTAGE=0
[ "${1:-}" = "--sabotage" ] && SABOTAGE=1

rm -rf "$OUT"; mkdir -p "$OUT"

if [ "$SABOTAGE" -eq 1 ]; then
    echo "== F6c SABOTAGE: dropping the lo term in dd -> Q32.32 must fail the oracle =="
    mkdir -p "$OUT/sab"
    cp -r runtime/src "$OUT/sab/src"
    python3 - "$OUT/sab/src/ddmath.zig" <<'PY'
import sys
p = sys.argv[1]
s = open(p).read()
old = """    const hs = x.hi * 4294967296.0;
    const ls = x.lo * 4294967296.0;
    // Split each scaled component"""
new = """    const hs = x.hi * 4294967296.0;
    const ls: f64 = 0.0; // F6C SABOTAGE: drop the lo term in dd->Q32.32 truncation
    // Split each scaled component"""
assert old in s, "toQ32 lo-scaling lines not found"
open(p, "w").write(s.replace(old, new, 1))
PY
    if grep -q 'F6C SABOTAGE: drop the lo term' "$OUT/sab/src/ddmath.zig"; then
        echo "F6C SABOTAGE: marker landed in temp ddmath.zig (toQ32 ignores x.lo)"
    else
        echo "F6C SABOTAGE SETUP FAIL: marker did not land"
        exit 3
    fi
    ( cd "$OUT/sab" && "$ZIG" build-lib src/f3_eval.zig -dynamic -O ReleaseFast \
        -femit-bin="$OUT/libsab.so" ) >"$OUT/sab_lib.log" 2>&1 \
        || { echo "F6C SABOTAGE SETUP FAIL: zig build-lib failed"; tail -10 "$OUT/sab_lib.log"; exit 3; }
    python3 tests/dd/f6c_oracle.py native --lib "$OUT/libsab.so" --inputs 20000 \
        >"$OUT/sab_oracle.log" 2>&1
    SRC=$?
    cat "$OUT/sab_oracle.log"
    MIS="$(grep -o 'mismatches=[0-9]*' "$OUT/sab_oracle.log" | tail -1 | cut -d= -f2)"
    if [ "$SRC" -ne 0 ] && [ "${MIS:-0}" -gt 0 ]; then
        echo "F6C SABOTAGE PROVEN: dropped lo term breaks the oracle (mismatches=$MIS, oracle rc=$SRC); gate exits non-zero (rc=1)"
        exit 1
    fi
    echo "F6C SABOTAGE NOT CAUGHT: oracle rc=$SRC mismatches=${MIS:-?}"
    exit 3
fi

fail=0
ok() { echo "  ok   $1"; }
bad() { echo "  FAIL $1"; fail=$((fail + 1)); }

[ -x "$LILAC" ] || { echo "FAIL: lilac missing at $LILAC"; exit 2; }

echo "== 1. spec/generated/compiler/runtime pins"
grep -q 'name  = "DD_FROM_Q32"' spec/render_spec.toml \
    && grep -q 'name  = "Q32_FROM_DD"' spec/render_spec.toml \
    && grep -A3 'name  = "DD_FROM_Q32"' spec/render_spec.toml | grep -q 'code  = 0xFE24' \
    && grep -A3 'name  = "Q32_FROM_DD"' spec/render_spec.toml | grep -q 'code  = 0xFE25' \
    && ok "spec: DD_FROM_Q32 0xFE24 and Q32_FROM_DD 0xFE25 in Lane A window" \
    || bad "spec F6c opcodes missing"
grep -q 'pub const OP_DD_FROM_Q32: u16 = 0xFE24;' compiler/src/gen_opcodes.rs \
    && grep -q 'pub const OP_Q32_FROM_DD: u16 = 0xFE25;' compiler/src/gen_opcodes.rs \
    && grep -q 'OP_DD_FROM_Q32 => "DD_FROM_Q32"' compiler/src/gen_opcodes.rs \
    && grep -q 'OP_Q32_FROM_DD => "Q32_FROM_DD"' compiler/src/gen_opcodes.rs \
    && ok "generated Rust: OP_DD_FROM_Q32/OP_Q32_FROM_DD = 0xFE24/0xFE25" \
    || bad "generated Rust opcodes missing (run cargo build)"
grep -q 'name = "DD_FROM_Q32", .code = 65060' runtime/src/gen_spec_registry.zig \
    && grep -q 'name = "Q32_FROM_DD", .code = 65061' runtime/src/gen_spec_registry.zig \
    && ok "generated Zig spec registry: DD_FROM_Q32=65060, Q32_FROM_DD=65061" \
    || bad "generated Zig spec registry entries missing"
grep -q 'pub const OP_DD_FROM_Q32: u16 = 0xFE24;' runtime/src/core.zig \
    && grep -q 'pub const OP_Q32_FROM_DD: u16 = 0xFE25;' runtime/src/core.zig \
    && grep -q 'OP_DD_FROM_Q32 => "DD_FROM_Q32"' runtime/src/core.zig \
    && grep -q 'OP_Q32_FROM_DD => "Q32_FROM_DD"' runtime/src/core.zig \
    && ok "runtime core.zig: opcode constants + opName" \
    || bad "runtime core.zig pins missing"
grep -q 'pub fn fromQ32(raw: i64) DD' runtime/src/ddmath.zig \
    && grep -q 'pub fn toQ32(a: DD) ?i64' runtime/src/ddmath.zig \
    && ok "ddmath.zig: direct fromQ32 exact kernel + toQ32 optional kernel" \
    || bad "ddmath.zig F6c kernels missing"
grep -q 'c.OP_DD_FROM_Q32 =>' runtime/src/vm.zig \
    && grep -q 'c.OP_Q32_FROM_DD =>' runtime/src/vm.zig \
    && grep -q 'q32_from_dd: dd value out of Q32.32 range' runtime/src/vm.zig \
    && ok "vm.zig: F6c dispatch arms + clear out-of-range diagnostic" \
    || bad "vm.zig F6c arms missing"
grep -q 'pub fn lila_dd_from_q32(raw: i64)' runtime/src/lila_aot_bridge.zig \
    && grep -q 'pub fn lila_q32_from_dd(ah: u64, al: u64)' runtime/src/lila_aot_bridge.zig \
    && grep -q 'LilaDD   lila_dd_from_q32(int64_t raw);' runtime/src/lila_aot_runtime.h \
    && grep -q 'int64_t  lila_q32_from_dd(uint64_t ah, uint64_t al);' runtime/src/lila_aot_runtime.h \
    && ok "bridge exports + runtime header prototypes for lila_dd_from_q32 / lila_q32_from_dd" \
    || bad "bridge/header F6c leaves missing"
grep -q 'pub fn lila_dd_from_q32\|export fn lila_dd_from_q32' runtime/src/lila_aot_bridge.zig \
    && grep -q '"lila_dd_from_q32"' runtime/src/lila_aot_bridge.zig \
    && grep -q '"lila_q32_from_dd"' runtime/src/lila_aot_bridge.zig \
    && ok "bridge export table includes both F6c leaves" \
    || bad "bridge export table missing F6c leaves"
grep -q '"q32_to_dd" | "q32_from_dd" =>' compiler/src/checker/expr.rs \
    && grep -q 'q32_from_dd() out of range' compiler/src/checker/expr.rs \
    && grep -q '"q32_to_dd" | "q32_from_dd" =>' compiler/src/codegen.rs \
    && grep -q 'self.instrs.push(Instr::new(OP_DD_FROM_Q32))' compiler/src/codegen.rs \
    && grep -q 'self.instrs.push(Instr::new(OP_Q32_FROM_DD))' compiler/src/codegen.rs \
    && ok "checker + codegen: q32_to_dd/q32_from_dd source surface and literal diagnostic" \
    || bad "checker/codegen F6c arms missing"
grep -q 'OP_DD_FROM_Q32' compiler/src/opt/cbackend.rs && grep -q 'lila_dd_from_q32' compiler/src/opt/cbackend.rs \
    && grep -q 'OP_Q32_FROM_DD' compiler/src/opt/cbackend.rs && grep -q 'lila_q32_from_dd' compiler/src/opt/cbackend.rs \
    && grep -q 'OP_DD_FROM_Q32 => {' compiler/src/opt/llvm_backend.rs \
    && grep -q 'OP_Q32_FROM_DD => {' compiler/src/opt/llvm_backend.rs \
    && grep -q 'declare %LilaDD @lila_dd_from_q32(i64)' compiler/src/opt/llvm_backend.rs \
    && grep -q 'declare i64 @lila_q32_from_dd(i64, i64)' compiler/src/opt/llvm_backend.rs \
    && ok "C AOT old_stmt/fallback arms + LLVM AOT arms and declarations" \
    || bad "AOT backend F6c arms missing"
grep -q 'pub const OP_DD_FMA: u16 = 0xFE20;' compiler/src/gen_opcodes.rs \
    && grep -q 'pub const OP_RET_DD: u16 = 0xFE21;' compiler/src/gen_opcodes.rs \
    && grep -q 'pub const OP_RET_GET_DD: u16 = 0xFE22;' compiler/src/gen_opcodes.rs \
    && grep -q 'pub const OP_I64_FROM_FIXED: u16 = 0xFE23;' compiler/src/gen_opcodes.rs \
    && grep -q 'pub const Q32_MAX_SUB: i32 = 74;' compiler/src/gen_opcodes.rs \
    && grep -q 'pub const CONV_Q32_FROM_I64: i32 = 75;' compiler/src/gen_opcodes.rs \
    && grep -q 'pub const CONV_MAX_SUB: i32 = 80;' compiler/src/gen_opcodes.rs \
    && ok "legacy pins unchanged: F5b 64..74, F5c 75..80, F6 0xFE20..0xFE23" \
    || bad "legacy id pin changed"

echo "== 2. native oracle: exact Q32.32->dd sweep + dd->Q32.32 truncation"
( cd runtime && "$ZIG" build-lib src/f3_eval.zig -dynamic -O ReleaseFast \
    -femit-bin="$OUT/libf3eval.so" ) >"$OUT/libf3eval.log" 2>&1 \
    || { bad "f3_eval native build failed"; tail -8 "$OUT/libf3eval.log"; }
if [ -s "$OUT/libf3eval.so" ]; then
    python3 tests/dd/f6c_oracle.py native --lib "$OUT/libf3eval.so" --inputs 100000 \
        >"$OUT/native_oracle.log" 2>&1
    NRC=$?
    sed 's/^/   /' "$OUT/native_oracle.log"
    if [ "$NRC" -eq 0 ] && grep -q 'F6C_NATIVE_ORACLE_OK' "$OUT/native_oracle.log" \
        && grep -q 'raw_mismatches=0' "$OUT/native_oracle.log" \
        && grep -q 'd2q_mismatches=0' "$OUT/native_oracle.log" \
        && grep -q 'reject_mismatches=0' "$OUT/native_oracle.log" \
        && ! grep -q 'lo_matters_cases=0 ' "$OUT/native_oracle.log"; then
        ok "native oracle: Q32.32->dd exact bits + dd->Q32.32 single-step truncation/rejects, 0 mismatches, lo-matters > 0"
    else
        bad "native F6c oracle failed (rc=$NRC)"
    fi
else
    bad "missing libf3eval.so"
fi

echo "== 3. negative: out-of-range dd literals reject; runtime out-of-range rejects"
for f in f6c_reject_pos f6c_reject_neg; do
    "$LILAC" build "tests/dd/$f.lila" -o "$OUT/$f.libyte" >"$OUT/$f.log" 2>&1
    RRC=$?
    if [ "$RRC" -ne 0 ] && grep -q 'q32_from_dd() out of range' "$OUT/$f.log" \
        && [ ! -e "$OUT/$f.libyte" ]; then
        ok "$f.lila rejected at compile time (rc=$RRC, clear diagnostic, no cart)"
    else
        bad "$f.lila rejection broken (rc=$RRC)"
        tail -4 "$OUT/$f.log"
    fi
done
"$LILAC" build tests/fixed/f6b_reject.lila -o "$OUT/f6b_reject.libyte" >"$OUT/f6b_reject.log" 2>&1
RRC=$?
if [ "$RRC" -ne 0 ] && grep -q 'i64() needs int/u64/f64' "$OUT/f6b_reject.log" \
    && [ ! -e "$OUT/f6b_reject.libyte" ]; then
    ok "existing v54 i64(1.5) rejection unchanged (rc=$RRC)"
else
    bad "existing i64(1.5) rejection changed (rc=$RRC)"
fi

echo "== 4. temp dd-enabled runtime copy + fresh native runner + fixtures"
mkdir -p "$OUT/rt_f6c"
cp -r runtime/src "$OUT/rt_f6c/src"
sed -i 's/pub const DD_KERNELS: bool = false;/pub const DD_KERNELS: bool = true;/' "$OUT/rt_f6c/src/engine_config.zig"
if grep -q 'pub const DD_KERNELS: bool = true;' "$OUT/rt_f6c/src/engine_config.zig"; then
    ok "temp runtime copy: DD_KERNELS=true landed"
else
    bad "could not flip DD_KERNELS in temp runtime copy"
fi
( cd "$OUT/rt_f6c" && "$ZIG" build-exe src/runner.zig -O ReleaseSafe -lc \
    --cache-dir "$OUT/zc_f6c" -femit-bin="$OUT/runner_f6c" ) >"$OUT/runner_f6c.log" 2>&1 \
    || { bad "cannot build fresh VM runner"; tail -10 "$OUT/runner_f6c.log"; }
for f in f6c_probe f6c_oracle f6c_reject_runtime; do
    "$LILAC" build "tests/dd/$f.lila" -o "$OUT/$f.libyte" >"$OUT/$f.build.log" 2>&1 \
        || { bad "$f.lila build failed"; tail -8 "$OUT/$f.build.log"; }
    [ -s "$OUT/$f.libyte" ] && ok "built tests/dd/$f.lila"
done

if [ -x "$OUT/runner_f6c" ] && [ -s "$OUT/f6c_probe.libyte" ]; then
    "$OUT/runner_f6c" "$OUT/f6c_probe.libyte" --noauto --no-audio --frames 1 \
        >"$OUT/probe_vm.log" 2>&1
    PRC=$?
    python3 tests/dd/f6c_oracle.py probe --lib "$OUT/libf3eval.so" --log "$OUT/probe_vm.log" \
        >"$OUT/probe_check.log" 2>&1
    CRC=$?
    sed 's/^/   /' "$OUT/probe_check.log"
    if [ "$PRC" -eq 0 ] && [ "$CRC" -eq 0 ] && grep -q 'F6C_PROBE_OK' "$OUT/probe_check.log"; then
        ok "VM probe: 12 corners exact dd decimal + roundtrip + fraction truncation"
    else
        bad "VM probe failed (runner rc=$PRC, oracle rc=$CRC)"
    fi
fi
if [ -x "$OUT/runner_f6c" ] && [ -s "$OUT/f6c_reject_runtime.libyte" ]; then
    "$OUT/runner_f6c" "$OUT/f6c_reject_runtime.libyte" --noauto --no-audio --frames 1 \
        >"$OUT/reject_runtime.log" 2>&1
    RRC=$?
    if [ "$RRC" -ne 0 ] && grep -q 'q32_from_dd: dd value out of Q32.32 range' "$OUT/reject_runtime.log"; then
        ok "runtime out-of-range dd rejected (runner rc=$RRC, clear message 'q32_from_dd: dd value out of Q32.32 range')"
    else
        bad "runtime out-of-range rejection broken (runner rc=$RRC)"
        tail -5 "$OUT/reject_runtime.log"
    fi
fi

echo "== 5. VM oracle + differential: C AOT + LLVM AOT via run_diff + oracle paths"
if [ -x "$OUT/runner_f6c" ] && [ -s "$OUT/f6c_oracle.libyte" ]; then
    "$OUT/runner_f6c" "$OUT/f6c_oracle.libyte" --noauto --no-audio --frames 1 \
        >"$OUT/vm_oracle.log" 2>&1
    VRC=$?
    if [ "$VRC" -eq 0 ]; then
        ok "VM ran f6c_oracle.lila (rc=0, $(grep -c '^dd ' "$OUT/vm_oracle.log") dd lines)"
    else
        bad "VM oracle run failed (rc=$VRC)"
    fi
fi
TMPDIR="$OUT/diff" LILA_RUNTIME_SRC="$OUT/rt_f6c/src" ZIG="$ZIG" \
    bash scripts/run_diff.sh tests/dd/f6c_oracle.lila 1 >"$OUT/aot.log" 2>&1
DRC=$?
if [ "$DRC" -eq 0 ] && grep -q 'C:OK LLVM:OK' "$OUT/aot.log" \
    && grep -q 'PASS 1  FAIL 0' "$OUT/aot.log"; then
    ok "run_diff C AOT + LLVM AOT: state hashes bit-identical on every frame (C:OK LLVM:OK PASS 1 FAIL 0)"
else
    bad "run_diff failed (rc=$DRC)"
    tail -15 "$OUT/aot.log"
fi
python3 tests/dd/f6c_oracle.py paths --lib "$OUT/libf3eval.so" \
    --vm "$OUT/vm_oracle.log" \
    --c-log "$OUT/diff/aotdiff/f6c_oracle.c/run.log" \
    --ll-log "$OUT/diff/aotdiff/f6c_oracle.ll/run.log" \
    --inputs 20000 >"$OUT/paths_oracle.log" 2>&1
ORC=$?
sed 's/^/   /' "$OUT/paths_oracle.log"
if [ "$ORC" -eq 0 ] && grep -q 'F6C_ORACLE_OK' "$OUT/paths_oracle.log" \
    && grep -q 'mismatches=0$' "$OUT/paths_oracle.log"; then
    ok "oracle paths: 20,000 cases x 3 lines (+counter) x (VM, C interp+AOT, LLVM interp+AOT): exact dd strings, 0 mismatches"
else
    bad "oracle/differential paths failed (rc=$ORC)"
fi

echo "== 6. Wasm: fresh build runs oracle cart, ABI hash == VM, size delta"
( cd "$OUT/rt_f6c" && "$ZIG" build-exe src/wasm.zig -target wasm32-freestanding -mcpu=generic+simd128 \
    -fno-entry -rdynamic -O ReleaseSmall --cache-dir "$OUT/zc_wasm" \
    -femit-bin="$OUT/wasm_f6c.wasm" ) >"$OUT/wasm_f6c.log" 2>&1 \
    || { bad "Wasm engine build (F6c) failed"; tail -6 "$OUT/wasm_f6c.log"; }
mkdir -p "$OUT/rt_nof6c"
cp -r "$OUT/rt_f6c/src" "$OUT/rt_nof6c/src"
python3 - "$OUT/rt_nof6c/src/vm.zig" <<'PY'
import sys
p = sys.argv[1]
s = open(p).read()
old = """        c.OP_DD_FROM_Q32 => {
            if (comptime cfg.DD_KERNELS) {
                const raw = popU64();
                pushDD(dd.fromQ32(@bitCast(raw)));
            } else @panic("DD_FROM_Q32: dd kernels disabled (DD_KERNELS=false)");
        },
        c.OP_Q32_FROM_DD => {
            if (comptime cfg.DD_KERNELS) {
                const av = popDD();
                const r = dd.toQ32(av) orelse @panic("q32_from_dd: dd value out of Q32.32 range [-2147483648, 2147483648)");
                push64(@bitCast(r));
            } else @panic("Q32_FROM_DD: dd kernels disabled (DD_KERNELS=false)");
        },
"""
assert old in s, "F6c VM dispatch arms not found"
open(p, "w").write(s.replace(old, "", 1))
PY
if grep -q 'OP_DD_FROM_Q32\|OP_Q32_FROM_DD' "$OUT/rt_nof6c/src/vm.zig"; then
    bad "nof6c Wasm copy still has F6c VM dispatch arms"
else
    ok "nof6c Wasm copy: F6c dispatch arms removed"
fi
( cd "$OUT/rt_nof6c" && "$ZIG" build-exe src/wasm.zig -target wasm32-freestanding -mcpu=generic+simd128 \
    -fno-entry -rdynamic -O ReleaseSmall --cache-dir "$OUT/zc_wasm" \
    -femit-bin="$OUT/wasm_nof6c.wasm" ) >"$OUT/wasm_nof6c.log" 2>&1 \
    || { bad "Wasm engine build (no F6c) failed"; tail -6 "$OUT/wasm_nof6c.log"; }
if [ -s "$OUT/wasm_f6c.wasm" ] && [ -s "$OUT/wasm_nof6c.wasm" ]; then
    WON="$(stat -c %s "$OUT/wasm_f6c.wasm")"
    WOFF="$(stat -c %s "$OUT/wasm_nof6c.wasm")"
    echo "   wasm.zig: with F6c dispatch arms = $WON B, without = $WOFF B, delta = $((WON - WOFF)) B"
    ok "Wasm size measured (delta $((WON - WOFF)) B)"
fi
if [ -s "$OUT/wasm_f6c.wasm" ] && [ -s "$OUT/f6c_oracle.libyte" ] && [ -x "$OUT/runner_f6c" ]; then
    "$OUT/runner_f6c" "$OUT/f6c_oracle.libyte" --noauto --no-audio --frames 1 --state-hash-abi \
        >"$OUT/vm_hash.log" 2>&1
    VM_HASH="$(grep -o 'state hash (abi): 0x[0-9A-Fa-f]*' "$OUT/vm_hash.log" | tail -1 | awk '{print $4}')"
    LILA_WASM="$OUT/wasm_f6c.wasm" node scripts/wasm_diff.mjs "$OUT/f6c_oracle.libyte" 1 1 \
        >"$OUT/wasm_run.log" 2>&1
    NRC=$?
    WASM_HASH="$(grep '^END ' "$OUT/wasm_run.log" | tail -1 | grep -o 'hash=0x[0-9A-Fa-f]*' | cut -d= -f2)"
    echo "   VM state hash = ${VM_HASH:-?}; Wasm state hash = ${WASM_HASH:-?}"
    if [ "$NRC" -eq 0 ] && [ -n "$VM_HASH" ] && [ -n "$WASM_HASH" ] \
        && [ "$(echo "$VM_HASH" | tr 'A-F' 'a-f')" = "$(echo "$WASM_HASH" | tr 'A-F' 'a-f')" ]; then
        ok "Wasm executed the 20k-conversion oracle cart; ABI state hash equals native VM"
    else
        bad "Wasm hash parity failed (node rc=$NRC)"
        tail -8 "$OUT/wasm_run.log"
    fi
fi

if [ "$fail" -eq 0 ]; then
    echo "F6C_DD_FIXED_GATE_OK"
    exit 0
fi
echo "F6C_DD_FIXED_GATE_FAIL ($fail failed)"
exit 1
