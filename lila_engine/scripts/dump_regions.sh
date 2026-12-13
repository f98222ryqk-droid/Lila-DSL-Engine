#!/usr/bin/env bash
# scripts/dump_regions.sh — print every LayoutTable region base/length.
#
# The Phase 6.2 equivalence proof: run this on a tree WITH and WITHOUT the
# parent_ids row and diff. The row lives in the 16 KB alignment pad between
# entities and code, so only the table's region list grows; no base, length
# or MEM_SIZE changes.
set -u
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
ZIG="${ZIG:-$HOME/.local/zig/zig}"
[ -x "$ZIG" ] || ZIG="$(command -v zig || true)"
[ -x "$ZIG" ] || { echo "error: no zig (set ZIG=/path/to/zig)" >&2; exit 2; }
cd "$ROOT/runtime" || exit 2
"$ZIG" run dump_regions.zig
