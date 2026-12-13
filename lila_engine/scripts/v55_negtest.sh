#!/usr/bin/env bash
# ============================================================================
# v55_negtest.sh — the dispatch-tables-above-the-cap gate + negative battery
# (P26.4 rung 3)
# ============================================================================
# THE RUNG: dispatch tables above the 255-entry cap, runtime-resizable.
# Wire v15 (flags bit 7 = the wide dispatch trailer: u16 keys, a u16 count);
# the wide keys live in a module-side sparse plane (never hashed — the
# texmap doctrine) consulted by the ONE CALL_TBL handler (both AOT backends
# fall back to it, single source); the host surface lila_table_count/get/
# set/misses is the runtime-resizable half the audit's 26.4 line asks for.
#
# This script proves, in one run, on the committed tree:
#   GATE 0  the committed engine fixture regenerates byte-exact from its
#           source (test_tbl_fixture.lila -> test_tbl_fixture.libyte —
#           the 260-entry cart: 256 narrow keys + 3 wide + a miss probe)
#   GATE 1  the corpus cart compiles deterministically (rebuild x2 ->
#           identical bytes) and plain carts keep their pre-v55 bytes
#           (the additive claim: a table-free cart is byte-identical)
#   GATE 2  the ENGINE door: a freshly built .so loads the v15 cart,
#           runs 60 frames, reports engine version 26, reproduces the
#           state hash on a second load, dispatches wide keys (only the
#           deliberate miss key skips: 32 counted misses over 60 frames
#           of demo/diff_tbl.lila's four-entity walk), and the host
#           surface reads/rebinds/grows with typed red lines
#
# THE NEGATIVE BATTERY (each fire BY NAME through `lilac build`):
#   - a table key above 65535 (the u16 key law)
#   - a negative table key
#   - a duplicate key (narrow and wide — the old silent last-wins
#     overwrite class, now loud)
#   - an entry-count past 65535 (the u16 count law)
#   - the wrong-param-shape and unknown-fn fires stay loud
#
# THE ENGINE FIRES (a ctypes driver on a fresh .so — by code):
#   - version 17 (one past the CURRENT ceiling — v56's locale trailer
#     made v16 legal, the fire moved up with it) -> ERR_VERSION (-2)
#   - version 14 on a v15 cart with bit 7 still set -> ERR_BAD_HEADER (-6)
#     (the symmetric tamper floor: ver 15 <=> bit 7, both directions)
#   - version 14 AND bit 7 cleared (the full tamper-down) -> the wide
#     trailer's orphan bytes land in the scene/pool/huffman stream and
#     the misparse fires the instruction-count gate -> ERR_LIMIT_INSTR
#     (-19). LOUD, never the silent "wide dispatch just vanishes".
#   - version 15 with bit 7 cleared -> ERR_BAD_HEADER (-6) (the mirror)
#
# Green re-runs close it: GATE 0 + GATE 1 + GATE 2 again — FIRE 0 over 0.

set -u
ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
LILAC="$ROOT/compiler/target/release/lilac"
if [ ! -x "$LILAC" ]; then
  LILAC="$(command -v lilac || true)"
fi
if [ -z "${LILAC:-}" ] || [ ! -x "$LILAC" ]; then
  echo "v55_negtest: FAIL — no lilac binary (build the compiler first)"
  exit 1
fi

FIRED=0
MISS=0
GREEN=0

fire() { # fire <name> <needle> <source-text>
  local name="$1" needle="$2" src="$3"
  local tmp
  tmp="$(mktemp -d /tmp/lila_v55_neg.XXXXXX)"
  printf '%s\n' "$src" > "$tmp/t.lila"
  local err
  err="$( cd "$tmp" && "$LILAC" build t.lila -o t.libyte 2>&1 >/dev/null )"
  local rc=$?
  if [ $rc -eq 0 ]; then
    echo "  MISS   $name — the compiler ACCEPTED a broken cart"
    rm -rf "$tmp"
    return 1
  fi
  if ! printf '%s' "$err" | grep -q "$needle"; then
    echo "  MISS   $name — fired, but not by name (want: $needle)"
    echo "         got: $(printf '%s' "$err" | tail -2 | head -1)"
    rm -rf "$tmp"
    return 1
  fi
  echo "  FIRED  $name"
  FIRED=$((FIRED + 1))
  rm -rf "$tmp"
  return 0
}

