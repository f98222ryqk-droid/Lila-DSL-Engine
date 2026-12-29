#!/usr/bin/env bash
# scripts/test_fixed_native.sh — F5b native fixed-point + integer proof gate.
#
# Proves, with anti-vacuous legs asserted landed then failing rc=1:
#   1. spec [[q32_math]] ids 64..74 on 0xFE11 MATH_EXT (existing 49 math_ext
#      + 15 dd_math rows/ids untouched), VM/C/LLVM/bridge/prototypes same
#      source, Q32 kernels have no f64 round trip, legacy Q24.8 sources pinned;
#   2. exactness vs integer reference over 20,000 inputs per op: 11 Q32 ops
#      (220,000), 4 legacy Q24.8 ops (80,000), 5 i64 ops (100,000);
#   3. source surface tests/f5b/probe.lila builds; VM == C AOT == LLVM AOT
#      state hash on probe + 20,000-loop tests/f5b/backend.lila; Wasm kernel
#      surface identity over 400,000 inputs;
#   4. Wasm engine size on/off (on = default; off = temp tree with Q32
#      dispatch + bridge leaves removed);
#   5. speed before/after with 5 interleaved pair-deltas (scripts/f5b_speed.py);
#   6. sabotage legs: (a) trap on i64 INT_MIN / -1 -> accuracy process fails;
#      (b) wrong Q24.8 shift (mul >> 7) -> legacy accuracy fails;
#      (c) ABI bridge wrong leaf -> backend identity fails.
# NOT VERIFIED: full engine Wasm execution of a .libyte cart in node; ARM64.
set -u
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT" || exit 2
ZIG="${ZIG:-$HOME/.local/zig/zig}"
LILAC="${LILAC:-$ROOT/compiler/target/release/lilac}"
INPUTS="${F5B_INPUTS:-20000}"
OUT="${LILA_GATE_TMP:-/tmp/lila_fixed_native_$$}"
rm -rf "$OUT"; mkdir -p "$OUT"
fail=0
bad() { echo "FAIL: $*"; fail=1; }
ok() { echo "   $*"; }
[ -x "$LILAC" ] || bad "lilac compiler missing at $LILAC"

echo "== 1. spec + generated ids + same-source VM/C/LLVM/bridge + legacy pins"
n_me="$(grep -cE '^\[\[math_ext\]\]' spec/render_spec.toml)"
n_dd="$(grep -cE '^\[\[dd_math\]\]' spec/render_spec.toml)"
n_q="$(grep -cE '^\[\[q32_math\]\]' spec/render_spec.toml)"
[ "$n_me" -eq 49 ] && ok "spec: 49 [[math_ext]] rows kept" || bad "math_ext rows=$n_me (want 49)"
[ "$n_dd" -eq 15 ] && ok "spec: 15 [[dd_math]] rows kept" || bad "dd_math rows=$n_dd (want 15)"
[ "$n_q" -eq 11 ] && ok "spec: 11 [[q32_math]] rows (ids 64..74)" || bad "q32_math rows=$n_q (want 11)"
for pair in "Q32_ADD:64" "Q32_SUB:65" "Q32_MUL:66" "Q32_DIV:67" "Q32_SQRT:68" "Q32_EQ:69" "Q32_NE:70" "Q32_LT:71" "Q32_GT:72" "Q32_LE:73" "Q32_GE:74"; do
    nm="${pair%%:*}"; id="${pair##*:}"
    grep -q "pub const $nm: i32 = $id;" compiler/src/gen_opcodes.rs || bad "Rust generated $nm=$id missing"
    grep -q "pub const $nm: i32 = $id;" runtime/src/gen_spec_registry.zig || bad "Zig generated $nm=$id missing"
    grep -q "pub const $nm: i32 = $id;" runtime/src/core.zig || bad "core.zig $nm=$id missing"
