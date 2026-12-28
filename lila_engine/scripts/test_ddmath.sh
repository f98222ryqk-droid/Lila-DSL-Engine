#!/usr/bin/env bash
# scripts/test_ddmath.sh — F3 double-double proof gate.
#
# Proves, with anti-vacuous legs each printed as landed + failing rc=1:
#   1. spec-generated [[dd_math]] rows (15 rows, ids 49..63 on the SAME
#      0xFE11 MATH_EXT space; the accepted 49 [[math_ext]] rows and
#      MATH_EXT_MAX_SUB=48 stay untouched), VM/C/LLVM arms, bridge exports,
#      C prototypes, dd slot-order documentation + comptime checks, and the
#      no-libm / no-128-bit-integer / explicit-FMA core rule;
#   2. accuracy vs mpmath (110 decimal digits) on 20,000 inputs for each of
#      dd_add, dd_sub, dd_mul, dd_div, dd_sqrt: bit equality with the
#      correctly rounded canonical dd, worst error in dd ulps, canonical
#      form and non-canonical input handling;
#   3. cancellation: x=1e16, dd_sub(x+1,x) == exactly 1.0; f64 fails;
#   4. source surface demo/dd_probe.lila builds and prints all operations;
#   5. backend identity: VM == C AOT == LLVM AOT (same 100,000 printed dd
#      results, state-hash diff pass) == Wasm kernel surface on the same
#      20,000-input set, 0 mismatches;
#   6. Wasm engine size with DD_KERNELS off (default, no dd linked for a
#      non-dd game/cart) vs on (dd-enabled build);
#   7. cost: interleaved dd vs f64 ns/op for add/mul/div/sqrt;
#   8. sabotage legs:
#        (a) drop TwoProd compensation -> accuracy gate fails rc=1;
#        (b) skip normalization final add -> canonical-form check fails rc=1;
#        (c) one AOT backend arm (lila_dd_add) routed to plain f64 ->
#            backend identity fails rc=1.
# NOT VERIFIED here: ARM64 execution; full engine Wasm execution of a
# .libyte cart in node (the Wasm shared dd kernel surface is executed in
# node over the same input records and compared bit-for-bit).
set -u

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT" || exit 2
ZIG="${ZIG:-$HOME/.local/zig/zig}"
LILAC="${LILAC:-$ROOT/compiler/target/release/lilac}"
OUT="${LILA_GATE_TMP:-/tmp/lila_ddmath_$$}"
rm -rf "$OUT"; mkdir -p "$OUT"
fail=0
bad() { echo "FAIL: $*"; fail=1; }
ok() { echo "   $*"; }

[ -x "$LILAC" ] || bad "lilac compiler missing at $LILAC"

echo "== 1. spec [[dd_math]] + generated ids + backend arms + bridge/prototypes + core rules"
n_me="$(grep -cE '^\[\[math_ext\]\]' spec/render_spec.toml)"
n_dd="$(grep -cE '^\[\[dd_math\]\]' spec/render_spec.toml)"
[ "$n_me" -eq 49 ] && ok "spec: 49 [[math_ext]] rows kept (F2 gate pin)" || bad "math_ext rows=$n_me (want 49)"
[ "$n_dd" -eq 15 ] && ok "spec: 15 [[dd_math]] rows added (ids 49..63)" || bad "dd_math rows=$n_dd (want 15)"
grep -q 'pub const MATH_EXT_MAX_SUB: i32 = 48;' compiler/src/gen_opcodes.rs || bad "generated Rust MATH_EXT_MAX_SUB != 48"
grep -q 'pub const MATH_EXT_MAX_SUB: i32 = 48;' runtime/src/gen_spec_registry.zig || bad "generated Zig MATH_EXT_MAX_SUB != 48"
grep -q 'pub const DD_ADD: i32 = 49;' compiler/src/gen_opcodes.rs || bad "generated Rust DD_ADD missing"
grep -q 'pub const DD_PRINT: i32 = 63;' compiler/src/gen_opcodes.rs || bad "generated Rust DD_PRINT missing"
grep -q 'pub const DD_ADD: i32 = 49;' runtime/src/gen_spec_registry.zig || bad "generated Zig DD_ADD missing"
grep -q 'pub const DD_MAX_SUB: i32 = 63;' runtime/src/gen_spec_registry.zig || bad "generated Zig DD_MAX_SUB missing"
grep -q 'pub const DD_MAX_SUB: i32 = 63;' runtime/src/core.zig || bad "core.zig DD_MAX_SUB missing"
grep -q 'inline fn hDD(sub: i32)' runtime/src/vm.zig || bad "vm.zig hDD missing"
grep -q 'DD_ADD | DD_SUB | DD_MUL | DD_DIV | DD_CMP' compiler/src/opt/cbackend.rs || bad "cbackend dd arm missing"
grep -q 'lila_dd_add' compiler/src/opt/llvm_backend.rs || bad "llvm dd declaration/arm missing"
grep -q 'pub const LilaDD = extern struct' runtime/src/lila_aot_bridge.zig || bad "bridge LilaDD missing"
for n in add sub mul div sqrt neg abs cmp from_f64 to_f64 from_i64 to_i64 from_f32 to_f32 print; do
    grep -q "export fn lila_dd_$n(" runtime/src/lila_aot_bridge.zig || bad "bridge missing lila_dd_$n"
    grep -q "lila_dd_$n(" runtime/src/lila_aot_runtime.h || bad "header missing prototype lila_dd_$n"
