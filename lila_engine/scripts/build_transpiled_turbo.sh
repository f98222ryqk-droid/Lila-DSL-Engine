#!/usr/bin/env bash
# scripts/build_transpiled_turbo.sh — rebuild the transpiled Turbo Rush cart
# from the UNMODIFIED pinned HTML with the real transpile pipeline.
#
#   1. check demo/turbo_rush/turbo_rush_source.html exact bytes + sha256
#   2. node --expose-internals scripts/js_front.mjs <html> -o turbo_rush/turbo_rush_html.lila
#      (Acorn HTML/JS frontend -> LILA, mechanical lowering to DOM_OP/js shims)
#   3. lilac ssa --verify (LILA-SSA before lowering)
#   4. lilac build -> turbo_rush/turbo_rush_html.libyte
#
# The cart needs the larger general engine profile (mem_mb=8, max_fns=512,
# max_instr=400000, max_pool=65535). The script writes that profile to
# runtime/src/engine_config.zig only for the lilac build and restores the
# committed default config on exit (the default web/lila.wasm is untouched).
#
# Usage: scripts/build_transpiled_turbo.sh [--check]
#   --check  build into a temp dir and compare with the committed cart; do
#            not write the committed files (provenance/reproducibility gate).
set -euo pipefail
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT"
export PATH="$HOME/.cargo/bin:/usr/local/bin:$PATH"
LILAC="${LILAC:-$ROOT/compiler/target/release/lilac}"
SRC="$ROOT/demo/turbo_rush/turbo_rush_source.html"
PIN_SHA="b331a246c15f4bc316c4de04b0b63d3eb7fca8d5605aa6e6761b804be659b396"
PIN_BYTES="175236"
LILA_OUT="$ROOT/turbo_rush/turbo_rush_html.lila"
CART_OUT="$ROOT/turbo_rush/turbo_rush_html.libyte"
CHECK=0
[ "${1:-}" = "--check" ] && CHECK=1

[ -x "$LILAC" ] || { echo "error: no lilac at $LILAC" >&2; exit 2; }
command -v node >/dev/null 2>&1 || { echo "error: node not found" >&2; exit 2; }

bytes="$(wc -c < "$SRC")"
sha="$(sha256sum "$SRC" | cut -d' ' -f1)"
if [ "$bytes" != "$PIN_BYTES" ] || [ "$sha" != "$PIN_SHA" ]; then
    echo "error: source pin mismatch (bytes=$bytes sha256=$sha)" >&2; exit 1
fi

TMP="$(mktemp -d)"
CFG="$ROOT/runtime/src/engine_config.zig"
cp "$CFG" "$TMP/engine_config.orig.zig"
restore_cfg() { cp "$TMP/engine_config.orig.zig" "$CFG" 2>/dev/null || true; }
cleanup() { restore_cfg; rm -rf "$TMP"; }
trap cleanup EXIT

LILA_TMP="$TMP/turbo_rush_html.lila"
CART_TMP="$TMP/turbo_rush_html.libyte"

echo "-- [1] js_front: pinned HTML -> LILA"
node --expose-internals "$ROOT/scripts/js_front.mjs" "$SRC" -o "$LILA_TMP" --seed-name "Gate Driver" > "$TMP/js_front.log" 2>&1
tail -1 "$TMP/js_front.log"

(
    # shellcheck source=/dev/null
    source "$ROOT/scripts/engine_profiles.sh"
    load_profile custom
    apply_override mem_mb=8
    apply_override max_fns=512
    apply_override max_instr=400000
    apply_override max_pool=65535
    engine_write_config web_js "$CFG"
)

echo "-- [2] lilac ssa --verify + lilac build"
"$LILAC" ssa "$LILA_TMP" --format bin --out "$TMP/game.ssa" > "$TMP/ssa.log" 2>&1
"$LILAC" ssa --verify "$TMP/game.ssa" > "$TMP/verify.log" 2>&1
tail -1 "$TMP/ssa.log"
tail -1 "$TMP/verify.log"
"$LILAC" build "$LILA_TMP" -o "$CART_TMP" > "$TMP/build.log" 2>&1

restore_cfg

lila_sha="$(sha256sum "$LILA_TMP" | cut -d' ' -f1)"
cart_sha="$(sha256sum "$CART_TMP" | cut -d' ' -f1)"
cart_bytes="$(wc -c < "$CART_TMP")"

if [ "$CHECK" = "1" ]; then
    ok=1
    [ -s "$CART_OUT" ] || { echo "MISSING committed cart $CART_OUT" >&2; ok=0; }
    cmp -s "$LILA_TMP" "$LILA_OUT" || { echo "MISMATCH committed $LILA_OUT" >&2; ok=0; }
    cmp -s "$CART_TMP" "$CART_OUT" || { echo "MISMATCH committed $CART_OUT" >&2; ok=0; }
    echo "rebuild: .lila $lila_sha ($(wc -c < "$LILA_TMP") B), cart $cart_sha ($cart_bytes B)"
    if [ "$ok" = "1" ]; then cleanup; trap - EXIT; echo "TRANSPILED CART REBUILD: PASS (byte-identical to committed files)"; exit 0; fi
    echo "TRANSPILED CART REBUILD: FAIL"; exit 1
fi

cp "$LILA_TMP" "$LILA_OUT"
cp "$CART_TMP" "$CART_OUT"
echo "wrote turbo_rush/turbo_rush_html.lila ($(wc -c < "$LILA_OUT") B, sha256 $lila_sha)"
echo "wrote turbo_rush/turbo_rush_html.libyte ($cart_bytes B, sha256 $cart_sha)"
cleanup
trap - EXIT
