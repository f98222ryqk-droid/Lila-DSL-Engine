#!/usr/bin/env bash
# scripts/test_fmathex_speed.sh — F2a speed gate.
#
# Builds the native runner twice from the same tree in ReleaseSafe mode:
#   on  : runtime/src/engine_config.zig F2_KERNELS = true
#   off : temp copy with F2_KERNELS = false (std.math fallback)
# Both run the same demo/bench_fmathex.lila cart (f64+f32 sin/cos/exp/log/pow
# loop) in interleaved pairs (7 pairs x 200 frames by default). Prints the
# measured on/off median ratio and fails if it is worse than 4.0x; the target
# is within 3.0x of std.math. Same bench and runner mode as the F2 baseline.
set -u

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT" || exit 2
ZIG="${ZIG:-$HOME/.local/zig/zig}"
LILAC="${LILAC:-$ROOT/compiler/target/release/lilac}"
OUT="${LILA_GATE_TMP:-/tmp/lila_fmathex_speed_$$}"
rm -rf "$OUT"; mkdir -p "$OUT/cwd" "$OUT/zc_on" "$OUT/zc_off"

fail=0
bad() { echo "FAIL: $*"; fail=1; }
ok() { echo "   $*"; }

[ -x "$LILAC" ] || bad "lilac compiler missing at $LILAC"
[ -f demo/bench_fmathex.lila ] || bad "demo/bench_fmathex.lila missing"

echo "== building bench cart and ReleaseSafe on/off runners"
"$LILAC" build demo/bench_fmathex.lila -o "$OUT/bench_fmathex.libyte" >"$OUT/bench_build.log" 2>&1 \
    || { bad "cannot build bench cart"; tail -6 "$OUT/bench_build.log"; }

( cd runtime && "$ZIG" build-exe src/runner.zig -O ReleaseSafe -lc \
    --cache-dir "$OUT/zc_on" -femit-bin="$OUT/runner_on" ) >"$OUT/runner_on_build.log" 2>&1 \
    || { bad "cannot build F2 on runner"; tail -8 "$OUT/runner_on_build.log"; }

mkdir -p "$OUT/rt_off"
cp -r runtime/src "$OUT/rt_off/src"
sed -i 's/pub const F2_KERNELS: bool = true;/pub const F2_KERNELS: bool = false;/' "$OUT/rt_off/src/engine_config.zig"
if grep -q 'pub const F2_KERNELS: bool = false;' "$OUT/rt_off/src/engine_config.zig"; then
    ok "off runner source: F2_KERNELS=false landed (std.math fallback)"
else
    bad "could not flip F2_KERNELS off in temp runtime copy"
fi
if grep -q 'pub const F2_KERNELS: bool = true;' runtime/src/engine_config.zig; then
    ok "repo runtime still defaults F2_KERNELS=true (not modified)"
else
    bad "repo runtime engine_config.zig F2_KERNELS default changed"
fi
( cd "$OUT/rt_off" && "$ZIG" build-exe src/runner.zig -O ReleaseSafe -lc \
    --cache-dir "$OUT/zc_off" -femit-bin="$OUT/runner_off" ) >"$OUT/runner_off_build.log" 2>&1 \
    || { bad "cannot build F2 off runner"; tail -8 "$OUT/runner_off_build.log"; }

if [ "$fail" -eq 0 ]; then
    python3 scripts/fmathex_speed.py \
        --on-runner "$OUT/runner_on" --off-runner "$OUT/runner_off" \
        --cart "$OUT/bench_fmathex.libyte" \
        --frames "${FRAMES:-200}" --pairs "${PAIRS:-7}" >"$OUT/speed.log" 2>&1
    src=$?
    sed 's/^/   /' "$OUT/speed.log"
    if [ "$src" -eq 0 ] && grep -q 'SPEED_GATE_OK' "$OUT/speed.log"; then
        ok "speed gate passed (measured ratio printed above; fail bar 4.0x, target <=3.0x)"
    else
        bad "speed gate failed (rc=$src)"
    fi
