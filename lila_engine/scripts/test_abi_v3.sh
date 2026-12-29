#!/usr/bin/env bash
# scripts/test_abi_v3.sh — F4 ABI v3 slice gate.
#
# Proves a 64-bit i64, an f64 and a double-double pair cross the ABI as wide
# cells and arrive intact:
#   - LilaState layout size/offset asserts live in vm.zig + lila_aot_bridge.zig
#     (compiled in every runner/bridge build; this script also greps them);
#   - tests/abi_v3/probe.lila passes i64/f64 through LILA fn params/returns and
#     dd through the C-AOT helper ABI (hi, lo wide cells), runs in the VM and
#     through C AOT + LLVM AOT, and every run prints the same exact dd result;
#   - three corruption legs patch one ABI helper at a time in a temp copy
#     (i64 truncates high 32 bits, f64 flips a result bit, dd drops the low
#     cell), assert the patch landed, and require this test to fail.
set -u
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT" || exit 2
ZIG="${ZIG:-$HOME/.local/zig/zig}"
LILAC="${LILAC:-$ROOT/compiler/target/release/lilac}"
OUT="${LILA_GATE_TMP:-/tmp/lila_abi_v3_gate}"
rm -rf "$OUT"; mkdir -p "$OUT"
EXPECT_DD="dd 1.428571428571428571428571428571e-01"
fail=0; pass=0
ok() { pass=$((pass+1)); echo "  ok   $*"; }
bad() { fail=$((fail+1)); echo "  FAIL $*"; }

echo "== 1. ABI v3 layout contract + workaround deletion"
grep -q 'if (@sizeOf(LilaState) != 12568)' runtime/src/lila_aot_bridge.zig \
    && ok "LilaState ABI v3 size 12568 comptime assert present" \
    || bad "LilaState size assert missing"
grep -q 'if (@offsetOf(LilaState, "ret_val") != 12560)' runtime/src/lila_aot_bridge.zig \
    && ok "LilaState.ret_val offset 12560 comptime assert present" \
    || bad "ret_val offset assert missing"
for pat in '__ret64' '#hi_' 'hi_arena'; do
    hits="$(grep -RIn --exclude-dir=target --exclude='*.md' -- "$pat" compiler/src runtime/src | grep -vE '^[^:]+:[0-9]+:[[:space:]]*//' || true)"
    if [ -n "$hits" ]; then
        bad "old 32-bit workaround still present in code: $pat"
        echo "$hits" | head -3
    else
        ok "old 32-bit workaround deleted from code: $pat (comments only, 0 code hits)"
    fi
done

echo "== 2. fresh DD-enabled runner + VM fixture"
[ -x "$LILAC" ] || bad "lilac missing at $LILAC"
# keep the runtime tree shape the gates expect (rt/src/...)
mkdir -p "$OUT/rt_abi_wrap"
cp -r runtime/src "$OUT/rt_abi_wrap/src"
sed -i 's/pub const DD_KERNELS: bool = false;/pub const DD_KERNELS: bool = true;/' "$OUT/rt_abi_wrap/src/engine_config.zig"
grep -q 'pub const DD_KERNELS: bool = true;' "$OUT/rt_abi_wrap/src/engine_config.zig" \
    && ok "temp runtime DD_KERNELS=true landed" || bad "DD_KERNELS flip failed"
( cd "$OUT/rt_abi_wrap" && "$ZIG" build-exe src/runner.zig -O ReleaseSafe -lc \
    --cache-dir "$OUT/zc_runner" -femit-bin="$OUT/runner_abi" ) >"$OUT/runner_build.log" 2>&1 \
    || { bad "runner_abi build failed"; tail -8 "$OUT/runner_build.log"; }
"$LILAC" build tests/abi_v3/probe.lila -o "$OUT/probe.libyte" >"$OUT/build.log" 2>&1 \
    || { bad "probe fixture build failed"; tail -8 "$OUT/build.log"; }
if [ -x "$OUT/runner_abi" ] && [ -s "$OUT/probe.libyte" ]; then
    "$OUT/runner_abi" "$OUT/probe.libyte" --frames 1 >"$OUT/vm.log" 2>&1
    vrc=$?
    [ "$vrc" -eq 0 ] || bad "VM runner failed rc=$vrc"
    vm_dd="$(grep '^dd ' "$OUT/vm.log" | head -1)"
    [ "$vm_dd" = "$EXPECT_DD" ] && ok "VM i64/f64 references ok and dd ABI value exact: $vm_dd" \
        || bad "VM dd line mismatch: got '$vm_dd'"