done
for f in compiler/src/gen_opcodes.rs runtime/src/gen_spec_registry.zig; do
    grep -q 'pub const MATH_EXT_MAX_SUB: i32 = 48;' "$f" || bad "$f MATH_EXT_MAX_SUB != 48"
done
grep -q 'pub const DD_MAX_SUB: i32 = 63;' runtime/src/gen_spec_registry.zig || bad "DD_MAX_SUB != 63"
grep -q 'pub const Q32_MAX_SUB: i32 = 74;' compiler/src/gen_opcodes.rs || bad "Rust Q32_MAX_SUB missing"
grep -q 'pub const Q32_MAX_SUB: i32 = 74;' runtime/src/gen_spec_registry.zig || bad "Zig Q32_MAX_SUB missing"
grep -q 'pub const Q32_MAX_SUB: i32 = 74;' runtime/src/core.zig || bad "core Q32_MAX_SUB missing"
grep -q 'inline fn hQ32(sub: i32)' runtime/src/vm.zig || bad "vm.zig hQ32 missing"
grep -q 'Q32_ADD | Q32_SUB | Q32_MUL | Q32_DIV' compiler/src/opt/cbackend.rs || bad "cbackend q32 arm missing"
grep -q 'Q32_EQ | Q32_NE | Q32_LT | Q32_GT | Q32_LE | Q32_GE' compiler/src/opt/cbackend.rs || bad "cbackend q32 compare arm missing"
grep -q 'lila_q32_add' compiler/src/opt/llvm_backend.rs || bad "llvm q32 declaration/arm missing"
grep -q '"q32_add" | "q32_sub" | "q32_mul" | "q32_div" | "q32_sqrt"' compiler/src/checker/expr.rs || bad "checker q32 builtins missing"
grep -q 'matches!(name, "q32_eq" | "q32_ne" | "q32_lt" | "q32_gt" | "q32_le" | "q32_ge")' compiler/src/checker/expr.rs || bad "checker q32 compare builtins missing"
grep -q '"q32_add" => Q32_ADD,' compiler/src/codegen.rs || bad "codegen q32 builtin missing"
for n in add sub mul div sqrt eq ne lt gt le ge; do
    grep -q "export fn lila_q32_$n(" runtime/src/lila_aot_bridge.zig || bad "bridge missing lila_q32_$n"
    grep -q "lila_q32_$n(" runtime/src/lila_aot_runtime.h || bad "header missing prototype lila_q32_$n"
done
ok "bridge exports and C prototypes present for all 11 q32 ops"
# no f64 round trip in any operation body (comments excluded)
if sed -n '/pub fn rawAdd/,$p' runtime/src/q32.zig | grep -vE '^[[:space:]]*//' | grep -nE 'f64|@float|@sqrt|fromF64|toF64' >"$OUT/q32_f64_grep.log"; then
    bad "q32 raw operation body mentions f64/@float/@sqrt/fromF64/toF64"; head -5 "$OUT/q32_f64_grep.log"
else
    ok "q32 raw op bodies: no f64/@float/@sqrt/fromF64/toF64 (no f64 round trip)"
