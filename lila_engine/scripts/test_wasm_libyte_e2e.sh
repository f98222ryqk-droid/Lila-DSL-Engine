#!/usr/bin/env bash
# scripts/test_wasm_libyte_e2e.sh — Slice V1 gate: a real `.libyte` cart runs
# end to end in Node AND real Chromium (Playwright) through a FRESH wasm.zig
# build, and every tier's wyhash state chain equals the native runner's.
#
# Proves, in one run:
#   1. `zig build-exe runtime/src/wasm.zig` (wasm32-freestanding, simd128,
#      ReleaseSmall) produces the guest used by both web tiers.
#   2. 12 demo carts are compiled fresh with lilac and executed for 30 frames
#      in three engines: the native runner (--noauto --no-audio, ABI state
#      hash), Node (scripts/wasm_diff.mjs) and Chromium (Playwright,
#      scripts/wasm_libyte_browser.mjs).
#   3. every engine agrees on the final wyhash state value: 12/12 carts,
#      0 mismatches.
#
# --sabotage: flip exactly one bit in a built cart, assert the flip landed,
# then prove both web tiers disagree with the native run (or refuse the cart)
# and exit non-zero.
#
# Usage: scripts/test_wasm_libyte_e2e.sh
#        scripts/test_wasm_libyte_e2e.sh --sabotage
set -u

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT" || exit 2
ZIG="${ZIG:-$HOME/.local/zig/zig}"
LILAC="${LILAC:-$ROOT/compiler/target/release/lilac}"
RUNNER="${RUNNER:-$ROOT/runtime/runner}"
OUT="${LILA_GATE_TMP:-${TMPDIR:-/tmp}/lila_wasm_libyte_e2e}"
FRAMES=30
SAMPLE=10
CARTS=(
  demo/micro.lila
  demo/diff_core.lila
  demo/diff_pool.lila
  demo/diff_vec4.lila
  demo/diff_f64.lila
  demo/delay.lila
  demo/phys3d.lila
  demo/phys3d_bodies.lila
  demo/phys3d_spin.lila
  demo/phys3d_capsules.lila
  demo/phys3d_car.lila
  demo/audio_mixer.lila
)
SABOTAGE=0
[ "${1:-}" = "--sabotage" ] && SABOTAGE=1

rm -rf "$OUT"; mkdir -p "$OUT" || exit 2
PASS=0; FAIL=0
ok()  { PASS=$((PASS + 1)); echo "PASS: $*"; }
bad() { FAIL=$((FAIL + 1)); echo "FAIL: $*"; }

[ -x "$ZIG" ] || { echo "test_wasm_libyte_e2e: no zig at $ZIG" >&2; exit 2; }
[ -x "$LILAC" ] || { echo "test_wasm_libyte_e2e: no lilac at $LILAC" >&2; exit 2; }
[ -x "$RUNNER" ] || { echo "test_wasm_libyte_e2e: no runner at $RUNNER" >&2; exit 2; }
command -v node >/dev/null 2>&1 || { echo "test_wasm_libyte_e2e: node is required" >&2; exit 2; }

echo "== 0. fresh wasm.zig build =="
( cd runtime && "$ZIG" build-exe src/wasm.zig -target wasm32-freestanding \
    -mcpu=generic+simd128 -fno-entry -rdynamic -O ReleaseSmall \
    -femit-bin="$OUT/fresh.wasm" ) > "$OUT/wasm_build.log" 2>&1
if [ -s "$OUT/fresh.wasm" ]; then
    ok "fresh wasm.zig build: $(stat -c%s "$OUT/fresh.wasm") B, sha256 $(sha256sum "$OUT/fresh.wasm" | cut -d' ' -f1 | cut -c1-16)…"
else
    bad "fresh wasm.zig build failed"; tail -10 "$OUT/wasm_build.log"; exit 1
fi

echo "== 1. Playwright + Chromium preflight =="
if bash "$ROOT/scripts/preflight_playwright.sh" > "$OUT/playwright.log" 2>&1; then
    ok "$(tail -1 "$OUT/playwright.log")"
else
    bad "Playwright preflight failed"; tail -5 "$OUT/playwright.log"; exit 1
fi
PW_DIR="${LILA_PLAYWRIGHT_DIR:-$ROOT/build/playwright}"
if [ -f "$PW_DIR/env.sh" ]; then
    # shellcheck disable=SC1091
    . "$PW_DIR/env.sh"
    export LD_LIBRARY_PATH
    ok "Chromium shared-library path from $PW_DIR/env.sh"
fi