else
    bad "missing runner_abi or probe.libyte"
fi

echo "== 3. C AOT + LLVM AOT identity + dd stdout"
run_aot() {
    local src="$1"
    local tag="$2"
    local tdir="$OUT/diff_$tag"
    rm -rf "$tdir"; mkdir -p "$tdir"
    TMPDIR="$tdir" LILA_RUNTIME_SRC="$src" ZIG="$ZIG" \
        bash scripts/run_diff.sh tests/abi_v3/probe.lila 1 >"$OUT/aot_$tag.log" 2>&1
    return $?
}
if run_aot "$OUT/rt_abi_wrap/src" clean; then
    if grep -q 'C:OK LLVM:OK' "$OUT/aot_clean.log" && grep -q 'PASS 1  FAIL 0' "$OUT/aot_clean.log"; then
        ok "C AOT + LLVM AOT state hash identical to interpreter (PASS 1 FAIL 0)"
    else
        bad "clean AOT run_diff report missing C:OK LLVM:OK PASS 1 FAIL 0"
    fi
    # both passes in each diffbin log must print the exact VM dd line
    all_ok=1; n=0
    for log in "$OUT/diff_clean/aotdiff/probe.c/run.log" "$OUT/diff_clean/aotdiff/probe.ll/run.log"; do
        [ -f "$log" ] || { bad "missing $log"; all_ok=0; continue; }
        while IFS= read -r line; do
            n=$((n+1))
            [ "$line" = "$EXPECT_DD" ] || all_ok=0
        done < <(grep '^dd ' "$log")
    done
    [ "$n" -ge 4 ] && [ "$all_ok" -eq 1 ] \
        && ok "C + LLVM AOT printed $n identical dd lines matching the VM ($EXPECT_DD)" \
        || bad "AOT dd stdout mismatch (lines=$n, all_ok=$all_ok)"
else
    bad "clean run_diff failed"; tail -12 "$OUT/aot_clean.log"
fi

echo "== 3b. F5c conversion matrix + unified two-word fixtures (VM + C/LLVM AOT)"
EXPECT_ZERO="dd 0.000000000000000000000000000000e+000"
for fx in conversions two_word_entity; do
    "$LILAC" build "tests/abi_v3/$fx.lila" -o "$OUT/$fx.libyte" >"$OUT/build_$fx.log" 2>&1 \
        || { bad "$fx fixture build failed"; tail -8 "$OUT/build_$fx.log"; continue; }
    if [ -x "$OUT/runner_abi" ]; then
        "$OUT/runner_abi" "$OUT/$fx.libyte" --frames 1 >"$OUT/$fx.vm.log" 2>&1
        vrc=$?
        got="$(grep '^dd ' "$OUT/$fx.vm.log" | head -1)"
        [ "$vrc" -eq 0 ] && [ "$got" = "$EXPECT_ZERO" ] \
            && ok "$fx VM round-trip checks pass: $got" \
            || bad "$fx VM mismatch rc=$vrc got='$got' expected '$EXPECT_ZERO'"
    fi
done
run_aot_fixture() {
    local fixture="$1" tag="$2"
    local tdir="$OUT/diff_$tag"
    rm -rf "$tdir"; mkdir -p "$tdir"
    TMPDIR="$tdir" LILA_RUNTIME_SRC="$OUT/rt_abi_wrap/src" ZIG="$ZIG" \
        bash scripts/run_diff.sh "$fixture" 1 >"$OUT/aot_$tag.log" 2>&1
    return $?
}
for fx in conversions two_word_entity; do
    if run_aot_fixture "tests/abi_v3/$fx.lila" "$fx"; then
        if grep -q 'C:OK LLVM:OK' "$OUT/aot_$fx.log" && grep -q 'PASS 1  FAIL 0' "$OUT/aot_$fx.log"; then
            ok "$fx C AOT + LLVM AOT state hash identical to interpreter (PASS 1 FAIL 0)"
        else
            bad "$fx AOT report missing C:OK LLVM:OK PASS 1 FAIL 0"
        fi
        all_ok=1; n=0
        for log in "$OUT/diff_$fx/aotdiff/$fx.c/run.log" "$OUT/diff_$fx/aotdiff/$fx.ll/run.log"; do
            [ -f "$log" ] || { bad "missing $log"; all_ok=0; continue; }
            while IFS= read -r line; do
                n=$((n+1))
                [ "$line" = "$EXPECT_ZERO" ] || all_ok=0
            done < <(grep '^dd ' "$log")
        done
        [ "$n" -ge 2 ] && [ "$all_ok" -eq 1 ] \
            && ok "$fx C + LLVM AOT printed $n zero-failure dd lines matching the VM" \
            || bad "$fx AOT stdout mismatch (lines=$n, all_ok=$all_ok)"
    else
        bad "$fx clean run_diff failed"; tail -12 "$OUT/aot_$fx.log"
    fi