fi
# legacy Q24.8 source pins: exact formula presence in all tiers
python3 - <<'PY' || bad "legacy Q24.8 source pin failed"
import sys
checks = [
 ("runtime/src/core.zig", "pub inline fn mulF(a: i32, b: i32) i32 {\n    const r: i64 = @as(i64, a) * @as(i64, b);\n    return @as(i32, @truncate(r >> 8));\n}"),
 ("runtime/src/core.zig", "pub inline fn divF(a: i32, b: i32) i32 {\n    if (b == 0) return 0;\n    const r: i64 = (@as(i64, a) << 8);\n    return @as(i32, @truncate(@divTrunc(r, @as(i64, b))));\n}"),
 ("runtime/src/vm.zig", "inline fn hAdd() void { const y = pop(); const x = pop(); push(x +% y); }"),
 ("runtime/src/vm.zig", "inline fn hSub() void { const y = pop(); const x = pop(); push(x -% y); }"),
 ("runtime/src/vm.zig", "inline fn hMulF() void { const y = pop(); const x = pop(); push(c.mulF(x, y)); }"),
 ("runtime/src/vm.zig", "const y = pop(); const x = pop();\n            push(c.divF(x, y));"),
 ("compiler/src/opt/cbackend.rs", "OP_MUL_F => Some(\"{ int32_t b=st->stack[--st->sp], a=st->stack[--st->sp]; st->stack[st->sp++] = (int32_t)(((int64_t)a * (int64_t)b) >> 8); }\"),"),
 ("compiler/src/opt/cbackend.rs", "OP_DIV_F => Some(\"{ int32_t b=st->stack[--st->sp], a=st->stack[--st->sp]; st->stack[st->sp++] = b==0 ? 0 : (int32_t)((((int64_t)a) << 8) / (int64_t)b); }\"),"),
 ("compiler/src/opt/cbackend.rs", "OP_MUL_F => { let (av, bv) = m.pop2(); m.bin(\"(int32_t)(((int64_t){a} * (int64_t){b}) >> 8)\", av, bv); }"),
 ("compiler/src/opt/cbackend.rs", "OP_DIV_F => { let (av, bv) = m.pop2(); m.bin(\"{b}==0 ? 0 : (int32_t)((((int64_t){a}) << 8) / (int64_t){b})\", av, bv); }"),
 ("compiler/src/opt/llvm_backend.rs", "// (i64)a*b >> 8 truncated — the VM's exact Q24.8 mul"),
 ("compiler/src/opt/llvm_backend.rs", "e.w(&format!(\"{} = ashr i64 {}, 8\", v, m));"),
 ("compiler/src/opt/llvm_backend.rs", "// b==0 -> 0; else ((i64)a << 8) sdiv (i64)b — cannot overflow"),
 ("compiler/src/opt/llvm_backend.rs", "e.w(&format!(\"{} = shl i64 {}, 8\", v, ax));"),
 ("compiler/src/opt/llvm_backend.rs", "e.w(&format!(\"{} = sdiv i64 {}, {}\", v, sh, bx));"),
]
for path, needle in checks:
    s = open(path).read()
    if needle not in s:
        print(f"legacy pin missing in {path}: {needle[:70]!r}")
        sys.exit(1)
print("   legacy Q24.8 formulas pinned unchanged in core.zig, vm.zig, cbackend.rs, llvm_backend.rs")
PY

echo "== 2. core exactness: Q32.32 11 ops, legacy Q24.8 4 ops, i64 5 ops (>=20,000 inputs/op)"
( cd runtime && "$ZIG" build-lib src/q32_eval.zig -dynamic -O ReleaseFast -femit-bin="$OUT/libf5beval.so" ) >"$OUT/eval_build.log" 2>&1 \
    || { bad "q32_eval native build failed"; tail -8 "$OUT/eval_build.log"; }
if [ -s "$OUT/libf5beval.so" ]; then
    python3 scripts/f5b_accuracy.py --lib "$OUT/libf5beval.so" --inputs "$INPUTS" >"$OUT/accuracy.log" 2>&1
    arc=$?
    sed 's/^/   /' "$OUT/accuracy.log"
    if [ "$arc" -eq 0 ] \
        && grep -q "Q32_ACCURACY_OK ops=11 inputs_per_op=$INPUTS total=$((11*INPUTS)) mismatches=0" "$OUT/accuracy.log" \
        && grep -q "LEGACY_Q24_8_ACCURACY_OK ops=4 inputs_per_op=$INPUTS total=$((4*INPUTS)) mismatches=0" "$OUT/accuracy.log" \
        && grep -q "I64_ACCURACY_OK ops=5 inputs_per_op=$INPUTS total=$((5*INPUTS)) mismatches=0" "$OUT/accuracy.log"; then
        ok "exactness tables: Q32 11x$INPUTS=0, legacy Q24.8 4x$INPUTS=0, i64 5x$INPUTS=0 mismatches"
    else
        bad "exactness gate failed (rc=$arc)"
    fi
