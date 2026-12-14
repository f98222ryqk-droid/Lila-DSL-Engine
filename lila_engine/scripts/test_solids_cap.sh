#!/usr/bin/env bash
# scripts/test_solids_cap.sh — Q8 gate: the flat solids list's cap.
#
# The list lives in runtime/src/engine.zig: `MaxSolids` entries of
# {x,y,w,h,rise} rebuilt every frame. v97 raised it 256 -> 1024 (a 300-plate
# scene used to lose its 257th..300th solids with NO message and exit 0) and
# made going over it a NAMED refusal: the frame stops before the dropped
# solids are used, and the runner exits 5.
#
# This gate proves, in one run:
#   0. CORRUPTION FIRST: `--max-solids 1` on the 300-plate demo (a cart that
#      passes at the real cap) must FAIL BY NAME and say "300 solids
#      requested, cap 1". The override is asserted to have landed (its DIAG
#      line) before the run, so the leg cannot pass vacuously.
#   1. the 300-plate demo: exit 0, and the ray reaches the LAST entry
#      (hit=299). With MaxSolids 256 this same cart printed hit=-1: silent loss.
#   2. exactly at the cap (1024 solids, two full 512-slot types): exit 0, no
#      latch, no spawn denied.
#   3. one over the cap (1025 solids): exit 5 and the message names the list,
#      the count requested and the cap.
#   4. the demo at an overridden cap of exactly 300: exit 0, hit=299 — the
#      boundary is inclusive.
#
#   LILA_GATE_TMP=/path/you/own scripts/test_solids_cap.sh
set -u

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT" || exit 2
LILAC="$ROOT/compiler/target/release/lilac"
RUNNER="$ROOT/runtime/runner"
OUT="${LILA_GATE_TMP:-$ROOT/build/solids_cap}"
DEMO="$ROOT/demo/solids_cap.lila"
mkdir -p "$OUT" || exit 2

fail=0
checks=0
bad() { echo "FAIL: $*"; fail=1; }
ok() { checks=$((checks + 1)); echo "  ok   $*"; }

[ -x "$LILAC" ] || { echo "error: no lilac at $LILAC" >&2; exit 2; }
[ -x "$RUNNER" ] || { echo "error: no runner at $RUNNER (bash scripts/build_engine.sh mem_mb=2)" >&2; exit 2; }
command -v python3 >/dev/null 2>&1 || { echo "error: this gate generates its carts with python3" >&2; exit 2; }

# at-cap / over-cap carts: 512 entities per type is the per-type cap, so the
# counts come from several types. The spawns are spread over FRAMES (32 per
# call) because a statement spawn leaves a cell on the interpreter's value
# stack — one call can leave at most 512 cells (Q8c), so a 1024-spawn init
# would be refused by that law before the solids list is ever full.
python3 - "$OUT" <<'PY'
import sys
out = sys.argv[1]
hdr = 'game { title: "SOLIDS"  width: 320  height: 240  wrap: false  capacity { entities: 512 } }'
# one 32-spawn block per frame, types switched by the running count
def cart(path, want):
    L = [hdr,
         'entity W0 { x: fixed  y: fixed  vx: fixed  vy: fixed }',
         'entity W1 { x: fixed  y: fixed  vx: fixed  vy: fixed }',
         'entity W2 { x: fixed  y: fixed  vx: fixed  vy: fixed }',
         'global { made: u16 = 0 }',
         'fn update() {',
         '  for (k: 0..32) {',
         '    if (made < 512) { spawn W0 { x: fixed(made), y: 200.0, vx: 0.0, vy: 0.0, size: 1, 1, solid: true }; made += 1; }',
         '    else if (made < 1024) { spawn W1 { x: fixed(made), y: 200.0, vx: 0.0, vy: 0.0, size: 1, 1, solid: true }; made += 1; }',
         '    else if (made < %d) { spawn W2 { x: fixed(made), y: 200.0, vx: 0.0, vy: 0.0, size: 1, 1, solid: true }; made += 1; }' % want,
         '  }',
         '}',
         'fn draw() { }', '']
    open(path, 'w').write('\n'.join(L))

cart(out + '/cap_1024.lila', 1024)   # exactly the cap
cart(out + '/cap_1025.lila', 1025)   # one over
PY
[ -f "$OUT/cap_1024.lila" ] && [ -f "$OUT/cap_1025.lila" ] || { echo "FAIL: cart generation"; exit 1; }
echo "  gen  carts: cap_1024.lila (1024 solids), cap_1025.lila (1025 solids)"

