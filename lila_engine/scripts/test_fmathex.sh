#!/usr/bin/env bash
# scripts/test_fmathex.sh — F2 bit-exact transcendentals gate.
#
# Proves:
#   1. spec-generated 0xFE11 MATH_EXT ids (49 rows: F1 0..14 unchanged, F2
#      15..48), vm/cbackend/llvm arms + bridge exports + C prototypes, and
#      the no-libm kernel rule (no std.math/host intrinsics/@mulAdd in the
#      fmath64 kernel files);
#   2. kernel golden bits + canonical NaN + edge specials (Zig suite);
#   3. accuracy against mpmath with >=20,000 inputs/op for all 17 ops in BOTH
#      f32 and f64, including edges; real worst-case ULP printed for each;
#      F2a target: all 34 rows <= 0.5 ULP; bit identity vs F2 fixture.
#   4. bit identity: demo/fmathex_probe.lila exercises all 49 MATH_EXT
#      sub-ops over 20,000 deterministic inputs/op (VM == C AOT == LLVM AOT)
#      and the Wasm build of the same kernels matches native bits over the
#      same 20,000 inputs/op set (node executes the Wasm probe);
#   5. Wasm engine size with F2_KERNELS on / off (must differ);
#   6. anti-vacuous legs, each asserts its sabotage landed and exits rc=1:
#        (a) argument-reduction constant altered by one bit -> MISMATCH
#        (b) coefficient changed in its last digit -> ULP check fails
#        (c) C/LLVM bridge arm lila_f64_exp routed to std.math -> cross-
#            backend fixture comparison fails
#        (d) f64 atan2 NaN output not canonicalized -> NaN check fails
#        (e) F2a table-based trig reduction disabled -> golden MISMATCH
#   7. goldens unchanged (preflight checks 124 files, zero drift).
#
# NOT VERIFIED here: full engine Wasm execution of a .libyte cart in node
# (the Wasm build is sized; the shared fmath64 kernel surface is executed in
# node and compared bit-for-bit). ARM64 execution is not run here.
set -u

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT" || exit 2
ZIG="${ZIG:-$HOME/.local/zig/zig}"
LILAC="${LILAC:-$ROOT/compiler/target/release/lilac}"
OUT="${LILA_GATE_TMP:-/tmp/lila_fmathex_$$}"
rm -rf "$OUT"; mkdir -p "$OUT"
export PYTHONPATH="$ROOT/scripts${PYTHONPATH:+:$PYTHONPATH}"

fail=0
bad() { echo "FAIL: $*"; fail=1; }
ok() { echo "   $*"; }

echo "== 0. harness preflight (suites registered, goldens 124 verified)"
bash scripts/preflight_harness.sh >"$OUT/preflight.log" 2>&1 \
    || { bad "preflight failed"; tail -12 "$OUT/preflight.log"; }
grep -q 'goldens: 124 files verified, zero drift' "$OUT/preflight.log" \
    && ok "goldens: 124 files verified, zero drift" \
    || bad "golden drift or preflight did not verify goldens"

echo "== 1. spec-generated MATH_EXT space, backend arms, bridge + prototypes"
n_rows="$(grep -cE '^\[\[math_ext\]\]' spec/render_spec.toml)"
[ "$n_rows" -eq 49 ] && ok "spec/render_spec.toml: 49 [[math_ext]] rows" || bad "math_ext rows = $n_rows (want 49)"
grep -q 'pub const MATH_F64_FMOD: i32 = 48;' compiler/src/gen_opcodes.rs || bad "generated Rust missing MATH_F64_FMOD=48"
grep -q 'pub const MATH_EXT_MAX_SUB: i32 = 48;' compiler/src/gen_opcodes.rs || bad "generated Rust missing MATH_EXT_MAX_SUB=48"
grep -q 'pub const MATH_F64_FMOD: i32 = 48;' runtime/src/gen_spec_registry.zig || bad "generated Zig missing MATH_F64_FMOD=48"
grep -q 'pub const MATH_EXT_MAX_SUB: i32 = 48;' runtime/src/gen_spec_registry.zig || bad "generated Zig missing MATH_EXT_MAX_SUB=48"
grep -q 'pub const MATH_EXT_LAST: i32 = 14' runtime/src/core.zig || bad "F1 MATH_EXT_LAST pin changed"
grep -q 'pub const MATH_EXT_LAST_F2: i32 = 48' runtime/src/core.zig || bad "F2 MATH_EXT_LAST_F2 missing"
for f in runtime/src/vm.zig compiler/src/opt/cbackend.rs compiler/src/opt/llvm_backend.rs; do
    n="$(grep -oE 'MATH_F(32|64)_[A-Z]+' "$f" | sort -u | wc -l)"
    [ "$n" -eq 15 ] && ok "$f: F1 MATH_* pin 15/15 kept (F2 via f2_ids aliases)" || bad "$f has $n/15 F1 MATH_* names (F1 gate pin broken)"
