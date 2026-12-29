#!/usr/bin/env bash
# scripts/preflight_wgsl_tools.sh — ensure the Dawn `webgpu` npm runtime is
# present under build/wgsl_tools/ before the WGSL twin gates run.
#
# Loud failure, never a silent skip:
#   * present and loadable  -> exit 0, prints the resolved package path
#   * absent                -> npm init + npm i webgpu (bounded by timeout)
#   * install or load fails -> exit 1 with the npm/node error named
#
# Env: LILA_WGSL_TOOLS_DIR (default <engine>/build/wgsl_tools)
#      LILA_WGSL_NPM_TIMEOUT (default 240 seconds)
set -u

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
TOOLS_DIR="${LILA_WGSL_TOOLS_DIR:-$ROOT/build/wgsl_tools}"
NPM_TIMEOUT="${LILA_WGSL_NPM_TIMEOUT:-240}"

command -v node >/dev/null 2>&1 || { echo "wgsl_tools preflight: node is required" >&2; exit 2; }
command -v npm >/dev/null 2>&1 || { echo "wgsl_tools preflight: npm is required" >&2; exit 2; }

check_pkg() {
    node -e "const p=require(process.argv[1]); if(!p) process.exit(1);" \
        "$TOOLS_DIR/node_modules/webgpu" >/dev/null 2>&1
}

if [ ! -d "$TOOLS_DIR/node_modules/webgpu" ]; then
    mkdir -p "$TOOLS_DIR" || { echo "wgsl_tools preflight: cannot create $TOOLS_DIR" >&2; exit 1; }
    if [ -d /tmp/wgputest/node_modules/webgpu ]; then
        cp -r /tmp/wgputest/node_modules "$TOOLS_DIR/" \
            || { echo "wgsl_tools preflight: cannot copy cached node_modules" >&2; exit 1; }
    else
        if [ ! -f "$TOOLS_DIR/package.json" ]; then
            ( cd "$TOOLS_DIR" && timeout "$NPM_TIMEOUT" npm init -y ) >"$TOOLS_DIR/npm_init.log" 2>&1 \
                || { echo "wgsl_tools preflight: npm init failed (see $TOOLS_DIR/npm_init.log)" >&2; exit 1; }
        fi
        ( cd "$TOOLS_DIR" && timeout "$NPM_TIMEOUT" npm i webgpu ) >"$TOOLS_DIR/npm_install.log" 2>&1 \
            || { echo "wgsl_tools preflight: npm i webgpu failed (see $TOOLS_DIR/npm_install.log): $(tail -1 "$TOOLS_DIR/npm_install.log" 2>/dev/null)" >&2; exit 1; }
    fi
fi

if ! check_pkg; then
    echo "wgsl_tools preflight: build/wgsl_tools/node_modules/webgpu is present but cannot be loaded by node" >&2
    exit 1
fi
echo "wgsl_tools preflight: OK ($TOOLS_DIR/node_modules/webgpu)"
