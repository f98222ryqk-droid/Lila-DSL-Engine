#!/usr/bin/env bash
# scripts/test_navmesh_path.sh — Slice 8b gate: runtime NavMesh path/follow.
set -u

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT" || exit 2
ZIG="${ZIG:-$HOME/.local/zig/zig}"
OUT="${LILA_GATE_TMP:-/tmp/lila_navmesh_path}"
LILAC="${LILAC:-$ROOT/compiler/target/release/lilac}"
FIX="$ROOT/tests/navmesh"
CFG="$ROOT/runtime/src/engine_config.zig"
PROFILES="$ROOT/scripts/engine_profiles.sh"
FRAMES=300
EXPECT_WP=2
TOL_Q8=3   # 3/256 = 0.0117 units (stated tolerance 0.01 plus rounding)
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

# ---- 1. compile-time nav_file load and knob error ---------------------------
echo "== 1. nav_file compile-time load + E_NAV_KNOB_OFF"
if LILAC_NAVMESH=1 "$LILAC" build "$FIX/path.lila" -o "$OUT/path.libyte" > "$OUT/path.build.log" 2>&1; then
    ok "nav_file loads .linav at compile time: $(grep -oE '[0-9]+ files' "$OUT/path.build.log" | tail -1)"
else
    bad "nav_file build failed: $(tail -3 "$OUT/path.build.log" | tr '\n' ' ')"
fi
if LILAC_NAVMESH=1 "$LILAC" build "$FIX/unreachable.lila" -o "$OUT/unreachable.libyte" > "$OUT/unr.build.log" 2>&1; then
    ok "unreachable cart built"
else
    bad "unreachable cart build failed"
fi
if env -u LILAC_NAVMESH "$LILAC" build "$FIX/path.lila" -o "$OUT/knob_off.libyte" > "$OUT/knob_off.log" 2>&1; then
    bad "nav_file with NAVMESH off unexpectedly built"
elif grep -q 'E_NAV_KNOB_OFF' "$OUT/knob_off.log"; then
    ok "NAVMESH off + nav_file -> E_NAV_KNOB_OFF: $(head -1 "$OUT/knob_off.log")"
else
    bad "nav_file knob-off did not report E_NAV_KNOB_OFF: $(cat "$OUT/knob_off.log")"
fi

# ---- build nav-on native runner and Wasm in OUT ----------------------------
sed -i 's/pub const NAVMESH: bool = false;/pub const NAVMESH: bool = true;/' "$CFG"
sed -i 's/P_navmesh=0/P_navmesh=1/g' "$PROFILES"
( cd "$ROOT/runtime" && "$ZIG" build-exe src/runner.zig -O ReleaseSafe -lc -femit-bin="$OUT/runner_nav" ) > "$OUT/runner.build.log" 2>&1
RC_RUN=$?
( cd "$ROOT/runtime" && "$ZIG" build-exe src/wasm.zig -target wasm32-freestanding -mcpu=generic+simd128 -fno-entry -rdynamic -O ReleaseSmall -femit-bin="$OUT/lila_on.wasm" ) > "$OUT/wasm_on.build.log" 2>&1
RC_WON=$?
[ "$RC_RUN" -eq 0 ] && [ -x "$OUT/runner_nav" ] || { bad "nav-on runner build failed: $(tail -5 "$OUT/runner.build.log")"; }
[ "$RC_WON" -eq 0 ] && [ -s "$OUT/lila_on.wasm" ] || { bad "nav-on wasm build failed: $(tail -5 "$OUT/wasm_on.build.log")"; }

# ---- 2. path around the 8a wall --------------------------------------------
echo "== 2. path around 8a wall, waypoint count, arrival tolerance"
if [ -x "$OUT/runner_nav" ]; then
    ( cd "$OUT" && "$OUT/runner_nav" "$OUT/path.libyte" --noauto --no-audio --frames "$FRAMES" --sram path.sram --state-hash-abi > path.run.log 2>&1 )
    python3 - "$OUT/path.sram" "$EXPECT_WP" "$TOL_Q8" <<'PY'
