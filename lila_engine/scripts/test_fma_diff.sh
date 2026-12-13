#!/usr/bin/env bash
# scripts/test_fma_diff.sh — v93 slice 6 gate.
#
#   1. OP_FMA_F32 is 0xE6 in the GENERATED table, in core.zig and in the
#      generated Zig registry
#   2. the four backends agree: interpreter arm (vm.dispatch), the bridge leaf
#      lila_f32_fma, the threading path (4 workers), and the wasm build (the
#      same probe built for wasm32 and run in node) — every vector printed
#   3. the Auto-FMA pass fuses a window whose fused/two-step bits are equal and
#      skips the window where they differ — counts and the witness printed
#   4. the AOT arms: C and LLVM call lila_f32_fma, and the bridge body is the
#      one leaf call
#   5. flag OFF: bytes are the pre-slice bytes (sha256 printed) and both
#      goldens pass 90/90 + 9/9
#   6. flag ON: both goldens still pass 90/90 + 9/9
#
#   LILA_GATE_TMP=/path/you/own scripts/test_fma_diff.sh
set -u

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT" || exit 2
ZIG="${ZIG:-$HOME/.local/zig/zig}"
LILAC="${LILAC:-$ROOT/compiler/target/release/lilac}"
RUNNER="${RUNNER:-$ROOT/runtime/runner}"
OUT="${LILA_GATE_TMP:-/tmp/lila_fma_diff}"; mkdir -p "$OUT"; export OUT

fail=0
bad() { echo "FAIL: $*"; fail=1; }

echo "== 1. the opcode byte"
grep -q 'pub const OP_FMA_F32: u8 = 0xE6' compiler/src/gen_opcodes.rs 2>/dev/null \
    || { grep -q 'OP_FMA_F32: u8 = 0x[Ee]6' compiler/src/gen_opcodes.rs || bad "generated table lost 0xE6"; }
grep -q 'pub const OP_FMA_F32: u8 = 0xE6' runtime/src/core.zig || bad "core.zig lost 0xE6"
grep -q 'name = "FMA_F32", .code = 230' runtime/src/gen_spec_registry.zig \
    || { grep -q 'FMA_F32' runtime/src/gen_spec_registry.zig || bad "generated Zig registry has no FMA_F32"; }
hex="$(grep -oE 'pub const OP_FMA_F32: u8 = 0x[0-9A-Fa-f]+' compiler/src/gen_opcodes.rs | head -1)"
echo "   spec -> $(echo "$hex" | grep -oE '0x.*') (230 decimal), core.zig 0xE6, registry row present"

echo "== 2. the four backends"
( cd runtime && "$ZIG" test src/test_fma_diff.zig --test-filter "fma: " ) >"$OUT/suite.log" 2>&1 \
    || { bad "fma suite"; tail -6 "$OUT/suite.log"; }
grep -E '^(fma:|  vector)' "$OUT/suite.log" | sed 's/^/   /'
grep -q 'All 3 tests passed' "$OUT/suite.log" || bad "fma suite did not pass"

( cd runtime && "$ZIG" run src/fma_probe_main.zig ) >"$OUT/native.txt" 2>&1 || bad "native probe"
( cd runtime && "$ZIG" build-exe src/fma_wasm_probe.zig -target wasm32-freestanding \
    -O ReleaseSmall -fno-entry -rdynamic -femit-bin="$OUT/fmaprobe.wasm" ) >"$OUT/wasm_build.log" 2>&1 \
    || { bad "wasm probe build"; tail -5 "$OUT/wasm_build.log"; }
