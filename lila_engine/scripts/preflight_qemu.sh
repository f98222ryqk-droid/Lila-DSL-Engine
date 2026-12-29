#!/usr/bin/env bash
# scripts/preflight_qemu.sh — print the ARM64 runner to use (native or QEMU).
#
# On an aarch64 host prints "native" (no emulator needed). On x86-64 finds
# qemu-aarch64-static/qemu-aarch64 on PATH or in $HOME/.local/bin, else
# downloads the multiarch static build into build/qemu/. Loud failure.
set -u

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
QEMU_URL="${LILA_QEMU_URL:-https://github.com/multiarch/qemu-user-static/releases/download/v7.2.0-1/qemu-aarch64-static}"

if [ "$(uname -m)" = "aarch64" ] || [ "$(uname -m)" = "arm64" ]; then
    echo "native"
    exit 0
fi

for c in qemu-aarch64-static qemu-aarch64 "$HOME/.local/bin/qemu-aarch64-static" "$HOME/.local/bin/qemu-aarch64"; do
    if command -v "$c" >/dev/null 2>&1; then
        command -v "$c"
        exit 0
    fi
    if [ -x "$c" ]; then
        echo "$c"
        exit 0
    fi
done

DEST="$ROOT/build/qemu/qemu-aarch64-static"
mkdir -p "$ROOT/build/qemu" || { echo "preflight_qemu: cannot create build/qemu" >&2; exit 1; }
if [ ! -x "$DEST" ]; then
    echo "preflight_qemu: downloading qemu-aarch64-static from $QEMU_URL" >&2
    if ! curl -sL --max-time 120 -o "$DEST" "$QEMU_URL" || [ ! -s "$DEST" ]; then
        rm -f "$DEST"
        echo "preflight_qemu: could not download $QEMU_URL (name the QEMU/hardware ARM64 leg as NOT VERIFIED)" >&2
        exit 1
    fi
    chmod +x "$DEST" || exit 1
fi
if ! "$DEST" --version >/dev/null 2>&1; then
    echo "preflight_qemu: $DEST cannot run" >&2
    exit 1
fi
"$DEST" --version 2>&1 | head -1 >&2
echo "$DEST"
