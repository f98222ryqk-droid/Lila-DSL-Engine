#!/usr/bin/env bash
# scripts/test_fp_native.sh — F1 native hardware float gate.
#
# Proves, on x86-64:
#   1. the 0xFE11 MATH_EXT opcode space (wire 0xFE prefix, u8 `a` sub-id)
#      comes from the spec generator; legacy 0x00..0xFD (e.g. OP_FMA_F32
#      0xE6) did not move; vm.zig / cbackend.rs / llvm_backend.rs each have
#      the secondary switch with all 15 sub-opcodes;
#   2. the RAII FP lock guards engine.frame(), lila_init() (native + wasm)
#      and lila_call_fn(); canonical NaN helpers exist at the boundary;
#   3. softfloat.zig oracle self-test passes (0 mismatches);
#   4. the differential suite: locked hardware f32/f64 vs softfloat.zig,
#      100,000 patterns PER OP, 0 mismatches; VM MATH_EXT all 15 sub-ops;
#      fpenv guard forces FTZ=0/DAZ=0/RNE and restores the host value;
#   5. anti-vacuous legs (must land AND make the run fail):
#        FP_NATIVE_SABOTAGE=ftz   (FTZ/DAZ left ON)
#        FP_NATIVE_SABOTAGE=nan   (NaN not canonicalized on f32 add)
#        FP_NATIVE_SABOTAGE=swap  (f32 sub run as add)
#   6. golden hashes did not move: 90/90 hash samples + 9/9 snapshots;
#   7. AOT fixture demo/fp_native_probe.lila emits MATH_EXT and is
#      frame-for-frame bit-identical interpreter vs C AOT vs LLVM AOT;
#   8. Wasm builds with FP_NATIVE on and off (sizes printed; must differ),
#      and the ARM64 FPCR path cross-compiles.
#
# NOT VERIFIED by this gate (named, never silently skipped):
#   * Wasm engine execution in node/browser (built + sized only; bit parity
#     on Wasm rests on IEEE-wasm semantics and the shared softfloat oracle);
#   * ARM64 runtime execution (FPCR capture/restore assembly is cross-built
#     for aarch64-linux, not run on ARM64 hardware here).
#
#   LILA_GATE_TMP=/path/you/own scripts/test_fp_native.sh
set -u

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT" || exit 2
ZIG="${ZIG:-$HOME/.local/zig/zig}"
LILAC="${LILAC:-$ROOT/compiler/target/release/lilac}"
OUT="${LILA_GATE_TMP:-/tmp/lila_fp_native_$$}"
mkdir -p "$OUT"

fail=0
bad() { echo "FAIL: $*"; fail=1; }

echo "== 1. opcode space (spec-generated 0xFE11 MATH_EXT, legacy untouched)"
grep -q 'name  = "MATH_EXT"' spec/render_spec.toml || bad "spec/render_spec.toml has no MATH_EXT"
grep -q 'pub const OP_MATH_EXT: u16 = 0xFE11' compiler/src/gen_opcodes.rs || bad "generated Rust table lost OP_MATH_EXT 0xFE11"
grep -q 'pub const OP_MATH_EXT: u16 = 0xFE11' runtime/src/core.zig || bad "core.zig lost OP_MATH_EXT 0xFE11"
grep -q 'name = "MATH_EXT", .code = 65041' runtime/src/gen_spec_registry.zig || bad "generated Zig registry has no MATH_EXT row"
grep -q 'pub const MATH_EXT_LAST: i32 = 14' runtime/src/core.zig || bad "MATH_EXT_LAST != 14"
grep -qE 'OP_FMA_F32: u(8|16) = 0x[Ee]6' compiler/src/gen_opcodes.rs || bad "legacy OP_FMA_F32 0xE6 moved"
grep -q 'OP_MATH_EXT => a = @bitCast(rdU(code_bytes, &bitpos, 8))' runtime/src/loader.zig || bad "loader does not decode MATH_EXT operand a"
grep -q 'pub const OP_EXT: u16 = 0xFE;' runtime/src/core.zig || bad "0xFE escape prefix constant missing"
echo "   MATH_EXT=0xFE11 (wire 0xFE 0x11 + u8 a), legacy OP_FMA_F32=0xE6 unchanged"

echo "== 2. secondary switch on a in the three backends (15 sub-opcodes each)"
for f in runtime/src/vm.zig compiler/src/opt/cbackend.rs compiler/src/opt/llvm_backend.rs; do
    n="$(grep -oE 'MATH_F(32|64)_[A-Z]+' "$f" | sort -u | wc -l)"
    if [ "$n" -eq 15 ]; then
        echo "   $f: $n/15 sub-opcodes"
    else
        bad "$f has $n/15 MATH_* sub-opcodes"
    fi
