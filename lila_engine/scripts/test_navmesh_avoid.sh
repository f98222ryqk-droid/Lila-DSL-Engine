#!/usr/bin/env bash
# scripts/test_navmesh_avoid.sh — Slice 8c gate: local NavMesh avoidance.
set -u

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT" || exit 2
ZIG="${ZIG:-$HOME/.local/zig/zig}"
OUT="${LILA_GATE_TMP:-/tmp/lila_navmesh_avoid}"
LILAC="${LILAC:-$ROOT/compiler/target/release/lilac}"
FIX="$ROOT/tests/navmesh"
CFG="$ROOT/runtime/src/engine_config.zig"
PROFILES="$ROOT/scripts/engine_profiles.sh"
FRAMES=400
MIN_GAP="0.5"
CONTACT="0.4"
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

sed -i 's/pub const NAVMESH: bool = false;/pub const NAVMESH: bool = true;/' "$CFG"
sed -i 's/P_navmesh=0/P_navmesh=1/g' "$PROFILES"

echo "== 1. build nav-on runner/Wasm and avoidance cart"
( cd "$ROOT/runtime" && "$ZIG" build-exe src/runner.zig -O ReleaseSafe -lc -femit-bin="$OUT/runner_nav" ) > "$OUT/runner.build.log" 2>&1
RC_RUN=$?
( cd "$ROOT/runtime" && "$ZIG" build-exe src/wasm.zig -target wasm32-freestanding -mcpu=generic+simd128 -fno-entry -rdynamic -O ReleaseSmall -femit-bin="$OUT/lila_on.wasm" ) > "$OUT/wasm_on.build.log" 2>&1
RC_WON=$?
[ "$RC_RUN" -eq 0 ] && [ -x "$OUT/runner_nav" ] || { bad "nav-on runner build failed: $(tail -4 "$OUT/runner.build.log")"; }
[ "$RC_WON" -eq 0 ] && [ -s "$OUT/lila_on.wasm" ] || { bad "nav-on wasm build failed: $(tail -4 "$OUT/wasm_on.build.log")"; }
if LILAC_NAVMESH=1 "$LILAC" build "$FIX/avoid.lila" -o "$OUT/avoid.libyte" > "$OUT/avoid.build.log" 2>&1; then
    ok "avoid cart built with nav_avoid_step()"
else
    bad "avoid cart build failed: $(tail -3 "$OUT/avoid.build.log" | tr '\n' ' ')"
fi

probe_check() { # logfile -> prints gap/out/goals; exit 0 if clean requirements pass
    python3 - "$1" "$MIN_GAP" "$CONTACT" "${2:-clean}" <<'PY'
import math, re, sys
log, min_gap, contact, mode = sys.argv[1], float(sys.argv[2]), float(sys.argv[3]), sys.argv[4]
lines = [l for l in open(log) if l.startswith('navprobe')]
assert lines, "no navprobe lines"
min_d = 1e9; min_f = -1; out_cells = 0; final = None
for l in lines:
    m = re.search(r'frame=(\d+) a0=\((-?\d+),(-?\d+)\) a1=\((-?\d+),(-?\d+)\)', l)
    assert m, l
    f = int(m.group(1)); x0, z0, x1, z1 = [int(m.group(i)) / 256.0 for i in range(2, 6)]
    d = math.hypot(x0 - x1, z0 - z1)
    if d < min_d: min_d, min_f = d, f
    if not (-10.0 <= x0 < 10.0 and -1.0 <= z0 < 1.0 and -10.0 <= x1 < 10.0 and -1.0 <= z1 < 1.0):
        out_cells += 1
    final = (x0, z0, x1, z1)
x0, z0, x1, z1 = final
reached = abs(x0 - 9.5) <= 0.02 and abs(z0) <= 0.02 and abs(x1 + 9.5) <= 0.02 and abs(z1) <= 0.02
if mode == "clean":
    assert out_cells == 0, f"{out_cells} frames left walkable cells"
    assert min_d >= min_gap, f"min gap {min_d:.4f} < {min_gap}"
    assert reached, f"agents did not reach goals: {final}"
    print(f"min_gap={min_d:.4f} at frame {min_f}; outside_walkable={out_cells}; final=({x0:.2f},{z0:.2f})/({x1:.2f},{z1:.2f})")
elif mode == "sabotage":
    assert min_d < contact or not reached, f"sabotage still passed clean condition: gap={min_d:.4f} reached={reached}"
    print(f"sabotaged min_gap={min_d:.4f} at frame {min_f}; reached={reached}; clean check FAILS as required")
PY
}