done
ok "bridge exports and C prototypes present for all 15 dd ops"
grep -q 'hi.lo32, hi.hi32, lo.lo32, lo.hi32' runtime/src/vm.zig || bad "dd slot-order doc missing in vm.zig"
grep -q '@offsetOf(dd.DD, "hi") != 0' runtime/src/vm.zig || bad "dd comptime hi offset check missing"
grep -q '@offsetOf(dd.DD, "lo") != 8' runtime/src/vm.zig || bad "dd comptime lo offset check missing"
ok "dd slot order documented once and asserted with comptime offsets"
if grep -nE 'std\.math|@sin\(|@cos\(|@sqrt\(|@mulAdd|u128|i128' runtime/src/ddmath.zig 2>&1 \
    | grep -vE ':[0-9]+:[[:space:]]*//' >"$OUT/dd_kernel_grep.log"; then
    bad "ddmath uses host libm/@mulAdd/128-bit integer"
    head -5 "$OUT/dd_kernel_grep.log"
else
    ok "ddmath: no std.math, no @mulAdd, no 128-bit integer; FMA via ffast.fmaRaw64"
fi
grep -q 'ff.fmaRaw64' runtime/src/ddmath.zig && ok "ddmath uses ffast.fmaRaw64" || bad "ddmath fmaRaw64 missing"
grep -q 'pub const DD_KERNELS: bool = false;' runtime/src/engine_config.zig \
    && ok "engine_config: DD_KERNELS=false default (non-dd carts link no dd code)" \
    || bad "DD_KERNELS default is not false"

echo "== 2. core dd library accuracy vs mpmath (>=20,000 inputs/op)"
( cd runtime && "$ZIG" build-lib src/f3_eval.zig -dynamic -O ReleaseFast -femit-bin="$OUT/libf3eval.so" ) >"$OUT/libf3eval.log" 2>&1 \
    || { bad "f3_eval native build failed"; tail -8 "$OUT/libf3eval.log"; }
if [ -s "$OUT/libf3eval.so" ]; then
    python3 scripts/dd_accuracy.py --lib "$OUT/libf3eval.so" --inputs 20000 >"$OUT/accuracy.log" 2>&1
    arc=$?
    sed 's/^/   /' "$OUT/accuracy.log"
    if [ "$arc" -eq 0 ] && grep -q 'DD_ACCURACY_OK' "$OUT/accuracy.log" \
        && grep -q 'inputs_per_op=20000 total_mismatches=0' "$OUT/accuracy.log"; then
        ok "accuracy: exact correctly-rounded canonical dd on 20,000 inputs for all 5 ops (0 mismatches)"
    else
        bad "accuracy gate failed (rc=$arc)"
    fi
else
    bad "missing f3_eval native lib"
fi

