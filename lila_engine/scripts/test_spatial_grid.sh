#!/usr/bin/env bash
# scripts/test_spatial_grid.sh — the Phase 5.2 spatial-grid gate.
#
# Builds and runs runtime/src/test_spatial_grid.zig with the real Zig
# compiler, then prints the counts. A nonzero exit means a determinism,
# border or brute-force check failed.
#
#   scripts/test_spatial_grid.sh
#   ZIG=/path/to/zig scripts/test_spatial_grid.sh

set -u

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
ZIG="${ZIG:-$HOME/.local/zig/zig}"
if [ ! -x "$ZIG" ]; then
    ZIG="$(command -v zig || true)"
fi
if [ -z "$ZIG" ] || [ ! -x "$ZIG" ]; then
    echo "error: no zig found (set ZIG=/path/to/zig)" >&2
    exit 2
fi

cd "$ROOT/runtime" || exit 2

out="$("$ZIG" test src/test_spatial_grid.zig 2>&1)"
rc=$?
echo "$out"
if [ "$rc" -ne 0 ]; then
    echo "FAIL: spatial grid tests did not pass"
    exit 1
fi

ms="$(echo "$out" | sed -n 's/.*50000-entity rebuild best [0-9]* ns (\([0-9.]*\) ms).*/\1/p' | head -1)"
echo "PASS: 4 spatial-grid tests (determinism, border, 1000 brute-force cases, 50k rebuild ${ms:-?} ms)"
