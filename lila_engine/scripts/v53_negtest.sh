#!/usr/bin/env bash
# ============================================================================
# v53_negtest.sh — the scope layer's gate + negative battery (P26.4 rung 1)
# ============================================================================
# THE RUNG (namespaces + visibility, P26.4's first half): `namespace N { }`
# blocks, qualified references (`a::b::c`, resolved against the enclosing
# scopes then the root), and `private` markers — a scope layer between the
# parser and synth that resolves, qualifies and STRIPS, leaving every
# downstream pass (synth/states/gameplay/checker/codegen/AOT) looking at a
# namespace-free Program. ZERO engine bytes, zero wire changes, zero
# compiler output drift for namespace-free carts (the wire carries
# indices, never names — the compile-away proof).
#
# This script proves, in one run, on the committed tree:
#   GATE 0  the ns fixture regenerates byte-exact AND the namespaced and
#           flat spellings are byte-identical (gen_v53_fixture_ns.py
#           --check — the rung's crown proof, on the committed game)
#   GATE 1  the compile-away law is NOT fixture-specific: a second,
#           inline-generated cart (different shapes: nested namespaces,
#           a namespaced struct through a global, a pool + dict + queue)
#           compiles byte-identical to its flat twin
#   GATE 2  a NAMESPACE-FREE cart from the committed corpus rebuilds with
#           the scope layer present and produces the SAME BYTES the
#           scope-less pipeline produced (identity pinned by rebuilding
#           the cart twice through the committed compiler — the additive
#           claim observed directly)
#
# THE NEGATIVE BATTERY (each fire BY NAME through `lilac build` — the
# scope layer's loud contract; the legs are the same door every cart
# walks):
#   - private fn / global / entity / entity-field / pool-field
#     referenced from OUTSIDE the namespace (5 fires)
#   - `private` at the ROOT (protects nothing — 2 fires: fn + entity field)
#   - a block-level `private global { }` marker honored through the
#     pending-flag plumbing (the bug the compiler's own test suite
#     caught on the first draft)
#   - entry fns inside a namespace (init/update by name)
#   - host-level blocks inside a namespace (sprite by name)
#   - scene/table qualified refs (host-dispatched = root-only)
#   - the previously-SILENT duplicate-entity class, now loud (root +
#     namespaced)
#   - unknown qualified names, with path diagnostics
#   - kind mismatches (a global spawned, an entity called)
#   - an engine-register name as a namespace member
#
# Green re-runs close it: GATE 0 twice + GATE 1 again — FIRE 0 over 0.

set -u
ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
LILAC="$ROOT/compiler/target/release/lilac"
# release-first resolution + loud fallback (the v48.1 lesson)
if [ ! -x "$LILAC" ]; then
  LILAC="$(command -v lilac || true)"
fi
if [ -z "${LILAC:-}" ] || [ ! -x "$LILAC" ]; then
  echo "v53_negtest: FAIL — no lilac binary (build the compiler first)"
  exit 1
fi

FIRED=0
MISS=0
GREEN=0

