#!/usr/bin/env bash
# scripts/serve_turbo_compare.sh — serve lila_engine/ over local HTTP for the
# Turbo Rush comparison page (web/turbo_compare.html).
#
# No build step: the page uses the files already in the repo (web/turbo_rush.html,
# web/lila.wasm, web/turbo_rush_s3.libyte, demo/turbo_rush/turbo_rush_source.html).
#
# Usage: scripts/serve_turbo_compare.sh [PORT]
#   PORT defaults to 8006 (or $PORT). Stop with Ctrl+C.
set -u
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
PORT="${1:-${PORT:-8006}}"
URL="http://127.0.0.1:${PORT}/web/turbo_compare.html"
echo "Turbo Rush compare page: ${URL}"
echo "Serving ${ROOT} (Ctrl+C to stop)"
cd "$ROOT" || exit 2
exec python3 -m http.server "$PORT" --bind 127.0.0.1 --directory "$ROOT"