import struct, sys
b = open(sys.argv[1], 'rb').read()
s = [struct.unpack_from('<i', b, i*4)[0] for i in range(6)]
expect = int(sys.argv[2]); tol = int(sys.argv[3])
# slots: 0 init, 1 goal result, 2 path len, 3 wp index (Q8), 4 x (Q8), 5 z (Q8)
assert s[0] == 0, s
assert s[1] == 0, f"goal result {s[1]}"
assert s[2] == expect, f"waypoint count {s[2]} != {expect}"
assert abs(s[4] - 1152) <= tol and abs(s[5] - 1152) <= tol, f"pos {s[4]},{s[5]}"
print(f"path_len={s[2]} wp_index={s[3]/256:.2f} pos=({s[4]/256:.4f},{s[5]/256:.4f})")
PY
    if [ $? -eq 0 ]; then ok "path around wall has $EXPECT_WP waypoints; agent reaches goal (tolerance 0.01)"; else bad "path/arrival check failed"; fi
else
    bad "skipping path run: no nav runner"
fi

# ---- 3. unreachable goal returns named result, no hang ----------------------
echo "== 3. unreachable goal -> NAV_ERR_UNREACHABLE (-2), no hang"
if [ -x "$OUT/runner_nav" ]; then
    timeout 20 "$OUT/runner_nav" "$OUT/unreachable.libyte" --noauto --no-audio --frames 5 --sram "$OUT/unr.sram" --state-hash-abi > "$OUT/unr.run.log" 2>&1
    URC=$?
    if [ "$URC" -eq 124 ]; then
        bad "unreachable goal timed out (hang)"
    else
        python3 - "$OUT/unr.sram" <<'PY'
import struct, sys
b = open(sys.argv[1], 'rb').read()
r = struct.unpack_from('<i', b, 4)[0]
assert r == -2, f"result {r} != NAV_ERR_UNREACHABLE(-2)"
PY
        if [ $? -eq 0 ]; then ok "unreachable goal returned NAV_ERR_UNREACHABLE=-2 in bounded time (rc=$URC)"; else bad "unreachable named result check failed"; fi
    fi
else
    bad "skipping unreachable run: no nav runner"
fi

# ---- 4. anti-vacuous sabotage: block a needed cell --------------------------
echo "== 4. anti-vacuous: block needed cell before path check fails"
python3 - "$FIX/floor_wall.linav" "$OUT/sab.linav" <<'PY'
import struct, sys
src, dst = sys.argv[1], sys.argv[2]
b = bytearray(open(src, 'rb').read())
assert b[:4] == b'LINV'
pos = 4 + 4 + 4 + 4 + 8*6
n = struct.unpack_from('<I', b, pos)[0]; pos += 4
hit = False
for _ in range(n):
    col, row = struct.unpack_from('<II', b, pos)
    if col == 0 and row == 0:
        for k in range(4):
            struct.pack_into('<i', b, pos + 17 + k*4, -1)
        hit = True
        break
    pos += 33
assert hit, "start cell r=0 c=0 not found"
open(dst, 'wb').write(b)
print("SABOTAGE nav-block-cell landed r=0 c=0")
PY
python3 - "$OUT/sab.linav" <<'PY'
import struct, sys
b=open(sys.argv[1],'rb').read(); pos=4+4+4+4+8*6; n=struct.unpack_from('<I',b,pos)[0]; pos+=4
for _ in range(n):
    col,row=struct.unpack_from('<II',b,pos)
    if col==0 and row==0:
        links=struct.unpack_from('<4i',b,pos+17)
        assert links==(-1,-1,-1,-1), links
        break
    pos+=33