done
grep -q 'inline fn hMathExt(sub: i32)' runtime/src/vm.zig || bad "vm.zig hMathExt missing"
grep -q 'OP_MATH_EXT => match a' compiler/src/opt/cbackend.rs || bad "cbackend vreg secondary switch missing"
grep -q 'OP_MATH_EXT => {' compiler/src/opt/llvm_backend.rs || bad "llvm secondary switch missing"
grep -q 'pub const OP_MATH_EXT: u16 = 0xFE11' compiler/src/gen_opcodes.rs || bad "OP_MATH_EXT moved"
for n in sin cos tan asin acos atan2 exp exp2 log log2 pow sinh cosh tanh hypot cbrt fmod; do
    grep -q "export fn lila_f32_$n(" runtime/src/lila_aot_bridge.zig || bad "bridge missing lila_f32_$n"
    grep -q "export fn lila_f64_$n(" runtime/src/lila_aot_bridge.zig || bad "bridge missing lila_f64_$n"
    grep -q "uint32_t lila_f32_$n(" runtime/src/lila_aot_runtime.h || bad "header missing prototype lila_f32_$n"
    grep -q "uint64_t lila_f64_$n(" runtime/src/lila_aot_runtime.h || bad "header missing prototype lila_f64_$n"
    grep -q "lila_f32_$n" compiler/src/opt/cbackend.rs || bad "cbackend missing lila_f32_$n arm"
    grep -q "lila_f64_$n" compiler/src/opt/cbackend.rs || bad "cbackend missing lila_f64_$n arm"
    grep -q "lila_f32_$n" compiler/src/opt/llvm_backend.rs || bad "llvm missing lila_f32_$n declaration"
    grep -q "lila_f64_$n" compiler/src/opt/llvm_backend.rs || bad "llvm missing lila_f64_$n declaration"
done
ok "bridge exports and C prototypes present for all 17 ops x 2 widths"
# no-libm kernel rule
if grep -nE 'std\.math|@sin\(|@cos\(|@tan\(|@asin\(|@acos\(|@atan2\(|@exp\(|@exp2\(|@log\(|@log2\(|@sinh\(|@cosh\(|@tanh\(|@sqrt\(|@cbrt\(|@hypot\(|@mulAdd' \
    runtime/src/fmath64.zig runtime/src/fmath64_trig.zig runtime/src/fmath64_invtrig.zig \
    runtime/src/fmath64_explog.zig runtime/src/fmath64_misc.zig \
    runtime/src/fmath32_df.zig runtime/src/fmath32_trig.zig runtime/src/fmath32_invtrig.zig \
    runtime/src/fmath32_explog.zig runtime/src/fmath32_misc.zig 2>&1 \
    | grep -vE ':[0-9]+:[[:space:]]*//' >"$OUT/kernel_grep.log"; then
    bad "kernel source calls std.math/host intrinsic/@mulAdd"
    head -5 "$OUT/kernel_grep.log"
else
    ok "kernel files: no std.math, no host intrinsic, no @mulAdd (FMA via ffast.fmaRaw64)"
fi
grep -q 'fmaRaw64' runtime/src/ffast.zig && ok "ffast.fmaRaw64 present" || bad "ffast.fmaRaw64 missing"
grep -q 'fmaRaw32' runtime/src/ffast.zig && ok "ffast.fmaRaw32 present" || bad "ffast.fmaRaw32 missing"

echo "== 2. kernel golden bits, canonical NaN, edge specials (Zig suite)"
( cd runtime && "$ZIG" test src/test_fmathex.zig -O ReleaseFast --cache-dir "$OUT/zc_test" ) \
    >"$OUT/test_fmathex.log" 2>&1 \
    || { bad "test_fmathex.zig failed"; tail -12 "$OUT/test_fmathex.log"; }
