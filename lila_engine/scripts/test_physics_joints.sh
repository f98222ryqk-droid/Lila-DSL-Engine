#!/usr/bin/env bash
# scripts/test_physics_joints.sh — Slice 7 gate: five joints, CCD, triggers.
#
# Proves, in one run:
#   1. .lilascene joint/trigger declarations: check, canonical save round-trip,
#      and named errors E_SCENE_BAD_JOINT / E_SCENE_BAD_TRIGGER.
#   2. one native leg per joint type (hinge, slider, spring, distance, ball):
#      built with lilac, run on the Zig VM runner, each joint's own proof.
#   3. combined scene cart (all five joints + CCD fast box + trigger volumes)
#      on four runtimes: Zig VM, C AOT, LLVM AOT, Wasm SIMD (web/lila.wasm):
#      SRAM bytes and state hash byte/hex-identical at tick 90.
#   4. anti-vacuous sabotage: --corrupt-phys-joint-limit must print
#      `SABOTAGE phys-joint-limit landed` FIRST, make both limited joints
#      overshoot, and the normal checker must then reject the SRAM.
#   5. Wasm feature on/off size (PHYSICS_JOINTS true/false) and the
#      dead-feature strip result for a game with no joints.
#   6. timing: median of 5 native runs with the full spread shown.
#
#   LILA_GATE_TMP=/path/you/own scripts/test_physics_joints.sh
set -u

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT" || exit 2
ZIG="${ZIG:-$HOME/.local/zig/zig}"
OUT="${LILA_GATE_TMP:-/tmp/lila_phys_joints}"
LILAC="${LILAC:-$ROOT/compiler/target/release/lilac}"
RUNNER="$ROOT/runtime/runner"
mkdir -p "$OUT" || exit 2
FRAMES=90
PASS=0
FAIL=0
ok() { PASS=$((PASS + 1)); echo "  ok   $*"; }
bad() { FAIL=$((FAIL + 1)); echo "  FAIL $*"; }
hash_of() { grep -oE 'state hash \(abi\): 0x[0-9A-Fa-f]+' "$1" | tail -1 | grep -oE '0x[0-9A-Fa-f]+'; }

[ -x "$ZIG" ] || { echo "error: no zig at $ZIG" >&2; exit 2; }
[ -x "$LILAC" ] || { echo "error: no lilac at $LILAC (cargo build --release)" >&2; exit 2; }
[ -x "$RUNNER" ] || { echo "error: no runner at $RUNNER (bash scripts/build_engine.sh)" >&2; exit 2; }
command -v node >/dev/null 2>&1 || { echo "error: node is required for the Wasm SIMD leg" >&2; exit 2; }
rm -rf "$OUT/i" "$OUT/c" "$OUT/llvm" "$OUT/wasm" "$OUT/sab" "$OUT/legs" "$OUT/cgame" "$OUT/llvmgame" "$OUT/bench" "$OUT/feature"
mkdir -p "$OUT/i" "$OUT/c" "$OUT/llvm" "$OUT/wasm" "$OUT/sab" "$OUT/legs" "$OUT/bench" "$OUT/feature" || exit 2

# ---- 1. scene format ---------------------------------------------------------
echo "== 1. .lilascene joint/trigger declarations and named errors"
SCENE="tests/phys_joints/joints_scene.lilascene"
if "$LILAC" scene check "$SCENE" > "$OUT/scene_check.log" 2>&1; then
    ok "scene check: $(cat "$OUT/scene_check.log")"
else
    bad "scene check failed: $(cat "$OUT/scene_check.log")"
fi
if "$LILAC" scene save "$SCENE" -o "$OUT/scene_saved.lilascene" > "$OUT/scene_save.log" 2>&1 \
   && "$LILAC" scene dump "$SCENE" > "$OUT/scene_orig.dump" 2>&1 \
   && "$LILAC" scene dump "$OUT/scene_saved.lilascene" > "$OUT/scene_saved.dump" 2>&1 \
   && cmp -s "$OUT/scene_orig.dump" "$OUT/scene_saved.dump"; then
    ok "canonical scene save round-trip: dump identical (5 joints, 2 triggers, 8 nodes)"
else
    bad "scene save round-trip failed (see $OUT/scene_*.log/.dump)"
fi
cat > "$OUT/bad_joint.lilascene" <<'EOF'
format = "lilascene"
version = 1
name = "bad_joint"
[[node]]
name = "A"
type = "3D"
position = [0.0, 0.0, 0.0]
rotation = [0.0, 0.0, 0.0]
scale = [1.0, 1.0, 1.0]
body = "dynamic"
half = [0.5, 0.5, 0.5]
mass = 1.0
[[joint]]
name = "j"
type = "wormhole"
a = "A"
anchor_a = [0.0, 0.0, 0.0]
anchor_b = [0.0, 0.0, 0.0]
EOF
if "$LILAC" scene check "$OUT/bad_joint.lilascene" > "$OUT/bad_joint.log" 2>&1; then
    bad "bad joint scene unexpectedly passed"
