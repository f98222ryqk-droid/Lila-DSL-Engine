#!/usr/bin/env bash
# freeze_goldens.sh — Sprint 0 (P24) task G0.1: freeze the golden corpus.
#
# The corpus = every artifact the engine gates depend on:
#   runtime/src/*.lila     fixture sources (rebuilt by run_diff.sh)
#   runtime/src/*.libyte   committed packed fixtures (loader/VM goldens)
#   demo/*.lila            the differential corpus carts
#   demo/*.libyte          committed packed carts (run_diff re-checks source)
#   demo/*.lilamanifest    asset manifests the carts reference
#   demo/*.lilaforge       FORGE asset packs
#
# Modes:
#   scripts/freeze_goldens.sh            first run: writes goldens_v23.14.sha256
#   scripts/freeze_goldens.sh --check     verify tree still matches manifest
#   scripts/freeze_goldens.sh --update   re-freeze (only after a DELIBERATE
#                                        corpus change; say why in CHANGES.md)
#
# The manifest is the tripwire: any silent change to a fixture, cart, or
# asset pack shows up as a checksum mismatch BEFORE a diff gate hides it.
set -uo pipefail
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
MANIFEST="$ROOT/goldens_v23.14.sha256"

MODE="write"
[ "${1:-}" = "--check" ] && MODE="check"
[ "${1:-}" = "--update" ] && MODE="update"

collect() {
  ( cd "$ROOT" && \
    { ls runtime/src/*.lila runtime/src/*.libyte demo/*.lila demo/*.libyte \
        demo/*.lilamanifest demo/*.lilaforge \
        runtime/state_golden.txt runtime/snapshot_golden.txt 2>/dev/null; } | sort )
}

if [ "$MODE" = "write" ] && [ -f "$MANIFEST" ]; then
  echo "manifest exists: $MANIFEST (use --check or --update)"; exit 0
fi

if ! command -v sha256sum >/dev/null 2>&1; then
  echo "sha256sum missing"; exit 1
fi

if [ "$MODE" = "check" ]; then
  [ -f "$MANIFEST" ] || { echo "NO MANIFEST — run freeze first"; exit 1; }
  bad=$(cd "$ROOT" && sha256sum -c --quiet "$MANIFEST" 2>&1 | head -20)
  n=$(wc -l < "$MANIFEST")
  if [ -n "$bad" ]; then
    echo "GOLDEN CORPUS DRIFT ($n files under seal):"
    echo "$bad"
    echo "if this change is deliberate: scripts/freeze_goldens.sh --update + note in CHANGES.md"
    exit 1
  fi
  echo "goldens: $n files verified, zero drift"
  exit 0
fi

# write / update
collect | { cd "$ROOT" && xargs sha256sum > "$MANIFEST" && echo "froze $(wc -l < "$MANIFEST") files -> $MANIFEST"; }