grep -q 'All 4 tests passed' "$OUT/test_fmathex.log" \
    && ok "golden bits + canonical NaN + edge specials: All 4 tests passed" \
    || bad "test_fmathex did not report All 4 tests passed"

echo "== 3. accuracy vs mpmath (>=20,000 inputs/op, f32 + f64, edges included)"
( cd runtime && "$ZIG" build-lib src/fmathex_eval.zig -dynamic -O ReleaseFast -femit-bin="$OUT/libfmathex_eval.so" ) \
    >"$OUT/lib_build.log" 2>&1 || { bad "cannot build kernel eval lib"; tail -6 "$OUT/lib_build.log"; }
if [ -s "$OUT/libfmathex_eval.so" ]; then
    python3 scripts/fmathex_ulp.py --lib "$OUT/libfmathex_eval.so" --max-ulp 0.5 >"$OUT/ulp.log" 2>&1
    ulp_rc=$?
    sed 's/^/   /' "$OUT/ulp.log"
    if [ "$ulp_rc" -eq 0 ] && grep -q 'ULP_CHECK_OK' "$OUT/ulp.log"; then
        ok "ULP check passed (all 34 op/width checks <= 0.5 ULP; real numbers above)"
    else
        bad "ULP check failed (rc=$ulp_rc)"
    fi
    python3 - "$OUT/ulp.log" <<'PY' || bad "ULP target-set check failed"
import re, sys
lines = open(sys.argv[1]).read().splitlines()
vals = {}
for ln in lines:
    m = re.match(r'^(f32|f64) (\w+)\s+n=(\d+) max_ulp=([0-9.]+) over_0\.5=(\d+) cls_fail=(\d+)', ln)
    if m:
        vals[(m.group(1), m.group(2))] = (int(m.group(3)), float(m.group(4)), int(m.group(5)), int(m.group(6)))
if len(vals) != 34:
    print(f"   expected 34 op/width rows, found {len(vals)}"); sys.exit(1)
ops = ["sin","cos","tan","asin","acos","atan2","exp","exp2","log","log2","pow","sinh","cosh","tanh","hypot","cbrt","fmod"]
for w in ("f32","f64"):
    for op in ops:
        n, ulp, over, cls = vals[(w, op)]
        if n < 20000: print(f"   {w} {op}: only {n} inputs"); sys.exit(1)
        if cls: print(f"   {w} {op}: {cls} classification failures"); sys.exit(1)
        if ulp > 0.5: print(f"   {w} {op}: max_ulp {ulp} > 0.5"); sys.exit(1)
miss = [k for k,v in vals.items() if v[1] > 0.5]
within = 34 - len(miss)
print(f"   ULP summary: {within}/34 within the 0.5 ULP target")
for (w,op) in sorted(miss):
    n,ulp,over,cls = vals[(w,op)]
    print(f"   TARGET-MISS: {w} {op} max_ulp={ulp:.6f} over_0.5={over}/{n}")
if miss:
    print(f"   ops above 0.5 ULP: {miss}"); sys.exit(1)
if within < 34:
    print(f"   only {within}/34 within 0.5 ULP (want 34)"); sys.exit(1)
PY
fi

echo "== 3b. F2a output-bit identity vs F2 fixture (20,000 inputs/op, 34 rows)"
[ -f runtime/test_data/f2_kernel_bits.bin ] || bad "F2 baseline bit fixture missing"
if [ -s "$OUT/libfmathex_eval.so" ] && [ -f runtime/test_data/f2_kernel_bits.bin ]; then
    python3 scripts/fmathex_bits.py check --lib "$OUT/libfmathex_eval.so" \
        --fixture runtime/test_data/f2_kernel_bits.bin --enforce >"$OUT/bits.log" 2>&1
    brc=$?
    grep -E '^row |^f64 (asin|acos|atan2|hypot) |^rows=' "$OUT/bits.log" | sed 's/^/   /'
    if [ "$brc" -eq 0 ] && grep -q 'BITS_CHECK_OK' "$OUT/bits.log" \
        && grep -q 'rows=34 ' "$OUT/bits.log" && ! grep -q 'UNEXPECTED_BIT_CHANGE' "$OUT/bits.log"; then
        ok "bit identity: 30/30 non-fixed rows 0 bits changed; only f64 asin/acos/atan2/hypot changed"
    else
        bad "F2a bit fixture check failed (rc=$brc)"
    fi
