#!/usr/bin/env bash
# ============================================================================
# v54_negtest.sh — the i64/u64 scalars' gate + negative battery (P26.4 rung 2)
# ============================================================================
# THE RUNG: i64/u64 — 64-bit integer scalars in the f64 two-cell mold.
# Wire v14 (the 0xC6..0xE4 opcode family + schema vt tags 8/9); the
# semantics live in core.zig as SINGLE-SOURCE pub fns (the interpreter's
# hot handlers AND both AOT backends call the same code — bit-identity by
# construction, proven by the run_diff corpus cart demo/diff_i64.lila).
#
# This script proves, in one run, on the committed tree:
#   GATE 0  the committed engine fixture regenerates byte-exact from its
#           source (test_i64_fixture.lila -> test_i64_fixture.libyte)
#   GATE 1  the corpus cart compiles deterministically (rebuild x2 ->
#           identical bytes) and plain carts keep their pre-v54 bytes
#           (the additive claim: an i64-free cart is byte-identical)
#   GATE 2  the ENGINE door: a freshly built .so loads the v14 cart,
#           runs frames, reports engine version 25, and reproduces the
#           state hash exactly on a second load (determinism through the
#           real engine, through the new opcode family)
#
# THE NEGATIVE BATTERY (each fire BY NAME through `lilac build` — the
# strict typing law's loud contract; the same door every cart walks):
#   - i64/u64 literal overflow (decimal, both directions)
#   - a bad character after the literal suffix
#   - i64 + int arithmetic (the cast is explicit)
#   - i64 + u64 arithmetic (the signednesses never mix implicitly)
#   - a mixed wide ternary (i64 arm vs fixed arm)
#   - i64() rejecting a fixed argument
#   - the local rebind gate (int local rebound as i64 in place)
#   - explicit i64/u64 field defaults (entity + pool — the one-cell law)
#   - THE V54 BUG CLOSE: an explicit non-+0.0 f64 default used to flow
#     SILENTLY (the low literal bits, a denormal lie on read-back) — now
#     loud, the same law f64/vec4 pool fields always had
#
# THE ENGINE FIRES (a ctypes driver on a fresh .so — by code, the loader's
# typed contract):
#   - version 17 (one past the CURRENT wire ceiling — was 15 before v55's
#     wide dispatch trailer, 16 before v56's locale trailer) -> ERR_VERSION (-2)
#   - version 13 on a v14 cart (a tampered header) -> ERR_BAD_HEADER (-6)
#     — the new opcode/tag floor gates: a pre-v14 runtime must reject
#     loudly, never soft-land the family as silent no-ops
#
# Green re-runs close it: GATE 0 + GATE 1 + GATE 2 again — FIRE 0 over 0.

set -u
ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
LILAC="$ROOT/compiler/target/release/lilac"
if [ ! -x "$LILAC" ]; then
  LILAC="$(command -v lilac || true)"
fi
if [ -z "${LILAC:-}" ] || [ ! -x "$LILAC" ]; then
  echo "v54_negtest: FAIL — no lilac binary (build the compiler first)"
  exit 1
fi

FIRED=0
MISS=0
GREEN=0

