#!/usr/bin/env bash
# scripts/build_transpiled_turbo_ssa.sh — rebuild the Turbo Rush cart from the
# pinned HTML through the new Rust front end only:
#   pin check -> lilac js-parse -> lilac js-lower -> lilac js-host
#   -> lilac ssa --verify -> lilac build (old script's engine profile)
#
# Writes NEW files only: web/turbo_rush_ssa_html.lila and
# web/turbo_rush_ssa_html.libyte. The old cart, old build script, old wasm and
# old pages are never modified. The engine profile is written to
# runtime/src/engine_config.zig only for the lilac build and restored on exit.
#
# Usage: scripts/build_transpiled_turbo_ssa.sh [--out-dir DIR]
#   --out-dir DIR  write the .lila and .libyte into DIR (default: web/)
export LILA_JS_JSRT=1
set -euo pipefail
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT"
export PATH="$HOME/.cargo/bin:/usr/local/bin:$PATH"
LILAC="${LILAC:-$ROOT/compiler/target/release/lilac}"
SRC="$ROOT/demo/turbo_rush/turbo_rush_source.html"
PIN_SHA="b331a246c15f4bc316c4de04b0b63d3eb7fca8d5605aa6e6761b804be659b396"
PIN_BYTES="175236"
OUT_DIR="$ROOT/web"
if [ "${1:-}" = "--out-dir" ]; then
    [ -n "${2:-}" ] || { echo "error: --out-dir needs a directory" >&2; exit 2; }
    OUT_DIR="$2"
fi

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

LILA_TMP="$TMP/turbo_rush_ssa_html.lila"
CART_TMP="$TMP/turbo_rush_ssa_html.libyte"
SCRIPT_TMP="$TMP/turbo_rush_script.js"

echo "-- [1] pin + js-parse (new Rust parser)"
node --expose-internals "$ROOT/scripts/js_construct_inventory.mjs" --extract "$SCRIPT_TMP" > "$TMP/extract.log" 2>&1
tail -1 "$TMP/extract.log"
"$LILAC" js-parse "$SCRIPT_TMP" > "$TMP/parse.log" 2>&1
tail -1 "$TMP/parse.log"
grep -q '^skipped: 0$' "$TMP/parse.log" || { echo "error: js-parse skipped nodes" >&2; exit 1; }

echo "-- [2] js-lower (Rust AST -> LILA, LILA-SSA verify + gen_ssa)"
"$LILAC" js-lower "$SRC" --out "$LILA_TMP" > "$TMP/lower.log" 2>&1
tail -1 "$TMP/lower.log"
grep -q '^skipped: 0$' "$TMP/lower.log" || { echo "error: js-lower skipped nodes" >&2; exit 1; }
grep -q '^ssa-verify: OK$' "$TMP/lower.log" || { echo "error: js-lower SSA verify failed" >&2; exit 1; }
grep -q '^ssa-f64-ops: 0$' "$TMP/lower.log" || { echo "error: unexpected f64 ops in lowered SSA" >&2; exit 1; }

echo "-- [3] js-host (typed host surface check)"
"$LILAC" js-host "$SRC" --out "$TMP/host.md" --json "$TMP/host.json" > "$TMP/host.log" 2>&1
grep -E '^-? ?(Distinct intrinsics|Total host call sites|Unresolved host calls|Untyped host calls):' "$TMP/host.log"

echo "-- [4] lilac ssa --verify + lilac build (old script's engine profile)"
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
"$LILAC" ssa "$LILA_TMP" --format bin --out "$TMP/game.ssa" > "$TMP/ssa.log" 2>&1
tail -1 "$TMP/ssa.log"
"$LILAC" ssa --verify "$TMP/game.ssa" > "$TMP/verify.log" 2>&1
tail -1 "$TMP/verify.log"
"$LILAC" build "$LILA_TMP" -o "$CART_TMP" > "$TMP/build.log" 2>&1
restore_cfg

mkdir -p "$OUT_DIR"
cp "$LILA_TMP" "$OUT_DIR/turbo_rush_ssa_html.lila"
cp "$CART_TMP" "$OUT_DIR/turbo_rush_ssa_html.libyte"
lila_sha="$(sha256sum "$OUT_DIR/turbo_rush_ssa_html.lila" | cut -d' ' -f1)"
cart_sha="$(sha256sum "$OUT_DIR/turbo_rush_ssa_html.libyte" | cut -d' ' -f1)"
echo "wrote $OUT_DIR/turbo_rush_ssa_html.lila ($(wc -c < "$OUT_DIR/turbo_rush_ssa_html.lila") B, sha256 $lila_sha)"
echo "wrote $OUT_DIR/turbo_rush_ssa_html.libyte ($(wc -c < "$OUT_DIR/turbo_rush_ssa_html.libyte") B, sha256 $cart_sha)"
cleanup
trap - EXIT