done

echo "== 4. corruption legs (patch must land, then the ABI test must fail)"
corrupt_leg() {
    local name="$1" from="$2" to="$3" marker="$4"
    local src="$OUT/rt_abi_wrap/src"
    local bridge="$src/lila_aot_bridge.zig"
    local backup="$OUT/bridge.orig.zig"
    [ -f "$backup" ] || cp "$bridge" "$backup"
    cp "$backup" "$bridge"
    python3 - "$bridge" "$from" "$to" "$marker" <<'PY'
import sys
p, frm, to, marker = sys.argv[1:5]
s = open(p).read()
if frm not in s:
    sys.exit(2)
s = s.replace(frm, to + " // " + marker, 1)
open(p, "w").write(s)
PY
    local lrc=$?
    if [ "$lrc" -ne 0 ] || ! grep -q "$marker" "$bridge"; then
        bad "sabotage $name did not land"
        cp "$backup" "$bridge"
        return
    fi
    ok "sabotage $name: patch landed ($marker)"
    local killed=0
    if ! run_aot "$src" "$name"; then
        killed=1
        ok "sabotage $name: killed by run_diff (non-zero rc)"
    elif [ -f "$OUT/diff_${name}/aotdiff/probe.c/run.log" ]; then
        local badprint=0 n=0
        while IFS= read -r line; do
            n=$((n+1))
            [ "$line" = "$EXPECT_DD" ] || badprint=1
        done < <(grep '^dd ' "$OUT/diff_${name}/aotdiff/probe.c/run.log")
        if [ "$badprint" -eq 1 ]; then
            killed=1
            ok "sabotage $name: killed by dd stdout mismatch against VM"
        fi
    fi
    cp "$backup" "$bridge"
    [ "$killed" -eq 1 ] || bad "sabotage $name survived (ABI test did not fail)"
}

corrupt_leg i64 \
    'export fn lila_i64_add(a: u64, b: u64) u64 { return c.i64Add(a, b); }' \
    'export fn lila_i64_add(a: u64, b: u64) u64 { return c.i64Add(a, b) & 0xFFFFFFFF; }' \
    'F4_SABOTAGE_i64_HIGH32_DROPPED'

corrupt_leg f64 \
    'export fn lila_f64_add(a: u64, b: u64) u64 {
    return ff.f64_add(a, b);
}' \
    'export fn lila_f64_add(a: u64, b: u64) u64 {
    return ff.f64_add(a, b) ^ 0x100000000;
}' \
    'F4_SABOTAGE_f64_BIT32_FLIPPED'

corrupt_leg dd \
    'export fn lila_dd_add(ah: u64, al: u64, bh: u64, bl: u64) LilaDD { return ddOut(dd.add(ddIn(ah, al), ddIn(bh, bl))); }' \
    'export fn lila_dd_add(ah: u64, al: u64, bh: u64, bl: u64) LilaDD { return ddOut(dd.add(ddIn(ah, 0), ddIn(bh, bl))); }' \
    'F4_SABOTAGE_dd_LOW_CELL_DROPPED'

