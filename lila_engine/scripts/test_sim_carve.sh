#!/usr/bin/env bash
# scripts/test_sim_carve.sh — v1.0 release slice S1 gate.
#
# Proves the SimArena carve (CODE/EXTRA/STREAM/SPATIAL_GRID/TRANSIENTS
# permanently in OutArena):
#   1. the layout suite passes (in-image regions + out-of-image sections)
#   2. the carve suite passes: writes to all five sections never move
#      stateHash / stateHashLegacy; only SimArena[0..sim_used) is hashed
#   3. the state gate passes against the re-blessed goldens
#   4. sabotage legs: patching a temporary runtime copy so any of CODE,
#      EXTRA, STREAM, SPATIAL_GRID or TRANSIENTS is folded into the hashed
#      span prints "SABOTAGE ... landed" and makes scripts/test_state_gate.sh
#      FAIL (proves the carve is real)
#
# Usage: scripts/test_sim_carve.sh
set -uo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT" || exit 2
ZIG="${ZIG:-$HOME/.local/zig/zig}"
LILAC="${LILAC:-$ROOT/compiler/target/release/lilac}"
RUNNER="${RUNNER:-$ROOT/runtime/runner}"
OUT="${LILA_GATE_TMP:-${TMPDIR:-/tmp}/lila_sim_carve_gate}"
mkdir -p "$OUT"; export TMPDIR="$OUT/tmp"; mkdir -p "$TMPDIR"
fail=0
ok()  { echo "  ok   $*"; }
bad() { echo "  FAIL $*"; fail=1; }

[ -x "$ZIG" ] || { echo "FAIL: no zig at $ZIG"; exit 2; }
[ -x "$LILAC" ] || { echo "FAIL: no lilac at $LILAC"; exit 2; }
[ -x "$RUNNER" ] || { echo "FAIL: no runner at $RUNNER"; exit 2; }

echo "== 1. layout suite"
if ( cd "$ROOT/runtime" && "$ZIG" test src/test_layout.zig ) >"$OUT/layout.log" 2>&1; then
    ok "layout suite"
else
    bad "layout suite"; tail -12 "$OUT/layout.log"
fi

cart="$OUT/sab_cart.libyte"
"$LILAC" build "$ROOT/demo/micro.lila" -o "$cart" >/dev/null 2>&1 \
    || { bad "cannot build probe cart"; exit 1; }

echo "== 2. carve suite (write invariance + hash boundary)"
if ( cd "$ROOT/runtime" && LILA_CARVE_CART="$cart" "$ZIG" test src/test_sim_carve.zig -lc ) >"$OUT/carve.log" 2>&1; then
    n="$(grep -c '\.\.\.OK$' "$OUT/carve.log" 2>/dev/null || echo 0)"
    ok "carve suite ($n tests)"
else
    bad "carve suite"; tail -20 "$OUT/carve.log"
fi

echo "== 3. state gate against renewed goldens"
if bash scripts/test_state_gate.sh >"$OUT/state.log" 2>&1; then
    ok "$(grep -m1 'PASS: 90 hashes' "$OUT/state.log")"
    ok "$(grep -m1 'PASS: 9 snapshot hashes' "$OUT/state.log")"
else
    bad "state gate"; tail -8 "$OUT/state.log"
fi

echo "== 4. sabotage legs: leave CODE/EXTRA/STREAM/SPATIAL_GRID/TRANSIENTS inside the hashed span"

for sec in code extra stream spatial_grid transients; do
    SEC="$(echo "$sec" | tr a-z A-Z)"
    dir="$OUT/sab_$sec"
    rm -rf "$dir"; mkdir -p "$dir"
    cp -r "$ROOT/runtime/src" "$dir/src"
    if ! python3 - "$dir/src/timetravel.zig" "$dir/src/loader.zig" "$sec" "$SEC" <<'PY'
import sys
tt_path, ld_path, sec, SEC = sys.argv[1:5]
t = open(tt_path).read()
old = """    const l1 = activeL1();
    var g: u32 = 0;
    while (g < l1) : (g += 1) h.update(std.mem.asBytes(&c.l1_hash[g]));
    const s = readScalars();"""
new = """    const l1 = activeL1();
    var g: u32 = 0;
    while (g < l1) : (g += 1) h.update(std.mem.asBytes(&c.l1_hash[g]));
    // SABOTAGE: leave %s inside the hashed span
    {
        var sab_buf: [64]u8 = undefined;
        @import("out_arena.zig").get(.%s, 0, &sab_buf) catch {};
        h.update(&sab_buf);
    }
    const s = readScalars();""" % (SEC, sec)
if old not in t:
    sys.exit("could not patch timetravel.zig")
open(tt_path, "w").write(t.replace(old, new, 1))
l = open(ld_path).read()
old2 = """    layout.installLegacy();
    return c.ERR_OK;"""
# code/extra/stream are already reserved by load; the two zero-length
# sections need a reserve + marker so the sabotage fold reads defined bytes
seed = ""
if sec in ("spatial_grid", "transients"):
    seed = """    {
        const oa = @import("out_arena.zig");
        oa.ensure(.%s, 64) catch {};
        const pat = [_]u8{ 0x5A, 0xA5, 0x55, 0xAA } ** 16;
        oa.put(.%s, 0, &pat) catch {};
    }
""" % (sec, sec)
new2 = """    %sstd.debug.print("SABOTAGE %s inside hashed span — landed\\n", .{});
    layout.installLegacy();
    return c.ERR_OK;""" % (seed, SEC)
if old2 not in l:
    sys.exit("could not patch loader.zig")
open(ld_path, "w").write(l.replace(old2, new2, 1))
PY
    then
        bad "sabotage $SEC patch did not apply"
        continue
    fi
    if ! ( cd "$dir" && "$ZIG" build-exe src/runner.zig -O ReleaseSafe -lc -femit-bin="$dir/runner" ) >"$OUT/sab_$sec.build.log" 2>&1; then
        bad "sabotage $SEC runner build failed"; tail -8 "$OUT/sab_$sec.build.log"; continue
    fi
    ( cd "$OUT" && "$dir/runner" "$cart" --frames 5 --no-audio --noauto ) >"$OUT/sab_$sec.run.log" 2>&1 || true
    landed="$(grep -m1 "SABOTAGE $SEC inside hashed span" "$OUT/sab_$sec.run.log" || true)"
    if [ -n "$landed" ]; then
        ok "$landed"
    else
        bad "sabotage $SEC did not print that it landed"
    fi
    if RUNNER="$dir/runner" LILAC="$LILAC" bash scripts/test_state_gate.sh >"$OUT/sab_$sec.gate.log" 2>&1; then
        bad "sabotage $SEC did not make test_state_gate.sh fail (vacuous carve)"
    else
        ok "sabotage $SEC: test_state_gate.sh failed as required"
    fi
done

echo
if [ "$fail" -ne 0 ]; then
    echo "FAIL: SimArena carve gate"; exit 1
fi
echo "PASS: SimArena carve — layout, write invariance, goldens, sabotage CODE/EXTRA/STREAM/SPATIAL_GRID/TRANSIENTS all green"