done
grep -q 'inline fn hMathExt(sub: i32)' runtime/src/vm.zig || bad "vm.zig has no hMathExt secondary switch"
grep -q 'c.OP_MATH_EXT => hMathExt(a)' runtime/src/vm.zig || bad "vm.zig dispatch has no OP_MATH_EXT arm"
grep -q 'crate::codegen::OP_MATH_EXT => math_ext_snip(instr.a, &decl)' compiler/src/opt/cbackend.rs || bad "cbackend memory-stack arm missing"
grep -q 'OP_MATH_EXT => match a' compiler/src/opt/cbackend.rs || bad "cbackend vreg secondary switch missing"
grep -q 'OP_MATH_EXT => {' compiler/src/opt/llvm_backend.rs || bad "llvm secondary switch missing"

echo "== 3. RAII FP lock at the entry points + canonical NaN boundary"
for pair in "runtime/src/engine.zig:pub fn frame()" "runtime/src/lila_c.zig:pub export fn lila_init" "runtime/src/lila_aot_bridge.zig:export fn lila_call_fn"; do
    f="${pair%%:*}"; fn="${pair#*:}"
    if grep -A6 "$fn" "$f" | grep -q 'const fp_guard = fpenv.guard();' \
        && grep -A6 "$fn" "$f" | grep -q 'defer fp_guard.restore();'; then
        echo "   $f: $fn guarded (save/lock/restore)"
    else
        bad "$f: $fn is not guarded by fpenv.guard()"
    fi
done
if grep -A5 'export fn lila_init' runtime/src/wasm.zig | grep -q 'fpenv.zig").guard();' \
    && grep -A5 'export fn lila_init' runtime/src/wasm.zig | grep -q 'defer fp_guard.restore();'; then
    echo "   runtime/src/wasm.zig: lila_init guarded (no-op: wasm has no FTZ/DAZ state)"
else
    bad "runtime/src/wasm.zig lila_init is not guarded"
fi
grep -q 'pub fn canonF64' runtime/src/core.zig || bad "canonF64 missing"
grep -q 'pub fn canonF32' runtime/src/core.zig || bad "canonF32 missing"
grep -q 'canonF64' runtime/src/vm.zig || bad "vm.zig does not canonicalize f64 writes"
grep -q 'canonF32' runtime/src/vm.zig || bad "vm.zig does not canonicalize f32 writes"

echo "== 4. softfloat.zig oracle self-test"
( cd runtime && "$ZIG" test src/test_softfloat_ops.zig -O ReleaseFast ) >"$OUT/oracle.log" 2>&1 \
    || { bad "softfloat oracle self-test failed"; tail -5 "$OUT/oracle.log"; }
grep -q 'mismatches=0' "$OUT/oracle.log" || bad "oracle self-test did not report mismatches=0"
grep -E 'softfloat oracle vs hardware' "$OUT/oracle.log" | tail -1 | sed 's/^/   /'

echo "== 5. differential: locked hardware f32/f64 vs softfloat.zig (100,000 patterns/op)"
( cd runtime && "$ZIG" test src/test_fp_native.zig -O ReleaseFast -lc ) >"$OUT/fp.log" 2>&1 \
    || { bad "fp_native suite failed"; tail -12 "$OUT/fp.log"; }
grep -q 'patterns_per_op=100000' "$OUT/fp.log" || bad "suite did not report 100,000 patterns per op"
grep -q 'FP_NATIVE PASS patterns=4000000 mismatches=0' "$OUT/fp.log" || bad "differential did not pass with mismatches=0"
grep -q 'MATH_EXT subops=15 checks=30000 mismatches=0' "$OUT/fp.log" || bad "MATH_EXT VM leg did not pass"
grep -q 'FP_NATIVE fpenv inside=.*locked=1' "$OUT/fp.log" || bad "fpenv lock inside-leg missing"
grep -q 'FP_NATIVE fpenv restored=' "$OUT/fp.log" || bad "fpenv restore leg missing"
grep -q 'All .* tests passed' "$OUT/fp.log" || bad "fp_native suite did not finish all tests"
grep -E 'FP_NATIVE (fuzz|PASS|MATH_EXT|fpenv)' "$OUT/fp.log" | sed 's/^/   /'

echo "== 6. anti-vacuous legs (corruption must land AND fail the suite)"
for m in ftz nan swap; do
    FP_NATIVE_SABOTAGE="$m" "$ZIG" test runtime/src/test_fp_native.zig -O ReleaseFast -lc >"$OUT/sab_$m.log" 2>&1
    rc=$?
    if [ "$rc" -eq 0 ]; then
        bad "sabotage leg '$m' exited 0 (corruption was not killed)"
    fi
    if grep -q "FP_NATIVE SABOTAGE $m landed mismatches=[1-9]" "$OUT/sab_$m.log"; then
        echo "   sabotage $m: landed + killed (rc=$rc, $(grep -o "SABOTAGE $m landed mismatches=[0-9]*" "$OUT/sab_$m.log" | tail -1))"
    else
        bad "sabotage leg '$m' did not land (no 'SABOTAGE $m landed' marker)"
        grep -E 'FP_NATIVE' "$OUT/sab_$m.log" | head -3 | sed 's/^/   /'
    fi
done

echo "== 7. golden hashes must not move (90/90 hashes, 9/9 snapshots)"
LILA_GATE_TMP="$OUT/sg" bash scripts/test_state_gate.sh >"$OUT/sg.log" 2>&1 \
    || { bad "state gate failed"; tail -8 "$OUT/sg.log"; }