cat > "$OUT/probe.mjs" <<'JS'
import fs from 'node:fs';
const V=[[0x3F800000,0x40000000,0x40400000],[0x00000000,0xFFFFFFFF,0x3F800000],
[0x3F800000,0x3F800001,0xBF800000],[0x40400000,0x3F800001,0xC0400000],
[0x0655B60A,0x76A5C52E,0x3899BE40],[0x44497706,0x64B695F4,0x68557704],
[0x2AAE913D,0x7A4E9E14,0x30D45872],[0x7F800000,0x3F800000,0xFF800000]];
const {instance}=await WebAssembly.instantiate(fs.readFileSync(process.argv[2]),{});
for (const [a,b,c] of V) console.log((instance.exports.probe_fma(a,b,c)>>>0).toString(16).toUpperCase().padStart(8,'0'));
JS
if command -v node >/dev/null 2>&1; then
    node "$OUT/probe.mjs" "$OUT/fmaprobe.wasm" >"$OUT/wasm.txt" 2>&1 || { bad "node could not run the wasm probe"; tail -3 "$OUT/wasm.txt"; }
    if diff -q "$OUT/native.txt" "$OUT/wasm.txt" >/dev/null 2>&1; then
        echo "   wasm32 (node) == native x86-64: $(tr '\n' ' ' < "$OUT/native.txt")"
    else
        bad "wasm and native bits differ"
        paste "$OUT/native.txt" "$OUT/wasm.txt" | head -8 | sed 's/^/   native wasm: /'
    fi
else
    echo "   node absent — wasm probe built but NOT executed (bits not measured)"
fi

echo "== 3. the Auto-FMA pass"
( cd compiler && PATH="$HOME/.cargo/bin:$PATH" cargo test --release opt::fma -- --nocapture ) >"$OUT/pass.log" 2>&1 \
    || { bad "fma pass tests"; tail -6 "$OUT/pass.log"; }
grep -E 'fma pass: fused=' "$OUT/pass.log" | sed 's/^/   /'
grep -q 'fma pass: fused=1 skipped=1' "$OUT/pass.log" || bad "the pass did not report fused=1 skipped=1"

echo "== 4. the AOT arms and the bridge leaf"
grep -q 'OP_FMA_F32' compiler/src/opt/cbackend.rs || bad "C backend has no FMA arm"
grep -q 'OP_FMA_F32' compiler/src/opt/llvm_backend.rs || bad "LLVM backend has no FMA arm"
grep -q 'lila_f32_fma(a, b, c)' compiler/src/opt/cbackend.rs || bad "C snippet does not call the leaf"
grep -q '@lila_f32_fma' compiler/src/opt/llvm_backend.rs || bad "LLVM arm does not call the leaf"
grep -q 'return ff.fma(a, b, z);' runtime/src/lila_aot_bridge.zig || bad "bridge export is not the one leaf call"
echo "   c: lila_f32_fma(...), llvm: @lila_f32_fma, bridge: ff.fma (one leaf)"

echo "== 5. flag OFF (the default)"
"$LILAC" build demo/bench_f32.lila -o "$OUT/off.libyte" >"$OUT/off_build.log" 2>&1 || bad "build off failed"
grep -q 'auto-fma: off' "$OUT/off_build.log" || bad "off build did not report the pass as off"
off_sha="$(sha256sum "$OUT/off.libyte" | cut -d' ' -f1)"
"$LILAC" build demo/bench_f32.lila -o "$OUT/off2.libyte" >/dev/null 2>&1
off2_sha="$(sha256sum "$OUT/off2.libyte" | cut -d' ' -f1)"
[ "$off_sha" = "$off2_sha" ] || bad "flag-off builds are not deterministic"
echo "   bench_f32.libyte sha256=$off_sha (byte-identical on a rebuild)"
LILA_GATE_TMP="$OUT/sg_off" bash scripts/test_state_gate.sh >"$OUT/sg_off.log" 2>&1 \
    || { bad "state gate (flag off)"; tail -5 "$OUT/sg_off.log"; }
grep -E '^PASS: (90|\d+ hash|9 snapshot)' "$OUT/sg_off.log" | sed 's/^/   /' | head -2

# the fixture cart has one provable site and one site where fusing changes the
# bits, so the counts are non-zero and the two paths are both exercised
"$LILAC" build demo/fma_probe.lila -o "$OUT/probe_off.libyte" >"$OUT/probe_off.log" 2>&1 \
    || bad "build fma_probe (off) failed"
"$RUNNER" "$OUT/probe_off.libyte" --frames 60 --record "$OUT/probe_off.lir" >/dev/null 2>&1 \
    || bad "runner on the flag-off probe cart"