else
    bad "missing q32_eval native library"
fi

echo "== 3. source surface + backend identity VM == C AOT == LLVM AOT"
"$LILAC" build tests/f5b/probe.lila -o "$OUT/q32_probe.libyte" >"$OUT/probe_build.log" 2>&1 \
    && ok "tests/f5b/probe.lila builds" || { bad "probe build failed"; tail -8 "$OUT/probe_build.log"; }
"$LILAC" build tests/f5b/backend.lila -o "$OUT/q32_backend.libyte" >"$OUT/backend_build.log" 2>&1 \
    && ok "tests/f5b/backend.lila builds" || { bad "backend build failed"; tail -8 "$OUT/backend_build.log"; }
for fx in probe backend; do
    rm -rf "$OUT/diff_$fx"
    TMPDIR="$OUT/diff_$fx" LILA_RUNTIME_SRC="$ROOT/runtime/src" ZIG="$ZIG" \
        bash scripts/run_diff.sh "tests/f5b/$fx.lila" 1 >"$OUT/diff_$fx.log" 2>&1
    drc=$?
    if [ "$drc" -eq 0 ] && grep -q 'C:OK LLVM:OK' "$OUT/diff_$fx.log" && grep -q 'PASS 1  FAIL 0' "$OUT/diff_$fx.log"; then
        ok "run_diff tests/f5b/$fx.lila: C:OK LLVM:OK PASS 1 FAIL 0 (state hash bit-identical)"
    else
        bad "run_diff tests/f5b/$fx.lila failed (rc=$drc)"; tail -12 "$OUT/diff_$fx.log"
    fi
done
if grep -q 'goldens: 124 files verified, zero drift' "$OUT/diff_backend.log"; then
    ok "golden preflight reported: 124 files verified, zero drift"
else
    bad "golden drift preflight not zero-drift"
fi

echo "== 4. Wasm kernel-surface identity (same q32.zig/core.zig compiled to wasm32)"
( cd runtime && "$ZIG" build-exe src/q32_eval.zig -target wasm32-freestanding -mcpu=generic+simd128 \
    -fno-entry -rdynamic -O ReleaseSmall -femit-bin="$OUT/f5b_eval.wasm" ) >"$OUT/f5b_eval_wasm.log" 2>&1 \
    || { bad "q32_eval Wasm build failed"; tail -6 "$OUT/f5b_eval_wasm.log"; }
if [ -s "$OUT/f5b_eval.wasm" ]; then
    python3 scripts/f5b_wasm_check.py --lib "$OUT/libf5beval.so" --wasm "$OUT/f5b_eval.wasm" \
        --mjs scripts/f5b_wasm_check.mjs --work "$OUT/wasm_check" --inputs "$INPUTS" >"$OUT/wasm_check.log" 2>&1
    wrc=$?
    sed 's/^/   /' "$OUT/wasm_check.log"
    if [ "$wrc" -eq 0 ] && grep -q "F5B_WASM_IDENTITY_OK ops=20 inputs_per_op=$INPUTS total=$((20*INPUTS)) wasm_mismatches=0" "$OUT/wasm_check.log"; then
        ok "Wasm kernel surface == native == reference on $((20*INPUTS)) inputs, 0 mismatches"
    else
        bad "Wasm kernel identity failed (rc=$wrc)"
    fi
fi

echo "== 5. Wasm engine size on/off"
( cd runtime && "$ZIG" build-exe src/wasm.zig -target wasm32-freestanding -mcpu=generic+simd128 \
    -fno-entry -rdynamic -O ReleaseSmall -femit-bin="$OUT/wasm_on.wasm" ) >"$OUT/wasm_on.log" 2>&1 \
    || { bad "Wasm engine (F5b on) build failed"; tail -6 "$OUT/wasm_on.log"; }