fi

echo "== 4. bit identity: VM / C AOT / LLVM AOT fixture (all 49 sub-ops, 20,000 inputs/op)"
[ -f demo/fmathex_probe.lila ] || bad "demo/fmathex_probe.lila missing"
grep -q 'while (i < 20000)' demo/fmathex_probe.lila || bad "fixture does not loop 20,000 inputs"
"$LILAC" build demo/fmathex_probe.lila -o "$OUT/fmathex.libyte" >"$OUT/fixture_build.log" 2>&1 \
    || { bad "cannot build demo/fmathex_probe.lila"; tail -6 "$OUT/fixture_build.log"; }
"$LILAC" disasm "$OUT/fmathex.libyte" >"$OUT/fmathex.disasm" 2>&1 || bad "disasm failed"
missing_ids=""
for id in $(seq 0 48); do
    grep -q "MATH_EXT $id," "$OUT/fmathex.disasm" || missing_ids="$missing_ids $id"
done
[ -z "$missing_ids" ] && ok "disasm contains all 49 MATH_EXT sub-opcodes (F1 0..14 + F2 15..48)" \
    || bad "fixture disasm missing MATH_EXT sub-ops:$missing_ids"
mkdir -p "$OUT/aot_tmp"
TMPDIR="$OUT/aot_tmp" ZIG="$ZIG" bash scripts/run_diff.sh demo/fmathex_probe.lila 1 >"$OUT/aot.log" 2>&1 \
    || { bad "AOT differential failed on demo/fmathex_probe.lila"; tail -12 "$OUT/aot.log"; }
grep -q 'C:OK LLVM:OK' "$OUT/aot.log" && grep -q 'PASS 1  FAIL 0' "$OUT/aot.log" \
    && ok "VM == C AOT == LLVM AOT bit-for-bit (C:OK LLVM:OK, PASS 1 FAIL 0)" \
    || { bad "AOT differential did not report C:OK LLVM:OK PASS 1 FAIL 0"; tail -10 "$OUT/aot.log"; }

echo "== 5. Wasm build of the same kernels: 20,000 inputs/op bit identity in node"
( cd runtime && "$ZIG" build-exe src/fmathex_eval.zig -target wasm32-freestanding -mcpu=generic+simd128 \
    -fno-entry -rdynamic -O ReleaseSmall -femit-bin="$OUT/fmathex_eval.wasm" ) >"$OUT/eval_wasm_build.log" 2>&1 \
    || { bad "Wasm kernel probe build failed"; tail -6 "$OUT/eval_wasm_build.log"; }
if [ -s "$OUT/fmathex_eval.wasm" ] && [ -s "$OUT/libfmathex_eval.so" ]; then
    python3 scripts/fmathex_wasm_check.py --lib "$OUT/libfmathex_eval.so" \
        --wasm "$OUT/fmathex_eval.wasm" --work "$OUT" >"$OUT/wasm_check.log" 2>&1
    wrc=$?
    sed 's/^/   /' "$OUT/wasm_check.log"
    if [ "$wrc" -eq 0 ] && grep -q 'wasm_inputs_per_op=20000' "$OUT/wasm_check.log" \
        && grep -q 'wasm_mismatches=0' "$OUT/wasm_check.log" && grep -q 'WASM_CHECK_OK' "$OUT/wasm_check.log"; then
        ok "Wasm kernel execution in node: 34 op/width x 20,000 inputs, 0 mismatches vs native"
    else
        bad "Wasm bit-identity check failed (rc=$wrc)"
    fi
else
    bad "missing Wasm probe or native eval lib"
fi

echo "== 6. Wasm engine size with F2_KERNELS on / off"
( cd runtime && "$ZIG" build-exe src/wasm.zig -target wasm32-freestanding -mcpu=generic+simd128 \
    -fno-entry -rdynamic -O ReleaseSmall -femit-bin="$OUT/wasm_on.wasm" ) >"$OUT/wasm_on.log" 2>&1 \
    || { bad "Wasm engine build (F2 on) failed"; tail -6 "$OUT/wasm_on.log"; }