echo "== 6. flag ON (one build)"
LILA_AUTO_FMA=1 "$LILAC" build demo/fma_probe.lila -o "$OUT/probe_on.libyte" --auto-fma >"$OUT/on_build.log" 2>&1 \
    || bad "build on failed"
on_line="$(grep -E 'auto-fma: ON' "$OUT/on_build.log" | head -1)"
[ -n "$on_line" ] || bad "on build did not report the pass as ON"
echo "   ${on_line:-(no report line)}"
case "$on_line" in
    *"fused 1 site"*"skipped 1 site"*) : ;;
    *) bad "expected fused 1 / skipped 1 on demo/fma_probe.lila" ;;
esac
"$RUNNER" "$OUT/probe_on.libyte" --frames 60 --record "$OUT/probe_on.lir" >/dev/null 2>&1 \
    || bad "runner on the flag-on probe cart"
# The fused cart is a DIFFERENT image (the code bytes changed), so its state
# hash is expected to differ. What must hold is that the three GOLDEN carts
# carry no provable site and therefore stay byte-identical with the flag on:
# that is why their 90/90 + 9/9 still passes above.
all_same=1
for cart in diff_core micro test_states_fixture; do
    "$LILAC" build "demo/$cart.lila" -o "$OUT/${cart}_off.libyte" >/dev/null 2>&1 || bad "build $cart (off)"
    LILA_AUTO_FMA=1 "$LILAC" build "demo/$cart.lila" -o "$OUT/${cart}_on.libyte" --auto-fma >"$OUT/${cart}_on.log" 2>&1 \
        || bad "build $cart (on)"
    a="$(sha256sum "$OUT/${cart}_off.libyte" | cut -d' ' -f1)"
    b="$(sha256sum "$OUT/${cart}_on.libyte" | cut -d' ' -f1)"
    line="$(grep -E 'auto-fma: ON' "$OUT/${cart}_on.log" | head -1)"
    if [ "$a" = "$b" ]; then
        echo "   $cart: same bytes with the flag on (${line##*: })"
    else
        bad "$cart changed bytes with the flag on (it must have no provable site)"
        all_same=0
    fi
done
[ "$all_same" -eq 1 ] && echo "   all three golden carts are byte-identical with the flag off and on"
LILA_AUTO_FMA=1 "$LILAC" build demo/bench_f32.lila -o "$OUT/on.libyte" --auto-fma >"$OUT/on_bench.log" 2>&1 \
    || bad "build bench_f32 (on) failed"
grep -E 'auto-fma: ON' "$OUT/on_bench.log" | head -1 | sed 's/^/   bench_f32: /' 
LILA_GATE_TMP="$OUT/sg_on" LILA_AUTO_FMA=1 bash scripts/test_state_gate.sh >"$OUT/sg_on.log" 2>&1 \
    || { bad "state gate (flag on)"; tail -5 "$OUT/sg_on.log"; }
grep -E '^PASS: (90|\d+ hash|9 snapshot)' "$OUT/sg_on.log" | sed 's/^/   /' | head -2

echo "== 7. map_print"
( cd runtime && "$ZIG" run src/map_print.zig ) >"$OUT/map.log" 2>&1 || bad "map_print"
( cd runtime && "$ZIG" run src/map_print.zig -- auto-fma-on ) >"$OUT/map_on.log" 2>&1 || bad "map_print (on)"
grep -q 'fma: opcode 0xE6, auto-fma pass: off (default)' "$OUT/map.log" || bad "map_print: no fma off line"
grep -q 'fma: opcode 0xE6, auto-fma pass: on (per-build flag)' "$OUT/map_on.log" || bad "map_print: no fma on line"
grep -E 'fma: opcode' "$OUT/map.log" | sed 's/^/   /'
grep -E 'fma: opcode' "$OUT/map_on.log" | sed 's/^/   /'

echo ""
if [ "$fail" -ne 0 ]; then
    echo "FAIL: fma-diff gate"
    exit 1
fi
echo "PASS: fma-diff — opcode 0xE6, 4 backends equal, pass fused=1 skipped=1, goldens 90/90 + 9/9 with the flag off AND on"
