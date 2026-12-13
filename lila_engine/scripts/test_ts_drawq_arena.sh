#!/usr/bin/env bash
# scripts/test_ts_drawq_arena.sh — render slice 3 gate (OP_DRAWQ through
# OutArena + the six spec kinds).
#
# Proves, in one run:
#   0. NON-VACUOUS FIRST: a corrupted row kind makes the run fail loudly
#      (exit non-zero), then the clean cart passes.
#   1. the trig reduction stays under 1e-6 at 5,000 and 10,000 radians
#      against the f64 reference (the state-hash ledger's worst case)
#   2. a cart streams MORE than 10,000 primitives in ONE frame into the
#      64 B spec row, and prints the count, the arena bytes and the
#      arena's row capacity (no fixed row ceiling)
#   3. stateHash() is bit-identical with and without those 10,002 rows —
#      the plane lives in the OutArena, never in c.mem
#   4. one primitive of each of the six spec kinds (sphere, glow, box,
#      cylinder, capsule, mesh) survives the .libyte round trip with its
#      kind intact (the DQPL v2 dump's per-row kind byte)
#
#   LILA_GATE_TMP=/path/you/own scripts/test_ts_drawq_arena.sh
set -u

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT" || exit 2
ZIG="${ZIG:-$HOME/.local/zig/zig}"
LILAC="${LILAC:-$ROOT/compiler/target/release/lilac}"
RUNNER="${RUNNER:-$ROOT/runtime/runner}"
OUT="${LILA_GATE_TMP:-/tmp/lila_drawq_arena}"
mkdir -p "$OUT" || exit 2

fail=0
say() { echo "$@"; }
bad() { echo "FAIL: $*"; fail=1; }

[ -x "$LILAC" ] || { echo "error: no lilac at $LILAC (cargo build --release)" >&2; exit 2; }
[ -x "$RUNNER" ] || { echo "error: no runner at $RUNNER (build_engine.sh)" >&2; exit 2; }

