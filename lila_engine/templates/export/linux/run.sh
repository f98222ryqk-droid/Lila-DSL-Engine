#!/usr/bin/env bash
set -euo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
exec "$HERE/{{BINARY_FILE}}" "$HERE/{{CART_FILE}}" "$@"