PY
if [ $? -eq 0 ]; then ok "sabotage landed: r=0 c=0 links=(-1,-1,-1,-1)"; else bad "sabotage did not land"; fi
LILAC_NAVMESH=1 "$LILAC" nav "$OUT/sab.linav" --dump > "$OUT/sab.dump" 2>&1
LILAC_NAVMESH=1 "$LILAC" nav "$FIX/floor_wall.linav" --dump > "$OUT/clean.dump" 2>&1
if ! cmp -s "$OUT/clean.dump" "$OUT/sab.dump"; then ok "sabotaged mesh dump differs from clean (sabotage non-vacuous)"; else bad "sabotaged dump identical"; fi
sed "s|nav_file \".*\"|nav_file \"$OUT/sab.linav\"|" "$FIX/path.lila" > "$OUT/path_sab.lila"
if LILAC_NAVMESH=1 "$LILAC" build "$OUT/path_sab.lila" -o "$OUT/path_sab.libyte" > "$OUT/path_sab.build.log" 2>&1 && [ -x "$OUT/runner_nav" ]; then
    ( cd "$OUT" && "$OUT/runner_nav" "$OUT/path_sab.libyte" --noauto --no-audio --frames "$FRAMES" --sram sab.sram --state-hash-abi > sab.run.log 2>&1 )
    python3 - "$OUT/sab.sram" "$EXPECT_WP" <<'PY'
import struct, sys
b=open(sys.argv[1],'rb').read(); s=[struct.unpack_from('<i',b,i*4)[0] for i in range(6)]
expect=int(sys.argv[2])
# The clean path check MUST fail on the sabotaged mesh.
assert not (s[1] == 0 and s[2] == expect), f"clean check still passed on sabotage: {s}"
assert s[1] == -2, f"unreachable named result missing: {s}"
print("sabotaged path check failed as required: result=-2 path_len=", s[2])
PY
    if [ $? -eq 0 ]; then ok "blocked cell made path check fail (NAV_ERR_UNREACHABLE=-2)"; else bad "sabotage path leg wrong"; fi
else
    bad "sabotage cart build/run failed"
fi

# ---- 5. four-runtime parity -------------------------------------------------
echo "== 5. Zig VM / C AOT / LLVM AOT / Wasm SIMD parity at tick $FRAMES"
if LILAC_NAVMESH=1 ZIG="$ZIG" TMPDIR="$OUT" bash scripts/build_game.sh "$FIX/path.lila" -o "$OUT/cgame" --skip-proof > "$OUT/cgame.build.log" 2>&1 && [ -x "$OUT/cgame/path" ]; then
    ok "C AOT whole-game build"
else
    bad "C AOT whole-game build failed: $(tail -4 "$OUT/cgame.build.log" | tr '\n' ' ')"
fi
if LILAC_NAVMESH=1 ZIG="$ZIG" TMPDIR="$OUT" bash scripts/build_game.sh "$FIX/path.lila" -o "$OUT/llvmgame" --skip-proof --backend llvm > "$OUT/llvmgame.build.log" 2>&1 && [ -x "$OUT/llvmgame/path" ]; then
    ok "LLVM AOT whole-game build"
else
    bad "LLVM AOT whole-game build failed: $(tail -4 "$OUT/llvmgame.build.log" | tr '\n' ' ')"
fi
if [ -x "$OUT/cgame/path" ] && [ -x "$OUT/llvmgame/path" ]; then
    CART="$OUT/cgame/game.libyte"
    ( cd "$OUT" && "$OUT/cgame/path" "$CART" --noauto --no-audio --frames "$FRAMES" --sram sram_i.bin --state-hash-abi > run_i.log 2>&1 )
    ( cd "$OUT" && "$OUT/cgame/path" "$CART" --noauto --no-audio --frames "$FRAMES" --sram sram_c.bin --state-hash-abi --aot > run_c.log 2>&1 )
    ( cd "$OUT" && "$OUT/llvmgame/path" "$OUT/llvmgame/game.libyte" --noauto --no-audio --frames "$FRAMES" --sram sram_l.bin --state-hash-abi --aot > run_l.log 2>&1 )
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
        ok "path/position SRAM byte-identical across four runtimes (256 B)"
    else
        bad "SRAM mismatch across runtimes"
    fi
    python3 - "$OUT/sram_i.bin" "$EXPECT_WP" "$TOL_Q8" <<'PY'
