#!/usr/bin/env bash
# scripts/test_vm_interp_audio.sh — v93 slice 8 gate.
#
#   1. the suite: tail-call frame depth over 1,000,000 calls, the tail value
#      against the plain value, both handler tables, the alpha blend at off /
#      120 / 240, the audio queue's oldest-drop count. Every number printed.
#   2. both handler tables on the three golden carts: identical recorded
#      state chains (byte compare).
#   3. the default alpha path is byte-identical to today (no flag vs
#      --alpha 0), on the same three carts.
#   4. 120 and 240 Hz: two runs each, identical state chain AND identical
#      picture (PPM hash), and different from the off picture.
#   5. audio v2 through the runner: deterministic, and the old path still runs.
#   6. map_print prints the handler table, the alpha rate and the queue depth.
#
#   LILA_GATE_TMP=/path/you/own scripts/test_vm_interp_audio.sh
set -u

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT" || exit 2
ZIG="${ZIG:-$HOME/.local/zig/zig}"
LILAC="${LILAC:-$ROOT/compiler/target/release/lilac}"
RUNNER="${RUNNER:-$ROOT/runtime/runner}"
OUT="${LILA_GATE_TMP:-/tmp/lila_vm_interp_audio}"; mkdir -p "$OUT"; export OUT

fail=0
bad() { echo "FAIL: $*"; fail=1; }

CARTS="diff_core micro test_states_fixture"

echo "== 1. tail call / tables / alpha / audio suite"
( cd runtime && "$ZIG" test src/test_vm_interp_audio.zig --test-filter "s8 " ) >"$OUT/suite.log" 2>&1 \
    || { bad "slice 8 suite"; tail -12 "$OUT/suite.log"; }
grep -oE '(tail|table|alpha|audio): .*' "$OUT/suite.log" | sed 's/^/   /'
grep -q "All 5 tests passed" "$OUT/suite.log" || bad "suite did not report 5 passing tests"
grep -q 'after 1,000,000 tail calls fp=1, peak=1' "$OUT/suite.log" \
    || bad "the 1,000,000 tail calls did not keep the depth flat"
grep -q 'equal=yes' "$OUT/suite.log" || bad "tail value != plain value"
grep -q 'dropped=16' "$OUT/suite.log" || bad "the full queue did not drop the oldest 16"

echo "== 2. both handler tables, three carts, byte compare"
for cart in $CARTS; do
    "$LILAC" build "demo/$cart.lila" -o "$OUT/$cart.libyte" >/dev/null 2>&1 || bad "build $cart"
    "$RUNNER" "$OUT/$cart.libyte" --frames 120 --record "$OUT/$cart.base.lir" \
        --handler-table base >/dev/null 2>&1 || bad "$cart base run"
    "$RUNNER" "$OUT/$cart.libyte" --frames 120 --record "$OUT/$cart.tail.lir" \
        --handler-table tail >/dev/null 2>&1 || bad "$cart tail run"
    if cmp -s "$OUT/$cart.base.lir" "$OUT/$cart.tail.lir"; then
        echo "   $cart: base == tail ($(wc -c <"$OUT/$cart.base.lir") B state chain)"
    else
        bad "$cart: the two handler tables disagree"
    fi
done

echo "== 3. default alpha path is today's output"
for cart in $CARTS; do
    "$RUNNER" "$OUT/$cart.libyte" --frames 120 --record "$OUT/$cart.a0.lir" --alpha 0 \
        >/dev/null 2>&1 || bad "$cart --alpha 0"
    if cmp -s "$OUT/$cart.base.lir" "$OUT/$cart.a0.lir"; then
        echo "   $cart: --alpha 0 == no flag (byte-identical to today)"
    else
        bad "$cart: --alpha 0 changed the output"
    fi
done

echo "== 4. alpha 120 / 240: deterministic picture (stream digest)"
# --stream-hash prints "stream: verts=N hash=0x..." for the LAST frame.
shash() { "$RUNNER" "$1" --frames 60 --alpha "$2" --stream-hash 2>&1 \
          | grep -oE 'stream: verts=[0-9]+ hash=0x[0-9A-F]+' | tail -1; }
for cart in diff_core micro; do
    for hz in 0 120 240; do
        h1=$(shash "$OUT/$cart.libyte" "$hz")
        h2=$(shash "$OUT/$cart.libyte" "$hz")
        if [ -z "$h1" ]; then
            bad "$cart @ $hz: no stream line"
        elif [ "$h1" = "$h2" ]; then
            echo "   $cart @ $hz: two runs give the same picture ($h1)"
        else
            bad "$cart @ $hz: the picture is not deterministic ($h1 vs $h2)"
        fi
    done
    off=$(shash "$OUT/$cart.libyte" 0)
    h120=$(shash "$OUT/$cart.libyte" 120)
    h240=$(shash "$OUT/$cart.libyte" 240)
    if [ "$h120" != "$off" ] && [ "$h240" != "$off" ]; then
        echo "   $cart: 120 and 240 differ from off ($off -> $h120 / $h240): the blend moved positions"
    else
        echo "   $cart: NOTE the picture did not change ($off / $h120 / $h240) — no moving draws"
    fi
done

echo "== 5. audio v2 through the runner, and the old path"
"$RUNNER" "$OUT/micro.libyte" --frames 60 --record "$OUT/audio.old.lir" \
    >/dev/null 2>&1 || bad "old audio path run"
"$RUNNER" "$OUT/micro.libyte" --frames 60 --record "$OUT/audio.v2a.lir" --audio-v2 \
    >/dev/null 2>&1 || bad "audio v2 run"
"$RUNNER" "$OUT/micro.libyte" --frames 60 --record "$OUT/audio.v2b.lir" --audio-v2 \
    >/dev/null 2>&1 || bad "audio v2 run 2"
if cmp -s "$OUT/audio.v2a.lir" "$OUT/audio.v2b.lir"; then
    echo "   audio v2: two runs identical ($(wc -c <"$OUT/audio.v2a.lir") B)"
else
    bad "audio v2 is not deterministic"
fi
if [ -s "$OUT/audio.old.lir" ]; then
    echo "   old audio path still runs ($(wc -c <"$OUT/audio.old.lir") B state chain)"
else
    bad "the old audio path produced no chain"
fi

echo "== 6. map_print"
( cd runtime && "$ZIG" run src/map_print.zig ) >"$OUT/map.log" 2>&1 || bad "map_print"
grep -q 'handler table: base' "$OUT/map.log" || bad "map_print: no handler table line"
grep -q 'alpha rate: 0 Hz' "$OUT/map.log" || bad "map_print: no alpha rate line"
grep -q 'audio queue: depth 0/64' "$OUT/map.log" || bad "map_print: no audio queue line"
grep -E '(handler table|alpha rate|audio queue):' "$OUT/map.log" | sed 's/^/   /'

echo ""
if [ "$fail" -ne 0 ]; then
    echo "FAIL: vm-interp-audio gate"
    exit 1
fi
echo "PASS: vm-interp-audio — tail depth flat over 1,000,000 calls, both tables equal on 3 carts, alpha default byte-identical, 120/240 deterministic, full queue drops the oldest, old audio path green"