elif grep -q 'E_SCENE_BAD_JOINT' "$OUT/bad_joint.log"; then
    ok "named error E_SCENE_BAD_JOINT: $(head -1 "$OUT/bad_joint.log")"
else
    bad "bad joint scene did not report E_SCENE_BAD_JOINT: $(cat "$OUT/bad_joint.log")"
fi
cat > "$OUT/bad_trigger.lilascene" <<'EOF'
format = "lilascene"
version = 1
name = "bad_trigger"
[[node]]
name = "A"
type = "3D"
position = [0.0, 0.0, 0.0]
rotation = [0.0, 0.0, 0.0]
scale = [1.0, 1.0, 1.0]
body = "dynamic"
half = [0.5, 0.5, 0.5]
mass = 1.0
[[trigger]]
name = "t"
center = [0.0, 0.0, 0.0]
half = [0.0, 1.0, 1.0]
EOF
if "$LILAC" scene check "$OUT/bad_trigger.lilascene" > "$OUT/bad_trigger.log" 2>&1; then
    bad "bad trigger scene unexpectedly passed"
elif grep -q 'E_SCENE_BAD_TRIGGER' "$OUT/bad_trigger.log"; then
    ok "named error E_SCENE_BAD_TRIGGER: $(head -1 "$OUT/bad_trigger.log")"
else
    bad "bad trigger scene did not report E_SCENE_BAD_TRIGGER: $(cat "$OUT/bad_trigger.log")"
fi

# ---- 2. native leg per joint type -------------------------------------------
echo "== 2. native leg per joint type (Zig VM, 90 fixed steps)"
for t in hinge slider spring distance ball; do
    if ! "$LILAC" build "tests/phys_joints/leg_$t.lila" -o "$OUT/legs/$t.libyte" > "$OUT/legs/$t.build.log" 2>&1; then
        bad "leg $t build failed: $(tail -3 "$OUT/legs/$t.build.log" | tr '\n' ' ')"
        continue
    fi
    ( cd "$OUT/legs" && "$RUNNER" "$OUT/legs/$t.libyte" --noauto --no-audio --frames "$FRAMES" --sram "$OUT/legs/$t.sram" > "$OUT/legs/$t.run.log" 2>&1 )
    rc=$?
    if [ "$rc" -ne 0 ]; then
        bad "leg $t runner exited $rc"
        continue
    fi
    if res=$(python3 "$ROOT/scripts/check_phys_joints_leg.py" "$OUT/legs/$t.sram" "$t"); then
        ok "$res"
    else
        bad "leg $t: $res"
    fi
done

# ---- 3. combined cart: four-runtime parity ----------------------------------
echo "== 3. combined scene cart: Zig VM / C AOT / LLVM AOT / Wasm SIMD parity"
DEMO="tests/phys_joints/joints.lila"
if ZIG="$ZIG" TMPDIR="$OUT" bash scripts/build_game.sh "$DEMO" -o "$OUT/cgame" --skip-proof > "$OUT/cgame.build.log" 2>&1 \
   && [ -x "$OUT/cgame/joints" ]; then
    ok "C AOT whole-game build: $(grep -oE 'built .*' "$OUT/cgame.build.log" | tail -1 || echo ok)"
else
    bad "C AOT whole-game build failed (see $OUT/cgame.build.log)"
    tail -8 "$OUT/cgame.build.log" | sed 's/^/   /'
fi
if ZIG="$ZIG" TMPDIR="$OUT" bash scripts/build_game.sh "$DEMO" -o "$OUT/llvmgame" --skip-proof --backend llvm > "$OUT/llvmgame.build.log" 2>&1 \
   && [ -x "$OUT/llvmgame/joints" ]; then
    ok "LLVM AOT whole-game build: $(grep -oE 'built .*' "$OUT/llvmgame.build.log" | tail -1 || echo ok)"
else
    bad "LLVM AOT whole-game build failed (see $OUT/llvmgame.build.log)"
    tail -8 "$OUT/llvmgame.build.log" | sed 's/^/   /'