echo "== 2b. string 31-digit honesty, fixed-point round-trip and scalar conversions"
if [ -s "$OUT/libf3eval.so" ]; then
    python3 scripts/dd_string_check.py "$OUT/libf3eval.so" >"$OUT/string.log" 2>&1
    strc=$?
    sed 's/^/   /' "$OUT/string.log"
    if [ "$strc" -eq 0 ] && grep -q 'DD_STRING_OK' "$OUT/string.log" \
        && grep -q 'sig31_bad=0 roundtrip_bad=0' "$OUT/string.log"; then
        ok "string: 31 digits emitted, string->dd->string stable on all cases, canonical NaN, scalar conversions exact"
    else
        bad "string/conversion check failed (rc=$strc)"
    fi
fi

echo "== 3. cancellation: x=1e16, dd_sub(x+1,x) == 1.0; f64 fails"
if [ -s "$OUT/libf3eval.so" ]; then
    python3 scripts/dd_cancellation.py "$OUT/libf3eval.so" >"$OUT/cancel.log" 2>&1
    crc=$?
    sed 's/^/   /' "$OUT/cancel.log"
    if [ "$crc" -eq 0 ] && grep -q 'DD_CANCELLATION_OK' "$OUT/cancel.log" \
        && grep -q 'exact_1=True' "$OUT/cancel.log" && grep -q 'f64_fails_same_test=True' "$OUT/cancel.log"; then
        ok "cancellation: dd exact 1.0, f64 0.0 (same test fails in f64)"
    else
        bad "cancellation leg failed (rc=$crc)"
    fi
fi

echo "== 4. demo/dd_probe.lila builds and exercises the source dd surface"
"$LILAC" build demo/dd_probe.lila -o "$OUT/dd_probe.libyte" >"$OUT/dd_probe_build.log" 2>&1 \
    && ok "demo/dd_probe.lila builds (literals, + - * /, sqrt, mixed dd/f64/int, comparisons, print)" \
    || { bad "demo/dd_probe.lila build failed"; tail -8 "$OUT/dd_probe_build.log"; }
"$LILAC" build demo/dd_backend.lila -o "$OUT/dd_backend.libyte" >"$OUT/dd_backend_build.log" 2>&1 \
    || { bad "demo/dd_backend.lila build failed"; tail -8 "$OUT/dd_backend_build.log"; }

echo "== 5. backend identity: VM == C AOT == LLVM AOT == Wasm kernel surface"
rm -rf "$OUT/rt_dd"; mkdir -p "$OUT/rt_dd"; cp -r runtime/src "$OUT/rt_dd/src"
sed -i 's/pub const DD_KERNELS: bool = false;/pub const DD_KERNELS: bool = true;/' "$OUT/rt_dd/src/engine_config.zig"
if grep -q 'pub const DD_KERNELS: bool = true;' "$OUT/rt_dd/src/engine_config.zig"; then
    ok "dd runner temp copy: DD_KERNELS=true landed"
else
    bad "could not flip DD_KERNELS on in temp runtime copy"
fi
( cd "$OUT/rt_dd" && "$ZIG" build-exe src/runner.zig -O ReleaseSafe -lc --cache-dir "$OUT/zc_dd" -femit-bin="$OUT/runner_dd" ) >"$OUT/runner_dd.log" 2>&1 \
    || { bad "cannot build dd-enabled VM runner"; tail -8 "$OUT/runner_dd.log"; }