mkdir -p "$OUT/rt_off"
cp -r runtime/src "$OUT/rt_off/src"
sed -i 's/pub const F2_KERNELS: bool = true;/pub const F2_KERNELS: bool = false;/' "$OUT/rt_off/src/engine_config.zig"
grep -q 'pub const F2_KERNELS: bool = false;' "$OUT/rt_off/src/engine_config.zig" || bad "could not flip F2_KERNELS off"
( cd "$OUT/rt_off" && "$ZIG" build-exe src/wasm.zig -target wasm32-freestanding -mcpu=generic+simd128 \
    -fno-entry -rdynamic -O ReleaseSmall -femit-bin="$OUT/wasm_off.wasm" ) >"$OUT/wasm_off.log" 2>&1 \
    || { bad "Wasm engine build (F2 off) failed"; tail -6 "$OUT/wasm_off.log"; }
if [ -s "$OUT/wasm_on.wasm" ] && [ -s "$OUT/wasm_off.wasm" ]; then
    on_sz="$(stat -c %s "$OUT/wasm_on.wasm")"
    off_sz="$(stat -c %s "$OUT/wasm_off.wasm")"
    echo "   wasm.zig: F2_KERNELS on = $on_sz B, off (std.math fallback) = $off_sz B, delta = $((on_sz - off_sz)) B"
    [ "$on_sz" -ne "$off_sz" ] || bad "F2 on/off produced identical Wasm bytes (knob vacuous)"
else
    bad "missing Wasm engine output (on/off)"
fi
echo "   NOT VERIFIED: full engine Wasm execution of a .libyte cart in node (kernel Wasm surface executed above)"

echo "== 7. anti-vacuous legs (each asserts sabotage landed, then rc=1)"
# (a) argument reduction constant altered by one bit -> MISMATCH (rc=1)
mkdir -p "$OUT/rt_a"; cp -r runtime/src "$OUT/rt_a/src"
python3 - "$OUT/rt_a/src/fmath64_trig.zig" <<'PY'
import sys
p=sys.argv[1]; s=open(p).read()
old='.hi = @bitCast(@as(u64, 0x3FF9_21FB_5444_2D18)),'
new='.hi = @bitCast(@as(u64, 0x3FF9_21FB_5444_2D19)),'
assert old in s; open(p,'w').write(s.replace(old,new,1))
PY
a_landed=0; grep -q '0x3FF9_21FB_5444_2D19' "$OUT/rt_a/src/fmath64_trig.zig" && a_landed=1
( cd "$OUT/rt_a" && "$ZIG" test src/test_fmathex.zig -O ReleaseFast --cache-dir "$OUT/zc_a" ) >"$OUT/leg_a.log" 2>&1
a_rc=$?
if [ "$a_landed" -eq 1 ] && [ "$a_rc" -eq 1 ] && grep -q 'MISMATCH' "$OUT/leg_a.log"; then
    ok "(a) argument reduction 1-bit change landed (PIO2.hi ...2D18 -> ...2D19) -> rc=1 MISMATCH"
else
    bad "(a) reduction sabotage leg: landed=$a_landed rc=$a_rc (want 1) mismatch=$(grep -c MISMATCH "$OUT/leg_a.log")"
fi

# (b) coefficient changed in last digit -> ULP check fails (rc=1)
mkdir -p "$OUT/rt_b"; cp -r runtime/src "$OUT/rt_b/src"
python3 - "$OUT/rt_b/src/fmath64_explog.zig" <<'PY'
import sys
p=sys.argv[1]; s=open(p).read()
old='const LN2_HI: f64 = 0x1.62e42fefa39efp-1;'
new='const LN2_HI: f64 = 0x1.62e42fefa39e0p-1;'
assert old in s; open(p,'w').write(s.replace(old,new,1))
PY
b_landed=0; grep -q 'const LN2_HI: f64 = 0x1.62e42fefa39e0p-1;' "$OUT/rt_b/src/fmath64_explog.zig" && b_landed=1
( cd "$OUT/rt_b" && "$ZIG" build-lib src/fmathex_eval.zig -dynamic -O ReleaseFast -femit-bin="$OUT/lib_sab_b.so" ) \
    >"$OUT/leg_b_build.log" 2>&1