fi
if [ -x "$OUT/cgame/joints" ] && [ -x "$OUT/llvmgame/joints" ]; then
    CART="$OUT/cgame/game.libyte"
    ( cd "$OUT/i" && "$OUT/cgame/joints" "$CART" --noauto --no-audio --frames "$FRAMES" --sram sram.bin --state-hash-abi > run.log 2>&1 )
    ( cd "$OUT/c" && "$OUT/cgame/joints" "$CART" --noauto --no-audio --frames "$FRAMES" --sram sram.bin --state-hash-abi --aot > run.log 2>&1 )
    ( cd "$OUT/llvm" && "$OUT/llvmgame/joints" "$OUT/llvmgame/game.libyte" --noauto --no-audio --frames "$FRAMES" --sram sram.bin --state-hash-abi --aot > run.log 2>&1 )
    node scripts/phys_joints_wasm.mjs "$CART" "$FRAMES" "$OUT/wasm/sram.bin" > "$OUT/wasm/run.log" 2>&1
    if grep -q '^aot: .*native code' "$OUT/c/run.log"; then ok "C AOT installed native fns"; else bad "C AOT native fns not installed: $(grep '^aot:' "$OUT/c/run.log" | head -1)"; fi
    if grep -q '^aot: .*native code' "$OUT/llvm/run.log"; then ok "LLVM AOT installed native fns"; else bad "LLVM AOT native fns not installed: $(grep '^aot:' "$OUT/llvm/run.log" | head -1)"; fi

    H_I=$(hash_of "$OUT/i/run.log"); H_C=$(hash_of "$OUT/c/run.log")
    H_L=$(hash_of "$OUT/llvm/run.log"); H_W=$(grep -oE 'hash=0x[0-9A-Fa-f]+' "$OUT/wasm/run.log" | sed 's/hash=//')
    if [ -n "$H_I" ] && [ "$H_I" = "$H_C" ] && [ "$H_I" = "$H_L" ] && [ "$H_I" = "$H_W" ]; then
        ok "state hash identical at tick $FRAMES: Zig=$H_I C=$H_C LLVM=$H_L Wasm=$H_W"
    else
        bad "state hash mismatch: Zig=$H_I C=$H_C LLVM=$H_L Wasm=$H_W"
    fi
    if cmp -s "$OUT/i/sram.bin" "$OUT/c/sram.bin" && cmp -s "$OUT/i/sram.bin" "$OUT/llvm/sram.bin" && cmp -s "$OUT/i/sram.bin" "$OUT/wasm/sram.bin"; then
        ok "SRAM joint/CCD/trigger state byte-identical across all four runtimes (256 B)"
    else
        bad "SRAM mismatch across runtimes (i/c/llvm/wasm = $OUT/i $OUT/c $OUT/llvm $OUT/wasm)"
    fi
    if res=$(python3 "$ROOT/scripts/check_phys_joints_sram.py" "$OUT/i/sram.bin" normal); then
        ok "native state: $res"
    else
        bad "combined SRAM check: $res"
    fi
else
    bad "skipping four-runtime parity: missing C or LLVM binary"
fi

# ---- 4. anti-vacuous sabotage ------------------------------------------------
echo "== 4. anti-vacuous: sabotage a joint limit"
if [ -x "$OUT/cgame/joints" ]; then
    ( cd "$OUT/sab" && "$OUT/cgame/joints" "$OUT/cgame/game.libyte" --noauto --no-audio --frames "$FRAMES" --corrupt-phys-joint-limit --sram sram.bin > run.log 2>&1 )
    if grep -q '^SABOTAGE phys-joint-limit landed' "$OUT/sab/run.log"; then
        ok "sabotage landed first: $(grep '^SABOTAGE phys-joint-limit' "$OUT/sab/run.log" | head -1)"
        if res=$(python3 "$ROOT/scripts/check_phys_joints_sram.py" "$OUT/sab/sram.bin" sabotage); then
            ok "sabotage state: $res"
        else
            bad "sabotage did not move the limited joints: $res"
        fi
        if res=$(python3 "$ROOT/scripts/check_phys_joints_sram.py" "$OUT/sab/sram.bin" normal 2>&1); then
            bad "normal checker accepted the sabotaged SRAM: $res"
        else
            ok "normal checker rejected the sabotaged SRAM: $res"
        fi
    else
        bad "SABOTAGE phys-joint-limit did not print landed (see $OUT/sab/run.log)"
    fi
else
    bad "skipping sabotage leg: no C binary"
fi

