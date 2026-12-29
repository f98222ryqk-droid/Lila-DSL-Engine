#!/usr/bin/env bash
# scripts/install_lavapipe.sh — fetch Mesa's software Vulkan driver (lavapipe 25)
# into the engine build dir, without a system package manager.
#
# Why: B10 is the second-driver gate. It runs the Lane B WGSL twins on
# lavapipe (Mesa 25 llvmpipe) instead of SwiftShader. The host image has no
# Vulkan driver of its own, so this script pulls the Debian packages and
# extracts them under build/lavapipe (or $LILA_LAVAPIPE_DIR):
#   build/lavapipe/mesa25   mesa-vulkan-drivers 25.0.7 (bookworm-backports)
#   build/lavapipe/deps     libllvm15 and the X11 / wayland / z3 deps libvulkan_lvp.so needs
#   build/lavapipe/lvp25_icd.json   a Vulkan ICD manifest pointing at the extracted lib
#
# Idempotent: exits 0 at once when the ICD manifest and its library are present.
# Env: LILA_LAVAPIPE_DIR (default <engine>/build/lavapipe)
#      LILA_LAVAPIPE_TIMEOUT (default 300 seconds per download)
set -u

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
DIR="${LILA_LAVAPIPE_DIR:-$ROOT/build/lavapipe}"
TMO="${LILA_LAVAPIPE_TIMEOUT:-300}"
ICD="$DIR/lvp25_icd.json"
LIB="$DIR/mesa25/usr/lib/x86_64-linux-gnu/libvulkan_lvp.so"

command -v curl >/dev/null 2>&1 || { echo "install_lavapipe: curl is required" >&2; exit 2; }
command -v dpkg-deb >/dev/null 2>&1 || { echo "install_lavapipe: dpkg-deb is required" >&2; exit 2; }

if [ -s "$ICD" ] && [ -f "$LIB" ]; then
    exit 0
fi

mkdir -p "$DIR/debs" "$DIR/mesa25" "$DIR/deps" || exit 1

fetch_deb() { # fetch_deb <suite> <package>
    local suite="$1" pkg="$2" url file
    url="$(curl -sL --max-time 60 "https://packages.debian.org/$suite/amd64/$pkg/download" \
        | grep -oE 'href="[^"]*\.deb"' | head -1 | sed 's/href="//;s/"$//')"
    [ -n "$url" ] || { echo "install_lavapipe: no Debian page for $pkg ($suite)" >&2; return 1; }
    file="$DIR/debs/$(basename "$url")"
    if [ ! -s "$file" ]; then
        curl -sL --max-time "$TMO" -o "$file" "$url" || return 1
    fi
    echo "$file"
}

# ---- Mesa 25 lavapipe (the driver itself) -----------------------------------
deb="$(fetch_deb bookworm-backports mesa-vulkan-drivers)" || exit 1
dpkg-deb -x "$deb" "$DIR/mesa25" || exit 1

# ---- shared libraries libvulkan_lvp.so links against ------------------------
for pkg in libllvm15 libexpat1 libwayland-client0 libx11-6 libx11-xcb1 \
           libxcb-dri3-0 libxcb-present0 libxcb-randr0 libxcb-shm0 libxcb-sync1 \
           libxcb-xfixes0 libxcb1 libxshmfence1 libz3-4 libzstd1; do
    deb="$(fetch_deb bookworm "$pkg")" || exit 1
    dpkg-deb -x "$deb" "$DIR/deps" || exit 1
done

[ -f "$LIB" ] || { echo "install_lavapipe: libvulkan_lvp.so missing after extraction" >&2; exit 1; }

cat > "$ICD" <<EOF
{
  "file_format_version": "1.0.0",
  "ICD": {
    "library_path": "$LIB",
    "api_version": "1.4.0"
  }
}
EOF

echo "install_lavapipe: lavapipe 25 ready at $DIR"
exit 0