grep -q 'PASS: 90 hashes match' "$OUT/sg.log" || bad "state gate: not 90/90 hashes"
grep -q 'PASS: 9 snapshot hashes match' "$OUT/sg.log" || bad "state gate: not 9/9 snapshots"
grep -E '^PASS: ' "$OUT/sg.log" | sed 's/^/   /'

echo "== 8. AOT arms: MATH_EXT fixture is bit-identical interp vs C AOT vs LLVM AOT"
"$LILAC" build demo/fp_native_probe.lila -o "$OUT/probe.libyte" >"$OUT/probe_build.log" 2>&1 \
    || { bad "cannot build demo/fp_native_probe.lila"; tail -5 "$OUT/probe_build.log"; }
"$LILAC" disasm "$OUT/probe.libyte" 2>&1 | grep -q 'MATH_EXT 0, 0, 0' \
    || bad "fixture disasm has no MATH_EXT sub 0"
mkdir -p "$OUT/aot_tmp"
TMPDIR="$OUT/aot_tmp" ZIG="$ZIG" bash scripts/run_diff.sh demo/fp_native_probe.lila 60 >"$OUT/aot.log" 2>&1 \
    || { bad "AOT differential failed on demo/fp_native_probe.lila"; tail -12 "$OUT/aot.log"; }
grep -q 'C:OK LLVM:OK' "$OUT/aot.log" || bad "AOT differential did not report C:OK LLVM:OK"
grep -q 'PASS 1  FAIL 0' "$OUT/aot.log" || bad "AOT differential did not end PASS 1 FAIL 0"
grep -E '(C:OK|PASS 1|ALL .* BIT-IDENTICAL)' "$OUT/aot.log" | tail -4 | sed 's/^/   /'

echo "== 9. Wasm size with FP_NATIVE on / off (+ ARM64 cross-build)"
( cd runtime && "$ZIG" build-exe src/wasm.zig -target wasm32-freestanding -mcpu=generic+simd128 \
    -fno-entry -rdynamic -O ReleaseSmall -femit-bin="$OUT/wasm_on.wasm" ) >"$OUT/wasm_on.log" 2>&1 \
    || { bad "Wasm build (FP_NATIVE on) failed"; tail -6 "$OUT/wasm_on.log"; }
rm -rf "$OUT/rt_off"; mkdir -p "$OUT/rt_off"
cp -r runtime/src "$OUT/rt_off/src"
sed -i 's/pub const FP_NATIVE: bool = true;/pub const FP_NATIVE: bool = false;/' "$OUT/rt_off/src/engine_config.zig"
grep -q 'pub const FP_NATIVE: bool = false;' "$OUT/rt_off/src/engine_config.zig" || bad "could not flip FP_NATIVE off in the temp copy"
( cd "$OUT/rt_off" && "$ZIG" build-exe src/wasm.zig -target wasm32-freestanding -mcpu=generic+simd128 \
    -fno-entry -rdynamic -O ReleaseSmall -femit-bin="$OUT/wasm_off.wasm" ) >"$OUT/wasm_off.log" 2>&1 \
    || { bad "Wasm build (FP_NATIVE off) failed"; tail -6 "$OUT/wasm_off.log"; }
if [ -s "$OUT/wasm_on.wasm" ] && [ -s "$OUT/wasm_off.wasm" ]; then
    on_sz="$(stat -c %s "$OUT/wasm_on.wasm")"
    off_sz="$(stat -c %s "$OUT/wasm_off.wasm")"
    echo "   wasm.zig: FP_NATIVE on = $on_sz B, off (softfloat) = $off_sz B, delta = $((off_sz - on_sz)) B"
    [ "$on_sz" -ne "$off_sz" ] || bad "FP_NATIVE on/off produced identical Wasm bytes (knob is vacuous)"
else
    bad "missing Wasm output (on/off)"
fi
"$ZIG" build-obj runtime/src/fpenv.zig -target aarch64-linux -O ReleaseSmall -femit-bin="$OUT/fpenv_arm64.o" \
    >"$OUT/arm.log" 2>&1 || { bad "ARM64 FPCR path does not cross-compile"; tail -6 "$OUT/arm.log"; }
[ -s "$OUT/fpenv_arm64.o" ] && echo "   ARM64 FPCR path cross-compiles (aarch64-linux object built)"
echo "   NOT VERIFIED: Wasm engine execution in node/browser (built + sized only)"
echo "   NOT VERIFIED: ARM64 runtime execution of the FPCR lock (cross-built only)"

echo ""
if [ "$fail" -ne 0 ]; then
    echo "FAIL: fp-native gate"
    exit 1
fi
echo "PASS: fp-native — 100,000 patterns/op bit-identical (4,000,000 comparisons, 0 mismatches),"
echo "      3/3 sabotage legs landed+killed, goldens 90/90 + 9/9, AOT MATH_EXT fixture bit-identical,"
echo "      Wasm on/off sizes measured; Wasm execution + ARM64 execution NOT VERIFIED"
