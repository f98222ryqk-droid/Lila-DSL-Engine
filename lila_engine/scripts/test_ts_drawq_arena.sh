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
# Slice 1 part 2 adds the TypeScript legs:
#   6. all nine demo/front/*.ts examples compile; each prints its size and
#      its state hash (60 frames, last hash) next to the hash the same cart
#      had when built by the compiler at 4c5d4a5 (baked below — that tree
#      lowered `number` to Q24.8, so every TS hash that moves is the point)
#   7. a TS `number` lowers to native f32: the probe's arithmetic dumps
#      F32_ADD (not FIX_ADD) and its global is f32
#   8. `a * b + c` in a .ts file dumps OP_FMA_F32 (0xE6) — no MUL then ADD
#   9. a .lila cart with a `fixed` value still produces BYTE-IDENTICAL
#      output to the compiler at 4c5d4a5 (sha256 baked below)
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

# ---- 6. the nine TypeScript examples: size + old/new state hash --------
say "== 6. TypeScript examples: size and state hash (old = compiler at 4c5d4a5)"
# baked from the compiler built at 4c5d4a5 (see WORKLOG: slice 1 part 2)
OLD_TS_HASH="game c807b02a5b8ec771
ts_class 7f397bcf86b68a0c
ts_data cceed3e4518e589c
ts_switch 080da1af6276f9fc
ts_arrays 9c11310ccea74d3f
ts_spawn 0af67625d04a6726
ts_game 515ae14d7473fc4c
ts_math f3a473d994acf0d2
ts_entity a295b5533d238b2d"

state_hash() { # cart.libyte tag -> the last recorded frame hash
    local cart="$1" tag="$2"
    ( cd "$OUT" && "$RUNNER" "$cart" --frames 60 --record "$tag.lir" ) \
        > "$OUT/$tag.run.log" 2>&1 || return 1
    python3 - "$OUT/$tag.lir" <<'PY'
import struct, sys
b = open(sys.argv[1], 'rb').read()
if b[:4] != b'LIR2':
    sys.exit("bad movie")
ver, n = struct.unpack('<II', b[4:12])
if n == 0:
    sys.exit("no frames")
_, h = struct.unpack('<IQ', b[12 + (n - 1) * 12:12 + n * 12])
print('%016x' % h)
PY
}

ts_n=0
moved=0
for name in game ts_class ts_data ts_switch ts_arrays ts_spawn ts_game ts_math ts_entity; do
    src="demo/front/$name.ts"
    [ -f "$src" ] || { bad "missing $src"; continue; }
    "$LILAC" build "$src" -o "$OUT/$name.ts.libyte" > "$OUT/$name.ts.build.log" 2>&1 \
        || { bad "$name.ts does not compile"; tail -3 "$OUT/$name.ts.build.log"; continue; }
    size="$(stat -c%s "$OUT/$name.ts.libyte")"
    new="$(state_hash "$name.ts.libyte" "$name.ts")"
    [ -n "$new" ] || { bad "$name.ts did not run"; continue; }
    old="$(echo "$OLD_TS_HASH" | awk -v n="$name" '$1 == n {print $2}')"
    [ -n "$old" ] || { bad "no 4c5d4a5 hash baked for $name"; continue; }
    ts_n=$((ts_n + 1))
    if [ "$old" = "$new" ]; then
        say "   $name.ts: $size B  state $old -> $new (unchanged)"
    else
        moved=$((moved + 1))
        say "   $name.ts: $size B  state $old -> $new (moved)"
    fi
done
[ "$ts_n" -eq 9 ] || bad "only $ts_n of the nine .ts examples built and ran"
say "   $moved of 9 TS carts changed state (expected: native f32 rounds differently from Q24.8)"

# ---- 7. a TS number is native f32, not Q24.8 ---------------------------
say "== 7. a TS number lowers to a real f32 op"
cat > "$OUT/num.ts" <<'EOF'
let v = 1.5;
function update() { v = v + 1.5; }
EOF
"$LILAC" build "$OUT/num.ts" -o "$OUT/num.libyte" > "$OUT/num.build.log" 2>&1 \
    || bad "num.ts build"