import struct, sys
b=open(sys.argv[1],'rb').read(); s=[struct.unpack_from('<i',b,i*4)[0] for i in range(6)]
expect=int(sys.argv[2]); tol=int(sys.argv[3])
assert s[1]==0 and s[2]==expect, s
assert abs(s[4]-1152)<=tol and abs(s[5]-1152)<=tol, s
print(f"parity path_len={s[2]} wp_index={s[3]/256:.2f} pos=({s[4]/256:.4f},{s[5]/256:.4f})")
PY
    if [ $? -eq 0 ]; then ok "four-runtime path, waypoint index and position match (tol 0.01)"; else bad "four-runtime path/position check failed"; fi
else
    bad "skipping parity: missing C/LLVM binaries"
fi

# ---- 6. Wasm on/off size, strip delta, no-nav cart on/off -------------------
echo "== 6. Wasm NAVMESH on/off size + strip delta + no-nav cart on/off"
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
    bad "Wasm NAVMESH off build failed: $(tail -5 "$OUT/wasm_off.build.log")"
fi
if "$LILAC" build "$FIX/no_nav.lila" -o "$OUT/no_nav.libyte" > "$OUT/no_nav.build.log" 2>&1; then
    LILA_WASM="$OUT/lila_on.wasm" node scripts/phys_joints_wasm.mjs "$OUT/no_nav.libyte" 60 "$OUT/nn_on.sram" > "$OUT/nn_on.log" 2>&1
    LILA_WASM="$OUT/lila_off.wasm" node scripts/phys_joints_wasm.mjs "$OUT/no_nav.libyte" 60 "$OUT/nn_off.sram" > "$OUT/nn_off.log" 2>&1
    H_ON=$(grep -oE 'hash=0x[0-9A-Fa-f]+' "$OUT/nn_on.log" | sed 's/hash=//')
    H_OFF=$(grep -oE 'hash=0x[0-9A-Fa-f]+' "$OUT/nn_off.log" | sed 's/hash=//')
    if [ -n "$H_ON" ] && [ "$H_ON" = "$H_OFF" ] && cmp -s "$OUT/nn_on.sram" "$OUT/nn_off.sram"; then
        ok "no-nav cart hash=$H_ON SRAM byte-identical with NAVMESH on and off"
    else
        bad "no-nav cart differs on/off: on=$H_ON off=$H_OFF"
    fi
else
    bad "no_nav cart build failed"
fi

# ---- 7. timing: median of 5 runs with spread --------------------------------
echo "== 7. timing: 5 native runs, median with spread"
if [ -x "$OUT/cgame/path" ]; then
    python3 - "$OUT/cgame/path" "$OUT/cgame/game.libyte" "$OUT" <<'PY'
import subprocess, sys, time, statistics
exe, cart, cwd = sys.argv[1], sys.argv[2], sys.argv[3]
ts = []
for i in range(5):
    t0 = time.perf_counter()
    subprocess.run([exe, cart, "--noauto", "--no-audio", "--frames", "300", "--sram", f"tm{i}.bin", "--state-hash-abi"], cwd=cwd, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, check=True)
    ts.append((time.perf_counter() - t0) * 1000.0)
print("   ms:", " ".join(f"{x:.2f}" for x in ts))
print(f"   median={statistics.median(ts):.2f} ms spread={max(ts)-min(ts):.2f} ms (min={min(ts):.2f} max={max(ts):.2f})")
PY
    [ $? -eq 0 ] && ok "timing recorded (5 runs, median + spread)" || bad "timing leg failed"
else
    bad "skipping timing: no native path binary"
fi

echo "RESULT: $PASS pass, $FAIL fail"
[ "$FAIL" -eq 0 ]