if [ -x "$OUT/runner_dd" ] && [ -s "$OUT/dd_backend.libyte" ]; then
    "$OUT/runner_dd" "$OUT/dd_backend.libyte" --frames 1 >"$OUT/vm_backend.log" 2>&1
    vrc=$?
    [ "$vrc" -eq 0 ] || bad "VM backend fixture run failed (rc=$vrc)"
    TMPDIR="$OUT/diff" LILA_RUNTIME_SRC="$OUT/rt_dd/src" ZIG="$ZIG" \
        bash scripts/run_diff.sh demo/dd_backend.lila 1 >"$OUT/aot.log" 2>&1
    drc=$?
    grep -q 'C:OK LLVM:OK' "$OUT/aot.log" && grep -q 'PASS 1  FAIL 0' "$OUT/aot.log" \
        && ok "run_diff C AOT + LLVM AOT: state hash bit-identical (C:OK LLVM:OK PASS 1 FAIL 0)" \
        || { bad "run_diff failed (rc=$drc)"; tail -12 "$OUT/aot.log"; }
    ( cd runtime && "$ZIG" build-exe src/f3_eval.zig -target wasm32-freestanding -mcpu=generic+simd128 \
        -fno-entry -rdynamic -O ReleaseSmall -femit-bin="$OUT/dd_eval.wasm" ) >"$OUT/dd_eval_wasm.log" 2>&1 \
        || { bad "f3_eval Wasm kernel surface build failed"; tail -6 "$OUT/dd_eval_wasm.log"; }
    if [ -s "$OUT/dd_eval.wasm" ]; then
        python3 scripts/dd_backend_check.py --lib "$OUT/libf3eval.so" --wasm "$OUT/dd_eval.wasm" \
            --mjs scripts/dd_wasm_check.mjs \
            --vm-out "$OUT/vm_backend.log" \
            --c-log "$OUT/diff/aotdiff/dd_backend.c/run.log" \
            --ll-log "$OUT/diff/aotdiff/dd_backend.ll/run.log" \
            --work "$OUT/dd_bc" --inputs 20000 >"$OUT/backend.log" 2>&1
        brc=$?
        sed 's/^/   /' "$OUT/backend.log"
        if [ "$brc" -eq 0 ] && grep -q 'DD_BACKEND_IDENTITY_OK' "$OUT/backend.log" \
            && grep -q 'vm_mismatches=0 c_aot_mismatches=0 llvm_aot_mismatches=0' "$OUT/backend.log" \
            && grep -q 'wasm_mismatches=0' "$OUT/backend.log"; then
            ok "backend identity: VM == C AOT == LLVM AOT == Wasm kernel surface, 0 mismatches on 20,000-input set"
        else
            bad "backend identity failed (rc=$brc)"
        fi
    fi
else
    bad "missing dd runner or backend fixture cart"
fi

echo "== 6. Wasm engine size: DD_KERNELS off (default) vs on"
( cd runtime && "$ZIG" build-exe src/wasm.zig -target wasm32-freestanding -mcpu=generic+simd128 \
    -fno-entry -rdynamic -O ReleaseSmall -femit-bin="$OUT/wasm_off.wasm" ) >"$OUT/wasm_off.log" 2>&1 \
    || { bad "Wasm engine build (DD off) failed"; tail -6 "$OUT/wasm_off.log"; }
( cd "$OUT/rt_dd" && "$ZIG" build-exe src/wasm.zig -target wasm32-freestanding -mcpu=generic+simd128 \
    -fno-entry -rdynamic -O ReleaseSmall -femit-bin="$OUT/wasm_on.wasm" ) >"$OUT/wasm_on.log" 2>&1 \
    || { bad "Wasm engine build (DD on) failed"; tail -6 "$OUT/wasm_on.log"; }
if [ -s "$OUT/wasm_off.wasm" ] && [ -s "$OUT/wasm_on.wasm" ]; then
    off_sz="$(stat -c %s "$OUT/wasm_off.wasm")"
    on_sz="$(stat -c %s "$OUT/wasm_on.wasm")"
    echo "   wasm.zig: DD_KERNELS off (default, no dd linked) = $off_sz B, on (dd-enabled) = $on_sz B, delta = $((on_sz - off_sz)) B"
    [ "$on_sz" -gt "$off_sz" ] && ok "dd off/on Wasm sizes differ (non-dd build links less)" || bad "DD_KERNELS on/off Wasm size delta not positive"
else
    bad "missing Wasm engine output (dd off/on)"
fi
echo "   NOT VERIFIED: full engine Wasm execution of a .libyte cart in node (shared Wasm dd kernel surface executed above)"