fi

if [ "$fail" -eq 0 ]; then
    python3 scripts/fmathex_f32vsf64_speed.py \
        --runner "$OUT/runner_on" --lilac "$LILAC" --root "$ROOT" \
        --frames "${PAIR_FRAMES:-200}" --pairs "${PAIR_PAIRS:-5}" >"$OUT/speed_f32f64.log" 2>&1
    prc=$?
    sed 's/^/   /' "$OUT/speed_f32f64.log"
    if [ "$prc" -eq 0 ] && grep -q 'F32F64_SPEED_OK' "$OUT/speed_f32f64.log"; then
        ok "f32-vs-f64 per-op pairs passed (all 5 pairs listed above; fail bar 4.0x)"
    else
        bad "f32-vs-f64 per-op speed failed (rc=$prc)"
    fi
fi

echo "== anti-vacuous leg: slow f32 exp kernel must make f32-vs-f64 speed fail"
mkdir -p "$OUT/rt_sp_sab"
cp -r runtime/src "$OUT/rt_sp_sab/src"
python3 - "$OUT/rt_sp_sab/src/fmath32_explog.zig" <<'PY'
import sys
p=sys.argv[1]; s=open(p).read()
old='pub fn expF32(a: u32) u32 {\n    const ab = a & ABS_MASK;'
new='''pub fn expF32(a: u32) u32 {
    var sink: u32 = 0;
    const vp: *volatile u32 = &sink;
    var kk: u32 = 0;
    while (kk < 2000) : (kk += 1) { vp.* = vp.* *% 1664525 +% 1013904223; }
    if (sink == 0xDEADBEEF) return 0x7FC00000;
    const ab = a & ABS_MASK;'''
assert old in s; open(p,'w').write(s.replace(old,new,1))
PY
sp_landed=0; grep -q 'while (kk < 2000)' "$OUT/rt_sp_sab/src/fmath32_explog.zig" && sp_landed=1
( cd "$OUT/rt_sp_sab" && "$ZIG" build-exe src/runner.zig -O ReleaseSafe -lc \
    --cache-dir "$OUT/zc_sp_sab" -femit-bin="$OUT/runner_sp_sab" ) >"$OUT/runner_sp_sab_build.log" 2>&1
sp_build=$?
sp_rc=99
if [ "$sp_build" -eq 0 ]; then
    python3 scripts/fmathex_f32vsf64_speed.py \
        --runner "$OUT/runner_sp_sab" --lilac "$LILAC" --root "$ROOT" \
        --frames "${PAIR_FRAMES:-200}" --pairs "${PAIR_PAIRS:-5}" >"$OUT/speed_sp_sab.log" 2>&1
    sp_rc=$?
fi
if [ "$sp_landed" -eq 1 ] && [ "$sp_build" -eq 0 ] && [ "$sp_rc" -eq 1 ] \
    && grep -q 'F32F64_SPEED_FAIL op=exp' "$OUT/speed_sp_sab.log"; then
    ok "speed sabotage landed (2k volatile loop in f32 expF32) -> rc=1 F32F64_SPEED_FAIL op=exp"
    grep -E 'op=exp |F32F64_SPEED_FAIL' "$OUT/speed_sp_sab.log" | sed 's/^/       /'
else
    bad "speed sabotage leg: landed=$sp_landed build=$sp_build rc=$sp_rc (want 1) fail=$(grep -c F32F64_SPEED_FAIL "$OUT/speed_sp_sab.log")"
fi

echo ""
if [ "$fail" -ne 0 ]; then
    echo "FAIL: fmathex speed gate"
    exit 1
fi
echo "PASS: fmathex speed gate — interleaved ReleaseSafe pairs (on/off + f32-vs-f64 per op, all pairs listed), speed sabotage leg landed+killed (rc=1), fail bar 4.0x"
