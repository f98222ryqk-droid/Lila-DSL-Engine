#!/usr/bin/env bash
# ============================================================================
# v56_negtest.sh — the loc-ready text table gate + negative battery
# (P26.4 rung 4 — the LAST audit item)
# ============================================================================
# THE RUNG: the Phase 24 string plane matures into a loc-ready text table
# keyed by handle. `#a@N: "..."` in text blocks declares per-locale
# overrides of the SAME text handle; wire v16 (flags bit 8 = the locale
# trailer riding immediately after the texts section); the variants live
# in a module-side plane (never hashed — locale is presentation, not
# simulation); the ONE draw site resolves (locale 0 or no variant ->
# ADDR_TEXTS, variant -> the plane); the host surface lila_loc_count/
# get/set selects the active locale.
#
# This script proves, in one run, on the committed tree:
#   GATE 0  the committed engine fixture regenerates byte-exact from its
#           source (test_loc_fixture.lila -> test_loc_fixture.libyte —
#           three locales, the fallback hole, the never-drawn #tip)
#   GATE 1  the corpus cart compiles deterministically (rebuild x2 ->
#           identical bytes), micro.lila keeps its exact committed bytes
#           (the additive claim — no text block, no trailer), and a
#           text-bearing cart WITHOUT variants stays below v16 with bit 8
#           clear (the header law the golden seal rests on)
#   GATE 2  the ENGINE door: a freshly built .so loads the v16 cart,
#           runs 60 frames, reports engine version 27, reproduces the
#           state hash on a second load, carries three DISTINCT
#           deterministic per-locale chains, and the host surface
#           count/get/set round-trips with the typed red line
#
# THE NEGATIVE BATTERY (each fire BY NAME through `lilac build`):
#   - locale @0 (the tautology — the default is spelled un-suffixed)
#   - locale @64 / @300 (the 1..=63 range law)
#   - a non-number locale tag (`#a@fr`)
#   - a variant without its locale-0 default (the fallback law's other
#     face — every handle must resolve at every locale)
#   - a duplicate (atom, locale) pair
#   - a duplicate text atom (the silent last-wins class, closed for the
#     text domain this rung)
#   - a 63-byte string, default and variant (the 62-byte row law, loud
#     at the checker since this rung)
#
# THE ENGINE FIRES (a ctypes driver on a fresh .so — by code):
#   - version 17 (one past the v16 ceiling) -> ERR_VERSION (-2)
#   - version 16 with bit 8 cleared -> ERR_BAD_HEADER (-6) (the tamper
#     floor: ver 16 <=> bit 8, both directions)
#   - version 15 with bit 8 set -> ERR_BAD_HEADER (-6) (the mirror)
#   - version 15 with bit 8 cleared (the full tamper-down) -> ERR_BAD_HEADER
#     (-6) — this cart has no bit 7, so the WIDENED v55 floor (ver == 15
#     with bit 7 clear) fires first. LOUD, never the variants silently
#     vanishing (which would strand every locale-1+ draw on the default)
#   - a crafted trailer: n_locales > MAX_LOCALES -> ERR_LIMIT_LOCALES (-25)
#   - a crafted trailer: handle past n_texts -> ERR_BAD_HEADER (-6)
#   - a crafted trailer: a duplicate handle in one locale -> ERR_BAD_HEADER
#     (-6) (the loader's order/dup door)
#   - a crafted trailer: n_locales < 2 with bit 8 set -> ERR_BAD_HEADER
#     (-6) (the trailer exists only to spell variants)
#   - a truncated trailer -> ERR_TRUNCATED (-4)
#
# Green re-runs close it: GATE 0 + GATE 1 + GATE 2 again — FIRE 0 over 0.

set -u
ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
LILAC="$ROOT/compiler/target/release/lilac"
if [ ! -x "$LILAC" ]; then
  LILAC="$(command -v lilac || true)"
fi
if [ -z "${LILAC:-}" ] || [ ! -x "$LILAC" ]; then
  echo "v56_negtest: FAIL — no lilac binary (build the compiler first)"
  exit 1
fi

FIRED=0
MISS=0
GREEN=0