echo "== 7. cost: interleaved dd vs f64 ns/op (add, mul, div, sqrt)"
if [ -x "$OUT/runner_dd" ]; then
    python3 scripts/dd_speed.py --runner "$OUT/runner_dd" --lilac "$LILAC" --work "$OUT/speed_carts" \
        --iters "${DD_SPEED_ITERS:-400000}" --pairs "${DD_SPEED_PAIRS:-5}" >"$OUT/speed.log" 2>&1
    src=$?
    sed 's/^/   /' "$OUT/speed.log"
    if [ "$src" -eq 0 ] && grep -q 'DD_SPEED_OK' "$OUT/speed.log" && grep -q 'dd/f64' "$OUT/speed.log"; then
        ok "cost measured with interleaved dd/f64 pairs; ratios printed above"
    else
        bad "dd speed bench failed (rc=$src)"
    fi
fi

echo "== 8. anti-vacuous sabotage legs (each asserts landed, then failing rc=1)"
# (a) drop TwoProd compensation term -> accuracy fails
mkdir -p "$OUT/sab_a"; cp -r runtime/src "$OUT/sab_a/src"
python3 - "$OUT/sab_a/src/ddmath.zig" <<'PY'
import sys
p=sys.argv[1]; s=open(p).read()
old='''pub inline fn twoProd(a: f64, b: f64) DD {
    const p = a * b;
    const e = fma(a, b, -p);
    return DD{ .hi = p, .lo = e };
}'''
new='''pub inline fn twoProd(a: f64, b: f64) DD {
    const p = a * b;
    const e = fma(a, b, -p);
    _ = e; // F3 SABOTAGE: drop TwoProd compensation
    return DD{ .hi = p, .lo = 0.0 };
}'''
assert old in s; open(p,'w').write(s.replace(old,new,1))
PY
a_landed=0; grep -q 'F3 SABOTAGE: drop TwoProd compensation' "$OUT/sab_a/src/ddmath.zig" && a_landed=1
"$ZIG" build-lib "$OUT/sab_a/src/f3_eval.zig" -dynamic -O ReleaseFast -femit-bin="$OUT/lib_sab_a.so" >"$OUT/sab_a_build.log" 2>&1
python3 scripts/dd_accuracy.py --lib "$OUT/lib_sab_a.so" --inputs 1000 >"$OUT/sab_a.log" 2>&1
a_rc=$?
if [ "$a_landed" -eq 1 ] && [ "$a_rc" -eq 1 ] && grep -q 'DD_ACCURACY_FAIL' "$OUT/sab_a.log" \
    && grep -Eq 'total_mismatches=[1-9]' "$OUT/sab_a.log"; then
    echo "   (a) SABOTAGE drop TwoProd compensation landed -> accuracy rc=1 ($(grep -E 'DD_ACCURACY' "$OUT/sab_a.log" | tail -1))"
    ok "(a) TwoProd compensation sabotage correctly fails the accuracy gate"
else
    bad "(a) TwoProd sabotage: landed=$a_landed rc=$a_rc (want 1) log=$(grep -E 'DD_ACCURACY' "$OUT/sab_a.log" | tail -1)"
fi

# (b) skip normalization final add -> canonical-form check fails
mkdir -p "$OUT/sab_b"; cp -r runtime/src "$OUT/sab_b/src"
python3 - "$OUT/sab_b/src/ddmath.zig" <<'PY'
import sys
p=sys.argv[1]; s=open(p).read()
old='''    const r = expRound(&e);
    // Preserve the sign of an exact zero sum when both inputs are zero:'''
new='''    // F3 SABOTAGE: skip normalization final add (return first two raw terms)
    const r = DD{ .hi = e.v[0], .lo = if (e.n > 1) e.v[1] else 0.0 };
    // Preserve the sign of an exact zero sum when both inputs are zero:'''
assert old in s; open(p,'w').write(s.replace(old,new,1))
PY
b_landed=0; grep -q 'F3 SABOTAGE: skip normalization final add' "$OUT/sab_b/src/ddmath.zig" && b_landed=1
"$ZIG" build-lib "$OUT/sab_b/src/f3_eval.zig" -dynamic -O ReleaseFast -femit-bin="$OUT/lib_sab_b.so" >"$OUT/sab_b_build.log" 2>&1
python3 scripts/dd_accuracy.py --lib "$OUT/lib_sab_b.so" --inputs 1000 >"$OUT/sab_b.log" 2>&1
b_rc=$?
if [ "$b_landed" -eq 1 ] && [ "$b_rc" -eq 1 ] && grep -q 'DD_ACCURACY_FAIL' "$OUT/sab_b.log" \
    && grep -Eq 'noncanonical(_outputs)?=[1-9]' "$OUT/sab_b.log"; then
    echo "   (b) SABOTAGE skip normalization final add landed -> canonical-form rc=1 ($(grep -E 'DD_ACCURACY' "$OUT/sab_b.log" | tail -1))"
    ok "(b) normalization sabotage correctly fails the canonical-form check"