native_hash() { # native_hash <cart> -> ABI state hash after FRAMES frames
    ( cd "$OUT" && "$RUNNER" "$1" --noauto --no-audio --frames "$FRAMES" --state-hash-abi ) 2>&1 \
        | grep -oE 'state hash \(abi\): 0x[0-9A-Fa-f]+' | head -1 | grep -oE '0x[0-9A-Fa-f]+' \
        | tr 'a-f' 'A-F'
}
node_hash() { # node_hash <cart>
    LILA_WASM="$OUT/fresh.wasm" node "$ROOT/scripts/wasm_diff.mjs" "$1" "$FRAMES" "$SAMPLE" 2>&1 \
        | grep -E '^END ' | tail -1 | grep -oE 'hash=0x[0-9A-Fa-f]+' | sed 's/hash=//' | tr 'a-f' 'A-F'
}
browser_hash() { # browser_hash <cart>
    node "$ROOT/scripts/wasm_libyte_browser.mjs" "$OUT/fresh.wasm" "$1" "$FRAMES" "$SAMPLE" 2>&1 \
        | grep -E '^END ' | tail -1 | grep -oE 'hash=0x[0-9A-Fa-f]+' | sed 's/hash=//' | tr 'a-f' 'A-F'
}

echo "== 2. $(( ${#CARTS[@]} )) carts: native vs Node vs Chromium =="
if [ "$SABOTAGE" -eq 1 ]; then
    cart_src="${CARTS[0]}"
    "$LILAC" build "$cart_src" -o "$OUT/sab_cart.libyte" > "$OUT/sab_build.log" 2>&1 \
        || { bad "sabotage cart build failed"; exit 1; }
    cp "$OUT/sab_cart.libyte" "$OUT/sab_cart_flipped.libyte"
    python3 - "$OUT/sab_cart_flipped.libyte" <<'PY'
import sys
p = sys.argv[1]
b = bytearray(open(p, "rb").read())
# Offset 16 is inside the cart's version/header word: the guest must refuse
# the cart (or diverge) once one bit changes there.
off = 16
assert len(b) > off
old = b[off]
b[off] ^= 0x01
open(p, "wb").write(b)
print("bit flipped at cart offset %d (0x%02X -> 0x%02X)" % (off, old, b[off]))
PY
    if cmp -s "$OUT/sab_cart.libyte" "$OUT/sab_cart_flipped.libyte"; then
        echo "SABOTAGE bitflip did NOT land"
        exit 2
    fi
    echo "SABOTAGE bitflip landed (1 bit flipped in $cart_src cart at offset 16)"
    want="$(native_hash "$OUT/sab_cart.libyte")"
    node_got="$(node_hash "$OUT/sab_cart_flipped.libyte")"
    browser_got="$(browser_hash "$OUT/sab_cart_flipped.libyte")"
    echo "  native clean=${want:-none} node flipped=${node_got:-refused} chromium flipped=${browser_got:-refused}"
    if [ -n "$node_got" ] && [ "$node_got" = "$want" ] && [ -n "$browser_got" ] && [ "$browser_got" = "$want" ]; then
        echo "SABOTAGE bitflip survived (both web tiers still match native)"
        exit 1
    fi
    echo "SABOTAGE bitflip landed and both web tiers went RED against native"
    exit 1
fi

mismatches=0
for cart in "${CARTS[@]}"; do
    name="$(basename "$cart" .lila)"
    libyte="$OUT/$name.libyte"
    if ! "$LILAC" build "$cart" -o "$libyte" > "$OUT/build_$name.log" 2>&1 || [ ! -s "$libyte" ]; then
        bad "cart build failed: $cart"; tail -3 "$OUT/build_$name.log"; mismatches=$((mismatches + 1)); continue
    fi
    native="$(native_hash "$libyte")"
    node_h="$(node_hash "$libyte")"
    browser_h="$(browser_hash "$libyte")"
    if [ -n "$native" ] && [ "$node_h" = "$native" ] && [ "$browser_h" = "$native" ]; then
        echo "  ok   $name native=$native node=$node_h chromium=$browser_h"
    else
        echo "  FAIL $name native=${native:-none} node=${node_h:-none} chromium=${browser_h:-none}"
        mismatches=$((mismatches + 1))
    fi
done
if [ "$mismatches" -eq 0 ]; then
    ok "${#CARTS[@]} carts executed in Node and Chromium: wyhash state parity with the native runner, 0 mismatches"
else
    bad "$mismatches cart(s) differ across tiers"
fi

echo
echo "V1_GATE carts=${#CARTS[@]} mismatches=$mismatches PASS=$PASS FAIL=$FAIL"
[ "$FAIL" -eq 0 ]