miss() {
  echo "  MISS   $1"
  MISS=$((MISS + 1))
}

echo "== GATE 0: the engine fixture regenerates byte-exact =="
G0=$(mktemp -d /tmp/lila_v55_g0.XXXXXX)
( cd "$ROOT/runtime/src" && "$LILAC" build test_tbl_fixture.lila -o "$G0/fix.libyte" ) >/dev/null 2>&1
if cmp -s "$G0/fix.libyte" "$ROOT/runtime/src/test_tbl_fixture.libyte"; then
  echo "  OK     test_tbl_fixture.libyte == committed bytes"
  GREEN=$((GREEN + 1))
else
  miss "fixture regen (the committed .libyte drifted from its source)"
fi
rm -rf "$G0"

echo "== GATE 1: determinism + the additive claim =="
G1=$(mktemp -d /tmp/lila_v55_g1.XXXXXX)
( cd "$ROOT" && "$LILAC" build demo/diff_tbl.lila -o "$G1/a.libyte" ) >/dev/null 2>&1
( cd "$ROOT" && "$LILAC" build demo/diff_tbl.lila -o "$G1/b.libyte" ) >/dev/null 2>&1
if cmp -s "$G1/a.libyte" "$G1/b.libyte"; then
  echo "  OK     diff_tbl.lila rebuilds byte-identical"
  GREEN=$((GREEN + 1))
else
  miss "diff_tbl determinism (two builds differ)"
fi
# the additive claim: a table-free cart keeps its exact pre-v55 bytes
( cd "$ROOT" && "$LILAC" build demo/micro.lila -o "$G1/micro.libyte" ) >/dev/null 2>&1
if cmp -s "$G1/micro.libyte" "$ROOT/demo/micro.libyte"; then
  echo "  OK     micro.lila (table-free) == committed pre-v55 bytes"
  GREEN=$((GREEN + 1))
else
  miss "additive claim (micro.lila drifted — table-free carts must be byte-stable)"