b_build=$?
if [ "$b_build" -eq 0 ]; then
    python3 scripts/fmathex_ulp.py --lib "$OUT/lib_sab_b.so" --only exp,log --max-ulp 0.5 >"$OUT/leg_b.log" 2>&1
    b_rc=$?
else
    b_rc=99
fi
if [ "$b_landed" -eq 1 ] && [ "$b_build" -eq 0 ] && [ "$b_rc" -eq 1 ] && grep -q 'ULP_FAIL' "$OUT/leg_b.log"; then
    ok "(b) LN2_HI last-digit change landed (...39ef -> ...39e0) -> rc=1 ULP_FAIL"
    grep -E 'max_ulp=' "$OUT/leg_b.log" | sed 's/^/       /'
else
    bad "(b) coefficient sabotage leg: landed=$b_landed build=$b_build rc=$b_rc (want 1) ulp_fail=$(grep -c ULP_FAIL "$OUT/leg_b.log")"
fi

# (c) C/LLVM bridge arm lila_f64_exp routed to std.math -> cross-backend fails
mkdir -p "$OUT/rt_c"; cp -r runtime/src "$OUT/rt_c/src"
python3 - "$OUT/rt_c/src/lila_aot_bridge.zig" <<'PY'
import sys
p=sys.argv[1]; s=open(p).read()
old='export fn lila_f64_exp(a: u64) u64 { return c.canonF64(fm2.f64_exp(a)); }'
new='export fn lila_f64_exp(a: u64) u64 { return c.canonF64(@as(u64, @bitCast(@import("std").math.exp(@as(f64, @bitCast(a)))))); }'
assert old in s; open(p,'w').write(s.replace(old,new,1))
PY
c_landed=0; grep -q 'math.exp' "$OUT/rt_c/src/lila_aot_bridge.zig" && c_landed=1
mkdir -p "$OUT/tmp_c"
TMPDIR="$OUT/tmp_c" LILA_RUNTIME_SRC="$OUT/rt_c/src" ZIG="$ZIG" \
    bash scripts/run_diff.sh demo/fmathex_sabotage_probe.lila 1 >"$OUT/leg_c.log" 2>&1
c_raw=$?
[ "$c_raw" -ne 0 ] && c_rc=1 || c_rc=0
if [ "$c_landed" -eq 1 ] && [ "$c_rc" -eq 1 ] && grep -qE 'C:FAIL|LLVM:FAIL|PASS 0  FAIL 1' "$OUT/leg_c.log"; then
    ok "(c) bridge lila_f64_exp routed to std.math landed -> cross-backend rc=1"
else
    bad "(c) backend std.math sabotage leg: landed=$c_landed raw_rc=$c_raw rc=$c_rc (want 1)"
    tail -6 "$OUT/leg_c.log"
fi

# (d) f64 atan2 NaN output not canonicalized -> NaN check fails (rc=1)
mkdir -p "$OUT/rt_d"; cp -r runtime/src "$OUT/rt_d/src"
python3 - "$OUT/rt_d/src/fmath64.zig" "$OUT/rt_d/src/fmath64_invtrig.zig" <<'PY'
import sys
p=sys.argv[1]; s=open(p).read()
old='pub fn f64_atan2(y: u64, x: u64) u64 { return f2b(invtrig.atan2F64, fb.atan2F64, y, x); }'
new='pub fn f64_atan2(y: u64, x: u64) u64 { return invtrig.atan2F64(y, x); }'
assert old in s; open(p,'w').write(s.replace(old,new,1))
p=sys.argv[2]; s=open(p).read()
old='    if (isNanBits(yb) or isNanBits(xb)) return CANON_NAN;'
new='    if (isNanBits(yb) or isNanBits(xb)) return 0x7FF8_0000_0000_0001;'
assert old in s; open(p,'w').write(s.replace(old,new,1))
PY
d_landed=0
if grep -q 'return invtrig.atan2F64(y, x);' "$OUT/rt_d/src/fmath64.zig" \
   && grep -q 'return 0x7FF8_0000_0000_0001;' "$OUT/rt_d/src/fmath64_invtrig.zig"; then d_landed=1; fi
( cd "$OUT/rt_d" && "$ZIG" test src/test_fmathex.zig -O ReleaseFast --cache-dir "$OUT/zc_d" ) >"$OUT/leg_d.log" 2>&1
d_rc=$?
if [ "$d_landed" -eq 1 ] && [ "$d_rc" -eq 1 ] && grep -q 'NaN check failed' "$OUT/leg_d.log"; then
    ok "(d) f64 atan2 NaN payload un-canonicalized landed -> rc=1 NaN check failed"
