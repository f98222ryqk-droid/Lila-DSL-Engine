#!/usr/bin/env bash
# scripts/test_spawn_stack.sh — THE SPAWN FREE GATE.
#
# The bug: a `spawn` STATEMENT leaves its handle cell on the value stack, and
# `popFrame` never gave the window back. The depth therefore grew by one cell
# per spawn statement per call until it reached the 512-cell cap, where
# `push` silently DROPS live values. The C tier did not show it because its
# vreg epilogue (`st->sp = sp0 + net`) trims the same cells at fn exit — so
# the tiers disagreed on the entity rows.
#
# Leg 1 (the fix): demo/spawn_free.lila is the smallest cart that fills the
# stack. It must run 600 frames BIT-IDENTICAL on the interpreter and on BOTH
# compiled tiers (C and LLVM), twice over, with frame 0 at the pinned hash.
# Leg 2 (corruption): the same cart is run against a BRIDGE BUILT FROM A
# PATCHED COPY of runtime/src with the popFrame restore deleted. It must
# FAIL BY NAME ("frame 0 hash mismatch"), and the gate refuses to pass if the
# patch did not apply (an unpatched copy would make the leg vacuous).
#
# Needs: compiler/target/release/lilac, zig on PATH (or $ZIG), gcc.
# Usage: scripts/test_spawn_stack.sh
set -uo pipefail
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
LILAC="${LILAC:-$ROOT/compiler/target/release/lilac}"
ZIG="${ZIG:-$HOME/.local/zig/zig}"
CART=demo/spawn_free.lila
FRAMES=600
FRAME0=931f3028536551cf # measured with the free in place (see STATE.md ledger)

fail() { echo "FAIL: $*"; exit 1; }
[ -x "$LILAC" ] || fail "no lilac at '$LILAC' — (cd compiler && cargo build --release)"
command -v "$ZIG" >/dev/null 2>&1 || [ -x "$ZIG" ] || fail "no zig at '$ZIG'"

TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT

# ---- leg 1: the fix holds on both tiers --------------------------------
echo "== LEG 1: $CART runs 600 frames identical on the interpreter and both compiled tiers"
( cd "$ROOT" && "$LILAC" build "$CART" -o "$TMP/spawn_free.libyte" ) >"$TMP/build.log" 2>&1 \
    || { cat "$TMP/build.log"; fail "cannot build $CART"; }
( cd "$ROOT" && bash scripts/run_diff.sh "$CART" "$FRAMES" ) >"$TMP/good.log" 2>&1 \
    || { tail -8 "$TMP/good.log"; fail "the differential failed on $CART"; }
grep -q '^PASS 1  FAIL 0$' "$TMP/good.log" \
    || { tail -8 "$TMP/good.log"; fail "the differential did not pass on $CART"; }
BASE="${TMPDIR:-/tmp}"
for tier in c LLVM; do
    d="$tier"; [ "$tier" = "LLVM" ] && d=ll
    log="$BASE/aotdiff/spawn_free.$d/run.log"
    [ -s "$log" ] || fail "no $tier run log at '$log'"
    grep -q "ALL $FRAMES FRAMES BIT-IDENTICAL" "$log" \
        || { tail -3 "$log"; fail "$tier tier is not bit-identical over $FRAMES frames"; }
    got="$(grep -o 'first [0-9a-f]*' "$log" | head -1 | awk '{print $2}')"
    [ "$got" = "$FRAME0" ] \
        || fail "$tier frame 0 hash is $got, pinned $FRAME0 (the free moved — re-measure, do not bless)"
done
echo "PASS: interpreter = C = LLVM over $FRAMES frames; frame 0 $FRAME0"

# ---- leg 2: revert the free in a patched copy -> must fail by name -----
echo "== LEG 2: corruption — the popFrame restore deleted from a copy of runtime/src"
cp -r "$ROOT/runtime/src" "$TMP/corrupt"
python3 - "$TMP/corrupt/vm.zig" <<'PY' || fail "could not patch the corrupt copy"
import sys
p = sys.argv[1]
src = open(p).read()
needle = "    st().sp = sp_base[st().fp];\n"
if src.count(needle) != 1:
    sys.exit("the free line is not there exactly once (found %d) — the leg would be vacuous"
             % src.count(needle))
open(p, "w").write(src.replace(needle, ""))
PY
( cd "$ROOT" && LILA_RUNTIME_SRC="$TMP/corrupt" bash scripts/run_diff.sh "$CART" "$FRAMES" ) \
    >"$TMP/bad.log" 2>&1
rc=$?
[ "$rc" -ne 0 ] || { tail -6 "$TMP/bad.log"; fail "the reverted free still passed the differential"; }
grep -q "frame 0 hash mismatch" "$BASE/aotdiff/spawn_free.c/run.log" \
    || { tail -6 "$TMP/bad.log"; fail "the reverted free did not fail by name at frame 0"; }
echo "FIRE: reverted free -> $(grep -m1 'frame 0 hash mismatch' "$BASE/aotdiff/spawn_free.c/run.log")"

# ---- leave the shared bridge built from the REAL sources --------------
( cd "$ROOT" && bash scripts/run_diff.sh "$CART" "$FRAMES" ) >"$TMP/again.log" 2>&1 \
    || { tail -6 "$TMP/again.log"; fail "the clean re-run failed (the shared .so is stale)"; }
grep -q '^PASS 1  FAIL 0$' "$TMP/again.log" || fail "the clean re-run did not pass"

echo "PASS: spawn free — 2 legs (both tiers $FRAMES frames; reverted free caught by name)"