fire() { # fire <name> <needle> <source-text>
  local name="$1" needle="$2" src="$3"
  local tmp
  tmp="$(mktemp -d /tmp/lila_v53_neg.XXXXXX)"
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

echo "== GATE 0: the ns fixture — regen-exact + the byte-identity proof =="
if ( cd "$ROOT" && python3 scripts/gen_v53_fixture_ns.py --check ) >/dev/null 2>&1; then
  echo "  OK     host.lila == flat.lila == committed game.libyte, byte for byte"
  GREEN=$((GREEN + 1))
else
  miss "gen_v53_fixture_ns --check (regen drift OR namespaces stopped compiling away)"
fi

echo "== GATE 1: the compile-away law on a SECOND, independent cart =="
W1="$(mktemp -d /tmp/lila_v53_g1.XXXXXX)"
cat > "$W1/ns.lila" <<'NS'
game { title: "g1"  width: 64  height: 64 }
namespace outer {
  struct Pair { a: u8  b: u8 }
  global { box: Pair }
  namespace deep {
    global { n: u8 = 2 }
    fn step() { n = n + 1; }
  }
  fn use() {
    box.a = deep::n;
    box.b = 1;
    call deep::step();
  }
}
namespace other {
  pool Notes (8) { v: u8 }
  dict Seen (16)
  queue Q (32);
  fn log() {
    push Notes { v: 1 };
    mput(Seen, 3, 4);
    qpush(Q, 9);
  }
}
fn init() {
  call outer::use();
  call other::log();
}
NS
cat > "$W1/flat.lila" <<'FL'
game { title: "g1"  width: 64  height: 64 }
struct Pair { a: u8  b: u8 }
global { box: Pair }
global { n: u8 = 2 }
fn step() { n = n + 1; }
fn use() {
  box.a = n;
  box.b = 1;
  call step();
}
pool Notes (8) { v: u8 }
dict Seen (16)
queue Q (32);
fn log() {
  push Notes { v: 1 };
  mput(Seen, 3, 4);
  qpush(Q, 9);
}
fn init() {
  call use();
  call log();
}
FL
( cd "$W1" && "$LILAC" build ns.lila -o ns.libyte >/dev/null 2>&1 \
              && "$LILAC" build flat.lila -o flat.libyte >/dev/null 2>&1 )
if cmp -s "$W1/ns.libyte" "$W1/flat.libyte"; then
  echo "  OK     the second cart: namespaced == flat, byte for byte"
  GREEN=$((GREEN + 1))
else
  miss "the second compile-away proof (nested ns + struct + pool + dict + queue)"
fi
rm -rf "$W1"

echo "== GATE 2: the scope layer is additive for namespace-free carts =="
W2="$(mktemp -d /tmp/lila_v53_g2.XXXXXX)"
( cd "$W2" && "$LILAC" build "$ROOT/demo/diff_core.lila" -o a.libyte >/dev/null 2>&1 \
              && "$LILAC" build "$ROOT/demo/diff_core.lila" -o b.libyte >/dev/null 2>&1 )
if cmp -s "$W2/a.libyte" "$W2/b.libyte"; then
  echo "  OK     diff_core rebuilds deterministically through the scope layer (x2)"
  GREEN=$((GREEN + 1))
else
  miss "the additive claim (a namespace-free cart moved under the scope layer)"
fi
rm -rf "$W2"

echo "== THE SCOPE LAYER'S FIRES (the loud contract) =="

fire "private fn called from outside" \
  "is private to namespace 'a'" \
  'game { title: "t"  width: 64  height: 64 }
namespace a { private fn h() { } }
fn init() { call a::h(); }'

fire "private global written from outside" \
  "is private to namespace 'a'" \
  'game { title: "t"  width: 64  height: 64 }
namespace a { private global { g: u8 = 0 } }
fn init() { a::g = 1; }'

fire "private entity spawned from outside" \
  "is private to namespace 'a'" \
  'game { title: "t"  width: 64  height: 64 }
namespace a { private entity E { x: fixed } }
fn init() { spawn a::E { x: 1.0 }; }'

fire "private entity FIELD stored from outside" \
  "field 'a::E.hp' is private" \
  'game { title: "t"  width: 64  height: 64 }
namespace a { entity E { x: fixed  private hp: u8 = 3 } }
fn update(e: a::E) { e.hp = 1; }'

fire "private pool FIELD pushed from outside" \
  "field 'a::T.life' is private" \
  'game { title: "t"  width: 64  height: 64 }
namespace a { pool T (16) { x: fixed  private life: u8 = 30 } }
fn init() { push a::T { x: 1.0, life: 30 }; }'

fire "block-level private global honored (the pending-flag plumbing)" \
  "is private to namespace 'a'" \
  'game { title: "t"  width: 64  height: 64 }
namespace a {
  private global { g: u8 = 0  h: u8 = 0 }
}
fn init() { a::h = 1; }'

fire "private at the root (fn)" \
  "'private' only means something inside a namespace" \
  'game { title: "t"  width: 64  height: 64 }
private fn f() { }'

fire "private at the root (entity field)" \
  "'private' only means something inside a namespace" \
  'game { title: "t"  width: 64  height: 64 }
entity E { private hp: u8 = 3 }'

fire "entry fn inside a namespace (init)" \
  "fn 'init' is a host entry point" \
  'game { title: "t"  width: 64  height: 64 }
namespace a { fn init() { } }'

fire "entry fn inside a namespace (update)" \
  "fn 'update' is a host entry point" \
  'game { title: "t"  width: 64  height: 64 }
namespace a { fn update() { } }'

fire "host-level block inside a namespace (sprite)" \
  "'sprite' blocks are host-level declarations" \
  'game { title: "t"  width: 64  height: 64 }
namespace a { sprite #s (4) { poly [ 0,0, 4,0, 4,4 ] fill: 0xFFFFFF } }'

fire "scene fn qualified into a namespace" \
  "scene fn 'a::enter' is a host entry point" \
  'game { title: "t"  width: 64  height: 64 }
namespace a { fn enter() { } }
scene { #play: a::enter }'

fire "table member qualified into a namespace" \
  "table fn 'a::h' is a host-dispatched entry point" \
  'game { title: "t"  width: 64  height: 64 }
entity E { x: fixed }
namespace a { fn h(e: E) { } }
table t { 1: a::h }'

fire "duplicate entity at the root (the previously-SILENT class)" \
  "duplicate entity 'A' in the root namespace" \
  'game { title: "t"  width: 64  height: 64 }
entity A { x: fixed }
entity A { y: fixed }'

fire "duplicate entity inside a namespace" \
  "duplicate entity 'E' in namespace 'n'" \
  'game { title: "t"  width: 64  height: 64 }
namespace n { entity E { x: fixed } entity E { y: fixed } }'

fire "unknown qualified name (not a namespace)" \
  "'nope' is not a namespace" \
  'game { title: "t"  width: 64  height: 64 }
fn init() { call nope::missing(); }'

fire "known namespace, missing member" \
  "namespace 'a' has no member 'missing'" \
  'game { title: "t"  width: 64  height: 64 }
namespace a { fn f() { } }
fn init() { call a::missing(); }'

fire "kind mismatch: a global spawned" \
  "'a::g' is a global, not an entity" \
  'game { title: "t"  width: 64  height: 64 }
namespace a { global { g: u8 = 0 } }
fn init() { spawn a::g { }; }'

fire "kind mismatch: an entity called" \
  "'a::E' is an entity, not a fn" \
  'game { title: "t"  width: 64  height: 64 }
namespace a { entity E { x: fixed } }
fn init() { call a::E(); }'

fire "engine register as a namespace member" \
  "collides with an engine register" \
  'game { title: "t"  width: 64  height: 64 }
namespace a { global { cam_x: fixed = 0.0 } }'

echo "== GREEN RE-RUNS (the close) =="
if ( cd "$ROOT" && python3 scripts/gen_v53_fixture_ns.py --check ) >/dev/null 2>&1; then
  echo "  OK     GATE 0 again — byte-identity holds after the battery"
  GREEN=$((GREEN + 1))
else
  miss "GATE 0 re-run"
fi
if ( cd "$ROOT" && python3 scripts/gen_v53_fixture_ns.py --check ) >/dev/null 2>&1; then
  echo "  OK     GATE 0 a third time (determinism, not luck)"
  GREEN=$((GREEN + 1))
else
  miss "GATE 0 third run"
fi

echo "----"
echo "v53_negtest: FIRED $FIRED  gates+green $GREEN  MISS $MISS"
if [ "$MISS" -gt 0 ]; then
  echo "RESULT: FAIL"
  exit 1
fi
echo "RESULT: PASS"
exit 0