echo "== 2. clean corridor swap: gap, cell bounds, goal arrival"
if [ -x "$OUT/runner_nav" ]; then
    ( cd "$OUT" && "$OUT/runner_nav" "$OUT/avoid.libyte" --noauto --no-audio --frames "$FRAMES" --sram clean1.sram --state-hash-abi --nav-probe > clean_probe.log 2>&1 )
    if RES=$(probe_check "$OUT/clean_probe.log" clean); then
        ok "two agents pass without contact (min gap $MIN_GAP+): $RES"
    else
        bad "clean corridor swap failed: $RES"
    fi
    ( cd "$OUT" && "$OUT/runner_nav" "$OUT/avoid.libyte" --noauto --no-audio --frames "$FRAMES" --sram clean2.sram --state-hash-abi > clean2.log 2>&1 )
    H1=$(hash_of "$OUT/clean_probe.log" || true); H1=$(grep -oE 'state hash \(abi\): 0x[0-9A-Fa-f]+' "$OUT/clean_probe.log" | tail -1 | grep -oE '0x[0-9A-Fa-f]+')
    H2=$(hash_of "$OUT/clean2.log")
    if [ -n "$H1" ] && [ "$H1" = "$H2" ] && cmp -s "$OUT/clean1.sram" "$OUT/clean2.sram"; then
        ok "same run twice gives same state hash $H1 and identical SRAM"
    else
        bad "repeat run mismatch: $H1 vs $H2"
    fi
else
    bad "skipping clean run: no nav runner"
fi

echo "== 3. four-runtime parity at tick $FRAMES"
if LILAC_NAVMESH=1 ZIG="$ZIG" TMPDIR="$OUT" bash scripts/build_game.sh "$FIX/avoid.lila" -o "$OUT/cgame" --skip-proof > "$OUT/cgame.build.log" 2>&1 && [ -x "$OUT/cgame/avoid" ]; then
    ok "C AOT whole-game build"
else
    bad "C AOT build failed: $(tail -4 "$OUT/cgame.build.log" | tr '\n' ' ')"
fi
if LILAC_NAVMESH=1 ZIG="$ZIG" TMPDIR="$OUT" bash scripts/build_game.sh "$FIX/avoid.lila" -o "$OUT/llvmgame" --skip-proof --backend llvm > "$OUT/llvmgame.build.log" 2>&1 && [ -x "$OUT/llvmgame/avoid" ]; then
    ok "LLVM AOT whole-game build"
else
    bad "LLVM AOT build failed: $(tail -4 "$OUT/llvmgame.build.log" | tr '\n' ' ')"
fi
if [ -x "$OUT/cgame/avoid" ] && [ -x "$OUT/llvmgame/avoid" ]; then
    CART="$OUT/cgame/game.libyte"
    ( cd "$OUT" && "$OUT/cgame/avoid" "$CART" --noauto --no-audio --frames "$FRAMES" --sram sram_i.bin --state-hash-abi > run_i.log 2>&1 )
    ( cd "$OUT" && "$OUT/cgame/avoid" "$CART" --noauto --no-audio --frames "$FRAMES" --sram sram_c.bin --state-hash-abi --aot > run_c.log 2>&1 )
    ( cd "$OUT" && "$OUT/llvmgame/avoid" "$OUT/llvmgame/game.libyte" --noauto --no-audio --frames "$FRAMES" --sram sram_l.bin --state-hash-abi --aot > run_l.log 2>&1 )
    LILA_WASM="$OUT/lila_on.wasm" node scripts/phys_joints_wasm.mjs "$CART" "$FRAMES" "$OUT/sram_w.bin" > "$OUT/run_w.log" 2>&1
    grep -q '^aot: .*native code' "$OUT/run_c.log" && ok "C AOT installed native fns" || bad "C AOT native fns not installed"
    grep -q '^aot: .*native code' "$OUT/run_l.log" && ok "LLVM AOT installed native fns" || bad "LLVM AOT native fns not installed"
    H_I=$(hash_of "$OUT/run_i.log"); H_C=$(hash_of "$OUT/run_c.log"); H_L=$(hash_of "$OUT/run_l.log"); H_W=$(grep -oE 'hash=0x[0-9A-Fa-f]+' "$OUT/run_w.log" | sed 's/hash=//')
    if [ -n "$H_I" ] && [ "$H_I" = "$H_C" ] && [ "$H_I" = "$H_L" ] && [ "$H_I" = "$H_W" ]; then
        ok "state hash identical at tick $FRAMES: Zig=$H_I C=$H_C LLVM=$H_L Wasm=$H_W"
    else
        bad "state hash mismatch: Zig=$H_I C=$H_C LLVM=$H_L Wasm=$H_W"
    fi
    if cmp -s "$OUT/sram_i.bin" "$OUT/sram_c.bin" && cmp -s "$OUT/sram_i.bin" "$OUT/sram_l.bin" && cmp -s "$OUT/sram_i.bin" "$OUT/sram_w.bin"; then
        ok "position/path SRAM byte-identical across four runtimes (256 B)"
    else
        bad "SRAM mismatch across runtimes"
    fi
    python3 - "$OUT/sram_i.bin" <<'PY'
