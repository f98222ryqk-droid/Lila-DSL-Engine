#!/usr/bin/env bash
# scripts/test_layout.sh — Phase 1 step A gate: the runtime LayoutTable suite.
#
# The engine test suites are ABSENT from this checkout (see WORKLOG.md), so
# layout.zig ships with its own standalone suite. This script runs it with the
# pinned Zig version and reports PASS/FAIL with the counts.
#
#   scripts/test_layout.sh
#   ZIG=/path/to/zig scripts/test_layout.sh
set -u

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
ZIG="${ZIG:-$HOME/.local/zig/zig}"

if [ ! -x "$ZIG" ]; then
    echo "error: no zig at '$ZIG' (install 0.16.0; see WORKLOG.md)" >&2
    exit 2
fi

cd "$ROOT/runtime" || exit 2
out="$("$ZIG" test src/test_layout.zig 2>&1)"
rc=$?
echo "$out"
if [ $rc -ne 0 ]; then
    echo "FAIL: layout suite (rc=$rc)"
    exit 1
fi
n="$(echo "$out" | grep -c '\.\.\.OK$')"
echo "PASS: layout suite, $n tests"

# ---- the flip guard (v93 slice 1) --------------------------------------
# The entities and arrays regions are addressed THROUGH the runtime table.
# A raw `ADDR_*` region constant anywhere else in the runtime would let one
# call site keep reading a comptime base after the table moves, so it is a
# hard failure here. layout.zig derives them, core.zig DEFINES them, and the
# layout suite pins them: those three are the only legal mentions.
# lila_mosaic.zig is exempt: its two mentions are a COMPTIME parity pin
# (the generated mosaic manifest's SOA bases vs the map), not an access.
hits="$(grep -rnE '\bADDR_(GARR|EARR|META|DENSE|COLD|COLDGEN|CODE|EXTRA|STREAM)\b' src --include='*.zig' \
    | grep -vE '^src/(layout|core|test_layout|lila_mosaic)\.zig:' || true)"
if [ -n "$hits" ]; then
    echo "FAIL: a raw region constant is used outside layout.zig:"
    echo "$hits" | sed 's/^/  /'
    exit 1
fi
files="$(grep -rl '' src --include='*.zig' | wc -l)"
echo "PASS: every region access goes through layout.zig ($files runtime sources scanned)"
