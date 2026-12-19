#!/usr/bin/env bash
# scripts/test_out_arena.sh — v93 slice 2 gate (2a + 2b + 2c).
#
# Proves, in one run:
#   1. the OutArena reserve suite: mmap native, 64 KiB slab chain, hard cap
#   2. the runner builds
#   3. a cart pushes MORE than 25,000 vertices in ONE frame, with no drops
#   4. the last vertex reads back through the single accessor (overflow bytes)
#   5. the SimArena goldens did not move (90/90 + 9/9 via the state gate)
#   6. the wasm target still builds (its slab path is chosen at comptime)
#   7. no raw OutArena constant outside layout.zig / core.zig / test_layout.zig
#
#   LILA_GATE_TMP=/path/you/own scripts/test_out_arena.sh
set -u

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT" || exit 2
ZIG="${ZIG:-$HOME/.local/zig/zig}"
OUT="${LILA_GATE_TMP:-/tmp/lila_out_arena}"; mkdir -p "$OUT"; export OUT
LILAC="${LILAC:-$ROOT/compiler/target/release/lilac}"

fail=0
say() { echo "$@"; }
bad() { echo "FAIL: $*"; fail=1; }

# ---- 1. reserve suite (2b) ---------------------------------------------
say "== reserve suite"
( cd runtime && "$ZIG" test src/test_out_arena.zig ) >"$OUT/reserve.log" 2>&1 \
    || bad "reserve suite"
n_res="$(grep -c '\.\.\.OK$' "$OUT/reserve.log" 2>/dev/null || echo 0)"
[ "$n_res" -ge 4 ] || bad "reserve suite ran $n_res tests, want >= 4"
say "   reserve tests: $n_res"

# ---- 2. the runner builds (2a routing compiles) ------------------------
say "== build runner"
( cd runtime && "$ZIG" build-exe src/runner.zig -O ReleaseSafe -lc ) >"$OUT/build.log" 2>&1 \
    || { bad "runner build"; tail -5 "$OUT/build.log"; }
[ -x runtime/runner ] || bad "no runtime/runner"

# ---- 3 + 4. more than 25,000 vertices in ONE frame ---------------------
say "== 25k-vertex frame"
"$LILAC" build demo/out_arena_vert.lila -o "$OUT/v.libyte" >"$OUT/cart.log" 2>&1 \
    || { bad "cart build"; tail -3 "$OUT/cart.log"; }
( cd "$OUT" && "$ROOT/runtime/runner" v.libyte --frames 3 --probe ) >"$OUT/run.log" 2>&1 \
    || { bad "cart run"; tail -5 "$OUT/run.log"; }
line="$(grep -m1 '^outarena: ' "$OUT/run.log")"
say "   $line"
verts="$(echo "$line" | sed -n 's/.*verts=\([0-9]*\).*/\1/p')"
ovf="$(echo "$line" | sed -n 's/.*overflow_bytes=\([0-9]*\).*/\1/p')"
last="$(echo "$line" | sed -n 's/.*last=(\(-\?[0-9]*\),\(-\?[0-9]*\)).*/\1 \2/p')"
[ -n "$verts" ] || bad "no outarena line (probe missing)"
if [ -n "$verts" ]; then
    [ "$verts" -gt 25000 ] || bad "only $verts vertices in one frame, need > 25000"
    say "   measured vertices in one frame: $verts (window 6000, overflow bytes $ovf)"
fi
[ "${ovf:-0}" -gt 0 ] || bad "no overflow bytes: the 6000+ vertices did not reach STREAM"
[ "$last" = "3 4" ] || bad "last vertex read back as ($last), want (3 4)"
grep -q 'vertices dropped' "$OUT/run.log" && bad "vertex drops reported"

# ---- 5. the SimArena goldens did not move ------------------------------
say "== state goldens"
bash scripts/test_state_gate.sh >"$OUT/state.log" 2>&1 || bad "state gate"
grep -q 'PASS: 90 hashes' "$OUT/state.log" || bad "state hashes"
grep -q 'PASS: 9 snapshot hashes' "$OUT/state.log" || bad "snapshot hashes"
say "   $(grep -m1 'PASS: 90 hashes' "$OUT/state.log")"
say "   $(grep -m1 'PASS: 9 snapshot hashes' "$OUT/state.log")"

# ---- 6. the wasm target (slab path) builds -----------------------------
say "== wasm build"
( cd runtime && "$ZIG" build-exe src/wasm.zig -target wasm32-freestanding -mcpu=generic+simd128 -fno-entry \
    -rdynamic -O ReleaseSmall ) >"$OUT/wasm.log" 2>&1 \
    || { bad "wasm build"; tail -5 "$OUT/wasm.log"; }
[ -f runtime/wasm.wasm ] && say "   wasm: $(stat -c%s runtime/wasm.wasm) bytes"

# ---- 7. no raw OutArena constant outside the allowed files -------------
say "== raw constant guard"
hits="$(cd runtime && grep -rnE '\bADDR_(CODE|EXTRA|STREAM|GARR|EARR|META|DENSE|COLD|COLDGEN)\b' src --include='*.zig' \
    | grep -vE '^src/(layout|core|test_layout|lila_mosaic)\.zig:' || true)"
if [ -n "$hits" ]; then
    bad "a raw OutArena constant is used outside layout.zig:"
    echo "$hits" | sed 's/^/  /'
else
    say "   every OutArena access goes through layout.zig"
fi

echo ""
if [ "$fail" -ne 0 ]; then
    echo "FAIL: out-arena gate"
    exit 1
fi
echo "PASS: out-arena — $n_res reserve tests, $verts verts in one frame, goldens 90/90 + 9/9, wasm + guard green"