echo "== 5. F5c sabotage legs (conversion leaf + unified wide path)"
corrupt_fixture_leg() {
    local name="$1" fixture="$2" file="$3" from="$4" to="$5" marker="$6"
    local src="$OUT/rt_abi_wrap/src"
    local path="$src/$file"
    local backup="$OUT/$name.orig"
    [ -f "$backup" ] || cp "$path" "$backup"
    cp "$backup" "$path"
    python3 - "$path" "$from" "$to" "$marker" <<'PY'
import sys
p, frm, to, marker = sys.argv[1:5]
s = open(p).read()
if frm not in s:
    sys.exit(2)
s = s.replace(frm, to + " // " + marker, 1)
open(p, "w").write(s)
PY
    local lrc=$?
    if [ "$lrc" -ne 0 ] || ! grep -q "$marker" "$path"; then
        bad "sabotage $name did not land"
        cp "$backup" "$path"
        return
    fi
    ok "sabotage $name: patch landed ($marker)"
    local killed=0
    if ! run_aot_fixture "tests/abi_v3/$fixture.lila" "$name"; then
        killed=1
        ok "sabotage $name: killed by run_diff (non-zero rc)"
    elif [ -f "$OUT/diff_$name/aotdiff/$fixture.c/run.log" ]; then
        local badprint=0 n=0
        while IFS= read -r line; do
            n=$((n+1))
            [ "$line" = "$EXPECT_ZERO" ] || badprint=1
        done < <(grep '^dd ' "$OUT/diff_$name/aotdiff/$fixture.c/run.log")
        if [ "$badprint" -eq 1 ]; then
            killed=1
            ok "sabotage $name: killed by conversion/fixture stdout mismatch"
        fi
    fi
    cp "$backup" "$path"
    [ "$killed" -eq 1 ] || bad "sabotage $name survived (fixture did not fail)"
}
corrupt_fixture_leg conv_leaf conversions lila_aot_bridge.zig \
    'export fn lila_conv_q32_from_i64(v: i64) i64 { return q32.rawFromI64(v); }' \
    'export fn lila_conv_q32_from_i64(v: i64) i64 { return q32.rawFromI64(v) & 0xFFFFFFFF; }' \
    'F5C_SABOTAGE_CONV_LOW32_ONLY'

corrupt_fixture_leg wide_path conversions core.zig \
    'const hi: u64 = rd32(w.hi);' \
    'const hi: u64 = 0;' \
    'F5C_SABOTAGE_WIDE_HI_DROPPED'

echo "== 6. F5c Wasm conversion on/off size delta"
build_wasm() {
    local src="$1" out="$2" cache="$3"
    ( cd "$src" && "$ZIG" build-exe src/wasm.zig -target wasm32-freestanding \
        -mcpu=generic+simd128 -fno-entry -rdynamic -O ReleaseSmall \
        -femit-bin="$out" --cache-dir "$cache" ) >"$out.log" 2>&1
}
mkdir -p "$OUT/wasm_off"
cp -r runtime/src "$OUT/wasm_off/src"
python3 - "$OUT/wasm_off/src/vm.zig" "$OUT/wasm_off/src/lila_aot_bridge.zig" <<'PY'
import sys
vm, br = sys.argv[1:3]
s = open(vm).read()
frm = "} else if (sub >= c.CONV_Q32_FROM_I64 and sub <= c.CONV_MAX_SUB) {\n                hConv(sub);"
if frm not in s: sys.exit(2)
s = s.replace(frm, "} else if (false) {\n                hConv(sub);", 1)
open(vm, "w").write(s)
b = open(br).read()
m = "// F5c: conversion-matrix bridge leaves"
i = b.index(m)
j = b.index("\n\n", b.index("lila_conv_q32_to_fixed", i))
open(br, "w").write(b[:i] + b[j:])
PY
if [ $? -ne 0 ]; then bad "Wasm off-tree patch did not land"; else ok "Wasm off-tree patch landed (conv dispatch + bridge leaves removed)"; fi
if build_wasm "$ROOT/runtime" "$OUT/f5c_on.wasm" "$OUT/zc_wasm_on"; then :; else bad "Wasm on build failed"; tail -6 "$OUT/f5c_on.wasm.log"; fi
if build_wasm "$OUT/wasm_off" "$OUT/f5c_off.wasm" "$OUT/zc_wasm_off"; then :; else bad "Wasm off build failed"; tail -6 "$OUT/f5c_off.wasm.log"; fi
if [ -s "$OUT/f5c_on.wasm" ] && [ -s "$OUT/f5c_off.wasm" ]; then
    WON=$(stat -c%s "$OUT/f5c_on.wasm")
    WOFF=$(stat -c%s "$OUT/f5c_off.wasm")
    WDELTA=$((WON - WOFF))
    echo "  Wasm F5c conversion off=$WOFF B on=$WON B delta=$WDELTA B"
    if [ "$WDELTA" -gt 0 ]; then
        ok "Wasm F5c on/off measured: off=$WOFF on=$WON delta=$WDELTA"
    else
        bad "Wasm F5c on <= off (off=$WOFF on=$WON delta=$WDELTA)"
    fi
fi

echo
if [ "$fail" -eq 0 ]; then
echo "PASS: ABI v3 — i64/f64/dd cross intact (VM == C AOT == LLVM AOT), 3/3 corruption legs landed+killed ($pass checks)"
echo "PASS: F5c — conversion matrix + unified two-word path (VM == C AOT == LLVM AOT), 2/2 new sabotage legs landed+killed, Wasm size delta logged"
exit 0
fi
echo "FAIL: ABI v3 — $pass ok, $fail failed"
exit 1