fire() { # fire <name> <needle> <source-text>
  local name="$1" needle="$2" src="$3"
  local tmp
  tmp="$(mktemp -d /tmp/lila_v56_neg.XXXXXX)"
  printf '%s\n' "$src" > "$tmp/t.lila"
  local err
  err="$( cd "$tmp" && "$LILAC" build t.lila -o t.libyte 2>&1 >/dev/null )"
  local rc=$?
  # accounting note (the v56 fix over v55's idiom): a missed fire MUST
  # fail the run — the counter is the contract, the echo is the trace
  if [ $rc -eq 0 ]; then
    echo "  MISS   $name — the compiler ACCEPTED a broken cart"
    MISS=$((MISS + 1))
    rm -rf "$tmp"
    return 1
  fi
  if ! printf '%s' "$err" | grep -q "$needle"; then
    echo "  MISS   $name — fired, but not by name (want: $needle)"
    echo "         got: $(printf '%s' "$err" | tail -2 | head -1)"
    MISS=$((MISS + 1))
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

echo "== v56: the loc-ready text table (P26.4 rung 4) =="

echo "== GATE 0: the committed fixture regenerates byte-exact =="
G0=$(mktemp -d /tmp/lila_v56_g0.XXXXXX)
( cd "$ROOT/runtime/src" && "$LILAC" build test_loc_fixture.lila -o "$G0/fixture.libyte" ) >/dev/null 2>&1
if cmp -s "$G0/fixture.libyte" "$ROOT/runtime/src/test_loc_fixture.libyte"; then
  echo "  OK     test_loc_fixture.libyte regenerates byte-exact"
  GREEN=$((GREEN + 1))
else
  miss "fixture regeneration (test_loc_fixture.libyte drifted)"
fi
rm -rf "$G0"

echo "== GATE 1: determinism + the additive claim =="
G1=$(mktemp -d /tmp/lila_v56_g1.XXXXXX)
( cd "$ROOT" && "$LILAC" build demo/diff_loc.lila -o "$G1/a.libyte" ) >/dev/null 2>&1
( cd "$ROOT" && "$LILAC" build demo/diff_loc.lila -o "$G1/b.libyte" ) >/dev/null 2>&1
if cmp -s "$G1/a.libyte" "$G1/b.libyte"; then
  echo "  OK     diff_loc.lila rebuilds byte-identical"
  GREEN=$((GREEN + 1))
else
  miss "diff_loc determinism (two builds differ)"
fi
( cd "$ROOT" && "$LILAC" build demo/diff_loc.lila -o "$G1/committed.libyte" ) >/dev/null 2>&1
if cmp -s "$G1/committed.libyte" "$ROOT/demo/diff_loc.libyte"; then
  echo "  OK     diff_loc.lila == committed bytes"
  GREEN=$((GREEN + 1))
else
  miss "diff_loc vs the committed cart (drift)"
fi
# the additive claim, half 1: a cart with NO text block keeps its exact
# pre-v56 bytes (micro.lila — the golden seal's standing pin)
( cd "$ROOT" && "$LILAC" build demo/micro.lila -o "$G1/micro.libyte" ) >/dev/null 2>&1
if cmp -s "$G1/micro.libyte" "$ROOT/demo/micro.libyte"; then
  echo "  OK     micro.lila (no text block) == committed pre-v56 bytes"
  GREEN=$((GREEN + 1))
else
  miss "additive claim (micro.lila drifted — text-free carts must be byte-stable)"
fi
# the additive claim, half 2: a text-bearing cart WITHOUT variants stays
# below v16 with bit 8 clear — the header law (locale 0 rides the plain
# texts section exactly as it always has)
cat > "$G1/plain.lila" << 'CART'
game { title: "P"  width: 64  height: 64 }
text { #a: "SCORE", #b: "GAME OVER" }
entity E { x: fixed = 0.0 }
fn init() { spawn E; }
fn draw(e: E) { draw_text(#a, 4.0, 4.0, 0xFFFFFFFF); }
CART
( cd "$G1" && "$LILAC" build plain.lila -o plain.libyte ) >/dev/null 2>&1
if [ -f "$G1/plain.libyte" ] && python3 -c '
b = open("'"$G1"'/plain.libyte", "rb").read()
ver = int.from_bytes(b[4:6], "little"); flags = int.from_bytes(b[6:8], "little")
assert ver < 16, f"text cart without variants must stay below v16 (got {ver})"
assert flags & 256 == 0, "no locale trailer without variants"
'; then
  echo "  OK     a variant-free text cart stays below v16, bit 8 clear"
  GREEN=$((GREEN + 1))
else
  miss "the variant-free header law (text cart without variants must stay pre-v56)"
fi
rm -rf "$G1"

echo "== GATE 2: the engine door — load, run, chains, host surface =="
G2=$(mktemp -d /tmp/lila_v56_g2.XXXXXX)
if [ -x "$HOME/.local/zig/zig" ]; then ZIG="$HOME/.local/zig/zig"; else ZIG="$(command -v zig)"; fi
( cd "$ROOT" && "$ZIG" build-lib runtime/src/lila_c.zig -dynamic -O ReleaseFast -lc \
    -femit-bin="$G2/liblila_c.so" ) >/dev/null 2>&1 || true
if [ -f "$G2/liblila_c.so" ]; then
  ( cd "$ROOT" && "$LILAC" build demo/diff_loc.lila -o "$G2/cart.libyte" ) >/dev/null 2>&1
  if ROOT_RUNTIME_FIXTURE="$ROOT/runtime/src/test_loc_fixture.libyte" python3 - "$G2" << 'PYEOF' > "$G2/engine.log" 2>&1
import ctypes, os, sys

g = sys.argv[1]
ROOT_RUNTIME_FIXTURE = os.environ["ROOT_RUNTIME_FIXTURE"]
lib = ctypes.CDLL(f"{g}/liblila_c.so")
lib.lila_init.argtypes = [ctypes.c_char_p, ctypes.c_size_t]
lib.lila_init.restype = ctypes.c_int
lib.lila_frame.restype = None
lib.lila_state_hash.argtypes = [ctypes.c_uint]
lib.lila_state_hash.restype = ctypes.c_uint64
lib.lila_engine_version.restype = ctypes.c_int32
lib.lila_loc_count.restype = ctypes.c_uint32
lib.lila_loc_get.restype = ctypes.c_uint32
lib.lila_loc_set.argtypes = [ctypes.c_uint8]
lib.lila_loc_set.restype = ctypes.c_int32

cart = open(f"{g}/cart.libyte", "rb").read()

def run(blob, loc=None, frames=60):
    rc = lib.lila_init(blob, len(blob))
    if rc != 0:
        return rc, None
    if loc is not None:
        assert lib.lila_loc_set(loc) == 0, f"loc_set({loc}) refused on a green cart"
    for f in range(frames):
        lib.lila_frame()
    return 0, lib.lila_state_hash(frames - 1)

# green: the v16 cart loads; 60 frames are deterministic across reloads
rc1, h1 = run(cart)
rc2, h2 = run(cart)
assert rc1 == 0 and rc2 == 0, f"load failed: {rc1}, {rc2}"
assert h1 == h2 and h1 != 0, f"determinism: {h1:016x} vs {h2:016x}"
ev = lib.lila_engine_version()
assert ev == 28, f"engine version: want 28, got {ev}"  # v63 moved 27 -> 28

# three DISTINCT per-locale chains, each deterministic on re-run — the
# drawn string moves the hashed vertex stream (the locale observable)
_, h0 = run(cart, 0)
_, l1 = run(cart, 1)
_, l2 = run(cart, 2)
assert h0 != l1 and h0 != l2 and l1 != l2, "the three locales must draw three chains"
_, l1b = run(cart, 1)
assert l1 == l1b, "locale 1 is deterministic across fresh sequences"

# the host surface: count, get, set, the typed red line, the reload reset
rc = lib.lila_init(cart, len(cart))
assert rc == 0
assert lib.lila_loc_count() == 3, "diff_loc declares locales 0,1,2"
assert lib.lila_loc_get() == 0, "every load starts at locale 0"
assert lib.lila_loc_set(2) == 0 and lib.lila_loc_get() == 2
assert lib.lila_loc_set(3) == -6, "locale 3 is not this cart's — the red line"
assert lib.lila_loc_get() == 2, "a rejected set is a no-op"
lib.lila_loc_set(1)
rc = lib.lila_init(cart, len(cart))
assert rc == 0 and lib.lila_loc_get() == 0, "a reload resets the selection"

# FIRE A: version 17 (one past the v16 ceiling) -> ERR_VERSION (-2)
t = bytearray(cart)
t[4] = 17
rc, _ = run(bytes(t))
assert rc == -2, f"version 17: want -2 (ERR_VERSION), got {rc}"

# FIRE B: version 16 with bit 8 cleared -> ERR_BAD_HEADER (-6)
# (the symmetric tamper floor: ver 16 <=> bit 8, both directions)
t = bytearray(cart)
t[7] = t[7] & 0xFE
rc, _ = run(bytes(t))
assert rc == -6, f"version 16 + bit 8 cleared: want -6 (ERR_BAD_HEADER), got {rc}"

# FIRE C: version 15 with bit 8 still set -> ERR_BAD_HEADER (-6) (the
# mirror — the bit claims a trailer a v15 layout cannot carry)
t = bytearray(cart)
t[4] = 15
rc, _ = run(bytes(t))
assert rc == -6, f"version 15 + bit 8: want -6 (ERR_BAD_HEADER), got {rc}"

# FIRE D: version 15 AND bit 8 cleared (the full tamper-down). This cart
# has no bit 7, so the WIDENED v55 floor (ver == 15 with bit 7 clear)
# fires FIRST: ERR_BAD_HEADER (-6). LOUD — the trailer's orphan bytes
# never silently vanish into the stream.
t = bytearray(cart)
t[4] = 15
t[7] = t[7] & 0xFE
rc, _ = run(bytes(t))
assert rc == -6, f"full tamper-down: want -6 (ERR_BAD_HEADER), got {rc}"

# ---- the crafted-trailer fires (in-place byte surgery) ----
# diff_loc's trailer: [n_locales=3][1][0][6]"LAUFER"[1][0][8]"MARCHEUR"
# (locale 1 overrides #label; locale 2 overrides #label; #hint rides the
# fallback everywhere). The FIXTURE's trailer has the two-entry locale
# the dup door needs: [4][2][0][6]"PUNKTE"[1][4]"ENDE"[1][0][6]"POINTS"
# [1][4]"TIPP".
def find_trailer(b, needle):
    i = b.find(needle)
    assert i >= 0, "trailer needle not found — the cart's shape moved"
    return i

DIFF_TRAILER = bytes([3, 1, 0, 6]) + b"LAUFER" + bytes([1, 0, 8]) + b"MARCHEUR"
FIX_TRAILER = (bytes([4, 2, 0, 6]) + b"PUNKTE" + bytes([1, 4]) + b"ENDE"
               + bytes([1, 0, 6]) + b"POINTS" + bytes([1, 2, 4]) + b"TIPP")
fixture = open(ROOT_RUNTIME_FIXTURE, "rb").read()

# FIRE E: n_locales past the build's MAX_LOCALES (16) -> -25
t = bytearray(cart)
t[find_trailer(bytes(t), DIFF_TRAILER)] = 17
rc, _ = run(bytes(t))
assert rc == -25, f"n_locales=17: want -25 (ERR_LIMIT_LOCALES), got {rc}"

# FIRE F: a handle past the cart's n_texts (2) -> ERR_BAD_HEADER (-6)
t = bytearray(cart)
i = find_trailer(bytes(t), DIFF_TRAILER)
t[i + 2] = 200  # locale 1, first entry's handle
rc, _ = run(bytes(t))
assert rc == -6, f"handle 200 on a 2-text cart: want -6 (ERR_BAD_HEADER), got {rc}"

# FIRE G: a DUPLICATE handle inside one locale -> ERR_BAD_HEADER (-6) —
# the loader's order/dup door. The fixture's locale 1 carries TWO entries
# (handles 0 then 1): set the second handle to 0 — same byte count, a
# clean in-place dup.
t = bytearray(fixture)
i = find_trailer(bytes(t), FIX_TRAILER)
t[i + 2 + 2 + 6] = 0  # locale 1's second entry handle: 1 -> 0 (dup)
rc, _ = run(bytes(t))
assert rc == -6, f"duplicate handle in one locale: want -6 (ERR_BAD_HEADER), got {rc}"

# FIRE H: n_locales < 2 with bit 8 set -> ERR_BAD_HEADER (-6) — the
# trailer exists only to spell variants; a 1-locale trailer is a lie
t = bytearray(cart)
t[find_trailer(bytes(t), DIFF_TRAILER)] = 1
rc, _ = run(bytes(t))
assert rc == -6, f"n_locales=1 with bit 8: want -6 (ERR_BAD_HEADER), got {rc}"

# FIRE I: a truncated trailer -> ERR_TRUNCATED (-4)
t = bytearray(cart)
i = find_trailer(bytes(t), DIFF_TRAILER)
rc, _ = run(bytes(t[: i + 3]))
assert rc == -4, f"truncated trailer: want -4 (ERR_TRUNCATED), got {rc}"

print(f"engine-door green + 9 fires: h0={h0:016x} l1={l1:016x} l2={l2:016x}, engine {ev}")
PYEOF
  then
    echo "  OK     $(tail -1 "$G2/engine.log")"
    GREEN=$((GREEN + 1))
    FIRED=$((FIRED + 9))
    echo "  FIRED  engine: version 17 -> ERR_VERSION (-2)"
    echo "  FIRED  engine: version 16 + bit 8 cleared -> ERR_BAD_HEADER (-6)"
    echo "  FIRED  engine: version 15 + bit 8 set -> ERR_BAD_HEADER (-6)"
    echo "  FIRED  engine: full tamper-down (v15 + bit 8 cleared) -> ERR_BAD_HEADER (-6) [the widened v55 floor fires first]"
    echo "  FIRED  engine: n_locales=17 -> ERR_LIMIT_LOCALES (-25)"
    echo "  FIRED  engine: handle 200 past n_texts -> ERR_BAD_HEADER (-6)"
    echo "  FIRED  engine: duplicate handle in one locale -> ERR_BAD_HEADER (-6)"
    echo "  FIRED  engine: n_locales=1 with bit 8 -> ERR_BAD_HEADER (-6)"
    echo "  FIRED  engine: truncated trailer -> ERR_TRUNCATED (-4)"
  else
    miss "engine door (load/determinism/chains/host surface or the fires — see $G2/engine.log)"
    cat "$G2/engine.log" 2>/dev/null | tail -4
  fi
else
  miss "engine door (no .so built — is zig available?)"
fi
rm -rf "$G2"

echo "== THE COMPILER FIRES (each BY NAME) =="

TXT_PROLOGUE='game { title: "T"  width: 64  height: 64 }
entity E { x: fixed = 0.0 }
fn init() { spawn E; }
fn draw(e: E) { draw_text(#hud, 4.0, 4.0, 0xFFFFFFFF); }'

fire "locale @0 (the tautology)" "locale @0 is the default" "$TXT_PROLOGUE
text { #hud: \"SCORE\", #hud@0: \"SCORE\" }"

fire "locale @64 (above the 1..=63 range)" "out of range 1..=63" "$TXT_PROLOGUE
text { #hud: \"SCORE\", #hud@64: \"X\" }"

fire "locale @300 (far above the range)" "out of range 1..=63" "$TXT_PROLOGUE
text { #hud: \"SCORE\", #hud@300: \"X\" }"

fire "a non-number locale tag" "locale tag needs a number" "$TXT_PROLOGUE
text { #hud: \"SCORE\", #hud@fr: \"BONJOUR\" }"

fire "a variant without its locale-0 default" "no locale-0 declaration" "$TXT_PROLOGUE
text { #hud: \"SCORE\", #extra@1: \"EXTRA\" }"

fire "a duplicate (atom, locale) variant" "declared twice" "$TXT_PROLOGUE
text { #hud: \"SCORE\", #hud@1: \"PUNKTE\", #hud@1: \"PUNKTE!\" }"

fire "a duplicate text atom (the closed silent last-wins hole)" "duplicate atom #hud in text domain" "$TXT_PROLOGUE
text { #hud: \"SCORE\", #hud: \"PUNKTE\" }"

LONG63=$(printf 'A%.0s' $(seq 63))
fire "a 63-byte default string" "max 62" "$TXT_PROLOGUE
text { #hud: \"$LONG63\" }"

fire "a 63-byte variant string" "max 62" "$TXT_PROLOGUE
text { #hud: \"SCORE\", #hud@1: \"$LONG63\" }"

echo "== v56_negtest summary =="
echo "  gates green: $GREEN   fires landed: $FIRED   misses: $MISS"
if [ $MISS -eq 0 ]; then
  echo "  v56_negtest: PASS (GATES+GREEN $GREEN / FIRED $FIRED / MISS 0)"
  exit 0
fi
echo "  v56_negtest: FAIL"
exit 1