rm -rf "$OUT/rt_off"; mkdir -p "$OUT/rt_off"; cp -r runtime/src "$OUT/rt_off/src"
python3 - "$OUT/rt_off/src" <<'PY'
import sys, os
d = sys.argv[1]
p = os.path.join(d, "vm.zig"); s = open(p).read()
assert 'const q32 = @import("q32.zig");\n' in s
s = s.replace('const q32 = @import("q32.zig");\n', '', 1)
i = s.index('inline fn hQ32(sub: i32) void {'); j = s.index('\n}\n', i) + 3
s = s[:i] + 'inline fn hQ32(sub: i32) void { _ = sub; } // F5b OFF stub\n' + s[j:]
old = '''} else if (sub >= c.Q32_ADD and sub <= c.Q32_MAX_SUB) {
                hQ32(sub);
            } else @panic("MATH_EXT: unknown sub-opcode");'''
new = '''} else @panic("MATH_EXT: unknown sub-opcode"); // F5b OFF dispatch removed'''
assert old in s
s = s.replace(old, new, 1)
open(p, "w").write(s)
p = os.path.join(d, "lila_aot_bridge.zig"); s = open(p).read()
assert 'const q32 = @import("q32.zig"); // F5b: Q32.32 fixed-point leaves\n' in s
s = s.replace('const q32 = @import("q32.zig"); // F5b: Q32.32 fixed-point leaves\n', '', 1)
i = s.index('export fn lila_q32_add('); j = s.index('/// v54 (P26.4 rung 2): the i64/u64 family', i)
s = s[:i] + '// F5b OFF: q32 bridge leaves removed\n\n' + s[j:]
open(p, "w").write(s)
PY
off_landed=0; grep -q 'F5b OFF dispatch removed' "$OUT/rt_off/src/vm.zig" && ! grep -q 'q32.zig' "$OUT/rt_off/src/vm.zig" && grep -q 'F5b OFF: q32 bridge leaves removed' "$OUT/rt_off/src/lila_aot_bridge.zig" && off_landed=1
if [ "$off_landed" -eq 1 ]; then
    ( cd "$OUT/rt_off" && "$ZIG" build-exe src/wasm.zig -target wasm32-freestanding -mcpu=generic+simd128 \
        -fno-entry -rdynamic -O ReleaseSmall -femit-bin="$OUT/wasm_off.wasm" ) >"$OUT/wasm_off.log" 2>&1 \
        || { bad "Wasm engine (F5b off) build failed"; tail -6 "$OUT/wasm_off.log"; }
else
    bad "could not land F5b-off temp tree"
fi
if [ -s "$OUT/wasm_on.wasm" ] && [ -s "$OUT/wasm_off.wasm" ]; then
    off_sz="$(stat -c %s "$OUT/wasm_off.wasm")"; on_sz="$(stat -c %s "$OUT/wasm_on.wasm")"
    base_sz=1173527
    echo "   wasm.zig: F5b off (q32 dispatch+bridge removed) = $off_sz B, on (default) = $on_sz B, delta = $((on_sz-off_sz)) B"
    echo "   Wasm engine size: Job1 baseline = $base_sz B, F5b after = $on_sz B, after-before = $((on_sz-base_sz)) B"
    [ "$on_sz" -gt "$off_sz" ] && ok "Wasm engine on/off sizes differ (q32 linked on default; small delta)" || bad "Wasm on/off delta not positive"
else
    bad "missing Wasm engine output (on/off)"
fi
echo "   NOT VERIFIED: full engine Wasm execution of a .libyte cart in node / Wasm AOT cart harness (shared Wasm kernel surface executed above)"