import struct, sys
b=open(sys.argv[1],'rb').read(); s=[struct.unpack_from('<i',b,i*4)[0] for i in range(9)]
assert s[0]==0 and s[1]==0 and s[2]==0 and s[3]==0, f"init/goal results {s[:4]}"
assert s[4]==0, f"nav_avoid_step result {s[4]}"
assert abs(s[5]-2432)<=5 and abs(s[6])<=5 and abs(s[7]+2432)<=5 and abs(s[8])<=5, f"final positions {s[5:9]}"
print(f"parity positions a0=({s[5]/256:.4f},{s[6]/256:.4f}) a1=({s[7]/256:.4f},{s[8]/256:.4f})")
PY
    if [ $? -eq 0 ]; then ok "four-runtime positions match goals (tolerance 0.02)"; else bad "four-runtime position check failed"; fi
else
    bad "skipping parity: missing C/LLVM binaries"
fi

echo "== 4. anti-vacuous: turn avoidance off, land before clean check fails"
if [ -x "$OUT/runner_nav" ]; then
    ( cd "$OUT" && "$OUT/runner_nav" "$OUT/avoid.libyte" --noauto --no-audio --frames "$FRAMES" --sram sab.sram --state-hash-abi --nav-probe --corrupt-nav-avoid > sab.log 2>&1 )
    SAB_LINE=$(grep '^SABOTAGE nav-avoid ' "$OUT/sab.log" | head -1)
    echo "   $SAB_LINE"
    if echo "$SAB_LINE" | grep -q 'SABOTAGE nav-avoid landed'; then
        ok "sabotage landed before path check: $SAB_LINE"
    else
        bad "sabotage did not land: $(cat "$OUT/sab.log" | tail -5)"
    fi
    if RES=$(probe_check "$OUT/sab.log" sabotage); then
        ok "$RES"
    else
        bad "sabotage leg did not break the clean two-agent condition: $RES"
    fi
else
    bad "skipping sabotage: no nav runner"
fi

echo "== 5. Wasm NAVMESH on/off size + no-nav cart on/off"
restore_cfg
trap - EXIT
( cd "$ROOT/runtime" && "$ZIG" build-exe src/wasm.zig -target wasm32-freestanding -mcpu=generic+simd128 -fno-entry -rdynamic -O ReleaseSmall -femit-bin="$OUT/lila_off.wasm" ) > "$OUT/wasm_off.build.log" 2>&1
RC_WOFF=$?
if [ "$RC_WOFF" -eq 0 ] && [ -s "$OUT/lila_off.wasm" ] && [ -s "$OUT/lila_on.wasm" ]; then
    SZ_ON=$(wc -c < "$OUT/lila_on.wasm"); SZ_OFF=$(wc -c < "$OUT/lila_off.wasm"); DELTA=$((SZ_ON - SZ_OFF))
    if [ "$SZ_OFF" -lt "$SZ_ON" ]; then ok "Wasm NAVMESH on=$SZ_ON B off=$SZ_OFF B strip delta=${DELTA} B"; else bad "Wasm off ($SZ_OFF) not smaller than on ($SZ_ON)"; fi
    echo "   wasm on : $SZ_ON B sha256=$(sha256sum "$OUT/lila_on.wasm" | cut -d' ' -f1)"
    echo "   wasm off: $SZ_OFF B sha256=$(sha256sum "$OUT/lila_off.wasm" | cut -d' ' -f1)"
else
    bad "Wasm NAVMESH off build failed: $(tail -4 "$OUT/wasm_off.build.log")"
fi
if "$LILAC" build "$FIX/no_nav.lila" -o "$OUT/no_nav.libyte" > "$OUT/no_nav.build.log" 2>&1; then
    LILA_WASM="$OUT/lila_on.wasm" node scripts/phys_joints_wasm.mjs "$OUT/no_nav.libyte" 60 "$OUT/nn_on.sram" > "$OUT/nn_on.log" 2>&1
    LILA_WASM="$OUT/lila_off.wasm" node scripts/phys_joints_wasm.mjs "$OUT/no_nav.libyte" 60 "$OUT/nn_off.sram" > "$OUT/nn_off.log" 2>&1
    H_ON=$(grep -oE 'hash=0x[0-9A-Fa-f]+' "$OUT/nn_on.log" | sed 's/hash=//'); H_OFF=$(grep -oE 'hash=0x[0-9A-Fa-f]+' "$OUT/nn_off.log" | sed 's/hash=//')
    if [ -n "$H_ON" ] && [ "$H_ON" = "$H_OFF" ] && cmp -s "$OUT/nn_on.sram" "$OUT/nn_off.sram"; then
        ok "no-nav cart hash=$H_ON SRAM byte-identical with NAVMESH on and off"
    else
        bad "no-nav cart differs on/off: on=$H_ON off=$H_OFF"
    fi
else
    bad "no_nav cart build failed"
fi

echo "== 6. timing: 5 native runs, median with spread"
if [ -x "$OUT/cgame/avoid" ]; then
    python3 - "$OUT/cgame/avoid" "$OUT/cgame/game.libyte" "$OUT" <<'PY'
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
else
    bad "skipping timing: no native avoid binary"
fi

echo "RESULT: $PASS pass, $FAIL fail"
[ "$FAIL" -eq 0 ]