else
    bad "(d) NaN sabotage leg: landed=$d_landed rc=$d_rc (want 1) nan_msg=$(grep -c 'NaN check failed' "$OUT/leg_d.log")"
fi

# (e) disable F2a table-based trig reduction -> golden MISMATCH (rc=1)
mkdir -p "$OUT/rt_e"; cp -r runtime/src "$OUT/rt_e/src"
python3 - "$OUT/rt_e/src/fmath64_trig.zig" <<'PY'
import sys
p=sys.argv[1]; s=open(p).read()
old="""    if (ax < 8.0) {
        inline for (PIO2_SMALL) |c| {
            r = ddSub(r, ddOf(kf * c)); // kf*c is exact by chunk sizing
        }
    } else {"""
new="""    if (ax < 8.0) {
        // F2a sabotage: table reduction disabled (r stays = ax)
    } else {"""
assert old in s; open(p,'w').write(s.replace(old,new,1))
PY
e_landed=0
if grep -q 'table reduction disabled (r stays = ax)' "$OUT/rt_e/src/fmath64_trig.zig"; then e_landed=1; fi
( cd "$OUT/rt_e" && "$ZIG" test src/test_fmathex.zig -O ReleaseFast --cache-dir "$OUT/zc_e" ) >"$OUT/leg_e.log" 2>&1
e_rc=$?
if [ "$e_landed" -eq 1 ] && [ "$e_rc" -eq 1 ] && grep -q 'MISMATCH' "$OUT/leg_e.log"; then
    ok "(e) table-based trig reduction disabled landed (small-band PIO2_SMALL loop removed) -> rc=1 MISMATCH"
else
    bad "(e) table reduction sabotage leg: landed=$e_landed rc=$e_rc (want 1) mismatch=$(grep -c MISMATCH "$OUT/leg_e.log")"
fi

# (f) native f32 trig reduction chunk altered by one bit -> f32 golden MISMATCH (rc=1)
mkdir -p "$OUT/rt_f"; cp -r runtime/src "$OUT/rt_f/src"
python3 - "$OUT/rt_f/src/fmath32_trig.zig" <<'PY'
import sys
p=sys.argv[1]; s=open(p).read()
old='const PIO2_CHUNKS = [4]f32{\n    @bitCast(@as(u32, 0x3FC90FDB)),'
new='const PIO2_CHUNKS = [4]f32{\n    @bitCast(@as(u32, 0x3FC90FDC)),'
assert old in s; open(p,'w').write(s.replace(old,new,1))
PY
f_landed=0
grep -q '0x3FC90FDC' "$OUT/rt_f/src/fmath32_trig.zig" && f_landed=1
( cd "$OUT/rt_f" && "$ZIG" test src/test_fmathex.zig -O ReleaseFast --cache-dir "$OUT/zc_f" ) >"$OUT/leg_f.log" 2>&1
f_rc=$?
if [ "$f_landed" -eq 1 ] && [ "$f_rc" -eq 1 ] && grep -q 'MISMATCH f32' "$OUT/leg_f.log"; then
    ok "(f) native f32 PIO2_CHUNKS top chunk +1 bit landed (0x3FC90FDB -> 0x3FC90FDC) -> rc=1 MISMATCH f32"
else
    bad "(f) f32 trig sabotage leg: landed=$f_landed rc=$f_rc (want 1) mismatch=$(grep -c 'MISMATCH f32' "$OUT/leg_f.log")"
fi

echo ""
if [ "$fail" -ne 0 ]; then
echo "FAIL: fmathex gate"
exit 1
fi
echo "PASS: fmathex — 6/6 sabotage legs landed+killed (rc=1), 34/34 op/width ULP rows <=0.5 ULP (>=20,000 inputs/op),"
echo "      F2a bit identity vs F2 fixture (30/30 non-fixed rows 0 changes), VM == C AOT == LLVM AOT on all 49 MATH_EXT sub-ops, Wasm kernel bits identical in node,"
echo "      Wasm F2 on/off sizes printed, goldens 124 verified. Full Wasm engine execution NOT VERIFIED."