echo "== 6. speed before/after (Q32 kernel, 5 interleaved pairs)"
python3 scripts/f5b_speed.py --zig "$ZIG" --iters "${F5B_SPEED_ITERS:-60000}" --pairs 5 \
    --work "$OUT/speed_work" >"$OUT/speed.log" 2>&1
src=$?
sed 's/^/   /' "$OUT/speed.log"
if [ "$src" -eq 0 ] && grep -q 'F5B_SPEED_OK' "$OUT/speed.log" && [ "$(grep -c '^pair ' "$OUT/speed.log")" -eq 5 ]; then
    ok "speed measured with 5 raw pair-deltas (native kernel; shared VM is noisy for whole-cart timings)"
else
    bad "Q32 speed bench failed (rc=$src)"
fi

echo "== 7. anti-vacuous sabotage legs (each asserts landed, then must fail the gate)"
# (a) integer: trap on i64 INT_MIN / -1 -> accuracy process dies (nonzero rc)
mkdir -p "$OUT/sab_int"; cp -r runtime/src "$OUT/sab_int/src"
python3 - "$OUT/sab_int/src/core.zig" <<'PY'
import sys
p=sys.argv[1]; s=open(p).read()
old="    if (y == -1 and x == std.math.minInt(i64)) return a; // the wrap (x86 idiv's result)"
new="    if (y == -1 and x == std.math.minInt(i64)) @panic(\"F5B SABOTAGE: trap on INT_MIN / -1\"); // landed trap"
assert old in s; open(p,'w').write(s.replace(old,new,1))
PY
a_landed=0; grep -q 'F5B SABOTAGE: trap on INT_MIN / -1' "$OUT/sab_int/src/core.zig" && a_landed=1
( cd runtime && "$ZIG" build-lib "$OUT/sab_int/src/q32_eval.zig" -dynamic -O ReleaseFast -femit-bin="$OUT/lib_sab_int.so" ) >"$OUT/sab_int_build.log" 2>&1
a_rc=0
python3 scripts/f5b_accuracy.py --lib "$OUT/lib_sab_int.so" --inputs 1000 >"$OUT/sab_int.log" 2>&1 || a_rc=$?
if [ "$a_landed" -eq 1 ] && [ "$a_rc" -ne 0 ] && grep -q 'F5B SABOTAGE: trap on INT_MIN / -1' "$OUT/sab_int.log"; then
    echo "   (a) SABOTAGE i64 INT_MIN / -1 trap landed -> accuracy process failed (rc=$a_rc: $(grep -m1 'F5B SABOTAGE' "$OUT/sab_int.log"))"
    ok "(a) integer trap sabotage correctly fails the accuracy gate"
else
    bad "(a) integer trap sabotage: landed=$a_landed rc=$a_rc (want nonzero) log=$(tail -3 "$OUT/sab_int.log" | tr '\n' ' ')"
fi

# (b) fixed-point: Q24.8 mul uses >> 7 (wrong shift) -> legacy accuracy fails
mkdir -p "$OUT/sab_fix"; cp -r runtime/src "$OUT/sab_fix/src"
python3 - "$OUT/sab_fix/src/core.zig" <<'PY'
import sys
p=sys.argv[1]; s=open(p).read()
old="pub inline fn mulF(a: i32, b: i32) i32 {\n    const r: i64 = @as(i64, a) * @as(i64, b);\n    return @as(i32, @truncate(r >> 8));\n}"
new="pub inline fn mulF(a: i32, b: i32) i32 {\n    const r: i64 = @as(i64, a) * @as(i64, b);\n    return @as(i32, @truncate(r >> 7)); // F5B SABOTAGE: wrong Q24.8 shift\n}"
assert old in s; open(p,'w').write(s.replace(old,new,1))
PY
b_landed=0; grep -q 'F5B SABOTAGE: wrong Q24.8 shift' "$OUT/sab_fix/src/core.zig" && b_landed=1
( cd runtime && "$ZIG" build-lib "$OUT/sab_fix/src/q32_eval.zig" -dynamic -O ReleaseFast -femit-bin="$OUT/lib_sab_fix.so" ) >"$OUT/sab_fix_build.log" 2>&1
python3 scripts/f5b_accuracy.py --lib "$OUT/lib_sab_fix.so" --inputs 1000 >"$OUT/sab_fix.log" 2>&1
b_rc=$?
if [ "$b_landed" -eq 1 ] && [ "$b_rc" -eq 1 ] && grep -q 'LEGACY_Q24_8_ACCURACY_FAIL' "$OUT/sab_fix.log" \
    && grep -Eq '^fixed_mul .*mismatches=[1-9]' "$OUT/sab_fix.log"; then
    echo "   (b) SABOTAGE Q24.8 mul shift >>7 landed -> accuracy rc=1 ($(grep -E 'LEGACY_Q24_8_ACCURACY' "$OUT/sab_fix.log" | tail -1))"
    ok "(b) fixed-point shift sabotage correctly fails the accuracy gate"