fire() { # fire <name> <needle> <source-text>
  local name="$1" needle="$2" src="$3"
  local tmp
  tmp="$(mktemp -d /tmp/lila_v54_neg.XXXXXX)"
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
G0=$(mktemp -d /tmp/lila_v54_g0.XXXXXX)
( cd "$ROOT/runtime/src" && "$LILAC" build test_i64_fixture.lila -o "$G0/fix.libyte" ) >/dev/null 2>&1
if cmp -s "$G0/fix.libyte" "$ROOT/runtime/src/test_i64_fixture.libyte"; then
  echo "  OK     test_i64_fixture.libyte == committed bytes"
  GREEN=$((GREEN + 1))
else
  miss "fixture regen (the committed .libyte drifted from its source)"
fi
rm -rf "$G0"

echo "== GATE 1: determinism + the additive claim =="
G1=$(mktemp -d /tmp/lila_v54_g1.XXXXXX)
( cd "$ROOT" && "$LILAC" build demo/diff_i64.lila -o "$G1/a.libyte" ) >/dev/null 2>&1
( cd "$ROOT" && "$LILAC" build demo/diff_i64.lila -o "$G1/b.libyte" ) >/dev/null 2>&1
if cmp -s "$G1/a.libyte" "$G1/b.libyte"; then
  echo "  OK     diff_i64.lila rebuilds byte-identical"
  GREEN=$((GREEN + 1))
else
  miss "diff_i64 determinism (two builds differ)"
fi
# the additive claim: an i64-free cart keeps its exact pre-v54 bytes
( cd "$ROOT" && "$LILAC" build demo/micro.lila -o "$G1/micro.libyte" ) >/dev/null 2>&1
if cmp -s "$G1/micro.libyte" "$ROOT/demo/micro.libyte"; then
  echo "  OK     micro.lila (i64-free) == committed pre-v54 bytes"
  GREEN=$((GREEN + 1))
else
  miss "additive claim (micro.lila drifted — i64-free carts must be byte-stable)"
fi
rm -rf "$G1"

echo "== GATE 2: the engine door — load, run, determinism =="
G2=$(mktemp -d /tmp/lila_v54_g2.XXXXXX)
if [ -x "$HOME/.local/zig/zig" ]; then ZIG="$HOME/.local/zig/zig"; else ZIG="$(command -v zig)"; fi
( cd "$ROOT" && "$ZIG" build-lib runtime/src/lila_c.zig -dynamic -O ReleaseFast -lc \
    -femit-bin="$G2/liblila_c.so" ) >/dev/null 2>&1 || true
if [ -f "$G2/liblila_c.so" ]; then
  ( cd "$ROOT" && "$LILAC" build demo/diff_i64.lila -o "$G2/cart.libyte" ) >/dev/null 2>&1
  if python3 - "$G2" << 'PYEOF' > "$G2/engine.log" 2>&1
import ctypes, sys, hashlib

g = sys.argv[1]
lib = ctypes.CDLL(f"{g}/liblila_c.so")
lib.lila_init.argtypes = [ctypes.c_char_p, ctypes.c_size_t]
lib.lila_init.restype = ctypes.c_int
lib.lila_frame.restype = None
lib.lila_state_hash.argtypes = [ctypes.c_uint]
lib.lila_state_hash.restype = ctypes.c_uint64
lib.lila_engine_version.restype = ctypes.c_int32

cart = open(f"{g}/cart.libyte", "rb").read()

def run(blob):
    rc = lib.lila_init(blob, len(blob))
    if rc != 0:
        return rc, None
    for f in range(60):
        lib.lila_frame()
    return 0, lib.lila_state_hash(59)

# green: the v14 cart loads and 60 frames are deterministic across reloads
rc1, h1 = run(cart)
rc2, h2 = run(cart)
assert rc1 == 0 and rc2 == 0, f"load failed: {rc1}, {rc2}"
assert h1 == h2 and h1 != 0, f"determinism: {h1:016x} vs {h2:016x}"
ev = lib.lila_engine_version()
assert ev == 28, f"engine version: want 28, got {ev}"  # v55 moved 25 -> 26; v56 moved 26 -> 27; v63 moved 27 -> 28

# FIRE 13: version 17 (one past the CURRENT wire ceiling) -> ERR_VERSION (-2)
# (v55's wide dispatch trailer made v15 legal; v56's locale trailer made
# v16 legal — the fire moved up with each ceiling)
t = bytearray(cart)
t[4] = 17
rc, _ = run(bytes(t))
assert rc == -2, f"version 17: want -2 (ERR_VERSION), got {rc}"

# FIRE 14: version 13 on a v14 cart -> ERR_BAD_HEADER (-6)
# (the opcode/tag floor gates: a pre-v14 reader must reject loudly,
#  never soft-land the family as silent no-ops)
t = bytearray(cart)
t[4] = 13
rc, _ = run(bytes(t))
assert rc == -6, f"version 13 on a v14 cart: want -6 (ERR_BAD_HEADER), got {rc}"

print(f"engine-door green + 2 fires: hash {h1:016x}, engine {ev}")
PYEOF
  then
    echo "  OK     $(tail -1 "$G2/engine.log")"
    GREEN=$((GREEN + 1))
    FIRED=$((FIRED + 2))
    echo "  FIRED  engine: version 17 -> ERR_VERSION (-2)"
    echo "  FIRED  engine: version 13 on a v14 cart -> ERR_BAD_HEADER (-6)"
  else
    miss "engine door (load/determinism/version or the tamper fires — see $G2/engine.log)"
    cat "$G2/engine.log" 2>/dev/null | tail -4
  fi
else
  miss "engine door (no .so built — is zig available?)"
fi
rm -rf "$G2"

echo "== THE COMPILER FIRES (each BY NAME) =="

fire "i64 literal overflow (one past MAX)" \
  "i64 literal out of range" \
'game { title: "t"  width: 64  height: 64 }
global { a: i64 }
fn init() { a = 9223372036854775808i64; }'

fire "u64 literal overflow (one past MAX)" \
  "u64 literal out of range" \
'game { title: "t"  width: 64  height: 64 }
global { b: u64 }
fn init() { b = 18446744073709551616u64; }'

fire "bad character after the i64 suffix" \
  "bad character after i64 literal suffix" \
'game { title: "t"  width: 64  height: 64 }
global { a: i64 }
fn init() { a = 5i64x; }'

fire "i64 + int needs the cast" \
  "bad operand types" \
'game { title: "t"  width: 64  height: 64 }
global { a: i64 }
fn init() { a = 5i64; }
fn update() { a = a + 1; }'

fire "i64 + u64 never mixes implicitly" \
  "bad operand types" \
'game { title: "t"  width: 64  height: 64 }
global { a: i64  b: u64 }
fn init() { a = 1i64; b = 2u64; }
fn update() { a = a + b; }'

fire "mixed wide ternary (i64 vs fixed arm)" \
  "mix with nothing" \
'game { title: "t"  width: 64  height: 64 }
global { a: i64  c: bool  b: fixed }
fn init() { a = c ? a : b; }'

fire "i64() rejects a fixed argument" \
  "i64() needs int/u64/f64" \
'game { title: "t"  width: 64  height: 64 }
global { a: i64 }
fn init() { a = i64(1.5); }'

fire "the local rebind gate (int -> i64 in place)" \
  "cannot rebind local" \
'game { title: "t"  width: 64  height: 64 }
fn init() {
  let a = 5;
  let a = 5i64;
}'

fire "explicit i64 entity default (one-cell law)" \
  "i64/u64 fields default to 0" \
'game { title: "t"  width: 64  height: 64 }
entity T { c: i64 = 5i64 }
fn init() { }'

fire "explicit u64 pool default (one-cell law)" \
  "i64/u64 fields default to 0" \
'game { title: "t"  width: 64  height: 64 }
pool S (8) { n: u64 = 1u64 }
fn init() { }'

fire "THE BUG CLOSE: silent non-+0.0 f64 default" \
  "f64 fields default to +0.0" \
'game { title: "t"  width: 64  height: 64 }
global { pi: f64 = 3.14159265358979d }
fn init() { }'

echo "== CLOSE: green re-runs =="
G3=$(mktemp -d /tmp/lila_v54_g3.XXXXXX)
( cd "$ROOT/runtime/src" && "$LILAC" build test_i64_fixture.lila -o "$G3/fix.libyte" ) >/dev/null 2>&1
( cd "$ROOT" && "$LILAC" build demo/diff_i64.lila -o "$G3/d.libyte" ) >/dev/null 2>&1
if cmp -s "$G3/fix.libyte" "$ROOT/runtime/src/test_i64_fixture.libyte" && [ -s "$G3/d.libyte" ]; then
  echo "  OK     the green baseline holds at the close"
  GREEN=$((GREEN + 1))
else
  miss "the closing green re-run"
fi
rm -rf "$G3"

echo "----"
echo "FIRED $FIRED  MISS $MISS  GREEN $GREEN"
if [ "$MISS" -gt 0 ]; then
  echo "v54_negtest: FAILED ($MISS misses)"
  exit 1
fi
echo "v54_negtest: ALL GREEN — FIRED $FIRED, GATES+GREEN $GREEN, MISS 0"