fi
# and the compiler's own narrow-table boundary: 255 narrow entries stay v1
( cd "$G1" && python3 -c '
entries = "".join(f"  {k}: bump,\n" for k in range(255))
open("n255.lila", "w").write("""game { title: \"t\"  width: 64  height: 64 }
entity E { k: u16 = 0 }
fn bump(e: E) { }
fn init() { spawn E; }
table acts {
""" + entries + "}\n")
' && "$LILAC" build n255.lila -o n255.libyte >/dev/null 2>&1 )
if [ -f "$G1/n255.libyte" ] && [ "$(python3 -c 'print(open("'"$G1"'/n255.libyte","rb").read()[4])')" = "1" ]; then
  echo "  OK     255 narrow entries keep wire v1 (the exact legacy boundary)"
  GREEN=$((GREEN + 1))
else
  miss "the 255-entry boundary (a narrow-only table must stay v1)"
fi
rm -rf "$G1"

echo "== GATE 2: the engine door — load, run, dispatch, host surface =="
G2=$(mktemp -d /tmp/lila_v55_g2.XXXXXX)
if [ -x "$HOME/.local/zig/zig" ]; then ZIG="$HOME/.local/zig/zig"; else ZIG="$(command -v zig)"; fi
( cd "$ROOT" && "$ZIG" build-lib runtime/src/lila_c.zig -dynamic -O ReleaseFast -lc \
    -femit-bin="$G2/liblila_c.so" ) >/dev/null 2>&1 || true
if [ -f "$G2/liblila_c.so" ]; then
  ( cd "$ROOT" && "$LILAC" build demo/diff_tbl.lila -o "$G2/cart.libyte" ) >/dev/null 2>&1
  if python3 - "$G2" << 'PYEOF' > "$G2/engine.log" 2>&1
import ctypes, sys

g = sys.argv[1]
lib = ctypes.CDLL(f"{g}/liblila_c.so")
lib.lila_init.argtypes = [ctypes.c_char_p, ctypes.c_size_t]
lib.lila_init.restype = ctypes.c_int
lib.lila_frame.restype = None
lib.lila_state_hash.argtypes = [ctypes.c_uint]
lib.lila_state_hash.restype = ctypes.c_uint64
lib.lila_engine_version.restype = ctypes.c_int32
lib.lila_table_count.restype = ctypes.c_uint32
lib.lila_table_misses.restype = ctypes.c_uint32
lib.lila_table_get.argtypes = [ctypes.c_uint16, ctypes.c_uint16, ctypes.POINTER(ctypes.c_uint16)]
lib.lila_table_get.restype = ctypes.c_int32
lib.lila_table_set.argtypes = [ctypes.c_uint16, ctypes.c_uint16, ctypes.c_uint16]
lib.lila_table_set.restype = ctypes.c_int32

cart = open(f"{g}/cart.libyte", "rb").read()

def run(blob, frames=60):
    rc = lib.lila_init(blob, len(blob))
    if rc != 0:
        return rc, None
    for f in range(frames):
        lib.lila_frame()
    return 0, lib.lila_state_hash(frames - 1)

# green: the v15 cart loads and 60 frames are deterministic across reloads
rc1, h1 = run(cart)
rc2, h2 = run(cart)
assert rc1 == 0 and rc2 == 0, f"load failed: {rc1}, {rc2}"
assert h1 == h2 and h1 != 0, f"determinism: {h1:016x} vs {h2:016x}"
ev = lib.lila_engine_version()
assert ev == 28, f"engine version: want 28, got {ev}"  # v56 moved 26 -> 27; v63 moved 27 -> 28
assert lib.lila_table_count() == 2, "diff_tbl declares two tables (acts + moves)"

# the wide dispatch ran: ONLY the deliberate miss key skipped. The four
# entities probe key 400 once per 8 ages over 60 frames -> 8 x 4 = 32
# counted misses; keys 1000/2000/65535 dispatched (else the count would
# be 4x that) — the plane works end-to-end through the real engine.
misses = lib.lila_table_misses()
assert misses == 32, f"wide misses: want 32, got {misses}"

# the host surface: read the baked mapping, rebind, grow, red lines
rc = lib.lila_init(cart, len(cart))
assert rc == 0
out = ctypes.c_uint16(0)
assert lib.lila_table_get(0, 1000, ctypes.byref(out)) == 0 and out.value == 3, "key 1000 -> wide_hop (fn 3)"
assert lib.lila_table_get(0, 65535, ctypes.byref(out)) == 0 and out.value == 3, "key 65535 -> wide_hop (fn 3)"
assert lib.lila_table_get(0, 400, ctypes.byref(out)) == 0 and out.value == 0xFFFF, "the miss key reads the sentinel"
assert lib.lila_table_get(1, 0, ctypes.byref(out)) == 0 and out.value == 4, "moves[0] -> count_narrow (fn 4)"
assert lib.lila_table_get(0, 0, ctypes.byref(out)) == 0 and out.value == 0, "acts[0] -> drift (fn 0)"
# red lines (typed, by code)
assert lib.lila_table_get(2, 0, ctypes.byref(out)) == -6, "get on table 2 refuses"
assert lib.lila_table_set(2, 0, 0) == -6, "set on table 2 refuses"
assert lib.lila_table_set(0, 0, 9999) == -8, "set with a foreign fn idx refuses"
# rebind + grow (the runtime-resizable surface)
assert lib.lila_table_set(0, 0, 3) == 0, "rebind acts[0] -> wide_hop"
assert lib.lila_table_get(0, 0, ctypes.byref(out)) == 0 and out.value == 3
assert lib.lila_table_set(0, 400, 3) == 0, "grow the miss key onto wide_hop"
assert lib.lila_table_get(0, 400, ctypes.byref(out)) == 0 and out.value == 3
# reload resets both planes and the counter
rc = lib.lila_init(cart, len(cart))
assert rc == 0
assert lib.lila_table_get(0, 0, ctypes.byref(out)) == 0 and out.value == 0, "reload restores the baked acts[0]"
assert lib.lila_table_get(0, 400, ctypes.byref(out)) == 0 and out.value == 0xFFFF, "reload drops the grown key"
assert lib.lila_table_misses() == 0, "reload clears the miss counter"

# FIRE A: version 17 (one past the CURRENT ceiling — v56's locale trailer
# made v16 legal, the fire moved up with it) -> ERR_VERSION (-2)
t = bytearray(cart)
t[4] = 17
rc, _ = run(bytes(t))
assert rc == -2, f"version 17: want -2 (ERR_VERSION), got {rc}"

# FIRE B: version 14 on a v15 cart, bit 7 still set -> ERR_BAD_HEADER (-6)
# (the symmetric tamper floor: ver 15 <=> bit 7, both directions)
t = bytearray(cart)
t[4] = 14
rc, _ = run(bytes(t))
assert rc == -6, f"version 14 + bit 7: want -6 (ERR_BAD_HEADER), got {rc}"

# FIRE C: version 14 AND bit 7 cleared (the full tamper-down) — the wide
# trailer's orphan bytes land in the scene/pool/huffman stream and the
# misparse fires the instruction-count gate -> ERR_LIMIT_INSTR (-19).
# LOUD: the wide dispatch can never silently vanish.
t = bytearray(cart)
t[4] = 14
t[6] = t[6] & 0x7F
rc, _ = run(bytes(t))
assert rc == -19, f"tamper-down (v14 + bit7 cleared): want -19 (ERR_LIMIT_INSTR), got {rc}"

# FIRE D: version 15 with bit 7 cleared -> ERR_BAD_HEADER (-6) (the mirror)
t = bytearray(cart)
t[6] = t[6] & 0x7F
rc, _ = run(bytes(t))
assert rc == -6, f"version 15 + bit 7 cleared: want -6 (ERR_BAD_HEADER), got {rc}"

print(f"engine-door green + 4 fires: hash {h1:016x}, engine {ev}, misses {misses}")
PYEOF
  then
    echo "  OK     $(tail -1 "$G2/engine.log")"
    GREEN=$((GREEN + 1))
    FIRED=$((FIRED + 4))
    echo "  FIRED  engine: version 17 -> ERR_VERSION (-2)"
    echo "  FIRED  engine: version 14 + bit 7 set -> ERR_BAD_HEADER (-6)"
    echo "  FIRED  engine: version 14 + bit 7 cleared -> ERR_LIMIT_INSTR (-19)"
    echo "  FIRED  engine: version 15 + bit 7 cleared -> ERR_BAD_HEADER (-6)"
  else
    miss "engine door (load/determinism/dispatch/host surface or the tamper fires — see $G2/engine.log)"
    cat "$G2/engine.log" 2>/dev/null | tail -4
  fi
else
  miss "engine door (no .so built — is zig available?)"
fi
echo "== THE NARROW MISS LAW (the frozen legacy contract, pinned) =="
# A dedicated 2-entry cart: an unmapped NARROW key calls fn 0 — the
# legacy zero-fill law, deliberately frozen (sentinel-filling the hashed
# direct-map would break every banked state hash). Pinned here so the
# asymmetry with the wide miss law (skip + counter) is documented fact,
# not folklore: after 10 frames, a == 9 (fn 0 ran on the 9 unmapped
# frames), b == 1 (the one mapped frame), and the WIDE miss counter is 0.
G4=$(mktemp -d /tmp/lila_v55_g4.XXXXXX)
cat > "$G4/miss.lila" << 'CART'
game { title: "M"  width: 64  height: 64 }
entity B { k: u16 = 1 }
global { a: u16 = 0  b: u16 = 0 }
fn first(e: B) { a += 1; }
fn second(e: B) { b += 1; }
fn init() { spawn B; }
fn update(e: B) {
  // frame 0: mapped key 1 -> second (b += 1); frames 1+: the UNMAPPED
  // narrow key 7 -> fn 0 = first (a += 1) — the frozen law
  call acts[e.k](e);
  e.k = 7;
}
table acts { 1: second }
CART
( cd "$G4" && "$LILAC" build miss.lila -o miss.libyte >/dev/null 2>&1 )
# the .so from gate 2 (rebuild if gate 2 skipped it)
if [ ! -f "$G2/liblila_c.so" ]; then
  ( cd "$ROOT" && "$ZIG" build-lib runtime/src/lila_c.zig -dynamic -O ReleaseFast -lc \
      -femit-bin="$G2/liblila_c.so" ) >/dev/null 2>&1 || true
fi
if [ -f "$G4/miss.libyte" ] && [ -f "$G2/liblila_c.so" ]; then
  if python3 - "$G2" "$G4" << 'PYEOF' > "$G4/miss.log" 2>&1
import ctypes, sys

g, m = sys.argv[1], sys.argv[2]
lib = ctypes.CDLL(f"{g}/liblila_c.so")
lib.lila_init.argtypes = [ctypes.c_char_p, ctypes.c_size_t]
lib.lila_init.restype = ctypes.c_int
lib.lila_frame.restype = None
lib.lila_table_misses.restype = ctypes.c_uint32
lib.lila_mem_ptr.restype = ctypes.POINTER(ctypes.c_uint8)

cart = open(f"{m}/miss.libyte", "rb").read()
assert lib.lila_init(cart, len(cart)) == 0
for f in range(10):
    lib.lila_frame()
# globals a, b are the first tf rows: u16 cells at ADDR_GLOBALS (0x80)
mem = lib.lila_mem_ptr()
a = int.from_bytes(bytes(mem[0x80:0x82]), "little")
b = int.from_bytes(bytes(mem[0x82:0x84]), "little")
assert a == 9, f"fn 0 ran on the 9 unmapped narrow frames: a={a} want 9"
assert b == 1, f"the one mapped frame fired second: b={b} want 1"
assert lib.lila_table_misses() == 0, "narrow misses never touch the WIDE miss counter"
print("narrow-miss law pinned: fn 0 ran (a=9, b=1), wide counter 0")
PYEOF
  then
    echo "  OK     $(tail -1 "$G4/miss.log")"
    GREEN=$((GREEN + 1))
  else
    miss "narrow miss law (see $G4/miss.log)"
    cat "$G4/miss.log" 2>/dev/null | tail -4
  fi
else
  miss "narrow miss law (cart or .so missing)"
fi
rm -rf "$G4"

rm -rf "$G2"

echo "== THE COMPILER FIRES (each BY NAME) =="

fire "a table key above 65535" \
  "table key must be 0..65535" \
'game { title: "t"  width: 64  height: 64 }
entity E { k: u16 = 0 }
fn bump(e: E) { }
fn init() { spawn E; }
table acts { 65536: bump }'

fire "a negative table key" \
  "table key must be 0..65535" \
'game { title: "t"  width: 64  height: 64 }
entity E { k: u16 = 0 }
fn bump(e: E) { }
fn init() { spawn E; }
table acts { -1: bump }'

fire "a duplicate narrow key" \
  "duplicate key 5" \
'game { title: "t"  width: 64  height: 64 }
entity E { k: u16 = 0 }
fn bump(e: E) { }
fn init() { spawn E; }
table acts { 5: bump, 5: bump }'

fire "a duplicate wide key" \
  "duplicate key 300" \
'game { title: "t"  width: 64  height: 64 }
entity E { k: u16 = 0 }
fn bump(e: E) { }
fn init() { spawn E; }
table acts { 300: bump, 300: bump }'

fire "a duplicate key in a mixed narrow/wide table" \
  "duplicate key 255" \
'game { title: "t"  width: 64  height: 64 }
entity E { k: u16 = 0 }
fn bump(e: E) { }
fn init() { spawn E; }
table acts { 0: bump, 255: bump, 1000: bump, 255: bump }'

# the count-cap fire needs 65536 entries — generated, not a heredoc
G3=$(mktemp -d /tmp/lila_v55_g3.XXXXXX)
python3 -c '
entries = "".join(f"{k}: bump,\n" for k in range(65536))
open("'"$G3"'/t.lila", "w").write("""game { title: \"t\"  width: 64  height: 64 }
entity E { k: u16 = 0 }
fn bump(e: E) { }
fn init() { spawn E; }
table acts {
""" + entries + "}\n")
'
err="$( cd "$G3" && "$LILAC" build t.lila -o t.libyte 2>&1 >/dev/null )"
rc=$?
if [ $rc -ne 0 ] && printf '%s' "$err" | grep -q "max 65535"; then
  echo "  FIRED  an entry count past 65535 (the u16 count law)"
  FIRED=$((FIRED + 1))
else
  miss "entry-count cap (want: max 65535 — got rc=$rc: $(printf '%s' "$err" | tail -1))"
fi
rm -rf "$G3"

fire "a table fn with no entity param" \
  "must take one entity param" \
'game { title: "t"  width: 64  height: 64 }
entity E { k: u16 = 0 }
fn nobump() { }
fn init() { spawn E; }
table acts { 300: nobump }'

fire "an unknown table fn" \
  "unknown fn 'ghost'" \
'game { title: "t"  width: 64  height: 64 }
entity E { k: u16 = 0 }
fn init() { spawn E; }
table acts { 300: ghost }'

echo "----"
echo "FIRED $FIRED  MISS $MISS  GREEN $GREEN"
if [ $MISS -ne 0 ]; then
  echo "v55_negtest: FAIL — $MISS miss(es)"
  exit 1
fi
echo "v55_negtest: ALL GREEN (FIRED $FIRED, GATES+GREEN $GREEN)"