else
    bad "(b) fixed-point shift sabotage: landed=$b_landed rc=$b_rc (want 1) log=$(grep -E 'LEGACY_Q24_8_ACCURACY|fixed_mul' "$OUT/sab_fix.log" | tail -2)"
fi

# (c) ABI crossing: bridge lila_q32_add calls rawSub -> VM != C/LLVM AOT
mkdir -p "$OUT/sab_abi"; cp -r runtime/src "$OUT/sab_abi/src"
python3 - "$OUT/sab_abi/src/lila_aot_bridge.zig" <<'PY'
import sys
p=sys.argv[1]; s=open(p).read()
old="export fn lila_q32_add(a: i64, b: i64) i64 { return q32.rawAdd(a, b); }"
new="export fn lila_q32_add(a: i64, b: i64) i64 { return q32.rawSub(a, b); } // F5B SABOTAGE: ABI crossing wrong leaf"
assert old in s; open(p,'w').write(s.replace(old,new,1))
PY
c_landed=0; grep -q 'F5B SABOTAGE: ABI crossing wrong leaf' "$OUT/sab_abi/src/lila_aot_bridge.zig" && c_landed=1
rm -rf "$OUT/diff_sab"
TMPDIR="$OUT/diff_sab" LILA_RUNTIME_SRC="$OUT/sab_abi/src" ZIG="$ZIG" \
    bash scripts/run_diff.sh tests/f5b/probe.lila 1 >"$OUT/sab_abi_diff.log" 2>&1
c_rc=$?
c_bad=0
if [ "$c_rc" -ne 0 ] || ! grep -q 'C:OK LLVM:OK' "$OUT/sab_abi_diff.log" || ! grep -q 'PASS 1  FAIL 0' "$OUT/sab_abi_diff.log"; then
    c_bad=1
fi
if [ "$c_landed" -eq 1 ] && [ "$c_bad" -eq 1 ]; then
    echo "   (c) SABOTAGE ABI crossing lila_q32_add->rawSub landed -> backend identity rc=1 (run_diff rc=$c_rc)"
    ok "(c) ABI-crossing sabotage correctly fails backend identity"
else
    bad "(c) ABI crossing sabotage: landed=$c_landed backend_identity_bad=$c_bad (want 1) run_diff_rc=$c_rc log=$(tail -3 "$OUT/sab_abi_diff.log" | tr '\n' ' ')"
fi

echo ""
echo "   legacy Q24.8 checked inputs: $((4*INPUTS)) (exactness table); golden preflight 124 files zero drift; legacy source formulas pinned unchanged"
if [ "$fail" -ne 0 ]; then
    echo "FAIL: fixed-natives gate"
    exit 1
fi
echo "PASS: fixed-natives gate — Q32 exactness/legacy Q24.8/i64/backend identity/Wasm size/speed/sabotage all landed"