build() { # cart.lila -> libyte, exit code
    "$LILAC" build "$1" -o "$2" > "$2.build.log" 2>&1
}
run() { # libyte, extra args... -> log; echoes the exit code
    local cart="$1"; shift
    ( cd "$OUT" && "$RUNNER" "$cart" --frames 40 --probe --noauto "$@" ) > "$cart.run.log" 2>&1
    echo $?
}

echo "== 0. corruption: the check must have teeth"
build "$DEMO" "$OUT/demo.libyte" || { echo "FAIL: demo build"; exit 1; }
rc=$(run "$OUT/demo.libyte" --max-solids 1)
if grep -q "DIAG: solids cap overridden to 1" "$OUT/demo.libyte.run.log"; then
    ok "sabotage landed: $(grep -o 'DIAG: solids cap overridden to [0-9]*[^)]*' "$OUT/demo.libyte.run.log" | head -1)"
else
    bad "the --max-solids lever did not land — the leg would be vacuous"
fi
if [ "$rc" -ne 5 ]; then
    bad "cap 1 on a 300-solid cart exited $rc, expected 5"
elif ! grep -q "solids list: OVERFLOW latched (300 solids requested, cap 1)" "$OUT/demo.libyte.run.log"; then
    bad "the refusal did not name the list and the counts: $(grep -i overflow "$OUT/demo.libyte.run.log" | head -1)"
else
    ok "cap 1 -> exit 5: $(grep -o 'solids list: OVERFLOW latched ([^)]*)' "$OUT/demo.libyte.run.log" | head -1)"
fi

echo "== 1. 300 plates: the 300th solid is in the list (the v97 payoff)"
rc=$(run "$OUT/demo.libyte")
[ "$rc" -eq 0 ] && ok "exit 0" || bad "exit $rc: $(tail -1 "$OUT/demo.libyte.run.log")"
line="$(grep -E '^ray: ' "$OUT/demo.libyte.run.log" | head -1)"
if [ "$line" = "ray: slot=0 hit=299 dist=100 o=(0,0) d=(1,0) max=120" ]; then
    ok "the ray reaches the LAST entry: $line"
else
    bad "the ray did not reach entry 300 (a dropped solid is silent): ${line:-<no ray line>}"
fi
grep -q "OVERFLOW" "$OUT/demo.libyte.run.log" && bad "the 300-solid cart latched an overflow" || ok "no overflow latch"

echo "== 2. exactly at the cap (1024 solids)"
build "$OUT/cap_1024.lila" "$OUT/cap_1024.libyte" || { bad "cap_1024 build"; rc=99; }
rc=$(run "$OUT/cap_1024.libyte")
[ "$rc" -eq 0 ] && ok "exit 0 at the cap" || bad "exit $rc at the cap: $(tail -1 "$OUT/cap_1024.libyte.run.log")"
grep -q "0 spawns denied" "$OUT/cap_1024.libyte.run.log" \
    && ok "0 spawns denied (all 1024 plates really exist)" \
    || bad "the at-cap cart denied spawns: $(grep -i 'denied' "$OUT/cap_1024.libyte.run.log" | head -1)"
grep -q "OVERFLOW" "$OUT/cap_1024.libyte.run.log" && bad "the at-cap cart latched an overflow" || ok "no latch at exactly 1024"

echo "== 3. one over the cap (1025 solids)"
build "$OUT/cap_1025.lila" "$OUT/cap_1025.libyte" || { bad "cap_1025 build"; rc=99; }
rc=$(run "$OUT/cap_1025.libyte")
[ "$rc" -eq 5 ] && ok "exit 5" || bad "exit $rc, expected 5: $(tail -1 "$OUT/cap_1025.libyte.run.log")"
grep -q "solids list: OVERFLOW latched (1025 solids requested, cap 1024)" "$OUT/cap_1025.libyte.run.log" \
    && ok "named: $(grep -o 'solids list: OVERFLOW latched ([^)]*)' "$OUT/cap_1025.libyte.run.log" | head -1)" \
    || bad "the over-cap refusal is not by name: $(grep -i overflow "$OUT/cap_1025.libyte.run.log" | head -1)"

echo "== 4. the boundary is inclusive (the demo at a cap of exactly 300)"
rc=$(run "$OUT/demo.libyte" --max-solids 300)
[ "$rc" -eq 0 ] && ok "exit 0 at cap 300" || bad "exit $rc at cap 300: $(tail -1 "$OUT/demo.libyte.run.log")"
grep -q "ray: slot=0 hit=299" "$OUT/demo.libyte.run.log" && ok "hit=299 at cap 300" \
    || bad "no hit at cap 300: $(grep -E '^ray: ' "$OUT/demo.libyte.run.log" | head -1)"

echo
if [ "$fail" -ne 0 ]; then
    echo "solids cap gate: FAIL"; exit 1
fi
echo "solids cap gate: ALL GREEN ($checks checks)"; exit 0