# ---- probe carts -------------------------------------------------------
cat > "$OUT/six.lila" <<'EOF'
game { title: "SIX" width: 96 height: 64 wrap: false }
fn draw() {
  drawq(#sph, sphere,   8, 8, 0, 1, 0, 0xFF0000FF);
  drawq(#glo, glow,     24, 8, 0, 1, 0, 0x00FF00FF);
  drawq(#bx,  box,      40, 8, 0, 1, 0, 0x0000FFFF);
  drawq(#cyl, cylinder, 56, 8, 0, 1, 2, 0xFFFF00FF);
  drawq(#cap, capsule,  72, 8, 0, 1, 2, 0x00FFFFFF);
  drawq(#msh, mesh,     88, 8, 0, 1, 0, 0xFF00FFFF);
}
EOF

cat > "$OUT/flood.lila" <<'EOF'
game { title: "FLOOD" width: 96 height: 64 wrap: false }
global { acc: u16 = 0 }
fn update() { acc = acc + 1; }
fn draw() {
  for (i: 0..10002) {
    drawq(#orb, sphere, i % 96, (i / 96) % 64, 0, 1, 0, 0xFF00FFFF);
  }
}
EOF

for c in six flood; do
    "$LILAC" build "$OUT/$c.lila" -o "$OUT/$c.libyte" > "$OUT/$c.build.log" 2>&1 \
        || bad "$c cart build"
done

# ---- 0. corruption first ----------------------------------------------
say "== 0. corruption: a foreign row kind must fail the load"
cp "$OUT/six.libyte" "$OUT/six_corrupt.libyte"
# trailer = [n_slots u8][row_abi u8][kind u8 | cap u16]*n → slot 0's kind
# is 18 bytes from the end for this 6-slot cart.
python3 - "$OUT/six_corrupt.libyte" <<'PY'
import sys
p = sys.argv[1]
b = bytearray(open(p, 'rb').read())
assert b[-20] == 6 and b[-19] == 1, "unexpected trailer shape"
b[-18] = 0xFF
open(p, 'wb').write(b)
PY
( cd "$OUT" && "$RUNNER" six_corrupt.libyte --frames 1 ) > "$OUT/corrupt.log" 2>&1
rc=$?
if [ "$rc" -eq 0 ]; then
    bad "the corrupted cart loaded (exit 0) — the gate would be vacuous"
else
    say "   corrupted kind 0xFF -> exit $rc ($(grep -o 'rc=[-0-9]*' "$OUT/corrupt.log" | head -1))"
fi
( cd "$OUT" && "$RUNNER" six.libyte --frames 1 --dump-drawq six.dq ) > "$OUT/six.log" 2>&1
rc=$?
[ "$rc" -eq 0 ] || bad "the clean six-kind cart failed (exit $rc)"
grep -q "overflow slot -1" "$OUT/six.log" || bad "the six-kind cart latched an overflow"

# ---- 1. trig ----------------------------------------------------------
say "== 1. trig vs the f64 reference"
( cd runtime && "$ZIG" test src/test_fmath_trig.zig ) > "$OUT/trig.log" 2>&1 \
    || bad "trig suite"
for lim in 5000 10000; do
    line="$(grep -F "|x|<=$lim:" "$OUT/trig.log" | head -1)"
    [ -n "$line" ] || { bad "no trig line for $lim"; continue; }
    say "   $line"
    echo "$line" | awk '{
        ok = 1
        for (i = 1; i <= NF; i++) if ($i == "sin" || $i == "cos") {
            if ($(i + 1) + 0 >= 1e-6) ok = 0
        }
        exit ok ? 0 : 1
    }' || bad "trig error at $lim is not under 1e-6"
done

# ---- 2. the >10,000-row frame -----------------------------------------
say "== 2. one frame, more than 10,000 primitives"
( cd "$OUT" && "$RUNNER" flood.libyte --frames 1 --dump-drawq flood.dq ) > "$OUT/flood.log" 2>&1 \
    || bad "flood cart run"
grep -q "overflow slot -1" "$OUT/flood.log" || bad "the flood frame latched an overflow"
grep "^drawq plane:" "$OUT/flood.log" | sed 's/^/   /'
N="$(python3 - "$OUT/flood.dq" <<'PY'
import struct, sys
b = open(sys.argv[1], 'rb').read()
magic, ver, rowb, nslots, total, ovf = struct.unpack('<4sIIIIi', b[:24])
assert magic == b'DQPL' and ver == 2, (magic, ver)
assert rowb == 64, rowb
assert ovf == -1, ovf
print(total)
PY
)" || bad "flood dump unreadable"
[ "${N:-0}" -gt 10000 ] || bad "only ${N:-0} rows streamed, want > 10,000"
say "   primitives in the frame: $N (row 64 B)"

# ---- 3. the state hash is untouched -----------------------------------
say "== 3. stateHash() with and without the drawing"
( cd runtime && "$ZIG" test src/test_drawq_arena.zig ) > "$OUT/hash.log" 2>&1 \
    || bad "drawq arena suite"
grep -q "PLANE rows=10002 .* identical" "$OUT/hash.log" \
    || bad "stateHash moved with 10,002 plane rows"
grep "PLANE rows=" "$OUT/hash.log" | sed 's/^/   /'

# ---- 4. six kinds round-trip ------------------------------------------
say "== 4. six kinds survive the .libyte round trip"
python3 - "$OUT/six.dq" <<'PY' || bad "six-kind round trip"
import struct, sys
b = open(sys.argv[1], 'rb').read()
magic, ver, rowb, nslots, total, ovf = struct.unpack('<4sIIIIi', b[:24])
assert magic == b'DQPL' and ver == 2 and rowb == 64, (magic, ver, rowb)
assert nslots == 6 and total == 6 and ovf == -1, (nslots, total, ovf)
o = 24
kinds = []
for _ in range(nslots):
    cnt = struct.unpack('<I', b[o + 1:o + 5])[0]
    o += 5
    for _ in range(cnt):
        kinds.append(b[o + 24])
        o += 25
assert kinds == [0, 1, 2, 3, 4, 5], kinds
print(f"   row kinds: {kinds} (sphere, glow, box, cylinder, capsule, mesh)")
PY

# ---- 5. the legacy 24 B row is untouched -------------------------------
say "== 5. legacy 24 B row (a v18 cart, no re-record)"
"$LILAC" build demo/auto_render.lila -o "$OUT/legacy.libyte" > "$OUT/legacy.build.log" 2>&1 \
    || bad "legacy cart build"
( cd "$OUT" && "$RUNNER" legacy.libyte --frames 1 --dump-drawq legacy.dq ) > "$OUT/legacy.log" 2>&1 \
    || bad "legacy cart run"
python3 - "$OUT/legacy.dq" <<'PY' || bad "legacy dump is not the 24 B shape"
import struct, sys
b = open(sys.argv[1], 'rb').read()
magic, ver, nslots, total, ovf = struct.unpack('<4sIIII', b[:20])
assert magic == b'DQPL' and ver == 1 and ovf == 0xFFFFFFFF, (magic, ver, ovf)
rows = (len(b) - 20 - nslots * 5)
assert total > 0 and rows == total * 24, (total, rows)
print(f"   v{ver} DQPL: {nslots} slots, {total} rows x 24 B (legacy path intact)")
PY

echo
if [ "$fail" -eq 0 ]; then
    echo "PASS: drawq arena gate (corruption, trig, $N rows, stateHash, six kinds, legacy 24 B)"
else
    echo "FAIL: drawq arena gate"
fi
exit "$fail"
