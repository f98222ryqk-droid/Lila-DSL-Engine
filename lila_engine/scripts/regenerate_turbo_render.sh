#!/usr/bin/env bash
# scripts/regenerate_turbo_render.sh — the ONE command that produces
# runtime/src/turbo_rush_render.zig, the cart renderer the turbo_rush runner
# links. The manifest is demo/turbo_rush_scene.lila; `lilac render` emits
# generated_renderer.zig (+ .wgsl + render_manifest.json), and the .zig is the
# file that ships.
#
#   ./scripts/regenerate_turbo_render.sh           # write the file
#   ./scripts/regenerate_turbo_render.sh --check   # fail if it is stale
#
# Never edit runtime/src/turbo_rush_render.zig by hand: run this instead.
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
LILAC="$ROOT/compiler/target/release/lilac"
SRC="$ROOT/demo/turbo_rush_scene.lila"
DST="$ROOT/runtime/src/turbo_rush_render.zig"
TMP="$ROOT/build/turbo_render_regen"

[ -x "$LILAC" ] || { echo "error: no lilac at $LILAC (cd compiler && cargo build --release)" >&2; exit 2; }
[ -f "$SRC" ] || { echo "error: no manifest at $SRC" >&2; exit 2; }

rm -rf "$TMP"
mkdir -p "$TMP"
"$LILAC" render "$SRC" --modern-only -o "$TMP" > "$TMP/render.log" 2>&1 || { cat "$TMP/render.log"; exit 2; }
NEW="$TMP/generated_renderer.zig"
[ -s "$NEW" ] || { echo "error: the emit produced no .zig" >&2; exit 2; }

if [ "${1:-}" = "--check" ]; then
    if diff -q "$NEW" "$DST" > /dev/null; then
        echo "PASS: turbo_rush_render.zig matches the emitter ($(grep -c '' "$DST") lines)"
        exit 0
    fi
    echo "FAIL: turbo_rush_render.zig differs from the emitter"
    diff "$NEW" "$DST" | head -20
    exit 1
fi

cp "$NEW" "$DST"
echo "wrote $DST ($(grep -c '' "$DST") lines)"
