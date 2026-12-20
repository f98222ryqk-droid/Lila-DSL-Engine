#!/usr/bin/env bash
# scripts/test_skel_blend.sh — Slice 9 gate: skeletal blending + 2-bone IK.
set -u

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT" || exit 2
ZIG="${ZIG:-$HOME/.local/zig/zig}"
OUT="${LILA_GATE_TMP:-/tmp/lila_skel_blend}"
LILAC="${LILAC:-$ROOT/compiler/target/release/lilac}"
FIX="$ROOT/tests/skel"
CFG="$ROOT/runtime/src/engine_config.zig"
PROFILES="$ROOT/scripts/engine_profiles.sh"
PASS=0
FAIL=0
ok() { PASS=$((PASS + 1)); echo "  ok   $*"; }
bad() { FAIL=$((FAIL + 1)); echo "  FAIL $*"; }
hash_of() { grep -oE 'state hash \(abi\): 0x[0-9A-Fa-f]+' "$1" | tail -1 | grep -oE '0x[0-9A-Fa-f]+'; }

[ -x "$LILAC" ] || { echo "error: no lilac at $LILAC" >&2; exit 2; }
[ -x "$ZIG" ] || { echo "error: no zig at $ZIG" >&2; exit 2; }
command -v node >/dev/null 2>&1 || { echo "error: node required" >&2; exit 2; }
mkdir -p "$OUT" || exit 2
rm -rf "$OUT"/*

cp "$CFG" "$OUT/engine_config.bak"
cp "$PROFILES" "$OUT/engine_profiles.bak"
restore_cfg() { cp "$OUT/engine_config.bak" "$CFG"; cp "$OUT/engine_profiles.bak" "$PROFILES"; }
trap restore_cfg EXIT

sed -i 's/pub const SKEL_ANIM: bool = false;/pub const SKEL_ANIM: bool = true;/' "$CFG"
sed -i 's/P_skel_anim=0/P_skel_anim=1/g' "$PROFILES"

pose_check() { # sram file [clean|sabotage]
    python3 - "$1" "${2:-clean}" <<'PY'
import struct, sys
b = open(sys.argv[1], 'rb').read()
mode = sys.argv[2]
def f(i): return struct.unpack_from('<f', b, i * 4)[0]
def near(a, c, tol=1e-4): return abs(a - c) <= tol
if mode == "sabotage":
    # clean midpoint check must fail: b0x,b0y,b1x,b1y = (0.5,1.0,1.0,2.0)
    ok_mid = near(f(0), 0.5) and near(f(1), 1.0) and near(f(2), 1.0) and near(f(3), 2.0)
    ok_ik = near(f(26), 1.5) and near(f(27), 0.5)
    if ok_mid and ok_ik:
        print("sabotaged pose still passes clean midpoint+IK checks")
        sys.exit(1)
    print(f"sabotaged pose breaks clean check: crossfade=({f(0):.3f},{f(1):.3f},{f(2):.3f},{f(3):.3f}) end=({f(26):.3f},{f(27):.3f})")
    sys.exit(0)
mid = (f(0), f(1), f(2), f(3))
assert all(near(a, e) for a, e in zip(mid, (0.5, 1.0, 1.0, 2.0))), f"crossfade midpoint {mid}"
p0 = (f(4), f(5), f(6), f(7))
assert all(near(a, e) for a, e in zip(p0, (0.0, 0.0, 0.0, 1.0))), f"blend-space param 0 {p0}"
p1 = (f(8), f(9), f(10), f(11))
assert all(near(a, e) for a, e in zip(p1, (1.0, 2.0, 2.0, 3.0))), f"blend-space param 1 {p1}"
base = (f(12), f(13), f(14), f(15))
add0 = (f(16), f(17), f(18), f(19))
assert base == add0, f"additive weight 0 changed pose {base} -> {add0}"
add5 = (f(20), f(21), f(22), f(23))
assert all(near(a, e) for a, e in zip(add5, (0.5, 1.0, 1.0, 2.5))), f"additive weight 0.5 {add5}"
ik_end = (f(26), f(27), f(28))
assert all(near(a, e) for a, e in zip(ik_end, (1.5, 0.5, 0.0))), f"IK in-range end {ik_end}"
cl = (f(29), f(30), f(31))
assert all(near(a, e) for a, e in zip(cl, (2.0, 0.0, 0.0))), f"IK clamp end {cl}"
print(f"midpoint=({mid[0]:.3f},{mid[1]:.3f},{mid[2]:.3f},{mid[3]:.3f}) param0=({p0[0]:.1f},{p0[1]:.1f},{p0[2]:.1f},{p0[3]:.1f}) param1=({p1[0]:.1f},{p1[1]:.1f},{p1[2]:.1f},{p1[3]:.1f}) add0_unchanged=1 add0.5_b1y={add5[3]:.2f} ik_end=({ik_end[0]:.4f},{ik_end[1]:.4f}) clamp=({cl[0]:.4f},{cl[1]:.4f})")
PY
}

echo "== 1. named E_SKEL_* compile-time errors (12+ distinct codes)"
python3 - "$OUT/errs" <<'PY'
import os, sys
d = sys.argv[1]; os.makedirs(d, exist_ok=True)
base = 'format = "lilaskel"\nversion = 1\nname = "s"\n'
def bone(name, parent=None, x='0.0', y='0.0', z='0.0'):
    s = '[[bone]]\nname = "%s"\n' % name
    if parent is not None: s += 'parent = %d\n' % parent
    return s + 'x = %s\ny = %s\nz = %s\n' % (x, y, z)
three = base + bone('a', -1) + bone('b', 0) + bone('c', 1)
many = base + ''.join(bone('b%d' % i, -1 if i == 0 else i - 1) for i in range(9))
cases = {
 'E_SKEL_SYNTAX': 'format = "lilaskel"\nversion = 1\nbroken\n',
 'E_SKEL_MISSING_FORMAT': 'version = 1\n' + bone('a', -1) + bone('b', 0) + bone('c', 1),
 'E_SKEL_BAD_FORMAT': 'format = "nope"\nversion = 1\n',
 'E_SKEL_MISSING_VERSION': 'format = "lilaskel"\n',
 'E_SKEL_BAD_VERSION': 'format = "lilaskel"\nversion = 2\n',
 'E_SKEL_BAD_FIELD': base + 'bogus = 1\n',
 'E_SKEL_MISSING_FIELD': base + '[[bone]]\nname = "a"\nparent = -1\nx = 0.0\n',
 'E_SKEL_BAD_NUMBER': base + '[[bone]]\nname = "a"\nparent = -1\nx = fast\ny = 0.0\nz = 0.0\n',
 'E_SKEL_BAD_NAME': 'format = "lilaskel"\nversion = 1\nname = "bad name"\n' + bone('a', -1) + bone('b', 0) + bone('c', 1),
 'E_SKEL_DUP_BONE': base + bone('a', -1) + bone('a', 0) + bone('c', 1),
 'E_SKEL_NO_BONES': base,
 'E_SKEL_BONE_LIMIT': many,
 'E_SKEL_MISSING_PARENT': base + '[[bone]]\nname = "a"\nx = 0.0\ny = 0.0\nz = 0.0\n',
 'E_SKEL_BAD_PARENT': base + bone('a', -1) + bone('b', -1) + bone('c', 1),
 'E_SKEL_PARENT_ORDER': base + bone('a', 1) + bone('b', 0) + bone('c', 1),
 'E_SKEL_BAD_JOINT_COUNT': base + bone('a', -1) + bone('b', 0),
}
for code, text in cases.items():
    open(os.path.join(d, code + '.lilaskel'), 'w').write(text)
PY
CODES_OK=0; LIST=""
for f in "$OUT"/errs/*.lilaskel; do
    code="$(basename "$f" .lilaskel)"
    if "$LILAC" skel check "$f" > "$OUT/e.out" 2>&1; then bad "error fixture $code accepted"; else
        if grep -q "error\[$code\]" "$OUT/e.out"; then CODES_OK=$((CODES_OK+1)); LIST="$LIST $code"; else bad "$code gave $(head -1 "$OUT/e.out")"; fi
    fi
done
if [ "$CODES_OK" -ge 12 ]; then ok "$CODES_OK distinct E_SKEL_* errors:$LIST"; else bad "only $CODES_OK E_SKEL_* error fixtures passed"; fi
if grep -q 'skel_file needs an anim_file' "$LILAC" 2>/dev/null || grep -q 'E_SKEL_BAD_CHANNEL' docs/SKEL_ANIM.md; then
    if grep -q 'E_SKEL_MISSING_PARENT' docs/SKEL_ANIM.md && grep -q 'E_SKEL_PARENT_ORDER' docs/SKEL_ANIM.md && grep -q 'E_SKEL_BAD_JOINT_COUNT' docs/SKEL_ANIM.md && grep -q 'E_SKEL_BONE_LIMIT' docs/SKEL_ANIM.md && grep -q 'skel_step(mode, clip_a, clip_b, weight)' docs/SKEL_ANIM.md && grep -q 'ik_two_bone(root, mid, end, tx, ty, tz, weight)' docs/SKEL_ANIM.md; then
        ok "docs/SKEL_ANIM.md documents format, builtins, errors and numbers"
    else bad "docs/SKEL_ANIM.md missing required sections"; fi
else bad "docs/SKEL_ANIM.md missing required sections"; fi

echo "== 2. build SKEL_ANIM runner + cart"
( cd "$ROOT/runtime" && "$ZIG" build-exe src/runner.zig -O ReleaseSafe -lc -femit-bin="$OUT/runner_skel" ) > "$OUT/runner.build.log" 2>&1
RC_RUN=$?
[ "$RC_RUN" -eq 0 ] && [ -x "$OUT/runner_skel" ] && ok "SKEL_ANIM-on runner builds" || bad "runner build failed: $(tail -4 "$OUT/runner.build.log")"
if "$LILAC" build "$FIX/blend.lila" -o "$OUT/blend.libyte" > "$OUT/cart.build.log" 2>&1; then
    ok "blend cart builds (.lilaanim + .lilaskel baked)"
else
    bad "blend cart build failed: $(tail -4 "$OUT/cart.build.log")"
fi

echo "== 3. clean pose proof (crossfade midpoint, blend space, additive 0, IK reach/clamp)"
if [ -x "$OUT/runner_skel" ] && [ -s "$OUT/blend.libyte" ]; then
    ( cd "$OUT" && "$OUT/runner_skel" blend.libyte --noauto --no-audio --frames 4 --sram clean1.sram --state-hash-abi > clean1.log 2>&1 )
    if RES=$(pose_check "$OUT/clean1.sram" clean); then ok "pose checks: $RES"; else bad "pose check failed: $RES"; fi
    ( cd "$OUT" && "$OUT/runner_skel" blend.libyte --noauto --no-audio --frames 4 --sram clean2.sram --state-hash-abi > clean2.log 2>&1 )
    H1=$(hash_of "$OUT/clean1.log"); H2=$(hash_of "$OUT/clean2.log")
    if [ -n "$H1" ] && [ "$H1" = "$H2" ] && cmp -s "$OUT/clean1.sram" "$OUT/clean2.sram"; then
        ok "same run twice gives same state hash $H1 and identical SRAM"
    else bad "repeat run mismatch: $H1 vs $H2"; fi
else bad "skipping clean pose run"; fi

echo "== 4. four-runtime parity at tick 4"
if "$LILAC" aot "$FIX/blend.lila" -o "$OUT" > "$OUT/aotc.log" 2>&1 && [ -s "$OUT/lila_aot.c" ]; then
    cc -O2 -I"$OUT" -I"$ROOT/runtime/src" -c "$OUT/lila_aot.c" -o "$OUT/lila_aot_c.o" >> "$OUT/aotc.log" 2>&1 \
        && ( cd "$OUT" && "$ZIG" build-exe "$ROOT/runtime/src/runner.zig" lila_aot_c.o -O ReleaseSafe -lc -femit-bin="$OUT/skel_c" ) >> "$OUT/aotc.log" 2>&1
    [ -x "$OUT/skel_c" ] && ok "C AOT object + runner link" || bad "C AOT build failed: $(tail -4 "$OUT/aotc.log" | tr '\n' ' ')"
else bad "C AOT emit failed: $(tail -3 "$OUT/aotc.log" | tr '\n' ' ')"; fi
if "$LILAC" aot-llvm "$FIX/blend.lila" -o "$OUT" > "$OUT/aotl.log" 2>&1 && [ -s "$OUT/lila_aot.ll" ]; then
    "$ZIG" cc -c -O2 "$OUT/lila_aot.ll" -o "$OUT/lila_aot_l.o" >> "$OUT/aotl.log" 2>&1 \
        && ( cd "$OUT" && "$ZIG" build-exe "$ROOT/runtime/src/runner.zig" lila_aot_l.o -O ReleaseSafe -lc -femit-bin="$OUT/skel_l" ) >> "$OUT/aotl.log" 2>&1
    [ -x "$OUT/skel_l" ] && ok "LLVM AOT object + runner link" || bad "LLVM AOT build failed: $(tail -4 "$OUT/aotl.log" | tr '\n' ' ')"
else bad "LLVM AOT emit failed: $(tail -3 "$OUT/aotl.log" | tr '\n' ' ')"; fi
( cd "$ROOT/runtime" && "$ZIG" build-exe src/wasm.zig -target wasm32-freestanding -mcpu=generic+simd128 -fno-entry -rdynamic -O ReleaseSmall -femit-bin="$OUT/lila_on.wasm" ) > "$OUT/wasm_on.build.log" 2>&1
[ -s "$OUT/lila_on.wasm" ] && ok "SKEL_ANIM-on Wasm builds" || bad "Wasm on build failed: $(tail -4 "$OUT/wasm_on.build.log")"
if [ -x "$OUT/skel_c" ] && [ -x "$OUT/skel_l" ] && [ -s "$OUT/lila_on.wasm" ]; then
    ( cd "$OUT" && "$OUT/skel_c" blend.libyte --noauto --no-audio --frames 4 --sram c.sram --state-hash-abi --aot > c.log 2>&1 )
    ( cd "$OUT" && "$OUT/skel_l" blend.libyte --noauto --no-audio --frames 4 --sram l.sram --state-hash-abi --aot > l.log 2>&1 )
    LILA_WASM="$OUT/lila_on.wasm" node scripts/phys_joints_wasm.mjs "$OUT/blend.libyte" 4 "$OUT/w.sram" > "$OUT/w.log" 2>&1
    H_I=$(hash_of "$OUT/clean1.log"); H_C=$(hash_of "$OUT/c.log"); H_L=$(hash_of "$OUT/l.log"); H_W=$(grep -oE 'hash=0x[0-9A-Fa-f]+' "$OUT/w.log" | sed 's/hash=//')
    if [ -n "$H_I" ] && [ "$H_I" = "$H_C" ] && [ "$H_I" = "$H_L" ] && [ "$H_I" = "$H_W" ]; then
        ok "pose/state hash at tick 4 identical: Zig=$H_I C=$H_C LLVM=$H_L Wasm=$H_W"
    else bad "hash mismatch: Zig=$H_I C=$H_C LLVM=$H_L Wasm=$H_W"; fi
    if cmp -s "$OUT/clean1.sram" "$OUT/c.sram" && cmp -s "$OUT/clean1.sram" "$OUT/l.sram" && cmp -s "$OUT/clean1.sram" "$OUT/w.sram"; then
        ok "256 B pose SRAM byte-identical across four runtimes"
    else bad "pose SRAM differs across runtimes"; fi
else bad "skipping four-runtime parity: missing binary"; fi

echo "== 5. anti-vacuous: turn blending/IK off, land before clean check fails"
if [ -x "$OUT/runner_skel" ] && [ -s "$OUT/blend.libyte" ]; then
    ( cd "$OUT" && "$OUT/runner_skel" blend.libyte --noauto --no-audio --frames 4 --sram sab.sram --state-hash-abi --corrupt-skel-blend > sab.log 2>&1 )
    SAB_LINE=$(grep '^SABOTAGE skel-blend ' "$OUT/sab.log" | head -1)
    echo "   $SAB_LINE"
    if echo "$SAB_LINE" | grep -q 'SABOTAGE skel-blend landed'; then ok "sabotage landed before pose check: $SAB_LINE"; else bad "sabotage did not land: $(tail -5 "$OUT/sab.log" | tr '\n' ' ')"; fi
    if RES=$(pose_check "$OUT/sab.sram" sabotage); then ok "$RES"; else bad "sabotage leg did not break clean check: $RES"; fi
else bad "skipping sabotage: no runner/cart"; fi

echo "== 6. Wasm SKEL_ANIM on/off size + no-skel cart on/off"
restore_cfg
trap - EXIT
( cd "$ROOT/runtime" && "$ZIG" build-exe src/wasm.zig -target wasm32-freestanding -mcpu=generic+simd128 -fno-entry -rdynamic -O ReleaseSmall -femit-bin="$OUT/lila_off.wasm" ) > "$OUT/wasm_off.build.log" 2>&1
if [ -s "$OUT/lila_on.wasm" ] && [ -s "$OUT/lila_off.wasm" ]; then
    SZ_ON=$(wc -c < "$OUT/lila_on.wasm"); SZ_OFF=$(wc -c < "$OUT/lila_off.wasm"); DELTA=$((SZ_ON - SZ_OFF))
    if [ "$SZ_OFF" -lt "$SZ_ON" ]; then ok "Wasm SKEL_ANIM on=$SZ_ON B off=$SZ_OFF B strip delta=${DELTA} B"; else bad "Wasm off ($SZ_OFF) not smaller than on ($SZ_ON)"; fi
    echo "   wasm on : $SZ_ON B sha256=$(sha256sum "$OUT/lila_on.wasm" | cut -d' ' -f1)"
    echo "   wasm off: $SZ_OFF B sha256=$(sha256sum "$OUT/lila_off.wasm" | cut -d' ' -f1)"
else bad "Wasm on/off build missing: $(tail -4 "$OUT/wasm_off.build.log")"; fi
if "$LILAC" build "$ROOT/tests/anim/anim_game.lila" -o "$OUT/no_skel.libyte" > "$OUT/nosk.build.log" 2>&1; then
    LILA_WASM="$OUT/lila_on.wasm" node scripts/phys_joints_wasm.mjs "$OUT/no_skel.libyte" 20 "$OUT/ns_on.sram" > "$OUT/ns_on.log" 2>&1
    LILA_WASM="$OUT/lila_off.wasm" node scripts/phys_joints_wasm.mjs "$OUT/no_skel.libyte" 20 "$OUT/ns_off.sram" > "$OUT/ns_off.log" 2>&1
    H_ON=$(grep -oE 'hash=0x[0-9A-Fa-f]+' "$OUT/ns_on.log" | sed 's/hash=//'); H_OFF=$(grep -oE 'hash=0x[0-9A-Fa-f]+' "$OUT/ns_off.log" | sed 's/hash=//')
    if [ -n "$H_ON" ] && [ "$H_ON" = "$H_OFF" ] && cmp -s "$OUT/ns_on.sram" "$OUT/ns_off.sram"; then
        ok "no-skel cart hash=$H_ON SRAM byte-identical with SKEL_ANIM on and off"
    else bad "no-skel cart differs on/off: on=$H_ON off=$H_OFF"; fi
else bad "no-skel cart build failed"; fi

echo "== 7. timing: 5 native runs, median with spread"
if [ -x "$OUT/runner_skel" ] && [ -s "$OUT/blend.libyte" ]; then
    python3 - "$OUT/runner_skel" "$OUT/blend.libyte" "$OUT" <<'PY'
import subprocess, sys, time, statistics
exe, cart, cwd = sys.argv[1], sys.argv[2], sys.argv[3]
ts = []
for i in range(5):
    t0 = time.perf_counter()
    subprocess.run([exe, cart, "--noauto", "--no-audio", "--frames", "400", "--sram", f"tm{i}.bin", "--state-hash-abi"], cwd=cwd, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, check=True)
    ts.append((time.perf_counter() - t0) * 1000.0)
print("   ms:", " ".join(f"{x:.2f}" for x in ts))
print(f"   median={statistics.median(ts):.2f} ms spread={max(ts)-min(ts):.2f} ms (min={min(ts):.2f} max={max(ts):.2f})")
PY
    [ $? -eq 0 ] && ok "timing recorded (5 runs, median + spread)" || bad "timing leg failed"
else bad "skipping timing"; fi

echo "RESULT: $PASS pass, $FAIL fail"
[ "$FAIL" -eq 0 ]