"$LILAC" disasm "$OUT/num.libyte" > "$OUT/num.dis" 2>&1 || bad "num disasm"
grep -q "F32_ADD" "$OUT/num.dis" \
    || bad "num.ts did not emit F32_ADD (f32 arithmetic)"
if grep -qE "FIX_ADD|FIX_MUL|FIX_SUB" "$OUT/num.dis"; then
    bad "num.ts still does Q24.8 arithmetic (a FIX_* op appears)"
fi
grep -nE "F32_ADD|FIX2F32" "$OUT/num.dis" | head -6 | sed 's/^/   /'

# ---- 8. a*b+c emits OP_FMA_F32 ----------------------------------------
say "== 8. a*b+c in a .ts file emits OP_FMA_F32 (0xE6)"
cat > "$OUT/fma.ts" <<'EOF'
let x = 1.0;
function update() { x = x * 2.0 + 3.0; }
EOF
"$LILAC" build "$OUT/fma.ts" -o "$OUT/fma.libyte" > "$OUT/fma.build.log" 2>&1 \
    || bad "fma.ts build"
grep -q "opcode 0xE6" "$OUT/fma.build.log" || bad "the build did not report the FMA opcode"
"$LILAC" disasm "$OUT/fma.libyte" > "$OUT/fma.dis" 2>&1 || bad "fma disasm"
grep -q "FMA_F32" "$OUT/fma.dis" \
    || bad "a*b+c did not fuse to FMA_F32"
grep "FMA_F32" "$OUT/fma.dis" | head -1 | sed 's/^/   /'
say "   (the window: two multiplicand pushes, then one fused op)"
grep -B4 "FMA_F32" "$OUT/fma.dis" | sed 's/^/   /'
if grep -B2 "FMA_F32" "$OUT/fma.dis" | grep -q "F32_MUL"; then
    bad "a F32_MUL is still emitted in front of the FMA (not a fused site)"
fi

# ---- 9. the fixed path is byte-identical to 4c5d4a5 -------------------
say "== 9. a .lila fixed cart's bytes equal 4c5d4a5's bytes"
cat > "$OUT/fixed_probe.lila" <<'EOF'
game { title: "FIX" width: 96 height: 64 wrap: false }
global { hp: fixed = 100.0  hp_n: u16 = 0 }
fn update() { hp = hp - 1.0; hp_n = hp_n + 1; }
fn draw() { }
EOF
FIXED_SHA_4c5d4a5="6ee3f3bed5000107"  # first 16 hex of sha256, built at 4c5d4a5
"$LILAC" build "$OUT/fixed_probe.lila" -o "$OUT/fixed_probe.libyte" > "$OUT/fixed_probe.build.log" 2>&1 \
    || bad "fixed_probe build"
now_sha="$(sha256sum "$OUT/fixed_probe.libyte" | cut -c1-16)"
[ "$now_sha" = "$FIXED_SHA_4c5d4a5" ] \
    || bad "the fixed cart's bytes moved: 4c5d4a5 $FIXED_SHA_4c5d4a5 vs now $now_sha"
say "   fixed bytes: 4c5d4a5 $FIXED_SHA_4c5d4a5 = now $now_sha (sha256/16, $(stat -c%s "$OUT/fixed_probe.libyte") B)"
# the golden .lila carts still build here; test_state_gate.sh compares their
# 90 state hashes / 9 snapshots against the golden with no re-record
say "   the golden .lila carts (diff_core, micro, test_states_fixture) rebuild:"
for c in diff_core micro test_states_fixture; do
    "$LILAC" build "demo/$c.lila" -o "$OUT/$c.libyte" > "$OUT/$c.build.log" 2>&1 \
        || bad "$c build"
done

echo
if [ "$fail" -eq 0 ]; then
    echo "PASS: drawq arena + TS f32 gate (corruption, trig, $N rows, stateHash, six kinds,"
    echo "      legacy 24 B, 9 .ts carts ($moved moved), f32 op, FMA 0xE6, fixed bytes)"
else
    echo "FAIL: drawq gate"
fi
exit "$fail"