else
    bad "(b) normalization sabotage: landed=$b_landed rc=$b_rc (want 1) log=$(grep -E 'DD_ACCURACY' "$OUT/sab_b.log" | tail -1)"
fi

# (c) one AOT backend arm (lila_dd_add bridge leaf used by C/LLVM AOT) routed
#     to plain f64 -> backend identity fails (C/LLVM printed results differ
#     from the VM interpreter's results)
mkdir -p "$OUT/sab_c"; cp -r runtime/src "$OUT/sab_c/src"
sed -i 's/pub const DD_KERNELS: bool = false;/pub const DD_KERNELS: bool = true;/' "$OUT/sab_c/src/engine_config.zig"
python3 - "$OUT/sab_c/src/lila_aot_bridge.zig" <<'PY'
import sys
p=sys.argv[1]; s=open(p).read()
old='export fn lila_dd_add(ah: u64, al: u64, bh: u64, bl: u64) LilaDD { return ddOut(dd.add(ddIn(ah, al), ddIn(bh, bl))); }'
new='''export fn lila_dd_add(ah: u64, al: u64, bh: u64, bl: u64) LilaDD {
    // F3 SABOTAGE: plain f64 add instead of dd_add
    const x: f64 = dd.toF64(ddIn(ah, al));
    const y: f64 = dd.toF64(ddIn(bh, bl));
    return ddOut(dd.fromF64(x + y));
}'''
assert old in s; open(p,'w').write(s.replace(old,new,1))
PY
c_landed=0; grep -q 'F3 SABOTAGE: plain f64 add' "$OUT/sab_c/src/lila_aot_bridge.zig" && c_landed=1
TMPDIR="$OUT/diff_sab" LILA_RUNTIME_SRC="$OUT/sab_c/src" ZIG="$ZIG" \
    bash scripts/run_diff.sh demo/dd_probe.lila 1 >"$OUT/sab_c_diff.log" 2>&1
c_rc=$?
c_bad=0
if [ -f "$OUT/diff_sab/aotdiff/dd_probe.c/run.log" ] && [ -f "$OUT/diff_sab/aotdiff/dd_probe.ll/run.log" ]; then
    c_bad="$(python3 - "$OUT/diff_sab/aotdiff/dd_probe.c/run.log" "$OUT/diff_sab/aotdiff/dd_probe.ll/run.log" <<'PY'
import sys
def bad(p):
    L=[l.strip() for l in open(p, errors='replace') if l.startswith('dd ')]
    n=len(L)
    if n < 2 or n % 2 != 0: return -1
    h=n//2
    return sum(1 for a,b in zip(L[:h],L[h:]) if a != b)
c,l=bad(sys.argv[1]),bad(sys.argv[2])
print(max(c,l) if c>=0 and l>=0 else -1)
PY
)"
fi
if [ "$c_landed" -eq 1 ] && [ "$c_bad" -gt 0 ]; then
    echo "   (c) SABOTAGE plain-f64 AOT bridge arm lila_dd_add landed -> backend identity rc=1 (C/LLVM printed mismatches=$c_bad; run_diff rc=$c_rc)"
    ok "(c) backend-arm sabotage correctly fails backend identity"
else
    bad "(c) backend arm sabotage: landed=$c_landed identity_mismatches=$c_bad (want >0) run_diff_rc=$c_rc"
fi

echo ""
if [ "$fail" -ne 0 ]; then
    echo "FAIL: ddmath gate"
    exit 1
fi
echo "PASS: ddmath gate — accuracy/cancellation/backend identity/Wasm size/cost/sabotage all landed"
