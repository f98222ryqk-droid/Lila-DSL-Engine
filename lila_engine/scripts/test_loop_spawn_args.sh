#!/usr/bin/env bash
# scripts/test_loop_spawn_args.sh — Q8c: a spawn's arguments after a long loop.
#
# The defect: a statement `spawn` leaves its result (the handle) on the
# interpreter's value stack — the per-statement OP_DROP is parked because the
# state hash covers the decoded CODE region, so one inserted instruction moves
# the golden. A loop therefore grows the stack by ONE cell per iteration; at
# 512 cells `push` refused NEW values in silence, and the next spawn read cells
# nobody wrote. Measured before the fix: 512 iterations + a probe spawn with
# `ray: 11, 22, 1, 0, 120` printed `o=(503,504) d=(511,1) max=1`, exit 0.
#
# The fix: the value stack is a NAMED limit. `push` latches the first refusal
# (c.stack_overflow), `engine.frame()` stops before physics and draw, and the
# runner prints one line and exits 6. No cart can run on dropped values.
#
# This gate proves, in one run:
#   0. CORRUPTION FIRST: `--stack-cap 4` on a cart that passes must fail by
#      name ("full at 4 of 512 cells"), with its own DIAG line asserted first.
#   1. 300 iterations: exit 0 and the exact authored ray line (unchanged).
#   2. 501 iterations: exit 0 and the same exact line — the last count that
#      fits for an 11-cell probe spawn (peak 512).
#   3. 502, 511, 512, 513: exit 6, the named line, and NO ray line at all (the
#      garbage values are never printed, never drawn).
#   4. demo/loop_spawn_args.lila (512): exit 6 and the same named line.
#
#   LILA_GATE_TMP=/path/you/own scripts/test_loop_spawn_args.sh
set -u

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT" || exit 2
LILAC="$ROOT/compiler/target/release/lilac"
RUNNER="$ROOT/runtime/runner"
OUT="${LILA_GATE_TMP:-$ROOT/build/loop_spawn_args}"
DEMO="$ROOT/demo/loop_spawn_args.lila"
mkdir -p "$OUT" || exit 2

EXACT='ray: slot=0 hit=-1 dist=-1 o=(11,22) d=(1,0) max=120'
NAMED='stack: OVERFLOW latched (value stack full at 512 of 512 cells)'
NOMSG='a statement spawn leaves its handle cell on the stack'

fail=0
checks=0
bad() { echo "FAIL: $*"; fail=1; }
ok() { checks=$((checks + 1)); echo "  ok   $*"; }

[ -x "$LILAC" ] || { echo "error: no lilac at $LILAC" >&2; exit 2; }
[ -x "$RUNNER" ] || { echo "error: no runner at $RUNNER (bash scripts/build_engine.sh mem_mb=2)" >&2; exit 2; }
command -v python3 >/dev/null 2>&1 || { echo "error: python3 is required" >&2; exit 2; }

# One cart shape at any iteration count: N spawns in a loop, then one Probe
# whose ray cells are the sentinels the tray reads.
python3 - "$OUT" <<'PY'
import sys
out = sys.argv[1]
tpl = """// loop_spawn_args: %d iterations, then one probe spawn
game { title: "LOOP-SPAWN"  width: 320  height: 240  wrap: false  capacity { entities: 512 } }
entity Wall  { x: fixed  y: fixed  vx: fixed  vy: fixed }
entity Probe { x: fixed  y: fixed  vx: fixed  vy: fixed }
fn init() {
  for (i: 0..%d) { spawn Wall { x: fixed(i), y: 200.0, vx: 0.0, vy: 0.0, size: 1, 1, solid: true }; }
  spawn Probe { x: 11.0, y: 22.0, vx: 0.0, vy: 0.0, size: 1, 1, ray: 11, 22, 1, 0, 120 };
}
fn update() { }
fn draw() { }
"""
for n in (300, 501, 502, 511, 512, 513):
    open('%s/ls%d.lila' % (out, n), 'w').write(tpl % (n, n))