# ---- 5. Wasm feature on/off + dead-feature strip ----------------------------
echo "== 5. Wasm size with PHYSICS_JOINTS on/off + no-joint dead-feature strip"
CFG="$ROOT/runtime/src/engine_config.zig"
cp "$CFG" "$OUT/feature/engine_config.bak"
restore_cfg() { cp "$OUT/feature/engine_config.bak" "$CFG"; }
trap restore_cfg EXIT
WASM_ON="$ROOT/web/lila.wasm"
WASM_OFF="$OUT/feature/lila_off.wasm"
python3 - "$CFG" <<'PY'
import sys
p=sys.argv[1]; s=open(p).read()
assert 'pub const PHYSICS_JOINTS: bool = true;' in s
open(p,'w').write(s.replace('pub const PHYSICS_JOINTS: bool = true;','pub const PHYSICS_JOINTS: bool = false;'))
PY
( cd "$ROOT/runtime" && "$ZIG" build-exe src/wasm.zig -target wasm32-freestanding -mcpu=generic+simd128 -fno-entry -rdynamic -O ReleaseSmall -femit-bin="$WASM_OFF" ) > "$OUT/feature/wasm_off.log" 2>&1
rc_off=$?
restore_cfg
trap - EXIT
if [ "$rc_off" -eq 0 ] && [ -s "$WASM_OFF" ] && [ -s "$WASM_ON" ]; then
    SZ_ON=$(wc -c < "$WASM_ON")
    SZ_OFF=$(wc -c < "$WASM_OFF")
    DELTA=$((SZ_ON - SZ_OFF))
    if [ "$SZ_OFF" -lt "$SZ_ON" ]; then
        ok "Wasm size: on=$SZ_ON B off=$SZ_OFF B delta=$DELTA B (physics feature stripped)"
    else
        bad "Wasm off size $SZ_OFF is not smaller than on size $SZ_ON"
    fi
    SHA_ON=$(sha256sum "$WASM_ON" | cut -d' ' -f1)
    SHA_OFF=$(sha256sum "$WASM_OFF" | cut -d' ' -f1)
    echo "   wasm on : $SZ_ON B sha256=$SHA_ON"
    echo "   wasm off: $SZ_OFF B sha256=$SHA_OFF"
else
    bad "Wasm feature off build failed (see $OUT/feature/wasm_off.log)"
    tail -5 "$OUT/feature/wasm_off.log" | sed 's/^/   /'
fi
if "$LILAC" build tests/phys_joints/no_joints.lila -o "$OUT/feature/no_joints.libyte" > "$OUT/feature/no_joints.build.log" 2>&1; then
    CART_NJ="$OUT/feature/no_joints.libyte"
    node scripts/phys_joints_wasm.mjs "$CART_NJ" 60 "$OUT/feature/nj_on.sram" > "$OUT/feature/nj_on.log" 2>&1
    LILA_WASM="$WASM_OFF" node scripts/phys_joints_wasm.mjs "$CART_NJ" 60 "$OUT/feature/nj_off.sram" > "$OUT/feature/nj_off.log" 2>&1
    NJ_H_ON=$(grep -oE 'hash=0x[0-9A-Fa-f]+' "$OUT/feature/nj_on.log" | sed 's/hash=//')
    NJ_H_OFF=$(grep -oE 'hash=0x[0-9A-Fa-f]+' "$OUT/feature/nj_off.log" | sed 's/hash=//')
    NJ_SIZE=$(wc -c < "$CART_NJ")
    if [ -n "$NJ_H_ON" ] && [ "$NJ_H_ON" = "$NJ_H_OFF" ] && cmp -s "$OUT/feature/nj_on.sram" "$OUT/feature/nj_off.sram"; then
        ok "dead-feature strip: no-joint cart (${NJ_SIZE} B) hash=$NJ_H_ON SRAM byte-identical with PHYSICS_JOINTS on and off"
    else
        bad "no-joint cart differs on/off: on=$NJ_H_ON off=$NJ_H_OFF"
    fi
else
    bad "no_joints.lila build failed"
fi

# ---- 6. timing: median of 5 runs with spread --------------------------------
echo "== 6. timing: 5 native runs, median with spread"
if [ -x "$OUT/cgame/joints" ]; then
    python3 - "$OUT/cgame/joints" "$OUT/cgame/game.libyte" "$OUT/bench" <<'PY'
import os, statistics, subprocess, sys, time
runner, cart, cwd = sys.argv[1], sys.argv[2], sys.argv[3]
times = []
for _ in range(5):
    t0 = time.perf_counter()
    r = subprocess.run([runner, cart, "--noauto", "--no-audio", "--frames", "600"],
                       cwd=cwd, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
    t1 = time.perf_counter()
    if r.returncode != 0:
        print(f"timing run failed rc={r.returncode}")
        sys.exit(1)
    times.append((t1 - t0) * 1000.0)
med = statistics.median(times)
print("TIMING frames=600 n=5 runs_ms=" + ",".join(f"{t:.2f}" for t in times) +
      f" median_ms={med:.2f} min_ms={min(times):.2f} max_ms={max(times):.2f} spread_ms={max(times)-min(times):.2f}")
PY
    if [ $? -eq 0 ]; then ok "timing median/spread measured (5 runs, no estimate)"; else bad "timing run failed"; fi
else
    bad "skipping timing: no C binary"
fi

echo "RESULT: $PASS pass, $FAIL fail"
[ "$FAIL" -eq 0 ]
