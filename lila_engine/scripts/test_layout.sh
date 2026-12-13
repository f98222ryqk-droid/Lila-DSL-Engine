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