PY

build() { "$LILAC" build "$1" -o "$2" > "$2.build.log" 2>&1; }
run() { # libyte, tag, extra args... -> prints the exit code
    local cart="$1" tag="$2"; shift 2
    ( cd "$OUT" && "$RUNNER" "$cart" --frames 1 --probe --noauto "$@" ) > "$OUT/$tag.log" 2>&1
    echo $?
}

for n in 300 501 502 511 512 513; do
    build "$OUT/ls$n.lila" "$OUT/ls$n.libyte" || { echo "FAIL: build ls$n"; exit 1; }
done
ok "6 carts built (300/501/502/511/512/513 iterations)"

echo "== 0. corruption: the refusal must have teeth"
rc=$(run "$OUT/ls501.libyte" lev --stack-cap 4)
if grep -q "DIAG: value stack capped at 4 cells" "$OUT/lev.log"; then
    ok "sabotage landed: $(grep -o 'DIAG: value stack capped at [0-9]* cells' "$OUT/lev.log" | head -1)"
else
    bad "the --stack-cap lever did not land — the leg would be vacuous"
fi
if [ "$rc" -ne 6 ]; then
    bad "cap 4 on a passing cart exited $rc, expected 6"
elif ! grep -qF 'stack: OVERFLOW latched (value stack full at 4 of 512 cells)' "$OUT/lev.log"; then
    bad "the refusal did not name the cap: $(grep -E '^stack: ' "$OUT/lev.log" | head -1)"
else
    ok "cap 4 -> exit 6, named"
fi

echo "== 1. under the cap: the authored line comes back exactly"
for n in 300 501; do
    rc=$(run "$OUT/ls$n.libyte" "ok$n")
    [ "$rc" -eq 0 ] && ok "$n iterations: exit 0" || bad "$n iterations: exit $rc ($(tail -1 "$OUT/ok$n.log"))"
    line="$(grep -E '^ray: ' "$OUT/ok$n.log" | head -1)"
    [ "$line" = "$EXACT" ] && ok "$n iterations: $line" \
        || bad "$n iterations: ray line '${line:-<none>}', expected '$EXACT'"
    grep -q "OVERFLOW" "$OUT/ok$n.log" && bad "$n iterations latched an overflow" || true
done

echo "== 2. over the cap: refused by name, and no ray line at all"
for n in 502 511 512 513; do
    rc=$(run "$OUT/ls$n.libyte" "over$n")
    [ "$rc" -eq 6 ] && ok "$n iterations: exit 6" || bad "$n iterations: exit $rc, expected 6"
    if grep -qF "$NAMED" "$OUT/over$n.log" && grep -qF "$NOMSG" "$OUT/over$n.log"; then
        ok "$n iterations: named ($(grep -o 'full at 512 of 512 cells' "$OUT/over$n.log" | head -1))"
    else
        bad "$n iterations: the refusal is not by name: $(grep -E '^stack: ' "$OUT/over$n.log" | head -1)"
    fi
    if grep -qE '^ray: ' "$OUT/over$n.log"; then
        bad "$n iterations printed a ray line built from dropped cells: $(grep -E '^ray: ' "$OUT/over$n.log" | head -1)"
    else
        ok "$n iterations: no ray line (no wrong values printed)"
    fi
done

echo "== 3. the demo cart"
build "$DEMO" "$OUT/demo.libyte" || { bad "demo build"; }
rc=$(run "$OUT/demo.libyte" demo)
[ "$rc" -eq 6 ] && ok "demo (512 iterations): exit 6" || bad "demo: exit $rc, expected 6"
grep -qF "$NAMED" "$OUT/demo.log" && ok "demo: named" || bad "demo: not named: $(tail -1 "$OUT/demo.log")"

echo
if [ "$fail" -ne 0 ]; then
    echo "loop spawn args gate: FAIL"; exit 1
fi
echo "loop spawn args gate: ALL GREEN ($checks checks)"; exit 0
